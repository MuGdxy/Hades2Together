-- The Crossroads local mode, H2 (D068/D074, docs/research/hub-local.md §2, §3.2, §6):
-- the state stream (authority/hub_stream.lua, hack/hub_mode.lua -> client/hub_local.lua),
-- snap2 room.mode, the gate's local policy and the mode switch. One test per
-- transition; the stock hub load itself is in tests/hub_stock.lua.
--   texlua tests/hub_local.lua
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

local Messages = env.import("protocol/messages.lua")
local GraphCodec = env.import("gameplay/value_graph.lua")
local HubLocal = env.import("client/hub_local.lua")
local Gate = env.import("hack/guest_gate.lua")
local Status = env.import("hack/guest_gate_status.lua")
local HubMode = env.import("hack/hub_mode.lua").methods
local Uplink = env.import("hack/seat_uplink.lua").methods
local SeatUplink = env.import("client/seat_uplink.lua")
local SeatStateLib = env.import("multiplayer/seat_state.lua")
local Stream = env.import("authority/hub_stream.lua")
local Session = env.import("protocol/session.lua")
-- The status line with this first word (lines may be added in between).
local function lineOf(lines, word)
  for _, l in ipairs(lines) do if l:sub(1, #word + 1) == word .. " " then return l end end
  return "(no " .. word .. " line)"
end

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

-- ---- protocol ---------------------------------------------------------------------
test("stream messages: valid versions, chunks, commits and receipts; malformed ones refused", function()
  assert(Messages.validHubVersion(Messages.hubVersion(2, 1, { ["G.Resources"] = 2, R = 1 }, "ab12", { "G.Old" })))
  assert(Messages.validHubVersion(Messages.hubVersion(1, 0, {}, "ab12")), "a version that only removes")
  assert(not Messages.validHubVersion(Messages.hubVersion(2, 2, {}, "ab12")), "base must be older")
  assert(not Messages.validHubVersion(Messages.hubVersion(2, 1, { R = 0 }, "ab12")), "a unit needs a chunk")
  assert(not Messages.validHubVersion(Messages.hubVersion(2, 1, {}, "not hex")), "digest")
  assert(Messages.validHubChunk(Messages.hubChunk(2, "R", 1, 2, "x")))
  assert(not Messages.validHubChunk(Messages.hubChunk(2, "R", 3, 2, "x")), "i > n")
  assert(not Messages.validHubChunk(Messages.hubChunk(2, "R", 1, 1, string.rep("x", Messages.HUB_CHUNK + 1))), "chunk too large")
  assert(Messages.validHubCommit(Messages.hubCommit(2, "ab12", "entry", "Hub_Main")))
  assert(not Messages.validHubCommit(Messages.hubCommit(2, "ab12", "other", "Hub_Main")), "kind")
  assert(Messages.validHubReceipt(Messages.hubAck(2)) and Messages.validHubReceipt(Messages.hubNack(2)))
  local m = Messages.hubAck(2)
  m.extra = 1
  assert(not Messages.validHubReceipt(m), "extra field")
end)

local function snap2(mode)
  local room = { name = "Hub_Main", inst = 7, exits = false, combat = false, mode = mode }
  return Messages.snap2(10, 1.5, room, {}, {}, { false, false }, nil)
end
test("snap2 room.mode: local accepted, other values refused", function()
  assert(Messages.validSnap2(snap2("local")), "local")
  assert(Messages.validSnap2(snap2(nil)), "absent")
  assert(not Messages.validSnap2(snap2("view")), "view is not a wire value")
end)

-- ---- the stream (authority/hub_stream.lua) --------------------------------------------
local function unitsFrom(state)
  local function names()
    local list = {}
    for k in pairs(state) do list[#list + 1] = k end
    table.sort(list)
    return list
  end
  return names, function(name) return state[name] end
end

test("stream: round robin under a CPU budget, versions carry only changed units, network budget per step", function()
  local st = Stream.new()
  local state = { a = string.rep("a", 9000), b = "bbb", c = "ccc" }
  local names, encode = unitsFrom(state)
  -- 9000 encoded bytes per step: unit a fills a step, b and c the next.
  eq(Stream.scan(st, names, encode, 9000, 0, 1), nil, "cycle not done after one step")
  eq(Stream.scan(st, names, encode, 9000, 0.05, 1), 1, "version 1 after the cycle")
  local out = Stream.take(st, 4096, 0.05, 1)
  eq(out[1].t, "hubVersion", "manifest first")
  local expectedA = math.ceil(9000 / Stream.CHUNK)
  eq(out[1].units.a, expectedA, "unit a chunked by Stream.CHUNK (" .. Stream.CHUNK .. "B)")
  local sent = #out
  while st.queue[1] do
    local more = Stream.take(st, 4096, 0.1, 1)
    sent = sent + #more
    for _, msg in ipairs(more) do assert(msg.t ~= "hubChunk" or #msg.part <= Stream.CHUNK) end
  end
  eq(sent, 1 + expectedA + 1 + 1, "manifest and all chunks")
  -- Nothing changed: no version; one unit changed: a version of only that unit.
  eq(Stream.scan(st, names, encode, 1e9, 2, 1), nil, "unchanged")
  state.b = "BBB"
  eq(Stream.scan(st, names, encode, 1e9, 3, 1), 2, "changed")
  out = Stream.take(st, 1e9, 3, 1)
  local units = 0
  for _ in pairs(out[1].units) do units = units + 1 end
  eq(units, 1, "only b")
  eq(out[1].base, 1, "base")
  assert(st.peak > 0)
end)

test("stream: a commit goes out only after every chunk of its version, acks measure the latency", function()
  local st = Stream.new()
  local state = { a = string.rep("a", 20000) }
  local names, encode = unitsFrom(state)
  Stream.commitNow(st, names(), encode, { kind = "entry", map = "Hub_Main" }, 10)
  local seen = {}
  for step = 1, 20 do
    for _, msg in ipairs(Stream.take(st, 8 * 1024 + 200, 10 + step * 0.05, 1)) do seen[#seen + 1] = msg.t end
  end
  eq(seen[#seen], "hubCommit", "the commit is last")
  for k = 1, #seen - 1 do assert(seen[k] ~= "hubCommit") end
  Stream.ack(st, 1, 10.5)
  eq(st.lastCommitMs, 500, "latency")
  eq(st.committed, 1, "committed")
end)

test("stream: the token bucket keeps the rate, one version in flight, a timer-only change costs only R$", function()
  -- Live run 2 (live-h2-2): the whole run re-sent every second (timers), one chunk per step past the
  -- budget, a queue of 5 MB and a commit that never left. Each property below is one of those causes.
  local st = Stream.new()
  local state = { big = string.rep("x", 100 * 1024), timer = "1" }
  local names, encode = unitsFrom(state)
  eq(Stream.scan(st, names, encode, 1e9, 0, 0), 1, "version 1")
  -- 2 s at 20 Hz with a 64 KB/s budget: at most 2 x 64 KB + one bucket (chunk + manifest) leave.
  local sent, versions = 0, 1
  for step = 1, 40 do
    local now = step * 0.05
    state.timer = tostring(step) -- changes every step
    local before = Stream.pending(st)
    if Stream.scan(st, names, encode, 1e9, now, 0) then
      versions = versions + 1
      eq(before, 0, "a new version only after the previous one is out")
    end
    for _, msg in ipairs(Stream.take(st, 64 * 1024, now, 0.05)) do
      sent = sent + (msg.t == "hubChunk" and #msg.part + 32 or 96)
    end
  end
  assert(sent <= 2 * 64 * 1024 + Stream.CHUNK + 256, "rate kept: " .. sent)
  assert(st.peak <= 64 * 1024 + Stream.CHUNK + 256, "peak " .. st.peak)
  assert(versions <= 3, "versions bounded by the send time, not by the scans: " .. versions)
  assert(Stream.pending(st) <= 100 * 1024 + 2048, "the queue holds at most one version: " .. Stream.pending(st))
  -- Drain, then a timer-only change: a version of only that unit.
  for step = 41, 200 do Stream.take(st, 64 * 1024, step * 0.05, 0.05) end
  eq(Stream.pending(st), 0, "drained")
  state.timer = "x"
  local before = st.v
  eq(Stream.scan(st, names, encode, 1e9, 20, 0), before + 1, "a new version")
  local out = Stream.take(st, 64 * 1024, 20, 1)
  local units = {}
  for name in pairs(out[1].units) do units[#units + 1] = name end
  eq(#units, 1, "one unit")
  eq(units[1], "timer", "only the timer")
end)

-- ---- guest receive ---------------------------------------------------------------------
local function pipe(st, guest, budget, now)
  for _ = 1, 200 do
    local out = Stream.take(st, budget or 1e9, now or 0, 1)
    if #out == 0 then return end
    for _, msg in ipairs(out) do
      if HubLocal.receive(guest, msg, now or 0) == false then error("refused " .. msg.t) end
    end
  end
end

test("guest: versions are staged, invisible until the commit; a corrupt chunk is answered with hubNack", function()
  local st, guest = Stream.new(), HubLocal.new()
  local receipts = {}
  guest.send = function(msg) receipts[#receipts + 1] = msg end
  local view = { GameState = { Resources = { MetaCurrency = 3 } }, CurrentRun = { Hero = { IsDead = true } } }
  local names = function() return { "G.Resources", "R" } end
  local encode = function(name)
    if name == "R" then return GraphCodec.encode({ value = view.CurrentRun }) end
    return GraphCodec.encode({ value = view.GameState[name:sub(3)] })
  end
  Stream.scan(st, names, encode, 1e9, 0, 1)
  pipe(st, guest)
  eq(guest.stagedV, 1, "staged")
  eq(guest.ready, nil, "not visible before a commit")
  view.GameState.Resources.MetaCurrency = 5
  Stream.commitNow(st, names(), encode, { kind = "resume", map = "Hub_Main", current = "Hub_Main" }, 1)
  pipe(st, guest)
  eq(guest.ready.id, 2, "committed version 2")
  eq(guest.ready.value.GameState.Resources.MetaCurrency, 5, "the committed value")
  eq(guest.ready.head.kind, "resume", "kind")
  -- Corruption in transit: the version's digest fails, hubNack, the staged copy is dropped.
  view.GameState.Resources.MetaCurrency = 6
  Stream.scan(st, names, encode, 1e9, 5, 1)
  local out = Stream.take(st, 1e9, 5, 1)
  for _, msg in ipairs(out) do
    if msg.t == "hubChunk" then msg.part = msg.part:gsub("6", "7") end
    HubLocal.receive(guest, msg, 5)
  end
  eq(receipts[#receipts].t, "hubNack", "nack")
  eq(guest.stagedV, 0, "staged copy dropped")
  -- The authority streams everything again; the next commit is good.
  Stream.nack(st)
  Stream.commitNow(st, names(), encode, { kind = "resume", map = "Hub_Main" }, 6)
  pipe(st, guest)
  eq(guest.ready.value.GameState.Resources.MetaCurrency, 6, "recovered")
  local lines = {}
  HubLocal.lines(guest, {}, lines)
  assert(lineOf(lines, "hubStream"):match("^hubStream v=%d+ committed=%d+ .* nacks=1 stale=0 lastStale=none$"), lineOf(lines, "hubStream"))
end)

test("stream: a partial commit (a world reinstall: GameState units only) sends the named units and removes nothing", function()
  local st = Stream.new()
  local texts = { ["G.A"] = "a1", ["G.B"] = "b1", R = "r1" }
  local function enc(name) return texts[name] end
  Stream.commitNow(st, { "G.A", "G.B", "R" }, enc, { kind = "entry", map = "Hub_Main" }, 0)
  local full = st.v
  texts["G.A"], texts.R = "a2", "r2"
  Stream.commitNow(st, { "G.A", "G.B" }, enc, { kind = "reinstall", part = "world", map = "Hub_Main" }, 1, true)
  eq(st.v, full + 1, "a new version")
  eq(table.concat(st.lastUnits, ","), "G.A", "only the changed GameState unit")
  assert(st.digests.R ~= nil, "the CurrentRun unit keeps its version (not removed)")
end)

-- ---- authority: the state a seat installs (hack/hub_mode.lua) ---------------------------
local function authority()
  local g = { HubRoomData = { Hub_Main = { Name = "Hub_Main" }, Hub_PreRun = { Name = "Hub_PreRun" } },
    SessionState = { MapLoads = 5 } }
  local shared = { n = 1 }
  g.GameState = { Resources = { MetaCurrency = 12 }, TextLinesRecord = { HecateFirstMeeting = true }, a = shared, b = shared }
  g.CurrentRun = { Hero = { IsDead = true, Traits = {}, ObjectId = 40000 }, CurrentRoom = { Name = "F_Combat05" }, RoomHistory = {} }
  g.CurrentRun.RoomHistory[1] = g.CurrentRun.CurrentRoom
  local game = setmetatable({ session = { role = "serve", slots = { Session.newSlot("one", 0), Session.newSlot("two", 0) } } },
    { __index = function(_, k) return HubMode[k] or Uplink[k] end })
  game.ActiveRoom = function() return g.hubRoom end
  -- perseat's write entry, here on the live tables (no seat context in this fixture).
  game.SeatPersonalApply = function(_, seat, ops)
    local out = SeatStateLib.apply({ GameState = g.GameState, CurrentRun = g.CurrentRun }, ops)
    for k, v in pairs(out.GameState or {}) do g.GameState[k] = v end
    for k, v in pairs(out.CurrentRun or {}) do g.CurrentRun[k] = v end
    return { applied = #ops, refused = {} }
  end
  return g, game
end

test("authority: streams while not in the hub, commits the entry state before StartDeathLoop, resumes later loads", function()
  local g, game = authority()
  env.rom.game = g
  env.config.hubStreamPeriod = 0
  local guests = { HubLocal.new(), HubLocal.new() }
  local function step(now)
    for seat = 1, 2 do
      for _, msg in ipairs(game:HubStreamStep(seat, seat, now, 1)) do assert(HubLocal.receive(guests[seat], msg, now) ~= false) end
    end
  end
  -- A night: the state streams, nothing is committed.
  for k = 1, 5 do step(k * 0.05) end
  assert(guests[1].stagedV >= 1 and guests[2].stagedV >= 1, "streamed during the night")
  eq(guests[1].ready, nil, "no commit outside the hub")
  -- The hub load: the entry is committed before the retail StartDeathLoop runs.
  g.hubRoom = g.HubRoomData.Hub_Main
  -- The hub load's random world value (BiomeStateLogic.lua:2): each process would roll its own.
  local rolls = 0
  g.GetNextBiomeStateName = function() rolls = rolls + 1; return "BiomeState" .. rolls end
  local ran = false
  game:ObserveHubEntry(function()
    ran = true
    g.GameState.BiomeVisits = { Hub = 1 }
    g.CurrentHubRoom = g.HubRoomData.Hub_Main
    -- the authority's own DeathAreaRoomTransition runs the same retail line later
    g.GameState.NextBiomeStateName = g.GameState.NextBiomeStateName or g.GetNextBiomeStateName()
  end, g.HubRoomData.Hub_Main, {})
  eq(rolls, 1, "the authority decided once, before the entry commit; its own load kept it")
  eq(g.GameState.NextBiomeStateName, "BiomeState1", "the decided value")
  assert(ran, "retail StartDeathLoop ran")
  eq(game:HubMode(), "local", "mode")
  for k = 6, 30 do step(k * 0.05) end
  for seat = 1, 2 do
    local ready = assert(guests[seat].ready, "seat " .. seat .. " committed")
    eq(ready.head.kind, "entry", "kind")
    eq(ready.head.map, "Hub_Main", "map")
    eq(ready.head.current, nil, "no hub room before StartDeathLoop: the guest runs it too")
    eq(ready.value.GameState.BiomeVisits, nil, "the entry state has no StartDeathLoop record")
    eq(ready.value.GameState.NextBiomeStateName, "BiomeState1", "the entry carries the decided world value: the guest's load keeps it")
    eq(ready.value.CurrentRun.RoomHistory[1], ready.value.CurrentRun.CurrentRoom, "references inside the run kept")
  end
  local before = guests[1].ready.id
  -- A later load of the same hub (after a sync point): resume with the current state.
  g.SessionState.MapLoads = 6
  for k = 31, 60 do step(k * 0.05) end
  local ready = guests[1].ready
  assert(ready.id > before, "a new commit")
  eq(ready.head.kind, "resume", "kind")
  eq(ready.head.current, "Hub_Main", "hub session: DeathAreaRoomTransition on the guest")
  eq(ready.value.GameState.BiomeVisits.Hub, 1, "current records")
  -- A new connection starts its stream from nothing and gets its own commit.
  local fresh = HubLocal.new()
  for k = 61, 90 do
    for _, msg in ipairs(game:HubStreamStep(1, 99, k * 0.05, 1)) do HubLocal.receive(fresh, msg, k * 0.05) end
  end
  eq(fresh.ready and fresh.ready.head.kind, "resume", "a reconnect resumes")
  local streamLines = 0
  for _, line in ipairs(game:HubLocalLines()) do if line:match("^hubStream ") then streamLines = streamLines + 1 end end
  eq(streamLines, 2, "one stream line per seat")
end)

test("authority: a hub map without StartDeathLoop (Flashback_Hub_Main) is entered at its DeathAreaRoomTransition; once per load; a hub switch is no entry", function()
  local g, game = authority()
  env.rom.game = g
  env.config.hubStreamPeriod = 0
  g.HubRoomData.Flashback_Hub_Main = { Name = "Flashback_Hub_Main" }
  local guest = HubLocal.new()
  local now = 0
  local function step(n)
    for _ = 1, n do
      now = now + 0.05
      for _, msg in ipairs(game:HubStreamStep(1, 1, now, 1)) do assert(HubLocal.receive(guest, msg, now) ~= false) end
    end
  end
  step(5)
  -- Retail's map load (RoomLogic.lua:248-254): no OnLoadEvents, DeathAreaRoomTransition directly.
  g.SessionState.MapLoads = 7
  g.hubRoom = g.HubRoomData.Flashback_Hub_Main
  local ran = 0
  game:ObserveHubEntry(function() ran = ran + 1; g.CurrentHubRoom = g.HubRoomData.Flashback_Hub_Main end, g.HubRoomData.Flashback_Hub_Main)
  eq(ran, 1)
  step(30)
  eq(guest.ready and guest.ready.head.kind, "entry", "an entry commit")
  eq(guest.ready.head.map, "Flashback_Hub_Main")
  assert(game:HubLocalLines()[1]:find("entries=1 entryMap=Flashback_Hub_Main", 1, true), game:HubLocalLines()[1])
  -- Hub_Main's load: StartDeathLoop, then its own DeathAreaRoomTransition: one entry.
  g.CurrentHubRoom = nil
  g.SessionState.MapLoads = 8
  game:ObserveHubEntry(function()
    game:ObserveHubEntry(function() g.CurrentHubRoom = g.HubRoomData.Hub_Main end, g.HubRoomData.Hub_Main)
  end, g.HubRoomData.Hub_Main)
  assert(game:HubLocalLines()[1]:find("entries=2 entryMap=Hub_Main", 1, true), game:HubLocalLines()[1])
  -- A hub door to another hub map (DeathAreaSwitchRoom -> its load): a hub room is set, no entry.
  g.SessionState.MapLoads = 9
  game:ObserveHubEntry(function() g.CurrentHubRoom = g.HubRoomData.Hub_PreRun end, g.HubRoomData.Hub_PreRun)
  assert(game:HubLocalLines()[1]:find("entries=2 ", 1, true), game:HubLocalLines()[1])
end)

test("guest: a commit of another map load (a Crossroads left before a night) is never installed; this load's commit is", function()
  local g, game = authority()
  env.rom.game = g
  env.config.hubStreamPeriod = 0
  local guest = HubLocal.new()
  local now = 0
  local function step(n)
    for _ = 1, n do
      now = now + 0.05
      for _, msg in ipairs(game:HubStreamStep(1, 1, now, 1)) do assert(HubLocal.receive(guest, msg, now) ~= false) end
    end
  end
  step(5)
  -- The previous Crossroads (load 4): its commit arrives and stays ready (the run reset to a night).
  g.SessionState.MapLoads = 4
  game:MirrorCommit(1, { kind = "resume", map = "Hub_Main" }, now)
  step(30)
  eq(guest.ready.head.load, 4, "the commit names its load")
  -- The next night's end into the Crossroads (load 6): snap2's local room names load 6.
  local installs = 0
  local gg = { HubRoomData = g.HubRoomData, SessionState = {}, thread = function(fn, ...) return fn(...) end }
  local view = { snaps = { { tick = 1, room = { mode = "local", ld = 6 } } } }
  local gate = { installed = true }
  local realInstall = HubLocal.install
  HubLocal.install = function() installs = installs + 1 end
  HubLocal.frame(guest, view, gg, Gate, gate)
  eq(installs, 0, "load 4's commit is not installed in load 6")
  eq(guest.ready, nil, "dropped"); eq(guest.staleCommits, 1)
  -- This load's commit comes and is installed.
  g.SessionState.MapLoads = 6
  game:MirrorCommit(1, { kind = "entry", map = "Hub_Main" }, now)
  step(30)
  eq(guest.ready.head.load, 6)
  HubLocal.frame(guest, view, gg, Gate, gate)
  HubLocal.install = realInstall
  eq(installs, 1, "load 6's commit is installed")
end)

test("mirror (puppet mode): a commit of kind mirror puts the seat's state in memory, no map load; the local hero stays", function()
  local g, game = authority()
  env.rom.game = g
  env.config.hubStreamPeriod = 0
  local guest = HubLocal.new()
  local acks = {}
  guest.send = function(msg) if msg.t == "hubAck" then acks[#acks + 1] = msg.v end end
  local now = 0
  local function step()
    now = now + 0.05
    for _, msg in ipairs(game:HubStreamStep(1, 1, now, 1)) do assert(HubLocal.receive(guest, msg, now) ~= false, msg.t) end
  end
  for _ = 1, 5 do step() end -- a night: the state streams, nothing committed
  local v = assert(game:MirrorCommit(1, { kind = "mirror" }, now), "committed")
  eq(game:HubMode(), nil, "still puppet mode")
  for _ = 1, 30 do step() end
  -- The guest window in puppet mode: its own hero and room, its own (stale) GameState.
  local loads = 0
  local localHero, localRoom = { ObjectId = 77 }, { Name = "F_Combat05" }
  local gg = { HubRoomData = g.HubRoomData, SessionState = {}, GameState = { Stale = true },
    CurrentRun = { Hero = localHero, CurrentRoom = localRoom, Stale = true }, LoadMap = function() loads = loads + 1 end,
    thread = function(fn, ...) return fn(...) end }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  local view = { snaps = { { tick = 1, room = { name = "F_Combat05", inst = 1 } } } }
  eq(HubLocal.frame(guest, view, gg, Gate, gs), false, "not local")
  eq(guest.mirrorId, v, "the version is held")
  eq(HubLocal.mirrorReady, nil, "dead HubLocal.mirrorReady removed")
  eq(gg.GameState.TextLinesRecord.HecateFirstMeeting, true, "the seat's records readable by stock")
  eq(gg.GameState.Stale, nil, "GameState replaced")
  eq(gg.CurrentRun.Hero, localHero, "the local hero unit stays"); eq(gg.CurrentRun.CurrentRoom, localRoom, "and its room")
  eq(gg.CurrentRun.Stale, nil, "the night's other keys from the seat's state")
  eq(loads, 0, "no map load"); eq(guest.mode, "view", "puppet mode"); eq(gs.mode ~= "local", true, "gate default deny")
  eq(acks[#acks], v, "acknowledged")
  eq(guest.installs, 0, "not a local install")
  -- The same commit again in a later frame: nothing more.
  HubLocal.frame(guest, view, gg, Gate, gs)
  eq(guest.mirrors, 1, "once")
end)

-- ---- the authority holds no seat in local mode (perseat Personal.park, live run 12) -------
test("park: the authority's own writes in local mode go into no seat; world entries stay live; unpark restores the rest seat", function()
  local Personal = env.import("hack/seat_personal.lua")
  local g = { GameState = { Resources = { MetaCurrency = 5, MixerShadow = 2 }, SpeechRecord = { ["/VO/Old"] = true } },
    CurrentRun = { SpeechRecord = {} } }
  local P = Personal.new()
  Personal.bind(P, g, { [1] = "A", [2] = "B" }, { [1] = true, [2] = true })
  Personal.switch(P, g, 1) -- seat 1 (the rest seat) holds the live tables
  Personal.switch(P, g, 2)
  g.GameState.Resources.MetaCurrency = 8 -- seat 2's own wallet
  Personal.switch(P, g, 1)
  eq(g.GameState.Resources.MetaCurrency, 5, "seat 1 live")
  eq(Personal.park(P, g), true, "parked")
  eq(P.owner, nil, "no seat holds the live tables")
  -- The authority's own stock hub writes (a voice line, a wallet change): nobody's.
  g.GameState.SpeechRecord["/VO/AuthorityOwn"] = true
  g.CurrentRun.SpeechRecord["/VO/AuthorityOwn"] = true
  g.GameState.Resources.MetaCurrency = 1
  -- A world write (executed by the authority) stays live.
  g.GameState.Resources.MixerShadow = 3
  eq(Personal.value(P, g, 1, "GameState", "SpeechRecord")["/VO/AuthorityOwn"], nil, "not in seat 1's partition")
  eq(Personal.value(P, g, 1, "CurrentRun", "SpeechRecord")["/VO/AuthorityOwn"], nil, "nor its night records")
  eq(Personal.value(P, g, 1, "GameState", "Resources").MetaCurrency, 5, "seat 1's wallet kept")
  eq(Personal.value(P, g, 2, "GameState", "Resources").MetaCurrency, 8, "seat 2's wallet kept")
  -- A seat's uploaded change is written to its stored partition.
  local r = Personal.applyOps(P, g, 1, { { op = "set", path = { "GameState", "SpeechRecord", "/VO/Seat1" }, value = true } })
  eq(r.applied, 1, "applied")
  eq(Personal.value(P, g, 1, "GameState", "SpeechRecord")["/VO/Seat1"], true, "into seat 1's partition")
  eq(g.GameState.SpeechRecord["/VO/Seat1"], nil, "not into the live scratch")
  -- A seat-context switch while parked does nothing.
  Personal.switch(P, g, 2)
  eq(P.owner, nil, "still parked")
  -- A seat-context task (a world purchase, a claim) lifts park for its duration.
  Personal.hold(P, g)
  Personal.switch(P, g, 2)
  eq(P.owner, 2, "the task's seat holds the live tables")
  g.GameState.Resources.MetaCurrency = 9 -- seat 2 pays/gains in its own context
  Personal.switch(P, g, 1) -- the task's scope ends: back to rest
  Personal.release(P, g)
  eq(P.parked, true, "parked again when the last task ends"); eq(P.owner, nil)
  eq(Personal.value(P, g, 2, "GameState", "Resources").MetaCurrency, 9, "the task's write is seat 2's")
  eq(Personal.unpark(P, g, 1), true, "unparked")
  eq(P.owner, 1, "the rest seat holds the live tables again")
  eq(g.GameState.Resources.MetaCurrency, 5, "seat 1's wallet live")
  eq(g.GameState.SpeechRecord["/VO/Seat1"], true, "with its uploaded record")
  eq(g.GameState.SpeechRecord["/VO/AuthorityOwn"], nil, "the scratch writes dropped")
  eq(g.GameState.Resources.MixerShadow, 3, "the world write kept")
end)

-- ---- fixed-frame sync check (D069-3, H2.5) ---------------------------------------------
test("sync check with the uplink (H4): local personal play goes up; a corrupt copy -> mismatch, repaired from the authority", function()
  local g, game = authority()
  env.rom.game = g
  env.config.hubStreamPeriod = 0
  env.config.hubCheckTicks = 10
  g.hubRoom, g.CurrentHubRoom = g.HubRoomData.Hub_Main, g.HubRoomData.Hub_Main
  g.GameState.WorldUpgrades = { WorldUpgradeAltRunDoor = true } -- a commutative world key (once): not compared live
  g.GameState.ShrineUpgrades = { EnemyDamageShrineUpgrade = 1 } -- an exclusive world key (the vows)
  -- The guest process: its own game table, the gate, the local mode.
  local gg = { HubRoomData = g.HubRoomData, SessionState = {}, thread = function(fn, ...) return fn(...) end,
    LoadMap = function() end, SetPlayerInvulnerable = function() end }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  local guest = HubLocal.new()
  local function step(now)
    for _, msg in ipairs(game:HubStreamStep(1, 1, now, 1)) do assert(HubLocal.receive(guest, msg, now) ~= false) end
  end
  local tick = 0
  local view = { snaps = {} }
  guest.send = function(msg)
    if msg.t == "hubCheck" then game:HubCheck(1, 1, msg, tick * 0.05)
    elseif msg.t == "hubAck" then game:HubStreamReceipt(1, 1, "hubAck", msg.v, tick * 0.05)
    elseif msg.t == "seatDelta" or msg.t == "seatCommit" then game:SeatUplinkMessage(1, msg) end
  end
  local function frame()
    tick = tick + 1
    view.snaps[1] = { tick = tick, room = { name = "Hub_Main", inst = 1, mode = "local" } }
    step(tick * 0.05)
    -- the authority's receipts reach the guest
    for _, msg in ipairs(game:TakeSeatMessages(1) or {}) do
      if msg.t == "seatAck" then SeatUplink.receive(view.uplink, msg) end
    end
    return HubLocal.frame(guest, view, gg, Gate, gs)
  end
  for _ = 1, 30 do frame() end
  eq(guest.mode, "local", "installed")
  local c = game:HubLocalState().checks[1]
  assert(c and c.checks >= 2, "checked after install and every 10 ticks")
  eq(c.mismatches, 0, "consistent")
  -- The seat's own local play: personal values change here; they go up before the next check.
  gg.GameState.Resources.MetaCurrency = 50
  gg.GameState.TextLinesRecord.HecateLocal01 = true
  local checksBefore = c.checks
  for _ = 1, 30 do frame() end
  eq(g.GameState.Resources.MetaCurrency, 50, "uploaded: the authority's copy of the seat's wallet")
  eq(g.GameState.TextLinesRecord.HecateLocal01, true, "uploaded: the seat's record")
  eq(game:SeatUplink(1).v, 1, "one version"); eq(view.uplink.v, 1, "acknowledged")
  assert(c.checks > checksBefore, "checked after the receipt")
  eq(c.mismatches, 0, "no mismatch: local play is not a divergence")
  eq(guest.uploads, 1, "one upload")
  -- The authority's copy diverges (not through the seat): found, named, repaired from the authority.
  -- A night record (CurrentRun personal key) diverges too; a local write lands after the check was sent.
  g.GameState.Resources.MetaCurrency = 999
  g.CurrentRun.SpeechRecord = { ["/VO/AuthorityOnly"] = true }
  local sentCheck = guest.checks
  while guest.checks == sentCheck do frame() end -- the check went up; its answer (the reinstall) comes with the next steps
  gg.GameState.TextLinesRecord.HecateLocal02 = true -- the seat's own play, not yet uploaded
  for _ = 1, 30 do frame() end
  eq(c.personal, 1, "personal mismatch found once")
  eq(table.concat(c.diff, ","), "P.CurrentRun.SpeechRecord,P.GameState.Resources", "the differing keys are named")
  eq(guest.reinstalls, 1, "reinstalled in memory")
  eq(gg.GameState.Resources.MetaCurrency, 999, "the authority's value")
  eq(gg.CurrentRun.SpeechRecord["/VO/AuthorityOnly"], true, "the night's personal key reinstalled too")
  eq(gg.GameState.TextLinesRecord.HecateLocal02, true, "the local write after the check kept (rebased)")
  eq(g.GameState.TextLinesRecord.HecateLocal02, true, "and it went up")
  local before = c.mismatches
  for _ = 1, 20 do frame() end
  eq(c.mismatches, before, "consistent again"); eq(guest.uploads, 2, "only the rebased local write went up")
  -- World key corrupted on the guest: the world part is repaired, never uploaded.
  gg.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade = 3
  for _ = 1, 30 do frame() end
  eq(c.world, 1, "world mismatch found once")
  eq(table.concat(c.diff, ","), "W.ShrineUpgrades", "the differing world key is named")
  eq(gg.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade, 1, "the authority's world value back")
  eq(g.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade, 1, "a world write never goes up as a personal delta")
  eq(guest.reinstalls, 2, "second reinstall")
  local lines = {}
  HubLocal.lines(guest, gg, lines)
  assert(lineOf(lines, "hubCheck"):match("^hubCheck checks=%d+ reinstalls=2 "), lineOf(lines, "hubCheck"))
  assert(lineOf(lines, "hubUplink"):match("^hubUplink uploads=2 ops=%d+ inflight=false rebased=1 "), lineOf(lines, "hubUplink"))
  local server = game:HubLocalLines()
  assert(server[#server]:match("^hubCheck seat=1 .* personal=1 world=1 "), server[#server])
  local uplinkLine = game:SeatUplinkLines()[1]
  assert(uplinkLine:match("^seatUplink seat=1 v=2 commits=2 "), uplinkLine)
  -- Report mode: a personal divergence is only reported; a world one in the same
  -- check is still repaired, and only the world part is replaced (live run 7).
  env.config.hubCheckPersonal = "report"
  g.GameState.Resources.MetaCurrency = 7
  gg.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade = 4
  local worldBefore, personalBefore = c.world, c.personal
  for _ = 1, 30 do frame() end
  assert(c.world > worldBefore, "world mismatch counted with a personal one")
  assert(c.personal > personalBefore, "personal mismatch reported")
  eq(gg.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade, 1, "world repaired")
  eq(gg.GameState.Resources.MetaCurrency, 999, "report mode: the seat's personal copy kept")
  env.config.hubCheckPersonal = nil
  env.config.hubCheckTicks = nil
end)

test("uplink: a resend answer rebuilds the version in flight on the authority's version, once", function()
  local up, out = SeatUplink.new(), {}
  local function send(msg) out[#out + 1] = msg end
  local ops = { { op = "set", path = { "GameState", "Resources", "MetaCurrency" }, value = 5 } }
  eq(SeatUplink.send(up, ops, send, "hub"), 1, "version 1 on base 0")
  eq(out[1].t, "seatDelta"); eq(out[#out].t, "seatCommit"); eq(SeatUplink.idle(up), false, "one in flight")
  SeatUplink.receive(up, Messages.seatAck(4, true, "base_0_is_not_v4")) -- its parts refused
  SeatUplink.receive(up, Messages.seatAck(4, true, "base_0_is_not_v4")) -- and its commit
  out = {}
  eq(SeatUplink.resend(up, send), 5, "rebuilt on 4")
  eq(out[1].base, 4)
  SeatUplink.receive(up, Messages.seatAck(4, true, "base_0_is_not_v4")) -- a late answer for the old one
  eq(SeatUplink.resend(up, send), nil, "already rebuilt on 4: not again")
  SeatUplink.receive(up, Messages.seatAck(5))
  eq(up.v, 5); eq(SeatUplink.idle(up), true)
  -- A resend answer with nothing in flight adopts the authority's version (a reconnect).
  SeatUplink.receive(up, Messages.seatAck(9, true, "x"))
  eq(up.v, 9); eq(SeatUplink.idle(up), true)
end)

-- ---- the merge sync point (D072, H3.5) ----------------------------------------------------
test("world merge: increments of commutative world keys (GameState and the night's) as operator ops; reduction in any order", function()
  local WorldMerge = env.import("multiplayer/world_merge.lua")
  local base = WorldMerge.snapshot({ Resources = { MetaCurrency = 5, MixerShadow = 1 }, TraitsTaken = { A = true } }, { FishingSuccesses = 2 })
  eq(base.GameState.Resources.MixerShadow, 1, "a world entry of a split table"); eq(base.GameState.Resources.MetaCurrency, nil, "not a personal entry")
  eq(base.GameState.TraitsTaken.A, true, "a union key"); eq(base.CurrentRun.FishingSuccesses, 2, "the night's counter (sum)")
  local a = WorldMerge.ops(base, WorldMerge.snapshot({ Resources = { MetaCurrency = 9, MixerShadow = 3 }, TraitsTaken = { A = true, B = true } }, { FishingSuccesses = 3 }))
  local b = WorldMerge.ops(base, WorldMerge.snapshot({ Resources = { MixerShadow = 4 }, TraitsTaken = { A = true, C = true } }, { FishingSuccesses = 4 }))
  local function reduce(order)
    local roots = { GameState = { Resources = { MixerShadow = 1 }, TraitsTaken = { A = true } }, CurrentRun = { FishingSuccesses = 2 } }
    for _, list in ipairs(order) do for _, op in ipairs(list) do assert(WorldMerge.apply(roots, op)) end end
    return roots
  end
  local x, y = reduce({ a, b }), reduce({ b, a })
  eq(x.GameState.Resources.MixerShadow, 6, "1 + 2 + 3"); eq(y.GameState.Resources.MixerShadow, 6, "same in the other order")
  eq(x.GameState.TraitsTaken.B and x.GameState.TraitsTaken.C, true, "union of both")
  eq(x.CurrentRun.FishingSuccesses, 5, "the night's counter: 2 + 1 + 2"); eq(y.CurrentRun.FishingSuccesses, 5)
  eq(x.GameState.Resources.MetaCurrency, nil, "a personal value is never a world increment")
  local ok = WorldMerge.apply({ GameState = {} }, { op = "add", path = { "GameState", "ShrineUpgrades", "X" }, value = 1 })
  eq(ok, false, "an exclusive world key takes no merge op")
  eq((WorldMerge.apply({ CurrentRun = {} }, { op = "add", path = { "CurrentRun", "RunDepthCache" }, value = 1 })), false, "an exclusive night key neither")
end)

test("merge sync point: entering a map another seat is on reduces both seats' increments, then both hold the same world", function()
  local g, game = authority()
  env.rom.game = g
  env.config.hubStreamPeriod = 0
  env.config.hubCheckTicks = 100000 -- no check slot here: the merge itself sends the increments
  g.hubRoom, g.CurrentHubRoom = g.HubRoomData.Hub_Main, g.HubRoomData.Hub_Main
  g.GameState.Resources.MixerShadow = 1
  local guests, views, ggs, blocks = {}, {}, {}, {}
  for seat = 1, 2 do
    guests[seat], views[seat] = HubLocal.new(), { snaps = {} }
    blocks[seat] = { add = 0, remove = 0 }
    ggs[seat] = { HubRoomData = g.HubRoomData, SessionState = {}, thread = function(fn, ...) return fn(...) end, LoadMap = function() end,
      SetPlayerInvulnerable = function() end,
      AddInputBlock = function(a) if a.Name == "H2TMerge" then blocks[seat].add = blocks[seat].add + 1 end end,
      RemoveInputBlock = function(a) if a.Name == "H2TMerge" then blocks[seat].remove = blocks[seat].remove + 1 end end }
    local gs = Gate.new()
    Gate.install(gs, ggs[seat], "test")
    views[seat].gate = gs
    guests[seat].send = function(msg)
      if msg.t == "hubAck" then game:HubStreamReceipt(seat, seat, "hubAck", msg.v, 1)
      elseif msg.t == "seatDelta" or msg.t == "seatCommit" then game:SeatUplinkMessage(seat, msg)
      elseif msg.t == "hubMergeReady" then game:HubMergeReady(seat, msg, 1) end
    end
  end
  local tick = 0
  local function frame()
    tick = tick + 1
    for seat = 1, 2 do
      for _, msg in ipairs(game:HubStreamStep(seat, seat, tick * 0.05, 1)) do assert(HubLocal.receive(guests[seat], msg, tick * 0.05) ~= false) end
      for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do
        if msg.t == "seatAck" then SeatUplink.receive(views[seat].uplink, msg) else HubLocal.mergeMessage(guests[seat], msg) end
      end
      views[seat].snaps[1] = { tick = tick, room = { name = "Hub_Main", inst = 1, mode = "local" } }
      HubLocal.frame(guests[seat], views[seat], ggs[seat], Gate, views[seat].gate)
    end
  end
  for _ = 1, 30 do frame() end
  eq(guests[1].mode, "local"); eq(guests[2].mode, "local")
  game:HubPosition(1, Messages.hubPos("Hub_Main", 0, 0, 0), 1)
  game:HubPosition(2, Messages.hubPos("Hub_Main", 5, 0, 0), 1)
  game:HubPosition(1, Messages.hubPos("Hub_PreRun", 0, 0, 0), 1)
  eq(game:HubLocalState().mergeSerial, nil, "an empty map is not a merge")
  -- Apart, each seat's local play adds to a commutative world key (MixerShadow: world sum).
  ggs[1].GameState.Resources.MixerShadow = 3 -- +2
  ggs[2].GameState.Resources.MixerShadow = 4 -- +3
  -- Seat 1 enters Hub_Main where seat 2 is.
  game:HubPosition(1, Messages.hubPos("Hub_Main", 1, 0, 0), 2)
  local st = game:HubLocalState()
  eq(st.mergeSerial, 1, "a merge started")
  for _ = 1, 30 do frame() end
  eq(g.GameState.Resources.MixerShadow, 6, "the authority reduced both increments: 1 + 2 + 3")
  eq(ggs[1].GameState.Resources.MixerShadow, 6, "seat 1 holds the reduced world"); eq(ggs[2].GameState.Resources.MixerShadow, 6, "and seat 2")
  eq(blocks[1].add, 1); eq(blocks[1].remove, 1, "seat 1's input held, then released")
  eq(blocks[2].add, 1); eq(blocks[2].remove, 1, "seat 2's too")
  eq(guests[1].merges, 1); eq(guests[2].merges, 1)
  local line
  for _, l in ipairs(game:HubLocalLines()) do if l:match("^hubMerge id=1 ") then line = l end end
  assert(line and line:match("seats=1,2 ready=1@%d+,2@%d+ done=1@%d+,2@%d+ dropped=none state=done"), line)
  -- A seat that goes offline during a merge leaves it; the other is not held for it.
  game:HubPosition(2, Messages.hubPos("Hub_PreRun", 0, 0, 0), 3)
  game:HubPosition(2, Messages.hubPos("Hub_Main", 0, 0, 0), 4)
  eq(st.mergeSerial, 2, "second merge")
  Session.release(game.session, 2, "closed", 5)
  for _ = 1, 30 do frame() end
  for _, l in ipairs(game:HubLocalLines()) do if l:match("^hubMerge id=2 ") then line = l end end
  assert(line:match("dropped=2 state=done"), line)
  eq(guests[1].merges, 2, "seat 1 released")
  env.config.hubCheckTicks = nil
end)

-- ---- the departure sync point (H6) ----------------------------------------------------------
test("departure: a local departure door use becomes a request; elsewhere it stays refused", function()
  local sent = {}
  local gg = { CurrentHubRoom = { Name = "Hub_PreRun" }, GetLocation = function() return { X = 100, Y = 200 } end,
    UseEscapeDoor = function() error("stock StartOver must not run on a guest") end }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  gs.hubDepart = function(...) sent[#sent + 1] = { ... }; return true end
  gg.UseEscapeDoor({ ObjectId = 391400 }, {}) -- puppet mode
  eq(#sent, 0, "puppet mode: refused, nothing sent")
  Gate.setMode(gs, gg, "local")
  gg.UseEscapeDoor({ ObjectId = 391400, InteractDistance = 250 }, {})
  eq(#sent, 1, "local mode: a departure request")
  eq(table.concat({ sent[1][1], sent[1][2], sent[1][3], sent[1][4], sent[1][5], sent[1][6] }, ","), "escape,391400,Hub_PreRun,100,200,250")
  -- InteractOffsetX/Y shifts the gather target to the walkable use point (e.g. Hub_PreRun door 420947).
  gg.UseEscapeDoor({ ObjectId = 420947, InteractDistance = 350, InteractOffsetX = -100, InteractOffsetY = 170 }, {})
  eq(#sent, 2, "local mode: departure request with InteractOffset")
  eq(table.concat({ sent[2][1], sent[2][2], sent[2][3], sent[2][4], sent[2][5], sent[2][6] }, ","), "escape,420947,Hub_PreRun,0,370,350")
  eq(gs.depart.sent, 2)
  assert(Messages.validHubDepart(Messages.hubDepart("escape", 391400, "Hub_PreRun", 100, 200, 250)), "valid")
end)

test("departure: the authority gathers every online seat at the door (map, reach, not busy); an offline seat is not awaited", function()
  local g, game = authority()
  env.rom.game = g
  env.config.hubDepartRun = false -- the gathering only (the run is the next test)
  g.hubRoom = g.HubRoomData.Hub_PreRun
  game.OnlineSeats = function(self) return Session.onlineSeats(self.session) end
  game:HubPosition(1, Messages.hubPos("Hub_PreRun", 100, 200, 0), 1)
  game:HubPosition(2, Messages.hubPos("Hub_Main", 0, 0, 0), 1)
  eq(game:HubDepart(1, Messages.hubDepart("escape", 391400, "Hub_PreRun", 100, 200, 250), 1), "opened")
  local function line()
    for _, l in ipairs(game:HubLocalLines()) do if l:match("^hubDepart ") then return l end end
  end
  assert(line():match("state=gathering ok=1 missing=2:map "), line())
  local gat = game:HubDepartGatherView(2)
  assert(gat and Messages.validGather(gat), "HubDepartGatherView publishes valid room.gat while gathering")
  eq(gat.by, 1)
  eq(gat.npc, "UseEscapeDoor")
  eq(gat.wait[1], "ok")
  eq(gat.wait[2], "far")
  game:HubPosition(2, Messages.hubPos("Hub_PreRun", 900, 200, 0), 2)
  game:HubStreamStep(1, 1, 2, 0.05)
  assert(line():match("missing=2:far "), line())
  game:HubPosition(2, Messages.hubPos("Hub_PreRun", 150, 250, 0, "talk"), 3)
  game:HubStreamStep(1, 1, 3, 0.05)
  assert(line():match("missing=2:busy "), line())
  eq(game:HubDepartGatherView(2).wait[2], "talking")
  game:HubPosition(2, Messages.hubPos("Hub_PreRun", 150, 250, 0), 4)
  game:HubStreamStep(1, 1, 4, 0.05)
  assert(line():match("state=gathered ok=1,2 missing=none gatherMs=3000 "), line())
  eq(game:HubDepartGatherView(2), nil, "gather banner clears once gathered")
  eq(game:HubDepart(2, Messages.hubDepart("escape", 391400, "Hub_PreRun", 100, 200, 250), 5), "open", "one departure at a time")
  -- A new departure with seat 2 offline: not awaited.
  game:HubLocalState().depart = nil
  game:HubPosition(2, Messages.hubPos("Hub_Main", 0, 0, 0), 5)
  Session.release(game.session, 2, "closed", 5)
  game:HubDepart(1, Messages.hubDepart("escape", 391400, "Hub_PreRun", 100, 200, 250), 6)
  assert(line():match("state=gathered ok=1 missing=none"), line())
  env.config.hubDepartRun = nil
end)

test("departure: gathered -> every seat's increments up (input held) -> the authority goes to the door's map and uses the stock door", function()
  local g, game = authority()
  env.rom.game = g
  g.hubRoom = g.HubRoomData.Hub_Main -- the authority stays where the last sync point was (D068 rule 6)
  game.OnlineSeats = function(self) return Session.onlineSeats(self.session) end
  local calls = {}
  g.thread = function(fn, ...) return fn(...) end
  g.MapState = { ActiveObstacles = { [391697] = { OnUsedFunctionName = "DeathAreaSwitchRoom", OnUsedFunctionArgs = { Name = "Hub_PreRun" } } } }
  g.DeathAreaSwitchRoom = function(door, args)
    calls[#calls + 1] = "switch:" .. args.Name
    g.hubRoom = g.HubRoomData[args.Name]
    g.SessionState.MapLoads = g.SessionState.MapLoads + 1
    g.MapState = { ActiveObstacles = { [391400] = { OnUsedFunctionName = "UseEscapeDoor", OnUsedFunctionArgs = { Door = true } } } }
  end
  g.UseEscapeDoor = function(door, args)
    calls[#calls + 1] = "escape:" .. tostring(args.Door)
    g.hubRoom = { Name = "F_Opening01" } -- StartOver: the new night's first room
  end
  game:HubPosition(1, Messages.hubPos("Hub_PreRun", 100, 200, 0), 1)
  game:HubPosition(2, Messages.hubPos("Hub_PreRun", 120, 200, 0), 1)
  eq(game:HubDepart(1, Messages.hubDepart("escape", 391400, "Hub_PreRun", 100, 200, 250), 1), "opened")
  local st = game:HubLocalState()
  eq(st.depart.state, "flush", "gathered: the increments go up first")
  local reqs = {}
  for seat = 1, 2 do for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "hubMergeReq" then reqs[seat] = msg.id end end end
  assert(reqs[1] and reqs[2], "both seats asked to send their increments and hold")
  game:HubMergeReady(1, Messages.hubMergeReady(reqs[1], 0), 2)
  eq(#calls, 0, "waits for every online seat")
  game:HubMergeReady(2, Messages.hubMergeReady(reqs[2], 0), 2)
  eq(table.concat(calls, ","), "switch:Hub_PreRun", "the authority goes to the door's map through the stock hub door")
  for t = 3, 6 do game:HubStreamStep(1, 1, t, 0.05) end
  eq(table.concat(calls, ","), "switch:Hub_PreRun,escape:true", "then uses the stock departure door once, with its args")
  eq(game:HubMode(), nil, "the new night's room: local mode ends")
  game:HubStreamStep(1, 1, 7, 0.05)
  eq(st.depart.state, "done"); eq(st.depart.room, "F_Opening01")
  local resumed = st.commits[1] and st.commits[1].kind == "resume" and st.commits[1].load == g.SessionState.MapLoads
  eq(resumed == true, false, "the authority's own way to the door made no resume commit to the guests")
end)

-- ---- world write requests (H5) ----------------------------------------------------------------
test("claim: a local harvest becomes a claim (retail's debounce first); a seed chosen on the local screen becomes a plant claim; puppet mode refused", function()
  local claims, screens, closed = {}, 0, 0
  local gg = { UseGardenPlot = function(plot) if plot.SeedName ~= nil then error("retail harvest must not run on a guest") end; screens = screens + 1 end,
    GardenPlantSeed = function() error("retail planting must not run on a guest") end,
    CloseInventoryScreen = function() closed = closed + 1 end,
    CheckCooldown = function() return true end }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  gs.hubClaim = function(kind, target, arg, multi) claims[#claims + 1] = table.concat({ kind, target, tostring(arg), tostring(multi) }, ":"); return true end
  gg.UseGardenPlot({ ObjectId = 558335, SeedName = "SeedMystery", ReadyForHarvest = true }, {}, {})
  eq(#claims, 0, "puppet mode: refused")
  Gate.setMode(gs, gg, "local")
  gg.UseGardenPlot({ ObjectId = 558335, SeedName = "SeedMystery", ReadyForHarvest = true }, {}, {})
  eq(table.concat(claims, ","), "harvest:558335:nil:nil", "a harvest claim")
  gg.UseGardenPlot({ ObjectId = 558337 }, {}, {})
  eq(screens, 1, "an empty plot: retail opens the planting screen here (local UI)")
  gg.GardenPlantSeed({ Args = { PlantTarget = { ObjectId = 558337 } } }, { ResourceData = { Name = "SeedMystery" } }, { MultiPlant = true })
  eq(claims[2], "plant:558337:SeedMystery:true", "the chosen seed: a plant claim"); eq(closed, 1, "the local screen closed")
  gg.UseGardenPlot({ ObjectId = 558335, SeedName = "SeedMystery", ReadyForHarvest = false }, {}, {})
  eq(#claims, 2, "growing: retail does nothing either")
  assert(Messages.validHubClaim(Messages.hubClaim(1, "harvest", 558335)))
  assert(Messages.validHubClaim(Messages.hubClaim(2, "plant", 558337, "SeedMystery", true)))
  assert(not Messages.validHubClaim(Messages.hubClaim(2, "plant", 558337)), "a plant claim names its seed")
  assert(Messages.validHubClaimResult(Messages.hubClaimResult(1, false, "not planted", 4)))
end)

test("vow altar lease: the local use asks for it; granted, retail's screen opens here and its actions are recorded; the close sends them", function()
  local claims, opened, ranks = {}, 0, {}
  local gg = { UseShrineObject = function() opened = opened + 1 end,
    ShrineScreenRankUp = function(screen) ranks[#ranks + 1] = "up:" .. screen.SelectedItem.Data.Name end,
    ShrineScreenRankDown = function(screen) ranks[#ranks + 1] = "down:" .. screen.SelectedItem.Data.Name end,
    ShrineLogicResetAll = function() ranks[#ranks + 1] = "reset" end,
    CloseShrineUpgradeScreen = function() ranks[#ranks + 1] = "close" end,
    thread = function(fn, ...) return fn(...) end }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  gs.hubClaim = function(kind, target, arg, multi, acts, onAnswer)
    claims[#claims + 1] = { kind = kind, target = target, acts = acts, onAnswer = onAnswer }
    return true
  end
  local altar = { ObjectId = 589694 }
  gg.UseShrineObject(altar, {})
  eq(#claims, 0, "puppet mode: refused"); eq(opened, 0)
  Gate.setMode(gs, gg, "local")
  gg.UseShrineObject(altar, {})
  eq(claims[1].kind, "shrine"); eq(claims[1].target, 589694); eq(opened, 0, "nothing opens before the grant")
  gg.UseShrineObject(altar, {})
  eq(#claims, 1, "one request at a time")
  claims[1].onAnswer({ ok = true, id = 1 })
  eq(opened, 1, "granted: retail's own UseShrineObject opens the screen here")
  local screen = { SelectedItem = { Data = { Name = "EnemyDamageShrineUpgrade" } } }
  gg.ShrineScreenRankUp(screen); gg.ShrineScreenRankUp(screen); gg.ShrineScreenRankDown(screen); gg.ShrineLogicResetAll(screen)
  eq(table.concat(ranks, ","), "up:EnemyDamageShrineUpgrade,up:EnemyDamageShrineUpgrade,down:EnemyDamageShrineUpgrade,reset",
    "retail's screen runs here (local UI)")
  gg.CloseShrineUpgradeScreen(screen)
  local close = claims[2]
  eq(close.kind, "shrineClose"); eq(close.target, 589694)
  local acts = {}
  for _, a in ipairs(close.acts) do acts[#acts + 1] = a.op .. ":" .. tostring(a.name) end
  eq(table.concat(acts, ","), "up:EnemyDamageShrineUpgrade,up:EnemyDamageShrineUpgrade,down:EnemyDamageShrineUpgrade,reset:nil")
  assert(Messages.validHubClaim(Messages.hubClaim(2, "shrineClose", 589694, nil, nil, close.acts)))
  assert(not Messages.validHubClaim(Messages.hubClaim(2, "shrineClose", 589694)), "a close carries its actions")
  assert(not Messages.validHubClaim(Messages.hubClaim(2, "shrine", 589694, nil, nil, close.acts)), "an open carries none")
  -- Denied (another seat holds it): nothing opens.
  gg.UseShrineObject(altar, {})
  claims[3].onAnswer({ ok = false, id = 3, why = "held by seat 2" })
  eq(opened, 1)
  local line
  local out = {}
  Status.lines(gs, gg, out)
  for _, l in ipairs(out) do if l:find("^gateShrine ") then line = l end end
  assert(line:find("gateShrine asked=2 granted=1 denied=1 closed=1 refused=1 open=false", 1, true), line)
end)

test("world clock: a local hub event's time passage asks the authority; the guest's plots, cauldron and mailbox do not tick here", function()
  local claims, ran = {}, {}
  local gg = { GardenTimeTick = function() ran[#ran + 1] = "garden" end, CookTimeTick = function() ran[#ran + 1] = "cook" end,
    MailboxTimeTick = function() ran[#ran + 1] = "mailbox" end }
  -- Retail's own caller (HubPresentation.lua:1269 TimePassesPresentation) calls the clock functions.
  gg.TimePasses = function(n) gg.GardenTimeTick({ Ticks = n, UpdatePlotPresentation = true }); gg.CookTimeTick({ Ticks = n }) end
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  gs.hubClaim = function(kind, target, arg) claims[#claims + 1] = table.concat({ kind, target, arg }, ":"); return true end
  gg.TimePasses(10)
  eq(#claims, 0, "puppet mode: refused"); eq(#ran, 0)
  Gate.setMode(gs, gg, "local")
  gg.TimePasses(10)
  gg.MailboxTimeTick()
  eq(table.concat(claims, ","), "time:10:GardenTimeTick,time:10:CookTimeTick,time:1:MailboxTimeTick", "time claims")
  eq(#ran, 0, "no local tick: time passes once, on the authority")
  assert(Messages.validHubClaim(Messages.hubClaim(1, "time", 10, "GardenTimeTick")))
  assert(not Messages.validHubClaim(Messages.hubClaim(1, "time", 10)), "a time claim names its clock function")
  local out, line = {}, nil
  Status.lines(gs, gg, out)
  for _, l in ipairs(out) do if l:find("^gateClock ") then line = l end end
  assert(line:find("gateClock asked=3 refused=2", 1, true), line)
end)

test("vow altar lease on the guest: no sync check while it holds the lease; the close's answer ends it", function()
  local st = HubLocal.new()
  local sent = {}
  st.send = function(msg) sent[#sent + 1] = msg end
  st.installedId = 4
  local g = { GameState = { Resources = {}, ShrineUpgrades = {} }, CurrentRun = {} }
  HubLocal.claimSent(st, 1, "shrine", 589694)
  HubLocal.claimResult(st, Messages.hubClaimResult(1, true, nil, 5))
  HubLocal.check(st, g, 100)
  eq(#sent, 0, "the holder's vows differ by its open screen: not compared")
  HubLocal.claimSent(st, 2, "shrineClose", 589694)
  HubLocal.claimResult(st, Messages.hubClaimResult(2, true, nil, 6))
  HubLocal.check(st, g, 200)
  eq(#sent, 1); eq(sent[1].t, "hubCheck")
  -- The Chaos trial is world-derived in local mode: not compared.
  g.GameState.ActiveShrineBounty = "BountyA"
  eq(HubLocal.checkedWorld(g.GameState).ActiveShrineBounty, nil)
end)

test("claim: after a world reinstall the guest sets its garden plots up again from the new world (retail SetupGardenPlot)", function()
  local setups, destroyed = {}, {}
  local newWorld = { [558335] = { SeedName = nil, ReadyForHarvest = false } }
  local plot = { ObjectId = 558335, OnUsedFunctionName = "UseGardenPlot", SeedName = "SeedMystery", ReadyForHarvest = true, PlantId = 77 }
  local gg = { GameState = { GardenPlots = { [558335] = plot } }, MapState = { ActiveObstacles = {} },
    Destroy = function(a) destroyed[#destroyed + 1] = a.Id end,
    SetupGardenPlot = function(p)
      for k, v in pairs(newWorld[p.ObjectId] or {}) do p[k] = v end
      setups[#setups + 1] = p.ObjectId
    end }
  eq(HubLocal.refreshGarden(gg, gg.GameState.GardenPlots), 1, "the plot (a GardenPlots entry, not an active obstacle) set up again")
  eq(destroyed[1], 77, "its old plant destroyed first"); eq(setups[1], 558335)
  eq(plot.SeedName, nil); eq(plot.ReadyForHarvest, false, "the new world's values")
end)

test("hub exit lock: after a world reinstall records HecateAboutChronosBossW01, door 391697 unblocks on the guest", function()
  local unblocked, checked = 0, 0
  local hecate = { Name = "NPC_Hecate_01", NextInteractLines = { Name = "HecateAboutChronosBossW01", PlayOnce = true } }
  local door = {
    ObjectId = 391697,
    BlockedByNarrative = true,
    SetupEvents = {
      { FunctionName = "BlockHubExitForNarrative", GameStateRequirements = { queued = true } },
    },
  }
  local gg = {
    GameState = { TextLinesRecord = {} },
    MapState = { ActiveObstacles = { [391697] = door } },
    ActiveEnemies = { [10] = hecate },
    CheckAvailableTextLines = function(u) checked = checked + 1 end,
    IsGameStateEligible = function() return hecate.NextInteractLines ~= nil end,
    UnblockHubExitForNarrative = function() door.BlockedByNarrative = false; unblocked = unblocked + 1 end,
  }
  eq(HubLocal.refreshHubExit(gg), 0, "still blocked before line is recorded")
  eq(door.BlockedByNarrative, true)
  gg.GameState.TextLinesRecord.HecateAboutChronosBossW01 = true
  eq(HubLocal.refreshHubExit(gg), 1, "unblocked once line is recorded")
  eq(hecate.NextInteractLines, nil, "stale PlayOnce queued line cleared")
  eq(checked, 1, "CheckAvailableTextLines refreshed")
  eq(unblocked, 1, "UnblockHubExitForNarrative called")
  eq(door.BlockedByNarrative, false, "door 391697 unblocked")
end)

test("reinstall: Hub_Main exit 391697 unblocks on guests once BlockHubExitForNarrative requirements no longer hold (S8.3)", function()
  local unblocked = 0
  local exitObs = {
    ObjectId = 391697,
    BlockedByNarrative = true,
    SetupEvents = {
      { FunctionName = "BlockHubExitForNarrative", GameStateRequirements = { tag = "timeStopAffordable" } },
    },
  }
  local eligible = true
  local gg = {
    MapState = { ActiveObstacles = { [391697] = exitObs } },
    IsGameStateEligible = function(_, req) return req.tag == "timeStopAffordable" and eligible end,
    UnblockHubExitForNarrative = function()
      unblocked = unblocked + 1
      exitObs.BlockedByNarrative = false
    end,
  }
  eq(HubLocal.refreshHubExit(gg), 0, "stays blocked while TimeStop is still affordable and unbought")
  eq(exitObs.BlockedByNarrative, true); eq(unblocked, 0)
  eligible = false
  eq(HubLocal.refreshHubExit(gg), 1, "unblocks once TimeStop is purchased and requirements clear")
  eq(exitObs.BlockedByNarrative, false); eq(unblocked, 1)
  eq(HubLocal.refreshHubExit(gg), 0, "idempotent once unblocked")
  -- Dynamic semantic lookup works for any obstacle ID (not hardcoded to 391697).
  local otherDoor = { ObjectId = 888001, BlockedByNarrative = true, SetupEvents = {} }
  local gg2 = { MapState = { ActiveObstacles = { [888001] = otherDoor } } }
  eq(HubLocal.refreshHubExit(gg2), 1, "unblocks narrative-blocked door regardless of object ID")
  eq(otherDoor.BlockedByNarrative, false)
end)

test("departure: a seat's retail block removed outside any seat's task (after StartNewRun) is cleared (p7 rule)", function()
  local SeatBlock = env.import("hack/seat_block.lua")
  local game = setmetatable({ session = Session.new("serve") }, { __index = SeatBlock.methods })
  local target = 1
  game.SeatBlockTarget = function() return target, false end
  game.StockSeat = function() return 1 end
  local engine = {}
  local function addBlock(a) engine[a.Name] = true end
  local function removeBlock(a) engine[a.Name] = nil end
  game:SeatInputBlockCall(addBlock, true, { Name = "StartOver" }) -- StartOver in the departing seat's task
  eq(engine.StartOver, true, "the stock seat's holding started: engine block")
  eq(game:SeatStockBlocks(1).reasons["stock:StartOver"], true, "seat 1 holds it")
  target = nil -- StartNewRun: a new CurrentRun, no seat subject
  game:SeatInputBlockCall(removeBlock, false, { Name = "StartOver" })
  eq(engine.StartOver, nil, "engine block removed")
  eq(game:SeatStockBlocks(1), nil, "seat 1 no longer holds it")
end)

test("rejoin: the uplink waits for the new connection's commit; a resume install keeps the seat's unacknowledged changes", function()
  local st = HubLocal.new()
  st.mode = "local"
  st.uplinkBase = { GameState = { TextLinesRecord = { A = true } }, CurrentRun = {} }
  local gg = { GameState = { TextLinesRecord = { A = true, OfflineLine = true } }, CurrentRun = {}, HubRoomData = {},
    thread = function() end, LoadMap = function() end }
  HubLocal.resetStream(st) -- a reconnect while local
  local up = SeatUplink.new()
  eq(HubLocal.uplinkStep(st, up, gg), false, "held: nothing goes up, nothing is checked")
  eq(up.commits, 0)
  -- The new connection's resume commit (the authority's state: no OfflineLine, a newer record of its own).
  st.ready = { id = 9, serial = 1, head = { kind = "resume", map = "Hub_Main" },
    value = { GameState = { TextLinesRecord = { A = true, B = true } }, CurrentRun = {} } }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  HubLocal.install(st, gg, Gate, gs)
  eq(gg.GameState.TextLinesRecord.B, true, "the authority's state installed")
  eq(gg.GameState.TextLinesRecord.OfflineLine, true, "the seat's offline change kept on top")
  eq(st.uplinkHold, nil, "the uplink goes on")
  local sent = {}
  st.send = function(msg) sent[#sent + 1] = msg end
  eq(HubLocal.uplinkStep(st, up, gg), false, "the kept change goes up")
  eq(sent[1].t, "seatDelta"); eq(sent[1].ops[1].path[3], "OfflineLine")
end)

test("rejoin with orphaned hub inflight uplink: resume install clears stale inflight so hubMerge never deadlocks H2TMerge", function()
  local st = HubLocal.new()
  st.mode = "local"
  st.uplinkBase = { GameState = { TextLinesRecord = { A = true } }, CurrentRun = {} }
  local blocks, unblocks = {}, {}
  local gg = {
    GameState = { TextLinesRecord = { A = true, OfflineLine = true } },
    CurrentRun = {}, HubRoomData = {},
    thread = function() end, LoadMap = function() end,
    AddInputBlock = function(a) blocks[#blocks + 1] = a.Name end,
    RemoveInputBlock = function(a) unblocks[#unblocks + 1] = a.Name end,
  }
  -- Simulate an inflight hub uplink orphaned when the previous TCP connection died,
  -- plus an open stale merge hold from the dead connection.
  local up = SeatUplink.new()
  up.v = 82
  up.inflight = { v = 83, base = 82, ops = {}, owner = "hub" }
  st.merge = { id = 3, map = "Hub_PreRun", state = "flush", held = true }

  HubLocal.resetStream(st)
  eq(st.merge.stale, true, "old merge marked stale on reconnect")

  -- Next frame before resume installs: stale H2TMerge lock is immediately released
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  local view = { snaps = { { tick = 100, room = { name = "Hub_Main", inst = 6, mode = "local", ld = 6 } } }, uplink = up }
  HubLocal.frame(st, view, gg, Gate, gs)
  eq(st.merge, nil, "stale merge cleared")
  eq(unblocks[#unblocks], "H2TMerge", "stale H2TMerge input block released")

  -- Resume commit installs on Hub_Main: clears orphaned hub inflight & rebases OfflineLine
  local sent = {}
  st.send = function(msg) sent[#sent + 1] = msg end
  st.ready = { id = 10, serial = 1, head = { kind = "resume", map = "Hub_Main", load = 6 },
    value = { GameState = { TextLinesRecord = { A = true } }, CurrentRun = {} } }
  HubLocal.install(st, gg, Gate, gs, up)
  eq(SeatUplink.idle(up), true, "orphaned hub inflight cleared on resume install")

  -- Now hubMergeReq(4) arrives on Hub_Main: must flush rebased diff, ack, send hubMergeReady, and unlock!
  HubLocal.mergeMessage(st, Messages.hubMergeReq(4, "Hub_Main"))
  HubLocal.frame(st, view, gg, Gate, gs) -- sends rebased seatDelta/seatCommit (v=83) and holds H2TMerge
  eq(blocks[#blocks], "H2TMerge")
  eq(SeatUplink.idle(up), false, "fresh rebased uplink in flight")

  SeatUplink.receive(up, Messages.seatAck(83))
  HubLocal.frame(st, view, gg, Gate, gs) -- acked -> sends hubMergeReady(4, 83)
  local sawReady = false
  for _, m in ipairs(sent) do if m.t == "hubMergeReady" and m.id == 4 then sawReady = true end end
  eq(sawReady, true, "hubMergeReady sent without deadlock")

  HubLocal.mergeMessage(st, Messages.hubMergeDone(4, 10))
  HubLocal.frame(st, view, gg, Gate, gs)
  eq(st.merge, nil, "merge completed cleanly")
  eq(unblocks[#unblocks], "H2TMerge", "H2TMerge input block unlocked after merge")
end)

test("Connection Epoch: HubLocal.onEpochChange clears remote shrine lease and orphaned talk inflight in local mode", function()
  local st = HubLocal.new()
  st.mode = "local"
  st.lease = 77
  st.merge = { id = 9, map = "Hub_Main", state = "flush", held = true }
  local up = SeatUplink.new()
  up.v = 12
  up.inflight = { v = 13, base = 12, ops = {}, owner = "talk" }
  HubLocal.onEpochChange(st, up, 3)
  eq(st.epoch, 3)
  eq(st.lease, nil, "shrine lease invalidated on epoch change")
  eq(st.merge.stale, true, "merge hold marked stale on epoch change")
  eq(SeatUplink.idle(up), true, "orphaned talk inflight cleared in Crossroads local mode")
end)

-- ---- main story dialogue as a sync point in local mode (H7) -----------------------------------
test("talk sync: in local mode a main story PlayTextLines becomes a request; other lines play locally", function()
  local played, asked = {}, {}
  local gg = { PlayTextLines = function(source, lines) played[#played + 1] = lines.Name end }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  gs.hubTalk = function(npc, lines) asked[#asked + 1] = npc .. ":" .. lines; return true end
  local marks = { TestMain = true }
  gs.isMainlineTest = function(name) return marks[name] end
  Gate.setMode(gs, gg, "local")
  gg.PlayTextLines({ Name = "NPC_Hecate_01", ObjectId = 77 }, { Name = "TestMain" })
  eq(table.concat(asked, ","), "NPC_Hecate_01:TestMain", "a sync request"); eq(#played, 0, "not played locally")
  gg.PlayTextLines({ Name = "NPC_Hecate_01", ObjectId = 77 }, { Name = "TestPrivate" })
  eq(table.concat(played, ","), "TestPrivate", "a private line plays in this Crossroads"); eq(#asked, 1)
  assert(Messages.validHubTalk(Messages.hubTalk("NPC_Hecate_01", "TestMain")))
end)

test("talk sync: gather by positions -> every seat holds and flushes -> dialog's UseNpc (gathered) -> at its end world+personal to all, holds end", function()
  local Talk = env.import("hack/hub_talk.lua").methods
  local g, game = authority()
  env.rom.game = g
  local mt = getmetatable(game)
  setmetatable(game, { __index = function(t, k) return Talk[k] or mt.__index(t, k) end })
  g.hubRoom = g.HubRoomData.Hub_Main
  g.ActiveEnemies = { [500] = { Name = "NPC_Hecate_01", ObjectId = 500 } }
  g.GetLocation = function() return { X = 100, Y = 200 } end
  game.OnlineSeats = function(self) return Session.onlineSeats(self.session) end
  game.TalkMainlineDialogue = function(_, name) return name == "TestMain" end
  local used
  game.UseNpc = function(self, seat, npc)
    local pre = self.talk and self.talk.preGathered
    used = { seat = seat, npc = npc.Name, gathered = pre and pre.seat }
    assert(self.talkGathered == nil, "ad-hoc self.talkGathered retired (B11)")
    self.talk = { shared = { current = { by = seat } }, counts = { started = 1, finished = 0 } }
    return "started"
  end
  local commits = {}
  game.MirrorCommit = function(_, seat, info) commits[#commits + 1] = seat .. ":" .. info.kind .. ":" .. info.part; return 40 + #commits end
  game:HubPosition(1, Messages.hubPos("Hub_Main", 110, 200, 0), 1)
  game:HubPosition(2, Messages.hubPos("Hub_PreRun", 0, 0, 0), 1)
  eq(game:HubTalk(1, Messages.hubTalk("NPC_Hecate_01", "TestMain"), 1), "opened")
  assert(game:HubTalkLines()[1]:match("state=gathering ok=1 missing=2:map "), game:HubTalkLines()[1])
  local _, why = game:HubTalk(1, Messages.hubTalk("NPC_Hecate_01", "TestPrivate"), 1)
  eq(why ~= nil, true, "a private line is not a sync point")
  game:HubPosition(2, Messages.hubPos("Hub_Main", 150, 210, 0), 2)
  game:HubTalkStep(2)
  assert(game:HubTalkLines()[1]:match("state=flush "), game:HubTalkLines()[1])
  local reqs = {}
  for seat = 1, 2 do for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "hubMergeReq" then reqs[seat] = msg.id end end end
  assert(reqs[1] and reqs[2], "both seats hold and flush")
  game:HubMergeReady(1, Messages.hubMergeReady(reqs[1], 0), 3)
  eq(used, nil, "waits for every online seat")
  game:HubMergeReady(2, Messages.hubMergeReady(reqs[2], 0), 3)
  eq(used and used.seat, 1, "dialog's UseNpc in the initiator's context"); eq(used.npc, "NPC_Hecate_01")
  eq(used.gathered, 1, "its main story gathering is this one")
  game:HubTalkStep(4)
  eq(#commits, 0, "nothing committed while the dialogue plays")
  game.talk.shared.current = nil -- the dialogue ended (dialog counts it finished)
  game.talk.counts.finished = 1
  game:HubTalkStep(5)
  eq(table.concat(commits, ","), "1:reinstall:all,2:reinstall:all", "world and each seat's records to every seat")
  local done = {}
  for seat = 1, 2 do for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "hubMergeDone" then done[seat] = msg.v end end end
  eq(done[1], 41); eq(done[2], 42, "each seat's hold ends with its commit")
  assert(game:HubTalkLines()[1]:match("^hubTalk served=1 .* state=done "), game:HubTalkLines()[1])
end)

test("world purchase in local mode: everyone confirmed -> holds and flush -> perseat runs it -> after its world effect, world+personal to all, holds end", function()
  local Talk = env.import("hack/hub_talk.lua").methods
  local g, game = authority()
  env.rom.game = g
  local mt = getmetatable(game)
  setmetatable(game, { __index = function(t, k) return Talk[k] or mt.__index(t, k) end })
  g.hubRoom = g.HubRoomData.Hub_Main
  game.OnlineSeats = function(self) return Session.onlineSeats(self.session) end
  local commits = {}
  game.MirrorCommit = function(_, seat, info) commits[#commits + 1] = seat .. ":" .. info.part; return 60 + #commits end
  local p = { item = "WorldUpgradeToolsShop", initiator = 2, confirmed = { [1] = true, [2] = true } }
  game.worldBuy = p
  eq(game:HubBuyBeforeExecute(p, 1), true, "waits: the seats flush first")
  eq(game:HubBuyBeforeExecute(p, 1), true, "still flushing")
  local reqs = {}
  for seat = 1, 2 do for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "hubMergeReq" then reqs[seat] = msg.id end end end
  assert(reqs[1] and reqs[2], "both seats hold and flush")
  game:HubMergeReady(1, Messages.hubMergeReady(reqs[1], 0), 2)
  game:HubMergeReady(2, Messages.hubMergeReady(reqs[2], 0), 2)
  eq(game:HubBuyBeforeExecute(p, 3), false, "every increment up: perseat runs it now")
  -- perseat ran it: paid, its world effect still running.
  game.worldBuy, game.worldBuyLast = nil, { result = "done" }
  game:HubBuyStep(4)
  eq(#commits, 0, "waits for the world effect's task")
  game.worldBuyLast.effectDone = true
  game:HubBuyStep(5)
  eq(table.concat(commits, ","), "1:all,2:all", "the world and each seat's wallet to every seat")
  local done = 0
  for seat = 1, 2 do for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "hubMergeDone" then done = done + 1 end end end
  eq(done, 2, "both holds end")
  local line
  for _, l in ipairs(game:HubTalkLines()) do if l:match("^hubBuy ") then line = l end end
  assert(line:match("^hubBuy done=1 item=WorldUpgradeToolsShop initiator=2 state=done "), line)
  assert(Messages.validHubBuy(Messages.hubBuy("start", "WorldUpgradeToolsShop")))
  assert(Messages.validHubBuy(Messages.hubBuy("confirm")))
  assert(not Messages.validHubBuy(Messages.hubBuy("start")), "a start names its item")
end)

test("gift sync: a main story gift tier given locally becomes a request; an ordinary gift stays local (personal)", function()
  local given, asked = {}, {}
  local gg = { GiveGift = function(target, resource, amount, lines) given[#given + 1] = lines.Name end }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  gs.hubGift = function(npc, resource, amount, lines) asked[#asked + 1] = table.concat({ npc, resource, amount, lines }, ":"); return true end
  Gate.setMode(gs, gg, "local")
  gg.GiveGift({ Name = "NPC_Hecate_01" }, "GiftPoints", 1, { Name = "HecateGift01" }) -- a tier before HecateGift08 (main story)
  eq(table.concat(asked, ","), "NPC_Hecate_01:GiftPoints:1:HecateGift01", "a team gift request"); eq(#given, 0)
  gg.GiveGift({ Name = "NPC_Hecate_01" }, "GiftPoints", 1, { Name = "SomePrivateGift" })
  eq(table.concat(given, ","), "SomePrivateGift", "an ordinary gift is the seat's own: given here")
  assert(Messages.validHubGift(Messages.hubGift("NPC_Hecate_01", "GiftPoints", 1, "HecateGift01")))
end)

test("gift sync: gathered and flushed, the authority gives it with perseat's TeamGift (the NPC's gift lines), world+personal to all at the end", function()
  local Talk = env.import("hack/hub_talk.lua").methods
  local g, game = authority()
  env.rom.game = g
  local mt = getmetatable(game)
  setmetatable(game, { __index = function(t, k) return Talk[k] or mt.__index(t, k) end })
  g.hubRoom = g.HubRoomData.Hub_Main
  local lines = { Name = "HecateGift01" }
  g.ActiveEnemies = { [500] = { Name = "NPC_Hecate_01", ObjectId = 500, GiftTextLineSets = { HecateGift01 = lines } } }
  g.GetLocation = function() return { X = 100, Y = 200 } end
  game.OnlineSeats = function(self) return Session.onlineSeats(self.session) end
  local gave
  game.TeamGift = function(self, seat, npc, resource, amount, l)
    gave = { seat = seat, npc = npc.Name, resource = resource, amount = amount, lines = l }
    self.talk = { shared = { current = { by = seat } } }
    return { result = "given", team = true }
  end
  local commits = {}
  game.MirrorCommit = function(_, seat, info) commits[#commits + 1] = seat .. ":" .. info.part; return 70 + #commits end
  game:HubPosition(1, Messages.hubPos("Hub_Main", 110, 200, 0), 1)
  game:HubPosition(2, Messages.hubPos("Hub_Main", 120, 200, 0), 1)
  eq(game:HubGift(1, Messages.hubGift("NPC_Hecate_01", "GiftPoints", 1, "HecateGift01"), 1), "opened")
  local reqs = {}
  for seat = 1, 2 do for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "hubMergeReq" then reqs[seat] = msg.id end end end
  game:HubMergeReady(1, Messages.hubMergeReady(reqs[1], 0), 2)
  game:HubMergeReady(2, Messages.hubMergeReady(reqs[2], 0), 2)
  eq(gave and gave.seat, 1); eq(gave.lines, lines, "the NPC's own gift lines"); eq(gave.resource, "GiftPoints")
  game.talk.shared.current = nil
  game:HubTalkStep(3)
  eq(table.concat(commits, ","), "1:all,2:all", "world and each seat's records and wallet to every seat")
end)

-- ---- presence relay (H3, D073 display data) ---------------------------------------------
test("presence: the authority relays the other seats' newest positions, only when changed", function()
  local g, game = authority()
  env.rom.game = g
  g.hubRoom = g.HubRoomData.Hub_Main
  game.session.slots[1].name, game.session.slots[2].name = "Guest1", "Guest2"
  game:HubPosition(1, Messages.hubPos("Hub_Main", 100, 200, 90), 1)
  local m2 = assert(game:HubPeersFor(2), "seat 2 gets seat 1")
  assert(Messages.validHubPeers(m2), "valid hubPeers")
  eq(#m2.peers, 1, "only the other seat")
  eq(m2.peers[1].s, 1, "seat 1")
  eq(m2.peers[1].name, "Guest1", "its name")
  local m1 = game:HubPeersFor(1)
  eq(#m1.peers, 0, "seat 1 does not get itself")
  eq(game:HubPeersFor(2), nil, "nothing new")
  game:HubPosition(1, Messages.hubPos("Hub_PreRun", 5, 6, 0, "talk", nil, "WeaponAxe"), 2)
  m2 = assert(game:HubPeersFor(2), "a change is sent")
  eq(m2.peers[1].map, "Hub_PreRun", "the new map")
  eq(m2.peers[1].busy, "talk", "busy")
  eq(m2.peers[1].wpn, "WeaponAxe", "weapon relayed in hubPeers")
  assert(Messages.validHubPeers(m2), "valid hubPeers with wpn")
  Session.release(game.session, 1, "closed", 3)
  local m3 = assert(game:HubPeersFor(2), "a seat going offline is a change, nothing moved")
  eq(#m3.peers, 0, "an offline seat is not relayed")
  assert(not Messages.validHubPos(Messages.hubPos("Hub_Main", 0 / 0, 1, 0)), "NaN refused")
  assert(not Messages.validHubPos(Messages.hubPos("Hub_Main", 1, 1, 0, nil, nil, "bad wpn")), "invalid wpn refused")
end)

test("presence: a local guest sends its position when it changes and draws only the peers on its map", function()
  local things, nextId = {}, 7000
  local g = {
    CurrentHubRoom = { Name = "Hub_Main" },
    WeaponSets = { HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponDagger", "WeaponAxe" } },
    CurrentRun = { Hero = { ObjectId = 40000, Weapons = { WeaponStaffSwing = true } } },
    SessionState = { MapLoads = 3 },
  }
  things[40000] = { x = 10, y = 20, a = 0 }
  g.GetLocation = function(args) local t = things[args.Id]; return t and { X = t.x, Y = t.y } end
  g.GetAngle = function(args) return things[args.Id] and things[args.Id].a or 0 end
  g.IdExists = function(args) return things[args.Id] ~= nil end
  g.SpawnObstacle = function(args) nextId = nextId + 1; things[nextId] = { x = args.LocationX or 0, y = args.LocationY or 0, a = 0 }; return nextId end
  g.Teleport = function(args) local t = things[args.Id]; if t then t.x, t.y = args.OffsetX, args.OffsetY end end
  g.SetAngle = function(args) things[args.Id].a = args.Angle end
  g.Destroy = function(args) things[args.Id] = nil end
  for _, name in ipairs({ "SetThingProperty", "SetScale", "SetAnimation", "SetAlpha", "UseableOff", "SetInvulnerable",
    "RemoveFromGroup", "SetUnitProperty", "Attach", "CreateTextBox", "ModifyTextBox", "SetColor", "StopAnimation",
    "CreateAnimation", "SetUntargetable", "IgnoreGravity", "AddOutline" }) do g[name] = g[name] or function() return 1 end end
  local st = HubLocal.new()
  st.mode, st.seat = "local", 2
  local sent = {}
  st.send = function(msg) sent[#sent + 1] = msg end
  HubLocal.presence(st, g)
  eq(#sent, 1, "first position sent")
  assert(Messages.validHubPos(sent[1]), "valid")
  eq(sent[1].map, "Hub_Main", "map")
  eq(sent[1].wpn, "WeaponStaffSwing", "initial weapon sent")
  st.nextPos = 0
  HubLocal.presence(st, g)
  eq(#sent, 1, "unchanged: not sent again")
  things[40000].x = 50
  HubLocal.presence(st, g)
  eq(#sent, 2, "moved: sent")
  -- Weapon swap in Crossroads triggers hubPos update with new wpn
  g.CurrentRun.Hero.Weapons = { WeaponAxe = true }
  st.nextPos = 0
  HubLocal.presence(st, g)
  eq(#sent, 3, "weapon swap triggers hubPos")
  eq(sent[3].wpn, "WeaponAxe", "new weapon in hubPos")
  st.peers = { { s = 1, map = "Hub_Main", x = 300, y = 400, a = 45, name = "Guest1" },
    { s = 3, map = "Hub_PreRun", x = 1, y = 1, a = 0, name = "Guest3" }, { s = 2, map = "Hub_Main", x = 0, y = 0, a = 0 } }
  HubLocal.presence(st, g)
  eq(st.drawn, 1, "only seat 1: same map, not itself")
  local p = st.puppets.byKey["peer:1"]
  assert(p and things[p.id], "a puppet for seat 1")
  eq(things[p.id].x, 300, "placed x")
  eq(things[p.id].y, 400, "placed y")
  st.peers[1].x = 350
  -- Advance frame clock past smoothing settle window so interpolated peer converges to 350
  st.peerMotion["peer:1"].at = (st.peerMotion["peer:1"].at or 0) - 0.25
  HubLocal.presence(st, g)
  assert(things[p.id].x > 300 and things[p.id].x <= 350, "follows the relay smoothly: " .. tostring(things[p.id].x))
  for _ = 1, 12 do
    st.peerMotion["peer:1"].at = (st.peerMotion["peer:1"].at or 0) - 0.05
    HubLocal.presence(st, g)
  end
  assert(math.abs(things[p.id].x - 350) < 0.5, "converges to relay x=350: " .. tostring(things[p.id].x))
  st.peers[1].map = "Hub_PreRun"
  HubLocal.presence(st, g)
  eq(st.drawn, 0, "seat 1 left for another map")
  eq(st.puppets.byKey["peer:1"], nil, "its puppet removed")
  local lines = {}
  HubLocal.lines(st, g, lines)
  assert(lineOf(lines, "hubPeers"):match("^hubPeers sent=3 "), lineOf(lines, "hubPeers"))
end)

-- ---- guest gate: local policy -------------------------------------------------------
local function fakeGame()
  local g = { SessionState = { BlockSpawns = false, BlockHeroDeath = false }, calls = {} }
  for _, name in ipairs({ "UseNPC", "UseWeaponKit", "LoadMap", "StartDeathLoop", "DeathAreaRoomTransition", "SetupObstacle",
    "RequestSave", "InvalidateCheckpoint", "UnlockAchievement", "SetRichPresence", "UseEscapeDoor", "UseDreamRunDoor",
    "SetConfigOption", "SpawnObstacle", "CheckQuestStatus", "Kill" }) do
    g[name] = function(args) g.calls[#g.calls + 1] = name; return name == "SpawnObstacle" and 99 or true end
  end
  g.SetPlayerInvulnerable = function() end
  g.thread = function(fn, ...) return fn(...) end
  return g
end

test("gate: puppet mode refuses, local mode passes all but persist/platform/sync entries", function()
  local g = fakeGame()
  local st = Gate.new()
  Gate.install(st, g, "test")
  g.SessionState.BlockSpawns, g.SessionState.BlockHeroDeath = true, true
  st.sessionSaved = { table = g.SessionState, BlockSpawns = false, BlockHeroDeath = false }
  g.UseNPC({})
  eq(#g.calls, 0, "puppet mode: UseNPC refused")
  Gate.setMode(st, g, "local")
  eq(g.SessionState.BlockSpawns, false, "spawn flag given back")
  eq(g.SessionState.BlockHeroDeath, false, "hero death flag given back")
  for _, name in ipairs({ "UseNPC", "UseWeaponKit", "StartDeathLoop", "DeathAreaRoomTransition", "SetupObstacle", "CheckQuestStatus", "Kill" }) do
    g.calls = {}
    g[name]({})
    eq(g.calls[1], name, name .. " passes in local mode")
  end
  g.calls = {}
  g.LoadMap({ Name = "Hub_PreRun" })
  eq(g.calls[1], "LoadMap", "a local hub door's LoadMap passes")
  for _, name in ipairs({ "RequestSave", "InvalidateCheckpoint", "UnlockAchievement", "SetRichPresence", "UseEscapeDoor", "UseDreamRunDoor" }) do
    g.calls = {}
    g[name]({})
    eq(#g.calls, 0, name .. " stays refused in local mode")
  end
  g.calls = {}
  g.SetConfigOption({ Name = "EasyModeIncremented", Value = true })
  eq(#g.calls, 0, "a persistent config option stays refused")
  g.SetConfigOption({ Name = "FlipMapThings", Value = false })
  eq(g.calls[1], "SetConfigOption", "a runtime option passes")
  g.calls = {}
  local args = { Name = "Melinoe", H2TView = true }
  eq(g.SpawnObstacle(args), 99, "a spawn passes")
  eq(args.H2TView, nil, "the view mark is stripped")
  Gate.setMode(st, g, "view")
  g.calls = {}
  g.UseNPC({})
  eq(#g.calls, 0, "back in puppet mode: refused again")
  eq(st.modes["local"], 1, "local count")
  eq(st.modes.view, 1, "view count")
end)

-- ---- guest: the mode switch ---------------------------------------------------------
test("guest: install on a local room, leave when the room is no longer local", function()
  local g = fakeGame()
  g.HubRoomData = { Hub_Main = { Name = "Hub_Main" } }
  local gs = Gate.new()
  Gate.install(gs, g, "test")
  local view = { snaps = {} }
  local st = HubLocal.new()
  local acks = {}
  st.send = function(msg) acks[#acks + 1] = msg end
  local stream = Stream.new()
  local state = { GameState = { x = 1 }, CurrentRun = { Hero = { IsDead = true } } }
  Stream.commitNow(stream, { "G.x", "R" }, function(name)
    if name == "R" then return GraphCodec.encode({ value = state.CurrentRun }) end
    return GraphCodec.encode({ value = state.GameState.x })
  end, { kind = "resume", map = "Hub_Main", current = "Hub_Main" }, 0)
  for _, msg in ipairs(Stream.take(stream, 1e9, 0, 1)) do HubLocal.receive(st, msg, 0) end
  -- A ready state alone does not switch: the room must be marked local.
  view.snaps[1] = { room = { name = "Hub_Main", inst = 3 } }
  eq(HubLocal.frame(st, view, g, Gate, gs), false, "not local yet")
  -- A local room whose commit is not here yet: the guest waits (holds its view, no puppet follow).
  local early = HubLocal.new()
  eq(HubLocal.frame(early, { snaps = { { tick = 5, room = { name = "Hub_Main", inst = 3, mode = "local" } } } }, g, Gate, gs), true, "waiting")
  eq(early.mode, "view", "still puppet mode while waiting")
  eq(early.waitingSince, 5, "waiting since tick 5")
  -- The gate never follows a hub map as a puppet room (PatchLogic.lua:738 would stop the game thread).
  local followed = Gate.follow(gs, g, "Hub_Main", 0)
  eq(followed, "hub map", "hub map refused")
  eq(gs.hubRefused, 1, "counted")
  view.snaps[2] = { room = { name = "Hub_Main", inst = 3, mode = "local" } }
  g.calls = {}
  eq(HubLocal.frame(st, view, g, Gate, gs), true, "local")
  eq(gs.mode, "local", "gate local")
  eq(g.GameState.x, 1, "GameState installed")
  eq(g.CurrentRun.Hero.IsDead, true, "the hub hero")
  eq(g.CurrentHubRoom, g.HubRoomData.Hub_Main, "hub session")
  eq(g.calls[1], "LoadMap", "the retail LoadMap of the hub")
  eq(st.installedId, 1, "installed")
  eq(acks[1].t, "hubAck", "acknowledged")
  g.calls = {}
  eq(HubLocal.frame(st, view, g, Gate, gs), true, "stays local, no second install")
  eq(#g.calls, 0, "no second load")
  view.snaps[3] = { room = { name = "Hub_PreRun", inst = 4 } }
  eq(HubLocal.frame(st, view, g, Gate, gs), false, "left")
  eq(gs.mode, "view", "gate back to default deny")
  eq(st.leaves, 1, "counted")
  local lines = {}
  HubLocal.lines(st, g, lines)
  assert(lineOf(lines, "hubLocal"):match("^hubLocal mode=view "), lineOf(lines, "hubLocal"))
end)

-- ---- D089: Flashback_Hub_Main conclusion as a main story sync point -------------------------
test("D089: flashback conclusion dialogues are main story (with NPC location) and ConcludeFlashback is refused locally", function()
  local played, asked, concluded = {}, {}, 0
  local gg = {
    PlayTextLines = function(source, lines) played[#played + 1] = lines.Name end,
    ConcludeFlashback = function() concluded = concluded + 1 end,
    GetLocation = function(args) return args.Id == 583639 and { X = 1234, Y = 5678 } or nil end,
  }
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  gs.hubTalk = function(npc, lines, x, y) asked[#asked + 1] = ("%s:%s:%s,%s"):format(npc, lines, tostring(x), tostring(y)); return true end
  Gate.setMode(gs, gg, "local")
  gg.PlayTextLines({ Name = "NPC_Hecate_Story_01", ObjectId = 583639 }, { Name = "HecateHideAndSeek03" })
  gg.PlayTextLines({ Name = "NPC_Chronos_01", ObjectId = 999 }, { Name = "ChronosNightmare01" })
  gg.ConcludeFlashback()
  eq(asked[1], "NPC_Hecate_Story_01:HecateHideAndSeek03:1234,5678", "HecateHideAndSeek03 intercepted with location")
  eq(asked[2], "NPC_Chronos_01:ChronosNightmare01:nil,nil", "ChronosNightmare01 intercepted without test marks")
  eq(#played, 0, "neither played locally")
  eq(concluded, 0, "ConcludeFlashback refused in local mode")
  assert(Messages.validHubTalk(Messages.hubTalk("NPC_Hecate_Story_01", "HecateHideAndSeek03", 1234, 5678)))
  assert(not Messages.validHubTalk(Messages.hubTalk("NPC_Hecate_Story_01", "HecateHideAndSeek03", 1234, nil)), "half coords rejected")
end)

test("D089: Flashback_Hub_Main end gathers (busy/far + D065/D066 prompt), flushes, runs once as initiator seat 2, loads Hub_Main, clears guest InFlashback", function()
  local Talk = env.import("hack/hub_talk.lua").methods
  local DialogueView = env.import("client/dialogue_view.lua")
  local g, game = authority()
  env.rom.game = g
  local mt = getmetatable(game)
  setmetatable(game, { __index = function(t, k) return Talk[k] or mt.__index(t, k) end })
  g.HubRoomData.Flashback_Hub_Main = { Name = "Flashback_Hub_Main" }
  g.hubRoom = g.HubRoomData.Flashback_Hub_Main
  g.SessionState = { MapLoads = 10, InFlashback = true }
  g.HeroData = { SubtitleColor = { 1, 1, 1, 1 }, AttachedAnimationName = "AdultLaurel", Portrait = "Portrait_Mel_Default" }
  g.CurrentRun.Hero = { ObjectId = 40000, IsDead = true, SubtitleColor = { 0, 0, 0, 1 }, LineHistoryName = "PlayerUnit_Flashback",
    AttachedAnimationName = "LaurelCindersSpawner_Young", Portrait = "Portrait_Mel_Child_01" }
  local hecateLines = { Name = "HecateHideAndSeek03" }
  g.ActiveEnemies = { [583639] = { Name = "NPC_Hecate_Story_01", ObjectId = 583639, InteractDistance = 200,
    InteractTextLineSets = { HecateHideAndSeek03 = hecateLines } } }
  g.GetLocation = function() return { X = 100, Y = 200 } end
  local eligibleSeat
  g.IsTextLineEligible = function(_, _, lines) return lines == hecateLines end
  game.InSeatContext = function(_, seat, fn, ...) eligibleSeat = seat; return fn(...) end
  game.OnlineSeats = function(self) return Session.onlineSeats(self.session) end
  game.TalkMainlineDialogue = function(_, name) return name == "HecateHideAndSeek03" end
  local loadedMaps = {}
  g.LoadMap = function(args) loadedMaps[#loadedMaps + 1] = args.Name end
  local used
  game.UseNpc = function(self, seat, npc)
    used = { seat = seat, npc = npc.Name, queued = npc.H2TQueued and npc.H2TQueued[seat] and npc.H2TQueued[seat].Name }
    self.talk = { shared = { current = { by = seat } }, counts = { started = 1, finished = 0 } }
    return "started"
  end
  -- Seat 2 triggers at spot (900, 800) while seat 1 is busy talking and far away.
  game:HubPosition(2, Messages.hubPos("Flashback_Hub_Main", 910, 800, 0), 1)
  game:HubPosition(1, Messages.hubPos("Flashback_Hub_Main", 100, 200, 0, "talk"), 1)
  eq(game:HubTalk(2, Messages.hubTalk("NPC_Hecate_Story_01", "HecateHideAndSeek03", 900, 800), 1), "opened")
  assert(game:HubTalkLines()[1]:match("initiator=2 state=gathering ok=2 missing=1:busy "), game:HubTalkLines()[1])
  local gat = game:HubTalkGatherView(2)
  assert(Messages.validGather(gat), "room.gat valid")
  eq(gat.by, 2); eq(gat.wait[1], "talking"); eq(gat.wait[2], "ok")
  -- D065/D066 prompt texts by role (initiator vs other).
  local tInit = DialogueView.gatherTexts(gat, 2, { "Guest1", "Guest2" })
  local tOther = DialogueView.gatherTexts(gat, 1, { "Guest1", "Guest2" })
  assert(#tInit == 2 and tInit[2]:find("Guest1", 1, true), "initiator sees missing seat 1")
  assert(#tOther == 1 and tOther[1]:find("Guest2", 1, true), "other sees initiator seat 2")
  -- Seat 1 finishes talking, still far -> missing=1:far.
  game:HubPosition(1, Messages.hubPos("Flashback_Hub_Main", 100, 200, 0), 2)
  game:HubTalkStep(2)
  assert(game:HubTalkLines()[1]:match("missing=1:far "), game:HubTalkLines()[1])
  eq(game:HubTalkGatherView(2).wait[1], "far")
  -- Seat 1 walks to Hecate -> flush -> both seats ready -> UseNpc runs in seat 2's context with HecateHideAndSeek03 queued.
  game:HubPosition(1, Messages.hubPos("Flashback_Hub_Main", 950, 800, 0), 3)
  game:HubTalkStep(3)
  assert(game:HubTalkLines()[1]:match("state=flush "), game:HubTalkLines()[1])
  eq(game:HubTalkGatherView(2), nil, "gather prompt clears once flush starts")
  local reqs = {}
  for seat = 1, 2 do for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "hubMergeReq" then reqs[seat] = msg.id end end end
  assert(reqs[1] and reqs[2], "both seats hold and flush")
  game:HubMergeReady(1, Messages.hubMergeReady(reqs[1], 0), 4)
  game:HubMergeReady(2, Messages.hubMergeReady(reqs[2], 0), 4)
  eq(eligibleSeat, 2, "eligibility checked in initiator seat 2's context")
  eq(used and used.seat, 2); eq(used.queued, "HecateHideAndSeek03", "the requested line set is queued on Hecate")
  -- B10: Authority executes retail ConcludeFlashback directly under AuthSink.runHeadless
  -- once per map load (presentation/wait/RequestSave calls are sunk; data mutations run).
  local presCalls = 0
  for _, pfn in ipairs({ "PlaySound", "AdjustRadialBlurStrength", "FullScreenFadeOutAnimation", "RequestSave", "wait" }) do
    g[pfn] = function() presCalls = presCalls + 1 end
  end
  local function retailConclude()
    g.SessionState.InFlashback = false
    g.CurrentRun.Hero.SubtitleColor = g.HeroData.SubtitleColor
    g.CurrentRun.Hero.LineHistoryName = nil
    g.CurrentRun.Hero.AttachedAnimationName = g.HeroData.AttachedAnimationName
    g.CurrentRun.Hero.Portrait = g.HeroData.Portrait
    g.AdjustRadialBlurStrength({ Fraction = 2, Duration = 2 })
    g.PlaySound({ Name = "/Leftovers/Menu Sounds/TextReveal5FilterSweep" })
    g.wait(1.5)
    g.FullScreenFadeOutAnimation()
    g.CurrentHubRoom = nil
    g.RequestSave({})
    g.LoadMap({ Name = "Hub_Main", ResetBinks = false })
  end
  game:HubConcludeFlashback(retailConclude)
  game:HubConcludeFlashback(function() error("must not run twice") end)
  eq(presCalls, 0, "presentation/wait/RequestSave calls sunk by AuthSink.runHeadless (D078)")
  eq(g.SessionState.InFlashback, false, "authority SessionState.InFlashback cleared")
  eq(g.CurrentRun.Hero.Portrait, "Portrait_Mel_Default", "hero portrait restored")
  eq(g.CurrentRun.Hero.LineHistoryName, nil, "hero LineHistoryName restored")
  eq(g.CurrentHubRoom, nil, "CurrentHubRoom cleared so StartDeathLoop runs")
  eq(table.concat(loadedMaps, ","), "Hub_Main", "LoadMap(Hub_Main) called once")
  -- Dialogue finishes while map load is pending: sync point waits for Hub_Main load (no premature reinstall).
  game.talk.shared.current = nil; game.talk.counts.finished = 1
  game:HubTalkStep(5)
  assert(game:HubTalkLines()[1]:match("state=playing "), "stays playing until Hub_Main loads: " .. game:HubTalkLines()[1])
  -- Hub_Main loads (MapLoads increments) -> sync point completes as done.
  g.SessionState.MapLoads = 11
  g.hubRoom = g.HubRoomData.Hub_Main
  game:HubTalkStep(6)
  assert(game:HubTalkLines()[1]:match("^hubTalk served=1 .* state=done "), game:HubTalkLines()[1])
  assert(game:HubLocalLines()[1]:find("flashback=false concludes=1", 1, true), game:HubLocalLines()[1])
  -- Guest installs Hub_Main entry commit: clears SessionState.InFlashback, restores UI, releases H2TMerge hold.
  local removedBlocks, uiShown = {}, 0
  local gg = fakeGame()
  gg.HubRoomData = { Hub_Main = { Name = "Hub_Main" }, Flashback_Hub_Main = { Name = "Flashback_Hub_Main" } }
  gg.SessionState = { BlockSpawns = false, BlockHeroDeath = false, InFlashback = true }
  gg.ShowCombatUI = function(tag) if tag == "Flashback" then uiShown = uiShown + 1 end end
  gg.RemoveInputBlock = function(args) removedBlocks[#removedBlocks + 1] = args.Name end
  local gs = Gate.new()
  Gate.install(gs, gg, "test")
  local st = HubLocal.new()
  st.mode, st.merge = "local", { id = 1, map = "Flashback_Hub_Main", state = "ready", held = true }
  local stream = Stream.new()
  local newState = { GameState = { TextLinesRecord = { HecateHideAndSeek03 = true } }, CurrentRun = { Hero = { IsDead = true } } }
  Stream.commitNow(stream, { "G.TextLinesRecord", "R" }, function(name)
    if name == "R" then return GraphCodec.encode({ value = newState.CurrentRun }) end
    return GraphCodec.encode({ value = newState.GameState.TextLinesRecord })
  end, { kind = "entry", map = "Hub_Main", load = 11 }, 0)
  for _, msg in ipairs(Stream.take(stream, 1e9, 0, 1)) do HubLocal.receive(st, msg, 0) end
  eq(HubLocal.frame(st, { snaps = { { tick = 10, room = { name = "Hub_Main", inst = 2, mode = "local", ld = 11 } } } }, gg, Gate, gs), true)
  eq(gg.SessionState.InFlashback, false, "guest InFlashback cleared on entering Hub_Main")
  eq(uiShown, 1, "ShowCombatUI(Flashback) called on guest")
  eq(table.concat(removedBlocks, ","), "H2TMerge", "H2TMerge hold released on map load")
  eq(st.merge, nil, "merge cleared")
  eq(st.lastEntryMap, "Hub_Main", "guest entered Hub_Main")
  eq(gg.GameState.TextLinesRecord.HecateHideAndSeek03, true, "guest holds HecateHideAndSeek03 record")
end)

test("D089: offline seat does not block flashback end gathering and receives world TextLinesRecord.HecateHideAndSeek03 on return", function()
  local Talk = env.import("hack/hub_talk.lua").methods
  local SeatState = env.import("multiplayer/seat_state.lua")
  eq(SeatState.classify("GameState.TextLinesRecord", "HecateHideAndSeek03"), "world", "HecateHideAndSeek03 is world")
  eq(SeatState.classify("GameState.TextLinesRecord", "ChronosNightmare01"), "world", "ChronosNightmare01 is world")
  local g, game = authority()
  env.rom.game = g
  local mt = getmetatable(game)
  setmetatable(game, { __index = function(t, k) return Talk[k] or mt.__index(t, k) end })
  g.HubRoomData.Flashback_Hub_Main = { Name = "Flashback_Hub_Main" }
  g.hubRoom = g.HubRoomData.Flashback_Hub_Main
  g.ActiveEnemies = { [583639] = { Name = "NPC_Hecate_Story_01", ObjectId = 583639, InteractDistance = 200 } }
  g.GetLocation = function() return { X = 100, Y = 200 } end
  game.OnlineSeats = function(self) return Session.onlineSeats(self.session) end
  game.TalkMainlineDialogue = function(_, name) return name == "HecateHideAndSeek03" end
  -- Seat 2 goes offline before seat 1 triggers: gathering completes immediately without seat 2.
  Session.release(game.session, 2, "closed", 1)
  game:HubPosition(1, Messages.hubPos("Flashback_Hub_Main", 110, 200, 0), 1)
  eq(game:HubTalk(1, Messages.hubTalk("NPC_Hecate_Story_01", "HecateHideAndSeek03"), 1), "opened")
  assert(game:HubTalkLines()[1]:match("state=flush "), "offline seat 2 did not block: " .. game:HubTalkLines()[1])
end)

test("D089: parked Hub InSeatContext/ThreadInSeatContext keeps stockHero (IsDead=true), concludes both heroes, and logs FirstFailedRequirement", function()
  local Purchase = env.import("hack/world_purchase.lua").methods
  local Personal = env.import("hack/seat_personal.lua")
  local Talk = env.import("hack/hub_talk.lua").methods
  local HubPart = env.import("hack/hub_mode.lua")
  local g, game = authority()
  env.rom.game = g
  local mt = getmetatable(game)
  setmetatable(game, { __index = function(t, k) return Purchase[k] or Talk[k] or mt.__index(t, k) end })
  g.HeroData = { DefaultWeapon = "WeaponStaffSwing", SubtitleColor = { 1, 1, 1, 1 }, AttachedAnimationName = "AdultLaurel", Portrait = "Portrait_Mel_Default" }
  local stockHero = { ObjectId = 40000, IsDead = true, SubtitleColor = { 0, 0, 0, 1 }, LineHistoryName = "PlayerUnit_Flashback",
    AttachedAnimationName = "LaurelCindersSpawner_Young", Portrait = "Portrait_Mel_Child_01" }
  local seat2HubHero = { ObjectId = 50002 } -- plain Hub guest actor without IsDead
  g.SessionState = { MapLoads = 10, InFlashback = true }
  g.CurrentRun.Hero = stockHero
  g.GameState.Resources = { MetaCurrency = 10 }
  local P = Personal.new()
  Personal.bind(P, g, { [1] = "A", [2] = "B" }, { [1] = true, [2] = true })
  Personal.switch(P, g, 1)
  Personal.switch(P, g, 2)
  g.GameState.Resources.MetaCurrency = 99
  Personal.switch(P, g, 1)
  Personal.park(P, g)
  game.SeatContext = function() return { personal = P } end
  game.SeatHero = function(_, seat) return seat == 1 and stockHero or seat2HubHero end
  local seenDead, seenRes, seenHero
  game:InSeatContext(2, function()
    seenHero = g.CurrentRun.Hero
    seenDead = g.CurrentRun.Hero.IsDead
    seenRes = g.GameState.Resources.MetaCurrency
  end)
  eq(seenHero, stockHero, "parked InSeatContext keeps stockHero (no swap to dummy Hub guest actor)")
  eq(seenDead, true, "CurrentRun.Hero.IsDead stays true for HecateHideAndSeek03 eligibility")
  eq(seenRes, 99, "seat 2 personal tables still switched live via Personal.hold")
  eq(P.parked, true, "re-parked after InSeatContext")

  local threadedDead, threadedRes
  g.thread = function(fn, ...) fn(...) end
  eq(game:ThreadInSeatContext(2, function()
    threadedDead = g.CurrentRun.Hero.IsDead
    threadedRes = g.GameState.Resources.MetaCurrency
  end), true, "parked ThreadInSeatContext ran")
  eq(threadedDead, true, "parked ThreadInSeatContext keeps stockHero.IsDead=true")
  eq(threadedRes, 99, "parked ThreadInSeatContext runs on seat 2 personal tables")
  eq(P.parked, true, "re-parked after ThreadInSeatContext")

  -- concludeFlashbackData restores HeroData fields on both CurrentRun.Hero and StockHero().
  local otherHero = { ObjectId = 50002, IsDead = true, SubtitleColor = { 0, 0, 0, 1 }, LineHistoryName = "PlayerUnit_Flashback",
    AttachedAnimationName = "LaurelCindersSpawner_Young", Portrait = "Portrait_Mel_Child_01" }
  g.CurrentRun.Hero = otherHero
  local loaded = {}
  g.LoadMap = function(args) loaded[#loaded + 1] = args.Name end
  g.ConcludeFlashback = function()
    g.SessionState.InFlashback = false
    g.CurrentRun.Hero.SubtitleColor = g.HeroData.SubtitleColor
    g.CurrentRun.Hero.LineHistoryName = nil
    g.CurrentRun.Hero.AttachedAnimationName = g.HeroData.AttachedAnimationName
    g.CurrentRun.Hero.Portrait = g.HeroData.Portrait
    g.CurrentHubRoom = nil
    g.LoadMap({ Name = "Hub_Main", ResetBinks = false })
  end
  HubPart.concludeFlashbackData(g, stockHero)
  eq(otherHero.Portrait, "Portrait_Mel_Default", "initiator hero portrait restored")
  eq(otherHero.LineHistoryName, nil, "initiator hero LineHistoryName cleared")
  eq(stockHero.Portrait, "Portrait_Mel_Default", "stockHero portrait also restored")
  eq(stockHero.LineHistoryName, nil, "stockHero LineHistoryName also cleared")
  eq(stockHero.AttachedAnimationName, "AdultLaurel", "stockHero AttachedAnimationName restored")
  eq(loaded[1], "Hub_Main", "LoadMap(Hub_Main)")

  -- HubTalkExecute includes FirstFailedRequirement when IsTextLineEligible returns false.
  g.CurrentRun.Hero = stockHero
  g.HubRoomData.Flashback_Hub_Main = { Name = "Flashback_Hub_Main" }
  g.hubRoom = g.HubRoomData.Flashback_Hub_Main
  g.ActiveEnemies = { [583639] = { Name = "NPC_Hecate_Story_01", ObjectId = 583639, InteractDistance = 200,
    InteractTextLineSets = { HecateHideAndSeek03 = { Name = "HecateHideAndSeek03" } } } }
  g.GetLocation = function() return { X = 100, Y = 200 } end
  g.IsTextLineEligible = function(_, _, _, _, _, reqArgs)
    if type(reqArgs) == "table" then reqArgs.FirstFailedRequirement = "CurrentRun.Hero.IsDead" end
    return false
  end
  game.OnlineSeats = function(self) return Session.onlineSeats(self.session) end
  game.TalkMainlineDialogue = function(_, name) return name == "HecateHideAndSeek03" end
  game:HubPosition(1, Messages.hubPos("Flashback_Hub_Main", 110, 200, 0), 1)
  game:HubPosition(2, Messages.hubPos("Flashback_Hub_Main", 110, 200, 0), 1)
  eq(game:HubTalk(2, Messages.hubTalk("NPC_Hecate_Story_01", "HecateHideAndSeek03", 100, 200), 1), "opened")
  local reqs = {}
  for seat = 1, 2 do for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "hubMergeReq" then reqs[seat] = msg.id end end end
  game:HubMergeReady(1, Messages.hubMergeReady(reqs[1], 0), 2)
  game:HubMergeReady(2, Messages.hubMergeReady(reqs[2], 0), 2)
  assert(game:HubTalkLines()[1]:find("CurrentRun.Hero.IsDead", 1, true), "FirstFailedRequirement logged: " .. game:HubTalkLines()[1])
end)

test("D089: protocol Codec round-trips sparse integer-keyed tables (CurrentRun.MapStates) in seatDelta", function()
  local Codec = env.import("protocol/codec.lua")
  local ops = {
    { op = "set", path = { "CurrentRun", "MapStates", "Flashback_Hub_Main" },
      value = { [583639] = { Destroyed = true, Animation = "HecateHide" }, [583657] = { Talked = true } } },
    { op = "set", path = { "CurrentRun", "LineHistory", 2 },
      value = { SpeakerName = "PlayerUnit_Flashback", SubtitleColor = { 255, 200, 100, 255 } } },
  }
  local delta = Messages.seatDelta(5, 4, 1, 1, ops)
  local encoded = Codec.encode(delta)
  local decoded, err = Codec.decode(encoded)
  assert(decoded, "codec decoded seatDelta: " .. tostring(err))
  eq(Messages.validSeatDelta(decoded), true, "decoded seatDelta validates")
  eq(decoded.ops[1].value[583639].Destroyed, true, "sparse integer key 583639 preserved")
  eq(decoded.ops[1].value[583657].Talked, true, "sparse integer key 583657 preserved")
  eq(decoded.ops[2].value.SubtitleColor[2], 200, "dense array still round-trips")
  -- Deterministic encoding regardless of insertion order for mixed/sparse maps.
  local m1, m2 = { [10] = "a", [2] = "b", x = 1 }, { x = 1, [2] = "b", [10] = "a" }
  eq(Codec.encode(m1), Codec.encode(m2), "map encoding is canonical")
  local dm = assert(Codec.decode(Codec.encode(m1)))
  eq(dm[10], "a"); eq(dm[2], "b"); eq(dm.x, 1)
  -- Duplicate or bad map keys rejected.
  eq(Codec.decode("m2;n1;s1:an1;s1:b"), nil, "duplicate numeric map key rejected")
  eq(Codec.decode("m1;tz"), nil, "boolean map key rejected")
end)

test("D089: SeatContext.refresh in Hub keeps stockHero (IsDead=true) as rest hero instead of switching to seat 2", function()
  local Ctx = env.import("hack/seat_context.lua")
  local stockHero = { ObjectId = 40000, IsDead = true, Health = 50, MaxHealth = 50, Traits = {}, TraitDictionary = {}, HeroTraitValuesCache = {},
    InvulnerableFlags = {}, UntargetableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
  local seat2Hero = { ObjectId = 50002, Health = 50, MaxHealth = 50, Traits = {}, TraitDictionary = {}, HeroTraitValuesCache = {},
    InvulnerableFlags = {}, UntargetableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
  local g = {
    GameState = { Resources = {} },
    CurrentRun = { Hero = stockHero },
    CurrentHubRoom = { Name = "Flashback_Hub_Main" },
  }
  local s = Ctx.new()
  s.mode, s.installed = "on", true
  -- Even when seat 2 has a ready non-dead Hub actor and stockHero has IsDead=true,
  -- CurrentRun.Hero stays stockHero in the Crossroads (Hub).
  Ctx.refresh(s, g, 1, { [2] = seat2Hero }, { [1] = true, [2] = true }, { [1] = "A", [2] = "B" })
  eq(s.repSeat, 1, "stock seat stays representative in Hub despite IsDead=true")
  eq(s.rep, stockHero, "s.rep stays stockHero in Hub")
  eq(g.CurrentRun.Hero, stockHero, "CurrentRun.Hero stays stockHero with IsDead=true")
  eq(g.CurrentRun.Hero.IsDead, true, "CurrentRun.Hero.IsDead preserved")
  -- When stock seat 1 is offline in Hub, repSeat falls back to 2 while rest hero still stays stockHero.
  Ctx.refresh(s, g, 1, { [2] = seat2Hero }, { [2] = true }, { [1] = "A", [2] = "B" })
  eq(s.repSeat, 2, "offline seat 1 still falls back repSeat to online seat 2")
  eq(g.CurrentRun.Hero, stockHero, "CurrentRun.Hero still stays stockHero in Hub")
  -- Outside Hub (combat): stockHero.IsDead=true still falls back to live seat 2 as before.
  g.CurrentHubRoom = nil
  Ctx.refresh(s, g, 1, { [2] = seat2Hero }, { [1] = true, [2] = true }, { [1] = "A", [2] = "B" })
  eq(s.repSeat, 2, "outside Hub, dead seat 1 falls back to live seat 2")
  eq(g.CurrentRun.Hero, seat2Hero, "outside Hub, rest hero switches to live seat 2")
end)

test("hub stream: reinstall (all/personal) and local scan skip world CurrentRun unit R and stream only G.* + Rp", function()
  local g = {
    GameState = { TextLinesRecord = {}, Resources = {}, RunHistory = {} },
    CurrentRun = {
      TextLinesRecord = {},
      UseRecord = { NPC_Hecate_01 = 0 },
      RoomHistory = { { Name = "I_Boss01", BigBlob = string.rep("x", 20000) } },
      TotalTime = 1,
    },
    CurrentHubRoom = { Name = "Hub_Main" },
    HubRoomData = { Hub_Main = { Name = "Hub_Main" } },
    SessionState = { MapLoads = 10 },
  }
  local game = { session = { role = "serve", slots = { Session.newSlot("Guest1", 1) } }, seatContext = nil, ActiveRoom = function(_, gm) return gm.CurrentHubRoom end }
  local HubMode = env.import("hack/hub_mode.lua")
  for k, v in pairs(HubMode.methods) do game[k] = v end
  local prevGame = env.rom.game
  env.rom.game = g
  local okRun, errRun = pcall(function()
    -- Initial resume commit sends full state including R, R$, Rp.
    local stream = game:HubStreamOf(1, 1)
    local out = game:HubStreamStep(1, 1, 1.0, 1.0)
    assert(stream.digests["R"] ~= nil, "initial resume populates R digest")
    assert(stream.digests["Rp"] ~= nil, "initial resume populates Rp digest")
    -- Drain the initial commit queue.
    local st = HubLocal.new()
    st.send = function() end
    local t = 2.0
    for _, m in ipairs(out) do HubLocal.receive(st, m, t) end
    while stream.queue[1] or stream.commit do
      t = t + 1.0
      for _, m in ipairs(Stream.take(stream, 65536, t, 1.0)) do HubLocal.receive(st, m, t) end
    end
    assert(st.ready and st.ready.value.CurrentRun.RoomHistory[1].Name == "I_Boss01", "initial decode restores R + Rp")
    st.mode, st.installedId, st.installedSerial = "local", st.ready.id, st.ready.serial
    Stream.ack(stream, st.ready.id, t)
    -- Mutate world CurrentRun (UseRecord + huge RoomHistory) AND mainline TextLinesRecord.
    g.CurrentRun.UseRecord.NPC_Hecate_01 = 1
    g.CurrentRun.RoomHistory[1].BigBlob = string.rep("y", 20000)
    g.GameState.TextLinesRecord.HecateAboutChronosBossW01 = true
    g.CurrentRun.TextLinesRecord.HecateAboutChronosBossW01 = true
    -- Local scan must NOT re-stream R or remove R from digests.
    t = t + 2.0
    local scanMsgs = game:HubStreamStep(1, 1, t, 1.0)
    assert(stream.digests["R"] ~= nil, "local partial scan preserves R digest")
    for _, m in ipairs(scanMsgs) do
      assert(m.unit ~= "R", "local scan must not stream world unit R")
      HubLocal.receive(st, m, t)
    end
    -- Reinstall part="all" (as HubTalkFinish sends) must skip R and stream only G.* + Rp.
    g.GameState.TextLinesRecord.HecateAboutHermes01 = true
    g.CurrentRun.TextLinesRecord.HecateAboutHermes01 = true
    local v = game:MirrorCommit(1, { kind = "reinstall", part = "all", map = "Hub_Main" }, t + 1)
    assert(v ~= nil, "reinstall commit returned version")
    assert(stream.digests["R"] ~= nil, "reinstall preserves R digest")
    local bytesBefore = stream.sent
    while stream.queue[1] or stream.commit do
      t = t + 0.1
      for _, m in ipairs(Stream.take(stream, 65536, t, 0.1)) do
        assert(m.unit ~= "R", "reinstall must not stream world unit R")
        HubLocal.receive(st, m, t)
      end
    end
    assert((stream.sent - bytesBefore) < 4096, "reinstall bytes tiny without R: " .. tostring(stream.sent - bytesBefore))
    assert(st.ready and st.ready.id == v, "guest received reinstall commit")
    local guestG = {
      GameState = { TextLinesRecord = {}, Resources = {}, RunHistory = {} },
      CurrentRun = { TextLinesRecord = {} },
      MapState = { ActiveObstacles = { [391697] = { ObjectId = 391697, BlockedByNarrative = true,
        SetupEvents = { { FunctionName = "BlockHubExitForNarrative", GameStateRequirements = { { ok = false } } } } } } },
      ActiveEnemies = { [1] = { Name = "NPC_Hecate_01", NextInteractLines = { Name = "HecateAboutChronosBossW01", PlayOnce = true } } },
      IsGameStateEligible = function() return false end,
      UnblockHubExitForNarrative = function() end,
    }
    guestG.UnblockHubExitForNarrative = function() guestG.MapState.ActiveObstacles[391697].BlockedByNarrative = false end
    HubLocal.reinstall(st, guestG)
    eq(guestG.GameState.TextLinesRecord.HecateAboutChronosBossW01, true, "reinstall delivers GameState mainline record")
    eq(guestG.CurrentRun.TextLinesRecord.HecateAboutHermes01, true, "reinstall delivers CurrentRun personal record via Rp")
    eq(guestG.MapState.ActiveObstacles[391697].BlockedByNarrative, false, "refreshHubExit unblocks door 391697")
  end)
  env.rom.game = prevGame
  assert(okRun, errRun)
end)

test("hub_stream: Stream.line formats counters above 2^31-1 without Lua 5.2 %d overflow", function()
  local st = Stream.new()
  st.sent = 3000000000
  st.encoded = 3100000000
  local line = Stream.line(st, 1)
  assert(line:find("sent=3000000000", 1, true), "sent > 2^31-1 formatted cleanly: " .. line)
  assert(line:find("encoded=3100000000", 1, true), "encoded > 2^31-1 formatted cleanly: " .. line)
end)

test("hub_gift: Gate.localMainlineGift routes mainline Taverna/Fishing gift events (MorosTaverna02, HecateFishing02)", function()
  local st = Gate.new()
  eq(Gate.localMainlineGift(st, { Name = "MorosTaverna02" }), true, "MorosTaverna02 is a mainline gift")
  eq(Gate.localMainlineGift(st, { Name = "HecateFishing02" }), true, "HecateFishing02 is a mainline gift")
  eq(Gate.localMainlineGift(st, { Name = "HecateBathHouse02" }), true, "HecateBathHouse02 is a mainline gift")
  eq(Gate.localMainlineGift(st, { Name = "HecateGift08" }), true, "HecateGift08 is a mainline gift")
  eq(Gate.localMainlineGift(st, { Name = "NonMainlineGift99" }), false, "ordinary gift stays local")
end)

test("presence: local Crossroads attaches golden ownMarker arrow to local hero, rebuilds on map load, and cleans up on leave", function()
  local things, nextId, attached = {}, 7000, {}
  local g = { CurrentHubRoom = { Name = "Hub_Main" }, CurrentRun = { Hero = { ObjectId = 40000 } }, SessionState = { MapLoads = 3 }, SessionMapState = {} }
  things[40000] = { x = 10, y = 20, a = 0 }
  g.GetLocation = function(args) local t = things[args.Id]; return t and { X = t.x, Y = t.y } end
  g.GetAngle = function(args) return things[args.Id] and things[args.Id].a or 0 end
  g.IdExists = function(args) return things[args.Id] ~= nil end
  g.SpawnObstacle = function(args) nextId = nextId + 1; things[nextId] = { x = args.LocationX or 0, y = args.LocationY or 0, a = 0, name = args.Name }; return nextId end
  g.Teleport = function(args) local t = things[args.Id]; if t then t.x, t.y = args.OffsetX, args.OffsetY end end
  g.SetAngle = function(args) if things[args.Id] then things[args.Id].a = args.Angle end end
  g.Attach = function(args) attached[args.Id] = args.DestinationId end
  g.Destroy = function(args) things[args.Id] = nil end
  for _, name in ipairs({ "SetThingProperty", "SetScale", "SetAnimation", "SetAlpha", "UseableOff", "SetInvulnerable",
    "RemoveFromGroup", "SetUnitProperty", "CreateTextBox", "ModifyTextBox", "SetColor", "StopAnimation",
    "CreateAnimation", "SetUntargetable", "IgnoreGravity", "AddOutline", "SetPlayerInvulnerable" }) do
    g[name] = g[name] or function() return 1 end
  end
  local st = HubLocal.new()
  st.mode, st.seat = "local", 2
  st.send = function() end
  HubLocal.presence(st, g, 1.0, "Guest2")
  assert(st.puppets and st.puppets.own, "local Crossroads hero gets golden ownMarker")
  eq(st.puppets.own.kind, "arrow", "ownMarker kind is arrow")
  eq(st.puppets.own.attachedTo, 40000, "ownMarker attached to local hero")
  eq(st.puppets.own.text, "Guest2", "ownMarker records seat display name")
  eq(attached[st.puppets.own.id], 40000, "engine Attach targeted local hero")
  local firstArrowId = st.puppets.own.id
  -- Map switch (Hub_Main -> Hub_PreRun) increments MapLoads and rebuilds arrow on new hero.
  g.SessionState.MapLoads = 4
  g.SessionMapState = {}
  g.CurrentHubRoom = { Name = "Hub_PreRun" }
  things[40001] = { x = 50, y = 60, a = 0 }
  g.CurrentRun.Hero = { ObjectId = 40001 }
  HubLocal.presence(st, g, 2.0)
  assert(st.puppets.own and st.puppets.own.id ~= firstArrowId, "map switch creates fresh arrow")
  eq(st.puppets.own.kind, "arrow", "rebuilt ownMarker is still arrow")
  eq(st.puppets.own.attachedTo, 40001, "rebuilt ownMarker attached to new hero")
  eq(st.puppets.own.text, "Guest2", "cached ownName preserved across map switch")
  local secondArrowId = st.puppets.own.id
  -- Leaving local mode destroys the arrow cleanly.
  local gs = Gate.new()
  Gate.install(gs, g, "test")
  HubLocal.leave(st, g, Gate, gs, nil)
  eq(st.puppets, nil, "puppets cleared on HubLocal.leave")
  eq(things[secondArrowId], nil, "arrow Thing destroyed on HubLocal.leave")
end)

test("D101: HubLocal mode runs D137 Predictor without dungeon View.update/Own.reconcile", function()
  local Guest = env.import("client/guest.lua")
  local g = {
    HubRoomData = { Hub_Main = { Name = "Hub_Main" }, Hub_PreRun = { Name = "Hub_PreRun" } },
    CurrentHubRoom = { Name = "Hub_Main" },
    CurrentRun = { Hero = { ObjectId = 40000 } },
    SessionState = { MapLoads = 7 },
    SessionMapState = { DeferredObstacleInitializationFinished = true },
    IdExists = function(args) return args.Id == 40000 end,
    GetLocation = function() return { X = 100, Y = 200 } end,
    GetAngle = function() return 0 end,
  }
  env.rom.game = g

  -- Guest.frame in HubLocal initializes D137 Predictor and skips dungeon View.update / Own.frame!
  local stepCalls, viewCalls, ownCalls = 0, 0, 0
  local fakeGame = {
    HeroId = function() return 40000 end,
    location = function() return 100, 200 end,
  }
  local hubSt = HubLocal.new()
  hubSt.mode, hubSt.seat = "local", 1
  hubSt.installedSerial = 1
  local play = {
    seat = 1,
    step = function() stepCalls = stepCalls + 1 end,
    own = {},
    view = {
      hub = hubSt,
      snaps = { { tick = 10, room = { name = "Hub_Main", inst = 1, mode = "local" }, names = { "Guest1" }, ents = {} } },
      events = {},
      puppets = { byKey = {}, byId = {} },
    },
  }
  local state = Guest.new()
  Guest.frame(state, {
    g = g, play = play, game = fakeGame, gateState = nil,
    modules = {
      View = { update = function() viewCalls = viewCalls + 1 end, names = function() return { "Guest1" } end },
      Own = { frame = function() ownCalls = ownCalls + 1 end },
      Gate = Gate,
    },
    config = { diagnostics = true }, log = { warning = function() end }, puppetReport = function() end,
    gui = { is_open = function() return false end }, generation = 1, now = 1.0,
  })
  eq(stepCalls, 1, "play:step called in HubLocal mode")
  eq(play.own.padPhase, "d137-predictor", "own.padPhase reflects D137 pad-less predictor")
  assert(play.predictor ~= nil, "D137 predictor initialized")
  eq(viewCalls, 0, "dungeon View.update NOT called in HubLocal")
  eq(ownCalls, 0, "dungeon Own.frame/reconcile NOT called in HubLocal")
end)

test("D101: Gate resume guard blocks AutoActivate/OnUsed triggers from isolated peer H2TGuest in HubLocal while allowing local hero", function()
  local dispatched = 0
  local localHero = { ObjectId = 40000 }
  local g = {
    CurrentRun = { Hero = localHero },
    resume = function(co, threads, fn, args)
      dispatched = dispatched + 1
      if type(fn) == "function" then fn(args) end
    end,
  }
  local gs = Gate.new()
  Gate.install(gs, g, "test")
  Gate.setMode(gs, g, "local")

  -- 0. Even BEFORE nativeHeroIds is populated (exact C++ spawn frame race), DidAutoActivate with UserTable==nil MUST be blocked!
  g.resume("co", {}, function() end, { DidAutoActivate = true, TriggeredByTable = { ObjectId = 421119, AutoActivate = true }, UserTable = nil })
  eq(dispatched, 0, "AutoActivate from unattached peer H2TGuest blocked on exact spawn frame before nativeHeroIds populated")
  eq(gs.nativeHeroTriggersSkipped, 1, "spawn-frame skipped trigger counted")

  -- Register a peer H2TGuest unit id (1000001) on this guest.
  gs.nativeHeroIds[1000001] = true

  -- 1. Unattached peer H2TGuest hits Hub_PreRun AutoActivate return door 421119 (UserTable == nil): MUST be blocked!
  g.resume("co", {}, function() end, { DidAutoActivate = true, TriggeredByTable = { ObjectId = 421119, AutoActivate = true }, UserTable = nil })
  eq(dispatched, 0, "AutoActivate from unattached peer H2TGuest blocked")
  eq(gs.nativeHeroTriggersSkipped, 2, "skipped trigger counted")

  -- 2. Explicit UserId / triggeredById matching peer H2TGuest id: MUST be blocked!
  g.resume("co", {}, function() end, { UserId = 1000001, TriggeredByTable = { ObjectId = 421119 } })
  g.resume("co", {}, function() end, { triggeredById = 1000001 })
  eq(dispatched, 0, "UserId and triggeredById from peer H2TGuest blocked")
  eq(gs.nativeHeroTriggersSkipped, 4, "all 4 peer H2TGuest triggers counted")

  -- 3. Local CurrentRun.Hero hitting the same AutoActivate door (UserTable == localHero): MUST pass!
  g.resume("co", {}, function() end, { DidAutoActivate = true, TriggeredByTable = { ObjectId = 421119, AutoActivate = true }, UserTable = localHero, UserId = 40000 })
  eq(dispatched, 1, "local CurrentRun.Hero AutoActivate door still works normally")

  -- 4. Normal sleeping coroutine wakeup (func == nil): MUST pass!
  g.resume("co", {})
  eq(dispatched, 2, "normal coroutine wakeup passes")
end)

test("HubLocal.leave clears DeathBacking/TentIntroDimmer and replaces stale CurrentRoom so returning to same dungeon room triggers Gate.follow", function()
  local destroyed, alphaCalls, fadeIns, colorGrades, blooms = {}, {}, 0, {}, {}
  local g = {
    CurrentHubRoom = { Name = "Hub_Main" },
    CurrentRun = {
      Hero = { ObjectId = 40000 },
      CurrentRoom = { Name = "I_PostBoss01" }, -- copied from previous night before Hub_Main
    },
    ScreenAnchors = { DeathBacking = 901, DeathBackground = 902, Transition = 903 },
    IdExists = function(args) return args and args.Id and args.Id >= 900 end,
    Destroy = function(args) if args and args.Id then destroyed[args.Id] = true end end,
    GetIds = function(args)
      if args and args.Name == "TentIntroDimmer_01" then return { 777 } end
      return {}
    end,
    SetAlpha = function(args) alphaCalls[#alphaCalls + 1] = args end,
    AdjustColorGrading = function(args) colorGrades[#colorGrades + 1] = args.Name end,
    AdjustFullscreenBloom = function(args) blooms[#blooms + 1] = args.Name end,
    FadeIn = function() fadeIns = fadeIns + 1 end,
  }
  local gs = Gate.new()
  Gate.install(gs, g, "test")
  Gate.setMode(gs, g, "local")
  local hl = HubLocal.new()
  hl.mode = "local"

  HubLocal.leave(hl, g, Gate, gs)

  eq(g.CurrentHubRoom, nil, "CurrentHubRoom cleared")
  eq(g.CurrentRun.CurrentRoom.Name, "Hub_Main", "stale I_PostBoss01 replaced with Hub_Main so Gate.follow loads I_PostBoss01")
  eq(g.CurrentRun.CurrentRoom.H2TLeftHub, true, "marked as left hub")
  eq(destroyed[901], true, "DeathBacking destroyed")
  eq(destroyed[902], true, "DeathBackground destroyed")
  eq(destroyed[903], true, "Transition destroyed")
  eq(g.ScreenAnchors.DeathBacking, nil)
  eq(#alphaCalls, 1, "TentIntroDimmer_01 alpha reset")
  eq(alphaCalls[1].Fraction, 0)
  eq(alphaCalls[1].Duration, 0)
  eq(fadeIns, 1, "FadeIn called on HubLocal.leave")
  eq(colorGrades[1], "Off")
  eq(blooms[1], "Off")
end)

test("HubLocal presence relays weapon attacks (act, aseq) via WeaponsFiredRecord and plays peer swing clip", function()
  -- 1. Protocol validation accepts optional act/aseq and rejects malformed ones
  assert(Messages.validHubPos(Messages.hubPos("Hub_PreRun", 10, 20, 0, nil, nil, "WeaponStaffSwing", "WeaponStaffSwing", 1)), "hubPos with act/aseq valid")
  assert(not Messages.validHubPos(Messages.hubPos("Hub_PreRun", 10, 20, 0, nil, nil, "WeaponStaffSwing", "bad name!", 1)), "invalid act rejected")
  assert(not Messages.validHubPos(Messages.hubPos("Hub_PreRun", 10, 20, 0, nil, nil, "WeaponStaffSwing", "WeaponStaffSwing", 0)), "aseq=0 rejected")
  assert(Messages.validHubPeers(Messages.hubPeers({ { s = 1, map = "Hub_PreRun", x = 10, y = 20, a = 90, act = "WeaponStaffSwing", aseq = 2 } })), "hubPeers with act/aseq valid")

  -- 2. HubPosition -> HubPeersFor forwards act/aseq
  local gAuth, game = authority()
  env.rom.game = gAuth
  gAuth.hubRoom = gAuth.HubRoomData.Hub_PreRun
  game.session.slots[1].name, game.session.slots[2].name = "Host", "Guest"
  game:HubPosition(1, Messages.hubPos("Hub_PreRun", 100, 200, 45, nil, nil, "WeaponStaffSwing", "WeaponStaffSwing", 4), 1)
  local m2 = assert(game:HubPeersFor(2), "seat 2 receives peer attack")
  assert(Messages.validHubPeers(m2), "forwarded hubPeers valid")
  eq(m2.peers[1].act, "WeaponStaffSwing")
  eq(m2.peers[1].aseq, 4)

  -- 3. Local WeaponsFiredRecord deltas trigger immediate hubPos with act/aseq (historical baseline ignored)
  local things, animLog, nextId = {}, {}, 50000
  local g = {
    CurrentHubRoom = { Name = "Hub_PreRun" },
    CurrentRun = {
      Hero = { ObjectId = 40000, Weapons = { WeaponStaffSwing = true } },
      WeaponsFiredRecord = { WeaponStaffSwing = 5 }, -- historical count before entering map
    },
    WeaponData = {
      WeaponStaffSwing = { FireGraphic = "Melinoe_Staff_Attack1_Fire" },
    },
    SessionState = { MapLoads = 4 },
  }
  things[40000] = { x = 100, y = 200, a = 0 }
  g.GetLocation = function(args) local t = things[args.Id]; return t and { X = t.x, Y = t.y } end
  g.GetAngle = function(args) return things[args.Id] and things[args.Id].a or 0 end
  g.IdExists = function(args) return things[args.Id] ~= nil end
  g.SpawnObstacle = function(args) nextId = nextId + 1; things[nextId] = { x = args.LocationX or 0, y = args.LocationY or 0, a = 0 }; return nextId end
  g.Teleport = function(args) local t = things[args.Id]; if t then t.x, t.y = args.OffsetX, args.OffsetY end end
  g.SetAngle = function(args) if things[args.Id] then things[args.Id].a = args.Angle end end
  g.SetAnimation = function(args) animLog[#animLog + 1] = { id = args.DestinationId, name = args.Name } end
  g.Destroy = function(args) things[args.Id] = nil end
  for _, name in ipairs({ "SetThingProperty", "SetScale", "SetAlpha", "UseableOff", "SetInvulnerable",
    "RemoveFromGroup", "SetUnitProperty", "Attach", "CreateTextBox", "ModifyTextBox", "SetColor", "StopAnimation",
    "CreateAnimation", "SetUntargetable", "IgnoreGravity", "AddOutline" }) do g[name] = g[name] or function() return 1 end end

  local st = HubLocal.new()
  st.mode, st.seat = "local", 2
  local sent = {}
  st.send = function(msg) sent[#sent + 1] = msg end
  HubLocal.presence(st, g, 1.0)
  eq(#sent, 1, "initial hubPos sent")
  eq(sent[1].aseq, nil, "historical WeaponsFiredRecord count does not emit spurious attack")

  -- Fire WeaponStaffSwing once (even before nextPos cadence expires -> immediate relay!)
  g.CurrentRun.WeaponsFiredRecord.WeaponStaffSwing = 6
  HubLocal.presence(st, g, 1.01)
  eq(#sent, 2, "weapon fire relays immediately")
  eq(sent[2].act, "WeaponStaffSwing")
  eq(sent[2].aseq, 1)

  -- Peer puppet spawns with historical aseq=1 (no replay), then swings twice (aseq=2, aseq=3)
  st.peers = { { s = 1, map = "Hub_PreRun", x = 300, y = 200, a = 15, name = "Host", act = "WeaponStaffSwing", aseq = 1 } }
  HubLocal.presence(st, g, 1.1)
  eq(st.peerAttacks or 0, 0, "initial peer spawn does not replay historical attack")
  animLog = {}
  st.peers[1].aseq = 2
  HubLocal.presence(st, g, 1.2)
  eq(st.peerAttacks, 1, "aseq bump plays peer attack clip")
  eq(animLog[#animLog].name, "Melinoe_Staff_Attack1_Fire")
  -- Repeated swing with same weapon restarts animation cleanly
  st.peers[1].aseq = 3
  HubLocal.presence(st, g, 1.3)
  eq(st.peerAttacks, 2, "repeated swing of same weapon restarts clip")
  eq(animLog[#animLog].name, "Melinoe_Staff_Attack1_Fire")
  -- After ACT_CLIP_TIMEOUT while idle, fallback puppet returns to MelinoeIdle
  HubLocal.presence(st, g, 1.8)
  eq(animLog[#animLog].name, HubLocal.IDLE_CLIP, "returns to idle after ACT_CLIP_TIMEOUT")
end)

test("HubLocal presence spawns Melinoe_Mesh peer replica (noNativeHero) and scales teleport threshold across unfocused-window frame gaps without false blink VFX", function()
  local things, animLog, fxLog, nextId = {}, {}, {}, 60000
  local g = {
    CurrentHubRoom = { Name = "Hub_Main" },
    CurrentRun = { Hero = { ObjectId = 40000 } },
    SessionState = { MapLoads = 5 },
    SessionMapState = {},
  }
  things[40000] = { x = 100, y = 200, a = 0, name = "Hero", props = {} }
  g.GetLocation = function(args) local t = things[args.Id]; return t and { X = t.x, Y = t.y } end
  g.GetAngle = function(args) return things[args.Id] and things[args.Id].a or 0 end
  g.IdExists = function(args) return things[args.Id] ~= nil end
  g.IsLocationBlocked = function() return false end
  g.SpawnObstacle = function(args)
    nextId = nextId + 1
    things[nextId] = { x = args.LocationX or 0, y = args.LocationY or 0, a = 0, name = args.Name, props = {} }
    return nextId
  end
  g.Teleport = function(args)
    local t = things[args.Id]
    if t then t.x, t.y = args.OffsetX, args.OffsetY end
  end
  g.SetThingProperty = function(args)
    local t = things[args.DestinationId]
    if t then t.props[args.Property] = args.Value end
  end
  g.SetAngle = function(args) if things[args.Id] then things[args.Id].a = args.Angle end end
  g.SetAnimation = function(args) animLog[#animLog + 1] = { id = args.DestinationId, name = args.Name } end
  g.CreateAnimation = function(args) fxLog[#fxLog + 1] = args.Name end
  g.Destroy = function(args) things[args.Id] = nil end
  for _, name in ipairs({ "SetScale", "SetAlpha", "UseableOff", "SetInvulnerable",
    "RemoveFromGroup", "SetUnitProperty", "Attach", "CreateTextBox", "ModifyTextBox", "SetColor", "StopAnimation",
    "SetUntargetable", "IgnoreGravity", "AddOutline" }) do
    g[name] = g[name] or function() return 1 end
  end

  local st = HubLocal.new()
  st.mode, st.seat = "local", 1
  local sent = {}
  st.send = function(msg) sent[#sent + 1] = msg end
  st.puppets = env.import("hack/puppet.lua").new()
  st.puppets.modPath = "src"
  -- Even when native h2t_guest_owner is present, Crossroads peer replicas MUST use Melinoe_Mesh obstacle (noNativeHero)
  -- so MelinoeRun plays at full GrannyAnimationSpeed=1.0 instead of freezing at 0/NativeMoveSpeed on a pad-less PlayerUnit!
  st.puppets.native = {
    register_file_redirect = function() return true end,
    h2t_guest_capacity = function() return 4 end,
    h2t_guest_owner = function() error("HubLocal peer replica must not allocate pad-less H2TGuest") end,
  }

  -- 1) Sender side: unfocused 0.45s frame gap walking 250 px (> 220 px base threshold, < 0.45*2200) must NOT bump localTp
  HubLocal.presence(st, g, 1.0)
  eq(sent[#sent].tp, nil, "initial hubPos has nil tp")
  things[40000].x = 350 -- +250 px over 0.45s (~555 px/s normal run)
  HubLocal.presence(st, g, 1.45)
  eq(sent[#sent].tp, nil, "250px walk across 0.45s unfocused frame gap must NOT falsely bump localTp")

  -- 2) Receiver side: peer spawns as Melinoe_Mesh obstacle and walks across 0.40s unfocused packets (240 px each > 220 px)
  st.peers = { { s = 2, map = "Hub_Main", x = 300, y = 200, a = 0, name = "Guest" } }
  HubLocal.presence(st, g, 2.0)
  local p = assert(st.puppets.byKey["peer:2"], "peer puppet spawned")
  eq(p.nativeHero, nil, "peer spawned as pure Melinoe_Mesh obstacle (not pad-less H2TGuest)")
  eq(things[p.id].props.GrannyModel, "Melinoe_Mesh")
  eq(things[p.id].props.SortMode, "Isometric", "BlankObstacle Secondary SortMode overridden to Isometric for Y-depth occlusion")
  eq(things[p.id].props.Tallness, 200, "Tallness matches _PlayerUnit (200) for Y-sort bounds")

  fxLog = {}
  st.peers[1].x = 540 -- +240 px after 0.40s unfocused-window gap
  HubLocal.presence(st, g, 2.40)
  eq(st.peerTeleports or 0, 0, "zero false peerTeleports across 0.40s 240px walk packet")
  eq(#fxLog, 0, "zero false TeleportDisappear/ThanatosTeleport flash VFX")
  eq(p.clip, HubLocal.MOVE_CLIP, "playing MelinoeRun")

  -- Intermediate 60Hz host render frames keep MelinoeRun alive across the unfocused peer sample period
  HubLocal.presence(st, g, 2.58)
  eq(p.clip, HubLocal.MOVE_CLIP, "adaptive stopGrace keeps MelinoeRun uninterrupted between unfocused peer packets")

  st.peers[1].x = 780 -- second +240 px packet at 2.80s
  HubLocal.presence(st, g, 2.80)
  eq(st.peerTeleports or 0, 0, "still zero false peerTeleports")
  eq(p.clip, HubLocal.MOVE_CLIP, "still playing MelinoeRun")

  -- 3) Real instant teleport (+1500 px in 0.05s) STILL triggers teleport VFX + snap!
  st.peers[1].x = 2280
  HubLocal.presence(st, g, 2.85)
  eq(st.peerTeleports, 1, "genuine instant 1500px jump in 0.05s triggers teleport snap")
  assert(#fxLog >= 1, "genuine teleport plays TeleportDisappear/ThanatosTeleport VFX")
end)

print(("hub_local: %d passed, %d failed"):format(passed, failures))
os.exit(failures == 0 and 0 or 1)
