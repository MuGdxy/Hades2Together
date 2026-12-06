-- tests/d137_w5/run_w5_lane1_client_tests.lua
-- H2T v0.2.0 Wave-5B Lane 1 Wire/Codec Integrity & Client Sync Regression Suite.
-- Closes Round-2 defects:
--   T1 (Astra Major #5): room metadata arriving before new-room snap2 must NEVER
--      anchor the predictor to old-room coordinates; Predictor:reconcileTeleport
--      enforces strict lexicographical (seatGen, roomInst, tpEpoch) ordering.
--   T2 (Astra Major #6A): Lane 1 snapshots preserve `own` (`ownBoon`) across both
--      direct Client:accept and full SteamTransport/Tcp wire paths, and cleanly
--      clear `view.ownBoon` to nil on explicit Lane 0 clear.
--   T3 (Opus Major N-3 + Astra Major #6B): Lane 1 carries dynamic entity fields
--      `act` (charge -> fire -> nil clear), `hitT`, `st` (intact -> broken),
--      `vis`, `sc` over both SteamTransport and Tcp strictly within <= 1150 B.
--   T4 (Opus Major N-4): BinWire.seedBaseline enables compact Lane 1 deltas after
--      Lane 0 sync (with exact despawn removal), AND truncated recovery keyframes
--      preserve full same-room roster (N=40/80/120 zero dropped entities, <= 1150 B)
--      without cross-room leakage.
--   T5 (Astra Blocker #2 client side): Play:onLocalHurt & Guest.frame extract
--      canonical u32 projKey (`spec.projKey -> ent.pid -> ent.id -> :p(%d+)$`),
--      NEVER forging local client puppet ObjectId, returning nil on unresolved
--      projectiles while keeping melee E_HURT functional.

local t0 = os.clock()

local scriptPath = debug and debug.getinfo and debug.getinfo(1, "S").source:gsub("^@", "") or ""
local repoRoot = scriptPath:gsub("[/\\]tests[/\\]d137_w5[/\\]run_w5_lane1_client_tests%.lua$", "")
if repoRoot == "" or repoRoot == scriptPath then
  repoRoot = "."
end
package.path = repoRoot .. "/?.lua;" .. repoRoot .. "/?/init.lua;" .. package.path

local function makeModEnv(romGame)
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = repoRoot .. "/src" },
    config = {},
    rom = {
      log = { info = function() end, warning = function() end },
      data = {},
      game = romGame or {},
    },
  }, { __index = _G })
  env._G = env
  local mods = {}
  function env.import(path)
    if not mods[path] then
      mods[path] = assert(loadfile(repoRoot .. "/src/" .. path, "t", env))()
    end
    return mods[path]
  end
  return env
end

local passed, failed = 0, 0
local failures = {}

local function assertTrue(cond, msg)
  if not cond then
    error("ASSERTION FAILED: " .. tostring(msg), 2)
  end
end

local function assertEq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("ASSERTION FAILED (%s): expected %s, got %s",
      tostring(msg), tostring(expected), tostring(actual)), 2)
  end
end

local function assertNear(actual, expected, eps, msg)
  eps = eps or 1e-3
  if type(actual) ~= "number" or math.abs(actual - expected) > eps then
    error(string.format("ASSERTION FAILED (%s): expected %.4f +- %.4f, got %s",
      tostring(msg), expected, eps, tostring(actual)), 2)
  end
end

local function runTest(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    io.write(("[PASS] %s\n"):format(name))
  else
    failed = failed + 1
    failures[#failures + 1] = { name = name, err = tostring(err) }
    io.write(("[FAIL] %s:\n%s\n"):format(name, tostring(err)))
  end
end

local function frame4(raw)
  local n = #raw
  return string.char(
    math.floor(n / 16777216),
    math.floor(n / 65536) % 256,
    math.floor(n / 256) % 256,
    n % 256
  ) .. raw
end

-- In-memory non-blocking socket pair for real Tcp.wrap() testing.
local function makeMemTcpPair()
  local bufAtoB, bufBtoA = "", ""
  local function makeEnd(getIn, setIn, appendOut)
    return {
      settimeout = function() return 1 end,
      setoption = function() return 1 end,
      getpeername = function() return "127.0.0.1", 27015 end,
      send = function(_, data, i, j)
        local slice = data:sub(i or 1, j or #data)
        appendOut(slice)
        return (i or 1) + #slice - 1
      end,
      receive = function(_, n)
        local buf = getIn()
        if #buf == 0 then return nil, "timeout", "" end
        if #buf >= n then
          setIn(buf:sub(n + 1))
          return buf:sub(1, n), nil, nil
        end
        setIn("")
        return nil, "timeout", buf
      end,
      close = function() return true end,
    }
  end
  local sockA = makeEnd(
    function() return bufBtoA end,
    function(v) bufBtoA = v end,
    function(s) bufAtoB = bufAtoB .. s end
  )
  local sockB = makeEnd(
    function() return bufAtoB end,
    function(v) bufAtoB = v end,
    function(s) bufBtoA = bufBtoA .. s end
  )
  return sockA, sockB
end

-- Helper to construct a real SteamTransport server->client pair capturing framed sizes.
local function makeSteamWirePair(env)
  local ST = env.import("net/steam_transport.lua")
  local inbox = {}
  local sentFrames = {}
  local srvApi = {
    available = function() return true end,
    configure_lanes = function() return ST.EResultOK end,
    send_lane = function(_, bytes, lane, unrel)
      sentFrames[#sentFrames + 1] = { bytes = bytes, lane = lane, unrel = unrel }
      inbox[#inbox + 1] = { payload = bytes, lane = lane }
      return ST.EResultOK
    end,
    recv_messages = function() return {} end,
    close_connection = function() return true end,
  }
  local cliApi = {
    available = function() return true end,
    configure_lanes = function() return ST.EResultOK end,
    send_lane = function() return ST.EResultOK end,
    recv_messages = function()
      local m = inbox
      inbox = {}
      return m
    end,
    close_connection = function() return true end,
  }
  local srv = assert(ST.attach(srvApi, 11, os.clock))
  local cli = assert(ST.attach(cliApi, 12, os.clock))
  return srv, cli, sentFrames
end

local function makeTcpWirePair(env)
  local Tcp = env.import("net/tcp.lua")
  local sockSrv, sockCli = makeMemTcpPair()
  local srv = assert(Tcp.attach(sockSrv, os.clock))
  local cli = assert(Tcp.attach(sockCli, os.clock))
  return srv, cli
end

local function makeSnap(Messages, tick, roomInst, roomName, heroSeat, hx, hy, extraEnts)
  local ents = {
    { k = roomInst .. ":1", id = 40000 + heroSeat, c = "hero", n = "_PlayerUnit", s = heroSeat, x = hx, y = hy, a = 0, hp = 90, mhp = 100, al = true },
  }
  for _, e in ipairs(extraEnts or {}) do
    ents[#ents + 1] = e
  end
  return Messages.snap2(
    tick,
    10.0 + tick / 30,
    { name = roomName, inst = roomInst, exits = false, combat = true, flipped = false, encounterName = "GeneratedF", encounterSpawns = { "Screamer" } },
    { 0, 0 },
    ents,
    { { hp = 90, mhp = 100, mp = 50, mmp = 100 }, { hp = 90, mhp = 100, mp = 50, mmp = 100 } },
    { "Host", "Guest" }
  )
end

-- ============================================================================
-- T1. Astra Major #5: Room Meta Before New-Room Snap2 + Stale Rebound Guards
-- ============================================================================
runTest("T1_AstraMajor5_RoomMetaFirst_Anchor_And_Lexicographical_Rebound_Rejection", function()
  local env = makeModEnv()
  local Play = env.import("client/play.lua")
  local Connection = env.import("client/connection.lua")
  local Messages = env.import("protocol/messages.lua")
  local Codec = env.import("protocol/codec.lua")
  local BinWire = env.import("protocol/bin_wire.lua")
  local ST = env.import("net/steam_transport.lua")

  local now = 10.0
  local inbox = {}
  local steamApi = {
    available = function() return true end,
    connect_p2p = function() return 701 end,
    configure_lanes = function() return ST.EResultOK end,
    poll_connections = function() return { { conn = 701, state = ST.STATE_CONNECTED } } end,
    recv_messages = function() local m = inbox; inbox = {}; return m end,
    send_lane = function() return ST.EResultOK end,
    close_connection = function() return true end,
  }
  local play = Play.new({ gettime = function() return now end }, { playerName = "Guest1", serverAddress = "127.0.0.1", playerPort = 27015 })
  local client = assert(Connection.connectSteam(steamApi, "76561198000000001", 0, "Guest1", play.view, 5, function() return now end))
  play.client = client
  play.seat = 1

  -- Step A: deliver welcome(gen=1) + room 3 BinWire TAG_SNAP with hero at (10, 20)
  local binEnc = BinWire.newEncoder()
  inbox[#inbox + 1] = { payload = frame4(Codec.encode(Messages.welcome(1, 2, BinWire.VERSION, 1))), lane = 0 }
  inbox[#inbox + 1] = { payload = frame4(BinWire.encodeSnap(binEnc, makeSnap(Messages, 10, 3, "F_Combat01", 1, 10, 20))), lane = 0 }
  local initItems, initErr = client:poll()
  assertEq(initErr, nil, "step A: poll welcome + room 3 snap2 ok")
  play.seat = client.playerId
  play:syncPredictorContext(nil, initItems)
  assertEq(play.predictor.roomInst, 3, "step A: predictor roomInst=3")
  assertEq(play.predictor.x, 10, "step A: predictor anchored at x=10")
  assertEq(play.predictor.y, 20, "step A: predictor anchored at y=20")

  -- Step B: deliver room 4 standalone metadata BEFORE room 4 snap2 arrives!
  local room4Meta = Messages.room("F_Combat02", 4, true, "GeneratedF", { "Screamer" }, { exits = false, combat = true })
  inbox[#inbox + 1] = { payload = frame4(Codec.encode(room4Meta)), lane = 0 }
  play:pollIncoming()
  assertEq(play.predictor.roomInst, 4, "step B: predictor advanced to roomInst=4 on room meta")
  assertTrue(play._anchoredRoomInst ~= 4, "step B: MUST NOT mark room 4 anchored using room 3 snap2!")

  -- Step C: now deliver room 4 BinWire TAG_SNAP with hero at (900, 800)
  inbox[#inbox + 1] = { payload = frame4(BinWire.encodeSnap(binEnc, makeSnap(Messages, 20, 4, "F_Combat02", 1, 900, 800))), lane = 0 }
  play:pollIncoming()
  assertEq(play.predictor.roomInst, 4, "step C: predictor roomInst=4")
  assertEq(play.predictor.x, 900, "step C: predictor accurately anchored at room 4 x=900 (not stale 10!)")
  assertEq(play.predictor.y, 800, "step C: predictor accurately anchored at room 4 y=800 (not stale 20!)")
  assertEq(play._anchoredRoomInst, 4, "step C: room 4 now legitimately anchored")

  -- Step D: same-generation OLD-room rebound (gen=1, roomInst=3, tpEpoch=99, x=10, y=20) MUST be rejected!
  local staleRoomRebound = Messages.ePose(
    Messages.env(1, 1, 3, 99, 15, now),
    { x = 10, y = 20, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 10 }
  )
  assertEq(play.predictor:reconcileTeleport(staleRoomRebound, 99), false, "direct reconcileTeleport rejects same-gen old-room rebound")
  assertEq(play.predictor.roomInst, 4, "roomInst NEVER reverted to 3")
  assertEq(play.predictor.x, 900, "x untouched after rejected old-room rebound")
  assertEq(play.predictor.y, 800, "y untouched after rejected old-room rebound")

  -- Also test via wire delivery (Client:accept + Play:pollIncoming)
  inbox[#inbox + 1] = { payload = frame4(Codec.encode(staleRoomRebound)), lane = 0 }
  play:pollIncoming()
  assertEq(client.transport.closed, nil, "stale old-room rebound does not close connection")
  assertEq(play.predictor.roomInst, 4, "wire old-room rebound rejected, roomInst stays 4")
  assertEq(play.predictor.x, 900, "wire old-room rebound rejected, x stays 900")
  assertEq(play.predictor.y, 800, "wire old-room rebound rejected, y stays 800")

  -- Step E: same-gen, same-room advancing tpEpoch=3 accepted; duplicate/lower tpEpoch=3 or 2 rejected!
  local validRebound = Messages.ePose(
    Messages.env(1, 1, 4, 3, 21, now),
    { x = 920, y = 810, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 45, mode = "idle", ackSnapTick = 20 }
  )
  assertEq(play.predictor:reconcileTeleport(validRebound, 3), true, "advancing tpEpoch=3 in room 4 accepted")
  assertEq(play.predictor.tpEpoch, 3)
  assertEq(play.predictor.x, 920)
  assertEq(play.predictor.y, 810)

  local dupTpRebound = Messages.ePose(
    Messages.env(1, 1, 4, 3, 22, now),
    { x = 111, y = 222, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 20 }
  )
  assertEq(play.predictor:reconcileTeleport(dupTpRebound, 3), false, "same-room duplicate tpEpoch=3 rejected")
  assertEq(play.predictor.x, 920)

  -- Step F: advancing to newer roomInst=5 (even with tpEpoch=0) accepted; then older gen rejected after gen=2!
  local nextRoomRebound = Messages.ePose(
    Messages.env(1, 1, 5, 0, 25, now),
    { x = 500, y = 600, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 20 }
  )
  assertEq(play.predictor:reconcileTeleport(nextRoomRebound, 0), true, "newer roomInst=5 rebound accepted")
  assertEq(play.predictor.roomInst, 5)
  assertEq(play.predictor.tpEpoch, 0)
  assertEq(play.predictor.x, 500)

  local nextGenRebound = Messages.ePose(
    Messages.env(1, 2, 1, 0, 30, now),
    { x = 333, y = 444, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 20 }
  )
  assertEq(play.predictor:reconcileTeleport(nextGenRebound, 0), true, "newer seatGen=2 rebound accepted")
  assertEq(play.predictor.seatGen, 2)
  assertEq(play.predictor.roomInst, 1)

  local oldGenRebound = Messages.ePose(
    Messages.env(1, 1, 99, 99, 31, now),
    { x = 1, y = 2, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 20 }
  )
  assertEq(play.predictor:reconcileTeleport(oldGenRebound, 99), false, "older seatGen=1 rebound rejected even with higher room/tp")
  assertEq(play.predictor.seatGen, 2)
  assertEq(play.predictor.x, 333)
end)

-- ============================================================================
-- T2. Astra Major #6A: Lane 1 Preserves own/ownBoon + Explicit Lane 0 Clear
-- ============================================================================
runTest("T2_AstraMajor6A_OwnBoon_Preserved_Across_Lane1_And_Cleared_On_Lane0", function()
  local env = makeModEnv()
  local Connection = env.import("client/connection.lua")
  local View = env.import("client/view.lua")
  local Messages = env.import("protocol/messages.lua")
  local BinWire = env.import("protocol/bin_wire.lua")
  local NetBudget = env.import("protocol/net_budget.lua")
  local ST = env.import("net/steam_transport.lua")

  local boonOffer = {
    op = "3/1/1",
    loot = "ZeusUpgrade",
    opts = { { n = "ZeusWeaponBoon", r = "Rare", l = 1 } },
  }

  -- 2a. Exact Astra repro via direct Client:accept
  do
    local now = 1.0
    local view = View.new()
    local cli = setmetatable({
      transport = { closed = nil, send = function() return true end, flush = function() end },
      socket = { gettime = function() return now end },
      playerId = 1,
      maxPlayers = 2,
      seq = 0,
      tick = 0,
      ackedSnapTick = 0,
      seatGeneration = 1,
      snapResyncSent = 0,
      view = view,
      sent = { allowed = {}, refused = {} },
    }, Connection)

    local kfWithBoon = makeSnap(Messages, 100, 3, "F_Combat01", 1, 100, 200)
    kfWithBoon.own = { s = 1, v = 1, boon = boonOffer }
    kfWithBoon._binWire = true
    assertEq(cli:accept(kfWithBoon), true, "2a: keyframe with own.boon accepted")
    assertTrue(view.ownBoon ~= nil and view.ownBoon.op == "3/1/1", "2a: view.ownBoon.op == '3/1/1'")

    local lane1NoOwn = {
      t = "snap2", v = 2, tick = 101, time = 10.0 + 101 / 30,
      room = kfWithBoon.room,
      ack = { 0, 0 },
      ents = kfWithBoon.ents,
      hud = kfWithBoon.hud,
      names = kfWithBoon.names,
      own = nil,
      _lane1 = true,
      _lane1Meta = { roomInst = 3, isKeyframe = false, baselineTick = 100, truncated = false },
    }
    assertEq(cli:accept(lane1NoOwn), true, "2a: Lane 1 snap accepted")
    assertTrue(view.ownBoon ~= nil and view.ownBoon.op == "3/1/1", "2a: view.ownBoon.op preserved as '3/1/1' across Lane 1")

    -- Explicit clear via Lane 0 sync frame with own = nil
    local kfCleared = makeSnap(Messages, 102, 3, "F_Combat01", 1, 100, 200)
    kfCleared.own = nil
    kfCleared._binWire = true
    assertEq(cli:accept(kfCleared), true, "2a: Lane 0 sync with own=nil accepted")
    assertEq(view.ownBoon, nil, "2a: view.ownBoon cleanly cleared to nil")

    -- Subsequent Lane 1 snap must keep ownBoon == nil
    local lane1AfterClear = {
      t = "snap2", v = 2, tick = 103, time = 10.0 + 103 / 30,
      room = kfCleared.room, ack = { 0, 0 }, ents = kfCleared.ents, hud = kfCleared.hud, names = kfCleared.names,
      own = nil, _lane1 = true, _lane1Meta = { roomInst = 3 },
    }
    assertEq(cli:accept(lane1AfterClear), true, "2a: Lane 1 after clear accepted")
    assertEq(view.ownBoon, nil, "2a: view.ownBoon remains nil after clear")
  end

  -- 2b. Full wire round-trip over BOTH SteamTransport AND Tcp
  for _, mode in ipairs({ "steam", "tcp" }) do
    local srv, cliStream
    if mode == "steam" then srv, cliStream = makeSteamWirePair(env) else srv, cliStream = makeTcpWirePair(env) end
    local enc = BinWire.newEncoder()
    local l1Codec = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)

    local s100 = makeSnap(Messages, 100, 3, "F_Combat01", 1, 100, 200)
    local kf100 = BinWire.appendOwn(BinWire.encodeSnap(enc, s100), { s = 1, v = 1, boon = boonOffer })
    BinWire.seedBaseline(l1Codec, 100, { entities = s100.ents, time = s100.time, roomInst = 3 })
    assert(srv:sendEncoded("snap2_sync", kf100, 100, { lane = NetBudget.LANE_EVENT }))
    srv:flush()

    local s101 = makeSnap(Messages, 101, 3, "F_Combat01", 1, 115, 200)
    local pkt101 = BinWire.encodeDelta(l1Codec, 101, { entities = s101.ents, time = s101.time, roomInst = 3 }, 100)
    assert(srv:sendEncoded("lane1_snap", pkt101, 101, { lane = NetBudget.LANE_SNAPSHOT }))
    srv:flush()

    local s102 = makeSnap(Messages, 102, 3, "F_Combat01", 1, 120, 200)
    local kf102Clear = BinWire.appendOwn(BinWire.encodeSnap(enc, s102, true), { s = 1, v = 1 }) -- boon cleared!
    BinWire.seedBaseline(l1Codec, 102, { entities = s102.ents, time = s102.time, roomInst = 3 })
    assert(srv:sendEncoded("snap2_sync", kf102Clear, 102, { lane = NetBudget.LANE_EVENT }))
    srv:flush()

    local s103 = makeSnap(Messages, 103, 3, "F_Combat01", 1, 130, 200)
    local pkt103 = BinWire.encodeDelta(l1Codec, 103, { entities = s103.ents, time = s103.time, roomInst = 3 }, 102)
    assert(srv:sendEncoded("lane1_snap", pkt103, 103, { lane = NetBudget.LANE_SNAPSHOT }))
    srv:flush()

    local items = cliStream:drain()
    assertEq(#items, 4, mode .. ": received 4 frames")
    local view = View.new()
    local cli = setmetatable({
      transport = cliStream,
      socket = { gettime = function() return 15.0 end },
      playerId = 1, maxPlayers = 2, seq = 0, tick = 0, ackedSnapTick = 0, seatGeneration = 1, snapResyncSent = 0,
      view = view, sent = { allowed = {}, refused = {} },
    }, Connection)

    assertEq(cli:accept(items[1].msg), true, mode .. ": tick 100 kf accepted")
    assertTrue(view.ownBoon ~= nil and view.ownBoon.op == "3/1/1", mode .. ": tick 100 ownBoon='3/1/1'")
    assertEq(cli:accept(items[2].msg), true, mode .. ": tick 101 Lane 1 accepted")
    assertTrue(view.ownBoon ~= nil and view.ownBoon.op == "3/1/1", mode .. ": tick 101 ownBoon preserved over " .. mode)
    assertEq(cli:accept(items[3].msg), true, mode .. ": tick 102 Lane 0 clear accepted")
    assertEq(view.ownBoon, nil, mode .. ": tick 102 ownBoon cleared to nil")
    assertEq(cli:accept(items[4].msg), true, mode .. ": tick 103 Lane 1 accepted")
    assertEq(view.ownBoon, nil, mode .. ": tick 103 ownBoon remains nil")
  end
end)

-- ============================================================================
-- T3. Opus N-3 + Astra #6B: Lane 1 Real-Time act / hitT / st / vis / sc & Clear
-- ============================================================================
runTest("T3_OpusN3_Lane1_Dynamic_Act_HitT_St_Vis_Sc_Update_And_Clear", function()
  local env = makeModEnv()
  local BinWire = env.import("protocol/bin_wire.lua")
  local Messages = env.import("protocol/messages.lua")
  local NetBudget = env.import("protocol/net_budget.lua")

  local function snapWith(tick, act, hitT, st, vis, sc)
    return makeSnap(Messages, tick, 5, "F_Combat10", 1, 100, 200, {
      { k = "5:7", id = 50007, c = "unit", n = "Screamer", x = 300, y = 300, a = 90, hp = 50, mhp = 50, al = true, act = act, hitT = hitT, vis = vis, sc = sc },
      { k = "5:20", id = 60020, c = "obj", n = "ErebusBreakable01", sub = "breakable", st = st, x = 800, y = 400 },
    })
  end

  local function findByKey(ents, key)
    for _, e in ipairs(ents or {}) do
      if e.k == key then return e end
    end
    return nil
  end

  for _, mode in ipairs({ "steam", "tcp" }) do
    local srv, cliStream, sentFrames
    if mode == "steam" then srv, cliStream, sentFrames = makeSteamWirePair(env) else srv, cliStream = makeTcpWirePair(env) end
    local enc = BinWire.newEncoder()
    local l1Codec = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)

    -- Tick 100: Lane 0 baseline (act=nil, hitT=nil, st="intact", vis=1, sc=1)
    local s100 = snapWith(100, nil, nil, "intact", 1.0, 1.0)
    assert(srv:sendEncoded("snap2_sync", BinWire.encodeSnap(enc, s100), 100, { lane = NetBudget.LANE_EVENT }))
    srv:flush()
    BinWire.seedBaseline(l1Codec, 100, { entities = s100.ents, time = s100.time, roomInst = 5 })

    -- Tick 101: Pure Lane 1 delta -> charge + hitT=101 + st="broken" + vis=0.5 + sc=1.25
    local s101 = snapWith(101, { w = "ScreamerAttack", ph = "charge", t0 = 101 }, 101, "broken", 0.5, 1.25)
    local p101, m101 = BinWire.encodeDelta(l1Codec, 101, { entities = s101.ents, time = s101.time, roomInst = 5 }, 100)
    assertEq(m101.isKeyframe, false, mode .. ": tick 101 encoded as delta against seeded Lane 0 baseline 100")
    assertTrue(#p101 + 4 <= NetBudget.LANE1_MAX_PACKET_BYTES, mode .. ": p101 framed <= 1150 B")
    assert(srv:sendEncoded("lane1_snap", p101, 101, { lane = NetBudget.LANE_SNAPSHOT }))
    srv:flush()

    -- Tick 102: Pure Lane 1 delta -> fire phase transition
    local s102 = snapWith(102, { w = "ScreamerAttack", ph = "fire", t0 = 101 }, 101, "broken", 0.5, 1.25)
    local p102, m102 = BinWire.encodeDelta(l1Codec, 102, { entities = s102.ents, time = s102.time, roomInst = 5 }, 101)
    assertEq(m102.isKeyframe, false, mode .. ": tick 102 delta")
    assertTrue(#p102 + 4 <= NetBudget.LANE1_MAX_PACKET_BYTES, mode .. ": p102 framed <= 1150 B")
    assert(srv:sendEncoded("lane1_snap", p102, 102, { lane = NetBudget.LANE_SNAPSHOT }))
    srv:flush()

    -- Tick 103: Pure Lane 1 delta -> explicit clear of act/hitT/vis/sc back to nil!
    local s103 = snapWith(103, nil, nil, "broken", nil, nil)
    local p103, m103 = BinWire.encodeDelta(l1Codec, 103, { entities = s103.ents, time = s103.time, roomInst = 5 }, 102)
    assertEq(m103.isKeyframe, false, mode .. ": tick 103 delta")
    assertTrue(#p103 + 4 <= NetBudget.LANE1_MAX_PACKET_BYTES, mode .. ": p103 framed <= 1150 B")
    assert(srv:sendEncoded("lane1_snap", p103, 103, { lane = NetBudget.LANE_SNAPSHOT }))
    srv:flush()

    if sentFrames then
      for idx = 2, #sentFrames do
        assertTrue(#sentFrames[idx].bytes <= NetBudget.LANE1_MAX_PACKET_BYTES,
          mode .. ": frame " .. idx .. " wire bytes <= 1150 B (got " .. #sentFrames[idx].bytes .. ")")
      end
    end

    local items = cliStream:drain()
    assertEq(#items, 4, mode .. ": 4 snapshots decoded")

    -- Verify tick 101 (charge + hitT + broken + vis + sc)
    local e101_7 = assert(findByKey(items[2].msg.ents, "5:7"))
    local e101_20 = assert(findByKey(items[2].msg.ents, "5:20"))
    assertTrue(e101_7.act ~= nil and e101_7.act.w == "ScreamerAttack" and e101_7.act.ph == "charge" and e101_7.act.t0 == 101,
      mode .. ": tick 101 act=charge")
    assertEq(e101_7.hitT, 101, mode .. ": tick 101 hitT=101")
    assertNear(e101_7.vis, 0.5, 1e-4, mode .. ": tick 101 vis=0.5")
    assertNear(e101_7.sc, 1.25, 1e-4, mode .. ": tick 101 sc=1.25")
    assertEq(e101_20.st, "broken", mode .. ": tick 101 st=broken")
    assertTrue(Messages.validViewEntity(e101_7), mode .. ": tick 101 5:7 passes validViewEntity")
    assertTrue(Messages.validViewEntity(e101_20), mode .. ": tick 101 5:20 passes validViewEntity")

    -- Verify tick 102 (fire)
    local e102_7 = assert(findByKey(items[3].msg.ents, "5:7"))
    assertTrue(e102_7.act ~= nil and e102_7.act.ph == "fire" and e102_7.act.w == "ScreamerAttack",
      mode .. ": tick 102 act=fire")

    -- Verify tick 103 (act/hitT/vis/sc explicitly cleared to nil; zero stale stickiness!)
    local e103_7 = assert(findByKey(items[4].msg.ents, "5:7"))
    assertEq(e103_7.act, nil, mode .. ": tick 103 act explicitly cleared to nil")
    assertEq(e103_7.hitT, nil, mode .. ": tick 103 hitT explicitly cleared to nil")
    assertEq(e103_7.vis, nil, mode .. ": tick 103 vis explicitly cleared to nil")
    assertEq(e103_7.sc, nil, mode .. ": tick 103 sc explicitly cleared to nil")
    assertTrue(Messages.validViewEntity(e103_7), mode .. ": tick 103 5:7 passes validViewEntity")
  end
end)

-- ============================================================================
-- T4. Opus N-4: seedBaseline Compact Deltas + Busy Room (N=40/80/120) Zero Drop
-- ============================================================================
runTest("T4_OpusN4_SeedBaseline_And_Truncated_BusyRoom_N40_80_120_ZeroLoss", function()
  local env = makeModEnv()
  local BinWire = env.import("protocol/bin_wire.lua")
  local Messages = env.import("protocol/messages.lua")
  local NetBudget = env.import("protocol/net_budget.lua")

  local function makeBusySnap(tick, roomInst, N, dropCount)
    dropCount = dropCount or 0
    local extra = {}
    for i = 1, N - dropCount do
      local cls = (i % 3 == 0) and "proj" or ((i % 3 == 1) and "unit" or "obj")
      extra[#extra + 1] = {
        k = roomInst .. ":" .. (cls == "proj" and "p" or "") .. (100 + i),
        id = cls ~= "proj" and (50000 + i) or nil,
        c = cls,
        n = "Screamer",
        x = 300 + i * 7 + (i <= 3 and tick or 0),
        y = 300 + i * 3,
        a = (i * 13) % 360,
        hp = cls == "unit" and 50 or nil,
        mhp = cls == "unit" and 50 or nil,
        al = cls == "unit" and true or nil,
      }
    end
    return makeSnap(Messages, tick, roomInst, "F_Combat10", 1, 100, 200, extra)
  end

  -- 4a. Primary path: BOTH authority and client seed Lane 0 baseline @100 (N=120) ->
  --     tick 101 encodes tiny delta with 3 moved entities + 2 despawns, exact 119 entities on client!
  for _, mode in ipairs({ "steam", "tcp" }) do
    local srv, cliStream
    if mode == "steam" then srv, cliStream = makeSteamWirePair(env) else srv, cliStream = makeTcpWirePair(env) end
    local enc = BinWire.newEncoder()
    local srvL1 = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)

    local s100 = makeBusySnap(100, 5, 120, 0) -- 121 entities
    assert(srv:sendEncoded("snap2_sync", BinWire.encodeSnap(enc, s100), 100, { lane = NetBudget.LANE_EVENT }))
    local seeded, seedCount = BinWire.seedBaseline(srvL1, 100, { entities = s100.ents, time = s100.time, roomInst = 5 })
    assertEq(seeded, true, mode .. ": seedBaseline returned true")
    assertEq(seedCount, 121, mode .. ": seedBaseline stored all 121 entities")

    -- Tick 101: 2 entities despawned (N=120 -> 118 + 1 hero = 119) and first 3 moved
    local s101 = makeBusySnap(101, 5, 120, 2)
    local pkt101, meta101 = BinWire.encodeDelta(srvL1, 101, { entities = s101.ents, time = s101.time, roomInst = 5, focusX = 100, focusY = 200 }, 100)
    assertEq(meta101.isKeyframe, false, mode .. ": seeded tick 100 -> tick 101 is delta (NOT keyframe!)")
    assertEq(meta101.truncated, false, mode .. ": delta with 3 moves + 2 despawns is NOT truncated")
    assertTrue(#pkt101 + 4 <= NetBudget.LANE1_MAX_PACKET_BYTES, mode .. ": delta <= 1150 B (got " .. (#pkt101 + 4) .. ")")
    assert(srv:sendEncoded("lane1_snap", pkt101, 101, { lane = NetBudget.LANE_SNAPSHOT }))
    srv:flush()

    local items = cliStream:drain()
    assertEq(#items, 2, mode .. ": received kf@100 + delta@101")
    assertEq(#items[1].msg.ents, 121, mode .. ": tick 100 has 121 entities")
    assertEq(#items[2].msg.ents, 119, mode .. ": tick 101 has exact 119 entities (2 despawns removed!)")
    assertEq(#items[2].msg._lane1Meta.despawnedKeys, 2, mode .. ": decodeDelta exposed 2 despawnedKeys")
  end

  -- 4b. Double-fallback path (Opus r2_lane1_truncate.lua): N=40, 80, 120 when server emits
  --     truncated keyframe (baseline evicted) -> client preserves full roster (ZERO dropped entities!)
  for _, N in ipairs({ 40, 80, 120 }) do
    for _, mode in ipairs({ "steam", "tcp" }) do
      local srv, cliStream, sentFrames
      if mode == "steam" then srv, cliStream, sentFrames = makeSteamWirePair(env) else srv, cliStream = makeTcpWirePair(env) end
      local enc = BinWire.newEncoder()
      local srvL1 = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K) -- deliberately unseeded!

      local s100 = makeBusySnap(100, 5, N, 0)
      local s101 = makeBusySnap(101, 5, N, 0)
      assert(srv:sendEncoded("snap2_sync", BinWire.encodeSnap(enc, s100), 100, { lane = NetBudget.LANE_EVENT }))
      local pkt101, meta101 = BinWire.encodeDelta(srvL1, 101, { entities = s101.ents, time = s101.time, roomInst = 5, focusX = 100, focusY = 200 }, 100)
      assertTrue(#pkt101 + 4 <= NetBudget.LANE1_MAX_PACKET_BYTES,
        ("%s N=%d framed size <= 1150 B (got %d)"):format(mode, N, #pkt101 + 4))
      if N >= 80 then
        assertEq(meta101.isKeyframe, true, mode .. " N=" .. N .. ": keyframe")
        assertEq(meta101.truncated, true, mode .. " N=" .. N .. ": truncated")
      end
      assert(srv:sendEncoded("lane1_snap", pkt101, 101, { lane = NetBudget.LANE_SNAPSHOT }))
      srv:flush()

      if sentFrames then
        assertTrue(#sentFrames[2].bytes <= NetBudget.LANE1_MAX_PACKET_BYTES,
          ("%s N=%d send_lane <= 1150 B"):format(mode, N))
      end

      local items = cliStream:drain()
      assertEq(#items, 2, mode .. " N=" .. N .. ": 2 snapshots")
      assertEq(#items[1].msg.ents, N + 1, mode .. " N=" .. N .. ": tick 100 count")
      assertEq(#items[2].msg.ents, N + 1, mode .. " N=" .. N .. ": tick 101 ZERO dropped entities (" .. #items[2].msg.ents .. "/" .. (N + 1) .. ")")
    end
  end

  -- 4c. Cross-room guard: truncated Lane 1 keyframe for roomInst=6 must NEVER merge room 5 cached entities!
  do
    local srv, cliStream = makeSteamWirePair(env)
    local enc = BinWire.newEncoder()
    local srvL1 = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)

    local sRoom5 = makeBusySnap(100, 5, 80, 0)
    assert(srv:sendEncoded("snap2_sync", BinWire.encodeSnap(enc, sRoom5), 100, { lane = NetBudget.LANE_EVENT }))

    local sRoom6 = makeBusySnap(101, 6, 80, 0)
    local pkt6, meta6 = BinWire.encodeDelta(srvL1, 101, { entities = sRoom6.ents, time = sRoom6.time, roomInst = 6, focusX = 100, focusY = 200 }, 100)
    assertEq(meta6.truncated, true)
    assert(srv:sendEncoded("lane1_snap", pkt6, 101, { lane = NetBudget.LANE_SNAPSHOT }))
    srv:flush()

    local items = cliStream:drain()
    assertEq(#items, 2)
    for _, e in ipairs(items[2].msg.ents) do
      assertTrue(e.k:sub(1, 2) == "6:", "room 6 truncated snap must not contain room 5 entity: " .. tostring(e.k))
    end
  end
end)

-- ============================================================================
-- T5. Astra Blocker #2 Client Side: Unified Canonical u32 Projectile Network ID
-- ============================================================================
runTest("T5_AstraBlocker2_Client_Canonical_U32_ProjKey_ZeroLocalIdForge", function()
  local env = makeModEnv()
  local Play = env.import("client/play.lua")
  local Guest = env.import("client/guest.lua")
  local Gate = env.import("hack/guest_gate.lua")
  local View = env.import("client/view.lua")
  local Own = env.import("client/own_seat.lua")
  local Messages = env.import("protocol/messages.lua")
  local Adjudicate = env.import("authority/adjudicate.lua")

  local now = 5.0
  local play = Play.new({ gettime = function() return now end }, { playerName = "Victim", serverAddress = "127.0.0.1", playerPort = 27015 })
  local sent = {}
  local client = {
    playerId = 2, maxPlayers = 4, seatGeneration = 1, seq = 0, tick = 0, view = play.view,
    streamMark = function() return #sent end,
    keepStream = function() return false end,
    ping = function() return false end,
    poll = function() return {}, nil, 0 end,
    sendBoundaries = function(_, list)
      for i = 1, #(list or {}) do sent[#sent + 1] = list[i] end
      return true
    end,
  }
  play.client = client

  local g = {
    CurrentRun = {
      CurrentRoom = { Name = "F_Combat01", H2TGuestStarted = true },
      Hero = { ObjectId = 40000, Health = 100, MaxHealth = 100, InvulnerableFlags = {} },
    },
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    SessionState = {},
    SessionMapState = {},
    DamageHero = function() error("stock DamageHero must stay refused on guest") end,
  }
  local gateState = Gate.new()
  Gate.install(gateState, g, "CombatLogic.lua")

  -- Production-faithful snapshot:
  --   5:p7  has NO ent.id (just like world_view.lua:971!) -> must resolve to u32 7!
  --   5:p8  has explicit ent.pid=42 -> must resolve to u32 42!
  --   5:p1  has ent.id=60001 (W4 test compat) -> must resolve to u32 60001!
  local snap = makeSnap(Messages, 10, 5, "F_Combat01", 2, 300, 300, {
    { k = "5:7", id = 50007, c = "unit", n = "Screamer", x = 380, y = 300, a = 180, hp = 100, mhp = 100, al = true },
    { k = "5:p7", c = "proj", n = "ScreamerBolt", o = "5:7", x = 305, y = 300, a = 180, t0 = 9, spd = 500, rng = 600 },
    { k = "5:p8", pid = 42, c = "proj", n = "ScreamerOrb", o = "5:7", x = 305, y = 300, a = 180, t0 = 9, spd = 500, rng = 600 },
    { k = "5:p1", id = 60001, c = "proj", n = "BrawlerBolt", o = "5:7", x = 305, y = 300, a = 180, t0 = 9, spd = 500, rng = 600 },
  })
  -- Manually attach snap (preserving pid field which W5-A will add to ENTITY_FIELDS)
  local byKey = {}
  for _, e in ipairs(snap.ents) do byKey[e.k] = e end
  snap.byKey = byKey
  play.view.snaps = { snap }
  play.view.highTick = 10
  play.view.highInst = 5

  -- Bind local puppet ObjectIds (completely unrelated client-local IDs 9107, 9207, 9208, 9201)
  play.view.puppets.byId[9107] = { id = 9107, k = "5:7", c = "unit", n = "Screamer", x = 380, y = 300 }
  play.view.puppets.byId[9207] = { id = 9207, k = "5:p7", c = "proj", n = "ScreamerBolt", x = 305, y = 300 }
  play.view.puppets.byId[9208] = { id = 9208, k = "5:p8", c = "proj", n = "ScreamerOrb", x = 305, y = 300 }
  play.view.puppets.byId[9201] = { id = 9201, k = "5:p1", c = "proj", n = "BrawlerBolt", x = 305, y = 300 }

  -- Wire Guest.frame combat callbacks
  local guestState = Guest.new()
  local gameStub = {
    g = g,
    HeroId = function() return 40000 end,
    location = function() return 300, 300 end,
    LocalHeroLocation = function() return 300, 300 end,
    UpdateOwnConfig = function() end,
  }
  Guest.frame(guestState, {
    g = g, play = play, game = gameStub, gateState = gateState,
    modules = { Gate = Gate, View = View, Own = Own },
    config = {}, log = { warning = function() end }, generation = 1, now = now,
  })
  assertEq(play.predictor.roomInst, 5)

  -- 5a. Production projectile without ent.id (puppet 9207 -> k="5:p7") via hooked DamageHero -> projKey == 7!
  g.DamageHero(g.CurrentRun.Hero, { AttackerId = 9107, ProjectileId = 9207, SourceWeapon = "ScreamerBolt", SourceActionSeq = 1 })
  local q1 = play.predictor:drainPendingEvents()
  assertEq(#q1, 1, "5a: emitted 1 E_HURT")
  assertEq(q1[1].t, "E_HURT")
  assertEq(q1[1].projKey, 7, "5a: resolved ':p7' -> canonical u32 projKey=7 (NEVER local puppet id 9207!)")
  assertEq(q1[1].sourceKey, 50007, "5a: resolved enemy sourceKey=50007")
  assertTrue(Messages.validEHurt(q1[1]), "5a: passes strict Messages.validEHurt")

  -- Cross-check with real Adjudicate registered with u32 projKey=7!
  local adj = Adjudicate.new({ roomInst = 5, simTick = 10 })
  adj:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 300, y = 300 } })
  adj:registerProjectileOrTrap({ projKey = 7, sourceKey = 50007, sourceActionSeq = 1, weaponName = "ScreamerBolt", damage = 15, spawnTick = 9, expireTick = 30 })
  local resAdj = adj:dispatch(q1[1], 11)
  assertTrue(resAdj.accepted and resAdj.damage == 15, "5a: Adjudicate accepted E_HURT with u32 projKey=7")

  -- 5b. Production projectile WITH ent.pid=42 (puppet 9208 -> k="5:p8", pid=42) -> projKey == 42!
  g.DamageHero(g.CurrentRun.Hero, { AttackerId = 9107, ProjectileId = 9208, SourceWeapon = "ScreamerOrb", SourceActionSeq = 2 })
  local q2 = play.predictor:drainPendingEvents()
  assertEq(#q2, 1, "5b: emitted 1 E_HURT")
  assertEq(q2[1].projKey, 42, "5b: ent.pid=42 takes priority over :p8")

  -- 5c. W4 compat projectile with ent.id=60001 -> projKey == 60001!
  g.DamageHero(g.CurrentRun.Hero, { AttackerId = 9107, ProjectileId = 9201, SourceWeapon = "BrawlerBolt", SourceActionSeq = 3 })
  local q3 = play.predictor:drainPendingEvents()
  assertEq(#q3, 1, "5c: emitted 1 E_HURT")
  assertEq(q3[1].projKey, 60001, "5c: ent.id=60001 preserved when ent.pid absent")

  -- 5d. Unmapped local projectile ObjectId=88888 -> MUST return nil, "unresolved_proj_key" and emit ZERO E_HURT!
  local msgBad, errBad = play:onLocalHurt({ AttackerId = 9107, ProjectileId = 88888, SourceWeapon = "UnknownBolt" })
  assertEq(msgBad, nil, "5d: unmapped local ProjectileId MUST NOT forge projKey")
  assertEq(errBad, "unresolved_proj_key", "5d: explicit unresolved_proj_key error")
  g.DamageHero(g.CurrentRun.Hero, { AttackerId = 9107, ProjectileId = 88888, SourceWeapon = "UnknownBolt" })
  local q4 = play.predictor:drainPendingEvents()
  assertEq(#q4, 0, "5d: hooked DamageHero with unmapped local ProjectileId queues 0 forged E_HURT")

  -- 5e. Pure melee hurt (no ProjectileId) still succeeds with projKey == nil!
  g.DamageHero(g.CurrentRun.Hero, { AttackerId = 9107, SourceWeapon = "ScreamerMelee", SourceActionSeq = 4 })
  local q5 = play.predictor:drainPendingEvents()
  assertEq(#q5, 1, "5e: melee E_HURT emitted")
  assertEq(q5[1].projKey, nil, "5e: melee E_HURT has projKey == nil")
  assertEq(q5[1].sourceKey, 50007, "5e: melee E_HURT sourceKey == 50007")
  assertTrue(Messages.validEHurt(q5[1]), "5e: melee E_HURT passes validEHurt")
end)

local elapsed = os.clock() - t0
io.write(("\nD137 W5-B Lane-1 & Client Sync Suite: %d PASS, %d FAIL in %.4fs\n"):format(passed, failed, elapsed))
if failed > 0 then
  for _, f in ipairs(failures) do
    io.write(("FAILURE [%s]: %s\n"):format(f.name, f.err))
  end
  os.exit(1)
end
os.exit(0)
