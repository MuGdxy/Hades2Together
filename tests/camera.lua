-- Story Remembrance Camera & vanilla single-hero guest camera (hack/camera.lua).
-- Engine camera calls are recorded.
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local passed = 0
local function check(name, fn) fn(); passed = passed + 1; print("ok   " .. name) end
local function noop() end

local calls = {}
local inputAllowed = true
local g = {
  LockCamera = function(args) calls[#calls + 1] = { "lock", args } end,
  AdjustZoom = function(args) calls[#calls + 1] = { "zoom", args } end,
  IsInputAllowed = function() return inputAllowed end,
  AreScreensActive = function() return false end,
  RoomData = { F_Combat01 = { ZoomFraction = 0.95 } },
}
local room = { Name = "F_Combat01", Encounter = {} }
local run = { Hero = { ObjectId = 40000 }, CurrentRoom = room }
g.CurrentRun, g.SessionState, g.SessionMapState, g.MapState = run, { MapLoads = 1 },
  { DeferredObstacleInitializationFinished = true }, {}
local env = setmetatable({ config = {}, rom = { game = g, log = { warning = error, info = noop }, data = {} } },
  { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Window = env.import("hack/camera.lua")
local function take()
  local out = calls
  calls = {}
  return out
end

check("dead authority frame-all camera helpers are removed", function()
  eq(Window.authority, nil, "Part.authority removed")
  eq(Window.updateAuthority, nil, "Part.updateAuthority removed")
  eq(Window.frame, nil, "Part.frame removed")
end)

check("guest window default: pure vanilla single-hero follow ignores remote peers across movement and room changes", function()
  local state = Window.new()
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

  -- New room instance: GuestStartRoom + View.align handle room-start camera; Part.guest stays hands-off.
  snap.room.inst = 4
  Window.guest(state, g, 7001, 2, snap, puppets, "F_Combat01", 1.2)
  eq(#take(), 0, "new room instance emits zero redundant camera calls")
end)

check("guest window default: zero LockCamera/AdjustZoom resets when IsInputAllowed/screens/dialogue flicker", function()
  local state = Window.new()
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
  local state = Window.new()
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

print(("camera: %d checks passed"):format(passed))
