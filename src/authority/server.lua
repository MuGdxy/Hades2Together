local Authority = import("authority/loop.lua")
local Messages = import("protocol/messages.lua")
local Room = import("protocol/room.lua")
local Session = import("protocol/session.lua")
local Tcp = import("net/tcp.lua")
local WorldView = import("hack/world_view.lua")

local Server = {}
Server.__index = Server

local HANDSHAKE_SECONDS = 2
local MAX_WATCHERS = 4
local INPUT_MAP_LIMIT = 256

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
  }, Server)
end

function Server.listen(socket, port, engine, options)
  local authority = Authority.start(engine, options)
  local server, err = listen(socket, port, Session.new("serve", authority.party.maxPlayers))
  if server then
    server.authority = authority
  end
  return server, err
end

function Server.observe(socket, port, readActors, maxPlayers)
  assert(type(readActors) == "function", "observer requires an actor reader")
  local server, err = listen(socket, port, Session.new("serve", maxPlayers))
  if server then
    server.readActors = readActors
    server.tick = 0
  end
  return server, err
end

function Server.live(socket, port, game, address, stagePlayerSeats)
  assert(Session.isAuthority(game.session), "player listener requires an authority")
  local server, err = listen(socket, port, game.session, address)
  if server then
    server.game = game
    -- Room-entry barrier (D036): the held StartRoom polls on this clock.
    game.roomSyncClock = server.clock
    server.stagePlayerSeats = stagePlayerSeats
    server.readActors = function() return game:ReadActors(true) end
    server.tick = 0
  end
  return server, err
end

function Server:port()
  local _, port = self.listener:getsockname()
  return tonumber(port)
end

local function reply(peer, message)
  local ok, err = peer.stream:send(message.t, message)
  if not ok then
    peer.stream:close(err)
  end
end

local function reject(peer, reason)
  reply(peer, Messages.error(reason))
end

local function refuse(peer, reason, now)
  reject(peer, reason)
  peer.stream:finish(reason, now + HANDSHAKE_SECONDS)
end

local function watchers(server)
  local total = 0
  for _, other in ipairs(server.peers) do
    if other.watch then total = total + 1 end
  end
  return total
end

function Server:join(peer, message, now)
  if message.t ~= "hello" or not Messages.validHello(message) then
    return refuse(peer, "invalid hello or protocol", now)
  end
  if message.watch then
    if not allowsWatch(self) then return refuse(peer, "watch connections are disabled", now) end
    if not self.game then return refuse(peer, "watch requires the live authority", now) end
    if watchers(self) >= MAX_WATCHERS then return refuse(peer, "too many watch connections", now) end
    peer.watch = true
    peer.view = message.view == Messages.VIEW and Messages.VIEW or nil
    reply(peer, { t = "welcome", protocol = Messages.PROTOCOL, watch = true })
    return
  end
  local reserved = Session.findSeat(self.session, message.name)
  local private = self.game and self.game.privateCrossroads
  if private then
    if not reserved then return refuse(peer, "name is not reserved on this private profile", now) end
    if not private.entered then
      return refuse(peer, "private Crossroads is still starting", now)
    end
  end
  if reserved and self.session.slots[reserved].connected then
    return refuse(peer, "name already connected", now)
  end
  local requested = self.stagePlayerSeats and self.stagePlayerSeats[message.name]
  local playerId, status = Session.join(self.session, message.name, requested)
  if not playerId then
    return refuse(peer, status, now)
  end
  if self.authority and status == "joined" then
    local ok, err = Authority.addPlayer(self.authority, playerId, { name = message.name })
    if not ok then
      Session.drop(self.session, playerId)
      return refuse(peer, err, now)
    end
  end
  peer.playerId = playerId
  peer.slot = self.session.slots[playerId]
  peer.generation = peer.slot.connectionGeneration or 1
  peer.view = message.view == Messages.VIEW and self.game and Messages.VIEW or nil
  local maxPlayers = Session.capacity(self.session)
  reply(peer, Messages.welcome(playerId, maxPlayers ~= Session.MAX_PLAYERS and maxPlayers or nil))
end

local function ownsSeat(server, peer)
  local slot = server.session.slots[peer.playerId]
  return slot and slot == peer.slot and slot.connected
    and (slot.connectionGeneration or 1) == peer.generation
end

-- roomReady counts at arrival (D036); it never enters the input queue.
local function roomReady(server, peer, msg, now)
  if not server.game or type(server.game.RoomSyncReady) ~= "function" then return reject(peer, "roomReady unavailable") end
  if peer.view ~= Messages.VIEW then return reject(peer, "roomReady requires view 2") end
  if not Messages.validRoomReady(msg) then return reject(peer, "invalid roomReady") end
  server.game:RoomSyncReady(peer.playerId, msg.inst, now)
end

local function acceptRequest(server, peer, msg, maxPlayers, now)
  if msg.t == "roomReady" then return roomReady(server, peer, msg, now) end
  if #peer.pending >= Tcp.MAX_MESSAGES then return reject(peer, "input queue full") end
  if msg.t == "wallet" or msg.t == "hub-quest" then
    if not server.game then return reject(peer, "Crossroads action unavailable") end
    local valid = msg.t == "wallet" and Messages.validWallet or Messages.validHubQuest
    if not valid(msg) then return reject(peer, "invalid Crossroads request") end
    peer.pending[#peer.pending + 1] = msg
    return
  end
  if msg.t == "exitVote" then
    if not server.game or type(server.game.ExitVote) ~= "function" then return reject(peer, "exitVote unavailable") end
    if not Messages.validExitVote(msg) then return reject(peer, "invalid exitVote") end
    peer.pending[#peer.pending + 1] = Messages.exitVote(msg.op, msg.door)
    return
  end
  if msg.t == "boon" then
    if not server.game then return reject(peer, "boon unavailable") end
    if not Messages.validBoon(msg) then return reject(peer, "invalid boon request") end
    peer.pending[#peer.pending + 1] = msg
    return
  end
  if msg.t ~= "in" or not Messages.validInput(msg, maxPlayers) then
    return reject(peer, "invalid input")
  end
  if msg.playerId ~= peer.playerId then
    return reject(peer, "wrong seat")
  end
  if msg.seq <= peer.seq then
    return reject(peer, "stale sequence")
  end
  peer.seq = msg.seq
  -- Copy only the input fields. The authority assigns the tick in step().
  peer.pending[#peer.pending + 1] = Messages.input(
    nil, peer.playerId, msg.moveX, msg.moveY, msg.buttons, msg.aimX, msg.aimY, msg.seq
  )
end

function Server:poll()
  if not self.listener then
    return nil, "closed"
  end
  local now = self.clock()
  local maxPlayers = Session.capacity(self.session)
  -- Keep room for handshakes without allowing an unbounded accept pass.
  local available = 2 * maxPlayers - (#self.peers - watchers(self))
  for _ = 1, math.min(available, Tcp.MAX_MESSAGES) do
    local raw, err = self.listener:accept()
    if not raw then
      if err ~= "timeout" then
        return nil, err
      end
      break
    end
    local stream = Tcp.attach(raw)
    if stream then
      self.peers[#self.peers + 1] = {
        stream = stream, joinedBy = now + HANDSHAKE_SECONDS, seq = 0, pending = {},
      }
    end
  end
  local active = {}
  for _, peer in ipairs(self.peers) do
    local stream = peer.stream
    if peer.playerId and not ownsSeat(self, peer) then
      stream:close("seat disconnected")
    end
    if not peer.playerId and not peer.watch and not stream.closing and now >= peer.joinedBy then
      refuse(peer, "hello timeout", now)
    end
    for _, item in ipairs(stream:drain()) do
      if stream.closed or stream.closing then
        break
      end
      if peer.watch then
        refuse(peer, "watch connection is read-only", now)
      elseif not peer.playerId then
        self:join(peer, item.msg, now)
      elseif self.readActors and not self.game then
        reject(peer, "observer connection is read-only")
      else
        acceptRequest(self, peer, item.msg, maxPlayers, now)
      end
    end
    stream:flush()
    if stream.closing and (stream.outgoing == "" or now >= stream.deadline) then
      stream:close(stream.closing)
    end
    if stream.closed then
      -- Unapplied input belongs to the closed connection, not its reserved seat.
      if ownsSeat(self, peer) then
        Session.release(self.session, peer.playerId)
      end
    else
      active[#active + 1] = peer
    end
  end
  self.peers = active
  return true
end

local function solve(server)
  local inputs = {}
  for _, peer in ipairs(server.peers) do
    for _, input in ipairs(peer.pending) do
      input.tick = server.authority.tick + 1
      inputs[#inputs + 1] = input
    end
    peer.pending = {}
  end
  return Authority.step(server.authority, inputs)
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
  if self.game and #self.peers == 0 then
    updateRoomSync(self, nil)
    return { commands = {} }
  end
  local result
  if self.readActors then
    if self.game then
      for _, peer in ipairs(self.peers) do
        local pending = peer.pending
        peer.pending = {}
        for _, request in ipairs(pending) do
          if not ownsSeat(self, peer) then break end
          local accepted, reason
          if request.t == "wallet" then
            reply(peer, self.game:HubWalletRequest(peer.playerId, request))
            accepted = true
          elseif request.t == "hub-quest" then
            local id, failure = self.game:ClaimHubQuest(peer.playerId, request.quest, request.room)
            local line = id and ("accepted request=" .. id)
              or ("rejected reason=" .. tostring(failure):gsub("%c", " "):sub(1, 240))
            reply(peer, { t = "hub-quest-result", line = "questResult=" .. request.quest .. " " .. line })
            accepted = true
          elseif request.t == "exitVote" then
            -- D039: the same authority function as the CLI and the host's door use.
            local status, why = self.game:ExitVote(peer.playerId, request.op, request.door, "guest")
            accepted, reason = status ~= nil, status == nil and ("exitVote " .. request.op .. ": " .. tostring(why)) or nil
          elseif request.t == "boon" then
            local room, reward, round = Messages.boonScope(request.opportunity)
            accepted, reason = self.game:ClaimBoon(peer.playerId, room, reward, round, request.option)
            if not accepted then reason = "boon " .. request.opportunity .. " " .. request.option .. ": " .. tostring(reason) end
          else
            accepted, reason = self.game:SubmitInput(inputTick or self.tick + 1, peer.playerId, request)
            if accepted then self:mapInput(peer.playerId, request.seq) end
          end
          if not accepted then reject(peer, reason) end
        end
      end
    end
    local actors = self.readActors()
    assert(actors.room == nil or Room.valid(actors.room, Session.capacity(self.session)),
      "invalid observed room projection")
    self.tick = self.tick + 1
    updateRoomSync(self, actors.room and actors.room.id, actors.heroes)
    result = { snapshot = Messages.snapshot(self.tick, actors.heroes, actors.enemies, actors.room), commands = {} }
    if self.game then result.view = self:viewFrames(actors) end
  else
    result = solve(self)
  end
  for _, peer in ipairs(self.peers) do
    if peer.watch and not peer.stream.closing then
      reply(peer, result.snapshot)
      self:sendView(peer, result.view)
      peer.stream:flush()
    elseif ownsSeat(self, peer) then
      local snapshot = result.snapshot
      local room = self.game and snapshot.room
      if room and room.name == "Hub_Main" then
        local generation = self.game:HubRewardGeneration()
        local projected = room.quests and Room.forQuestSeat(room, peer.playerId)
        if generation then
          if not projected then
            projected = {}
            for key, value in pairs(room) do projected[key] = value end
          end
          projected.hubGeneration = generation
          projected.hubRows = self.game:HubRewardLines(peer.playerId)
        end
        if projected then
          snapshot = Messages.snapshot(snapshot.tick, snapshot.heroes, snapshot.enemies, projected)
        end
      end
      reply(peer, snapshot)
      self:sendView(peer, result.view)
      peer.stream:flush()
    end
  end
  return result
end

-- ack: client seq -> the authority's own SubmitInput seq, so the stock
-- sampler receipt (WorldView.applied) can be reported in the client's numbering.
function Server:mapInput(seat, clientSeq)
  local sequences = self.game.inputSequences
  local internal = sequences and sequences[seat]
  if not Messages.validTick(internal) or not Messages.validTick(clientSeq) then return end
  self.inputMap = self.inputMap or {}
  local map = self.inputMap[seat] or {}
  self.inputMap[seat] = map
  map[#map + 1] = { internal = internal, client = clientSeq }
  if #map > INPUT_MAP_LIMIT then table.remove(map, 1) end
end

function Server:acks()
  local ack = {}
  for seat, map in pairs(self.inputMap or {}) do
    local applied = WorldView.applied(self.game, seat)
    local best, keep = 0, 1
    for index, entry in ipairs(map) do
      -- Without a native receipt, fall back to the last accepted submission.
      if applied == nil or entry.internal <= applied then best, keep = entry.client, index end
    end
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
  local wanted = false
  for _, peer in ipairs(self.peers) do
    if peer.view == Messages.VIEW then wanted = true end
  end
  if not wanted or type(self.game.ViewSnapshot) ~= "function" then return nil end
  local snap = self.game:ViewSnapshot(actors, self.tick, self:acks())
  if not snap then return nil end
  local events = {}
  for _, message in ipairs(self.game:ViewEvents()) do events[#events + 1] = message end
  return { snap = WorldView.split(snap), events = events }
end

local function seatEvents(message, seat)
  local list = {}
  for _, ev in ipairs(message.list) do
    if ev.k ~= "ui" or seat == nil or ev.s == seat then list[#list + 1] = ev end
  end
  if #list == 0 then return {} end
  return WorldView.split(Messages.ev2(message.tick, list))
end

function Server:sendView(peer, view)
  if not view or peer.view ~= Messages.VIEW then return end
  for _, part in ipairs(view.snap) do reply(peer, part) end
  for _, message in ipairs(view.events) do
    for _, part in ipairs(seatEvents(message, not peer.watch and peer.playerId or nil)) do reply(peer, part) end
  end
end

function Server:close()
  if self.listener then
    self.listener:close()
    self.listener = nil
  end
  for _, peer in ipairs(self.peers) do
    peer.stream:close()
    if ownsSeat(self, peer) then
      Session.release(self.session, peer.playerId)
    end
  end
  self.peers = {}
end

return Server
