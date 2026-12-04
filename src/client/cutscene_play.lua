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
--       dream_bed                 DreamBedPresentation (I_PostBoss01 dream)
--       time_mirror               TimeMirrorPresentation (I_PostBoss01 mirror)
--       hades_spear               UseHadesSpearPresentation (I_PostBoss01 Gigaros)
--   - Automatically reports Client:cutscene(id, "done") on natural completion.
--   - Immediately aborts and destroys every screen obstacle, black screen,
--     looping sound, camera lock, and input/combat block on skip, barrier
--     release, or room change (never leaves a guest black-screened or locked).
--   - Strictly D040 compliant: zero persistence, zero platform calls, zero
--     local gameplay spawns or puppet corruption.

local Hooks = import("hack/hooks.lua")
local UiHelper = import("client/ui_helper.lua")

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
    handled = {},
    handledOrder = {},
    hubPlayedLoads = {},
    played = 0,
    completed = 0,
    cancelled = 0,
    errors = 0,
    lastOp = nil,
    lastError = nil,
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

local function lockLocalMovement(g, on)
  if on then
    if type(g.ToggleCombatControl) == "function" then
      pcall(g.ToggleCombatControl, g.CombatControlsDefaults or COMBAT_KEYS, false, CutscenePlay.BLOCK_NAME)
    end
    if type(g.TogglePlayerMove) == "function" then
      pcall(g.TogglePlayerMove, false, CutscenePlay.BLOCK_NAME)
    end
  else
    if type(g.ClearCombatControlBlock) == "function" then
      pcall(g.ClearCombatControlBlock, CutscenePlay.BLOCK_NAME)
    elseif type(g.ToggleCombatControl) == "function" then
      pcall(g.ToggleCombatControl, g.CombatControlsDefaults or COMBAT_KEYS, true, CutscenePlay.BLOCK_NAME)
    end
    if type(g.TogglePlayerMove) == "function" then
      pcall(g.TogglePlayerMove, true, CutscenePlay.BLOCK_NAME)
    end
  end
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
    task.ownedIds[#task.ownedIds + 1] = id
  end
end

local function trackSound(task, id)
  if not task or type(id) ~= "number" or id <= 0 then return end
  task.soundIds[#task.soundIds + 1] = id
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
function CutscenePlay.resolveInterstitial(g, cue)
  if type(g) ~= "table" or type(cue) ~= "table" then return nil end
  if cue.tbl == "RunIntroData" and type(g.RunIntroData) == "table" then
    if cue.idx and type(g.RunIntroData[cue.idx]) == "table" then return g.RunIntroData[cue.idx] end
    if cue.key then
      for _, entry in ipairs(g.RunIntroData) do
        if type(entry) == "table" and entry.Header == cue.key then return entry end
      end
    end
    return g.RunIntroData[1]
  elseif cue.tbl == "GameOutroData" and type(g.GameOutroData) == "table" then
    if cue.key and type(g.GameOutroData[cue.key]) == "table" then return g.GameOutroData[cue.key] end
  elseif cue.tbl == "QuestData" and type(g.QuestData) == "table" then
    local q = cue.key and g.QuestData[cue.key]
    if type(q) == "table" and type(q.InterstitialData) == "table" then return q.InterstitialData end
  end
  -- Fallback: first RunIntroData entry if tbl omitted.
  if type(g.RunIntroData) == "table" and type(g.RunIntroData[1]) == "table" then
    return g.RunIntroData[1]
  end
  return nil
end

-- Resolves stock BiomeMapPresentation args for a "biome_map" cue.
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
    if found then return found end
  end
  for _, roomData in pairs(rooms) do
    local found = fromRoom(roomData)
    if found then return found end
  end
  return nil
end

-- Resolves PresentationFunctionArgs for HubPostCreditsStartPresentation from HubRoomData.Hub_Main.
local function resolveHubPostCreditsArgs(g)
  local hub = type(g) == "table" and type(g.HubRoomData) == "table" and g.HubRoomData.Hub_Main or nil
  local events = type(hub) == "table" and hub.OnLoadEvents or nil
  for _, ev in ipairs(type(events) == "table" and events or {}) do
    if type(ev) == "table" and type(ev.Args) == "table"
      and ev.Args.PresentationFunctionName == "HubPostCreditsStartPresentation" then
      return ev.Args.PresentationFunctionArgs
    end
  end
  return {}
end

local function destroyTaskResources(g, task)
  if not task then return end
  if type(g.killTaggedThreads) == "function" then
    if task.tag then pcall(g.killTaggedThreads, task.tag) end
    if task.childTag then pcall(g.killTaggedThreads, task.childTag) end
  end
  if type(g.StopSound) == "function" then
    for _, sid in ipairs(task.soundIds or {}) do
      pcall(g.StopSound, { Id = sid, Duration = 0.1 })
    end
  end
  task.soundIds = {}
  for _, id in ipairs(task.ownedIds or {}) do
    destroyId(g, id)
  end
  task.ownedIds = {}
end

local function runCleanupOnce(g, task)
  if not task or task.cleaned then return end
  task.cleaned = true
  destroyTaskResources(g, task)
  if type(task.cleanup) == "function" then
    pcall(task.cleanup, g, task)
  end
end

-- ---------------------------------------------------------------- op players

local function playInterstitial(g, cue, task)
  local data = CutscenePlay.resolveInterstitial(g, cue)
  if not data then error("interstitial data not found for " .. tostring(cue.tbl) .. ":" .. tostring(cue.key), 0) end
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.GameState.TextLinesRecord = type(g.GameState.TextLinesRecord) == "table" and g.GameState.TextLinesRecord or {}
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}

  task.cleanup = function(game)
    if type(game.SessionMapState) == "table" then game.SessionMapState.PlayingInterstitial = nil end
    if type(game.killTaggedThreads) == "function" then
      pcall(game.killTaggedThreads, "RunInterstitial")
      pcall(game.killTaggedThreads, "RunInterstitialVO")
      pcall(game.killTaggedThreads, "InterstitialWaitForInput")
    end
    if type(game.killWaitUntilThreads) == "function" then
      pcall(game.killWaitUntilThreads, "InterstitialWaitForInput")
    end
    if type(game.StopSpeech) == "function" then pcall(game.StopSpeech, { Duration = 0.2 }) end
    if type(game.ScreenAnchors) == "table" and type(game.ScreenAnchors.Interstitial) == "table" then
      for _, id in ipairs(game.ScreenAnchors.Interstitial) do destroyId(game, id) end
      game.ScreenAnchors.Interstitial = nil
    end
    call(game, "ResumeMusic")
    call(game, "ToggleCombatControl", { "AdvancedTooltip" }, true, "Interstitial")
    call(game, "RemoveInputBlock", { Name = "ShowingInterstitial" })
    call(game, "UnblockCombatUI", "ShowingInterstitial")
    call(game, "ShowCombatUI", nil, {})
    call(game, "AltAspectRatioFramesHide")
    call(game, "FadeIn", { Duration = 0.35 })
  end

  if type(g.RunInterstitialPresentation) == "function" then
    -- AllowSkip is driven by D093 CutsceneView (not retail InterstitialWaitForInput)
    -- so skip immediately aborts local playback and shows teammate waiting prompt.
    g.RunInterstitialPresentation(data, {
      AllowSkip = false,
      IgnoreAltAspectRatioFrames = cue.ignoreFrames == true,
    })
  else
    safeWait(g, task, 0.05, false)
  end
  abortIfCancelled(task)
  -- Stock RunInterstitialPresentation ends with FadeOut(Black) because StartRoom
  -- calls FadeIn later; on a guest StartRoom already finished, so fade back in!
  call(g, "FadeIn", { Duration = 0.35 })
end

local function hasTarget(args)
  return type(args) == "table" and (args.Id ~= nil or args.DestinationId ~= nil
    or args.Ids ~= nil or args.DestinationNames ~= nil)
end

local function guardNilTarget(nextFn, args, ...)
  if not hasTarget(args) then return nil end
  return nextFn(args, ...)
end

-- Runs retail DeathPresentation(runProxy, {}, {}) under coroutine-scoped hooks
-- (D040 + D102): suppresses CleanupEnemies, DoomAppearancePresentation,
-- EasyModeLevelUpPresentation, HadesSpeakingPresentation, RunEventsGeneric,
-- and guards nil killer.ObjectId targets cleanly.
local function playDeath(g, cue, task)
  local hero, heroId = currentHero(g)
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  g.CurrentRun.CurrentRoom = type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or {}
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.MapState = type(g.MapState) == "table" and g.MapState or {}
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.AudioState = type(g.AudioState) == "table" and g.AudioState or {}
  local white = type(g.Color) == "table" and g.Color.White or { 1, 1, 1, 1 }

  local run, room, gs, ms = g.CurrentRun, g.CurrentRun.CurrentRoom, g.GameState, g.MapState
  local savedRun = {
    Cleared = run.Cleared,
    BountyCleared = run.BountyCleared,
    IsDreamRun = run.IsDreamRun,
    ActiveBounty = run.ActiveBounty,
    TextLinesRecord = run.TextLinesRecord,
  }
  local savedRoom = {
    RoomSetName = room.RoomSetName,
    Encounter = room.Encounter,
    ActiveEncounters = room.ActiveEncounters,
  }
  local savedGs = {
    ReachedTrueEnding = gs.ReachedTrueEnding,
    PackagedBountyClears = gs.PackagedBountyClears,
    PackagedBountyClearRecordTime = gs.PackagedBountyClearRecordTime,
  }
  local savedMs = {
    EquippedWeapons = ms.EquippedWeapons,
    BossShieldTriggers = ms.BossShieldTriggers,
  }
  local savedHeroSpeech = hero and hero.SpeechParams
  local savedReqKill = g.RequiredKillEnemies

  run.Cleared = cue.cleared == true
  run.BountyCleared = cue.bountyCleared == true
  run.IsDreamRun = cue.dreamRun == true
  run.ActiveBounty = cue.activeBounty
  run.TextLinesRecord = type(run.TextLinesRecord) == "table" and run.TextLinesRecord or {}
  room.RoomSetName = cue.roomSet or room.RoomSetName
  room.Encounter = { Name = cue.encounter or "", Completed = cue.cleared == true }
  room.ActiveEncounters = {}
  gs.ReachedTrueEnding = cue.trueEnding == true
  gs.PackagedBountyClears = type(gs.PackagedBountyClears) == "table" and gs.PackagedBountyClears or setmetatable({}, { __index = function() return 0 end })
  gs.PackagedBountyClearRecordTime = type(gs.PackagedBountyClearRecordTime) == "table" and gs.PackagedBountyClearRecordTime or {}
  ms.EquippedWeapons = type(ms.EquippedWeapons) == "table" and ms.EquippedWeapons or {}
  ms.BossShieldTriggers = ms.BossShieldTriggers or 0
  if hero and type(hero.SpeechParams) ~= "table" then hero.SpeechParams = {} end
  if g.RequiredKillEnemies == nil then g.RequiredKillEnemies = {} end

  local restored = false
  local function restoreGlobals()
    if restored then return end
    restored = true
    for k, v in pairs(savedRun) do run[k] = v end
    for k, v in pairs(savedRoom) do room[k] = v end
    for k, v in pairs(savedGs) do gs[k] = v end
    for k, v in pairs(savedMs) do ms[k] = v end
    if hero then hero.SpeechParams = savedHeroSpeech end
    g.RequiredKillEnemies = savedReqKill
  end

  task.keepAfterDone = true -- keep DeathBacking cleanly until room transitions or barrier clears
  task.cleanup = function(game)
    restoreGlobals()
    if type(game.ScreenAnchors) == "table" then
      for _, key in ipairs({ "DeathBacking", "DeathBackground", "DeathFxBack", "DeathFxFront", "Transition" }) do
        if game.ScreenAnchors[key] ~= nil then
          destroyId(game, game.ScreenAnchors[key])
          game.ScreenAnchors[key] = nil
        end
      end
    end
    if type(game.StopSpeech) == "function" then pcall(game.StopSpeech, { Duration = 0.1 }) end
    if heroId then
      call(game, "RemoveFromGroup", { Id = heroId, Name = "Combat_Menu" })
      call(game, "AddToGroup", { Id = heroId, Name = "Standing", DrawGroup = true })
      call(game, "SetThingProperty", { Property = "Graphic", Value = "Default", DestinationId = heroId })
      call(game, "SetThingProperty", { Property = "Grip", Value = "Default", DestinationId = heroId })
      call(game, "SetThingProperty", { Property = "AllowAnyFire", Value = true, DestinationId = heroId, DataValue = false })
      call(game, "SetThingProperty", { Property = "AddColor", Value = "false", DestinationId = heroId })
      call(game, "SetColor", { Id = heroId, Color = white, Duration = 0.0 })
      call(game, "SetAlpha", { Id = heroId, Fraction = 1.0, Duration = 0.0 })
      call(game, "SetAnimation", { DestinationId = heroId, Name = "MelinoeIdle" })
    end
    call(game, "SetConfigOption", { Name = "UseOcclusion", Value = true })
    call(game, "UnlockCameraMotion", "DeathPresentation")
    call(game, "ToggleCombatControl", game.CombatControlsDefaults or COMBAT_KEYS, true, "DeathPresentation")
    call(game, "UnblockCombatUI", "Death")
    call(game, "ShowCombatUI", nil, {})
    call(game, "FadeIn", { Duration = 0.25 })
  end

  if type(g.DeathPresentation) == "function" then
    local ok, err = UiHelper.runScoped(g, {
      -- Zero D040 gameplay/spawn/dialogue/persistence side effects.
      CleanupEnemies = false,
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
      ExpireProjectiles = false,
      SetPlayerInvulnerable = false,
      UnmuteSpeakerPermanent = false,
      RequestSave = false,
      SaveCheckpoint = false,
      InvalidateCheckpoint = false,
      UnlockAchievement = false,
      SetRichPresence = false,
      SetConfigOption = UiHelper.safeSetConfigOption(g),
      -- Nil-killer target guards (killer = {} has killer.ObjectId == nil).
      Teleport = guardNilTarget,
      SetAlpha = guardNilTarget,
      StopAnimation = guardNilTarget,
      ClearEffect = guardNilTarget,
      RemoveFromGroup = guardNilTarget,
      AddToGroup = guardNilTarget,
      SetThingProperty = guardNilTarget,
    }, function()
      g.DeathPresentation(run, {}, {})
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    safeWait(g, task, 0.05, false)
  end
  abortIfCancelled(task)
  restoreGlobals()
end

local function makeHubCleanup(g, heroId, initialSpeed)
  return function(game, task)
    if type(game.killWaitUntilThreads) == "function" then
      pcall(game.killWaitUntilThreads, "MelAwake")
    end
    if type(game.notifyExistingWaiters) == "function" then
      pcall(game.notifyExistingWaiters, "MelAwake")
      pcall(game.notifyExistingWaiters, "ReattachCameraOnInput")
    end
    if type(game.AudioState) == "table" and game.AudioState.RespawnSoundId then
      call(game, "StopSound", { Id = game.AudioState.RespawnSoundId, Duration = 0.25 })
      game.AudioState.RespawnSoundId = nil
    end
    local _, curHeroId = currentHero(game)
    local hid = curHeroId or heroId
    if hid then
      if type(initialSpeed) == "number" and initialSpeed > 0 then
        call(game, "SetUnitProperty", { Property = "Speed", Value = initialSpeed, DestinationId = hid })
      end
      call(game, "SetUnitProperty", { Property = "CollideWithObstacles", Value = true, DestinationId = hid })
      call(game, "SetColor", { Id = hid, Color = { 1, 1, 1, 1 }, Duration = 0.0 })
      call(game, "SetAlpha", { Id = hid, Fraction = 1.0, Duration = 0.0 })
      call(game, "SetAnimation", { DestinationId = hid, Name = "MelinoeIdle" })
      call(game, "PanCamera", { Id = hid, Duration = 0.5, FromCurrentLocation = true })
      call(game, "LockCamera", { Id = hid, Duration = 0.5 })
    end
    if type(game.ScreenAnchors) == "table" then
      for _, key in ipairs({ "DeathBacking", "DeathBackground", "DeathFxBack", "DeathFxFront", "Transition" }) do
        if game.ScreenAnchors[key] ~= nil then
          destroyId(game, game.ScreenAnchors[key])
          game.ScreenAnchors[key] = nil
        end
      end
    end
    if type(game.GetIds) == "function" then
      local okD, dimmerIds = pcall(game.GetIds, { Name = "TentIntroDimmer_01" })
      if okD and type(dimmerIds) == "table" then
        local dur = (task and task.cancelled) and 0 or 0.3
        call(game, "SetAlpha", { Ids = dimmerIds, Fraction = 0, Duration = dur })
      end
    end
    if task and type(task.fadedIds) == "table" and #task.fadedIds > 0 then
      call(game, "SetAlpha", { Ids = task.fadedIds, Fraction = 1, Duration = 0.3 })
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
    call(game, "AdjustColorGrading", { Name = "Off", Duration = 0.3 })
    call(game, "AdjustFullscreenBloom", { Name = "Off", Duration = 0.3 })
    call(game, "UnzeroMouseTether", "DeathPresentation")
    call(game, "RemoveInputBlock", { Name = "DeathWalkBlock" })
    call(game, "ToggleCombatControl", game.CombatControlsDefaults or COMBAT_KEYS, true, "DeathLoopStart")
    lockLocalMovement(game, false)
    call(game, "ShowCombatUI", nil, {})
    call(game, "FadeIn", { Duration = 0.3 })
  end
end

local function readInitialSpeed(g, heroId)
  if heroId and type(g.GetUnitDataValue) == "function" then
    local ok, sp = pcall(g.GetUnitDataValue, { Id = heroId, Property = "Speed" })
    if ok and type(sp) == "number" and sp > 0 then return sp end
  end
  return 540
end

local function playHubRespawn(g, cue, task)
  local _, heroId = currentHero(g)
  local initialSpeed = readInitialSpeed(g, heroId)
  task.cleanup = makeHubCleanup(g, heroId, initialSpeed)
  lockLocalMovement(g, true)
  local fnName = cue.op == "hub_post_credits" and "HubPostCreditsStartPresentation" or "StartDeathLoopPresentation"
  local retail = task.retailFn or g[fnName]
  if type(retail) == "function" then
    if cue.op == "hub_post_credits" then
      retail(g.CurrentRun, resolveHubPostCreditsArgs(g))
    else
      retail(g.CurrentRun)
    end
  else
    safeWait(g, task, 0.05, false)
  end
  abortIfCancelled(task)
  -- Restore local movement & camera cleanly after respawn presentation finishes.
  lockLocalMovement(g, false)
  if heroId then
    call(g, "SetUnitProperty", { Property = "Speed", Value = initialSpeed, DestinationId = heroId })
    call(g, "SetUnitProperty", { Property = "CollideWithObstacles", Value = true, DestinationId = heroId })
    call(g, "PanCamera", { Id = heroId, Duration = 0.8, FromCurrentLocation = true })
    call(g, "LockCamera", { Id = heroId, Duration = 0.8 })
  end
  call(g, "RemoveInputBlock", { Name = "DeathWalkBlock" })
  call(g, "UnzeroMouseTether", "DeathPresentation")
  call(g, "ToggleCombatControl", g.CombatControlsDefaults or COMBAT_KEYS, true, "DeathLoopStart")
  call(g, "ShowCombatUI", nil, {})
  call(g, "FadeIn", { Duration = 0.3 })
end

local function playBiomeMap(g, cue, task)
  local args = CutscenePlay.resolveBiomeMap(g, cue)
  if not args then error("biome_map args not found for " .. tostring(cue.key or cue.biomeStart), 0) end
  local _, heroId = currentHero(g)
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.GameState.BiomeMapRecord = type(g.GameState.BiomeMapRecord) == "table" and g.GameState.BiomeMapRecord or {}
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.SessionMapState.ShownMetaUpgradeCardIds = type(g.SessionMapState.ShownMetaUpgradeCardIds) == "table"
    and g.SessionMapState.ShownMetaUpgradeCardIds or {}
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}

  -- Save ShrineBountiesCompleted so BiomeMapPresentation never indexes nil prevRoom on a guest.
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local savedBounties = run and run.ShrineBountiesCompleted
  if run then run.ShrineBountiesCompleted = {} end

  task.cleanup = function(game)
    if run then run.ShrineBountiesCompleted = savedBounties end
    if type(game.ScreenAnchors) == "table" and game.ScreenAnchors.Transition ~= nil then
      destroyId(game, game.ScreenAnchors.Transition)
      game.ScreenAnchors.Transition = nil
    end
    if type(game.StopSpeech) == "function" then pcall(game.StopSpeech, { Duration = 0.1 }) end
    call(game, "RemoveInputBlock", { Name = "BiomeMapPresentation" })
    if heroId then
      call(game, "LockCamera", { Id = heroId, Duration = 0 })
      call(game, "AdjustZoom", { Fraction = 1.0, LerpTime = 0 })
    end
    call(game, "FadeIn", { Duration = 0.3 })
  end

  if type(g.BiomeMapPresentation) == "function" then
    g.BiomeMapPresentation({}, args, {})
  else
    safeWait(g, task, 0.05, false)
  end
  abortIfCancelled(task)
  -- Destroy biome map obstacles cleanly on completion (in case we remain in room).
  runCleanupOnce(g, task)
end

local function playRestoration(g, cue, task)
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  task.cleanup = function(game)
    if type(game.ScreenAnchors) == "table" and game.ScreenAnchors.Transition ~= nil then
      destroyId(game, game.ScreenAnchors.Transition)
      game.ScreenAnchors.Transition = nil
    end
    call(game, "AltAspectRatioFramesHide")
    call(game, "AdjustColorGrading", { Name = "Off", Duration = 0.35 })
    call(game, "AdjustFullscreenBloom", { Name = "Off", Duration = 0.35 })
    -- Retail DeathAreaRestorationPresentation switches camera clamps to the
    -- restored House of Hades immediately after the illustration finishes;
    -- without this the guest camera stays pinned in the ruined-throne clamps.
    local roomData = type(game.RoomData) == "table" and game.RoomData.I_DeathAreaRestored or nil
    local curRoom = type(game.CurrentRun) == "table" and type(game.CurrentRun.CurrentRoom) == "table"
      and game.CurrentRun.CurrentRoom or nil
    local clamps = (curRoom and curRoom.RestoredCameraClamps) or (roomData and roomData.RestoredCameraClamps)
    local soft = (curRoom and curRoom.SoftClamp) or (roomData and roomData.SoftClamp)
    if clamps then
      call(game, "SetCameraClamp", { Ids = clamps, SoftClamp = soft })
    end
    if type(game.GetIds) == "function" then
      local okH, dimmerIds = pcall(game.GetIds, { Names = { "HallwayDimmers01", "HallwayDimmers02" } })
      if okH and type(dimmerIds) == "table" and #dimmerIds > 0 then
        call(game, "SetAlpha", { Ids = dimmerIds, Fraction = 0.0, Duration = 0.35 })
      end
    end
    local _, heroId = currentHero(game)
    if heroId then
      call(game, "LockCamera", { Id = heroId, Duration = 0.5, Retarget = true })
    end
    call(game, "FadeIn", { Duration = 0.35 })
  end
  if type(g.DeathAreaRestorationIllustrationPresentation) == "function" then
    g.DeathAreaRestorationIllustrationPresentation()
  else
    safeWait(g, task, 0.05, true)
  end
  abortIfCancelled(task)
  runCleanupOnce(g, task)
end

local function playFlashbackMemory(g, cue, task)
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  g.AudioState = type(g.AudioState) == "table" and g.AudioState or {}
  task.cleanup = function(game)
    if type(game.ScreenAnchors) == "table" and game.ScreenAnchors.Transition ~= nil then
      destroyId(game, game.ScreenAnchors.Transition)
      game.ScreenAnchors.Transition = nil
    end
    if type(game.StopSpeech) == "function" then pcall(game.StopSpeech, { Duration = 0.2 }) end
    call(game, "AltAspectRatioFramesHide")
    call(game, "AdjustFullscreenBloom", { Name = "Off", Duration = 0.2 })
    call(game, "AdjustColorGrading", { Name = "Off", Duration = 0.2 })
    call(game, "RemoveInputBlock", { Name = "Flashback03MemoryPresentation" })
    call(game, "FadeIn", { Duration = 0.35 })
  end
  call(g, "AltAspectRatioFramesShow")
  if type(g.ShowMemorySequence) == "function" then
    g.ShowMemorySequence()
  else
    safeWait(g, task, 0.05, true)
  end
  abortIfCancelled(task)
  runCleanupOnce(g, task)
end

local function applyDreamMirrorVisuals(game)
  call(game, "SetAlpha", { Id = 746879, Fraction = 1.0 })
  if type(game.GetIds) == "function" then
    local okK, kiraIds = pcall(game.GetIds, { Name = "MirrorKiraIds" })
    if okK and type(kiraIds) == "table" and #kiraIds > 0 then
      call(game, "SetAlpha", { Ids = kiraIds, Fraction = 1.0 })
    end
  end
  call(game, "SetAnimation", { Name = "HouseMirror02", DestinationId = 390021 })
  call(game, "SetAlpha", { Id = 800279, Fraction = 1.0 })
end

local function playDreamBed(g, cue, task)
  local hero, heroId = currentHero(g)
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.GameState.TextLinesRecord = type(g.GameState.TextLinesRecord) == "table" and g.GameState.TextLinesRecord or {}
  g.MapState = type(g.MapState) == "table" and g.MapState or {}
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.SessionMapState.DarkSide = type(g.SessionMapState.DarkSide) == "table" and g.SessionMapState.DarkSide or {}
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  g.AudioState = type(g.AudioState) == "table" and g.AudioState or {}
  g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  g.CurrentRun.CurrentRoom = type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or {}

  local rec = g.GameState.TextLinesRecord
  local savedFirst = rec.ZagreusPastFirstMeeting
  local savedFamiliar = g.MapState.FamiliarUnit
  local savedInDream = g.CurrentRun.CurrentRoom.InDreamState
  local savedOutline = hero and hero.Outline
  local hasOutline = (hero and type(hero.Outline) == "table")
    or (type(g.HeroData) == "table" and type(g.HeroData.Outline) == "table")
  if hero and type(hero.Outline) ~= "table" and type(g.HeroData) == "table" and type(g.HeroData.Outline) == "table" then
    hero.Outline = g.HeroData.Outline
  end
  rec.ZagreusPastFirstMeeting = cue.firstPlay ~= true
  g.MapState.FamiliarUnit = nil

  local restored = false
  local function restoreGlobals()
    if restored then return end
    restored = true
    rec.ZagreusPastFirstMeeting = savedFirst
    g.MapState.FamiliarUnit = savedFamiliar
    g.CurrentRun.CurrentRoom.InDreamState = savedInDream
    if hero then hero.Outline = savedOutline end
  end

  task.cleanup = function(game, t)
    restoreGlobals()
    if type(game.killTaggedThreads) == "function" then
      pcall(game.killTaggedThreads, "NightmareScreenEffects")
    end
    if type(game.ScreenAnchors) == "table" then
      for _, key in ipairs({ "Transition", "FullscreenAlertFxAnchor" }) do
        if game.ScreenAnchors[key] ~= nil then
          destroyId(game, game.ScreenAnchors[key])
          game.ScreenAnchors[key] = nil
        end
      end
    end
    call(game, "AdjustRadialBlurDistance", { Fraction = 0.0, Duration = 0.2 })
    call(game, "AdjustRadialBlurStrength", { Fraction = 0.0, Duration = 0.2 })
    call(game, "AdjustFullscreenBloom", { Name = "Off", Duration = 0.2 })
    call(game, "AdjustColorGrading", { Name = "Off", Duration = 0.2 })
    applyDreamMirrorVisuals(game)
    if t and t.cancelled and heroId then
      call(game, "SetAnimation", { DestinationId = heroId, Name = "MelinoeIdle" })
    end
    call(game, "RemoveInputBlock", { Name = "MelUsedSystemObject" })
    call(game, "FadeIn", { Duration = 0.25 })
  end

  if type(g.DreamBedPresentation) == "function" then
    local hooks = {
      HideUseButton = false,
      UseableOff = false,
      UseableOn = false,
      PlayVoiceLines = false,
      Destroy = false,
      SwapSound = false,
      RequestSave = false,
      SaveCheckpoint = false,
      InvalidateCheckpoint = false,
      UnlockAchievement = false,
      SetRichPresence = false,
      SetConfigOption = UiHelper.safeSetConfigOption(g),
      SetAlpha = guardNilTarget,
      StopAnimation = guardNilTarget,
      SetAnimation = guardNilTarget,
    }
    if not hasOutline then hooks.SetPlayerDarkside = false end
    local ok, err = UiHelper.runScoped(g, hooks, function()
      g.DreamBedPresentation({ ObjectId = 310036 }, {}, hero)
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    safeWait(g, task, 0.05, false)
  end
  abortIfCancelled(task)
  runCleanupOnce(g, task)
end

local function playTimeMirror(g, cue, task)
  local hero, heroId = currentHero(g)
  local initialSpeed = readInitialSpeed(g, heroId)
  task.ownsHeroMove = true
  g.MapState = type(g.MapState) == "table" and g.MapState or {}
  g.MapState.RoomRequiredObjects = type(g.MapState.RoomRequiredObjects) == "table" and g.MapState.RoomRequiredObjects or {}
  g.AudioState = type(g.AudioState) == "table" and g.AudioState or {}
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}

  task.cleanup = function(game, t)
    if type(game.killWaitUntilThreads) == "function" then
      pcall(game.killWaitUntilThreads, "WithinDistance800300")
      pcall(game.killWaitUntilThreads, "WithinDistance772205")
    end
    local _, hid = currentHero(game)
    hid = hid or heroId
    if hid then
      for _, anim in ipairs({ "MelHPostBossHandFxLeft", "MelHPostBossHandFxRight", "MelHPostBossHandFxLeftB", "MelHPostBossHandFxRightB" }) do
        call(game, "StopAnimation", { Name = anim, DestinationId = hid })
      end
      call(game, "Stop", { Id = hid })
      call(game, "SetAlpha", { Id = hid, Fraction = 1.0, Duration = 0.0 })
      call(game, "SetUnitProperty", { Property = "Speed", Value = initialSpeed, DestinationId = hid })
      call(game, "SetUnitProperty", { Property = "CollideWithObstacles", Value = true, DestinationId = hid })
      call(game, "SetUnitProperty", { Property = "CollideWithUnits", Value = true, DestinationId = hid })
      call(game, "LockCamera", { Id = hid, Duration = 0.35, Retarget = true })
    end
    if t and t.cancelled then
      if type(game.GetIds) == "function" then
        local okM, colIds = pcall(game.GetIds, { Name = "MirrorCollision" })
        if okM and type(colIds) == "table" and #colIds > 0 then
          call(game, "Destroy", { Ids = colIds })
        end
      end
      call(game, "SetAnimation", { Name = "HouseMirrorInert", DestinationId = 390021 })
      call(game, "CreateAnimation", { Name = "ZagMirrorPortalLoop", DestinationId = 390021, OffsetZ = 0 })
    end
    call(game, "AdjustRadialBlurDistance", { Fraction = 0.0, Duration = 0.2 })
    call(game, "AdjustRadialBlurStrength", { Fraction = 0.0, Duration = 0.2 })
    call(game, "AdjustFullscreenBloom", { Name = "Off", Duration = 0.2 })
    call(game, "AdjustColorGrading", { Name = "Off", Duration = 0.2 })
    call(game, "RemoveInputBlock", { Name = "MelUsedSystemObject" })
    call(game, "RemoveInputBlock", { Name = "MoveHeroToRoomPosition" })
    call(game, "FadeIn", { Duration = 0.25 })
  end

  if type(g.TimeMirrorPresentation) == "function" then
    local ok, err = UiHelper.runScoped(g, {
      HideUseButton = false,
      UseableOff = false,
      PlayVoiceLines = false,
      SecretMusicPlayer = false,
      RequestSave = false,
      SaveCheckpoint = false,
      InvalidateCheckpoint = false,
      UnlockAchievement = false,
      SetRichPresence = false,
      SetConfigOption = UiHelper.safeSetConfigOption(g),
      SetAlpha = guardNilTarget,
      StopAnimation = guardNilTarget,
      SetAnimation = guardNilTarget,
    }, function()
      g.TimeMirrorPresentation({ ObjectId = 741588, RewardPreviewIconIds = {} }, {}, hero)
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    safeWait(g, task, 0.05, false)
  end
  abortIfCancelled(task)
  runCleanupOnce(g, task)
end

local function playHadesSpear(g, cue, task)
  local hero, heroId = currentHero(g)
  task.cleanup = function(game, t)
    call(game, "SetAlpha", { Id = 800279, Fraction = 0.0, Duration = 0.2 })
    if t and t.cancelled and heroId then
      call(game, "SetAnimation", { DestinationId = heroId, Name = "MelinoeIdle" })
    end
    call(game, "RemoveInputBlock", { Name = "UseHadesSpearPresentation" })
  end

  if type(g.UseHadesSpearPresentation) == "function" then
    local ok, err = UiHelper.runScoped(g, {
      UseableOff = false,
      PlayVoiceLines = false,
      AddResource = false,
      CheckSeedStatus = false,
      RequestSave = false,
      SaveCheckpoint = false,
      InvalidateCheckpoint = false,
      UnlockAchievement = false,
      SetRichPresence = false,
      SetConfigOption = UiHelper.safeSetConfigOption(g),
    }, function()
      g.UseHadesSpearPresentation({ ObjectId = 800279 }, {}, hero)
    end)
    if not ok then
      if err == CANCEL_SENTINEL or err == UiHelper.CANCEL_SENTINEL then error(CANCEL_SENTINEL, 0) end
      error(err, 0)
    end
  else
    safeWait(g, task, 0.05, false)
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
  dream_bed = playDreamBed,
  time_mirror = playTimeMirror,
  hades_spear = playHadesSpear,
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

-- Cancels any running cutscene playback and cleans up all visuals/audio/locks.
function CutscenePlay.cancel(st, g, reason)
  if not st then return false end
  local did = false
  if st.pendingCleanup then
    runCleanupOnce(g, st.pendingCleanup)
    st.pendingCleanup = nil
    did = true
  end
  local task = st.active
  if task then
    did = true
    task.cancelled = true
    if type(g) == "table" then
      if task.tag and type(g.killTaggedThreads) == "function" then pcall(g.killTaggedThreads, task.tag) end
      if isHubOp(task.op) and type(g.killWaitUntilThreads) == "function" then pcall(g.killWaitUntilThreads, "MelAwake") end
    end
    unregisterTask(st, task)
    runCleanupOnce(g, task)
    st.cancelled = (st.cancelled or 0) + 1
    if reason == "skipped" then
      st.state = "skipped"
      if task.id ~= nil then recordHandled(st, task.id, "skipped") end
    else
      st.state = "idle"
      st.cutId = nil
      st.op = nil
    end
  elseif reason == "reset" or reason == "released" or reason == "room_change" then
    st.state = "idle"
    st.cutId = nil
    st.op = nil
  end
  if reason == "reset" then
    st.handled, st.handledOrder, st.hubPlayedLoads = {}, {}, {}
  end
  return did
end

local function finishTask(st, g, task, ok, err, sendCutscene)
  unregisterTask(st, task)
  if task.cancelled or err == CANCEL_SENTINEL then
    runCleanupOnce(g, task)
    return
  end
  if isHubOp(task.op) and task.localLoad ~= nil then
    st.hubPlayedLoads = st.hubPlayedLoads or {}
    st.hubPlayedLoads[task.localLoad] = task.op
  end
  if ok then
    if task.keepAfterDone then
      -- Keep black backdrop until barrier releases or room changes; destroy transient fx.
      st.pendingCleanup = task
    else
      runCleanupOnce(g, task)
    end
    st.completed = (st.completed or 0) + 1
    st.state = "done"
    if task.id ~= nil then
      recordHandled(st, task.id, "done")
      local report = task.sendCutscene or sendCutscene
      if type(report) == "function" then pcall(report, task.id, "done") end
    end
  else
    runCleanupOnce(g, task)
    st.errors = (st.errors or 0) + 1
    st.lastError = tostring(err):gsub("%c", " "):sub(1, 160)
    st.state = "error"
    if task.id ~= nil then
      recordHandled(st, task.id, "error")
      -- Never wedge the team on a guest replay error: report done after cleanup.
      local report = task.sendCutscene or sendCutscene
      if type(report) == "function" then pcall(report, task.id, "done") end
    end
  end
end

local function startCue(st, g, cut, sendCutscene)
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
    op = cue.op,
    tag = "H2TCutscenePlay#" .. gen,
    childTag = "H2TCutscenePlayChild#" .. gen,
    cancelled = false,
    ownedIds = {},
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
    if co then st.tasks[co] = task end
    local ok, err = pcall(player, g, cue, task)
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
  if st.active and st.active.op == op then
    -- Already running via CutscenePlay (avoid re-entrant double-play).
    return nextFn(...)
  end
  if localLoad ~= nil and st.hubPlayedLoads and st.hubPlayedLoads[localLoad] == op then
    return nil
  end
  if st.pendingCleanup then
    runCleanupOnce(g, st.pendingCleanup)
    st.pendingCleanup = nil
  end
  st.gen = (st.gen or 0) + 1
  local gen = st.gen
  local _, heroId = currentHero(g)
  local initialSpeed = readInitialSpeed(g, heroId)
  local task = {
    id = st.pendingHubCutId,
    op = op,
    source = "retail_hub",
    tag = "H2TCutscenePlay#" .. gen,
    childTag = "H2TCutscenePlayChild#" .. gen,
    cancelled = false,
    ownedIds = {},
    soundIds = {},
    localLoad = localLoad,
    sendCutscene = st.sendCutscene,
    cleanup = makeHubCleanup(g, heroId, initialSpeed),
  }
  st.active = task
  st.cutId = task.id
  st.op = op
  st.lastOp = op
  st.state = "playing"
  st.played = (st.played or 0) + 1
  st.tasks = st.tasks or setmetatable({}, { __mode = "k" })
  local co = coroutine.running()
  if co then st.tasks[co] = task end
  lockLocalMovement(g, true)
  local results = table.pack(pcall(nextFn, ...))
  lockLocalMovement(g, false)
  if results[1] then
    finishTask(st, g, task, true, nil, st.sendCutscene)
    return table.unpack(results, 2, results.n)
  else
    finishTask(st, g, task, false, results[2], st.sendCutscene)
    if task.cancelled or results[2] == CANCEL_SENTINEL or (isHubOp(op) and g.CurrentHubRoom == nil) then return nil end
    error(results[2], 0)
  end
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
      local child = function(...)
        local co = coroutine.running()
        if co then st.tasks[co] = t end
        local ok, err = pcall(fn, ...)
        if co and st.tasks[co] == t then st.tasks[co] = nil end
        if not ok and err ~= CANCEL_SENTINEL then error(err, 0) end
      end
      return nextFn(child, ...)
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

  -- Room instance changed -> clean up any non-hub playback / backdrop.
  if st.inst ~= nil and inst ~= nil and st.inst ~= inst then
    if not (st.active and st.active.source == "retail_hub") then
      CutscenePlay.cancel(st, g, "room_change")
    end
  end
  st.inst = inst

  if not cut then
    st.pendingHubCutId = nil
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
    if st.active and (st.active.id == cut.id or st.active.id == nil) then
      CutscenePlay.cancel(st, g, mine)
    end
    if mine == "skipped" and st.pendingCleanup then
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
    st.pendingHubCutId = cut.id
    if opts.loading or opts.hubMode ~= "local" then return end
    local hub = type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom or nil
    local _, heroId = currentHero(g)
    if not hub or hub.Name ~= "Hub_Main" or not heroId then return end
    -- If retail StartDeathLoop already launched this hub presentation, bind cut.id.
    if st.active and st.active.op == cue.op then
      st.active.id = cut.id
      st.cutId = cut.id
      return
    end
    local localLoad = currentMapLoad(g)
    if localLoad ~= nil and st.hubPlayedLoads and st.hubPlayedLoads[localLoad] == cue.op then
      if st.handled[cut.id] == nil then
        recordHandled(st, cut.id, "done")
        st.cutId, st.op, st.state = cut.id, cue.op, "done"
        if type(sendCutscene) == "function" then pcall(sendCutscene, cut.id, "done") end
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

  startCue(st, g, cut, sendCutscene)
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
end

return CutscenePlay
