-- Reproduce the frozen G261 pickup with the installed consumable and max-health callbacks.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end

local Session = import("protocol/session.lua")
local stock, base, frozen = assert(arg[1]), assert(arg[2]), assert(arg[3])
local function read(path)
  local file = assert(io.open(path, "r"))
  local data = file:read("*a")
  file:close()
  return data
end
local snapshot = read(frozen)
local failed = assert(snapshot:match("campaignAck=ra6165927683f4e2e80643e7a5ea42138[^\r\n]+"))
for _, field in ipairs({ "generation=261", "token=c9031", "key=MaxHealthDrop", "pressed=false", "distance=862",
  "reason=stock_target_unreachable" }) do assert(failed:find(field, 1, true), field) end
assert(not failed:find("sourceId=", 1, true))
local function section(file, first, nextFunction)
  local data = read(stock .. "/" .. file)
  return data:sub(assert(data:find(first, 1, true)), assert(data:find(nextFunction, 1, true)) - 1)
end
local use = section("InteractLogic.lua", "function UseConsumableItem(", "function GushMoney(")
local addHealth = section("RoomLogic.lua", "function AddMaxHealth(", "function AddMaxMana(")

local function fixture(legacy)
  local adapter = dofile(legacy and base or "tools/stages/campaign-actions.lua")
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 40000, Health = 8, MaxHealth = 30 }
  local party = { hero, { ObjectId = 1000001, Health = 14, MaxHealth = 30 },
    { ObjectId = 1000002, Health = 1, MaxHealth = 30 }, { ObjectId = 1000003, Health = 25, MaxHealth = 30 } }
  local points = { [40000] = { 7881.5625, 9267.5381 }, [1000001] = { 7395.7930, 9174.3711 },
    [1000002] = { 7476.4932, 9445.4063 }, [1000003] = { 7030.3848, 9335.6885 },
    [2000086] = { 7023, 9177 }, [560600] = { 7200, 9250 } }
  local heart = { ObjectId = 2000086, Name = "MaxHealthDrop", OnUsedFunctionName = "UseConsumableItem",
    ResourceCosts = { Money = 0 }, BaseResourceCosts = { Money = 0 }, ManualRecordUse = true, AddMaxHealth = 25 }
  local door = { ObjectId = 560600, Name = "OceanusExitDoor", OnUsedFunctionName = "AttemptUseDoor",
    Room = { Name = "G_Combat05" }, ReadyToUse = false }
  local room = { Name = "G_Combat04", RoomSetName = "G", Encounter = { Name = "ArachneCombatG", Completed = true } }
  local map = {}
  local run = { Hero = hero, CurrentRoom = room }
  local loadRoom = { room = room, name = room.Name, run = run, mapState = map }
  local movements, presses, calls, wallet, enabled, removed, unlocked = 0, 0, 0, 357, true, false, false
  local function noop() end
  local g = setmetatable({
    CurrentRun = run, SessionState = { MapLoads = 261 }, SessionMapState = map,
    MapState = { RoomRequiredObjects = { [heart.ObjectId] = heart }, ActiveObstacles = { [heart.ObjectId] = heart },
      OfferedExitDoors = { [door.ObjectId] = door } },
    ActiveEnemies = {}, GameState = { UseRecord = {}, Resources = { Money = wallet } },
    GetConfigOptionValue = function() return false end, GetUseTargetId = function() return -1 end,
    IdExists = function(args) return args.Id ~= heart.ObjectId or not removed end,
    IsUseable = function(args) return args.Id ~= heart.ObjectId or enabled end, IsAlive = function() return true end,
    GetResourceAmount = function(key) return key == "Money" and wallet or 0 end,
    HasResources = function(cost) return cost == nil or (cost.Money or 0) <= wallet end,
    IsGameStateEligible = function() return true end,
    GetTopScreen = function() end, AreScreensActive = function() return false end,
    thread = function(fn, ...) return fn(...) end, wait = noop, round = function(x) return x end,
    GetTotalHeroTraitValue = function(name) return name == "MaxHealthMultiplier" and 1 or 0 end,
    RecordUse = noop, RemoveStoreItem = noop, RecordConsumableItem = noop, ConsumableUsedPresentation = noop,
    RemoveScreenEdgeIndicator = noop, MaxHealthIncreaseText = noop, UpdateHealthUI = noop,
    SpendResources = function(cost) assert(cost == heart.ResourceCosts and cost.Money == 0); wallet = wallet - cost.Money end,
    UseableOff = function(args) assert(args.Id == heart.ObjectId); enabled = false end,
    Destroy = function(args) assert(args.Id == heart.ObjectId); removed = true end,
    GetProcessedTraitData = function(args)
      assert(args.Unit == hero and args.TraitName == "RoomRewardMaxHealthTrait")
      return { PropertyChanges = { {} } }
    end,
    AddTraitToHero = function(args) hero.MaxHealth = hero.MaxHealth + args.TraitData.PropertyChanges[1].ChangeValue end,
    AttemptUseDoor = noop, CheckSpecialDoorRequirement = noop,
  }, { __index = _G })
  rom = { game = g }
  g.CheckRoomExitsReady = function(r) return r == room and next(g.MapState.RoomRequiredObjects) == nil end
  g.UnlockRoomExits = function(r, scope)
    assert(r == run and scope == room and removed)
    unlocked, door.ReadyToUse = true, true
  end
  g.GetDistance = function(args)
    local p, q = points[args.Id], points[args.DestinationId]
    return math.sqrt((p[1] - q[1])^2 + (p[2] - q[2])^2)
  end
  assert(load(use .. addHealth, "installed UseConsumableItem and AddMaxHealth", "t", g))()
  local nativeUse = g.UseConsumableItem
  g.UseConsumableItem = function(object, args, actor)
    assert(object == heart and actor == party[4] and movements > 0)
    local p, q = points[actor.ObjectId], points[heart.ObjectId]
    assert(math.sqrt((p[1] - q[1])^2 + (p[2] - q[2] + 40)^2) <= 180)
    calls = calls + 1
    return nativeUse(object, args, actor)
  end
  local game = { session = session, hostSeat = 1, guestInputs = {},
    ActiveRoom = function() return room end, LoadedRoom = function() return loadRoom end,
    NightStatus = function() return { phase = "active", generation = 22, roomId = 261 } end,
    InputAllowed = function() return true end, PrimaryAlive = function() return true end,
    BindHero = function(_, seat) return party[seat].ObjectId end,
    BoundGuestUnit = function(_, seat) return party[seat] end,
    ReadActors = function() return { enemies = {} } end,
    location = function(_, id) return table.unpack(points[id]) end }
  for seat = 2, 4 do
    local slot, actor = session.slots[seat], party[seat]
    game.guestInputs[seat] = { seatId = seat, session = session, slot = slot, ready = true, actor = actor,
      id = actor.ObjectId, connectionGeneration = slot.connectionGeneration, hero = hero, run = run,
      room = room, load = 261 }
  end
  function game:SubmitInput(_, seat, sample)
    if sample.buttons ~= 0 then presses = presses + 1 end
    if seat == 4 and (sample.moveX ~= 0 or sample.moveY ~= 0) then
      local point = points[1000003]
      point[1], point[2] = point[1] + 30 * sample.moveX, point[2] + 30 * sample.moveY
      movements = movements + 1
    end
    return true
  end
  local function publish()
    local report, rows = {}, {}
    adapter.write({ write = function(_, ...) report[#report + 1] = table.concat({...}) end }, game)
    for line in table.concat(report):gmatch("[^\n]+") do
      local row = {}
      for key, value in line:gmatch("(%w+)=([^%s]+)") do row[key] = value end
      rows[#rows + 1] = row
    end
    return rows
  end
  local function find(rows, key, value)
    for _, row in ipairs(rows) do if row[key] == value then return row end end
  end
  local function submit(id, action)
    return adapter.submit(game, "campaign", { "env", "campaign", id, "261", action.campaignOffer })
  end
  local old
  if legacy then
    assert(submit("old", assert(find(publish(), "purpose", "maxHealthPickup"))))
    for _ = 1, 782 do publish() end
    old = assert(find(publish(), "campaignAck", "old"))
    assert(old.reason == "stock_target_unreachable" and old.pressed == "false" and calls == 0)
    adapter = dofile("tools/stages/campaign-actions.lua")
  end
  local rows = publish()
  local offer = assert(find(rows, "purpose", "maxHealthPickup"))
  assert(offer.lootNavigation == "stock_use" and offer.useActor == "1000003" and offer.useSeat == "4"
    and offer.healthActor == "40000" and offer.healthSeat == "1" and offer.stockOffsetY == "-40"
    and offer.stockRange == "180" and offer.distance == "198" and offer.cost == "Money/0")
  if legacy then
    local proof = assert(find(rows, "campaignFact", "requiredLootRetry"))
    assert(proof.key == "old" and proof.id == offer.id and proof.maxHp == "30" and proof.money == "357"
      and offer.requiredLootRetry == "old" and proof.healthRecovery == "unpressed_approach")
  else
    assert(not offer.requiredLootRetry and not offer.healthRecovery)
  end
  assert(not find(rows, "destination", "G_Combat05"))
  assert(submit("pickup", offer))
  assert(find(publish(), "campaignAck", "pickup").dispatched == "false" and movements == 1 and calls == 0)
  for _ = 1, 4 do rows = publish() end
  local ack = assert(find(rows, "campaignAck", "pickup"))
  assert(ack.state == "completed" and ack.reason == "stock_max_health_pickup_observed"
    and ack.pressed == "false" and ack.dispatched == "true" and tonumber(ack.distance) <= 180
    and ack.healthActor == "40000" and ack.useActor == "1000003" and ack.sourceId == "2000086"
    and ack.handlerObserved == "UseConsumableItem" and ack.itemRemoved == "true" and ack.requiredCleared == "true"
    and ack.maxHpBefore == "30" and ack.maxHpAfter == "55" and ack.addMaxHealth == "25"
    and ack.moneyBefore == "357" and ack.moneyAfter == "357" and ack.requiredLootRetry == offer.requiredLootRetry)
  assert(hero.MaxHealth == 55 and party[4].MaxHealth == 30 and unlocked and calls == 1 and presses == 0)
  assert(find(rows, "destination", "G_Combat05") and not submit("duplicate", offer))
  if old then
    local retained = assert(find(rows, "campaignAck", "old"))
    for key, value in pairs(old) do assert(retained[key] == value) end
  end
end

fixture(false)
fixture(true)
print("ok G261 original consumable and AddMaxHealth credit the primary from an in-range guest")
