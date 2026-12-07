-- A synthesized §9 trace through the guest's real receive path:
-- tcp.lua framing -> client/connection.lua accept -> client/view.lua -> puppets.
--   lua tests/guest_trace.lua <trace>   (tools/trace/trace.py synth --origin 1000,800 --door-id 557401)
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]guest_trace%.lua$") or "."
local tracePath = assert(arg[1], "usage: guest_trace.lua <trace | directory holding main.h2ttrace>")
if not tracePath:match("%.h2ttrace$") then tracePath = tracePath .. "/main.h2ttrace" end

local env = setmetatable({}, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))() end
  return modules[path]
end
local BinWire = env.import("protocol/bin_wire.lua")
local Codec = env.import("protocol/codec.lua")
local Connection = env.import("client/connection.lua")
local View = env.import("client/view.lua")

local function check(ok, message) if not ok then error(message, 2) end end

local function toHex(bytes)
  return (bytes:gsub(".", function(c) return ("%02x"):format(c:byte()) end))
end

local function fromHex(hex)
  local clean = hex:gsub("%s+", "")
  check(#clean > 0 and #clean % 2 == 0 and clean:match("^[0-9a-fA-F]+$") ~= nil,
    "bad hex from trace.py welcome: " .. tostring(hex))
  return (clean:gsub("..", function(cc) return string.char(tonumber(cc, 16)) end))
end

local function replayWelcomeFromTracePy(traceFile, helloBytes)
  local py = os.getenv("PYTHON") or "python"
  local script = (root .. "/tools/trace/trace.py"):gsub("\\", "/")
  local tpath = traceFile:gsub("\\", "/")
  local cmd
  if py:find(" ", 1, true) then
    cmd = ('""%s" "%s" welcome "%s" --hello-hex %s"'):format(py, script, tpath, toHex(helloBytes))
  else
    cmd = ('%s "%s" welcome "%s" --hello-hex %s'):format(py, script, tpath, toHex(helloBytes))
  end
  local pipe = assert(io.popen(cmd, "r"))
  local out = pipe:read("*a") or ""
  pipe:close()
  return fromHex(out)
end

local file = assert(io.open(tracePath, "rb"))
local data = file:read("*a")
file:close()
local newline = data:find("\n", 1, true)
local seat, startTick, maxPlayers = data:sub(1, newline - 1):match("^H2T%-TRACE 2 (%d+) (%d+) (%d+)$")
seat, maxPlayers = tonumber(seat), tonumber(maxPlayers)
check(seat == 2 and maxPlayers == 4 and tonumber(startTick) == 1000, "header")
local function u32(at) local a, b, c, d = data:byte(at, at + 3); return ((a * 256 + b) * 256 + c) * 256 + d end
local records, at = {}, newline + 1
local binSnapCount, binEvCount = 0, 0
while at <= #data do
  local ms, length = u32(at), u32(at + 4)
  local raw = data:sub(at + 4, at + 7 + length)
  local tag = raw:byte(5)
  check(BinWire.isBinFrame(raw:sub(5)), ("expected BinWire frame in trace, got tag 0x%02x"):format(tag or 0))
  if tag == BinWire.TAG_SNAP or tag == BinWire.TAG_LANE1 then
    binSnapCount = binSnapCount + 1
  elseif tag == BinWire.TAG_EV then
    binEvCount = binEvCount + 1
  end
  records[#records + 1] = { ms = ms, bytes = raw }
  at = at + 8 + length
end
check(#records == 201 + 9, "records " .. #records)
check(binSnapCount == 201 and binEvCount == 9, ("expected 201 BinWire snaps + 9 BinWire ev2, got %d + %d"):format(binSnapCount, binEvCount))

-- The socket the guest reads: bytes queued by the test as the replayer would send them.
local inbox, sentWire, now = "", "", 0
local api = { gettime = function() return now end }
api.tcp = function()
  return {
    settimeout = function() return 1 end,
    connect = function() return 1 end,
    send = function(_, bytes) sentWire = sentWire .. bytes; return #bytes end,
    close = function() end,
    receive = function(_, n)
      if #inbox == 0 then return nil, "timeout", "" end
      local take = inbox:sub(1, n)
      inbox = inbox:sub(#take + 1)
      if #take < n then return nil, "timeout", take end
      return take
    end,
  }
end

-- A tiny engine double with the calls the puppets make.
local objects, nextId, setAnimation = {}, 900000, {}
-- Stock data the puppets check names against (F8).
local g = { SessionState = { MapLoads = 1 }, SessionMapState = {}, EnemyData = { Brawler = {} }, ConsumableData = { MaxHealthDrop = {} },
  ObstacleData = { ErebusExitDoor = { UnlockedAnimation = "ErebusExitDoorUnlocked" } } }
local function spawn(args) nextId = nextId + 1; objects[nextId] = { name = args.Name, X = args.LocationX, Y = args.LocationY }; return nextId end
g.IdExists = function(args) return objects[args.Id] ~= nil end
g.SpawnUnit, g.SpawnObstacle = spawn, spawn
g.Destroy = function(args) objects[args.Id] = nil end
g.Teleport = function(args) objects[args.Id].X, objects[args.Id].Y = args.OffsetX, args.OffsetY end
g.SetAngle = function(args) objects[args.Id].angle = args.Angle end
g.SetGoalAngle = g.SetAngle
g.SetAnimation = function(args) setAnimation[#setAnimation + 1] = args.Name; objects[args.DestinationId].clip = args.Name end
g.GetName = function(args) return objects[args.Id] and objects[args.Id].name end
g.GetLocation = function(args) local o = objects[args.Id]; return o and { X = o.X, Y = o.Y } end
for _, name in ipairs({ "SetThingProperty", "SetUnitProperty", "SetScale", "RemoveFromGroup", "UseableOff",
  "SetInvulnerable", "Activate", "LoadPackages", "CreateAnimation" }) do g[name] = function() end end
objects[40000] = { name = "_PlayerUnit", X = 1000, Y = 800 }
objects[557401] = { name = "ErebusExitDoor", X = 1500, Y = 300 }

local view = View.new()
local client = assert(Connection.connect(api, 27780, "Guest", "127.0.0.1", false, view))
check(#sentWire > 4, "client sent real hello frame")
-- Obtain the EXACT welcome frame produced by tools/trace/trace.py (zero fabricated welcome!).
local welcomeFrame = replayWelcomeFromTracePy(tracePath, sentWire)
local welcomeMsg = assert(Codec.decode(welcomeFrame:sub(5)), "trace.py welcome decodes")
check(welcomeMsg.t == "welcome" and welcomeMsg.bin == BinWire.VERSION and welcomeMsg.playerId == seat,
  "trace.py replay welcome must carry bin=" .. tostring(BinWire.VERSION))
inbox = welcomeFrame
local base = 50
local next = 1
local samples, worst = 0, 0
-- 60 Hz frames for 10.5 s; the replayer delivers each record at its ms.
for frame = 0, 630 do
  now = base + frame / 60
  while records[next] and base + records[next].ms / 1000 <= now do
    inbox = inbox .. records[next].bytes
    next = next + 1
  end
  local accepted, failure = client:poll()
  check(accepted, "poll failed: " .. tostring(failure))
  View.update(view, g, now, client.playerId, 40000, "F_Combat01")
  -- Compare the Brawler puppet with the trace path at the render time.
  local p = view.puppets.byKey["1:5"]
  if p and view.renderTime then
    local t = view.renderTime - 600
    local x, y
    if t <= 3 then x, y = 550 + 150 * t, 650
    elseif t <= 5 then x, y = 1000, 650
    elseif t <= 8 then x, y = 1000, 650 + 100 * (t - 5)
    else x, y = 1000, 950 end
    local o = objects[p.id]
    local err = math.sqrt((o.X - x) ^ 2 + (o.Y - y) ^ 2)
    if err > worst then worst = err end
    samples = samples + 1
  end
  if frame == 7 * 60 then
    local p = view.puppets.byKey["1:p41"]
    check(p ~= nil and p.fromSnap == true, "projectile drawn from its snap2 entity (D041)")
  end
  if frame == 9 * 60 then
    check(view.puppets.byKey["1:20"] ~= nil, "reward appeared")
    check(objects[view.puppets.byKey["1:20"].id].name == "MaxHealthDrop", "reward puppet")
    check(view.puppets.byKey["1:p41"] == nil, "projectile ended by 7.5 s")
  end
end
check(client.playerId == 2, "welcome seat")
check(client.transport.binMode == true, "client negotiated BinWire mode")
check(view.received == 201, "snap2 received " .. view.received)
check(view.eventCounts.anim == 8 and view.eventCounts.proj == 1 and view.eventCounts.pend == 1
  and view.eventCounts.dmg == nil, "events")
check(view.projCovered == 1 and (view.projFallback or 0) == 0, "proj event covered by the snapshot entity")
check(samples > 500 and worst < 1, ("brawler error %.4f over %d frames"):format(worst, samples))
local brawler = view.puppets.byKey["1:5"]
check(brawler.animCalls == 4, "brawler SetAnimation calls " .. brawler.animCalls)
check(table.concat(brawler.clips, ",") == "Enemy_Brawler_Move,Enemy_Brawler_Idle,Enemy_Brawler_Move,Enemy_Brawler_Idle", "brawler clips")
check(view.puppets.byKey["1:3"].clip == "MelinoeIdle", "hero clip")
check(view.puppets.byKey["1:12"].native and view.puppets.byKey["1:12"].st == "unlocked", "door unlocked")
check(objects[557401].clip == "ErebusExitDoorUnlocked", "door animation")
check(view.puppets.byKey["1:4"] == nil, "own seat not a puppet")
check(math.abs(view.deviation.last) < 1e-9, "deviation")

-- Opus S-2: verify client strictly rejects a legacy Codec text-object snap2 over TCP.
local textSnap = Codec.encode({
  t = "snap2", v = 2, tick = 2000, time = 700.0,
  room = { name = "F_Combat01", inst = 1, exits = false, combat = true },
  ack = { 0, 0, 0, 0 }, ents = {}, hud = { false, false, false, false },
})
inbox = string.char(0, 0, math.floor(#textSnap / 256), #textSnap % 256) .. textSnap
local textOk, textErr = client:poll()
check(textOk == nil and textErr == "invalid server message", "legacy Codec text snap2 must be rejected, got " .. tostring(textErr))

print(("ok guest trace: %d snapshots, brawler worst error %.6f over %d frames, %d SetAnimation calls"):format(
  view.received, worst, samples, #setAnimation))
