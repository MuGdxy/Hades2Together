-- Pure-player production IPC bridge for external agy dual-brain AI driver (D135).
--
-- Strictly pure-player (D040 / D107):
--   * Active ONLY when config.aiCompanion == true and agentBridgeDir is valid
--     and outside Saved Games / Hades II\Profile.
--   * Exports ONLY this seat's own synced client observation to player-observe.json
--     (zero authority peeks, zero forbidden enemy internal AI/skill/attack fields).
--   * Reads ONLY pure-player inputs (own-input.txt) and pure-player modal file RPCs
--     (guestui-cmd.txt, exit-vote.txt, talk.txt, player-thought.txt).

local Phi = import("input/phi.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback
local BoonMenu = import("client/boon_menu.lua")
local CutscenePlay = import("client/cutscene_play.lua")
local CutsceneView = import("client/cutscene_view.lua")
local DialogueView = import("client/dialogue_view.lua")
local ExitPrompt = import("client/exit_prompt.lua")
local RunClearView = import("client/run_clear_view.lua")

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and type(spec.default) == "number" then return spec.default end
  return fallback
end

local function resolveCfg(cfgTable, key, override, fallback)
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfgTable, key, override)
    if type(val) == "number" then return val end
  end
  if type(override) == "number" then return override end
  if type(cfgTable) == "table" and type(cfgTable[key]) == "number" then return cfgTable[key] end
  return schemaDefault(key, fallback)
end

local AgentBridge = {
  OBSERVE_PERIOD = schemaDefault("agentObservePeriodSec", 0.10),          -- ~10 Hz observation export
  INPUT_PERIOD = schemaDefault("agentInputPeriodSec", 0.04),              -- ~25 Hz input & RPC polling
  EXTERNAL_IDLE_GRACE_SEC = schemaDefault("agentExternalIdleGraceSec", 8.0), -- seconds after last external agy activity before modal fallback resumes
  MAX_EVENTS = schemaDefault("agentMaxEvents", 32),
  VIEWPORT_HALF_W = schemaDefault("agentViewportHalfW", 1050),
  VIEWPORT_HALF_H = schemaDefault("agentViewportHalfH", 650),
  NEAR_INTERACTABLE_DIST_PX = schemaDefault("agentNearInteractableDistPx", 380),
  ALLY_MOVE_SPEED_EPS_PX = schemaDefault("agentAllyMoveSpeedEpsPx", 15),
  MAX_INTERACTABLES = schemaDefault("agentMaxInteractables", 64),
  MAX_ALLY_TRAITS = schemaDefault("agentMaxAllyTraits", 12),
  NAV_GRID_STEP_PX = schemaDefault("agentNavGridStepPx", 80),
  NAV_GRID_MAX_CELLS = schemaDefault("agentNavGridMaxCells", 3600),
  NAV_GRID_MAX_RADIUS_PX = schemaDefault("agentNavGridMaxRadiusPx", 7600),
  RADAR_PROBE_DIST_PX = schemaDefault("agentRadarProbeDistPx", 160),
}
AgentBridge.__index = AgentBridge

local function isFinite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

-- ---- Path safety guard (D040: never touch retail Saved Games or Profile) ----

function AgentBridge.pathAllowed(path)
  if type(path) ~= "string" then return false, "invalid path" end
  local trimmed = path:gsub("^%s+", ""):gsub("%s+$", "")
  if trimmed == "" then return false, "empty path" end
  local p = trimmed:gsub("/", "\\"):lower()
  if p:find("\\saved games\\", 1, true) or p:match("\\saved games$") then
    return false, "under Saved Games"
  end
  local home = ((os.getenv("HOMEDRIVE") or "") .. (os.getenv("HOMEPATH") or "")):gsub("/", "\\"):lower()
  if home ~= "" and p:sub(1, #home + 13) == home .. "\\saved games" then
    return false, "under the user's Saved Games"
  end
  if p:find("\\hades ii\\profile", 1, true) or p:match("\\hades ii\\profile$") then
    return false, "under Hades II\\Profile"
  end
  return true
end

function AgentBridge.resolveDir(cfg)
  if type(cfg) ~= "table" or cfg.aiCompanion ~= true then return nil end
  local dir = type(cfg.agentBridgeDir) == "string" and cfg.agentBridgeDir or nil
  if not dir or dir:match("^%s*$") then
    local envDir = os.getenv("H2T_AGENT_BRIDGE_DIR")
    if type(envDir) == "string" and not envDir:match("^%s*$") then dir = envDir end
  end
  if not dir or dir:match("^%s*$") then return nil end
  return (dir:gsub("[/\\]+$", ""))
end

-- ---- Zero-dependency JSON encoder & decoder -------------------------------

local JSON_ESCAPES = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

local function jsonEscape(s)
  return (tostring(s):gsub('[%z\1-\31"\\]', function(c)
    return JSON_ESCAPES[c] or string.format("\\u%04x", c:byte())
  end))
end

local function isArray(t)
  local n = #t
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then return false end
    count = count + 1
  end
  return count == n
end

local function encodeJsonValue(v, depth, seen)
  if depth > 16 then return "null" end
  local tv = type(v)
  if v == nil then return "null" end
  if tv == "boolean" then return v and "true" or "false" end
  if tv == "number" then
    if not isFinite(v) then return "null" end
    if v == 0 then return "0" end
    if v % 1 == 0 and math.abs(v) < 4503599627370496 then
      return string.format("%.0f", v)
    end
    return string.format("%.3f", v)
  end
  if tv == "string" then return '"' .. jsonEscape(v) .. '"' end
  if tv ~= "table" then return "null" end
  if seen[v] then return "null" end
  if v._jsonEmptyArray then return "[]" end
  if v._jsonEmptyObject then return "{}" end
  seen[v] = true
  local out
  if isArray(v) and #v > 0 then
    local parts = {}
    for i = 1, #v do parts[i] = encodeJsonValue(v[i], depth + 1, seen) end
    out = "[" .. table.concat(parts, ",") .. "]"
  else
    local keys = {}
    for k in pairs(v) do
      if type(k) == "string" or type(k) == "number" then keys[#keys + 1] = k end
    end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for _, k in ipairs(keys) do
      parts[#parts + 1] = '"' .. jsonEscape(tostring(k)) .. '":' .. encodeJsonValue(v[k], depth + 1, seen)
    end
    out = "{" .. table.concat(parts, ",") .. "}"
  end
  seen[v] = nil
  return out
end

function AgentBridge.jsonEncode(v)
  return encodeJsonValue(v, 0, {})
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

local function utf8FromCodepoint(cp)
  if cp <= 0x7F then
    return string.char(cp)
  elseif cp <= 0x7FF then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
  elseif cp <= 0xFFFF then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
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
      if c == '"' then return table.concat(out), pos + 1 end
      if c == "\\" then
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
          error("invalid escape")
        end
      elseif c:byte() < 0x20 then
        error("control character in string")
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
    if not isFinite(num) then error("invalid json number") end
    return num, nextPos
  end
end

function AgentBridge.jsonDecode(str)
  if type(str) ~= "string" or str == "" then return nil, "empty json" end
  local ok, val, pos = pcall(decodeJsonAt, str, 1, 0)
  if not ok then return nil, val end
  local tail = str:match("^[ \t\r\n]*()", pos)
  if tail <= #str then return nil, "trailing json characters" end
  return val
end

-- ---- File I/O helpers -----------------------------------------------------

local function joinPath(dir, name)
  local sep = dir:find("\\", 1, true) and "\\" or "/"
  return dir .. sep .. name
end

local function readFile(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function atomicWrite(path, text)
  local tmp = path .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then return false, err or "open failed" end
  f:write(text)
  f:close()
  os.remove(path)
  local ok, rerr = os.rename(tmp, path)
  if not ok then
    pcall(os.remove, tmp)
    return false, rerr or "rename failed"
  end
  return true
end

local function arr(t)
  if type(t) ~= "table" or #t == 0 then return { _jsonEmptyArray = true } end
  return t
end

-- ---- Constructor ----------------------------------------------------------

function AgentBridge.new(opts)
  opts = type(opts) == "table" and opts or {}
  local dir = type(opts.dir) == "string" and opts.dir ~= "" and opts.dir
    or AgentBridge.resolveDir(opts.config)
  if not dir then return nil, "disabled" end
  local allowed, why = AgentBridge.pathAllowed(dir)
  if not allowed then return nil, "refused agentBridgeDir " .. tostring(dir) .. ": " .. tostring(why) end
  local cfgTable = type(opts.config) == "table" and opts.config or Config
  local cleanDir = (dir:gsub("[/\\]+$", ""))
  return setmetatable({
    dir = cleanDir,
    explicitObservePeriod = tonumber(opts.observePeriod),
    observePeriod = resolveCfg(cfgTable, "agentObservePeriodSec", tonumber(opts.observePeriod), AgentBridge.OBSERVE_PERIOD),
    inputPeriod = resolveCfg(cfgTable, "agentInputPeriodSec", tonumber(opts.inputPeriod), AgentBridge.INPUT_PERIOD),
    idleGraceSec = resolveCfg(cfgTable, "agentExternalIdleGraceSec", tonumber(opts.idleGraceSec), AgentBridge.EXTERNAL_IDLE_GRACE_SEC),
    maxEvents = resolveCfg(cfgTable, "agentMaxEvents", tonumber(opts.maxEvents), AgentBridge.MAX_EVENTS),
    viewportHalfW = resolveCfg(cfgTable, "agentViewportHalfW", tonumber(opts.viewportHalfW), AgentBridge.VIEWPORT_HALF_W),
    viewportHalfH = resolveCfg(cfgTable, "agentViewportHalfH", tonumber(opts.viewportHalfH), AgentBridge.VIEWPORT_HALF_H),
    nearInteractableDistPx = resolveCfg(cfgTable, "agentNearInteractableDistPx", tonumber(opts.nearInteractableDistPx), AgentBridge.NEAR_INTERACTABLE_DIST_PX),
    allyMoveSpeedEpsPx = resolveCfg(cfgTable, "agentAllyMoveSpeedEpsPx", tonumber(opts.allyMoveSpeedEpsPx), AgentBridge.ALLY_MOVE_SPEED_EPS_PX),
    maxInteractables = resolveCfg(cfgTable, "agentMaxInteractables", tonumber(opts.maxInteractables), AgentBridge.MAX_INTERACTABLES),
    maxAllyTraits = resolveCfg(cfgTable, "agentMaxAllyTraits", tonumber(opts.maxAllyTraits), AgentBridge.MAX_ALLY_TRAITS),
    navGridStepPx = resolveCfg(cfgTable, "agentNavGridStepPx", tonumber(opts.navGridStepPx), AgentBridge.NAV_GRID_STEP_PX),
    navGridMaxCells = resolveCfg(cfgTable, "agentNavGridMaxCells", tonumber(opts.navGridMaxCells), AgentBridge.NAV_GRID_MAX_CELLS),
    navGridMaxRadiusPx = resolveCfg(cfgTable, "agentNavGridMaxRadiusPx", tonumber(opts.navGridMaxRadiusPx), AgentBridge.NAV_GRID_MAX_RADIUS_PX),
    radarProbeDistPx = resolveCfg(cfgTable, "agentRadarProbeDistPx", tonumber(opts.radarProbeDistPx), AgentBridge.RADAR_PROBE_DIST_PX),
    nextObserveAt = 0,
    nextInputAt = 0,
    lastInputCid = 0,
    lastGuestUiCid = nil,
    lastExitCid = nil,
    lastTalkCid = nil,
    lastThoughtCid = nil,
    lastExternalAt = nil,
    lastInputAt = nil,
    lastValidSeat = nil,
    lastRuntimeCtx = nil,
    radarProbe = nil,
    navGridCache = {},
    segments = nil,
    segmentIndex = 1,
    segmentAt = 0,
    segmentFresh = nil,
    releasePending = nil,
    phiAdapter = Phi.newAdapter(),
    thought = nil,
    allyMotion = {},
    events = { seq = 0, list = {}, prev = {}, init = false },
  }, AgentBridge)
end

function AgentBridge:filePath(name)
  return joinPath(self.dir, name)
end

function AgentBridge:isExternalActive(now)
  if self.segments ~= nil then return true end
  if type(self.lastExternalAt) ~= "number" or type(now) ~= "number" then return false end
  return (now - self.lastExternalAt) <= self.idleGraceSec
end

function AgentBridge:isExternalInputActive(now)
  if self.segments ~= nil then return true end
  if type(self.lastInputAt) ~= "number" or type(now) ~= "number" then return false end
  return (now - self.lastInputAt) <= self.idleGraceSec
end

-- ---- Input script parsing & sampling (own-input.txt) ----------------------

function AgentBridge.parseInputCommand(text)
  if type(text) ~= "string" then return nil, "no text" end
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  local cidText = lines[1] and lines[1]:match("^%s*(%d+)%s*$")
  local cid = cidText and tonumber(cidText) or nil
  if not cid then return nil, "missing cid" end
  local segments = {}
  for i = 2, #lines do
    local seg, err = Phi.parseCliSegmentLine(lines[i])
    if not seg then
      return nil, "bad segment line " .. i .. ": " .. tostring(err)
    end
    seg.moveX = clamp(seg.moveX, -1, 1)
    seg.moveY = clamp(seg.moveY, -1, 1)
    seg.seconds = clamp(seg.seconds, 0.02, 10.0)
    segments[#segments + 1] = seg
  end
  return { cid = cid, segments = segments }
end

function AgentBridge:pollInput(now)
  if type(now) == "number" and now < self.nextInputAt then return false end
  self.nextInputAt = (now or 0) + self.inputPeriod
  local text = readFile(self:filePath("own-input.txt"))
  if not text then return false end
  local cmd, err = AgentBridge.parseInputCommand(text)
  if not cmd then
    self.inputError = err
    return false
  end
  if cmd.cid <= (self.lastInputCid or 0) then return false end
  self.inputError = nil
  self.lastInputCid = cmd.cid
  local stamp = now or os.clock()
  self.lastExternalAt = stamp
  self.lastInputAt = stamp
  if #cmd.segments == 0 then
    self.segments = nil
    self.releasePending = true
  else
    self.segments = cmd.segments
    self.segmentIndex = 1
    self.segmentAt = now or 0
    self.segmentFresh = true
    self.releasePending = nil
  end
  return true
end

function AgentBridge:sample(now)
  self.phiAdapter = self.phiAdapter or Phi.newAdapter()
  local segments = self.segments
  if not segments then
    if self.releasePending then
      self.releasePending = nil
      return Phi.empty()
    end
    return nil
  end
  local seg = segments[self.segmentIndex]
  local fireTokens = self.segmentFresh == true
  self.segmentFresh = nil
  while seg and (now - self.segmentAt) >= seg.seconds do
    self.segmentAt = self.segmentAt + seg.seconds
    self.segmentIndex = self.segmentIndex + 1
    seg = segments[self.segmentIndex]
    fireTokens = true
  end
  if not seg then
    self.segments = nil
    return Phi.empty()
  end
  return Phi.fromCli(self.phiAdapter, {
    moveX = seg.moveX,
    moveY = seg.moveY,
    aimDeg = seg.aimDeg,
    tokens = fireTokens and seg.tokens or nil,
  })
end

-- ---- Thought parsing (player-thought.txt) ---------------------------------

function AgentBridge:pollThought(now)
  local raw = readFile(self:filePath("player-thought.txt"))
  if not raw then return end
  local trimmed = raw:gsub("^%s+", ""):gsub("%s+$", "")
  if trimmed == "" then return end
  local parsed
  if trimmed:sub(1, 1) == "{" then
    local obj = AgentBridge.jsonDecode(trimmed)
    if type(obj) == "table" and obj.id ~= nil then
      parsed = {
        id = obj.id,
        text = type(obj.text) == "string" and obj.text or "",
        stance = type(obj.stance) == "string" and obj.stance or "balanced",
        ttl = tonumber(obj.ttl) or 20,
        personaTag = type(obj.personaTag) == "string" and obj.personaTag or nil,
      }
    end
  else
    local first, rest = raw:match("^([^\r\n]+)\r?\n?(.*)$")
    if first then
      local id, stance, ttl = first:match("^%s*(%S+)%s+(%S+)%s*(%S*)%s*$")
      if id then
        parsed = {
          id = tonumber(id) or id,
          stance = stance or "balanced",
          ttl = tonumber(ttl) or 20,
          text = (rest or ""):gsub("[\r\n]+$", ""),
          personaTag = nil,
        }
      end
    end
  end
  if not parsed then return end
  local key = tostring(parsed.id)
  if key ~= self.lastThoughtCid then
    self.lastThoughtCid = key
    parsed.receivedAt = now
    self.thought = parsed
  end
end

function AgentBridge:activeThought(now)
  local t = self.thought
  if not t then return nil end
  if t.stance == "clear" or t.text == "" then return nil end
  if t.ttl and t.ttl > 0 and t.receivedAt and (now - t.receivedAt) > t.ttl then
    return nil
  end
  return {
    id = t.id,
    text = t.text,
    stance = t.stance,
    ttl = t.ttl,
    personaTag = t.personaTag,
  }
end

-- ---- Modal file RPCs (guestui-cmd.txt, exit-vote.txt, talk.txt) -----------

local function writeReply(path, cid, ok, detail)
  local tag = ok and "ok" or "err"
  local suffix = detail and detail ~= "" and (" " .. tostring(detail)) or ""
  atomicWrite(path, ("%s %s%s\n"):format(tostring(cid), tag, suffix))
end

local function listActiveScreens(g)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then return {} end
  local out, seen = {}, {}
  if type(g.ActiveScreenOrder) == "table" then
    for _, name in ipairs(g.ActiveScreenOrder) do
      if type(name) == "string" and name ~= "" and name ~= "HUDScreen" and g.ActiveScreens[name] ~= nil and not seen[name] then
        seen[name] = true
        out[#out + 1] = name
      end
    end
  end
  local extra = {}
  for name, scr in pairs(g.ActiveScreens) do
    if type(name) == "string" and name ~= "" and name ~= "HUDScreen" and scr ~= nil and not seen[name] then
      extra[#extra + 1] = name
    end
  end
  table.sort(extra)
  for _, name in ipairs(extra) do out[#out + 1] = name end
  return out
end

local function safeDisplayName(g, key)
  if type(key) ~= "string" or key == "" then return nil end
  if type(g) == "table" and type(g.GetDisplayName) == "function" then
    local ok, txt = pcall(g.GetDisplayName, { Text = key })
    if ok and type(txt) == "string" and txt ~= "" and txt ~= key then return txt end
  end
  return nil
end

local helpTextDescCache = {}

local function stripTextFormatting(str, g)
  if type(str) ~= "string" then return str end
  local out = str
  if type(g) == "table" then
    out = out:gsub("{%$([%w_%.]+)}", function(pathStr)
      local cur = g
      for part in pathStr:gmatch("[^%.]+") do
        if type(cur) ~= "table" then return "" end
        local idx = tonumber(part)
        cur = cur[idx or part]
      end
      if type(cur) == "number" or type(cur) == "string" then return tostring(cur) end
      return ""
    end)
  end
  out = out:gsub("{#[^}]*}", "")
  out = out:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return out
end

local function loadHelpTextDescriptions(contentDir)
  if type(contentDir) ~= "string" or contentDir == "" then return nil end
  if helpTextDescCache[contentDir] ~= nil then
    return helpTextDescCache[contentDir] or nil
  end
  local map = {}
  local loadedAny = false
  for _, lang in ipairs({ "zh-CN", "en" }) do
    local p = joinPath(joinPath(joinPath(contentDir, "Game"), "Text"), joinPath(lang, "HelpText." .. lang .. ".sjson"))
    local raw = readFile(p)
    if type(raw) == "string" and #raw > 0 then
      for id, tail in raw:gmatch('Id%s*=%s*"([%w_]+)"([^}]+)}') do
        local desc = tail:match('Description%s*=%s*"([^"]+)"')
        if id and desc and not map[id] then
          map[id] = desc
          loadedAny = true
        end
      end
      if loadedAny then break end
    end
  end
  helpTextDescCache[contentDir] = loadedAny and map or false
  return loadedAny and map or nil
end

local function safeDescription(g, key, contentDir)
  if type(key) ~= "string" or key == "" then return nil end
  local disp = safeDisplayName(g, key)
  if type(g) == "table" and type(g.GetDisplayName) == "function" then
    local ok, txt = pcall(g.GetDisplayName, { Text = key, UseDescription = true })
    if ok and type(txt) == "string" and txt ~= "" and txt ~= key and txt ~= disp then
      return stripTextFormatting(txt, g)
    end
  end
  local map = loadHelpTextDescriptions(contentDir)
  if map and type(map[key]) == "string" then
    return stripTextFormatting(map[key], g)
  end
  return nil
end

local function buttonLabelOf(g, key, comp)
  local data = type(comp.Data) == "table" and comp.Data or nil
  local raw = comp.CardName
    or comp.WeaponName
    or comp.TraitName
    or comp.ItemName
    or comp.UpgradeName
    or (data and (data.DisplayName or data.Name or data.ItemName))
    or comp.DisplayName
    or comp.Text
    or comp.Name
    or key
  if type(raw) == "string" and raw ~= "" then
    local disp = safeDisplayName(g, raw)
    if disp then return disp end
    return raw
  end
  return tostring(key or comp.Id or "")
end

local function tableLength(t)
  if type(t) ~= "table" then return 0 end
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

local function evaluateQuestRequirements(g, questData, includeItems)
  if type(g) ~= "table" or type(questData) ~= "table" then
    return { completedCount = 0, totalCount = 0, items = arr({}) }
  end
  local reqs = questData.DisplayedCompleteGameStateRequirements or questData.CompleteGameStateRequirements
  if type(reqs) ~= "table" then
    return { completedCount = 0, totalCount = 0, items = arr({}) }
  end
  local doneCount, totalCount = 0, 0
  local items = {}
  for _, req in ipairs(reqs) do
    if type(req) == "table" then
      local val = g
      local path = req.Path or req.PathTrue or req.PathFalse
      if type(path) == "table" then
        for _, sub in ipairs(path) do
          if type(val) ~= "table" then val = nil; break end
          val = val[sub]
        end
      end
      if req.UseLength then
        val = tableLength(val)
      elseif type(req.CountOf) == "table" then
        local c = 0
        if type(val) == "table" then
          for _, k in ipairs(req.CountOf) do
            if val[k] then c = c + 1 end
          end
        end
        val = c
      end
      if req.Value ~= nil and type(req.Value) == "number" then
        local cur = type(val) == "number" and val or 0
        local goal = req.Value
        local complete = cur >= goal
        totalCount = totalCount + 1
        if complete then doneCount = doneCount + 1 end
        if includeItems and #items < 32 then
          local pKey = (type(path) == "table" and tostring(path[#path])) or "Progress"
          items[#items + 1] = {
            key = pKey,
            label = safeDisplayName(g, pKey) or pKey,
            complete = complete,
            current = cur,
            goal = goal,
          }
        end
      elseif type(req.PathTrue) == "table" and #req.PathTrue > 0 then
        local numKeys = #req.PathTrue
        local finalKey = req.PathTrue[numKeys]
        if questData.DisplaySemiFinalRequirementKey and numKeys >= 2 then
          finalKey = req.PathTrue[numKeys - 1]
        end
        local complete = (val ~= nil and val ~= false)
        totalCount = totalCount + 1
        if complete then doneCount = doneCount + 1 end
        if includeItems and #items < 32 then
          items[#items + 1] = {
            key = tostring(finalKey),
            label = safeDisplayName(g, tostring(finalKey)) or tostring(finalKey),
            complete = complete,
          }
        end
      elseif type(req.HasAll) == "table" then
        for _, k in ipairs(req.HasAll) do
          local complete = type(val) == "table" and (
            val[k] ~= nil and val[k] ~= false
            or (type(req.AllowSubstitutions) == "table" and req.AllowSubstitutions[k] ~= nil and val[req.AllowSubstitutions[k]] ~= nil and val[req.AllowSubstitutions[k]] ~= false)
          ) or false
          totalCount = totalCount + 1
          if complete then doneCount = doneCount + 1 end
          if includeItems and #items < 32 then
            items[#items + 1] = {
              key = tostring(k),
              label = safeDisplayName(g, tostring(k)) or tostring(k),
              complete = complete,
            }
          end
        end
      elseif type(req.HasAny) == "table" then
        for _, k in ipairs(req.HasAny) do
          local complete = (type(val) == "table" and val[k] ~= nil and val[k] ~= false) or false
          totalCount = totalCount + 1
          if complete then doneCount = doneCount + 1 end
          if includeItems and #items < 32 then
            items[#items + 1] = {
              key = tostring(k),
              label = safeDisplayName(g, tostring(k)) or tostring(k),
              complete = complete,
            }
          end
        end
      end
    end
  end
  return {
    completedCount = doneCount,
    totalCount = totalCount,
    items = arr(items),
  }
end

local function questStandingOf(g, questData, comp)
  local gs = type(g) == "table" and type(g.GameState) == "table" and g.GameState or nil
  local statusTbl = gs and type(gs.QuestStatus) == "table" and gs.QuestStatus or nil
  local qName = type(questData) == "table" and questData.Name or nil
  if statusTbl and qName and statusTbl[qName] == "CashedOut" then
    return "cashedout"
  end
  if type(comp) == "table" and comp.OnPressedFunctionName == "CashOutQuest" then
    return "ready"
  end
  if type(g) == "table" and type(g.IsGameStateEligible) == "function" and type(questData) == "table"
    and questData.CompleteGameStateRequirements ~= nil then
    local okE, elig = pcall(g.IsGameStateEligible, questData, questData.CompleteGameStateRequirements)
    if okE and elig == true then return "ready" end
  end
  return "incomplete"
end

local function inspectQuestLogScreen(g, screen, contentDir)
  if type(screen) ~= "table" then return nil end
  local comps = type(screen.Components) == "table" and screen.Components or {}
  local numItems = tonumber(screen.NumItems) or 0
  local scrollOffset = tonumber(screen.ScrollOffset) or 0
  local itemsPerPage = tonumber(screen.ItemsPerPage) or 10
  local gs = type(g) == "table" and type(g.GameState) == "table" and g.GameState or nil
  local viewedTbl = gs and type(gs.QuestsViewed) == "table" and gs.QuestsViewed or {}
  local buttonPrefix = type(screen.ButtonName) == "string" and screen.ButtonName or "QuestButton"
  local quests = {}
  local selectedQuest = nil

  local maxScan = numItems > 0 and numItems or 64
  for idx = 1, maxScan do
    local bKey = buttonPrefix .. tostring(idx)
    local comp = comps[bKey]
    if type(comp) ~= "table" then
      if numItems > 0 then break end
    else
      local qData = type(comp.Data) == "table" and comp.Data or nil
      local qName = qData and type(qData.Name) == "string" and qData.Name or tostring(bKey)
      local qTitle = safeDisplayName(g, qName) or qName
      local status = questStandingOf(g, qData, comp)
      local isSelected = (screen.SelectedButton == comp)
        or (screen.SelectedButton == nil and type(screen.ClipboardText) == "string" and screen.ClipboardText == qName)
      local visIdx = idx - scrollOffset
      local visibleOnPage = (visIdx >= 1 and visIdx <= itemsPerPage)
      local rewardRes = qData and type(qData.RewardResourceName) == "string" and qData.RewardResourceName or nil
      local rewardAmt = qData and isFinite(qData.RewardResourceAmount) and qData.RewardResourceAmount or nil
      local rewardDisp = rewardRes and (safeDisplayName(g, rewardRes) or rewardRes) or nil
      local reqEval = evaluateQuestRequirements(g, qData, isSelected)
      local row = {
        index = idx,
        id = comp.Id,
        key = bKey,
        name = qName,
        title = qTitle,
        status = status,
        viewed = viewedTbl[qName] == true,
        selected = isSelected,
        visibleOnPage = visibleOnPage,
        canCashOut = (comp.OnPressedFunctionName == "CashOutQuest"),
        rewardResource = rewardRes,
        rewardDisplayName = rewardDisp,
        rewardAmount = rewardAmt,
        completedCount = reqEval.completedCount,
        totalCount = reqEval.totalCount,
      }
      quests[#quests + 1] = row
      if isSelected then
        selectedQuest = {
          index = idx,
          id = comp.Id,
          key = bKey,
          name = qName,
          title = qTitle,
          description = safeDescription(g, qName, contentDir),
          status = status,
          viewed = viewedTbl[qName] == true,
          canCashOut = (comp.OnPressedFunctionName == "CashOutQuest"),
          rewardResource = rewardRes,
          rewardDisplayName = rewardDisp,
          rewardAmount = rewardAmt,
          completedCount = reqEval.completedCount,
          totalCount = reqEval.totalCount,
          requirements = reqEval.items,
        }
      end
    end
  end

  return {
    totalQuests = #quests,
    numToCashOut = tonumber(screen.NumToCashOut) or 0,
    scrollOffset = scrollOffset,
    itemsPerPage = itemsPerPage,
    progressPageOffset = tonumber(screen.ProgressPageOffset) or 0,
    selectedQuest = selectedQuest,
    quests = arr(quests),
  }
end

local function hasEventWaiters(g, eventName)
  if type(g) ~= "table" or type(g._eventListeners) ~= "table" then return nil end
  local list = g._eventListeners[eventName]
  return type(list) == "table" and next(list) ~= nil
end

local function findTextLinesTable(g, sourceName, linesName)
  if type(g) ~= "table" or type(linesName) ~= "string" or linesName == "" then return nil end
  local function searchData(data)
    if type(data) ~= "table" then return nil end
    for k, sets in pairs(data) do
      if type(k) == "string" and k:match("TextLineSets$") and type(sets) == "table" and type(sets[linesName]) == "table" then
        return sets[linesName]
      end
    end
    return nil
  end
  if type(sourceName) == "string" and sourceName ~= "" then
    local src = (type(g.EnemyData) == "table" and g.EnemyData[sourceName])
      or (type(g.LootData) == "table" and g.LootData[sourceName])
      or (type(g.NPCVariantData) == "table" and g.NPCVariantData[sourceName])
    local found = searchData(src)
    if found then return found end
  end
  for _, dict in ipairs({ g.ActiveEnemies, g.EnemyData, g.NPCVariantData, g.LootData }) do
    if type(dict) == "table" then
      for _, data in pairs(dict) do
        local found = searchData(data)
        if found then return found end
      end
    end
  end
  return nil
end

local function findChoiceDefsInLines(linesTbl, textKey, wantCount)
  if type(linesTbl) ~= "table" then return nil end
  local fallbackChoices = nil
  local function walk(node, depth)
    if type(node) ~= "table" or depth > 8 then return nil end
    if type(node.Choices) == "table" and #node.Choices > 0 then
      local cueId = type(node.Cue) == "string" and (node.Cue ~= "/EmptyCue" and node.Cue:sub(5) or node.Cue) or nil
      if textKey and (cueId == textKey or node.Text == textKey) then
        return node.Choices
      end
      if not fallbackChoices and (not wantCount or #node.Choices == wantCount) then
        fallbackChoices = node.Choices
      end
    end
    for i = 1, #node do
      local hit = walk(node[i], depth + 1)
      if hit then return hit end
    end
    return nil
  end
  return walk(linesTbl, 0) or fallbackChoices
end

local function inspectDialogueUi(g, room, view, runtimeCtx)
  local sharedDlg = room and type(room.dlg) == "table" and room.dlg or nil
  local dialogScreen = type(g) == "table" and type(g.ActiveScreens) == "table" and g.ActiveScreens.Dialog or nil
  local talkLocalActive = type(view) == "table" and type(view.talkLocal) == "table"
    and (view.talkLocal.active == true or view.talkLocal.current ~= nil)
  local localPlaying = (type(dialogScreen) == "table") or (type(g) == "table" and g.PlayingTextLines == true) or talkLocalActive

  if sharedDlg then
    local spk = type(sharedDlg.spk) == "string" and sharedDlg.spk
      or (type(sharedDlg.src) == "string" and sharedDlg.src) or nil
    local textKey = type(sharedDlg.key) == "string" and sharedDlg.key or nil
    local textVal = (type(sharedDlg.raw) == "string" and sharedDlg.raw ~= "" and sharedDlg.raw)
      or (textKey and safeDisplayName(g, textKey)) or textKey
    local choices = {}
    if type(sharedDlg.choices) == "table" then
      for idx, ch in ipairs(sharedDlg.choices) do
        local cKey = type(ch) == "table" and (ch.key or ch.ChoiceText or ch.text) or (type(ch) == "string" and ch or nil)
        choices[#choices + 1] = {
          index = idx,
          key = cKey,
          label = (cKey and safeDisplayName(g, cKey)) or cKey or ("Option " .. tostring(idx)),
        }
      end
    end
    return {
      active = true,
      shared = true,
      mode = "shared",
      speaker = spk,
      speakerDisplayName = safeDisplayName(g, spk) or spk,
      source = sharedDlg.src,
      sourceDisplayName = safeDisplayName(g, sharedDlg.src) or sharedDlg.src,
      textLinesName = sharedDlg.set or sharedDlg.name,
      textKey = textKey,
      text = textVal,
      waitingFor = (#choices > 0) and "choice" or "next",
      choices = arr(choices),
      vote = sharedDlg.vote,
      data = sharedDlg,
    }
  end

  if not localPlaying then return nil end

  local lineHistory = type(runtimeCtx) == "table" and type(runtimeCtx.lineHistory) == "table" and runtimeCtx.lineHistory or nil
  local lastEntry = lineHistory and #lineHistory > 0 and lineHistory[#lineHistory] or nil
  local spk = type(lastEntry) == "table" and type(lastEntry.SpeakerName) == "string" and lastEntry.SpeakerName or nil
  local srcName = type(lastEntry) == "table" and type(lastEntry.SourceName) == "string" and lastEntry.SourceName or nil
  local textKey = type(lastEntry) == "table" and type(lastEntry.Text) == "string" and lastEntry.Text or nil
  local rawText = type(lastEntry) == "table" and type(lastEntry.RawText) == "string" and lastEntry.RawText or nil
  local textVal = (rawText and rawText ~= "" and rawText)
    or (textKey and safeDisplayName(g, textKey))
    or textKey
  local linesName = (type(dialogScreen) == "table" and type(dialogScreen.ClipboardText) == "string" and dialogScreen.ClipboardText)
    or (type(view) == "table" and type(view.talkLocal) == "table" and type(view.talkLocal.current) == "table"
        and type(view.talkLocal.current.lines) == "table" and view.talkLocal.current.lines.Name)
    or nil

  local choiceIds = (type(dialogScreen) == "table" and type(dialogScreen.ChoiceIds) == "table") and dialogScreen.ChoiceIds or {}
  local choiceWaiting = hasEventWaiters(g, "NarrativeLineChoiceInput")
  local nextWaiting = hasEventWaiters(g, "NarrativeLineNextInput")
  local waitingFor = "playing"
  if choiceWaiting == true or (choiceWaiting == nil and #choiceIds > 0) then
    waitingFor = "choice"
  elseif nextWaiting == true then
    waitingFor = "next"
  end

  local choices = {}
  if #choiceIds > 0 then
    local linesTbl = (type(view) == "table" and type(view.talkLocal) == "table" and type(view.talkLocal.current) == "table" and view.talkLocal.current.lines)
      or findTextLinesTable(g, srcName, linesName)
    local choiceDefs = findChoiceDefsInLines(linesTbl, textKey, #choiceIds)
    for idx, cid in ipairs(choiceIds) do
      local def = type(choiceDefs) == "table" and choiceDefs[idx] or nil
      local cKey = type(def) == "table" and type(def.ChoiceText) == "string" and def.ChoiceText or nil
      choices[#choices + 1] = {
        index = idx,
        id = cid,
        key = cKey,
        label = (cKey and safeDisplayName(g, cKey)) or cKey or ("Choice " .. tostring(idx)),
      }
    end
  end

  return {
    active = true,
    shared = false,
    mode = talkLocalActive and "private" or "local",
    speaker = spk,
    speakerDisplayName = safeDisplayName(g, spk) or spk,
    source = srcName,
    sourceDisplayName = safeDisplayName(g, srcName) or srcName,
    textLinesName = linesName,
    textKey = textKey,
    text = textVal,
    waitingFor = waitingFor,
    choices = arr(choices),
  }
end

local function inspectActiveScreen(g, room, view, runtimeCtx)
  local screens = listActiveScreens(g)
  if #screens == 0 then return nil end
  local topName = screens[#screens]
  local screen = g.ActiveScreens[topName]
  if type(screen) ~= "table" then return nil end
  local screenName = tostring(screen.Name or topName)
  local comps = type(screen.Components) == "table" and screen.Components or {}
  local hasExists = type(g.IdExists) == "function"
  local hasUseable = type(g.IsUseable) == "function"
  local keys = {}
  for k in pairs(comps) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b)
    local ca, cb = comps[a], comps[b]
    local ia = type(ca) == "table" and type(ca.Index) == "number" and ca.Index or nil
    local ib = type(cb) == "table" and type(cb.Index) == "number" and cb.Index or nil
    if ia and ib and ia ~= ib then return ia < ib end
    if ia and not ib then return true end
    if ib and not ia then return false end
    return tostring(a) < tostring(b)
  end)
  local selectedComp = screen.SelectedButton or screen.SelectedItem
  local selectedId, selectedKey, selectedName = nil, nil, nil
  local buttons, items = {}, {}
  for _, k in ipairs(keys) do
    local comp = comps[k]
    if type(comp) == "table" and type(comp.Id) == "number" and comp.Id > 0 then
      local pressFn = type(comp.OnPressedFunctionName) == "string" and comp.OnPressedFunctionName ~= "" and comp.OnPressedFunctionName or nil
      local hoverFn = type(comp.OnMouseOverFunctionName) == "string" and comp.OnMouseOverFunctionName ~= "" and comp.OnMouseOverFunctionName or nil
      if pressFn or hoverFn then
        local existsOk = true
        if hasExists then
          local okEx, ex = pcall(g.IdExists, { Id = comp.Id })
          existsOk = (okEx and ex == true)
        end
        if existsOk then
          local usable = true
          if hasUseable then
            local okUs, us = pcall(g.IsUseable, { Id = comp.Id })
            if okUs and type(us) == "boolean" then usable = us end
          end
          local hotkey = type(comp.ControlHotkey) == "string" and comp.ControlHotkey ~= "" and comp.ControlHotkey or nil
          if not hotkey and type(comp.ControlHotkeys) == "table" and type(comp.ControlHotkeys[1]) == "string" then
            hotkey = comp.ControlHotkeys[1]
          end
          local data = type(comp.Data) == "table" and comp.Data or nil
          local itemName = data and type(data.Name) == "string" and data.Name or nil
          local isSel = (selectedComp ~= nil and selectedComp == comp)
            or (selectedComp == nil and itemName ~= nil and screen.ClipboardText == itemName)
          if isSel then
            selectedId = comp.Id
            selectedKey = tostring(k)
            selectedName = itemName or buttonLabelOf(g, k, comp)
          end
          local label = buttonLabelOf(g, k, comp)
          if pressFn and #buttons < 40 then
            buttons[#buttons + 1] = {
              id = comp.Id,
              key = tostring(k),
              name = itemName,
              label = label,
              usable = usable,
              selected = isSel or nil,
              hotkey = hotkey,
              equipped = (comp.Equipped == true) or (data and data.Equipped == true) or nil,
              unlocked = (comp.Unlocked ~= nil and (comp.Unlocked == true)) or (data and data.Unlocked ~= nil and (data.Unlocked == true)) or nil,
              cost = (isFinite(comp.Cost) and comp.Cost) or (data and isFinite(data.Cost) and data.Cost) or nil,
              fn = pressFn,
            }
          end
          if #items < 64 then
            items[#items + 1] = {
              id = comp.Id,
              index = type(comp.Index) == "number" and comp.Index or nil,
              key = tostring(k),
              name = itemName,
              label = label,
              usable = usable,
              selected = isSel or nil,
              hotkey = hotkey,
              pressFn = pressFn,
              hoverFn = hoverFn,
              cost = (isFinite(comp.Cost) and comp.Cost) or (data and isFinite(data.Cost) and data.Cost) or nil,
            }
          end
        end
      end
    end
  end
  local contentDir = type(runtimeCtx) == "table" and runtimeCtx.contentDir or nil
  local out = {
    name = screenName,
    selectedId = selectedId,
    selectedKey = selectedKey,
    selectedName = selectedName,
    numItems = tonumber(screen.NumItems) or nil,
    scrollOffset = tonumber(screen.ScrollOffset) or nil,
    itemsPerPage = tonumber(screen.ItemsPerPage) or nil,
    buttons = arr(buttons),
    items = arr(items),
  }
  if screenName == "QuestLog" or topName == "QuestLog" then
    out.questLog = inspectQuestLogScreen(g, screen, contentDir)
  elseif screenName == "Dialog" or topName == "Dialog" then
    out.dialogue = inspectDialogueUi(g, room, view, runtimeCtx)
  end
  return out
end

local function matchScreenComponent(g, screen, targetArg, requirePress)
  if type(screen) ~= "table" or type(screen.Components) ~= "table" then return nil, nil end
  local comps = screen.Components
  local rawStr = tostring(targetArg or "")
  local numVal = tonumber(rawStr)
  local explicitIdx = tonumber(rawStr:match("^#(%d+)$") or rawStr:match("^index=(%d+)$") or "")
  if rawStr == "selected" then
    local sel = screen.SelectedButton or screen.SelectedItem
    if type(sel) == "table" and (not requirePress or type(sel.OnPressedFunctionName) == "string") then
      return sel, "selected"
    end
  end

  local keys = {}
  for k in pairs(comps) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)

  local function eligible(comp)
    if type(comp) ~= "table" or type(comp.Id) ~= "number" or comp.Id <= 0 then return false end
    if requirePress then
      return type(comp.OnPressedFunctionName) == "string" and comp.OnPressedFunctionName ~= ""
    end
    return (type(comp.OnMouseOverFunctionName) == "string" and comp.OnMouseOverFunctionName ~= "")
      or (type(comp.OnPressedFunctionName) == "string" and comp.OnPressedFunctionName ~= "")
  end

  -- 1. Exact numeric component Id
  if numVal then
    for _, k in ipairs(keys) do
      local comp = comps[k]
      if eligible(comp) and comp.Id == numVal then return comp, tostring(k) end
    end
  end

  -- 2. Explicit #index / index=N, or 1-based item Index when numVal is not an Id
  local wantIdx = explicitIdx or numVal
  if wantIdx then
    for _, k in ipairs(keys) do
      local comp = comps[k]
      if eligible(comp) and comp.Index == wantIdx then return comp, tostring(k) end
    end
  end

  -- 3. Exact component key, hotkey, Data.Name, or localized label
  local low = rawStr:lower()
  for _, k in ipairs(keys) do
    local comp = comps[k]
    if eligible(comp) then
      local data = type(comp.Data) == "table" and comp.Data or nil
      local dName = data and type(data.Name) == "string" and data.Name or nil
      local lbl = buttonLabelOf(g, k, comp)
      if tostring(k) == rawStr or tostring(k):lower() == low
        or (dName and (dName == rawStr or dName:lower() == low))
        or (lbl == rawStr or lbl:lower() == low)
        or (comp.ControlHotkey == rawStr) then
        return comp, tostring(k)
      end
      if type(comp.ControlHotkeys) == "table" then
        for _, hk in ipairs(comp.ControlHotkeys) do
          if hk == rawStr then return comp, tostring(k) end
        end
      end
    end
  end

  -- 4. Substring match on Data.Name or label
  if #low >= 2 then
    for _, k in ipairs(keys) do
      local comp = comps[k]
      if eligible(comp) then
        local data = type(comp.Data) == "table" and comp.Data or nil
        local dName = data and type(data.Name) == "string" and data.Name or nil
        local lbl = buttonLabelOf(g, k, comp)
        if (dName and dName:lower():find(low, 1, true))
          or (lbl and lbl:lower():find(low, 1, true)) then
          return comp, tostring(k)
        end
      end
    end
  end
  return nil, nil
end

local function selectActiveScreenItem(g, targetArg, wantedName)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then
    return nil, "no_active_screens"
  end
  local screens = listActiveScreens(g)
  if #screens == 0 then return nil, "no_open_screen" end
  local targetName = (type(wantedName) == "string" and wantedName ~= "" and g.ActiveScreens[wantedName] ~= nil)
    and wantedName or screens[#screens]
  local screen = g.ActiveScreens[targetName]
  if type(screen) ~= "table" then return nil, "screen_missing" end

  local comp, compKey = matchScreenComponent(g, screen, targetArg, false)
  if not comp then
    return nil, "screen_item_not_found"
  end

  local function doSelect()
    -- Auto-scroll paged QuestLog lists if the target item index is outside the current page window.
    if type(comp.Index) == "number" and type(screen.ItemsPerPage) == "number" and screen.ItemsPerPage > 0
      and type(g.QuestLogUpdateVisibility) == "function" then
      local curOffset = tonumber(screen.ScrollOffset) or 0
      if comp.Index <= curOffset then
        screen.ScrollOffset = math.max(0, comp.Index - 1)
        g.QuestLogUpdateVisibility(screen, {})
      elseif comp.Index > curOffset + screen.ItemsPerPage then
        screen.ScrollOffset = math.max(0, comp.Index - screen.ItemsPerPage)
        g.QuestLogUpdateVisibility(screen, {})
      end
    end
    if type(g.TeleportCursor) == "function" and isFinite(comp.X) and isFinite(comp.Y) then
      pcall(g.TeleportCursor, { OffsetX = comp.X, OffsetY = comp.Y, ForceUseCheck = true })
    end
    if type(comp.OnMouseOverFunctionName) == "string" and comp.OnMouseOverFunctionName ~= "" then
      if type(g.CallFunctionName) == "function" then
        g.CallFunctionName(comp.OnMouseOverFunctionName, comp)
      elseif type(g[comp.OnMouseOverFunctionName]) == "function" then
        g[comp.OnMouseOverFunctionName](comp)
      end
    else
      screen.SelectedButton = comp
    end
  end

  if type(g.thread) == "function" then
    local okT, errT = pcall(g.thread, doSelect)
    if not okT then return nil, tostring(errT) end
  else
    local okS, errS = pcall(doSelect)
    if not okS then return nil, tostring(errS) end
  end
  local itemName = type(comp.Data) == "table" and comp.Data.Name or compKey
  return true, tostring(targetName) .. ":select:" .. tostring(itemName or comp.Id)
end

local function clickActiveScreen(g, targetArg, wantedName)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then
    return nil, "no_active_screens"
  end
  local screens = listActiveScreens(g)
  if #screens == 0 then return nil, "no_open_screen" end
  local targetName = (type(wantedName) == "string" and wantedName ~= "" and g.ActiveScreens[wantedName] ~= nil)
    and wantedName or screens[#screens]
  local screen = g.ActiveScreens[targetName]
  if type(screen) ~= "table" then return nil, "screen_missing" end
  local numId = tonumber(targetArg)
  local payload = numId or tostring(targetArg or "Cancel")

  -- Retail NPC Dialog screen (NarrativeLogic.lua:984-1000) does NOT wait on
  -- "ScreenInputDialog": normal lines waitUntil("NarrativeLineNextInput") and
  -- branch choices waitUntil("NarrativeLineChoiceInput") with a ChoiceIds entry.
  if (targetName == "Dialog" or screen.Name == "Dialog") and type(g.notifyExistingWaiters) == "function" then
    local choiceWaiting = hasEventWaiters(g, "NarrativeLineChoiceInput")
    local hasChoices = type(screen.ChoiceIds) == "table" and #screen.ChoiceIds > 0
    if choiceWaiting == true or (choiceWaiting == nil and hasChoices) then
      local chosen = nil
      if numId and hasChoices then
        for _, cid in ipairs(screen.ChoiceIds) do
          if cid == numId then chosen = cid; break end
        end
        if not chosen and numId >= 1 and numId <= #screen.ChoiceIds then
          chosen = screen.ChoiceIds[numId]
        end
      end
      chosen = chosen or (hasChoices and screen.ChoiceIds[1]) or numId
      if chosen ~= nil and type(g.NotifyResultsTable) == "table" then
        g.NotifyResultsTable["NarrativeLineChoiceInput"] = chosen
      end
      local okC, errC = pcall(g.notifyExistingWaiters, "NarrativeLineChoiceInput")
      if okC then return true, "Dialog:choice:" .. tostring(chosen) end
      return nil, tostring(errC)
    end
    local nextWaiting = hasEventWaiters(g, "NarrativeLineNextInput")
    if nextWaiting == true or (nextWaiting == nil and g.PlayingTextLines == true) then
      local okL, errL = pcall(g.notifyExistingWaiters, "NarrativeLineNextInput")
      if okL then return true, "Dialog:next" end
      return nil, tostring(errL)
    end
    if nextWaiting == false then
      return nil, "dialog_not_waiting_input"
    end
  end

  local matchedComp = matchScreenComponent(g, screen, targetArg, true)
  if matchedComp and type(matchedComp.Id) == "number" then
    local isHotkey = (not numId) and (matchedComp.ControlHotkey == payload)
    if not isHotkey and not numId and type(matchedComp.ControlHotkeys) == "table" then
      for _, hk in ipairs(matchedComp.ControlHotkeys) do
        if hk == payload then isHotkey = true; break end
      end
    end
    if not isHotkey then
      payload = matchedComp.Id
    end
  end

  local notifyName = "ScreenInput" .. tostring(screen.Name or targetName)
  local screenWaiting = hasEventWaiters(g, notifyName)
  if type(g.NotifyResultsTable) == "table" and type(g.notifyExistingWaiters) == "function"
    and screenWaiting ~= false then
    g.NotifyResultsTable[notifyName] = payload
    local okN, errN = pcall(g.notifyExistingWaiters, notifyName)
    if okN then return true, tostring(targetName) .. ":" .. tostring(payload) end
    return nil, tostring(errN)
  end
  if matchedComp and type(matchedComp.OnPressedFunctionName) == "string" and type(g.CallFunctionName) == "function" then
    local okC, errC = pcall(g.CallFunctionName, matchedComp.OnPressedFunctionName, screen, matchedComp)
    if okC then return true, tostring(targetName) .. ":" .. tostring(payload) end
    return nil, tostring(errC)
  end
  return nil, "screen_button_not_found"
end

local SCROLL_TARGET_KEYS = {
  up = { "ScrollUp", "MenuUp" },
  down = { "ScrollDown", "MenuDown" },
  left = { "ScrollLeft", "MenuLeft" },
  right = { "ScrollRight", "MenuRight" },
}

local function scrollActiveScreen(g, dirArg, wantedName)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then
    return nil, "no_active_screens"
  end
  local screens = listActiveScreens(g)
  if #screens == 0 then return nil, "no_open_screen" end
  local targetName = (type(wantedName) == "string" and wantedName ~= "" and g.ActiveScreens[wantedName] ~= nil)
    and wantedName or screens[#screens]
  local screen = g.ActiveScreens[targetName]
  if type(screen) ~= "table" then return nil, "screen_missing" end
  local dir = tostring(dirArg or ""):lower()
  local candidates = SCROLL_TARGET_KEYS[dir]
  if not candidates then return nil, "invalid_scroll_dir" end
  for _, cand in ipairs(candidates) do
    local comp = matchScreenComponent(g, screen, cand, true)
    if comp then
      local usable = (type(g.IsUseable) ~= "function") or (g.IsUseable({ Id = comp.Id }) ~= false)
      if usable then
        return clickActiveScreen(g, comp.Id, targetName)
      end
    end
  end
  if (dir == "up" or dir == "down") and type(screen.ItemsPerPage) == "number" and type(screen.NumItems) == "number"
    and type(g.QuestLogUpdateVisibility) == "function" then
    local cur = tonumber(screen.ScrollOffset) or 0
    local step = screen.ItemsPerPage
    local nextOff = dir == "down"
      and math.min(math.max(0, screen.NumItems - step), cur + step)
      or math.max(0, cur - step)
    if nextOff == cur then return nil, "scroll_at_boundary" end
    screen.ScrollOffset = nextOff
    if type(g.thread) == "function" then
      pcall(g.thread, g.QuestLogUpdateVisibility, screen, dir == "down" and { ScrolledDown = true } or { ScrolledUp = true })
    else
      pcall(g.QuestLogUpdateVisibility, screen, dir == "down" and { ScrolledDown = true } or { ScrolledUp = true })
    end
    return true, tostring(targetName) .. ":scroll:" .. dir .. ":" .. tostring(nextOff)
  end
  return nil, "scroll_button_unavailable"
end

local function closeActiveScreen(g, wantedName)
  return clickActiveScreen(g, "Cancel", wantedName)
end

function AgentBridge:pollGuestUi(play, client, now, g)
  local raw = readFile(self:filePath("guestui-cmd.txt"))
  if not raw then return end
  local line = raw:match("^([^\r\n]+)") or ""
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  local cid = words[1]
  if not cid or cid == self.lastGuestUiCid then return end
  self.lastGuestUiCid = cid
  self.lastExternalAt = now

  local replyPath = self:filePath("guestui-reply.txt")
  if not client or (play and play.connection ~= "joined") then
    return writeReply(replyPath, cid, false, "seat_not_connected")
  end

  local view = play and play.view or {}
  local mpApi = (play and play.mpApi) or (client and client.mpApi) or (view and view.mpApi)
  local function missingMpApi(action)
    Fallback.record(view and view.fallbacks, "agent_bridge_mp_api_missing",
      ("action=%s"):format(tostring(action)))
    return nil, "mp_api_unavailable"
  end
  local verb = words[2]
  local ok, why
  if verb == "click" and words[3] == "boon" and tonumber(words[4]) then
    local idx = tonumber(words[4])
    if view.boonMenu and type(view.chooseBoon) == "function" and view.boonMenu.opts and view.boonMenu.opts[idx] then
      ok, why = BoonMenu.click(view.boonMenu, idx, view.chooseBoon)
    elseif view.ownBoon and type(view.ownBoon.opts) == "table" and view.ownBoon.opts[idx] then
      if mpApi and type(mpApi.chooseBoon) == "function" then
        local opt = view.ownBoon.opts[idx]
        local optName = type(opt) == "table" and (opt.n or opt.name) or opt
        ok, why = mpApi.chooseBoon(optName or idx, view.ownBoon.op)
      else
        ok, why = missingMpApi("chooseBoon")
      end
    else
      ok, why = nil, "no_boon_option"
    end
  elseif verb == "boon" and words[3] then
    if mpApi and type(mpApi.chooseBoon) == "function" then
      ok, why = mpApi.chooseBoon(words[3], words[4])
    else
      ok, why = missingMpApi("chooseBoon")
    end
  elseif verb == "cutscene" and (words[3] == "skip" or words[3] == "done") then
    if words[3] == "skip" and view.cutscenePlay then
      pcall(CutscenePlay.cancel, view.cutscenePlay, type(g) == "table" and g or self.lastGame, "skipped")
    end
    if mpApi and type(mpApi.cutscene) == "function" then
      if words[4] and tonumber(words[4]) then
        ok, why = mpApi.cutscene(tonumber(words[4]), words[3])
      else
        ok, why = mpApi.cutscene(words[3])
      end
    else
      ok, why = missingMpApi("cutscene")
    end
  elseif verb == "runclear" and words[3] == "close" then
    if mpApi and type(mpApi.closeRunClear) == "function" then
      ok, why = mpApi.closeRunClear()
    else
      ok, why = missingMpApi("closeRunClear")
    end
  elseif verb == "screen" and words[3] == "close" then
    ok, why = closeActiveScreen(type(g) == "table" and g or self.lastGame, words[4])
  elseif verb == "screen" and words[3] == "click" and words[4] then
    ok, why = clickActiveScreen(type(g) == "table" and g or self.lastGame, words[4], words[5])
  elseif verb == "screen" and (words[3] == "select" or words[3] == "hover" or words[3] == "focus") and words[4] then
    ok, why = selectActiveScreenItem(type(g) == "table" and g or self.lastGame, words[4], words[5])
  elseif verb == "screen" and words[3] == "scroll" and words[4] then
    ok, why = scrollActiveScreen(type(g) == "table" and g or self.lastGame, words[4], words[5])
  elseif verb == "click" then
    local kind = words[3]
    if kind == "exit" and words[4] and view.exitPrompt then
      ok, why = ExitPrompt.click(view.exitPrompt, words[4], view.exitVote)
    elseif kind == "talk" and words[4] and view.talkView then
      ok, why = DialogueView.click(view.talkView, words[4], tonumber(words[5]), view.talk)
    elseif kind == "runclear" then
      if view.runClear and type(view.closeRunClear) == "function" then
        ok, why = RunClearView.clickClose(view.runClear, view.closeRunClear)
      elseif mpApi and type(mpApi.closeRunClear) == "function" then
        ok, why = mpApi.closeRunClear()
      else
        ok, why = missingMpApi("closeRunClear")
      end
    elseif kind == "cutscene" and view.cutsceneView then
      if words[4] == "done" then
        ok, why = CutsceneView.reportDone(view.cutsceneView, view.cutscene)
      else
        ok, why = CutsceneView.clickSkip(view.cutsceneView, view.cutscene)
      end
    else
      ok, why = nil, "unknown_click_target"
    end
  elseif verb == "nav" then
    local sub = words[3] and words[3]:lower() or ""
    local own = play and play.own or nil
    local gameTbl = type(g) == "table" and g or self.lastGame
    local OwnMod = import("client/own_seat.lua")
    if type(own) ~= "table" or type(OwnMod) ~= "table" then
      ok, why = nil, "own_seat_unavailable"
    elseif sub == "stop" then
      ok = OwnMod.clearNavGoal(own)
      if not ok then why = "nav_stop_failed" end
    elseif sub == "target" then
      local tid = tonumber(words[4])
      local reach = tonumber(words[5]) or 130
      if not tid or tid <= 0 then
        ok, why = nil, "invalid_nav_target"
      elseif type(gameTbl) == "table" and type(gameTbl.IdExists) == "function" and gameTbl.IdExists({ Id = tid }) ~= true then
        ok, why = nil, "nav_target_not_found"
      else
        ok = OwnMod.setNavGoal(own, { targetId = tid, successDist = reach })
        if not ok then why = "nav_target_failed" end
      end
    elseif sub == "point" then
      local gx = tonumber(words[4])
      local gy = tonumber(words[5])
      local reach = tonumber(words[6]) or 130
      if not isFinite(gx) or not isFinite(gy) then
        ok, why = nil, "invalid_nav_point"
      else
        ok = OwnMod.setNavGoal(own, { x = gx, y = gy, successDist = reach })
        if not ok then why = "nav_point_failed" end
      end
    else
      ok, why = nil, "unknown_nav_action"
    end
  else
    ok, why = nil, "unknown_guestui_verb"
  end

  local detail = ("seat=%s verb=%s"):format(tostring(play and play.seat), tostring(verb))
  if not ok then detail = detail .. " reason=" .. tostring(why or "failed"):gsub("%s+", "_") end
  writeReply(replyPath, cid, ok == true, detail)
end

function AgentBridge:pollExitVote(play, client, now)
  local raw = readFile(self:filePath("exit-vote.txt"))
  if not raw then return end
  local line = raw:match("^([^\r\n]+)") or ""
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  local cid = words[1]
  if not cid or cid == self.lastExitCid then return end
  self.lastExitCid = cid
  self.lastExternalAt = now

  local replyPath = self:filePath("exit-vote-reply.txt")
  if not client or (play and play.connection ~= "joined") then
    return writeReply(replyPath, cid, false, "seat_not_connected")
  end
  local op = words[2] and words[2]:lower() or ""
  local doorStr = words[3] or ""
  local door = doorStr ~= "" and tonumber(doorStr) or nil
  local mpApi = (play and play.mpApi) or (client and client.mpApi) or (play and play.view and play.view.mpApi)
  local ok, why
  if doorStr ~= "" and not door then
    ok, why = nil, "invalid_door"
  elseif mpApi and type(mpApi.exitVote) == "function" then
    ok, why = mpApi.exitVote(op, door)
  else
    Fallback.record(play and play.view and play.view.fallbacks, "agent_bridge_mp_api_missing", "action=exitVote")
    ok, why = nil, "mp_api_unavailable"
  end
  local detail = ("seat=%s op=%s door=%s"):format(tostring(play and play.seat), op ~= "" and op or "none",
    doorStr ~= "" and doorStr or "none")
  if not ok then detail = detail .. " reason=" .. tostring(why or "failed"):gsub("%s+", "_") end
  writeReply(replyPath, cid, ok == true, detail)
end

function AgentBridge:pollTalk(play, client, now, g)
  local raw = readFile(self:filePath("talk.txt"))
  if not raw then return end
  local line = raw:match("^([^\r\n]+)") or ""
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  local cid = words[1]
  if not cid or cid == self.lastTalkCid then return end
  self.lastTalkCid = cid
  self.lastExternalAt = now

  local replyPath = self:filePath("talk-reply.txt")
  if not client or (play and play.connection ~= "joined") then
    return writeReply(replyPath, cid, false, "seat_not_connected")
  end
  local op = words[2] and words[2]:lower() or ""
  local kStr = words[3] or ""
  local idx = kStr ~= "" and tonumber(kStr) or nil
  local view = play and play.view or {}
  local snaps = type(view.snaps) == "table" and view.snaps or {}
  local newest = snaps[#snaps]
  local hasSharedDlg = newest and type(newest.room) == "table" and type(newest.room.dlg) == "table"
  local gameTbl = type(g) == "table" and g or self.lastGame
  local hasLocalDialog = type(gameTbl) == "table" and type(gameTbl.ActiveScreens) == "table" and gameTbl.ActiveScreens.Dialog ~= nil
  local mpApi = (play and play.mpApi) or (client and client.mpApi) or (view and view.mpApi)
  local ok, why
  if kStr ~= "" and not idx then
    ok, why = nil, "invalid_choice"
  elseif not hasSharedDlg and hasLocalDialog then
    if op == "advance" then
      ok, why = clickActiveScreen(gameTbl, "next", "Dialog")
    elseif op == "choose" or op == "vote" then
      ok, why = clickActiveScreen(gameTbl, idx or 1, "Dialog")
    else
      ok, why = nil, "invalid_talk_op"
    end
  elseif mpApi and type(mpApi.talk) == "function" then
    ok, why = mpApi.talk(op, idx)
  else
    Fallback.record(view and view.fallbacks, "agent_bridge_mp_api_missing", "action=talk")
    ok, why = nil, "mp_api_unavailable"
  end
  local detail = ("seat=%s op=%s k=%s"):format(tostring(play and play.seat), op ~= "" and op or "none",
    kStr ~= "" and kStr or "none")
  if not ok then detail = detail .. " reason=" .. tostring(why or "failed"):gsub("%s+", "_") end
  writeReply(replyPath, cid, ok == true, detail)
end

-- ---- Pure-player observation builder (D107 / cli.py build_player_view) ---

local function displayNameOf(g, key)
  if type(key) ~= "string" or key == "" then return nil end
  if type(g) == "table" and type(g.GetDisplayName) == "function" then
    local ok, txt = pcall(g.GetDisplayName, { Text = key })
    if ok and type(txt) == "string" and txt ~= "" and txt ~= key then return txt end
  end
  return nil
end

local function readActiveObjectives(g)
  local list = {}
  if type(g) ~= "table" or type(g.ScreenState) ~= "table" or type(g.ScreenState.ActiveObjectives) ~= "table" then
    return list
  end
  local active = g.ScreenState.ActiveObjectives
  local setName = type(g.GameState) == "table" and type(g.GameState.ActiveObjectiveSet) == "string"
    and g.GameState.ActiveObjectiveSet or nil
  local swaps = type(g.SessionState) == "table" and type(g.SessionState.ObjectiveSwaps) == "table"
    and g.SessionState.ObjectiveSwaps or nil

  local ordered, seen = {}, {}
  if setName and type(g.ObjectiveSetData) == "table" and type(g.ObjectiveSetData[setName]) == "table" then
    local setData = g.ObjectiveSetData[setName]
    local stepIdx = type(setData.ObjectiveIndex) == "number" and setData.ObjectiveIndex or 1
    local stepList = type(setData.Objectives) == "table" and setData.Objectives[stepIdx] or nil
    if type(stepList) == "table" then
      for _, name in ipairs(stepList) do
        if type(name) == "string" and type(active[name]) == "table" and not seen[name] then
          seen[name] = true
          ordered[#ordered + 1] = name
        end
      end
    end
  end
  local extra = {}
  for name, obj in pairs(active) do
    if type(name) == "string" and type(obj) == "table" and not seen[name] then
      extra[#extra + 1] = name
    end
  end
  table.sort(extra)
  for _, name in ipairs(extra) do ordered[#ordered + 1] = name end

  for _, name in ipairs(ordered) do
    local obj = active[name]
    if type(obj) == "table" then
      local descKey = (swaps and type(swaps[name]) == "string" and swaps[name])
        or (type(obj.Description) == "string" and obj.Description ~= "" and obj.Description)
        or (type(obj.Name) == "string" and obj.Name ~= "" and obj.Name)
        or name
      local status = type(obj.Status) == "string" and obj.Status ~= "" and obj.Status or "Active"
      list[#list + 1] = {
        name = name,
        set = setName,
        text = displayNameOf(g, descKey) or descKey,
        status = status,
        goal = isFinite(obj.GoalValue) and obj.GoalValue or nil,
      }
      if #list >= 16 then break end
    end
  end
  return list
end

local function normalizeBlockReasons(blk)
  local out, seen = {}, {}
  local function add(r)
    if type(r) == "string" and r ~= "" and not seen[r] then
      seen[r] = true
      out[#out + 1] = r
    end
  end
  if type(blk) == "string" then
    add(blk)
  elseif type(blk) == "table" then
    for _, v in ipairs(blk) do add(v) end
    for k, v in pairs(blk) do
      if type(k) == "string" and v == true then add(k) end
    end
  end
  table.sort(out)
  return out
end

local function hasReason(list, target)
  for _, r in ipairs(list) do
    if r == target then return true end
  end
  return false
end

local atan2 = math.atan2 or math.atan

local function round1(v)
  if not isFinite(v) then return nil end
  local r = math.floor(v * 10 + 0.5) / 10
  return r == 0 and 0 or r
end

local function compassDir(vx, vy)
  local angle = math.deg(atan2(-vy, vx)) % 360
  if angle < 22.5 or angle >= 337.5 then return "E"
  elseif angle < 67.5 then return "NE"
  elseif angle < 112.5 then return "N"
  elseif angle < 157.5 then return "NW"
  elseif angle < 202.5 then return "W"
  elseif angle < 247.5 then return "SW"
  elseif angle < 292.5 then return "S"
  else return "SE" end
end

local function sortedTableIds(tbl)
  local keys = {}
  if type(tbl) ~= "table" then return keys end
  for k, v in pairs(tbl) do
    if type(v) == "table" and (type(k) == "number" or type(k) == "string") then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys, function(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return ta == "number" end
    return a < b
  end)
  return keys
end

local function isDoorFunc(func)
  return func == "DeathAreaSwitchRoom" or func == "UseEscapeDoor" or func == "UseDreamRunDoor"
end

local function hasAlertStatus(statusIcon, canTalk)
  if canTalk then return true end
  if type(statusIcon) ~= "string" then return false end
  return statusIcon:find("WantsToTalk", 1, true) ~= nil
    or statusIcon:find("NewItems", 1, true) ~= nil
    or statusIcon:find("WantsAffection", 1, true) ~= nil
end

local function objLocation(g, id, obj)
  if type(g) == "table" and type(g.GetLocation) == "function" then
    local okLoc, pt = pcall(g.GetLocation, { Id = id })
    if okLoc and type(pt) == "table" then
      local x, y = pt.X or pt.x, pt.Y or pt.y
      if isFinite(x) and isFinite(y) then return x, y end
    end
  end
  if type(obj) == "table" then
    local x, y = obj.LocationX or obj.X or obj.x, obj.LocationY or obj.Y or obj.y
    if isFinite(x) and isFinite(y) then return x, y end
  end
  return nil, nil
end

local function sortAndTruncateInteractables(list, hx, hy, maxCount)
  local refX = isFinite(hx) and hx or 0
  local refY = isFinite(hy) and hy or 0
  for _, item in ipairs(list) do
    if isFinite(item.x) and isFinite(item.y) then
      local dx, dy = item.x - refX, item.y - refY
      item.dist = round1(math.sqrt(dx * dx + dy * dy))
    end
  end
  table.sort(list, function(a, b)
    local da = isFinite(a.dist) and a.dist or math.huge
    local db = isFinite(b.dist) and b.dist or math.huge
    if da ~= db then return da < db end
    return tostring(a.id or a.key or "") < tostring(b.id or b.key or "")
  end)
  while #list > maxCount do list[#list] = nil end
  return list
end

local function scanHubInteractables(g, hx, hy, maxInteractables)
  local interactables, doors, npcs, rewards, shopItems = {}, {}, {}, {}, {}
  if type(g) ~= "table" then
    return interactables, doors, npcs, rewards, shopItems
  end
  local mapState = type(g.MapState) == "table" and g.MapState or {}
  local hasExists = type(g.IdExists) == "function"
  local hasUseable = type(g.IsUseable) == "function"
  local seen = {}

  local function scanTable(tbl, sourceKind)
    for _, oid in ipairs(sortedTableIds(tbl)) do
      local obj = tbl[oid]
      local id = obj.ObjectId or oid
      if not seen[id] and type(obj) == "table" then
        local func = type(obj.OnUsedFunctionName) == "string" and obj.OnUsedFunctionName ~= "" and obj.OnUsedFunctionName or nil
        local eligible = true
        if sourceKind == "enemy" then
          eligible = (obj.IsDead ~= true) and (obj.TrainingTarget == true or func == "UseNPC" or type(obj.NextInteractLines) == "table" or obj.CanReceiveGift == true)
        elseif sourceKind == "obstacle" then
          local hasUseHook = (func ~= nil) or (type(obj.OnUseEvents) == "table") or (type(obj.UseText) == "string" and obj.UseText ~= "")
          eligible = isDoorFunc(func) or hasUseHook
        end
        if eligible then
          local existsOk = true
          if hasExists then
            local okEx, ex = pcall(g.IdExists, { Id = id })
            existsOk = (okEx and ex == true)
          end
          if existsOk then
            local isDoor = (sourceKind == "door") or isDoorFunc(func)
            local isTraining = (sourceKind == "enemy") and (obj.TrainingTarget == true)
            local usable = true
            if hasUseable then
              local okUs, us = pcall(g.IsUseable, { Id = id })
              if okUs and type(us) == "boolean" then usable = us end
            end
            if isDoor or isTraining or usable then
              local dx, dy = objLocation(g, id, obj)
              if isFinite(dx) and isFinite(dy) then
                seen[id] = true
                local kind
                if isDoor then
                  kind = "door"
                elseif sourceKind == "weapon" then
                  kind = "weapon"
                elseif sourceKind == "enemy" then
                  kind = "npc"
                elseif sourceKind == "loot" or func == "UseLoot" or func == "UseConsumableItem" then
                  kind = "reward"
                else
                  kind = "facility"
                end
                local ox = isFinite(obj.InteractOffsetX) and obj.InteractOffsetX or 0
                local oy = isFinite(obj.InteractOffsetY) and obj.InteractOffsetY or 0
                local interactDist = isFinite(obj.InteractDistance) and obj.InteractDistance or 200
                local doorBlocked = (obj.BlockedByNarrative == true) or (obj.ReadyToUse == false)
                local interactable = isDoor and ((not doorBlocked) and usable) or usable
                local statusIcon = type(obj.StatusAnimation) == "string" and obj.StatusAnimation ~= "" and obj.StatusAnimation or nil
                local canTalk = (type(obj.NextInteractLines) == "table")
                local canGift = (obj.CanReceiveGift == true)
                local isTrainingTarget = (sourceKind == "enemy") and (obj.TrainingTarget == true)
                local hasAlert = hasAlertStatus(statusIcon, canTalk)
                local displayName = displayNameOf(g, obj.Name)
                local useText = displayNameOf(g, obj.UseText)
                local typeName = (type(obj.Name) == "string" and obj.Name ~= "" and obj.Name) or func or kind
                local args = type(obj.OnUsedFunctionArgs) == "table" and obj.OnUsedFunctionArgs or {}
                local targetMap = type(args.Name) == "string" and args.Name or nil
                local startingBiome = type(args.StartingBiome) == "string" and args.StartingBiome or nil
                local keyPrefix = kind == "door" and "hubdoor:" or (kind .. ":")
                local stateStr = kind == "door" and (interactable and "unlocked" or "locked") or "available"

                local item = {
                  key = keyPrefix .. tostring(id),
                  id = id,
                  kind = kind,
                  type = typeName,
                  displayName = displayName,
                  useText = useText,
                  func = func,
                  statusIcon = statusIcon,
                  hasAlert = hasAlert,
                  canTalk = canTalk,
                  canGift = canGift,
                  trainingTarget = isTrainingTarget or nil,
                  attackable = isTrainingTarget or nil,
                  hp = isTrainingTarget and isFinite(obj.Health) and obj.Health or nil,
                  maxHp = isTrainingTarget and isFinite(obj.MaxHealth) and obj.MaxHealth or nil,
                  alive = isTrainingTarget and (obj.IsDead ~= true) or nil,
                  targetMap = targetMap,
                  startingBiome = startingBiome,
                  state = stateStr,
                  x = dx,
                  y = dy,
                  useX = dx + ox,
                  useY = dy + oy,
                  interactDistance = interactDist,
                  interactable = interactable,
                }
                interactables[#interactables + 1] = item
                if kind == "door" then
                  doors[#doors + 1] = {
                    key = item.key, id = id, type = typeName,
                    sub = "hub_door", func = func,
                    targetMap = targetMap, startingBiome = startingBiome,
                    state = stateStr,
                    displayName = displayName, useText = useText,
                    statusIcon = statusIcon, hasAlert = hasAlert,
                    x = dx, y = dy, useX = item.useX, useY = item.useY,
                    interactDistance = isFinite(obj.InteractDistance) and obj.InteractDistance or 250,
                    interactable = interactable,
                  }
                elseif kind == "npc" then
                  npcs[#npcs + 1] = {
                    key = item.key, id = id, type = typeName,
                    displayName = displayName, useText = useText,
                    statusIcon = statusIcon, hasAlert = hasAlert,
                    canTalk = canTalk, canGift = canGift,
                    trainingTarget = isTrainingTarget or nil,
                    attackable = isTrainingTarget or nil,
                    hp = item.hp, maxHp = item.maxHp, alive = item.alive,
                    x = dx, y = dy, interactable = interactable,
                  }
                elseif kind == "reward" then
                  rewards[#rewards + 1] = {
                    key = item.key, id = id, type = typeName, sub = kind,
                    displayName = displayName, useText = useText,
                    state = stateStr, x = dx, y = dy, interactable = interactable,
                  }
                end
              end
            end
          end
        end
      end
    end
  end

  scanTable(mapState.OfferedExitDoors, "door")
  scanTable(mapState.WeaponKits, "weapon")
  scanTable(g.LootObjects, "loot")
  scanTable(g.ActiveEnemies, "enemy")
  scanTable(mapState.ActiveObstacles, "obstacle")

  sortAndTruncateInteractables(interactables, hx, hy, maxInteractables)
  return interactables, doors, npcs, rewards, shopItems
end

local function buildViewInteractables(g, hx, hy, doors, rewards, shopItems, npcs, maxInteractables)
  local interactables = {}
  local function appendGroup(list, kind)
    for _, item in ipairs(list) do
      if not item.displayName then item.displayName = displayNameOf(g, item.type) end
      interactables[#interactables + 1] = {
        key = item.key,
        id = item.id,
        kind = kind,
        type = item.type,
        sub = item.sub,
        displayName = item.displayName,
        state = item.state,
        x = item.x,
        y = item.y,
        useX = item.x,
        useY = item.y,
        interactable = item.interactable == true,
      }
    end
  end
  appendGroup(doors, "door")
  appendGroup(rewards, "reward")
  appendGroup(shopItems, "facility")
  appendGroup(npcs, "npc")
  return sortAndTruncateInteractables(interactables, hx, hy, maxInteractables)
end

local function updateAllyMotion(self, seatKey, x, y, mapKey, now, speedEps, fallbackVx, fallbackVy)
  local vx, vy = 0, 0
  if seatKey ~= nil and isFinite(x) and isFinite(y) and type(now) == "number" then
    self.allyMotion = self.allyMotion or {}
    local prev = self.allyMotion[seatKey]
    if prev and prev.map == mapKey and isFinite(prev.x) and isFinite(prev.y) and type(prev.t) == "number" then
      local dt = now - prev.t
      if dt > 0 and dt <= 2.0 then
        vx = (x - prev.x) / dt
        vy = (y - prev.y) / dt
      elseif dt == 0 and isFinite(prev.vx) and isFinite(prev.vy) then
        vx, vy = prev.vx, prev.vy
      end
    elseif isFinite(fallbackVx) and isFinite(fallbackVy) then
      vx, vy = fallbackVx, fallbackVy
    end
    self.allyMotion[seatKey] = { x = x, y = y, t = now, map = mapKey, vx = vx, vy = vy }
  end
  local speed = math.sqrt(vx * vx + vy * vy)
  local moving = speed >= speedEps
  local moveDir = moving and compassDir(vx, vy) or "idle"
  return round1(vx) or 0, round1(vy) or 0, round1(speed) or 0, moving, moveDir
end

local function buildAllyTraits(g, trList, maxTraits)
  local out = {}
  if type(trList) ~= "table" then return out end
  for _, name in ipairs(trList) do
    if #out >= maxTraits then break end
    if type(name) == "string" and name ~= "" then
      out[#out + 1] = { name = name, displayName = displayNameOf(g, name) }
    end
  end
  return out
end

local function nearestInteractableFor(ax, ay, interactables, maxDist)
  if not (isFinite(ax) and isFinite(ay)) or type(interactables) ~= "table" then return nil end
  local best, bestDist = nil, nil
  for _, item in ipairs(interactables) do
    if isFinite(item.x) and isFinite(item.y) then
      local dx, dy = ax - item.x, ay - item.y
      local dist = math.sqrt(dx * dx + dy * dy)
      if dist <= maxDist and (bestDist == nil or dist < bestDist) then
        best, bestDist = item, dist
      end
    end
  end
  if not best then return nil end
  return {
    id = best.id,
    kind = best.kind,
    type = best.type,
    displayName = best.displayName,
    useText = best.useText,
    statusIcon = best.statusIcon,
    hasAlert = best.hasAlert == true,
    dist = round1(bestDist),
  }
end

function AgentBridge:destroyRadarProbe(g)
  local rp = self.radarProbe
  g = type(g) == "table" and g or self.lastGame
  if type(rp) == "table" and type(rp.id) == "number" and rp.id > 0 and type(g) == "table" then
    if type(g.Destroy) == "function" and (type(g.IdExists) ~= "function" or g.IdExists({ Id = rp.id }) == true) then
      pcall(g.Destroy, { Id = rp.id })
    end
  end
  self.radarProbe = nil
end

function AgentBridge:sampleClearanceAndBakeNavGrid(play, g, opts)
  local curRoomName = opts.curRoomName
  local curInst = opts.curInst
  local localMap = opts.localMap
  local heroObj = opts.heroObj
  local localHeroId = opts.localHeroId
  local camX, camY = opts.camX, opts.camY
  local halfW, halfH = opts.halfW, opts.halfH
  local roomIntroActive = opts.roomIntroActive == true
  local cutsceneLock = opts.cutsceneLock == true
  local enemies = opts.enemies or {}
  local doors = opts.doors or {}
  local interactables = opts.interactables or {}
  local step = opts.step
  local maxVisited = opts.maxVisited
  local maxRadPx = opts.maxRadPx
  local radarProbeDistPx = opts.radarProbeDistPx

  if not play or play.connection ~= "joined" or not heroObj or not isFinite(heroObj.x) or not isFinite(heroObj.y) then
    self:destroyRadarProbe(g)
    return nil
  end
  if type(g) ~= "table" or type(g.SpawnObstacle) ~= "function" or type(g.Teleport) ~= "function" then
    return nil
  end

  local curMapLoad = type(g.SessionMapState) == "table" and g.SessionMapState.MapLoads or nil
  local probeKey = tostring(curRoomName or "") .. ":" .. tostring(curInst or 0) .. ":" .. tostring(curMapLoad or 0)
  local rp = self.radarProbe
  if type(rp) == "table" and rp.key ~= probeKey then
    self:destroyRadarProbe(g)
    rp = nil
  end

  local probeId = type(rp) == "table" and rp.id or nil
  local exists = type(probeId) == "number" and probeId > 0 and (type(g.IdExists) ~= "function" or g.IdExists({ Id = probeId }) == true)
  if not exists then
    local okSp, newId = pcall(g.SpawnObstacle, {
      Name = "InvisibleTarget",
      Group = "Scripting",
      LocationX = heroObj.x,
      LocationY = heroObj.y,
      H2TView = true,
    })
    if okSp and type(newId) == "number" and newId > 0 then
      probeId = newId
      self.radarProbe = { id = probeId, key = probeKey }
    else
      probeId = nil
    end
  end
  if type(probeId) ~= "number" or probeId <= 0 then
    return nil
  end

  local diag = 0.70710678
  local dirs = {
    { "N",  0,    -1    },
    { "NE", diag, -diag },
    { "E",  1,     0    },
    { "SE", diag,  diag },
    { "S",  0,     1    },
    { "SW", -diag, diag },
    { "W",  -1,    0    },
    { "NW", -diag, -diag },
  }
  local blockedDirs, openDirs, freeDistPx = {}, {}, {}
  local hxR, hyR = heroObj.x, heroObj.y
  local hasLosFn = type(g.HasLineOfSight) == "function"
  local isBlkFn = type(g.IsLocationBlocked) == "function"
  local function isPointBlocked(px, py)
    local okTp = pcall(g.Teleport, { Id = probeId, OffsetX = px, OffsetY = py })
    if not okTp then return false end
    if isBlkFn then
      local okB, blk = pcall(g.IsLocationBlocked, { Id = probeId, CheckUnits = false })
      if okB and blk == true then return true end
    end
    if hasLosFn and localHeroId then
      local okL, los = pcall(g.HasLineOfSight, { Id = localHeroId, DestinationId = probeId, StopsUnits = true })
      if okL and los == false then return true end
    end
    return false
  end

  -- Scale the 3 clearance rings from agentRadarProbeDistPx (default 160 -> 100/220/340 px)
  local r1 = math.floor(radarProbeDistPx * 0.625 + 0.5)
  local r2 = math.floor(radarProbeDistPx * 1.375 + 0.5)
  local r3 = math.floor(radarProbeDistPx * 2.125 + 0.5)
  for _, spec in ipairs(dirs) do
    local dname, ux, uy = spec[1], spec[2], spec[3]
    if isPointBlocked(hxR + ux * r1, hyR + uy * r1) then
      freeDistPx[dname] = 0
      blockedDirs[#blockedDirs + 1] = dname
    elseif isPointBlocked(hxR + ux * r2, hyR + uy * r2) then
      freeDistPx[dname] = r1
      blockedDirs[#blockedDirs + 1] = dname
    elseif isPointBlocked(hxR + ux * r3, hyR + uy * r3) then
      freeDistPx[dname] = r2
      openDirs[#openDirs + 1] = dname
    else
      freeDistPx[dname] = r3
      openDirs[#openDirs + 1] = dname
    end
  end

  local targetProjLos, targetKey = nil, nil
  if hasLosFn and localHeroId and #enemies > 0 then
    local bestE, bestD2 = nil, 1e18
    for _, en in ipairs(enemies) do
      if en.alive and isFinite(en.x) and isFinite(en.y) then
        local inVp = (not isFinite(camX)) or (math.abs(en.x - camX) <= halfW and math.abs(en.y - camY) <= halfH)
        if inVp then
          local d2 = (en.x - hxR) ^ 2 + (en.y - hyR) ^ 2
          if d2 < bestD2 then bestD2, bestE = d2, en end
        end
      end
    end
    if bestE then
      targetKey = bestE.key
      local okTp = pcall(g.Teleport, { Id = probeId, OffsetX = bestE.x, OffsetY = bestE.y })
      if okTp then
        local okP, pLos = pcall(g.HasLineOfSight, { Id = localHeroId, DestinationId = probeId, StopsProjectiles = true })
        if okP and type(pLos) == "boolean" then
          targetProjLos = pLos
        end
      end
    end
  end

  -- Whole-room static terrain 2D grid BFS bake (cached inside self.dir, never touching Saved Games).
  local navGridPath = nil
  local loadedMap = nil
  if type(g.GetMapName) == "function" then
    local okM, mn = pcall(g.GetMapName, {})
    if okM and type(mn) == "string" and mn ~= "" then loadedMap = mn end
  end
  if not loadedMap then
    if opts.isLocalHub == true then
      loadedMap = localMap or opts.loadedRoomName or nil
    else
      loadedMap = opts.loadedRoomName or nil
    end
  end
  local mapReady = (loadedMap == curRoomName) and (heroObj.inputAllowed ~= false) and (not roomIntroActive) and (not cutsceneLock)
  if isBlkFn and mapReady and type(curRoomName) == "string" and curRoomName ~= "" then
    self.navGridCache = self.navGridCache or {}
    local safeRoom = curRoomName:gsub("[^%w_%-]", "_")
    local gridFile = self:filePath("nav-grid-" .. safeRoom .. ".json")
    local hGxNow, hGyNow = math.floor(hxR / step), math.floor(hyR / step)

    local function cachedGridValid(path)
      local text = readFile(path)
      if not text or text == "" then return false end
      local doc = AgentBridge.jsonDecode(text)
      if type(doc) ~= "table" then return false end
      if tonumber(doc.cellSize) ~= step then return false end
      local blkN = tonumber(doc.blocked)
      local walkN = tonumber(doc.walkable)
      local minGxC = tonumber(doc.minGx)
      local minGyC = tonumber(doc.minGy)
      local colsC = tonumber(doc.cols)
      local rowsC = tonumber(doc.rows)
      if not blkN or blkN < 8 or not walkN or walkN < 16 then return false end
      if minGxC and minGyC and colsC and rowsC then
        if hGxNow < minGxC - 4 or hGxNow > minGxC + colsC + 4 or hGyNow < minGyC - 4 or hGyNow > minGyC + rowsC + 4 then
          return false
        end
      end
      return true
    end

    local memCached = self.navGridCache[safeRoom]
    if type(memCached) == "table" and memCached.step == step and type(memCached.path) == "string" then
      navGridPath = memCached.path
    else
      if cachedGridValid(gridFile) then
        self.navGridCache[safeRoom] = { path = gridFile, step = step }
        navGridPath = gridFile
      end
      if not navGridPath then
        local gettime = (type(play.socket) == "table" and type(play.socket.gettime) == "function") and play.socket.gettime or os.clock
        local scanT0 = gettime()
        local maxRadSq = maxRadPx * maxRadPx
        local cells, qx, qy = {}, {}, {}
        local qHead, qTail = 1, 0
        local visitedCount, walkCount, blkCount = 0, 0, 0
        local minGx, maxGx, minGy, maxGy = 1e9, -1e9, 1e9, -1e9

        local function cellKey(gx, gy)
          return (gx + 50000) * 100000 + (gy + 50000)
        end
        local function enqueue(gx, gy)
          local key = cellKey(gx, gy)
          if cells[key] ~= nil or visitedCount >= maxVisited then return end
          local cx, cy = (gx + 0.5) * step, (gy + 0.5) * step
          local dx, dy = cx - hxR, cy - hyR
          if (dx * dx + dy * dy) > maxRadSq then return end
          cells[key] = "?"
          visitedCount = visitedCount + 1
          qTail = qTail + 1
          qx[qTail], qy[qTail] = gx, gy
        end
        local function seedList(list)
          if type(list) ~= "table" then return end
          for _, item in ipairs(list) do
            if type(item) == "table" then
              local ix = isFinite(item.useX) and item.useX or item.x
              local iy = isFinite(item.useY) and item.useY or item.y
              if isFinite(ix) and isFinite(iy) then
                enqueue(math.floor(ix / step), math.floor(iy / step))
              end
            end
          end
        end

        enqueue(hGxNow, hGyNow)
        for ox = -1, 1 do
          for oy = -1, 1 do
            if ox ~= 0 or oy ~= 0 then enqueue(hGxNow + ox, hGyNow + oy) end
          end
        end
        seedList(doors)
        seedList(interactables)

        while qHead <= qTail do
          local gx, gy = qx[qHead], qy[qHead]
          qHead = qHead + 1
          local key = cellKey(gx, gy)
          local cx, cy = (gx + 0.5) * step, (gy + 0.5) * step
          local okTp = pcall(g.Teleport, { Id = probeId, OffsetX = cx, OffsetY = cy })
          local blk = true
          if okTp then
            local okB, resB = pcall(g.IsLocationBlocked, { Id = probeId, CheckUnits = false })
            if okB and resB ~= true then blk = false end
          end
          if gx < minGx then minGx = gx end
          if gx > maxGx then maxGx = gx end
          if gy < minGy then minGy = gy end
          if gy > maxGy then maxGy = gy end
          if blk then
            cells[key] = "#"
            blkCount = blkCount + 1
          else
            cells[key] = "."
            walkCount = walkCount + 1
            enqueue(gx + 1, gy)
            enqueue(gx - 1, gy)
            enqueue(gx, gy + 1)
            enqueue(gx, gy - 1)
          end
        end

        local scanMs = math.floor((gettime() - scanT0) * 1000 + 0.5)
        if walkCount >= 16 and blkCount >= 8 and maxGx >= minGx and maxGy >= minGy then
          local cols = maxGx - minGx + 1
          local rows = maxGy - minGy + 1
          local rowBuf = {}
          for ry = minGy, maxGy do
            local line = {}
            for rx = minGx, maxGx do
              local v = cells[cellKey(rx, ry)]
              line[#line + 1] = (v == "." or v == "#") and v or " "
            end
            rowBuf[#rowBuf + 1] = table.concat(line)
          end
          local payload = AgentBridge.jsonEncode({
            schema = 1,
            room = curRoomName,
            cellSize = step,
            minGx = minGx,
            minGy = minGy,
            cols = cols,
            rows = rows,
            walkable = walkCount,
            blocked = blkCount,
            scanMs = scanMs,
            grid = table.concat(rowBuf, "\n"),
          })
          if type(payload) == "string" and atomicWrite(gridFile, payload) then
            self.navGridCache[safeRoom] = { path = gridFile, step = step }
            navGridPath = gridFile
          end
        end
      end
    end
  end

  pcall(g.Teleport, { Id = probeId, OffsetX = hxR, OffsetY = hyR })
  return {
    blocked = arr(blockedDirs),
    open = arr(openDirs),
    freeDistPx = freeDistPx,
    targetProjectileLos = targetProjLos,
    targetKey = targetKey,
    navGridPath = navGridPath,
  }
end

function AgentBridge:buildObserve(play, snap, now, g, runtimeCtx)
  runtimeCtx = type(runtimeCtx) == "table" and runtimeCtx or self.lastRuntimeCtx
  local view = type(play) == "table" and type(play.view) == "table" and play.view or {}
  local own = type(play) == "table" and type(play.own) == "table" and play.own or {}
  if not snap then
    local snaps = type(view.snaps) == "table" and view.snaps or {}
    snap = snaps[#snaps]
  end
  local seat = play and play.seat or view.seat
  if type(seat) == "number" and seat >= 1 then
    self.lastValidSeat = seat
  end
  local mySeat = (type(seat) == "number" and seat >= 1) and seat or self.lastValidSeat
  local room = type(snap) == "table" and type(snap.room) == "table" and snap.room or nil
  local hud = type(snap) == "table" and type(snap.hud) == "table" and mySeat and snap.hud[mySeat] or nil
  if type(hud) ~= "table" then hud = nil end

  local bossById, bossBars = {}, {}
  if room and type(room.boss) == "table" then
    for _, b in ipairs(room.boss) do
      if type(b) == "table" then
        if type(b.id) == "number" then bossById[b.id] = b end
        bossBars[#bossBars + 1] = {
          id = b.id, name = b.name, hp = b.hp, maxHp = b.mhp,
          armor = b.arm or 0, maxArmor = b.marm or 0,
          shields = b.sh or 0, stage = b.st, stages = b.sts,
          phase = b.ph, phases = b.phs, group = b.grp == true,
          invulnerable = b.inv == true,
        }
      end
    end
  end

  local cfgSource = (type(play) == "table" and type(play.config) == "table") and play.config or Config
  local viewportHalfW = resolveCfg(cfgSource, "agentViewportHalfW", nil, self.viewportHalfW or AgentBridge.VIEWPORT_HALF_W)
  local viewportHalfH = resolveCfg(cfgSource, "agentViewportHalfH", nil, self.viewportHalfH or AgentBridge.VIEWPORT_HALF_H)
  local nearDistPx = resolveCfg(cfgSource, "agentNearInteractableDistPx", nil, self.nearInteractableDistPx or AgentBridge.NEAR_INTERACTABLE_DIST_PX)
  local speedEpsPx = resolveCfg(cfgSource, "agentAllyMoveSpeedEpsPx", nil, self.allyMoveSpeedEpsPx or AgentBridge.ALLY_MOVE_SPEED_EPS_PX)
  local maxInteractables = resolveCfg(cfgSource, "agentMaxInteractables", nil, self.maxInteractables or AgentBridge.MAX_INTERACTABLES)
  local maxAllyTraits = resolveCfg(cfgSource, "agentMaxAllyTraits", nil, self.maxAllyTraits or AgentBridge.MAX_ALLY_TRAITS)
  local navGridStepPx = resolveCfg(cfgSource, "agentNavGridStepPx", nil, self.navGridStepPx or AgentBridge.NAV_GRID_STEP_PX)
  local navGridMaxCells = resolveCfg(cfgSource, "agentNavGridMaxCells", nil, self.navGridMaxCells or AgentBridge.NAV_GRID_MAX_CELLS)
  local navGridMaxRadiusPx = resolveCfg(cfgSource, "agentNavGridMaxRadiusPx", nil, self.navGridMaxRadiusPx or AgentBridge.NAV_GRID_MAX_RADIUS_PX)
  local radarProbeDistPx = resolveCfg(cfgSource, "agentRadarProbeDistPx", nil, self.radarProbeDistPx or AgentBridge.RADAR_PROBE_DIST_PX)

  local hub = type(view.hub) == "table" and view.hub or nil
  g = type(g) == "table" and g or self.lastGame
  local isLocalHub = (hub and hub.mode == "local") or (room and room.mode == "local") or false
  local localMap = (type(g) == "table" and type(g.CurrentHubRoom) == "table" and type(g.CurrentHubRoom.Name) == "string" and g.CurrentHubRoom.Name)
    or (hub and type(hub.map) == "string" and hub.map) or nil
  local curRoomName = (isLocalHub and localMap) or (room and room.name) or nil
  local curInst = room and room.inst or nil

  local heroEnt, heroKey = nil, nil
  local allies, enemies, npcs, rewards, doors, shopItems, projectiles = {}, {}, {}, {}, {}, {}, {}
  local interactables = {}
  local ents = type(snap) == "table" and type(snap.ents) == "table" and snap.ents or {}
  local snapApp = type(snap) == "table" and type(snap.app) == "table" and snap.app or nil
  local snapHud = type(snap) == "table" and type(snap.hud) == "table" and snap.hud or nil

  local function allyCostume(s)
    local appEntry = snapApp and s and snapApp[s]
    return type(appEntry) == "table" and type(appEntry.costume) == "string" and appEntry.costume or nil
  end

  if not isLocalHub then
    for _, e in ipairs(ents) do
      if type(e) == "table" and e.c == "hero" and mySeat ~= nil and e.s == mySeat then
        heroEnt, heroKey = e, e.k
        break
      end
    end
    for _, e in ipairs(ents) do
      if type(e) == "table" then
        if e.c == "hero" and mySeat ~= nil and e.s ~= mySeat then
          local ahud = snapHud and e.s and snapHud[e.s] or nil
          if type(ahud) ~= "table" then ahud = nil end
          local vx, vy, speed, moving, moveDir = updateAllyMotion(self, e.s, e.x, e.y, curRoomName or "__view__", now, speedEpsPx, e.vx, e.vy)
          local wpn = ahud and type(ahud.wpn) == "string" and ahud.wpn ~= "" and ahud.wpn or nil
          local blk = ahud and ahud.blk or nil
          local allyTraits = buildAllyTraits(g, ahud and ahud.tr, maxAllyTraits)
          allies[#allies + 1] = {
            seat = e.s, key = e.k, id = e.id, x = e.x, y = e.y, facing = e.a,
            vx = vx, vy = vy, speed = speed, moving = moving, moveDir = moveDir,
            name = (type(snap.names) == "table" and type(snap.names[e.s]) == "string" and snap.names[e.s]) or nil,
            hp = ahud and ahud.hp or e.hp, maxHp = ahud and ahud.mhp or e.mhp,
            mana = ahud and ahud.mp or nil, maxMana = ahud and ahud.mmp or nil,
            lastStands = ahud and isFinite(ahud.ls) and ahud.ls or nil,
            alive = (e.al ~= false) and not (ahud and type(ahud.hp) == "number" and ahud.hp <= 0),
            busy = nil,
            blocked = blk,
            moveBlocked = (ahud ~= nil and blk ~= nil and ahud.bmv ~= true) and true or false,
            action = type(e.act) == "table" and { weapon = e.act.w, phase = e.act.ph } or nil,
            weapon = wpn,
            weaponDisplayName = displayNameOf(g, wpn),
            traits = arr(allyTraits),
            costume = allyCostume(e.s),
            hubMap = nil,
            sameMap = true,
          }
        elseif e.c == "unit" then
          local isEnemy = (type(e.hp) == "number" or type(e.mhp) == "number")
          if isEnemy then
            local bar = type(e.id) == "number" and bossById[e.id] or nil
            local alive = (e.al ~= false) and (type(e.hp) ~= "number" or e.hp > 0)
            -- D107: ONLY player-visible fields (never act/skills/attacks/aiState/cooldowns/abilities/behavior/nextAttack/weapon/moveSet).
            enemies[#enemies + 1] = {
              id = e.id, key = e.k, type = e.n or "Unknown",
              x = e.x, y = e.y, hp = e.hp, maxHp = e.mhp,
              armor = bar and bar.arm or 0,
              alive = alive,
            }
          else
            npcs[#npcs + 1] = {
              key = e.k, id = e.id, type = e.n or "NPC",
              displayName = displayNameOf(g, e.n),
              x = e.x, y = e.y, facing = e.a, interactable = true,
            }
          end
        elseif e.c == "obj" then
          if e.sub == "door" then
            doors[#doors + 1] = {
              key = e.k, id = e.id, type = e.n or "Door", sub = e.sub,
              displayName = displayNameOf(g, e.n),
              state = e.st, x = e.x, y = e.y, interactable = (e.st == "unlocked"),
            }
          elseif e.sub == "loot" or e.sub == "pickup" then
            rewards[#rewards + 1] = {
              key = e.k, id = e.id, type = e.n or e.sub, sub = e.sub,
              displayName = displayNameOf(g, e.n),
              state = e.st, x = e.x, y = e.y, interactable = (e.st == "present"),
            }
          elseif e.sub == "shop" or e.sub == "well" or e.sub == "fountain" or e.st == "available" then
            shopItems[#shopItems + 1] = {
              key = e.k, id = e.id, type = e.n or e.sub or "Interactable", sub = e.sub,
              displayName = displayNameOf(g, e.n),
              state = e.st, x = e.x, y = e.y, interactable = (e.st == "present" or e.st == "unlocked" or e.st == "available"),
            }
          end
        elseif e.c == "proj" then
          if heroKey == nil or e.o ~= heroKey then
            projectiles[#projectiles + 1] = {
              key = e.k, type = e.n or "Projectile", owner = e.o,
              hostile = true, x = e.x, y = e.y, angle = e.a, speed = e.spd, range = e.rng,
            }
          end
        end
      end
    end
  else
    local myHubMap = localMap or (room and room.name) or nil
    local alliesBySeat = {}
    for _, peer in ipairs(hub and type(hub.peers) == "table" and hub.peers or {}) do
      if type(peer) == "table" and mySeat ~= nil and peer.s ~= mySeat then
        local peerMap = (type(peer.map) == "string" and peer.map ~= "" and peer.map) or nil
        local sameMap = (peerMap ~= nil and myHubMap ~= nil and peerMap == myHubMap) or false
        local entry = peer.s ~= nil and alliesBySeat[peer.s] or nil
        local ahud = snapHud and peer.s and snapHud[peer.s] or nil
        if type(ahud) ~= "table" then ahud = nil end
        if not entry then
          local wpn = (type(peer.wpn) == "string" and peer.wpn ~= "" and peer.wpn)
            or (ahud and type(ahud.wpn) == "string" and ahud.wpn ~= "" and ahud.wpn) or nil
          local blk = ahud and ahud.blk or nil
          local allyTraits = buildAllyTraits(g, ahud and ahud.tr, maxAllyTraits)
          entry = {
            seat = peer.s, key = "peer:" .. tostring(peer.s), id = peer.s,
            name = (type(peer.name) == "string" and peer.name ~= "" and peer.name) or nil,
            x = peer.x, y = peer.y, facing = peer.a,
            vx = 0, vy = 0, speed = 0, moving = false, moveDir = "idle",
            hubMap = peerMap, sameMap = sameMap,
            hp = ahud and ahud.hp or nil, maxHp = ahud and ahud.mhp or nil,
            mana = ahud and ahud.mp or nil, maxMana = ahud and ahud.mmp or nil,
            lastStands = ahud and isFinite(ahud.ls) and ahud.ls or nil,
            alive = not (ahud and type(ahud.hp) == "number" and ahud.hp <= 0),
            busy = type(peer.busy) == "string" and peer.busy or nil,
            blocked = blk,
            moveBlocked = (ahud ~= nil and blk ~= nil and ahud.bmv ~= true) and true or false,
            action = type(peer.act) == "string" and { weapon = peer.act, seq = peer.aseq } or nil,
            weapon = wpn,
            weaponDisplayName = displayNameOf(g, wpn),
            traits = arr(allyTraits),
            costume = allyCostume(peer.s),
          }
          if peer.s ~= nil then alliesBySeat[peer.s] = entry end
          allies[#allies + 1] = entry
        else
          if entry.name == nil and type(peer.name) == "string" and peer.name ~= "" then entry.name = peer.name end
          if peer.x ~= nil then entry.x = peer.x end
          if peer.y ~= nil then entry.y = peer.y end
          if peer.a ~= nil then entry.facing = peer.a end
          if type(peer.busy) == "string" then entry.busy = peer.busy end
          if type(peer.act) == "string" then entry.action = { weapon = peer.act, seq = peer.aseq } end
          if type(peer.wpn) == "string" and peer.wpn ~= "" then
            entry.weapon = peer.wpn
            entry.weaponDisplayName = displayNameOf(g, peer.wpn)
          end
          if peerMap ~= nil then
            entry.hubMap = peerMap
            entry.sameMap = sameMap
          end
        end
      end
    end
    for _, entry in ipairs(allies) do
      local vx, vy, speed, moving, moveDir = updateAllyMotion(self, entry.seat, entry.x, entry.y, entry.hubMap or myHubMap or "__hub__", now, speedEpsPx)
      entry.vx, entry.vy, entry.speed, entry.moving, entry.moveDir = vx, vy, speed, moving, moveDir
    end
  end

  local traits, weapon = {}, nil
  local ownCfg = type(view.ownConfig) == "table" and type(view.ownConfig.cfg) == "table" and view.ownConfig.cfg or nil
  if ownCfg then
    weapon = ownCfg.w
    for _, tr in ipairs(type(ownCfg.tr) == "table" and ownCfg.tr or {}) do
      if type(tr) == "table" and type(tr.n) == "string" then
        traits[#traits + 1] = { name = tr.n, rarity = tr.r, level = tr.l }
      end
    end
  end

  local wallet = {}
  local wal = type(view.ownWallet) == "table" and view.ownWallet or nil
  local resMap = wal and (type(wal.resources) == "table" and wal.resources or (type(wal.r) == "table" and wal.r)) or nil
  if type(resMap) == "table" then
    for k, v in pairs(resMap) do
      if type(k) == "string" and isFinite(v) then wallet[k] = v end
    end
  end

  local boonModal = nil
  if type(view.ownBoon) == "table" and type(view.ownBoon.opts) == "table" and #view.ownBoon.opts > 0 then
    local opts = {}
    for i, o in ipairs(view.ownBoon.opts) do
      opts[#opts + 1] = {
        index = i, name = o.n, displayName = displayNameOf(g, o.n),
        rarity = o.r or "Common", level = o.l or 1, replaces = o.rep,
      }
    end
    boonModal = {
      opportunity = view.ownBoon.op,
      loot = view.ownBoon.loot,
      lootDisplayName = displayNameOf(g, view.ownBoon.loot),
      stack = view.ownBoon.stack == true,
      options = arr(opts),
    }
  end

  local dlgModal = inspectDialogueUi(g, room, view, runtimeCtx)

  local exitModal = room and type(room.exit) == "table" and room.exit or nil
  local gatherModal = (room and type(room.gat) == "table") and room.gat or nil
  local clearModal = room and type(room.clear) == "table" and room.clear or nil
  local roomIntro = type(view.roomIntro) == "table" and view.roomIntro or nil
  local roomIntroActive = (roomIntro and type(roomIntro.active) == "table" and not roomIntro.active.cancelled) or false
  local cutPlay = type(view.cutscenePlay) == "table" and view.cutscenePlay or nil
  local cutPlayActive = (cutPlay and type(cutPlay.active) == "table" and not cutPlay.active.cancelled) or false
  local hudBlkReasons = normalizeBlockReasons(hud and hud.blk or nil)
  local hudHasCutscene = hasReason(hudBlkReasons, "cutscene") or hasReason(hudBlkReasons, "cutsceneBarrier")
  local cutsceneLock = hudHasCutscene or cutPlayActive or (room and (room.fb ~= nil or room.cr ~= nil or room.cut ~= nil or room.cs ~= nil)) or false

  local heroObj = nil
  if isLocalHub then
    local hx, hy, ha = hub and hub.lastLocalX or own.localX, hub and hub.lastLocalY or own.localY, own.localA
    local game = type(play) == "table" and play.game or nil
    if type(game) == "table" and type(game.LocalHeroLocation) == "function" then
      local okLoc, gx, gy = pcall(game.LocalHeroLocation, game)
      if okLoc and isFinite(gx) and isFinite(gy) then hx, hy = gx, gy end
    end
    if type(game) == "table" and type(game.LocalHeroFacing) == "function" then
      local okAng, ga = pcall(game.LocalHeroFacing, game)
      if okAng and isFinite(ga) then ha = ga end
    end
    local localBlk = (type(g) == "table" and g.PlayingTextLines == true) and "dialogue" or nil
    local inputAllowed = true
    if type(g) == "table" and type(g.IsInputAllowed) == "function" then
      if own.scriptedMoveBlocked and type(g.RemoveInputBlock) == "function" and type(g.AddInputBlock) == "function" then
        pcall(g.RemoveInputBlock, { Name = "H2TScriptedMove" })
        local okIn, allowed = pcall(g.IsInputAllowed, {})
        pcall(g.AddInputBlock, { Name = "H2TScriptedMove" })
        if okIn and allowed == false then inputAllowed = false end
      else
        local okIn, allowed = pcall(g.IsInputAllowed, {})
        if okIn and allowed == false then inputAllowed = false end
      end
    end
    heroObj = {
      seat = mySeat,
      x = hx, y = hy, facing = ha,
      hp = (hud and isFinite(hud.hp) and hud.hp) or 100,
      maxHp = (hud and isFinite(hud.mhp) and hud.mhp) or 100,
      mana = (hud and isFinite(hud.mp) and hud.mp) or 0,
      maxMana = (hud and isFinite(hud.mmp) and hud.mmp) or 0,
      lastStands = (hud and isFinite(hud.ls) and hud.ls) or 0,
      weapon = weapon,
      traits = arr(traits),
      alive = true,
      blocked = localBlk,
      inputAllowed = inputAllowed,
      navMoving = (own.scriptedNavGoal ~= nil) or false,
    }
  elseif heroEnt or hud or own.localX then
    local hp = (hud and hud.hp) or (heroEnt and heroEnt.hp) or nil
    local mhp = (hud and hud.mhp) or (heroEnt and heroEnt.mhp) or nil
    local lastStands = (hud and isFinite(hud.ls) and hud.ls) or (hud and isFinite(hud.dd) and hud.dd) or nil
    heroObj = {
      seat = mySeat,
      x = (heroEnt and heroEnt.x) or own.authX or own.localX,
      y = (heroEnt and heroEnt.y) or own.authY or own.localY,
      facing = (heroEnt and heroEnt.a) or own.authA or own.localA,
      hp = hp, maxHp = mhp,
      mana = hud and hud.mp or 0, maxMana = hud and hud.mmp or 0,
      lastStands = lastStands,
      weapon = weapon,
      traits = arr(traits),
      alive = not (type(hp) == "number" and hp <= 0) and (not heroEnt or heroEnt.al ~= false),
      blocked = hud and hud.blk or nil,
      inputAllowed = true,
      navMoving = (own.scriptedNavGoal ~= nil) or false,
    }
  end

  local controlReasons, controlSeen = {}, {}
  local function addReason(r)
    if type(r) == "string" and r ~= "" and not controlSeen[r] then
      controlSeen[r] = true
      controlReasons[#controlReasons + 1] = r
    end
  end
  if isLocalHub then
    if heroObj and type(heroObj.blocked) == "string" then addReason(heroObj.blocked) end
    if heroObj and heroObj.inputAllowed == false then addReason("input_disallowed") end
  else
    for _, r in ipairs(hudBlkReasons) do addReason(r) end
  end
  if cutPlayActive and not controlSeen["cutscene"] and not controlSeen["cutsceneBarrier"] then addReason("cutscenePlay") end
  if roomIntroActive then addReason("roomIntro") end
  if cutsceneLock and not controlSeen["cutscene"] and not controlSeen["cutsceneBarrier"] and not controlSeen["cutscenePlay"] then
    addReason("cutscene")
  end
  if dlgModal and not controlSeen["talk"] and not controlSeen["dialogue"] then addReason("talk") end
  if heroObj and heroObj.alive == false then addReason("down") end
  table.sort(controlReasons)

  local hasFullLock = cutsceneLock or roomIntroActive or (dlgModal ~= nil)
    or (heroObj ~= nil and (heroObj.alive == false or heroObj.inputAllowed == false))
  local moveAllowed = (#controlReasons == 0)
    or ((not isLocalHub) and (hud ~= nil and hud.bmv == true) and (not hasFullLock))
  local locked = (#controlReasons > 0) and (not moveAllowed)
  local operable = not locked
  local inputControlObj = {
    operable = operable,
    locked = locked,
    moveAllowed = moveAllowed,
    reasons = arr(controlReasons),
    primaryReason = controlReasons[1] or nil,
  }

  local cx = (heroObj and heroObj.x) or own.localX
  local cy = (heroObj and heroObj.y) or own.localY

  if isLocalHub then
    interactables, doors, npcs, rewards, shopItems = scanHubInteractables(g, cx, cy, maxInteractables)
  else
    interactables = buildViewInteractables(g, cx, cy, doors, rewards, shopItems, npcs, maxInteractables)
  end
  for _, ally in ipairs(allies) do
    if ally.sameMap == true then
      ally.nearInteractable = nearestInteractableFor(ally.x, ally.y, interactables, nearDistPx)
    else
      ally.nearInteractable = nil
    end
  end

  local encounterActive = (not isLocalHub) and (room and room.combat == true) or false
  local encounterDone = (not isLocalHub) and (room and room.combat == false) or false
  local exitsUnlocked = room and room.exits == true or false

  local evState = self.events
  local prev = evState.prev
  local function pushEvent(kind, summary)
    evState.seq = (evState.seq or 0) + 1
    evState.list[#evState.list + 1] = {
      seq = evState.seq, kind = kind, ts = now, room = curRoomName, summary = summary,
    }
    local maxEv = self.maxEvents or AgentBridge.MAX_EVENTS
    while #evState.list > maxEv do table.remove(evState.list, 1) end
  end
  if curRoomName and (curRoomName ~= prev.roomName or curInst ~= prev.roomInst) then
    pushEvent("room_change", tostring(curRoomName))
    prev.roomName, prev.roomInst = curRoomName, curInst
    prev.combatSeen, prev.clearSeen, prev.exitsSeen = false, false, false
  end
  if gatherModal and gatherModal.id ~= nil then
    if gatherModal.id ~= prev.gatherId then
      prev.gatherId = gatherModal.id
      if mySeat and type(gatherModal.wait) == "table" and gatherModal.wait[mySeat] == "far" then
        pushEvent("gather_wait", tostring(gatherModal.npc) .. ":by=" .. tostring(gatherModal.by))
      end
    end
  else
    prev.gatherId = nil
  end
  if evState.init then
    if encounterActive and not prev.combatSeen then
      prev.combatSeen = true
      pushEvent("combat_start", "enemies=" .. tostring(#enemies))
    end
    if prev.combatSeen and not prev.clearSeen and not encounterActive and #enemies == 0 and (encounterDone or #rewards > 0 or exitsUnlocked) then
      prev.clearSeen = true
      pushEvent("room_clear", "rewards=" .. tostring(#rewards))
    end
    if exitsUnlocked and not prev.exitsSeen and not isLocalHub then
      prev.exitsSeen = true
      pushEvent("exits_unlocked", "doors=" .. tostring(#doors))
    end
  end
  evState.init = true

  local game = type(play) == "table" and play.game or nil
  local localHeroId = (view and type(view.puppets) == "table" and view.puppets.ownHero)
    or (type(game) == "table" and type(game.HeroId) == "function" and game:HeroId())
    or (heroEnt and heroEnt.id)
    or nil
  local nearbyClearance = self:sampleClearanceAndBakeNavGrid(play, g, {
    curRoomName = curRoomName,
    curInst = curInst,
    isLocalHub = isLocalHub,
    localMap = localMap,
    loadedRoomName = view and type(view.loadedRoomName) == "string" and view.loadedRoomName or nil,
    heroObj = heroObj,
    localHeroId = localHeroId,
    camX = cx,
    camY = cy,
    halfW = viewportHalfW,
    halfH = viewportHalfH,
    roomIntroActive = roomIntroActive,
    cutsceneLock = cutsceneLock,
    enemies = enemies,
    doors = doors,
    interactables = interactables,
    step = navGridStepPx,
    maxVisited = navGridMaxCells,
    maxRadPx = navGridMaxRadiusPx,
    radarProbeDistPx = radarProbeDistPx,
  })

  return {
    schema = 1,
    ts = now,
    connection = tostring(play and play.connection or "none"),
    seat = seat,
    tick = snap and snap.tick or 0,
    room = (room or isLocalHub) and {
      name = curRoomName,
      inst = curInst,
      hubLocal = isLocalHub,
      encounterActive = encounterActive,
      encounterDone = encounterDone,
      exitsUnlocked = exitsUnlocked,
      navGridPath = nearbyClearance and nearbyClearance.navGridPath or nil,
    } or nil,
    viewport = {
      centerX = cx,
      centerY = cy,
      halfW = viewportHalfW,
      halfH = viewportHalfH,
    },
    hero = heroObj,
    inputControl = inputControlObj,
    nearbyClearance = nearbyClearance,
    enemies = arr(enemies),
    allies = arr(allies),
    interactables = arr(interactables),
    npcs = arr(npcs),
    rewards = arr(rewards),
    doors = arr(doors),
    shopItems = arr(shopItems),
    projectiles = arr(projectiles),
    bossBars = arr(bossBars),
    objectives = arr(readActiveObjectives(g)),
    wallet = next(wallet) ~= nil and wallet or { _jsonEmptyObject = true },
    events = arr(evState.list),
    modals = (function()
      local activeScr = inspectActiveScreen(g, room, view, runtimeCtx)
      return {
        boon = boonModal,
        dialogue = dlgModal,
        questLog = activeScr and activeScr.questLog or nil,
        exitVote = exitModal,
        gather = gatherModal,
        cutsceneLock = cutsceneLock,
        cutscenePlayActive = cutPlayActive,
        roomIntroActive = roomIntroActive,
        runClear = clearModal,
        activeScreens = arr(listActiveScreens(g)),
        activeScreen = activeScr,
      }
    end)(),
    thought = self:activeThought(now),
  }
end

-- ---- Per-frame driver (called from Guest.frame) ---------------------------

function AgentBridge:step(play, client, snap, now, g, runtimeCtx)
  now = type(now) == "number" and now or os.clock()
  if type(g) == "table" then self.lastGame = g end
  if type(runtimeCtx) == "table" then self.lastRuntimeCtx = runtimeCtx end
  self:pollThought(now)
  self:pollGuestUi(play, client, now, g)
  self:pollExitVote(play, client, now)
  self:pollTalk(play, client, now, g)
  local cfgSource = (type(play) == "table" and type(play.config) == "table") and play.config or Config
  local period = resolveCfg(cfgSource, "agentObservePeriodSec", self.explicitObservePeriod, self.observePeriod)
  self.observePeriod = period
  if now >= self.nextObserveAt then
    self.nextObserveAt = now + period
    local obs = self:buildObserve(play, snap, now, g, runtimeCtx)
    local jsonText = AgentBridge.jsonEncode(obs)
    if type(jsonText) == "string" then
      local ok, err = atomicWrite(self:filePath("player-observe.json"), jsonText .. "\n")
      self.lastWriteError = not ok and err or nil
    end
  end
end

return AgentBridge
