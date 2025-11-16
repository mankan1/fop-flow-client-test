#!/usr/bin/env bash
# fop_snap.sh
# Requires bash (not zsh)
set -euo pipefail

# Refuse to run under zsh if invoked as `zsh fop_snap.sh`
if [[ -n "${ZSH_VERSION:-}" ]]; then
  echo "[error] Please run with bash:  bash $0 \"$@\"" >&2
  exit 1
fi

# Usage:
#   bash fop_snap.sh "ES|2025-11-14|C|6800" [GLOBEX]
# Optional env: HOST=https://127.0.0.1:5000  FIELDS=31,84,85,86,87,88,722

OCC="${1:-ES|2025-11-14|C|6800}"
EXCH="${2:-GLOBEX}"

HOST="${HOST:-https://127.0.0.1:5000}"
FIELDS="${FIELDS:-31,84,85,86,87,88,722}"

# ---- Parse OCC ----
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"

echo "OCC      : ${OCC}"
echo "ROOT     : ${ROOT}"
echo "DATE/YMD : ${DATE} / ${YMD}"
echo "RIGHT    : ${RIGHT}"
echo "STRIKE   : ${STRIKE}"
echo "EXCH     : ${EXCH}"
echo "HOST     : ${HOST}"
echo

echo "[info] Setting market data type to 1 (live, if entitled)…"
curl -ks -X POST "${HOST}/v1/api/iserver/marketdata/type/1" >/dev/null || true

echo "[info] Fetching FOP secdefs for ${ROOT} on ${EXCH}…"
SECDEF_JSON="$(
  curl -ks -X POST "${HOST}/v1/api/iserver/secdef/search" \
    -H 'Content-Type: application/json' \
    -d "{\"symbol\":\"${ROOT}\",\"secType\":\"FOP\",\"exchange\":\"${EXCH}\"}"
)"

echo "[info] Resolving OCC to conid…"
CONID="$(
  HOST="${HOST}" YMD="${YMD}" RIGHT="${RIGHT}" STRIKE="${STRIKE}" \
  node <<'JS' 2>/dev/null
const fs = require('fs');
const rows = JSON.parse(process.env.SECDEF_JSON || fs.readFileSync(0,'utf8') || '[]');
const ymd = process.env.YMD, right = process.env.RIGHT, strikeN = Number(process.env.STRIKE);

// Exact match
let hit = rows.find(r =>
  r.secType === 'FOP' &&
  String(r.maturityDate || r.lastTradeDate || r.maturity || '') === ymd &&
  r.right === right &&
  Number(r.strike) === strikeN
);

// Nearest maturity fallback (same right & strike)
if (!hit) {
  const cands = rows
    .filter(r => r.secType === 'FOP' && r.right === right && Number(r.strike) === strikeN)
    .map(r => ({ r, md: Number(r.maturityDate || r.lastTradeDate || r.maturity || 0) }));
  if (cands.length) {
    const y = Number(ymd);
    cands.sort((a,b)=>Math.abs(a.md-y)-Math.abs(b.md-y));
    hit = cands[0].r;
    console.error(`[warn] Exact date not found. Using nearest maturity ${cands[0].md}.`);
  }
}

if (!hit) { console.error("NO_MATCH"); process.exit(2); }
process.stdout.write(String(hit.conid));
JS
  <<<"${SECDEF_JSON}"
)"

if [[ -z "${CONID}" ]]; then
  echo "[error] Could not resolve conid. Showing first few FOP rows:"
  printf '%s\n' "${SECDEF_JSON}" | node <<'JS'
try {
  const fs = require('fs');
  const rows = JSON.parse(fs.readFileSync(0,'utf8')||'[]');
  rows.filter(r=>r.secType==='FOP').slice(0,200).forEach(r=>{
    const md = r.maturityDate || r.lastTradeDate || r.maturity || '';
    console.log([md, r.right, r.strike, r.tradingClass, r.conid].join('\t'));
  });
} catch(e){ console.error('bad json'); }
JS
  exit 1
fi

echo "[ok] CONID: ${CONID}"
echo

echo "[info] Snapshotting fields: ${FIELDS}"
RESP="$(curl -ks "${HOST}/v1/api/iserver/marketdata/snapshot?conids=${CONID}&fields=${FIELDS}")"

printf '%s\n' "${RESP}" | node <<'JS'
let d=''; process.stdin.on('data',c=>d+=c).on('end',()=>{
  try{
    const arr = JSON.parse(d) || [];
    const j = arr[0] || {};
    const num = k => (j[k]!=null ? Number(String(j[k]).replace(/^C/,'')) : null);
    const bid=num('84'), ask=num('85'), last=num('31');
    const mid=(bid!=null&&ask!=null)?(bid+ask)/2:null;
    console.log(JSON.stringify({bid,ask,mid,last,raw:j},null,2));
  }catch(e){ console.error('bad json'); process.exit(1); }
});
JS
