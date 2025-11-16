# assumes ROOT, YMD, RIGHT, STRIKE, HOST, FUT_CONID from above

try_info () {
  local EX=$1; local TC=$2;
  echo "[try] secdef/info EX=$EX TC=$TC expiry=$YMD strike=$STRIKE right=$RIGHT"
  curl -ksS -X POST "$HOST/v1/api/iserver/secdef/info" \
    -H 'Content-Type: application/json' \
    -d "{
      \"conid\": $FUT_CONID,
      \"secType\": \"FOP\",
      \"exchange\": \"$EX\",
      \"tradingClass\": \"$TC\",
      \"expiry\": \"$YMD\",
      \"right\": \"$RIGHT\",
      \"strike\": $STRIKE
    }" \
  | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
      try{
        const j=JSON.parse(d);
        // info endpoint sometimes returns an array; sometimes an object w/ "contracts"
        const arr = Array.isArray(j)? j : (Array.isArray(j.contracts)? j.contracts : []);
        const leaf = arr.find(x=>x.conid);
        if(leaf){ console.log("[HIT] conid="+leaf.conid+" symbol="+(leaf.symbol||"")+" trClass="+(leaf.tradingClass||"")+" exch="+(leaf.exchange||"")); }
        else { console.log("[miss] head="+JSON.stringify(j).slice(0,200)); }
      }catch(e){ console.log("[bad json]"); }
    })'
}

for EX in CME GLOBEX SMART; do
  for TC in EW EW1 EW2 ES; do
    try_info "$EX" "$TC"
  done
done

