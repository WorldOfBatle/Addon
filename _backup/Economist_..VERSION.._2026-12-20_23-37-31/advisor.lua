-- Copper everywhere. Confirmed board entries only. Never count proceeds as working capital.
AE_Advisor={}
local A=AE_Advisor
local money=AE_Opportunities.gold
A.modes={'Все','Заказы','Без ОР','Без вложений','Ставки','Без ставок'}
local function better(a,b)
 if a.gain~=b.gain then return a.gain>b.gain end
 if a.lp~=b.lp then return a.lp<b.lp end
 return a.cost<b.cost
end
-- At most 12 manual orders. Complete subset search with an optimistic upper bound.
function A.orders(rows,bank,lp)
 local best={gain=0,lp=0,cost=0,items={}}
 local chosen,upper={},{}
 upper[#rows+1]=0
 for i=#rows,1,-1 do upper[i]=upper[i+1]+rows[i].gain end
 local function visit(i,c,l,g)
  if g+upper[i]<best.gain then return end
  local r=rows[i]
  if not r then
   local x={gain=g,cost=c,lp=l,items={}}
   if better(x,best) then for j,v in ipairs(chosen) do x.items[j]=v end;best=x end
   return
  end
  if c+r.cost<=bank and l+r.lp<=lp then
   chosen[#chosen+1]=r;visit(i+1,c+r.cost,l+r.lp,g+r.gain);chosen[#chosen]=nil
  end
  visit(i+1,c,l,g)
 end
 visit(1,0,0,0);return best
end
function A.build(db,state,bids,stamp,cap,fee,mode)
 local bank=AE_Opportunities.free(cap,state)
 local lp=db.maxLP or math.huge
 if mode==3 then lp=0 end
 if mode==4 then bank=0 end
 local groups,orders,keys,others={},{},{},{}
 local stock=AE_Trading.stock(db,stamp)
 local ideas=AE_Opportunities.build(db,state,bids,stamp,cap,fee,lp)
 local function add(r,key)
  if not keys[key] then keys[key]={};groups[#groups+1]=keys[key] end
  table.insert(keys[key],r)
 end
 for _,r in ipairs(ideas) do
  r.cost=r.cash;r.lots=r.lots or {}
  if r.kind=='Заказ' then
   if mode~=5 then orders[#orders+1]=r end
  elseif mode~=2 and (mode~=5 or r.kind=='Ставка') and (mode~=6 or r.kind~='Ставка') then
   if r.kind=='Ставка' then
    -- Reserve the whole recommended ceiling. Never assume a win at the opening bid.
    r.cost=r.limit;r.gain=r.gain+r.cash-r.limit;r.lots[r.id]=true
    r.details={r.details[1],r.details[2],r.details[3],'В расчёте зарезервирован весь предел. Сверь шаг ставки.'}
   end
   local valid=r.gain>0 and r.cost<=bank
   for id in pairs(r.lots) do if state.held[id] then valid=false end end
   if valid then others[#others+1]=r end
  end
 end
 table.sort(orders,better);table.sort(others,better)
 local best=A.orders(orders,bank,lp)
 for i,r in ipairs(others) do
  if i>40 then break end
  add(r,r.product or ('idea'..i))
 end
 if #groups>0 then
  for i,r in ipairs(orders) do add(r,'order'..i) end
  local mixed=AE_Planner.allocate(groups,bank,lp,stock,18)
  if better(mixed,best) then best=mixed end
 end
 best.bank=bank;best.limit=lp;best.count=#others
 table.sort(best.items,function(a,b)
  if a.kind==b.kind then return better(a,b) end
  if a.kind=='Заказ' then return true end
  if b.kind=='Заказ' then return false end
  return a.kind<b.kind
 end)
 return best
end
function A.pages(db,state,bids,stamp,cap,fee,mode)
 local p=A.build(db,state,bids,stamp,cap,fee,mode)
 local text={'Режим «'..A.modes[mode]..'» · '..stamp,
 'Расход и резерв '..money(p.cost)..' из '..money(p.bank)..' з. · ОР '..p.lp..' / '..(p.limit==math.huge and '∞' or p.limit)}
 local pages={{}};local fixed,bid,market=0,0,0
 for i,r in ipairs(p.items) do
  if r.kind=='Заказ' then fixed=fixed+r.gain elseif r.kind=='Ставка' then bid=bid+r.gain else market=market+r.gain end
  local line=i..'. '..r.kind..' · '..r.name..' · +'..money(r.gain)..' з.'
  if i<=4 then text[#text+1]=line end
  local detail={line,'Деньги '..money(r.cost)..' з. · '..r.lp..' ОР'}
  for _,v in ipairs(r.details) do detail[#detail+1]=v end
  pages[#pages+1]={text=table.concat(detail,'\n'),row=r}
 end
 if #p.items>0 then
  text[#text+1]='Заказы '..money(fixed)..' · рынок и паки '..money(market)..' · торги '..money(bid)
  text[#text+1]='Прогноз +'..money(p.gain)..' з. · действий '..#p.items
  text[#text+1]='«Далее» — подробности. Проверь доступность и цены.'
 else
  text[#text+1]='В лимитах нет свежих вариантов. Проверь бюджет и ОР.'
  text[#text+1]='Внеси заказы или обнови рынок. Торги и сделки действуют 5 мин.'
 end
 if mode~=2 then text[#text+1]='Подбор приближённый · до 40 рыночных вариантов.' end
 if db.coverageHoles and db.coverageHoles>0 then text[#text+1]='Неполный обзор · пропусков '..db.coverageHoles end
 pages[1].text=table.concat(text,'\n')
 return pages
end
