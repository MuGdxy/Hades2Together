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

local BinWire = import("protocol/bin_wire.lua")
local Messages = import("protocol/messages.lua")
local Tcp = import("net/tcp.lua")
local socket = require("socket")

local name, port, statusPath, stopPath, address = arg[1], tonumber(arg[2] or ""), arg[3], arg[4], arg[5] or "127.0.0.1"
assert(name and port and statusPath and stopPath, "usage: newcomer.lua <name> <port> <status file> <stop file> [address]")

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
local stream = assert(Tcp.attach(conn, socket.gettime))
assert(stream:send(Messages.hello(name, nil, Messages.VIEW, nil, BinWire.VERSION)))
stream:flush()

local tick, nextUp = 0, 0
local hardStop = socket.gettime() + 1800
while socket.gettime() < hardStop and not stopRequested() do
  stream:flush()
  local batch = stream:drain()
  for _, item in ipairs(batch) do
    local msg = item.msg
    st.frames = st.frames + 1
    if type(msg) == "table" then
      if msg.t == "queue" then
        st.state, st.reason, st.queuedAt = "queued", msg.reason, ("%.3f"):format(socket.gettime())
      elseif msg.t == "welcome" then
        if msg.bin ~= BinWire.VERSION then
          st.state, st.reason = "error", "unsupported_bin_version"
          stream:close("unsupported_bin_version")
          break
        end
        st.state, st.reason, st.seat, st.joinedAt = "joined", "none", msg.playerId, ("%.3f"):format(socket.gettime())
      elseif msg.t == "error" then
        st.reason = msg.reason
        if st.state ~= "joined" then st.state = "error" end
      end
    end
  end
  if stream.closed then
    if st.state ~= "error" then st.state, st.reason = "closed", tostring(stream.closed) end
    write()
    break
  end
  local now = socket.gettime()
  if st.state == "joined" and now >= nextUp then
    tick = tick + 1
    stream:send(Messages.up(tick))
    stream:flush()
    nextUp = now + 0.2
  end
  write()
  socket.sleep(0.05)
end
stream:close()
if st.state ~= "error" then st.state = "closed" end
write()
