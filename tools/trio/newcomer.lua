-- A new player identity for the D087 live check (test tool, not shipped):
--   texlua tools/trio/newcomer.lua <name> <port> <status file> <stop file> [address]
-- Connects to the authority's player port with a real hello (view 2) under a
-- name the roster does not hold, and writes what the authority answers to the
-- status file (one line, rewritten on every change):
--   newcomer name=<n> state=connecting|queued|joined|error|closed reason=<r> seat=<s> at=<epoch> queuedAt=<epoch> joinedAt=<epoch> frames=<n>
-- Once seated it keeps its upstream stream alive (one `up` frame every 0.2 s,
-- D080) and discards what the authority sends (snap2/ev2). It ends when the
-- stop file appears (closing its connection: the seat goes offline, closed)
-- or after 30 minutes.

local script = (arg and arg[0] or "tools/trio/newcomer.lua"):gsub("\\", "/")
local root = script:match("^(.*)/tools/trio/newcomer%.lua$") or "."
package.path = root .. "/src/?.lua;" .. package.path
function import(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end

local Codec = import("protocol/codec.lua")
local Messages = import("protocol/messages.lua")
local socket = require("socket")

local name, port, statusPath, stopPath, address = arg[1], tonumber(arg[2] or ""), arg[3], arg[4], arg[5] or "127.0.0.1"
assert(name and port and statusPath and stopPath, "usage: newcomer.lua <name> <port> <status file> <stop file> [address]")

local function u32(n)
  return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

local st = { state = "connecting", reason = "none", seat = "none", queuedAt = "none", joinedAt = "none", frames = 0 }
local last
local function write()
  local line = ("newcomer name=%s state=%s reason=%s seat=%s at=%.3f queuedAt=%s joinedAt=%s frames=%d\n"):format(
    name, st.state, tostring(st.reason):gsub("%s", "_"), tostring(st.seat), socket.gettime(), tostring(st.queuedAt),
    tostring(st.joinedAt), st.frames)
  if line:gsub(" at=%S+", "") == last then return end
  last = line:gsub(" at=%S+", "")
  local tmp = statusPath .. ".tmp"
  local f = io.open(tmp, "wb")
  if f then f:write(line); f:close(); os.remove(statusPath); os.rename(tmp, statusPath) end
end
local function stopRequested()
  local f = io.open(stopPath, "rb")
  if f then f:close(); return true end
end

write()
local conn = socket.tcp()
conn:settimeout(5)
local ok, err = conn:connect(address, port)
if not ok then st.state, st.reason = "error", "connect " .. tostring(err); write(); os.exit(2) end
local hello = Codec.encode(Messages.hello(name, nil, Messages.VIEW, nil, 2))
assert(conn:send(u32(#hello) .. hello))
conn:settimeout(0)

local buffer, tick, nextUp = "", 0, 0
local hardStop = socket.gettime() + 1800
while socket.gettime() < hardStop and not stopRequested() do
  local data, failure, partial = conn:receive(65536)
  local chunk = data or partial
  if chunk and #chunk > 0 then buffer = buffer .. chunk end
  if failure == "closed" then st.state, st.reason = "closed", "by the authority"; write(); break end
  while #buffer >= 4 do
    local a, b, c, d = buffer:byte(1, 4)
    local length = ((a * 256 + b) * 256 + c) * 256 + d
    if #buffer < 4 + length then break end
    local msg = Codec.decode(buffer:sub(5, 4 + length))
    buffer = buffer:sub(5 + length)
    st.frames = st.frames + 1
    if type(msg) == "table" then
      if msg.t == "queue" then
        st.state, st.reason, st.queuedAt = "queued", msg.reason, ("%.3f"):format(socket.gettime())
      elseif msg.t == "welcome" then
        st.state, st.reason, st.seat, st.joinedAt = "joined", "none", msg.playerId, ("%.3f"):format(socket.gettime())
      elseif msg.t == "error" then
        st.reason = msg.reason
        if st.state ~= "joined" then st.state = "error" end
      end
    end
  end
  local now = socket.gettime()
  if st.state == "joined" and now >= nextUp then
    tick = tick + 1
    local up = Codec.encode(Messages.up(tick))
    conn:send(u32(#up) .. up)
    nextUp = now + 0.2
  end
  write()
  socket.sleep(0.05)
end
conn:close()
if st.state ~= "error" then st.state = "closed" end
write()
