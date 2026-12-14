-- Frame-all camera (D047 P5): multiplayer/camera.lua (the fit) and
-- hack/camera.lua on the authority window (the real Game) and a guest window
-- (own hero + other seats' puppets). Engine camera calls are recorded.
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local passed = 0
local function check(name, fn) fn(); passed = passed + 1; print("ok   " .. name) end
local function noop() end

local positions, calls = {}, {}
local inputAllowed = true
local g = {
  GetLocation = function(args) local p = positions[args.Id]; return p and { X = p[1], Y = p[2] } end,
  LockCamera = function(args) calls[#calls + 1] = { "lock", args } end,
  AdjustZoom = function(args) calls[#calls + 1] = { "zoom", args } end,
  IsInputAllowed = function() return inputAllowed end,
  AreScreensActive = function() return false end,
  RoomData = { F_Combat01 = { ZoomFraction = 0.95 } },
}
local function hero(id, x, y)
  positions[id] = { x, y }
  return { ObjectId = id, Health = 30, MaxHealth = 30, Traits = {}, TraitDictionary = {}, HeroTraitValuesCache = {},
    InvulnerableFlags = {}, UntargetableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
end
local host, guest = hero(40000, 0, 0), hero(1000002, 600, 0)
local room = { Name = "F_Combat01", Encounter = {} }
local run = { Hero = host, CurrentRoom = room }
g.CurrentRun, g.SessionState, g.SessionMapState, g.MapState = run, { MapLoads = 1 },
  { DeferredObstacleInitializationFinished = true }, {}
local env = setmetatable({ config = {}, rom = { game = g, log = { warning = error, info = noop },
  data = { h2t_guest_capacity = true, h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
  end } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Camera = env.import("multiplayer/camera.lua")
local Window = env.import("hack/camera.lua")
local Session = env.import("protocol/session.lua")
local session = Session.new("serve")
assert(Session.join(session, "Seat1") == 1 and Session.join(session, "Seat2") == 2)
local game = env.import("hack/game.lua").new(session)
game.map, game.roomLoad = room.Name, { room = room, name = room.Name, generation = 1, mapState = g.SessionMapState,
  run = run, encounters = {}, encounterSerial = 0 }
function game:ActiveRoom() return room end
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
local clock = 0
game.roomSyncClock = function() return clock end
game:RefreshSeatContext()
local function take()
  local out = calls
  calls = {}
  return out
end

check("fit: the room's zoom when the seats fit, zoomed out as the spread needs, never past the floor", function()
  local f, cx, cy, dx, dy, fits = Camera.fit({ { 0, 0 }, { 600, 0 } }, 0.95)
  eq(f, 0.95, "close seats keep the room zoom")
  eq(cx, 300, "centre x"); eq(cy, 0, "centre y"); eq(dx, 300, "spread x"); eq(dy, 0, "spread y")
  eq(fits, true, "fits")
  f, _, _, _, _, fits = Camera.fit({ { 0, 0 }, { 2400, 0 } }, 1.0)
  assert(math.abs(f - 0.8 * 960 / 1200) < 1e-9, "zoomed out to the spread " .. f)
  eq(fits, true, "fits after zooming out")
  assert(Camera.inside({ { 0, 0 }, { 2400, 0 } }, 1200, 0, f), "both inside the view")
  f, _, _, _, _, fits = Camera.fit({ { 0, 0 }, { 9000, 0 } }, 1.0)
  eq(f, Camera.MIN_FRACTION, "floor")
  eq(fits, false, "too far apart to fit")
  f, _, _, _, _, fits = Camera.fit({ { 0, 0 }, { 0, 1500 } }, 1.0)
  assert(f < 1 and fits, "vertical spread")
end)

check("D101: authority bbox + margin camera frames all online live seats, degenerates to follow for 1 seat, and holds during presentations", function()
  positions[40000], positions[1000002] = { 0, 0 }, { 2400, 0 }
  local state = Camera.new()
  local plan = Window.authority(state, g, { { seat = 1, id = 40000 }, { seat = 2, id = 1000002 } }, "F_Combat01", "1:F_Combat01", 1.0)
  local out = take()
  eq(#out, 2, "authority LockCamera + AdjustZoom applied")
  eq(table.concat(out[1][2].Ids, ","), "40000,1000002", "locks onto both live authority heroes")
  eq(plan.mode, "frame", "2 seats -> frame mode")
  eq(plan.fits, true, "both seats fit in bbox + margin")
  assert(out[2][2].Fraction < 0.95 and out[2][2].Fraction >= Camera.MIN_FRACTION, "zoomed out to fit spread: " .. tostring(out[2][2].Fraction))
  assert(Window.line(state, "camera"):match("^camera mode=frame ids=40000,1000002 seats=1,2 .* fits=true "), Window.line(state, "camera"))

  -- Presentation/dialogue hold pauses authority camera; ending hold re-applies fresh (Duration=0).
  g.PlayingTextLines = true
  Window.authority(state, g, { { seat = 1, id = 40000 }, { seat = 2, id = 1000002 } }, "F_Combat01", "1:F_Combat01", 1.1)
  eq(#take(), 0, "no camera call during dialogue")
  assert(Window.line(state, "camera"):find("hold=dialogue", 1, true), Window.line(state, "camera"))
  g.PlayingTextLines = false
  Window.authority(state, g, { { seat = 1, id = 40000 }, { seat = 2, id = 1000002 } }, "F_Combat01", "1:F_Combat01", 1.2)
  local outResume = take()
  eq(#outResume, 2, "re-applies once dialogue ends")
  eq(outResume[1][2].Duration, 0, "fresh after hold: Duration=0")

  -- Single alive seat degenerates naturally to follow.
  local followPlan = Window.authority(state, g, { { seat = 1, id = 40000 } }, "F_Combat01", "1:F_Combat01", 1.3)
  local out1 = take()
  eq(#out1, 2, "re-applies when seat set changes to 1")
  eq(table.concat(out1[1][2].Ids, ","), "40000", "follows single surviving hero")
  eq(followPlan.mode, "follow", "1 seat -> follow mode")
  eq(out1[2][2].Fraction, 0.95, "restores room base zoom")

  -- CameraHack.updateAuthority collects online live seats from Game and publishes camera line via Menu.
  positions[40000], positions[1000002] = { 100, 100 }, { 1900, 100 }
  local pAuto = Window.updateAuthority(game, 2.0, g)
  local outAuto = take()
  eq(#outAuto, 2, "updateAuthority applies LockCamera + AdjustZoom")
  eq(table.concat(outAuto[1][2].Ids, ","), "40000,1000002", "updateAuthority includes both online live seats")
  eq(pAuto.mode, "frame", "updateAuthority mode=frame")
  eq(pAuto.fits, true, "updateAuthority fits=true")
  -- Dead seat 2 is automatically excluded.
  guest.IsDead = true
  local pOne = Window.updateAuthority(game, 2.1, g)
  local outOne = take()
  eq(table.concat(outOne[1][2].Ids, ","), "40000", "dead seat 2 excluded")
  eq(pOne.mode, "follow", "1 alive seat -> follow")
  guest.IsDead = false
end)

check("guest window default: pure vanilla single-hero follow ignores remote peers across movement and room changes", function()
  positions[7001], positions[8001], positions[8002] = { 100, 100 }, { 900, 100 }, { 5000, 100 }
  local state = Camera.new()
  local snap = { room = { inst = 3 }, ents = {
    { c = "hero", s = 2, k = "h2", al = true, hp = 30 },
    { c = "hero", s = 1, k = "h1", al = true, hp = 30 },
    { c = "hero", s = 3, k = "h3", al = false, hp = 0 },
    { c = "unit", k = "u1", al = true, hp = 10 } } }
  local puppets = { byKey = { h1 = { id = 8001 }, h3 = { id = 8002 }, u1 = { id = 8003 } } }
  local plan = Window.guest(state, g, 7001, 2, snap, puppets, "F_Combat01", 1.0)
  eq(#take(), 0, "default guest mode emits zero LockCamera/AdjustZoom calls on room entry")
  eq(plan.mode, "follow", "default guest mode is single-hero follow")
  eq(plan.key, "7001", "tracks own heroId only")
  eq(plan.seats, "2", "tracks own seat only")
  eq(plan.fraction, 0.95, "keeps room base zoom")
  assert(Window.line(state, "camera"):match("^camera mode=follow ids=7001 seats=2 "), Window.line(state, "camera"))

  -- Remote teammate moves very far away: guest camera never pulls or zooms out.
  positions[8001] = { 9000, 4000 }
  plan = Window.guest(state, g, 7001, 2, snap, puppets, "F_Combat01", 1.1)
  eq(#take(), 0, "peer moving far away emits zero camera calls")
  eq(plan.mode, "follow", "remains follow mode")
  eq(plan.key, "7001", "remains locked to own heroId in plan")
  eq(plan.fraction, 0.95, "zoom fraction unaffected by peer spread")

  -- New room instance: GuestStartRoom + View.align handle room-start camera; Part.guest stays hands-off.
  snap.room.inst = 4
  Window.guest(state, g, 7001, 2, snap, puppets, "F_Combat01", 1.2)
  eq(#take(), 0, "new room instance emits zero redundant camera calls")
end)

check("guest window default: zero LockCamera/AdjustZoom resets when IsInputAllowed/screens/dialogue flicker", function()
  positions[7101], positions[8101] = { 0, 0 }, { 2500, 0 }
  local state = Camera.new()
  local snap = { room = { inst = 9 }, ents = { { c = "hero", s = 1, k = "h1", al = true, hp = 30 } } }
  local puppets = { byKey = { h1 = { id = 8101 } } }

  Window.guest(state, g, 7101, 2, snap, puppets, "F_Combat01", 1.0)
  eq(#take(), 0, "baseline frame emits zero camera calls")

  for step = 1, 5 do
    inputAllowed = false
    local heldPlan = Window.guest(state, g, 7101, 2, snap, puppets, "F_Combat01", 1.0 + step * 0.1)
    eq(#take(), 0, "no camera call while input-blocked")
    eq(heldPlan.hold, "input-blocked", "telemetry records hold reason")
    inputAllowed = true
    local freePlan = Window.guest(state, g, 7101, 2, snap, puppets, "F_Combat01", 1.05 + step * 0.1)
    eq(#take(), 0, "zero Duration=0 camera reset when IsInputAllowed returns true")
    eq(freePlan.hold, nil, "telemetry clears hold reason")
  end
  eq(state.held, 5, "held frame count tracked accurately")
  eq(state.applied, 0, "zero camera overrides applied across hold flickers")
end)

check("guest window default: story.only focuses remembrance actor and smoothly restores own hero", function()
  positions[7201], positions[8201] = { 100, 100 }, { 1400, 200 }
  local state = Camera.new()
  local snap = { room = { inst = 12 }, ents = {
    { c = "hero", s = 2, k = "h2", al = true, hp = 30 },
    { c = "hero", s = 1, k = "h1", al = true, hp = 30 } } }
  local puppets = { byKey = { h1 = { id = 8201 } } }

  -- Normal gameplay before remembrance: zero calls.
  Window.guest(state, g, 7201, 2, snap, puppets, "F_Combat01", 1.0)
  eq(#take(), 0, "normal play emits zero calls")

  -- Remembrance starts with story.only = 1 (seat 1's puppet).
  local storyPlan = Window.guest(state, g, 7201, 2, snap, puppets, "F_Combat01", 1.1, { only = 1 })
  local outStory = take()
  eq(#outStory, 2, "story.only applies LockCamera + AdjustZoom onto actor")
  eq(table.concat(outStory[1][2].Ids, ","), "8201", "locks onto remembrance actor puppet")
  eq(outStory[1][2].Duration, 0.4, "smooth pan to remembrance actor")
  eq(storyPlan.seats, "1", "plan seats = actor seat")

  -- Hold frame right as story.only ends delays restore until hold clears.
  inputAllowed = false
  Window.guest(state, g, 7201, 2, snap, puppets, "F_Combat01", 1.2, nil)
  eq(#take(), 0, "restore waits while held")
  inputAllowed = true

  -- Hold clears: smoothly restores own hero once (Duration=0.4, LerpTime=0.4), never Duration=0.
  local backPlan = Window.guest(state, g, 7201, 2, snap, puppets, "F_Combat01", 1.3, nil)
  local outBack = take()
  eq(#outBack, 2, "restores camera to own hero when story.only ends")
  eq(table.concat(outBack[1][2].Ids, ","), "7201", "restores own heroId")
  eq(outBack[1][2].Duration, 0.4, "smooth LockCamera restore (not Duration=0)")
  eq(outBack[2][2].LerpTime, 0.4, "smooth AdjustZoom restore (not LerpTime=0)")
  eq(backPlan.seats, "2", "plan seats = own seat")

  -- Subsequent frames emit zero calls (even if input flickers again).
  inputAllowed = false
  Window.guest(state, g, 7201, 2, snap, puppets, "F_Combat01", 1.4, nil)
  inputAllowed = true
  Window.guest(state, g, 7201, 2, snap, puppets, "F_Combat01", 1.5, nil)
  eq(#take(), 0, "zero camera calls after story restore completes")
end)

check("guest window opt-in: guestFrameAllCamera preserves couch-co-op frame-all and smoothly restores follow when disabled", function()
  positions[7301], positions[8301] = { 0, 0 }, { 2400, 0 }
  local state = Camera.new()
  local snap = { room = { inst = 15 }, ents = { { c = "hero", s = 1, k = "h1", al = true, hp = 30 } } }
  local puppets = { byKey = { h1 = { id = 8301 } } }

  local plan = Window.guest(state, g, 7301, 2, snap, puppets, "F_Combat01", 1.0, nil, { frameAll = true })
  local out = take()
  eq(#out, 2, "opt-in frameAll applies LockCamera + AdjustZoom")
  eq(table.concat(out[1][2].Ids, ","), "7301,8301", "opt-in frameAll frames own hero + live peer")
  eq(plan.mode, "frame", "opt-in frameAll mode=frame")
  assert(out[2][2].Fraction < 0.95, "opt-in frameAll zooms out to fit spread")

  -- Hot-reloading back to default (frameAll=false) smoothly restores follow once.
  Window.guest(state, g, 7301, 2, snap, puppets, "F_Combat01", 1.1, nil, { frameAll = false })
  local outRestore = take()
  eq(#outRestore, 2, "disabling frameAll mid-room restores own hero once")
  eq(table.concat(outRestore[1][2].Ids, ","), "7301", "restores own heroId")
  eq(outRestore[1][2].Duration, 0.4, "smooth LockCamera restore")
  Window.guest(state, g, 7301, 2, snap, puppets, "F_Combat01", 1.2, nil, { frameAll = false })
  eq(#take(), 0, "steady default follow emits zero further calls")
end)

print(("camera: %d checks passed"):format(passed))
