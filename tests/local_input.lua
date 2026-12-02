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
print("local input capture passed")
