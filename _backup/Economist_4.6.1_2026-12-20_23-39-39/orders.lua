-- AE 4.0.2. Read-only, opt-in capability test. Names below are hypotheses.
-- No auction queries, accepting, crafting or programmatic page turns.
AE_Orders={active=false,notes={},drafts={},events={},hits=0}
local O=AE_Orders
local gold=AE_Opportunities.gold
local function note(msg)
 if #O.notes>=64 then table.remove(O.notes,6) end
 O.notes[#O.notes+1]=O.stamp()..' '..msg
end
local function field(a,k)
 local ok,v=pcall(function() return a[k] end)
 if ok then return v end
end
local function integer(x)
 if type(x)~='number' and type(x)~='string' then return end
 local n=tonumber(x)
 if n and n>=0 and n%1==0 and n<=1e10 then return n end
end
local function keylist(t)
 local keys={}
 for k,v in pairs(t) do
  if type(k)=='string' and k:match('^[%w_]+$') and #k<48 then keys[#keys+1]=k..'/'..type(v) end
  if #keys>=24 then break end
 end
 table.sort(keys);return table.concat(keys,',')
end
-- Minimise data: never dump raw event arguments, character names or arbitrary strings.
local function collect(t,depth,out)
 if type(t)~='table' or depth>3 or #out>=50 then return end
 local name=t.itemName or t.productName or t.resultItemName
 local id=t.orderId or t.requestId
 if not name and id then name=t.name end
 if type(name)=='string' and #name>0 and #name<=120 then
  local lp=integer(t.totalLaborPower or t.totalLabor or t.totalLp)
  local pay=integer(t.netPayCopper or t.netRewardCopper)
  local q=integer(t.quantity or t.count or t.stackCount)
  local ident=tostring(id or '')
  if #ident>40 or not ident:match('^%d+$') then ident='' end
  out[#out+1]={name=name:gsub('[%c;|~]',' '),lp=lp,pay=pay,q=q,id=ident,fields=keylist(t)}
 end
 for _,k in ipairs({'orders','requests','rows','list','items','order','detail','data'}) do
  if type(t[k])=='table' then collect(t[k],depth+1,out) end
 end
 for i=1,math.min(50,#t) do collect(t[i],depth+1,out) end
end
local function observe(src,v)
 local msg=type(v)
 if src:match('%.IsCraft') and type(v)=='boolean' then O.open=v end
 if msg=='boolean' or msg=='number' then msg=tostring(v) end
 if type(v)=='table' then
  local list={};collect(v,0,list)
  msg='rows='..#list..' fields='..keylist(v)
  if list[1] then msg=msg..' row='..list[1].fields
  elseif type(v[1])=='table' then msg=msg..' row='..keylist(v[1]) end
  for _,r in ipairs(list) do
   local k=r.id~='' and ('#'..r.id) or table.concat({r.name,r.q or '?',r.lp or '?',r.pay or '?'},'/')
   local old=O.seen[k]
   if not old and #O.drafts<50 then
    O.seen[k]=r;O.drafts[#O.drafts+1]=r
    note('draft '..k..' '..r.name..' qty='..(r.q or '?')..' LP='..(r.lp or '?')..' netCopper='..(r.pay or '?'))
   elseif old then
    old.lp=r.lp or old.lp;old.pay=r.pay or old.pay;old.q=r.q or old.q;old.name=r.name
   end
  end
 end
 if O.last[src]~=msg then note(src..' '..msg);O.last[src]=msg end
end
local probes={'IsCraftOrderBoardOpen','IsCraftRequestBoardOpen','GetCraftOrderList','GetCraftRequestList',
 'GetCraftOrders','GetCraftRequests','GetCraftOrderPage','GetCraftRequestPage','GetSelectedCraftOrder','GetSelectedCraftRequest'}
local candidates={'CRAFT_ORDER_BOARD_OPEN','CRAFT_ORDER_LIST','CRAFT_ORDER_LIST_UPDATE','CRAFT_ORDER_DETAIL',
 'CRAFT_REQUEST_BOARD_OPEN','CRAFT_REQUEST_LIST','CRAFT_REQUEST_LIST_UPDATE','CRAFT_REQUEST_DETAIL'}
function O.event(ev,...)
 if not O.active or not O.events[ev] then return end
 O.hits=O.hits+1
 if O.hits<=24 then
  local shape={}
  for i=1,math.min(12,select('#',...)) do shape[i]=type(select(i,...)) end
  note('event '..ev..' args='..table.concat(shape,','))
 end
 for i=1,math.min(5,select('#',...)) do
  local a=select(i,...)
  if type(a)=='table' then observe(ev..'/'..i,a) end
 end
end
function O.sample(label)
 if not O.active then return end
 if label then note(label) end
 for _,p in ipairs(O.readers) do
  if not p.failed then
   local ok,v=pcall(p.fn,p.api)
   if ok then pcall(observe,p.name,v) else p.failed=true;note(p.name..' read failed') end
  end
 end
end
function O.start(w,stamp)
 O.stamp=stamp;O.notes={};O.drafts={};O.seen={};O.last={};O.readers={};O.hits=0;O.elapsed=0;O.age=0
 O.open=nil;O.marks=0;O.active=true;note('start 4.0.2')
 pcall(function() ADDON:ImportAPI(9) end)
 local api={};pcall(function() api.X2Craft=X2Craft end)
 pcall(function() api.X2CraftOrder=X2CraftOrder end)
 pcall(function() api.X2CraftRequest=X2CraftRequest end)
 -- Only discover public names. Never invoke arbitrary methods from enumeration.
 local events={}
 for _,ev in ipairs(candidates) do events[#events+1]=ev end
 local function related(k)
  local z=k:lower()
  return (z:find('craft') or z:find('work')) and (z:find('order') or z:find('request') or z:find('commission'))
 end
 pcall(function()
  for k,v in pairs(_G) do
   if type(k)=='string' and #k<65 and related(k) then
    if k:match('^X2%w+$') and type(v)=='table' then api[k]=v
    elseif k:match('^[A-Z_]+$') and v==k and #events<24 then events[#events+1]=k end
   end
  end
 end)
 local names={}
 for name,a in pairs(api) do
  names[#names+1]=name
  for _,k in ipairs(probes) do
   local fn=field(a,k)
   if type(fn)=='function' then O.readers[#O.readers+1]={api=a,fn=fn,name=name..'.'..k} end
  end
  if type(a)=='table' then
   local extra={}
   for k,v in pairs(a) do
    if type(k)=='string' and type(v)=='function' and (k:lower():find('order') or k:lower():find('request') or k:lower():find('commission')) and #extra<30 then extra[#extra+1]=k end
   end
   table.sort(extra);note(name..' methods='..table.concat(extra,','))
  end
 end
 note('API='..table.concat(names,',')..' readers='..#O.readers)
 local registered={}
 for _,ev in ipairs(events) do
  if not O.events[ev] then
   local ok,result=pcall(function() return w:RegisterEvent(ev) end)
   O.events[ev]=ok and result~=false
  end
  if O.events[ev] then registered[#registered+1]=ev end
 end
 note('registration without error (not proof) '..table.concat(registered,','))
 O.sample('baseline')
end
function O.stop()
 if not O.active then return end
 pcall(O.sample,'finish');O.active=false;note('events='..O.hits..' drafts='..#O.drafts)
end
function O.tick(dt)
 if not O.active or type(dt)~='number' or dt<=0 then return end
 O.elapsed=O.elapsed+dt;O.age=O.age+dt
 if O.age>=180000 then O.stop();return 'export' end
 if O.elapsed>=1500 then O.elapsed=0;O.sample();return 'refresh' end
end
function O.rank(state,now,limit,bank)
 local rows={};local t=AE_Trading.seconds(now)
 for _,v in ipairs(state.orders) do
  local when=AE_Trading.seconds(v.time)
  if integer(v.lp) and v.lp>0 and integer(v.pay) and integer(v.cost or 0) then
   local gain=v.pay-(v.cost or 0)
   local status,priority='В пределах лимитов',1
   if not when or not t or t<when or t-when>1800 then status='Устарел · проверь заново';priority=4
   elseif gain<=0 then status='Нет прибыли';priority=3
   elseif limit and v.lp>limit then status='Сверх лимита на '..(v.lp-limit)..' ОР';priority=2 end
   if priority<=2 and (v.cost or 0)>bank then
    status=(priority==2 and status..' · ' or '')..'не хватает '..gold(v.cost-bank)..' з.';priority=2
   end
   rows[#rows+1]={v=v,gain=gain,rate=gain*1000/v.lp,status=status,priority=priority}
  end
 end
 table.sort(rows,function(a,b)
  if a.priority~=b.priority then return a.priority<b.priority end
  if a.rate~=b.rate then return a.rate>b.rate end
  return a.v.name<b.v.name
 end)
 return rows
end
function O.pages(state,now,limit,bank)
 local rows=O.rank(state,now,limit,bank)
 local info={'Заказы · '..#rows..' из 12    |    Черновики · '..#O.drafts,
  '1. Внеси выплату на руки, расходы и ОР за всю партию.',
  '2. В «Плане» выбери режим «Заказы» для подбора по лимитам.',
  'Лимит ОР '..tostring(limit or 'не задан')..' · свободно '..gold(bank)..' з.',
  'По доходу на 1 000 ОР · сначала в пределах лимитов'}
 for i=1,math.min(5,#rows) do
  local r=rows[i];info[#info+1]=i..'. '..r.v.name..' · '..gold(r.rate)..' з. · '..r.status
 end
 info[#info+1]='«Далее» — детали и черновики. Проверь наличие на доске.'
 if #O.notes>0 and #O.drafts==0 then info[#info+1]='Строки не распознаны. Доступен ручной ввод.' end
 local pages={{text=table.concat(info,'\n')}}
 for _,r in ipairs(rows) do
  local v=r.v
  pages[#pages+1]={row={order=v},text=table.concat({v.name..' · '..(v.place or 'место не указано'),
   'Введено вручную '..v.time,'Выплата '..gold(v.pay)..' з. · расходы '..gold(v.cost or 0)..' з.',
   'Чистыми '..gold(r.gain)..' з. за '..v.lp..' ОР','На 1 000 ОР '..gold(r.rate)..' з.',r.status,
   'Сверь мастерство, наличие и итоговые ОР в лупе.'},'\n')}
 end
 for _,r in ipairs(O.drafts) do
  pages[#pages+1]={row={draft=r},text='Черновик · '..r.name..' × '..(r.q or '?')..'\nПроверь сумму на руки и ОР за весь заказ через лупу.\nНажми «Внести заказ», чтобы подтвердить данные.'}
 end
 return pages
end
function O.report(state,now,limit,bank)
 local out={'AE250 orders · test='..(O.active and 'active' or (#O.notes>0 and 'done' or 'not started'))}
 for _,v in ipairs(state.orders) do
  local name=v.name:gsub('[%c;|~]',' ')
  local place=(v.place or ''):gsub('[%c;|~]',' ')
  out[#out+1]=table.concat({'AE3ORDER',v.time,name,v.pay,v.lp,v.cost or 0,place},'~')
 end
 for _,line in ipairs(O.notes) do out[#out+1]='AE250 '..line end
 for _,r in ipairs(O.rank(state,now,limit,bank)) do
  local v=r.v
  out[#out+1]='AE250 '..v.time..' '..v.name..' '..(v.place or '')..' netPay='..gold(v.pay)..' cost='..gold(v.cost or 0)..' LP='..v.lp..' gold/1000='..gold(r.rate)..' '..r.status
 end
 return out
end
