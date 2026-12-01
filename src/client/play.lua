local Connection = import("client/connection.lua")
local View = import("client/view.lua")
local Own = import("client/own_seat.lua")

local Play = {}
Play.__index = Play

function Play.new(socket, config, report)
  -- config.guestView: present snap2/ev2 with puppets (client/view.lua).
  return setmetatable({ socket = socket, config = config, retryAt = 0,
    connection = "connecting", sentSeq = 0, report = report,
    view = config.guestView and View.new() or nil,
    -- The own seat's prediction (client/own_seat.lua), guest view only.
    own = config.guestView and Own.new(config) or nil }, Play)
end

function Play:step(game, menuOpen)
  local now = self.socket.gettime()
  if now < self.retryAt then return end
  local failure
  if not self.client then
    self.reason = nil
    self.client, failure = Connection.connect(self.socket, self.config.playerPort,
      self.config.playerName, self.config.serverAddress, true, self.view)
    self.connection, self.welcomeBy = "connecting", now + 4
    self.connects = (self.connects or 0) + 1
    -- Audit B #4: seq numbers restart with the new connection; the own seat
    -- reconciles from this connection's first ack on.
    if self.own then Own.reconnect(self.own) end
  end
  if self.client then
    local items
    items, failure = self.client:poll()
    for _, item in ipairs(items or {}) do
      if item.kind == "error" then self.reason = item.msg.reason end
      if item.kind == "hub-quest-result" then self.questFeedback = item.msg.line end
    end
    if not failure and self.client.playerId then
      if not self.seat and self.report then
        self.report(("joined name=%s seat=%d"):format(self.config.playerName, self.client.playerId))
      end
      self.connection, self.seat = "joined", self.client.playerId
      self.snapshot = self.client.snapshot
      self.walletResult = self.client.walletResult
      -- A missing local hero/control reader releases the last held sample.
      local state, unavailable
      local own = self.own
      local scripted = own and self:ownSample(now, menuOpen)
      if scripted then
        state = scripted
      elseif not menuOpen then
        state, unavailable = game:ReadLocalInput()
      end
      if unavailable then self.reason = unavailable end
      local ok, err = self.client:sendInput(state or {})
      if not ok then failure = err end
      self.sentSeq = self.client.seq
      if ok and own then self:ownSent(game, now, state, scripted) end
      local buttons = state and state.buttons or 0
      if ok and self.report and buttons ~= (self.sentButtons or 0) then
        self.report(("sent_input seat=%d seq=%d buttons=%d"):format(self.seat, self.sentSeq, buttons))
      end
      if ok then self.sentButtons = buttons end
    elseif not failure and now >= self.welcomeBy then
      failure = "welcome timeout"
    end
  end
  if failure then
    if self.client then self.client:close() end
    self.client, self.seat, self.snapshot = nil, nil, nil
    self.boonFeedback, self.sentButtons, self.walletResult, self.questFeedback = nil, nil, nil, nil
    self.connection, self.retryAt, self.sentSeq = "retrying", now + 1, 0
    if failure ~= "closed" or not self.reason then self.reason = failure end
  end
end

-- Guest view: the CLI script sample for this step (nil: the local controls).
-- The same sample goes to the local stock pad sampler (Game:SubmitLocalPad)
-- and, with its seq, to the authority.
function Play:ownSample(now, menuOpen)
  local own = self.own
  Own.poll(own, now, (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\own-input.txt")
  local sample = Own.sample(own, now)
  if sample and menuOpen then sample = { moveX = 0, moveY = 0, buttons = 0 } end
  return sample
end

function Play:ownSent(game, now, state, scripted)
  local own, seq = self.own, self.client.seq
  own.sentSeq = seq
  local moving = state and ((state.moveX or 0) ~= 0 or (state.moveY or 0) ~= 0 or (state.buttons or 0) ~= 0)
  local x, y
  if game.LocalHeroLocation then x, y = game:LocalHeroLocation() end
  if scripted and game.SubmitLocalPad then
    own.padSeq = (own.padSeq or 0) + 1
    local accepted, reason = game:SubmitLocalPad(state, own.padSeq)
    own.padRefused = not accepted and reason or nil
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

function Play:chooseBoon(opportunity, option)
  if self.connection ~= "joined" then return nil, "seat not connected" end
  local sent, reason = self.client:chooseBoon(opportunity, option)
  if sent and self.report then
    self.report(("sent_boon seat=%d opportunity=%s option=%s"):format(self.seat, opportunity, option))
  end
  return sent, reason
end

function Play:wallet(op, quote)
  if self.connection ~= "joined" then return nil, "seat not connected" end
  local sent, reason = self.client:wallet(op, "gift:dora-first", quote)
  if sent then
    self.client.walletResult, self.walletResult = nil, nil
  end
  return sent, reason
end

function Play:claimHubQuest(quest)
  if self.connection ~= "joined" then return nil, "seat not connected" end
  return self.client:claimHubQuest(quest)
end

return Play
