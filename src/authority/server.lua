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
-- Strict Lane 1 payload ceiling: 1146 B payload + 4 B wire length header = 1150 B MTU red line.
local LANE1_PAYLOAD_MAX_BYTES = NetBudget.LANE1_MAX_PACKET_BYTES - 4
local SUPPORTS_CHALLENGE_ENC = (type(Messages.room) == "function")
  and (Messages.room({
    name = "A", inst = 1, flipped = false, encounterName = "A",
    encounterSpawns = {}, challengeEncounterName = "B",
  }).challengeEncounterName == "B")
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
    server:ensureAdjudicate()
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
  server:ensureAdjudicate()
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
  local sendOpts
  if not (type(opts) == "table" and opts.legacyLatest == true) then
    local lane = (type(opts) == "table" and opts.lane ~= nil) and opts.lane or defaultLaneFor(message.t)
    sendOpts = { lane = lane }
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
  local sendOpts
  if not (type(opts) == "table" and opts.legacyLatest == true) then
    local lane = (type(opts) == "table" and opts.lane ~= nil) and opts.lane or defaultLaneFor(kind)
    sendOpts = { lane = lane }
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

-- D137 §3.4: Bind production authority callbacks on Adjudicate and share the
-- single adjudicate instance with `game.adjudicate` (so hack/down.lua remote
-- DamageHero suppression and bilateral E_HIT/E_HURT share one source of truth).
function Server:bindAdjudicateCallbacks(adj, force)
  if not adj or not self.game then return adj end
  local game = self.game
  game.adjudicate = adj
  if not force and adj._callbacksBoundGame == game then
    return adj
  end
  adj._callbacksBoundGame = game
  if type(game.GetEffectiveBaseDamage) == "function" then
    adj.getEffectiveBaseDamage = function(seat, weaponName, projName, staticBase)
      return game:GetEffectiveBaseDamage(seat, weaponName, projName, adj.sjson, staticBase)
    end
  end
  if type(game.GetEnemyAttackBaseDamage) == "function" then
    adj.getEnemyAttackDamage = function(sourceKey, weaponName, projKey, sjson, authWeaponHint)
      return game:GetEnemyAttackBaseDamage(sourceKey, weaponName, projKey, sjson or adj.sjson, authWeaponHint)
    end
  end
  if type(game.ResolveWeaponProjectiles) == "function" then
    adj.resolveWeaponProjectiles = function(weaponName, sjson)
      return game:ResolveWeaponProjectiles(weaponName, sjson or adj.sjson)
    end
  end
  if type(game.ApplyAdjudicatedEnemyDamage) == "function" then
    adj.onApplyEnemyDamage = function(targetKey, finalDamage, triggerArgs, st, nowTick)
      return game:ApplyAdjudicatedEnemyDamage({
        seat = st and st.seat or nil,
        targetKey = targetKey,
        damage = finalDamage,
        triggerArgs = triggerArgs,
        lifetimeMultiplierApplied = type(triggerArgs) == "table" and triggerArgs.LifetimeMultiplierApplied == true,
        tick = nowTick,
      })
    end
  end
  if type(game.ApplyAdjudicatedHeroDamage) == "function" then
    adj.onApplyHeroDamage = function(seat, finalDmg, msg, st, nowTick)
      return game:ApplyAdjudicatedHeroDamage({
        seat = seat,
        damage = finalDmg,
        msg = msg,
        seatState = st,
        tick = nowTick,
      })
    end
  end
  if type(game.DestroyAdjudicatedProjectile) == "function" then
    adj.onDestroyProjectile = function(projKey, seat, nowTick)
      return game:DestroyAdjudicatedProjectile(projKey, seat, nowTick)
    end
  end
  -- D137 W5-A (Astra Major #11): wire live retail IsLocationBlocked collision probe
  -- into the shared authority adjudicator via the Game adapter (preserving rules-module purity).
  if force or adj.isLocationBlocked == nil then
    adj.isLocationBlocked = function(x, y)
      if type(game.IsLocationBlocked) == "function" then
        return game:IsLocationBlocked(x, y) == true
      end
      if type(game.isBlocked) == "function" then
        return game.isBlocked(x, y) == true
      end
      return false
    end
  end
  return adj
end

-- D137 §3.4 / W8-A (Opus Q-1/Q-2): Lazily create/adopt the authority bilateral PvE
-- adjudication engine (XH-05), passing live retail ContentRoot (via Game:ContentRoot())
-- so SjsonLoader resolves authoritative PlayerWeapons.sjson / PlayerProjectiles.sjson.
function Server:ensureAdjudicate()
  if not self.adjudicate then
    if self.game and self.game.adjudicate then
      self.adjudicate = self.game.adjudicate
    else
      local contentRoot = (self.game and type(self.game.ContentRoot) == "function" and self.game:ContentRoot()) or nil
      self.adjudicate = Adjudicate.new({
        roomInst = self.lastRoomInst or 1,
        simTick = self.tick or 0,
        contentRoot = contentRoot,
      })
    end
  end
  if self.game then
    self:bindAdjudicateCallbacks(self.adjudicate)
  end
  return self.adjudicate
end

local function extractHeroTraits(hero)
  if type(hero) ~= "table" then return nil end
  local out = {}
  local seen = {}
  local hasAny = false
  if type(hero.Traits) == "table" then
    for i = 1, #hero.Traits do
      local tr = hero.Traits[i]
      if type(tr) == "string" and not seen[tr] then
        seen[tr] = true
        out[#out + 1] = tr
        hasAny = true
      elseif type(tr) == "table" then
        local name = tr.Name or tr.name
        if not name or not seen[name] then
          if name then seen[name] = true end
          out[#out + 1] = tr
          hasAny = true
        end
      end
    end
  end
  if type(hero.TraitDictionary) == "table" then
    for k, v in pairs(hero.TraitDictionary) do
      if type(k) == "string" and v and not seen[k] then
        seen[k] = true
        out[#out + 1] = k
        hasAny = true
      end
    end
  end
  if hasAny then return out end
  return nil
end

local function syncSeatToAdjudicate(server, adj, seat)
  if not adj or type(seat) ~= "number" then return nil end
  local slot = server.session and server.session.slots and server.session.slots[seat] or nil
  local game = server.game
  local hero = game and type(game.SeatHero) == "function" and game:SeatHero(seat) or nil
  local st = adj:getSeat(seat)
  local anchorRebound = nil
  if not st then
    local pose = nil
    if hero and hero.ObjectId and type(game.location) == "function" then
      local hx, hy = game:location(hero.ObjectId)
      if type(hx) == "number" and type(hy) == "number" then
        pose = { x = hx, y = hy, z = 0, angle = 0 }
      end
    end
    st = adj:registerSeat(seat, {
      seatGen = (slot and slot.connectionGeneration) or 1,
      isRemote = true,
      online = slot == nil or Session.slotOnline(slot),
      pose = pose,
      health = (hero and type(hero.Health) == "number") and hero.Health or 100,
      maxHealth = (hero and type(hero.MaxHealth) == "number") and hero.MaxHealth or 100,
      traits = extractHeroTraits(hero) or {},
    })
    if pose then
      st._poseSeeded = true
      st._poseRoomInst = adj.roomInst
    end
  end
  if slot then
    st.online = Session.slotOnline(slot)
    if type(slot.connectionGeneration) == "number" and slot.connectionGeneration > (st.seatGen or 1) then
      st.seatGen = slot.connectionGeneration
    end
  end
  -- D137 W5-A (Opus Blocker N-1): detect room transitions even when adj.roomInst was
  -- updated directly, forcing a fresh authority pose seed from the new room's hero.
  if st._poseRoomInst ~= nil and st._poseRoomInst ~= adj.roomInst then
    st._poseSeeded = false
    st._roomChangedReseed = true
  end
  if hero then
    if type(hero.Health) == "number" then st.health = hero.Health end
    if type(hero.MaxHealth) == "number" then st.maxHealth = hero.MaxHealth end
    if type(game.SeatIsDown) == "function" then
      st.downed = game:SeatIsDown(seat) == true
    end
    st.alive = (hero.IsDead ~= true) and (not st.downed)
    if type(game.SeatInputBlock) == "function" then
      local blk = game:SeatInputBlock(seat)
      st.moveBlocked = blk ~= nil and (blk.stop == true or blk.move == true)
    end
    if type(hero.PhasingFlags) == "table" then
      local pf = {}
      for k, v in pairs(hero.PhasingFlags) do
        if v then pf[k] = true end
      end
      st.phasingFlags = pf
    end
    local liveTraits = extractHeroTraits(hero)
    if liveTraits then
      st.traits = liveTraits
    end
    local extTp = hero.ObjectId and WorldView.externalTeleportOf(game, hero.ObjectId) or nil
    if not st._poseSeeded and hero.ObjectId and type(game.location) == "function" then
      local hx, hy = game:location(hero.ObjectId)
      if type(hx) == "number" and type(hy) == "number" then
        local bump = st._roomChangedReseed == true
        local reb = adj:setSeatPose(seat, { x = hx, y = hy, z = 0, angle = 0 }, bump, bump and "room_change" or nil)
        st._poseSeeded = true
        st._poseRoomInst = adj.roomInst
        st._roomChangedReseed = false
        if extTp then st._lastExternalTpSeq = extTp.seq end
        if bump then anchorRebound = reb end
      end
    elseif extTp and extTp.seq ~= st._lastExternalTpSeq then
      -- Non-H2TPoseStep authority Teleport (entrance alignment / Boss teleport):
      -- update authoritative pose, bump tpEpoch, and send Lane 0 E_POSE anchor rebound.
      st._lastExternalTpSeq = extTp.seq
      anchorRebound = adj:setSeatPose(seat, { x = extTp.x, y = extTp.y, z = 0 }, true, "teleport")
      st._poseSeeded = true
      st._poseRoomInst = adj.roomInst
    end
  end
  return st, anchorRebound
end

-- D137 W7-A (Astra Blocker #1): Resolve both the authoritative room instance ID AND
-- whether a room transition is currently in flight (e.g. OnMap ran while
-- DeferredObstacleInitializationFinished == false so load.id is still nil).
local function detectCurrentRoomState(server)
  if server and server.game then
    if type(server.game.RoomMeta) == "function" then
      local okM, meta = pcall(server.game.RoomMeta, server.game)
      if okM and type(meta) == "table" then
        if type(meta.inst) == "number" and meta.inst >= 1 then
          return meta.inst, false
        end
        if meta.pendingTransition == true then
          return nil, true
        end
      end
    end
    if type(server.game.IsRoomTransitionPending) == "function" then
      local okP, pending = pcall(server.game.IsRoomTransitionPending, server.game)
      if okP and pending == true then
        return nil, true
      end
    end
  end
  return nil, false
end

-- D137 W6-A (Astra Blocker #1 & #2): Atomically transition the authority adjudicator
-- to `newRoomInst` BEFORE polling or executing any queued client events so late old-room
-- E_POSE / E_HURT packets are rejected with stale_room_inst and never overwrite the new
-- room's spawn anchor or collide with stale projectile tombstones.
function Server:applyRoomTransition(adj, newRoomInst, pendingAnchorRebounds)
  if not adj or type(newRoomInst) ~= "number" or newRoomInst < 1 or newRoomInst == adj.roomInst then
    return false
  end
  if type(adj.onRoomChange) == "function" then
    adj:onRoomChange(newRoomInst)
  else
    adj.roomInst = newRoomInst
  end
  self._activeProjKeys = {}
  for _, st in pairs(adj.seats or {}) do
    if st._poseSeeded then
      st._poseSeeded = false
      st._roomChangedReseed = true
    end
  end
  for seat in pairs(self.session and self.session.slots or {}) do
    local st, anchorRebound = syncSeatToAdjudicate(self, adj, seat)
    if pendingAnchorRebounds and anchorRebound and anchorRebound.targetPose then
      pendingAnchorRebounds[seat] = { st = st, rebound = anchorRebound }
    end
  end
  return true
end

local function buildLane1State(server, peer, view)
  local tick = view.tick or server.tick or 0
  local snap = view.rawSnap or view
  local ents = snap.ents or snap.entities or {}
  local focusX, focusY
  if peer.playerId then
    for i = 1, #ents do
      local e = ents[i]
      if e and e.c == "hero" and e.s == peer.playerId and type(e.x) == "number" and type(e.y) == "number" then
        focusX, focusY = e.x, e.y
        break
      end
    end
  end
  return {
    entities = ents,
    time = snap.time or (tick * NetBudget.SNAP_DT),
    roomInst = (snap.room and snap.room.inst) or (view.roomMeta and view.roomMeta.inst) or server.lastRoomInst,
    focusX = focusX,
    focusY = focusY,
  }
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

-- D137 §3.4: Send Per-Peer ACKed-Baseline (K=32) Lane 1 delta snapshot (<= 1146 B payload / <= 1150 B wire MTU).
-- Supports both production `sendLane1Snapshot(peer, view, now)` and legacy `sendLane1Snapshot(peer, tick, state, now)`.
function Server:sendLane1Snapshot(peer, viewOrTick, stateOrNow, maybeNow)
  if type(peer.stream.sendEncoded) ~= "function" then return false end
  local tick, state, now
  if type(viewOrTick) == "table" then
    local view = viewOrTick
    now = stateOrNow or (self.clock and self.clock())
    tick = view.tick or self.tick or 0
    state = buildLane1State(self, peer, view)
  else
    tick, state, now = viewOrTick, stateOrNow, maybeNow
  end
  peer.lane1Codec = peer.lane1Codec or BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K, {
    maxPacketBytes = LANE1_PAYLOAD_MAX_BYTES,
  })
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
  peer.lane1Codec = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K, {
    maxPacketBytes = LANE1_PAYLOAD_MAX_BYTES,
  })
  peer.ackedSnapTick = 0
  peer.needsKeyframe = true
  peer.binSyncedTick = nil
  peer.binSyncedRoomInst = nil
  peer.lastSentRoomInst = nil
  local adj = self:ensureAdjudicate()
  local joinPose, joinHealth, joinMaxHealth, joinTraits = nil, 100, 100, {}
  if self.game and type(self.game.SeatHero) == "function" then
    local hero = self.game:SeatHero(playerId)
    if type(hero) == "table" then
      if hero.ObjectId and type(self.game.location) == "function" then
        local hx, hy = self.game:location(hero.ObjectId)
        if type(hx) == "number" and type(hy) == "number" then
          joinPose = { x = hx, y = hy, z = 0, angle = 0 }
        end
      end
      if type(hero.Health) == "number" then joinHealth = hero.Health end
      if type(hero.MaxHealth) == "number" then joinMaxHealth = hero.MaxHealth end
      joinTraits = extractHeroTraits(hero) or {}
    end
  end
  local seatRec = adj:registerSeat(playerId, {
    seatGen = peer.generation,
    isRemote = true,
    pose = joinPose,
    health = joinHealth,
    maxHealth = joinMaxHealth,
    traits = joinTraits,
  })
  if joinPose and seatRec then
    seatRec._poseSeeded = true
    seatRec._poseRoomInst = adj.roomInst
  end
  if self.game and type(self.game.RestoreSeatStoredGameState) == "function" then
    pcall(self.game.RestoreSeatStoredGameState, self.game, message.name, { applyGlobal = (playerId == 1) })
  end
  local maxPlayers = Session.capacity(self.session)
  local welcomeMsg = Messages.welcome(playerId, maxPlayers ~= Session.MAX_PLAYERS and maxPlayers or nil, binVer)
  welcomeMsg.generation = peer.generation
  reply(peer, welcomeMsg, self, now)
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

local function sendReboundForPeer(server, peer, adj, st, rebound, tick, now)
  if not peer or not peer.stream or peer.stream.closing or peer.stream.closed or not rebound or not rebound.targetPose then
    return false
  end
  return server:sendLane0Event(peer, Messages.ePose(
    Messages.env(peer.playerId, (st and st.seatGen) or peer.generation or 1, adj.roomInst, rebound.tpEpoch or 0, tick, now),
    {
      x = rebound.targetPose.x or 0,
      y = rebound.targetPose.y or 0,
      z = rebound.targetPose.z or 0,
      vx = rebound.targetPose.vx or 0,
      vy = rebound.targetPose.vy or 0,
      vz = rebound.targetPose.vz or 0,
      aimAngle = rebound.targetPose.angle or 0,
      mode = rebound.targetPose.mode or "idle",
      ackSnapTick = peer.ackedSnapTick or 0,
    }
  ), now)
end

local function handleStaleEnvelope(server, peer, adj, reason, explicitRebound, tick, now)
  local isStale = (reason == "stale_room_inst" or reason == "stale_seat_gen" or reason == "stale_tp_epoch")
  local st = adj:getSeat(peer.playerId)
  local rebound = explicitRebound or (isStale and st and {
    roomInst = adj.roomInst,
    seatGen = st.seatGen,
    tpEpoch = st.tpEpoch,
    targetPose = st.pose,
    reason = reason,
  }) or nil
  if rebound and rebound.targetPose then
    sendReboundForPeer(server, peer, adj, st, rebound, tick, now)
  end
  if reason == "stale_room_inst" or reason == "stale_seat_gen" then
    peer.lastSentRoomInst = nil
    peer.needsKeyframe = true
    local staleMeta = server.lastRoomMeta or server:extractRoomMeta()
    if staleMeta then
      server:sendRoomMeta(peer, staleMeta, now)
    end
  end
end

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
  -- D137 W4-A/B1: client requests full Lane 0 snap2_sync keyframe on missing Lane 1 baseline.
  if msg.t == "snap_resync_req" then
    peer.needsKeyframe = true
    peer.binSyncedTick = nil
    peer.ackedSnapTick = 0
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
      -- D137 W5-A/W6-A/W7-A (Astra Major #8 & Blocker #1): Synchronize any pending room
      -- transition BEFORE validating seatGen & roomInst via Adjudicate so valid
      -- new-room E_ROOM_READY succeeds and stale-gen / stale-room packets never leak!
      -- While a room load is still initializing (pendingTransition == true), hold E_ROOM_READY
      -- in peer.pending so it is adjudicated once the new room resolves.
      local adj = server:ensureAdjudicate()
      local curRoomId, roomTransitionPending = detectCurrentRoomState(server)
      if curRoomId ~= nil and curRoomId ~= adj.roomInst then
        server._pendingRoomRebounds = server._pendingRoomRebounds or {}
        server:applyRoomTransition(adj, curRoomId, server._pendingRoomRebounds)
      elseif roomTransitionPending then
        local maxRequests = resolveParam(activeCfg(server), "serverMaxRequestsPerPoll", Server.MAX_REQUESTS)
        if #peer.pending < maxRequests then
          peer.pending[#peer.pending + 1] = msg
        end
        return
      end
      syncSeatToAdjudicate(server, adj, peer.playerId)
      local okEnv, envErr = adj:validateEnvelope(msg.env)
      if not okEnv then
        handleStaleEnvelope(server, peer, adj, envErr, nil, (server.tick or 0) + 1, now)
        return reject(peer, "E_ROOM_READY: " .. tostring(envErr), server, now)
      end
      if server.game and type(server.game.RoomSyncReady) == "function" then
        MpApi.authorityCall(server.game, "roomBarrier", "ready", peer.playerId, msg.env.roomInst, now)
      end
      return
    end
    if msg.t == "E_POSE" then
      if msg.env.seatGen == (peer.generation or 1) then
        if type(msg.ackSnapTick) == "number" and msg.ackSnapTick > (peer.ackedSnapTick or 0) then
          peer.ackedSnapTick = msg.ackSnapTick
        end
        local seq = msg.env and msg.env.viewTick
        if type(seq) == "number" and seq > 0 then
          peer.firstSeq = peer.firstSeq or seq
          if seq > (peer.seq or 0) then peer.seq = seq end
        end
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
  -- D137 W6-A (Astra Blocker #1 & #2): Detect & commit any authoritative room transition
  -- FIRST (before poll() and before any queued peer.pending adjudication/RouteBoundary)
  -- so late old-room E_POSE never teleports the new-room hero and cross-room projectile
  -- tombstones are atomically reset.
  local adj = self:ensureAdjudicate()
  local pendingAnchorRebounds = self._pendingRoomRebounds or {}
  self._pendingRoomRebounds = nil
  local preRoomId, roomTransitionPending = detectCurrentRoomState(self)
  if preRoomId ~= nil and preRoomId ~= adj.roomInst then
    self:applyRoomTransition(adj, preRoomId, pendingAnchorRebounds)
  end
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
  adj = self:ensureAdjudicate()
  local postRoomId, postTransitionPending = detectCurrentRoomState(self)
  if postRoomId ~= nil and postRoomId ~= adj.roomInst then
    self:applyRoomTransition(adj, postRoomId, pendingAnchorRebounds)
    roomTransitionPending = false
  elseif postRoomId ~= nil then
    roomTransitionPending = false
  elseif postTransitionPending then
    roomTransitionPending = true
  end
  local sentReboundThisStep = {}
  for _, peer in ipairs(self.peers) do
    local pending = peer.pending
    if roomTransitionPending then
      -- D137 W7-A (Astra Blocker #1): While a map transition is initializing
      -- (pendingTransition == true, room inst unresolved), pause side-effectful
      -- peer.pending inputs so old-room moves/attacks/interacts can NEVER execute
      -- against the transitioning room.
      local kept = {}
      for _, request in ipairs(pending) do
        if not ownsSeat(self, peer) then break end
        if request.t == "snap_resync_req" then
          peer.needsKeyframe = true
          peer.binSyncedTick = nil
          peer.ackedSnapTick = 0
        else
          kept[#kept + 1] = request
        end
      end
      peer.pending = kept
      pending = {}
    else
      peer.pending = {}
    end
    for _, request in ipairs(pending) do
      if not ownsSeat(self, peer) then break end
      if request.t == "E_ROOM_READY" then
        syncSeatToAdjudicate(self, adj, peer.playerId)
        local okEnv, envErr = adj:validateEnvelope(request.env)
        if not okEnv then
          handleStaleEnvelope(self, peer, adj, envErr, nil, self.tick + 1, now)
          reject(peer, "E_ROOM_READY: " .. tostring(envErr), self, now)
        elseif self.game and type(self.game.RoomSyncReady) == "function" then
          MpApi.authorityCall(self.game, "roomBarrier", "ready", peer.playerId, request.env.roomInst, now)
        end
      else
      -- D137 W5-A/W6-A (Astra Major #8): EVERY D137 boundary carrying `env` (including E_LEAVE,
      -- E_EXIT_VOTE, E_TALK, E_BOON_CHOOSE, E_CUTSCENE, E_RUN_CLEAR_CLOSE, E_HUB_*,
      -- E_SEAT_UPLINK, E_SHOP_OP, E_SPELL_CHOOSE, E_TALENT_INVEST) MUST pass envelope validation
      -- BEFORE any side-effect runs! Stale-gen E_LEAVE can NEVER close a newer connection.
      local isD137WithEnv = (Messages.D137 and Messages.D137[request.t] ~= nil and type(request.env) == "table")
      local isDirectHandled = (request.t == "E_EXIT_VOTE" or request.t == "E_TALK"
        or request.t == "E_RUN_CLEAR_CLOSE" or request.t == "E_CUTSCENE" or request.t == "E_HUB_BUY"
        or request.t == "E_HUB_GIFT" or request.t == "E_HUB_DEPART" or request.t == "E_LEAVE"
        or request.t == "E_SEAT_UPLINK")
      local envRejected = false
      if isD137WithEnv and isDirectHandled then
        syncSeatToAdjudicate(self, adj, peer.playerId)
        local okEnv, envErr = adj:validateEnvelope(request.env)
        if not okEnv then
          handleStaleEnvelope(self, peer, adj, envErr, nil, self.tick + 1, now)
          reject(peer, tostring(request.t) .. ": " .. tostring(envErr), self, now)
          envRejected = true
        end
      end
      if envRejected then
        -- Stale/invalid D137 envelope rejected without executing side-effects.
      elseif request.t == "exitVote" or request.t == "E_EXIT_VOTE" then
        local op = request.op == "propose" and "start" or request.op
        local door = request.door ~= nil and request.door or request.doorId
        local status, why = MpApi.authorityCall(self.game, "exitVote", op, peer.playerId, door, "guest")
        if status == nil then reject(peer, "exitVote " .. tostring(op) .. ": " .. tostring(why), self, now) end
      elseif request.t == "talk" or request.t == "E_TALK" then
        local k = request.k ~= nil and request.k or request.choiceIdx
        local status, why = MpApi.authorityCall(self.game, "dialogueSync", request.op, peer.playerId, k, "guest")
        if status == nil then reject(peer, "talk " .. tostring(request.op) .. ": " .. tostring(why), self, now) end
      elseif request.t == "boon" or request.t == "E_BOON_CHOOSE" then
        -- D137 W6-A (Astra Major #7): Decouple numeric E_BOON_CHOOSE.opToken (idempotency key)
        -- from stock_reward opportunity identifier "<room>/<reward>/<round>"!
        local proceed = true
        if request.t == "E_BOON_CHOOSE" then
          syncSeatToAdjudicate(self, adj, peer.playerId)
          local adjRes = adj:dispatch(peer.playerId, request, self.tick + 1)
          if not (adjRes and adjRes.accepted) then
            local reason = adjRes and adjRes.reason or "invalid_boon_choose"
            handleStaleEnvelope(self, peer, adj, reason, adjRes and adjRes.rebound or nil, self.tick + 1, now)
            reject(peer, "E_BOON_CHOOSE: " .. tostring(reason), self, now)
            proceed = false
          end
        end
        if proceed then
          local activeOffer = self.ownBoons and self.ownBoons[peer.playerId] or nil
          if not activeOffer and self.game and type(self.game.SeatBoons) == "function" then
            local okB, allBoons = pcall(self.game.SeatBoons, self.game, Session.capacity(self.session))
            if okB and type(allBoons) == "table" then
              activeOffer = allBoons[peer.playerId]
            end
          end
          local offerOp = request.op
          if offerOp == nil and type(activeOffer) == "table" then
            offerOp = activeOffer.op
          end
          local choice = request.choice
          if choice == nil then
            if type(activeOffer) == "table" and type(activeOffer.opts) == "table"
              and type(request.choiceIdx) == "number" and type(activeOffer.opts[request.choiceIdx]) == "table" then
              choice = activeOffer.opts[request.choiceIdx].n or request.choiceIdx
            else
              choice = request.choiceIdx
            end
          end
          local instance, why
          if request.t == "E_BOON_CHOOSE" and request.reroll == true then
            -- D137 W7-A (Astra Major #4): NEVER fall through into boonChoice/choose when reroll==true!
            if self.game and type(self.game.RerollBoon) == "function" then
              instance, why = self.game:RerollBoon(peer.playerId, offerOp)
            else
              instance, why = nil, "reroll_unavailable"
            end
          else
            instance, why = MpApi.authorityCall(self.game, "boonChoice", "choose", peer.playerId, choice, offerOp)
          end
          if not instance then
            if request.t == "E_BOON_CHOOSE" and type(adj.rollbackBoonChoose) == "function" then
              adj:rollbackBoonChoose(peer.playerId, request.env.seatGen, request.env.roomInst, request.opToken)
            end
            local label = (request.t == "E_BOON_CHOOSE" and request.reroll == true) and "reroll" or tostring(choice)
            reject(peer, "boon " .. label .. ": " .. tostring(why), self, now)
          end
        end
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
      elseif request.t == "snap_resync_req" then
        peer.needsKeyframe = true
        peer.binSyncedTick = nil
        peer.ackedSnapTick = 0
      elseif SEAT_UPLINK[request.t] or request.t == "E_SEAT_UPLINK" then
        local status, why = MpApi.authorityCall(self.game, "seatUplink", "message", peer.playerId, request)
        if status == nil then reject(peer, request.t .. ": " .. tostring(why), self, now) end
      elseif Messages.D137 and Messages.D137[request.t] ~= nil then
        -- D137 W4-B1/W5-A/W6-A (Astra #3/#5/#7/#8): ALWAYS validate seatGen, roomInst, tpEpoch
        -- & opId/opToken dedup in Adjudicate FIRST; invoke Game:RouteBoundary side-effects ONLY IF
        -- accepted, and roll back confirm-op dedup tokens if execution fails so failed ops never
        -- permanently poison their opToken!
        syncSeatToAdjudicate(self, adj, peer.playerId)
        local adjRes = adj:dispatch(peer.playerId, request, self.tick + 1)
        if adjRes and adjRes.accepted then
          local routeOk, routeErr = true, nil
          if self.game and type(self.game.RouteBoundary) == "function" then
            routeOk, routeErr = self.game:RouteBoundary(peer.playerId, request, adjRes)
          end
          if not routeOk then
            if request.t == "E_SHOP_OP" and type(adj.rollbackShopOp) == "function" then
              adj:rollbackShopOp(peer.playerId, request.env.seatGen, request.env.roomInst, request.opToken)
            elseif request.t == "E_SPELL_CHOOSE" and type(adj.rollbackSpellChoose) == "function" then
              adj:rollbackSpellChoose(peer.playerId, request.env.seatGen, request.env.roomInst, request.opToken)
            elseif request.t == "E_TALENT_INVEST" and type(adj.rollbackTalentInvest) == "function" then
              adj:rollbackTalentInvest(peer.playerId, request.env.seatGen, request.env.roomInst, request.opToken)
            elseif request.t == "E_HUB_CLAIM" and type(adj.rollbackHubClaim) == "function" then
              adj:rollbackHubClaim(peer.playerId, request.env.seatGen, request.env.roomInst, request.opToken)
            end
            reject(peer, tostring(request.t) .. ": " .. tostring(routeErr), self, now)
          elseif request.t == "E_POSE" and self.game and request.env and type(request.env.viewTick) == "number" and request.env.viewTick > 0 then
            self.game.inputSequences = self.game.inputSequences or {}
            self.game.inputSequences[peer.playerId] = (self.game.inputSequences[peer.playerId] or 0) + 1
            self:mapInput(peer.playerId, request.env.viewTick, peer.conn)
          end
        else
          local reason = adjRes and adjRes.reason or nil
          handleStaleEnvelope(self, peer, adj, reason, adjRes and adjRes.rebound or nil, self.tick + 1, now)
          if reason == "stale_room_inst" or reason == "stale_seat_gen" or reason == "stale_tp_epoch" then
            local stNow = adj:getSeat(peer.playerId)
            if stNow then
              sentReboundThisStep[peer.playerId] = ("%d:%d"):format(adj.roomInst, stNow.tpEpoch or 0)
            end
          end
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
    self:applyRoomTransition(adj, actors.room.id, pendingAnchorRebounds)
  end
  for seat in pairs(self.session.slots or {}) do
    local st, anchorRebound = syncSeatToAdjudicate(self, adj, seat)
    if anchorRebound and anchorRebound.targetPose then
      pendingAnchorRebounds[seat] = { st = st, rebound = anchorRebound }
    end
  end
  for _, peer in ipairs(self.peers) do
    if peer.playerId and type(peer.rttP99Ms) == "number" then
      adj:setSeatLatency(peer.playerId, peer.rttP99Ms, peer.jitterSigmaMs or 0)
    end
  end
  adj:recordEnemySnapshot(self.tick, actors.enemies)
  updateRoomSync(self, actors.room and actors.room.id, actors.heroes)
  -- actors: this step's authority projection (heroes, enemies, room) for the
  -- authority window and test probes; only snap2/ev2/room/lane1 go on the wire.
  local result = { actors = actors, commands = {}, view = self:viewFrames(actors) }
  -- D137 W4-B1 (Astra #2 / Opus F-3): register live hostile projectiles/traps from
  -- the world snapshot, evaluate silence/latency handovers, and step P_p^auth.
  self:stepAdjudicateThreats(adj, actors, result.view)
  adj:gcExpired(self.tick)
  local roomMeta = self:extractRoomMeta(actors, result.view and result.view.roomMeta)
  if roomMeta then
    self.lastRoomMeta = roomMeta
    -- D137 Bug 2 root-cause fix: unconditionally broadcast standalone Lane 0 `room`
    -- metadata (with flipped, encounterName, encounterSpawns, challengeEncounterName)
    -- whenever a peer has not yet received this room instance (no dead opt-in gate!).
    self:broadcastRoomMeta(roomMeta, now)
  end
  for _, peer in ipairs(self.peers) do
    -- D137 W5-A/W6-A (Opus Blocker N-1 / Astra Blocker #1): send Lane 0 E_POSE anchor
    -- rebound after room change or authority external Teleport so the client's predictor
    -- adopts the new room pose & tpEpoch (avoiding duplicate send if already sent this tick).
    local anchor = peer.playerId and ownsSeat(self, peer) and pendingAnchorRebounds[peer.playerId] or nil
    if anchor and not peer.stream.closing and not peer.stream.closed then
      local key = ("%d:%d"):format(adj.roomInst, anchor.rebound.tpEpoch or 0)
      if sentReboundThisStep[peer.playerId] ~= key then
        sendReboundForPeer(self, peer, adj, anchor.st, anchor.rebound, self.tick, now)
      end
    end
    -- D075: the messages the game has for this seat's guest (talkLocal, seatAck).
    local out = ownsSeat(self, peer) and not peer.stream.closing
      and type(self.game.TakeSeatMessages) == "function" and self.game:TakeSeatMessages(peer.playerId)
    for _, msg in ipairs(out or {}) do sendMsg(self, peer, msg, now) end
    if not peer.stream.closing and (peer.watch or ownsSeat(self, peer)) then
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

function Server:stepAdjudicateThreats(adj, actors, view)
  if not adj then return {} end
  local heroKeys = {}
  local rawSnap = type(view) == "table" and view.rawSnap or nil
  for _, e in ipairs(rawSnap and rawSnap.ents or {}) do
    if e and e.c == "hero" and e.k ~= nil then
      heroKeys[e.k] = true
    end
  end
  for _, h in ipairs(type(actors) == "table" and actors.heroes or {}) do
    if h and h.id ~= nil then heroKeys[h.id] = true end
  end

  local activeProjs = {}
  local threats = {}
  local function registerHostile(spec, isTrap)
    if type(spec) ~= "table" then return end
    local rawKey = spec.projKey or spec.id or spec.pid or spec.key or spec.k
    if rawKey == nil then return end
    -- D137 W5-A (Astra Blocker #2): normalize "<inst>:p<seq>" wire keys to canonical u32 seq
    -- so tombstones and legal E_HURT.projKey (u32) share the exact same key space, while
    -- preserving wireKey & nativeObjectId for engine ExpireProjectiles!
    local projKey = Adjudicate.normalizeProjKey(rawKey)
    if projKey == nil then return end
    local wireKey = spec.wireKey or (type(spec.k) == "string" and spec.k or (type(rawKey) == "string" and rawKey or nil))
    local nativeObjectId = spec.nativeObjectId
      or (self.game and WorldView.resolveNativeProjectileId(self.game, projKey))
      or (self.game and wireKey and WorldView.resolveNativeProjectileId(self.game, wireKey))
      or nil
    local owner = spec.sourceKey or spec.ownerKey or spec.o or 0
    if heroKeys[owner] then return end
    local numericOwner = owner
    if type(owner) == "string" then
      numericOwner = tonumber(owner:match(":(%d+)$")) or owner
    end
    activeProjs[projKey] = true
    local tomb = adj.projTrapTombstones[projKey]
    if tomb and tomb.roomInst ~= nil and tomb.roomInst ~= adj.roomInst then
      -- Stale tombstone from a prior room instance: discard and recreate for current room.
      adj.projTrapTombstones[projKey] = nil
      tomb = nil
    end
    if not tomb then
      local weaponName = spec.weaponName or spec.name or spec.n or (isTrap and "RoomTrap" or "EnemyProjectile")
      local dmg = tonumber(spec.damage)
      if (dmg == nil or dmg ~= dmg or dmg < 0) and type(adj.resolveEnemyAttackDamage) == "function" then
        dmg = adj:resolveEnemyAttackDamage(numericOwner, weaponName, wireKey or projKey)
      end
      if type(dmg) ~= "number" or dmg ~= dmg or dmg < 0 then
        dmg = 10
      end
      tomb = adj:registerProjectileOrTrap({
        projKey = projKey,
        roomInst = adj.roomInst,
        wireKey = wireKey,
        nativeObjectId = nativeObjectId,
        sourceKey = numericOwner,
        sourceActionSeq = spec.sourceActionSeq,
        kind = isTrap and "trap" or (spec.kind == "trap" and "trap" or "proj"),
        weaponName = weaponName,
        damage = dmg,
        spawnTick = spec.spawnTick or spec.t0 or self.tick,
        expireTick = spec.expireTick,
        nonPiercing = spec.nonPiercing ~= false,
      })
    else
      if tomb.wireKey == nil and wireKey ~= nil then tomb.wireKey = wireKey end
      if tomb.nativeObjectId == nil and nativeObjectId ~= nil then tomb.nativeObjectId = nativeObjectId end
    end
    if not tomb.destroyed then
      threats[#threats + 1] = {
        sourceKey = tomb.sourceKey,
        sourceActionSeq = tomb.sourceActionSeq,
        projKey = projKey,
        weaponName = tomb.weaponName,
        damage = tomb.damage,
        x = spec.x,
        y = spec.y,
        radius = spec.radius or 48.0,
        reachable = spec.reachable ~= false,
      }
    end
  end

  if type(actors) == "table" then
    for _, proj in ipairs(actors.projectiles or {}) do
      registerHostile(proj, false)
    end
    for _, trap in ipairs(actors.traps or {}) do
      registerHostile(trap, true)
    end
    for _, th in ipairs(actors.threats or {}) do
      if type(th) == "table" then
        if th.projKey ~= nil then
          registerHostile(th, th.kind == "trap")
        else
          threats[#threats + 1] = th
        end
      end
    end
  end
  for _, e in ipairs(rawSnap and rawSnap.ents or {}) do
    if e and e.c == "proj" then
      local normKey = Adjudicate.normalizeProjKey(e.id or e.pid or e.k)
      if normKey ~= nil and not activeProjs[normKey] then
        registerHostile(e, false)
      end
    end
  end

  -- Expire projectiles/traps that disappeared this tick (starts W_exist = 500ms tombstone grace).
  for prevKey in pairs(self._activeProjKeys or {}) do
    if not activeProjs[prevKey] then
      adj:expireProjectileOrTrap(prevKey, self.tick)
    end
  end
  self._activeProjKeys = activeProjs

  local seatIds = {}
  for seat in pairs(adj.seats or {}) do seatIds[#seatIds + 1] = seat end
  table.sort(seatIds)
  for i = 1, #seatIds do
    adj:evaluateHandover(seatIds[i], self.tick)
  end
  return adj:stepAuthPredictor(self.tick, threats)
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

-- D137 M-02/M-03: Extract real room Flipped, Encounter.Name, Encounter.Spawns, and
-- ChallengeEncounter.Name from a single consistent room snapshot (never mixing
-- name/inst from room A with flipped/encounter* from room B during transitions!).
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
  local name, inst
  local matchedGameMeta = nil
  if type(aRoom) == "table" and type(aRoom.name) == "string" and aRoom.name ~= "" then
    name = aRoom.name
    inst = aRoom.id or self.lastRoomInst
    -- Only supplement from gameMeta when it describes the exact same room snapshot.
    if gameMeta and gameMeta.name == name and (gameMeta.inst == nil or inst == nil or gameMeta.inst == inst) then
      matchedGameMeta = gameMeta
      if inst == nil and type(gameMeta.inst) == "number" then inst = gameMeta.inst end
    end
  elseif gameMeta and type(gameMeta.name) == "string" and gameMeta.name ~= "" then
    name = gameMeta.name
    inst = gameMeta.inst or self.lastRoomInst
    matchedGameMeta = gameMeta
  end
  if type(name) ~= "string" or name == "" or type(inst) ~= "number" or inst < 1 then
    return nil
  end
  local flipped = false
  if aRoom and type(aRoom.flipped) == "boolean" then
    flipped = aRoom.flipped
  elseif matchedGameMeta and type(matchedGameMeta.flipped) == "boolean" then
    flipped = matchedGameMeta.flipped
  end
  local encName = (aRoom and aRoom.encounterName)
    or (aRoom and type(aRoom.encounter) == "table" and aRoom.encounter.name)
    or (matchedGameMeta and matchedGameMeta.encounterName)
    or name
  local challengeEncName = (aRoom and aRoom.challengeEncounterName)
    or (matchedGameMeta and matchedGameMeta.challengeEncounterName)
    or nil
  if not Messages.validResourceName(challengeEncName) then
    challengeEncName = nil
  end
  local spawns = {}
  local rawSpawns = (aRoom and aRoom.encounterSpawns) or (matchedGameMeta and matchedGameMeta.encounterSpawns)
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
    challengeEncounterName = challengeEncName,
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

local function deepEqualMeta(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do
    if not deepEqualMeta(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function extractSyncMeta(snap)
  local roster = {}
  local ents = type(snap.ents) == "table" and snap.ents or {}
  for i = 1, #ents do
    local e = ents[i]
    if type(e) == "table" and e.k ~= nil then
      roster[e.k] = tostring(e.c or "") .. ":" .. tostring(e.s or "") .. ":" .. tostring(e.n or "")
    end
  end
  return {
    room = snap.room,
    hud = snap.hud,
    names = snap.names,
    app = snap.app,
    roster = roster,
  }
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
    if SUPPORTS_CHALLENGE_ENC and snap.room.challengeEncounterName == nil and Messages.validResourceName(roomMeta.challengeEncounterName) then
      snap.room.challengeEncounterName = roomMeta.challengeEncounterName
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
  local curMeta = extractSyncMeta(snap)
  if not self._lastSyncMeta or not deepEqualMeta(self._lastSyncMeta, curMeta) then
    self._lastSyncMeta = curMeta
    self.binMetaVersion = (self.binMetaVersion or 0) + 1
  end
  local binMetaVersion = self.binMetaVersion or 1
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
    rawSnap = snap,
    snap = snapParts, snapEncoded = snapEncoded,
    events = events, eventEncoded = eventEncoded,
    binSnap = binSnap, binIsKf = binIsKf, binBaseTick = binBaseTick,
    binHasNewStr = binHasNewStr, binSnapStrCount = binSnapStrCount, binEvents = binEvents,
    binMetaVersion = binMetaVersion,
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

local function hasPendingOwnUpdate(server, peer)
  if peer.watch or not peer.playerId then return false end
  local seat = peer.playerId
  local record = server.ownConfigs and server.ownConfigs[seat]
  if record and (not peer.cfgSent or peer.cfgSent.v ~= record.v) then return true end
  local walRecord = server.ownWallets and server.ownWallets[seat]
  if walRecord and (not peer.walSent or peer.walSent.v ~= walRecord.v) then return true end
  -- D137 W5-A (Astra Major #6): detect BOTH boon/grant appearance AND clearing (non-nil -> nil)!
  local boonRecord = server.ownBoons and server.ownBoons[seat]
  local curBoonOp = boonRecord and boonRecord.op or nil
  if curBoonOp ~= peer._lastOwnBoonOp then return true end
  local grantRecord = server.ownGrants and server.ownGrants[seat]
  local curGrantSeq = grantRecord and grantRecord.seq or nil
  if curGrantSeq ~= peer._lastOwnGrantSeq then return true end
  return false
end

function Server:sendView(peer, view, now)
  if not view or peer.view ~= Messages.VIEW then return end
  now = now or (self.clock and self.clock())
  local canEncoded = type(peer.stream.sendEncoded) == "function"
  if peer.bin == BinWire.VERSION and view.binSnap and canEncoded then
    local curRoomInst = (view.roomMeta and view.roomMeta.inst)
      or (view.rawSnap and view.rawSnap.room and view.rawSnap.room.inst)
      or nil
    local isRoomChange = curRoomInst ~= nil and peer.binSyncedRoomInst ~= curRoomInst
    -- Reliable Lane 0 `snap2_sync` keyframe for first join, reconnect, room change,
    -- explicit `snap_resync_req`, new string dictionary entries, non-Lane-1 metadata
    -- changes (room/hud/names/app/entity roster), or per-seat `own` updates.
    -- Regular steady-state ticks ALWAYS use Per-Peer ACKed-Baseline Lane 1 (`TAG_LANE1`, <= 1150 B)!
    local isSyncFrame = (peer.binSyncedTick == nil)
      or (peer.needsKeyframe == true)
      or isRoomChange
      or (view.binIsKf == true)
      or (view.binHasNewStr == true)
      or (peer.binSyncedMetaVer ~= view.binMetaVersion)
      or hasPendingOwnUpdate(self, peer)

    if isSyncFrame then
      local baseBytes
      if view.binIsKf then
        baseBytes = view.binSnap
      else
        if not view.binKeyframe then
          view.binKeyframe = BinWire.encodeCurrentKeyframe(self.binEnc, view.binSnapStrCount)
        end
        baseBytes = view.binKeyframe
      end
      local wireBytes = ownPartBin(self, peer, baseBytes)
      if type(peer.stream.dropQueuedLatest) == "function" then
        -- Evict stale Lane 1 deltas so they can never flush after this newer Lane 0 keyframe.
        peer.stream:dropQueuedLatest("lane1_snap", view.tick)
        peer.stream:dropQueuedLatest("snap2", view.tick)
      end
      if sendEncodedMsg(self, peer, "snap2_sync", wireBytes, view.tick, now, "snap2", { lane = NetBudget.LANE_EVENT }) then
        peer.binSyncedTick = view.tick
        peer.binSyncedRoomInst = curRoomInst
        peer.binSyncedMetaVer = view.binMetaVersion
        peer.needsKeyframe = false
        peer.binLastReplaced = peer.stream.replaced or 0
        local boonRecord = peer.playerId and self.ownBoons and self.ownBoons[peer.playerId]
        peer._lastOwnBoonOp = boonRecord and boonRecord.op or nil
        local grantRecord = peer.playerId and self.ownGrants and self.ownGrants[peer.playerId]
        peer._lastOwnGrantSeq = grantRecord and grantRecord.seq or nil
        -- D137 W5-A (Opus Major N-4): seed this Lane 0 sync frame into peer.lane1Codec's K=32
        -- baseline ring so the peer's ACK resolves directly to a compact Lane 1 delta.
        if type(BinWire.seedBaseline) == "function" then
          peer.lane1Codec = peer.lane1Codec or BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K, {
            maxPacketBytes = LANE1_PAYLOAD_MAX_BYTES,
          })
          BinWire.seedBaseline(peer.lane1Codec, view.tick, buildLane1State(self, peer, view))
        end
      end
    else
      -- D137 W4-B1 (Astra #1/#6 & Opus F-1): real Per-Peer ACKed-Baseline Lane 1
      -- delta snapshot (<= 1146 B payload / <= 1150 B wire MTU, ZERO allowOversize!).
      self:sendLane1Snapshot(peer, view, now)
    end
    for _, item in ipairs(view.binEvents or {}) do
      sendEncodedMsg(self, peer, "ev2", item.bytes, item.tick, now, "ev2", { lane = NetBudget.LANE_EVENT })
    end
    return
  end
  -- Legacy non-binary multi-part Codec snapshots ride reliable Lane 0 with latest-wins
  -- coalescing (legacyLatest omits explicitLane -> Lane 0 + supersedePrimary, ZERO allowOversize!).
  -- Enqueue reliable ev2 events BEFORE legacy snap2 so events strictly precede state on wire flush.
  for index, part in ipairs(view.events or {}) do
    local enc = view.eventEncoded and view.eventEncoded[index]
    if canEncoded and enc then
      sendEncodedMsg(self, peer, part.t, enc, part.tick, now, nil, { lane = NetBudget.LANE_EVENT })
    else
      sendMsg(self, peer, part, now, { lane = NetBudget.LANE_EVENT })
    end
  end
  for index, part in ipairs(view.snap or {}) do
    local baseEnc = view.snapEncoded and view.snapEncoded[index]
    local enc = canEncoded and baseEnc and (index == 1 and ownPartEncoded(self, peer, part, baseEnc) or baseEnc) or nil
    if enc then
      sendEncodedMsg(self, peer, part.t, enc, part.tick, now, nil, { legacyLatest = true })
    else
      sendMsg(self, peer, index == 1 and ownPart(self, peer, part) or part, now, { legacyLatest = true })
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
    if okPeers and peers then
      local okEnc, enc = pcall(Codec.encode, peers)
      local peerLane = (okEnc and type(enc) == "string" and #enc <= LANE1_PAYLOAD_MAX_BYTES)
        and NetBudget.LANE_SNAPSHOT or NetBudget.LANE_EVENT
      sendMsg(self, peer, peers, now, { lane = peerLane })
    end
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
