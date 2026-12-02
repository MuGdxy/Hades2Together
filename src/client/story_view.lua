-- The story scenes in a guest window (M0 G12/G13; D041 state -> presentation,
-- D078 the authority shows nothing; docs/story.md §2-3). Driven once per
-- frame by client/view.lua from the newest snapshot's room.fb / room.cr.
--
-- The remembrance (room.fb = { by, form, ph }):
--   this window's seat plays the form   its own local hero is dressed with
--                                       retail SetupFlashbackPlayerUnitChronos
--                                       (FlashbackPresentation.lua:720, the
--                                       same call the authority's actor runs);
--                                       dressed back at ph = back or the end
--                                       with retail's own list
--                                       (PresentationBiomeI.lua:1608-1623).
--   another seat plays it               its puppet gets the same unit
--                                       properties and the form's hover/move
--                                       graphics (the derived clips of the
--                                       hero would be Melinoë's); this
--                                       window's own hero is hidden and the
--                                       other watchers' puppets too.
--   camera                              follows the actor only.
-- The end credits (room.cr = { ph, el, dur }):
--   any phase   every hero hidden (own and puppets: the scene hides "the
--               hero", hack/credits.lua); the room's own moving backdrop
--               (retail HandleEndingCreditsWrapping with the room's data) and
--               its scene effects (SetupEndingCredits' presentation lines
--               2309-2325, without its input block, which retail's exit
--               timer removes on the authority only); camera on the chariot
--               (RoomEntranceEndCredits 2218-2231).
--   scroll      retail EndingCreditsPresentation's presentation (2348-2367:
--               frames, camera, the faster backdrop, the song) and its scroll:
--               retail SpawnCredit for every entry, from the entry the
--               authority's el has not passed yet (gameplay/credits_time.lua),
--               in a retail thread of this window. Its end is this window's
--               readback (local=ended); nothing is sent (the authority ends
--               the credits by its own game time).
-- No state is written for the world: these calls are presentation (D040: the
-- gate keeps refusing saves and gameplay entries).
local CreditsTime = import("gameplay/credits_time.lua")

local StoryView = {}

StoryView.FLASHBACK_FORMS = {
  Chronos = {
    setup = "SetupFlashbackPlayerUnitChronos",
    scale = 1.3,
    props = {
      { "SetThingProperty", "GrannyModel", "Chronos_Mesh" },
      { "SetThingProperty", "Graphic", "NPC_Chronos_Enlightened_Hover" },
      { "SetThingProperty", "Tallness", 400 },
      { "SetUnitProperty", "StartGraphic", "NPC_Chronos_Enlightened_Move_Start" },
      { "SetUnitProperty", "MoveGraphic", "NPC_Chronos_Enlightened_Move" },
      { "SetUnitProperty", "StopGraphic", "NPC_Chronos_Enlightened_Move_Stop" },
    },
    idle = "NPC_Chronos_Enlightened_Hover",
    move = "NPC_Chronos_Enlightened_Move",
  },
}
-- Melinoë again (PresentationBiomeI.lua:1614-1620).
StoryView.DEFAULT_LOOK = {
  { "SetThingProperty", "GrannyModel", "Default" },
  { "SetThingProperty", "Graphic", "Default" },
  { "SetThingProperty", "Tallness", "Default" },
  { "SetUnitProperty", "StartGraphic", "MelinoeStart" },
  { "SetUnitProperty", "MoveGraphic", "MelinoeRun" },
  { "SetUnitProperty", "StopGraphic", "MelinoeStop" },
}
StoryView.CREDITS_ROOM = "EndCredits01"

function StoryView.new()
  return { own = {}, puppets = {}, credits = nil, creditsLast = nil, fbLast = nil, errors = 0 }
end

local function call(g, name, ...)
  local fn = g[name]
  if type(fn) ~= "function" then return false, "no " .. name end
  return pcall(fn, ...)
end

local function look(g, id, list, scale)
  for _, p in ipairs(list) do call(g, p[1], { Property = p[2], Value = p[3], DestinationId = id }) end
  call(g, "SetScale", { Id = id, Fraction = scale or 1.0 })
end

local function alpha(g, id, fraction)
  return call(g, "SetAlpha", { Id = id, Fraction = fraction, Duration = 0 })
end

-- ---------------------------------------------------------------- remembrance

-- This window's own hero for room.fb (nil = no remembrance).
local function ownFlashback(sv, g, fb, seat, heroId)
  local own = sv.own
  local want = fb and (fb.by == seat and (fb.ph == "on" and "form" or "self") or "hidden") or "self"
  if own.heroId ~= heroId then own.heroId, own.state = heroId, "self" end
  if type(heroId) ~= "number" or own.state == want then return end
  local form = fb and StoryView.FLASHBACK_FORMS[fb.form]
  if own.state == "hidden" then alpha(g, heroId, 1) end
  if own.state == "form" then
    look(g, heroId, StoryView.DEFAULT_LOOK, 1.0)
    local hero = type(g.CurrentRun) == "table" and g.CurrentRun.Hero or nil
    if type(hero) == "table" and type(g.HeroData) == "table" then
      hero.SubtitleColor, hero.NarrativeFadeInColor = g.HeroData.SubtitleColor, g.HeroData.NarrativeFadeInColor
      hero.AnimOffsetZ = g.HeroData.AnimOffsetZ
    end
  end
  if want == "hidden" then alpha(g, heroId, 0) end
  if want == "form" and form then
    -- retail's own dressing of "the hero" (this window's hero is its own seat's)
    local ok = call(g, form.setup)
    if not ok then look(g, heroId, form.props, form.scale) end
  end
  own.state = want
end

-- One hero puppet under room.fb / room.cr. Returns true when this module
-- drew its clip (the view must not derive Melinoë's).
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
    if was == "form" then look(g, p.id, StoryView.DEFAULT_LOOK, 1.0); p.derivedClip = nil end
    if want == "hidden" then alpha(g, p.id, 0) end
    if want == "form" then
      local form = StoryView.FLASHBACK_FORMS[fb.form]
      if form then look(g, p.id, form.props, form.scale) end
    end
    p.storyLook = want
  end
  if want == "form" then
    local form = StoryView.FLASHBACK_FORMS[fb.form]
    local moving = (ent.vx or 0) ~= 0 or (ent.vy or 0) ~= 0
    local clip = form and (moving and form.move or form.idle)
    if clip and p.storyClip ~= clip then
      call(g, "SetAnimation", { Name = clip, DestinationId = p.id })
      p.storyClip = clip
    end
    return true
  end
  p.storyClip = nil
  return false
end

-- The camera's subject during a scene: { only = seat } (the remembrance:
-- the actor), { hold = why } (the credits direct it), or nil.
function StoryView.camera(sv, room, seat)
  if room and room.cr then return { hold = "credits" } end
  if room and room.fb then return { only = room.fb.by } end
end

-- -------------------------------------------------------------------- credits

local function roomArgs(g)
  local data = type(g.RoomData) == "table" and g.RoomData[StoryView.CREDITS_ROOM] or nil
  local events = type(data) == "table" and data.StartUnthreadedEvents or nil
  for _, e in ipairs(type(events) == "table" and events or {}) do
    if e.FunctionName == "HandleEndingCreditsWrapping" then return e.Args, data end
  end
  return nil, data
end

local function copy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = copy(x) end
  return out
end

-- The room's scene once per instance: backdrop, effects, camera.
local function creditsScene(cs, g)
  local wrapping, data = roomArgs(g)
  local entrance = type(data) == "table" and data.EntranceFunctionArgs or {}
  cs.wrapping = copy(wrapping)
  g.thread(function()
    -- SetupEndingCredits (PresentationBiomeI.lua:2309-2325) without AddInputBlock
    call(g, "SecretMusicPlayer", "/Music/ArtemisTheme_MC")
    alpha(g, 723539, 0)
    call(g, "SetAlpha", { Ids = { 780633, 780634 }, Fraction = 0.0 })
    call(g, "AdjustFullscreenBloom", { Name = "EndCreditsBloomIris", Duration = 0.5 })
    -- RoomEntranceEndCredits (2218-2231): the chariot and the camera
    call(g, "PanCamera", { Id = entrance.CameraLockId, Duration = 0, OffsetY = 180 })
    call(g, "AltAspectRatioFramesShow")
    call(g, "SetAnimation", { Name = "Horse_FlyingIdle_Chronos_Idle", DestinationId = entrance.ChariotId })
    call(g, "LockCamera", { Id = entrance.CameraLockId, Duration = 3, Retarget = true })
    if cs.wrapping then call(g, "HandleEndingCreditsWrapping", nil, cs.wrapping) end
  end)
  cs.scene = true
end

-- The scroll (EndingCreditsPresentation 2348-2382), from entry `first`.
local function creditsScroll(cs, g, el)
  local data = g.CreditsData
  local sched = CreditsTime.schedule(data)
  if not sched then cs.local_, cs.why = "failed", "no schedule"; return end
  local first, lead = CreditsTime.resume(sched, math.max(0, (el or 0) - 0))
  cs.first, cs.of, cs.spawned, cs.local_ = first, #sched.entries, 0, "scrolling"
  local _, roomData = roomArgs(g)
  local args = { CameraPanId = 780638, CameraZoom = 0.75, ChariotId = 780625 }
  local encounter = type(g.EncounterData) == "table" and g.EncounterData.Story_EndCredits or nil
  for _, e in ipairs(type(encounter) == "table" and encounter.UnthreadedEvents or {}) do
    if e.FunctionName == "EndingCreditsPresentation" and type(e.Args) == "table" then args = e.Args end
  end
  g.thread(function()
    call(g, "AltAspectRatioFramesShow")
    call(g, "LockCamera", { Id = args.CameraPanId, Duration = 5 })
    call(g, "FocusCamera", { Fraction = args.CameraZoom, Duration = 5, ZoomType = "Ease" })
    if type(g.TwinsSingingStart) == "function" then g.thread(g.TwinsSingingStart, nil, args) end
    -- the faster backdrop (2356-2361)
    for _, w in ipairs(cs.wrapping or {}) do
      local id = w.Ids and w.Ids[1]
      if id and type(g.SessionMapState) == "table" then
        g.SessionMapState.WrappingMoveSpeed = g.SessionMapState.WrappingMoveSpeed or {}
        g.SessionMapState.WrappingMoveSpeed[id] = w.AltMoveSpeed
        call(g, "Move", { Id = id, Angle = 0, Speed = w.AltMoveSpeed })
      end
    end
    g.wait(lead + (first == 1 and (data.PreSongDelay or 0) or 0))
    if first == 1 then
      call(g, "StopSecretMusic")
      if type(g.MusicPlayer) == "function" then g.thread(g.MusicPlayer, "/Music/IrisEndTheme") end
    end
    local layout = { StartY = (g.ScreenHeight or 1080) - (g.ScreenCenterNativeOffsetY or 0) }
    -- an entry past the start still sets the speed of the ones after it
    for i = 1, first - 1 do
      local c = data.ScrollingCredits[i]
      if c.SetScrollSpeed ~= nil then layout.ScrollSpeed = c.SetScrollSpeed end
    end
    for i = first, #data.ScrollingCredits do
      if cs.stopped then break end
      g.SpawnCredit(data.ScrollingCredits[i], data.ScrollingCredits[i + 1], layout)
      cs.spawned = cs.spawned + 1
    end
    if not cs.stopped then cs.local_ = "ended" end
  end)
end

local function creditsFrame(sv, g, room, seat, heroId)
  local cr = room and room.cr
  local cs = sv.credits
  if cs and (not cr or cs.inst ~= room.inst) then
    cs.stopped = true
    if type(heroId) == "number" and cs.ownHidden then alpha(g, heroId, 1) end
    sv.creditsLast, sv.credits = cs, nil
    cs = nil
  end
  if not cr or room.name ~= StoryView.CREDITS_ROOM then return end
  if not cs then
    cs = { inst = room.inst, local_ = "room", seen = cr.ph, spawned = 0, of = 0 }
    sv.credits = cs
    creditsScene(cs, g)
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
