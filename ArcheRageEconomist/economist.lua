-- Manual read-only market observations; Lua 5.1 syntax.
local VERSION, KEY = '4.7.2', 'AE_market_pages_v2'
local db, ui, scan, lastReport = nil, nil, {}, {}
local fee, budget = 0.05, 0 -- set by the player
local function log(s) AE_TradeUI.lastNotice=tostring(s);AE_TradeUI.noticeChanged=true;ADDON:ChatLog('[AE] '..tostring(s)) end
local function safe(f) return function(...) local ok,e=pcall(f,...); if not ok then log('Ошибка: '..tostring(e)) end end end
ADDON:ImportAPI(51); ADDON:ImportAPI(39); ADDON:ImportObject(0); ADDON:ImportObject(2)
local function clean(s) return (tostring(s or ''):gsub('[\r\n\t;|]', ' ')) end
local function join(fields,sep)
 local out={}; for i=1,#fields do local v=fields[i]; if v==nil then error('Отсутствует поле отчёта '..i) end; out[i]=tostring(v) end; return table.concat(out,sep)
end
local function num(s) local n=tonumber(s); if n and n==n and n>=0 and n<=9007199254740991 and n%1==0 then return n end end
local function gold(n) return n and string.format('%.4f',n/10000) or '?' end
local function stamp()
 local ok,t=pcall(function() return X2Time:GetServerTime() end)
 if ok and type(t)=='table' and tonumber(t.year) and tonumber(t.month) and tonumber(t.day) then
 return string.format('%04d-%02d-%02d %02d:%02d:%02d',t.year,t.month,t.day,tonumber(t.hour) or 0,tonumber(t.minute or t.min) or 0,tonumber(t.second or t.sec) or 0) end
 return 'unknown'
end
local function serverEndHHMM(observed,left)
 left=num(left)
 if not left then return 'unavailable' end
 local hour,minute,second
 if type(observed)=='string' then
  hour,minute,second=observed:match('^%d%d%d%d%-%d%d%-%d%d (%d%d):(%d%d):(%d%d)$')
  hour,minute,second=tonumber(hour),tonumber(minute),tonumber(second)
 end
 if not hour or not minute or not second then
  local ok,t=pcall(function() return X2Time:GetServerTime() end)
  hour=ok and type(t)=='table' and tonumber(t.hour) or nil
  minute=ok and type(t)=='table' and tonumber(t.minute or t.min) or nil
  second=ok and type(t)=='table' and tonumber(t.second or t.sec) or nil
 end
 if not hour or not minute or not second then return 'unavailable' end
 local total=hour*3600+minute*60+second+left
 return string.format('%02d:%02d',math.floor(total/3600)%24,math.floor(total/60)%60)
end
-- Saved records from older clients may omit fields. Do not invent dates.
local function savedTime(a)
 if type(a)=='table' and type(a.time)=='string' and a.time:match('^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d$') then return a.time end
 return ''
end
local function validHistory(a)
 if savedTime(a)=='' or not num(a.id) or not num(a.grade) or type(a.name)~='string' or type(a.rows)~='table' or #a.rows~=14 then return false end
 for i=1,14 do local r=a.rows[i]; if type(r)~='table' or num(r.i)~=i or not num(r.week) or not num(r.day) or not num(r.min) or not num(r.max) or not num(r.volume) then return false end end
 return true
end
local function getDB()
 if db then return db end
 local ok,d=pcall(function() return ADDON:LoadData(KEY) end)
 if not ok then error('LoadData: '..tostring(d)) end
 db=type(d)=='table' and d or {}; if type(db.rows)~='table' then db.rows={} end
 if type(db.asr)~='table' then db.asr={} end
 if type(db.inventory)~='table' then db.inventory={} end
 if type(db.snapshots)~='table' then db.snapshots={} end
 if type(db.market)~='table' then db.market={} end
 if type(db.diagnostics)~='table' then db.diagnostics={} end
 if type(db.wallet471)~='table' then db.wallet471={} end
 if db.lastExport471~=nil and type(db.lastExport471)~='table' then db.lastExport471=nil end
 if type(db.planBudget)=="number" and db.planBudget>=0 then budget=db.planBudget end
 if type(db.planFee)=="number" and db.planFee>=0 and db.planFee<1 then fee=db.planFee end
 if db.sessionSchema~=1 then
  db.rows={}; db.market={}; db.wideLots={}; db.wideReport=nil; db.inventory={}; db.diagnostics={}
  db.sessionSchema=1
  if db.maxLP==nil then db.maxLP=0 end
 end
 if type(db.watch42)~='table' then db.watch42={} end
 db.version=VERSION; return db
end
local function save()
 local d=getDB(); local ok,r=pcall(function() return ADDON:SaveData(KEY,d) end)
 if not ok or r==false then log('SaveData не подтвержден; данные остаются в памяти.') end
end
local bidBook,boardState={},nil
local function rememberBids(rows)
 for _,r in ipairs(rows) do
  if r.articleId~='' and num(r.itemType) and r.grade>=0 and r.stackCount and r.stackCount>0 then
   bidBook[r.articleId]=(num(r.bidPriceStr) or 0)>0 and r or nil
  end
 end
end
local function clearBids() for k in pairs(bidBook) do bidBook[k]=nil end end
local function key(r) return tostring(r.itemType)..':'..tostring(r.grade) end
local function normalize(info,idx,page,ts)
 if type(info)~='table' or not info.itemType or not info.name then return nil end
 return {time=ts,page=page,idx=idx,name=clean(info.name),itemType=num(info.itemType) or clean(info.itemType),grade=num(info.itemGrade) or -1,articleId=clean(info.articleId):lower(),stack=num(info.stack),stackCount=num(info.stackCount),directPriceStr=clean(info.directPriceStr),bidPriceStr=clean(info.bidPriceStr),auctionOnly=info.auction_only==true and 'true' or (info.auction_only==false and 'false' or 'unknown')}
end
local function eligible(r)
 local q=num(r.stackCount); local p=num(r.directPriceStr)
 if q and q>0 and p and p>0 and r.auctionOnly~='true' and r.articleId and r.articleId~='' then return p,q end
end
local pendingHistory, pendingSearch, eventReady, lastRequest, lastHistoryRequest = nil,nil,false,nil,nil
local batch=nil
local batchClock=0
local historyComplete=false
local fullReport
local finishWide
local collectNext,inventoryNote,visibleRequest
local fieldsSeen={}

local function stopBatch(msg)
 if batch then local old=batch;batch=nil;finishWide(old,msg) end
end
local function diag(msg) local d=getDB(); local a=d.diagnostics; a[#a+1]={time=stamp(),msg=clean(msg)}; while #a>40 do table.remove(a,1) end; log(msg) end
local function waitGuard(previous)
 local t=stamp(); if t=='unknown' then return t end
 if previous and t==previous then log('Подожди 2 секунды между запросами.'); return nil end
 return t
end
local function lookupCurrent(name,grade)
 local found=nil
 local function consider(r)
 if r.name==name and tonumber(r.grade)==tonumber(grade) then
 if found and found~=r.itemType then return false end; found=r.itemType end; return true end
 for i=1,math.min(num(X2Auction:GetSearchedItemCount()) or 0,9) do
 local r=normalize(X2Auction:GetSearchedItemInfo(i),i,1,stamp()); if r and not consider(r) then return nil end end
 for _,r in ipairs(scan) do if not consider(r) then return nil end end
 return found
end
local function historyRequest(row)
 if not eventReady then log('Событие недоступно; пока только штатный график.'); return end
 local t=waitGuard(lastHistoryRequest); if not t then return end
 if pendingHistory then log('История уже запрошена; дождись ответа или сбрось запрос.'); return end
 local r=type(row)=='table' and row or normalize(X2Auction:GetSearchedItemInfo(1),1,1,t)
 if not r or not num(r.itemType) or r.grade<0 then log('Сначала найди нужный товар. Запрос истории относится к первому лоту.'); return end
 historyComplete=false; pendingHistory={id=r.itemType,name=r.name,grade=r.grade}; lastHistoryRequest=t
 local ok,err=pcall(function() return X2Auction:AskMarketPrice(r.itemType,r.grade,false) end)
 if not ok or err==false then pendingHistory=nil; log('Запрос истории не принят: '..tostring(err)); return end
end
local function receiveHistory(name,grade,openUi,values)
 if type(name)~='string' or not num(grade) or type(values)~='table' then log('DIAGONAL_ASR: неизвестная структура ответа.'); return end
 local id; local matched=false
 if pendingHistory and pendingHistory.name==name and tonumber(pendingHistory.grade)==tonumber(grade) then id=pendingHistory.id; pendingHistory=nil; matched=true
 else id=lookupCurrent(name,grade) end
 if not id then log('DIAGONAL_ASR: не удалось однозначно определить ID '..clean(name)); return end
 local rows={}; for i=1,14 do local a=values[i]; if type(a)=='table' then
 local v,w,mn,mx,dy=num(a.volume),num(a.weeklyAvg),num(a.minPrice),num(a.maxPrice),num(a.dailyAvg)
 if v and w and mn and mx and dy then rows[#rows+1]={i=i,volume=v,week=w,min=mn,max=mx,day=dy} end end end
 if #rows~=14 then log('DIAGONAL_ASR неполный: '..#rows..'/14. Старый снимок не заменен.'); return end
 AE_Report.historyDates(rows)
 local d=getDB(); local k=tostring(id)..':'..grade
 d.asr[k]={id=id,name=clean(name),grade=grade,time=stamp(),rows=rows}; if matched and #rows==14 then historyComplete=true end
 -- Dates are captured with the response, never inferred later.
 local keys={}; local invalid=0
 for key,a in pairs(d.asr) do if validHistory(a) then keys[#keys+1]={k=key,t=savedTime(a)} else invalid=invalid+1 end end
 table.sort(keys,function(a,b) if a.t==b.t then return tostring(a.k)<tostring(b.k) end return a.t<b.t end)
 for j=1,math.max(0,#keys-500) do d.asr[keys[j].k]=nil end
 if not batch and not AE_Routes.busy then save() end
end
local function fold(name)
 local s=name:lower()
 local upper='АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ'
 local lower='абвгдеёжзийклмнопрстуфхцчшщъыьэюя'
 for i=1,#upper,2 do s=s:gsub(upper:sub(i,i+1),lower:sub(i,i+1)) end
 return s
end
local states={sale='Продажа',unchecked='Без проверки',same='Сумма совпала',higher='Ставка выше',missing='Лот не найден',unknown='Неясно',raw='Сырой bidState',manual='Ручная отметка'}
local function monitor(s)
 AE_Own.apply(s,getDB(),fold,stamp,log,gold)
end
local function startWide(targets,watchOnly)
 if batch or pendingHistory or pendingSearch then log('Заверши текущий запрос перед обзором.');return end
 local d=getDB()
 if not targets then d.market={};d.rows={};scan={};lastReport={} end
 local s=AE_Market.new();s.wide=true;batch=s
 pcall(function() ADDON:ImportAPI(9) end)
 s.ranges={};s.records={};s.completed=0;s.missed={};s.fingerprints={}
 s.again={};s.historyTried={};s.pricedIds={};s.previewAt=0
 s.observed={};s.results45={};s.checked44={};s.failed44={}
 s.catalog471,s.catalogAvailable471=AE_Report.loadCatalog()
 s.catalogDirty471=AE_Report.seedCatalog471(s.catalog471,d.lastScan471,d.wideLots,bidBook)
 s.lots471={};s.types471={};s.timing471={};s.elapsed471=0
 s.player44,d.identity44=AE_Own.player()
 if d.player44 and d.player44~=s.player44 then
  d.watch42={};d.cursor=nil;d.wideLots={};d.coverage461=nil;d.lastExport471=nil;clearBids()
 end
 d.player44=s.player44
 if targets then
  s.focus=true;s.names={};s.queries=targets;s.watchOnly=watchOnly
  for _,n in ipairs(targets) do
   local k=fold(n)
   if not s.names[k] then s.names[k]=true;table.insert(s.ranges,{name=n,label=n}) end
  end
  s.totalRanges=#s.ranges
  log('Поиск · '..s.totalRanges..' назв.')
  return
 end
  for id=#AE_Categories,1,-1 do table.insert(s.ranges,{category=id,label=AE_Categories[id]}) end
 s.totalRanges=#s.ranges
 if d.cursor and d.cursor.schema44~=2 then d.cursor=nil end
 if not targets and AE_Trading.restore(s,d,stamp()) then for _,r in ipairs(s.records) do s.observed[r.articleId]=r end;for id,r in pairs(bidBook) do s.observed[id]=r end;log('Продолжаю сохранённый обход со страницы '..s.page)
 else d.cursor=nil;clearBids() end
 d.focus42=nil;d.offers={}
 -- Preserve names for a bounded recovery pass, never reuse their old prices.
 s.old44=d.cursor and d.cursor.old44 or {}
 if not d.cursor then
  for _,r in ipairs(d.wideLots or {}) do
   if r.name and r.category44 then s.old44[r.name]=r.category44 end
  end
 end
 if not targets then getDB().wideLots=s.records end
 getDB().wideReport={time=stamp(),lines={'AE6 Начат новый проход; результат промежуточный.'}}
 log('Обзор запущен. Разделов: '..s.totalRanges..'. Оставь аукцион открытым.')
end
local function coverage(s)
 local t=s.ranges[#s.ranges]
 if s.verifySet then return 'Обзор: категорий и диапазонов '..s.completed..'/'..s.totalRanges..', уникальных лотов '..s.count..', страниц перепроверки '..s.probe.pages..(t and (' · '..t.label) or '') end
 return 'Пройдено '..s.completed..'/'..s.totalRanges..', пропусков '..s.holes..
  ', страниц с данными '..s.pages..', товаров '..(s.types or 0)..', уникальных лотов с выкупом '..s.count..
  (t and (', сейчас '..t.label..', стр. '..s.page) or '')
end
finishWide=function(s,reason)
 local d=getDB()
 local now=stamp()
 local timings={'TIMING471 scope='..(s.focus and 'exact' or 'wide')..
  ' status='..(s.finished and 'finished' or 'paused')..' totalSeconds='..string.format('%.3f',s.elapsed471/1000)}
 local timingNames={}
 for name in pairs(s.timing471) do timingNames[#timingNames+1]=name end
 table.sort(timingNames)
 for _,name in ipairs(timingNames) do
  local timing=s.timing471[name]
  timings[#timings+1]='TIMING471 seconds='..string.format('%.3f',timing.total/1000)..
   ' retrySeconds='..string.format('%.3f',timing.retry/1000)..' range='..name..
   (timing.skipReason and (' skippedNames='..timing.skippedNames..' skipReason='..timing.skipReason) or '')
 end
 d.timing471={time=now,lines=timings}
 if s.finished and not s.focus and not s.verifySet then
  local oldStuck,newStuck=d.stuck472 or {},{}
  for label in pairs(s.problem472 or {}) do newStuck[label]=(oldStuck[label] or 0)+1 end
  d.stuck472=newStuck
 end
 if s.catalogDirty471 and (s.catalogAvailable471==false or not AE_Report.saveCatalog(s.catalog471)) then
  diag('CATALOG471 SaveData=недоступно')
 end
 if s.finished and not s.focus and not s.verifySet and not s.legacyCursor471 then
  d.scanDiff471,d.lastScan471=AE_Report.scan471(s,d.lastScan471,now)
 end

 monitor(s)
 if s.focus then
  pendingHistory=nil
  if not s.finished or s.holes>0 then
   if not s.skipExport then save() end
   log('Поиск неполный. Предыдущий обзор не заменён.');return
  end
  local kept={}
  for _,r in ipairs(d.wideLots or {}) do if not s.names[fold(r.name)] then kept[#kept+1]=r end end
  local priorCat={}
  for _,r in ipairs(d.wideLots or {}) do if r.category44 then priorCat[r.name]=r.category44 end end
  for _,r in ipairs(s.records) do r.category44=priorCat[r.name] end
  for id,r in pairs(bidBook) do if s.names[fold(r.name)] then bidBook[id]=nil end end
  local count=0
  for _,r in pairs(s.observed) do rememberBids({r});count=count+1 end
  for _,r in ipairs(s.records) do kept[#kept+1]=r end
  d.wideLots=kept
  d.focus42={time=stamp(),query=table.concat(s.queries,', '),count=count}
   if not s.skipExport then fullReport(false,true) end
  local best,higher,missing=nil,0,0
  for _,r in ipairs(s.records) do
   local price,qty=eligible(r)
   if price then best=math.min(best or math.huge,price/qty) end
  end
  for _,b in pairs(d.watch42) do
   if b.state=='higher' then higher=higher+1 elseif b.state=='missing' then missing=missing+1 end
  end
  if s.watchOnly then log('Выше ставки: '..higher..' · не найдено: '..missing)
  else log('Лотов '..count..(best and (' · мин. '..gold(best)..' з. за шт.') or ' · без выкупа')) end
  return
 end
 for i,row in ipairs(s.records) do
  local latest=s.observed[row.articleId]
  if latest and latest~=row and eligible(latest) then s.records[i]=latest end
 end
 d.wideLots=s.records
 local lines={'SCAN '..(s.finished and (s.holes==0 and 'done' or 'partial') or 'paused')..' '..clean(reason)}
 table.insert(lines,1,coverage(s))
 local coverageLine,snapshot=AE_Report.coverage(s,d.coverage461,now)
 if snapshot then d.coverage461=snapshot end
 lines[#lines+1]=coverageLine
 if s.finished and s.legacyCursor471 then
  lines[#lines+1]='SCAN_DIFF status=unavailable reason=legacy_cursor'
 end
 for _,msg in ipairs(s.softPages461 or {}) do lines[#lines+1]=msg end
 for _,name in ipairs(AE_Priority45) do
  local r=s.results45[name] or {}
  lines[#lines+1]='PRIORITY45 '..name..' status='..(r.status or 'pending')..' lots='..(r.count or 0)..' qty='..(r.qty or 0)..' time='..(r.time or '-')
 end
 lines[#lines+1]='RECOVERY44 extraNames='..(s.recovery44 or 0)..' split='..(s.splits44 or 0)..' softEnds='..(s.softEnds or 0)
 local stuckRanges472=0
 for _,c in pairs(d.stuck472 or {}) do if c>=1 then stuckRanges472=stuckRanges472+1 end end
 lines[#lines+1]='STUCK472 knownRanges='..stuckRanges472
 table.insert(lines,2,'AE250 Повторных запросов '..(s.retries or 0)..', страниц с данными после повтора '..(s.recovered or 0)..', пропусков '..s.holes)
 if s.holes>0 then table.insert(lines,3,'Неполный обзор. Перепроверь цены и наличие перед покупкой.') end
 for _,miss in ipairs(s.missed) do lines[#lines+1]='Пропуск: '..miss end
 if not s.focus then d.coverageHoles=s.holes end
 if s.finished then d.cursor=nil else AE_Trading.checkpoint(s,d,stamp()) end
 d.wideReport={collector=true,time=now,lines=lines}
 pendingHistory=nil
 if s.skipExport then return end
 if not s.finished then save();log('Обход сохранён на паузе. Продолжить можно кнопкой обхода.');return end
 if s.auto and collectNext then collectNext() else fullReport(false,true) end
end
-- 4.7.2: диапазоны, которые в прошлых обходах возвращали пустую страницу при счётчике 50,
-- проверяются один раз без повторов. Каждый 4-й подряд обход проверяет их как раньше.
local STUCK_SHORTCUT=true -- false отключает пропуск повторов
local STUCK_SEED={
  ['Приправы / ур. 0–55']=1,
  ['Приправы / ур. 56–125']=1,
  ['Масла / ур. 0–55']=1,
  ['Масла / ур. 56–125']=1,
  ['Мебель / ур. 2–55']=1,
  ['Мебель / ур. 0–1 / кач. 13']=1,
  ['Мебель / ур. 0–1 / кач. 12']=1,
  ['Мебель / ур. 0–1 / кач. 11']=1,
  ['Мебель / ур. 0–1 / кач. 10']=1,
  ['Мебель / ур. 0–1 / кач. 9']=1,
  ['Мебель / ур. 0–1 / кач. 8']=1,
  ['Мебель / ур. 0–1 / кач. 7']=1,
  ['Мебель / ур. 0–1 / кач. 2']=1,
  ['Ремесленные материалы / ур. 56–125']=1,
  ['Ремесленные материалы / ур. 2–55']=1,
  ['Ремесленные материалы / ур. 0–1 / кач. 13']=1,
  ['Ремесленные материалы / ур. 0–1 / кач. 12']=1,
  ['Ремесленные материалы / ур. 0–1 / кач. 11']=1,
  ['Ремесленные материалы / ур. 0–1 / кач. 10']=1,
  ['Ремесленные материалы / ур. 0–1 / кач. 9']=1,
  ['Ремесленные материалы / ур. 0–1 / кач. 8']=1,
  ['Ремесленные материалы / ур. 0–1 / кач. 2']=1,
  ['Стекло / ур. 0–55']=1,
  ['Стекло / ур. 56–125']=1,
  ['Детали / ур. 0–55']=1,
  ['Детали / ур. 56–125']=1,
  ['Проверка · Золотой соверен']=1,
  ['Приправы']=1,
  ['Масла']=1,
  ['Стекло']=1,
  ['Детали']=1,
}
local function stuckKnown(label)
 if not STUCK_SHORTCUT or not label then return false end
 local d=getDB()
 if type(d.stuck472)~='table' then
  d.stuck472={}
  for k,v in pairs(STUCK_SEED) do d.stuck472[k]=v end
 end
 local c=d.stuck472[label]
 return c~=nil and c>=1 and c%4~=0
end
local function queueCatalogRetry(s,t,soft)
 if not t.category or s.focus or s.verifySet or t.catalogQueued471 or (not soft and stuckKnown(t.label)) then return false end
 local names,seen={},{}
 for _,item in pairs(s.catalog471) do
  if item.category==t.category and (not t.grade or item.grade==t.grade) then
   local name=fold(item.name)
   if not seen[name] then names[#names+1]=item.name;seen[name]=true end
  end
 end
 if #names==0 then return false end
 table.sort(names)
 t.catalogQueued471=true
 s.catalogRetries471=s.catalogRetries471 or {}
 s.catalogRetries471[#s.catalogRetries471+1]={label=t.label,page=s.page,names=names,category=t.category,grade=t.grade,
  soft=soft,remaining=#names,added=0,failed=0}
 return true
end
local CATALOG_RETRY_LIMIT_MS=60000
local function nextRange(s,problem)
 s.attempts=0;s.candidate=nil
 local t=table.remove(s.ranges)
 if problem and t.label and not t.catalogRetry471 and not s.verifySet then
  s.problem472=s.problem472 or {};s.problem472[t.label]=true
 end
 if t.catalogRetry471 then
  local retry=s.catalogRetries471[t.catalogRetry471]
  retry.remaining=retry.remaining-1
  if problem then
   retry.failed=retry.failed+1
   local skipped=0
   while s.ranges[#s.ranges] and s.ranges[#s.ranges].catalogRetry471==t.catalogRetry471 do
    table.remove(s.ranges)
    skipped=skipped+1
   end
   s.totalRanges=s.totalRanges-skipped
   retry.remaining=0
   local timing=s.timing471['exact retry · '..retry.label]
   timing.skippedNames=skipped
   timing.skipReason=problem
  end
  if retry.remaining==0 then
   local recovered=retry.added>0 and retry.failed==0
   retry.recovered=recovered
   if retry.soft and not recovered then
    s.softEnds=(s.softEnds or 0)+1
    s.softPages461=s.softPages461 or {}
    s.softPages461[#s.softPages461+1]='SOFT_END461 page='..retry.page..' total=50 range='..retry.label
   elseif recovered and not retry.soft then s.holes=s.holes-1 end
   diag('CATALOG471 retryRange='..retry.label..' exactNames='..#retry.names..
    ' lotsAdded='..retry.added..' failedNames='..retry.failed..' recovered='..tostring(recovered))
  end
 end
 if t.priority45 then
  local count=t.hits45 or 0
  local status=count>0 and 'found' or 'empty'
  if problem then status=t.secondPass and 'partial' or 'retry' end
  s.results45[t.name]={status=status,count=count,qty=t.qty45 or 0,time=stamp()}
 end
 if not problem and t.name then s.checked44[fold(t.name)]=true end
 if t.catalogRetry471 then
  if not problem then s.completed=s.completed+1 end
 elseif problem and not t.secondPass and not s.verifySet and not stuckKnown(t.label) then
  t.secondPass=true;t.restartPage=s.page;s.again[#s.again+1]=t
 elseif problem then
  if t.category then s.failed44[t.category]=true end
  s.holes=s.holes+1
  table.insert(s.missed,t.label..', стр. '..s.page..' — '..problem)
  diag(s.missed[#s.missed])
  if t.empty50471 then queueCatalogRetry(s,t,false) end
 elseif not s.verifySet then s.completed=s.completed+1;if t.label and s.problem472 then s.problem472[t.label]=nil end end
 s.page=(s.ranges[#s.ranges] or {}).restartPage or 1;s.phase='send';s.age=0;s.retry=false
 if #s.ranges==0 and #s.again>0 then s.ranges=s.again;s.again={};s.page=s.ranges[#s.ranges].restartPage or 1 end
end
local function retryPage(s,reason)
 if (s.ranges[#s.ranges] or {}).catalogRetry471 then
  nextRange(s,'first_failure: '..reason)
  return
 end
 s.attempts=(s.attempts or 0)+1
 s.delay=math.min(4000,(s.delay or 1500)+750)
 if s.attempts>=(s.verifySet and 3 or 2) or (stuckKnown((s.ranges[#s.ranges] or {}).label) and tostring(reason):find('пустая страница',1,true)) then nextRange(s,reason)
 else
  s.retries=(s.retries or 0)+1
  s.retry=true;s.age=0;s.phase='send';s.lastProbe=reason
 end
end
local function wideStep(s,dt)
 if type(dt)~='number' or dt<=0 then return end
 s.clock=s.clock+dt;s.age=s.age+dt
 s.elapsed471=s.elapsed471+dt
 local active=s.ranges[#s.ranges]
 if active then
  local retry=active.catalogRetry471 and s.catalogRetries471[active.catalogRetry471]
  local name=retry and ('exact retry · '..retry.label) or active.label
  local timing=s.timing471[name] or {total=0,retry=0}
  timing.total=timing.total+dt
  if retry or active.secondPass or s.retry then timing.retry=timing.retry+dt end
  s.timing471[name]=timing
  if retry then
   retry.elapsed=(retry.elapsed or 0)+dt
   if retry.elapsed>=CATALOG_RETRY_LIMIT_MS then
    nextRange(s,'time_limit_60s')
    return
   end
  end
 end
 if pendingHistory and s.earlyHistoryAt and s.clock-s.earlyHistoryAt>=12000 then pendingHistory=nil;s.earlyHistoryAt=nil end
 if s.phase=='history' then
  s.earlyHistoryAt=nil
  if s.age<2200 then return end
  if pendingHistory and s.age<12000 then return end
  pendingHistory=nil;s.age=0
  local r=table.remove(s.queue)
  if r then historyRequest({itemType=r.id,grade=r.grade,name=r.name});return end
  s.finished=true
  stopBatch(s.focus and 'поиск окончен' or 'обход известных категорий окончен');return
 end
 local t=s.ranges[#s.ranges]
 if not t and not s.catalogStarted471 and s.catalogRetries471 then
  s.catalogStarted471=true
  for index,retry in ipairs(s.catalogRetries471) do
   for _,name in ipairs(retry.names) do
    s.ranges[#s.ranges+1]={name=name,label=name,catalogRetry471=index}
    s.totalRanges=s.totalRanges+1
   end
  end
  s.phase='send';s.age=0;s.page=1;return
 end
 if not t and not s.focus and not s.extra44 then
  s.extra44=true
  -- Refresh known missing tracked lots by exact name, even if a category failed.
  local names={}
  for id,b in pairs(getDB().watch42) do
   if not s.observed[id] and b.state~='missing' then names[b.name]=true end
  end
  local found,recover={},{}
  for _,row in pairs(s.observed) do found[row.name]=true end
  local attempted={}
  for _,retry in ipairs(s.catalogRetries471 or {}) do
   for _,name in ipairs(retry.names) do attempted[fold(name)]=true end
  end
  for name,cat in pairs(s.old44 or {}) do
   if s.failed44[cat] and not found[name] and not names[name] and not attempted[fold(name)] then recover[#recover+1]=name end
  end
  table.sort(recover)
  for i=1,math.min(12,#recover) do names[recover[i]]=true end
  s.recovery44=math.min(12,#recover)
  local priority={}
  for _,n in ipairs(AE_Priority45) do names[n]=true;priority[n]=true end
  for name in pairs(names) do
   table.insert(s.ranges,{name=name,priority45=priority[name],label='Проверка · '..name})
   s.totalRanges=s.totalRanges+1
  end
  if #s.ranges>0 then s.phase='send';s.age=0;s.page=1;return end
 end
 if not t then
  s.queue={};local seen={}
  if s.focus then
   if not s.watchOnly and s.holes==0 then
    for _,r in pairs(s.observed) do
     local k=key(r)
     if not seen[k] then seen[k]=true;table.insert(s.queue,{id=r.itemType,name=r.name,grade=r.grade}) end
    end
   end
   s.phase='history';s.age=2200;return
  end
  local bidSlots=0
  for _,r in pairs(bidBook) do
   local k=key(r)
   if bidSlots<20 and r.stackCount==1 and not seen[k] and #s.queue<100 then
    table.insert(s.queue,{id=r.itemType,grade=r.grade,name=r.name});seen[k]=true;bidSlots=bidSlots+1
   end
  end
  local remaining={}
  for k,b in pairs(s.books) do if not seen[k] then remaining[#remaining+1]=b end end
  table.sort(remaining,function(a,b) if #a.lots==#b.lots then return a.id<b.id end;return #a.lots>#b.lots end)
  for _,b in ipairs(remaining) do
   if #s.queue>=100 then break end
   local h=getDB().asr[b.id..':'..b.grade]
   if not validHistory(h) or h.time:sub(1,10)~=stamp():sub(1,10) then table.insert(s.queue,1,b) end
  end
  s.phase='history';s.age=2200;return
 end
 if s.phase=='send' then
  if s.age<(s.delay or 1500) then return end
  s.candidate=nil;s.nextRead=0
  s.event=false;s.age=0;s.phase='wait';s.lastProbe='нет события'
  if s.page==1 and not s.retry then log(t.label..' · '..(s.totalRanges-#s.ranges+1)..'/'..s.totalRanges) end
  local ok,val=pcall(function()
   return X2Auction:SearchAuctionArticle(s.page,t.lo or 0,t.hi or 125,t.grade or 1,t.category or 0,false,t.name or '','','')
  end)
  if not ok or val==false then retryPage(s,'отказ запроса: '..tostring(val)) end
  return
 end
 if s.age>=9000 then retryPage(s,s.lastProbe);return end
 if not s.event or s.age<750 or s.age<(s.nextRead or 0) then return end
 s.nextRead=s.age+200
 local page=num(X2Auction:GetSearchedItemPage())
 local n=num(X2Auction:GetSearchedItemCount())
 local total=num(X2Auction:GetSearchedItemTotalCount())
 s.lastProbe='клиент: стр. '..tostring(page)..', строк '..tostring(n)..', счётчик '..tostring(total)
 if page~=s.page or not n or n>9 or not total then return end
 if n==0 then
  if s.age<(total>0 and (s.retry and 5500 or 3500) or 3000) then return end
  t.empty50471=total==50
  -- A counter of 50 can be a stale ceiling. Verify by a narrower query on the second pass.
  if total==50 and t.secondPass and t.category and not t.parent and page==1 and s.retry then
   table.remove(s.ranges)
   s.splits44=(s.splits44 or 0)+1
   for _,lim in ipairs({{56,125},{0,55}}) do
    table.insert(s.ranges,{category=t.category,parent=t.label,depth=1,lo=lim[1],hi=lim[2],
      label=t.label..' / ур. '..lim[1]..'–'..lim[2],secondPass=true})
   end
   s.totalRanges=s.totalRanges+1;s.attempts=0;s.retry=false;s.phase='send';s.age=0;s.page=1;return
  end
  if total==0 then s.empty=(s.empty or 0)+1;nextRange(s)
  elseif t.catalogRetry471 then retryPage(s,'пустая страница при счётчике '..total)
  elseif AE_Report.softEnd(total,page,s.retry,t.parent~=nil) then
   if not queueCatalogRetry(s,t,true) then
    s.softPages461=s.softPages461 or {}
    s.softPages461[#s.softPages461+1]='SOFT_END461 page='..page..' total='..total..' range='..t.label
    s.softEnds=(s.softEnds or 0)+1
   end
   nextRange(s)
  else retryPage(s,'пустая страница при счётчике '..total) end
  return
 end
 local rows,ids,pageIds={},{},{}
 local time=stamp()
 for i=1,n do
  local info=X2Auction:GetSearchedItemInfo(i)
  if type(info)=='table' then
   for k,v in pairs(info) do if type(k)=='string' and k:match('^[%w_]+$') then fieldsSeen[k]=type(v) end end
  end
  local r=normalize(info,i,page,time)
  if not r or not num(r.itemType) or r.grade<0 or r.articleId=='' then return end
  local recovery=t.catalogRetry471 and s.catalogRetries471[t.catalogRetry471]
  local known=recovery and s.catalog471[AE_Report.catalogKey471(r)]
  r.category44=t.category or (s.observed[r.articleId] or {}).category44 or
   (known and known.category) or (s.old44 or {})[r.name]
  AE_Own.read(info,r,s.player44)
  if pageIds[r.articleId] then s.lastProbe='повтор ID внутри страницы';s.candidate=nil;return end
  pageIds[r.articleId]=true
  ids[#ids+1]=r.articleId
  if t.name and not fold(r.name):find(fold(t.name),1,true) then s.lastProbe='другая выдача';return end
  if not t.name or fold(t.name)==fold(r.name) then rows[#rows+1]=r end
 end
 table.sort(ids)
 local fingerprint=table.concat(ids,':')
 if t.name then fingerprint=t.name..':'..fingerprint end
 if t.catalogRetry471 then fingerprint='catalog:'..t.catalogRetry471..':'..fingerprint end
 local owner=s.fingerprints[fingerprint]
 local scope=t.label
 -- A subdivided leaf legitimately contains lots already seen in its parent.
 if (owner and owner~=t.parent and owner~=t.root44) or (#rows==0 and not t.name) then
  s.lastProbe='повтор страницы или выдача другого товара'
  return
 end
 -- A short, final page can still be filling in. Require a second matching read.
 if (n<9 or owner) and s.candidate~=fingerprint then s.candidate=fingerprint;return end
 if s.retry then s.recovered=(s.recovered or 0)+1 end
 s.delay=math.max(1500,(s.delay or 1500)-250);s.attempts=0
 if s.probe then s.probe.pages=s.probe.pages+1 end
 t.empty50471=nil
 for _,v in ipairs(rows) do
  if t.catalogRetry471 and not s.lots471[v.articleId] then
   local retry=s.catalogRetries471[t.catalogRetry471]
   if v.category44==retry.category and (not retry.grade or v.grade==retry.grade) then retry.added=retry.added+1 end
  end
  AE_Report.observe471(s,v)
  s.observed[v.articleId]=v
 end
 if not s.focus then rememberBids(rows) end
 s.fingerprints[fingerprint]=scope;s.pages=s.pages+1;s.retry=false
 for _,r in ipairs(rows) do
  if s.probe and eligible(r) and not s.probe.seen[r.articleId] then
   s.probeRows[#s.probeRows+1]=r
   s.probe.clock=s.clock;AE_Market.observe(s.probe,r);s.probe.pricedIds[r.itemType]=true
  end
  if not eligible(r) then s.rejected=(s.rejected or 0)+1
  elseif not s.probe and not s.seen[r.articleId] then
   t.added=(t.added or 0)+1
   AE_Market.observe(s,r)
   if not s.pricedIds[r.itemType] then s.pricedIds[r.itemType]=true;s.types=(s.types or 0)+1 end
   s.records[#s.records+1]=r
  end
 end
 if t.priority45 then
  t.hits45=(t.hits45 or 0)+#rows
  for _,r in ipairs(rows) do t.qty45=(t.qty45 or 0)+(r.stackCount or 0) end
 end
 if n<9 then nextRange(s)
 elseif page>=50 and t.category and not t.grade and (t.hi or 125)<=1 then
  -- 4.6: levels 0-1 cannot be split by level. Split by item grade (2..13) instead.
  table.remove(s.ranges)
  s.splits44=(s.splits44 or 0)+1
  for g=13,2,-1 do
   table.insert(s.ranges,{category=t.category,parent=t.label,root44=t.root44 or t.label,depth=(t.depth or 0)+1,
    lo=t.lo or 0,hi=t.hi or 1,grade=g,label=t.label..' / кач. '..g})
  end
  s.totalRanges=s.totalRanges+11;s.page=1;s.age=0;s.phase='send'
 elseif page>=50 and t.category and (not t.parent or ((t.hi-t.lo)>0 and t.hi>1 and (t.depth or 0)<2 and (t.added or 0)>0)) then
  table.remove(s.ranges)
  s.splits44=(s.splits44 or 0)+1
  local limitsList
  if not t.parent then limitsList={{56,125},{2,55},{0,1}}
  else
   local mid=math.floor((t.lo+t.hi)/2)
   limitsList={{mid+1,t.hi},{t.lo,mid}}
  end
  for _,limits in ipairs(limitsList) do
   table.insert(s.ranges,{category=t.category,parent=t.label,root44=t.root44 or t.label,depth=(t.depth or 0)+1,lo=limits[1],hi=limits[2],
    label=AE_Categories[t.category]..' / ур. '..limits[1]..'–'..limits[2]})
  end
  s.totalRanges=s.totalRanges+#limitsList-1;s.page=1;s.age=0;s.phase='send'
 elseif page>=50 then nextRange(s,'достигнут предел 50 полных страниц')
 else s.page=page+1;s.age=0;s.phase='send' end
 local status=coverage(s)
 if s.focus then return end
 local current=getDB().wideReport
 current.time=time;current.lines[1]=status
 if s.pages%5==0 or s.pages==1 then log(status) end
end
local function batchTick(self,dt)
 if batch and batch.wide then local ok,e=pcall(wideStep,batch,dt);if not ok then stopBatch("частичный результат: "..tostring(e)) end;return end
end
local function inventory(source,auto)
 local aid=source=='bag' and 5 or 47
 local ok,err=pcall(function() ADDON:ImportAPI(aid) end)
 if not ok then diag('Импорт API не удался: '..tostring(err)); return end
 local api; if source=='bag' then api=X2Bag else api=X2Bank end
 if not api then diag('API инвентаря не импортирован.'); return end
 local cap=num(api:Capacity()); if not cap or cap<1 or cap>500 then diag('Нет достоверной вместимости '..source); return end
 if auto and source=='bank' and (num(api:CountItems()) or 0)==0 then return end
 local function attempt(mode)
 local rows,errors,unknown= {},0,0
 for i=1,cap do
 local yes,a=pcall(function() if mode==2 then return api:GetBagItemInfo(1,i) else return api:GetBagItemInfo(i) end end)
 if not yes then errors=errors+1 elseif type(a)=='table' and a.name and num(a.itemType) and tonumber(a.itemType)>0 then
 local qok,q=pcall(function() return api:ItemStack(i) end); q=(qok and num(q)) or num(a.stackCount) or num(a.stack)
 if not q or q==0 then q=num(a.stackCount) or num(a.stack) end
 if q and q>0 then
  local canAuction,auctionSource=AE_Report.auctionable(api,i,a)
  rows[#rows+1]={slot=i,id=a.itemType,grade=num(a.itemGrade) or -1,name=clean(a.name),q=q,bound=clean(a.soul_bound),sell= a.sellable==true and 'true' or (a.sellable==false and 'false' or 'unknown'),canAuction461=canAuction,auctionSource461=auctionSource}
 else unknown=unknown+1 end
 end end
 return {rows=rows,errors=errors,unknown=unknown,mode=mode}
 end
 local a=attempt(source=='bag' and 2 or 1)
 local b=source=='bag' and (#a.rows==0 or a.errors>0 or a.unknown>0) and attempt(1) or nil
 if b then diag('bag сигнатуры: (1,slot)='..#a.rows..' ошибок '..a.errors..'; (slot)='..#b.rows..' ошибок '..b.errors)
 if (b.errors+b.unknown<a.errors+a.unknown) or (b.errors+b.unknown==a.errors+a.unknown and #b.rows>#a.rows) then a=b end end
 local cok,c=pcall(function() return api:CountItems() end); c=cok and num(c) or nil
 if a.errors>0 or a.unknown>0 or (#a.rows==0 and c~=0) or (c and #a.rows~=c) then diag(source..': '..#a.rows..' слотов, ошибок '..a.errors..', без количества '..a.unknown..'. Старый снимок не заменен.'); return end
 if auto and source=='bank' and (not c or c==0 or #a.rows~=c) then return end
 getDB().inventory[source]={time=stamp(),capacity=cap,rows=a.rows,count=c,mode=a.mode}; diag(source..': '..#a.rows..'/'..cap..' слотов.')
 if not auto then save() end
 return true
end
local function walletValue(v)
 return v and string.format('%.0f',v) or 'manual_required'
end
local function diffSignature(v,keys)
 if type(v)~='table' then return '' end
 local out={}
 for _,k in ipairs(keys) do out[#out+1]=tostring(v[k] or '') end
 return table.concat(out,'|')
end
local function diffMap(previous,current,keys)
 local added,removed,changed=0,0,0
 if type(previous)~='table' then return added,removed,changed end
 for id,value in pairs(current or {}) do
  if previous[id]==nil then added=added+1
  elseif diffSignature(previous[id],keys)~=diffSignature(value,keys) then changed=changed+1 end
 end
 for id in pairs(previous) do if (current or {})[id]==nil then removed=removed+1 end end
 return added,removed,changed
end
local function delta(previous,current,key)
 local a=previous and previous.wallet and num(previous.wallet[key]) or nil
 local b=current and current.wallet and num(current.wallet[key]) or nil
 return a and b and string.format('%.0f',b-a) or 'unavailable'
end
local function diff471(previous,current)
 if type(previous)~='table' then
  return 'DIFF471 baseline=none ownLotsAdded=0 ownLotsRemoved=0 ownLotsChanged=0 bidsAdded=0 bidsRemoved=0 bidsChanged=0 goldCopperDelta=unavailable laborDelta=unavailable maxLaborDelta=unavailable'
 end
 local la,lr,lc=diffMap(previous.lots,current.lots,{'buy','qty','unit'})
 local ba,br,bc=diffMap(previous.bids,current.bids,{'state','bidState','myBid','bidPrice','manualMine'})
 return 'DIFF471 baseline=previousAt:'..(previous.time or 'unavailable')..' ownLotsAdded='..la..' ownLotsRemoved='..lr..' ownLotsChanged='..lc..
  ' bidsAdded='..ba..' bidsRemoved='..br..' bidsChanged='..bc..' goldCopperDelta='..delta(previous,current,'goldCopper')..
  ' laborDelta='..delta(previous,current,'labor')..' maxLaborDelta='..delta(previous,current,'maxLabor')
end
local pendingExportSnapshot=nil
local function allLines(compact)
 local lines={join({'AED',stamp(),'AE110 MARKET SNAPSHOT','END'},';')}; local d=getDB(); local rejected=0

 local p=d.packScan
 local function put(t,s) lines[#lines+1]=join({'AED',t,clean(s),'END'},';') end
 local now=stamp()
 local money,lp,maxLP,walletDiag,walletSource=AE_Report.walletInfo(d.wallet471)
 put(now,'ECONOMIST version='..VERSION..' auctionFee='..string.format('%.6g',fee))
 put(now,'DIAG_WALLET '..(walletDiag or 'недоступно'))
 put(now,'WALLET goldCopper='..walletValue(money)..' labor='..walletValue(lp)..' maxLabor='..walletValue(maxLP)..' source='..(walletSource or 'manual'))
 if visibleRequest then put(stamp(),'VISIBLE_PAGES_START_430') end
 if inventoryNote then put(stamp(),inventoryNote) end
 local keys={}
 for k,v in pairs(fieldsSeen) do keys[#keys+1]=k..'='..v end
 table.sort(keys)
 if #keys>0 then put(stamp(),'AUCTION_FIELDS '..table.concat(keys,',')) end
 for src,a in pairs(d.inventory) do if type(a)=='table' and type(a.rows)=='table' and num(a.capacity) and savedTime(a)~='' then put(a.time,'INVENTORY '..src..' slots='..#a.rows..'/'..a.capacity) end end
 if compact then put(now,'ECONOMIST exportMode=compact')
 elseif p then
  put(p.time,'PACK_SCAN '..p.status..' routes='..p.done..'/'..p.total..' skipped='..p.skipped..' invalid='..p.invalid..' empty='..p.empty)
  if p.shape then put(p.time,'PACK_FIELDS '..p.shape) end
  for _,q in ipairs(p.rows) do
   put(q.time,'PACK '..q.a..' '..q.src..' -> '..q.b..' '..q.dst..' item='..q.id..' '..q.name..' ratio='..q.ratio..'%')
  end
 else put(stamp(),'PACK_SCAN none') end
 if d.wideReport then for _,l in ipairs(d.wideReport.lines) do if d.wideReport.collector or l:find('Пройдено',1,true) then put(d.wideReport.time,l) end end end
 if d.scanDiff471 and d.lastScan471 then put(d.lastScan471.time,d.scanDiff471) end
 local catalog,catalogAvailable=AE_Report.loadCatalog()
 AE_Report.seedCatalog471(catalog,d.lastScan471,d.wideLots,bidBook)
 put(now,AE_Report.catalog471(catalog,d.lastScan471,catalogAvailable))
 if d.timing471 then for _,line in ipairs(d.timing471.lines) do put(d.timing471.time,line) end end
 if d.focus42 then put(d.focus42.time,'FOCUS exact='..d.focus42.query..' lots='..d.focus42.count) end
 local ownSnapshot=AE_Own.report(d,put,stamp,serverEndHHMM,gold,compact)
 local exportSnapshot={time=now,wallet={goldCopper=money,labor=lp,maxLabor=maxLP,source=walletSource},
  bids=(ownSnapshot and ownSnapshot.bids) or {},lots=(ownSnapshot and ownSnapshot.lots) or {}}
 put(now,diff471(d.lastExport471,exportSnapshot))
 local bidIds={}
 for id in pairs(bidBook) do bidIds[#bidIds+1]=id end
 table.sort(bidIds)
 local candidates=0
 for _,id in ipairs(bidIds) do
  local r=bidBook[id]
  local candidate=AE_Report.minBid(r)
  if candidate then candidates=candidates+1 end
  local left=num(r.left44)
  if not compact then
   lines[#lines+1]=join({'AEB',r.time,r.itemType,r.grade,clean(r.name),id,r.stackCount,r.bidPriceStr,num(r.directPriceStr) or 0,left and string.format('%.0f',left) or '?',candidate and 1 or 0,'END'},';')
  elseif candidate then
   put(r.time,'MIN_BID461 minBidFlag=1 articleId='..id..' item='..r.itemType..' grade='..r.grade..
    ' stack='..r.stackCount..' bidCopper='..r.bidPriceStr..' buyoutCopper='..(num(r.directPriceStr) or '?')..
    ' leftSeconds='..(left or '?')..' name='..r.name)
  end
 end
 put(now,'MIN_BID461 count='..candidates..' maxBuyoutRatio=0.5 includesNoBuyout=1')
 local lowest={}
 for _,r in ipairs(d.wideLots or {}) do
  local price,quantity=eligible(r)
  if price then
   local k=key(r)
   local unit=price/quantity
   if not lowest[k] or unit<lowest[k] then lowest[k]=unit end
  end
  if not compact then
   lines[#lines+1]=join({'AEL',r.time,r.itemType,r.grade,clean(r.name),r.articleId,r.stackCount,r.directPriceStr,r.auctionOnly,r.page,'END'},';')
  end
 end
 local function addGroup(fn)
  local group={}; local ok,err=pcall(fn,group)
  if ok then for _,line in ipairs(group) do lines[#lines+1]=line end else rejected=rejected+1; log('Пропущена неполная старая запись: '..clean(err)) end
 end
 local compared,closer1,closer14,tied=0,0,0,0
 for _,a in pairs(d.asr) do if validHistory(a) then
  local current=lowest[tostring(a.id)..':'..a.grade]
  local closest=AE_Report.historyCheck(a.rows,current)
  if closest~='unavailable' then
   compared=compared+1
   if closest=='1' then closer1=closer1+1 elseif closest=='14' then closer14=closer14+1 else tied=tied+1 end
  end
  if not compact and current then
   put(now,'HISTCHECK471 item='..a.id..' grade='..a.grade..' currentUnitCopper='..string.format('%.4f',current)..
    ' row1MinCopper='..a.rows[1].min..' row1Volume='..a.rows[1].volume..
    ' row14MinCopper='..a.rows[14].min..' row14Volume='..a.rows[14].volume..
    ' closestRow='..closest..' historyAt='..a.time..' name='..a.name)
  end
  if not compact then
   local dates={}
   for _,r in ipairs(a.rows) do
    lines[#lines+1]=join({'AEH',a.time,a.id,a.grade,clean(a.name),r.i,r.week,r.day,r.min,r.max,r.volume,'END'},';')
    dates[#dates+1]=r.date461 or 'unknown'
   end
   local newest,window,n,median,avg,ratio=AE_Report.historyStats(a.rows)
   local floor,floorReason=AE_Report.floor7(a.rows)
   put(a.time,'HISTORY461 item='..a.id..' grade='..a.grade..' newestRow=14 newestDate='..newest..
    ' dates1to14='..table.concat(dates,',')..' window='..window..' saleDays='..n..
    ' median7Copper='..(median and string.format('%.1f',median) or 'unknown')..
    ' mean7Copper='..(avg and string.format('%.1f',avg) or 'unknown')..
    ' maxMin7='..(ratio and string.format('%.3f',ratio) or 'unknown')..' distorted='..(ratio and (ratio>=10 and 'true' or 'false') or 'unknown')..
    ' floor7='..(floor and string.format('%.1f',floor) or ('none floor7Reason='..floorReason)))
  end
 else rejected=rejected+1 end end
 put(now,'HISTCHECK471 compared='..compared..' closer1='..closer1..' closer14='..closer14..' ties='..tied..
  ' share14='..(compared>0 and string.format('%.4f',closer14/compared) or 'unknown')..' scope=observed_only')
 if not compact then for src,a in pairs(d.inventory) do addGroup(function(g)
  assert((src=='bag' or src=='bank') and savedTime(a)~='' and num(a.capacity) and type(a.rows)=='table','inventory snapshot')
  g[#g+1]=join({'AEM',a.time,src,a.capacity,#a.rows,'END'},';');local seen={}
  for _,r in ipairs(a.rows) do assert(num(r.slot) and r.slot>=1 and r.slot<=a.capacity and not seen[r.slot] and num(r.id) and (num(r.grade) or r.grade==-1) and num(r.q) and r.q>0 and type(r.name)=='string','inventory row');seen[r.slot]=true;g[#g+1]=join({'AEI',a.time,src,r.slot,r.id,r.grade,clean(r.name),r.q,clean(r.bound),clean(r.sell),'END'},';') end
  for _,r in ipairs(a.rows) do
   local auctionable,source=AE_Report.auctionableSnapshot(r)
   g[#g+1]=join({'AED',a.time,'AUCTIONABLE461 src='..src..' slot='..r.slot..' item='..r.id..
    ' canAuction='..auctionable..' source='..source..' name='..clean(r.name),'END'},';')
  end
 end) end end
 for _,a in ipairs(d.diagnostics) do if savedTime(a)~='' and type(a.msg)=='string' then lines[#lines+1]=join({'AED',a.time,clean(a.msg),'END'},';') else rejected=rejected+1 end end
 if rejected>0 then lines[#lines+1]=join({'AED',stamp(),'Incomplete legacy groups excluded: '..rejected,'END'},';') end
 pendingExportSnapshot=exportSnapshot
 return lines
end
local exportPages,exportPage,exportId={},1,''
local exportSerial=0
local function packBytes(s)
 local dict,out={},{}; local i,n=1,#s
 local function remember(j)
  if j+2>n then return end
  local k=s:sub(j,j+2); local h=dict[k]
  if not h then h={};dict[k]=h end
  h[#h+1]=j; if #h>32 then table.remove(h,1) end
 end
 while i<=n do
  local flags,body=0,{}
  for bit=0,7 do
   if i>n then break end
   local best,dist=0,0; local h=dict[s:sub(i,i+2)]
   if h then for p=#h,1,-1 do
    local j=h[p]; if i-j>2048 then break end
    local l=0; while l<34 and i+l<=n and s:byte(j+l)==s:byte(i+l) do l=l+1 end
    if l>best then best=l;dist=i-j end; if l==34 then break end
   end end
   local count=1
   if best>=3 then
    flags=flags+2^bit; local v=(dist-1)*32+(best-3)
    body[#body+1]=string.char(math.floor(v/256),v%256); count=best
   else body[#body+1]=s:sub(i,i) end
   for j=i,i+count-1 do remember(j) end; i=i+count
  end
  out[#out+1]=string.char(flags)..table.concat(body)
 end
 return table.concat(out)
end
local b64='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local function base64(s)
 local out={}; local n=#s
 for i=1,n,3 do
  local a,b,c=s:byte(i,i+2); local v=a*65536+(b or 0)*256+(c or 0)
  local function at(k) return b64:sub(k+1,k+1) end
  out[#out+1]=at(math.floor(v/262144))..at(math.floor(v/4096)%64)..(b and at(math.floor(v/64)%64) or '=')..(c and at(v%64) or '=')
 end
 return table.concat(out)
end
local function checksum(s)
 local a,b=1,0; for i=1,#s do a=(a+s:byte(i))%65521; b=(b+a)%65521 end
 return string.format('%.0f',b*65536+a)
end
local fullWindow,fullBox,fullPrev,fullNext,fullTitle
local fullFrames,fullAt,fullLock={},1,0
local function showFullPage()
 if #fullFrames==0 then return end
 fullBox:SetText(fullFrames[fullAt]); fullTitle:SetText('Отчёт '..fullAt..'/'..#fullFrames..' — Ctrl+A, Ctrl+C')
 fullPrev:Show(fullAt>1); fullNext:Show(fullAt<#fullFrames); fullWindow:Show(true)
end
-- Keep individual packets compatible with disk recovery. Combine them only for display.
local function clipboardPages(box,packets)
 local groupSize=#packets
 while groupSize>1 do
  local pages={}
  local valid=true
  for first=1,#packets,groupSize do
   local page='AEB1|'..table.concat(packets,'|',first,math.min(first+groupSize-1,#packets))..'|END_BUNDLE'
   local ok,readback=pcall(function()
    box:SetMaxTextLength(#page+1);box:SetText(page);return box:GetText()
   end)
   if not ok or readback~=page then valid=false;break end
   pages[#pages+1]=page
  end
  if valid then
   local longest=0;for _,page in ipairs(pages) do longest=math.max(longest,#page) end
   box:SetMaxTextLength(longest+1);return pages
  end
  groupSize=math.ceil(groupSize/2)
 end
 pcall(function() box:SetMaxTextLength(9215) end)
 return packets
end
fullReport=function(inventoryOnly,diskOnly,compact)
 if batch and batch.wide then batch.skipExport=true;stopBatch('остановлен для полного отчёта') end
 if batch or pendingSearch or pendingHistory then log('Заверши или сбрось текущий запрос перед экспортом.');return end
 local d=getDB()
 local function read(src)
  local ok,good=pcall(inventory,src,true)
  if ok and good then return 'read' end
  return d.inventory[src] and 'previous' or 'unavailable'
 end
 inventoryNote=not compact and ('AUTO_INVENTORY bag='..read('bag')..' bank='..read('bank')) or nil
 local lines=allLines(compact); local exportSnapshot=pendingExportSnapshot
 if #lines==0 then log('Нет данных для полного отчёта.');return end
 local raw=table.concat(lines,'\n'); if #raw>4000000 then log('Отчёт превышает предел 4 МБ. Отправь предыдущий файл и сообщи размер.');return end
 -- DIFF471 compares with the saved prior export, then this assembled export becomes the next baseline.
 if exportSnapshot then d.lastExport471=exportSnapshot end
 save()
 local payload=base64(packBytes(raw)); local sum=checksum(raw)
 exportSerial=exportSerial+1; local id=stamp():gsub('[^%d]','')..'-'..#lines..'-'..exportSerial..'-'..sum
 local function frames(size)
  local out={};local total=math.ceil(#payload/size)
  for p=1,total do out[p]=join({'AEX1',id,p,total,#raw,sum,#lines,payload:sub((p-1)*size+1,p*size),'END'},';') end
  return out
 end
 -- Separate key: existing market database is not replaced. Small ASCII strings facilitate passive discovery.
 local diskFrames=frames(1200)
 -- Same report ID must not mix two different packet layouts. Disk packets have their own ID.
 for i,v in ipairs(diskFrames) do diskFrames[i]=v:gsub('^AEX1;([^;]+);','AEX1;%1-1;',1) end
 local saved=true
 for first=1,#diskFrames,8 do
  local packets={}
  for i=first,math.min(first+7,#diskFrames) do packets[#packets+1]=diskFrames[i] end
  local key='AE_report_chunk_'..math.ceil(first/8)
  local ok,result=pcall(function() return ADDON:SaveData(key,{packets=packets}) end)
  if not ok or result==false then
   log('Ошибка записи части отчёта '..key..'. Доступно резервное копирование.')
   saved=false
   break
  end
 end
 if diskOnly and saved then
   log('Отчёт передан в Report Bridge · строк '..#lines)
  return
 end
 if not fullWindow then
  ADDON:ImportObject(4);ADDON:ImportObject(13);ADDON:ImportObject(8)
  local w=UIParent:CreateWidget('window','ae052Full','UIParent'); w:SetExtent(710,450);w:AddAnchor('CENTER','UIParent',0,0);w:SetUILayer('system')
  local e=w:CreateChildWidget('editboxmultiline','ae052FullText',0,true);e:SetExtent(660,310);e:AddAnchor('TOPLEFT',w,25,55)
  pcall(function() e.style:SetAlign(ALIGN_TOP_LEFT);e.style:SetColorByKey('default');e:SetCursorColorByColorKey('editbox_cursor_default');local bg=e:CreateDrawable('ui/common/default.dds','editbox_df','background');bg:AddAnchor('TOPLEFT',e,-10,-10);bg:AddAnchor('BOTTOMRIGHT',e,10,10) end)
  local function button(name,text,x,y,width,fn)
   local b=w:CreateChildWidget('button',name,0,true);b:SetStyle('text_default');b:SetText(text);b:SetExtent(width,29);b:AddAnchor('TOPLEFT',w,x,y);b:SetHandler('OnClick',safe(fn));b:Show(true);return b
  end
  fullTitle=button('ae052Title','Полный отчёт',25,12,660,function() end)
  fullPrev=button('ae052Prev','Назад',25,395,180,function() if fullLock<=0 and fullAt>1 then fullLock=600;fullAt=fullAt-1;showFullPage() end end)
  fullNext=button('ae052Next','След. часть',220,395,220,function() if fullLock<=0 and fullAt<#fullFrames then fullLock=600;fullAt=fullAt+1;showFullPage() end end)
  button('ae052Close','Закрыть',455,395,230,function() w:Show(false) end)
  w:SetHandler('OnUpdate',safe(function(self,dt) if type(dt)=='number' and dt>0 then fullLock=math.max(0,fullLock-dt) end end))
  e:Show(true);fullWindow=w;fullBox=e
 end
 local expanded=pcall(function() fullBox:SetMaxTextLength(9215) end)
 local chunk=expanded and 8800 or 1200
 fullFrames=frames(chunk);fullAt=1;fullLock=0
 -- If GetText is exposed, verify the actual contents, not just SetText's return.
 local ok,readback=pcall(function() fullBox:SetText(fullFrames[1]);return fullBox:GetText() end)
 if ok and type(readback)=='string' and readback~=fullFrames[1] then
  chunk=1200;fullFrames=frames(chunk);local yes,t=pcall(function() fullBox:SetText(fullFrames[1]);return fullBox:GetText() end)
  if yes and type(t)=='string' and t~=fullFrames[1] then log('Поле обрезает даже малую часть. Используй экспорт по частям.');return end
 end
 fullFrames=clipboardPages(fullBox,fullFrames)
 showFullPage();log('Отчёт: '..#lines..' строк, '..#raw..' байт, '..#fullFrames..' частей. Если Bridge уже сохранил файл, копировать не нужно. Иначе Ctrl+A, Ctrl+C; дождись звука.')
end
local function createUI()
 AE_TradeUI.lastNotice=nil

 for _,id in ipairs({5,9,32,37,39,43,47,51}) do pcall(function() ADDON:ImportAPI(id) end) end
 ADDON:ImportObject(4);ADDON:ImportObject(13);ADDON:ImportObject(8)
 local d=getDB()
 bidBook=d.scanBids or {};d.scanBids=bidBook
 local R=AE_Routes
 local w=UIParent:CreateWidget('window','aeEconomistV02','UIParent')
 w:AddAnchor('TOPLEFT','UIParent',14,128);AE_TradeUI.skin(w);w:SetUILayer('system')
 local tab,mini,controls=1,false,{}
 local draw,layout
 local confirm,preview,index,selected=nil,nil,1,nil
 local function clip(t,n)
  local i=0
  for pos in tostring(t):gmatch('()[%z\1-\127\194-\244][\128-\191]*') do
   i=i+1;if i>n then return t:sub(1,pos-1)..'…' end
  end
  return t
 end
 local function track(b,page,width,height)
  controls[#controls+1]={b=b,page=page}
  local last
  return function(text)
   if last==text then return end
   b:SetText(text);b:SetExtent(width,height);last=text
  end
 end
 local function note(page,id,y,text)
  local b=AE_TradeUI.caption(w,'ae32'..id,'',14,y,364)
  pcall(function() b:EnablePick(false) end)
  local update=track(b,page,364,26);update(text or '');return update
 end
 local function btn(page,id,x,y,width,text,action)
  local b=w:CreateChildWidget('button',id,0,true)
  b:SetStyle('text_default');b:AddAnchor('TOPLEFT',w,x,y)
  b:SetHandler('OnClick',safe(function()
   action();draw()
  end))
  local update=track(b,page,width,28);update(text);return update
 end
 local function field(page,id,x,y,width,text)
  local e=w:CreateChildWidget('editboxmultiline',id,0,true)
  e:SetExtent(width,24);e:AddAnchor('TOPLEFT',w,x,y)
  AE_TradeUI.skin(e);pcall(function() e.style:SetColorByKey('default') end)
  e:SetText(text);track(e,page,width,24);return e
 end
 local function reset() confirm=nil;preview=nil end
 local function idle(f)
  return function()
   if batch or R.busy then log('Идёт сканирование. Дождись конца.');return end
   f()
  end
 end
 local header=AE_TradeUI.caption(w,'ae32Title','',12,9,175)
 local setTitle=track(header,-1,175,26)
 local foldButton=btn(-1,'ae421Mini',195,7,103,'Свернуть',function() mini=not mini;reset();layout() end)
 btn(-1,'ae41Hide',304,7,76,'Скрыть',function() reset();w:Show(false) end)
 local tabs={}
 local names={'Сбор','Поиск','Мои торги','Настройки'}
 local function switch(i)
  reset();tab=i;layout()
 end
 for i,id in ipairs({'ae421Home','ae421Search','ae41Watch','ae461Settings'}) do
  local k=i
  tabs[i]=btn(0,id,12+(i-1)*93,44,89,names[i],function() switch(k) end)
 end
 collectNext=function()
  if not R.ready or R.blocked then
   diag('Автосбор: пакеты цен недоступны, проверь дату PACK_SCAN')
   fullReport(false,true);return
  end
   local ok,err=pcall(R.start,d,stamp,function() fullReport(false,true);log(R.status) end)
  if not ok then R.busy=false;diag('Паки: '..tostring(err));fullReport(false,true) end
 end
 btn(1,'ae43Auto',12,88,368,'Собрать всё',idle(function()
  startWide()
  if batch then batch.auto=true end
 end))
 local market=btn(1,'ae41Market',12,125,179,'Весь аукцион',idle(function() startWide() end))
 btn(1,'ae41Packs',201,125,179,'Паки · проценты',idle(function()
  if not R.ready then log('Нет события ответа фактории');return end
   R.start(d,stamp,function() fullReport(false,true);log(R.status) end)
 end))
 btn(1,'ae41Bag',12,162,179,'Рюкзак',idle(function() inventory('bag') end))
 btn(1,'ae41Bank',201,162,179,'Склад',idle(function() inventory('bank') end))
 local bag=note(1,'Inventory',203)
 local routes=note(1,'Routes',233)
 note(1,'Help',263,'Для автосбора открой аукцион.')
 note(2,'Query',87,'Открой аукцион и введи полное название')
 local query=field(2,'ae42Name',18,126,356,'')
 btn(2,'ae41Exact',12,166,232,'Найти товар',idle(function()
  local name=clean(query:GetText()):match('^%s*(.-)%s*$')
  if name=='' then log('Сначала введи название товара');return end
  startWide({name})
 end))
 btn(2,'ae421Clear',252,166,128,'Очистить',function() query:SetText('') end)
 note(2,'Keep',210,'Остальные товары останутся в отчёте.')
 local summary=note(3,'Summary',82)
 local title=note(3,'Lot',112)
 local prices=note(3,'Prices',142)
 local detail=note(3,'Time',172)
 local function navigate(i) reset();index=index+i end
 btn(3,'ae42Prev',12,206,93,'Назад',function() navigate(-1) end)
 btn(3,'ae42Next',112,206,93,'Далее',function() navigate(1) end)
 local remove=btn(3,'ae42Remove',212,206,168,'Снять метку',idle(function()
  if preview then reset();return end
  if not selected then log('Нет выбранной ставки');return end
  if confirm~='del'..selected then confirm='del'..selected;return end
  local marked=d.watch42[selected]
  if marked and num(marked.manualMine471) then
   marked.manualMine471=nil;marked.manualTime471=nil
   if marked.source=='manual471' then
    if marked.bidStateNonZero471 then marked.source='bidState';marked.mine=nil;marked.state='raw'
    else d.watch42[selected]=nil end
   end
  else d.watch42[selected]=nil end
  reset();save();log('Метка удалена')
 end))
 note(3,'ManualBidHint',242,'Ручная отметка: ID лота и сумма в меди; ставку не отправляет.')
 local manualBidId=field(3,'ae471BidId',18,268,170,'')
 local manualBidMoney=field(3,'ae471BidMoney',202,268,172,'')
 local function knownLot(id)
  local b=d.watch42[id]
  if b and b.item and b.name and b.grade then return {itemType=b.item,name=b.name,grade=b.grade,stackCount=b.qty,directPriceStr=b.buy,
   bidPriceStr=b.current,bidStateRaw471=b.bidStateRaw471,myBidMoneyRaw471=b.myBidMoneyRaw471,leftTimeRaw471=b.leftTimeRaw471,
   state44=b.code,left44=b.left} end
  if bidBook[id] then return bidBook[id] end
  for _,r in ipairs(d.wideLots or {}) do if r.articleId==id then return r end end
 end
 btn(3,'ae471ManualBid',12,300,368,'Моя ставка',idle(function()
  local id=clean(manualBidId:GetText()):match('^%s*(.-)%s*$'):lower()
  local amount=num(clean(manualBidMoney:GetText()):match('^%s*(.-)%s*$'))
  if id=='' or not amount or amount<=0 then log('Для ручной ставки введи ID лота и целую сумму в меди.');return end
  local r=knownLot(id)
  if not r or not num(r.itemType or r.item) or not r.name or num(r.grade)==nil then
   log('ID не найден среди сохранённых результатов; сначала найди этот лот.');return
  end
  local prior=d.watch42[id]
  local now=stamp()
  if prior then
   prior.manualMine471=amount;prior.manualTime471=now
   if not num(prior.mine) or num(prior.mine)==0 or prior.source=='manual471' then prior.mine=amount end
   if prior.source=='manual471' then prior.state=prior.bidStateNonZero471 and 'raw' or 'manual' end
  else
   local rawBid=(num(r.bidStateRaw471) or num(r.state44) or 0)~=0
   d.watch42[id]={source='manual471',sale=false,item=r.itemType or r.item,name=r.name,grade=num(r.grade),current=num(r.bidPriceStr),mine=amount,
    qty=num(r.stackCount),buy=num(r.directPriceStr),time=now,left=num(r.leftTimeRaw471) or num(r.left44),code=num(r.state44),
    state=rawBid and 'raw' or 'manual',bidStateRaw471=tostring(r.bidStateRaw471 or r.state44 or ''),
    myBidMoneyRaw471=tostring(r.myBidMoneyRaw471 or ''),bidPriceRaw471=tostring(r.bidPriceRaw471 or r.bidPriceStr or ''),
    leftTimeRaw471=tostring(r.leftTimeRaw471 or r.left44 or ''),bidStateNonZero471=rawBid,manualMine471=amount,manualTime471=now}
  end
  manualBidId:SetText('');manualBidMoney:SetText('');save();log('Ручная метка ставки сохранена; действий в аукционе не было.')
 end))
 btn(3,'ae43Pages',12,334,368,'Снимки страниц · 8 мин',idle(function()
  visibleRequest=true
  local ok,err=pcall(fullReport,false,true)
  visibleRequest=nil
  if not ok then error(err) end
 end))
 note(3,'HelpAuto',366,'Резервный сбор по экрану · Enter → ZIP')
 btn(3,'ae41Check',12,398,368,'Обновить мои торги',idle(function()
  reset()
  local list,seen={},{}
  for _,b in pairs(d.watch42) do if not seen[b.name] then list[#list+1]=b.name;seen[b.name]=true end end
  if #list==0 then log('Сначала запусти «Собрать всё»');return end
  table.sort(list);startWide(list,true)
 end))
 local function refreshWatch()
  if tab~=3 or mini then return end
  local keys,higher,sales,bids={},0,0,0
  for k,b in pairs(d.watch42) do
   keys[#keys+1]=k
   if b.state=='higher' then higher=higher+1 end
   local rawBid=b.bidStateNonZero471==true or (num(b.bidStateRaw471) or 0)~=0
   if b.state=='sale' then sales=sales+1 elseif rawBid or (num(b.manualMine471) or 0)>0 then bids=bids+1 end
  end
  table.sort(keys,function(a,b)
   local x,y=d.watch42[a].state=='higher',d.watch42[b].state=='higher'
   if x~=y then return x end
   return a<b
  end)
  if selected and confirm then for i,k in ipairs(keys) do if k==selected then index=i end end end
  if index>#keys then index=1 elseif index<1 then index=math.max(1,#keys) end
  selected=keys[index]
  local b=d.watch42[selected]
  summary('Ставки '..bids..' · выше '..higher..' · продажи '..sales)
  remove(confirm and 'Подтвердить' or 'Снять метку')
  title(b and clip(index..'/'..#keys..' · '..b.name,40) or 'Личные лоты пока не найдены')
  prices(b and b.sale and ('×'..(b.qty or '?')..' · выкуп за лот '..gold(b.buy)..' з.') or b and ('Моя '..gold(b.mine)..' з.   Сейчас '..gold(b.current)..' з.') or '')
  detail(b and ((states[b.state] or 'Статус не определён')..' · #'..selected..' · '..tostring(b.time or ''):sub(12,16)) or '')
 end
 note(4,'FeeLabel',87,'Комиссия аукциона, % (например: 5)')
 local feeField=field(4,'ae461Fee',18,126,170,string.format('%.6g',fee*100))
 btn(4,'ae461SaveFee',200,124,180,'Сохранить',idle(function()
  local value=tonumber((feeField:GetText():gsub(',','.')))
  if not value or value~=value or value<0 or value>=100 then log('Комиссия: введи число от 0 до 100 (не включая 100).');return end
  fee=value/100;d.planFee=fee;save();log('Комиссия: '..string.format('%.6g',value)..'%')
 end))
 note(4,'WalletLabel',164,'Золото в меди                    ОР (текущие/макс.)')
 local savedWallet=d.wallet471 or {}
 local manualGold=field(4,'ae471Gold',18,198,170,savedWallet.goldCopper and string.format('%.0f',savedWallet.goldCopper) or '')
 local manualLabor=field(4,'ae471Labor',202,198,172,savedWallet.labor and savedWallet.maxLabor and (string.format('%.0f',savedWallet.labor)..'/'..string.format('%.0f',savedWallet.maxLabor)) or '')
 btn(4,'ae471SaveWallet',12,232,368,'Сохранить баланс вручную',idle(function()
  local goldCopper=num(clean(manualGold:GetText()):match('^%s*(.-)%s*$'))
  local pair=clean(manualLabor:GetText()):match('^%s*(.-)%s*$')
  local current,max=pair:match('^(%d+)%s*/%s*(%d+)$')
  local labor,maxLabor=num(current),num(max)
  if not goldCopper or not labor or not maxLabor or maxLabor<labor then
   log('Баланс: введи золото целым числом в меди и ОР в форме текущее/макс.');return
  end
  d.wallet471={goldCopper=goldCopper,labor=labor,maxLabor=maxLabor,time=stamp()}
  save();log('Ручной баланс сохранён; WALLET будет source=manual.')
 end))
 note(4,'WalletHelp',266,'Пример: 123456 меди и 2500/5000 ОР.')
 local floors={305,252,438,304}
 btn(1,'ae471CheckList',12,floors[1],368,'Проверить список',idle(function()
  local names={}
  for _,row in pairs(bidBook) do if AE_Report.minBid(row) then names[row.name]=true end end
  for _,row in ipairs(d.wideLots or {}) do if row.owner44=='self' then names[row.name]=true end end
  for _,lot in pairs(d.watch42) do if lot.sale and lot.state~='missing' then names[lot.name]=true end end
  local targets={}
  for name in pairs(names) do targets[#targets+1]=name end
  table.sort(targets)
  if #targets==0 then log('Нет кандидатов на ставку и своих лотов в сохранённых данных.');return end
  startWide(targets,true)
 end))
 floors[1]=floors[1]+34
 local foot={}
 for i,y in ipairs(floors) do
  local suffix=i==1 and '' or tostring(i)
  btn(i,'ae41Report'..suffix,12,y,240,'Экономический отчёт',idle(function() fullReport(false,true) end))
  btn(i,'ae471Compact'..suffix,12,y+34,240,'Компактный отчёт',idle(function() fullReport(false,true,true) end))
  btn(i,'ae41Stop'..suffix,262,y,118,'Стоп',function() if R.busy then R.stop() elseif batch then stopBatch('пауза') end end)
  foot[i]=note(i,'Status'..suffix,y+68)
 end
 local small=note(-2,'Mini',44)
 layout=function()
  w:SetExtent(392,mini and 80 or floors[tab]+103)
  for _,v in ipairs(controls) do
   local p=v.page
   v.b:Show(p==-1 or (mini and p==-2) or (not mini and (p==0 or p==tab)))
  end
  foldButton(mini and 'Развернуть' or 'Свернуть')
  for i,t in ipairs(tabs) do t(i==tab and '• '..names[i]..' •' or names[i]) end
 end
 draw=function()
  local s=batch
  local m=AE_TradeUI.lastNotice or 'Готово к сбору данных'
  if s then
   if s.phase=='history' then m='История · в очереди '..#s.queue
   elseif s.focus then m='Поиск · '..s.completed..'/'..s.totalRanges..' · стр. '..s.page..' · лотов '..s.count
   else m='Аук '..s.completed..'/'..s.totalRanges..' · лотов '..s.count..' · пропуски '..s.holes end
  elseif R.busy then m=R.status end
  setTitle('Economist  '..VERSION)
  if mini then small(clip(m,40));return end
  foot[tab](clip(m,40))
  if tab==1 then
   local function slots(a) return a and (tostring(a.count or #(a.rows or {}))..'/'..tostring(a.capacity or '?')) or '—' end
   market(d.cursor and not s and 'Продолжить обход' or 'Весь аукцион')
   bag('Рюкзак '..slots(d.inventory.bag)..'     Склад '..slots(d.inventory.bank))
   local p=d.packScan
   routes(p and ('Паки '..p.done..'/'..p.total..' · цен '..#p.rows..' · '..tostring(p.time or ''):sub(12,16)) or 'Паки ещё не проверены')
  elseif tab==3 then refreshWatch() end
 end
 layout()
 AE_TradeUI.redraw=draw
 draw()
 local worker=UIParent:CreateWidget('window','ae40Worker','UIParent')
 worker:SetExtent(1,1);worker:AddAnchor('TOPLEFT','UIParent',0,0)
 worker:SetHandler('OnEvent',safe(function(self,e,...)
  if e=='DIAGONAL_ASR' then receiveHistory(...)

  elseif e=='AUCTION_ITEM_SEARCHED' and batch then batch.event=true
  elseif e=='SPECIALTY_RATIO_BETWEEN_INFO' then R.receive((...),stamp()) end
 end))
 local function register(name)
  local ok,r=pcall(function() return worker:RegisterEvent(name) end)
  return ok and r~=false
 end
 eventReady=register('DIAGONAL_ASR')
 R.ready=register('SPECIALTY_RATIO_BETWEEN_INFO')
 if not register('AUCTION_ITEM_SEARCHED') then log('Недоступно событие аукциона') end
 local elapsed=0
 worker:SetHandler('OnUpdate',safe(function(self,dt)
  if type(dt)~='number' or dt<=0 then return end

  if batch then batchTick(self,dt) elseif R.busy then R.tick(dt) end
  elapsed=elapsed+dt
  if elapsed>=400 then elapsed=0;if w:IsVisible() then draw() end end
 end))
 worker:Show(true)
 return w
end
local function toggle()
 if not ui then ui=createUI();ui:Show(true)
 else ui:Show(not ui:IsVisible());AE_TradeUI.redraw() end
end
ADDON:RegisterContentTriggerFunc(15302761,safe(toggle)); ADDON:AddEscMenuButton(5,15302761,'auction','ArcheRage Economist')
log('v'..VERSION..' · Esc > ArcheRage Economist')
