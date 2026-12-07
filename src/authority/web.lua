-- Built-in non-blocking HTTP status & ops server on the authority (D055).
-- Uses LuaSocket with timeout(0) and strict per-frame budgets so it never
-- stalls the game loop. Reads authoritative memory directly for GET /api/status
-- and dispatches POST /api/cmd through the same Menu/Console function as CLI (D037).

local Console = import("dev/console.lua")
local Menu = import("hack/menu.lua")
local Session = import("protocol/session.lua")
local Presence = import("protocol/presence.lua")
local Messages = import("protocol/messages.lua")
local UI = import("authority/web_ui.lua")
local NetTraffic = import("authority/net_traffic.lua")
local RingLog = import("authority/ring_log.lua")
local PartyVoice = import("multiplayer/party_voice.lua")

local Web = {
  STATE_SCHEMA = 1,
  MAX_REQUEST_BYTES = 16 * 1024,
  MAX_HEADER_BYTES = 8 * 1024,
  MAX_BODY_BYTES = 8 * 1024,
  CLIENT_TIMEOUT = 5.0,
  MAX_CLIENTS = 16,
  MAX_ACCEPTS_PER_STEP = 8,
  STEP_BUDGET_SECONDS = 0.004,
}
Web.__index = Web

local unpack = table.unpack or unpack
local ARRAY_MT = { __h2t_array = true }

function Web.array(list)
  list = type(list) == "table" and list or {}
  if getmetatable(list) == nil then
    setmetatable(list, ARRAY_MT)
  end
  return list
end

local function arr(list)
  return Web.array(list)
end

-- ---- JSON encoder & decoder (RFC 8259, Lua 5.2/5.3 compatible) -------------

local ESCAPES = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

local function encodeString(s)
  return '"' .. s:gsub('[%z\1-\31"\\]', function(c)
    return ESCAPES[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end

local function isArrayTable(t)
  if getmetatable(t) == ARRAY_MT then return true end
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return false end
    count = count + 1
  end
  return count > 0 and count == #t
end

local function encodeValue(value, depth, seen)
  if depth > 24 then return "null" end
  local kind = type(value)
  if value == nil then return "null" end
  if kind == "boolean" then return value and "true" or "false" end
  if kind == "number" then
    if value ~= value or value == math.huge or value == -math.huge then return "null" end
    if value == 0 then return "0" end
    if value == math.floor(value) and math.abs(value) < 4503599627370496 then
      return string.format("%.0f", value)
    end
    return string.format("%.17g", value)
  end
  if kind == "string" then return encodeString(value) end
  if kind ~= "table" then return "null" end
  if seen[value] then return "null" end
  seen[value] = true
  local out
  if isArrayTable(value) then
    local parts = {}
    for i = 1, #value do
      parts[i] = encodeValue(value[i], depth + 1, seen)
    end
    out = "[" .. table.concat(parts, ",") .. "]"
  else
    local keys = {}
    for k in pairs(value) do
      if type(k) == "string" or type(k) == "number" then
        keys[#keys + 1] = k
      end
    end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for _, k in ipairs(keys) do
      parts[#parts + 1] = encodeString(tostring(k)) .. ":" .. encodeValue(value[k], depth + 1, seen)
    end
    out = "{" .. table.concat(parts, ",") .. "}"
  end
  seen[value] = nil
  return out
end

function Web.jsonEncode(value)
  return encodeValue(value, 0, {})
end

local function utf8FromCodepoint(cp)
  if cp <= 0x7F then
    return string.char(cp)
  elseif cp <= 0x7FF then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
  elseif cp <= 0xFFFF then
    return string.char(
      0xE0 + math.floor(cp / 4096),
      0x80 + (math.floor(cp / 64) % 64),
      0x80 + (cp % 64)
    )
  elseif cp <= 0x10FFFF then
    return string.char(
      0xF0 + math.floor(cp / 262144),
      0x80 + (math.floor(cp / 4096) % 64),
      0x80 + (math.floor(cp / 64) % 64),
      0x80 + (cp % 64)
    )
  end
  return ""
end

local DECODE_ESCAPES = {
  ['"'] = '"',
  ["\\"] = "\\",
  ["/"] = "/",
  b = "\b",
  f = "\f",
  n = "\n",
  r = "\r",
  t = "\t",
}

local function decodeJsonAt(str, pos, depth)
  if depth > 16 then error("json nesting limit") end
  pos = str:match("^[ \t\r\n]*()", pos)
  local ch = str:sub(pos, pos)
  if ch == "" then error("unexpected end of json") end

  if ch == '"' then
    pos = pos + 1
    local out = {}
    while pos <= #str do
      local c = str:sub(pos, pos)
      if c == '"' then
        return table.concat(out), pos + 1
      elseif c == "\\" then
        local esc = str:sub(pos + 1, pos + 1)
        if esc == "" then error("unterminated escape") end
        if DECODE_ESCAPES[esc] then
          out[#out + 1] = DECODE_ESCAPES[esc]
          pos = pos + 2
        elseif esc == "u" then
          local hex = str:sub(pos + 2, pos + 5)
          if not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
            error("invalid unicode escape")
          end
          local cp = tonumber(hex, 16)
          pos = pos + 6
          if cp >= 0xD800 and cp <= 0xDBFF and str:sub(pos, pos + 1) == "\\u" then
            local hex2 = str:sub(pos + 2, pos + 5)
            local cp2 = hex2:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") and tonumber(hex2, 16)
            if cp2 and cp2 >= 0xDC00 and cp2 <= 0xDFFF then
              cp = 0x10000 + (cp - 0xD800) * 1024 + (cp2 - 0xDC00)
              pos = pos + 6
            end
          end
          out[#out + 1] = utf8FromCodepoint(cp)
        else
          error("invalid escape \\" .. esc)
        end
      elseif c:byte() < 0x20 then
        error("unescaped control character")
      else
        local nextStop = str:find('["\\\0-\31]', pos)
        if not nextStop then error("unterminated string") end
        out[#out + 1] = str:sub(pos, nextStop - 1)
        pos = nextStop
      end
    end
    error("unterminated string")
  elseif ch == "{" then
    pos = str:match("^[ \t\r\n]*()", pos + 1)
    local obj = {}
    if str:sub(pos, pos) == "}" then return obj, pos + 1 end
    while true do
      if str:sub(pos, pos) ~= '"' then error("expected object key") end
      local key
      key, pos = decodeJsonAt(str, pos, depth + 1)
      pos = str:match("^[ \t\r\n]*()", pos)
      if str:sub(pos, pos) ~= ":" then error("expected ':'") end
      local val
      val, pos = decodeJsonAt(str, pos + 1, depth + 1)
      obj[key] = val
      pos = str:match("^[ \t\r\n]*()", pos)
      local sep = str:sub(pos, pos)
      if sep == "}" then return obj, pos + 1 end
      if sep ~= "," then error("expected ',' or '}'") end
      pos = str:match("^[ \t\r\n]*()", pos + 1)
    end
  elseif ch == "[" then
    pos = str:match("^[ \t\r\n]*()", pos + 1)
    local list = {}
    if str:sub(pos, pos) == "]" then return list, pos + 1 end
    while true do
      local val
      val, pos = decodeJsonAt(str, pos, depth + 1)
      list[#list + 1] = val
      pos = str:match("^[ \t\r\n]*()", pos)
      local sep = str:sub(pos, pos)
      if sep == "]" then return list, pos + 1 end
      if sep ~= "," then error("expected ',' or ']'") end
      pos = pos + 1
    end
  elseif str:sub(pos, pos + 3) == "true" then
    return true, pos + 4
  elseif str:sub(pos, pos + 4) == "false" then
    return false, pos + 5
  elseif str:sub(pos, pos + 3) == "null" then
    return nil, pos + 4
  else
    local numText, nextPos = str:match("^(%-?%d+%.?%d*[eE]?[%+%-]?%d*)()", pos)
    if not numText or numText == "" or numText:match("^%-?0%d") or numText:match("%.$") or numText:match("[eE][%+%-]?$") then
      error("invalid json token")
    end
    local num = tonumber(numText)
    if not num or num ~= num or math.abs(num) == math.huge then error("invalid json number") end
    return num, nextPos
  end
end

function Web.jsonDecode(str)
  if type(str) ~= "string" or str == "" then return nil, "empty json" end
  local ok, val, pos = pcall(decodeJsonAt, str, 1, 0)
  if not ok then return nil, val end
  local tail = str:match("^[ \t\r\n]*()", pos)
  if tail <= #str then return nil, "trailing json characters" end
  return val
end

-- ---- Release-only command allowlist (D029) ---------------------------------

local ALLOWED_HEADS = {
  help = true,
  status = true,
  players = true,
  config = true,
  scale = true,
  exit = true,
  h2tsave = true,
  seatctx = true,
  aggro = true,
  reward = true,
  boon = true,
  talk = true,
  use = true,
  buy = true,
  gift = true,
  questlog = true,
  clone = true,
}

function Web.isCommandAllowed(cmd)
  if type(cmd) ~= "string" then return false, "invalid command" end
  local trimmed = cmd:gsub("^%s+", ""):gsub("%s+$", "")
  if trimmed == "" or trimmed:find("[\r\n]") then return false, "expected single-line command" end
  local head = trimmed:match("^(%S+)")
  local sub = trimmed:match("^%S+%s+(%S+)")
  if head == "player" then
    if sub == "list" or sub == "add" or sub == "remove" then return true end
    return false, "player subcommand not allowed on web"
  end
  if head == "story" then
    if sub == "status" then return true end
    return false, "story subcommand not allowed on web"
  end
  if head == "wallet" then
    if sub == "set" then return false, "wallet set is test-only" end
    return true
  end
  if Console.extensions and Console.extensions[head] ~= nil then
    return false, "test package command not allowed on web: " .. head
  end
  if ALLOWED_HEADS[head] then return true end
  return false, "command not allowed on web: " .. tostring(head)
end

-- ---- Status snapshot from authoritative memory -----------------------------

local function safeCall(fn, ...)
  if type(fn) ~= "function" then return nil end
  local ok, a, b, c = pcall(fn, ...)
  if ok then return a, b, c end
  return nil
end

local function readManifestVersion(pluginPath)
  local candidates = {}
  if type(pluginPath) == "string" and pluginPath ~= "" then
    candidates[#candidates + 1] = pluginPath .. "/manifest.json"
  end
  candidates[#candidates + 1] = "src/manifest.json"
  candidates[#candidates + 1] = "manifest.json"
  for _, path in ipairs(candidates) do
    local f = io.open(path, "rb")
    if f then
      local text = f:read("*a") or ""
      f:close()
      local ver = text:match('"version_number"%s*:%s*"([^"]+)"')
      if ver then return ver end
    end
  end
  return "0.0.1"
end

local CACHED_MANIFEST_VERSION = readManifestVersion()

local function readDualBuild()
  if type(import) ~= "function" then return nil end
  local ok, b = pcall(import, "dual_build.lua")
  if ok and type(b) == "table" then return b end
  return nil
end

local function sortedCopy(list)
  local out = {}
  for _, v in ipairs(type(list) == "table" and list or {}) do out[#out + 1] = v end
  return arr(out)
end

local function readConfigKeys()
  if type(import) ~= "function" then return nil end
  local ok, cfg = pcall(import, "config.lua")
  if ok and type(cfg) == "table" and type(cfg.KEYS) == "table" then return cfg.KEYS.summary end
  return nil
end

local function buildConfigSummary(cfg)
  if type(cfg) ~= "table" then return {} end
  local out = {}
  local keys = (type(cfg.KEYS) == "table" and cfg.KEYS.summary) or readConfigKeys() or {}
  for _, k in ipairs(keys) do
    if cfg[k] ~= nil then out[k] = cfg[k] end
  end
  if type(cfg.scale) == "table" then
    out.scale = {
      enabled = cfg.scale.enabled == true,
      hp = sortedCopy(cfg.scale.hp),
      damage = sortedCopy(cfg.scale.damage),
    }
  end
  return out
end

function Web:statusSnapshot(now)
  now = now or self.clock()
  local game = self.game
  local session = game and game.session
  local cfg = self.config or {}
  local server = self.server

  local night = (game and safeCall(game.NightStatus, game)) or { phase = "unknown" }
  local heroes = (game and safeCall(game.ReadHeroes, game)) or {}
  local heroBySeat = {}
  for _, h in ipairs(heroes) do
    if h.playerId then heroBySeat[h.playerId] = h end
  end

  local peerBySeat = {}
  if server and type(server.peers) == "table" then
    for _, peer in ipairs(server.peers) do
      if peer.playerId then peerBySeat[peer.playerId] = peer end
    end
  end

  local seatsList = arr({})
  local onlineCount = 0
  if session and type(session.slots) == "table" then
    local seatIds = {}
    for seat in pairs(session.slots) do seatIds[#seatIds + 1] = seat end
    table.sort(seatIds)
    for _, seat in ipairs(seatIds) do
      local slot = session.slots[seat]
      local isOnline = Session.slotOnline(slot)
      if isOnline then onlineCount = onlineCount + 1 end
      local pr = slot.presence
      local pGap = (pr and pr.lastAt) and math.max(0, now - pr.lastAt) or nil
      local peer = peerBySeat[seat]
      local ack = server and server.ackConn and server.ackConn[seat]
      local stream = peer and peer.stream
      local hero = heroBySeat[seat]
      local inputStatus = game and safeCall(game.InputStatus, game, seat) or nil
      local appliedSeq = game and safeCall(game.InputApplied, game, seat) or nil
      local isDown = game and safeCall(game.SeatIsDown, game, seat) or false

      seatsList[#seatsList + 1] = {
        seat = seat,
        name = slot.name,
        online = isOnline,
        connectionGeneration = slot.connectionGeneration or 1,
        presence = pr and {
          state = pr.state,
          reason = pr.reason,
          since = pr.since,
          lastAt = pr.lastAt,
          gap = pGap,
          maxGap = pr.maxGap or 0,
          frames = pr.frames or 0,
          transitions = pr.transitions or 0,
          trail = sortedCopy(pr.trail),
        } or nil,
        net = peer and {
          conn = peer.conn or 0,
          tick = server.tick or 0,
          firstSeq = peer.firstSeq,
          seq = peer.seq or 0,
          ack = ack and ack.seq or nil,
          ackConn = ack and ack.conn or nil,
          pending = (stream and stream.pending and stream:pending()) or 0,
          peak = stream and stream.peak or 0,
          replaced = stream and stream.replaced or 0,
          readBytes = stream and stream.readBytes or 0,
          sentBytes = stream and stream.sentBytes or 0,
          inputsDropped = peer.inputsDropped or 0,
          idle = pGap,
        } or nil,
        hero = {
          id = hero and hero.id or nil,
          hp = hero and hero.hp or nil,
          maxHp = hero and hero.maxHp or nil,
          x = hero and hero.x or nil,
          y = hero and hero.y or nil,
          alive = hero and hero.alive,
          down = isDown == true,
          stock = game and safeCall(game.StockSeat, game) == seat or false,
          inputStatus = inputStatus,
          appliedSeq = appliedSeq,
          heldBoons = hero and sortedCopy(hero.heldBoons) or arr({}),
        },
      }
    end
  end

  -- roomSync
  local rs = game and game.roomSync
  local roomSyncData = {
    phase = rs and rs.phase or "running",
    room = rs and rs.name or nil,
    inst = rs and rs.inst or nil,
    required = sortedCopy(rs and rs.required),
    wait = sortedCopy(rs and rs.wait),
    missing = sortedCopy(rs and rs.missing),
    holds = rs and rs.holds or 0,
    timedOut = rs and rs.timedOut == true or false,
    reason = rs and rs.reason or nil,
    timeoutSeconds = (rs and rs.timeoutSeconds) or cfg.roomSyncTimeout or 30,
    idleSeconds = (rs and rs.idleSeconds) or cfg.roomSyncIdleSeconds or 30,
    line = game and safeCall(game.RoomSyncLine, game) or nil,
  }

  -- exitVote (includes configured exitVoteSeconds, D053)
  local ev = game and game.exitVote
  local evVote = ev and ev.vote
  local evLast = ev and ev.last
  local evLines = game and safeCall(game.ExitVoteLines, game) or {}
  local exitVoteSeconds = (type(cfg.exitVoteSeconds) == "number" and cfg.exitVoteSeconds > 0) and cfg.exitVoteSeconds or 30
  local exitVoteData = {
    phase = ev and ev.phase or "idle",
    serial = ev and ev.serial or 0,
    exitVoteSeconds = exitVoteSeconds,
    vote = evVote and {
      id = evVote.id,
      inst = evVote.inst,
      door = evVote.door,
      initiator = evVote.initiator,
      deadline = evVote.deadline,
      remainingSeconds = evVote.deadline and math.max(0, evVote.deadline - now) or nil,
      votes = evVote.votes,
    } or nil,
    last = evLast and {
      id = evLast.id,
      result = evLast.result,
      reason = evLast.reason,
      door = evLast.door,
      initiator = evLast.initiator,
    } or nil,
    counts = ev and ev.counts or {},
    lines = sortedCopy(evLines),
  }

  -- seatContext
  local sc = game and (safeCall(game.SeatContext, game) or game.seatContext)
  local scCounts = {}
  if sc and type(sc.n) == "table" then
    for k, v in pairs(sc.n) do scCounts[tostring(k)] = v end
  end
  local seatContextData = {
    mode = sc and sc.mode or "on",
    installed = sc and sc.installed == true or false,
    representative = sc and sc.representative or cfg.seatContextRepresentative,
    repSeat = game and safeCall(game.RepresentativeSeat, game) or nil,
    stockSeat = game and safeCall(game.StockSeat, game) or nil,
    frames = sc and sc.frames or 0,
    maxFrames = sc and sc.maxFrames or 0,
    counts = scCounts,
    lines = sortedCopy(game and safeCall(game.SeatContextLines, game)),
  }

  -- scale
  local scaleSettings = (game and safeCall(game.EnemyScaleSettings, game)) or { enabled = false, hp = {}, damage = {} }
  local scaleState = (game and safeCall(game.EnemyScale, game)) or game and game.enemyScale
  local locksCopy = arr({})
  for _, l in ipairs(scaleState and scaleState.locks or {}) do
    locksCopy[#locksCopy + 1] = {
      id = l.id,
      room = l.room,
      encounter = l.encounter,
      online = l.online,
      hp = l.hp,
      damage = l.damage,
      encounters = l.encounters,
      units = l.units,
    }
  end
  local scaleData = {
    enabled = scaleSettings.enabled == true,
    online = onlineCount,
    hp = sortedCopy(scaleSettings.hp),
    damage = sortedCopy(scaleSettings.damage),
    prepared = scaleState and scaleState.prepared or 0,
    pending = scaleState and scaleState.pending or 0,
    applied = scaleState and scaleState.applied or 0,
    inherited = scaleState and scaleState.inherited or 0,
    battle = (#locksCopy > 0) and locksCopy[#locksCopy] or nil,
    locks = locksCopy,
    rows = sortedCopy(game and safeCall(game.EnemyScaleRows, game)),
    error = scaleState and scaleState.error or nil,
    line = game and safeCall(game.EnemyScaleLine, game) or nil,
  }

  -- hubLocal
  local hubSt = game and game.hubLocal
  local hubMode, hubMap = nil, nil
  if game then
    hubMode, hubMap = safeCall(game.HubMode, game)
  end
  local hubData = {
    mode = hubMode or "view",
    map = hubMap,
    entries = hubSt and hubSt.entries or 0,
    errors = hubSt and hubSt.errors or 0,
    lastError = hubSt and hubSt.lastError or nil,
    decided = hubSt and hubSt.decided or 0,
    lastDecided = hubSt and hubSt.lastDecided or nil,
    parks = hubSt and hubSt.parks or 0,
    unparks = hubSt and hubSt.unparks or 0,
    lines = sortedCopy(game and safeCall(game.HubLocalLines, game)),
  }

  -- story
  local storyLines = game and safeCall(game.StoryLines, game) or {}
  local cr = game and (game.credits or game.creditsLast)
  local fb = game and (game.flashback or game.flashbackLast)
  local storyData = {
    lines = sortedCopy(storyLines),
    credits = cr and { n = cr.n, ph = cr.ph, spawned = cr.spawned } or nil,
    flashback = fb and { by = fb.by, why = fb.why, ended = fb.ended } or nil,
  }

  -- h2tSave
  local lastSave = game and game.h2tSave
  local restore = game and game.h2tRestore
  local savePlayerSet = {}
  local function addSavePlayers(map)
    if type(map) ~= "table" then return end
    for name in pairs(map) do
      if type(name) == "string" and name ~= "" then
        savePlayerSet[name] = true
      end
    end
  end
  addSavePlayers(lastSave and lastSave.digests and lastSave.digests.players)
  addSavePlayers(restore and restore.digests and restore.digests.players)
  if next(savePlayerSet) == nil and sc and type(sc.personal) == "table" and type(sc.personal.players) == "table" then
    local placeholders = type(sc.personal.placeholders) == "table" and sc.personal.placeholders or {}
    for name in pairs(sc.personal.players) do
      if type(name) == "string" and name ~= "" and not placeholders[name] then
        savePlayerSet[name] = true
      end
    end
  end
  local savePlayers = {}
  for name in pairs(savePlayerSet) do savePlayers[#savePlayers + 1] = name end
  table.sort(savePlayers)
  local saveData = {
    saves = game and game.h2tSaveCount or 0,
    error = game and game.h2tSaveError or nil,
    dir = game and safeCall(game.H2TSaveDir, game) or nil,
    lastMap = (lastSave and lastSave.map) or (restore and restore.map) or nil,
    players = arr(savePlayers),
    last = lastSave and {
      seq = lastSave.seq,
      bytes = lastSave.bytes,
      map = lastSave.map,
      world = lastSave.world,
      players = lastSave.players,
      at = lastSave.at,
    } or nil,
    restore = restore and {
      result = restore.result,
      from = restore.from,
      seq = restore.seq,
      map = restore.map,
      world = restore.world,
      reason = restore.reason,
    } or nil,
    line = game and safeCall(game.H2TSaveLine, game) or nil,
  }

  -- closure
  local closureSt = game and game.closureLink
  local closureSeats = {}
  if closureSt and type(closureSt.seats) == "table" then
    for s, r in pairs(closureSt.seats) do
      closureSeats[tostring(s)] = {
        sent = r.sent or 0,
        adopted = r.adopted or 0,
        lastSent = r.lastSent,
        lastAdopt = r.lastAdopt,
      }
    end
  end
  local closureData = {
    seats = closureSeats,
    lines = sortedCopy(game and safeCall(game.ClosureLines, game)),
  }

  -- build / reload
  local rInfo = self.reloadInfo or {}
  local dualBuild = self.build or readDualBuild() or {}
  local buildData = {
    version = self.manifestVersion or CACHED_MANIFEST_VERSION,
    commit = dualBuild.commit,
    synced = dualBuild.synced,
    reloadGeneration = rInfo.generation or 0,
    reloadAt = rInfo.at,
    schema = rInfo.schema,
    refused = rInfo.refused or 0,
    shotGuard = rInfo.shotGuard,
    rebound = rInfo.rebound,
  }

  -- D108: Steam Lobby & SDR relay status (100% transparent when Steam absent)
  local steamData
  if self.steamLobby and type(self.steamLobby.status) == "function" then
    steamData = safeCall(self.steamLobby.status, self.steamLobby)
  end
  if type(steamData) ~= "table" then
    steamData = {
      available = false,
      state = "unavailable",
      virtualPort = cfg.steamVirtualPort or 0,
      lobbyType = cfg.steamLobbyType or "friends_only",
      members = arr({}),
    }
  else
    steamData.members = sortedCopy(steamData.members)
  end
  if server then
    local steamPeers = 0
    for _, peer in ipairs(type(server.peers) == "table" and server.peers or {}) do
      if peer.transport == "steam" then steamPeers = steamPeers + 1 end
    end
    steamData.listening = server.steamListener ~= nil and not server.steamListener.closed
    steamData.steamPeers = steamPeers
    if server.steamError then steamData.listenerError = server.steamError end
  end

  -- D122: global & per-seat real-time network traffic + ring log summary.
  local trafficData = server and NetTraffic.snapshot(server.traffic, now) or nil
  local rl = self.ringLog or (game and game.ringLog)
  local ringLogData = rl and RingLog.summary(rl) or nil

  return {
    role = session and session.role or cfg.role or "serve",
    onlineCount = onlineCount,
    maxPlayers = session and Session.capacity(session) or cfg.maxPlayers or 4,
    representativeSeat = game and safeCall(game.RepresentativeSeat, game) or nil,
    stockSeat = game and safeCall(game.StockSeat, game) or nil,
    updatedAt = now,
    night = night,
    room = {
      name = night.room or (game and game.map) or nil,
      id = night.roomId,
      map = game and game.map or nil,
    },
    seats = seatsList,
    roomSync = roomSyncData,
    exitVote = exitVoteData,
    seatContext = seatContextData,
    scale = scaleData,
    hubLocal = hubData,
    story = storyData,
    h2tSave = saveData,
    closure = closureData,
    steam = steamData,
    netTraffic = trafficData,
    ringLog = ringLogData,
    build = buildData,
    authWeb = {
      state = self.state,
      bind = self.bind,
      port = self:port(),
      requests = self.requests,
      errors = self.errors,
      error = self.lastError,
    },
    server = server and {
      tick = server.tick or 0,
      playerPort = cfg.playerPort,
      bindAddress = cfg.bindAddress,
      peersCount = type(server.peers) == "table" and #server.peers or 0,
      netLines = sortedCopy(game and game.netLines),
    } or nil,
    rewards = game and sortedCopy(safeCall(game.RoomRewards, game)) or arr({}),
    results = self.control and sortedCopy(self.control.results) or arr({}),
    config = buildConfigSummary(cfg),
  }
end

-- ---- HTTP formatting & security checks -------------------------------------

local STATUS_REASONS = {
  [200] = "OK",
  [400] = "Bad Request",
  [403] = "Forbidden",
  [404] = "Not Found",
  [405] = "Method Not Allowed",
  [413] = "Payload Too Large",
  [415] = "Unsupported Media Type",
  [429] = "Too Many Requests",
  [500] = "Internal Server Error",
  [503] = "Service Unavailable",
}

local function formatResponse(status, contentType, body, extraHeaders)
  body = body or ""
  local reason = STATUS_REASONS[status] or "Error"
  local lines = {
    ("HTTP/1.1 %d %s"):format(status, reason),
    "Content-Type: " .. contentType,
    "Content-Length: " .. #body,
    "Connection: close",
    "Cache-Control: no-store",
    "X-Content-Type-Options: nosniff",
  }
  if extraHeaders then
    for k, v in pairs(extraHeaders) do
      lines[#lines + 1] = k .. ": " .. v
    end
  end
  return table.concat(lines, "\r\n") .. "\r\n\r\n" .. body
end

local function jsonResponse(self, status, obj, extraHeaders)
  if status >= 400 then self.errors = self.errors + 1 end
  return formatResponse(status, "application/json; charset=utf-8", Web.jsonEncode(obj), extraHeaders)
end

local function isLoopbackHost(hostPort, port)
  local p = tostring(port or "")
  return hostPort == ("127.0.0.1:" .. p) or hostPort == ("localhost:" .. p) or hostPort == "127.0.0.1" or hostPort == "localhost"
end

local function originAllowed(self, headers)
  local secSite = headers["sec-fetch-site"]
  if secSite and secSite:lower() == "cross-site" then
    return false
  end
  local origin = headers["origin"]
  if not origin then
    return true
  end
  local scheme, hostPort = origin:lower():match("^(https?)://([^/]+)$")
  if not scheme or not hostPort then
    return false
  end
  local hostHeader = headers["host"]
  if hostHeader and hostHeader ~= "" then
    return hostPort == hostHeader:lower()
  end
  local port = self:port()
  local bind = (self.bind or "127.0.0.1"):lower()
  if hostPort == (bind .. ":" .. tostring(port)) then return true end
  if bind == "127.0.0.1" and isLoopbackHost(hostPort, port) then return true end
  return false
end

local function splitLines(text)
  local out = arr({})
  for line in (tostring(text or "") .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("\r$", "")
    if line ~= "" then out[#out + 1] = line end
  end
  return out
end

local function parseQuery(target)
  local q = type(target) == "string" and target:match("%?([^#]*)") or nil
  local out = {}
  if not q or q == "" then return out end
  local function decode(s)
    return (s:gsub("+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
  end
  for pair in (q .. "&"):gmatch("([^&]*)&") do
    if pair ~= "" then
      local k, v = pair:match("^([^=]*)=(.*)$")
      if k and k ~= "" then
        out[decode(k)] = decode(v or "")
      end
    end
  end
  return out
end

function Web:handleRequest(method, target, headers, body, now)
  self.requests = self.requests + 1
  local path = target:match("^([^?#]*)") or target

  if path == "/" or path == "/index.html" then
    if method ~= "GET" then
      self.errors = self.errors + 1
      return formatResponse(405, "text/plain; charset=utf-8", "Method Not Allowed", { Allow = "GET" })
    end
    return formatResponse(200, "text/html; charset=utf-8", UI.HTML)
  end

  if path == "/api/status" then
    if method ~= "GET" then
      return jsonResponse(self, 405, { ok = false, error = "Method Not Allowed" }, { Allow = "GET" })
    end
    local ok, snap = pcall(self.statusSnapshot, self, now)
    if not ok then
      return jsonResponse(self, 500, { ok = false, error = tostring(snap) })
    end
    return jsonResponse(self, 200, snap)
  end

  if path == "/api/logs" then
    if method ~= "GET" then
      return jsonResponse(self, 405, { ok = false, error = "Method Not Allowed" }, { Allow = "GET" })
    end
    local rl = self.ringLog or (self.game and self.game.ringLog)
    if not rl then
      return jsonResponse(self, 200, {
        ok = true,
        capacity = RingLog.DEFAULT_CAPACITY,
        count = 0,
        seq = 0,
        dropped = 0,
        entries = arr({}),
      })
    end
    local q = parseQuery(target)
    local entries = RingLog.query(rl, {
      limit = tonumber(q.limit),
      sinceSeq = tonumber(q.since),
      level = q.level,
      source = q.src or q.source,
    })
    local sum = RingLog.summary(rl)
    return jsonResponse(self, 200, {
      ok = true,
      capacity = sum.capacity,
      count = sum.count,
      seq = sum.seq,
      dropped = sum.dropped,
      snapshotPath = sum.snapshotPath,
      entries = arr(entries),
    })
  end

  if path == "/api/voice" then
    local session = self.game and self.game.session
    local maxPlayers = (session and Session.capacity(session))
      or (self.config and type(self.config.maxPlayers) == "number" and self.config.maxPlayers)
      or PartyVoice.DEFAULT_MAX_PLAYERS
    local function ensureVoice()
      if self.server and type(self.server.ensurePartyVoice) == "function" then
        return self.server:ensurePartyVoice()
      end
      if not self.partyVoice then
        self.partyVoice = PartyVoice.new({ maxPlayers = maxPlayers })
      else
        self.partyVoice:setMaxPlayers(maxPlayers)
      end
      return self.partyVoice
    end

    if method == "GET" then
      local q = parseQuery(target)
      local sinceSeq = tonumber(q.since) or 0
      local snap
      if self.server and type(self.server.partyVoiceSnapshot) == "function" then
        snap = self.server:partyVoiceSnapshot(sinceSeq)
      else
        snap = ensureVoice():snapshot(sinceSeq)
      end
      return jsonResponse(self, 200, {
        ok = true,
        seq = snap.seq or 0,
        descriptors = arr(snap.descriptors),
        events = arr(snap.events),
      })
    end

    if method == "POST" then
      if not originAllowed(self, headers) then
        return jsonResponse(self, 403, { ok = false, error = "cross-origin request forbidden" })
      end
      local ct = (headers["content-type"] or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
      if ct ~= "application/json" and not ct:match("^application/json%s*;") then
        return jsonResponse(self, 415, { ok = false, error = "Content-Type must be application/json" })
      end
      local payload, err = Web.jsonDecode(body)
      if type(payload) ~= "table" then
        return jsonResponse(self, 400, { ok = false, error = "invalid JSON body", detail = err })
      end
      local hasAudio, badKey = Messages.hasForbiddenPartyVoiceKey(payload)
      if hasAudio then
        return jsonResponse(self, 400, { ok = false, error = "audio payload forbidden: " .. tostring(badKey) })
      end
      local seat = payload.seat
      if type(seat) ~= "number" or seat < 1 or seat > maxPlayers or seat % 1 ~= 0 then
        return jsonResponse(self, 400, { ok = false, error = "invalid or missing seat" })
      end
      if not Messages.validPartyVoice(payload, maxPlayers) then
        return jsonResponse(self, 400, { ok = false, error = "invalid partyVoice payload" })
      end
      local frame, why
      if self.server and type(self.server.publishPartyVoice) == "function" then
        frame, why = self.server:publishPartyVoice(seat, payload, now)
      else
        frame, why = ensureVoice():accept(seat, payload, now)
      end
      if not frame then
        if why == "throttled" then
          return jsonResponse(self, 429, { ok = false, throttled = true, error = "throttled" })
        end
        return jsonResponse(self, 400, { ok = false, error = tostring(why or "rejected") })
      end
      return jsonResponse(self, 200, {
        ok = true,
        seq = frame.seq,
        event = frame,
      })
    end

    return jsonResponse(self, 405, { ok = false, error = "Method Not Allowed" }, { Allow = "GET, POST" })
  end

  if path == "/api/cmd" then
    if method ~= "POST" then
      return jsonResponse(self, 405, { ok = false, error = "Method Not Allowed" }, { Allow = "POST" })
    end
    if not originAllowed(self, headers) then
      return jsonResponse(self, 403, { ok = false, error = "cross-origin request forbidden" })
    end
    local ct = (headers["content-type"] or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if ct ~= "application/json" and not ct:match("^application/json%s*;") then
      return jsonResponse(self, 415, { ok = false, error = "Content-Type must be application/json" })
    end
    local payload, err = Web.jsonDecode(body)
    if type(payload) ~= "table" or type(payload.cmd) ~= "string" then
      return jsonResponse(self, 400, { ok = false, error = "invalid JSON body: expected {cmd}", detail = err })
    end
    local cmd = payload.cmd:gsub("^%s+", ""):gsub("%s+$", "")
    if cmd == "" or cmd:find("[\r\n]") then
      return jsonResponse(self, 400, { ok = false, error = "expected non-empty single-line command" })
    end
    local allowed, why = Web.isCommandAllowed(cmd)
    if not allowed then
      return jsonResponse(self, 403, { ok = false, error = why, lines = arr({ "ERR " .. tostring(why) }) })
    end
    if not self.control or not self.game or not self.menu or type(self.menu.execute) ~= "function" then
      return jsonResponse(self, 503, { ok = false, error = "authority command handler unavailable" })
    end
    local okExec, reply = pcall(self.menu.execute, self.control, self.game, cmd, self.config)
    if not okExec then
      return jsonResponse(self, 500, { ok = false, error = tostring(reply), lines = arr({ "ERR " .. tostring(reply) }) })
    end
    local lines = splitLines(reply)
    self.control.results = lines
    local cmdOk = tostring(reply):sub(1, 3) == "OK " or tostring(reply) == "OK"
    local snapOk, snap = pcall(self.statusSnapshot, self, now)
    return jsonResponse(self, 200, {
      ok = cmdOk,
      lines = lines,
      status = snapOk and snap or nil,
    })
  end

  if path == "/api/steam" then
    if method ~= "POST" then
      return jsonResponse(self, 405, { ok = false, error = "Method Not Allowed" }, { Allow = "POST" })
    end
    if not originAllowed(self, headers) then
      return jsonResponse(self, 403, { ok = false, error = "cross-origin request forbidden" })
    end
    local ct = (headers["content-type"] or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if ct ~= "application/json" and not ct:match("^application/json%s*;") then
      return jsonResponse(self, 415, { ok = false, error = "Content-Type must be application/json" })
    end
    local payload, err = Web.jsonDecode(body)
    if type(payload) ~= "table" or type(payload.action) ~= "string" then
      return jsonResponse(self, 400, { ok = false, error = "invalid JSON body: expected {action}", detail = err })
    end
    local lobby = self.steamLobby
    local action = payload.action
    if action == "status" then
      local snapOk, snap = pcall(self.statusSnapshot, self, now)
      return jsonResponse(self, 200, { ok = true, steam = snapOk and snap.steam or nil, status = snapOk and snap or nil })
    end
    if not lobby or type(lobby.available) ~= "function" or not lobby:available() then
      local snapOk, snap = pcall(self.statusSnapshot, self, now)
      return jsonResponse(self, 200, { ok = false, error = "steam unavailable", steam = snapOk and snap.steam or nil, status = snapOk and snap or nil })
    end
    local okAct, actErr
    if action == "create_lobby" then
      local cap = type(payload.maxPlayers) == "number" and payload.maxPlayers or (self.config and self.config.maxPlayers) or 4
      local kind = type(payload.lobbyType) == "string" and payload.lobbyType or (self.config and self.config.steamLobbyType) or "friends_only"
      if self.server and type(self.server.attachSteam) == "function" then
        self.server:attachSteam(lobby:apiTable(), lobby.virtualPort)
      end
      okAct, actErr = lobby:create(cap, kind)
    elseif action == "invite" then
      okAct, actErr = lobby:openInviteDialog()
    elseif action == "join_lobby" then
      okAct, actErr = lobby:join(payload.lobbyId)
    elseif action == "leave_lobby" then
      okAct, actErr = lobby:leave()
    elseif action == "init_relay" then
      okAct, actErr = lobby:initRelay()
    else
      return jsonResponse(self, 400, { ok = false, error = "unknown steam action: " .. tostring(action) })
    end
    local snapOk, snap = pcall(self.statusSnapshot, self, now)
    return jsonResponse(self, 200, {
      ok = okAct == true,
      error = okAct and nil or tostring(actErr or "steam action failed"),
      steam = snapOk and snap.steam or nil,
      status = snapOk and snap or nil,
    })
  end

  return jsonResponse(self, 404, { ok = false, error = "Not Found" })
end

-- ---- HTTP parser & non-blocking connection loop ----------------------------

local function parseHttpHeaders(rawHeader)
  local normalized = rawHeader:gsub("\r\n", "\n")
  local lines = {}
  for line in (normalized .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  -- Drop trailing empty element from split
  if #lines > 0 and lines[#lines] == "" then lines[#lines] = nil end
  if #lines == 0 then return nil, "empty request" end

  local reqLine = lines[1]
  local method, target, version = reqLine:match("^([A-Z]+) ([^ ]+) HTTP/(1%.[01])$")
  if not method or not target or target == "" then
    return nil, "malformed request line"
  end

  local headers = {}
  for i = 2, #lines do
    local line = lines[i]
    local name, value = line:match("^([!#$%%&'*+%-%.^_`|~%w]+):%s*(.-)%s*$")
    if not name then
      return nil, "malformed header"
    end
    local key = name:lower()
    if headers[key] then
      headers[key] = headers[key] .. ", " .. value
    else
      headers[key] = value
    end
  end

  if headers["transfer-encoding"] and headers["transfer-encoding"]:lower():find("chunked", 1, true) then
    return nil, "chunked transfer-encoding unsupported"
  end

  local contentLength = 0
  if headers["content-length"] ~= nil then
    local clText = headers["content-length"]
    if not clText:match("^%d+$") then
      return nil, "invalid content-length"
    end
    contentLength = tonumber(clText)
    if not contentLength or contentLength < 0 then
      return nil, "invalid content-length"
    end
    if contentLength > Web.MAX_BODY_BYTES then
      return nil, "payload too large", 413
    end
  end

  return {
    method = method,
    target = target,
    version = version,
    headers = headers,
    contentLength = contentLength,
  }
end

local function closeClient(client)
  if client and client.socket then
    pcall(client.socket.close, client.socket)
    client.socket = nil
  end
end

local function queueError(self, client, status, msg)
  client.state = "writing"
  client.earlyReject = true
  client.out = jsonResponse(self, status, { ok = false, error = msg })
  client.sent = 0
end

local function stepClientReading(self, client, now)
  while true do
    local remaining = (Web.MAX_REQUEST_BYTES + 1) - #client.buf
    if remaining <= 0 then
      queueError(self, client, 413, "request exceeds 16 KB limit")
      return true
    end
    local chunkSize = math.min(4096, remaining)
    local data, err, partial = client.socket:receive(chunkSize)
    local got = data or partial or ""
    if #got > 0 then
      client.buf = client.buf .. got
      client.deadline = now + self.clientTimeout
    end
    if #client.buf > Web.MAX_REQUEST_BYTES then
      queueError(self, client, 413, "request exceeds 16 KB limit")
      return true
    end

    if not client.parsed then
      local hEnd, sepLen
      local crlfPos = client.buf:find("\r\n\r\n", 1, true)
      if crlfPos then
        hEnd, sepLen = crlfPos - 1, 4
      else
        local lfPos = client.buf:find("\n\n", 1, true)
        if lfPos then hEnd, sepLen = lfPos - 1, 2 end
      end
      if hEnd then
        if hEnd > Web.MAX_HEADER_BYTES then
          queueError(self, client, 413, "headers exceed limit")
          return true
        end
        local parsed, parseErr, parseStatus = parseHttpHeaders(client.buf:sub(1, hEnd))
        if not parsed then
          queueError(self, client, parseStatus or 400, parseErr)
          return true
        end
        client.parsed = parsed
        client.bodyStart = hEnd + sepLen + 1
        if client.bodyStart - 1 + parsed.contentLength > Web.MAX_REQUEST_BYTES then
          queueError(self, client, 413, "request exceeds 16 KB limit")
          return true
        end
      elseif #client.buf > Web.MAX_HEADER_BYTES then
        queueError(self, client, 413, "headers exceed limit")
        return true
      end
    end

    if client.parsed then
      local needTotal = (client.bodyStart - 1) + client.parsed.contentLength
      if #client.buf >= needTotal then
        local body = client.buf:sub(client.bodyStart, needTotal)
        local response = self:handleRequest(
          client.parsed.method,
          client.parsed.target,
          client.parsed.headers,
          body,
          now
        )
        client.state = "writing"
        client.out = response
        client.sent = 0
        return true
      end
    end

    if not data then
      if err == "timeout" then
        return true
      end
      -- Closed by peer before completing a request
      if #client.buf > 0 then self.errors = self.errors + 1 end
      return false
    end
  end
end

local function stepClientWriting(client)
  while client.sent < #client.out do
    local chunk = client.sent > 0 and client.out:sub(client.sent + 1) or client.out
    local sent, err, partial = client.socket:send(chunk)
    local count = sent or partial or 0
    client.sent = client.sent + count
    if client.sent >= #client.out then
      if client.earlyReject and type(client.socket.shutdown) == "function" then
        pcall(client.socket.shutdown, client.socket, "send")
        client.state = "lingering"
        return true
      end
      return false
    end
    if not sent then
      if err == "timeout" then
        return true
      end
      return false
    end
  end
  return false
end

local function stepClientLingering(client)
  -- Drain unread peer bytes briefly after shutdown("send") so Windows does not
  -- emit TCP RST before the client reads a 400/413 error response.
  for _ = 1, 4 do
    local data, err = client.socket:receive(4096)
    if not data then
      return err == "timeout"
    end
  end
  return true
end

-- ---- Public lifecycle ------------------------------------------------------

function Web.listen(socketApi, opts)
  opts = opts or {}
  local cfg = opts.config or {}
  local role = opts.role or cfg.role or "serve"
  local enabled = opts.enabled
  if enabled == nil then enabled = cfg.webEnabled == true end
  local bind = opts.bind or cfg.webBind or "127.0.0.1"
  local port = opts.port
  if port == nil then port = cfg.webPort end

  local self = setmetatable({
    state = "disabled",
    bind = tostring(bind),
    requestedPort = port,
    boundPort = nil,
    listener = nil,
    clients = {},
    requests = 0,
    errors = 0,
    lastError = nil,
    game = opts.game,
    control = opts.control,
    server = opts.server,
    steamLobby = opts.steamLobby,
    ringLog = opts.ringLog,
    config = cfg,
    menu = opts.menu or Menu,
    reloadInfo = opts.reloadInfo,
    build = opts.build,
    manifestVersion = opts.manifestVersion or (opts.pluginPath and readManifestVersion(opts.pluginPath)) or CACHED_MANIFEST_VERSION,
    clock = opts.clock or (socketApi and socketApi.gettime) or os.clock,
    clientTimeout = opts.clientTimeout or Web.CLIENT_TIMEOUT,
    log = opts.log,
  }, Web)

  -- Play clients NEVER listen on HTTP.
  if role ~= "serve" or not enabled or port == false or port == nil then
    return self
  end

  if type(port) ~= "number" or port ~= port or port < 0 or port > 65535 or port ~= math.floor(port) then
    self.state = "error"
    self.errors = 1
    self.lastError = "invalid webPort: " .. tostring(port)
    return self
  end

  if type(socketApi) ~= "table" or type(socketApi.tcp) ~= "function" then
    self.state = "error"
    self.errors = 1
    self.lastError = "luasocket unavailable"
    return self
  end

  local listener, err = socketApi.tcp()
  if not listener then
    self.state = "error"
    self.errors = 1
    self.lastError = tostring(err)
    return self
  end

  local ok
  ok, err = listener:bind(self.bind, port)
  if ok then
    ok, err = listener:listen(16)
  end
  if ok then
    ok, err = listener:settimeout(0)
  end
  if not ok then
    pcall(listener.close, listener)
    self.state = "error"
    self.errors = 1
    self.lastError = tostring(err)
    return self
  end

  local _, actualPort = listener:getsockname()
  self.listener = listener
  self.boundPort = tonumber(actualPort) or port
  self.state = "listening"
  return self
end

function Web:port()
  if self.listener and type(self.listener.getsockname) == "function" then
    local _, p = self.listener:getsockname()
    if tonumber(p) then self.boundPort = tonumber(p) end
  end
  return self.boundPort
end

function Web.adopt(instance, opts)
  if type(instance) ~= "table" then return instance end
  setmetatable(instance, Web)
  instance.clients = instance.clients or {}
  instance.requests = instance.requests or 0
  instance.errors = instance.errors or 0
  if opts then
    if opts.game ~= nil then instance.game = opts.game end
    if opts.control ~= nil then instance.control = opts.control end
    if opts.server ~= nil then instance.server = opts.server end
    if opts.steamLobby ~= nil then instance.steamLobby = opts.steamLobby end
    if opts.ringLog ~= nil then instance.ringLog = opts.ringLog end
    if opts.config ~= nil then instance.config = opts.config end
    if opts.menu ~= nil then instance.menu = opts.menu end
    if opts.reloadInfo ~= nil then instance.reloadInfo = opts.reloadInfo end
    if opts.build ~= nil then instance.build = opts.build end
    if opts.clock ~= nil then instance.clock = opts.clock end
    if opts.log ~= nil then instance.log = opts.log end
  end
  return instance
end

function Web:statusLine()
  local portStr = self:port() or (type(self.requestedPort) == "number" and self.requestedPort) or "none"
  local line = ("authWeb state=%s bind=%s port=%s requests=%d errors=%d"):format(
    tostring(self.state or "disabled"),
    tostring(self.bind or "127.0.0.1"),
    tostring(portStr),
    self.requests or 0,
    self.errors or 0
  )
  if self.state == "error" and self.lastError then
    line = line .. " error=" .. tostring(self.lastError):gsub("%s+", "_"):sub(1, 120)
  end
  return line
end

function Web:step(now)
  if self.state ~= "listening" or not self.listener then return end
  local realNow = self.clock()
  now = now or realNow
  local budgetEnd = realNow + Web.STEP_BUDGET_SECONDS

  for _ = 1, Web.MAX_ACCEPTS_PER_STEP do
    local sock, err = self.listener:accept()
    if not sock then
      if err ~= "timeout" then
        self.lastError = tostring(err)
      end
      break
    end
    sock:settimeout(0)
    if #self.clients >= Web.MAX_CLIENTS then
      local busy = jsonResponse(self, 503, { ok = false, error = "too many concurrent HTTP clients" })
      pcall(sock.send, sock, busy)
      pcall(sock.close, sock)
    else
      self.clients[#self.clients + 1] = {
        socket = sock,
        state = "reading",
        buf = "",
        sent = 0,
        deadline = now + self.clientTimeout,
      }
    end
  end

  local kept = {}
  for i = 1, #self.clients do
    local client = self.clients[i]
    local alive = true
    if now >= client.deadline then
      if client.state ~= "lingering" then self.errors = self.errors + 1 end
      alive = false
    elseif self.clock() < budgetEnd or client.state == "writing" then
      if client.state == "reading" then
        alive = stepClientReading(self, client, now)
      end
      if alive and client.state == "writing" then
        alive = stepClientWriting(client)
        if alive and client.state == "lingering" then
          client.deadline = math.min(client.deadline, now + 0.25)
        end
      elseif alive and client.state == "lingering" then
        alive = stepClientLingering(client)
      end
    end
    if alive then
      kept[#kept + 1] = client
    else
      closeClient(client)
    end
  end
  self.clients = kept
end

function Web:close()
  if self.listener then
    pcall(self.listener.close, self.listener)
    self.listener = nil
  end
  for _, client in ipairs(self.clients or {}) do
    closeClient(client)
  end
  self.clients = {}
  self.boundPort = nil
  self.state = "disabled"
end

return Web
