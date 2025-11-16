#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./es_fop_snap_v2.sh 'ES|YYYY-MM-DD|C|6800' [EXCH] [HOST]
# Defaults:
#   EXCH = GLOBEX   (will auto-fallback to CME for strikes)
#   HOST = https://127.0.0.1:5000

OCC="${1:?usage: $0 'ES|YYYY-MM-DD|C|6800' [EXCH] [HOST]}"
EXCH_REQ="${2:-GLOBEX}"
HOST="${3:-https://127.0.0.1:5000}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---------- Parse OCC ----------
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"

echo "OCC       : $OCC"
echo "ROOT      : $ROOT"
echo "EXPIRY    : $DATE ($YMD)"
echo "RIGHT     : $RIGHT"
echo "STRIKE    : $STRIKE"
echo "EXCH(req) : $EXCH_REQ"
echo "HOST      : $HOST"
echo

# ---------- Market data type ----------
echo "[info] Setting market data type to 1 (live) ..."
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/type" \
  -H 'Content-Type: application/json' \
  -d '{"marketDataType":1}' >/dev/null || true
echo

# ---------- Get list of ES futures from /trsrv/futures ----------
echo "[info] /trsrv/futures for $ROOT ..."
curl -ksS "$HOST/v1/api/trsrv/futures?symbols=$ROOT" > "$TMP/fut_list.json"

# Pick smallest expirationDate >= YMD (fallback: closest overall)
node -e '
const envY = +process.env.YMD;
const sym  = process.env.ROOT;
let d="";
process.stdin.on("data",c=>d+=c).on("end",()=>{
  try{
    const j = JSON.parse(d);
    const arr = Array.isArray(j[sym]) ? j[sym] : [];
    const rows = arr
      .map(r => ({ conid: r.conid, exp: +String(r.expirationDate||"") }))
      .filter(r => r.conid && r.exp)
      .sort((a,b)=>a.exp-b.exp);

    if (!rows.length){ console.error("NO FUT ROWS"); process.exit(3); }

    // Log the first few for visibility
    console.error("[diag] found FUT expirations:", rows.slice(0,6).map(x=>x.exp).join(", "));

    let pick = rows.find(r => r.exp >= envY);
    if (!pick){
      // fallback to closest (last) if all are < envY
      pick = rows[rows.length-1];
      console.error("[diag] fallback to closest later/last:", pick.exp);
    } else {
      console.error("[diag] picked first >= YMD:", pick.exp);
    }
    process.stdout.write(JSON.stringify(pick));
  }catch(e){
    console.error("PARSE_ERR", e.message);
    process.exit(1);
  }
});
' YMD="$YMD" ROOT="$ROOT" < "$TMP/fut_list.json" > "$TMP/fut_pick.json"

FUT_CONID="$(node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d||"{}");process.stdout.write(String(j.conid||""))})' < "$TMP/fut_pick.json")"
FUT_EXP="$(  node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d||"{}");process.stdout.write(String(j.exp  ||""))})' < "$TMP/fut_pick.json")"

if [[ -z "$FUT_CONID" || -z "$FUT_EXP" ]]; then
  echo "[error] Could not choose a FUT from:"
  head -200 "$TMP/fut_list.json"
  exit 1
fi

# Month for /secdef/strikes
MONTH="${FUT_EXP:0:6}"

echo "[info] FUT chosen: conid=$FUT_CONID  expirationDate=$FUT_EXP  → MONTH=$MONTH"
echo

# ---------- Pull strikes for GLOBEX then CME (fallback) ----------
pull_strikes() {
  local EXCH="$1"
  echo "[info] /iserver/secdef/strikes (sectype=FOP) for FUT=$FUT_CONID, month=$MONTH on $EXCH ..."
  curl -ksS "$HOST/v1/api/iserver/secdef/strikes?conid=$FUT_CONID&sectype=FOP&month=$MONTH&exchange=$EXCH" > "$TMP/strikes.$EXCH.json"
  # Return success if non-empty and not an error stub
  if [[ -s "$TMP/strikes.$EXCH.json" ]]; then
    # quick sanity: ensure JSON starts with { or [
    head -c 1 "$TMP/strikes.$EXCH.json" | grep -qE '[\{\[]' && return 0 || return 1
  fi
  return 1
}

if ! pull_strikes "$EXCH_REQ"; then
  echo "[warn] strikes on $EXCH_REQ failed/empty. Trying CME..."
  pull_strikes "CME" || {
    echo "[error] Failed to fetch strikes on both $EXCH_REQ and CME."
    echo "GOT (head) $EXCH_REQ:"; head -80 "$TMP/strikes.$EXCH_REQ.json" || true
    echo "GOT (head) CME:"; head -80 "$TMP/strikes.CME.json" || true
    exit 1
  }
  EXCH="CME"
else
  EXCH="$EXCH_REQ"
fi
echo

# ---------- Resolve exact OCC to FOP conid (deep walk) ----------
STRIKES_FILE="$TMP/strikes.$EXCH.json"
CONID="$(
  node -e '
const wantY = String(process.env.YMD);
const wantR = String(process.env.RIGHT||"").toUpperCase();
const wantK = +process.env.STRIKE;

let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
  try{
    const root = JSON.parse(d);
    const hits = [];
    const walk = (x) => {
      if (!x || typeof x!=="object") return;
      if (Array.isArray(x)) { x.forEach(walk); return; }
      // Typical leaves have either "expiry" or "maturityDate" + right/strike/conid
      const has = ("conid" in x) && ("right" in x) && ("strike" in x) &&
                  (("expiry" in x)||("maturity" in x)||("maturityDate" in x));
      if (has) hits.push(x);
      for (const k in x) walk(x[k]);
    };
    walk(root);
    const norm = r => ({
      conid: r.conid,
      right: String(r.right||"").toUpperCase(),
      strike: +r.strike,
      ymd: String(r.expiry||r.maturity||r.maturityDate||"")
    });
    const m = hits.map(norm).find(u => u.ymd===wantY && u.right===wantR && u.strike===wantK && u.conid);
    if (!m) process.exit(2);
    process.stdout.write(String(m.conid));
  }catch(e){ process.exit(1); }
});
' YMD="$YMD" RIGHT="$RIGHT" STRIKE="$STRIKE" < "$STRIKES_FILE" || true
)"

if [[ -z "$CONID" ]]; then
  echo "[error] Could not resolve FOP conid (YMD=$YMD RIGHT=$RIGHT STRIKE=$STRIKE) from strikes on $EXCH."
  echo "Strikes payload head:"; head -200 "$STRIKES_FILE"
  exit 1
fi

echo "[ok] FOP conid for $OCC on $EXCH → $CONID"
echo

# ---------- Snapshot ----------
FIELDS="31,84,85,86,87,88,722"
echo "[info] Snapshot (fields=$FIELDS) ..."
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

# ---------- Optional: subscribe for streaming (uncomment) ----------
echo "[info] Subscribing FUT and FOP for streaming ..."
curl -ksS -X POST "$HOST/v1/api/iserver/marketdata/subscribe" \
  -H 'Content-Type: application/json' \
  -d "{\"conids\":\"$FUT_CONID,$CONID\"}"
echo "[hint] Keep your WS server running to ingest IB streams."

