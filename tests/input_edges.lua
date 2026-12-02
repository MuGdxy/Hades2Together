-- Short presses are not lost (audit B #2, pred2; authority/input_edges.lua,
-- docs/input.md "短按"): press edges between two 20 Hz samples, the
-- authority's one-transition-per-receipt queue, the buttons no native
-- sampler takes, and the CLI script segments shorter than a sample period.
--   lua tests/input_edges.lua
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]input_edges%.lua$") or "."
local environment = setmetatable({}, { __index = _G })
local modules = {}
function environment.import(path)
  if not modules[path] then
    local file = path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and (root .. "/tools/testpkg/" .. file) or (root .. "/src/" .. path), "t", environment))()
  end
  return modules[path]
end
local Edges = environment.import("authority/input_edges.lua")
local Actions = environment.import("protocol/actions.lua")
local Messages = environment.import("protocol/messages.lua")
local Own = environment.import("client/own_seat.lua")
local OwnInput = environment.import("test/own_input.lua")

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
local function list(t) local out = {} for i, v in ipairs(t) do out[i] = tostring(v) end return table.concat(out, ",") end
local function taps(spec)
  local out = Actions.noTaps()
  for name, n in pairs(spec) do
    for index = 1, Actions.COUNT do if Actions.name(index) == name then out[index] = n end end
  end
  return out
end
local function frame(seq, buttons, t, x)
  return { moveX = x or 0, moveY = 0, aimX = 0, aimY = 0, buttons = buttons, seq = seq, taps = t }
end
-- Drains the queue as the server does: one take per step, each submitted
-- sample receipted at once (applied = its internal seq). Returns the masks.
local function drain(e, receipt)
  local masks, internal, now = {}, 0, 0
  for _ = 1, 40 do
    now = now + 0.05
    local sample = Edges.take(e, receipt and internal or nil, now)
    if not sample then break end
    internal = internal + 1
    Edges.submitted(e, sample, internal, now)
    masks[#masks + 1] = sample.buttons
  end
  return masks
end

local A1, A2, A3, RUSH, USE, SHOUT, SELECT, CANCEL = 1, 2, 4, 8, 16, 32, 64, 128

test("button states between two samples: every press edge becomes down then up", function()
  eq(list(Edges.states(0, 0, 1)), "1,0", "tap from up")
  eq(list(Edges.states(0, 1, 1)), "1", "plain press")
  eq(list(Edges.states(0, 1, 2)), "1,0,1", "double press ending held")
  eq(list(Edges.states(1, 1, 1)), "0,1", "release and press again")
  eq(list(Edges.states(1, 0, 0)), "0", "plain release")
  eq(list(Edges.states(1, 0, 1)), "0,1,0", "release, tap")
  eq(list(Edges.states(0, 0, 0)), "", "nothing")
  eq(list(Edges.states(1, 1, 0)), "", "held")
end)

test("a tap inside one sample period reaches stock as one down and one up state", function()
  local e = Edges.new()
  Edges.push(e, frame(1, 0, taps({ Attack1 = 1 })), Actions.NATIVE_SECONDARY)
  eq(list(drain(e, true)), "1,0", "down then up, each its own submission")
  eq(e.stats.presses, 1); eq(e.stats.expanded, 1); eq(e.stats.taps, 1)
end)

test("without taps a 20 Hz sampler loses the tap (the old behaviour, control)", function()
  local e = Edges.new()
  Edges.push(e, frame(1, 0, nil), Actions.NATIVE_SECONDARY)
  eq(list(drain(e, true)), "0", "only the released state")
end)

test("frames with the same buttons collapse to the newest (movement keeps flowing)", function()
  local e = Edges.new()
  for seq = 1, 5 do Edges.push(e, frame(seq, 0, nil, seq / 10), Actions.NATIVE_SECONDARY) end
  local sample = Edges.take(e, nil, 1)
  eq(sample.seq, 5); eq(sample.moveX, 0.5); eq(#e.queue, 0); eq(e.stats.collapsed, 4)
end)

test("a transition waits for the native receipt of the previous one", function()
  local e = Edges.new()
  Edges.push(e, frame(1, 0, taps({ Attack2 = 1 })), Actions.NATIVE_SECONDARY)
  local down = Edges.take(e, 0, 0)
  eq(down.buttons, A2)
  Edges.submitted(e, down, 7, 0)
  -- The receipt still shows 6: the release must not replace the press yet.
  eq(Edges.take(e, 6, 0.05), nil, "waits")
  eq(e.stats.waits, 1)
  -- A new frame with the same buttons as the waiting press may replace it.
  local up = Edges.take(e, 7, 0.1)
  eq(up.buttons, 0, "after the receipt the release goes")
  -- D079: no receipt for WAIT seconds is counted once, and the wait goes on:
  -- the next change is submitted only after the receipt, however late.
  Edges.submitted(e, up, 8, 0.1)
  Edges.push(e, frame(2, A1, nil), Actions.NATIVE_SECONDARY)
  eq(Edges.take(e, 7, 0.2), nil)
  eq(Edges.take(e, 7, 0.1 + Edges.WAIT + 0.01), nil, "past WAIT: still waiting")
  eq(e.stats.timeouts, 1)
  eq(Edges.take(e, 7, 0.1 + 10 * Edges.WAIT), nil, "still waiting much later")
  eq(e.stats.timeouts, 1, "counted once per wait")
  eq(Edges.take(e, 8, 0.1 + 10 * Edges.WAIT + 0.05).buttons, A1, "the receipt releases it")
end)

-- lead (flaky): a receipt that never comes is ended by the sampler's own reset,
-- not by time: a receipt lower than the last one (the native sampler restarted)
-- drops the expired intermediate states and releases the queue, counted once.
test("a receipt that goes back (sampler reset) releases the queue and drops expired edges", function()
  local e = Edges.new()
  Edges.push(e, frame(1, 0, taps({ Attack2 = 1 })), Actions.NATIVE_SECONDARY)
  local down = Edges.take(e, 40, 0)
  eq(down.buttons, A2)
  Edges.submitted(e, down, 41, 0)
  -- The old sampler never confirms 41; more transitions queue up behind it.
  Edges.push(e, frame(2, A1, taps({ Attack1 = 1 })), Actions.NATIVE_SECONDARY)
  local queued = #e.queue
  eq(queued > 1, true, "transitions queued behind the wait")
  eq(Edges.take(e, 40, 100), nil, "still waiting, however long")
  eq(e.stats.resets, 0)
  -- The sampler restarted (map change): its receipts start again from 0.
  local released = Edges.take(e, 0, 100.05)
  eq(released ~= nil, true, "the queue is released")
  eq(released.buttons, A1, "the newest sample, the held state")
  eq(e.stats.resets, 1); eq(e.stats.expired, queued - 1)
  eq(e.wait, nil)
  -- Counted once per reset: a steady receipt afterwards resets nothing.
  Edges.submitted(e, released, 1, 100.05)
  eq(Edges.take(e, 1, 100.1), nil)
  eq(e.stats.resets, 1)
  -- Edges.reset (the sampler rebuilt) does the same without a receipt.
  Edges.push(e, frame(3, 0, nil), Actions.NATIVE_SECONDARY)
  Edges.reset(e)
  eq(e.stats.resets, 2); eq(Edges.take(e, 1, 100.2).buttons, 0)
  eq(Edges.line(2, e.stats):match("resets=(%d+) expired=(%d+)"), "2")
end)

test("combat buttons (Attack3, Rush, Shout) pass through; menu buttons without a native sampler are stripped", function()
  local combat = Edges.new()
  Edges.push(combat, frame(1, RUSH + A3 + SHOUT, taps({ Rush = 1, Attack3 = 1, Shout = 1 })), Actions.NATIVE_SECONDARY)
  local csample = Edges.take(combat, nil, 0)
  eq(csample.buttons, RUSH + A3 + SHOUT, "Rush, Attack3 and Shout all reach the guest sampler")
  eq(Edges.line(2, combat.stats):match("unsupported=(%S+)"), "none")

  local e = Edges.new()
  Edges.push(e, frame(1, SELECT + A1, taps({ Select = 1, Attack1 = 1, Cancel = 2 })), Actions.NATIVE_SECONDARY)
  local sample = Edges.take(e, nil, 0)
  eq(sample.buttons, A1, "Select and Cancel never reach the sampler")
  eq(e.stats.unsupported.Select, 1); eq(e.stats.unsupported.Cancel, 2)
  eq(Edges.line(2, e.stats):match("unsupported=(%S+)"), "Cancel:2,Select:1")
  -- Use: the first seat's sampler takes it, a secondary seat's raw mask does not (Use runs in Lua).
  local first = Edges.new()
  Edges.push(first, frame(1, USE, nil), Actions.NATIVE_FIRST)
  eq(Edges.take(first, nil, 0).buttons, USE)
  local second = Edges.new()
  Edges.push(second, frame(1, USE, nil), Actions.NATIVE_SECONDARY)
  eq(Edges.take(second, nil, 0).buttons, 0)
  eq(second.stats.unsupported.Use, 1)
end)

test("holding a button across frames is one press; a release is a state of its own", function()
  local e = Edges.new()
  Edges.push(e, frame(1, A2, nil), Actions.NATIVE_SECONDARY)
  Edges.push(e, frame(2, A2, nil), Actions.NATIVE_SECONDARY)
  Edges.push(e, frame(3, 0, nil), Actions.NATIVE_SECONDARY)
  eq(list(drain(e, true)), "2,0")
  eq(e.stats.presses, 1)
end)

test("taps validate in the protocol: one count per action, bounded", function()
  local base = Messages.input(1, 1, 0, 0, 0, 0, 0, 1)
  eq(Messages.validInput(base, 2), true, "no taps")
  base.taps = taps({ Rush = 2 })
  eq(Messages.validInput(base, 2), true)
  base.taps = { 1, 2 }
  eq(Messages.validInput(base, 2), false, "short array")
  base.taps = taps({ Rush = Messages.MAX_TAPS + 1 })
  eq(Messages.validInput(base, 2), false, "too many")
end)

test("a CLI segment shorter than the sample period still goes out as taps", function()
  local own = Own.new({})
  -- 0.2 s move, a 0.01 s Rush, a 0.01 s Attack1, then 0.3 s of nothing.
  local cmd = assert(OwnInput.parseCommand("5\n1 0 0 0.2\n0 0 8 0.01\n0 0 1 0.01\n0 0 0 0.3\n"))
  OwnInput.start(own, cmd, 10)
  local first = OwnInput.sample(own, 10.0)
  eq(first.buttons, 0); eq(first.taps, nil)
  local s = OwnInput.sample(own, 10.25) -- both short segments passed between two samples
  eq(s.buttons, 0, "both released at the sample")
  eq(s.taps[4], 1, "the Rush tap"); eq(s.taps[1], 1, "the Attack1 tap")
  -- On the authority both Rush and Attack1 become native states with unsupported=none.
  local e = Edges.new()
  Edges.push(e, { moveX = first.moveX, moveY = 0, aimX = 0, aimY = 0, buttons = first.buttons, seq = 1 }, Actions.NATIVE_SECONDARY)
  Edges.push(e, { moveX = s.moveX, moveY = 0, aimX = 0, aimY = 0, buttons = s.buttons, seq = 2, taps = s.taps }, Actions.NATIVE_SECONDARY)
  eq(list(drain(e, true)), "0,9,0")
  eq(e.stats.unsupported.Rush, nil)
  eq(Edges.line(2, e.stats):match("unsupported=(%S+)"), "none")
  local last = OwnInput.sample(own, 10.6)
  eq(last.buttons, 0); eq(last.taps, nil); eq(own.segments, nil, "script over")
end)

test("a script starting with a press sends its edge with the first sample", function()
  local own = Own.new({})
  OwnInput.start(own, assert(OwnInput.parseCommand("6\n0 0 2 0.3\n")), 0)
  local s = OwnInput.sample(own, 0)
  eq(s.buttons, A2); eq(s.taps[2], 1)
  eq(OwnInput.sample(own, 0.05).taps, nil, "held: no new edge")
end)

test("action agreement counts local and authority fires per weapon", function()
  local own = Own.new({})
  local record = { WeaponStaffSwing = 3 }
  Own.localActions(own, record)
  record.WeaponStaffSwing, record.WeaponStaffBall = 5, 1
  Own.localActions(own, record)
  eq(own.localFires.WeaponStaffSwing, 2, "deltas only after the baseline")
  eq(own.localFires.WeaponStaffBall, 1, "a weapon's first fire after the baseline counts (live run 1)")
  own.localFires.WeaponStaffBall = nil
  Own.authActions(own, { act = { w = "WeaponStaffSwing", ph = "fire", t0 = 10 } })
  Own.authActions(own, { act = { w = "WeaponStaffSwing", ph = "fire", t0 = 10 } })
  Own.authActions(own, { act = { w = "WeaponStaffSwing", ph = "charge", t0 = 12 } })
  Own.authActions(own, { act = { w = "WeaponStaffSwing", ph = "fire", t0 = 14 } })
  eq(own.authFires.WeaponStaffSwing, 2)
  local match, total = Own.actionMatch(own.localFires, own.authFires)
  eq(total, 2); eq(match, 1)
  record.WeaponStaffSwing = 6
  Own.localActions(own, record)
  match, total = Own.actionMatch(own.localFires, own.authFires)
  eq(total, 3); eq(("%.3f"):format(match), "0.667")
  eq(Own.actionPresence(own.localFires, own.authFires), 1, "both sides fired the staff")
  own.localFires.WeaponCast = 1
  eq(Own.actionPresence(own.localFires, own.authFires), 0.5, "a cast only the local hero did")
  Own.localActions(own, { WeaponStaffSwing = 1 })
  eq(own.localFires.WeaponStaffSwing, 3, "a new run's record takes a new baseline")
end)

print(("input_edges: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
