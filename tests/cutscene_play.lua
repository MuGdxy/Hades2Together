-- D095 guest local major-cutscene synchronized replay & D093 barrier synergy:
--   1. Protocol & codec validation for snap2.room.cut.cue (valid & rejected payloads).
--   2. Authority hooks for all 7 major cutscene entries (ShowRunIntro / RunInterstitialPresentation,
--      GameOutro, DeathPresentation, StartDeathLoopPresentation, HubPostCreditsStartPresentation,
--      BiomeMapPresentation, DeathAreaRestorationIllustrationPresentation,
--      Flashback03MemoryPresentation + nested ShowMemorySequence), verifying AT-START barrier
--      emission, zero nested double-barrier, all-skip fast-forward, D080 offline exemption,
--      D079 timeout guard, and solo zero-blocking.
--   3. Guest CutscenePlay + CutsceneView + Own + Gate D040 integration across all 7 ops:
--      natural completion auto-done, mid-playback skip immediate cleanup & waiting banner,
--      barrier release / room-change cleanup, Hub_Main entry vs resume vs local roaming
--      idempotency, readback format, View.migrate hot-reload, and gatePersist/gatePlatform == 0.
--   texlua tests/cutscene_play.lua

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]cutscene_play%.lua$") or "."

local logs = {}
local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
  config = { cutsceneTimeout = 60, diagnostics = true },
  rom = {
    log = {
      info = function(t) logs[#logs + 1] = tostring(t) end,
      warning = function(t) logs[#logs + 1] = "W " .. tostring(t) end,
    },
    data = {},
  },
}, { __index = _G })
env._G = env

local modules = {}
function env.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
  end
  return modules[path]
end

local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Cutscene = env.import("authority/cutscene.lua")
local Server = env.import("authority/server.lua")
local Game = env.import("hack/game.lua")
local Util = env.import("hack/game_util.lua")
local WorldView = env.import("hack/world_view.lua")
local View = env.import("client/view.lua")
local Own = env.import("client/own_seat.lua")
local CutsceneView = env.import("client/cutscene_view.lua")
local CutscenePlay = env.import("client/cutscene_play.lua")
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function inLanguage(lang, fn)
  local before = env.GetLanguage
  env.GetLanguage = lang and function() return lang end or nil
  local ok, err = pcall(fn)
  env.GetLanguage = before
  if not ok then error(err, 0) end
end

-- ----------------------------------------------------- 1. Protocol & Codec
test("protocol & codec: room.cut.cue valid payloads across all 7 ops and strict rejection of invalid payloads", function()
  local validCues = {
    { op = "interstitial", tbl = "RunIntroData", idx = 1, key = "Intro_Hades", allowSkip = true },
    { op = "interstitial", tbl = "GameOutroData", key = "Outro_PostTrueEnding01", allowSkip = false, ignoreFrames = true },
    { op = "interstitial", tbl = "QuestData", key = "QuestRescueFatesTrue", allowSkip = true },
    { op = "death", allowSkip = true, cleared = false, trueEnding = false, roomSet = "F", encounter = "GeneratedF" },
    { op = "death", allowSkip = true, cleared = true, trueEnding = true, bountyCleared = true, activeBounty = "Bounty01", dreamRun = false },
    { op = "hub_respawn", allowSkip = true, firstPlay = true, load = 4 },
    { op = "hub_post_credits", allowSkip = true, load = 12 },
    { op = "biome_map", tbl = "RoomData", key = "F_PostBoss01", idx = 1, biomeStart = "BiomeF", biomeEnd = "BiomeG", allowSkip = true },
    { op = "restoration_illustration", allowSkip = true },
    { op = "flashback_memory", allowSkip = true, skipWait = true },
  }
  for i, cue in ipairs(validCues) do
    eq(Messages.validCutsceneCue(cue), true, "valid cue #" .. i)
    local snap = Messages.snap2(10 + i, 1.0 + i, {
      name = "F_Opening01", inst = 2, exits = false, combat = false, sync = "running",
      cut = { id = i, kind = "RunIntro", states = { [1] = "watching", [2] = "watching" }, left = 59.0, cue = cue },
    }, { 0, 0 }, {}, { false, false }, { "Alice", "Bob" })
    eq(Messages.validSnap2(snap), true, "snap2 valid with cue #" .. i)
    local rt = assert(Codec.decode(Codec.encode(snap)))
    eq(Messages.validSnap2(rt), true, "codec round-trip valid #" .. i)
    eq(rt.room.cut.cue.op, cue.op, "cue.op preserved #" .. i)
  end

  -- Backward compatibility: cut without cue stays valid.
  eq(Messages.validCutsceneState({ id = 1, kind = "BossIntro", states = { [1] = "watching" }, left = 50 }), true)

  -- Invalid cues rejected.
  local badCues = {
    { op = "unknown_op" },
    { op = "interstitial", tbl = "ArbitraryTable", key = "Intro_Hades" },
    { op = "interstitial", tbl = "RunIntroData", key = "开场中文" },
    { op = "interstitial", tbl = "RunIntroData", idx = 0 },
    { op = "interstitial", tbl = "RunIntroData", idx = 1.5 },
    { op = "interstitial", tbl = "RunIntroData", idx = 1001 },
    { op = "death", cleared = "yes" },
    { op = "death", extraField = 123 },
    { op = "interstitial", key = string.rep("A", 65) },
    { op = "hub_respawn", load = -1 },
    { op = "biome_map", biomeStart = { nested = true } },
    "not_a_table",
  }
  for i, bad in ipairs(badCues) do
    eq(Messages.validCutsceneCue(bad), false, "bad cue rejected #" .. i)
    eq(Messages.validCutsceneState({ id = 1, kind = "RunIntro", states = { [1] = "watching" }, left = 50, cue = bad }),
      false, "validCutsceneState rejects bad cue #" .. i)
  end
end)

-- ----------------------------------------------------- 2. Authority Major Cutscene Hooks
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
    local conn = { incoming = msg and frame(msg) or "", sent = "" }
    function conn:settimeout() return true end
    function conn:receive(n)
      if self.closed then return nil, "closed" end
      local bytes = self.incoming:sub(1, n)
      self.incoming = self.incoming:sub(#bytes + 1)
      if #bytes == n then return bytes end
      return nil, "timeout", bytes
    end
    function conn:send(data) self.sent = self.sent .. data; return #data end
    function conn:close() self.closed = true end
    function conn:read()
      local out = frames(self.sent)
      self.sent = ""
      return out
    end
    api.queue[#api.queue + 1] = conn
    return conn
  end
  return api
end

local function lastSnap2(conn)
  local last
  for _, msg in ipairs(conn:read()) do if msg.t == "snap2" then last = msg end end
  return last
end

local function buildAuthorityWorld(timeout)
  local api = socketApi()
  local waiters = {}
  local hero1 = { ObjectId = 40001, Health = 50, MaxHealth = 50, InvulnerableFlags = {} }
  local hero2 = { ObjectId = 40002, Health = 50, MaxHealth = 50, InvulnerableFlags = {} }
  local room = { Name = "F_Opening01", RoomSetName = "F", Encounter = { Name = "OpeningGeneratedF", Completed = false } }
  local introEntry = { Header = "Intro_Hades", TextDelay = 2.2, FadeOutWait = 15.1 }
  local outroEntry = { Name = "Outro_PostTrueEnding01", TextDelay = 6.0, FadeOutWait = 23.0 }
  local biomeArgs = { BiomeStart = "BiomeF", BiomeEnd = "BiomeG" }
  local stock = {
    _worldTime = 10,
    GameState = { ReachedTrueEnding = false },
    SessionState = { MapLoads = 3 },
    SessionMapState = {},
    MapState = { OfferedExitDoors = {}, ActiveObstacles = {} },
    LootObjects = {},
    ActiveEnemies = {},
    CurrentRun = { Hero = hero1, CurrentRoom = room, Cleared = false },
    RunIntroData = { introEntry },
    GameOutroData = { Outro_PostTrueEnding01 = outroEntry },
    RoomData = {
      F_PostBoss01 = {
        LeavePostPresentationEvents = {
          { FunctionName = "BiomeMapPresentation", Args = biomeArgs },
        },
      },
    },
    _events = {},
    _fastForwarded = 0,
  }
  for _, name in ipairs(WorldView.WRAPPED) do stock[name] = function() end end
  function stock.GetLocation() return { X = 100, Y = 200 } end
  function stock.IdExists() return true end
  function stock.OnProjectileCreation() end
  function stock.OnProjectileDeath() end
  function stock.GetCompletedRuns() return 0 end
  function stock.AddInputBlock() end
  function stock.RemoveInputBlock() end
  function stock.AddTimerBlock() end
  function stock.RemoveTimerBlock() end
  function stock.SetInvulnerable() end
  function stock.SetVulnerable() end
  function stock.Stop() end
  function stock.Halt() end
  function stock.SetThingProperty() end
  function stock.SetThreadWait(tag)
    if tag == "RunInterstitial" then stock._fastForwarded = stock._fastForwarded + 1 end
  end
  function stock.killTaggedThreads() end
  function stock.StopSpeech() end
  function stock.wait() coroutine.yield() end
  function stock.waitUnmodified() coroutine.yield() end
  function stock.waitUntil(name)
    local co = coroutine.running()
    waiters[name] = waiters[name] or {}
    waiters[name][#waiters[name] + 1] = co
    coroutine.yield()
  end
  function stock.notifyExistingWaiters(name)
    local list = waiters[name]
    if not list then return end
    waiters[name] = nil
    for _, co in ipairs(list) do
      if coroutine.status(co) == "suspended" then
        local ok, err = coroutine.resume(co)
        if not ok then error(err, 0) end
      end
    end
  end
  -- Retail major cutscene bodies: each records whether barrier was ALREADY active on entry!
  function stock.RunInterstitialPresentation(data)
    stock.SessionMapState.PlayingInterstitial = true
    stock._events[#stock._events + 1] = { name = "RunInterstitialPresentation", activeOnEntry = stock._game:CutsceneBarrierActive(), header = data.Header or data.Name }
    stock.wait(1.0)
    stock.SessionMapState.PlayingInterstitial = nil
  end
  function stock.ShowRunIntro()
    stock.RunInterstitialPresentation(introEntry)
  end
  function stock.DeathPresentation()
    stock._events[#stock._events + 1] = { name = "DeathPresentation", activeOnEntry = stock._game:CutsceneBarrierActive() }
    stock.wait(1.0)
  end
  function stock.StartDeathLoopPresentation()
    stock._events[#stock._events + 1] = { name = "StartDeathLoopPresentation", activeOnEntry = stock._game:CutsceneBarrierActive() }
    stock.wait(1.0)
  end
  function stock.HubPostCreditsStartPresentation()
    stock._events[#stock._events + 1] = { name = "HubPostCreditsStartPresentation", activeOnEntry = stock._game:CutsceneBarrierActive() }
  end
  function stock.BiomeMapPresentation()
    stock._events[#stock._events + 1] = { name = "BiomeMapPresentation", activeOnEntry = stock._game:CutsceneBarrierActive() }
  end
  function stock.DeathAreaRestorationIllustrationPresentation()
    stock._events[#stock._events + 1] = { name = "DeathAreaRestorationIllustrationPresentation", activeOnEntry = stock._game:CutsceneBarrierActive() }
  end
  function stock.ShowMemorySequence()
    stock._events[#stock._events + 1] = { name = "ShowMemorySequence", activeOnEntry = stock._game:CutsceneBarrierActive(), holds = stock._game.cutsceneBarrier.holds }
  end
  function stock.Flashback03MemoryPresentation()
    stock._events[#stock._events + 1] = { name = "Flashback03MemoryPresentation", activeOnEntry = stock._game:CutsceneBarrierActive(), holds = stock._game.cutsceneBarrier.holds }
    -- Nested call to ShowMemorySequence must NOT open a second barrier!
    stock.ShowMemorySequence()
  end

  env.rom.game = stock
  env.config.cutsceneTimeout = timeout or 60
  local session = Session.new("serve", 4)
  local game = Game.new(session)
  stock._game = game
  game.roomLoad = { room = room, name = room.Name, generation = 3, mapState = stock.SessionMapState,
    run = stock.CurrentRun, encounters = {}, encounterSerial = 0 }
  local roomInst = Util.roomInstance(game, game.roomLoad)
  function game:ActiveRoom() return room end
  function game:LoadedRoom() return self.roomLoad end
  function game:StockHero() return hero1 end
  function game:SeatHero(seat) return seat == 1 and hero1 or (seat == 2 and hero2 or nil) end
  function game:SeatOfHero(u) return u == hero1 and 1 or (u == hero2 and 2 or nil) end
  function game:ReadActors()
    local heroes = {}
    for s, slot in pairs(self.session.slots) do
      if Session.slotOnline(slot) then
        local h = self:SeatHero(s)
        if h then heroes[#heroes + 1] = { id = h.ObjectId, kind = "_PlayerUnit", x = 10 * s, y = 20, hp = h.Health, maxHp = h.MaxHealth, alive = true, playerId = s, facing = 0 } end
      end
    end
    return {
      heroes = heroes,
      enemies = {},
      room = { id = roomInst, name = room.Name, exitsUnlocked = false, leaving = false, encounter = { id = 1, name = room.Encounter.Name, completed = false } },
    }
  end

  local server = assert(Server.live(api, 27780, game))
  game:InstallHooks()
  return server, api, game, stock, room, biomeArgs, outroEntry
end

test("authority major hooks: ShowRunIntro opens barrier AT START with cue, waits after body, fast-forwards on all-skip", function()
  local server, api, game, stock = buildAuthorityWorld(60)
  local p1 = api.connect(Messages.hello("Alice", nil, 2))
  local p2 = api.connect(Messages.hello("Bob", nil, 2))
  assert(server:step())
  p1:read(); p2:read()

  -- Start ShowRunIntro in coroutine -> pauses inside RunInterstitialPresentation's wait(1.0).
  local co = coroutine.create(function() stock.ShowRunIntro() end)
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "suspended")
  eq(stock._events[1].name, "RunInterstitialPresentation")
  eq(stock._events[1].activeOnEntry, true, "barrier MUST be active BEFORE RunInterstitialPresentation runs")
  eq(game:CutsceneBarrierActive(), true)

  -- snap2 carries cue immediately while RunInterstitialPresentation is still running!
  assert(server:step())
  local snap = lastSnap2(p1)
  eq(snap.room.cut.kind, "RunIntro")
  eq(snap.room.cut.cue.op, "interstitial")
  eq(snap.room.cut.cue.tbl, "RunIntroData")
  eq(snap.room.cut.cue.idx, 1)
  eq(snap.room.cut.cue.key, "Intro_Hades")
  eq(snap.room.cut.cue.allowSkip, true)
  assert(Cutscene.line(game.cutsceneBarrier):find("cue=interstitial:RunIntroData:Intro_Hades", 1, true))

  -- Authority finishes its local RunInterstitialPresentation wait -> STILL held waiting for guests!
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "suspended", "authority holds after body until guests finish")
  eq(game:CutsceneBarrierActive(), true)

  -- Guests both report done -> barrier releases and ShowRunIntro returns.
  p1.incoming = frame(Messages.cutscene(1, "done"))
  p2.incoming = frame(Messages.cutscene(1, "done"))
  assert(server:step())
  eq(game:CutsceneBarrierActive(), false)
  eq(coroutine.status(co), "dead", "ShowRunIntro resumed and exited cleanly")

  -- All-skip releases the barrier cleanly without poking retail internal thread names (B13).
  local co2 = coroutine.create(function() stock.ShowRunIntro() end)
  assert(coroutine.resume(co2))
  eq(stock.SessionMapState.PlayingInterstitial, true)
  p1.incoming = frame(Messages.cutscene(2, "skip"))
  p2.incoming = frame(Messages.cutscene(2, "skip"))
  assert(server:step())
  eq(game:CutsceneBarrierActive(), false)
  eq(stock._fastForwarded, 0, "B13: no direct RunInterstitial thread manipulation")
  assert(coroutine.resume(co2))
  eq(coroutine.status(co2), "dead")
end)

test("authority major hooks: DeathPresentation, StartDeathLoop, HubPostCredits, BiomeMap, Restoration, Flashback03 nested dedup, D080 & D079", function()
  local server, api, game, stock, room, biomeArgs, outroEntry = buildAuthorityWorld(60)
  local p1 = api.connect(Messages.hello("Alice", nil, 2))
  local p2 = api.connect(Messages.hello("Bob", nil, 2))
  assert(server:step())
  p1:read(); p2:read()

  local function finishBoth(id)
    p1.incoming = frame(Messages.cutscene(id, "done"))
    p2.incoming = frame(Messages.cutscene(id, "done"))
    assert(server:step())
  end

  -- 1. DeathPresentation opens BEFORE body and holds before LoadMap("Hub_Main").
  local coDeath = coroutine.create(function() stock.DeathPresentation(stock.CurrentRun, nil, {}) end)
  assert(coroutine.resume(coDeath))
  eq(stock._events[#stock._events].activeOnEntry, true, "DeathPresentation barrier active on entry")
  assert(server:step())
  local snapD = lastSnap2(p1)
  eq(snapD.room.cut.cue.op, "death")
  eq(snapD.room.cut.cue.roomSet, "F")
  eq(snapD.room.cut.cue.encounter, "OpeningGeneratedF")
  assert(coroutine.resume(coDeath)) -- body finishes -> holds on barrier
  eq(coroutine.status(coDeath), "suspended", "DeathPresentation holds before LoadMap")
  finishBoth(snapD.room.cut.id)
  eq(coroutine.status(coDeath), "dead")

  -- 2. StartDeathLoopPresentation emits hub_respawn cue with firstPlay and load.
  local coHub = coroutine.create(function() stock.StartDeathLoopPresentation(stock.CurrentRun) end)
  assert(coroutine.resume(coHub))
  assert(server:step())
  local snapH = lastSnap2(p1)
  eq(snapH.room.cut.cue.op, "hub_respawn")
  eq(snapH.room.cut.cue.firstPlay, true)
  eq(snapH.room.cut.cue.load, 3)
  assert(coroutine.resume(coHub))
  finishBoth(snapH.room.cut.id)
  eq(coroutine.status(coHub), "dead")

  -- 3. HubPostCreditsStartPresentation emits hub_post_credits cue.
  local coPost = coroutine.create(function() stock.HubPostCreditsStartPresentation(stock.CurrentRun, {}) end)
  assert(coroutine.resume(coPost))
  assert(server:step())
  local snapPC = lastSnap2(p1)
  eq(snapPC.room.cut.cue.op, "hub_post_credits")
  finishBoth(snapPC.room.cut.id)
  eq(coroutine.status(coPost), "dead")

  -- 4. BiomeMapPresentation emits biome_map cue with RoomData key + idx + biomes.
  local coMap = coroutine.create(function() stock.BiomeMapPresentation({ Name = "F_PostBoss01" }, biomeArgs, {}) end)
  assert(coroutine.resume(coMap))
  assert(server:step())
  local snapBM = lastSnap2(p1)
  eq(snapBM.room.cut.cue.op, "biome_map")
  eq(snapBM.room.cut.cue.tbl, "RoomData")
  eq(snapBM.room.cut.cue.key, "F_PostBoss01")
  eq(snapBM.room.cut.cue.idx, 1)
  eq(snapBM.room.cut.cue.biomeStart, "BiomeF")
  eq(snapBM.room.cut.cue.biomeEnd, "BiomeG")
  finishBoth(snapBM.room.cut.id)
  eq(coroutine.status(coMap), "dead")

  -- 5. DeathAreaRestorationIllustrationPresentation emits restoration_illustration with >=90s timeout.
  local coRest = coroutine.create(function() stock.DeathAreaRestorationIllustrationPresentation() end)
  assert(coroutine.resume(coRest))
  eq(game.cutsceneBarrier.cue.op, "restoration_illustration")
  eq(game.cutsceneBarrier.timeout >= 90, true, "restoration timeout >= 90s")
  finishBoth(game.cutsceneBarrier.id)
  eq(coroutine.status(coRest), "dead")

  -- 6. Flashback03MemoryPresentation calling nested ShowMemorySequence opens ONLY ONE barrier (>=120s timeout).
  local holdsBefore = game.cutsceneBarrier.holds
  local coFb = coroutine.create(function() stock.Flashback03MemoryPresentation({}, {}) end)
  assert(coroutine.resume(coFb))
  eq(game.cutsceneBarrier.holds, holdsBefore + 1, "nested ShowMemorySequence did not open a second barrier")
  eq(game.cutsceneBarrier.cue.op, "flashback_memory")
  eq(game.cutsceneBarrier.timeout >= 120, true, "flashback_memory timeout >= 120s")
  -- D080 offline exemption: seat 1 skips, seat 2 disconnects -> immediate release!
  p1.incoming = frame(Messages.cutscene(game.cutsceneBarrier.id, "skip"))
  p2:close()
  assert(server:step())
  game:UpdateCutsceneBarrier()
  eq(game:CutsceneBarrierActive(), false, "D080 disconnect released flashback barrier")
  eq(coroutine.status(coFb), "dead")

  -- 7. GameOutro interstitial & D079 timeout guard.
  local p3 = api.connect(Messages.hello("Carol", nil, 2))
  assert(server:step())
  p3:read()
  env.config.cutsceneTimeout = 10 -- short explicit test timeout honored
  local coOutro = coroutine.create(function() stock.RunInterstitialPresentation(outroEntry, { AllowSkip = true }) end)
  assert(coroutine.resume(coOutro))
  eq(game.cutsceneBarrier.cue.tbl, "GameOutroData")
  eq(game.cutsceneBarrier.cue.key, "Outro_PostTrueEnding01")
  eq(game.cutsceneBarrier.timeout, 10, "explicit short timeout respected")
  assert(coroutine.resume(coOutro))
  eq(coroutine.status(coOutro), "suspended")
  api.now = api.now + 11
  game:UpdateCutsceneBarrier()
  eq(game:CutsceneBarrierActive(), false, "D079 timeout released barrier")
  eq(game.cutsceneBarrier.reason, "timeout")
  eq(coroutine.status(coOutro), "dead")

  -- 8. Solo / no live server -> zero blocking on all major cutscenes.
  game.roomSyncClock = nil
  local coSolo = coroutine.create(function() stock.DeathAreaRestorationIllustrationPresentation() end)
  assert(coroutine.resume(coSolo))
  eq(coroutine.status(coSolo), "dead", "solo zero blocking")
end)

-- ----------------------------------------------------- 3. Guest CutscenePlay + CutsceneView + Gate D040
local function mockGuestGame(lang)
  local nextId = 80000
  local alive, texts, waiters, tagged, sounds = {}, {}, {}, {}, {}
  local calls = {
    fadeIn = 0, fadeOut = 0, addInput = 0, removeInput = 0,
    unloadPkg = 0, loadPkg = 0, altShow = 0, altHide = 0,
    banners = {}, soundsPlayed = {}, soundsStopped = {},
    combatOff = 0, combatOn = 0, moveOff = 0, moveOn = 0,
    heroProps = {}, heroGroup = "Standing", heroAlpha = 1.0,
    hubRespawnRuns = 0,
  }
  local g = {
    ScreenCenterX = 960, ScreenCenterY = 540, ScreenScaleX = 1, ScreenScaleY = 1,
    Color = { Black = { 0, 0, 0, 1 }, White = { 1, 1, 1, 1 }, Red = { 1, 0, 0, 1 }, Turquoise = { 0, 1, 0.8, 1 }, TransparentRed = { 1, 0, 0, 0 } },
    CombatControlsDefaults = { "Attack1", "Attack2", "Rush" },
    NotifyResultsTable = {},
    SessionState = { MapLoads = 5 },
    SessionMapState = {},
    GameState = { TextLinesRecord = {}, BiomeMapRecord = {} },
    AudioState = {},
    ScreenAnchors = {},
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    ActiveEnemies = {},
    CurrentRun = {
      Hero = { ObjectId = 40000, Health = 50, MaxHealth = 50, InvulnerableFlags = {} },
      CurrentRoom = { Name = "F_Opening01", Encounter = { Name = "H2TGuestView" } },
      RoomHistory = {}, RoomCreations = {},
    },
    RunIntroData = { { Header = "Intro_Hades", TextDelay = 2.2, FadeOutWait = 15.1 } },
    RoomData = {
      F_PostBoss01 = {
        LeavePostPresentationEvents = {
          { FunctionName = "BiomeMapPresentation", Args = { BiomeStart = "BiomeF", BiomeEnd = "BiomeG" } },
        },
      },
    },
    HubRoomData = {
      Hub_Main = {
        Name = "Hub_Main",
        CameraClamps = { 1, 2 },
        OnLoadEvents = {
          { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = { PortraitArgs = {} } } },
        },
      },
    },
    EncounterData = { GeneratedF = { DeathMessage = "DeathMessage" } },
    _alive = alive, _texts = texts, _calls = calls, _tagged = tagged,
  }
  g.GetLanguage = function() return lang or "zh-CN" end
  g.CreateScreenObstacle = function(args)
    nextId = nextId + 1
    alive[nextId] = { kind = "screen", Name = args.Name, Animation = args.Animation, Group = args.Group, X = args.X, Y = args.Y }
    return nextId
  end
  g.CreateScreenComponent = function(args)
    local id = g.CreateScreenObstacle(args)
    return { Id = id }
  end
  g.SpawnObstacle = function(args)
    nextId = nextId + 1
    alive[nextId] = { kind = "world", Name = args.Name, Group = args.Group }
    return nextId
  end
  g.SpawnUnit = function() nextId = nextId + 1; return nextId end
  g.IdExists = function(args) return args and args.Id and alive[args.Id] ~= nil or false end
  g.Destroy = function(args)
    if type(args) ~= "table" then return end
    if args.Id then alive[args.Id] = nil; texts[args.Id] = nil end
    for _, id in ipairs(args.Ids or {}) do alive[id] = nil; texts[id] = nil end
  end
  g.CreateTextBox = function(args) if args and args.Id then texts[args.Id] = args end end
  g.DestroyTextBox = function(args) if args and args.Id then texts[args.Id] = nil end end
  g.UseableOn = function() end
  g.UseableOff = function() end
  g.PlaySound = function(args)
    nextId = nextId + 1
    sounds[nextId] = args and args.Name or "?"
    calls.soundsPlayed[#calls.soundsPlayed + 1] = sounds[nextId]
    return nextId
  end
  g.StopSound = function(args)
    if args and args.Id then calls.soundsStopped[#calls.soundsStopped + 1] = args.Id end
  end
  g.StopSpeech = function() end
  g.PauseMusic = function() end
  g.ResumeMusic = function() end
  g.FadeIn = function() calls.fadeIn = calls.fadeIn + 1 end
  g.FadeOut = function() calls.fadeOut = calls.fadeOut + 1 end
  g.AltAspectRatioFramesShow = function() calls.altShow = calls.altShow + 1 end
  g.AltAspectRatioFramesHide = function() calls.altHide = calls.altHide + 1 end
  g.HideCombatUI = function() end
  g.UnblockCombatUI = function() end
  g.ShowCombatUI = function() end
  g.AddInputBlock = function() calls.addInput = calls.addInput + 1 end
  g.RemoveInputBlock = function() calls.removeInput = calls.removeInput + 1 end
  g.ToggleCombatControl = function(_, on) if on then calls.combatOn = calls.combatOn + 1 else calls.combatOff = calls.combatOff + 1 end end
  g.ClearCombatControlBlock = function() calls.combatOn = calls.combatOn + 1 end
  g.TogglePlayerMove = function(on) if on then calls.moveOn = calls.moveOn + 1 else calls.moveOff = calls.moveOff + 1 end end
  g.LoadPackages = function() calls.loadPkg = calls.loadPkg + 1 end
  g.UnloadPackageGroup = function() calls.unloadPkg = calls.unloadPkg + 1 end
  g.GetLocation = function() return { X = 100, Y = 200 } end
  g.GetIds = function() return {} end
  g.GetIdsByType = function() return {} end
  g.GetUnitDataValue = function() return 540 end
  g.SetUnitProperty = function(args) calls.heroProps[args.Property] = args.Value end
  g.SetThingProperty = function(args) calls.heroProps[args.Property] = args.Value end
  g.SetColor = function() end
  g.SetAlpha = function(args) if args and args.Id == 40000 then calls.heroAlpha = args.Fraction end end
  g.SetScale = function() end
  g.SetAnimation = function() end
  g.CreateAnimation = function() end
  g.SetGoalAngle = function() end
  g.Flash = function() end
  g.ShakeScreen = function() end
  g.Stop = function() end
  g.Halt = function() end
  g.Teleport = function() end
  g.PanCamera = function() end
  g.LockCamera = function() end
  g.FocusCamera = function() end
  g.AdjustZoom = function() end
  g.ClearCameraClamp = function() end
  g.SetCameraClamp = function() end
  g.UnlockCameraMotion = function() end
  g.AdjustFrame = function() end
  g.AdjustColorGrading = function() end
  g.AdjustFullscreenBloom = function() end
  g.SetAudioEffectState = function() end
  g.CreateGroup = function() end
  g.InsertGroupBehind = function() end
  g.RemoveFromGroup = function(args) if args and args.Id == 40000 then calls.heroGroup = "none" end end
  g.AddToGroup = function(args) if args and args.Id == 40000 then calls.heroGroup = args.Name end end
  g.UnzeroMouseTether = function() end
  g.DisplayInfoBanner = function(_, args) calls.banners[#calls.banners + 1] = args.Text end
  g.CleanupEnemies = function() calls.cleanupEnemies = (calls.cleanupEnemies or 0) + 1 end
  g.DoomAppearancePresentation = function() calls.doomAppearance = (calls.doomAppearance or 0) + 1 end
  g.HadesSpeakingPresentation = function() calls.hadesTaunt = (calls.hadesTaunt or 0) + 1 end
  g.StopAnimation = function() end
  g.ClearEffect = function() end
  g.EffectPostClearAll = function() end
  g.ClearLootDrops = function() end
  g.ShouldIncrementEasyMode = function() return false end
  g.DeathEscapeVFX = function()
    local b = g.CreateScreenComponent({ Name = "rectangle01", Group = "Combat_UI_World_Add", Animation = "DeathSequenceFxBack" })
    g.ScreenAnchors.DeathFxBack = b.Id
  end
  -- Retail DeathPresentation contract (RoomPresentation.lua:1228-1651).
  g.DeathPresentation = function(currentRun, killer)
    calls.deathPresentationRuns = (calls.deathPresentationRuns or 0) + 1
    g.AddInputBlock({ Name = "DeathPresentation" })
    g.HideCombatUI("Death", { FadeDuration = 0.0 })
    g.CleanupEnemies({ Destroy = true, DestroyIgnoreId = killer.ObjectId })
    g.StopAnimation({ Id = killer.ObjectId })
    g.ScreenAnchors.DeathBacking = g.CreateScreenObstacle({ Name = "rectangle01", Group = "Combat_UI_World_Backing" })
    g.ScreenAnchors.DeathBackground = g.CreateScreenObstacle({ Name = "rectangle01", Group = "Combat_UI_World_Backing" })
    g.RemoveFromGroup({ Id = currentRun.Hero.ObjectId, Name = "Standing" })
    g.AddToGroup({ Id = currentRun.Hero.ObjectId, Name = "Combat_Menu", DrawGroup = true })
    g.wait(0.02)
    g.thread(g.DisplayInfoBanner, nil, { Text = currentRun.Cleared and "OutroDeathMessageAlt" or "DeathMessage" })
    g.wait(1.0)
    g.thread(g.DeathEscapeVFX, currentRun.Hero.ObjectId, -95)
    g.DoomAppearancePresentation()
    g.wait(1.25)
    g.SetAlpha({ Id = currentRun.Hero.ObjectId, Fraction = 0.0, Duration = 0.2 })
    g.RemoveInputBlock({ Name = "DeathPresentation" })
  end
  g.RunInterstitialPresentation = function(data)
    g.AddInputBlock({ Name = "ShowingInterstitial" })
    g.AltAspectRatioFramesShow()
    local bg = g.CreateScreenObstacle({ Name = "rectangle01", Group = "Combat_Menu_Overlay" })
    local pr = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_Menu_Overlay" })
    g.CreateTextBox({ Id = pr, Text = data.Header })
    g.wait(2.0, "RunInterstitial")
    g.FadeOut({ Duration = 1.0 })
    g.Destroy({ Id = bg }); g.Destroy({ Id = pr })
    g.AltAspectRatioFramesHide()
    g.RemoveInputBlock({ Name = "ShowingInterstitial" })
  end
  g.StartDeathLoopPresentation = function(run)
    calls.hubRespawnRuns = calls.hubRespawnRuns + 1
    g.AddInputBlock({ Name = "DeathWalkBlock" })
    g.SetUnitProperty({ Property = "Speed", Value = 0, DestinationId = run.Hero.ObjectId })
    g.SetUnitProperty({ Property = "CollideWithObstacles", Value = false, DestinationId = run.Hero.ObjectId })
    local bg = g.SpawnObstacle({ Name = "rectangle01", Group = "Combat_UI_World" })
    g.wait(1.0)
    g.Destroy({ Id = bg })
    g.SetUnitProperty({ Property = "Speed", Value = 540, DestinationId = run.Hero.ObjectId })
    g.SetUnitProperty({ Property = "CollideWithObstacles", Value = true, DestinationId = run.Hero.ObjectId })
    g.RemoveInputBlock({ Name = "DeathWalkBlock" })
  end
  g.HubPostCreditsStartPresentation = function(run)
    calls.hubRespawnRuns = calls.hubRespawnRuns + 1
    g.wait(0.5)
  end
  g.BiomeMapPresentation = function(_, args)
    g.AddInputBlock({ Name = "BiomeMapPresentation" })
    g.UnloadPackageGroup({ Group = "Biome" })
    g.LoadPackages({ Name = "BiomeMap", IgnoreAssert = true })
    g.SpawnObstacle({ Name = "rectangle01", Group = "Combat_UI" })
    g.SpawnObstacle({ Name = "BlankObstacle", Group = "Combat_UI" })
    g.wait(1.5)
    g.RemoveInputBlock({ Name = "BiomeMapPresentation" })
  end
  g.DeathAreaRestorationIllustrationPresentation = function()
    local ill = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_Menu_Overlay", Animation = "HouseRenovation" })
    g.AltAspectRatioFramesShow()
    local s = g.PlaySound({ Name = "/Leftovers/Object Ambiences/ReconstructionAmbience" })
    g.waitUnmodified(43.0)
    g.StopSound({ Id = s })
    g.AltAspectRatioFramesHide()
    g.Destroy({ Id = ill })
  end
  g.ShowMemorySequence = function()
    local ill = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_Menu_Overlay", Animation = "EndingFlashback" })
    g.waitUnmodified(67.0)
    g.Destroy({ Id = ill })
  end

  local function pushWait(tag)
    local co = coroutine.running()
    local key = tag or "Untagged"
    tagged[key] = tagged[key] or {}
    tagged[key][#tagged[key] + 1] = co
    coroutine.yield()
  end
  g.wait = function(_, tag) pushWait(tag) end
  g.waitUnmodified = function(_, tag) pushWait(tag) end
  g.waitUntil = function(ev)
    waiters[ev] = coroutine.running()
    coroutine.yield()
  end
  g.killTaggedThreads = function(tag) tagged[tag] = nil end
  g.killWaitUntilThreads = function(ev) waiters[ev] = nil end
  g.notifyExistingWaiters = function(ev)
    local co = waiters[ev]
    waiters[ev] = nil
    if co and coroutine.status(co) == "suspended" then assert(coroutine.resume(co)) end
  end
  g.NotifyOnInteract = function(args) waiters["__interact:" .. args.Notify] = args.Ids end
  g.thread = function(fn, ...)
    local co = coroutine.create(fn)
    assert(coroutine.resume(co, ...))
    return co
  end
  g._stepAllWaits = function()
    local list = {}
    for tag, cos in pairs(tagged) do
      for _, co in ipairs(cos) do list[#list + 1] = co end
      tagged[tag] = nil
    end
    for _, co in ipairs(list) do
      if coroutine.status(co) == "suspended" then assert(coroutine.resume(co)) end
    end
  end
  g._aliveCount = function()
    local n = 0; for _ in pairs(alive) do n = n + 1 end; return n
  end
  for _, list in ipairs({ Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.PERSIST }) do
    for _, fnName in ipairs(list) do if g[fnName] == nil then g[fnName] = function() end end end
  end
  g.SetConfigOption = function() end
  g.LoadMap = function() end
  g.SetupObstacle = function() end
  g.RunEventsGeneric = function() end
  g.StartRoom = function() end
  g.RestoreUnlockRoomExits = function() end
  g.SetPlayerInvulnerable = function() end
  g.SetPlayerVulnerable = function() end
  return g
end

test("guest CutscenePlay: RunInterstitial natural completion -> auto done + FadeIn, and mid-playback Skip -> immediate cleanup & waiting", function()
  local g = mockGuestGame("zh-CN")
  local gate = Gate.new()
  Gate.install(gate, g, "load")
  local view = View.new()
  CutscenePlay.attach(gate, g, view.cutscenePlay)

  local sent = {}
  view.cutscene = function(id, op) sent[#sent + 1] = { id = id, op = op }; return true end

  inLanguage("zh-CN", function()
    Gate.follow(g, "F_Opening01", 1, view.stream)
    Gate.bind(g, "F_Opening01", 1, view.stream)

    -- 1. Natural playback of RunInterstitialPresentation (RunIntroData[1]).
    local snap1 = Messages.snap2(1, 1.0, {
      name = "F_Opening01", inst = 1, exits = false, combat = false, sync = "running",
      cut = {
        id = 1, kind = "RunIntro", states = { [1] = "watching", [2] = "watching" }, left = 58,
        cue = { op = "interstitial", tbl = "RunIntroData", idx = 1, key = "Intro_Hades", allowSkip = true },
      },
    }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "Alice", "Bob" })
    View.snapshot(view, snap1, 1.0)
    View.update(view, g, 1.1, 1, 40000, "F_Opening01")

    eq(view.cutscenePlay.state, "playing")
    eq(view.cutscenePlay.op, "interstitial")
    eq(view.cutscenePlay.played, 1)
    eq(CutscenePlay.isActive(view.cutscenePlay), true)
    eq(CutscenePlay.camera(view.cutscenePlay).hold, "cutscene:interstitial")
    eq(g._calls.addInput, 0, "AddInputBlock suppressed inside CutscenePlay so Skip remains clickable")
    eq(g._alive[view.cutsceneView.ids.title].Group, "Overlay", "CutsceneView renders on Overlay above full-screen cutscene")

    -- Resume retail wait -> completes naturally -> auto sends done + FadeIn!
    g._stepAllWaits()
    eq(view.cutscenePlay.state, "done")
    eq(view.cutscenePlay.completed, 1)
    eq(view.cutscenePlay.errors, 0)
    eq(#sent, 1); eq(sent[1].id, 1); eq(sent[1].op, "done")
    eq(g._calls.fadeIn >= 1, true, "FadeIn called after RunInterstitialPresentation")

    -- Check view-status.txt readback format.
    local lines = {}
    CutscenePlay.lines(view.cutscenePlay, lines)
    eq(lines[1], "cutscenePlay id=1 op=interstitial state=done played=1 completed=1 cancelled=0 errors=0 lastOp=interstitial lastError=none")

    -- 2. Skip mid-playback on cut id=2 -> immediately destroys black screen & sends skip!
    local snap2 = Messages.snap2(2, 2.0, {
      name = "F_Opening01", inst = 1, exits = false, combat = false, sync = "running",
      cut = {
        id = 2, kind = "RunIntro", states = { [1] = "watching", [2] = "watching" }, left = 58,
        cue = { op = "interstitial", tbl = "RunIntroData", idx = 1, key = "Intro_Hades", allowSkip = true },
      },
    }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "Alice", "Bob" })
    View.snapshot(view, snap2, 2.0)
    View.update(view, g, 2.1, 1, 40000, "F_Opening01")
    eq(view.cutscenePlay.state, "playing")
    eq(view.cutscenePlay.played, 2)

    -- Click Skip button -> CutsceneView.clickSkip cancels CutscenePlay IMMEDIATELY and sends skip!
    local okSkip = CutsceneView.clickSkip(view.cutsceneView, view.cutscene)
    eq(okSkip, true)
    eq(view.cutscenePlay.state, "skipped")
    eq(view.cutscenePlay.cancelled, 1)
    eq(CutscenePlay.isActive(view.cutscenePlay), false)
    eq(sent[#sent].id, 2); eq(sent[#sent].op, "skip")

    -- Authority reports seat 1 skipped, seat 2 watching -> waiting banner shown, no leftover interstitial obstacles.
    local snap3 = Messages.snap2(3, 3.0, {
      name = "F_Opening01", inst = 1, exits = false, combat = false, sync = "running",
      cut = {
        id = 2, kind = "RunIntro", states = { [1] = "skipped", [2] = "watching" }, left = 56,
        cue = { op = "interstitial", tbl = "RunIntroData", idx = 1, key = "Intro_Hades", allowSkip = true },
      },
    }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "Alice", "Bob" })
    View.snapshot(view, snap3, 3.0)
    View.update(view, g, 3.1, 1, 40000, "F_Opening01")
    eq(view.cutsceneView.phase, "waiting")
    eq(g._texts[view.cutsceneView.ids.status].RawText, "正在等待 Bob 结束过场动画（1/2）")

    -- Barrier release -> all obstacles (including CutsceneView) destroyed!
    local snap4 = Messages.snap2(4, 4.0, {
      name = "F_Opening01", inst = 1, exits = false, combat = false, sync = "running",
    }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "Alice", "Bob" })
    View.snapshot(view, snap4, 4.0)
    View.update(view, g, 4.1, 1, 40000, "F_Opening01")
    eq(g._aliveCount(), 0, "zero leaked screen obstacles after barrier release")
  end)

  eq(view.cutscenePlay.errors, 0)
  eq(GateStatus.total(gate, Gate.PERSIST), 0, "D040 persist == 0")
  eq(GateStatus.total(gate, Gate.PLATFORM), 0, "D040 platform == 0")
  eq(GateStatus.total(gate, Gate.REJECT), 0, "D040 reject == 0")
  Gate.uninstall(gate, g)
end)

test("guest CutscenePlay: DeathPresentation (nil killer), Own combat-mode while down, and clean teardown on release", function()
  local g = mockGuestGame("zh-CN")
  local gate = Gate.new()
  Gate.install(gate, g, "load")
  local view = View.new()
  local own = Own.new({})
  CutscenePlay.attach(gate, g, view.cutscenePlay)

  local sent = {}
  view.cutscene = function(id, op) sent[#sent + 1] = { id = id, op = op }; return true end

  inLanguage("zh-CN", function()
    Gate.follow(g, "F_Opening01", 2, view.stream)
    Gate.bind(g, "F_Opening01", 2, view.stream)

    local snapDeath = Messages.snap2(10, 1.0, {
      name = "F_Opening01", inst = 2, exits = false, combat = true, sync = "running",
      cut = {
        id = 5, kind = "DeathPresentation", states = { [1] = "watching", [2] = "watching" }, left = 58,
        cue = { op = "death", allowSkip = true, roomSet = "F", encounter = "GeneratedF" },
      },
    }, { 0, 0 }, { { k = "2:1", c = "hero", s = 1, x = 100, y = 200 } },
      { { hp = 0, mhp = 50, mp = 0, mmp = 0, blk = { "cutsceneBarrier" } }, { hp = 0, mhp = 50, mp = 0, mmp = 0, blk = { "cutsceneBarrier" } } },
      { "Alice", "Bob" })
    View.snapshot(view, snapDeath, 1.0)
    View.update(view, g, 1.1, 1, 40000, "F_Opening01")
    Own.frame(own, g, 1.1, snapDeath, 1, 40000, false, view)

    eq(view.cutscenePlay.state, "playing")
    eq(view.cutscenePlay.op, "death")
    eq(g._calls.deathPresentationRuns, 1, "retail DeathPresentation invoked directly (D102 B6)")
    eq(g._calls.cleanupEnemies or 0, 0, "CleanupEnemies suppressed inside DeathPresentation")
    eq(g._calls.doomAppearance or 0, 0, "DoomAppearancePresentation suppressed inside DeathPresentation")
    eq(own.blockMode, "combat", "Own uses combat-only block while watching DeathPresentation even with hp=0")
    eq(g._calls.heroGroup, "Combat_Menu", "hero elevated to Combat_Menu during death scene")

    -- Step through all waits of DeathPresentation -> banner shown + auto-done sent.
    for _ = 1, 10 do g._stepAllWaits() end
    eq(view.cutscenePlay.state, "done")
    eq(view.cutscenePlay.completed, 1)
    eq(view.cutscenePlay.errors, 0)
    eq(g._calls.banners[1], "DeathMessage", "stock DeathMessage banner displayed")
    eq(sent[1].id, 5); eq(sent[1].op, "done")

    -- Barrier release cleans up DeathBacking/DeathBackground and restores hero to Standing + alpha 1.
    local snapFree = Messages.snap2(11, 2.0, {
      name = "F_Opening01", inst = 2, exits = false, combat = false, sync = "running",
    }, { 0, 0 }, { { k = "2:1", c = "hero", s = 1, x = 100, y = 200 } },
      { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } },
      { "Alice", "Bob" })
    View.snapshot(view, snapFree, 2.0)
    View.update(view, g, 2.1, 1, 40000, "F_Opening01")
    eq(g._aliveCount(), 0, "all death backing obstacles destroyed on release")
    eq(g._calls.heroGroup, "Standing", "hero restored to Standing group")
    eq(g._calls.heroAlpha, 1.0, "hero alpha restored to 1.0")
  end)

  eq(GateStatus.total(gate, Gate.PERSIST), 0)
  eq(GateStatus.total(gate, Gate.PLATFORM), 0)
  eq(GateStatus.total(gate, Gate.REJECT), 0)
  Gate.uninstall(gate, g)
end)

test("guest CutscenePlay: Hub_Main entry (no double play), resume fallback, and local roaming no-trigger", function()
  local g = mockGuestGame("zh-CN")
  local gate = Gate.new()
  Gate.install(gate, g, "load")
  Gate.setMode(gate, g, "local")
  local cp = CutscenePlay.new()
  CutscenePlay.attach(gate, g, cp)

  local sent = {}
  local sendFn = function(id, op) sent[#sent + 1] = { id = id, op = op }; return true end

  -- Path A: Guest installed `entry` -> retail StartDeathLoop runs StartDeathLoopPresentation on MapLoads=5.
  g.SessionState.MapLoads = 5
  g.CurrentHubRoom = g.HubRoomData.Hub_Main
  local hubCut = {
    id = 7, kind = "HubRespawn", states = { [1] = "watching", [2] = "watching" }, left = 58,
    cue = { op = "hub_respawn", firstPlay = false, load = 5, allowSkip = true },
  }
  -- Simulate retail StartDeathLoop calling StartDeathLoopPresentation in a coroutine.
  g.thread(function() g.StartDeathLoopPresentation(g.CurrentRun) end)
  eq(cp.state, "playing")
  eq(cp.played, 1)
  eq(g._calls.hubRespawnRuns, 1)

  -- While it is running, snap2 arrives with room.cut id=7 -> binds id=7, does NOT play a second time!
  CutscenePlay.update(cp, g, hubCut, 1, sendFn, 20, { localMode = true, hubMode = "local", loading = false })
  eq(g._calls.hubRespawnRuns, 1, "no double play while retail StartDeathLoopPresentation is running")
  eq(cp.cutId, 7)

  -- Retail StartDeathLoopPresentation completes -> sends done(7), records hubPlayedLoads[5]!
  g._stepAllWaits()
  eq(cp.state, "done")
  eq(cp.completed, 1)
  eq(#sent, 1); eq(sent[1].id, 7); eq(sent[1].op, "done")

  -- Subsequent frame with same cut id=7 -> still no double play!
  CutscenePlay.update(cp, g, hubCut, 1, sendFn, 20, { localMode = true, hubMode = "local", loading = false })
  eq(g._calls.hubRespawnRuns, 1, "no replay after completion")

  -- Path B: Next death returns on MapLoads=6 via `resume` (retail StartDeathLoop did NOT run).
  g.SessionState.MapLoads = 6
  local hubCut2 = {
    id = 8, kind = "HubRespawn", states = { [1] = "watching", [2] = "watching" }, left = 58,
    cue = { op = "hub_respawn", firstPlay = false, load = 6, allowSkip = true },
  }
  -- While hubMode == "view" (still streaming commit) -> waits cleanly without playing!
  CutscenePlay.update(cp, g, hubCut2, 1, sendFn, 21, { localMode = true, hubMode = "view", loading = false })
  eq(g._calls.hubRespawnRuns, 1, "waits while hub commit not yet installed")
  -- Once Hub_Main is loaded in local mode -> CutscenePlay launches StartDeathLoopPresentation!
  CutscenePlay.update(cp, g, hubCut2, 1, sendFn, 21, { localMode = true, hubMode = "local", loading = false })
  eq(g._calls.hubRespawnRuns, 2, "resume fallback launched StartDeathLoopPresentation once Hub_Main ready")
  eq(cp.state, "playing")
  g._stepAllWaits()
  eq(cp.state, "done")
  eq(g._calls.heroProps.Speed, 540, "hero Speed restored")
  eq(g._calls.heroProps.CollideWithObstacles, true, "hero CollideWithObstacles restored")
  eq(sent[#sent].id, 8); eq(sent[#sent].op, "done")

  -- Path C: Local Crossroads roaming Hub_PreRun -> Hub_Main (no room.cut) -> zero replay!
  g.SessionState.MapLoads = 7
  CutscenePlay.update(cp, g, nil, 1, sendFn, 21, { localMode = true, hubMode = "local", loading = false })
  eq(g._calls.hubRespawnRuns, 2, "local Hub_PreRun <-> Hub_Main roaming never triggers respawn cutscene")
  eq(cp.state, "idle")

  eq(GateStatus.total(gate, Gate.PERSIST), 0)
  eq(GateStatus.total(gate, Gate.PLATFORM), 0)
  Gate.uninstall(gate, g)
end)

test("guest CutscenePlay: BiomeMap, Restoration, FlashbackMemory + mid-playback room-change cleanup & View.migrate", function()
  local g = mockGuestGame("en")
  local gate = Gate.new()
  Gate.install(gate, g, "load")
  local cp = CutscenePlay.new()
  CutscenePlay.attach(gate, g, cp)
  local sent = {}
  local sendFn = function(id, op) sent[#sent + 1] = { id = id, op = op }; return true end

  -- 1. BiomeMapPresentation: suppresses UnloadPackageGroup, cleans up all map obstacles on finish.
  local cutMap = {
    id = 10, kind = "BiomeMap", states = { [1] = "watching" }, left = 58,
    cue = { op = "biome_map", tbl = "RoomData", key = "F_PostBoss01", idx = 1, biomeStart = "BiomeF", biomeEnd = "BiomeG", allowSkip = true },
  }
  CutscenePlay.update(cp, g, cutMap, 1, sendFn, 30)
  eq(cp.state, "playing")
  eq(g._calls.unloadPkg, 0, "UnloadPackageGroup suppressed on guest during BiomeMapPresentation")
  eq(g._calls.loadPkg, 1, "BiomeMap package loaded")
  eq(g._aliveCount() >= 2, true, "BiomeMap obstacles created")
  g._stepAllWaits()
  eq(cp.state, "done")
  eq(g._aliveCount(), 0, "BiomeMap obstacles cleaned up after completion")
  eq(sent[#sent].id, 10); eq(sent[#sent].op, "done")

  -- 2. RestorationIllustration: stops looping sound and destroys illustration on room change!
  local cutRest = {
    id = 11, kind = "RestorationIllustration", states = { [1] = "watching" }, left = 88,
    cue = { op = "restoration_illustration", allowSkip = true },
  }
  CutscenePlay.update(cp, g, cutRest, 1, sendFn, 30)
  eq(cp.state, "playing")
  eq(g._aliveCount(), 1, "HouseRenovation illustration obstacle alive")
  eq(#g._calls.soundsPlayed >= 1, true, "looping ambience started")
  -- Room changes mid-playback -> immediate cleanup, zero leaked obstacles or audio!
  CutscenePlay.update(cp, g, nil, 1, sendFn, 31)
  eq(cp.state, "idle")
  eq(cp.cancelled, 1)
  eq(g._aliveCount(), 0, "illustration destroyed on room change")
  eq(#g._calls.soundsStopped >= 1, true, "looping ambience stopped on cancel")
  eq(g._calls.altHide >= 1, true, "AltAspectRatioFramesHide called on cancel")

  -- 3. FlashbackMemory: plays EndingFlashback and auto-reports done.
  local cutMem = {
    id = 12, kind = "FlashbackMemory", states = { [1] = "watching" }, left = 118,
    cue = { op = "flashback_memory", allowSkip = true },
  }
  CutscenePlay.update(cp, g, cutMem, 1, sendFn, 31)
  eq(cp.state, "playing")
  g._stepAllWaits()
  eq(cp.state, "done")
  eq(g._aliveCount(), 0, "EndingFlashback obstacle destroyed on finish")
  eq(sent[#sent].id, 12); eq(sent[#sent].op, "done")

  -- 4. Hot-reload View.migrate adds cutscenePlay.
  local legacy = View.new()
  legacy.cutscenePlay = nil
  local added = View.migrate(legacy)
  eq(added >= 1, true, "View.migrate added cutscenePlay")
  eq(type(legacy.cutscenePlay), "table")
  eq(legacy.cutscenePlay.state, "idle")

  eq(cp.errors, 0)
  eq(GateStatus.total(gate, Gate.PERSIST), 0)
  eq(GateStatus.total(gate, Gate.PLATFORM), 0)
  Gate.uninstall(gate, g)
end)

test("D095 I_PostBoss01 & s9 fixes: DreamBed, TimeMirror (ownsHeroMove), HadesSpear, Restoration RestoredCameraClamps + HallwayDimmers, and Hub DeathBacking cleanup", function()
  local CutsceneHack = env.import("hack/cutscene.lua")
  -- 1. Protocol & authority MAJOR_CUTSCENES hooks for DreamBed, TimeMirror, UseHadesSpear.
  for _, op in ipairs({ "dream_bed", "time_mirror", "hades_spear" }) do
    eq(Messages.CUTSCENE_CUE_OPS[op], true, "CUTSCENE_CUE_OPS includes " .. op)
    eq(Messages.validCutsceneCue({ op = op, allowSkip = true }), true, "validCutsceneCue " .. op)
  end
  local gAuth = { GameState = { TextLinesRecord = {} } }
  local dreamCue, dreamKind = CutsceneHack.MAJOR_CUTSCENES.DreamBedPresentation(nil, gAuth)
  eq(dreamCue.op, "dream_bed"); eq(dreamCue.firstPlay, true); eq(dreamKind, "DreamBed")
  gAuth.GameState.TextLinesRecord.ZagreusPastFirstMeeting = true
  local dreamCue2 = CutsceneHack.MAJOR_CUTSCENES.DreamBedPresentation(nil, gAuth)
  eq(dreamCue2.firstPlay, false, "second DreamBed skips first-meeting wait")
  local mirrorCue, mirrorKind = CutsceneHack.MAJOR_CUTSCENES.TimeMirrorPresentation(nil, gAuth)
  eq(mirrorCue.op, "time_mirror"); eq(mirrorKind, "TimeMirror")
  local spearCue, spearKind = CutsceneHack.MAJOR_CUTSCENES.UseHadesSpearPresentation(nil, gAuth)
  eq(spearCue.op, "hades_spear"); eq(spearKind, "HadesSpear")

  -- 2. Guest replay of DreamBed, TimeMirror, UseHadesSpear + D040 zero persistence/AddResource.
  local g = mockGuestGame("zh-CN")
  local clampedIds, hallwayFaded, addResourceCalls, secretMusicCalls, mirrorAnims = nil, 0, 0, 0, {}
  g.RoomData.I_DeathAreaRestored = {
    SoftClamp = 0.75,
    RestoredCameraClamps = { 555717, 422050, 422049 },
  }
  g.SetCameraClamp = function(args) clampedIds = args and args.Ids end
  g.GetIds = function(args)
    if args and args.Names and args.Names[1] == "HallwayDimmers01" then return { 601, 602 } end
    if args and args.Name == "MirrorKiraIds" then return { 603 } end
    if args and args.Name == "MirrorCollision" then return { 604 } end
    if args and args.Name == "TentIntroDimmer_01" then return { 605 } end
    return {}
  end
  local origSetAlpha = g.SetAlpha
  g.SetAlpha = function(args)
    if args and type(args.Ids) == "table" and args.Ids[1] == 601 and args.Fraction == 0 then
      hallwayFaded = hallwayFaded + 1
    end
    return origSetAlpha(args)
  end
  g.SetAnimation = function(args)
    if args and args.DestinationId == 390021 then mirrorAnims[#mirrorAnims + 1] = args.Name end
  end
  g.AddResource = function() addResourceCalls = addResourceCalls + 1 end
  g.SecretMusicPlayer = function() secretMusicCalls = secretMusicCalls + 1 end
  g.AdjustRadialBlurDistance = function() end
  g.AdjustRadialBlurStrength = function() end
  g.AngleTowardTarget = function() end
  g.DoRumble = function() end
  g.FullScreenFadeOutAnimation = function() g.ScreenAnchors.Transition = g.CreateScreenObstacle({ Name = "BlankObstacle" }) end
  g.FullScreenFadeInAnimation = function() end
  g.SetPlayerDarkside = function() end
  g.NightmareScreenEffects = function()
    g.ScreenAnchors.FullscreenAlertFxAnchor = g.CreateScreenObstacle({ Name = "BlankObstacle" })
  end
  g.DreamBedPresentation = function()
    g.FullScreenFadeOutAnimation()
    g.thread(g.NightmareScreenEffects)
    g.wait(1.0)
    g.FullScreenFadeInAnimation()
  end
  g.TimeMirrorPresentation = function()
    g.SecretMusicPlayer("/Music/MusicExploration4_MC_Mirror")
    g.SetAlpha({ Ids = nil, Fraction = 0.0 }) -- nil Ids guard
    g.wait(1.0)
  end
  g.UseHadesSpearPresentation = function()
    g.AddResource("HadesSpearPoints", 1)
    g.wait(0.5)
  end

  local gate = Gate.new()
  Gate.install(gate, g, "load")
  local cp = CutscenePlay.new()
  CutscenePlay.attach(gate, g, cp)
  local sent = {}
  local sendFn = function(id, op) sent[#sent + 1] = { id = id, op = op }; return true end

  -- DreamBed plays & cleans up transition/vignette while applying mirror visuals.
  CutscenePlay.update(cp, g, { id = 20, kind = "DreamBed", states = { [1] = "watching" }, left = 58, cue = dreamCue }, 1, sendFn, 40)
  eq(cp.state, "playing"); eq(cp.op, "dream_bed")
  g._stepAllWaits()
  eq(cp.state, "done")
  eq(g.ScreenAnchors.Transition, nil, "DreamBed Transition destroyed")
  eq(g.ScreenAnchors.FullscreenAlertFxAnchor, nil, "DreamBed vignette destroyed")
  eq(mirrorAnims[#mirrorAnims], "HouseMirror02", "MirrorOnPresentation visuals applied")
  eq(sent[#sent].id, 20); eq(sent[#sent].op, "done")

  -- TimeMirror sets ownsHeroMove = true (prevents Own.frame pause teleport snap-back) and suppresses SecretMusicPlayer.
  CutscenePlay.update(cp, g, { id = 21, kind = "TimeMirror", states = { [1] = "watching" }, left = 58, cue = mirrorCue }, 1, sendFn, 40)
  eq(cp.state, "playing"); eq(cp.op, "time_mirror")
  eq(cp.active.ownsHeroMove, true, "TimeMirror marks ownsHeroMove = true")
  eq(secretMusicCalls, 0, "SecretMusicPlayer suppressed so PresMirror stays single BGM authority")
  g._stepAllWaits()
  eq(cp.state, "done")
  eq(sent[#sent].id, 21); eq(sent[#sent].op, "done")

  -- UseHadesSpear suppresses AddResource (D040).
  CutscenePlay.update(cp, g, { id = 22, kind = "HadesSpear", states = { [1] = "watching" }, left = 28, cue = spearCue }, 1, sendFn, 40)
  eq(cp.state, "playing")
  eq(addResourceCalls, 0, "AddResource suppressed on guest during UseHadesSpearPresentation")
  g._stepAllWaits()
  eq(cp.state, "done")
  eq(sent[#sent].id, 22); eq(sent[#sent].op, "done")

  -- Restoration illustration applies RestoredCameraClamps + fades HallwayDimmers01/02 on completion!
  CutscenePlay.update(cp, g, {
    id = 23, kind = "RestorationIllustration", states = { [1] = "watching" }, left = 88,
    cue = { op = "restoration_illustration", allowSkip = true },
  }, 1, sendFn, 41)
  g._stepAllWaits()
  eq(cp.state, "done")
  eq(clampedIds and clampedIds[1], 555717, "RestoredCameraClamps applied on completion")
  eq(hallwayFaded, 1, "HallwayDimmers01/02 faded out")

  -- Retail StartDeathLoopPresentation clears any pending DeathBacking from previous DeathPresentation.
  g.ScreenAnchors.DeathBacking = g.CreateScreenObstacle({ Name = "rectangle01" })
  cp.pendingCleanup = { cleaned = false, ownedIds = {}, soundIds = {}, cleanup = function(game)
    if game.ScreenAnchors.DeathBacking then
      game.Destroy({ Id = game.ScreenAnchors.DeathBacking })
      game.ScreenAnchors.DeathBacking = nil
    end
  end }
  Gate.setMode(gate, g, "local")
  g.CurrentHubRoom = g.HubRoomData.Hub_Main
  g.SessionState.MapLoads = 99
  g.thread(function() g.StartDeathLoopPresentation(g.CurrentRun) end)
  eq(g.ScreenAnchors.DeathBacking, nil, "pending DeathBacking destroyed before StartDeathLoopPresentation")
  g._stepAllWaits()
  eq(cp.errors, 0)
  eq(GateStatus.total(gate, Gate.PERSIST), 0)
  eq(GateStatus.total(gate, Gate.PLATFORM), 0)
  Gate.uninstall(gate, g)
end)

print(("cutscene_play: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
