-- Only named public read requests. No writes to the auction or order board.
AE_Inspector={log={},catalog={},clock=0,untilMs=0,events={},page=1}
local I=AE_Inspector
local function note(msg)
 I.log[#I.log+1]=I.stamp()..' '..msg
 if #I.log>60 then table.remove(I.log,1) end
 I.say(msg)
end
local function member(t,k)
 local ok,f=pcall(function() return t[k] end)
 return ok and type(f)=='function'
end
function I.audit()
 local names={}
 local reference='ADDON X2Ability X2Achievement X2Action X2ArchePass X2Auction X2Bag X2Bank X2BattleField X2BlessUthstin X2Book X2BuffSkill X2Butler X2Camera X2Chat X2Coffer X2CombatResource X2Craft X2Cursor X2Debug X2Decal X2DialogManager X2Dominion X2Dyeing X2EquipSlotReinforce X2Equipment X2EventCenter X2Faction X2Family X2Friend X2GuildBank X2HeirSkill X2Hero X2Hotkey X2House X2Indun X2IngameShop X2Input X2Instance X2Interaction X2Item X2ItemEnchant X2ItemGacha X2ItemGuide X2Locale X2LoginCharacter X2Loot X2Mail X2Map X2Mate X2MiniScoreboard X2NameTag X2Nation X2OneAndOneChat X2Option X2Player X2PremiumService X2Quest X2Rank X2RenewItem X2Resident X2Roster X2Security X2SiegeWeapon X2Skill X2SkillAlert X2Sound X2Squad X2Store X2SurveyForm X2Team X2Time X2Trade X2Trial X2Tutorial X2Ucc X2Unit X2UserMusic X2Util X2Warp X2World'
 for _,id in ipairs({5,9,37,39,47,51}) do pcall(function() ADDON:ImportAPI(id) end) end
 for k in reference:gmatch('%w+') do
  local ok,v=pcall(function() return _G[k] end)
  names[#names+1]='scope '..k..' '..(ok and type(v) or 'unknown')
 end
 local api={X2Auction=X2Auction,X2Craft=X2Craft,X2Bag=X2Bag,X2Bank=X2Bank,X2Time=X2Time,X2Store=X2Store,ADDON=ADDON}
 pcall(function() for k,v in pairs(_G) do if type(k)=='string' and k:match('^X2%w+$') then api[k]=v end end end)
 for k,v in pairs(api) do
  names[#names+1]=k..' '..type(v)
  if type(v)=='table' then
   for m,f in pairs(v) do if type(f)=='function' and type(m)=='string' and m:match('^[%w_]+$') then names[#names+1]=k..'.'..m end end
  end
 end
 for k,list in pairs({X2Auction='SearchAuctionArticle SearchMyAuctionArticles GetAttachedItemInfo GetAttachedItemExist GetSearchedItemCount GetSearchedItemPage GetSearchedItemTotalCount GetSearchedItemInfo AskMarketPrice GetLowestPrice GetMyAuctionArticleCount GetMyAuctionArticleInfo',X2Store='GetProductionZoneGroups GetSellableZoneGroups GetSpecialtyRatioBetween', X2Time='GetServerTime', X2Bag='Capacity CountItems GetBagItemInfo ItemStack', X2Bank='Capacity CountItems GetBagItemInfo ItemStack', X2Craft='GetCraftBaseInfo GetCraftMaterialInfo GetCraftProductInfo GetCraftTypeByItemType GetCraftOrderList GetCraftRequestList GetCraftOrders GetCraftRequests'}) do
  for m in list:gmatch('%w+') do names[#names+1]=k..'.'..m..(member(api[k],m) and ' OK' or ' unavailable') end
 end
 for e,ok in pairs(I.events) do names[#names+1]='event '..e..' registered='..tostring(ok) end
 table.sort(names);I.catalog=names;note('Inspector · записей API '..#names)
end
function I.init(w,db,time,save,say)
 I.db=db;I.stamp=time;I.save=save;I.say=say
 db.mine=db.mine or {}
 for _,e in ipairs({'AUCTION_ITEM_SEARCHED','DIAGONAL_ASR','MY_AUCTION_ARTICLES','MY_AUCTION_ARTICLES_SEARCHED','AUCTION_MY_ARTICLES','MY_AUCTION_ITEM_SEARCHED','AUCTION_MY_ITEM_SEARCHED'}) do
  local ok,v=pcall(function() return w:RegisterEvent(e) end)
  I.events[e]=ok and v~=false
 end
end
function I.rows()
 local a={}
 for id,r in pairs(I.db.mine) do a[#a+1]={id=id,name=r.name,qty=r.qty,price=r.price,time=r.time} end
 table.sort(a,function(a,b)return a.id<b.id end)
 return a
end
local function validId(id)
 return type(id)=='string' and #id<=22 and id:match('^%x+$') and id:find('[1-9a-fA-F]')
end
function I.mark(id,name,q,p)
 if not validId(id) or name=='' or #name>120 or not q or q<1 or q%1~=0 or q>1e7 or not p or p<0 or p>1e13 then return 'Проверь номер, название, количество и сумму.' end
 id=id:lower();I.db.mine[id]={name=name,qty=q,price=math.floor(p+.5),time=I.stamp()};I.save()
 note('Лот '..id..' добавлен в мои лоты.')
end
local function finish(reason)
 local r=I.series
 I.series=nil
 I.result='Серия '..r.n..'/6 · '..reason
 note(I.result)
end
function I.stopSeries()
 if not I.series then return end
 I.test=nil;I.untilMs=I.clock+2000
 finish('остановлено вручную')
end
function I.startSeries()
 if I.test or I.series or I.clock<I.untilMs then return end
 if not I.events.AUCTION_ITEM_SEARCHED then note('Событие поиска недоступно');return end
 I.auto=false;I.result=nil
 I.series={n=0,due=I.clock+1000}
 note('Серия · 6 проверок. Не открывай аукцион.')
end
local function done(msg,passed)
 I.test=nil;I.untilMs=I.clock+2000;note(msg)
 local r=I.series
 if r then
  if not passed then finish('сбой, см. журнал');return end
  r.n=r.n+1
  if r.n==6 then finish('готово, сохрани отчёт') else r.due=I.clock+5000 end
 end
end
local function own(t)
 if type(t)~='table' then return end
 local rows=t.articles or t.items or t
 if type(rows)~='table' or #rows<1 or #rows>100 then return end
 local list={}
 for _,r in ipairs(rows) do
  if type(r)~='table' or type(r.name)~='string' or not validId(tostring(r.articleId)) or not tonumber(r.stackCount) or not tonumber(r.directPriceStr) or r.name=='' or #r.name>120 or tonumber(r.stackCount)<1 or tonumber(r.stackCount)%1~=0 or tonumber(r.stackCount)>1e7 or tonumber(r.directPriceStr)<0 or tonumber(r.directPriceStr)>1e13 then return end
  list[#list+1]=r
 end
 for _,r in ipairs(list) do if I.mark(tostring(r.articleId),r.name,tonumber(r.stackCount),tonumber(r.directPriceStr)) then return end end
 done('Мои лоты · получено '..#list);return true
end
local function shape(v)
 if type(v)~='table' then return type(v) end
 local out={}
 local function fields(t,prefix)
  for k,x in pairs(t) do
   if #out>=24 then break end
   if type(k)=='string' and #k<48 and k:match('^[A-Za-z_][A-Za-z0-9_]*$') then out[#out+1]=prefix..k..'/'..type(x) end
  end
 end
 fields(v,'')
 local a=v[1] or (type(v.items)=='table' and v.items[1]) or (type(v.articles)=='table' and v.articles[1])
 if type(a)=='table' then fields(a,'row.') end
 table.sort(out);return 'table '..table.concat(out,',')
end
function I.probe(kind)
 if I.test or I.clock<I.untilMs then I.say('Дождись ответа и паузы 2 с.');return end
 if kind=='Мои' and not member(X2Auction,'SearchMyAuctionArticles') then
  note('Мои · метод недоступен. Добавь лот вручную.');return
 end
 local name,item='Слиток железа',8318
 local before=0
 pcall(function()
  local n=tonumber(X2Auction:GetSearchedItemCount()) or 0
  if n>0 then before=tonumber(X2Auction:GetSearchedItemInfo(1).itemType) or 0 end
 end)
 if before==item or (before==0 and I.lastTarget==item) then name,item='Измельченные злаки',30902 end
 if kind~='Мои' then I.lastTarget=item end
 I.test={kind=kind,name=name,item=item,at=I.clock}
 note(kind..' · '..(kind=='Мои' and ('страница '..I.page) or name))
 local ok,v=pcall(function()
  if kind=='Мои' then return X2Auction:SearchMyAuctionArticles(I.page) end
  return X2Auction:SearchAuctionArticle(1,0,125,1,0,false,name,'','')
 end)
 if not I.test then return end
 if not ok or v==false then done(kind..' · вызов отклонён или недоступен')
 elseif kind=='Мои' then
  if not own(v) then note('Мои · возврат '..shape(v)..', жду событие') end
 end
end
function I.event(e,...)
 local t=I.test
 if not t then return end
 if t.kind~='Мои' then if e=='AUCTION_ITEM_SEARCHED' then
  if not t.hit then note(t.kind..' · событие через '..math.floor(I.clock-t.at)..' мс, аргументов '..select('#',...)) end
  t.hit=true
 end;return end
 for j=1,math.min(4,select('#',...)) do note('Формат '..e..' '..j..' '..shape(select(j,...))) end
 if e=='AUCTION_ITEM_SEARCHED' then
  note('Мои · обычное событие, аргументов '..select('#',...))
  return
 end
 if not I.events[e] or not e:find('MY') then return end
 note('Ответ '..e..' · полей '..select('#',...))
 for i=1,select('#',...) do if own(select(i,...)) then return end end
end
function I.tick(dt)
 I.clock=I.clock+dt
 if I.series and not I.test and I.clock>=I.series.due then
  I.probe('Серия '..(I.series.n+1)..'/6')
  return
 end
 local t=I.test;if not t then return end
 local age=I.clock-t.at
 if age>=10000 then
  done(t.kind..(not t.hit and ' · нет события' or (' · '..(t.reason or 'нет подтверждённых данных'))));return
 end
 if age>700 and age>(t.nextRead or 0) then
  t.nextRead=age+350
  local ok,n,msg=pcall(function()
   local page=tonumber(X2Auction:GetSearchedItemPage())
   local count=tonumber(X2Auction:GetSearchedItemCount())
   local okTotal,total=pcall(function() return X2Auction:GetSearchedItemTotalCount() end)
   local stat='стр='..tostring(page)..' строк='..tostring(count)..' счётчик='..tostring(okTotal and tonumber(total) or '?')
   if count==0 then return nil,'пустая выдача · '..stat end
   if page~=1 or not count or count<1 or count>9 then return nil,'неверная страница · '..stat end
   local matched,valid=0,0
   for i=1,count do
    local r=X2Auction:GetSearchedItemInfo(i)
    if type(r)=='table' and tonumber(r.itemType)==t.item and r.name==t.name then
     matched=matched+1
     if validId(tostring(r.articleId)) and (tonumber(r.stackCount) or 0)>0 then valid=valid+1 end
    end
   end
   if matched==0 then return nil,'нет совпадения · '..stat end
   if valid==0 then return nil,'неполные строки · '..stat end
   return valid,stat..' проверено='..valid
  end)
  if not ok then n=nil;msg='ошибка чтения' end
  if msg~=t.reason and (t.changes or 0)<4 then
   t.changes=(t.changes or 0)+1;note(t.kind..' · '..msg)
  end
  t.reason=msg
  if t.hit and n then done(t.kind..' · ответ '..t.name..' ×'..n..' / '..math.floor(age)..' мс',true) end
 end
end
function I.export(add)
 for _,s in ipairs(I.catalog) do add('API '..s) end
 for _,s in ipairs(I.log) do add('TEST '..s) end
 for _,r in ipairs(I.rows()) do add('OWN '..r.id..' '..r.qty..' '..r.price..' '..r.time..' '..r.name) end
end
