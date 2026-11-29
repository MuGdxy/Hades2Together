-- Native actions for disposable four-player stages.
local Session = import("protocol/session.lua")
local Actions = import("protocol/actions.lua")
local Guardian = import("hack/guardian_scope.lua")
local PrimaryDown = import("hack/primary_down.lua")
local GuestInput = import("hack/guest_input.lua")
local Campaign = {}
local navigationRevision = config and (config.stageName == "EndingCredits" or config.stageName == "HadesSpear") and 2 or 1
local gardenNavigationRevision = 2

local function safe(value)
  return (tostring(value == nil and "unknown" or value):gsub("[^%w_.+/-]", "_"))
end

local function line(report, first, fields)
  report:write(first)
  for key, value in pairs(fields) do report:write(" ", key, "=", safe(value)) end
  report:write("\n")
end

local function isolated(game, g)
  if not (config and config.stagePlayerSeats and game.session and Session.isAuthority(game.session)
    and Session.capacity(game.session) == 4 and g and g.GetConfigOptionValue
    and g.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false) then return end
  if config.stageName == "Campaign" and config.stageMap == "F_Opening01" then return "campaign" end
  if config.stageName == "EndingCredits" and config.stageMap == "I_DeathAreaRestored"
    and not config.stageWorldId and not game.privateCrossroads then return "campaign" end
  if config.stageName == "HadesSpear" and config.stageMap == "I_PostBoss01"
    and not config.stageWorldId and not game.privateCrossroads then return "campaign" end
  if Guardian.configuration(config) and not game.privateCrossroads then return "guardian" end
  if config.stageCauldron and config.stageName == "Hub_Main" and config.stageMap == "Hub_Main"
    and not game.privateCrossroads then return "cauldron" end
end

local function stateFor(game)
  local field = config.stageName == "Guardian" and "guardianActions" or "campaignActions"
  local state = game[field]
  if not state or state.session ~= game.session then
    state = { session = game.session, serial = 0, offers = {}, byToken = {}, requests = {}, acks = {},
      events = {}, eventSerial = 0, observed = {} }
    game[field] = state
  elseif state.dialogueHook or state.exitHooks or state.useHooks then
    -- Retained legacy wrappers close over this whole table. Detach their
    -- action lease once, keeping the same live requests and receipts.
    local adopted = {}
    for key, value in pairs(state) do adopted[key] = value end
    state.pending = nil
    adopted.dialogueHook, adopted.exitHooks, adopted.useHooks = nil, nil, nil
    state, game[field] = adopted, adopted
  end
  return state
end

local function pickupWaiter(g, screen, pickup)
  if not screen or screen.Source ~= pickup or not g.HasWaitUntil then return end
  if screen.Name == "Dialog" then
    if g.HasWaitUntil("NarrativeLineNextInput") then return "NarrativeLineNextInput" end
    if g.HasWaitUntil("NarrativeLineChoiceInput") then return "NarrativeLineChoiceInput" end
  elseif g.ScreenAnchors and g.ScreenAnchors.ChoiceScreen == screen and screen.KeepOpen then
    local event = "ScreenInput" .. screen.Name
    if g.HasWaitUntil(event) then return event end
  end
end

local function spellDrop(g, object)
  if not object or object.Name ~= "SpellDrop" or object.OnUsedFunctionName ~= "OpenSpellScreen"
    or type(object.ObjectId) ~= "number" then return false end
  local id = object.ObjectId
  local obstacles = g.MapState and g.MapState.ActiveObstacles
  -- SpawnRoomReward uses CreateConsumableItem, which attaches the drop in
  -- ActiveObstacles. Its required entry is removed before SpellScreen input.
  return (obstacles and obstacles[id] == object) or (g.LootObjects and g.LootObjects[id] == object)
end

local function spellDropWaiter(g, screen)
  local source = screen and screen.Source
  if not spellDrop(g, source) or not g.HasWaitUntil or not g.IdExists({ Id = source.ObjectId }) then return end
  if screen.Name == "Dialog" then return pickupWaiter(g, screen, source) end
  if screen.Name == "SpellScreen" and screen.KeepOpen and not screen.Closing
    and g.HasWaitUntil("ScreenInputSpellScreen") then return "ScreenInputSpellScreen" end
end

local function weaponPurchaseButton(g, screen, button)
  return screen.Name == "WeaponShop" and button.Screen == screen and button.Index
    and screen.Components["PurchaseButton" .. button.Index] == button
    and button.OnPressedFunctionName == "HandleWeaponShopPurchase"
    and button.OnMouseOverFunctionName == "MouseOverWeaponShopItem" and not button.Purchased
    and button.Data and type(button.Data.Cost) == "table"
    and g.IdExists({ Id = button.Id }) == true and g.IsUseable({ Id = button.Id }) == true
end

local function weaponCostsReady(g, screen, button)
  if screen.SelectedItem ~= button then return false end
  for name in pairs(button.Data.Cost) do
    local icon = screen.Components["ResourceIconBacking" .. name]
    if not icon or not g.IdExists({ Id = icon.Id }) then return false end
  end
  return true
end

local function flashbackRoom(g, load, room, hero)
  return load and load.name == "Flashback_Hub_Main" and room == g.CurrentHubRoom
    and g.SessionState and g.SessionState.InFlashback == true and hero and hero.IsDead == true and g.GetName
    and g.GetName({ Id = hero.ObjectId }) == "PlayerMelFlashback"
end

local function worldFor(game, g)
  local run = g.CurrentRun
  local room = game:ActiveRoom(g)
  local load = room and game:LoadedRoom(room)
  local night = game:NightStatus()
  local screen = g.GetTopScreen and g.GetTopScreen()
  local hero = run and run.Hero
  local credits = game.map == "EndCredits01" and g.SessionMapState and not g.SessionMapState.HandlingDeath
  local hub = load ~= nil and room == g.CurrentHubRoom
  local input = load ~= nil and hero and not room.Leaving and not load.mapState.HandlingDeath
    and game:InputAllowed() == true or false
  local primaryActor = load and hero and game.BindHero and game:BindHero(game.hostSeat)
  if not primaryActor or primaryActor ~= hero.ObjectId or g.IdExists({ Id = primaryActor }) ~= true then
    primaryActor = nil
  end
  local phase = night.phase
  if credits then
    phase = "credits"
  elseif not load then
    phase = "transition"
  elseif screen or not input and not load.mapState.HandlingDeath and not room.Leaving then
    phase = "presentation"
  end
  local world = { phase = phase, night = night.generation or "none",
    generation = g.SessionState and g.SessionState.MapLoads or "none",
    map = load and load.name or credits and "EndCredits01" or "none",
    instance = night.roomId or "none", biome = load and (room.RoomSetName or room.Name:match("^([A-Z])_")) or "none",
    dream = run ~= nil and run.IsDreamRun == true, hub = hub, inputAllowed = input,
    handlingDeath = g.SessionMapState and g.SessionMapState.HandlingDeath == true or false,
    heroDead = hero and hero.IsDead == true or false, screen = screen and screen.Name or "none",
    roomDepth = run and run.RunDepthCache or "unknown",
    usedBlockDeath = load ~= nil and room.UsedBlockDeath == true,
    navigationRevision = navigationRevision, gardenNavigationRevision = gardenNavigationRevision, arachneRevision = 5,
    primarySeat = game.hostSeat, primaryActor = primaryActor or "none",
    primaryDown = load ~= nil and game.CampaignPrimaryDown and game:CampaignPrimaryDown(room) == true or false }
  world.flashbackRevision = 1
  if flashbackRoom(g, load, room, hero) then world.flashback = true end
  local focus = load and load.mapState.ActiveUseTarget
  world.focusedObject = focus and focus.ObjectId or "none"
  world.focusedKey = focus and focus.Name or "none"
  world.nativeFocus = load and g.GetUseTargetId and g.GetUseTargetId({}) or "none"
  local pickup = phase == "presentation" and load and g.CurrentLootData
  if pickup and type(pickup.ObjectId) == "number" and g.IdExists({ Id = pickup.ObjectId }) == true then
    local id = pickup.ObjectId
    if g.LootObjects and g.LootObjects[id] == pickup or screen and screen.Source == pickup
      or g.MapState and g.MapState.RoomRequiredObjects and g.MapState.RoomRequiredObjects[id] == pickup then
      world.pickupId, world.pickupName = id, pickup.Name
      world.pickupWaiter = pickupWaiter(g, screen, pickup)
    end
  end
  local spellWaiter = load and spellDropWaiter(g, screen)
  if spellWaiter then
    world.pickupId, world.pickupName, world.pickupWaiter = screen.Source.ObjectId, screen.Source.Name, spellWaiter
  end
  local members = {}
  for seat = 1, 4 do
    local slot = game.session.slots[seat]
    if slot and slot.connected then members[seat] = { slot = slot, generation = slot.connectionGeneration } end
  end
  if load and game.CampaignActorlessDownSeats then world.downSeats = game:CampaignActorlessDownSeats(room) end
  return { game = game, g = g, world = world, run = run, room = room, load = load, screen = screen, hero = hero,
    encounter = load and room.Encounter, members = members }
end

local function offer(out, kind, key, subject, id, details)
  if type(key) ~= "string" or safe(key) ~= key then return end
  local offerKey = table.concat({ kind, key, id or 0, details and details.seat or 0 }, "/")
  if details and details.method == "encounter" then offerKey = offerKey .. "/encounter" end
  out[offerKey] = { kind = kind, key = key, subject = subject, id = id, fields = details or {} }
end

local function fact(out, kind, key, value, fields)
  if type(key) ~= "string" or safe(key) ~= key then return end
  local row = fields or {}
  row.kind, row.key, row.value = kind, key, value
  out[#out + 1] = row
end

local function count(values)
  if type(values) ~= "table" then return "unknown" end
  local n = 0
  for _ in pairs(values) do n = n + 1 end
  return n
end

local function allConnected(game)
  for seat = 1, 4 do
    local slot = game.session.slots[seat]
    if not slot or not slot.connected then return false end
  end
  return true
end

local function eligible(g, object, requirements)
  return requirements == nil or g.IsGameStateEligible(object, requirements) == true
end

local function affordable(g, costs)
  return costs == nil or g.HasResources(costs) == true
end

local function costToken(cost)
  local parts = {}
  for name, amount in pairs(cost or {}) do
    parts[#parts + 1] = safe(name) .. "/" .. safe(amount)
  end
  table.sort(parts)
  return table.concat(parts, "+")
end

local function useable(g, id)
  return type(id) == "number" and id > 0 and g.IdExists({ Id = id }) == true
    and g.IsUseable({ Id = id }) == true
end

local function freeRequiredStackLoot(ctx, object, id)
  local g = ctx.g
  return object.StackOnly == true and object.OnUsedFunctionName == "UseLoot"
    and not object.AutoActivate and not object.RespawnAfterUse
    and object.ResourceCosts == nil and object.BaseResourceCosts == nil
    and not object.Purchased and not object.BoughtFromShop
    and g.LootObjects and g.LootObjects[id] == object
    and g.MapState.RoomRequiredObjects and g.MapState.RoomRequiredObjects[id] == object
end

local function zeroResourceCost(costs)
  if costs == nil then return true end
  if type(costs) ~= "table" then return false end
  for name, amount in pairs(costs) do
    if type(name) ~= "string" or not name:match("^[%w_]+$") or amount ~= 0 then return false end
  end
  return true
end

local function freeRequiredBoonLoot(ctx, object, id)
  local g = ctx.g
  return object.OnUsedFunctionName == "UseLoot"
    and not object.AutoActivate and not object.RespawnAfterUse and not object.HealthCost and not object.EncounterCost
    and not object.Purchased and not object.BoughtFromShop
    and zeroResourceCost(object.ResourceCosts) and zeroResourceCost(object.BaseResourceCosts)
    and g.LootObjects and g.LootObjects[id] == object
    and g.MapState.RoomRequiredObjects and g.MapState.RoomRequiredObjects[id] == object
end

local function trialLoot(object)
  return object and object.Name == "TrialUpgrade" and object.GodLoot == false and object.TransformingTraits == true
end

local function godLootBlocked(ctx, object)
  if object.BlockUse or not eligible(ctx.g, object, object.PurchaseRequirements) then return true end
  if not ctx.room.AlwaysAllowLootInteraction then
    for _, enemy in pairs(ctx.g.ActiveEnemies or {}) do
      if enemy.BlocksLootInteraction then return true end
    end
  end
end

-- Gameplay.sjson: TrialUpgrade -> BaseBoon -> BaseLoot. The Lua prompt
-- offsets are for display; the native Interact entry is 180, Y -40, Z 230.
local trialStockRange, trialStockOffsetY, trialStockMaxZ = 180, -40, 230

local function trialUseTarget(ctx, object, id)
  local g, world = ctx.g, ctx.world
  local textRange = object.NextInteractLines and object.NextInteractLines.InteractDistance
  return ctx.load and not world.primaryDown and not world.handlingDeath and not world.hub and not world.dream
    and world.biome == "Chaos" and ctx.encounter and ctx.encounter.Name == "Empty_Chaos" and ctx.encounter.Completed == true
    and not ctx.room.Leaving and world.inputAllowed and not ctx.screen and not g.PlayingTextLines
    and not (g.AreScreensActive and g.AreScreensActive()) and not g.CurrentLootData
    and ctx.hero and ctx.hero.ObjectId == world.primaryActor and ctx.game:PrimaryAlive(ctx.room, ctx.hero)
    and type(g.UseLoot) == "function" and type(g.thread) == "function" and type(g.IsAlive) == "function"
    and trialLoot(object) and object.ObjectId == id and freeRequiredBoonLoot(ctx, object, id)
    and not object.InUse and not object.IsDead and object.GoldConversionEligible == true and useable(g, id)
    and object.ManualRecordUse == true and not object.DisableOnUse and not next(object.OnUseEvents or {})
    and not object.NotifyName and not object.UseSound and not object.ShakeSelf
    and not object.OnUsedVoiceLines and not object.OnUsedGlobalVoiceLines
    and (not object.InteractDistance or object.InteractDistance == trialStockRange)
    and (not textRange or textRange == trialStockRange) and not godLootBlocked(ctx, object)
    and eligible(g, object, object.OnUsedGameStateRequirements)
    and eligible(g, object, object.RoomRequiredGameStateRequirements) and allConnected(ctx.game)
end

local function partyUsePosition(ctx, id, seat, range, offsetY, maxZ)
  local game, g = ctx.game, ctx.g
  local slot = game.session.slots[seat]
  if not slot or not slot.connected or config.stagePlayerSeats[slot.name] ~= seat then return end
  local actor
  if seat == game.hostSeat then
    actor = ctx.hero
  elseif game.BoundGuestUnit then
    local input = GuestInput.states(game)[seat]
    if not input or input.seatId ~= seat or input.session ~= game.session or input.slot ~= slot or not input.ready
      or input.connectionGeneration ~= (slot.connectionGeneration or 1)
      or input.hero ~= ctx.hero or input.run ~= ctx.run or input.room ~= ctx.room
      or input.load ~= ctx.world.generation then return end
    actor = game:BoundGuestUnit(seat)
    if actor ~= input.actor or not actor or actor.ObjectId ~= input.id then return end
  end
  if not actor or actor.IsDead or type(actor.Health) ~= "number" or actor.Health <= 0
    or game:BindHero(seat) ~= actor.ObjectId or g.IsAlive({ Id = actor.ObjectId }) ~= true then return end
  local x, y = game:location(actor.ObjectId)
  local tx, ty = game:location(id)
  if not x or not tx then return end
  ty = ty + offsetY
  local distance = math.sqrt((tx - x)^2 + (ty - y)^2)
  if not (distance >= 0 and distance < math.huge) then return end
  local altitude
  if maxZ and g.GetLocation then
    local from, to = g.GetLocation({ Id = actor.ObjectId }), g.GetLocation({ Id = id })
    local az, tz = from and (from.Z or from.z), to and (to.Z or to.z)
    if type(az) == "number" and type(tz) == "number" then altitude = math.abs(tz - az) end
  end
  return { actor = actor, seat = seat, distance = distance, x = x, y = y, tx = tx, ty = ty,
    reachable = distance <= range and (not altitude or altitude <= maxZ) }
end

local function nearestPartyUse(ctx, id, range, offsetY, maxZ)
  local best
  for seat = 1, 4 do
    local candidate = partyUsePosition(ctx, id, seat, range, offsetY, maxZ)
    if candidate and (not best or candidate.reachable and not best.reachable
      or candidate.reachable == best.reachable and candidate.distance < best.distance) then
      best = candidate
    end
  end
  return best
end

local function trialUseOffer(ctx, object, id, fields)
  if not trialUseTarget(ctx, object, id) then return end
  local best = nearestPartyUse(ctx, id, trialStockRange, trialStockOffsetY, trialStockMaxZ)
  if not best then return end
  fields.lootNavigation, fields.useSeat, fields.useActor = "stock_use", best.seat, best.actor.ObjectId
  fields.lootOwnerSeat, fields.lootOwnerActor = ctx.game.hostSeat, ctx.hero.ObjectId
  fields.stockRange, fields.stockOffsetY = trialStockRange, trialStockOffsetY
  fields.useApproachRange = trialStockRange
  return best.distance
end

local function freeRequiredObstacle(ctx, object, id)
  local g, map = ctx.g, ctx.g.MapState
  return not object.BlockUse
    and not object.AutoActivate and not object.RespawnAfterUse and not object.HealthCost
    and not object.Purchased and not object.BoughtFromShop
    and zeroResourceCost(object.ResourceCosts) and zeroResourceCost(object.BaseResourceCosts)
    and (map.ActiveObstacles and map.ActiveObstacles[id] == object
      or object.OnUsedFunctionName == "OpenSpellScreen" and g.LootObjects and g.LootObjects[id] == object)
    and map.RoomRequiredObjects and map.RoomRequiredObjects[id] == object
end

local maxHealthDrops = { MaxHealthDrop = true, MaxHealthDropSmall = true, MaxHealthDropBig = true }

local function partyHeartTarget(ctx, object, id)
  local g, world = ctx.g, ctx.world
  return ctx.load and ctx.encounter and ctx.encounter.Completed == true and not ctx.room.Leaving
    and not world.hub and not world.dream and not world.primaryDown and not world.handlingDeath
    and world.inputAllowed and not ctx.screen and not g.PlayingTextLines and not g.CurrentLootData
    and not (g.AreScreensActive and g.AreScreensActive()) and allConnected(ctx.game)
    and ctx.hero and world.primaryActor == ctx.hero.ObjectId and ctx.game:PrimaryAlive(ctx.room, ctx.hero)
    and type(g.UseConsumableItem) == "function" and type(g.AddMaxHealth) == "function"
    and type(g.thread) == "function" and type(g.IsAlive) == "function" and type(g.GetResourceAmount) == "function"
    and object.ObjectId == id and maxHealthDrops[object.Name] and object.OnUsedFunctionName == "UseConsumableItem"
    and type(object.AddMaxHealth) == "number" and object.AddMaxHealth > 0 and object.AddMaxHealth < math.huge
    and freeRequiredObstacle(ctx, object, id) and useable(g, id) and object.ManualRecordUse == true
    and not object.InUse and not object.IsDead and not object.DisableOnUse and not next(object.OnUseEvents or {})
    and not object.NotifyName and not object.UseSound and not object.ShakeSelf and not object.OnUsedVoiceLines
    and not object.OnUsedGlobalVoiceLines and not object.ApplyEffect and not object.UseFunctionName
    and not object.UseFunctionNames and not object.AddResources and not object.DropMoney
    and (not object.InteractDistance or object.InteractDistance == trialStockRange)
    and not godLootBlocked(ctx, object) and affordable(g, object.ResourceCosts)
    and eligible(g, object, object.OnUsedGameStateRequirements)
    and eligible(g, object, object.RoomRequiredGameStateRequirements)
end

local function partyHeartOffer(ctx, object, id, fields)
  if not partyHeartTarget(ctx, object, id) then return end
  -- MaxHealthDrop and its two sizes inherit the same native BaseLoot Interact entry.
  local best = nearestPartyUse(ctx, id, trialStockRange, trialStockOffsetY, trialStockMaxZ)
  if not best or best.seat == ctx.game.hostSeat then return end
  fields.lootNavigation, fields.useSeat, fields.useActor = "stock_use", best.seat, best.actor.ObjectId
  fields.healthSeat, fields.healthActor = ctx.game.hostSeat, ctx.hero.ObjectId
  fields.stockRange, fields.stockOffsetY = trialStockRange, trialStockOffsetY
  fields.useApproachRange = trialStockRange
  fields.primaryDistance, fields.distance = fields.distance, math.floor(best.distance)
end

local objectKinds = {
  UseEscapeDoor = "exit", UseDreamRunDoor = "exit", DeathAreaSwitchRoom = "exit",
  UseLoot = "interact", UseConsumableItem = "interact", UseHealthFountain = "interact",
  UseDummyLoot = "interact", UseScyllaPearl = "interact", FamilyRescuePresentation = "interact",
  OpenSpellScreen = "interact",
  UseNPC = "dialogue", UseGhostAdmin = "interact", UseQuestLog = "interact",
  UseInspectPoint = "interact",
  UseHarvestPoint = "interact", UseShovelPoint = "interact", UsePickaxePoint = "interact",
  UseFishingPoint = "interact", UseExorcismPoint = "interact",
  UseGardenPlot = "interact", UseKeepsakeRack = "interact", UseMarketObject = "interact",
  UseCauldronCookComplete = "interact", StartFieldsEncounter = "interact", StartCapturePointEncounter = "interact",
  UseFieldsRewardFinder = "interact", HouseFrontDoorUsedPresentation = "interact",
  ChronosRemainsPresentation = "interact", UseManaFountain = "interact",
  UseShipWheel = "interact", UseShipWheelForward = "interact", UseShipWheelLeft = "interact", UseShipWheelRight = "interact",
  UseWeaponShop = "interact", UseWeaponKit = "interact", OpenMetaUpgradeCardScreen = "interact",
  DreamBedPresentation = "interact", TimeMirrorPresentation = "interact", UseHadesSpearPresentation = "interact",
  AttemptUseDoor = "exit", AttemptUseDreamRunExit = "exit",
}

local function doorHandler(object)
  for _, event in ipairs(object.OnUseEvents or {}) do
    if objectKinds[event.FunctionName] then
      return event.FunctionName
    end
  end
end

local function firstResource(object)
  local resource
  for name in pairs(object.AddResources or {}) do
    if resource then return nil end
    resource = name
  end
  return resource
end

local function gardenCrop(g, plot, id)
  local state, map = g.GameState, g.MapState
  if not state or not state.GardenPlots or state.GardenPlots[id] ~= plot
    or not map or not map.ActiveObstacles or map.ActiveObstacles[id] ~= plot
    or plot.ObjectId ~= id or plot.OnUsedFunctionName ~= "UseGardenPlot" or plot.ReadyForHarvest ~= true
    or type(plot.SeedName) ~= "string" or type(plot.TimesUsed) ~= "number" or plot.TimesUsed < 1
    or plot.TimesUsed >= math.huge or plot.TimesUsed ~= math.floor(plot.TimesUsed)
    or plot.ResourceCosts or plot.HealthCost or plot.EncounterCost or plot.AutoActivate
    or state.WorldUpgrades and state.WorldUpgrades.WorldUpgradeGardenHarvestAll then return end
  local seed = g.GardenData and g.GardenData.Seeds and g.GardenData.Seeds[plot.SeedName]
  local outcomes = seed and seed.RandomOutcomes
  local outcome = outcomes and #outcomes == 1 and outcomes[plot.OutcomeKey]
  local resource = outcome and firstResource(outcome)
  local count = resource and outcome.AddResources[resource]
  if type(count) == "number" and count > 0 and count < math.huge and count == math.floor(count) then
    return resource, count
  end
end

local function gardenApproachKey(action)
  local fields = action.fields
  return table.concat({action.id, fields.seed, fields.plotSerial, fields.resource}, "/")
end

local requiredTool = { UseShovelPoint = "ToolShovel", UsePickaxePoint = "ToolPickaxe",
  UseFishingPoint = "ToolFishingRod", UseExorcismPoint = "ToolExorcism" }
local shovelSeeds = { F = "PlantFNightshadeSeed", G = "PlantGCattailSeed",
  H = "PlantHWheatSeed", I = "PlantIPoppySeed", N = "PlantNGarlicSeed",
  O = "PlantOMandrakeSeed", P = "PlantPOliveSeed", Q = "PlantQSnakereedSeed",
  Chaos = "PlantChaosThalamusSeed" }
local optionalOpeners = { UseNPC = true, UseGhostAdmin = true, UseQuestLog = true,
  UseKeepsakeRack = true, UseMarketObject = true, UseWeaponShop = true, OpenMetaUpgradeCardScreen = true }

local function combatStarted(world)
  return world.encounterState == "active" and type(world.hostiles) == "number" and world.hostiles > 0
end

local function reachFields(ctx, object, id, fields, actorId)
  local x, y = ctx.game:location(id)
  fields.targetX, fields.targetY = x and math.floor(x), y and math.floor(y)
  fields.offsetX, fields.offsetY = object.InteractOffsetX or 0, object.InteractOffsetY or 0
  fields.range = object.NextInteractLines and object.NextInteractLines.InteractDistance or object.InteractDistance or "unknown"
  local obstacles = ctx.g.MapState and ctx.g.MapState.ActiveObstacles
  local placedInteractable = obstacles and obstacles[id] == object and type(object.InteractDistance) == "number"
  if (fields.handler == "AttemptUseDoor" or placedInteractable) and type(ctx.g.GetInteractDataValue) == "function" then
    -- The shape and prompt can be defined only on the placed engine obstacle.
    local get = ctx.g.GetInteractDataValue
    local distance = get({ Id = id, Property = "Distance" })
    if type(distance) == "number" and distance > 0 and distance < math.huge then
      fields.range = object.InteractDistance or distance
      fields.offsetX = object.InteractOffsetX or tonumber(get({ Id = id, Property = "OffsetX" })) or 0
      fields.offsetY = object.InteractOffsetY or tonumber(get({ Id = id, Property = "OffsetY" })) or 0
    end
  end
  fields.navigationRevision = navigationRevision
  if ctx.g.GetDistance then
    local distance = ctx.g.GetDistance({ Id = actorId or ctx.hero.ObjectId, DestinationId = id })
    fields.distance = type(distance) == "number" and math.floor(distance) or "unknown"
  end
end

local function activeObstacle(ctx, object, id)
  local map = ctx.g.MapState
  return map and map.ActiveObstacles and map.ActiveObstacles[id] == object
end

local function arachneRoom(ctx)
  local g, room, encounter, world = ctx.g, ctx.room, ctx.encounter, ctx.world
  if config.stageName ~= "Campaign" or world.hub or world.dream or not ctx.load
    or ctx.run.CurrentRoom ~= room or world.map ~= room.Name or not encounter
    or encounter.EncounterType ~= "ArachneCombat" then return end
  local biome = world.map:match("^([FG])_")
  if not biome or encounter.Name ~= "ArachneCombat" .. biome then return end
  local template = g.RoomData and g.RoomData[world.map]
  local legal = template and template.LegalEncountersDictionary
  if legal and legal[encounter.Name] and type(room.CoocoonIds) == "table" then return biome end
end

local function stockCocoonDestroyed(room, id)
  local objectState = room.ObjectStates and room.ObjectStates[id]
  return objectState and objectState.Destroyed == true
end

local function cocoonLineOfSight(g, actorId, id)
  return g.HasLineOfSight and g.HasLineOfSight({ Id = actorId, DestinationId = id,
    StopsUnits = true, CheckUnits = false, LineOfSightEndBuffer = 40 }) == true or false
end

local function cocoonStriker(ctx, seat)
  local world, game = ctx.world, ctx.game
  if world.primaryDown then
    local actor, _, survivorSeat = PrimaryDown.connectedSurvivor(game, ctx.g, ctx.load, seat)
    return actor, survivorSeat
  end
  if (not seat or seat == game.hostSeat) and ctx.hero and world.primaryActor ~= "none"
    and game:PrimaryAlive(ctx.room, ctx.hero) then
    return ctx.hero, game.hostSeat
  end
end

local function arachneWaiting(ctx)
  local encounter = ctx.encounter
  if not encounter or not encounter.InProgress or encounter.Completed or not ctx.g.HasWaitUntil
    or ctx.g.HasWaitUntil("ArachneRewardFound") ~= true then return false end
  for _, active in ipairs(ctx.room.ActiveEncounters or {}) do
    if active == encounter then return true end
  end
  return false
end

local function liveCocoon(ctx, object, id, biome)
  local suffix = biome == "G" and "_G" or ""
  return type(object) == "table" and object.ObjectId == id and not object.IsDead
    and (object.Name == "ArachneCocoon" .. suffix or object.Name == "ArachneCocoonMedium" .. suffix
      or object.Name == "ArachneCocoonLarge" .. suffix)
    and object.OnHitFunctionName == "CocoonHitPresentation"
    and type(object.HealthTicks) == "number" and object.HealthTicks > 0
    and not stockCocoonDestroyed(ctx.room, id) and ctx.g.IdExists({ Id = id }) == true
end

local function cocoonBreakable(object)
  return not object.IgnoreDamage and not next(object.InvulnerableFlags or {})
    and not next(object.UntargetableFlags or {})
end

local function collectCocoons(ctx, offers, facts, canAct)
  local biome = arachneRoom(ctx)
  if not biome then return end
  local g, world, room = ctx.g, ctx.world, ctx.room
  local obstacles = g.MapState and g.MapState.ActiveObstacles
  if not obstacles then return end
  local waiting = arachneWaiting(ctx)
  world.arachneWaiting = waiting
  local actor, seat
  if canAct and waiting and type(g.Kill) == "function" and type(g.thread) == "function" then
    actor, seat = cocoonStriker(ctx)
  end
  local required, points = g.MapState.RoomRequiredObjects or {}, g.MapState.RewardPointsUsed or {}
  for _, id in ipairs(room.CoocoonIds) do
    local object = obstacles[id]
    if type(id) == "number" and id > 0 then
      if not object and stockCocoonDestroyed(room, id) then
        fact(facts, "cocoon", tostring(id), "destroyed")
        -- RewardPointsUsed is populated by SpawnRoomReward after the object
        -- is registered. Read it only for cocoons already destroyed by stock.
        local rewardId = not waiting and points[id]
        local reward = rewardId and required[rewardId]
        if reward and reward.ObjectId == rewardId and reward.IgnorePurchase == true
          and obstacles[rewardId] == reward and g.IdExists({ Id = rewardId }) == true then
          fact(facts, "arachneReward", tostring(rewardId), "spawned", { name = reward.Name, cocoon = id })
        end
      elseif liveCocoon(ctx, object, id, biome) then
        fact(facts, "cocoon", tostring(id), "live", { name = object.Name, ticks = object.HealthTicks })
        if actor and g.GetDistance and cocoonBreakable(object) then
          local actorId = actor.ObjectId
          local distance = g.GetDistance({ Id = actorId, DestinationId = id })
          if type(distance) == "number" and distance >= 0 and distance < math.huge then
            offer(offers, "objective", object.Name, object, id, { mode = "directCocoon", required = true,
              purpose = "arachneCocoon", actorId = actorId, actorSeat = seat, distance = math.floor(distance),
              survivorSeat = world.primaryDown and seat or nil, survivorActor = world.primaryDown and actorId or nil,
              lineOfSight = cocoonLineOfSight(g, actorId, id) })
            ctx.cocoonActor = actor
          end
        end
      end
    end
  end
end

local function palaceReturnSource(ctx, object, id)
  return ctx.load and ctx.load.name == "Q_Story01" and not ctx.world.dream and id == 792347
    and object.ObjectId == id and object.Name == "EndRunBoon" and object.OnUsedFunctionName == "UseDummyLoot"
    and not object.AutoActivate and not object.ResourceCosts
    and activeObstacle(ctx, object, id)
end

local function familyRescueSource(ctx, object, id)
  local args = object.OnUsedFunctionArgs
  return ctx.load and ctx.load.name == "I_DeathAreaRestored" and id == 774464 and object.ObjectId == id
    and object.UseText == "UseFamilyRescue" and object.OnUsedFunctionName == "FamilyRescuePresentation"
    and not object.AutoActivate and not object.ResourceCosts and args and args.PanId == id
    and args.TextLineSet and args.TextLineSet.TrueEnding02 and activeObstacle(ctx, object, id)
end

local function palaceReturnText(object, name)
  local text = object.InteractTextLineSets and object.InteractTextLineSets[name]
  if type(name) == "string" and name:match("^PalaceBoonExit[%w_]*$") and text and text.Name == name
    and text[#text] and text[#text].PostLineThreadedFunctionName == "KillHero" then return text end
end

local function flashbackInspect(ctx, object, id)
  local map = ctx.g.MapState
  return ctx.world.flashback == true and id == 583651 and map and map.InspectPoints
    and map.InspectPoints[id] == object and activeObstacle(ctx, object, id)
    and object.ObjectId == id and object.OnUsedFunctionName == "UseInspectPoint"
    and object.InteractTextLineSets and object.InteractTextLineSets.InspectHomerReveal01
end

local function flashbackNPC(ctx, object, name)
  local enemies = ctx.g.ActiveEnemies
  return ctx.world.flashback == true and enemies and enemies[object.ObjectId] == object
    and (object.Name == "NPC_Hecate_Story_01" and object.ObjectId == 583639
      and (name == "HecateHideAndSeekIntro01" or name and name:match("^HecateHideAndSeek0[123]$"))
      or object.Name == "NPC_Hypnos_01" and name == "HypnosHideAndSeek01"
      or object.Name == "NPC_Odysseus_01" and name == "OdysseusHideAndSeek01")
end

local function flashbackApproach(object)
  local distance = tonumber(object.InteractDistance)
  return distance and distance > 0 and math.min(distance, 120) or 120
end

local function postBossChronos(ctx, object, id)
  local g, encounter = ctx.g, ctx.encounter
  return config.stageName == "Campaign" and ctx.load.name == "F_PostBoss01" and not ctx.world.dream
    and encounter and encounter.Name == "Story_Chronos_01" and encounter.Completed == true
    and id == 561902 and object.Name == "NPC_Chronos_01" and object.OnUsedFunctionName == "UseNPC"
    and g.ActiveEnemies and g.ActiveEnemies[id] == object
end

local function storyDialogue(ctx)
  local screen = ctx.screen
  local source = screen and screen.Name == "Dialog" and screen.Source
  local g = ctx.g
  if type(source) ~= "table" or not ctx.load or type(source.ObjectId) ~= "number"
    or g.IdExists({ Id = source.ObjectId }) ~= true or not g.HasWaitUntil or not g.HasWaitUntil("NarrativeLineNextInput") then return end
  local name = screen.ClipboardText
  if palaceReturnSource(ctx, source, source.ObjectId) and palaceReturnText(source, name)
    or ctx.load.name == "I_DeathAreaRestored" and name == "TrueEnding02" and source.ObjectId == 774442
      and g.ActiveEnemies and g.ActiveEnemies[774442] == source
    or name == "InspectHomerReveal01" and flashbackInspect(ctx, source, source.ObjectId)
    or postBossChronos(ctx, source, source.ObjectId)
    or flashbackNPC(ctx, source, name) then
    return source, name
  end
end

local function deathDialogueReadback(ctx, facts)
  local g, world, screen = ctx.g, ctx.world, ctx.screen
  if config.stageName ~= "Campaign" or not ctx.load or world.hub or world.dream or world.primaryDown
    or not world.handlingDeath or not world.heroDead or not ctx.hero or ctx.hero.Health ~= 0
    or ctx.run.CurrentRoom ~= ctx.room or ctx.run.Hero ~= ctx.hero or not allConnected(ctx.game)
    or not screen or screen.Name ~= "Dialog" or not g.ActiveScreens or g.ActiveScreens.Dialog ~= screen
    or screen.SkipQuestStatusCheck ~= true or not g.PlayingTextLines
    or not g.ScreenAnchors or not g.ScreenAnchors.DeathBacking or not g.ScreenAnchors.DeathBackground then return end
  local waiter = "NarrativeLineNextInput"
  local source, title = screen.Source, screen.ClipboardText
  local dialogue = stateFor(ctx.game).dialogue
  if type(source) ~= "table" or source.Name ~= "NPC_Moros_01" or type(source.ObjectId) ~= "number"
    or not (g.ActiveEnemies and g.ActiveEnemies[source.ObjectId] == source)
    or g.IdExists({ Id = source.ObjectId }) ~= true
    or not source.DeathPresentationTextLineSets or not source.DeathPresentationTextLineSets[title]
    or not dialogue or dialogue.screen ~= screen or dialogue.source ~= source or not dialogue.serial
    or not (ctx.run.TextLinesRecord and ctx.run.TextLinesRecord[title])
    or not g.HasWaitUntil or not g.HasWaitUntil(waiter) then return end
  world.dialogueSourceId, world.dialogueSourceName = source.ObjectId, source.Name
  fact(facts, "deathDialogue", title, "active", {
    dialogue = title, line = dialogue.serial, waiter = waiter, screen = screen.Name,
    sourceId = source.ObjectId, sourceName = source.Name,
    primaryActor = ctx.hero.ObjectId, primarySeat = world.primarySeat,
    generation = world.generation, instance = world.instance, night = world.night, map = world.map,
    handler = "DeathPresentation", presentation = "DoomAppearancePresentation",
    heroDead = true, handlingDeath = true, usedBlockDeath = world.usedBlockDeath,
  })
end

local function anomalyEncounter(ctx)
  local encounter, world = ctx.encounter, ctx.world
  if config.stageName == "Campaign" and ctx.load and world.map:match("^B_Combat%d%d$")
    and not world.dream and encounter and encounter.Name == "GeneratedAnomalyB" then return encounter end
end

local function anomalyActor(ctx)
  local hero = ctx.hero
  return hero and ctx.world.primaryActor == hero.ObjectId and type(hero.Health) == "number" and hero.Health > 0
    and not ctx.world.primaryDown and not ctx.world.heroDead and not ctx.world.handlingDeath
    and ctx.game:PrimaryAlive(ctx.room, hero)
end

local chronosFollowUp = "ChronosRevealFollowUp"
local chronosOnHit = "DoChronosOnHitConversation"

local function chronosRevealReadback(state, ctx, offers, facts)
  local g, world, run = ctx.g, ctx.world, ctx.run
  local visit = state.chronosReveal
  local id = 561902
  local npc = g.ActiveEnemies and g.ActiveEnemies[id]
  if not ctx.load or not ctx.hero or not npc or not postBossChronos(ctx, npc, id) or run.CurrentRoom ~= ctx.room
    or world.heroDead or world.handlingDeath then return end
  local text = run.TextLinesRecord
  local profile = g.GameState and g.GameState.TextLinesRecord
  local reveal = text and (text.ChronosReveal01 and "ChronosReveal01" or text.ChronosReveal01B and "ChronosReveal01B")
  if not reveal or not profile or not profile[reveal] then return end
  local entries = g.MapState and g.MapState.RoomRequiredObjects
  local required = entries and entries[id] == npc
  local fields = { id = id, sourceId = id, sourceName = npc.Name, handler = chronosOnHit, reveal = reveal,
    actorSeat = ctx.game.hostSeat, actorId = ctx.hero.ObjectId,
    generation = world.generation, night = world.night, instance = world.instance, map = world.map }
  if visit and visit.scope.load == ctx.load and visit.scope.run == run and visit.scope.hero == ctx.hero
    and visit.source == npc and visit.exited and text[chronosFollowUp] and profile[chronosFollowUp]
    and entries and entries[id] == nil and not ctx.screen and not g.PlayingTextLines then
    fields.exitObserved, fields.requiredCleared = true, true
    fields.exitHandler, fields.request, fields.weapon = "ChronosExit", visit.request, visit.weapon
    fields.chronosHitRetryFor, fields.openingMode = visit.retryFor, visit.openingMode
    fact(facts, "chronosRevealFollowUp", chronosFollowUp, "exited", fields)
    return
  end
  local followUp = npc.OnHitTextLineSets and npc.OnHitTextLineSets[chronosFollowUp]
  if not required or text[chronosFollowUp] or profile[chronosFollowUp] then return end
  local weapon = ctx.hero.Weapons and g.GetEquippedWeapon and g.GetEquippedWeapon()
  local armed = type(weapon) == "string" and not not ctx.hero.Weapons[weapon]
  local eligible = followUp ~= nil and g.IsTextLineEligible(run, npc, followUp) == true
  if g.IdExists({ Id = id }) ~= true or npc.IsDead or npc.Exiting or npc.NextInteractLines
    or npc.DoingOnHitConversation or npc.OnHitFunctionName ~= chronosOnHit or not eligible
    or type(g[chronosOnHit]) ~= "function" or type(g.ChronosExit) ~= "function"
    or ctx.screen or g.PlayingTextLines or not world.inputAllowed or world.hostiles ~= 0
    or not allConnected(ctx.game) or not anomalyActor(ctx) or not armed
    or not g.GetAngleBetween or not g.SetGoalAngle or not g.GetDistance then
    fields.required, fields.armed, fields.textEligible = true, armed, eligible
    fields.liveHandler, fields.nextText = npc.OnHitFunctionName or "none", npc.NextInteractLines and npc.NextInteractLines.Name
    fields.doingOnHit, fields.weapon = npc.DoingOnHitConversation == true, weapon
    fact(facts, "chronosRevealFollowUp", chronosFollowUp, "blocked", fields)
    return
  end
  if visit and visit.scope.load == ctx.load and visit.source == npc
    and (not state.pending or state.pending.row.request ~= visit.request) then return end
  fields.weapon, fields.armed, fields.required, fields.textEligible = weapon, true, true, true
  -- Retail ProjectileStaffSwing1 travels 430 units. Leave margin for the
  -- NPC's collision shape and spot checks between input and weapon release.
  fields.stockWeaponRange = weapon == "WeaponStaffSwing" and 430 or nil
  fields.chronosHitNavigation = "stock_primary"
  fields.attackRange = fields.stockWeaponRange and 400 or 140
  ctx.chronosReady = fields
  fact(facts, "chronosRevealFollowUp", chronosFollowUp, "ready", fields)
  local quote = { mode = "chronosHit", purpose = "chronosRevealFollowUp", required = true,
    sourceId = id, sourceName = fields.sourceName, handler = chronosOnHit, actorSeat = fields.actorSeat,
    actorId = fields.actorId, weapon = weapon, attackRange = fields.attackRange,
    stockWeaponRange = fields.stockWeaponRange, chronosHitNavigation = fields.chronosHitNavigation }
  reachFields(ctx, npc, id, quote, fields.actorId)
  offer(offers, "objective", chronosFollowUp, npc, id, quote)
end

local function anomalyReadback(ctx, offers, facts)
  local encounter = anomalyEncounter(ctx)
  if not encounter then return end
  local g, world = ctx.g, ctx.world
  local id, count = encounter.CapturePointId, encounter.CapturePointProgress
  local waiting = encounter.InProgress and not id and g.HasWaitUntil and g.HasWaitUntil("StartCapturePoint")
  local status = waiting and "waiting"
  if type(id) == "number" and type(count) == "number" then
    if encounter.Completed == true then status = count >= 100 and "complete" or "failed"
    elseif encounter.InProgress then status = "active" end
  end
  if not status then return end
  local fields = { captureId = id, captureProgress = count, actorSeat = ctx.game.hostSeat,
    actorId = world.primaryActor, generation = world.generation, map = world.map, night = world.night,
    instance = world.instance }
  fact(facts, "anomalyCapture", encounter.Name, status, fields)
  if status == "active" and world.phase == "active" and world.inputAllowed and not ctx.screen and not g.PlayingTextLines
    and anomalyActor(ctx) and g.IdExists({ Id = id }) == true and g.GetName({ Id = id }) == "CapturePoint" then
    offer(offers, "move", "CapturePoint", encounter, id, { mode = "anomalyCapture", purpose = "anomalyCapture",
      required = true, captureId = id, actorSeat = fields.actorSeat, actorId = fields.actorId })
  end
end

local function objectOffer(out, facts, ctx, object, id)
  local g = ctx.g
  if type(object) ~= "table" or object.ObjectId ~= id or object.InUse
    or object.UnuseableWhenDead and object.IsDead or not useable(g, id) then return end
  local map = g.MapState
  local required = map.RoomRequiredObjects and map.RoomRequiredObjects[id] == object
  local handler = doorHandler(object) or object.OnUsedFunctionName
  local key = object.Name or g.GetName({ Id = id }) or "unknown"
  local kind = objectKinds[handler]
  if handler == "OpenSpellScreen" and not spellDrop(g, object) then kind = nil end
  if handler == "UseInspectPoint" and not flashbackInspect(ctx, object, id) then kind = nil end
  if not kind then
    if required or handler or object.NotifyName or object.OnUseEvents and next(object.OnUseEvents) then
      fact(facts, "unknown", key, handler or "stock_use_event", { id = id, required = required or false })
    end
    return
  end
  if handler == "UseConsumableItem" and (object.BlockUse or not eligible(g, object, object.PurchaseRequirements)) then
    return
  end
  if not eligible(g, object, object.OnUsedGameStateRequirements)
    or not eligible(g, object, object.RoomRequiredGameStateRequirements) or not affordable(g, object.ResourceCosts) then
    fact(facts, "locked", key, "requirements_or_cost", { id = id, required = required or false })
    return
  end
  local args = object.OnUsedFunctionArgs or {}
  local fields = { object = key, handler = handler, required = required or handler == "StartFieldsEncounter"
      or handler:match("^UseShipWheel") ~= nil,
    resource = firstResource(object), mode = "use", focused = ctx.load.mapState.ActiveUseTarget == object,
    cost = object.ResourceCosts and costToken(object.ResourceCosts) }
  local freeObstacle = required and (handler == "UseConsumableItem" or handler == "OpenSpellScreen")
    and freeRequiredObstacle(ctx, object, id)
  local freeBoon = config.stageName == "Campaign" and required and handler == "UseLoot"
    and (object.GodLoot == true or trialLoot(object)) and freeRequiredBoonLoot(ctx, object, id)
  if freeBoon and godLootBlocked(ctx, object) then return end
  if config.stageName == "Campaign" and required
    and (freeBoon or handler == "UseLoot" and freeRequiredStackLoot(ctx, object, id) or freeObstacle) then
    -- A retained ActiveUseTarget can outlive physical proximity to the loot.
    local range = tonumber(object.InteractDistance)
    fields.useApproachRange = range and range > 0 and math.min(range, 120) or 120
    if freeBoon then
      if trialLoot(object) then
        fields.purpose, fields.trialLoot = "chaosTrialPickup", true
      else
        fields.purpose, fields.godLoot = "godBoonPickup", true
      end
    end
    if freeObstacle and handler == "UseConsumableItem" and maxHealthDrops[key]
      and type(object.AddMaxHealth) == "number" and object.AddMaxHealth > 0 then
      fields.purpose = "maxHealthPickup"
    end
  end
  if not fields.required and not object.ResourceCosts and not object.AutoActivate
    and (handler == "UseHarvestPoint" or requiredTool[handler]) then
    fields.optional, fields.gathering = true, true
    if combatStarted(ctx.world) then return end
  elseif not fields.required and not object.ResourceCosts and not object.AutoActivate and optionalOpeners[handler] then
    fields.optional = true
  end
  local tool = requiredTool[handler]
  if tool and (not g.HasAccessToTool or not g.HasAccessToTool(tool)) then
    fact(facts, "locked", key, "tool_unavailable", { id = id, tool = tool })
    return
  end
  if handler == "StartCapturePointEncounter" then
    local encounter = anomalyEncounter(ctx)
    if not encounter or ctx.world.phase ~= "active" or not anomalyActor(ctx) or not encounter.InProgress or encounter.Completed
      or encounter.CapturePointId or not g.HasWaitUntil or not g.HasWaitUntil("StartCapturePoint")
      or key ~= "CapturePointSwitch" or g.GetName({ Id = id }) ~= key
      or not activeObstacle(ctx, object, id) or object.ResourceCosts or object.AutoActivate then return end
    fields.required, fields.purpose, fields.useApproachRange = true, "anomalyStart", 120
    fields.actorSeat, fields.actorId = ctx.game.hostSeat, ctx.hero.ObjectId
  elseif handler == "OpenSpellScreen" then
    fields.purpose = "seleneSpell"
  elseif handler == "AttemptUseDoor" then
    if not object.ReadyToUse or not (object.Room or object.ReturnToPreviousRoom or object.ReturnToPreviousRoomName)
      or not g.CheckRoomExitsReady(ctx.room) or g.CheckSpecialDoorRequirement(object) ~= nil
      or object.EncounterCost and (next(ctx.room.ActiveEncounters or {}) or object.EncounterCostStarted) then return end
    key = object.Room and object.Room.Name or object.ReturnToPreviousRoomName or key
    fields.destinationMode = (object.ReturnToPreviousRoom or object.ReturnToPreviousRoomName) and "previous"
      or object.Room and "assigned" or "dynamic"
    if fields.destinationMode == "assigned" then fields.destination = object.Room.Name end
    fields.reward = object.Room and object.Room.ChosenRewardType
    fields.encounterCost = object.EncounterCost
    fields.healthCost = object.HealthCost
    if object.EncounterCost then
      kind, key, fields.required = "interact", fields.object, true
    end
  elseif handler == "DeathAreaSwitchRoom" then
    key = args.Name or key
    if args.Name then
      fields.destination, fields.destinationMode = args.Name, "assigned"
      if object.AutoActivate == true then
        fields.mode, fields.autoActivate = "autoExit", true
      end
    end
  elseif handler == "UseEscapeDoor" or handler == "UseDreamRunDoor" then
    fields.route = handler == "UseDreamRunDoor" and "dream" or args.StartingBiome == "N" and "surface" or "underworld"
    fields.startingBiome = args.StartingBiome or "F"
  elseif handler == "UseNPC" then
    local text = object.NextInteractLines
    if not text or object.ReceivingGift or not eligible(g, object, text.GameStateRequirements)
      or object.RequiresRoomCleared and not ctx.hero.IsDead and not g.CheckRoomExitsReady(ctx.room)
      or object.AggroedEnemyUseText and (next(g.RequiredKillEnemies or {}) or g.IsAggroedUnitBlockingInteract()) then return end
    key = text.Name
    fields.npc = object.Name
    if flashbackNPC(ctx, object, key) then fields.useApproachRange = flashbackApproach(object) end
    if required and postBossChronos(ctx, object, id) and not object.Exiting and not object.AutoActivate
      and not object.ResourceCosts and not object.BaseResourceCosts and not object.HealthCost
      and text.OnQueuedFunctionName == "ChronosNPCSetup" and text.OnQueuedFunctionArgs
      and text.OnQueuedFunctionArgs.RequiredRoomInteraction == true
      and g.IsTextLineEligible and g.IsTextLineEligible(ctx.run, object, text) then
      fields.npcNavigationRevision = 1
    end
  elseif handler == "UseInspectPoint" then
    local text = flashbackInspect(ctx, object, id)
    local recorded = g.GameState and g.GameState.TextLinesRecord
    if not text or not recorded or recorded.HypnosHideAndSeek01 ~= true or recorded.InspectHomerReveal01
      or object.AutoActivate or object.ResourceCosts or not g.IsTextLineEligible
      or not g.IsTextLineEligible(ctx.run, object, text) then return end
    key, fields.purpose, fields.useApproachRange = "InspectHomerReveal01", "flashbackInspect", flashbackApproach(object)
  elseif handler == "UseDummyLoot" then
    if not palaceReturnSource(ctx, object, id) then
      fact(facts, "unknown", key, "unsupported_palace_return_source", { id = id })
      return
    end
    local names = {}
    for name in pairs(object.InteractTextLineSets or {}) do
      local text = palaceReturnText(object, name)
      if text and g.IsTextLineEligible(ctx.run, object, text) == true then names[#names + 1] = name end
    end
    if #names == 0 then
      fact(facts, "locked", key, "stock_palace_dialogue_unavailable", { id = id })
      return
    end
    table.sort(names)
    fields.purpose, fields.palaceTexts = "palaceReturn", table.concat(names, "+")
  elseif handler == "FamilyRescuePresentation" then
    if not familyRescueSource(ctx, object, id) then
      fact(facts, "unknown", key, "unsupported_family_rescue_source", { id = id })
      return
    end
    key, fields.required, fields.purpose = object.UseText, true, "familyRescue"
  elseif handler == "UseScyllaPearl" then
    local amount = object.AddResources and object.AddResources.MixerGBoss
    if not ctx.load.name:match("^G_Boss0[12]$") or not required or key ~= "MixerGBossDrop"
      or not activeObstacle(ctx, object, id) or type(amount) ~= "number"
      or amount <= 0 or amount >= math.huge or math.floor(amount) ~= amount then
      fact(facts, "unknown", key, "unsupported_scylla_pearl_source", { id = id })
      return
    end
    fields.resource, fields.grantAmount = "MixerGBoss", amount
  elseif handler == "UseCauldronCookComplete" then
    local cooked = g.GameState and g.GameState.CookStatus and g.GameState.CookStatus[id]
    if not cooked or cooked.TimeRemaining > 0 then return end
    fields.ready, fields.purpose = true, "alchemy"
    if cooked.ItemName == "WorldUpgradeMixerShadow" then fields.resource = "MixerShadow" end
  elseif handler:match("^UseShipWheel") ~= nil then
    if not object.ReadyToUse or not g.HasWaitUntil("ShipsEncounterSelected") then return end
    fields.reward = object.ChosenRewardType
  elseif handler == "UseShovelPoint" then
    fields.resource = shovelSeeds[ctx.room.RoomSetName]
  elseif handler == "UsePickaxePoint" then
    if type(object.ResourceName) ~= "string" or type(object.Health) ~= "number" or object.Health <= 0 then
      fact(facts, "unknown", key, "stock_mining_node_unavailable", { id = id })
      return
    end
    if map.HostilePolymorph or g.HasFamiliarTool and g.HasFamiliarTool("ToolPickaxe") and not map.FamiliarUnit
      or g.CheckCooldownNoTrigger and not g.CheckCooldownNoTrigger("UsePickaxePoint", 0.75, true) then return end
    fields.resource, fields.nodeHealth = object.ResourceName, object.Health
  elseif handler == "UseGardenPlot" then
    if object.SeedName then
      if object.ReadyForHarvest ~= true then return end
      local seed = g.GardenData and g.GardenData.Seeds[object.SeedName]
      local outcome = seed and #seed.RandomOutcomes == 1 and seed.RandomOutcomes[1]
      fields.resource = outcome and firstResource(outcome)
      fields.ready, fields.purpose = true, "harvest"
      local resource, count = gardenCrop(g, object, id)
      if ctx.load.name == "Hub_Main" and not required and resource then
        if g.CheckCooldownNoTrigger and not g.CheckCooldownNoTrigger("UsedGardenPlot", 0.75) then return end
        fields.resource, fields.grantAmount = resource, count
        fields.seed, fields.plotSerial = object.SeedName, object.TimesUsed
        fields.optional, fields.gardenNavigationRevision = true, gardenNavigationRevision
      end
    end
  end
  if (handler == "UseLoot" or object.BlockedLootInteractionText
    or handler == "UseConsumableItem" and object.EnemiesBlockInteraction) and not ctx.room.AlwaysAllowLootInteraction then
    for _, enemy in pairs(g.ActiveEnemies or {}) do
      if enemy.BlocksLootInteraction then return end
    end
  end
  reachFields(ctx, object, id, fields)
  if fields.trialLoot then
    local distance = trialUseOffer(ctx, object, id, fields)
    if distance then
      fields.primaryDistance = fields.distance
      fields.distance = math.floor(distance)
    end
  elseif fields.purpose == "maxHealthPickup" then
    partyHeartOffer(ctx, object, id, fields)
  end
  offer(out, kind, key, object, id, fields)
end

local function giftOffer(out, ctx, target, id)
  local g = ctx.g
  if type(target) ~= "table" or target.ObjectId ~= id or not target.GiftTextLineSets
    or target.ReceivingGift or target.ReceiveGiftFunctionName or target.MetaConversionEligible
    or not useable(g, id) or not g.CanReceiveGift or g.CanReceiveGift(target) ~= true then return end
  for _, text in pairs(target.GiftTextLineSets) do
    if text.Cost and affordable(g, text.Cost)
      and g.IsTextLineEligible(ctx.run, target, text, nil, nil, { Spending = text.Cost }) then
      offer(out, "gift", text.Name, target, id, { mode = "giftOpen", npc = target.Name, cost = costToken(text.Cost) })
    end
  end
end

local closeHandlers = {
  CloseGhostAdminScreen = true, CloseQuestLogScreen = true, CloseKeepsakeRackScreen = true,
  CloseMarketScreen = true, CloseGardenScreen = true, CloseWeaponShopScreen = true,
  CloseMetaUpgradeCardScreen = true, CloseInventoryScreen = true, KeepsakeScreenClose = true,
}

local browseHandlers = {
  GhostAdminScrollUp = "Up", GhostAdminScrollDown = "Down", GhostAdminSelectCategory = "tab",
  GhostAdminNextCategory = "next", GhostAdminPrevCategory = "previous",
  QuestLogScrollUp = "Up", QuestLogScrollDown = "Down",
  WeaponShopScreenSelectCategory = "tab", MarketScreenSelectCategory = "tab",
}

local function browseTarget(screen, button, direction, fields)
  local offset, page, items = screen.ScrollOffset, screen.ItemsPerPage, screen.NumItems
  fields.offset = offset or 0
  fields.category = screen.ActiveCategoryIndex or screen.CategoryIndex or 0
  if direction == "Up" or direction == "Down" then
    if type(offset) ~= "number" or type(page) ~= "number" or page <= 0 or type(items) ~= "number" then return end
    if direction == "Up" and offset <= 0 or direction == "Down" and offset + page >= items then return end
    fields.direction = direction
    fields.targetOffset = offset + (direction == "Up" and -page or page)
    return true
  end
  local categories = screen.ItemCategories
  if type(categories) ~= "table" or fields.category <= 0 then return end
  local target = button.CategoryIndex
  if direction == "next" or direction == "previous" then
    if type(screen.NumCategories) ~= "number" or screen.NumCategories <= 1 or #categories <= 1 then return end
    target = (fields.category - 1 + (direction == "next" and 1 or -1)) % #categories + 1
    local component = screen.Components["Category" .. target]
    if not component or component.CategoryIndex ~= target then return end
  end
  local data = target and categories[target]
  if not data or data.Locked or target == fields.category then return end
  fields.targetCategory = target
  return true
end

local function observingObject(state, g, source)
  local request = state.pending
  local move = request and request.move
  if move and move.action.subject == source
    and (not move.lease or move.lease.dispatched)
    and g.CurrentRun == move.scope.run and g.SessionMapState == move.scope.load.mapState
    and g.SessionState.MapLoads == move.scope.world.generation then return move end
end

local exitObservers = { DeathAreaSwitchRoom = true, UseEscapeDoor = true, UseDreamRunDoor = true, AttemptUseDoor = true }

local anomalyPresentationName = "ExitToAnomalyPresentation"

local function anomalyDoor(g, door)
  local destination = door and door.Room
  return destination and destination.PrevRoomExitFunctionName == anomalyPresentationName
    and type(destination.Name) == "string" and destination.Name:match("^B_Combat%d+$")
    and door.InUse == true and g.MapState and g.MapState.OfferedExitDoors
    and g.MapState.OfferedExitDoors[door.ObjectId] == door
end

local function observeNativeUse(state, g, name, source, args, current, originalHit)
  if name == "CheckTyphonReward" or name == "CheckTyphonRewardReturned" or name == "CreateConsumableItem" then
    return Guardian.observeTyphonReward(state, g, name, source, args, current, originalHit)
  end
  if name == "notifyExistingWaiters" then
    local room = g.CurrentRun and g.CurrentRun.CurrentRoom
    if source == "CreditsScrollEnded" and room and room.Name == "EndCredits01" and g.SessionMapState
      and g.SessionMapState.PauseMusicOnPauseScreen == true and args ~= true then
      state.creditsScrollGeneration = g.SessionState.MapLoads
      state.creditsTimerWaiting = g.HasWaitUntil(source)
    end
    return
  end
  if name == chronosOnHit then
    local move = observingObject(state, g, source)
    local hit = originalHit
    if move and move.action.fields.mode == "chronosHit" and (move.attackSamples or move.attackSubmitting)
      and not move.hitWeapon and not source.DoingOnHitConversation and not g.PlayingTextLines and type(hit) == "table"
      and hit.Victim == source and hit.AttackerId == move.scope.hero.ObjectId
      and (not hit.AttackerTable or hit.AttackerTable == move.scope.hero) and not hit.EffectName then
      local equipped, weapon = move.action.fields.weapon, hit.SourceWeapon
      local linked = g.WeaponSets and g.WeaponSets.LinkedWeaponUpgrades
      if type(weapon) == "string" and (weapon == equipped or linked
        and not weapon:match("Dash") and not weapon:match("Charged") and not weapon:match("Special")) then
        if weapon == equipped then move.hitWeapon = weapon end
        for _, name in ipairs(linked and linked[equipped] or {}) do
          if name == weapon then move.hitWeapon = weapon end
        end
      end
    end
    return
  end
  if name == "ChronosExit" or name == "ChronosExitReturned" then
    local visit, run = state.chronosReveal, g.CurrentRun
    if visit and visit.dialogueObserved and visit.source == source and visit.scope.run == run
      and visit.scope.room == run.CurrentRoom and visit.scope.hero == run.Hero
      and g.SessionMapState == visit.scope.load.mapState and g.SessionState.MapLoads == visit.scope.world.generation then
      local required = g.MapState and g.MapState.RoomRequiredObjects
      if name == "ChronosExit" and type(current) == "table" and current.Name == chronosFollowUp
        and required and required[source.ObjectId] == source then
        visit.exitStarted = true
      elseif name == "ChronosExitReturned" and visit.exitStarted and source.Exiting == true
        and required and required[source.ObjectId] == nil then
        visit.exited = true
      end
    end
    return
  end
  if name == anomalyPresentationName or name == "ExitToAnomalyPresentationReturned" or name == "LoadMap" then
    local exit = state.anomalyExit
    local run = g.CurrentRun
    if not exit or run ~= exit.scope.run or run.Hero ~= exit.scope.hero
      or g.SessionMapState ~= exit.scope.load.mapState or g.SessionState.MapLoads ~= exit.scope.world.generation then return end
    if name == "LoadMap" then
      local history = run.RoomHistory
      if type(source) == "table" and source.Name == exit.destination.Name
        and run.CurrentRoom == exit.destination and history and history[#history] == exit.scope.room
        and (exit.presentationReturned or exit.adopted and g.ActiveScreens and not g.ActiveScreens.Dialog
          and not g.HasWaitUntil("NarrativeLineNextInput")) then
        exit.loadObserved = true
      end
    elseif source == run and args == exit.door and run.CurrentRoom == exit.scope.room
      and exit.scope.room.Leaving == true and anomalyDoor(g, args) then
      if name == anomalyPresentationName then exit.presentationObserved = true
      elseif exit.presentationObserved then exit.presentationReturned = true end
    end
    return
  end
  if name == "HandleUpgradeChoiceSelection" or name == "HandleUpgradeChoiceSelectionReturned"
    or name == "AddTraitToHeroReturned" then
    local request = state.pending
    local selection = request and request.trialChoice
    if selection and request.row.dispatched and g.CurrentRun == selection.scope.run
      and g.CurrentRun.Hero == selection.scope.hero then
      if name == "AddTraitToHeroReturned" then
        if selection.observed and not selection.returned and not selection.grant
          and type(source) == "table" and source.FromLoot == true
          and source.TraitData == selection.data and type(args) == "table" and not selection.before[args] then
          selection.grant = args
        end
      elseif selection.screen == source and selection.button == args then
        if name == "HandleUpgradeChoiceSelection" then selection.observed = true
        elseif selection.observed then selection.returned = true end
      end
    end
    return
  end
  if name == "TradeScreenDecline" or name == "TradeScreenDeclineReturned" then
    local request = state.pending
    local trade = request and request.trade
    if trade and request.row.dispatched and trade.screen == source and trade.button == args then
      if name == "TradeScreenDecline" then
        trade.observed = true
      elseif trade.observed then
        trade.returned = true
      end
    end
    return
  end
  if name == "AddMaxHealth" then
    -- The stock call is AddMaxHealth(amount, consumable, args).
    local move = observingObject(state, g, args)
    if move and move.healthPickup and source == args.AddMaxHealth and g.CurrentRun.Hero == move.scope.hero then
      move.healthPickup.addObserved = true
    end
    return
  end
  if name == "Kill" or name == "HealthTickDecrementPresentation" then
    local move = observingObject(state, g, source)
    if move and move.action.fields.purpose == "arachneCocoon" and move.attackSamples
      and g.MapState.ActiveObstacles == move.obstacles and move.obstacles[source.ObjectId] == source
      and g.CurrentRun.Hero == move.scope.hero and args and source.HealthTicks <= 0 then
      local actorId = move.action.fields.actorId
      if args.AttackerId and args.AttackerId ~= actorId
        or args.AttackerTable and args.AttackerTable ~= move.actor then
        move.foreignCocoonHit = true
      elseif args.AttackerId == actorId and (name ~= "Kill" or args.Killed == true) then
        local weapons = g.WeaponSetLookups and g.WeaponSetLookups.HeroPrimaryWeaponsLinked
        local weapon = args.SourceWeapon
        if not args.EffectName and weapons and weapons[weapon]
          and not weapon:match("Dash") and not weapon:match("Charged") and not weapon:match("Special") then
          move.cocoonWeapon = weapon
        end
      end
    end
    return
  end
  if name == "AcceptAndCloseSpellScreen" then
    local selection = state.pending and state.pending.spell
    if selection and selection.screen == source and selection.button == args then selection.observed = true end
    return
  end
  if name == "DisplayTextLine" then
    state.dialogueSerial = (state.dialogueSerial or 0) + 1
    state.dialogue = { screen = source, source = args, line = current, serial = state.dialogueSerial }
    return
  end
  if name == "CloseRunClearScreen" then
    local parent = state.pending
    local child = parent and parent.presentation
    if child and child.row.dispatched and child.view.screen == source and child.view.button == args then
      child.closeObserved = true
    end
    return
  end
  if name == "LeaveRoom" then
    local run, door = source, args
    local move = observingObject(state, g, door)
    if move and move.exitObserved and run == move.scope.run and door.Room then
      if move.action.fields.purpose == "guardianExit" then
        if run.CurrentRoom == move.scope.room and move.action.fields.destination == door.Room.Name then
          move.exitObserved.guardianDestination = door.Room
          local row = state.pending.row
          row.handlerObserved, row.sourceId, row.sourceName = move.exitObserved.handler, door.ObjectId, door.Name
        end
      elseif not move.lease and not move.action.fields.doorNavigation then
        move.exitObserved.destination = door.Room.Name
      end
      if (move.action.fields.survivorExitRetryFor or move.action.fields.doorNavigation)
        and move.action.fields.destination == door.Room.Name then
        move.exitObserved.stockLeave = true
      end
      if move.exitObserved.handler == "AttemptUseDoor" and anomalyDoor(g, door)
        and move.action.fields.destinationMode == "assigned" and move.action.fields.destination == door.Room.Name
        and allConnected(move.scope.game) then
        local row = state.pending.row
        state.anomalyExit = { row = row, scope = move.scope, door = door, destination = door.Room }
        row.sourceId, row.sourceName, row.handlerObserved = door.ObjectId, door.Name, "AttemptUseDoor"
      end
    end
    return
  end
  local move = observingObject(state, g, source)
  if not move or move.action.fields.handler ~= name then return end
  local fields = move.action.fields
  local freeBoon = fields.godLoot or fields.trialLoot
  if freeBoon and current ~= (move.chaosUseActor or move.scope.hero) then return end
  if fields.purpose == "maxHealthPickup" and fields.lootNavigation and current ~= move.chaosUseActor then return end
  if move.scope.world.flashback and fields.useApproachRange and current ~= move.scope.hero then return end
  if fields.requiredUseRetryFor and move.lease and current ~= move.lease.actor then return end
  if fields.npcNavigationRevision and current ~= move.scope.hero then return end
  if name == "StartCapturePointEncounter" and current ~= move.scope.hero then return end
  if (name == "UseScyllaPearl" or name == "OpenSpellScreen") and move.lease and current ~= move.lease.actor then return end
  local auto = fields.mode == "autoExit" and source.AutoActivate == true
  if not (move.pressed or move.pressSubmitting or move.directNPCDispatched or move.chaosUseDispatched
    or auto or move.lease and move.lease.dispatched) then return end
  if exitObservers[name] then
    if move.action.kind == "exit" and (name ~= "DeathAreaSwitchRoom" or args and args.Name == fields.destination)
      and (not fields.startingBiome or args and (args.StartingBiome or "F") == fields.startingBiome)
      and (name ~= "AttemptUseDoor" or source.ReadyToUse and not source.InUse
        and not source.EncounterCost and g.CheckRoomExitsReady(move.scope.room)
        and g.CheckSpecialDoorRequirement(source) == nil) then
      move.exitObserved = { handler = name, auto = auto, route = fields.route,
        biome = fields.startingBiome, destination = fields.destination }
      if fields.doorNavigation and state.pending then
        local row = state.pending.row
        row.handlerObserved, row.sourceId, row.sourceName = name, source.ObjectId, source.Name
      end
    end
  else
    move.interactionObserved = name
    if freeBoon and not move.boonUseObserved then
      move.boonUseObserved = true
      move.boonMoneyBefore = g.GetResourceAmount and g.GetResourceAmount("Money")
    end
    if name == "UseConsumableItem" and fields.purpose == "maxHealthPickup" and not move.healthPickup
      and g.GetResourceAmount and g.CurrentRun.Hero == move.scope.hero then
      move.healthPickup = { maxHp = move.scope.hero.MaxHealth, money = g.GetResourceAmount("Money") }
    end
    if fields.requiredUseRetryFor and move.lease and move.resourceBefore == nil then
      move.resourceBefore = g.GetResourceAmount(fields.resource)
    elseif name == "OpenSpellScreen" then
      state.spellPickup = { scope = move.scope, source = source, required = fields.required, lease = move.lease }
    end
    if name == "UsePickaxePoint" and not move.mining then
      move.mining = { health = source.Health, amount = g.GetResourceAmount(source.ResourceName) }
    elseif name == "UseScyllaPearl" and move.pearlBefore == nil then
      move.pearlBefore = g.GetResourceAmount("MixerGBoss")
    elseif name == "UseGardenPlot" and fields.gardenNavigationRevision and move.harvestBefore == nil then
      local resource, count = gardenCrop(g, source, source.ObjectId)
      if resource == fields.resource and count == fields.grantAmount and source.SeedName == fields.seed
        and source.TimesUsed == fields.plotSerial then
        move.harvestBefore = g.GetResourceAmount(resource)
      end
    end
  end
end

local function installObservers(state, g, game)
  local hooks = game.campaignNativeObservers
  if not hooks then
    hooks = { wrappers = {} }
    game.campaignNativeObservers = hooks
  end
  hooks.state, hooks.observe = state, observeNativeUse
  local function bind(name, after, observeResult)
    local original = g[name]
    if type(original) ~= "function" or hooks.wrappers[name] then return end
    local wrapper = function(...)
      pcall(hooks.observe, hooks.state, g, name, ...)
      if after then
        local results = table.pack(original(...))
        if observeResult then
          pcall(hooks.observe, hooks.state, g, after, (...), results[1])
        else
          pcall(hooks.observe, hooks.state, g, after, ...)
        end
        return table.unpack(results, 1, results.n)
      end
      return original(...)
    end
    hooks.wrappers[name], g[name] = wrapper, wrapper
  end
  bind("DisplayTextLine")
  if config.stageName == "EndingCredits" then bind("notifyExistingWaiters") end
  bind(chronosOnHit)
  bind("ChronosExit", "ChronosExitReturned")
  bind("CloseRunClearScreen")
  bind("LeaveRoom")
  if Guardian.configuration(config) and config.stageGuardian.name == "Typhon" then
    bind("CheckTyphonReward", "CheckTyphonRewardReturned")
    bind("CreateConsumableItem")
  end
  bind(anomalyPresentationName, "ExitToAnomalyPresentationReturned")
  bind("LoadMap")
  bind("AcceptAndCloseSpellScreen")
  bind("TradeScreenDecline", "TradeScreenDeclineReturned")
  bind("HandleUpgradeChoiceSelection", "HandleUpgradeChoiceSelectionReturned")
  bind("AddTraitToHero", "AddTraitToHeroReturned", true)
  bind("AddMaxHealth")
  bind("Kill")
  bind("HealthTickDecrementPresentation")
  for name in pairs(exitObservers) do bind(name) end
  for name, kind in pairs(objectKinds) do
    if kind ~= "exit" then bind(name) end
  end
  local openTray = g.OpenTraitTrayScreen
  if type(openTray) == "function" and not hooks.wrappers.OpenTraitTrayScreen then
    local wrapper = function(args)
      local screen = g.ActiveScreens and g.ActiveScreens.RunClear
      local parent = hooks.state.pending
      local paired = screen and parent and parent.kill and args and args.SkipInputHandlers == true
        and args.AutoPin == true and args.HideCloseButton == true and args.HideBounty == true
        and args.OverwriteSelf and args.OverwriteSelf.IgnoreOtherScreenInput == false
      local tray = openTray(args)
      if paired and g.ActiveScreens.RunClear == screen and g.ActiveScreens.TraitTrayScreen == tray then
        parent.runClearPair = { screen = screen, tray = tray }
      end
      return tray
    end
    hooks.wrappers.OpenTraitTrayScreen, g.OpenTraitTrayScreen = wrapper, wrapper
  end
end

local spellSurvivor

local function spellButton(ctx, component, button, pickup)
  local g, screen = ctx.g, ctx.screen
  local spell = g.SpellData and g.SpellData[button.SpellName]
  local lease = pickup and pickup.source == screen.Source and pickup.lease
  return screen.Name == "SpellScreen" and spellDropWaiter(g, screen) == "ScreenInputSpellScreen"
    and ctx.hero and not ctx.world.handlingDeath and not ctx.room.Leaving
    and (lease and spellSurvivor(pickup.scope, ctx, lease)
      or not lease and not ctx.world.primaryDown and ctx.game:PrimaryAlive(ctx.room, ctx.hero))
    and type(component) == "string" and component:match("^PurchaseButton[1-3]$")
    and button.Screen == screen and button.OnPressedFunctionName == "AcceptAndCloseSpellScreen"
    and spell and spell.Name == button.SpellName and spell.TraitName == button.TraitName
    and useable(g, button.Id)
end

local tradeDeclineEvent = "ScreenInputTradeScreen"
local tradeDeclineHandler = "TradeScreenDecline"

local function tradeDeclineTarget(ctx)
  local g, screen = ctx.g, ctx.screen
  if config.stageName ~= "Campaign" or not ctx.load or ctx.world.dream or ctx.world.handlingDeath
    or not ctx.world.inputAllowed or ctx.world.primaryDown or not ctx.game:PrimaryAlive(ctx.room, ctx.hero)
    or not ctx.encounter or ctx.encounter.Name ~= "NemesisRandomEvent" or not ctx.encounter.Completed
    or not screen or screen.Name ~= "TradeScreen" or screen.KeepOpen ~= true
    or not g.ActiveScreens or g.ActiveScreens.TradeScreen ~= screen or not g.HasWaitUntil(tradeDeclineEvent)
    or type(g.TradeScreenDecline) ~= "function" then return end
  local source = screen.Source
  local id = source and source.ObjectId
  local required = g.MapState and g.MapState.RoomRequiredObjects
  if type(id) ~= "number" or id <= 0 or source.Name ~= "NPC_Nemesis_01" or source.Accepted
    or g.IdExists({ Id = id }) ~= true or not g.ActiveEnemies or g.ActiveEnemies[id] ~= source
    or not required or required[id] ~= source or ctx.load.mapState.Nemesis ~= source
    or type(screen.Args) ~= "table" or type(screen.ChosenGiveOption) ~= "table"
    or screen.ChosenGiveOption.SellTrait ~= true or type(screen.ChosenGetOption) ~= "table" then return end
  local exitEvent
  for _, event in pairs(source.PostTradeEvents or {}) do
    if type(event) == "table" and event.FunctionName == "NemesisPostTradeCheckExits" then exitEvent = true end
  end
  local button = screen.Components and screen.Components.CloseButton
  if not exitEvent or not button or button.Screen ~= screen or button.OnPressedFunctionName ~= tradeDeclineHandler
    or not useable(g, button.Id) then return end
  -- OpenTradeScreen displays the first live trait instance from the stock one-item sale list.
  local index, sale = next(ctx.room.SellOptions or {})
  if not sale or next(ctx.room.SellOptions, index) or type(sale.Name) ~= "string" then return end
  local list = ctx.hero.TraitDictionary and ctx.hero.TraitDictionary[sale.Name]
  if not list or not list[1] or list[1].Name ~= sale.Name then return end
  return button, source, list, sale.Name
end

local trialChoiceHandler = "HandleUpgradeChoiceSelection"
local trialChoiceEvent = "ScreenInputUpgradeChoice"

local function trialChoiceSource(ctx)
  local screen, g = ctx.screen, ctx.g
  local source = screen and screen.Source
  return config.stageName == "Campaign" and ctx.load and not ctx.world.hub and not ctx.world.dream
    and not ctx.world.primaryDown and not ctx.world.handlingDeath and ctx.hero and ctx.world.primaryActor == ctx.hero.ObjectId
    and screen and screen.Name == "UpgradeChoice" and screen.KeepOpen == true and not screen.ChoiceMade
    and g.ScreenAnchors and g.ScreenAnchors.ChoiceScreen == screen and g.CurrentLootData == source
    and trialLoot(source) and freeRequiredBoonLoot(ctx, source, source.ObjectId) and source or nil
end

local function trialChoiceOption(screen, source, button, item)
  local data = button.Data
  local curse, blessing = item.SecondaryItemName, item.ItemName
  local expiry = data and data.OnExpire and data.OnExpire.TraitData
  return type(curse) == "string" and type(blessing) == "string" and safe(curse) == curse and safe(blessing) == blessing
    and button.Screen == screen and button.LootData == source and button.Type == "TransformingTrait"
    and data and data.Name == curse and expiry and expiry.Name == blessing
end

local function screenOffer(out, facts, ctx)
  local g, screen = ctx.g, ctx.screen
  if not screen or not g.HasWaitUntil then return end
  local state = stateFor(ctx.game)
  local dialogue = state.dialogue
  if screen.Name == "Dialog" and g.HasWaitUntil("NarrativeLineNextInput") then
    ctx.world.dialogue, ctx.world.line, ctx.world.waiter = screen.ClipboardText, dialogue and dialogue.serial, "NarrativeLineNextInput"
    local lineState = dialogue and dialogue.screen == screen and dialogue or screen
    offer(out, "advance", screen.ClipboardText or "Dialog", lineState, nil,
      { mode = "notify", event = "NarrativeLineNextInput" })
  elseif screen.Name == "Dialog" and g.HasWaitUntil("NarrativeLineChoiceInput") then
    ctx.world.dialogue, ctx.world.line, ctx.world.waiter = screen.ClipboardText, dialogue and dialogue.serial, "NarrativeLineChoiceInput"
    local choices = dialogue and dialogue.screen == screen and dialogue.line.Choices
    if choices and #choices == #(screen.ChoiceIds or {}) and ctx.game:InputAllowed() then
      for index, choice in ipairs(choices) do
        local id = screen.ChoiceIds[index]
        if useable(g, id) then
          offer(out, "choice", choice.ChoiceText, dialogue, id,
            { mode = "notify", event = "NarrativeLineChoiceInput", source = screen.ClipboardText })
        end
      end
    else
      fact(facts, "unknown", screen.ClipboardText or "Dialog", "narrative_choice_unidentified")
    end
  end
  local event = "ScreenInput" .. (screen.Name or "")
  if screen.Name ~= "Dialog" and screen.Components then
    if state.menuScreen ~= screen then
      state.menuScreen, state.menuSerial = screen, (state.menuSerial or 0) + 1
    end
    local world = ctx.world
    world.menuInstance = state.menuSerial
    world.menuCategory = screen.ActiveCategoryIndex or screen.CategoryIndex or 0
    world.menuOffset = screen.ScrollOffset or 0
    world.menuNumCategories = screen.NumCategories
    world.menuNumItems, world.menuItemsPerPage = screen.NumItems, screen.ItemsPerPage
    world.menuReady = false
    if type(screen.ItemsPerPage) == "number" and screen.ItemsPerPage > 0 and type(screen.NumItems) == "number" then
      world.menuMinOffset = 0
      world.menuMaxOffset = math.max(0, math.floor((screen.NumItems - 1) / screen.ItemsPerPage)) * screen.ItemsPerPage
    end
  end
  if screen.KeepOpen ~= true or not ctx.game:InputAllowed() or not g.HasWaitUntil(event) then return end
  for _, other in pairs(g.ActiveScreens or {}) do
    if other ~= screen and other.IgnoreOtherScreenInput then return end
  end
  if ctx.world.menuInstance then ctx.world.menuReady = true end
  if screen.Name == "TradeScreen" then
    local button, source, traits, name = tradeDeclineTarget(ctx)
    if button then
      local world = ctx.world
      world.tradeSourceId, world.tradeSourceName = source.ObjectId, source.Name
      world.tradeDeclineId, world.tradeTrait, world.tradeWaiter = button.Id, name, event
      if state.tradeDeclineScreen ~= screen then
        offer(out, "close", "TradeScreen", button, button.Id, { mode = "notify", event = event,
          handler = tradeDeclineHandler, source = source.Name, sourceId = source.ObjectId,
          menuInstance = world.menuInstance, traitName = name, traitCount = #traits })
      end
    end
    return
  end
  local trialSource = trialChoiceSource(ctx)
  for component, button in pairs(screen.Components or {}) do
    if useable(g, button.Id) then
      local handler = button.OnPressedFunctionName
      local data = button.Data
      local fields = { mode = "notify", event = event, handler = handler, source = screen.Source and screen.Source.Name }
      local key = data and data.Name
      if screen.Name == "QuestLog" and button.OnMouseOverFunctionName == "MouseOverQuest"
        and key and not (g.GameState.QuestsViewed or {})[key] then
        offer(out, "questView", key, button, button.Id, { mode = "questView" })
      end
      local pickup = handler == "AcceptAndCloseSpellScreen" and state.spellPickup
      if handler == "AcceptAndCloseSpellScreen" and spellButton(ctx, component, button, pickup) then
        if pickup and pickup.scope.load == ctx.load and pickup.source == screen.Source then
          fields.required = pickup.required
        end
        if ctx.world.primaryDown then
          fields.survivorSeat, fields.survivorActor = pickup.lease.seat, pickup.lease.actor.ObjectId
          fields.spellOwnerSeat, fields.spellOwnerActor = ctx.game.hostSeat, ctx.hero.ObjectId
        end
        fields.sourceId = screen.Source.ObjectId
        fields.spellName, fields.traitName = button.SpellName, button.TraitName
        offer(out, "spell", button.SpellName, button, button.Id, fields)
      elseif handler == "HandleUpgradeChoiceSelection" and not screen.ChoiceMade then
        local stockItems = screen.Source and screen.Source.UpgradeOptions
        local item = stockItems and stockItems[button.Index]
        if item and not item.Blocked and button.LootData == screen.Source then
          fields.seat, fields.rarity = ctx.game.hostSeat, data and data.Rarity
          if trialSource and item.Type == "TransformingTrait" then
            if trialChoiceOption(screen, trialSource, button, item) and state.trialChoiceScreen ~= screen then
              fields.purpose, fields.trialLoot = "chaosTrialPick", true
              fields.sourceId, fields.menuInstance = trialSource.ObjectId, ctx.world.menuInstance
              fields.curseTrait, fields.blessingTrait = item.SecondaryItemName, item.ItemName
              offer(out, "boon", item.ItemName, button, button.Id, fields)
            end
          elseif state.trialChoiceScreen ~= screen then
            offer(out, "boon", item.ItemName or key, button, button.Id, fields)
          end
        end
      elseif handler == "CashOutQuest" and key and g.GameState.QuestStatus[key] == "Complete"
        and eligible(g, data, data.CompleteGameStateRequirements) then
        offer(out, key == "QuestRescueFatesTrue" and "claim" or "quest", key, button, button.Id, fields)
      elseif handler == "HandleGhostAdminPurchase" and key and not button.Purchased then
        if (button.Free or affordable(g, data.Cost)) and eligible(g, data, data.PurchaseRequirements) then
          fields.cost = button.Free and "free" or costToken(data.Cost)
          offer(out, "recipe", key, button, button.Id, fields)
        else
          fact(facts, "locked", key, "requirements_or_cost")
        end
      elseif closeHandlers[handler] then
        offer(out, "close", screen.Name, button, button.Id, fields)
      elseif handler == "HandleUpgradeToggle" and data and data.Unlocked and not button.Blocked then
        offer(out, "equip", data.Gift, button, button.Id, fields)
      elseif handler == "GardenPlantSeed" and button.ResourceData
        and g.HasResource(button.ResourceData.Name, 1) then
        fields.cost = button.ResourceData.Name .. "/1"
        offer(out, "plant", button.ResourceData.Name, button, button.Id, fields)
      elseif handler == "GiveSelectedGift" and button.ResourceData and button.TextLines
        and screen.Args and screen.Args.GiftTarget and affordable(g, button.TextLines.Cost)
        and g.CanReceiveGift(screen.Args.GiftTarget) == true then
        fields.resource = button.ResourceData.Name
        fields.cost = costToken(button.TextLines.Cost)
        offer(out, "gift", button.TextLines.Name, button, button.Id, fields)
      elseif handler == "HandleWeaponShopPurchase" and key and weaponPurchaseButton(g, screen, button) and
        not (g.GameState.WeaponsUnlocked or {})[key] and
        (button.Free or affordable(g, data.Cost)) and eligible(g, data, data.PurchaseRequirements) then
        fields.cost = button.Free and "free" or costToken(data.Cost)
        fields.mode = "weaponCraft"
        offer(out, "craft", key, button, button.Id, fields)
      elseif handler == "HandleMarketPurchase" and data and not data.SoldOut and not data.HasUnmetRequirements
        and affordable(g, data.Cost) and eligible(g, data, data.PurchaseRequirements) then
        fields.resource = data.BuyName
        fields.cost = costToken(data.Cost)
        offer(out, "buy", data.BuyName, button, button.Id, fields)
      elseif browseHandlers[handler] then
        if browseTarget(screen, button, browseHandlers[handler], fields) then
          offer(out, "browse", key or handler, button, button.Id, fields)
        end
      elseif handler then
        fact(facts, "unknown", key or handler, "screen_button", { id = button.Id, screen = screen.Name })
      end
    end
  end
end

local function pendingSurvivorUse(ctx)
  local down = PrimaryDown.active(ctx.game, ctx.g)
  return down and down.usePending
end

local function guardianSettled(ctx)
  local world = ctx.world
  return world.scoped and world.encounterState == "complete" and not world.dream
end

local function guardianSettlementOffers(offers, facts, ctx)
  local g, room = ctx.g, ctx.room
  if not guardianSettled(ctx) or g.PlayingTextLines or not ctx.world.inputAllowed
    or not ctx.hero or not ctx.game:PrimaryAlive(room, ctx.hero) or not g.MapState then return end
  local map = g.MapState
  local bonus = Guardian.typhonReward(stateFor(ctx.game), ctx)
  for id, object in pairs(map.RoomRequiredObjects or {}) do
    local handler = object.OnUsedFunctionName
    if (object.Name == room.ForcedReward and object.Name == room.ChosenRewardType or object == bonus)
      and activeObstacle(ctx, object, id)
      and (handler == "UseConsumableItem" or handler == "UseScyllaPearl")
      and not object.AutoActivate and not object.BlockUse and not object.RespawnAfterUse
      and zeroResourceCost(object.ResourceCosts) and zeroResourceCost(object.BaseResourceCosts)
      and eligible(g, object, object.PurchaseRequirements) then
      objectOffer(offers, facts, ctx, object, id)
    end
  end
  if ctx.world.required ~= 0 or not room.ExitsUnlocked then return end
  for id, door in pairs(map.OfferedExitDoors or {}) do
    if door.Room and (not room.LinkedRoom or room.LinkedRoom == door.Room.Name) and room.ExitDoorRooms
      and room.ExitDoorRooms[id] == door.Room.Name and doorHandler(door) == "AttemptUseDoor"
      and not (door.AutoActivate or door.EncounterCost or door.HealthCost or door.ReturnToPreviousRoom
        or door.ReturnToPreviousRoomName or door.ResourceCosts) then
      objectOffer(offers, facts, ctx, door, id)
    end
  end
  for _, action in pairs(offers) do
    if action.kind == "exit" then action.fields.purpose = "guardianExit" end
  end
end

local function collect(ctx, pendingClear)
  local g, game, world = ctx.g, ctx.game, ctx.world
  local offers, facts = {}, {}
  local encounter, room = ctx.encounter, ctx.room
  world.encounter = encounter and encounter.Name or "none"
  world.encounterState = not encounter and "none" or encounter.Completed and "complete"
    or encounter.InProgress and "active" or "unknown"
  world.wave = encounter and encounter.CurrentWaveNum or "none"
  world.required = ctx.load and count(g.MapState and g.MapState.RoomRequiredObjects) or "unknown"
  world.hostiles = "unknown"
  if config.stageName == "HadesSpear" then
    if not ctx.load or ctx.load.name ~= config.stageMap then return offers, facts end
    local active = g.MapState.ActiveObstacles or {}
    local spear = active[800279]
    local gs, run = g.GameState, ctx.run
    fact(facts, "spear", "HadesSpear01", spear and "registered" or "absent", {
      id = spear and spear.ObjectId, handler = spear and spear.OnUsedFunctionName,
      useable = spear and useable(g, spear.ObjectId) or false,
      prior = gs.TextLinesRecord.ZagreusPastMeeting04_3 == true, later = gs.TextLinesRecord.ZagreusPastMeeting05 == true,
      dream = ctx.room.InDreamState == true, bedUses = run.UseRecord.DreamBed01 or 0,
      uses = gs.UseRecord.HadesSpear01 or 0, runUses = run.UseRecord.HadesSpear01 or 0,
      points = gs.Resources.HadesSpearPoints or 0, lifetime = (gs.LifetimeResourcesGained or {}).HadesSpearPoints or 0,
      runGained = (run.ResourcesGained or {}).HadesSpearPoints or 0,
    })
    if allConnected(game) and not ctx.screen and world.inputAllowed and not g.PlayingTextLines then
      local object = active[310036]
      if (run.UseRecord.DreamBed01 or 0) > 0 then object = spear end
      if object and (object.Name == "DreamBed01" or object.Name == "HadesSpear01") then
        objectOffer(offers, facts, ctx, object, object.ObjectId)
      end
    end
    return offers, facts
  end
  if config.stageName == "EndingCredits" then
    local finale = game.map == "EndCredits01" and room and room.Name == game.map
    local farewell = ctx.load and ctx.load.name == "I_DeathAreaRestored" and encounter
      and encounter.Name == "H2TCreditsFarewell"
    local returned = world.hub and game.map == "Hub_Main" and g.GameState.ReachedTrueEnding
      and stateFor(game).creditsScrollGeneration == world.generation - 1
    if allConnected(game) then
      if ctx.screen and ctx.screen.Name == "Dialog" and
        (farewell and ctx.screen.ClipboardText == "SeleneTrueEnding01" or finale and ctx.screen.ClipboardText == "TrueEndingFinale01"
          or returned and ctx.screen.ClipboardText and g.HasWaitUntil("NarrativeLineNextInput")) then
        screenOffer(offers, facts, ctx)
      elseif farewell and not ctx.screen and world.inputAllowed and not g.PlayingTextLines then
        for id, npc in pairs(g.ActiveEnemies or {}) do
          if (npc.Name == "NPC_Selene_01" or npc.Name == "NPC_Nyx_Story_01") and npc.OnUsedFunctionName == "UseNPC"
            and npc.NextInteractLines and npc.NextInteractLines.Name == "SeleneTrueEnding01" then
            objectOffer(offers, facts, ctx, npc, id)
          end
        end
      end
    end
    return offers, facts
  end
  if config.stageCauldron then
    world.scoped = ctx.load ~= nil and world.hub and world.map == "Hub_Main" and not room.Leaving
    if not world.scoped or not allConnected(game) then return offers, facts end
    local obstacles = g.MapState and g.MapState.ActiveObstacles or {}
    local screen = ctx.screen
    if screen then
      local source = screen.OpenedFrom
      if screen.Name == "GhostAdmin" and source and source.OnUsedFunctionName == "UseGhostAdmin"
        and obstacles[source.ObjectId] == source then
        world.cauldronId = source.ObjectId
        screenOffer(offers, facts, ctx)
        if world.menuReady then
          for _, item in ipairs(screen.PurchasedItems or {}) do
            local registered, visible = false, false
            for _, button in pairs(screen.Components) do
              if button.Data == item then
                visible = true
                registered = registered or button.OnPressedFunctionName == "HandleGhostAdminPurchase" and useable(g, button.Id)
              end
            end
            fact(facts, "purchased", item.Name, true, { registered = registered, visible = visible, sourceId = source.ObjectId })
          end
        end
      end
    elseif not g.PlayingTextLines and world.inputAllowed and ctx.hero and game:PrimaryAlive(room, ctx.hero) then
      for id, object in pairs(obstacles) do
        if object.OnUsedFunctionName == "UseGhostAdmin" then
          world.cauldronId = id
          objectOffer(offers, facts, ctx, object, id)
        end
      end
    end
    return offers, facts
  end
  local guardian = Guardian.configuration(config)
  if guardian then
    world.variant, world.expectedMap, world.expectedEncounter = guardian.name, config.stageMap, guardian.encounter
    world.scoped = Guardian.room(config, g, ctx.load, world.generation) == true
    if not world.scoped then
      world.reason = ctx.load and "outside_guardian_room_or_encounter" or "room_load_unconfirmed"
      return offers, facts
    end
    if guardian.name == "Typhon" and g.GameState then
      local item = Guardian.typhonReward(stateFor(game), ctx)
      fact(facts, "flag", "TyphonDefeatedWithStormStop", g.GameState.TyphonDefeatedWithStormStop == true, {
        upgrade = g.GameState.WorldUpgradesAdded and g.GameState.WorldUpgradesAdded.WorldUpgradeStormStop == true,
        handlerObserved = item and "CheckTyphonReward", sourceId = item and item.ObjectId, sourceName = item and item.Name,
      })
    end
    world.groupHealth, world.groupMaxHealth = encounter.GroupHealth, encounter.GroupMaxHealth
  end
  if not ctx.load then return offers, facts end
  local storySource = storyDialogue(ctx)
  if storySource then
    world.dialogueSourceId = storySource.ObjectId
    world.dialogueSourceName = storySource.Name or g.GetName({ Id = storySource.ObjectId })
  end
  local actors = game:ReadActors()
  if g.ActiveEnemies and g.GetIds and type(g.GetIds({ Name = "EnemyTeam" })) == "table" then
    world.hostiles = #actors.enemies
  end
  local phases = {}
  for _, enemy in ipairs(actors.enemies) do
    local unit = g.ActiveEnemies[enemy.id]
    if guardian and unit then
      fact(facts, "actor", unit.Name, "alive", { id = enemy.id, hp = unit.Health, maxHp = unit.MaxHealth,
        phase = unit.CurrentPhase, stage = unit.AIStageActive, boss = unit.IsBoss == true })
    end
    if unit and (unit.CurrentPhase or unit.IsBoss and unit.AIStageActive) then
      local phase = unit.CurrentPhase or unit.AIStageActive
      fact(facts, "bossPhase", unit.Name, phase,
        { id = enemy.id, hp = unit.Health, phases = unit.Phases, stage = unit.AIStageActive,
          threshold = unit.AIEndHealthThreshold, transitioning = unit.InTransition == true })
      phases[#phases + 1] = unit.Name .. "/" .. phase .. "/" .. safe(unit.AIStageActive)
    end
  end
  table.sort(phases)
  world.bossPhase = #phases > 0 and table.concat(phases, "+") or "none"
  if not allConnected(game) then
    fact(facts, "blocked", "party", "four_connections_required")
    return offers, facts
  end
  anomalyReadback(ctx, offers, facts)
  if not ctx.screen and not g.PlayingTextLines and world.inputAllowed and not world.hub and game.CampaignKillTargets
    and ctx.hero and (world.primaryDown or game:PrimaryAlive(room, ctx.hero)) then
    local targets, reason, blocked, liveCount = game:CampaignKillTargets(world.generation)
    world.hostiles = liveCount or world.hostiles
    for id, enemy in pairs(blocked or {}) do
      fact(facts, "blockedEnemy", enemy.name, enemy.reason, { id = id, encounter = enemy.encounter,
        aggroed = enemy.aggroed, hp = enemy.hp, maxHp = enemy.maxHp,
        activated = enemy.activated, aiStage = enemy.aiStage })
    end
    if targets and #targets > 0 then
      local first = targets[1]
      local fields = { mode = "clear", wave = first.wave or "none", method = targets.method or first.mode,
        survivorSeat = first.survivorSeat, survivorActor = first.survivorActor,
        guardianParent = first.guardianParent and first.guardianParent.Name, guardianActor = first.guardianActor }
      if (fields.method == "damage" or fields.method == "guardianKill") and #targets == 1 then
        fields.targetId, fields.targetName = first.id, first.unit.Name
        if fields.method == "guardianKill" then
          fact(facts, "guardianTarget", first.unit.Name, "alive", { id = first.id, hp = first.unit.Health,
            encounter = first.encounter.Name, transitioning = first.unit.InTransition == true })
        end
      elseif fields.method == "ordinary" then
        local damageTargets = 0
        for _, target in ipairs(targets) do
          if target.mode == "damage" then damageTargets = damageTargets + 1 end
        end
        fields.killTargets, fields.damageTargets = #targets - damageTargets, damageTargets
      end
      offer(offers, "clear", first.encounter.Name, first.encounter, nil, fields)
      ctx.clearTargets = targets
    elseif reason then
      fact(facts, "blocked", "clear", reason)
    end
    if not pendingClear and not guardian and game.CampaignEncounterTargets then
      local batch, _, lease = game:CampaignEncounterTargets(world.generation)
      if batch and batch[1] then
        local first = batch[1]
        offer(offers, "clear", first.encounter.Name, first.encounter, nil,
          { mode = "clear", wave = first.wave, method = "encounter",
            survivorSeat = first.survivorSeat, survivorActor = first.survivorActor,
            guardianParent = lease.parent and lease.parent.Name,
            guardianActor = lease.defeat and lease.defeat.actor.ObjectId })
        if lease.parent then ctx.guardianChild = lease.encounter end
        ctx.encounterClearTargets, ctx.encounterClearLease = batch, lease
      end
    end
  end
  if guardian then
    if ctx.screen then
      if ctx.screen.Name == "Dialog" then
        screenOffer(offers, facts, ctx)
        for key, action in pairs(offers) do
          if action.kind ~= "advance" then offers[key] = nil end
        end
      end
    else
      guardianSettlementOffers(offers, facts, ctx)
    end
    if not next(offers) then
      world.reason = world.encounterState == "complete" and "stock_encounter_complete"
        or ctx.screen and "stock_presentation_active"
        or not world.inputAllowed and "stock_input_unavailable" or "no_live_target"
    end
    return offers, facts
  end
  collectCocoons(ctx, offers, facts, not ctx.screen and not g.PlayingTextLines and world.inputAllowed)
  if world.primaryDown and game.CampaignSurvivorUse then
    local lease, reason
    local pending = pendingSurvivorUse(ctx)
    if ctx.screen or g.PlayingTextLines then
      reason = "stock_presentation_active"
    elseif pending then
      reason = "stock_survivor_use_pending"
    else
      lease, reason = game:CampaignSurvivorUse(world.generation)
    end
    ctx.survivorUse = lease
    if reason then
      fact(facts, "blocked", "survivorUse", reason, pending and { id = pending.ObjectId, source = pending.Name })
    end
    for id, entry in pairs(lease and lease.blocked or {}) do
      fact(facts, "survivorBlocked", entry.object.Name or tostring(id), entry.reason,
        { id = id, handler = entry.handler, survivorSeat = lease.seat, survivorActor = lease.actor.ObjectId })
    end
    for id, entry in pairs(lease and lease.targets or {}) do
      local object, handler = entry.object, entry.handler
      local key = object.Name or g.GetName({ Id = id })
      local exit = handler == "AttemptUseDoor"
      local fields = { mode = "survivorUse", survivorSeat = lease.seat, survivorActor = lease.actor.ObjectId,
        object = key, handler = handler, required = not exit, zeroCosts = entry.zeroCosts }
      if exit then
        fields.destination, fields.destinationMode = object.Room.Name, "assigned"
        fields.reward = object.Room.ChosenRewardType
      elseif handler == "UseScyllaPearl" then
        fields.resource, fields.grantAmount = "MixerGBoss", object.AddResources.MixerGBoss
      elseif handler == "OpenSpellScreen" then
        fields.purpose = "seleneSpell"
      end
      reachFields(ctx, object, id, fields, lease.actor.ObjectId)
      fields.range = lease.range
      offer(offers, exit and "exit" or "interact", exit and fields.destination or key, object, id, fields)
    end
  end
  if ctx.screen or g.PlayingTextLines then
    screenOffer(offers, facts, ctx)
    deathDialogueReadback(ctx, facts)
  elseif world.inputAllowed and ctx.hero and game:PrimaryAlive(room, ctx.hero) and g.MapState then
    local map = g.MapState
    local seen = {}
    for _, objects in ipairs({map.OfferedExitDoors or {}, map.RoomRequiredObjects or {}, map.ActiveObstacles or {},
        map.ShipWheels or {}, g.LootObjects or {}, g.ActiveEnemies or {}}) do
      for id, object in pairs(objects) do
        if not seen[id] then
          seen[id] = true
          objectOffer(offers, facts, ctx, object, id)
          giftOffer(offers, ctx, object, id)
        end
      end
    end
    if world.encounterState == "active" and g.GameState.LastAwardTrait == "BlockDeathKeepsake"
      and not world.usedBlockDeath and (world.biome == "F" or world.biome == "G") and g.GetDistance then
      for _, enemy in ipairs(actors.enemies) do
        local unit = g.ActiveEnemies[enemy.id]
        local distance = g.GetDistance({ Id = ctx.hero.ObjectId, DestinationId = enemy.id })
        if unit and unit.Encounter and unit.Encounter.InProgress and not unit.IsDead
          and type(distance) == "number" and distance > 110 then
          offer(offers, "expose", unit.Name, unit, enemy.id, { mode = "expose", distance = math.floor(distance) })
        end
      end
    end
    for id, object in pairs(map.RoomRequiredObjects or {}) do
      if object.Name == "SoulPylon" and not object.IsDead and g.IdExists({ Id = id }) == true
        and g.IsAlive({ Id = id }) == true and not next(object.InvulnerableFlags or {})
        and not next(object.UntargetableFlags or {}) and g.GetLifeDataValue
        and not g.GetLifeDataValue({ Id = id, Property = "Invulnerable" }) then
        offer(offers, "objective", object.Name, object, id, { mode = "strike", required = true })
      end
    end
    local portal = encounter and encounter.ProximitySpawnTriggerId
    if portal and encounter.InProgress and not encounter.Completed
      and g.HasWaitUntil and g.HasWaitUntil("PortalWithinDistance") and g.IdExists({ Id = portal }) == true then
      offer(offers, "move", g.GetName({ Id = portal }) or "PortalWithinDistance", encounter, portal,
        { mode = "proximity", required = true, event = "PortalWithinDistance",
          range = encounter.ProximitySpawnTriggerDistance or 300 })
    end
  end
  for _, reward in ipairs(actors.room and actors.room.rewards or {}) do
    for _, claim in ipairs(reward.claims or {}) do
      if claim.playerId ~= game.hostSeat then
        for _, key in ipairs(claim.grantOptions or {}) do
          local _, _, round = (claim.opportunity or ""):match("^(%d+)/(%d+)/(%d+)$")
          if round then
            offer(offers, "claim", key, room, reward.id, { mode = "claim", seat = claim.playerId,
              round = tonumber(round), roomId = actors.room.id, reward = reward.kind })
          end
        end
      end
    end
  end
  return offers, facts
end

local function sameMembers(a, b)
  if not a.members then return false end
  for seat = 1, 4 do
    local before, now = a.members[seat], b.members[seat]
    if before and (not now or before.slot ~= now.slot or before.generation ~= now.generation)
      or not before and now then return false end
  end
  return true
end

local function samePresentationRoom(scope, ctx)
  return ctx.load and ctx.load == scope.load and ctx.run == scope.run and ctx.room == scope.room
    and ctx.world.generation == scope.world.generation and ctx.world.night == scope.world.night
    and ctx.world.instance == scope.world.instance and not ctx.room.Leaving and sameMembers(scope, ctx)
end

local function sameAnomalyOrigin(scope, ctx)
  return scope and ctx.load and ctx.load == scope.load and ctx.run == scope.run and ctx.room == scope.room
    and ctx.hero == scope.hero and ctx.encounter == scope.encounter and not ctx.world.handlingDeath
    and ctx.world.generation == scope.world.generation and ctx.world.night == scope.world.night
    and ctx.world.instance == scope.world.instance and sameMembers(scope, ctx) and allConnected(ctx.game)
end

local function anomalyDialogue(state, ctx)
  local g, screen, dialogue = ctx.g, ctx.screen, state.dialogue
  local title = screen and screen.ClipboardText
  local speaker = dialogue and dialogue.source
  if (title == "ChronosAnomalyIntro01" or title == "ChronosAnomalyIntro01_B")
    and screen == (g.ActiveScreens and g.ActiveScreens.Dialog)
    and dialogue and dialogue.screen == screen and speaker and speaker == screen.Source
    and speaker.Name == "NPC_Chronos_01" and g.ActiveEnemies and g.ActiveEnemies[speaker.ObjectId] == speaker
    and g.IdExists({ Id = speaker.ObjectId }) == true and g.HasWaitUntil and g.HasWaitUntil("NarrativeLineNextInput") then
    return dialogue, title
  end
end

local function adoptAnomalyExit(state, ctx)
  if state.pending or not sameAnomalyOrigin(state.scope, ctx) or ctx.room.Leaving ~= true
    or ctx.world.heroDead or not anomalyDialogue(state, ctx) then return end
  local records = state.publishedQuotes and state.publishedQuotes.records
  local doors = ctx.g.MapState and ctx.g.MapState.OfferedExitDoors
  local found
  for _, row in ipairs(state.acks) do
    local quote = records and records[row.token]
    local door = quote and doors and doors[quote.id]
    if row.kind == "exit" and row.state == "failed" and row.reason == "stock_exit_transition_unconfirmed"
      and row.pressed == true and row.departureObserved == true and row.retryable == false
      and row.generation == tostring(ctx.world.generation)
      and quote and quote.kind == row.kind and quote.key == row.key and quote.generation == ctx.world.generation
      and row.focus == quote.id and anomalyDoor(ctx.g, door) and door.Room.Name == row.key then
      if found then return end
      found = { row = row, scope = ctx, door = door, destination = door.Room, adopted = true }
    end
  end
  return found
end

local function anomalyExitPresentation(state, ctx, offers, facts)
  local exit = state.anomalyExit
  if not exit then
    exit = adoptAnomalyExit(state, ctx)
    state.anomalyExit = exit
    if not exit then return end
  end
  local world, origin = ctx.world, exit.scope.world
  if ctx.run ~= exit.scope.run or ctx.hero ~= exit.scope.hero or not sameMembers(exit.scope, ctx)
    or world.night ~= origin.night or world.handlingDeath or world.heroDead
    or ctx.load and ctx.room ~= exit.scope.room and ctx.room ~= exit.destination then
    state.anomalyExit = nil
    return
  end
  local value = "departing"
  local fields = { parentRequest = exit.row.request, doorId = exit.door.ObjectId, doorName = exit.door.Name,
    handler = "AttemptUseDoor", presentation = anomalyPresentationName, destination = exit.destination.Name,
    originGeneration = origin.generation, originNight = origin.night, originInstance = origin.instance,
    originMap = origin.map, departureObserved = true }
  if exit.loadObserved and ctx.load and ctx.room == exit.destination and ctx.load.name == fields.destination
    and world.generation == origin.generation + 1 and type(world.instance) == "number"
    and world.instance ~= origin.instance then
    exit.arrived = true
    value, fields.loadObserved = "arrived", true
    fields.arrivedGeneration, fields.arrivedNight = world.generation, world.night
    fields.arrivedInstance, fields.arrivedMap = world.instance, world.map
  elseif sameAnomalyOrigin(exit.scope, ctx) and ctx.room.Leaving == true then
    local dialogue, title = anomalyDialogue(state, ctx)
    if dialogue and (exit.adopted or exit.presentationObserved) and anomalyDoor(ctx.g, exit.door) then
      if exit.presentationScreen ~= dialogue.screen then
        state.presentationSerial = (state.presentationSerial or 0) + 1
        exit.presentationScreen, exit.screenInstance = dialogue.screen, state.presentationSerial
      end
      value = "dialogue"
      fields.screenInstance, fields.line, fields.sourceId = exit.screenInstance, dialogue.serial, dialogue.source.ObjectId
      fields.dialogue, fields.event = title, "NarrativeLineNextInput"
      world.dialogue, world.waiter, world.line = title, fields.event, fields.line
      world.screenInstance, world.sourceId = fields.screenInstance, fields.sourceId
      if not exit.presentation and exit.lastPresentation ~= dialogue then
        offer(offers, "advance", title, dialogue, nil, { mode = "notify", event = fields.event,
          purpose = "anomalyExit", parentRequest = fields.parentRequest, screenInstance = fields.screenInstance,
          line = fields.line, sourceId = fields.sourceId, doorId = fields.doorId, destination = fields.destination,
          presentation = fields.presentation })
        ctx.presentation = { parent = exit, subject = dialogue, screen = dialogue.screen }
      end
      if not ctx.presentation then
        for key, action in pairs(offers) do
          if action.kind == "advance" and action.subject == dialogue then offers[key] = nil end
        end
      end
    elseif not exit.adopted and not exit.presentationObserved then
      return
    end
  elseif not exit.loadObserved then
    return
  end
  fact(facts, "anomalyExit", fields.parentRequest, value, fields)
end

spellSurvivor = function(start, ctx, lease)
  if not lease or not ctx.world.primaryDown or not samePresentationRoom(start, ctx)
    or start.hero ~= ctx.hero or start.encounter ~= ctx.encounter or ctx.world.handlingDeath then return false end
  local actor, slot = PrimaryDown.connectedSurvivor(ctx.game, ctx.g, ctx.load, lease.seat)
  return actor == lease.actor and slot == lease.slot
end

local function guardianPresentation(state, ctx, offers)
  local parent, g = state.pending, ctx.g
  local action = parent and parent.clearAction
  local unit = action and (action.clearUnit or action.damageUnit)
  if not unit or not unit.IsBoss or not unit.IsDead or ctx.world.dream or not ctx.screen
    or not samePresentationRoom(parent.clearScope, ctx) or not allConnected(ctx.game) then return end
  local receipt = ctx.game:KillAllReceipt()
  if not receipt or receipt.id ~= parent.kill or receipt.workerInFlight ~= 1 then return end

  local screens, dialog, pair = g.ActiveScreens, state.dialogue, parent.runClearPair
  local screen, kind, key, subject, button, event, fields, tray
  if screens and dialog and screens.Dialog == ctx.screen and dialog.screen == ctx.screen and dialog.source == unit then
    screen, kind, key, subject = ctx.screen, "advance", ctx.screen.ClipboardText or "Dialog", dialog
    event = "NarrativeLineNextInput"
    fields = { line = dialog.serial, sourceId = unit.ObjectId }
  elseif screens and pair and screens.RunClear == pair.screen and screens.TraitTrayScreen == pair.tray
    and (ctx.screen == pair.screen or ctx.screen == pair.tray)
    and ((ctx.room.Name == "I_Boss01" and unit.Name == "Chronos")
      or ((ctx.room.Name == "Q_Boss01" or ctx.room.Name == "Q_Boss02") and unit.Name == "TyphonHead")) then
    screen, tray = pair.screen, pair.tray
    button = screen.Components and screen.Components.CloseButton
    if not button or button.OnPressedFunctionName ~= "CloseRunClearScreen"
      or screen.KeepOpen ~= true or screen.Closing or tray.KeepOpen ~= true or tray.Closing
      or not ctx.game:InputAllowed() or not useable(g, button.Id) then return end
    for _, other in pairs(screens) do
      if other ~= screen and other.IgnoreOtherScreenInput then return end
    end
    kind, key, subject = "close", "RunClear", button
    event, fields = "ScreenInputRunClear", { handler = "CloseRunClearScreen" }
  else
    return
  end
  if not g.HasWaitUntil(event) then return end
  if parent.presentationScreen ~= screen then
    state.presentationSerial = (state.presentationSerial or 0) + 1
    parent.presentationScreen, parent.screenInstance = screen, state.presentationSerial
  end
  fields.mode, fields.event = "notify", event
  fields.parentRequest, fields.screenInstance = parent.row.request, parent.screenInstance
  local world = ctx.world
  world.screen, world.screenInstance, world.waiter = screen.Name, fields.screenInstance, event
  world.line, world.sourceId = fields.line, fields.sourceId
  if parent.presentation or parent.lastPresentation == subject then return end
  offer(offers, kind, key, subject, button and button.Id, fields)
  ctx.presentation = { parent = parent, subject = subject, screen = screen, button = button, tray = tray }
end

local function sameActionWorld(a, b)
  return a and a.load == b.load and a.run == b.run and a.room == b.room and a.encounter == b.encounter
    and a.world.generation == b.world.generation
    and a.world.wave == b.world.wave and a.world.encounterState == b.world.encounterState
    and sameMembers(a, b)
end

local function sameScope(a, b)
  return sameActionWorld(a, b) and a.world.phase == b.world.phase and a.screen == b.screen
end

local function clearStamp(targets)
  local keys = {}
  for _, target in ipairs(targets or {}) do
    local u = target.unit
    keys[#keys + 1] = table.concat({ target.id, safe(target.phase), safe(target.stage), safe(target.threshold), safe(target.wave),
      safe(u.Health), safe(u.MaxHealth), safe(u.HealthBuffer), safe(u.HitShields), safe(u.HealthTicks) }, "/")
  end
  return table.concat(keys, ",")
end

local function legacyMiningPress(state, ctx, node)
  local from = ctx.room.UseRecord and ctx.room.UseRecord[node.Name] == 1 and node.MaxHealth
  if type(from) ~= "number" or node.Health >= from then return end
  local found
  for _, row in ipairs(state.acks) do
    if row.generation == tostring(ctx.world.generation) and row.kind == "interact" and row.key == node.Name
      and row.state == "failed" and row.reason == "stock_pickaxe_result_unconfirmed" and row.pressed == true then
      if found then return end
      found = row
    end
  end
  if not found then return end
  for other, fence in pairs(state.miningFenced) do
    if other ~= node and fence == true then return end
  end
  return from
end

local function miningReadback(state, ctx, facts)
  local g, world = ctx.g, ctx.world
  if not ctx.load or not g.MapState then return end
  local pending = state.pending and state.pending.move
  for id, node in pairs(g.MapState.ActiveObstacles or {}) do
    if type(id) == "number" and type(node) == "table" and node.ObjectId == id and node.OnUsedFunctionName == "UsePickaxePoint"
      and type(node.ResourceName) == "string" and type(node.Health) == "number" and g.IdExists({ Id = id }) == true then
      local record = ctx.room.ObjectStates and ctx.room.ObjectStates[id]
      local recorded = record and record.Health
      local settled = world.inputAllowed and not ctx.screen and not g.PlayingTextLines
        and not (pending and pending.action.subject == node) or false
      local fence = state.miningFenced and state.miningFenced[node]
      if settled and fence and recorded == node.Health then
        local balance = g.GetResourceAmount(node.ResourceName)
        local legacyFrom = fence == true and legacyMiningPress(state, ctx, node)
        local progressed = type(fence) == "table" and fence.resource == node.ResourceName
          and type(fence.health) == "number" and node.Health < fence.health
          and type(fence.amount) == "number" and type(balance) == "number" and balance > fence.amount
        if progressed or legacyFrom and type(balance) == "number" and balance >= legacyFrom - node.Health then
          state.miningFenced[node] = nil
        end
      end
      fact(facts, "nodeHealth", tostring(id), node.Health, { id = id, resource = node.ResourceName,
        generation = world.generation, map = world.map, night = world.night, instance = world.instance,
        recordedHealth = recorded, swingSettled = settled })
    end
  end
end

local function requiredLootRetry(state, ctx, new, old, previous, facts)
  local g, object, fields = ctx.g, new.subject, new.fields
  local heart = fields.purpose == "maxHealthPickup"
  local spell = fields.purpose == "seleneSpell" and new.key == "SpellDrop" and fields.handler == "OpenSpellScreen"
  local freeBoon = fields.godLoot or fields.trialLoot
  if new.kind ~= "interact" or (not freeBoon and not spell and not heart and new.key ~= "StackUpgrade")
    or not fields.useApproachRange or not ctx.encounter
    or not spell and not freeBoon and (ctx.world.map ~= "F_PreBoss01" or ctx.encounter.Name ~= "Shop")
    or ctx.encounter.Completed ~= true or not ctx.world.inputAllowed or not allConnected(ctx.game)
    or ctx.screen or g.PlayingTextLines or g.AreScreensActive and g.AreScreensActive() then return end
  local pickup = g.CurrentLootData
  if pickup and (pickup == object or pickup.ObjectId == new.id) then return end
  local maxHp, money
  if freeBoon and (pickup or ctx.world.hub or ctx.world.dream or ctx.world.handlingDeath
    or ctx.world.primaryActor ~= ctx.hero.ObjectId
    -- Stock UseLoot clears this flag before its first presentation or wait.
    or object.GoldConversionEligible ~= true) then return end
  if spell then
    local observed = state.spellPickup
    if ctx.world.hub or ctx.world.dream or object.RotateAfterUse
      or observed and observed.source == object and observed.scope.load == ctx.load
      or g.HeroHasTrait and g.HeroHasTrait("SuitHexAspect") then return end
  end
  if heart or spell or freeBoon then
    money = g.GetResourceAmount and g.GetResourceAmount("Money")
    if type(money) ~= "number" then return end
  end
  if heart then
    maxHp = ctx.hero.MaxHealth
    if not ctx.world.primaryActor or ctx.world.primaryActor ~= ctx.hero.ObjectId
      or type(maxHp) ~= "number" or maxHp <= 0 then return end
  end
  local recovery = state.requiredLootRecovery
  if recovery and recovery.scope.load == ctx.load then
    if recovery.subject ~= object or not sameActionWorld(recovery.scope, ctx)
      or not samePresentationRoom(recovery.scope, ctx) then return end
  else
    if not old or not old.spent or old.subject ~= object or old.id ~= new.id
      or old.fields.handler ~= fields.handler or old.fields.required ~= true or old.fields.cost ~= fields.cost
      or old.fields.useApproachRange or not previous or previous.token ~= old.token
      or previous.kind ~= new.kind or previous.key ~= new.key
      or previous.generation ~= tostring(ctx.world.generation) or previous.state ~= "failed"
      or previous.reason ~= (spell and "stock_spell_source_unconfirmed"
        or heart and "stock_use_unconfirmed" or "stock_pickup_source_unconfirmed")
      or previous.pressed ~= true
      or previous.retryable ~= false or previous.sourceId or previous.handlerObserved
      or previous.focus ~= new.id or type(previous.distance) ~= "number" or previous.distance < 500 then return end
    if freeBoon and (old.fields.mode ~= "use" or previous.nativeFocus ~= -1
      or previous.dispatched == true) then return end
    recovery = { request = previous.request, subject = object, scope = ctx }
    state.requiredLootRecovery = recovery
  end
  local predecessor = recovery.request
  local walk = recovery.retryRequest and state.requests[recovery.retryRequest]
  if fields.lootNavigation and walk and walk.state == "failed" then
    local quotes = state.publishedQuotes and state.publishedQuotes.records
    local quote = quotes and quotes[walk.token]
    if walk.reason ~= "stock_target_unreachable" or walk.kind ~= "interact"
      or walk.key ~= new.key or walk.generation ~= tostring(ctx.world.generation)
      or not quote or quote.kind ~= new.kind or quote.key ~= new.key or quote.id ~= new.id
      or quote.generation ~= ctx.world.generation
      or walk.requiredLootRetry ~= recovery.request or walk.trialLoot ~= true or walk.purpose ~= fields.purpose
      or walk.pressed ~= false or walk.dispatched == true or walk.sourceId or walk.handlerObserved
      or walk.nativeFocus ~= -1 or walk.focus ~= new.id or type(walk.distance) ~= "number"
      or walk.distance <= trialStockRange then return end
    predecessor = recovery.retryRequest
    fields.requiredUseRoot = recovery.request
  elseif fields.lootNavigation then
    -- A save still parked after just the original failure keeps its existing walk offer.
    fields.distance, fields.useApproachRange = fields.primaryDistance, math.min(fields.useApproachRange, 120)
    fields.lootNavigation, fields.useSeat, fields.useActor = nil, nil, nil
    fields.lootOwnerSeat, fields.lootOwnerActor = nil, nil
    fields.primaryDistance, fields.stockRange, fields.stockOffsetY = nil, nil, nil
  end
  fields.requiredLootRetry = predecessor
  local proof = {
    id = new.id, sourceName = new.key, handler = fields.handler, required = true, free = true,
    purchased = false, useable = true, generation = ctx.world.generation, instance = ctx.world.instance,
    night = ctx.world.night, map = ctx.world.map, cost = fields.cost,
    healthActor = heart and ctx.hero.ObjectId or nil, maxHp = maxHp, money = money }
  if spell then proof.spellOpened = false end
  if freeBoon then
    proof.purpose, proof.godLoot, proof.trialLoot, proof.boonOpened = fields.purpose, fields.godLoot, fields.trialLoot, false
    proof.nativeFocus, proof.goldConversionEligible = -1, true
  end
  if fields.lootNavigation then
    proof.lootNavigation, proof.requiredUseRoot = fields.lootNavigation, fields.requiredUseRoot
  end
  fact(facts, "requiredLootRetry", predecessor, "stock_unclaimed", proof)
end

local function requiredHeartApproachRetry(state, ctx, new, old, previous, facts)
  local fields, g = new.fields, ctx.g
  if fields.purpose ~= "maxHealthPickup" or not fields.lootNavigation or fields.requiredLootRetry then return end
  local recovery = state.healthPickupRecovery
  if recovery and recovery.scope.load == ctx.load and recovery.subject == new.subject then
    if not sameActionWorld(recovery.scope, ctx) or not samePresentationRoom(recovery.scope, ctx) then return end
  else
    local quotes = state.publishedQuotes and state.publishedQuotes.records
    local quote = previous and quotes and quotes[previous.token]
    if not old or not old.spent or old.subject ~= new.subject or old.id ~= new.id or old.fields.lootNavigation
      or old.fields.purpose ~= "maxHealthPickup" or old.fields.handler ~= fields.handler
      or not old.fields.required or old.fields.cost ~= fields.cost
      or not previous or previous.token ~= old.token or previous.kind ~= "interact" or previous.key ~= new.key
      or previous.generation ~= tostring(ctx.world.generation) or previous.state ~= "failed"
      or previous.reason ~= "stock_target_unreachable" or previous.pressed ~= false or previous.retryable ~= false
      or previous.dispatched == true or previous.sourceId or previous.handlerObserved
      or previous.requiredLootRetry or type(previous.distance) ~= "number" or previous.distance <= fields.stockRange
      or not quote or quote.generation ~= ctx.world.generation or quote.id ~= new.id
      or quote.kind ~= new.kind or quote.key ~= new.key then return end
    recovery = { request = previous.request, scope = ctx, subject = new.subject }
    state.healthPickupRecovery = recovery
  end
  local money, maxHp = g.GetResourceAmount("Money"), ctx.hero.MaxHealth
  if type(money) ~= "number" or type(maxHp) ~= "number" or maxHp <= 0 then return end
  fields.requiredLootRetry, fields.healthRecovery = recovery.request, "unpressed_approach"
  local world = ctx.world
  fact(facts, "requiredLootRetry", recovery.request, "stock_unclaimed", {
    id = new.id, sourceName = new.key, handler = fields.handler, required = true, free = true, purchased = false,
    useable = true, generation = world.generation, instance = world.instance, night = world.night, map = world.map,
    healthActor = fields.healthActor, healthSeat = fields.healthSeat, cost = fields.cost, maxHp = maxHp, money = money,
    healthRecovery = fields.healthRecovery, lootNavigation = fields.lootNavigation,
  })
end

local function survivorPickupRetry(state, ctx, new, old, previous)
  local g, fields, object = ctx.g, new.fields, new.subject
  if new.kind ~= "interact" or fields.mode ~= "survivorUse" or fields.handler ~= "UseConsumableItem"
    or not fields.required or fields.zeroCosts ~= "Money/0" or not ctx.world.primaryDown
    or ctx.world.encounterState ~= "complete" or ctx.world.hostiles ~= 0
    or not g.Move or not g.Halt or not g.GetResourceAmount
    or not g.MapState.RoomRequiredObjects or g.MapState.RoomRequiredObjects[new.id] ~= object
    or object.RespawnAfterUse then return end
  local resource = firstResource(object)
  local count = resource and object.AddResources[resource]
  if resource ~= "MetaCurrency" or type(count) ~= "number" or count <= 0 or count >= math.huge then return end

  local retry = state.survivorPickupRecovery
  if not retry or retry.scope.load ~= ctx.load then
    if not old or not old.spent or old.subject ~= object or old.id ~= new.id
      or old.fields.mode ~= fields.mode or old.fields.handler ~= fields.handler or not old.fields.required
      or old.fields.zeroCosts ~= fields.zeroCosts or old.fields.survivorSeat ~= fields.survivorSeat
      or old.fields.survivorActor ~= fields.survivorActor
      or not previous or previous.token ~= old.token or previous.key ~= new.key
      or previous.generation ~= tostring(ctx.world.generation) or previous.state ~= "failed"
      or previous.reason ~= "stock_target_unreachable" or previous.pressed ~= false or previous.dispatched ~= false
      or previous.sourceId or previous.handlerObserved then return end
    retry = { scope = ctx, subject = object, id = new.id, request = previous.request,
      seat = fields.survivorSeat, actor = fields.survivorActor }
    state.survivorPickupRecovery = retry
  end
  if retry.subject ~= object or retry.id ~= new.id or retry.seat ~= fields.survivorSeat or retry.actor ~= fields.survivorActor
    or not sameActionWorld(retry.scope, ctx) or not samePresentationRoom(retry.scope, ctx) then return end
  fields.requiredUseRetryFor, fields.survivorNavigation = retry.request, "stock_walk"
  fields.resource, fields.grantAmount = resource, count
  local walk = retry.retryRequest and state.requests[retry.retryRequest]
  if walk and walk.generation == tostring(ctx.world.generation) and walk.kind == new.kind and walk.key == new.key
    and walk.requiredUseRetryFor == retry.request and walk.survivorNavigation == "stock_walk"
    and walk.state == "failed" and (walk.reason == "stock_target_unreachable" or walk.reason == "stock_walk_refused")
    and walk.pressed == false and walk.dispatched == false and not walk.sourceId and not walk.handlerObserved
    and walk.survivorSeat == retry.seat and walk.survivorActor == retry.actor and walk.zeroCosts == fields.zeroCosts
    and new.key == "MetaCurrencyDrop" and object.ManualRecordUse == true and not next(object.OnUseEvents or {})
    and not object.NotifyName and type(g.UseConsumableItem) == "function" then
    local quote = state.publishedQuotes and state.publishedQuotes.records[walk.token]
    if quote and quote.id == new.id and quote.generation == ctx.world.generation then
      fields.requiredUseRoot = retry.request
      fields.requiredUseRetryFor, fields.survivorNavigation = walk.request, "stock_use"
    end
  end
  return retry
end

local function plainStockDoorEvent(ctx, action)
  local g, door, id, fields = ctx.g, action.subject, action.id, action.fields
  local events = door.OnUseEvents
  local event = events and events[1]
  if g.MapState.OfferedExitDoors and g.MapState.OfferedExitDoors[id] == door and door.ObjectId == id
    and door.ReadyToUse and not door.InUse and not door.AutoActivate and not door.BlockUse
    and not door.OnUsedFunctionName and not door.NotifyName
    and not door.EncounterCost and not door.HealthCost and not door.SkipUnlock
    and not door.ReturnToPreviousRoom and not door.ReturnToPreviousRoomName
    and door.Room and door.Room.Name == fields.destination
    and type(g.AttemptUseDoor) == "function" and useable(g, id)
    and g.CheckRoomExitsReady(ctx.room) and g.CheckSpecialDoorRequirement(door) == nil
    and event and #events == 1 and not events.Threaded and not event.Threaded and not event.FailedFunctionName
    and event.FunctionName == "AttemptUseDoor"
    and (not event.GameStateRequirements or g.IsGameStateEligible(event, event.GameStateRequirements, {})) then
    return event
  end
end

-- Chaos.sjson: SecretExitDoor inherits its 180-unit Interact distance from SecretDoor.
local chaosDoorRange, chaosDoorOffsetY = 180, 0

local function chaosDoorEvent(ctx, action)
  local g, world, door, fields = ctx.g, ctx.world, action.subject, action.fields
  if config.stageName ~= "Campaign" or action.kind ~= "exit" or fields.mode ~= "use"
    or fields.handler ~= "AttemptUseDoor" or fields.destinationMode ~= "assigned"
    or not ctx.load or world.biome ~= "Chaos" or not ctx.encounter or ctx.encounter.Name ~= "Empty_Chaos"
    or ctx.encounter.Completed ~= true or world.hub or world.dream or world.handlingDeath or world.primaryDown
    or not world.inputAllowed or not ctx.hero or ctx.hero.ObjectId ~= world.primaryActor
    or not ctx.game:PrimaryAlive(ctx.room, ctx.hero) or ctx.room.Leaving or ctx.screen or g.PlayingTextLines
    or (g.AreScreensActive and g.AreScreensActive()) or g.CurrentLootData or not allConnected(ctx.game)
    or type(g.thread) ~= "function" or type(g.IsAlive) ~= "function" or type(g.LeaveRoom) ~= "function"
    or not g.MapState.RoomRequiredObjects or next(g.MapState.RoomRequiredObjects)
    or door.Name ~= "SecretExitDoor" or door.ExitFunctionName ~= "LeaveRoomSecretExitDoorPresentation"
    or door.ResourceCosts or door.BaseResourceCosts or not eligible(g, door, door.OnUsedGameStateRequirements)
    or not eligible(g, door, door.AvailableRequirements)
    or door.InteractDistance and door.InteractDistance ~= chaosDoorRange
    or (door.InteractOffsetX or 0) ~= 0 or (door.InteractOffsetY or 0) ~= 0 then return end
  return plainStockDoorEvent(ctx, action)
end

local function chaosDoorOffer(state, ctx, action, old, facts)
  if not chaosDoorEvent(ctx, action) then return end
  local fields, door, world = action.fields, action.subject, ctx.world
  local actor = nearestPartyUse(ctx, action.id, chaosDoorRange, chaosDoorOffsetY)
  if not actor then return end
  local quotes = state.publishedQuotes and state.publishedQuotes.records
  local first, latest, recorded, activity
  if quotes then
    for _, row in ipairs(state.acks) do
      local quote = quotes[row.token]
      if row.kind == "exit" and row.generation == tostring(world.generation) and row.key == action.key
        and quote and quote.generation == world.generation and quote.id == action.id
        and quote.key == action.key and quote.kind == "exit" then
        if not row.doorNavigation and row.state ~= "rejected" then
          recorded = true
          if row.pressed == true or row.dispatched == true or row.departureObserved
            or row.sourceId or row.handlerObserved then activity = true end
          if row.state == "failed" and row.reason == "stock_target_unreachable" and row.retryable == true
            and row.pressed == false and row.dispatched ~= true and not row.departureObserved
            and not row.sourceId and not row.handlerObserved and row.focus == "none" and row.nativeFocus == -1
            and type(row.distance) == "number" and row.distance > chaosDoorRange then
            first, latest = first or row, row
          end
        end
      end
    end
  end
  if activity then return end
  if recorded then
    local recovery = state.chaosDoorRecovery
    if recovery and recovery.scope.load == ctx.load then
      if recovery.subject ~= door or not sameActionWorld(recovery.scope, ctx)
        or not samePresentationRoom(recovery.scope, ctx) then return end
    else
      if not first or latest == first or not old or old.subject ~= door or old.id ~= action.id
        or old.fields.destination ~= fields.destination then return end
      recovery = { scope = ctx, subject = door, first = first.request, latest = latest.request }
      state.chaosDoorRecovery = recovery
    end
    fields.exitRetryFor, fields.exitRetryRoot = recovery.latest, recovery.first
    fact(facts, "chaosExitRetry", recovery.latest, "stock_unpressed", {
      exitRetryFor = recovery.latest, exitRetryRoot = recovery.first, id = action.id,
      sourceName = door.Name, handler = fields.handler, destination = fields.destination,
      map = world.map, night = world.night, generation = world.generation, instance = world.instance,
      doorNavigation = "stock_exit", pressed = false, dispatched = false,
    })
  end
  fields.purpose, fields.doorNavigation = "chaosSecretExit", "stock_exit"
  fields.useSeat, fields.useActor = actor.seat, actor.actor.ObjectId
  fields.stockRange, fields.stockOffsetY = chaosDoorRange, chaosDoorOffsetY
  fields.primaryDistance, fields.distance = fields.distance, math.floor(actor.distance)
end

local function survivorExitRetry(state, ctx, action)
  local fields = action.fields
  local pickup = state.survivorPickupRecovery
  if action.kind ~= "exit" or fields.mode ~= "survivorUse" or fields.handler ~= "AttemptUseDoor"
    or fields.destinationMode ~= "assigned" or fields.zeroCosts ~= nil or ctx.world.required ~= 0
    or ctx.world.hostiles ~= 0 or not ctx.world.primaryDown or not pickup or not pickup.directRequest
    or fields.survivorSeat ~= pickup.seat or fields.survivorActor ~= pickup.actor
    or not sameActionWorld(pickup.scope, ctx) or not samePresentationRoom(pickup.scope, ctx)
    or not plainStockDoorEvent(ctx, action) then return end
  local reward = state.requests[pickup.directRequest]
  if not reward or reward.state ~= "completed" or reward.reason ~= "stock_required_use_observed"
    or reward.requiredRemoved ~= true or reward.survivorNavigation ~= "stock_use" or reward.sourceId ~= pickup.id
    or reward.handlerObserved ~= "UseConsumableItem" or reward.dispatched ~= true then return end
  local recovery = state.survivorExitRecovery
  if not recovery or recovery.pickup ~= pickup then
    for i = #state.acks, 1, -1 do
      local old = state.acks[i]
      local quote = state.publishedQuotes and state.publishedQuotes.records[old.token]
      if old.kind == "exit" and old.state == "failed" and old.reason == "stock_target_unreachable"
        and old.generation == reward.generation and old.pressed == false and old.dispatched == false
        and not old.survivorExitRetryFor and not old.handlerObserved and not old.sourceId
        and old.survivorSeat == pickup.seat and old.survivorActor == pickup.actor
        and quote and quote.kind == "exit" and quote.key == old.key and quote.generation == ctx.world.generation then
        recovery = { pickup = pickup, request = old.request }
        state.survivorExitRecovery = recovery
        break
      end
    end
  end
  if recovery and recovery.pickup == pickup then
    fields.survivorNavigation, fields.survivorExitRetryFor = "stock_exit", recovery.request
    return recovery
  end
end

local function directChronosDistance(ctx, action)
  local g, object, id = ctx.g, action.subject, action.id
  local text = object.NextInteractLines
  if not ctx.load or not postBossChronos(ctx, object, id)
    or not ctx.world.inputAllowed or ctx.world.primaryDown or ctx.world.handlingDeath or ctx.room.Leaving
    or ctx.screen or g.PlayingTextLines or g.AreScreensActive and g.AreScreensActive()
    or not ctx.hero or not ctx.game:PrimaryAlive(ctx.room, ctx.hero) or not ctx.game.BindHero
    or ctx.game:BindHero(ctx.game.hostSeat) ~= ctx.hero.ObjectId or g.IsAlive({ Id = ctx.hero.ObjectId }) ~= true
    or not g.MapState.RoomRequiredObjects or g.MapState.RoomRequiredObjects[id] ~= object
    or not useable(g, id) or object.InUse or object.IsDead or object.BlockUse or object.Exiting or object.ReceivingGift
    or object.AutoActivate or object.DisableOnUse or object.ResourceCosts or object.BaseResourceCosts or object.HealthCost
    or object.ManualRecordUse ~= true or next(object.OnUseEvents or {}) or object.NotifyName
    or not text or text.Name ~= action.key or text.OnQueuedFunctionName ~= "ChronosNPCSetup"
    or not text.OnQueuedFunctionArgs or text.OnQueuedFunctionArgs.RequiredRoomInteraction ~= true
    or not eligible(g, object, object.OnUsedGameStateRequirements)
    or not eligible(g, object, object.RoomRequiredGameStateRequirements)
    or not g.IsTextLineEligible(ctx.run, object, text) or next(g.RequiredKillEnemies or {})
    or #(ctx.game:ReadActors().enemies) ~= 0
    or type(g.GetDistance) ~= "function" or type(g.UseNPC) ~= "function" or type(g.thread) ~= "function" then return end
  if object.AggroedEnemyUseText and g.IsAggroedUnitBlockingInteract() then return end
  -- NPCs.sjson gives this original NPC 300 interaction units. Its authored
  -- hull contains a 90-unit disk even with its three-unit Thing offset.
  -- Limit the private fallback to that distance from its body, not its focus.
  local stockRange = math.min(tonumber(text.InteractDistance) or 300, 300)
  local directRange = stockRange + 90
  local distance = g.GetDistance({ Id = ctx.hero.ObjectId, DestinationId = id })
  if type(distance) == "number" and distance >= 0 and distance < math.huge and stockRange > 0 then
    return distance, directRange, stockRange
  end
end

local function requiredDialogueRetry(state, ctx, new, old, previous, facts)
  local fields = new.fields
  if not fields.npcNavigationRevision or not ctx.world.inputAllowed or ctx.screen or ctx.g.PlayingTextLines
    or ctx.g.AreScreensActive and ctx.g.AreScreensActive() or not allConnected(ctx.game) then return end
  local retry = state.requiredDialogueRecovery
  if retry and retry.scope.load == ctx.load and retry.dialogue == new.key then
    if retry.subject ~= new.subject or not samePresentationRoom(retry.scope, ctx)
      or not sameActionWorld(retry.scope, ctx) then return end
  else
    if not old or not old.spent or old.subject ~= new.subject or old.id ~= new.id
      or old.fields.handler ~= "UseNPC" or old.fields.required ~= true or old.fields.cost
      or not previous or previous.token ~= old.token
      or previous.kind ~= "dialogue" or previous.key ~= new.key
      or previous.generation ~= tostring(ctx.world.generation) or previous.state ~= "failed"
      or previous.reason ~= "stock_target_unreachable" or previous.pressed ~= false
      or previous.dispatched == true or previous.sourceId or previous.handlerObserved then return end
    local modern = old.fields.npcNavigationRevision ~= nil
    if modern then
      local quotes = state.publishedQuotes and state.publishedQuotes.records
      local quote = quotes and quotes[previous.token]
      if old.fields.npcNavigation or old.fields.requiredUseRetryFor or previous.requiredUseRetryFor
        or previous.requiredUseRoot or previous.dispatched ~= false or previous.neutralized ~= true
        or previous.retryable ~= false or previous.navigation ~= "stock_npc_offset_walk"
        or not quote or quote.kind ~= "dialogue" or quote.key ~= new.key or quote.id ~= new.id
        or quote.generation ~= ctx.world.generation then return end
    end
    retry = { request = previous.request, scope = ctx, subject = new.subject, dialogue = new.key, modern = modern }
    state.requiredDialogueRecovery = retry
  end
  local request = retry.request
  local proof = {
    id = new.id, sourceName = fields.object, handler = fields.handler, dialogue = new.key,
    required = true, useable = true, generation = ctx.world.generation, night = ctx.world.night,
    instance = ctx.world.instance, map = ctx.world.map }
  if retry.modern then
    local distance, directRange, stockRange = directChronosDistance(ctx, new)
    if not distance then return end
    fields.npcRecovery, fields.npcNavigation = "offset_unpressed", "stock_use"
    fields.distance, fields.directRange, fields.stockRange = math.floor(distance), directRange, stockRange
    proof.npcRecovery, proof.npcNavigation = fields.npcRecovery, fields.npcNavigation
    proof.distance, proof.directRange, proof.stockRange = fields.distance, directRange, stockRange
  elseif retry.retryRequest and (not state.pending or state.pending.row.request ~= retry.retryRequest) then
    local second = state.requests[retry.retryRequest]
    if not second or second.generation ~= tostring(ctx.world.generation) or second.kind ~= "dialogue"
      or second.key ~= new.key or second.requiredUseRetryFor ~= retry.request or second.requiredUseRoot
      or second.state ~= "failed" or second.reason ~= "stock_target_unreachable"
      or second.pressed ~= false or second.dispatched ~= false or second.neutralized ~= true
      or second.navigation ~= "stock_npc_offset_walk" or second.sourceId or second.handlerObserved then return end
    local distance, directRange, stockRange = directChronosDistance(ctx, new)
    if not distance or distance > directRange then return end
    distance = math.floor(distance)
    request = retry.retryRequest
    fields.requiredUseRoot, fields.npcNavigation = retry.request, "stock_use"
    fields.distance, fields.directRange, fields.stockRange = distance, directRange, stockRange
    proof.requiredUseRoot, proof.npcNavigation = fields.requiredUseRoot, fields.npcNavigation
    proof.distance, proof.directRange, proof.stockRange = distance, directRange, stockRange
  end
  fields.requiredUseRetryFor = request
  fact(facts, "requiredDialogueRetry", request, "stock_unstarted", proof)
end

local function chronosApproachReadback(state, ctx, facts, offers)
  if config.stageName ~= "Campaign" or not ctx.load or ctx.load.name ~= "F_PostBoss01"
    or not ctx.encounter or ctx.encounter.Name ~= "Story_Chronos_01" then return end
  local g, id = ctx.g, 561902
  local map = g.MapState or {}
  local active = (g.ActiveEnemies or {})[id]
  local required = (map.RoomRequiredObjects or {})[id]
  local object = required or active
  local text = object and object.NextInteractLines
  local title = text and text.Name or "ChronosFirstMeeting"
  local key = "dialogue/" .. title .. "/561902/0"
  local old, candidate = state.offers[key], offers[key]
  local request = old and old.spentRequest and state.requests[old.spentRequest]
  local published = old and state.publishedQuotes and state.publishedQuotes.records[old.token]
  local function read(fn, ...)
    if type(fn) ~= "function" then return "unavailable" end
    local ok, value = pcall(fn, ...)
    if not ok then return "error" end
    if value == nil then return "none" end
    return value
  end
  local eligibility = {}
  local textEligible = text and read(g.IsTextLineEligible, ctx.run, object, text, nil, nil, eligibility)
  local screenNames = {}
  for name in pairs(g.ActiveScreens or {}) do screenNames[#screenNames + 1] = name end
  table.sort(screenNames)
  fact(facts, "npcApproachReadback", title, "diagnostic", {
    revision = 1, generation = ctx.world.generation, id = id, spawned = ctx.run.SpawnedChronosForTaunt == true,
    activePresent = active ~= nil, requiredPresent = required ~= nil, sameNativeTable = active ~= nil and active == required,
    objectId = object and object.ObjectId, objectName = object and object.Name, handler = object and object.OnUsedFunctionName,
    exists = read(g.IdExists, { Id = id }), useable = read(g.IsUseable, { Id = id }),
    nativeName = read(g.GetName, { Id = id }), nextText = text and text.Name, queuedFunction = text and text.OnQueuedFunctionName,
    queuedRequired = text and text.OnQueuedFunctionArgs and text.OnQueuedFunctionArgs.RequiredRoomInteraction,
    textEligible = textEligible, textFailedRequirement = eligibility.FirstFailedRequirement,
    resourceCosts = object and object.ResourceCosts ~= nil, baseResourceCosts = object and object.BaseResourceCosts ~= nil,
    healthCost = object and object.HealthCost, autoActivate = object and object.AutoActivate == true,
    exiting = object and object.Exiting == true, gifting = object and object.ReceivingGift == true,
    sameScope = sameScope(state.scope, ctx) == true, oldToken = old and old.token, oldSpent = old and old.spent == true,
    oldSameObject = old and old.subject == object, oldRevision = old and old.fields.npcNavigationRevision,
    oldRequest = old and old.spentRequest, oldAckState = request and request.state, oldAckReason = request and request.reason,
    oldAckGeneration = request and request.generation, oldAckPressed = request and request.pressed,
    oldAckMatches = request and request.token == old.token and request.key == old.key,
    publishedId = published and published.id, publishedGeneration = published and published.generation,
    hasCandidate = candidate ~= nil, candidateRevision = candidate and candidate.fields.npcNavigationRevision,
    playing = g.PlayingTextLines == true, screen = ctx.world.screen, screensActive = read(g.AreScreensActive),
    screens = #screenNames > 0 and table.concat(screenNames, "+") or "none",
    focus = ctx.world.focusedObject, nativeFocus = ctx.world.nativeFocus, pending = state.pending ~= nil })
end

local function recoveredPinClear(settled, ctx)
  local prior, current = settled.primaryLease, ctx.encounterClearLease
  if not prior or not current or not samePresentationRoom(settled.scope, ctx)
    or ctx.world.usedBlockDeath ~= true or ctx.world.primaryDown or not ctx.world.inputAllowed
    or current.encounter ~= prior.encounter or current.wave ~= settled.wave then return false end
  local old, live = prior.world, current.world
  -- The new lease already passed the native Fates eligibility and living
  -- actor checks. The Pin must have restored the original primary in place.
  if live.survivorSeat or live.attacker ~= old.attacker or live.attackerId ~= old.attackerId
    or live.attackerId ~= ctx.world.primaryActor or live.attacker.Health ~= 1
    or live.session ~= old.session or live.map ~= old.map or live.map.UsedBlockDeath ~= true then return false end
  for seat = 1, 4 do
    if current.roster[seat].id ~= prior.roster[seat].id then return false end
  end
  return true
end

local function chronosHitRetry(state, ctx, action, old, row)
  local fields = action.fields
  if fields.mode ~= "chronosHit" then return end
  local retry = state.chronosHitRetry
  if not retry and not state.pending and old and old.spent and old.subject == action.subject
    and old.fields.mode == "chronosHit" and old.fields.chronosHitNavigation == nil
    and row and row.state == "failed" and row.reason == "stock_chronos_hit_unconfirmed"
    and row.kind == action.kind and row.key == action.key and row.generation == tostring(ctx.world.generation)
    and row.attacked == false and row.attackSamples == 0 and row.hitObserved == false and row.pressed == false
    and row.handlerObserved == nil and row.sourceWeapon == nil
    and row.sourceId == action.id and row.sourceName == fields.sourceName
    and row.actorSeat == old.fields.actorSeat and row.actorId == old.fields.actorId and row.weapon == old.fields.weapon then
    local quote = state.publishedQuotes and state.publishedQuotes.records[row.token]
    if quote and quote.kind == action.kind and quote.key == action.key and quote.id == action.id
      and quote.generation == ctx.world.generation then
      retry = { scope = ctx, npc = action.subject, prior = row }
      state.chronosHitRetry = retry
    end
  end
  if not retry or retry.scope.load ~= ctx.load then return end
  local prior = retry.prior
  if retry.npc ~= action.subject or retry.scope.hero ~= ctx.hero or retry.scope.encounter ~= ctx.encounter
    or not samePresentationRoom(retry.scope, ctx) or prior.weapon ~= fields.weapon
    or prior.actorId ~= fields.actorId or prior.actorSeat ~= fields.actorSeat then
    action.spent = true
    ctx.chronosReady.value = "blocked"
    return
  end
  fields.chronosHitRetryFor = prior.request
  ctx.chronosReady.chronosHitRetryFor = prior.request
  return retry
end

local function observeChronosDialogue(state, ctx, facts)
  local visit = state.chronosReveal
  if not visit or state.pending or not samePresentationRoom(visit.scope, ctx)
    or visit.scope.hero ~= ctx.hero or visit.scope.encounter ~= ctx.encounter or not allConnected(ctx.game) then return end
  local g, world = ctx.g, ctx.world
  local row = state.requests[visit.request]
  if not row or row.kind ~= "objective" or row.key ~= chronosFollowUp
    or row.state ~= "failed" or row.reason ~= "stock_chronos_hit_target_unavailable"
      and row.reason ~= "stock_chronos_hit_unconfirmed"
    or row.generation ~= tostring(world.generation)
    or row.pressed ~= true or row.attacked ~= true or type(row.attackSamples) ~= "number" or row.attackSamples <= 0
    or row.hitObserved ~= false or row.handlerObserved ~= nil or row.sourceWeapon ~= nil
    or row.chronosHitRetryFor ~= visit.retryFor or row.weapon ~= visit.weapon
    or row.actorSeat ~= ctx.game.hostSeat or row.actorId ~= world.primaryActor
    or world.heroDead or world.handlingDeath or not g.GetEquippedWeapon or g.GetEquippedWeapon() ~= row.weapon then return end
  local npc, title = storyDialogue(ctx)
  local screen, dialogue = ctx.screen, state.dialogue
  local required = g.MapState and g.MapState.RoomRequiredObjects
  local runText = ctx.run.TextLinesRecord
  local profileText = g.GameState and g.GameState.TextLinesRecord
  if title ~= chronosFollowUp or npc ~= visit.source or npc.ObjectId ~= row.sourceId or npc.Name ~= row.sourceName
    or not postBossChronos(ctx, npc, row.sourceId) or not required or required[row.sourceId] ~= npc
    or npc.DoingOnHitConversation ~= true or npc.OnHitFunctionName ~= chronosOnHit
    or not g.ActiveScreens or g.ActiveScreens.Dialog ~= screen
    or not dialogue or dialogue.screen ~= screen or dialogue.source ~= npc or type(dialogue.serial) ~= "number"
    or not runText or runText[title] == nil or not profileText or profileText[title] == nil then return end
  visit.dialogueObserved, visit.openingMode = true, "dialogue_only"
  fact(facts, "chronosRevealFollowUp", title, "dialogue", {
    id = row.sourceId, sourceId = row.sourceId, sourceName = row.sourceName,
    actorId = row.actorId, actorSeat = row.actorSeat, weapon = row.weapon, handler = chronosOnHit,
    request = row.request, chronosHitRetryFor = visit.retryFor, openingMode = visit.openingMode,
    attacked = row.attacked, attackSamples = row.attackSamples, hitObserved = row.hitObserved,
    dialogue = title, screen = "Dialog", waiter = "NarrativeLineNextInput", line = dialogue.serial,
    generation = world.generation, night = world.night, instance = world.instance, map = world.map,
  })
end

local function refresh(state, ctx)
  if ctx.load and state.chronosHitRetry and state.chronosHitRetry.scope.load ~= ctx.load then
    state.chronosHitRetry = nil
  end
  local fallback = state.encounterClearFallback
  if fallback then
    local valid = ctx.game.CampaignEncounterTargets and samePresentationRoom(fallback.scope, ctx)
      and ctx.encounter == fallback.lease.encounter and ctx.encounter.CurrentWaveNum == fallback.wave
    if valid then
      valid = ctx.game:CampaignEncounterTargets(ctx.world.generation, fallback.lease, true)
    end
    if not valid then state.encounterClearFallback, fallback = nil, nil end
  end
  local offers, facts = collect(ctx, fallback or state.pending and state.pending.kill)
  if config.stageName == "Campaign" then
    observeChronosDialogue(state, ctx, facts)
    chronosRevealReadback(state, ctx, offers, facts)
  end
  if state.pending and state.pending.kill then
    offers = {}
    if config.stageName ~= "Guardian" or ctx.world.scoped then guardianPresentation(state, ctx, offers) end
  end
  if config.stageName == "Campaign" then anomalyExitPresentation(state, ctx, offers, facts) end
  local upgraded = state.navigationRevision ~= navigationRevision
  state.navigationRevision = navigationRevision
  if upgraded then state.approachExhausted = {} end
  local gardenUpgraded = state.gardenNavigationRevision ~= gardenNavigationRevision
  state.gardenNavigationRevision = gardenNavigationRevision
  if gardenUpgraded then state.gardenApproachExhausted = {} end
  if ctx.load and state.approachLoad ~= ctx.load then
    state.approachLoad, state.approachExhausted, state.miningFenced = ctx.load, {}, {}
    state.gardenApproachExhausted = {}
  end
  miningReadback(state, ctx, facts)
  for key in pairs(state.approachExhausted or {}) do offers[key] = nil end
  for key, action in pairs(offers) do
    if action.fields.handler == "UsePickaxePoint" and state.miningFenced and state.miningFenced[action.subject] then
      offers[key] = nil
    elseif action.fields.gardenNavigationRevision and state.gardenApproachExhausted[gardenApproachKey(action)] then
      offers[key] = nil
    end
  end
  local byToken = {}
  local same = sameScope(state.scope, ctx)
  local settled = state.clearSettled
  local introClear = ctx.encounterClearLease and (ctx.encounterClearLease.fishman or ctx.encounterClearLease.generatedIntro)
  if settled and (ctx.load and ctx.load ~= settled.scope.load or settled.wave
    and (not samePresentationRoom(settled.scope, ctx) or ctx.encounter ~= (settled.parent or settled.action.subject))) then
    state.clearSettled, settled = nil, nil
  end
  local pinRecovered = settled and recoveredPinClear(settled, ctx)
  chronosApproachReadback(state, ctx, facts, offers)
  for key, new in pairs(offers) do
    local old = same and state.offers[key]
    local previous = old and old.spentRequest and state.requests[old.spentRequest]
    local retiredHit = not same and state.scope and state.scope.load == ctx.load and state.offers[key]
    if new.fields.mode == "chronosHit" and retiredHit and retiredHit.spent then
      new.spent, new.spentRequest = true, retiredHit.spentRequest
    end
    local hitRetry = chronosHitRetry(state, ctx, new, old, previous)
    if new.kind == "exit" and new.fields.object == "SecretExitDoor" then chaosDoorOffer(state, ctx, new, old, facts) end
    requiredLootRetry(state, ctx, new, old, previous, facts)
    requiredHeartApproachRetry(state, ctx, new, old, previous, facts)
    requiredDialogueRetry(state, ctx, new, old, previous, facts)
    local dialogueRecovery = state.requiredDialogueRecovery
    local directVisit = state.directDialogueVisit
    if new.fields.npcNavigationRevision and not new.fields.requiredUseRetryFor and not (old and old.spent)
      and not (dialogueRecovery and dialogueRecovery.scope.load == ctx.load and dialogueRecovery.subject == new.subject
        and dialogueRecovery.dialogue == new.key)
      and not (directVisit and directVisit.load == ctx.load and directVisit.subject == new.subject and directVisit.dialogue == new.key) then
      local distance, directRange, stockRange = directChronosDistance(ctx, new)
      if distance then
        new.fields.npcNavigation = "stock_use"
        new.fields.distance, new.fields.directRange, new.fields.stockRange = math.floor(distance), directRange, stockRange
      end
    end
    local survivorRecovery = survivorPickupRetry(state, ctx, new, old, previous)
    local exitRecovery = survivorExitRetry(state, ctx, new)
    local rearmExit = old and old.spent and new.kind == "exit" and state.retryToken == old.token
    if rearmExit and new.fields.purpose == "guardianExit" and previous and previous.endActorX
      and not new.fields.focused and old.subject == new.subject and old.fields.range == new.fields.range
      and old.fields.offsetX == new.fields.offsetX and old.fields.offsetY == new.fields.offsetY then
      local x, y = ctx.game:location(ctx.hero.ObjectId)
      -- A new token alone cannot change the result of the same placement.
      rearmExit = x and y and (math.abs(x - previous.endActorX) > 8 or math.abs(y - previous.endActorY) > 8)
    end
    local rearmClear = previous and new.kind == "clear" and (previous.state == "completed"
      or new.fields.method == "encounter" and previous.state == "failed" and previous.workerSettled == true)
    local rearmApproach = upgraded and previous and previous.state == "failed" and previous.pressed == false
      and previous.reason == "stock_target_unreachable" and old.subject == new.subject
      and (new.fields.optional or new.kind == "interact" and tonumber(new.fields.range)
        and not previous.sourceId and not previous.handlerObserved and previous.dispatched ~= true)
    local legacyGarden = old and new.fields.gardenNavigationRevision and not old.fields.gardenNavigationRevision
      and old.subject == new.subject and old.fields.handler == "UseGardenPlot" and old.fields.purpose == "harvest"
      and old.fields.ready == true and not old.fields.cost and old.fields.resource == new.fields.resource
    local rearmGarden = gardenUpgraded and legacyGarden and previous and previous.state == "failed"
      and previous.reason == "stock_target_unreachable" and previous.pressed == false and previous.retryable == false
      and not previous.handlerObserved and not previous.sourceId and previous.dispatched ~= true
    local clearGroup = new.fields.method == "encounter" and ctx.encounterClearTargets or ctx.clearTargets
    local clearTarget = new.kind == "clear" and clearGroup[1]
    if fallback and clearTarget and clearTarget.encounter == fallback.lease.encounter
      and clearTarget.wave == fallback.wave and clearTarget.survivorSeat == fallback.lease.world.survivorSeat
      and (not clearTarget.survivorSeat or clearTarget.survivorActor == fallback.lease.world.attackerId) then
      new.fields.clearFallback = fallback.id
    elseif pinRecovered and clearTarget and new.fields.method == "encounter"
      and clearTarget.encounter == settled.action.subject then
      new.fields.clearSettled = settled.id
    elseif settled and clearTarget and new.fields.survivorSeat and ctx.load == settled.scope.load
      and (not settled.parent and (new.fields.method == "encounter") == (introClear == true)
        or settled.parent and new.fields.method == "encounter" and new.fields.guardianParent == settled.parent.Name
          and new.fields.guardianActor == settled.action.fields.guardianActor)
      and ctx.run == settled.scope.run and sameMembers(settled.scope, ctx)
      and new.fields.survivorActor ~= settled.action.fields.survivorActor
      and (not settled.wave or new.fields.survivorSeat ~= (settled.action.fields.survivorSeat or settled.scope.world.primarySeat)
        and new.fields.survivorActor ~= (settled.action.fields.survivorActor or settled.scope.world.primaryActor))
      and clearTarget.encounter == settled.action.subject then
      local previousWave = settled.wave or settled.action.fields.wave
      if (clearTarget.wave or "none") == (previousWave or "none") then
        new.fields.clearSettled = settled.id
      elseif config.stageName == "Campaign" and ctx.encounter == clearTarget.encounter
        and (introClear or ctx.encounter.Generated == true and ctx.encounter.EncounterType == "Default")
        and new.fields.survivorSeat ~= settled.action.fields.survivorSeat
        and ctx.world.night == settled.scope.world.night
        and type(previousWave) == "number" and previousWave >= 1 and math.floor(previousWave) == previousWave
        and clearTarget.wave == previousWave + 1 then
        local ack = state.requests[settled.id]
        if ack and ack.state == "failed" and ack.reason == "stock_clear_attacker_changed"
          and ack.workerSettled and ack.workerPending == 0 and ack.workerInFlight == 0
          and type(ack.workerStarted) == "number" and ack.workerStarted == ack.workerReturned then
          new.fields.clearPriorWave = settled.id
        end
      end
    end
    local clearUnit
    if clearTarget and #ctx.clearTargets == 1 and (new.fields.method == "guardianKill"
      or new.fields.method == "damage" and clearTarget.mode == "damage") then
      clearUnit = clearTarget.unit
    end
    local stamp = clearUnit and new.fields.method == "damage" and clearStamp(ctx.clearTargets)
    local guardianOwner = clearTarget and clearTarget.guardianOwner
    local guardianParent = clearTarget and clearTarget.guardianParent
    local sameClear = not clearTarget or old and old.fields.wave == new.fields.wave
      and old.fields.method == new.fields.method and old.fields.survivorSeat == new.fields.survivorSeat
      and old.fields.survivorActor == new.fields.survivorActor
      and old.guardianOwner == guardianOwner and old.guardianParent == guardianParent
      and old.fields.guardianActor == new.fields.guardianActor and old.fields.guardianParent == new.fields.guardianParent
      and (not clearUnit or (old.clearUnit or old.damageUnit) == clearUnit and old.stamp == stamp)
    if old and not rearmExit and not rearmClear and not rearmApproach and not rearmGarden
      and old.subject == new.subject and old.fields.round == new.fields.round
      and old.fields.offset == new.fields.offset and old.fields.category == new.fields.category
      and old.fields.actorId == new.fields.actorId and old.fields.actorSeat == new.fields.actorSeat
      and (new.fields.purpose ~= "arachneCocoon" or old.fields.mode == new.fields.mode)
      and old.fields.targetOffset == new.fields.targetOffset and old.fields.targetCategory == new.fields.targetCategory
      and old.fields.survivorSeat == new.fields.survivorSeat and old.fields.survivorActor == new.fields.survivorActor
      and old.fields.clearSettled == new.fields.clearSettled and old.fields.clearPriorWave == new.fields.clearPriorWave
      and old.fields.clearFallback == new.fields.clearFallback
      and old.fields.destination == new.fields.destination
      and old.fields.resource == new.fields.resource and old.fields.nodeHealth == new.fields.nodeHealth
      and old.fields.palaceTexts == new.fields.palaceTexts
      and (legacyGarden or old.fields.grantAmount == new.fields.grantAmount
        and old.fields.seed == new.fields.seed and old.fields.plotSerial == new.fields.plotSerial)
      and (new.fields.handler ~= "UseGardenPlot" or old.fields.purpose == new.fields.purpose)
      and old.fields.cost == new.fields.cost and old.fields.rarity == new.fields.rarity
      and old.fields.zeroCosts == new.fields.zeroCosts
      and old.fields.parentRequest == new.fields.parentRequest and old.fields.screenInstance == new.fields.screenInstance
      and old.fields.reward == new.fields.reward and old.fields.handler == new.fields.handler
      and old.fields.requiredLootRetry == new.fields.requiredLootRetry
      and old.fields.requiredUseRetryFor == new.fields.requiredUseRetryFor
      and old.fields.requiredUseRoot == new.fields.requiredUseRoot
      and old.fields.survivorExitRetryFor == new.fields.survivorExitRetryFor
      and old.fields.sourceId == new.fields.sourceId and old.fields.traitName == new.fields.traitName
      and old.fields.menuInstance == new.fields.menuInstance and old.fields.traitCount == new.fields.traitCount
      and old.fields.curseTrait == new.fields.curseTrait and old.fields.blessingTrait == new.fields.blessingTrait
      and old.fields.lootNavigation == new.fields.lootNavigation
      and old.fields.doorNavigation == new.fields.doorNavigation
      and old.fields.exitRetryFor == new.fields.exitRetryFor and old.fields.exitRetryRoot == new.fields.exitRetryRoot
      and old.fields.useSeat == new.fields.useSeat and old.fields.useActor == new.fields.useActor
      and old.fields.weapon == new.fields.weapon
      and old.fields.chronosHitRetryFor == new.fields.chronosHitRetryFor
      and old.fields.healthCost == new.fields.healthCost and old.fields.encounterCost == new.fields.encounterCost
      and sameClear then
      new.token, new.spent, new.spentRequest = old.token, old.spent, old.spentRequest
    else
      state.serial = state.serial + 1
      new.token = "c" .. state.serial
    end
    if rearmExit then state.retryToken = nil end
    if hitRetry and hitRetry.request then new.spent, new.spentRequest = true, hitRetry.request end
    local retainedLootRecovery = state.requiredLootRecovery
    if new.kind == "interact" and retainedLootRecovery
      and retainedLootRecovery.subject == new.subject and retainedLootRecovery.scope.load == ctx.load then
      local spent = new.fields.lootNavigation and retainedLootRecovery.directRequest
        or not new.fields.requiredUseRoot and retainedLootRecovery.retryRequest
      if spent then new.spent, new.spentRequest = true, spent end
    end
    local trialVisit = state.trialUseVisit
    if new.kind == "interact" and trialVisit and trialVisit.load == ctx.load and trialVisit.subject == new.subject then
      new.spent, new.spentRequest = true, trialVisit.request
    end
    if new.fields.purpose == "maxHealthPickup" and new.fields.lootNavigation and not new.fields.requiredLootRetry
      and old and old.spent and old.subject == new.subject then
      new.spent, new.spentRequest = true, old.spentRequest
    end
    local doorVisit = state.chaosDoorVisit
    if new.kind == "exit" and doorVisit and doorVisit.load == ctx.load and doorVisit.subject == new.subject then
      new.spent, new.spentRequest = true, doorVisit.request
    end
    if new.kind == "dialogue" and dialogueRecovery and dialogueRecovery.retryRequest
      and dialogueRecovery.subject == new.subject and dialogueRecovery.dialogue == new.key
      and dialogueRecovery.scope.load == ctx.load then
      local spent = new.fields.npcNavigation == "stock_use" and dialogueRecovery.directRequest
        or new.fields.npcNavigation ~= "stock_use" and dialogueRecovery.retryRequest
      if spent then new.spent, new.spentRequest = true, spent end
    end
    if new.kind == "dialogue" and directVisit and directVisit.load == ctx.load
      and directVisit.subject == new.subject and directVisit.dialogue == new.key then
      new.spent, new.spentRequest = true, directVisit.request
    end
    if survivorRecovery and survivorRecovery.retryRequest then
      local spent = new.fields.requiredUseRoot and survivorRecovery.directRequest
      if spent or not new.fields.requiredUseRoot then
        new.spent, new.spentRequest = true, spent or survivorRecovery.retryRequest
      end
    end
    if exitRecovery and exitRecovery.dispatchedRequest then
      new.spent, new.spentRequest = true, exitRecovery.dispatchedRequest
    end
    new.stamp, new.clearUnit = stamp, clearUnit
    new.guardianOwner, new.guardianParent = guardianOwner, guardianParent
    byToken[new.token] = new
  end
  state.scope, state.offers, state.byToken = ctx, offers, byToken
  return facts
end

local function submitSample(ctx, moveX, moveY, buttons, seat)
  return ctx.game:SubmitInput(ctx.world.generation, seat or ctx.game.hostSeat,
    { moveX = moveX, moveY = moveY, buttons = buttons or 0 })
end

local function useRecord(g, object)
  local profile = g.GameState
  return profile and profile.UseRecord and (profile.UseRecord[object.Name] or 0)
end

local function trackSpend(state, name)
  state.trackedSpend = state.trackedSpend or {}
  state.trackedSpend[name] = true
end

local function prepareWeaponCraft(state, ctx, action)
  local g, screen, button = ctx.g, ctx.screen, action.subject
  if g.GetTopScreen() ~= screen or not weaponPurchaseButton(g, screen, button) then return false end
  if not weaponCostsReady(g, screen, button) then
    local prior = screen.SelectedItem
    if prior and prior ~= button then
      if prior.Screen ~= screen or prior.OnMouseOffFunctionName ~= "MouseOffWeaponShopItem" then return false end
      g.MouseOffWeaponShopItem(prior)
    end
    g.MouseOverWeaponShopItem(button)
  end
  if g.GetTopScreen() ~= screen or not weaponPurchaseButton(g, screen, button)
    or not weaponCostsReady(g, screen, button) or not ctx.game:InputAllowed()
    or not (button.Free or affordable(g, button.Data.Cost))
    or not eligible(g, button.Data, button.Data.PurchaseRequirements)
    or g.GameState.WeaponsUnlocked[action.key] then return false end
  for name in pairs(button.Data.Cost) do trackSpend(state, name) end
  return true
end

local function execute(state, ctx, action, request)
  local game, g, fields = ctx.game, ctx.g, action.fields
  if fields.mode == "directCocoon" then
    local row = request.row
    row.pressed, row.dispatched, row.neutralized = false, false, false
    row.workerStarted, row.workerReturned, row.workerPending, row.workerInFlight = 0, 0, 1, 0
    row.workerSettled = false
    row.sourceId, row.sourceName, row.actorSeat, row.actorId = action.id, action.key, fields.actorSeat, fields.actorId
    request.directCocoon = { scope = ctx, action = action, actor = ctx.cocoonActor, map = g.MapState,
      obstacles = g.MapState.ActiveObstacles }
    return
  elseif fields.mode == "use" or fields.mode == "autoExit" or fields.mode == "giftOpen"
    or fields.mode == "expose" or fields.mode == "strike" or fields.mode == "proximity"
    or fields.mode == "survivorUse" or fields.mode == "anomalyCapture" or fields.mode == "chronosHit" then
    local seat = fields.survivorSeat or game.hostSeat
    request.move = { action = action, scope = ctx, start = g._worldTime,
      step = 0, record = useRecord(g, action.subject), connection = game.session.slots[seat],
      connectionGeneration = game.session.slots[seat].connectionGeneration,
      lease = fields.mode == "survivorUse" and ctx.survivorUse or nil }
    if fields.purpose == "anomalyStart" or fields.mode == "anomalyCapture" then
      request.row.purpose, request.row.actorSeat, request.row.actorId = fields.purpose, fields.actorSeat, fields.actorId
      request.row.captureId = fields.captureId
    end
    if fields.mode == "chronosHit" then
      local row = request.row
      row.purpose, row.weapon = fields.purpose, fields.weapon
      row.actorSeat, row.actorId = fields.actorSeat, fields.actorId
      row.sourceId, row.sourceName = action.id, fields.sourceName
      row.attacked, row.hitObserved, row.attackSamples = false, false, 0
      row.chronosHitNavigation, row.attackRange = fields.chronosHitNavigation, fields.attackRange
      row.stockWeaponRange, row.chronosHitRetryFor = fields.stockWeaponRange, fields.chronosHitRetryFor
      if fields.chronosHitRetryFor then state.chronosHitRetry.request = row.request end
    end
    if fields.purpose == "arachneCocoon" then
      request.move.obstacles = g.MapState.ActiveObstacles
      request.move.ticksBefore = action.subject.HealthTicks
      request.move.actor = ctx.cocoonActor
    end
    return
  elseif fields.mode == "clear" then
    local sustained = fields.method == "encounter"
    local targets = sustained and ctx.encounterClearTargets or ctx.clearTargets
    local lease = sustained and ctx.encounterClearLease or nil
    if sustained and not lease then return false, "stock_encounter_clear_scope_changed" end
    local id, reason = game:KillAll(ctx.world.generation, targets, lease)
    if not id then return false, reason end
    request.kill, request.clearAction, request.clearScope = id, action, ctx
    if fields.method == "ordinary" or fields.method == "guardianKill" or fields.guardianParent then
      request.row.method, request.row.wave = fields.method, fields.wave
    end
    if fields.method == "guardianKill" or fields.guardianParent and fields.method == "damage" then
      request.row.targetId, request.row.targetName = fields.targetId, fields.targetName
    end
    if sustained then
      local row = request.row
      row.method, row.wave, row.lastWave, row.batches = fields.method, fields.wave, fields.wave, 1
      row.targets, row.resolved, row.deaths, row.armorSteps = 0, 0, 0, 0
      row.encounterCompleted = false
      request.encounterClear = { lease = lease, lastProgress = g._worldTime, started = 0, returned = 0 }
    end
    if fields.clearSettled or fields.clearPriorWave then state.clearSettled = nil end
    if fields.clearFallback then state.encounterClearFallback = nil end
    return
  elseif fields.mode == "claim" then
    local instance, reason = game:ClaimBoon(fields.seat, fields.roomId, action.id, fields.round, action.key)
    if not instance then return false, reason end
    return true, "stock_grant"
  elseif fields.mode == "questView" then
    g.MouseOverQuest(action.subject)
    return g.GameState.QuestsViewed[action.key] == true, "stock_quest_view"
  elseif fields.mode == "notify" or fields.mode == "weaponCraft" then
    local event = fields.event
    if not g.HasWaitUntil(event) then return false, "stock_waiter_unavailable" end
    if fields.mode == "weaponCraft" and (not prepareWeaponCraft(state, ctx, action) or not g.HasWaitUntil(event)) then
      return false, "stock_weapon_focus_unconfirmed"
    end
    if action.kind == "spell" then
      request.spell = { scope = ctx, screen = ctx.screen, button = action.subject, source = ctx.screen.Source,
        before = ctx.hero.SlottedSpell, fields = fields,
        lease = fields.survivorSeat and state.spellPickup.lease or nil }
    elseif fields.purpose == "chaosTrialPick" then
      local source, button = trialChoiceSource(ctx), action.subject
      local item = source and source.UpgradeOptions and source.UpgradeOptions[button.Index]
      if not item or item.Blocked or item.Type ~= "TransformingTrait" or not trialChoiceOption(ctx.screen, source, button, item)
        or source.ObjectId ~= fields.sourceId or ctx.world.menuInstance ~= fields.menuInstance
        or item.ItemName ~= fields.blessingTrait or item.SecondaryItemName ~= fields.curseTrait
        or button.OnPressedFunctionName ~= trialChoiceHandler or not useable(g, button.Id)
        or not g.AddTraitToHero or not g.HandleUpgradeChoiceSelection
        or type(ctx.hero.Traits) ~= "table" or type(ctx.hero.TraitDictionary) ~= "table"
        or state.trialChoiceScreen == ctx.screen then return false, "stock_chaos_trial_scope_changed" end
      local before = {}
      for _, trait in pairs(ctx.hero.Traits) do before[trait] = true end
      for _, trait in pairs(ctx.hero.TraitDictionary[fields.curseTrait] or {}) do before[trait] = true end
      request.trialChoice = { scope = ctx, screen = ctx.screen, source = source, button = button,
        data = button.Data, before = before, fields = fields }
      local row = request.row
      row.pressed, row.dispatched = false, false
      row.sourceId, row.sourceName, row.buttonId = source.ObjectId, source.Name, button.Id
      row.menuInstance, row.screen, row.waiter = fields.menuInstance, ctx.screen.Name, event
      row.curseTrait, row.blessingTrait = fields.curseTrait, fields.blessingTrait
    elseif fields.handler == tradeDeclineHandler then
      local button, source, traits, name = tradeDeclineTarget(ctx)
      if not button or button ~= action.subject or state.tradeDeclineScreen == ctx.screen
        or source.ObjectId ~= fields.sourceId or name ~= fields.traitName or #traits ~= fields.traitCount
        or ctx.world.menuInstance ~= fields.menuInstance then return false, "stock_trade_scope_changed" end
      request.trade = { scope = ctx, screen = ctx.screen, source = source, button = button,
        traits = { table.unpack(traits) }, itemGiven = source.ItemGiven, fields = fields }
      request.row.pressed, request.row.dispatched = false, false
    end
    g.CancelNotify({ Name = event })
    g.NotifyResultsTable[event] = action.id or "ContinueText"
    if request.trade then
      state.tradeDeclineScreen = ctx.screen
      request.row.dispatched = true
    end
    if request.trialChoice then
      state.trialChoiceScreen = ctx.screen
      request.row.dispatched = true
    end
    g.notifyExistingWaiters(event)
    if request.spell or request.trade or request.trialChoice then return end
    return true, action.id and "stock_component_dispatched" or "stock_dialogue_advanced"
  end
  return false, "unsupported_action"
end

local function stopStockWalk(move)
  if not move.stockWalkRunning then return end
  move.stockWalkRunning = nil
  local source, g = move.scope, move.scope.g
  local actor = move.lease and move.lease.actor or source.hero
  if g.CurrentRun == source.run and g.SessionMapState == source.load.mapState
    and g.SessionState.MapLoads == source.world.generation and g.Halt
    and (not move.lease or source.game:BindHero(move.lease.seat) == actor.ObjectId) then
    g.Halt({ Id = actor.ObjectId })
  end
end

local function finish(state, request, status, reason)
  request.row.state, request.row.reason = status, reason
  local move = request.move
  if move then
    stopStockWalk(move)
    request.row.pressed = move.pressed ~= nil or move.attackSamples ~= nil
    request.row.retryable = move.action.kind == "exit" and status == "failed" and reason == "stock_target_unreachable"
      and not move.lease and not move.action.fields.doorNavigation and not move.pressed and not move.exitObserved
    if request.row.retryable and move.action.fields.purpose == "guardianExit" then
      request.row.endActorX, request.row.endActorY = move.scope.game:location(move.scope.hero.ObjectId)
    end
    if request.row.retryable then state.retryToken = request.row.token end
  end
  state.pending = nil
end

local function cancelOptionalMove(state, request, ctx, reason)
  local neutral, detail = submitSample(ctx, 0, 0)
  if not neutral then return finish(state, request, "failed", detail or "stock_neutral_unconfirmed") end
  request.row.optional, request.row.dispatched, request.row.neutralized = true, false, true
  if reason == "stock_target_unreachable" then
    local action = request.move.action
    local fields = action.fields
    if fields.gardenNavigationRevision then
      local resource, count = gardenCrop(ctx.g, action.subject, action.id)
      if resource == fields.resource and count == fields.grantAmount and action.subject.TimesUsed == fields.plotSerial
        and action.subject.SeedName == fields.seed and not request.move.interactionObserved then
        local row = request.row
        row.quotedId, row.quotedGeneration, row.quotedHandler = action.id, row.generation, fields.handler
        row.resource, row.seed, row.plotSerial = resource, fields.seed, fields.plotSerial
        row.gardenNavigationRevision = fields.gardenNavigationRevision
        state.gardenApproachExhausted[gardenApproachKey(action)] = true
      end
    else
      local key = table.concat({ action.kind, action.key, action.id, fields.seat or 0 }, "/")
      if state.approachExhausted then state.approachExhausted[key] = true end
    end
    return finish(state, request, "failed", reason)
  end
  return finish(state, request, "rejected", reason)
end

local function pumpStockExit(state, request, ctx)
  local move = request.move
  local before, current = move.scope.world.generation, ctx.world.generation
  local exit = move.exitObserved
  request.row.autoActivate = exit.auto or false
  local guardianExit = move.action.fields.purpose == "guardianExit"
  request.row.departureObserved = not guardianExit or exit.guardianDestination ~= nil
  local anomaly = state.anomalyExit
  if anomaly and anomaly.row ~= request.row then anomaly = nil end
  if not sameMembers(move.scope, ctx) or not exit.route and ctx.run and ctx.run ~= move.scope.run
    or type(current) == "number" and (current < before or current > before + 1) then
    return finish(state, request, "failed", "stock_exit_transition_scope_changed")
  end
  if current == before then
    if ctx.load == move.scope.load and not move.released then submitSample(ctx, 0, 0) end
    if anomaly and sameAnomalyOrigin(anomaly.scope, ctx) and anomaly.presentationObserved
      and anomalyDialogue(state, ctx) then return end
  elseif ctx.load and current == before + 1 then
    local reason
    if exit.route then
      local destination = ctx.load.name
      local opening = exit.route == "surface" and destination == "N_Opening01"
        or exit.route == "underworld" and destination:match("^F_Opening0[123]$") ~= nil
        or exit.route == "dream" and ctx.room.Starting == true
      if ctx.run == move.scope.run or ctx.run == nil or ctx.world.hub or ctx.world.biome ~= exit.biome
        or not opening or ctx.world.dream ~= (exit.route == "dream") or ctx.world.roomDepth ~= 1
        or tonumber(ctx.world.night) ~= (tonumber(move.scope.world.night) or 0) + 1 then
        return finish(state, request, "failed", "stock_departure_wrong_run_or_route")
      end
      reason = "stock_departure_observed"
    else
      if not exit.destination or ctx.load.name ~= exit.destination
        or (guardianExit or move.action.fields.survivorExitRetryFor or move.action.fields.doorNavigation)
          and ctx.world.night ~= move.scope.world.night then
        return finish(state, request, "failed", "stock_exit_transition_wrong_destination")
      end
      if guardianExit then
        if ctx.room ~= exit.guardianDestination or ctx.hero ~= move.scope.hero then
          return finish(state, request, "failed", "stock_exit_transition_unconfirmed")
        end
        request.row.arrivedInstance = ctx.world.instance
      end
      if anomaly then
        if not anomaly.arrived then
          return finish(state, request, "failed", "stock_exit_transition_unconfirmed")
        end
        request.row.presentation, request.row.loadObserved = anomalyPresentationName, true
        request.row.arrivedInstance = ctx.world.instance
      end
      reason = exit.auto and "stock_auto_transition_observed" or "stock_exit_arrival_observed"
    end
    request.row.destination = ctx.load.name
    request.row.arrivedGeneration = current
    request.row.arrivedNight = ctx.world.night
    return finish(state, request, "completed", reason)
  end
  move.autoWaits = (move.autoWaits or 0) + 1
  if move.autoWaits > 900 then return finish(state, request, "failed", "stock_exit_transition_unconfirmed") end
end

local function pointDistance(x, y, tx, ty)
  return math.sqrt((tx - x)^2 + (ty - y)^2)
end

local directions = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}

local function diagnoseReach(ctx, request, x, y, actor, actingSeat)
  local g, game, row = ctx.g, ctx.game, request.row
  local nearest
  if game.BindHero then
    for seat = 1, 4 do
      local id = seat ~= actingSeat and game:BindHero(seat)
      local px, py
      if id then px, py = game:location(id) end
      if px and py then
        local distance = pointDistance(x, y, px, py)
        if not nearest or distance < nearest then
          nearest = distance
          row.nearSeat, row.nearActor, row.nearDistance = seat, id, math.floor(distance)
          row.nearOffsetX, row.nearOffsetY = math.floor(px - x), math.floor(py - y)
        end
      end
    end
  end
  if g.IsLocationBlocked then
    local blocked = {}
    for i, step in ipairs(directions) do
      if g.IsLocationBlocked({ Id = actor.ObjectId, OffsetX = step[1] * 55,
        OffsetY = step[2] * 55, CheckUnits = true }) then blocked[#blocked + 1] = i end
    end
    row.blockedNeighbors = #blocked > 0 and table.concat(blocked, "/") or "none"
  end
  local host = game.hostInput
  if actingSeat == game.hostSeat and host and host.native and host.native.h2t_active_audit then
    local audit = host.native.h2t_active_audit()
    if audit and audit.complete then
      row.appliedSeq, row.appliedAxisX, row.appliedAxisY = audit.sequence, audit.axisX, audit.axisY
    end
  end
  return nearest
end

local function walkPath(ctx, actor, x, y, tx, ty, radius, avoided)
  local blocked = ctx.g.IsLocationBlocked
  if not blocked then return end
  local spacing = 70
  local function excluded(px, py)
    for _, point in ipairs(avoided or {}) do
      if pointDistance(px, py, point.x, point.y) < 48 then return true end
    end
  end
  local function passable(px, py)
    return blocked({ Id = actor.ObjectId, OffsetX = px - x, OffsetY = py - y, CheckUnits = false }) == false
  end
  local function heuristic(px, py)
    return math.max(0, pointDistance(px, py, tx, ty) - radius)
  end
  local first = { i = 0, j = 0, x = x, y = y, cost = 0, score = heuristic(x, y) }
  local open, best, cells = {first}, {["0/0"] = first}, {}
  for _ = 1, 520 do
    if #open == 0 then return end
    local index = 1
    for i = 2, #open do if open[i].score < open[index].score then index = i end end
    local node = open[index]
    open[index] = open[#open]
    open[#open] = nil
    if not node.visited then
      node.visited = true
      if node.parent and pointDistance(node.x, node.y, tx, ty) <= radius then
        local path = {}
        while node.parent do
          path[#path + 1] = node
          node = node.parent
        end
        return path
      end
      for _, step in ipairs(directions) do
        local i, j = node.i + step[1], node.j + step[2]
        local key = i .. "/" .. j
        local px, py = x + i * spacing, y + j * spacing
        local cost = node.cost + ((step[1] == 0 or step[2] == 0) and spacing or spacing * 1.414)
        if not best[key] or cost < best[key].cost then
          if cells[key] == nil then cells[key] = not excluded(px, py) and passable(px, py) end
          if cells[key] and passable((node.x + px) * 0.5, (node.y + py) * 0.5) then
            local nextNode = { i = i, j = j, x = px, y = py, cost = cost, parent = node,
              score = cost + heuristic(px, py) * 1.6 }
            best[key] = nextNode
            open[#open + 1] = nextNode
          end
        end
      end
    end
  end
end

local function startStockWalk(ctx, move, request, range)
  local actor = move.lease and move.lease.actor or ctx.hero
  local goal = move.gardenGoal
  local action = move.action
  move.walkPrepared, move.stockWalkRunning = nil, move.step
  local accepted = ctx.g.Move({ Id = actor.ObjectId, DestinationId = action.id,
    OffsetX = (action.fields.offsetX or 0) + (goal and goal.dx or 0),
    OffsetY = (action.fields.stockOffsetY or action.fields.offsetY or 0) + (goal and goal.dy or 0),
    SuccessDistance = goal and 30 or math.max(24, math.min(110, (tonumber(range) or 160) * 0.5)),
    AvoidUnits = true, OnFailGoToNearestToGoal = true })
  request.row.navigation = "stock_walk"
  return accepted
end

local function campaignTeleport(ctx)
  local scope = isolated(ctx.game, ctx.g)
  return (scope == "campaign" or scope == "cauldron" or guardianSettled(ctx)) and type(ctx.g.Teleport) == "function"
    and type(ctx.g.IsLocationBlocked) == "function"
end

local function teleportToUse(ctx, move, request, actor, seat, x, y, tx, ty, range)
  local g, game, action, row = ctx.g, ctx.game, move.action, request.row
  local actorId, id = actor.ObjectId, action.id
  if not samePresentationRoom(move.scope, ctx) or ctx.hero ~= move.scope.hero or not ctx.world.inputAllowed
    or ctx.world.handlingDeath or ctx.screen or g.PlayingTextLines
    or type(actor.Health) ~= "number" or not (actor.Health > 0 and actor.Health < math.huge)
    or not game.BindHero or game:BindHero(seat) ~= actorId or g.IdExists({ Id = actorId }) ~= true
    or g.IdExists({ Id = id }) ~= true then return false, "action_scope_changed" end
  if seat == game.hostSeat then
    if actor ~= ctx.hero or not game:PrimaryAlive(ctx.room, actor) then return false, "action_scope_changed" end
  elseif actor.IsDead or game:BoundGuestUnit(seat) ~= actor or g.IsAlive({ Id = actorId }) ~= true then
    return false, "action_scope_changed"
  end
  if move.teleportStep and move.step - move.teleportStep < 8 then return true end
  local anchorX, anchorY = ctx.game:location(id)
  if not anchorX or not anchorY then return false, "stock_location_unavailable" end
  if move.guardianPlacement then
    local previous = move.guardianPlacement
    if previous.returnStep then
      if pointDistance(x, y, previous.x, previous.y) <= 8 then
        row.placementReturned = true
        return false, "stock_target_unreachable"
      end
      if move.step - previous.returnStep < 12 then return true end
      return false, "stock_teleport_return_unconfirmed"
    end
    if move.step - previous.step < 45 then return true end
    -- An isolated test may probe the authored interaction point once. If the
    -- game does not attach this door as the use target, put its player back.
    if g.Teleport({ Id = actorId, DestinationId = id, OffsetX = previous.x - anchorX,
        OffsetY = previous.y - anchorY, OnlyIfDestinationExits = true }) == false then
      return false, "stock_teleport_return_refused"
    end
    previous.returnStep, row.placementReturnRequested = move.step, true
    return true
  end
  local radius = math.max(12, math.min(65, (tonumber(range) or 180) * 0.4))
  local heading = move.teleportHeading
  if not heading then
    local dx, dy = x - tx, y - ty
    local length = pointDistance(x, y, tx, ty)
    heading = length > 1 and { dx / length, dy / length } or { 0, 1 }
    move.teleportHeading = heading
  end
  local positions = { heading, directions[1], directions[2], directions[3], directions[4],
    directions[5], directions[6], directions[7], directions[8], { 0, 0 } }
  local radii = { radius }
  if (action.fields.handler == "AttemptUseDoor" or action.kind == "interact") and tonumber(range) and tonumber(range) > 2 * radius then
    -- Wide solid furniture and doors can occupy every point near their interaction center.
    radii[2], radii[3] = range * 0.7, range * 0.92
  end
  for index = (move.teleportPoint or 0) + 1, #positions * #radii do
    move.teleportPoint = index
    local direction = positions[(index - 1) % #positions + 1]
    local ring = radii[math.floor((index - 1) / #positions) + 1]
    local scale = ring / math.max(1, pointDistance(0, 0, direction[1], direction[2]))
    local px, py = tx + scale * direction[1], ty + scale * direction[2]
    if pointDistance(x, y, px, py) > 8 and g.IsLocationBlocked({ Id = actorId, OffsetX = px - x,
        OffsetY = py - y, CheckUnits = true }) == false then
      stopStockWalk(move)
      move.walkPrepared, move.teleportStep = nil, move.step
      local neutral, reason = submitSample(ctx, 0, 0, nil, seat)
      if not neutral then return false, reason end
      if g.Teleport({ Id = actorId, DestinationId = id, OffsetX = px - anchorX,
          OffsetY = py - anchorY, OnlyIfDestinationExits = true }) == false then
        return false, "stock_teleport_refused"
      end
      row.approachMethod, row.teleportActor = "stock_teleport", actorId
      row.teleportX, row.teleportY = math.floor(px), math.floor(py)
      return true
    end
  end
  if action.fields.purpose == "guardianExit" and guardianSettled(ctx)
    and type(g.GetInteractDataValue) == "function" and type(range) == "number" and range > 0
    and useable(g, id) then
    local px, py = tx + range * 0.7 * heading[1], ty + range * 0.7 * heading[2]
    local neutral, reason = submitSample(ctx, 0, 0, nil, seat)
    if not neutral then return false, reason end
    if g.Teleport({ Id = actorId, DestinationId = id, OffsetX = px - anchorX,
        OffsetY = py - anchorY, OnlyIfDestinationExits = true }) == false then
      return false, "stock_teleport_refused"
    end
    move.guardianPlacement = { x = x, y = y, step = move.step }
    row.approachMethod, row.teleportActor = "stock_guardian_interact_point", actorId
    row.teleportX, row.teleportY = math.floor(px), math.floor(py)
    return true
  end
  return false, "stock_target_unreachable"
end

local function steerToUse(ctx, move, request, x, y, tx, ty, range)
  local actor = move.chaosUseActor or move.lease and move.lease.actor or ctx.hero
  local seat = move.chaosUseActor and move.action.fields.useSeat or move.lease and move.lease.seat or ctx.game.hostSeat
  if campaignTeleport(ctx) then
    return teleportToUse(ctx, move, request, actor, seat, x, y, tx, ty, range)
  end
  local goal = move.gardenGoal
  if move.walkPrepared then
    startStockWalk(ctx, move, request, range)
    return true
  elseif move.stockWalkRunning then
    if move.step - move.stockWalkRunning < 150 then return true end
    stopStockWalk(move)
    move.path, move.lastMotion = nil, move.step
  end
  if not move.lastX or pointDistance(x, y, move.lastX, move.lastY) >= 18 then
    move.lastX, move.lastY, move.lastMotion = x, y, move.step
  end
  local path = move.path
  if path and #path > 0 and pointDistance(x, y, path[#path].x, path[#path].y) <= 32 then
    path[#path] = nil
    if #path == 0 then
      move.avoided = move.avoided or {}
      move.avoided[#move.avoided + 1] = { x = x, y = y }
    end
  end
  local waypoint = path and path[#path]
  local waypointDistance = waypoint and pointDistance(x, y, waypoint.x, waypoint.y)
  if waypoint and (move.waypoint ~= waypoint or not move.waypointDistance or move.waypointDistance - waypointDistance >= 12) then
    move.waypoint, move.waypointDistance, move.waypointProgress = waypoint, waypointDistance, move.step
  end
  local stuck = move.step - move.lastMotion >= 24 or waypoint and move.step - move.waypointProgress >= 32
  local near = pointDistance(x, y, tx, ty) <= 32
  if (stuck or near or path and #path == 0) and move.step >= (move.replanAt or 0) then
    move.replanAt = move.step + 42
    move.lastMotion = move.step
    local nearest = diagnoseReach(ctx, request, x, y, actor, seat)
    move.replans = (move.replans or 0) + 1
    if stuck and not move.lease and actor == ctx.hero and not move.stockWalkAttempted and ctx.g.Move and ctx.g.Halt
      and (move.replans >= 3 or nearest and nearest < 65) then
      move.stockWalkAttempted, move.walkPrepared = true, true
      request.row.requestedAxisX, request.row.requestedAxisY = 0, 0
      return submitSample(ctx, 0, 0)
    end
    local radius = goal and 36 or math.min(210, math.max(120, (tonumber(range) or 160) * 0.75))
    if stuck and waypoint or near then
      move.avoided = move.avoided or {}
      move.avoided[#move.avoided + 1] = waypoint or { x = x, y = y }
    end
    move.path = walkPath(ctx, actor, x, y, tx, ty, radius, move.avoided)
    path = move.path
  end
  request.row.avoidedWaypoints = #(move.avoided or {})
  if path and #path > 0 then
    tx, ty = path[#path].x, path[#path].y
    request.row.navigation = "stock_collision_grid"
    request.row.waypointX, request.row.waypointY = math.floor(tx), math.floor(ty)
  else
    request.row.navigation = "direct"
    request.row.waypointX, request.row.waypointY = nil, nil
  end
  local length = pointDistance(x, y, tx, ty)
  if length < 1 then return false, "stock_target_unreachable" end
  request.row.requestedAxisX, request.row.requestedAxisY = (tx - x) / length, (ty - y) / length
  return submitSample(ctx, request.row.requestedAxisX, request.row.requestedAxisY, nil, seat)
end

local gardenDirections = {{1, 0}, {0.72, 0.72}, {0.72, -0.72}, {0.55, 0}}

local function gardenApproachPoint(ctx, move, request, x, y, tx, ty)
  local g, game = ctx.g, ctx.game
  local focused = ctx.load.mapState.ActiveUseTarget
  local id = focused and focused.ObjectId
  local plots = g.GameState.GardenPlots
  if id and focused ~= move.action.subject and plots and plots[id] == focused
    and pointDistance(x, y, tx, ty) <= 260 then
    local nx, ny = game:location(id)
    local distance = nx and ny and pointDistance(nx, ny, tx, ty)
    if distance and distance > 1 then
      local goal = move.gardenGoal
      if not goal or goal.other ~= id or pointDistance(x, y, tx + goal.dx, ty + goal.dy) <= 18 then
        stopStockWalk(move)
        move.path, move.replanAt, move.walkPrepared, move.stockWalkAttempted = nil, nil, nil, nil
        local start = goal and goal.other == id and goal.index or 0
        move.gardenGoal = nil
        local ux, uy = (tx - nx) / distance, (ty - ny) / distance
        for offset = 0, #gardenDirections - 1 do
          local index = (start + offset) % #gardenDirections + 1
          local direction = gardenDirections[index]
          local dx, dy = (ux * direction[1] - uy * direction[2]) * 82, (uy * direction[1] + ux * direction[2]) * 82
          if not g.IsLocationBlocked or g.IsLocationBlocked({ Id = ctx.hero.ObjectId,
              OffsetX = tx + dx - x, OffsetY = ty + dy - y, CheckUnits = false }) == false then
            move.gardenGoal = { other = id, index = index, dx = dx, dy = dy }
            break
          end
        end
      end
    end
  end
  local goal = move.gardenGoal
  if goal then
    request.row.competingPlot, request.row.gardenGoalX, request.row.gardenGoalY =
      goal.other, math.floor(tx + goal.dx), math.floor(ty + goal.dy)
    return tx + goal.dx, ty + goal.dy
  end
  return tx, ty
end

local function approachRequiredNPC(ctx, move, request, x, y, tx, ty)
  local g, actor = ctx.g, ctx.hero.ObjectId
  if not g.Move or not g.Halt or not g.IsLocationBlocked then
    return steerToUse(ctx, move, request, x, y, tx, ty, move.action.fields.range)
  end
  if not move.npcPoints then
    local points = {}
    for _, radius in ipairs({ 190, 285, 365 }) do
      for _, offset in ipairs(directions) do
        local length = pointDistance(0, 0, offset[1], offset[2])
        local dx, dy = radius * offset[1] / length, radius * offset[2] / length
        local px, py = tx + dx, ty + dy
        if g.IsLocationBlocked({ Id = actor, OffsetX = px - x, OffsetY = py - y, CheckUnits = true }) == false then
          points[#points + 1] = { x = px, y = py, dx = dx, dy = dy,
            score = pointDistance(x, y, px, py) + radius }
        end
      end
    end
    table.sort(points, function(a, b) return a.score < b.score end)
    move.npcPoints, move.npcPointIndex = points, 0
  end
  local point = move.npcPoints[move.npcPointIndex]
  if move.npcWalkPrepared then
    move.npcWalkPrepared, move.stockWalkRunning = nil, move.step
    move.npcStart, move.npcProgress = move.step, move.step
    local accepted = g.Move({ Id = actor, DestinationId = move.action.id,
      OffsetX = point.dx + (move.action.fields.offsetX or 0),
      OffsetY = point.dy + (move.action.fields.offsetY or 0), SuccessDistance = 24, AvoidUnits = true })
    if accepted == false then move.npcProgress = move.step - 60 end
    request.row.navigation = "stock_npc_offset_walk"
    request.row.waypointX, request.row.waypointY = math.floor(point.x), math.floor(point.y)
    return true
  end
  if point then
    local distance = pointDistance(x, y, point.x, point.y)
    if distance < move.npcDistance - 12 then
      move.npcDistance, move.npcProgress = distance, move.step
    end
    if distance > 28 and move.step - move.npcProgress < 60 and move.step - move.npcStart < 150 then return true end
    stopStockWalk(move)
  end
  point = move.npcPoints[move.npcPointIndex + 1]
  if not point then return false, "stock_target_unreachable" end
  local neutral, reason = submitSample(ctx, 0, 0)
  if not neutral then return false, reason end
  move.npcPointIndex = move.npcPointIndex + 1
  move.npcDistance, move.npcWalkPrepared = pointDistance(x, y, point.x, point.y), true
  return true
end

local function movement(ctx, move, x, y, tx, ty, buttons, seat)
  local dx, dy = tx - x, ty - y
  local length = math.sqrt(dx * dx + dy * dy)
  if length < 1 then return false, "stock_target_has_no_use_focus" end
  local prior = move.lastDistance
  if not prior or prior - length >= 10 then
    move.lastDistance, move.lastProgress = length, move.step
  end
  local stalled = move.step - move.lastProgress
  -- Briefly steer around a blocking obstacle before reapproaching.
  local detour = stalled >= 96 and -0.8 or stalled >= 48 and 0.8 or 0
  local magnitude = math.sqrt(1 + detour * detour) * length
  return submitSample(ctx, (dx - dy * detour) / magnitude, (dy + dx * detour) / magnitude, buttons, seat)
end

local function pumpChronosHit(state, request, ctx)
  local move, row, g = request.move, request.row, ctx.g
  local action, start = move.action, move.scope
  local npc, id, actor = action.subject, row.sourceId, row.actorId
  if not samePresentationRoom(start, ctx) or ctx.hero ~= start.hero or ctx.encounter ~= start.encounter
    or not allConnected(ctx.game) or ctx.world.handlingDeath or ctx.world.heroDead
    or not postBossChronos(ctx, npc, id) then
    return finish(state, request, "failed", "stock_chronos_hit_scope_changed")
  end
  if move.hitWeapon then
    row.hitObserved, row.handlerObserved, row.sourceWeapon = true, chronosOnHit, move.hitWeapon
    row.sourceWeaponBase, row.linkedWeapon = row.weapon, move.hitWeapon ~= row.weapon
    row.distance = row.attackDistance
    if not move.released then move.released = submitSample(ctx, 0, 0) == true end
    local speaker, title = storyDialogue(ctx)
    local dialogue = state.dialogue
    if speaker == npc and title == chronosFollowUp and g.ActiveScreens and g.ActiveScreens.Dialog == ctx.screen
      and dialogue and dialogue.screen == ctx.screen and dialogue.source == npc then
      row.dialogue, row.screen, row.waiter = title, "Dialog", "NarrativeLineNextInput"
      state.chronosReveal.dialogueObserved = true
      return finish(state, request, "completed", "stock_chronos_follow_up_observed")
    end
    move.hitWait = (move.hitWait or 0) + 1
    if move.hitWait > 900 then return finish(state, request, "failed", "stock_chronos_follow_up_unconfirmed") end
    return
  end
  local live = state.byToken[action.token]
  if not live or live.subject ~= npc or not ctx.world.inputAllowed or not anomalyActor(ctx) then
    if ctx.world.inputAllowed then submitSample(ctx, 0, 0) end
    return finish(state, request, "failed", "stock_chronos_hit_target_unavailable")
  end
  move.step = move.step + 1
  row.step = move.step
  if move.step > 780 or move.start and g._worldTime and g._worldTime - move.start > 20 then
    submitSample(ctx, 0, 0)
    return finish(state, request, "failed", "stock_chronos_hit_unconfirmed")
  end
  local distance = g.GetDistance({ Id = actor, DestinationId = id })
  if type(distance) == "number" then row.distance = math.floor(distance) end
  local sincePulse = move.pulseStarted and move.step - move.pulseStarted
  if sincePulse and sincePulse >= 2 and sincePulse < 42 then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_input_refused") end
    return
  end
  local range = row.attackRange
  if row.stockWeaponRange and sincePulse and sincePulse >= 42 then range = 260 end
  local accepted, reason
  if type(distance) == "number" and distance >= 0 and distance <= range then
    move.walkPrepared = nil
    stopStockWalk(move)
    local pulse = move.step % 12
    local attacking = move.attackReady and (pulse == 2 or pulse == 3)
    if attacking then
      local angle = g.GetAngleBetween({ Id = actor, DestinationId = id })
      if type(angle) ~= "number" then
        submitSample(ctx, 0, 0)
        return finish(state, request, "failed", "stock_chronos_hit_aim_unavailable")
      end
      g.SetGoalAngle({ Id = actor, Angle = angle, CompleteAngle = true })
    end
    move.attackSubmitting = attacking
    accepted, reason = submitSample(ctx, 0, 0, attacking and Actions.bit("Attack1") or 0)
    move.attackSubmitting = nil
    if accepted and attacking then
      move.attackSamples = (move.attackSamples or 0) + 1
      row.attacked, row.attackSamples = true, move.attackSamples
      if pulse == 2 or not move.pulseStarted then move.pulseStarted = move.step end
      row.attackDistance = math.floor(distance)
      if move.attackSamples == 1 then
        state.chronosReveal = { scope = start, source = npc, request = row.request, weapon = row.weapon,
          retryFor = row.chronosHitRetryFor }
      end
    elseif accepted then
      move.attackReady = true
    end
  else
    move.attackReady = nil
    local x, y = ctx.game:location(actor)
    local tx, ty = ctx.game:location(id)
    if not x or not y or not tx or not ty then
      submitSample(ctx, 0, 0)
      return finish(state, request, "failed", "stock_location_unavailable")
    end
    accepted, reason = steerToUse(ctx, move, request, x, y, tx, ty, range)
  end
  if not accepted then return finish(state, request, "failed", reason or "stock_input_refused") end
end

local function pumpCocoon(state, request, ctx)
  local move, row, g = request.move, request.row, ctx.g
  local action, start = move.action, move.scope
  local id, object, actorId = action.id, action.subject, action.fields.actorId
  local seat = action.fields.actorSeat
  if not samePresentationRoom(start, ctx) or ctx.hero ~= start.hero or ctx.encounter ~= start.encounter
    or ctx.world.handlingDeath or ctx.world.heroDead
    or not g.MapState or g.MapState.ActiveObstacles ~= move.obstacles then
    return finish(state, request, "rejected", "stock_cocoon_scope_changed")
  end
  local actor = cocoonStriker(ctx, seat)
  if actor ~= move.actor or not actor or actor.ObjectId ~= actorId then
    return finish(state, request, "rejected", "stock_cocoon_actor_changed")
  end
  if move.attackSamples and object.IsDead and object.HealthTicks <= 0
    and move.obstacles[id] == nil and stockCocoonDestroyed(ctx.room, id) then
    submitSample(ctx, 0, 0, nil, seat)
    if move.foreignCocoonHit and not move.cocoonWeapon then
      return finish(state, request, "rejected", "stock_cocoon_other_attacker")
    end
    row.targetId, row.targetName, row.actorId, row.actorSeat = id, object.Name, actorId, seat
    row.sourceWeapon, row.attackSamples = move.cocoonWeapon, move.attackSamples
    row.ticksBefore, row.ticksAfter = move.ticksBefore, object.HealthTicks
    return finish(state, request, "completed", move.cocoonWeapon and "stock_cocoon_broken" or "stock_cocoon_break_observed")
  end
  move.step = move.step + 1
  if move.step > 780 or move.start and g._worldTime and g._worldTime - move.start > 19 then
    submitSample(ctx, 0, 0, nil, seat)
    return finish(state, request, "failed", "stock_cocoon_break_unconfirmed")
  end
  if move.attackSamples and move.obstacles[id] == object and (object.HealthTicks <= 0 or object.IsDead) then
    -- The retail death path can yield in the room reward before unregistering the obstacle.
    submitSample(ctx, 0, 0, nil, seat)
    return
  end
  local live = state.byToken[action.token]
  if not live or live.subject ~= object or not ctx.world.inputAllowed then
    submitSample(ctx, 0, 0, nil, seat)
    return finish(state, request, "rejected", "stock_cocoon_target_unavailable")
  end
  local distance = g.GetDistance({ Id = actorId, DestinationId = id })
  local accepted, reason
  local range = (move.attackSamples or 0) < 8 and 140 or 95
  if type(distance) == "number" and distance <= range then
    local pulse = move.step % 12
    local attacking = (pulse == 2 or pulse == 3) and move.attackReady
    if attacking then
      local angle = g.GetAngleBetween({ Id = actorId, DestinationId = id })
      if type(angle) ~= "number" then
        submitSample(ctx, 0, 0, nil, seat)
        return finish(state, request, "failed", "stock_cocoon_aim_unavailable")
      end
      g.SetGoalAngle({ Id = actorId, Angle = angle, CompleteAngle = true })
    end
    accepted, reason = submitSample(ctx, 0, 0, attacking and Actions.bit("Attack1") or 0, seat)
    if accepted and attacking then move.attackSamples = (move.attackSamples or 0) + 1 end
    if accepted and not attacking then move.attackReady = true end
  else
    move.attackReady = nil
    local x, y = ctx.game:location(actorId)
    local tx, ty = ctx.game:location(id)
    if not x or not tx then
      submitSample(ctx, 0, 0, nil, seat)
      return finish(state, request, "failed", "stock_location_unavailable")
    end
    accepted, reason = movement(ctx, move, x, y, tx, ty, 0, seat)
  end
  if not accepted then return finish(state, request, "failed", reason or "stock_input_refused") end
end

local function sameDirectCocoonRoom(direct, ctx)
  return samePresentationRoom(direct.scope, ctx) and direct.scope.hero == ctx.hero
    and direct.scope.encounter == ctx.encounter and not ctx.world.handlingDeath and not ctx.world.heroDead
    and ctx.g.MapState == direct.map and direct.map.ActiveObstacles == direct.obstacles
end

local function dispatchDirectCocoon(request, source)
  local direct, row, g = request.directCocoon, request.row, source.g
  local action = direct.action
  local object, id = action.subject, action.id
  local current = worldFor(source.game, g)
  local biome = sameDirectCocoonRoom(direct, current) and arachneRoom(current)
  if not biome or not current.world.inputAllowed or current.screen or g.PlayingTextLines or not arachneWaiting(current) then
    return "stock_direct_cocoon_scope_changed"
  end
  local actor = cocoonStriker(current, row.actorSeat)
  if not actor or actor ~= direct.actor or actor.ObjectId ~= row.actorId then
    return "stock_direct_cocoon_actor_changed"
  end
  local registered
  for _, registeredId in ipairs(current.room.CoocoonIds) do
    if registeredId == id then
      registered = true
      break
    end
  end
  if not registered or direct.obstacles[id] ~= object or object.Name ~= row.sourceName
    or not liveCocoon(current, object, id, biome) or not cocoonBreakable(object) then
    return "stock_direct_cocoon_target_unavailable"
  end
  if submitSample(current, 0, 0, nil, row.actorSeat) ~= true then return "stock_direct_cocoon_neutral_refused" end
  row.neutralized, row.dispatched, row.workerStarted, row.workerInFlight = true, true, 1, 1
  -- Retail Kill owns the obstacle's contents and removal, including the
  -- optional stock reward callback and enemy spawn. No weapon was fired.
  g.Kill(object, { AttackerTable = actor, AttackerId = row.actorId })
  row.workerReturned = 1
end

local function pumpDirectCocoon(state, request, ctx)
  local direct, row = request.directCocoon, request.row
  if not direct.scheduled then
    direct.scheduled = true
    ctx.g.thread(function()
      local ok, reason = pcall(dispatchDirectCocoon, request, direct.scope)
      direct.reason = reason
      if not ok then direct.reason = "stock_direct_cocoon_worker_error" end
      row.workerPending, row.workerInFlight, row.workerSettled = 0, 0, true
    end)
    return
  end
  if not row.workerSettled then return end
  if direct.reason then
    return finish(state, request, row.dispatched and "failed" or "rejected", direct.reason)
  end
  local action = direct.action
  if sameDirectCocoonRoom(direct, ctx) and action.subject.IsDead
    and direct.obstacles[action.id] == nil and stockCocoonDestroyed(ctx.room, action.id) then
    return finish(state, request, "completed", "stock_cocoon_direct_broken")
  end
  return finish(state, request, "failed", "stock_direct_cocoon_break_unconfirmed")
end

local function pumpCombatMove(state, request, ctx)
  local move, g = request.move, ctx.g
  local action = move.action
  local striker = action.fields.mode == "strike"
  local object = action.subject
  if striker and (object.IsDead or not g.IdExists({ Id = action.id })) then
    submitSample(ctx, 0, 0)
    return finish(state, request, "completed", "stock_objective_destroyed")
  end
  local distance = g.GetDistance({ Id = ctx.hero.ObjectId, DestinationId = action.id })
  if not striker and (ctx.world.usedBlockDeath or type(distance) == "number" and distance <= 110) then
    submitSample(ctx, 0, 0)
    return finish(state, request, "completed", ctx.world.usedBlockDeath and "stock_block_death" or "stock_enemy_in_reach")
  end
  local live = state.byToken[action.token]
  if not live or live.subject ~= object then
    submitSample(ctx, 0, 0)
    return finish(state, request, "rejected", "stock_combat_target_unavailable")
  end
  local x, y = ctx.game:location(ctx.hero.ObjectId)
  local tx, ty = ctx.game:location(action.id)
  if not x or not tx then return finish(state, request, "failed", "stock_location_unavailable") end
  local mask = striker and type(distance) == "number" and distance < 230
    and move.step % 16 < 4 and Actions.bit("Attack1") or 0
  local accepted, reason = movement(ctx, move, x, y, tx, ty, mask)
  if not accepted then return finish(state, request, "failed", reason or "stock_input_refused") end
end

local function pumpLootPresentation(state, request, ctx)
  local move, world = request.move, ctx.world
  local action, start = move.action, move.scope
  local object = action.subject
  local freeBoon = action.fields.godLoot or action.fields.trialLoot
  if start.load ~= ctx.load or start.run ~= ctx.run or start.hero ~= ctx.hero
    or start.world.generation ~= world.generation or world.handlingDeath or ctx.room.Leaving
    or freeBoon and (not samePresentationRoom(start, ctx) or start.encounter ~= ctx.encounter) then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if not move.released then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local row = request.row
  if freeBoon and move.boonUseObserved then
    row.sourceId, row.sourceName, row.handlerObserved = action.id, action.key, "UseLoot"
    row.moneyBefore = move.boonMoneyBefore
  end
  if world.pickupWaiter and world.pickupId == action.id and world.pickupName == action.key
    and ctx.g.CurrentLootData == object
    and (not freeBoon or move.boonUseObserved and not object.Purchased and not object.BoughtFromShop) then
    row.sourceId, row.sourceName = action.id, action.key
    if freeBoon then
      row.screen, row.waiter, row.boonOpened = world.screen, world.pickupWaiter, true
      row.moneyAfter = ctx.g.GetResourceAmount and ctx.g.GetResourceAmount("Money")
    end
    return finish(state, request, "completed", "stock_presentation_observed")
  end
  -- OnUsed can record the use before the pickup starts. The native dialogue
  -- and choice menu open their screens before arming their input waiters.
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > 600 then
    return finish(state, request, "failed", "stock_pickup_source_unconfirmed")
  end
end

local function pumpFlashbackInspect(state, request, ctx)
  local move, row = request.move, request.row
  local action, start = move.action, move.scope
  if not samePresentationRoom(start, ctx) or start.hero ~= ctx.hero or ctx.world.flashback ~= true
    or start.world.primaryActor ~= ctx.world.primaryActor or ctx.world.handlingDeath then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if not move.released then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local source, name = storyDialogue(ctx)
  if move.interactionObserved == "UseInspectPoint" and source == action.subject and name == action.key then
    row.sourceId, row.sourceName = action.id, action.fields.object
    row.handlerObserved, row.dialogue = move.interactionObserved, name
    row.waiter = "NarrativeLineNextInput"
    return finish(state, request, "completed", "stock_flashback_presentation_observed")
  end
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > 400 then return finish(state, request, "failed", "stock_flashback_source_unconfirmed") end
end

local function pumpStoryPresentation(state, request, ctx)
  local move = request.move
  local action, start = move.action, move.scope
  local handler = action.fields.handler
  if not sameActionWorld(start, ctx) or start.hero ~= ctx.hero or ctx.world.handlingDeath or ctx.room.Leaving then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if not move.released then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local source, name = storyDialogue(ctx)
  local palace = handler == "UseDummyLoot"
  local matches = source and (palace and source == action.subject
    and ("+" .. action.fields.palaceTexts .. "+"):find("+" .. name .. "+", 1, true)
    or not palace and name == "TrueEnding02" and familyRescueSource(ctx, action.subject, action.id))
  if matches and move.interactionObserved == handler then
    local row = request.row
    row.sourceId, row.sourceName, row.handlerObserved = action.id, action.fields.object, handler
    row.dialogue, row.waiter = name, "NarrativeLineNextInput"
    row.dialogueSourceId, row.dialogueSourceName = source.ObjectId, source.Name
    return finish(state, request, "completed", palace and "stock_palace_presentation_observed" or "stock_family_rescue_presentation_observed")
  end
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > 600 then
    return finish(state, request, "failed", palace and "stock_palace_presentation_unconfirmed" or "stock_family_rescue_presentation_unconfirmed")
  end
end

local function pumpScyllaPearl(state, request, ctx)
  local move, g = request.move, ctx.g
  local action, start = move.action, move.scope
  if not sameActionWorld(start, ctx) or start.hero ~= ctx.hero or ctx.world.handlingDeath or ctx.room.Leaving then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if not move.released then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local map, id = g.MapState, action.id
  local removed = map and not (map.RoomRequiredObjects and map.RoomRequiredObjects[id])
    and not (map.ActiveObstacles and map.ActiveObstacles[id]) and g.IdExists({ Id = id }) == false
  if move.interactionObserved == "UseScyllaPearl" and type(move.pearlBefore) == "number" and removed
    and (not move.lease or not pendingSurvivorUse(ctx)) then
    local amount = g.GetResourceAmount("MixerGBoss")
    if type(amount) == "number" and amount - move.pearlBefore == action.fields.grantAmount then
      local row = request.row
      row.sourceId, row.sourceName, row.handlerObserved = id, action.fields.object, "UseScyllaPearl"
      row.resource, row.resourceBefore, row.resourceAfter = "MixerGBoss", move.pearlBefore, amount
      row.itemRemoved = true
      return finish(state, request, "completed", "stock_scylla_pearl_observed")
    end
  end
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > (move.lease and 900 or 600) then
    return finish(state, request, "failed", "stock_scylla_pearl_unconfirmed")
  end
end

local function sameSpellRoom(start, ctx, lease)
  if lease then return spellSurvivor(start, ctx, lease) end
  return ctx.load and start.load == ctx.load and start.run == ctx.run and start.hero == ctx.hero
    and start.world.generation == ctx.world.generation and sameMembers(start, ctx)
    and not ctx.world.handlingDeath and not ctx.world.primaryDown and not ctx.room.Leaving
end

local function pumpSpellPickup(state, request, ctx)
  local move, world = request.move, ctx.world
  local action = move.action
  if not sameSpellRoom(move.scope, ctx, move.lease) then return finish(state, request, "rejected", "action_scope_changed") end
  if not move.released then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local waiter = spellDropWaiter(ctx.g, ctx.screen)
  if move.interactionObserved == "OpenSpellScreen" and waiter and ctx.screen.Source == action.subject then
    local row = request.row
    row.sourceId, row.sourceName, row.handlerObserved = action.id, action.fields.object, move.interactionObserved
    row.screen, row.waiter = ctx.screen.Name, waiter
    if row.screen == "Dialog" then row.dialogue = world.dialogue end
    return finish(state, request, "completed", "stock_spell_presentation_observed")
  end
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > 600 then return finish(state, request, "failed", "stock_spell_source_unconfirmed") end
end

local function acquiredSpell(ctx)
  local spell = ctx.hero and ctx.hero.SlottedSpell
  local author = spell and ctx.g.SpellData and ctx.g.SpellData[spell.Name]
  local trait = author and ctx.g.GetHeroTrait and ctx.g.GetHeroTrait(author.TraitName)
  if trait and trait.Name == author.TraitName and spell.TraitName == author.TraitName then return spell end
end

local function pumpSpellSelection(state, request, ctx)
  local selection, g = request.spell, ctx.g
  if not sameSpellRoom(selection.scope, ctx, selection.lease) then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  local spell, fields = acquiredSpell(ctx), selection.fields
  local required = g.MapState and g.MapState.RoomRequiredObjects
  if selection.observed and spell and spell ~= selection.before
    and spell.Name == fields.spellName and spell.TraitName == fields.traitName
    and ctx.screen ~= selection.screen and (not g.ActiveScreens or g.ActiveScreens.SpellScreen ~= selection.screen)
    and required and required[fields.sourceId] == nil and g.IdExists({ Id = fields.sourceId }) == false then
    local row = request.row
    row.screen, row.waiter = selection.screen.Name, fields.event
    row.handlerObserved, row.buttonId = fields.handler, selection.button.Id
    row.sourceId, row.sourceName = fields.sourceId, selection.source.Name
    row.spellName, row.traitName = spell.Name, spell.TraitName
    row.spellOwnerSeat, row.spellOwnerActor = fields.spellOwnerSeat, fields.spellOwnerActor
    row.traitAcquired, row.requiredCleared, row.itemRemoved = true, true, true
    return finish(state, request, "completed", "stock_spell_selected")
  end
  selection.waits = (selection.waits or 0) + 1
  if selection.waits > 600 then return finish(state, request, "failed", "stock_spell_selection_unconfirmed") end
end

local function pumpTradeDecline(state, request, ctx)
  local trade, g = request.trade, ctx.g
  if not samePresentationRoom(trade.scope, ctx) or ctx.hero ~= trade.scope.hero
    or ctx.encounter ~= trade.scope.encounter or ctx.world.handlingDeath then
    return finish(state, request, "failed", "stock_trade_scope_changed")
  end
  local fields = trade.fields
  if trade.returned and trade.screen.Source == trade.source and not trade.source.Accepted
    and trade.source.ItemGiven == trade.itemGiven and trade.screen.KeepOpen == false
    and ctx.screen ~= trade.screen and g.ActiveScreens and g.ActiveScreens.TradeScreen == nil
    and not g.HasWaitUntil(fields.event) and g.IdExists({ Id = trade.button.Id }) == false then
    local list = ctx.hero.TraitDictionary and ctx.hero.TraitDictionary[fields.traitName]
    local retained = list and #list == #trade.traits
    for index, trait in ipairs(trade.traits) do
      if not retained or list[index] ~= trait then
        retained = false
        break
      end
    end
    local row = request.row
    row.screen, row.menuInstance, row.waiter = trade.screen.Name, fields.menuInstance, fields.event
    row.handlerObserved, row.buttonId = fields.handler, trade.button.Id
    row.sourceId, row.sourceName = fields.sourceId, trade.source.Name
    row.traitName, row.traitCountBefore, row.traitCountAfter = fields.traitName, #trade.traits, list and #list or 0
    row.handlerReturned, row.screenClosed, row.traitRetained, row.tradeAccepted = true, true, retained == true, false
    return finish(state, request, retained and "completed" or "failed",
      retained and "stock_trade_declined" or "stock_trade_trait_changed")
  end
  trade.waits = (trade.waits or 0) + 1
  if trade.waits > 600 then return finish(state, request, "failed", "stock_trade_decline_unconfirmed") end
end

local function holdsTrait(list, target)
  for _, trait in pairs(list or {}) do
    if trait == target then return true end
  end
  return false
end

local function pumpTrialChoice(state, request, ctx)
  local selection, g = request.trialChoice, ctx.g
  local fields, row = selection.fields, request.row
  if not samePresentationRoom(selection.scope, ctx) or ctx.hero ~= selection.scope.hero
    or ctx.encounter ~= selection.scope.encounter or ctx.world.handlingDeath
    or ctx.world.primaryActor ~= ctx.hero.ObjectId then
    return finish(state, request, "failed", "stock_chaos_trial_scope_changed")
  end
  if selection.observed then row.handlerObserved = trialChoiceHandler end
  local required = g.MapState and g.MapState.RoomRequiredObjects
  if selection.returned and selection.screen.KeepOpen == false and selection.screen.ChoiceMade == true
    and ctx.screen ~= selection.screen and g.ActiveScreens and g.ActiveScreens.UpgradeChoice ~= selection.screen
    and not g.HasWaitUntil(trialChoiceEvent) and g.CurrentLootData ~= selection.source
    and required and required[selection.source.ObjectId] == nil
    and g.IdExists({ Id = selection.source.ObjectId }) == false then
    row.screenClosed, row.requiredCleared, row.itemRemoved, row.handlerReturned = true, true, true, true
    local trait = selection.grant
    local expiry = trait and trait.OnExpire and trait.OnExpire.TraitData
    local dictionary = ctx.hero.TraitDictionary
    if not expiry or trait.Name ~= fields.curseTrait or expiry.Name ~= fields.blessingTrait
      or not holdsTrait(ctx.hero.Traits, trait) or not dictionary or not holdsTrait(dictionary[trait.Name], trait)
      or (type(trait.Id) ~= "string" and type(trait.Id) ~= "number") or trait.Id == ""
      or safe(trait.Id) ~= tostring(trait.Id) then
      return finish(state, request, "failed", "stock_chaos_trial_trait_unconfirmed")
    end
    row.traitId, row.traitAcquired = trait.Id, true
    row.traitOwnerSeat, row.traitOwnerActor = ctx.game.hostSeat, ctx.hero.ObjectId
    return finish(state, request, "completed", "stock_chaos_trial_selected")
  end
  selection.waits = (selection.waits or 0) + 1
  if selection.waits > 600 then return finish(state, request, "failed", "stock_chaos_trial_selection_unconfirmed") end
end

local function pumpMining(state, request, ctx)
  local move, g = request.move, ctx.g
  local start, action = move.scope, move.action
  if start.load ~= ctx.load or start.run ~= ctx.run or start.hero ~= ctx.hero
    or ctx.world.handlingDeath or ctx.room.Leaving then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if not move.released then
    local released, reason = submitSample(ctx, 0, 0)
    if not released then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local before, node = move.mining, action.subject
  if before and ctx.world.inputAllowed and node.ResourceName == action.fields.resource
    and type(before.health) == "number" and type(node.Health) == "number" and node.Health < before.health then
    local amount = g.GetResourceAmount(node.ResourceName)
    if type(amount) == "number" and type(before.amount) == "number" and amount > before.amount then
      local row = request.row
      row.sourceId, row.sourceName, row.handlerObserved = action.id, node.Name, move.interactionObserved
      row.nodeHealthBefore, row.nodeHealthAfter = before.health, node.Health
      row.resource, row.resourceBefore, row.resourceAfter = node.ResourceName, before.amount, amount
      if state.miningFenced then state.miningFenced[node] = nil end
      return finish(state, request, "completed", "stock_pickaxe_observed")
    end
  end
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > 600 then
    return finish(state, request, "failed", "stock_pickaxe_result_unconfirmed")
  end
end

local function pumpGardenHarvest(state, request, ctx)
  local move, g = request.move, ctx.g
  local action, start = move.action, move.scope
  local fields, plot = action.fields, action.subject
  if not sameActionWorld(start, ctx) or start.hero ~= ctx.hero or ctx.world.handlingDeath or ctx.room.Leaving then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if not move.released then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local id, obstacles = action.id, g.MapState and g.MapState.ActiveObstacles
  if move.interactionObserved == "UseGardenPlot" and type(move.harvestBefore) == "number" and ctx.world.inputAllowed
    and g.GameState.GardenPlots and g.GameState.GardenPlots[id] == plot and obstacles and obstacles[id] == plot
    and plot.TimesUsed == fields.plotSerial and plot.SeedName == nil and plot.ReadyForHarvest == false then
    local amount = g.GetResourceAmount(fields.resource)
    if type(amount) == "number" and amount - move.harvestBefore == fields.grantAmount then
      local row = request.row
      row.sourceId, row.sourceName, row.handlerObserved = id, fields.object, fields.handler
      row.resource, row.resourceBefore, row.resourceAfter = fields.resource, move.harvestBefore, amount
      row.grantAmount, row.plotSerial, row.seed = fields.grantAmount, fields.plotSerial, fields.seed
      row.plotCleared = true
      return finish(state, request, "completed", "stock_garden_harvest_observed")
    end
  end
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > 600 then return finish(state, request, "failed", "stock_garden_harvest_unconfirmed") end
end

local function sameSurvivorReward(ctx, action)
  local g, subject, id, fields = ctx.g, action.subject, action.id, action.fields
  return g.MapState.RoomRequiredObjects and g.MapState.RoomRequiredObjects[id] == subject
    and firstResource(subject) == fields.resource and subject.AddResources[fields.resource] == fields.grantAmount
end

local function scheduleSurvivorStockUse(state, request, ctx)
  local move, row, g, game = request.move, request.row, ctx.g, ctx.game
  local action, lease, fields = move.action, move.lease, move.action.fields
  local subject = action.subject
  local exit = fields.survivorExitRetryFor
  move.scheduled = move.step
  if exit then move.released = true end
  row.navigation = fields.survivorNavigation
  row.workerStarted, row.workerReturned, row.workerPending, row.workerInFlight = 0, 0, 1, 0
  local scheduled = pcall(g.thread, function()
    local down = PrimaryDown.active(game, g)
    local current = worldFor(game, g)
    local now = game:CampaignSurvivorUse(ctx.world.generation, lease.seat, lease)
    local entry = now and now.targets[action.id]
    local event = exit and current.load == ctx.load and plainStockDoorEvent(current, action)
    local distance = campaignTeleport(current) and g.GetDistance({ Id = lease.actor.ObjectId, DestinationId = action.id })
    if state.pending ~= request or not down or down.hero.Health ~= 0 or down.usePending or down.wipeQueued
      or not samePresentationRoom(move.scope, current) or current.encounter ~= ctx.encounter
      or down.room ~= current.room or down.generation ~= current.world.generation or down.mapState ~= current.load.mapState
      or not current.encounter.Completed or current.screen or g.PlayingTextLines
      or not entry or entry.object ~= subject or entry.handler ~= fields.handler or entry.zeroCosts ~= fields.zeroCosts
      or now.actor ~= lease.actor or lease.dispatched
      or campaignTeleport(current) and (type(distance) ~= "number" or distance < 0 or distance > now.range)
      or exit and (not event or next(g.MapState.RoomRequiredObjects or {}))
      or not exit and (not sameSurvivorReward(current, action) or subject.ManualRecordUse ~= true
        or next(subject.OnUseEvents or {}) or subject.NotifyName) then
      row.workerPending, row.workerSettled = 0, true
      move.directFailure = "stock_survivor_use_scope_changed"
      return
    end
    down.usePending, lease.dispatched, row.dispatched = subject, true, true
    row.workerStarted, row.workerInFlight = 1, 1
    local ok
    if exit then ok = pcall(g.AttemptUseDoor, subject, event.Args)
    else ok = pcall(g.UseConsumableItem, subject, subject.OnUsedFunctionArgs, lease.actor) end
    if down.usePending == subject then down.usePending = nil end
    row.workerReturned, row.workerPending, row.workerInFlight, row.workerSettled = 1, 0, 0, true
    if not ok then move.directFailure = "stock_survivor_use_worker_failed" end
  end)
  if not scheduled then
    row.workerPending, row.workerSettled = 0, true
    return finish(state, request, "failed", "stock_survivor_use_schedule_failed")
  end
end

local function pumpSurvivorUse(state, request, ctx)
  local move, g = request.move, ctx.g
  local action, start, lease = move.action, move.scope, move.lease
  local seat, actor = lease.seat, lease.actor.ObjectId
  local sameRoom = start.load == ctx.load and start.run == ctx.run and start.hero == ctx.hero
  local function stop()
    local member = ctx.members[seat]
    if move.moving and not move.released and sameRoom and member and member.slot == lease.slot
      and member.generation == move.connectionGeneration and ctx.game:BindHero(seat) == actor then
      move.released = submitSample(ctx, 0, 0, nil, seat) == true
    end
  end
  request.row.dispatched = lease.dispatched == true
  local handler = move.exitObserved and move.exitObserved.handler or move.interactionObserved
  if handler then
    request.row.sourceId, request.row.sourceName, request.row.handlerObserved = action.id, action.fields.object, handler
  end
  if move.exitObserved and (not action.fields.survivorExitRetryFor or move.exitObserved.stockLeave) then
    return pumpStockExit(state, request, ctx)
  end
  if not sameRoom or not sameMembers(start, ctx) or ctx.world.handlingDeath or ctx.room.Leaving then
    stop()
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if handler == "UseLoot" then return pumpLootPresentation(state, request, ctx) end
  if handler == "UseScyllaPearl" then return pumpScyllaPearl(state, request, ctx) end
  if handler == "OpenSpellScreen" then return pumpSpellPickup(state, request, ctx) end
  local fields = action.fields
  local retry = fields.requiredUseRetryFor
  local direct = fields.requiredUseRoot or fields.survivorExitRetryFor
  if move.directFailure then return finish(state, request, "failed", move.directFailure) end
  local required = g.MapState.RoomRequiredObjects
  if action.kind == "interact" and handler and not useable(g, action.id) then
    if retry then
      local amount = g.GetResourceAmount(fields.resource)
      local removed = required and required[action.id] == nil and g.IdExists({ Id = action.id }) == false
      if removed and (not direct or request.row.workerSettled)
        and type(move.resourceBefore) == "number" and type(amount) == "number" and amount > move.resourceBefore then
        local row = request.row
        row.resource, row.resourceBefore, row.resourceAfter = fields.resource, move.resourceBefore, amount
        row.resourceDelta, row.grantAmount, row.requiredRemoved = amount - move.resourceBefore, fields.grantAmount, true
        return finish(state, request, "completed", "stock_required_use_observed")
      end
    elseif not required or required[action.id] ~= action.subject then
      return finish(state, request, "completed", "stock_required_use_observed")
    end
  end
  if move.scheduled then
    move.step = move.step + 1
    request.row.step = move.step
    if move.step - move.scheduled > 600 then return finish(state, request, "failed", "stock_survivor_use_unconfirmed") end
    return
  end
  -- A survivor's stock UseLoot can yield after its choice screen closes.
  -- Keep the door neutral until the original worker releases the Use lane.
  if pendingSurvivorUse(ctx) then
    stop()
    request.row.blockedReason = "stock_survivor_use_pending"
    move.usePauseStart = move.usePauseStart or g._worldTime
    move.useWaits = (move.useWaits or 0) + 1
    if move.useWaits > 600 then return finish(state, request, "failed", "stock_survivor_use_pending") end
    return
  end
  if move.useWaits then
    if move.start and move.usePauseStart and g._worldTime then
      move.start = move.start + g._worldTime - move.usePauseStart
    end
    move.useWaits, move.usePauseStart, request.row.blockedReason = nil, nil, nil
  end
  move.step = move.step + 1
  request.row.step = move.step
  local current, unavailable = ctx.game:CampaignSurvivorUse(ctx.world.generation, seat, lease)
  local target = current and current.targets[action.id]
  if not target or target.object ~= action.subject or target.handler ~= fields.handler
    or target.zeroCosts ~= fields.zeroCosts or retry and (not samePresentationRoom(start, ctx)
      or not sameActionWorld(start, ctx) or not sameSurvivorReward(ctx, action)) then
    local blocked = current and current.blocked and current.blocked[action.id]
    request.row.blockedReason = blocked and blocked.reason or unavailable
    stop()
    return finish(state, request, "rejected", "stock_object_unavailable")
  end
  local distance = g.GetDistance({ Id = actor, DestinationId = action.id })
  request.row.distance = type(distance) == "number" and math.floor(distance) or "unknown"
  if direct and (not campaignTeleport(ctx) or type(distance) == "number" and distance >= 0
    and distance <= current.range) then return scheduleSurvivorStockUse(state, request, ctx) end
  if type(distance) ~= "number" or distance < 0 or move.step > 780
    or move.start and g._worldTime and g._worldTime - move.start > 19 then
    if retry then
      local x, y = ctx.game:location(actor)
      if x and y then diagnoseReach(ctx, request, x, y, lease.actor, seat) end
    end
    stop()
    return finish(state, request, "failed", "stock_target_unreachable")
  end
  local accepted, reason
  if distance <= current.range then
    stopStockWalk(move)
    if move.released then
      accepted, reason = ctx.game:UseWhilePrimaryDown(seat, action.id, lease)
      if accepted then
        move.scheduled = move.step
        request.row.dispatched = lease.dispatched == true
      end
    else
      accepted, reason = submitSample(ctx, 0, 0, nil, seat)
      move.released = accepted == true
    end
  elseif retry and not campaignTeleport(ctx) then
    request.row.startDistance = request.row.startDistance or math.floor(distance)
    if move.stockWalkRunning then return end
    if not move.released then
      accepted, reason = submitSample(ctx, 0, 0, nil, seat)
      move.released = accepted == true
    else
      accepted = startStockWalk(ctx, move, request, current.range) ~= false
      if not accepted then
        local x, y = ctx.game:location(actor)
        if x and y then diagnoseReach(ctx, request, x, y, lease.actor, seat) end
        reason = "stock_walk_refused"
      end
    end
  else
    move.released = nil
    local x, y = ctx.game:location(actor)
    local tx, ty = ctx.game:location(action.id)
    if x and y and tx and ty then
      accepted, reason = steerToUse(ctx, move, request, x, y, tx, ty, current.range)
      move.moving = move.moving or accepted == true
    else
      reason = "stock_location_unavailable"
    end
  end
  if not accepted then
    stop()
    return finish(state, request, "failed", reason or "stock_survivor_input_refused")
  end
end

local function unchangedRequiredPickup(ctx, move)
  local action, start = move.action, move.scope
  local fields, object, g = action.fields, action.subject, ctx.g
  local handler = fields.handler
  if move.pressed or move.interactionObserved or action.kind ~= "interact" or fields.mode ~= "use" or not fields.required
    or (handler ~= "UseLoot" and handler ~= "UseConsumableItem" and handler ~= "UseHealthFountain" and handler ~= "UseScyllaPearl")
    or not sameActionWorld(start, ctx) or start.hero ~= ctx.hero or ctx.world.primaryDown
    or ctx.world.handlingDeath or ctx.room.Leaving or not ctx.game:PrimaryAlive(ctx.room, ctx.hero)
    or object.ObjectId ~= action.id or object.OnUsedFunctionName ~= handler or object.AutoActivate
    or not g.MapState or not g.MapState.RoomRequiredObjects or g.MapState.RoomRequiredObjects[action.id] ~= object
    or not g.IdExists({ Id = action.id }) or firstResource(object) ~= fields.resource
    or useRecord(g, object) ~= move.record then return false end
  local costs = object.ResourceCosts
  if costs ~= nil then
    if type(costs) ~= "table" then return false end
    for name, amount in pairs(costs) do
      if type(name) ~= "string" or not name:match("^[%w_]+$") or type(amount) ~= "number" or amount ~= 0 then return false end
    end
  end
  return fields.cost == (costs and costToken(costs))
end

local function waitForRequiredInput(state, request, ctx)
  local move, row = request.move, request.row
  if not move.requiredInputPaused then
    stopStockWalk(move)
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.neutral, move.walkPrepared = nil, nil
    move.requiredInputPaused, move.requiredInputStart = true, ctx.g._worldTime
  end
  move.requiredInputWaits = (move.requiredInputWaits or 0) + 1
  if move.requiredInputWaits > 240 then
    row.dispatched, row.neutralized, row.interrupted = false, true, true
    row.quotedId, row.quotedGeneration, row.quotedHandler = move.action.id, row.generation, move.action.fields.handler
    row.blockedReason = "stock_presentation_wait_expired"
    return finish(state, request, "rejected", "action_scope_changed")
  end
end

local function resumeRequiredPickup(state, request, ctx)
  local move = request.move
  local action, fields = move.action, move.action.fields
  for _, live in pairs(state.offers) do
    local current = live.fields
    if live.subject == action.subject and live.id == action.id and live.kind == action.kind and live.key == action.key
      and current.required and current.mode == fields.mode and current.handler == fields.handler
      and current.cost == fields.cost and current.resource == fields.resource
      and (not live.spent or live.spentRequest == request.row.request) then
      live.spent, live.spentRequest = true, request.row.request
      move.liveToken, move.requiredInputPaused = live.token, nil
      if move.start and move.requiredInputStart and ctx.g._worldTime then
        move.start = move.start + math.max(0, ctx.g._worldTime - move.requiredInputStart)
      end
      return live
    end
  end
end

local function pumpMaxHealthPickup(state, request, ctx)
  local move, g = request.move, ctx.g
  local action, start = move.action, move.scope
  if not samePresentationRoom(start, ctx) or start.hero ~= ctx.hero or start.encounter ~= ctx.encounter
    or ctx.world.handlingDeath or ctx.world.primaryDown then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if not move.released then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local proof, map, id = move.healthPickup, g.MapState, action.id
  if proof and proof.addObserved and type(proof.maxHp) == "number" and type(proof.money) == "number"
    and ctx.hero.MaxHealth > proof.maxHp and g.GetResourceAmount("Money") == proof.money
    and map.RoomRequiredObjects and map.RoomRequiredObjects[id] == nil
    and map.ActiveObstacles and map.ActiveObstacles[id] == nil and g.IdExists({ Id = id }) == false then
    local row = request.row
    row.sourceId, row.sourceName, row.handlerObserved = id, action.fields.object, "UseConsumableItem"
    row.healthActor, row.maxHpBefore, row.maxHpAfter = ctx.hero.ObjectId, proof.maxHp, ctx.hero.MaxHealth
    if action.fields.lootNavigation then
      row.healthSeat, row.addMaxHealth = ctx.game.hostSeat, action.subject.AddMaxHealth
    end
    row.moneyBefore, row.moneyAfter = proof.money, proof.money
    row.itemRemoved, row.requiredCleared = true, true
    return finish(state, request, "completed", "stock_max_health_pickup_observed")
  end
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > 600 then return finish(state, request, "failed", "stock_max_health_pickup_unconfirmed") end
end

local function pumpRequiredDialogue(state, request, ctx)
  local move, g = request.move, ctx.g
  local action, start = move.action, move.scope
  if not samePresentationRoom(start, ctx) or start.hero ~= ctx.hero
    or start.encounter ~= ctx.encounter or ctx.world.handlingDeath or ctx.world.primaryDown then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if not move.released then
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.released = true
  end
  local source, name = storyDialogue(ctx)
  if move.interactionObserved == "UseNPC" and source == action.subject and name == action.key then
    local row = request.row
    row.sourceId, row.sourceName, row.handlerObserved = action.id, action.fields.object, "UseNPC"
    row.screen, row.dialogue, row.waiter, row.dispatched = "Dialog", name, "NarrativeLineNextInput", true
    return finish(state, request, "completed", "stock_npc_dialogue_observed")
  end
  move.presentationWaits = (move.presentationWaits or 0) + 1
  if move.presentationWaits > 600 then return finish(state, request, "failed", "stock_npc_dialogue_unconfirmed") end
end

local function pumpDirectNPC(state, request, ctx)
  local move, row, g = request.move, request.row, ctx.g
  if move.directNPCFailure then return finish(state, request, "failed", move.directNPCFailure) end
  if move.directNPCDispatched then return pumpRequiredDialogue(state, request, ctx) end
  local start, action = move.scope, move.action
  if not samePresentationRoom(start, ctx) or start.hero ~= ctx.hero or start.encounter ~= ctx.encounter then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  if move.directNPCScheduled then
    move.step = move.step + 1
    if move.step > 120 then return finish(state, request, "failed", "stock_npc_dispatch_unconfirmed") end
    return
  end
  local distance, directRange = directChronosDistance(ctx, action)
  if not distance then return finish(state, request, "rejected", "stock_npc_direct_use_unavailable") end
  if distance > directRange then
    if action.fields.requiredUseRetryFor and not action.fields.npcRecovery and not campaignTeleport(ctx) then
      return finish(state, request, "rejected", "stock_npc_direct_use_unavailable")
    end
    move.step = move.step + 1
    row.distance, row.step = math.floor(distance), move.step
    if move.step > 780 or move.start and g._worldTime and g._worldTime - move.start > 19 then
      row.neutralized = submitSample(ctx, 0, 0) == true
      return finish(state, request, "failed", "stock_target_unreachable")
    end
    local x, y = ctx.game:location(ctx.hero.ObjectId)
    local tx, ty = ctx.game:location(action.id)
    if not x or not tx then return finish(state, request, "failed", "stock_location_unavailable") end
    -- G222 reached the west approach at this offset on the same stock floor.
    -- Steering still uses native collision and the measured interaction radius.
    if action.fields.npcRecovery and not campaignTeleport(ctx) and x < tx - 360
      and pointDistance(0, 0, 360, 120) <= directRange then
      tx, ty = tx - 360, ty - 120
    end
    local applied, reason = steerToUse(ctx, move, request, x, y, tx, ty, directRange)
    if not applied then return finish(state, request, "failed", reason or "stock_input_refused") end
    return
  end
  if not move.directNPCNeutral then
    stopStockWalk(move)
    local neutral, reason = submitSample(ctx, 0, 0)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    move.directNPCNeutral = true
    return
  end
  move.directNPCScheduled, move.released = true, true
  local scheduled = pcall(g.thread, function()
    if state.pending ~= request then return end
    local now = worldFor(ctx.game, g)
    if not samePresentationRoom(start, now) or start.hero ~= now.hero or start.encounter ~= now.encounter then
      move.directNPCFailure = "action_scope_changed"
      return
    end
    local distance, directRange, stockRange = directChronosDistance(now, action)
    if not distance or distance > directRange then
      move.directNPCFailure = "stock_npc_direct_use_unavailable"
      return
    end
    row.distance, row.directRange, row.stockRange = math.floor(distance), directRange, stockRange
    move.directNPCDispatched, row.dispatched = true, true
    if not pcall(g.UseNPC, action.subject, action.subject.OnUsedFunctionArgs, now.hero) then
      move.directNPCFailure = "stock_npc_callback_failed"
    end
  end)
  if not scheduled then return finish(state, request, "failed", "stock_npc_schedule_failed") end
end

local function pumpPartyUse(state, request, ctx)
  local move, row, game, g = request.move, request.row, ctx.game, ctx.g
  local start, action = move.scope, move.action
  local fields = action.fields
  local door = fields.doorNavigation == "stock_exit"
  local heart = fields.purpose == "maxHealthPickup"
  if door and move.exitObserved and move.exitObserved.stockLeave then return pumpStockExit(state, request, ctx) end
  if move.chaosUseFailure then return finish(state, request, "failed", move.chaosUseFailure) end
  if move.chaosUseDispatched then
    if heart then return pumpMaxHealthPickup(state, request, ctx) end
    if not door then return pumpLootPresentation(state, request, ctx) end
    move.chaosExitWaits = (move.chaosExitWaits or 0) + 1
    if move.chaosExitWaits > 600 then return finish(state, request, "failed", "stock_chaos_exit_departure_unconfirmed") end
    return
  end
  if not samePresentationRoom(start, ctx) or not sameActionWorld(start, ctx) or start.hero ~= ctx.hero then
    return finish(state, request, "rejected", "action_scope_changed")
  end
  move.step = move.step + 1
  row.step = move.step
  if move.chaosUseScheduled then
    if move.step - move.chaosUseScheduled > 120 then
      return finish(state, request, "failed", door and "stock_chaos_exit_dispatch_unconfirmed" or "stock_trial_use_dispatch_unconfirmed")
    end
    return
  end
  local function participant(current)
    local event = door and chaosDoorEvent(current, action)
    if door and not event or heart and not partyHeartTarget(current, action.subject, action.id)
      or not door and not heart and not trialUseTarget(current, action.subject, action.id) then return end
    local position = partyUsePosition(current, action.id, fields.useSeat, fields.stockRange, fields.stockOffsetY,
      not door and trialStockMaxZ or nil)
    if position and position.actor.ObjectId == fields.useActor
      and (not move.chaosUseActor or position.actor == move.chaosUseActor) then return position, event end
  end
  local actor = participant(ctx)
  local scopeChanged = door and "stock_chaos_exit_scope_changed"
    or heart and "stock_heart_use_scope_changed" or "stock_trial_use_scope_changed"
  if not actor then return finish(state, request, "rejected", scopeChanged) end
  move.chaosUseActor = actor.actor
  row.distance = math.floor(actor.distance)
  if not actor.reachable then
    move.chaosUseNeutral = nil
    if move.step > 780 or move.start and g._worldTime and g._worldTime - move.start > 19 then
      row.neutralized = submitSample(ctx, 0, 0, nil, fields.useSeat) == true
      return finish(state, request, "failed", "stock_target_unreachable")
    end
    local ok, reason = steerToUse(ctx, move, request, actor.x, actor.y, actor.tx, actor.ty, fields.stockRange)
    if not ok then
      row.neutralized = submitSample(ctx, 0, 0, nil, fields.useSeat) == true
      return finish(state, request, "failed", reason or "stock_input_refused")
    end
    return
  end
  if not move.chaosUseNeutral then
    stopStockWalk(move)
    local neutral, reason = submitSample(ctx, 0, 0, nil, fields.useSeat)
    if not neutral then return finish(state, request, "failed", reason or "stock_neutral_unconfirmed") end
    row.neutralized, move.chaosUseNeutral = true, true
    return
  end
  move.chaosUseScheduled, move.released = move.step, true
  local scheduled = pcall(g.thread, function()
    if state.pending ~= request then return end
    local current = worldFor(game, g)
    local position, event
    if samePresentationRoom(start, current) and current.encounter == start.encounter and current.hero == start.hero then
      position, event = participant(current)
    end
    if not position or not position.reachable then
      move.chaosUseFailure = scopeChanged
      return
    end
    row.distance, row.navigation = math.floor(position.distance), fields.doorNavigation or fields.lootNavigation
    local primary = g.GetDistance and g.GetDistance({ Id = current.hero.ObjectId, DestinationId = action.id })
    row.primaryDistance = type(primary) == "number" and math.floor(primary) or fields.primaryDistance
    move.chaosUseDispatched, row.dispatched = true, true
    if door then
      if not pcall(g.AttemptUseDoor, action.subject, event.Args) then move.chaosUseFailure = "stock_chaos_exit_callback_failed" end
    elseif heart then
      local ok, used = pcall(g.UseConsumableItem, action.subject, action.subject.OnUsedFunctionArgs, position.actor)
      if not ok or used == false then move.chaosUseFailure = "stock_heart_use_callback_failed" end
    else
      local ok, used = pcall(g.UseLoot, action.subject, action.subject.OnUsedFunctionArgs, position.actor)
      if not ok or used == false then move.chaosUseFailure = "stock_trial_use_callback_failed" end
    end
  end)
  if not scheduled then
    return finish(state, request, "failed", door and "stock_chaos_exit_schedule_failed" or "stock_trial_use_schedule_failed")
  end
end

local function pumpAnomaly(state, request, ctx)
  local move, row, g = request.move, request.row, ctx.g
  local action, start = move.action, move.scope
  local encounter = anomalyEncounter(ctx)
  if not encounter or not samePresentationRoom(start, ctx) or encounter ~= start.encounter
    or ctx.hero ~= start.hero or not anomalyActor(ctx) then
    return finish(state, request, "rejected", "stock_anomaly_scope_changed")
  end
  local id, progress = encounter.CapturePointId, encounter.CapturePointProgress
  local starting = action.fields.purpose == "anomalyStart"
  if starting then
    if ctx.world.inputAllowed then submitSample(ctx, 0, 0) end
    if move.interactionObserved == "StartCapturePointEncounter" and type(id) == "number"
      and type(progress) == "number" and encounter.InProgress and not g.HasWaitUntil("StartCapturePoint")
      and g.IdExists({ Id = id }) == true and g.GetName({ Id = id }) == "CapturePoint" then
      row.pressed, row.captureId, row.captureProgress = true, id, progress
      row.sourceId, row.sourceName, row.handlerObserved = action.id, action.key, move.interactionObserved
      return finish(state, request, "completed", "stock_anomaly_started")
    end
  else
    if id ~= action.id then
      if ctx.world.inputAllowed then submitSample(ctx, 0, 0) end
      return finish(state, request, "rejected", "stock_anomaly_capture_changed")
    end
    row.captureProgress = progress
    if encounter.Completed == true and type(progress) == "number" then
      if ctx.world.inputAllowed then submitSample(ctx, 0, 0) end
      local won = progress >= 100
      return finish(state, request, won and "completed" or "failed",
        won and "stock_anomaly_capture_completed" or "stock_anomaly_capture_failed")
    end
    if encounter.InProgress and ctx.world.inputAllowed and not ctx.screen and not g.PlayingTextLines
      and g.IdExists({ Id = id }) == true and g.GetName({ Id = id }) == "CapturePoint" then
      local x, y = ctx.game:location(ctx.hero.ObjectId)
      local tx, ty = ctx.game:location(id)
      if x and y and tx and ty then
        -- Stay well inside the original scaled capture ellipse. Movement
        -- follows the live native circle, which can change position at any time.
        local inner = (encounter.CapturePointRadius or 450) * 0.45
        local accepted, reason
        if pointDistance(x, y, tx, ty) <= inner then
          move.lastDistance = nil
          accepted, reason = submitSample(ctx, 0, 0)
        else
          accepted, reason = movement(ctx, move, x, y, tx, ty)
        end
        if not accepted then
          submitSample(ctx, 0, 0)
          return finish(state, request, "failed", reason or "stock_anomaly_input_refused")
        end
      else
        submitSample(ctx, 0, 0)
      end
    elseif ctx.world.inputAllowed then
      submitSample(ctx, 0, 0)
    end
  end
  move.step = move.step + 1
  row.step = move.step
  if move.step > (starting and 800 or 8000)
    or move.start and g._worldTime and g._worldTime - move.start > (starting and 30 or 150) then
    if ctx.world.inputAllowed then submitSample(ctx, 0, 0) end
    return finish(state, request, "failed", starting and "stock_anomaly_start_unconfirmed" or "stock_anomaly_capture_unconfirmed")
  end
end

local function pumpMove(state, request, ctx)
  local move = request.move
  if move.lease then return pumpSurvivorUse(state, request, ctx) end
  local g, game = ctx.g, ctx.game
  local action, start = move.action, move.scope
  if action.fields.mode == "chronosHit" then return pumpChronosHit(state, request, ctx) end
  if action.fields.mode == "anomalyCapture" or action.fields.purpose == "anomalyStart" and move.pressed then
    return pumpAnomaly(state, request, ctx)
  end
  if action.fields.lootNavigation == "stock_use" or action.fields.doorNavigation == "stock_exit" then
    return pumpPartyUse(state, request, ctx)
  end
  if action.fields.npcNavigation == "stock_use" then return pumpDirectNPC(state, request, ctx) end
  if action.fields.purpose == "arachneCocoon" then return pumpCocoon(state, request, ctx) end
  local object = action.subject
  if move.exitObserved then return pumpStockExit(state, request, ctx) end
  local sameRoom = start.load == ctx.load and start.run == ctx.run
  local distance
  request.row.focus = ctx.world.focusedObject
  request.row.nativeFocus = ctx.world.nativeFocus
  request.row.step = move.step
  if g.GetDistance and sameRoom then
    distance = g.GetDistance({ Id = ctx.hero.ObjectId, DestinationId = action.id })
    request.row.distance = type(distance) == "number" and math.floor(distance) or "unknown"
  end
  if not sameMembers(start, ctx) then
    if sameRoom then submitSample(ctx, 0, 0) end
    return finish(state, request, "rejected", "action_roster_changed")
  end
  if move.pressed and action.fields.handler == "UseLoot" then
    return pumpLootPresentation(state, request, ctx)
  end
  if move.pressed and action.fields.npcNavigationRevision then
    return pumpRequiredDialogue(state, request, ctx)
  end
  if move.pressed and action.fields.purpose == "maxHealthPickup" then
    return pumpMaxHealthPickup(state, request, ctx)
  end
  if move.pressed and action.fields.purpose == "flashbackInspect" then
    return pumpFlashbackInspect(state, request, ctx)
  end
  if move.pressed and (action.fields.handler == "UseDummyLoot" or action.fields.handler == "FamilyRescuePresentation") then
    return pumpStoryPresentation(state, request, ctx)
  end
  if move.pressed and action.fields.handler == "UseScyllaPearl" then
    return pumpScyllaPearl(state, request, ctx)
  end
  if move.pressed and action.fields.handler == "OpenSpellScreen" then
    return pumpSpellPickup(state, request, ctx)
  end
  if move.pressed and action.fields.handler == "UsePickaxePoint" then
    return pumpMining(state, request, ctx)
  end
  if move.pressed and action.fields.gardenNavigationRevision then
    return pumpGardenHarvest(state, request, ctx)
  end
  local live = state.byToken[move.liveToken or action.token]
  if sameRoom and not move.pressed and not move.interactionObserved and action.fields.optional then
    if action.fields.gathering and combatStarted(ctx.world) then
      return cancelOptionalMove(state, request, ctx, "stock_combat_preempted")
    elseif not useable(g, action.id) or sameScope(start, ctx) and (not live or live.subject ~= object) then
      return cancelOptionalMove(state, request, ctx, "stock_object_unavailable")
    end
  end
  if action.fields.mode == "proximity" and sameRoom and move.step > 0 and sameMembers(start, ctx)
    and ctx.encounter == object and object.ProximitySpawnTriggerId == action.id
    and not g.HasWaitUntil(action.fields.event) then
    submitSample(ctx, 0, 0)
    return finish(state, request, "completed", "stock_proximity_waiter_resolved")
  end
  if move.interactionObserved and move.interactionObserved ~= "UseLoot" and sameRoom
    and (ctx.screen or not ctx.world.inputAllowed) and not ctx.world.handlingDeath then
    submitSample(ctx, 0, 0)
    request.row.sourceId, request.row.sourceName = action.id, object.Name
    request.row.handlerObserved = move.interactionObserved
    return finish(state, request, "completed", "stock_use_observed")
  end
  if move.pressed and sameRoom
    and not ctx.world.inputAllowed and not ctx.screen and not ctx.world.handlingDeath and not ctx.room.Leaving then
    submitSample(ctx, 0, 0)
    move.presentationWaits = (move.presentationWaits or 0) + 1
    if move.presentationWaits <= 400 then return end
    return finish(state, request, "failed", "stock_presentation_unconfirmed")
  end
  if move.pressed and (useRecord(g, object) ~= move.record or sameRoom
      and (ctx.screen ~= start.screen or ctx.room.Leaving or not useable(g, action.id))
      and not ctx.world.handlingDeath) then
    if sameRoom then submitSample(ctx, 0, 0) end
    return finish(state, request, "completed", "stock_use_observed")
  end
  local slot = game.session.slots[game.hostSeat]
  local sameOwner = slot and slot == move.connection and allConnected(game) and slot.connectionGeneration == move.connectionGeneration
  local stockBusy = not ctx.world.inputAllowed or ctx.screen or g.PlayingTextLines
  if sameOwner and (stockBusy or move.requiredInputPaused) then
    if unchangedRequiredPickup(ctx, move) then
      if stockBusy then return waitForRequiredInput(state, request, ctx) end
      live = resumeRequiredPickup(state, request, ctx)
      if not live then return finish(state, request, "rejected", "stock_object_unavailable") end
    elseif move.requiredInputPaused then
      return finish(state, request, "rejected", "action_scope_changed")
    end
  end
  if not sameScope(start, ctx) or not sameOwner then
    if sameRoom then submitSample(ctx, 0, 0) end
    return finish(state, request, "rejected", "action_scope_changed")
  end
  move.step = move.step + 1
  local garden = action.fields.gardenNavigationRevision
  local npc = action.fields.npcNavigationRevision
  local maxSteps, maxTime = npc and 1850 or garden and 1300 or 780, npc and 38 or garden and 30 or 19
  if move.step > maxSteps or move.start and g._worldTime and g._worldTime - move.start > maxTime then
    if action.fields.optional and not move.pressed and not move.interactionObserved then
      return cancelOptionalMove(state, request, ctx, "stock_target_unreachable")
    end
    local neutral = submitSample(ctx, 0, 0)
    if npc and neutral and not move.pressed and not move.interactionObserved then
      request.row.dispatched, request.row.neutralized = false, true
    end
    return finish(state, request, "failed", move.pressed and "stock_use_unconfirmed" or "stock_target_unreachable")
  end
  if action.fields.mode == "expose" or action.fields.mode == "strike" then
    return pumpCombatMove(state, request, ctx)
  end
  if move.pressed then
    submitSample(ctx, 0, 0)
    if move.step - move.pressed >= 35 then return finish(state, request, "failed", "stock_use_unconfirmed") end
    return
  end
  if not live or live.subject ~= object then
    submitSample(ctx, 0, 0)
    return finish(state, request, "rejected", "stock_object_unavailable")
  end
  local accepted, reason
  -- The world interaction callback publishes this exact attached table.
  -- GetUseTargetId can independently report the screen cursor sentinel.
  local approachRange = live.fields.useApproachRange
  local stockRange = tonumber(live.fields.range) or tonumber(object.InteractDistance) or 180
  local near = not campaignTeleport(ctx) or ctx.world.nativeFocus == action.id
    or type(distance) == "number" and distance >= 0 and distance <= stockRange
  if ctx.load.mapState.ActiveUseTarget == object and not (move.guardianPlacement and move.guardianPlacement.returnStep)
    and action.fields.mode ~= "autoExit"
    and action.fields.mode ~= "proximity" and near
    and (not approachRange or type(distance) == "number" and distance >= 0 and distance <= approachRange)
    and (not (live.fields.godLoot or live.fields.trialLoot or live.fields.purpose == "anomalyStart")
      or ctx.world.nativeFocus == action.id or ctx.world.nativeFocus == -1) then
    move.walkPrepared = nil
    stopStockWalk(move)
    if move.neutral and action.fields.mode == "giftOpen" then
      move.pressed = move.step
      g.thread(function()
        if game:LoadedRoom(ctx.room) == ctx.load and ctx.load.mapState.ActiveUseTarget == object
          and game:InputAllowed() and game.session.slots[game.hostSeat] == move.connection
          and move.connection.connectionGeneration == move.connectionGeneration
          and allConnected(game) and g.CanReceiveGift(object) == true and not g.AreScreensActive()
          and useable(g, action.id) then
          g.SelectGift(object)
        end
      end)
      return
    end
    move.pressSubmitting = move.neutral
    local mining
    if move.neutral and action.fields.handler == "UsePickaxePoint" then
      mining = { health = object.Health, resource = object.ResourceName, amount = g.GetResourceAmount(object.ResourceName) }
    end
    accepted, reason = submitSample(ctx, 0, 0, move.neutral and Actions.bit("Use"))
    move.pressSubmitting = nil
    if move.neutral and accepted then
      move.pressed = move.step
      if mining then
        state.miningFenced = state.miningFenced or {}
        state.miningFenced[object] = mining
      end
    end
    move.neutral = accepted == true
  else
    move.neutral = nil
    local x, y = game:location(ctx.hero.ObjectId)
    local tx, ty = game:location(action.id)
    if not x or not tx then return finish(state, request, "failed", "stock_location_unavailable") end
    tx, ty = tx + (live.fields.offsetX or 0), ty + (live.fields.offsetY or 0)
    if garden then tx, ty = gardenApproachPoint(ctx, move, request, x, y, tx, ty) end
    if npc and not campaignTeleport(ctx) then
      accepted, reason = approachRequiredNPC(ctx, move, request, x, y, tx, ty)
    else
      accepted, reason = steerToUse(ctx, move, request, x, y, tx, ty,
        approachRange or action.fields.range or object.InteractDistance)
    end
  end
  if not accepted then
    if (reason == "stock input blocked" or reason == "unsupported stock input blocked")
      and unchangedRequiredPickup(ctx, move) then return waitForRequiredInput(state, request, ctx) end
    if reason == "stock_target_unreachable" and action.fields.optional and not move.pressed then
      return cancelOptionalMove(state, request, ctx, reason)
    end
    if npc and reason == "stock_target_unreachable" and submitSample(ctx, 0, 0) then
      request.row.dispatched, request.row.neutralized = false, true
    end
    return finish(state, request, "failed", reason or "stock_input_refused")
  end
end

local function pumpEncounterClear(state, request, ctx)
  local clear, row = request.encounterClear, request.row
  local lease = clear.lease
  local generation = request.clearScope.world.generation
  local function failClear(reason)
    local wave = lease.encounter.CurrentWaveNum
    if reason == "stock_clear_attacker_changed" and (not clear.stop or clear.stop == reason)
      and row.workerSettled and row.workerPending == 0 and row.workerInFlight == 0
      and type(row.workerStarted) == "number" and row.workerStarted == row.workerReturned
      and samePresentationRoom(request.clearScope, ctx) and ctx.encounter == (lease.parent or lease.encounter)
      and (not lease.parent or wave == 1 and not lease.encounter.ForceEnd)
      and lease.encounter.InProgress and not lease.encounter.Completed
      and (wave == lease.wave or wave == lease.wave + 1) then
      -- Keep the quote's opening wave in the ACK. A survivor takes over at
      -- the last numbered wave observed on the same native encounter table.
      row.lastWave = wave
      state.clearSettled = { id = row.request, scope = request.clearScope, action = request.clearAction, wave = wave,
        parent = lease.parent }
      if row.workerStarted > 0 and not lease.parent and lease.world and not lease.world.survivorSeat
        and request.clearScope.world.usedBlockDeath == false then
        state.clearSettled.primaryLease = lease
      end
    end
    return finish(state, request, "failed", reason)
  end
  local function scopeChanged()
    if not ctx.game.CampaignEncounterTargets then return "stock_encounter_clear_reloaded" end
    if not samePresentationRoom(request.clearScope, ctx) or ctx.encounter ~= (lease.parent or lease.encounter) then
      return "stock_encounter_clear_scope_changed"
    end
    local _, reason = ctx.game:CampaignEncounterTargets(generation, lease, true)
    if lease.parent and (not reason or reason == "stock_encounter_clear_completed") then
      ctx.guardianChild = lease.encounter
    end
    if reason ~= "stock_encounter_clear_completed" then return reason end
  end
  clear.stop = clear.stop or scopeChanged()
  if not clear.stop then row.lastWave = lease.encounter.CurrentWaveNum end
  if not clear.stop and row.lastWave > lease.wave then
    lease.wave, clear.lastProgress = row.lastWave, ctx.g._worldTime
  end
  if clear.batchReturned ~= request.kill then
    local receipt = ctx.game:KillAllReceipt()
    if not receipt or receipt.id ~= request.kill then
      return finish(state, request, "failed", "stock_clear_receipt_lost")
    end
    row.workerStarted, row.workerReturned = clear.started + receipt.workerStarted, clear.returned + receipt.workerReturned
    row.workerSettled, row.workerPending, row.workerInFlight = receipt.workerSettled, receipt.workerPending, receipt.workerInFlight
    if receipt.pending > 0 then return end
    if not receipt.workerSettled or receipt.workerStarted ~= receipt.workerReturned then
      return finish(state, request, "failed", receipt.reason or "stock_encounter_clear_worker_unsettled")
    end
    clear.batchReturned, clear.started, clear.returned = request.kill, row.workerStarted, row.workerReturned
    row.targets, row.resolved = clear.started, row.resolved + receipt.completed
    if receipt.deaths == nil or receipt.armorSteps == nil then
      return finish(state, request, "failed", clear.stop or "stock_encounter_clear_receipt_lost")
    end
    row.deaths, row.armorSteps = row.deaths + receipt.deaths, row.armorSteps + receipt.armorSteps
    if receipt.completed > 0 then clear.lastProgress = ctx.g._worldTime end
    if receipt.state == "failed" then
      return failClear(receipt.reason or clear.stop or "stock_encounter_clear_batch_failed")
    end
  end
  if clear.stop then return failClear(clear.stop) end
  local targets, reason, _, protected = ctx.game:CampaignEncounterTargets(generation, lease)
  if reason == "stock_encounter_clear_completed" then
    row.encounterCompleted = true
    if row.deaths > 0 then return finish(state, request, "completed", reason) end
    return finish(state, request, "failed", "stock_encounter_clear_no_native_death")
  end
  if reason then
    if protected then
      row.protectedId, row.protectedName, row.protectedReason = protected.id, protected.name, protected.reason
      if not lease.parent and protected.handoff and row.workerSettled and row.workerPending == 0 and row.workerInFlight == 0
        and row.workerStarted == row.workerReturned
        and row.workerStarted > 0 then
        state.encounterClearFallback = { id = row.request, scope = request.clearScope, lease = lease,
          wave = lease.encounter.CurrentWaveNum }
      end
    end
    return finish(state, request, "failed", reason)
  end
  if targets and targets[1] then
    local id, failure = ctx.game:KillAll(generation, targets, lease)
    if not id then return finish(state, request, "failed", failure) end
    request.kill, row.batches = id, row.batches + 1
    row.workerSettled = false
    return
  end
  if clear.lastProgress and ctx.g._worldTime - clear.lastProgress >= 12 then
    return finish(state, request, "failed", "stock_encounter_clear_no_progress")
  end
end

local function pump(state, ctx)
  local request = state.pending
  if not request then return end
  if request.move then return pumpMove(state, request, ctx) end
  if request.directCocoon then return pumpDirectCocoon(state, request, ctx) end
  if request.spell then return pumpSpellSelection(state, request, ctx) end
  if request.trade then return pumpTradeDecline(state, request, ctx) end
  if request.trialChoice then return pumpTrialChoice(state, request, ctx) end
  if request.encounterClear then return pumpEncounterClear(state, request, ctx) end
  if request.kill then
    local receipt = ctx.game:KillAllReceipt()
    if not receipt or receipt.id ~= request.kill then return finish(state, request, "failed", "stock_clear_receipt_lost") end
    local row = request.row
    row.workerSettled, row.workerPending, row.workerInFlight = receipt.workerSettled, receipt.workerPending, receipt.workerInFlight
    row.workerStarted, row.workerReturned = receipt.workerStarted, receipt.workerReturned
    row.targets, row.resolved, row.canceled = receipt.total, receipt.completed, receipt.canceled
    if row.method == "guardianKill" and receipt.targetDead then row.targetDead = true end
    if row.method == "ordinary" then
      row.killTargets, row.damageTargets = receipt.killTargets, receipt.damageTargets
      row.killResolved, row.damageResolved = receipt.killResolved, receipt.damageResolved
    end
    if receipt.pending > 0 then return end
    if receipt.reason == "stock_clear_attacker_changed" and receipt.workerSettled and request.clearScope
      and ctx.load == request.clearScope.load and ctx.run == request.clearScope.run
      and sameMembers(request.clearScope, ctx) then
      state.clearSettled = { id = row.request, scope = request.clearScope, action = request.clearAction }
    end
    if receipt.state == "completed" and receipt.completed > 0 then
      return finish(state, request, "completed", "stock_clear_returned")
    end
    return finish(state, request, "failed", receipt.reason or "stock_clear_unconfirmed")
  end
end

local function pumpGuardianPresentation(parent, ctx)
  local request, g = parent.presentation, ctx.g
  local row, view = request.row, request.view
  local function settle(status, reason)
    row.state, row.reason = status, reason
    parent.presentation = nil
  end
  local anomaly = parent.door ~= nil
  local sameRoom = anomaly and sameAnomalyOrigin(parent.scope, ctx)
    or not anomaly and samePresentationRoom(parent.clearScope, ctx)
  if not sameRoom and not (anomaly and parent.loadObserved and ctx.run == parent.scope.run
    and sameMembers(parent.scope, ctx)) then
    return settle("failed", anomaly and "stock_anomaly_presentation_scope_changed" or "stock_guardian_presentation_scope_changed")
  end
  local screens = g.ActiveScreens
  local observed
  if view.button then
    if request.closeObserved then row.handlerObserved = row.handler end
    observed = request.closeObserved and not screens.RunClear and not screens.TraitTrayScreen
      and view.screen.KeepOpen == false and view.tray.KeepOpen == false and not g.HasWaitUntil(row.event)
    if observed then row.screenClosed = true end
  else
    local dialogue = stateFor(ctx.game).dialogue
    if not screens.Dialog and not g.HasWaitUntil(row.event) then
      observed, row.screenClosed = true, true
    elseif dialogue and screens.Dialog == view.screen and dialogue.screen == view.screen
      and dialogue.source == view.subject.source and dialogue.serial > view.subject.serial then
      observed, row.observedLine = true, dialogue.serial
    end
  end
  if observed then
    local world = anomaly and parent.scope.world or ctx.world
    row.observedGeneration, row.observedNight = world.generation, world.night
    row.observedInstance, row.observedMap = world.instance, world.map
    return settle("completed", view.button and "stock_run_clear_closed" or "stock_dialogue_advanced")
  end
  request.polls = (request.polls or 0) + 1
  if request.polls > 900 then
    settle("failed", anomaly and "stock_anomaly_presentation_unconfirmed" or "stock_guardian_presentation_unconfirmed")
  end
end

local function dispatchGuardianPresentation(ctx, action, row)
  local g, view, fields = ctx.g, ctx.presentation, action.fields
  local parent = view.parent
  row.state, row.parentRequest, row.screenInstance = "accepted", fields.parentRequest, fields.screenInstance
  row.event, row.handler, row.id = fields.event, fields.handler, action.id
  row.line, row.sourceId = fields.line, fields.sourceId
  row.purpose, row.doorId, row.destination = fields.purpose, fields.doorId, fields.destination
  row.presentation = fields.presentation
  row.pressed, row.dispatched = false, false
  parent.lastPresentation = view.subject
  local request = { row = row, view = view }
  parent.presentation = request
  local ok, reason = pcall(function()
    g.CancelNotify({ Name = row.event })
    g.NotifyResultsTable[row.event] = action.id or "ContinueText"
    row.dispatched = true
    g.notifyExistingWaiters(row.event)
  end)
  if not ok then
    row.state, row.reason = "failed", reason
    parent.presentation = nil
  end
end

local function remember(out, value, limit)
  out[#out + 1] = value
  if #out > limit then table.remove(out, 1) end
end

local function rememberQuote(state, action, generation)
  local quotes = state.publishedQuotes
  if not quotes then
    quotes = { tokens = {}, records = {}, index = 0 }
    state.publishedQuotes = quotes
  end
  if quotes.records[action.token] then return end
  local index = quotes.index % 128 + 1
  local oldest = quotes.tokens[index]
  if oldest then quotes.records[oldest] = nil end
  quotes.tokens[index], quotes.index = action.token, index
  quotes.records[action.token] = { kind = action.kind, key = action.key, id = action.id or action.fields.targetId,
    generation = generation, wave = action.fields.wave, method = action.fields.method,
    guardianParent = action.fields.guardianParent, guardianActor = action.fields.guardianActor }
end

local function weaponPreDebit(ctx, row)
  local g, screen, world = ctx.g, ctx.screen, ctx.world
  if row.state ~= "failed" or row.kind ~= "craft" or row.generation ~= tostring(world.generation)
    or type(row.reason) ~= "string" or not row.reason:match('WeaponShopLogic[^%d]*510:')
    or not row.reason:find("attempt to index field", 1, true)
    or not row.reason:find("a nil value", 1, true) then return end
  local found
  for _, button in pairs(screen.Components) do
    if button.Data and button.Data.Name == row.key and weaponPurchaseButton(g, screen, button) then
      if found then return end
      found = button
    end
  end
  if not found then return end
  local resource, cost = next(found.Data.Cost)
  if type(resource) ~= "string" or type(cost) ~= "number" or cost <= 0 or next(found.Data.Cost, resource)
    or screen.Components["ResourceIconBacking" .. resource] ~= nil
    or not g.GameState.WeaponsUnlocked or g.GameState.WeaponsUnlocked[row.key]
    or not ctx.run.WeaponsUnlocked or ctx.run.WeaponsUnlocked[row.key]
    or not affordable(g, found.Data.Cost) or not eligible(g, found.Data, found.Data.PurchaseRequirements) then return end
  return { id = found.Id, subject = row.key, handler = "HandleWeaponShopPurchase", resource = resource, cost = cost,
    wallet = g.GetResourceAmount(resource), lifetimeSpent = (g.GameState.LifetimeResourcesSpent or {})[resource] or 0,
    runSpent = (ctx.run.ResourcesSpent or {})[resource] or 0, unlocked = false, runUnlocked = false,
    menuInstance = world.menuInstance, menuCategory = world.menuCategory, generation = world.generation,
    night = world.night, failure = "missing_cost_backing" }
end

local function restoreWeaponShop(state, ctx, facts)
  local g, screen = ctx.g, ctx.screen
  if state.pending or not ctx.run or not ctx.load or not screen or screen.Name ~= "WeaponShop"
    or not ctx.world.hub or not ctx.world.menuInstance or not screen.KeepOpen or screen.Closing
    or not screen.Components or not g.HandleScreenInput or not g.HasWaitUntil or not ctx.game:InputAllowed()
    or not allConnected(ctx.game) then return end
  local event = "ScreenInput" .. screen.Name
  local recovery = state.weaponRepair
  if recovery and recovery.screen == screen and recovery.load == ctx.load then
    local evidence = recovery.evidence
    if ctx.world.menuReady and not g.GameState.WeaponsUnlocked[evidence.subject]
      and not ctx.run.WeaponsUnlocked[evidence.subject] and g.GetResourceAmount(evidence.resource) == evidence.wallet
      and ((g.GameState.LifetimeResourcesSpent or {})[evidence.resource] or 0) == evidence.lifetimeSpent
      and ((ctx.run.ResourcesSpent or {})[evidence.resource] or 0) == evidence.runSpent then
      local row = {}
      for key, value in pairs(evidence) do row[key] = value end
      fact(facts, "stockPreDebit", recovery.request, "restored", row)
    end
    return
  end
  if g.HasWaitUntil(event) then return end
  local source = screen.OpenedFrom
  local map = g.MapState
  if not source or source.OnUsedFunctionName ~= "UseWeaponShop" or not map or not map.ActiveObstacles
    or map.ActiveObstacles[source.ObjectId] ~= source or not g.IdExists({ Id = source.ObjectId })
    or g.IsUseable({ Id = source.ObjectId }) ~= false then return end
  state.weaponRepairAttempted = state.weaponRepairAttempted or {}
  local row = state.acks[#state.acks]
  local evidence = row and not state.weaponRepairAttempted[row.request] and weaponPreDebit(ctx, row)
  if not evidence then return end
  state.weaponRepairAttempted[row.request] = true
  state.weaponRepair = { request = row.request, screen = screen, load = ctx.load, evidence = evidence }
  trackSpend(state, evidence.resource)
  g.thread(function()
    if g.GetTopScreen() ~= screen or g.HasWaitUntil(event) or ctx.game:LoadedRoom(ctx.room) ~= ctx.load
      or g.MapState ~= map or map.ActiveObstacles[source.ObjectId] ~= source then return end
    local closed = pcall(g.HandleScreenInput, screen)
    -- The original UseWeaponShop re-enables this same source when its
    -- stock screen input loop returns normally.
    if closed and not screen.KeepOpen and ctx.game:LoadedRoom(ctx.room) == ctx.load and g.MapState == map
      and map.ActiveObstacles[source.ObjectId] == source and g.IdExists({ Id = source.ObjectId }) then
      g.UseableOn({ Id = source.ObjectId })
    end
  end)
end

local function observe(state, ctx, kind, key, value, detail, identity)
  local stamp = kind .. "/" .. (identity or key)
  local world = ctx.world
  local current = safe(value) .. "/" .. safe(detail)
  if state.observed[stamp] == current then return end
  state.observed[stamp] = current
  local row = { kind = kind, key = key, value = value, generation = world.generation,
    night = world.night, map = world.map, instance = world.instance, dream = world.dream,
    detail = detail }
  state.eventSerial = state.eventSerial + 1
  row.serial = state.eventSerial
  remember(state.events, row, 128)
end

local resourceKeys = {
  "MixerFBoss", "MixerGBoss", "MixerHBoss", "MixerIBoss", "MixerNBoss", "MixerOBoss", "MixerPBoss", "MixerQBoss",
  "HadesSpearPoints", "MixerMythic", "MixerShadow", "PlantFMoly",
  "PlantGLotus", "PlantFNightshade", "PlantNMoss", "PlantChaosThalamus",
}
local upgradeKeys = {
  "WorldUpgradeAltRunDoor", "WorldUpgradeSurfacePenaltyCure", "WorldUpgradeStormStop",
  "WorldUpgradeTimeStop", "WorldUpgradeMorosUnlock", "WorldUpgradeMixerShadow",
  "WorldUpgradeGarden", "WorldUpgradeToolsShop", "WorldUpgradeQuestLog", "WorldUpgradeMarket",
  "WorldUpgradeGiftsShop", "WorldUpgradeBathHouse", "WorldUpgradeTaverna", "WorldUpgradeFishingPoint",
}

local function progress(state, ctx, facts)
  local g, world, run = ctx.g, ctx.world, ctx.run
  local gs = g.GameState
  if not gs then return end
  if config.stageName == "EndingCredits" then
    local profileEnded = gs.ReachedTrueEnding == true
    local history = gs.RunHistory or {}
    local previous = history[#history]
    local spawnPoints = ctx.load and g.GetIds({ Name = "SpawnPoints" }) or {}
    fact(facts, "credits", "EndCredits01", ctx.game.map or "none", {
      currentRoom = run and run.CurrentRoom and run.CurrentRoom.Name,
      spawnPoints = #spawnPoints,
      scrollEndedGeneration = state.creditsScrollGeneration, timerWaitingAtScrollEnd = state.creditsTimerWaiting,
      scrolling = ctx.game.map == "EndCredits01" and g.SessionMapState
        and g.SessionMapState.PauseMusicOnPauseScreen == true or false,
      reachedEnding = profileEnded, playedEnding = run and run.PlayedTrueEnding == true,
      lastRunPlayedEnding = previous and previous.PlayedTrueEnding == true,
      sculpture = gs.WorldUpgrades and gs.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01 == true,
    })
    if ctx.load and ctx.load.name == "I_DeathAreaRestored" then
      for _, name in ipairs({ "NPC_Selene_01", "NPC_Nyx_Story_01" }) do
        for _, id in ipairs(g.GetIdsByType({ Name = name }) or {}) do
          local live = g.ActiveEnemies and g.ActiveEnemies[id]
          fact(facts, "farewell", name, live and "active" or "unregistered", {
            id = id, handler = live and live.OnUsedFunctionName, useable = g.IsUseable({ Id = id }),
            dialogue = live and live.NextInteractLines and live.NextInteractLines.Name,
          })
        end
      end
    end
  end
  local spell = acquiredSpell(ctx)
  if spell then fact(facts, "spell", spell.Name, spell.TraitName, { acquired = true }) end
  if (ctx.load or world.phase == "credits") and state.roomObserved ~= world.generation then
    state.roomObserved = world.generation
    local rowKey = world.map .. "/" .. world.generation
    observe(state, ctx, "room", world.map, "loaded", nil, rowKey)
  end
  local encounter = ctx.encounter
  if encounter then
    if state.encounterObserved ~= encounter then
      state.encounterObserved = encounter
      state.observed["encounter/" .. world.encounter] = nil
    end
    observe(state, ctx, "encounter", world.encounter, world.encounterState, world.wave)
  end
  local child = ctx.guardianChild
  if child then
    if state.guardianChildObserved ~= child then
      state.guardianChildObserved = child
      state.observed["guardianChild/" .. child.Name] = nil
    end
    observe(state, ctx, "guardianChild", child.Name, child.Completed and "complete" or "active", child.CurrentWaveNum)
  end
  for _, row in ipairs(facts) do
    if row.kind == "bossPhase" then
      observe(state, ctx, "bossPhase", row.key, row.value, row.stage,
        world.generation .. "/" .. row.key .. "/" .. row.id)
    elseif row.kind == "arachneReward" then
      observe(state, ctx, "arachneReward", row.name, "spawned", row.key,
        world.generation .. "/" .. row.key)
    end
  end
  local recorded = {}
  for key, value in pairs(gs.Resources or {}) do
    recorded[key] = true
    fact(facts, "resource", key, value)
  end
  if g.GetResourceAmount and gs.Resources then
    for _, key in ipairs(resourceKeys) do
      if not recorded[key] then
        recorded[key] = true
        fact(facts, "resource", key, g.GetResourceAmount(key))
      end
    end
    for _, node in ipairs(g.PickaxePointData and g.PickaxePointData.WeightedOptions or {}) do
      local key = node.ResourceName
      if key and not recorded[key] then
        recorded[key] = true
        fact(facts, "resource", key, g.GetResourceAmount(key))
      end
    end
  end
  for _, key in ipairs(upgradeKeys) do
    local value = gs.WorldUpgrades and gs.WorldUpgrades[key] == true
    fact(facts, "upgrade", key, value == nil and "unknown" or value)
    if value then observe(state, ctx, "upgrade", key, true) end
  end
  for key, value in pairs(gs.TextLinesRecord or {}) do
    if value == true then
      fact(facts, "text", key, true)
      if key == "TrueEndingFinale01" or key == "FatesEpilogue01" then observe(state, ctx, "text", key, true) end
    end
  end
  for _, key in ipairs({ "ReachedTrueEnding", "TyphonDefeatedWithStormStop" }) do
    fact(facts, "flag", key, gs[key] == true)
    if gs[key] then observe(state, ctx, "flag", key, true) end
  end
  local quest = gs.QuestStatus and gs.QuestStatus.QuestRescueFatesTrue
  fact(facts, "quest", "QuestRescueFatesTrue", quest or (gs.QuestStatus and "Locked") or "unknown")
  if quest then observe(state, ctx, "quest", "QuestRescueFatesTrue", quest) end
  fact(facts, "questViewed", "QuestUnlockMoros", gs.QuestsViewed and gs.QuestsViewed.QuestUnlockMoros == true)
  fact(facts, "use", "HadesSpear01", gs.UseRecord and (gs.UseRecord.HadesSpear01 or 0) > 0)
  fact(facts, "trait", "BlockDeathKeepsake", gs.LastAwardTrait == "BlockDeathKeepsake")
  for _, key in ipairs({"ToolPickaxe", "ToolShovel", "ToolFishingRod"}) do
    fact(facts, "unlock", key, gs.WeaponsUnlocked and gs.WeaponsUnlocked[key] == true)
    fact(facts, "runUnlock", key, run and run.WeaponsUnlocked and run.WeaponsUnlocked[key] == true)
  end
  for name in pairs(state.trackedSpend or {}) do
    if gs.LifetimeResourcesSpent then fact(facts, "lifetimeSpent", name, gs.LifetimeResourcesSpent[name] or 0) end
    if run and run.ResourcesSpent then fact(facts, "runSpent", name, run.ResourcesSpent[name] or 0) end
  end
  if run and g.NamedRequirementsData and g.NamedRequirementsData.TrueFatesQuestCanBeCompleted then
    fact(facts, "requirement", "TrueFatesQuestCanBeCompleted", g.IsGameStateEligible(nil,
      { NamedRequirements = { "TrueFatesQuestCanBeCompleted" } }))
  end
  for i, prior in ipairs(run and run.RoomHistory or {}) do
    fact(facts, "roomHistory", tostring(i), prior.Name, { usedBlockDeath = prior.UsedBlockDeath == true })
  end
  for i, prior in ipairs(gs.RunHistory or {}) do
    local route = g.WasUnderworldRun and g.WasUnderworldRun(prior) and "underworld"
      or g.WasSurfaceRun and g.WasSurfaceRun(prior) and "surface" or "unknown"
    fact(facts, "runHistory", tostring(i), prior.Cleared == true, { route = route, dream = prior.IsDreamRun == true,
      ending = prior.PlayedTrueEnding == true })
  end
end

function Campaign.write(report, game)
  local g = rom.game
  local scope = isolated(game, g)
  if not scope then return end
  local state = stateFor(game)
  if not state.exitRetryUpgrade then
    -- Older Campaign adapters used this exact reason only before sending Use.
    -- Keep their terminal row and allow the existing live door to receive a
    -- new token on the same world.
    state.exitRetryUpgrade = true
    for _, row in ipairs(state.acks) do
      if row.kind == "exit" and row.state == "failed" and row.reason == "stock_target_unreachable" and row.pressed == nil then
        state.retryToken = row.token
      end
    end
  end
  installObservers(state, g, game)
  local ctx = worldFor(game, g)
  local facts = refresh(state, ctx)
  if scope == "campaign" then restoreWeaponShop(state, ctx, facts) end
  local anomaly = state.anomalyExit
  if anomaly and anomaly.presentation then
    local ok, reason = pcall(pumpGuardianPresentation, anomaly, ctx)
    if not ok then
      anomaly.presentation.row.state, anomaly.presentation.row.reason = "failed", reason
      anomaly.presentation = nil
    end
  end
  if state.pending then
    local parent = state.pending
    if parent.presentation then
      local ok, reason = pcall(pumpGuardianPresentation, parent, ctx)
      if not ok then
        parent.presentation.row.state, parent.presentation.row.reason = "failed", reason
        parent.presentation = nil
      end
    end
    if not parent.presentation then
      local ok, reason = pcall(pump, state, ctx)
      if not ok then finish(state, parent, "failed", reason) end
    end
  end
  if scope == "campaign" then progress(state, ctx, facts) end
  if scope == "cauldron" and ctx.world.scoped then
    local profile, run = g.GameState, ctx.run
    ctx.world.completedRuns = profile.CompletedRunsCache
    ctx.world.historyCount = #profile.RunHistory
    for _, row in ipairs(profile.H2TStagePrerequisites or {}) do
      if row.kind == "resource" then
        fact(facts, "resource", row.key, g.GetResourceAmount(row.key),
          { lifetimeSpent = profile.LifetimeResourcesSpent[row.key] or 0, runSpent = run.ResourcesSpent[row.key] or 0 })
      end
    end
    local entry = g.EncounterData and g.EncounterData.OpeningGeneratedN
    for _, event in ipairs(entry and entry.UnthreadedEvents or {}) do
      if event.FunctionName == "AddTraitToHeroSource" and event.Args and event.Args.TraitName == "SurfacePenalty" then
        fact(facts, "eligibility", "OpeningGeneratedN.SurfacePenalty", eligible(g, event, event.GameStateRequirements))
      end
    end
    for _, key in ipairs(upgradeKeys) do
      fact(facts, "upgrade", key, profile.WorldUpgrades[key] == true,
        { added = profile.WorldUpgradesAdded[key] == true, run = run.WorldUpgradesAdded[key] == true })
    end
  end
  line(report, scope .. "World=1", ctx.world)
  for _, action in pairs(state.offers) do
    if (not state.pending or action.fields.parentRequest == state.pending.row.request) and not action.spent then
      local fields = { kind = action.kind, key = action.key, id = action.id }
      for key, value in pairs(action.fields) do fields[key] = value end
      rememberQuote(state, action, ctx.world.generation)
      line(report, scope .. "Offer=" .. action.token, fields)
    end
  end
  for _, row in ipairs(facts) do line(report, scope .. "Fact=" .. row.kind, row) end
  for _, row in ipairs(state.acks) do line(report, scope .. "Ack=" .. row.request, row) end
  for _, row in ipairs(state.events) do line(report, scope .. "Event=" .. row.serial, row) end
end

local function validToken(value)
  return type(value) == "string" and #value > 0 and #value <= 64 and value:match("^[%w_.-]+$")
end

function Campaign.submit(game, verb, words)
  local g = rom.game
  local scope = isolated(game, g)
  if not scope or verb ~= scope then return nil, "disposable " .. (verb == "guardian" and "Guardian" or "Campaign") .. " authority required" end
  local id, generation, token = words[3], words[4], words[5]
  if #words ~= 5 or words[1] ~= "env" or words[2] ~= verb or not validToken(id)
    or not validToken(generation) or not validToken(token) then return nil, "invalid " .. scope .. " arguments" end
  local state = stateFor(game)
  installObservers(state, g, game)
  local old = state.requests[id]
  if old then
    if old.generation ~= generation or old.token ~= token then return nil, "campaign request id already used" end
    if old.state == "rejected" or old.state == "failed" then return nil, old.reason end
    return id
  end
  local issued = state.byToken[token]
  local quote = state.publishedQuotes and state.publishedQuotes.records[token]
  local identity = quote or issued
  local row = { request = id, generation = generation, token = token, kind = identity and identity.kind or "unknown",
    key = identity and identity.key or "unknown", state = "rejected",
    guardianParent = quote and quote.guardianParent, guardianActor = quote and quote.guardianActor,
    survivorSeat = issued and issued.fields.survivorSeat, survivorActor = issued and issued.fields.survivorActor,
    zeroCosts = issued and issued.fields.zeroCosts }
  state.requests[id] = row
  remember(state.acks, row, 32)
  local ctx = worldFor(game, g)
  refresh(state, ctx)
  local current = state.byToken[token]
  local continuation = ctx.presentation and current and current.fields.parentRequest
    and current.subject == ctx.presentation.subject
  local busy = state.pending and not continuation
  if busy or generation ~= tostring(ctx.world.generation) or not issued or not current or current.spent
    or (current.fields.method == "encounter" or current.fields.method == "guardianKill"
      or current.fields.clearFallback or current.fields.mode == "directCocoon"
      or current.fields.mode == "chronosHit"
      or current.fields.handler == tradeDeclineHandler
      or current.fields.purpose == "anomalyExit"
      or current.fields.purpose == "chaosTrialPick"
      or current.fields.lootNavigation == "stock_use"
      or current.fields.doorNavigation == "stock_exit"
      or current.fields.guardianParent or current.fields.requiredUseRetryFor or current.fields.survivorExitRetryFor) and not quote
    or scope ~= "campaign" and (not ctx.world.scoped or not quote) then
    row.reason = busy and "request_busy" or "offer_stale_or_unavailable"
    row.dispatched, row.pressed = false, false
    row.workerStarted, row.workerPending, row.workerInFlight = 0, 0, 0
    if quote then
      row.quotedGeneration, row.quotedId = quote.generation, quote.id
      row.quotedWave, row.quotedMethod = quote.wave, quote.method
    end
    return nil, row.reason
  end
  if continuation then
    current.spent, current.spentRequest = true, id
    dispatchGuardianPresentation(ctx, current, row)
    return id
  end
  local request = { row = row }
  current.spent, current.spentRequest, state.pending, row.state = true, id, request, "accepted"
  if current.fields.godLoot then row.purpose, row.godLoot = current.fields.purpose, true end
  if current.fields.trialLoot then row.purpose, row.trialLoot = current.fields.purpose, true end
  if current.fields.lootNavigation == "stock_use" then
    local fields = current.fields
    row.lootNavigation, row.dispatched, row.pressed = fields.lootNavigation, false, false
    row.useSeat, row.useActor = fields.useSeat, fields.useActor
    row.lootOwnerSeat, row.lootOwnerActor = fields.lootOwnerSeat, fields.lootOwnerActor
    row.purpose, row.healthRecovery = fields.purpose, fields.healthRecovery
    row.healthSeat, row.healthActor = fields.healthSeat, fields.healthActor
    row.stockRange, row.stockOffsetY = fields.stockRange, fields.stockOffsetY
    row.requiredUseRoot = fields.requiredUseRoot
    state.trialUseVisit = { load = ctx.load, subject = current.subject, request = id }
  end
  if current.fields.doorNavigation == "stock_exit" then
    local fields = current.fields
    row.purpose, row.doorNavigation, row.dispatched, row.pressed = fields.purpose, fields.doorNavigation, false, false
    row.useSeat, row.useActor = fields.useSeat, fields.useActor
    row.stockRange, row.stockOffsetY = fields.stockRange, fields.stockOffsetY
    row.exitRetryFor, row.exitRetryRoot = fields.exitRetryFor, fields.exitRetryRoot
    state.chaosDoorVisit = { load = ctx.load, subject = current.subject, request = id }
  end
  if current.fields.requiredLootRetry then
    row.requiredLootRetry = current.fields.requiredLootRetry
    if current.fields.healthRecovery then
      state.healthPickupRecovery.directRequest = id
    elseif current.fields.lootNavigation == "stock_use" then
      state.requiredLootRecovery.directRequest = id
    else
      state.requiredLootRecovery.retryRequest = id
    end
  end
  if current.fields.npcNavigation == "stock_use" then
    row.npcNavigation, row.pressed, row.dispatched = "stock_use", false, false
    row.npcRecovery = current.fields.npcRecovery
    state.directDialogueVisit = { load = ctx.load, subject = current.subject, dialogue = current.key, request = id }
  end
  if current.fields.requiredUseRetryFor then
    row.requiredUseRetryFor = current.fields.requiredUseRetryFor
    if current.fields.npcNavigationRevision then
      if current.fields.npcNavigation == "stock_use" then
        row.requiredUseRoot = current.fields.requiredUseRoot
        state.requiredDialogueRecovery.directRequest = id
      else
        state.requiredDialogueRecovery.retryRequest = id
      end
    else
      row.survivorNavigation, row.requiredUseRoot = current.fields.survivorNavigation, current.fields.requiredUseRoot
      if row.requiredUseRoot then state.survivorPickupRecovery.directRequest = id
      else state.survivorPickupRecovery.retryRequest = id end
    end
  end
  if current.fields.survivorExitRetryFor then
    row.survivorExitRetryFor, row.survivorNavigation = current.fields.survivorExitRetryFor, current.fields.survivorNavigation
    state.survivorExitRecovery.dispatchedRequest = id
  end
  local ok, success, result = pcall(execute, state, ctx, current, request)
  if not ok then
    finish(state, request, "failed", success)
  elseif success ~= nil then
    finish(state, request, success and "completed" or "failed", result)
  end
  return id
end

return Campaign
