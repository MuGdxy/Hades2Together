-- Authority global real-time outbound network traffic monitor (D122).
-- Tracks real-time KB/s (1s sliding window), 1s peak KB/s, cumulative bytes,
-- and frame counts globally, per-category (snap2 / ev2 / hubStream / other),
-- and per-seat. Strictly O(1) per sent frame and O(seats) memory.

local NetTraffic = {
  KINDS = { "snap2", "ev2", "hubStream", "other" },
}

local HUB_STREAM_TYPES = {
  hubVersion = true,
  hubChunk = true,
  hubCommit = true,
  hubPeers = true,
}

function NetTraffic.classify(msgType)
  if msgType == "snap2" then return "snap2" end
  if msgType == "ev2" then return "ev2" end
  if HUB_STREAM_TYPES[msgType] then return "hubStream" end
  return "other"
end

local function newBucket()
  return {
    bytes = 0,
    frames = 0,
    winStart = nil,
    winBytes = 0,
    prevBps = 0,
    peakBps = 0,
  }
end

local function newGroup()
  local byKind = {}
  for _, k in ipairs(NetTraffic.KINDS) do
    byKind[k] = newBucket()
  end
  return {
    total = newBucket(),
    byKind = byKind,
  }
end

function NetTraffic.new()
  local st = newGroup()
  st.seats = {}
  return st
end

local function ensure(st)
  if type(st) ~= "table" then return NetTraffic.new() end
  if type(st.total) ~= "table" then st.total = newBucket() end
  if type(st.byKind) ~= "table" then st.byKind = {} end
  for _, k in ipairs(NetTraffic.KINDS) do
    if type(st.byKind[k]) ~= "table" then st.byKind[k] = newBucket() end
  end
  if type(st.seats) ~= "table" then st.seats = {} end
  return st
end

local function rollover(b, now)
  if b.winStart == nil then
    b.winStart = now
    b.winBytes = 0
    b.prevBps = 0
    return
  end
  local elapsed = now - b.winStart
  if elapsed < 0 then
    b.winStart = now
    return
  end
  if elapsed >= 2.0 then
    if b.winBytes > b.peakBps then b.peakBps = b.winBytes end
    b.prevBps = 0
    b.winBytes = 0
    b.winStart = now
  elseif elapsed >= 1.0 then
    local rate = b.winBytes / elapsed
    if rate > b.peakBps then b.peakBps = rate end
    b.prevBps = rate
    b.winBytes = 0
    b.winStart = now
  end
end

local function liveBps(b, now)
  if b.winStart == nil then return 0 end
  local elapsed = now - b.winStart
  if elapsed < 0 then elapsed = 0 end
  if elapsed >= 2.0 then
    return 0
  elseif elapsed >= 1.0 then
    return b.winBytes / elapsed
  end
  return b.winBytes + b.prevBps * (1.0 - elapsed)
end

local function addToBucket(b, byteCount, now)
  rollover(b, now)
  b.bytes = b.bytes + byteCount
  b.frames = b.frames + 1
  b.winBytes = b.winBytes + byteCount
  local cur = liveBps(b, now)
  if cur > b.peakBps then b.peakBps = cur end
end

local function round2(v)
  return math.floor(v * 100 + 0.5) / 100
end

local function readBucket(b, now)
  if type(b) ~= "table" then
    return { kbps = 0, peakKbps = 0, bytes = 0, frames = 0 }
  end
  local cur = liveBps(b, now)
  local peak = math.max(b.peakBps or 0, cur)
  return {
    kbps = round2(cur / 1024),
    peakKbps = round2(peak / 1024),
    bytes = b.bytes or 0,
    frames = b.frames or 0,
  }
end

function NetTraffic.record(st, seat, msgType, byteCount, now)
  st = ensure(st)
  if type(byteCount) ~= "number" or byteCount <= 0 or byteCount ~= byteCount then
    return st
  end
  now = type(now) == "number" and now or os.clock()
  local cat = NetTraffic.classify(msgType)
  addToBucket(st.total, byteCount, now)
  addToBucket(st.byKind[cat], byteCount, now)
  if type(seat) == "number" and seat >= 1 and seat == math.floor(seat) then
    local sg = st.seats[seat]
    if not sg then
      sg = newGroup()
      st.seats[seat] = sg
    end
    addToBucket(sg.total, byteCount, now)
    addToBucket(sg.byKind[cat], byteCount, now)
  end
  return st
end

function NetTraffic.snapshot(st, now)
  st = ensure(st)
  now = type(now) == "number" and now or os.clock()
  local byKind = {}
  for _, k in ipairs(NetTraffic.KINDS) do
    byKind[k] = readBucket(st.byKind[k], now)
  end
  local seats = {}
  local seatIds = {}
  for seat in pairs(st.seats) do seatIds[#seatIds + 1] = seat end
  table.sort(seatIds)
  for _, seat in ipairs(seatIds) do
    local sg = st.seats[seat]
    local sbk = {}
    for _, k in ipairs(NetTraffic.KINDS) do
      sbk[k] = readBucket(sg.byKind[k], now)
    end
    seats[tostring(seat)] = {
      seat = seat,
      total = readBucket(sg.total, now),
      byKind = sbk,
    }
  end
  return {
    total = readBucket(st.total, now),
    byKind = byKind,
    seats = seats,
  }
end

function NetTraffic.lines(st, now)
  local snap = NetTraffic.snapshot(st, now)
  local t = snap.total
  local bk = snap.byKind
  local out = {
    ("netTraffic totalKBps=%.2f peakKBps=%.2f totalBytes=%d snap2=%.2f/%.2f/%d ev2=%.2f/%.2f/%d hubStream=%.2f/%.2f/%d other=%.2f/%.2f/%d"):format(
      t.kbps, t.peakKbps, t.bytes,
      bk.snap2.kbps, bk.snap2.peakKbps, bk.snap2.bytes,
      bk.ev2.kbps, bk.ev2.peakKbps, bk.ev2.bytes,
      bk.hubStream.kbps, bk.hubStream.peakKbps, bk.hubStream.bytes,
      bk.other.kbps, bk.other.peakKbps, bk.other.bytes),
  }
  local seatIds = {}
  for seat in pairs(st and st.seats or {}) do seatIds[#seatIds + 1] = seat end
  table.sort(seatIds)
  for _, seat in ipairs(seatIds) do
    local s = snap.seats[tostring(seat)]
    local stot, sbk = s.total, s.byKind
    out[#out + 1] = ("netTrafficSeat seat=%d totalKBps=%.2f peakKBps=%.2f totalBytes=%d snap2=%.2f/%.2f/%d ev2=%.2f/%.2f/%d hubStream=%.2f/%.2f/%d other=%.2f/%.2f/%d"):format(
      seat, stot.kbps, stot.peakKbps, stot.bytes,
      sbk.snap2.kbps, sbk.snap2.peakKbps, sbk.snap2.bytes,
      sbk.ev2.kbps, sbk.ev2.peakKbps, sbk.ev2.bytes,
      sbk.hubStream.kbps, sbk.hubStream.peakKbps, sbk.hubStream.bytes,
      sbk.other.kbps, sbk.other.peakKbps, sbk.other.bytes)
  end
  return out
end

return NetTraffic
