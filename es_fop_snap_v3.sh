#!/usr/bin/env bash
set -euo pipefail

# =======================
# es_fop_snap_v3.sh
# =======================
# Usage:
#   ./es_fop_snap_v3.sh 'ES|2025-11-14|C|6800' [EXCHANGE]
#
# Env overrides:
#   HOST=https://127.0.0.1:5000   (IBGW REST base)
#   FUT_OVERRIDE=495512563        (force a known FUT conid; skips picker)
#
# Requires: curl, node
# No jq used.

OCC_INPUT="${1:?OCC like ES|YYYY-MM-DD|C|6800 required}"
EXCH="${2:-GLOBEX}"
HOST="${HOST:-https://127.0.0.1:5000}"

# Parse OCC
OCC="$OCC_INPUT"
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"                         # YYYYMMDD
MONTH_HINT="${YMD:0:6}"                   # YYYYMM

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

# 1) Market data type -> live (1)
echo "[info] Setting market data type to 1 (live) ..."
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/type?value=1" >/dev/null || true
echo

# 2) Pick an ES FUT whose expirationDate >= YMD, else closest by |exp-YMD|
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
          pick = ge[0]; // first >= want
          console.error("[diag] picked first >= YMD:", pick.exp);
        }else{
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
  # fallback when FUT_OVERRIDE used (unknown exp): use option month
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

# 3) Query strikes for that FUT and month
echo "[info] /iserver/secdef/strikes (FOP) for FUT=$FUT_CONID month=$MONTH on $EXCH ..."
curl -ksS -X POST "$HOST/v1/api/iserver/secdef/strikes" \
  -H 'Content-Type: application/json' \
  -d "{\"conid\":$FUT_CONID,\"sectype\":\"FOP\",\"month\":\"$MONTH\",\"exchange\":\"$EXCH\"}" \
  > "$TMP/strikes.json"

# IBKR usually returns like: { "call":[...], "put":[...], "maturityDates":[ "20251114", ... ] }  (shape can vary)
HAS_STRIKE_AND_EXP=$(
  node -e '
    const RIGHT = process.env.RIGHT;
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
        const expOk = Array.isArray(exps) ? exps.some(e => String(e) === YMD) : true; // tolerate if not provided

        process.stdout.write( (strikePresent && expOk) ? "OK" : "MISS" );
      }catch(e){
        process.stdout.write("MISS");
      }
    });
  ' RIGHT="$RIGHT" STRIKE="$STRIKE" YMD="$YMD" < "$TMP/strikes.json"
)

if [[ "$HAS_STRIKE_AND_EXP" != "OK" ]]; then
  echo "[warn] Desired $RIGHT

