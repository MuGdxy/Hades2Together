-- Offline end-to-end test suite for D108: Steam Lobby, Friends Invite,
-- ISteamNetworkingSockets (SDR relay) transport, dual TCP+Steam authority,
-- Web /api/steam ops, zero-Steam degradation, and D040 Gate.PLATFORM invariants.
-- Run: texlua tests/steam_invite.lua

local logs = {}
local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = "src" },
  config = {
    role = "serve",
    maxPlayers = 4,
    steamEnabled = true,
    steamVirtualPort = 0,
    steamLobbyType = "friends_only",
  },
  rom = {
    log = {
      info = function(t) logs[#logs + 1] = t end,
      warning = function(t) logs[#logs + 1] = "W " .. t end,
    },
    data = {},
  },
}, { __index = _G })
env._G = env
local modules = {}
function env.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile("src/" .. path, "t", env))()
  end
  return modules[path]
end

local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Tcp = env.import("net/tcp.lua")
local SteamTransport = env.import("net/steam_transport.lua")
local SteamLobby = env.import("net/steam_lobby.lua")
local Server = env.import("authority/server.lua")
local Client = env.import("client/connection.lua")
local Play = env.import("client/play.lua")
local View = env.import("client/view.lua")
local Gate = env.import("hack/guest_gate.lua")
local Web = env.import("authority/web.lua")
local Menu = env.import("hack/menu.lua")
local Config = env.import("config.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- ---- Shared in-memory mock Steam + SDR network fabric ----------------------

local function newSteamFabric()
  local fabric = {
    nextLobby = 109775241000000100,
    nextHandle = 100,
    lobbies = {},
    listeners = {}, -- [steamId64 .. ":" .. vport] = { peer, handle }
    conns = {},     -- [connId] = { owner, remoteConn, remoteId, state, inbox, listenSocket, relayPop, pingMs, sendLimit }
    now = 1000,
  }

  function fabric:clock()
    return self.now
  end

  function fabric:newPeer(steamId64, personaName, loggedOn)
    local peer = {
      steamId64 = steamId64,
      name = personaName,
      loggedOn = loggedOn ~= false,
      appId = 1145350,
      events = {},
      connEvents = {},
      relayInited = false,
      relayStatus = { available = false, code = 1, status = "never_tried", debug = "not initialized" },
      inviteDialogCalls = {},
      currentLobby = nil,
    }

    local api = {}
    function api.available() return peer.loggedOn end
    function api.local_user()
      if not peer.loggedOn then return { available = false } end
      return { available = true, steamId64 = peer.steamId64, name = peer.name, appId = peer.appId }
    end

    function api.create_lobby(maxMembers, lobbyType)
      if not peer.loggedOn then return false end
      fabric.nextLobby = fabric.nextLobby + 1
      local lid = tostring(fabric.nextLobby)
      fabric.lobbies[lid] = {
        id = lid,
        owner = peer.steamId64,
        maxMembers = maxMembers,
        lobbyType = lobbyType,
        data = {},
        members = { { steamId64 = peer.steamId64, name = peer.name, owner = true } },
      }
      peer.currentLobby = lid
      peer.events[#peer.events + 1] = { type = "lobby_created", ok = true, result = 1, lobbyId = lid }
      return true
    end

    function api.join_lobby(lobbyId)
      if not peer.loggedOn then return false end
      local lb = fabric.lobbies[lobbyId]
      if not lb then
        peer.events[#peer.events + 1] = { type = "lobby_enter", ok = false, result = 2, lobbyId = lobbyId }
        return true
      end
      local exists = false
      for _, m in ipairs(lb.members) do
        if m.steamId64 == peer.steamId64 then exists = true; break end
      end
      if not exists then
        lb.members[#lb.members + 1] = { steamId64 = peer.steamId64, name = peer.name, owner = false }
      end
      peer.currentLobby = lobbyId
      peer.events[#peer.events + 1] = { type = "lobby_enter", ok = true, result = 1, lobbyId = lobbyId }
      return true
    end

    function api.leave_lobby(lobbyId)
      local lid = lobbyId or peer.currentLobby
      local lb = lid and fabric.lobbies[lid]
      if lb then
        local kept = {}
        for _, m in ipairs(lb.members) do
          if m.steamId64 ~= peer.steamId64 then kept[#kept + 1] = m end
        end
        lb.members = kept
      end
      if peer.currentLobby == lid then peer.currentLobby = nil end
      return true
    end

    function api.set_lobby_data(k, v, lobbyId)
      local lid = lobbyId or peer.currentLobby
      local lb = lid and fabric.lobbies[lid]
      if not lb then return false end
      lb.data[k] = v
      return true
    end

    function api.get_lobby_data(lobbyId, k)
      local lb = fabric.lobbies[lobbyId]
      return (lb and lb.data[k]) or ""
    end

    function api.lobby_members(lobbyId)
      local lb = fabric.lobbies[lobbyId or peer.currentLobby]
      if not lb then return {} end
      local out = {}
      for _, m in ipairs(lb.members) do
        out[#out + 1] = { steamId64 = m.steamId64, name = m.name, owner = m.owner }
      end
      return out
    end

    function api.open_invite_dialog(lobbyId)
      if not peer.loggedOn or not lobbyId then return false end
      peer.inviteDialogCalls[#peer.inviteDialogCalls + 1] = lobbyId
      return true
    end

    function api.poll_events()
      local out = peer.events
      peer.events = {}
      return out
    end

    function api.init_relay()
      if not peer.loggedOn then return false end
      peer.relayInited = true
      peer.relayStatus = { available = true, code = 100, status = "current", debug = "SDR hkg ready" }
      return true
    end

    function api.relay_status()
      return peer.relayStatus
    end

    function api.listen_p2p(vport)
      if not peer.loggedOn then return 0 end
      fabric.nextHandle = fabric.nextHandle + 1
      local h = fabric.nextHandle
      fabric.listeners[peer.steamId64 .. ":" .. tostring(vport or 0)] = { peer = peer, handle = h }
      return h
    end

    function api.close_listen_socket(h)
      for k, v in pairs(fabric.listeners) do
        if v.handle == h then fabric.listeners[k] = nil; return true end
      end
      return false
    end

    function api.connect_p2p(hostSteamId64, vport)
      if not peer.loggedOn then return 0 end
      local target = fabric.listeners[hostSteamId64 .. ":" .. tostring(vport or 0)]
      fabric.nextHandle = fabric.nextHandle + 1
      local clientConn = fabric.nextHandle
      fabric.conns[clientConn] = {
        id = clientConn, owner = peer, remoteId = hostSteamId64,
        state = SteamTransport.STATE_CONNECTING, inbox = {}, relayPop = "hkg", pingMs = 28,
      }
      if target then
        fabric.nextHandle = fabric.nextHandle + 1
        local serverConn = fabric.nextHandle
        fabric.conns[serverConn] = {
          id = serverConn, owner = target.peer, remoteConn = clientConn, remoteId = peer.steamId64,
          listenSocket = target.handle, state = SteamTransport.STATE_CONNECTING,
          inbox = {}, relayPop = "hkg", pingMs = 28,
        }
        fabric.conns[clientConn].remoteConn = serverConn
        target.peer.connEvents[#target.peer.connEvents + 1] = {
          conn = serverConn, listenSocket = target.handle,
          oldState = 0, state = SteamTransport.STATE_CONNECTING, stateName = "connecting",
          remoteSteamId64 = peer.steamId64, relayPop = "hkg",
        }
      end
      return clientConn
    end

    function api.accept_connection(connId)
      local sc = fabric.conns[connId]
      if not sc then return false end
      sc.state = SteamTransport.STATE_CONNECTED
      sc.owner.connEvents[#sc.owner.connEvents + 1] = {
        conn = connId, listenSocket = sc.listenSocket,
        oldState = SteamTransport.STATE_CONNECTING, state = SteamTransport.STATE_CONNECTED, stateName = "connected",
        remoteSteamId64 = sc.remoteId, relayPop = sc.relayPop,
      }
      local cc = sc.remoteConn and fabric.conns[sc.remoteConn]
      if cc then
        cc.state = SteamTransport.STATE_CONNECTED
        cc.owner.connEvents[#cc.owner.connEvents + 1] = {
          conn = cc.id, listenSocket = 0,
          oldState = SteamTransport.STATE_CONNECTING, state = SteamTransport.STATE_CONNECTED, stateName = "connected",
          remoteSteamId64 = cc.remoteId, relayPop = cc.relayPop,
        }
      end
      return true
    end

    function api.poll_connections()
      local out = peer.connEvents
      peer.connEvents = {}
      return out
    end

    function api.send_reliable(connId, bytes)
      local c = fabric.conns[connId]
      if not c or c.state ~= SteamTransport.STATE_CONNECTED then return 11 end
      if c.blockSend then return SteamTransport.EResultLimitExceeded end
      local rc = c.remoteConn and fabric.conns[c.remoteConn]
      if not rc or rc.state ~= SteamTransport.STATE_CONNECTED then return 11 end
      if c.chunkSplit and #bytes > c.chunkSplit then
        local pos = 1
        while pos <= #bytes do
          rc.inbox[#rc.inbox + 1] = bytes:sub(pos, pos + c.chunkSplit - 1)
          pos = pos + c.chunkSplit
        end
      else
        rc.inbox[#rc.inbox + 1] = bytes
      end
      return SteamTransport.EResultOK
    end

    function api.recv_messages(connId, maxCount)
      local c = fabric.conns[connId]
      if not c or #c.inbox == 0 then return {} end
      local out = {}
      local n = math.min(maxCount or 32, #c.inbox)
      for _ = 1, n do
        out[#out + 1] = table.remove(c.inbox, 1)
      end
      return out
    end

    function api.close_connection(connId, reason, debug)
      local c = fabric.conns[connId]
      if not c then return false end
      local prev = c.state
      c.state = SteamTransport.STATE_CLOSED_BY_PEER
      local rc = c.remoteConn and fabric.conns[c.remoteConn]
      if rc and rc.state ~= SteamTransport.STATE_CLOSED_BY_PEER then
        rc.state = SteamTransport.STATE_CLOSED_BY_PEER
        rc.owner.connEvents[#rc.owner.connEvents + 1] = {
          conn = rc.id, listenSocket = rc.listenSocket or 0,
          oldState = prev, state = SteamTransport.STATE_CLOSED_BY_PEER, stateName = "closed_by_peer",
          remoteSteamId64 = rc.remoteId, endReason = reason or 0, endDebug = debug or "peer_closed",
        }
      end
      return true
    end

    function api.connection_info(connId)
      local c = fabric.conns[connId]
      if not c then return { ok = false } end
      return {
        ok = true, conn = connId, state = c.state,
        stateName = c.state == 3 and "connected" or (c.state == 1 and "connecting" or "closed_by_peer"),
        remoteSteamId64 = c.remoteId, pingMs = c.pingMs or 25,
        relayPop = c.relayPop or "hkg", remotePop = "sgp", usingRelay = true,
      }
    end

    peer.api = api
    return peer
  end

  return fabric
end

-- Minimal authority fake game for Server.live / Server.liveSteam
local function makeFakeGame(maxPlayers)
  local session = Session.new("serve", maxPlayers or 4)
  local inputs = {}
  local game = {
    session = session,
    inputs = inputs,
    inputSequences = {},
  }
  function game:RouteBoundary(seat, msg)
    inputs[#inputs + 1] = { seat = seat, msg = msg }
    if msg and msg.t == "E_POSE" and msg.env and type(msg.env.viewTick) == "number" then
      self.inputSequences[seat] = msg.env.viewTick
    else
      self.inputSequences[seat] = (self.inputSequences[seat] or 0) + 1
    end
    return true
  end
  function game:SampleIntent()
    return { move = { x = 0, y = 0 }, aimAngle = 0, holds = {}, actions = {} }
  end
  function game:ReadActors()
    local heroes = {}
    for seat, slot in pairs(self.session.slots) do
      if Session.slotOnline(slot) then
        heroes[#heroes + 1] = { id = 100 + seat, playerId = seat, name = slot.name, x = 500 + seat * 10, y = 400, hp = 50, maxHp = 50, alive = true }
      end
    end
    return { room = { name = "Hub_Main", id = 1 }, heroes = heroes, enemies = {} }
  end
  function game:ViewSnapshot(actors, tick, acks)
    local cap = Session.capacity(self.session)
    local ackArr, hudArr = {}, {}
    for s = 1, cap do
      ackArr[s] = (acks and acks[s]) or 0
      hudArr[s] = false
    end
    return Messages.snap2(tick, tick * 0.05,
      { name = actors.room.name, inst = actors.room.id, exits = false, combat = false },
      ackArr, {}, hudArr)
  end
  function game:ViewEvents() return {} end
  function game:JoinFacts() return { hub = true, fresh = true } end
  function game:ReadLocalInput() return { moveX = 1, moveY = 0, buttons = 0 } end
  return game
end

-- Minimal loopback mock TCP socket pair for dual TCP + Steam authority test
local function newMockTcpFabric()
  local listenQueue = {}
  local clockVal = 2000
  local function wire(self, other)
    function self:settimeout() return true end
    function self:getpeername() return "127.0.0.1", 27780 end
    function self:send(data)
      if self.closed or other.closed then return nil, "closed" end
      other.buf = other.buf .. data
      return #data
    end
    function self:receive(n)
      if #self.buf >= n then
        local out = self.buf:sub(1, n)
        self.buf = self.buf:sub(n + 1)
        return out
      end
      if self.closed or other.closed then
        if #self.buf > 0 then local out = self.buf; self.buf = ""; return nil, "closed", out end
        return nil, "closed"
      end
      if #self.buf > 0 then local out = self.buf; self.buf = ""; return nil, "timeout", out end
      return nil, "timeout"
    end
    function self:close() self.closed = true end
  end
  local sockApi = {}
  function sockApi.gettime() return clockVal end
  function sockApi.select(_, w) return {}, w end
  function sockApi.tcp()
    local s = {}
    function s:bind() return true end
    function s:listen() return true end
    function s:settimeout() return true end
    function s:getsockname() return "127.0.0.1", 27780 end
    function s:accept()
      if #listenQueue == 0 then return nil, "timeout" end
      return table.remove(listenQueue, 1)
    end
    function s:connect()
      local srv = { buf = "", closed = false }
      self.buf, self.closed = "", false
      wire(self, srv); wire(srv, self)
      listenQueue[#listenQueue + 1] = srv
      return true
    end
    function s:close() self.closed = true end
    return s
  end
  return sockApi
end

-- ============================================================================
-- TESTS
-- ============================================================================

test("1. zero-Steam graceful degradation (native absent or offline)", function()
  eq(SteamTransport.native(nil), nil, "no rom.data.h2t_steam_* -> nil")
  local listener, lerr = SteamTransport.listen(nil, 0)
  eq(listener, nil); eq(lerr, "steam unavailable")
  local stream, cerr = SteamTransport.connect(nil, "76561198012345678", 0)
  eq(stream, nil); eq(cerr, "steam unavailable")

  local lobby = SteamLobby.new({})
  eq(lobby:available(), false)
  eq(lobby:localUser().available, false)
  eq(lobby:identityName("LocalHero"), "LocalHero", "fallback playerName when Steam absent")
  local okCreate, errCreate = lobby:create(4, "friends_only")
  eq(okCreate, false); eq(errCreate, "steam unavailable")
  local okInv, errInv = lobby:openInviteDialog()
  eq(okInv, false); eq(errInv, "steam unavailable")
  eq(#lobby:poll(), 0)
  local st = lobby:status()
  eq(st.available, false); eq(st.state, "unavailable")

  -- Authority Server.live still listens cleanly over TCP even with steamEnabled + Steam absent.
  local game = makeFakeGame(4)
  local tcpApi = newMockTcpFabric()
  local server = assert(Server.live(tcpApi, 27780, game, "127.0.0.1", { enabled = true }))
  eq(server:port(), 27780)
  eq(server.steamListener, nil)
  eq(server.steamError, "steam unavailable")
  server:close()
end)

test("2. rom.data h2t_steam_* adapter normalization and name sanitization", function()
  local fakeRomData = {
    h2t_steam_available = function() return true end,
    h2t_steam_local_user = function() return { available = true, steamId64 = "76561198012345678", name = "  Star\nCat\t  ", appId = 1145350 } end,
  }
  local adapted = SteamTransport.native(fakeRomData)
  assert(adapted and adapted.available() == true)
  local lobby = SteamLobby.new({ api = fakeRomData })
  eq(lobby:identityName("Fallback"), "Star Cat", "control chars stripped and trimmed")
  eq(SteamLobby.sanitizeName("   \r\n  ", "Melinoe"), "Melinoe", "blank steam name falls back")
  local longName = SteamLobby.sanitizeName(string.rep("A", 100), "Mel")
  assert(#longName <= 64 and Messages.validPlayerName(longName), "long name clamped to <=64 bytes")

  -- UTF-8 Chinese name containing 0x90 ('向' = E5 90 91) must NOT trip UCRT %c / iscntrl(0x90) == true
  local zhName = "\233\155\182\229\159\186\231\161\128\230\150\176\230\137\139\229\144\145\229\175\188" -- "零基础新手向导"
  eq(Messages.validPlayerName(zhName), true, "validPlayerName accepts UTF-8 Chinese name with 0x90 bytes")
  eq(SteamLobby.sanitizeName(zhName, "Player"), zhName, "sanitizeName preserves UTF-8 Chinese name intact")
  eq(Messages.validPlayerName("a\0b"), false, "NUL still rejected")
  eq(Messages.validPlayerName("a\nb"), false, "LF still rejected")
  eq(Messages.validPlayerName("a\rb"), false, "CR still rejected")
  eq(Messages.validPlayerName("a\031b"), false, "0x1F still rejected")
  eq(Messages.validPlayerName("a\127b"), false, "DEL (0x7F) still rejected")
  eq(SteamLobby.sanitizeName("\0\233\155\182\n\229\144\145\031\229\175\188\127", "Fallback"),
    "\233\155\182 \229\144\145 \229\175\188", "sanitizeName strips ASCII control chars while keeping UTF-8")
end)

test("3. host creates lobby, publishes metadata, opens native invite dialog, tracks members", function()
  local fabric = newSteamFabric()
  local hostPeer = fabric:newPeer("76561198011111111", "HostMel")
  local lobby = SteamLobby.new({ api = hostPeer.api, version = "0.2.0", virtualPort = 3, maxPlayers = 4 })

  assert(lobby:create(4, "friends_only"))
  eq(lobby.state, "creating")
  assert(hostPeer.relayInited, "init_relay triggered on create")

  local evs = lobby:poll()
  eq(#evs, 1); eq(evs[1].type, "lobby_created")
  eq(lobby.state, "hosting")
  eq(lobby.role, "host")
  assert(lobby.lobbyId ~= nil)
  eq(hostPeer.api.get_lobby_data(lobby.lobbyId, "h2t_ver"), "0.2.0")
  eq(hostPeer.api.get_lobby_data(lobby.lobbyId, "h2t_host"), "76561198011111111")
  eq(hostPeer.api.get_lobby_data(lobby.lobbyId, "h2t_vport"), "3")
  eq(hostPeer.api.get_lobby_data(lobby.lobbyId, "h2t_state"), "open")

  assert(lobby:openInviteDialog())
  eq(#hostPeer.inviteDialogCalls, 1)
  eq(hostPeer.inviteDialogCalls[1], lobby.lobbyId)

  assert(lobby:setSessionState("in_run"))
  eq(hostPeer.api.get_lobby_data(lobby.lobbyId, "h2t_state"), "in_run")

  local st = lobby:status()
  eq(st.available, true)
  eq(st.lobbyId, lobby.lobbyId)
  eq(st.relay.status, "current")
  eq(#st.members, 1)
  eq(st.members[1].steamId64, "76561198011111111")
  eq(st.members[1].owner, true)
end)

test("4. guest accepts GameLobbyJoinRequested_t and cold-start +connect_lobby (including delayed lobby_data_update)", function()
  local fabric = newSteamFabric()
  local hostPeer = fabric:newPeer("76561198011111111", "HostMel")
  local guestPeer = fabric:newPeer("76561198022222222", "GuestNem")

  local hostLobby = SteamLobby.new({ api = hostPeer.api, version = "0.2.0", virtualPort = 5 })
  assert(hostLobby:create(4, "friends_only"))
  hostLobby:poll()

  -- Case A: runtime GameLobbyJoinRequested_t
  local joined = {}
  local guestLobby = SteamLobby.new({
    api = guestPeer.api,
    onJoinHost = function(hostId, vport, lid, meta)
      joined[#joined + 1] = { hostId = hostId, vport = vport, lid = lid, ver = meta.version }
    end,
  })
  guestPeer.events[#guestPeer.events + 1] = {
    type = "game_lobby_join_requested", lobbyId = hostLobby.lobbyId, userId = hostPeer.steamId64, ok = true,
  }
  guestLobby:poll() -- triggers join_lobby
  eq(guestLobby.state, "joining")
  guestLobby:poll() -- consumes lobby_enter -> resolves host metadata
  eq(guestLobby.state, "joined")
  eq(#joined, 1)
  eq(joined[1].hostId, "76561198011111111")
  eq(joined[1].vport, 5)
  eq(joined[1].lid, hostLobby.lobbyId)
  eq(joined[1].ver, "0.2.0")

  -- Case B: cold-start +connect_lobby with delayed metadata replication
  local guest2Peer = fabric:newPeer("76561198033333333", "ColdGuest")
  local rawLobbyId = "109775241000009999"
  fabric.lobbies[rawLobbyId] = {
    id = rawLobbyId, owner = hostPeer.steamId64, maxMembers = 4, lobbyType = "private",
    data = {}, members = { { steamId64 = hostPeer.steamId64, name = "HostMel", owner = true } },
  }
  local joined2 = {}
  local guest2Lobby = SteamLobby.new({
    api = guest2Peer.api,
    onJoinHost = function(hostId, vport, lid) joined2[#joined2 + 1] = { hostId = hostId, vport = vport, lid = lid } end,
  })
  guest2Peer.events[#guest2Peer.events + 1] = { type = "connect_lobby_arg", lobbyId = rawLobbyId, ok = true }
  guest2Lobby:poll() -- triggers join
  guest2Lobby:poll() -- lobby_enter arrives before metadata
  eq(guest2Lobby.waitingHostData, true)
  eq(#joined2, 0)

  -- Metadata replicates -> lobby_data_update fires
  fabric.lobbies[rawLobbyId].data.h2t_host = hostPeer.steamId64
  fabric.lobbies[rawLobbyId].data.h2t_vport = "2"
  fabric.lobbies[rawLobbyId].data.h2t_state = "open"
  guest2Peer.events[#guest2Peer.events + 1] = { type = "lobby_data_update", lobbyId = rawLobbyId, ok = true }
  guest2Lobby:poll()
  eq(guest2Lobby.waitingHostData, false)
  eq(#joined2, 1)
  eq(joined2[1].hostId, hostPeer.steamId64)
  eq(joined2[1].vport, 2)
end)

test("5. SDR bidirectional multi-frame, large payload, backpressure coalescing & dual TCP+Steam authority", function()
  local fabric = newSteamFabric()
  local hostPeer = fabric:newPeer("76561198011111111", "HostAuthority")
  local guestPeer = fabric:newPeer("76561198022222222", "SteamFriend")
  local tcpApi = newMockTcpFabric()
  local game = makeFakeGame(4)

  -- Authority listens on BOTH local TCP (27780) and Steam SDR (vport=0) simultaneously!
  local server = assert(Server.live(tcpApi, 27780, game, "127.0.0.1", { enabled = true, api = hostPeer.api, virtualPort = 0 }))
  assert(server.steamListener ~= nil, "Steam P2P listener attached alongside TCP")

  -- Local loopback host player joins over TCP -> gets Seat 1
  local localView = View.new()
  local localClient = assert(Client.connect(tcpApi, 27780, "LocalHost", "127.0.0.1", false, localView))
  server:poll()
  localClient:poll()
  eq(localClient.playerId, 1, "local TCP client seated at seat 1")

  -- Remote Steam friend accepts invite and joins over SDR -> gets Seat 2
  local hostLobby = SteamLobby.new({ api = hostPeer.api, version = "0.2.0", virtualPort = 0 })
  assert(hostLobby:create(4, "friends_only"))
  hostLobby:poll()

  local guestLobby = SteamLobby.new({ api = guestPeer.api })
  local guestPlay = Play.new({ gettime = function() return fabric:clock() end }, {
    playerName = "FallbackGuest", connectSeconds = 10, welcomeSeconds = 20, steamVirtualPort = 0,
  }, nil, { api = guestPeer.api, lobby = guestLobby })

  guestPeer.events[#guestPeer.events + 1] = { type = "game_lobby_join_requested", lobbyId = hostLobby.lobbyId, userId = hostPeer.steamId64, ok = true }
  guestPlay:step(game, false) -- polls invite -> join_lobby
  guestPlay:step(game, false) -- polls lobby_enter -> joinSteamHost -> connectSteam (STATE_CONNECTING)
  assert(guestPlay.steamTarget ~= nil and guestPlay.steamTarget.hostSteamId64 == hostPeer.steamId64)

  -- Server accepts incoming SDR connection, completes handshake, sends welcome
  server:poll()
  guestPlay:step(game, false) -- pollConnect sees CONNECTED -> flushes hello
  server:poll()               -- processes hello -> sends welcome
  guestPlay:step(game, false) -- receives welcome -> sends input seq=1
  eq(guestPlay.connection, "joined")
  eq(guestPlay.seat, 2, "remote Steam SDR friend seated at seat 2 alongside TCP seat 1")
  eq(game.session.slots[2].name, "SteamFriend", "Steam persona name bound to seat identity")

  -- Bidirectional step: host ticks, broadcasts snap2 to BOTH TCP seat 1 and Steam SDR seat 2
  local stepRes = assert(server:step(1))
  assert(stepRes.actors and #stepRes.actors.heroes == 2)
  localClient:poll()
  guestPlay:step(game, false)
  assert(#localView.snaps >= 1, "TCP peer received snap2")
  assert(#guestPlay.view.snaps >= 1, "Steam SDR peer received snap2")
  assert(#game.inputs >= 1 and game.inputs[1].seat == 2, "authority received Steam friend input")

  -- Large payload (~45 KB closure) split into 4 KB SDR chunks + multi-frame coalescing test
  local steamPeer
  for _, p in ipairs(server.peers) do if p.transport == "steam" then steamPeer = p end end
  assert(steamPeer ~= nil)
  local rawConn = fabric.conns[steamPeer.stream.conn]
  rawConn.chunkSplit = 4096 -- force wire fragmentation across 12+ SDR messages!

  local bigText = string.rep("0123456789abcdef", 2800) -- 44,800 bytes
  assert(steamPeer.stream:send(Messages.closurePart(7, 1, 1, bigText)))
  steamPeer.stream:flush()
  guestPlay.client:poll()
  eq(guestPlay.client.closureText, bigText, "44.8 KB fragmented SDR frame reassembled byte-for-byte")
  rawConn.chunkSplit = nil

  -- Backpressure coalescing: block SDR sends (EResultLimitExceeded = 25), enqueue 4 Lane 1 BinWire snap ticks + Lane 0 ev2
  local BinWire = env.import("protocol/bin_wire.lua")
  local lane1Codec = steamPeer.lane1Codec or BinWire.newPeerSnapCodec()
  rawConn.blockSend = true
  for tick = 10, 13 do
    local pkt = assert(BinWire.encodeDelta(lane1Codec, tick, {
      entities = {},
      time = tick * 0.05,
      roomInst = 1,
      ack = { 0, 0, 0, 0 },
    }, 0))
    assert(steamPeer.stream:sendEncoded("lane1_snap", pkt, tick, { lane = SteamTransport.LANE_SNAPSHOT }))
    assert(steamPeer.stream:send(Messages.ev2(tick, { { k = "anim", e = "1:p1", clip = "MelinoeIdle" } }), { lane = SteamTransport.LANE_EVENT }))
    steamPeer.stream:flush()
  end
  eq(steamPeer.stream.replaced, 3, "3 stale snap2 ticks coalesced under SDR backpressure")
  eq(steamPeer.stream.closed, nil, "EResultLimitExceeded must NOT close SDR stream")
  rawConn.blockSend = false
  steamPeer.stream:flush()
  local batch = assert(guestPlay.client:poll())
  local kinds = {}
  for _, item in ipairs(batch) do kinds[#kinds + 1] = item.kind .. item.msg.tick end
  eq(table.concat(kinds, ","), "ev210,ev211,ev212,ev213,snap213", "Lane 0 events ordered first, only newest Lane 1 snap2 delivered")

  -- Connection info readback (ping + relay POP)
  local info = steamPeer.stream:info()
  assert(info and info.ok and info.usingRelay and info.relayPop == "hkg" and info.pingMs == 28)

  localClient:close()
  guestPlay.client:close()
  server:close()
end)

test("6. SDR disconnect, reconnect to reserved seat, and host lobby leave cleanup", function()
  local fabric = newSteamFabric()
  local hostPeer = fabric:newPeer("76561198011111111", "HostCat")
  local guestPeer = fabric:newPeer("76561198022222222", "GuestCat")
  local game = makeFakeGame(4)
  local server = assert(Server.liveSteam(hostPeer.api, 0, game, function() return fabric:clock() end))

  local hostLobby = SteamLobby.new({ api = hostPeer.api, version = "0.2.0", virtualPort = 0 })
  assert(hostLobby:create(4, "friends_only")); hostLobby:poll()
  local guestLobby = SteamLobby.new({ api = guestPeer.api })
  local guestPlay = Play.new({ gettime = function() return fabric:clock() end }, {
    playerName = "Fallback", connectSeconds = 10, welcomeSeconds = 20,
  }, nil, { api = guestPeer.api, lobby = guestLobby })
  guestPeer.events[#guestPeer.events + 1] = { type = "connect_lobby_arg", lobbyId = hostLobby.lobbyId, ok = true }
  guestPlay:step(game, false); guestPlay:step(game, false)
  server:poll(); guestPlay:step(game, false); server:poll(); guestPlay:step(game, false)
  eq(guestPlay.seat, 1)
  eq(game.session.slots[1].connectionGeneration, 1)

  -- Simulate abrupt peer disconnect on SDR
  local clientConn = guestPlay.client.transport.conn
  guestPeer.api.close_connection(clientConn, 1001, "network_drop")
  server:poll() -- receives closed_by_peer -> releases seat 1 offline
  eq(Session.online(game.session, 1), false, "seat marked offline on SDR closed_by_peer")

  -- Guest detects closed stream -> enters retrying -> after 1s reconnects over SDR and reclaims seat 1!
  guestPlay:step(game, false)
  eq(guestPlay.connection, "retrying")
  fabric.now = fabric.now + 2
  guestPlay:step(game, false) -- reconnects via steamTarget
  server:poll()
  guestPlay:step(game, false)
  server:poll()
  guestPlay:step(game, false)
  eq(guestPlay.connection, "joined")
  eq(guestPlay.seat, 1, "reconnected Steam friend reclaimed reserved seat 1")
  eq(game.session.slots[1].connectionGeneration, 2, "connectionGeneration incremented on reconnect")

  -- Host leaves lobby -> metadata marked closed & guest detects hostLeft
  hostLobby:leave()
  eq(hostLobby.state, "idle")
  eq(hostLobby.lobbyId, nil)
  guestPeer.events[#guestPeer.events + 1] = { type = "lobby_data_update", lobbyId = guestLobby.lobbyId, ok = true }
  guestLobby:poll()
  eq(guestLobby.hostLeft, true, "guest detects host closed lobby")

  guestPlay.client:close()
  server:close()
end)

test("7. authority Web /api/status steam block and POST /api/steam endpoints", function()
  local fabric = newSteamFabric()
  local hostPeer = fabric:newPeer("76561198011111111", "WebHost")
  local game = makeFakeGame(4)
  local control = Menu.new(game.session)
  local server = assert(Server.liveSteam(hostPeer.api, 0, game, function() return fabric:clock() end))
  local lobby = SteamLobby.new({ api = hostPeer.api, version = "0.2.0", virtualPort = 0 })

  -- Instantiate Web without binding a real port (unit test handleRequest directly)
  local web = Web.listen(nil, {
    enabled = false, game = game, control = control, server = server,
    steamLobby = lobby, config = Config, clock = function() return 100 end,
  })

  local function parseHttp(raw)
    local sep = assert(raw:find("\r\n\r\n", 1, true))
    local status = tonumber(raw:match("^HTTP/1%.[01] (%d+)"))
    local body = raw:sub(sep + 4)
    return status, assert(Web.jsonDecode(body))
  end

  local stCode, stDoc = parseHttp(web:handleRequest("GET", "/api/status", {}, "", 100))
  eq(stCode, 200)
  eq(stDoc.steam.available, true)
  eq(stDoc.steam.listening, true)
  eq(stDoc.steam.user.steamId64, "76561198011111111")

  -- Create lobby via POST /api/steam
  local hdrs = { ["content-type"] = "application/json", host = "127.0.0.1:27781", origin = "http://127.0.0.1:27781" }
  local cCode, cDoc = parseHttp(web:handleRequest("POST", "/api/steam", hdrs, '{"action":"create_lobby","lobbyType":"friends_only"}', 101))
  eq(cCode, 200); eq(cDoc.ok, true)
  lobby:poll()

  -- Invite dialog via POST /api/steam
  local iCode, iDoc = parseHttp(web:handleRequest("POST", "/api/steam", hdrs, '{"action":"invite"}', 102))
  eq(iCode, 200); eq(iDoc.ok, true)
  eq(#hostPeer.inviteDialogCalls, 1)

  -- Cross-origin rejected with 403
  local xCode, _ = parseHttp(web:handleRequest("POST", "/api/steam", {
    ["content-type"] = "application/json", host = "127.0.0.1:27781", origin = "https://evil.example",
  }, '{"action":"invite"}', 103))
  eq(xCode, 403, "cross-origin POST /api/steam forbidden")

  -- Leave lobby via POST /api/steam
  local lCode, lDoc = parseHttp(web:handleRequest("POST", "/api/steam", hdrs, '{"action":"leave_lobby"}', 104))
  eq(lCode, 200); eq(lDoc.ok, true)
  eq(lobby.lobbyId, nil)

  server:close()
end)

test("8. D040 Gate.PLATFORM 5-entry isolation preserved with Steam Lobby + SDR active", function()
  local expectedPlatform = {
    UnlockAchievement = true,
    SetRichPresence = true,
    SendProgressionEvents = true,
    ClipEvent = true,
    LoadCheckpoint = true,
  }
  eq(#Gate.PLATFORM, 5, "Gate.PLATFORM must keep all 5 entries")
  for _, name in ipairs(Gate.PLATFORM) do
    assert(expectedPlatform[name], "unexpected/missing Gate.PLATFORM entry: " .. tostring(name))
  end

  -- Install Guest Gate on a mock stock global table and confirm all 5 are still refused!
  local called = {}
  local g = {}
  for name in pairs(expectedPlatform) do
    g[name] = function(...) called[name] = (called[name] or 0) + 1 end
  end
  local gateState = Gate.new()
  Gate.install(gateState, g, "test")

  -- Even while Steam Lobby & SDR transport are active on this guest, all 5 Gate.PLATFORM calls stay blocked!
  local fabric = newSteamFabric()
  local guestPeer = fabric:newPeer("76561198022222222", "GuestD040")
  local lobby = SteamLobby.new({ api = guestPeer.api })
  assert(lobby:available())
  for name in pairs(expectedPlatform) do
    g[name]("arg")
    eq(called[name], nil, "D040 Gate.PLATFORM stock " .. name .. " must NEVER execute")
    eq(gateState.rejected[name], 1, "D040 Gate.PLATFORM " .. name .. " must be counted as rejected")
  end
  Gate.uninstall(gateState, g)

  -- Static audit: native Steam bridge headers must NEVER bind forbidden platform APIs or ManualDispatch.
  local f = assert(io.open("native/steam-bridge/steam_abi.hpp", "rb"))
  local abiSrc = assert(f:read("*a"))
  f:close()
  local codeOnly = abiSrc:gsub("//[^\n]*", "")
  for _, forbidden in ipairs({
    "SteamAPI_ISteamFriends_SetRichPresence",
    "SteamAPI_ISteamUserStats_",
    "SteamAPI_ISteamTimeline_",
    "SteamAPI_ISteamRemoteStorage_",
    "SteamAPI_ManualDispatch_Init",
    "SteamAPI_ManualDispatch_RunFrame",
    "LoadLibrary",
  }) do
    assert(not codeOnly:find(forbidden, 1, true), "forbidden symbol found in steam_abi.hpp: " .. forbidden)
  end
end)

print(string.format("\nsteam_invite: %d passed, %d failed", passed, failures))
if failures > 0 then os.exit(1) end
