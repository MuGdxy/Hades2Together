-- Steam Lobby & Friends Invite state machine (D108).
--
-- Responsibilities:
--   * Host creates a Steam Lobby (friends_only / private / public), publishes
--     H2T metadata (h2t_ver, h2t_host, h2t_vport, h2t_state), and opens the
--     native Steam Friends Invite Overlay Dialog.
--   * Guest handles both runtime GameLobbyJoinRequested_t callbacks and
--     cold-start `+connect_lobby <lobbyId>` launch arguments, joins the lobby,
--     reads host SteamID64 + virtual port metadata, and invokes onJoinHost().
--   * Binds Steam persona name / SteamID64 to H2T player identity while
--     degrading 100% transparently to fallbackName when Steam is unavailable.
--   * Strictly respects D040 Gate.PLATFORM: never calls SetRichPresence,
--     achievements, timeline clips, or cloud saves.

local Messages = import("protocol/messages.lua")
local SteamTransport = import("net/steam_transport.lua")

local SteamLobby = {
  STATE_SCHEMA = 1,
  KEY_VER = "h2t_ver",
  KEY_HOST = "h2t_host",
  KEY_VPORT = "h2t_vport",
  KEY_STATE = "h2t_state",
  LOBBY_TYPES = {
    friends_only = true,
    private = true,
    public = true,
  },
}
SteamLobby.__index = SteamLobby

local function validLobbyId(value)
  if type(value) ~= "string" then return false end
  return value:match("^[1-9]%d*$") ~= nil and #value >= 5 and #value <= 20
end

-- Produces a protocol-safe player name (Messages.validPlayerName: <=64 bytes,
-- no control characters, non-blank) from a Steam persona name or fallback.
function SteamLobby.sanitizeName(raw, fallback)
  local candidate = type(raw) == "string" and raw or ""
  candidate = candidate:gsub("[%z\1-\31\127]", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #candidate > 64 then
    candidate = candidate:sub(1, 64):gsub("%s+$", "")
  end
  if Messages.validPlayerName(candidate) then
    return candidate
  end
  local fb = type(fallback) == "string" and fallback or "Player"
  fb = fb:gsub("[%z\1-\31\127]", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #fb > 64 then fb = fb:sub(1, 64) end
  if Messages.validPlayerName(fb) then return fb end
  return "Player"
end

function SteamLobby.new(opts)
  opts = opts or {}
  local api = SteamTransport.native(opts.api)
  return setmetatable({
    api = api,
    version = tostring(opts.version or "0.0.1"),
    virtualPort = type(opts.virtualPort) == "number" and math.floor(opts.virtualPort) or SteamTransport.DEFAULT_VPORT,
    maxPlayers = type(opts.maxPlayers) == "number" and math.floor(opts.maxPlayers) or 4,
    lobbyType = SteamLobby.LOBBY_TYPES[opts.lobbyType] and opts.lobbyType or "friends_only",
    onJoinHost = opts.onJoinHost,
    onEvent = opts.onEvent,
    state = "idle", -- idle | creating | hosting | joining | joined | error
    role = nil, -- host | guest | nil
    lobbyId = nil,
    hostSteamId64 = nil,
    hostVirtualPort = nil,
    hostVersion = nil,
    sessionState = "open",
    waitingHostData = false,
    hostLeft = false,
    members = {},
    lastError = nil,
    relay = nil,
  }, SteamLobby)
end

function SteamLobby:apiTable()
  if not self.api then
    self.api = SteamTransport.native()
  end
  return self.api
end

function SteamLobby:available()
  local api = self:apiTable()
  return api ~= nil and type(api.available) == "function" and api.available() == true
end

function SteamLobby:localUser()
  if not self:available() then
    return { available = false }
  end
  local api = self:apiTable()
  if type(api.local_user) ~= "function" then
    return { available = false }
  end
  local u = api.local_user()
  if type(u) ~= "table" or not u.available then
    return { available = false }
  end
  return u
end

function SteamLobby:steamId64()
  local u = self:localUser()
  if u.available and SteamTransport.validSteamId64(u.steamId64) then
    return u.steamId64
  end
  return nil
end

function SteamLobby:identityName(fallbackName)
  local u = self:localUser()
  if u.available and type(u.name) == "string" and u.name ~= "" then
    return SteamLobby.sanitizeName(u.name, fallbackName)
  end
  return SteamLobby.sanitizeName(fallbackName, "Player")
end

function SteamLobby:initRelay()
  if not self:available() then return false, "steam unavailable" end
  local api = self:apiTable()
  if type(api.init_relay) ~= "function" then return false, "init_relay unavailable" end
  local ok = api.init_relay() == true
  self:refreshRelay()
  return ok
end

function SteamLobby:refreshRelay()
  if not self:available() then
    self.relay = { available = false, status = "unavailable" }
    return self.relay
  end
  local api = self:apiTable()
  if type(api.relay_status) == "function" then
    self.relay = api.relay_status()
  end
  return self.relay or { available = false, status = "unknown" }
end

function SteamLobby:refreshMembers()
  if not self.lobbyId or not self:available() then
    self.members = {}
    return self.members
  end
  local api = self:apiTable()
  if type(api.lobby_members) == "function" then
    self.members = api.lobby_members(self.lobbyId) or {}
  end
  return self.members
end

function SteamLobby:publishHostMetadata()
  if self.role ~= "host" or not self.lobbyId or not self:available() then
    return false
  end
  local api = self:apiTable()
  if type(api.set_lobby_data) ~= "function" then return false end
  local user = self:localUser()
  local hostId = user.steamId64 or ""
  self.hostSteamId64 = hostId
  self.hostVirtualPort = self.virtualPort
  self.hostVersion = self.version
  api.set_lobby_data(SteamLobby.KEY_VER, self.version, self.lobbyId)
  api.set_lobby_data(SteamLobby.KEY_HOST, hostId, self.lobbyId)
  api.set_lobby_data(SteamLobby.KEY_VPORT, tostring(self.virtualPort), self.lobbyId)
  api.set_lobby_data(SteamLobby.KEY_STATE, self.sessionState or "open", self.lobbyId)
  return true
end

function SteamLobby:create(maxPlayers, lobbyType)
  if not self:available() then
    self.lastError = "steam unavailable"
    return false, self.lastError
  end
  local api = self:apiTable()
  if type(api.create_lobby) ~= "function" then
    self.lastError = "create_lobby unavailable"
    return false, self.lastError
  end
  if self.lobbyId then
    self:leave()
  end
  local cap = type(maxPlayers) == "number" and math.floor(maxPlayers) or self.maxPlayers
  if cap < 1 then cap = 1 elseif cap > 16 then cap = 16 end
  local kind = SteamLobby.LOBBY_TYPES[lobbyType] and lobbyType or self.lobbyType
  self.maxPlayers = cap
  self.lobbyType = kind
  self.lastError = nil
  self.hostLeft = false
  self:initRelay()
  local ok = api.create_lobby(cap, kind)
  if not ok then
    self.state = "error"
    self.lastError = "create_lobby call failed"
    return false, self.lastError
  end
  self.state = "creating"
  self.role = "host"
  return true
end

function SteamLobby:join(lobbyId)
  if not validLobbyId(lobbyId) then
    self.lastError = "invalid lobbyId"
    return false, self.lastError
  end
  if not self:available() then
    self.lastError = "steam unavailable"
    return false, self.lastError
  end
  local api = self:apiTable()
  if type(api.join_lobby) ~= "function" then
    self.lastError = "join_lobby unavailable"
    return false, self.lastError
  end
  if self.lobbyId and self.lobbyId ~= lobbyId then
    self:leave()
  end
  self.lastError = nil
  self.hostLeft = false
  self:initRelay()
  local ok = api.join_lobby(lobbyId)
  if not ok then
    self.state = "error"
    self.lastError = "join_lobby call failed"
    return false, self.lastError
  end
  self.state = "joining"
  self.role = "guest"
  self.pendingLobbyId = lobbyId
  return true
end

function SteamLobby:leave()
  local oldLobby = self.lobbyId
  if oldLobby and self:available() then
    local api = self:apiTable()
    if self.role == "host" and type(api.set_lobby_data) == "function" then
      pcall(api.set_lobby_data, SteamLobby.KEY_STATE, "closed", oldLobby)
    end
    if type(api.leave_lobby) == "function" then
      pcall(api.leave_lobby, oldLobby)
    end
  end
  self.lobbyId = nil
  self.pendingLobbyId = nil
  self.role = nil
  self.state = "idle"
  self.hostSteamId64 = nil
  self.hostVirtualPort = nil
  self.hostVersion = nil
  self.waitingHostData = false
  self.hostLeft = false
  self.members = {}
  return true
end

function SteamLobby:openInviteDialog()
  if not self:available() then
    return false, "steam unavailable"
  end
  if not self.lobbyId then
    return false, "no active lobby"
  end
  local api = self:apiTable()
  if type(api.open_invite_dialog) ~= "function" then
    return false, "open_invite_dialog unavailable"
  end
  local ok = api.open_invite_dialog(self.lobbyId) == true
  if not ok then return false, "open_invite_dialog failed" end
  return true
end

function SteamLobby:setSessionState(newState)
  if type(newState) ~= "string" or newState == "" then return false end
  self.sessionState = newState
  if self.role == "host" and self.lobbyId and self:available() then
    local api = self:apiTable()
    if type(api.set_lobby_data) == "function" then
      return api.set_lobby_data(SteamLobby.KEY_STATE, newState, self.lobbyId) == true
    end
  end
  return false
end

local function readLobbyMetadata(self, lobbyId)
  local api = self:apiTable()
  if not api or type(api.get_lobby_data) ~= "function" then return {} end
  local host = api.get_lobby_data(lobbyId, SteamLobby.KEY_HOST) or ""
  local vportStr = api.get_lobby_data(lobbyId, SteamLobby.KEY_VPORT) or ""
  local ver = api.get_lobby_data(lobbyId, SteamLobby.KEY_VER) or ""
  local st = api.get_lobby_data(lobbyId, SteamLobby.KEY_STATE) or ""
  local vport = tonumber(vportStr)
  return {
    host = host ~= "" and host or nil,
    virtualPort = (vport and vport >= 0 and vport % 1 == 0) and vport or SteamTransport.DEFAULT_VPORT,
    version = ver ~= "" and ver or nil,
    state = st ~= "" and st or nil,
  }
end

local function tryResolveGuestHost(self)
  if self.role ~= "guest" or not self.lobbyId then return false end
  local meta = readLobbyMetadata(self, self.lobbyId)
  self.hostVersion = meta.version
  if meta.state == "closed" then
    self.hostLeft = true
    return false
  end
  if not SteamTransport.validSteamId64(meta.host) then
    self.waitingHostData = true
    return false
  end
  local changed = (self.hostSteamId64 ~= meta.host) or (self.hostVirtualPort ~= meta.virtualPort) or self.waitingHostData
  self.hostSteamId64 = meta.host
  self.hostVirtualPort = meta.virtualPort
  self.waitingHostData = false
  if changed and type(self.onJoinHost) == "function" then
    pcall(self.onJoinHost, meta.host, meta.virtualPort, self.lobbyId, meta)
  end
  return true
end

function SteamLobby:poll()
  if not self:available() then
    return {}
  end
  local api = self:apiTable()
  if type(api.poll_events) ~= "function" then
    return {}
  end
  local events = api.poll_events() or {}
  for _, ev in ipairs(events) do
    local t = ev.type
    if t == "lobby_created" then
      if ev.ok and validLobbyId(ev.lobbyId) then
        self.lobbyId = ev.lobbyId
        self.role = "host"
        self.state = "hosting"
        self.lastError = nil
        self:publishHostMetadata()
        self:refreshMembers()
      else
        self.state = "error"
        self.role = nil
        self.lastError = "lobby_created failed:" .. tostring(ev.result)
      end
    elseif t == "game_lobby_join_requested" or t == "connect_lobby_arg" then
      if validLobbyId(ev.lobbyId) then
        self.lastInviteSource = t
        self.lastInviteFriendId = ev.userId
        self:join(ev.lobbyId)
      end
    elseif t == "lobby_enter" then
      if ev.ok and validLobbyId(ev.lobbyId) then
        self.lobbyId = ev.lobbyId
        self.pendingLobbyId = nil
        self.role = self.role == "host" and "host" or "guest"
        self.state = self.role == "host" and "hosting" or "joined"
        self.lastError = nil
        self:refreshMembers()
        if self.role == "guest" then
          tryResolveGuestHost(self)
        end
      else
        self.state = "error"
        self.lastError = "lobby_enter failed:" .. tostring(ev.result)
      end
    elseif t == "lobby_data_update" then
      if self.lobbyId and ev.lobbyId == self.lobbyId then
        if self.role == "guest" then
          tryResolveGuestHost(self)
        end
        self:refreshMembers()
      end
    elseif t == "lobby_chat_update" then
      if self.lobbyId and ev.lobbyId == self.lobbyId then
        self:refreshMembers()
        if self.role == "guest" and self.hostSteamId64 then
          local hostStillHere = false
          for _, m in ipairs(self.members) do
            if m.steamId64 == self.hostSteamId64 then hostStillHere = true; break end
          end
          if not hostStillHere then self.hostLeft = true end
        end
      end
    elseif t == "relay_status" then
      self:refreshRelay()
    end
    if type(self.onEvent) == "function" then
      pcall(self.onEvent, ev)
    end
  end
  return events
end

function SteamLobby:status()
  local avail = self:available()
  local user = avail and self:localUser() or { available = false }
  local relay = avail and self:refreshRelay() or { available = false, status = "unavailable" }
  local diag = nil
  if not avail and type(rom) == "table" and type(rom.data) == "table" and type(rom.data.h2t_steam_diag) == "function" then
    local okD, d = pcall(rom.data.h2t_steam_diag)
    if okD and type(d) == "table" then diag = d end
  end
  return {
    available = avail,
    state = avail and self.state or "unavailable",
    role = self.role,
    lobbyId = self.lobbyId,
    lobbyType = self.lobbyType,
    maxPlayers = self.maxPlayers,
    virtualPort = self.virtualPort,
    hostSteamId64 = self.hostSteamId64,
    hostVirtualPort = self.hostVirtualPort,
    hostVersion = self.hostVersion,
    sessionState = self.sessionState,
    hostLeft = self.hostLeft == true,
    user = user.available and { steamId64 = user.steamId64, name = user.name, appId = user.appId } or nil,
    relay = relay,
    members = self.members or {},
    lastError = self.lastError,
    diag = diag,
  }
end

return SteamLobby
