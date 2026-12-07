-- Unit tests for shared synchronization primitives multiplayer/barrier.lua and
-- multiplayer/consensus.lua (B11), plus Dialogue.gatherComplete handoff.

local env = setmetatable({}, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local Barrier = env.import("multiplayer/barrier.lua")
local Consensus = env.import("multiplayer/consensus.lua")
local Dialogue = env.import("multiplayer/dialogue.lua")

local passed = 0
local function eq(a, b, msg)
  if a ~= b then error((msg or "mismatch") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2) end
end
local function test(name, fn)
  fn()
  passed = passed + 1
  print("ok   " .. name)
end

test("Barrier: normalization, monotonic marks, pending, and completion", function()
  local seats, set = Barrier.normalizeSeats({ 3, 1, 2, 1, 0, -1, 1.5, "x" })
  eq(#seats, 3); eq(seats[1], 1); eq(seats[2], 2); eq(seats[3], 3)
  eq(set[2], true); eq(set[4], nil)
  eq(Barrier.validSeconds(15, 30), 15)
  eq(Barrier.validSeconds(-5, 30), 30)
  eq(Barrier.validSeconds(0 / 0, 30), 30)

  local b = Barrier.new({ participants = { 2, 1 }, now = 10, timeout = 30, pendingLabel = "watching" })
  eq(#Barrier.pending(b), 2)
  eq(b.states[1], "watching"); eq(b.states[2], "watching")
  eq(Barrier.mark(b, 1, "done", 12), false)
  eq(Barrier.mark(b, 1, "skipped", 13), true, "idempotent mark")
  eq(b.states[1], "done", "original mark value preserved")
  eq(#Barrier.pending(b), 1); eq(Barrier.pending(b)[1], 2)
  eq(Barrier.remaining(b, 25.04, true), 15.0)
  local done, reason = Barrier.check(b, 25, { ready = "all_done", timeout = "timeout" })
  eq(done, false); eq(reason, nil)

  eq(Barrier.mark(b, 2, "skipped", 26), false)
  done, reason = Barrier.check(b, 26, { ready = "all_done", timeout = "timeout" })
  eq(done, true); eq(reason, "all_done"); eq(b.active, false); eq(#b.missing, 0)
end)

test("Barrier: pruneOnly offline auto-convergence ignores late joiners (D080)", function()
  local b = Barrier.new({ participants = { 1, 2 }, now = 0, timeout = 60, pruneOnly = true, pendingLabel = "watching" })
  Barrier.mark(b, 1, "done", 5)
  -- Seat 3 joins late and seat 2 disconnects: seat 3 does not enter, seat 2 drops.
  local kept = Barrier.syncParticipants(b, { 1, 3 })
  eq(#kept, 1); eq(kept[1], 1)
  eq(b.states[2], nil); eq(b.states[3], nil)
  local done, reason = Barrier.check(b, 6, { ready = "all_done" })
  eq(done, true); eq(reason, "all_done")
end)

test("Barrier: deferred deadline starts on first mark and captures missing on timeout", function()
  local b = Barrier.new({ participants = { 1, 2 }, now = 100, deferredDeadline = true })
  eq(b.deadline, nil); eq(Barrier.remaining(b, 120, true), nil)
  local done = Barrier.check(b, 200, { ready = "all", timeout = "timeout" })
  eq(done, false, "no deadline before first mark")
  Barrier.mark(b, 1, true, 210, 30)
  eq(b.deadline, 240); eq(b.firstMarker, 1); eq(b.timerStartedAt, 210)
  -- Second mark does not reset deadline.
  Barrier.mark(b, 1, true, 225, 30)
  eq(b.deadline, 240)
  eq(Barrier.remaining(b, 230.04, true), 10.0)
  local expired, reason = Barrier.check(b, 240, { ready = "all", timeout = "timeout" })
  eq(expired, true); eq(reason, "timeout")
  eq(#b.missing, 1); eq(b.missing[1], 2)
end)

test("Barrier: idle guard and continuous gather reasons", function()
  local b = Barrier.new({ participants = { 2 }, now = 10, timeout = 30, idleSeconds = 5, seenAt = 10 })
  local fired, reason = Barrier.checkGuards(b, 14, { idle = "server idle", timeout = "timeout" })
  eq(fired, false)
  fired, reason = Barrier.checkGuards(b, 16, { idle = "server idle", timeout = "timeout" })
  eq(fired, true); eq(reason, "server idle")

  local g = Barrier.new({ now = 0 })
  Barrier.syncReasons(g, { [1] = "ok", [2] = "far", [3] = "offline" })
  eq(#Barrier.pending(g), 1); eq(Barrier.pending(g)[1], 2)
  eq(Barrier.check(g, 1, { empty = "ready", ready = "ready" }), false)
  -- Seat 1 walks away while seat 2 arrives: still pending seat 1.
  Barrier.syncReasons(g, { [1] = "far", [2] = "ok", [3] = "offline" })
  eq(#Barrier.pending(g), 1); eq(Barrier.pending(g)[1], 1)
  -- Both ok -> ready!
  Barrier.syncReasons(g, { [1] = "ok", [2] = "ok", [3] = "offline" })
  local ok, why = Barrier.check(g, 2, { empty = "ready", ready = "ready" })
  eq(ok, true); eq(why, "ready")
end)

test("Consensus: unanimous confirm, unanimous cancel, offline drop, and deadline timeout", function()
  local c = Consensus.new({ now = 10, duration = 30, initiator = 1, initialVotes = { [1] = "confirm" } })
  eq(Consensus.evaluateUnanimous(c, { 1, 2 }, 11), nil)
  Consensus.cast(c, 2, "cancel")
  eq(Consensus.evaluateUnanimous(c, { 1, 2 }, 12), nil, "single cancel does not void")
  -- Seat 2 disconnects -> its vote is cleared and seat 1 alone is unanimous confirm.
  local res, why = Consensus.evaluateUnanimous(c, { 1 }, 13)
  eq(res, "go"); eq(why, "all confirmed"); eq(c.dropped, 1)

  -- Unanimous cancel -> void.
  local c2 = Consensus.new({ now = 10, duration = 30, initiator = 1, initialVotes = { [1] = "cancel", [2] = "cancel" } })
  res, why = Consensus.evaluateUnanimous(c2, { 1, 2 }, 12)
  eq(res, "void"); eq(why, "all cancelled")

  -- Deadline timeout.
  local c3 = Consensus.new({ now = 10, duration = 30, initiator = 1, initialVotes = { [1] = "confirm" } })
  eq(Consensus.seatState(c3, 1, "pending", "offline", { 1, 2 }), "confirm")
  eq(Consensus.seatState(c3, 2, "pending", "offline", { 1, 2 }), "pending")
  eq(Consensus.seatState(c3, 3, "pending", "offline", { 1, 2 }), "offline")
  res, why = Consensus.evaluateUnanimous(c3, { 1, 2 }, 40)
  eq(res, "timeout"); eq(why, "deadline")
end)

test("Consensus: majority, tie-breaker (initiator -> representative -> lowest), and wait-decider", function()
  -- Majority on all voted.
  local m = Consensus.new({ now = 0, duration = 30, initiator = 1 })
  Consensus.cast(m, 1, 2); Consensus.cast(m, 2, 1); Consensus.cast(m, 3, 2)
  local k, why = Consensus.evaluateMajority(m, 3, { 1, 2, 3 }, 5)
  eq(k, 2); eq(why, "majority")

  -- Tie broken by initiator's vote.
  local t1 = Consensus.new({ now = 0, duration = 30, initiator = 2 })
  Consensus.cast(t1, 1, 1); Consensus.cast(t1, 2, 3)
  k, why = Consensus.evaluateMajority(t1, 3, { 1, 2 }, 5)
  eq(k, 3); eq(why, "tie talker")

  -- Tie where initiator offline -> representative (lowest online seat) breaks tie if in tied set; else lowest tied option.
  local t2 = Consensus.new({ now = 0, duration = 30, initiator = 1 })
  Consensus.cast(t2, 2, 3); Consensus.cast(t2, 3, 2)
  k, why = Consensus.evaluateMajority(t2, 3, { 2, 3 }, 5)
  eq(k, 3); eq(why, "tie talker")

  local t3 = Consensus.new({ now = 0, duration = 30, initiator = 1 })
  Consensus.cast(t3, 1, 1); Consensus.cast(t3, 2, 2); Consensus.cast(t3, 3, 3); Consensus.cast(t3, 4, 2); Consensus.cast(t3, 5, 3)
  -- Options 2 and 3 tied with 2 votes each; initiator (seat 1) voted 1 (not in tied) -> tie lowest (option 2).
  k, why = Consensus.evaluateMajority(t3, 3, { 1, 2, 3, 4, 5 }, 5)
  eq(k, 2); eq(why, "tie lowest")

  -- Deadline with zero votes -> waitDecider -> initiator decides on first vote.
  local w = Consensus.new({ now = 0, duration = 30, initiator = 2 })
  eq(Consensus.evaluateMajority(w, 2, { 1, 2 }, 30), nil)
  eq(w.waitDecider, true)
  Consensus.cast(w, 1, 1)
  eq(Consensus.evaluateMajority(w, 2, { 1, 2 }, 31), nil, "non-decider vote does not resolve waitDecider")
  Consensus.cast(w, 2, 2)
  k, why = Consensus.evaluateMajority(w, 2, { 1, 2 }, 32)
  eq(k, 2); eq(why, "talker")
end)

test("Dialogue.gatherComplete handoff resolves Dialogue.gatherStart with zero wait", function()
  local d = Dialogue.new()
  Dialogue.gatherComplete(d, 2, 500, "NPC_Hecate_01", "HecateMain01", 10, 4)
  local gt = assert(Dialogue.gatherStart(d, 2, "NPC_Hecate_01", 500, "HecateMain01", 10.1, 5))
  eq(gt.result, "ready", "pre-gathered completes immediately")
  eq(d.preGathered, nil, "consumed once")
  eq(d.counts.gatheredByHub, 1)
  -- Subsequent gatherUpdate is a no-op since result is already ready.
  eq(Dialogue.gatherUpdate(d, { [1] = "far", [2] = "ok" }, 10.2, 6), nil)
  eq(gt.result, "ready")
  Dialogue.gatherEnd(d)
  eq(d.gather, nil); eq(d.lastGather, gt)
end)

print(("barrier_consensus: %d tests passed"):format(passed))
