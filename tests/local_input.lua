local environment = setmetatable({}, { __index = _G })
local modules = {}

function environment.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile("src/" .. path, "t", environment))()
  end
  return modules[path]
end

local held = {}
local reads = {}
local game = {
  CurrentRun = { Hero = { ObjectId = 99 } },
  IsControlDown = function(args)
    reads[#reads + 1] = args.Name
    return held[args.Name] == true
  end,
}
environment.rom = { game = game }
local capture = environment.import("hack/game.lua").new()
local Input = environment.import("client/input.lua")

local function expect(x, y, buttons)
  reads = {}
  local state = assert(capture:ReadLocalInput())
  assert(state.moveX == x and state.moveY == y and state.buttons == buttons,
    ("expected %s,%s,%s got %s,%s,%s"):format(x, y, buttons, state.moveX, state.moveY, state.buttons))
  assert(state.aimX == nil and state.aimY == nil)
  assert(table.concat(reads, ",") == "Attack1,Attack2,Attack3,Rush,Use,Shout,Right,Left,Down,Up", table.concat(reads, ","))
  return state
end

expect(0, 0, 0)
held = { Right = true, Down = true, Attack1 = true }
local state = expect(1, 1, 1)
local frame = Input.frame(5, 3, state)
assert(frame.moveX == 1 and frame.moveY == 1 and frame.buttons == 1)
assert(frame.playerId == 3 and frame.tick == 5 and frame.aimX == 0 and frame.aimY == 0)
expect(1, 1, 1)
held = { Attack2 = true }
assert(Input.frame(6, 3, expect(0, 0, 2)).buttons == 2)
held.Attack1 = true
assert(Input.frame(7, 3, expect(0, 0, 3)).buttons == 3)
held.Attack2 = false
assert(Input.frame(8, 3, expect(0, 0, 1)).buttons == 1)
held = { Right = true, Left = true, Up = true, Down = true }
assert(Input.frame(9, 3, expect(0, 0, 0)).buttons == 0)
held = { Left = true, Up = true }
expect(-1, -1, 0)
held = {}
expect(0, 0, 0)
assert(state.moveX == 1 and state.moveY == 1 and state.buttons == 1)

game.CurrentRun = nil
local unavailable, reason = capture:ReadLocalInput()
assert(unavailable == nil and reason == "local hero is unavailable")
game.IsControlDown = nil
unavailable, reason = capture:ReadLocalInput()
assert(unavailable == nil and reason == "native control readback is unavailable")

-- Audit B #2: the real device's Attack3, Rush and Shout are read, and a
-- press between two input samples is kept as taps (per-frame sampling).
game.IsControlDown = function(args) return held[args.Name] == true end
game.CurrentRun = { Hero = { ObjectId = 99 } }
local Actions = environment.import("protocol/actions.lua")
held = {}
capture:ReadLocalInput()
held = { Rush = true }
capture:SampleLocalControls() -- frame 1: Rush down
held = {}
capture:SampleLocalControls() -- frame 2: Rush up (before the next sample)
held = { Attack3 = true }
capture:SampleLocalControls()
held = {}
capture:SampleLocalControls()
held = { Attack3 = true }
capture:SampleLocalControls() -- Attack3 pressed twice, still held
local sample = assert(capture:ReadLocalInput())
assert(sample.buttons == Actions.bit("Attack3"), "Attack3 held at the sample")
assert(sample.taps and sample.taps[4] == 1 and sample.taps[3] == 2, "one Rush tap, two Attack3 taps")
frame = Input.frame(10, 3, sample, 1)
assert(frame.taps and frame.taps[4] == 1 and frame.taps[3] == 2 and #frame.taps == Actions.COUNT)
assert(environment.import("protocol/messages.lua").validInput(frame, 4), "a frame with taps is valid")
-- The taps went out with that sample; holding on gives no new edge.
local next = assert(capture:ReadLocalInput())
assert(next.taps == nil and next.buttons == Actions.bit("Attack3"))
assert(Input.frame(11, 3, next).taps == nil, "no taps field without an edge")

-- Real device analog stick, right-stick aim, physical pad buttons, and foreground mouse aim
-- via rom.data.h2t_local_device (nativeinput).
held = {}
capture:ReadLocalInput() -- clear held
local facedAngles = {}
game.GetLocation = function(args)
  assert(args.Id == 99)
  return { X = 100, Y = 200 }
end
game.SetAngle = function(args) facedAngles[#facedAngles + 1] = { id = args.Id, angle = args.Angle } end
game.SetGoalAngle = function() end

local localDev = { padConnected = true, padButtons = Actions.bit("Rush"), moveX = 0.375, moveY = -0.625,
  aimX = 0, aimY = -0.8, mouseActive = false, cursorWorldX = 0, cursorWorldY = 0 }
environment.rom.data = { h2t_local_device = function() return localDev end }

-- 1. Short physical pad tap between 20 Hz samples is captured by SampleLocalControls.
capture:SampleLocalControls() -- Rush down on physical pad
localDev.padButtons = Actions.bit("Attack2") -- Rush released, Attack2 pressed on pad
local padSample = assert(capture:ReadLocalInput())
assert(padSample.moveX == 0.375 and padSample.moveY == -0.625, "analog left stick preserved")
assert(padSample.buttons == Actions.bit("Attack2"), "physical pad Attack2 held")
assert(padSample.taps and padSample.taps[4] == 1 and padSample.taps[2] == 1, "Rush tap + Attack2 edge")
assert(padSample.aimX == 0 and padSample.aimY == -1, "right-stick aim normalized upward")
assert(#facedAngles == 1 and facedAngles[1].id == 99 and facedAngles[1].angle == 90, "local hero faced right-stick aim on attack")
assert(environment.import("protocol/messages.lua").validInput(Input.frame(12, 1, padSample, 2), 4))

-- 2. Foreground mouse world aim (when pad is disconnected and window is not click-through).
facedAngles = {}
localDev = { padConnected = false, padButtons = 0, moveX = 0, moveY = 0, aimX = 0, aimY = 0,
  mouseActive = true, cursorWorldX = 100, cursorWorldY = 350 } -- straight down (+Y -> 270 deg)
held = { Attack3 = true }
local mouseSample = assert(capture:ReadLocalInput())
assert(mouseSample.buttons == Actions.bit("Attack3"))
assert(mouseSample.aimX == 0 and mouseSample.aimY == 1, "cursor world vector normalized downward")
assert(#facedAngles == 1 and facedAngles[1].angle == 270, "local hero faced cursor world aim on Attack3")

-- 3. Dead per-frame BlockUnsupportedControls removed in D104a.
assert(capture.BlockUnsupportedControls == nil, "BlockUnsupportedControls removed")

-- B13 / D123: unified SeatInputBlock registry priority & partial button merging.
do
  local InputRoute = environment.import("hack/input_route.lua")
  assert(type(InputRoute.LOCK_SOURCES) == "table" and #InputRoute.LOCK_SOURCES == 6, "6 unified lock sources")
  local dummy = setmetatable({}, { __index = InputRoute.methods })
  assert(dummy:SeatInputBlock(1) == nil)
  dummy.SeatStockBlocks = function()
    return { reasons = { ["stock:LastStand"] = true }, move = false, buttons = { Attack1 = true } }
  end
  local b1 = dummy:SeatInputBlock(1)
  assert(b1.first == "stock:LastStand" and not b1.stop and not b1.move and b1.buttons.Attack1)
  dummy.SeatNavBlocks = function() return true end
  local bNav = dummy:SeatInputBlock(1)
  assert(bNav.first == "seatNav" and bNav.stop and bNav.move and bNav.buttons == nil and bNav.reasons.seatNav == true)
  dummy.CutsceneBlock = function() return true, { seat = 2, name = "Use" } end
  local b2 = dummy:SeatInputBlock(1)
  assert(b2.first == "cutscene" and b2.stop and b2.move and b2.buttons == nil and b2.reasons.cutscene == "2:Use")
  dummy.FlashbackHolds = function() return true end
  assert(dummy:SeatInputBlock(1).first == "flashback")
  dummy.CutsceneBarrierBlocks = function() return true end
  assert(dummy:SeatInputBlock(1).first == "cutsceneBarrier")
  dummy.TalkBlocks = function() return true end
  local b3 = dummy:SeatInputBlock(1)
  assert(b3.first == "talk" and b3.reasons.talk and b3.reasons.cutsceneBarrier and b3.reasons.flashback and b3.reasons.seatNav and b3.reasons["stock:LastStand"])
end

print("local input capture passed")
