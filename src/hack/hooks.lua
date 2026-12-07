-- The one place H2T hooks retail global functions (audit A X5).
--
-- Every retail global H2T hooks gets exactly one layer: a dispatcher that
-- calls the hooks of that name in a fixed order and then the retail
-- original. A hook is fn(nextFn, ...): it calls nextFn(...) to go on down the
-- chain (or does not, to refuse the call). Hooks have an owner (one hook per
-- owner and name) and an explicit priority: a lower priority is further out
-- (called first); equal priorities are ordered by owner name. The order is
-- therefore the same whatever order the modules registered in, and after
-- any number of hot reloads.
--
-- State lives in a registry table the caller keeps across reloads (the Game
-- instance on the authority, the gate state on a guest). The dispatcher
-- installed in the global reads the chain from that table, so a reload that
-- re-registers the hooks rebuilds the chain without stacking a layer.
--
--   Hooks.new()                         a registry
--   Hooks.set(reg, g, name, owner, fn [, priority])
--                                       add or replace owner's hook on name
--                                       (installs the dispatcher once the
--                                       global exists)
--   Hooks.remove(reg, g, name, owner)   unhook; the last hook of a name puts
--                                       the retail original back
--   Hooks.sync(reg, g, owner, specs)    replace every hook of owner by specs
--                                       ({ name, fn [, priority] } list)
--   Hooks.syncAll(reg, g, byOwner, keep) sync several owners; drop the others
--   Hooks.ensure(reg, g [, redefine])   attach names whose global appeared
--                                       (and, redefine, was redefined by a
--                                       retail script import) since
--   Hooks.ensureNames(reg, g, names [, redefine])
--                                       attach/redefine only listed hook names
--   Hooks.resolveEntry(reg, g, fn)      if fn is a newly-loaded/reloaded global
--                                       for a registered hook, attach it and
--                                       return (dispatcher, name); else (fn, nil)
--   Hooks.uninstall(reg, g)             every original back, registry empty
--   Hooks.original(reg, g, name)        the retail function under the chain
--   Hooks.chain(reg, name)              owners in call order
--   Hooks.depth(reg, g, name)           dispatcher layers on top of the
--                                       original (1 when hooked, 0 when not)
--   Hooks.lines(reg, g)                 status rows
local Hooks = {}
-- Declared task identity (D076): every chain link runs the retail original.
-- Some tests load this file on its own, without import: no declarations then.
local TaskAlias = type(import) == "function" and import("hack/task_alias.lua") or { wrap = function(w) return w end }

-- Default priorities by owner (lower = further out). The seat context is
-- outermost on Damage: it decides whose hero the rest of the chain runs as
-- (audit A F1); the snapshot recorder sees the health change the down rule
-- produced; the down rule is innermost, next to retail.
Hooks.PRIORITY = {
  seatContext = 10,
  saveGuard = 15,
  viewGuard = 20,
  roomSync = 30,
  exitVote = 30,
  cutscene = 35,
  reward = 40,
  hubRoom = 40,
  roomIntro = 45,
  presMirror = 48,
  worldView = 50,
  authlean = 55,
  headlessAudio = 56,
  aggro = 60,
  -- Inside talk (default 60): a dialogue task's blocks are the talker's (talk
  -- intercepts them first); every other retail block is recorded per seat.
  -- Outside the per-seat blocks: a fanned-out primitive is one call per seat.
  seatWorld = 65,
  seatBlock = 70,
  seatDown = 90,
  cutscenePlay = 5,
  gate = 10,
}
local DEFAULT_PRIORITY = 60

function Hooks.new()
  return { chains = {}, dispatchers = setmetatable({}, { __mode = "k" }), n = { redefined = 0, restored = 0 } }
end

local function priorityOf(owner, priority)
  return priority or Hooks.PRIORITY[owner] or DEFAULT_PRIORITY
end

local wrapsDispatcher
local MAIN_KEY = {}

-- The call chain of a name, from its sorted hooks down to the original.
local function rebuild(chain, reg, g)
  local list = {}
  for owner, hook in pairs(chain.hooks) do list[#list + 1] = { owner = owner, fn = hook.fn, priority = hook.priority } end
  table.sort(list, function(a, b)
    if a.priority ~= b.priority then return a.priority < b.priority end
    return a.owner < b.owner
  end)
  local original = chain.original
  local safePrev = chain.prevOriginal
  -- Every link of the chain runs the retail original in the end: a hook that
  -- hands its nextFn to thread() or a seat scope (story's flashback) hands
  -- retail work, declared as such (hack/task_alias.lua).
  local call
  if safePrev ~= nil then
    local inOrig = chain.inOriginal or setmetatable({}, { __mode = "k" })
    chain.inOriginal = inOrig
    call = TaskAlias.wrap(function(...)
      local key = coroutine.running() or MAIN_KEY
      local depth = inOrig[key] or 0
      inOrig[key] = depth + 1
      local res = table.pack(pcall(original, ...))
      if depth == 0 then
        inOrig[key] = nil
      else
        inOrig[key] = depth
      end
      if not res[1] then error(res[2], 0) end
      return table.unpack(res, 2, res.n)
    end, original)
  else
    chain.inOriginal = nil
    call = TaskAlias.wrap(function(...) return original(...) end, original)
  end
  for i = #list, 1, -1 do
    local fn, nextFn = list[i].fn, call
    call = TaskAlias.wrap(function(...) return fn(nextFn, ...) end, original)
  end
  chain.call, chain.order = call, list
end

local function resolveSafePrev(reg, g, chain)
  local cand = chain.prevOriginal
  if cand ~= nil and cand ~= chain.original
    and wrapsDispatcher(cand, chain.dispatcher, reg, g) == false then
    return cand
  end
  local base = chain.baseOriginal
  if base ~= nil and base ~= chain.original
    and wrapsDispatcher(base, chain.dispatcher, reg, g) == false then
    return base
  end
  return cand or base
end

local function unwrapAdoptedCycle(reg, g, chain, verdict, witness)
  local wrapper = chain.original
  local safePrev = resolveSafePrev(reg, g, chain)
  chain.original = safePrev
  chain.prevOriginal = nil
  chain.over = wrapper
  chain.overVerdict = verdict
  chain.overWitness = (verdict == true) and witness or nil
  chain.reentryCheckedFor, chain.reentryVerdict, chain.reentryWitness, chain.reentryDepth2Checked = nil, nil, nil, nil
  rebuild(chain, reg, g)
  if type(g) == "table" and g[chain.name] == chain.dispatcher then
    g[chain.name] = wrapper
  end
  return safePrev
end

local function dispatcherFor(reg, chain)
  if not chain.dispatcher then
    chain.dispatcher = function(...)
      if chain.prevOriginal ~= nil and chain.inOriginal ~= nil then
        local key = coroutine.running() or MAIN_KEY
        local depth = chain.inOriginal[key] or 0
        if depth > 0 then
          local orig = chain.original
          local needCheck = (chain.reentryCheckedFor ~= orig)
            or (chain.reentryVerdict == false and depth == 2 and not chain.reentryDepth2Checked)
          if needCheck then
            if chain.reentryCheckedFor == orig and depth == 2 then
              chain.reentryDepth2Checked = true
            else
              chain.reentryDepth2Checked = nil
            end
            local over, witness = wrapsDispatcher(orig, chain.dispatcher, reg, chain.g)
            chain.reentryCheckedFor = orig
            chain.reentryVerdict = over
            chain.reentryWitness = (over == true) and witness or nil
          end
          if chain.reentryVerdict == true or (chain.reentryVerdict == nil and depth >= 64) then
            local safePrev = unwrapAdoptedCycle(reg, chain.g, chain, chain.reentryVerdict, chain.reentryWitness)
            return safePrev(...)
          end
        end
      end
      return chain.call(...)
    end
    reg.dispatchers[chain.dispatcher] = chain.name
  end
  return chain.dispatcher
end

local function getMetatableRaw()
  if debug and type(debug.getmetatable) == "function" then
    return debug.getmetatable
  end
  return getmetatable
end

local function witnessValid(witness, getupvalue, getMt)
  if type(witness) ~= "table" or #witness == 0 then return false end
  for i = 1, #witness do
    local step = witness[i]
    if step.kind == "upval" then
      local name, value = getupvalue(step.fn, step.idx)
      if name == nil or value ~= step.expected then return false end
    elseif step.kind == "field" then
      if rawget(step.tbl, step.key) ~= step.expected then return false end
    elseif step.kind == "mt" then
      local mt = getMt(step.tbl)
      if type(mt) ~= "table" or rawget(mt, step.key) ~= step.expected then return false end
    elseif step.kind == "no_raw" then
      if rawget(step.tbl, step.key) ~= nil then return false end
    else
      return false
    end
  end
  return true
end

-- True when `fn` is a wrapper someone put on top of `dispatcher` (it keeps
-- the dispatcher as an upvalue, directly or nested through closures/tables):
-- taking it as our original would make the chain call itself.
-- Returns `(true, witness)` when a path to `dispatcher` exists (witness is a
-- short list of hops verifiable in O(depth)), `(false, nil)` when proven not
-- to wrap `dispatcher`, or `(nil, nil)` when introspection is unavailable or
-- blocked by an opaque locked metatable without `debug.getmetatable`.
wrapsDispatcher = function(fn, dispatcher, reg, g)
  local getupvalue = debug and debug.getupvalue
  if type(getupvalue) ~= "function" then return nil, nil end
  local getMt = getMetatableRaw()
  local visited = {}
  local maxDepth = 12
  local regChains = reg and reg.chains or nil
  local regDispatchers = reg and reg.dispatchers or nil
  local witness = {}
  local sawOpaqueMt = false
  local function inShadowChain(chain, target)
    if chain == nil then return false end
    for i = 1, #chain do
      if chain[i] == target then return true end
    end
    return false
  end
  local function extendShadowChain(chain, tbl)
    local nextChain = {}
    if chain ~= nil then
      for i = 1, #chain do nextChain[i] = chain[i] end
    end
    nextChain[#nextChain + 1] = tbl
    return nextChain
  end
  local function scan(val, depth, shadowChain)
    if val == dispatcher then return true end
    if depth >= maxDepth then return false end
    local tv = type(val)
    if tv ~= "function" and tv ~= "table" then return false end
    if visited[val] and visited[val] <= depth then return false end
    if shadowChain ~= nil and inShadowChain(shadowChain, val) then return false end
    if val == g or val == _G or val == reg or val == regChains or val == regDispatchers then
      return false
    end
    if tv == "function" and regDispatchers ~= nil and regDispatchers[val] ~= nil then
      return false
    end
    if shadowChain == nil then
      visited[val] = depth
    end
    if tv == "function" then
      for i = 1, 60 do
        local name, value = getupvalue(val, i)
        if name == nil then break end
        if value == dispatcher then
          witness[#witness + 1] = { kind = "upval", fn = val, idx = i, expected = dispatcher }
          return true
        end
      end
      for i = 1, 60 do
        local name, value = getupvalue(val, i)
        if name == nil then break end
        if name ~= "_ENV" and type(value) == "function" and scan(value, depth + 1, nil) then
          witness[#witness + 1] = { kind = "upval", fn = val, idx = i, expected = value }
          return true
        end
      end
      for i = 1, 60 do
        local name, value = getupvalue(val, i)
        if name == nil then break end
        if name ~= "_ENV" and type(value) == "table" and scan(value, depth + 1, nil) then
          witness[#witness + 1] = { kind = "upval", fn = val, idx = i, expected = value }
          return true
        end
      end
    else
      for k, field in next, val do
        local shadowed = false
        if shadowChain ~= nil then
          for si = 1, #shadowChain do
            if rawget(shadowChain[si], k) ~= nil then
              shadowed = true
              break
            end
          end
        end
        if not shadowed then
          if field == dispatcher then
            witness[#witness + 1] = { kind = "field", tbl = val, key = k, expected = dispatcher }
            if shadowChain ~= nil then
              for si = 1, #shadowChain do
                witness[#witness + 1] = { kind = "no_raw", tbl = shadowChain[si], key = k }
              end
            end
            return true
          end
          if (type(field) == "function" or type(field) == "table") and scan(field, depth + 1, nil) then
            witness[#witness + 1] = { kind = "field", tbl = val, key = k, expected = field }
            if shadowChain ~= nil then
              for si = 1, #shadowChain do
                witness[#witness + 1] = { kind = "no_raw", tbl = shadowChain[si], key = k }
              end
            end
            return true
          end
        end
      end
      local mt = getMt(val)
      if type(mt) == "table" then
        local idx = rawget(mt, "__index")
        if idx == dispatcher then
          witness[#witness + 1] = { kind = "mt", tbl = val, key = "__index", expected = dispatcher }
          return true
        end
        if type(idx) == "function" and scan(idx, depth + 1, nil) then
          witness[#witness + 1] = { kind = "mt", tbl = val, key = "__index", expected = idx }
          return true
        end
        if type(idx) == "table" and scan(idx, depth + 1, extendShadowChain(shadowChain, val)) then
          witness[#witness + 1] = { kind = "mt", tbl = val, key = "__index", expected = idx }
          return true
        end
        if shadowChain == nil then
          local call = rawget(mt, "__call")
          if call == dispatcher then
            witness[#witness + 1] = { kind = "mt", tbl = val, key = "__call", expected = dispatcher }
            return true
          end
          if (type(call) == "function" or type(call) == "table") and scan(call, depth + 1, nil) then
            witness[#witness + 1] = { kind = "mt", tbl = val, key = "__call", expected = call }
            return true
          end
        end
      elseif mt ~= nil then
        sawOpaqueMt = true
      end
    end
    return false
  end
  if scan(fn, 0, nil) then
    return true, witness
  end
  if sawOpaqueMt then
    return nil, nil
  end
  return false, nil
end

-- Puts the dispatcher on the global when the global exists. The first
-- function found is the original. Later, a global that is not our dispatcher
-- is either a retail script's redefinition (taken as the new original when
-- `redefine`, an install at import time) or someone's wrapper over our
-- dispatcher (a test probe, another mod): left on top, never re-wrapped.
local function attach(reg, g, chain, redefine)
  chain.g = g
  local current = g[chain.name]
  local dispatcher = dispatcherFor(reg, chain)
  if current == dispatcher then
    chain.over, chain.overVerdict, chain.overWitness = nil, nil, nil
    if redefine then
      chain.reentryCheckedFor, chain.reentryVerdict, chain.reentryWitness, chain.reentryDepth2Checked = nil, nil, nil, nil
    end
    return true
  end
  if type(current) ~= "function" then return false end
  if chain.original and chain.original ~= current then
    local sameOver = (chain.over == current)
    local prevVerdict = nil
    if sameOver then
      prevVerdict = chain.overVerdict
      if prevVerdict == true then
        local getupvalue = debug and debug.getupvalue
        if type(getupvalue) == "function" and witnessValid(chain.overWitness, getupvalue, getMetatableRaw()) then
          return false
        end
      elseif prevVerdict == nil then
        return false
      elseif prevVerdict == false and not redefine then
        return false
      end
    end
    local over, witness = wrapsDispatcher(current, dispatcher, reg, g)
    if over ~= false or not redefine then
      -- over: a wrapper on top of us; else a replacement seen outside an
      -- import (left until the next install at import time).
      local key = over and "over" or "displaced"
      local alreadyCounted = sameOver and ((key == "over" and prevVerdict == true) or (key == "displaced" and prevVerdict == false))
      if not alreadyCounted then
        reg.n[key] = (reg.n[key] or 0) + 1
      end
      chain.over = current
      chain.overVerdict = over
      chain.overWitness = (over == true) and witness or nil
      return false
    end
    chain.prevOriginal = chain.original
    chain.reentryCheckedFor, chain.reentryVerdict, chain.reentryWitness, chain.reentryDepth2Checked = nil, nil, nil, nil
    reg.n.redefined = reg.n.redefined + 1
  end
  if chain.baseOriginal == nil then
    chain.baseOriginal = current
  end
  chain.original, chain.over, chain.overVerdict, chain.overWitness = current, nil, nil, nil
  rebuild(chain, reg, g)
  g[chain.name] = dispatcher
  return true
end

local function chainOf(reg, name)
  local chain = reg.chains[name]
  if not chain then
    chain = { name = name, hooks = {}, order = {} }
    reg.chains[name] = chain
  end
  return chain
end

local function detach(reg, g, name)
  local chain = reg.chains[name]
  if not chain then return end
  if chain.dispatcher and g[name] == chain.dispatcher then g[name] = chain.original end
  -- A retained dispatcher (a coroutine, another mod's upvalue) still reaches retail.
  -- If the adopted original now forwards back to our dispatcher (e.g. a mutable wrapper
  -- rebound before uninstall), route the detached dispatcher to the safe previous/base
  -- implementation so calling the restored wrapper runs once without recursing.
  local target = chain.original
  if chain.dispatcher ~= nil and (chain.prevOriginal ~= nil or chain.baseOriginal ~= nil) then
    if wrapsDispatcher(chain.original, chain.dispatcher, reg, g) == true then
      local safePrev = resolveSafePrev(reg, g, chain)
      if safePrev ~= nil then
        target = safePrev
      end
    end
  end
  chain.prevOriginal = nil
  chain.baseOriginal = nil
  chain.inOriginal = nil
  chain.reentryCheckedFor, chain.reentryVerdict, chain.reentryWitness, chain.reentryDepth2Checked = nil, nil, nil, nil
  chain.call = TaskAlias.wrap(function(...) return target(...) end, target)
  if chain.dispatcher then reg.dispatchers[chain.dispatcher] = nil end
  reg.chains[name] = nil
  reg.n.restored = reg.n.restored + 1
end

function Hooks.set(reg, g, name, owner, fn, priority)
  assert(type(name) == "string" and type(owner) == "string" and type(fn) == "function", "Hooks.set(name, owner, fn)")
  local chain = chainOf(reg, name)
  chain.hooks[owner] = { fn = fn, priority = priorityOf(owner, priority) }
  if chain.original then rebuild(chain, reg, g) end
  return attach(reg, g, chain, true)
end

function Hooks.remove(reg, g, name, owner)
  local chain = reg.chains[name]
  if not chain or not chain.hooks[owner] then return end
  chain.hooks[owner] = nil
  if next(chain.hooks) == nil then return detach(reg, g, name) end
  if chain.original then rebuild(chain, reg, g) end
end

-- specs: { { name, fn [, priority] }, ... }. Names of owner not in specs are
-- unhooked. Returns how many names are attached now.
function Hooks.sync(reg, g, owner, specs)
  local wanted = {}
  for _, spec in ipairs(specs) do wanted[spec[1]] = spec end
  for name, chain in pairs(reg.chains) do
    if chain.hooks[owner] and not wanted[name] then Hooks.remove(reg, g, name, owner) end
  end
  local attached = 0
  for name, spec in pairs(wanted) do
    if Hooks.set(reg, g, name, owner, spec[2], spec[3]) then attached = attached + 1 end
  end
  return attached
end

-- Every owner that has a hook now.
function Hooks.owners(reg)
  local owners = {}
  for _, chain in pairs(reg.chains) do
    for owner in pairs(chain.hooks) do owners[owner] = true end
  end
  return owners
end

-- Replaces the hooks of every owner in `byOwner` ({ [owner] = specs }) and
-- unhooks every other owner not listed in `keep` (an owner the new code no
-- longer has, after a hot reload).
function Hooks.syncAll(reg, g, byOwner, keep)
  for owner in pairs(Hooks.owners(reg)) do
    if byOwner[owner] == nil and not (keep and keep[owner]) then Hooks.sync(reg, g, owner, {}) end
  end
  for owner, specs in pairs(byOwner) do Hooks.sync(reg, g, owner, specs) end
end

-- Attaches pending names; redefine: also take a retail redefinition as the
-- new original (an install at script import time).
function Hooks.ensure(reg, g, redefine)
  for _, chain in pairs(reg.chains) do attach(reg, g, chain, redefine) end
end

-- Attaches (and optionally redefines) only the registered hook names listed in `names`.
function Hooks.ensureNames(reg, g, names, redefine)
  if type(reg) ~= "table" or type(g) ~= "table" or type(names) ~= "table" then return end
  for i = 1, #names do
    local chain = reg.chains[names[i]]
    if chain ~= nil then
      attach(reg, g, chain, redefine)
    end
  end
end

-- If `fn` is a pending or reloaded retail global for a registered hook (not already
-- a dispatcher and not a foreign wrapper over our dispatcher), attaches it and
-- returns (dispatcher, name); otherwise returns (fn, nil).
function Hooks.resolveEntry(reg, g, fn)
  if type(reg) ~= "table" or type(g) ~= "table" or type(fn) ~= "function" then
    return fn, nil
  end
  if reg.dispatchers and reg.dispatchers[fn] ~= nil then
    return fn, nil
  end
  for name, chain in pairs(reg.chains) do
    if g[name] == fn then
      if attach(reg, g, chain, true) then
        return chain.dispatcher, name
      end
      return fn, nil
    end
  end
  return fn, nil
end

function Hooks.uninstall(reg, g)
  local names = {}
  for name in pairs(reg.chains) do names[#names + 1] = name end
  for _, name in ipairs(names) do detach(reg, g, name) end
end

function Hooks.original(reg, g, name)
  local chain = reg.chains[name]
  if chain and chain.original then return chain.original end
  return g[name]
end

function Hooks.has(reg, name, owner)
  local chain = reg.chains[name]
  return chain ~= nil and chain.hooks[owner] ~= nil and chain.original ~= nil
end

function Hooks.chain(reg, name)
  local chain = reg.chains[name]
  local owners = {}
  for _, hook in ipairs(chain and chain.order or {}) do owners[#owners + 1] = hook.owner end
  return owners
end

-- Layers between the global and the retail original: our dispatcher counts
-- one; an original that is itself a dispatcher of this registry would be a
-- second (never, by construction; the test asserts it).
function Hooks.depth(reg, g, name)
  local fn, depth, seen = g[name], 0, {}
  while type(fn) == "function" and reg.dispatchers[fn] and not seen[fn] do
    seen[fn] = true
    depth = depth + 1
    local chain = reg.chains[reg.dispatchers[fn]]
    fn = chain and chain.original
  end
  return depth
end

function Hooks.lines(reg, g)
  local names = {}
  for name in pairs(reg.chains) do names[#names + 1] = name end
  table.sort(names)
  local rows = {}
  for _, name in ipairs(names) do
    local chain = reg.chains[name]
    rows[#rows + 1] = ("%s=%s%s"):format(name, table.concat(Hooks.chain(reg, name), ">"),
      chain.over and "(under)" or (chain.original and g[name] == chain.dispatcher) and "" or "(pending)")
  end
  return { ("hooks names=%d redefined=%d over=%d displaced=%d restored=%d %s"):format(#names, reg.n.redefined,
    reg.n.over or 0, reg.n.displaced or 0, reg.n.restored,
    #rows > 0 and table.concat(rows, " ") or "none") }
end

return Hooks
