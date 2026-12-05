-- Length-prefixed Codec messages over Valve ISteamNetworkingSockets (SDR relay).
--
-- Transport-isomorphic to src/net/tcp.lua:
--   * Same 4-byte big-endian length prefix + Codec frame encoding/decoding.
--   * Same send backpressure queue: LATEST messages (snap2) coalesce to the newest
--     unsent tick while all other frames (welcome, ev2, inputs, choices) stay in order.
--   * Same per-call receive byte/time budget (READ_BYTES / READ_SECONDS).
--   * Same Stream API (send, flush, drain, pending, finish, close, adopt) so
--     authority/server.lua and client/connection.lua can run TCP and Steam SDR
--     simultaneously without duplicating protocol logic.
--   * Safe zero-Steam degradation: when native h2t_steam_* bindings are absent or
--     Steam is not logged in, native() returns nil / available() returns false.

local BinWire = import("protocol/bin_wire.lua")
local Codec = import("protocol/codec.lua")

local SteamTransport = {
  STATE_SCHEMA = 1,
  READ_BYTES = 1024 * 1024,
  READ_SECONDS = 0.004,
  MAX_PENDING = 8 * 1024 * 1024,
  LATEST = { snap2 = true },
  CONNECT_SECONDS = 15,
  DEFAULT_VPORT = 0,
  MAX_RECV_BATCH = 32,
  EResultOK = 1,
  EResultLimitExceeded = 25,
  STATE_NONE = 0,
  STATE_CONNECTING = 1,
  STATE_FINDING_ROUTE = 2,
  STATE_CONNECTED = 3,
  STATE_CLOSED_BY_PEER = 4,
  STATE_PROBLEM_LOCAL = 5,
}

local Stream = {}
Stream.__index = Stream
SteamTransport.Stream = Stream

local Listener = {}
Listener.__index = Listener
SteamTransport.Listener = Listener

function SteamTransport.connectSeconds(value)
  if type(value) == "number" and value == value and value > 0 and value < math.huge then
    return value
  end
  return SteamTransport.CONNECT_SECONDS
end

function SteamTransport.validSteamId64(value)
  if type(value) ~= "string" then return false end
  return value:match("^[1-9]%d*$") ~= nil and #value >= 5 and #value <= 20
end

local function header(length)
  return string.char(
    math.floor(length / 16777216),
    math.floor(length / 65536) % 256,
    math.floor(length / 256) % 256,
    length % 256
  )
end

-- Normalizes either Hell2Modding `rom.data` (`h2t_steam_*`) or a direct Lua mock
-- table into a uniform adapter table. Returns nil if no bindings exist.
function SteamTransport.native(explicit)
  local src = explicit
  if src == nil and type(rom) == "table" and type(rom.data) == "table" then
    src = rom.data
  end
  if type(src) ~= "table" then return nil end

  if type(src.available) == "function" then
    return src
  end
  if type(src.h2t_steam_available) ~= "function" then
    return nil
  end

  return {
    available = src.h2t_steam_available,
    local_user = src.h2t_steam_local_user,
    create_lobby = src.h2t_steam_create_lobby,
    join_lobby = src.h2t_steam_join_lobby,
    leave_lobby = src.h2t_steam_leave_lobby,
    set_lobby_data = src.h2t_steam_set_lobby_data,
    get_lobby_data = src.h2t_steam_get_lobby_data,
    lobby_members = src.h2t_steam_lobby_members,
    open_invite_dialog = src.h2t_steam_open_invite_dialog,
    poll_events = src.h2t_steam_poll_events,
    init_relay = src.h2t_steam_init_relay,
    relay_status = src.h2t_steam_relay_status,
    listen_p2p = src.h2t_steam_listen_p2p,
    close_listen_socket = src.h2t_steam_close_listen_socket,
    connect_p2p = src.h2t_steam_connect_p2p,
    accept_connection = src.h2t_steam_accept_connection,
    poll_connections = src.h2t_steam_poll_connections,
    send_reliable = src.h2t_steam_send_reliable,
    recv_messages = src.h2t_steam_recv_messages,
    close_connection = src.h2t_steam_close_connection,
    connection_info = src.h2t_steam_connection_info,
  }
end

function SteamTransport.isSteamStream(stream)
  return type(stream) == "table" and stream.transport == "steam"
end

function SteamTransport.adopt(stream)
  if type(stream) ~= "table" or not SteamTransport.isSteamStream(stream) then return stream end
  if getmetatable(stream) ~= Stream then
    setmetatable(stream, Stream)
  end
  stream.queue = stream.queue or {}
  stream.head = stream.head or 1
  stream.offset = stream.offset or 0
  stream.queued = stream.queued or 0
  stream.incoming = stream.incoming or ""
  stream.needed = stream.needed or 4
  stream.readBytes = stream.readBytes or 0
  stream.sentBytes = stream.sentBytes or 0
  stream.replaced = stream.replaced or 0
  stream.peak = stream.peak or 0
  return stream
end

local function freshStream(api, conn, clock, remoteSteamId64)
  return setmetatable({
    transport = "steam",
    api = api,
    conn = conn,
    clock = clock or os.clock,
    remoteSteamId64 = remoteSteamId64,
    incoming = "",
    needed = 4,
    readingBody = false,
    queue = {},
    head = 1,
    offset = 0,
    queued = 0,
    readBytes = 0,
    sentBytes = 0,
    replaced = 0,
    peak = 0,
  }, Stream)
end

function SteamTransport.attach(api, conn, clock, remoteSteamId64)
  api = SteamTransport.native(api)
  if not api or not conn or conn == 0 then
    return nil, "invalid steam connection"
  end
  return freshStream(api, conn, clock, remoteSteamId64)
end

function SteamTransport.connect(explicitApi, hostSteamId64, virtualPort, clock, seconds)
  local api = SteamTransport.native(explicitApi)
  if not api or not api.available or not api.available() then
    return nil, "steam unavailable"
  end
  if not SteamTransport.validSteamId64(hostSteamId64) then
    return nil, "invalid host steamId64"
  end
  if type(api.connect_p2p) ~= "function" then
    return nil, "steam connect_p2p unavailable"
  end
  if type(api.init_relay) == "function" then
    pcall(api.init_relay)
  end
  local vport = type(virtualPort) == "number" and math.floor(virtualPort) or SteamTransport.DEFAULT_VPORT
  local conn = api.connect_p2p(hostSteamId64, vport)
  if not conn or conn == 0 then
    return nil, "steam connect_p2p failed"
  end
  local nowFn = clock or os.clock
  local stream = freshStream(api, conn, nowFn, hostSteamId64)
  stream.virtualPort = vport
  stream.connectBy = nowFn() + SteamTransport.connectSeconds(seconds)
  return stream
end

function SteamTransport.listen(explicitApi, virtualPort, clock)
  local api = SteamTransport.native(explicitApi)
  if not api or not api.available or not api.available() then
    return nil, "steam unavailable"
  end
  if type(api.listen_p2p) ~= "function" then
    return nil, "steam listen_p2p unavailable"
  end
  if type(api.init_relay) == "function" then
    pcall(api.init_relay)
  end
  local vport = type(virtualPort) == "number" and math.floor(virtualPort) or SteamTransport.DEFAULT_VPORT
  local handle = api.listen_p2p(vport)
  if not handle or handle == 0 then
    return nil, "steam listen_p2p failed"
  end
  return setmetatable({
    api = api,
    handle = handle,
    virtualPort = vport,
    clock = clock or os.clock,
    acceptedQueue = {},
    streamsByConn = {},
    closed = false,
  }, Listener)
end

-- ---- Stream methods (isomorphic to net/tcp.lua) ----------------------------

function Stream:close(reason)
  if not self.closed then
    self.closed = reason or "closed"
    if self.api and type(self.api.close_connection) == "function" and self.conn and self.conn ~= 0 then
      pcall(self.api.close_connection, self.conn, 0, self.closed, false)
    end
    self.incoming, self.queue, self.head, self.offset, self.queued = "", {}, 1, 0, 0
  end
end

function Stream:pending()
  return self.queued - self.offset
end

local function supersede(self, kind, tick)
  local queue, head = self.queue, self.head
  local kept, removed = {}, 0
  for index = head, #queue do
    local frame = queue[index]
    if frame.kind == kind and frame.tick < tick then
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

function Stream:hasQueuedLatest(kind)
  local queue = self.queue
  for index = self.head, #queue do
    local frame = queue[index]
    if frame.kind == kind then
      return true
    end
  end
  return false
end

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
  local latest = SteamTransport.LATEST[kind] and type(tick) == "number"
  if latest then supersede(self, kind, tick) end
  local frameBytes = 4 + #bytes
  if self:pending() + frameBytes > SteamTransport.MAX_PENDING then
    return nil, "send backlog full"
  end
  local queue = self.queue
  queue[#queue + 1] = {
    bytes = header(#bytes) .. bytes,
    kind = latest and kind or nil,
    tick = latest and tick or nil,
  }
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

function Stream:flush()
  if self.closed or self.connectBy then return end
  local sendFn = self.api and self.api.send_reliable
  if type(sendFn) ~= "function" then
    self:close("steam send_reliable unavailable")
    return
  end
  local queue = self.queue
  while queue[self.head] do
    local frame = queue[self.head]
    local res = sendFn(self.conn, frame.bytes)
    if res == SteamTransport.EResultOK or res == true then
      self.sentBytes = self.sentBytes + #frame.bytes
      self.queued = self.queued - #frame.bytes
      queue[self.head] = nil
      self.head, self.offset = self.head + 1, 0
    elseif res == SteamTransport.EResultLimitExceeded or res == "limit" then
      -- SDR reliable send buffer temporarily full: keep frame queued for next step.
      return
    else
      self:close("steam send failed:" .. tostring(res))
      return
    end
  end
  self.queue, self.head, self.offset, self.queued = {}, 1, 0, 0
end

function Stream:finish(reason, deadline)
  self.closing = reason
  self.deadline = deadline
end

-- Client-side non-blocking P2P connect progression (called by Client:poll).
function Stream:pollConnect(now)
  if self.closed or not self.connectBy then return true end
  now = now or (self.clock and self.clock() or os.clock())
  if self.api and type(self.api.poll_connections) == "function" then
    local events = self.api.poll_connections() or {}
    for _, ev in ipairs(events) do
      if ev.conn == self.conn then
        if ev.state == SteamTransport.STATE_CONNECTED then
          self.connectBy = nil
          self.connected = true
          return true
        elseif ev.state == SteamTransport.STATE_CLOSED_BY_PEER
          or ev.state == SteamTransport.STATE_PROBLEM_LOCAL
          or (type(ev.state) == "number" and ev.state < 0) then
          local reason = (type(ev.endDebug) == "string" and ev.endDebug ~= "") and ev.endDebug or (ev.stateName or "closed")
          self:close("steam " .. reason)
          return false
        end
      end
    end
  end
  if self.connectBy and self.api and type(self.api.connection_info) == "function" then
    local info = self.api.connection_info(self.conn)
    if type(info) == "table" and info.ok then
      if info.state == SteamTransport.STATE_CONNECTED then
        self.connectBy = nil
        self.connected = true
        return true
      elseif info.state == SteamTransport.STATE_CLOSED_BY_PEER
        or info.state == SteamTransport.STATE_PROBLEM_LOCAL
        or (type(info.state) == "number" and info.state < 0) then
        local reason = (type(info.endDebug) == "string" and info.endDebug ~= "") and info.endDebug or (info.stateName or "closed")
        self:close("steam " .. reason)
        return false
      end
    end
  end
  if self.connectBy and now >= self.connectBy then
    self:close("steam connect timeout")
    return false
  end
  return false
end

function Stream:drain()
  local items = {}
  if self.closed or self.closing or self.connectBy then return items end
  local recvFn = self.api and self.api.recv_messages
  if type(recvFn) ~= "function" then return items end

  local budget = SteamTransport.READ_BYTES
  local clock = self.clock
  local stopAt = clock and clock() + SteamTransport.READ_SECONDS

  local function consumeIncoming()
    while not self.closed and not self.closing do
      if #self.incoming < self.needed then return true end
      local chunk = self.incoming:sub(1, self.needed)
      self.incoming = self.incoming:sub(self.needed + 1)
      if not self.readingBody then
        local a, b, c, d = chunk:byte(1, 4)
        self.needed = ((a * 256 + b) * 256 + c) * 256 + d
        if self.needed == 0 or self.needed > Codec.MAX_BYTES then
          self:close("invalid frame length")
          return false
        end
        self.readingBody = true
      else
        local msg
        if BinWire.isBinFrame(chunk) then
          local btag = chunk:byte(1)
          if btag == BinWire.TAG_IN then
            msg = BinWire.decodeInput(chunk)
          elseif btag == BinWire.TAG_SNAP then
            self.binDec = self.binDec or BinWire.newDecoder()
            msg = BinWire.decodeSnap(self.binDec, chunk)
          elseif btag == BinWire.TAG_EV then
            self.binDec = self.binDec or BinWire.newDecoder()
            msg = BinWire.decodeEv2(self.binDec, chunk)
          end
        else
          msg = Codec.decode(chunk)
        end
        if type(msg) ~= "table" or type(msg.t) ~= "string" then
          self:close("invalid encoded message")
          return false
        end
        items[#items + 1] = { kind = msg.t, msg = msg }
        self.readingBody, self.needed = false, 4
        if stopAt and #items % 16 == 0 and clock() >= stopAt then
          return false
        end
      end
    end
    return false
  end

  -- First consume any buffered bytes left over from a previous budget stop.
  if #self.incoming >= self.needed then
    if not consumeIncoming() then return items end
  end

  while not self.closed and not self.closing and budget > 0 do
    local msgs = recvFn(self.conn, SteamTransport.MAX_RECV_BATCH)
    if type(msgs) ~= "table" or #msgs == 0 then break end
    for _, payload in ipairs(msgs) do
      if type(payload) == "string" and #payload > 0 then
        self.incoming = self.incoming .. payload
        self.readBytes = self.readBytes + #payload
        budget = budget - #payload
      end
      if not consumeIncoming() then return items end
    end
    if stopAt and clock() >= stopAt then break end
  end

  return items
end

function Stream:info()
  if not self.api or type(self.api.connection_info) ~= "function" or not self.conn then
    return nil
  end
  return self.api.connection_info(self.conn)
end

-- ---- Listener methods (authority-side Steam P2P acceptor) ------------------

function Listener:pump()
  if self.closed or not self.api or type(self.api.poll_connections) ~= "function" then
    return
  end
  local events = self.api.poll_connections() or {}
  for _, ev in ipairs(events) do
    local conn = ev.conn
    if ev.state == SteamTransport.STATE_CONNECTING and (ev.listenSocket == nil or ev.listenSocket == 0 or ev.listenSocket == self.handle) then
      local accepted = type(self.api.accept_connection) == "function" and self.api.accept_connection(conn)
      if accepted == true or accepted == SteamTransport.EResultOK then
        local stream = freshStream(self.api, conn, self.clock, ev.remoteSteamId64)
        stream.virtualPort = self.virtualPort
        stream.relayPop = ev.relayPop
        self.streamsByConn[conn] = stream
        self.acceptedQueue[#self.acceptedQueue + 1] = stream
      else
        if type(self.api.close_connection) == "function" then
          pcall(self.api.close_connection, conn, 0, "accept failed", false)
        end
      end
    elseif ev.state == SteamTransport.STATE_CONNECTED then
      local stream = self.streamsByConn[conn]
      if stream then
        stream.connected = true
        if ev.relayPop and ev.relayPop ~= "" then stream.relayPop = ev.relayPop end
      end
    elseif ev.state == SteamTransport.STATE_CLOSED_BY_PEER
      or ev.state == SteamTransport.STATE_PROBLEM_LOCAL
      or (type(ev.state) == "number" and ev.state < 0) then
      local stream = self.streamsByConn[conn]
      self.streamsByConn[conn] = nil
      if stream and not stream.closed then
        local reason = (type(ev.endDebug) == "string" and ev.endDebug ~= "") and ev.endDebug or (ev.stateName or "closed")
        stream:close("steam " .. reason)
      elseif type(self.api.close_connection) == "function" and conn and conn ~= 0 then
        pcall(self.api.close_connection, conn, 0, "peer closed", false)
      end
    end
  end
end

function Listener:accept()
  if self.closed then return nil, "closed" end
  self:pump()
  if #self.acceptedQueue == 0 then
    return nil, "timeout"
  end
  local stream = table.remove(self.acceptedQueue, 1)
  return stream, stream.remoteSteamId64
end

function Listener:port()
  return self.virtualPort
end

function Listener:relayStatus()
  if not self.api or type(self.api.relay_status) ~= "function" then
    return { available = false, status = "unavailable" }
  end
  return self.api.relay_status()
end

function Listener:close()
  if self.closed then return end
  self.closed = true
  if self.api and type(self.api.close_listen_socket) == "function" and self.handle and self.handle ~= 0 then
    pcall(self.api.close_listen_socket, self.handle)
  end
  for conn, stream in pairs(self.streamsByConn) do
    if stream and not stream.closed then stream:close("listener closed") end
    self.streamsByConn[conn] = nil
  end
  self.acceptedQueue = {}
  self.handle = 0
end

return SteamTransport
