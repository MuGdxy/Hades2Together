-- D137 Layer-3 pure read-only local room entrance visual projection (f(S_obs; K)).
--
-- Strictly unidirectional (partial T / partial V == 0):
--   * Zero wire visual fields (room.intro / room.bnr purged by D137 V-06).
--   * Derives optional local visual entrance presentation strictly from read-only
--     room identity (room.name, room.inst) and static g.RoomData[room.name] (K).
--   * Never mutates g.CurrentRun, g.GameState, g.SessionMapState, or blocks authority.
--   * Immediately cancels and restores pure visual state (Duration = 0) on room
--     change, cutscene activation, reset, or free local hero movement.

local UiHelper = import("client/ui_helper.lua")
local Fallback = import("multiplayer/mp_api.lua").Fallback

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

local function currentHero(g, heroId)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local hero = run and type(run.Hero) == "table" and run.Hero or nil
  local id = (type(heroId) == "number" and heroId > 0) and heroId
    or (hero and type(hero.ObjectId) == "number" and hero.ObjectId > 0 and hero.ObjectId) or nil
  return hero, id
end

local function roomZoom(g, roomName)
  local data = type(g) == "table" and type(g.RoomData) == "table" and roomName and g.RoomData[roomName] or nil
  local z = (type(data) == "table" and data.ZoomFraction) or 1.0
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
  st.gen = st.gen or 0
  st.played = st.played or 0
  st.errors = st.errors or 0
  st.fallbacks = st.fallbacks or Fallback.newBucket()
  return st
end

function RoomIntro.new()
  return {
    inst = nil,
    gen = 0,
    active = nil,
    playedInsts = {},
    playedOrder = {},
    played = 0,
    lastFn = nil,
    errors = 0,
    lastError = nil,
    fallbacks = Fallback.newBucket(),
  }
end

function RoomIntro.isActive(st)
  return st ~= nil and st.active ~= nil and not st.active.cancelled
end

-- Camera hold for CameraWindow.guest while a local room entrance pan/zoom runs.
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
      pcall(g.StopSound, { Id = sid, Duration = 0 })
    end
  end
  task.soundIds = {}
  if type(g) == "table" then
    for _, id in ipairs(task.ownedIds or {}) do
      if exists(g, id) then call(g, "Destroy", { Id = id }) end
    end
  end
  task.ownedIds = {}

  if type(g) ~= "table" then return end
  local hero, heroId = currentHero(g, task.heroId)
  if heroId and exists(g, heroId) then
    if task.touchedAlpha then
      call(g, "SetAlpha", { Id = heroId, Fraction = 1.0, Duration = 0.0 })
      if hero and type(hero.AttachedLightId) == "number" and exists(g, hero.AttachedLightId) then
        call(g, "SetAlpha", { Id = hero.AttachedLightId, Fraction = 1.0, Duration = 0.0 })
      end
      task.touchedAlpha = false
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
    call(g, "AdjustColorGrading", { Name = "Off", Duration = 0 })
    task.touchedColorGrade = false
  end
  if task.touchedBloom then
    call(g, "AdjustFullscreenBloom", { Name = "Off", Duration = 0 })
    task.touchedBloom = false
  end
  if task.touchedRadialBlur then
    call(g, "AdjustRadialBlurDistance", { Fraction = 0, Duration = 0 })
    call(g, "AdjustRadialBlurStrength", { Fraction = 0, Duration = 0 })
    task.touchedRadialBlur = false
  end
  if cancelled or task.fadedOut then
    call(g, "FadeIn", { Duration = 0 })
    task.fadedOut = false
  end
  if cancelled and task.zoomEnd then
    call(g, "AdjustZoom", { Fraction = task.zoomEnd, LerpTime = 0 })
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

function RoomIntro.cancel(st, g, reason)
  if not st then return false end
  local task = st.active
  if not task then return false end
  task.cancelled = true
  task.cancelReason = reason
  cleanupTask(g, task, true)
  if st.active == task then st.active = nil end
  return true
end

-- Pure Layer-3 read-only derivation of entrance presentation from static K (g.RoomData).
function RoomIntro.resolveLocalEntrance(g, roomName)
  if type(g) ~= "table" or type(roomName) ~= "string" or roomName == "" then return nil end
  local roomData = type(g.RoomData) == "table" and g.RoomData[roomName] or nil
  if type(roomData) ~= "table" then return nil end
  local fn = type(roomData.EntranceFunctionName) == "string" and roomData.EntranceFunctionName or "RoomEntranceStandard"
  return {
    fn = fn,
    roomData = roomData,
    args = type(roomData.EntranceFunctionArgs) == "table" and roomData.EntranceFunctionArgs or {},
  }
end

local function sortedIdsByType(g, typeName)
  if type(g) ~= "table" or type(g.GetIdsByType) ~= "function" then return nil end
  local ok, ids = pcall(g.GetIdsByType, { Name = typeName })
  if not ok or type(ids) ~= "table" or #ids == 0 then return nil end
  local copy = {}
  for i = 1, #ids do
    if type(ids[i]) == "number" and ids[i] > 0 then copy[#copy + 1] = ids[i] end
  end
  if #copy == 0 then return nil end
  table.sort(copy)
  return copy
end

local function closestId(g, originId, destIds)
  if type(originId) ~= "number" or originId <= 0 or type(destIds) ~= "table" or #destIds == 0 then
    return type(destIds) == "table" and destIds[1] or nil
  end
  if type(g) == "table" and type(g.GetClosest) == "function" then
    local ok, cid = pcall(g.GetClosest, { Id = originId, DestinationIds = destIds })
    if ok and type(cid) == "number" and cid > 0 then return cid end
  end
  return destIds[1]
end

-- Constructs read-only proxy arguments (runProxy, roomProxy, argsProxy) for
-- local visual entrance replay without mutating g.RoomData or g.CurrentRun.
function RoomIntro.buildEntranceProxies(g, roomName, localSpec, heroId)
  local heroBase, resolvedHeroId = currentHero(g, heroId)
  local heroProxy = UiHelper.readOnlyProxy(heroBase, { ObjectId = resolvedHeroId })
  local roomData = localSpec and localSpec.roomData or (type(g.RoomData) == "table" and roomName and g.RoomData[roomName] or nil)
  local zoom = roomZoom(g, roomName)
  local startIds = sortedIdsByType(g, "HeroStart")
  local endIds = sortedIdsByType(g, "HeroEnd")
  local camStartIds = sortedIdsByType(g, "CameraIntroStart")
  local camEndIds = sortedIdsByType(g, "CameraIntroEnd")
  local heroStartId = (type(roomData) == "table" and type(roomData.DebugHeroStartPoint) == "number" and roomData.DebugHeroStartPoint)
    or (resolvedHeroId and startIds and closestId(g, resolvedHeroId, startIds))
    or (startIds and startIds[1])
    or nil
  local heroEndId = (heroStartId and endIds and closestId(g, heroStartId, endIds))
    or (endIds and endIds[1])
    or nil
  local camStartId = (heroStartId and camStartIds and closestId(g, heroStartId, camStartIds))
    or (camStartIds and camStartIds[1])
    or heroStartId
  local camEndId = ((heroEndId or heroStartId) and camEndIds and closestId(g, heroEndId or heroStartId, camEndIds))
    or (camEndIds and camEndIds[1])
    or heroEndId
    or resolvedHeroId
  local roomProxy = UiHelper.readOnlyProxy(roomData, {
    Name = roomName or "",
    ZoomFraction = zoom,
    Encounter = {},
    HeroStartPoint = heroStartId,
    HeroEndPoint = heroEndId,
    CameraStartPoint = camStartId,
    CameraEndPoint = camEndId,
  })
  local runProxy = UiHelper.readOnlyProxy(g.CurrentRun, {
    Hero = heroProxy,
    CurrentRoom = roomProxy,
  })
  local argsProxy = UiHelper.readOnlyProxy(localSpec and localSpec.args or nil, {})
  return runProxy, roomProxy, argsProxy, resolvedHeroId
end

local function startLocalIntro(st, g, inst, localSpec, roomName, heroId)
  ensureState(st)
  recordHistory(st.playedInsts, st.playedOrder, inst, localSpec.fn)
  st.lastFn = localSpec.fn

  local retailFn = type(g) == "table" and type(localSpec.fn) == "string" and g[localSpec.fn] or nil
  if type(retailFn) ~= "function" then
    Fallback.record(st.fallbacks, "room_intro_local_fn_missing", "fn=" .. tostring(localSpec.fn))
    call(g, "FadeIn", { Duration = 0 })
    return false
  end

  local runProxy, roomProxy, argsProxy, resolvedHeroId = RoomIntro.buildEntranceProxies(g, roomName, localSpec, heroId)
  if not resolvedHeroId then return false end

  st.gen = st.gen + 1
  local task = {
    inst = inst,
    fn = localSpec.fn,
    gen = st.gen,
    tag = "H2TRoomIntro#" .. st.gen,
    heroId = resolvedHeroId,
    zoomEnd = roomProxy.ZoomFraction,
    cancelled = false,
    cleaned = false,
    ownedIds = {},
    soundIds = {},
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
    FireWeaponFromUnit = false,
    Teleport = false,
    SetAlpha = false,
    SetGoalAngle = false,
    HideCombatUI = false,
    ShowCombatUI = false,
    HeroAlphaDelay = false,
    SetFixedDashPresentationValues = false,
    EndFixedDashPresentationValues = false,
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
    SetAnimation = function(nextFn, args, ...)
      if type(args) == "table" and resolvedHeroId and args.DestinationId == resolvedHeroId then
        return
      end
      return nextFn(args, ...)
    end,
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
    SetUnitProperty = false,
  })
  task.scope = scope

  UiHelper.spawnScoped(g, scope, function()
    retailFn(runProxy, roomProxy, argsProxy)
  end, function(ok, err)
    finishTask(st, g, task, ok, err)
  end)
  return true
end

function RoomIntro.onRoomChange(st, g, inst)
  if not st then return end
  ensureState(st)
  if st.inst ~= nil and inst ~= nil and st.inst ~= inst then
    RoomIntro.cancel(st, g, "room_change")
  end
  if inst ~= nil then st.inst = inst end
end

-- Per-frame Layer-3 read-only projection update after View.align.
-- Driven solely by observable room state (room.name, room.inst) and static RoomData.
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

  -- Opt-in pure local visual entrance replay from static RoomData (never wire-pushed).
  if opts.enableLocalIntro == true and inst ~= nil and not st.playedInsts[inst] and not st.active
    and room.cr == nil and room.fb == nil then
    local localSpec = RoomIntro.resolveLocalEntrance(g, room.name)
    if localSpec then
      startLocalIntro(st, g, inst, localSpec, room.name, heroId)
    end
  end
end

function RoomIntro.lines(st, lines)
  lines[#lines + 1] = ("roomIntro played=%d lastFn=%s active=%s errors=%d lastError=%s"):format(
    st and st.played or 0,
    tostring(st and st.lastFn or "none"):gsub("%s", "_"),
    tostring(RoomIntro.isActive(st)),
    st and st.errors or 0,
    st and st.lastError and tostring(st.lastError):gsub("%s", "_"):sub(1, 120) or "none")
  lines[#lines + 1] = Fallback.line(st and st.fallbacks, "roomIntroFallbacks")
end

return RoomIntro
