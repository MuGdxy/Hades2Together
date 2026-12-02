-- D074 / D076 netflow scheduling tests for src/authority/hub_stream.lua:
--   1. D074 atomicity & digest integrity across background preemption + deferred resume
--   2. Urgent sync-point commit latency strictly below FIFO baseline with strict token-bucket cap
--   3. 4-seat shared world unit encode/digest deduplication cache hit rate & byte savings
--   4. Multi-seat aggregate bandwidth urgency-fair allocation (Stream.allocateBudgets)
--   5. nack full-stream recovery, hot-reload legacy state compatibility & Stream.line metrics
--
--   texlua tests/hub_stream_flow.lua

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

local Stream = env.import("authority/hub_stream.lua")
local HubLocal = env.import("client/hub_local.lua")
local GraphCodec = env.import("gameplay/value_graph.lua")
local Migrate = env.import("migrate.lua")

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

-- Helper: encode a GameState + CurrentRun view the same way hack/hub_mode.lua does.
local function makeCodec(view)
  local function names()
    local list = {}
    for k in pairs(view.GameState) do list[#list + 1] = "G." .. k end
    table.sort(list)
    list[#list + 1] = "R"
    return list
  end
  local function encode(name)
    if name == "R" then return GraphCodec.encode({ value = view.CurrentRun }) end
    local k = name:sub(3)
    if view.GameState[k] == nil then return nil end
    return GraphCodec.encode({ value = view.GameState[k] })
  end
  return names, encode
end

-- ---------------------------------------------------------------------------
-- 1. D074 atomicity & digest integrity under mid-flight background preemption
-- ---------------------------------------------------------------------------
test("preemption: urgent commit preempts mid-flight background warmup with 0 nacks and full D074 atomicity", function()
  local st = Stream.new()
  local guest = HubLocal.new()
  local receipts = {}
  guest.send = function(msg) receipts[#receipts + 1] = msg end

  local view = {
    GameState = {
      GardenPlots = { plot1 = "seeded" },
      RunHistory = { blob = string.rep("A", 120 * 1024) },
    },
    CurrentRun = { Hero = { IsDead = true } },
  }
  local names, encode = makeCodec(view)

  -- Initial baseline commit so guest has a complete staged copy (v = 1).
  Stream.commitNow(st, names(), encode, { kind = "entry", map = "Hub_Main" }, 0)
  local now = 0
  for _ = 1, 80 do
    now = now + 0.05
    for _, msg in ipairs(Stream.take(st, 64 * 1024, now, 0.05)) do
      assert(HubLocal.receive(guest, msg, now) ~= false, "receive " .. msg.t)
    end
  end
  eq(guest.ready and guest.ready.id, 1, "baseline committed")
  eq(guest.nacks, 0, "no nacks on baseline")
  eq(st.completedV, 1, "completedV tracked")

  -- Start a large background warmup (200 KB RunHistory update) -> v = 2.
  view.GameState.RunHistory.blob = string.rep("B", 200 * 1024)
  eq(Stream.scan(st, names, encode, 1e9, now, 0, { priority = Stream.PRIORITY.BACKGROUND }), 2, "bg version 2")

  -- Send only 4 steps (~12.8 KB) of v = 2 so v = 2 is mid-flight on the guest (st.open.v == 2).
  for _ = 1, 4 do
    now = now + 0.05
    for _, msg in ipairs(Stream.take(st, 64 * 1024, now, 0.05)) do
      assert(HubLocal.receive(guest, msg, now) ~= false)
    end
  end
  assert(guest.open and guest.open.v == 2, "guest has incomplete background version 2 open")
  eq(guest.ready.id, 1, "D074: uncommitted bg version 2 is invisible")

  -- Now an urgent small world claim (GardenPlots) arrives while ~188 KB of v = 2 remain!
  view.GameState.GardenPlots.plot1 = "harvested"
  local commitAskedAt = now
  local cv = Stream.commitNow(st, { "G.GardenPlots" }, encode,
    { kind = "reinstall", part = "world", map = "Hub_Main" }, commitAskedAt, true,
    { priority = Stream.PRIORITY.COMMIT, deadline = commitAskedAt + 0.5 })
  eq(cv, 3, "preempting urgent commit is v = 3")
  assert(st.prioReorders >= 1, "preemption counted in prioReorders")

  -- Step at 64 KB/s until v = 3 commits on the guest.
  local commitDoneAt
  for _ = 1, 20 do
    now = now + 0.05
    for _, msg in ipairs(Stream.take(st, 64 * 1024, now, 0.05)) do
      assert(HubLocal.receive(guest, msg, now) ~= false)
    end
    if guest.ready and guest.ready.id == 3 and not commitDoneAt then
      commitDoneAt = now
      Stream.ack(st, 3, now)
      break
    end
  end
  assert(commitDoneAt ~= nil, "urgent commit v = 3 arrived promptly")
  local latencyMs = (commitDoneAt - commitAskedAt) * 1000
  -- Without preemption, ~188 KB at 64 KB/s would take ~2937 ms; with preemption it takes <= 300 ms!
  assert(latencyMs <= 300, "urgent commit latency must be <= 300 ms, got " .. latencyMs)
  eq(guest.nacks, 0, "0 nacks after preemption")
  eq(guest.errors, 0, "0 stray/protocol errors")
  eq(guest.ready.value.GameState.GardenPlots.plot1, "harvested", "urgent world state visible")
  -- Background RunHistory was still the old committed 'A' at commit v = 3 (atomic!)
  eq(guest.ready.value.GameState.RunHistory.blob:sub(1, 1), "A", "bg warmup not prematurely folded")

  -- Continue draining: the deferred background version (RunHistory 'B') resumes automatically as v = 4!
  for _ = 1, 100 do
    now = now + 0.05
    for _, msg in ipairs(Stream.take(st, 64 * 1024, now, 0.05)) do
      assert(HubLocal.receive(guest, msg, now) ~= false)
    end
  end
  eq(guest.stagedV, 4, "deferred background version 4 folded cleanly after urgent commit")
  eq(guest.nacks, 0, "0 nacks after deferred background finished")
  eq(guest.ready.id, 3, "D074: deferred v = 4 stays invisible until a commit")
  assert(st.peak <= 64 * 1024 + Stream.CHUNK + 256, "peak bandwidth within token bucket: " .. st.peak)
end)

-- ---------------------------------------------------------------------------
-- 2. Priority / deadline ordering within a cycle & FIFO comparison
-- ---------------------------------------------------------------------------
test("priority ordering: urgent/short-deadline units scanned and chunked before background warmup", function()
  local st = Stream.new()
  local state = {
    ["G.BigBg"] = string.rep("x", 16000),
    ["G.Urgent"] = "small-urgent",
    ["G.Medium"] = string.rep("m", 2000),
  }
  local function names() return { "G.BigBg", "G.Medium", "G.Urgent" } end
  local function encode(k) return state[k] end

  Stream.setPolicy(st, {
    ["G.BigBg"] = { priority = Stream.PRIORITY.BACKGROUND, deadline = 20.0 },
    ["G.Medium"] = { priority = Stream.PRIORITY.DELTA, deadline = 5.0 },
    ["G.Urgent"] = { priority = Stream.PRIORITY.COMMIT, deadline = 0.5 },
  })
  -- Small CPU budget (500 bytes): urgent unit MUST be scanned first in step 1!
  local scannedOrder = {}
  local function trackingEncode(k)
    scannedOrder[#scannedOrder + 1] = k
    return encode(k)
  end
  eq(Stream.scan(st, names, trackingEncode, 500, 0, 1), nil, "step 1 scans urgent + medium")
  eq(scannedOrder[1], "G.Urgent", "urgent scanned first")
  eq(Stream.scan(st, names, trackingEncode, 1e9, 0.05, 1), 1, "step 2 finishes cycle")
  eq(scannedOrder[2], "G.Medium", "medium scanned second")
  eq(scannedOrder[3], "G.BigBg", "background scanned last")
  assert(st.prioReorders >= 1, "reordering recorded")

  -- Verify chunk emission order in queue: manifest -> G.Urgent -> G.Medium -> G.BigBg
  local out = {}
  while st.queue[1] do
    for _, m in ipairs(Stream.take(st, 1e9, 0.1, 1)) do out[#out + 1] = m end
  end
  eq(out[1].t, "hubVersion", "manifest first")
  eq(out[2].unit, "G.Urgent", "urgent chunk emitted first")
  eq(out[3].unit, "G.Medium", "medium chunk emitted second")
  eq(out[4].unit, "G.BigBg", "background chunks emitted last")
end)

-- ---------------------------------------------------------------------------
-- 3. 4-seat shared world unit encoding deduplication cache
-- ---------------------------------------------------------------------------
test("shared cache: 4 seats encode shared world units once per epoch while keeping personal units isolated", function()
  local cache = Stream.newSharedCache()
  local sharedWorld = {
    ["G.RunHistory"] = string.rep("W", 40 * 1024),
    ["G.WorldUpgrades"] = string.rep("U", 20 * 1024),
    ["G.GardenPlots"] = string.rep("G", 10 * 1024),
  }
  local sharedSet = { ["G.RunHistory"] = true, ["G.WorldUpgrades"] = true, ["G.GardenPlots"] = true }
  local encodeCalls = {}

  local streams = {}
  for seat = 1, 4 do
    streams[seat] = Stream.new()
    streams[seat].sharedCache = cache
  end

  -- Epoch 1: all 4 seats scan the 3 shared world units + their own 10 KB personal unit.
  Stream.sharedCacheTick(cache, 1)
  for seat = 1, 4 do
    local personalText = ("seat-%d:"):format(seat) .. string.rep("P", 10 * 1024)
    local function names() return { "G.GardenPlots", "G.Resources", "G.RunHistory", "G.WorldUpgrades" } end
    local function encode(k)
      encodeCalls[k] = (encodeCalls[k] or 0) + 1
      if k == "G.Resources" then return personalText end
      return sharedWorld[k]
    end
    eq(Stream.scan(streams[seat], names, encode, 1e9, 0, 1, { isShared = sharedSet }), 1, "seat " .. seat .. " v1")
  end

  -- Each shared unit encoded ONLY ONCE across 4 seats; personal unit encoded 4 times!
  eq(encodeCalls["G.RunHistory"], 1, "RunHistory encoded once")
  eq(encodeCalls["G.WorldUpgrades"], 1, "WorldUpgrades encoded once")
  eq(encodeCalls["G.GardenPlots"], 1, "GardenPlots encoded once")
  eq(encodeCalls["G.Resources"], 4, "personal Resources encoded once per seat")

  eq(cache.misses, 3, "3 shared misses on seat 1")
  eq(cache.hits, 9, "9 shared hits across seats 2..4")
  eq(cache.savedBytes, 3 * 70 * 1024, "210 KB of redundant encoding saved")
  eq(streams[1].cacheHits, 0, "seat 1 populated cache")
  for seat = 2, 4 do
    eq(streams[seat].cacheHits, 3, "seat " .. seat .. " cacheHits")
    eq(streams[seat].encodeSavedBytes, 70 * 1024, "seat " .. seat .. " encodeSavedBytes")
  end
  -- Every seat got the exact same digest for shared units, and distinct digests for personal units.
  for seat = 2, 4 do
    eq(streams[seat].digests["G.RunHistory"], streams[1].digests["G.RunHistory"], "same world digest")
    assert(streams[seat].digests["G.Resources"] ~= streams[1].digests["G.Resources"], "distinct personal digest")
  end

  -- Epoch 2: mutate GardenPlots and advance cache epoch -> freshly encoded once for all 4 seats.
  sharedWorld["G.GardenPlots"] = string.rep("H", 10 * 1024)
  Stream.sharedCacheTick(cache, 2)
  for seat = 1, 4 do
    Stream.take(streams[seat], 1e9, 1, 1) -- drain v1
    local function encode(k)
      encodeCalls[k] = (encodeCalls[k] or 0) + 1
      if k == "G.Resources" then return ("seat-%d:"):format(seat) .. string.rep("P", 10 * 1024) end
      return sharedWorld[k]
    end
    Stream.commitNow(streams[seat], { "G.GardenPlots" }, encode,
      { kind = "reinstall", part = "world", map = "Hub_Main" }, 2, true, { isShared = sharedSet })
  end
  eq(encodeCalls["G.GardenPlots"], 2, "GardenPlots freshly encoded once in epoch 2")
end)

-- ---------------------------------------------------------------------------
-- 4. Multi-seat aggregate bandwidth urgency-fair quota
-- ---------------------------------------------------------------------------
test("allocateBudgets: urgency-weighted water-filling respects per-seat and aggregate caps", function()
  local streams = { Stream.new(), Stream.new(), Stream.new(), Stream.new() }
  -- Seat 1 has an urgent commit; Seats 2-4 have background warmup.
  Stream.commitNow(streams[1], { "G.A" }, function() return string.rep("a", 16000) end,
    { kind = "reinstall", part = "world", map = "Hub_Main" }, 10, true,
    { priority = Stream.PRIORITY.COMMIT, deadline = 10.5 })
  for s = 2, 4 do
    Stream.scan(streams[s], function() return { "G.Bg" } end, function() return string.rep("b", 40000) end,
      1e9, 10, 1, { priority = Stream.PRIORITY.BACKGROUND, deadline = 30.0 })
  end

  local totalCap = 192 * 1024
  local perSeatCap = 64 * 1024
  local alloc = Stream.allocateBudgets(streams, totalCap, perSeatCap, 10.0)
  local sum = 0
  for s = 1, 4 do
    assert(alloc[s] >= 0 and alloc[s] <= perSeatCap + 1e-6, "per-seat cap seat " .. s)
    sum = sum + alloc[s]
  end
  assert(sum <= totalCap + 1e-3, "aggregate cap respected: " .. sum)
  assert(alloc[1] > alloc[2], "urgent seat 1 gets strictly higher rate than background seat 2")
  assert(math.abs(alloc[1] - perSeatCap) < 1.0, "urgent seat 1 saturates its 64 KB/s cap")
end)

-- ---------------------------------------------------------------------------
-- 5. nack recovery, hot-reload legacy state compatibility & Stream.line readback
-- ---------------------------------------------------------------------------
test("nack recovery, hot-reload legacy state migration, and observable Stream.line metrics", function()
  -- Legacy pre-netflow state table (missing all newly added fields)
  local legacy = {
    v = 0, digests = {}, queue = {}, versions = {}, commit = nil, committed = nil, cycle = nil,
    sent = 0, chunks = 0, cycles = 0, nacks = 0, window = { at = nil, bytes = 0 }, peak = 0, commits = 0,
    encoded = 0, lastCommitMs = nil, nextCycle = 0, credit = 0, lastUnits = {},
  }
  -- Works directly without Migrate.fill
  local guest = HubLocal.new()
  local receipts = {}
  guest.send = function(msg) receipts[#receipts + 1] = msg end
  local view = { GameState = { Resources = { MetaCurrency = 10 } }, CurrentRun = { Hero = { IsDead = true } } }
  local names, encode = makeCodec(view)
  Stream.scan(legacy, names, encode, 1e9, 1, 1)
  local msgs = Stream.take(legacy, 1e9, 1, 1)
  -- Corrupt one chunk to force hubNack
  for _, m in ipairs(msgs) do
    if m.t == "hubChunk" and m.unit == "G.Resources" then m.part = m.part:gsub("10", "99") end
    HubLocal.receive(guest, m, 1)
  end
  eq(receipts[#receipts].t, "hubNack", "guest sent hubNack")
  Stream.nack(legacy)
  eq(legacy.completedV, 0, "nack cleared completedV")
  eq(#legacy.inflight, 0, "nack cleared inflight")
  Stream.commitNow(legacy, names(), encode, { kind = "resume", map = "Hub_Main" }, 2)
  while legacy.queue[1] or legacy.commit do
    for _, m in ipairs(Stream.take(legacy, 1e9, 2, 1)) do
      assert(HubLocal.receive(guest, m, 2) ~= false)
    end
  end
  eq(guest.ready.value.GameState.Resources.MetaCurrency, 10, "recovered cleanly after nack")

  -- Migrate.fill also populates all new fields on a fresh legacy snapshot
  local legacy2 = { v = 3, digests = {}, queue = {} }
  local added = Migrate.fill(legacy2, Stream.new())
  assert(added > 0, "Migrate.fill populated missing fields")
  eq(legacy2.prioReorders, 0)
  eq(legacy2.cacheHits, 0)
  eq(legacy2.encodeSavedBytes, 0)

  -- Stream.line preserves original format and includes new metrics
  local line = Stream.line(legacy, 1, 64 * 1024)
  assert(line:match("^hubStream seat=1 v=%d+ sent=%d+ peak=%d+ budget=65536 "), line)
  assert(line:match("prioReorders=%d+ cacheHits=%d+ encodeSavedBytes=%d+$"), line)
end)

print(("hub_stream_flow: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
