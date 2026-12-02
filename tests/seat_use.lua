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

local config = { seatContext = "on", exitVoteSeconds = 30 }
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
  -- Seat 1's input is neutral while blocked.
  local before = game:UseState().frozenInputs
  game:SubmitInput(1, 1, { moveX = 1, moveY = 0, buttons = 0 })
  eq(game:UseState().frozenInputs, before + 1, "seat 1 input neutralized")
  eq(game:UseState().blockedBy.cutscene, 1, "counted by reason")
  -- snap2 carries it (blk), and the message validates.
  local Messages = modules["protocol/messages.lua"]
  local snap = Messages.snap2(3, 0.15, nil, { 0, 0 }, {}, { false, false }, { false, false }, { "cutscene", "cutscene" })
  eq(Messages.validSnap2(snap), true, "snap2 with blk")
  snap.blk = { "dancing", false }
  eq(Messages.validSnap2(snap), false, "unknown block reason")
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
  -- The input route's Use press reaches the same function.
  game:SubmitInput(1, 2, { moveX = 0, moveY = 0, buttons = 0 })
  eq(game:UseState().requests[2].target, "press", "a CLI press recorded")
end)

check("D062 loot (hammer, pom ...): each seat gets its own retail pickup; retail RespawnAfterUse leaves a copy that does not hold the exits", function()
  local loot = { Name = "WeaponUpgrade", OnUsedFunctionName = "UseLoot", UseText = "UseLoot" }
  g.LootData.WeaponUpgrade = loot
  local first = g.CreateLoot({ Name = "WeaponUpgrade", SpawnPoint = host.ObjectId })
  eq(g.MapState.RoomRequiredObjects[first.ObjectId], first, "retail: the reward holds the room")
  eq(g.LootObjects[first.ObjectId], first, "loot registered")
  local reply = cli("use 1 " .. first.ObjectId)
  assert(reply:match("pickup name=WeaponUpgrade handler=UseLoot seat=1 kept waiting=2"), reply)
  for _ = 1, 5 do tick(0.1) end
  eq(#menus, 1, "seat 1's retail menu")
  eq(menus[1].hero, host, "seat 1's menu in its context")
  local record = modules["gameplay/shares.lua"].find(game.roomLoad, first.ObjectId)
  eq(record.share, "pickup", "one share record kind")
  local copy = record.object
  assert(copy ~= first and copy.ObjectId ~= first.ObjectId, "retail left a copy")
  eq(record.copies, 1, "one copy")
  eq(g.MapState.RoomRequiredObjects[copy.ObjectId], nil, "the copy does not hold the room")
  eq(copy.UpgradeOptions, nil, "the copy rolls on pickup")
  eq(copy.RespawnAfterUse, nil, "the copy keeps the original's respawn setting")
  assert(cli("use 1 " .. copy.ObjectId):match("^ERR .*already%-taken"), "seat 1 twice")
  reply = cli("use 2 " .. copy.ObjectId)
  assert(reply:match("pickup name=WeaponUpgrade handler=UseLoot seat=2 last waiting=none"), reply)
  for _ = 1, 5 do tick(0.1) end
  eq(#menus, 2, "seat 2's retail menu")
  eq(menus[2].hero, guest, "seat 2's menu in its context")
  eq(record.copies, 1, "the last seat leaves no copy")
  local lines = table.concat(game:UseLines(), "\n")
  assert(lines:find("share share=pickup kind=WeaponUpgrade id=" .. first.ObjectId .. " first=" .. first.ObjectId .. " object=" .. copy.ObjectId
    .. " taken=1,2 firstClaim=1 copies=1", 1, true), lines)
end)

check("D061-1 ship's wheel: a use starts the cross-room vote; the decision runs the retail wheel as the initiator", function()
  local ran = {}
  local forward = g.UseShipWheelForward
  g.UseShipWheelForward = function(wheel) ran[#ran + 1] = g.CurrentRun.Hero; return forward(wheel) end
  g.HasRoomRequiredObject = function() return false end
  g.ShipWheelEnd = function() ran.ended = g.CurrentRun.Hero end
  local wheel = obstacle("ShipsSteeringWheel", 300, { OnUseEvents = { { FunctionName = "UseShipWheelForward" } } })
  eq(game:ShipWheel(), wheel.ObjectId, "the room's useable wheel (exported for the test package's room clear)")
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
  local testEnv = setmetatable({ rom = env.rom, config = env.config }, { __index = env })
  local testModules = {}
  function testEnv.import(path)
    local file = path:match("^test/(.*)$")
    if not file then return env.import(path) end
    if not testModules[path] then testModules[path] = assert(loadfile("tools/testpkg/" .. file, "t", testEnv))() end
    return testModules[path]
  end
  local Authority = testEnv.import("test/authority.lua")
  local reply = Authority.env({ session = session }, { "env", "wheel", "req=w1" }, { game = game })
  assert(reply:match("^OK env wheel used=" .. wheel.ObjectId .. " seat=1 task=%d+ req=w1$"), reply)
  for _ = 1, 10 do tick(0.1) end
  eq(ran[1], host, "the retail wheel ran as the representative seat (1)")
  reply = Authority.env({ session = session }, { "env", "wheel" }, { game = game })
  eq(reply, "ERR env wheel no useable ship wheel", "no wheel left")
  g.UseShipWheelForward = forward
end)

check("NPC: the retail UseNPC runs in the user's context", function()
  local talked = {}
  g.UseNPC = function(npc, args, user) talked[#talked + 1] = { hero = g.CurrentRun.Hero, user = user } end
  local id = spawn("NPC_Test_01", 2100, 0)
  local npc = { ObjectId = id, Name = "NPC_Test_01", OnUsedFunctionName = "UseNPC" }
  g.ActiveEnemies[id] = npc
  assert(cli("use 2 NPC_Test_01"):match("^OK use seat=2 target=NPC_Test_01 object name=NPC_Test_01"), "npc use")
  eq(talked[1].hero, guest, "UseNPC as seat 2")
  eq(talked[1].user, guest, "user seat 2")
  local list = cli("use list 2")
  assert(list:find("name=NPC_Test_01 kind=object handler=UseNPC", 1, true), list)
end)

local s = game:SeatContext()
eq(s.n.leak or 0, 0, "leak")
eq(s.n.foreignWrite or 0, 0, "foreignWrite")
print(("seat_use: %d checks passed"):format(passed))
