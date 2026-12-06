local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local MpApi = import("gameplay/mp_api.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local Tcp = import("net/tcp.lua")
local SteamTransport = import("net/steam_transport.lua")
local Codec = import("protocol/codec.lua")
local BinWire = import("protocol/bin_wire.lua")
local NetBudget = import("protocol/net_budget.lua")
local Adjudicate = import("authority/adjudicate.lua")
local HubStream = import("authority/hub_stream.lua")
local WorldView = import("hack/world_view.lua")
local SeatConfig = import("gameplay/seat_config.lua")
local SeatWallet = import("gameplay/seat_wallet.lua")
local Presence = import("protocol/presence.lua")
local Closure = import("gameplay/closure.lua")
local Appearance = import("client/appearance.lua")
local NetTraffic = import("authority/net_traffic.lua")
local RingLog = import("authority/ring_log.lua")
local PartyVoice = import("authority/party_voice.lua")

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and type(spec.default) == "number" then return spec.default end
  return fallback
end

local function resolveParam(cfg, key, fallback)
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfg, key)
    if type(val) == "number" then return val end
  end
  if type(cfg) == "table" and type(tonumber(cfg[key])) == "number" then return tonumber(cfg[key]) end
  return schemaDefault(key, fallback)
end

local function activeCfg(server)
  if type(server) == "table" and type(server.config) == "table" then return server.config end
  return type(config) == "table" and config or nil
end

local Server = {
  HANDSHAKE_SECONDS = schemaDefault("serverHandshakeTimeoutSec", 2.0),
  MAX_WATCHERS = schemaDefault("serverMaxWatchers", 4),
  INPUT_MAP_LIMIT = schemaDefault("serverInputMapLimit", 256),
  ACCEPTS_PER_POLL = schemaDefault("serverAcceptsPerPoll", 16),
  STEP_DT_MIN = schemaDefault("serverStepDtMinSec", 0.01),
  STEP_DT_MAX = schemaDefault("serverStepDtMaxSec", 0.25),
  STEP_DT_DEFAULT = schemaDefault("serverStepDtDefaultSec", 0.05),
}
Server.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the live server: peers, seats, edge queues
Server.__index = Server

-- Requests kept per connection between two server steps. Inputs beyond it
-- drop the oldest input (only the newest samples matter after a stall);
-- other requests beyond it are refused.
Server.MAX_REQUESTS = schemaDefault("serverMaxRequestsPerPoll", 64)

-- Seatless read-only connections (hello watch = true) are a test capability.
-- server.allowWatch overrides the plugin config (tests use it).
local function allowsWatch(server)
  if server.allowWatch ~= nil then return server.allowWatch == true end
  return type(config) == "table" and config.allowWatch == true
end

local function listen(socket, port, session, address)
  local listener, err = Tcp.listen(socket, port, address)
  if not listener then
    return nil, err
  end
  return setmetatable({
    listener = listener,
    clock = socket.gettime,
    session = session,
    peers = {},
    partyVoice = PartyVoice.new({ maxPlayers = Session.capacity(session) }),
  }, Server)
end

function Server.live(socket, port, game, address, steamOpts)
  assert(Session.isAuthority(game.session), "player listener requires an authority")
  local server, err = listen(socket, port, game.session, address)
  if server then
    server.game = game
    -- Room-entry barrier (D036): the held StartRoom polls on this clock.
    game.roomSyncClock = server.clock
    server.readActors = function() return game:ReadActors() end
    server.tick = 0
    if type(steamOpts) == "table" and steamOpts.enabled ~= false then
      server:attachSteam(steamOpts.api, steamOpts.virtualPort)
    end
  end
  return server, err
end

-- D108: optional concurrent Steam P2P (SDR relay) listener alongside local TCP,
-- allowing the host's local loopback client and remote Steam friends to join the
-- same authority simultaneously. Returns true on success or nil, reason.
function Server:attachSteam(steamApi, virtualPort)
  if self.steamListener and not self.steamListener.closed then
    return true
  end
  local listener, err = SteamTransport.listen(steamApi, virtualPort, self.clock)
  if not listener then
    self.steamError = err
    return nil, err
  end
  self.steamListener = listener
  self.steamError = nil
  return true
end

-- Steam-only authority listener (used when TCP is disabled or in Steam-only tests).
function Server.liveSteam(steamApi, virtualPort, game, clock)
  assert(Session.isAuthority(game.session), "player listener requires an authority")
  local clockFn = clock or os.clock
  local listener, err = SteamTransport.listen(steamApi, virtualPort, clockFn)
  if not listener then
    return nil, err
  end
  local server = setmetatable({
    listener = nil,
    steamListener = listener,
    clock = clockFn,
    session = game.session,
    peers = {},
    partyVoice = PartyVoice.new({ maxPlayers = Session.capacity(game.session) }),
    game = game,
    readActors = function() return game:ReadActors() end,
    tick = 0,
  }, Server)
  game.roomSyncClock = server.clock
  return server
end

function Server:port()
  if not self.listener then return nil end
  local _, port = self.listener:getsockname()
  return tonumber(port)
end

local function recordLog(server, level, src, msg, now)
  local rl = server and server.game and server.game.ringLog
  if rl then RingLog.push(rl, level, src, msg, now or (server.clock and server.clock())) end
end

local function defaultLaneFor(kind)
  if Messages.D137_LANE and Messages.D137_LANE[kind] ~= nil then
    return Messages.D137_LANE[kind]
  end
  if kind == "snap2" or kind == "lane1_snap" then
    return NetBudget.LANE_SNAPSHOT
  end
  if kind == "hubChunk" or kind == "hubMeta" or kind == "hubCommit" or kind == "hubStream" then
    return NetBudget.LANE_BULK
  end
  return NetBudget.LANE_EVENT
end

local function sendMsg(server, peer, message, now, opts)
  local lane = (type(opts) == "table" and opts.lane ~= nil) and opts.lane or defaultLaneFor(message.t)
  local sendOpts = { lane = lane }
  if type(opts) == "table" and opts.allowOversize ~= nil then
    sendOpts.allowOversize = opts.allowOversize
  end
  local ok, nbytesOrErr = peer.stream:send(message.t, message, sendOpts)
  if not ok then
    peer.stream:close(nbytesOrErr)
    return false
  end
  if server then
    server.traffic = server.traffic or NetTraffic.new()
    local nbytes = type(nbytesOrErr) == "number" and nbytesOrErr or 0
    if nbytes <= 0 then
      local okEnc, encoded = pcall(Codec.encode, message)
      if okEnc and type(encoded) == "string" then nbytes = 4 + #encoded end
    end
    NetTraffic.record(server.traffic, peer.playerId or 0, message.t, nbytes, now or (server.clock and server.clock()))
  end
  return true
end

local function reply(peer, message, server, now, opts)
  sendMsg(server, peer, message, now, opts)
end

local function sendEncodedMsg(server, peer, kind, bytes, tick, now, trafficKind, opts)
  local ok, nbytesOrErr
  local lane = (type(opts) == "table" and opts.lane ~= nil) and opts.lane or defaultLaneFor(kind)
  local sendOpts = { lane = lane }
  if type(opts) == "table" and opts.allowOversize ~= nil then
    sendOpts.allowOversize = opts.allowOversize
  end
  if type(peer.stream.sendEncoded) == "function" then
    ok, nbytesOrErr = peer.stream:sendEncoded(kind, bytes, tick, sendOpts)
  else
    return false
  end
  if not ok then
    peer.stream:close(nbytesOrErr)
    return false
  end
  if server then
    server.traffic = server.traffic or NetTraffic.new()
    local nbytes = type(nbytesOrErr) == "number" and nbytesOrErr or (4 + #bytes)
    NetTraffic.record(server.traffic, peer.playerId or 0, trafficKind or kind, nbytes, now or (server.clock and server.clock()))
  end
  return true
end

-- D137 §3.4: Lazily create/adopt the authority bilateral PvE adjudication engine (XH-05).
function Server:ensureAdjudicate()
  if not self.adjudicate then
    self.adjudicate = Adjudicate.new({
      roomInst = self.lastRoomInst or 1,
      simTick = self.tick or 0,
    })
  end
  return self.adjudicate
end

-- D137 §3.4: Send a self-describing Lane 0 boundary event (TAG_LANE0 = 0x04 when binary).
function Server:sendLane0Event(peer, message, now)
  if peer.bin == BinWire.VERSION and type(peer.stream.sendEncoded) == "function" then
    local bytes = BinWire.encodeLane0Event(message)
    if bytes then
      return sendEncodedMsg(self, peer, message.t or "lane0", bytes, self.tick or 0, now, message.t or "lane0", {
        lane = NetBudget.LANE_EVENT,
      })
    end
  end
  return sendMsg(self, peer, message, now, { lane = NetBudget.LANE_EVENT })
end

-- D137 §3.4: Send Per-Peer ACKed-Baseline (K=32) Lane 1 delta snapshot (<= 1150 B MTU).
function Server:sendLane1Snapshot(peer, tick, state, now)
  if type(peer.stream.sendEncoded) ~= "function" then return false end
  peer.lane1Codec = peer.lane1Codec or BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
  local packet, meta = BinWire.encodeDelta(peer.lane1Codec, tick, state, peer.ackedSnapTick or 0)
  if not packet then return false end
  local ok = sendEncodedMsg(self, peer, "lane1_snap", packet, tick, now, "lane1_snap", {
    lane = NetBudget.LANE_SNAPSHOT,
  })
  return ok, meta
end

local function reject(peer, reason, server, now)
  reply(peer, Messages.error(reason), server, now)
end

local function refuse(peer, reason, now, server)
  reject(peer, reason, server, now)
  local handshakeSec = resolveParam(activeCfg(server), "serverHandshakeTimeoutSec", Server.HANDSHAKE_SECONDS)
  peer.stream:finish(reason, now + handshakeSec)
end

-- D114/D128: lazily ensure the authority partyVoice router exists (hot-reload safe).
function Server:ensurePartyVoice()
  local cap = Session.capacity(self.session)
  if not self.partyVoice then
    self.partyVoice = PartyVoice.new({ maxPlayers = cap })
  else
    self.partyVoice:setMaxPlayers(cap)
  end
  return self.partyVoice
end

local function sendPartyVoiceDescriptors(server, peer, now)
  local pv = server:ensurePartyVoice()
  for _, desc in ipairs(pv:descriptorsList()) do
    sendMsg(server, peer, desc, now)
  end
end

function Server:partyVoiceSnapshot(sinceSeq)
  return self:ensurePartyVoice():snapshot(sinceSeq)
end

local function watchers(server)
  local total = 0
  for _, other in ipairs(server.peers) do
    if other.watch then total = total + 1 end
  end
  return total
end

-- D087 readback: the last join decisions (name, how or queued:<reason>, seat).
local function noteJoin(server, name, how, now, seat)
  local list = server.joins or {}
  server.joins = list
  -- A held hello is decided again every poll: only a change of that name's decision is new.
  for i = #list, 1, -1 do
    if list[i].name == name then
      if list[i].how == how and list[i].seat == seat then return end
      break
    end
  end
  list[#list + 1] = { name = name, how = how, seat = seat, at = now }
  if #list > 8 then table.remove(list, 1) end
end

function Server:join(peer, message, now)
  if message.t ~= "hello" or not Messages.validHello(message) then
    return refuse(peer, "invalid hello, protocol or view (view 2 required)", now)
  end
  if message.watch then
    if not allowsWatch(self) then return refuse(peer, "watch connections are disabled", now) end
    if not self.game then return refuse(peer, "watch requires the live authority", now) end
    local maxWatchers = resolveParam(activeCfg(self), "serverMaxWatchers", Server.MAX_WATCHERS)
    if watchers(self) >= maxWatchers then return refuse(peer, "too many watch connections", now, self) end
    peer.watch = true
    peer.view = Messages.VIEW
    local binVer = message.bin == BinWire.VERSION and BinWire.VERSION or nil
    peer.bin = binVer
    reply(peer, { t = "welcome", protocol = Messages.PROTOCOL, watch = true, bin = binVer }, self, now)
    sendPartyVoiceDescriptors(self, peer, now)
    return
  end
  local reserved = Session.findSeat(self.session, message.name)
  if reserved and Session.online(self.session, reserved) then
    return refuse(peer, "name already connected", now)
  end
  for _, other in ipairs(self.peers) do
    if other ~= peer and other.queued and other.queued.name == message.name then
      return refuse(peer, "name already queued", now)
    end
  end
  -- D087: a new identity is held (queued) unless Session.admit lets it sit now. A
  -- server without a game world to ask (network-only harnesses) does not gate: open.
  local how, why = "open", nil
  if self.game and type(self.game.JoinFacts) == "function" then
    how, why = Session.admit(self.session, message.name, self.game:JoinFacts(message.name))
  end
  if not how then
    local first = not peer.queued
    peer.queued = peer.queued or { name = message.name, hello = message, since = now }
    peer.queued.reason = why
    if first then reply(peer, Messages.queue(why)) end
    noteJoin(self, message.name, "queued:" .. why, now)
    return
  end
  peer.queued = nil
  local playerId, status = Session.join(self.session, message.name, nil, now)
  if not playerId then
    return refuse(peer, status, now)
  end
  noteJoin(self, message.name, how, now, playerId)
  peer.playerId = playerId
  peer.slot = self.session.slots[playerId]
  peer.generation = peer.slot.connectionGeneration or 1
  -- D080: the hello is the first frame of the seat's upstream stream.
  Presence.heard(peer.slot.presence, now)
  -- Audit B #4: the seat's client seq map belongs to its previous connection
  -- (whose seq numbers are unrelated to this one's); acks restart with the
  -- first input of this connection.
  if self.inputMap then self.inputMap[playerId] = nil end
  self.ackConn = self.ackConn or {}
  self.ackConn[playerId] = nil
  peer.view = Messages.VIEW
  local binVer = message.bin == BinWire.VERSION and BinWire.VERSION or nil
  peer.bin = binVer
  peer.lane1Codec = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
  peer.ackedSnapTick = 0
  peer.lastSentRoomInst = nil
  local adj = self:ensureAdjudicate()
  adj:registerSeat(playerId, { seatGen = peer.generation, isRemote = true })
  local maxPlayers = Session.capacity(self.session)
  reply(peer, Messages.welcome(playerId, maxPlayers ~= Session.MAX_PLAYERS and maxPlayers or nil, binVer), self, now)
  sendPartyVoiceDescriptors(self, peer, now)
  recordLog(self, "info", "server", ("seat=%d joined name=%s how=%s conn=%d"):format(
    playerId, tostring(message.name), tostring(how), peer.conn or 0), now)
end

local function ownsSeat(server, peer)
  local slot = server.session.slots[peer.playerId]
  return slot and slot == peer.slot and Session.slotOnline(slot)
    and (slot.connectionGeneration or 1) == peer.generation
end

function Server:broadcastPartyVoice(frame, now)
  now = now or (self.clock and self.clock())
  local sent = 0
  for _, peer in ipairs(self.peers or {}) do
    local stream = peer.stream
    if stream and not stream.closing and not stream.closed
      and (peer.watch or (peer.playerId and ownsSeat(self, peer))) then
      if sendMsg(self, peer, frame, now) then
        stream:flush()
        sent = sent + 1
      end
    end
  end
  return sent
end

function Server:publishPartyVoice(seat, msg, now)
  now = now or (self.clock and self.clock())
  local pv = self:ensurePartyVoice()
  local frame, why = pv:accept(seat, msg, now)
  if not frame then return nil, why end
  self:broadcastPartyVoice(frame, now)
  return frame
end

-- roomReady counts at arrival (D036); it never enters the input queue.
local function roomReady(server, peer, msg, now)
  if not server.game or type(server.game.RoomSyncReady) ~= "function" then return reject(peer, "roomReady unavailable") end
  if peer.view ~= Messages.VIEW then return reject(peer, "roomReady requires view 2") end
  if not Messages.validRoomReady(msg) then return reject(peer, "invalid roomReady") end
  MpApi.authorityCall(server.game, "roomBarrier", "ready", peer.playerId, msg.inst, now)
end

-- The Crossroads stream receipts (D074) count at arrival, like roomReady.
local function hubReceipt(server, peer, msg, now)
  if not server.game or type(server.game.HubStreamReceipt) ~= "function" then return reject(peer, "hub stream unavailable") end
  if not Messages.validHubReceipt(msg) then return reject(peer, "invalid " .. tostring(msg.t)) end
  MpApi.authorityCall(server.game, "hubMerge", "receipt", peer.playerId, peer.conn, msg.t, msg.v, now)
end
-- D075 guest -> authority messages of a local private dialogue, and the
-- seat's personal state changes (the seat uplink, hack/seat_uplink.lua: a
-- dialogue's records and the Crossroads local play).
local LOCAL_TALK = {
  talkEffect = Messages.validTalkEffect,
  talkDone = Messages.validTalkDone,
}
local SEAT_UPLINK = {
  seatDelta = Messages.validSeatDelta,
  seatCommit = Messages.validSeatCommit,
}

local function acceptRequest(server, peer, msg, maxPlayers, now)
  if msg.t == "roomReady" then return roomReady(server, peer, msg, now) end
  if msg.t == "cutscene" then
    if not server.game or type(server.game.CutsceneReport) ~= "function" then return reject(peer, "cutscene unavailable") end
    if not Messages.validCutscene(msg) then return reject(peer, "invalid cutscene") end
    MpApi.authorityCall(server.game, "cutsceneBarrier", "report", peer.playerId, msg.id, msg.op, now, "guest")
    return
  end
  if msg.t == "hubAck" or msg.t == "hubNack" then return hubReceipt(server, peer, msg, now) end
  if msg.t == "hubPos" then
    if not server.game or type(server.game.HubPosition) ~= "function" then return reject(peer, "hub presence unavailable") end
    if not Messages.validHubPos(msg) then return reject(peer, "invalid hubPos") end
    MpApi.authorityCall(server.game, "hubMerge", "position", peer.playerId, msg, now)
    return
  end
  if msg.t == "hubBuy" then
    if not server.game or type(server.game.WorldBuy) ~= "function" then return reject(peer, "world purchase unavailable") end
    if not Messages.validHubBuy(msg) then return reject(peer, "invalid hubBuy") end
    local status, why = MpApi.authorityCall(server.game, "hubMerge", "buy", msg.op, peer.playerId, msg.item)
    if status == nil then reject(peer, "hubBuy: " .. tostring(why)) end
    return
  end
  if msg.t == "hubGift" then
    if not server.game or type(server.game.HubGift) ~= "function" then return reject(peer, "hub gift unavailable") end
    if not Messages.validHubGift(msg) then return reject(peer, "invalid hubGift") end
    local status, why = MpApi.authorityCall(server.game, "hubMerge", "gift", peer.playerId, msg, now)
    if status == nil then reject(peer, "hubGift: " .. tostring(why)) end
    return
  end
  if msg.t == "hubTalk" then
    if not server.game or type(server.game.HubTalk) ~= "function" then return reject(peer, "hub talk unavailable") end
    if not Messages.validHubTalk(msg) then return reject(peer, "invalid hubTalk") end
    local status, why = MpApi.authorityCall(server.game, "hubMerge", "talk", peer.playerId, msg, now)
    if status == nil then reject(peer, "hubTalk: " .. tostring(why)) end
    return
  end
  if msg.t == "hubClaim" then
    if not server.game or type(server.game.HubClaim) ~= "function" then return reject(peer, "hub claim unavailable") end
    if not Messages.validHubClaim(msg) then return reject(peer, "invalid hubClaim") end
    local status, why = MpApi.authorityCall(server.game, "hubMerge", "claim", peer.playerId, msg, now)
    if status == nil then reject(peer, "hubClaim: " .. tostring(why)) end
    return
  end
  if msg.t == "hubDepart" then
    if not server.game or type(server.game.HubDepart) ~= "function" then return reject(peer, "hub departure unavailable") end
    if not Messages.validHubDepart(msg) then return reject(peer, "invalid hubDepart") end
    local status, why = MpApi.authorityCall(server.game, "hubMerge", "depart", peer.playerId, msg, now)
    if status == nil then reject(peer, "hubDepart: " .. tostring(why)) end
    return
  end
  if msg.t == "hubMergeReady" then
    if not server.game or type(server.game.HubMergeReady) ~= "function" then return reject(peer, "hub merge unavailable") end
    if not Messages.validHubMergeReady(msg) then return reject(peer, "invalid hubMergeReady") end
    MpApi.authorityCall(server.game, "hubMerge", "mergeReady", peer.playerId, msg, now)
    return
  end
  if msg.t == "hubCheck" then
    if not server.game or type(server.game.HubCheck) ~= "function" then return reject(peer, "hub check unavailable") end
    if not Messages.validHubCheck(msg) then return reject(peer, "invalid hubCheck") end
    MpApi.authorityCall(server.game, "hubMerge", "check", peer.playerId, peer.conn, msg, now)
    return
  end
  -- D080: the minimal stream frame only counts as arrival (heard in poll).
  if msg.t == "up" then
    if not Messages.validUp(msg) then return reject(peer, "invalid up") end
    return
  end
  -- Lightweight RTT probe echoed immediately during Server:poll (60 Hz) so
  -- the client measures pure network ping independent of 30 Hz sim cadence.
  if msg.t == "ping" then
    if not Messages.validPing(msg) then return reject(peer, "invalid ping") end
    reply(peer, Messages.pong(msg.id), server, now)
    return
  end
  -- D114/D128: text-bandwidth party voice relay (seat bound to peer.playerId).
  if msg.t == "partyVoice" then
    local frame, why = server:publishPartyVoice(peer.playerId, msg, now)
    if not frame and why ~= "throttled" then
      return reject(peer, "invalid partyVoice: " .. tostring(why), server, now)
    end
    return
  end
  -- D137 §2.2 unified source-agnostic boundary primitives (all carry Env).
  if Messages.D137 and Messages.D137[msg.t] ~= nil and msg.t ~= "room" then
    if not Messages.validateD137(msg) then
      return reject(peer, "invalid " .. tostring(msg.t), server, now)
    end
    if msg.env.seat ~= peer.playerId then
      return reject(peer, "wrong seat", server, now)
    end
    if msg.t == "E_ROOM_READY" then
      if server.game and type(server.game.RoomSyncReady) == "function" then
        MpApi.authorityCall(server.game, "roomBarrier", "ready", peer.playerId, msg.env.roomInst, now)
      end
      return
    end
    if msg.t == "E_POSE" then
      if type(msg.ackSnapTick) == "number" and msg.ackSnapTick > (peer.ackedSnapTick or 0) then
        peer.ackedSnapTick = msg.ackSnapTick
      end
      local seq = msg.env and msg.env.viewTick
      if type(seq) == "number" and seq > 0 then
        peer.firstSeq = peer.firstSeq or seq
        if seq > (peer.seq or 0) then peer.seq = seq end
      end
      local maxRequests = resolveParam(activeCfg(server), "serverMaxRequestsPerPoll", Server.MAX_REQUESTS)
      if #peer.pending >= maxRequests then
        for idx, req in ipairs(peer.pending) do
          if req.t == "E_POSE" then
            table.remove(peer.pending, idx)
            peer.inputsDropped = (peer.inputsDropped or 0) + 1
            break
          end
        end
      end
      peer.pending[#peer.pending + 1] = msg
      return
    end
    local maxRequests = resolveParam(activeCfg(server), "serverMaxRequestsPerPoll", Server.MAX_REQUESTS)
    if #peer.pending >= maxRequests then
      return reject(peer, "input queue full", server, now)
    end
    peer.pending[#peer.pending + 1] = msg
    return
  end
  local maxRequests = resolveParam(activeCfg(server), "serverMaxRequestsPerPoll", Server.MAX_REQUESTS)
  if #peer.pending >= maxRequests then
    -- After a stall the newest pose replaces the oldest unapplied one.
    local oldest
    for index, request in ipairs(peer.pending) do
      if request.t == "E_POSE" then oldest = index; break end
    end
    if msg.t ~= "E_POSE" or not oldest then return reject(peer, "input queue full") end
    table.remove(peer.pending, oldest)
    peer.inputsDropped = (peer.inputsDropped or 0) + 1
  end
  -- D088: the closure the window brings (parts, assembled here; adopted in step) and its leave.
  if msg.t == "closure" then
    if not server.game or type(server.game.AdoptClosure) ~= "function" then return reject(peer, "closure unavailable") end
    if not Messages.validClosurePart(msg) then return reject(peer, "invalid closure") end
    peer.closureIn = peer.closureIn or {}
    local text, why = Closure.receive(peer.closureIn, msg.id, msg.i, msg.n, msg.s)
    if why then return reject(peer, "closure: " .. why) end
    if text then peer.pending[#peer.pending + 1] = { t = "closure", id = msg.id, text = text } end
    return
  end
  if msg.t == "leave" then
    if not server.game or type(server.game.ClosureParts) ~= "function" then return reject(peer, "leave unavailable") end
    if not Messages.validLeave(msg) then return reject(peer, "invalid leave") end
    peer.pending[#peer.pending + 1] = { t = "leave" }
    return
  end
  if msg.t == "exitVote" then
    if not server.game or type(server.game.ExitVote) ~= "function" then return reject(peer, "exitVote unavailable") end
    if not Messages.validExitVote(msg) then return reject(peer, "invalid exitVote") end
    peer.pending[#peer.pending + 1] = Messages.exitVote(msg.op, msg.door)
    return
  end
  if msg.t == "talk" then
    if not server.game or type(server.game.Talk) ~= "function" then return reject(peer, "talk unavailable") end
    if not Messages.validTalk(msg) then return reject(peer, "invalid talk") end
    peer.pending[#peer.pending + 1] = Messages.talk(msg.op, msg.k)
    return
  end
  if msg.t == "boon" then
    if not server.game or type(server.game.ChooseBoon) ~= "function" then return reject(peer, "boon unavailable") end
    if not Messages.validBoon(msg) then return reject(peer, "invalid boon") end
    peer.pending[#peer.pending + 1] = Messages.boon(msg.op, msg.choice)
    return
  end
  if msg.t == "runClear" then
    if not server.game or type(server.game.RunClearClose) ~= "function" then return reject(peer, "runClear unavailable") end
    if not Messages.validRunClearMsg(msg) then return reject(peer, "invalid runClear") end
    peer.pending[#peer.pending + 1] = Messages.runClear(msg.op)
    return
  end
  -- D075 local private dialogue: its line effects, the seat's personal
  -- records (perseat ops) and its end (hack/dialogue.lua Game:TalkLocalMessage).
  local localCheck = LOCAL_TALK[msg.t] or SEAT_UPLINK[msg.t]
  if localCheck then
    local entry = LOCAL_TALK[msg.t] and "TalkLocalMessage" or "SeatUplinkMessage"
    if not server.game or type(server.game[entry]) ~= "function" then return reject(peer, msg.t .. " unavailable") end
    if not localCheck(msg) then return reject(peer, "invalid " .. msg.t) end
    peer.pending[#peer.pending + 1] = msg
    return
  end
  return reject(peer, "invalid input", server, now)
end

-- The last closed connections, for the net status lines.
local function noteClosed(server, peer, now)
  local list = server.closedPeers or {}
  server.closedPeers = list
  list[#list + 1] = { seat = peer.playerId, conn = peer.conn, reason = tostring(peer.stream.closed), at = now }
  if #list > 8 then table.remove(list, 1) end
  if peer.playerId then
    server.closedBySeat = server.closedBySeat or {}
    server.closedBySeat[peer.playerId] = (server.closedBySeat[peer.playerId] or 0) + 1
  end
  recordLog(server, "info", "server", ("seat=%s conn=%s closed reason=%s"):format(
    tostring(peer.playerId or "-"), tostring(peer.conn or "-"), tostring(peer.stream.closed)), now)
end

function Server:poll()
  if not self.listener and not self.steamListener then
    return nil, "closed"
  end
  local now = self.clock()
  local maxPlayers = Session.capacity(self.session)
  -- Keep room for handshakes without allowing an unbounded accept pass.
  local available = 2 * maxPlayers - (#self.peers - watchers(self))
  local cfg = activeCfg(self)
  local acceptsPerPoll = resolveParam(cfg, "serverAcceptsPerPoll", Server.ACCEPTS_PER_POLL)
  local handshakeSec = resolveParam(cfg, "serverHandshakeTimeoutSec", Server.HANDSHAKE_SECONDS)
  if self.listener then
    for _ = 1, math.min(available, acceptsPerPoll) do
      local raw, err = self.listener:accept()
      if not raw then
        if err ~= "timeout" then
          return nil, err
        end
        break
      end
      local stream = Tcp.attach(raw, self.clock)
      if stream then
        self.connections = (self.connections or 0) + 1
        self.peers[#self.peers + 1] = {
          stream = stream, joinedBy = now + handshakeSec, seq = 0, pending = {},
          conn = self.connections, transport = "tcp",
        }
      end
    end
  end
  if self.steamListener and not self.steamListener.closed then
    local steamAvail = 2 * maxPlayers - (#self.peers - watchers(self))
    for _ = 1, math.min(math.max(0, steamAvail), acceptsPerPoll) do
      local stream, remoteSteamId = self.steamListener:accept()
      if not stream then break end
      self.connections = (self.connections or 0) + 1
      self.peers[#self.peers + 1] = {
        stream = stream, joinedBy = now + handshakeSec, seq = 0, pending = {},
        conn = self.connections, transport = "steam", remoteSteamId64 = remoteSteamId,
      }
    end
  end
  local active = {}
  local suspect, offline = Presence.seconds(config)
  for _, peer in ipairs(self.peers) do
    local stream = SteamTransport.isSteamStream(peer.stream)
      and SteamTransport.adopt(peer.stream)
      or Tcp.adopt(peer.stream)
    if peer.playerId and not ownsSeat(self, peer) then
      stream:close("seat disconnected")
    end
    if not peer.playerId and not peer.watch and not peer.queued and not stream.closing and now >= peer.joinedBy then
      refuse(peer, "hello timeout", now)
    end
    -- D087: a held hello is decided again every poll (the team may be at the crossroads now).
    if peer.queued and not peer.playerId and not stream.closing and not stream.closed then
      self:join(peer, peer.queued.hello, now)
    end
    for _, item in ipairs(stream:drain()) do
      if stream.closed or stream.closing then
        break
      end
      if peer.watch then
        refuse(peer, "watch connection is read-only", now)
      elseif peer.queued and not peer.playerId then
        reject(peer, "queued: no seat yet")
      elseif not peer.playerId then
        self:join(peer, item.msg, now)
      else
        -- D080: any frame of the seat's stream is its heartbeat.
        if ownsSeat(self, peer) then Presence.heard(peer.slot.presence, now) end
        acceptRequest(self, peer, item.msg, maxPlayers, now)
      end
    end
    stream:flush()
    -- D080: polled after this connection's frames were read, so a stall of
    -- the authority itself never times a seat out (what arrived meanwhile
    -- was just read). Offline: the seat leaves now and its connection closes.
    if ownsSeat(self, peer) and not stream.closed
      and Presence.check(peer.slot.presence, now, suspect, offline) == "offline" then
      stream:close("heartbeat timeout")
    end
    if stream.closing and (stream:pending() == 0 or now >= stream.deadline) then
      stream:close(stream.closing)
    end
    if stream.closed then
      noteClosed(self, peer, now)
      -- Unapplied input belongs to the closed connection, not its reserved seat.
      if ownsSeat(self, peer) then
        Session.release(self.session, peer.playerId, "closed", now)
      end
    else
      active[#active + 1] = peer
    end
  end
  self.peers = active
  return true
end

-- Seats that hold the room-entry barrier: connected player connections that
-- own their seat and declared view = 2. Watch, view-less and offline seats do not.
function Server:roomSyncSeats()
  local seats, seen = {}, {}
  for _, peer in ipairs(self.peers) do
    if peer.playerId and not peer.watch and peer.view == Messages.VIEW and not peer.stream.closing
      and not peer.stream.closed and ownsSeat(self, peer) and not seen[peer.playerId] then
      seen[peer.playerId] = true
      seats[#seats + 1] = peer.playerId
    end
  end
  table.sort(seats)
  return seats
end

local function updateRoomSync(server, roomId, heroes)
  local game = server.game
  if game and type(game.UpdateRoomSync) == "function" then
    local present = {}
    for _, hero in ipairs(heroes or {}) do
      if hero.playerId then present[hero.playerId] = true end
    end
    game:UpdateRoomSync(server:roomSyncSeats(), server.clock(), server.tick, roomId, present)
  end
end

-- Poll alone during setup. Begin stepping when the authority starts the encounter.
function Server:step(inputTick)
  local ok, err = self:poll()
  if not ok then
    return nil, err
  end
  if #self.peers == 0 then
    updateRoomSync(self, nil)
    if self.game and type(self.game.UpdateCutsceneBarrier) == "function" then
      pcall(self.game.UpdateCutsceneBarrier, self.game)
    end
    if self.game then self.game.netLines = self:netLines(self.clock()) end
    return { commands = {} }
  end
  local now = self.clock()
  local cfg = activeCfg(self)
  local dtMin = resolveParam(cfg, "serverStepDtMinSec", Server.STEP_DT_MIN)
  local dtMax = math.max(dtMin, resolveParam(cfg, "serverStepDtMaxSec", Server.STEP_DT_MAX))
  local dtDefault = resolveParam(cfg, "serverStepDtDefaultSec", Server.STEP_DT_DEFAULT)
  -- The step's length (the Crossroads stream budget is per second).
  self.stepSeconds = self.lastStepAt and math.max(dtMin, math.min(dtMax, now - self.lastStepAt)) or dtDefault
  self.lastStepAt = now
  local adj = self:ensureAdjudicate()
  for _, peer in ipairs(self.peers) do
    local pending = peer.pending
    peer.pending = {}
    for _, request in ipairs(pending) do
      if not ownsSeat(self, peer) then break end
      if request.t == "exitVote" or request.t == "E_EXIT_VOTE" then
        local op = request.op == "propose" and "start" or request.op
        local door = request.door ~= nil and request.door or request.doorId
        local status, why = MpApi.authorityCall(self.game, "exitVote", op, peer.playerId, door, "guest")
        if status == nil then reject(peer, "exitVote " .. tostring(op) .. ": " .. tostring(why), self, now) end
      elseif request.t == "talk" or request.t == "E_TALK" then
        local k = request.k ~= nil and request.k or request.choiceIdx
        local status, why = MpApi.authorityCall(self.game, "dialogueSync", request.op, peer.playerId, k, "guest")
        if status == nil then reject(peer, "talk " .. tostring(request.op) .. ": " .. tostring(why), self, now) end
      elseif request.t == "boon" or request.t == "E_BOON_CHOOSE" then
        local choice = request.choice ~= nil and request.choice or request.choiceIdx
        local op = request.op ~= nil and request.op or tostring(request.opToken or "")
        local instance, why = MpApi.authorityCall(self.game, "boonChoice", "choose", peer.playerId, choice, op)
        if not instance then reject(peer, "boon " .. tostring(choice) .. ": " .. tostring(why), self, now) end
      elseif request.t == "runClear" or request.t == "E_RUN_CLEAR_CLOSE" then
        local status, why = MpApi.authorityCall(self.game, "runClear", "close", peer.playerId, "guest")
        if status == nil then reject(peer, "runClear: " .. tostring(why), self, now) end
      elseif request.t == "E_CUTSCENE" then
        if self.game and type(self.game.CutsceneReport) == "function" then
          MpApi.authorityCall(self.game, "cutsceneBarrier", "report", peer.playerId, request.cutId, request.op, now, "guest")
        end
      elseif request.t == "E_HUB_BUY" then
        local op = request.op == "propose" and "start" or request.op
        local status, why = MpApi.authorityCall(self.game, "hubMerge", "buy", op, peer.playerId, request.itemName)
        if status == nil then reject(peer, "hubBuy: " .. tostring(why), self, now) end
      elseif request.t == "E_HUB_GIFT" then
        local status, why = MpApi.authorityCall(self.game, "hubMerge", "gift", peer.playerId, request, now)
        if status == nil then reject(peer, "hubGift: " .. tostring(why), self, now) end
      elseif request.t == "E_HUB_DEPART" then
        local status, why = MpApi.authorityCall(self.game, "hubMerge", "depart", peer.playerId, request, now)
        if status == nil then reject(peer, "hubDepart: " .. tostring(why), self, now) end
      elseif LOCAL_TALK[request.t] then
        local status, why = MpApi.authorityCall(self.game, "dialogueSync", "localMessage", peer.playerId, request)
        if status == nil then reject(peer, request.t .. ": " .. tostring(why), self, now) end
      elseif request.t == "closure" then
        local result = self.game:AdoptClosure(peer.playerId, request.text)
        sendMsg(self, peer, Messages.closureAck(request.id, result and "adopted" or "refused",
          result and result.applied or 0, result and result.refused or 0, result and result.dropped or 0), now)
      elseif request.t == "leave" or request.t == "E_LEAVE" then
        local id, parts
        if self.game and type(self.game.ClosureParts) == "function" then
          id, parts = self.game:ClosureParts(peer.playerId)
        end
        if id then
          for i, s in ipairs(parts) do sendMsg(self, peer, Messages.closurePart(id, i, #parts, s), now) end
        elseif request.t == "leave" then
          reject(peer, "leave: " .. tostring(parts), self, now)
        end
        local handshakeSec = resolveParam(cfg, "serverHandshakeTimeoutSec", Server.HANDSHAKE_SECONDS)
        peer.stream:finish("left", now + handshakeSec)
        break
      elseif SEAT_UPLINK[request.t] or request.t == "E_SEAT_UPLINK" then
        local status, why = MpApi.authorityCall(self.game, "seatUplink", "message", peer.playerId, request)
        if status == nil then reject(peer, request.t .. ": " .. tostring(why), self, now) end
      elseif Messages.D137 and Messages.D137[request.t] ~= nil then
        -- D137 Layer-2 Authority Adjudication (E_POSE, E_ATK_*, E_HOLD, E_AIM_TARGET, E_HIT, E_HURT, E_INTERACT*, E_HUB_CLAIM)
        local routed = true
        if self.game and type(self.game.RouteBoundary) == "function" then
          routed = self.game:RouteBoundary(peer.playerId, request) ~= false
        end
        if routed then
          local adjRes = adj:dispatch(request, self.tick + 1)
          if request.t == "E_POSE" and self.game and request.env and type(request.env.viewTick) == "number" and request.env.viewTick > 0 then
            self.game.inputSequences = self.game.inputSequences or {}
            self.game.inputSequences[peer.playerId] = (self.game.inputSequences[peer.playerId] or 0) + 1
            self:mapInput(peer.playerId, request.env.viewTick, peer.conn)
          end
          if adjRes and adjRes.rebound then
            self:sendLane0Event(peer, Messages.ePose(
              Messages.env(peer.playerId, peer.generation or 1, adj.roomInst, adjRes.rebound.tpEpoch, self.tick + 1, now),
              {
                x = adjRes.rebound.targetPose.x,
                y = adjRes.rebound.targetPose.y,
                z = adjRes.rebound.targetPose.z,
                vx = adjRes.rebound.targetPose.vx,
                vy = adjRes.rebound.targetPose.vy,
                vz = adjRes.rebound.targetPose.vz,
                aimAngle = adjRes.rebound.targetPose.angle,
                mode = adjRes.rebound.targetPose.mode or "idle",
                ackSnapTick = peer.ackedSnapTick or 0,
              }
            ), now)
          end
        end
      end
    end
  end
  if self.game and type(self.game.SyncRoomOffers) == "function" then
    self.game:SyncRoomOffers()
  end
  local actors = self.readActors()
  self.tick = self.tick + 1
  actors.tick = self.tick
  if actors.room and actors.room.id and actors.room.id ~= adj.roomInst then
    adj.roomInst = actors.room.id
  end
  adj:recordEnemySnapshot(self.tick, actors.enemies)
  adj:gcExpired(self.tick)
  updateRoomSync(self, actors.room and actors.room.id, actors.heroes)
  -- actors: this step's authority projection (heroes, enemies, room) for the
  -- authority window and test probes; only snap2/ev2/room/lane1 go on the wire.
  local result = { actors = actors, commands = {}, view = self:viewFrames(actors) }
  local roomMeta = self:extractRoomMeta(actors, result.view and result.view.roomMeta)
  for _, peer in ipairs(self.peers) do
    -- D075: the messages the game has for this seat's guest (talkLocal, seatAck).
    local out = ownsSeat(self, peer) and not peer.stream.closing
      and type(self.game.TakeSeatMessages) == "function" and self.game:TakeSeatMessages(peer.playerId)
    for _, msg in ipairs(out or {}) do sendMsg(self, peer, msg, now) end
    if not peer.stream.closing and (peer.watch or ownsSeat(self, peer)) then
      -- D137 Bug 2 root-cause fix: snap2.room always carries M-02/M-03 metadata, and
      -- D137 peers/servers opting into standalone Lane 0 `room` frames receive it before LoadMap.
      if (self.emitStandaloneRoom or peer.d137Room) and roomMeta and peer.lastSentRoomInst ~= roomMeta.inst then
        self:sendRoomMeta(peer, roomMeta, now)
      end
      self:sendHubStream(peer, now)
      self:sendView(peer, result.view, now)
      peer.stream:flush()
    elseif peer.stream.closing and not peer.stream.closed then
      peer.stream:flush()
    end
  end
  if self.game then self.game.netLines = self:netLines(self.clock()) end
  return result
end

function Server:sendRoomMeta(peer, roomMeta, now)
  if not peer or not roomMeta then return false end
  local roomMsg = Messages.room(roomMeta)
  if not Messages.validRoom(roomMsg) then return false end
  if self:sendLane0Event(peer, roomMsg, now) then
    peer.lastSentRoomInst = roomMeta.inst
    return true
  end
  return false
end

function Server:broadcastRoomMeta(roomMeta, now)
  if not roomMeta then return 0 end
  local sent = 0
  now = now or (self.clock and self.clock())
  for _, peer in ipairs(self.peers or {}) do
    if peer.stream and not peer.stream.closing and not peer.stream.closed
      and (peer.watch or (peer.playerId and ownsSeat(self, peer)))
      and peer.lastSentRoomInst ~= roomMeta.inst then
      if self:sendRoomMeta(peer, roomMeta, now) then
        peer.stream:flush()
        sent = sent + 1
      end
    end
  end
  return sent
end

-- D137 M-02/M-03: Extract real room Flipped, Encounter.Name, and Encounter.Spawns list
-- from authority room state (pure rules module: never accesses game globals directly).
function Server:extractRoomMeta(actors, fallbackMeta)
  if type(fallbackMeta) == "table" and fallbackMeta.name and fallbackMeta.inst then
    return fallbackMeta
  end
  local aRoom = type(actors) == "table" and actors.room or nil
  local gameMeta = nil
  if self.game and type(self.game.RoomMeta) == "function" then
    local ok, meta = pcall(self.game.RoomMeta, self.game)
    if ok and type(meta) == "table" then gameMeta = meta end
  end
  local name = (aRoom and aRoom.name) or (gameMeta and gameMeta.name)
  local inst = (aRoom and aRoom.id) or self.lastRoomInst
  if type(name) ~= "string" or name == "" or type(inst) ~= "number" or inst < 1 then
    return nil
  end
  local flipped = false
  if aRoom and type(aRoom.flipped) == "boolean" then
    flipped = aRoom.flipped
  elseif gameMeta and type(gameMeta.flipped) == "boolean" then
    flipped = gameMeta.flipped
  end
  local encName = (aRoom and aRoom.encounterName)
    or (aRoom and type(aRoom.encounter) == "table" and aRoom.encounter.name)
    or (gameMeta and gameMeta.encounterName)
    or name
  local spawns = {}
  local rawSpawns = (aRoom and aRoom.encounterSpawns) or (gameMeta and gameMeta.encounterSpawns)
  if type(rawSpawns) == "table" then
    local seen = {}
    for _, entry in ipairs(rawSpawns) do
      local ename = type(entry) == "string" and entry or (type(entry) == "table" and entry.Name or nil)
      if type(ename) == "string" and Messages.validResourceName(ename) and not seen[ename] then
        seen[ename] = true
        spawns[#spawns + 1] = ename
      end
    end
  end
  self.lastRoomInst = inst
  return {
    name = name,
    inst = inst,
    flipped = flipped,
    encounterName = encName,
    encounterSpawns = spawns,
    exits = aRoom and aRoom.exitsUnlocked == true or nil,
    combat = aRoom and aRoom.combat == true or nil,
  }
end

-- Status lines (authority status.txt): one per seated connection, then the
-- last closed connections. ackConn is the connection whose input the seat's
-- ack reports (audit B #4: always the current conn after a reconnect).
function Server:netLines(now)
  local lines = {}
  for _, peer in ipairs(self.peers) do
    if peer.playerId then
      local stream = peer.stream
      local ack = self.ackConn and self.ackConn[peer.playerId]
      lines[#lines + 1] = ("net seat=%d tick=%d conn=%d firstSeq=%s seq=%d ack=%s ackConn=%s pending=%d peak=%d replaced=%d read=%d sent=%d inputsDropped=%d idle=%.2f closedBefore=%d"):format(
        peer.playerId, self.tick or 0, peer.conn or 0, tostring(peer.firstSeq or "none"), peer.seq or 0,
        tostring(ack and ack.seq or "none"), tostring(ack and ack.conn or "none"),
        stream.pending and stream:pending() or 0, stream.peak or 0, stream.replaced or 0, stream.readBytes or 0,
        stream.sentBytes or 0, peer.inputsDropped or 0,
        peer.slot and peer.slot.presence.lastAt and now - peer.slot.presence.lastAt or 0,
        self.closedBySeat and self.closedBySeat[peer.playerId] or 0)
    end
  end
  local closed = {}
  for _, item in ipairs(self.closedPeers or {}) do
    closed[#closed + 1] = ("%s:%s:%s@%.3f"):format(tostring(item.seat or "-"), tostring(item.conn or "-"),
      item.reason:gsub("[%s,:@]", "_"), item.at)
  end
  lines[#lines + 1] = "netClosed " .. (#closed > 0 and table.concat(closed, ",") or "none")
  -- D087: held hellos (new identities during a night) and the last join decisions
  -- (how: known | hub | fresh-world, or queued:<reason>).
  local queued, joins = {}, {}
  for _, peer in ipairs(self.peers) do
    if peer.queued and not peer.playerId then
      queued[#queued + 1] = ("%s:%s:%.1f"):format(peer.queued.name:gsub("[%s,:]", "_"), peer.queued.reason, now - peer.queued.since)
    end
  end
  for _, j in ipairs(self.joins or {}) do
    joins[#joins + 1] = ("%s:%s%s"):format(j.name:gsub("[%s,:]", "_"), j.how, j.seat and (":" .. j.seat) or "")
  end
  lines[#lines + 1] = ("join queued=%s last=%s"):format(#queued > 0 and table.concat(queued, ",") or "none",
    #joins > 0 and table.concat(joins, ",") or "none")
  -- D080: every roster seat's presence (the one online state), then the timeouts.
  local roster = {}
  for seat in pairs(self.session.slots) do roster[#roster + 1] = seat end
  table.sort(roster)
  for _, seat in ipairs(roster) do lines[#lines + 1] = Presence.line(seat, self.session.slots[seat].presence, now) end
  local suspect, offline = Presence.seconds(config)
  local online = Session.onlineSeats(self.session)
  lines[#lines + 1] = ("presenceConfig suspect=%g offline=%g online=%s"):format(suspect, offline,
    #online > 0 and table.concat(online, ",") or "none")
  if self.adjudicate then
    local st = self.adjudicate.stats
    lines[#lines + 1] = ("adjudicate poseOk=%d poseRej=%d rebounds=%d fires=%d hitOk=%d hitDedup=%d hurtOk=%d hurtDedup=%d handovers=%d"):format(
      st.poseAccepted or 0, st.poseRejected or 0, st.rebounds or 0, st.firesRegistered or 0,
      st.hitsAccepted or 0, st.hitsDeduped or 0, st.hurtsAccepted or 0, st.hurtsDeduped or 0, st.handovers or 0)
  end
  local configs = {}
  for seat, record in pairs(self.ownConfigs or {}) do
    configs[#configs + 1] = ("%d:v%d:%s"):format(seat, record.v, record.cfg and record.cfg.w or "none")
  end
  table.sort(configs)
  lines[#lines + 1] = "ownConfig " .. (#configs > 0 and table.concat(configs, ",") or "none")
  -- D122: global & per-seat real-time traffic telemetry (snap2/ev2/hubStream/other).
  self.traffic = self.traffic or NetTraffic.new()
  for _, line in ipairs(NetTraffic.lines(self.traffic, now)) do
    lines[#lines + 1] = line
  end
  return lines
end

-- ack: client seq -> the authority's own SubmitInput seq, so the stock
-- sampler receipt (WorldView.applied) can be reported in the client's numbering.
function Server:mapInput(seat, clientSeq, conn)
  local sequences = self.game.inputSequences
  local internal = sequences and sequences[seat]
  if not Messages.validTick(internal) or not Messages.validTick(clientSeq) then return end
  self.inputMap = self.inputMap or {}
  local map = self.inputMap[seat] or {}
  self.inputMap[seat] = map
  map[#map + 1] = { internal = internal, client = clientSeq, conn = conn }
  local inputMapLimit = resolveParam(activeCfg(self), "serverInputMapLimit", Server.INPUT_MAP_LIMIT)
  while #map > inputMapLimit do table.remove(map, 1) end
end

function Server:acks()
  local ack = {}
  self.ackConn = self.ackConn or {}
  for seat, map in pairs(self.inputMap or {}) do
    local applied = WorldView.applied(self.game, seat)
    local best, keep, conn = 0, 1, nil
    for index, entry in ipairs(map) do
      -- Without a native receipt, fall back to the last accepted submission.
      if applied == nil or entry.internal <= applied then best, keep, conn = entry.client, index, entry.conn end
    end
    self.ackConn[seat] = best > 0 and { seq = best, conn = conn } or nil
    -- Keep the matched entry; older ones can never be reported again.
    if applied ~= nil and keep > 1 then
      for _ = 1, keep - 1 do table.remove(map, 1) end
    end
    ack[seat] = best
  end
  return ack
end

-- Build once per step, shared by every view = 2 connection.
function Server:viewFrames(actors)
  local wantedBin, wantedLegacy = false, false
  for _, peer in ipairs(self.peers) do
    if peer.view == Messages.VIEW then
      if peer.bin == BinWire.VERSION then wantedBin = true else wantedLegacy = true end
    end
  end
  if (not wantedBin and not wantedLegacy) or type(self.game.ViewSnapshot) ~= "function" then return nil end
  local snap = self.game:ViewSnapshot(actors, self.tick, self:acks())
  if not snap then return nil end
  snap.app = self:seatAppearance(Session.capacity(self.session))
  local roomMeta = self:extractRoomMeta(actors)
  if type(snap.room) == "table" and roomMeta then
    if snap.room.flipped == nil then snap.room.flipped = roomMeta.flipped end
    if snap.room.encounterName == nil and Messages.validResourceName(roomMeta.encounterName) then
      snap.room.encounterName = roomMeta.encounterName
    end
    if snap.room.encounterSpawns == nil and type(roomMeta.encounterSpawns) == "table" then
      snap.room.encounterSpawns = roomMeta.encounterSpawns
    end
  end
  local rawEvents = self.game:ViewEvents()
  -- Each seat's prediction configuration (gameplay/seat_config.lua), versioned.
  if type(self.game.SeatConfigs) == "function" then
    self.ownConfigs = self.ownConfigs or {}
    for seat, cfg in pairs(self.game:SeatConfigs(Session.capacity(self.session)) or {}) do
      SeatConfig.track(self.ownConfigs, seat, cfg)
    end
  end
  -- Each seat's wallet (gameplay/seat_wallet.lua, perseat), versioned.
  if type(self.game.SeatWallets) == "function" then
    self.ownWallets = self.ownWallets or {}
    for seat, wallet in pairs(self.game:SeatWallets(Session.capacity(self.session)) or {}) do
      SeatWallet.track(self.ownWallets, seat, wallet)
    end
  end
  -- Each seat's open boon choice and latest confirmed reward grant (D041, guestui).
  self.ownBoons = type(self.game.SeatBoons) == "function" and (self.game:SeatBoons(Session.capacity(self.session)) or {}) or {}
  self.ownGrants = type(self.game.SeatGrants) == "function" and (self.game:SeatGrants(Session.capacity(self.session)) or {}) or {}

  -- L2 binary wire path: single canonical encoder shared O(1) across all L2 peers.
  local binSnap, binIsKf, binBaseTick, binHasNewStr, binSnapStrCount, binEvents
  if wantedBin then
    self.binEnc = self.binEnc or BinWire.newEncoder()
    local bSnap, isKf, baseTick, hasNewStr = BinWire.encodeSnap(self.binEnc, snap)
    if #bSnap <= Codec.MAX_BYTES - SeatConfig.BUDGET then
      binSnap, binIsKf, binBaseTick, binHasNewStr = bSnap, isKf, baseTick, hasNewStr
      binSnapStrCount = #self.binEnc.strList
      binEvents = {}
      for _, message in ipairs(rawEvents) do
        -- D137 Bug 1B root-cause fix: non-destructive BinWire.encodeEv2Safe never mutates
        -- enc.strList on oversized trial, eliminating wire `bin bad string id` desyncs.
        local chunks = BinWire.encodeEv2Safe(self.binEnc, message, Codec.MAX_BYTES)
        if chunks then
          for _, encEv in ipairs(chunks) do
            binEvents[#binEvents + 1] = { bytes = encEv, tick = message.tick }
          end
        end
      end
    else
      -- Extremely rare >64KB binary keyframe: fall back to multi-part Codec split.
      wantedLegacy = true
    end
  end

  local snapParts, snapEncoded, events, eventEncoded
  if wantedLegacy then
    events, eventEncoded = {}, {}
    for _, message in ipairs(rawEvents) do
      local parts, encs = WorldView.split(message)
      for index, part in ipairs(parts) do
        events[#events + 1] = part
        eventEncoded[#eventEncoded + 1] = encs and encs[index] or nil
      end
    end
    snapParts, snapEncoded = WorldView.split(snap, WorldView.FRAME_LIMIT - SeatConfig.BUDGET)
  end

  return {
    tick = snap.tick,
    roomMeta = roomMeta,
    snap = snapParts, snapEncoded = snapEncoded,
    events = events, eventEncoded = eventEncoded,
    binSnap = binSnap, binIsKf = binIsKf, binBaseTick = binBaseTick,
    binHasNewStr = binHasNewStr, binSnapStrCount = binSnapStrCount, binEvents = binEvents,
  }
end

-- D120: the snap2 app field, each held seat's look (client/appearance.lua):
-- the seat default (config.seatAppearance, else Appearance.SEAT_DEFAULTS),
-- the CLI choice (session.appearance, dev/console.lua `appearance`), and a
-- retail costume trait of the seat's hero above both (picked Arachne armour).
function Server:seatAppearance(capacity)
  local session, game = self.session, self.game
  local overrides = type(session.appearance) == "table" and session.appearance or {}
  local defaults = type(config) == "table" and config.seatAppearance or nil
  return Appearance.seatsField(capacity, defaults,
    function(seat) return session.slots[seat] ~= nil end,
    function(seat) return overrides[seat] end,
    function(seat)
      if not game or type(game.SeatHero) ~= "function" then return nil end
      local ok, hero = pcall(game.SeatHero, game, seat)
      if not ok then return nil end
      local _, id = Appearance.traitCostume(hero)
      return id
    end)
end

-- The first snap2 part for a seated connection carries `own`: its seat's
-- configuration version, wallet, open boon offer and last grant.
local function ownPart(server, peer, part)
  local record = server.ownConfigs and server.ownConfigs[peer.playerId]
  local walRecord = server.ownWallets and server.ownWallets[peer.playerId]
  local boonRecord = server.ownBoons and server.ownBoons[peer.playerId]
  local grantRecord = server.ownGrants and server.ownGrants[peer.playerId]
  if peer.watch or not (record or walRecord or boonRecord or grantRecord) then return part end
  peer.cfgSent, peer.walSent = peer.cfgSent or {}, peer.walSent or {}
  local own = SeatConfig.ownField(record, peer.playerId, peer.cfgSent, server.clock())
    or { s = peer.playerId, v = 1 }
  own.wal = SeatWallet.ownField(walRecord, peer.walSent, server.clock())
  if boonRecord then own.boon = boonRecord end
  if grantRecord then own.gr = grantRecord end
  local out = {}
  for key, value in pairs(part) do out[key] = value end
  out.own = own
  if own.cfg and #Codec.encode(out) > Codec.MAX_BYTES then
    own.cfg, peer.cfgSent.v = nil, nil
    server.cfgTooLarge = (server.cfgTooLarge or 0) + 1
  end
  if own.wal and own.wal.r and #Codec.encode(out) > Codec.MAX_BYTES then
    own.wal.r, peer.walSent.v = nil, nil
    server.walTooLarge = (server.walTooLarge or 0) + 1
  end
  if own.boon and #Codec.encode(out) > Codec.MAX_BYTES then
    own.boon = nil
    server.boonTooLarge = (server.boonTooLarge or 0) + 1
  end
  return out
end

-- Splice a peer's small `own` table onto the already-encoded snap2 part 1
-- object so N seated peers do not re-serialize the entire world snapshot N times.
local function ownPartEncoded(server, peer, part, baseEncoded)
  if type(baseEncoded) ~= "string" or part.own ~= nil then
    return nil
  end
  local record = server.ownConfigs and server.ownConfigs[peer.playerId]
  local walRecord = server.ownWallets and server.ownWallets[peer.playerId]
  local boonRecord = server.ownBoons and server.ownBoons[peer.playerId]
  local grantRecord = server.ownGrants and server.ownGrants[peer.playerId]
  if peer.watch or not (record or walRecord or boonRecord or grantRecord) then
    return baseEncoded
  end
  peer.cfgSent, peer.walSent = peer.cfgSent or {}, peer.walSent or {}
  local own = SeatConfig.ownField(record, peer.playerId, peer.cfgSent, server.clock())
    or { s = peer.playerId, v = 1 }
  own.wal = SeatWallet.ownField(walRecord, peer.walSent, server.clock())
  if boonRecord then own.boon = boonRecord end
  if grantRecord then own.gr = grantRecord end
  local out = Codec.appendObjectField(baseEncoded, "own", own)
  if not out then return nil end
  if own.cfg and #out > Codec.MAX_BYTES then
    own.cfg, peer.cfgSent.v = nil, nil
    server.cfgTooLarge = (server.cfgTooLarge or 0) + 1
    out = Codec.appendObjectField(baseEncoded, "own", own)
  end
  if own.wal and own.wal.r and #out > Codec.MAX_BYTES then
    own.wal.r, peer.walSent.v = nil, nil
    server.walTooLarge = (server.walTooLarge or 0) + 1
    out = Codec.appendObjectField(baseEncoded, "own", own)
  end
  if own.boon and #out > Codec.MAX_BYTES then
    own.boon = nil
    server.boonTooLarge = (server.boonTooLarge or 0) + 1
    out = Codec.appendObjectField(baseEncoded, "own", own)
  end
  return out
end

-- O(1) splice of a peer's `own` table onto already-encoded L2 BIN_SNAP bytes.
local function ownPartBin(server, peer, baseBytes)
  local record = server.ownConfigs and server.ownConfigs[peer.playerId]
  local walRecord = server.ownWallets and server.ownWallets[peer.playerId]
  local boonRecord = server.ownBoons and server.ownBoons[peer.playerId]
  local grantRecord = server.ownGrants and server.ownGrants[peer.playerId]
  if peer.watch or not (record or walRecord or boonRecord or grantRecord) then
    return baseBytes
  end
  peer.cfgSent, peer.walSent = peer.cfgSent or {}, peer.walSent or {}
  local own = SeatConfig.ownField(record, peer.playerId, peer.cfgSent, server.clock())
    or { s = peer.playerId, v = 1 }
  own.wal = SeatWallet.ownField(walRecord, peer.walSent, server.clock())
  if boonRecord then own.boon = boonRecord end
  if grantRecord then own.gr = grantRecord end
  local out = BinWire.appendOwn(baseBytes, own)
  if not out then return baseBytes end
  if own.cfg and #out > Codec.MAX_BYTES then
    own.cfg, peer.cfgSent.v = nil, nil
    server.cfgTooLarge = (server.cfgTooLarge or 0) + 1
    out = BinWire.appendOwn(baseBytes, own) or baseBytes
  end
  if own.wal and own.wal.r and #out > Codec.MAX_BYTES then
    own.wal.r, peer.walSent.v = nil, nil
    server.walTooLarge = (server.walTooLarge or 0) + 1
    out = BinWire.appendOwn(baseBytes, own) or baseBytes
  end
  if own.boon and #out > Codec.MAX_BYTES then
    own.boon = nil
    server.boonTooLarge = (server.boonTooLarge or 0) + 1
    out = BinWire.appendOwn(baseBytes, own) or baseBytes
  end
  return out
end

function Server:sendView(peer, view, now)
  if not view or peer.view ~= Messages.VIEW then return end
  now = now or (self.clock and self.clock())
  local canEncoded = type(peer.stream.sendEncoded) == "function"
  if peer.bin == BinWire.VERSION and view.binSnap and canEncoded then
    -- Check if peer is cleanly aligned with the shared canonical delta stream:
    --   1. Last tick sent to peer matches delta's baseTick
    --   2. No previous LATEST eviction broke continuity
    --   3. No unsent LATEST snap2 sits in peer's queue about to be evicted now
    local replaced = peer.stream.replaced or 0
    local hasQueued = type(peer.stream.hasQueuedLatest) == "function" and peer.stream:hasQueuedLatest("snap2")
    local useDelta = (not view.binIsKf)
      and (peer.binSyncedTick == view.binBaseTick)
      and ((peer.binLastReplaced or 0) == replaced)
      and (not hasQueued)
    local baseBytes
    local isKeyframeSend = false
    if useDelta then
      baseBytes = view.binSnap
    elseif view.binIsKf then
      baseBytes = view.binSnap
      isKeyframeSend = true
    else
      if not view.binKeyframe then
        view.binKeyframe = BinWire.encodeCurrentKeyframe(self.binEnc, view.binSnapStrCount)
      end
      baseBytes = view.binKeyframe
      isKeyframeSend = true
    end
    local wireBytes = ownPartBin(self, peer, baseBytes)
    -- D137 Bug 1B fix: never downgrade a keyframe or frame introducing new strings
    -- to a droppable snap2; reliable sync/ev2 ride Lane 0, regular deltas ride Lane 1.
    local isSyncFrame = isKeyframeSend or view.binHasNewStr
    if isSyncFrame and type(peer.stream.dropQueuedLatest) == "function" then
      -- Evict stale Lane 1 deltas so they can never flush after this newer Lane 0 keyframe.
      peer.stream:dropQueuedLatest("snap2", view.tick)
    end
    local wireKind = isSyncFrame and "snap2_sync" or "snap2"
    local snapLane = isSyncFrame and NetBudget.LANE_EVENT or NetBudget.LANE_SNAPSHOT
    if sendEncodedMsg(self, peer, wireKind, wireBytes, view.tick, now, "snap2", { lane = snapLane, allowOversize = true }) then
      peer.binSyncedTick = view.tick
      peer.binLastReplaced = peer.stream.replaced or 0
    end
    for _, item in ipairs(view.binEvents or {}) do
      sendEncodedMsg(self, peer, "ev2", item.bytes, item.tick, now, "ev2", { lane = NetBudget.LANE_EVENT })
    end
    return
  end
  for index, part in ipairs(view.snap or {}) do
    local baseEnc = view.snapEncoded and view.snapEncoded[index]
    local enc = canEncoded and baseEnc and (index == 1 and ownPartEncoded(self, peer, part, baseEnc) or baseEnc) or nil
    if enc then
      sendEncodedMsg(self, peer, part.t, enc, part.tick, now, nil, { lane = NetBudget.LANE_SNAPSHOT, allowOversize = true })
    else
      sendMsg(self, peer, index == 1 and ownPart(self, peer, part) or part, now, { lane = NetBudget.LANE_SNAPSHOT, allowOversize = true })
    end
  end
  for index, part in ipairs(view.events or {}) do
    local enc = view.eventEncoded and view.eventEncoded[index]
    if canEncoded and enc then
      sendEncodedMsg(self, peer, part.t, enc, part.tick, now, nil, { lane = NetBudget.LANE_EVENT })
    else
      sendMsg(self, peer, part, now, { lane = NetBudget.LANE_EVENT })
    end
  end
end

-- The Crossroads state stream (D068/D074/D137 Lane 2 Bulk Paced): every step a
-- seated view connection gets what its seat's Lane 2 stream budget allows,
-- gated by Steam cbPendingReliable <= 16 KiB backpressure.
function Server:sendHubStream(peer, now)
  local game = self.game
  if peer.watch or peer.view ~= Messages.VIEW or not game or type(game.HubStreamStep) ~= "function" then return end
  if type(peer.stream.pendingReliable) == "function" then
    local pending = peer.stream:pendingReliable()
    if not HubStream.canPushSteam(pending) then
      return
    end
  end
  local ok, messages = pcall(game.HubStreamStep, game, peer.playerId, peer.conn, now, self.stepSeconds)
  if not ok then
    self.hubStreamErrors = (self.hubStreamErrors or 0) + 1
    self.hubStreamError = messages
    recordLog(self, "warn", "hubStream", "step error: " .. tostring(messages), now)
    return
  end
  local bulkOpts = HubStream.sendOpts()
  for _, message in ipairs(messages) do sendMsg(self, peer, message, now, bulkOpts) end
  -- The presence relay (H3): the other seats' positions, when changed.
  if type(game.HubPeersFor) == "function" then
    local okPeers, peers = pcall(game.HubPeersFor, game, peer.playerId)
    if okPeers and peers then sendMsg(self, peer, peers, now, { lane = NetBudget.LANE_SNAPSHOT }) end
  end
end

function Server:close()
  -- D036/D079: a held room start is released by this signal, not by the server's silence.
  if self.game and type(self.game.RoomSyncClosed) == "function" then pcall(self.game.RoomSyncClosed, self.game, self.clock()) end
  if self.game and type(self.game.CutsceneClosed) == "function" then pcall(self.game.CutsceneClosed, self.game, self.clock()) end
  if self.listener then
    self.listener:close()
    self.listener = nil
  end
  if self.steamListener then
    self.steamListener:close()
    self.steamListener = nil
  end
  for _, peer in ipairs(self.peers) do
    peer.stream:close()
    if ownsSeat(self, peer) then
      Session.release(self.session, peer.playerId, "closed", self.clock())
    end
  end
  self.peers = {}
end

return Server
