-- G239 reload and first-use coverage using the installed stock pickup callbacks.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end

local Session = import("protocol/session.lua")
local stock, previousAdapter, frozen = assert(arg[1]), assert(arg[2]), assert(arg[3])
local function read(path)
  local file = assert(io.open(path, "r"))
  local contents = file:read("*a")
  file:close()
  return contents
end

local snapshot = read(frozen)
local prior = assert(snapshot:match("campaignAck=r1dbc09b43bc241b7bad0668de3df319c[^\r\n]*"))
for _, field in ipairs({ "generation=239", "token=c8329", "key=HestiaUpgrade", "pressed=true",
  "focus=2000031", "nativeFocus=-1", "distance=1105", "reason=stock_pickup_source_unconfirmed" }) do
  assert(prior:find(field, 1, true), field)
end
assert(not prior:find("sourceId=", 1, true))
assert(snapshot:find("required=1", 1, true) and snapshot:find("focusedKey=HestiaUpgrade", 1, true))

local source = read(stock .. "/InteractLogic.lua")
local pickup = source:sub(assert(source:find("function UseLoot(", 1, true)),
  assert(source:find("function UseHealthFountain(", 1, true)) - 1)
assert(read(stock .. "/LootData_Hestia.lua"):find("GodLoot = true", 1, true))
assert(read(stock .. "/LootData.lua"):find("GoldConversionEligible = true", 1, true))
local choiceScript = read(stock .. "/UpgradeChoiceLogic.lua")
local selectTrial = choiceScript:sub(assert(choiceScript:find("function HandleUpgradeChoiceSelection(", 1, true)),
  assert(choiceScript:find("function CloseUpgradeChoiceScreen(", 1, true)) - 1)

local function find(rows, field, value)
  for _, row in ipairs(rows) do if row[field] == value then return row end end
end

local function fixture(legacy, mapName, trial)
  local base = trial and assert(arg[5], "pass the pre-fix TrialUpgrade adapter") or previousAdapter
  local adapter = dofile(legacy and base or "tools/stages/campaign-actions.lua")
  local generation, night, initialDistance = trial and 253 or 239, trial and 22 or 21, trial and 1308 or 1105
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 40000, UntargetableFlags = {}, Traits = {}, TraitDictionary = {} }
  local room = { Name = mapName or "F_PreBoss01",
    Encounter = { Name = mapName and "GeneratedF" or "Shop", Completed = true } }
  local loot = { ObjectId = 2000031, Name = "HestiaUpgrade", OnUsedFunctionName = "UseLoot",
    GodLoot = true, GoldConversionEligible = true, ManualRecordUse = true }
  if trial then
    room.Name, room.Encounter.Name = "Chaos_01", "Empty_Chaos"
    loot.ObjectId, loot.Name, loot.GodLoot, loot.TransformingTraits = 2000041, "TrialUpgrade", false, true
    loot.DestroyOnPickup = true
    loot.UpgradeOptions = {
      { Type = "TransformingTrait", ItemName = "ChaosWeaponBlessing", SecondaryItemName = "ChaosSpeedCurse" },
    }
  end
  local door = { ObjectId = 560574, Name = "ErebusExitDoor", OnUsedFunctionName = "AttemptUseDoor",
    ReadyToUse = true, Room = { Name = mapName and "G_Combat03" or "F_Boss01" } }
  local map = { ActiveUseTarget = loot }
  local position, nativeFocus, presses, callbacks = 0, -1, 0, 0
  local screen, waiter, disabled, departed, removed, worker
  local function noop() end
  local g = setmetatable({
    CurrentRun = { Hero = hero, CurrentRoom = room, LootTypeHistory = {}, LootBiomeRecord = {}, PickedTraits = {} },
    SessionMapState = map, SessionState = { MapLoads = generation }, ActiveEnemies = {},
    MapState = { RoomRequiredObjects = { [loot.ObjectId] = loot }, OfferedExitDoors = { [door.ObjectId] = door } },
    LootObjects = { [loot.ObjectId] = loot },
    GameState = { UseRecord = {}, Resources = { Money = trial and 271 or 248 }, TextLinesRecord = {}, LootPickups = {} },
    ActiveScreens = {}, ScreenAnchors = {},
    GetTopScreen = function() return screen end, AreScreensActive = function() return screen ~= nil end,
    HasWaitUntil = function(event) return event == waiter end, GetUseTargetId = function() return nativeFocus end,
    IdExists = function(args) return args.Id ~= loot.ObjectId or not removed end,
    IsUseable = function(args) return args.Id ~= loot.ObjectId or not disabled end,
    GetDistance = function() return math.abs(initialDistance - position) end, GetConfigOptionValue = function() return false end,
    GetResourceAmount = function(name) return rom.game.GameState.Resources[name] or 0 end,
    IsGameStateEligible = function(_, rules) return rules.allowed == true end,
    HasResourceCost = function(costs) return costs and (costs.Money or 0) > 0 end,
    HasResources = function() return true end,
    CheckSpecialDoorRequirement = noop,
    SpendResources = function() error("a free native pickup cannot debit") end,
    ShallowCopyTable = function(t) return t end,
    AddInputBlock = noop, RemoveInputBlock = noop, AddTimerBlock = noop, RemoveTimerBlock = noop,
    SetPlayerInvulnerable = noop, SetPlayerVulnerable = noop, AddPlayerImmuneToForce = noop,
    RemovePlayerImmuneToForce = noop, PlayInteractAnimation = noop, LootPickupPresentation = noop,
    GodLootPickupPresentation = noop,
    RecordUse = function(_, name) local uses = rom.game.GameState.UseRecord; uses[name] = (uses[name] or 0) + 1 end,
    UseableOff = function(args) assert(args.Id == loot.ObjectId); disabled = true end,
    OpenUpgradeChoiceMenu = function(object)
      assert(object == loot and object.GoldConversionEligible == false)
      screen = { Name = "UpgradeChoice", Source = object, KeepOpen = true }
      rom.game.ActiveScreens.UpgradeChoice, rom.game.ScreenAnchors.ChoiceScreen = screen, screen
      if trial then
        local issued = object.UpgradeOptions[1]
        local data = { Name = issued.SecondaryItemName, Rarity = "Common",
          OnExpire = { TraitData = { Name = issued.ItemName } } }
        screen.Components = { PurchaseButton1 = { Id = 2000086, Screen = screen, LootData = object, Index = 1,
          OnPressedFunctionName = "HandleUpgradeChoiceSelection", Type = issued.Type, Data = data, UpgradeName = object.Name } }
      end
    end,
  }, { __index = _G })
  rom = { game = g }
  g.CheckRoomExitsReady = function(r) return r == room and next(g.MapState.RoomRequiredObjects) == nil end
  g.AttemptUseDoor = function(object)
    assert(object == door and g.CheckRoomExitsReady(room))
    departed = true
  end
  assert(load(pickup, "installed UseLoot and HandleLootPickup", "t", g))()
  if trial then
    assert(load(selectTrial, "installed HandleUpgradeChoiceSelection", "t", g))()
    g.NotifyResultsTable = {}
    g.CancelNotify = function(args) assert(args.Name == waiter) end
    g.notifyExistingWaiters = function(event)
      local button = screen.Components.PurchaseButton1
      assert(waiter == event and g.NotifyResultsTable[event] == button.Id and not worker)
      waiter = nil
      worker = coroutine.create(function() g.HandleUpgradeChoiceSelection(screen, button) end)
      local ok, reason = coroutine.resume(worker)
      assert(ok, reason)
    end
    g.AddTraitToHero = function(args)
      local data = screen.Components.PurchaseButton1.Data
      assert(args.FromLoot == true and args.TraitData == data)
      local trait = { Id = "481.250.12", Name = data.Name, OnExpire = data.OnExpire }
      hero.Traits[#hero.Traits + 1], hero.TraitDictionary[trait.Name] = trait, { trait }
      return trait
    end
    g.IncrementTableValue = function(data, key) data[key] = (data[key] or 0) + 1 end
    g.HasHeroTraitValue = function() end
    g.Destroy = function(args) assert(args.Id == loot.ObjectId); removed = true end
    g.CloseUpgradeChoiceScreen = function(exact)
      assert(exact == screen)
      screen.KeepOpen = false
      g.ActiveScreens.UpgradeChoice, g.ScreenAnchors.ChoiceScreen, screen = nil, nil, nil
    end
    g.waitUnmodified = function() coroutine.yield() end
    g.LogUpgradeChoice, g.PlaySound, g.SetAlpha, g.CreateAnimation = noop, noop, noop, noop
    g.RemoveScreenEdgeIndicator, g.CheckCodexUnlock, g.UpgradeAcquiredPresentation = noop, noop, noop
    g.CheckAndAddOlympianDuo, g.CheckNewTraitManaReserveShrineUpgrade, g.SetLightBarColor = noop, noop, noop
    g.UnlockRoomExits = function(_, exact) assert(exact == room and removed and next(g.MapState.RoomRequiredObjects) == nil) end
  end
  local loadRoom = { room = room, name = room.Name, mapState = map }
  local game = { session = session, hostSeat = 1, ActiveRoom = function() return room end,
    LoadedRoom = function() return loadRoom end, NightStatus = function()
      return { phase = "active", generation = night, roomId = g.SessionState.MapLoads }
    end,
    BindHero = function(_, seat) if seat == 1 then return hero.ObjectId end end,
    CampaignActorlessDownSeats = function() return mapName and "2/3" or "none" end,
    PrimaryAlive = function() return true end, ReadActors = function() return { enemies = {} } end,
    InputAllowed = function() return screen == nil or trial and screen.Name == "UpgradeChoice" end,
    location = function(_, id) return id == hero.ObjectId and position or initialDistance, 0 end,
  }
  function game:SubmitInput(_, seat, sample)
    assert(seat == 1)
    position = math.min(initialDistance - 55, position + 50 * sample.moveX)
    if sample.buttons == 16 then
      presses = presses + 1
      if map.ActiveUseTarget == door then
        g.AttemptUseDoor(door)
      elseif g.GetDistance() <= 120 and map.ActiveUseTarget == loot then
        callbacks = callbacks + 1
        g.UseLoot(loot, nil, hero)
      end
    end
    return true
  end
  local function publish()
    local parts, rows = {}, {}
    adapter.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
    for line in table.concat(parts):gmatch("[^\n]+") do
      local row = {}
      for key, value in line:gmatch("(%w+)=([^%s]+)") do row[key] = value end
      rows[#rows + 1] = row
    end
    return rows
  end
  local function submit(id, token)
    return adapter.submit(game, "campaign", { "env", "campaign", id, tostring(generation), token })
  end
  local function quote(rows)
    for _, row in ipairs(rows or publish()) do
      if row.campaignOffer and row.kind == "interact" and row.key == loot.Name then return row end
    end
  end
  local visit = { g = g, game = game, map = map, loot = loot, quote = quote, publish = publish, submit = submit,
    setNativeFocus = function(value) nativeFocus = value end,
    arm = function() waiter = "ScreenInputUpgradeChoice" end,
    settleChoice = function()
      local ok, reason = coroutine.resume(worker)
      assert(ok, reason)
      assert(coroutine.status(worker) == "dead")
    end,
    counts = function() return presses, callbacks end,
    reload = function() adapter = dofile("tools/stages/campaign-actions.lua") end,
    retireLoot = function()
      screen, waiter, g.CurrentLootData = nil, nil, nil
      g.ActiveScreens.UpgradeChoice, g.ScreenAnchors.ChoiceScreen = nil, nil
      g.MapState.RoomRequiredObjects[loot.ObjectId], g.LootObjects[loot.ObjectId] = nil, nil
      map.ActiveUseTarget = door
    end,
    arrive = function()
      assert(departed)
      room = door.Room
      loadRoom = { room = room, name = room.Name, mapState = map }
      g.CurrentRun.CurrentRoom, g.SessionState.MapLoads = room, generation + 1
      g.MapState.OfferedExitDoors = {}
    end,
  }
  if not legacy then return visit end
  visit.old = assert(quote())
  assert(visit.old.distance == tostring(initialDistance) and visit.old.focused == "true"
    and not visit.old.godLoot and not visit.old.trialLoot)
  assert(submit("original", visit.old.campaignOffer))
  local rows
  for _ = 1, 610 do rows = publish() end
  visit.failed = assert(find(rows, "campaignAck", "original"))
  assert(visit.failed.reason == "stock_pickup_source_unconfirmed" and visit.failed.pressed == "true")
  assert(presses == 1 and callbacks == 0 and not quote(rows))
  return visit
end

for _, legacy in ipairs({ true, false }) do
  local visit = fixture(legacy, not legacy and "G_Combat02" or nil)
  if legacy then visit.reload() end
  local rows = visit.publish()
  local offer = assert(visit.quote(rows))
  assert(offer.purpose == "godBoonPickup" and offer.godLoot == "true" and offer.useApproachRange == "120"
    and offer.required == "true" and offer.handler == "UseLoot" and not offer.cost)
  if legacy then
    local proof = assert(find(rows, "campaignFact", "requiredLootRetry"))
    assert(proof.key == "original" and proof.value == "stock_unclaimed" and offer.requiredLootRetry == proof.key
      and proof.id == offer.id and proof.sourceName == offer.key and proof.godLoot == "true"
      and proof.goldConversionEligible == "true" and proof.boonOpened == "false"
      and proof.nativeFocus == "-1" and proof.money == "248")
    assert(not visit.submit("stale", visit.old.campaignOffer))
  else
    assert(not offer.requiredLootRetry)
    local world = assert(find(rows, "campaignWorld", "1"))
    assert(world.downSeats == "2/3" and world.primaryDown == "false")
  end
  assert(not find(rows, "handler", "AttemptUseDoor"))
  assert(visit.submit("open", offer.campaignOffer))
  visit.setNativeFocus(34567)
  for _ = 1, 26 do visit.publish() end
  assert(visit.g.GetDistance() <= 120 and visit.counts() == (legacy and 1 or 0))
  visit.setNativeFocus(-1)
  visit.map.ActiveUseTarget = { ObjectId = visit.loot.ObjectId }
  visit.publish()
  assert(visit.counts() == (legacy and 1 or 0))
  visit.map.ActiveUseTarget = visit.loot
  for _ = 1, 4 do rows = visit.publish() end
  local pending = assert(find(rows, "campaignAck", "open"))
  assert(pending.state == "accepted", tostring(pending.reason))
  visit.arm()
  rows = visit.publish()
  local opened = assert(find(rows, "campaignAck", "open"))
  assert(opened.state == "completed" and opened.reason == "stock_presentation_observed"
    and opened.handlerObserved == "UseLoot" and opened.sourceId == offer.id and opened.sourceName == offer.key
    and opened.godLoot == "true" and opened.boonOpened == "true" and opened.waiter == "ScreenInputUpgradeChoice"
    and opened.requiredLootRetry == offer.requiredLootRetry and opened.moneyBefore == "248" and opened.moneyAfter == "248")
  local presses, callbacks = visit.counts()
  assert(presses == (legacy and 2 or 1) and callbacks == 1)
  assert(visit.g.MapState.RoomRequiredObjects[visit.loot.ObjectId] == visit.loot)
  if legacy then
    local failed = assert(find(rows, "campaignAck", "original"))
    for key, value in pairs(visit.failed) do assert(failed[key] == value) end
  else
    assert(not find(rows, "handler", "AttemptUseDoor"))
    visit.retireLoot()
    local exit = assert(find(visit.publish(), "handler", "AttemptUseDoor"))
    assert(exit.kind == "exit" and exit.mode == "use" and exit.destination == "G_Combat03")
    assert(visit.submit("door", exit.campaignOffer))
    for _ = 1, 3 do rows = visit.publish() end
    local leaving = assert(find(rows, "campaignAck", "door"))
    assert(leaving.state == "accepted" and leaving.departureObserved == "true")
    visit.arrive()
    local arrival = assert(find(visit.publish(), "campaignAck", "door"))
    assert(arrival.state == "completed" and arrival.reason == "stock_exit_arrival_observed"
      and arrival.destination == "G_Combat03" and arrival.arrivedGeneration == "240")
  end
end

for _, invalidate in ipairs({
  function(f) f.loot.Purchased = true end,
  function(f) f.loot.ResourceCosts = { Money = 125 } end,
  function(f) f.loot.BaseResourceCosts = { Money = 125 } end,
  function(f) f.loot.GoldConversionEligible = false end,
  function(f) f.loot.OnUsedGameStateRequirements = { allowed = false } end,
  function(f) f.g.ActiveEnemies[52] = { BlocksLootInteraction = true } end,
  function(f) f.g.LootObjects[f.loot.ObjectId] = {} end,
  function(f) f.g.CurrentLootData = f.loot end,
  function(f) f.g.SessionState.MapLoads = 240 end,
  function(f) f.game.session.slots[4].connectionGeneration = 2 end,
}) do
  local visit = fixture(true)
  invalidate(visit)
  visit.reload()
  local rows = visit.publish()
  assert(not find(rows, "campaignFact", "requiredLootRetry"))
  assert(not find(rows, "requiredLootRetry", "original"))
  assert(find(rows, "campaignAck", "original").state == "failed" and visit.counts() == 1)
end

print("ok G239 frozen failure, free GodLoot first-use and one retry through installed UseLoot")

if not arg[4] then return end
local frozenTrial = read(arg[4])
local failedTrial = assert(frozenTrial:match("campaignAck=rf533359993324165ae89f675dfa47183[^\r\n]*"))
for _, field in ipairs({ "generation=253", "token=c8890", "key=TrialUpgrade", "pressed=true",
  "focus=2000041", "nativeFocus=-1", "distance=1308", "reason=stock_pickup_source_unconfirmed" }) do
  assert(failedTrial:find(field, 1, true), field)
end
assert(not failedTrial:find("sourceId=", 1, true))
local chaos = read(stock .. "/LootData_Chaos.lua")
assert(chaos:find("GodLoot = false", 1, true) and chaos:find("TransformingTraits = true", 1, true))

for _, legacy in ipairs({ true, false }) do
  local f = fixture(legacy, nil, true)
  if legacy then f.reload() end
  local rows = f.publish()
  local offer = assert(f.quote(rows))
  assert(offer.trialLoot == "true" and offer.purpose == "chaosTrialPickup" and not offer.godLoot)
  assert(offer.id == "2000041" and offer.required == "true" and offer.useApproachRange == "120")
  if legacy then
    local proof = assert(find(rows, "campaignFact", "requiredLootRetry"))
    assert(proof.key == "original" and proof.value == "stock_unclaimed" and offer.requiredLootRetry == proof.key
      and proof.trialLoot == "true" and proof.purpose == offer.purpose and proof.money == "271"
      and proof.goldConversionEligible == "true" and proof.boonOpened == "false")
    assert(not f.submit("stale-trial", f.old.campaignOffer))
  else
    assert(not offer.requiredLootRetry)
  end
  assert(f.submit("open-trial", offer.campaignOffer))
  f.publish()
  assert(f.g.GetDistance() < 1308 and f.counts() == (legacy and 1 or 0))
  for _ = 1, 30 do rows = f.publish() end
  assert(find(rows, "campaignAck", "open-trial").state == "accepted")
  f.arm()
  rows = f.publish()
  local open = assert(find(rows, "campaignAck", "open-trial"))
  assert(open.state == "completed" and open.boonOpened == "true" and open.trialLoot == "true"
    and open.sourceId == offer.id and open.handlerObserved == "UseLoot" and open.waiter == "ScreenInputUpgradeChoice")
  assert(open.moneyBefore == "271" and open.moneyAfter == "271")
  assert(not find(rows, "handler", "AttemptUseDoor"))
  local choice = assert(find(rows, "purpose", "chaosTrialPick"))
  assert(choice.kind == "boon" and choice.trialLoot == "true" and choice.key == "ChaosWeaponBlessing"
    and choice.curseTrait == "ChaosSpeedCurse" and choice.blessingTrait == choice.key and choice.sourceId == offer.id)
  assert(f.submit("pick-trial", choice.campaignOffer))
  local pending = assert(find(f.publish(), "campaignAck", "pick-trial"))
  assert(pending.state == "accepted" and pending.dispatched == "true" and not pending.traitAcquired)
  assert(not f.submit("duplicate-trial", choice.campaignOffer))
  if not legacy then
    -- Matching stock ID and data with a different table cannot attest the returned grant.
    local hero = f.g.CurrentRun.Hero
    hero.TraitDictionary[choice.curseTrait][1] = { Id = hero.Traits[1].Id, Name = choice.curseTrait,
      OnExpire = hero.Traits[1].OnExpire }
  end
  f.settleChoice()
  rows = f.publish()
  local selected = assert(find(rows, "campaignAck", "pick-trial"))
  assert(selected.screenClosed == "true" and selected.requiredCleared == "true" and selected.itemRemoved == "true"
    and selected.handlerReturned == "true" and selected.handlerObserved == "HandleUpgradeChoiceSelection")
  assert(selected.buttonId == choice.id and selected.menuInstance == choice.menuInstance
    and selected.purpose == "chaosTrialPick" and selected.curseTrait == choice.curseTrait
    and selected.blessingTrait == choice.blessingTrait)
  if legacy then
    assert(selected.state == "completed" and selected.reason == "stock_chaos_trial_selected"
      and selected.traitAcquired == "true" and selected.traitId == "481.250.12" and selected.traitOwnerActor == "40000")
    assert(not f.g.CurrentRun.Hero.TraitDictionary[choice.blessingTrait])
    local previous = assert(find(rows, "campaignAck", "original"))
    for key, value in pairs(f.failed) do assert(previous[key] == value) end
    assert(find(rows, "handler", "AttemptUseDoor"))
  else
    assert(selected.state == "failed" and selected.reason == "stock_chaos_trial_trait_unconfirmed"
      and not selected.traitAcquired)
  end
end

print("ok G253 real stock choice grants the paired curse, retires the reward and defers the blessing")
