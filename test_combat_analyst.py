"""Local regression tests of the addon using the same Lua version as the client."""
import json
import os
import unittest
from pathlib import Path

from lupa.lua51 import LuaRuntime


ADDON_DIR = Path(__file__).resolve().parent / 'ArcheRageCombatAnalyst'
ADDON = ADDON_DIR / (ADDON_DIR / 'toc.g').read_text(encoding='ascii').strip()
CLIENT_REPORT = Path(os.environ.get('COMBAT_ANALYST_033_REPORT',
                                    Path.home() / 'Desktop' / 'AA Addon Reports' / 'Combat Report.jsonl'))


class CombatAnalyst(unittest.TestCase):
    def setUp(self):
        self.lua = LuaRuntime()
        self.output, self.saved = [], []
        self.lua.globals().capture = self.output.append
        self.lua.globals().capture_packet = self.saved.append
        self.lua.execute('''
        events, widgets = {}, {}
        local function noop() end
        local function widget(id)
            local w={SetExtent=noop,AddAnchor=noop,Show=noop,SetStyle=noop}
            function w:SetText(value) self.text=value end
            function w:SetHandler(name,f) self[name]=f end
            function w:CreateChildWidget(_,id) return widget(id) end
            widgets[id]=w
            return w
        end
        UIParent={SetEventHandler=function(_,name,f) events[name]=f end,
                  CreateWidget=function(_,_,id) return widget(id) end}
        ADDON={ImportAPI=noop,ImportObject=noop,SaveData=function(_,key,value)
            for _,packet in ipairs(value.packets) do capture_packet(packet) end
            return true
        end}
        io.open=function(path,mode)
            if mode=='r' then return nil end
            return {write=function(_,s)
                if path=='ArcheRage_CombatAnalyst.jsonl' then capture(s) end
                return true
            end,close=function() return true end}
        end
        gear={[16]=1001,[17]=1002}
        noTip, bladeRate, inCombat, scrolls = false, 35, false, 10
        X2Equipment={
            GetEquippedItemType=function(_,i) return gear[i] or 0 end,
            GetEquippedItemTooltipInfo=function(_,i)
                if not gear[i] or noTip then return nil end
                return {name='Test',evolvingInfo={successRate=bladeRate,minExp=120,
                    isMaxEvolvingGrade=false,modifier={{name='block',value=15}}}}
            end}
        X2Unit={UnitName=function(_,w) return w=='player' and 'Player' or 'Boss' end,
            UnitLevel=function() return 55 end,UnitHealth=function() return 27000 end,
            UnitMaxHealth=function() return gear[16] and 31000 or 27619 end,
            UnitGearScore=function() return gear[16] and 6170 or 4403 end,
            UnitModifierInfo=function() return {block=15} end}
        X2Player={PlayerInCombat=function() return inCombat end,
            GetGlobalLaborPower=function() return 4000 end,GetMaxLaborPower=function() return 5000 end,
            IsUsingLocalLaborPower=function() return true end,
            GetLocalLaborPower=function() return 300 end,GetMaxLocalLaborPower=function() return 1000 end}
        X2Util={GetMyMoneyString=function() return '123456' end}
        X2Bag={Capacity=function() return 5 end,CountItems=function() return 4 end,
            GetBagItemInfo=function(_,bag,i)
                assert(bag==1)
                local items={
                    {itemType=21,name='Свиток чернокнижника',stack=scrolls},
                    {itemType=22,name='Рамианский свиток',stackCount=4},
                    {itemType=23,name='Запечатанная рамианская эссенция',stack=7},
                    {itemType=22,name='Рамианский свиток',stack=2}}
                return items[i]
            end}
        X2Ability={GetActiveAbility=function() return {{type=2},{type=4}} end,
            GetAbilityActiveSkills=function(_,id) assert(id==2 or id==4); return {100+id} end,
            GetSynergySkills=function(_,id,b) assert(id>=102 and type(b)=='boolean'); return {106} end}
        X2Quest={GetActiveQuestListCount=function() return 1 end,
            GetActiveQuestType=function() return 17777 end,
            GetQuestCategoryNameByQuestType=function(_,id) return id==17777 and 'Ирамийский хребет' or nil end,
            IsCompleted=function(_,id) return id==17777 end,IsTodayQuest=function() return false end,
            GetQuestContextRewardItemAllCount=function(_,id) return id==17777 and 1 or 0 end,
            GetQuestContextRewardItemName=function(_,id,i) assert(id==17777 and i==1); return 'Свиток' end,
            GetQuestContextRewardItemCount=function() return 3 end}
        function tick(dt) local w=widgets.ArcheRageCombatAnalystWindow; w:OnUpdate(dt) end
        function advance(ms)
            while ms>0 do
                local frame=math.min(16,ms)
                tick(frame)
                ms=ms-frame
            end
        end
        function click(id) widgets[id]:OnClick() end
        ''')
        self.lua.execute(ADDON.read_text(encoding='utf-8-sig'))

    def run_lua(self, code):
        self.lua.execute(code)
        rows = [json.loads(line) for chunk in self.output for line in chunk.splitlines()]
        self.assertFalse([r for r in rows if r['kind'] in ('oversize', 'init_error', 'profile_error', 'tick_error')])
        return rows

    def test_native_reads_wait_for_character_and_run_in_widget_handler(self):
        rows = self.run_lua('''
            local unitName=X2Unit.UnitName
            local ready,invalid=false,0
            X2Unit.UnitName=function(_,who)
                if ready then return unitName(_,who) end
            end
            X2Unit.UnitBuffCount=function(_,who) return who=='player' and 1 or 0 end
            X2Unit.UnitBuffTooltip=function() return {name='Buff',buffType=500,stack=3} end
            X2Unit.UnitBuff=function() return {id=500} end
            X2Unit.UnitDeBuffCount=function() return 0 end
            X2Time={GetGameTime=function() return 100 end}
            local function check(fn)
                return function(...)
                    if not ready or coroutine.running() then
                        invalid=invalid+1
                        error('game API called outside the ready widget handler')
                    end
                    return fn(...)
                end
            end
            for _,api in ipairs({X2Unit,X2Player,X2Bag,X2Equipment,X2Time,X2Quest,ADDON}) do
                for name,fn in pairs(api) do
                    if name~='UnitName' and name~='SaveData' then api[name]=check(fn) end
                end
            end
            events.BAG_UPDATE()
            advance(4000)
            assert(invalid==0)
            ready=true
            advance(4000)
            click('ACA_Audit')
            advance(8500)
            assert(invalid==0)
        ''')
        self.assertTrue(any(r['kind']=='profile_end' for r in rows))
        effects = next(r for r in rows if r['kind']=='effects' and r['unit']=='player' and r['group']=='Buff')
        self.assertEqual(effects['items']['1'], {'name':'Buff', 'id':500, 'stack':3, 'tooltip':'ok', 'detail':'ok'})
        self.assertTrue(any(r['kind']=='materials' and r['status']=='ok' for r in rows))
        self.assertTrue(any(r['kind']=='api_audit' and r.get('stage')=='done' for r in rows))

    def test_awakening_profile_and_incoming(self):
        rows = self.run_lua('''
            advance(4000)
            click('ACA_Save')
            advance(2000)
            events.ENTER_ENCHANT_ITEM_MODE('awaken')
            gear[16],gear[17]=nil,nil
            events.UNIT_EQUIPMENT_CHANGED()
            advance(8000)
        ''')
        self.assertEqual([r['reason'] for r in rows if r['kind']=='profile'], ['automatic','manual'])
        self.assertEqual(len([r for r in rows if r['kind']=='gear']), 19)
        rows = self.run_lua('''
            click('ACA_Save')
            advance(2000)
            gear[16],gear[17]=1001,1002
            events.UNIT_EQUIPMENT_CHANGED()
            events.LEAVE_ENCHANT_ITEM_MODE()
            advance(6500)
            events.COMBAT_MSG(1,'SPELL_DAMAGE','Boss','Player',42,'Жертва',0,120)
            tick(600)
            events.COMBAT_MSG(1,'SPELL_DAMAGE','Boss','Player',43,'Всплеск',0,900)
            events.COMBAT_MSG(1,'MELEE_DAMAGE',nil,'Player',50)
            events.LEAVING_WORLD_STARTED()
        ''')
        profiles = [r for r in rows if r['kind']=='profile']
        self.assertEqual(profiles[2]['reason'], 'manual_awakening_open')
        self.assertFalse(profiles[2]['gear_complete'])
        self.assertTrue(profiles[3]['gear_complete'])
        self.assertEqual(profiles[3]['unavailable']['UnitAttr'], 'no_method')
        self.assertNotIn('UnitModifierInfo', profiles[3]['unavailable'])
        start = next(r for r in rows if r['kind']=='start')
        self.assertEqual((start['snapshot'], start['gs'], start['hp'], start['max_hp'], start['version']),
                         (profiles[3]['snapshot'], 6170, 27000, 31000, '0.3.5'))
        end = next(r for r in rows if r['kind']=='end')
        self.assertEqual(end['damage_in'], 1070)
        self.assertEqual(end['damage_in_by_source']['1']['ability'], 'Всплеск')
        self.assertEqual(end['damage_in_by_source']['1']['max_hit_ms'], 600)
        self.assertTrue(end['damage_in_by_source']['3']['source_unknown'])

    def test_tooltip_hash_and_incomplete_fallback(self):
        rows = self.run_lua('''
            noTip=true
            advance(4000)
            gear[16]=nil
            events.UNIT_EQUIPMENT_CHANGED()
            advance(5500)
        ''')
        initial, last = [r for r in rows if r['kind']=='profile']
        self.assertEqual(len([r for r in rows if r['kind']=='gear' and r['snapshot']==initial['snapshot']]), 19)
        changed_gear = [r for r in rows if r['kind']=='gear' and r['snapshot']==last['snapshot']]
        self.assertEqual([(r['slot'],r['equipped']) for r in changed_gear], [(16,False)])
        self.assertEqual(last['reason'], 'profile_changed_incomplete')
        self.assertFalse(last['gear_complete'])
        self.assertFalse(last['gear']['16']['equipped'])
        rows = self.run_lua('noTip=false; click("ACA_Save"); advance(2000); click("ACA_Save"); advance(2000)')
        evolving = [r for r in rows if r['kind']=='evolving']
        self.assertEqual(len(evolving), 2)
        self.assertEqual(evolving[-1]['evolvingInfo']['successRate'], 35)
        self.assertFalse(evolving[-1]['evolvingInfo']['isMaxEvolvingGrade'])
        self.assertEqual(evolving[-1]['evolvingInfo']['modifier']['1']['value'], 15)

    def test_out_of_combat_audit_and_materials(self):
        rows = self.run_lua('''
            inCombat=true; click('ACA_Audit'); inCombat=false; click('ACA_Audit')
            events.SWITCH_ENCHANT_ITEM_MODE('awaken')
            advance(8500)
            scrolls=5
            events.ITEM_ENCHANT_MAGICAL_RESULT()
            events.BAG_UPDATE()
            advance(2500)
        ''')
        audit = [r for r in rows if r['kind']=='api_audit']
        self.assertEqual(audit[0]['stage'], 'skipped')
        active = [r for r in audit if r.get('method')=='GetAbilityActiveSkills']
        self.assertEqual({r['args']['1'] for r in active}, {2,4})
        synergy = [r for r in audit if r.get('method')=='GetSynergySkills']
        self.assertEqual({(r['args']['1'],r['args']['2']) for r in synergy},
                         {(102,True),(102,False),(104,True),(104,False)})
        quest = next(r for r in rows if r['kind']=='quest' and r['quest_id']==17777)
        self.assertTrue(quest['completed'])
        self.assertFalse(quest['today'])
        reward = next(r for r in rows if r['kind']=='quest_reward' and r['quest_id']==17777 and not r['selectable'])
        self.assertEqual((reward['name'],reward['count']), ('Свиток',3))
        wallet = next(r for r in rows if r['kind']=='wallet')
        self.assertEqual((wallet['money_copper'],wallet['labor'],wallet['max_labor']), (123456,4300,6000))
        before = next(r for r in rows if r['kind']=='materials' and r['reason']=='awakening_enter')
        after = next(r for r in rows if r['kind']=='materials' and r['reason']=='awakening_result')
        self.assertEqual(before['totals'], {'warlock_scroll':10,'hiram_scroll':6,'sealed_essence':7})
        self.assertEqual(after['totals']['warlock_scroll'], 5)
        items = [r for r in rows if r['kind']=='material_item' and r['material_snapshot']==after['seq']]
        self.assertEqual({r['item_type']:r['count'] for r in items}, {21:5,22:6,23:7})

    def test_manual_report_keeps_current_fight_running(self):
        rows = self.run_lua('''
            tick(2000)
            events.COMBAT_MSG(1,'SPELL_DAMAGE','Boss','Player',42,'Жертва',0,120)
            click('ACA_Report')
            tick(600)
            events.COMBAT_MSG(1,'SPELL_DAMAGE','Boss','Player',43,'Всплеск',0,900)
            events.LEAVING_WORLD_STARTED()
        ''')
        parts = [packet.split(';') for packet in self.saved]
        self.assertGreater(len(parts), 1)
        ident = parts[0][1]
        for i, (kind, report_id, part, total, _, body, end) in enumerate(parts, 1):
            self.assertEqual((kind, report_id, int(part), int(total), end), ('ACR1', ident, i, len(parts), 'END'))
            self.assertLessEqual(len(body), 4000)
        raw = b''.join(bytes.fromhex(part[5]) for part in parts)
        self.assertEqual(len(raw), int(parts[0][4]))
        header, *snapshot = [json.loads(line) for line in raw.splitlines()]
        self.assertEqual((header['kind'], header['report_id'], header['rows']), ('report', ident, len(snapshot)))
        start = next(r for r in snapshot if r['kind']=='start')
        self.assertEqual(header['active_fight'], start['fight'])
        self.assertIn('Жертва', raw.decode('utf-8'))
        self.assertFalse(any(r['kind']=='end' for r in snapshot))
        self.assertEqual([r['damage_in'] for r in rows if r['kind']=='end'], [1020])


class BlockA(unittest.TestCase):
    setUp = CombatAnalyst.setUp
    run_lua = CombatAnalyst.run_lua

    def test_sockets_catalog_synergy_and_state(self):
        rows = self.run_lua('''
            local gearRead=X2Equipment.GetEquippedItemTooltipInfo
            gearReads=0
            X2Equipment.GetEquippedItemTooltipInfo=function(self,i)
                gearReads=gearReads+1
                local tooltip=gearRead(self,i)
                if tooltip and i==16 then
                    tooltip.evolvingInfo.evolveChance=0
                    tooltip.socketInfo={maxSocket=6,socketItem={[3]=43537,[5]=0,[6]=43538}}
                end
                return tooltip
            end
            X2Item={GetItemInfoByType=function(_,id) if id==43537 then return {name='Камень'} end end}
            X2Ability.GetAbilityActiveSkills=function(_,branch)
                if branch==1 or branch==3 then return {[2]=100+branch} end
            end
            X2Ability.IsActiveAbility=function(_,branch) return branch==1 end
            X2Ability.GetSynergySkills=function(_,id,direction)
                assert(direction==true)
                return id==101 and {[3]=103} or {}
            end
            X2Skill={
                Info=function(_,id) return {name='Skill '..id,description=string.rep('я',600),
                    isHarmful=false,cooldownTime=42000,castingTime=1500} end,
                GetSkillTooltip=function(_,id,item) assert(item==0); if id==101 then return {isLearned=false} end end
            }
            function frames(n) for _=1,n do tick(16) end end
            tick(2000)
            assert(gearReads==0)
            inCombat=true; frames(100); assert(gearReads==0)
            inCombat=false; frames(180)
            click('ACA_Save'); frames(180)
        ''')
        sockets = [r for r in rows if r['kind']=='socket_item']
        self.assertEqual([(r['socket_index'], r['item_type'], r.get('name'), r['status']) for r in sockets],
                         [(3, 43537, 'Камень', 'ok'), (6, 43538, None, 'nil')])
        self.assertTrue(all(r['maxSocket']==6 for r in sockets))
        gear = [r for r in rows if r['kind']=='gear' and r['slot']==16]
        self.assertEqual(len(gear), 1)
        self.assertEqual(gear[0]['replace_attempts'], 0)
        evolving = next(r for r in rows if r['kind']=='evolving' and r['slot']==16)
        self.assertEqual(evolving['evolvingInfo']['evolveChance'], evolving['replace_attempts'])
        catalog = [r for r in rows if r['kind']=='skill_catalog']
        self.assertEqual([r['branch_type'] for r in catalog], [1,3,5])
        self.assertEqual(catalog[0]['description'], 'я'*512)
        self.assertEqual((catalog[0]['cooldown_ms'], catalog[0]['cast_ms']), (42000, 1500))
        self.assertFalse(catalog[0]['harmful'])
        self.assertEqual(catalog[2]['status'], 'nil')
        state = {r['id']:r for r in rows if r['kind']=='skill_state'}
        self.assertFalse(state[101]['learned'])
        self.assertFalse(state[103]['branch_active'])
        self.assertEqual(state[103]['status'], 'unknown')
        links = [r for r in rows if r['kind']=='synergy_map']
        self.assertEqual(links[0]['items']['1']['name'], 'Skill 103')
        self.assertTrue(links[1]['empty'])
        profiles = [r for r in rows if r['kind']=='profile']
        self.assertEqual(len(profiles), 2)
        self.assertEqual(profiles[1]['gear']['16']['gear_snapshot'], profiles[0]['snapshot'])
        self.assertEqual(profiles[0]['unavailable']['UnitAttr'], 'no_method')
        self.assertNotIn('UnitModifierInfo', profiles[0]['unavailable'])
        rows = self.run_lua('''
            X2Skill.Info=function(_,id) return {name='Changed '..id} end
            events.SKILL_LEARNED(101)
            frames(520)
        ''')
        self.assertEqual(len({r['catalog_hash'] for r in rows if r['kind']=='skill_catalog'}), 1)
        self.assertEqual(len({r['catalog_hash'] for r in rows if r['kind']=='skill_catalog_update'}), 1)
        self.assertTrue(any(r.get('skill_learned_events')==1 for r in rows if r['kind']=='skill_state'))

    def test_manual_hotkeys_and_audit_allowlist(self):
        rows = self.run_lua('''
            local writer=io.open
            io.open=function(path,mode)
                if mode=='w' then
                    assert(path=='ArcheRage_CombatAnalyst.settings')
                    return {write=function(_,s) settings=s; return true end,close=function() return true end}
                end
                return writer(path,mode)
            end
            X2Hotkey={
                GetOptionBinding=function(_,name,index,option,arg)
                    assert(name=='ACTION' and option==0 and arg==2)
                    if index==1 then return 'Ctrl+1',false end
                end,
                EnableHotkey=function() forbidden=true end
            }
            X2Unit.UnitUnexpected=function() forbidden=true end
            X2Ability.GetLearnedUnexpected=function() forbidden=true end
            widgets.ACA_ManualFields.GetText=function()
                return 'labor=175\\ngold=200\\nhotkey_action=ACTION\\nhotkey_option=0\\nhotkey_arg=2\\nhotkey_button=BUTTON'
            end
            click('ACA_ManualApply')
            assert(settings:find('labor=175',1,true))
            click('ACA_ManualApply')
            tick(2000)
            for _=1,180 do tick(16) end
            click('ACA_Audit')
            for _=1,340 do tick(16) end
            assert(not forbidden)
        ''')
        self.assertEqual([r['value'] for r in rows if r['kind']=='manual' and r['field']=='labor'], ['175'])
        bindings = [r for r in rows if r['kind']=='hotkey_binding']
        self.assertEqual(bindings[0]['value'], 'Ctrl+1')
        self.assertFalse(bindings[0]['second_return'])
        self.assertEqual([r['status'] for r in bindings], ['ok','nil','no_method','no_method'])
        self.assertTrue(any(r.get('stage')=='done' for r in rows if r['kind']=='api_audit'))

    def test_replay_client_report_033(self):
        if not CLIENT_REPORT.is_file():
            self.skipTest('Client report is unavailable')
        with CLIENT_REPORT.open(encoding='utf-8-sig') as file:
            header, *legacy = map(json.loads, file)
        if header.get('version')!='0.3.3':
            self.skipTest('Client report is not version 0.3.3')
        self.assertEqual(header['rows'], len(legacy))
        self.assertTrue(all(r['schema']==2 for r in legacy))

        def table(value):
            if isinstance(value, dict):
                return self.lua.table_from({k:table(v) for k,v in value.items()})
            return value

        blades = [r for r in legacy if r['kind']=='gear' and r.get('tooltip',{}).get('evolvingInfo',{}).get('evolveChance')==5]
        diadem = next(r for r in legacy if r['kind']=='gear' and
                      r.get('tooltip',{}).get('socketInfo',{}).get('socketItem',{}).get('1')==43537)
        self.assertTrue(blades)
        branches = {r['args']['1']:table(r['value']) for r in legacy
                    if r.get('method')=='GetAbilityActiveSkills' and r.get('status')=='ok'}
        links = {r['args']['1']:table(r['value']) for r in legacy
                 if r.get('method')=='GetSynergySkills' and r.get('status')=='ok' and r['args']['2'] is True}
        self.lua.globals().clientGear = self.lua.table_from({r['slot']:table(r) for r in (blades[0], diadem)})
        self.lua.globals().clientBranches = self.lua.table_from(branches)
        self.lua.globals().clientLinks = self.lua.table_from(links)
        rows = self.run_lua('''
            X2Equipment.GetEquippedItemType=function(_,i) return clientGear[i] and clientGear[i].item_type or 0 end
            X2Equipment.GetEquippedItemTooltipInfo=function(_,i) return clientGear[i] and clientGear[i].tooltip end
            X2Ability.GetAbilityActiveSkills=function(_,branch) return clientBranches[branch] end
            X2Ability.GetSynergySkills=function(_,id) return clientLinks[id] end
            tick(2000)
            for _=1,1000 do tick(16) end
        ''')
        self.assertEqual(len([r for r in rows if r['kind']=='skill_catalog' and 'id' in r]), 36)
        self.assertTrue(any(r['kind']=='gear' and r.get('replace_attempts')==5 for r in rows))
        self.assertTrue(any(r['kind']=='socket_item' and r.get('item_type')==43537 for r in rows))
        old_damage = next(r for r in legacy if r['kind']=='event' and r.get('own') and
                          r.get('event')=='SPELL_DAMAGE' and r.get('amount'))
        old_start = next(r for r in legacy if r['kind']=='start' and r['fight']==old_damage['fight'])
        self.lua.globals().clientPlayer = old_start['player']
        self.lua.globals().clientEvent = self.lua.table_from(
            {i:old_damage['args'].get(str(i)) for i in range(1, old_damage['argc'] + 1)})
        self.lua.globals().clientArgc = old_damage['argc']
        rows = self.run_lua('''
            X2Unit.UnitName=function(_,who) return who=='player' and clientPlayer or 'Target' end
            events.COMBAT_MSG(unpack(clientEvent,1,clientArgc))
            events.LEAVING_WORLD_STARTED()
        ''')
        event = next(r for r in rows if r['kind']=='event')
        for field in ('event','mode','source','target','amount','args'):
            self.assertEqual(event.get(field), old_damage.get(field))


class BlockB(unittest.TestCase):
    setUp = CombatAnalyst.setUp
    run_lua = CombatAnalyst.run_lua

    def test_combat_summaries_and_unambiguous_skills(self):
        rows = self.run_lua('''
            local names={[10]='Strike',[40]='Duplicate',[41]='Duplicate'}
            X2Ability.GetAbilityActiveSkills=function(_,branch)
                return branch==1 and {10,40,41} or {}
            end
            X2Ability.GetSynergySkills=function() return {} end
            X2Skill={Info=function(_,id) return {name=names[id],cooldownTime=4200} end}
            local mp=100
            X2Unit.UnitMana=function(_,who) if who=='player' then return mp end end
            X2Unit.UnitBuffCount=function(_,who) return who=='player' and 1 or 0 end
            X2Unit.UnitBuffTooltip=function() return {name='Buff',buffType=500,stack=3} end
            local removable=1
            local polls=0
            X2Unit.UnitRemovableDebuffCount=function(_,who)
                assert(who=='player')
                polls=polls+1
                return removable
            end
            X2Unit.UnitRemovableDebuff=function(_,who,i) assert(who=='player' and i==1); return {id=501} end
            X2Unit.UnitRemovableDebuffTooltip=function() return {name='Removable'} end
            tick(2000)
            for _=1,180 do tick(16) end
            assert(polls==0)
            local combat=events.COMBAT_MSG
            combat('boss','SPELL_CAST_SUCCESS','Player','Boss',10,'Strike')
            tick(20)
            combat('boss','SPELL_DAMAGE','Player','Boss',0,'Strike','PHYSICAL',100,nil,'CRITICAL')
            combat('boss','SPELL_DOT_DAMAGE','Player','Boss',0,'Late','PHYSICAL',50,nil,'HIT')
            combat('other','SPELL_DAMAGE','Player','Boss',10,'Strike','PHYSICAL',30,nil,'HIT')
            combat('boss','SPELL_DAMAGE','Player','Boss',0,'Duplicate','PHYSICAL',20,nil,'HIT')
            combat('boss','MELEE_DAMAGE','Player','Boss',-10,'HEALTH','CRITICAL')
            combat('other','SPELL_MISSED','Player','Boss',10,'Strike','PHYSICAL','DODGE')
            combat('p','SPELL_AURA_APPLIED','Player','Player',500,'Buff')
            mp=65
            tick(300)
            tick(16)
            combat('boss','SPELL_CAST_START','Player','Boss',10,'Strike')
            combat('boss','SPELL_CAST_SUCCESS','Player','Boss',10,'Strike')
            combat('boss','SPELL_CAST_SUCCESS','Boss','Player',10,'Strike')
            combat('boss','SPELL_CAST_SUCCESS','Player','Boss',20,'Late')
            combat('p','SPELL_AURA_REMOVED','Player','Player',500,'Buff')
            combat('p','SPELL_AURA_REMOVED','Player','Player',502,'Earlier')
            combat('p','SPELL_HEALED','Player','Player',19,'Heal','HOLY',5)
            combat('p','SPELL_HEALED','Ally','Player',19,'Heal','HOLY',9)
            combat('ally','SPELL_HEALED','Player','Ally',19,'Heal','HOLY',11)
            removable=0
            mp=75
            tick(990)
            assert(polls==2)
            events.LEAVING_WORLD_STARTED()
        ''')
        summary = {r['ability']:r for r in rows if r['kind']=='ability_summary'}
        strike = summary['Strike']
        self.assertEqual((strike['ability_id'], strike['casts'], strike['hits'], strike['damage']), (10,2,2,130))
        self.assertEqual((strike['avg_hit'], strike['max_hit'], strike['crit_hits'], strike['crit_rate']), (65,100,1,.5))
        self.assertEqual((strike['misses'], strike['targets_hit'], strike['cooldown_ms']), (1,2,4200))
        self.assertAlmostEqual(strike['share_pct'], 100*130/210)
        self.assertEqual(summary['Late']['ability_id'], 20)
        self.assertNotIn('ability_id', summary['Duplicate'])
        self.assertEqual(summary['MELEE']['crit_hits'], 1)
        casts = next(r for r in rows if r['kind']=='cast_sequence')['entries']
        self.assertEqual([x['ability'] for x in casts], ['Strike','Strike','Late'])
        self.assertEqual((casts[0]['ms'], casts[1]['gap_ms'], casts[1]['same_ability_gap_ms']), (-20,336,336))
        self.assertEqual(casts[1]['cooldown_ms'], 4200)
        heal = next(r for r in rows if r['kind']=='heal_summary')
        self.assertEqual((heal['heal_out'], heal['heal_received'], heal['overheal_status']), (16,14,'unknown'))
        effects = {r['id']:r for r in rows if r['kind']=='effect_summary'}
        self.assertEqual((effects[500]['applied'], effects[500]['removed'], effects[500]['uptime_ms'],
                          effects[500]['max_stack']), (1,1,316,3))
        self.assertEqual(effects[502]['uptime_status'], 'partial')
        debuffs = [r for r in rows if r['kind']=='removable_debuff']
        self.assertEqual([r.get('count') for r in debuffs], [1,None,0])
        self.assertEqual((debuffs[1]['name'], debuffs[1]['id']), ('Removable',501))
        end = next(r for r in rows if r['kind']=='end')
        self.assertEqual((end['skill_id_unknown'], end['skill_id_unknown_resolved'], end['skill_id_unknown_remaining']), (3,2,1))
        self.assertEqual((end['mana_start'], end['mana_end'], end['min_mana'], end['mana_net_spent']), (100,75,65,25))
        raw = next(r for r in rows if r['kind']=='event' and r.get('amount')==100)
        self.assertNotIn('ability_id', raw)
        self.assertEqual((raw['args']['5'], raw['damage_outcome']), (0,'CRITICAL'))

    def test_cast_limit_and_unavailable_debuff_api(self):
        rows = self.run_lua('''
            local combat=events.COMBAT_MSG
            combat('boss','SPELL_DAMAGE','Player','Boss',10,'Strike','PHYSICAL',10,nil,'HIT')
            for i=1,205 do combat('boss','SPELL_CAST_SUCCESS','Player','Boss',10,'Strike') end
            tick(16)
            events.LEAVING_WORLD_STARTED()
        ''')
        parts = [r for r in rows if r['kind']=='cast_sequence']
        self.assertEqual(sum(len(r['entries']) for r in parts), 200)
        self.assertTrue(all(r['limited'] for r in parts))
        self.assertEqual(parts[-1]['first_index'], 193)
        self.assertEqual(next(r for r in rows if r['kind']=='ability_summary')['casts'], 205)
        self.assertEqual(next(r for r in rows if r['kind']=='removable_debuff')['status'], 'no_method')

    def test_replay_client_fight_033(self):
        if not CLIENT_REPORT.is_file():
            self.skipTest('Client report is unavailable')
        with CLIENT_REPORT.open(encoding='utf-8-sig') as file:
            header, *legacy = map(json.loads, file)
        if header.get('version')!='0.3.3':
            self.skipTest('Client report is not version 0.3.3')
        fight = next(r for r in legacy if r['kind']=='start')
        player = fight['player']
        end = next(r for r in legacy if r['kind']=='end' and r['fight']==fight['fight'])
        events = [r for r in legacy if r['kind']=='event' and r['fight']==fight['fight'] and
                  r['elapsed_ms']<end['first_to_last_ms']+10000]
        self.assertTrue(events)
        self.lua.globals().clientPlayer = player
        self.lua.execute("X2Unit.UnitName=function(_,who) return who=='player' and clientPlayer or 'Target' end")
        previous = 0
        for event in events:
            self.lua.globals().eventArgs = self.lua.table_from(
                {i:event['args'].get(str(i)) for i in range(1, event['argc'] + 1)})
            self.lua.globals().eventArgc = event['argc']
            self.lua.globals().eventDelta = event['elapsed_ms'] - previous
            previous = event['elapsed_ms']
            self.lua.execute('tick(eventDelta); events.COMBAT_MSG(unpack(eventArgs,1,eventArgc))')
        rows = self.run_lua('events.LEAVING_WORLD_STARTED()')
        outgoing = [e for e in events if e.get('source')==player and e['mode']=='damage']
        casts = [e for e in events if e.get('source')==player and e['event']=='SPELL_CAST_SUCCESS']
        summary = [r for r in rows if r['kind']=='ability_summary']
        self.assertTrue(outgoing and casts)
        self.assertEqual(sum(r['damage'] for r in summary), sum(e['amount'] for e in outgoing))
        self.assertEqual(sum(r['hits'] for r in summary), len(outgoing))
        self.assertEqual(sum(r['crit_hits'] for r in summary), sum(
            e['args'].get('7' if e['event']=='MELEE_DAMAGE' else '10')=='CRITICAL' for e in outgoing))
        sequence = [c for r in rows if r['kind']=='cast_sequence' for c in r['entries']]
        self.assertEqual([c['ms'] for c in sequence], [e['elapsed_ms'] for e in casts])
        heal = [r for r in rows if r['kind']=='heal_summary']
        self.assertEqual(sum(r['heal_received'] for r in heal),
                         sum(e['amount'] for e in events if e['mode']=='heal' and e.get('target')==player))


class BlockC(unittest.TestCase):
    setUp = CombatAnalyst.setUp
    run_lua = CombatAnalyst.run_lua

    def test_group_win_damage_windows_and_incoming_outcomes(self):
        rows = self.run_lua('''
            local target,hp='a',1000
            X2Unit.GetUnitId=function(_,unit) if unit=='target' then return target end end
            local playerHP=X2Unit.UnitHealth
            X2Unit.UnitHealth=function(self,unit) return unit=='target' and hp or playerHP(self,unit) end
            local c=events.COMBAT_MSG
            c('a','SPELL_DAMAGE','Player','Boss',10,'Strike','PHYSICAL',100,nil,'HIT')
            c('me','SPELL_DAMAGE','Boss','Player',90,'Strike back','PHYSICAL',200,nil,'HIT')
            tick(500)
            c('me','SPELL_DAMAGE','Boss','Player',90,'Strike back','PHYSICAL',300,nil,'CRITICAL')
            c('me','SPELL_MISSED','Boss','Player',90,'Strike back','PHYSICAL','BLOCK')
            c('me','SPELL_MISSED','Boss','Player',90,'Strike back','PHYSICAL','PARRY')
            c('me','SPELL_MISSED','Boss','Player',90,'Strike back','PHYSICAL','DODGE')
            c('me','SPELL_HEALED','Ally','Player',50,'Heal','HOLY',50)
            events.UNIT_DEAD('unrelated')
            tick(500)
            c('me','SPELL_DAMAGE','Boss','Player',90,'Strike back','PHYSICAL',400,nil,'HIT')
            tick(500)
            hp=0
            events.UNIT_DEAD('opaque notification')
            target,hp='b',1000
            c('b','SPELL_DAMAGE','Player','Boss',10,'Strike','PHYSICAL',50,nil,'HIT')
            tick(1500)
            c('me','MELEE_DAMAGE',nil,'Player',-100,'HEALTH','HIT')
            hp=0
            tick(500)
            events.LEAVING_WORLD_STARTED()
        ''')
        targets = {r['target_key']:r for r in rows if r['kind']=='target_summary'}
        self.assertEqual((targets['a']['kill_ms'],targets['a']['ttk_ms'],targets['a']['kill_status']),
                         (1500,1500,'unit_dead_with_zero_hp'))
        self.assertEqual((targets['b']['kill_ms'],targets['b']['ttk_ms']), (3500,2000))
        end = next(r for r in rows if r['kind']=='end')
        self.assertEqual((end['outcome'],end['group_ttk_ms'],end['targets_killed']), ('win',3500,2))
        self.assertEqual((end['peak_damage_1s'],end['peak_damage_3s']), (700,900))
        self.assertAlmostEqual(end['dtps'], 1000/3)
        self.assertAlmostEqual(end['hps'], 50/3)
        start = next(r for r in rows if r['kind']=='start')
        self.assertIsNone(start['scenario'])
        self.assertIsNone(start['loadout_hash'])
        boss = next(r for r in rows if r['kind']=='incoming_outcome' and r.get('source')=='Boss')
        self.assertEqual([boss[k] for k in ('block','parry','dodge','critical','hit')], [1,1,1,1,2])
        self.assertEqual(end['damage_in_by_source']['1']['max_hit_ms'], 1000)
        self.assertEqual(end['damage_in_by_source']['1']['damage'], 900)
        self.assertTrue(end['damage_in_by_source']['2']['source_unknown'])
        self.assertFalse(any(r['kind']=='death_report' for r in rows))

    def test_death_window_and_insufficient_history(self):
        rows = self.run_lua('''
            local hp=27000
            X2Unit.UnitHealth=function(_,unit) return unit=='player' and hp or 100 end
            local c=events.COMBAT_MSG
            c('me','SPELL_DAMAGE','Boss','Player',11,'Old hit','PHYSICAL',100,nil,'HIT')
            tick(9000)
            c('me','SPELL_DAMAGE','Boss','Player',12,'New hit','PHYSICAL',300,nil,'HIT')
            tick(5900)
            c('me','SPELL_AURA_APPLIED','Boss','Player',51,'Debuff')
            hp=100
            tick(200)
            c('me','SPELL_HEALED','Ally','Player',50,'Heal','HOLY',35)
            hp=0
            events.UNIT_DEAD('opaque',1)
            events.UNIT_DEAD('duplicate',1)
            hp=27000
            tick(501)
            hp=0
            events.UNIT_DEAD('outside fight')
        ''')
        reports = [r for r in rows if r['kind']=='death_report']
        self.assertEqual([r['status'] for r in reports if 'part' not in r], ['ok','insufficient'])
        timeline = [event for r in reports for event in r.get('entries',[])]
        self.assertEqual([e.get('ability') for e in timeline if 'ability' in e], ['New hit','Debuff','Heal'])
        self.assertTrue(any(e.get('hp')==0 for e in timeline))
        self.assertTrue(all(e['ago_ms']<=15000 for e in timeline))
        self.assertEqual(next(r for r in rows if r['kind']=='end')['outcome'], 'death')

    def test_series_separates_loadouts_and_captures_scenario_at_start(self):
        rows = self.run_lua('''
            local writer=io.open
            io.open=function(path,mode)
                if mode=='w' then return {write=function() return true end,close=function() return true end} end
                return writer(path,mode)
            end
            local scenario='Repeat'
            widgets.ACA_ManualFields.GetText=function() return 'scenario='..scenario end
            click('ACA_ManualApply')
            local hp,gs,target=100,6170,'a'
            X2Unit.GetUnitId=function(_,unit) if unit=='target' then return target end end
            local playerHP=X2Unit.UnitHealth
            X2Unit.UnitHealth=function(self,unit) return unit=='target' and hp or playerHP(self,unit) end
            X2Unit.UnitGearScore=function() return gs end
            tick(2000)
            for _=1,180 do tick(16) end
            local function fight(k,killAt)
                target,hp=k,100
                events.COMBAT_MSG(k,'SPELL_DAMAGE','Player','Boss',10,'Strike','PHYSICAL',50,nil,'CRITICAL')
                tick(100)
                events.COMBAT_MSG(k,'SPELL_DAMAGE','Player','Boss',10,'Strike','PHYSICAL',50,nil,'HIT')
                tick(killAt-100)
                hp=0
                events.UNIT_DEAD()
                tick(10000)
            end
            fight('a',250)
            fight('b',750)
            bladeRate=40
            events.UNIT_EQUIPMENT_CHANGED()
            tick(5000)
            for _=1,180 do tick(16) end
            fight('c',500)
            scenario='Other'
            click('ACA_ManualApply')
            events.COMBAT_MSG('d','SPELL_DAMAGE','Player','Boss',10,'Strike','PHYSICAL',50,nil,'HIT')
            scenario='Later'
            click('ACA_ManualApply')
            events.UNIT_EQUIPMENT_CHANGED()
            click('ACA_Series')
            events.LEAVING_WORLD_STARTED()
        ''')
        starts = [r for r in rows if r['kind']=='start']
        self.assertEqual([r['scenario'] for r in starts], ['Repeat','Repeat','Repeat','Other'])
        first_hash, second_hash = starts[0]['loadout_hash'], starts[2]['loadout_hash']
        self.assertIsNotNone(first_hash)
        self.assertEqual(first_hash, starts[1]['loadout_hash'])
        self.assertNotEqual(first_hash, second_hash)
        summary = {r['loadout_hash']:r for r in rows if r['kind']=='series_summary' and r['reason']=='manual'}
        self.assertEqual(set(summary), {first_hash,second_hash})
        first = summary[first_hash]
        self.assertEqual((first['fights'],first['avg_ttk_ms'],first['median_ttk_ms'],first['avg_dps'],first['crit_rate']),
                         (2,500,500,1000,.5))
        self.assertEqual(summary[second_hash]['fights'], 1)
        end = [r for r in rows if r['kind']=='end'][-1]
        self.assertEqual((end['scenario'],end['outcome'],end['loadout_hash'],end['loadout_status']),
                         ('Other','aborted',None,'changed'))
        self.assertTrue(all(r['excluded_loadout_fights']==1 for r in rows
                            if r['kind']=='series_summary' and r['reason']=='leaving_world'))

    def test_replay_client_group_target_health_033(self):
        if not CLIENT_REPORT.is_file():
            self.skipTest('Client report is unavailable')
        with CLIENT_REPORT.open(encoding='utf-8-sig') as file:
            header, *legacy = map(json.loads, file)
        if header.get('version')!='0.3.3':
            self.skipTest('Client report is not version 0.3.3')
        start = next(r for r in legacy if r['kind']=='start')
        same_fight = [r for r in legacy if r.get('fight')==start['fight']]
        self.lua.globals().clientPlayer = start['player']
        self.lua.execute('''
            X2Unit.UnitName=function(_,who) if who=='player' then return clientPlayer end return targetName end
            X2Unit.GetUnitId=function(_,who) if who=='target' then return targetId end end
            X2Unit.UnitHealth=function(_,who) if who=='player' then return playerHP end return targetHP end
            X2Unit.UnitMaxHealth=function(_,who) if who=='player' then return playerMax end return targetMax end
        ''')
        previous = start['ms']
        zeroed = set()
        for row in same_fight:
            if row['kind'] not in ('sample','event'):
                continue
            if row['kind']=='sample':
                for var,key in [('targetName','target'),('targetId','target_id'),('targetHP','target_hp'),
                                ('targetMax','target_max_hp'),('playerHP','hp'),('playerMax','max_hp')]:
                    self.lua.globals()[var] = row.get(key)
                if row.get('target_hp')==0 and row.get('target_max_hp',0)>0:
                    zeroed.add(row.get('target_id'))
            self.lua.globals().delta = row['ms'] - previous
            previous = row['ms']
            self.lua.execute('tick(delta)')
            if row['kind']=='event':
                self.lua.globals().args = self.lua.table_from(
                    {i:row['args'].get(str(i)) for i in range(1, row['argc'] + 1)})
                self.lua.globals().argc = row['argc']
                self.lua.execute('events.COMBAT_MSG(unpack(args,1,argc))')
        rows = self.run_lua('events.LEAVING_WORLD_STARTED()')
        targets = {r['target_key']:r for r in rows if r['kind']=='target_summary'}
        self.assertGreaterEqual(len(zeroed), 2)
        self.assertEqual({key for key,row in targets.items() if 'kill_ms' in row}, zeroed)
        end = next(r for r in rows if r['kind']=='end')
        self.assertEqual(end['outcome'], 'win')
        self.assertEqual(end['group_ttk_ms'], max(r['kill_ms'] for r in targets.values()))


class BlockD(unittest.TestCase):
    setUp = CombatAnalyst.setUp
    run_lua = CombatAnalyst.run_lua

    def test_material_items_and_consistent_deltas(self):
        rows = self.run_lua('''
            local writer=io.open
            io.open=function(path,mode)
                if mode=='w' then return {write=function() return true end,close=function() return true end} end
                return writer(path,mode)
            end
            local source='Quest'
            widgets.ACA_ManualFields.GetText=function() return 'material_source='..source end
            click('ACA_ManualApply')
            local bag={
                {itemType=45729,name='Рамианский свиток пробуждения',stack=10},
                {itemType=45732,name='Рамианский свиток восстановления',stack=2},
                {itemType=45908,name='Свиток чернокнижника',stack=5},
                {itemType=47052,name='Запечатанная эссенция света',stack=7},
                {itemType=46023,name='Запечатанная эссенция света',stack=9},
                {itemType=47674,name='Запечатанная эссенция',stack=2},
                {itemType=47074,name='Запечатанная эссенция преданности',stack=1},
                {itemType=55000,name='Зачарованный свиток',stack=3},
                {itemType=55001,name='Эссенция света',stack=1},
                {itemType=55002,name='Эфенский куб бронника',stack=1},
                {itemType=55003,name='Эфенский куб оружейника',stack=1},
                {itemType=55004,name='Гравировка',stack=1},
                {itemType=55005,name='Неизвестный материал',stack=1},
                {itemType=45729,name='Рамианский свиток пробуждения',stackCount=2}
            }
            local badCount,reads,invalidCalls=0,0,0
            X2Bag.Capacity=function() return 20 end
            X2Bag.CountItems=function()
                local n=badCount
                for _ in pairs(bag) do n=n+1 end
                return n
            end
            X2Bag.GetBagItemInfo=function(_,container,slot)
                if container~=1 or not slot then invalidCalls=invalidCalls+1; error('invalid bag call') end
                reads=reads+1
                return bag[slot]
            end
            local function frames(n) for _=1,n do tick(16) end end
            tick(2000)
            frames(120)
            inCombat=true
            local before=reads
            bag[1].stack=9
            events.BAG_UPDATE()
            frames(40)
            assert(reads==before)
            inCombat=false
            frames(7)
            source='New source'
            click('ACA_ManualApply')
            bag[1].stack=8
            bag[5].stack=12
            events.BAG_UPDATE()
            frames(100)
            badCount=1
            bag[2].stack=5
            events.BAG_UPDATE()
            frames(100)
            badCount=0
            events.BAG_UPDATE()
            frames(100)
            assert(invalidCalls==0)
            events.LEAVING_WORLD_STARTED()
        ''')
        snapshots = [r for r in rows if r['kind']=='materials']
        baseline = next(r for r in snapshots if r['status']=='ok')
        items = {r['item_type']:r for r in rows if r['kind']=='material_item' and r['material_snapshot']==baseline['seq']}
        self.assertEqual(items[45729]['count'], 12)
        self.assertNotEqual(items[45729]['group'], items[45732]['group'])
        self.assertNotEqual(items[47052]['group_key'], items[46023]['group_key'])
        self.assertEqual([items[i]['group'] for i in range(55000,55006)],
                         ['enchanted_scroll','unsealed_essence','efen_armor_cube','efen_weapon_cube','engraving','other'])
        self.assertEqual(items[55005]['name'], 'Неизвестный материал')
        self.assertEqual(baseline['totals'], {'hiram_scroll':14,'sealed_essence':19,'warlock_scroll':5})
        logs = [r for r in rows if r['kind']=='material_log']
        mixed = {r['item_type']:r for r in logs if r.get('source_status')=='mixed'}
        self.assertEqual({i:r['delta'] for i,r in mixed.items()}, {45729:-2,46023:3})
        self.assertTrue(all(r['source'] is None and r['bag_updates']==2 for r in mixed.values()))
        self.assertTrue(any(r['status']=='partial' and 'delta' not in r for r in logs))
        partial = next(r for r in snapshots if r['status']=='partial')
        self.assertFalse(partial['items_complete'])
        self.assertEqual(partial['items_reason'], 'occupied_count_mismatch')
        self.assertTrue(next(r for r in snapshots if r['seq']>partial['seq'] and r['status']=='ok')['items_complete'])
        recovered = next(r for r in logs if r.get('item_type')==45732)
        self.assertEqual((recovered['before'],recovered['after'],recovered['source']), (2,5,'New source'))

    def test_awakening_attempts_synthesis_and_slot_score(self):
        rows = self.run_lua('''
            local writer=io.open
            io.open=function(path,mode)
                if mode=='w' then return {write=function() return true end,close=function() return true end} end
                return writer(path,mode)
            end
            widgets.ACA_ManualFields.GetText=function() return 'awakening_slot=16\\nmaterial_source=Bench' end
            click('ACA_ManualApply')
            local count,percent,score,gs=10,10,200,6170
            X2Bag.Capacity=function() return 3 end
            X2Bag.CountItems=function() return 1 end
            X2Bag.GetBagItemInfo=function(_,container,i)
                if container==1 and i==1 then return {itemType=45729,name='Scroll',stack=count} end
            end
            X2Unit.UnitGearScore=function() return gs end
            local tooltip=X2Equipment.GetEquippedItemTooltipInfo
            X2Equipment.GetEquippedItemTooltipInfo=function(self,i)
                local item=tooltip(self,i)
                if i==16 then
                    item.name='Blade'
                    item.gearScore={total=score}
                    item.grade='Rare'
                    item.isMaxEvolvingGrade=false
                    item.evolvingInfo.percent=percent
                    item.evolvingInfo.minSectionExp=200+percent
                    item.evolvingInfo.minExp=120-percent
                    item.evolvingInfo.evolveChance=5
                end
                return item
            end
            local function frames(n) for _=1,n do tick(16) end end
            tick(2000)
            frames(160)
            events.ENTER_ENCHANT_ITEM_MODE('opaque mode')
            frames(60)
            count,percent,gs,score=7,15,6190,220
            events.BAG_UPDATE()
            events.ITEM_ENCHANT_MAGICAL_RESULT('opaque result',2)
            frames(60)
            count,percent,gs,score=5,22,6210,240
            events.ITEM_ENCHANT_MAGICAL_RESULT('opaque result',3)
            events.BAG_UPDATE()
            frames(60)
            events.LEAVE_ENCHANT_ITEM_MODE('opaque mode')
            events.UNIT_EQUIPMENT_CHANGED()
            click('ACA_Save')
            frames(160)
        ''')
        attempts = [r for r in rows if r['kind']=='awakening_attempt']
        self.assertEqual([r['attempt_number'] for r in attempts], [1,2])
        self.assertEqual([r['raw']['2'] for r in attempts], [2,3])
        self.assertTrue(all(not r['interpreted'] and r['result'] is None for r in attempts))
        self.assertEqual([(r['gs_before'],r['gs_after']) for r in attempts], [(6170,6190),(6190,6210)])
        self.assertEqual([r['scroll_changes'][0]['delta'] for r in attempts], [-3,-2])
        self.assertEqual((attempts[0]['slot'],attempts[0]['name'],attempts[0]['item_type']), (16,'Blade',1001))
        progress = next(r for r in rows if r['kind']=='synthesis_progress')
        self.assertEqual(progress['delta'], {'percent':12,'minExp':-12,'minSectionExp':12})
        scores = [r for r in rows if r['kind']=='gs_by_slot' and r['slot']==16]
        self.assertEqual([r['gs'] for r in scores], [200,240])
        self.assertEqual(scores[1]['replace_attempts'], 5)
        self.assertFalse(scores[1]['isMaxEvolvingGrade'])

    def test_client_material_and_quest_records_replay_033(self):
        if not CLIENT_REPORT.is_file():
            self.skipTest('Client report is unavailable')
        with CLIENT_REPORT.open(encoding='utf-8-sig') as file:
            header, *legacy = map(json.loads, file)
        if header.get('version')!='0.3.3':
            self.skipTest('Client report is not version 0.3.3')
        inventory = next(r for r in legacy if r['kind']=='materials' and r['status']=='ok')
        items = [r for r in legacy if r['kind']=='material_item' and r['material_snapshot']==inventory['seq']]
        quests = {r['quest_id']:r for r in legacy if r['kind']=='quest'}
        rewards = {r['quest_id']:{} for r in quests.values()}
        for r in legacy:
            if r['kind']=='quest_reward' and not r['selectable']:
                rewards[r['quest_id']][r['index']]=self.lua.table_from(r)
        self.lua.globals().clientBag = self.lua.table_from(
            [self.lua.table_from({'itemType':r['item_type'],'name':r['name'],'stack':r['count']}) for r in items])
        self.lua.globals().clientQuest = self.lua.table_from({k:self.lua.table_from(v) for k,v in quests.items()})
        self.lua.globals().clientReward = self.lua.table_from({k:self.lua.table_from(v) for k,v in rewards.items()})
        rows = self.run_lua('''
            X2Bag.Capacity=function() return #clientBag+3 end
            X2Bag.CountItems=function() return #clientBag end
            X2Bag.GetBagItemInfo=function(_,bagId,slot)
                assert(bagId==1 and slot)
                return clientBag[slot]
            end
            X2Quest.GetActiveQuestListCount=function() return 0 end
            X2Quest.GetQuestContextMainTitle=function(_,i) return clientQuest[i].title end
            X2Quest.GetQuestCategoryNameByQuestType=function(_,i) return clientQuest[i].category end
            X2Quest.IsCompleted=function(_,i) return clientQuest[i].completed end
            X2Quest.IsTodayQuest=function(_,i) return clientQuest[i].today end
            X2Quest.GetQuestContextRewardItemAllCount=function(_,i) return #clientReward[i] end
            X2Quest.GetQuestContextRewardItemName=function(_,i,n) return clientReward[i][n].name end
            X2Quest.GetQuestContextRewardItemCount=function(_,i,n) return clientReward[i][n].count end
            X2Quest.GetQuestContextRewardSelectiveItemAllCount=function() forbidden=true end
            click('ACA_Audit')
            tick(2000)
            for _=1,680 do tick(16) end
            assert(not forbidden)
        ''')
        actual_inventory = next(r for r in rows if r['kind']=='materials' and r['status']=='ok')
        self.assertEqual(actual_inventory['totals'], inventory['totals'])
        counts = {r['item_type']:r['count'] for r in rows if r['kind']=='material_item'}
        self.assertEqual(counts, {r['item_type']:r['count'] for r in items})
        self.assertEqual({r['quest_id'] for r in rows if r['kind']=='quest'}, set(quests))
        actual_reward = {(r['quest_id'],r['index'],r['name'],r['count']) for r in rows if r['kind']=='quest_reward'}
        expected = {(r['quest_id'],r['index'],r['name'],r['count']) for r in legacy
                    if r['kind']=='quest_reward' and not r['selectable']}
        self.assertEqual(actual_reward, expected)

    def test_coalesced_results_keep_raw_without_scroll_attribution(self):
        rows = self.run_lua('''
            local count=10
            X2Bag.Capacity=function() return 2 end
            X2Bag.CountItems=function() return 1 end
            X2Bag.GetBagItemInfo=function(_,bag,i)
                if bag==1 and i==1 then return {itemType=45908,name='Scroll',stack=count} end
            end
            tick(2000)
            for _=1,130 do tick(16) end
            events.ENTER_ENCHANT_ITEM_MODE('one')
            events.SWITCH_ENCHANT_ITEM_MODE('two')
            count=6
            events.ITEM_ENCHANT_MAGICAL_RESULT('first')
            events.SWITCH_ENCHANT_ITEM_MODE('three')
            count=5
            events.ITEM_ENCHANT_MAGICAL_RESULT('second')
            events.BAG_UPDATE()
            events.LEAVE_ENCHANT_ITEM_MODE()
            for _=1,100 do tick(16) end
            events.LEAVING_WORLD_STARTED()
        ''')
        attempts = [r for r in rows if r['kind']=='awakening_attempt']
        self.assertEqual([r['raw']['1'] for r in attempts], ['first','second'])
        self.assertEqual([r['mode_raw']['1'] for r in attempts], ['two','three'])
        self.assertTrue(all(r['scroll_status']=='coalesced' and 'scroll_changes' not in r for r in attempts))
        ledger = next(r for r in rows if r['kind']=='material_log' and r.get('item_type')==45908)
        self.assertEqual(ledger['delta'], -5)
        self.assertIsNone(ledger['source'])


class BlockE(unittest.TestCase):
    setUp = CombatAnalyst.setUp
    run_lua = CombatAnalyst.run_lua

    def test_clock_calibration_midnight_and_unknown_units(self):
        rows = self.run_lua('''
            local game=100
            local server={year=2026,month=12,day=31,hour=23,min=59,sec=59}
            X2Time={GetGameTime=function() return game end, GetServerTime=function() return server end}
            tick(500)
            game,server=635,{year=2027,month=1,day=1,hour=0,minute=0,second=30}
            tick(30000)
            server={year=2027,month=1,day=1,hour=0,min=0,sec=20}
            tick(30000)
            server=nil
            tick(30000)
            tick(30000)
        ''')
        server = [r for r in rows if r.get('method')=='GetServerTime' and r['kind']=='clock_calibration']
        self.assertEqual([r['status'] for r in server], ['baseline','ok','clock_went_backwards','nil'])
        self.assertEqual((server[1]['interval_ms'],server[1]['reference_elapsed_ms'],server[1]['drift_ms']),
                         (30000,31000,1000))
        game = [r for r in rows if r.get('method')=='GetGameTime' and r['kind']=='clock_calibration']
        self.assertEqual((game[1]['status'],game[1]['delta_raw']), ('unknown_unit',535))
        self.assertNotIn('drift_ms', game[1])

    def test_audit_metatable_lists_names_without_invoking_them(self):
        rows = self.run_lua('''
            X2Loot=setmetatable({}, {__index={GetObserved=function() forbidden=true end}})
            X2Action=setmetatable({}, {__index=function() forbidden=true end})
            X2Mate=setmetatable({}, {__metatable='hidden'})
            X2Trial={}
            click('ACA_Audit')
            advance(8500)
            assert(not forbidden)
        ''')
        methods = {r['object']:r for r in rows if r['kind']=='api_audit' and r.get('stage')=='methods'}
        self.assertEqual(methods['X2Loot']['methods'], {'1':'GetObserved'})
        self.assertEqual(methods['X2Loot']['method_source'], 'metatable_index')
        self.assertEqual(methods['X2Action']['status'], 'index_function')
        self.assertEqual(methods['X2Mate']['status'], 'metatable_protected')
        self.assertEqual(methods['X2Trial']['status'], 'empty')
        self.assertTrue(any(r.get('stage')=='done' for r in rows if r['kind']=='api_audit'))

    def test_automatic_end_flush_retries_and_session_summaries(self):
        self.run_lua('''
            local writer,save=io.open,ADDON.SaveData
            local reject=true
            io.open=function(path,mode)
                if path=='ArcheRage_CombatAnalyst.jsonl' then return nil,'fixture blocks file' end
                return writer(path,mode)
            end
            ADDON.SaveData=function(self,key,data)
                if reject then reject=false; return false end
                return save(self,key,data)
            end
            events.COMBAT_MSG('me','SPELL_DAMAGE','Boss','Player',90,'Attack','PHYSICAL',180,nil,'HIT')
            advance(11500)
        ''')

        def recovery_rows():
            return [json.loads(bytes.fromhex(packet[6:-6])) for packet in self.saved
                    if packet.startswith('ACA02_') and packet.endswith('_END02')]

        ends = [r for r in recovery_rows() if r['kind']=='end']
        self.assertEqual([(r['reason'],r['damage_in']) for r in ends], [('idle_10s',180)])
        summary, = [r for r in recovery_rows() if r['kind']=='fight_summary']
        self.assertEqual((summary['seq'], summary['damage_in']), (ends[0]['seq']+1, 180))
        self.run_lua('click("ACA_Save"); events.LEAVING_WORLD_STARTED()')
        summaries = [r for r in recovery_rows() if r['kind']=='session_summary']
        self.assertEqual([r['reason'] for r in summaries], ['manual_save','leaving_world'])
        self.assertTrue(all(r['fights']==1 and r['damage_in']==180 and r['outcomes']['unknown']==1 for r in summaries))

    def test_report_caps_history_and_exports_frozen_snapshot(self):
        self.run_lua('''
            for i=1,3100 do
                events.COMBAT_MSG('me','TEST_CONTEXT','Boss','Player',0,'Context')
                if i%100==0 then tick(2000) end
            end
            events.COMBAT_MSG('me','SPELL_DAMAGE','Boss','Player',90,'Attack','PHYSICAL',100,nil,'HIT')
            click('ACA_Report')
            events.COMBAT_MSG('me','SPELL_DAMAGE','Boss','Player',90,'Late','PHYSICAL',101,nil,'HIT')
            advance(13000)
        ''')
        parts = [packet.split(';') for packet in self.saved]
        self.assertGreater(len(parts), 2)
        total, length = int(parts[0][3]), int(parts[0][4])
        self.assertEqual(len(parts), total)
        self.assertEqual([int(part[2]) for part in parts], list(range(1,total+1)))
        data = b''.join(bytes.fromhex(part[5]) for part in parts)
        self.assertEqual(len(data), length)
        self.assertLessEqual(length, 8_000_000)
        head, *snapshot = [json.loads(line) for line in data.splitlines()]
        self.assertEqual(head['rows'], len(snapshot))
        self.assertGreater(head['rows'], 3000)
        self.assertEqual(head['trimmed'], 0)
        self.assertEqual([r['amount'] for r in snapshot if r['kind']=='event'], [100])
        self.assertFalse(any(r['kind']=='end' for r in snapshot))


class CombatAnalyst035(unittest.TestCase):
    setUp = CombatAnalyst.setUp
    run_lua = CombatAnalyst.run_lua

    def report(self):
        parts = [packet.split(';') for packet in self.saved if packet.startswith('ACR1;')]
        self.assertEqual(len(parts), int(parts[0][3]))
        data = b''.join(bytes.fromhex(part[5]) for part in parts)
        return len(data), [json.loads(line) for line in data.splitlines()]

    def test_retains_five_whole_fights_and_links_equipment(self):
        stream = self.run_lua('''
            widgets.ACA_ManualFields.GetText=function() return 'report_max_fights=5\\neffects_interval_seconds=1' end
            click('ACA_ManualApply')
            local targetHp,playerHp,mana,buff=1000,27000,5000,10
            X2Unit.GetUnitId=function() return 'boss' end
            X2Unit.UnitHealth=function(_,who) if who=='target' then return targetHp end return playerHp end
            X2Unit.UnitMaxHealth=function(_,who) return who=='target' and 1000 or 31000 end
            X2Unit.UnitMana=function(_,who) if who=='player' then return mana end end
            X2Unit.UnitBuffCount=function(_,who) return who=='player' and 1 or 0 end
            X2Unit.UnitBuff=function() return {id=buff} end
            X2Unit.UnitDeBuffCount=function() return 0 end
            advance(10000)
            for fight=1,7 do
                if fight==4 then
                    gear[17]=1003
                    events.UNIT_EQUIPMENT_CHANGED()
                    advance(4000)
                end
                targetHp,playerHp,mana,buff=1000,27000,5000,10
                events.COMBAT_MSG('boss','SPELL_DAMAGE','Player','Boss',42,'Attack',0,300,0,'CRITICAL')
                events.BUFF_UPDATE('create','character')
                events.DEBUFF_UPDATE('destory','character')
                events.BUFF_UPDATE('other','character')
                advance(1200)
                buff=20
                playerHp,mana=25000,4300
                events.COMBAT_MSG('player','SPELL_DAMAGE','Boss','Player',42,'Attack',0,200,0,'HIT')
                events.COMBAT_MSG('player','SPELL_HEALED','Player','Player',43,'Heal',0,80)
                advance(600)
                targetHp=0
                events.COMBAT_MSG('boss','SPELL_DAMAGE','Player','Boss',42,'Attack',0,700,0,'HIT')
                events.UNIT_DEAD('boss')
                advance(11000)
            end
            click('ACA_Report')
            advance(5000)
        ''')
        _, (head, *rows) = self.report()
        self.assertEqual((head['version'], head['trimmed_fights'], head['fights']), ('0.3.5', 2, 5))
        self.assertEqual(head['rows'], len(rows))
        self.assertEqual([r['seq'] for r in rows], sorted(r['seq'] for r in rows))
        self.assertEqual({r['fight'] for r in rows if 'fight' in r}, set(range(3, 8)))
        snapshots = {r['equipment_hash']: r for r in rows if r['kind']=='equipment'}
        self.assertEqual(len(snapshots), 2)
        self.assertEqual(sum(r['kind']=='skill_catalog' for r in rows), 3)
        for fight in range(3, 8):
            exported = [r for r in rows if r.get('fight')==fight]
            self.assertEqual(exported, [r for r in stream if r.get('fight')==fight])
            summary, = [r for r in exported if r['kind']=='fight_summary']
            for field, value in {'target':'Boss','target_id':'boss','target_max_hp':1000,'duration_ms':1800,
                                 'damage_out':1000,'dps':556,'crits':1,'crit_rate':0.5,
                                 'damage_in':200,'heal_out':80,'heal_received':80,'min_hp':25000,'min_mana':4300,
                                 'outcome':'target_killed','buff_update_count':1,'debuff_update_count':1}.items():
                self.assertEqual(summary[field], value, field)
            self.assertEqual(summary['end_ms']-summary['start_ms'], summary['duration_ms'])
            self.assertEqual(snapshots[summary['equipment_hash']]['gear']['17']['item_type'], 1002 if fight==3 else 1003)
            for kind in ('profile', 'equipment', 'evolving'):
                self.assertTrue(any(r['kind']==kind and r['equipment_hash']==summary['equipment_hash'] for r in rows))
            aura_events = [r for r in exported if r.get('event') in ('BUFF_UPDATE', 'DEBUFF_UPDATE')]
            self.assertEqual([r['args']['1'] for r in aura_events], ['other'])
            buffs = [r for r in exported if r['kind']=='effects' and r['unit']=='player' and r['group']=='Buff']
            self.assertEqual([r['items']['1']['id'] for r in buffs[:3]], [10, 10, 20])
            self.assertTrue(all(b['ms']-a['ms']>=1000 for a,b in zip(buffs,buffs[1:]) if a['items']==b['items']))

    def test_oversized_fight_leaves_no_fragment_and_protects_session_data(self):
        stream = self.run_lua('''
            widgets.ACA_ManualFields.GetText=function() return 'report_max_bytes=40000' end
            click('ACA_ManualApply')
            advance(10000)
            for i=1,400 do
                events.COMBAT_MSG('boss','SPELL_DAMAGE','Player','Boss',42,'Attack',0,4)
            end
            advance(10500)
            events.COMBAT_MSG('boss','SPELL_DAMAGE','Player','Boss',42,'Attack',0,'unreadable')
            click('ACA_Save')
            click('ACA_Report')
            advance(10000)
        ''')
        size, (head, *rows) = self.report()
        self.assertLessEqual(size, 40000)
        self.assertEqual(head['trimmed_fights'], 1)
        self.assertTrue(any(r['kind']=='fight_summary' and r['fight']==1 for r in stream))
        self.assertFalse(any(r.get('fight')==1 for r in rows))
        self.assertTrue({'profile','equipment','evolving','skill_catalog'} <= {r['kind'] for r in rows})
        summary, = [r for r in rows if r['kind']=='fight_summary']
        self.assertEqual(summary['outcome'], 'interrupted')
        for field in ('min_mana','target_max_hp','damage_out','dps','crit_rate'):
            self.assertIsNone(summary[field])
            self.assertIn(field, summary['unavailable'])

    def test_queue_and_report_overflow_keep_all_rows_of_latest_fight(self):
        stream = self.run_lua('''
            widgets.ACA_ManualFields.GetText=function() return 'report_max_fights=1\\nreport_max_bytes=40000' end
            click('ACA_ManualApply')
            advance(10000)
            events.COMBAT_MSG('boss','SPELL_DAMAGE','Player','Boss',42,'Old',0,1,0,'HIT')
            click('ACA_Save')
            local open,save=io.open,ADDON.SaveData
            rejectWrites=true
            io.open=function(path,mode)
                if rejectWrites and path=='ArcheRage_CombatAnalyst.jsonl' then return nil,'fixture blocks file' end
                return open(path,mode)
            end
            ADDON.SaveData=function(self,key,data)
                if rejectWrites and key:find('combat_analyst_recovery_v2_',1,true)==1 then return false end
                return save(self,key,data)
            end
            for i=1,3205 do
                events.COMBAT_MSG('boss','SPELL_DAMAGE','Player','Boss',42,'Latest',0,i,0,'HIT')
            end
            click('ACA_Save')
            assert(widgets.ACA_LastError.text:find('повтор записи',1,true))
            assert(widgets.ACA_Counters.text:find('lost=0',1,true))
            click('ACA_Report')
            rejectWrites=false
            tick(1)
            assert(widgets.ACA_LastError.text=='last_error=—')
            advance(12000)
        ''')
        size, (head, *rows) = self.report()
        self.assertGreater(size, 40000)
        self.assertEqual((head['lost'], head['trimmed_fights'], head['byte_limit_status']), (0, 1, 'latest_fight'))
        self.assertIn('SaveData returned false', head['last_error'])
        self.assertGreater(head['pending_rows'], 3000)
        self.assertEqual(head['rows'], len(rows))
        latest = [r for r in rows if r.get('fight')==2]
        self.assertFalse(any(r.get('fight')==1 for r in rows))
        self.assertEqual(head['trimmed'], sum(r.get('fight')==1 for r in stream))
        self.assertEqual(latest, [r for r in stream if r.get('fight')==2])
        self.assertEqual([r['amount'] for r in latest if r['kind']=='event'], list(range(1, 3206)))
        self.assertEqual([r['kind'] for r in latest[-2:]], ['end','fight_summary'])

    def test_retry_resumes_from_unacknowledged_packets_on_next_tick(self):
        self.run_lua('''
            local open,save=io.open,ADDON.SaveData
            local recovered,blocked,reportTries=0,0,0
            io.open=function(path,mode)
                if path=='ArcheRage_CombatAnalyst.jsonl' then return nil,'fixture blocks file' end
                return open(path,mode)
            end
            ADDON.SaveData=function(self,key,data)
                if key:find('combat_analyst_recovery_v2_',1,true)==1 then
                    if recovered==1 and blocked<2 then blocked=blocked+1; return false end
                    recovered=recovered+1
                else
                    reportTries=reportTries+1
                    if reportTries==1 then return false end
                end
                return save(self,key,data)
            end
            for i=1,110 do events.COMBAT_MSG('boss','SPELL_DAMAGE','Player','Boss',42,'Hit',0,i,0,'HIT') end
            click('ACA_Save')
            assert(recovered==1 and blocked==2)
            click('ACA_Report')
            assert(reportTries==1)
            tick(1)
            assert(recovered>1 and reportTries==2)
            advance(2000)
        ''')
        recovered = [json.loads(bytes.fromhex(packet[6:-6])) for packet in self.saved if packet.startswith('ACA02_')]
        self.assertEqual(len({r['seq'] for r in recovered}), len(recovered))
        self.assertEqual([r['amount'] for r in recovered if r['kind']=='event'], list(range(1,111)))
        self.assertTrue({'fight_summary','checkpoint','session_summary'} <= {r['kind'] for r in recovered})
        _, (head, *rows) = self.report()
        self.assertEqual(head['lost'], 0)
        self.assertEqual([r['kind'] for r in rows].count('fight_summary'), 1)

    def test_bridge_limit_keeps_latest_summary_if_full_file_fails(self):
        stream = self.run_lua('''
            local open=io.open
            io.open=function(path,mode)
                if mode=='wb' then return nil,'fixture blocks full report file' end
                return open(path,mode)
            end
            advance(10000)
            local padding=string.rep('x',4096)
            for i=1,1010 do
                events.COMBAT_MSG('boss','SPELL_DAMAGE','Player','Boss',42,'Hit',0,1,0,'HIT',padding,padding)
            end
            click('ACA_Save')
            click('ACA_Report')
            advance(3000)
        ''')
        size, (head, *rows) = self.report()
        self.assertLessEqual(size, 8_000_000)
        self.assertEqual((head['status'], head['error'], head['lost']), ('partial_export','report_exceeds_bridge_limit',0))
        self.assertGreater(head['omitted_rows'], 1010)
        self.assertEqual([r['kind'] for r in rows if r.get('fight')==1], ['start','fight_summary'])
        self.assertEqual(sum(r['kind']=='event' and r.get('fight')==1 for r in stream), 1010)
        self.assertTrue({'profile','equipment','evolving','skill_catalog'} <= {r['kind'] for r in rows})


if __name__=='__main__':
    unittest.main()
