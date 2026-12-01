-- Run with texlua tests/campaign_teleport.lua <installed scripts> [G299 frozen frame] [old adapter] [G309 ledger].
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
local Session = import("protocol/session.lua")
local Game = import("hack/game.lua")
local stock, archive = assert(arg[1]), arg[2]
local previous, campLedger = arg[3], arg[4]
local function read(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end
local template = read(stock .. "/RoomLogic.lua")
local useDoor = assert(template:match("(function AttemptUseDoor%b().-)function CheckSpecialDoorRequirement"))
local switchRoom = assert(read(stock .. "/DeathLoopLogic.lua"):match(
  "(function DeathAreaSwitchRoom%b().-)function SetupCamera"))
assert(read(stock .. "/RoomPresentation.lua"):find("OnlyIfDestinationExits = true", 1, true))
if archive then
  local frame = read(archive)
  local offer = assert(frame:match("campaignOffer=c10296 [^\r\n]+"))
  assert(offer:find("distance=2481", 1, true) and offer:find("id=558528", 1, true))
  assert(offer:find("destination=G_Combat20", 1, true))
end
if campLedger then
  local frame = read(campLedger)
  assert(frame:find("campaignOffer=c10933 ", 1, true) and frame:find("id=391697", 1, true))
  assert(frame:find("distance=5683", 1, true) and frame:find("heroDead=true", 1, true))
  assert(frame:find("r119dc84753594c969eaa782c4c45518a", 1, true))
  assert(frame:find("pressed=false", 1, true) and frame:find("action_scope_changed", 1, true))
end

local function fixture(case)
  local oldHub = case == "hub_old"
  local hub = case:match("^hub") ~= nil
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  local farewell = case == "farewell"
  if farewell then config.stageName, config.stageMap = "EndingCredits", "I_DeathAreaRestored" end
  local cauldron = case == "cauldron"
  if cauldron then config.stageName, config.stageMap, config.stageCauldron = "Hub_Main", "Hub_Main", true end
  local campaign = dofile(oldHub and previous or "tools/stages/campaign-actions.lua")
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 40000, Health = 17, MaxHealth = 30 }
  local room = { Name = "G_Intro", Encounter = { Name = "Empty", Completed = true } }
  local destination = { Name = "G_Combat20" }
  local door = { Name = "OceanusExitDoor", ObjectId = 558528, Room = destination, ReadyToUse = true,
    OnUseEvents = {{ FunctionName = "AttemptUseDoor" }} }
  local item = { Name = "MetaCurrencyDrop", ObjectId = 2000041, OnUsedFunctionName = "UseConsumableItem",
    AddResources = { MetaCurrency = 5 } }
  local npc = { Name = "NPC_Arachne_01", ObjectId = 557839, OnUsedFunctionName = "UseNPC",
    NextInteractLines = { Name = "ArachneAboutHecate01" } }
  local survivor = case == "survivor"
  local wideItem = case == "wide_item"
  local collecting = case == "item" or wideItem or survivor
  local talking = case == "npc" or farewell
  local actor = survivor and { ObjectId = 1000009, Health = 1, MaxHealth = 30 } or hero
  local actorSeat = survivor and 4 or 1
  if survivor then hero.Health = 0 end
  local pot = { Name = "GhostAdmin", ObjectId = 558175, OnUsedFunctionName = "UseGhostAdmin" }
  local target = cauldron and pot or collecting and item or talking and npc or door
  local targetX, targetY = 2124, 13943
  local wide = case == "wide_door" or case == "wide_blocked" or wideItem
  if wideItem then
    item.InteractDistance = 200
  elseif wide then
    door.Name, door.ObjectId = "FieldsBossExitDoor", 625989
    targetX, targetY = 8452, 8660
  end
  local generation = hub and 309 or 299
  if farewell then
    room.Name, room.Encounter.Name = config.stageMap, "H2TCreditsFarewell"
    npc.Name, npc.ObjectId, npc.NextInteractLines.Name = "NPC_Selene_01", 774367, "SeleneTrueEnding01"
    targetX, targetY = 7627, 5925
  end
  if cauldron then
    room.Name, room.Encounter, targetX, targetY = "Hub_Main", nil, 6212, 9275
  end
  if hub then
    hero.Health, hero.IsDead = 30, true
    room.Name, room.Encounter, destination.Name = "Hub_Main", nil, "Hub_PreRun"
    door.Name, door.ObjectId, door.OnUseEvents = "PreRunExit", 391697, nil
    door.AutoActivate, door.OnUsedFunctionName = true, "DeathAreaSwitchRoom"
    door.OnUsedFunctionArgs = { Name = destination.Name }
    door.InteractOffsetX, door.InteractOffsetY, door.InteractDistance = 45, 135, 320
    targetX, targetY = 7778, 10755
  end
  local mapState = { ActiveUseTarget = target } -- A stale modeled focus alone must not press from far away.
  local run = { Hero = hero, CurrentRoom = room }
  local loaded = { name = room.Name, room = room, generation = generation, mapState = mapState }
  local g = setmetatable({ CurrentRun = run, SessionMapState = mapState, SessionState = { MapLoads = generation },
    MapState = { RoomRequiredObjects = target ~= door and { [target.ObjectId] = target } or {},
      OfferedExitDoors = target == door and { [door.ObjectId] = door } or {} },
    ActiveEnemies = {}, GameState = { UseRecord = {}, Resources = {} },
    RoomData = { BaseRoom = {} }, _worldTime = 0 }, { __index = _G })
  rom = { game = g }
  if wideItem then
    g.MapState.ActiveObstacles, g.MapState.RoomRequiredObjects = { [item.ObjectId] = item }, {}
  end
  if farewell then
    g.ActiveEnemies[npc.ObjectId] = npc
    g.GetIds = function() return {} end
    g.GetIdsByType = function(args) return args.Name == npc.Name and { npc.ObjectId } or {} end
  end
  if hub then
    g.CurrentHubRoom, g.HubRoomData = room, { [room.Name] = room, [destination.Name] = destination }
    g.MapState.ActiveObstacles, g.MapState.OfferedExitDoors = { [door.ObjectId] = door }, nil
    g.SessionState.InFlashback = true
  end
  local x, y, nativeFocus = 4555.6821289062, 14439.319335938, -1
  if cauldron then
    x, y = 7583.7705078125, 10542.986328125
    g.CurrentHubRoom, g.MapState.ActiveObstacles, g.MapState.RoomRequiredObjects = room, { [pot.ObjectId] = pot }, {}
    g.GameState.RunHistory, g.GameState.WorldUpgrades, g.GameState.WorldUpgradesAdded, run.WorldUpgradesAdded = {}, {}, {}, {}
  end
  if hub then x, y = targetX - 5683, targetY end
  if case == "near" then x, y, nativeFocus = targetX + 50, targetY, target.ObjectId end
  local teleports, presses, stockUses, probes = 0, 0, 0, 0
  local function noop() end
  for _, name in ipairs({"SetPlayerInvulnerable", "SetPlayerVulnerable", "AddTimerBlock", "RemoveTimerBlock", "PlaySound",
    "AddInputBlock", "RemoveInputBlock", "UseableOff", "ClearEffect", "LeaveHubRoomPresentation"}) do
    g[name] = noop
  end
  g.ShallowCopyTable = function(tbl) return tbl end
  local nativeAlive = true
  g.IsAlive = function(args) return nativeAlive and (args.Id == hero.ObjectId or args.Id == actor.ObjectId) end
  g.GetConfigOptionValue = function() return false end
  g.IdExists = function(args) return args.Id == hero.ObjectId or args.Id == actor.ObjectId or args.Id == target.ObjectId end
  g.IsUseable = function(args) return args.Id == target.ObjectId and stockUses == 0 end
  g.GetUseTargetId = function() return nativeFocus end
  if wide then
    g.GetInteractDataValue = function(args)
      assert(args.Id == target.ObjectId)
      return ({ Distance = 200, OffsetX = -50, OffsetY = -20 })[args.Property]
    end
  end
  g.GetDistance = function() return math.sqrt((x - targetX)^2 + (y - targetY)^2) end
  g.GetResourceAmount = function(name) return g.GameState.Resources[name] or 0 end
  g.CheckRoomExitsReady = function(active) return active == room end
  g.CheckSpecialDoorRequirement = noop
  g.IsLocationBlocked = function(args)
    assert(args.Id == actor.ObjectId and args.CheckUnits)
    if wide then
      local dx, dy = x + args.OffsetX - (targetX - 50), y + args.OffsetY - (targetY - 20)
      local radius = math.sqrt(dx * dx + dy * dy)
      assert(radius < 200)
      return case == "wide_blocked" or radius < 155
    end
    assert(math.abs(x + args.OffsetX - targetX - (door.InteractOffsetX or 0)) <= 65)
    assert(math.abs(y + args.OffsetY - targetY - (door.InteractOffsetY or 0)) <= 65)
    probes = probes + 1
    return case == "blocked" or probes == 1
  end
  g.LoadMap = function(args)
    assert(args.Name == destination.Name)
    stockUses = stockUses + 1
  end
  assert(load(switchRoom, "installed DeathAreaSwitchRoom", "t", g))()
  g.Teleport = function(args)
    assert(args.Id == actor.ObjectId and args.DestinationId == target.ObjectId and args.OnlyIfDestinationExits)
    x, y = targetX + args.OffsetX, targetY + args.OffsetY
    nativeFocus = target.ObjectId
    teleports = teleports + 1
  end
  g.LeaveRoom = function(actualRun, actualDoor)
    assert(actualRun == run and actualDoor == door and door.InUse)
    stockUses, room.Leaving = stockUses + 1, true
  end
  g.UseConsumableItem = function(actual, _, user)
    assert(actual == item and user == actor)
    stockUses = stockUses + 1
    g.MapState.RoomRequiredObjects[item.ObjectId] = nil
    g.GameState.UseRecord[item.Name], g.GameState.Resources.MetaCurrency = 1, 5
  end
  g.UseNPC = function(actual, _, user)
    assert(actual == npc and user == hero)
    stockUses = stockUses + 1
    g.MapState.RoomRequiredObjects[npc.ObjectId] = nil
    g.GameState.UseRecord[npc.Name] = 1
  end
  if cauldron then
    local raw = read(stock .. "/GhostAdminLogic.lua")
    local use = assert(raw:match("(function UseGhostAdmin%b().-)function OpenGhostAdminScreen"))
    g.thread, g.SetThreadWait, g.StopStatusAnimation, g.UseableOn = noop, noop, noop, noop
    g.OpenGhostAdminScreen = function(source)
      assert(source == pot and nativeFocus == pot.ObjectId and presses == 1)
      stockUses = stockUses + 1
    end
    assert(load(use, "installed UseGhostAdmin", "t", g))()
  end
  assert(load(useDoor, "installed AttemptUseDoor", "t", g))()
  local bound = true
  local game = { session = session, hostSeat = 1, ActiveRoom = function() return loaded.room end,
    LoadedRoom = function() return loaded end,
    NightStatus = function() return { phase = hub and "retired" or "active", generation = hub and 25 or 24,
      roomId = loaded.generation } end,
    InputAllowed = function() return true end, PrimaryAlive = hub and Game.PrimaryAlive or function() return not survivor end,
    ReadActors = function() return { enemies = {} } end,
    BindHero = function(_, seat)
      if bound then return seat == actorSeat and actor.ObjectId or seat == 1 and hero.ObjectId end
    end,
    BoundGuestUnit = function(_, seat) return survivor and seat == actorSeat and actor or nil end,
    location = function(_, id) if id == actor.ObjectId then return x, y end return targetX, targetY end }
  if cauldron then game.InputAllowed = function() return stockUses == 0 end end
  if survivor then
    local entry = { object = item, handler = item.OnUsedFunctionName }
    local lease = { seat = actorSeat, actor = actor, slot = session.slots[actorSeat], range = 180,
      targets = { [item.ObjectId] = entry } }
    game.CampaignPrimaryDown = function() return true end
    game.CampaignSurvivorUse = function() return lease end
    game.UseWhilePrimaryDown = function(_, seat, id, original)
      assert(seat == actorSeat and id == item.ObjectId and original == lease and nativeFocus == id)
      lease.dispatched = true
      g.UseConsumableItem(item, nil, actor)
      return true
    end
  end
  function game:SubmitInput(_, seat, input)
    assert(seat == actorSeat and input.moveX == 0 and input.moveY == 0)
    if input.buttons == 16 then
      assert(not survivor)
      assert(nativeFocus == target.ObjectId and (wide or g.GetDistance() <= 65))
      presses = presses + 1
      if cauldron then g.UseGhostAdmin(target, {})
      elseif collecting then g.UseConsumableItem(target, nil, hero)
      elseif talking then g.UseNPC(target, nil, hero)
      else g.AttemptUseDoor(target) end
    end
    return true
  end
  local function publish()
    local parts = {}
    campaign.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
    return table.concat(parts)
  end
  local published = publish()
  if wide then
    assert(published:find("range=200", 1, true) and published:find("offsetX=-50", 1, true)
      and published:find("offsetY=-20", 1, true))
  end
  local scope = cauldron and "cauldron" or "campaign"
  local token = assert(published:match(scope .. "Offer=(%w+)"))
  assert(campaign.submit(game, scope, {"env", scope, "interaction", tostring(generation), token}))
  if case == "hub_killing" then mapState.HandlingDeath = true end
  if case == "hub_unbound" then bound = false end
  if case == "hub_dead" then nativeAlive = false end
  if case == "hub_zero" then hero.Health = 0 end
  local rows = publish()
  if hub and case ~= "hub" then
    assert(teleports == 0 and presses == 0 and stockUses == 0, case)
    assert(rows:find("pressed=false", 1, true), case)
    if oldHub then
      assert(rows:find("reason=action_scope_changed", 1, true) and rows:find("step=0", 1, true))
    end
    return
  end
  if case == "blocked" or case == "wide_blocked" then
    assert(rows:find("stock_target_unreachable", 1, true) and rows:find("pressed=false", 1, true))
    assert(teleports == 0 and presses == 0 and stockUses == 0)
    return
  end
  assert(presses == 0 and stockUses == 0)
  assert(teleports == (case == "near" and 0 or 1), case .. "\n" .. rows)
  if teleports > 0 then
    assert(rows:find("approachMethod=stock_teleport", 1, true))
    assert(not rows:find("pressed=true", 1, true))
  end
  if hub then
    -- Native AutoActivate fires after local placement. The campaign submits no Use input.
    assert(hero.IsDead and stockUses == 0)
    g.DeathAreaSwitchRoom(door, door.OnUsedFunctionArgs)
    rows = publish()
    assert(stockUses == 1 and presses == 0 and not rows:find("stock_auto_transition_observed", 1, true))
    g.CurrentHubRoom, g.SessionMapState, g.SessionState.MapLoads = destination, {}, generation + 1
    loaded = { name = destination.Name, room = destination, generation = generation + 1, mapState = g.SessionMapState }
    rows = publish()
    assert(rows:find("stock_auto_transition_observed", 1, true) and rows:find("arrivedGeneration=310", 1, true))
    assert(rows:find("pressed=false", 1, true) and rows:find("departureObserved=true", 1, true))
    return
  end
  for _ = 1, 4 do rows = publish() end
  assert(presses == (survivor and 0 or 1) and stockUses == 1)
  if cauldron then
    local ack = assert(rows:match("cauldronAck=interaction [^\r\n]+"))
    for _, field in ipairs({"reason=stock_use_observed", "handlerObserved=UseGhostAdmin", "sourceId=558175",
        "sourceName=GhostAdmin", "pressed=true", "teleportActor=40000"}) do assert(ack:find(field, 1, true), ack) end
    assert(teleports == 1 and probes >= 1)
    return
  end
  if survivor then
    assert(rows:find("stock_required_use_observed", 1, true))
    assert(rows:find("teleportActor=1000009", 1, true) and rows:find("pressed=false", 1, true))
    assert(rows:find("dispatched=true", 1, true) and hero.Health == 0)
    return
  end
  if collecting then
    assert(rows:find("stock_use_observed", 1, true) and rows:find("pressed=true", 1, true))
    assert(g.GameState.Resources.MetaCurrency == 5)
    return
  end
  if talking then
    assert(rows:find("stock_use_observed", 1, true) and rows:find("pressed=true", 1, true))
    assert(g.GameState.UseRecord[npc.Name] == 1)
    return
  end
  assert(not rows:find("stock_exit_arrival_observed", 1, true))
  run.CurrentRoom = destination
  g.SessionMapState, g.SessionState.MapLoads = {}, 300
  loaded = { name = destination.Name, room = destination, generation = 300, mapState = g.SessionMapState }
  rows = publish()
  assert(rows:find("stock_exit_arrival_observed", 1, true) and rows:find("arrivedGeneration=300", 1, true))
  assert(rows:find("destination=G_Combat20", 1, true) and rows:find("pressed=true", 1, true))
end

for _, case in ipairs({"door", "blocked", "wide_door", "wide_blocked", "wide_item", "near", "item", "npc", "farewell", "cauldron", "survivor",
    "hub", "hub_killing", "hub_unbound", "hub_dead", "hub_zero"}) do fixture(case) end
if previous then fixture("hub_old") end
print("ok Campaign teleport positions the original actor, then stock Use and adjacent arrival remain distinct")
