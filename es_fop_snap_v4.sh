#!/usr/bin/env bash
set -euo pipefail

# =======================
# es_fop_snap_v4.sh
# =======================
# Usage:
#   ./es_fop_snap_v4.sh 'ES|YYYY-MM-DD|C|6800' [EXCHANGE]
#
# Env overrides:
#   HOST=https://127.0.0.1:5000
#   FUT_OVERRIDE=<conid>   # skip picker; use this FUT
#
# Requires: curl, node

OCC_INPUT="${1:?OCC like ES|YYYY-MM-DD|C|6800 required}"
EXCH="${2:-GLOBEX}"
HOST="${HOST:-https://127.0.0.1:5000}"

# Parse OCC
OCC="$OCC_INPUT"
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"           # YYYYMMDD
MONTH_HINT="${YMD:0:6}"     # YYYYMM

TMP="$(mktemp -d -t es_fop_snap.XXXXXX)"
cleanup(){ rm -rf "$TMP"; }
trap cleanup EXIT

echo
echo "OCC       : $OCC"
echo "ROOT      : $ROOT"
echo "EXPIRY    : $DATE ($YMD)"
echo "RIGHT     : $RIGHT"
echo "STRIKE    : $STRIKE"
echo "EXCH(req) : $EXCH"
echo "HOST      : $HOST"
echo

# 1) Market data type -> live
echo "[info] Setting market data type to 1 (live) ..."
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/type?value=1" >/dev/null || true
echo

# 2) Pick an ES future
echo "[info] /trsrv/futures for $ROOT ..."
curl -ksS "$HOST/v1/api/trsrv/futures?symbols=$ROOT" > "$TMP/fut_list.json"

if [[ -n "${FUT_OVERRIDE:-}" ]]; then
  echo "[diag] FUT_OVERRIDE provided: $FUT_OVERRIDE"
  node -e 'process.stdout.write(JSON.stringify({conid:+process.env.FUT_OVERRIDE,exp:0}))' \
    > "$TMP/fut_pick.json"
else
  node -e '
    const want = +process.env.YMD;
    const sym  = process.env.ROOT;
    let d=""; process.stdin.on("data",c=>d+=c).on("end",()=>{
      try{
        const j = JSON.parse(d||"{}");
        const arr = Array.isArray(j[sym]) ? j[sym] : [];
        const rows = arr
          .map(r => ({conid:r.conid, exp:+String(r.expirationDate||"")}))
          .filter(r => r.conid && r.exp)
          .sort((a,b)=>a.exp-b.exp);

        if(!rows.length){
          console.error("[error] No FUT rows in /trsrv/futures for", sym);
          process.exit(3);
        }

        console.error("[diag] found FUT expirations:", rows.map(x=>x.exp).join(", "));

        const ge = rows.filter(r => r.exp >= want);
        let pick = null;
        if(ge.length){
          pick = ge[0];
          console.error("[diag] picked first >= YMD:", pick.exp);
        }else{
          // pick closest by absolute distance
          pick = rows.reduce((best,r)=>{
            return (!best || Math.abs(r.exp-want) < Math.abs(best.exp-want)) ? r : best;
          }, null);
          console.error("[diag] no >= YMD; picked closest by distance:", pick.exp);
        }

        process.stdout.write(JSON.stringify(pick));
      }catch(e){
        console.error("PARSE_ERR", e.message);
        process.exit(1);
      }
    });
  ' YMD="$YMD" ROOT="$ROOT" < "$TMP/fut_list.json" > "$TMP/fut_pick.json"
fi

FUT_CONID="$(node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d||"{}");process.stdout.write(String(j.conid||""))})' < "$TMP/fut_pick.json")"
FUT_EXP="$(  node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d||"{}");process.stdout.write(String(j.exp  ||""))})' < "$TMP/fut_pick.json")"

MONTH=""
if [[ -n "$FUT_EXP" && "$FUT_EXP" != "0" ]]; then
  MONTH="${FUT_EXP:0:6}"
else
  MONTH="$MONTH_HINT"
  echo "[diag] FUT exp unavailable; defaulting month to option month $MONTH"
fi

if [[ -z "$FUT_CONID" ]]; then
  echo "[error] Could not choose a FUT from /trsrv/futures"
  echo "Payload head:"
  head -200 "$TMP/fut_list.json"
  exit 1
fi

echo "[info] FUT chosen: conid=$FUT_CONID  expirationDate=${FUT_EXP:-unknown}  → MONTH=$MONTH"
echo

# 3) Strikes for that FUT+MONTH (build JSON body safely)
echo "[info] /iserver/secdef/strikes (FOP) for FUT=$FUT_CONID month=$MONTH on $EXCH ..."
cat > "$TMP/strikes_body.json" <<JSON
{"conid":$FUT_CONID,"sectype":"FOP","month":"$MONTH","exchange":"$EXCH"}
JSON

curl -ksS -X POST "$HOST/v1/api/iserver/secdef/strikes" \
  -H 'Content-Type: application/json' \
  --data-binary @"$TMP/strikes_body.json" > "$TMP/strikes.json"

HAS_STRIKE_AND_EXP=$(
  node -e '
    const RIGHT = (process.env.RIGHT||"").toUpperCase();
    const STRK  = +process.env.STRIKE;
    const YMD   = process.env.YMD;
    let d=""; process.stdin.on("data",c=>d+=c).on("end",()=>{
      try{
        const j = JSON.parse(d||"{}");
        const calls = Array.isArray(j.call) ? j.call : [];
        const puts  = Array.isArray(j.put)  ? j.put  : [];
        const exps  = j.maturityDates || j.expirations || j.expirationDates || [];

        const side  = RIGHT === "C" ? calls : puts;
        const strikePresent = side.some(s => +s === STRK || (+s?.strike) === STRK);
        const expOk = Array.isArray(exps) ? exps.some(e => String(e) === YMD) : true;

        process.stdout.write( (strikePresent && expOk) ? "OK" : "MISS" );
      }catch(e){
        process.stdout.write("MISS");
      }
    });
  ' RIGHT="$RIGHT" STRIKE="$STRIKE" YMD="$YMD" < "$TMP/strikes.json"
)

if [[ "$HAS_STRIKE_AND_EXP" != "OK" ]]; then
  echo "[warn] Desired $RIGHT $STRIKE not obvious in strikes for month $MONTH (or expiry list missing)."
  echo "Strikes payload head:"
  head -200 "$TMP/strikes.json"
  echo
  echo "[info] Proceeding to secdef/search resolution ..."
fi

# 4) Resolve FOP conid (safe body file)
echo "[info] /iserver/secdef/search (FOP) for $ROOT on $EXCH ..."
cat > "$TMP/search_body.json" <<JSON
{"symbol":"$ROOT","secType":"FOP","exchange":"$EXCH"}
JSON

curl -ksS -X POST "$HOST/v1/api/iserver/secdef/search" \
  -H 'Content-Type: application/json' \
  --data-binary @"$TMP/search_body.json" > "$TMP/secdef_search.json"

FOP_CONID="$(
  node -e '
    const wantYMD  = process.env.YMD;
    const wantR    = (process.env.RIGHT||"").toUpperCase();
    const wantK    = +process.env.STRIKE;
    const ok = new Set(["ES","EW","ESW","EW1","EW2","EW3","ES1","ES2"]);
    let d=""; process.stdin.on("data",c=>d+=c).on("end",()=>{
      try{
        const arr = JSON.parse(d||"[]");
        const getYmd = (r)=> String(r.maturityDate ?? r.lastTradeDate ?? r.maturity ?? "");
        const hit = (Array.isArray(arr)?arr:[]).find(r =>
          r && r.secType==="FOP" &&
          ok.has(String(r.tradingClass||"").toUpperCase()) &&
          getYmd(r)===wantYMD &&
          String(r.right||"").toUpperCase()===wantR &&
          +r.strike===wantK
        );
        if(hit && hit.conid){ process.stdout.write(String(hit.conid)); }
      }catch(e){}
    });
  ' YMD="$YMD" RIGHT="$RIGHT" STRIKE="$STRIKE" < "$TMP/secdef_search.json"
)"

if [[ -z "$FOP_CONID" ]]; then
  echo "[error] Could not resolve FOP conid for $OCC."
  echo "Search payload head:"
  head -200 "$TMP/secdef_search.json"
  exit 2
fi

echo "[info] FOP conid: $FOP_CONID"
echo

# 5) Snapshot
FIELDS="31,84,85,86,87,88,722"
echo "[info] Snapshot for FOP conid=$FOP_CONID (fields=$FIELDS) ..."
curl -ksS "$HOST/v1/api/iserver/marketdata/snapshot?conids=$FOP_CONID&fields=$FIELDS" > "$TMP/snap.json"

echo
echo "[result] Parsed snapshot:"
node -e '
  let d=""; process.stdin.on("data",c=>d+=c).on("end",()=>{
    try{
      const row=(JSON.parse(d)||[])[0]||{};
      const num=(v)=> v==null ? null : +String(v).replace(/^C/,"");
      const bid=num(row["84"]), ask=num(row["85"]), last=num(row["31"]);
      const mid=(bid!=null && ask!=null) ? (bid+ask)/2 : null;
      console.log(JSON.stringify({bid,ask,mid,last,raw:row},null,2));
    }catch(e){
      console.log("{\"error\":\"bad json\"}");
    }
  });
' < "$TMP/snap.json"
echo

# 6) (Optional) Subscribe in your server (adapt/enable if you have these routes)
# echo "[info] Subscribing your server to FUT + FOP flows ..."
# curl -sS "http://localhost:8080/api/subscribe/fut?conid=$FUT_CONID&root=$ROOT" >/dev/null || true
# curl -sS "http://localhost:8080/api/subscribe/fop?occ=$OCC" >/dev/null || true
# echo "[info] Subscriptions requested."

