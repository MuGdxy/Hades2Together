-- tools/dual/reset.lua: dual reset / checkpoint on a fake stock game.
--   texlua tests/dual_reset.lua
local Reset = assert(loadfile("tools/dual/reset.lua"))()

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
Reset.install(state, g, function() return game end)
local saveWrapper, randomWrapper = g.RequestSave, g.RandomInit
Reset.install(state, g, function() return game end)
eq(g.RequestSave, saveWrapper, "RequestSave wrapped once")
eq(g.RandomInit, randomWrapper, "RandomInit wrapped once")
-- A reload: a new copy of the module on the same state wraps nothing again.
local Reset2 = assert(loadfile("tools/dual/reset.lua"))()
Reset2.install(state, g, function() return game end)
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
  assert(not pcall(stockKill, "Brawler"), "the stock Kill errors while the hub room is current")
  req = assert(Reset.request(state, g, game, "safe", "hub", 1200))
  eq(g.CurrentHubRoom, nil, "no hub room after reset safe (cold boot)")
  eq(g.PreviousDeathAreaRoom, nil, "no previous death area room")
  eq(options.BlockGameplayTimer, false, "gameplay timer unblocked as at a run start")
  eq(next(blocks), nil, "no input block left after reset safe (cold boot)")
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

-- Failures.
eq(select(2, Reset.request(state, g, game, "missing", "20", 900)), "no checkpoint missing")
req = assert(Reset.request(state, g, game, "safe", "21", 1000))
Reset.update(state, g, game, snapshot(), 1121)
eq(req.stage, "failed")
assert(req.reason:match("^timeout"), req.reason)
print("dual_reset ok")
