-- Story scenes in a guest window (M0 G12/G13; D040, D041, D078, D102).
-- Driven once per frame by client/view.lua from newest snapshot room.fb / room.cr.
--
-- Remembrance (room.fb = { by, form, ph }):
--   Invokes retail SetupFlashbackPlayerUnit<form> (e.g. SetupFlashbackPlayerUnitChronos)
--   inside coroutine-scoped hooks for both the own hero and any remote actor
--   unit/puppet, and reverts via retail MelBackToBedroomPresentation (or
--   recorded property restore), with zero hand-written Chronos property tables.
--
-- End credits (room.cr = { ph, el, dur }):
--   Invokes retail SetupEndingCredits + RoomEntranceEndCredits +
--   HandleEndingCreditsWrapping + EndingCreditsPresentation directly inside
--   coroutine-scoped hooks (suppressing AddInputBlock, EndCreditsExitTimer,
--   LoadMap, RequestSave, and fast-forwarding already-passed credits via
--   gameplay/credits_time.lua), with zero hardcoded map object IDs.

local CreditsTime = import("gameplay/credits_time.lua")
local UiHelper = import("client/ui_helper.lua")

local StoryView = {}

function StoryView.new()
  return { own = {}, puppets = {}, credits = nil, creditsLast = nil, fbLast = nil, errors = 0 }
end

local function call(g, name, ...)
  local fn = type(g) == "table" and g[name]
  if type(fn) ~= "function" then return false, "no " .. tostring(name) end
  return pcall(fn, ...)
end

local function alpha(g, id, fraction)
  return call(g, "SetAlpha", { Id = id, Fraction = fraction, Duration = 0 })
end

-- ---------------------------------------------------------------- remembrance

-- Runs retail SetupFlashbackPlayerUnit<form> on `targetId` (own hero or remote
-- hero unit) inside coroutine-scoped hooks; returns captured appearance state
-- (touched properties + derived idle/move animation names) for clean revert.
local function dressWithRetailForm(g, formName, targetId, isOwn)
  local setupName = "SetupFlashbackPlayerUnit" .. tostring(formName or "")
  local setupFn = type(g) == "table" and g[setupName] or nil
  if type(setupFn) ~= "function" then return nil end

  g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  local realHero = g.CurrentRun.Hero
  local proxyHero = isOwn and realHero or UiHelper.readOnlyProxy(realHero, { ObjectId = targetId })
  if type(proxyHero) ~= "table" then proxyHero = { ObjectId = targetId } end
  local savedHero = g.CurrentRun.Hero
  local savedObjId = proxyHero.ObjectId
  if not isOwn then g.CurrentRun.Hero = proxyHero end
  proxyHero.ObjectId = targetId

  local captured = { props = {}, idle = nil, move = nil, scaled = false }
  local ok, err = UiHelper.runScoped(g, {
    RequestSave = false,
    SaveCheckpoint = false,
    InvalidateCheckpoint = false,
    AddInputBlock = false,
    EquipWeapon = false,
    SetConfigOption = isOwn and UiHelper.safeSetConfigOption(g) or false,
    SetThingProperty = function(nextFn, args, ...)
      if type(args) == "table" and args.Property then
        captured.props[#captured.props + 1] = { fn = "SetThingProperty", prop = args.Property }
        if args.Property == "Graphic" and type(args.Value) == "string" then captured.idle = args.Value end
      end
      return nextFn(args, ...)
    end,
    SetUnitProperty = function(nextFn, args, ...)
      if type(args) == "table" and args.Property then
        captured.props[#captured.props + 1] = { fn = "SetUnitProperty", prop = args.Property }
        if args.Property == "MoveGraphic" and type(args.Value) == "string" then captured.move = args.Value end
      end
      return nextFn(args, ...)
    end,
    SetAnimation = function(nextFn, args, ...)
      if type(args) == "table" and type(args.Name) == "string" and not captured.idle then
        captured.idle = args.Name
      end
      return nextFn(args, ...)
    end,
    SetScale = function(nextFn, args, ...)
      captured.scaled = true
      return nextFn(args, ...)
    end,
  }, function()
    setupFn()
  end)

  if not isOwn then
    g.CurrentRun.Hero = savedHero
  else
    proxyHero.ObjectId = savedObjId
  end
  if not ok then error(err, 0) end
  return captured
end

-- Reverts a unit dressed by SetupFlashbackPlayerUnit* back to Melinoë using
-- retail MelBackToBedroomPresentation (appearance lines only) or captured props.
local function revertRetailForm(g, targetId, captured, isOwn)
  if type(g.MelBackToBedroomPresentation) == "function" then
    g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
    local savedHero = g.CurrentRun.Hero
    local targetHero = isOwn and savedHero or UiHelper.readOnlyProxy(savedHero, { ObjectId = targetId })
    if type(targetHero) ~= "table" then targetHero = { ObjectId = targetId } end
    local savedObjId = targetHero.ObjectId
    if not isOwn then g.CurrentRun.Hero = targetHero end
    targetHero.ObjectId = targetId

    local savedSession = type(g.SessionState) == "table" and g.SessionState.InFlashback or nil
    UiHelper.runScoped(g, {
      AddInputBlock = false,
      DestroyCameraWalls = false,
      Teleport = false,
      AngleTowardTarget = false,
      SetAudioEffectState = false,
      StopAnimation = false,
      LockCamera = false,
      FadeIn = false,
      FullScreenFadeInAnimation = false,
      AdjustColorGrading = false,
      PlaySound = false,
      wait = false,
      waitUnmodified = false,
      SetConfigOption = isOwn and UiHelper.safeSetConfigOption(g) or false,
      SetAnimation = function(nextFn, args, ...)
        if type(args) == "table" and (args.Name == "Melinoe_KnockedDown_FireLoop" or args.Name == "MelTalkBroodingFull01") then
          return nil
        end
        return nextFn(args, ...)
      end,
    }, function()
      g.MelBackToBedroomPresentation()
    end)

    if type(g.SessionState) == "table" then g.SessionState.InFlashback = savedSession end
    if not isOwn then
      g.CurrentRun.Hero = savedHero
    else
      targetHero.ObjectId = savedObjId
    end
    return
  end

  -- Fallback when MelBackToBedroomPresentation is absent (minimal offline mock):
  -- reset every property touched during SetupFlashbackPlayerUnit*.
  local props = captured and captured.props or {}
  if #props > 0 then
    for _, p in ipairs(props) do
      call(g, p.fn, { Property = p.prop, Value = "Default", DestinationId = targetId })
    end
  else
    call(g, "SetThingProperty", { Property = "GrannyModel", Value = "Default", DestinationId = targetId })
    call(g, "SetThingProperty", { Property = "Graphic", Value = "Default", DestinationId = targetId })
    call(g, "SetThingProperty", { Property = "Tallness", Value = "Default", DestinationId = targetId })
  end
  call(g, "SetScale", { Id = targetId, Fraction = 1.0 })
  if isOwn then
    local hero = type(g.CurrentRun) == "table" and g.CurrentRun.Hero or nil
    if type(hero) == "table" and type(g.HeroData) == "table" then
      hero.SubtitleColor = g.HeroData.SubtitleColor
      hero.NarrativeFadeInColor = g.HeroData.NarrativeFadeInColor
      hero.AnimOffsetZ = g.HeroData.AnimOffsetZ
    end
  end
end

-- This window's own hero for room.fb (nil = no remembrance).
local function ownFlashback(sv, g, fb, seat, heroId)
  local own = sv.own
  local want = fb and (fb.by == seat and (fb.ph == "on" and "form" or "self") or "hidden") or "self"
  if own.heroId ~= heroId then own.heroId, own.state, own.captured = heroId, "self", nil end
  if type(heroId) ~= "number" or own.state == want then return end
  if own.state == "hidden" then alpha(g, heroId, 1) end
  if own.state == "form" then
    revertRetailForm(g, heroId, own.captured, true)
    own.captured = nil
  end
  if want == "hidden" then alpha(g, heroId, 0) end
  if want == "form" and fb and fb.form then
    own.captured = dressWithRetailForm(g, fb.form, heroId, true)
  end
  own.state = want
end

-- One hero puppet/unit under room.fb / room.cr. Returns true when this module
-- drives its clip (the view must not derive Melinoë's).
function StoryView.puppet(sv, g, p, ent, room)
  if type(p) ~= "table" or type(p.id) ~= "number" or ent.c ~= "hero" then return false end
  p.storySeat = ent.s
  local fb, cr = room and room.fb, room and room.cr
  local want = "self"
  if cr then want = "hidden"
  elseif fb then want = ent.s == fb.by and (fb.ph == "on" and "form" or "self") or "hidden" end
  local was = p.storyLook or "self"
  if was ~= want then
    if was == "hidden" and not p.downHidden then alpha(g, p.id, 1) end
    if was == "form" then
      revertRetailForm(g, p.id, p.storyCaptured, false)
      p.storyCaptured, p.derivedClip = nil, nil
    end
    if want == "hidden" then alpha(g, p.id, 0) end
    if want == "form" and fb and fb.form then
      p.storyCaptured = dressWithRetailForm(g, fb.form, p.id, false)
    end
    p.storyLook = want
  end
  if want == "form" then
    local cap = p.storyCaptured
    local moving = (ent.vx or 0) ~= 0 or (ent.vy or 0) ~= 0
    local clip = cap and (moving and cap.move or cap.idle)
    if clip and p.storyClip ~= clip then
      call(g, "SetAnimation", { Name = clip, DestinationId = p.id })
      p.storyClip = clip
    end
    return true
  end
  p.storyClip = nil
  return false
end

-- The camera's subject during a scene: { only = seat } (remembrance) or { hold = why } (credits).
function StoryView.camera(sv, room, seat)
  if room and room.cr then return { hold = "credits" } end
  if room and room.fb then return { only = room.fb.by } end
end

-- -------------------------------------------------------------------- credits

local function findWrappingArgs(g, roomName)
  local data = type(g.RoomData) == "table" and roomName and g.RoomData[roomName] or nil
  local events = type(data) == "table" and data.StartUnthreadedEvents or nil
  for _, e in ipairs(type(events) == "table" and events or {}) do
    if type(e) == "table" and e.FunctionName == "HandleEndingCreditsWrapping" then
      return e.Args, data
    end
  end
  return nil, data
end

local function findCreditsPresentationArgs(g)
  for _, enc in pairs(type(g.EncounterData) == "table" and g.EncounterData or {}) do
    for _, e in ipairs(type(enc) == "table" and type(enc.UnthreadedEvents) == "table" and enc.UnthreadedEvents or {}) do
      if type(e) == "table" and e.FunctionName == "EndingCreditsPresentation" and type(e.Args) == "table" then
        return e.Args
      end
    end
  end
  return {}
end

local function copy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = copy(x) end
  return out
end

-- The room's credits scene once per instance: invokes retail SetupEndingCredits,
-- RoomEntranceEndCredits, and HandleEndingCreditsWrapping under scoped hooks.
local function creditsScene(cs, g, roomName)
  local wrapping, data = findWrappingArgs(g, roomName)
  local entrance = type(data) == "table" and data.EntranceFunctionArgs or {}
  cs.wrapping = copy(wrapping)
  cs.sceneScope = UiHelper.newScope({
    AddInputBlock = false,
    PlayVoiceLines = false,
    RequestSave = false,
    SaveCheckpoint = false,
    LoadMap = false,
    wait = false,
    waitUnmodified = false,
    SpawnObstacle = function(nextFn, args, ...)
      if type(args) == "table" and args.H2TView == nil then args.H2TView = true end
      return nextFn(args, ...)
    end,
  })
  UiHelper.spawnScoped(g, cs.sceneScope, function()
    if type(g.SetupEndingCredits) == "function" then g.SetupEndingCredits() end
    if type(g.RoomEntranceEndCredits) == "function" then
      g.RoomEntranceEndCredits(g.CurrentRun, data, entrance)
    end
    if cs.wrapping and type(g.HandleEndingCreditsWrapping) == "function" then
      g.HandleEndingCreditsWrapping(nil, cs.wrapping)
    end
  end, function(ok, err)
    cs.sceneScope = nil
    if not ok and err ~= UiHelper.CANCEL_SENTINEL then
      cs.sceneError = tostring(err)
    end
  end)
  cs.scene = true
end

-- Invokes retail EndingCreditsPresentation directly under coroutine-scoped hooks,
-- suppressing EndCreditsExitTimer/LoadMap/RequestSave and fast-forwarding
-- already-passed entries via gameplay/credits_time.lua.
local function creditsScroll(cs, g, el)
  local data = g.CreditsData
  local sched = CreditsTime.schedule(data)
  if not sched then cs.local_, cs.why = "failed", "no schedule"; return end
  local first, lead = CreditsTime.resume(sched, math.max(0, el or 0))
  cs.first, cs.of, cs.spawned, cs.local_ = first, #sched.entries, 0, "scrolling"

  if type(g.EndingCreditsPresentation) ~= "function" then
    cs.local_, cs.why = "failed", "no EndingCreditsPresentation"
    return
  end

  local args = findCreditsPresentationArgs(g)
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.SessionMapState.WrappingMoveSpeed = type(g.SessionMapState.WrappingMoveSpeed) == "table"
    and g.SessionMapState.WrappingMoveSpeed or {}
  g.AudioState = type(g.AudioState) == "table" and g.AudioState or {}

  local seen, preWaitDone, leadWaited = 0, false, false
  local origWait = g.wait
  cs.scrollScope = UiHelper.newScope({
    EndCreditsExitTimer = false,
    AddInputBlock = false,
    RequestSave = false,
    SaveCheckpoint = false,
    InvalidateCheckpoint = false,
    LoadMap = false,
    SpawnObstacle = function(nextFn, a, ...)
      if type(a) == "table" and a.H2TView == nil then a.H2TView = true end
      return nextFn(a, ...)
    end,
    StopSecretMusic = function(nextFn, ...)
      if first > 1 then return nil end
      return nextFn(...)
    end,
    MusicPlayer = function(nextFn, ...)
      if first > 1 then return nil end
      return nextFn(...)
    end,
    wait = function(nextFn, dur, ...)
      if cs.stopped then error(UiHelper.CANCEL_SENTINEL, 0) end
      -- On resume mid-scroll (first > 1), replace PreSongDelay with exact resume lead.
      if not preWaitDone then
        preWaitDone = true
        if first > 1 then
          leadWaited = true
          if lead > 0 then return nextFn(lead, ...) end
          return nil
        elseif lead > 0 then
          leadWaited = true
          return nextFn(lead + (dur or 0), ...)
        end
      end
      local res = table.pack(nextFn(dur, ...))
      if cs.stopped then error(UiHelper.CANCEL_SENTINEL, 0) end
      return table.unpack(res, 1, res.n)
    end,
    SpawnCredit = function(nextFn, credit, nextCredit, layoutData, ...)
      if cs.stopped then error(UiHelper.CANCEL_SENTINEL, 0) end
      seen = seen + 1
      if seen < first then
        if type(credit) == "table" and credit.SetScrollSpeed ~= nil and type(layoutData) == "table" then
          layoutData.ScrollSpeed = credit.SetScrollSpeed
        end
        return nil
      end
      if seen == first and not leadWaited and lead > 0 and type(origWait) == "function" then
        leadWaited = true
        origWait(lead)
        if cs.stopped then error(UiHelper.CANCEL_SENTINEL, 0) end
      end
      local res = table.pack(nextFn(credit, nextCredit, layoutData, ...))
      cs.spawned = cs.spawned + 1
      return table.unpack(res, 1, res.n)
    end,
  })

  UiHelper.spawnScoped(g, cs.scrollScope, function()
    g.EndingCreditsPresentation(nil, args)
  end, function(ok, err)
    cs.scrollScope = nil
    if not cs.stopped then
      if ok then
        cs.local_ = "ended"
      elseif err ~= UiHelper.CANCEL_SENTINEL then
        cs.local_, cs.why = "failed", tostring(err)
      end
    end
  end)
end

local function creditsFrame(sv, g, room, seat, heroId)
  local cr = room and room.cr
  local cs = sv.credits
  if cs and (not cr or cs.inst ~= room.inst) then
    cs.stopped = true
    if cs.sceneScope then UiHelper.cancelScope(g, cs.sceneScope); cs.sceneScope = nil end
    if cs.scrollScope then UiHelper.cancelScope(g, cs.scrollScope); cs.scrollScope = nil end
    if type(heroId) == "number" and cs.ownHidden then alpha(g, heroId, 1) end
    sv.creditsLast, sv.credits = cs, nil
    cs = nil
  end
  if not cr then return end
  if not cs then
    cs = { inst = room.inst, local_ = "room", seen = cr.ph, spawned = 0, of = 0 }
    sv.credits = cs
    creditsScene(cs, g, room.name)
  end
  cs.ph = cr.ph
  if type(heroId) == "number" and not cs.ownHidden then cs.ownHidden = alpha(g, heroId, 0) end
  if cr.ph == "scroll" and not cs.scrollStarted then
    cs.scrollStarted, cs.startEl = true, cr.el or 0
    creditsScroll(cs, g, cr.el)
  end
end

-- Once per frame, after the puppets are placed.
function StoryView.update(sv, g, room, seat, heroId)
  local ok, err = pcall(function()
    ownFlashback(sv, g, room and room.fb, seat, heroId)
    if room and room.fb then sv.fbLast = { by = room.fb.by, ph = room.fb.ph, form = room.fb.form, inst = room.inst } end
    creditsFrame(sv, g, room, seat, heroId)
  end)
  if not ok then sv.errors, sv.error = sv.errors + 1, tostring(err) end
end

function StoryView.lines(sv, g, lines, puppets)
  local looks = {}
  for _, p in pairs(puppets and puppets.byKey or {}) do
    if p.storyLook and p.storyLook ~= "self" then looks[#looks + 1] = tostring(p.storySeat or p.k) .. ":" .. p.storyLook end
  end
  table.sort(looks)
  local fb = sv.fbLast
  lines[#lines + 1] = ("storyFlashback own=%s last=%s puppets=%s errors=%d error=%s"):format(tostring(sv.own.state or "self"),
    fb and ("by:%d:%s:%s"):format(fb.by, fb.form, fb.ph) or "none", #looks > 0 and table.concat(looks, ",") or "-", sv.errors,
    sv.error and (tostring(sv.error):gsub("%s", "_"):sub(1, 120)) or "none")
  local function credits(prefix, cs)
    if not cs then return prefix .. " none" end
    return ("%s inst=%s ph=%s local=%s first=%s spawned=%d of=%d startEl=%s ownHidden=%s"):format(prefix, tostring(cs.inst),
      tostring(cs.ph), tostring(cs.local_), tostring(cs.first or "-"), cs.spawned or 0, cs.of or 0,
      cs.startEl and ("%.2f"):format(cs.startEl) or "-", tostring(cs.ownHidden == true))
  end
  lines[#lines + 1] = credits("storyCredits", sv.credits)
  lines[#lines + 1] = credits("storyCreditsLast", sv.creditsLast)
end

return StoryView
