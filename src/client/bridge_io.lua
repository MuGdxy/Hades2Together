-- Pure-player AgentBridge path safety guard (D040), zero-dependency JSON codec,
-- and atomic file I/O helpers.

local BridgeIo = {}

local function isFinite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

-- ---- Path safety guard (D040: never touch retail Saved Games or Profile) ----

function BridgeIo.pathAllowed(path)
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

function BridgeIo.resolveDir(cfg)
  if type(cfg) ~= "table" then return nil end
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

function BridgeIo.jsonEncode(v)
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

function BridgeIo.jsonDecode(str)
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

local function writeReply(path, cid, ok, detail)
  local tag = ok and "ok" or "err"
  local suffix = detail and detail ~= "" and (" " .. tostring(detail)) or ""
  atomicWrite(path, ("%s %s%s\n"):format(tostring(cid), tag, suffix))
end

BridgeIo.isFinite = isFinite
BridgeIo.clamp = clamp
BridgeIo.arr = arr
BridgeIo.joinPath = joinPath
BridgeIo.readFile = readFile
BridgeIo.atomicWrite = atomicWrite
BridgeIo.writeReply = writeReply

return BridgeIo
