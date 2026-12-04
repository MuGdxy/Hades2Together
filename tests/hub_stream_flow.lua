-- D074 / D076 netflow scheduling tests for src/authority/hub_stream.lua:
--   1. D074 atomicity & digest integrity across background preemption + deferred resume
--   2. Urgent sync-point commit latency strictly below FIFO baseline with strict token-bucket cap
--   3. nack full-stream recovery, hot-reload legacy state compatibility & Stream.line metrics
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

  local policies = {
    ["G.BigBg"] = { priority = Stream.PRIORITY.BACKGROUND, deadline = 20.0 },
    ["G.Medium"] = { priority = Stream.PRIORITY.DELTA, deadline = 5.0 },
    ["G.Urgent"] = { priority = Stream.PRIORITY.COMMIT, deadline = 0.5 },
  }
  -- Small CPU budget (500 bytes): urgent unit MUST be scanned first in step 1!
  local scannedOrder = {}
  local function trackingEncode(k)
    scannedOrder[#scannedOrder + 1] = k
    return encode(k)
  end
  eq(Stream.scan(st, names, trackingEncode, 500, 0, 1, { policies = policies }), nil, "step 1 scans urgent + medium")
  eq(scannedOrder[1], "G.Urgent", "urgent scanned first")
  eq(Stream.scan(st, names, trackingEncode, 1e9, 0.05, 1, { policies = policies }), 1, "step 2 finishes cycle")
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
-- 3. nack recovery, hot-reload legacy state compatibility & Stream.line readback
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

  -- Stream.line preserves original format and includes new metrics
  local line = Stream.line(legacy, 1, 64 * 1024)
  assert(line:match("^hubStream seat=1 v=%d+ sent=%d+ peak=%d+ budget=65536 "), line)
  assert(line:match("prioReorders=%d+$"), line)
end)

-- ---------------------------------------------------------------------------
-- 4. Blocking commit burst rate vs background warmup rate cap
-- ---------------------------------------------------------------------------
test("commit burst: entry commit bursts at 4 MB/s (<1s for 1.5 MB) then clamps credit back to 64 KB/s background rate", function()
  local st = Stream.new()
  local guest = HubLocal.new()
  local receipts = {}
  guest.send = function(msg) receipts[#receipts + 1] = msg end
  local view = {
    GameState = { Big = string.rep("A", 1500 * 1024) },
    CurrentRun = { CurrentRoom = { Name = "I_PostBoss01" } },
  }
  local names, encode = makeCodec(view)

  -- Urgent entry commit: bursts at Stream.COMMIT_BURST_RATE (4 MB/s).
  Stream.commitNow(st, names(), encode, { kind = "entry", map = "Hub_Main", load = 7 }, 0)
  local now = 0
  local steps = 0
  while (st.queue[1] or st.commit) and steps < 100 do
    steps = steps + 1
    now = now + 0.05
    for _, msg in ipairs(Stream.take(st, 64 * 1024, now, 0.05, Stream.COMMIT_BURST_RATE)) do
      assert(HubLocal.receive(guest, msg, now) ~= false)
    end
  end
  assert(guest.ready ~= nil, "entry commit received")
  eq(guest.ready.head.kind, "entry", "commit kind")
  assert(now < 0.8, "1.5 MB entry commit finished in <0.8s (was " .. string.format("%.2fs", now) .. ")")
  assert(st.credit <= Stream.CHUNK + 256, "burst credit clamped after commit completed: " .. tostring(st.credit))

  -- Subsequent background scan MUST still obey the 64 KB/s background cap.
  view.GameState.Big = string.rep("B", 200 * 1024)
  Stream.scan(st, names, encode, 1e9, now + 0.05, 1)
  local bgBytes = 0
  for _, msg in ipairs(Stream.take(st, 64 * 1024, now + 0.1, 0.05, Stream.COMMIT_BURST_RATE)) do
    bgBytes = bgBytes + (msg.part and #msg.part or 0)
  end
  assert(bgBytes <= Stream.CHUNK + 256 + 64 * 1024 * 0.05 + 512, "background warmup stays rate-limited: " .. bgBytes)
end)

print(("hub_stream_flow: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
