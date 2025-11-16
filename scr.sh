OCC="ES|2025-11-12|C|6800"
ROOT="${OCC%%|*}"; REST="${OCC#*|}"
DATE="${REST%%|*}"; REST="${REST#*|}"
RIGHT="${REST%%|*}"; STRIKE="${REST#*|}"
YMD="${DATE//-/}"

CONID=$(
  curl -ks -X POST https://127.0.0.1:5000/v1/api/iserver/secdef/search \
    -H 'Content-Type: application/json' \
    -d "{\"symbol\":\"$ROOT\",\"secType\":\"FOP\",\"exchange\":\"GLOBEX\"}" \
  | node -e "let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{let r=JSON.parse(d).find(x=>x.secType==='FOP'&&x.tradingClass==='ES'&&String(x.maturityDate)==='$YMD'&&x.right==='$RIGHT'&&Number(x.strike)===$STRIKE); if(!r){process.exit(1)} console.log(r.conid)})"
)

echo "CONID=$CONID"
curl -ks "https://127.0.0.1:5000/v1/api/iserver/marketdata/snapshot?conids=$CONID&fields=31,84,85,86,87,88,722" \
| node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d)[0]||{};const n=k=>j[k]?Number(String(j[k]).replace(/^C/, "")):null;const b=n("84"),a=n("85");console.log({bid:b,ask:a,mid:(b!=null&&a!=null?(b+a)/2:null),last:n("31")})})'
