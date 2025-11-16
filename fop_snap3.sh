#!/usr/bin/env bash
set -euo pipefail

OCC="${1:?Usage: ./fop_snap3.sh 'ES|YYYY-MM-DD|C|6800' [EXCHANGE]'}"
EXCH="${2:-GLOBEX}"
HOST="${HOST:-https://127.0.0.1:5000}"
FIELDS="${FIELDS:-31,84,85,86,87,88,722}"   # last, bid, ask, bid_size, ask_size, last_size, mark etc.

# ---- Parse OCC ----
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

# ---- Helpers ----
http_post_json() {
  local url="$1"
  local data="$2"
  curl -ksS -X POST "$url" -H 'Content-Type: application/json' -d "$data"
}

http_get() {
  local url="$1"
  curl -ksS "$url"
}

node_eval() { node -e "$1"; }

# ---- 0) Try to set live market data type (non-fatal) ----
echo "[info] Setting market data type to 1 (live, if entitled)…"
http_post_json "$HOST/v1/api/iserver/marketdata/type" '{"marketDataType":1}' >/dev/null 2>&1 || true

# ---- 1) Get FOP candidates (conids only) ----
echo "[info] Fetching FOP secdefs for $ROOT on $EXCH…"
SECDEF_JSON="$(http_post_json "$HOST/v1/api/iserver/secdef/search" "{\"symbol\":\"$ROOT\",\"secType\":\"FOP\",\"exchange\":\"$EXCH\"}")"

# Quick sanity: must be JSON array
node_eval 'const d=process.argv[1]; let x; try{x=JSON.parse(d)}catch(e){process.exit(2)} if(!Array.isArray(x)) process.exit(3)' \
  "$SECDEF_JSON" || { echo "[error] secdef/search did not return an array."; exit 1; }

# Extract conids as CSV using Node (no jq)
CONIDS_CSV="$(node -e '
const d=process.argv[1]; const rows=JSON.parse(d);
const out=[];
for(const r of rows){ if(r && r.conid) out.push(String(r.conid)); }
process.stdout.write(out.join(","));
' "$SECDEF_JSON")"

if [[ -z "${CONIDS_CSV}" ]]; then
  echo "[error] No FOP candidates found for $ROOT on $EXCH."
  exit 1
fi

echo "[info] Resolving OCC to conid…"

# ---- 2) For each conid, fetch /iserver/contract/{conid}/info and filter ----
MATCH_CONID=""
IFS=',' read -r -a CONIDS <<< "$CONIDS_CSV"

for C in "${CONIDS[@]}"; do
  INFO_JSON="$(http_get "$HOST/v1/api/iserver/contract/$C/info" || true)"
  # Filter in Node: accept multiple possible field names IBKR may use
  HIT="$(node -e '
    const info_raw=process.argv[1];
    if(!info_raw){ process.exit(2); }
    let j; try{ j=JSON.parse(info_raw); }catch(e){ process.exit(3); }
    // Some responses are wrapped; normalize:
    const r = Array.isArray(j) ? (j[0]||{}) : (j||{});
    const ymd   = process.env.YMD;
    const right = process.env.RIGHT;
    const strike= +process.env.STRIKE;

    // Try to read details in a tolerant way:
    const secType = r.secType || r.sectype || r.sec_type;
    const tClass  = r.tradingClass || r.tradingclass || r.trading_class || r.symbol;
    const gotRight= r.right || r.optRight || r.optionRight || r.rightType;
    const gotStrike = +(r.strike ?? r.optStrike ?? r.optionStrike ?? NaN);

    // Date fields IB sometimes uses:
    const dt  = String(r.maturityDate ?? r.lastTradeDate ?? r.expiry ?? r.maturity ?? "");
    const dt2 = dt.replace(/-/g,""); // normalize XXXX-XX-XX -> XXXXXXXXX

    const ok = (secType==="FOP")
            && (["ES","EW","ESW","EW1","EW2"].includes(String(tClass||"")))
            && (dt2===ymd)
            && (String(gotRight||"")===right)
            && (gotStrike===strike);

    if(ok){ process.stdout.write("HIT"); }
  ' <<< "$INFO_JSON")" || true

  if [[ "$HIT" == "HIT" ]]; then
    MATCH_CONID="$C"
    break
  fi
done

if [[ -z "${MATCH_CONID}" ]]; then
  echo "[error] Could not resolve conid. Showing first few FOP rows:"
  # Pretty-print a small sample so you can eyeball fields without jq
  node -e '
    const rows=JSON.parse(process.argv[1]);
    console.log(JSON.stringify(rows.slice(0,5), null, 2));
  ' "$SECDEF_JSON"
  exit 2
fi

echo "[ok] Match: conid=$MATCH_CONID"
echo

# ---- 3) Snapshot ----
echo "[info] Snapshot fields: $FIELDS"
SNAP_JSON="$(http_get "$HOST/v1/api/iserver/marketdata/snapshot?conids=$MATCH_CONID&fields=$FIELDS")"

# Clean display (no jq) — compute bid/ask/mid/last
node -e '
const j=JSON.parse(process.argv[1])[0]||{};
const num = k => j[k]!=null ? Number(String(j[k]).replace(/^C/, "")) : null;
const bid=num("84"), ask=num("85"), last=num("31");
const mid=(bid!=null && ask!=null) ? (bid+ask)/2 : null;
const out = { bid, ask, mid, last, raw: j };
console.log(JSON.stringify(out,null,2));
' "$SNAP_JSON"

