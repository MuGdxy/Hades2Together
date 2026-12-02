-- tools/dual/reset.lua: dual reset / checkpoint on a fake stock game.
--   texlua tests/dual_reset.lua
local Reset = assert(loadfile("tools/dual/reset.lua"))()
-- The authority's hook registry (src/hack/hooks.lua): one per fake game.
local Hooks = assert(loadfile("src/hack/hooks.lua"))()
local registries = setmetatable({}, { __mode = "k" })
local function hooksFor(g)
  registries[g] = registries[g] or { Hooks = Hooks, reg = Hooks.new() }
  return registries[g]
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- Copy keeps cycles, shared tables and metatables; it is independent.
do
  local shared = { n = 1 }
  local meta = {}
  local t = setmetatable({ a = shared, b = shared, list = { shared } }, meta)
  t.self = t
  local c = Reset.copy(t)
  assert(c ~= t and c.self == c, "cycle")
  assert(c.a == c.b and c.list[1] == c.a and c.a ~= shared, "shared reference kept, not aliased")
  eq(getmetatable(c), meta, "metatable")
  c.a.n = 2
  eq(shared.n, 1, "independent")
  local fn = function() end
  eq(Reset.copy(fn), fn, "function by reference")
end

-- The stock pieces the module touches, with the stock call order of a map
-- load: LoadMap -> OnPreThingCreation (RandomInit first, then StartNewGame
-- when GameState is nil) -> OnAnyLoad -> StartRoom.
local function fakeGame()
  local g = { NextSeeds = { [1] = 111 }, SessionState = { MapLoads = 1 }, loads = {}, saves = 0, randoms = 0 }
  g.RoomData = { F_Reprieve01 = {}, F_Combat01 = {} }
  function g.thread(fn, ...) fn(...) end
  function g.RequestSave(args) g.saves = g.saves + 1; g.lastSave = args end
  function g.RandomInit(rngId)
    g.randoms = g.randoms + 1
    g.seedUsed = g.NextSeeds[rngId or 1] or "clock"
  end
  function g.StartNewGame(map)
    g.GameState = { fresh = true }
    g.CurrentRun = { CurrentRoom = { Name = map, Encounter = { Name = "Empty" } }, RoomHistory = {}, Hero = { Health = 30, MaxHealth = 30, Traits = {} } }
  end
  function g.LoadMap(args)
    g.loads[#g.loads + 1] = args.Name
    g.SessionState.MapLoads = g.SessionState.MapLoads + 1
    -- OnPreThingCreation
    g.RandomInit()
    if g.GameState == nil then g.StartNewGame(args.Name) end
    -- OnAnyLoad -> StartRoom
    g.room = g.CurrentRun.CurrentRoom
  end
  -- The stock LeaveRoom tail: next room chosen, history pushed, RequestSave, LoadMap.
  function g.LeaveRoom(name, encounter)
    local run = g.CurrentRun
    table.insert(run.RoomHistory, run.CurrentRoom)
    run.CurrentRoom = { Name = name, Encounter = { Name = encounter } }
    g.NextSeeds[1] = 222
    g.RequestSave({ StartNextMap = name })
    g.LoadMap({ Name = name })
  end
  return g
end

local g = fakeGame()
local session = {}
local game = { session = session, roomSync = { phase = "running" }, killAllRequest = { id = 3 }, exitVote = { phase = "voting" } }
g.StartNewGame("F_Reprieve01")
local state = Reset.new()
Reset.install(state, g, function() return game end, hooksFor(g))
local saveWrapper, randomWrapper = g.RequestSave, g.RandomInit
Reset.install(state, g, function() return game end, hooksFor(g))
eq(g.RequestSave, saveWrapper, "RequestSave hooked once")
eq(g.RandomInit, randomWrapper, "RandomInit hooked once")
-- A reload: a new copy of the module on the same state wraps nothing again.
local Reset2 = assert(loadfile("tools/dual/reset.lua"))()
Reset2.install(state, g, function() return game end, hooksFor(g))
eq(g.RequestSave, saveWrapper, "reload keeps the wrapper")
eq(state.module, Reset2, "wrappers call the newest copy")

-- Real run: enter F_Combat01 through the stock LeaveRoom; the wrapper keeps
-- the retail checkpoint (the next room, its encounter, the next seed).
g.CurrentRun.Hero.Traits = { { Name = "ApolloWeaponBoon" } }
-- Seat 2's hero table of this run (hack/seat_context.lua seatHero, D047 P2).
local slot2 = {}
local seatHero = { Traits = { { Name = "PoseidonWeaponBoon" } }, Health = 21 }
game.seatContext = { heroes = { run = g.CurrentRun, byKey = { [slot2] = seatHero }, fresh = {} } }
g.LeaveRoom("F_Combat01", "GeneratedF")
eq(g.saves, 1, "stock RequestSave still runs")
eq(state.entry.map, "F_Combat01")
eq(state.entry.seed, 222)
eq(state.entry.run.CurrentRoom.Encounter.Name, "GeneratedF")
eq(#state.entry.run.RoomHistory, 1)
local entryRun = g.CurrentRun

eq(Reset.save(state, g, "start1"), "start", "saved before the clear")
-- Combat: the hero takes damage and the encounter completes; reward on the floor.
g.CurrentRun.Hero.Health = 12
g.CurrentRun.CurrentRoom.Encounter.Completed = true
eq(Reset.save(state, g, "cleared"), "cleared")
eq(select(2, Reset.save(state, g, "safe")), "bad checkpoint name")
g.CurrentRun.CurrentRoom.ExitsUnlocked = true
eq(select(2, Reset.save(state, g, "late")), "exits already unlocked; save before the reward is taken")
g.CurrentRun.CurrentRoom.ExitsUnlocked = nil

-- Room projections the update step reads (player snapshot room).
local roomId = 10
local function snapshot(extra)
  roomId = roomId
  local r = { id = roomId, name = g.CurrentRun.CurrentRoom.Name, leaving = false, exitsUnlocked = g.CurrentRun.CurrentRoom.ExitsUnlocked == true, rewards = {} }
  for k, v in pairs(extra or {}) do r[k] = v end
  return { room = r }
end
local function barrier(now)
  -- Game:UpdateRoomSync holds the new StartRoom, then releases it.
  game.roomSync = { phase = "running", startedAt = now, holds = 1 }
end

-- reset safe: a new run through StartNewGame, no copy of the old one.
local req = assert(Reset.request(state, g, game, "safe", "1", 100))
eq(game.killAllRequest, nil, "kill request dropped")
eq(game.roomSync, nil, "barrier state dropped")
eq(game.exitVote, nil, "exit vote dropped")
eq(g.loads[#g.loads], "F_Reprieve01")
eq(g.GameState.fresh, true, "StartNewGame ran")
eq(g.CurrentRun.CurrentRoom.Name, "F_Reprieve01")
eq(#g.CurrentRun.Hero.Traits, 0, "no boons in the new run")
eq(g.seedUsed, "clock", "boot seed")
assert(req.applied, "applied at RandomInit")
Reset.update(state, g, game, snapshot(), 101)
eq(req.stage, "loading", "waits for the barrier")
barrier(101.5)
roomId = 11
Reset.update(state, g, game, snapshot(), 102)
eq(req.stage, "ready")
eq(req.ms, 2000)
eq(state.done, 1)
assert(Reset.line(state):match("^ready id=1 target=safe map=F_Reprieve01 phase=start "), Reset.line(state))

-- reset start1: the entry copy again, encounter not cleared, seat heroes follow.
req = assert(Reset.request(state, g, game, "start1", "2", 200))
eq(g.loads[#g.loads], "F_Combat01")
assert(g.CurrentRun ~= entryRun, "a copy, not the live table")
eq(g.CurrentRun.CurrentRoom.Encounter.Name, "GeneratedF")
eq(g.CurrentRun.CurrentRoom.Encounter.Completed, nil, "entry state, before the clear")
eq(g.CurrentRun.Hero.Health, 30, "entry HP")
eq(g.seedUsed, 222, "retail checkpoint seed")
eq(game.seatContext.heroes.run, g.CurrentRun, "seat heroes follow the restored run")
local restored = game.seatContext.heroes.byKey[slot2]
assert(restored and restored ~= seatHero, "a copy of seat 2's hero table under the same roster slot")
eq(restored.Traits[1].Name, "PoseidonWeaponBoon", "seat 2's boon restored")
eq(restored.Health, 21, "seat 2's HP restored")
barrier(200.5)
roomId = 12
Reset.update(state, g, game, snapshot(), 201)
eq(req.stage, "ready")

-- reset cleared (twice): the same entry, then stock Kill until the reward is there.
for round = 1, 2 do
  local kills = 0
  game.KillAllReceipt = function() return { pending = 0 } end
  game.KillAll = function()
    kills = kills + 1
    if kills == 2 then g.CurrentRun.CurrentRoom.Encounter.Completed = true end
  end
  req = assert(Reset.request(state, g, game, "cleared", tostring(10 + round), 300 * round))
  eq(g.CurrentRun.CurrentRoom.Encounter.Completed, nil, "the restore starts the room again")
  eq(g.CurrentRun.Hero.Health, 30, "entry HP, not the HP after the fight")
  local now = 300 * round
  barrier(now + 0.5)
  roomId = 20 + round
  Reset.update(state, g, game, snapshot(), now + 1)
  eq(req.stage, "clearing")
  assert(select(2, Reset.request(state, g, game, "safe", "x", now + 1)):match("in progress"), "one at a time")
  Reset.update(state, g, game, snapshot(), now + 1.1)
  Reset.update(state, g, game, snapshot(), now + 1.7)
  eq(kills, 2)
  Reset.update(state, g, game, snapshot(), now + 2.3)
  eq(req.stage, "clearing", "waits for the reward")
  Reset.update(state, g, game, snapshot({ rewards = { { id = 5 } } }), now + 2.5)
  eq(req.stage, "ready")
  eq(req.kills, 2)
end
-- The stored checkpoint itself never changes.
eq(state.checkpoints.cleared.run.CurrentRoom.Encounter.Completed, nil)

-- The run ended in the hub (the stock hero died): stock DeathAreaRoomTransition set
-- CurrentHubRoom (Hub_Main data has no Kills), PreviousDeathAreaRoom and
-- BlockGameplayTimer. reset safe must leave the same session globals as a cold
-- /DirectLoad boot, so the stock Kill (CombatLogic.lua: local currentRoom =
-- CurrentHubRoom or CurrentRun.CurrentRoom; currentRoom.Kills[name] = ...) counts
-- into the new run's room again instead of erroring.
do
  local options = {}
  function g.SetConfigOption(args) options[args.Name] = args.Value end
  local stockStartNewGame = g.StartNewGame
  function g.StartNewGame(map)
    stockStartNewGame(map)
    g.CurrentRun.CurrentRoom.Kills = {} -- stock StartNewRun (RunLogic.lua: room.Kills = room.Kills or {})
  end
  local function stockKill(name)
    local currentRoom = g.CurrentHubRoom or g.CurrentRun.CurrentRoom
    currentRoom.Kills[name] = (currentRoom.Kills[name] or 0) + 1
  end
  -- Engine input blocks left by a task the reset cut off (a stock UseLoot or
  -- dialogue mid way): a cold boot has none (p2 live run 2).
  local blocks = { UseLoot = true, PlayTextLines = true }
  function g.RemoveInputBlock(args) if args.All then blocks = {} else blocks[args.Name] = nil end end
  g.CurrentHubRoom = { Name = "Hub_Main" }
  g.PreviousDeathAreaRoom = { Name = "Hub_PreRun" }
  options.BlockGameplayTimer = true
  -- a remembrance or a dream cut off by a reset (story live run)
  g.SessionState = g.SessionState or {}
  g.SessionState.InFlashback, g.SessionState.InDreamSequence, g.SessionState.MapLoads = true, true, 7
  assert(not pcall(stockKill, "Brawler"), "the stock Kill errors while the hub room is current")
  req = assert(Reset.request(state, g, game, "safe", "hub", 1200))
  eq(g.CurrentHubRoom, nil, "no hub room after reset safe (cold boot)")
  eq(g.PreviousDeathAreaRoom, nil, "no previous death area room")
  eq(options.BlockGameplayTimer, false, "gameplay timer unblocked as at a run start")
  eq(next(blocks), nil, "no input block left after reset safe (cold boot)")
  eq(g.SessionState.InFlashback, nil, "no remembrance after reset safe (cold boot)")
  eq(g.SessionState.InDreamSequence, nil, "no dream after reset safe (cold boot)")
  eq((g.SessionState.MapLoads or 0) >= 7, true, "H2T's own session counter kept (the load counts on)")
  eq(g.CurrentRun.CurrentRoom.Name, "F_Reprieve01")
  local ok, err = pcall(stockKill, "Brawler")
  assert(ok, "stock Kill after reset safe from the hub: " .. tostring(err))
  eq(g.CurrentRun.CurrentRoom.Kills.Brawler, 1)
  barrier(1201)
  roomId = roomId + 1
  Reset.update(state, g, game, snapshot(), 1202)
  eq(req.stage, "ready")
  g.StartNewGame = stockStartNewGame
end

-- reset new <map> with preset writes (M0 G1/G2): the stock StartNewGame ->
-- GameStateInit -> StartNewRun -> CreateRoom of the map; GameState writes land
-- before StartNewRun (CreateRoom already sees them), CurrentRun writes after.
local State = assert(loadfile("tools/milestone/state.lua"))()
local Persist = assert(loadfile("tools/milestone/persist.lua"))()
do
  local h = fakeGame()
  h.RoomData = { F_Reprieve01 = {}, F_Opening01 = { GameStart = true }, F_Combat01 = {}, N_Opening01 = {} }
  h.HubRoomData = { Hub_Main = {} }
  h.EncounterData = { OpeningEmpty = {}, FIntroFight = {}, FCastTutorialFight = {} }
  local seen = {}
  function h.RunStateInit()
    h.CurrentRun.ActivationRecord = h.CurrentRun.ActivationRecord or {}
    h.CurrentRun.TextLinesRecord = h.CurrentRun.TextLinesRecord or {}
  end
  function h.StartNewRun(prevRun, args)
    h.CurrentRun = { TextLinesRecord = {}, RoomHistory = {}, Hero = { Health = 30, MaxHealth = 30, Traits = {} } }
    -- CreateRoom: the encounter choice reads GameState (FCastTutorialFight after one run).
    local second = #h.GameState.RunHistory >= 1
    seen.completedAtCreate = h.GameState.CompletedRunsCache
    h.CurrentRun.CurrentRoom = { Name = args.RoomName, Encounter = { Name = second and "FCastTutorialFight" or "OpeningEmpty" } }
    return h.CurrentRun
  end
  function h.StartNewGame(map)
    h.GameState = { RunHistory = {}, TextLinesRecord = {}, CompletedRunsCache = 0, ClearedRunsCache = 0 }
    if h.CurrentRun == nil then h.StartNewRun(nil, { RoomName = map, StartingBiome = "F" }) end
  end
  local s = Reset.new()
  s.State = State
  local hgame = { session = {} }
  Reset.install(s, h, function() return hgame end, hooksFor(h))
  local wrapper = h.StartNewRun
  Reset.install(s, h, function() return hgame end, hooksFor(h))
  eq(h.StartNewRun, wrapper, "StartNewRun wrapped once")
  -- A reload: the hook calls the newest module, no second hook.
  local ResetReloaded = assert(loadfile("tools/dual/reset.lua"))()
  local calls = 0
  local stockStart = ResetReloaded.startNewRun
  ResetReloaded.startNewRun = function(...) calls = calls + 1; return stockStart(...) end
  ResetReloaded.install(s, h, function() return hgame end, hooksFor(h))
  eq(h.StartNewRun, wrapper, "a reload keeps the hook")

  -- Hub maps and unknown maps are refused before anything loads.
  local loads = #h.loads
  assert(select(2, Reset.request(s, h, hgame, "new", "n0", 10, { map = "Hub_Main" })):match("is a hub map"))
  eq(select(2, Reset.request(s, h, hgame, "new", "n0", 10, { map = "X_Nowhere" })), "no RoomData for X_Nowhere")
  -- A preset that breaks an invariant is refused before the load too.
  local bad = { assert(State.parseAssignment("GameState.CompletedRunsCache=1")) }
  assert(select(2, Reset.request(s, h, hgame, "new", "n0", 10, { map = "F_Opening01", writes = bad })):match("^preset rejected: .*derived from RunHistory"))
  eq(#h.loads, loads, "nothing loaded")

  local chain = assert(State.loadPreset(function(n)
    local f = io.open("tools/milestone/presets/" .. n .. ".lua", "rb"); if not f then return nil end
    local t = f:read("*a"); f:close(); return t end, "P1"))
  local all = {}
  for _, w in ipairs(chain.writes) do all[#all + 1] = w end
  all[#all + 1] = assert(State.parseAssignment("CurrentRun.TextLinesRecord.HecateFirstMeeting=true"))
  local r = assert(Reset.request(s, h, hgame, "new", "n1", 20, { map = "F_Opening01", writes = all, preset = "P1" }))
  eq(h.loads[#h.loads], "F_Opening01")
  eq(h.CurrentRun.CurrentRoom.Name, "F_Opening01", "cold boot into the requested map")
  eq(seen.completedAtCreate, 1, "GameState writes before StartNewRun (derived cache recomputed)")
  eq(h.CurrentRun.CurrentRoom.Encounter.Name, "FCastTutorialFight", "the room was created from the preset state")
  eq(h.GameState.TextLinesRecord.ApolloFirstPickUp, true)
  eq(h.CurrentRun.TextLinesRecord.HecateFirstMeeting, true, "CurrentRun writes after StartNewRun")
  eq(type(h.GameState.RunHistory[1].ActivationRecord), "table", "stock RunStateInit on the stub")
  eq(r.written, #all, "every write applied")
  eq(s.fresh.TextLinesRecord.ApolloFirstPickUp, nil, "the dump base is the cold boot before the preset writes")
  eq(s.fresh.CompletedRunsCache, 0)
  eq(calls, 1, "the hook ran the reloaded module")
  game.roomSync = nil
  hgame.roomSync = { phase = "running", startedAt = 20.5 }
  Reset.update(s, h, hgame, { room = { id = 90, name = "F_Opening01", leaving = false, rewards = {} } }, 21)
  eq(r.stage, "ready")
  assert(Reset.line(s):match("^ready id=n1 target=new map=F_Opening01 .* preset=P1 writes=%d+ written=%d+"), Reset.line(s))

  -- A CurrentRun record without its lifetime record is refused before the load.
  local late = { assert(State.parseAssignment("CurrentRun.TextLinesRecord.NotInLifetime=true")) }
  assert(select(2, Reset.request(s, h, hgame, "new", "n2", 30, { map = "F_Opening01", writes = late })):match("exceeds"))
  -- Plain reset new without writes is the stock boot of that map.
  r = assert(Reset.request(s, h, hgame, "new", "n3", 40, { map = "N_Opening01" }))
  eq(h.CurrentRun.CurrentRoom.Name, "N_Opening01"); eq(#h.GameState.RunHistory, 0, "no preset: fresh save")
  hgame.roomSync = { phase = "running", startedAt = 40.5 }
  Reset.update(s, h, hgame, { room = { id = 91, name = "N_Opening01", leaving = false, rewards = {} } }, 41)
  eq(r.stage, "ready")
end

-- The retail hooks go through the hook registry (owner test.reset): after N
-- hot reloads of the probe and of src (Game:InstallHooks syncs every src owner
-- and keeps the test package's "test.*" owners, src/hack/seat_context_game.lua
-- HOOKED_ELSEWHERE) each of the three names is one dispatcher layer over the
-- retail function, with test.reset once in its chain. Wrappers of the earlier
-- revision (plain closures on the globals) are taken off first.
do
  local h = fakeGame()
  local stock = { StartNewRun = function() return "stockRun" end, RequestSave = h.RequestSave, RandomInit = h.RandomInit }
  h.StartNewRun = stock.StartNewRun
  -- The old revision's wrappers on two names.
  local s = Reset.new()
  do
    local inner = h.StartNewRun
    s.runHook = function(...) return inner(...) end
    h.StartNewRun = s.runHook
    local original = h.RandomInit
    s.randomWrapper = function(...) return original(...) end
    h.RandomInit = s.randomWrapper
  end
  local hooks = { Hooks = Hooks, reg = Hooks.new() }
  local keep = setmetatable({ seatContext = true, worldView = true }, { __index = function(_, owner)
    return type(owner) == "string" and owner:match("^test%.") ~= nil or nil
  end })
  local hgame = { session = {} }
  for i = 1, 6 do
    local Module = assert(loadfile("tools/dual/reset.lua"))()
    Module.install(s, h, function() return hgame end, hooks)
    -- A src hot reload: Game:InstallHooks syncs its own owners (one here) and keeps test.*.
    Hooks.syncAll(hooks.reg, h, { saveGuard = { { "RequestSave", function(nextFn, ...) return nextFn(...) end } } }, keep)
    Module.install(s, h, function() return hgame end, hooks) -- every server step
    eq(s.module, Module, "reload " .. i .. ": the hooks call the newest module")
  end
  for _, name in ipairs({ "StartNewRun", "RequestSave", "RandomInit" }) do
    eq(Hooks.depth(hooks.reg, h, name), 1, name .. " is one layer after 6 reloads")
    eq(Hooks.original(hooks.reg, h, name), stock[name], name .. " original is the retail function")
    local owners = Hooks.chain(hooks.reg, name)
    local n = 0
    for _, owner in ipairs(owners) do if owner == "test.reset" then n = n + 1 end end
    eq(n, 1, name .. " has test.reset once (" .. table.concat(owners, ">") .. ")")
  end
  eq(table.concat(Hooks.chain(hooks.reg, "RequestSave"), ">"), "test.reset>saveGuard", "test.reset is outermost (priority 5)")
  eq(s.runHook, nil, "old StartNewRun wrapper taken off"); eq(s.randomWrapper, nil, "old RandomInit wrapper taken off")
  -- The chain still works: a save request is captured, the retail save runs once.
  h.StartNewGame("F_Reprieve01")
  local saves = h.saves
  h.LeaveRoom("F_Combat01", "GeneratedF")
  eq(h.saves, saves + 1, "retail RequestSave ran once through the chain")
  eq(s.entry and s.entry.map, "F_Combat01", "the checkpoint capture saw the request")
  -- Without a registry install refuses (every retail hook goes through it).
  assert(not pcall(Reset.install, Reset.new(), h, function() return hgame end), "install without the registry is refused")
end

-- reset new writes the night's room records (state.Night, tools/dual/night.lua
-- Night.forNew) right before the stock CreateRoom of the target, so CreateRoom
-- chooses with them; after a walk the room is made as through its door
-- (Night.createLikeDoor); --set still overrides; reset safe stays a bare cold
-- boot. The walk itself on the stock scripts: tests/night_stock.lua.
do
  local h = fakeGame()
  h.RoomData = { F_Reprieve01 = { RoomSetName = "F" }, H_Boss01 = { RoomSetName = "H" } }
  h.EncounterData = {}
  function h.RunStateInit() end
  function h.StartNewRun(prevRun, args)
    h.CurrentRun = { TextLinesRecord = {}, RoomHistory = {}, BiomesReached = {}, BiomeVisitOrder = {}, EnteredBiomes = 0,
      Hero = { Health = 30, MaxHealth = 30, Traits = {} } }
    h.CurrentRun.CurrentRoom = h.CreateRoom(h.RoomData[args.RoomName], args)
    return h.CurrentRun
  end
  -- The stock CreateRoom chooses the encounter: the difficulty variant when EnteredBiomes is 0
  -- (BossChronos02 requires BossDifficultyActive, ShrineLogic.lua:939-963).
  function h.CreateRoom(data, args)
    return { Name = args.RoomName, Encounter = { Name = h.CurrentRun.EnteredBiomes == 0 and "BossVariant02" or "Boss01" } }
  end
  function h.StartNewGame(map)
    h.GameState = { RunHistory = {}, TextLinesRecord = {}, CompletedRunsCache = 0, ClearedRunsCache = 0, BiomeVisits = {} }
    if h.CurrentRun == nil then h.StartNewRun(nil, { RoomName = map }) end
  end
  -- A Night double: records the call, walks two rooms.
  local calls = {}
  local night = { text = function(status) return status.result .. ":" .. status.rooms end }
  function night.forNew(g, run, map)
    calls[#calls + 1] = { map = map, room = run.CurrentRoom }
    run.EnteredBiomes = 3
    run.BiomesReached.F, run.BiomesReached.G = true, true
    run.RoomHistory = { { Name = "F_Opening01" }, { Name = "G_PostBoss01" } }
    return { result = "walked", rooms = 2 }
  end
  function night.createLikeDoor(g, create, data, args)
    calls[#calls].door = true
    return create(data, args)
  end
  function night.mapLoad(g, run, room) calls[#calls].mapLoad = room.Name end
  local s = Reset.new()
  s.State, s.Night = State, night
  local hgame = { session = {} }
  Reset.install(s, h, function() return hgame end, hooksFor(h))
  local r = assert(Reset.request(s, h, hgame, "new", "b1", 10, { map = "H_Boss01" }))
  eq(#calls, 1, "one walk"); eq(calls[1].map, "H_Boss01"); eq(calls[1].room, nil, "before the target room exists")
  eq(calls[1].door, true, "the target is made as through the walk's door")
  eq(calls[1].mapLoad, "H_Boss01", "the target's map load recomputes the depth caches")
  eq(h.CurrentRun.EnteredBiomes, 3, "H guardian: third biome of the night")
  eq(r.derived, "walked:2")
  eq(h.CurrentRun.CurrentRoom.Encounter.Name, "Boss01", "CreateRoom chose the encounter with the night's records")
  eq(h.CreateRoom ~= nil and debug.getinfo(h.CreateRoom).short_src:find("dual_reset") ~= nil, true, "the stock CreateRoom is back")
  hgame.roomSync = { phase = "running", startedAt = 10.5 }
  Reset.update(s, h, hgame, { room = { id = 95, name = "H_Boss01", leaving = false, rewards = {} } }, 11)
  assert(Reset.line(s):match("derived=walked:2"), Reset.line(s))
  -- --set overrides the walked value.
  r = assert(Reset.request(s, h, hgame, "new", "b2", 20, { map = "H_Boss01", writes = { assert(State.parseAssignment("CurrentRun.EnteredBiomes=0")) } }))
  eq(h.CurrentRun.EnteredBiomes, 0, "--set CurrentRun.EnteredBiomes wins"); eq(r.written, 1)
  eq(h.CurrentRun.BiomesReached.G, true, "the other walked fields stay")
  -- A failing walk is reported, the boot goes on.
  night.forNew = function() error("walk broke") end
  hgame.roomSync = { phase = "running", startedAt = 20.5 }
  Reset.update(s, h, hgame, { room = { id = 96, name = "H_Boss01", leaving = false, rewards = {} } }, 21)
  r = assert(Reset.request(s, h, hgame, "new", "b3", 25, { map = "H_Boss01" }))
  assert(r.derived:match("^error:.*walk broke"), r.derived)
  eq(h.CurrentRun.CurrentRoom.Name, "H_Boss01")
  -- reset safe is reset new F_Reprieve01: it walks its night too (doorfid part 2).
  night.forNew = function(g, run, map)
    calls[#calls + 1] = { map = map, room = run.CurrentRoom }
    run.EnteredBiomes = 1
    run.RoomHistory = { { Name = "F_Opening01" } }
    return { result = "walked", rooms = 1, traits = { SurfacePenalty = true } }
  end
  local granted = {}
  function h.HeroHasTrait() return false end
  function h.AddTraitToHero(args) granted[#granted + 1] = args.TraitName end
  function night.grantTraits(g, traits)
    local out = {}
    for name in pairs(traits) do g.thread(g.AddTraitToHero, { TraitName = name }); out[#out + 1] = name end
    return out
  end
  hgame.roomSync = { phase = "running", startedAt = 25.5 }
  Reset.update(s, h, hgame, { room = { id = 97, name = "H_Boss01", leaving = false, rewards = {} } }, 26)
  local before = #calls
  r = assert(Reset.request(s, h, hgame, "safe", "b4", 30))
  eq(#calls, before + 1, "reset safe walks"); eq(calls[#calls].map, "F_Reprieve01")
  eq(h.CurrentRun.CurrentRoom.Name, "F_Reprieve01"); eq(h.CurrentRun.EnteredBiomes, 1, "reset safe: F entered"); eq(r.derived, "walked:1")
  eq(h.CurrentRun.CurrentRoom.Encounter.Name, "Boss01", "reset safe: CreateRoom after the walk")
  -- The walked encounters' traits are granted once the room is ready (the hero exists).
  eq(#granted, 0, "no trait before the room is ready")
  hgame.roomSync = { phase = "running", startedAt = 30.5 }
  Reset.update(s, h, hgame, { room = { id = 98, name = "F_Reprieve01", leaving = false, rewards = {} } }, 31)
  eq(r.stage, "ready"); eq(granted[1], "SurfacePenalty", "trait granted when ready")
  assert(Reset.line(s):match("granted=SurfacePenalty"), Reset.line(s))
end

-- Checkpoint files (M0 G3): saved through the store, found again after a restart.
do
  local files = {}
  local store = { encode = Persist.encode, decode = Persist.decode,
    write = function(name, text) files[name] = text; return true end, read = function(name) return files[name] end }
  local h = fakeGame()
  h.StartNewGame("F_Reprieve01")
  local s = Reset.new()
  s.store = store
  local slot2 = { name = "Guest2" }
  local hgame = { session = { slots = { [2] = slot2 } } }
  store.slots = function() return hgame.session.slots end
  Reset.install(s, h, function() return hgame end, hooksFor(h))
  h.CurrentRun.Hero.Traits = { { Name = "ApolloWeaponBoon" } }
  h.GameState.TextLinesRecord = { ApolloFirstPickUp = true }
  -- Seat 2's hero table of this run (seat_context.lua seatHero, keyed by the roster slot).
  hgame.seatContext = { heroes = { run = h.CurrentRun, byKey = { [slot2] = { Traits = { { Name = "ZeusWeaponBoon" } } } } } }
  h.LeaveRoom("F_Combat01", "GeneratedF")
  local phase, err, stored = Reset.save(s, h, "disk1")
  eq(phase, "start"); eq(err, nil); eq(stored, "file")
  assert(files.disk1 and files.disk1:match("^h2t%-graph 2\n"), "written")
  -- Restart: a new server state and session with the same files; reset by name reads the file.
  local slot2b = { name = "Guest2" }
  hgame.session.slots = { [2] = slot2b }
  hgame.seatContext = {}
  local s2 = Reset.new()
  s2.store = store
  Reset.install(s2, h, function() return hgame end, hooksFor(h))
  h.CurrentRun.Hero.Health = 3
  local r = assert(Reset.request(s2, h, hgame, "disk1", "d1", 50))
  eq(r.fromFile, true)
  eq(h.loads[#h.loads], "F_Combat01")
  eq(h.CurrentRun.CurrentRoom.Encounter.Name, "GeneratedF")
  eq(h.CurrentRun.Hero.Health, 30, "entry state from the file")
  eq(h.CurrentRun.Hero.Traits[1].Name, "ApolloWeaponBoon")
  eq(h.GameState.TextLinesRecord.ApolloFirstPickUp, true)
  eq(h.seedUsed, 222, "seed from the file")
  eq(hgame.seatContext.heroes.byKey[slot2b].Traits[1].Name, "ZeusWeaponBoon", "seat 2 hero mapped to the new session's slot")
  eq(hgame.seatContext.heroes.run, h.CurrentRun)
  assert(Reset.line(s2):match("fromFile=true"), Reset.line(s2))
  hgame.roomSync = { phase = "running", startedAt = 50.5 }
  Reset.update(s2, h, hgame, { room = { id = 92, name = "F_Combat01", leaving = false, rewards = {} } }, 51)
  eq(r.stage, "ready")
  -- A broken file is reported, not used.
  files.junk = "not a checkpoint"
  assert(select(2, Reset.request(s2, h, hgame, "junk", "d2", 60)):match("unreadable"))
  -- Without a store a save stays in memory.
  local s3 = Reset.new()
  Reset.install(s3, h, function() return hgame end, hooksFor(h))
  h.LeaveRoom("F_Combat01", "GeneratedF")
  eq(select(3, Reset.save(s3, h, "mem")), "memory")
  -- A failing write is reported with the save.
  s3.store = { encode = Persist.encode, write = function() return nil, "disk full" end }
  eq(select(3, Reset.save(s3, h, "mem2")), "failed:disk full")
end

-- Failures.
eq(select(2, Reset.request(state, g, game, "missing", "20", 900)), "no checkpoint missing")
req = assert(Reset.request(state, g, game, "safe", "21", 1000))
Reset.update(state, g, game, snapshot(), 1121)
eq(req.stage, "failed")
assert(req.reason:match("^timeout"), req.reason)
print("dual_reset ok")
