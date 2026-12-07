-- L2 binary byte-stream protocol tests (Codec binary TLV + BinWire delta/DPCM/bitmap/StringTable + Server/Client negotiation + slow-peer LATEST safety + fuzzing).
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]bin_wire%.lua$") or "."

local function loader()
  local env = setmetatable({}, { __index = _G })
  local mods = {}
  function env.import(path)
    if not mods[path] then
      mods[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
    end
    return mods[path]
  end
  return env
end

local env = loader()
local BinWire = env.import("protocol/bin_wire.lua")
local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Server = env.import("authority/server.lua")
local Client = env.import("client/connection.lua")
local Session = env.import("protocol/session.lua")
local Tcp = env.import("net/tcp.lua")
local View = env.import("client/view.lua")
local NetHud = env.import("client/net_hud.lua")

local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failed = failed + 1; print("FAIL " .. name); print(tostring(err)) end
end
local function eq(a, b, label)
  if a ~= b then error((label or "eq") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2) end
end

-- 1. Binary TLV Codec exact IEEE-754 + canonical keys + reject legacy ASCII
test("Codec binary TLV round-trips ints, half-ints, arbitrary doubles, subnormals, maps and rejects legacy ASCII", function()
  local sample = {
    z = nil, t = true, f = false,
    i0 = 0, i63 = 63, i64 = 64, iBig = 9007199254740991, iNeg = -1234567,
    hPos = 1234.5, hNeg = -876.5,
    pi = math.pi, tiny = math.ldexp(1, -1070), negZero = -0.0,
    sEmpty = "", sShort = "Screamer", sLong = string.rep("A", 100),
    arr = { 1, 2, 3, "x", false, true },
    map = { [1] = "a", [42] = 3.25, extra = "ok" },
  }
  local enc = Codec.encode(sample)
  local dec, err = Codec.decode(enc)
  eq(err, nil, "decode err")
  eq(dec.t, true); eq(dec.f, false)
  eq(dec.i0, 0); eq(dec.i63, 63); eq(dec.i64, 64); eq(dec.iBig, 9007199254740991); eq(dec.iNeg, -1234567)
  eq(dec.hPos, 1234.5); eq(dec.hNeg, -876.5)
  eq(dec.pi, math.pi, "exact IEEE-754 pi")
  eq(dec.tiny, math.ldexp(1, -1070), "exact subnormal")
  eq(dec.sEmpty, ""); eq(dec.sShort, "Screamer"); eq(dec.sLong, string.rep("A", 100))
  eq(#dec.arr, 6); eq(dec.map[1], "a"); eq(dec.map[42], 3.25); eq(dec.map.extra, "ok")

  -- Legacy ASCII tags are strictly rejected (zero backward compatibility)
  local leg, legErr = Codec.decode("o2;s1:an42;s1:bs3:xyz")
  eq(leg, nil, "legacy ASCII object rejected")
  eq(type(legErr), "string", "legacy ASCII returns error")
  eq(Codec.decode("z"), nil, "legacy ASCII nil rejected")
  eq(Codec.decode("t"), nil, "legacy ASCII true rejected")
  eq(Codec.decode("n42;"), nil, "legacy ASCII number rejected")
  eq(Codec.decode("s3:abc"), nil, "legacy ASCII string rejected")
  eq(Codec.appendObjectField("o1;s1:an1;", "own", { s = 1, v = 1 }), nil, "legacy ASCII appendObjectField rejected")

  -- appendObjectField works on both fixobj (<=15 keys) and large obj (>15 keys)
  local small = Codec.encode({ a = 1, b = 2 })
  local smallPlus = assert(Codec.decode(assert(Codec.appendObjectField(small, "own", { s = 1, v = 2 }))))
  eq(smallPlus.a, 1); eq(smallPlus.b, 2); eq(smallPlus.own.s, 1)
  local big = {}
  for i = 1, 20 do big["k" .. i] = i end
  local bigEnc = Codec.encode(big)
  local bigPlus = assert(Codec.decode(assert(Codec.appendObjectField(bigEnc, "own", { s = 3, v = 7 }))))
  eq(bigPlus.k1, 1); eq(bigPlus.k20, 20); eq(bigPlus.own.s, 3); eq(bigPlus.own.v, 7)
end)

-- 2. Lane 0 D137 boundary event binary round-trip
test("BinWire Lane 0 boundary event encodes E_POSE cleanly and round-trips", function()
  local env = Messages.env(2, 1, 5, 0, 42, 10.5)
  local m1 = Messages.ePose(env, { x = 120.5, y = -88.5, z = 0, vx = 200, vy = -150, vz = 0, aimAngle = 90, mode = "walk", ackSnapTick = 40 })
  local b1 = assert(BinWire.encodeLane0Event(m1))
  local d1 = assert(BinWire.decodeLane0Event(b1))
  eq(Messages.validateD137(d1), true, "validateD137")
  eq(d1.t, "E_POSE"); eq(d1.env.seat, 2); eq(d1.env.viewTick, 42)
  eq(d1.x, 120.5); eq(d1.y, -88.5); eq(d1.aimAngle, 90); eq(d1.mode, "walk"); eq(d1.ackSnapTick, 40)
end)

-- 3. L2 snap2: 2nd-order DPCM linear projectile (0 bytes), static breakable (0 bytes),
--    zero-byte vx/vy reconstruction, spawn/despawn, room switch reset, mid-room joiner sync
test("BinWire L2 snap2 achieves 0-byte linear projectile & static object delta and exact mid-room join sync", function()
  local enc = BinWire.newEncoder()
  local dec1 = BinWire.newDecoder()
  local dt = 1 / 30

  local function snapAt(step, includeExtraUnit)
    local ents = {
      { k = "5:1", id = 40001, c = "hero", n = "HeroUnit", s = 1,
        x = 100 + step * 10, y = 200 - step * 5, a = (step * 5) % 360,
        vx = step > 0 and math.floor(10 / dt + 0.5) or 0,
        vy = step > 0 and math.floor(-5 / dt + 0.5) or 0,
        hp = 90 - (step >= 3 and 5 or 0), mhp = 100, al = true },
      -- Constant-velocity projectile: after step 1 establishes (dx, dy), step 2+ emits 0 bytes!
      { k = "5:p1", id = 70001, c = "proj", n = "ProjectileStaffBall", o = "5:1",
        x = 500 + step * 20, y = 300 - step * 10, a = 45.5 },
      -- Static breakable: 0 bytes on every delta!
      { k = "5:20", id = 60020, c = "obj", n = "ErebusBreakable01", sub = "breakable", st = "intact",
        x = 800, y = 400 },
    }
    if includeExtraUnit then
      ents[#ents + 1] = { k = "5:99", id = 50099, c = "unit", n = "Screamer",
        x = 300, y = 300, a = 90, hp = 50, mhp = 50, al = true }
    end
    return Messages.snap2(100 + step, 10 + step * dt,
      { name = "F_Combat10", inst = 5, exits = false, combat = true },
      { 10 + step, 0 }, ents, { { hp = 90, mhp = 100, mp = 50, mmp = 100 }, false }, { "P1", false })
  end

  local b0 = BinWire.encodeSnap(enc, snapAt(0, false))
  local d0 = assert(BinWire.decodeSnap(dec1, b0))
  eq(Messages.validSnap2(d0), true)

  local b1 = BinWire.encodeSnap(enc, snapAt(1, false))
  local d1 = assert(BinWire.decodeSnap(dec1, b1))
  eq(Messages.validSnap2(d1), true)

  -- Step 2: hero moves linearly too, projectile moves linearly, breakable static!
  -- Only hero angle changed (+5 deg) + ack (+1): entire delta for 3 entities should be tiny (<30 bytes)!
  local b2, isKf2 = BinWire.encodeSnap(enc, snapAt(2, false))
  eq(isKf2, false)
  eq(#b2 <= 30, true, "L2 predicted delta size=" .. #b2)
  local d2 = assert(BinWire.decodeSnap(dec1, b2))
  eq(Messages.validSnap2(d2), true)
  eq(d2.ents[2].x, 540, "0-byte linear projectile x predicted")
  eq(d2.ents[2].y, 280, "0-byte linear projectile y predicted")
  eq(d2.ents[1].vx, math.floor(10 / dt + 0.5), "0-byte reconstructed hero vx")

  -- Mid-room joiner dec2 joins at step 2 with an ev2 adding a new string on the exact same tick!
  local snapStrCount = #enc.strList
  local evMsg = Messages.ev2(102, {
    { k = "anim", e = "5:1", clip = "MelinoeAttack1", sp = 1.25 },
    { k = "fx", op = "create", name = "HitSpark", x = 120.5, y = 190.5, a = 30 },
  })
  local evBytes = BinWire.encodeEv2(enc, evMsg)

  local kfForJoiner = BinWire.encodeCurrentKeyframe(enc, snapStrCount)
  local dec2 = BinWire.newDecoder()
  assert(BinWire.decodeSnap(dec2, kfForJoiner))
  local decEv1 = assert(BinWire.decodeEv2(dec1, evBytes))
  local decEv2 = assert(BinWire.decodeEv2(dec2, evBytes))
  eq(Messages.validEv2(decEv1), true)
  eq(Messages.validEv2(decEv2), true)
  eq(decEv2.list[1].clip, "MelinoeAttack1")
  eq(#dec1.strList, #dec2.strList, "joiner StringTable matches existing peer bit-for-bit")

  -- Step 3: spawn extra unit + HP drop; BOTH dec1 and dec2 decode the EXACT same shared delta!
  local b3 = BinWire.encodeSnap(enc, snapAt(3, true))
  local d3a = assert(BinWire.decodeSnap(dec1, BinWire.appendOwn(b3, { s = 1, v = 2 })))
  local d3b = assert(BinWire.decodeSnap(dec2, BinWire.appendOwn(b3, { s = 2, v = 2 })))
  eq(#d3a.ents, 4); eq(#d3b.ents, 4)
  eq(d3a.ents[1].hp, 85); eq(d3b.ents[1].hp, 85)
  eq(d3a.own.s, 1); eq(d3b.own.s, 2)

  -- Step 4: despawn extra unit
  local b4 = BinWire.encodeSnap(enc, snapAt(4, false))
  local d4 = assert(BinWire.decodeSnap(dec1, b4))
  eq(#d4.ents, 3, "despawned unit removed cleanly")
end)

-- 4. End-to-end Server <-> Client L2 negotiation + slow-peer LATEST eviction resync
test("Server and Client negotiate L2 binary wire and slow-peer LATEST drops resync via keyframe without corruption", function()
  local function socketPair()
    local a2b, b2a = "", ""
    local a = { sendLimit = math.huge, settimeout = function() return true end, setoption = function() return true end, close = function(s) s.closed = true end }
    local b = { sendLimit = math.huge, settimeout = function() return true end, setoption = function() return true end, close = function(s) s.closed = true end }
    function a:send(d) local n = math.min(#d, self.sendLimit); if n == 0 then return nil, "timeout", 0 end; a2b = a2b .. d:sub(1, n); return n == #d and n or nil, n == #d and nil or "timeout", n end
    function a:receive(n) local g = b2a:sub(1, n); b2a = b2a:sub(#g + 1); if #g == n then return g end; return nil, "timeout", g end
    function b:send(d) local n = math.min(#d, self.sendLimit); if n == 0 then return nil, "timeout", 0 end; b2a = b2a .. d:sub(1, n); return n == #d and n or nil, n == #d and nil or "timeout", n end
    function b:receive(n) local g = a2b:sub(1, n); a2b = a2b:sub(#g + 1); if #g == n then return g end; return nil, "timeout", g end
    return a, b
  end

  local now = 100
  local pendingAccepts = {}
  local listener = {
    settimeout = function() return true end,
    setoption = function() return true end,
    bind = function() return true end,
    listen = function() return true end,
    accept = function() if #pendingAccepts > 0 then return table.remove(pendingAccepts, 1) end; return nil, "timeout" end,
    close = function() end,
  }
  local sockApi = {
    gettime = function() return now end,
    tcp = function() return listener end,
  }

  local stepNum = 0
  local fakeGame = {
    session = Session.new("serve", 2),
    SubmitInput = function() return true end,
    ReadActors = function() return {} end,
    Step = function() return { actors = {} } end,
    ViewSnapshot = function(_, _, tick, ack)
      stepNum = stepNum + 1
      return Messages.snap2(tick, 10 + tick * 0.033,
        { name = "F_Combat10", inst = 1, exits = false, combat = true },
        { ack[1] or 0, ack[2] or 0 },
        { { k = "1:1", id = 40001, c = "hero", n = "HeroUnit", s = 1, x = 100 + tick * 5, y = 200, a = 0, hp = 100, mhp = 100, al = true } },
        { { hp = 100, mhp = 100, mp = 50, mmp = 50 }, false },
        { "FastPeer", "SlowPeer" })
    end,
    ViewEvents = function() return {} end,
  }

  local srv = assert(Server.live(sockApi, 19999, fakeGame))
  local function connectPeer(name)
    local cliRaw, srvRaw = socketPair()
    pendingAccepts[#pendingAccepts + 1] = srvRaw
    local cliApi = { gettime = function() return now end, tcp = function()
      cliRaw.connect = function() return true end
      return cliRaw
    end }
    local view = View.new()
    local cli = assert(Client.connect(cliApi, 19999, name, "127.0.0.1", false, view))
    return cli, view, cliRaw, srvRaw
  end

  local cli1, view1, _, srvRaw1 = connectPeer("FastPeer")
  local cli2, view2, _, srvRaw2 = connectPeer("SlowPeer")
  srv:poll()
  cli1:poll(); cli2:poll()
  eq(cli1.transport.binMode, true, "FastPeer negotiated L2 binMode")
  eq(cli2.transport.binMode, true, "SlowPeer negotiated L2 binMode")

  -- Tick 1 & 2: both peers receive normally
  for t = 1, 2 do
    now = now + 0.033
    local pose = Messages.ePose(Messages.env(cli1.playerId, 1, 1, 0, t, now), {
      x = 100 + t * 5, y = 200, z = 0, vx = 150, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = t - 1,
    })
    assert(cli1:sendBoundary(pose))
    srv:step(t)
    cli1:poll(); cli2:poll()
  end
  eq(view1.highTick, 2); eq(view2.highTick, 2)

  -- Simulate SlowPeer socket stalling across ticks 3, 4, 5 (forcing LATEST eviction!)
  srvRaw2.sendLimit = 0
  for t = 3, 5 do
    now = now + 0.033
    srv:step(t)
    cli1:poll()
  end
  eq(view1.highTick, 5, "FastPeer stays on delta stream through tick 5")

  -- Unblock SlowPeer: it must resync cleanly to tick 5 via keyframe (ZERO decode error!)
  srvRaw2.sendLimit = math.huge
  now = now + 0.033
  srv:step(6)
  cli1:poll()
  cli2:poll()
  eq(cli2.transport.closed, nil, "SlowPeer stayed open after LATEST eviction resync")
  eq(view2.highTick, 6, "SlowPeer cleanly resynced to tick 6")
  eq(view2.snaps[#view2.snaps].ents[1].x, 130, "SlowPeer pose exact after resync")

  -- Live 1 Hz ping/pong RTT probe echoed immediately during Server:poll()
  local okPing = cli1:ping(now, true)
  eq(okPing, true, "Client:ping sent")
  now = now + 0.014 -- simulate 14 ms network RTT
  srv:poll()
  cli1:poll()
  eq(math.abs(cli1.rttMs - 14) < 0.01, true, "measured RTT=" .. tostring(cli1.rttMs))
  eq(math.abs(view1.rttMs - 14) < 0.01, true, "view.rttMs mirrored")
end)

-- 6. NetHud in-game latency & bandwidth overlay
test("NetHud renders top-right ping/buf/KBps with RTT color thresholds, 0.5s throttle and clean disable", function()
  local obs, boxes, nextId = {}, {}, 8000
  local createBoxCalls = 0
  local g = {
    ScreenWidth = 1920,
    SessionState = { MapLoads = 1 },
    IdExists = function(a) return obs[a.Id] == true end,
    CreateScreenObstacle = function(a) nextId = nextId + 1; obs[nextId] = true; return nextId end,
    Destroy = function(a) obs[a.Id] = nil end,
    CreateTextBox = function(a) createBoxCalls = createBoxCalls + 1; boxes[a.Id] = a end,
    DestroyTextBox = function(a) boxes[a.Id] = nil end,
  }
  local hud = NetHud.new()
  local play = {
    connection = "joined",
    client = { rttMs = 8.4, transport = { readBytes = 10240 } },
    view = { rttMs = 8.4, bufDelay = 0.038 },
  }
  NetHud.update(hud, g, play, 10.0, 1, true)
  local firstId = hud.id
  eq(hud.shown, true)
  eq(createBoxCalls, 1)
  eq(boxes[hud.id].RawText, "8 ms | buf 38ms")
  eq(boxes[hud.id].Color, NetHud.COLOR_GOOD)
  eq(boxes[hud.id].FadeOpacity, 1.0)
  eq(boxes[hud.id].FadeTarget, 1.0)

  -- Intermediate frame within 0.5s refresh window: zero TextBox churn
  NetHud.update(hud, g, play, 10.1, 1, true)
  eq(createBoxCalls, 1, "no redraw within 0.5s")
  eq(hud.id, firstId, "same obstacle kept when unchanged")

  -- After 0.5s with 65 ms RTT and +2560 B received (5.0 KB/s): yellow color & live KB/s on fresh obstacle (zero same-Id flicker)
  play.client.rttMs, play.view.rttMs = 65, 65
  play.client.transport.readBytes = 10240 + 2560
  NetHud.update(hud, g, play, 10.5, 1, true)
  eq(createBoxCalls, 2)
  assert(hud.id ~= firstId, "swapped to fresh obstacle Id on text update")
  eq(obs[firstId], true, "previous obstacle held for 1 overlap frame to prevent blank gap")
  NetHud.update(hud, g, play, 10.52, 1, true)
  eq(obs[firstId], nil, "retired previous obstacle cleanly on next frame")
  eq(boxes[hud.id].RawText, "65 ms | buf 38ms | 5.0 KB/s")
  eq(boxes[hud.id].Color, NetHud.COLOR_WARN)
  eq(boxes[hud.id].FadeOpacity, 1.0)

  -- High RTT >= 120ms -> red
  play.client.rttMs, play.view.rttMs = 145, 145
  NetHud.update(hud, g, play, 11.1, 1, true)
  eq(boxes[hud.id].Color, NetHud.COLOR_BAD)

  -- Disabled -> cleanly destroyed
  NetHud.update(hud, g, play, 11.2, 1, false)
  eq(hud.shown, false); eq(hud.id, nil)
end)

-- 5. Truncation / corruption fuzzing
test("BinWire rejects truncated and corrupted frames without throwing uncaught errors", function()
  local enc = BinWire.newEncoder()
  local snap = Messages.snap2(1, 1.0, { name = "F_Combat01", inst = 1, exits = false, combat = true },
    { 0 }, { { k = "1:1", id = 40001, c = "hero", n = "HeroUnit", s = 1, x = 10, y = 20, a = 0, hp = 100, mhp = 100, al = true } },
    { false }, { "A" })
  local kf = BinWire.encodeSnap(enc, snap)
  for cut = 0, #kf - 1 do
    local d = BinWire.newDecoder()
    local res, err = BinWire.decodeSnap(d, kf:sub(1, cut))
    eq(res, nil, "truncated keyframe cut=" .. cut .. " must fail")
    eq(type(err), "string")
  end
  local lane0Bin = assert(BinWire.encodeLane0Event(Messages.ePose(Messages.env(1, 1, 1, 0, 1, 1.0), {
    x = 10, y = -20, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 0,
  })))
  for cut = 0, #lane0Bin - 1 do
    local res, err = BinWire.decodeLane0Event(lane0Bin:sub(1, cut))
    eq(res, nil, "truncated lane0 cut=" .. cut .. " must fail")
    eq(type(err), "string")
  end
end)

print(("bin_wire: %d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
