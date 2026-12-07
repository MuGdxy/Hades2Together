-- Generic all-seat synchronization barrier primitive (B11). Pure Lua; no game
-- or socket dependencies.
--
-- Shared by room-entry sync (multiplayer/room_sync.lua), locking cutscenes
-- (multiplayer/cutscene.lua), per-seat run-clear screens (multiplayer/run_clear.lua),
-- and main-story NPC gathering (multiplayer/dialogue.lua, hack/hub_talk.lua).
--
-- Supports:
--   - Dynamic participant sets (syncParticipants) or prune-only sets (offline
--     exemption D080: dropped seats never block; late joiners do not block an
--     already-open cutscene barrier).
--   - Monotonic marks (ready / done / skipped) and continuous readiness maps
--     (gather reasons where seats may enter and leave "ok").
--   - Immediate timeout (startedAt + timeout) or deferred deadline (started on
--     the first seat's mark, D039/D061-2).
--   - Optional server-idle guard (D079).

local Barrier = {}

function Barrier.validSeconds(value, default)
  if type(value) == "number" and value == value and value > 0 and value < math.huge then
    return value
  end
  return default
end

function Barrier.normalizeSeats(list)
  local seen, out = {}, {}
  for _, seat in ipairs(list or {}) do
    if type(seat) == "number" and seat >= 1 and seat % 1 == 0 and not seen[seat] then
      seen[seat] = true
      out[#out + 1] = seat
    end
  end
  table.sort(out)
  return out, seen
end

function Barrier.contains(list, seat)
  for _, value in ipairs(list or {}) do
    if value == seat then return true end
  end
  return false
end

-- Creates an active barrier.
-- opts:
--   participants     sorted/unsorted list of seat ids (optional, default {})
--   now              start timestamp (optional, default 0)
--   timeout          deadline duration in seconds (optional, nil = no timeout)
--   deferredDeadline true -> deadline starts only on the first mark (optional)
--   idleSeconds      optional server-idle guard duration
--   seenAt           initial server-seen timestamp for idle guard (optional)
--   pruneOnly        true -> syncParticipants removes offline seats only
--   pendingLabel     initial per-seat label in `states` (optional)
function Barrier.new(opts)
  opts = opts or {}
  local seats = Barrier.normalizeSeats(opts.participants)
  local states = {}
  if opts.pendingLabel ~= nil then
    for _, seat in ipairs(seats) do states[seat] = opts.pendingLabel end
  end
  local now = opts.now or 0
  local timeout = opts.timeout
  local deferred = opts.deferredDeadline == true
  return {
    active = true,
    participants = seats,
    marks = {},
    states = states,
    pendingLabel = opts.pendingLabel,
    pruneOnly = opts.pruneOnly == true,
    deferredDeadline = deferred,
    startedAt = now,
    timeout = timeout,
    deadline = (not deferred and timeout) and (now + timeout) or nil,
    idleSeconds = opts.idleSeconds,
    seenAt = opts.seenAt,
    firstMarker = nil,
    timerStartedAt = nil,
    decidedAt = nil,
    reason = nil,
    missing = {},
  }
end

-- Sorted list of participating seats without a mark yet.
function Barrier.pending(b)
  local out = {}
  if not b then return out end
  for _, seat in ipairs(b.participants or {}) do
    if b.marks[seat] == nil then out[#out + 1] = seat end
  end
  return out
end

function Barrier.isReady(b, seat)
  return b ~= nil and b.marks[seat] ~= nil
end

-- Marks `seat` as ready (with `value`, default true) at timestamp `now`.
-- When `deferredDeadline` is enabled and no deadline is set yet, starts the
-- countdown using `deferredDuration or b.timeout`.
-- Returns alreadyMarked (bool).
function Barrier.mark(b, seat, value, now, deferredDuration)
  local already = b.marks[seat] ~= nil
  if not already then
    local val = value == nil and true or value
    b.marks[seat] = { value = val, at = now }
    b.states[seat] = val
  end
  if b.deferredDeadline and not b.deadline then
    local dur = deferredDuration or b.timeout
    if dur then
      b.deadline = (now or 0) + dur
      b.timerStartedAt = now
      b.firstMarker = seat
    end
  end
  return already
end

-- Updates participating seats.
--   pruneOnly = true: drops seats missing from `seatList` and clears their
--     marks/states; never adds new seats.
--   pruneOnly = false: replaces `participants` with normalized `seatList`
--     while keeping existing marks intact.
function Barrier.syncParticipants(b, seatList)
  local seats, set = Barrier.normalizeSeats(seatList)
  if b.pruneOnly then
    local kept = {}
    for _, seat in ipairs(b.participants or {}) do
      if set[seat] then
        kept[#kept + 1] = seat
      else
        b.marks[seat] = nil
        b.states[seat] = nil
      end
    end
    b.participants = kept
  else
    b.participants = seats
  end
  return b.participants
end

-- Continuous readiness sync for gather barriers: `reasons` maps seat -> reason
-- string ("ok" marks ready; "offline" is excluded; anything else is pending).
-- If `onlineSeats` is supplied, uses it as the participant list; otherwise
-- derives participants from non-"offline" keys of `reasons`.
function Barrier.syncReasons(b, reasons, onlineSeats)
  local participants
  if onlineSeats ~= nil then
    participants = Barrier.normalizeSeats(onlineSeats)
  else
    local list = {}
    for seat, why in pairs(reasons or {}) do
      if why ~= "offline" then list[#list + 1] = seat end
    end
    participants = Barrier.normalizeSeats(list)
  end
  b.participants = participants
  b.marks = {}
  b.states = {}
  for seat, why in pairs(reasons or {}) do
    b.states[seat] = why
    if why == "ok" then b.marks[seat] = { value = "ok" } end
  end
  return participants
end

function Barrier.touch(b, now)
  if b then b.seenAt = now end
end

-- Finishes the barrier with `reason` at `now`. Captures `missing` on timeout.
function Barrier.finish(b, reason, now, captureMissing)
  if not b or not b.active then return false end
  if captureMissing or reason == "timeout" then
    b.missing = Barrier.pending(b)
  else
    b.missing = {}
  end
  b.active = false
  b.reason = reason
  b.decidedAt = now
  return true
end

-- Evaluates only timeout and idle guards (without checking participant counts),
-- used when polling a held coroutine before participants are known.
function Barrier.checkGuards(b, now, labels)
  if not b or not b.active then return false, nil end
  labels = labels or {}
  now = now or 0
  if b.idleSeconds and (not b.seenAt or (now - b.seenAt) > b.idleSeconds) then
    local r = labels.idle or "idle"
    Barrier.finish(b, r, now, false)
    return true, r
  end
  if b.deadline and now >= b.deadline then
    local r = labels.timeout or "timeout"
    Barrier.finish(b, r, now, true)
    return true, r
  end
  return false, nil
end

-- Evaluates completion: empty participants, all marked, idle guard, deadline.
-- `labels` maps outcomes to domain-specific reason strings:
--   { empty = ..., ready = ..., timeout = ..., idle = ... }
-- Returns finished (bool), reason (string | nil).
function Barrier.check(b, now, labels)
  if not b or not b.active then return false, nil end
  labels = labels or {}
  now = now or 0
  if #b.participants == 0 then
    local r = labels.empty or "empty"
    Barrier.finish(b, r, now, false)
    return true, r
  end
  if #Barrier.pending(b) == 0 then
    local r = labels.ready or "ready"
    Barrier.finish(b, r, now, false)
    return true, r
  end
  return Barrier.checkGuards(b, now, labels)
end

-- Remaining seconds until deadline (nil if no deadline). When `roundTenths` is
-- true, rounds to nearest 0.1 s for compact wire snapshots.
function Barrier.remaining(b, now, roundTenths)
  if not b or not b.deadline then return nil end
  local rem = math.max(0, b.deadline - (now or b.startedAt or 0))
  if roundTenths then return math.floor(rem * 10 + 0.5) / 10 end
  return rem
end

return Barrier
