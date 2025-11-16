#!/usr/bin/env bash
set -euo pipefail

# ===== Args / defaults =====
OCC="${1:?Usage: ./fop_snap4.sh 'ES|YYYY-MM-DD|C|6800' [EXCHANGE]'}"
EXCH="${2:-GLOBEX}"
HOST="${HOST:-https://127.0.0.1:5000}"
FIELDS="${FIELDS:-31,84,85,86,87,88,722}"

# ===== Parse OCC =====
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"

echo "OCC      : $OCC"
echo "ROOT     : $ROOT"
echo "DATE/YMD : $DATE / $YMD"
echo "RIGHT    : $RIGHT"
echo "STRIKE   : $STRIKE"
echo "EXCH     : $EXCH"
echo "HOST     : $HOST"
echo

# ===== Helpers =====
http_post_json() { curl -ksS -X POST "$1" -H 'Content-Type: application/json' -d "$2"; }
http_get()       { curl -ksS "$1"; }

# ===== Temp dir & helper scripts =====
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# verify_array.js: ensure input is a JSON array
cat >"$TMP/verify_array.js" <<'JS'
const fs = require('fs');
let d = '';
process.stdin.on('data', c=>d+=c).on('end', ()=>{
  try { const x = JSON.parse(d); if (!Array.isArray(x)) process.exit(3); }
  catch { process.exit(2); }
});
JS

# extract_conids.js: output CSV of conids from array
cat >"$TMP/extract_conids.js" <<'JS'
let d=''; process.stdin.on('data',c=>d+=c).on('end', ()=>{
  const rows = JSON.parse(d);
  const out = [];
  for (const r of rows) if (r && (r.conid!=null)) out.push(String(r.conid));
  process.stdout.write(out.join(','));
});
JS

# pick_hit.js: read contract info JSON, decide if it matches env(YMD, RIGHT, STRIKE)
cat >"$TMP/pick_hit.js" <<'JS'
let d=''; process.stdin.on('data',c=>d+=c).on('end', ()=>{
  if (!d.trim()) process.exit(2);
  let j;
  try { j = JSON.parse(d); } catch { process.exit(3); }
  const r = Array.isArray(j) ? (j[0] || {}) : (j || {});
  const ymd = process.env.YMD;
  const right = process.env.RIGHT;
  const strike = +process.env.STRIKE;

  const secType = r.secType || r.sectype || r.sec_type;
  const tClass  = r.tradingClass || r.tradingclass || r.trading_class || r.symbol;
  const gotRight = r.right || r.optRight || r.optionRight || r.rightType;
  const gotStrike = +(r.strike ?? r.optStrike ?? r.optionStrike ?? NaN);

  const dt = String(r.maturityDate ?? r.lastTradeDate ?? r.expiry ?? r.maturity ?? '');
  const dt2 = dt.replace(/-/g, '');

  const ok = (secType === 'FOP')
          && (['ES','EW','ESW','EW1','EW2'].includes(String(tClass||'')))
          && (dt2 === ymd)
          && (String(gotRight||'') === right)
          && (gotStrike === strike);

  if (ok) process.stdout.write('HIT');
});
JS

# snap_parse.js: print bid/ask/mid/last from snapshot
cat >"$TMP/snap_parse.js" <<'JS'
let d=''; process.stdin.on('data',c=>d+=c).on('end', ()=>{
  const arr = JSON.parse(d);
  const j = Array.isArray(arr) ? (arr[0] || {}) : {};
  const num = k => (j[k] != null) ? Number(String(j[k]).replace(/^C/, '')) : null;
  const bid = num('84'), ask = num('85'), last = num('31');
  const mid = (bid!=null && ask!=null) ? (bid+ask)/2 : null;
  console.log(JSON.stringify({ bid, ask, mid, last, raw: j }, null, 2));
});
JS

# ===== 0) Set market data type (best-effort) =====
echo "[info] Setting market data type to 1 (live, if entitled)…"
http_post_json "$HOST/v1/api/iserver/marketdata/type" '{"marketDataType":1}' >/dev/null 2>&1 || true

# ===== 1) Get FOP candidates =====
echo "[info] Fetching FOP secdefs for $ROOT on $EXCH…"
SECDEF_JSON="$(http_post_json "$HOST/v1/api/iserver/secdef/search" "{\"symbol\":\"$ROOT\",\"secType\":\"FOP\",\"exchange\":\"$EXCH\"}")"

# Ensure array
echo "$SECDEF_JSON" | node "$TMP/verify_array.js" || { echo "[error] secdef/search did not return an array."; exit 1; }

# CSV conids
CONIDS_CSV="$(echo "$SECDEF_JSON" | node "$TMP/extract_conids.js")"
if [[ -z "$CONIDS_CSV" ]]; then
  echo "[error] No FOP candidates found (conids empty)."
  exit 1
fi

echo "[info] Resolving OCC to conid…"
MATCH_CONID=""

# ===== 2) Loop each conid -> contract info -> match =====
IFS=',' read -r -a CONIDS <<< "$CONIDS_CSV"
for C in "${CONIDS[@]}"; do
  INFO_JSON="$(http_get "$HOST/v1/api/iserver/contract/$C/info" || true)"
  if echo "$INFO_JSON" | YMD="$YMD" RIGHT="$RIGHT" STRIKE="$STRIKE" node "$TMP/pick_hit.js" | grep -q '^HIT$'; then
    MATCH_CONID="$C"
    break
  fi
done

if [[ -z "$MATCH_CONID" ]]; then
  echo "[error] Could not resolve conid. First few rows from secdef/search:"
  echo "$SECDEF_JSON" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const r=JSON.parse(d); console.log(JSON.stringify(r.slice(0,5),null,2));})'
  exit 2
fi

echo "[ok] Match: conid=$MATCH_CONID"
echo

# ===== 3) Snapshot =====
echo "[info] Snapshot fields: $FIELDS"
SNAP_JSON="$(http_get "$HOST/v1/api/iserver/marketdata/snapshot?conids=$MATCH_CONID&fields=$FIELDS")"
echo "$SNAP_JSON" | node "$TMP/snap_parse.js"

