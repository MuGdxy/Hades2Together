-- Test package (D029 / D137 v0.2.0; installed as test/own_input.lua, never part
-- of the release mod): the guest's semantic CLI intent entry.
--
-- Command file (<USERPROFILE>\Hades2Together\own-input.txt): first line `<id>`,
-- then one segment per line:
--   `<moveX> <moveY> <tokens_csv_or_none> <seconds> [<aimDegrees>]`
-- Example: `0.707 -0.707 attack,dash 0.25 45` or `1 0 none 0.5`.
-- Parsed and translated exclusively by Layer-1 Phi (`input/phi.lua`) into a
-- canonical zero-source-tag Intent routed to the local Predictor (zero virtual
-- pad / zero numeric button bitmasks).

local Phi = import("input/phi.lua")
local Own = import("client/own_seat.lua")

local OwnInput = {}

function OwnInput.parseCommand(text)
  if type(text) ~= "string" then return nil end
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  local id = tonumber(lines[1] and lines[1]:match("^%s*(%d+)%s*$"))
  if not id then return nil end
  local segments = {}
  for i = 2, #lines do
    local seg, err = Phi.parseCliSegmentLine(lines[i])
    if not seg then
      return nil, ("bad segment line %d (%s)"):format(i, tostring(err))
    end
    segments[#segments + 1] = seg
  end
  return { id = id, segments = segments }
end

-- Reads the command file at most every 0.1 s; starts a script with a new id.
-- When `seatPath` (<USERPROFILE>\Hades2Together\own-input-<seat>.txt) exists,
-- prefers it over shared `path` (own-input.txt) so Seat 1 and Seat 2 can drive
-- independent movement/aim/attack scripts simultaneously.
function OwnInput.poll(own, now, path, seatPath)
  if now < (own.nextPoll or 0) then return end
  own.nextPoll = now + 0.1
  local file = seatPath and io.open(seatPath, "rb") or nil
  if not file then
    file = io.open(path, "rb")
  end
  if not file then return end
  local text = file:read("*a")
  file:close()
  local command, err = OwnInput.parseCommand(text)
  if not command then
    own.commandError = err
    return
  end
  if command.id == own.commandId then return end
  own.commandError = nil
  OwnInput.start(own, command, now)
  return true
end

function OwnInput.start(own, command, now)
  own.commandId = command.id
  own.phiAdapter = own.phiAdapter or Phi.newAdapter()
  own.segments, own.segment, own.segmentAt = command.segments, 1, now
  own.segmentFresh = true
  if #command.segments == 0 then
    own.segments = nil
    own.releasePending = true
  else
    own.releasePending = nil
  end
  Own.resetStats(own, command.id)
  own.lastInputAt, own.scriptStart = now, now
end

local function mergeTokens(accum, tokens)
  if type(tokens) ~= "table" then return accum end
  accum = accum or {}
  local seen = {}
  for i = 1, #accum do seen[accum[i]] = true end
  for i = 1, #tokens do
    local t = tokens[i]
    if not seen[t] then
      seen[t] = true
      accum[#accum + 1] = t
    end
  end
  return accum
end

local HOLD_ONLY_TOKENS = {
  sprint = true,
  block = true,
  exorcism_l = true,
  exorcism_r = true,
  exorcismL = true,
  exorcismR = true,
}

local REPEAT_ATTACK_TOKENS = {
  attack = true,
  primary = true,
  special = true,
  cast = true,
  hex = true,
}

local ATTACK_CADENCE_SEC = 0.35

local function filterSegmentTokens(tokens, isEdge, allowRepeatAttack)
  if type(tokens) ~= "table" or #tokens == 0 then return nil end
  if isEdge then return tokens end
  local out = {}
  for i = 1, #tokens do
    local t = tostring(tokens[i])
    if HOLD_ONLY_TOKENS[t] or (allowRepeatAttack and REPEAT_ATTACK_TOKENS[t]) then
      out[#out + 1] = t
    end
  end
  return #out > 0 and out or nil
end

-- Canonical Layer-1 Intent for now, or nil once the script is over (then once
-- a neutral Phi.empty() Intent so the Predictor releases).
function OwnInput.sample(own, now, opts)
  own.phiAdapter = own.phiAdapter or Phi.newAdapter()
  local segments = own.segments
  if not segments then
    if own.releasePending then
      own.releasePending = nil
      own.scriptEnd = now
      return Phi.empty(), true
    end
    return nil
  end
  local seg = segments[own.segment]
  local mergedTokens = nil
  local isEdge = false
  if seg and own.segmentFresh then
    mergedTokens = mergeTokens(mergedTokens, seg.tokens)
    isEdge = true
    own.lastActionAt = now
  end
  own.segmentFresh = nil
  while seg and now - own.segmentAt >= seg.seconds do
    own.segmentAt = own.segmentAt + seg.seconds
    own.segment = own.segment + 1
    seg = segments[own.segment]
    own.segmentStarted = nil
    if seg then
      mergedTokens = mergeTokens(mergedTokens, seg.tokens)
      isEdge = true
      own.lastActionAt = now
    end
  end
  if not seg then
    own.segments, own.scriptEnd = nil, now
    if mergedTokens and #mergedTokens > 0 then
      return Phi.fromCli(own.phiAdapter, { moveX = 0, moveY = 0, tokens = mergedTokens }, opts), true
    end
    return Phi.empty(), true
  end
  local allowRepeatAttack = (not isEdge) and (now - (own.lastActionAt or 0) >= ATTACK_CADENCE_SEC)
  local activeTokens = isEdge and (mergedTokens or seg.tokens)
    or filterSegmentTokens(seg.tokens, false, allowRepeatAttack)
  if allowRepeatAttack and activeTokens and #activeTokens > 0 then
    own.lastActionAt = now
  end
  return Phi.fromCli(own.phiAdapter, {
    moveX = seg.moveX,
    moveY = seg.moveY,
    tokens = activeTokens,
    aimDeg = seg.aimDeg,
  }, opts)
end

-- Play:scriptSample: canonical Layer-1 Intent for this step, or nil (local controls).
function OwnInput.playSample(play, now, menuOpen)
  local own = play.own
  local dir = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local seatPath = (type(play.seat) == "number" and play.seat >= 1)
    and (dir .. "own-input-" .. tostring(math.floor(play.seat)) .. ".txt") or nil
  OwnInput.poll(own, now, dir .. "own-input.txt", seatPath)
  local intent = OwnInput.sample(own, now)
  if intent and menuOpen then intent = Phi.empty() end
  return intent
end

return OwnInput
