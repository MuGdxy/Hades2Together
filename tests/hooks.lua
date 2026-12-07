-- The retail wrapper registry (src/hack/hooks.lua, audit A X5): one layer per
-- retail global, a fixed order by explicit priority, removable, and the same
-- after any number of hot reloads (the module loaded again, the registry kept).
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end

local function load()
  return assert(loadfile("src/hack/hooks.lua", "t", setmetatable({}, { __index = _G })))()
end

local Hooks = load()
local log = {}
local g = {}
local function retailDamage(victim, amount) log[#log + 1] = "retail"; return victim .. ":" .. amount end
g.Damage = retailDamage
local function tracer(tag)
  return function(nextFn, ...)
    log[#log + 1] = tag
    return nextFn(...)
  end
end
local function run(...)
  for i = #log, 1, -1 do log[i] = nil end
  local result = g.Damage(...)
  return table.concat(log, ">"), result
end

-- 1. Order by priority, not by registration order; ties by owner name.
local reg = Hooks.new()
Hooks.set(reg, g, "Damage", "seatDown", tracer("down"))
Hooks.set(reg, g, "Damage", "worldView", tracer("view"))
Hooks.set(reg, g, "Damage", "seatContext", tracer("ctx"))
Hooks.set(reg, g, "Damage", "zeta", tracer("zeta"), 50)
local order, result = run("hero", 5)
eq(order, "ctx>view>zeta>down>retail", "call order")
eq(result, "hero:5", "results pass through")
eq(table.concat(Hooks.chain(reg, "Damage"), ","), "seatContext,worldView,zeta,seatDown", "chain readback")
eq(Hooks.depth(reg, g, "Damage"), 1, "one layer")
eq(Hooks.original(reg, g, "Damage"), retailDamage, "original")

-- 2. Replacing an owner's hook does not add a layer.
Hooks.set(reg, g, "Damage", "worldView", tracer("view2"))
eq((run("hero", 1)), "ctx>view2>zeta>down>retail", "replaced hook")
eq(Hooks.depth(reg, g, "Damage"), 1, "still one layer after replacing")

-- 3. A hook that does not call next refuses the call.
Hooks.set(reg, g, "Damage", "zeta", function() log[#log + 1] = "refuse"; return "refused" end, 50)
local refusedOrder, refused = run("hero", 1)
eq(refusedOrder, "ctx>view2>refuse", "refusing hook stops the chain")
eq(refused, "refused", "refusing hook's result")

-- 4. Removal; the last owner out puts retail back.
Hooks.remove(reg, g, "Damage", "zeta")
eq((run("hero", 1)), "ctx>view2>down>retail", "after removing one owner")
for _, owner in ipairs({ "seatContext", "worldView", "seatDown" }) do Hooks.remove(reg, g, "Damage", owner) end
eq(g.Damage, retailDamage, "retail restored after the last removal")
eq(Hooks.depth(reg, g, "Damage"), 0, "no layer")

-- 5. Hot reload N times: the module is loaded again and every owner syncs
-- its hooks again into the kept registry. Each global keeps one layer and
-- the same order; owners that dropped a name lose it.
g.Damage, g.Kill, g.resume = retailDamage, function() return "kill" end, function() return "resume" end
local retailKill, retailResume = g.Kill, g.resume
reg = Hooks.new()
local function installAll(H, generation)
  H.sync(reg, g, "seatDown", { { "Damage", tracer("down" .. generation) }, { "Kill", tracer("kill") } })
  H.sync(reg, g, "seatContext", { { "resume", tracer("ctx") }, { "Damage", tracer("ctx" .. generation) } })
  H.sync(reg, g, "worldView", { { "Damage", tracer("view" .. generation) } })
end
for generation = 1, 25 do
  local H = load()
  -- Registration order varies with the generation; the call order must not.
  if generation % 2 == 0 then installAll(H, generation)
  else
    H.sync(reg, g, "worldView", { { "Damage", tracer("view" .. generation) } })
    H.sync(reg, g, "seatContext", { { "resume", tracer("ctx") }, { "Damage", tracer("ctx" .. generation) } })
    H.sync(reg, g, "seatDown", { { "Damage", tracer("down" .. generation) }, { "Kill", tracer("kill") } })
  end
  for _, name in ipairs({ "Damage", "Kill", "resume" }) do eq(H.depth(reg, g, name), 1, name .. " layers after reload " .. generation) end
  eq((run("v", generation)), ("ctx%d>view%d>down%d>retail"):format(generation, generation, generation),
    "order after reload " .. generation)
end
eq(Hooks.original(reg, g, "Damage"), retailDamage, "Damage original after 25 reloads")
eq(Hooks.original(reg, g, "Kill"), retailKill, "Kill original after 25 reloads")
eq(Hooks.original(reg, g, "resume"), retailResume, "resume original after 25 reloads")
-- An owner that stops hooking a name in the new code.
Hooks.sync(reg, g, "seatDown", { { "Damage", tracer("down") } })
eq(g.Kill, retailKill, "a name no owner hooks any more is restored")

-- 6. A retail script redefining a global (an import after install) gets
-- wrapped by ensure; the new definition becomes the original, one layer.
local redefined = function(victim) log[#log + 1] = "retail2"; return victim end
g.Damage = redefined
Hooks.ensure(reg, g) -- a step: no redefinition taken outside an import
eq(g.Damage, redefined, "a step leaves a replaced global alone")
Hooks.ensure(reg, g, true) -- the install at the script import
eq(Hooks.depth(reg, g, "Damage"), 1, "one layer after a redefinition")
eq(Hooks.original(reg, g, "Damage"), redefined, "the redefinition is the original")
eq((run("v")), "ctx25>view25>down>retail2", "chain over the redefinition")
eq(reg.n.redefined, 1, "redefinition counted")

-- 7. A name hooked before its global exists attaches once it does.
Hooks.set(reg, g, "UpdateTimers", "seatContext", tracer("timers"))
eq(g.UpdateTimers, nil, "pending until defined")
g.UpdateTimers = function() log[#log + 1] = "retailTimers" end
Hooks.ensure(reg, g)
for i = #log, 1, -1 do log[i] = nil end
g.UpdateTimers()
eq(table.concat(log, ">"), "timers>retailTimers", "pending hook attached")

-- 7b. Someone wraps our dispatcher (a test probe): left on top, never taken
-- as our original (that would make the chain call itself); calls go probe >
-- chain > retail.
local dispatcher = g.Damage
local probe = function(...) log[#log + 1] = "probe"; return dispatcher(...) end
g.Damage = probe
for _ = 1, 3 do Hooks.ensure(reg, g); Hooks.ensure(reg, g, true) end
Hooks.set(reg, g, "Damage", "worldView", tracer("view25"))
eq(g.Damage, probe, "a wrapper over the dispatcher stays on top")
eq(Hooks.original(reg, g, "Damage"), redefined, "the original is still retail")
eq((run("v")), "probe>ctx25>view25>down>retail2", "probe over the chain, no loop")
eq(reg.n.over, 1, "wrapper over the dispatcher counted once")

-- 7c. Multi-layer foreign wrapper (2-layer closure + table-nested closure) over
-- our dispatcher is detected recursively by wrapsDispatcher and left on top by
-- Hooks.ensure(reg, g, true), while a genuine retail redefinition is still re-attached.
local function decorate(fn)
  return function(...)
    log[#log + 1] = "mid"
    return fn(...)
  end
end
local forwarded = decorate(dispatcher)
local nestedBox = { inner = { fn = forwarded } }
local outerProbe = function(...)
  log[#log + 1] = "outer"
  return nestedBox.inner.fn(...)
end
g.Damage = outerProbe
for _ = 1, 3 do Hooks.ensure(reg, g); Hooks.ensure(reg, g, true) end
eq(g.Damage, outerProbe, "2-layer foreign wrapper over dispatcher stays on top")
eq(Hooks.original(reg, g, "Damage"), redefined, "original stays retail under 2-layer wrapper")
eq((run("v")), "outer>mid>ctx25>view25>down>retail2", "2-layer wrapper > chain > retail, no loop")

local redefined2 = function(victim) log[#log + 1] = "retail3"; return victim .. "!" end
g.Damage = redefined2
Hooks.ensure(reg, g, true)
eq(Hooks.depth(reg, g, "Damage"), 1, "true retail redefinition still re-attaches at depth 1")
eq(Hooks.original(reg, g, "Damage"), redefined2, "redefinition replaces original")
eq((run("v")), "ctx25>view25>down>retail3", "chain runs over new retail redefinition")
g.Damage = dispatcher
g.Damage = redefined
Hooks.ensure(reg, g, true)

-- 7d. Metatable __index / __call foreign wrappers (e.g. prototype-based dispatch)
-- are detected without throwing on locked __metatable, and chain.over verdict is
-- cached O(1) across repeated ensure calls even with a large captured graph.
local protoReady = { ready = g.Damage }
local protoInst = setmetatable({}, { __index = protoReady })
local lockedBox = setmetatable({}, { __metatable = "locked" })
local protoCalls = 0
local protoWrapper = function(...)
  local _ = lockedBox
  protoCalls = protoCalls + 1
  if protoCalls > 1 then error("prototype wrapper re-entered") end
  return protoInst.ready(...)
end
g.Damage = protoWrapper
for _ = 1, 5 do Hooks.ensure(reg, g, true) end
eq(g.Damage, protoWrapper, "prototype __index wrapper stays on top")
eq(Hooks.original(reg, g, "Damage"), redefined, "original stays retail under prototype wrapper")
protoCalls = 0
eq((run("v")), "ctx25>view25>down>retail2", "prototype wrapper calls chain once without recursion")
eq(protoCalls, 1, "prototype wrapper called exactly once")

local callableInst = setmetatable({}, { __call = function(_, ...) return protoReady.ready(...) end })
local callWrapper = function(...) return callableInst(...) end
g.Damage = callWrapper
for _ = 1, 3 do Hooks.ensure(reg, g, true) end
eq(g.Damage, callWrapper, "metatable __call wrapper stays on top")
eq((run("v")), "ctx25>view25>down>retail2", "__call wrapper calls chain cleanly")

-- Cached O(1) fast path: large graph captured by a table-nested foreign wrapper
-- is walked once; subsequent Hooks.ensure(reg, g, true) calls hit chain.over cache.
local big = { items = {} }
for i = 1, 5000 do big.items[i] = { i, i + 1 } end
local bigHolder = setmetatable({ data = big }, { __index = { fn = protoReady.ready } })
local bigWrapper = function(...) return bigHolder.fn(...) end
g.Damage = bigWrapper
Hooks.ensure(reg, g, true) -- initial walk caches verdict
local t0 = os.clock()
for _ = 1, 120 do Hooks.ensure(reg, g, true) end
local dtMs = (os.clock() - t0) * 1000
eq(g.Damage, bigWrapper, "big-graph wrapper stays on top")
if dtMs > 50 then
  error(("cached Hooks.ensure took %.2f ms for 120 calls (expected O(1) < 50ms)"):format(dtMs))
end

-- 7e. Hooks.ensureNames & Hooks.resolveEntry.
local gEntry = {
  Alpha = function(x) return "a1:" .. tostring(x) end,
  Beta = function(x) return "b1:" .. tostring(x) end,
  Gamma = function(x) return "c1:" .. tostring(x) end,
}
local regEntry = Hooks.new()
Hooks.set(regEntry, gEntry, "Alpha", "o", function(nextFn, x) return "H(" .. nextFn(x) .. ")" end)
Hooks.set(regEntry, gEntry, "Beta", "o", function(nextFn, x) return "H(" .. nextFn(x) .. ")" end)
Hooks.set(regEntry, gEntry, "Gamma", "o", function(nextFn, x) return "H(" .. nextFn(x) .. ")" end)
local alphaDisp = gEntry.Alpha
local resFast, nameFast = Hooks.resolveEntry(regEntry, gEntry, alphaDisp)
eq(resFast, alphaDisp, "resolveEntry fast-paths existing dispatcher")
eq(nameFast, nil, "resolveEntry returns nil name for existing dispatcher")
local alphaV2 = function(x) return "a2:" .. tostring(x) end
local betaV2 = function(x) return "b2:" .. tostring(x) end
local gammaStub = function(x) return "stub:" .. tostring(x) end
gEntry.Alpha, gEntry.Beta, gEntry.Gamma = alphaV2, betaV2, gammaStub
local resolvedAlpha, attachedAlpha = Hooks.resolveEntry(regEntry, gEntry, alphaV2)
eq(attachedAlpha, "Alpha", "resolveEntry attaches reloaded global")
eq(resolvedAlpha, gEntry.Alpha, "resolveEntry returns dispatcher for reloaded global")
eq(resolvedAlpha(7), "H(a2:7)", "resolved dispatcher invokes reloaded retail body")
Hooks.ensureNames(regEntry, gEntry, { "Beta" }, true)
eq(gEntry.Beta(8), "H(b2:8)", "ensureNames attaches listed reloaded hook")
eq(gEntry.Gamma, gammaStub, "ensureNames leaves unlisted temporary stub untouched")
-- Foreign wrapper passed to resolveEntry is NOT redefined.
local alphaWrap = function(x) return "W(" .. resolvedAlpha(x) .. ")" end
gEntry.Alpha = alphaWrap
local resWrap, nameWrap = Hooks.resolveEntry(regEntry, gEntry, alphaWrap)
eq(resWrap, alphaWrap, "resolveEntry preserves foreign wrapper")
eq(nameWrap, nil, "resolveEntry returns nil name for foreign wrapper")
eq(resWrap(9), "W(H(a2:9))", "foreign wrapper executes over chain without loop")

-- 7f. Witness-validated cache invalidation & debug.getmetatable on locked
--     prototype wrappers (Astra R31 Major #4 & #5: r31_open_gate, r31_rebind, r31_locked).
local gMut = { Ready = function() return "retailReady" end }
local regMut = Hooks.new()
Hooks.set(regMut, gMut, "Ready", "o", function(nextFn, ...) return "H:" .. tostring(nextFn(...)) end)
local readyDisp = gMut.Ready
local readyRetail = Hooks.original(regMut, gMut, "Ready")
-- 7f-1: dispatcher -> retail in mutable table invalidates witness and re-attaches on ensure(true).
local mutTable = { fn = readyDisp }
local mutWrapper = function(...) return "W:" .. tostring(mutTable.fn(...)) end
gMut.Ready = mutWrapper
Hooks.ensure(regMut, gMut, true)
eq(gMut.Ready, mutWrapper, "7f-1: mutable wrapper kept while pointing to dispatcher")
eq(gMut.Ready(), "W:H:retailReady", "7f-1: runs wrapper -> chain -> retail")
mutTable.fn = readyRetail
Hooks.ensure(regMut, gMut, true)
eq(gMut.Ready, readyDisp, "7f-1: witness invalidation re-attaches dispatcher after rebind to retail")
eq(Hooks.depth(regMut, gMut, "Ready"), 1, "7f-1: depth == 1 after re-attach")
eq(gMut.Ready(), "H:W:retailReady", "7f-1: chain now wraps rebound wrapper")
-- 7f-2: non-forwarding wrapper cached by ensure(false), then mutated to dispatcher -> ensure(true) avoids cycle.
local gRebind = { Ready = function() return "retailReady2" end }
local regRebind = Hooks.new()
Hooks.set(regRebind, gRebind, "Ready", "o", function(nextFn, ...) return "H:" .. tostring(nextFn(...)) end)
local rebindDisp = gRebind.Ready
local rebindCalls = 0
local rebindTbl = { fn = function() return "stub" end }
local rebindWrap = function(...)
  rebindCalls = rebindCalls + 1
  if rebindCalls > 1 then error("7f-2: rebind wrapper re-entered") end
  return "W:" .. tostring(rebindTbl.fn(...))
end
gRebind.Ready = rebindWrap
Hooks.ensure(regRebind, gRebind, false)
eq(gRebind.Ready, rebindWrap, "7f-2: pending-only ensure leaves wrapper alone")
rebindTbl.fn = rebindDisp
Hooks.ensure(regRebind, gRebind, true)
eq(gRebind.Ready, rebindWrap, "7f-2: re-verification detects rebind to dispatcher and prevents cycle")
eq(gRebind.Ready(), "W:H:retailReady2", "7f-2: runs once without recursion")
eq(rebindCalls, 1, "7f-2: wrapper invoked exactly once")
-- 7f-3: locked prototype (__metatable = "locked") on forwarding instance itself.
local gLocked = { Ready = function() return "retailLocked" end }
local regLocked = Hooks.new()
Hooks.set(regLocked, gLocked, "Ready", "o", function(nextFn, ...) return "H:" .. tostring(nextFn(...)) end)
local lockedCalls = 0
local lockedReg = setmetatable({}, { __index = { ready = gLocked.Ready }, __metatable = "locked" })
local lockedWrap = function(...)
  lockedCalls = lockedCalls + 1
  if lockedCalls > 1 then error("7f-3: locked prototype wrapper re-entered") end
  return lockedReg.ready(...)
end
gLocked.Ready = lockedWrap
Hooks.ensure(regLocked, gLocked, true)
eq(gLocked.Ready, lockedWrap, "7f-3: locked prototype wrapper stays on top")
eq(gLocked.Ready(), "H:retailLocked", "7f-3: calls chain cleanly through locked prototype")
eq(lockedCalls, 1, "7f-3: locked prototype wrapper called exactly once")

-- 7g. Event-driven cycle unwrap at top of dispatcher (r32_cycle, r33_double,
--     r33_latest, r33_history, r33_cost / Opus U-2) and raw instance field
--     shadowing __index prototype dispatcher (r32_shadow).
do
  -- 7g-1 (r32_cycle + r33_double): wrapper -> dispatcher -> retail (adopted) -> dispatcher
  -- unwraps on the first logical call with owner invoked ONCE (hits == 1), NOT twice!
  local gCyc = { Ready = function() return "retailCyc" end }
  local regCyc = Hooks.new()
  local ownerHits = 0
  Hooks.set(regCyc, gCyc, "Ready", "o", function(nextFn, ...)
    ownerHits = ownerHits + 1
    return "H:" .. tostring(nextFn(...))
  end)
  local cycDisp = gCyc.Ready
  local cycRetail = Hooks.original(regCyc, gCyc, "Ready")
  local cycReg = { ready = cycDisp }
  local cycCalls = 0
  local cycWrap = function(...)
    cycCalls = cycCalls + 1
    if cycCalls > 2 then error("7g-1: recursive cycle detected") end
    return "W:" .. tostring(cycReg.ready(...))
  end
  gCyc.Ready = cycWrap
  Hooks.ensure(regCyc, gCyc, true)
  eq(gCyc.Ready, cycWrap, "7g-1: wrapper initially kept on top")
  eq(gCyc.Ready(), "W:H:retailCyc", "7g-1: initial call runs wrapper > hook > retail")
  cycReg.ready = cycRetail
  Hooks.ensure(regCyc, gCyc, true)
  eq(gCyc.Ready, cycDisp, "7g-1: wrapper adopted as original once forwarding to retail")
  -- Rebind back to dispatcher WITHOUT needing ensure(true) to poll:
  -- first logical call detects re-entry at top of dispatcher, unwraps cleanly,
  -- runs owner hook ONCE, and leaves cycWrap on top over safe cycRetail!
  cycReg.ready = cycDisp
  ownerHits, cycCalls = 0, 0
  eq(gCyc.Ready(), "H:W:retailCyc", "7g-1: first call breaks cycle cleanly without double owner run")
  eq(ownerHits, 1, "7g-1: owner hook invoked exactly once on cycle unwrap (r33_double)")
  eq(cycCalls, 1, "7g-1: wrapper invoked exactly once on cycle unwrap")
  eq(gCyc.Ready, cycWrap, "7g-1: rebound adopted wrapper unwrapped to top")
  eq(Hooks.original(regCyc, gCyc, "Ready"), cycRetail, "7g-1: original restored to safe retail")
  ownerHits, cycCalls = 0, 0
  eq(gCyc.Ready(), "W:H:retailCyc", "7g-1: subsequent call executes cleanly once")
  eq(ownerHits, 1, "7g-1: owner invoked once after unwrap")
  eq(cycCalls, 1, "7g-1: wrapper invoked once after unwrap")
end
do
  -- 7g-2 (r32_shadow): raw instance assignment shadowing __index prototype dispatcher
  -- invalidates no_raw witness.
  local gShad = { Ready = function() return "retailShad" end }
  local regShad = Hooks.new()
  Hooks.set(regShad, gShad, "Ready", "o", function(nextFn, ...) return "H:" .. tostring(nextFn(...)) end)
  local shadDisp = gShad.Ready
  local shadRetail = Hooks.original(regShad, gShad, "Ready")
  local shadReg = setmetatable({}, { __index = { ready = shadDisp } })
  local shadWrap = function(...) return "W:" .. tostring(shadReg.ready(...)) end
  gShad.Ready = shadWrap
  Hooks.ensure(regShad, gShad, true)
  eq(gShad.Ready, shadWrap, "7g-2: prototype wrapper initially kept on top")
  eq(gShad.Ready(), "W:H:retailShad", "7g-2: initial call goes through prototype to chain")
  shadReg.ready = shadRetail
  Hooks.ensure(regShad, gShad, true)
  eq(gShad.Ready, shadDisp, "7g-2: raw shadow invalidates no_raw witness and re-attaches dispatcher")
  eq(Hooks.depth(regShad, gShad, "Ready"), 1, "7g-2: depth == 1 after shadow re-attach")
  eq(gShad.Ready(), "H:W:retailShad", "7g-2: chain wraps shadowed wrapper")
end
do
  -- 7g-3 (r33_latest): re-adopting wrap after retail_v2 records retail_v2 as prevOriginal,
  -- so rebinding wrap to dispatcher unwraps to retail_v2 (never superseded retail_v1).
  local gLat = { Ready = function() return "retail_v1" end }
  local regLat = Hooks.new()
  local latHits = 0
  Hooks.set(regLat, gLat, "Ready", "owner", function(nextFn, ...)
    latHits = latHits + 1
    return nextFn(...)
  end)
  local latDisp = gLat.Ready
  local route = { fn = function() return "stub" end }
  local wrap = function(...) return route.fn(...) end
  gLat.Ready = wrap
  Hooks.ensure(regLat, gLat, true)
  gLat.Ready = function() return "retail_v2" end
  Hooks.ensure(regLat, gLat, true)
  eq(gLat.Ready(), "retail_v2", "7g-3: retail_v2 active")
  gLat.Ready = wrap
  Hooks.ensure(regLat, gLat, true)
  route.fn = latDisp
  Hooks.ensure(regLat, gLat, true)
  latHits = 0
  eq(gLat.Ready(), "retail_v2", "7g-3: rebound wrapper unwraps to latest retail_v2")
  eq(latHits, 1, "7g-3: owner called once on unwrap")
end
do
  -- 7g-4 (r33_history): 100 replacements do not retain superseded closures (<= 2 live after GC).
  local gHist = { Ready = function() return "retail_v1" end }
  local regHist = Hooks.new()
  Hooks.set(regHist, gHist, "Ready", "owner", function(nextFn, ...) return nextFn(...) end)
  local weak = setmetatable({}, { __mode = "v" })
  for i = 1, 100 do
    local data = { id = i }
    weak[i] = data
    gHist.Ready = function() return data.id end
    Hooks.ensure(regHist, gHist, true)
  end
  collectgarbage()
  collectgarbage()
  local liveCount = 0
  for _ in pairs(weak) do liveCount = liveCount + 1 end
  if liveCount > 2 then
    error(("7g-4: expected <= 2 retained reload generations, got %d"):format(liveCount))
  end
end
do
  -- 7g-5 (r33_cost + Opus U-2): steady-state ensureNames(..., true) on a canonically
  -- attached redefinition performs 0 debug.getupvalue reads; recursive redefinition
  -- still runs cleanly with 1 hook invocation per level.
  local gCost = { Ready = function() return true end }
  local regCost = Hooks.new()
  local costHits = 0
  Hooks.set(regCost, gCost, "Ready", "owner", function(nextFn, ...)
    costHits = costHits + 1
    return nextFn(...)
  end)
  local rules = {}
  for i = 1, 500 do
    local x = i
    rules[i] = function() return x end
  end
  gCost.Ready = function(n)
    if n and n > 0 then return gCost.Ready(n - 1) end
    return rules[1]() == 1
  end
  Hooks.ensure(regCost, gCost, true)
  local origGetUp = debug.getupvalue
  local upCalls = 0
  debug.getupvalue = function(...)
    upCalls = upCalls + 1
    return origGetUp(...)
  end
  for _ = 1, 10 do Hooks.ensureNames(regCost, gCost, { "Ready" }, true) end
  debug.getupvalue = origGetUp
  eq(upCalls, 0, "7g-5: steady-state ensureNames performs 0 debug.getupvalue reads")
  costHits = 0
  eq(gCost.Ready(10), true, "7g-5: recursive redefinition succeeds")
  eq(costHits, 11, "7g-5: recursive redefinition invokes owner once per level")
end

-- 8. Uninstall: every original back; a dispatcher someone retained reaches retail.
g.Damage = redefined
Hooks.ensure(reg, g, true)
local retained = g.Damage
Hooks.uninstall(reg, g)
eq(g.Damage, redefined, "Damage restored")
eq(g.resume, retailResume, "resume restored")
for i = #log, 1, -1 do log[i] = nil end
retained("x")
eq(table.concat(log, ">"), "retail2", "a retained dispatcher passes straight through")
eq(next(reg.chains), nil, "registry empty")

print("hooks: ok")
