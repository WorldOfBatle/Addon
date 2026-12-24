AE_Trading={}
local T=AE_Trading

-- Gregorian day number and seconds in server time. No dependency on os.time.
function T.seconds(stamp)
 local y,m,d,h,mi,s=tostring(stamp):match('^(%d+)%-(%d+)%-(%d+) (%d+):(%d+):(%d+)$')
 if not y then return end
 y=tonumber(y);m=tonumber(m)
 if m<=2 then y=y-1;m=m+12 end
 return (((365*y+math.floor(y/4)-math.floor(y/100)+math.floor(y/400)+math.floor((153*(m-3)+2)/5)+tonumber(d))*24+h)*60+mi)*60+s
end

function T.checkpoint(s,db,now)
 if s.focus or s.verifySet then return end
 db.cursor={schema44=2,results45=s.results45,old44=s.old44,extra44=s.extra44,checked44=s.checked44,failed44=s.failed44,splits44=s.splits44,recovery44=s.recovery44,ranges=s.ranges,page=s.page,total=s.totalRanges,completed=s.completed,holes=s.holes,softEnds=s.softEnds,softPages461=s.softPages461,
  pages=s.pages,missed=s.missed,again=s.again,fingerprints=s.fingerprints,time=now,
  lots471=s.lots471,types471=s.types471,legacyCursor471=s.legacyCursor471,
  timing471=s.timing471,elapsed471=s.elapsed471,catalogRetries471=s.catalogRetries471,catalogStarted471=s.catalogStarted471}
end

function T.restore(s,db,now)
 local c=db.cursor
 if not c or not T.seconds(c.time) or not T.seconds(now) or T.seconds(now)-T.seconds(c.time)>5400 or T.seconds(now)<T.seconds(c.time) then return false end
 s.results45=c.results45 or {};s.extra44=c.extra44;s.failed44=c.failed44 or {};s.checked44=c.checked44 or {};s.splits44=c.splits44;s.recovery44=c.recovery44
 s.ranges=c.ranges;s.page=c.page;s.totalRanges=c.total;s.completed=c.completed;s.holes=c.holes;s.pages=c.pages
 s.missed=c.missed;s.again=c.again or {};s.fingerprints=c.fingerprints or {}
 s.softEnds=c.softEnds;s.softPages461=c.softPages461;s.resumed461=true
 s.legacyCursor471=c.legacyCursor471 or not c.lots471 or not c.types471
 s.lots471=c.lots471 or {};s.types471=c.types471 or {}
 s.timing471=c.timing471 or {};s.elapsed471=c.elapsed471 or 0
 s.catalogRetries471=c.catalogRetries471;s.catalogStarted471=c.catalogStarted471
 s.records=db.wideLots or {}
 for _,r in ipairs(s.records) do
  s.clock=-1000*(T.seconds(now)-(T.seconds(r.time) or 0))
  AE_Market.observe(s,r)
  if not s.pricedIds[r.itemType] then s.pricedIds[r.itemType]=true;s.types=(s.types or 0)+1 end
 end
 s.clock=0
 return true
end
