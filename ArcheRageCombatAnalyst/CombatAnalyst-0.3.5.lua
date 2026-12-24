-- ArcheRage Combat Analyst 0.3.5 | independent, read-only collector
local VERSION = '0.3.5'
local FILE = 'ArcheRage_CombatAnalyst.jsonl'
local KEY = 'combat_analyst_recovery_v2'
local IDLE_MS, SAMPLE_MS, FLUSH_MS = 10000, 250, 2000
local FLUSH_ROWS, WRITE_BATCH_ROWS, MAX_SKILL_INDEX_EVENTS = 3000, 256, 30000
local BRIDGE_MAX_BYTES, REPORT_HEADER_BYTES = 8000000, 2048
local settings={report_max_fights=30,report_max_bytes=BRIDGE_MAX_BYTES,effects_interval_seconds=10}
local history={rows=0,bytes=0,trimmed=0,trimmedFights=0,trimmedAmbient=0,pinnedBytes=0,pinned={},fights={},
    first=1,last=0,ambient={}}
local pinnedKinds={profile=true,profile_end=true,field=true,equipment=true,gear=true,gs_by_slot=true,
    evolving=true,socket_item=true,synthesis_progress=true,skill_catalog=true}
local clock, lastSample, lastFlush, serial = 0, 0, 0, 0
local active, previous, frame, status, lastError
local armed, subscribed = true, false
local probes = 0
local queue={first=1,last=0,lines={},retry=false}
local lost,oversize,recoveryIndex=0,0,0
local reportError,countersLabel,errorLabel,lastCountersText,lastErrorText
local manual={}
local unitUnavailable={'UnitAttr','UnitDPSInfo','UnitCriticalInfo','UnitDefensivePower','UnitMagicResistPower',
    'UnitHeirLevel','UnitClass','UnitRace','UnitGender','UnitExp','UnitMaxExp','UnitAbilityInfo','UnitHeirSkillInfo'}
local allowed={
    X2Unit='UnitName UnitHealth UnitMaxHealth UnitMana UnitMaxMana UnitGearScore GetUnitId UnitLevel UnitHealthInfo UnitManaInfo UnitInfo UnitModifierInfo GetTargetAbilityTemplates GetCurrentZoneGroup UnitBuff UnitBuffCount UnitBuffTooltip UnitDeBuff UnitDeBuffCount UnitDeBuffTooltip UnitRemovableDebuffCount UnitRemovableDebuff UnitRemovableDebuffTooltip',
    X2Player='PlayerInCombat GetGlobalLaborPower GetMaxLaborPower IsUsingLocalLaborPower GetLocalLaborPower GetMaxLocalLaborPower',
    X2Ability='GetActiveAbility GetAllMyActabilityInfos GetAbilityActiveSkills GetSynergySkills IsActiveAbility',
    X2Equipment='GetEquippedItemType GetEquippedItemTooltipInfo',
    X2Skill='Info GetCooldown GetSkillTooltip',
    X2Item='GetItemInfoByType',
    X2Hotkey='GetOptionBinding GetOptionBindingButton',
    X2Bag='Capacity CountItems GetBagItemInfo ItemStack',
    X2Time='GetGameTime GetServerTime',
    X2Util='GetMyMoneyString',
    X2Quest='GetActiveQuestListCount GetActiveQuestType GetQuestCategoryNameByQuestType IsCompleted IsTodayQuest GetQuestContextMainTitle GetQuestContextRewardItemAllCount GetQuestContextRewardItemName GetQuestContextRewardItemCount',
}
allowed.X2Unit=allowed.X2Unit..' '..table.concat(unitUnavailable,' ')
for object,names in pairs(allowed) do
    local methods={}
    for name in names:gmatch('%S+') do methods[name]=true end
    allowed[object]=methods
end

local diagnostics = {}
local function safe(fn)
    local ok, a = pcall(fn)
    if ok then return a end
    return nil
end
local function lookup(object,name)
    if not (allowed[object] and allowed[object][name]) then return 'not_allowed' end
    local obj=_G[object]
    if obj==nil then return 'no_api' end
    local ok,fn=pcall(function() return obj[name] end)
    if not ok then return 'error' end
    if type(fn)~='function' then return 'no_method' end
    return 'ok',fn,obj
end
local function rawRead(object,name,...)
    local st,fn,obj=lookup(object,name)
    if st~='ok' then return st end
    local ok,v,second=pcall(fn,obj,...)
    if not ok then return 'error' end
    if v==nil and second==nil then return 'nil' end
    return 'ok',v,second
end
-- Run native API calls in the widget handler while spreading job work over frames.
local function onUpdateCall(fn,...)
    return coroutine.yield({fn=fn,n=select('#',...),...})
end
local function advanceJob(job)
    local request=job.requestedCall
    local ok,nextCall
    if request then
        local called,a,b,c=pcall(request.fn,unpack(request,1,request.n))
        if not called then return false,true,a end
        ok,nextCall=coroutine.resume(job.thread,a,b,c)
    else
        ok,nextCall=coroutine.resume(job.thread)
    end
    job.requestedCall=ok and nextCall or nil
    return ok,not ok or coroutine.status(job.thread)=='dead',not ok and nextCall or nil
end
local function importAPI(id)
    return pcall(function() return ADDON:ImportAPI(id) end)
end
-- All writes are confined to the addon's own relative report or own saved-data key.
local function quote(s)
    return '"' .. tostring(s):gsub('[%z\1-\31\\"]', function(c)
        if c == '\\' then return '\\\\' end
        if c == '"' then return '\\"' end
        return string.format('\\u%04x', string.byte(c))
    end) .. '"'
end
local function scalar(v)
    local t = type(v)
    if t == 'string' then return #v <= 4096 and v or '[oversize string omitted]' end
    if t == 'number' and v == v and math.abs(v) < math.huge then return v end
    if t == 'boolean' then return v end
    if t ~= 'nil' then return '[' .. t .. ' omitted]' end
end
local jsonArray,jsonNull={},{}
local function json(v, depth)
    depth = depth or 0
    local t = type(v)
    if t == 'string' then return quote(v) end
    if t == 'number' then return v==v and math.abs(v)<math.huge and (tostring(v):gsub(',', '.')) or 'null' end
    if t == 'boolean' then return tostring(v) end
    if v==jsonNull or t~='table' or depth>8 then return 'null' end
    local parts = {}
    if getmetatable(v)==jsonArray then
        for i,item in ipairs(v) do parts[i]=json(item,depth+1) end
        return '['..table.concat(parts,',')..']'
    end
    for k, item in pairs(v) do
        parts[#parts+1] = quote(k) .. ':' .. json(item, depth+1)
    end
    table.sort(parts)
    return '{' .. table.concat(parts, ',') .. '}'
end
local session = safe(function() return os.date('%Y%m%d-%H%M%S') end) or 'time-unavailable'
local hexBytes={}
for i=0,255 do hexBytes[string.char(i)]=string.format('%02X',i) end
local function toHex(data)
    return (data:gsub('.',hexBytes))
end
local function savePackets(key,packets)
    local ok,result=pcall(function() return ADDON:SaveData(key,{packets=packets}) end)
    if not ok then return false,tostring(result) end
    if result==false then return false,'SaveData returned false' end
    return true
end
local function discardFight()
    local oldest=table.remove(history.fights,1)
    history.bytes=history.bytes-oldest.bytes
    history.rows=history.rows-#oldest.rows
    history.trimmed=history.trimmed+#oldest.rows
    history.trimmedFights=history.trimmedFights+1
end
local function trimHistory()
    while #history.fights>settings.report_max_fights do discardFight() end
    while history.bytes>settings.report_max_bytes-REPORT_HEADER_BYTES do
        local oldest,ambient=history.fights[1],history.ambient[history.first]
        if #history.fights>1 and (not ambient or oldest.rows[1].seq<ambient.seq) then
            discardFight()
        elseif ambient then
            history.bytes=history.bytes-ambient.bytes
            history.ambient[history.first]=nil
            history.first=history.first+1
            if history.first>history.last then history.first,history.last=1,0 end
            history.rows=history.rows-1
            history.trimmedAmbient=history.trimmedAmbient+1
        else break end
    end
end
local function retain(r,line)
    local row={line=line,seq=r.seq,bytes=#line+1}
    if pinnedKinds[r.kind] then
        history.pinned[#history.pinned+1]=row
        history.pinnedBytes=history.pinnedBytes+row.bytes
    elseif r.fight and active and r.fight==active.id then
        local group=active.reportGroup
        group.rows[#group.rows+1]=row
        group.bytes=group.bytes+row.bytes
        if r.kind=='start' then group.startRow=row end
        if r.kind=='fight_summary' then group.summaryRow=row end
        if #group.rows==1 then history.fights[#history.fights+1]=group end
    else
        history.last=history.last+1
        history.ambient[history.last]=row
    end
    history.bytes=history.bytes+row.bytes
    history.rows=history.rows+1
    trimHistory()
end
local function put(r)
    serial = serial + 1
    r.seq, r.session, r.ms, r.schema = serial, session, math.floor(clock), 2
    local line=json(r)
    if #line>11500 then
        oversize=oversize+1
        line=json({kind='oversize',seq=serial,session=session,ms=math.floor(clock),schema=2,original=r.kind,slot=r.slot,bytes=#line})
    end
    local ok,err=pcall(retain,r,line)
    if not ok then history.error=scalar(tostring(err)) end
    queue.last=queue.last+1
    queue.lines[queue.last]=line
    return serial
end
local function writeFile(path,mode,data)
    return pcall(function()
        local f, why = io.open(path,mode)
        if not f then error(why or 'open failed') end
        local wrote,w,e=pcall(function() return f:write(type(data)=='function' and data() or data) end)
        local c, ce = f:close()
        if not wrote then error(w) end
        if not w or not c then error(e or ce or 'write failed') end
    end)
end
local function acknowledge(last)
    for i=queue.first,last do queue.lines[i]=nil end
    queue.first=last+1
    if queue.first>queue.last then queue.first,queue.last=1,0 end
end
local function flush(oneBatch)
    lastFlush=clock
    while queue.first<=queue.last do
        local last=math.min(queue.last,queue.first+WRITE_BATCH_ROWS-1)
        local ok,err=writeFile(FILE,'a',function()
            return table.concat(queue.lines,'\n',queue.first,last)..'\n'
        end)
        if ok then
            lastError=nil
            acknowledge(last)
        else
            lastError='file: '..tostring(err)
            -- Each successful recovery packet is acknowledged independently.
            while queue.first<=last do
                local packets,size={},0
                local i=queue.first
                while i<=last and size+#queue.lines[i]<=12000 do
                    local line=queue.lines[i]
                    packets[#packets+1]='ACA02_'..toHex(line)..'_END02'
                    size=size+#line
                    i=i+1
                end
                local key=KEY..'_'..session..'_'..recoveryIndex
                local saved,why=savePackets(key,packets)
                if not saved then
                    queue.retry=true
                    lastError=lastError..' | SaveData: '..why
                    return false
                end
                recoveryIndex=recoveryIndex+1
                acknowledge(i-1)
                if queue.last==0 then break end
            end
        end
        queue.retry=false
        if oneBatch then break end
    end
    return true
end
local reportJob,reportCount=nil,0
local function reportData(head,rows)
    table.sort(rows,function(a,b) return a.seq<b.seq end)
    head.rows=#rows
    local lines={json(head)}
    for _,row in ipairs(rows) do lines[#lines+1]=row.line end
    return table.concat(lines,'\n')..'\n'
end
local function startReport()
    if reportJob then return 'busy' end
    reportCount=reportCount+1
    local id=session..string.format('-%012.0f-%010d',math.floor(clock),reportCount)
    local rows={}
    for _,row in ipairs(history.pinned) do rows[#rows+1]=row end
    for i=history.first,history.last do rows[#rows+1]=history.ambient[i] end
    for _,group in ipairs(history.fights) do
        for _,row in ipairs(group.rows) do rows[#rows+1]=row end
    end
    local budget=settings.report_max_bytes-REPORT_HEADER_BYTES
    local head={kind='report',report_id=id,trimmed=history.trimmed,loss=lost+oversize,lost=lost,
        last_error=scalar(reportError or lastError) or jsonNull,pending_rows=queue.last-queue.first+1,
        schema=2,version=VERSION,session=session,ms=math.floor(clock),active_fight=active and active.id,
        fights=#history.fights,trimmed_fights=history.trimmedFights,trimmed_ambient=history.trimmedAmbient,
        protected_bytes=history.pinnedBytes,oversize=oversize,
        report_max_fights=settings.report_max_fights,report_max_bytes=settings.report_max_bytes,
        byte_limit_status=history.pinnedBytes>budget and 'protected_records' or
            (history.bytes>budget and 'latest_fight' or 'ok'),
        status=history.error and 'history_error' or nil,error=history.error}
    local data=reportData(head,rows)
    if #data>BRIDGE_MAX_BYTES then
        local ok,err=writeFile('ArcheRage_CombatAnalyst_Report_'..id..'.jsonl','wb',data)
        if ok then reportError=nil; return 'file' end
        reportError='report file: '..tostring(err)
        -- Bridge cannot carry the raw export. Send the latest fight's boundaries
        -- and summary, while keeping the full snapshot in the report buffer.
        local newest=history.fights[#history.fights]
        local compact={}
        local bytes=0
        if newest and newest.startRow then compact[#compact+1]=newest.startRow; bytes=bytes+newest.startRow.bytes end
        if newest and newest.summaryRow then compact[#compact+1]=newest.summaryRow; bytes=bytes+newest.summaryRow.bytes end
        head.status,head.error='partial_export','report_exceeds_bridge_limit'
        head.last_error=scalar(reportError)
        head.fights=newest and #compact>0 and 1 or 0
        if history.pinnedBytes+bytes+#json(head)+128<=BRIDGE_MAX_BYTES then
            for _,row in ipairs(history.pinned) do compact[#compact+1]=row end
        end
        head.omitted_rows=#rows-#compact
        data=reportData(head,compact)
        reportJob={id=id,data=data,index=1,total=math.ceil(#data/2000),batch=1,partial=true}
        return 'queued'
    end
    reportJob={id=id,data=data,index=1,total=math.ceil(#data/2000),batch=1}
    return 'queued'
end
local function stepReport()
    if not reportJob then return end
    local job=reportJob
    local packets={}
    for part=job.index,math.min(job.index+1,job.total) do
        local hex=toHex(job.data:sub((part-1)*2000+1,part*2000))
        packets[#packets+1]=table.concat({'ACR1',job.id,part,job.total,#job.data,hex,'END'},';')
    end
    local ok,err=savePackets('combat_analyst_report_v1_'..job.batch,packets)
    if not ok then
        job.retry=true
        reportError='report SaveData: '..err
        return 'retry'
    end
    job.retry=false
    job.index,job.batch=job.index+#packets,job.batch+1
    if job.index>job.total then
        reportJob=nil
        if job.partial then reportError='report_exceeds_bridge_limit'; return 'partial' end
        reportError=nil
        return 'sent'
    end
    return 'queued'
end
local function unit(method, who, extra)
    local _,value=rawRead('X2Unit',method,who,extra)
    local v=scalar(value)
    if method=='UnitHealth' or method=='UnitMaxHealth' or method=='UnitMana' or method=='UnitMaxMana' or method=='UnitGearScore' then return tonumber(v) end
    return v
end
local function readState()
    local player=unit('UnitName','player')
    if type(player)~='string' or player=='' then return {} end
    local _,inCombat=rawRead('X2Player','PlayerInCombat')
    return {player=player, hp=unit('UnitHealth','player'),
        max_hp=unit('UnitMaxHealth','player'), mp=unit('UnitMana','player'),
        max_mp=unit('UnitMaxMana','player'), target=unit('UnitName','target'),
        target_id=unit('GetUnitId','target'), target_hp=unit('UnitHealth','target'),
        target_max_hp=unit('UnitMaxHealth','target'), in_combat=scalar(inCombat)}
end
-- Read-only allowlist. No calls to functions listed as unavailable.
local function compact(v,b,depth)
    if type(v)~='table' then
        if type(v)=='string' and #v>512 then b.cut=true; return '[long string]' end
        return scalar(v)
    end
    if depth>=4 or b[v] then b.cut=true; return '[depth/cycle]' end
    b[v]=true
    local out={}
    for k,item in pairs(v) do
        if b.left<=0 then b.cut=true; break end
        b.left=b.left-1
        if type(k)=='string' or type(k)=='number' then
            local key=tostring(k)
            if #key<=80 and not key:lower():find('account') then out[key]=compact(item,b,depth+1) end
        end
    end
    b[v]=nil
    return out
end
local function read(object,name,...)
    local st,v=rawRead(object,name,...)
    if st~='ok' then return st end
    local budget={left=150}
    local good,data=pcall(compact,v,budget,0)
    if not good then return 'format_error' end
    return 'ok',data,budget.cut
end
local calibration={next=0,previous={}}
local monthStart={0,31,59,90,120,151,181,212,243,273,304,334,365}
local function calendarSeconds(value)
    if type(value)~='table' then return end
    local y,m,d=tonumber(value.year),tonumber(value.month),tonumber(value.day)
    local hour,minute,second=tonumber(value.hour),tonumber(value.minute or value.min),tonumber(value.second or value.sec)
    if not (y and y>=1 and y<=9999 and y%1==0 and m and m>=1 and m<=12 and m%1==0 and d and d>=1 and d%1==0 and
        hour and hour>=0 and hour<=23 and hour%1==0 and minute and minute>=0 and minute<=59 and minute%1==0 and
        second and second>=0 and second<60) then return end
    local leap=y%4==0 and (y%100~=0 or y%400==0)
    if d>monthStart[m+1]-monthStart[m]+((leap and m==2) and 1 or 0) then return end
    local completed=y-1
    local days=365*completed+math.floor(completed/4)-math.floor(completed/100)+math.floor(completed/400)
    days=days+monthStart[m]+d-1+((leap and m>2) and 1 or 0)
    return days*86400+hour*3600+minute*60+second
end
local function calibrateClock()
    if clock<calibration.next then return end
    calibration.next=clock+30000
    for _,method in ipairs({'GetGameTime','GetServerTime'}) do
        local status,value,second=rawRead('X2Time',method)
        local prior=calibration.previous[method]
        local row={kind='clock_calibration',method=method,status=status,
            clock_kind=method=='GetServerTime' and 'server' or 'game'}
        local sample={status=status,clock=clock}
        if status=='ok' then
            local ok,seconds=pcall(calendarSeconds,value)
            if ok and seconds then
                sample.seconds=seconds
                row.resolution_ms=1000
                row.status='baseline'
                if prior and prior.seconds then
                    row.interval_ms=math.floor(clock-prior.clock)
                    row.reference_elapsed_ms=math.floor((seconds-prior.seconds)*1000+0.5)
                    row.drift_ms=row.reference_elapsed_ms-row.interval_ms
                    row.status=seconds<prior.seconds and 'clock_went_backwards' or 'ok'
                end
            elseif type(value)=='number' and value==value and math.abs(value)<math.huge then
                row.status,sample.raw='unknown_unit',value
                row.raw_value,row.second_return=value,scalar(second)
                if prior and prior.raw then
                    row.interval_ms=math.floor(clock-prior.clock)
                    row.delta_raw=value-prior.raw
                end
            else
                row.status='unrecognized_shape'
                row.value_type=type(value)
                if type(value)=='table' then row.observed_fields=safe(function() return compact(value,{left=16},0) end) end
            end
        end
        if sample.seconds or sample.raw or not prior or prior.status~=row.status then put(row) end
        sample.status=row.status
        calibration.previous[method]=sample
    end
end
local slots={}
local snapshotId, snapshotPlayer, nextScan=0,nil,1500
local seenSkills, skillCount, callbacks={},0,{}
local function indexedIds(values)
    local entries={}
    if type(values)=='table' then
        for key,id in pairs(values) do
            local index=tonumber(key)
            if index and index>0 and index==math.floor(index) and type(id)=='number' and id>0 and id==math.floor(id) and id<=2147483647 then
                entries[#entries+1]={index=index,id=id}
            end
        end
    end
    table.sort(entries,function(a,b) return a.index<b.index end)
    return entries
end
local function hash(text)
    local value=5381
    for i=1,#text do value=(value*33+text:byte(i))%4294967296 end
    return string.format('%08x',value)
end
local function utf8Prefix(text,limit)
    if type(text)~='string' then return nil end
    local cut=0
    for index in text:gmatch('()[%z\1-\127\194-\244]') do
        if cut==limit then return text:sub(1,index-1) end
        cut=cut+1
    end
    return text
end
local function showCounters()
    if countersLabel then
        local text='rows='..history.rows..' | trimmed='..history.trimmed..' | lost='..lost
        if text~=lastCountersText then countersLabel:SetText(text); lastCountersText=text end
    end
    if errorLabel then
        local err=reportError or lastError
        local detail=err and err:gsub('^file: .-:%d+: ','file: '):gsub('[%c]',' ') or '—'
        if queue.retry then detail='повтор записи | '..detail end
        local text='last_error='..utf8Prefix(detail,45)
        if text~=lastErrorText then errorLabel:SetText(text); lastErrorText=text end
    end
end
local function reportStatus(result)
    if result=='sent' then return 'Боевой отчёт передан' end
    if result=='partial' then return 'Передана сводка без полного журнала' end
    if result=='file' then return 'Полный отчёт записан в файл' end
    if result=='retry' then return 'Сбой передачи, повтор на следующем кадре' end
    return 'Передача боевого отчёта'
end

local function knownId(id)
    if type(id)=='number' and id>0 and id==math.floor(id) and id<=2147483647 then return id end
end
local function nameId(names,name,id)
    if type(name)~='string' or name=='' or not id then return end
    names[name]=names[name]==nil and id or (names[name]==id and id or false)
end
local skillIndex
local recent, effects={},{}
local function effectKey(id,name)
    if id then return 'id:'..id end
    if type(name)=='string' and name~='' then return 'name:'..name end
end
local function observe(who,what)
    local key=who..what
    local method='Unit'..what
    local state,count=read('X2Unit',method..'Count',who)
    local id=who=='target' and (unit('GetUnitId',who) or unit('UnitName',who)) or nil
    local row={kind='effects',unit=who,group=what,status=state,count=count,target_id=id,items={}}
    local members={}
    if state=='ok' and type(count)=='number' and count>=0 then
        row.limited=count>32
        for i=1,math.min(32,count) do
            local a,t=read('X2Unit',method..'Tooltip',who,i)
            local d,e=read('X2Unit',method,who,i)
            t=type(t)=='table' and t or {}
            e=type(e)=='table' and e or {}
            row.items[i]={name=scalar(t.name or e.name),id=scalar(e.buff_id or e.buffId or e.id or t.buffType),
                stack=scalar(t.stack or e.stack),path=scalar(e.path),tooltip=a,detail=d}
            local item=row.items[i]
            members[#members+1]=json({name=item.name,id=item.id,stack=item.stack,tooltip=a,detail=d})
            local key=effectKey(knownId(item.id),item.name)
            local tracked=active and key and active.effectStats[key]
            if tracked and type(item.stack)=='number' and item.stack>=0 then
                tracked.max_stack=math.max(tracked.max_stack or 0,item.stack)
            end
        end
    end
    table.sort(members)
    local signature=json({target_id=id,status=state,count=count,items=members})
    local fight=active and active.id
    local old=effects[key]
    if not old or old.fight~=fight or old.signature~=signature or
        clock-old.ms>=settings.effects_interval_seconds*1000 then
        effects[key]={signature=signature,fight=fight,ms=clock}
        row.fight=fight
        row.snapshot=snapshotId
        put(row)
    end
end
local function auras()
    for _,who in ipairs({'player','target'}) do
        for _,what in ipairs({'Buff','DeBuff'}) do
            local ok,err=pcall(observe,who,what)
            if not ok then
                put({kind='effects',unit=who,group=what,fight=active and active.id,status='error',error=scalar(err)})
            end
        end
    end
end
local dirtyAt
local profileJob, requestedProfile
local gearCache, profileGear, profileComplete, publishedProfile={},nil,nil,nil
local loadout, equipmentRevision=nil,0
local equipmentSet,equipmentPending
local gearDetails,progressBySlot={},{}
local enchant={open=false,attempts={},pending={},nextResult=0}
local catalogHash, changed, learning=nil, {}, {}
local function emitChanged(key,row)
    local signature=json(row)
    if changed[key]==signature then return end
    changed[key]=signature
    row.snapshot=snapshotId
    put(row)
end
local function scheduledRead(object,method,...)
    return onUpdateCall(rawRead,object,method,...)
end
local function equipmentProgress(slot,details,old)
    if not old or old.item_type~=details.item_type or not old.progress or not details.progress then return end
    local delta={}
    for _,field in ipairs({'percent','minExp','minSectionExp'}) do
        local before,after=old.progress[field],details.progress[field]
        if before and after and before~=after then delta[field]=after-before end
    end
    if next(delta) then
        put({kind='synthesis_progress',snapshot=snapshotId,previous_snapshot=old.snapshot,slot=slot,
            item_type=details.item_type,name=details.name,before=old.progress,after=details.progress,delta=delta})
    end
end
local function socketRows(slot,sockets)
    if type(sockets)~='table' then return end
    for _,entry in ipairs(indexedIds(sockets.socketItem)) do
        local st,item=scheduledRead('X2Item','GetItemInfoByType',entry.id)
        local name=type(item)=='table' and item.name or item
        put({kind='socket_item',snapshot=snapshotId,slot=slot,socket_index=entry.index,item_type=entry.id,
            maxSocket=scalar(sockets.maxSocket),name=type(name)=='string' and utf8Prefix(name,256) or nil,status=st})
    end
end
local skillFields={name='name',ability_name='abilityName',learn_level='learnLevel',next_learn_level='nextLearnLevel',
    level_step='levelStep',skill_points='skillPoints',upgrade_cost='upgradeCost',mana_cost='manaCost',
    cooldown_ms='cooldownTime',cast_ms='castingTime',min_range='minRange',max_range='maxRange',
    harmful='isHarmful',helpful='isHelpful'}
local function scanSkills(player)
    local catalog,skillInfo={},{}
    local function info(id)
        if not skillInfo[id] then
            local st,value=scheduledRead('X2Skill','Info',id)
            if st=='ok' and type(value)~='table' then st='unexpected_type' end
            skillInfo[id]={status=st,value=type(value)=='table' and value or {}}
        end
        return skillInfo[id].status,skillInfo[id].value
    end
    for _,branch in ipairs({1,3,5}) do
        local st,list=scheduledRead('X2Ability','GetAbilityActiveSkills',branch)
        local entries=indexedIds(list)
        if #entries==0 then
            if st=='ok' then st=type(list)=='table' and next(list)==nil and 'empty' or 'unexpected_type' end
            catalog[#catalog+1]={kind='skill_catalog',branch_type=branch,status=st}
        else
            local branchStatus,branchActive=scheduledRead('X2Ability','IsActiveAbility',branch)
            if type(branchActive)~='boolean' then branchActive=nil end
            for _,entry in ipairs(entries) do
                local id=entry.id
                local state,value=info(id)
                local row={kind='skill_catalog',branch_type=branch,index=entry.index,id=id,status=state}
                for field,source in pairs(skillFields) do
                    local v=value[source]
                    if field=='name' or field=='ability_name' then
                        row[field]=utf8Prefix(v,256)
                    elseif type(v)=='number' or type(v)=='boolean' then
                        row[field]=scalar(v)
                    end
                end
                row.description=utf8Prefix(value.description,512)
                catalog[#catalog+1]=row
                local tooltipStatus,tooltip=scheduledRead('X2Skill','GetSkillTooltip',id,0)
                local learned
                if type(tooltip)=='table' and type(tooltip.isLearned)=='boolean' then learned=tooltip.isLearned end
                emitChanged('state:'..branch..':'..id,{kind='skill_state',branch_type=branch,id=id,
                    status=learned==nil and 'unknown' or 'ok',learned=learned,tooltip_status=tooltipStatus,
                    branch_status=branchStatus,branch_active=branchActive,
                    skill_learned_events=learning.SKILL_LEARNED,heir_skill_learn_events=learning.HEIR_SKILL_LEARN})
                local synergyStatus,links=scheduledRead('X2Ability','GetSynergySkills',id,true)
                local linked=indexedIds(links)
                if synergyStatus=='ok' and (type(links)~='table' or (#linked==0 and next(links)~=nil)) then
                    synergyStatus='unexpected_type'
                end
                local rows={}
                for i,link in ipairs(linked) do
                    local nameStatus,detail=info(link.id)
                    rows[i]={index=link.index,id=link.id,name=utf8Prefix(detail.name,128),status=nameStatus}
                end
                local signature=json({status=synergyStatus,items=rows})
                local key='synergy:'..branch..':'..id
                if changed[key]~=signature then
                    for first=1,math.max(#rows,1),12 do
                        coroutine.yield()
                        local chunk={}
                        for i=first,math.min(first+11,#rows) do chunk[#chunk+1]=rows[i] end
                        put({kind='synergy_map',snapshot=snapshotId,branch_type=branch,id=id,status=synergyStatus,
                            empty=synergyStatus=='ok' and #rows==0 or nil,items=chunk,part=math.floor((first-1)/12)+1,
                            parts=math.max(1,math.ceil(#rows/12))})
                    end
                    changed[key]=signature
                end
            end
        end
    end
    local signature=json(catalog)
    local index={player=player,names={},cooldown={}}
    for _,row in ipairs(catalog) do
        nameId(index.names,row.name,row.id)
        if row.id and type(row.cooldown_ms)=='number' and row.cooldown_ms>=0 then
            index.cooldown[row.id]=row.cooldown_ms
        end
    end
    skillIndex=index
    if catalogHash~=signature then
        local digest=hash(signature)
        for _,row in ipairs(catalog) do
            if catalogHash then row.kind='skill_catalog_update' end
            row.snapshot,row.catalog_hash=snapshotId,digest
            put(row)
        end
        catalogHash=signature
    end
end
local function scanHotkeys()
    local settings=manual
    for _,spec in ipairs({{'GetOptionBinding','hotkey_action'},{'GetOptionBindingButton','hotkey_button'}}) do
        local method,field=spec[1],spec[2]
        local name=settings[field]
        if not name then
            local st=lookup('X2Hotkey',method)
            emitChanged(method,{kind='hotkey_binding',method=method,status=st=='ok' and 'no_selection' or st})
        else
            for index=1,2 do
                local st,v,second
                if field=='hotkey_action' then
                    st,v,second=scheduledRead('X2Hotkey',method,name,index,tonumber(settings.hotkey_option),tonumber(settings.hotkey_arg))
                else
                    st,v,second=scheduledRead('X2Hotkey',method,name,index)
                end
                if type(v)=='string' then v=utf8Prefix(v,512) end
                if type(second)=='string' then second=utf8Prefix(second,512) end
                emitChanged(method..index,{kind='hotkey_binding',method=method,binding_name=name,index=index,
                    option=field=='hotkey_action' and tonumber(settings.hotkey_option) or nil,
                    arg=field=='hotkey_action' and tonumber(settings.hotkey_arg) or nil,
                    status=st,value=scalar(v),second_return=scalar(second)})
            end
            changed[method]=nil
        end
        if not name then changed[method..1],changed[method..2]=nil,nil end
    end
end
local function snapshot(s,why)
    dirtyAt=nil
    local revision=equipmentRevision
    local enchantRevision=enchant.revision
    snapshotId=snapshotId+1
    if snapshotPlayer~=s.player then
        if snapshotPlayer then learning={} end
        gearCache,changed={}, {}
        profileGear,profileComplete,publishedProfile,loadout,equipmentSet=nil,nil,nil,nil,nil
        gearDetails,progressBySlot={},{}
    end
    snapshotPlayer=s.player
    local unavailable={}
    for _,method in ipairs(unitUnavailable) do
        if onUpdateCall(lookup,'X2Unit',method)=='no_method' then unavailable[method]='no_method' end
    end
    local function field(obj,name,...)
        local st,v,cut=onUpdateCall(read,obj,name,...)
        put({kind='field',snapshot=snapshotId,method=name,status=st,value=v,limited=cut})
    end
    field('X2Unit','UnitLevel','player')
    field('X2Unit','UnitGearScore','player',false)
    field('X2Unit','UnitHealthInfo','player')
    field('X2Unit','UnitManaInfo','player')
    -- 0.3.1: confirmed by the 0.3.0 audit. UnitInfo = final stats (attack, crit, penetration, block...),
    -- UnitModifierInfo = raw modifiers, GetActiveAbility = specialization levels.
    field('X2Unit','UnitInfo','player')
    field('X2Unit','UnitModifierInfo','player')
    field('X2Ability','GetAllMyActabilityInfos')
    field('X2Unit','GetTargetAbilityTemplates','player')
    field('X2Ability','GetActiveAbility')
    field('X2Player','PlayerInCombat')
    local labels={}
    for k,v in pairs(slots) do if type(v)=='number' then labels[v]=k end end
    local gearState,evolving,nextGear,identity={},{},{},{}
    local mainSlot,offSlot=slots.MAINHAND or 16,slots.OFFHAND or 17
    local readable,unknown=0,0
    local function gear(i)
        local st,id=scheduledRead('X2Equipment','GetEquippedItemType',i)
        local ts,raw=scheduledRead('X2Equipment','GetEquippedItemTooltipInfo',i,false)
        local budget={left=150}
        local t=compact(raw,budget,0)
        local tooltip=type(raw)=='table' and raw or {}
        local evolve=type(tooltip.evolvingInfo)=='table' and tooltip.evolvingInfo or nil
        local sockets=type(tooltip.socketInfo)=='table' and tooltip.socketInfo or nil
        local attempts=evolve and scalar(evolve.evolveChance)
        local equipped=st=='ok' and type(id)=='number' and id>0
        local signature=json({item_type=scalar(id),id_status=st,status=ts,tooltip=t,replace_attempts=attempts,
            sockets=sockets and indexedIds(sockets.socketItem),maxSocket=sockets and scalar(sockets.maxSocket)})
        local tooltipHash=t and hash(json(t)) or nil
        local old=gearCache[i]
        if not old or old.signature~=signature then
            local row={kind='gear',snapshot=snapshotId,slot=i,label=labels[i],id_status=st,item_type=scalar(id),
                equipped=equipped,status=ts,tooltip=t,tooltip_hash=tooltipHash,limited=budget.cut,
                replace_attempts=attempts,maxSocket=sockets and scalar(sockets.maxSocket)}
            if #json(row)>11000 then row.tooltip=compact(raw,{left=3},0); row.limited=true end
            put(row)
            socketRows(i,sockets)
            old={signature=signature,snapshot=snapshotId}
            gearCache[i]=old
        end
        gearState[i]={label=labels[i],item_type=scalar(id),equipped=equipped,id_status=st,
            tooltip_hash=tooltipHash,gear_snapshot=old.snapshot}
        local itemType=knownId(id) or knownId(tooltip.itemType)
        local gsTotal=type(tooltip.gearScore)=='table' and tonumber(tooltip.gearScore.total) or nil
        local maxGrade=tooltip.isMaxEvolvingGrade
        if maxGrade==nil and evolve then maxGrade=evolve.isMaxEvolvingGrade end
        local details={snapshot=snapshotId,item_type=itemType,name=utf8Prefix(tooltip.name,128),gs=gsTotal}
        if evolve then
            details.progress={percent=tonumber(evolve.percent),minExp=tonumber(evolve.minExp),
                minSectionExp=tonumber(evolve.minSectionExp)}
        end
        local grade=scalar(tooltip.grade or tooltip.itemGrade)
        if itemType then
            readable=readable+1
            if ts~='ok' or type(raw)~='table' then unknown=unknown+1 end
            identity[i]={item_type=itemType,gs=gsTotal,grade=grade,element=scalar(tooltip.element),
                element_level=scalar(tooltip.elementLevel),replace_attempts=attempts,progress=details.progress,
                max_evolving_grade=scalar(maxGrade),gems=compact(tooltip.gemInfo,{left=32},0),
                sockets=sockets and indexedIds(sockets.socketItem)}
        elseif st=='ok' and id==0 then
            readable=readable+1
            identity[i]='empty'
        else unknown=unknown+1 end
        gearState[i].gs=gsTotal or jsonNull
        gearState[i].grade=grade
        gearState[i].replace_attempts=attempts
        if itemType then nextGear[i]=details end
        emitChanged('gs_by_slot:'..i,{kind='gs_by_slot',slot=i,item_type=itemType,gs=gsTotal,
            grade=grade,isMaxEvolvingGrade=scalar(maxGrade),replace_attempts=attempts,
            status=gsTotal~=nil and 'ok' or (itemType and (ts=='ok' and 'unknown' or ts) or (id==0 and 'empty' or st))})
        if evolve then
            local data=compact(evolve,{left=150},0)
            local row={kind='evolving',snapshot=snapshotId,slot=i,item_type=scalar(id),
                evolvingInfo=data,replace_attempts=attempts}
            if #json(row)>11000 then row.evolvingInfo=compact(evolve,{left=3},0); row.limited=true end
            evolving[#evolving+1]=row
        end
        if i==mainSlot or i==offSlot then
            gearState[i].evolving_status=evolve and 'ok' or (ts=='ok' and 'unavailable' or ts)
        end
    end
    if X2Equipment then
        for i=1,19 do gear(i) end
        for i in pairs(labels) do if i<1 or i>19 then gear(i) end end
    else
        put({kind='gear',snapshot=snapshotId,status='no_api'})
    end
    local gs=onUpdateCall(unit,'UnitGearScore','player',false)
    if revision~=equipmentRevision or enchantRevision~=enchant.revision then
        dirtyAt=dirtyAt or clock
        put({kind='equipment',snapshot=snapshotId,equipment_hash=jsonNull,status='superseded',
            reason='equipment_changed_during_scan'})
        return
    end
    local current=not enchant.open
    if current then
        for i,details in pairs(nextGear) do
            equipmentProgress(i,details,progressBySlot[i])
            if details.progress and next(details.progress) then
                progressBySlot[i]=details
            elseif progressBySlot[i] and progressBySlot[i].item_type~=details.item_type then
                progressBySlot[i]=nil
            end
        end
        for i,item in pairs(gearState) do
            if item.id_status=='ok' and item.item_type==0 then progressBySlot[i]=nil end
        end
        gearDetails=nextGear
    end
    local main,off=gearState[mainSlot],gearState[offSlot]
    profileComplete=main and off and main.equipped and off.equipped and main.tooltip_hash~=nil and off.tooltip_hash~=nil or false
    profileGear=gearState
    publishedProfile=snapshotId
    local pieces,complete={},next(gearState)~=nil
    for slot,item in pairs(gearState) do
        if item.tooltip_hash then
            pieces[slot]={tooltip_hash=item.tooltip_hash,item_type=item.item_type}
        elseif item.id_status=='ok' and item.item_type==0 then
            pieces[slot]='empty'
        else
            complete=false
        end
    end
    loadout=nil
    if complete and gs and gs>=0 and current then
        local signature=json({gs=gs,slots=pieces})
        loadout={player=s.player,gs=gs,hash=hash(signature)..hash(signature:reverse())}
    end
    local equipmentHash
    if readable>0 then
        local signature=json({gs=gs,slots=identity})
        equipmentHash=hash(signature)..hash(signature:reverse())
    end
    local equipmentStatus=not equipmentHash and 'unavailable' or ((unknown>0 or not gs) and 'partial' or 'ok')
    local equipmentReason=equipmentStatus=='unavailable' and 'no_readable_slots' or
        (unknown>0 and 'unreadable_slots' or (not gs and 'gear_score_unavailable' or nil))
    equipmentSet=equipmentHash and {player=s.player,revision=revision,hash=equipmentHash,gs=gs,status=equipmentStatus} or nil
    equipmentPending=false
    if why=='profile_changed' and not profileComplete then why='profile_changed_incomplete' end
    put({kind='profile',snapshot=snapshotId,reason=why,state=s,callbacks=callbacks,gear=gearState,gear_complete=profileComplete,
        gs=gs,hp=s.hp,max_hp=s.max_hp,unavailable=unavailable,awakening_open=enchant.open,
        equipment_hash=equipmentHash or jsonNull})
    put({kind='equipment',snapshot=snapshotId,player=s.player,reason=equipmentReason,trigger=why,
        equipment_hash=equipmentHash or jsonNull,status=equipmentStatus,revision=revision,gs=gs or jsonNull,
        unreadable_slots=unknown,gear=gearState,awakening_open=enchant.open})
    for _,row in ipairs(evolving) do row.equipment_hash=equipmentHash or jsonNull; put(row) end
    for _,who in ipairs({'player','target'}) do
        for _,what in ipairs({'Buff','DeBuff'}) do
            onUpdateCall(observe,who,what)
        end
    end
    put({kind='profile_end',snapshot=snapshotId,loss=lost+oversize})
    scanSkills(s.player)
    scanHotkeys()
end
local function scan(s,why)
    profileJob={player=s.player,thread=coroutine.create(function() snapshot(s,why) end)}
end
local manualFile='ArcheRage_CombatAnalyst.settings'
local manualFields={'scenario','material_source','awakening_slot','heir_level','epherund','branch_points','labor','gold','hotkey_action','hotkey_button','hotkey_option','hotkey_arg'}
local settingRanges={report_max_fights={1,500},report_max_bytes={16384,BRIDGE_MAX_BYTES},effects_interval_seconds={1,3600}}
local function manualText(values)
    local lines={}
    for _,field in ipairs(manualFields) do lines[#lines+1]=field..'='..(values[field] or '') end
    for _,field in ipairs({'report_max_fights','report_max_bytes','effects_interval_seconds'}) do
        lines[#lines+1]=field..'='..settings[field]
    end
    return table.concat(lines,'\n')..'\n'
end
local function applyManual(text,source)
    local values={}
    for line in text:gmatch('[^\r\n]+') do
        local field,value=line:match('^%s*([%w_]+)%s*=%s*(.-)%s*$')
        if field and value~='' then values[field]=utf8Prefix(value,128) end
    end
    local storage='file'
    for field,range in pairs(settingRanges) do
        local value=tonumber(values[field])
        if value and value==math.floor(value) and value>=range[1] and value<=range[2] then
            settings[field]=value
        elseif values[field] then
            put({kind='manual',field=field,value=values[field],source=source,status='invalid_setting',error='out_of_range'})
        end
    end
    trimHistory()
    if source=='ui' then
        local saved=safe(function()
            local f=io.open(manualFile,'w')
            if not f then return false end
            local written=f:write(manualText(values))
            local closed=f:close()
            return written and closed
        end)
        if not saved then storage='session' end
    end
    local nextValues={}
    for _,field in ipairs(manualFields) do
        local value=values[field]
        nextValues[field]=value
        if value~=manual[field] then
            put({kind='manual',field=field,value=value,source=source,storage=storage,status=value and 'ok' or 'cleared'})
        end
    end
    manual=nextValues
    return storage
end
local knownMaterials={
    [45729]={'hiram_awakening_scroll','hiram_scroll',true},
    [45732]={'hiram_restoration_scroll','hiram_scroll',true},
    [45908]={'warlock_scroll','warlock_scroll',true},
    [47052]={'sealed_light_essence','sealed_essence'},
    [46023]={'sealed_light_essence','sealed_essence'},
    [47674]={'sealed_essence','sealed_essence'},
    [47074]={'sealed_devotion_essence','sealed_essence'},
}
local function lowerRussian(text)
    return text:gsub('[A-Z]',string.lower):gsub('([\208\209])([\128-\191])',function(a,b)
        local lead,byte=a:byte(),b:byte()
        if lead==208 and byte==129 then return string.char(209,145) end
        if lead==208 and byte>=144 and byte<=159 then return string.char(208,byte+32) end
        if lead==208 and byte>=160 and byte<=175 then return string.char(209,byte-32) end
        return a..b
    end)
end
local function materialGroup(id,name)
    local known=knownMaterials[id]
    if known then return known[1],known[2],known[3],'item_type' end
    local text=lowerRussian(name or '')
    local function has(word) return text:find(word,1,true)~=nil end
    local legacy
    if has('свиток') and has('чернокнижник') then legacy='warlock_scroll'
    elseif has('свиток') and has('рамиан') then legacy='hiram_scroll'
    elseif has('запечатан') and has('эссенци') then legacy='sealed_essence' end
    if has('зачарован') and has('свиток') then
        return 'enchanted_scroll',legacy,true,'name'
    elseif has('эссенци') and not has('запечатан') then
        return 'unsealed_essence',legacy,false,'name'
    elseif has('эфен') and has('куб') then
        if has('бронник') then return 'efen_armor_cube',legacy,false,'name' end
        if has('оружейник') then return 'efen_weapon_cube',legacy,false,'name' end
    elseif has('гравиров') then
        return 'engraving',legacy,false,'name'
    end
    return 'other',legacy,legacy=='hiram_scroll' or legacy=='warlock_scroll','unclassified'
end
local bag={revision=0}
local bagReasons={'awakening_result','awakening_enter','awakening_leave','manual','audit','bag_update','automatic'}
local function requestBag(reason,delay)
    local request=bag.request or {reasons={},due=0}
    request.reasons[reason]=true
    request.due=math.max(request.due,clock+(delay or 0))
    bag.request=request
    return request
end
local function recordBagUpdate()
    bag.revision=bag.revision+1
    local request=requestBag('bag_update',200)
    if request.updates then
        request.mixed=request.mixed or request.source~=manual.material_source
        request.updates=request.updates+1
    else
        request.source,request.firstUpdate,request.updates=manual.material_source,clock,1
    end
    request.lastUpdate=clock
end
local function restoreBagRequest(old)
    local new=bag.request
    if not new then bag.request=old; return end
    for reason in pairs(old.reasons) do new.reasons[reason]=true end
    if old.updates and new.updates then
        new.mixed=new.mixed or old.mixed or new.source~=old.source
        new.updates=new.updates+old.updates
        new.firstUpdate=old.firstUpdate
    elseif old.updates then
        new.source,new.firstUpdate,new.lastUpdate,new.updates,new.mixed=
            old.source,old.firstUpdate,old.lastUpdate,old.updates,old.mixed
    end
end
local function bagCount(value,limit)
    local n=tonumber(value)
    if n and n>=0 and n<=limit and n==math.floor(n) then return n end
end
local function readBag()
    local capStatus,value=scheduledRead('X2Bag','Capacity')
    local cap=bagCount(value,500)
    local result={status=capStatus,slots=cap,items={},errors=0,unknown=0,occupied=0}
    if capStatus~='ok' then return result end
    if not cap or cap==0 then result.status='unexpected_capacity'; return result end
    local countStatus,count=scheduledRead('X2Bag','CountItems')
    count=bagCount(count,cap)
    local function scan()
        local snapshot={slots=cap,items={},occupied=0,errors=0,unknown=0}
        for i=1,cap do
            local status,info=scheduledRead('X2Bag','GetBagItemInfo',1,i)
            if status=='no_api' or status=='no_method' then snapshot.status=status; return snapshot end
            if status=='ok' and type(info)=='table' and tonumber(info.itemType)==0 then
                -- Some clients return an empty slot table.
            elseif status=='ok' and type(info)=='table' then
                snapshot.occupied=snapshot.occupied+1
                local id=knownId(tonumber(info.itemType))
                local qty=bagCount(info.stackCount,2147483647)
                if not qty or qty==0 then qty=bagCount(info.stack,2147483647) end
                if id and (not qty or qty==0) then
                    local state,stack=scheduledRead('X2Bag','ItemStack',i)
                    if state=='ok' then qty=bagCount(stack,2147483647) end
                end
                if id and qty and qty>0 then
                    local item=snapshot.items[id]
                    if not item then
                        local name=utf8Prefix(info.name,128)
                        local group,legacy,scroll,classified=materialGroup(id,name)
                        item={item_type=id,name=name,group=group,legacy_group=legacy,group_key=group..':'..id,
                            classification=classified,awakening_scroll=scroll or nil,count=0}
                        snapshot.items[id]=item
                    end
                    item.count=item.count+qty
                else
                    snapshot.unknown=snapshot.unknown+1
                end
            elseif status~='nil' then
                snapshot.errors=snapshot.errors+1
            end
        end
        return snapshot
    end
    result=scan()
    if result.status then return result end
    local endStatus,endCount=scheduledRead('X2Bag','CountItems')
    endCount=bagCount(endCount,cap)
    result.count_status=countStatus~='ok' and countStatus or endStatus
    result.status=(count~=nil and endCount==count and result.occupied==count and
        result.errors==0 and result.unknown==0) and 'ok' or 'partial'
    if result.errors>0 then result.items_reason='item_read_error'
    elseif result.unknown>0 then result.items_reason='unknown_item_or_stack'
    elseif count==nil or endCount==nil then result.items_reason='bag_count_unavailable'
    elseif endCount~=count then result.items_reason='bag_count_changed_during_scan'
    elseif result.occupied~=count then result.items_reason='occupied_count_mismatch' end
    return result
end
local function materialChanges(before,after,scrollsOnly)
    local ids,found={},{}
    for id in pairs(before) do ids[#ids+1]=id; found[id]=true end
    for id in pairs(after) do if not found[id] then ids[#ids+1]=id end end
    table.sort(ids)
    local changes={}
    for _,id in ipairs(ids) do
        local first,last=before[id],after[id]
        local item=last or first
        local old,new=first and first.count or 0,last and last.count or 0
        if old~=new and (not scrollsOnly or item.awakening_scroll) then
            changes[#changes+1]={item_type=id,name=item.name,group=item.group,group_key=item.group_key,
                before=old,after=new,delta=new-old}
        end
    end
    return changes
end
local function putMaterialLog(request,snapshot,row)
    row.kind='material_log'
    row.source=not request.mixed and request.source or jsonNull
    row.source_status=request.mixed and 'mixed' or (request.source and 'ok' or 'unset')
    row.first_bag_update_ms=math.floor(request.firstUpdate)
    row.bag_update_ms=math.floor(request.lastUpdate)
    row.bag_updates=request.updates
    row.material_snapshot=snapshot
    put(row)
end
local function publishMaterials(job,current)
    local request,previous=job.request,bag.baseline
    local reasons={}
    for _,reason in ipairs(bagReasons) do
        if request.reasons[reason] then reasons[#reasons+1]=reason end
    end
    local totals,ids={},{}
    for id,item in pairs(current.items) do
        ids[#ids+1]=id
        if item.legacy_group then totals[item.legacy_group]=(totals[item.legacy_group] or 0)+item.count end
    end
    table.sort(ids)
    local complete=current.status=='ok'
    local changes=complete and previous and materialChanges(previous.items,current.items) or nil
    if complete then
        current.revision=job.revision
        current.observed_ms=math.floor(clock)
        bag.baseline=current
    end
    local full=reasons[1]~='bag_update' or not previous or bag.needsFull
    local itemsComplete=full and complete
    if full or not complete or (changes and #changes>0) then
        bag.needsFull=not itemsComplete
        current.snapshot=put({kind='materials',reason=reasons[1],reasons=setmetatable(reasons,jsonArray),
            awakening_open=job.awakeningOpen,status=current.status,slots=current.slots,occupied=current.occupied,
            errors=current.errors,unknown=current.unknown,totals=totals,counts_complete=complete,count_status=current.count_status,
            items_complete=itemsComplete,items_expected=full and #ids or nil,
            items_reason=not itemsComplete and (current.items_reason or (complete and 'delta_only' or current.status)) or nil,
            previous_material_snapshot=previous and previous.snapshot})
        if current.snapshot then
            for index,id in ipairs(ids) do
                local item=current.items[id]
                local old=previous and previous.items[id]
                if full or not old or old.count~=item.count or old.name~=item.name then
                    local row={kind='material_item',reason=reasons[1],material_snapshot=current.snapshot}
                    for field,value in pairs(item) do row[field]=value end
                    put(row)
                end
                if index%4==0 then coroutine.yield() end
            end
        end
    elseif complete and previous then
        current.snapshot=previous.snapshot
    end
    if request.updates then
        if not changes then
            putMaterialLog(request,current.snapshot,{status=complete and 'baseline_missing' or current.status})
        else
            for i,row in ipairs(changes) do
                row.status='ok'
                putMaterialLog(request,current.snapshot,row)
                if i%4==0 then coroutine.yield() end
            end
        end
    end
    job.ledgerDone=true
end
local function enchantArgs(...)
    local raw,n={},select('#',...)
    local limited=n>16
    for i=1,math.min(n,16) do
        local value=select(i,...)
        if type(value)=='string' then
            raw[tostring(i)]=utf8Prefix(value,48)
            limited=limited or raw[tostring(i)]~=value
        else
            raw[tostring(i)]=scalar(value)
            if value~=nil and type(value)~='number' and type(value)~='boolean' then limited=true end
        end
    end
    return raw,n,limited
end
local function awakeningRow(attempt)
    return {kind='awakening_attempt',result_index=attempt.index,observed_ms=attempt.ms,raw=attempt.raw,
        argc=attempt.argc,raw_limited=attempt.limited or nil,interpreted=false,result_status='unknown',
        result=jsonNull,awakening_open=attempt.window~=nil,source=attempt.source or jsonNull,
        mode_raw=attempt.mode,gs_before=attempt.gsBefore,gs_at_result=attempt.gs}
end
local function awakeningSlot(attempt)
    local slot=attempt.slot
    local before=attempt.gear
    if slot then return slot,'manual' end
    local candidate
    local revision=equipmentRevision
    for i,item in pairs(before) do
        local status,id=scheduledRead('X2Equipment','GetEquippedItemType',i)
        if status=='ok' and type(id)=='number' and id~=item.item_type then
            if candidate then return nil,'ambiguous' end
            candidate=i
        end
    end
    if revision~=equipmentRevision then return nil,'equipment_changed' end
    if candidate then return candidate,'candidate' end
    return nil,'unknown'
end
local function finishAwakening(attempt,current,gsAfter,openAfter,coalesced)
    local row=awakeningRow(attempt)
    row.status='uninterpreted'
    row.gs_after=gsAfter
    row.awakening_open_after=openAfter
    row.material_snapshot=current.snapshot
    local slot,state=awakeningSlot(attempt)
    row.slot,row.item_status=slot,state
    if slot then
        local before=attempt.gear[slot]
        local st,after=scheduledRead('X2Equipment','GetEquippedItemTooltipInfo',slot,false)
        after=type(after)=='table' and after or {}
        row.item_type=before and before.item_type or knownId(after.itemType)
        row.name=before and before.name or utf8Prefix(after.name,128)
        row.slot_gs_before=before and before.gs
        row.slot_gs_after=type(after.gearScore)=='table' and tonumber(after.gearScore.total) or nil
        row.item_read_status=st
        if row.item_type then
            local key=attempt.player..':'..slot..':'..row.item_type
            enchant.attempts[key]=(enchant.attempts[key] or 0)+1
            row.attempt_number=enchant.attempts[key]
        end
    end
    local deltas
    if coalesced then row.scroll_status='coalesced'
    elseif not attempt.bagBefore then row.scroll_status='baseline_missing'
    elseif current.status~='ok' then row.scroll_status=current.status
    else
        deltas=materialChanges(attempt.bagBefore.items,current.items,true)
        row.scroll_status='observed_delta'
        row.scroll_types_changed=#deltas
        if #deltas<=3 then row.scroll_changes=setmetatable(deltas,jsonArray) end
    end
    if #json(row)>10500 then
        row.mode_raw=nil
        row.mode_in_aux=true
    end
    if #json(row)>10500 then row.scroll_changes=nil end
    if put(row) then attempt.emitted=true end
    if deltas and not row.scroll_changes then
        for i,delta in ipairs(deltas) do
            delta.kind,delta.result_index='awakening_scroll_delta',attempt.index
            put(delta)
            if i%4==0 then coroutine.yield() end
        end
    end
end
local function enchantEvent(event,...)
    local raw,n,limited=enchantArgs(...)
    local player=unit('UnitName','player')
    local window=enchant.window
    if event=='ENTER_ENCHANT_ITEM_MODE' or event=='SWITCH_ENCHANT_ITEM_MODE' then
        enchant.revision=(enchant.revision or 0)+1
        if not window then
            local before=bag.player==player and bag.baseline
            window={player=player,gear=snapshotPlayer==player and gearDetails or {},gs=unit('UnitGearScore','player',false),
                revision=bag.revision,bagBefore=before and before.revision==bag.revision and before or nil}
            enchant.window=window
        end
        window.mode=raw
        enchant.open=true
        requestBag('awakening_enter',0)
    elseif event=='LEAVE_ENCHANT_ITEM_MODE' then
        enchant.revision=(enchant.revision or 0)+1
        enchant.open,enchant.window=false,nil
        dirtyAt=clock+250
        requestBag('awakening_leave',200)
    else
        enchant.nextResult=enchant.nextResult+1
        local slot=bagCount(manual.awakening_slot,500)
        if slot==0 then slot=nil end
        local attempt={index=enchant.nextResult,ms=math.floor(clock),player=player or '',raw=raw,argc=n,limited=limited,
            source=manual.material_source,window=window,mode=window and window.mode,
            gs=unit('UnitGearScore','player',false),gsBefore=window and window.gs,
            gear=window and window.gear or (snapshotPlayer==player and gearDetails or {}),
            slot=slot,bagBefore=window and window.bagBefore}
        if #enchant.pending>=32 then
            local row=awakeningRow(attempt)
            row.status='queue_limit'
            put(row)
        else
            enchant.pending[#enchant.pending+1]=attempt
        end
        if window then window.bagBefore=nil end
        bag.revision=bag.revision+1
        enchant.revision=(enchant.revision or 0)+1
        equipmentPending=true
        dirtyAt=clock+250
        requestBag('awakening_result',250)
    end
    put({kind='aux',event=event,fight=active and active.id,observed_ms=math.floor(clock),argc=n,args=raw,
        limited=limited or nil,awakening_open=enchant.open})
end
local function stopBag(status)
    if bag.request and bag.request.updates then putMaterialLog(bag.request,nil,{status=status}) end
    if bag.job and bag.job.request.updates and not bag.job.ledgerDone then
        putMaterialLog(bag.job.request,nil,{status=status})
    end
    for _,list in ipairs({enchant.pending,bag.job and bag.job.attempts or {}}) do
        for _,attempt in ipairs(list) do
            if not attempt.emitted then
                local row=awakeningRow(attempt)
                row.status=status
                put(row)
            end
        end
    end
    bag.player,bag.baseline,bag.job,bag.request=nil,nil,nil,nil
    bag.needsFull=nil
    enchant.window,enchant.open,enchant.pending=nil,false,{}
end
local function stepBag(player)
    if bag.player~=player then
        if bag.player then stopBag('character_changed') end
        bag.player=player
        if player then requestBag('automatic') end
    end
    if not player then return end
    if bag.job and not bag.job.frozen and bag.job.revision~=bag.revision then
        restoreBagRequest(bag.job.request)
        bag.job=nil
    end
    if not bag.job and bag.request and clock>=bag.request.due then
        local job={request=bag.request,revision=bag.revision,awakeningOpen=enchant.open}
        bag.job,bag.request=job,nil
        job.thread=coroutine.create(function()
            local current=readBag()
            job.frozen=true
            job.attempts,enchant.pending=enchant.pending,{}
            local window=enchant.window
            local gsAfter=#job.attempts>0 and onUpdateCall(unit,'UnitGearScore','player',false) or nil
            local openAfter=enchant.open
            if current.status=='ok' and window then
                local last=job.attempts[#job.attempts]
                if (last and last.window==window) or
                    (not window.bagBefore and window.revision==job.revision and job.request.reasons.awakening_enter) then
                    window.bagBefore=current
                    if gsAfter then window.gs=gsAfter end
                end
            end
            publishMaterials(job,current)
            for _,attempt in ipairs(job.attempts) do
                finishAwakening(attempt,current,gsAfter,openAfter,#job.attempts>1)
            end
        end)
    end
    if bag.job then
        local ok,done,err=advanceJob(bag.job)
        if not ok then
            bag.needsFull=true
            put({kind='materials',status='scan_failed',error=scalar(err) or 'bag_job_failed',
                items_complete=false,items_reason='scan_failed'})
            if bag.job.request.updates and not bag.job.ledgerDone then
                putMaterialLog(bag.job.request,nil,{status='scan_failed'})
            end
            for _,attempt in ipairs(bag.job.attempts or {}) do
                local row=awakeningRow(attempt)
                row.status='scan_failed'
                put(row)
            end
        end
        if done then bag.job=nil end
    end
end
-- Quest IDs observed in the 0.3.3 client audit.
local knownQuests={11196,8000154,8000214,8000215,9000388,9000389,9009,9077,9115,9173,9174,9175,9176,
    9178,9179,9180,9181,9182,9183,9185,9186,9187,9188,9189,9190,9191,9192,9193,9194,9195,9212,9213,9235}
local function auditQuests(run)
    local st,count=scheduledRead('X2Quest','GetActiveQuestListCount')
    if st=='no_api' then
        put({kind='api_audit',stage='quest',run=run,status=st})
        return
    end
    local known,seen,ids={},{},{}
    for _,id in ipairs(knownQuests) do
        known[id],seen[id]=true,true
        ids[#ids+1]=id
    end
    for i=1,math.min(bagCount(count,2147483647) or 0,128) do
        local _,id=scheduledRead('X2Quest','GetActiveQuestType',i)
        if knownId(id) and not seen[id] then
            seen[id]=true
            ids[#ids+1]=id
        end
    end
    for _,id in ipairs(ids) do
        local titleStatus,title=scheduledRead('X2Quest','GetQuestContextMainTitle',id)
        local _,category=scheduledRead('X2Quest','GetQuestCategoryNameByQuestType',id)
        local region=lowerRussian((type(title)=='string' and title or '')..' '..(type(category)=='string' and category or ''))
        if known[id] or region:find('ирами',1,true) or region:find('рамия',1,true) then
            local completedStatus,completed=scheduledRead('X2Quest','IsCompleted',id)
            local todayStatus,today=scheduledRead('X2Quest','IsTodayQuest',id)
            local rewardStatus,rewards=scheduledRead('X2Quest','GetQuestContextRewardItemAllCount',id)
            rewards=bagCount(rewards,2147483647)
            if rewardStatus=='ok' and rewards==nil then rewardStatus='unexpected_type' end
            put({kind='quest',run=run,quest_id=id,title=utf8Prefix(title,256),title_status=titleStatus,
                category=utf8Prefix(category,128),completed=scalar(completed),completed_status=completedStatus,
                today=scalar(today),today_status=todayStatus,reward_status=rewardStatus,selectable_status='unavailable'})
            for index=1,math.min(rewards or 0,32) do
                local nameStatus,name=scheduledRead('X2Quest','GetQuestContextRewardItemName',id,index)
                local countStatus,amount=scheduledRead('X2Quest','GetQuestContextRewardItemCount',id,index)
                put({kind='quest_reward',run=run,quest_id=id,index=index,selectable=false,limited=rewards>32,
                    name=utf8Prefix(name,256),name_status=nameStatus,count=scalar(amount),count_status=countStatus})
            end
        end
    end
end
local function skill(id,name)
    if type(id)~='number' or id<=0 or id~=math.floor(id) or id>2147483647 or seenSkills[id] or skillCount>=64 then return end
    seenSkills[id]=true; skillCount=skillCount+1
    local st,v,cut=read('X2Skill','Info',id)
    local ok,cd=read('X2Skill','GetCooldown',id,true)
    put({kind='observed_skill',fight=active.id,id=id,name=scalar(name),status=st,info=v,limited=cut,
        cooldown_status=ok,cooldown_first_return=cd})
end

local MAX_CASTS, MAX_GROUPS, MAX_TARGETS = 200, 128, 128
local DEATH_WINDOW, DEATH_ENTRIES = 15000, 256
local precasts, precastLostAt={},nil
local function targetKey(dest)
    if (type(dest)=='string' or type(dest)=='number') and dest~='' and dest~=0 and dest~='0' then
        return tostring(dest)
    end
end
local function timeline(a,row)
    if a.traceCount==DEATH_ENTRIES then a.traceLostAt=a.trace[a.traceNext].at end
    row.at=clock
    a.trace[a.traceNext]=row
    a.traceNext=a.traceNext%DEATH_ENTRIES+1
    a.traceCount=math.min(DEATH_ENTRIES,a.traceCount+1)
end
local function deathReport(a,source)
    local rows,events={},0
    if a then
        local first=a.traceCount==DEATH_ENTRIES and a.traceNext or 1
        for offset=0,a.traceCount-1 do
            local row=a.trace[(first+offset-1)%DEATH_ENTRIES+1]
            if clock-row.at<=DEATH_WINDOW then
                row.ms=math.floor(row.at-a.begin)
                row.ago_ms=math.floor(clock-row.at)
                row.at=nil
                rows[#rows+1]=row
                if row.event~='sample' then events=events+1 end
            end
        end
    end
    local limited=a and a.traceLostAt and clock-a.traceLostAt<=DEATH_WINDOW or nil
    local parts=events>0 and math.ceil(#rows/4) or 0
    put({kind='death_report',fight=a and a.id,source=source,status=events>0 and 'ok' or 'insufficient',
        window_ms=DEATH_WINDOW,parts=parts,events=events,limited=limited})
    for first=1,parts*4,4 do
        local chunk={}
        for i=first,math.min(first+3,#rows) do chunk[#chunk+1]=rows[i] end
        put({kind='death_report',fight=a.id,source=source,status='ok',part=math.floor((first-1)/4)+1,
            parts=parts,entries=setmetatable(chunk,jsonArray)})
    end
end
local function targetDeath(a,s,source)
    local id=targetKey(s.target_id)
    local t=id and a.targets[id]
    if t and not t.kill and s.target_hp==0 and type(s.target_max_hp)=='number' and s.target_max_hp>0 then
        t.kill,t.killSource,t.killAt=math.floor(clock-a.begin),source,clock
    end
end
local function playerDead(s)
    return s.player and s.hp==0 and type(s.max_hp)=='number' and s.max_hp>0
end
local function damagePeaks(a,amount)
    local w=a.damageWindow
    -- Keep one bucket for all damage received within the same update.
    local last=w.rows[w.tail]
    if not last or last.ms~=clock then
        w.tail=w.tail+1
        last={ms=clock,amount=0}
        w.rows[w.tail]=last
    end
    last.amount=last.amount+amount
    w.sum1,w.sum3=w.sum1+amount,w.sum3+amount
    while w.rows[w.head1].ms<=clock-1000 do
        w.sum1=w.sum1-w.rows[w.head1].amount
        w.head1=w.head1+1
    end
    while w.rows[w.head3].ms<=clock-3000 do
        w.sum3=w.sum3-w.rows[w.head3].amount
        w.rows[w.head3]=nil
        w.head3=w.head3+1
    end
    w.peak1,w.peak3=math.max(w.peak1,w.sum1),math.max(w.peak3,w.sum3)
end
local incomingFields={BLOCK='block',PARRY='parry',DODGE='dodge',CRITICAL='critical',HIT='hit',MISS='miss'}
local function incomingResult(a,source,name,event,id,amount,result,mode)
    local melee=event:sub(1,6)=='MELEE_'
    local groupKey=json({source=source,ability=name,melee=melee})
    source=utf8Prefix(source,128)
    name=utf8Prefix(name,128)
    local row=a.incomingGroups[groupKey]
    if not row then
        if a.incomingCount>=MAX_GROUPS then a.incomingLimited=true; return end
        row={source=source,ability=name,melee=melee,damage={},outcomes={}}
        a.incomingGroups[groupKey]=row
        a.incomingCount=a.incomingCount+1
    end
    if id then row.id=row.id==nil and id or (row.id==id and id or false) end
    local field=incomingFields[result] or 'unknown'
    row.outcomes[field]=(row.outcomes[field] or 0)+1
    if mode=='damage' and amount then
        local ms=math.floor(clock-a.begin)
        local r=row.damage[event]
        if not r then
            r={source=source,source_unknown=not source or source=='',ability=name,event=event,
                first_ms=ms,hits=0,damage=0,max_hit=0,max_hit_ms=ms}
            row.damage[event]=r
        end
        r.hits,r.damage,r.last_ms=r.hits+1,r.damage+amount,ms
        if amount>r.max_hit then r.max_hit,r.max_hit_ms=amount,ms end
    end
end
local function incomingSummaries(a)
    local result={}
    for _,row in pairs(a.incomingGroups) do
        local counts={kind='incoming_outcome',fight=a.id,source=row.source,source_unknown=not row.source or row.source=='',
            ability=row.melee and 'MELEE' or row.ability,ability_id=row.id or nil,
            block=0,parry=0,dodge=0,critical=0,hit=0,miss=0,unknown=0}
        for field,n in pairs(row.outcomes) do counts[field]=n end
        put(counts)
        for _,r in pairs(row.damage) do result[#result+1]=r end
    end
    table.sort(result,function(a,b)
        if a.max_hit~=b.max_hit then return a.max_hit>b.max_hit end
        if a.damage~=b.damage then return a.damage>b.damage end
        if a.first_ms~=b.first_ms then return a.first_ms<b.first_ms end
        if a.source~=b.source then return (a.source or '')<(b.source or '') end
        if a.ability~=b.ability then return (a.ability or '')<(b.ability or '') end
        return a.event<b.event
    end)
    local top={}
    for i,r in ipairs(result) do
        local detail={kind='incoming_summary',fight=a.id}
        for k,v in pairs(r) do detail[k]=v end
        put(detail)
        if i<=12 then top[i]=r end
    end
    while #json(top)>6500 do top[#top]=nil end
    return top,#result
end
local series,seriesOrder,seriesExcluded={}, {}, 0
local function addSeries(a,ttk,dps)
    if not a.loadoutHash or a.loadoutChanged then seriesExcluded=seriesExcluded+1; return end
    local key=json({scenario=a.scenario,loadout_hash=a.loadoutHash})
    local row=series[key]
    if not row then
        row={scenario=a.scenario,loadoutHash=a.loadoutHash,count=0,ttks={},ttkSum=0,dpsCount=0,dpsSum=0,
            crits=0,outcomes=0}
        series[key]=row
        seriesOrder[#seriesOrder+1]=row
    end
    row.count=row.count+1
    if ttk then
        row.ttks[#row.ttks+1]=ttk
        row.ttkSum=row.ttkSum+ttk
    end
    if a.min_hp then row.hp=math.min(row.hp or a.min_hp,a.min_hp) end
    if a.low then row.hpPct=math.min(row.hpPct or a.low,a.low) end
    if dps then row.dpsCount,row.dpsSum=row.dpsCount+1,row.dpsSum+dps end
    row.crits,row.outcomes=row.crits+a.outCrits,row.outcomes+a.outKnown
end
local function seriesSummary(reason)
    for _,row in ipairs(seriesOrder) do
        table.sort(row.ttks)
        local n=#row.ttks
        local median=n>0 and (row.ttks[math.floor((n+1)/2)]+row.ttks[math.ceil((n+1)/2)])/2 or nil
        put({kind='series_summary',reason=reason,status='ok',scenario=row.scenario or jsonNull,
            loadout_hash=row.loadoutHash,fights=row.count,ttk_count=n,avg_ttk_ms=n>0 and row.ttkSum/n or nil,
            median_ttk_ms=median,min_hp=row.hp,min_hp_pct=row.hpPct,crit_rate=row.outcomes>0 and row.crits/row.outcomes or nil,
            crit_outcomes_known=row.outcomes,avg_dps=row.dpsCount>0 and row.dpsSum/row.dpsCount or nil,
            dps_count=row.dpsCount,excluded_loadout_fights=seriesExcluded})
    end
    if #seriesOrder==0 then
        put({kind='series_summary',reason=reason,status='insufficient',fights=0,excluded_loadout_fights=seriesExcluded})
    end
end
local function abilityKey(id,name,melee)
    if melee then return 'melee' end
    if id then return 'id:'..id end
    return 'name:'..(name or '')
end
local function abilityStats(a,id,name,melee)
    local key=abilityKey(id,name,melee)
    local row=a.abilities[key]
    if not row then
        if #a.abilityOrder>=MAX_GROUPS then a.abilityLimited=true; return end
        row={key=key,id=id,name=name,melee=melee,casts=0,hits=0,damage=0,maxHit=0,crits=0,
            outcomes=0,misses=0,unknown=0,healOut=0,healIn=0,targets={},targetCount=0}
        a.abilities[key]=row
        a.abilityOrder[#a.abilityOrder+1]=row
    end
    if not row.name or row.name=='' then row.name=name end
    return row
end
local function addTarget(row,key)
    if key and not row.targets[key] then
        if row.targetCount>=MAX_TARGETS then row.targetsLimited=true; return end
        row.targets[key]=true
        row.targetCount=row.targetCount+1
    end
end
local function recordCast(a,ms,id,name)
    if a.events<=MAX_SKILL_INDEX_EVENTS then nameId(a.skillNames,name,id) end
    local row=abilityStats(a,id,name,false)
    if row then row.casts=row.casts+1 end
    if #a.casts>=MAX_CASTS then a.castsLimited=true; return end
    a.casts[#a.casts+1]={ms=math.floor(ms-a.begin),id=id,name=name}
end
local function recordAura(a,event,id,name,dest,target)
    local key=effectKey(id,name)
    if not key then return end
    local row=a.effectStats[key]
    if not row then
        if #a.effectOrder>=MAX_GROUPS then a.effectsLimited=true; return end
        row={id=id,name=name,applied=0,removed=0,uptime=0,completeIntervals=0,holders={},holderCount=0}
        a.effectStats[key]=row
        a.effectOrder[#a.effectOrder+1]=row
    end
    if not row.name then row.name=name end
    if event=='SPELL_AURA_APPLIED' then row.applied=row.applied+1 else row.removed=row.removed+1 end
    local holder=targetKey(dest)
    if not holder and target==a.player then holder='player' end
    if not holder then row.partial=true; return end
    if event=='SPELL_AURA_APPLIED' then
        if not row.holders[holder] then
            if row.holderCount>=MAX_TARGETS then row.partial=true; return end
            if row.holderCount==0 then row.since=clock end
            row.holders[holder]=true
            row.holderCount=row.holderCount+1
        end
    elseif row.holders[holder] then
        row.holders[holder]=nil
        row.holderCount=row.holderCount-1
        if row.holderCount==0 then
            row.uptime=row.uptime+clock-row.since
            row.completeIntervals=row.completeIntervals+1
        end
    else
        row.partial=true
    end
end
local function resolveId(a,id,name)
    if id then return id end
    if not name or name=='' then return end
    local fightId=a.skillNames[name]
    local catalogId=a.catalog and a.catalog.names[name]
    if fightId==false or catalogId==false or (fightId and catalogId and fightId~=catalogId) then return end
    return fightId or catalogId
end
local function combatSummaries(a)
    local grouped,order={},{}
    local resolved=0
    for _,row in ipairs(a.abilityOrder) do
        local id=resolveId(a,row.id,not row.melee and row.name or nil)
        if id and not row.id then resolved=resolved+row.unknown end
        local key=abilityKey(id,row.name,row.melee)
        local total=grouped[key]
        if not total then
            total={key=key,id=id,name=row.melee and 'MELEE' or row.name,casts=0,hits=0,damage=0,maxHit=0,
                crits=0,outcomes=0,misses=0,resolved=0,healOut=0,healIn=0,targets={},targetCount=0}
            grouped[key]=total
            order[#order+1]=total
        end
        if (row.id or not total.name) and row.name and not row.melee then total.name=row.name end
        for _,field in ipairs({'casts','hits','damage','crits','outcomes','misses','healOut','healIn'}) do
            total[field]=total[field]+row[field]
        end
        total.healSeen=total.healSeen or row.healSeen
        if id and not row.id then total.resolved=total.resolved+row.unknown end
        total.maxHit=math.max(total.maxHit,row.maxHit)
        for target in pairs(row.targets) do addTarget(total,target) end
        if row.targetsLimited then total.targetsLimited=true end
    end
    local chunk,lastByAbility={},{}
    local prior
    if #a.casts==0 then
        put({kind='cast_sequence',fight=a.id,first_index=1,entries=setmetatable({},jsonArray),count=0})
    end
    for i,cast in ipairs(a.casts) do
        local id=resolveId(a,cast.id,cast.name)
        local last=id and lastByAbility[id]
        chunk[#chunk+1]={ms=cast.ms,ability=utf8Prefix(cast.name,128),ability_id=id,
            gap_ms=prior and cast.ms-prior or nil,cooldown_ms=id and a.catalog and a.catalog.cooldown[id],
            same_ability_gap_ms=last and cast.ms-last or nil}
        if id then lastByAbility[id]=cast.ms end
        prior=cast.ms
        if #chunk==8 or i==#a.casts then
            put({kind='cast_sequence',fight=a.id,first_index=i-#chunk+1,entries=setmetatable(chunk,jsonArray),
                count=#a.casts,limited=a.castsLimited or nil})
            chunk={}
        end
    end
    for _,row in ipairs(order) do
        local name=utf8Prefix(row.name,128)
        if row.casts>0 or row.hits>0 or row.misses>0 then
            put({kind='ability_summary',fight=a.id,ability=name,ability_id=row.id,casts=row.casts,
                hits=row.hits,damage=row.damage,avg_hit=row.hits>0 and row.damage/row.hits or nil,
                max_hit=row.hits>0 and row.maxHit or nil,crit_hits=row.crits,crit_rate=row.outcomes>0 and row.crits/row.outcomes or nil,
                crit_outcomes_known=row.outcomes,misses=row.misses,share_pct=a.outgoing>0 and 100*row.damage/a.outgoing or nil,
                targets_hit=row.targetCount,targets_limited=row.targetsLimited,skill_id_unknown_resolved=row.resolved,
                cooldown_ms=row.casts>0 and row.id and a.catalog and a.catalog.cooldown[row.id] or nil})
        end
        if row.healSeen then
            put({kind='heal_summary',fight=a.id,ability=name,ability_id=row.id,heal_out=row.healOut,
                heal_received=row.healIn,overheal_status='unknown'})
        end
    end
    for _,row in ipairs(a.effectOrder) do
        local partial=row.partial or row.holderCount>0
        put({kind='effect_summary',fight=a.id,id=row.id,name=utf8Prefix(row.name,128),applied=row.applied,removed=row.removed,
            uptime_ms=row.completeIntervals>0 and math.floor(row.uptime) or nil,
            uptime_status=partial and 'partial' or (row.completeIntervals>0 and 'ok' or 'unknown'),max_stack=row.max_stack})
    end
    return resolved
end
local lastRemovableRead=-1000
local function removableDebuffs(a)
    if not a.debuffNext then
        if clock-lastRemovableRead<1000 then return end
        lastRemovableRead=clock
        local state,count=rawRead('X2Unit','UnitRemovableDebuffCount','player')
        if state=='ok' and (type(count)~='number' or count<0 or count~=math.floor(count) or count==math.huge) then
            state,count='unexpected_type',nil
        end
        local row={kind='removable_debuff',fight=a.id,status=state,count=count,elapsed_ms=math.floor(clock-a.begin),
            limited=type(count)=='number' and count>16 or nil}
        local signature=json({state=state,count=count})
        if signature~=a.debuffStatus then
            a.debuffStatus=signature
            put(row)
        end
        if state~='ok' or count==0 then a.debuffSeen=nil; return end
        a.debuffNext,a.debuffCount=1,math.min(16,count)
        a.debuffSeen=a.debuffSeen or {}
        for i=a.debuffCount+1,16 do a.debuffSeen[i]=nil end
        return
    end
    local index=a.debuffNext
    local detailStatus,detail=rawRead('X2Unit','UnitRemovableDebuff','player',index)
    local tooltipStatus,tooltip=rawRead('X2Unit','UnitRemovableDebuffTooltip','player',index)
    detail=type(detail)=='table' and detail or {}
    tooltip=type(tooltip)=='table' and tooltip or {}
    local id=knownId(detail.buff_id or detail.buffId or detail.id or tooltip.buffType)
    local row={kind='removable_debuff',fight=a.id,index=index,id=id,
        name=utf8Prefix(tooltip.name or detail.name,128),status=tooltipStatus,detail_status=detailStatus}
    local signature=json(row)
    if a.debuffSeen[index]~=signature then
        a.debuffSeen[index]=signature
        row.elapsed_ms=math.floor(clock-a.begin)
        put(row)
    end
    a.debuffNext=index<a.debuffCount and index+1 or nil
end

-- Only use numeric health pairs from the same observation.
local function health(h,m)
    if active and h and h>=0 then active.observedMinHp=math.min(active.observedMinHp or h,h) end
    if not active or not h or not m or m<=0 or h<0 then return end
    local pct=math.floor(h*10000/m+0.5)/100
    if not active.low or pct<active.low then
        active.low=pct; active.low_ms=math.floor(clock-active.begin)
    end
    if not active.min_hp or h<active.min_hp then active.min_hp=h end
end
local function sample(s)
    if not active then return end
    local row={kind='sample',fight=active.id}
    for k,v in pairs(s) do row[k]=v end
    if s.player==active.player then
        health(s.hp,s.max_hp)
        if type(s.mp)=='number' and s.mp>=0 then active.minMp=math.min(active.minMp or s.mp,s.mp) end
        if s.hp then timeline(active,{event='sample',hp=s.hp,max_hp=s.max_hp}) end
        targetDeath(active,s,'hp_zero_observed')
        local focus=active.summaryTarget
        if focus.id and focus.id==targetKey(s.target_id) then
            focus.name=focus.name or s.target
            if s.target_max_hp and s.target_max_hp>0 then focus.maxHp=s.target_max_hp end
        end
    end
    if s.target_id and s.target_id~=active.focus then
        active.focus=s.target_id; row.focus_changed=true
    end
    put(row)
end
local nextFight,lastDeadPlayer = 0,nil
local sessionStats={fights=0,events=0,damage_out=0,damage_in=0,heal_out=0,heal_received=0,
    max_update_ms=0,updates_over_150ms=0,dropped=0,unparsed=0,outcomes={win=0,death=0,aborted=0,unknown=0}}
local function writeSessionSummary(reason)
    local row={kind='session_summary',reason=reason,version=VERSION,duration_ms=math.floor(clock),records=serial,
        loss=lost+oversize,callbacks=callbacks,fights_started=nextFight,profile_snapshots=snapshotId}
    for field,value in pairs(sessionStats) do row[field]=value end
    put(row)
end
local function start(player,why,enemy,enemyId)
    nextFight = nextFight+1
    active={id=nextFight, player=player, begin=clock, last=clock, outgoing=0, incoming=0, given=0, healing=0, events=0, unparsed=0, dropped=0,
        targets={}, distinct=0, gaps=0, max_dt=0, missing=0, unknownIds=0, abilities={}, abilityOrder={},
        effectStats={}, effectOrder={}, casts={}, skillNames={}, trace={},traceNext=1,traceCount=0,
        incomingGroups={},incomingCount=0,outCrits=0,outKnown=0,outHits=0,scenario=manual.scenario,
        reportGroup={rows={},bytes=0},summaryTarget={},auraUpdates={BUFF_UPDATE=0,DEBUFF_UPDATE=0},
        amountErrors={damage_out=0,damage_in=0,heal_out=0,heal_received=0},
        damageWindow={rows={},head1=1,head3=1,tail=0,sum1=0,sum3=0,peak1=0,peak3=0},
        catalog=skillIndex and skillIndex.player==player and not dirtyAt and skillIndex or nil}
    local r={kind='start',fight=active.id,player=player,reason=why,gs=unit('UnitGearScore','player',false),level=unit('UnitLevel','player')}
    if loadout and loadout.player==player and loadout.gs==r.gs and not enchant.open then active.loadoutHash=loadout.hash end
    active.startGs=r.gs
    r.scenario=active.scenario or jsonNull
    r.loadout_hash=active.loadoutHash or jsonNull
    r.loadout_status=active.loadoutHash and 'ok' or 'unavailable'
    r.awakening_open=enchant.open
    if previous then r.prior=previous; r.prior_age_ms=math.floor(clock-lastSample) end
    r.snapshot=publishedProfile or 0; r.profile_pending=dirtyAt~=nil or profileJob~=nil
    if snapshotPlayer==player then r.gear,r.gear_complete=profileGear,profileComplete end
    r.hp,r.max_hp,r.version=unit('UnitHealth','player'),unit('UnitMaxHealth','player'),VERSION
    local initial=readState()
    local selected=targetKey(initial.target_id)
    local matches=enemyId and enemyId==selected or (not enemyId and enemy and enemy==initial.target)
    active.summaryTarget={name=enemy or (matches and initial.target) or nil,id=enemyId or (matches and selected) or nil,
        maxHp=matches and initial.target_max_hp and initial.target_max_hp>0 and initial.target_max_hp or nil}
    active.equipmentRevision=equipmentRevision
    if equipmentSet and not equipmentPending and equipmentSet.player==player and equipmentSet.revision==equipmentRevision and
        equipmentSet.gs==r.gs and not enchant.open then
        active.equipmentHash,active.equipmentStatus=equipmentSet.hash,equipmentSet.status
    else
        active.equipmentReason=enchant.open and 'awakening_open' or
            ((equipmentPending or profileJob) and 'equipment_snapshot_pending' or
            (equipmentSet and equipmentSet.player==player and 'gear_score_changed' or 'equipment_snapshot_unavailable'))
    end
    r.equipment_hash=active.equipmentHash or jsonNull
    active.startMp=type(initial.mp)=='number' and initial.mp>=0 and initial.mp or nil
    put(r); sample(initial)
    active.castsLimited=precastLostAt and clock-precastLostAt<=10000 or nil
    for _,cast in ipairs(precasts) do
        if clock-cast.ms<=10000 and cast.player==player then recordCast(active,cast.ms,cast.id,cast.name) end
    end
    precasts,precastLostAt={},nil
    for _,row in ipairs(recent) do
        if clock-row.observed_ms<=10000 then row.fight=active.id; row.before_first_hit=true; put(row)
            if row.kind=='precast' then safe(function() skill(row.ability_id,row.ability) end) end
        end
    end
    recent={}; auras()
end
local function writeFightSummary(a,reason,outcome)
    local last=math.max(a.last,a.lastAmount or a.begin)
    local endAt=reason=='idle_10s' and last or clock
    local focus=a.summaryTarget
    local target=focus.id and a.targets[focus.id]
    local result='interrupted'
    if outcome=='death' then
        result='player_died'
    elseif target and target.killAt then
        result='target_killed'
        endAt=math.max(last,target.killAt)
    end
    local duration=endAt-a.begin
    local equipmentChanged=a.equipmentRevision~=equipmentRevision or a.equipmentGsChanged or nil
    local row={kind='fight_summary',fight=a.id,start_ms=math.floor(a.begin),end_ms=math.floor(endAt),
        duration_ms=math.floor(duration),finalized_ms=math.floor(clock),outcome=result,reason=reason,
        target=focus.name,target_id=focus.id,target_max_hp=focus.maxHp,
        target_kill_ms=target and target.killAt and math.floor(target.killAt) or nil,
        damage_out=a.outgoing,damage_in=a.incoming,heal_out=a.given,heal_received=a.healing,
        min_hp=a.observedMinHp,min_mana=a.minMp,equipment_hash=a.equipmentHash,
        equipment_status=a.equipmentStatus or 'unavailable',equipment_changed=equipmentChanged,
        buff_update_count=a.auraUpdates.BUFF_UPDATE,debuff_update_count=a.auraUpdates.DEBUFF_UPDATE,
        damage_hits=a.outHits,crit_known_hits=a.outKnown}
    local reasons={}
    row.unavailable=reasons
    local function missing(field,why)
        row[field],reasons[field]=jsonNull,why
    end
    for field,count in pairs(a.amountErrors) do
        if count>0 then
            row[field..'_observed']=row[field]
            missing(field,'unparsed_amount')
        end
    end
    if a.amountErrors.damage_out>0 then missing('dps','unparsed_damage')
    elseif duration<=0 then missing('dps','zero_duration')
    else row.dps=math.floor(a.outgoing*1000/duration+0.5) end
    if a.amountErrors.damage_out>0 or a.outKnown<a.outHits then
        missing('crits','damage_outcome_unavailable')
        missing('crit_rate','damage_outcome_unavailable')
        row.crits_observed=a.outCrits
    else
        row.crits=a.outCrits
        if a.outKnown>0 then row.crit_rate=a.outCrits/a.outKnown
        else missing('crit_rate','no_damage_hits') end
    end
    for field,why in pairs({target='target_name_unavailable',target_id='target_id_unavailable',
        target_max_hp='target_max_hp_unavailable',min_hp='player_hp_unavailable',
        min_mana='player_mana_unavailable',equipment_hash=a.equipmentReason}) do
        if row[field]==nil then missing(field,why) end
    end
    put(row)
end
local function finish(reason,currentState)
    if not active then return end
    local a=active
    local s=currentState or readState()
    sample(s)
    local endMp=s.player==a.player and type(s.mp)=='number' and s.mp>=0 and s.mp or nil
    local ms=math.max(0, a.last-a.begin)
    local ws=a.damageWindow
    local dps=ms>0 and math.floor(a.outgoing*1000/ms+0.5) or nil
    local resolved=combatSummaries(a)
    local incomingTop,incomingGroups=incomingSummaries(a)
    local killed,lastKill=0,0
    for id,t in pairs(a.targets) do
        if t.kill then killed=killed+1; lastKill=math.max(lastKill,t.kill) end
        put({kind='target_summary',fight=a.id,target_key=id,target=t.name,first_ms=t.first,last_ms=t.last,
             logged_damage=t.damage,hits=t.hits,kill_ms=t.kill,ttk_ms=t.kill and math.max(0,t.kill-t.first) or nil,
             kill_status=t.kill and t.killSource or 'unknown'})
    end
    local groupTtk,outcome
    if s.player==a.player and playerDead(s) then
        outcome='death'
        if lastDeadPlayer~=a.player then
            deathReport(a,reason=='unit_dead' and reason or 'hp_zero_observed')
            lastDeadPlayer=a.player
        end
    elseif killed>0 and killed==a.distinct and a.missing==0 then
        outcome,groupTtk='win',lastKill
    elseif reason=='idle_10s' then
        outcome='unknown'
    else
        outcome='aborted'
    end
    if (a.loadoutHash or a.equipmentHash) and s.player==a.player then
        local endGs=unit('UnitGearScore','player',false)
        if endGs~=a.startGs then
            if a.loadoutHash then a.loadoutChanged=true end
            if endGs~=nil then a.equipmentGsChanged=true end
        end
    elseif a.loadoutHash then
        a.loadoutChanged=true
    end
    addSeries(a,groupTtk,dps)
    sessionStats.fights=sessionStats.fights+1
    sessionStats.outcomes[outcome]=sessionStats.outcomes[outcome]+1
    sessionStats.events=sessionStats.events+a.events
    sessionStats.damage_out=sessionStats.damage_out+a.outgoing
    sessionStats.damage_in=sessionStats.damage_in+a.incoming
    sessionStats.heal_out=sessionStats.heal_out+a.given
    sessionStats.heal_received=sessionStats.heal_received+a.healing
    sessionStats.max_update_ms=math.max(sessionStats.max_update_ms,a.max_dt)
    sessionStats.updates_over_150ms=sessionStats.updates_over_150ms+a.gaps
    sessionStats.dropped=sessionStats.dropped+a.dropped
    sessionStats.unparsed=sessionStats.unparsed+a.unparsed
    put({kind='end',fight=a.id,reason=reason,first_to_last_ms=math.floor(ms),observed_ms=math.floor(clock-a.begin),
        damage_out=a.outgoing,damage_in=a.incoming,heal_out=a.given,callbacks=callbacks,heal_received=a.healing,min_hp=a.min_hp,
        min_hp_pct=a.low,min_hp_at_ms=a.low_ms,max_update_ms=a.max_dt,updates_over_150ms=a.gaps,
        damage_target_keys=a.distinct,damage_without_key=a.missing,skill_id_unknown=a.unknownIds,
        skill_id_unknown_resolved=resolved,skill_id_unknown_remaining=a.unknownIds-resolved,
        mana_start=a.startMp,mana_end=endMp,min_mana=a.minMp,
        mana_net_spent=endMp and a.startMp and a.startMp-endMp or nil,
        mana_status=a.startMp and endMp and 'ok' or (a.minMp and 'partial' or 'unavailable'),
        dtps=ms>0 and a.incoming*1000/ms or nil,hps=ms>0 and a.healing*1000/ms or nil,
        hps_out=ms>0 and a.given*1000/ms or nil,peak_damage_1s=ws.peak1,peak_damage_3s=ws.peak3,
        outcome=outcome,group_ttk_ms=groupTtk,targets_killed=killed,scenario=a.scenario or jsonNull,
        loadout_hash=not a.loadoutChanged and a.loadoutHash or jsonNull,
        loadout_status=a.loadoutChanged and 'changed' or (a.loadoutHash and 'ok' or 'unavailable'),
        damage_in_by_source=incomingTop,damage_in_groups=incomingGroups,damage_in_limited=a.incomingLimited or #incomingTop<incomingGroups,
        ability_summary_limited=a.abilityLimited,effect_summary_limited=a.effectsLimited,cast_sequence_limited=a.castsLimited,
        events=a.events,unparsed=a.unparsed,dropped=a.dropped,queue_loss_total=lost+oversize,
        dps=dps,final=s,equipment_hash=a.equipmentHash or jsonNull})
    local ok,err=pcall(writeFightSummary,a,reason,outcome)
    if not ok then
        put({kind='fight_summary',fight=a.id,status='error',error=scalar(err)})
    end
    active=nil; flush()
end
local function onCombat(...)
    if not armed then return end
    callbacks.COMBAT_MSG=(callbacks.COMBAT_MSG or 0)+1
    local n=select('#',...)
    local dest,event,source,target,abilityId,abilityName,damageType,effectType=...
    local player=unit('UnitName','player')
    if active and active.player~=player and type(player)=='string' then finish('character_changed') end
    if type(player)~='string' or player=='' then return end
    local own=(source==player or target==player)
    if probes<8 then
        probes=probes+1
        put({kind='probe',event=scalar(event),argc=n,source_type=type(source),target_type=type(target),own=own})
    end
    if not active and not own then return end
    if active and not own and target~=unit('UnitName','target') and source~=unit('UnitName','target') then return end
    local amount, mode, result
    if event=='SPELL_HEALED' then mode='heal'; amount=tonumber(effectType)
    elseif event=='SPELL_DAMAGE' or event=='SPELL_DOT_DAMAGE' then mode='damage'; amount=tonumber(effectType)
    elseif event=='MELEE_DAMAGE' then mode='damage'; amount=tonumber(abilityId)
    elseif event=='SPELL_MISSED' then mode='miss'; result=effectType
    elseif event=='MELEE_MISSED' then mode='miss'; result=abilityId
    elseif event=='SPELL_CAST_START' or event=='SPELL_CAST_SUCCESS' then mode='cast'
    elseif event=='SPELL_AURA_APPLIED' or event=='SPELL_AURA_REMOVED' then mode='aura' end
    local hit=mode=='damage' or mode=='miss'
    local name=type(abilityName)=='string' and #abilityName<=4096 and abilityName or nil
    local spell=type(event)=='string' and event:sub(1,6)=='SPELL_'
    local id=spell and knownId(abilityId) or nil
    if not active and not hit then
        if mode=='cast' and source==player and event=='SPELL_CAST_SUCCESS' then
            local row={kind='precast',observed_ms=math.floor(clock),ability=scalar(abilityName),ability_id=scalar(abilityId)}
            recent[#recent+1]=row; if #recent>48 then table.remove(recent,1) end
            if #precasts>=MAX_CASTS then precastLostAt=table.remove(precasts,1).ms end
            precasts[#precasts+1]={ms=clock,id=id,name=name,player=player}
        end
        local args={}
        for i=1,math.min(n,64) do args[tostring(i)]=scalar(select(i,...)) end
        put({kind='context',event=scalar(event),mode=mode,args=args,source=scalar(source),target=scalar(target),ability=scalar(abilityName),amount=amount})
        return
    end
    if not active then
        local hp=unit('UnitHealth','player')
        if hp==0 and (lastDeadPlayer==player or (previous and previous.player==player and previous.hp==0)) then return end
        local outgoing=source==player and target~=player
        local enemy=outgoing and target or (target==player and source~=player and source or nil)
        start(player,'own_hit_or_miss',utf8Prefix(enemy,256),outgoing and targetKey(dest) or nil)
    end
    if own and hit then active.last=clock end
    active.events=active.events+1
    local damageOutcome
    if mode=='damage' then
        if spell then damageOutcome=select(10,...) else damageOutcome=damageType end
    end
    if amount and amount==amount and math.abs(amount)<math.huge then
        amount=math.abs(amount)
        if own then active.lastAmount=clock end
        if mode=='damage' then
            if source==player then active.outgoing=active.outgoing+amount end
            if target==player then
                active.incoming=active.incoming+amount
                damagePeaks(active,amount)
            end
        elseif mode=='heal' then
            if target==player then active.healing=active.healing+amount end
            if source==player then active.given=active.given+amount end
        end
    elseif not mode or mode=='damage' or mode=='heal' then
        active.unparsed=active.unparsed+1
        amount=nil
        local errors=active.amountErrors
        if mode=='damage' then
            if source==player then errors.damage_out=errors.damage_out+1 end
            if target==player then errors.damage_in=errors.damage_in+1 end
        elseif mode=='heal' then
            if source==player then errors.heal_out=errors.heal_out+1 end
            if target==player then errors.heal_received=errors.heal_received+1 end
        end
    end
    if source==player and (mode=="damage" or mode=="heal" or mode=="cast") and type(event)=='string' and event:find('SPELL_',1,true)==1 then safe(function() skill(abilityId,abilityName) end) end
    local hp,mh,key,aid
    if target==player and (hit or mode=='heal') then
        hp=unit('UnitHealth','player'); mh=unit('UnitMaxHealth','player')
        health(hp,mh)
    end
    if target==player and hit then
        local label=spell and name or nil
        incomingResult(active,type(source)=='string' and source or nil,label,event,id,amount,
            mode=='miss' and result or damageOutcome,mode)
    end
    if target==player and (hit or mode=='heal' or mode=='aura') then
        timeline(active,{event=event,source=utf8Prefix(source,128),target=utf8Prefix(target,128),
            ability=utf8Prefix(name,128),ability_id=id,amount=amount,
            result=utf8Prefix(result or damageOutcome,32),hp=hp,max_hp=mh})
    end
    if type(event)=='string' and event:sub(1,6)=='SPELL_' and type(abilityId)=='number' and abilityId>0 then aid=abilityId end
    if own and spell and (hit or mode=='heal') and active.events<=MAX_SKILL_INDEX_EVENTS then
        nameId(active.skillNames,name,id)
    end
    if source==player and target~=player and mode=='damage' and amount and amount>0 then
        if event=='SPELL_DAMAGE' or event=='SPELL_DOT_DAMAGE' then
            if not aid then active.unknownIds=active.unknownIds+1 end
        end
        key=targetKey(dest)
        local focus=active.summaryTarget
        if key and not focus.id and (not focus.name or focus.name==target) then
            focus.id,focus.name=key,focus.name or utf8Prefix(target,256)
        end
        if key then
            local t=active.targets[key]
            if not t and active.distinct<128 then
                t={first=math.floor(clock-active.begin),damage=0,hits=0,name=scalar(target)}
                active.targets[key]=t; active.distinct=active.distinct+1
            end
            if t then
                t.last=math.floor(clock-active.begin); t.damage=t.damage+amount; t.hits=t.hits+1
            else active.missing=active.missing+1 end
        else active.missing=active.missing+1 end
    end
    if source==player and ((mode=='damage' and amount) or mode=='miss') then
        local row=abilityStats(active,id,spell and name or nil,not spell)
        if row then
            if mode=='miss' then
                row.misses=row.misses+1
            else
                row.hits,row.damage,row.maxHit=row.hits+1,row.damage+amount,math.max(row.maxHit,amount)
                if damageOutcome=='CRITICAL' or damageOutcome=='HIT' then
                    row.outcomes=row.outcomes+1
                    if damageOutcome=='CRITICAL' then row.crits=row.crits+1 end
                end
                if spell and not aid and target~=player and amount>0 then row.unknown=row.unknown+1 end
                if target~=player then addTarget(row,key or targetKey(dest)) end
            end
        end
        if mode=='damage' then
            active.outHits=active.outHits+1
            if damageOutcome=='CRITICAL' or damageOutcome=='HIT' then
                active.outKnown=active.outKnown+1
                if damageOutcome=='CRITICAL' then active.outCrits=active.outCrits+1 end
            end
        end
    elseif own and mode=='heal' and amount then
        local row=abilityStats(active,id,name,false)
        if row then
            row.healSeen=true
            if source==player then row.healOut=row.healOut+amount end
            if target==player then row.healIn=row.healIn+amount end
        end
    elseif source==player and event=='SPELL_CAST_SUCCESS' then
        recordCast(active,clock,id,name)
    elseif mode=='aura' then
        recordAura(active,event,id,name,dest,target)
    end
    local raw={}
    for i=1,math.min(n,64) do raw[tostring(i)]=scalar(select(i,...)) end
    put({kind='event',fight=active.id,elapsed_ms=math.floor(clock-active.begin),
        player_hp=hp,player_max_hp=mh,damage_target_key=key,ability_id=aid,argc=n,args=raw,event=scalar(event),source=scalar(source),target=scalar(target),
        ability=scalar(abilityName),amount=amount,mode=mode,result=scalar(result),damage_outcome=scalar(damageOutcome),own=own})
end
-- 0.3.0: one-shot API audit. Read-only: only lists method names and calls
-- documented/known getters with the 'player' unit. Output goes to the same JSONL.
local auditRuns = 0
local auditJob
local auditedObjects={'X2Util','X2Action','X2Mate','X2Loot','X2Trial'}
local function methodNames(object)
    if object==nil then return {},'no_api' end
    local names={}
    local function collect(source)
        if type(source)~='table' then return end
        safe(function()
            for name,value in pairs(source) do
                if type(name)=='string' and type(value)=='function' and #name<=64 then names[#names+1]=name end
            end
        end)
    end
    collect(object)
    if #names>0 then return names,'ok','pairs' end
    local mt=safe(function() return getmetatable(object) end)
    if mt~=nil and type(mt)~='table' then return names,'metatable_protected' end
    local index=mt and rawget(mt,'__index')
    if type(index)=='function' then return names,'index_function' end
    if type(index)=='table' then
        collect(index)
        return names,#names>0 and 'ok' or 'empty','metatable_index'
    end
    return names,'empty'
end
local function audit()
    auditRuns = auditRuns + 1
    local run = auditRuns
    -- Stage 1: try to import API ids so more X2* tables become visible.
    local imported = {}
    for id = 1, 60 do
        local ok,res=onUpdateCall(importAPI,id)
        if ok and res ~= false then imported[#imported+1] = id end
    end
    put({kind='api_audit',stage='imports',run=run,ok_ids=imported})
    -- Stage 2: list public method names of every X2* table (names only, no calls).
    local objects,listed = {},{}
    safe(function()
        for k, v in pairs(_G) do
            if type(k)=='string' and k:match('^X2%w+$') and (type(v)=='table' or type(v)=='userdata') then
                objects[#objects+1]=k
                listed[k]=true
            end
        end
    end)
    for _,name in ipairs(auditedObjects) do
        if not listed[name] then objects[#objects+1]=name end
    end
    table.sort(objects)
    put({kind='api_audit',stage='objects',run=run,names=objects})
    for _, name in ipairs(objects) do
        local methods,methodStatus,source=onUpdateCall(methodNames,_G[name])
        table.sort(methods)
        if #methods==0 then
            put({kind='api_audit',stage='methods',run=run,object=name,part=1,total=0,methods={},
                status=methodStatus,method_source=source})
        end
        -- Split long lists so every record stays under the line size limit.
        local part, chunk = 1, {}
        for i, m in ipairs(methods) do
            chunk[#chunk+1] = m
            if #chunk >= 60 or i == #methods then
                put({kind='api_audit',stage='methods',run=run,object=name,part=part,total=#methods,methods=chunk,
                    status=methodStatus,method_source=source})
                part = part + 1; chunk = {}
            end
        end
    end
    -- Stage 3: documented/known getters. Arguments are only 'player' or small ids.
    local function try(objName, method, ...)
        local st,v,cut=onUpdateCall(read,objName,method,...)
        put({kind='api_audit',stage='call',run=run,object=objName,method=method,
            args={...},status=st,value=v,limited=cut})
        return st,v
    end
    local unitCalls = {'UnitModifierInfo','UnitLevel','UnitHealthInfo','UnitManaInfo','UnitGearScore','UnitInfo',
        'GetTargetAbilityTemplates','GetCurrentZoneGroup'}
    if X2Unit then
        for _, m in ipairs(unitCalls) do try('X2Unit',m,'player') end
        for _, m in ipairs(unitUnavailable) do
            local st=onUpdateCall(lookup,'X2Unit',m)
            put({kind='api_audit',stage='call',run=run,object='X2Unit',method=m,args={'player'},
                status=st=='ok' and 'available_not_called' or st})
        end
    else put({kind='api_audit',stage='call',run=run,object='X2Unit',status='no_api'}) end
    if X2Ability then
        local st,branches=try('X2Ability','GetActiveAbility')
        for i = 1, 14 do try('X2Ability','IsActiveAbility',i) end
        try('X2Ability','GetAllMyActabilityInfos')
        if st=='ok' and type(branches)=='table' then
            local types,ids,seen={}, {}, {}
            for _,branch in pairs(branches) do
                local branchType=type(branch)=='table' and branch.bool~=false and knownId(tonumber(branch.type))
                if branchType then types[branchType]=true end
            end
            local ordered={}
            for branch in pairs(types) do ordered[#ordered+1]=branch end
            table.sort(ordered)
            for _,branch in ipairs(ordered) do
                local _,skills=try('X2Ability','GetAbilityActiveSkills',branch)
                for _,entry in ipairs(indexedIds(skills)) do
                    if not seen[entry.id] then ids[#ids+1]=entry.id; seen[entry.id]=true end
                end
            end
            for _,id in ipairs(ids) do
                try('X2Ability','GetSynergySkills',id,true)
                try('X2Ability','GetSynergySkills',id,false)
            end
        end
    end
    if X2Player then try('X2Player','PlayerInCombat') end
    -- Stage 4: item detail for gear slots (awakening, synthesis, engravings if the client exposes them).
    if X2Equipment then
        for i = 1, 19 do
            local st,t,cut=onUpdateCall(read,'X2Equipment','GetEquippedItemTooltipInfo',i,false)
            put({kind='api_audit',stage='gear_full',run=run,slot=i,status=st,tooltip=t,limited=cut})
        end
    end
    auditQuests(run)
    local moneyStatus,money=try('X2Util','GetMyMoneyString')
    local laborStatus,labor=try('X2Player','GetGlobalLaborPower')
    local maxStatus,maxLabor=try('X2Player','GetMaxLaborPower')
    local localStatus,localUsed=try('X2Player','IsUsingLocalLaborPower')
    local localLabor,localMax
    if localUsed==true then
        local _,amount=try('X2Player','GetLocalLaborPower')
        local _,maximum=try('X2Player','GetMaxLocalLaborPower')
        localLabor,localMax=bagCount(amount,2147483647),bagCount(maximum,2147483647)
    end
    labor,maxLabor=bagCount(labor,2147483647),bagCount(maxLabor,2147483647)
    local copper
    if type(money)=='number' or (type(money)=='string' and money:match('^%d+$')) then
        copper=bagCount(money,9007199254740991)
    end
    put({kind='wallet',run=run,money_copper=copper,money_status=copper and 'ok' or
        (moneyStatus=='ok' and 'unrecognized_shape' or moneyStatus),
        labor=labor and labor+(localLabor or 0),max_labor=maxLabor and maxLabor+(localMax or 0),
        labor_status=laborStatus,max_labor_status=maxStatus,local_status=localStatus,using_local=scalar(localUsed),
        manual_gold=manual.gold,manual_labor=manual.labor})
    put({kind='api_audit',stage='done',run=run,loss=lost+oversize})
end
local lastAura=-1000
local function unitDead(s)
    if active and active.player==s.player then
        targetDeath(active,s,'unit_dead_with_zero_hp')
        if playerDead(s) then finish('unit_dead',s) end
    elseif playerDead(s) and lastDeadPlayer~=s.player then
        deathReport(nil,'unit_dead')
        lastDeadPlayer=s.player
        flush()
    end
end
local function tick(dt)
    if type(dt)~='number' or dt~=dt or dt<0 or dt>=math.huge then return end
    clock=clock+dt
    if queue.retry or queue.last-queue.first+1>=FLUSH_ROWS or clock-lastFlush>=FLUSH_MS then flush(true) end
    if reportJob then
        local export=stepReport()
        if status and export~='queued' then status:SetText(reportStatus(export)) end
    end
    if active then
        active.max_dt=math.max(active.max_dt,dt)
        if dt>150 then
            active.gaps=active.gaps+1
            if active.gaps<=30 then put({kind='update_gap',fight=active.id,dt_ms=dt}) end
        end
    end
    if clock-lastSample >= (active and SAMPLE_MS or 500) then
        lastSample=clock
        local s=readState()
        if lastDeadPlayer and s.player==lastDeadPlayer and type(s.hp)=='number' and s.hp>0 then lastDeadPlayer=nil end
        if active then
            if s.player and s.player~=active.player then finish('character_changed',s)
            elseif playerDead(s) then finish('hp_zero_observed',s)
            elseif clock-active.last>=IDLE_MS then finish('idle_10s',s)
            else sample(s) end
        end
        if armed and active and clock-lastAura>=500 then
            lastAura=clock; auras()
        elseif armed and not active and not profileJob and s.player and s.player~='' and s.in_combat~=true and
            (requestedProfile or (not enchant.open and (equipmentPending and clock>=(dirtyAt or 0) or
                (clock>=nextScan and (snapshotPlayer~=s.player or (dirtyAt and clock>=dirtyAt)))))) then
            nextScan=clock+5000
            scan(s,requestedProfile and (enchant.open and 'manual_awakening_open' or 'manual') or
                (dirtyAt and 'profile_changed' or 'automatic'))
            requestedProfile=nil
        end
        previous=s
        if armed and s.player and not active and s.in_combat~=true then calibrateClock() end
        if status then safe(function()
            local msg=not armed and 'Пауза' or (active and ('Бой: '..active.events..' событий') or ('Снимков '..snapshotId..' | Боев '..nextFight))
            if not s.player then msg='Нет данных персонажа' end
            if not subscribed then msg='Ошибка COMBAT_MSG' end
            if queue.retry then msg=msg..' | Повтор записи' end
            if reportJob then msg=reportStatus(reportJob.retry and 'retry' or 'queued') end
            status:SetText(msg)
        end) end
    end
    if armed and active then removableDebuffs(active) end
    if not active and (profileJob or auditJob or
        (armed and (bag.job or bag.request or (previous and previous.player~=bag.player)))) then
        local player=unit('UnitName','player')
        if type(player)~='string' or player=='' then player=nil end
        local _,inCombat
        if player then _,inCombat=rawRead('X2Player','PlayerInCombat') end
        if inCombat~=true then
            if armed then stepBag(player) end
            if profileJob and player~=profileJob.player then
                put({kind='profile_error',snapshot=snapshotId,status='character_changed'})
                profileJob=nil
                snapshotPlayer=nil
            end
            if auditJob and player then
                local ok,done=advanceJob(auditJob)
                if not ok then put({kind='api_audit',stage='error',status='scan_failed'}) end
                if done then auditJob=nil; flush() end
            elseif profileJob and armed then
                local ok,done,err=advanceJob(profileJob)
                if not ok then
                    put({kind='profile_error',snapshot=snapshotId,status='scan_failed',error=scalar(err)})
                    dirtyAt=clock+5000
                end
                if done then profileJob=nil; flush() end
            end
        end
    end
    safe(showCounters)
end
local function init()
    for _,id in ipairs({3,5,13,35}) do
        local ok,result=importAPI(id)
        diagnostics['import_'..id]=ok and result~=false
    end
    for _,name in ipairs({'ABILITY','SKILL','ITEM','HOTKEY','EQUIPMENT','QUEST','TIME','UTIL'}) do
        local kind=API_TYPE and API_TYPE[name]
        local id=type(kind)=='table' and kind.id or type(kind)=='number' and kind
        if id then diagnostics['import_'..name]=pcall(function() ADDON:ImportAPI(id) end) end
    end
    local fileText=safe(function()
        local f=io.open(manualFile,'r')
        if not f then return end
        local text=f:read(16385)
        f:close()
        if text and #text<=16384 then return text end
    end)
    if fileText then applyManual(fileText,'settings_file') end
    slots={
    HEAD=ES_HEAD,NECK=ES_NECK,CHEST=ES_CHEST,WAIST=ES_WAIST,LEGS=ES_LEGS,HANDS=ES_HANDS,
    FEET=ES_FEET,ARMS=ES_ARMS,BACK=ES_BACK,EAR_1=ES_EAR_1,EAR_2=ES_EAR_2,
    FINGER_1=ES_FINGER_1,FINGER_2=ES_FINGER_2,MAINHAND=ES_MAINHAND,OFFHAND=ES_OFFHAND,
    RANGED=ES_RANGED,MUSICAL=ES_MUSICAL,UNDERPANTS=ES_UNDERPANTS,UNDERSHIRT=ES_UNDERSHIRT,COSPLAY=ES_COSPLAY}
    local unitType=(API_TYPE and API_TYPE.UNIT and API_TYPE.UNIT.id) or 42
    if unitType then diagnostics.unit_import=pcall(function() ADDON:ImportAPI(unitType) end) end
    diagnostics.player_import=pcall(function() ADDON:ImportAPI(32) end)
    -- Numeric IDs cross-checked against the RU addon reference: window, label, button, drawable, color, text style.
    for _,v in ipairs({0,1,2,4,6,7,13}) do
        local ok=pcall(function() ADDON:ImportObject(v) end)
        diagnostics['object_'..v]=ok
    end
    local event=(UIEVENT_TYPE and UIEVENT_TYPE.COMBAT_MSG) or 'COMBAT_MSG'
    local ok,res=pcall(function() return UIParent:SetEventHandler(event,onCombat) end)
    subscribed=ok and res~=false
    diagnostics.event_registered=subscribed
    -- Death notifications trigger a health read; their positional arguments remain raw.
    for _,name in ipairs({'SPELLCAST_START','SPELLCAST_STOP','SPELLCAST_SUCCEEDED','UNIT_DEAD','UNIT_DEAD_NOTICE','UNIT_COMBAT_STATE_CHANGED','BUFF_UPDATE','DEBUFF_UPDATE','UNIT_EQUIPMENT_CHANGED','ABILITY_CHANGED','SKILL_LEARNED','HEIR_SKILL_LEARN','LEVEL_CHANGED'}) do
        local eventName=name
        local eok,eres=pcall(function() return UIParent:SetEventHandler(eventName,function(...)
            if not armed then return end
            callbacks[eventName]=(callbacks[eventName] or 0)+1
            if eventName=='SKILL_LEARNED' or eventName=='HEIR_SKILL_LEARN' then
                learning[eventName]=(learning[eventName] or 0)+1
            end
            if eventName=='SKILL_LEARNED' or eventName=='HEIR_SKILL_LEARN' or eventName=='ABILITY_CHANGED' then
                skillIndex=nil
            end
            if eventName=='UNIT_EQUIPMENT_CHANGED' or eventName=='ABILITY_CHANGED' or eventName=='SKILL_LEARNED' or eventName=='HEIR_SKILL_LEARN' then
                dirtyAt=clock+2000
                seenSkills={}; skillCount=0
            end
            if eventName=='UNIT_EQUIPMENT_CHANGED' then
                equipmentRevision=equipmentRevision+1
                equipmentPending=true
                dirtyAt=clock
                loadout=nil
                if active then active.loadoutChanged=true end
            end
            if eventName=='BUFF_UPDATE' or eventName=='DEBUFF_UPDATE' then
                local action=(...)
                if action=='create' or action=='destory' or action=='destroy' then
                    if active then active.auraUpdates[eventName]=active.auraUpdates[eventName]+1 end
                    return
                end
            end
            if not active and eventName~='UNIT_DEAD' and not eventName:find('SPELLCAST',1,true) then return end
            local raw,n={},select('#',...)
            for i=1,math.min(n,64) do raw[tostring(i)]=scalar(select(i,...)) end
            local row={kind='aux',observed_ms=math.floor(clock),event=eventName,argc=n,args=raw}
            if active then row.fight=active.id; put(row)
            elseif eventName=='UNIT_DEAD' then put(row)
            else recent[#recent+1]=row; if #recent>48 then table.remove(recent,1) end end
            if eventName=='UNIT_DEAD' then unitDead(readState()) end
        end) end)
        diagnostics[eventName]=eok and eres~=false
    end
    for _,name in ipairs({'ENTER_ENCHANT_ITEM_MODE','SWITCH_ENCHANT_ITEM_MODE','LEAVE_ENCHANT_ITEM_MODE','ITEM_ENCHANT_MAGICAL_RESULT','BAG_UPDATE'}) do
        local eventName=name
        local bound,result=pcall(function() return UIParent:SetEventHandler(eventName,function(...)
            if not armed then return end
            callbacks[eventName]=(callbacks[eventName] or 0)+1
            if eventName=='BAG_UPDATE' then recordBagUpdate() else enchantEvent(eventName,...) end
        end) end)
        diagnostics[eventName]=bound and result~=false
    end
    local lok,lres=pcall(function() return UIParent:SetEventHandler('LEAVING_WORLD_STARTED',function()
        finish('leaving_world')
        seriesSummary('leaving_world')
        stopBag('session_ended')
        writeSessionSummary('leaving_world')
        flush()
    end) end)
    diagnostics.leaving_world=lok and lres~=false
    diagnostics.unit_name_available=type(unit('UnitName','player'))=='string'
    put({kind='load',version=VERSION,diagnostics=diagnostics,scope='own events + nearby combat events only during active fight',timing='UI OnUpdate dt assumed milliseconds'})
    flush()
    -- Use a native top-level widget, no shared globals dependency.
    frame=UIParent:CreateWidget('window','ArcheRageCombatAnalystWindow','UIParent')
    frame:SetExtent(340,124); frame:AddAnchor('TOPLEFT','UIParent',80,240)
    frame:Show(true)
    local tickFailed=false
    frame:SetHandler('OnUpdate',function(self,dt)
        local pass=pcall(tick,dt)
        if not pass and not tickFailed then tickFailed=true; put({kind='tick_error'}); flush() end
    end)
    -- Cosmetic failure must not stop recording and periodic saving.
    safe(function()
        frame:EnableDrag(true)
        frame:SetHandler('OnDragStart',function(self) self:StartMoving(); return true end)
        frame:SetHandler('OnDragStop',function(self) self:StopMovingOrSizing() end)
        local bg=frame:CreateColorDrawable(0.06,0.09,0.13,0.92,'background')
        bg:AddAnchor('TOPLEFT',frame,0,0); bg:AddAnchor('BOTTOMRIGHT',frame,0,0)
    end)
    local uiOK,uiErr=pcall(function()
        local title=frame:CreateChildWidget('label','ACA_Title',0,true)
        title:SetExtent(324,22); title:AddAnchor('TOPLEFT',frame,8,4); title:SetText('Combat Analyst '..VERSION); title:Show(true)
        safe(function() title.style:SetColor(1,1,1,1); title.style:SetFontSize(15) end)
        status=frame:CreateChildWidget('label','ACA_Status',0,true)
        status:SetExtent(324,22); status:AddAnchor('TOPLEFT',frame,8,28); status:SetText('Ожидание боя'); status:Show(true)
        safe(function() status.style:SetColor(0.8,0.9,1,1); status.style:SetFontSize(13) end)
        countersLabel=frame:CreateChildWidget('label','ACA_Counters',0,true)
        countersLabel:SetExtent(324,20); countersLabel:AddAnchor('TOPLEFT',frame,8,50); countersLabel:Show(true)
        errorLabel=frame:CreateChildWidget('label','ACA_LastError',0,true)
        errorLabel:SetExtent(324,20); errorLabel:AddAnchor('TOPLEFT',frame,8,70); errorLabel:Show(true)
        safe(function() countersLabel.style:SetFontSize(12); errorLabel.style:SetFontSize(12) end)
        showCounters()
        local function button(id,text,x,cb,y,w)
            local b=frame:CreateChildWidget('button',id,0,true)
            b:SetExtent(w or 150,28); b:AddAnchor('TOPLEFT',frame,x,(y or 56)+40); b:SetText(text)
            safe(function() b:SetStyle('text_default') end)
            b:SetHandler('OnClick',cb); b:Show(true); return b
        end
        local pause
        pause=button('ACA_Pause','Пауза',8,function()
            if armed then
                finish('manual_pause')
                recent,precasts,precastLostAt={}, {}, nil
                stopBag('paused')
                armed=false
            else
                armed=true
                requestBag('automatic')
            end
            pause:SetText(armed and 'Пауза' or 'Продолжить')
        end)
        button('ACA_Save','Сохранить',174,function() if active then finish('manual_save') end
            requestedProfile=true
            requestBag('manual')
            put({kind='checkpoint',callbacks=callbacks,snapshot=snapshotId,loss=lost+oversize,version=VERSION})
            writeSessionSummary('manual_save')
            flush()
            if status then status:SetText(queue.retry and 'Сбой записи' or (lastError and 'Записано в резерв' or 'Запись завершена')) end
            safe(showCounters)
        end)
        button('ACA_Series','Итоги серии',174,function()
            seriesSummary('manual')
            flush()
            status:SetText(lastError and 'Итоги: проверь отчёт' or 'Итоги серии записаны')
        end,90,150)
        button('ACA_Audit','Аудит API (вне боя)',8,function()
            local _,inCombat=rawRead('X2Player','PlayerInCombat')
            if active or inCombat==true then
                put({kind='api_audit',stage='skipped',reason='in_combat'})
                flush()
                status:SetText('Аудит только вне боя')
            elseif not auditJob then
                auditJob={thread=coroutine.create(audit)}
                requestBag('audit')
                status:SetText('Аудит запланирован')
            end
        end,90,150)
        button('ACA_Report','Боевой отчёт',174,function()
            local export=startReport()
            if export=='queued' then export=stepReport() end
            status:SetText(reportStatus(export))
            safe(showCounters)
        end,124,150)
        local manualOK=pcall(function()
            local editor=frame:CreateChildWidget('editboxmultiline','ACA_ManualFields',0,true)
            editor:SetExtent(324,192); editor:AddAnchor('TOPLEFT',frame,8,196)
            editor:SetText(manualText(manual))
            safe(function() editor:SetMaxTextLength(2048) end)
            safe(function()
                editor.style:SetAlign(ALIGN_TOP_LEFT)
                editor.style:SetColorByKey('default')
                editor:SetCursorColorByColorKey('editbox_cursor_default')
                local bg=editor:CreateDrawable('ui/common/default.dds','editbox_df','background')
                bg:AddAnchor('TOPLEFT',editor,-10,-10)
                bg:AddAnchor('BOTTOMRIGHT',editor,10,10)
            end)
            editor:Show(false)
            local apply=button('ACA_ManualApply','Применить',174,function()
                local value=safe(function() return editor:GetText() end)
                if type(value)~='string' then
                    put({kind='manual',source='settings_file',status='ui_read_failed',settings_file=manualFile})
                else
                    local storage=applyManual(value,'ui')
                    requestedProfile=true
                    editor:SetText(manualText(manual))
                    status:SetText(storage=='file' and 'Поля сохранены' or 'Поля сохранены до выхода')
                end
                flush()
            end,352,150)
            apply:Show(false)
            local open=false
            button('ACA_Manual','Ручные поля',8,function()
                open=not open
                frame:SetExtent(340,open and 428 or 196)
                editor:Show(open)
                apply:Show(open)
            end,124,150)
        end)
        frame:SetExtent(340,196)
        if not manualOK then
            put({kind='manual',source='settings_file',status='ui_unavailable',settings_file=manualFile})
        end
    end)
    put({kind='ui',ok=uiOK,message=not uiOK and tostring(uiErr) or nil}); flush()
end
local ok,why=pcall(init)
if not ok then
    put({kind='init_error',message=tostring(why)}); flush()
    safe(function() ADDON:ChatLog('Combat Analyst init error: '..tostring(why)) end)
end
