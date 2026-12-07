-- A seat's use of anything in the room (D047 P5, hack/seat_use.lua) against
-- the installed retail scheduler and use code: Main.lua's thread / resume /
-- wait, InteractLogic's UseLoot / HandleLootPickup, RoomLogic's CreateLoot,
-- PresentationBiomeO's ship wheel, UILogic's FreezePlayerUnit and
-- EventLogic's RunEventsGeneric / CallFunctionName run unchanged; engine
-- calls are doubles. H2T is the real hack/game.lua install, seat context on.
--   arg[1] = installed Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local function noop() end
local nextId = 5000000
local objects = {}
local g
g = setmetatable({}, { __index = function(_, key)
  local value = _G[key]
  if value ~= nil then return value end
  if type(key) == "string" and key:match("^%u") then return noop end -- engine entry points
end })
g._G, g._istool, g.Import = g, function() return true end, noop
g.Color = setmetatable({}, { __index = function() return { 0, 0, 0, 255 } end })
for _, name in ipairs({ "Main", "EventLogic", "UtilityLogic", "UILogic", "InteractLogic", "RoomLogic", "PresentationBiomeO" }) do
  assert(loadfile(scripts .. "/" .. name .. ".lua", "t", g))()
end
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local passed = 0
local function check(name, fn) fn(); passed = passed + 1; print("ok   " .. name) end

-- Engine doubles.
local positions = {}
local function spawn(name, x, y)
  nextId = nextId + 1
  objects[nextId] = { name = name, useable = true }
  positions[nextId] = { x or 0, y or 0 }
  return nextId
end
g.SpawnObstacle = function(args)
  local p = positions[args.DestinationId] or { 0, 0 }
  return spawn(args.Name, p[1], p[2])
end
g.IdExists = function(args) return objects[args.Id] ~= nil end
g.IsUseable = function(args) return objects[args.Id] ~= nil and objects[args.Id].useable end
g.UseableOff = function(args)
  for _, id in ipairs(args.Ids or { args.Id }) do if objects[id] then objects[id].useable = false end end
end
g.UseableOn = function(args) if objects[args.Id] then objects[args.Id].useable = true end end
g.Destroy = function(args) for _, id in ipairs(args.Ids or { args.Id }) do objects[id] = nil end end
g.GetLocation = function(args) local p = positions[args.Id]; return p and { X = p[1], Y = p[2] } end
g.GetIdsByType = function() return {} end
g.GetConfigOptionValue = function() return false end
g.IsInputAllowed = function() return true end
g.AreScreensActive = function() return g.ActiveScreens and next(g.ActiveScreens) ~= nil end
g.RandomSynchronize = noop
g.SetTraitsOnLoot = function(loot) loot.UpgradeOptions = { { ItemName = "rolled-as-" .. g.CurrentRun.Hero.ObjectId } } end
local menus = {}
g.OpenUpgradeChoiceMenu = function(loot) menus[#menus + 1] = { hero = g.CurrentRun.Hero, loot = loot } end
g.PlayInteractAnimation = noop
g.GodLootPickupPresentation, g.LootPickupPresentation, g.LootSpawnPresentation = noop, noop, noop
g.ShipWheelUsedPresentation, g.GustWinds, g.ShakeScreen, g.PanCamera = noop, noop, noop, noop

local function hero(id, x)
  positions[id] = { x, 0 }
  objects[id] = { name = "Hero", useable = false }
  return { ObjectId = id, Health = 30, MaxHealth = 30, Traits = {}, TraitDictionary = {}, HeroTraitValuesCache = {},
    InvulnerableFlags = {}, UntargetableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
end
local host, guest = hero(40000, 0), hero(1000002, 2000)
local room = { Name = "O_Combat01", Encounter = {}, UseRecord = {} }
local run = { Hero = host, CurrentRoom = room, UseRecord = {}, BiomeUseRecord = {}, LootTypeHistory = {}, LootBiomeRecord = {} }
g.CurrentRun = run
g.GameState = { UseRecord = {} }
g.MapState = { ActiveObstacles = {}, RoomRequiredObjects = {}, OfferedExitDoors = {} }
g.SessionMapState = { DeferredObstacleInitializationFinished = true, PlayerControlBlocks = {}, PlayerMoveBlocks = {},
  ElapsedTimeMultiplierIgnores = {} }
g.SessionState = { MapLoads = 1 }
g.FrameState, g.ActiveScreens, g.LootObjects, g.ActiveEnemies = {}, {}, {}, {}
g.draw = noop -- Main.lua update ends with the draw pass (UI scripts)
g.LootData = {}
g.UIData = { BoonMenuId = "BoonMenu" }
g.ScreenAnchors, g.HUDScreen = {}, { Components = {} }
g.GameData = { MissingPackages = {} }

local config = { exitVoteSeconds = 30 }
local env = setmetatable({ config = config, rom = { game = g, log = { warning = error, info = noop }, data = {
  h2t_guest_capacity = true, h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
  end,
} } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local session = Session.new("serve")
assert(Session.join(session, "Seat1") == 1 and Session.join(session, "Seat2") == 2)
local game = env.import("hack/game.lua").new(session)
game.map, game.roomLoad = room.Name, { room = room, name = room.Name, generation = 1, mapState = g.SessionMapState,
  run = run, encounters = {}, encounterSerial = 0, id = 1 }
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
local clock = 0
game.roomSyncClock = function() return clock end
game:Install()
game:RefreshSeatContext()
local Ctx = modules["hack/seat_context.lua"]
assert(Ctx.active(game:SeatContext()), "seat context on")

local now = 0
local function tick(dt)
  now = now + (dt or 0.1)
  clock = now
  g.update(now, now)
  game:RefreshSeatContext()
end
local function cli(line)
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  return game:UseCommand(words)
end
local function obstacle(name, x, fields)
  local id = spawn(name, x, 0)
  local object = { ObjectId = id, Name = name }
  for k, v in pairs(fields or {}) do object[k] = v end
  g.MapState.ActiveObstacles[id] = object
  return object
end

check("world object: the retail OnUsed runs once as the user's seat; others freeze while its presentation holds the player", function()
  local ran = {}
  function g.TestBedUse(usee, args, user)
    ran[#ran + 1] = { hero = g.CurrentRun.Hero, user = user }
    g.FreezePlayerUnit("TestBed")
    g.wait(1.0)
    g.UnfreezePlayerUnit("TestBed")
  end
  local bed = obstacle("TestBed01", 1900, { OnUsedFunctionName = "TestBedUse" })
  local reply = cli("use 2 TestBed01")
  assert(reply:match("^OK use seat=2 target=TestBed01 object name=TestBed01 started task=%d+"), reply)
  eq(#ran, 1, "ran once")
  eq(ran[1].hero, guest, "CurrentRun.Hero in the use is seat 2's")
  eq(ran[1].user, guest, "the user argument is seat 2's hero")
  eq(g.GameState.UseRecord.TestBed01, 1, "retail RecordUse")
  -- One per-seat input block (Game:SeatInputBlock): every seat, reason cutscene.
  for seat = 1, 2 do
    local block = game:SeatInputBlock(seat)
    eq(block and block.first, "cutscene", "seat " .. seat .. " blocked while the presentation holds the player")
  end
  -- Seat 1's boundary is rejected while blocked.
  local Messages = modules["protocol/messages.lua"]
  local before = game.seatBlockedInputs or 0
  local pose1 = Messages.ePose(Messages.env(1, 1, 1, 1, 1, 0),
    { x = 10, y = 0, z = 0, vx = 100, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 })
  local okRoute, whyRoute = game:RouteBoundary(1, pose1)
  eq(okRoute, false, "seat 1 boundary rejected while blocked")
  eq(whyRoute, "seat_blocked:cutscene")
  eq(game.seatBlockedInputs, before + 1, "seat 1 input neutralized")
  assert(game:SeatInputBlockLine():find("1:cutscene,2:cutscene", 1, true), game:SeatInputBlockLine())
  -- snap2 carries it as hud[seat].blk (hack/world_view.lua): the seat's window stops its local hero.
  local WorldView = modules["hack/world_view.lua"]
  local snap = WorldView.snapshot(game, g, { heroes = { { playerId = 1, hp = 30, maxHp = 30 }, { playerId = 2, hp = 30, maxHp = 30 } } },
    5, 2, { 0, 0 })
  for seat = 1, 2 do
    local blk = snap.hud[seat] and snap.hud[seat].blk
    assert(type(blk) == "table" and table.concat(blk, ","):find("cutscene", 1, true), "seat " .. seat .. " hud.blk lists cutscene")
  end
  for _ = 1, 15 do tick(0.1) end
  eq(game:SeatInputBlock(1), nil, "free after the presentation")
  eq(g.CurrentRun.Hero, host, "rest value")
  local lines = table.concat(game:UseLines(), "\n")
  assert(lines:find("useTask n=1 seat=2 kind=object name=TestBed01 id=" .. bed.ObjectId .. " running=false ok=true", 1, true), lines)
end)

check("Use press: the closest useable object in reach of the seat; nothing in reach is refused", function()
  local seen = {}
  function g.TestMirrorUse() seen[#seen + 1] = g.CurrentRun.Hero end
  obstacle("TestMirror01", 150, { OnUsedFunctionName = "TestMirrorUse" })
  obstacle("TestMirror02", 2040, { OnUsedFunctionName = "TestMirrorUse" })
  assert(cli("use 1"):match("^OK use seat=1 target=press object name=TestMirror01"), "seat 1 press")
  assert(cli("use 2"):match("^OK use seat=2 target=press object name=TestMirror02"), "seat 2 press")
  eq(seen[1], host, "seat 1 used its mirror")
  eq(seen[2], guest, "seat 2 used its mirror")
  local mirror2 = g.MapState.ActiveObstacles[next(g.MapState.ActiveObstacles)]
  for _, object in pairs(g.MapState.ActiveObstacles) do if object.Name == "TestMirror02" then mirror2 = object end end
  local inReach, distance, reach = game:SeatInUseReach(2, mirror2)
  eq(inReach, true, "SeatInUseReach in reach"); eq(distance, 40, "distance"); eq(reach, 200, "default reach")
  positions[guest.ObjectId] = { 9000, 0 }
  eq(game:SeatInUseReach(2, mirror2), false, "SeatInUseReach out of reach")
  assert(cli("use 2"):match("^ERR .*nothing to use in reach"), "out of reach")
  positions[guest.ObjectId] = { 2000, 0 }
  -- A neutral E_POSE boundary leaves the recorded CLI use request intact.
  local Messages = modules["protocol/messages.lua"]
  game:RouteBoundary(2, Messages.ePose(Messages.env(2, 1, 1, 0, 2, 0),
    { x = 2000, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 0 }))
  eq(game:UseState().requests[2].target, "press", "a CLI press recorded")
end)

check("D078: loot outside a room reward share (shop, bonus) is refused; no retail choice menu opens on the authority", function()
  local opened = 0
  local open = g.OpenUpgradeChoiceMenu
  g.OpenUpgradeChoiceMenu = function(...) opened = opened + 1; return open(...) end
  local loot = { Name = "WeaponUpgrade", OnUsedFunctionName = "UseLoot", UseText = "UseLoot" }
  g.LootData.WeaponUpgrade = loot
  local drop = g.CreateLoot({ Name = "WeaponUpgrade", SpawnPoint = host.ObjectId, BoughtFromShop = true })
  local list = cli("use list 1")
  assert(list:find("id=" .. drop.ObjectId .. " name=WeaponUpgrade kind=loot", 1, true), list)
  local reply = cli("use 1 " .. drop.ObjectId)
  assert(reply:match("^ERR .*opens a choice menu on the authority %(D078%)"), reply)
  for _ = 1, 5 do tick(0.1) end
  eq(opened, 0, "no retail choice menu on the authority")
  eq(g.IdExists({ Id = drop.ObjectId }), true, "the object is untouched")
  g.OpenUpgradeChoiceMenu = open
end)

check("D061-1 ship's wheel: a use starts the cross-room vote; the decision runs the retail wheel as the initiator", function()
  local ran = {}
  local forward = g.UseShipWheelForward
  g.UseShipWheelForward = function(wheel) ran[#ran + 1] = g.CurrentRun.Hero; return forward(wheel) end
  g.HasRoomRequiredObject = function() return false end
  g.ShipWheelEnd = function() ran.ended = g.CurrentRun.Hero end
  local wheel = obstacle("ShipsSteeringWheel", 300, { OnUseEvents = { { FunctionName = "UseShipWheelForward" } } })
  -- Room start: the central wheel is useable until retail ShipsEncounterSetup
  -- turns it off; it is not offered (live run 19).
  eq(game:ShipWheel(), nil, "a useable wheel retail has not offered is not a choice")
  eq(game:VoteTargetCheck(wheel.ObjectId), nil)
  assert(not cli("use list 2"):find("ShipsSteeringWheel", 1, true), "not in the use list")
  assert(cli("use 2 ShipsSteeringWheel"):match("^ERR"), "a use is refused")
  -- ShipsEncounterSetup offers it (RoomLogic.lua:1420-1421).
  wheel.ReadyToUse = true
  g.MapState.ShipWheels = { [wheel.ObjectId] = wheel }
  eq(game:ShipWheel(), wheel.ObjectId, "the room's offered wheel (exported for the test package's room clear)")
  local reply = cli("use 2 ShipsSteeringWheel")
  assert(reply:match("^OK use seat=2 target=ShipsSteeringWheel vote started"), reply)
  eq(#ran, 0, "nothing runs before the vote decides")
  local status = game:ExitVote(1, "confirm", nil, "cli")
  eq(status, "go", "all confirmed")
  for _ = 1, 10 do tick(0.1) end
  eq(#ran, 1, "the retail wheel ran once")
  eq(ran[1], guest, "as the initiator (seat 2)")
  eq(ran.ended, guest, "its end too")
  eq(g.IsUseable({ Id = wheel.ObjectId }), false, "retail turned the wheel off")
  eq(game:ShipWheel(), nil, "no useable wheel after its use")
  local none, why = game:RunVoteUse(1, wheel.ObjectId)
  eq(none, nil, "RunVoteUse refuses a wheel that is not useable")
  assert(tostring(why):find("not useable", 1, true), why)
  local exitLines = table.concat(game:ExitVoteLines(), "\n")
  assert(exitLines:find("initiator=2", 1, true) and exitLines:find("result=go", 1, true), exitLines)
end)

check("env wheel (test package): the room's useable wheel through Game:RunVoteUse as the representative seat", function()
  local ran = {}
  local forward = g.UseShipWheelForward
  g.UseShipWheelForward = function(wheel) ran[#ran + 1] = g.CurrentRun.Hero; return forward(wheel) end
  local wheel = obstacle("ShipsSteeringWheel", 400, { OnUseEvents = { { FunctionName = "UseShipWheelForward" } } })
  wheel.ReadyToUse = true
  g.MapState.ShipWheels = { [wheel.ObjectId] = wheel }
  local testEnv = setmetatable({ rom = env.rom, config = env.config }, { __index = env })
  local testModules = {}
  function testEnv.import(path)
    local file = path:match("^kit/(.*)$") or path:match("^test/(.*)$")
    if not file then return env.import(path) end
    if not testModules[path] then testModules[path] = assert(loadfile("kit/" .. file, "t", testEnv))() end
    return testModules[path]
  end
  local Authority = testEnv.import("kit/authority.lua")
  local reply = Authority.env({ session = session }, { "env", "wheel", "req=w1" }, { game = game })
  assert(reply:match("^OK env wheel used=" .. wheel.ObjectId .. " seat=1 task=%d+ req=w1$"), reply)
  for _ = 1, 10 do tick(0.1) end
  eq(ran[1], host, "the retail wheel ran as the representative seat (1)")
  reply = Authority.env({ session = session }, { "env", "wheel" }, { game = game })
  eq(reply, "ERR env wheel no useable ship wheel", "no wheel left")
  g.UseShipWheelForward = forward
end)

check("NPC: through the dialogue's Game:UseNpc, the one retail OnUsed (RunStockUse) in the user's context", function()
  local talked = {}
  g.UseNPC = function(npc, args, user) talked[#talked + 1] = { hero = g.CurrentRun.Hero, user = user } end
  local id = spawn("NPC_Test_01", 2100, 0)
  local npc = { ObjectId = id, Name = "NPC_Test_01", OnUsedFunctionName = "UseNPC" }
  g.ActiveEnemies[id] = npc
  local reply = cli("use 2 NPC_Test_01")
  assert(reply:match("^OK use seat=2 target=NPC_Test_01 npc NPC_Test_01 %a+"), reply)
  eq(talked[1].hero, guest, "UseNPC as seat 2")
  eq(talked[1].user, guest, "user seat 2")
  local list = cli("use list 2")
  assert(list:find("name=NPC_Test_01 kind=npc handler=UseNPC", 1, true), list)
end)

check("lead 1B challenge switch: the kind per seat; a consolation opener runs retail HandleChallengeLoot as a seat that earned it", function()
  local s = game:SeatContext()
  local healed = {}
  g.CalculateHealingMultiplier = function() return 1 end
  g.Heal = function(unit, args) healed[#healed + 1] = { unit = unit, hero = g.CurrentRun.Hero, amount = args.HealAmount } end
  g.GetDistance, g.GetAngleBetween = function() return 100 end, function() return 0 end
  g.GlobalVoiceLines, g.PlayVoiceLines = {}, noop
  local challenge = { Name = "PerfectClearChallenge", EncounterType = "PerfectClear", LootDrops = {} }
  room.ChallengeEncounter = challenge
  local switch = { ObjectId = spawn("ChallengeSwitch01", 500, 0), Name = "ChallengeSwitch01", RewardType = "Health",
    CurrentValue = 7 }
  -- ChallengeEncounter.PlayerTookDamage is per seat: seat 2 was hit.
  Ctx.scoped(s, run, guest, function() challenge.PlayerTookDamage = true end)
  eq(challenge.PlayerTookDamage, nil, "seat 1's own value")
  -- Seat 2 (consolation) opens it: retail runs as seat 1, the normal reward.
  Ctx.scoped(s, run, guest, g.HandleChallengeLoot, switch, challenge)
  eq(switch.RewardType, "Health", "no consolation: a seat earned the normal reward")
  eq(#healed, 1, "one retail heal")
  eq(healed[1].unit, host, "the heal of the seat it ran as (1)")
  eq(healed[1].hero, host, "in seat 1's context")
  eq(healed[1].amount, 7, "the switch's value")
  local line = table.concat(game:RewardKindLines(), "\n")
  assert(line:find("rewardKinds decision=HandleChallengeLoot switch=" .. switch.ObjectId
    .. " kinds=1:Health,2:RoomRewardConsolationPrize drops=1:yes,2:none opener=2 runsAs=1 spawned=none", 1, true), line)
  -- Seat 1 (normal) opens one: retail as is, as the opener.
  local switch2 = { ObjectId = spawn("ChallengeSwitch01", 600, 0), Name = "ChallengeSwitch01", RewardType = "Health",
    CurrentValue = 5 }
  g.HandleChallengeLoot(switch2, challenge)
  eq(#healed, 2, "second heal")
  eq(healed[2].unit, host, "the opener")
  line = table.concat(game:RewardKindLines(), "\n")
  assert(line:find("switch=" .. switch2.ObjectId .. " kinds=1:Health,2:RoomRewardConsolationPrize drops=1:yes,2:none opener=1 runsAs=1", 1, true), line)
  room.ChallengeEncounter = nil
end)

check("Fields cage boon (SpawnRoomReward(room, ...)): locked while UseableOff, share after UseableOn, mainline pickup dialogue plays before opening", function()
  local StockReward = modules["hack/stock_reward.lua"]
  local talked = {}
  local savedPlay, savedRand, savedData, savedTraits = g.PlayTextLines, g.GetRandomEligibleTextLines, g.LootData.ApolloUpgrade, rawget(g, "TraitData")
  local apolloLines = { Name = "ApolloFirstPickUp" }
  g.LootData.ApolloUpgrade = {
    Name = "ApolloUpgrade", GodLoot = true, OnUsedFunctionName = "UseLoot", ManualRecordUse = true,
    UseText = "UseLoot", DestroyOnPickup = true,
    InteractTextLineSets = { ApolloFirstPickUp = apolloLines },
  }
  g.TraitData = { ApolloWeaponBoon = { Name = "ApolloWeaponBoon" } }
  local savedCalc, savedProc = rawget(g, "CalcNumLootChoices"), rawget(g, "GetProcessedTraitData")
  g.CalcNumLootChoices = function() return 1 end
  g.GetProcessedTraitData = function(args) return { Name = args.TraitName, Rarity = args.Rarity or "Common" } end
  g.SetTraitsOnLoot = function(loot)
    loot.UpgradeOptions = { { Type = "Trait", ItemName = "ApolloWeaponBoon", Rarity = "Common" } }
  end
  -- Spawn a Fields cage boon via retail SpawnRoomReward(room, ...)
  local origSpawn = g.SpawnRoomReward
  g.SpawnRoomReward = function(eventSource)
    local drop = g.CreateLoot({ Name = "ApolloUpgrade", SpawnPoint = host.ObjectId })
    g.MapState.RoomRequiredObjects[drop.ObjectId] = drop
    return drop
  end
  game:InstallHooks()
  local cageBoon = g.SpawnRoomReward(room)
  g.UseableOff({ Id = cageBoon.ObjectId })
  -- Locked in cage: not standing as a share yet
  eq(game:UseKind(cageBoon, game.roomLoad), "loot", "caged boon is not useable yet")
  -- Cage cleared: UseableOn makes it a share
  g.UseableOn({ Id = cageBoon.ObjectId })
  eq(game:UseKind(cageBoon, game.roomLoad), "share", "unlocked cage boon is a share")
  -- Mainline pickup dialogue runs via RunSeatEvent before opening seat 1's share
  g.GetRandomEligibleTextLines = function(src)
    if src == cageBoon and not g.GameState.TextLinesRecord then return apolloLines end
  end
  g.PlayTextLines = function(src, lines)
    talked[#talked + 1] = { src = src.Name, lines = lines.Name, seat = game:TalkActionSeat(), event = game:TalkActionEvent() }
    g.wait(0.2)
    g.GameState.TextLinesRecord = { [lines.Name] = true }
  end
  local r1, why1 = StockReward.take(game, 1, cageBoon.ObjectId)
  assert(r1 and r1:find("talking name=ApolloUpgrade lines=ApolloFirstPickUp", 1, true), tostring(r1 or why1))
  eq(g.GameState.UseRecord.ApolloUpgrade, nil, "RecordUse waits until PlayTextLines finishes")
  -- While dialogue plays, a second take is refused
  local rBusy, whyBusy = StockReward.take(game, 2, cageBoon.ObjectId)
  eq(rBusy, nil, "busy during pickup dialogue")
  assert(tostring(whyBusy):find("pickup dialogue in progress", 1, true), tostring(whyBusy))
  for _ = 1, 5 do tick(0.1) end
  eq(#talked, 1, "ApolloFirstPickUp ran once")
  eq(talked[1].seat, 1, "initiator is taking seat 1")
  eq(talked[1].event, true, "runs as seat event (no gather)")
  eq(g.GameState.TextLinesRecord.ApolloFirstPickUp, true, "ApolloFirstPickUp recorded")
  eq(g.GameState.UseRecord.ApolloUpgrade, 1, "RecordUse ran after PlayTextLines")
  -- After dialogue, seat 1's share is open and seat 2 opens immediately without replaying
  local _, lines1 = StockReward.list(game, 1)
  assert(table.concat(lines1, "\n"):find("id=" .. cageBoon.ObjectId .. " .*state=open", 1), table.concat(lines1, "\n"))
  local r2, why2 = StockReward.take(game, 2, cageBoon.ObjectId)
  assert(r2 and r2:find("opened name=ApolloUpgrade", 1, true), tostring(r2 or why2))
  eq(#talked, 1, "did not replay pickup dialogue for seat 2")
  eq(g.GameState.UseRecord.ApolloUpgrade, 1, "UseRecord not double-counted")
  g.PlayTextLines, g.GetRandomEligibleTextLines, g.LootData.ApolloUpgrade, g.TraitData, g.CalcNumLootChoices, g.GetProcessedTraitData, g.SpawnRoomReward = savedPlay, savedRand, savedData, savedTraits, savedCalc, savedProc, origSpawn
end)

check("B14 shared consumable pickup (2-seat and 4-seat): no BlankObstacle stand-in, Destroy/UseableOff intercepted until last seat", function()
  local savedSpawn, savedHasRes, savedPres, savedAddMaxHp, savedLastReward, savedExitsReady =
    g.SpawnObstacle, g.HasResources, g.ConsumableUsedPresentation, g.AddMaxHealth, run.LastReward, g.CheckRoomExitsReady
  local blankSpawns = 0
  g.SpawnObstacle = function(args)
    if args and args.Name == "BlankObstacle" then blankSpawns = blankSpawns + 1 end
    return savedSpawn(args)
  end
  g.HasResources = function() return true end
  g.ConsumableUsedPresentation = function() g.wait(0.1) end
  g.CheckRoomExitsReady = function() return false end
  g.MapState.ScreenEdgeIndicators = g.MapState.ScreenEdgeIndicators or {}
  local gained = {}
  g.AddMaxHealth = function(amount)
    local h = g.CurrentRun.Hero
    h.MaxHealth = h.MaxHealth + amount
    gained[#gained + 1] = { id = h.ObjectId, amount = amount }
  end

  -- 1. 2-seat partial pickup -> last seat pickup
  local drop2 = obstacle("MaxHealthDrop", 100, {
    OnUsedFunctionName = "UseConsumableItem", IgnorePurchase = true, AddMaxHealth = 25,
  })
  g.MapState.RoomRequiredObjects[drop2.ObjectId] = drop2
  room.Encounter.RewardsToRestore = { [drop2.ObjectId] = drop2 }
  local r1 = cli("use 1 " .. drop2.ObjectId)
  assert(r1:match("^OK use seat=1 target=" .. drop2.ObjectId .. " pickup name=MaxHealthDrop handler=UseConsumableItem seat=1 kept waiting=2"), r1)
  eq(blankSpawns, 0, "2-seat non-last pickup spawns zero BlankObstacle stand-ins")
  eq(g.MapState.RoomRequiredObjects[drop2.ObjectId], nil, "first claim releases RoomRequiredObjects")
  for _ = 1, 5 do tick(0.1) end
  eq(g.IdExists({ Id = drop2.ObjectId }), true, "object stays alive after seat 1 claim")
  eq(g.IsUseable({ Id = drop2.ObjectId }), true, "object stays useable after seat 1 claim")
  eq(g.MapState.ActiveObstacles[drop2.ObjectId], drop2, "ActiveObstacles restored for remaining seat")
  eq(room.Encounter.RewardsToRestore[drop2.ObjectId], drop2, "RewardsToRestore restored for remaining seat")
  eq(host.MaxHealth, 55, "seat 1 gained +25 max health")
  -- Seat 1 cannot pick up twice.
  assert(cli("use 1 " .. drop2.ObjectId):match("^ERR .*already%-taken seat=1"), "seat 1 duplicate claim refused")
  -- Seat 2 (last) picks up -> real Destroy & UseableOff pass through.
  local r2 = cli("use 2 " .. drop2.ObjectId)
  assert(r2:match("^OK use seat=2 target=" .. drop2.ObjectId .. " pickup name=MaxHealthDrop handler=UseConsumableItem seat=2 last waiting=none"), r2)
  for _ = 1, 5 do tick(0.1) end
  eq(blankSpawns, 0, "2-seat last pickup spawns zero BlankObstacle stand-ins")
  eq(guest.MaxHealth, 55, "seat 2 gained +25 max health")
  eq(g.IdExists({ Id = drop2.ObjectId }), false, "real object destroyed after last seat")
  eq(g.MapState.ActiveObstacles[drop2.ObjectId], nil, "ActiveObstacles cleared after last seat")
  eq(room.Encounter.RewardsToRestore[drop2.ObjectId], nil, "RewardsToRestore cleared after last seat")

  -- 2. 4-seat full progression: seats 1, 2, 3 kept; seat 4 destroys.
  local hero3, hero4 = hero(1000003, 120), hero(1000004, 140)
  assert(Session.join(session, "Seat3", 3) == 3 and Session.join(session, "Seat4", 4) == 4)
  local prevActor = env.rom.data.h2t_guest_actor
  env.rom.data.h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
    if seat == 3 then return { actor = hero3, id = hero3.ObjectId, load = 1 } end
    if seat == 4 then return { actor = hero4, id = hero4.ObjectId, load = 1 } end
  end
  game.guestInputs[3] = { seatId = 3, actor = hero3, id = hero3.ObjectId, hero = host, room = room, load = 1, slot = session.slots[3], session = session }
  game.guestInputs[4] = { seatId = 4, actor = hero4, id = hero4.ObjectId, hero = host, room = room, load = 1, slot = session.slots[4], session = session }
  game:RefreshSeatContext()

  local drop4 = obstacle("MaxHealthDrop", 100, {
    OnUsedFunctionName = "UseConsumableItem", IgnorePurchase = true, AddMaxHealth = 10,
  })
  g.MapState.RoomRequiredObjects[drop4.ObjectId] = drop4
  local s1 = cli("use 1 " .. drop4.ObjectId)
  assert(s1:find("seat=1 kept waiting=2,3,4", 1, true), s1)
  for _ = 1, 5 do tick(0.1) end
  eq(g.IdExists({ Id = drop4.ObjectId }), true, "4-seat alive after seat 1")
  eq(g.IsUseable({ Id = drop4.ObjectId }), true, "4-seat useable after seat 1")
  local s2 = cli("use 2 " .. drop4.ObjectId)
  assert(s2:find("seat=2 kept waiting=3,4", 1, true), s2)
  for _ = 1, 5 do tick(0.1) end
  eq(g.IdExists({ Id = drop4.ObjectId }), true, "4-seat alive after seat 2")
  eq(g.IsUseable({ Id = drop4.ObjectId }), true, "4-seat useable after seat 2")
  local s3 = cli("use 3 " .. drop4.ObjectId)
  assert(s3:find("seat=3 kept waiting=4", 1, true), s3)
  for _ = 1, 5 do tick(0.1) end
  eq(g.IdExists({ Id = drop4.ObjectId }), true, "4-seat alive after seat 3")
  eq(g.IsUseable({ Id = drop4.ObjectId }), true, "4-seat useable after seat 3")
  local s4 = cli("use 4 " .. drop4.ObjectId)
  assert(s4:find("seat=4 last waiting=none", 1, true), s4)
  for _ = 1, 5 do tick(0.1) end
  eq(g.IdExists({ Id = drop4.ObjectId }), false, "4-seat destroyed after seat 4")
  eq(g.MapState.ActiveObstacles[drop4.ObjectId], nil, "4-seat ActiveObstacles cleared after seat 4")
  eq(blankSpawns, 0, "4-seat sequence spawned zero BlankObstacle stand-ins")
  eq(hero3.MaxHealth, 40, "seat 3 gained +10 max health")
  eq(hero4.MaxHealth, 40, "seat 4 gained +10 max health")
  assert((game:UseState().intercepted or 0) >= 8, "Destroy/UseableOff interceptions counted")

  -- Restore 2-seat fixture state.
  Session.release(session, 3); Session.release(session, 4)
  session.slots[3], session.slots[4] = nil, nil
  game.guestInputs[3], game.guestInputs[4] = nil, nil
  env.rom.data.h2t_guest_actor = prevActor
  game:RefreshSeatContext()
  g.SpawnObstacle, g.HasResources, g.ConsumableUsedPresentation, g.AddMaxHealth, run.LastReward, g.CheckRoomExitsReady =
    savedSpawn, savedHasRes, savedPres, savedAddMaxHp, savedLastReward, savedExitsReady
end)

local s = game:SeatContext()
eq(s.n.leak or 0, 0, "leak")
eq(s.n.foreignWrite or 0, 0, "foreignWrite")
print(("seat_use: %d checks passed"):format(passed))
