-- Live, read-only market observations for a single scan.
AE_Market = {}
local M=AE_Market
local function number(v)
 local n=tonumber(v)
 if n and n>=0 and n%1==0 and n<=9007199254740991 then return n end
end
local function money(v) return string.format('%.4f',v/10000) end
function M.new()
 return {ranges={{lo=0,hi=125}},page=1,age=0,clock=0,phase='send',seen={},books={},recipes={},checked={},pages=0,holes=0,count=0,recipeCount=0}
end
function M.observe(s,r)
 if s.seen[r.articleId] then return end
 s.seen[r.articleId]=true
 local key=r.itemType..':'..r.grade
 local b=s.books[key]
 if not b then
  b={name=r.name,id=r.itemType,grade=r.grade,lots={}};s.books[key]=b
 end
 b.lots[#b.lots+1]={id=r.articleId,p=tonumber(r.directPriceStr),q=r.stackCount,t=s.clock}
 s.count=s.count+1
end
