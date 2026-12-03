-- Guest local native replay for room entrance presentations
-- (StartRoomPresentation / RoomEntrance*) and biome/info banners
-- (DisplayBiomeLocationBanner / DisplayInfoBanner) (D098 + D040).
--
-- Design invariants:
--   - Never blocks D036 roomReady (runs asynchronously in g.thread after
--     Gate.startRoom completes and the local map aligns).
--   - Deduplicates room intros by room.inst (each room instance plays at most
--     once; never replays on reconnect or hot reload) and banners by bnr.id.
--   - Coordinates with D095 CutscenePlay: defers starting while a full-screen
--     cutscene is active, and yields immediately if one starts.
--   - Coordinates with hack/camera.lua and client/own_seat.lua: holds camera
--     only during the active entrance pan/zoom and releases on completion,
--     cancellation, room change, or free hero movement.
--   - Zero D040 side effects: no gameplay weapon fires (e.g. WeaponBlink), no
--     duplicate PlayVoiceLines (handled by speechSync), no AddInputBlock
--     deadlocks, all temporary visual anchors tagged H2TView = true and
--     destroyed on exit/cancel, hero alpha=1 / Z=0 / FadeIn / zoom always
--     restored cleanly.

local RoomIntro = {
  UI_BLOCK = "H2TRoomIntro",
  MAX_HISTORY = 128,
  MOVE_RELEASE_SQ = 64, -- 8 units of free local hero motion releases camera hold
}

local CANCEL_SENTINEL = {}

local function finite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function call(g, name, ...)
  local fn = type(g) == "table" and g[name]
  if type(fn) ~= "function" then return false, "no " .. tostring(name) end
  return pcall(fn, ...)
end

local function exists(g, id)
  if type(id) ~= "number" or id <= 0 then return false end
  if type(g.IdExists) ~= "function" then return true end
  local ok, res = pcall(g.IdExists, { Id = id })
  return ok and res == true
end

local function validTarget(g, id)
  return exists(g, id) and id or nil
end

local function currentHero(g, heroId)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local hero = run and type(run.Hero) == "table" and run.Hero or nil
  local id = (type(heroId) == "number" and heroId > 0) and heroId
    or (hero and type(hero.ObjectId) == "number" and hero.ObjectId > 0 and hero.ObjectId) or nil
  return hero, id
end

local function roomZoom(g, roomName)
  local data = type(g) == "table" and type(g.RoomData) == "table" and roomName and g.RoomData[roomName] or nil
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local cur = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
  local z = (cur and cur.Name == roomName and cur.ZoomFraction) or (type(data) == "table" and data.ZoomFraction) or 1.0
  return finite(z) and z > 0 and z or 1.0
end

local function heroLocation(g, id)
  if type(id) ~= "number" or type(g.GetLocation) ~= "function" then return nil end
  local ok, p = pcall(g.GetLocation, { Id = id })
  if ok and type(p) == "table" and finite(p.X) and finite(p.Y) then return p.X, p.Y end
end

local function recordHistory(map, order, key, val)
  if map[key] == nil then
    order[#order + 1] = key
    while #order > RoomIntro.MAX_HISTORY do
      local old = table.remove(order, 1)
      map[old] = nil
    end
  end
  map[key] = val
end

local function ensureState(st)
  st.playedInsts = st.playedInsts or {}
  st.playedOrder = st.playedOrder or {}
  st.seenBanners = st.seenBanners or {}
  st.seenBannerOrder = st.seenBannerOrder or {}
  st.bannerTags = st.bannerTags or {}
  st.gen = st.gen or 0
  st.played = st.played or 0
  st.banners = st.banners or 0
  st.errors = st.errors or 0
  return st
end

function RoomIntro.new()
  return {
    inst = nil,
    gen = 0,
    active = nil,
    playedInsts = {},
    playedOrder = {},
    seenBanners = {},
    seenBannerOrder = {},
    bannerTags = {},
    pendingBanner = nil,
    played = 0,
    banners = 0,
    lastFn = nil,
    lastBanner = nil,
    errors = 0,
    lastError = nil,
  }
end

function RoomIntro.isActive(st)
  return st ~= nil and st.active ~= nil and not st.active.cancelled
end

-- Camera hold for CameraWindow.guest while a room entrance pan/zoom runs.
function RoomIntro.camera(st)
  if RoomIntro.isActive(st) then
    return { hold = "roomIntro:" .. tostring(st.active.fn or "intro") }
  end
  return nil
end

local function abortIfCancelled(task)
  if task and task.cancelled then error(CANCEL_SENTINEL, 0) end
end

local function safeWait(g, task, dur)
  abortIfCancelled(task)
  if not finite(dur) or dur <= 0 then return end
  if type(g.wait) == "function" then
    g.wait(dur, task and task.tag or nil)
  end
  abortIfCancelled(task)
end

local function trackId(task, id)
  if not task then return end
  if type(id) == "number" and id > 0 then
    task.ownedIds[#task.ownedIds + 1] = id
  end
end

local function trackSound(task, id)
  if not task or type(id) ~= "number" or id <= 0 then return end
  task.soundIds[#task.soundIds + 1] = id
end

local function playSfx(g, task, name, id)
  if type(name) ~= "string" then return nil end
  local ok, sid = call(g, "PlaySound", { Name = name, Id = id })
  if ok then trackSound(task, sid); return sid end
end

local function spawnVisualAnchor(g, task, args)
  local copy = { H2TView = true }
  for k, v in pairs(args or {}) do copy[k] = v end
  local ok, id = call(g, "SpawnObstacle", copy)
  if ok and type(id) == "number" and id > 0 then
    trackId(task, id)
    return id
  end
end

local function destroyTracked(g, task, id)
  if type(id) ~= "number" or id <= 0 then return end
  if exists(g, id) then
    call(g, "Destroy", { Id = id })
  end
  if task and task.ownedIds then
    for i = #task.ownedIds, 1, -1 do
      if task.ownedIds[i] == id then table.remove(task.ownedIds, i) end
    end
  end
end

local function fadeGhostWalls(g)
  local ok, ids = call(g, "GetIdsByType", { Names = { "H_GhostWall", "H_GhostWall_Sparse" } })
  if ok and type(ids) == "table" and #ids > 0 then
    call(g, "SetAlpha", { Ids = ids, Fraction = 0, Duration = 0 })
  end
end

local function playWipe(g, task, wipeName)
  if type(g.FullScreenFadeInAnimation) == "function" then
    pcall(g.FullScreenFadeInAnimation, wipeName)
    task.touchedColorGrade = true
    task.touchedBloom = true
  end
end

local function hideUi(g, task)
  if task.hidCombatUi then return end
  task.hidCombatUi = true
  call(g, "HideCombatUI", RoomIntro.UI_BLOCK)
end

local function showUi(g, task)
  if not task.hidCombatUi then return end
  task.hidCombatUi = false
  call(g, "ShowCombatUI", RoomIntro.UI_BLOCK)
  call(g, "UnblockCombatUI", RoomIntro.UI_BLOCK)
end

local function groundHeroZ(g, heroId)
  if not heroId or not exists(g, heroId) then return end
  if type(g.GetZLocation) == "function" then
    local ok, z = pcall(g.GetZLocation, { Id = heroId })
    if ok and finite(z) and math.abs(z) > 0.5 then
      call(g, "AdjustZLocation", { Id = heroId, Distance = -z, Duration = 0.0 })
    end
  else
    call(g, "AdjustZLocation", { Id = heroId, Distance = 0, Duration = 0.0 })
  end
end

local function cleanupTask(g, task, cancelled)
  if not task or task.cleaned then return end
  task.cleaned = true
  if task.tag and type(g.killTaggedThreads) == "function" then
    pcall(g.killTaggedThreads, task.tag)
  end
  if cancelled and type(g.StopSound) == "function" then
    for _, sid in ipairs(task.soundIds or {}) do
      pcall(g.StopSound, { Id = sid, Duration = 0.1 })
    end
  end
  task.soundIds = {}
  for _, id in ipairs(task.ownedIds or {}) do
    if exists(g, id) then call(g, "Destroy", { Id = id }) end
  end
  task.ownedIds = {}

  local hero, heroId = currentHero(g, task.heroId)
  if heroId and exists(g, heroId) then
    call(g, "SetAlpha", { Id = heroId, Fraction = 1.0, Duration = cancelled and 0.0 or 0.15 })
    if hero and type(hero.AttachedLightId) == "number" and exists(g, hero.AttachedLightId) then
      call(g, "SetAlpha", { Id = hero.AttachedLightId, Fraction = 1.0, Duration = cancelled and 0.0 or 0.15 })
    end
    if task.raisedZ then
      groundHeroZ(g, heroId)
      task.raisedZ = false
    end
  end
  if task.touchedColorGrade then
    call(g, "AdjustColorGrading", { Name = "Off", Duration = cancelled and 0.1 or 0.25 })
    task.touchedColorGrade = false
  end
  if task.touchedBloom then
    call(g, "AdjustFullscreenBloom", { Name = "Off", Duration = cancelled and 0.1 or 0.25 })
    task.touchedBloom = false
  end
  if task.touchedRadialBlur then
    call(g, "AdjustRadialBlurDistance", { Fraction = 0, Duration = 0.15 })
    call(g, "AdjustRadialBlurStrength", { Fraction = 0, Duration = 0.15 })
    task.touchedRadialBlur = false
  end
  if cancelled or task.fadedOut then
    call(g, "FadeIn", { Duration = 0.1 })
    task.fadedOut = false
  end
  if cancelled and task.zoomEnd then
    call(g, "AdjustZoom", { Fraction = task.zoomEnd, LerpTime = 0.2 })
  end
  showUi(g, task)
end

local function finishTask(st, g, task, ok, err)
  cleanupTask(g, task, not ok or task.cancelled)
  if st.active == task then st.active = nil end
  if not ok and err ~= CANCEL_SENTINEL then
    st.errors = (st.errors or 0) + 1
    st.lastError = tostring(err):gsub("%c", " "):sub(1, 120)
  end
end

local function clearBanners(st, g)
  st.pendingBanner = nil
  if type(g) == "table" then
    if type(g.killTaggedThreads) == "function" then
      for _, tag in ipairs(st.bannerTags or {}) do
        pcall(g.killTaggedThreads, tag)
      end
    end
    if type(g.SessionMapState) == "table" and g.SessionMapState.ShowingInfoBanner then
      g.SessionMapState.ShowingInfoBanner = false
    end
  end
  st.bannerTags = {}
end

function RoomIntro.cancel(st, g, reason)
  if not st then return false end
  local task = st.active
  if reason == "room_change" or reason == "reset" or reason == "hub_local" then
    clearBanners(st, g)
  end
  if not task then return false end
  task.cancelled = true
  task.cancelReason = reason
  cleanupTask(g, task, true)
  if st.active == task then st.active = nil end
  return true
end

-- Resolves which entrance family plays a given stock EntranceFunctionName.
local FAMILY_MAP = {
  RoomEntranceMaterialize = "materialize",
  RoomEntranceBountyStart = "bounty",
  RoomEntranceDreamBiomeStart = "bounty",
  RoomEntranceDrop = "drop",
  RoomEntrancePortal = "portal",
  RoomEntrancePortalFields = "portal_fields",
  EnterBiomeGRoomPresentation = "drop_biome_g",
  RoomEntranceBossBiomeG = "drop_biome_g",
  RoomEntranceBoss02BiomeG = "drop_biome_g",
  RoomEntranceCBossPresentation = "drop",
  OlympusSkyEntrancePresentation = "drop_sky",
  QIntroEntrancePresentation = "drop_sky",
  RoomEntranceBoss = "boss",
  RoomEntranceBossFields = "boss_fields",
  RoomEntranceBossShips = "boss",
  RoomEntranceBossPrometheus = "boss",
  RoomEntranceBossTwins = "boss",
  RoomEntranceChronos = "boss",
  RoomEntranceTyphonHead = "boss",
  RoomEntranceTyphonHeadEM = "boss",
  RoomEntranceCrawlerMiniBoss = "boss",
  RoomEntranceCharybdis = "boss",
  ShipsRoomEntrancePresentation = "ships",
  FieldsRoomEntrancePresentation = "fields_standard",
  RoomEntranceStandard = "standard",
  FastEnterPresentation = "fast",
  AnomalyEntrancePresentation = "standard",
  EntranceFromAnomalyPresentation = "standard",
  RoomEntranceIPostBoss = "standard",
  RoomEntranceEndCredits = "skip",
  RoomEntranceIChronosFlashback = "skip",
}

function RoomIntro.familyFor(fn)
  return FAMILY_MAP[fn] or "standard"
end

-- Family 1: RoomEntranceMaterialize (F_Opening01/02/03 — Erebus magic circle).
local function playMaterialize(g, task, intro, roomName)
  local hero, heroId = currentHero(g, task.heroId)
  if not heroId then return end
  local camStart = validTarget(g, intro.camStart)
  local camEnd = validTarget(g, intro.camEnd) or heroId
  local zoomStart = intro.zoomStart or 0.65
  local zoomEnd = task.zoomEnd or 0.75

  hideUi(g, task)
  task.fadedOut = true
  call(g, "FadeOut", { Color = g.Color and g.Color.Black or { 0, 0, 0, 1 }, Duration = 0 })
  playSfx(g, task, "/Leftovers/World Sounds/MapZoomInShortHigh")

  call(g, "SetAlpha", { Id = heroId, Fraction = 0, Duration = 0 })
  call(g, "SetAnimation", { DestinationId = heroId, Name = "MelinoeDeathReEnter" })
  if hero and type(hero.AttachedLightId) == "number" and exists(g, hero.AttachedLightId) then
    call(g, "SetAlpha", { Id = hero.AttachedLightId, Fraction = 0, Duration = 0 })
  end
  call(g, "SetGoalAngle", { Id = heroId, Angle = intro.heroAngle or 270, CompleteAngle = true })

  if camStart then
    call(g, "LockCamera", { Id = camStart, Duration = 0 })
  else
    call(g, "LockCamera", { Id = camEnd, Duration = 0 })
  end
  call(g, "AdjustZoom", { Fraction = zoomStart, LerpTime = 0.02 })
  call(g, "PanCamera", { Id = camEnd, Duration = 6.0, OffsetY = -60 })
  safeWait(g, task, 0.02)

  call(g, "AdjustZoom", { Fraction = zoomEnd, LerpTime = 8.0 })
  call(g, "PanCamera", { Id = camEnd, Duration = 6.0, EaseIn = 0, Retarget = true })
  safeWait(g, task, 0.1)

  task.fadedOut = false
  call(g, "FadeIn", { Duration = 1.0 })
  playWipe(g, task, intro.wipe)
  safeWait(g, task, 2.0)

  local anchor = spawnVisualAnchor(g, task, { Name = "InvisibleTarget", DestinationId = camEnd })
  local fxId = anchor or heroId
  playSfx(g, task, "/SFX/Player Sounds/IrisDeathMagic2")
  call(g, "CreateAnimation", { Name = "BoonDropFrontFlare", DestinationId = fxId, Group = "FX_Standing_Add" })
  call(g, "CreateAnimation", { Name = "DeathSequenceFxBack", DestinationId = fxId, Group = "Combat_UI_World_Add" })
  call(g, "CreateAnimation", { Name = "DeathSequenceFxFront", DestinationId = fxId, Group = "Combat_Menu_TraitTray_Overlay_Additive" })
  playSfx(g, task, "/Leftovers/Menu Sounds/TextReveal2")
  call(g, "ShakeScreen", { Angle = 90, Distance = 6, Speed = 300, FalloffSpeed = 300, Duration = 0.5 })
  safeWait(g, task, 0.8)

  -- No FireWeaponFromUnit("WeaponBlink") (D040 zero gameplay side effects):
  -- restore hero visibility smoothly and destroy the temporary magic anchor.
  call(g, "SetAlpha", { Id = heroId, Fraction = 1.0, Duration = 0.3 })
  if hero and type(hero.AttachedLightId) == "number" and exists(g, hero.AttachedLightId) then
    call(g, "SetAlpha", { Id = hero.AttachedLightId, Fraction = 1.0, Duration = 0.3 })
  end
  call(g, "SetAnimation", { DestinationId = heroId, Name = "MelinoeIdle" })
  if anchor then destroyTracked(g, task, anchor) end
  safeWait(g, task, 0.35)
  showUi(g, task)
end

-- Family 2: RoomEntranceDrop / RoomEntrancePortal / EnterBiomeGRoomPresentation / Sky drop.
local function playDrop(g, task, intro, family)
  local _, heroId = currentHero(g, task.heroId)
  if not heroId then return end
  local isBiomeG = family == "drop_biome_g"
  local isSky = family == "drop_sky"
  if family == "portal_fields" then fadeGhostWalls(g) end

  local dropDest = validTarget(g, intro.heroEnd) or heroId
  local zoomEnd = task.zoomEnd or 1.0

  if isBiomeG or isSky then
    call(g, "AdjustFullscreenBloom", { Name = "NewType09" })
    task.touchedBloom = true
  end

  local dropShadow = spawnVisualAnchor(g, task, {
    Name = "DrownedChambersEntranceShadowFade",
    DestinationId = dropDest,
    OffsetY = -12,
    OffsetX = 0,
  })
  if dropShadow then
    call(g, "SetAlpha", { Id = dropShadow, Fraction = 0.2, Duration = 0.01 })
    call(g, "SetScale", { Id = dropShadow, Fraction = isBiomeG and 0.05 or 0.02, Duration = 0.01 })
  end
  if intro.sfx then playSfx(g, task, intro.sfx, heroId) end
  safeWait(g, task, 0.03)

  if dropShadow then
    call(g, "SetAlpha", { Id = dropShadow, Fraction = 0.80, Duration = 0.8 })
    call(g, "SetScale", { Id = dropShadow, Fraction = isBiomeG and 0.20 or 0.10, Duration = 0.8 })
  end

  if intro.heroEnd and exists(g, intro.heroEnd) then
    call(g, "AngleTowardTarget", { Id = heroId, DestinationId = intro.heroEnd })
    call(g, "Teleport", { Id = heroId, DestinationId = intro.heroEnd })
  end
  call(g, "LockCamera", { Id = heroId, Duration = 0, OffsetY = -150 })
  call(g, "AdjustZLocation", { Id = heroId, Distance = isSky and 900 or 1800, Duration = 0.0 })
  task.raisedZ = true
  call(g, "PanCamera", { Id = heroId, Duration = 1.2, EaseIn = 0, Retarget = true })
  if intro.zoomStart then
    call(g, "FocusCamera", { Fraction = intro.zoomStart, Duration = 0.01 })
  elseif isSky then
    call(g, "AdjustZoom", { Fraction = 0.5, LerpTime = 0.0 })
  end
  safeWait(g, task, 0.03)

  if intro.zoomStart then
    call(g, "FocusCamera", { Fraction = zoomEnd, Duration = intro.zoomDur or 1.2, ZoomType = "Ease" })
  elseif isSky then
    call(g, "AdjustZoom", { Fraction = zoomEnd, LerpTime = 1.5 })
  end

  call(g, "ApplyUpwardForce", { Id = heroId, Speed = -100 })
  call(g, "FadeIn", { Duration = 0.0 })
  playWipe(g, task, intro.wipe or "RoomTransitionOut_Down")
  call(g, "SetAnimation", { Name = "Melinoe_Drop_Exit_End", DestinationId = heroId })
  safeWait(g, task, 0.3)

  call(g, "SetAlpha", { Id = heroId, Fraction = 1.0, Duration = 0.5 })
  if task.touchedBloom then
    call(g, "AdjustFullscreenBloom", { Name = "Off", Duration = 1.0 })
    task.touchedBloom = false
  end
  safeWait(g, task, 0.36)

  groundHeroZ(g, heroId)
  task.raisedZ = false
  local landAnim = intro.landAnim or (isSky and "Melinoe_HeroLanding" or "Melinoe_Drop_Entrance_Fire")
  call(g, "SetAnimation", { Name = landAnim, DestinationId = heroId })
  if dropShadow then call(g, "SetAlpha", { Id = dropShadow, Fraction = 0, Duration = 0.03 }) end
  call(g, "ShakeScreen", { Speed = 150, Distance = 6, Duration = 0.15, FalloffSpeed = 500, Angle = 90 })
  if isBiomeG then
    call(g, "CreateAnimation", { Name = "MelEntranceSplash", DestinationId = heroId })
  else
    playSfx(g, task, isSky and "/SFX/OlympusJumpSlam" or "/Leftovers/SFX/BallLand", heroId)
    if not isSky then playSfx(g, task, "/Leftovers/SFX/FootstepsWheatHeavy2", heroId) end
    call(g, "CreateAnimation", { Name = "DustPuffBNoDecal", DestinationId = heroId })
  end
  if dropShadow then destroyTracked(g, task, dropShadow) end
  safeWait(g, task, 0.15)
end

-- Family 3: RoomEntranceBoss (and Fields / Ships / Prometheus / Chronos / Typhon).
local function playBoss(g, task, intro, family)
  local _, heroId = currentHero(g, task.heroId)
  if not heroId then return end
  if family == "boss_fields" then fadeGhostWalls(g) end

  hideUi(g, task)
  local camEnd = validTarget(g, intro.camEnd)
  local dur = math.min(intro.dur or 1.2, 2.5)
  local panDur = math.min(intro.panDur or dur, 2.5)
  safeWait(g, task, 0.03)

  call(g, "FadeIn", { Duration = 0.0 })
  playWipe(g, task, intro.wipe)
  if intro.sfx then playSfx(g, task, intro.sfx, heroId) end
  if camEnd and panDur > 0 then
    call(g, "PanCamera", { Id = camEnd, Duration = panDur })
  end
  safeWait(g, task, math.max(0.25, dur))

  if intro.bossSfx then playSfx(g, task, intro.bossSfx) end
  if intro.bossDelay and intro.bossDelay > 0 then
    safeWait(g, task, math.min(intro.bossDelay, 2.0))
  end
  if intro.bossShake then
    local shakeDur = math.min(intro.bossShakeDur or 1.0, 1.5)
    task.touchedRadialBlur = true
    call(g, "AdjustRadialBlurDistance", { Fraction = 1.5, Duration = 0.2 })
    call(g, "AdjustRadialBlurStrength", { Fraction = 1.5, Duration = 0.2 })
    call(g, "ShakeScreen", { Speed = 500, Distance = 5, FalloffSpeed = 2000, Duration = shakeDur })
    safeWait(g, task, shakeDur)
    call(g, "AdjustRadialBlurDistance", { Fraction = 0, Duration = 0.2 })
    call(g, "AdjustRadialBlurStrength", { Fraction = 0, Duration = 0.2 })
    task.touchedRadialBlur = false
  end
  showUi(g, task)
end

-- Family 4: RoomEntranceBountyStart / RoomEntranceDreamBiomeStart.
local function playBounty(g, task, intro)
  local _, heroId = currentHero(g, task.heroId)
  if not heroId then return end
  local zoomEnd = task.zoomEnd or 1.0
  local isDream = intro.dream == true or intro.fn == "RoomEntranceDreamBiomeStart"

  task.touchedColorGrade = true
  task.touchedBloom = true
  call(g, "AdjustColorGrading", { Name = "Team03", Duration = 0.01 })
  call(g, "AdjustFullscreenBloom", { Name = isDream and "Dream" or "GoldBloom", Duration = 0.01 })
  call(g, "PanCamera", { Id = heroId, OffsetY = -50, Duration = 0.01, Retarget = true, EaseIn = 0, EaseOut = 0.1 })
  call(g, "FocusCamera", { Fraction = zoomEnd * 0.92, Duration = 0.01 })
  if intro.heroAngle then
    call(g, "SetGoalAngle", { Id = heroId, Angle = intro.heroAngle, CompleteAngle = true })
  end
  if intro.heroEnd and exists(g, intro.heroEnd) then
    call(g, "Teleport", { Id = heroId, DestinationId = intro.heroEnd })
  end
  call(g, "SetAnimation", {
    Name = isDream and "Melinoe_DreamTeleport_FireLoop" or "MelinoeCrossCastAnticReverse",
    DestinationId = heroId,
    PlaySpeed = 0.15,
  })
  call(g, "CreateAnimation", { Name = "SorcerySummonPresentationFx", DestinationId = heroId })
  call(g, "CreateAnimation", { Name = "ThanatosTeleport", DestinationId = heroId, Scale = 0.5 })
  safeWait(g, task, 0.03)

  local dur = 1.7
  call(g, "FadeIn", { Duration = 0.3 })
  playWipe(g, task, intro.wipe)
  playSfx(g, task, "/SFX/Menu Sounds/ChaosRoomEnterExit")
  call(g, "CreateAnimation", { Name = "SorceryLeapRiseStreaks", DestinationId = heroId })
  call(g, "CreateAnimation", { Name = "SorceryLeapFlightStreakEmitter", DestinationId = heroId })
  call(g, "CreateAnimation", { Name = "SorceryLeapFlightStreakEmitterBright", DestinationId = heroId })
  call(g, "CreateAnimation", { Name = "SorceryLeapFlightStreakEmitterDisplace", DestinationId = heroId })

  call(g, "AdjustColorGrading", { Name = "Off", Duration = dur })
  call(g, "AdjustFullscreenBloom", { Name = "Off", Duration = dur })
  task.touchedColorGrade = false
  task.touchedBloom = false
  call(g, "PanCamera", { Id = heroId, OffsetY = 0, Duration = dur * 2.0, Retarget = true, EaseIn = 0, EaseOut = 0.1 })
  call(g, "FocusCamera", { Fraction = zoomEnd, Duration = dur * 2.0, ZoomType = "Ease" })
  safeWait(g, task, dur + 0.1)
  call(g, "SetAnimation", { Name = "MelinoeEquip", DestinationId = heroId })
end

-- Family 5: ShipsRoomEntrancePresentation (Biome O).
local function playShips(g, task, intro)
  local _, heroId = currentHero(g, task.heroId)
  if not heroId then return end
  local zoomEnd = task.zoomEnd or 0.75
  local camStart = validTarget(g, intro.camStart)
  local camEnd = validTarget(g, intro.camEnd)
  local heroEnd = validTarget(g, intro.heroEnd) or heroId
  local dur = math.min(intro.dur or 0.3, 1.5)
  local panDur = math.min(intro.panDur or 1.5, 2.5)

  call(g, "AdjustZoom", { Fraction = zoomEnd * 0.55, LerpTime = 0.0 })
  if camStart then
    call(g, "LockCamera", { Id = camStart, Duration = 0 })
    call(g, "CreateAnimation", { DestinationId = camStart, Name = "ShipsGustSpawnerForward", GroupName = "Combat_UI_World" })
  end
  call(g, "SetAlpha", { Id = heroId, Fraction = 0, Duration = 0.0 })
  call(g, "SetGoalAngle", { Id = heroId, Angle = 30 })
  safeWait(g, task, 0.03)

  call(g, "FadeIn", { Duration = 0.0 })
  playWipe(g, task, intro.wipe or "RoomTransitionOut_TopRight")
  local camPoint
  if camEnd then
    camPoint = spawnVisualAnchor(g, task, { Name = "InvisibleTarget", DestinationId = camEnd, OffsetX = -80, OffsetY = 30 })
    if camPoint then call(g, "LockCamera", { Id = camPoint, Duration = dur }) end
  end
  safeWait(g, task, panDur)

  call(g, "AdjustZoom", { Fraction = zoomEnd, LerpTime = 0.2 })
  safeWait(g, task, 0.05)
  playSfx(g, task, "/SFX/ShipsTeleportArrive", heroId)
  safeWait(g, task, 0.10)

  call(g, "SetAlpha", { Id = heroId, Fraction = 1, Duration = 0.1 })
  call(g, "CreateAnimation", { DestinationId = heroEnd, Name = "DustPuffA" })
  call(g, "SetAnimation", { DestinationId = heroId, Name = "MelinoeDash" })
  call(g, "ShakeScreen", { Speed = 500, Distance = 8, FalloffSpeed = 1000, Duration = 0.2 })
  if camPoint then destroyTracked(g, task, camPoint) end
  safeWait(g, task, 0.06)
end

-- Family 6: RoomEntranceStandard / FieldsRoomEntrancePresentation / FastEnterPresentation / fallback.
local function playStandard(g, task, intro, family)
  local _, heroId = currentHero(g, task.heroId)
  if not heroId then return end
  if family == "fields_standard" then fadeGhostWalls(g) end

  local camEnd = validTarget(g, intro.camEnd)
  local dur = math.min(intro.dur or (family == "fast" and 0.1 or 0.6), 1.5)
  local panDur = math.min(intro.panDur or dur, 1.5)
  safeWait(g, task, 0.03)

  call(g, "FadeIn", { Duration = family == "fast" and 0.3 or 0.0 })
  if family ~= "fast" then playWipe(g, task, intro.wipe) end
  if intro.sfx then playSfx(g, task, intro.sfx, heroId) end
  if camEnd and panDur > 0 then
    call(g, "PanCamera", { Id = camEnd, Duration = panDur })
  end
  safeWait(g, task, dur)
end

local function startIntro(st, g, inst, intro, roomName, heroId)
  ensureState(st)
  local family = RoomIntro.familyFor(intro.fn)
  recordHistory(st.playedInsts, st.playedOrder, inst, intro.fn)
  if family == "skip" then
    st.lastFn = intro.fn
    return false
  end

  st.gen = st.gen + 1
  local task = {
    inst = inst,
    fn = intro.fn,
    family = family,
    gen = st.gen,
    tag = "H2TRoomIntro#" .. st.gen,
    heroId = heroId,
    zoomEnd = roomZoom(g, roomName),
    cancelled = false,
    cleaned = false,
    ownedIds = {},
    soundIds = {},
  }
  st.active = task
  st.played = st.played + 1
  st.lastFn = intro.fn

  local runner = function()
    local ok, err = pcall(function()
      if family == "materialize" then
        playMaterialize(g, task, intro, roomName)
      elseif family == "drop" or family == "portal" or family == "portal_fields"
        or family == "drop_biome_g" or family == "drop_sky" then
        playDrop(g, task, intro, family)
      elseif family == "boss" or family == "boss_fields" then
        playBoss(g, task, intro, family)
      elseif family == "bounty" then
        playBounty(g, task, intro)
      elseif family == "ships" then
        playShips(g, task, intro)
      else
        playStandard(g, task, intro, family)
      end
    end)
    finishTask(st, g, task, ok, err)
  end

  if type(g.thread) == "function" then
    local ok, err = pcall(g.thread, runner)
    if not ok then
      finishTask(st, g, task, false, err)
      return false
    end
  else
    runner()
  end
  return true
end

-- Builds vanilla DisplayBiomeLocationBanner / DisplayInfoBanner args from a
-- validated banner payload (never mutates bnr).
function RoomIntro.buildBannerArgs(bnr, threadTag)
  local args = {
    Text = bnr.text,
    TitleText = bnr.kind == "info" and bnr.text or nil,
    SubtitleText = bnr.subtitle,
    DreamText = bnr.dreamText,
    SkipDreamSubtitle = bnr.skipDreamSubtitle,
    Delay = bnr.delay,
    Duration = bnr.duration,
    SubtitleDelay = bnr.subDelay,
    Color = bnr.color,
    FadeColor = bnr.fadeColor,
    TextFadeColor = bnr.kind == "info" and bnr.fadeColor or nil,
    TextColor = bnr.textColor,
    SubTextColor = bnr.subColor,
    FontScale = bnr.fontScale,
    AnimationName = bnr.anim,
    AnimationOutName = bnr.animOut,
    IconBackingAnimationName = bnr.iconAnim,
    IconBackingAnimationOutName = bnr.iconAnimOut,
    Icon = bnr.icon,
    IconScale = bnr.iconScale,
    AdditionalAnimation = bnr.addAnim,
    BackingGradientAnimationName = bnr.gradAnim,
    Layer = bnr.layer,
    TextOffsetY = bnr.offsetY,
    SubtitleOffsetY = bnr.subOffsetY,
    BackgroundY = bnr.bgY,
    TextRevealSound = bnr.revealSfx,
    SubtitleTextRevealSound = bnr.subRevealSfx,
    AppearSound = bnr.appearSfx,
    SkipTextScaling = bnr.skipScale,
    TitleFont = bnr.titleFont,
    SubtitleFont = bnr.subFont,
    ThreadName = threadTag,
  }
  if bnr.subKey ~= nil or bnr.subVal ~= nil then
    args.SubtitleData = { LuaKey = bnr.subKey, LuaValue = bnr.subVal }
  end
  return args
end

-- Triggers a stock DisplayBiomeLocationBanner / DisplayInfoBanner locally on
-- the guest, deduplicated by bnr.id and deferred while a full-screen cutscene
-- is active.
function RoomIntro.onBanner(st, g, bnr, inst, opts)
  if not st or type(g) ~= "table" or type(bnr) ~= "table" or type(bnr.id) ~= "number" then
    return false
  end
  ensureState(st)
  if st.seenBanners[bnr.id] then return false end
  opts = opts or {}
  if opts.cutsceneActive then
    st.pendingBanner = { bnr = bnr, inst = inst }
    return false
  end

  local fn
  if bnr.kind == "biome" and type(g.DisplayBiomeLocationBanner) == "function" then
    fn = g.DisplayBiomeLocationBanner
  elseif type(g.DisplayInfoBanner) == "function" then
    fn = g.DisplayInfoBanner
  end
  if type(fn) ~= "function" then return false end

  recordHistory(st.seenBanners, st.seenBannerOrder, bnr.id, true)
  local tag = "H2TRoomBanner#" .. tostring(bnr.id)
  st.bannerTags[#st.bannerTags + 1] = tag
  while #st.bannerTags > 16 do table.remove(st.bannerTags, 1) end

  local stockArgs = RoomIntro.buildBannerArgs(bnr, tag)
  local label = bnr.text or bnr.dreamText or bnr.subtitle or "banner"
  st.banners = st.banners + 1
  st.lastBanner = label

  local runner = function()
    local ok, err = pcall(fn, nil, stockArgs)
    if not ok then
      st.errors = (st.errors or 0) + 1
      st.lastError = "banner:" .. tostring(err):gsub("%c", " "):sub(1, 100)
      if type(g.SessionMapState) == "table" and g.SessionMapState.ShowingInfoBanner then
        g.SessionMapState.ShowingInfoBanner = false
      end
    end
  end

  if type(g.thread) == "function" then
    local ok, err = pcall(g.thread, runner)
    if not ok then
      st.errors = (st.errors or 0) + 1
      st.lastError = "banner_thread:" .. tostring(err):gsub("%c", " "):sub(1, 100)
      return false
    end
  else
    runner()
  end
  return true
end

-- Cancels any active intro/banner cleanly as soon as the authority room
-- instance changes (called before the render-bracket wait in View.update).
function RoomIntro.onRoomChange(st, g, inst)
  if not st then return end
  ensureState(st)
  if st.inst ~= nil and inst ~= nil and st.inst ~= inst then
    RoomIntro.cancel(st, g, "room_change")
  end
  if inst ~= nil then st.inst = inst end
end

-- Per-frame guest update after View.align.
-- opts: { cutsceneActive = bool, blocked = bool }.
function RoomIntro.update(st, g, room, seat, heroId, opts)
  if not st or type(g) ~= "table" or type(room) ~= "table" then return end
  ensureState(st)
  opts = opts or {}
  local inst = room.inst
  RoomIntro.onRoomChange(st, g, inst)

  local cutsceneActive = opts.cutsceneActive == true or room.cut ~= nil
  if cutsceneActive then
    if st.active then RoomIntro.cancel(st, g, "cutscene") end
    return
  end

  -- Flush any banner deferred while a full-screen cutscene was playing.
  if st.pendingBanner then
    local pending = st.pendingBanner
    st.pendingBanner = nil
    if pending.inst == nil or pending.inst == inst then
      RoomIntro.onBanner(st, g, pending.bnr, inst, { cutsceneActive = false })
    end
  end

  -- State-backed banner fallback (deduplicated by bnr.id with ev2).
  if type(room.bnr) == "table" then
    RoomIntro.onBanner(st, g, room.bnr, inst, { cutsceneActive = false })
  end

  -- Release camera/intro immediately if input is unblocked and local hero moves freely.
  if st.active and not st.active.cancelled and opts.blocked == false and type(heroId) == "number" then
    local hx, hy = heroLocation(g, heroId)
    if hx and hy then
      if st.active.freeStartX == nil then
        st.active.freeStartX, st.active.freeStartY = hx, hy
      else
        local dx, dy = hx - st.active.freeStartX, hy - st.active.freeStartY
        if dx * dx + dy * dy > RoomIntro.MOVE_RELEASE_SQ then
          RoomIntro.cancel(st, g, "hero_moved")
        end
      end
    end
  end

  -- Start room entrance presentation once per room.inst.
  if type(room.intro) == "table" and inst ~= nil and not st.playedInsts[inst] and not st.active then
    startIntro(st, g, inst, room.intro, room.name, heroId)
  end
end

-- Structured readback line for view-status.txt.
function RoomIntro.lines(st, lines)
  lines[#lines + 1] = ("roomIntro played=%d banners=%d lastFn=%s lastBanner=%s active=%s errors=%d lastError=%s"):format(
    st and st.played or 0,
    st and st.banners or 0,
    tostring(st and st.lastFn or "none"):gsub("%s", "_"),
    tostring(st and st.lastBanner or "none"):gsub("%s", "_"),
    tostring(RoomIntro.isActive(st)),
    st and st.errors or 0,
    st and st.lastError and tostring(st.lastError):gsub("%s", "_"):sub(1, 120) or "none")
end

return RoomIntro
