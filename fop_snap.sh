#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./fop_snap.sh "ES|2025-11-14|C|6800" [GLOBEX]
#
# Env you can override:
#   HOST=https://127.0.0.1:5000
#   FIELDS=31,84,85,86,87,88,722

OCC="${1:-ES|2025-11-14|C|6800}"
EXCH="${2:-GLOBEX}"

HOST="${HOST:-https://127.0.0.1:5000}"
FIELDS="${FIELDS:-31,84,85,86,87,88,722}"

# ---- Parse OCC into parts ----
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

# ---- Make sure market data type is set (ignore failure) ----
echo "[info] Setting market data type to 1 (live, if entitled)…"
curl -ks -X POST "$HOST/v1/api/iserver/marketdata/type/1" >/dev/null || true

# ---- Pull FOP secdefs for ROOT/EXCH ----
echo "[info] Fetching FOP secdefs for $ROOT on $EXCH…"
SECDEF_JSON="$(curl -ks -X POST "$HOST/v1/api/iserver/secdef/search" \
  -H 'Content-Type: application/json' \
  -d "{\"symbol\":\"$ROOT\",\"secType\":\"FOP\",\"exchange\":\"$EXCH\"}")"

# ---- Resolve to a conid with robust matching (no jq) ----
echo "[info] Resolving OCC to conid…"

CONID="$(
  SECDEF_JSON="$SECDEF_JSON" YMD="$YMD" RIGHT="$RIGHT" STRIKE="$STRIKE" node <<'JS'
const rows = JSON.parse(process.env.SECDEF_JSON || "[]");
const ymd     = process.env.YMD;
const right   = process.env.RIGHT;
const strikeN = Number(process.env.STRIKE);

// 1) Exact match: secType=FOP, same date/right/strike
let hit = rows.find(r =>
  r.secType === "FOP" &&
  String(r.maturityDate || r.lastTradeDate || r.maturity || "") === ymd &&
  r.right === right &&
  Number(r.strike) === strikeN
);

// 2) If not found, relax date (nearest by absolute delta) but keep right/strike
if (!hit) {
  const cands = rows
    .filter(r => r.secType === "FOP" && r.right === right && Number(r.strike) === strikeN)
    .map(r => ({ r, md: Number(r.maturityDate || r.lastTradeDate || r.maturity || 0) }));
  if (cands.length) {
    const y = Number(ymd);
    cands.sort((a, b) => Math.abs(a.md - y) - Math.abs(b.md - y));
    hit = cands[0].r;
    console.error(`[warn] Exact date not found. Using nearest maturity ${cands[0].md}.`);
  }
}

// 3) If still not found, show a hint and exit
if (!hit) {
  console.error("NO MATCH — try listing available maturities/strikes and re-run with a valid date/strike.");
  process.exit(2);
}

process.stdout.write(String(hit.conid));
JS
)"

if [[ -z "${CONID:-}" ]]; then
  echo "[error] Could not resolve conid." >&2
  # Optional: list quick menu (maturity/right/strike/tradingClass/conid) to help you pick
  echo "[hint] Available (first 200) contracts:" >&2
  echo "$SECDEF_JSON" | node <<'JS'
try{
  const rows = JSON.parse(require('fs').readFileSync(0,'utf8')||"[]");
  rows.filter(r=>r.secType==="FOP").slice(0,200).forEach(r=>{
    const md = r.maturityDate || r.lastTradeDate || r.maturity || "";
    console.log([md, r.right, r.strike, r.tradingClass, r.conid].join("\t"));
  });
}catch(e){ console.error("bad json"); }
JS
  exit 1
fi

echo "[ok] CONID: $CONID"
echo

# ---- Snapshot the option ----
echo "[info] Snapshotting fields: $FIELDS"
RESP="$(curl -ks "$HOST/v1/api/iserver/marketdata/snapshot?conids=$CONID&fields=$FIELDS")"

echo "$RESP" | node <<'JS'
let d = "";
process.stdin.on("data", c => d += c).on("end", () => {
  try {
    const arr = JSON.parse(d) || [];
    const j = arr[0] || {};
    const num = k => (j[k] != null ? Number(String(j[k]).replace(/^C/, "")) : null);
    const bid = num("84"), ask = num("85"), last = num("31");
    const mid = (bid != null && ask != null) ? (bid + ask) / 2 : null;
    const out = { bid, ask, mid, last, raw: j };
    console.log(JSON.stringify(out, null, 2));
  } catch (e) {
    console.error("bad json");
    process.exit(1);
  }
});
JS

