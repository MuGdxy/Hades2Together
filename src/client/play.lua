local Connection = import("client/connection.lua")
local View = import("client/view.lua")
local Own = import("client/own_seat.lua")
local Edges = import("authority/input_edges.lua")
local Actions = import("protocol/actions.lua")

local Play = {}
Play.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the live play client
Play.__index = Play

function Play.new(socket, config, report)
  -- The guest view: snap2/ev2 presented with puppets (client/view.lua) and
  -- the own seat's prediction (client/own_seat.lua).
  return setmetatable({ socket = socket, config = config, retryAt = 0,
    connection = "connecting", sentSeq = 0, report = report,
    view = View.new(), own = Own.new(config) }, Play)
end

function Play:step(game, menuOpen)
  local now = self.socket.gettime()
  if now < self.retryAt then return end
  local failure
  if not self.client then
    self.reason = nil
    self.client, failure = Connection.connect(self.socket, self.config.playerPort,
      self.config.playerName, self.config.serverAddress, true, self.view, self.config.connectSeconds)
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
    -- D080: every step of a joined connection sends at least one upstream
    -- frame (Client:keepStream below), whatever this step does otherwise.
    local mark = self.client:streamMark()
    local items, inputError
    items, failure = self.client:poll()
    for _, item in ipairs(items or {}) do
      if item.kind == "error" then self.reason = item.msg.reason end
    end
    if not failure and self.client.playerId then
      if not self.seat and self.report then
        self.report(("joined name=%s seat=%d"):format(self.config.playerName, self.client.playerId))
      end
      self.connection, self.seat = "joined", self.client.playerId
      -- A missing local hero/control reader releases the last held sample.
      local state, unavailable
      local own = self.own
      -- A test package's CLI script sample (D029, Play.scriptSample), else the local controls.
      local scripted = own and self.scriptSample and self:scriptSample(now, menuOpen)
      if scripted then
        state = scripted
      elseif not menuOpen then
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
      if not failure then
        local kept, why = self.client:keepStream(mark)
        if kept == nil and why then failure = why end
      end
    elseif not failure and now >= self.welcomeBy then
      failure = "welcome timeout"
    end
    if inputError and not failure then error(inputError, 0) end
  end
  if failure then
    if self.client then self.client:close() end
    self.client, self.seat = nil, nil
    self.sentButtons = nil
    self.connection, self.retryAt, self.sentSeq = "retrying", now + 1, 0
    if failure ~= "closed" or not self.reason then self.reason = failure end
  end
end

function Play:ownSent(game, now, state, scripted)
  local own, seq = self.own, self.client.seq
  own.sentSeq = seq
  local moving = state and ((state.moveX or 0) ~= 0 or (state.moveY or 0) ~= 0 or (state.buttons or 0) ~= 0)
  local x, y
  if game.LocalHeroLocation then x, y = game:LocalHeroLocation() end
  local queued = own.padEdges and #own.padEdges.queue > 0
  if (scripted or queued) and game.SubmitLocalPad then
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
      if accepted then Edges.submitted(own.padEdges, sample, own.padSeq, now) end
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
  if x then Own.record(own, seq, x, y, now, moving, angle) end
  -- D044 control mode readback (hack/aim.lua) for the status lines.
  if game.AimModeLine and game.aimMode then own.aimLine = game:AimModeLine() end
end

return Play
