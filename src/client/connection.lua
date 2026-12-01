local Gate = import("hack/guest_gate.lua")
local Input = import("client/input.lua")
local Messages = import("protocol/messages.lua")
local Room = import("protocol/room.lua")
local Session = import("protocol/session.lua")
local Tcp = import("net/tcp.lua")
local View = import("client/view.lua")

local Client = {}
Client.__index = Client

-- D040: the only message types a play client sends to the authority, by
-- purpose. Any other type is refused before it reaches the socket and
-- counted (view status line viewSend).
Client.SEND = { hello = "join", ["in"] = "input", roomReady = "ready", boon = "choice", wallet = "choice",
  ["hub-quest"] = "choice", exitVote = "choice" }

-- Wraps stream:send with the whitelist and the per-type counts. The wrapper
-- calls the send of the stream's current class (net/tcp.lua after a reload).
function Client.guard(stream, sent)
  local own = rawget(stream, "send") -- a stream table with its own send (tests)
  stream.send = function(self, t, msg, ...)
    if not Client.SEND[t] then
      sent.refused[tostring(t)] = (sent.refused[tostring(t)] or 0) + 1
      return nil, "message type not allowed: " .. tostring(t)
    end
    sent.allowed[t] = (sent.allowed[t] or 0) + 1
    local class = getmetatable(self)
    return (class and class.send or own)(self, t, msg, ...)
  end
  stream.guardedBy = Client.guard
  return stream
end

-- A transport made by an earlier copy of net/tcp.lua or of this module (hot
-- reload): the current stream class and send guard.
local function adopt(client)
  local stream = client.transport
  if getmetatable(stream) ~= Tcp.Stream or stream.guardedBy ~= Client.guard then
    Tcp.adopt(stream)
    stream.send = nil
    Client.guard(stream, client.sent or { allowed = {}, refused = {} })
  end
  return stream
end

-- view: a client/view.lua state. The client then declares view=2 in hello and
-- hands snap2/ev2 to it.
function Client.connect(socket, port, name, address, background, view)
  local hello = Messages.hello(name, nil, view and View.VERSION or nil)
  if not Messages.validHello(hello) then
    return nil, "invalid name"
  end
  local stream, err = Tcp.connect(socket, port, address, background)
  if not stream then
    return nil, err
  end
  local sent = { allowed = {}, refused = {} }
  Client.guard(stream, sent)
  stream:send("hello", hello)
  if not stream.connectBy then stream:flush() end
  if stream.closed then
    return nil, stream.closed
  end
  if view then View.reset(view); view.sent = sent end
  local client = setmetatable({ transport = stream, socket = socket, seq = 0, tick = 0, view = view, sent = sent }, Client)
  -- Room-entry barrier (D036): view.lua reports each frame in which the local
  -- map matches the newest authority room; poll sends roomReady once the local
  -- load of that room also finished (GuestStartRoom).
  if view then
    view.onRoom = function(inst, name, g)
      if client.roomReadyInst ~= inst then client.loadedRoom = { inst = inst, name = name, g = g } end
    end
    -- D039/D037: the prompt buttons, the local door use (Gate) and the CLI all call this.
    view.exitVote = function(op, door) return client:exitVote(op, door) end
  end
  return client
end

local function records(value, key, fieldType)
  if type(value) ~= "table" then
    return false
  end
  local length = #value
  for index, record in pairs(value) do
    if type(index) ~= "number" or index < 1 or index > length
      or type(record) ~= "table" or type(record[key]) ~= fieldType then
      return false
    end
  end
  for index = 1, length do
    if not value[index] then
      return false
    end
  end
  return true
end

local function validHeroes(heroes, capacity)
  if not records(heroes, "id", "number") then return false end
  local namedSeats, namedActors, names = {}, {}, {}
  for _, hero in ipairs(heroes) do
    if hero.playerId ~= nil and not Session.validSeat(hero.playerId, capacity) then return false end
    local name = hero.displayName
    if name ~= nil then
      if not Messages.validPlayerName(name) or not hero.playerId or not Messages.validTick(hero.id) or hero.id == 0
        or namedSeats[hero.playerId] or namedActors[hero.id] or names[name] then return false end
      namedSeats[hero.playerId], namedActors[hero.id], names[name] = true, true, true
    end
    if hero.connected ~= nil and type(hero.connected) ~= "boolean" then return false end
    if hero.heldBoons ~= nil then
      if not records(hero.heldBoons, "name", "string") then return false end
      for _, boon in ipairs(hero.heldBoons) do
        if not boon.name:match("^[%w_]+$") or type(boon.rarity) ~= "string" or not boon.rarity:match("^[%w_]+$")
          or not Messages.validTick(boon.stacks) or boon.stacks < 1 then return false end
      end
    end
  end
  return true
end

function Client:accept(msg)
  if msg.t == "error" then
    return type(msg.reason) == "string"
  end
  if not self.playerId then
    local id = msg.playerId
    local maxPlayers = msg.maxPlayers
    if maxPlayers == nil then
      maxPlayers = Session.MAX_PLAYERS
    end
    if msg.t == "welcome" and Messages.accepts(msg.protocol)
      and Session.validSeat(maxPlayers) and Session.validSeat(id, maxPlayers) then
      self.playerId, self.maxPlayers = id, maxPlayers
      return true
    end
    return false
  end
  if msg.t == "wallet-result" then
    if not Messages.validWalletResult(msg) then return false end
    local room = self.snapshot and self.snapshot.room
    if not room or msg.generation ~= room.hubGeneration then return nil end
    self.walletResult = msg
    return true
  end
  if msg.t == "hub-quest-result" then return Messages.validHubQuestResult(msg) end
  if self.view and msg.t == "snap2" then
    if not View.validSnap2(msg, self.maxPlayers) then return false end
    local applied = View.snapshot(self.view, msg, self.socket.gettime())
    if applied then self.tick = math.max(self.tick, msg.tick) end
    return applied
  end
  if self.view and msg.t == "ev2" then
    if not View.validEv2(msg, self.maxPlayers) then return false end
    return View.events(self.view, msg)
  end
  if msg.t == "snap" and Messages.validTick(msg.tick)
    and validHeroes(msg.heroes, self.maxPlayers) and records(msg.enemies, "id", "number")
    and (msg.room == nil or Room.valid(msg.room, self.maxPlayers) and Messages.validHubRows(msg.room)) then
    if self.snapshot and msg.tick <= self.tick then
      return nil
    end
    if msg.room then
      if self.roomId and msg.room.id < self.roomId then
        return nil
      end
      self.roomId = msg.room.id
    end
    -- One complete view replaces the previous one, including absent actors.
    self.tick, self.snapshot = msg.tick, msg
    if self.walletResult and (not msg.room or self.walletResult.generation ~= msg.room.hubGeneration) then
      self.walletResult = nil
    end
    return true
  end
  return msg.t == "ev" and msg.e == "decisions" and msg.tick == self.tick
    and self.snapshot ~= nil and records(msg.commands, "type", "string")
end

local function sendRequest(client, request)
  local ok, reason = client.transport:send(request.t, request)
  if not ok then return nil, reason end
  client.transport:flush()
  if client.transport.closed then return nil, client.transport.closed end
  return true
end

function Client:poll()
  local stream = adopt(self)
  if stream.connectBy and not stream.closed then
    local _, writable = self.socket.select({}, { stream.socket }, 0)
    if #writable > 0 and stream.socket:getpeername() then
      stream.connectBy = nil
    elseif #writable > 0 or self.socket.gettime() >= stream.connectBy then
      stream:close("connection failed or timed out")
    else
      return {}
    end
  end
  self.transport:flush()
  local accepted = {}
  local batch = self.transport:drain()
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
  if not Gate.started(pending.g, pending.name, pending.inst, self.view and self.view.stream) then return end
  if self:sendRoomReady(pending.inst) then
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
  if self.view then self.view.exitSent = self.exitSent end
  return ok, reason
end

function Client:sendInput(state)
  if not self.playerId then
    return nil, "seat not assigned"
  end
  local frame = Input.frame(self.tick, self.playerId, state, self.seq + 1)
  if not Messages.validInput(frame, Session.capacity(self)) then
    return nil, "invalid input"
  end
  local ok, err = self.transport:send("in", frame)
  if not ok then
    return nil, err
  end
  self.seq = frame.seq
  self.transport:flush()
  if self.transport.closed then
    return nil, self.transport.closed
  end
  return true
end

function Client:close()
  self.transport:close()
end

function Client:claimHubQuest(quest, roomId)
  local room = self.snapshot and self.snapshot.room
  if not self.playerId or not room or room.name ~= "Hub_Main" or room.leaving or not room.hubGeneration then
    return nil, "no current Crossroads player snapshot"
  end
  if roomId and roomId ~= room.id then return nil, "stale Crossroads instance" end
  local request = { t = "hub-quest", quest = quest, room = room.id }
  if not Messages.validHubQuest(request) then return nil, "invalid quest request" end
  return sendRequest(self, request)
end

function Client:wallet(op, action, quote, generation)
  local room = self.snapshot and self.snapshot.room
  if not self.playerId or not room or room.name ~= "Hub_Main" or room.leaving
    or not room.hubGeneration then return nil, "no current Crossroads player snapshot" end
  if generation and generation ~= room.hubGeneration then return nil, "stale Hub_Main generation" end
  local request = { t = "wallet", op = op, action = action, quote = quote, generation = room.hubGeneration }
  if not Messages.validWallet(request) then return nil, "invalid wallet request" end
  return sendRequest(self, request)
end

local function offersGrant(claim, option)
  if not claim.grantOptions then return claim.grantOption == option end
  for _, name in ipairs(claim.grantOptions) do
    if name == option then return true end
  end
  return false
end

function Client:chooseBoon(opportunity, option)
  local request = { t = "boon", opportunity = opportunity, option = option }
  if not Messages.validBoon(request) then return nil, "invalid boon request" end
  local room = self.snapshot and self.snapshot.room
  if not self.playerId or not room or room.leaving then return nil, "no current room offer" end
  for _, reward in ipairs(room.rewards or {}) do
    for _, claim in ipairs(reward.claims or {}) do
      if claim.playerId == self.playerId and claim.opportunity == opportunity and offersGrant(claim, option) then
        return sendRequest(self, request)
      end
    end
  end
  return nil, "option unavailable in this seat's snapshot"
end

return Client
