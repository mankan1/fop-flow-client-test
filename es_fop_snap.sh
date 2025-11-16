#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./es_fop_snap.sh 'ES|YYYY-MM-DD|C|6800' [EXCH] [HOST]
# Defaults:
#   EXCH = GLOBEX
#   HOST = https://127.0.0.1:5000   (IBKR Client Portal Gateway)
#
# What it does:
#  1) Parses OCC → ROOT/DATE/YMD/RIGHT/STRIKE
#  2) /iserver/marketdata/type → 1 (ignore failures)
#  3) /trsrv/futures?symbols=ROOT → pick FUT with expirationDate >= YMD
#  4) /iserver/secdef/strikes?conid=FUT_CONID&sectype=FOP&month=YYYYMM&exchange=EXCH
#  5) Walk payload to find exact (expiry==YMD, right, strike) → FOP CONID
#  6) Snapshot fields for that CONID (prints bid/ask/mid/last)

OCC="${1:?usage: $0 'ES|YYYY-MM-DD|C|6800' [EXCH] [HOST]}"
EXCH="${2:-GLOBEX}"
HOST="${3:-https://127.0.0.1:5000}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# -------- Parse OCC --------
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"

echo "OCC       : $OCC"
echo "ROOT      : $ROOT"
echo "EXPIRY    : $DATE ($YMD)"
echo "RIGHT     : $RIGHT"
echo "STRIKE    : $STRIKE"
echo "EXCH(req) : $EXCH"
echo "HOST      : $HOST"
echo

# -------- Ensure market data type 1 (won't fail script) --------
echo "[info] Setting market data type to 1 (live) ..."
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/type" \
  -H 'Content-Type: application/json' \
  -d '{"marketDataType":1}' >/dev/null || true
echo

# -------- Resolve FUT that carries this weekly (exp >= YMD) --------
echo "[info] Resolving $ROOT FUT carrying $DATE via /trsrv/futures ..."
curl -ksS "$HOST/v1/api/trsrv/futures?symbols=$ROOT" > "$TMP/fut_list.json"

# Node filter to pick the smallest expirationDate >= YMD (no jq)
if ! node -e '
const want = +process.env.YMD;
let d=""; process.stdin.on("data", c=>d+=c).on("end", ()=>{
  try{
    const j = JSON.parse(d);
    const rows = Array.isArray(j[process.env.ROOT]) ? j[process.env.ROOT] : [];
    const cand = rows
      .map(r => ({ conid: r.conid, exp: +String(r.expirationDate||"") }))
      .filter(r => r.conid && r.exp)
      .sort((a,b)=>a.exp-b.exp)
      .find(r => r.exp >= want);
    if (!cand) process.exit(2);
    process.stdout.write(JSON.stringify(cand));
  }catch(e){ process.exit(1); }
});
' YMD="$YMD" ROOT="$ROOT" < "$TMP/fut_list.json" > "$TMP/fut_pick.json"
then
  echo "[error] Could not pick a FUT for $DATE from /trsrv/futures"
  echo "Payload head:"; head -120 "$TMP/fut_list.json"
  exit 1
fi

FUT_CONID="$(node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d);process.stdout.write(String(j.conid||""))})' < "$TMP/fut_pick.json")"
FUT_EXP="$(  node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d);process.stdout.write(String(j.exp  ||""))})' < "$TMP/fut_pick.json")"

if [[ -z "$FUT_CONID" || -z "$FUT_EXP" ]]; then
  echo "[error] FUT resolve produced empty values:"
  cat "$TMP/fut_pick.json"
  exit 1
fi

MONTH="${FUT_EXP:0,6}" 2>/dev/null || MONTH="${FUT_EXP:0:6}"  # bash vs zsh safety
MONTH="${MONTH:-${FUT_EXP:0:6}}"

echo "[info] FUT picked: conid=$FUT_CONID  expirationDate=$FUT_EXP  → MONTH=$MONTH"
echo

# -------- Pull FOP strikes for that FUT+month on EXCH --------
echo "[info] Fetching FOP strikes for FUT conid=$FUT_CONID, month=$MONTH on $EXCH ..."
curl -ksS "$HOST/v1/api/iserver/secdef/strikes?conid=$FUT_CONID&sectype=FOP&month=$MONTH&exchange=$EXCH" > "$TMP/strikes.json"

# -------- Resolve exact OCC → FOP conid (walk any nested arrays) --------
if ! CONID="$(
  node -e '
const wantYmd = process.env.YMD;
const wantRt  = String(process.env.RIGHT||"").toUpperCase();
const wantK   = +process.env.STRIKE;
let d=""; process.stdin.on("data", c=>d+=c).on("end", ()=>{
  try{
    const root = JSON.parse(d);
    const hits = [];
    const walk = (x) => {
      if (!x || typeof x!=="object") return;
      if (Array.isArray(x)) { x.forEach(walk); return; }
      const hasCand = ("strike" in x) && ("right" in x) &&
                      (("expiry" in x)||("maturity" in x)||("maturityDate" in x));
      if (hasCand) hits.push(x);
      for (const k of Object.keys(x)) walk(x[k]);
    };
    walk(root);
    const norm = (r) => ({
      conid:  r.conid,
      right:  String(r.right||"").toUpperCase(),
      strike: +r.strike,
      ymd:    String(r.expiry||r.maturity||r.maturityDate||"")
    });
    const match = hits.map(norm).find(r =>
      r.conid && r.ymd===wantYmd && r.right===wantRt && r.strike===wantK
    );
    if (!match) process.exit(2);
    process.stdout.write(String(match.conid));
  }catch(e){ process.exit(1); }
});
' YMD="$YMD" RIGHT="$RIGHT" STRIKE="$STRIKE" < "$TMP/strikes.json"
)"; then
  echo "[error] Could not resolve FOP conid for $OCC"
  echo "Strikes payload head:"; head -200 "$TMP/strikes.json"
  exit 1
fi

echo "[ok] FOP conid for $OCC → $CONID"
echo

# -------- Snapshot (fields: 31=last,84=bid,85=ask, 86/87 sizes, 88, 722) --------
FIELDS="31,84,85,86,87,88,722"
echo "[info] Snapshot for FOP conid=$CONID ..."
curl -ksS "$HOST/v1/api/iserver/marketdata/snapshot?conids=$CONID&fields=$FIELDS" \
| node -e '
let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
  try{
    const j=(JSON.parse(d)||[])[0]||{};
    const num = k => j[k]!=null ? Number(String(j[k]).replace(/^C/,"")) : null;
    const bid=num("84"), ask=num("85"), last=num("31");
    const mid=(bid!=null && ask!=null) ? (bid+ask)/2 : null;
    console.log(JSON.stringify({bid,ask,mid,last,raw:j},null,2));
  }catch(e){ console.error("bad json"); process.exit(1); }
})'

echo
# -------- Optional: subscribe for streaming (uncomment if your server expects it) --------
# echo "[info] Subscribing FUT and FOP for streaming ..."
# curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/subscribe" \
#   -H 'Content-Type: application/json' \
#   -d "{\"conids\":\"$FUT_CONID,$CONID\"}"
# echo
# echo "[hint] If your Node WS server reads IB prints/quotes, keep it running; this script only resolves & (optionally) subscribes."

