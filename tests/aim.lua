-- Attack direction, D044 (src/hack/aim.lua): aim axes and validation, the
-- facing set before a sampled press, UseMouse held false in memory, the guest
-- gate's single runtime UseMouse value, the CLI `aim <degrees>` and the own
-- seat facing reconciliation (offline, repository only).
--   lua tests/aim.lua
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]aim%.lua$") or "."

local function loader()
  local environment = setmetatable({}, { __index = _G })
  local modules = {}
  function environment.import(path)
    if not modules[path] then
      -- test/... is the test package (tools/testpkg, D029).
      local file = path:match("^test/(.*)$")
      modules[path] = assert(loadfile(file and (root .. "/tools/testpkg/" .. file) or (root .. "/src/" .. path), "t", environment))()
    end
    return modules[path]
  end
  return environment
end

local env = loader()
local Aim = env.import("hack/aim.lua")
local Host = env.import("hack/host_input.lua")
local Guest = env.import("hack/guest_input.lua")
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")
local Input = env.import("client/input.lua")
local Messages = env.import("protocol/messages.lua")
local Own = env.import("client/own_seat.lua")
local OwnInput = env.import("test/own_input.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name); print(tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function near(actual, expected, label)
  if type(actual) ~= "number" or math.abs(actual - expected) > 1e-3 then
    error((label or "near") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- A stock world: unit angles, config options, call log.
local function stock()
  local g = { angles = {}, options = { UseMouse = true }, calls = {} }
  function g.SetAngle(args) g.angles[args.Id] = args.Angle; g.calls[#g.calls + 1] = "SetAngle" end
  function g.SetGoalAngle(args)
    assert(args.CompleteAngle == true)
    g.angles[args.Id] = args.Angle; g.calls[#g.calls + 1] = "SetGoalAngle"
  end
  function g.GetAngle(args) return g.angles[args.Id] end
  function g.GetConfigOptionValue(args) return g.options[args.Name] end
  function g.SetConfigOption(args) g.options[args.Name] = args.Value; g.calls[#g.calls + 1] = "Set:" .. args.Name end
  function g.UpdateConfigOptionCache() g.calls[#g.calls + 1] = "UpdateCache" end
  function g.IsInputAllowed() return true end
  return g
end

-------------------------------------------------------------------- axes ----

test("aim axes map to stock angles (x right, y down, 90 = up the screen)", function()
  near(Aim.angle(1, 0), 0); near(Aim.angle(0, -1), 90); near(Aim.angle(-1, 0), 180); near(Aim.angle(0, 1), 270)
  near(Aim.angle(0.5, -0.5), 45)
  eq(Aim.angle(0, 0), nil, "zero is no aim")
  local x, y = Aim.axes(90)
  eq(x, 0); eq(y, -1)
  x, y = Aim.axes(-45)
  near(Aim.angle(x, y), 315)
  for _, d in ipairs({ 0, 13.5, 90, 181, 270.25, 359.9 }) do near(Aim.angle(Aim.axes(d)), d, "round trip " .. d) end
end)

test("aim validation: zero or at least MIN long, finite", function()
  eq(Aim.valid(0, 0), true)
  eq(Aim.valid(0.04, 0), false, "too short")
  eq(Aim.valid(0.05, 0), true)
  eq(Aim.valid(0 / 0, 0), false, "NaN")
  local _, err = Aim.angle(0.01, 0.01)
  assert(err and err:find("shorter", 1, true))
  -- The wire check agrees (protocol/messages.lua).
  local frame = Messages.input(1, 2, 0, 0, 2, 0.01, 0, 1)
  eq(Messages.validInput(frame, 4), false, "short aim refused on the wire")
  eq(Messages.validInput(Messages.input(1, 2, 0, 0, 2, 0, -1, 1), 4), true)
  eq(Messages.validInput(Messages.input(1, 2, 0, 0, 2, 0, 0, 1), 4), true)
  eq(Messages.AIM_MIN, Aim.MIN, "one minimum")
end)

test("prepare: aim zeroed for the sampler, facing only with an attack, stick along the aim", function()
  local frame = { seq = 3, moveX = 1, moveY = 0, aimX = 0, aimY = -1, buttons = 2 }
  local out, angle = Aim.prepare(frame)
  near(angle, 90)
  eq(out.aimX, 0); eq(out.aimY, 0); eq(out.buttons, 2); eq(out.seq, 3)
  eq(out.moveX, 0, "stick along the aim"); eq(out.moveY, -1)
  eq(frame.moveX, 1, "input frame unchanged"); eq(frame.aimY, -1)
  out, angle = Aim.prepare({ seq = 4, moveX = 1, moveY = 0, aimX = 0, aimY = -1, buttons = 0 })
  eq(angle, nil, "no attack: stock facing"); eq(out.moveX, 1); eq(out.aimY, 0)
  out, angle = Aim.prepare({ seq = 5, moveX = 0.3, moveY = 0, aimX = 0, aimY = 0, buttons = 2 })
  eq(angle, nil, "pad mode (no aim): the stick decides"); eq(out.moveX, 0.3)
  local bad, _, err = Aim.prepare({ seq = 6, moveX = 0, moveY = 0, aimX = 0.01, aimY = 0, buttons = 2 })
  eq(bad, nil); assert(err)
  eq(Aim.attacking(1), true); eq(Aim.attacking(2), true); eq(Aim.attacking(4), true); eq(Aim.attacking(16), false)
end)

test("face turns the unit at once with the stock calls", function()
  local g, counts = stock(), {}
  eq(Aim.face(g, 9, 123, counts), true)
  eq(g.angles[9], 123); eq(table.concat(g.calls, ","), "SetAngle,SetGoalAngle")
  eq(counts.faced, 1); eq(Aim.facing(g, 9), 123)
  eq(Aim.face(g, nil, 1, counts), false)
  g.SetAngle = function() error("gone") end
  eq(Aim.face(g, 9, 5, counts), false); eq(counts.faceFailed, 1)
end)

-------------------------------------------------------------- control mode ----

test("enforce holds UseMouse false in memory and re-sets it when changed back", function()
  local g, mode = stock(), Aim.newMode()
  eq(Aim.enforce(g, mode), true)
  eq(g.options.UseMouse, false); eq(mode.before.UseMouse, true); eq(mode.sets, 1)
  eq(table.concat(g.calls, ","), "Set:UseMouse,UpdateCache")
  eq(Aim.enforce(g, mode), true); eq(mode.sets, 1, "no call while it holds")
  g.options.UseMouse = true -- e.g. a stock options screen
  Aim.enforce(g, mode); eq(g.options.UseMouse, false); eq(mode.sets, 2)
  local line = Aim.modeLine(mode, { faced = 3, lastAngle = 90 })
  assert(line:find("useMouse=false useMouseBefore=true sets=2 failures=0", 1, true), line)
  assert(line:find("faced=3", 1, true), line)
  -- A refused set is reported, not raised.
  local stuck = stock()
  stuck.SetConfigOption = function() end
  local m2 = Aim.newMode()
  eq(Aim.enforce(stuck, m2), false); eq(m2.failures, 1); assert(m2.error)
end)

test("guest gate: only the runtime UseMouse=false passes, counted", function()
  eq(Gate.runtimeValue("UseMouse", false), true)
  eq(Gate.runtimeValue("UseMouse", true), false)
  eq(Gate.runtimeValue("ShowGameplayTimer", false), false)
  local g = stock()
  g.SessionState, g.SessionMapState, g.MapState = {}, {}, {}
  g.CurrentRun = { Hero = { ObjectId = 1, InvulnerableFlags = {} }, CurrentRoom = { Name = "F_Reprieve01" }, RoomHistory = {} }
  local state = Gate.new()
  Gate.install(state, g, "load")
  local mode = Aim.newMode()
  eq(Aim.enforce(g, mode), true, "through the gate")
  eq(g.options.UseMouse, false)
  g.SetConfigOption({ Name = "UseMouse", Value = true })
  eq(g.options.UseMouse, false, "UseMouse true refused")
  eq(state.config.UseMouse, 1)
  eq(state.configRefused.UseMouse, 1)
  local lines = {}
  GateStatus.lines(state, g, lines)
  local text = table.concat(lines, "\n")
  assert(text:find("runtime=UseMouse:1", 1, true), text)
end)

--------------------------------------------------------------- samplers ----

-- The checked host owner (hack/host_input.lua) with a recording native.
local function hostGame(g)
  local slot = env.import("protocol/session.lua").newSlot("Guest")
  local room, hero = {}, { ObjectId = 40 }
  local submitted = {}
  local native = { h2t_active_submit = function(...) submitted[#submitted + 1] = { ... }; return true end }
  local game = { hostInput = { native = native, slot = slot, room = room, hero = hero, id = 40, load = 5,
    bound = true, token = 1, connectionGeneration = 1, lastToken = 1, phase = "ready" } }
  function game:PadOwner() return slot, room, hero, 5 end
  function game:HeroStands() return true end
  function game:InputAllowed() return true end
  function game:FaceUnit(id, angle) self.aimState = self.aimState or {}; return Aim.face(g, id, angle, self.aimState) end
  return game, submitted
end

test("host sampler: an aimed press turns the hero first, the native gets aim 0", function()
  local g = stock()
  local game, submitted = hostGame(g)
  local frame = Messages.input(1, 1, 1, 0, 2, 0, -1, 7)
  eq(Host.submit(game, frame), true)
  eq(g.angles[40], 90, "hero turned to the aim")
  local s = submitted[1]
  eq(s[2], 7); eq(s[3], 0); eq(s[4], -1, "stick along the aim"); eq(s[5], 0); eq(s[6], 0); eq(s[7], 2)
  -- Pad mode: no aim, no facing call, the stick goes through.
  g.angles[40] = nil
  eq(Host.submit(game, Messages.input(1, 1, 0.2, 0, 2, 0, 0, 8)), true)
  eq(g.angles[40], nil, "no aim: stock decides")
  eq(submitted[2][3], 0.2)
  -- A move with an aim but no attack: no turn, the stick moves.
  eq(Host.submit(game, Messages.input(1, 1, 1, 0, 0, 0, -1, 9)), true)
  eq(g.angles[40], nil); eq(submitted[3][3], 1); eq(submitted[3][5], 0)
  eq(game.aimState.faced, 1)
  -- Attack3, Rush and Shout are supported; menu controls (Select = 64) stay refused.
  eq(Host.submit(game, Messages.input(1, 1, 0, 0, 4, 0, -1, 10)), true)
  eq(Host.submit(game, Messages.input(1, 1, 0, 0, 8, 0, 0, 11)), true)
  eq(Host.submit(game, Messages.input(1, 1, 0, 0, 32, 0, 0, 12)), true)
  eq(game.aimState.faced, 2, "Attack3 with aim also turns the hero")
  local ok, reason = Host.submit(game, Messages.input(1, 1, 0, 0, 64, 0, 0, 13))
  eq(ok, false); assert(reason:find("pad sampler supports", 1, true))
end)

test("guest sampler: the seat's unit turns to the aim before the press", function()
  local g = stock()
  local slot = env.import("protocol/session.lua").newSlot("Guest")
  local room, hero = {}, { ObjectId = 40 }
  local submitted = {}
  local native = { h2t_guest_capacity = 4,
    h2t_guest_submit = function(...) submitted[#submitted + 1] = { ... }; return true end }
  local game = { session = { slots = { [2] = slot } } }
  function game:SeatWorld() return room, hero, 5 end
  function game:InputAllowed() return true end
  function game:FaceUnit(id, angle) self.aimState = self.aimState or {}; return Aim.face(g, id, angle, self.aimState) end
  Guest.states(game)[2] = { seatId = 2, id = 77, slot = slot, load = 5, room = room, hero = hero, native = native,
    publication = 3, token = 1, connectionGeneration = 1, ready = true, actor = { ObjectId = 77 }, staffStatus = "equipped" }
  eq(Guest.submit(game, Messages.input(1, 2, -1, 0, 2, 1, 0, 4)), true)
  eq(g.angles[77], 0, "seat 2 unit faces right (the aim), not its stick")
  eq(g.angles[40], nil, "the primary hero untouched")
  local s = submitted[1]
  -- (load, publication, token, seq, x, y, aimX, aimY, buttons, seat)
  eq(s[4], 4); eq(s[5], 1); eq(s[6], 0); eq(s[7], 0); eq(s[8], 0); eq(s[9], 2); eq(s[10], 2)
  eq(Guest.submit(game, Messages.input(1, 2, -1, 0, 2, 0, 0, 5)), true)
  eq(submitted[2][5], -1, "pad mode: the stick")
  eq(Guest.submit(game, Messages.input(1, 2, 0, 0, 4, 0, -1, 6)), true)
  eq(Guest.submit(game, Messages.input(1, 2, 0, 0, 8, 0, 0, 7)), true)
  eq(Guest.submit(game, Messages.input(1, 2, 0, 0, 32, 0, 0, 8)), true)
  eq(game.aimState.faced, 2)
  local okGuest, guestReason = Guest.submit(game, Messages.input(1, 2, 0, 0, 64, 0, 0, 9))
  eq(okGuest, false); assert(guestReason:find("guest sampler supports", 1, true))
end)

------------------------------------------------------------------- CLI ----

test("input CLI: trailing aim <degrees> gives aim axes", function()
  local s = assert(Input.parse({ "input", "1", "0.5", "0", "Attack2", "aim", "90" }, 3))
  eq(s.buttons, 2); eq(s.aimX, 0); eq(s.aimY, -1)
  s = assert(Input.parse({ "input", "1", "0", "0", "aim", "180" }, 3))
  eq(s.buttons, 0); eq(s.aimX, -1); eq(s.aimY, 0)
  s = assert(Input.parse({ "input", "1", "0", "0", "Attack2" }, 3))
  eq(s.aimX, 0); eq(s.aimY, 0)
  local bad, err = Input.parse({ "input", "1", "0", "0", "aim", "up" }, 3)
  eq(bad, nil); assert(err:find("aim", 1, true))
  bad, err = Input.parse({ "input", "1", "0", "0", "aim" }, 3)
  eq(bad, nil); assert(err:find("unknown input action aim", 1, true))
  local frame = Input.frame(1, 1, Input.parse({ "input", "1", "0", "0", "Attack1", "aim", "45" }, 3), 1)
  eq(Messages.validInput(frame, 4), true)
end)

test("own seat command: optional 5th field is the aim in degrees", function()
  local c = assert(OwnInput.parseCommand("12\n0.1 0 2 0.35 270\n0 0 0 0.2\n"))
  eq(c.segments[1].aimX, 0); eq(c.segments[1].aimY, 1)
  eq(c.segments[2].aimX, 0); eq(c.segments[2].aimY, 0)
  local bad = OwnInput.parseCommand("12\n0 0 2 0.35 up\n")
  eq(bad, nil)
end)

------------------------------------------------------ own seat facing ----

local function snap(ack, x, y, a)
  return { tick = ack, ack = { [2] = ack }, ents = { { c = "hero", s = 2, x = x, y = y, a = a } } }
end

test("own seat: facing error against the acked record, turn above the threshold", function()
  local own = Own.new({})
  Own.record(own, 1, 0, 0, 0, false, 90)
  Own.record(own, 2, 0, 0, 0.05, false, 95)
  local action = Own.reconcile(own, snap(1, 0, 0, 100), 2, 0.1, false)
  eq(action.turn, nil, "10 degrees: within the threshold")
  eq(own.angleSamples, 1); eq(own.lastAngleErr, 10)
  action = Own.reconcile(own, snap(2, 0, 0, 145), 2, 0.2, false)
  eq(action.turn, 50, "50 degrees: turn")
  -- Wrap-around takes the short way.
  local o2 = Own.new({})
  Own.record(o2, 1, 0, 0, 0, false, 350)
  eq(Own.reconcile(o2, snap(1, 0, 0, 40), 2, 0, false).turn, 50)
  eq(Own.turn(10, 350), -20)
  -- Later records carry the correction (never applied twice).
  local o3 = Own.new({})
  Own.record(o3, 1, 0, 0, 0, false, 0)
  Own.record(o3, 2, 0, 0, 0, false, 0)
  eq(Own.reconcile(o3, snap(1, 0, 0, 90), 2, 0, false).turn, 90)
  eq(Own.reconcile(o3, snap(2, 0, 0, 90), 2, 0, false).turn, nil, "record 2 already shifted")
  eq(o3.lastAngleErr, 0)
end)

test("own seat frame turns the local hero and reports the facing line", function()
  local own = Own.new({})
  local g = stock()
  g.angles[5] = 10
  g.GetLocation = function() return { X = 0, Y = 0 } end
  g.Teleport = function() end
  Own.record(own, 1, 0, 0, 0, false, 10)
  Own.frame(own, g, 1.0, snap(1, 0, 0, 100), 2, 5, false, nil, nil)
  eq(g.angles[5], 100, "turned by the error")
  eq(own.turns, 1)
  own.aimLine = "aimMode useMouse=false"
  local lines = {}
  Own.lines(own, 1.0, lines)
  local text = table.concat(lines, "\n")
  assert(text:find("ownFacing local=10.0 authority=100.0 angleErr=90.0 samples=1 angleMedian=90.0", 1, true), text)
  assert(text:find("turns=1 turnThreshold=20", 1, true), text)
  assert(text:find("aimMode useMouse=false", 1, true), text)
end)

test("own seat turning in phase lag does not overshoot or spin", function()
  local own = Own.new({})
  local g = stock()
  g.GetLocation = function() return { X = 0, Y = 0 } end
  g.Teleport = function() end
  -- Hero started turning from 0° to 150°: authority is 1 frame ahead on seq=1,
  -- while the local hero has already converged to 150° by seq=2.
  Own.record(own, 1, 0, 0, 0, true, 0)
  Own.record(own, 2, 0, 0, 0.05, true, 150)
  g.angles[5] = 150
  Own.frame(own, g, 0.1, snap(1, 0, 0, 150), 2, 5, false, nil, nil)
  eq(g.angles[5], 150, "already converged to authority facing: must not overshoot to 300")
  eq(own.turns, 0, "no redundant corrective turn when live facing already matches authority")
  eq(own.history[2].a, 150, "subsequent moving record must not be shifted by +da")
  -- Next snapshot acking seq=2 sees 0° error and still stays cleanly at 150°.
  Own.frame(own, g, 0.15, snap(2, 0, 0, 150), 2, 5, false, nil, nil)
  eq(g.angles[5], 150, "stays smoothly at 150 without counter-spin")
  eq(own.turns, 0)
  eq(own.lastAngleErr, 0)
end)

print(("aim: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
