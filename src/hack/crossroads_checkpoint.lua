-- Process-restart journal. The launcher serializes writers. Windows can
-- rename into an empty slot while keeping the latest commit in the other one.
local Codec = import("protocol/codec.lua")
local Journal = {}
local limit = 4 * 1024 * 1024

local function checksum(data)
  local a, b = 1, 0
  for i = 1, #data do
    a = (a + data:byte(i)) % 65521
    b = (b + a) % 65521
  end
  return ("%08x"):format(b * 65536 + a)
end

local function slotPath(root, slot)
  return root .. "/checkpoint." .. slot
end

function Journal.readSlot(root, slot)
  assert(slot == 0 or slot == 1, "invalid checkpoint slot")
  local file, reason, code = io.open(slotPath(root, slot), "rb")
  if not file then
    if code == 2 then return nil end
    return nil, reason
  end
  local data = file:read(limit + 129)
  file:close()
  if not data then return nil, "empty checkpoint slot" end
  local serial, length, hash, offset = data:match("^H2TCP1 ([1-9]%d*) (%d+) (%x%x%x%x%x%x%x%x)\n()")
  local generation, size = tonumber(serial), tonumber(length)
  if not generation or generation > 9007199254740991 or generation % 2 ~= slot
      or not size or size > limit or #data - offset + 1 ~= size then return nil, "invalid checkpoint frame" end
  local payload = data:sub(offset)
  if checksum(payload) ~= hash then return nil, "checkpoint checksum mismatch" end
  local value, invalid = Codec.decode(payload, limit)
  if type(value) ~= "table" then return nil, invalid or "invalid checkpoint payload" end
  return { generation = generation, payload = payload, value = value }
end

function Journal.read(root)
  local even, evenError = Journal.readSlot(root, 0)
  local odd, oddError = Journal.readSlot(root, 1)
  local latest = even and odd and (even.generation > odd.generation and even or odd) or even or odd
  return latest, evenError or oddError
end

function Journal.encode(value)
  local data = Codec.encode(value)
  assert(#data <= limit, "checkpoint byte limit")
  return data
end

function Journal.decode(data)
  return Codec.decode(data, limit)
end

function Journal.publish(path, temporary, data)
  local file, reason = io.open(temporary, "wb")
  if not file then return nil, reason end
  local written, writeError = file:write(data)
  local flushed, flushError = file:flush()
  local closed, closeError = file:close()
  if not written or not flushed or not closed then return nil, writeError or flushError or closeError end
  local removed, removeError, code = os.remove(path)
  if not removed and code ~= 2 then return nil, removeError end
  return os.rename(temporary, path)
end

function Journal.commit(root, generation, payload)
  assert(type(generation) == "number" and generation >= 1 and generation <= 9007199254740991
    and generation % 1 == 0 and #payload <= limit, "invalid checkpoint generation or size")
  local path = slotPath(root, generation % 2)
  local header = ("H2TCP1 %.0f %d %s\n"):format(generation, #payload, checksum(payload))
  return Journal.publish(path, path .. ".tmp", header .. payload)
end

return Journal
