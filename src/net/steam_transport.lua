-- Length-prefixed Codec / BinWire messages over Valve ISteamNetworkingSockets (SDR relay).
--
-- D137 v0.2.0 fixes & 3-Lane Steam SDR binding (§3.4, §9.3 Bug 1A, §9.4 V-09):
--   * Explicit integer head/tail pointers on every send and accept queue (ZERO
--     length operator on sparse queues).
--   * Configures SteamNetworkingSockets 3-Lane schedule prio={0,1,1}, weight={1,4,1}
--     via native `h2t_steam_configure_lanes` on connect/accept.
--   * Routes sends by lane:
--       lane = 0 (LANE_EVENT)    : ReliableNoNagle, highest priority, never dropped.
--       lane = 1 (LANE_SNAPSHOT) : UnreliableNoDelay, coalesced latest, <= 1150 B MTU.
--       lane = 2 (LANE_BULK)     : ReliableNoNagle, gated by cbPendingReliable <= 16384 B.
--   * Supports both `stream:send(msg, opts)` (D137) and `stream:send(kind, msg, opts)` (legacy).
--   * Safe zero-Steam degradation when native bindings are absent.

local BinWire = import("protocol/bin_wire.lua")
local Codec = import("protocol/codec.lua")
local Messages = import("protocol/messages.lua")
local NetBudget = import("protocol/net_budget.lua")

local SteamTransport = {
  STATE_SCHEMA = 2,
  READ_BYTES = 1024 * 1024,
  READ_SECONDS = 0.004,
  MAX_PENDING = 8 * 1024 * 1024,
  LATEST = { snap2 = true },
  CONNECT_SECONDS = 15,
  DEFAULT_VPORT = 0,
  MAX_RECV_BATCH = 32,
  EResultOK = 1,
  EResultLimitExceeded = 25,
  EResultIgnored = 29,
  STATE_NONE = 0,
  STATE_CONNECTING = 1,
  STATE_FINDING_ROUTE = 2,
  STATE_CONNECTED = 3,
  STATE_CLOSED_BY_PEER = 4,
  STATE_PROBLEM_LOCAL = 5,
  LANE_EVENT = NetBudget.LANE_EVENT,
  LANE_SNAPSHOT = NetBudget.LANE_SNAPSHOT,
  LANE_BULK = NetBudget.LANE_BULK,
  LANE1_MAX_PACKET_BYTES = NetBudget.LANE1_MAX_PACKET_BYTES,
  STEAM_BULK_PENDING_LIMIT = NetBudget.STEAM_BULK_PENDING_LIMIT,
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
    configure_lanes = src.h2t_steam_configure_lanes,
    send_lane = src.h2t_steam_send_lane,
    send_reliable = src.h2t_steam_send_reliable,
    pending_reliable = src.h2t_steam_pending_reliable,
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
  stream.lane1IgnoredCount = stream.lane1IgnoredCount or 0
  stream.droppedStaleSnaps = stream.droppedStaleSnaps or 0
  stream.pendingResyncReqs = stream.pendingResyncReqs or {}
  ensureLanes(stream)
  return stream
end

local function freshStream(api, conn, clock, remoteSteamId64)
  local st = setmetatable({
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
    tail = 0,
    offset = 0,
    queued = 0,
    lane1 = newLaneQueue(),
    lane2 = newLaneQueue(),
    lanesConfigured = false,
    lanesError = nil,
    lane1IgnoredCount = 0,
    droppedStaleSnaps = 0,
    pendingResyncReqs = {},
    readBytes = 0,
    sentBytes = 0,
    replaced = 0,
    peak = 0,
  }, Stream)
  if api and type(api.configure_lanes) == "function" and conn and conn ~= 0 then
    local ok, res = pcall(api.configure_lanes, conn)
    if ok and (res == SteamTransport.EResultOK or res == true) then
      st.lanesConfigured = true
      st.lanesError = nil
    else
      st.lanesConfigured = false
      st.lanesError = ok and res or tostring(res)
    end
  end
  return st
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
    acceptedHead = 1,
    acceptedTail = 0,
    streamsByConn = {},
    closed = false,
  }, Listener)
end

-- ---- Stream methods (isomorphic to net/tcp.lua) ----------------------------

function Stream:configureLanes()
  if self.closed or not self.api or type(self.api.configure_lanes) ~= "function" or not self.conn then
    self.lanesConfigured = false
    self.lanesError = "configure_lanes unavailable"
    return false, self.lanesError
  end
  local res = self.api.configure_lanes(self.conn)
  local ok = (res == SteamTransport.EResultOK or res == true)
  self.lanesConfigured = ok
  self.lanesError = ok and nil or res
  return ok, self.lanesError
end

function Stream:takeResyncReqs()
  local list = self.pendingResyncReqs
  if type(list) ~= "table" or #list == 0 then return nil end
  self.pendingResyncReqs = {}
  return list
end

function Stream:pendingReliable()
  if self.closed or not self.conn then return -1 end
  if self.api and type(self.api.pending_reliable) == "function" then
    local v = self.api.pending_reliable(self.conn)
    if type(v) == "number" and v >= 0 then return v end
  end
  if self.api and type(self.api.connection_info) == "function" then
    local info = self.api.connection_info(self.conn)
    if type(info) == "table" and info.ok then
      local v = info.cbPendingReliable
      if v == nil then v = info.pendingReliable end
      if type(v) == "number" and v >= 0 then return v end
    end
  end
  return self.queued + (self.lane2 and self.lane2.queued or 0)
end

function Stream:close(reason)
  if not self.closed then
    self.closed = reason or "closed"
    if self.api and type(self.api.close_connection) == "function" and self.conn and self.conn ~= 0 then
      pcall(self.api.close_connection, self.conn, 0, self.closed, false)
    end
    self.incoming = ""
    self.queue, self.head, self.tail, self.offset, self.queued = {}, 1, 0, 0, 0
    if self.lane1 then resetLaneQueue(self.lane1) end
    if self.lane2 then resetLaneQueue(self.lane2) end
  end
end

function Stream:pending()
  local l1 = self.lane1 and self.lane1.queued or 0
  local l2 = self.lane2 and self.lane2.queued or 0
  return (self.queued + l1 + l2) - self.offset
end

function Stream:lanePending(lane)
  if lane == NetBudget.LANE_SNAPSHOT then
    return self.lane1 and self.lane1.queued or 0
  elseif lane == NetBudget.LANE_BULK then
    return self.lane2 and self.lane2.queued or 0
  end
  return self.queued
end

local function supersedePrimary(self, kind, tick)
  local q, head, tail = self.queue, self.head, self.tail
  if head > tail then return end
  local kept, keptCount, removed = {}, 0, 0
  for index = head, tail do
    local frame = q[index]
    if frame.kind == kind and frame.tick < tick then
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

local function supersedeLane1(self, kind, tick)
  local l1 = self.lane1
  if not l1 or l1.head > l1.tail then return end
  local kept, keptCount, removed = {}, 0, 0
  for index = l1.head, l1.tail do
    local frame = l1.items[index]
    local drop = frame.kind == kind and (tick == nil or frame.tick == nil or frame.tick < tick)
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
  for index = head, tail do
    local frame = q[index]
    if frame.kind == kind then
      return true
    end
  end
  local l1 = self.lane1
  if l1 and l1.head <= l1.tail then
    for index = l1.head, l1.tail do
      if l1.items[index].kind == kind then
        return true
      end
    end
  end
  return false
end

function Stream:dropQueuedLatest(kind, maxTick)
  local l1 = self.lane1
  if not l1 or l1.head > l1.tail then return 0 end
  local kept, keptCount, removed = {}, 0, 0
  for index = l1.head, l1.tail do
    local frame = l1.items[index]
    local drop = frame.kind == kind and (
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
    if self:pending() + frameBytes > SteamTransport.MAX_PENDING then
      return nil, "send backlog full"
    end
    lanePush(self.lane1, {
      bytes = header(#bytes) .. bytes,
      kind = kind,
      tick = type(tick) == "number" and tick or nil,
      lane = NetBudget.LANE_SNAPSHOT,
      unreliable = true,
    })
    if self:pending() > self.peak then self.peak = self:pending() end
    return true, frameBytes
  elseif lane == NetBudget.LANE_BULK then
    local frameBytes = 4 + #bytes
    if self:pending() + frameBytes > SteamTransport.MAX_PENDING then
      return nil, "send backlog full"
    end
    lanePush(self.lane2, {
      bytes = header(#bytes) .. bytes,
      kind = nil,
      tick = nil,
      lane = NetBudget.LANE_BULK,
      unreliable = false,
    })
    if self:pending() > self.peak then self.peak = self:pending() end
    return true, frameBytes
  end

  local latest = explicitLane == nil and SteamTransport.LATEST[kind] and type(tick) == "number"
  if latest then supersedePrimary(self, kind, tick) end
  local frameBytes = 4 + #bytes
  if self:pending() + frameBytes > SteamTransport.MAX_PENDING then
    return nil, "send backlog full"
  end
  local t = self.tail + 1
  self.tail = t
  self.queue[t] = {
    bytes = header(#bytes) .. bytes,
    kind = latest and kind or nil,
    tick = latest and tick or nil,
    lane = NetBudget.LANE_EVENT,
    unreliable = false,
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

local function transmitFrame(self, frame, lane, unreliable)
  local api = self.api
  if api and type(api.send_lane) == "function" then
    return api.send_lane(self.conn, frame.bytes, lane, unreliable == true)
  end
  if api and type(api.send_reliable) == "function" then
    return api.send_reliable(self.conn, frame.bytes)
  end
  return nil
end

function Stream:flush()
  if self.closed or self.connectBy then return end
  ensureLanes(self)
  local api = self.api
  if not api or (type(api.send_lane) ~= "function" and type(api.send_reliable) ~= "function") then
    self:close("steam send_reliable unavailable")
    return
  end

  -- Lane 0: Reliable-Ordered (highest priority)
  local q = self.queue
  while self.head <= self.tail do
    local frame = q[self.head]
    local res = transmitFrame(self, frame, NetBudget.LANE_EVENT, false)
    if res == SteamTransport.EResultOK or res == true then
      self.sentBytes = self.sentBytes + #frame.bytes
      self.queued = self.queued - #frame.bytes
      q[self.head] = nil
      self.head = self.head + 1
      self.offset = 0
    elseif res == SteamTransport.EResultLimitExceeded or res == "limit" then
      return
    else
      self:close("steam send failed:" .. tostring(res))
      return
    end
  end
  if self.head > self.tail then
    self.queue, self.head, self.tail, self.offset, self.queued = {}, 1, 0, 0, 0
  end

  -- Lane 1: Unreliable-NoDelay-Latest
  local l1 = self.lane1
  while not laneEmpty(l1) do
    local frame = l1.items[l1.head]
    local res = transmitFrame(self, frame, NetBudget.LANE_SNAPSHOT, true)
    if res == SteamTransport.EResultOK or res == true then
      self.sentBytes = self.sentBytes + #frame.bytes
      lanePop(l1)
    elseif res == SteamTransport.EResultIgnored
      or res == -SteamTransport.EResultIgnored
      or res == "ignored" then
      -- Valve ISteamNetworkingSockets UnreliableNoDelay returns k_EResultIgnored (29)
      -- when the frame cannot be sent immediately without delaying; consume the
      -- stale snapshot and keep the connection alive.
      self.lane1IgnoredCount = (self.lane1IgnoredCount or 0) + 1
      lanePop(l1)
    elseif res == SteamTransport.EResultLimitExceeded
      or res == -SteamTransport.EResultLimitExceeded
      or res == "limit" then
      break
    else
      self:close("steam send failed:" .. tostring(res))
      return
    end
  end

  -- Lane 2: Reliable Bulk Paced (gated by cbPendingReliable <= 16 KiB)
  local l2 = self.lane2
  while not laneEmpty(l2) do
    local pendingRel = self:pendingReliable()
    if type(pendingRel) == "number" and pendingRel > NetBudget.STEAM_BULK_PENDING_LIMIT then
      return
    end
    local frame = l2.items[l2.head]
    local res = transmitFrame(self, frame, NetBudget.LANE_BULK, false)
    if res == SteamTransport.EResultOK or res == true then
      self.sentBytes = self.sentBytes + #frame.bytes
      lanePop(l2)
    elseif res == SteamTransport.EResultLimitExceeded or res == "limit" then
      return
    else
      self:close("steam send failed:" .. tostring(res))
      return
    end
  end
end

function Stream:finish(reason, deadline)
  self.closing = reason
  self.deadline = deadline
end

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
  if self.closed or self.closing or self.connectBy then return items end
  local recvFn = self.api and self.api.recv_messages
  if type(recvFn) ~= "function" then return items end

  local budget = SteamTransport.READ_BYTES
  local clock = self.clock
  local stopAt = clock and clock() + SteamTransport.READ_SECONDS

  local function decodePayload(chunk, msgLane)
    if BinWire.isBinFrame(chunk) then
      local btag = chunk:byte(1)
      if BinWire.TAG_IN and btag == BinWire.TAG_IN then
        local msg, err = BinWire.decodeInput(chunk)
        return msg, err, false
      elseif btag == BinWire.TAG_SNAP then
        self.binDec = self.binDec or BinWire.newDecoder()
        local isDeltaSnap = (#chunk >= 2) and (chunk:byte(2) % 2 == 1)
        local msg, err = BinWire.decodeSnap(self.binDec, chunk)
        if msg then
          cacheSnap2Meta(self, msg)
          return msg, nil, false
        end
        local recoverable = isDeltaSnap or msgLane == NetBudget.LANE_SNAPSHOT
          or (type(err) == "string" and (err:find("bin delta base mismatch", 1, true) ~= nil
            or err:find("unknown_baseline", 1, true) ~= nil))
        return nil, err, recoverable
      elseif btag == BinWire.TAG_EV then
        self.binDec = self.binDec or BinWire.newDecoder()
        local msg, err = BinWire.decodeEv2(self.binDec, chunk)
        return msg, err, false
      elseif BinWire.TAG_LANE0 and btag == BinWire.TAG_LANE0 then
        local msg, err = BinWire.decodeLane0Event(chunk)
        return msg, err, false
      elseif BinWire.TAG_LANE1 and btag == BinWire.TAG_LANE1 then
        self.peerSnapCodec = self.peerSnapCodec or self.peerSnapDec or BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
        self.peerSnapDec = self.peerSnapCodec
        local raw, err = BinWire.decodeDelta(self.peerSnapCodec, chunk)
        if raw then
          return lane1ToSnap2(self, raw), nil, true
        end
        return nil, err or "unknown_baseline", true
      end
      return nil, "unknown binary tag", msgLane == NetBudget.LANE_SNAPSHOT
    end
    local msg, err = Codec.decode(chunk)
    if msg and msg.t == "snap2" then
      cacheSnap2Meta(self, msg)
    end
    return msg, err, msgLane == NetBudget.LANE_SNAPSHOT
  end

  local function consumeIncoming(msgLane)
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
        local msg, err, recoverableSnap = decodePayload(chunk, msgLane)
        if type(msg) ~= "table" or type(msg.t) ~= "string" then
          if recoverableSnap then
            -- Never disconnect on dropped/out-of-order Lane 1 snapshot delta!
            recordStaleSnapResync(self, err or "unknown_baseline")
            self.readingBody, self.needed = false, 4
          else
            self:close("invalid encoded message")
            return false
          end
        else
          itemCount = itemCount + 1
          items[itemCount] = { kind = msg.t, msg = msg }
          self.readingBody, self.needed = false, 4
          if stopAt and itemCount % 16 == 0 and clock() >= stopAt then
            return false
          end
        end
      end
    end
    return false
  end

  if #self.incoming >= self.needed then
    if not consumeIncoming(nil) then return items end
  end

  while not self.closed and not self.closing and budget > 0 do
    local msgs = recvFn(self.conn, SteamTransport.MAX_RECV_BATCH)
    if type(msgs) ~= "table" or msgs[1] == nil then break end
    for i = 1, SteamTransport.MAX_RECV_BATCH do
      local entry = msgs[i]
      if entry == nil then break end
      local payload = type(entry) == "table" and entry.payload or entry
      local msgLane = type(entry) == "table" and entry.lane or nil
      if type(payload) == "string" and #payload > 0 then
        self.incoming = self.incoming .. payload
        self.readBytes = self.readBytes + #payload
        budget = budget - #payload
      end
      if not consumeIncoming(msgLane) then return items end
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
        local t = self.acceptedTail + 1
        self.acceptedTail = t
        self.acceptedQueue[t] = stream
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
  if self.acceptedHead > self.acceptedTail then
    return nil, "timeout"
  end
  local stream = self.acceptedQueue[self.acceptedHead]
  self.acceptedQueue[self.acceptedHead] = nil
  self.acceptedHead = self.acceptedHead + 1
  if self.acceptedHead > self.acceptedTail then
    self.acceptedQueue = {}
    self.acceptedHead = 1
    self.acceptedTail = 0
  end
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
  self.acceptedHead = 1
  self.acceptedTail = 0
  self.handle = 0
end

return SteamTransport
