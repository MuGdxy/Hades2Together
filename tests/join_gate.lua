-- New players only at the crossroads (D087): the authority holds a new
-- identity's hello (queue, no seat) during a night and seats it when the team
-- is at the crossroads; a name the roster holds reconnects at any time; a
-- brand-new world lets its first arrivals in.
--   A   the rule (protocol/session.lua Session.admit);
--   S   the live server: queue message, no seat, readback, seated later,
--       reconnect, duplicate queued name, a held peer sending input;
--   G   the facts from the game (hack/seat_context_game.lua Game:JoinFacts):
--       crossroads map, brand-new world, an H2T restore, no world yet;
--   C   the client: a queue message keeps the connection waiting (no
--       welcome timeout), the welcome seats it.
--   texlua tests/join_gate.lua
-- Real src/ modules; the stock game and the sockets are modeled.

local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = "src" },
  config = {},
  rom = { log = { info = function() end, warning = function() end }, data = {} },
}, { __index = _G })
env._G = env
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local BinWire = env.import("protocol/bin_wire.lua")
local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Tcp = env.import("net/tcp.lua")
local WorldView = env.import("hack/world_view.lua")
local Server = env.import("authority/server.lua")
local Game = env.import("hack/game.lua")
local Connection = env.import("client/connection.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- ------------------------------------------------------------------ rule ----

test("A: roster names always; new identities at the crossroads or in a brand-new world, else queued", function()
  local session = Session.new("serve", 4)
  Session.join(session, "Alice")
  eq(Session.admit(session, "Alice", {}), "known", "a roster name reconnects at night")
  eq(Session.admit(session, "Alice", { loading = true }), "known", "even before the world is up")
  eq(Session.admit(session, "Bob", { known = true }), "known", "on record in the host world")
  eq(Session.admit(session, "Bob", { hub = true }), "hub", "at the crossroads")
  eq(Session.admit(session, "Bob", { fresh = true }), "fresh-world", "a brand-new world")
  local how, why = Session.admit(session, "Bob", {})
  eq(how, nil); eq(why, "night", "queued during a night")
  how, why = Session.admit(session, "Bob", { loading = true, hub = true })
  eq(how, nil); eq(why, "loading", "no world yet")
  eq(Messages.validQueue(Messages.queue("night")), true)
  eq(Messages.validQueue({ t = "queue", reason = "other" }), false, "unknown reason")
  eq(Messages.validQueue({ t = "queue", reason = "night", x = 1 }), false, "extra key")
end)

-- ------------------------------------------------------------ live server ----

local function header(length)
  return string.char(math.floor(length / 16777216), math.floor(length / 65536) % 256,
    math.floor(length / 256) % 256, length % 256)
end
local function frame(msg)
  local bytes = Codec.encode(msg)
  return header(#bytes) .. bytes
end
local function frames(data)
  local out, index = {}, 1
  while index + 3 <= #data do
    local a, b, c, d = data:byte(index, index + 3)
    local length = ((a * 256 + b) * 256 + c) * 256 + d
    out[#out + 1] = assert(Codec.decode(data:sub(index + 4, index + 3 + length)))
    index = index + 4 + length
  end
  return out
end
local function socket()
  local s = { incoming = "", sent = "" }
  local rSock = { incoming = "" }
  function rSock:settimeout() return true end
  function rSock:receive(n)
    local b = self.incoming:sub(1, n)
    self.incoming = self.incoming:sub(#b + 1)
    if #b == n then return b end
    return nil, "timeout", b
  end
  function rSock:send(d) return #d end
  function rSock:close() end
  local reader = assert(Tcp.attach(rSock))
  reader.autoResync = false
  function s:settimeout() return true end
  function s:receive(n)
    if self.closed then return nil, "closed" end
    local bytes = self.incoming:sub(1, n)
    self.incoming = self.incoming:sub(#bytes + 1)
    if #bytes == n then return bytes end
    return nil, "timeout", bytes
  end
  function s:send(data) self.sent = self.sent .. data; return #data end
  function s:close() self.closed = true end
  function s:read()
    rSock.incoming = rSock.incoming .. self.sent
    self.sent = ""
    local out = {}
    while true do
      local batch = reader:drain()
      if #batch == 0 then break end
      for _, it in ipairs(batch) do out[#out + 1] = it.msg end
    end
    return out
  end
  return s
end
local function socketApi()
  local api = { queue = {}, now = 100 }
  function api.gettime() return api.now end
  function api.tcp()
    local listener = {}
    function listener:bind() return true end
    function listener:listen() return true end
    function listener:settimeout() return true end
    function listener:getsockname() return "127.0.0.1", 27780 end
    function listener:close() end
    function listener:accept()
      local client = table.remove(api.queue, 1)
      if client then return client end
      return nil, "timeout"
    end
    return listener
  end
  function api.connect(msg)
    local conn = socket()
    conn.incoming = msg and frame(msg) or ""
    api.queue[#api.queue + 1] = conn
    return conn
  end
  return api
end
local function stockGame()
  local stock = { ActiveEnemies = {}, MapState = { OfferedExitDoors = {}, ActiveObstacles = {} }, LootObjects = {},
    _worldTime = 10, HubRoomData = { Hub_Main = {}, Hub_PreRun = {} } }
  for _, name in ipairs(WorldView.WRAPPED) do stock[name] = function() end end
  function stock.GetLocation() return { X = 0, Y = 0 } end
  function stock.IdExists() return true end
  function stock.OnProjectileCreation() end
  function stock.OnProjectileDeath() end
  return stock
end

-- The live authority; facts: the test's JoinFacts table (nil: the real Game:JoinFacts).
local function authority(facts)
  local api = socketApi()
  local g = stockGame()
  env.rom.game = g
  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.inputSequences, game.guestInputs = {}, {}
  game.current = { room = { Name = "F_Combat01" }, inst = 7 }
  function game:ActiveRoom() return self.current.room end
  function game:BoundGuestUnit() return nil end
  function game:ReadActors()
    return { heroes = {}, enemies = {}, room = { id = self.current.inst, name = self.current.room.Name, exitsUnlocked = false, leaving = false } }
  end
  function game:RouteBoundary() return true end
  function game:ViewSnapshot(actors, tick, ack) return WorldView.snapshot(self, g, actors, tick, 4, ack) end
  function game:ViewEvents() return {} end
  if facts then function game:JoinFacts() return facts end end
  local server = assert(Server.live(api, 27780, game))
  return server, api, game, g
end
local function step(server, api, n)
  for _ = 1, n or 1 do
    api.now = api.now + 0.05
    assert(server:step())
  end
end
local function joinLine(server, api)
  for _, line in ipairs(server:netLines(api.now)) do
    if line:find("^join ") then return line end
  end
end
local function hello(api, name) return api.connect(Messages.hello(name, nil, 2, nil, BinWire.VERSION)) end

test("S: a new identity during a night is held: queue message, no seat, no hello timeout, readback", function()
  local facts = {}
  local server, api = authority(facts)
  local conn = hello(api, "Newcomer")
  step(server, api)
  local got = conn:read()
  eq(#got, 1); eq(got[1].t, "queue"); eq(got[1].reason, "night")
  eq(Session.findSeat(server.session, "Newcomer"), nil, "no seat")
  step(server, api, 80) -- 4 s, past the 2 s hello timeout
  eq(conn.closed, nil, "the held connection stays open")
  eq(#conn:read(), 0, "nothing more while held")
  assert(joinLine(server, api):match("^join queued=Newcomer:night:%d"), joinLine(server, api))
  assert(joinLine(server, api):match("last=Newcomer:queued:night$"), joinLine(server, api))
  -- The team returns to the crossroads: seated at the next poll, welcome.
  facts.hub = true
  step(server, api)
  got = conn:read()
  eq(got[1].t, "welcome", "seated at the crossroads")
  local seat = Session.findSeat(server.session, "Newcomer")
  eq(got[1].playerId, seat)
  assert(joinLine(server, api):match("^join queued=none last=Newcomer:queued:night,Newcomer:hub:" .. seat .. "$"), joinLine(server, api))
end)

test("S: a roster name reconnects at any time; a held peer's frames are refused; one hold per name", function()
  local facts = { fresh = true }
  local server, api = authority(facts)
  local first = hello(api, "Alice")
  step(server, api)
  eq(first:read()[1].t, "welcome", "brand-new world: first arrival seated")
  assert(joinLine(server, api):match("Alice:fresh%-world:1"), joinLine(server, api))
  facts.fresh = false -- the night goes on (the world was saved)
  first:close()
  step(server, api)
  eq(Session.online(server.session, 1), false, "Alice offline")
  local again = hello(api, "Alice")
  step(server, api)
  local w = again:read()[1]
  eq(w.t, "welcome", "Alice reconnects during the night"); eq(w.playerId, 1)
  local held = hello(api, "Bob")
  step(server, api)
  eq(held:read()[1].t, "queue")
  held.incoming = held.incoming .. frame(Messages.ePose(
    Messages.env(2, 1, 7, 1, 1, 0),
    { x = 0, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 0 }
  ))
  step(server, api)
  local reply = held:read()[1]
  eq(reply.t, "error"); eq(reply.reason, "queued: no seat yet")
  local twin = hello(api, "Bob")
  step(server, api, 2)
  local r = twin:read()[1]
  eq(r.t, "error"); eq(r.reason, "name already queued")
  eq(held.closed, nil, "the first hold stays")
end)

test("S: no world yet -> held as loading, seated as soon as the facts allow", function()
  local facts = { loading = true }
  local server, api = authority(facts)
  local conn = hello(api, "Early")
  step(server, api)
  local q = conn:read()[1]
  eq(q.t, "queue"); eq(q.reason, "loading")
  facts.loading, facts.fresh = nil, true
  step(server, api)
  eq(conn:read()[1].t, "welcome")
  assert(joinLine(server, api):match("Early:queued:loading,Early:fresh%-world:1"), joinLine(server, api))
end)

-- ------------------------------------------------------------------ facts ----

test("G: Game:JoinFacts reads the crossroads map, the brand-new world, an H2T restore, no world yet", function()
  local _, _, game, g = authority(nil)
  local f = game:JoinFacts("X")
  eq(f.loading, true, "no GameState yet")
  g.GameState = {}
  game.h2tRestoreChecked = true -- the restore was decided (none)
  game.map = "F_Combat01"
  f = game:JoinFacts("X")
  eq(f.hub, false); eq(f.fresh, true, "never restored, nothing imported, never saved"); eq(f.known, false)
  game.h2tSaveCount = 1
  eq(game:JoinFacts("X").fresh, false, "after this authority's first save")
  game.h2tSaveCount = 0
  game.h2tRestore = { result = "restored" }
  eq(game:JoinFacts("X").fresh, false, "a restored world is not brand-new")
  game.map = "Hub_PreRun"
  eq(game:JoinFacts("X").hub, true, "the crossroads (pre-run)")
  game.map = "Hub_Main"
  eq(game:JoinFacts("X").hub, true, "the crossroads")
end)

-- ------------------------------------------------------- closure (D088) ----

test("L: the window's closure parts are assembled, adopted in the step, acknowledged", function()
  local server, api, game = authority({ fresh = true })
  local got
  function game:AdoptClosure(seat, text) got = { seat = seat, text = text }; return { applied = 3, refused = 0, dropped = 2 } end
  local conn = hello(api, "Bob")
  step(server, api)
  eq(conn:read()[1].t, "welcome")
  conn.incoming = conn.incoming .. frame(Messages.closurePart(5, 1, 2, "abc")) .. frame(Messages.closurePart(5, 2, 2, "def"))
  step(server, api, 2)
  eq(got and got.text, "abcdef", "the whole closure"); eq(got.seat, 1, "the seat's own")
  local ack
  for _, m in ipairs(conn:read()) do if m.t == "closureAck" then ack = m end end
  assert(ack, "closureAck sent")
  eq(ack.id, 5); eq(ack.result, "adopted"); eq(ack.applied, 3); eq(ack.dropped, 2)
  eq(Messages.validClosureAck(ack), true)
  eq(Messages.validClosurePart({ t = "closure", id = 1, i = 3, n = 2, s = "x" }), false, "part beyond its count")
end)

test("L: leave sends the seat's closure to its window only, then the connection ends and the seat goes offline", function()
  local server, api, game = authority({ fresh = true })
  function game:ClosureParts(seat) return 9, { "seat" .. seat .. "-a", "b" } end
  local bob = hello(api, "Bob")
  step(server, api)
  local amy = hello(api, "Amy")
  step(server, api)
  bob:read(); amy:read()
  bob.incoming = bob.incoming .. frame(Messages.leave())
  step(server, api, 3)
  local parts = {}
  for _, m in ipairs(bob:read()) do if m.t == "closure" then parts[#parts + 1] = m end end
  eq(#parts, 2, "two parts"); eq(parts[1].s .. parts[2].s, "seat1-ab", "Bob's closure"); eq(parts[1].n, 2)
  for _, m in ipairs(amy:read()) do assert(m.t ~= "closure", "Amy gets no closure") end
  eq(bob.closed, true, "connection ended")
  eq(Session.online(server.session, 1), false, "Bob offline")
  eq(Session.online(server.session, 2), true, "Amy stays")
end)

-- ----------------------------------------------------------------- client ----

test("C: the client assembles the leave closure and keeps the closure receipt", function()
  local client = setmetatable({ view = {}, playerId = 2, maxPlayers = 4 }, Connection)
  eq(client:accept(Messages.closurePart(4, 1, 2, "ab")), true)
  eq(client.closureText, nil, "not yet whole")
  eq(client:accept(Messages.closurePart(4, 2, 2, "cd")), true)
  eq(client.closureText, "abcd", "whole")
  eq(client:accept(Messages.closureAck(3, "adopted", 1, 0, 0)), true)
  eq(client.closureAck.result, "adopted")
  eq(client:accept({ t = "closureAck", id = 3, result = "maybe", applied = 0, refused = 0, dropped = 0 }), false, "invalid receipt")
end)

test("C: the client takes the queue message and keeps waiting; the welcome seats it", function()
  local view = { onRoom = nil }
  local client = setmetatable({ view = view }, Connection)
  eq(client:accept(Messages.queue("night")), true, "queue accepted before a seat")
  eq(client.queued, "night")
  eq(client:accept({ t = "queue", reason = "bogus" }), false, "an invalid queue message")
  eq(client:accept(Messages.welcome(3, 4, BinWire.VERSION)), true)
  eq(client.playerId, 3); eq(client.queued, nil, "seated")
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
