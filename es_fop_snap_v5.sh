#!/usr/bin/env bash
set -euo pipefail

OCC="${1:?usage: es_fop_snap_v5.sh 'ES|YYYY-MM-DD|C|6800' [EXCH] }"
EXCH="${2:-GLOBEX}"              # exchange to resolve/subscribe on
HOST="${HOST:-https://127.0.0.1:5000}"   # IBKR CP API base
SRV="${SRV:-http://127.0.0.1:8080}"      # your flow server base (optional)
FIELDS="${FIELDS:-31,84,85,86,87,88,722}"

# ---- parse OCC ----
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"                 # 2025-11-14 -> 20251114
MONTH="${YMD:0:6}"                # 202511

echo
echo "OCC       : $OCC"
echo "ROOT      : $ROOT"
echo "EXPIRY    : $DATE ($YMD)"
echo "RIGHT     : $RIGHT"
echo "STRIKE    : $STRIKE"
echo "EXCH(req) : $EXCH"
echo "HOST      : $HOST"
echo

echo "[info] Setting market data type to 1 (live) ..."
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/type" -H 'Content-Type: application/json' -d '{"ibkr":"1"}' >/dev/null || true
echo

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# ---- 1) get candidate futures (expirationDate list) ----
echo "[info] /trsrv/futures for $ROOT ..."
curl -ksS "$HOST/v1/api/trsrv/futures?symbols=$ROOT" > "$tmp/fut_list.json"
node -e '
const fs=require("fs");
const want=+'"$YMD"';
const j=JSON.parse(fs.readFileSync("'$tmp'/fut_list.json","utf8"));
const rows=(j[Object.keys(j)[0]]||[]);
const exps=rows.map(r=>+String(r.expirationDate)).filter(Boolean).sort((a,b)=>a-b);
console.log("[diag] found FUT expirations: "+exps.join(", "));
let pick=null;
// choose the smallest expirationDate >= want; else closest by absolute distance
const ge=exps.find(e=>e>=want);
pick=ge ?? exps.sort((a,b)=>Math.abs(a-want)-Math.abs(b-want))[0];
console.log(pick ? "[diag] chosen expirationDate: "+pick : "[diag] no futures found");
' < /dev/null

FUT_EXP="$(node -e '
const fs=require("fs");
const want=+'"$YMD"';
const j=JSON.parse(fs.readFileSync("'$tmp'/fut_list.json","utf8"));
const rows=(j[Object.keys(j)[0]]||[]);
const exps=rows.map(r=>+String(r.expirationDate)).filter(Boolean).sort((a,b)=>a-b);
let pick=null;
const ge=exps.find(e=>e>=want);
pick=ge ?? exps.sort((a,b)=>Math.abs(a-want)-Math.abs(b-want))[0];
if (pick) process.stdout.write(String(pick));
')"

if [[ -z "${FUT_EXP:-}" ]]; then
  echo "[error] Could not pick a FUT from /trsrv/futures"
  head -c 800 "$tmp/fut_list.json" | sed 's/"/\\"/g'
  echo
  exit 2
fi

FUT_CONID="$(node -e '
const fs=require("fs");
const want=+'"$FUT_EXP"';
const j=JSON.parse(fs.readFileSync("'$tmp'/fut_list.json","utf8"));
const rows=(j[Object.keys(j)[0]]||[]);
const hit=rows.find(r=>+String(r.expirationDate)===want) || rows.find(r=>+String(r.expirationDate)===want);
if (hit && hit.conid) process.stdout.write(String(hit.conid));
')"

if [[ -z "${FUT_CONID:-}" ]]; then
  echo "[error] Could not find FUT conid for expirationDate=$FUT_EXP"
  exit 2
fi

echo "[info] FUT chosen: conid=$FUT_CONID  expirationDate=$FUT_EXP  → MONTH=$MONTH"
echo

# ---- 2) (optional) look at available strikes for debugging ----
echo "[info] /iserver/secdef/strikes (FOP) for FUT=$FUT_CONID month=$MONTH on $EXCH ..."
curl -ksS "$HOST/v1/api/iserver/secdef/strikes?conid=$FUT_CONID&sectype=FOP&month=$MONTH&exchange=$EXCH" > "$tmp/strikes.json" || true
node -e '
const fs=require("fs"); try{
 const j=JSON.parse(fs.readFileSync("'$tmp'/strikes.json","utf8"));
 const calls=(j.call||[]).slice(0,5), puts=(j.put||[]).slice(0,5);
 console.log("[diag] sample calls:", calls.join(", "));
 console.log("[diag] sample puts :", puts.join(", "));
}catch(e){ console.log("[diag] strikes payload not available"); }
'

# ---- 3) resolve the OPTION conid via secdef/info (this returns actual conids for the FOP) ----
#     IMPORTANT: pass FUT conid (underlying), sectype=FOP, month=YYYYMM, exchange, strike, right
echo
echo "[info] /iserver/secdef/info (FOP) for FUT=$FUT_CONID month=$MONTH right=$RIGHT strike=$STRIKE on $EXCH ..."
curl -ksS "$HOST/v1/api/iserver/secdef/info?conid=$FUT_CONID&sectype=FOP&month=$MONTH&exchange=$EXCH&strike=$STRIKE&right=$RIGHT" > "$tmp/info.json" || true

OPT_CONID="$(node -e '
const fs=require("fs"); try{
 const a=JSON.parse(fs.readFileSync("'$tmp'/info.json","utf8"));
 if(Array.isArray(a)){
   const o=a.find(x=>x.conid);
   if(o) process.stdout.write(String(o.conid));
 }
}catch(e){}')"

if [[ -z "${OPT_CONID:-}" ]]; then
  echo "[error] Could not resolve FOP conid for $OCC via secdef/info."
  echo "Payload head:"; head -c 800 "$tmp/info.json"; echo
  exit 3
fi

echo "[ok] FOP conid = $OPT_CONID"
echo

# ---- 4) quick snapshot sanity check ----
echo "[info] Snapshot for $OPT_CONID (fields: $FIELDS) ..."
curl -ksS "$HOST/v1/api/iserver/marketdata/snapshot?conids=$OPT_CONID&fields=$FIELDS" \
| node -e '
let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
 try{
  const j=JSON.parse(d)[0]||{};
  const num=k=>j[k]!=null?Number(String(j[k]).replace(/^C/,"")):null;
  const out={bid:num("84"), ask:num("85"), mid:null, last:num("31"), raw:j};
  if(out.bid!=null&&out.ask!=null) out.mid=(out.bid+out.ask)/2;
  console.log(JSON.stringify(out,null,2));
 }catch(e){ console.error("bad json"); }
})'
echo

# ---- 5) (optional) seed/subscribe into your flow server ----
if [[ "${SEED_WATCHLIST:-1}" == "1" ]]; then
  echo "[info] Seeding watchlist on $SRV ..."
  curl -ksS -X POST "$SRV/watchlist/options" -H 'Content-Type: application/json' \
    -d "{\"underlying\":\"/$ROOT\",\"expiration\":\"$DATE\",\"strike\":$STRIKE,\"right\":\"$RIGHT\"}" || true
  echo
  echo "[hint] WS should begin emitting 'option_quotes' for $ROOT $DATE $RIGHT $STRIKE if your server is wired to subscribe."
fi

