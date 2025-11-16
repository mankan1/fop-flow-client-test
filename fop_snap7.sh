#!/usr/bin/env bash
# fop_snap7.sh — Resolve ES FOP OCC -> conid -> snapshot (IBKR Web API)
# Usage: bash ./fop_snap7.sh 'ES|YYYY-MM-DD|C|6800'  [EXCH=GLOBEX]
set -eo pipefail

OCC="$1"; EXCH_IN="${2:-GLOBEX}"
HOST="${HOST:-https://127.0.0.1:5000}"
FIELDS="${FIELDS:-31,84,85,86,87,88,722}"

if [ -z "${OCC:-}" ]; then
  echo "Usage: bash ./fop_snap7.sh 'ES|YYYY-MM-DD|C|6800' [EXCH]" >&2
  exit 1
fi

ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"

echo "OCC      : $OCC"
echo "ROOT     : $ROOT"
echo "DATE/YMD : $DATE / $YMD"
echo "RIGHT    : $RIGHT"
echo "STRIKE   : $STRIKE"
echo "EXCH(req): ${EXCH_IN}"
echo "HOST     : $HOST"
echo

TMP="$(mktemp -d -t fopsnap.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT

# ---------- tiny node helpers ----------
cat >"$TMP/verify_array.js" <<'JS'
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{try{
  const x=JSON.parse(d); if(!Array.isArray(x)) process.exit(3);
}catch{process.exit(2)}});
JS

cat >"$TMP/extract_conids.js" <<'JS'
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
  const rows=JSON.parse(d)||[]; const out=[];
  for(const r of rows){ if(r && r.conid!=null) out.push(String(r.conid)); }
  process.stdout.write(out.join(','));
});
JS

cat >"$TMP/pick_hit.js" <<'JS'
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
  let j; try{ j=JSON.parse(d) }catch{ process.exit(3) }
  const r = Array.isArray(j) ? (j[0]||{}) : (j||{});
  const ymd=process.env.YMD, right=process.env.RIGHT, strike=+process.env.STRIKE;

  const secType   = r.secType || r.sectype;
  const tClass    = r.tradingClass || r.symbol;
  const gotRight  = r.right || r.optRight || r.rightType;
  const gotStrike = +(r.strike ?? r.optStrike ?? NaN);
  const dtRaw     = (r.maturityDate ?? r.lastTradeDate ?? r.expiry ?? r.maturity ?? '')+'';
  const dtCompact = dtRaw.replace(/-/g,'');

  const ok = (secType==='FOP')
          && (['ES','EW','ESW','EW1','EW2'].includes(String(tClass||'')))
          && (dtCompact===ymd)
          && (String(gotRight||'')===right)
          && (gotStrike===strike);

  if(ok) process.stdout.write('HIT');
});
JS

cat >"$TMP/snap_parse.js" <<'JS'
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
  const arr=JSON.parse(d)||[];
  const j = Array.isArray(arr) ? (arr[0]||{}) : {};
  const num=k=> (j[k]!=null) ? Number(String(j[k]).replace(/^C/,'')) : null;
  const bid=num('84'), ask=num('85'), last=num('31');
  const mid=(bid!=null && ask!=null) ? (bid+ask)/2 : null;
  console.log(JSON.stringify({bid,ask,mid,last,raw:j},null,2));
});
JS

cat >"$TMP/pretty_slice.js" <<'JS'
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
  const rows=JSON.parse(d)||[];
  const pick = rows.slice(0,20).map(r=>({
    conid:r.conid, secType:r.secType, symbol:r.symbol,
    tradingClass:r.tradingClass,
    maturityDate:r.maturityDate ?? r.lastTradeDate ?? r.expiry ?? r.maturity,
    right:r.right, strike:r.strike
  }));
  console.log(JSON.stringify(pick,null,2));
});
JS

# ---------- 0) live data type (best-effort) ----------
echo "[info] Setting market data type to 1 (live, if entitled)…"
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/type" \
  -H 'Content-Type: application/json' \
  -d '{"marketDataType":1}' >/dev/null 2>&1 || true
echo

# ---------- 1) search across exchange candidates ----------
EXCHS=("$EXCH_IN" "CME" "")
MATCH_CONID=""

for EXCH in "${EXCHS[@]}"; do
  [ -z "$EXCH" ] && ECHO_EX="(no exchange)" || ECHO_EX="$EXCH"
  echo "[info] Fetching FOP secdefs for $ROOT on $ECHO_EX…"

  BODY="{\"symbol\":\"$ROOT\",\"secType\":\"FOP\""
  if [ -n "$EXCH" ]; then BODY="$BODY,\"exchange\":\"$EXCH\""; fi
  BODY="$BODY}"

  curl -ksS -X POST "$HOST/v1/api/iserver/secdef/search" \
    -H 'Content-Type: application/json' \
    -d "$BODY" > "$TMP/secdef.json" || true

  if ! node "$TMP/verify_array.js" < "$TMP/secdef.json" ; then
    echo "[warn] secdef/search returned non-array, trying next exchange…"
    continue
  fi

  node "$TMP/extract_conids.js" < "$TMP/secdef.json" > "$TMP/conids.csv"
  if [ ! -s "$TMP/conids.csv" ]; then
    echo "[warn] No conids for $ECHO_EX; trying next…"
    continue
  fi
  tr ',' '\n' < "$TMP/conids.csv" > "$TMP/conids.txt"

  echo "[info] Resolving OCC to conid…"
  while IFS= read -r C; do
    [ -z "$C" ] && continue
    curl -ksS "$HOST/v1/api/iserver/contract/$C/info" > "$TMP/info.json" || true
    if YMD="$YMD" RIGHT="$RIGHT" STRIKE="$STRIKE" node "$TMP/pick_hit.js" < "$TMP/info.json" | grep -q '^HIT$'; then
      MATCH_CONID="$C"; break
    fi
  done < "$TMP/conids.txt"

  [ -n "$MATCH_CONID" ] && break
done

if [ -z "$MATCH_CONID" ]; then
  echo "[error] Could not resolve conid. First few secdef rows:"
  node "$TMP/pretty_slice.js" < "$TMP/secdef.json"
  exit 2
fi

echo "[ok] Match: conid=$MATCH_CONID"
echo

# ---------- 2) snapshot ----------
echo "[info] Snapshot fields: $FIELDS"
curl -ksS "$HOST/v1/api/iserver/marketdata/snapshot?conids=$MATCH_CONID&fields=$FIELDS" > "$TMP/snap.json"
node "$TMP/snap_parse.js" < "$TMP/snap.json"

