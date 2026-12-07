-- Down seats and the end of a night (hack/down.lua; D026, D061-3, D080), one
-- rule for every seat. Independent cases through the normal authority hooks
-- on the installed retail combat, door and flag Lua (Damage, CheckLastStand
-- through the fixture port, AttemptUseDoor, SetPlayerInvulnerable/Phasing);
-- native actors, scheduling and presentation are fixture ports. Seat 1 holds
-- the retail player unit, seat 2 a native guest unit.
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
local Messages = env.import("protocol/messages.lua")
local Down = env.import("hack/down.lua")
local SeatContext = env.import("hack/seat_context.lua")
local FLAG = Down.FLAG

local function fixture()
  local room = { Name = "F_Combat01", H2TStageEmptyRoom = true, ActiveEncounters = {}, Kills = {} }
  local function flags(unit)
    unit.InvulnerableFlags, unit.UntargetableFlags, unit.PhasingFlags = {}, {}, {}
    return unit
  end
  local hero = flags({ ObjectId = 1, Name = "PlayerUnit", Health = 23, MaxHealth = 40, TraitDictionary = {},
    Traits = { { Name = "PoseidonWeaponBoon", Rarity = "Rare" } } })
  local guest = flags({ ObjectId = 2, Name = "PlayerUnit", Health = 17, MaxHealth = 35, Traits = { { Name = "ZeusWeaponBoon" } } })
  local run, load, tasks = { CurrentRoom = room, Hero = hero }, nil, {}
  local map = { OfferedExitDoors = {}, RoomRequiredObjects = {} }
  local engine = { invulnerable = {}, untargetable = {}, collide = {}, stops = {} }
  local stock = setmetatable({
    CurrentRun = run, MapState = map, ActiveScreens = {}, FrameState = {},
    ConfigOptionCache = { DamageTakenMultiplier = 1 },
    SessionState = { MapLoads = 1 }, SessionMapState = { DeferredObstacleInitializationFinished = true },
    HubRoomData = { Hub_Main = {} },
    LootData = { PoseidonUpgrade = { GodLoot = true, PriorityUpgrades = { "PoseidonWeaponBoon" } } },
    IdExists = function() return true end,
    IsAlive = function(args)
      if args.Id == hero.ObjectId then return not hero.IsDead end
      return args.Id ~= guest.ObjectId or not guest.IsDead
    end,
    IsInputAllowed = function() return true end,
    GetConfigOptionValue = function(args) assert(args.Name == "AllowSaveLoad"); return false end,
    GetName = function() return "_PlayerUnit" end,
    GetLocation = function() return { X = 10, Y = 20 } end,
    OnAnyLoad = function(args) load = args[1] end,
    -- Retail SetupHeroObject binds the new room's unit and clears the per-room flags.
    SetupHeroObject = function() hero.ObjectId = 1; flags(hero) end,
    HasHeroTraitValue = function() end,
    IsEmpty = function(t) return not next(t) end,
    ProcessHealthBuffer = function() return false end,
    DamageHero = function() end,
    SetInvulnerable = function(args) engine.invulnerable[args.Id] = true end,
    SetVulnerable = function(args) engine.invulnerable[args.Id] = nil end,
    SetUntargetable = function(args) engine.untargetable[args.Id] = true end,
    SetTargetable = function(args) engine.untargetable[args.Id] = nil end,
    SetUnitProperty = function(args)
      assert(args.Property == "CollideWithUnits")
      engine.collide[args.DestinationId] = args.Value
    end,
    Stop = function(args) engine.stops[args.Id] = (engine.stops[args.Id] or 0) + 1 end,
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
  -- Retail KillHero: the night ends with CurrentRun.Hero as its hero.
  stock.KillHero = function(victim)
    assert(victim == stock.CurrentRun.Hero, "KillHero of a hero that is not CurrentRun.Hero")
    stock.ends = (stock.ends or 0) + 1
    stock.protagonist = stock.CurrentRun.Hero
    victim.IsDead = true
    stock.SessionMapState.HandlingDeath = true
  end
  -- Retail Kill (CombatLogic.lua:3831): the hero (victim == CurrentRun.Hero)
  -- goes to KillHero; any other unit dies as an enemy and is destroyed.
  stock.Kill = function(victim, args)
    stock.lastKill = args
    if victim == stock.CurrentRun.Hero then return stock.KillHero(victim, args) end
    victim.IsDead = true
    stock.destroyed = victim
  end
  stock.Heal = function(victim) victim.Health = 25 end
  stock.RunEventsGeneric = function(events, source)
    for _, event in ipairs(events or {}) do stock[event.FunctionName](source) end
  end
  stock.CallFunctionName = function(name, ...) return stock[name](...) end
  stock.LeaveRoom = function(current, door)
    assert(current == run and door.InUse)
    stock.leaves = (stock.leaves or 0) + 1
    room.Leaving, current.CurrentRoom = true, door.Room
  end
  stock.GetDistance = function() return 40 end
  stock.IsUseable = function() return true end
  installed(stock, "CombatLogic.lua", "Damage", "CalcEasyModeMultiplier")
  installed(stock, "CombatLogic.lua", "SetPlayerInvulnerable", "OnlySourceOfInvulnerability")
  installed(stock, "CombatLogic.lua", "SetPlayerPhasing", "AddPlayerImmuneToForce")
  installed(stock, "RoomLogic.lua", "AttemptUseDoor", "GetDoorHealAmount")
  installed(stock, "RoomLogic.lua", "HasRoomRequiredObject", "GetRemainingSpawns")

  local session = Session.new("serve")
  assert(Session.join(session, "Primary") == 1 and Session.join(session, "Guest") == 2)
  local authority = Game.new(session)
  local native = {
    h2t_guest_owner = function() return { id = guest.ObjectId, epoch = 1, publication = 1, padLess = true, status = "ready" } end,
    h2t_guest_capacity = function() return 4 end,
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
  local t = { game = authority, stock = stock, session = session, state = state, hero = hero, guest = guest,
    room = room, engine = engine }
  function t.pump()
    while #tasks > 0 do
      local task = table.remove(tasks, 1)
      local ok, cause = coroutine.resume(task)
      assert(ok, cause)
    end
  end
  function t.step()
    authority:Step(0, 1)
    t.pump()
  end
  function t.enter(nextRoom, callbackFirst)
    stock.SessionState.MapLoads = stock.SessionState.MapLoads + 1
    stock.SessionMapState = { DeferredObstacleInitializationFinished = true }
    hero.ObjectId = nil
    if callbackFirst then load({ name = nextRoom.Name }) end
    stock.SetupHeroObject(nextRoom)
    if not callbackFirst then load({ name = nextRoom.Name }) end
  end
  -- The team leaves through the room's exit (D039: the stock door use).
  function t.leave(name)
    local nextRoom = { Name = name, Kills = {} }
    local door = { ObjectId = 3, Name = "ErebusExitDoor", ReadyToUse = true,
      Room = nextRoom, OnUseEvents = { { FunctionName = "AttemptUseDoor" } } }
    stock.MapState.OfferedExitDoors[3] = door
    door.InUse = true
    stock.LeaveRoom(stock.CurrentRun, door)
    return nextRoom
  end
  -- A seat's guest unit bound in the new room (the native spawn and attach).
  function t.rebindGuest(nextRoom)
    state.room, state.load, state.hero = nextRoom, stock.SessionState.MapLoads, hero
    flags(guest) -- the seat's room setup (P2) clears the per-room flags
  end
  -- Retail Damage in the victim's context: the seat context's Damage scope
  -- (hack/seat_context.lua, mode on) for whichever seat is hit.
  function t.damage(unit, args)
    args = args or {}
    args.PureDamage, args.DamageAmount = true, 99
    SeatContext.scoped(authority:SeatContext(), stock.CurrentRun, unit, stock.Damage, unit, args)
  end
  function t.inert(unit)
    return unit.InvulnerableFlags[FLAG] == true and unit.UntargetableFlags[FLAG] == true
      and unit.PhasingFlags[FLAG] == true and engine.invulnerable[unit.ObjectId] == true
      and engine.untargetable[unit.ObjectId] == true and engine.collide[unit.ObjectId] == false
  end
  function t.clean(unit)
    return unit.InvulnerableFlags[FLAG] == nil and unit.UntargetableFlags[FLAG] == nil
      and unit.PhasingFlags[FLAG] == nil
  end
  return t
end

local function has(line, text) return line:find(text, 1, true) ~= nil end

-- 1. The retail player unit's seat goes down while seat 2 stands; the team
-- leaves; it comes back with 1 HP (both load orders).
for _, callbackFirst in ipairs({ true, false }) do
  local t = fixture()
  local game, stock, hero, guest = t.game, t.stock, t.hero, t.guest
  stock.lastStand = true
  t.damage(hero)
  assert(hero.Health == 15 and not hero.IsDead and not game:SeatIsDown(1) and not stock.ends, "Death Defiance first")
  t.damage(hero)
  assert(hero.Health == 0 and not hero.IsDead and not stock.ends and game:SeatIsDown(1), "seat 1 down")
  assert(t.inert(hero) and t.clean(guest), "seat 1's unit inert, seat 2's not")
  stock.Heal(hero)
  t.damage(hero)
  assert(hero.Health == 0, "a down hero is held at 0")
  local primary = game:ReadHeroes()[1]
  assert(primary.hp == 0 and primary.maxHp == 40 and not primary.alive)
  assert(not game:HeroStands(t.room, hero) and has(game:BodyReport(), " down stock"))
  assert(has(game:DownLine(), "seats=1:down,2:standing") and has(game:DownLine(), "inert=1:down"), game:DownLine())
  -- hostdown=transfer: the representative skips the down seat (seat 2's
  -- fixture hero is not retail-ready, so no seat qualifies here).
  game:RefreshSeatContext()
  assert(game:RepresentativeSeat() ~= 1, "representative while seat 1 is down")
  assert(not game:RouteBoundary(1, Messages.ePose(Messages.env(1, 1, 1, 1, 1, 0),
    { x = 10, y = 20, z = 0, vx = 100, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 })), "a down seat takes no boundary")
  t.step()
  assert(not stock.ends and hero.Health == 0, "seat 2 stands: the night goes on")

  -- A reload of the same room keeps it down.
  t.enter(t.room, callbackFirst)
  t.step()
  assert(hero.Health == 0 and game:SeatIsDown(1) and t.inert(hero), "same-room reload keeps the seat down")

  local nextRoom = t.leave("F_Combat02")
  assert(stock.leaves == 1 and hero.Health == 0 and game:NightStatus().phase == "transition")
  t.enter(nextRoom, callbackFirst)
  primary = game:ReadHeroes()[1]
  assert(primary.hp == 1 and primary.maxHp == 40 and primary.alive and #primary.heldBoons == 1, "D026: 1 HP, boons kept")
  assert(not game:SeatIsDown(1) and game:NightStatus().generation == 1 and guest.Health == 17)
  t.step()
  assert(t.clean(hero) and has(game:DownLine(), "revived=1 lastRevived=1"), game:DownLine())
  hero.Health = 12
  stock.SetupHeroObject(nextRoom)
  game:OnMap(nextRoom.Name)
  assert(hero.Health == 12, "duplicate setup reapplied revival")
end

-- 2. Seat 2 (a guest unit) goes down the same way: held, not killed and
-- destroyed (lead A-Q7), and back with 1 HP in the next room.
do
  local t = fixture()
  local game, stock, hero, guest = t.game, t.stock, t.hero, t.guest
  t.damage(guest)
  assert(guest.Health == 0 and not guest.IsDead and not stock.destroyed and not stock.ends, "seat 2 down, unit kept")
  assert(game:SeatIsDown(2) and not game:SeatIsDown(1) and hero.Health == 23)
  assert(t.inert(guest) and t.clean(hero))
  local heroes = game:ReadHeroes()
  assert(heroes[2].playerId == 2 and heroes[2].hp == 0 and not heroes[2].alive, "clients draw it down")
  assert(not game:RouteBoundary(2, Messages.ePose(Messages.env(2, 1, 1, 1, 1, 0),
    { x = 10, y = 20, z = 0, vx = 100, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 })), "a down guest seat takes no boundary")
  t.step()
  assert(not stock.ends and guest.Health == 0)
  local nextRoom = t.leave("F_Combat02")
  t.enter(nextRoom, true)
  t.rebindGuest(nextRoom)
  t.step()
  assert(guest.Health == 1 and guest.MaxHealth == 35 and #guest.Traits == 1 and not game:SeatIsDown(2), "D026 for seat 2")
  assert(t.clean(guest))
end

-- 3. Every online seat down: retail Kill in the last down seat's context
-- (D061-3), whichever seat that is.
for _, last in ipairs({ 2, 1 }) do
  local t = fixture()
  local game, stock = t.game, t.stock
  local unit = { t.hero, t.guest }
  local first = 3 - last
  -- D085: the night's end runs as that seat's event (hack/dialogue.lua RunSeatEvent).
  local eventSeat, runSeatEvent = nil, game.RunSeatEvent
  assert(type(runSeatEvent) == "function", "the game has dialog's RunSeatEvent")
  game.RunSeatEvent = function(self, seat, ...) eventSeat = seat; return runSeatEvent(self, seat, ...) end
  t.damage(unit[first])
  assert(game:SeatIsDown(first) and not stock.ends)
  t.damage(unit[last])
  t.pump()
  assert(stock.ends == 1 and stock.protagonist == unit[last], "the last down seat is the night's hero")
  assert(eventSeat == last, "the night's end is the last down seat's event: " .. tostring(eventSeat))
  assert(not stock.destroyed and stock.lastKill.Killed)
  assert(has(game:DownLine(), "ended=" .. last .. ":all-down killHero=1 killHeroAs=" .. last), game:DownLine())
  assert(not game:SeatIsDown(1) and not game:SeatIsDown(2), "the night's end clears every down record")
  assert(stock.CurrentRun.Hero == t.hero, "rest value after the scope")
  t.step()
  assert(stock.ends == 1)
end

-- 4. D084: a disconnect never ends the night. Seat 1 down, seat 2 goes
-- offline: the night is held (seat 2 inert, waiting); seat 2 back: the night
-- goes on; seat 2's lethal hit then ends it as seat 2.
do
  local t = fixture()
  local game, stock, session = t.game, t.stock, t.session
  t.damage(t.hero)
  t.step()
  assert(not stock.ends)
  Session.release(session, 2)
  for _ = 1, 3 do t.step() end
  assert(not stock.ends and game:SeatIsDown(1) and not game:SeatIsDown(2) and t.inert(t.guest), "held: " .. game:DownLine())
  assert(has(game:DownLine(), "seats=1:down,2:offline") and has(game:DownLine(), "ended=none"), game:DownLine())
  assert(Session.join(session, "Guest") == 2)
  t.step()
  assert(not stock.ends and t.clean(t.guest) and has(game:DownLine(), "seats=1:down,2:standing"), "back: " .. game:DownLine())
  t.damage(t.guest)
  t.pump()
  assert(stock.ends == 1 and stock.protagonist == t.guest and has(game:DownLine(), "ended=2:all-down"), game:DownLine())
end

-- 5. Offline is not down: the unit is inert in place (no damage, not
-- targeted, not blocking), never revived, and restored when the player is back.
do
  local t = fixture()
  local game, stock, session, guest = t.game, t.stock, t.session, t.guest
  Session.release(session, 2)
  t.step()
  assert(t.inert(guest) and not game:SeatIsDown(2) and guest.Health == 17, "offline seat 2 inert, not down")
  assert(has(game:DownLine(), "seats=1:standing,2:offline") and has(game:DownLine(), "inert=2:offline"), game:DownLine())
  t.damage(guest)
  assert(guest.Health == 17 and not stock.ends and not game:SeatIsDown(2), "an offline seat takes no damage")
  local candidates = game:AggroCandidates()
  assert(#candidates == 1 and candidates[1] == 1, "enemies target online standing seats only")
  -- A room change: the offline seat's unit in the new room is inert again.
  local nextRoom = t.leave("F_Combat02")
  t.enter(nextRoom, true)
  t.rebindGuest(nextRoom)
  t.step()
  assert(t.inert(guest) and guest.Health == 17, "offline seat inert in the next room, not revived")
  assert(Session.join(session, "Guest") == 2)
  t.step()
  assert(t.clean(guest) and guest.Health == 17 and not game:SeatIsDown(2), "back online: restored in place")
  assert(has(game:DownLine(), "inert=none"), game:DownLine())
  -- Seat 1 alone online and lethal while seat 2 is offline (not down): seat 1
  -- goes down, the night is held for seat 2 (D084).
  Session.release(session, 2)
  t.step()
  t.damage(t.hero)
  t.pump()
  t.step()
  assert(not stock.ends and game:SeatIsDown(1), "offline seat 2 keeps the night: " .. game:DownLine())
end

-- 6. Forced damage and retail story kills keep retail's death, for every seat.
do
  local t = fixture()
  t.damage(t.guest, { IgnoreLastStand = true })
  t.pump()
  assert(t.stock.ends == 1 and t.stock.protagonist == t.guest and has(t.game:DownLine(), "ended=2:forced"),
    "forced lethal on seat 2: retail death with seat 2 as its hero")

  t = fixture()
  t.damage(t.hero)
  assert(t.game:SeatIsDown(1))
  t.stock.KillHero(t.hero, {}) -- direct story path while the team is continuing
  assert(t.stock.ends == 1 and not t.game:SeatIsDown(1) and t.game:NightStatus().phase == "retired")

  t = fixture()
  Session.drop(t.session, 2)
  t.damage(t.hero)
  t.pump()
  assert(t.stock.ends == 1 and not t.game:SeatIsDown(1), "solo lethal is retail")
end

do
  local observer = Down.heroSetup
  Down.heroSetup = nil
  local ok, err = pcall(assert(loadfile("src/hack/game.lua", "t", env)))
  assert(not ok and err:find("hack/down.lua is missing heroSetup", 1, true))
  Down.heroSetup = observer
end

print("seat down: both seats down and back (D026), last down seat ends the night (D061-3), offline is not down and never ends the night (D080, D084), retail forced and story deaths")
