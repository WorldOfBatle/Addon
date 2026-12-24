-- Compact working states. Prices are integer copper and all purchases are whole lots.
local P={}
AE_Planner=P
local function copy(t) local r={};for k,v in pairs(t) do r[k]=v end;return r end
local function blank() return {cost=0,lp=0,lots={},steps={},spare={},stock={},value=0} end
local function clone(t) return {cost=t.cost,lp=t.lp,lots=copy(t.lots),steps=copy(t.steps),spare=copy(t.spare),stock=copy(t.stock),value=t.value} end
local function buy(t,b,l) t.cost=t.cost+l.p;t.lots[l.id]={id=l.id,p=l.p,q=l.q,name=b.name} end
local function purchase(b,qty,t)
 if not b then return end
 local fill=clone(t);local amount,single=0,nil
 for _,l in ipairs(b.lots) do if not t.lots[l.id] then
  if amount<qty then buy(fill,b,l);amount=amount+l.q end
  if l.q>=qty and (not single or l.p<single.p) then single=l end
 end end
 if amount<qty then return end
 if single and single.p<fill.cost-t.cost then fill=clone(t);buy(fill,b,single);amount=single.q end
 fill.spare[b.id]=(fill.spare[b.id] or 0)+amount-qty
 return fill
end
local function craft(ctx,r,runs,t,depth,path)
 ctx.calls=(ctx.calls or 0)+1
 if ctx.calls>256 or t.lp+r.lp*runs>ctx.maxLP or depth>5 or path[r.out] then return end
 path[r.out]=true
 local result=clone(t);result.cost=result.cost+r.fee*runs;result.lp=result.lp+r.lp*runs
 for _,id in ipairs(r.inputIds) do
  local required=r.inputs[id]*runs;local used=math.min(required,result.spare[id] or 0)
  required=required-used;result.spare[id]=(result.spare[id] or 0)-used
  if required>0 then
   local book=ctx.unique[id]
   local best=purchase(book,required,result)
   local available=(ctx.stock[id] or 0)-(result.stock[id] or 0)
   if book and book.grade==0 and available>0 then
    local take=math.min(required,available)
    local own=clone(result)
    own.stock[id]=(own.stock[id] or 0)+take
    own.value=own.value+math.ceil(take*book.lots[1].p/book.lots[1].q*(1-ctx.fee))
    if take<required then own=purchase(book,required-take,own) end
    if own and own.cost<=ctx.bank and (not best or best.cost>ctx.bank or own.cost+own.value<=best.cost+best.value) then best=own end
   end
   if depth<5 then for _,sub in ipairs(ctx.recipes[id] or {}) do
    local n=math.ceil(required/sub.qty);local made=craft(ctx,sub,n,result,depth+1,path)
    if made and made.cost<=ctx.bank and (not best or best.cost>ctx.bank or made.cost+made.value<best.cost+best.value or (made.cost+made.value==best.cost+best.value and made.lp<best.lp)) then
     made.spare[id]=(made.spare[id] or 0)+n*sub.qty-required;best=made
    end
   end end
   if not best or best.cost>ctx.bank then path[r.out]=nil;return end
   result=best
  end
 end
 path[r.out]=nil;result.steps[#result.steps+1]={id=r.id,name=ctx.names[r.out] or tostring(r.out),n=runs}
 return result
end
local function byGain(a,b) if a.gain==b.gain then return a.cost<b.cost end;return a.gain>b.gain end
function P.choices(s,bank,fee,hist,date)
 local ctx={bank=bank,stock=s.stock or {},maxLP=s.maxLP or math.huge,fee=fee,unique={},recipes={},names={}};local fresh={}
 for k,b in pairs(s.books) do
  local valid=#b.lots>0
  for _,l in ipairs(b.lots) do if not s.discovery and s.clock-l.t>300000 then valid=false;break end end
  if valid then
   table.sort(b.lots,function(a,c) if a.p/a.q==c.p/c.q then return a.id<c.id end;return a.p/a.q<c.p/c.q end)
   fresh[k]=b;ctx.names[b.id]=b.name
   if ctx.unique[b.id]==nil then ctx.unique[b.id]=b else ctx.unique[b.id]=false end
  end
 end
 for _,r in pairs(s.recipes) do
  local b=ctx.unique[r.out]
  if (b and (r.grade==nil or r.grade==b.grade)) or (b==nil and r.grade~=nil) then
   ctx.recipes[r.out]=ctx.recipes[r.out] or {};table.insert(ctx.recipes[r.out],r)
  end
  r.inputIds={};for id in pairs(r.inputs) do table.insert(r.inputIds,id) end;table.sort(r.inputIds)
 end
 local groups,watch={},{}
 for key,b in pairs(fresh) do
  local history=hist[key];local ref,cap
  if history and type(history.time)=="string" and history.time:sub(1,10)==date then ref,cap=AE_Market.history(history) end
  local options={}
  local function offer(t,q,target)
   if not t or t.cost>bank or target<=0 or (cap and q>cap) then return end
   local gain=math.floor(q*target*(1-fee))-t.cost-t.value
   if gain>0 then options[#options+1]={id=b.id,name=b.name,grade=b.grade,stock=copy(t.stock),value=t.value,cost=t.cost,qty=q,target=target,lp=t.lp,gain=gain,lots=copy(t.lots),steps=t.steps} end
  end
  local t,q=blank(),0
  for i,l in ipairs(b.lots) do
   buy(t,b,l);q=q+l.q
   if t.cost>bank or (cap and q>cap) then break end
   local nx=b.lots[i+1];if not nx and not ref then break end
   offer(t,q,math.floor(math.min(ref or math.huge,nx and nx.p/nx.q-1 or math.huge)))
  end
  -- Smaller stacks can command a premium. Size-specific sales are unavailable,
  -- so this strategy is a watch item even when aggregate demand is strong.
  if ref and cap then
   local bulk=b.lots[1]
   local smallPrice,pack
   for _,lot in ipairs(b.lots) do
    if lot.q*4<=bulk.q and (not smallPrice or lot.p/lot.q<smallPrice) then
     smallPrice=lot.p/lot.q;pack=lot.q
    end
   end
   if smallPrice and bulk.q<=cap and bulk.p<=bank then
    local target=math.floor(math.min(ref,smallPrice-1))
    local gain=math.floor(bulk.q*target*(1-fee))-bulk.p
    if gain>0 then
     local order=blank();buy(order,b,bulk)
     watch[#watch+1]={id=b.id,name=b.name,grade=b.grade,cost=bulk.p,qty=bulk.q,
      target=target,lp=0,gain=gain,lots=order.lots,steps={},pack=pack}
    end
   end
  end
  for _,r in ipairs(ctx.recipes[b.id] or {}) do
   local limit=math.min(100,math.floor((cap or 100*r.qty)/r.qty));local tried={}
   for _,n in ipairs({1,2,3,5,10,20,50,100,limit}) do if n>0 and n<=limit and not tried[n] then
    tried[n]=true;ctx.calls=0;offer(craft(ctx,r,n,blank(),1,{}),n*r.qty,math.floor(math.min(ref or math.huge,b.lots[1].p/b.lots[1].q-1)))
   end end
  end
  if #options>0 then
   table.sort(options,byGain)
   if ref then
    if #options>24 then
     local sample={};for i=0,23 do sample[#sample+1]=options[1+math.floor(i*(#options-1)/23)] end
     options=sample
    end
    groups[#groups+1]=options
   else watch[#watch+1]=options[1] end
  end
 end
 table.sort(watch,byGain);table.sort(groups,function(a,b)return byGain(a[1],b[1]) end)
 return groups,watch
end
function P.allocate(groups,bank,maxLP,stock,maxItems)
 local empty={cost=0,gain=0,lp=0,items={},used={},stock={}}
 local pool={empty}
 for _,opts in ipairs(groups) do
  local nextPool={}
  for _,old in ipairs(pool) do
   nextPool[#nextPool+1]=old
   for _,r in ipairs(opts) do
    local fits=#old.items<(maxItems or math.huge) and old.cost+r.cost<=bank and old.lp+r.lp<=(maxLP or math.huge)
    if fits then for id in pairs(r.lots) do if old.used[id] then fits=false;break end end end
    if fits then for id,q in pairs(r.stock or {}) do
     if q+(old.stock[id] or 0)>((stock or {})[id] or 0) then fits=false;break end
    end end
    if fits then
     local n={cost=old.cost+r.cost,gain=old.gain+r.gain,lp=old.lp+r.lp,items=copy(old.items),used=copy(old.used),stock=copy(old.stock)}
     for id,q in pairs(r.stock or {}) do n.stock[id]=(n.stock[id] or 0)+q end
     n.items[#n.items+1]=r;for id in pairs(r.lots) do n.used[id]=true end;nextPool[#nextPool+1]=n
    end
   end
  end
  if #nextPool>64 then
   table.sort(nextPool,byGain);pool={};local seen={}
   for i=1,32 do pool[#pool+1]=nextPool[i];seen[nextPool[i]]=true end
   table.sort(nextPool,function(a,b)return a.gain/math.max(1,a.cost)>b.gain/math.max(1,b.cost) end)
   for _,v in ipairs(nextPool) do if not seen[v] then pool[#pool+1]=v end;if #pool>=63 then break end end
   pool[#pool+1]=empty
  else pool=nextPool end
 end
 table.sort(pool,byGain);return pool[1]
end
