local Connection = import("client/connection.lua")
local MpApi = import("multiplayer/mp_api.lua")
local NetBudget = import("protocol/net_budget.lua")
local Phi = import("input/phi.lua")
local Predictor = import("client/predictor.lua")
local SjsonLoader = import("core/sjson_loader.lua")
local View = import("client/view.lua")
local Own = import("client/own_seat.lua")
local ClosureFile = import("client/closure_file.lua")
local PartyVoiceRelay = import("client/party_voice_relay.lua")
local AgentBridge = import("client/agent_bridge.lua")

local Play = {}
Play.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the live play client
Play.__index = Play

local function nativeData(ctxData)
  if type(ctxData) == "table" then return ctxData end
  if type(rom) == "table" and type(rom.data) == "table" then return rom.data end
  return nil
end

local function isPauseMenuOpen(ctxData)
  local data = nativeData(ctxData)
  if type(data) ~= "table" or type(data.h2t_is_pause_menu_open) ~= "function" then
    return false
  end
  local ok, open = pcall(data.h2t_is_pause_menu_open)
  return ok and open == true
end

local function finite(v)
  return type(v) == "number" and v == v and math.abs(v) < math.huge
end

local PRIMARY_TO_SPECIAL = {
  WeaponStaffSwing = "WeaponStaffBall",
  WeaponDagger = "WeaponDaggerThrow",
  WeaponTorch = "WeaponTorchSpecial",
  WeaponAxe = "WeaponAxeBlock2",
  WeaponLob = "WeaponLobSpecial",
  WeaponSuit = "WeaponSuitCharged",
}

local function resolveGameGlobals(game, explicitG)
  if type(explicitG) == "table" then return explicitG end
  if type(game) == "table" and type(game.g) == "table" then return game.g end
  return nil
end

local function makeStockCollisionProbe(isLocBlockedFn)
  return function(px, py)
    local ok, blocked = pcall(isLocBlockedFn, { Location = { X = px, Y = py }, CheckUnits = false })
    return ok and blocked == true
  end
end

local function extractHeroLoadout(view, seat, extraLoadout)
  local cfg = {}
  local primary = nil
  local ownCfg = type(view) == "table" and type(view.ownConfig) == "table" and view.ownConfig.cfg or nil
  if type(ownCfg) == "table" and type(ownCfg.w) == "string" and ownCfg.w ~= "" then
    primary = ownCfg.w
  end
  local snaps = type(view) == "table" and view.snaps or nil
  local newest = type(snaps) == "table" and snaps[#snaps] or nil
  if not primary and newest and type(newest.hud) == "table" and seat then
    local hud = newest.hud[seat]
    if type(hud) == "table" and type(hud.wpn) == "string" and hud.wpn ~= "" then
      primary = hud.wpn
    end
  end
  if not primary and type(extraLoadout) == "table" and type(extraLoadout.weaponName) == "string" and extraLoadout.weaponName ~= "" then
    primary = extraLoadout.weaponName
  end
  if primary then
    cfg.weaponName = primary
    if PRIMARY_TO_SPECIAL[primary] then
      cfg.specialWeapon = PRIMARY_TO_SPECIAL[primary]
    end
  end
  if type(extraLoadout) == "table" then
    if type(extraLoadout.specialWeapon) == "string" and extraLoadout.specialWeapon ~= "" then
      cfg.specialWeapon = extraLoadout.specialWeapon
    end
    if type(extraLoadout.castWeapon) == "string" and extraLoadout.castWeapon ~= "" then
      cfg.castWeapon = extraLoadout.castWeapon
    end
    if type(extraLoadout.hexWeapon) == "string" and extraLoadout.hexWeapon ~= "" then
      cfg.hexWeapon = extraLoadout.hexWeapon
    end
    if type(extraLoadout.aspectName) == "string" and extraLoadout.aspectName ~= "" then
      cfg.aspectName = extraLoadout.aspectName
    end
    if finite(extraLoadout.speedMultiplier) and extraLoadout.speedMultiplier > 0 then
      cfg.speedMultiplier = extraLoadout.speedMultiplier
    end
    if finite(extraLoadout.sprintMultiplier) and extraLoadout.sprintMultiplier > 0 then
      cfg.sprintMultiplier = extraLoadout.sprintMultiplier
    end
    if finite(extraLoadout.blinkRangeMultiplier) and extraLoadout.blinkRangeMultiplier > 0 then
      cfg.blinkRangeMultiplier = extraLoadout.blinkRangeMultiplier
    end
  end
  if type(ownCfg) == "table" then
    if finite(ownCfg.speedMul) and ownCfg.speedMul > 0 then
      cfg.speedMultiplier = ownCfg.speedMul
    end
    if finite(ownCfg.sprintMul) and ownCfg.sprintMul > 0 then
      cfg.sprintMultiplier = ownCfg.sprintMul
    end
    if finite(ownCfg.blinkRangeMul) and ownCfg.blinkRangeMul > 0 then
      cfg.blinkRangeMultiplier = ownCfg.blinkRangeMul
    end
  end
  return cfg
end

local function validU32(v)
  return type(v) == "number" and v == v and v >= 0 and v <= 4294967295 and v % 1 == 0
end

local function parseProjWireKeyU32(wireKey)
  if type(wireKey) ~= "string" then return nil end
  local n = tonumber(wireKey:match(":p(%d+)$"))
  if validU32(n) then return math.floor(n) end
  return nil
end

local function extractCanonicalProjKey(ent, puppet)
  if type(ent) == "table" then
    if validU32(ent.pid) then return math.floor(ent.pid) end
    if validU32(ent.id) then return math.floor(ent.id) end
    local fromEntK = parseProjWireKeyU32(ent.k)
    if fromEntK ~= nil then return fromEntK end
  end
  if type(puppet) == "table" then
    if validU32(puppet.pid) then return math.floor(puppet.pid) end
    local fromPuppetK = parseProjWireKeyU32(puppet.k)
    if fromPuppetK ~= nil then return fromPuppetK end
  end
  return nil
end

local function parseWireKeyNumericId(wireKey)
  if type(wireKey) == "number" and wireKey >= 0 then return math.floor(wireKey) end
  if type(wireKey) == "string" then
    local n = tonumber(wireKey:match(":(%d+)$")) or tonumber(wireKey:match("(%d+)$"))
    if n and n >= 0 then return math.floor(n) end
  end
  return nil
end

local function resolveNewestSnap(view)
  local snaps = type(view) == "table" and view.snaps or nil
  return type(snaps) == "table" and snaps[#snaps] or nil
end

local function lookupEntityByLocalId(view, localId)
  if type(view) ~= "table" or type(localId) ~= "number" then return nil, nil end
  local puppets = view.puppets
  local p = type(puppets) == "table" and type(puppets.byId) == "table" and puppets.byId[localId] or nil
  local newest = resolveNewestSnap(view)
  local ent = nil
  if p and newest then
    if type(newest.byKey) == "table" and p.k ~= nil then
      ent = newest.byKey[p.k]
    end
    if not ent and type(newest.ents) == "table" then
      for i = 1, #newest.ents do
        if newest.ents[i].k == p.k then ent = newest.ents[i]; break end
      end
    end
  elseif newest and type(newest.ents) == "table" then
    for i = 1, #newest.ents do
      if newest.ents[i].id == localId then ent = newest.ents[i]; break end
    end
  end
  return ent, p
end

function Play.new(socket, config, report, steamOpts)
  -- The guest view: snap2/ev2 presented with puppets (client/view.lua) and
  -- the own seat's prediction (client/own_seat.lua).
  steamOpts = type(steamOpts) == "table" and steamOpts or {}
  local view = View.new()
  -- Unified adaptive jitter buffer driven by NetBudget.computeTargetBufferMs:
  --   T_buf(sigma_j) = clamp(Ts + 3 * sigma_j, Ts, T_BUF_MAX_MS) — zero LAN/WAN/localhost branching.
  view.adaptiveBuffer = true
  view.netBudget = NetBudget
  local rxCfg = config and config.partyVoiceRxPath or nil
  local txCfg = config and config.partyVoiceTxPath or nil
  local partyVoice = PartyVoiceRelay.new({ rxPath = rxCfg, txPath = txCfg })
  view.partyVoice = partyVoice
  local play = setmetatable({ socket = socket, config = config, retryAt = 0,
    connection = "connecting", sentSeq = 0, report = report,
    view = view, own = Own.new(config),
    partyVoice = partyVoice, _voiceRxCfg = rxCfg, _voiceTxCfg = txCfg,
    isBlocked = type(steamOpts.isBlocked) == "function" and steamOpts.isBlocked or nil,
    readGamepad = type(steamOpts.readGamepad) == "function" and steamOpts.readGamepad or nil,
    _enemyActionSeqs = {},
    steamApi = steamOpts.api, steamLobby = steamOpts.lobby, steamTarget = nil }, Play)
  -- D136 B1 + X-1: one shared client MpApi gateway for GUI, AI (AgentBridge), and CLI.
  play.mpApi = MpApi.newClientGateway(function()
    return play.client, play.client ~= nil and (play.connection == "joined" or play.client.playerId ~= nil)
  end, view.fallbacks)
  view.mpApi = play.mpApi
  if play.steamLobby and not play.steamLobby.onJoinHost then
    play.steamLobby.onJoinHost = function(hostSteamId64, virtualPort, lobbyId)
      play:joinSteamHost(hostSteamId64, virtualPort, lobbyId)
    end
  end
  play:ensureAgentBridge()
  play:syncLivePause(false)
  return play
end

function Play:syncLivePause(enabled, ctxData)
  local isPlayRole = not (self.config and self.config.role ~= nil and self.config.role ~= "play")
  local want = (enabled == true) and isPlayRole
  local data = nativeData(ctxData)
  if type(data) ~= "table" or type(data.h2t_set_live_pause) ~= "function" then
    self._livePauseEnabled = nil
    return false
  end
  if self._livePauseEnabled ~= want then
    pcall(data.h2t_set_live_pause, want)
    self._livePauseEnabled = want
  end
  return true
end

-- D108: switch this play client to connect to a Steam host over SDR (triggered
-- by SteamLobby on GameLobbyJoinRequested_t / +connect_lobby or explicit join).
function Play:joinSteamHost(hostSteamId64, virtualPort, lobbyId)
  if self.client then
    self.client:close()
    self.client = nil
  end
  self.seat = nil
  self.left = nil
  self.steamTarget = {
    hostSteamId64 = hostSteamId64,
    virtualPort = type(virtualPort) == "number" and virtualPort or (self.config and self.config.steamVirtualPort) or 0,
    lobbyId = lobbyId,
  }
  self.connection = "connecting"
  self.retryAt = 0
  self:syncLivePause(false)
  if self.report then
    self.report(("steam_join_host host=%s vport=%d lobby=%s"):format(
      tostring(hostSteamId64), self.steamTarget.virtualPort, tostring(lobbyId or "none")))
  end
  return true
end

function Play:isAiLocked()
  return AgentBridge.resolveDir(self.config) ~= nil
end

function Play:ensureAgentBridge()
  if not self:isAiLocked() then
    self.agentBridge = nil
    self._agentBridgeDir = nil
    return nil
  end
  local dir = AgentBridge.resolveDir(self.config)
  if dir ~= self._agentBridgeDir then
    self._agentBridgeDir = dir
    if dir then
      local br, err = AgentBridge.new({ dir = dir, config = self.config })
      self.agentBridge = br
      if not br and err and self.report then
        self.report("agent_bridge_disabled=" .. tostring(err))
      end
    else
      self.agentBridge = nil
    end
  end
  return self.agentBridge
end

function Play:updateNetworkMetrics(rttMs, jitterSigmaMs)
  if not self.view then return NetBudget.computeTargetBufferMs(rttMs, jitterSigmaMs) end
  if type(rttMs) == "number" and rttMs == rttMs and rttMs >= 0 then
    self.view.rttMs = rttMs
  end
  if type(jitterSigmaMs) == "number" and jitterSigmaMs == jitterSigmaMs and jitterSigmaMs >= 0 then
    self.view.jitter = jitterSigmaMs / 1000
  end
  return View.targetBufferMs(self.view, rttMs, jitterSigmaMs)
end

function Play:targetBufferMs()
  if not self.view then return NetBudget.T_BUF_MIN_MS end
  return View.targetBufferMs(self.view)
end

function Play:resolvedName()
  local fallback = self.config and self.config.playerName or "Player"
  if self.steamLobby and type(self.steamLobby.identityName) == "function" then
    return self.steamLobby:identityName(fallback)
  end
  return fallback
end

function Play:setHeroLoadout(loadout)
  if type(loadout) == "table" then
    self.heroLoadout = loadout
    if self.predictor and type(self.predictor.syncHeroConfig) == "function" then
      self.predictor:syncHeroConfig(extractHeroLoadout(self.view, self.seat, loadout))
    end
    return true
  end
  return false
end

function Play:setCollisionProbe(isBlockedFn)
  if type(isBlockedFn) == "function" then
    self.isBlocked = isBlockedFn
    self._probeSource = nil
  end
  if self.predictor and type(self.predictor.setCollisionProbe) == "function" then
    self.predictor:setCollisionProbe(self.isBlocked)
  end
  return true
end

function Play:ensurePredictor(game, explicitG)
  self.phiAdapter = self.phiAdapter or Phi.newAdapter()
  local g = resolveGameGlobals(game, explicitG)
  local probeFn, probeSource = nil, nil
  if type(self.isBlocked) == "function" then
    probeFn, probeSource = self.isBlocked, self.isBlocked
  elseif type(game) == "table" and type(game.isBlocked) == "function" then
    probeFn, probeSource = game.isBlocked, game.isBlocked
  elseif type(g) == "table" and type(g.IsLocationBlocked) == "function" then
    probeFn, probeSource = makeStockCollisionProbe(g.IsLocationBlocked), g.IsLocationBlocked
  elseif type(game) == "table" and type(game.IsLocationBlocked) == "function" then
    probeFn, probeSource = makeStockCollisionProbe(game.IsLocationBlocked), game.IsLocationBlocked
  end

  if not self.predictor then
    local hx, hy, hAngle = 0, 0, 0
    if type(game) == "table" and type(game.LocalHeroLocation) == "function" then
      local okL, lx, ly = pcall(game.LocalHeroLocation, game)
      if okL and finite(lx) and finite(ly) then hx, hy = lx, ly end
    elseif type(game) == "table" and type(game.HeroId) == "function" and type(game.location) == "function" then
      local okId, id = pcall(game.HeroId, game)
      if okId and id then
        local okL, lx, ly = pcall(game.location, game, id)
        if okL and finite(lx) and finite(ly) then hx, hy = lx, ly end
      end
    end
    if type(game) == "table" and type(game.LocalHeroFacing) == "function" then
      local okA, ang = pcall(game.LocalHeroFacing, game)
      if okA and finite(ang) then hAngle = ang % 360 end
    end
    local sjson = nil
    if type(game) == "table" and type(game.ContentRoot) == "function" then
      local okR, root = pcall(game.ContentRoot, game)
      if okR and type(root) == "string" and root ~= "" then
        local okS, loader = pcall(SjsonLoader.loadFromContentRoot, root)
        if okS and type(loader) == "table" then sjson = loader end
      end
    end
    self.predictor = Predictor.new({
      seat = self.seat or 1,
      seatGen = self.seatGeneration or 1,
      x = hx,
      y = hy,
      angle = hAngle,
      isBlocked = probeFn,
      sjson = sjson,
    })
    self._probeSource = probeSource
  else
    if self.seat and self.predictor.seat ~= self.seat then
      self.predictor.seat = self.seat
    end
    if probeFn and (self.predictor.isBlocked == nil or self._probeSource ~= probeSource) then
      self.predictor:setCollisionProbe(probeFn)
      self._probeSource = probeSource
    end
  end

  local extraLoadout = self.heroLoadout
  if type(game) == "table" and type(game.HeroLoadout) == "function" then
    local okL, resL = pcall(game.HeroLoadout, game)
    if okL and type(resL) == "table" then extraLoadout = resL end
  end
  local loadout = extractHeroLoadout(self.view, self.seat, extraLoadout)
  if type(self.predictor.syncHeroConfig) == "function" then
    self.predictor:syncHeroConfig(loadout)
  end
  if self.client then self.client.predictor = self.predictor end
  if self.own then self.own.predictor = self.predictor end
  return self.predictor
end

function Play:resetConnectionPredictorState()
  self._syncedClient = nil
  self._syncedSeatGen = nil
  self._syncedRoomInst = nil
  self._anchoredRoomInst = nil
  self._lastAppliedRebound = nil
  self._enemyActionSeqs = {}
  if self.predictor and type(self.predictor.clearPendingEvents) == "function" then
    self.predictor:clearPendingEvents()
  end
end

function Play:syncPredictorContext(game, polledItems, explicitG)
  local pred = self:ensurePredictor(game, explicitG)
  if not pred then return nil end

  -- 1. Extract welcome.generation and authority E_POSE rebounds from polled items.
  local reboundMsg = nil
  for _, item in ipairs(polledItems or {}) do
    local msg = type(item) == "table" and item.msg or nil
    if type(msg) == "table" then
      if msg.t == "welcome" and type(msg.generation) == "number" and msg.generation >= 1 then
        self.seatGeneration = math.floor(msg.generation)
        if self.client and self.client.seatGeneration == nil then
          self.client.seatGeneration = self.seatGeneration
        end
      elseif msg.t == "E_POSE" then
        reboundMsg = msg
      end
    end
  end

  local clientGen = nil
  if self.client then
    if type(self.client.seatGeneration) == "number" and self.client.seatGeneration >= 1 then
      clientGen = math.floor(self.client.seatGeneration)
    elseif type(self.client.generation) == "number" and self.client.generation >= 1 then
      clientGen = math.floor(self.client.generation)
    end
  end
  if clientGen then
    self.seatGeneration = clientGen
  end
  local desiredGen = self.seatGeneration or pred.seatGen or 1

  -- 2. Determine latest authoritative roomInst from snap2.room and view.roomMeta.
  local newestSnap = resolveNewestSnap(self.view)
  local snapInst = newestSnap and type(newestSnap.room) == "table" and type(newestSnap.room.inst) == "number"
    and math.floor(newestSnap.room.inst) or nil
  local metaInst = self.view and type(self.view.roomMeta) == "table" and type(self.view.roomMeta.inst) == "number"
    and math.floor(self.view.roomMeta.inst) or nil
  local desiredInst = nil
  if snapInst and metaInst then
    desiredInst = math.max(snapInst, metaInst)
  else
    desiredInst = snapInst or metaInst
  end

  -- 3. New connection / welcome generation change: update seatGen + tpEpoch=0 and purge old-gen queue.
  local isNewClient = self.client ~= nil and self._syncedClient ~= self.client
  local genChanged = desiredGen ~= self._syncedSeatGen or desiredGen ~= pred.seatGen
  if isNewClient or genChanged then
    self._syncedClient = self.client
    self._syncedSeatGen = desiredGen
    pred:setRoomContext(desiredInst or pred.roomInst, desiredGen, 0)
    self._syncedRoomInst = pred.roomInst
    pred:clearPendingEvents()
    self._anchoredRoomInst = nil
    self._lastAppliedRebound = nil
    self._enemyActionSeqs = {}
    self._weaponCadence = nil
    if self.agentBridge then
      self.agentBridge.segments = nil
      self.agentBridge.releasePending = nil
    end
    if self.own then
      self.own.scriptedNavGoal = nil
      self.own.scriptedNavActiveSeq = nil
      self.own.scriptedMove = nil
      self.own.scriptedFires = nil
    end
    if self.view and type(self.view.lastRebound) == "table" then
      local rEnv = self.view.lastRebound.env
      if type(rEnv) ~= "table" or (type(rEnv.seatGen) == "number" and rEnv.seatGen < desiredGen) then
        self.view.lastRebound = nil
        self.view.lastReboundPred = nil
      end
    end
  elseif desiredInst and desiredInst >= pred.roomInst and (desiredInst ~= pred.roomInst or desiredInst ~= self._syncedRoomInst) then
    -- 4. Room switch: advance roomInst, purge old-room pending events, require fresh hero pose anchor.
    pred:setRoomContext(desiredInst, desiredGen, nil)
    self._syncedRoomInst = pred.roomInst
    self._anchoredRoomInst = nil
    self._enemyActionSeqs = {}
    self._weaponCadence = nil
    if self.agentBridge then
      self.agentBridge.segments = nil
      self.agentBridge.releasePending = nil
    end
    if self.own then
      self.own.scriptedNavGoal = nil
      self.own.scriptedNavActiveSeq = nil
      self.own.scriptedMove = nil
      self.own.scriptedFires = nil
    end
  end

  -- 5. Sync tick watermark, authority viewTick, enemy targets, and anchor own-hero pose for the current roomInst.
  -- D137 W5-B (Astra Major #5): NEVER anchor a new room's predictor from an older room's newestSnap!
  -- Only snapshots whose room.inst strictly matches pred.roomInst may anchor pose or sync room targets.
  if newestSnap then
    if type(newestSnap.tick) == "number" then
      pred:setAckSnapTick(newestSnap.tick)
      local authViewTick = (self.view and type(self.view.renderTick) == "number" and self.view.renderTick >= 0)
        and math.floor(self.view.renderTick) or math.floor(newestSnap.tick)
      if authViewTick >= 0 then
        pred.viewTick = authViewTick
      end
    end
    local snapMatchesRoom = (snapInst ~= nil and snapInst == pred.roomInst)
    if snapMatchesRoom and type(newestSnap.ents) == "table" then
      pred:syncTargets(newestSnap.ents)
      if self._anchoredRoomInst ~= pred.roomInst and pred._reboundedRoomInst ~= pred.roomInst and self.seat then
        for i = 1, #newestSnap.ents do
          local ent = newestSnap.ents[i]
          if ent.c == "hero" and ent.s == self.seat and finite(ent.x) and finite(ent.y) then
            pred:anchorPose(ent.x, ent.y, finite(ent.a) and ent.a or nil)
            self._anchoredRoomInst = pred.roomInst
            break
          end
        end
      end
    end
  end

  -- 6. Apply authority E_POSE rebound immediately (position, roomInst, seatGen, tpEpoch).
  if not reboundMsg and self.view and type(self.view.lastRebound) == "table"
    and self.view.lastRebound ~= self._lastAppliedRebound then
    reboundMsg = self.view.lastRebound
  end
  if type(reboundMsg) == "table" and reboundMsg ~= self._lastAppliedRebound then
    local env = type(reboundMsg.env) == "table" and reboundMsg.env or nil
    self._lastAppliedRebound = reboundMsg
    local alreadyReconciled = self.view ~= nil
      and self.view.lastRebound == reboundMsg
      and self.view.lastReboundPred == pred
    local applied = alreadyReconciled or pred:reconcileTeleport(reboundMsg, env and env.tpEpoch)
    if applied then
      if env and type(env.seatGen) == "number" and env.seatGen >= pred.seatGen then
        self.seatGeneration = math.floor(env.seatGen)
        self._syncedSeatGen = self.seatGeneration
      end
      self._syncedRoomInst = pred.roomInst
      self._anchoredRoomInst = pred.roomInst
      if self.own then
        self.own.pendingReboundPose = { x = pred.x, y = pred.y, roomInst = pred.roomInst }
      end
    end
  end

  return pred
end

-- Client-side bilateral combat producer: local weapon/projectile hit on an enemy puppet -> Lane 0 E_HIT.
function Play:onLocalHit(spec, triggerArgs)
  if type(spec) ~= "table" and type(triggerArgs) == "table" then
    spec = triggerArgs
  elseif type(spec) == "table" and type(triggerArgs) == "table" then
    local merged = {}
    for k, v in pairs(triggerArgs) do merged[k] = v end
    for k, v in pairs(spec) do merged[k] = v end
    spec = merged
  end
  if type(spec) ~= "table" then return nil, "invalid_hit_spec" end
  local pred = self:ensurePredictor()
  if not pred then return nil, "no_predictor" end

  local localTargetId = spec.targetId or spec.victimId or spec.VictimId
    or (type(spec.Victim) == "table" and spec.Victim.ObjectId)
    or spec.triggeredById or spec.TriggeredById or spec.CollideeId
  local ent, puppet = nil, nil
  if type(localTargetId) == "number" then
    ent, puppet = lookupEntityByLocalId(self.view, localTargetId)
  end

  local targetKey = spec.targetKey
  if type(targetKey) ~= "number" or targetKey < 0 then
    if ent and type(ent.id) == "number" and ent.id >= 0 then
      targetKey = math.floor(ent.id)
    elseif puppet and puppet.k ~= nil then
      targetKey = parseWireKeyNumericId(puppet.k)
    elseif type(spec.targetWireKey) == "string" then
      local newest = resolveNewestSnap(self.view)
      local byK = newest and type(newest.byKey) == "table" and newest.byKey[spec.targetWireKey] or nil
      targetKey = (byK and type(byK.id) == "number" and math.floor(byK.id)) or parseWireKeyNumericId(spec.targetWireKey)
    elseif type(localTargetId) == "number" and localTargetId >= 0 then
      targetKey = math.floor(localTargetId)
    end
  end

  local targetPos = spec.targetPos
  if type(targetPos) ~= "table" or not finite(targetPos.x) or not finite(targetPos.y) then
    if ent and finite(ent.x) and finite(ent.y) then
      targetPos = { x = ent.x, y = ent.y }
    elseif puppet and finite(puppet.x) and finite(puppet.y) then
      targetPos = { x = puppet.x, y = puppet.y }
    elseif finite(spec.LocationX) and finite(spec.LocationY) then
      targetPos = { x = spec.LocationX, y = spec.LocationY }
    end
  end

  local msg, laneOrErr = pred:reportHit({
    attackId = spec.attackId,
    hitSeq = spec.hitSeq,
    targetKey = targetKey,
    targetPos = targetPos,
    weaponName = spec.weaponName or spec.SourceWeapon or spec.WeaponName,
    sourceProjectile = spec.sourceProjectile or spec.SourceProjectile,
    projectileId = spec.projectileId or spec.ProjectileId,
    projectileVolley = spec.projectileVolley or spec.ProjectileVolley or 0,
    distanceSquared = spec.distanceSquared or spec.DistanceSquared,
    chargeMul = spec.chargeMul,
    effectArgs = spec.effectArgs,
  })
  if not msg then return nil, laneOrErr end
  pred:queueEvent(msg)
  return msg, laneOrErr
end

-- D137 W8-A (Astra Major #2): Bind a locally spawned hero projectile ID (from
-- OnProjectileCreation / fire callback) to its originating predicted fire actionId.
function Play:onLocalProjectileCreate(spec, triggerArgs)
  if type(spec) ~= "table" and type(triggerArgs) == "table" then
    spec = triggerArgs
  elseif type(spec) == "table" and type(triggerArgs) == "table" then
    local merged = {}
    for k, v in pairs(triggerArgs) do merged[k] = v end
    for k, v in pairs(spec) do merged[k] = v end
    spec = merged
  end
  if type(spec) ~= "table" then return nil end
  local pid = spec.projectileId or spec.ProjectileId
  if pid == nil then return nil end
  local pred = self:ensurePredictor()
  if not pred or type(pred.bindProjectileAction) ~= "function" then return nil end
  return pred:bindProjectileAction(pid, {
    attackId = spec.attackId or spec.actionId,
    weaponName = spec.weaponName or spec.SourceWeapon or spec.WeaponName,
    sourceProjectile = spec.sourceProjectile or spec.SourceProjectile or spec.Name,
  })
end

-- Client-side bilateral combat producer: enemy attack / projectile hit on local hero -> Lane 0 E_HURT.
function Play:onLocalHurt(spec, triggerArgs)
  if type(spec) ~= "table" and type(triggerArgs) == "table" then
    spec = triggerArgs
  elseif type(spec) == "table" and type(triggerArgs) == "table" then
    local merged = {}
    for k, v in pairs(triggerArgs) do merged[k] = v end
    for k, v in pairs(spec) do merged[k] = v end
    spec = merged
  end
  if type(spec) ~= "table" then return nil, "invalid_hurt_spec" end
  local pred = self:ensurePredictor()
  if not pred then return nil, "no_predictor" end

  local newest = resolveNewestSnap(self.view)
  local localSourceId = spec.sourceId or spec.AttackerId or spec.SourceId
  local localProjId = spec.projectileId or spec.ProjectileId
  local srcEnt, srcPuppet = nil, nil
  if type(localSourceId) == "number" then
    srcEnt, srcPuppet = lookupEntityByLocalId(self.view, localSourceId)
  end
  local projEnt, projPuppet = nil, nil
  if type(localProjId) == "number" then
    projEnt, projPuppet = lookupEntityByLocalId(self.view, localProjId)
  elseif type(spec.projWireKey) == "string" and newest and type(newest.byKey) == "table" then
    projEnt = newest.byKey[spec.projWireKey]
  end

  -- D137 W5-B (Astra Blocker #2): unify canonical u32 projectile network ID:
  --   spec.projKey -> ent.pid -> ent.id -> tonumber(k:match(":p(%d+)$")).
  -- NEVER forge an authoritative projKey from a local client puppet ObjectId!
  local isProjHurt = (spec.projKey ~= nil)
    or (type(localProjId) == "number")
    or (type(spec.projWireKey) == "string")
    or (projEnt ~= nil)
    or (projPuppet ~= nil and projPuppet.c == "proj")
    or (srcEnt ~= nil and srcEnt.c == "proj")
    or (srcPuppet ~= nil and srcPuppet.c == "proj")

  local projKey = nil
  if validU32(spec.projKey) then
    projKey = math.floor(spec.projKey)
  elseif projEnt ~= nil or projPuppet ~= nil then
    projKey = extractCanonicalProjKey(projEnt, projPuppet)
    if not srcEnt and projEnt and projEnt.o and newest and type(newest.byKey) == "table" and newest.byKey[projEnt.o] then
      srcEnt = newest.byKey[projEnt.o]
    end
  elseif (srcEnt ~= nil and srcEnt.c == "proj") or (srcPuppet ~= nil and srcPuppet.c == "proj") then
    projKey = extractCanonicalProjKey(srcEnt, srcPuppet)
    if srcEnt and srcEnt.o and newest and type(newest.byKey) == "table" and newest.byKey[srcEnt.o] then
      srcEnt = newest.byKey[srcEnt.o]
    end
  elseif type(spec.projWireKey) == "string" then
    projKey = parseProjWireKeyU32(spec.projWireKey)
  end

  if isProjHurt and projKey == nil then
    return nil, "unresolved_proj_key"
  end

  local sourceKey = nil
  if validU32(spec.sourceKey) then
    sourceKey = math.floor(spec.sourceKey)
  elseif srcEnt and validU32(srcEnt.id) then
    sourceKey = math.floor(srcEnt.id)
  elseif srcEnt and type(srcEnt.k) == "string" then
    sourceKey = parseWireKeyNumericId(srcEnt.k)
  elseif srcPuppet and srcPuppet.k ~= nil then
    sourceKey = parseWireKeyNumericId(srcPuppet.k)
  elseif projEnt and type(projEnt.o) == "string" then
    sourceKey = parseWireKeyNumericId(projEnt.o)
  elseif validU32(localSourceId) and not isProjHurt then
    sourceKey = math.floor(localSourceId)
  elseif validU32(projKey) then
    sourceKey = math.floor(projKey)
  end

  local weaponName = spec.weaponName or spec.SourceWeapon or spec.SourceProjectile
    or (projEnt and projEnt.n) or (srcEnt and srcEnt.act and srcEnt.act.w) or "EnemyWeapon"

  local sourceActionSeq = spec.sourceActionSeq or spec.SourceActionSeq
  if type(sourceActionSeq) ~= "number" or sourceActionSeq < 0 then
    self._enemyActionSeqs = self._enemyActionSeqs or {}
    local actT0 = (projEnt and projEnt.t0) or (srcEnt and srcEnt.act and srcEnt.act.t0) or (newest and newest.tick) or 0
    local seqBucketKey = tostring(sourceKey or 0)
    local bucket = self._enemyActionSeqs[seqBucketKey]
    if type(bucket) ~= "table" then
      bucket = { seq = 0, lastStamp = nil }
      self._enemyActionSeqs[seqBucketKey] = bucket
    end
    local stamp = tostring(weaponName) .. "@" .. tostring(actT0)
    if bucket.lastStamp ~= stamp then
      bucket.seq = bucket.seq + 1
      bucket.lastStamp = stamp
    end
    sourceActionSeq = bucket.seq
  end

  local msg, laneOrErr = pred:reportHurt({
    hurtId = spec.hurtId,
    producer = spec.producer or "client",
    sourceKey = sourceKey,
    sourceActionSeq = sourceActionSeq,
    projKey = projKey,
    subHitIdx = spec.subHitIdx or spec.SubHitIdx or 0,
    weaponName = weaponName,
    ignoreInvuln = spec.ignoreInvuln == true,
  })
  if not msg then return nil, laneOrErr end
  pred:queueEvent(msg)
  return msg, laneOrErr
end

-- Per-draw-frame low-latency socket drain (called on frames between fixed-step
-- input sends so arriving snap2/ev2 are presented immediately without waiting
-- up to 33ms for the next input step).
function Play:pollIncoming()
  if not self.client or not self.client.playerId then return end
  local items, failure = self.client:poll()
  for _, item in ipairs(items or {}) do
    if item.kind == "error" then self.reason = item.msg.reason end
  end
  if not failure and self.client and self.client.playerId then
    self:syncPredictorContext(nil, items)
  end
  if failure then
    local now = self.socket and self.socket.gettime and self.socket.gettime() or os.clock()
    self:syncLivePause(false)
    if self.client then self.client:close() end
    self.client, self.seat = nil, nil
    self:resetConnectionPredictorState()
    self.connection, self.retryAt, self.sentSeq = "retrying", now + 1, 0
    if self.left then self.connection, self.retryAt = "left", math.huge end
    if failure ~= "closed" or not self.reason then self.reason = failure end
  end
end

-- Enforces retail Hades II weapon cadence, Cooldown, ClipRegenInterval, DisableAttack frame
-- locks, live C++ CanAttack / GetWeaponDataValue / GetLuaWeaponSpeedMultiplier, and SwapOnFire
-- 1-2-3 combo progression before Predictor emits E_ATK_FIRE / Own calls FireWeaponFromUnit.
function Play:gateWeaponActions(intent, now, game, isScripted)
  if type(intent) ~= "table" or type(intent.actions) ~= "table" or #intent.actions == 0 then
    return intent
  end
  local pred = self.predictor
  if not pred then return intent end
  local sjson = pred.sjson
  self._weaponCadence = self._weaponCadence or {
    readyAt = {},
    hardDisableUntil = 0,
    disableUntil = 0,
    lastDisableWeapon = nil,
    comboBaseWeapon = nil,
    comboNextWeapon = nil,
    comboExpireAt = 0,
  }
  local st = self._weaponCadence
  local basePrimary = pred.weaponName or "WeaponStaffSwing"

  local function resolveSlotWeapon(slot, explicitWpn)
    if type(explicitWpn) == "string" and explicitWpn ~= "" then return explicitWpn end
    if slot == "special" then return pred.specialWeapon or "WeaponStaffBall" end
    if slot == "cast" then return pred.castWeapon or "WeaponCast" end
    if slot == "hex" then return pred.hexWeapon or "WeaponSpellLaser" end
    return basePrimary
  end

  local kept = {}
  local changed = false
  for i = 1, #intent.actions do
    local act = intent.actions[i]
    local kind = type(act) == "table" and act.kind or nil
    if kind == "attack_fire" or kind == "dash" then
      local wpn
      local isPrimaryComboRoot = false
      if kind == "dash" then
        wpn = "WeaponBlink"
      else
        local reqWpn = resolveSlotWeapon(act.slot, act.weaponName)
        if reqWpn == basePrimary and (act.slot == nil or act.slot == "primary") then
          isPrimaryComboRoot = true
          if st.comboNextWeapon and st.comboBaseWeapon == basePrimary and now <= (st.comboExpireAt or 0) then
            wpn = st.comboNextWeapon
          else
            st.comboNextWeapon = nil
            wpn = basePrimary
          end
        else
          wpn = reqWpn
        end
      end

      local pol = (sjson and type(sjson.getWeaponCadencePolicy) == "function")
        and sjson:getWeaponCadencePolicy(wpn)
        or {
          chargeSec = 0.08, cooldownSec = 0.25, clipRegenSec = 0.0,
          hardDisableSec = 0.10, cancelableDisableSec = 0.20,
          swapOnFire = nil, controlWindowSec = 0.0,
          canCancelDisables = (wpn == "WeaponBlink"), canCancelOwnDisables = true,
          ignoreOwnerAttackDisabled = (wpn == "WeaponCast"),
        }
      local live = (type(game) == "table" and type(game.QueryHeroWeaponCadence) == "function")
        and game:QueryHeroWeaponCadence(wpn) or nil
      local speedMul = (live and type(live.speedMul) == "number" and live.speedMul > 0) and live.speedMul or 1.0
      local chargeSec = (live and type(live.chargeSec) == "number") and live.chargeSec or (pol.chargeSec or 0)
      local cooldownSec = (live and type(live.cooldownSec) == "number") and live.cooldownSec or (pol.cooldownSec or 0)
      local clipRegenSec = (live and type(live.clipRegenSec) == "number") and live.clipRegenSec or (pol.clipRegenSec or 0)
      local swapOnFire = pol.swapOnFire
      if live and live.swapOnFire ~= nil then
        swapOnFire = live.swapOnFire or nil
      end
      local controlWindowSec = (live and type(live.controlWindowSec) == "number") and live.controlWindowSec
        or (pol.controlWindowSec or (swapOnFire and 0.45 or 0))
      local hardDisSec = pol.hardDisableSec or 0
      local cycleDisSec = math.max(hardDisSec, pol.cancelableDisableSec or 0)

      local allowed = true
      if isScripted then
        local readyAt = st.readyAt[wpn] or 0
        if now < readyAt then
          allowed = false
        end
      end
      if allowed then
        local engineAttackBlocked = (live and live.canAttack == false)
        local timerAttackBlocked = isScripted and (now < (st.disableUntil or 0))
        if engineAttackBlocked or timerAttackBlocked then
          if pol.ignoreOwnerAttackDisabled == true then
            allowed = true
          elseif pol.canCancelDisables == true
            and now >= (st.hardDisableUntil or 0)
            and not (pol.canCancelOwnDisables == false and st.lastDisableWeapon == wpn) then
            allowed = true
          else
            allowed = false
          end
        end
      end

      if allowed then
        local effCharge = chargeSec * speedMul
        local effHard = (chargeSec + hardDisSec) * speedMul
        local effDis = (chargeSec + cycleDisSec) * speedMul
        local weaponLock = (wpn == "WeaponBlink")
          and math.max(clipRegenSec, cooldownSec, 0.25)
          or (( effCharge ) + math.max(cooldownSec, clipRegenSec, cycleDisSec * speedMul))
        st.readyAt[wpn] = now + weaponLock
        if wpn == "WeaponBlink" then
          -- Retail ForceReleaseAllOnFire / CanCancelDisables: dash cancels active attack locks & combo chain
          st.hardDisableUntil = 0
          st.disableUntil = 0
          st.lastDisableWeapon = "WeaponBlink"
          st.comboNextWeapon = nil
        else
          if not pol.ignoreOwnerAttackDisabled then
            st.hardDisableUntil = math.max(st.hardDisableUntil or 0, now + effHard)
            st.disableUntil = math.max(st.disableUntil or 0, now + effDis)
            st.lastDisableWeapon = wpn
          end
          if isPrimaryComboRoot then
            st.comboBaseWeapon = basePrimary
            st.comboNextWeapon = swapOnFire
            st.comboExpireAt = swapOnFire and (now + effDis + math.max(0.25, controlWindowSec)) or 0
          end
        end
        if kind == "attack_fire" and act.weaponName ~= wpn then
          local copyAct = {}
          for k, v in pairs(act) do copyAct[k] = v end
          copyAct.weaponName = wpn
          kept[#kept + 1] = copyAct
          changed = true
        else
          kept[#kept + 1] = act
        end
      else
        changed = true
      end
    else
      kept[#kept + 1] = act
    end
  end

  if not changed then
    return intent
  end
  local out = {}
  for k, v in pairs(intent) do out[k] = v end
  out.actions = kept
  return out
end

function Play:step(game, menuOpen)
  local now = self.socket and self.socket.gettime and self.socket.gettime() or os.clock()
  if self.steamLobby and type(self.steamLobby.poll) == "function" then
    self.steamLobby:poll()
  end
  if now < self.retryAt then return end
  local failure
  if not self.client then
    self.reason = nil
    local steamJoining = self.steamLobby and (self.steamLobby.state == "joining" or self.steamLobby.waitingHostData)
    local wantSteam = self.steamTarget ~= nil or (self.config and self.config.transport == "steam")
    if steamJoining or (wantSteam and not self.steamTarget and not (self.config and type(self.config.steamHostId) == "string" and self.config.steamHostId ~= "")) then
      self.connection = "connecting"
      self:syncLivePause(false)
      return
    end
    if wantSteam then
      local hostId = (self.steamTarget and self.steamTarget.hostSteamId64) or self.config.steamHostId
      local vport = (self.steamTarget and self.steamTarget.virtualPort) or self.config.steamVirtualPort or 0
      local api = self.steamApi or (self.steamLobby and self.steamLobby:apiTable())
      self.client, failure = Connection.connectSteam(api, hostId, vport,
        self:resolvedName(), self.view, self.config.connectSeconds, self.socket and self.socket.gettime or os.clock)
    else
      self.client, failure = Connection.connect(self.socket, self.config.playerPort,
        self:resolvedName(), self.config.serverAddress, true, self.view, self.config.connectSeconds)
    end
    -- D079 guard: the welcome ends the connect; a server that never sends one fails after welcomeSeconds.
    local welcome = self.config.welcomeSeconds
    if type(welcome) ~= "number" or welcome ~= welcome or welcome <= 0 then welcome = 20 end
    self.connection, self.welcomeBy = "connecting", now + welcome
    self.connects = (self.connects or 0) + 1
    -- Audit B #4: seq numbers restart with the new connection; the own seat
    -- reconciles from this connection's first ack on.
    Own.reconnect(self.own)
  end
  if self.client then
    -- D114/D128: attach client partyVoice ring/file relay (reconfigure only when paths change).
    local rxCfg = self.config and self.config.partyVoiceRxPath or nil
    local txCfg = self.config and self.config.partyVoiceTxPath or nil
    if not self.partyVoice then
      self.partyVoice = PartyVoiceRelay.new({ rxPath = rxCfg, txPath = txCfg })
      self._voiceRxCfg, self._voiceTxCfg = rxCfg, txCfg
    elseif rxCfg ~= self._voiceRxCfg or txCfg ~= self._voiceTxCfg then
      self.partyVoice:configurePaths(rxCfg, txCfg)
      self._voiceRxCfg, self._voiceTxCfg = rxCfg, txCfg
    end
    self.client.partyVoice = self.partyVoice
    if self.view then self.view.partyVoice = self.partyVoice end
    -- D080: every step of a joined connection sends at least one upstream
    -- frame (Client:keepStream below), whatever this step does otherwise.
    local mark = self.client:streamMark()
    local items, inputError
    items, failure = self.client:poll()
    for _, item in ipairs(items or {}) do
      if item.kind == "error" then self.reason = item.msg.reason end
    end
    -- D088: the closure the authority sent on leave (before a close drops the client).
    self:closureStep(now)
    if not failure and self.client.playerId then
      if not self.seat and self.report then
        self.report(("joined name=%s seat=%d"):format(self.config.playerName, self.client.playerId))
      end
      self.connection, self.seat = "joined", self.client.playerId
      self:syncLivePause(true)
      -- D137 v0.2.0: Unified source-symmetric Layer-1 Phi -> Layer-2a Predictor pipeline.
      self:syncPredictorContext(game, items)
      if self.view and type(self.view.pendingForces) == "table" and #self.view.pendingForces > 0 then
        local forces = self.view.pendingForces
        self.view.pendingForces = {}
        for _, forceMsg in ipairs(forces) do
          self.predictor:applyHeroForce(forceMsg)
        end
      end
      local dt = NetBudget.SIM_DT
      if type(self._lastStepAt) == "number" and now > self._lastStepAt then
        dt = math.min(0.1, math.max(1 / 120, now - self._lastStepAt))
      end
      self._lastStepAt = now
      local intent, unavailable
      local own = self.own
      local aiLocked = self:isAiLocked()
      local effectiveMenuOpen = (not aiLocked) and (menuOpen == true or isPauseMenuOpen()) or false
      if aiLocked then self:ensureAgentBridge() end
      -- Priority 1: test package CLI script sample (D029, Play.scriptSample), else
      -- external pure-player AgentBridge (D135) when agentBridgeDir is configured,
      -- else local controls strictly via Layer-1 Phi (Game:SampleIntent).
      local scripted = own and self.scriptSample and self:scriptSample(now, effectiveMenuOpen)
      if aiLocked and not scripted then
        local bridge = self.agentBridge
        if bridge then
          bridge:pollInput(now)
          scripted = bridge:sample(now)
        end
        if not scripted then
          scripted = Phi.empty()
        end
      end
      local pausePadSilenced = own and (own.pausePadDriving == true or (own.pauseNeutralUntil ~= nil and now < own.pauseNeutralUntil))
      if scripted then
        intent = Phi.validateIntent(scripted) and scripted or Phi.empty()
      elseif pausePadSilenced or aiLocked or effectiveMenuOpen then
        intent = Phi.empty()
      elseif type(game) == "table" and type(game.SampleIntent) == "function" then
        local sampleOpts = {
          primaryWeapon = self.predictor and self.predictor.weaponName or nil,
          specialWeapon = self.predictor and self.predictor.specialWeapon or nil,
          castWeapon = self.predictor and self.predictor.castWeapon or nil,
          hexWeapon = self.predictor and self.predictor.hexWeapon or nil,
          gamepad = self.gamepadState,
          readGamepad = self.readGamepad or (type(game.ReadGamepadState) == "function" and function() return game:ReadGamepadState() end or nil),
        }
        local readOk, read, why = pcall(game.SampleIntent, game, self.phiAdapter, sampleOpts)
        if readOk then
          intent = (type(read) == "table" and Phi.validateIntent(read)) and read or Phi.empty()
          unavailable = why
        else
          inputError = read
          intent = Phi.empty()
        end
      else
        intent = Phi.empty()
      end
      if unavailable then self.reason = unavailable end
      intent = self:gateWeaponActions(intent, now, game, scripted ~= nil)
      local stepOpts = nil
      local latestSnap = resolveNewestSnap(self.view)
      if latestSnap and type(latestSnap.tick) == "number" then
        local authViewTick = (self.view and type(self.view.renderTick) == "number" and self.view.renderTick >= 0)
          and math.floor(self.view.renderTick) or math.floor(latestSnap.tick)
        if authViewTick >= 0 then
          stepOpts = { viewTick = authViewTick, ackSnapTick = math.floor(latestSnap.tick) }
        end
      end
      -- When Hades II's native engine locomotion is driving the local hero on the aligned room,
      -- anchor predictor & emitted E_POSE to Hades II's real physics-collided LocalHeroLocation
      -- rather than uncollided Lua extrapolation.
      local nativeLx, nativeLy = nil, nil
      local prevPredX = self.predictor and self.predictor.x or nil
      local prevPredY = self.predictor and self.predictor.y or nil
      if own and own.nativeLocomotion == true
        and not own.blocked and not own.pauseMoving
        and self.view and self.view.alignedInst == self.predictor.roomInst then
        if type(own.pendingReboundPose) == "table"
          and own.pendingReboundPose.roomInst == self.predictor.roomInst
          and finite(own.pendingReboundPose.x) and finite(own.pendingReboundPose.y) then
          nativeLx, nativeLy = own.pendingReboundPose.x, own.pendingReboundPose.y
          self.predictor.x, self.predictor.y = nativeLx, nativeLy
        elseif own.pendingReboundPose == nil
          and type(game) == "table" and type(game.LocalHeroLocation) == "function" then
          local lx, ly = game:LocalHeroLocation()
          if type(lx) == "number" and lx == lx and type(ly) == "number" and ly == ly then
            nativeLx, nativeLy = lx, ly
            self.predictor.x, self.predictor.y = lx, ly
          end
        end
      end
      local stepRes = self.predictor:step(intent, dt, stepOpts)
      if nativeLx ~= nil and nativeLy ~= nil then
        self.predictor.x, self.predictor.y = nativeLx, nativeLy
        if type(stepRes) == "table" and type(stepRes.pose) == "table" then
          stepRes.pose.x, stepRes.pose.y = nativeLx, nativeLy
          local activeNativeBlink = own and type(own.scriptedBlinkUntil) == "number" and now < own.scriptedBlinkUntil
          if activeNativeBlink then
            self.predictor.mode = "blink"
            stepRes.pose.mode = "blink"
          end
          local activeNativeMove = own and (own.scriptedNavGoal ~= nil or own.scriptedMoving == true or activeNativeBlink)
          if activeNativeMove
            and type(prevPredX) == "number" and type(prevPredY) == "number"
            and type(dt) == "number" and dt > 1e-4 then
            local nvx = (nativeLx - prevPredX) / dt
            local nvy = (nativeLy - prevPredY) / dt
            local nspd2 = nvx * nvx + nvy * nvy
            if not (nspd2 > (18 * 18) and nspd2 <= (1800 * 1800)) then
              if type(game) == "table" and type(game.LocalHeroVelocity) == "function" then
                local evx, evy, espd = game:LocalHeroVelocity()
                if type(evx) == "number" and type(evy) == "number" and type(espd) == "number"
                  and espd > 18 and espd <= 1800 then
                  nvx, nvy, nspd2 = evx, evy, espd * espd
                end
              end
              if not (nspd2 > (18 * 18) and nspd2 <= (1800 * 1800))
                and dt < 0.045
                and type(self._lastNativeVx) == "number"
                and type(self._lastNativeVy) == "number" then
                nvx, nvy = self._lastNativeVx, self._lastNativeVy
                nspd2 = nvx * nvx + nvy * nvy
              end
            end
            if nspd2 > (18 * 18) and nspd2 <= (1800 * 1800) then
              nvx = math.floor(nvx * 10000 + 0.5) / 10000
              nvy = math.floor(nvy * 10000 + 0.5) / 10000
              self._lastNativeVx, self._lastNativeVy = nvx, nvy
              self.predictor.vx, self.predictor.vy = nvx, nvy
              stepRes.pose.vx, stepRes.pose.vy = nvx, nvy
              if (not activeNativeBlink) and stepRes.pose.mode == "idle" then
                self.predictor.mode = "walk"
                stepRes.pose.mode = "walk"
              end
            end
          else
            self._lastNativeVx, self._lastNativeVy = nil, nil
          end
          local fireFaceLocked = own and own.scriptedFireFaceUntil and now < own.scriptedFireFaceUntil
            and type(own.scriptedFireFaceAngle) == "number"
          local hasExplicitAim = type(intent.aimAngle) == "number" and intent.aimAngle == intent.aimAngle
          if fireFaceLocked and (type(intent.actions) ~= "table" or #intent.actions == 0) then
            self.predictor.angle = own.scriptedFireFaceAngle
            stepRes.pose.aimAngle = own.scriptedFireFaceAngle
          elseif (type(intent.actions) ~= "table" or #intent.actions == 0)
            and not hasExplicitAim
            and type(game.LocalHeroFacing) == "function" then
            local la = game:LocalHeroFacing()
            if type(la) == "number" and la == la then
              self.predictor.angle = la
              stepRes.pose.aimAngle = la
            end
          end
          local blinkKeepUntil = own and math.max(own.scriptedBlinkUntil or 0, own.scriptedBlinkPendingUntil or 0) or 0
          if (self.predictor.dashRemainingSec or 0) > 0
            or (blinkKeepUntil > 0 and now < (blinkKeepUntil + 0.14)) then
            stepRes.pose.mode = "blink"
          end
        end
      end
      if type(game) == "table" and type(game.DrainLocalCombatEvents) == "function" then
        local okC, combatEvs = pcall(game.DrainLocalCombatEvents, game)
        if okC and type(combatEvs) == "table" then
          for i = 1, #combatEvs do
            local cev = combatEvs[i]
            if type(cev) == "table" then
              if cev.kind == "hit" then
                self:onLocalHit(cev)
              elseif cev.kind == "hurt" then
                self:onLocalHurt(cev)
              end
            end
          end
        end
      end
      local boundaryEvents = {}
      for i = 1, #(stepRes and stepRes.events or {}) do
        boundaryEvents[#boundaryEvents + 1] = stepRes.events[i]
      end
      local queuedEvents = type(self.predictor.drainPendingEvents) == "function" and self.predictor:drainPendingEvents() or {}
      for i = 1, #queuedEvents do
        boundaryEvents[#boundaryEvents + 1] = queuedEvents[i]
      end
      -- The Crossroads local mode (D068): the local stock game takes this
      -- seat's input; nothing is sent (the authority simulates no seat there).
      local hub = self.view and self.view.hub
      local awaitingRoomAnchor = self.view ~= nil
        and self._anchoredRoomInst ~= self.predictor.roomInst
        and self.view.alignedInst ~= self.predictor.roomInst
        and ((self.view.alignments or 0) > 0 or (hub and (hub.leaves or 0) > 0))
      if awaitingRoomAnchor and #boundaryEvents > 0 then
        local filtered = {}
        for i = 1, #boundaryEvents do
          local ev = boundaryEvents[i]
          if type(ev) == "table" and ev.t ~= "E_POSE" and ev.t ~= "E_AIM_TARGET" then
            filtered[#filtered + 1] = ev
          end
        end
        boundaryEvents = filtered
      end
      local ok, err = true, nil
      if not (hub and hub.mode == "local") and #boundaryEvents > 0 then
        ok, err = self.client:sendBoundaries(boundaryEvents)
      end
      if not ok then failure = err end
      self.sentSeq = self.client.seq
      local poseAckSeq = (type(stepRes) == "table" and type(stepRes.pose) == "table"
        and type(stepRes.pose.env) == "table" and type(stepRes.pose.env.viewTick) == "number"
        and stepRes.pose.env.viewTick > 0) and stepRes.pose.env.viewTick or self.client.seq
      if ok and own then self:ownSent(game, now, intent, scripted, poseAckSeq, stepRes) end
      local actionCount = type(intent.actions) == "table" and #intent.actions or 0
      if ok and self.report and actionCount ~= (self.sentActionCount or 0) then
        self.report(("sent_boundary seat=%d seq=%d events=%d actions=%d"):format(self.seat, self.sentSeq, #boundaryEvents, actionCount))
      end
      if ok then self.sentActionCount = actionCount end
      if not failure and self.partyVoice then
        self.partyVoice:pollTx(now, function(frame)
          return self.client:sendPartyVoice(frame)
        end, self.client.maxPlayers)
      end
      if not failure then
        local kept, why = self.client:keepStream(mark)
        if kept == nil and why then failure = why end
      end
      if not failure and not inputError and type(self.client.ping) == "function" then
        self.client:ping(now)
      end
      if self.view and self.client then
        local rtt = self.client.rttMs
        if type(rtt) == "number" and rtt == rtt and rtt >= 0 then
          self.view.rttMs = rtt
        end
      end
    elseif not failure and self.client.queued then
      -- D087: the authority holds this new identity until the team is at the
      -- crossroads; it seats it then (no welcome timeout while held).
      self:syncLivePause(false)
      self.connection, self.reason = "queued", "queued:" .. self.client.queued
    elseif not failure and now >= self.welcomeBy then
      failure = "welcome timeout"
    end
    if inputError and not failure then error(inputError, 0) end
  end
  if failure then
    self:syncLivePause(false)
    if self.client then self.client:close() end
    self.client, self.seat = nil, nil
    self:resetConnectionPredictorState()
    self.connection, self.retryAt, self.sentSeq = "retrying", now + 1, 0
    -- D088: after a leave the window stays away until Play:rejoin.
    if self.left then self.connection, self.retryAt = "left", math.huge end
    if failure ~= "closed" or not self.reason then self.reason = failure end
  end
end

-- D088: the player's own closure (client/closure_file.lua). After the welcome
-- the window brings its pending closure once; the authority's receipt marks the
-- file adopted. On leave the authority sends the seat's closure; it is written
-- to the file. Readback: self.closure (view-status closure line).
function Play:closureStep(now)
  local client = self.client
  if not client then return end
  local name = self.config.playerName
  local st = self.closure or { state = "none" }
  self.closure = st
  if client.playerId and not client.closureOffered then
    client.closureOffered = true
    local text, doc = ClosureFile.pending(name)
    if text then
      self.closureSerial = (self.closureSerial or 0) + 1
      local parts = client:sendClosure(text, self.closureSerial)
      st.state, st.id, st.bytes, st.digest, st.at = parts and "sent" or "send-failed", self.closureSerial, #text, doc.digest, now
    else
      st.pending = doc -- why there is nothing to bring (none, digest mismatch ...)
    end
  end
  local ack = client.closureAck
  if ack then
    client.closureAck = nil
    st.ack = ack
    if ack.result == "adopted" then
      local ok = ClosureFile.adopted(name)
      st.state = ok and "adopted" or "adopt-rename-failed"
    else
      st.state = "refused"
    end
  end
  local text = client.closureText
  if text then
    client.closureText = nil
    local written, why = ClosureFile.write(name, text)
    st.state = written and "written" or "write-failed"
    st.written, st.why, st.at = written, why, now
  end
end

-- D088: leave the session carrying this player's closure (the CLI and a
-- leave button call this). The authority answers with the closure and ends
-- the connection; the window does not reconnect until Play:rejoin.
function Play:leave()
  self:syncLivePause(false)
  if not (self.client and self.client.playerId) then return nil, "not joined" end
  local ok, why = self.client:sendLeave()
  if not ok then return nil, why end
  self.left = true
  return true
end

function Play:rejoin()
  self.left = nil
  if self.connection == "left" then self.connection, self.retryAt = "retrying", 0 end
  return true
end

function Play:ownSent(game, now, intent, scripted, ackSeq, stepRes)
  local own = self.own
  local seq = (type(ackSeq) == "number" and ackSeq > 0) and ackSeq or self.client.seq
  own.sentSeq = math.max(own.sentSeq or 0, seq)
  own.scriptedDrive = (scripted ~= nil) and true or nil
  local mx = (type(intent) == "table" and type(intent.move) == "table" and intent.move.x) or 0
  local my = (type(intent) == "table" and type(intent.move) == "table" and intent.move.y) or 0
  local hasAction = type(intent) == "table" and type(intent.actions) == "table" and #intent.actions > 0
  if scripted ~= nil then
    local dashAng = nil
    if hasAction then
      for i = 1, #intent.actions do
        local a = intent.actions[i]
        if type(a) == "table" then
          if a.kind == "dash" and not dashAng then
            dashAng = a.aimAngle or intent.aimAngle or Phi.angleFromVector(mx, my) or 0
          elseif a.kind == "interact" then
            own.scriptedInteract = true
          elseif a.kind == "gift" then
            own.scriptedGift = true
          end
        end
      end
    end
    if type(stepRes) == "table" and type(stepRes.events) == "table" then
      for i = 1, #stepRes.events do
        local ev = stepRes.events[i]
        if type(ev) == "table" and ev.t == "E_ATK_FIRE" and type(ev.weaponName) == "string" then
          local pol = (self.predictor and self.predictor.sjson
            and type(self.predictor.sjson.getWeaponMovePolicy) == "function")
            and self.predictor.sjson:getWeaponMovePolicy(ev.weaponName) or nil
          own.scriptedFires = own.scriptedFires or {}
          own.scriptedFires[#own.scriptedFires + 1] = {
            weaponName = ev.weaponName,
            aimAngle = ev.aimAngle,
            targetPoint = ev.targetPoint,
            policy = pol,
          }
          if ev.weaponName == "WeaponBlink" then
            dashAng = nil
            own.scriptedBlinkPendingUntil = math.max(own.scriptedBlinkPendingUntil or 0, now + 0.36)
          end
        end
      end
    end
    if dashAng ~= nil then
      own.scriptedBlinkPendingUntil = math.max(own.scriptedBlinkPendingUntil or 0, now + 0.36)
    end
    own.scriptedMove = {
      x = mx,
      y = my,
      aimAngle = intent and intent.aimAngle or nil,
      dashAngle = dashAng,
      sprint = type(intent) == "table" and type(intent.holds) == "table" and intent.holds.sprint == true,
    }
  else
    own.scriptedMove = nil
    own.scriptedFires = nil
  end
  local sentPose = type(stepRes) == "table" and type(stepRes.pose) == "table" and stepRes.pose or nil
  local navEngineWalk = (own.scriptedNavGoal ~= nil) and (sentPose ~= nil) and (sentPose.mode == "walk")
  local move = (mx ~= 0 or my ~= 0) or navEngineWalk
  local moving = move or hasAction
  local x, y
  if sentPose and type(sentPose.x) == "number" and sentPose.x == sentPose.x
    and type(sentPose.y) == "number" and sentPose.y == sentPose.y then
    x, y = sentPose.x, sentPose.y
  elseif game and game.LocalHeroLocation then
    x, y = game:LocalHeroLocation()
  end
  if moving then own.lastInputAt = now end
  if move and not own.wasMoving and x then
    own.segmentStarted = { at = now, seq = seq, x = x, y = y }
    own.starts[#own.starts + 1] = own.segmentStarted
  end
  own.wasMoving = move
  local angle = (sentPose and type(sentPose.aimAngle) == "number" and sentPose.aimAngle)
    or (game and game.LocalHeroFacing and game:LocalHeroFacing())
  if x then
    if sentPose then
      -- D137 E_POSE sends exact authoritative target coordinates (x, y) for `seq` immediately;
      -- seal `seq` at `(x, y)` right away so next tick's movement never shifts `rec[seq]` ahead!
      if own.pendingRecordSeq and own.pendingRecordSeq < seq then
        Own.seal(own, own.pendingRecordSeq, x, y, now, angle)
      end
      Own.record(own, seq, x, y, now, moving, angle)
      Own.seal(own, seq, x, y, now, angle)
      own.pendingRecordSeq = nil
    else
      if own.pendingRecordSeq and own.pendingRecordSeq < seq then
        Own.seal(own, own.pendingRecordSeq, x, y, now, angle)
      end
      Own.record(own, seq, x, y, now, moving, angle)
      own.pendingRecordSeq = seq
    end
  end
end

return Play
