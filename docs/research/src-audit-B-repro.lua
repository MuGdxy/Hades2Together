-- Minimal offline reproductions for docs/research/src-audit-B.md (audit only,
-- not part of tests/all.py; src/ is not changed).
--   luatex --luaonly docs/research/src-audit-B-repro.lua
-- Each case prints REPRODUCED when the suspected defect shows with the real
-- src/ modules, or NOT REPRODUCED otherwise.
local root = (arg and arg[0] or ""):match("^(.*)[/\\]docs[/\\]research[/\\]src%-audit%-B%-repro%.lua$") or "."

local environment = setmetatable({}, { __index = _G })
local modules = {}
function environment.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile(root .. "/src/" .. path, "t", environment))()
  end
  return modules[path]
end

local Server = environment.import("authority/server.lua")
local Tcp = environment.import("net/tcp.lua")
local Own = environment.import("client/own_seat.lua")

local function verdict(name, reproduced, detail)
  print(("%s %s: %s"):format(reproduced and "REPRODUCED" or "NOT REPRODUCED", name, detail))
end

-- B1. After a guest reconnects (new Client, seq restarts at 1), the server
-- keeps the seat's old seq map (Server:join never clears inputMap). Until the
-- stock sampler applies the first new submission, acks() reports the last
-- seq of the OLD connection. The own seat takes that as its newest ack and
-- skips every later (smaller) ack as "old ack" until the next alignment
-- (next room instance): reconciliation stops within the room.
do
  local game = { hostSeat = 1, guestInputs = { [2] = { sequence = 0 } }, inputSequences = {} }
  local server = setmetatable({ game = game }, Server)
  -- Old connection: client seq 49991..49995 = internal 1..5, all applied.
  for i = 1, 5 do game.inputSequences[2] = i; server:mapInput(2, 49990 + i) end
  game.guestInputs[2].sequence = 5
  local before = server:acks()[2]
  -- Reconnect: the new client sends seq 1..3 (internal 6..8), not applied yet.
  for i = 1, 3 do game.inputSequences[2] = 5 + i; server:mapInput(2, i) end
  local stale = server:acks()[2]
  game.guestInputs[2].sequence = 8
  local after = server:acks()[2]
  verdict("B1a server ack after reconnect", stale == 49995,
    ("before=%s staleWhileUnapplied=%s afterApplied=%s (new client seq max 3)"):format(before, stale, after))

  -- Client side: a fresh alignment (Own.clear), records of the new
  -- connection, then the stale ack once and the real acks after it.
  local own = Own.new({})
  Own.clear(own)
  for seq = 1, 40 do Own.record(own, seq, seq * 10, 0, seq * 0.05, true, 0) end
  local function snap(tick, ack, x)
    return { tick = tick, ack = { 0, ack }, hud = { false, { hp = 30, mhp = 30, mp = 0, mmp = 0 } },
      ents = { { k = "1:2", c = "hero", s = 2, x = x, y = 0, a = 0 } } }
  end
  local first = Own.reconcile(own, snap(1, stale, 30), 2, 0, false)
  local skipped, kinds = 0, {}
  for i = 1, 30 do
    local action = Own.reconcile(own, snap(1 + i, 3 + i, (3 + i) * 10 + 50), 2, 0, false)
    kinds[action.reason or action.kind] = (kinds[action.reason or action.kind] or 0) + 1
    if action.kind == "skip" and action.reason == "old ack" then skipped = skipped + 1 end
  end
  local list = {}
  for k, n in pairs(kinds) do list[#list + 1] = k .. "=" .. n end
  table.sort(list)
  verdict("B1b own seat after a stale ack", skipped == 30,
    ("first=%s (err=%s) then 30 real acks with a 50-unit error: %s"):format(first.kind,
      tostring(first.err), table.concat(list, ",")))
end

-- B2. The authority closes a guest connection when its send queue holds more
-- than 4 * (64 KB + 4) bytes (net/tcp.lua MAX_QUEUED_BYTES; server.lua reply
-- closes on any send failure). A guest that stops reading for a few steps
-- (a map load on the guest, a slow uplink) is disconnected instead of
-- receiving the newest state later.
do
  local socket = { sent = 0 }
  function socket:settimeout() return true end
  function socket:send() return nil, "timeout", 0 end -- peer not reading
  function socket:receive() return nil, "timeout", "" end
  function socket:close() self.closed = true end
  local stream = assert(Tcp.attach(socket))
  local peer = { stream = stream, view = 2, playerId = 2 }
  local server = setmetatable({}, Server)
  local pad = string.rep("x", 28000) -- one ~28 KB part, as the room-change ev2 halves
  local steps = 0
  while not stream.closed and steps < 50 do
    steps = steps + 1
    server:sendView(peer, { snap = { { t = "snap2", pad = pad } }, events = {} })
  end
  verdict("B2 send queue full closes the peer", stream.closed == "send queue full",
    ("closed=%s after %d steps of one 28 KB message"):format(tostring(stream.closed), steps))
end
