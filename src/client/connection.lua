local BinWire = import("protocol/bin_wire.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local MpApi = import("gameplay/mp_api.lua")
local Gate = import("hack/guest_gate.lua")
local Messages = import("protocol/messages.lua")
local NetBudget = import("protocol/net_budget.lua")
local Session = import("protocol/session.lua")
local Tcp = import("net/tcp.lua")
local SteamTransport = import("net/steam_transport.lua")
local View = import("client/view.lua")
local HubLocal = import("client/hub_local.lua")
local TalkLocal = import("client/talk_local.lua")
local Closure = import("gameplay/closure.lua")
local SeatUplink = import("client/seat_uplink.lua")
local PartyVoiceRelay = import("client/party_voice_relay.lua")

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

local function activeCfg(client)
  if type(client) == "table" and type(client.config) == "table" then return client.config end
  return type(config) == "table" and config or nil
end

local Client = {
  RTT_EWMA_ALPHA = schemaDefault("clientRttEwmaAlpha", 0.25),
  PING_INIT_DELAY = schemaDefault("clientPingInitDelaySec", 0.5),
  PING_INTERVAL = schemaDefault("clientPingIntervalSec", 1.0),
  PING_WINDOW = schemaDefault("clientPingWindow", 16),
}
Client.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the live connection and its send guard
Client.__index = Client

-- D040: the only message types a play client sends to the authority, by
-- purpose. Any other type is refused before it reaches the socket and
-- counted (view status line viewSend).
Client.SEND = { hello = "join", roomReady = "ready", exitVote = "choice", talk = "choice",
  boon = "choice", runClear = "choice", cutscene = "ready",
  -- D137 v0.2.0 unified source-agnostic boundary primitives (§2.2)
  E_POSE = "boundary_pose", E_AIM_TARGET = "boundary_pose",
  E_ATK_CHARGE_START = "boundary", E_ATK_CHARGE_STAGE = "boundary", E_ATK_FIRE = "boundary",
  E_ATK_CHARGE_CANCEL = "boundary", E_ATK_RELEASE = "boundary", E_ATK_EARLY_WINDOW = "boundary",
  E_ATK_LOCOMOTION_END = "boundary", E_HOLD = "boundary", E_HIT = "boundary", E_HURT = "boundary",
  E_INTERACT = "boundary", E_INTERACT_RESULT = "boundary", E_HUB_CLAIM = "boundary",
  E_SEAT_UPLINK = "boundary", E_ROOM_READY = "ready", E_EXIT_VOTE = "choice", E_TALK = "choice",
  E_BOON_CHOOSE = "choice", E_SPELL_CHOOSE = "choice", E_TALENT_INVEST = "choice",
  E_SHOP_OP = "choice", E_CUTSCENE = "ready", E_RUN_CLEAR_CLOSE = "choice",
  E_HUB_BUY = "choice", E_HUB_GIFT = "choice", E_HUB_DEPART = "choice", E_LEAVE = "closure",
  -- The Crossroads state stream receipts (D074, client/hub_local.lua).
  hubAck = "ready", hubNack = "ready",
  -- The fixed-frame sync check (D069-3, client/hub_local.lua).
  hubCheck = "check",
  -- The Crossroads presence relay (H3, display data).
  hubPos = "presence",
  -- The merge sync point (H3.5, D072): this seat's increments are up.
  hubMergeReady = "ready",
  -- The departure sync point (H6): this seat used a departure door locally.
  hubDepart = "choice",
  -- A world write request from the local Crossroads (H5).
  hubClaim = "choice",
  -- A main story dialogue chosen in the local Crossroads (H7).
  hubTalk = "choice",
  -- A world purchase from the local Crossroads: start, confirm, cancel (H7).
  hubBuy = "choice",
  -- A main story gift chosen in the local Crossroads (H7).
  hubGift = "choice",
  -- D075: this seat's private dialogue (client/talk_local.lua): its line
  -- effects for the authority, its end.
  talkEffect = "dialogue", talkDone = "dialogue",
  -- This seat's personal state changes (client/seat_uplink.lua: a dialogue's
  -- records, the Crossroads local play).
  seatDelta = "uplink", seatCommit = "uplink",
  -- D080: the minimal upstream stream frame (Client:keepStream), RTT probe & Lane 0 keyframe resync.
  up = "stream", ping = "stream", snap_resync_req = "stream",
  -- D088: the player's own closure it brings on joining, and its leave.
  closure = "closure", leave = "closure",
  -- D114/D128: text-bandwidth party voice events (never audio).
  partyVoice = "voice" }


-- Wraps stream:send(msg, opts) with the whitelist and the per-type counts. The
-- wrapper calls the send of the stream's current class (net/tcp.lua after a reload).
function Client.guard(stream, sent)
  local own = rawget(stream, "send") -- a stream table with its own send (tests)
  stream.send = function(self, msg, opts)
    local t = type(msg) == "table" and msg.t or nil
    if type(t) ~= "string" or not Client.SEND[t] then
      local key = tostring(t ~= nil and t or msg)
      sent.refused[key] = (sent.refused[key] or 0) + 1
      return nil, "message type not allowed: " .. key
    end
    sent.allowed[t] = (sent.allowed[t] or 0) + 1
    -- Every allowed frame is upstream stream data (D080, Client:keepStream).
    sent.frames = (sent.frames or 0) + 1
    local class = getmetatable(self)
    return (class and class.send or own)(self, msg, opts)
  end
  stream.guardedBy = Client.guard
  return stream
end

-- A transport made by an earlier copy of net/tcp.lua, net/steam_transport.lua
-- or of this module (hot reload): the current stream class and send guard.
local function adopt(client)
  local stream = client.transport
  local isSteam = SteamTransport.isSteamStream(stream)
  local expectedMt = isSteam and SteamTransport.Stream or Tcp.Stream
  if getmetatable(stream) ~= expectedMt or stream.guardedBy ~= Client.guard then
    if isSteam then SteamTransport.adopt(stream) else Tcp.adopt(stream) end
    stream.send = nil
    Client.guard(stream, client.sent or { allowed = {}, refused = {} })
  end
  return stream
end

local function initClient(stream, socketApi, hello, view)
  local sent = { allowed = {}, refused = {} }
  Client.guard(stream, sent)
  stream:send(hello)
  if not stream.connectBy then stream:flush() end
  if stream.closed then
    return nil, stream.closed
  end
  View.reset(view); view.sent = sent
  -- Centralized Connection Epoch transition: invalidates all remote leases,
  -- merge holds, and orphaned inflight uplinks belonging to the previous socket.
  HubLocal.onEpochChange(view.hub, view.uplink, view.epoch)
  local client = setmetatable({
    transport = stream, socket = socketApi, seq = 0, tick = 0,
    ackedSnapTick = 0, seatGeneration = 1, snapResyncSent = 0,
    lastSnap2Own = nil, _hasSnap2Own = false,
    view = view, sent = sent,
  }, Client)
  -- D136 B1 + X-1: GUI / AI / CLI share one centralized scoped Client MpApi gateway.
  local mpApi = (type(view.mpApi) == "table" and view.mpApi.scope == "client" and view.mpApi)
    or MpApi.newClientGateway(function() return client, client.playerId ~= nil end, view.fallbacks)
  client.mpApi = mpApi
  view.mpApi = mpApi
  if view.hub then
    view.hub.send = mpApi.hubReceipt
    view.hub.mpApi = mpApi
  end
  -- Room-entry barrier (D036): view.lua reports each frame in which the local
  -- map matches the newest authority room; poll sends roomReady once the local
  -- load of that room also finished (GuestStartRoom).
  view.onRoom = function(inst, name, g)
    if client.roomReadyInst ~= inst then client.loadedRoom = { inst = inst, name = name, g = g } end
  end
  -- D039/D037/D136: GUI buttons, local door use, AI AgentBridge, and CLI all route via mpApi.
  view.exitVote = mpApi.exitVote
  -- D056/D057/D136: dialogue buttons, AI, and CLI all route via mpApi.
  view.talk = mpApi.talk
  -- D037/D041/D136: boon menu cards, AI, and CLI all route via mpApi.
  view.chooseBoon = mpApi.chooseBoon
  -- D061-2/D037/D136: run-clear screen Close button, AI, and CLI all route via mpApi.
  view.closeRunClear = mpApi.closeRunClear
  -- D093/D037/D136: cutscene skip button, local playback completion, AI, and CLI route via mpApi.
  view.cutscene = mpApi.cutscene
  return client
end

-- view: the client/view.lua state the client hands snap2/ev2 to (required:
-- the authority only serves view 2 connections).
-- connectSeconds: the connect guard (config.connectSeconds, net/tcp.lua).
function Client.connect(socket, port, name, address, background, view, connectSeconds)
  assert(type(view) == "table", "Client.connect requires a view state")
  local hello = Messages.hello(name, nil, View.VERSION, nil, BinWire.VERSION)
  if not Messages.validHello(hello) then
    return nil, "invalid name"
  end
  local stream, err = Tcp.connect(socket, port, address, background, connectSeconds)
  if not stream then
    return nil, err
  end
  return initClient(stream, socket, hello, view)
end

-- D108: connect to a Steam host via Valve SDR (ISteamNetworkingSockets P2P).
-- Uses the identical D040 Client.guard send whitelist and Codec protocol as TCP.
function Client.connectSteam(steamApi, hostSteamId64, virtualPort, name, view, connectSeconds, clock)
  assert(type(view) == "table", "Client.connectSteam requires a view state")
  local hello = Messages.hello(name, nil, View.VERSION, nil, BinWire.VERSION)
  if not Messages.validHello(hello) then
    return nil, "invalid name"
  end
  local clockFn = clock or os.clock
  local stream, err = SteamTransport.connect(steamApi, hostSteamId64, virtualPort, clockFn, connectSeconds)
  if not stream then
    return nil, err
  end
  local clockApi = { gettime = clockFn }
  return initClient(stream, clockApi, hello, view)
end

-- A Crossroads stream receipt (hubAck/hubNack, D074).
function Client:hubReceipt(msg)
  local ok, reason = self.transport:send(msg)
  if ok then self.transport:flush() end
  return ok, reason
end

function Client:accept(msg)
  if msg.t == "error" then
    return type(msg.reason) == "string"
  end
  if not self.playerId then
    -- D087: held unseated (a new identity during a night); the welcome follows.
    if msg.t == "queue" then
      if not Messages.validQueue(msg) then return false end
      self.queued = msg.reason
      return true
    end
    local id = msg.playerId
    local maxPlayers = msg.maxPlayers
    if maxPlayers == nil then
      maxPlayers = Session.MAX_PLAYERS
    end
    if msg.t == "welcome" and Messages.validWelcome(msg) and Messages.accepts(msg.protocol)
      and msg.bin == BinWire.VERSION
      and Session.validSeat(maxPlayers) and Session.validSeat(id, maxPlayers) then
      local seatGen = (type(msg.generation) == "number" and msg.generation >= 1) and math.floor(msg.generation) or 1
      self.playerId, self.maxPlayers, self.queued = id, maxPlayers, nil
      self.seatGeneration = seatGen
      if self.view then
        self.view.seatGeneration = seatGen
      end
      if self.predictor and type(self.predictor.setRoomContext) == "function" then
        self.predictor:setRoomContext(nil, seatGen, nil)
      end
      if self.transport then
        self.transport.binMode = true
      end
      return true
    end
    return false
  end
  if msg.t == "snap2" then
    -- D137 pure BinWire receive path: reject legacy non-BinWire Codec text-object `snap2`.
    if msg._binWire ~= true and msg._lane1 ~= true then
      return false
    end
    local snapMsg
    if msg._lane1 then
      local newest = self.view and self.view.snaps and self.view.snaps[#self.view.snaps] or nil
      local cap = self.maxPlayers or Session.MAX_PLAYERS
      local ack = type(msg.ack) == "table" and #msg.ack == cap and msg.ack
        or (newest and type(newest.ack) == "table" and #newest.ack == cap and newest.ack)
        or nil
      if not ack then
        ack = {}
        for i = 1, cap do ack[i] = 0 end
      end
      local hud = type(msg.hud) == "table" and #msg.hud == cap and msg.hud
        or (newest and type(newest.hud) == "table" and #newest.hud == cap and newest.hud)
        or nil
      if not hud then
        hud = {}
        for i = 1, cap do hud[i] = false end
      end
      local room = msg.room
      if room == nil then
        local laneInst = msg._lane1Meta and msg._lane1Meta.roomInst or nil
        local rm = self.view and self.view.roomMeta or nil
        if rm and (laneInst == nil or rm.inst == laneInst) then
          room = {
            name = rm.name,
            inst = rm.inst,
            exits = rm.exits == true,
            combat = rm.combat == true,
            flipped = rm.flipped,
            encounterName = rm.encounterName,
            challengeEncounterName = rm.challengeEncounterName,
            encounterSpawns = rm.encounterSpawns,
            mode = rm.mode,
            ld = rm.ld,
          }
        elseif newest and newest.room and (laneInst == nil or newest.room.inst == laneInst) then
          room = newest.room
        end
      end
      local own = msg.own
      if own == nil then
        if self._hasSnap2Own then
          own = self.lastSnap2Own
        elseif type(self.transport) == "table" and type(self.transport.lastSnap2Meta) == "table" then
          own = self.transport.lastSnap2Meta.own
        end
      end
      snapMsg = {
        t = "snap2",
        v = msg.v or Messages.VIEW,
        tick = msg.tick,
        time = msg.time,
        room = room,
        ack = ack,
        ents = msg.ents or {},
        hud = hud,
        names = msg.names or (newest and newest.names) or nil,
        app = msg.app or (newest and newest.app) or nil,
        own = own,
      }
      if not View.validSnap2(snapMsg, self.maxPlayers) then
        self:sendSnapResyncReq("invalid_lane1_snap")
        return nil
      end
    else
      snapMsg = {}
      for k, v in pairs(msg) do
        if k ~= "_binWire" then snapMsg[k] = v end
      end
      if not View.validSnap2(snapMsg, self.maxPlayers) then
        return false
      end
    end
    local applied = View.snapshot(self.view, snapMsg, self.socket.gettime())
    if applied then
      if not msg._lane1 and (snapMsg.part == nil or snapMsg.part == 1) then
        self.lastSnap2Own = snapMsg.own
        self._hasSnap2Own = true
      end
      self.tick = math.max(self.tick, snapMsg.tick)
      self.ackedSnapTick = math.max(self.ackedSnapTick or 0, snapMsg.tick)
      if self.predictor and type(self.predictor.setAckSnapTick) == "function" then
        self.predictor:setAckSnapTick(self.ackedSnapTick)
      end
    end
    return applied
  end
  if msg.t == "pong" then
    if not Messages.validPong(msg) then return false end
    local sentAt = self.pingSent and self.pingSent[msg.id]
    if sentAt then
      self.pingSent[msg.id] = nil
      local now = self.socket.gettime()
      local sampleMs = math.max(0, (now - sentAt) * 1000)
      local alpha = resolveParam(activeCfg(self), "clientRttEwmaAlpha", Client.RTT_EWMA_ALPHA)
      if self.rttMs == nil then
        self.rttMs = sampleMs
      else
        self.rttMs = self.rttMs * (1 - alpha) + sampleMs * alpha
      end
      self.lastPongAt = now
      if self.view then self.view.rttMs = self.rttMs end
    end
    return true
  end
  if msg.t == "ev2" then
    if not View.validEv2(msg, self.maxPlayers) then return false end
    return View.events(self.view, msg)
  end
  if msg.t == "E_POSE" then
    if not Messages.validEPose(msg) then return false end
    local applied = true
    if self.predictor and type(self.predictor.reconcileTeleport) == "function" then
      applied = self.predictor:reconcileTeleport(msg, msg.env and msg.env.tpEpoch) == true
    end
    if applied and self.view then
      self.view.lastRebound = msg
    end
    return true
  end
  if msg.t == "E_HERO_FORCE" then
    if not Messages.validEHeroForce(msg) then return false end
    self.view.pendingForces = self.view.pendingForces or {}
    self.view.pendingForces[#self.view.pendingForces + 1] = msg
    if self.predictor and type(self.predictor.applyHeroForce) == "function" then
      self.predictor:applyHeroForce(msg)
    end
    return true
  end
  if msg.t == "room" then
    if not Messages.validRoom(msg) then return false end
    if not self.view.roomMeta or msg.inst >= (self.view.roomMeta.inst or 0) then
      self.view.roomMeta = msg
    end
    if self.predictor and type(self.predictor.setRoomContext) == "function" then
      if msg.inst >= (self.predictor.roomInst or 1) then
        self.predictor:setRoomContext(msg.inst, self.seatGeneration, nil)
      end
    end
    return true
  end
  -- D114/D128: text-bandwidth party voice broadcast from authority.
  if msg.t == "partyVoice" then
    if not Messages.validPartyVoice(msg, self.maxPlayers) then return false end
    self.partyVoice = self.partyVoice or (self.view and self.view.partyVoice) or PartyVoiceRelay.new()
    self.partyVoice:onReceive(msg, self.socket.gettime())
    if self.view then self.view.partyVoice = self.partyVoice end
    return true
  end
  -- D088: this seat's closure on leaving (parts), the receipt of the one brought.
  if msg.t == "closure" then
    if not Messages.validClosurePart(msg) then return false end
    self.closureIn = self.closureIn or {}
    local text, why = Closure.receive(self.closureIn, msg.id, msg.i, msg.n, msg.s)
    if why then return false end
    if text then self.closureText = text end
    return true
  end
  if msg.t == "closureAck" then
    if not Messages.validClosureAck(msg) then return false end
    self.closureAck = msg
    return true
  end
  if msg.t == "hubPeers" then
    if not Messages.validHubPeers(msg) then return false end
    local hub = self.view.hub or HubLocal.new()
    self.view.hub = hub
    hub.peers, hub.peersAt, hub.seat = msg.peers, self.socket.gettime(), self.playerId
    return true
  end
  if msg.t == "hubClaimResult" and Messages.validHubClaimResult(msg) then
    self.view.hub = self.view.hub or HubLocal.new()
    local done = HubLocal.claimResult(self.view.hub, msg)
    local onAnswer = self.claimAnswers and self.claimAnswers[msg.id]
    if onAnswer then
      self.claimAnswers[msg.id] = nil
      local ok, err = pcall(onAnswer, msg)
      if not ok then self.view.hub.error = "claim answer: " .. tostring(err) end
    end
    return done
  end
  if (msg.t == "hubMergeReq" and Messages.validHubMergeReq(msg)) or (msg.t == "hubMergeDone" and Messages.validHubMergeDone(msg)) then
    self.view.hub = self.view.hub or HubLocal.new()
    return HubLocal.mergeMessage(self.view.hub, msg)
  end
  if msg.t == "hubVersion" or msg.t == "hubChunk" or msg.t == "hubCommit" then
    -- The Crossroads state stream (D068/D074, client/hub_local.lua).
    local hub = self.view.hub or HubLocal.new()
    self.view.hub = hub
    hub.mpApi = self.mpApi
    hub.send = self.mpApi and self.mpApi.hubReceipt or nil
    return HubLocal.receive(hub, msg, self.socket.gettime())
  end
  -- D075: a private dialogue to play here, and the authority's receipt of its records.
  self.view.uplink = self.view.uplink or SeatUplink.new()
  if msg.t == "talkLocal" and Messages.validTalkLocal(msg) then
    self.view.talkLocal = self.view.talkLocal or TalkLocal.new(self.view.uplink)
    return TalkLocal.receive(self.view.talkLocal, msg)
  end
  -- The receipt of this seat's personal state changes (the one uplink).
  if msg.t == "seatAck" and Messages.validSeatAck(msg) then
    if self.view.talkLocal and msg.resend then self.view.talkLocal.counts.resend = (self.view.talkLocal.counts.resend or 0) + 1 end
    return SeatUplink.receive(self.view.uplink, msg)
  end
  return false
end
local function sendRequest(client, request)
  local ok, reason = client.transport:send(request)
  if not ok then return nil, reason end
  client.transport:flush()
  if client.transport.closed then return nil, client.transport.closed end
  return true
end

-- D088: the closure this player brings (whole text, sent in parts) and its leave.
function Client:sendClosure(text, id)
  local parts = Closure.parts(text)
  for i, s in ipairs(parts) do
    local ok, why = sendRequest(self, Messages.closurePart(id, i, #parts, s))
    if not ok then return nil, why end
  end
  return #parts
end

function Client:sendLeave()
  return sendRequest(self, Messages.leave())
end

function Client:poll()
  local stream = adopt(self)
  if stream.connectBy and not stream.closed then
    if SteamTransport.isSteamStream(stream) then
      if not stream:pollConnect(self.socket.gettime()) then
        if stream.closed then return {}, stream.closed, 0 end
        return {}
      end
    else
      local _, writable = self.socket.select({}, { stream.socket }, 0)
      if #writable > 0 and stream.socket:getpeername() then
        stream.connectBy = nil
      elseif #writable > 0 or self.socket.gettime() >= stream.connectBy then
        stream:close("connection failed or timed out")
      else
        return {}
      end
    end
  end
  self.transport:flush()
  local accepted = {}
  local batch = self.transport:drain()
  local resyncReqs = type(self.transport.takeResyncReqs) == "function" and self.transport:takeResyncReqs() or nil
  if resyncReqs and #resyncReqs > 0 and not self.transport.closed then
    local lastReq = resyncReqs[#resyncReqs]
    self:sendSnapResyncReq(lastReq and lastReq.reason or "unknown_baseline")
  end
  for _, item in ipairs(batch) do
    local applied = self:accept(item.msg)
    if applied == false then
      self.transport:close("invalid server message")
      return nil, "invalid server message"
    elseif applied then
      accepted[#accepted + 1] = item
    end
  end
  if not self.transport.closed then self:checkRoomReady() end
  return accepted, self.transport.closed, #batch
end

-- D137 W4-A: reliably request an immediate snapshot keyframe over Lane 0 when
-- the transport drops a Lane 1 delta due to missing/evicted baseline.
function Client:sendSnapResyncReq(reason)
  if not self.transport or self.transport.closed then return nil, "closed" end
  local msg = Messages.snapResyncReq(reason or "unknown_baseline")
  if not Messages.validSnapResyncReq(msg) then
    msg = Messages.snapResyncReq("unknown_baseline")
  end
  local ok, err = self.transport:send(msg, { lane = NetBudget.LANE_EVENT })
  if not ok then return nil, err end
  self.snapResyncSent = (self.snapResyncSent or 0) + 1
  self.transport:flush()
  if self.transport.closed then return nil, self.transport.closed end
  return true
end

-- Sends roomReady for an authority room instance this client received in
-- snap2 once the local copy of that room finished loading for that instance:
-- the view bound the record of its Gate.follow to the instance and stream
-- (Gate.bind) and GuestStartRoom finished with every critical step
-- (Gate.started). A failed hero setup or a record of an earlier instance of
-- the same map never qualifies. Once per instance. The seat alignment is not
-- required: the authority spawns this seat's unit only after its StartRoom
-- input block ends.
function Client:checkRoomReady()
  local pending = self.loadedRoom
  if not pending or not self.playerId then return end
  if self.roomReadyInst == pending.inst then self.loadedRoom = nil; return end
  if not Gate.started(pending.g, pending.name, pending.inst, self.view.stream) then return end
  local sentOk
  if type(self.mpApi) == "table" and type(self.mpApi.roomReady) == "function" then
    sentOk = self.mpApi.roomReady(pending.inst)
  else
    sentOk = self:sendRoomReady(pending.inst)
  end
  if sentOk then
    self.roomReadyInst, self.roomReadyAt, self.loadedRoom = pending.inst, self.socket.gettime(), nil
  end
end

-- The one send point (test packages wrap it to delay or drop the message).
function Client:sendRoomReady(inst)
  local msg = Messages.roomReady(inst)
  if not Messages.validRoomReady(msg) then return nil, "invalid roomReady" end
  return sendRequest(self, msg)
end

-- D039 exit vote: op = "start" (door optional) | "confirm" | "cancel". The
-- one guest entry for the prompt buttons, the local door use and the CLI.
-- The authority answers through room.exit in snap2 (or an error message).
function Client:exitVote(op, door)
  if not self.playerId then return nil, "seat not assigned" end
  local msg = Messages.exitVote(op, door)
  if not Messages.validExitVote(msg) then return nil, "invalid exitVote" end
  local ok, reason = sendRequest(self, msg)
  self.exitSent = { op = op, door = door, at = self.socket.gettime(), ok = ok == true, reason = reason,
    n = ((self.exitSent and self.exitSent.n) or 0) + 1 }
  self.view.exitSent = self.exitSent
  return ok, reason
end

-- D056/D057 dialogue: op = "advance" (the initiator moves the line on) |
-- "vote" (option k of a choice line; "choose" is the same). The one guest
-- entry for the dialogue buttons and the CLI. The authority answers through
-- room.dlg in snap2 (or an error message).
function Client:talk(op, k)
  if not self.playerId then return nil, "seat not assigned" end
  if op == "choose" then op = "vote" end
  -- D075: while this seat's private dialogue plays here, the input is for it.
  local own = self.view.talkLocal
  if own and own.current and own.current.state == "playing" then
    local ok, reason = TalkLocal.input(own, op, k)
    self.talkSent = { op = op, k = k, at = self.socket.gettime(), ok = ok == true, reason = reason, local_ = true,
      n = ((self.talkSent and self.talkSent.n) or 0) + 1 }
    self.view.talkSent = self.talkSent
    return ok, reason
  end
  local msg = Messages.talk(op, k)
  if not Messages.validTalk(msg) then return nil, "invalid talk" end
  local ok, reason = sendRequest(self, msg)
  self.talkSent = { op = op, k = k, at = self.socket.gettime(), ok = ok == true, reason = reason,
    n = ((self.talkSent and self.talkSent.n) or 0) + 1 }
  self.view.talkSent = self.talkSent
  return ok, reason
end

-- D037/D041 boon choice: the one guest entry for the boon menu buttons and CLI.
-- Sends { t = "boon", op, choice } which calls StockReward.choose on the authority.
function Client:chooseBoon(choice, op)
  if not self.playerId then return nil, "seat not assigned" end
  op = op or (self.view and self.view.ownBoon and self.view.ownBoon.op) or nil
  local msg = Messages.boon(op, choice)
  if not Messages.validBoon(msg) then return nil, "invalid boon" end
  local ok, reason = sendRequest(self, msg)
  self.boonSent = { op = op, choice = choice, at = self.socket.gettime(), ok = ok == true, reason = reason,
    n = ((self.boonSent and self.boonSent.n) or 0) + 1 }
  self.view.boonSent = self.boonSent
  return ok, reason
end

-- D061-2/D037 run-clear screen close: the one guest entry for the screen Close
-- button and CLI. Sends { t = "runClear", op = "close" }.
function Client:closeRunClear()
  if not self.playerId then return nil, "seat not assigned" end
  local msg = Messages.runClear("close")
  if not Messages.validRunClearMsg(msg) then return nil, "invalid runClear" end
  local ok, reason = sendRequest(self, msg)
  self.runClearSent = { op = "close", at = self.socket.gettime(), ok = ok == true, reason = reason,
    n = ((self.runClearSent and self.runClearSent.n) or 0) + 1 }
  self.view.runClearSent = self.runClearSent
  return ok, reason
end

-- D093/D037 cutscene barrier report: Client:cutscene(op) or Client:cutscene(id, op).
-- op = "done" | "skip". Shared entry for the skip button, local playback finish, and CLI.
function Client:cutscene(idOrOp, op)
  if not self.playerId then return nil, "seat not assigned" end
  local id
  if op == nil and type(idOrOp) == "string" then
    op = idOrOp
    local snaps = self.view and self.view.snaps
    local newest = snaps and snaps[#snaps]
    local cut = newest and newest.room and newest.room.cut
    id = cut and cut.id or (self.view and self.view.cutsceneView and self.view.cutsceneView.cutId)
  else
    id = idOrOp
  end
  if not id then return nil, "no active cutscene" end
  local msg = Messages.cutscene(id, op)
  if not Messages.validCutscene(msg) then return nil, "invalid cutscene" end
  local ok, reason = sendRequest(self, msg)
  self.cutsceneSent = { id = id, op = op, at = self.socket.gettime(), ok = ok == true, reason = reason,
    n = ((self.cutsceneSent and self.cutsceneSent.n) or 0) + 1 }
  self.view.cutsceneSent = self.cutsceneSent
  return ok, reason
end

-- D075: one message of this seat's private dialogue (Client.SEND "dialogue").
-- H6: a departure door used in this window's local Crossroads (the gate's
-- refused UseEscapeDoor / UseDreamRunDoor) asks the authority for the departure.
function Client:hubDepart(kind, door, map, x, y, reach)
  if not self.playerId then return nil, "seat not assigned" end
  return sendRequest(self, Messages.hubDepart(kind, door, map, x, y, reach))
end

-- H7: a main story gift chosen locally (the gate's refused GiveGift).
function Client:hubGift(npc, resource, amount, lines)
  if not self.playerId then return nil, "seat not assigned" end
  return sendRequest(self, Messages.hubGift(npc, resource, amount, lines))
end

-- H7: a world purchase (the gate's routed local cauldron purchase; a window's confirm).
function Client:hubBuy(op, item)
  if not self.playerId then return nil, "seat not assigned" end
  return sendRequest(self, Messages.hubBuy(op, item))
end

-- H7/D089: main story lines chosen locally (the gate's refused PlayTextLines).
function Client:hubTalk(npc, lines, x, y)
  if not self.playerId then return nil, "seat not assigned" end
  return sendRequest(self, Messages.hubTalk(npc, lines, x, y))
end

-- H5: a world write request (the gate's routed local use); the id is this client's.
-- onAnswer(msg): called with its hubClaimResult (the gate's continuation: the
-- vow altar's screen opens once its lease is granted).
function Client:hubClaim(kind, target, arg, multi, acts, onAnswer)
  if not self.playerId then return nil, "seat not assigned" end
  self.claimSerial = (self.claimSerial or 0) + 1
  local id = self.claimSerial
  local ok, why = sendRequest(self, Messages.hubClaim(id, kind, target, arg, multi, acts))
  if ok then
    self.view.hub = self.view.hub or HubLocal.new()
    HubLocal.claimSent(self.view.hub, id, kind, target)
    if type(onAnswer) == "function" then
      self.claimAnswers = self.claimAnswers or {}
      self.claimAnswers[id] = onAnswer
    end
  end
  return ok, why
end

function Client:sendLocal(msg)
  if not self.playerId then return nil, "seat not assigned" end
  return sendRequest(self, msg)
end

-- D114/D128: send a text-bandwidth partyVoice event to the authority (audio keys rejected).
function Client:sendPartyVoice(payload)
  if not self.playerId then return nil, "seat not assigned" end
  local msg = Messages.partyVoice(payload)
  if not Messages.validPartyVoice(msg, self.maxPlayers) then return nil, "invalid partyVoice" end
  return sendRequest(self, msg)
end

-- D137 v0.2.0: send a validated source-agnostic boundary message on its canonical 3-Lane route.
function Client:sendBoundary(msg)
  if not self.playerId then
    return nil, "seat not assigned"
  end
  if type(msg) == "table" and msg.t == "E_POSE" then
    local latestAck = self.ackedSnapTick or self.tick or 0
    if type(latestAck) == "number" and latestAck > (msg.ackSnapTick or 0) then
      msg.ackSnapTick = latestAck
    end
  end
  if not Messages.validateD137(msg) then
    return nil, "invalid D137 boundary message"
  end
  local lane = Messages.D137_LANE[msg.t]
  if lane == nil then lane = NetBudget.LANE_EVENT end
  local ok, err = self.transport:send(msg, { lane = lane })
  if not ok then
    return nil, err
  end
  self.seq = self.seq + 1
  self.transport:flush()
  if self.transport.closed then
    return nil, self.transport.closed
  end
  return true
end

function Client:sendBoundaries(list)
  if type(list) ~= "table" then return true end
  for i = 1, #list do
    local ok, err = self:sendBoundary(list[i])
    if not ok then return nil, err end
  end
  return true
end

-- D080/D074: the upstream stream is continuous. Every network step sends at
-- least one frame; the authority's seat presence is the arrival of any of
-- them (authority/server.lua). mark: Client:streamMark() taken at the start
-- of the step. When the step sent nothing else (the Crossroads local mode
-- sends no input), the minimal `up` frame goes out.
function Client:streamMark()
  return self.sent.frames or 0
end

function Client:keepStream(mark)
  if not self.playerId or self.transport.closed then return nil end
  if (self.sent.frames or 0) ~= mark then return false end
  local msg = Messages.up(self.tick or 0)
  if not Messages.validUp(msg) then return nil, "invalid up" end
  local ok, reason = sendRequest(self, msg)
  if ok then self.upFrames = (self.upFrames or 0) + 1 end
  return ok, reason
end

-- Lightweight RTT probe (~6 bytes) for live in-game ping display.
function Client:ping(now, force)
  if not self.playerId or self.transport.closed then return false end
  now = now or (self.socket and self.socket.gettime and self.socket.gettime())
  if type(now) ~= "number" then return false end
  local cfg = activeCfg(self)
  local initDelay = resolveParam(cfg, "clientPingInitDelaySec", Client.PING_INIT_DELAY)
  local interval = resolveParam(cfg, "clientPingIntervalSec", Client.PING_INTERVAL)
  local pingWindow = resolveParam(cfg, "clientPingWindow", Client.PING_WINDOW)
  if not force then
    if not self.nextPingAt then
      self.nextPingAt = now + initDelay
      return false
    end
    if now < self.nextPingAt then return false end
  end
  self.nextPingAt = now + interval
  self.pingSeq = (self.pingSeq or 0) + 1
  local id = self.pingSeq
  self.pingSent = self.pingSent or {}
  self.pingSent[id] = now
  if id > pingWindow then self.pingSent[id - pingWindow] = nil end
  return sendRequest(self, Messages.ping(id))
end

function Client:close()
  self.transport:close()
end

return Client
