-- Cross-room exit vote (D039), authority side. Pure state; no game calls.
--
-- idle -> voting { door, initiator, t0, deadline, votes[seat] } -> decided
-- (go | void | timeout) -> idle. Rules (D039, verbatim from the user):
--   1. Any online seat starts a vote at an usable door; the 30 s countdown
--      starts then. A later start (any seat, same door) does not reset it: it
--      counts as that seat's confirm.
--   2. Every online seat sees the prompt (door, preview, countdown, votes).
--   3. Every online seat confirmed -> go at once.
--   4. Every online seat cancelled -> void. One cancel alone voids nothing.
--   5. Deadline with neither -> timeout: every hero is moved to the door and
--      the stock door use runs.
--   6. Offline seats (D022) do not take part: they never block and their
--      vote is cleared when they drop (a reconnected seat is undecided).
-- The initiator's start is its confirm. A vote belongs to the room instance
-- it started in; a vote of an earlier instance is void ("room changed").
--
-- The caller (hack/game.lua) supplies the online seat list, the room
-- instance, the clock and the door check, and performs the stock door use
-- after a go/timeout decision (ExitVote.take returns the decision once).

local ExitVote = { DURATION = 30, SHOW_RESULT = 3, VOTES = { confirm = true, cancel = true } }

function ExitVote.new()
  return { phase = "idle", serial = 0, counts = {} }
end

local function bump(ev, key)
  ev.counts[key] = (ev.counts[key] or 0) + 1
end

local function contains(list, seat)
  for _, value in ipairs(list or {}) do
    if value == seat then return true end
  end
  return false
end

local function decide(ev, result, reason, now, tick)
  local vote = ev.vote
  vote.result, vote.reason, vote.decidedAt, vote.decidedTick = result, reason, now, tick
  ev.phase = (result == "void") and "idle" or "decided"
  ev.last, ev.vote = vote, nil
  ev.pending = result ~= "void" and vote or nil
  bump(ev, result)
  return result
end

-- Applies rules 3-6 to the current vote. online: sorted seat list.
local function evaluate(ev, online, now, tick)
  local vote = ev.vote
  if not vote then return nil end
  vote.online = { table.unpack(online) }
  for seat in pairs(vote.votes) do
    if not contains(online, seat) then vote.votes[seat] = nil; vote.dropped = (vote.dropped or 0) + 1 end
  end
  if #online == 0 then return decide(ev, "void", "no online seat", now, tick) end
  local confirmed, cancelled = 0, 0
  for _, seat in ipairs(online) do
    if vote.votes[seat] == "confirm" then confirmed = confirmed + 1 end
    if vote.votes[seat] == "cancel" then cancelled = cancelled + 1 end
  end
  if confirmed == #online then return decide(ev, "go", "all confirmed", now, tick) end
  if cancelled == #online then return decide(ev, "void", "all cancelled", now, tick) end
  if now >= vote.deadline then return decide(ev, "timeout", "deadline", now, tick) end
  return nil
end

-- start: seat at door in room instance inst. check(door) -> true or nil, why
-- (the stock usability of the door). Returns status ("started" | "joined" |
-- decided result), or nil and the reason.
function ExitVote.start(ev, seat, door, inst, online, now, tick, check, duration)
  if not contains(online, seat) then bump(ev, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  if ev.phase == "decided" then bump(ev, "rejected"); return nil, "exit already decided (" .. ev.pending.result .. ")" end
  local vote = ev.vote
  if vote and vote.inst ~= inst then
    decide(ev, "void", "room changed", now, tick)
    vote = nil
  end
  if vote then
    if door ~= nil and door ~= vote.door then
      bump(ev, "rejected")
      return nil, "vote already running for door " .. tostring(vote.door)
    end
    vote.votes[seat] = "confirm"
    vote.restarts = (vote.restarts or 0) + 1
    return evaluate(ev, online, now, tick) or "joined"
  end
  if door == nil then bump(ev, "rejected"); return nil, "no door" end
  local ok, why = check(door)
  if not ok then bump(ev, "rejected"); return nil, why or "door not usable" end
  ev.serial = ev.serial + 1
  ev.vote = { id = ev.serial, inst = inst, door = door, initiator = seat, t0 = now, startTick = tick,
    deadline = now + (duration or ExitVote.DURATION), votes = { [seat] = "confirm" } }
  ev.phase = "voting"
  bump(ev, "started")
  return evaluate(ev, online, now, tick) or "started"
end

-- op = "confirm" | "cancel" from seat.
function ExitVote.cast(ev, seat, op, inst, online, now, tick)
  if not ExitVote.VOTES[op] then bump(ev, "rejected"); return nil, "unknown op " .. tostring(op) end
  local vote = ev.vote
  if not vote then bump(ev, "rejected"); return nil, "no exit vote" end
  if vote.inst ~= inst then
    decide(ev, "void", "room changed", now, tick)
    bump(ev, "rejected")
    return nil, "no exit vote"
  end
  if not contains(online, seat) then bump(ev, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  vote.votes[seat] = op
  return evaluate(ev, online, now, tick) or op
end

-- Once per step: room instance (nil while no room is loaded), online seats.
function ExitVote.update(ev, inst, online, now, tick)
  local vote = ev.vote
  if not vote then return nil end
  if inst ~= vote.inst then return decide(ev, "void", "room changed", now, tick) end
  return evaluate(ev, online, now, tick)
end

-- The decision the caller must carry out (go/timeout), once.
function ExitVote.take(ev)
  local vote = ev.pending
  if not vote or vote.executing then return nil end
  vote.executing = true
  return vote
end

-- The caller reports the stock door use: ok = it was dispatched; else why.
function ExitVote.executed(ev, vote, ok, why, now, tick)
  vote.executedAt, vote.executedTick = now, tick
  if not ok then vote.failed = why or "failed"; bump(ev, "failed") end
  ev.pending, ev.phase = nil, "idle"
end

-- The room instance after the vote's (the door led somewhere).
function ExitVote.arrived(ev, inst, name, now, tick)
  local vote = ev.last
  if vote and vote.result ~= "void" and not vote.arrivedInst and inst ~= nil and inst ~= vote.inst then
    vote.arrivedInst, vote.arrivedRoom, vote.arrivedAt, vote.arrivedTick = inst, name, now, tick
  end
end

local function seatVote(vote, seat, online)
  if not contains(online, seat) then return "offline" end
  return vote.votes[seat] or "pending"
end

-- snap2 room.exit for room instance inst (D041: the prompt is state). A
-- finished vote of this instance stays SHOW_RESULT seconds with res set.
function ExitVote.view(ev, inst, now, maxPlayers, preview)
  local vote = ev and ev.vote
  local finished = false
  if not vote and ev and ev.last and ev.last.inst == inst and now - ev.last.decidedAt <= ExitVote.SHOW_RESULT then
    vote, finished = ev.last, true
  end
  if not vote or vote.inst ~= inst then return nil end
  local online = vote.online or {}
  local votes = {}
  for seat = 1, maxPlayers do votes[seat] = seatVote(vote, seat, online) end
  local left = finished and 0 or math.max(0, vote.deadline - now)
  local out = { id = vote.id, door = vote.door, initiator = vote.initiator, t0 = vote.t0, deadline = vote.deadline,
    left = math.floor(left * 10 + 0.5) / 10, votes = votes, res = finished and vote.result or nil }
  if preview then out.to, out.reward = preview.to, preview.reward end
  return out
end

local function stamp(value)
  return value and ("%.3f"):format(value) or "none"
end

local function voteList(vote, maxPlayers)
  local parts = {}
  for seat = 1, maxPlayers do parts[#parts + 1] = seat .. ":" .. seatVote(vote, seat, vote.online or {}) end
  return table.concat(parts, ",")
end

-- Status lines (h2t.ps1 exit status, status.txt, dual status).
function ExitVote.lines(ev, now, maxPlayers)
  local counts = {}
  for key, n in pairs(ev and ev.counts or {}) do counts[#counts + 1] = key .. ":" .. n end
  table.sort(counts)
  local lines = { ("exitVote phase=%s serial=%d counts=%s"):format(ev and ev.phase or "idle", ev and ev.serial or 0,
    #counts > 0 and table.concat(counts, ",") or "none") }
  local vote = ev and ev.vote
  if vote then
    lines[#lines + 1] = ("exitVoting id=%d inst=%d door=%s initiator=%d t0=%s startTick=%s deadline=%s left=%.1f votes=%s restarts=%d"):format(
      vote.id, vote.inst, tostring(vote.door), vote.initiator, stamp(vote.t0), tostring(vote.startTick),
      stamp(vote.deadline), math.max(0, vote.deadline - now), voteList(vote, maxPlayers), vote.restarts or 0)
  end
  local last = ev and ev.last
  if last then
    lines[#lines + 1] = ("exitLast id=%d inst=%d door=%s initiator=%d result=%s reason=%s startTick=%s decidedTick=%s t0=%s decidedAt=%s elapsed=%.3f votes=%s executedTick=%s executedAt=%s failed=%s teleport=%s arrived=%s arrivedTick=%s arrivedAt=%s"):format(
      last.id, last.inst, tostring(last.door), last.initiator, last.result, (tostring(last.reason):gsub("%s", "_")),
      tostring(last.startTick), tostring(last.decidedTick), stamp(last.t0), stamp(last.decidedAt),
      last.decidedAt - last.t0, voteList(last, maxPlayers), tostring(last.executedTick or "none"), stamp(last.executedAt),
      last.failed and (tostring(last.failed):gsub("%s", "_")) or "none", last.teleport or "none",
      tostring(last.arrivedRoom or "none") .. (last.arrivedInst and ("#" .. last.arrivedInst) or ""),
      tostring(last.arrivedTick or "none"), stamp(last.arrivedAt))
  end
  return lines
end

return ExitVote
