-- D114/D128: Client-side partyVoice ring buffer and local JSONL file relay
-- (zero engine dependencies; strictly forbids writing under Saved Games).
--
-- Inbound authority `partyVoice` frames are stored in a bounded RingLog and
-- optionally appended as single-line JSON to `rxPath` (for the local companion
-- CLI or Agent process). Outbound JSONL lines written by the companion process
-- to `txPath` are incrementally read at a throttled cadence and sent upstream
-- over the existing TCP / Steam SDR / Cloud connection.

local Messages = import("protocol/messages.lua")
local RingLog = import("authority/ring_log.lua")

local Relay = {
  STATE_SCHEMA = 1,
  DEFAULT_RING_CAPACITY = 128,
  DEFAULT_TX_POLL_INTERVAL_SEC = 0.05,
  MAX_TX_PER_STEP = 8,
  MAX_TX_LINE_BYTES = Messages.MAX_PARTY_VOICE_FRAME_BYTES,
}
Relay.__index = Relay

-- ---- Path isolation guard (never touch Saved Games) ------------------------

function Relay.pathAllowed(path)
  if type(path) ~= "string" or path == "" then return false, "empty path" end
  local p = path:gsub("/", "\\"):lower()
  if p:find("\\saved games\\", 1, true) or p:match("\\saved games$") or p:match("^saved games\\") or p == "saved games" then
    return false, "under Saved Games"
  end
  local home = ((os.getenv("HOMEDRIVE") or "") .. (os.getenv("HOMEPATH") or "")):gsub("/", "\\"):lower()
  if home ~= "" and p:sub(1, #home + 13) == home .. "\\saved games" then
    return false, "under user Saved Games"
  end
  return true
end

-- ---- Compact RFC 8259 JSON encoder / decoder -------------------------------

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
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return false end
    count = count + 1
  end
  return count > 0 and count == #t
end

local function encodeValue(value, depth, seen)
  if depth > 16 then return "null" end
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
  if kind ~= "table" or seen[value] then return "null" end
  seen[value] = true
  local out
  if isArrayTable(value) then
    local parts = {}
    for i = 1, #value do parts[i] = encodeValue(value[i], depth + 1, seen) end
    out = "[" .. table.concat(parts, ",") .. "]"
  else
    local keys = {}
    for k in pairs(value) do
      if type(k) == "string" or type(k) == "number" then keys[#keys + 1] = k end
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

function Relay.jsonEncode(value)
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
  ['"'] = '"', ["\\"] = "\\", ["/"] = "/",
  b = "\b", f = "\f", n = "\n", r = "\r", t = "\t",
}

local function decodeJsonAt(str, pos, depth)
  if depth > 12 then error("json nesting limit") end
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

function Relay.jsonDecode(str)
  if type(str) ~= "string" or str == "" then return nil, "empty json" end
  local ok, val, pos = pcall(decodeJsonAt, str, 1, 0)
  if not ok then return nil, val end
  local tail = str:match("^[ \t\r\n]*()", pos)
  if tail <= #str then return nil, "trailing json characters" end
  return val
end

-- ---- Relay state & file bridge ---------------------------------------------

local function copyFrame(src)
  local out = {}
  for k, v in pairs(src) do
    if k == "fallbackVoice" and type(v) == "table" then
      local fb = {}
      for fk, fv in pairs(v) do fb[fk] = fv end
      out[k] = fb
    else
      out[k] = v
    end
  end
  return out
end

function Relay.new(opts)
  opts = type(opts) == "table" and opts or {}
  local cap = type(opts.capacity) == "number" and opts.capacity or Relay.DEFAULT_RING_CAPACITY
  local interval = type(opts.txPollIntervalSec) == "number" and opts.txPollIntervalSec >= 0
    and opts.txPollIntervalSec or Relay.DEFAULT_TX_POLL_INTERVAL_SEC

  local self = setmetatable({
    ring = RingLog.new(cap),
    descriptors = {},
    rxPath = nil,
    txPath = nil,
    txOffset = 0,
    txPollIntervalSec = interval,
    lastTxPollAt = nil,
    rxCount = 0,
    rxWritten = 0,
    rxErrors = 0,
    txCount = 0,
    txRejected = 0,
    txErrors = 0,
    lastError = nil,
  }, Relay)
  self:configurePaths(opts.rxPath, opts.txPath)
  return self
end

function Relay:configurePaths(rxPath, txPath)
  if type(rxPath) == "string" and rxPath ~= "" then
    local ok, why = Relay.pathAllowed(rxPath)
    if ok then
      self.rxPath = rxPath
    else
      self.rxPath = nil
      self.rxErrors = self.rxErrors + 1
      self.lastError = "rxPath refused: " .. tostring(why)
    end
  else
    self.rxPath = nil
  end

  if type(txPath) == "string" and txPath ~= "" then
    local ok, why = Relay.pathAllowed(txPath)
    if ok then
      if self.txPath ~= txPath then
        self.txPath = txPath
        self.txOffset = 0
      end
    else
      self.txPath = nil
      self.txErrors = self.txErrors + 1
      self.lastError = "txPath refused: " .. tostring(why)
    end
  else
    self.txPath = nil
  end
end

function Relay:onReceive(msg, now)
  if type(msg) ~= "table" then return false end
  local frame = copyFrame(msg)
  local tsNow = type(now) == "number" and now or os.clock()
  local entry = RingLog.push(self.ring, "info", "partyVoice", tostring(frame.kind or ""), tsNow)
  entry.event = frame
  self.rxCount = self.rxCount + 1
  if frame.kind == "voice_descriptor" and type(frame.seat) == "number" then
    self.descriptors[frame.seat] = copyFrame(frame)
  end

  if self.rxPath then
    local okPath, whyPath = Relay.pathAllowed(self.rxPath)
    if not okPath then
      self.rxErrors = self.rxErrors + 1
      self.lastError = "rxPath refused: " .. tostring(whyPath)
      return true
    end
    local okWrite, errWrite = pcall(function()
      local line = Relay.jsonEncode(frame) .. "\n"
      local fh, openErr = io.open(self.rxPath, "ab")
      if not fh then error(openErr or "open failed") end
      fh:write(line)
      fh:close()
    end)
    if okWrite then
      self.rxWritten = self.rxWritten + 1
    else
      self.rxErrors = self.rxErrors + 1
      self.lastError = "rx write failed: " .. tostring(errWrite)
    end
  end
  return true
end

function Relay:recent(sinceSeq)
  local cursor = (type(sinceSeq) == "number" and sinceSeq >= 0) and math.floor(sinceSeq) or 0
  local entries = RingLog.query(self.ring, { sinceSeq = cursor })
  local out = {}
  for i = 1, #entries do
    if type(entries[i].event) == "table" then
      out[#out + 1] = copyFrame(entries[i].event)
    end
  end
  return out
end

function Relay:pollTx(now, sendFn, maxPlayers)
  if not self.txPath or type(sendFn) ~= "function" then return 0 end
  local okPath, whyPath = Relay.pathAllowed(self.txPath)
  if not okPath then
    self.txErrors = self.txErrors + 1
    self.lastError = "txPath refused: " .. tostring(whyPath)
    return 0
  end
  local tsNow = type(now) == "number" and now or os.clock()
  if self.lastTxPollAt ~= nil and (tsNow - self.lastTxPollAt) < self.txPollIntervalSec then
    return 0
  end
  self.lastTxPollAt = tsNow

  local okRead, chunkOrErr = pcall(function()
    local fh = io.open(self.txPath, "rb")
    if not fh then return nil end
    local size = fh:seek("end") or 0
    if size < self.txOffset then
      self.txOffset = 0
    end
    if size == self.txOffset then
      fh:close()
      return ""
    end
    fh:seek("set", self.txOffset)
    local data = fh:read("*a") or ""
    fh:close()
    return data
  end)
  if not okRead then
    self.txErrors = self.txErrors + 1
    self.lastError = "tx read failed: " .. tostring(chunkOrErr)
    return 0
  end
  if not chunkOrErr or chunkOrErr == "" then return 0 end

  local data = chunkOrErr
  local pos = 1
  local sent = 0
  local consumedBytes = 0
  local processed = 0
  while processed < Relay.MAX_TX_PER_STEP do
    local nl = data:find("\n", pos, true)
    if not nl then break end
    local line = data:sub(pos, nl - 1):gsub("\r$", "")
    consumedBytes = nl
    pos = nl + 1
    processed = processed + 1
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      if #trimmed > Relay.MAX_TX_LINE_BYTES then
        self.txRejected = self.txRejected + 1
      else
        local obj = Relay.jsonDecode(trimmed)
        if type(obj) == "table" and Messages.validPartyVoice(obj, maxPlayers) then
          local okSend, res, sendErr = pcall(sendFn, obj)
          if okSend and res then
            self.txCount = self.txCount + 1
            sent = sent + 1
          else
            self.txErrors = self.txErrors + 1
            self.lastError = "tx send failed: " .. tostring(okSend and sendErr or res)
          end
        else
          self.txRejected = self.txRejected + 1
        end
      end
    end
  end
  self.txOffset = self.txOffset + consumedBytes
  return sent
end

return Relay
