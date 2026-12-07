-- D137 v0.2.0 Wave-1A (net-3lane) comprehensive offline verification suite.
-- Covers:
--   1. Bug 1A: 1,000-round random partial-write / backpressure fuzz on Tcp & SteamTransport + static zero `#queue` audit
--   2. 3-Lane priority scheduling on Tcp & SteamTransport + HubStream Lane 2 (<= 2 KiB TCP, <= 16 KiB Steam pending gate)
--   3. NetBudget frozen authoritative constants & computeTargetBufferMs
--   4. Bug 1B: Non-destructive BinWire.encodeEv2Safe oversized splitting with new strings (zero `bin bad string id`)
--   5. Lane 1 Per-Peer ACKed-Baseline (K=32): 0%/5%/20% loss, 1..31 drop recovery, 35-tick burst keyframe, unknown_baseline, <= 1150 B Halo LOD
--   6. D137 Boundary Protocol Schema: Env + 17+ boundary messages + M-02 flipped / M-03 encounter + unified object enums + V-06 visual purge
--
-- Run: texlua tests/d137_net/net_3lane.lua

local arg0 = (arg and arg[0]) or "tests/d137_net/net_3lane.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]d137_net[/\\]net_3lane%.lua$") or "."

local function makeEnv()
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
    config = {},
    rom = { log = { info = function() end, warning = function() end }, data = {} },
  }, { __index = _G })
  env._G = env
  local mods = {}
  function env.import(path)
    if not mods[path] then
      mods[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
    end
    return mods[path]
  end
  return env
end

local env = makeEnv()
local NetBudget = env.import("protocol/net_budget.lua")
local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local BinWire = env.import("protocol/bin_wire.lua")
local Tcp = env.import("net/tcp.lua")
local SteamTransport = env.import("net/steam_transport.lua")
local HubStream = env.import("authority/hub_stream.lua")
local Client = env.import("client/connection.lua")
local View = env.import("client/view.lua")
local Predictor = env.import("client/predictor.lua")

local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "eq") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function assertTrue(cond, label)
  if not cond then
    error("assert failed: " .. tostring(label), 2)
  end
end

local function deepEqual(a, b, path)
  path = path or "root"
  if type(a) ~= type(b) then
    return false, path .. ": type " .. type(a) .. " ~= " .. type(b)
  end
  if type(a) ~= "table" then
    if a ~= b then
      return false, path .. ": " .. tostring(a) .. " ~= " .. tostring(b)
    end
    return true
  end
  for k, v in pairs(a) do
    local ok, why = deepEqual(v, b[k], path .. "." .. tostring(k))
    if not ok then return false, why end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false, path .. "." .. tostring(k) .. ": unexpected key"
    end
  end
  return true
end

-- Deterministic Park-Miller LCG for reproducible fuzzing.
local function newRng(seed)
  local state = seed or 1234567
  return {
    next = function()
      state = (state * 48271) % 2147483647
      return state / 2147483647
    end,
    int = function(lo, hi)
      state = (state * 48271) % 2147483647
      return lo + (state % (hi - lo + 1))
    end,
  }
end

local function makeStubTcpSocket()
  local s = { incoming = "", sent = "", sendLimit = math.huge, closed = false }
  function s:settimeout() return true end
  function s:setoption() return true end
  function s:receive(count)
    local chunk = self.incoming:sub(1, count)
    self.incoming = self.incoming:sub(#chunk + 1)
    if #chunk == count then return chunk end
    return nil, "timeout", chunk
  end
  function s:send(data)
    local n = math.min(self.sendLimit, #data)
    if n <= 0 then return nil, "timeout", 0 end
    self.sent = self.sent .. data:sub(1, n)
    if n == #data then return n end
    return nil, "timeout", n
  end
  function s:close() self.closed = true end
  return s
end

-- ============================================================================
-- 1. NetBudget single authoritative parameters & computeTargetBufferMs
-- ============================================================================
test("1. NetBudget exports frozen D137 §3.1-3.5 constants and exact computeTargetBufferMs", function()
  eq(NetBudget.SIM_HZ, 60)
  assertTrue(math.abs(NetBudget.SIM_DT - 1 / 60) < 1e-12, "SIM_DT")
  eq(NetBudget.SNAP_HZ, 30)
  assertTrue(math.abs(NetBudget.SNAP_DT - 1 / 30) < 1e-12, "SNAP_DT")
  eq(NetBudget.HISTORY_RING_LEN, 31)
  eq(NetBudget.W_MAX_MS, 250)
  eq(NetBudget.W_CATCH_MS, 100)
  eq(NetBudget.W_EXIST_MS, 500)
  eq(NetBudget.W_HIT_LATE_MS, 500)
  assertTrue(math.abs(NetBudget.T_BUF_MIN_MS - 1000 / 30) < 1e-6, "T_BUF_MIN_MS = 1*Ts (33.33ms)")
  eq(NetBudget.T_BUF_MAX_MS, 200.0)
  eq(NetBudget.EXTRAPOLATE_MAX_MS, 250)
  eq(NetBudget.ACK_BASELINE_RING_K, 32)
  eq(NetBudget.LANE1_MAX_PACKET_BYTES, 1150)
  eq(NetBudget.TCP_BULK_CHUNK_BYTES, 2048)
  eq(NetBudget.STEAM_BULK_PENDING_LIMIT, 16384)
  eq(NetBudget.BLINK_MAX_RANGE, 450)
  eq(NetBudget.DASH_IFRAME_MS, 266.7)
  eq(NetBudget.LANE_EVENT, 0)
  eq(NetBudget.LANE_SNAPSHOT, 1)
  eq(NetBudget.LANE_BULK, 2)

  -- Read-only guard
  local okMut = pcall(function() NetBudget.SIM_HZ = 120 end)
  eq(okMut, false, "NetBudget must reject mutation")

  -- Unified continuous computeTargetBufferMs(rtt, sigma_j) = clamp(Ts + 3 * sigma_j, Ts, 200.0)
  -- Zero LAN/WAN/localhost branching: constant RTT does not inflate buffer, only arrival jitter does.
  local ts = 1000 / 30
  assertTrue(math.abs(NetBudget.computeTargetBufferMs(0.4, 0) - ts) < 1e-6, "0ms jitter = Ts")
  assertTrue(math.abs(NetBudget.computeTargetBufferMs(120, 0) - ts) < 1e-6, "high RTT with 0ms jitter still = Ts")
  assertTrue(math.abs(NetBudget.computeTargetBufferMs(60, 5) - (ts + 15)) < 1e-6, "5ms jitter = Ts + 15ms")
  assertTrue(math.abs(NetBudget.computeTargetBufferMs(180, 30) - (ts + 90)) < 1e-6, "30ms jitter = Ts + 90ms")
  eq(NetBudget.computeTargetBufferMs(250, 60), 200.0, "extreme jitter clamps to 200.0")
end)

-- ============================================================================
-- 2. Bug 1A: 1,000-round partial-write fuzz on Tcp & SteamTransport + static audit
-- ============================================================================
test("2. Bug 1A static audit: zero #queue in tcp.lua and steam_transport.lua", function()
  local function readAll(rel)
    local f = assert(io.open(root .. "/" .. rel, "rb"))
    local s = f:read("*a")
    f:close()
    return s
  end
  for _, path in ipairs({ "src/net/tcp.lua", "src/net/steam_transport.lua" }) do
    local src = readAll(path)
    assertTrue(src:find("#queue", 1, true) == nil, path .. " must contain zero #queue")
    assertTrue(src:find("#self.queue", 1, true) == nil, path .. " must contain zero #self.queue")
    assertTrue(src:find("#self.acceptedQueue", 1, true) == nil, path .. " must contain zero #self.acceptedQueue")
    assertTrue(src:find("#q%W") == nil, path .. " must contain zero #q on queue")
  end
end)

test("3. Bug 1A fuzz: 1,000 random partial writes + interleaved enqueue/dequeue on Tcp (0 drops, 0 reorder)", function()
  local rng = newRng(900137)
  local txSock, rxSock = makeStubTcpSocket(), makeStubTcpSocket()
  local tx = assert(Tcp.attach(txSock))
  local rx = assert(Tcp.attach(rxSock))

  local nextSeq = 0
  local received = {}

  for round = 1, 1000 do
    -- Interleave 1..4 enqueues per round using canonical send(msg, opts)
    local burst = rng.int(1, 4)
    for _ = 1, burst do
      nextSeq = nextSeq + 1
      local msg = Messages.ping(nextSeq)
      if nextSeq % 2 == 0 then
        assert(tx:send(msg, { lane = NetBudget.LANE_EVENT }))
      else
        assert(tx:send(msg))
      end
    end

    -- Force partial write: 0..37 bytes so queue leaves leading nil holes repeatedly!
    txSock.sendLimit = rng.int(0, 37)
    tx:flush()

    if #txSock.sent > 0 then
      rxSock.incoming = rxSock.incoming .. txSock.sent
      txSock.sent = ""
      local items = rx:drain()
      for i = 1, #items do
        received[#received + 1] = items[i].msg.id
      end
    end
  end

  -- Final drain with unlimited socket
  txSock.sendLimit = math.huge
  tx:flush()
  eq(tx:pending(), 0, "tx pending drained to 0")
  rxSock.incoming = rxSock.incoming .. txSock.sent
  txSock.sent = ""
  local tailItems = rx:drain()
  for i = 1, #tailItems do
    received[#received + 1] = tailItems[i].msg.id
  end

  eq(#received, nextSeq, "exact frame count delivered across 1,000 partial-write rounds")
  for i = 1, nextSeq do
    if received[i] ~= i then
      error(("Tcp order/loss mismatch at index %d: got %s"):format(i, tostring(received[i])))
    end
  end
end)

test("4. Bug 1A fuzz: 1,000 random EResultLimitExceeded stalls + interleaved enqueue/dequeue on SteamTransport", function()
  local rng = newRng(77137)
  local wireInbox = {}
  local blockSend = false
  local laneConfigCalls = 0
  local sentLaneCounts = { [0] = 0, [1] = 0, [2] = 0 }
  local mockPendingRel = 0

  local api = {
    available = function() return true end,
    configure_lanes = function() laneConfigCalls = laneConfigCalls + 1; return SteamTransport.EResultOK end,
    send_lane = function(_, bytes, lane, unreliable)
      if blockSend then return SteamTransport.EResultLimitExceeded end
      sentLaneCounts[lane] = (sentLaneCounts[lane] or 0) + 1
      if lane == 1 then assertTrue(unreliable == true, "lane 1 must be unreliable")
      else assertTrue(unreliable == false, "lane 0/2 must be reliable") end
      wireInbox[#wireInbox + 1] = bytes
      return SteamTransport.EResultOK
    end,
    pending_reliable = function() return mockPendingRel end,
    recv_messages = function(_, maxCount)
      local out = {}
      local n = math.min(maxCount or 32, #wireInbox)
      for i = 1, n do out[i] = table.remove(wireInbox, 1) end
      return out
    end,
    close_connection = function() return true end,
  }

  local tx = assert(SteamTransport.attach(api, 42))
  local rx = assert(SteamTransport.attach(api, 42))
  eq(laneConfigCalls, 2, "configure_lanes invoked on attach")

  local nextSeq = 0
  local received = {}
  for _ = 1, 1000 do
    local burst = rng.int(1, 3)
    for _ = 1, burst do
      nextSeq = nextSeq + 1
      assert(tx:send(Messages.ping(nextSeq), { lane = NetBudget.LANE_EVENT }))
    end
    -- Randomly stall with EResultLimitExceeded (50% chance) after partial drain
    blockSend = (rng.int(0, 1) == 1)
    tx:flush()
    -- Also partially drain 1 frame then stall!
    if not blockSend and #wireInbox > 0 then
      local items = rx:drain()
      for i = 1, #items do received[#received + 1] = items[i].msg.id end
    end
  end

  blockSend = false
  tx:flush()
  eq(tx:pending(), 0, "steam tx pending drained")
  while #wireInbox > 0 do
    local items = rx:drain()
    for i = 1, #items do received[#received + 1] = items[i].msg.id end
  end

  eq(#received, nextSeq, "exact frame count delivered on SteamTransport")
  for i = 1, nextSeq do
    if received[i] ~= i then
      error(("SteamTransport order/loss mismatch at index %d: got %s"):format(i, tostring(received[i])))
    end
  end
  assertTrue(sentLaneCounts[0] == nextSeq, "all reliable frames routed to lane 0")
end)

-- ============================================================================
-- 3. 3-Lane Priority, MTU & HubStream Lane 2 Pacing / Steam Backpressure
-- ============================================================================
test("5. 3-Lane priority scheduling on Tcp & SteamTransport + HubStream <= 2KiB chunk / <= 16KiB Steam gate", function()
  -- 5a. Tcp: enqueue Lane 2 bulk, Lane 1 snapshots (coalesced), Lane 0 event -> Lane 0 flushes FIRST!
  local txSock, rxSock = makeStubTcpSocket(), makeStubTcpSocket()
  local tx = assert(Tcp.attach(txSock))
  local rx = assert(Tcp.attach(rxSock))

  local env1 = Messages.env(1, 1, 7, 0, 10, 1.0)
  assert(tx:send(Messages.hubChunk(1, "G.Big", 1, 2, string.rep("B", 1024)), { lane = NetBudget.LANE_BULK }))
  assert(tx:send(Messages.ePose(env1, { x = 10, y = 20, ackSnapTick = 5 }), { lane = NetBudget.LANE_SNAPSHOT }))
  local env2 = Messages.env(1, 1, 7, 0, 11, 1.033)
  assert(tx:send(Messages.ePose(env2, { x = 30, y = 40, ackSnapTick = 6 }), { lane = NetBudget.LANE_SNAPSHOT }))
  assert(tx:send(Messages.eHold(env2, { holdSeq = 1, channel = "sprint", pressed = true }), { lane = NetBudget.LANE_EVENT }))

  -- Oversized Lane 1 packet rejected (> 1150 B framed, i.e. payload > 1146 B, even with allowOversize = true)
  local okBig, errBig = tx:sendEncoded("E_POSE", string.rep("Z", NetBudget.LANE1_MAX_PACKET_BYTES - 3), 12, { lane = NetBudget.LANE_SNAPSHOT })
  eq(okBig, nil, "1147 B payload (1151 B framed) on Lane 1 rejected")
  assertTrue(type(errBig) == "string", "oversized error returned")
  local okBypass, errBypass = tx:sendEncoded("E_POSE", string.rep("Z", NetBudget.LANE1_MAX_PACKET_BYTES - 3), 13, { lane = NetBudget.LANE_SNAPSHOT, allowOversize = true })
  eq(okBypass, nil, "allowOversize escape hatch removed on Lane 1")
  assertTrue(type(errBypass) == "string", "allowOversize error returned")

  tx:flush()
  rxSock.incoming = txSock.sent
  local frames = rx:drain()
  eq(#frames, 3, "older Lane 1 pose coalesced; 3 frames delivered")
  eq(frames[1].kind, "E_HOLD", "Lane 0 strictly preempts Lane 1 and Lane 2")
  eq(frames[2].kind, "E_POSE", "Lane 1 ahead of Lane 2")
  eq(frames[2].msg.x, 30, "latest Lane 1 pose preserved")
  eq(frames[3].kind, "hubChunk", "Lane 2 bulk delivered last")

  -- 5b. HubStream default lane = 2, TCP chunks strictly <= 2048 B, Steam cbPendingReliable gate = 16384 B
  eq(HubStream.LANE, 2, "HubStream default lane is 2")
  eq(HubStream.CHUNK, 2048, "HubStream TCP chunk ceiling is 2048 B")
  eq(HubStream.STEAM_PENDING_LIMIT, 16384, "HubStream Steam pending limit is 16384 B")

  local st = HubStream.new()
  local payload = string.rep("H", 12 * 1024)
  HubStream.commitNow(st, { "G.World" }, function() return payload end, { kind = "entry", map = "Hub_Main" }, 0)

  -- Steam backpressure > 16384 pauses HubStream.take!
  local paused = HubStream.take(st, 64 * 1024, 0.05, 0.05, nil, { cbPendingReliable = 16385 })
  eq(#paused, 0, "cbPendingReliable > 16384 pauses bulk emission")

  -- Steam backpressure <= 16384 allows emission and every chunk is <= 2048 B!
  local chunksSeen = 0
  local now = 0
  for _ = 1, 30 do
    now = now + 0.05
    local batch = HubStream.take(st, 64 * 1024, now, 0.05, nil, { cbPendingReliable = 16384 })
    for _, m in ipairs(batch) do
      if m.t == "hubChunk" then
        chunksSeen = chunksSeen + 1
        assertTrue(#m.part <= NetBudget.TCP_BULK_CHUNK_BYTES, "hubChunk <= 2048 B, got " .. #m.part)
      end
    end
  end
  eq(chunksSeen, 6, "12 KiB split into exactly 6 x 2 KiB chunks")

  -- SteamTransport Lane 2 flush pauses when pending_reliable > 16384 and resumes when <= 16384
  local mockRel = 20000
  local sentLanes = {}
  local steamApi = {
    available = function() return true end,
    configure_lanes = function() return 1 end,
    pending_reliable = function() return mockRel end,
    send_lane = function(_, bytes, lane, unrl)
      sentLanes[#sentLanes + 1] = { lane = lane, unrl = unrl, len = #bytes }
      return 1
    end,
    close_connection = function() return true end,
  }
  local sStream = assert(SteamTransport.attach(steamApi, 99))
  assert(sStream:send(Messages.hubChunk(1, "G.W", 1, 1, "abc"), { lane = NetBudget.LANE_BULK }))
  assert(sStream:send(Messages.eHold(env2, { channel = "cast", pressed = true }), { lane = NetBudget.LANE_EVENT }))
  sStream:flush()
  eq(#sentLanes, 1, "Lane 0 sent while Lane 2 paused at cbPendingReliable=20000")
  eq(sentLanes[1].lane, 0)
  eq(sStream:lanePending(NetBudget.LANE_BULK) > 0, true, "Lane 2 still queued")

  mockRel = 8192
  sStream:flush()
  eq(#sentLanes, 2, "Lane 2 resumed when cbPendingReliable dropped to 8192")
  eq(sentLanes[2].lane, 2)
  eq(sentLanes[2].unrl, false)
end)

-- ============================================================================
-- 4. Bug 1B: Oversized ev2 safe splitting with new strings (zero bin bad string id)
-- ============================================================================
test("6. Bug 1B: BinWire.encodeEv2Safe splits oversized ev2 with new strings without polluting strList", function()
  local enc = BinWire.newEncoder()
  local dec = BinWire.newDecoder()
  -- Prime room inst via keyframe snap
  local snap0 = Messages.snap2(1, 0.033, { name = "F_Combat01", inst = 3, exits = false, combat = true },
    { 0 }, {}, { false })
  assert(BinWire.decodeSnap(dec, BinWire.encodeSnap(enc, snap0)))
  local strCountBefore = #enc.strList

  -- Build an oversized ev2 batch with 80 brand-new unique clip/group/fx strings
  local evList = {}
  for i = 1, 80 do
    if i % 2 == 1 then
      evList[i] = { k = "anim", e = "3:1", clip = "UniqueClipName_" .. i .. "_LongAnimationToken", g = "Grp_" .. i }
    else
      evList[i] = { k = "fx", op = "create", name = "UniqueFxSpark_" .. i .. "_ParticleToken", x = i * 5, y = i * 3, a = (i * 7) % 360 }
    end
  end
  local evMsg = Messages.ev2(2, evList)

  -- Limit each chunk to 512 bytes to force many splits!
  local chunks, err = BinWire.encodeEv2Safe(enc, evMsg, 512)
  eq(err, nil, "encodeEv2Safe succeeded")
  assertTrue(type(chunks) == "table" and #chunks > 5, "split into multiple chunks: " .. tostring(chunks and #chunks))

  local decodedAll = {}
  for idx, chunk in ipairs(chunks) do
    assertTrue(#chunk <= 512, ("chunk %d exceeded 512 B: %d"):format(idx, #chunk))
    local decoded, derr = BinWire.decodeEv2(dec, chunk)
    eq(derr, nil, ("chunk %d decode error: %s"):format(idx, tostring(derr)))
    eq(decoded.tick, 2)
    for _, ev in ipairs(decoded.list) do
      decodedAll[#decodedAll + 1] = ev
    end
  end
  eq(#decodedAll, #evList, "all 80 events decoded across chunks")
  for i = 1, #evList do
    eq(decodedAll[i].k, evList[i].k)
    if evList[i].k == "anim" then
      eq(decodedAll[i].clip, evList[i].clip, "anim clip #" .. i)
      eq(decodedAll[i].g, evList[i].g, "anim group #" .. i)
    else
      eq(decodedAll[i].name, evList[i].name, "fx name #" .. i)
    end
  end
  eq(#enc.strList, #dec.strList, "encoder and decoder string tables stay bit-exact")
  assertTrue(#enc.strList > strCountBefore, "new strings committed cleanly")

  -- Failing oversized single event MUST NOT pollute enc.strList!
  local countPreFail = #enc.strList
  local badChunks, badErr = BinWire.encodeEv2Safe(enc, Messages.ev2(3, {
    { k = "anim", e = "3:1", clip = "NeverCommittedClip_" .. string.rep("X", 60) },
  }), 16)
  eq(badChunks, nil, "impossible single event rejected")
  assertTrue(type(badErr) == "string")
  eq(#enc.strList, countPreFail, "failed encodeEv2Safe left enc.strList unpolluted")
end)

-- ============================================================================
-- 5. Lane 1 Per-Peer ACKed-Baseline (K=32): 0%/5%/20% loss, 35-tick burst, MTU <= 1150 B
-- ============================================================================
test("7. Lane 1 Per-Peer ACKed-Baseline (K=32): 0%/5%/20% loss, 1..31 drop, 35-tick burst keyframe & unknown_baseline", function()
  local function worldStateAt(tick)
    local ents = {
      { key = 1, c = "hero", x = 100 + tick * 6.5, y = 200 - tick * 3.0, z = 0, vx = 195, vy = -90, a = (tick * 10) % 360, hp = 100, mhp = 100, al = true, tpEpoch = 0 },
      { key = 2, c = "unit", x = 400 + tick * 4.0, y = 250 + tick * 2.5, vx = 120, vy = 75, a = 180, hp = 80 - (tick % 10), mhp = 80, arm = 20, sh = 1, al = true },
      { key = 3, c = "proj", x = 300 + tick * 15.0, y = 220, vx = 450, vy = 0, a = 0 },
      { key = 4, c = "obj", x = 900, y = 500 },
    }
    if tick % 15 < 10 then
      ents[#ents + 1] = { key = 50 + math.floor(tick / 15), c = "unit", x = 500 + tick, y = 300, hp = 30, mhp = 30, al = true }
    end
    return { time = tick * NetBudget.SNAP_DT, roomInst = 4, focusX = 100 + tick * 6.5, focusY = 200 - tick * 3.0, entities = ents }
  end

  local function runLossRate(lossPct, seed)
    local rng = newRng(seed)
    local enc = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
    local dec = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
    local ackedTick = 0
    local delivered = 0

    for tick = 1, 150 do
      local st = worldStateAt(tick)
      local pkt, meta = BinWire.encodeDelta(enc, tick, st, ackedTick)
      assertTrue(#pkt <= NetBudget.LANE1_MAX_PACKET_BYTES, ("loss=%d%% tick=%d size=%d > 1150"):format(lossPct, tick, #pkt))
      if tick == 1 then eq(meta.isKeyframe, true, "first frame must be keyframe") end

      local dropped = (lossPct > 0) and (rng.int(1, 100) <= lossPct)
      if not dropped then
        local out, derr = BinWire.decodeDelta(dec, pkt)
        eq(derr, nil, ("loss=%d%% tick=%d decode error: %s"):format(lossPct, tick, tostring(derr)))
        eq(out.tick, tick)
        -- Hero pose matches exact 0.5u quantization
        eq(out.byKey[1].x, st.entities[1].x, "hero x exact")
        eq(out.byKey[1].y, st.entities[1].y, "hero y exact")
        eq(out.byKey[2].hp, st.entities[2].hp, "enemy hp exact")
        eq(out.byKey[2].arm, 20, "enemy armor exact")
        eq(out.byKey[2].sh, 1, "enemy shield exact")
        ackedTick = tick
        delivered = delivered + 1
      end
    end
    assertTrue(delivered >= 90, ("loss=%d%% delivered=%d"):format(lossPct, delivered))
  end

  runLossRate(0, 101)
  runLossRate(5, 202)
  runLossRate(20, 303)

  -- Consecutive drops of 1..31 packets recover in 1 delta; 35 consecutive drops (> K=32) auto-keyframe!
  local enc = BinWire.newPeerSnapCodec(32)
  local dec = BinWire.newPeerSnapCodec(32)
  local acked = 0

  -- Tick 1..5 delivered cleanly
  for tick = 1, 5 do
    local pkt = BinWire.encodeDelta(enc, tick, worldStateAt(tick), acked)
    local out = assert(BinWire.decodeDelta(dec, pkt))
    acked = out.tick
  end
  eq(acked, 5)

  -- Drop 31 consecutive packets (ticks 6..36): at tick 37, tick 5 is STILL inside K=32 ring!
  for tick = 6, 36 do
    local pkt = BinWire.encodeDelta(enc, tick, worldStateAt(tick), acked)
    assertTrue(#pkt <= NetBudget.LANE1_MAX_PACKET_BYTES)
  end
  local pkt37, meta37 = BinWire.encodeDelta(enc, 37, worldStateAt(37), acked)
  eq(meta37.isKeyframe, false, "31 consecutive drops still recovers via delta against tick 5")
  eq(meta37.baselineTick, 5)
  local out37, err37 = BinWire.decodeDelta(dec, pkt37)
  eq(err37, nil, "tick 37 decoded cleanly")
  eq(out37.byKey[1].x, worldStateAt(37).entities[1].x)
  acked = 37

  -- Now drop 35 consecutive packets (ticks 38..72 -> > K=32!): tick 73 MUST auto-emit keyframe!
  local droppedDelta70
  for tick = 38, 72 do
    local pkt = BinWire.encodeDelta(enc, tick, worldStateAt(tick), acked)
    assertTrue(#pkt <= NetBudget.LANE1_MAX_PACKET_BYTES)
    if tick == 70 then droppedDelta70 = pkt end
  end
  local pkt73, meta73 = BinWire.encodeDelta(enc, 73, worldStateAt(73), acked)
  eq(meta73.isKeyframe, true, "35 consecutive drops (> K=32) auto-emits independent keyframe")
  assertTrue(#pkt73 <= NetBudget.LANE1_MAX_PACKET_BYTES)
  local out73, err73 = BinWire.decodeDelta(dec, pkt73)
  eq(err73, nil, "auto-keyframe tick 73 decoded cleanly")
  eq(out73.isKeyframe, true)
  eq(out73.byKey[1].x, worldStateAt(73).entities[1].x)

  -- Unknown baseline test: forge a delta referencing baselineTick=99999 -> returns (nil, "unknown_baseline")
  local encOther = BinWire.newPeerSnapCodec(32)
  BinWire.encodeDelta(encOther, 99999, worldStateAt(1), 0)
  local deltaUnknown = BinWire.encodeDelta(encOther, 100000, worldStateAt(2), 99999)
  local decRes, decErr = BinWire.decodeDelta(dec, deltaUnknown)
  eq(decRes, nil, "unknown baseline must return nil")
  eq(decErr, "unknown_baseline", "exact error code unknown_baseline")
  -- Decoder remains intact after unknown_baseline!
  local pkt74 = BinWire.encodeDelta(enc, 74, worldStateAt(74), 73)
  local out74, err74 = BinWire.decodeDelta(dec, pkt74)
  eq(err74, nil, "decoder uncorrupted after unknown_baseline")
  eq(out74.tick, 74)
  assertTrue(droppedDelta70 ~= nil)
end)

test("8. Lane 1 Halo Priority x Relevance strictly caps packets <= 1150 B and defers distant entities", function()
  local enc = BinWire.newPeerSnapCodec(32)
  local dec = BinWire.newPeerSnapCodec(32)

  -- 120 entities: 1 hero + 1 nearby boss + 118 far low-priority obstacles/units
  local ents = {
    { key = 1, c = "hero", x = 0, y = 0, vx = 100, vy = 0, a = 0, hp = 100, mhp = 100, al = true },
    { key = 2, c = "unit", isBoss = true, x = 150, y = 0, vx = -50, vy = 0, a = 180, hp = 5000, mhp = 5000, arm = 500, sh = 2, al = true },
  }
  for i = 3, 120 do
    ents[i] = { key = i, c = "obj", x = 1500 + i * 25, y = 1200 + i * 15, hp = 10, mhp = 10 }
  end
  local st = { time = 1.0, roomInst = 9, focusX = 0, focusY = 0, entities = ents }

  local pkt1, meta1 = BinWire.encodeDelta(enc, 1, st, 0)
  assertTrue(#pkt1 <= NetBudget.LANE1_MAX_PACKET_BYTES, "packet1 strictly <= 1150 B: " .. #pkt1)
  eq(meta1.truncated, true, "120-entity keyframe must trigger Halo MTU truncation")
  assertTrue(meta1.deferredCount > 0, "distant entities deferred")
  local d1 = assert(BinWire.decodeDelta(dec, pkt1))
  assertTrue(d1.byKey[1] ~= nil, "Hero (highest priority) included first")
  assertTrue(d1.byKey[2] ~= nil, "Nearby Boss (second highest priority) included")

  -- Over next 5 ticks (with peer ACKing), deferred entities stream in with <= 1150 B per packet until all 120 present!
  local acked = 1
  local latest = d1
  for tick = 2, 10 do
    st.time = tick * NetBudget.SNAP_DT
    local pkt, meta = BinWire.encodeDelta(enc, tick, st, acked)
    assertTrue(#pkt <= NetBudget.LANE1_MAX_PACKET_BYTES, "tick " .. tick .. " <= 1150 B")
    latest = assert(BinWire.decodeDelta(dec, pkt))
    acked = tick
    if meta.deferredCount == 0 then break end
  end
  eq(#latest.entities, 120, "all 120 entities converged cleanly over subsequent ticks")
end)

-- ============================================================================
-- 6. D137 Boundary Protocol Schema Full Round-Trip & V-06 Visual Purge
-- ============================================================================
test("9. D137 unified boundary schema (Env + all 16+ primitives + M-02/M-03 + market_trade) round-trips identically", function()
  local envA = Messages.env(2, 3, 14, 5, 420, 12.75)
  eq(Messages.validateEnv(envA), true, "valid Env")
  eq(Messages.validateEnv({ seat = 0, seatGen = 1, roomInst = 1, tpEpoch = 0, viewTick = 0, clientTime = 0 }), false, "seat 0 rejected")
  eq(Messages.validateEnv({ seat = 1, seatGen = 0, roomInst = 1, tpEpoch = 0, viewTick = 0, clientTime = 0 }), false, "seatGen 0 rejected")
  eq(Messages.validateEnv({ seat = 1, seatGen = 1, roomInst = 1, tpEpoch = 0, viewTick = 0, clientTime = -1 }), false, "negative clientTime rejected")

  local samples = {
    Messages.ePose(envA, { x = 512.5, y = -230.25, z = 12, vx = 540, vy = -120, vz = 0, aimAngle = 45.5, mode = "sprint", ackSnapTick = 419 }),
    Messages.eAtkChargeStart(envA, { actionId = 1, weaponName = "WeaponSuitRanged", chargeStage = 1, origin = { x = 100, y = 200, z = 0 }, aimAngle = 90, targetPoint = { x = 400, y = 200 }, targetStack = { 101, 102, 101 }, markedTargetKeys = { 201 } }),
    Messages.eAtkChargeStage(envA, { actionId = 1, weaponName = "WeaponLob", chargeStage = 2, chargeValue = 0.875, targetPoint = { x = 350, y = 210 }, targetStack = { 101, 102 } }),
    Messages.eAtkFire(envA, { actionId = 1, weaponName = "WeaponDaggerBlink", chargeStage = 1, chargeValue = 1.0, isPerfectCharge = true, origin = { x = 100, y = 200, z = 0 }, aimAngle = 30, targetPoint = { x = 300, y = 250 }, targetStack = { 101 }, markedTargetKeys = { 301, 302 }, blinkLandingPose = { x = 290, y = 245, z = 0, angle = 30 } }),
    Messages.eAtkChargeCancel(envA, { actionId = 2, weaponName = "WeaponTorch" }),
    Messages.eAtkRelease(envA, { actionId = 2, weaponName = "WeaponAxeSpin" }),
    Messages.eAtkEarlyWindow(envA, { actionId = 3, weaponName = "WeaponTorch", triggerKind = "blink", windowStartSec = 12.75, windowEndSec = 13.05 }),
    Messages.eAtkLocomotionEnd(envA, { actionId = 4, weaponName = "WeaponBlink", blocked = false, continueSprint = true, canceled = false, endPose = { x = 420, y = 200, z = 0, angle = 15 } }),
    Messages.eHold(envA, { holdSeq = 7, channel = "sprint", pressed = true, reason = "auto_continue" }),
    Messages.eAimTarget(envA, { actionId = 5, targetPoint = { x = 800, y = 600 }, aimAngle = 122.5, markedTargetKeys = { 501, 502 } }),
    Messages.eHit(envA, {
      attackId = 1, hitSeq = 2, targetKey = 301, targetPos = { x = 295, y = 248 },
      weaponName = "WeaponDaggerThrow", sourceProjectile = "ProjectileDaggerThrow",
      projectileVolley = 4, distanceSquared = 810000, chargeMul = 1.5,
      effectArgs = { effectName = "BurnEffect", isVulnerability = true, modifier = 1.25, durationSec = 4.0, backstab = true },
    }),
    Messages.eHurt(envA, {
      hurtId = 9, producer = "client", sourceKey = 404, sourceActionSeq = 17,
      projKey = 8009, subHitIdx = 1, weaponName = "EnemyBoltWeapon", heroPos = { x = 512, y = -230 },
    }),
    Messages.eInteract(envA, { opId = 10, targetObjectId = 551001, interactKind = "garden_plant", heroPos = { x = 10, y = 20 }, itemName = "SeedMystery", amount = 1, multiMode = true }),
    Messages.eInteractResult(envA, { sessionId = 11, windowSeq = 2, targetObjectId = 551002, kind = "fishing", outcome = "success", inputTick = 420, harvestCount = 1 }),
    Messages.eHubClaim(envA, { opToken = 20, payload = { kind = "market_trade", mode = "sell_one", itemKey = "FishFCommon", slotIdx = 3 } }),
    Messages.eHubClaim(envA, { opToken = 21, payload = { kind = "market_trade", mode = "sell_all", itemKey = "FishFCommon", slotIdx = 3 } }),
    Messages.eHubClaim(envA, { opToken = 22, payload = { kind = "market_trade", mode = "buy", itemKey = "MetaFabric", slotIdx = 1 } }),
    Messages.eHubClaim(envA, { opToken = 23, payload = { kind = "shrine_lease", op = "acquire" } }),
    Messages.eHubClaim(envA, { opToken = 24, payload = { kind = "garden_plant", plotId = 7001, seedName = "SeedMystery", multiMode = false } }),
    Messages.eHubClaim(envA, { opToken = 25, payload = { kind = "cauldron_cook", recipeId = "WorldUpgradeMarket" } }),
    Messages.eHubClaim(envA, { opToken = 26, payload = { kind = "mailbox_order", orderId = "CharonPointsOrder1" } }),
    Messages.eHubClaim(envA, { opToken = 27, payload = { kind = "familiar_equip", familiarId = "FrogFamiliar" } }),
    Messages.eSeatUplink(envA, { version = 4, patch = { kind = "loadout", weapon = "WeaponDagger", aspect = "DaggerBlockAspect" } }),
    Messages.eSeatUplink(envA, { version = 5, patch = { kind = "arcana", layoutIdx = 1, cardStates = { ChannelSlowMetaUpgrade = true, BonusDodge = 3 } } }),
    Messages.eSeatUplink(envA, { version = 6, patch = { kind = "keepsake", traitId = "ForceZeusBoonKeepsake" } }),
    Messages.eSeatUplink(envA, { version = 7, patch = { kind = "familiar", familiarId = "CatFamiliar", costumeId = "CatCostumeDefault" } }),
    Messages.eSeatUplink(envA, { version = 8, patch = { kind = "narrative", lineId = "HecateFirstMeeting", choiceId = "ChoiceA" } }),
    Messages.eHeroForce(envA, { forceId = 30, vx = 1100, vy = -250, vz = 80, durationSec = 0.25, impulse = 1100, sourceKey = 9001 }),
    Messages.eRoomReady(envA),
    Messages.eExitVote(envA, { voteId = 31, op = "propose", doorId = 557401 }),
    Messages.eTalk(envA, { dlgId = 32, op = "choose", choiceIdx = 2 }),
    Messages.eBoonChoose(envA, { opToken = 33, choiceIdx = 1, reroll = false }),
    Messages.eSpellChoose(envA, { opToken = 34, spellIdx = 2 }),
    Messages.eTalentInvest(envA, { opToken = 35, col = 2, row = 3, payGold = true }),
    Messages.eShopOp(envA, { opToken = 36, shopKind = "surface", slotIdx = 1, op = "speedup" }),
    Messages.eCutscene(envA, { cutId = 37, op = "skip" }),
    Messages.eRunClearClose(envA, { clearId = 38 }),
    Messages.eHubBuy(envA, { buyId = 39, op = "confirm", itemName = "WorldUpgradeWellShops" }),
    Messages.eHubGift(envA, { opToken = 40, npcId = "NPC_Hecate_01", resourceName = "GiftPoints", amount = 1 }),
    Messages.eHubDepart(envA, { kind = "escape", doorId = 420947 }),
    Messages.eLeave(envA, { reason = "player_quit" }),
    Messages.room("F_Combat10", 14, true, "GeneratedF", { "WretchedThug", "Screamer", "Radiator" }, { exits = false, combat = true }),
  }

  for i, msg in ipairs(samples) do
    assertTrue(Messages.validateD137(msg), ("sample #%d (%s) validD137"):format(i, tostring(msg.t)))

    -- Codec round-trip
    local cBytes = Codec.encode(msg)
    local cDec, cErr = Codec.decode(cBytes)
    eq(cErr, nil, ("Codec decode #%d (%s)"):format(i, msg.t))
    local okC, whyC = deepEqual(msg, cDec)
    assertTrue(okC, ("Codec deepEqual #%d (%s): %s"):format(i, msg.t, tostring(whyC)))

    -- BinWire Lane 0 self-describing round-trip
    local bBytes, bErr = BinWire.encodeLane0Event(msg)
    eq(bErr, nil, ("BinWire Lane0 encode #%d (%s)"):format(i, msg.t))
    assertTrue(BinWire.isBinFrame(bBytes), "TAG_LANE0 recognized as bin frame")
    local bDec, bdErr = BinWire.decodeLane0Event(bBytes)
    eq(bdErr, nil, ("BinWire Lane0 decode #%d (%s)"):format(i, msg.t))
    local okB, whyB = deepEqual(msg, bDec)
    assertTrue(okB, ("BinWire Lane0 deepEqual #%d (%s): %s"):format(i, msg.t, tostring(whyB)))
  end

  -- snap2.room carries M-02 flipped + M-03 encounterName/encounterSpawns & rejects old visual intro/bnr/bgm
  local snapRoom = Messages.snap2(10, 0.33, {
    name = "F_Combat12", inst = 4, exits = false, combat = true,
    flipped = true, encounterName = "GeneratedF", encounterSpawns = { "Screamer", "Guard" },
  }, { 0 }, {}, { false })
  eq(Messages.validSnap2(snapRoom), true, "snap2 with M-02 flipped & M-03 encounter valid")

  -- V-06 visual purge checks
  eq(Messages.PRES_OPS, nil, "V-06: PRES_OPS purged")
  eq(Messages.validPresEvent, nil, "V-06: validPresEvent purged")
  eq(Messages.validRoomIntro, nil, "V-06: validRoomIntro purged")
  eq(Messages.validBanner, nil, "V-06: validBanner purged")
  eq(Messages.validBgm, nil, "V-06: validBgm purged")
  eq(Messages.validViewEvent({ k = "pres", op = "overhead", text = "X" }), false, "V-06: ev2 k=pres rejected")
  local badSnapVisual = Messages.snap2(10, 0.33, { name = "F_Combat12", inst = 4, exits = false, combat = true, bgm = { track = "/Music/X" } }, { 0 }, {}, { false })
  eq(Messages.validSnap2(badSnapVisual), false, "V-06: room.bgm rejected")

  -- Unified object enums between Messages and BinWire (all 8 states + 6 kinds)
  eq(#Messages.OBJECT_STATE_LIST, 8, "8 unified object states")
  eq(#Messages.OBJECT_KIND_LIST, 6, "6 unified object kinds")
  for _, stName in ipairs(Messages.OBJECT_STATE_LIST) do
    for _, subName in ipairs(Messages.OBJECT_KIND_LIST) do
      local ent = { k = "1:50", c = "obj", n = "TestObj", st = stName, sub = subName, x = 10, y = 20 }
      eq(Messages.validViewEntity(ent), true, "unified enum valid: " .. stName .. "/" .. subName)
    end
  end

  -- Invalid D137 rejections
  eq(Messages.validateD137(Messages.eHubClaim(envA, { opToken = 1, payload = { kind = "market_trade", mode = "sell_half", itemKey = "Fish" } })), false, "invalid market_trade mode rejected")
  eq(Messages.validateD137(Messages.eHurt(envA, { hurtId = 1, sourceKey = 1, sourceActionSeq = -1, subHitIdx = 0, weaponName = "W", heroPos = { x = 0, y = 0 } })), false, "negative sourceActionSeq rejected")
  eq(Messages.validateD137(Messages.eHit(envA, { attackId = 1, hitSeq = 1, targetKey = 1, targetPos = { x = 0, y = 0 }, weaponName = "W", chargeMul = 0 })), false, "zero chargeMul rejected")
end)

-- ============================================================================
-- 7. W4-A Production Hardening Regressions (Astra #1/#3/#4/#6/#7/#11, Opus F-1/F-7)
-- ============================================================================
test("10. W4-A Opus lane1_loss repro: drop tick 101 & late Lane 0 kf reorder keep SteamTransport alive, emit snap_resync_req & recover", function()
  local dt = NetBudget.SNAP_DT
  local function snapStateAt(tick)
    return {
      time = tick * dt,
      roomInst = 5,
      focusX = 100 + (tick - 100) * 10,
      focusY = 200,
      entities = {
        { k = "5:1", c = "hero", x = 100 + (tick - 100) * 10, y = 200, vx = 300, vy = 0, a = 0, hp = 90, mhp = 100, al = true },
      },
    }
  end

  local wire = {}
  local srvApi = {
    available = function() return true end,
    configure_lanes = function() return SteamTransport.EResultOK end,
    send_lane = function(_, bytes, lane, unreliable)
      wire[#wire + 1] = { bytes = bytes, lane = lane, unreliable = unreliable }
      return SteamTransport.EResultOK
    end,
    recv_messages = function() return {} end,
    close_connection = function() return true end,
  }

  local srv = assert(SteamTransport.attach(srvApi, 7, os.clock))
  local enc = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)

  -- Frame 1: Lane 0 keyframe @100 (TAG_LANE1 independent keyframe)
  local kf100, m100 = BinWire.encodeDelta(enc, 100, snapStateAt(100), 0)
  eq(m100.isKeyframe, true, "tick 100 is keyframe")
  assert(srv:sendEncoded("lane1_kf", kf100, 100, { lane = NetBudget.LANE_EVENT }))
  srv:flush()

  -- Frame 2: Lane 1 delta @101 (baseline=100)
  local d101, m101 = BinWire.encodeDelta(enc, 101, snapStateAt(101), 100)
  eq(m101.isKeyframe, false)
  assert(srv:sendEncoded("lane1_snap", d101, 101, { lane = NetBudget.LANE_SNAPSHOT }))
  srv:flush()

  -- Frame 3: Lane 1 delta @102 (baseline=101, will miss baseline if 101 dropped!)
  local d102_from101 = BinWire.encodeDelta(enc, 102, snapStateAt(102), 101)
  assert(srv:sendEncoded("lane1_snap", d102_from101, 102, { lane = NetBudget.LANE_SNAPSHOT }))
  srv:flush()

  -- Frame 4: Recovery keyframe @103 on Lane 0 + subsequent delta @104 (baseline=103) on Lane 1
  local kf103 = BinWire.encodeDelta(enc, 103, snapStateAt(103), 0)
  assert(srv:sendEncoded("lane1_kf", kf103, 103, { lane = NetBudget.LANE_EVENT }))
  srv:flush()
  local d104 = BinWire.encodeDelta(enc, 104, snapStateAt(104), 103)
  assert(srv:sendEncoded("lane1_snap", d104, 104, { lane = NetBudget.LANE_SNAPSHOT }))
  srv:flush()

  eq(#wire, 5, "5 wire frames generated")
  eq(wire[1].lane, NetBudget.LANE_EVENT)
  eq(wire[2].lane, NetBudget.LANE_SNAPSHOT)
  eq(wire[2].unreliable, true)
  assertTrue(#wire[2].bytes <= NetBudget.LANE1_MAX_PACKET_BYTES, "wire[2] <= 1150 B")
  assertTrue(#wire[3].bytes <= NetBudget.LANE1_MAX_PACKET_BYTES, "wire[3] <= 1150 B")

  local function runDelivery(order, label)
    local inbox = {}
    for _, idx in ipairs(order) do
      inbox[#inbox + 1] = { payload = wire[idx].bytes, lane = wire[idx].lane }
    end
    local uplink = {}
    local cliApi = {
      available = function() return true end,
      configure_lanes = function() return SteamTransport.EResultOK end,
      recv_messages = function()
        local out = inbox
        inbox = {}
        return out
      end,
      send_lane = function(_, bytes, lane, unreliable)
        uplink[#uplink + 1] = { bytes = bytes, lane = lane, unreliable = unreliable }
        return SteamTransport.EResultOK
      end,
      close_connection = function() return true end,
    }
    local cli = assert(SteamTransport.attach(cliApi, 9, os.clock))
    local items = cli:drain()
    cli:flush()
    eq(cli.closed, nil, label .. ": connection MUST stay alive (closed == nil)")
    return cli, items, uplink
  end

  -- Case A: Drop tick 101 ({1, 3}), then recover with {4, 5}
  local cliA, itemsA, upA = runDelivery({ 1, 3, 4, 5 }, "drop_tick_101")
  eq(cliA.droppedStaleSnaps, 1, "drop_tick_101: 1 stale delta dropped")
  eq(#itemsA, 3, "drop_tick_101: kf@100 + recovery kf@103 + delta@104 decoded")
  eq(itemsA[1].kind, "snap2")
  eq(itemsA[1].msg._lane1, true, "TAG_LANE1 decoded as snap2 with _lane1=true")
  eq(itemsA[1].msg.tick, 100)
  eq(itemsA[2].msg.tick, 103)
  eq(itemsA[3].msg.tick, 104)
  eq(itemsA[3].msg.ents[1].x, 140, "drop_tick_101: recovered entity pose exact")
  assertTrue(#upA >= 1, "drop_tick_101: auto-sent snap_resync_req")
  eq(upA[1].lane, NetBudget.LANE_EVENT, "snap_resync_req sent on Lane 0")
  eq(upA[1].unreliable, false, "snap_resync_req sent reliably")
  local reqA = assert(Codec.decode(upA[1].bytes:sub(5)))
  eq(reqA.t, "snap_resync_req")
  eq(reqA.reason, "unknown_baseline")

  -- Case B: Lane 0 keyframe @100 arrives LATE after Lane 1 delta @101 ({2, 1, 4, 5})
  local cliB, itemsB, upB = runDelivery({ 2, 1, 4, 5 }, "lane0_kf_late")
  eq(cliB.droppedStaleSnaps, 1, "lane0_kf_late: early delta@101 dropped safely")
  eq(#itemsB, 3, "lane0_kf_late: kf@100 + kf@103 + delta@104 decoded cleanly")
  eq(itemsB[1].msg.tick, 100)
  eq(itemsB[2].msg.tick, 103)
  eq(itemsB[3].msg.tick, 104)
  assertTrue(#upB >= 1, "lane0_kf_late: auto-sent snap_resync_req")
  local reqB = assert(Codec.decode(upB[1].bytes:sub(5)))
  eq(reqB.t, "snap_resync_req")
  eq(reqB.reason, "unknown_baseline")

  -- Case C: Legacy TAG_SNAP delta mismatch (exact Opus reproducer sequence) also never closes!
  local legacyEnc = BinWire.newEncoder()
  local function snapMsgAt(step)
    return Messages.snap2(100 + step, 10 + step * dt,
      { name = "F_Combat10", inst = 5, exits = false, combat = true },
      { 10 + step, 0 },
      { { k = "5:1", id = 40001, c = "hero", n = "HeroUnit", s = 1, x = 100 + step * 10, y = 200, a = 0, hp = 90, mhp = 100, al = true } },
      { { hp = 90, mhp = 100, mp = 50, mmp = 100 }, false },
      { "P1", false })
  end
  local s0 = BinWire.encodeSnap(legacyEnc, snapMsgAt(0))
  local s1 = BinWire.encodeSnap(legacyEnc, snapMsgAt(1))
  local s2 = BinWire.encodeSnap(legacyEnc, snapMsgAt(2))
  local s3kf = BinWire.encodeSnap(legacyEnc, snapMsgAt(3), true)
  local function frame4(b)
    local n = #b
    return string.char(math.floor(n / 16777216), math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) .. b
  end
  local legInbox = {
    { payload = frame4(s1), lane = NetBudget.LANE_SNAPSHOT }, -- delta arrives before kf
    { payload = frame4(s0), lane = NetBudget.LANE_EVENT },    -- kf arrives late
    { payload = frame4(s2), lane = NetBudget.LANE_SNAPSHOT }, -- delta 102 expects 101
    { payload = frame4(s3kf), lane = NetBudget.LANE_EVENT },  -- resync kf 103
  }
  local legUp = {}
  local legCli = assert(SteamTransport.attach({
    available = function() return true end,
    configure_lanes = function() return SteamTransport.EResultOK end,
    recv_messages = function() local o = legInbox; legInbox = {}; return o end,
    send_lane = function(_, bytes, lane, unrl) legUp[#legUp + 1] = { bytes = bytes, lane = lane, unrl = unrl }; return 1 end,
    close_connection = function() return true end,
  }, 11, os.clock))
  local legItems = legCli:drain()
  legCli:flush()
  eq(legCli.closed, nil, "TAG_SNAP delta loss/reorder MUST NOT close connection")
  eq(legCli.droppedStaleSnaps, 2, "both stale TAG_SNAP deltas dropped cleanly")
  eq(#legItems, 2, "kf@100 and resync kf@103 decoded cleanly")
  eq(legItems[1].msg.tick, 100)
  eq(legItems[2].msg.tick, 103)
  assertTrue(#legUp >= 1, "TAG_SNAP mismatch emitted snap_resync_req")
end)

test("11. W4-A Lane 1 1150 B framed MTU hard check (1147 B payload rejected, Halo-truncated send_lane <= 1150 B)", function()
  local sentSizes = {}
  local api = {
    available = function() return true end,
    configure_lanes = function() return SteamTransport.EResultOK end,
    send_lane = function(_, bytes, lane, unreliable)
      sentSizes[#sentSizes + 1] = { len = #bytes, lane = lane, unreliable = unreliable }
      return SteamTransport.EResultOK
    end,
    close_connection = function() return true end,
  }
  local st = assert(SteamTransport.attach(api, 21, os.clock))

  -- 1147 B payload + 4 B header = 1151 B -> MUST be hard-rejected (even with allowOversize = true)
  local ok1147, err1147 = st:sendEncoded("lane1_snap", string.rep("A", 1147), 1, { lane = NetBudget.LANE_SNAPSHOT })
  eq(ok1147, nil, "SteamTransport Lane 1 rejects 1147 B payload (1151 B framed)")
  eq(err1147, "lane1 packet exceeds mtu")
  local okBypass, errBypass = st:sendEncoded("lane1_snap", string.rep("A", 1147), 2, { lane = NetBudget.LANE_SNAPSHOT, allowOversize = true })
  eq(okBypass, nil, "SteamTransport Lane 1 rejects allowOversize bypass")
  eq(errBypass, "lane1 packet exceeds mtu")

  -- 1146 B payload + 4 B header = 1150 B -> exact ceiling accepted
  local ok1146, framed1146 = st:sendEncoded("lane1_snap", string.rep("B", 1146), 3, { lane = NetBudget.LANE_SNAPSHOT })
  eq(ok1146, true, "1146 B payload (1150 B framed) accepted")
  eq(framed1146, 1150)
  st:flush()
  eq(sentSizes[#sentSizes].len, 1150, "exact 1150 B wire frame sent")

  -- Halo-truncated BinWire.encodeDelta with 150 entities -> framed wire size strictly <= 1150 B
  local enc = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
  local ents = {
    { k = "9:1", c = "hero", x = 0, y = 0, vx = 200, vy = 0, a = 0, hp = 100, mhp = 100, al = true },
  }
  for i = 2, 150 do
    ents[i] = { k = "9:" .. i, c = "unit", x = 100 + i * 20, y = 50 + i * 10, hp = 50, mhp = 50, al = true }
  end
  local pkt, meta = BinWire.encodeDelta(enc, 10, { time = 1.0, roomInst = 9, focusX = 0, focusY = 0, entities = ents }, 0)
  assertTrue(#pkt <= NetBudget.LANE1_MAX_PACKET_BYTES - 4, "encodeDelta payload <= 1146 B, got " .. #pkt)
  eq(meta.truncated, true, "Halo truncation engaged")
  local okHalo, framedHalo = st:sendEncoded("lane1_snap", pkt, 10, { lane = NetBudget.LANE_SNAPSHOT })
  eq(okHalo, true, "Halo-truncated packet accepted on Lane 1")
  assertTrue(framedHalo <= NetBudget.LANE1_MAX_PACKET_BYTES, "framed size <= 1150 B")
  st:flush()
  assertTrue(sentSizes[#sentSizes].len <= NetBudget.LANE1_MAX_PACKET_BYTES, "actual send_lane bytes <= 1150 B: " .. sentSizes[#sentSizes].len)
end)

test("12. W4-A Steam UnreliableNoDelay k_EResultIgnored consumes stale Lane 1 frame and keeps connection alive", function()
  local returnVal = SteamTransport.EResultIgnored
  local calls = 0
  local api = {
    available = function() return true end,
    configure_lanes = function() return SteamTransport.EResultOK end,
    send_lane = function(_, _, lane, unreliable)
      calls = calls + 1
      if lane == NetBudget.LANE_SNAPSHOT and unreliable then
        return returnVal
      end
      return SteamTransport.EResultOK
    end,
    close_connection = function() return true end,
  }
  local st = assert(SteamTransport.attach(api, 31, os.clock))
  eq(SteamTransport.EResultIgnored, 29, "EResultIgnored matches Steamworks k_EResultIgnored = 29")

  -- Positive 29, negative -29, and string "ignored" all consume stale frame without closing
  for idx, rv in ipairs({ SteamTransport.EResultIgnored, -SteamTransport.EResultIgnored, "ignored" }) do
    returnVal = rv
    assert(st:sendEncoded("lane1_snap", string.rep("S", 32), idx, { lane = NetBudget.LANE_SNAPSHOT }))
    st:flush()
    eq(st.closed, nil, "k_EResultIgnored variant " .. tostring(rv) .. " MUST NOT close stream")
    eq(st:lanePending(NetBudget.LANE_SNAPSHOT), 0, "stale Lane 1 frame consumed")
    eq(st.lane1IgnoredCount, idx, "lane1IgnoredCount telemetry incremented")
  end

  -- Subsequent OK send still works normally on the same alive connection
  returnVal = SteamTransport.EResultOK
  assert(st:sendEncoded("lane1_snap", string.rep("K", 32), 4, { lane = NetBudget.LANE_SNAPSHOT }))
  st:flush()
  eq(st.closed, nil)
  eq(calls, 4)
end)

test("13. W4-A BinWire.encodeEv2Safe is 100% atomic across multi-chunk batches on failure (0 strList pollution)", function()
  local enc = BinWire.newEncoder()
  local dec = BinWire.newDecoder()
  local snap0 = Messages.snap2(1, 0.033, { name = "F_Combat01", inst = 3, exits = false, combat = true },
    { 0 }, {}, { false })
  assert(BinWire.decodeSnap(dec, BinWire.encodeSnap(enc, snap0)))
  local strCountBefore = #enc.strList

  -- Astra #11 / Opus F-7 exact repro: 32 B limit, short clip (fits in chunk 1) followed by
  -- oversized clip (exceeds 32 B in chunk 2) -> MUST fail with ZERO strings committed!
  local badChunks, badErr = BinWire.encodeEv2Safe(enc, Messages.ev2(2, {
    { k = "anim", e = "3:1", clip = "ShortClipA" },
    { k = "anim", e = "3:1", clip = "TooLongSingleEventClip_" .. string.rep("Q", 40) },
  }), 32)
  eq(badChunks, nil, "oversized second event fails batch")
  eq(badErr, "single event exceeds maxBytes")
  eq(#enc.strList, strCountBefore, "ZERO strList pollution after multi-chunk failure")
  eq(enc.strToId["ShortClipA"], nil, "ShortClipA NOT committed to enc.strToId")

  -- Follow-up valid multi-chunk batch reusing a string across chunks decodes bit-exact!
  local goodChunks, goodErr = BinWire.encodeEv2Safe(enc, Messages.ev2(3, {
    { k = "anim", e = "3:1", clip = "ShortClipA" },
    { k = "anim", e = "3:1", clip = "ShortClipA" },
    { k = "anim", e = "3:1", clip = "ShortClipB" },
  }), 28)
  eq(goodErr, nil, "valid multi-chunk batch succeeded: " .. tostring(goodErr))
  assertTrue(#goodChunks >= 2, "split into >= 2 chunks")
  local got = {}
  for _, c in ipairs(goodChunks) do
    local d, derr = BinWire.decodeEv2(dec, c)
    eq(derr, nil, "chunk decoded cleanly: " .. tostring(derr))
    for _, ev in ipairs(d.list) do got[#got + 1] = ev.clip end
  end
  eq(#got, 3)
  eq(got[1], "ShortClipA")
  eq(got[2], "ShortClipA")
  eq(got[3], "ShortClipB")
  eq(#enc.strList, #dec.strList, "encoder & decoder strList match bit-for-bit")
end)

test("14. W4-A welcome.generation, room.challengeEncounterName, Client Lane 1 ackSnapTick & resync integration", function()
  -- 14a. Messages.welcome(generation) & Messages.validWelcome round-trip
  local wDefault = Messages.welcome(1, 4, BinWire.VERSION)
  eq(wDefault.generation, 1, "welcome defaults generation to 1")
  eq(Messages.validWelcome(wDefault), true)
  local wGen3 = Messages.welcome(2, 4, BinWire.VERSION, 3)
  eq(wGen3.generation, 3)
  eq(Messages.validWelcome(wGen3), true)
  local wDec = assert(Codec.decode(Codec.encode(wGen3)))
  eq(wDec.generation, 3, "welcome.generation Codec round-trip exact")
  eq(Messages.validWelcome(wDec), true)
  eq(Messages.validWelcome(Messages.welcome(2, 4, BinWire.VERSION, 0)), false, "generation=0 rejected")

  -- 14b. Messages.room & snap2.room challengeEncounterName round-trip
  local roomMsg = Messages.room("F_Combat12", 8, true, "GeneratedF", { "Screamer" }, {
    exits = false, combat = true, challengeEncounterName = "TimeChallengeF",
  })
  eq(roomMsg.challengeEncounterName, "TimeChallengeF")
  eq(Messages.validRoom(roomMsg), true, "Messages.validRoom accepts challengeEncounterName")
  local rCodec = assert(Codec.decode(Codec.encode(roomMsg)))
  eq(rCodec.challengeEncounterName, "TimeChallengeF")
  local rBin = assert(BinWire.decodeLane0Event(assert(BinWire.encodeLane0Event(roomMsg))))
  eq(rBin.challengeEncounterName, "TimeChallengeF")
  local snapWithChal = Messages.snap2(10, 0.33, {
    name = "F_Combat12", inst = 8, exits = false, combat = true,
    flipped = true, encounterName = "GeneratedF", challengeEncounterName = "TimeChallengeF",
    encounterSpawns = { "Screamer" },
  }, { 0, 0 }, {}, { false, false })
  eq(Messages.validSnap2(snapWithChal), true, "snap2.room accepts challengeEncounterName")

  -- 14c. Messages.snapResyncReq round-trip & Lane 0 routing
  local rreq = Messages.snapResyncReq("unknown_baseline")
  eq(rreq.t, "snap_resync_req")
  eq(rreq.reason, "unknown_baseline")
  eq(Messages.D137_LANE["snap_resync_req"], NetBudget.LANE_EVENT, "snap_resync_req routes to Lane 0")
  eq(Messages.validateD137(rreq), true)
  local rreqBin = assert(BinWire.decodeLane0Event(assert(BinWire.encodeLane0Event(rreq))))
  eq(rreqBin.t, "snap_resync_req")
  eq(rreqBin.reason, "unknown_baseline")

  -- 14d. Client end-to-end: welcome.generation -> Predictor, room.challengeEncounterName -> view.roomMeta,
  --      TAG_LANE1 -> View.snapshot + ackSnapTick stamped on E_POSE, unknown_baseline -> Lane 0 snap_resync_req
  local inbox = {}
  local sentLog = {}
  local now = 10.0
  local steamApi = {
    available = function() return true end,
    connect_p2p = function() return 555 end,
    configure_lanes = function() return SteamTransport.EResultOK end,
    poll_connections = function()
      return { { conn = 555, state = SteamTransport.STATE_CONNECTED } }
    end,
    recv_messages = function()
      local out = inbox
      inbox = {}
      return out
    end,
    send_lane = function(_, bytes, lane, unreliable)
      sentLog[#sentLog + 1] = { bytes = bytes, lane = lane, unreliable = unreliable }
      return SteamTransport.EResultOK
    end,
    close_connection = function() return true end,
  }
  local view = View.new()
  local cli = assert(Client.connectSteam(steamApi, "76561198012345678", 0, "Guest2", view, 5, function() return now end))
  local pred = Predictor.new({ seat = 2, seatGen = 1, roomInst = 1 })
  cli.predictor = pred

  local function frameBytes(raw)
    local n = #raw
    return string.char(math.floor(n / 16777216), math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) .. raw
  end

  -- Connect & receive welcome(seat=2, maxPlayers=2, bin=1, generation=3) + room(challengeEncounterName)
  inbox[#inbox + 1] = { payload = frameBytes(Codec.encode(Messages.welcome(2, 2, BinWire.VERSION, 3))), lane = 0 }
  inbox[#inbox + 1] = { payload = frameBytes(Codec.encode(roomMsg)), lane = 0 }
  local accepted, err = cli:poll()
  eq(err, nil)
  assertTrue(#accepted == 2)
  eq(cli.seatGeneration, 3, "Client saved welcome.generation=3")
  eq(view.seatGeneration, 3, "view received seatGeneration=3")
  eq(pred.seatGen, 3, "predictor synced seatGen=3 on welcome")
  eq(pred.roomInst, 8, "predictor synced roomInst=8 on room")
  eq(view.roomMeta.challengeEncounterName, "TimeChallengeF", "view.roomMeta carries challengeEncounterName")

  -- Deliver TAG_LANE1 keyframe @200 + delta with unknown_baseline @202 -> Client stays alive,
  -- updates ackedSnapTick=200, emits snap_resync_req on Lane 0, and stamps ackSnapTick=200 on E_POSE!
  local enc = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
  local st200 = {
    time = 20.0, roomInst = 8, focusX = 120, focusY = 240,
    entities = { { k = "8:1", c = "hero", x = 120, y = 240, vx = 0, vy = 0, a = 0, hp = 100, mhp = 100, al = true } },
  }
  local st201 = {
    time = 20.033, roomInst = 8, focusX = 130, focusY = 240,
    entities = { { k = "8:1", c = "hero", x = 130, y = 240, vx = 300, vy = 0, a = 0, hp = 100, mhp = 100, al = true } },
  }
  local st202 = {
    time = 20.066, roomInst = 8, focusX = 140, focusY = 240,
    entities = { { k = "8:1", c = "hero", x = 140, y = 240, vx = 300, vy = 0, a = 0, hp = 100, mhp = 100, al = true } },
  }
  local p200 = BinWire.encodeDelta(enc, 200, st200, 0)
  local _ = BinWire.encodeDelta(enc, 201, st201, 200)
  local p202 = BinWire.encodeDelta(enc, 202, st202, 201) -- references dropped 201!

  inbox[#inbox + 1] = { payload = frameBytes(p200), lane = 0 }
  inbox[#inbox + 1] = { payload = frameBytes(p202), lane = 1 }
  local acc2, err2 = cli:poll()
  eq(err2, nil, "Client stayed alive after unknown_baseline")
  eq(cli.transport.closed, nil)
  eq(#acc2, 1, "kf@200 applied into View")
  eq(cli.ackedSnapTick, 200, "ackedSnapTick updated to 200")
  eq(pred.ackSnapTick, 200, "predictor ackSnapTick synced to 200")
  eq(cli.snapResyncSent, 1, "Client emitted 1 snap_resync_req on Lane 0")

  -- Verify snap_resync_req went over Lane 0 reliably
  local lastSent = sentLog[#sentLog]
  eq(lastSent.lane, NetBudget.LANE_EVENT, "Client snap_resync_req on Lane 0")
  eq(lastSent.unreliable, false)
  local decodedResync = assert(Codec.decode(lastSent.bytes:sub(5)))
  eq(decodedResync.t, "snap_resync_req")
  eq(decodedResync.reason, "unknown_baseline")

  -- Send E_POSE via sendBoundaries with ackSnapTick=0 -> Client stamps latest ackSnapTick=200!
  local pose = Messages.ePose(Messages.env(2, 3, 8, 0, 200, now), { x = 120, y = 240, ackSnapTick = 0 })
  assert(cli:sendBoundaries({ pose }))
  local poseWire = sentLog[#sentLog]
  eq(poseWire.lane, NetBudget.LANE_SNAPSHOT)
  local decodedPose = assert(Codec.decode(poseWire.bytes:sub(5)))
  eq(decodedPose.t, "E_POSE")
  eq(decodedPose.ackSnapTick, 200, "Client:sendBoundaries stamped latest ackSnapTick=200")
end)

print(("d137_net_3lane: %d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
