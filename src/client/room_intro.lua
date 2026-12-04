-- Guest local native replay for room entrance presentations
-- (StartRoomPresentation / RoomEntrance*) and biome/info banners
-- (DisplayBiomeLocationBanner / DisplayInfoBanner) (D098 + D040 + D102).
--
-- Invokes retail g[intro.fn](runProxy, roomProxy, argsProxy) directly inside
-- coroutine-scoped hooks (client/ui_helper.lua, same paradigm as
-- CutscenePlay.attach) that block gameplay/persistence/VO side effects, tag
-- visual spawns with H2TView = true, and restore hero alpha/Z/camera/post-FX
-- cleanly on completion, cancellation, room change, or free hero movement.

local UiHelper = import("client/ui_helper.lua")

local RoomIntro = {
  UI_BLOCK = "H2TRoomIntro",
  MAX_HISTORY = 128,
  MOVE_RELEASE_SQ = 64, -- 8 units of free local hero motion releases camera hold
}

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
  if task.scope then
    UiHelper.cancelScope(g, task.scope)
    task.scope = nil
  end
  if task.tag and type(g) == "table" and type(g.killTaggedThreads) == "function" then
    pcall(g.killTaggedThreads, task.tag)
  end
  if cancelled and type(g) == "table" and type(g.StopSound) == "function" then
    for _, sid in ipairs(task.soundIds or {}) do
      pcall(g.StopSound, { Id = sid, Duration = 0.1 })
    end
  end
  task.soundIds = {}
  if type(g) == "table" then
    for _, id in ipairs(task.ownedIds or {}) do
      if exists(g, id) then call(g, "Destroy", { Id = id }) end
    end
  end
  task.ownedIds = {}

  if type(task.restoreFn) == "function" then
    pcall(task.restoreFn)
    task.restoreFn = nil
  end

  if type(g) ~= "table" then return end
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
    if task.touchedHeroAnim then
      call(g, "SetAnimation", { DestinationId = heroId, Name = "MelinoeIdle" })
      task.touchedHeroAnim = false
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
  if task.hidCombatUi then
    task.hidCombatUi = false
    call(g, "ShowCombatUI", task.hideUiFlag or RoomIntro.UI_BLOCK)
    call(g, "UnblockCombatUI", task.hideUiFlag or RoomIntro.UI_BLOCK)
  end
end

local function finishTask(st, g, task, ok, err)
  cleanupTask(g, task, not ok or task.cancelled)
  if st.active == task then st.active = nil end
  if not ok and err ~= UiHelper.CANCEL_SENTINEL then
    st.errors = (st.errors or 0) + 1
    st.lastError = tostring(err):gsub("[%z\1-\31\127]", " "):sub(1, 120)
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

-- Constructs read-only proxy arguments (runProxy, roomProxy, argsProxy) for
-- retail g[intro.fn](currentRun, currentRoom, args) without mutating g.RoomData.
function RoomIntro.buildEntranceProxies(g, roomName, intro, heroId)
  local heroBase, resolvedHeroId = currentHero(g, heroId)
  local heroProxy = UiHelper.readOnlyProxy(heroBase, { ObjectId = resolvedHeroId })
  local roomData = type(g.RoomData) == "table" and roomName and g.RoomData[roomName] or nil
  local curRoom = type(g.CurrentRun) == "table" and type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or nil
  local zoom = roomZoom(g, roomName)
  local roomProxy = UiHelper.readOnlyProxy(roomData or curRoom, {
    Name = roomName or (curRoom and curRoom.Name) or "",
    CameraStartPoint = validTarget(g, intro.camStart),
    CameraEndPoint = validTarget(g, intro.camEnd),
    HeroStartPoint = validTarget(g, intro.heroStart),
    HeroEndPoint = validTarget(g, intro.heroEnd),
    ZoomFraction = zoom,
    ZoomStartFraction = intro.zoomStart,
    IntroSequenceDuration = intro.dur,
    IntroPanDuration = intro.panDur,
    EnterWipeAnimationOverride = intro.wipe,
    EnterSound = intro.sfx,
    Encounter = (curRoom and type(curRoom.Encounter) == "table" and curRoom.Encounter) or {},
  })
  local runProxy = UiHelper.readOnlyProxy(g.CurrentRun, {
    Hero = heroProxy,
    CurrentRoom = roomProxy,
    IsDreamRun = intro.dream == true,
  })
  local baseArgs = type(roomData) == "table" and type(roomData.EntranceFunctionArgs) == "table" and roomData.EntranceFunctionArgs or nil
  local argsProxy = UiHelper.readOnlyProxy(baseArgs, {
    HeroGoalAngle = intro.heroAngle,
    ZoomStartFraction = intro.zoomStart,
    ZoomDuration = intro.zoomDur,
    Sound = intro.sfx,
    BossIntroSound = intro.bossSfx,
    BossIntroShake = intro.bossShake,
    BossIntroShakeDuration = intro.bossShakeDur,
    BossIntroDelay = intro.bossDelay,
    LandingAnimation = intro.landAnim,
    SkipLocationBanner = intro.skipBanner,
    AngleTowardsIdOnEnd = intro.angleTo,
  })
  return runProxy, roomProxy, argsProxy, resolvedHeroId
end

local function startIntro(st, g, inst, intro, roomName, heroId)
  ensureState(st)
  recordHistory(st.playedInsts, st.playedOrder, inst, intro.fn)
  st.lastFn = intro.fn

  local retailFn = type(g) == "table" and type(intro.fn) == "string" and g[intro.fn] or nil
  if type(retailFn) ~= "function" then
    call(g, "FadeIn", { Duration = 0.1 })
    st.played = st.played + 1
    return true
  end

  local runProxy, roomProxy, argsProxy, resolvedHeroId = RoomIntro.buildEntranceProxies(g, roomName, intro, heroId)
  if not resolvedHeroId then return false end

  -- Temporarily ensure globals read directly by retail RoomEntrance* functions
  -- (CurrentRun.IsDreamRun, CurrentRun.CurrentRoom.ZoomFraction) match snapshot.
  local curRun = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local savedDream = curRun and curRun.IsDreamRun
  local curRoom = curRun and type(curRun.CurrentRoom) == "table" and curRun.CurrentRoom or nil
  local savedZoom = curRoom and curRoom.ZoomFraction
  local savedEncounter = curRoom and curRoom.Encounter
  if curRun then curRun.IsDreamRun = intro.dream == true end
  if curRoom then
    if curRoom.ZoomFraction == nil then curRoom.ZoomFraction = roomProxy.ZoomFraction end
    if curRoom.Encounter == nil then curRoom.Encounter = {} end
  end

  st.gen = st.gen + 1
  local task = {
    inst = inst,
    fn = intro.fn,
    gen = st.gen,
    tag = "H2TRoomIntro#" .. st.gen,
    heroId = resolvedHeroId,
    zoomEnd = roomProxy.ZoomFraction,
    cancelled = false,
    cleaned = false,
    ownedIds = {},
    soundIds = {},
    restoreFn = function()
      if curRun then curRun.IsDreamRun = savedDream end
      if curRoom then
        curRoom.ZoomFraction = savedZoom
        curRoom.Encounter = savedEncounter
      end
    end,
  }
  st.active = task
  st.played = st.played + 1

  local function waitGuard(nextFn, dur, tag, persist, ...)
    if task.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
    local res = table.pack(nextFn(dur, tag or task.tag, persist, ...))
    if task.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
    return table.unpack(res, 1, res.n)
  end

  local scope = UiHelper.newScope({
    -- Zero D040 gameplay/persistence/VO side effects.
    -- Stock RoomEntranceMaterialize sets MelinoeDeathReEnter and relies on
    -- FireWeaponFromUnit(WeaponBlink) to stand Melinoe back up; keep weapon
    -- firing strictly blocked while restoring MelinoeIdle in the same frame.
    FireWeaponFromUnit = function(_, args)
      if type(args) == "table" and resolvedHeroId and args.Id == resolvedHeroId then
        call(g, "SetAnimation", { DestinationId = resolvedHeroId, Name = "MelinoeIdle" })
      end
      return nil
    end,
    SetAnimation = function(nextFn, args, ...)
      if type(args) == "table" and resolvedHeroId and args.DestinationId == resolvedHeroId then
        task.touchedHeroAnim = true
      end
      return nextFn(args, ...)
    end,
    PlayVoiceLines = false,
    PlayFirstEligibleVoiceLines = false,
    AddInputBlock = false,
    RemoveInputBlock = false,
    MoveHeroToRoomPosition = false,
    DisplayBiomeLocationBanner = false,
    DisplayInfoBanner = false,
    RoomOpeningUIDelay = false,
    StartBossRoomMusic = false,
    RequestSave = false,
    SaveCheckpoint = false,
    InvalidateCheckpoint = false,
    UnlockAchievement = false,
    SetRichPresence = false,
    SpawnUnit = false,
    SetupUnit = false,
    SetConfigOption = UiHelper.safeSetConfigOption(g),
    wait = waitGuard,
    waitUnmodified = waitGuard,
    waitUntil = waitGuard,
    SpawnObstacle = function(nextFn, args, ...)
      if type(args) == "table" and args.H2TView == nil then args.H2TView = true end
      local id = nextFn(args, ...)
      trackId(task, id)
      return id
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
    PlaySound = function(nextFn, args, ...)
      local sid = nextFn(args, ...)
      trackSound(task, sid)
      return sid
    end,
    FadeOut = function(nextFn, args, ...)
      task.fadedOut = true
      return nextFn(args, ...)
    end,
    FadeIn = function(nextFn, args, ...)
      task.fadedOut = false
      return nextFn(args, ...)
    end,
    HideCombatUI = function(nextFn, flag, ...)
      task.hidCombatUi = true
      task.hideUiFlag = flag or RoomIntro.UI_BLOCK
      return nextFn(flag, ...)
    end,
    ShowCombatUI = function(nextFn, flag, ...)
      task.hidCombatUi = false
      return nextFn(flag, ...)
    end,
    UnblockCombatUI = function(nextFn, flag, ...)
      task.hidCombatUi = false
      return nextFn(flag, ...)
    end,
    AdjustColorGrading = function(nextFn, args, ...)
      task.touchedColorGrade = type(args) == "table" and args.Name ~= "Off"
      return nextFn(args, ...)
    end,
    AdjustFullscreenBloom = function(nextFn, args, ...)
      task.touchedBloom = type(args) == "table" and args.Name ~= "Off"
      return nextFn(args, ...)
    end,
    AdjustRadialBlurDistance = function(nextFn, args, ...)
      task.touchedRadialBlur = type(args) == "table" and finite(args.Fraction) and args.Fraction ~= 0
      return nextFn(args, ...)
    end,
    AdjustRadialBlurStrength = function(nextFn, args, ...)
      if type(args) == "table" and finite(args.Fraction) and args.Fraction ~= 0 then task.touchedRadialBlur = true end
      return nextFn(args, ...)
    end,
    AdjustZLocation = function(nextFn, args, ...)
      if type(args) == "table" and finite(args.Distance) and args.Distance > 0 then task.raisedZ = true end
      return nextFn(args, ...)
    end,
    SetUnitProperty = function(nextFn, args, ...)
      if type(args) == "table" and (args.Property == "CollideWithObstacles" or args.Property == "CollideWithUnits")
        and args.Value == false then
        return nil
      end
      return nextFn(args, ...)
    end,
  })
  task.scope = scope

  UiHelper.spawnScoped(g, scope, function()
    retailFn(runProxy, roomProxy, argsProxy)
  end, function(ok, err)
    finishTask(st, g, task, ok, err)
  end)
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
      st.lastError = "banner:" .. tostring(err):gsub("[%z\1-\31\127]", " "):sub(1, 100)
      if type(g.SessionMapState) == "table" and g.SessionMapState.ShowingInfoBanner then
        g.SessionMapState.ShowingInfoBanner = false
      end
    end
  end

  if type(g.thread) == "function" then
    local ok, err = pcall(g.thread, runner)
    if not ok then
      st.errors = (st.errors or 0) + 1
      st.lastError = "banner_thread:" .. tostring(err):gsub("[%z\1-\31\127]", " "):sub(1, 100)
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

  -- Start room entrance presentation once per room.inst (story scenes handle their own rooms).
  if type(room.intro) == "table" and inst ~= nil and not st.playedInsts[inst] and not st.active
    and room.cr == nil and room.fb == nil then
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
