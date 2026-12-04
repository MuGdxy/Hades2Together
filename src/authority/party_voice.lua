-- D114/D128: Authority-side text-bandwidth party voice router (zero engine dependencies).
-- Maintains a bounded O(1) RingLog of recent partyVoice events with monotonic `seq`,
-- caches the latest `voice_descriptor` per seat for late-joining peers, enforces
-- server-authoritative `seat` binding (anti-spoofing), and rate-limits `interim` frames.

local Messages = import("protocol/messages.lua")
local RingLog = import("authority/ring_log.lua")

local PartyVoice = {
  STATE_SCHEMA = 1,
  DEFAULT_CAPACITY = 256,
  DEFAULT_INTERIM_INTERVAL_SEC = 0.15,
  DEFAULT_MAX_PLAYERS = 4,
}
PartyVoice.__index = PartyVoice

local function isSeatInt(v, maxPlayers)
  return type(v) == "number" and v >= 1 and v <= maxPlayers and v % 1 == 0
end

local function copyFrame(src)
  local out = {}
  for k, v in pairs(src) do
    if k == "fallbackVoice" and type(v) == "table" then
      local fb = {}
      for fk, fv in pairs(v) do fb[fk] = fv end
      out[k] = fb
    else
      out[k] = v
    end
  end
  return out
end

function PartyVoice.new(opts)
  opts = type(opts) == "table" and opts or {}
  local cap = type(opts.capacity) == "number" and opts.capacity or PartyVoice.DEFAULT_CAPACITY
  local maxPlayers = type(opts.maxPlayers) == "number" and math.floor(opts.maxPlayers) or PartyVoice.DEFAULT_MAX_PLAYERS
  if maxPlayers < 1 then maxPlayers = 1 end
  if maxPlayers > Messages.VIEW_LIMITS.seats then maxPlayers = Messages.VIEW_LIMITS.seats end
  local interimInterval = type(opts.interimIntervalSec) == "number" and opts.interimIntervalSec >= 0
    and opts.interimIntervalSec or PartyVoice.DEFAULT_INTERIM_INTERVAL_SEC

  return setmetatable({
    log = RingLog.new(cap),
    maxPlayers = maxPlayers,
    interimIntervalSec = interimInterval,
    descriptors = {},
    lastInterimAt = {},
    accepted = 0,
    rejected = 0,
    throttled = 0,
  }, PartyVoice)
end

function PartyVoice:setMaxPlayers(maxPlayers)
  if type(maxPlayers) == "number" and maxPlayers >= 1 then
    local n = math.floor(maxPlayers)
    if n > Messages.VIEW_LIMITS.seats then n = Messages.VIEW_LIMITS.seats end
    self.maxPlayers = n
  end
end

function PartyVoice:accept(seat, msg, now)
  if not isSeatInt(seat, self.maxPlayers) then
    self.rejected = self.rejected + 1
    return nil, "invalid seat"
  end
  local hasAudio, badKey = Messages.hasForbiddenPartyVoiceKey(msg)
  if hasAudio then
    self.rejected = self.rejected + 1
    return nil, "audio payload forbidden: " .. tostring(badKey)
  end
  if not Messages.validPartyVoice(msg, self.maxPlayers) then
    self.rejected = self.rejected + 1
    return nil, "invalid partyVoice"
  end

  local tsNow = type(now) == "number" and now or os.clock()
  if msg.kind == "interim" and msg.done ~= true then
    local prev = self.lastInterimAt[seat]
    if prev ~= nil and (tsNow - prev) < self.interimIntervalSec then
      self.throttled = self.throttled + 1
      return nil, "throttled"
    end
    self.lastInterimAt[seat] = tsNow
  end

  local frame = copyFrame(msg)
  frame.t = "partyVoice"
  frame.v = Messages.PARTY_VOICE_VERSION
  -- Security invariant: authoritative seat always comes from the authenticated connection/caller.
  frame.seat = seat
  frame.seq = nil
  if frame.ts == nil then frame.ts = tsNow end
  if frame.kind == "voice_descriptor" then
    if frame.language == nil then frame.language = "zh-CN" end
    if frame.speakerKind == nil then frame.speakerKind = "human" end
  end

  local summary = ("seat=%d kind=%s sender=%s"):format(seat, tostring(frame.kind), tostring(frame.senderName or ""))
  local entry = RingLog.push(self.log, "info", "partyVoice", summary, tsNow)
  frame.seq = entry.seq
  entry.event = copyFrame(frame)

  if frame.kind == "voice_descriptor" then
    self.descriptors[seat] = copyFrame(frame)
  end
  self.accepted = self.accepted + 1
  return frame
end

function PartyVoice:descriptorsList()
  local seats = {}
  for seat in pairs(self.descriptors) do
    seats[#seats + 1] = seat
  end
  table.sort(seats)
  local list = {}
  for _, seat in ipairs(seats) do
    list[#list + 1] = copyFrame(self.descriptors[seat])
  end
  return list
end

function PartyVoice:snapshot(sinceSeq)
  local cursor = (type(sinceSeq) == "number" and sinceSeq == sinceSeq and sinceSeq >= 0) and math.floor(sinceSeq) or 0
  local entries = RingLog.query(self.log, { sinceSeq = cursor })
  local events = {}
  for i = 1, #entries do
    local ev = entries[i].event
    if type(ev) == "table" then
      events[#events + 1] = copyFrame(ev)
    end
  end
  return {
    seq = self.log.seq or 0,
    descriptors = self:descriptorsList(),
    events = events,
  }
end

function PartyVoice:summary()
  return {
    seq = self.log.seq or 0,
    capacity = self.log.cap,
    count = self.log.count or 0,
    descriptors = #self:descriptorsList(),
    accepted = self.accepted,
    rejected = self.rejected,
    throttled = self.throttled,
  }
end

return PartyVoice
