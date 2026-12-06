-- Test-only combat driver for trace recordings (docs/view-protocol.md).
--   texlua tools/trace/fight.lua <control dir> <seconds> [seat] [port]
-- Watches the authority (hello view = 2, watch = true). The seat's hero walks
-- toward the nearest enemy and swings the staff (Attack2) in range.
--   seat 1 (default): appends to <control dir>/commands.txt, the authority
--     queue `h2t.ps1 input` writes (<control dir> = authority profile).
--   seat 2: rewrites <control dir>/dual-input.txt, the dual guest probe's
--     command file `h2t.ps1 dual input` writes (<control dir> = guest profile);
--     the guest client sends it to the authority like any player input.
-- These are stock inputs; no kill shortcut.

local script = (arg and arg[0] or "tools/trace/fight.lua"):gsub("\\", "/")
local root = script:match("^(.*)/tools/trace/fight%.lua$") or "."
package.path = root .. "/src/?.lua;" .. package.path
function import(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
local Codec = import("protocol/codec.lua")
local Messages = import("protocol/messages.lua")
local socket = require("socket")

local control, seconds = assert(arg[1], "control dir"), tonumber(arg[2] or 120)
local seat, port = tonumber(arg[3] or 1), tonumber(arg[4] or 27780)
local commands = control .. "/commands.txt"
local commandId = math.floor(os.time() * 1000)
local REACH = 260

local function u32(n)
  return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

local function send(line)
  if seat == 1 then
    local file = assert(io.open(commands, "ab"))
    file:write(line, "\n")
    file:close()
    return
  end
  -- "input 1 x y [Attack2]" -> guest probe "<id> input x y <seconds> [Attack2]".
  local x, y, button = line:match("^input 1 (%S+) (%S+) ?(%S*)$")
  commandId = commandId + 1
  local file = assert(io.open(control .. "/dual-input.txt", "wb"))
  file:write(("%d input %s %s 0.3 %s\n"):format(commandId, x, y, button))
  file:close()
end

local conn, ok
local connectBy = socket.gettime() + 120
repeat
  conn = socket.tcp()
  conn:settimeout(2)
  ok = conn:connect("127.0.0.1", port)
  if not ok then conn:close(); socket.sleep(0.5) end
until ok or socket.gettime() > connectBy
assert(ok, "authority port unavailable")
local hello = Codec.encode(Messages.hello("TraceFight", nil, Messages.VIEW, true, 2))
assert(conn:send(u32(#hello) .. hello))
conn:settimeout(0)

local buffer = ""
local function poll()
  local latest
  while true do
    local data, err, partial = conn:receive(8192)
    local chunk = data or partial or ""
    buffer = buffer .. chunk
    if not data and err ~= "timeout" then error("connection " .. tostring(err)) end
    -- Stop at the first short read: frames keep arriving, so waiting for an
    -- empty read would never return.
    if not data then break end
  end
  while #buffer >= 4 do
    local a, b, c, d = buffer:byte(1, 4)
    local length = ((a * 256 + b) * 256 + c) * 256 + d
    if #buffer < 4 + length then break end
    local msg = Codec.decode(buffer:sub(5, 4 + length))
    buffer = buffer:sub(5 + length)
    if msg and msg.t == "snap2" then latest = msg end
  end
  return latest
end

local finish = socket.gettime() + seconds
local swing, sent, snap, idle = false, 0, nil, false
while socket.gettime() < finish do
  snap = poll() or snap
  local hero, nearest, best
  for _, e in ipairs(snap and snap.ents or {}) do
    if e.c == "hero" and e.s == seat then hero = e end
  end
  if hero and hero.x then
    for _, e in ipairs(snap.ents) do
      if e.c == "unit" and e.al ~= false and e.x then
        local d = math.sqrt((e.x - hero.x) ^ 2 + (e.y - hero.y) ^ 2)
        if not best or d < best then best, nearest = d, e end
      end
    end
  end
  if nearest then
    local dx, dy = (nearest.x - hero.x) / math.max(best, 1), (nearest.y - hero.y) / math.max(best, 1)
    if best > REACH then
      send(("input 1 %.3f %.3f"):format(dx, dy))
    else
      swing = not swing
      send(swing and ("input 1 %.3f %.3f Attack2"):format(dx * 0.2, dy * 0.2) or "input 1 0 0")
    end
    sent = sent + 1
  elseif hero and sent > 0 and not idle then
    send("input 1 0 0")
  end
  idle = not nearest
  socket.sleep(0.15)
end
send("input 1 0 0")
conn:close()
print(("fight: commands=%d"):format(sent))
