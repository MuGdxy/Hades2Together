local function tmpname() -- Windows tmpname() yields an unwritable "\name" in the drive root.
  local name = os.tmpname()
  if name:match("^[\\/][^\\/]*$") then name = (os.getenv("TEMP") or os.getenv("TMP") or ".") .. name end
  return name
end
local environment = setmetatable({}, { __index = _G })
local modules = {}

function environment.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile("src/" .. path, "t", environment))()
  end
  return modules[path]
end

local function unit(id, hp, maxHp)
  return { ObjectId = id, Health = hp, MaxHealth = maxHp }
end

local hero = unit(40000, 30, 40)
local brawler = unit(12, 6, 255)
local guard = unit(21, 60, 60)
local team = { 21, 12, 21, 40000, 30, 31, 32, 33, 34, 35, 36, 37 }
local names = { [40000] = "_PlayerUnit", [12] = "Brawler", [21] = "Guard", [500] = "NPC_Nemesis_01",
  [31] = "RemovedGuard", [32] = "Guard", [33] = "Guard", [34] = "Guard", [36] = "Guard", [37] = "Guard" }
local alive = { [40000] = true, [12] = true, [21] = true, [31] = false,
  [32] = true, [33] = true, [34] = true, [35] = true, [36] = true, [37] = true }
local game = {
  CurrentRun = { CurrentRoom = { Name = "F_Combat01" }, Hero = hero },
  ActiveEnemies = {
    [21] = guard, [12] = brawler, [40000] = hero,
    [30] = unit(30, 0, 0), -- Props can be registered by stock SetupUnit.
    [31] = unit(31, 60, 60), -- The engine has stopped reporting it alive.
    [32] = { ObjectId = 32, Health = 0, MaxHealth = 60, IsDead = true },
    [33] = unit(999, 60, 60), -- Stale table under a different engine ID.
    [34] = unit(34, math.huge, 60),
    [35] = unit(35, 60, 60), -- Location can default even if the ID no longer exists.
    [36] = unit(36, 60, 60), -- Invalid position.
    [37] = unit(37, -1, 60),
    [99] = unit(99, 15, 15), -- Tracked but outside EnemyTeam.
    -- A room NPC (D075): outside EnemyTeam, no health, stock UseNPC.
    [500] = { ObjectId = 500, OnUsedFunctionName = "UseNPC", Name = "NPC_Nemesis_01" },
  },
  GetIds = function(args)
    assert(args.Name == "EnemyTeam")
    return team
  end,
  GetName = function(args) return names[args.Id] end,
  IsAlive = function(args) return alive[args.Id] end,
  GetLocation = function(args)
    return { X = args.Id == 36 and math.huge or args.Id + 0.5, Y = -2 }
  end,
  GetAngle = function(args)
    return args.Id == 21 and math.huge or 0
  end,
}
environment.rom = { game = game }
local capture = environment.import("hack/game.lua").new({ slots = { [2] = environment.import("protocol/session.lua").newSlot("Guest") } })
local Codec = environment.import("protocol/codec.lua")
local Messages = environment.import("protocol/messages.lua")

local first = capture:ReadActors()
assert(#first.heroes == 1 and #first.enemies == 2)
assert(first.heroes[1].id == 40000 and first.heroes[1].hp == 30 and first.heroes[1].maxHp == 40)
assert(first.heroes[1].facing == 0 and first.heroes[1].alive)
assert(first.enemies[1].id == 12 and first.enemies[1].kind == "Brawler")
assert(first.enemies[1].x == 12.5 and first.enemies[1].y == -2 and first.enemies[1].hp == 6)
assert(first.enemies[2].id == 21 and first.enemies[2].facing == nil)
assert(first.enemies[1].action == nil and first.enemies[1].phase == nil and first.enemies[1].actionInstance == nil)
-- D075: the room's NPC is read apart (the puppet a guest's private dialogue speaks through).
assert(#first.npcs == 1 and first.npcs[1].id == 500 and first.npcs[1].kind == "NPC_Nemesis_01" and first.npcs[1].alive)
assert(first.npcs[1].hp == nil and first.npcs[1].x == 500.5)
-- An unbound guest seat hero: a boon granted to seat 1 never reaches it.
local guest = unit(1000002, 24, 30)

-- Drive the normal Game API over a modeled published owner; the native callback
-- replay separately exercises the original reader boundary and receipt latch.
do
  local Session = environment.import("protocol/session.lua")
  local session = Session.new("serve")
  Session.join(session, "host")
  Session.join(session, "guest")
  local controller = environment.import("hack/game.lua").new(session)
  local calls, actor, clear, lastSeq = {}, nil, false, 0
  game.SessionState = { MapLoads = 7 }
  game.GetConfigOptionValue = function() return false end
  local engineInput = true -- the engine's IsInputAllowed (false: a retail input block, e.g. a boss intro)
  game.IsInputAllowed = function() return engineInput end
  game.HeroData = { DefaultWeapon = "WeaponStaffSwing" }
  game.WeaponSets = {
    HeroPrimaryWeapons = { "WeaponStaffSwing" },
    HeroWeaponSets = { WeaponStaffSwing = {
      "WeaponStaffSwing2", "WeaponStaffSwing3", "WeaponStaffSwing5", "WeaponStaffBall", "WeaponStaffDash" } },
  }
  game.WeaponData = { WeaponStaffSwing = { SecondaryWeapon = "WeaponStaffBall" } }
  -- Retail CreateNewHero(prevRun, args): no weapon argument = the default weapon (and its secondary).
  game.CreateNewHero = function(_, args)
    return { Weapons={ [args and args.WeaponName or game.HeroData.DefaultWeapon]=true } }
  end
  game.AttachLua = function(args) assert(args.Id == 900) actor = args.Table end
  environment.rom.data = {
    h2t_guest_capacity = function() return 4 end,
    h2t_active_submit = function() error("unexpected primary sample") end,
    h2t_guest_owner = function(id, load, _, retain, _, seat)
      assert(id == hero.ObjectId and load == 7 and retain and seat == 2)
      return { id = 900, epoch = load, publication = 12, inputBound = true, sequence = lastSeq }
    end,
    h2t_guest_actor = function(seat) assert(seat == 2) return { id = 900, load = 7, empty = actor == nil, actor = actor } end,
    h2t_guest_connection = function(load, pub, token, online, seat)
      assert(load == 7 and pub == 12 and seat == 2)
      calls[#calls+1] = (online and "+" or "-") .. token
      clear = false
      return true
    end,
    h2t_guest_clear = function(_, _, seat) assert(seat == 2) return clear end,
    h2t_guest_submit = function(load, pub, token, seq, _, _, _, _, _, seat)
      assert(load == 7 and pub == 12 and token == session.slots[2].connectionGeneration and seat == 2)
      lastSeq = seq
      return true
    end,
  }
  local Guest = environment.import("hack/guest_input.lua")
  local equips, capacity = {}, false
  environment.rom.data.h2t_guest_equip_weapon = function(seat, load, publication, id, equipList)
    local unit = assert(controller:BoundGuestUnit(seat))
    assert(unit.ObjectId == id and load == game.SessionState.MapLoads and publication == controller.guestInputs[seat].publication)
    assert(type(equipList) == "table" and #equipList >= 1)
    if not capacity then return "insufficient stock gun capacity" end
    assert(not equips[seat .. "/" .. publication], "equipped the same publication twice")
    equips[seat .. "/" .. publication] = unit
    return "equipped"
  end
  local function update() Guest.update(controller, environment.rom.data) end
  local function send() return controller:SubmitInput(1, 2, { moveX = 0.5 }) end
  update()
  assert(not send())
  clear = true
  update()
  assert(send())
  local accepted, detail = controller:SubmitInput(1, 2, { buttons=2 })
  assert(not accepted and detail:find("insufficient stock gun capacity", 1, true))
  assert(controller:SubmitInput(1, 2, { buttons=0 }))
  capacity = true
  assert(controller:SubmitInput(1, 2, { buttons=2 }) and equips["2/12"] == actor)
  Session.release(session, 2)
  controller:Step(0, 1)
  update()
  assert(controller:BindHero(2) == 900 and controller.guestInputs[2].sequence == nil and not send())
  Session.join(session, "guest")
  assert(not send())
  clear = true
  update()
  assert(send())
  Session.release(session, 2)
  Session.join(session, "guest")
  assert(not send())
  clear = true
  update()
  hero.IsDead = true
  local hostDisconnects = 0
  controller.hostInput = { slot=session.slots[1], room=game.CurrentRun.CurrentRoom,
    hero=hero, id=hero.ObjectId, load=7, bound=true, connectionGeneration=1, lastToken=1, token=1,
    native={ h2t_active_disconnect=function() hostDisconnects=hostDisconnects+1 return true end } }
  controller:Step(0, 2)
  assert(hostDisconnects == 1 and controller.hostInput.phase == "stock unit unavailable"
    and controller.hostInput.bound and not controller.hostInput.failure)
  assert(send() and controller:BindHero(2) == 900)
  hero.IsDead = nil
  assert(table.concat(calls, ",") == "+1,-1,+2,-2,+3")

  -- A normal LeaveRoom changes CurrentRoom before OnPreThingCreation increments
  -- MapLoads. The engine can issue the same numeric ObjectId in the next World.
  local native = environment.rom.data
  local slot = session.slots[2]
  Session.release(session, 2)
  Guest.check(controller)
  local generation, oldRoom, oldActor = slot.connectionGeneration, game.CurrentRun.CurrentRoom, actor
  local oldHost = controller.hostInput
  local closed, reclaimed, published = false, false, false
  oldHost.native.h2t_active_revoke = function(load) assert(load == 7) return closed end
  native.h2t_guest_owner = function(id, load, point, retain)
    if not retain then
      assert(load == 7 and not published)
      return { epoch = reclaimed and 0 or 7, status = reclaimed and "empty" or "retiring" }
    end
    if point ~= 0 then
      assert(reclaimed and load == 8 and point == 77 and controller.hostInput.bound)
      published = true
    end
    if published then return { epoch=8, id=900, publication=13, inputBound=true } end
    return { epoch=0, status="empty" }
  end
  native.h2t_guest_actor = function()
    if not reclaimed then return { load=7, id=900, actor=oldActor } end
    if published then return { load=8, id=900, actor=actor, empty=actor == nil } end
    return {}
  end
  native.h2t_sampler_install = function() assert(closed and game.SessionState.MapLoads == 8) return "ready" end
  native.h2t_sampler_observe = function()
    return { outcome="complete", owner_same=true, stock_same=true, direct_neutral=true, sample_neutral=true, handler_neutral=true }
  end
  native.h2t_sampler_arm = function() error("existing pads should be reused") end
  native.h2t_sampler_resume = function() return true end
  native.h2t_active_bind = function(id, load) assert(id == hero.ObjectId and load == 8) return true end
  native.h2t_active_connect = function() return true end
  native.h2t_active_clear = function() return true end
  native.h2t_active_audit = function() return { valid=true, complete=true, batch=1 } end
  native.h2t_active_revoke = oldHost.native.h2t_active_revoke
  controller.guestResource = true -- registered when the first room owner was created
  controller.GuestSpawnPoint = function() return 77 end
  game.SessionMapState = { DeferredObstacleInitializationFinished=true }
  controller:OnMap(oldRoom.Name)
  oldActor.Health, oldActor.MaxHealth = 21, 30
  names[900], alive[900] = "_PlayerUnit", true
  assert(controller:ReadActors().heroes[2].hp == 21)
  game.CurrentRun.CurrentRoom = { Name=oldRoom.Name }
  assert(not controller:BindHero(2) and not controller:ReadActors().heroes[2])
  controller:UpdateInputOwner()
  assert(oldHost.revokePending and controller.guestInputs[2].reason == "retiring")
  closed = true
  controller:UpdateInputOwner()
  assert(controller.hostInput == oldHost and not oldHost.revokePending)
  game.SessionState.MapLoads = 8
  game.SessionMapState = {}
  controller:OnMap(oldRoom.Name)
  controller:UpdateInputOwner()
  assert(controller.hostInput == oldHost and not published)
  reclaimed, actor = true, nil
  controller:UpdateInputOwner()
  assert(controller.guestInputs[2].betweenRooms == true)
  game.SessionMapState.DeferredObstacleInitializationFinished = true
  -- The engine's input is blocked for the stock seat (a boss intro's
  -- AddInputBlock): the stock pad still binds the room's input and seat 2's
  -- unit is still created (lead, p5use: one seat's spawn never waits on
  -- another seat's input state; its input stays neutral through SeatInputBlock).
  engineInput = false
  controller:UpdateInputOwner()
  controller:UpdateInputOwner()
  engineInput = true
  -- D047 P2: the seat keeps the run's hero table; the next room binds its new
  -- unit (publication 13) to the same table, as retail does for CurrentRun.Hero.
  assert(published and actor == oldActor and controller:BindHero(2) == 900)
  assert(equips["2/12"] == oldActor and equips["2/13"] == actor)
  actor.Health, actor.MaxHealth = 30, 30
  assert(controller:ReadActors().heroes[2].hp == 30)
  assert(controller:BodyReport():find("load=8 publication=13", 1, true))
  assert(session.slots[2] == slot and not Session.slotOnline(slot) and slot.connectionGeneration == generation)
  assert(controller.guestInputs[2].reason == "offline" and not send())
  native.h2t_guest_connection = function(load, pub, token, online)
    assert(load == 8 and pub == 13 and token == generation + 1 and online)
    return true
  end
  native.h2t_guest_submit = function(load, pub, token)
    assert(load == 8 and pub == 13 and token == slot.connectionGeneration)
    return true
  end
  Session.join(session, "guest")
  clear = false
  update()
  assert(not send())
  clear = true
  update()
  assert(send())
  -- The same guest ABI routes a sparse logical ID independently of the other
  -- published guest. The model supplies stock observations, not a game run.
  session.maxPlayers = 5
  assert(Session.join(session, "Fifth", 5) == 5)
  native.h2t_guest_capacity = function() return 4 end
  local fifth
  game.AttachLua = function(args)
    assert(args.Id == 905)
    fifth = args.Table
    fifth.Health, fifth.MaxHealth = 24, 30
  end
  names[905], alive[905] = "_PlayerUnit", true
  native.h2t_guest_actor = function(seat)
    if seat == 5 and not fifth then return { load=8, id=905, empty=true } end
    local body = seat == 5 and fifth or actor
    return { load=8, id=body.ObjectId, actor=body }
  end
  native.h2t_guest_owner = function(_, load, _, retain, _, seat)
    assert(retain and load==8)
    return {id=seat==5 and 905 or 900, epoch=8, publication=seat==5 and 14 or 13, inputBound=true}
  end
  native.h2t_guest_connection = function(_, pub, token, online, seat)
    assert(seat==5 and pub==14 and token==1 and online)
    return true
  end
  native.h2t_guest_clear = function(pub, token, seat) return pub==14 and token==1 and seat==5 end
  local samples = {}
  local masks = {}
  native.h2t_guest_submit = function(load, pub, token, seq, x, _, _, _, buttons, seat)
    assert(load==8 and pub==14 and token==1 and seat==5 and seq==#samples+1)
    samples[seq] = x
    masks[seq] = buttons
    return true
  end
  controller:Step(0.05, 1)
  assert(#samples==0)
  update()
  controller:Step(0.05, 2)
  assert(controller:BindHero(5)==905)
  assert(controller:SubmitInput(2, 5, { moveX=0.5 }) and samples[1]==0.5)
  assert(controller:SubmitInput(3, 5, {}) and samples[2]==0)
  assert(controller:BindHero(2)==900 and controller:ReadActors().heroes[3].id==905)
  assert(equips["5/14"] == fifth and controller:SubmitInput(4, 5, { buttons=2 }) and controller:SubmitInput(5, 5, { buttons=0 }))
  assert(masks[3]==2 and masks[4]==0)
  names[905], alive[905] = nil,nil
  game.CurrentRun.CurrentRoom = oldRoom
  names[900], alive[900] = nil, nil
  environment.rom.data, game.SessionState, game.SessionMapState = nil, nil, nil
end

local encoded = Codec.encode({ heroes = first.heroes, enemies = first.enemies })
local restored = assert(Codec.decode(encoded))
assert(restored.heroes[1].id == 40000 and restored.enemies[2].id == 21)

team[1], team[2] = team[2], team[1]
local reordered = capture:ReadActors()
assert(Codec.encode({ heroes = reordered.heroes, enemies = reordered.enemies }) == encoded)

hero.Health = 0
hero.IsDead = true
game.ActiveEnemies[12] = nil
team = { 21, 12 }
local nextView = capture:ReadActors()
assert(#nextView.enemies == 1 and nextView.enemies[1].id == 21)
assert(nextView.heroes[1].hp == 0 and nextView.heroes[1].alive == false)
assert(first.heroes[1].hp == 30 and first.heroes[1].alive and #first.enemies == 2)

team = {}
assert(#capture:ReadActors().enemies == 0)
names[40000] = nil
assert(#capture:ReadActors().heroes == 0)
game.CurrentRun = nil
local empty = capture:ReadActors()
assert(#empty.heroes == 0 and #empty.enemies == 0)

local combat = { Name = "FIntroFight", Completed = false }
local omitted = { ObjectId = 40, ReadyToUse = true, InUse = true }
local locked = { ObjectId = 42 }
local ready = { ObjectId = 41, ReadyToUse = true, InUse = true, Room = { Name = "F_Combat02" } }
local room = { Name = "F_Combat01", Encounter = combat }
game.CurrentRun = { CurrentRoom = room, Hero = hero }
game.SessionState = { MapLoads = 1 }
game.SessionMapState = {}
game.MapState = {
  OfferedExitDoors = { [42] = locked, [41] = ready, [40] = omitted, [99] = locked },
  RoomRequiredObjects = { [43] = { ObjectId = 43 } },
}
game.IdExists = function(args) return args.Id ~= 40 end
assert(capture:ReadActors().room == nil)
capture:OnMap("F_Combat01")
assert(capture:ReadActors().room == nil)
game.SessionMapState.DeferredObstacleInitializationFinished = true
capture:SyncRoomOffers()
local opened = assert(capture:ReadActors().room)
assert(opened.id == 1 and opened.name == "F_Combat01" and not opened.leaving and not opened.exitsUnlocked)
assert(opened.encounter.id == 1 and not opened.encounter.completed and opened.encounter.name == "FIntroFight")
assert(#opened.exits == 2 and opened.exits[1].id == 41 and opened.exits[2].id == 42)
assert(opened.exits[1].readyToUse and opened.exits[1].inUse and opened.exits[1].destination == "F_Combat02")
assert(not opened.exits[2].readyToUse and not opened.exits[2].inUse and opened.exits[2].destination == nil)
assert(opened.participants == nil and opened.rewards == nil)

combat.Completed = true
room.ExitsUnlocked = true
room.Leaving = true
capture:OnMap("F_Combat01") -- duplicate notification for the same load
local leaving = assert(capture:ReadActors().room)
assert(leaving.id == opened.id and leaving.encounter.id == opened.encounter.id)
assert(leaving.encounter.completed and leaving.leaving and leaving.exitsUnlocked)
assert(not opened.encounter.completed and not opened.leaving)
room.Encounter = { Name = "FIntroFight", Completed = false }
capture:SyncRoomOffers()
assert(capture:ReadActors().room.encounter.id == 2)
room.Encounter.Completed = nil
assert(capture:ReadActors().room.encounter == nil)

-- Stock can assign a new entry to the same map before unloading the old map.
local revisit = { Name = room.Name, Encounter = { Name = combat.Name, Completed = false } }
game.CurrentRun.CurrentRoom = revisit
assert(capture:ReadActors().room == nil)
game.SessionState.MapLoads = 2
game.SessionMapState = {}
game.MapState = { OfferedExitDoors = {} }
capture:OnMap("F_Combat01")
assert(capture:ReadActors().room == nil)
game.SessionMapState.DeferredObstacleInitializationFinished = true
capture:SyncRoomOffers()
local afterLoad = assert(capture:ReadActors().room)
assert(afterLoad.id == 2 and afterLoad.name == room.Name and #afterLoad.exits == 0)
assert(afterLoad.encounter.id == 1 and not afterLoad.encounter.completed)

-- Native can also reload with the same room object. The load still has a new ID.
game.SessionState.MapLoads = 3
assert(capture:ReadActors().room == nil)
game.SessionMapState = { DeferredObstacleInitializationFinished = true }
game.MapState = { OfferedExitDoors = { [42] = locked } }
game.IdExists = nil
capture:OnMap("F_Combat02")
assert(capture:ReadActors().room == nil)
capture:OnMap("F_Combat01")
local unavailableExits = assert(capture:ReadActors().room)
assert(unavailableExits.id == 3 and unavailableExits.exits == nil)

local rewardEncounter = { Name = "HealthRestore" }
local rewardRoom = {
  Name = "F_Reprieve01", Encounter = rewardEncounter, SpawnRewardOnId = 40055,
  OfferedRewards = { [42] = { Type = "Boon", ForceLootName = "ZeusUpgrade" } },
}
local offer = { ObjectId = 2000032, Name = "PoseidonUpgrade" }
game.CurrentRun.CurrentRoom = rewardRoom
game.SessionState.MapLoads = 4
game.SessionMapState = { DeferredObstacleInitializationFinished = true }
game.MapState = { OfferedExitDoors = {}, RewardPointsUsed = {}, RoomRequiredObjects = {} }
game.LootObjects = { [offer.ObjectId] = offer }
local exists, useable, nativeName = true, true, offer.Name
game.IdExists = function(args) assert(args.Id == offer.ObjectId); return exists end
game.IsUseable = function(args) assert(args.Id == offer.ObjectId); return useable end
game.GetName = function(args)
  if args.Id == offer.ObjectId then return nativeName end
  return names[args.Id]
end
capture:OnMap("F_Reprieve01")
assert(capture:ReadActors().room.rewards == nil) -- door preview alone
game.MapState.RewardPointsUsed[40055] = offer.ObjectId
game.MapState.RoomRequiredObjects[offer.ObjectId] = { ObjectId = offer.ObjectId }
assert(capture:ReadActors().room.rewards == nil) -- unrelated identity
game.MapState.RoomRequiredObjects[offer.ObjectId] = offer
offer.SpawnPointId = 40055
assert(capture:ReadActors().room.rewards == nil) -- shop marker
offer.SpawnPointId = nil
nativeName = "DifferentObject"
assert(capture:ReadActors().room.rewards == nil)
nativeName = offer.Name
exists = false
assert(capture:ReadActors().room.rewards == nil)
exists = true
capture:SyncRoomOffers()
local beforeCompletion = capture:ReadActors().room
local spawned = assert(beforeCompletion.rewards[1])
assert(beforeCompletion.encounter == nil and spawned.encounterId == 1 and spawned.id == 1)
assert(spawned.kind == "PoseidonUpgrade" and spawned.objectId == offer.ObjectId)
assert(spawned.claims == nil and beforeCompletion.participants == nil)
rewardEncounter.Completed = true
local afterCompletion = capture:ReadActors().room
assert(afterCompletion.encounter.completed and afterCompletion.encounter.id == spawned.encounterId)
assert(afterCompletion.rewards[1].id == spawned.id)
useable = false
game.CurrentLootData = offer
assert(capture:ReadActors().room.rewards == nil) -- no claim inferred from a pickup
useable = true
assert(capture:ReadActors().room.rewards[1].id == spawned.id)
local replacement = { ObjectId = offer.ObjectId, Name = offer.Name }
game.MapState.RoomRequiredObjects[offer.ObjectId], game.LootObjects[offer.ObjectId] = replacement, replacement
capture:SyncRoomOffers()
assert(capture:ReadActors().room.rewards[1].id == 2) -- reused engine ID, different original object
local consumable = { ObjectId = offer.ObjectId, Name = "MaxHealthDrop" }
game.MapState.RoomRequiredObjects[offer.ObjectId] = consumable
game.LootObjects[offer.ObjectId] = nil
game.MapState.ActiveObstacles = { [offer.ObjectId] = consumable }
nativeName = consumable.Name
assert(capture:ReadActors().room.rewards == nil) -- room-required obstacle alone
consumable.IgnorePurchase = true
consumable.PurchaseRequirements = {}
assert(capture:ReadActors().room.rewards == nil)
game.LootObjects[offer.ObjectId] = consumable
assert(capture:ReadActors().room.rewards == nil, "dual registration survives failed purchase gating")
consumable.PurchaseRequirements = nil
assert(capture:ReadActors().room.rewards == nil) -- ambiguous registration
game.LootObjects[offer.ObjectId] = nil
capture:SyncRoomOffers()
local observedConsumable = assert(capture:ReadActors().room.rewards[1])
assert(observedConsumable.id == 3 and observedConsumable.encounterId == spawned.encounterId)
assert(observedConsumable.kind == "MaxHealthDrop" and observedConsumable.objectId == offer.ObjectId)
assert(observedConsumable.claims == nil)

-- The retail choice menu on the authority (the former first seat's stock
-- menu path) is gone (P3, D049): every seat claims its own share, rolled and
-- granted by retail in its context: tests/reward_cli.lua and tests/seat_hero.lua.

-- GuestSpawnPoint ignores map SpawnPoints completely (even nearby ones) and always
-- allocates a connected walkable NavScatter spawnMarker within MAX_SPAWN_POINT_DIST,
-- falling back to hero's own position only on an extreme single-cell island.
do
  local room = {}
  local firstGuestXY = { X = 6260.0, Y = 9560.0 }
  local locations = {
    [40000] = { X = 6145.40527, Y = 9667.50195 }, [1000002] = firstGuestXY,
    [11] = firstGuestXY, [12] = firstGuestXY, [13] = {X=6310,Y=9550},
    [14] = {X=6340,Y=9540}, [15] = {X=6380,Y=9530}, [16] = {X=6800,Y=9400},
  }
  local names, serial, onlySelfCell = {}, 1000, false
  local original = environment.rom.game
  environment.rom.game = {
    GetLocation = function(args) return locations[args.Id] end,
    IdExists = function(args) return locations[args.Id] ~= nil end,
    GetName = function(args) return names[args.Id] end,
    IsLocationBlocked = function(args)
      assert(args.CheckUnits)
      if onlySelfCell then
        if args.OffsetX ~= nil then
          return math.abs(args.OffsetX) > 1 or math.abs(args.OffsetY or 0) > 1
        end
        local loc = locations[args.Id]
        return not (loc and math.abs(loc.X - locations[40000].X) <= 1 and math.abs(loc.Y - locations[40000].Y) <= 1)
      end
      return args.Id == 14
    end,
    SpawnObstacle = function(args)
      assert(args.Name == "InvisibleTarget" and args.Group == "Scripting")
      serial = serial + 1
      locations[serial], names[serial] = { X = args.LocationX, Y = args.LocationY }, args.Name
      return serial
    end,
    Destroy = function(args)
      locations[args.Id], names[args.Id] = nil, nil
    end,
    GetIds = function(args)
      if args and args.Name == "SpawnPoints" then error("SpawnPoints must never be queried") end
      return {}
    end,
    GetClosest = function(args)
      if args and args.DestinationName == "SpawnPoints" then error("SpawnPoints must never be queried") end
      return nil
    end,
  }
  local joining = {room=room,load=1}
  local controller = environment.import("hack/game.lua").new()
  controller.guestInputs = {
    [2]={room=room,load=1,id=1000002,slot=(function() local Session = environment.import("protocol/session.lua"); local slot = Session.newSlot("Guest"); environment.import("protocol/presence.lua").leave(slot.presence, "closed"); return slot end)()},
    [3]={room=room,load=1,pendingSpawn=13}, [4]=joining,
  }
  local pt1 = controller:GuestSpawnPoint(40000, joining)
  assert(pt1 and pt1 == joining.spawnMarker and pt1 >= 1001 and pt1 ~= 11 and pt1 ~= 15)
  local d1 = math.sqrt((locations[pt1].X - locations[40000].X)^2 + (locations[pt1].Y - locations[40000].Y)^2)
  assert(d1 <= 350 and d1 >= 40)

  -- Extreme single-cell island: all neighbor cells blocked, only hero (0,0) unblocked -> falls back to hero coords without SpawnPoints
  controller:ReleaseGuestSpawnPoint(joining)
  onlySelfCell = true
  controller.guestInputs = { [4] = joining }
  local ptIsland = assert(controller:GuestSpawnPoint(40000, joining))
  assert(ptIsland == joining.spawnMarker and names[ptIsland] == "InvisibleTarget")
  assert(math.abs(locations[ptIsland].X - math.floor(locations[40000].X + 0.5)) <= 1)
  assert(math.abs(locations[ptIsland].Y - math.floor(locations[40000].Y + 0.5)) <= 1)
  environment.rom.game = original
end

-- H_PostBoss01 had two occupied stock markers. The finale also accepts
-- three simultaneous guests in a room with no stock spawn markers.
do
  local original = environment.rom.game
  local g, room = { SessionState = { MapLoads = 2 } }, { Name = "H_PostBoss01" }
  environment.rom.game = g
  local controller = environment.import("hack/game.lua").new()
  controller.ActiveRoom = function() return room end
  local points = {
    [40000] = { X=6378.3779, Y=4053.1289 }, [11] = { X=6235.0229, Y=4122.0518 },
    [12] = { X=5553.8218, Y=4472.8511 },
  }
  points[1000001], points[1000002] = points[11], points[12]
  local serial, names, blocked = 100, {}, false
  g.GetIds = function(args)
    if args and args.Name == "SpawnPoints" then error("SpawnPoints must never be queried") end
    return {}
  end
  g.GetClosest = function(args)
    if args and args.DestinationName == "SpawnPoints" then error("SpawnPoints must never be queried") end
    return nil
  end
  g.IdExists = function(args) return points[args.Id] ~= nil end
  g.GetLocation = function(args) return points[args.Id] end
  g.GetName = function(args) return names[args.Id] end
  g.IsLocationBlocked = function(args)
    assert(args.CheckUnits)
    return blocked or (args.Id == 40000 and args.OffsetX == 128 and args.OffsetY == 0)
  end
  g.SpawnObstacle = function(args)
    assert(args.Name == "InvisibleTarget" and args.Group == "Scripting")
    serial = serial + 1
    points[serial], names[serial] = { X=args.LocationX, Y=args.LocationY }, args.Name
    return serial
  end
  g.Destroy = function(args)
    assert(names[args.Id] == "InvisibleTarget")
    points[args.Id], names[args.Id] = nil, nil
  end
  local function guest(seat, id)
    return {room=room,load=2,id=id,seatId=seat,slot=environment.import("protocol/session.lua").newSlot("Guest")}
  end
  local b,c,d = guest(2,1000001), guest(3,1000002), guest(4)
  controller.guestInputs = { [2]=b, [3]=c, [4]=d }
  local fallback = assert(controller:GuestSpawnPoint(40000, d))
  assert(fallback == d.spawnMarker and controller:GuestSpawnPoint(40000,d) == fallback and serial == 101)
  assert(points[b.id] == points[11] and points[c.id] == points[12])
  controller:ReleaseGuestSpawnPoint(d)
  assert(not points[fallback] and not d.spawnMarker and d.slot.connectionGeneration == 1)
  room.Name = "I_DeathAreaRestored"
  b.id,c.id = nil,nil
  for _, state in ipairs({b,c,d}) do state.pendingSpawn = assert(controller:GuestSpawnPoint(40000,state)) end
  for _, pair in ipairs({{b,c},{b,d},{c,d}}) do
    local a,z = points[pair[1].pendingSpawn], points[pair[2].pendingSpawn]
    assert((a.X-z.X)^2 + (a.Y-z.Y)^2 > 80^2)
  end
  controller:ReleaseGuestSpawnPoint(b)
  controller:ReleaseGuestSpawnPoint(c)
  g.SessionState.MapLoads = 3
  local reused = d.spawnMarker
  names[reused] = "DifferentRoomObject"
  controller:ReleaseGuestSpawnPoint(d)
  assert(points[reused] and names[reused] == "DifferentRoomObject")
  b.pendingSpawn,c.pendingSpawn,d.pendingSpawn = nil,nil,nil
  blocked = true
  assert(controller:GuestSpawnPoint(40000,d) == nil and serial == 104)
  environment.rom.game = original
end

-- A combat reward is anchored by the yielding encounter call's actual return.
-- A lookalike in the maps alone and an old call finishing after a load both fail.
do
  local encounter = { Name = "GeneratedF", Completed = false }
  local room = { Name = "F_Combat02", Encounter = encounter, ChangeReward = "Boon", ForceLootName = "PoseidonUpgrade" }
  local source = { ObjectId = 912, Name = "PoseidonUpgrade", GodLoot = true }
  local map = { RewardPointsUsed = {}, RoomRequiredObjects = { [912] = source } }
  local g = {
    CurrentRun = { CurrentRoom = room, Hero = { ObjectId = 40000 } },
    SessionState = { MapLoads = 1 }, SessionMapState = { DeferredObstacleInitializationFinished = true },
    MapState = map, LootObjects = { [912] = source },
    IdExists = function(id) return id.Id == 912 end, IsUseable = function(id) return id.Id == 912 end,
    GetName = function() return source.Name end,
    RoomData = {}, RewardData = {}, RoomRewardPreSpawnPresentation = function() end,
    SelectRoomRewardSpawnPoint = function() return 715 end, GetAngleBetween = function() return 0 end,
    CalcOffset = function() return { X = 0, Y = 0 } end, wait = coroutine.yield,
    CheckBoonSkipShrineUpgrade = function() end, GiveLoot = function(args)
      assert(args.ForceLootName == source.Name and args.SpawnPoint == 40000)
      return source
    end,
    GetTotalHeroTraitValue = function() return 0 end, UseHeroTraitsWithValue = function() end,
    RoomRewardSpawnPresentation = function() end, CheckShrineBounties = function() end, CheckRandomBounties = function() end,
  }
  g.CurrentRun.Hero.Traits = {}
  if arg[1] then
    assert(loadfile(arg[1] .. "/RewardLogic.lua", "t", setmetatable(g, { __index = _G })))()
  else
    g.SpawnRoomReward = function()
      coroutine.yield()
      map.RewardPointsUsed[40000] = source.ObjectId
      return source
    end
  end
  local originalGame = environment.rom.game
  environment.rom.game = g
  local adapter = environment.import("hack/game.lua").new(environment.import("protocol/session.lua").new("serve"), 1)
  adapter:OnMap(room.Name)
  adapter:Install()
  map.RewardPointsUsed[40000] = 912
  assert(adapter:RoomRewards() == nil)
  local function spawn()
    local co = coroutine.create(function() assert(g.SpawnRoomReward(encounter) == source) end)
    assert(coroutine.resume(co))
    assert(coroutine.status(co) == "suspended")
    return co
  end
  local stale = spawn()
  g.SessionState.MapLoads = 2
  adapter:OnMap(room.Name)
  assert(coroutine.resume(stale))
  assert(adapter:RoomRewards() == nil)
  local current = spawn()
  assert(coroutine.resume(current))
  local row = assert(adapter:RoomRewards()[1])
  assert(row.objectId == source.ObjectId and row.kind == source.Name)
  environment.rom.game = originalGame
end

-- Arbitrary guest primary weapons (D058-4, nativeinput): h2t_guest_equip_weapon
-- equips base hero weapons + any primary set, unequips prior primary sets,
-- keeps MapState.EquippedWeapons per seat, and honours personal PrimaryWeaponName.
do
  local originalGame, originalData = environment.rom.game, environment.rom.data
  local Session = environment.import("protocol/session.lua")
  local session = Session.new("serve")
  Session.join(session, "Alice")
  Session.join(session, "Bob")
  local loadedPackages, equipCalls = {}, {}
  local hostHero = { ObjectId = 40000, Health = 50, MaxHealth = 50, Mana = 50, MaxMana = 50,
    Weapons = { WeaponBlink = true, WeaponSprint = true, WeaponCast = true, WeaponStaffSwing = true, WeaponStaffBall = true },
    Traits = {}, TraitDictionary = {}, HeroTraitValuesCache = {},
    InvulnerableFlags = {}, UntargetableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
  local guestBody = nil
  local g
  g = {
    HeroData = { DefaultWeapon = "WeaponStaffSwing" },
    GameData = { WeaponEquipOrder = { "WeaponBlink", "WeaponCast", "WeaponCastArm" },
      MissingPackages = { WeaponSprint = true, WeaponCastArm = true, WeaponDaggerThrow = true } },
    WeaponSets = {
      HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger" },
      HeroWeaponSets = {
        WeaponStaffSwing = { "WeaponStaffSwing2", "WeaponStaffBall", "WeaponStaffDash" },
        WeaponAxe = { "WeaponAxe2", "WeaponAxeSpecial", "WeaponAxeDash" },
        WeaponDagger = { "WeaponDaggerThrow", "WeaponDaggerDash", "WeaponDagger2" },
      },
    },
    WeaponData = {
      WeaponStaffSwing = { Name = "WeaponStaffSwing", SecondaryWeapon = "WeaponStaffBall" },
      WeaponAxe = { Name = "WeaponAxe", SecondaryWeapon = "WeaponAxeSpecial", SprintDisableEffectName = "AxeSprintDisable" },
      WeaponDagger = { Name = "WeaponDagger", SecondaryWeapon = "WeaponDaggerThrow" },
    },
    GameState = { PrimaryWeaponName = "WeaponStaffSwing", Resources = {}, WeaponsUnlocked = {}, WeaponsTouched = {} },
    SessionState = { MapLoads = 3 },
    SessionMapState = { DeferredObstacleInitializationFinished = true },
    MapState = { EquippedWeapons = { WeaponStaffSwing = true } },
    ActiveEnemies = {},
    GetConfigOptionValue = function() return false end,
    IsInputAllowed = function() return true end,
    LoadPackages = function(args) loadedPackages[args.Name] = true end,
    CreateNewHero = function()
      return { Health = 50, MaxHealth = 50, Mana = 50, MaxMana = 50,
        Weapons = { WeaponBlink = true, WeaponSprint = true, WeaponCast = true, WeaponStaffSwing = true, WeaponStaffBall = true },
        Traits = {}, TraitDictionary = {}, HeroTraitValuesCache = {},
        InvulnerableFlags = {}, UntargetableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
    end,
    UpdateHeroTraitDictionary = function() end,
    AttachLua = function(args) guestBody = args.Table end,
    EquipPlayerWeapon = function(wdata)
      g.GameState.PrimaryWeaponName = wdata.Name
      g.CurrentRun.Hero.Weapons[wdata.Name] = true
    end,
    SetWeaponProperty = function() end,
    OrderAndApplyPropertyChanges = function() end,
    resume = function() return true end,
    Damage = function() end,
    UpdateTimers = function() end,
  }
  g.CurrentRun = { CurrentRoom = { Name = "F_Combat01", Encounter = {} }, Hero = hostHero, WeaponsUnlocked = {} }
  environment.rom.game = g
  local submittedButtons = {}
  environment.rom.data = {
    h2t_guest_capacity = function() return 4 end,
    h2t_active_submit = function() return true end,
    h2t_guest_owner = function(_, load, _, retain, _, seat)
      assert(seat == 2 and load == 3 and retain)
      return { id = 902, epoch = 3, publication = 5, inputBound = true, sequence = #submittedButtons }
    end,
    h2t_guest_actor = function(seat)
      assert(seat == 2)
      return { id = 902, load = 3, empty = guestBody == nil, actor = guestBody }
    end,
    h2t_guest_connection = function() return true end,
    h2t_guest_clear = function() return true end,
    h2t_guest_submit = function(_, _, _, _, _, _, _, _, buttons, seat)
      assert(seat == 2)
      submittedButtons[#submittedButtons + 1] = buttons
      return true
    end,
    h2t_guest_equip_weapon = function(seat, load, pub, id, equipList, unequipList, pkg)
      assert(seat == 2 and load == 3 and pub == 5 and id == 902)
      if pkg and not loadedPackages[pkg] then return "weapon package not loaded" end
      equipCalls[#equipCalls + 1] = { equip = equipList, unequip = unequipList, pkg = pkg }
      return "equipped"
    end,
  }
  local controller = environment.import("hack/game.lua").new(session)
  local SeatContext = environment.import("hack/seat_context.lua")
  local Personal = environment.import("hack/seat_personal.lua")
  assert(SeatContext.setMode(controller:SeatContext(), g, "on", controller:Hooks()))
  controller:RefreshSeatContext()
  Personal.writeOne(controller:SeatContext().personal, g, 2, "GameState", "PrimaryWeaponName", nil, "WeaponDagger")

  local Guest = environment.import("hack/guest_input.lua")
  Guest.update(controller, environment.rom.data)
  controller:RefreshSeatContext()
  assert(guestBody and guestBody.Weapons.WeaponDagger and not guestBody.Weapons.WeaponStaffSwing,
    "Bob's run hero adopted WeaponDagger from his personal PrimaryWeaponName")
  assert(loadedPackages.WeaponDagger and #equipCalls == 1 and equipCalls[1].pkg == "WeaponDagger")

  -- Switch Bob to WeaponAxe via Game:EquipSeatPrimaryWeapon; Alice's MapState.EquippedWeapons stays untouched!
  assert(controller:EquipSeatPrimaryWeapon(2, "WeaponAxe"))
  assert(loadedPackages.WeaponAxe and #equipCalls == 2 and equipCalls[2].pkg == "WeaponAxe")
  assert(guestBody.Weapons.WeaponAxe and guestBody.Weapons.WeaponAxeSpecial and not guestBody.Weapons.WeaponDagger)
  assert(g.MapState.EquippedWeapons.WeaponStaffSwing == true and g.MapState.EquippedWeapons.WeaponAxe == nil,
    "Alice's MapState.EquippedWeapons was not overwritten by Bob's weapon switch")
  SeatContext.scoped(controller:SeatContext(), g.CurrentRun, guestBody, function()
    assert(g.MapState.EquippedWeapons.WeaponAxe == true and g.MapState.EquippedWeapons.WeaponDagger == nil,
      "Bob's per-seat MapState.EquippedWeapons holds WeaponAxe")
    assert(g.GameState.PrimaryWeaponName == "WeaponAxe", "Bob's personal PrimaryWeaponName updated to WeaponAxe")
  end)

  -- Rush (8), Attack3 (4) and Shout (32) submit cleanly to Bob's guest sampler.
  assert(controller:SubmitInput(1, 2, { buttons = 4 + 8 + 32 }))
  assert(submittedButtons[#submittedButtons] == 4 + 8 + 32)
  environment.rom.game, environment.rom.data = originalGame, originalData
end

-- B15: Actors.readRoomPure is side-effect free; Game:SyncRoomOffers performs
-- offer/encounter registration explicitly.
do
  local encounter = { Name = "GeneratedF", Completed = true }
  local reward = { ObjectId = 801, Name = "ZeusUpgrade" }
  local room = { Name = "F_Combat01", Encounter = encounter }
  local hero = { ObjectId = 40000, Health = 40, MaxHealth = 40 }
  local g = {
    CurrentRun = { Hero = hero, CurrentRoom = room },
    SessionState = { MapLoads = 1 },
    SessionMapState = { DeferredObstacleInitializationFinished = true },
    MapState = {
      RewardPointsUsed = { [700] = 801 },
      RoomRequiredObjects = { [801] = reward },
      ActiveObstacles = {},
    },
    LootObjects = { [801] = reward },
    LootData = { ZeusUpgrade = { GodLoot = true } },
    IdExists = function(args) return args.Id == 801 end,
    IsUseable = function(args) return args.Id == 801 end,
    GetName = function(args) return args.Id == 801 and "ZeusUpgrade" or "_PlayerUnit" end,
    IsAlive = function() return true end,
    GetLocation = function() return { X = 120, Y = 240 } end,
    GetAngle = function() return 0 end,
  }
  local envPure = setmetatable({
    rom = { game = g, data = {}, log = { info = function() end, warning = function() end } },
    config = {},
  }, { __index = _G })
  local loaded = {}
  function envPure.import(path)
    if not loaded[path] then loaded[path] = assert(loadfile("src/" .. path, "t", envPure))() end
    return loaded[path]
  end
  local Session = envPure.import("protocol/session.lua")
  local session = Session.new("serve")
  Session.join(session, "Alice")
  local ctrl = envPure.import("hack/game.lua").new(session)
  local Actors = envPure.import("hack/actors.lua")
  ctrl:OnMap("F_Combat01")
  local loadRec = assert(ctrl:LoadedRoom(room))
  loadRec.encounterDrop = { encounter = encounter, point = 700, source = reward }
  -- Pure read before SyncRoomOffers mutates nothing on loadRec (neither
  -- readRoomPure, Game:ReadActors, nor Game:RoomRewards).
  assert(Actors.readRoom == nil, "transitional Actors.readRoom wrapper retired")
  local beforeView = Actors.readRoomPure(ctrl, g, room, false)
  local beforeActors = ctrl:ReadActors()
  local beforeRewards = ctrl:RoomRewards()
  assert(beforeView.id ~= nil and beforeView.name == "F_Combat01")
  assert(beforeActors.room and beforeActors.room.encounter == nil and beforeActors.room.rewards == nil)
  assert(beforeRewards == nil)
  assert(loadRec.encounterSerial == 0 and loadRec.encounters[encounter] == nil, "readRoomPure/ReadActors/RoomRewards did not mutate encounters")
  assert(loadRec.offerSerial == nil and loadRec.offers == nil and loadRec.boonOffer == nil, "readRoomPure/ReadActors/RoomRewards did not mutate offers")
  -- Explicit SyncRoomOffers registers encounter & offer; subsequent pure reads project it cleanly without hostUseTarget.
  ctrl:SyncRoomOffers(room)
  assert(loadRec.encounterSerial == 1 and loadRec.encounters[encounter] == 1)
  assert(loadRec.offerSerial == 1 and loadRec.offers[reward] == 1 and loadRec.boonOffer.objectId == 801)
  local afterView = Actors.readRoomPure(ctrl, g, room, false)
  assert(afterView.encounter and afterView.encounter.id == 1)
  assert(afterView.rewards and afterView.rewards[1].id == 1 and afterView.rewards[1].objectId == 801)
  assert(afterView.rewards[1].hostUseTarget == nil, "hostUseTarget removed")
  assert(ctrl:ReadActors().room.rewards[1].id == 1 and ctrl:RoomRewards()[1].id == 1)
end

print("live actor projection passed")
