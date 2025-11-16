#!/usr/bin/env bash
set -euo pipefail

# ==================== Inputs ====================
HOST="${HOST:-https://127.0.0.1:5000}"
OCC="${1:?Usage: ./es_fop_probe.sh 'ES|YYYY-MM-DD|C|6800' [EXCH-first]}"
EXCH_HINT="${2:-}"   # optional: CME|GLOBEX|SMART

FIELDS="31,84,85,86,87,88,722"
TRY_EXCHANGES=()
if [[ -n "${EXCH_HINT}" ]]; then
  TRY_EXCHANGES=("$EXCH_HINT" "CME" "GLOBEX" "SMART")
else
  TRY_EXCHANGES=("CME" "GLOBEX" "SMART")
fi
# Common ES weeklies tradingClass variants
TRY_CLASSES=("ES" "EW" "EW1" "EW2")

TMP="$(mktemp -d)"
cleanup(){ rm -rf "$TMP"; }
trap cleanup EXIT

# ==================== Parse OCC ====================
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"

printf "\nOCC       : %s\nROOT      : %s\nEXPIRY    : %s (%s)\nRIGHT     : %s\nSTRIKE    : %s\nHOST      : %s\n\n" \
  "$OCC" "$ROOT" "$DATE" "$YMD" "$RIGHT" "$STRIKE" "$HOST"

# ==================== Quick session sanity ====================
echo "[diag] /sso/validate ..."
curl -ksS "$HOST/v1/api/sso/validate" | head -c 300; echo
echo "[diag] /iserver/auth/status ..."
curl -ksS "$HOST/v1/api/iserver/auth/status" | head -c 300; echo

echo "[info] Setting market data type to 1 (live) ..."
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/subscription" \
  -H 'Content-Type: application/json' \
  -d '{"marketDataType":1}' >/dev/null || true

# ==================== Pick carrying FUT via /trsrv/futures ====================
echo
echo "[info] /trsrv/futures for $ROOT ..."
curl -ksS "$HOST/v1/api/trsrv/futures?symbols=$ROOT" > "$TMP/fut_list.json"

# choose the smallest FUT expirationDate >= YMD, else nearest by distance
node -e '
const want=+(process.env.YMD||"");
let d=""; process.stdin.on("data",c=>d+=c).on("end",()=>{
  const j=JSON.parse(d); const rows=(j.ES||[]);
  const xs = rows.map(r=>({conid:r.conid,exp:+String(r.expirationDate||0)})).filter(r=>r.conid&&r.exp);
  if(!xs.length){ process.exit(2); }
  const ge = xs.filter(r=>r.exp>=want).sort((a,b)=>a.exp-b.exp);
  let pick = ge[0];
  if(!pick){
    pick = xs.slice().sort((a,b)=>Math.abs(a.exp-want)-Math.abs(b.exp-want))[0];
    process.stdout.write(JSON.stringify({...pick, note:"closest"}));
  }else{
    process.stdout.write(JSON.stringify(pick));
  }
});
' YMD="$YMD" < "$TMP/fut_list.json" > "$TMP/fut_pick.json" || {
  echo "[error] Could not parse /trsrv/futures"; head -c 400 "$TMP/fut_list.json"; echo; exit 1;
}

FUT_CONID="$(node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d)||{};process.stdout.write(String(j.conid||""))})' < "$TMP/fut_pick.json")"
FUT_EXP="$(node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d)||{};process.stdout.write(String(j.exp||""))})' < "$TMP/fut_pick.json")"
if [[ -z "$FUT_CONID" ]]; then
  echo "[error] No FUT picked"; exit 1
fi
MONTH="${FUT_EXP:0:6}"
echo "[info] FUT chosen: conid=$FUT_CONID  expirationDate=${FUT_EXP:-unknown}  → MONTH=$MONTH"

FOUND_CONID=""

# ==================== Probe strikes across exchanges ====================
for EXCH in "${TRY_EXCHANGES[@]}"; do
  echo
  echo "[info] /iserver/secdef/strikes (FOP) FUT=$FUT_CONID month=$MONTH on $EXCH ..."
  curl -ksS -X POST "$HOST/v1/api/iserver/secdef/strikes" \
    -H 'Content-Type: application/json' \
    -d "{\"conid\":$FUT_CONID,\"sectype\":\"FOP\",\"month\":\"$MONTH\",\"exchange\":\"$EXCH\"}" > "$TMP/strikes.$EXCH.json" || true

  HAS_EXP="$(node -e '
  let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
    try{
      const j=JSON.parse(d)||{};
      const exps=(j.expirations||[]).map(x=>String(x));
      process.stdout.write(exps.includes(process.env.YMD)?"yes":"no");
    }catch{ process.stdout.write("no"); }
  });
  ' YMD="$YMD" < "$TMP/strikes.$EXCH.json" )"

  CALL_HIT="$(node -e '
  let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
    try{
      const j=JSON.parse(d)||{}; const cs=(j.call||[]);
      const hit = cs.includes(+process.env.STRIKE);
      process.stdout.write(hit?"yes":"no");
    }catch{ process.stdout.write("no"); }
  });
  ' STRIKE="$STRIKE" < "$TMP/strikes.$EXCH.json")"

  PUT_HIT="$(node -e '
  let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
    try{
      const j=JSON.parse(d)||{}; const ps=(j.put||[]);
      const hit = ps.includes(+process.env.STRIKE);
      process.stdout.write(hit?"yes":"no");
    }catch{ process.stdout.write("no"); }
  });
  ' STRIKE="$STRIKE" < "$TMP/strikes.$EXCH.json")"

  echo "[diag] expiry present? $HAS_EXP ; strike in calls? $CALL_HIT ; strike in puts? $PUT_HIT"

  # Even if expiry list doesn’t include it (weeklies often do), attempt secdef/info with explicit expiry
  for CLASS in "${TRY_CLASSES[@]}"; do
    echo "[info] /iserver/secdef/info with tradingClass=$CLASS exchange=$EXCH ..."
    curl -ksS -X POST "$HOST/v1/api/iserver/secdef/info" \
      -H 'Content-Type: application/json' \
      -d "{\
\"conid\":$FUT_CONID,\
\"sectype\":\"FOP\",\
\"month\":\"$MONTH\",\
\"exchange\":\"$EXCH\",\
\"right\":\"$RIGHT\",\
\"strike\":$STRIKE,\
\"expiry\":\"$YMD\",\
\"tradingClass\":\"$CLASS\"\
}" > "$TMP/info.$EXCH.$CLASS.json" || true

    GOT="$(node -e '
    let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
      try{
        const j=JSON.parse(d);
        if (Array.isArray(j) && j.length && j[0].conid) return process.stdout.write(String(j[0].conid));
        if (j.contracts && Array.isArray(j.contracts) && j.contracts.length && j.contracts[0].conid) return process.stdout.write(String(j.contracts[0].conid));
        if (j.conid) return process.stdout.write(String(j.conid));
      }catch{}
    });
    ' < "$TMP/info.$EXCH.$CLASS.json")"

    if [[ -n "$GOT" ]]; then
      FOUND_CONID="$GOT"
      echo "[SUCCESS] Resolved FOP conid=$FOUND_CONID using exchange=$EXCH tradingClass=$CLASS"
      break 2
    else
      HEAD="$(head -c 180 "$TMP/info.$EXCH.$CLASS.json" 2>/dev/null || true)"
      echo "[diag] no conid via $EXCH/$CLASS ; head: ${HEAD}"
    fi
  done
done

if [[ -z "$FOUND_CONID" ]]; then
  echo
  echo "[error] Could not resolve a FOP conid for $OCC on any exchange/tradingClass tried."
  echo "Tips:"
  echo "  • Verify IBKR **entitlements** include CME futures options."
  echo "  • Make sure the Gateway/TWS session is fully authenticated (no 401s)."
  echo "  • Sometimes only one exchange (SMART or CME) returns secdefs for weeklies."
  exit 2
fi

# ==================== Snapshot if we have conid ====================
echo
echo "[info] Snapshot for conid=$FOUND_CONID ..."
curl -ksS "$HOST/v1/api/iserver/marketdata/snapshot?conids=$FOUND_CONID&fields=$FIELDS" \
| node -e '
let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
  try{
    const j=(JSON.parse(d)||[])[0]||{};
    const num=k=> j[k]!=null ? Number(String(j[k]).replace(/^C/, "")) : null;
    console.log(JSON.stringify({
      bid: num("84"),
      ask: num("85"),
      mid: (num("84")!=null && num("85")!=null) ? (num("84")+num("85"))/2 : null,
      last: num("31"),
      raw: j
    }, null, 2));
  }catch(e){ console.error("bad json"); process.exit(1); }
});
'

