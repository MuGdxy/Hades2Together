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

-- 8. Uninstall: every original back; a dispatcher someone retained reaches retail.
local retained = g.Damage
Hooks.uninstall(reg, g)
eq(g.Damage, redefined, "Damage restored")
eq(g.resume, retailResume, "resume restored")
for i = #log, 1, -1 do log[i] = nil end
retained("x")
eq(table.concat(log, ">"), "retail2", "a retained dispatcher passes straight through")
eq(next(reg.chains), nil, "registry empty")

print("hooks: ok")
