-- Seat presence (D080): the one online state every consumer reads.
--
-- Each seat's record is online | suspect | offline. The authority hears a
-- seat through its upstream stream (D074/D080): every play client sends at
-- least one frame per network step (input, receipts, votes, or the minimal
-- `up` frame when it had nothing else), so the arrival of any frame is the
-- seat's heartbeat. The authority polls the time since the last arrival:
--
--   gap >= suspect seconds -> suspect (reason heartbeat-timeout); still online
--                            for every consumer, shown in the readback;
--   gap >= offline seconds -> offline (reason heartbeat-timeout); the server
--                            closes the connection and releases the seat;
--   a frame arrives        -> a suspect seat is online again (reason heartbeat).
--
-- A closed connection is offline at once (reason closed); an explicit
-- offline command (console `player remove`) is reason offline-msg. A crashed
-- or hung game often sends no goodbye and may keep its socket open (a script
-- error dialog stops the game thread with the process alive), so presence
-- never waits for a close alone (D080). The timeouts are timeout protection
-- (D079): the state changes on events (a frame, a close) and the one poll.
--
-- A record whose stream never started (lastAt nil: a seat made by the
-- console without a connection) has no heartbeat to time out.
--
-- Pure: the caller passes the clock. protocol/session.lua owns the records
-- (slot.presence); authority/server.lua feeds them.

local Presence = {}

Presence.STATES = { online = true, suspect = true, offline = true }
Presence.REASONS = { joined = true, heartbeat = true, ["heartbeat-timeout"] = true, closed = true, ["offline-msg"] = true }
Presence.SUSPECT_SECONDS = 3
Presence.OFFLINE_SECONDS = 10
Presence.TRAIL = 6 -- transitions kept for the readback
Presence.LONG_GAP = 0.5 -- arrival gaps at least this long are kept (readback longGaps)
Presence.LONG_GAPS = 4

local function positive(value)
  value = tonumber(value)
  return value and value > 0 and value < math.huge and value or nil
end

-- The two timeouts from the plugin config (config.presenceSuspectSeconds,
-- config.presenceOfflineSeconds); offline is never below suspect.
function Presence.seconds(config)
  local cfg = type(config) == "table" and config or {}
  local suspect = positive(cfg.presenceSuspectSeconds) or Presence.SUSPECT_SECONDS
  local offline = positive(cfg.presenceOfflineSeconds) or Presence.OFFLINE_SECONDS
  if offline < suspect then offline = suspect end
  return suspect, offline
end

local function move(rec, state, reason, now)
  if rec.state == state then return false end
  rec.state, rec.reason, rec.since = state, reason, now
  rec.transitions = rec.transitions + 1
  local trail = rec.trail
  trail[#trail + 1] = state .. ":" .. reason
  if #trail > Presence.TRAIL then table.remove(trail, 1) end
  return true
end

function Presence.online(rec)
  assert(type(rec) == "table" and Presence.STATES[rec.state], "seat without a presence record (D080: use Session)")
  return rec.state ~= "offline"
end

-- A seat joins (or rejoins): online; its heartbeat starts with its first frame.
function Presence.join(rec, now)
  rec = rec or { state = "offline", reason = "closed", transitions = 0, trail = {}, frames = 0, maxGap = 0, longGaps = {} }
  rec.lastAt, rec.joinedAt = nil, now
  move(rec, "online", "joined", now)
  return rec
end

-- Any frame of the seat's stream arrived at `now`.
function Presence.heard(rec, now)
  if rec.state == "offline" then return false end
  if rec.lastAt then
    local gap = now - rec.lastAt
    if gap > rec.maxGap then rec.maxGap = gap end
    if gap >= Presence.LONG_GAP then
      local long = rec.longGaps
      long[#long + 1] = ("%.3f:%.3f"):format(now, gap)
      if #long > Presence.LONG_GAPS then table.remove(long, 1) end
    end
  end
  rec.lastAt = now
  rec.frames = rec.frames + 1
  if rec.state == "suspect" then move(rec, "online", "heartbeat", now) end
  return true
end

-- The connection closed (reason closed) or an explicit offline (offline-msg).
-- An offline seat keeps the reason that took it offline.
function Presence.leave(rec, reason, now)
  assert(Presence.REASONS[reason], "unknown presence reason " .. tostring(reason))
  return move(rec, "offline", reason, now)
end

-- The poll: returns the new state when this call changed it.
function Presence.check(rec, now, suspect, offline)
  if rec.state == "offline" or not rec.lastAt then return nil end
  local gap = now - rec.lastAt
  if gap >= offline then
    move(rec, "offline", "heartbeat-timeout", now)
    return "offline"
  end
  if gap >= suspect and rec.state == "online" then
    move(rec, "suspect", "heartbeat-timeout", now)
    return "suspect"
  end
  return nil
end

local function stamp(value)
  return value and ("%.3f"):format(value) or "none"
end

-- presence seat=<s> state=<state> reason=<reason> since=<t> last=<t> gap=<s>
-- maxGap=<s> frames=<n> transitions=<n> trail=<state:reason,...> longGaps=<arrival:gap,...>
function Presence.line(seat, rec, now)
  return ("presence seat=%d state=%s reason=%s since=%s last=%s gap=%s maxGap=%.3f frames=%d transitions=%d trail=%s longGaps=%s"):format(
    seat, rec.state, rec.reason, stamp(rec.since), stamp(rec.lastAt),
    rec.lastAt and now and ("%.3f"):format(now - rec.lastAt) or "none", rec.maxGap, rec.frames, rec.transitions,
    #rec.trail > 0 and table.concat(rec.trail, ",") or "none", #rec.longGaps > 0 and table.concat(rec.longGaps, ",") or "none")
end

return Presence
