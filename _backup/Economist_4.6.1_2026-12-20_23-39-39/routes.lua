-- One outstanding pair. No inferred prices or ratios.
AE_Routes={}
local R=AE_Routes
local todo,pending,delay,timeout,p,finish
local function zone(x)
 if type(x)=='table' then
  local id=tonumber(x.id or x.zoneGroupId or x.zoneGroupType)
  return id,x.zoneGroupName or x.name or tostring(id)
 end
 if type(x)=='number' then return x,tostring(x) end
end
function R.start(d,stamp,callback)
 if R.busy then return end
 if R.blocked then R.status='После тайм-аута перезайди в игру';callback();return end
 local seen={}
 todo={};pending=nil;delay=0
 p={rows={},done=0,total=0,invalid=0,empty=0,skipped=0,time=stamp(),status='running'}
 finish=function(reason)
  R.busy=false;pending=nil;p.status=reason
  R.status='Паки · '..reason..' · '..p.done..'/'..p.total
  callback()
 end
 R.busy=true;d.packScan=p
 local ok,zones=pcall(function() return X2Store:GetProductionZoneGroups() end)
 if not ok or type(zones)~='table' then finish('нет источников');return end
 for _,src in pairs(zones) do
  local a,name=zone(src)
  local read,list=pcall(function() if a then return X2Store:GetSellableZoneGroups(a) end end)
  if read and type(list)=='table' then
   for _,dst in pairs(list) do
    local b,target=zone(dst)
    if not b then p.skipped=p.skipped+1
    elseif not seen[a..'/'..b] then
     seen[a..'/'..b]=true
     todo[#todo+1]={a=a,b=b,src=name,dst=target}
    end
   end
  else p.skipped=p.skipped+1 end
 end
 p.total=#todo
 if p.total==0 then finish('нет маршрутов');return end
 R.status='Маршрутов '..p.total
end
function R.stop()
 if R.busy then if pending then R.blocked=true end;finish('остановлено') end
end
function R.tick(dt)
 if not R.busy then return end
 delay=math.max(0,delay-dt)
 if pending then
  timeout=timeout-dt
  if timeout<=0 then R.blocked=true;finish('нет ответа '..pending.a..'/'..pending.b) end
  return
 end
 if p.done==p.total then
  finish((p.invalid+p.skipped+p.empty>0) and 'частично' or 'готово');return
 end
 if delay>0 then return end
 pending=todo[p.done+1];timeout=12000;delay=2200
 R.status='Запрос '..(p.done+1)..'/'..p.total
 local ok,v=pcall(function() return X2Store:GetSpecialtyRatioBetween(pending.a,pending.b) end)
 if not ok or v==false then finish('отказ запроса');return end
 delay=math.max(delay,tonumber(v) or 0)
end
function R.receive(rows,time)
 if not pending or type(rows)~='table' then return end
 local t=pending
 local before=#p.rows
 for _,r in pairs(rows) do
  if type(r)=='table' then
   if not p.shape then
    local names={}
    for k,v in pairs(r) do names[#names+1]=tostring(k)..'='..type(v) end
    table.sort(names);p.shape=table.concat(names,',')
   end
   local info=type(r.itemInfo)=='table' and r.itemInfo or r
   local id=tonumber(info.itemType or info.item_type or info.type or r.itemType)
   local ratio=tonumber(r.ratio)
   if id and ratio and ratio>0 and ratio<=200 then
    p.rows[#p.rows+1]={a=t.a,b=t.b,src=t.src,dst=t.dst,id=id,name=info.name or r.itemName or '?',ratio=ratio,time=time}
   else p.invalid=p.invalid+1 end
  else p.invalid=p.invalid+1 end
 end
 if #p.rows==before then p.empty=p.empty+1 end
 p.done=p.done+1;pending=nil
end
