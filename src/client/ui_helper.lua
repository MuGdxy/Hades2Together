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
      execStack = {}, -- LIFO active execution frames for scoped global views
      origGlobals = {}, -- key -> { value = origVal, refs = integer }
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

local function currentScope(st)
  local co = coroutine.running()
  if co then return st.scopes[co] end
  return st.mainScope
end

local function makeHookFn(st, name)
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
      local child = function(...)
        local co = coroutine.running()
        local prev
        if co then
          prev = st.scopes[co]
          st.scopes[co] = scope
          scope.coroutines[co] = true
        end
        local ok, err = pcall(fn, ...)
        if co then
          st.scopes[co] = prev
          scope.coroutines[co] = nil
        end
        if not ok and err ~= CANCEL_SENTINEL then error(err, 0) end
      end
      if type(handler) == "function" then
        return handler(nextFn, child, ...)
      end
      return nextFn(child, ...)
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
  local hookFn = makeHookFn(st, name)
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
    cancelled = false,
    retained = false,
    retainedNames = nil,
  }
end

function UiHelper.retainScope(g, scope)
  if scope.retained then return end
  local st = envOf(g)
  local names = {}
  for name in pairs(scope.overrides) do names[#names + 1] = name end
  if scope.overrides.thread == nil then names[#names + 1] = "thread" end
  scope.retained = true
  scope.retainedNames = names
  for _, name in ipairs(names) do retainHook(st, g, name) end
end

function UiHelper.releaseScope(g, scope)
  if not scope or not scope.retained then return end
  scope.retained = false
  local st = envOf(g)
  for co in pairs(scope.coroutines) do
    if st.scopes[co] == scope then st.scopes[co] = nil end
    scope.coroutines[co] = nil
  end
  if st.mainScope == scope then st.mainScope = nil end
  for _, name in ipairs(scope.retainedNames or {}) do releaseHook(st, g, name) end
  scope.retainedNames = nil
end

-- Executes fn(...) synchronously inside a coroutine-scoped hook context.
function UiHelper.runScoped(g, overrides, fn, ...)
  local st = envOf(g)
  local scope = UiHelper.newScope(overrides)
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
  end
  local res = table.pack(pcall(fn, ...))
  if co then
    st.scopes[co] = prev
    scope.coroutines[co] = nil
  else
    st.mainScope = prev
  end
  UiHelper.releaseScope(g, scope)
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
-- read-only proxy views onto specified keys of `g` ONLY while the scoped
-- coroutine (or its child threads) is actively executing.
--
-- Maintains a per-environment LIFO active execution frame stack `execStack`:
--   * Entering a coroutine body pushes `{ co, views, scope }` and syncs `g`.
--   * Before any engine yield (wait / waitUnmodified / waitScreenTime / waitUntil),
--     only the yielding coroutine's frame is popped and `g` is re-synced to the
--     new top (so if a synchronous child thread yields inside `g.thread()`, the
--     parent frame remains on top and keeps its views; when the parent also
--     yields, the stack empties and exact original globals are restored with
--     zero frames leaked to other code).
--   * Resuming from wait* pushes `{ co, views, scope }` back (unless scope ended).
--   * Return, error, or cancellation pops the coroutine frame and purges the scope.
local YIELD_WAIT_FNS = { "wait", "waitUnmodified", "waitScreenTime", "waitUntil" }
local MAIN_CO_KEY = {}

local function currentCoKey()
  return coroutine.running() or MAIN_CO_KEY
end

local function syncScopedGlobals(st, g)
  local stack = st.execStack
  local orig = st.origGlobals
  for k, entry in pairs(orig) do
    local val = entry.value
    for i = #stack, 1, -1 do
      local v = stack[i].views[k]
      if v ~= nil then
        val = v
        break
      end
    end
    rawset(g, k, val)
  end
end

local function pushExecFrame(st, g, coKey, views, scopeTag)
  st.execStack[#st.execStack + 1] = { co = coKey, views = views, scope = scopeTag }
  syncScopedGlobals(st, g)
end

local function popExecFrame(st, g, coKey, scopeTag)
  local stack = st.execStack
  for i = #stack, 1, -1 do
    local f = stack[i]
    if f.co == coKey and (scopeTag == nil or f.scope == scopeTag) then
      table.remove(stack, i)
      syncScopedGlobals(st, g)
      return f
    end
  end
  return nil
end

function UiHelper.runWithScopedGlobals(g, globalViews, overrides, fn, ...)
  local st = envOf(g)
  local views = type(globalViews) == "table" and globalViews or {}
  local keys = {}
  for k in pairs(views) do
    keys[#keys + 1] = k
    local entry = st.origGlobals[k]
    if not entry then
      st.origGlobals[k] = { value = rawget(g, k), refs = 1 }
    else
      entry.refs = entry.refs + 1
    end
  end

  local scopeTag = { released = false }

  local function purgeScope()
    if scopeTag.released then return end
    scopeTag.released = true
    local stack = st.execStack
    for i = #stack, 1, -1 do
      if stack[i].scope == scopeTag then
        table.remove(stack, i)
      end
    end
    for _, k in ipairs(keys) do
      local entry = st.origGlobals[k]
      if entry then
        entry.refs = entry.refs - 1
        if entry.refs <= 0 then
          rawset(g, k, entry.value)
          st.origGlobals[k] = nil
        end
      end
    end
    syncScopedGlobals(st, g)
  end

  local merged = {}
  for k, v in pairs(overrides or {}) do merged[k] = v end

  for _, waitName in ipairs(YIELD_WAIT_FNS) do
    local inner = merged[waitName]
    if inner ~= false then
      merged[waitName] = function(nextFn, ...)
        local co = currentCoKey()
        local popped = popExecFrame(st, g, co, scopeTag)
        local res
        if type(inner) == "function" then
          res = table.pack(pcall(inner, nextFn, ...))
        else
          res = table.pack(pcall(nextFn, ...))
        end
        if popped and not scopeTag.released then
          pushExecFrame(st, g, co, views, scopeTag)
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
        if not scopeTag.released then
          pushExecFrame(st, g, co, views, scopeTag)
        end
        local okC, errC = pcall(childFn, ...)
        popExecFrame(st, g, co, scopeTag)
        if not okC then error(errC, 0) end
      end
      if type(innerThread) == "function" then
        return innerThread(nextFn, wrappedChild, ...)
      end
      return nextFn(wrappedChild, ...)
    end
  end

  local runArgs = table.pack(...)
  local ok, res = UiHelper.runScoped(g, merged, function()
    local co = currentCoKey()
    pushExecFrame(st, g, co, views, scopeTag)
    local callRes = table.pack(pcall(fn, table.unpack(runArgs, 1, runArgs.n)))
    popExecFrame(st, g, co, scopeTag)
    purgeScope()
    if not callRes[1] then error(callRes[2], 0) end
    return table.unpack(callRes, 2, callRes.n)
  end)
  purgeScope()
  return ok, res
end

-- Read-only proxy helper: reads from `overrides` first, falls back to `base`,
-- and isolates ALL writes (including nil assignments) into a local scratch
-- table via __newindex so `base` is never mutated.
function UiHelper.readOnlyProxy(base, overrides)
  local scratch = {}
  local NIL_SENTINEL = {}
  for k, v in pairs(overrides or {}) do scratch[k] = v end
  return setmetatable({}, {
    __index = function(_, k)
      local sv = scratch[k]
      if sv ~= nil then
        if sv == NIL_SENTINEL then return nil end
        return sv
      end
      return type(base) == "table" and base[k] or nil
    end,
    __newindex = function(_, k, v)
      scratch[k] = (v == nil) and NIL_SENTINEL or v
    end,
  })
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
