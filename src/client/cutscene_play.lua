-- Guest local major-cutscene synchronized replay engine (D095 + D093 + D040).
--
-- Driven by snap2 room.cut.cue (and retail StartDeathLoopPresentation /
-- HubPostCreditsStartPresentation on Hub_Main entry in D068 local mode):
--   - Replays stock full-screen / return-to-hub cutscenes locally in every
--     guest window using the game's loaded stock assets & presentation code:
--       interstitial              RunInterstitialPresentation (RunIntroData /
--                                 GameOutroData / QuestData)
--       death                     DeathPresentation visual/audio/banner +
--                                 DeathEscapeVFX (D040-safe, nil-killer safe)
--       hub_respawn               StartDeathLoopPresentation (Hub_Main entry)
--       hub_post_credits          HubPostCreditsStartPresentation (Hub_Main)
--       biome_map                 BiomeMapPresentation (cross-biome map)
--       restoration_illustration  DeathAreaRestorationIllustrationPresentation
--       flashback_memory          ShowMemorySequence (Flashback03 memory)
--   - Automatically reports Client:cutscene(id, "done") on natural completion.
--   - Immediately aborts and destroys every screen obstacle, black screen,
--     looping sound, camera lock, and input/combat block on skip, barrier
--     release, or room change (never leaves a guest black-screened or locked).
--   - Strictly D040 compliant: zero persistence, zero platform calls, zero
--     local gameplay spawns or puppet corruption.

local Hooks = import("hack/hooks.lua")
local UiHelper = import("client/ui_helper.lua")
local Fallback = import("gameplay/mp_api.lua").Fallback

local CutscenePlay = {
  HOOK_OWNER = "cutscenePlay",
  HOOK_PRIORITY = 5,
  BLOCK_NAME = "H2TCutscenePlay",
  MAX_HANDLED = 64,
}

local CANCEL_SENTINEL = {}
local COMBAT_KEYS = {
  "Use", "Move", "Rush", "Shout", "Assist",
  "Attack1", "Attack2", "Attack3", "AutoLock", "Gift", "Emote", "Reload",
}

local function call(g, name, ...)
  local fn = type(g) == "table" and g[name]
  if type(fn) ~= "function" then return false, "no " .. tostring(name) end
  return pcall(fn, ...)
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function destroyId(g, id)
  if type(id) ~= "number" or id <= 0 then return end
  if type(g.IdExists) == "function" and g.IdExists({ Id = id }) ~= true then return end
  if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
  if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = id }) end
end

local function recordHandled(st, id, status)
  if id == nil then return end
  st.handled = st.handled or {}
  st.handledOrder = st.handledOrder or {}
  if st.handled[id] == nil then
    st.handledOrder[#st.handledOrder + 1] = id
    while #st.handledOrder > CutscenePlay.MAX_HANDLED do
      local old = table.remove(st.handledOrder, 1)
      st.handled[old] = nil
    end
  end
  st.handled[id] = status
end

function CutscenePlay.new()
  return {
    cutId = nil,
    op = nil,
    state = "idle", -- idle | playing | done | skipped | error
    inst = nil,
    gen = 0,
    active = nil,
    pendingCleanup = nil,
    tasks = setmetatable({}, { __mode = "k" }),
    hubOuterCos = setmetatable({}, { __mode = "k" }),
    prunedReattach = false,
    handled = {},
    handledOrder = {},
    hubPlayedLoads = {},
    played = 0,
    completed = 0,
    cancelled = 0,
    errors = 0,
    lastOp = nil,
    lastError = nil,
    fallbacks = Fallback.newBucket(),
  }
end

local function isHubOp(op)
  return op == "hub_respawn" or op == "hub_post_credits"
end

function CutscenePlay.isActive(st)
  return st ~= nil and st.active ~= nil and not st.active.cancelled
end

-- Camera hold for CameraWindow.guest while a local cutscene controls camera.
function CutscenePlay.camera(st)
  if CutscenePlay.isActive(st) then
    return { hold = "cutscene:" .. tostring(st.active.op or "play") }
  end
  return nil
end

local function recordFallback(st, name, detail)
  local bucket = type(st) == "table" and (st.fallbacks or Fallback.newBucket()) or nil
  if type(st) == "table" then st.fallbacks = bucket end
  return Fallback.record(bucket, name, detail)
end

local function currentHero(g)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local hero = run and type(run.Hero) == "table" and run.Hero or nil
  local id = hero and type(hero.ObjectId) == "number" and hero.ObjectId > 0 and hero.ObjectId or nil
  return hero, id
end

local function currentMapLoad(g)
  return type(g) == "table" and type(g.SessionState) == "table"
    and type(g.SessionState.MapLoads) == "number" and g.SessionState.MapLoads or nil
end

-- Track an obstacle/component id created during a cutscene task.
local function trackId(task, id)
  if not task then return end
  if type(id) == "table" and type(id.Id) == "number" then id = id.Id end
  if type(id) == "number" and id > 0 then
    task.ownedSet = task.ownedSet or {}
    if not task.ownedSet[id] then
      task.ownedSet[id] = true
      task.ownedIds[#task.ownedIds + 1] = id
    end
  end
end

local function trackSound(task, id)
  if not task or type(id) ~= "number" or id <= 0 then return end
  task.ownedSoundIds = task.ownedSoundIds or {}
  if not task.ownedSoundIds[id] then
    task.ownedSoundIds[id] = true
    task.soundIds[#task.soundIds + 1] = id
  end
end

local function trackSpeech(task, id)
  if not task or type(id) ~= "number" or id <= 0 then return end
  task.ownedSoundIds = task.ownedSoundIds or {}
  task.speechIds = task.speechIds or {}
  if not task.ownedSoundIds[id] then
    task.ownedSoundIds[id] = true
    task.speechIds[#task.speechIds + 1] = id
  end
end

local function abortIfCancelled(task)
  if task and task.cancelled then error(CANCEL_SENTINEL, 0) end
end

local function safeWait(g, task, dur, unmodified)
  abortIfCancelled(task)
  if type(dur) ~= "number" or dur <= 0 then return end
  local fn = (unmodified and type(g.waitUnmodified) == "function") and g.waitUnmodified or g.wait
  if type(fn) == "function" then
    fn(dur, task and task.tag or nil)
  end
  abortIfCancelled(task)
end

-- Resolves stock data for an "interstitial" cue.
-- D136 F2 + R13-3: never silently fall back to RunIntroData[1] when cue.tbl or
-- key/idx is absent/unmatched; always return a concrete deep copy via
-- UiHelper.readOnlyProxy so retail UIPresentation.lua:259 writes (`Animations[1].Id`)
-- never mutate shared global RunIntroData / GameOutroData / QuestData tables.
function CutscenePlay.resolveInterstitial(g, cue, st)
  if type(g) ~= "table" or type(cue) ~= "table" then return nil end
  local bucket = type(st) == "table" and (st.fallbacks or Fallback.newBucket()) or nil
  if type(st) == "table" then st.fallbacks = bucket end
  if cue.tbl == "RunIntroData" and type(g.RunIntroData) == "table" then
    if cue.idx and type(g.RunIntroData[cue.idx]) == "table" then
      return UiHelper.readOnlyProxy(g.RunIntroData[cue.idx], {})
    end
    if cue.key then
      for _, entry in ipairs(g.RunIntroData) do
        if type(entry) == "table" and entry.Header == cue.key then
          return UiHelper.readOnlyProxy(entry, {})
        end
      end
    end
    recordFallback(st, "interstitial_entry_missing",
      ("tbl=RunIntroData idx=%s key=%s"):format(tostring(cue.idx), tostring(cue.key)))
    return nil
  elseif cue.tbl == "GameOutroData" and type(g.GameOutroData) == "table" then
    if cue.key and type(g.GameOutroData[cue.key]) == "table" then
      return UiHelper.readOnlyProxy(g.GameOutroData[cue.key], {})
    end
    recordFallback(st, "interstitial_entry_missing", "tbl=GameOutroData key=" .. tostring(cue.key))
    return nil
  elseif cue.tbl == "QuestData" and type(g.QuestData) == "table" then
    local q = cue.key and g.QuestData[cue.key]
    if type(q) == "table" and type(q.InterstitialData) == "table" then
      return UiHelper.readOnlyProxy(q.InterstitialData, {})
    end
    recordFallback(st, "interstitial_entry_missing", "tbl=QuestData key=" .. tostring(cue.key))
    return nil
  end
  recordFallback(st, "interstitial_tbl_missing",
    ("tbl=%s key=%s"):format(tostring(cue.tbl), tostring(cue.key)))
  return nil
end

-- Resolves stock BiomeMapPresentation args for a "biome_map" cue (deep-copied, R13-3).
function CutscenePlay.resolveBiomeMap(g, cue)
  if type(g) ~= "table" or type(cue) ~= "table" then return nil end
  local rooms = type(g.RoomData) == "table" and g.RoomData or nil
  if not rooms then return nil end
  local function fromRoom(roomData)
    local events = type(roomData) == "table" and roomData.LeavePostPresentationEvents or nil
    if type(events) ~= "table" then return nil end
    if cue.idx and type(events[cue.idx]) == "table" and events[cue.idx].FunctionName == "BiomeMapPresentation" then
      return events[cue.idx].Args
    end
    for _, ev in ipairs(events) do
      if type(ev) == "table" and ev.FunctionName == "BiomeMapPresentation" and type(ev.Args) == "table" then
        if (not cue.biomeStart or ev.Args.BiomeStart == cue.biomeStart)
          and (not cue.biomeEnd or ev.Args.BiomeEnd == cue.biomeEnd) then
          return ev.Args
        end
      end
    end
  end
  if cue.key and rooms[cue.key] then
    local found = fromRoom(rooms[cue.key])
    if type(found) == "table" then return UiHelper.readOnlyProxy(found, {}) end
  end
  for _, roomData in pairs(rooms) do
    local found = fromRoom(roomData)
    if type(found) == "table" then return UiHelper.readOnlyProxy(found, {}) end
  end
  return nil
end

-- Resolves PresentationFunctionArgs for HubPostCreditsStartPresentation from HubRoomData.Hub_Main (deep-copied, R13-3).
local function resolveHubPostCreditsArgs(g)
  local hub = type(g) == "table" and type(g.HubRoomData) == "table" and g.HubRoomData.Hub_Main or nil
  local events = type(hub) == "table" and hub.OnLoadEvents or nil
  for _, ev in ipairs(type(events) == "table" and events or {}) do
    if type(ev) == "table" and type(ev.Args) == "table"
      and ev.Args.PresentationFunctionName == "HubPostCreditsStartPresentation" then
      return UiHelper.readOnlyProxy(ev.Args.PresentationFunctionArgs, {})
    end
  end
  return {}
end

local function privateTagOf(task, tag)
  local base = (type(task) == "table" and type(task.tag) == "string" and task.tag ~= "") and task.tag or "H2TCutscenePlay"
  local raw = (type(tag) == "string" and tag ~= "") and tag or "Untagged"
  return base .. "::" .. raw
end

-- D136 S1 / R8-2: surgically remove ONLY this presentation task's owned coroutines
-- from retail `_eventListeners[ev]` and UiHelper's wait tracking, NEVER calling
-- raw `killWaitUntilThreads(ev)` which would wipe unrelated external listeners
-- sharing the same event name!
local function killOwnedEventWaiters(g, task, ev)
  if type(ev) ~= "string" or ev == "" or type(task) ~= "table" or type(task.ownedCos) ~= "table" then
    return
  end
  if type(g) == "table" and type(g._eventListeners) == "table" then
    local bucket = g._eventListeners[ev]
    if type(bucket) == "table" then
      local kept = {}
      local iter = (#bucket > 0) and ipairs or pairs
      for _, entry in iter(bucket) do
        local entryCo = type(entry) == "table" and (entry.Thread or entry.thread or entry.co) or entry
        if not (type(entryCo) == "thread" and task.ownedCos[entryCo]) then
          kept[#kept + 1] = entry
        end
      end
      g._eventListeners[ev] = (#kept > 0) and kept or nil
    end
  end
  UiHelper.retireEventWaitersForCos(g, ev, task.ownedCos)
end

local function destroyTaskResources(g, task)
  if not task then return end
  -- D136 S1 / R7-2 + R8-2: once a presentation task has finished and returned its
  -- coroutine to Main.lua's _coroutinePool (with zero live child threads),
  -- never broadcast killTaggedThreads(oldTag) during delayed pendingCleanup.
  -- While active (or with live child threads), kill ONLY its own tag/childTag,
  -- its private-namespaced timed tags, and its own coroutines' event listeners.
  if not task.finished or (task.liveChildren or 0) > 0 then
    if type(g.killTaggedThreads) == "function" then
      if task.tag then pcall(g.killTaggedThreads, task.tag) end
      if task.childTag then pcall(g.killTaggedThreads, task.childTag) end
      for ptag in pairs(task.privateTags or {}) do
        pcall(g.killTaggedThreads, ptag)
      end
    end
    for ev in pairs(task.ownedEvents or {}) do
      killOwnedEventWaiters(g, task, ev)
    end
  end
  task.privateTags = {}
  task.ownedEvents = {}
  task.ownedCos = setmetatable({}, { __mode = "k" })
  UiHelper.reapDeadScopes(g)
  local stopped = task.stoppedSoundIds or {}
  if type(g.StopSound) == "function" then
    for _, sid in ipairs(task.soundIds or {}) do
      if not stopped[sid] then
        pcall(g.StopSound, { Id = sid, Duration = 0 })
        stopped[sid] = true
      end
    end
  end
  for _, sid in ipairs(task.speechIds or {}) do
    if not stopped[sid] then
      if type(g.StopSpeech) == "function" then
        pcall(g.StopSpeech, { Id = sid, Duration = 0 })
      elseif type(g.StopSound) == "function" then
        pcall(g.StopSound, { Id = sid, Duration = 0 })
      end
      stopped[sid] = true
    end
  end
  task.soundIds = {}
  task.speechIds = {}
  task.ownedSoundIds = {}
  task.stoppedSoundIds = {}
  local destroyedIds = {}
  for _, id in ipairs(task.ownedIds or {}) do
    if not destroyedIds[id] then
      destroyId(g, id)
      destroyedIds[id] = true
    end
  end
  task.ownedIds = {}
  task.ownedSet = {}
  return destroyedIds, stopped
end

local function runCleanupOnce(g, task)
  if not task or task.cleaned then return end
  task.cleaned = true
  local ownedSnapshot = task.ownedSet
  local ownedSoundSnapshot = task.ownedSoundIds
  local speechSnapshot = task.speechIds
  local destroyedIds, stoppedSounds = destroyTaskResources(g, task)
  task.cleanupOwnedSet = ownedSnapshot
  task.cleanupDestroyedIds = destroyedIds
  task.cleanupOwnedSoundIds = ownedSoundSnapshot
  task.cleanupStoppedSoundIds = stoppedSounds
  task.cleanupOwnedSpeechIds = speechSnapshot
  if type(task.cleanup) == "function" then
    pcall(task.cleanup, g, task)
  end
  task.cleanupOwnedSet = nil
  task.cleanupDestroyedIds = nil
  task.cleanupOwnedSoundIds = nil
  task.cleanupStoppedSoundIds = nil
  task.cleanupOwnedSpeechIds = nil
end

-- D136 S1 / R10-1 + R11-2: Single atomic visual-reset primitive shared across all 7 cutscene ops.
-- Every visual restoration executes with Duration = 0 / LerpTime = 0 (never
-- masking state transitions with 0.25/0.3/0.35s fade-ins or color-grade lerps).
-- Strictly fail-closed: NEVER destroys or clears any `ScreenAnchors[key]` unless
-- an explicit `opts.ownedSet` table is provided AND the target ID hits `ownedSet`.
-- Preserves all non-owned scalars, CreateScreenComponent tables `{ Id = ... }`,
-- mixed arrays, and empty/non-array dicts untouched while destroying owned entries once.
local function resetCutsceneVisuals(game, heroId, opts)
  opts = opts or {}
  local alreadyDestroyed = opts.alreadyDestroyed or {}
  local function destroyOnce(id)
    if type(id) ~= "number" or id <= 0 or alreadyDestroyed[id] then return end
    destroyId(game, id)
    alreadyDestroyed[id] = true
  end
  if type(game.ScreenAnchors) == "table" and type(opts.ownedSet) == "table" then
    local owned = opts.ownedSet
    for _, key in ipairs(opts.anchors or {}) do
      local anchor = game.ScreenAnchors[key]
      if anchor ~= nil then
        if type(anchor) == "number" then
          if owned[anchor] then
            destroyOnce(anchor)
            game.ScreenAnchors[key] = nil
          end
        elseif type(anchor) == "table" and type(anchor.Id) == "number" then
          -- Retail CreateScreenComponent returns a component table `{ Id = id, ... }`.
          if owned[anchor.Id] then
            destroyOnce(anchor.Id)
            game.ScreenAnchors[key] = nil
          end
        elseif type(anchor) == "table" then
          local n = #anchor
          if n > 0 then
            local removed = 0
            for i = n, 1, -1 do
              local el = anchor[i]
              local eid = (type(el) == "table" and type(el.Id) == "number") and el.Id or el
              if type(eid) == "number" and owned[eid] then
                destroyOnce(eid)
                table.remove(anchor, i)
                removed = removed + 1
              end
            end
            if removed > 0 and #anchor == 0 then
              game.ScreenAnchors[key] = nil
            end
          end
        end
      end
    end
  end
  -- D136 S1 / R11-1 + R12-2: strictly fail-closed for speech cleanup.
  -- NEVER emit an unscoped global StopSpeech({ Duration = 0 }); when an explicit
  -- owned speech list is provided, stop ONLY not-yet-stopped owned speech handles.
  if opts.stopSpeech and type(opts.ownedSpeechIds) == "table" and type(game.StopSpeech) == "function" then
    local stoppedSounds = opts.stoppedSoundIds or {}
    local ownedSounds = opts.ownedSoundIds
    for _, sid in ipairs(opts.ownedSpeechIds) do
      if type(sid) == "number" and sid > 0 and not stoppedSounds[sid]
        and (type(ownedSounds) ~= "table" or ownedSounds[sid] == true) then
        pcall(game.StopSpeech, { Id = sid, Duration = 0 })
        stoppedSounds[sid] = true
      end
    end
  end
  if opts.altHide then
    call(game, "AltAspectRatioFramesHide")
  end
  if opts.colorGradeOff then
    call(game, "AdjustColorGrading", { Name = "Off", Duration = 0 })
  end
  if opts.bloomOff then
    call(game, "AdjustFullscreenBloom", { Name = "Off", Duration = 0 })
  end
  if heroId and opts.resetHeroVisual then
    local white = type(game.Color) == "table" and game.Color.White or { 1, 1, 1, 1 }
    call(game, "SetColor", { Id = heroId, Color = white, Duration = 0 })
    call(game, "SetAlpha", { Id = heroId, Fraction = 1.0, Duration = 0 })
    call(game, "SetAnimation", { DestinationId = heroId, Name = "MelinoeIdle" })
  end
  if heroId and opts.reattachCamera then
    call(game, "PanCamera", { Id = heroId, Duration = 0, FromCurrentLocation = true })
    call(game, "LockCamera", { Id = heroId, Duration = 0 })
  elseif heroId and opts.lockCamera then
    call(game, "LockCamera", { Id = heroId, Duration = 0 })
  end
  if heroId and opts.resetZoom then
    call(game, "AdjustZoom", { Fraction = 1.0, LerpTime = 0 })
  end
  call(game, "FadeIn", { Duration = 0 })
end

-- Exposed for direct fail-closed contract testing (R12-2).
CutscenePlay._resetCutsceneVisuals = resetCutsceneVisuals

-- D136 S1 / R9-1 + R11-1 + R12-1: unified isolated global view builder reused
-- across all 7 cutscene ops. Concrete deep copies protect CurrentRun, GameState,
-- SessionMapState, MapState, and SessionState (incl. GlobalCooldowns); scalar
-- LastLinePlayed uses UiHelper.NIL_VIEW when nil; AudioState initializes
-- ActiveSpeechIds = {} (AudioLogic.lua:6); ScreenAnchors, ActiveEnemies,
-- RequiredKillEnemies, and DeferredPlayVoiceLines start cleanly isolated.
local function buildCutsceneGlobalViews(g, overrides)
  local views = {
    CurrentRun = UiHelper.readOnlyProxy(type(g.CurrentRun) == "table" and g.CurrentRun or {}, {}),
    GameState = UiHelper.readOnlyProxy(type(g.GameState) == "table" and g.GameState or {}, {}),
    SessionMapState = UiHelper.readOnlyProxy(type(g.SessionMapState) == "table" and g.SessionMapState or {}, {}),
    MapState = UiHelper.readOnlyProxy(type(g.MapState) == "table" and g.MapState or {}, {}),
    SessionState = UiHelper.readOnlyProxy(type(g.SessionState) == "table" and g.SessionState or {}, {}),
    LastLinePlayed = (g.LastLinePlayed ~= nil) and g.LastLinePlayed or UiHelper.NIL_VIEW,
    DeferredPlayVoiceLines = {},
    AudioState = { ActiveSpeechIds = {} },
    ScreenAnchors = {},
    ActiveEnemies = {},
    RequiredKillEnemies = {},
  }
  for k, v in pairs(overrides or {}) do
    views[k] = v
  end
  return views
end

-- ---------------------------------------------------------------- op players

local makePresentationGuards

local function playInterstitial(g, cue, task, st)
  local data = CutscenePlay.resolveInterstitial(g, cue, st)
  if not data then error("interstitial data not found for " .. tostring(cue.tbl) .. ":" .. tostring(cue.key), 0) end
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.GameState.TextLinesRecord = type(g.GameState.TextLinesRecord) == "table" and g.GameState.TextLinesRecord or {}
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}

  task.cleanup = function(game, t)
    -- D136 S1 / R13-2 + R14-3: RunInterstitialPresentation runs inside isolated
    -- SessionMapState / MapState / AudioState with PauseMusic/ResumeMusic/HUD/
    -- input locks blocked; cleanup performs ONLY owned resource teardown and
    -- pure visual reset (zero UnblockCombatUI/ShowCombatUI/ResumeMusic writes!).
    resetCutsceneVisuals(game, nil, {
      anchors = { "Interstitial" },
      ownedSet = t and (t.cleanupOwnedSet or t.ownedSet) or {},
      alreadyDestroyed = t and t.cleanupDestroyedIds or {},
      stopSpeech = true,
      ownedSpeechIds = t and t.cleanupOwnedSpeechIds or {},
      ownedSoundIds = t and t.cleanupOwnedSoundIds or {},
      stoppedSoundIds = t and t.cleanupStoppedSoundIds or {},
      altHide = true,
    })
  end

  if type(g.RunInterstitialPresentation) == "function" then
    -- AllowSkip is driven by D093 CutsceneView (not retail InterstitialWaitForInput)
    -- so skip immediately aborts local playback and shows teammate waiting prompt.
    local ok, err = UiHelper.runWithScopedGlobals(g, buildCutsceneGlobalViews(g), makePresentationGuards(g, task), function()
      g.RunInterstitialPresentation(data, {
        AllowSkip = false,
        IgnoreAltAspectRatioFrames = cue.ignoreFrames == true,
      })
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    task.missingRetailFn = true
    recordFallback(st, "cutscene_retail_fn_missing", "fn=RunInterstitialPresentation")
    error("cutscene_retail_fn_missing: RunInterstitialPresentation", 0)
  end
  abortIfCancelled(task)
  -- Stock RunInterstitialPresentation ends with FadeOut(Black) because StartRoom
  -- calls FadeIn later; atomically clear fade (Duration = 0) on completion.
  call(g, "FadeIn", { Duration = 0 })
end

local function hasTarget(args)
  return type(args) == "table" and (args.Id ~= nil or args.DestinationId ~= nil
    or args.Ids ~= nil or args.DestinationNames ~= nil)
end

local function guardNilTarget(nextFn, args, ...)
  if not hasTarget(args) then return nil end
  return nextFn(args, ...)
end

local function isOwnedInSet(set, id)
  return type(set) == "table" and type(id) == "number" and id > 0 and set[id] == true
end

-- D136 S1 / R10-2: filters a scalar ID, component table `{ Id = id }`, or retail
-- ID array (e.g. BiomeMapPresentation `Move({ Id = extraObjectIds })`) against `set`.
-- Returns status ("all" | "filtered" | "none") and filtered value.
local function filterOwnedValue(val, set)
  if type(val) == "number" then
    if isOwnedInSet(set, val) then return "all", val end
    return "none", nil
  end
  if type(val) == "table" then
    if type(val.Id) == "number" then
      if isOwnedInSet(set, val.Id) then return "all", val end
      return "none", nil
    end
    local n = #val
    if n == 0 then return "none", nil end
    local kept = {}
    local allOwned = true
    for i = 1, n do
      local el = val[i]
      local eid = (type(el) == "table" and type(el.Id) == "number") and el.Id or el
      if isOwnedInSet(set, eid) then
        kept[#kept + 1] = el
      else
        allOwned = false
      end
    end
    if #kept == 0 then return "none", nil end
    if allOwned then return "all", val end
    return "filtered", kept
  end
  return "none", nil
end

-- Filters `args` across the specified subject fields (`fields`), preserving only
-- IDs present in `set`. Returns (allowedBool, effectiveArgs, allSubjectsOwned).
local function filterArgsBySubjectFields(args, fields, set)
  if type(args) ~= "table" or type(set) ~= "table" then return false, nil, false end
  local anyFieldPresent = false
  local anyOwned = false
  local allOwned = true
  local needsCopy = false
  local overrides = {}
  for _, field in ipairs(fields) do
    local val = args[field]
    if val ~= nil then
      anyFieldPresent = true
      local status, kept = filterOwnedValue(val, set)
      if status == "all" then
        anyOwned = true
      elseif status == "filtered" then
        anyOwned = true
        allOwned = false
        needsCopy = true
        overrides[field] = kept
      else
        allOwned = false
        needsCopy = true
        overrides[field] = false -- sentinel: strip unowned field from copy
      end
    end
  end
  if not anyFieldPresent or not anyOwned then
    return false, nil, false
  end
  if not needsCopy then
    return true, args, allOwned
  end
  local copy = {}
  for k, v in pairs(args) do copy[k] = v end
  for field, repl in pairs(overrides) do
    copy[field] = (repl == false) and nil or repl
  end
  return true, copy, false
end

local ENTITY_ACTION_SUBJECT_FIELDS = { "Id", "Ids" }
local PROPERTY_SUBJECT_FIELDS = { "DestinationId", "DestinationIds", "Id", "Ids" }

-- D136 S1 / R9-2 + R10-2: strict narrow pure-visual whitelist for non-owned objects
-- (such as real hero 40000 or map/combat entities). Every physics, movement,
-- orientation, timing, or firing property (Grip, Speed, AllowAnyFire,
-- ElapsedTimeMultiplier, ...) and every DestinationNames write on non-owned
-- targets is blocked by default as a no-op.
local ALLOWED_NON_OWNED_VISUAL_THING_PROPS = {
  Graphic = true,
  AddColor = true,
  SortMode = true,
  Ambient = true,
  DrawVfxOnTop = true,
}

local function guardOwnedProperty(task, allowNonOwnedWhitelist)
  return function(nextFn, args, ...)
    if type(args) ~= "table" then return nil end
    if args.DestinationNames ~= nil then return nil end
    local okOwned, effArgs, allOwned = filterArgsBySubjectFields(args, PROPERTY_SUBJECT_FIELDS, task.ownedSet)
    if okOwned and allOwned then
      return nextFn(effArgs, ...)
    end
    if allowNonOwnedWhitelist and hasTarget(args) and ALLOWED_NON_OWNED_VISUAL_THING_PROPS[args.Property] == true then
      return nextFn(args, ...)
    end
    if okOwned then
      -- Mixed owned + non-owned subject list for non-whitelisted property: apply ONLY to owned subset!
      return nextFn(effArgs, ...)
    end
    return nil
  end
end

-- D136 S1 / R10-2: entity-action guard for Move, Teleport, Stop, Halt, ApplyForce,
-- SetAngle, SetGoalAngle, AngleTowardTarget, and Destroy.
-- Subject is STRICTLY `args.Id` (scalar OR retail ID array) / `args.Ids` — NEVER
-- `args.DestinationId` (which is only a reference destination!).
local function guardOwnedEntityAction(task)
  return function(nextFn, args, ...)
    local okOwned, effArgs = filterArgsBySubjectFields(args, ENTITY_ACTION_SUBJECT_FIELDS, task.ownedSet)
    if not okOwned then return nil end
    return nextFn(effArgs, ...)
  end
end

-- D136 S1 / R10-3: audio control guard for StopSound, StopAmbientSound, PauseSound,
-- ResumeSound, SetSoundCueValue, SetVolume. Blocks `All = true` and any external
-- audio handle (e.g. SecretMusicId / AmbientMusicId); permits ONLY sound handles
-- created by this presentation task (`task.ownedSoundIds`).
local function guardOwnedSound(task, marksStopped)
  return function(nextFn, args, ...)
    if type(args) ~= "table" or args.All == true then return nil end
    local okOwned, effArgs = filterArgsBySubjectFields(args, ENTITY_ACTION_SUBJECT_FIELDS, task.ownedSoundIds)
    if not okOwned then return nil end
    if marksStopped then
      task.stoppedSoundIds = task.stoppedSoundIds or {}
      local function mark(v)
        if type(v) == "number" then task.stoppedSoundIds[v] = true
        elseif type(v) == "table" then
          for i = 1, #v do if type(v[i]) == "number" then task.stoppedSoundIds[v[i]] = true end end
        end
      end
      mark(effArgs.Id)
      mark(effArgs.Ids)
    end
    return nextFn(effArgs, ...)
  end
end

-- D136 S1 / R7-3 + R7-4 + R8-1 + R8-2 + R9-1 + R9-2 + R10-2 + R10-3:
-- shared coroutine-scoped override table for pure visual presentations
-- (DeathPresentation, BiomeMapPresentation).
makePresentationGuards = function(g, task, extraOverrides)
  task.ownedSet = task.ownedSet or {}
  task.ownedSoundIds = task.ownedSoundIds or {}
  task.stoppedSoundIds = task.stoppedSoundIds or {}
  task.privateTags = task.privateTags or {}
  task.ownedEvents = task.ownedEvents or {}
  task.ownedCos = task.ownedCos or setmetatable({}, { __mode = "k" })
  local curCo = coroutine.running()
  if curCo then task.ownedCos[curCo] = true end

  -- D136 S1 / R8-2: rewrite all timed wait tags inside the presentation into
  -- this task's private namespace (`task.tag .. "::" .. tag`) so presentation
  -- killTaggedThreads can NEVER collide with or cancel an external task sharing
  -- the same raw tag name.
  local function scopedTimedWait(nextFn, dur, tag, ...)
    local ptag = privateTagOf(task, tag)
    task.privateTags[ptag] = true
    return nextFn(dur, ptag, ...)
  end

  local function scopedWaitUntil(nextFn, ev, tag, ...)
    if type(ev) == "string" and ev ~= "" then
      task.ownedEvents[ev] = true
    end
    local ptag = privateTagOf(task, tag)
    return nextFn(ev, ptag, ...)
  end

  local ownedEntityAction = guardOwnedEntityAction(task)
  local ownedSoundStop = guardOwnedSound(task, true)
  local ownedSoundCtrl = guardOwnedSound(task, false)

  local ov = {
    -- D136 S1 / R9-2 + R10-2: Strict visual whitelist on non-owned property targets;
    -- entity actions check ONLY Id/Ids (scalar or retail array), never DestinationId.
    SetThingProperty = guardOwnedProperty(task, true),
    SetUnitProperty = guardOwnedProperty(task, false),
    SetGoalAngle = ownedEntityAction,
    SetAngle = ownedEntityAction,
    AngleTowardTarget = ownedEntityAction,
    Move = ownedEntityAction,
    Stop = ownedEntityAction,
    Halt = ownedEntityAction,
    ApplyForce = ownedEntityAction,
    Teleport = ownedEntityAction,
    -- D136 S1 / R10-3 + R11-1: Audio & speech ownership isolation (track own handles,
    -- block All=true & external sound/speech handles).
    PlaySound = function(nextFn, args, ...)
      local id = nextFn(args, ...)
      trackSound(task, id)
      return id
    end,
    PlayAmbientSound = function(nextFn, args, ...)
      local id = nextFn(args, ...)
      trackSound(task, id)
      return id
    end,
    PlaySpeech = function(nextFn, args, ...)
      local id = nextFn(args, ...)
      trackSpeech(task, id)
      return id
    end,
    StopSound = ownedSoundStop,
    StopAmbientSound = ownedSoundStop,
    StopSpeech = ownedSoundStop,
    PauseSound = ownedSoundCtrl,
    ResumeSound = ownedSoundCtrl,
    PauseMusic = false,
    ResumeMusic = false,
    SetSoundCueValue = ownedSoundCtrl,
    SetVolume = ownedSoundCtrl,
    -- D136 S1 / R7-4 + R8-1 + R9-1 + R9-2 + R14-3: Block all input, HUD visibility,
    -- combat, invulnerability, freeze, weapon, scheduler retiming, simulation speed,
    -- ammo, camera-motion lock, and damage primitives.
    ToggleCombatControl = false,
    TogglePlayerMove = false,
    AddInputBlock = false,
    RemoveInputBlock = false,
    BlockCombatUI = false,
    UnblockCombatUI = false,
    HideCombatUI = false,
    ShowCombatUI = false,
    ZeroMouseTether = false,
    UnzeroMouseTether = false,
    LockCameraMotion = false,
    UnlockCameraMotion = false,
    SetInvulnerable = false,
    SetVulnerable = false,
    SetPlayerInvulnerable = false,
    SetPlayerVulnerable = false,
    FreezePlayerUnit = false,
    UnfreezePlayerUnit = false,
    FireWeaponFromUnit = false,
    RunWeaponMethod = false,
    SetWeaponProperty = false,
    EndAutoSprint = false,
    EndRamWeapons = false,
    CancelWeaponFireRequests = false,
    SetThreadWait = false,
    hurryUpWaitingThreads = false,
    KillNonPersistentThreads = false,
    SetElapsedTimeMultiplier = false,
    RemoveSimSpeedChange = false,
    AddSimSpeedChange = false,
    AdjustSimulationSpeed = false,
    RemoveIncomingDamageModifier = false,
    AddIncomingDamageModifier = false,
    ClearEffect = false,
    AddEffect = false,
    DropStoredAmmoHero = false,
    ClearCastEmbededAnchors = false,
    CastEmbeddedPresentationEnd = false,
    Kill = false,
    Damage = false,
    Heal = false,
    ChronosEndTimeSlowPresentation = false,
    -- D136 S1 / R7-3 + R8-2: Strict presentation ownership boundaries.
    thread = function(nextFn, fn, ...)
      if type(fn) ~= "function" then return nextFn(fn, ...) end
      local wrapped = function(...)
        local co = coroutine.running()
        if co then task.ownedCos[co] = true end
        local okC, errC = pcall(fn, ...)
        if co then task.ownedCos[co] = nil end
        if not okC then error(errC, 0) end
      end
      return nextFn(wrapped, ...)
    end,
    CreateScreenObstacle = function(nextFn, args, ...)
      local id = nextFn(args, ...)
      trackId(task, id)
      return id
    end,
    CreateScreenComponent = function(nextFn, args, ...)
      local res = nextFn(args, ...)
      trackId(task, res)
      return res
    end,
    SpawnObstacle = function(nextFn, args, ...)
      if type(args) == "table" and args.H2TView == nil then args.H2TView = true end
      local id = nextFn(args, ...)
      trackId(task, id)
      return id
    end,
    Destroy = ownedEntityAction,
    wait = scopedTimedWait,
    waitUnmodified = scopedTimedWait,
    waitScreenTime = scopedTimedWait,
    waitUntil = scopedWaitUntil,
    killTaggedThreads = function(nextFn, tag, ...)
      if type(tag) ~= "string" or tag == "" then return nil end
      local ptag = privateTagOf(task, tag)
      if task.privateTags[ptag] then
        return nextFn(ptag, ...)
      end
      return nil
    end,
    killWaitUntilThreads = function(_nextFn, ev, ...)
      -- D136 S1 / R8-2: NEVER invoke retail killWaitUntilThreads(ev) (which wipes
      -- the entire `_eventListeners[ev]` bucket including external listeners).
      -- Surgically remove ONLY coroutines owned by this presentation task.
      if type(ev) == "string" and ev ~= "" then
        killOwnedEventWaiters(g, task, ev)
      end
      return nil
    end,
    -- Zero D040 gameplay/persistence/platform side effects.
    CleanupEnemies = false,
    ExpireProjectiles = false,
    RequestSave = false,
    SaveCheckpoint = false,
    InvalidateCheckpoint = false,
    UnlockAchievement = false,
    SetRichPresence = false,
    SetConfigOption = UiHelper.safeSetConfigOption(g),
  }
  for k, v in pairs(extraOverrides or {}) do
    ov[k] = v
  end
  return ov
end

-- Runs retail DeathPresentation(runProxy, {}, {}) under coroutine-scoped hooks
-- (D040 + D102 + D136 S1/X-2): uses strictly read-only proxies for run/room/hero
-- (zero mutation of global CurrentRun / GameState / MapState / RequiredKillEnemies).
local function playDeath(g, cue, task, st)
  local hero, heroId = currentHero(g)
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.AudioState = type(g.AudioState) == "table" and g.AudioState or {}

  local baseRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  local baseRoom = type(baseRun.CurrentRoom) == "table" and baseRun.CurrentRoom or {}
  local heroProxy = UiHelper.readOnlyProxy(hero, {
    ObjectId = heroId,
    SpeechParams = (type(hero) == "table" and type(hero.SpeechParams) == "table") and hero.SpeechParams or {},
  })
  local roomProxy = UiHelper.readOnlyProxy(baseRoom, {
    RoomSetName = cue.roomSet or baseRoom.RoomSetName,
    Encounter = { Name = cue.encounter or "", Completed = cue.cleared == true },
    ActiveEncounters = {},
  })
  local runProxy = UiHelper.readOnlyProxy(baseRun, {
    Hero = heroProxy,
    CurrentRoom = roomProxy,
    Cleared = cue.cleared == true,
    BountyCleared = cue.bountyCleared == true,
    IsDreamRun = cue.dreamRun == true,
    ActiveBounty = cue.activeBounty,
    TextLinesRecord = type(baseRun.TextLinesRecord) == "table" and baseRun.TextLinesRecord or {},
  })

  local baseGs = type(g.GameState) == "table" and g.GameState or {}
  local gsProxy = UiHelper.readOnlyProxy(baseGs, {
    ReachedTrueEnding = cue.trueEnding == true,
  })
  local baseSms = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  local smsProxy = UiHelper.readOnlyProxy(baseSms, {
    ChronosTimeSlowActive = false,
  })

  task.keepAfterDone = true -- keep DeathBacking cleanly until room transitions or barrier clears
  task.cleanup = function(game, t)
    if heroId then
      call(game, "RemoveFromGroup", { Id = heroId, Name = "Combat_Menu" })
      call(game, "AddToGroup", { Id = heroId, Name = "Standing", DrawGroup = true })
      -- D136 S1 / R9-2: restore ONLY pure visual properties (never overwrite hero physics
      -- such as Grip, Speed, AllowAnyFire, or SetGoalAngle!).
      call(game, "SetThingProperty", { Property = "Graphic", Value = "Default", DestinationId = heroId })
      call(game, "SetThingProperty", { Property = "AddColor", Value = "false", DestinationId = heroId })
    end
    call(game, "SetConfigOption", { Name = "UseOcclusion", Value = true })
    resetCutsceneVisuals(game, heroId, {
      anchors = { "DeathBacking", "DeathBackground", "DeathFxBack", "DeathFxFront", "Transition" },
      ownedSet = t and t.cleanupOwnedSet or {},
      alreadyDestroyed = t and t.cleanupDestroyedIds or {},
      stopSpeech = true,
      ownedSpeechIds = t and t.cleanupOwnedSpeechIds or {},
      ownedSoundIds = t and t.cleanupOwnedSoundIds or {},
      stoppedSoundIds = t and t.cleanupStoppedSoundIds or {},
      resetHeroVisual = true,
    })
  end

  if type(g.DeathPresentation) == "function" then
    -- D136 S1 / F-3 / R9-1 / R10-3: Overlay isolated concrete copies of mutable game
    -- state tables (CurrentRun, GameState, SessionMapState, MapState) and empty
    -- isolated tables (AudioState, ScreenAnchors, ActiveEnemies, RequiredKillEnemies)
    -- ONLY while this coroutine executes, enforcing strict visual/audio ownership.
    local ok, err = UiHelper.runWithScopedGlobals(g, buildCutsceneGlobalViews(g, {
      CurrentRun = runProxy,
      GameState = gsProxy,
      SessionMapState = smsProxy,
    }), makePresentationGuards(g, task, {
      -- Zero D040 gameplay/spawn/dialogue side effects specific to DeathPresentation.
      DoomAppearancePresentation = false,
      EasyModeLevelUpPresentation = false,
      ShouldIncrementEasyMode = function() return false end,
      EffectPostClearAll = false,
      ClearLootDrops = false,
      RemoveRoomRewardPreviews = false,
      RemoveScreenEdgeIndicators = false,
      RemoveInspectPoints = false,
      PartnersChattingStop = false,
      RunEventsGeneric = false,
      HadesSpeakingPresentation = false,
      PlayVoiceLines = false,
      WaitForSpeechFinished = false,
      UnmuteSpeakerPermanent = false,
      -- Nil-killer target guards (killer = {} has killer.ObjectId == nil).
      SetAlpha = guardNilTarget,
      StopAnimation = guardNilTarget,
      RemoveFromGroup = guardNilTarget,
      AddToGroup = guardNilTarget,
    }), function()
      g.DeathPresentation(runProxy, {}, {})
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    task.missingRetailFn = true
    recordFallback(st, "cutscene_retail_fn_missing", "fn=DeathPresentation")
    error("cutscene_retail_fn_missing: DeathPresentation", 0)
  end
  abortIfCancelled(task)
end

-- D136 S1 + X-2 + R14-2 + R14-3 + R14-4: single unified atomic visual cleanup
-- shared by both normal completion and mid-playback cancel. Strictly limited to:
-- owned visual/audio teardown + pure visual resets (ZERO global MelAwake /
-- ReattachCameraOnInput event mutations, ZERO hero Speed / CollideWithObstacles
-- physics writes, ZERO HUD/mouse-tether/input-lock mutations!).
local function makeHubCleanup(g, heroId)
  return function(game, task)
    if type(game.AudioState) == "table" and type(game.AudioState.RespawnSoundId) == "number" then
      local respawnId = game.AudioState.RespawnSoundId
      local ownedSounds = task and (task.cleanupOwnedSoundIds or task.ownedSoundIds) or nil
      local stoppedSounds = task and (task.cleanupStoppedSoundIds or task.stoppedSoundIds) or nil
      if type(ownedSounds) == "table" and ownedSounds[respawnId] == true then
        if not (type(stoppedSounds) == "table" and stoppedSounds[respawnId]) then
          call(game, "StopSound", { Id = respawnId, Duration = 0 })
          if type(stoppedSounds) == "table" then stoppedSounds[respawnId] = true end
        end
        if game.AudioState.RespawnSoundId == respawnId then
          game.AudioState.RespawnSoundId = nil
        end
      end
    end
    local _, curHeroId = currentHero(game)
    local hid = curHeroId or heroId
    if type(game.GetIds) == "function" then
      local okD, dimmerIds = pcall(game.GetIds, { Name = "TentIntroDimmer_01" })
      if okD and type(dimmerIds) == "table" then
        call(game, "SetAlpha", { Ids = dimmerIds, Fraction = 0, Duration = 0 })
      end
    end
    if task and type(task.fadedIds) == "table" and #task.fadedIds > 0 then
      call(game, "SetAlpha", { Ids = task.fadedIds, Fraction = 1, Duration = 0 })
      task.fadedIds = {}
    end
    local hub = type(game.CurrentHubRoom) == "table" and game.CurrentHubRoom or nil
    if hub then
      local clamps = hub.CameraClamps
      if not clamps and type(game.GetDefaultClampIds) == "function" then
        local okC, c = pcall(game.GetDefaultClampIds)
        if okC then clamps = c end
      end
      if clamps then call(game, "SetCameraClamp", { Ids = clamps, SoftClamp = hub.SoftClamp }) end
    end
    resetCutsceneVisuals(game, hid, {
      anchors = { "DeathBacking", "DeathBackground", "DeathFxBack", "DeathFxFront", "Transition" },
      ownedSet = task and (task.cleanupOwnedSet or task.ownedSet) or {},
      alreadyDestroyed = task and task.cleanupDestroyedIds or {},
      resetHeroVisual = true,
      reattachCamera = true,
      colorGradeOff = true,
      bloomOff = true,
    })
  end
end

local function playHubRespawn(g, cue, task, st)
  local _, heroId = currentHero(g)
  task.cleanup = makeHubCleanup(g, heroId)
  local fnName = cue.op == "hub_post_credits" and "HubPostCreditsStartPresentation" or "StartDeathLoopPresentation"
  local retail = task.retailFn or g[fnName]
  if type(retail) == "function" then
    local runProxy = UiHelper.readOnlyProxy(g.CurrentRun, {})
    local ok, err = UiHelper.runWithScopedGlobals(g, buildCutsceneGlobalViews(g, {
      CurrentRun = runProxy,
    }), makePresentationGuards(g, task), function()
      if cue.op == "hub_post_credits" then
        retail(runProxy, resolveHubPostCreditsArgs(g))
      else
        retail(runProxy)
      end
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    task.missingRetailFn = true
    recordFallback(st, "cutscene_retail_fn_missing", "fn=" .. tostring(fnName))
    error("cutscene_retail_fn_missing: " .. tostring(fnName), 0)
  end
  abortIfCancelled(task)
  runCleanupOnce(g, task)
end

local function playBiomeMap(g, cue, task, st)
  local args = CutscenePlay.resolveBiomeMap(g, cue)
  if not args then error("biome_map args not found for " .. tostring(cue.key or cue.biomeStart), 0) end
  local _, heroId = currentHero(g)
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}

  -- D136 S1 + F-4 + R7-3 + R12-1: Retail BiomeMapPresentation(source, args, contextArgs)
  -- (BiomeMapPresentation.lua:68-103,258-262) expects `source = {}` as its 1st arg,
  -- reads CurrentRun.ShrineBountiesCompleted + GetPreviousRoom(CurrentRun),
  -- increments GameState.BiomeMapRecord[key], plays voice lines writing LastLinePlayed
  -- & SessionState.GlobalCooldowns, and iterates ActiveEnemies. Overlay isolated
  -- concrete copies via buildCutsceneGlobalViews with strict ownership guards.
  local runProxy = UiHelper.readOnlyProxy(g.CurrentRun, { ShrineBountiesCompleted = {} })
  local baseGs = type(g.GameState) == "table" and g.GameState or {}
  local gsProxy = UiHelper.readOnlyProxy(baseGs, {
    BiomeMapRecord = UiHelper.readOnlyProxy(type(baseGs.BiomeMapRecord) == "table" and baseGs.BiomeMapRecord or {}, {}),
  })

  task.cleanup = function(game, t)
    resetCutsceneVisuals(game, heroId, {
      anchors = { "Transition" },
      ownedSet = t and t.cleanupOwnedSet or {},
      alreadyDestroyed = t and t.cleanupDestroyedIds or {},
      stopSpeech = true,
      ownedSpeechIds = t and t.cleanupOwnedSpeechIds or {},
      ownedSoundIds = t and t.cleanupOwnedSoundIds or {},
      stoppedSoundIds = t and t.cleanupStoppedSoundIds or {},
      lockCamera = true,
      resetZoom = true,
    })
  end

  if type(g.BiomeMapPresentation) == "function" then
    local ok, err = UiHelper.runWithScopedGlobals(g, buildCutsceneGlobalViews(g, {
      CurrentRun = runProxy,
      GameState = gsProxy,
    }), makePresentationGuards(g, task), function()
      g.BiomeMapPresentation({}, args, {})
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    task.missingRetailFn = true
    recordFallback(st, "cutscene_retail_fn_missing", "fn=BiomeMapPresentation")
    error("cutscene_retail_fn_missing: BiomeMapPresentation", 0)
  end
  abortIfCancelled(task)
  -- Destroy biome map obstacles cleanly on completion (in case we remain in room).
  runCleanupOnce(g, task)
end

local function playRestoration(g, cue, task, st)
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  task.cleanup = function(game, t)
    resetCutsceneVisuals(game, nil, {
      anchors = { "Transition" },
      ownedSet = t and t.cleanupOwnedSet or {},
      alreadyDestroyed = t and t.cleanupDestroyedIds or {},
      altHide = true,
      colorGradeOff = true,
      bloomOff = true,
    })
  end
  if type(g.DeathAreaRestorationIllustrationPresentation) == "function" then
    local ok, err = UiHelper.runWithScopedGlobals(g, buildCutsceneGlobalViews(g), makePresentationGuards(g, task), function()
      g.DeathAreaRestorationIllustrationPresentation()
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    task.missingRetailFn = true
    recordFallback(st, "cutscene_retail_fn_missing", "fn=DeathAreaRestorationIllustrationPresentation")
    error("cutscene_retail_fn_missing: DeathAreaRestorationIllustrationPresentation", 0)
  end
  abortIfCancelled(task)
  runCleanupOnce(g, task)
end

local function playFlashbackMemory(g, cue, task, st)
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  g.AudioState = type(g.AudioState) == "table" and g.AudioState or {}
  task.cleanup = function(game, t)
    resetCutsceneVisuals(game, nil, {
      anchors = { "Transition" },
      ownedSet = t and t.cleanupOwnedSet or {},
      alreadyDestroyed = t and t.cleanupDestroyedIds or {},
      stopSpeech = true,
      ownedSpeechIds = t and t.cleanupOwnedSpeechIds or {},
      ownedSoundIds = t and t.cleanupOwnedSoundIds or {},
      stoppedSoundIds = t and t.cleanupStoppedSoundIds or {},
      altHide = true,
      colorGradeOff = true,
      bloomOff = true,
    })
  end
  call(g, "AltAspectRatioFramesShow")
  if type(g.ShowMemorySequence) == "function" then
    local ok, err = UiHelper.runWithScopedGlobals(g, buildCutsceneGlobalViews(g), makePresentationGuards(g, task), function()
      g.ShowMemorySequence()
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    task.missingRetailFn = true
    recordFallback(st, "cutscene_retail_fn_missing", "fn=ShowMemorySequence")
    error("cutscene_retail_fn_missing: ShowMemorySequence", 0)
  end
  abortIfCancelled(task)
  runCleanupOnce(g, task)
end

local PLAYERS = {
  interstitial = playInterstitial,
  death = playDeath,
  hub_respawn = playHubRespawn,
  hub_post_credits = playHubRespawn,
  biome_map = playBiomeMap,
  restoration_illustration = playRestoration,
  flashback_memory = playFlashbackMemory,
}

-- ---------------------------------------------------------------- lifecycle

local function unregisterTask(st, task)
  if not task then return end
  if st.tasks then
    for co, t in pairs(st.tasks) do
      if t == task then st.tasks[co] = nil end
    end
  end
  if st.active == task then st.active = nil end
end

local function isStaleTaskLoad(g, task)
  if type(task) ~= "table" or task.localLoad == nil then return false end
  local curLoad = currentMapLoad(g)
  return curLoad ~= nil and curLoad ~= task.localLoad
end

local function retireStaleDoneWaiters(g, ev)
  if type(ev) == "string" and ev ~= "" and type(g) == "table" and type(g.killWaitUntilThreads) == "function" then
    pcall(g.killWaitUntilThreads, ev)
  end
end

local function extractEntryCo(entry)
  if type(entry) == "thread" then return entry end
  if type(entry) == "table" then
    local co = entry.Thread or entry.thread or entry.co
    if type(co) == "thread" then return co end
  end
  return nil
end

local function pruneThreadListForCos(list, staleCos)
  if type(list) ~= "table" or type(staleCos) ~= "table" then return end
  local isArray = (#list > 0)
  if isArray then
    for i = #list, 1, -1 do
      local co = extractEntryCo(list[i])
      if co and staleCos[co] then
        table.remove(list, i)
      end
    end
  end
  for k, entry in pairs(list) do
    if not (isArray and type(k) == "number" and k >= 1 and k <= #list and math.floor(k) == k) then
      local co = (type(k) == "thread" and k) or extractEntryCo(entry)
      if co and staleCos[co] then
        list[k] = nil
      end
    end
  end
end

-- D136 S1 / R18-1 + R19-1: surgically prune ONLY stale earlier-load StartDeathLoop
-- outer coroutines from `_eventListeners` (covering "ReattachCameraOnInput", private
-- "H2TRetailHubDone:*", etc.), `_threads`, `_workingThreads`, and UiHelper's wait
-- tracking, preserving 100% of independent external listeners and current-load waiters.
-- Returns true if any listener was removed from `_eventListeners["ReattachCameraOnInput"]`.
local function pruneEventListenersForCos(g, staleCos)
  local prunedReattach = false
  if type(g) ~= "table" or type(staleCos) ~= "table" or next(staleCos) == nil then return false end
  if type(g._eventListeners) == "table" then
    local evs = {}
    for ev in pairs(g._eventListeners) do evs[#evs + 1] = ev end
    for _, ev in ipairs(evs) do
      local bucket = g._eventListeners[ev]
      if type(bucket) == "table" then
        local removed = false
        local isArray = (#bucket > 0)
        if isArray then
          for i = #bucket, 1, -1 do
            local co = extractEntryCo(bucket[i])
            if co and staleCos[co] then
              table.remove(bucket, i)
              removed = true
            end
          end
        end
        for k, entry in pairs(bucket) do
          if not (isArray and type(k) == "number" and k >= 1 and k <= #bucket and math.floor(k) == k) then
            local co = (type(k) == "thread" and k) or extractEntryCo(entry)
            if co and staleCos[co] then
              bucket[k] = nil
              removed = true
            end
          end
        end
        if removed then
          if ev == "ReattachCameraOnInput" then
            prunedReattach = true
          end
          if next(bucket) == nil then
            g._eventListeners[ev] = nil
          end
          if type(ev) == "string" and ev ~= "" then
            UiHelper.retireEventWaitersForCos(g, ev, staleCos)
          end
        end
      end
    end
  end
  pruneThreadListForCos(g._threads, staleCos)
  pruneThreadListForCos(g._workingThreads, staleCos)
  return prunedReattach
end

-- D136 S1 / R19-1: when pruning the last stale earlier-load ReattachCameraOnInput
-- waiter emptied `_eventListeners["ReattachCameraOnInput"]`, an early retail
-- Main.notify("ReattachCameraOnInput") caches `_events["ReattachCameraOnInput"] = true`.
-- Clear that stale cache right as the new load's StartDeathLoop finishes its Hub
-- presentation / registers its own NotifyOnPlayerInput so waitUntil blocks for the
-- new load's real player input instead of consuming the stale cached flag!
local function clearStaleReattachEventCache(st, g, outerCo, consumeFlag)
  if type(st) ~= "table" or st.prunedReattach ~= true then return end
  if outerCo == nil or type(st.hubOuterCos) ~= "table" or st.hubOuterCos[outerCo] == nil then return end
  if type(g) == "table" and type(g._events) == "table" then
    g._events["ReattachCameraOnInput"] = nil
  end
  if consumeFlag then
    st.prunedReattach = false
  end
end

local function notifyTaskDone(g, task)
  if type(task) ~= "table" or task._doneNotified then return end
  task._doneNotified = true
  if isStaleTaskLoad(g, task) then
    -- D136 S1 / R17-2: NEVER wake a stale outer StartDeathLoop from an earlier
    -- MapLoads (it would register ReattachCameraOnInput and prematurely unlock
    -- the new load's shared Rush.DeathLoopStart lock!). Retire its wait cleanly.
    retireStaleDoneWaiters(g, task.retailDoneEv)
    return
  end
  if task.retailDoneEv and type(g) == "table" and type(g.notifyExistingWaiters) == "function" then
    pcall(g.notifyExistingWaiters, task.retailDoneEv)
  end
end

local function isTaskInnerAlive(task)
  if type(task) ~= "table" or task.finished or task.cancelled then return false end
  if type(task.innerCo) == "thread" and coroutine.status(task.innerCo) == "dead" then
    return false
  end
  return true
end

local function clearPendingHubCut(st)
  if type(st) ~= "table" then return end
  st.pendingHubCut = nil
  st.pendingHubCutId = nil
end

-- D136 S1 / R16-1 + R16-2: matches a Hub load record only for terminal "done"
-- or "skipped" statuses (NEVER "cancelled"). When `cutId` is supplied (from
-- CutscenePlay.update), enforces cutId & inst consistency and freezes the first
-- matched cutId/inst on an initially unbound retail record so a subsequent cut
-- on the same load can never erroneously reuse it.
local function hubLoadMatches(st, localLoad, op, cutId, inst)
  if localLoad == nil or type(st.hubPlayedLoads) ~= "table" then return false, nil end
  local rec = st.hubPlayedLoads[localLoad]
  if rec == nil then return false, nil end
  if rec == op then
    rec = { op = op, status = "done", cutId = cutId, inst = inst }
    st.hubPlayedLoads[localLoad] = rec
    return true, "done"
  end
  if type(rec) ~= "table" or rec.op ~= op then return false, nil end
  if rec.status ~= "done" and rec.status ~= "skipped" then return false, nil end
  if cutId ~= nil then
    if rec.cutId ~= nil and rec.cutId ~= cutId then return false, nil end
    if rec.inst ~= nil and inst ~= nil and rec.inst ~= inst then return false, nil end
    if rec.cutId == nil then rec.cutId = cutId end
    if rec.inst == nil and inst ~= nil then rec.inst = inst end
  end
  return true, rec.status
end

-- Cancels any running cutscene playback and cleans up all visuals/audio/locks.
function CutscenePlay.cancel(st, g, reason)
  if not st then return false end
  local did = false
  if reason == "reset" or reason == "released" or reason == "room_change" or reason == "map_load" then
    clearPendingHubCut(st)
  end
  if st.pendingCleanup then
    runCleanupOnce(g, st.pendingCleanup)
    st.pendingCleanup = nil
    did = true
  end
  local task = st.active
  if task then
    did = true
    task.cancelled = true
    unregisterTask(st, task)
    runCleanupOnce(g, task)
    st.cancelled = (st.cancelled or 0) + 1
    local termStatus = (reason == "skipped" or reason == "done") and reason or nil
    if isHubOp(task.op) and task.localLoad ~= nil then
      -- D136 S1 / R15-2 + R16-1 + R17-1: record Hub terminal/cancel status on
      -- task.localLoad (never on a newer MapLoads) along with task.id and task.inst.
      -- Both "skipped" and "done" are terminal; never downgrade "skipped" -> "done"
      -- and never overwrite a terminal record on "map_load".
      st.hubPlayedLoads = st.hubPlayedLoads or {}
      local existing = st.hubPlayedLoads[task.localLoad]
      local existingStatus = type(existing) == "table" and existing.status or (type(existing) == "string" and "done" or nil)
      if not (reason == "map_load" and (existingStatus == "done" or existingStatus == "skipped"))
        and not (termStatus == "done" and existingStatus == "skipped") then
        st.hubPlayedLoads[task.localLoad] = {
          op = task.op,
          status = termStatus or "cancelled",
          cutId = task.id,
          inst = task.inst,
        }
      end
    end
    if termStatus ~= nil then
      st.state = termStatus
      if task.id ~= nil and not (termStatus == "done" and st.handled and st.handled[task.id] == "skipped") then
        recordHandled(st, task.id, termStatus)
      end
    else
      st.state = "idle"
      st.cutId = nil
      st.op = nil
    end
    -- D136 S1 / R17-2: when cancelling due to MapLoads change (or stale load),
    -- retire the old load's private doneEv waiter cleanly without waking the
    -- stale outer StartDeathLoop from the earlier load!
    local staleLoadCancel = (reason == "map_load") or isStaleTaskLoad(g, task)
    if staleLoadCancel then
      task.onCancel = nil
      task._doneNotified = true
      retireStaleDoneWaiters(g, task.retailDoneEv)
    else
      if type(task.onCancel) == "function" then
        local cb = task.onCancel
        task.onCancel = nil
        pcall(cb)
      end
      notifyTaskDone(g, task)
    end
  elseif reason == "reset" or reason == "released" or reason == "room_change" or reason == "map_load" then
    st.state = "idle"
    st.cutId = nil
    st.op = nil
  end
  if reason == "reset" then
    st.handled, st.handledOrder, st.hubPlayedLoads = {}, {}, {}
    st.hubOuterCos = setmetatable({}, { __mode = "k" })
    st.prunedReattach = false
  end
  return did
end

-- D136 S1 / R16-2 + R17-2 + R18-1: evicts any stale st.active task whose localLoad
-- no longer matches currentMapLoad(g) ("map_load", suppressing stale outer wake) or
-- whose same-load inner coroutine died ("dead_coro", waking same-load outer), clears
-- stale pendingHubCut, and surgically prunes any earlier-load StartDeathLoop outer
-- coroutines left suspended in `_eventListeners` (e.g. "ReattachCameraOnInput") /
-- `_threads` / `_workingThreads` without touching independent listeners.
local function reconcileActiveLoad(st, g, curLoad)
  if type(st) ~= "table" then return end
  if curLoad == nil and type(g) == "table" then curLoad = currentMapLoad(g) end
  local active = st.active
  if active then
    local staleLoad = (active.localLoad ~= nil and curLoad ~= nil and active.localLoad ~= curLoad)
    local deadCo = (type(active.innerCo) == "thread" and coroutine.status(active.innerCo) == "dead")
    if staleLoad then
      CutscenePlay.cancel(st, g, "map_load")
    elseif deadCo then
      CutscenePlay.cancel(st, g, "dead_coro")
    end
  end
  if type(st.pendingHubCut) == "table" and st.pendingHubCut.localLoad ~= nil and curLoad ~= nil
    and st.pendingHubCut.localLoad ~= curLoad then
    clearPendingHubCut(st)
  end
  if type(st.hubOuterCos) == "table" then
    local inPool = nil
    if type(g) == "table" and type(g._coroutinePool) == "table" then
      inPool = {}
      for _, pooledCo in ipairs(g._coroutinePool) do
        if type(pooledCo) == "thread" then inPool[pooledCo] = true end
      end
    end
    local runningCo = coroutine.running()
    local staleOuterCos = nil
    for co, rec in pairs(st.hubOuterCos) do
      if inPool and inPool[co] then
        -- D136 S1 / R19-2: already returned to Main.lua:_coroutinePool; drop record only, NEVER prune!
        st.hubOuterCos[co] = nil
      else
        local isDead = (type(co) ~= "thread") or (coroutine.status(co) == "dead")
        local isStaleLoad = (curLoad ~= nil and type(rec) == "table" and rec.load ~= nil and rec.load ~= curLoad)
        if isDead or isStaleLoad then
          if type(co) == "thread" and co ~= runningCo then
            staleOuterCos = staleOuterCos or {}
            staleOuterCos[co] = true
          end
          st.hubOuterCos[co] = nil
        end
      end
    end
    if staleOuterCos then
      if pruneEventListenersForCos(g, staleOuterCos) then
        st.prunedReattach = true
      end
    end
  end
end

local function finishTask(st, g, task, ok, err, sendCutscene)
  unregisterTask(st, task)
  if task.cancelled or err == CANCEL_SENTINEL then
    if isHubOp(task.op) and task.localLoad ~= nil then
      st.hubPlayedLoads = st.hubPlayedLoads or {}
      if st.hubPlayedLoads[task.localLoad] == nil then
        st.hubPlayedLoads[task.localLoad] = {
          op = task.op,
          status = "skipped",
          cutId = task.id,
          inst = task.inst,
        }
      end
    end
    runCleanupOnce(g, task)
    notifyTaskDone(g, task)
    return
  end
  if isHubOp(task.op) and task.localLoad ~= nil then
    st.hubPlayedLoads = st.hubPlayedLoads or {}
    local existing = st.hubPlayedLoads[task.localLoad]
    if not (type(existing) == "table" and existing.status == "skipped") then
      st.hubPlayedLoads[task.localLoad] = {
        op = task.op,
        status = "done",
        cutId = task.id,
        inst = task.inst,
      }
    end
  end
  local alreadySkipped = (task.id ~= nil and st.handled and st.handled[task.id] == "skipped")
  if ok then
    if task.keepAfterDone then
      -- Keep black backdrop until barrier releases or room changes; destroy transient fx.
      st.pendingCleanup = task
    else
      runCleanupOnce(g, task)
    end
    st.completed = (st.completed or 0) + 1
    st.state = alreadySkipped and "skipped" or "done"
    if task.id ~= nil and not alreadySkipped then
      recordHandled(st, task.id, "done")
      local report = task.sendCutscene or sendCutscene
      if type(report) == "function" then pcall(report, task.id, "done") end
    end
  else
    runCleanupOnce(g, task)
    if task.missingRetailFn then
      -- D136 X-7: never count a missing retail presentation as played/completed.
      st.played = math.max(0, (st.played or 1) - 1)
    end
    st.errors = (st.errors or 0) + 1
    st.lastError = tostring(err):gsub("[%z\1-\31\127]", " "):sub(1, 160)
    st.state = alreadySkipped and "skipped" or "error"
    if task.id ~= nil and not alreadySkipped then
      recordHandled(st, task.id, "error")
      -- Never wedge the team on a guest replay error: report done after cleanup.
      local report = task.sendCutscene or sendCutscene
      if type(report) == "function" then pcall(report, task.id, "done") end
    end
  end
  notifyTaskDone(g, task)
end

local function startCue(st, g, cut, sendCutscene, inst)
  local cue = cut.cue
  local player = PLAYERS[cue.op]
  if not player then return end
  if st.active then CutscenePlay.cancel(st, g, "replaced") end
  if st.pendingCleanup then
    runCleanupOnce(g, st.pendingCleanup)
    st.pendingCleanup = nil
  end
  st.gen = (st.gen or 0) + 1
  local gen = st.gen
  local task = {
    id = cut.id,
    inst = inst,
    op = cue.op,
    tag = "H2TCutscenePlay#" .. gen,
    childTag = "H2TCutscenePlayChild#" .. gen,
    cancelled = false,
    finished = false,
    liveChildren = 0,
    ownedIds = {},
    ownedSet = {},
    privateTags = {},
    ownedEvents = {},
    ownedCos = setmetatable({}, { __mode = "k" }),
    soundIds = {},
    sendCutscene = sendCutscene,
    localLoad = isHubOp(cue.op) and currentMapLoad(g) or nil,
    retailFn = isHubOp(cue.op) and st.hubOriginals and st.hubOriginals[cue.op] or nil,
  }
  st.active = task
  st.cutId = cut.id
  st.op = cue.op
  st.lastOp = cue.op
  st.state = "playing"
  st.played = (st.played or 0) + 1
  st.tasks = st.tasks or setmetatable({}, { __mode = "k" })

  local function runner()
    local co = coroutine.running()
    if co then
      task.innerCo = co
      st.tasks[co] = task
      task.ownedCos[co] = true
    end
    local ok, err = pcall(player, g, cue, task, st)
    task.finished = true
    if co then
      task.ownedCos[co] = nil
      if st.tasks[co] == task then st.tasks[co] = nil end
    end
    finishTask(st, g, task, ok, err, sendCutscene)
  end

  if type(g.thread) == "function" then
    local okStart, startErr = pcall(g.thread, runner)
    if not okStart then
      finishTask(st, g, task, false, startErr, sendCutscene)
    end
  else
    runner()
  end
end

-- Called from the guest hook when retail Hub_Main entry (StartDeathLoop) calls
-- StartDeathLoopPresentation or HubPostCreditsStartPresentation directly.
-- Runs inside the retail StartDeathLoop coroutine, tracks readbacks & cleanup,
-- marks this local MapLoads as played (preventing double-play when snap2.room.cut
-- arrives), and reports "done" when finished.
function CutscenePlay.onRetailHubPresentation(st, g, op, nextFn, ...)
  if not st or type(g) ~= "table" then return nextFn(...) end
  local localLoad = currentMapLoad(g)
  reconcileActiveLoad(st, g, localLoad)
  local activeTask = st.active
  if activeTask and isTaskInnerAlive(activeTask) and isHubOp(activeTask.op) and activeTask.op == op
    and (activeTask.localLoad == nil or localLoad == nil or activeTask.localLoad == localLoad) then
    -- D136 S1 / R15-1 + R16-2: network cue already started this Hub op on this load!
    -- NEVER call bare nextFn(...); wait on activeTask's private completion event so
    -- the late outer StartDeathLoop resumes cleanly once activeTask finishes or is skipped.
    local outerCo = coroutine.running()
    if outerCo ~= nil and type(g.waitUntil) == "function" and type(g.notifyExistingWaiters) == "function" then
      activeTask.retailDoneEv = activeTask.retailDoneEv or ("H2TRetailHubDone:" .. tostring(activeTask.tag))
      while st.active == activeTask and isTaskInnerAlive(activeTask) do
        g.waitUntil(activeTask.retailDoneEv)
      end
    end
    clearStaleReattachEventCache(st, g, outerCo, false)
    return nil
  end
  local alreadyLoad = hubLoadMatches(st, localLoad, op)
  if alreadyLoad then
    clearStaleReattachEventCache(st, g, coroutine.running(), false)
    return nil
  end
  if st.pendingCleanup then
    runCleanupOnce(g, st.pendingCleanup)
    st.pendingCleanup = nil
  end
  st.gen = (st.gen or 0) + 1
  local gen = st.gen
  local _, heroId = currentHero(g)
  local taskTag = "H2TCutscenePlay#" .. gen
  local doneEv = "H2TRetailHubDone:" .. taskTag
  local done = false
  local innerResults = nil
  local function wakeCaller()
    if done then return end
    done = true
    if localLoad ~= nil and currentMapLoad(g) ~= nil and currentMapLoad(g) ~= localLoad then
      retireStaleDoneWaiters(g, doneEv)
      return
    end
    if type(g.notifyExistingWaiters) == "function" then
      pcall(g.notifyExistingWaiters, doneEv)
    end
  end
  local pending = st.pendingHubCut
  local adoptedId, adoptedInst = nil, nil
  if type(pending) == "table" and pending.id ~= nil and pending.op == op
    and (pending.localLoad == nil or localLoad == nil or pending.localLoad == localLoad)
    and not (st.handled and st.handled[pending.id] ~= nil) then
    adoptedId = pending.id
    adoptedInst = pending.inst
  end
  local task = {
    id = adoptedId,
    inst = adoptedInst,
    op = op,
    source = "retail_hub",
    tag = taskTag,
    childTag = "H2TCutscenePlayChild#" .. gen,
    retailDoneEv = doneEv,
    cancelled = false,
    finished = false,
    liveChildren = 0,
    ownedIds = {},
    ownedSet = {},
    privateTags = {},
    ownedEvents = {},
    ownedCos = setmetatable({}, { __mode = "k" }),
    soundIds = {},
    localLoad = localLoad,
    sendCutscene = st.sendCutscene,
    cleanup = makeHubCleanup(g, heroId),
    onCancel = wakeCaller,
  }
  st.active = task
  st.cutId = task.id
  st.op = op
  st.lastOp = op
  st.state = "playing"
  st.played = (st.played or 0) + 1
  st.tasks = st.tasks or setmetatable({}, { __mode = "k" })

  -- D136 S1 / R13-1 + R13-3 + R14-1: run the retail hub presentation inside a
  -- dedicated inner coroutine under buildCutsceneGlobalViews + makePresentationGuards
  -- so the outer caller (retail StartDeathLoop, DeathLoopLogic.lua:269-285) is NEVER
  -- added to task.ownedCos or task.privateTags. Cancelling/skipping kills ONLY the
  -- inner coroutine and wakes StartDeathLoop via private `doneEv` so lines 280-285
  -- always execute cleanly and unlock DeathLoopStart on real player input!
  local callArgs = table.pack(...)
  for i = 1, callArgs.n do
    if type(callArgs[i]) == "table" then
      callArgs[i] = UiHelper.readOnlyProxy(callArgs[i], {})
    end
  end

  local outerCo = coroutine.running()
  local canIsolateCoroutine = (outerCo ~= nil)
    and type(g.thread) == "function"
    and type(g.waitUntil) == "function"
    and type(g.notifyExistingWaiters) == "function"

  local function runInner()
    local co = coroutine.running()
    if co then
      task.innerCo = co
      st.tasks[co] = task
      task.ownedCos[co] = true
    end
    local results = table.pack(UiHelper.runWithScopedGlobals(
      g,
      buildCutsceneGlobalViews(g),
      makePresentationGuards(g, task),
      function()
        return nextFn(table.unpack(callArgs, 1, callArgs.n))
      end
    ))
    task.finished = true
    if co then
      task.ownedCos[co] = nil
      if st.tasks[co] == task then st.tasks[co] = nil end
    end
    innerResults = results
    if results[1] then
      finishTask(st, g, task, true, nil, st.sendCutscene)
    else
      local errVal = (results[2] == UiHelper.CANCEL_SENTINEL) and CANCEL_SENTINEL or results[2]
      finishTask(st, g, task, false, errVal, st.sendCutscene)
    end
    wakeCaller()
  end

  if canIsolateCoroutine then
    local okSpawn, spawnErr = pcall(g.thread, runInner)
    if not okSpawn then
      task.finished = true
      finishTask(st, g, task, false, spawnErr, st.sendCutscene)
      error(spawnErr, 0)
    end
    while not done do
      g.waitUntil(doneEv)
    end
  else
    runInner()
  end

  if task.cancelled or (innerResults and not innerResults[1] and (
      innerResults[2] == CANCEL_SENTINEL
      or innerResults[2] == UiHelper.CANCEL_SENTINEL
      or (isHubOp(op) and g.CurrentHubRoom == nil))) then
    clearStaleReattachEventCache(st, g, outerCo, false)
    return nil
  end
  if innerResults and innerResults[1] then
    clearStaleReattachEventCache(st, g, outerCo, false)
    return table.unpack(innerResults, 2, innerResults.n)
  end
  if innerResults and not innerResults[1] then
    error(innerResults[2], 0)
  end
  clearStaleReattachEventCache(st, g, outerCo, false)
  return nil
end

-- Installs lightweight coroutine-scoped guest hooks on gateState.hooks (owner
-- "cutscenePlay", priority 5) so retail presentations played inside a
-- CutscenePlay task get instant cancellation, obstacle/sound tracking, and
-- non-swallowing input locks, and retail Hub_Main entry presentations coordinate
-- with D093 without double-playing. Idempotent; uninstalled with Gate.uninstall.
function CutscenePlay.attach(gateState, g, st)
  if type(gateState) ~= "table" or type(gateState.hooks) ~= "table" or type(g) ~= "table" or type(st) ~= "table" then
    return false
  end
  local reg = gateState.hooks
  UiHelper.bindRegistry(g, reg, gateState)
  local function taskOf()
    local co = coroutine.running()
    return co and st.tasks and st.tasks[co] or nil
  end
  local specs = {
    { "wait", function(nextFn, dur, tag, persist, ...)
      local t = taskOf()
      if not t then return nextFn(dur, tag, persist, ...) end
      if isHubOp(t.op) and g.CurrentHubRoom == nil then t.cancelled = true end
      abortIfCancelled(t)
      local res = table.pack(nextFn(dur, tag or t.tag, persist, ...))
      if isHubOp(t.op) and g.CurrentHubRoom == nil then t.cancelled = true end
      abortIfCancelled(t)
      return table.unpack(res, 1, res.n)
    end },
    { "waitUnmodified", function(nextFn, dur, tag, persist, ...)
      local t = taskOf()
      if not t then return nextFn(dur, tag, persist, ...) end
      if isHubOp(t.op) and g.CurrentHubRoom == nil then t.cancelled = true end
      abortIfCancelled(t)
      local res = table.pack(nextFn(dur, tag or t.tag, persist, ...))
      if isHubOp(t.op) and g.CurrentHubRoom == nil then t.cancelled = true end
      abortIfCancelled(t)
      return table.unpack(res, 1, res.n)
    end },
    { "waitUntil", function(nextFn, event, tag, persist, ...)
      local t = taskOf()
      if not t then return nextFn(event, tag, persist, ...) end
      if isHubOp(t.op) and g.CurrentHubRoom == nil then t.cancelled = true end
      abortIfCancelled(t)
      local res = table.pack(nextFn(event, tag or t.tag, persist, ...))
      if isHubOp(t.op) and g.CurrentHubRoom == nil then t.cancelled = true end
      abortIfCancelled(t)
      return table.unpack(res, 1, res.n)
    end },
    { "thread", function(nextFn, fn, ...)
      local t = taskOf()
      if not t or type(fn) ~= "function" then return nextFn(fn, ...) end
      if t.cancelled then return nil end
      t.liveChildren = (t.liveChildren or 0) + 1
      local child = function(...)
        local co = coroutine.running()
        if co then
          st.tasks[co] = t
          if t.ownedCos then t.ownedCos[co] = true end
        end
        local ok, err = pcall(fn, ...)
        t.liveChildren = math.max(0, (t.liveChildren or 1) - 1)
        if co then
          if t.ownedCos then t.ownedCos[co] = nil end
          if st.tasks[co] == t then st.tasks[co] = nil end
        end
        if not ok and err ~= CANCEL_SENTINEL then error(err, 0) end
      end
      local okSpawn, res = pcall(nextFn, child, ...)
      if not okSpawn then
        t.liveChildren = math.max(0, (t.liveChildren or 1) - 1)
        error(res, 0)
      end
      return res
    end },
    { "CreateScreenObstacle", function(nextFn, args, ...)
      local t = taskOf()
      local id = nextFn(args, ...)
      if t then trackId(t, id) end
      return id
    end },
    { "CreateScreenComponent", function(nextFn, args, ...)
      local t = taskOf()
      local res = nextFn(args, ...)
      if t then trackId(t, res) end
      return res
    end },
    { "SpawnObstacle", function(nextFn, args, ...)
      local t = taskOf()
      if t and type(args) == "table" and args.H2TView == nil then args.H2TView = true end
      local id = nextFn(args, ...)
      if t then trackId(t, id) end
      return id
    end },
    { "PlaySound", function(nextFn, args, ...)
      local t = taskOf()
      local id = nextFn(args, ...)
      if t then trackSound(t, id) end
      return id
    end },
    { "PlaySpeech", function(nextFn, args, ...)
      local t = taskOf()
      local id = nextFn(args, ...)
      if t then trackSpeech(t, id) end
      return id
    end },
    { "SetAlpha", function(nextFn, args, ...)
      local t = taskOf()
      if t and isHubOp(t.op) and type(args) == "table" and args.Fraction == 0 and type(args.Ids) == "table" then
        t.fadedIds = t.fadedIds or {}
        for _, id in ipairs(args.Ids) do
          if type(id) == "number" and id > 0 then t.fadedIds[#t.fadedIds + 1] = id end
        end
      end
      return nextFn(args, ...)
    end },
    { "AddInputBlock", function(nextFn, args, ...)
      local t = taskOf()
      if t then return nil end -- keep D093 Skip Cutscene UI button clickable
      return nextFn(args, ...)
    end },
    { "RemoveInputBlock", function(nextFn, args, ...)
      local t = taskOf()
      if t then return nil end
      return nextFn(args, ...)
    end },
    { "UnloadPackageGroup", function(nextFn, args, ...)
      local t = taskOf()
      if t then return nil end -- keep current room packages intact on guest
      return nextFn(args, ...)
    end },
    { "KillNonPersistentThreads", function(nextFn, ...)
      local res = table.pack(nextFn(...))
      if not taskOf() then
        -- D136 S1 / R16-2 + R18-1 + R19-1: retail LoadMap (Main.lua:553-569) kills all
        -- non-persistent coroutines & event listeners; immediately evict any active
        -- cutscene task and clear tracked Hub outer coroutines & stale reattach flag.
        if st.active then
          CutscenePlay.cancel(st, g, "map_load")
        end
        clearPendingHubCut(st)
        st.hubOuterCos = setmetatable({}, { __mode = "k" })
        st.prunedReattach = false
      end
      return table.unpack(res, 1, res.n)
    end },
    { "StartDeathLoop", function(nextFn, ...)
      if taskOf() then return nextFn(...) end
      -- D136 S1 / R18-1 + R19-2: transparent passthrough (no pcall boundary) to track
      -- StartDeathLoop's outer coroutine per MapLoads and unregister immediately
      -- on return so Main.lua:_coroutinePool reuse never triggers false pruning.
      local outerCo = coroutine.running()
      local loadAtStart = currentMapLoad(g)
      reconcileActiveLoad(st, g, loadAtStart)
      local rec = nil
      if outerCo ~= nil then
        st.hubOuterCos = st.hubOuterCos or setmetatable({}, { __mode = "k" })
        rec = { load = loadAtStart, managed = true }
        st.hubOuterCos[outerCo] = rec
      end
      local res = table.pack(nextFn(...))
      if outerCo ~= nil and st.hubOuterCos and st.hubOuterCos[outerCo] == rec then
        st.hubOuterCos[outerCo] = nil
      end
      return table.unpack(res, 1, res.n)
    end },
    { "NotifyOnPlayerInput", function(nextFn, args, ...)
      if not taskOf() and type(args) == "table" and args.Notify == "ReattachCameraOnInput" then
        clearStaleReattachEventCache(st, g, coroutine.running(), true)
      end
      return nextFn(args, ...)
    end },
    { "ToggleCombatControl", function(nextFn, controls, flag, name, ...)
      -- D136 S1 / R19-2: symmetric DeathLoopStart lock/unlock tracking ONLY for
      -- outer coroutines that actually hold DeathLoopStart (double-insurance when
      -- caller bypassed g.StartDeathLoop). Direct presentation calls without a
      -- DeathLoopStart lock never enter st.hubOuterCos!
      if not taskOf() and flag == false and name == "DeathLoopStart" then
        local outerCo = coroutine.running()
        local curLoad = currentMapLoad(g)
        reconcileActiveLoad(st, g, curLoad)
        if outerCo ~= nil then
          st.hubOuterCos = st.hubOuterCos or setmetatable({}, { __mode = "k" })
          local curRec = st.hubOuterCos[outerCo]
          if not (type(curRec) == "table" and curRec.managed == true and curRec.load == curLoad) then
            st.hubOuterCos[outerCo] = { load = curLoad, managed = false }
          end
        end
      end
      local res = table.pack(nextFn(controls, flag, name, ...))
      if not taskOf() and flag == true and name == "DeathLoopStart" then
        local outerCo = coroutine.running()
        local curRec = outerCo ~= nil and st.hubOuterCos and st.hubOuterCos[outerCo] or nil
        if type(curRec) == "table" and curRec.managed == false then
          local curLoad = currentMapLoad(g)
          if curRec.load == nil or curLoad == nil or curRec.load == curLoad then
            st.hubOuterCos[outerCo] = nil
          end
        end
      end
      return table.unpack(res, 1, res.n)
    end },
    { "StartDeathLoopPresentation", function(nextFn, ...)
      if gateState.mode == "local" and not taskOf() then
        return CutscenePlay.onRetailHubPresentation(st, g, "hub_respawn", nextFn, ...)
      end
      return nextFn(...)
    end },
    { "HubPostCreditsStartPresentation", function(nextFn, ...)
      if gateState.mode == "local" and not taskOf() then
        return CutscenePlay.onRetailHubPresentation(st, g, "hub_post_credits", nextFn, ...)
      end
      return nextFn(...)
    end },
  }
  for _, spec in ipairs(specs) do
    spec[3] = CutscenePlay.HOOK_PRIORITY
  end
  Hooks.sync(reg, g, CutscenePlay.HOOK_OWNER, specs)
  -- Cache retail hub originals so CutscenePlay can invoke them cleanly in resume fallback.
  st.hubOriginals = {
    hub_respawn = Hooks.original(reg, g, "StartDeathLoopPresentation"),
    hub_post_credits = Hooks.original(reg, g, "HubPostCreditsStartPresentation"),
  }
  st.attachedHooks = reg
  return true
end

-- Per-frame update from newest.room.cut.
-- opts (optional): { localMode = bool, hubMode = "view"|"local", loading = bool }.
function CutscenePlay.update(st, g, cut, seat, sendCutscene, inst, opts)
  if not st then return end
  st.sendCutscene = sendCutscene or st.sendCutscene
  opts = opts or {}
  local localLoad = currentMapLoad(g)
  reconcileActiveLoad(st, g, localLoad)

  -- Room instance changed -> clean up any non-hub playback / backdrop.
  if st.inst ~= nil and inst ~= nil and st.inst ~= inst then
    clearPendingHubCut(st)
    if not (st.active and st.active.source == "retail_hub") then
      CutscenePlay.cancel(st, g, "room_change")
    end
  end
  st.inst = inst

  if not cut then
    clearPendingHubCut(st)
    if st.active and st.active.source ~= "retail_hub" then
      CutscenePlay.cancel(st, g, "released")
    elseif st.pendingCleanup then
      runCleanupOnce(g, st.pendingCleanup)
      st.pendingCleanup = nil
    elseif not st.active and st.state ~= "idle" then
      st.state = "idle"
      st.cutId = nil
      st.op = nil
    end
    return
  end

  local mine = seat and cut.states and cut.states[seat] or nil
  local cue = type(cut.cue) == "table" and cut.cue or nil

  -- If our seat already skipped or finished on the authority, abort any local playback at once.
  if mine == "skipped" or mine == "done" then
    clearPendingHubCut(st)
    if cut.id ~= nil and st.handled and st.handled[cut.id] ~= nil then
      -- D136 S1 / R16-1: already-handled cut.id is 100% idempotent across cached
      -- snap2 re-reads after MapLoads advances! Never write currentMapLoad(g) into
      -- hubPlayedLoads, never overwrite handled[cut.id], and never cancel a newer
      -- load's unbound retail_hub task!
      if st.active and st.active.id == cut.id then
        CutscenePlay.cancel(st, g, mine)
      end
      if mine == "skipped" and st.pendingCleanup and st.pendingCleanup.id == cut.id then
        runCleanupOnce(g, st.pendingCleanup)
        st.pendingCleanup = nil
      end
      return
    end
    local matchesActive = st.active ~= nil and (
      st.active.id == cut.id
      or (st.active.id == nil
        and isHubOp(st.active.op)
        and cue ~= nil
        and st.active.op == cue.op
        and (st.active.localLoad == nil or localLoad == nil or st.active.localLoad == localLoad))
    )
    if matchesActive then
      if st.active.id == nil then
        st.active.id = cut.id
        st.active.inst = st.active.inst or inst
      end
      CutscenePlay.cancel(st, g, mine)
    else
      if cut.id ~= nil then
        recordHandled(st, cut.id, mine)
      end
      if mine == "skipped" and cue and isHubOp(cue.op)
        and not opts.loading and opts.hubMode == "local"
        and type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom.Name == "Hub_Main"
        and localLoad ~= nil then
        st.hubPlayedLoads = st.hubPlayedLoads or {}
        if st.hubPlayedLoads[localLoad] == nil then
          st.hubPlayedLoads[localLoad] = {
            op = cue.op,
            status = "skipped",
            cutId = cut.id,
            inst = inst,
          }
        end
      end
    end
    if mine == "skipped" and st.pendingCleanup and (st.pendingCleanup.id == nil or st.pendingCleanup.id == cut.id) then
      runCleanupOnce(g, st.pendingCleanup)
      st.pendingCleanup = nil
    end
    return
  end

  if not cue or not PLAYERS[cue.op] then
    return
  end

  -- Hub entry cutscenes wait until Hub_Main is actually loaded in local mode.
  if isHubOp(cue.op) then
    if not (st.handled and st.handled[cut.id] ~= nil) then
      st.pendingHubCut = { id = cut.id, op = cue.op, localLoad = localLoad, inst = inst }
      st.pendingHubCutId = cut.id
    else
      clearPendingHubCut(st)
    end
    if opts.loading or opts.hubMode ~= "local" then return end
    local hub = type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom or nil
    local _, heroId = currentHero(g)
    if not hub or hub.Name ~= "Hub_Main" or not heroId then return end
    -- If retail StartDeathLoop already launched this hub presentation on THIS load, bind cut.id.
    if st.active and isTaskInnerAlive(st.active) and st.active.op == cue.op
      and (st.active.localLoad == nil or localLoad == nil or st.active.localLoad == localLoad)
      and (st.active.id == nil or st.active.id == cut.id) then
      st.active.id = cut.id
      st.active.inst = st.active.inst or inst
      st.cutId = cut.id
      return
    end
    local loadMatched, loadStatus = hubLoadMatches(st, localLoad, cue.op, cut.id, inst)
    if loadMatched then
      if st.handled[cut.id] == nil then
        recordHandled(st, cut.id, loadStatus)
        st.cutId, st.op, st.state = cut.id, cue.op, loadStatus
        if loadStatus == "done" and type(sendCutscene) == "function" then
          pcall(sendCutscene, cut.id, "done")
        end
      end
      return
    end
  end

  if st.active and st.active.id == cut.id then
    return -- already playing this barrier
  end
  if st.handled and st.handled[cut.id] ~= nil then
    return -- already completed/skipped/errored this barrier id
  end

  startCue(st, g, cut, sendCutscene, inst)
end

-- Structured readback line for view-status.txt.
function CutscenePlay.lines(st, lines)
  lines[#lines + 1] = ("cutscenePlay id=%s op=%s state=%s played=%d completed=%d cancelled=%d errors=%d lastOp=%s lastError=%s"):format(
    tostring(st and st.cutId or "none"),
    tostring(st and st.op or "none"):gsub("%s", "_"),
    tostring(st and st.state or "idle"):gsub("%s", "_"),
    st and st.played or 0,
    st and st.completed or 0,
    st and st.cancelled or 0,
    st and st.errors or 0,
    tostring(st and st.lastOp or "none"):gsub("%s", "_"),
    st and st.lastError and tostring(st.lastError):gsub("%s", "_"):sub(1, 120) or "none")
  lines[#lines + 1] = Fallback.line(st and st.fallbacks, "cutscenePlayFallbacks")
end

return CutscenePlay
