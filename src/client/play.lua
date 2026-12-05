local Connection = import("client/connection.lua")
local MpApi = import("gameplay/mp_api.lua")
local View = import("client/view.lua")
local Own = import("client/own_seat.lua")
local Edges = import("authority/input_edges.lua")
local Actions = import("protocol/actions.lua")
local ClosureFile = import("client/closure_file.lua")
local PartyVoiceRelay = import("client/party_voice_relay.lua")
local AiCompanion = import("client/ai_companion.lua")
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

function Play.new(socket, config, report, steamOpts)
  -- The guest view: snap2/ev2 presented with puppets (client/view.lua) and
  -- the own seat's prediction (client/own_seat.lua).
  steamOpts = type(steamOpts) == "table" and steamOpts or {}
  local view = View.new()
  -- Enable RFC-3550 adaptive jitter buffer uniformly across all connections
  -- (TCP localhost, LAN, Steam SDR WAN — zero address/transport special cases).
  view.adaptiveBuffer = true
  local rxCfg = config and config.partyVoiceRxPath or nil
  local txCfg = config and config.partyVoiceTxPath or nil
  local partyVoice = PartyVoiceRelay.new({ rxPath = rxCfg, txPath = txCfg })
  view.partyVoice = partyVoice
  local play = setmetatable({ socket = socket, config = config, retryAt = 0,
    connection = "connecting", sentSeq = 0, report = report,
    view = view, own = Own.new(config),
    partyVoice = partyVoice, _voiceRxCfg = rxCfg, _voiceTxCfg = txCfg,
    aiCompanion = (config and config.aiCompanion == true) and AiCompanion.new(config) or nil,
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
  self.sentButtons = nil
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
  return self.config ~= nil and self.config.aiCompanion == true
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

function Play:resolvedName()
  local fallback = self.config and self.config.playerName or "Player"
  if self.steamLobby and type(self.steamLobby.identityName) == "function" then
    return self.steamLobby:identityName(fallback)
  end
  return fallback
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
  if failure then
    local now = self.socket and self.socket.gettime and self.socket.gettime() or os.clock()
    self:syncLivePause(false)
    if self.client then self.client:close() end
    self.client, self.seat = nil, nil
    self.sentButtons = nil
    self.connection, self.retryAt, self.sentSeq = "retrying", now + 1, 0
    if self.left then self.connection, self.retryAt = "left", math.huge end
    if failure ~= "closed" or not self.reason then self.reason = failure end
  end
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
      -- A missing local hero/control reader releases the last held sample.
      local state, unavailable
      local own = self.own
      local aiLocked = self:isAiLocked()
      local effectiveMenuOpen = (not aiLocked) and (menuOpen == true or isPauseMenuOpen()) or false
      if aiLocked then self:ensureAgentBridge() end
      -- A test package's CLI script sample (D029, Play.scriptSample), else external
      -- agy dual-brain driver (AgentBridge, D135) with seamless fallback to built-in
      -- pure-player AI companion (D134) when config.aiCompanion == true, else local controls.
      local scripted = own and self.scriptSample and self:scriptSample(now, effectiveMenuOpen)
      if aiLocked and not scripted then
        local bridge = self.agentBridge
        if bridge then
          bridge:pollInput(now)
          scripted = bridge:sample(now)
        end
        if not scripted then
          if not self.aiCompanion then
            self.aiCompanion = AiCompanion.new(self.config)
          end
          local skipModals = bridge ~= nil and bridge:isExternalActive(now)
          local aiOk, aiSample = pcall(self.aiCompanion.step, self.aiCompanion, self, now, { skipModals = skipModals })
          if aiOk and type(aiSample) == "table" then
            scripted = aiSample
          else
            scripted = { moveX = 0, moveY = 0, buttons = 0 }
            if not aiOk and self.report then
              self.report("ai_step_error=" .. tostring(aiSample))
            end
          end
        end
        if game and game.localControls then game.localControls.taps = nil end
      elseif not scripted and self.aiCompanion then
        local aiOk, aiSample = pcall(self.aiCompanion.step, self.aiCompanion, self, now)
        if aiOk and type(aiSample) == "table" then
          scripted = aiSample
        end
      end
      local pausePadSilenced = own and (own.pausePadDriving == true or (own.pauseNeutralUntil ~= nil and now < own.pauseNeutralUntil))
      if scripted then
        state = scripted
      elseif pausePadSilenced then
        -- D125: never read back our own localPad pause-tracking stick from
        -- IsControlDown and echo it upstream to the authority!
        state = { moveX = 0, moveY = 0, buttons = 0 }
        if game.localControls then game.localControls.taps = nil end
      elseif aiLocked then
        state = { moveX = 0, moveY = 0, buttons = 0 }
        if game and game.localControls then game.localControls.taps = nil end
      elseif not effectiveMenuOpen then
        -- A failing control read sends the released sample and is raised
        -- after the step's frame went out (the stream never stops on it).
        local readOk, read, why = pcall(game.ReadLocalInput, game)
        if readOk then state, unavailable = read, why else inputError = read end
      elseif game.localControls then
        -- Presses made in the local overlay menu are not gameplay input.
        game.localControls.taps = nil
      end
      if unavailable then self.reason = unavailable end
      -- The Crossroads local mode (D068): the local stock game takes this
      -- seat's input; nothing is sent (the authority simulates no seat there).
      local hub = self.view and self.view.hub
      local ok, err = true, nil
      if not (hub and hub.mode == "local") then ok, err = self.client:sendInput(state or {}) end
      if not ok then failure = err end
      self.sentSeq = self.client.seq
      if ok and own then self:ownSent(game, now, state, scripted) end
      local buttons = state and state.buttons or 0
      if ok and self.report and buttons ~= (self.sentButtons or 0) then
        self.report(("sent_input seat=%d seq=%d buttons=%d"):format(self.seat, self.sentSeq, buttons))
      end
      if ok then self.sentButtons = buttons end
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
    self.sentButtons = nil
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

function Play:ownSent(game, now, state, scripted)
  local own, seq = self.own, self.client.seq
  own.sentSeq = seq
  local moving = state and ((state.moveX or 0) ~= 0 or (state.moveY or 0) ~= 0 or (state.buttons or 0) ~= 0)
  local x, y
  if game.LocalHeroLocation then x, y = game:LocalHeroLocation() end
  local queued = own.padEdges and #own.padEdges.queue > 0
  if own.blocked then
    -- D125: while the authority pauses/locks this seat, never feed local human
    -- or scripted samples into the local pad; release once if non-neutral was
    -- previously latched and drop queued edges so stale presses cannot leak.
    if own.padEdges and #own.padEdges.queue > 0 then
      own.padEdges.queue = {}
    end
    if own.padActive and not own.pausePadDriving and game.SubmitLocalPad then
      own.padSeq = (own.padSeq or 0) + 1
      local accepted = game:SubmitLocalPad({ moveX = 0, moveY = 0, aimX = 0, aimY = 0, buttons = 0 }, own.padSeq)
      if accepted then own.padActive = nil end
    end
  elseif (scripted or queued) and game.SubmitLocalPad then
    -- The local stock pad takes the same edges as the authority's sampler
    -- (authority/input_edges.lua): a press between two samples is held for
    -- one stock batch, and buttons without a native sampler are not executed.
    -- What is still queued when the script ends keeps draining.
    own.padEdges = own.padEdges or Edges.new()
    if scripted then Edges.push(own.padEdges, state, Actions.NATIVE_FIRST) end
    local sample = Edges.take(own.padEdges, own.padApplied, now)
    if sample then
      own.padSeq = (own.padSeq or 0) + 1
      local accepted, reason = game:SubmitLocalPad(sample, own.padSeq)
      own.padRefused = not accepted and reason or nil
      if accepted then
        Edges.submitted(own.padEdges, sample, own.padSeq, now)
        local active = (sample.moveX or 0) ~= 0 or (sample.moveY or 0) ~= 0 or (sample.buttons or 0) ~= 0
        own.padActive = active or nil
      end
    end
  end
  if moving then own.lastInputAt = now end
  -- A move from rest: the latency marks (Own.frame) start here.
  local move = state and ((state.moveX or 0) ~= 0 or (state.moveY or 0) ~= 0)
  if move and not own.wasMoving and x then
    own.segmentStarted = { at = now, seq = seq, x = x, y = y }
    own.starts[#own.starts + 1] = own.segmentStarted
  end
  own.wasMoving = move
  local angle = game.LocalHeroFacing and game:LocalHeroFacing()
  if x then
    -- Seal the previously sent input step with its post-integration local hero
    -- state before opening the new step's record (matches authority ack=prevSeq).
    if own.pendingRecordSeq and own.pendingRecordSeq < seq then
      Own.seal(own, own.pendingRecordSeq, x, y, now, angle)
    end
    Own.record(own, seq, x, y, now, moving, angle)
    own.pendingRecordSeq = seq
  end
  -- D044 control mode readback (hack/aim.lua) for the status lines.
  if game.AimModeLine and game.aimMode then own.aimLine = game:AimModeLine() end
end

return Play
