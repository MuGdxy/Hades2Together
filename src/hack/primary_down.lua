-- Keep stock CurrentRun.Hero attached for encounters, rewards, and exit
-- presentations. IsDead and HandlingDeath belong to the original death loop.
local HubRoom = import("hack/hub_room.lua")
local Session = import("protocol/session.lua")
local Guest = import("hack/guest_input.lua")
local SeatContext = import("hack/seat_context.lua")
local Down = {}

-- The primary hero table, also inside a task running for a guest seat (seat
-- context, D047): there CurrentRun.Hero is that seat's hero.
local function primaryHero(game, stock)
  if type(game.PrimaryHero) == "function" then return game:PrimaryHero() end
  return stock.CurrentRun and stock.CurrentRun.Hero
end

function Down.active(game, stock, hero)
  local down, run = game.primaryDown, stock.CurrentRun
  if down and down.session == game.session and down.run == run and primaryHero(game, stock) == down.hero
    and (hero == nil or hero == down.hero) and not down.hero.IsDead
    and not (stock.SessionMapState and stock.SessionMapState.HandlingDeath)
    and not stock.CurrentHubRoom then
    return down
  end
end

local function world(game, stock)
  if not game.session or not Session.isAuthority(game.session) or stock.CurrentHubRoom then return end
  local _, room, hero, generation = game:InputOwner()
  local load = room and not HubRoom.isMap(stock, room.Name) and game:LoadedRoom(room)
  if load and hero and not hero.IsDead and not load.mapState.HandlingDeath
    and stock.IdExists({ Id = hero.ObjectId }) then
    return load, hero, generation
  end
end

local function survivor(game, stock, seat, connected)
  local slot = game.session.slots[seat]
  local state = slot and Guest.states(game)[seat]
  if not state or state.session ~= game.session or state.slot ~= slot then return end
  if connected and (not slot.connected or not state.ready
    or state.connectionGeneration ~= (slot.connectionGeneration or 1)) then return end
  local actor = game:BoundGuestUnit(seat)
  if actor and not actor.IsDead and type(actor.Health) == "number" and actor.Health > 0
    and stock.IsAlive({ Id = actor.ObjectId }) == true then
    return actor, slot
  end
end

local function anySurvivor(game, stock, connected)
  for _, seat in ipairs(Guest.seats(game.hostSeat, game.session.slots)) do
    local actor = survivor(game, stock, seat, connected)
    if actor then return actor end
  end
end

function Down.connectedSurvivor(game, stock, load, seat)
  local down = Down.active(game, stock)
  if not down or down.wipeQueued or down.room ~= load.room
    or down.generation ~= load.generation or down.mapState ~= load.mapState then return end
  for _, candidate in ipairs(Guest.seats(game.hostSeat, game.session.slots)) do
    if not seat or seat == candidate then
      local actor, slot = survivor(game, stock, candidate, true)
      if actor then return actor, slot, candidate end
    end
  end
end

local function begin(game, stock, load, hero, args)
  game.primaryDown = { session = game.session, run = stock.CurrentRun, hero = hero,
    room = load.room, generation = load.generation, mapState = load.mapState, lethal = args }
  hero.Health = 0
  if stock.FrameState then stock.FrameState.RequestUpdateHealthUI = true end
  if stock.Stop then stock.Stop({ Id = hero.ObjectId, StopRotation = true }) end
end

function Down.stage(game, stock, stageName)
  local load, hero = world(game, stock)
  if not load or load.name ~= stageName or not load.room.H2TStageEmptyRoom or Down.active(game, stock)
    or not anySurvivor(game, stock, true) then return false, "primary or survivor not ready" end
  begin(game, stock, load, hero, {})
  return true
end

function Down.kill(game, stock, original, victim, args, ...)
  local run = stock.CurrentRun
  -- A guest seat hero killed in its own context: retail Kill would take it for
  -- "the hero" and run the death loop (KillHero). A guest seat goes down as it
  -- does without the seat context: retail Kill with the primary as
  -- CurrentRun.Hero (the unit dies; D026 brings the seat back with 1 HP in
  -- the next room, hack/guest_transition.lua).
  local primary = primaryHero(game, stock)
  if run and victim and primary and victim ~= primary and victim == run.Hero then
    return SeatContext.scoped(game:SeatContext(), run, primary, Down.kill, game, stock, original, victim, args, ...)
  end
  local ordinary = args and args.Killed == true and not args.IgnoreLastStand
    and not (stock.SessionMapState and stock.SessionMapState.CauseOfDeathOverride)
  if ordinary and run and victim and victim == run.Hero and victim.Health == 0 then
    if Down.active(game, stock, victim) then return end
    local load, hero = world(game, stock)
    if load and victim == hero and not run.Cleared and not run.PlayedTrueEnding and not run.IsDreamRun
      and anySurvivor(game, stock) then
      begin(game, stock, load, hero, args)
      return
    end
  end
  return original(victim, args, ...)
end

function Down.killHero(game, stock, original, victim, ...)
  if stock.CurrentRun and victim == primaryHero(game, stock) then
    game.primaryDown = nil
  end
  return original(victim, ...)
end

function Down.health(game, stock, original, victim, ...)
  if victim and Down.active(game, stock, victim) then return end
  return original(victim, ...)
end

function Down.damage(game, stock, original, victim, args, ...)
  if args and (args.IgnoreLastStand or (stock.SessionMapState and stock.SessionMapState.CauseOfDeathOverride)) then
    return original(victim, args, ...)
  end
  return Down.health(game, stock, original, victim, args, ...)
end

function Down.target(game, stock, original, enemy, ...)
  local id = original(enemy, ...)
  local down = Down.active(game, stock)
  if down and id == down.hero.ObjectId and enemy and stock.ActiveEnemies
    and stock.ActiveEnemies[enemy.ObjectId] == enemy then
    local candidates = {}
    for _, seat in ipairs(Guest.seats(game.hostSeat, game.session.slots)) do
      local actor = survivor(game, stock, seat)
      if actor then candidates[#candidates + 1] = actor.ObjectId end
    end
    if #candidates > 0 then
      local closest = stock.GetClosest({ Id = enemy.ObjectId, DestinationIds = candidates })
      if closest and closest > 0 then return closest end
    end
  end
  return id
end

function Down.heroSetup(game, stock, room)
  local down = Down.active(game, stock)
  local map = stock.SessionMapState
  local generation = stock.SessionState and stock.SessionState.MapLoads
  if not down or not room or room ~= down.run.CurrentRoom or HubRoom.isMap(stock, room.Name)
    or not map or map.DeferredObstacleInitializationFinished ~= true or map == down.mapState
    or not generation or generation <= down.generation or not down.hero.ObjectId
    or not stock.IdExists({ Id = down.hero.ObjectId }) then return end

  down.setup = { room = room, mapState = map, generation = generation, id = down.hero.ObjectId }
  Down.confirm(game, stock)
end

function Down.confirm(game, stock)
  local down = Down.active(game, stock)
  local setup = down and down.setup
  local load = setup and game:LoadedRoom(setup.room)
  if not load or load.mapState ~= setup.mapState or load.generation ~= setup.generation
    or down.hero.ObjectId ~= setup.id then return end

  if setup.room ~= down.room and down.room.Leaving then
    game.primaryDown = nil
    down.hero.Health = 1
    if stock.FrameState then stock.FrameState.RequestUpdateHealthUI = true end
  elseif setup.room == down.room then
    down.mapState, down.generation = setup.mapState, setup.generation
    down.hero.Health = 0
  end
  down.setup = nil
end

function Down.update(game, stock)
  local down = Down.active(game, stock)
  if not down then
    game.primaryDown = nil
    return
  end
  local load, hero = world(game, stock)
  if not load or load.room ~= down.room or load.mapState ~= down.mapState then return end
  hero.Health = 0
  if not down.wipeQueued and not (down.usePending and down.usePending.InUse) and not anySurvivor(game, stock) then
    down.wipeQueued = true
    stock.thread(function()
      if Down.active(game, stock) ~= down then return end
      if world(game, stock) ~= load or anySurvivor(game, stock) then
        down.wipeQueued = nil
        return
      end
      -- Bypass the down interception once. Stock Kill still owns effects,
      -- trajectory into KillHero, and the ordinary return presentation.
      game.primaryDownHooks.Kill(hero, down.lethal)
    end)
  end
end

local useDistance = 150

local function offeredDoor(stock, target)
  if target.InUse then return false, "stock_object_busy" end
  if not target.ReadyToUse then return false, "stock_door_not_ready" end
  if not target.Room then return false, "stock_door_destination_unavailable" end
  if not stock.CheckRoomExitsReady(stock.CurrentRun.CurrentRoom) then return false, "stock_room_exits_locked" end
  if stock.CheckSpecialDoorRequirement(target) ~= nil then return false, "stock_special_door_locked" end
  for _, event in ipairs(target.OnUseEvents or {}) do
    if event.FunctionName == "AttemptUseDoor" then return true end
  end
  return false, "stock_door_handler_unsupported"
end

local function scyllaPearl(stock, id, object)
  local run, map = stock.CurrentRun, stock.MapState
  local room = run.CurrentRoom
  local encounter = room.Encounter
  return not run.IsDreamRun and encounter and encounter.Completed == true
    and (room.Name == "G_Boss01" and encounter.Name == "BossScylla01"
      or room.Name == "G_Boss02" and encounter.Name == "BossScylla02")
    and object.Name == "MixerGBossDrop" and object.AddResources and object.AddResources.MixerGBoss == 1
    and map.ActiveObstacles and map.ActiveObstacles[id] == object and type(stock.UseScyllaPearl) == "function"
end

local function spellDrop(stock, id, object)
  local run, map = stock.CurrentRun, stock.MapState
  local encounter = run.CurrentRoom.Encounter
  return not run.IsDreamRun and encounter and encounter.Completed == true
    and object.Name == "SpellDrop" and not object.RespawnAfterUse and not object.RotateAfterUse
    and not object.Purchased and not object.BoughtFromShop
    and (map.ActiveObstacles and map.ActiveObstacles[id] == object
      or stock.LootObjects and stock.LootObjects[id] == object)
    and type(stock.OpenSpellScreen) == "function"
    and not (stock.HeroHasTrait and stock.HeroHasTrait("SuitHexAspect"))
end

local function eachUseTarget(stock, consider, reject, campaign)
  local map = stock.MapState
  for id, door in pairs(map.OfferedExitDoors or {}) do
    local ready, reason = offeredDoor(stock, door)
    if ready then consider(id, door, "AttemptUseDoor")
    elseif reject then reject(id, door, "AttemptUseDoor", reason) end
  end
  for id, object in pairs(map.RoomRequiredObjects or {}) do
    local handler = object.OnUsedFunctionName
    if handler ~= "UseLoot" and handler ~= "UseConsumableItem" and handler ~= "UseHealthFountain"
      and not (campaign and (handler == "UseScyllaPearl" and scyllaPearl(stock, id, object)
        or handler == "OpenSpellScreen" and spellDrop(stock, id, object))) then
      if reject then reject(id, object, handler, "stock_required_handler_unsupported") end
    elseif object.RoomRequiredGameStateRequirements
      and not stock.IsGameStateEligible(object, object.RoomRequiredGameStateRequirements) then
      if reject then reject(id, object, handler, "stock_required_use_locked") end
    else
      consider(id, object, handler)
    end
  end
end

local function zeroResourceCosts(stock, costs)
  if costs == nil then return end
  if type(costs) ~= "table" then return nil, "stock_resource_cost_invalid" end
  local zero, paid = {}
  for name, amount in pairs(costs) do
    if type(name) ~= "string" or not name:match("^[%w_]+$")
      or stock.ResourceData and not stock.ResourceData[name]
      or type(amount) ~= "number" or amount < 0 or amount >= math.huge or amount ~= amount then
      return nil, "stock_resource_cost_invalid"
    end
    if amount > 0 then paid = true end
    zero[#zero + 1] = name .. "/0"
  end
  if paid then return nil, "stock_resource_cost_paid" end
  if not stock.HasResources or stock.HasResources(costs) ~= true then return nil, "stock_resource_requirements_locked" end
  if #zero == 0 then return end
  table.sort(zero)
  return table.concat(zero, "+")
end

function Down.campaignUseTargets(stock)
  local targets, blocked = {}, {}
  local room = stock.CurrentRun.CurrentRoom
  local enemiesBlock
  if not room.AlwaysAllowLootInteraction then
    for _, enemy in pairs(stock.ActiveEnemies or {}) do
      if enemy.BlocksLootInteraction then enemiesBlock = true break end
    end
  end
  local function reject(id, object, handler, reason)
    blocked[id] = { object = object, handler = handler, reason = reason }
  end
  local function check(id, object, handler)
    if object.ObjectId ~= id then return "stock_object_identity_changed" end
    if object.IsDead or not stock.IdExists({ Id = id }) then return "stock_object_unavailable" end
    if object.InUse or object.BlockUse then return "stock_object_busy" end
    if object.AutoActivate then return "stock_object_automatic" end
    if not stock.IsUseable({ Id = id }) then return "stock_object_disabled" end
    if object.OnUsedGameStateRequirements and not stock.IsGameStateEligible(object, object.OnUsedGameStateRequirements) then
      return "stock_use_requirements_locked"
    end
    if enemiesBlock and (handler == "UseLoot" or handler == "UseScyllaPearl"
      or handler == "OpenSpellScreen" or object.EnemiesBlockInteraction) then
      return "stock_hostiles_block_use"
    end
    if object.PurchaseRequirements and not stock.IsGameStateEligible(object, object.PurchaseRequirements) then
      return "stock_purchase_requirements_locked"
    end
    if handler == "AttemptUseDoor" then
      if type(object.Room.Name) ~= "string" or object.ReturnToPreviousRoom or object.ReturnToPreviousRoomName then
        return "stock_door_not_assigned"
      end
      if object.EncounterCost or object.HealthCost or object.SkipUnlock then return "stock_door_special_cost" end
      local assigned
      for _, event in ipairs(object.OnUseEvents) do
        local ready = not event.GameStateRequirements or stock.IsGameStateEligible(event, event.GameStateRequirements, {})
        if ready and event.FunctionName == handler then assigned = true break end
        if ready and event.BreakIfPlayed then break end
      end
      if not assigned then return "stock_door_event_locked" end
    end
  end
  eachUseTarget(stock, function(id, object, handler)
    local reason = check(id, object, handler)
    if reason then return reject(id, object, handler, reason) end
    local zeroCosts, costReason = zeroResourceCosts(stock, object.ResourceCosts)
    if costReason then return reject(id, object, handler, costReason) end
    if handler == "UseScyllaPearl" or handler == "OpenSpellScreen" then
      local _, baseCostReason = zeroResourceCosts(stock, object.BaseResourceCosts)
      if baseCostReason then return reject(id, object, handler, baseCostReason) end
    end
    targets[id] = { object = object, handler = handler, zeroCosts = zeroCosts }
  end, reject, true)
  return targets, useDistance, blocked
end

local function targetFor(stock, actor, targetId, campaign)
  local best, distance = nil, useDistance
  local function consider(id, target)
    if (not targetId or targetId == id) and target.ObjectId == id and not target.IsDead
      and stock.IdExists({ Id = id }) and stock.IsUseable({ Id = id }) then
      local d = stock.GetDistance({ Id = actor.ObjectId, DestinationId = id })
      if type(d) == "number" and d >= 0 and d <= distance and (d ~= distance or not best or id < best.ObjectId) then
        best, distance = target, d
      end
    end
  end
  eachUseTarget(stock, consider, nil, campaign)
  return best
end

local function dispatch(stock, target, actor)
  -- The stock OnUsed callback dispatches these original events and handler
  -- for the host's target. The secondary native lane has no Use mapping.
  local id = target.ObjectId
  if not target.ManualRecordUse then stock.RecordUse(id, target.Name) end
  if stock.SessionMapState.SprintActive and stock.SessionMapState.WaitUntilAutoSprintInput then
    stock.EndAutoSprint({ Halt = true, EndWeapon = true })
  end
  stock.RunEventsGeneric(target.OnUseEvents, target)
  if target.DisableOnUse then stock.UseableOff({ Id = id }) end
  if target.UseSound then stock.PlaySound({ Name = target.UseSound, Id = id }) end
  if target.ShakeSelf then stock.Shake({ Id = id, Distance = 2, Speed = 300, Duration = 0.15 }) end
  if target.OnUsedVoiceLines then stock.thread(stock.PlayVoiceLines, target.OnUsedVoiceLines, true) end
  if target.OnUsedGlobalVoiceLines then
    stock.thread(stock.PlayVoiceLines, stock.GlobalVoiceLines[target.OnUsedGlobalVoiceLines], true)
  end
  if target.OnUsedFunctionName then
    stock.CallFunctionName(target.OnUsedFunctionName, target, target.OnUsedFunctionArgs, actor)
  end
  if target.NotifyName then stock.notifyExistingWaiters(target.NotifyName) end
end

function Down.use(game, stock, seat, targetId, authorize)
  local down = Down.active(game, stock)
  local load = down and world(game, stock)
  if not load or load.room ~= down.room or load.mapState ~= down.mapState or down.usePending
    or down.wipeQueued or not game:InputAllowed() then return false, "downed primary room unavailable" end
  local actor, slot = survivor(game, stock, seat, true)
  if not actor then return false, "living connected survivor required" end

  if authorize then
    if down.hero.Health ~= 0 then return false, "primary down health unconfirmed" end
  else
    down.hero.Health = 0
  end
  local target = targetFor(stock, actor, targetId, authorize ~= nil)
  if not target or (target.OnUsedGameStateRequirements
    and not stock.IsGameStateEligible(target, target.OnUsedGameStateRequirements)) then
    return false, "no eligible exit or required pickup in reach"
  end
  local generation = slot.connectionGeneration or 1
  down.usePending = target
  local scheduled, failure = pcall(stock.thread, function()
    local ok, err = pcall(function()
      if Down.active(game, stock) ~= down or world(game, stock) ~= load then return end
      local current, member = survivor(game, stock, seat, true)
      if actor == current and slot == member and generation == (slot.connectionGeneration or 1)
        and game:InputAllowed() and targetFor(stock, actor, target.ObjectId, authorize ~= nil) == target
        and (not target.OnUsedGameStateRequirements
          or stock.IsGameStateEligible(target, target.OnUsedGameStateRequirements))
        and (not authorize or authorize(target, actor)) then
        dispatch(stock, target, actor)
      end
    end)
    down.usePending = nil
    if not ok then error(err, 0) end
  end)
  if not scheduled then
    down.usePending = nil
    return false, "stock use scheduling failed: " .. tostring(failure)
  end
  return true
end

function Down.choose(game, stock, seat, direction)
  local down = Down.active(game, stock)
  local screen = stock.ScreenAnchors and stock.ScreenAnchors.ChoiceScreen
  if not down or not down.usePending or not screen or screen.Source ~= down.usePending
    or not screen.KeepOpen or screen.ChoiceMade or stock.GetTopScreen() ~= screen
    or not game:InputAllowed() or not survivor(game, stock, seat, true) then return end
  local event = "ScreenInput" .. screen.Name
  if not stock.HasWaitUntil(event) then return end
  local buttons = screen.UpgradeButtons or {}
  local focused = stock.GetUseTargetId({})
  local index = 1
  for i, button in ipairs(buttons) do
    if button.Id == focused then index = i; break end
  end
  if direction < 0 then index = math.max(1, index - 1) end
  if direction > 0 then index = math.min(#buttons, index + 1) end
  local button = buttons[index]
  if not button or button.OnPressedFunctionName ~= "HandleUpgradeChoiceSelection"
    or not stock.IsUseable({ Id = button.Id }) then return end
  if direction ~= 0 then
    stock.TeleportCursor({ DestinationId = button.Id, ForceUseCheck = true })
  else
    stock.CancelNotify({ Name = event })
    stock.NotifyResultsTable[event] = button.Id
    stock.notifyExistingWaiters(event)
  end
  return true
end

return Down
