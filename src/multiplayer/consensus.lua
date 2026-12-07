-- Generic multi-seat vote / consensus primitive (B11). Pure Lua; no game or
-- socket dependencies.
--
-- Shared by cross-room exit vote (multiplayer/exit_vote.lua, unanimous confirm /
-- unanimous cancel / deadline timeout) and shared main-story dialogue choice
-- votes (multiplayer/dialogue.lua, majority / tie-breaker / wait-decider).

local Consensus = {}

function Consensus.contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then return true end
  end
  return false
end

-- Lowest online seat (acts for an offline initiator).
function Consensus.representative(online)
  local best
  for _, seat in ipairs(online or {}) do
    if not best or seat < best then best = seat end
  end
  return best
end

-- Deciding seat: `initiator` if online, else the lowest online seat.
function Consensus.decider(initiator, online)
  if initiator ~= nil and Consensus.contains(online, initiator) then return initiator end
  return Consensus.representative(online)
end

-- Creates a consensus vote instance.
-- opts:
--   now          start timestamp (default 0)
--   duration     countdown in seconds (default 30)
--   initiator    seat id that opened the vote (optional)
--   initialVotes optional table { [seat] = vote }
--   online       optional initial participant seat list
function Consensus.new(opts)
  opts = opts or {}
  local now = opts.now or 0
  local duration = opts.duration or 30
  local votes = {}
  for seat, v in pairs(opts.initialVotes or {}) do votes[seat] = v end
  return {
    t0 = now,
    deadline = now + duration,
    initiator = opts.initiator,
    online = { table.unpack(opts.online or {}) },
    votes = votes,
    dropped = 0,
    waitDecider = false,
    result = nil,
    reason = nil,
  }
end

-- Syncs online seats: clears any vote cast by a seat that went offline (D022),
-- incrementing `c.dropped` for each cleared vote.
function Consensus.syncOnline(c, online)
  c.online = { table.unpack(online or {}) }
  for seat in pairs(c.votes) do
    if not Consensus.contains(c.online, seat) then
      c.votes[seat] = nil
      c.dropped = (c.dropped or 0) + 1
    end
  end
  return c.online
end

function Consensus.cast(c, seat, vote)
  c.votes[seat] = vote
end

-- Tallies votes over 1..optionCount among `c.online`.
-- Returns bestCount, tiedOptions (ascending list of tied 1-based options).
function Consensus.tally(c, optionCount)
  local counts = {}
  for _, seat in ipairs(c.online or {}) do
    local k = c.votes[seat]
    if k ~= nil then counts[k] = (counts[k] or 0) + 1 end
  end
  local best, tied = 0, {}
  for k = 1, optionCount do
    local v = counts[k] or 0
    if v > best then
      best, tied = v, { k }
    elseif v == best and v > 0 then
      tied[#tied + 1] = k
    end
  end
  return best, tied
end

-- Evaluates unanimous confirm/cancel + deadline mode (D039 exit vote).
-- Returns result ("go" | "void" | "timeout"), reason, or nil if still open.
function Consensus.evaluateUnanimous(c, online, now, confirmVal, cancelVal)
  if c.result ~= nil then return nil end
  Consensus.syncOnline(c, online)
  if #c.online == 0 then
    c.result, c.reason = "void", "no online seat"
    return c.result, c.reason
  end
  confirmVal = confirmVal or "confirm"
  cancelVal = cancelVal or "cancel"
  local confirmed, cancelled = 0, 0
  for _, seat in ipairs(c.online) do
    if c.votes[seat] == confirmVal then confirmed = confirmed + 1 end
    if c.votes[seat] == cancelVal then cancelled = cancelled + 1 end
  end
  if confirmed == #c.online then
    c.result, c.reason = "go", "all confirmed"
    return c.result, c.reason
  end
  if cancelled == #c.online then
    c.result, c.reason = "void", "all cancelled"
    return c.result, c.reason
  end
  if now >= c.deadline then
    c.result, c.reason = "timeout", "deadline"
    return c.result, c.reason
  end
  return nil
end

-- Evaluates majority + tie-breaker + wait-decider mode (D057 main-story vote).
-- Returns chosenOption (int), reason (string), or nil if still open.
function Consensus.evaluateMajority(c, optionCount, online, now)
  if c.result ~= nil then return nil end
  Consensus.syncOnline(c, online)
  if #c.online == 0 then return nil end
  local who = Consensus.decider(c.initiator, c.online)
  if c.waitDecider then
    local k = c.votes[who]
    if k ~= nil then
      c.result, c.reason = k, "talker"
      return c.result, c.reason
    end
    return nil
  end
  local all = true
  for _, seat in ipairs(c.online) do
    if c.votes[seat] == nil then all = false; break end
  end
  local expired = now >= c.deadline
  if not all and not expired then return nil end
  local best, tied = Consensus.tally(c, optionCount)
  if best == 0 then
    c.waitDecider = true
    return nil
  end
  if #tied == 1 then
    c.result = tied[1]
    c.reason = (expired and not all) and "deadline majority" or "majority"
    return c.result, c.reason
  end
  for _, seat in ipairs({ c.initiator, who }) do
    local k = seat ~= nil and c.votes[seat] or nil
    if k ~= nil and Consensus.contains(tied, k) then
      c.result, c.reason = k, "tie talker"
      return c.result, c.reason
    end
  end
  c.result, c.reason = tied[1], "tie lowest"
  return c.result, c.reason
end

-- Per-seat state projection: offlineVal when not online, else cast vote or
-- pendingVal.
function Consensus.seatState(c, seat, pendingVal, offlineVal, online)
  local list = online or (c and c.online) or {}
  if not Consensus.contains(list, seat) then return offlineVal end
  local v = c and c.votes and c.votes[seat]
  if v ~= nil then return v end
  return pendingVal
end

-- Remaining countdown seconds; when `roundTenths` is true, rounds to 0.1 s.
function Consensus.remaining(c, now, finished, roundTenths)
  local rem = (finished or not c) and 0 or math.max(0, c.deadline - (now or c.t0 or 0))
  if roundTenths then return math.floor(rem * 10 + 0.5) / 10 end
  return rem
end

return Consensus
