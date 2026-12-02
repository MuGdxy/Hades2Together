-- Frame-all camera (D047 P5): gameplay/camera.lua (the fit) and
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
local env = setmetatable({ config = { seatContext = "off" }, rom = { game = g, log = { warning = error, info = noop },
  data = { h2t_guest_capacity = true, h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
  end } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Camera = env.import("gameplay/camera.lua")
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

check("authority window: locks on every online live seat with the fitted zoom; reapplies on change only", function()
  game:UpdateCamera()
  local out = take()
  eq(#out, 2, "lock and zoom")
  eq(out[1][1], "lock", "lock first")
  eq(table.concat(out[1][2].Ids, ","), "40000,1000002", "both seats' units")
  eq(out[2][2].Fraction, 0.95, "room zoom (they fit)")
  game:UpdateCamera()
  eq(#take(), 0, "nothing new: no call")
  -- Seat 2 walks far: zoom out.
  positions[guest.ObjectId] = { 3000, 0 }
  clock = clock + 0.1
  game:UpdateCamera()
  out = take()
  eq(#out, 2, "re-applied")
  assert(out[2][2].Fraction < 0.95, "zoomed out " .. out[2][2].Fraction)
  local line = game:CameraLines()[1]
  assert(line:match("^camera mode=frame ids=40000,1000002 seats=1,2 center=1500,0 spread=1500,0 fraction=0%.%d+ base=0%.950 fits=true applied=2 why=zoom"), line)
  -- Seat 2 offline: follow seat 1 alone.
  session.slots[2].connected = false
  clock = clock + 0.1
  game:UpdateCamera()
  out = take()
  eq(table.concat(out[1][2].Ids, ","), "40000", "only the online seat")
  eq(out[2][2].Fraction, 0.95, "room zoom for one seat")
  session.slots[2].connected = true
  positions[guest.ObjectId] = { 600, 0 }
end)

check("authority window: hands off while retail directs the camera; reapplies when it ends", function()
  clock = clock + 0.1
  game:UpdateCamera()
  take()
  inputAllowed = false
  positions[guest.ObjectId] = { 2500, 0 }
  clock = clock + 0.1
  game:UpdateCamera()
  eq(#take(), 0, "no camera call during a presentation")
  assert(game:CameraLines()[1]:find("hold=input-blocked", 1, true), game:CameraLines()[1])
  inputAllowed = true
  clock = clock + 0.1
  game:UpdateCamera()
  local out = take()
  eq(#out, 2, "applied again once the presentation ended")
  eq(out[1][2].Duration, 0, "fresh: at once")
  -- A periodic refresh catches retail re-locks.
  clock = clock + Camera.REFRESH + 0.1
  game:UpdateCamera()
  eq(#take(), 2, "refresh")
end)

check("guest window: own local hero and the other seats' live hero puppets", function()
  positions[7001], positions[8001], positions[8002] = { 100, 100 }, { 900, 100 }, { 5000, 100 }
  local state = Camera.new()
  local snap = { room = { inst = 3 }, ents = {
    { c = "hero", s = 2, k = "h2", al = true, hp = 30 },
    { c = "hero", s = 1, k = "h1", al = true, hp = 30 },
    { c = "hero", s = 3, k = "h3", al = false, hp = 0 },
    { c = "unit", k = "u1", al = true, hp = 10 } } }
  local puppets = { byKey = { h1 = { id = 8001 }, h3 = { id = 8002 }, u1 = { id = 8003 } } }
  local plan = Window.guest(state, g, 7001, 2, snap, puppets, "F_Combat01", 1.0)
  local out = take()
  eq(table.concat(out[1][2].Ids, ","), "7001,8001", "own hero and seat 1's puppet; not the dead seat 3, not units")
  eq(plan.seats, "2,1", "seats")
  eq(plan.fits, true, "fits")
  Window.guest(state, g, 7001, 2, snap, puppets, "F_Combat01", 1.1)
  eq(#take(), 0, "unchanged: no call")
  snap.room.inst = 4
  Window.guest(state, g, 7001, 2, snap, puppets, "F_Combat01", 1.2)
  eq(#take(), 2, "a new room instance re-applies")
  assert(Window.line(state, "camera"):match("^camera mode=frame ids=7001,8001 seats=2,1 "), Window.line(state, "camera"))
end)

print(("camera: %d checks passed"):format(passed))
