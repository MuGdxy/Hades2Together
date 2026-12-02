-- Per-seat run-clear screen (D061-2, D039 timer semantics), authority side.
-- Pure state; no game calls.
--
-- Lifecycle: idle -> open { id, inst, kind, time, shrine, msg, t0, deadline,
-- closed[seat] } -> idle (last records the result).
-- Rules:
--   1. Opening sets no countdown (everyone may inspect their clear stats).
--   2. The first online seat to close starts the countdown (D039: default 30 s).
--      Later closes do not reset it.
--   3. Every online seat closed -> finish immediately ("all").
--   4. Countdown expires before everyone closes -> finish ("timeout").
--   5. Offline seats (D022) do not block; if the last open seat drops, finish.
--   6. Room instance change -> finish ("room").

local RunClear = { DURATION = 30 }

function RunClear.new()
  return { phase = "idle", serial = 0, counts = {} }
end

local function bump(rc, key)
  rc.counts[key] = (rc.counts[key] or 0) + 1
end

local function contains(list, seat)
  for _, v in ipairs(list or {}) do
    if v == seat then return true end
  end
  return false
end

local function finish(rc, result, reason, now, tick)
  local cur = rc.current
  if not cur then return nil end
  cur.result, cur.reason, cur.decidedAt, cur.decidedTick = result, reason, now, tick
  rc.last, rc.current, rc.phase = cur, nil, "idle"
  bump(rc, result)
  return result, cur
end

local function evaluate(rc, online, now, tick)
  local cur = rc.current
  if not cur then return nil end
  cur.online = { table.unpack(online or {}) }
  if #cur.online == 0 then return finish(rc, "empty", "no online seat", now, tick) end
  local allClosed = true
  for _, seat in ipairs(cur.online) do
    if not cur.closed[seat] then allClosed = false; break end
  end
  if allClosed then return finish(rc, "all", "all closed", now, tick) end
  if cur.deadline and now >= cur.deadline then return finish(rc, "timeout", "deadline", now, tick) end
  return nil
end

-- Opens a run-clear screen in room instance `inst`.
-- info: { kind = "underworld"|"surface"|"dream", time = number, shrine = int?, msg = string? }
-- Returns cur, finishedResult (non-nil if immediately finished, e.g. no online seats).
function RunClear.open(rc, inst, info, online, now, tick)
  if rc.current then finish(rc, "replaced", "reopened", now, tick) end
  rc.serial = rc.serial + 1
  local cur = {
    id = rc.serial,
    inst = inst,
    kind = info and info.kind or "underworld",
    time = info and info.time or 0,
    shrine = info and info.shrine or nil,
    msg = info and info.msg or nil,
    t0 = now,
    startTick = tick or 0,
    deadline = nil,
    closed = {},
    online = { table.unpack(online or {}) },
  }
  rc.current, rc.phase = cur, "open"
  bump(rc, "opened")
  local res = evaluate(rc, online, now, tick)
  return cur, res
end

-- One seat closes its run-clear screen. Starts the countdown on the first close.
-- Returns status ("closed" | "all" | "timeout") or nil, reason.
function RunClear.close(rc, seat, inst, online, now, tick, duration)
  local cur = rc.current
  if not cur then bump(rc, "rejected"); return nil, "no run-clear screen open" end
  if inst ~= nil and cur.inst ~= inst then
    finish(rc, "room", "room changed", now, tick)
    bump(rc, "rejected")
    return nil, "no run-clear screen open"
  end
  if not contains(online, seat) then bump(rc, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  local already = cur.closed[seat] == true
  cur.closed[seat] = true
  if not cur.deadline then
    cur.deadline = now + (duration or RunClear.DURATION)
    cur.timerStartedAt = now
    cur.firstCloser = seat
  end
  if not already then bump(rc, "seatClosed") end
  local res = evaluate(rc, online, now, tick)
  return res or (already and "already" or "closed")
end

-- Once per step. Returns finished result, finishedRecord if it ended this step.
function RunClear.update(rc, inst, online, now, tick)
  local cur = rc.current
  if not cur then return nil end
  if inst ~= nil and cur.inst ~= inst then return finish(rc, "room", "room changed", now, tick) end
  return evaluate(rc, online, now, tick)
end

local function seatState(cur, seat)
  if not contains(cur.online, seat) then return "offline" end
  return cur.closed[seat] and "closed" or "open"
end

-- snap2 room.clear (D041/D061-2).
function RunClear.view(rc, inst, now, maxPlayers)
  local cur = rc and rc.current
  if not cur or (inst ~= nil and cur.inst ~= inst) then return nil end
  local closed = {}
  for seat = 1, maxPlayers do closed[seat] = seatState(cur, seat) end
  local left
  if cur.deadline then
    left = math.floor(math.max(0, cur.deadline - now) * 10 + 0.5) / 10
  end
  return {
    id = cur.id,
    kind = cur.kind,
    time = cur.time,
    shrine = cur.shrine,
    msg = cur.msg,
    left = left,
    closed = closed,
  }
end

local function closedList(cur, maxPlayers)
  local parts = {}
  for seat = 1, maxPlayers do parts[#parts + 1] = seat .. ":" .. seatState(cur, seat) end
  return table.concat(parts, ",")
end

function RunClear.lines(rc, now, maxPlayers)
  local counts = {}
  for k, n in pairs(rc and rc.counts or {}) do counts[#counts + 1] = k .. ":" .. n end
  table.sort(counts)
  local lines = { ("runClear phase=%s serial=%d counts=%s"):format(rc and rc.phase or "idle", rc and rc.serial or 0,
    #counts > 0 and table.concat(counts, ",") or "none") }
  local cur = rc and rc.current
  if cur then
    lines[#lines + 1] = ("runClearOpen id=%d inst=%s kind=%s time=%.2f shrine=%s msg=%s left=%s first=%s seats=%s"):format(
      cur.id, tostring(cur.inst), tostring(cur.kind), cur.time or 0, tostring(cur.shrine or 0),
      tostring(cur.msg or "none"), cur.deadline and ("%.1f"):format(math.max(0, cur.deadline - now)) or "none",
      tostring(cur.firstCloser or "none"), closedList(cur, maxPlayers))
  end
  local last = rc and rc.last
  if last then
    lines[#lines + 1] = ("runClearLast id=%d inst=%s kind=%s result=%s reason=%s first=%s elapsed=%.3f seats=%s"):format(
      last.id, tostring(last.inst), tostring(last.kind), tostring(last.result),
      tostring(last.reason or "none"):gsub("%s", "_"), tostring(last.firstCloser or "none"),
      (last.decidedAt or last.t0) - last.t0, closedList(last, maxPlayers))
  end
  return lines
end

return RunClear
