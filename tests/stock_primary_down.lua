-- Independent calls through the normal authority hooks and installed combat
-- and door Lua. Native actors, scheduling, and presentation use fixture ports.
local scripts = assert(arg[1], "expected installed Content/Scripts directory")
local modules, env = {}, setmetatable({}, { __index = _G })
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local function installed(stock, file, first, nextFunction)
  local source = assert(io.open(scripts .. "/" .. file))
  local body = source:read("*a")
  source:close()
  local start = assert(body:find("function " .. first .. "(", 1, true))
  local finish = assert(body:find("function " .. nextFunction .. "(", start + 1, true))
  assert(load(body:sub(start, finish - 1), "@" .. file, "t", stock))()
end

local Session = env.import("protocol/session.lua")
local Game = env.import("hack/game.lua")
local Input = env.import("client/input.lua")

local function fixture()
  local room = { Name = "F_Combat01", H2TStageEmptyRoom = true, ActiveEncounters = {} }
  local hero = { ObjectId = 1, Health = 23, MaxHealth = 40, TraitDictionary = {},
    Traits = { { Name = "PoseidonWeaponBoon", Rarity = "Rare" } } }
  local guest = { ObjectId = 2, Health = 17, MaxHealth = 35 }
  local run, load, tasks = { CurrentRoom = room, Hero = hero }, nil, {}
  local map = { OfferedExitDoors = {}, RoomRequiredObjects = {} }
  local stock = setmetatable({
    CurrentRun = run, MapState = map, ActiveScreens = {}, FrameState = {},
    ConfigOptionCache = { DamageTakenMultiplier = 1 },
    SessionState = { MapLoads = 1 }, SessionMapState = { DeferredObstacleInitializationFinished = true },
    HubRoomData = { Hub_Main = {} },
    -- heldBoons lists traits offered by a GodLoot pool.
    LootData = { PoseidonUpgrade = { GodLoot = true, PriorityUpgrades = { "PoseidonWeaponBoon" } } },
    IdExists = function() return true end,
    IsAlive = function(args)
      if args.Id == hero.ObjectId then return hero.Health > 0 end
      return args.Id ~= guest.ObjectId or not guest.IsDead
    end,
    IsInputAllowed = function() return true end,
    GetConfigOptionValue = function(args) assert(args.Name == "AllowSaveLoad"); return false end,
    GetName = function() return "_PlayerUnit" end,
    GetLocation = function() return { X = 10, Y = 20 } end,
    OnAnyLoad = function(args) load = args[1] end,
    SetupHeroObject = function() hero.ObjectId = 1 end,
    HasHeroTraitValue = function() end,
    IsEmpty = function(t) return not next(t) end,
    ProcessHealthBuffer = function() return false end,
    DamageHero = function() end,
    SetPlayerInvulnerable = function() end, SetPlayerVulnerable = function() end,
    AddTimerBlock = function() end, RemoveTimerBlock = function() end,
    PlaySound = function() end, RecordUse = function() end,
    DebugPrint = function() end, CannotUseDoorPresentation = function() end,
    RoomData = { BaseRoom = {} },
    thread = function(fn, ...) tasks[#tasks + 1] = coroutine.create(function(...) fn(...) end)
      assert(select("#", ...) == 0)
    end,
  }, { __index = _G })
  stock.CheckLastStand = function(victim)
    if not stock.lastStand then return false end
    victim.Health, stock.lastStand = 15, false
    return true
  end
  stock.KillHero = function(victim)
    stock.ends = (stock.ends or 0) + 1
    victim.IsDead = true
    stock.SessionMapState.HandlingDeath = true
  end
  stock.Kill = function(victim, args)
    stock.lastKill = args
    stock.KillHero(victim, args)
  end
  stock.Heal = function(victim) victim.Health = 25 end
  stock.RunEventsGeneric = function(events, source)
    for _, event in ipairs(events or {}) do stock[event.FunctionName](source) end
  end
  stock.CallFunctionName = function(name, ...) return stock[name](...) end
  stock.UseLoot = function(loot, _, user)
    assert(user == guest and stock.MapState.RoomRequiredObjects[loot.ObjectId] == loot)
    if stock.choice then
      stock.choice.Source = loot
      stock.picker = coroutine.running()
      assert(coroutine.yield() == stock.choice.UpgradeButtons[1].Id)
    end
    stock.MapState.RoomRequiredObjects[loot.ObjectId] = nil
    stock.usedPickup = loot
  end
  stock.LeaveRoom = function(current, door)
    assert(current == run and door.InUse)
    stock.leaves = (stock.leaves or 0) + 1
    room.Leaving, current.CurrentRoom = true, door.Room
  end
  stock.GetDistance = function(args)
    assert(args.Id == guest.ObjectId)
    return args.DestinationId == 99 and 151 or 40
  end
  stock.IsUseable = function() return true end
  installed(stock, "CombatLogic.lua", "Damage", "CalcEasyModeMultiplier")
  installed(stock, "RoomLogic.lua", "AttemptUseDoor", "GetDoorHealAmount")
  installed(stock, "RoomLogic.lua", "HasRoomRequiredObject", "GetRemainingSpawns")

  local session = Session.new("serve")
  assert(Session.join(session, "Primary") == 1 and Session.join(session, "Guest") == 2)
  local authority = Game.new(session)
  local native = {
    h2t_active_submit = function() error("primary input leaked") end,
    h2t_guest_owner = true, h2t_guest_capacity = 4, h2t_guest_submit = function() return true end,
    h2t_guest_connection = function() return true end,
  }
  local state = { actor = guest, id = guest.ObjectId, session = session, room = room, hero = hero,
    seatId = 2, slot = session.slots[2], token = 1, connectionGeneration = 1, publication = 1,
    ready = true, load = 1, native = native }
  native.h2t_guest_actor = function(seat)
    assert(seat == 2)
    return { id = state.id, actor = guest, load = state.load }
  end
  authority.guestInputs = { [2] = state }
  env.rom = { game = stock, data = native }
  env.config = nil
  authority:Install()
  load({ name = room.Name })
  local function pump()
    while #tasks > 0 do
      local task = table.remove(tasks, 1)
      local ok, cause = coroutine.resume(task)
      assert(ok, cause)
    end
  end
  local function enter(nextRoom, callbackFirst)
    stock.SessionState.MapLoads = stock.SessionState.MapLoads + 1
    stock.SessionMapState = { DeferredObstacleInitializationFinished = true }
    hero.ObjectId = nil
    if callbackFirst then load({ name = nextRoom.Name }) end
    stock.SetupHeroObject(nextRoom)
    if not callbackFirst then load({ name = nextRoom.Name }) end
  end
  local function damage(args)
    args = args or {}
    args.PureDamage, args.DamageAmount = true, 99
    stock.Damage(hero, args)
  end
  return authority, stock, session, state, hero, guest, room, pump, enter, damage
end

for _, callbackFirst in ipairs({ true, false }) do
  local game, stock, session, state, hero, guest, room, pump, enter, damage = fixture()
  stock.lastStand = true
  damage()
  assert(hero.Health == 15 and not hero.IsDead and not game.primaryDown and not stock.ends)
  damage()
  assert(hero.Health == 0 and not hero.IsDead and not stock.ends)
  stock.Heal(hero)
  damage()
  local primary = game:ReadHeroes()[1]
  assert(primary.hp == 0 and primary.maxHp == 40 and not primary.alive)
  assert(game:NightStatus().phase == "active" and game:GuestCombatRun(room) == stock.CurrentRun)
  assert(not game:PrimaryAlive(room, hero) and game:BodyReport():find("primary=down", 1, true))
  assert(not game:PushInput(1, Input.frame(1, 1, { moveX = 1 }, 1)))

  session.slots[2].connected = false
  game:Step(0, 1)
  pump()
  assert(not stock.ends and hero.Health == 0, "the living offline body remains in the night")
  assert(not game:UseWhilePrimaryDown(2, 3))
  assert(Session.join(session, "Guest") == 2)
  state.connectionGeneration, state.token, state.ready = 2, 2, true
  enter(room, callbackFirst)
  state.load = stock.SessionState.MapLoads
  assert(hero.Health == 0 and game:NightStatus().phase == "active", "same-room rebind healed")

  local nextRoom = { Name = "F_Combat02" }
  local door = { ObjectId = 3, Name = "ErebusExitDoor", ReadyToUse = true,
    Room = nextRoom, OnUseEvents = { { FunctionName = "AttemptUseDoor" } } }
  stock.MapState.OfferedExitDoors[3] = door
  stock.MapState.OfferedExitDoors[99] = setmetatable({ ObjectId = 99 }, { __index = door })
  local loot = { ObjectId = 4, Name = "PoseidonUpgrade", OnUsedFunctionName = "UseLoot" }
  stock.MapState.RoomRequiredObjects[4] = loot
  assert(not game:UseWhilePrimaryDown(2, 3), "stock required pickup was skipped")
  assert(game:PushInput(2, Input.frame(2, 2, { buttons = 16 }, 1)))
  pump()
  assert(stock.usedPickup == loot and not stock.leaves)
  assert(game:PushInput(2, Input.frame(3, 2, {}, 2)))
  assert(not game:UseWhilePrimaryDown(2, 99), "distant exit was usable")
  door.HealthCost = 1
  assert(not game:UseWhilePrimaryDown(2, 3), "stock health cost was skipped")
  door.HealthCost = nil
  assert(game:PushInput(2, Input.frame(4, 2, { buttons = 16 }, 3)))
  assert(not game:UseWhilePrimaryDown(2, 3), "simultaneous dispatch was permitted")
  pump()
  assert(stock.leaves == 1 and hero.Health == 0 and game:NightStatus().phase == "transition")
  enter(nextRoom, callbackFirst)
  primary = game:ReadHeroes()[1]
  assert(primary.hp == 1 and primary.maxHp == 40 and primary.alive and #primary.heldBoons == 1)
  assert(not game.primaryDown and game:NightStatus().generation == 1 and guest.Health == 17)
  hero.Health = 12
  stock.SetupHeroObject(nextRoom)
  game:OnMap(nextRoom.Name)
  assert(hero.Health == 12, "duplicate setup reapplied revival")
end

do
  local game, stock, session, _, hero, guest, _, pump, _, damage = fixture()
  damage()
  guest.Health, guest.IsDead = 0, true
  game:Step(0, 1)
  game:Step(0, 2)
  pump()
  assert(stock.ends == 1 and stock.lastKill.Killed and hero.IsDead and game:NightStatus().phase == "retired")
  session.slots[2].connected = false
  game:Step(0, 3)
  pump()
  assert(stock.ends == 1)
end

do
  local game, stock, session, _, hero, _, _, _, _, damage = fixture()
  assert(not game:StagePrimaryDown(), "fixture API trusted ambient authority")
  env.config = { stageName = "RoomBoundary", stageBoundary = "HandoffPrimaryDown",
    stageMap = "F_Combat01", stagePlayerSeats = {} }
  assert(game:StagePrimaryDown() and not game:StagePrimaryDown())
  stock.KillHero(hero, {}) -- Direct story path while the team is continuing.
  assert(stock.ends == 1 and not game.primaryDown and game:NightStatus().phase == "retired")

  game, stock, session, _, hero, _, _, _, _, damage = fixture()
  Session.drop(session, 2)
  damage()
  assert(stock.ends == 1 and not game.primaryDown, "solo lethal diverged from stock")

  game, stock, session, _, hero, _, _, _, _, damage = fixture()
  damage()
  assert(game.primaryDown, "regular lethal should allow team continuation")
  damage({ IgnoreLastStand = true })
  assert(stock.ends == 1 and not game.primaryDown, "forced damage diverged from stock")
end

do
  local game, stock, session, state, _, _, _, pump, _, damage = fixture()
  damage()
  local loot = { ObjectId = 4, Name = "PoseidonUpgrade", OnUsedFunctionName = "UseLoot" }
  stock.MapState.RoomRequiredObjects[4] = loot
  local thread = stock.thread
  stock.thread = function() error("fixture scheduling error") end
  assert(not game:UseWhilePrimaryDown(2, 4))
  stock.thread = thread
  local handler = stock.UseLoot
  stock.UseLoot = function() error("fixture handler error") end
  assert(game:UseWhilePrimaryDown(2, 4))
  local ok, err = pcall(pump)
  assert(not ok and err:find("fixture handler error", 1, true))
  stock.UseLoot = handler
  assert(game:UseWhilePrimaryDown(2, 4))
  Session.release(session, 2)
  assert(Session.join(session, "Guest") == 2)
  state.connectionGeneration = 2
  pump()
  assert(not stock.usedPickup, "queued use survived a connection change")

  stock.choice = { Name = "BoonMenu", KeepOpen = true, UpgradeButtons = {
    { Id = 50, OnPressedFunctionName = "HandleUpgradeChoiceSelection" },
  } }
  stock.ScreenAnchors = { ChoiceScreen = stock.choice }
  stock.GetTopScreen = function() return stock.choice end
  stock.HasWaitUntil = function(event) return event == "ScreenInputBoonMenu" and stock.picker ~= nil end
  stock.GetUseTargetId = function() return 50 end
  stock.CancelNotify = function() end
  stock.NotifyResultsTable = {}
  stock.notifyExistingWaiters = function(event)
    local ok, cause = coroutine.resume(stock.picker, stock.NotifyResultsTable[event])
    assert(ok, cause)
  end
  assert(game:UseWhilePrimaryDown(2, 4))
  pump()
  assert(not stock.usedPickup and game.primaryDown.usePending == loot)
  assert(game:PushInput(2, Input.frame(1, 2, { buttons = 16 }, 1)))
  assert(stock.usedPickup == loot and not game.primaryDown.usePending)
end

do
  local game, stock, _, _, hero, guest, _, pump = fixture()
  env.config = { stageKillPlayer = true, stagePlayerSeats = { Primary = 1, Guest = 2 } }
  stock.ConfigOptionCache.DamageMultiplier = 1
  stock.DamageEnemy = function(target, args)
    assert(target == guest)
    target.Health = math.max(0, target.Health - args.DamageAmount)
  end
  local originalKillHero = stock.KillHero
  stock.KillHero = function(target, args)
    if target == guest then target.IsDead = true
    else originalKillHero(target, args) end
  end
  local Defeat = assert(loadfile("tools/stages/player-defeat.lua", "t", env))()
  local function defeat(request, seat, actor)
    assert(Defeat.submit(game, { "env", "kill-player", ("%032x"):format(request), "1", tostring(seat), tostring(actor) }))
    pump()
  end
  defeat(1, 1, hero.ObjectId)
  assert(hero.Health == 0 and not hero.IsDead and game.primaryDown and not stock.ends)
  assert(guest.Health == 17 and game:PushInput(2, Input.frame(1, 2, { moveX = 1 }, 1)))
  defeat(2, 2, guest.ObjectId)
  assert(guest.IsDead and not stock.ends)
  game:Step(0, 1)
  pump()
  assert(stock.ends == 1 and hero.IsDead and game:NightStatus().phase == "retired")
end

do
  local down = env.import("hack/primary_down.lua")
  local observer = down.heroSetup
  down.heroSetup = nil
  local ok, err = pcall(assert(loadfile("src/hack/game.lua", "t", env)))
  assert(not ok and err:find("hack/primary_down.lua is missing heroSetup", 1, true))
  down.heroSetup = observer
  local hook = Game.ObservePrimaryDown
  Game.ObservePrimaryDown = nil
  ok, err = pcall(assert(loadfile("src/ready.lua", "t", env)))
  assert(not ok and err:find("hack/game.lua is missing ObservePrimaryDown", 1, true))
  Game.ObservePrimaryDown = hook
end

print("primary down: stock Death Defiance and exit dispatch, both load orders, and one wipe passed")
