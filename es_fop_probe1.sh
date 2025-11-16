# 0) Set your weekly OCC & derive fields
OCC='ES|2025-11-14|C|6800'
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"

HOST=https://127.0.0.1:5000

# 1) Pick the underlying FUT conid via /trsrv/futures (Dec'25 looks right)
FUT_JSON="$(curl -ksS "$HOST/v1/api/trsrv/futures?symbols=$ROOT")"
FUT_CONID="$(printf '%s' "$FUT_JSON" | node -e '
let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
  const j=JSON.parse(d); const arr=j.ES||[]; if(!Array.isArray(arr)) return;
  // choose smallest expirationDate >= YMD else nearest
  const want=+'$YMD';
  const rows=arr.map(r=>({c:r.conid,exp:+(r.expirationDate||0)})).filter(r=>r.c&&r.exp);
  let cand=rows.filter(r=>r.exp>=want).sort((a,b)=>a.exp-b.exp)[0];
  if(!cand) cand=rows.sort((a,b)=>Math.abs(a.exp-want)-Math.abs(b.exp-want))[0];
  if(cand) console.log(cand.c);
})')"

echo "FUT_CONID=$FUT_CONID"

# 2) Try searching with EW/EW1/EW2 (this is where ES searches usually fail)
for SYM in EW EW1 EW2 ES; do
  echo "[try] secdef/search symbol=$SYM (FOP CME)"
  curl -ksS -X POST "$HOST/v1/api/iserver/secdef/search" \
    -H 'Content-Type: application/json' \
    -d "{\"symbol\":\"$SYM\",\"secType\":\"FOP\",\"exchange\":\"CME\"}" \
  | UNDER="$FUT_CONID" YMD="$YMD" RIGHT="$RIGHT" STRIKE="$STRIKE" node -e '
    let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
      try{
        const rows=JSON.parse(d);
        const UNDER=+process.env.UNDER, YMD=process.env.YMD, RIGHT=process.env.RIGHT, STRIKE=+process.env.STRIKE;
        const hit=rows.find(r =>
          r.secType==="FOP" &&
          (+r.underlyingConid===UNDER) &&
          String(r.maturityDate)===YMD &&
          r.right===RIGHT &&
          +r.strike===STRIKE
        );
        if(hit){ console.log("[HIT] conid="+hit.conid+" tradingClass="+hit.tradingClass+" exchange="+(hit.exchange||"")); process.exit(0); }
        console.log("[miss]");
      }catch(e){ console.log("[bad json]"); }
    })'
done

