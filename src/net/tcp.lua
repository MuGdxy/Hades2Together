local BinWire = import("protocol/bin_wire.lua")
local Codec = import("protocol/codec.lua")

-- Length-prefixed Codec messages over a non-blocking TCP socket.
--
-- Sending (backpressure, audit B #3): each message is one queued frame. A
-- state message (Tcp.LATEST: snap2 and its parts) replaces every
-- queued frame of the same type with a lower tick that has not started on
-- the wire, so a peer that reads slowly or not at all gets the newest state
-- when it reads again instead of a growing backlog. Every other message
-- (welcome, error, ev2, replies, inputs) is delivered in order and never
-- dropped. A stream refuses a message only when the bytes it already holds
-- reach MAX_PENDING (a peer that has not read for a long time; the server's
-- silence timeout normally closes such a peer first).
--
-- Receiving: drain reads until the socket has no whole message left, or
-- READ_BYTES were read, or READ_SECONDS passed (when the stream has a clock),
-- whichever comes first: a per-call budget in bytes and time, not a count.
local Tcp = {
  HOST = "127.0.0.1",
  READ_BYTES = 1024 * 1024,
  READ_SECONDS = 0.004,
  MAX_PENDING = 8 * 1024 * 1024,
  LATEST = { snap2 = true },
  -- D079 guard: seconds a connect may take before it fails (config.connectSeconds).
  -- The connect itself ends on its signal (writable and a peer name); this only
  -- bounds a peer that never answers, long enough for a loaded machine.
  CONNECT_SECONDS = 10,
}

function Tcp.connectSeconds(value)
  if type(value) == "number" and value == value and value > 0 and value < math.huge then return value end
  return Tcp.CONNECT_SECONDS
end
Tcp.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): live streams (Tcp.adopt migrates older copies)
local Stream = {}
Stream.__index = Stream
Tcp.Stream = Stream

local function header(length)
  return string.char(
    math.floor(length / 16777216),
    math.floor(length / 65536) % 256,
    math.floor(length / 256) % 256,
    length % 256
  )
end

local function fresh(socket)
  return setmetatable({ socket = socket, incoming = "", needed = 4, queue = {}, head = 1, offset = 0, queued = 0,
    readBytes = 0, sentBytes = 0, replaced = 0, peak = 0 }, Stream)
end

function Tcp.attach(socket, clock)
  local ok, err = socket:settimeout(0)
  if not ok then
    socket:close()
    return nil, err
  end
  -- Disable Nagle's algorithm so multi-frame combat ticks (snap2 + ev2) never
  -- stall behind Windows' 200ms Delayed ACK on localhost or LAN/WAN TCP.
  if type(socket.setoption) == "function" then
    pcall(socket.setoption, socket, "tcp-nodelay", true)
  end
  local stream = fresh(socket)
  stream.clock = clock
  return stream
end

-- A stream made by an earlier copy of this module (hot reload, D051) gets the
-- current class: its unsent bytes become one in-order frame. Returns stream.
function Tcp.adopt(stream)
  if type(stream) ~= "table" or getmetatable(stream) == Stream then return stream end
  if stream.queue == nil then
    local pending = type(stream.outgoing) == "string" and stream.outgoing or ""
    stream.queue, stream.head, stream.offset, stream.queued = {}, 1, 0, #pending
    if #pending > 0 then stream.queue[1] = { bytes = pending } end
    stream.outgoing = nil
    stream.readBytes, stream.sentBytes, stream.replaced, stream.peak = 0, 0, 0, #pending
  end
  return setmetatable(stream, Stream)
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
    self.incoming, self.queue, self.head, self.offset, self.queued = "", {}, 1, 0, 0
  end
end

-- Bytes queued and not yet handed to the socket.
function Stream:pending()
  return self.queued - self.offset
end

-- Drops the queued frames of kind with a tick below tick that have not
-- started on the wire. A partly sent frame keeps every frame of its tick (the
-- parts of one snap2 belong together).
local function supersede(self, kind, tick)
  local queue, head = self.queue, self.head
  local started = self.offset > 0 and queue[head]
  local keepTick = started and started.kind == kind and started.tick or nil
  local kept, removed = {}, 0
  for index = head, #queue do
    local frame = queue[index]
    if frame.kind == kind and frame.tick < tick and frame.tick ~= keepTick and frame ~= started then
      self.queued = self.queued - #frame.bytes
      removed = removed + 1
    else
      kept[#kept + 1] = frame
    end
  end
  if removed > 0 then
    self.queue, self.head = kept, 1
    self.replaced = self.replaced + removed
  end
end

-- Returns true if an unsent queued LATEST frame of `kind` is waiting in the
-- send queue and would be evicted by supersede() on the next sendEncoded().
function Stream:hasQueuedLatest(kind)
  local queue, head = self.queue, self.head
  local started = self.offset > 0 and queue[head]
  local keepTick = started and started.kind == kind and started.tick or nil
  for index = head, #queue do
    local frame = queue[index]
    if frame.kind == kind and frame.tick ~= keepTick and frame ~= started then
      return true
    end
  end
  return false
end

-- Queues a pre-encoded payload (Codec.encode or BinWire) to avoid re-encoding
-- identical broadcast frames (ev2, shared snap2 parts) once per peer.
function Stream:sendEncoded(kind, bytes, tick)
  if self.closed then
    return nil, self.closed
  end
  if type(bytes) ~= "string" then
    return nil, "invalid encoded payload"
  end
  if #bytes > Codec.MAX_BYTES then
    return nil, "message byte limit"
  end
  local latest = Tcp.LATEST[kind] and type(tick) == "number"
  if latest then supersede(self, kind, tick) end
  local frameBytes = 4 + #bytes
  if self:pending() + frameBytes > Tcp.MAX_PENDING then
    return nil, "send backlog full"
  end
  local queue = self.queue
  queue[#queue + 1] = { bytes = header(#bytes) .. bytes, kind = latest and kind or nil, tick = latest and tick or nil }
  self.queued = self.queued + frameBytes
  if self:pending() > self.peak then self.peak = self:pending() end
  return true, frameBytes
end

function Stream:send(kind, msg)
  if self.closed then
    return nil, self.closed
  end
  if type(msg) ~= "table" or msg.t ~= kind then
    return nil, "invalid message kind"
  end
  local bytes
  if self.binMode and kind == "in" then
    bytes = BinWire.encodeInput(msg)
  else
    bytes = Codec.encode(msg)
  end
  return self:sendEncoded(kind, bytes, msg.tick)
end

-- Hands queued frames to the socket in order until it would block.
-- Coalesces consecutive queued frames into one write buffer (up to 64KB) so
-- snap2 + ev2 flush in a single TCP write instead of multiple small syscalls.
local FLUSH_CHUNK_LIMIT = 64 * 1024
function Stream:flush()
  if self.closed then return end
  local queue = self.queue
  while queue[self.head] do
    local head = self.head
    local first = queue[head]
    local data, total
    if not queue[head + 1] then
      data = self.offset > 0 and first.bytes:sub(self.offset + 1) or first.bytes
      total = #data
    else
      local parts = {}
      local firstSlice = self.offset > 0 and first.bytes:sub(self.offset + 1) or first.bytes
      parts[1] = firstSlice
      total = #firstSlice
      local idx = head + 1
      while queue[idx] and total + #queue[idx].bytes <= FLUSH_CHUNK_LIMIT do
        local b = queue[idx].bytes
        parts[#parts + 1] = b
        total = total + #b
        idx = idx + 1
      end
      data = #parts == 1 and parts[1] or table.concat(parts)
    end
    local sent, err, partial = self.socket:send(data)
    local count = sent or partial or 0
    if count > 0 then
      self.sentBytes = self.sentBytes + count
      local remaining = count
      while remaining > 0 and queue[self.head] do
        local f = queue[self.head]
        local avail = #f.bytes - self.offset
        if remaining >= avail then
          remaining = remaining - avail
          self.queued = self.queued - #f.bytes
          queue[self.head] = nil
          self.head, self.offset = self.head + 1, 0
        else
          self.offset = self.offset + remaining
          remaining = 0
        end
      end
    end
    if count < total then
      if not sent and err ~= "timeout" then self:close(err) end
      return
    end
  end
  self.queue, self.head, self.offset, self.queued = {}, 1, 0, 0
end

function Stream:finish(reason, deadline)
  self.closing = reason
  self.deadline = deadline
end

-- Whole messages received since the last call, within the read budget.
function Stream:drain()
  local items = {}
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
      local msg
      if BinWire.isBinFrame(self.incoming) then
        local btag = self.incoming:byte(1)
        if btag == BinWire.TAG_IN then
          msg = BinWire.decodeInput(self.incoming)
        elseif btag == BinWire.TAG_SNAP then
          self.binDec = self.binDec or BinWire.newDecoder()
          msg = BinWire.decodeSnap(self.binDec, self.incoming)
        elseif btag == BinWire.TAG_EV then
          self.binDec = self.binDec or BinWire.newDecoder()
          msg = BinWire.decodeEv2(self.binDec, self.incoming)
        end
      else
        msg = Codec.decode(self.incoming)
      end
      if type(msg) ~= "table" or type(msg.t) ~= "string" then
        self:close("invalid encoded message")
        break
      end
      items[#items + 1] = { kind = msg.t, msg = msg }
      self.readingBody, self.needed = false, 4
      if stopAt and #items % 16 == 0 and clock() >= stopAt then
        self.incoming = ""
        break
      end
    end
    self.incoming = ""
  end
  return items
end

return Tcp
