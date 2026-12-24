AE_Opportunities={}
local O=AE_Opportunities
local function amount(v)
 local n=tonumber(v)
 if n and n>0 and n%1==0 and n<=9007199254740991 then return n end
end
local function fresh(t,now,limit)
 local a,b=AE_Trading.seconds(t),AE_Trading.seconds(now)
 return a and b and b>=a and b-a<=limit
end
function O.gold(c) return string.format('%.4f',c/10000) end
function O.free(cap,state)
 for _,v in pairs(state.held) do cap=cap-v end
 return math.max(0,cap)
end
function O.collect(row)
 return row.articleId~='' and amount(row.bidPriceStr) and amount(row.stackCount)==1
end
local function lots(db)
 local all={}
 for _,r in ipairs(db.wideLots or {}) do all[r.articleId]=r end
 for _,m in pairs(db.market or {}) do
  for _,p in pairs(m.pages or {}) do
   for _,r in ipairs(p.rows or {}) do
    if not all[r.articleId] or r.time>=all[r.articleId].time then all[r.articleId]=r end
   end
  end
 end
 return all
end
-- Explicit purchase of whole lots. Compare the unit-price basket with each covering lot.
function O.basket(book,need)
 if need==0 then return 0,0 end
 local cash,used,left=0,0,need;local picked={}
 for _,r in ipairs(book) do
  if r.id then picked[r.id]=r end
  local q=math.min(left,r.q)
  cash=cash+r.p;used=used+q*r.p/r.q;left=left-q
  if left==0 then break end
 end
 if left>0 then return end
 for _,r in ipairs(book) do
  if r.q>=need and r.p<cash then cash=r.p;used=need*r.p/r.q;picked={};if r.id then picked[r.id]=r end end
 end
 return cash,math.ceil(used),picked
end
local function pack(row,books,stock,fee,bank,lp,now)
 local title=row.name..' → '..row.dest
 local ok,r=pcall(function() return row.checkedRecipe or AE_Market.readRecipe(row.recipe) end)
 if not ok or not r or r.qty~=1 then return nil,title..' · клиент не вернул полный рецепт' end
 local quote=row.liveKey and AE_Routes.quotes[row.liveKey]
 local pay,valued=row.pay,row.time
 if quote and quote.id==r.out and row.ratio and fresh(row.time,now,86400) and fresh(quote.time,now,1800) then
  pay=math.floor(row.pay*quote.ratio/row.ratio);valued=quote.time
 end
 if not fresh(valued,now,1800) then return nil,title..' · обнови выплату фактории' end
 local cash=(r.fee+row.extra)*row.count
 local unspent=0;local cost=cash;local reserved,owned={},{}
 local details={}
 for id,n in pairs(r.inputs) do
  local book=books[id]
  if not book or not book[1] then return nil,title..' · обнови цену материала #'..id end
  local required=n*row.count
  local own=math.min(required,stock[id] or 0)
  local buy,used,picked=O.basket(book,required-own)
  if not buy then return nil,title..' · недостаточно лотов '..book[1].name end
  if own>0 then owned[id]=own end
  for lot,entry in pairs(picked or {}) do
   reserved[lot]=true
   details[#details+1]='Лот '..lot..' · '..entry.name..' ×'..entry.q..' · '..O.gold(entry.p)..' з.'
  end
  cash=cash+buy;unspent=unspent+buy-used
  cost=cost+used+own*book[1].p/book[1].q*(1-fee)
  details[#details+1]=book[1].name..' ×'..required..' · своих '..own..' · купить '..(required-own)..' · лоты '..O.gold(buy)
 end
 local labor=(r.lp+row.delivery)*row.count
 local payout=pay*row.count
 if cash>bank or (lp and labor>lp) then return nil,title..' · нужно '..O.gold(cash)..' з. и '..labor..' ОР' end
 details[#details+1]='Сдача '..O.gold(pay)..' з./пак · оценка от '..valued
 if row.reference then
  details[#details+1]='Справочная выплата при нейтральной свежести. До расходов и ОР на доставку.'
  return {kind='Оценка пака',name=title,gain=math.floor(payout-cost),lp=labor,cash=cash,details=details}
 end
 details[#details+1]='Прибыль за час рейса '..O.gold((payout-cost-unspent)*60/row.minutes)..' з.'
 details[#details+1]='Паков '..row.count..' · рейс '..row.minutes..' мин · изменение кошелька '..O.gold(payout-cash)
 return {kind='Пак',product='route/'..title,stock=owned,lots=reserved,name=title,gain=math.floor(payout-cost-(unspent or 0)),lp=labor,cash=cash,details=details}
end
function O.build(db,state,bids,now,cap,fee,lp,showRoutes)
 local bank=O.free(cap,state)
 local result,notes,books={}, {}, {}
 local lowest={}
 for _,r in pairs(lots(db)) do
  local p,q=amount(r.directPriceStr),amount(r.stackCount)
  if not (db.mine or {})[tostring(r.articleId)] and p and q and r.auctionOnly=='false' and fresh(r.time,now,1800) then
   local id=tonumber(r.itemType)
   if id then
    books[id]=books[id] or {};if tonumber(r.grade)==0 then table.insert(books[id],{p=p,q=q,name=r.name,id=r.articleId}) end
    local k=id..':'..r.grade
    lowest[k]=math.min(lowest[k] or math.huge,p/q)
   end
  end
 end
 for _,book in pairs(books) do table.sort(book,function(a,b) if a.p/a.q==b.p/b.q then return a.p<b.p end return a.p/a.q<b.p/b.q end) end
 for id,r in pairs(bids) do
  local k=r.itemType..':'..r.grade;local h=db.asr[k]
  if not (db.mine or {})[tostring(id)] and O.collect(r) and not state.held[id] and fresh(r.time,now,300) and h and fresh(h.time,now,86400) then
   local ref=AE_Market.history(h)
   if ref then
    local target=math.floor(math.min(ref,lowest[k] or ref))
    local net=math.floor(target*(1-fee))
    local ceiling=math.min(bank,net-math.max(10000,math.ceil(net*.15)),(amount(r.directPriceStr) or math.huge)-1)
    local bid=amount(r.bidPriceStr)
    if bid<=ceiling and (not amount(r.directPriceStr) or bid<tonumber(r.directPriceStr)) then
     result[#result+1]={kind='Ставка',product=k,name=r.name,id=id,limit=ceiling,gain=net-bid,cash=bid,lp=0,details={
      'Лот '..id..' · качество '..r.grade..' · 1 шт. · '..r.time,
      'Ставка API '..O.gold(bid)..' · выкуп '..(amount(r.directPriceStr) and O.gold(tonumber(r.directPriceStr)) or 'нет'),
      'Предел за лот '..O.gold(ceiling)..' з. · продажа '..O.gold(target)..' з.',
      'Сверь следующую ставку и срок в аукционе. Прибыль указана по ставке API.'}}
    end
   end
  end
 end
 if (not db.offerFee or db.offerFee==fee) and fresh(db.offerTime,now,300) then
  for _,o in ipairs(db.offers or {}) do
   local own=false;for id in pairs(o.lots or {}) do if (db.mine or {})[tostring(id)] then own=true end end
   if not own and o.cost<=bank and (not lp or o.lp<=lp) then
    local details={'Проверено '..db.offerTime}
    for id,l in pairs(o.lots or {}) do details[#details+1]='Купить '..l.name..' ×'..l.q..' · лот '..id..' за '..O.gold(l.p) end
    for id,q in pairs(o.stock or {}) do details[#details+1]='Из запасов #'..id..' ×'..q end
    for _,step in ipairs(o.steps or {}) do details[#details+1]='Изготовить '..step.name..' · циклов '..step.n end
    details[#details+1]='Выставить '..o.qty..' по '..O.gold(o.target)..' з.'
    local gain=math.floor(o.qty*o.target*(1-fee))-o.cost-(o.value or 0)
    if gain>0 then result[#result+1]={kind=#(o.steps or {})>0 and 'Крафт' or 'Выкуп',product=o.id..':'..o.grade,lots=o.lots,stock=o.stock,name=o.name,gain=gain,cash=o.cost,lp=o.lp,details=details} end
   end
  end
 end
 local stock={}
 for _,snap in pairs(db.inventory or {}) do
  if fresh(snap.time,now,1800) then
   for _,r in ipairs(snap.rows or {}) do
    local id=tonumber(r.id)
    if id and db.stockRules and db.stockRules[tostring(id)]~=nil and r.bound=='0' and r.sell=='true' then stock[id]=(stock[id] or 0)+r.q end
   end
  end
 end
 for id,n in pairs(stock) do stock[id]=math.max(0,n-db.stockRules[tostring(id)]) end
 for _,v in ipairs(state.routes) do
  local idea,reason=pack(v,books,stock,fee,bank,lp,now)
  if idea and idea.gain>0 then result[#result+1]=idea else notes[#notes+1]=reason or (v.name..' · расходы выше выплаты') end
 end
 local routes={}
 local recipeCache={}
 for _,q in pairs(showRoutes and AE_Routes.quotes or {}) do
  local entry=AE_PackReference(q)
  local heading=q.name..' · '..q.src..' → '..q.dst
  local lines={heading,'Спрос '..q.ratio..'% · '..q.time}
  local gain
  if not fresh(q.time,now,1800) then
   lines[#lines+1]='Обнови проверку факторий.'
  elseif not entry then
   lines[#lines+1]='Для этого маршрута справочная цена неизвестна.'
  elseif entry[5]~='' then
   lines[#lines+1]='Награда в предметах: '..entry[5]..'. Золотая выплата не рассчитана.'
  else
   local pay=math.floor(entry[4]*q.ratio/130+0.5)
   lines[#lines+1]='Оценка выплаты '..O.gold(pay)..' з. · нейтральная свежесть'
   local r=recipeCache[q.id]
   if r==nil then
    local ok,value=pcall(function()
     local id=tonumber(X2Craft:GetCraftTypeByItemType(q.id))
     if id then return AE_Market.readRecipe(id) end
    end)
    r=ok and value and value.out==q.id and value or false
    recipeCache[q.id]=r
   end
   if r then
    local idea,reason=pack({reference=true,checkedRecipe=r,name=q.name,dest=q.dst,pay=pay,time=q.time,count=1,delivery=0,extra=0},books,stock,fee,bank,lp,now)
    if idea then
     gain=idea.gain
     lines[#lines+1]=(gain>0 and 'Возможная прибыль до доставки: ' or 'Крафт не окупается: ')..O.gold(gain)..' з.'
     lines[#lines+1]='Вложить '..O.gold(idea.cash)..' з. · крафт '..idea.lp..' ОР'
     for _,line in ipairs(idea.details) do lines[#lines+1]=line end
    else lines[#lines+1]=reason end
   else lines[#lines+1]='Для оценки прибыли нужен подтверждённый рецепт клиента.' end
  end
  routes[#routes+1]={text=table.concat(lines,'\n'),row={quote=q},gain=gain}
 end
 table.sort(routes,function(a,b)
  if a.gain==b.gain then return a.text<b.text end
  return (a.gain or -math.huge)>(b.gain or -math.huge)
 end)
 for _,v in ipairs(state.orders) do
  if fresh(v.time,now,1800) and (v.cost or 0)<=bank and v.pay>(v.cost or 0) and (not lp or v.lp<=lp) then result[#result+1]={kind='Заказ',name=v.name,gain=v.pay-(v.cost or 0),cash=v.cost or 0,lp=v.lp,details={(v.place or '')..' · на руки '..O.gold(v.pay)..' з. · введено '..v.time,'Перепроверь наличие на доске.'}} end
 end
 table.sort(result,function(a,b) if a.gain==b.gain then return a.name<b.name end return a.gain>b.gain end)
 return result,notes,routes
end
