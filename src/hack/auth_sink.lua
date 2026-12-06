-- Authority headless visibility sink and per-seat combinators (B10 / B12, D078).
--
-- Core principle: gameplay state and logic remain in retail Lua on the authority;
-- presentation and UI are zero-writeback visibility sinks. Rather than copying
-- retail logic into parallel data-only clones or maintaining a 93KB static
-- fixedWait table, authority code executes retail functions directly inside:
--   1. `AuthSink.runHeadless(g, opts, fn, ...)` — coroutine-scoped visibility
--      sink over the single Hooks chain (falling back cleanly when a test has
--      no Hooks registry), silencing pure visuals, screen UI, audio, and
--      optional decorative waits while preserving all gameplay state writes.
--   2. `AuthSink.withSeat` / `AuthSink.threadWithSeat` / `AuthSink.forEachSeat` /
--      `AuthSink.grantResourceToSeat` — unified per-seat execution combinators
--      over SeatContext and Personal.hold (including Crossroads parked mode).

local Hooks = import("hack/hooks.lua")
local SeatContext = import("hack/seat_context.lua")
local Personal = import("hack/seat_personal.lua")
local TaskAlias = import("hack/task_alias.lua")
local PresentationEffects = import("gameplay/presentation_effects.lua")
local AudioDecouple = import("core/audio_decouple.lua")

local AuthSink = {}

AuthSink.HOOK_OWNER = "authSink"
AuthSink.HOOK_PRIORITY = Hooks.PRIORITY.authlean or 55

AuthSink.PURE_VISUAL_SINKS = PresentationEffects.sinks or {}
AuthSink.PURE_VISUAL_SET = {}
for _, name in ipairs(AuthSink.PURE_VISUAL_SINKS) do
  AuthSink.PURE_VISUAL_SET[name] = true
end

-- Additional retail presentation/UI helpers safe to sink inside scoped
-- runHeadless() calls (not sunk globally on the authority because live combat,
-- world_view, flashback/credits, or D101 camera still observe them).
AuthSink.UI_SCREEN_SINKS = {
  "PlayVoiceLines",
  "PlayVoiceLine",
  "SetAnimation",
  "StopAnimation",
  "SetAlpha",
  "StopStatusAnimation",
  "AltAspectRatioFramesShow",
  "AltAspectRatioFramesHide",
  "HideCombatUI",
  "ShowCombatUI",
  "OnScreenOpened",
  "OnScreenCloseStarted",
  "OnScreenCloseFinished",
  "CloseScreen",
  "Attach",
  "AttachLua",
  "SetInteractProperty",
  "CreateScreenObstacle",
  "SpawnScreenObstacle",
  "CreateTextBoxWithFormat",
  "LockCamera",
  "AdjustZoom",
  "SetCameraClamp",
  "ClearCameraClamp",
  "CreateCameraWalls",
  "DestroyCameraWalls",
}

local MAIN = {}
local NIL = {}
local function noop() end
local function coKey() return coroutine.running() or MAIN end

-- Per-coroutine scope stack (weak keys so finished coroutines are collected).
local scopes = setmetatable({}, { __mode = "k" })

-- Refcounted active hook installations keyed by Hooks registry or raw game table.
local activeMounts = setmetatable({}, { __mode = "k" })

function AuthSink.activeScope()
  local stack = scopes[coKey()]
  if not stack or #stack == 0 then return nil end
  local top = stack[#stack]
  if top.paused then return nil end
  return top
end

-- Temporarily pause the current coroutine's headless scope while calling fn(...)
-- (e.g. DisplayTextLine invoking PlayTextLine for a chosen branch so gameplay
-- line functions inside the branch are not accidentally sunk).
function AuthSink.pause(fn, ...)
  local key = coKey()
  local stack = scopes[key]
  if not stack or #stack == 0 then return fn(...) end
  stack[#stack + 1] = { paused = true }
  local out = table.pack(pcall(fn, ...))
  stack[#stack] = nil
  if not out[1] then error(out[2], 0) end
  return table.unpack(out, 2, out.n)
end

local function sinkReturn(scope, name)
  if scope.stats then scope.stats.sunk = (scope.stats.sunk or 0) + 1 end
  if scope.syntheticScreenIds and (name == "CreateScreenObstacle" or name == "SpawnScreenObstacle") then
    scope.nextSyntheticId = (scope.nextSyntheticId or 0) - 1
    return scope.nextSyntheticId
  end
  if name == "PlaySpeech" or name == "PlaySpeechCue" then
    return 0
  end
  return nil
end

local function makeAudioCtx(g)
  if type(g) ~= "table" then return nil end
  if type(g.GameState) ~= "table" and type(g.CurrentRun) ~= "table" then return nil end
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  g.CurrentRun.Hero = type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or {}
  g.CurrentRun.CurrentRoom = type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or {}
  return {
    game = g,
    state = {
      GameState = g.GameState,
      CurrentRun = g.CurrentRun,
      MapState = type(g.MapState) == "table" and g.MapState or nil,
      SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or nil,
      SessionState = type(g.SessionState) == "table" and g.SessionState or nil,
      ActiveEnemies = type(g.ActiveEnemies) == "table" and g.ActiveEnemies or nil,
      NamedRequirementsData = type(rawget(g, "NamedRequirementsData")) == "table" and rawget(g, "NamedRequirementsData") or nil,
    },
    env = nil, -- silent authority: zero Layer-3 audio playback, 100% deterministic SpeechRecord writes
  }
end

local function resolveGlobalVoiceLines(ctx, lines)
  if type(lines) == "table" and type(lines.GlobalVoiceLines) == "string" then
    local gvl = type(ctx.game) == "table" and rawget(ctx.game, "GlobalVoiceLines") or nil
    if type(gvl) == "table" and type(gvl[lines.GlobalVoiceLines]) == "table" then
      return gvl[lines.GlobalVoiceLines]
    end
  end
  return lines
end

local function commitVoiceTable(ctx, lines, parentCtx, parentGroup, source, args, cuesOut)
  lines = resolveGlobalVoiceLines(ctx, lines)
  if type(lines) ~= "table" then return 0 end
  cuesOut = cuesOut or {}
  local playOnceCtx = lines.PlayOnceContext or parentCtx

  -- Single cue line: validate parent group + line GameStateRequirements & PlayOnce
  if type(lines.Cue) == "string" and lines.Cue ~= "" then
    if AudioDecouple.isLineEligible(ctx, lines, {
      playOnceContext = playOnceCtx,
      parentLine = parentGroup,
      source = source,
      args = args,
    }) then
      local res = AudioDecouple.commitSpeechRecord(ctx, lines, { context = playOnceCtx })
      if res and res.committed then
        cuesOut[#cuesOut + 1] = res.cue
        return 1
      end
    end
    return 0
  end

  -- Group table: validate whole group eligibility FIRST (AudioLogic.lua:618, :1209, :1220)
  if not AudioDecouple.isGroupEligible(ctx, lines, {
    playOnceContext = playOnceCtx,
    parentLine = parentGroup,
    source = source,
    args = args,
  }) then
    return 0
  end

  local hasDirectCue, hasNestedGroup = false, false
  for i = 1, #lines do
    local entry = resolveGlobalVoiceLines(ctx, lines[i])
    if type(entry) == "table" then
      if type(entry.Cue) == "string" and entry.Cue ~= "" then
        hasDirectCue = true
      elseif #entry > 0 then
        hasNestedGroup = true
      end
    end
  end

  local committed = 0
  if hasDirectCue and (not hasNestedGroup or lines.RandomRemaining == true) then
    local res = AudioDecouple.playVoiceLines(ctx, lines, {
      context = playOnceCtx,
      playOnceContext = playOnceCtx,
      parentLine = parentGroup,
      source = source,
      args = args,
      skipGroupCheck = true, -- group already validated above (avoid double-sampling ChanceToPlay)
    })
    if type(res) == "table" and type(res.cues) == "table" then
      for i = 1, #res.cues do
        cuesOut[#cuesOut + 1] = res.cues[i]
      end
      committed = committed + #res.cues
    end
    if committed > 0 and (lines.BreakIfPlayed or lines.PlayFirstEligible or (type(args) == "table" and args.BreakIfPlayed)) then
      return committed
    end
    if hasNestedGroup then
      for i = 1, #lines do
        local entry = resolveGlobalVoiceLines(ctx, lines[i])
        if type(entry) == "table" and (type(entry.Cue) ~= "string" or entry.Cue == "") and #entry > 0 then
          local n = commitVoiceTable(ctx, entry, playOnceCtx, lines, source, args, cuesOut)
          committed = committed + n
          if n > 0 and (lines.BreakIfPlayed or entry.BreakIfPlayed or (type(args) == "table" and args.BreakIfPlayed)) then
            break
          end
        end
      end
    end
  elseif hasNestedGroup then
    -- Preserve exact retail AudioLogic.lua:970-1000 ipairs evaluation & RNG order across mixed/nested entries
    for i = 1, #lines do
      local entry = resolveGlobalVoiceLines(ctx, lines[i])
      if type(entry) == "table" and ((type(entry.Cue) == "string" and entry.Cue ~= "") or #entry > 0) then
        local n = commitVoiceTable(ctx, entry, playOnceCtx, lines, source, args, cuesOut)
        committed = committed + n
        if n > 0 and (lines.BreakIfPlayed or lines.PlayFirstEligible or entry.BreakIfPlayed or (type(args) == "table" and args.BreakIfPlayed)) then
          break
        end
      end
    end
  end

  return committed
end

-- D137 W4-B1 / W5-C (Astra #10 / Opus F-5): Silent authority audio interception NEVER
-- drops eligible SpeechRecord state writes and NEVER commits ineligible lines/groups;
-- delegates deterministically to AudioDecouple with retail group/parent/line eligibility.
function AuthSink.commitSilencedAudio(g, name, a1, a2, a3, a4, a5)
  local ctx = makeAudioCtx(g)
  if not ctx then return nil end
  if name == "PlayVoiceLines" then
    local cues = {}
    local committed = commitVoiceTable(ctx, a1, nil, nil, a3, a4, cues)
    return { committed = committed, cues = cues }
  elseif name == "PlayVoiceLine" then
    if type(a1) == "table" then
      local cues = {}
      local committed = commitVoiceTable(ctx, a1, nil, a3, a4, a5, cues)
      return { committed = committed, cues = cues }
    end
    return { committed = 0, cues = {} }
  elseif name == "PlaySpeech" or name == "PlaySpeechCue" then
    local cue = type(a1) == "table" and a1.Name or (type(a1) == "string" and a1 or nil)
    if type(cue) == "string" and cue ~= "" and cue ~= "/EmptyCue" then
      local res = AudioDecouple.commitSpeechRecord(ctx, { Cue = cue })
      return { committed = (res and res.committed) and 1 or 0, cues = (res and res.committed) and { cue } or {} }
    end
    return { committed = 0, cues = {} }
  end
  return nil
end

local function dispatchFor(name, nextFn, ...)
  local scope = AuthSink.activeScope()
  if scope then
    local override = scope.overrides and scope.overrides[name]
    if override then return override(nextFn, ...) end
    if scope.sinks and scope.sinks[name] then
      if name == "PlayVoiceLines" or name == "PlayVoiceLine" or name == "PlaySpeech" or name == "PlaySpeechCue" then
        AuthSink.commitSilencedAudio(scope.gameTable, name, ...)
      end
      return sinkReturn(scope, name)
    end
  end
  if type(nextFn) == "function" then return nextFn(...) end
  return nil
end

local function mountOf(target)
  local m = activeMounts[target]
  if not m then
    m = { counts = {}, viaHooks = {}, saved = {}, dispatchers = {} }
    activeMounts[target] = m
  end
  return m
end

local function acquire(g, reg, names, explicit)
  local target = reg or g
  local m = mountOf(target)
  local acquired = {}
  for _, name in ipairs(names) do
    local prev = m.counts[name] or 0
    if prev == 0 then
      local raw = rawget(g, name)
      local hasFn = type(raw) == "function"
      if reg and hasFn then
        Hooks.set(reg, g, name, AuthSink.HOOK_OWNER, function(nextFn, ...)
          return dispatchFor(name, nextFn, ...)
        end, AuthSink.HOOK_PRIORITY)
        m.viaHooks[name] = true
        m.counts[name] = 1
        acquired[#acquired + 1] = name
      elseif hasFn or explicit[name] then
        local orig = hasFn and raw or nil
        m.saved[name] = (raw == nil) and NIL or raw
        local disp = function(...)
          return dispatchFor(name, orig or noop, ...)
        end
        m.dispatchers[name] = disp
        rawset(g, name, disp)
        m.viaHooks[name] = false
        m.counts[name] = 1
        acquired[#acquired + 1] = name
      end
    else
      m.counts[name] = prev + 1
      acquired[#acquired + 1] = name
    end
  end
  return acquired
end

local function release(g, reg, acquired)
  local target = reg or g
  local m = activeMounts[target]
  if not m then return end
  for _, name in ipairs(acquired) do
    local left = (m.counts[name] or 1) - 1
    if left <= 0 then
      m.counts[name] = nil
      if m.viaHooks[name] and reg then
        Hooks.remove(reg, g, name, AuthSink.HOOK_OWNER)
      elseif m.dispatchers[name] and rawget(g, name) == m.dispatchers[name] then
        local saved = m.saved[name]
        if saved == NIL then
          rawset(g, name, nil)
        else
          rawset(g, name, saved)
        end
      end
      m.viaHooks[name] = nil
      m.saved[name] = nil
      m.dispatchers[name] = nil
    else
      m.counts[name] = left
    end
  end
end

local function addNames(set, explicit, src, isExplicit)
  if type(src) ~= "table" then return end
  if #src > 0 then
    for _, name in ipairs(src) do
      if type(name) == "string" then
        set[name] = true
        if isExplicit then explicit[name] = true end
      end
    end
  end
  for k, v in pairs(src) do
    if type(k) == "string" and v then
      set[k] = true
      if isExplicit then explicit[k] = true end
    end
  end
end

-- Execute fn(...) inside a coroutine-scoped headless visibility sink on game table `g`.
-- opts:
--   hooks / game        optional Hooks registry (or Game instance with :Hooks())
--   includeVisual       default true; sink PURE_VISUAL_SINKS + UI_SCREEN_SINKS
--   skipWaits           default false; sink wait & waitUnmodified (never waitUntil)
--   syntheticScreenIds  default false; CreateScreenObstacle/SpawnScreenObstacle return -1, -2, ...
--   extraSinks          list or { Name = true } of extra globals to sink in this scope
--   overrides           { Name = function(nextFn, ...) ... end } for scoped intercepts
--   stats               optional { sunk = 0 } counter table
function AuthSink.runHeadless(g, opts, fn, ...)
  opts = opts or {}
  local reg = opts.hooks
  if not reg and type(opts.game) == "table" and type(opts.game.Hooks) == "function" then
    reg = opts.game:Hooks()
  end

  local sinkSet, explicit = {}, {}
  if opts.includeVisual ~= false then
    addNames(sinkSet, explicit, AuthSink.PURE_VISUAL_SINKS, false)
    addNames(sinkSet, explicit, AuthSink.UI_SCREEN_SINKS, false)
  end
  if opts.skipWaits then
    sinkSet.wait, explicit.wait = true, true
    sinkSet.waitUnmodified, explicit.waitUnmodified = true, true
  end
  if opts.syntheticScreenIds then
    sinkSet.CreateScreenObstacle, explicit.CreateScreenObstacle = true, true
    sinkSet.SpawnScreenObstacle, explicit.SpawnScreenObstacle = true, true
  end
  addNames(sinkSet, explicit, opts.extraSinks, true)

  local overrides = opts.overrides
  local nameSet = {}
  for name in pairs(sinkSet) do nameSet[name] = true end
  if type(overrides) == "table" then
    for name, fnOverride in pairs(overrides) do
      if type(fnOverride) == "function" then
        nameSet[name] = true
        explicit[name] = true
      end
    end
  end

  local names = {}
  for name in pairs(nameSet) do names[#names + 1] = name end
  table.sort(names)

  local scope = {
    gameTable = g,
    sinks = sinkSet,
    overrides = overrides,
    syntheticScreenIds = opts.syntheticScreenIds == true,
    stats = opts.stats,
  }

  local acquired = acquire(g, reg, names, explicit)
  local key = coKey()
  local stack = scopes[key]
  if not stack then
    stack = {}
    scopes[key] = stack
  end
  stack[#stack + 1] = scope

  local out = table.pack(pcall(fn, ...))

  stack[#stack] = nil
  if #stack == 0 then scopes[key] = nil end
  release(g, reg, acquired)

  if not out[1] then error(out[2], 0) end
  return table.unpack(out, 2, out.n)
end

-- ---- Per-seat execution combinators (B10) ----------------------------------

local function seatContextOf(game)
  return type(game.SeatContext) == "function" and game:SeatContext() or game.seatContext
end

local function isParked(P)
  return P ~= nil and (P.parked == true or P.parkSuspended == true)
end

-- True when `seat` can execute retail data logic on this authority (either it
-- has a bound hero in the loaded room, or the Crossroads personal tables are
-- parked and the seat has an identity in the partition).
function AuthSink.canAct(game, seat)
  if type(game.SeatHero) == "function" then
    local hero = game:SeatHero(seat)
    if type(hero) == "table" then return true end
  end
  local s = seatContextOf(game)
  local P = s and s.personal
  return isParked(P) and P.seatId ~= nil and P.seatId[seat] ~= nil
end

-- Run fn(...) synchronously in `seat`'s context (its hero is CurrentRun.Hero,
-- its personal partition is live in GameState/CurrentRun, lifting Crossroads
-- park cleanly when parked).
function AuthSink.withSeat(game, seat, fn, ...)
  local g = rom.game
  local hero = type(game.SeatHero) == "function" and game:SeatHero(seat) or nil
  local s = seatContextOf(game)
  local P = s and s.personal
  local parked = isParked(P)
  if type(hero) ~= "table" and not parked then return nil end
  if P then Personal.hold(P, g, seat) end
  local out
  if parked or not (s and SeatContext.active(s) and type(g.CurrentRun) == "table") then
    out = table.pack(pcall(fn, ...))
  else
    out = table.pack(pcall(SeatContext.scoped, s, g.CurrentRun, hero, fn, ...))
  end
  if P then Personal.release(P, g) end
  if not out[1] then error(out[2], 0) end
  return table.unpack(out, 2, out.n)
end

-- Start fn(...) as a retail thread in `seat`'s context (retaining its hero and
-- personal partition hold across waits until the task ends).
function AuthSink.threadWithSeat(game, seat, fn, ...)
  local g = rom.game
  local hero = type(game.SeatHero) == "function" and game:SeatHero(seat) or nil
  local s = seatContextOf(game)
  local P = s and s.personal
  local parked = isParked(P)
  if type(hero) ~= "table" and not parked then return false end
  local task = fn
  if P then
    Personal.hold(P, g, seat)
    task = TaskAlias.wrap(function(...)
      local out = table.pack(pcall(fn, ...))
      Personal.release(P, g)
      if not out[1] then error(out[2], 0) end
      return table.unpack(out, 2, out.n)
    end, fn)
  end
  local ok, err
  if parked or not (s and SeatContext.active(s) and type(g.CurrentRun) == "table") then
    ok, err = pcall(g.thread, task, ...)
  else
    ok, err = pcall(SeatContext.scoped, s, g.CurrentRun, hero, g.thread, task, ...)
  end
  if not ok then
    if P then Personal.release(P, g) end
    error(err, 0)
  end
  return true
end

-- Run fn(seat, ...) in each seat's context (sorted order; defaults to
-- game:OnlineSeats()). Returns a map { [seat] = firstReturnValue }.
function AuthSink.forEachSeat(game, seats, fn, ...)
  local list = {}
  local src = seats or (type(game.OnlineSeats) == "function" and game:OnlineSeats() or {})
  for _, seat in ipairs(src) do list[#list + 1] = seat end
  table.sort(list)
  local results = {}
  for _, seat in ipairs(list) do
    if AuthSink.canAct(game, seat) then
      results[seat] = AuthSink.withSeat(game, seat, fn, seat, ...)
    end
  end
  return results
end

-- Grant a resource to `seat`: online & actable seats run retail AddResource in
-- their own context; offline seats (with a non-placeholder identity) get the
-- resource and lifetime gain written directly into their personal partition.
-- Returns "online", "offline", or nil.
function AuthSink.grantResourceToSeat(game, g, seat, resource, amount, source, args)
  local online = false
  if type(game.OnlineSeats) == "function" then
    for _, s in ipairs(game:OnlineSeats()) do
      if s == seat then online = true; break end
    end
  end
  if online and AuthSink.canAct(game, seat) and type(g.AddResource) == "function" then
    AuthSink.withSeat(game, seat, g.AddResource, resource, amount, source or "Item",
      args or { Silent = true, SkipVoiceLines = true })
    return "online"
  end
  local ctx = seatContextOf(game)
  local P = ctx and ctx.personal
  if not (P and P.seatId and P.seatId[seat]) or Personal.isPlaceholder(P, P.seatId[seat]) then
    return nil
  end
  local t = Personal.value(P, g, seat, "GameState", "Resources")
  Personal.writeOne(P, g, seat, "GameState", "Resources", resource, ((t and t[resource]) or 0) + amount)
  local l = Personal.value(P, g, seat, "GameState", "LifetimeResourcesGained")
  Personal.writeOne(P, g, seat, "GameState", "LifetimeResourcesGained", resource, ((l and l[resource]) or 0) + amount)
  return "offline"
end

-- Grant a resource to a player identified by `playerId`: online seat runs
-- retail AddResource (or custom `onlineFn` if provided), seated offline writes
-- via Personal.writeOne, unseated player writes to P.players[playerId].
function AuthSink.grantResourceByIdentity(game, g, playerId, resource, amount, source, args)
  local ctx = seatContextOf(game)
  local P = ctx and ctx.personal
  if not P then return nil end
  for _, seat in ipairs(type(game.OnlineSeats) == "function" and game:OnlineSeats() or {}) do
    if Personal.identity(P, seat) == playerId and AuthSink.canAct(game, seat) then
      return AuthSink.grantResourceToSeat(game, g, seat, resource, amount, source, args)
    end
  end
  for seat, otherId in pairs(P.seatId or {}) do
    if otherId == playerId then
      return AuthSink.grantResourceToSeat(game, g, seat, resource, amount, source, args)
    end
  end
  local player = P.players and P.players[playerId]
  if type(player) == "table" and type(player.GameState) == "table" then
    if type(player.GameState.Resources) ~= "table" then player.GameState.Resources = {} end
    player.GameState.Resources[resource] = (player.GameState.Resources[resource] or 0) + amount
    if type(player.GameState.LifetimeResourcesGained) ~= "table" then player.GameState.LifetimeResourcesGained = {} end
    player.GameState.LifetimeResourcesGained[resource] = (player.GameState.LifetimeResourcesGained[resource] or 0) + amount
    return "offline"
  end
  return nil
end

return AuthSink
