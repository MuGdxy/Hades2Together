local BinWire = import("protocol/bin_wire.lua")
local Codec = import("protocol/codec.lua")
local Messages = import("protocol/messages.lua")
local NetBudget = import("protocol/net_budget.lua")

-- Length-prefixed Codec / BinWire messages over a non-blocking TCP socket.
--
-- D137 v0.2.0 fixes & 3-Lane scheduling (§3.4, §9.3 Bug 1A, §9.4 V-09):
--   * Explicit integer head/tail ring pointers on every send queue (ZERO length
--     operator on sparse queues) so partial socket writes never create nil-hole
--     aliasing or drop reliable frames.
--   * 3 orthogonal priority lanes:
--       lane = 0 (LANE_EVENT)    : Reliable-Ordered, highest priority, never dropped.
--       lane = 1 (LANE_SNAPSHOT) : Unreliable-Latest, coalesced per kind, <= 1150 B MTU.
--       lane = 2 (LANE_BULK)     : Reliable Bulk Paced, lowest priority, <= 2048 B TCP slice pacing.
--   * Backward-compatible send signature: supports both
--       stream:send(msg, opts)       -- D137 unified API
--       stream:send(kind, msg, opts) -- legacy API
local Tcp = {
  HOST = "127.0.0.1",
  READ_BYTES = 1024 * 1024,
  READ_SECONDS = 0.004,
  MAX_PENDING = 8 * 1024 * 1024,
  LATEST = { snap2 = true },
  CONNECT_SECONDS = 10,
  LANE_EVENT = NetBudget.LANE_EVENT,
  LANE_SNAPSHOT = NetBudget.LANE_SNAPSHOT,
  LANE_BULK = NetBudget.LANE_BULK,
  LANE1_MAX_PACKET_BYTES = NetBudget.LANE1_MAX_PACKET_BYTES,
  TCP_BULK_CHUNK_BYTES = NetBudget.TCP_BULK_CHUNK_BYTES,
}

function Tcp.connectSeconds(value)
  if type(value) == "number" and value == value and value > 0 and value < math.huge then return value end
  return Tcp.CONNECT_SECONDS
end

Tcp.STATE_SCHEMA = 2
local Stream = {}
Stream.__index = Stream
Tcp.Stream = Stream

local LANE1_WEIGHT_BURST = 4
local FLUSH_CHUNK_LIMIT = 64 * 1024

local function header(length)
  return string.char(
    math.floor(length / 16777216),
    math.floor(length / 65536) % 256,
    math.floor(length / 256) % 256,
    length % 256
  )
end

local function newLaneQueue()
  return { items = {}, head = 1, tail = 0, queued = 0 }
end

local function resetLaneQueue(q)
  q.items = {}
  q.head = 1
  q.tail = 0
  q.queued = 0
end

local function laneEmpty(q)
  return q.head > q.tail
end

local function lanePush(q, item)
  local t = q.tail + 1
  q.tail = t
  q.items[t] = item
  q.queued = q.queued + #item.bytes
end

local function lanePop(q)
  local h = q.head
  local item = q.items[h]
  q.items[h] = nil
  q.queued = q.queued - #item.bytes
  h = h + 1
  if h > q.tail then
    q.items = {}
    q.head = 1
    q.tail = 0
    q.queued = 0
  else
    q.head = h
  end
  return item
end

local function ensureLanes(stream)
  if stream.tail == nil then
    local maxIdx = 0
    if type(stream.queue) == "table" then
      for k in pairs(stream.queue) do
        if type(k) == "number" and k > maxIdx then maxIdx = k end
      end
    else
      stream.queue = {}
    end
    stream.head = stream.head or 1
    stream.tail = maxIdx
    if stream.head > stream.tail then
      stream.queue, stream.head, stream.tail = {}, 1, 0
    end
  end
  if not stream.lane1 then stream.lane1 = newLaneQueue() end
  if not stream.lane2 then stream.lane2 = newLaneQueue() end
  if stream.activeLane == nil then stream.activeLane = 0 end
  if stream.lane1Burst == nil then stream.lane1Burst = 0 end
end

local function fresh(socket)
  return setmetatable({
    socket = socket,
    incoming = "",
    needed = 4,
    queue = {},
    head = 1,
    tail = 0,
    offset = 0,
    queued = 0,
    lane1 = newLaneQueue(),
    lane2 = newLaneQueue(),
    activeLane = 0,
    lane1Burst = 0,
    readBytes = 0,
    sentBytes = 0,
    replaced = 0,
    peak = 0,
    droppedStaleSnaps = 0,
    pendingResyncReqs = {},
  }, Stream)
end

function Tcp.attach(socket, clock)
  local ok, err = socket:settimeout(0)
  if not ok then
    socket:close()
    return nil, err
  end
  if type(socket.setoption) == "function" then
    pcall(socket.setoption, socket, "tcp-nodelay", true)
  end
  local stream = fresh(socket)
  stream.clock = clock
  return stream
end

function Tcp.adopt(stream)
  if type(stream) ~= "table" then return stream end
  if stream.queue == nil then
    local pending = type(stream.outgoing) == "string" and stream.outgoing or ""
    stream.queue, stream.head, stream.tail, stream.offset, stream.queued = {}, 1, 0, 0, #pending
    if #pending > 0 then
      stream.tail = 1
      stream.queue[1] = { bytes = pending, lane = 0 }
    end
    stream.outgoing = nil
    stream.readBytes, stream.sentBytes, stream.replaced, stream.peak = 0, 0, 0, #pending
  end
  stream.droppedStaleSnaps = stream.droppedStaleSnaps or 0
  stream.pendingResyncReqs = stream.pendingResyncReqs or {}
  ensureLanes(stream)
  if getmetatable(stream) ~= Stream then
    setmetatable(stream, Stream)
  end
  return stream
end

function Stream:takeResyncReqs()
  local list = self.pendingResyncReqs
  if type(list) ~= "table" or #list == 0 then return nil end
  self.pendingResyncReqs = {}
  return list
end

function Tcp.listen(api, port, address)
  local socket, err = api.tcp()
  if not socket then
    return nil, err
  end
  local ok
  ok, err = socket:bind(address or Tcp.HOST, port)
  if ok then
    ok, err = socket:listen()
  end
  if ok then
    ok, err = socket:settimeout(0)
  end
  if not ok then
    socket:close()
    return nil, err
  end
  return socket
end

function Tcp.connect(api, port, address, background, seconds)
  seconds = Tcp.connectSeconds(seconds)
  local socket, err = api.tcp()
  if not socket then
    return nil, err
  end
  local ok
  ok, err = socket:settimeout(background and 0 or seconds)
  if ok then
    ok, err = socket:connect(address or Tcp.HOST, port)
  end
  if background and err == "timeout" then
    local stream, failure = Tcp.attach(socket, api.gettime)
    if stream then stream.connectBy = api.gettime() + seconds end
    return stream, failure
  end
  if not ok then
    socket:close()
    return nil, err
  end
  return Tcp.attach(socket, api.gettime)
end

function Stream:close(reason)
  if not self.closed then
    self.closed = reason or "closed"
    self.socket:close()
    self.incoming = ""
    self.queue, self.head, self.tail, self.offset, self.queued = {}, 1, 0, 0, 0
    if self.lane1 then resetLaneQueue(self.lane1) end
    if self.lane2 then resetLaneQueue(self.lane2) end
    self.activeLane = 0
    self.lane1Burst = 0
  end
end

function Stream:pending()
  local l1 = self.lane1 and self.lane1.queued or 0
  local l2 = self.lane2 and self.lane2.queued or 0
  return (self.queued + l1 + l2) - self.offset
end

function Stream:lanePending(lane)
  if lane == NetBudget.LANE_SNAPSHOT then
    local q = self.lane1 and self.lane1.queued or 0
    return q - (self.activeLane == NetBudget.LANE_SNAPSHOT and self.offset or 0)
  elseif lane == NetBudget.LANE_BULK then
    local q = self.lane2 and self.lane2.queued or 0
    return q - (self.activeLane == NetBudget.LANE_BULK and self.offset or 0)
  end
  return self.queued - (self.activeLane == NetBudget.LANE_EVENT and self.offset or 0)
end

-- Supersedes unsent frames of `kind` with tick < `tick` (or any unsent frame if
-- `anyTick` is true) on the primary Lane 0 queue without ever using length on
-- sparse tables. Preserves all frames belonging to an in-progress partial write.
local function supersedePrimary(self, kind, tick)
  local q, head, tail = self.queue, self.head, self.tail
  if head > tail then return end
  local started = (self.activeLane == 0 and self.offset > 0) and q[head] or nil
  local keepTick = started and started.kind == kind and started.tick or nil
  local kept, keptCount, removed = {}, 0, 0
  for index = head, tail do
    local frame = q[index]
    if frame.kind == kind and frame.tick < tick and frame.tick ~= keepTick and frame ~= started then
      self.queued = self.queued - #frame.bytes
      removed = removed + 1
    else
      keptCount = keptCount + 1
      kept[keptCount] = frame
    end
  end
  if removed > 0 then
    self.queue = kept
    self.head = 1
    self.tail = keptCount
    self.replaced = self.replaced + removed
  end
end

-- Supersedes unsent frames of `kind` on Lane 1 (Unreliable-Latest).
local function supersedeLane1(self, kind, tick)
  local l1 = self.lane1
  if not l1 or l1.head > l1.tail then return end
  local started = (self.activeLane == NetBudget.LANE_SNAPSHOT and self.offset > 0) and l1.items[l1.head] or nil
  local keepTick = started and started.kind == kind and started.tick or nil
  local kept, keptCount, removed = {}, 0, 0
  for index = l1.head, l1.tail do
    local frame = l1.items[index]
    local drop = frame ~= started and frame.kind == kind and (
      tick == nil or frame.tick == nil or (frame.tick < tick and frame.tick ~= keepTick)
    )
    if drop then
      l1.queued = l1.queued - #frame.bytes
      removed = removed + 1
    else
      keptCount = keptCount + 1
      kept[keptCount] = frame
    end
  end
  if removed > 0 then
    l1.items = kept
    l1.head = 1
    l1.tail = keptCount
    self.replaced = self.replaced + removed
  end
end

function Stream:hasQueuedLatest(kind)
  local q, head, tail = self.queue, self.head, self.tail
  if head <= tail then
    local started = (self.activeLane == 0 and self.offset > 0) and q[head] or nil
    local keepTick = started and started.kind == kind and started.tick or nil
    for index = head, tail do
      local frame = q[index]
      if frame.kind == kind and frame.tick ~= keepTick and frame ~= started then
        return true
      end
    end
  end
  local l1 = self.lane1
  if l1 and l1.head <= l1.tail then
    local started = (self.activeLane == NetBudget.LANE_SNAPSHOT and self.offset > 0) and l1.items[l1.head] or nil
    for index = l1.head, l1.tail do
      local frame = l1.items[index]
      if frame.kind == kind and frame ~= started then
        return true
      end
    end
  end
  return false
end

-- Drops unsent Lane 1 frames of `kind` with tick <= maxTick (e.g., when a newer
-- Lane 0 sync keyframe preempts stale Lane 1 deltas so Lane 1 never delivers an
-- older delta after a newer keyframe).
function Stream:dropQueuedLatest(kind, maxTick)
  local l1 = self.lane1
  if not l1 or l1.head > l1.tail then return 0 end
  local started = (self.activeLane == NetBudget.LANE_SNAPSHOT and self.offset > 0) and l1.items[l1.head] or nil
  local kept, keptCount, removed = {}, 0, 0
  for index = l1.head, l1.tail do
    local frame = l1.items[index]
    local drop = frame ~= started and frame.kind == kind and (
      maxTick == nil or frame.tick == nil or frame.tick <= maxTick
    )
    if drop then
      l1.queued = l1.queued - #frame.bytes
      removed = removed + 1
    else
      keptCount = keptCount + 1
      kept[keptCount] = frame
    end
  end
  if removed > 0 then
    l1.items = kept
    l1.head = 1
    l1.tail = keptCount
    self.replaced = self.replaced + removed
  end
  return removed
end

local function normalizeLane(opts)
  if type(opts) ~= "table" or opts.lane == nil then
    return nil
  end
  local lane = opts.lane
  if lane ~= NetBudget.LANE_EVENT and lane ~= NetBudget.LANE_SNAPSHOT and lane ~= NetBudget.LANE_BULK then
    return false
  end
  return lane
end

function Stream:sendEncoded(kind, bytes, tick, opts)
  if self.closed then
    return nil, self.closed
  end
  if type(bytes) ~= "string" then
    return nil, "invalid encoded payload"
  end
  if #bytes > Codec.MAX_BYTES then
    return nil, "message byte limit"
  end
  ensureLanes(self)

  local explicitLane = normalizeLane(opts)
  if explicitLane == false then
    return nil, "invalid lane"
  end
  local lane = explicitLane or NetBudget.LANE_EVENT

  if lane == NetBudget.LANE_SNAPSHOT then
    local frameBytes = 4 + #bytes
    if frameBytes > NetBudget.LANE1_MAX_PACKET_BYTES then
      return nil, "lane1 packet exceeds mtu"
    end
    supersedeLane1(self, kind, type(tick) == "number" and tick or nil)
    if self:pending() + frameBytes > Tcp.MAX_PENDING then
      return nil, "send backlog full"
    end
    lanePush(self.lane1, {
      bytes = header(#bytes) .. bytes,
      kind = kind,
      tick = type(tick) == "number" and tick or nil,
      lane = NetBudget.LANE_SNAPSHOT,
    })
    if self:pending() > self.peak then self.peak = self:pending() end
    return true, frameBytes
  elseif lane == NetBudget.LANE_BULK then
    local frameBytes = 4 + #bytes
    if self:pending() + frameBytes > Tcp.MAX_PENDING then
      return nil, "send backlog full"
    end
    lanePush(self.lane2, {
      bytes = header(#bytes) .. bytes,
      kind = nil,
      tick = nil,
      lane = NetBudget.LANE_BULK,
    })
    if self:pending() > self.peak then self.peak = self:pending() end
    return true, frameBytes
  end

  -- Lane 0 (Reliable-Ordered). Only legacy untagged snap2 calls coalesce.
  local latest = explicitLane == nil and Tcp.LATEST[kind] and type(tick) == "number"
  if latest then supersedePrimary(self, kind, tick) end
  local frameBytes = 4 + #bytes
  if self:pending() + frameBytes > Tcp.MAX_PENDING then
    return nil, "send backlog full"
  end
  local t = self.tail + 1
  self.tail = t
  self.queue[t] = {
    bytes = header(#bytes) .. bytes,
    kind = latest and kind or nil,
    tick = latest and tick or nil,
    lane = NetBudget.LANE_EVENT,
  }
  self.queued = self.queued + frameBytes
  if self:pending() > self.peak then self.peak = self:pending() end
  return true, frameBytes
end

-- Supports both:
--   stream:send(msg, opts)       -- D137 unified API (kind = msg.t)
--   stream:send(kind, msg, opts) -- legacy API
function Stream:send(a, b, c)
  if self.closed then
    return nil, self.closed
  end
  local kind, msg, opts
  if type(a) == "table" then
    msg, opts = a, b
    kind = msg.t
  else
    kind, msg, opts = a, b, c
  end
  if type(kind) ~= "string" or type(msg) ~= "table" or msg.t ~= kind then
    return nil, "invalid message kind"
  end
  local bytes
  if self.binMode and kind == "in" then
    bytes = BinWire.encodeInput(msg)
  else
    bytes = Codec.encode(msg)
  end
  local tick = msg.tick
  if tick == nil and type(msg.env) == "table" then
    tick = msg.env.viewTick
  end
  return self:sendEncoded(kind, bytes, tick, opts)
end

-- Flushes one contiguous batch from Lane 0 using explicit head..tail pointers.
-- Returns true if socket accepted the whole batch, false if blocked/closed.
local function flushPrimaryStep(self)
  local q = self.queue
  local head, tail = self.head, self.tail
  if head > tail then return true end
  self.activeLane = NetBudget.LANE_EVENT
  local first = q[head]
  local data, total
  if head == tail then
    data = self.offset > 0 and first.bytes:sub(self.offset + 1) or first.bytes
    total = #data
  else
    local parts = {}
    local partCount = 1
    local firstSlice = self.offset > 0 and first.bytes:sub(self.offset + 1) or first.bytes
    parts[1] = firstSlice
    total = #firstSlice
    local idx = head + 1
    while idx <= tail do
      local b = q[idx].bytes
      if total + #b > FLUSH_CHUNK_LIMIT then break end
      partCount = partCount + 1
      parts[partCount] = b
      total = total + #b
      idx = idx + 1
    end
    data = partCount == 1 and parts[1] or table.concat(parts)
  end

  local sent, err, partial = self.socket:send(data)
  local count = sent or partial or 0
  if count > 0 then
    self.sentBytes = self.sentBytes + count
    local remaining = count
    while remaining > 0 and self.head <= self.tail do
      local f = q[self.head]
      local avail = #f.bytes - self.offset
      if remaining >= avail then
        remaining = remaining - avail
        self.queued = self.queued - #f.bytes
        q[self.head] = nil
        self.head = self.head + 1
        self.offset = 0
      else
        self.offset = self.offset + remaining
        remaining = 0
      end
    end
    if self.head > self.tail then
      self.queue, self.head, self.tail, self.offset, self.queued = {}, 1, 0, 0, 0
    end
  end
  if count < total then
    if not sent and err ~= "timeout" then self:close(err) end
    return false
  end
  return true
end

-- Flushes a single frame from lane queue `lq` (lane 1 or lane 2).
local function flushAuxSingleFrame(self, laneId, lq)
  if laneEmpty(lq) then return true end
  self.activeLane = laneId
  local frame = lq.items[lq.head]
  local data = self.offset > 0 and frame.bytes:sub(self.offset + 1) or frame.bytes
  local total = #data
  local sent, err, partial = self.socket:send(data)
  local count = sent or partial or 0
  if count > 0 then
    self.sentBytes = self.sentBytes + count
    if count >= total then
      lanePop(lq)
      self.offset = 0
    else
      self.offset = self.offset + count
    end
  end
  if count < total then
    if not sent and err ~= "timeout" then self:close(err) end
    return false
  end
  return true
end

function Stream:flush()
  if self.closed then return end
  ensureLanes(self)

  -- If a frame on a specific lane was partially written on a prior flush,
  -- finish its remaining bytes first to keep TCP framing intact.
  if self.offset > 0 then
    if self.activeLane == NetBudget.LANE_EVENT then
      if not flushPrimaryStep(self) then return end
    elseif self.activeLane == NetBudget.LANE_SNAPSHOT then
      if not flushAuxSingleFrame(self, NetBudget.LANE_SNAPSHOT, self.lane1) then return end
    elseif self.activeLane == NetBudget.LANE_BULK then
      if not flushAuxSingleFrame(self, NetBudget.LANE_BULK, self.lane2) then return end
    end
  end

  while not self.closed do
    -- Priority 0: drain all Lane 0 frames first (strictly highest priority).
    if self.head <= self.tail then
      if not flushPrimaryStep(self) then return end
    else
      -- Priority 1: Lane 1 & Lane 2 share remaining TCP capacity at 4:1 weight.
      local hasL1 = not laneEmpty(self.lane1)
      local hasL2 = not laneEmpty(self.lane2)
      if not hasL1 and not hasL2 then
        self.activeLane = NetBudget.LANE_EVENT
        break
      end
      if hasL1 and (not hasL2 or self.lane1Burst < LANE1_WEIGHT_BURST) then
        if not flushAuxSingleFrame(self, NetBudget.LANE_SNAPSHOT, self.lane1) then return end
        self.lane1Burst = self.lane1Burst + 1
      else
        if not flushAuxSingleFrame(self, NetBudget.LANE_BULK, self.lane2) then return end
        self.lane1Burst = 0
      end
    end
  end
end

function Stream:finish(reason, deadline)
  self.closing = reason
  self.deadline = deadline
end

local function cloneSnapEnt(e)
  local copy = {}
  for k, v in pairs(e) do
    if k == "act" and type(v) == "table" then
      copy[k] = { w = v.w, ph = v.ph, t0 = v.t0 }
    else
      copy[k] = v
    end
  end
  return copy
end

local function cacheSnap2Meta(stream, msg)
  if type(msg) ~= "table" or msg.t ~= "snap2" or msg._lane1 then return end
  local entsByKey = {}
  local ents = type(msg.ents) == "table" and msg.ents or {}
  for i = 1, #ents do
    local e = ents[i]
    if type(e) == "table" and e.k ~= nil then
      entsByKey[e.k] = cloneSnapEnt(e)
    end
  end
  stream.lastSnap2Meta = {
    room = msg.room,
    ack = msg.ack,
    hud = msg.hud,
    names = msg.names,
    app = msg.app,
    own = msg.own,
    entsByKey = entsByKey,
  }
  -- D137 W5-B (Opus N-4): seed the full Lane 0 snap2_sync tick into the client's
  -- K=32 Lane 1 ring so subsequent Lane 1 deltas anchored on this ACKed tick
  -- decode without falling back to a truncated keyframe.
  if msg.parts == nil and type(msg.tick) == "number" and msg.tick > 0 and type(BinWire.seedBaseline) == "function" then
    stream.peerSnapCodec = stream.peerSnapCodec or stream.peerSnapDec or BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
    stream.peerSnapDec = stream.peerSnapCodec
    BinWire.seedBaseline(stream.peerSnapCodec, msg.tick, {
      entities = ents,
      time = msg.time,
      roomInst = msg.room and msg.room.inst or nil,
    })
  end
end

local function lane1ToSnap2(stream, raw)
  local meta = stream.lastSnap2Meta
  local metaRoomInst = meta and meta.room and meta.room.inst or nil
  local inst = raw.roomInst or metaRoomInst or 1
  local entsByKey = meta and meta.entsByKey or nil
  local sameRoomMeta = (entsByKey ~= nil)
    and (raw.roomInst == nil or metaRoomInst == nil or metaRoomInst == raw.roomInst)

  if sameRoomMeta and type(raw.despawnedKeys) == "table" then
    for i = 1, #raw.despawnedKeys do
      local dk = raw.despawnedKeys[i]
      entsByKey[dk] = nil
      if type(dk) == "number" then
        local dkInt = tostring(math.floor(dk))
        entsByKey[tostring(inst) .. ":" .. dkInt] = nil
        entsByKey[tostring(inst) .. ":p" .. dkInt] = nil
      end
    end
  end

  local ents = {}
  local emittedKeys = {}
  local rawEnts = raw.entities or {}
  for i = 1, #rawEnts do
    local src = rawEnts[i]
    local cls = src.c or "unit"
    local k = src.key
    if type(k) == "number" then
      k = tostring(inst) .. (cls == "proj" and ":p" or ":") .. tostring(math.floor(k))
    elseif type(k) ~= "string" or not Messages.validEntityKey(k) then
      k = tostring(inst) .. (cls == "proj" and ":p" or ":") .. tostring(i)
    end
    local base = sameRoomMeta and (entsByKey[k] or entsByKey[src.key]) or nil
    local e = base and cloneSnapEnt(base) or {}
    e.k = k
    e.c = cls
    if src.x ~= nil then e.x = src.x end
    if src.y ~= nil then e.y = src.y end
    e.vx = src.vx
    e.vy = src.vy
    if src.a ~= nil then e.a = src.a end
    if src.hp ~= nil then e.hp = src.hp end
    if src.mhp ~= nil then e.mhp = src.mhp end
    if src.al ~= nil then e.al = src.al end
    if type(src.tpEpoch) == "number" and src.tpEpoch >= 1 and src.tpEpoch % 1 == 0 then
      e.tp = src.tpEpoch
    end
    -- D137 W5-B (Opus N-3 / Astra #6B): overwrite dynamic presentation state
    -- unconditionally from Lane 1 (including explicit clearing back to nil).
    e.act = src.act and { w = src.act.w, ph = src.act.ph, t0 = src.act.t0 } or nil
    e.hitT = src.hitT
    e.st = src.st
    e.vis = src.vis
    e.sc = src.sc
    ents[#ents + 1] = e
    emittedKeys[k] = true
    if sameRoomMeta then
      entsByKey[k] = cloneSnapEnt(e)
    end
  end

  -- D137 W5-B (Opus N-4 double fallback): when a Lane 1 recovery packet is
  -- MTU-truncated, preserve same-room entities still cached in meta.entsByKey
  -- that did not fit into this packet so puppets never flicker or vanish.
  if sameRoomMeta and raw.truncated == true then
    local missingKeys = {}
    for mk in pairs(entsByKey) do
      if not emittedKeys[mk] then
        missingKeys[#missingKeys + 1] = mk
      end
    end
    table.sort(missingKeys, function(a, b) return tostring(a) < tostring(b) end)
    for i = 1, #missingKeys do
      ents[#ents + 1] = cloneSnapEnt(entsByKey[missingKeys[i]])
    end
  elseif sameRoomMeta and raw.isKeyframe and not raw.truncated then
    for mk in pairs(entsByKey) do
      if not emittedKeys[mk] then
        entsByKey[mk] = nil
      end
    end
  end

  local room = meta and meta.room or nil
  if room and raw.roomInst ~= nil and room.inst ~= raw.roomInst then
    room = nil
  end
  return {
    t = "snap2",
    v = Messages.VIEW,
    tick = raw.tick,
    time = raw.time,
    room = room,
    ack = (meta and meta.ack) or {},
    ents = ents,
    hud = (meta and meta.hud) or {},
    names = meta and meta.names or nil,
    app = meta and meta.app or nil,
    own = meta and meta.own or nil,
    _lane1 = true,
    _lane1Meta = {
      roomInst = raw.roomInst,
      isKeyframe = raw.isKeyframe,
      baselineTick = raw.baselineTick,
      truncated = raw.truncated,
      despawnedKeys = raw.despawnedKeys,
      byKey = raw.byKey,
    },
  }
end

local function recordStaleSnapResync(stream, reason)
  local reqReason = (type(reason) == "string" and #reason > 0) and reason or "unknown_baseline"
  reqReason = reqReason:gsub("[%z\1-\31\127]", " ")
  if #reqReason > 256 then reqReason = reqReason:sub(1, 256) end
  if reqReason:find("unknown_baseline", 1, true) then
    reqReason = "unknown_baseline"
  elseif reqReason:find("bin delta base mismatch", 1, true) then
    reqReason = "bin_delta_base_mismatch"
  end
  stream.droppedStaleSnaps = (stream.droppedStaleSnaps or 0) + 1
  local req = Messages.snapResyncReq(reqReason)
  stream.pendingResyncReqs = stream.pendingResyncReqs or {}
  stream.pendingResyncReqs[#stream.pendingResyncReqs + 1] = req
  if type(stream.onSnapResyncReq) == "function" then
    pcall(stream.onSnapResyncReq, req, stream)
  elseif not stream.guardedBy and stream.autoResync ~= false and not stream.closed then
    stream:send("snap_resync_req", req, { lane = NetBudget.LANE_EVENT })
  end
end

function Stream:drain()
  local items = {}
  local itemCount = 0
  local budget = Tcp.READ_BYTES
  local clock = self.clock
  local stopAt = clock and clock() + Tcp.READ_SECONDS
  while not self.closed and not self.closing and budget > 0 do
    local data, err, partial = self.socket:receive(self.needed - #self.incoming)
    local got = data or partial or ""
    self.incoming = self.incoming .. got
    self.readBytes, budget = self.readBytes + #got, budget - #got
    if not data then
      if err ~= "timeout" then
        self:close(err)
      end
      break
    end
    if not self.readingBody then
      local a, b, c, d = self.incoming:byte(1, 4)
      self.needed = ((a * 256 + b) * 256 + c) * 256 + d
      if self.needed == 0 or self.needed > Codec.MAX_BYTES then
        self:close("invalid frame length")
        break
      end
      self.readingBody = true
    else
      local msg, decErr, recoverableSnap = nil, nil, false
      if BinWire.isBinFrame(self.incoming) then
        local btag = self.incoming:byte(1)
        if BinWire.TAG_IN and btag == BinWire.TAG_IN then
          msg, decErr = BinWire.decodeInput(self.incoming)
        elseif btag == BinWire.TAG_SNAP then
          self.binDec = self.binDec or BinWire.newDecoder()
          local isDeltaSnap = (#self.incoming >= 2) and (self.incoming:byte(2) % 2 == 1)
          msg, decErr = BinWire.decodeSnap(self.binDec, self.incoming)
          if msg then
            cacheSnap2Meta(self, msg)
          else
            recoverableSnap = isDeltaSnap
              or (type(decErr) == "string" and (decErr:find("bin delta base mismatch", 1, true) ~= nil
                or decErr:find("unknown_baseline", 1, true) ~= nil))
          end
        elseif btag == BinWire.TAG_EV then
          self.binDec = self.binDec or BinWire.newDecoder()
          msg, decErr = BinWire.decodeEv2(self.binDec, self.incoming)
        elseif BinWire.TAG_LANE0 and btag == BinWire.TAG_LANE0 then
          msg, decErr = BinWire.decodeLane0Event(self.incoming)
        elseif BinWire.TAG_LANE1 and btag == BinWire.TAG_LANE1 then
          self.peerSnapCodec = self.peerSnapCodec or self.peerSnapDec or BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
          self.peerSnapDec = self.peerSnapCodec
          local raw
          raw, decErr = BinWire.decodeDelta(self.peerSnapCodec, self.incoming)
          recoverableSnap = true
          if raw then
            msg = lane1ToSnap2(self, raw)
          end
        end
      else
        msg, decErr = Codec.decode(self.incoming)
        if msg and msg.t == "snap2" then
          cacheSnap2Meta(self, msg)
        end
      end
      if type(msg) ~= "table" or type(msg.t) ~= "string" then
        if recoverableSnap then
          -- Never disconnect on dropped/out-of-order Lane 1 snapshot delta!
          recordStaleSnapResync(self, decErr or "unknown_baseline")
          self.readingBody, self.needed = false, 4
        else
          self:close("invalid encoded message")
          break
        end
      else
        itemCount = itemCount + 1
        items[itemCount] = { kind = msg.t, msg = msg }
        self.readingBody, self.needed = false, 4
        if stopAt and itemCount % 16 == 0 and clock() >= stopAt then
          self.incoming = ""
          break
        end
      end
    end
    self.incoming = ""
  end
  return items
end

return Tcp
