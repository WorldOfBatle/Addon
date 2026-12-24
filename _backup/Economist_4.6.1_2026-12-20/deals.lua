AE_Deals={}
local D=AE_Deals
local function money(v)
 local n=math.floor(math.abs(v)+0.5)
 local g,s,c=math.floor(n/10000),math.floor(n/100)%100,n%100
 local parts={}
 if g>0 then parts[#parts+1]=g..' з.' end
 if s>0 then parts[#parts+1]=s..' с.' end
 if c>0 or #parts==0 then parts[#parts+1]=c..' м.' end
 return (v<0 and '−' or '')..table.concat(parts,' ')
end
D.money=money
function D.snapshot(db,bids,fee)
 local rows,raw={},{}
 for _,r in ipairs(db.wideLots or {}) do raw[r.articleId]=r end
 for _,o in ipairs(db.offers or {}) do
  local checks={}
  for id,l in pairs(o.lots or {}) do
   local r=raw[id]
   if r then checks[#checks+1]={id=id,name=r.name,item=r.itemType,grade=r.grade,q=l.q,p=l.p} end
  end
  table.sort(checks,function(a,b)return a.id<b.id end)
  local days,low,high=0,nil,0
  local h=(db.asr or {})[o.id..':'..o.grade]
  for i=1,13 do
   local v=h and h.rows and h.rows[i]
   if v and v.volume>0 and v.day>0 then days=days+1;low=math.min(low or v.day,v.day);high=math.max(high,v.day) end
  end
  local caution=days<3 or (low and high>low*3) or false
  rows[#rows+1]={name=o.name,kind=o.lp>0 and 'Крафт' or 'Выкуп',cost=o.cost,gain=o.gain,qty=o.qty,target=o.target,grade=o.grade,checks=checks,caution=caution,
   note=days..'/13 точек с продажами'..(low and (' · при '..money(low)..'/шт. итог '..money(math.floor(low*o.qty*(1-fee))-o.cost-(o.value or 0))) or '')}
 end
 for _,b in ipairs(bids or {}) do
  if b.kind=='Ставка' and b.source then
   local r=b.source
   rows[#rows+1]={name=b.name,kind='Ставка',cost=b.cash,gain=b.gain,grade=r.grade,qty=1,limit=b.limit,
    checks={{id=b.id,name=r.name,item=r.itemType,grade=r.grade,q=1,p=b.cash,bid=true,limit=b.limit}},note='Предел рассчитан по истории и комиссии на момент обзора.'}
  end
 end
 table.sort(rows,function(a,b)
  if (a.caution or false)~=(b.caution or false) then return not a.caution end
  if a.gain~=b.gain then return a.gain>b.gain end
  return a.name<b.name
 end)
 return {time=db.offerTime,rows=rows,summary=db.wideReport and db.wideReport.lines[1]}
end

-- One user-requested search at a time. Only a matching article can confirm a price.
function D.begin(lot,done)
 return {lot=lot,page=1,age=1500,phase='send',done=done}
end
function D.tick(s,dt)
 s.age=s.age+dt
 if s.phase=='send' then
  if s.age<1500 then return end
  s.phase='wait';s.event=false;s.age=0
  local ok=X2Auction:SearchAuctionArticle(s.page,0,125,1,0,true,s.lot.name,'','')
  if ok==false then return 'Аукцион отклонил запрос.' end
  return
 end
 if s.age>=9000 then return 'Нет подтверждённого ответа. Открой аукцион и повтори проверку.' end
 if not s.event or s.age<750 or tonumber(X2Auction:GetSearchedItemPage())~=s.page then return end
 local n,total=tonumber(X2Auction:GetSearchedItemCount()),tonumber(X2Auction:GetSearchedItemTotalCount())
 if not n or n<0 or n>9 or not total then return end
 if n==0 then
  if s.age>=3000 and total==0 then return 'Поиск вернул пустой список. Лот не подтверждён.' end
  return
 end
 local l=s.lot
 for i=1,n do
  local r=X2Auction:GetSearchedItemInfo(i)
  if not r or r.name~=l.name then return end
  if tostring(r.articleId)==tostring(l.id) then
   if tonumber(r.itemType)~=tonumber(l.item) or tonumber(r.itemGrade)~=tonumber(l.grade) or tonumber(r.stackCount)~=tonumber(l.q) then return 'Состав лота изменился. Пересчитай сделку.' end
   local price=tonumber(l.bid and r.bidPriceStr or r.directPriceStr)
   if not price or price<=0 then return 'У лота нет подтверждённой цены.' end
   if not l.bid and r.auction_only==true then return 'Мгновенный выкуп недоступен.' end
   if l.bid and l.limit and price>=l.limit then return 'Ставка достигла предела из обзора. Пропусти лот.' end
   if price~=l.p then return 'Цена изменилась: '..money(l.p)..' → '..money(price)..'. Пересчитай сделку.' end
   return (l.bid and 'Ставка в выдаче подтверждена: ' or 'Выкуп подтверждён: ')..money(price)..' за лот.'
  end
 end
 if n<9 or (total<50 and s.page>=total) then return 'Лот не найден в свежей выдаче.' end
 if s.page>=50 then return 'Достигнут предел страниц. Лот не подтверждён.' end
 s.page=s.page+1;s.phase='send';s.age=0
end
