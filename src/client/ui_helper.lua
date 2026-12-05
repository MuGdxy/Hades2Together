-- Shared pure-client helpers for guest UI overlays and coroutine-scoped retail
-- presentation hooks (D040 visibility sink, D102).
--
-- Coroutine-scoped hooks let guest UI / presentation modules invoke retail
-- Hades II functions directly with read-only proxy tables while intercepting
-- local gameplay writes, persistence, platform calls, and input-routing side
-- effects strictly for that coroutine (and any child coroutines it spawns via
-- g.thread). When bound to the guest gate's Hooks registry (via
-- UiHelper.bindRegistry from CutscenePlay.attach), hooks install at priority 5
-- (outer to gate priority 10) on the single deterministic Hooks chain so
-- suppressed retail calls never trip D040 gate counters; in standalone offline
-- tests without CutscenePlay.attach, refcounted wrappers restore the exact
-- previous globals on exit.

local Hooks = import("hack/hooks.lua")

local UiHelper = {
  HOOK_OWNER = "uiScope",
  HOOK_PRIORITY = 5,
}

local CANCEL_SENTINEL = {}
UiHelper.CANCEL_SENTINEL = CANCEL_SENTINEL

-- Per-game-env state (weak keys so test environments are GC'd cleanly).
local ENVS = setmetatable({}, { __mode = "k" })

local function envOf(g)
  local st = ENVS[g]
  if not st then
    st = {
      reg = nil,
      gateState = nil,
      scopes = setmetatable({}, { __mode = "k" }), -- coroutine -> scope
      mainScope = nil,
      activeCount = {}, -- fnName -> integer
      saved = {}, -- fnName -> { prev = fn, wrapper = fn } (standalone mode)
      installed = {}, -- fnName -> true (Hooks registry mode)
      liveScopes = {}, -- scope -> true (for lazy dead-coroutine reaping & killTaggedThreads/killWaitUntilThreads cleanup)
      coWait = setmetatable({}, { __mode = "k" }), -- coroutine -> { kind = "timed"|"event", tag = str, event = str|nil, token = tbl }
      execStack = {}, -- LIFO active execution frames for scoped global views
      savedGlobals = {}, -- key -> savedVal (populated ONLY while #execStack > 0; cleared at 0)
    }
    ENVS[g] = st
  end
  return st
end

-- Binds a guest's single Hooks registry (called by CutscenePlay.attach).
function UiHelper.bindRegistry(g, reg, gateState)
  if type(g) ~= "table" or type(reg) ~= "table" then return false end
  local st = envOf(g)
  st.reg = reg
  st.gateState = gateState
  return true
end

function UiHelper.present(g, id)
  return type(g) == "table" and type(id) == "number" and id > 0
    and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

function UiHelper.center(g)
  return (type(g) == "table" and type(g.ScreenCenterX) == "number") and g.ScreenCenterX or 960,
    (type(g) == "table" and type(g.ScreenCenterY) == "number") and g.ScreenCenterY or 540
end

function UiHelper.destroyId(g, id)
  if type(g) ~= "table" or type(id) ~= "number" or id <= 0 then return false end
  if type(g.IdExists) == "function" and g.IdExists({ Id = id }) ~= true then return false end
  if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
  if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = id }) end
  return true
end

function UiHelper.cancelWaiter(state, g)
  if not state then return end
  state.waiterGen = (state.waiterGen or 0) + 1
  if state.notifyName and type(g) == "table" and type(g.killWaitUntilThreads) == "function" then
    pcall(g.killWaitUntilThreads, state.notifyName)
  end
  state.notifyName = nil
end

-- Shared NotifyOnInteract / NotifyOnInteractOrControlPressed waiter coroutine.
-- opts: { ids = { id, ... }, prefix = "H2T...", controls = { "Confirm" } (optional),
--         isAlive = function() -> bool, onHit = function(hitId) -> stopBool }
function UiHelper.startButtonWaiter(state, g, opts)
  if type(g) ~= "table" or type(g.thread) ~= "function" or type(g.waitUntil) ~= "function" then
    return false
  end
  local ids = {}
  for _, id in ipairs(opts and opts.ids or {}) do
    if UiHelper.present(g, id) then ids[#ids + 1] = id end
  end
  if #ids == 0 then return false end
  local useBoth = type(opts.controls) == "table" and #opts.controls > 0
    and type(g.NotifyOnInteractOrControlPressed) == "function"
  if not useBoth and type(g.NotifyOnInteract) ~= "function" then return false end

  state.waiterGen = (state.waiterGen or 0) + 1
  local gen = state.waiterGen
  local notify = (opts.prefix or "H2TButton#") .. gen
  state.notifyName = notify

  pcall(g.thread, function()
    while state.waiterGen == gen and (not opts.isAlive or opts.isAlive()) do
      if useBoth then
        g.NotifyOnInteractOrControlPressed({ Ids = ids, Names = opts.controls, Notify = notify })
      else
        g.NotifyOnInteract({ Ids = ids, Notify = notify })
      end
      g.waitUntil(notify)
      if state.waiterGen ~= gen or (opts.isAlive and not opts.isAlive()) then return end
      local hit = type(g.NotifyResultsTable) == "table" and g.NotifyResultsTable[notify] or nil
      if opts.onHit and opts.onHit(hit) then return end
    end
  end)
  return true
end

-- --------------------------------------------------- coroutine-scoped hooks

local NIL_SAVED = {}
local NIL_VIEW = {}
UiHelper.NIL_VIEW = NIL_VIEW
local MAIN_CO_KEY = {}

local function currentCoKey()
  return coroutine.running() or MAIN_CO_KEY
end

local function restoreSavedKey(g, k, origVal)
  if origVal == NIL_SAVED then
    rawset(g, k, nil)
  else
    rawset(g, k, origVal)
  end
end

local function applyExecStack(st, g)
  local stack = st.execStack
  local saved = st.savedGlobals
  if #stack == 0 then
    -- Stack 1 -> 0: immediately restore exact originals and clear savedGlobals
    -- so external replacements during wait() are never overwritten and killed
    -- threads leave zero pinned references.
    for k, origVal in pairs(saved) do
      restoreSavedKey(g, k, origVal)
      saved[k] = nil
    end
    return
  end
  local activeKeys = {}
  for i = 1, #stack do
    for k in pairs(stack[i].views) do
      activeKeys[k] = true
    end
  end
  -- Restore any key no longer overlaid by any frame in execStack.
  for k, origVal in pairs(saved) do
    if not activeKeys[k] then
      restoreSavedKey(g, k, origVal)
      saved[k] = nil
    end
  end
  -- Grab fresh current values for newly overlaid keys (0 -> 1 transition),
  -- then apply the topmost frame's view for every active key.
  for k in pairs(activeKeys) do
    if saved[k] == nil then
      local cur = rawget(g, k)
      if cur == nil then
        saved[k] = NIL_SAVED
      else
        saved[k] = cur
      end
    end
    for i = #stack, 1, -1 do
      local v = stack[i].views[k]
      if v ~= nil then
        if v == NIL_VIEW then
          rawset(g, k, nil)
        else
          rawset(g, k, v)
        end
        break
      end
    end
  end
end

-- Captures the live values of all currently overlaid keys from `g` back into
-- whichever active stack frame currently owns each key (topmost frame wins per
-- key). Called before pushExecFrame, popExecFrame, and popAllExecFramesForCo so
-- synchronous thread(child) spawns and wait* yields never lose private scalar
-- mutations (D136 S1 / R13-4).
local function captureTopFrame(st, g)
  local stack = st.execStack
  local n = #stack
  if n == 0 then return end
  local seenTop = {}
  for i = n, 1, -1 do
    local f = stack[i]
    for k in pairs(f.views) do
      if not seenTop[k] then
        seenTop[k] = true
        local cur = rawget(g, k)
        f.views[k] = (cur == nil) and NIL_VIEW or cur
      end
    end
  end
end

local function pushExecFrame(st, g, coKey, views, scopeTag)
  captureTopFrame(st, g)
  st.execStack[#st.execStack + 1] = { co = coKey, views = views, scope = scopeTag }
  applyExecStack(st, g)
end

local function popExecFrame(st, g, coKey, scopeTag)
  local stack = st.execStack
  for i = #stack, 1, -1 do
    local f = stack[i]
    if f.co == coKey and (scopeTag == nil or f.scope == scopeTag) then
      captureTopFrame(st, g)
      table.remove(stack, i)
      applyExecStack(st, g)
      return f
    end
  end
  return nil
end

-- Pops ALL frames belonging to `coKey` (preserving bottom-to-top order in the
-- returned array) so nested scopes on the same coroutine empty execStack cleanly
-- across every wait* yield. Captures any scalar/table writes made by `coKey`
-- into its active frame views before popping so private state persists across
-- wait() while real globals are restored and external writes are preserved.
local function popAllExecFramesForCo(st, g, coKey)
  local stack = st.execStack
  captureTopFrame(st, g)
  local removed = {}
  local i = 1
  while i <= #stack do
    if stack[i].co == coKey then
      removed[#removed + 1] = table.remove(stack, i)
    else
      i = i + 1
    end
  end
  if #removed > 0 then
    applyExecStack(st, g)
  end
  return removed
end

local function purgeScopeExecFrames(st, g, scopeTag)
  if not scopeTag then return end
  scopeTag.released = true
  local stack = st.execStack
  local changed = false
  for i = #stack, 1, -1 do
    if stack[i].scope == scopeTag then
      table.remove(stack, i)
      changed = true
    end
  end
  if changed then
    applyExecStack(st, g)
  end
end

local function reapDeadScopes(st, g)
  local toRelease = nil
  for scope in pairs(st.liveScopes) do
    if scope.cancelled then
      toRelease = toRelease or {}
      toRelease[#toRelease + 1] = scope
    elseif not scope.hasMain then
      local anyAlive = false
      for co in pairs(scope.coroutines) do
        if type(co) == "thread" and coroutine.status(co) ~= "dead" then
          anyAlive = true
        else
          scope.coroutines[co] = nil
        end
      end
      if not anyAlive then
        toRelease = toRelease or {}
        toRelease[#toRelease + 1] = scope
      end
    end
  end
  if toRelease then
    for _, scope in ipairs(toRelease) do
      UiHelper.releaseScope(g, scope)
    end
  end
end

local function retireKilledCos(st, g, kind, arg, killedCos, allowScopeTagCancel)
  for co in pairs(killedCos) do
    popAllExecFramesForCo(st, g, co)
  end
  local toCancel = {}
  local toRelease = {}
  for scope in pairs(st.liveScopes) do
    if allowScopeTagCancel and kind == "timed" and scope.tags and scope.tags[arg] then
      toCancel[scope] = true
    else
      local retiredFromScope = 0
      for co, tok in pairs(killedCos) do
        if scope.coroutines[co] then
          if type(tok) == "table" then
            scope.retiredTokens = scope.retiredTokens or {}
            scope.retiredTokens[tok] = true
          end
          if scope.coTokens and scope.coTokens[co] then
            scope.retiredTokens = scope.retiredTokens or {}
            scope.retiredTokens[scope.coTokens[co]] = true
            scope.coTokens[co] = nil
          end
          scope.coroutines[co] = nil
          if st.scopes[co] == scope then st.scopes[co] = nil end
          retiredFromScope = retiredFromScope + 1
        end
      end
      if retiredFromScope > 0 then
        scope.liveCount = math.max(0, (scope.liveCount or retiredFromScope) - retiredFromScope)
        if scope.liveCount <= 0 then
          toRelease[scope] = true
        end
      end
    end
  end
  for scope in pairs(toCancel) do
    UiHelper.cancelScope(g, scope)
  end
  for scope in pairs(toRelease) do
    if not toCancel[scope] then
      UiHelper.releaseScope(g, scope)
    end
  end
end

-- Retires ONLY coroutines matching the exact Main.lua scheduler bucket:
--   * kind == "timed" (killTaggedThreads, Main.lua:498-519): matches ONLY active
--     timed waits (wait/waitUnmodified/waitScreenTime) whose wait tag == `arg`.
--     NEVER retires waitUntil event listeners and NEVER reads stale tags from
--     earlier tasks on a reused _coroutinePool thread!
--   * kind == "event" (killWaitUntilThreads, Main.lua:370-376): matches ONLY
--     waitUntil listeners whose event name == `arg` (NEVER thread tags!).
-- Retirement is bound to the per-execution `runToken` on the scope (never permanently
-- on the coroutine object), so Main.lua thread-pool reuse always starts 100% clean.
local function retireByKill(st, g, kind, arg)
  if type(arg) ~= "string" or arg == "" then return end
  local killedCos = {} -- co -> token (or true)
  for co, w in pairs(st.coWait) do
    if type(w) == "table" and w.kind == kind then
      if kind == "timed" and w.tag == arg then
        killedCos[co] = w.token or true
        st.coWait[co] = nil
      elseif kind == "event" and w.event == arg then
        killedCos[co] = w.token or true
        st.coWait[co] = nil
      end
    end
  end
  retireKilledCos(st, g, kind, arg, killedCos, true)
end

-- Retires ONLY event-waiting coroutines belonging to `ownedCos` for `eventName`,
-- leaving external listeners on the same event name 100% untouched (D136 S1 / R8-2).
function UiHelper.retireEventWaitersForCos(g, eventName, ownedCos)
  if type(g) ~= "table" or type(eventName) ~= "string" or eventName == "" or type(ownedCos) ~= "table" then
    return 0
  end
  local st = envOf(g)
  local killedCos = {}
  local count = 0
  for co, w in pairs(st.coWait) do
    if ownedCos[co] and type(w) == "table" and w.kind == "event" and w.event == eventName then
      killedCos[co] = w.token or true
      st.coWait[co] = nil
      count = count + 1
    end
  end
  if count > 0 then
    retireKilledCos(st, g, "event", eventName, killedCos, false)
  end
  return count
end

local function currentScope(st)
  local co = coroutine.running()
  if co then return st.scopes[co] end
  return st.mainScope
end

local function makeHookFn(st, g, name)
  if name == "killTaggedThreads" then
    return function(nextFn, tag, ...)
      local scope = currentScope(st)
      local handler = scope and scope.overrides.killTaggedThreads
      if handler == false then return nil end
      local res
      if type(handler) == "function" then
        local invoked, killedArg = false, tag
        local wrappedNext = function(t2, ...)
          invoked = true
          killedArg = t2
          return nextFn(t2, ...)
        end
        res = table.pack(handler(wrappedNext, tag, ...))
        if invoked then
          retireByKill(st, g, "timed", killedArg)
        end
      else
        res = table.pack(nextFn(tag, ...))
        retireByKill(st, g, "timed", tag)
      end
      reapDeadScopes(st, g)
      return table.unpack(res, 1, res.n)
    end
  end
  if name == "killWaitUntilThreads" then
    return function(nextFn, arg, ...)
      local scope = currentScope(st)
      local handler = scope and scope.overrides.killWaitUntilThreads
      if handler == false then return nil end
      local res
      if type(handler) == "function" then
        local invoked, killedArg = false, arg
        local wrappedNext = function(a2, ...)
          invoked = true
          killedArg = a2
          return nextFn(a2, ...)
        end
        res = table.pack(handler(wrappedNext, arg, ...))
        if invoked then
          retireByKill(st, g, "event", killedArg)
        end
      else
        res = table.pack(nextFn(arg, ...))
        retireByKill(st, g, "event", arg)
      end
      reapDeadScopes(st, g)
      return table.unpack(res, 1, res.n)
    end
  end
  if name == "thread" then
    return function(nextFn, fn, ...)
      local scope = currentScope(st)
      if not scope then return nextFn(fn, ...) end
      if scope.cancelled then return nil end
      local handler = scope.overrides.thread
      if handler == false then return nil end
      if type(fn) ~= "function" then
        if type(handler) == "function" then return handler(nextFn, fn, ...) end
        return nextFn(fn, ...)
      end
      -- Track child lifetime on scope so surviving child threads retain their
      -- scoped hooks/views even if the parent coroutine exits first.
      scope.liveCount = (scope.liveCount or 1) + 1
      local child = function(...)
        local co = coroutine.running()
        local prev
        if co then
          prev = st.scopes[co]
          st.scopes[co] = scope
          scope.coroutines[co] = true
        end
        local ok, err = pcall(fn, ...)
        local wasTracked = (not co) or (scope.coroutines[co] == true)
        if co then
          if st.scopes[co] == scope then st.scopes[co] = prev end
          scope.coroutines[co] = nil
        end
        if wasTracked then
          scope.liveCount = math.max(0, (scope.liveCount or 1) - 1)
          if scope.liveCount == 0 and scope.autoRelease then
            UiHelper.releaseScope(g, scope)
          end
        end
        if not ok and err ~= CANCEL_SENTINEL then error(err, 0) end
      end
      if type(handler) == "function" then
        local okSpawn, resSpawn = pcall(handler, nextFn, child, ...)
        if not okSpawn then
          scope.liveCount = math.max(0, (scope.liveCount or 1) - 1)
          if scope.liveCount == 0 and scope.autoRelease then UiHelper.releaseScope(g, scope) end
          error(resSpawn, 0)
        end
        return resSpawn
      end
      local okSpawn, resSpawn = pcall(nextFn, child, ...)
      if not okSpawn then
        scope.liveCount = math.max(0, (scope.liveCount or 1) - 1)
        if scope.liveCount == 0 and scope.autoRelease then UiHelper.releaseScope(g, scope) end
        error(resSpawn, 0)
      end
      return resSpawn
    end
  end
  return function(nextFn, ...)
    local scope = currentScope(st)
    if not scope then return nextFn(...) end
    local handler = scope.overrides[name]
    if handler == nil then return nextFn(...) end
    if handler == false then return nil end
    return handler(nextFn, ...)
  end
end

local function retainHook(st, g, name)
  local n = (st.activeCount[name] or 0) + 1
  st.activeCount[name] = n
  if n > 1 then return end
  if type(g[name]) ~= "function" then return end
  local hookFn = makeHookFn(st, g, name)
  if st.reg then
    Hooks.set(st.reg, g, name, UiHelper.HOOK_OWNER, hookFn, UiHelper.HOOK_PRIORITY)
    st.installed[name] = true
  else
    local prev = g[name]
    local wrapper = function(...) return hookFn(prev, ...) end
    st.saved[name] = { prev = prev, wrapper = wrapper }
    g[name] = wrapper
  end
end

local function releaseHook(st, g, name)
  local n = (st.activeCount[name] or 0) - 1
  if n > 0 then
    st.activeCount[name] = n
    return
  end
  st.activeCount[name] = nil
  if st.installed[name] then
    st.installed[name] = nil
    if st.reg then Hooks.remove(st.reg, g, name, UiHelper.HOOK_OWNER) end
  end
  local saved = st.saved[name]
  if saved then
    st.saved[name] = nil
    if g[name] == saved.wrapper then g[name] = saved.prev end
  end
end

-- Creates a coroutine scope object. Call UiHelper.enterScope / leaveScope around
-- synchronous calls, or UiHelper.runInScope / spawnScoped for coroutines.
-- overrides: map of globalName -> false (no-op) | function(nextFn, ...).
function UiHelper.newScope(overrides)
  return {
    overrides = overrides or {},
    coroutines = setmetatable({}, { __mode = "k" }),
    coTokens = setmetatable({}, { __mode = "k" }),
    retiredTokens = {},
    tags = {},
    liveCount = 0,
    hasMain = false,
    autoRelease = false,
    cancelled = false,
    retained = false,
    retainedNames = nil,
    onRelease = nil,
  }
end

function UiHelper.retainScope(g, scope)
  if scope.retained then return end
  local st = envOf(g)
  reapDeadScopes(st, g)
  local names, seen = {}, {}
  local function addName(n)
    if not seen[n] then seen[n] = true; names[#names + 1] = n end
  end
  for name in pairs(scope.overrides) do addName(name) end
  if scope.overrides.thread == nil then addName("thread") end
  if type(g.killTaggedThreads) == "function" then addName("killTaggedThreads") end
  if type(g.killWaitUntilThreads) == "function" then addName("killWaitUntilThreads") end
  scope.retained = true
  scope.retainedNames = names
  st.liveScopes[scope] = true
  for _, name in ipairs(names) do retainHook(st, g, name) end
end

function UiHelper.releaseScope(g, scope)
  if not scope or not scope.retained then return end
  scope.retained = false
  local st = envOf(g)
  st.liveScopes[scope] = nil
  if type(scope.onRelease) == "function" then
    local cb = scope.onRelease
    scope.onRelease = nil
    pcall(cb)
  end
  for co in pairs(scope.coroutines) do
    if st.scopes[co] == scope then st.scopes[co] = nil end
    scope.coroutines[co] = nil
  end
  if st.mainScope == scope then st.mainScope = nil end
  scope.hasMain = false
  for _, name in ipairs(scope.retainedNames or {}) do releaseHook(st, g, name) end
  scope.retainedNames = nil
end

function UiHelper.reapDeadScopes(g)
  if type(g) ~= "table" then return end
  reapDeadScopes(envOf(g), g)
end

-- Deprecated no-op retained for API compatibility: wait tags are tracked
-- strictly per active wait invocation (Main.lua:498-519), never pinned onto
-- pooled coroutine objects across task lifetimes (D136 S1 / R7-2).
function UiHelper.tagCoroutine() end

-- Executes fn(...) synchronously inside a coroutine-scoped hook context.
function UiHelper.runScoped(g, overrides, fn, ...)
  local st = envOf(g)
  local scope = UiHelper.newScope(overrides)
  scope.autoRelease = true
  scope.liveCount = 1
  UiHelper.retainScope(g, scope)
  local co = coroutine.running()
  local prev
  if co then
    prev = st.scopes[co]
    st.scopes[co] = scope
    scope.coroutines[co] = true
  else
    prev = st.mainScope
    st.mainScope = scope
    scope.hasMain = true
  end
  local res = table.pack(pcall(fn, ...))
  if co then
    if st.scopes[co] == scope then st.scopes[co] = prev end
    scope.coroutines[co] = nil
  else
    if st.mainScope == scope then st.mainScope = prev end
    scope.hasMain = false
  end
  scope.liveCount = math.max(0, (scope.liveCount or 1) - 1)
  if scope.liveCount == 0 or scope.cancelled then
    UiHelper.releaseScope(g, scope)
  end
  if not res[1] then
    if res[2] == CANCEL_SENTINEL then return false, CANCEL_SENTINEL end
    return false, res[2]
  end
  return true, table.unpack(res, 2, res.n)
end

-- Starts fn() in g.thread (or synchronously if g.thread is absent) with `scope`
-- active for the lifetime of the coroutine and all its child threads.
-- Calls onFinish(ok, err) once when the main scoped function returns or errors.
function UiHelper.spawnScoped(g, scope, fn, onFinish)
  local st = envOf(g)
  UiHelper.retainScope(g, scope)
  local function runner()
    local co = coroutine.running()
    local prev
    if co then
      prev = st.scopes[co]
      st.scopes[co] = scope
      scope.coroutines[co] = true
    else
      prev = st.mainScope
      st.mainScope = scope
    end
    local ok, err = pcall(fn)
    if co then
      st.scopes[co] = prev
      scope.coroutines[co] = nil
    else
      st.mainScope = prev
    end
    UiHelper.releaseScope(g, scope)
    if type(onFinish) == "function" then onFinish(ok, err) end
  end
  if type(g.thread) == "function" then
    local ok, err = pcall(g.thread, runner)
    if not ok then
      UiHelper.releaseScope(g, scope)
      if type(onFinish) == "function" then onFinish(false, err) end
      return false, err
    end
    return true
  else
    runner()
    return true
  end
end

-- Cancels a scope started with spawnScoped and releases its hooks immediately.
function UiHelper.cancelScope(g, scope)
  if not scope then return end
  scope.cancelled = true
  UiHelper.releaseScope(g, scope)
end

-- Executes fn(...) inside a coroutine-scoped hook context AND overlays
-- isolated concrete view tables onto specified keys of `g` ONLY while the
-- scoped coroutine (or its surviving child threads) is actively executing.
--
-- Lifecycle invariants (Lua 5.2 safe, D136 S1 / F-R3-1):
--   1. `savedGlobals` is grabbed freshly on stack 0 -> 1 and restored+cleared
--      immediately on stack 1 -> 0 (including every wait* yield), so external
--      replacements of globals during wait() are 100% preserved and killed
--      coroutines leave zero pinned references or proxy leaks.
--   2. Before any wait* yield, ALL frames belonging to the yielding coroutine
--      (across arbitrarily nested scopes) are popped together and re-pushed in
--      original order upon resume.
--   3. Surviving child threads spawned via g.thread keep their isolated views
--      until the last child completes (liveCount == 0) or the scope is cancelled
--      / killed via killTaggedThreads.
local YIELD_WAIT_FNS = { "wait", "waitUnmodified", "waitScreenTime", "waitUntil" }

function UiHelper.runWithScopedGlobals(g, globalViews, overrides, fn, ...)
  local st = envOf(g)
  local views = type(globalViews) == "table" and globalViews or {}
  local scopeTag = { released = false }

  local merged = {}
  for k, v in pairs(overrides or {}) do merged[k] = v end

  local scope
  for _, waitName in ipairs(YIELD_WAIT_FNS) do
    local inner = merged[waitName]
    if inner ~= false then
      local isEventWait = (waitName == "waitUntil")
      merged[waitName] = function(nextFn, a1, a2, ...)
        local co = currentCoKey()
        local rawCo = coroutine.running()
        -- Match retail Main.lua:46-57 & 198-204: record the ACTUAL event/tag
        -- delivered to the underlying scheduler (including any private namespace
        -- rewrite performed by `inner`, D136 S1 / R8-2).
        local runToken = (rawCo and scope and scope.coTokens and scope.coTokens[rawCo]) or {}
        local waitRec = nil
        local function recordAndCall(callA1, callA2, ...)
          if rawCo then
            local actualTag = (type(callA2) == "string" and callA2 ~= "") and callA2 or "Untagged"
            waitRec = {
              kind = isEventWait and "event" or "timed",
              tag = actualTag,
              event = (isEventWait and type(callA1) == "string") and callA1 or nil,
              token = runToken,
            }
            st.coWait[rawCo] = waitRec
          end
          return nextFn(callA1, callA2, ...)
        end
        local suspended = popAllExecFramesForCo(st, g, co)
        local res
        if type(inner) == "function" then
          res = table.pack(pcall(inner, recordAndCall, a1, a2, ...))
        else
          res = table.pack(pcall(recordAndCall, a1, a2, ...))
        end
        if rawCo and waitRec and st.coWait[rawCo] == waitRec then
          st.coWait[rawCo] = nil
        end
        local retired = (scope and scope.retiredTokens and scope.retiredTokens[runToken] == true)
          or scopeTag.released == true
        if retired then
          -- Never return into presentation code against real globals after kill/cancel.
          error(CANCEL_SENTINEL, 0)
        end
        for i = 1, #suspended do
          local f = suspended[i]
          if not f.scope.released then
            st.execStack[#st.execStack + 1] = f
          end
        end
        if #suspended > 0 then
          applyExecStack(st, g)
        end
        if not res[1] then error(res[2], 0) end
        return table.unpack(res, 2, res.n)
      end
    end
  end

  local innerThread = merged.thread
  if innerThread ~= false then
    merged.thread = function(nextFn, childFn, ...)
      if type(childFn) ~= "function" then
        if type(innerThread) == "function" then return innerThread(nextFn, childFn, ...) end
        return nextFn(childFn, ...)
      end
      local wrappedChild = function(...)
        local co = currentCoKey()
        local rawCo = coroutine.running()
        local childToken = {}
        if rawCo then
          st.coWait[rawCo] = nil
          if scope and scope.coTokens then scope.coTokens[rawCo] = childToken end
        end
        if not scopeTag.released then
          pushExecFrame(st, g, co, views, scopeTag)
        end
        local okC, errC = pcall(childFn, ...)
        popExecFrame(st, g, co, scopeTag)
        if rawCo then
          if st.coWait[rawCo] and st.coWait[rawCo].token == childToken then st.coWait[rawCo] = nil end
          if scope and scope.coTokens and scope.coTokens[rawCo] == childToken then scope.coTokens[rawCo] = nil end
        end
        if not okC and errC ~= CANCEL_SENTINEL then error(errC, 0) end
      end
      if type(innerThread) == "function" then
        return innerThread(nextFn, wrappedChild, ...)
      end
      return nextFn(wrappedChild, ...)
    end
  end

  scope = UiHelper.newScope(merged)
  scope.autoRelease = true
  scope.liveCount = 1
  scope.onRelease = function()
    purgeScopeExecFrames(st, g, scopeTag)
  end
  UiHelper.retainScope(g, scope)
  local co = coroutine.running()
  local parentToken = {}
  local prev
  if co then
    prev = st.scopes[co]
    st.scopes[co] = scope
    scope.coroutines[co] = true
    scope.coTokens[co] = parentToken
    st.coWait[co] = nil
  else
    prev = st.mainScope
    st.mainScope = scope
    scope.hasMain = true
  end

  local runArgs = table.pack(...)
  local coK = currentCoKey()
  pushExecFrame(st, g, coK, views, scopeTag)
  local res = table.pack(pcall(fn, table.unpack(runArgs, 1, runArgs.n)))
  popExecFrame(st, g, coK, scopeTag)

  if co then
    if st.coWait[co] and st.coWait[co].token == parentToken then st.coWait[co] = nil end
    if scope.coTokens[co] == parentToken then scope.coTokens[co] = nil end
    if st.scopes[co] == scope then st.scopes[co] = prev end
    scope.coroutines[co] = nil
  else
    if st.mainScope == scope then st.mainScope = prev end
    scope.hasMain = false
  end
  local alreadyRetired = scope.retiredTokens[parentToken] == true
  if not alreadyRetired then
    scope.liveCount = math.max(0, (scope.liveCount or 1) - 1)
  end
  if scope.liveCount == 0 or scope.cancelled then
    UiHelper.releaseScope(g, scope)
  end

  if not res[1] then
    if res[2] == CANCEL_SENTINEL then return false, CANCEL_SENTINEL end
    return false, res[2]
  end
  return true, table.unpack(res, 2, res.n)
end

-- Concrete deep copy (cycle-safe) so Lua 5.2 next(), pairs(), ipairs(), #,
-- table.insert, false booleans, and deep writes all behave 100% natively with
-- zero mutation of `base` (D136 S1 / F-R3-1).
local function deepCopyTable(val, seen)
  if type(val) ~= "table" then return val end
  if seen[val] then return seen[val] end
  local copy = {}
  seen[val] = copy
  for k, v in pairs(val) do
    copy[deepCopyTable(k, seen)] = deepCopyTable(v, seen)
  end
  return copy
end

function UiHelper.readOnlyProxy(base, overrides)
  local seen = {}
  local out = {}
  if type(base) == "table" then
    seen[base] = out
    for k, v in pairs(base) do
      if not (type(overrides) == "table" and overrides[k] ~= nil) then
        out[k] = deepCopyTable(v, seen)
      end
    end
  end
  if type(overrides) == "table" then
    for k, v in pairs(overrides) do
      out[k] = type(v) == "table" and deepCopyTable(v, {}) or v
    end
  end
  return out
end

-- SetConfigOption guard that lets runtime presentation options pass while
-- blocking persistent/player settings (ShowGameplayTimer, TooltipShowDelay...).
local RUNTIME_CONFIG = {
  FullscreenEffectGroup = true, UseOcclusion = true, ExclusiveInteractGroup = true,
  FlipMapThings = true, BlockGameplayTimer = true, ScreenEdgeIndicatorOpacity = true,
  LuaGCStepSize = true, GamepadCursorControl = true, ZeroMouseTether = true,
  SubtitleASubString = true, FreeFormSelecSearchFromId = true,
}

function UiHelper.isRuntimeConfig(g, name)
  if type(name) ~= "string" then return false end
  if RUNTIME_CONFIG[name] or name:sub(1, 14) == "FreeFormSelect" then return true end
  local defaults = type(g) == "table" and type(g.GamepadNavigationDefaults) == "table" and g.GamepadNavigationDefaults
  if defaults then
    for _, v in pairs(defaults) do if v == name then return true end end
  end
  return false
end

function UiHelper.safeSetConfigOption(g)
  return function(nextFn, args, ...)
    if type(args) == "table" and UiHelper.isRuntimeConfig(g, args.Name) then
      return nextFn(args, ...)
    end
    return nil
  end
end

return UiHelper
