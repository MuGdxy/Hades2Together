-- Restricted compact binary TLV serializer for protocol tables.
-- Values: nil, boolean, number, string, array, string-keyed object, string/number map.
-- Object/map keys are written in sorted order so the same table encodes the same bytes.
--
-- Wire format (pure Lua 5.2, zero external deps):
--   0x10       : nil
--   0x11       : false
--   0x12       : true
--   0x13 <uV>  : unsigned integer (0 .. 2^53-1) as LEB128 varint
--   0x14 <uV>  : negative integer (-1 .. -(2^53-1)) as LEB128 varint of -v
--   0x15 <8B>  : finite IEEE-754 float64 (big-endian)
--   0x16 <uV><B>: string
--   0x17 <uV>  : array of uV values
--   0x18 <uV>  : string-keyed object of uV pairs (<uV keyLen><keyBytes><val>)
--   0x19 <uV>  : mixed map of uV pairs (<val key><val value>)
--   0x1A <zV>  : exact half-integer (v * 2 is integer), ZigZag varint
--   0x80..0x9F : short string (len = tag - 0x80, 0..31 bytes)
--   0xA0..0xDF : small uint (val = tag - 0xA0, 0..63)
--   0xE0..0xEF : small array (len = tag - 0xE0, 0..15)
--   0xF0..0xFF : small string-keyed object (count = tag - 0xF0, 0..15)
--
-- Legacy ASCII tags ('a','f','m','n','o','s','t','z' in 0x61..0x7A) are also
-- accepted on decode for backward compatibility with existing wire fixtures.
-- Bytes 0x01..0x0F are reserved for L2 schema-binary frames (protocol/bin_wire.lua).

local Codec = {}

Codec.MAX_BYTES = 64 * 1024
local MAX_DEPTH = 24
local MAX_SAFE_INT = 9007199254740991 -- 2^53 - 1

local floor = math.floor
local huge = math.huge
local abs = math.abs
local frexp = math.frexp
local ldexp = math.ldexp
local schar = string.char
local sbyte = string.byte
local sfind = string.find
local ssub = string.sub
local tsort = table.sort
local tconcat = table.concat

-- ------------------------------------------------------ binary primitives ----

local function encodeVarU(v)
  if v < 128 then
    return schar(v)
  end
  if v < 16384 then
    local lo = v % 128
    return schar(lo + 128, (v - lo) / 128)
  end
  local b = {}
  local k = 0
  while v >= 128 do
    local lo = v % 128
    k = k + 1
    b[k] = lo + 128
    v = (v - lo) / 128
  end
  k = k + 1
  b[k] = v
  return schar(table.unpack(b, 1, k))
end

local function readVarU(data, pos)
  local b = sbyte(data, pos)
  if not b then error("codec truncated") end
  if b < 128 then return b, pos + 1 end
  local val = b - 128
  local mult = 128
  pos = pos + 1
  for _ = 1, 7 do
    b = sbyte(data, pos)
    if not b then error("codec truncated") end
    pos = pos + 1
    if b < 128 then
      val = val + b * mult
      if val > MAX_SAFE_INT then error("codec integer overflow") end
      return val, pos
    end
    val = val + (b - 128) * mult
    mult = mult * 128
  end
  error("codec varint overflow")
end

local function encodeZigZag(v)
  return encodeVarU(v >= 0 and (v * 2) or (-v * 2 - 1))
end

local function readZigZag(data, pos)
  local u, nextPos = readVarU(data, pos)
  if u % 2 == 0 then
    return u / 2, nextPos
  end
  return -((u + 1) / 2), nextPos
end

local function encodeF64(v)
  local sign = 0
  if v < 0 or (v == 0 and 1 / v < 0) then
    sign = 128
    v = -v
  end
  if v == 0 then
    return schar(sign, 0, 0, 0, 0, 0, 0, 0)
  end
  local mant, exp = frexp(v)
  local e = exp + 1022
  if e <= 0 then
    mant = floor(ldexp(v, 1074) + 0.5)
    e = 0
  else
    mant = floor((mant * 2 - 1) * 4503599627370496 + 0.5)
    if mant >= 4503599627370496 then
      mant = 0
      e = e + 1
    end
  end
  local b1 = sign + floor(e / 16)
  local mHi = floor(mant / 4294967296)
  local mLo = mant - mHi * 4294967296
  local b2 = (e % 16) * 16 + floor(mHi / 65536)
  local b3 = floor(mHi / 256) % 256
  local b4 = mHi % 256
  local b5 = floor(mLo / 16777216)
  local b6 = floor(mLo / 65536) % 256
  local b7 = floor(mLo / 256) % 256
  local b8 = mLo % 256
  return schar(b1, b2, b3, b4, b5, b6, b7, b8)
end

local function readF64(data, pos)
  local b1, b2, b3, b4, b5, b6, b7, b8 = sbyte(data, pos, pos + 7)
  if not b8 then error("codec truncated") end
  local sign = b1 >= 128 and -1 or 1
  local e = (b1 % 128) * 16 + floor(b2 / 16)
  local mHi = (b2 % 16) * 65536 + b3 * 256 + b4
  local mLo = ((b5 * 256 + b6) * 256 + b7) * 256 + b8
  local mant = mHi * 4294967296 + mLo
  if e == 2047 then
    error("codec bad number")
  end
  local v
  if e == 0 then
    v = mant == 0 and 0 or ldexp(mant, -1074)
  else
    v = ldexp(1 + mant / 4503599627370496, e - 1023)
  end
  return sign * v, pos + 8
end

Codec.encodeVarU = encodeVarU
Codec.readVarU = readVarU
Codec.encodeZigZag = encodeZigZag
Codec.readZigZag = readZigZag
Codec.encodeF64 = encodeF64
Codec.readF64 = readF64

-- ---------------------------------------------------------- table helpers ----

local function isArray(value)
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

-- --------------------------------------------------------- binary encoder ----

local function encodeInto(value, out, n)
  local kind = type(value)
  if value == nil then
    n = n + 1; out[n] = "\x10"; return n
  end
  if kind == "boolean" then
    n = n + 1; out[n] = value and "\x12" or "\x11"; return n
  end
  if kind == "number" then
    if value ~= value or value == huge or value == -huge then
      error("codec cannot encode non-finite number")
    end
    if value == floor(value) and value >= -MAX_SAFE_INT and value <= MAX_SAFE_INT then
      if value >= 0 then
        if value <= 63 then
          n = n + 1; out[n] = schar(0xA0 + value); return n
        end
        n = n + 1; out[n] = "\x13" .. encodeVarU(value); return n
      end
      n = n + 1; out[n] = "\x14" .. encodeVarU(-value); return n
    end
    local doubled = value * 2
    if doubled == floor(doubled) and doubled >= -2147483648 and doubled <= 2147483647 then
      n = n + 1; out[n] = "\x1A" .. encodeZigZag(doubled); return n
    end
    n = n + 1; out[n] = "\x15" .. encodeF64(value); return n
  end
  if kind == "string" then
    local len = #value
    if len <= 31 then
      n = n + 1; out[n] = schar(0x80 + len) .. value; return n
    end
    n = n + 1; out[n] = "\x16" .. encodeVarU(len) .. value; return n
  end
  if kind ~= "table" then
    error("codec cannot encode " .. kind)
  end

  if isArray(value) then
    local len = #value
    if len <= 15 then
      n = n + 1; out[n] = schar(0xE0 + len)
    else
      n = n + 1; out[n] = "\x17" .. encodeVarU(len)
    end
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
    if sn <= 15 then
      n = n + 1; out[n] = schar(0xF0 + sn)
    else
      n = n + 1; out[n] = "\x18" .. encodeVarU(sn)
    end
    for i = 1, sn do
      local key = strKeys[i]
      n = n + 1; out[n] = encodeVarU(#key) .. key
      n = encodeInto(value[key], out, n)
    end
    return n
  end
  if nn > 1 then tsort(numKeys) end
  n = n + 1; out[n] = "\x19" .. encodeVarU(nn + sn)
  for i = 1, nn do
    local key = numKeys[i]
    n = encodeInto(key, out, n)
    n = encodeInto(value[key], out, n)
  end
  for i = 1, sn do
    local key = strKeys[i]
    n = encodeInto(key, out, n)
    n = encodeInto(value[key], out, n)
  end
  return n
end

-- --------------------------------------------------------- legacy & bin dec --

local function asciiCountAt(data, index, delimStr)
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

  -- Compact binary fix-tags (0x80..0xFF)
  if tag >= 0x80 then
    if tag <= 0x9F then -- fixstr 0..31
      local len = tag - 0x80
      local finish = index + len - 1
      if finish > #data then error("codec truncated") end
      return ssub(data, index, finish), finish + 1
    end
    if tag <= 0xDF then -- fixuint 0..63
      return tag - 0xA0, index
    end
    if tag <= 0xEF then -- fixarr 0..15
      local count = tag - 0xE0
      local array = {}
      local cursor = index
      for item = 1, count do
        array[item], cursor = decodeAt(data, cursor, depth + 1)
      end
      return array, cursor
    end
    -- fixobj 0..15 (0xF0..0xFF)
    local count = tag - 0xF0
    local object, seen = {}, {}
    local cursor = index
    for _ = 1, count do
      local klen
      klen, cursor = readVarU(data, cursor)
      local kEnd = cursor + klen - 1
      if kEnd > #data then error("codec truncated") end
      local key = ssub(data, cursor, kEnd)
      if seen[key] then error("codec invalid or repeated object key") end
      seen[key] = true
      object[key], cursor = decodeAt(data, kEnd + 1, depth + 1)
    end
    return object, cursor
  end

  -- Binary TLV tags (0x10..0x1A)
  if tag == 0x10 then return nil, index end
  if tag == 0x11 then return false, index end
  if tag == 0x12 then return true, index end
  if tag == 0x13 then return readVarU(data, index) end
  if tag == 0x14 then
    local v, nextPos = readVarU(data, index)
    return -v, nextPos
  end
  if tag == 0x15 then return readF64(data, index) end
  if tag == 0x1A then
    local v, nextPos = readZigZag(data, index)
    return v * 0.5, nextPos
  end
  if tag == 0x16 then
    local len, startAt = readVarU(data, index)
    local finish = startAt + len - 1
    if finish > #data then error("codec truncated") end
    return ssub(data, startAt, finish), finish + 1
  end
  if tag == 0x17 then
    local count, cursor = readVarU(data, index)
    if count > #data - cursor + 1 then error("codec invalid length or count") end
    local array = {}
    for item = 1, count do
      array[item], cursor = decodeAt(data, cursor, depth + 1)
    end
    return array, cursor
  end
  if tag == 0x18 then
    local count, cursor = readVarU(data, index)
    if count > #data - cursor + 1 then error("codec invalid length or count") end
    local object, seen = {}, {}
    for _ = 1, count do
      local klen
      klen, cursor = readVarU(data, cursor)
      local kEnd = cursor + klen - 1
      if kEnd > #data then error("codec truncated") end
      local key = ssub(data, cursor, kEnd)
      if seen[key] then error("codec invalid or repeated object key") end
      seen[key] = true
      object[key], cursor = decodeAt(data, kEnd + 1, depth + 1)
    end
    return object, cursor
  end
  if tag == 0x19 then
    local count, cursor = readVarU(data, index)
    if count > #data - cursor + 1 then error("codec invalid length or count") end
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

  -- Legacy ASCII tags (kept for backward compatibility with existing fixtures)
  if tag == 122 then return nil, index end -- 'z'
  if tag == 116 then return true, index end -- 't'
  if tag == 102 then return false, index end -- 'f'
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
    local length, startAt = asciiCountAt(data, index, ":")
    local finish = startAt + length - 1
    return ssub(data, startAt, finish), finish + 1
  end
  if tag == 97 then -- 'a'
    local count, cursor = asciiCountAt(data, index, ";")
    local array = {}
    for item = 1, count do
      array[item], cursor = decodeAt(data, cursor, depth + 1)
    end
    return array, cursor
  end
  if tag == 111 then -- 'o'
    local count, cursor = asciiCountAt(data, index, ";")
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
    local count, cursor = asciiCountAt(data, index, ";")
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

Codec.encodeInto = encodeInto
Codec.decodeAt = decodeAt

function Codec.encode(value)
  local out = {}
  encodeInto(value, out, 0)
  return tconcat(out)
end

-- Append a string-keyed field to an already-encoded string-keyed object
-- (binary fixobj 0xF0..0xFF, binary 0x18, or legacy ASCII 'o') without
-- re-serializing the existing fields. Caller guarantees `key` is absent.
function Codec.appendObjectField(encoded, key, value)
  if type(encoded) ~= "string" or type(key) ~= "string" or #encoded == 0 then
    return nil
  end
  local tag = sbyte(encoded, 1)
  if tag >= 0xF0 then
    local count = tag - 0xF0 + 1
    local hdr = count <= 15 and schar(0xF0 + count) or ("\x18" .. encodeVarU(count))
    local out = { hdr, ssub(encoded, 2), encodeVarU(#key) .. key }
    encodeInto(value, out, 3)
    return tconcat(out)
  end
  if tag == 0x18 then
    local ok, count, bodyPos = pcall(readVarU, encoded, 2)
    if not ok then return nil end
    local out = { "\x18" .. encodeVarU(count + 1), ssub(encoded, bodyPos), encodeVarU(#key) .. key }
    encodeInto(value, out, 3)
    return tconcat(out)
  end
  if tag == 111 then -- legacy ASCII 'o'
    local stop = sfind(encoded, ";", 2, true)
    if not stop or stop == 2 then return nil end
    local count = tonumber(ssub(encoded, 2, stop - 1))
    if not count or count ~= floor(count) or count < 0 then return nil end
    local out = { "o" .. tostring(count + 1) .. ";", ssub(encoded, stop + 1), "s" .. tostring(#key) .. ":" .. key }
    encodeInto(value, out, 3)
    return tconcat(out)
  end
  return nil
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
