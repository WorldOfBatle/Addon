-- Only public search results. No names of other sellers are retained.
AE_Own={}
local O=AE_Own
local function number(v)
 local n=tonumber(v)
 if n and n>=0 and n%1==0 and n<=9007199254740991 then return n end
end
local function raw(v)
 if v==nil then return '' end
 return tostring(v)
end
local function nonzero(v)
 local n=number(v)
 return n and n~=0
end
local function shown(v)
 v=raw(v)
 return v~='' and v or '?'
end
local function unitPrice(r)
 local price,qty=number(r.directPriceStr),number(r.stackCount)
 if price and price>0 and qty and qty>0 then return price/qty end
end
local function trim(v)
 return type(v)=='string' and v:match('^%s*(.-)%s*$') or ''
end
function O.player()
 local ok,name=pcall(function() return X2Unit:UnitName('player') end)
 if ok and trim(name)~='' and not trim(name):find('[;|%c]') then return trim(name),'client' end
 return 'Worldofbattle','profile'
end
function O.read(info,row,player)
 local seller=trim(info.seller)
 row.owner44=seller=='' and '?' or (seller:lower()==player:lower() and 'self' or 'other')
 row.mine44=number(info.myBidMoney)
 row.state44=number(info.bidState)
 row.left44=number(info.leftTime)
 row.bidStateRaw471=raw(info.bidState)
 row.myBidMoneyRaw471=raw(info.myBidMoney)
 row.bidPriceRaw471=raw(info.bidPriceStr)
 row.leftTimeRaw471=raw(info.leftTime)
end
function O.apply(s,d,fold,stamp,log,gold)
 local list=d.watch42
 if s.focus and (not s.finished or s.holes>0) then return end
 for id,r in pairs(s.observed) do
  local m=r.mine44
  local sale=r.owner44=='self'
  local prior=list[id]
  local manualMine=prior and number(prior.manualMine471) or nil
  if manualMine and manualMine<=0 then manualMine=nil end
  local manualTime=prior and prior.manualTime471 or nil
  local rawBid=nonzero(r.bidStateRaw471)
  local current=number(r.bidPriceStr)
  if sale or (m and m>0) or rawBid or manualMine then
   local state
   if sale then state='sale'
   elseif m and m>0 then state=current and current>m and 'higher' or (current==m and 'same' or 'unknown')
   elseif rawBid then state='raw'
   else state='manual' end
   if state=='higher' and (not prior or prior.state~='higher') then log(r.name..' · ставка выше твоей: '..gold(current)) end
   list[id]={source=sale and 'seller' or ((m and m>0) and 'myBidMoney' or (manualMine and 'manual471' or 'bidState')),sale=sale,item=r.itemType,name=r.name,grade=r.grade,
    current=current,mine=not sale and ((m and m>0) and m or manualMine) or nil,qty=r.stackCount,buy=number(r.directPriceStr),time=r.time,
    left=r.left44,code=r.state44,state=state,bidStateRaw471=r.bidStateRaw471,myBidMoneyRaw471=r.myBidMoneyRaw471,
    bidPriceRaw471=r.bidPriceRaw471,leftTimeRaw471=r.leftTimeRaw471,bidStateNonZero471=rawBid and true or false,
    manualMine471=manualMine,manualTime471=manualTime}
  end
 end
 local remove={}
 for id,b in pairs(list) do
  local r=s.observed[id]
  if r and r.itemType==b.item and r.grade==b.grade and r.name==b.name then
   local manualMine=number(b.manualMine471)
   if manualMine and manualMine<=0 then manualMine=nil end
   local rawBid=nonzero(r.bidStateRaw471)
   local v=number(r.bidPriceStr)
   b.current=v;b.time=r.time;b.left=r.left44;b.code=r.state44;b.sale=r.owner44=='self'
   b.qty=r.stackCount;b.buy=number(r.directPriceStr)
   b.bidStateRaw471=r.bidStateRaw471;b.myBidMoneyRaw471=r.myBidMoneyRaw471
   b.bidPriceRaw471=r.bidPriceRaw471;b.leftTimeRaw471=r.leftTimeRaw471;b.bidStateNonZero471=rawBid and true or false
   if b.sale then b.source='seller';b.state='sale';b.mine=nil
   elseif r.mine44 and r.mine44>0 then
    b.mine=r.mine44;b.source='myBidMoney'
    b.state=v and v>r.mine44 and 'higher' or (v==r.mine44 and 'same' or 'unknown')
   elseif rawBid then
    b.mine=manualMine;b.source=manualMine and 'manual471' or 'bidState';b.state='raw'
   elseif manualMine then b.mine=manualMine;b.source='manual471';b.state='manual'
   else b.mine=nil;b.state='unchecked' end
  elseif not s.focus or s.names[fold(b.name)] then
   if s.finished and (s.holes==0 or (s.checked44 or {})[fold(b.name)]) then
    if b.state=='missing' and not number(b.manualMine471) and (b.source=='seller' or b.source=='myBidMoney' or b.source=='bidState') then
     remove[#remove+1]=id
    else b.state='missing';b.current=nil;b.time=stamp();b.left=nil end
   elseif b.state~='missing' then b.state='unchecked' end
  end
 end
 for _,id in ipairs(remove) do list[id]=nil end
end
function O.report(d,put,stamp,endTime,gold,compact)
 local ids={}
 for id in pairs(d.watch42) do ids[#ids+1]=id end
 table.sort(ids)
 local sales,bids,higher,other,rawBids,manualOnly=0,0,0,0,0,0
 local frozen,bidAmountUnavailable,nearest,nearestTime=0,0,nil,nil
 local estimated,estimatedLots,confirmed,manual=0,0,0,0
 local snapshot={bids={},lots={}}
 local function considerEnd(time,left)
  left=number(left)
  if left and (not nearest or left<nearest) then nearest=left;nearestTime=time end
 end
 for _,id in ipairs(ids) do
  local b=d.watch42[id]
  local rawBid=b.bidStateNonZero471==true or nonzero(b.bidStateRaw471)
  local bidState=number(b.bidStateRaw471)
  local manualMine=number(b.manualMine471)
  if manualMine and manualMine<=0 then manualMine=nil end
  local isBid=not b.sale and (rawBid or (manualMine and manualMine>0))
  if b.state=='sale' then sales=sales+1
  elseif isBid then
   bids=bids+1
   if rawBid then rawBids=rawBids+1 else manualOnly=manualOnly+1 end
   if b.state=='higher' then higher=higher+1 end
   local savedAmount=number(b.mine)
   local estimate=bidState==1 and b.state~='missing' and b.state~='unchecked' and number(b.bidPriceRaw471)
   if savedAmount and savedAmount>0 then
    frozen=frozen+savedAmount
    if b.source=='myBidMoney' then confirmed=confirmed+savedAmount else manual=manual+savedAmount end
   elseif estimate and estimate>0 then
    estimated=estimated+estimate
    estimatedLots=estimatedLots+1
   else bidAmountUnavailable=bidAmountUnavailable+1 end
   considerEnd(b.time,b.left)
   snapshot.bids[id]={state=shown(b.state),bidState=shown(b.bidStateRaw471),myBid=shown(b.myBidMoneyRaw471),
    bidPrice=shown(b.bidPriceRaw471),manualMine=manualMine or 0}
  else other=other+1 end
  put(b.time or stamp(),(b.sale and 'MY_SALE' or 'MY_BID')..' id='..id..' source='..b.source..
    ' mineCopper='..(b.mine or '?')..' currentCopper='..(b.current or '?')..' status='..b.state..
    ' qty='..(b.qty or '?')..' buyTotalCopper='..(b.buy or '?')..' bidState='..(b.code or '?')..
    ' leftRaw='..(b.left or '?')..' item='..b.item..' grade='..b.grade..' name='..b.name)
  if rawBid then
   put(b.time or stamp(),'OWNBID471 bidState='..shown(b.bidStateRaw471)..' myBidMoney='..shown(b.myBidMoneyRaw471)..
    ' bidPriceStr='..shown(b.bidPriceRaw471)..' leftTime='..shown(b.leftTimeRaw471)..' articleId='..id..
    ' name='..b.name..' status='..(bidState==1 and 'likely_leading' or 'raw_uninterpreted')..
    ' source='..b.source..' bidStateEvidence='..(bidState==1 and 'player_lot_match' or 'unconfirmed'))
  end
 end
 local seen,positive,known,visible,selfCount=0,0,0,0,0
 local chunks={}
 local function flush()
  if #chunks>0 then put(stamp(),'LOT44 '..table.concat(chunks,' '));chunks={} end
 end
 local cheapest,ownLots={},{}
 for _,r in ipairs(d.wideLots or {}) do
  seen=seen+1
  if r.mine44 then known=known+1;if r.mine44>0 then positive=positive+1 end end
  if r.owner44=='other' or r.owner44=='self' then visible=visible+1 end
  if r.owner44=='self' then selfCount=selfCount+1;ownLots[#ownLots+1]=r
  elseif r.owner44=='other' then
   local price=unitPrice(r)
   local k=tostring(r.itemType)..':'..tostring(r.grade)
   if price and (not cheapest[k] or price<cheapest[k]) then cheapest[k]=price end
  end
  if not compact then
   chunks[#chunks+1]=r.articleId..':'..(r.state44 or '?')..':'..(r.left44 or '?')..':'..(r.mine44 or '?')..':'..(r.owner44 or '?')
   if #chunks>=24 then flush() end
  end
 end
 flush()
 for _,r in ipairs(ownLots) do
  local own=unitPrice(r)
  local low=cheapest[tostring(r.itemType)..':'..tostring(r.grade)]
  local delta=own and low and (own-low)*100/low or nil
  snapshot.lots[r.articleId]={buy=number(r.directPriceStr) or 0,qty=number(r.stackCount) or 0,unit=own or 0}
  considerEnd(r.time,r.left44)
  put(r.time or stamp(),'OWNLOT471 articleId='..r.articleId..' item='..r.itemType..' grade='..r.grade..' name='..r.name..
   ' ownBuyoutCopper='..shown(r.directPriceStr)..' ownUnitCopper='..(own and string.format('%.4f',own) or 'unavailable')..
   ' lowestOtherUnitCopper='..(low and string.format('%.4f',low) or 'unavailable')..
   ' abovePct='..(delta and string.format('%.4f',delta) or 'unavailable')..' scope=observed_only')
 end
 local nearestText=nearest and endTime(nearestTime,nearest) or 'unavailable'
 put(stamp(),'FROZEN471 frozenCopper='..frozen..' frozenGold='..gold(frozen)..' bidLots='..bids..
  ' bidAmountUnavailable='..bidAmountUnavailable..' ownLots='..#ownLots..' ownLotFrozenCopper=unavailable nearestEnd='..nearestText..' scope=observed_only'..
  ' confirmedCopper='..confirmed..' manualCopper='..manual..' estimate=bidPriceStr estimatedCopper='..estimated..
  ' estimatedGold='..gold(estimated)..' estimatedLots='..estimatedLots)
 put(stamp(),'OWN44 profile='..(d.identity44 or '?')..' bids='..bids..' bidStateNonZero='..rawBids..' manualOnly='..manualOnly..
  ' bidStatus=raw_uninterpreted higher='..higher..' sales='..sales..' other='..other..' priced='..seen..' mineField='..known..
  ' positive='..positive..' sellers='..visible..' self='..selfCount..' scope=observed_only')
 return snapshot
end
