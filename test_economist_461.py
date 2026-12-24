"""Local checks (Python + lupa.lua51). Does not access or modify the game process."""
import importlib.util
import unittest
import zlib
from pathlib import Path

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parent / 'ArcheRageEconomist'
DESK = ROOT.parents[2] / 'ArcheRageEconomistDesk'


class Economist461(unittest.TestCase):
    def setUp(self):
        self.lua = LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute((ROOT / 'report.lua').read_text(encoding='utf-8'))
        self.report = self.lua.globals().AE_Report

    def test_wallet_and_binding(self):
        self.assertEqual(self.report.wallet(), (None, None, None))
        self.lua.execute('''
        X2Util={GetMyMoneyString=function() return '18760000' end}
        X2Player={GetGlobalLaborPower=function() return 5000 end,
          GetMaxLaborPower=function() return 5000 end, IsUsingLocalLaborPower=function() return true end,
          GetLocalLaborPower=function() return 1240 end, GetMaxLocalLaborPower=function() return 2000 end}
        ''')
        self.assertEqual(self.report.wallet(), (18760000, 6240, 7000))
        missing = self.lua.table()
        self.assertEqual(self.report.auctionable(missing, 67, self.lua.table(soul_bound=1)), ('false', 'soul_bound'))
        self.assertEqual(self.report.auctionable(missing, 1, self.lua.table(sellable=True)), ('unknown', 'no_auction_check'))

    def test_soft_end_and_coverage(self):
        for args, expected in [((50, 2, True), True), ((50, 1, True), False),
                               ((49, 2, True), False), ((50, 2, False), False)]:
            self.assertEqual(self.report.softEnd(*args), expected)
        def scan(ids, **other):
            return self.lua.table(observed=self.lua.table_from(dict.fromkeys(ids, True)),
                                  count=len(ids), holes=0, finished=True, **other)
        _, first = self.report.coverage(scan('abc'), None, 'old')
        text, _ = self.report.coverage(scan('bcde'), first, 'new')
        self.assertIn('unique=4 priced=4', text)
        self.assertIn('added=2 removed=1', text)
        text, snapshot = self.report.coverage(scan('xy', resumed461=True), first, 'resumed')
        self.assertIsNone(snapshot)
        self.assertNotIn('previous=', text)

    def test_history_dates_and_outlier(self):
        self.lua.execute('''
        X2Auction={GetMarkerPricePeriod=function()
          local dates={}; for i=1,14 do dates[i]={year=2026,month=12,day=21-i} end; return dates
        end}
        ''')
        rows = self.lua.table_from([self.lua.table(day=i*100, min=100, max=200, volume=2)
                                   for i in range(1, 15)])
        rows[14].max = 10000
        self.report.historyDates(rows)
        self.assertEqual(rows[1].date461, '2026-12-07')
        self.assertEqual(self.report.historyStats(rows), ('2026-12-20', 'dated', 7, 1100, 1100, 100))

    def test_control_export(self):
        exports = sorted((DESK/'Exports').glob('AE_full_20261220204700-*.txt'))
        if not exports:
            self.skipTest('Control export is not installed')
        candidates = []
        history = []
        for line in exports[0].read_text(encoding='utf-8-sig').splitlines():
            f = line.split(';')
            if f[0] == 'AEB':
                row = self.lua.table(stackCount=int(f[6]), bidPriceStr=f[7], directPriceStr=f[8])
                if self.report.minBid(row):
                    candidates.append(int(f[8]))
            elif f[0] == 'AEH' and f[2:4] == ['15983', '2']:
                history.append(self.lua.table(day=int(f[7]), min=int(f[8]), max=int(f[9]), volume=int(f[10])))
        self.assertEqual((len(candidates), candidates.count(0)), (108, 6))
        self.assertGreaterEqual(self.report.historyStats(self.lua.table_from(history))[-1], 10)

    def load_addon(self):
        self.lua.execute('''
        local noop=function() end
        store={}; writes={}
        ADDON={ImportAPI=noop,ImportObject=noop,ChatLog=noop,AddEscMenuButton=noop,
          SaveData=function(_,key,value) writes[#writes+1]=key; return true end,
          LoadData=function() return store end,RegisterContentTriggerFunc=function(_,_,f) trigger=f end}
        X2Time={GetServerTime=function() return {year=2026,month=12,day=20,hour=20,min=47,sec=0} end}
        function up(fn,key,new)
          for i=1,100 do
            local n,v=debug.getupvalue(fn,i); if not n then break end
            if n==key then if new then debug.setupvalue(fn,i,new) end; return v end
          end
          error('upvalue: '..key)
        end
        ''')
        for name in (ROOT/'toc.g').read_text().splitlines():
            self.lua.execute((ROOT/name).read_text(encoding='utf-8-sig'))

    def test_scan_saves_only_on_stop_or_completion(self):
        self.load_addon()
        self.lua.execute('''
        local ui=up(up(trigger,'f'),'createUI')
        local start,stop,full=up(ui,'startWide'),up(ui,'stopBatch'),up(ui,'fullReport')
        local function walletSlot()
          return {Capacity=function() return 1 end, CountItems=function() return 1 end,
            ItemStack=function() return 1 end, GetBagItemInfo=function() return {name='Test',itemType=7,itemGrade=0} end}
        end
        X2Bag=walletSlot(); X2Bank=walletSlot()
        start(); assert(#writes==0)
        stop('pause'); assert(#writes==1 and writes[1]=='AE_market_pages_v2' and store.cursor)
        start(); assert(#writes==1)
        local pending=up(start,'batch'); pending.finished=true
        stop('done'); assert(not store.cursor)
        assert(writes[2]=='AE_market_pages_v2' and #writes>2)
        assert(store.inventory.bag and store.inventory.bank)
        for i=3,#writes do assert(writes[i]:match('^AE_report_chunk_')) end

        X2Store={GetProductionZoneGroups=function() return {1} end,
          GetSellableZoneGroups=function() local r={}; for i=1,13 do r[i]=i end; return r end,
          GetSpecialtyRatioBetween=function() return true end}
        local before=#writes
        AE_Routes.start(store,function() return '2026-12-20 20:47:00' end,function() full(false,true) end)
        for i=1,13 do
          AE_Routes.tick(2300)
          AE_Routes.receive({{itemType=7,ratio=100}},'2026-12-20 20:47:00')
          assert(#writes==before)
        end
        AE_Routes.tick(2300)
        assert(writes[before+1]=='AE_market_pages_v2')
        for i=before+2,#writes do assert(writes[i]:match('^AE_report_chunk_')) end
        ''')

    def test_lua_export_and_archive_compatibility(self):
        self.load_addon()
        rows = self.lua.execute('''
        local full=up(up(up(trigger,'f'),'createUI'),'fullReport')
        local lines=up(full,'allLines')
        up(lines,'bidBook',{a={time='2026-12-20 20:47:00',itemType=7,grade=0,name='Test',stackCount=1,
          bidPriceStr='5',directPriceStr='10',left44=60}})
        return lines()
        ''')
        rows = list(rows.values())
        self.assertIn('AEB;2026-12-20 20:47:00;7;0;Test;a;1;5;10;60;1;END', rows)
        self.assertTrue(any('ECONOMIST version=4.6.1 auctionFee=0.05' in r for r in rows))
        self.assertTrue(any('WALLET goldCopper=unknown labor=unknown maxLabor=unknown' in r for r in rows))
        spec = importlib.util.spec_from_file_location('archive', DESK/'Archive.py')
        archive = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(archive)
        rows.append('AEB;2026-12-20 20:47:00;7;0;Old;b;1;5;10;END')
        def framed(records):
            raw = '\n'.join(records).encode()
            ident = f'20261220204700-{len(records)}-1-{zlib.adler32(raw)}'
            return b'\n'.join([f'AEP;{ident};1;1;{len(records)};END'.encode(), raw,
                               f'AEZ;{ident};1;{len(records)};END'.encode()])
        self.assertEqual(archive.parse(framed(rows))[1], rows)
        with self.assertRaises(ValueError):
            archive.parse(framed(['AEB;2026-12-20 20:47:00;7;0;Bad;c;1;5;10;?;2;END']))


if __name__ == '__main__':
    unittest.main()