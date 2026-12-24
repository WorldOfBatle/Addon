-- Read-only report helpers. API sources are recorded in README.txt.
AE_Report={}
local R=AE_Report
local function uint(v)
 local n=tonumber(v)
 if n and n>=0 and n<=9007199254740991 and n%1==0 then return n end
end
local function read(f)
 local ok,v=pcall(f)
 if ok then return v end
end
function R.walletInfo(manual)
 local diagnostics={}
 local function imported(id)
  local ok,value=pcall(function() return ADDON:ImportAPI(id) end)
  diagnostics[#diagnostics+1]='ImportAPI'..id..'='..(ok and value~=false and 'OK' or 'недоступно')
 end
 local function probe(label,fn)
  local ok,value=pcall(fn)
  diagnostics[#diagnostics+1]=label..'='..(ok and value~=nil and 'OK' or 'недоступно')..(ok and value~=nil and '('..type(value)..')' or '')
  return value
 end
 -- These are the only wallet getters already used by this addon. No API names are guessed here.
 imported(32);imported(39);imported(51)
 local money=uint(probe('X2Util.GetMyMoneyString',function() return X2Util:GetMyMoneyString() end))
 local lp=uint(probe('X2Player.GetGlobalLaborPower',function() return X2Player:GetGlobalLaborPower() end))
 local max=uint(probe('X2Player.GetMaxLaborPower',function() return X2Player:GetMaxLaborPower() end))
 local usingLocal=probe('X2Player.IsUsingLocalLaborPower',function() return X2Player:IsUsingLocalLaborPower() end)
 local localLP=uint(probe('X2Player.GetLocalLaborPower',function() return X2Player:GetLocalLaborPower() end))
 local localMax=uint(probe('X2Player.GetMaxLocalLaborPower',function() return X2Player:GetMaxLocalLaborPower() end))
 if usingLocal==true then
  lp=lp and localLP and uint(lp+localLP)
  max=max and localMax and uint(max+localMax)
 elseif usingLocal~=false then lp,max=nil,nil end
 diagnostics[#diagnostics+1]='walletValues='..(money and lp and max and 'OK' or 'недоступно')
 local manualMoney=type(manual)=='table' and uint(manual.goldCopper) or nil
 local manualLP=type(manual)=='table' and uint(manual.labor) or nil
 local manualMax=type(manual)=='table' and uint(manual.maxLabor) or nil
 if manualMoney and manualLP and manualMax then
  return manualMoney,manualLP,manualMax,table.concat(diagnostics,' '),'manual'
 end
 if money and lp and max then return money,lp,max,table.concat(diagnostics,' '),'client' end
 return nil,nil,nil,table.concat(diagnostics,' '),'manual'
end
function R.wallet()
 local money,lp,max=R.walletInfo()
 return money,lp,max
end
function R.minBid(r)
 local bid,buy=uint(r.bidPriceStr),uint(r.directPriceStr)
 return r.stackCount==1 and bid~=nil and bid>0 and
  (buy==0 or (buy~=nil and bid<=math.floor(buy/2)) or (buy==nil and r.auctionOnly=='true'))
end
function R.auctionable(api,slot)
 local bound=read(function() return api:IsSoulBoundedItem(slot) end)
 if bound==true then return 'no','IsSoulBoundedItem' end
 return 'unknown','недоступно'
end
local function date(p)
 if type(p)~='table' then return end
 local y,m,d=uint(p.year),uint(p.month),uint(p.day)
 if not y or y<1 or y>9999 or not m or m<1 or m>12 or not d then return end
 local days={31,(y%400==0 or (y%4==0 and y%100~=0)) and 29 or 28,31,30,31,30,31,31,30,31,30,31}
 if d>=1 and d<=days[m] then return string.format('%04d-%02d-%02d',y,m,d) end
end
function R.historyDates(rows)
 local p=read(function() return X2Auction:GetMarkerPricePeriod() end)
 if type(p)~='table' or #p~=14 then return end
 local dates={}
 for i=1,14 do
  -- The stock chart maps column i to period #periods - i + 1.
  dates[i]=date(p[15-i])
  if not dates[i] or (i>1 and dates[i]<=dates[i-1]) then return end
 end
 for i=1,14 do rows[i].date461=dates[i] end
end
function R.historyStats(rows)
 local days,lo,hi={}
 local dated=type(rows[14].date461)=='string'
 local window=dated and 'dated' or 'client_order'
 local newest=rows[14].date461 or 'unknown'
 local sum=0
 for i=8,14 do
  local r=rows[i]
  local volume,day,mn,mx=uint(r.volume),uint(r.day),uint(r.min),uint(r.max)
  if volume and volume>0 and day and day>0 then
   days[#days+1]=day;sum=sum+day
   if mn and mn>0 then lo=math.min(lo or mn,mn) end
   if mx and mx>0 then hi=math.max(hi or mx,mx) end
  end
 end
 table.sort(days)
 local n=#days
 local median=n>0 and (days[math.floor((n+1)/2)]+days[math.floor(n/2)+1])/2 or nil
 local ratio=lo and hi and hi>=lo and hi/lo or nil
 return newest,window,n,median,n>0 and sum/n or nil,ratio
end
function R.floor7(rows)
 local prices={}
 for i=8,14 do
  local row=rows[i]
  local min=uint(row.min)
  if (uint(row.volume) or 0)>0 and min then prices[#prices+1]=min end
 end
 table.sort(prices)
 local n=#prices
 if n>0 then return (prices[math.floor((n+1)/2)]+prices[math.floor(n/2)+1])/2 end
end
function R.historyCheck(rows,current)
 local first,last=rows[1],rows[14]
 local min1,min14=uint(first.min),uint(last.min)
 if not current or not min1 or not min14 or (uint(first.volume) or 0)==0 or (uint(last.volume) or 0)==0 then
  return 'unavailable'
 end
 local d1,d14=math.abs(current-min1),math.abs(current-min14)
 if d1==d14 then return 'tie' end
 return d1<d14 and '1' or '14'
end
function R.softEnd(total,page,retry,child)
 if child and page==1 then return false end
 return total==50 and page>1 and retry==true
end
local catalogKey='AE_item_catalog471'
function R.loadCatalog()
 local ok,value=pcall(function() return ADDON:LoadData(catalogKey) end)
 if ok and value==nil then return {} end
 if ok and type(value)=='table' and type(value.items)=='table' then return value.items end
 return {},false
end
function R.saveCatalog(catalog)
 local ok,value=pcall(function() return ADDON:SaveData(catalogKey,{items=catalog}) end)
 return ok and value~=false
end
function R.typeKey471(row)
 return tostring(row.itemType)..':'..row.grade..':'..row.name
end
function R.observe471(s,row)
 local id=R.typeKey471(row)
 local record=s.catalog471[id]
 local category=row.category44 or (record and record.category)
 if not record or record.category~=category then
  record={itemType=row.itemType,grade=row.grade,name=row.name,category=category}
  s.catalog471[id]=record
  s.catalogDirty471=true
 end
 s.types471[id]=record.name
 s.lots471[row.articleId]=true
end
local function counts(old,new)
 local added,removed,same=0,0,0
 for id in pairs(new) do
  if old[id] then same=same+1 else added=added+1 end
 end
 for id in pairs(old) do if not new[id] then removed=removed+1 end end
 return added,removed,same
end
local function absent(old,new)
 local list={}
 for id,value in pairs(old) do
  if not new[id] then list[#list+1]=type(value)=='table' and value.name or value end
 end
 table.sort(list)
 return #list,table.concat(list,', ',1,math.min(100,#list))
end
function R.scan471(s,previous,now)
 local current={time=now,lots=s.lots471,types=s.types471,holes=s.holes}
 local recovered=0
 for _,retry in ipairs(s.catalogRetries471 or {}) do
  if retry.recovered then recovered=recovered+1 end
 end
 local scope=s.holes==0 and 'completed' or 'partial'
 scope=scope..' recoveredRanges='..recovered..' basis=observed_only'
 if not previous then return 'SCAN_DIFF baseline=none scope='..scope,current end
 local la,lr,ls=counts(previous.lots,current.lots)
 local ta,tr,ts=counts(previous.types,current.types)
 local _,names=absent(previous.types,current.types)
 return 'SCAN_DIFF scope='..scope..' previousHoles='..previous.holes..' previousAt='..previous.time..
  ' lotsAdded='..la..' lotsMissing='..lr..' lotsUnchanged='..ls..
  ' typesAdded='..ta..' typesMissing='..tr..' typesUnchanged='..ts..' missingNames='..names,current
end
function R.catalog471(catalog,last,available)
 local known=0
 for _ in pairs(catalog) do known=known+1 end
 if available==false then return 'CATALOG471 status=недоступно' end
 if not last then return 'CATALOG471 known='..known..' notFound=unknown lastScan=none' end
 local missing,names=absent(catalog,last.types)
 return 'CATALOG471 known='..known..' notFound='..missing..' lastScan='..last.time..
  ' lastScanHoles='..last.holes..' missingNames='..names
end
function R.coverage(s,previous,now)
 local ids,n,added,removed={},0,0,0
 local scope=s.verifySet and 'verify' or 'wide'
 local complete=s.finished and not s.resumed461
 local comparable=complete and previous and previous.scope==scope and type(previous.ids)=='table'
 for id in pairs(s.observed) do
  ids[id]=true;n=n+1
  if comparable and not previous.ids[id] then added=added+1 end
 end
 if comparable then for id in pairs(previous.ids) do if not ids[id] then removed=removed+1 end end end
 local text='COVERAGE461 scope='..scope..' unique='..n..' priced='..s.count..' holes='..s.holes..
  ' softEnds='..(s.softEnds or 0)..' scan='..(s.finished and 'finished' or 'paused')..' resumed='..(s.resumed461 and '1' or '0')
 if comparable then text=text..' previous='..previous.count..' previousHoles='..previous.holes..
  ' previousSoftEnds='..previous.softEnds..' added='..added..' removed='..removed..' previousAt='..previous.time end
 return text,complete and {scope=scope,ids=ids,count=n,holes=s.holes,softEnds=s.softEnds or 0,time=now} or nil
end
