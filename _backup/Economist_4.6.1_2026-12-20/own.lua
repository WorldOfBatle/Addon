-- Only public search results. No names of other sellers are retained.
AE_Own={}
local O=AE_Own
local function number(v)
 local n=tonumber(v)
 if n and n>=0 and n%1==0 and n<=9007199254740991 then return n end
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
end
function O.apply(s,d,fold,stamp,log,gold)
 local list=d.watch42
 if s.focus and (not s.finished or s.holes>0) then return end
 for id,r in pairs(s.observed) do
  local m=r.mine44
  local sale=r.owner44=='self'
  local current=number(r.bidPriceStr)
  if sale or (m and m>0) then
   local prior=list[id]
   local state=sale and 'sale' or (current and current>m and 'higher' or (current==m and 'same' or 'unknown'))
   if state=='higher' and (not prior or prior.state~='higher') then log(r.name..' · ставка выше твоей: '..gold(current)) end
   list[id]={source=sale and 'seller' or 'myBidMoney',sale=sale,item=r.itemType,name=r.name,grade=r.grade,
    current=current,mine=not sale and m or nil,qty=r.stackCount,buy=number(r.directPriceStr),time=r.time,
    left=r.left44,code=r.state44,state=state}
  end
 end
 local remove={}
 for id,b in pairs(list) do
  local r=s.observed[id]
  if r and r.itemType==b.item and r.grade==b.grade and r.name==b.name then
   if b.source=='seller' or b.source=='myBidMoney' then
    if (b.sale and r.owner44~='self') or (not b.sale and (r.mine44 or 0)==0) then
     b.state='unchecked'
    end
   else
    local v=number(r.bidPriceStr)
    b.current=v;b.time=r.time
    b.state=v==b.mine and 'same' or (v and v>b.mine and 'higher' or 'unknown')
   end
  elseif not s.focus or s.names[fold(b.name)] then
   if s.finished and (s.holes==0 or (s.checked44 or {})[fold(b.name)]) then
    if b.state=='missing' and (b.source=='seller' or b.source=='myBidMoney') then
     remove[#remove+1]=id
    else b.state='missing';b.current=nil;b.time=stamp();b.left=nil end
   elseif b.state~='missing' then b.state='unchecked' end
  end
 end
 for _,id in ipairs(remove) do list[id]=nil end
end
function O.report(d,put,stamp)
 local ids={}
 for id in pairs(d.watch42) do ids[#ids+1]=id end
 table.sort(ids)
 local sales,bids,higher,other=0,0,0,0
 for _,id in ipairs(ids) do
  local b=d.watch42[id]
  if b.state=='sale' then sales=sales+1
  elseif b.source=='myBidMoney' and (b.state=='same' or b.state=='higher') then
   bids=bids+1;if b.state=='higher' then higher=higher+1 end
  else other=other+1 end
  put(b.time or stamp(),(b.sale and 'MY_SALE' or 'MY_BID')..' id='..id..' source='..b.source..
    ' mineCopper='..(b.mine or '?')..' currentCopper='..(b.current or '?')..' status='..b.state..
    ' qty='..(b.qty or '?')..' buyTotalCopper='..(b.buy or '?')..' bidState='..(b.code or '?')..
    ' leftRaw='..(b.left or '?')..' item='..b.item..' grade='..b.grade..' name='..b.name)
 end
 local seen,positive,known,visible,selfCount=0,0,0,0,0
 local chunks={}
 local function flush()
  if #chunks>0 then put(stamp(),'LOT44 '..table.concat(chunks,' '));chunks={} end
 end
 for _,r in ipairs(d.wideLots or {}) do
  seen=seen+1
  if r.mine44 then known=known+1;if r.mine44>0 then positive=positive+1 end end
  if r.owner44=='other' or r.owner44=='self' then visible=visible+1 end
  if r.owner44=='self' then selfCount=selfCount+1 end
  chunks[#chunks+1]=r.articleId..':'..(r.state44 or '?')..':'..(r.left44 or '?')..':'..(r.mine44 or '?')..':'..(r.owner44 or '?')
  if #chunks>=24 then flush() end
 end
 flush()
 put(stamp(),'OWN44 profile='..(d.identity44 or '?')..' bids='..bids..' higher='..higher..' sales='..sales..' other='..other..
  ' priced='..seen..' mineField='..known..' positive='..positive..' sellers='..visible..' self='..selfCount..' scope=observed_only')
end
