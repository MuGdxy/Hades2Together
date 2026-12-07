-- Cross-room exit vote (D039), authority side. Pure state; no game calls.
-- Backed by multiplayer/consensus.lua (B11).

local Consensus = import("multiplayer/consensus.lua")

local ExitVote = { DURATION = 30, SHOW_RESULT = 3, VOTES = { confirm = true, cancel = true } }

function ExitVote.new()
  return { phase = "idle", serial = 0, counts = {} }
end

local function bump(ev, key)
  ev.counts[key] = (ev.counts[key] or 0) + 1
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
  local result, reason = Consensus.evaluateUnanimous(vote, online, now, "confirm", "cancel")
  if result then return decide(ev, result, reason, now, tick) end
  return nil
end

-- start: seat at door in room instance inst. check(door) -> true or nil, why
-- (the stock usability of the door). Returns status ("started" | "joined" |
-- decided result), or nil and the reason.
function ExitVote.start(ev, seat, door, inst, online, now, tick, check, duration)
  if not Consensus.contains(online, seat) then bump(ev, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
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
    Consensus.cast(vote, seat, "confirm")
    vote.restarts = (vote.restarts or 0) + 1
    return evaluate(ev, online, now, tick) or "joined"
  end
  if door == nil then bump(ev, "rejected"); return nil, "no door" end
  local ok, why = check(door)
  if not ok then bump(ev, "rejected"); return nil, why or "door not usable" end
  ev.serial = ev.serial + 1
  local c = Consensus.new({
    now = now,
    duration = duration or ExitVote.DURATION,
    initiator = seat,
    initialVotes = { [seat] = "confirm" },
  })
  c.id, c.inst, c.door, c.startTick = ev.serial, inst, door, tick
  ev.vote = c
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
  if not Consensus.contains(online, seat) then bump(ev, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  Consensus.cast(vote, seat, op)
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
  return Consensus.seatState(vote, seat, "pending", "offline", online)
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
  local out = { id = vote.id, door = vote.door, initiator = vote.initiator, t0 = vote.t0, deadline = vote.deadline,
    left = Consensus.remaining(vote, now, finished, true), votes = votes, res = finished and vote.result or nil }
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
      stamp(vote.deadline), Consensus.remaining(vote, now, false, false), voteList(vote, maxPlayers), vote.restarts or 0)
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

local function deepCopy(val, seen)
  if type(val) ~= "table" then return val end
  seen = seen or {}
  if seen[val] then return seen[val] end
  local out = {}
  seen[val] = out
  for k, v in pairs(val) do out[deepCopy(k, seen)] = deepCopy(v, seen) end
  return out
end

-- D137 §1.1 & §5.3 (MP-03): Full checkpoint serialization & restoration of ExitVote
-- (including `vote`, `pending`, `last`, `phase`, `serial`, `counts`), ensuring T_mp
-- product-state checkpoints preserve last-vote trigger parity (Astra R2-01).
function ExitVote.serialize(ev)
  if type(ev) ~= "table" then return ExitVote.new() end
  local snap = {
    phase = ev.phase or "idle",
    serial = ev.serial or 0,
    counts = deepCopy(ev.counts or {}),
    vote = ev.vote and deepCopy(ev.vote) or nil,
    pending = ev.pending and deepCopy(ev.pending) or nil,
    last = ev.last and deepCopy(ev.last) or nil,
    pendingMatchesLast = (ev.pending ~= nil and ev.pending == ev.last) or false,
  }
  return snap
end

function ExitVote.restore(snap)
  if type(snap) ~= "table" then return ExitVote.new() end
  local ev = {
    phase = snap.phase or "idle",
    serial = snap.serial or 0,
    counts = deepCopy(snap.counts or {}),
    vote = snap.vote and deepCopy(snap.vote) or nil,
    pending = snap.pending and deepCopy(snap.pending) or nil,
    last = snap.last and deepCopy(snap.last) or nil,
  }
  if snap.pendingMatchesLast and ev.pending ~= nil then
    ev.last = ev.pending
  end
  return ev
end

-- §5.3 MP-03 canonical projection
function ExitVote.mp03(ev)
  local active = ev and (ev.vote or ev.pending or ev.last) or nil
  if not active then
    return {
      voteId = 0,
      roomInst = 0,
      doorId = nil,
      initiator = nil,
      pending = false,
      votes = {},
      deadlineSec = 0,
      result = "idle",
    }
  end
  local votes = {}
  for seat, v in pairs(active.votes or {}) do
    votes[seat] = (v == "confirm" or v == true)
  end
  local res = "open"
  if active.result == "go" or active.result == "timeout" then
    res = "approved"
  elseif active.result == "cancel" or active.result == "void" then
    res = "rejected"
  end
  return {
    voteId = active.id or 0,
    roomInst = active.inst or 0,
    doorId = active.door,
    initiator = active.initiator,
    pending = ev.pending ~= nil,
    votes = votes,
    deadlineSec = active.deadline or 0,
    result = res,
  }
end

return ExitVote
