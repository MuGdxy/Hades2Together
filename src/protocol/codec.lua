-- Restricted serializer for protocol tables.
-- Values: nil, boolean, number, string, array, string-keyed object, string/number map.
-- Object/map keys are written in sorted order so the same table encodes the same bytes.

local Codec = {}

Codec.MAX_BYTES = 64 * 1024
local MAX_DEPTH = 24

local floor = math.floor
local huge = math.huge
local abs = math.abs
local sbyte = string.byte
local sfind = string.find
local ssub = string.sub
local sformat = string.format
local tsort = table.sort
local tconcat = table.concat

local function isArray(value)
  -- O(1) reject for string-keyed objects (the dominant table kind in snap2/ev2).
  if value[1] == nil then
    return next(value) == nil
  end
  local n = #value
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key > n or key ~= floor(key) then
      return false
    end
    count = count + 1
  end
  return count == n
end

local function finiteNumber(n)
  return type(n) == "number" and n == n and n ~= huge and n ~= -huge
end

local function encodeInto(value, out, n)
  local kind = type(value)
  if value == nil then
    n = n + 1; out[n] = "z"; return n
  end
  if kind == "boolean" then
    n = n + 1; out[n] = value and "t" or "f"; return n
  end
  if kind == "number" then
    if value ~= value or value == huge or value == -huge then
      error("codec cannot encode non-finite number")
    end
    n = n + 1
    if value == floor(value) and value >= -9007199254740992 and value <= 9007199254740992 then
      out[n] = "n" .. sformat("%.0f", value == 0 and 0 or value) .. ";"
    else
      out[n] = "n" .. sformat("%.17g", value) .. ";"
    end
    return n
  end
  if kind == "string" then
    n = n + 1; out[n] = "s" .. tostring(#value) .. ":" .. value; return n
  end
  if kind ~= "table" then
    error("codec cannot encode " .. kind)
  end

  if isArray(value) then
    local len = #value
    n = n + 1; out[n] = "a" .. tostring(len) .. ";"
    for index = 1, len do
      n = encodeInto(value[index], out, n)
    end
    return n
  end

  local strKeys, numKeys = {}, nil
  local sn, nn = 0, 0
  for key in pairs(value) do
    local kt = type(key)
    if kt == "string" then
      sn = sn + 1; strKeys[sn] = key
    elseif finiteNumber(key) then
      if not numKeys then numKeys = {} end
      nn = nn + 1; numKeys[nn] = key
    else
      error("codec object keys must be strings or finite numbers")
    end
  end
  if sn > 1 then tsort(strKeys) end
  if nn == 0 then
    n = n + 1; out[n] = "o" .. tostring(sn) .. ";"
    for i = 1, sn do
      local key = strKeys[i]
      n = n + 1; out[n] = "s" .. tostring(#key) .. ":" .. key
      n = encodeInto(value[key], out, n)
    end
    return n
  end
  if nn > 1 then tsort(numKeys) end
  n = n + 1; out[n] = "m" .. tostring(nn + sn) .. ";"
  for i = 1, nn do
    local key = numKeys[i]
    n = encodeInto(key, out, n)
    n = encodeInto(value[key], out, n)
  end
  for i = 1, sn do
    local key = strKeys[i]
    n = n + 1; out[n] = "s" .. tostring(#key) .. ":" .. key
    n = encodeInto(value[key], out, n)
  end
  return n
end

local function countAt(data, index, delimiterByte, delimStr)
  local stop = sfind(data, delimStr, index, true)
  if not stop or stop == index then
    error("codec invalid length or count")
  end
  local count = 0
  for i = index, stop - 1 do
    local b = sbyte(data, i)
    if b < 48 or b > 57 then
      error("codec invalid length or count")
    end
    count = count * 10 + (b - 48)
  end
  local cursor = stop + 1
  if count > #data - cursor + 1 then
    error("codec invalid length or count")
  end
  return count, cursor
end

local function decodeAt(data, index, depth)
  if depth > MAX_DEPTH then
    error("codec nesting limit")
  end
  local tag = sbyte(data, index)
  if not tag then
    error("codec truncated")
  end
  index = index + 1

  if tag == 122 then -- 'z'
    return nil, index
  end
  if tag == 116 then -- 't'
    return true, index
  end
  if tag == 102 then -- 'f'
    return false, index
  end
  if tag == 110 then -- 'n'
    local stop = sfind(data, ";", index, true)
    if not stop then error("codec missing ;") end
    local number = tonumber(ssub(data, index, stop - 1))
    if not number or number ~= number or abs(number) == huge then
      error("codec bad number")
    end
    return number, stop + 1
  end
  if tag == 115 then -- 's'
    local length, startAt = countAt(data, index, 58, ":")
    local finish = startAt + length - 1
    return ssub(data, startAt, finish), finish + 1
  end

  if tag == 97 then -- 'a'
    local count, cursor = countAt(data, index, 59, ";")
    local array = {}
    for item = 1, count do
      array[item], cursor = decodeAt(data, cursor, depth + 1)
    end
    return array, cursor
  end
  if tag == 111 then -- 'o'
    local count, cursor = countAt(data, index, 59, ";")
    local object, seen = {}, {}
    for _ = 1, count do
      local key
      key, cursor = decodeAt(data, cursor, depth + 1)
      if type(key) ~= "string" or seen[key] then
        error("codec invalid or repeated object key")
      end
      seen[key] = true
      object[key], cursor = decodeAt(data, cursor, depth + 1)
    end
    return object, cursor
  end
  if tag == 109 then -- 'm'
    local count, cursor = countAt(data, index, 59, ";")
    local object, seen = {}, {}
    for _ = 1, count do
      local key
      key, cursor = decodeAt(data, cursor, depth + 1)
      local kt = type(key)
      if (kt ~= "string" and kt ~= "number") or seen[key] then
        error("codec invalid or repeated map key")
      end
      seen[key] = true
      object[key], cursor = decodeAt(data, cursor, depth + 1)
    end
    return object, cursor
  end

  error("codec bad tag")
end

function Codec.encode(value)
  local out = {}
  encodeInto(value, out, 0)
  return tconcat(out)
end

-- Append a string-keyed field to an already-encoded string-keyed object (`o<n>;...`)
-- without re-serializing the existing fields. Caller guarantees `key` is absent.
function Codec.appendObjectField(encoded, key, value)
  if type(encoded) ~= "string" or type(key) ~= "string" or sbyte(encoded, 1) ~= 111 then
    return nil
  end
  local stop = sfind(encoded, ";", 2, true)
  if not stop or stop == 2 then return nil end
  local count = tonumber(ssub(encoded, 2, stop - 1))
  if not count or count ~= floor(count) or count < 0 then return nil end
  local out = { "o", sformat("%.0f", count + 1), ";", ssub(encoded, stop + 1), "s", sformat("%.0f", #key), ":", key }
  encodeInto(value, out, 8)
  return tconcat(out)
end

function Codec.decode(data, maxBytes)
  if type(data) ~= "string" then
    return nil, "codec data must be a string"
  end
  if #data > (maxBytes or Codec.MAX_BYTES) then
    return nil, "codec byte limit"
  end
  local ok, value, cursor = pcall(decodeAt, data, 1, 0)
  if not ok then
    return nil, value
  end
  if cursor ~= #data + 1 then
    return nil, "codec trailing bytes"
  end
  return value
end

return Codec
