#!/usr/bin/env bash
# Resolve ES FOP OCC -> FUT conid -> FOP conid -> snapshot (IBKR Web API)
# Usage: bash ./fop_snap8.sh 'ES|YYYY-MM-DD|C|6800' [EXCH]
# Requires: curl, node (no jq)
set -eo pipefail

OCC="$1"; EXCH_IN="${2:-GLOBEX}"
HOST="${HOST:-https://127.0.0.1:5000}"
FIELDS="${FIELDS:-31,84,85,86,87,88,722}"

if [ -z "${OCC:-}" ]; then
  echo "Usage: bash ./fop_snap8.sh 'ES|YYYY-MM-DD|C|6800' [EXCH]" >&2
  exit 1
fi

# -------- parse OCC --------
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"
MONTH="${YMD:0:6}"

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
cat >"$TMP/is_array.js" <<'JS'
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{try{
  const x=JSON.parse(d); if(!Array.isArray(x)) process.exit(2);
}catch(e){process.exit(1);}});
JS

cat >"$TMP/extract_conids.js" <<'JS'
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
  const rows=JSON.parse(d)||[]; const out=[];
  for(const r of rows){ if(r && r.conid!=null) out.push(String(r.conid)); }
  process.stdout.write(out.join(','));
});
JS

cat >"$TMP/pick_fut_for_month.js" <<'JS'
/*
 Pick a FUT conid whose month (yyyyMM) matches env.MONTH.
 Prefer tradingClass 'ES' but accept symbol/localSymbol starting with ES.
*/
const month = process.env.MONTH || '';
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
  let rows; try{ rows=JSON.parse(d)||[] }catch{ process.exit(3) }
  function monthOf(r){
    const raw = (r.maturityDate || r.lastTradeDate || r.expiry || r.maturity || '')+'';
    return raw.replace(/-/g,'').slice(0,6);
  }
  for(const r of rows){
    if(!r) continue;
    const st = r.secType || r.sectype;
    if(st!=='FUT') continue;
    const m = monthOf(r);
    if(m!==month) continue;
    const tClass = (r.tradingClass||'')+'';
    const sym = (r.symbol||'')+'';
    const ls  = (r.localSymbol||'')+'';
    const okTc = tClass==='ES';
    const okSym = sym==='ES' || ls.startsWith('ES');
    if(okTc || okSym){
      process.stdout.write(String(r.conid));
      return;
    }
  }
});
JS

cat >"$TMP/find_fop_in_strikes.js" <<'JS'
/*
 Input: strikes payload from /iserver/secdef/strikes
 Env: YMD, RIGHT, STRIKE
 Output: the FOP conid (write to stdout) if found
 Accepts structures like:
  - { expirations:[{expiry:'YYYY-MM-DD', call:[{strike,conid}], put:[...] }], ... }
  - or flat { chains:[{expiry:'YYYY-MM-DD', right:'C', strikes:[{strike,conid}]}], ... }
  - or an array of option records with fields (fallback)
*/
const ymd = process.env.YMD;
const right = process.env.RIGHT;
const strike = +process.env.STRIKE;
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
  let j; try{ j=JSON.parse(d) }catch{ process.exit(3) }

  function tryExpirations(obj){
    const exps = obj && (obj.expirations || obj. Expirations || []);
    if(!Array.isArray(exps)) return null;
    for(const e of exps){
      const exp = (e.expiry || e.maturity || e.lastTradeDate || '').replace(/-/g,'');
      if(exp!==ymd) continue;
      const scan = (arr)=>Array.isArray(arr)?arr.find(x=>+x.strike===strike && x.conid!=null):null;
      if(right==='C'){
        const hit = scan(e.call || e.calls);
        if(hit) return hit.conid;
      }else if(right==='P'){
        const hit = scan(e.put || e.puts);
        if(hit) return hit.conid;
      }
    }
    return null;
  }

  function tryChains(obj){
    const ch = obj && (obj.chains || []);
    if(!Array.isArray(ch)) return null;
    for(const c of ch){
      const exp = (c.expiry || c.maturity || '').replace(/-/g,'');
      if(exp!==ymd) continue;
      const r = (c.right || c.optRight || '').toUpperCase();
      if(r!==right) continue;
      const ss = c.strikes || [];
      for(const s of ss){
        if(+s.strike===strike && s.conid!=null) return s.conid;
      }
    }
    return null;
  }

  function tryFlatArray(arr){
    if(!Array.isArray(arr)) return null;
    for(const r of arr){
      const exp = (r.expiry || r.maturityDate || r.lastTradeDate || r.maturity || '').replace(/-/g,'');
      const rr  = (r.right || r.optRight || '').toUpperCase();
      const st  = + (r.strike ?? r.optStrike ?? NaN);
      if(exp===ymd && rr===right && st===strike && r.conid!=null) return r.conid;
    }
    return null;
  }

  let conid = null;
  conid = conid || tryExpirations(j);
  conid = conid || tryChains(j);
  conid = conid || (Array.isArray(j) ? tryFlatArray(j) : null);

  if(conid!=null) process.stdout.write(String(conid));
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

cat >"$TMP/pretty_rows.js" <<'JS'
let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
  let rows; try{ rows=JSON.parse(d)||[] }catch{ rows=[] }
  if(!Array.isArray(rows)) rows=[rows];
  console.log(JSON.stringify(rows.slice(0,20),null,2));
});
JS

# ---------- 0) market data type (best-effort) ----------
echo "[info] Setting market data type to 1 (live, if entitled)…"
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/type" \
  -H 'Content-Type: application/json' \
  -d '{"marketDataType":1}' >/dev/null 2>&1 || true
echo

# ---------- 1) find FUT conid for month ----------
EXCHS=("$EXCH_IN" "CME" "")
FUT_CONID=""

for EXCH in "${EXCHS[@]}"; do
  [ -z "$EXCH" ] && ECHO_EX="(no exchange)" || ECHO_EX="$EXCH"
  echo "[info] FUT secdef search for $ROOT on $ECHO_EX (month $MONTH)…"
  BODY="{\"symbol\":\"$ROOT\",\"secType\":\"FUT\""
  if [ -n "$EXCH" ]; then BODY="$BODY,\"exchange\":\"$EXCH\""; fi
  BODY="$BODY}"

  curl -ksS -X POST "$HOST/v1/api/iserver/secdef/search" \
    -H 'Content-Type: application/json' \
    -d "$BODY" > "$TMP/fut_search.json" || true

  if ! node "$TMP/is_array.js" < "$TMP/fut_search.json" ; then
    echo "[warn] FUT secdef/search non-array; trying next EXCH…"
    continue
  fi

  FUT_CONID="$(MONTH="$MONTH" node "$TMP/pick_fut_for_month.js" < "$TMP/fut_search.json" || true)"
  if [ -n "$FUT_CONID" ]; then
    echo "[ok] FUT conid for $MONTH: $FUT_CONID"
    FUT_EXCH="$EXCH"
    break
  fi
done

if [ -z "$FUT_CONID" ]; then
  echo "[error] Could not find ES FUT for $MONTH. First few FUT rows:"
  node "$TMP/pretty_rows.js" < "$TMP/fut_search.json"
  exit 2
fi
echo

# ---------- 2) query FOP strikes for that FUT ----------
[ -z "${FUT_EXCH:-}" ] && QEX="" || QEX="&exchange=$FUT_EXCH"
echo "[info] Query strikes for FUT=$FUT_CONID month=$MONTH on ${FUT_EXCH:-'(no exchange)'}…"
curl -ksS "$HOST/v1/api/iserver/secdef/strikes?conid=$FUT_CONID&sectype=FOP&month=$MONTH$QEX" > "$TMP/strikes.json" || true

# ---------- 3) pick FOP by expiry/right/strike ----------
FOP_CONID="$(YMD="$YMD" RIGHT="$RIGHT" STRIKE="$STRIKE" node "$TMP/find_fop_in_strikes.js" < "$TMP/strikes.json" || true)"

if [ -z "$FOP_CONID" ]; then
  echo "[error] Could not find FOP in strikes (looking for $YMD $RIGHT $STRIKE). Raw sample:"
  node "$TMP/pretty_rows.js" < "$TMP/strikes.json"
  exit 3
fi

echo "[ok] FOP conid: $FOP_CONID"
echo

# ---------- 4) snapshot ----------
echo "[info] Snapshot fields: $FIELDS"
curl -ksS "$HOST/v1/api/iserver/marketdata/snapshot?conids=$FOP_CONID&fields=$FIELDS" > "$TMP/snap.json"
node "$TMP/snap_parse.js" < "$TMP/snap.json"

