-- Tests for the authority's built-in non-blocking HTTP server (D055, src/authority/web.lua).
-- Uses real loopback LuaSocket connections. Run from repo root:
--   luatex --luaonly tests/auth_web.lua

local arg0 = arg and arg[0] or "tests/auth_web.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]auth_web%.lua$")
if not root or root == "" then root = "." end

package.path = root .. "/src/?.lua;" .. root .. "\\src\\?.lua;" .. package.path

import = function(path)
  local name = path:gsub("%.lua$", ""):gsub("[/\\]", ".")
  return require(name)
end

local socket = require("socket")
local Web = import("authority/web.lua")
local Console = import("dev/console.lua")
local Menu = import("hack/menu.lua")
local Session = import("protocol/session.lua")
local Presence = import("protocol/presence.lua")

local failures = 0

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name)
    print(tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function readSource(name)
  local f = assert(io.open(root .. "/src/" .. name, "rb"))
  local s = assert(f:read("*a"))
  f:close()
  return s
end

-- Runs a raw TCP exchange against `web` while stepping it non-blockingly.
local function httpExchange(web, rawRequest, timeoutSec)
  local port = assert(web:port(), "web server is not listening")
  local cli = assert(socket.tcp())
  cli:settimeout(0)
  local ok, err = cli:connect("127.0.0.1", port)
  if not ok and err ~= "timeout" and err ~= "already connected" then
    cli:close()
    error("connect failed: " .. tostring(err))
  end
  local deadline = socket.gettime() + (timeoutSec or 5)
  local sent = 0
  local chunks = {}
  while socket.gettime() < deadline do
    web:step()
    if sent < #rawRequest then
      local chunk = sent > 0 and rawRequest:sub(sent + 1) or rawRequest
      local s, serr, partial = cli:send(chunk)
      local count = s or partial or 0
      sent = sent + count
      if not s and serr ~= "timeout" and serr ~= "wantwrite" then
        -- Wait briefly for connection handshake on Windows non-blocking connect
      end
    end
    local data, rerr, partial = cli:receive(8192)
    local got = data or partial or ""
    if #got > 0 then chunks[#chunks + 1] = got end
    if rerr and rerr ~= "timeout" then break end
    socket.sleep(0.002)
  end
  cli:close()
  local raw = table.concat(chunks)
  local sep = raw:find("\r\n\r\n", 1, true)
  assert(sep, "incomplete HTTP response: " .. raw)
  local head = raw:sub(1, sep - 1)
  local body = raw:sub(sep + 4)
  local statusLine = head:match("^([^\r\n]+)")
  local status = tonumber(statusLine and statusLine:match("^HTTP/1%.[01] (%d+)"))
  local headers = {}
  for line in head:gmatch("\r\n([^\r\n]+)") do
    local k, v = line:match("^([^:]+):%s*(.*)$")
    if k then headers[k:lower()] = v end
  end
  return status, headers, body
end

local function makeFixture(opts)
  opts = opts or {}
  local session = Session.new("serve", 4)
  local s1 = Session.join(session, "Mel", nil, 100)
  Presence.heard(session.slots[s1].presence, 101.5)
  local s2 = Session.join(session, "Nem", nil, 100)
  Session.release(session, s2, "closed", 102)

  local control = Menu.new(session)
  local calls = {}
  local game = {
    session = session,
    map = "F_Combat01",
    roomSync = {
      phase = "waiting", name = "F_Combat01", inst = 7, required = { 1, 2 },
      wait = { 2 }, missing = {}, holds = 2, timedOut = false, reason = nil,
      timeoutSeconds = 30, idleSeconds = 30,
    },
    exitVote = {
      phase = "voting", serial = 4, counts = { started = 4, go = 2 },
      vote = { id = 4, inst = 7, door = 557401, initiator = 1, deadline = 112, votes = { [1] = "confirm" } },
      last = { id = 3, result = "go", reason = "all confirmed", door = 550001, initiator = 1 },
    },
    seatContext = {
      mode = "on", installed = true, representative = "lowest-live",
      frames = 42, maxFrames = 3, n = { switched = 9, leak = 0 },
    },
    enemyScale = {
      locks = { { id = 1, room = "F_Combat01", encounter = "GeneratedF", online = 1, hp = 1.0, damage = 1.0, encounters = 1, units = 4 } },
      prepared = 4, pending = 0, applied = 0, inherited = 0,
    },
    hubLocal = { entries = 3, errors = 0, decided = 1, lastDecided = "ok", parks = 1, unparks = 1 },
    credits = { n = 1, ph = "scroll", spawned = 5 },
    h2tSaveCount = 2,
    h2tSave = { seq = 2, bytes = 2048, map = "F_Combat01", world = "wdeadbeef", players = 2, at = 1700000000 },
    h2tRestore = { result = "restored", from = "cur", seq = 1, map = "Hub_Main", world = "w1234" },
    closureLink = {
      seats = {
        [2] = {
          sent = 1, adopted = 1,
          lastSent = { id = 1, identity = "Nem", bytes = 512, digest = "d1" },
          lastAdopt = { result = "adopted", identity = "Nem", from = "Nem", applied = 3, refused = 0, dropped = 1, digest = "d2" },
        },
      },
    },
    netLines = { "net seat=1 tick=55 conn=1 seq=90 ack=88" },
  }

  function game:NightStatus() return { phase = "active", generation = 2, room = "F_Combat01", roomGeneration = 4, roomId = 7 } end
  function game:ReadHeroes()
    return {
      { id = 40000, playerId = 1, hp = 45, maxHp = 50, x = 120, y = -30, alive = true, heldBoons = { { name = "Zeus", rarity = "Common", stacks = 1 } } },
    }
  end
  function game:RepresentativeSeat() return 1 end
  function game:StockSeat() return 1 end
  function game:InputStatus(seat) return seat == 1 and "native" or "offline" end
  function game:InputApplied(seat) return seat == 1 and 88 or nil end
  function game:SeatIsDown() return false end
  function game:RoomSyncLine() return "roomSync phase=waiting room=F_Combat01 inst=7 wait=2 holds=2" end
  function game:ExitVoteLines() return { "exitVote phase=voting id=4 door=557401 initiator=1" } end
  function game:SeatContext() return self.seatContext end
  function game:SeatContextLines() return { "seatCtx mode=on installed=true rep=1" } end
  function game:EnemyScaleSettings() return { enabled = true, hp = { 1.0, 1.5, 2.0, 2.5 }, damage = { 1.0, 1.0, 1.0, 1.0 } } end
  function game:EnemyScale() return self.enemyScale end
  function game:EnemyScaleLine() return "scale enabled=true online=1 table=hp:1,1.5,2,2.5;damage:1,1,1,1 battle=1" end
  function game:EnemyScaleRows() return { "unit id=901 name=Wretch hp=50 maxHp=50" } end
  function game:HubMode() return "local", "Hub_Main" end
  function game:HubLocalLines() return { "hubLocal mode=local map=Hub_Main entries=3" } end
  function game:StoryLines() return { "credits n=1 ph=scroll spawned=5" } end
  function game:H2TSaveDir() return "C:\\H2T\\save" end
  function game:H2TSaveLine() return "h2tSave saves=2 seq=2 bytes=2048 map=F_Combat01" end
  function game:ClosureLines() return { "closure seat=2 sent=1 adopted=1" } end
  function game:RoomRewards() return {} end
  function game:ScaleCommand(words)
    calls[#calls + 1] = table.concat(words, " ")
    return "OK scale status\n  " .. self:EnemyScaleLine() .. "\n  unit id=901 name=Wretch hp=50 maxHp=50"
  end
  function game:ExitVoteCommand(words)
    calls[#calls + 1] = table.concat(words, " ")
    return "OK exit status\n  " .. self:ExitVoteLines()[1]
  end
  function game:H2TSaveCommand(words)
    calls[#calls + 1] = table.concat(words, " ")
    return "OK h2tsave status\n  " .. self:H2TSaveLine()
  end
  function game:SeatContextCommand(words)
    calls[#calls + 1] = table.concat(words, " ")
    return "OK seatctx status"
  end
  function game:StoryCommand(words)
    calls[#calls + 1] = table.concat(words, " ")
    return "OK story status\n  credits n=1 ph=scroll spawned=5"
  end
  function game:WalletCommand(words)
    calls[#calls + 1] = table.concat(words, " ")
    return "OK wallet seat1 MetaCurrency=100"
  end

  local server = {
    tick = 55,
    peers = {
      { playerId = 1, conn = 1, firstSeq = 1, seq = 90, inputsDropped = 0, stream = { pending = function() return 0 end, peak = 128, replaced = 0, readBytes = 500, sentBytes = 900 } },
    },
    ackConn = { [1] = { seq = 88, conn = 1 } },
  }
  local cfg = {
    role = "serve",
    bindAddress = "127.0.0.1",
    playerPort = 27780,
    webEnabled = true,
    webBind = "127.0.0.1",
    webPort = 0,
    maxPlayers = 4,
    exitVoteSeconds = 12,
    roomSyncTimeout = 30,
    roomSyncIdleSeconds = 30,
    scale = { enabled = true, hp = { 1.0, 1.5, 2.0, 2.5 }, damage = { 1.0, 1.0, 1.0, 1.0 } },
  }
  local reloadInfo = { generation = 3, at = 1700000100, schema = "abcd1234", refused = 0, shotGuard = "armed:patched", rebound = "server,authWeb" }
  local web = Web.listen(socket, {
    game = game, control = control, server = server, config = cfg,
    reloadInfo = reloadInfo, build = { commit = "deadbeef", synced = "2026-12-02T18:00:00Z" },
    clock = opts.clock or function() return 103 end,
    clientTimeout = opts.clientTimeout,
  })
  eq(web.state, "listening", "web must listen")
  return web, game, control, cfg, calls
end

test("JSON encoder and decoder roundtrip escapes, unicode, and arrays", function()
  local doc = {
    str = 'a"b\\c\n\t\r',
    cn = "权威面板",
    arr = Web.array({}),
    nums = { 1, -2.5, 0 },
    nested = { ok = true, off = false },
  }
  local encoded = Web.jsonEncode(doc)
  assert(encoded:find('"arr":[]', 1, true), encoded)
  local decoded, err = Web.jsonDecode(encoded)
  assert(decoded, tostring(err))
  eq(decoded.str, doc.str)
  eq(decoded.cn, doc.cn)
  eq(decoded.nums[2], -2.5)
  eq(decoded.nested.ok, true)
  eq(decoded.nested.off, false)
  local u, uerr = Web.jsonDecode('{"s":"\\u4e2d\\u6587"}')
  assert(u, tostring(uerr))
  eq(u.s, "中文")
  local bad, _ = Web.jsonDecode('{"a":1} trailing')
  eq(bad, nil)
end)

test("GET / returns 200 valid self-contained Chinese HTML without external CDN", function()
  local web = makeFixture()
  local status, headers, body = httpExchange(web, "GET / HTTP/1.1\r\nHost: 127.0.0.1:" .. web:port() .. "\r\n\r\n")
  eq(status, 200)
  assert(headers["content-type"]:find("text/html", 1, true), headers["content-type"])
  assert(body:find("<!doctype html>", 1, true))
  assert(body:find("权威运维面板", 1, true))
  assert(body:find("/api/status", 1, true))
  assert(body:find("/api/cmd", 1, true))
  eq(body:find("https://", 1, true), nil, "no external CDN links")
  eq(body:find("http://", 1, true), nil, "no external http links")
  web:close()
end)

test("GET /api/status returns 200 JSON matching authoritative memory", function()
  local web = makeFixture()
  local status, headers, body = httpExchange(web, "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:" .. web:port() .. "\r\n\r\n")
  eq(status, 200)
  assert(headers["content-type"]:find("application/json", 1, true))
  local data, err = Web.jsonDecode(body)
  assert(data, tostring(err))
  eq(data.role, "serve")
  eq(data.onlineCount, 1)
  eq(data.maxPlayers, 4)
  eq(data.night.phase, "active")
  eq(data.room.name, "F_Combat01")
  eq(data.room.id, 7)
  eq(#data.seats, 2)
  eq(data.seats[1].name, "Mel")
  eq(data.seats[1].presence.state, "online")
  eq(data.seats[1].net.ack, 88)
  eq(data.seats[1].hero.hp, 45)
  eq(data.seats[2].name, "Nem")
  eq(data.seats[2].presence.state, "offline")
  eq(data.roomSync.phase, "waiting")
  eq(data.roomSync.wait[1], 2)
  eq(data.exitVote.phase, "voting")
  eq(data.exitVote.exitVoteSeconds, 12)
  eq(data.exitVote.vote.door, 557401)
  eq(data.exitVote.vote.remainingSeconds, 9)
  eq(data.seatContext.mode, "on")
  eq(data.seatContext.counts.switched, 9)
  eq(data.scale.enabled, true)
  eq(data.scale.hp[2], 1.5)
  eq(data.scale.battle.encounter, "GeneratedF")
  eq(data.hubLocal.mode, "local")
  eq(data.hubLocal.map, "Hub_Main")
  eq(data.story.credits.ph, "scroll")
  eq(data.h2tSave.saves, 2)
  eq(data.h2tSave.last.world, "wdeadbeef")
  eq(data.h2tSave.restore.result, "restored")
  eq(data.closure.seats["2"].adopted, 1)
  eq(data.build.commit, "deadbeef")
  eq(data.build.reloadGeneration, 3)
  eq(data.authWeb.state, "listening")
  eq(data.authWeb.port, web:port())
  web:close()
end)

test("POST /api/cmd shares Console.execute with CLI, mutates state, and blocks test commands", function()
  local web, game, control, cfg, calls = makeFixture()
  local hostHeader = "127.0.0.1:" .. web:port()
  local function postCmd(cmd, extraHeaders)
    local payload = Web.jsonEncode({ cmd = cmd })
    local req = {
      "POST /api/cmd HTTP/1.1",
      "Host: " .. hostHeader,
      "Content-Type: application/json; charset=utf-8",
      "Content-Length: " .. #payload,
    }
    for _, h in ipairs(extraHeaders or {}) do req[#req + 1] = h end
    req[#req + 1] = ""
    req[#req + 1] = payload
    return httpExchange(web, table.concat(req, "\r\n"))
  end

  -- 1. player list matches CLI
  local s1, _, b1 = postCmd("player list", { "Origin: http://" .. hostHeader })
  eq(s1, 200)
  local r1 = assert(Web.jsonDecode(b1))
  eq(r1.ok, true)
  eq(r1.lines[1], Menu.execute(control, game, "player list", cfg))

  -- 2. config query matches CLI
  local s2, _, b2 = postCmd("config exitVoteSeconds")
  eq(s2, 200)
  local r2 = assert(Web.jsonDecode(b2))
  eq(r2.ok, true)
  eq(r2.lines[1], "OK config exitVoteSeconds=12")
  eq(r2.lines[1], Menu.execute(control, game, "config exitVoteSeconds", cfg))

  -- 3. scale status invokes Game:ScaleCommand via Menu.execute
  local s3, _, b3 = postCmd("scale status")
  eq(s3, 200)
  local r3 = assert(Web.jsonDecode(b3))
  eq(r3.ok, true)
  eq(calls[#calls], "scale status")

  -- 4. player add mutates authoritative session and updates status snapshot
  local s4, _, b4 = postCmd("player add Guest3")
  eq(s4, 200)
  local r4 = assert(Web.jsonDecode(b4))
  eq(r4.ok, true)
  eq(r4.lines[1], "OK joined 3 Guest3")
  eq(#r4.status.seats, 3)
  eq(Menu.execute(control, game, "player list", cfg), "OK 1:Mel:up 2:Nem:down 3:Guest3:up")

  -- 5. D029: test package extensions & input are blocked with 403 even when Console.extensions is populated
  Console.extend("enter", function() error("test enter must not run over web") end)
  Console.extend("env", function() error("test env must not run over web") end)
  Console.extend("wallet", function(console, words, handlers)
    if words[2] == "set" then error("test wallet set must not run over web") end
    return handlers.command(words)
  end)
  Console.extend("story", function(console, words, handlers)
    if words[2] ~= "status" then error("test story must not run over web") end
    return handlers.command(words)
  end)

  for _, blocked in ipairs({ "enter F_Test", "env kill-all", "input 1 0 0", "wallet set 1 MetaCurrency 999", "story initiator 1" }) do
    local sb = postCmd(blocked)
    eq(sb, 403, "blocked cmd: " .. blocked)
  end
  -- Release subcommands of story/wallet still work
  local sw, _, bw = postCmd("story status")
  eq(sw, 200)
  eq(assert(Web.jsonDecode(bw)).ok, true)
  local sw2 = postCmd("wallet 1")
  eq(sw2, 200)

  Console.extensions.enter = nil
  Console.extensions.env = nil
  Console.extensions.wallet = nil
  Console.extensions.story = nil
  web:close()
end)

test("CSRF, Content-Type, malformed HTTP, 404, 405, 413, and slow client timeout", function()
  local now = 1000
  local web = makeFixture({ clock = function() return now end, clientTimeout = 2.0 })
  local port = web:port()
  local hostHeader = "127.0.0.1:" .. port
  local body = '{"cmd":"status"}'

  -- Cross-site Origin -> 403
  local sOrigin = httpExchange(web, ("POST /api/cmd HTTP/1.1\r\nHost: %s\r\nOrigin: http://evil.example\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"):format(hostHeader, #body, body))
  eq(sOrigin, 403)

  -- Origin null -> 403
  local sNull = httpExchange(web, ("POST /api/cmd HTTP/1.1\r\nHost: %s\r\nOrigin: null\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"):format(hostHeader, #body, body))
  eq(sNull, 403)

  -- Sec-Fetch-Site: cross-site -> 403
  local sSec = httpExchange(web, ("POST /api/cmd HTTP/1.1\r\nHost: %s\r\nSec-Fetch-Site: cross-site\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"):format(hostHeader, #body, body))
  eq(sSec, 403)

  -- Wrong Content-Type -> 415
  local sCt = httpExchange(web, ("POST /api/cmd HTTP/1.1\r\nHost: %s\r\nContent-Type: text/plain\r\nContent-Length: %d\r\n\r\n%s"):format(hostHeader, #body, body))
  eq(sCt, 415)

  -- Malformed HTTP -> 400
  local sBad = httpExchange(web, "NOT_HTTP\r\n\r\n")
  eq(sBad, 400)

  -- Bad JSON -> 400
  local sBadJson = httpExchange(web, ("POST /api/cmd HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: 4\r\n\r\n{bad"):format(hostHeader))
  eq(sBadJson, 400)

  -- Unknown path -> 404
  local s404 = httpExchange(web, ("GET /unknown HTTP/1.1\r\nHost: %s\r\n\r\n"):format(hostHeader))
  eq(s404, 404)

  -- Disallowed method -> 405
  local s405 = httpExchange(web, ("GET /api/cmd HTTP/1.1\r\nHost: %s\r\n\r\n"):format(hostHeader))
  eq(s405, 405)

  -- Oversize request -> 413
  local big = string.rep("x", 17000)
  local s413 = httpExchange(web, ("POST /api/cmd HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"):format(hostHeader, #big, big))
  eq(s413, 413)

  -- Slow client stalls mid-request, times out cleanly without blocking main loop
  local slow = assert(socket.tcp())
  slow:settimeout(0)
  slow:connect("127.0.0.1", port)
  local sendDeadline = socket.gettime() + 2
  while socket.gettime() < sendDeadline do
    web:step(now)
    local sent = slow:send("GET /api/sta")
    if sent then break end
    socket.sleep(0.002)
  end
  web:step(now + 0.5)
  eq(#web.clients, 1)
  local errsBefore = web.errors
  now = now + 2.5
  web:step(now)
  eq(#web.clients, 0, "slow client disconnected after timeout")
  eq(web.errors, errsBefore + 1)
  slow:close()

  -- Service remains healthy after all error cases
  local sOk = httpExchange(web, ("GET /api/status HTTP/1.1\r\nHost: %s\r\n\r\n"):format(hostHeader))
  eq(sOk, 200)
  web:close()
end)

test("play role never listens; EADDRINUSE degrades safely; close releases port cleanly", function()
  local playWeb = Web.listen(socket, { role = "play", enabled = true, port = 27781 })
  eq(playWeb.state, "disabled")
  eq(playWeb.listener, nil)
  eq(playWeb:port(), nil)

  -- Occupy an ephemeral port first
  local holder = assert(socket.tcp())
  assert(holder:bind("127.0.0.1", 0))
  assert(holder:listen(4))
  local _, busyPort = holder:getsockname()
  busyPort = tonumber(busyPort)

  local errWeb = Web.listen(socket, { role = "serve", enabled = true, bind = "127.0.0.1", port = busyPort })
  eq(errWeb.state, "error")
  eq(errWeb.listener, nil)
  assert(errWeb.lastError ~= nil)
  assert(errWeb:statusLine():find("authWeb state=error", 1, true), errWeb:statusLine())
  holder:close()

  -- Now port is free: bind, close, and immediately rebind same port
  local w1 = Web.listen(socket, { role = "serve", enabled = true, bind = "127.0.0.1", port = busyPort })
  eq(w1.state, "listening")
  eq(w1:port(), busyPort)
  w1:close()
  local w2 = Web.listen(socket, { role = "serve", enabled = true, bind = "127.0.0.1", port = busyPort })
  eq(w2.state, "listening")
  eq(w2:port(), busyPort)
  w2:close()
end)

test("reload lifecycle binds, rebinds without EADDRINUSE, re-ports on config change, and closes on disable", function()
  local files = {}
  local edits = {}
  local cfgBase = assert(io.open(root .. "/src/config.lua", "rb")):read("*a")
  edits["config.lua"] = cfgBase:gsub('role = "play"', 'role = "serve"')
    :gsub("playerPort = 27780", "playerPort = false")
    :gsub("webPort = 27781", "webPort = 0")

  local public = setmetatable({ _PLUGIN = { plugins_mod_folder_path = root .. "/src" } }, { __index = _G })
  public.require = function(name)
    assert(name == "socket")
    return socket
  end
  local ShotGuard = import("hack/shot_guard.lua")
  local sgImage = {}
  for i, byte in ipairs(ShotGuard.PROLOGUE) do sgImage[ShotGuard.TARGET + i - 1] = byte end
  for _, call in ipairs(ShotGuard.CALLERS) do
    local rel = ShotGuard.TARGET - (call + 5) + 0x100000000
    sgImage[call] = 0xe8
    for i = 1, 4 do sgImage[call + i] = rel % 256; rel = math.floor(rel / 256) end
  end
  local Pointer = {}
  Pointer.__index = Pointer
  local function ptrAt(address) return setmetatable({ address = address }, Pointer) end
  function Pointer:add(offset) return ptrAt(self.address + offset) end
  function Pointer:is_null() return false end
  function Pointer:get_byte() return sgImage[self.address] or 0 end
  function Pointer:patch_byte(value)
    local address, original = self.address, sgImage[self.address]
    return { apply = function() sgImage[address] = value end, restore = function() sgImage[address] = original end }
  end
  local frames, info, warnings = {}, {}, {}
  local game = { RoomData = {}, OnAnyLoad = function() end }
  local private = setmetatable({ public = public }, { __index = public })
  public.rom = {
    game = game,
    paths = { Content = function() return "mock-content" end },
    gui = { add_always_draw_imgui = function(fn) frames[#frames + 1] = fn end, add_imgui = function() end },
    on_import = { pre = function() end, post = function() end },
    mods = { ["LuaENVY-ENVY"] = { auto = function()
      local fn = debug.getinfo(2, "f").func
      local index = 1
      while debug.getupvalue(fn, index) ~= "_ENV" do index = index + 1 end
      debug.upvaluejoin(fn, index, function() return private end, 1)
    end } },
    log = {
      info = function(line) info[#info + 1] = line end,
      warning = function(line) warnings[#warnings + 1] = line end,
      error = error,
    },
    memory = { get_module_base_address = function() return ptrAt(0) end },
  }
  public.io = {
    open = function(path, mode)
      if path:find("status.txt", 1, true) then
        if mode == "wb" then files[path] = "" end
        return {
          read = function() return files[path] end,
          write = function(_, chunk) files[path] = (files[path] or "") .. chunk; return true end,
          close = function() return true end,
        }
      end
      return io.open(path, mode)
    end,
  }
  public.os = {
    getenv = function() return "mock-home" end,
    clock = os.clock,
    time = os.time,
    rename = function() return nil end,
    remove = function() end,
  }
  private.import = function(path, env)
    local src = edits[path] or readSource(path)
    return assert(load(src, "@" .. path, "t", env or private))()
  end
  private.import_as_fallback = function(fallback)
    getmetatable(private).__index = function(_, key)
      local v = fallback[key]
      if v ~= nil then return v end
      return public[key]
    end
  end
  private._G = private

  local function reload()
    frames = {}
    assert(loadfile(root .. "/src/main.lua", "t", public))()
  end

  reload()
  eq(#warnings, 0, table.concat(warnings, " | "))
  local statusPath = "mock-home\\Hades2Together\\status.txt"
  local port1 = assert(table.concat(info, "\n"):match("authWeb listening http://127%.0%.0%.1:(%d+)/"))
  port1 = tonumber(port1)
  assert(files[statusPath]:find("authWeb state=listening bind=127.0.0.1 port=" .. port1, 1, true), files[statusPath])

  -- Hot reload with same webPort: keeps live listener, rebinds authWeb cleanly
  reload()
  eq(#warnings, 0, table.concat(warnings, " | "))
  assert(info[#info]:find("rebound=authWeb", 1, true), info[#info])

  -- Poll once and verify HTTP responds via frame()
  local cli = assert(socket.tcp())
  cli:settimeout(0)
  cli:connect("127.0.0.1", port1)
  local sent = false
  local buf = ""
  local deadline = socket.gettime() + 5
  while socket.gettime() < deadline do
    for _, f in ipairs(frames) do f() end
    if not sent then
      local s = cli:send("GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:" .. port1 .. "\r\n\r\n")
      if s then sent = true end
    end
    local d, err, p = cli:receive(8192)
    buf = buf .. (d or p or "")
    if err == "closed" then break end
    socket.sleep(0.002)
  end
  cli:close()
  assert(buf:find("HTTP/1.1 200 OK", 1, true), buf)

  -- Find another free port, hot reload config to switch port, and verify old port is released
  local probeSock = assert(socket.tcp())
  assert(probeSock:bind("127.0.0.1", 0))
  local _, port2 = probeSock:getsockname()
  port2 = tonumber(port2)
  probeSock:close()

  edits["config.lua"] = cfgBase:gsub('role = "play"', 'role = "serve"')
    :gsub("playerPort = 27780", "playerPort = false")
    :gsub("webPort = 27781", "webPort = " .. port2)
  reload()
  eq(#warnings, 0, table.concat(warnings, " | "))
  for _, f in ipairs(frames) do f() end
  assert(files[statusPath]:find("authWeb state=listening bind=127.0.0.1 port=" .. port2, 1, true), files[statusPath])

  -- Old port1 must now be completely released and re-bindable
  local checkOld = assert(socket.tcp())
  assert(checkOld:bind("127.0.0.1", port1))
  checkOld:close()

  -- Hot reload with webEnabled = false: cleanly closes listener
  edits["config.lua"] = cfgBase:gsub('role = "play"', 'role = "serve"')
    :gsub("playerPort = 27780", "playerPort = false")
    :gsub("webEnabled = true", "webEnabled = false")
  reload()
  for _, f in ipairs(frames) do f() end
  assert(files[statusPath]:find("authWeb state=disabled", 1, true), files[statusPath])
  local checkNew = assert(socket.tcp())
  assert(checkNew:bind("127.0.0.1", port2))
  checkNew:close()
end)

test("D122 NetTraffic (per-seat & category KB/s, 1s peak, cumulative bytes) and RingLog (O(1) 512-cap, bounded file, GET /api/logs)", function()
  local NetTraffic = import("authority/net_traffic.lua")
  local RingLog = import("authority/ring_log.lua")

  -- 1. NetTraffic classification, per-seat/category rates, 1s peak, and status.txt formatting.
  local tr = NetTraffic.new()
  eq(NetTraffic.classify("snap2"), "snap2")
  eq(NetTraffic.classify("ev2"), "ev2")
  eq(NetTraffic.classify("hubChunk"), "hubStream")
  eq(NetTraffic.classify("hubCommit"), "hubStream")
  eq(NetTraffic.classify("welcome"), "other")

  NetTraffic.record(tr, 1, "snap2", 4096, 100.0)
  NetTraffic.record(tr, 1, "ev2", 1024, 100.2)
  NetTraffic.record(tr, 2, "hubChunk", 16384, 100.4)
  NetTraffic.record(tr, 2, "welcome", 512, 100.5)
  local snap = NetTraffic.snapshot(tr, 100.5)
  eq(snap.total.bytes, 4096 + 1024 + 16384 + 512)
  eq(snap.byKind.snap2.bytes, 4096)
  eq(snap.byKind.ev2.bytes, 1024)
  eq(snap.byKind.hubStream.bytes, 16384)
  eq(snap.byKind.other.bytes, 512)
  eq(snap.seats["1"].total.bytes, 5120)
  eq(snap.seats["2"].total.bytes, 16896)
  assert(snap.total.peakKbps >= 21.0, "1s peak >= 21 KB/s: " .. tostring(snap.total.peakKbps))

  -- Idle after >=2s decays real-time kbps to 0 while preserving peakKbps and cumulative bytes.
  local idleSnap = NetTraffic.snapshot(tr, 103.0)
  eq(idleSnap.total.kbps, 0)
  assert(idleSnap.total.peakKbps >= 21.0)
  eq(idleSnap.total.bytes, 22016)

  local tlines = NetTraffic.lines(tr, 100.5)
  eq(#tlines, 3, "global + 2 seat lines")
  assert(tlines[1]:match("^netTraffic totalKBps=[%d%.]+ peakKBps=[%d%.]+ totalBytes=22016 snap2="), tlines[1])
  assert(tlines[2]:match("^netTrafficSeat seat=1 "), tlines[2])
  assert(tlines[3]:match("^netTrafficSeat seat=2 "), tlines[3])

  -- 2. RingLog fixed capacity O(1) overwrite, chronological query, filters, and bounded snapshot overwrite.
  local tmpLog = (os.getenv("AGENT_SERVER_TMP") or os.getenv("TEMP") or ".") .. "\\test-authority-ring.log"
  local rl = RingLog.new(16, tmpLog)
  for i = 1, 25 do
    RingLog.push(rl, i % 5 == 0 and "warn" or "info", i % 2 == 0 and "server" or "hubStream", "entry #" .. i, 200 + i * 0.1)
  end
  eq(rl.cap, 16)
  eq(rl.count, 16, "never exceeds capacity")
  eq(rl.seq, 25)
  eq(rl.dropped, 9, "25 - 16 = 9 dropped")

  local all = RingLog.query(rl)
  eq(#all, 16)
  eq(all[1].seq, 10, "oldest surviving seq is 10")
  eq(all[16].seq, 25, "newest seq is 25")

  local warns = RingLog.query(rl, { level = "warn", sinceSeq = 12, limit = 2 })
  eq(#warns, 2)
  eq(warns[1].seq, 20)
  eq(warns[2].seq, 25)

  local flushed, countWritten = RingLog.flush(rl, nil, true, 210)
  eq(flushed, true)
  eq(countWritten, 16)
  -- Flushing again with more entries OVERWRITES (never appends -> still <= 16 lines!).
  RingLog.push(rl, "error", "network", "burst", 211)
  local flushed2, countWritten2 = RingLog.flush(rl, nil, true, 212)
  eq(flushed2, true)
  eq(countWritten2, 16)
  local f = assert(io.open(tmpLog, "rb"))
  local content = f:read("*a")
  f:close()
  os.remove(tmpLog)
  local lineCount = 0
  for _ in content:gmatch("[^\n]+") do lineCount = lineCount + 1 end
  eq(lineCount, 16, "authority-ring.log strictly bounded to cap lines")

  -- 3. HTTP /api/status exposes netTraffic & ringLog, and GET /api/logs serves filtered JSON (POST -> 405).
  local web = makeFixture({ clock = function() return 100.5 end })
  web.ringLog = rl
  web.server.traffic = tr
  local hostHeader = "127.0.0.1:" .. web:port()

  local sSt, _, bSt = httpExchange(web, ("GET /api/status HTTP/1.1\r\nHost: %s\r\n\r\n"):format(hostHeader))
  eq(sSt, 200)
  local stObj = assert(Web.jsonDecode(bSt))
  assert(type(stObj.netTraffic) == "table" and stObj.netTraffic.total.bytes == 22016, "netTraffic in /api/status")
  assert(type(stObj.ringLog) == "table" and stObj.ringLog.capacity == 16 and stObj.ringLog.seq == 26, "ringLog in /api/status")

  local sLg, _, bLg = httpExchange(web, ("GET /api/logs?limit=3&level=error HTTP/1.1\r\nHost: %s\r\n\r\n"):format(hostHeader))
  eq(sLg, 200)
  local lgObj = assert(Web.jsonDecode(bLg))
  eq(lgObj.ok, true)
  eq(lgObj.capacity, 16)
  eq(#lgObj.entries, 1)
  eq(lgObj.entries[1].src, "network")
  eq(lgObj.entries[1].level, "error")

  local s405 = httpExchange(web, ("POST /api/logs HTTP/1.1\r\nHost: %s\r\nContent-Length: 0\r\n\r\n"):format(hostHeader))
  eq(s405, 405, "POST /api/logs returns 405")
  web:close()
end)

if failures > 0 then
  print(failures .. " failed")
  os.exit(1)
end

print("all passed")
