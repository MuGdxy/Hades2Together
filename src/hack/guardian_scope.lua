local Guardian = {}

function Guardian.configuration(options)
  local guardian = options and options.stageGuardian
  if options and options.stageName == "Guardian" and options.stagePlayerSeats
    and not options.stageWorldId and type(guardian) == "table"
    and type(guardian.name) == "string" and type(guardian.encounter) == "string" then
    return guardian
  end
end

function Guardian.room(options, stock, load, generation)
  local guardian = Guardian.configuration(options)
  local run = stock.CurrentRun
  local room = load and load.room
  local encounter = room and room.Encounter
  return guardian ~= nil and run ~= nil and room ~= nil and room == run.CurrentRoom and not stock.CurrentHubRoom
    and not room.Leaving and load.name == options.stageMap and room.Name == load.name
    and load.generation == generation and stock.SessionState and stock.SessionState.MapLoads == generation
    and load.mapState and load.mapState == stock.SessionMapState
    and load.mapState.DeferredObstacleInitializationFinished == true and not load.mapState.HandlingDeath
    and room.H2TGuardianVariant == guardian.name
    and encounter and encounter.Name == guardian.encounter and encounter.EncounterType == "Boss"
    and type(stock.GetConfigOptionValue) == "function"
    and stock.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false
end

function Guardian.spawnOwner(stock, room, encounter)
  local parent = room.Encounter
  if not parent or not encounter or encounter == parent or parent.EncounterType ~= "Boss"
    or not parent.InProgress or parent.Completed then return end
  -- Stock AI keeps the exact child encounter table until its completion.
  for id, boss in pairs(stock.ActiveEnemies) do
    if type(id) == "number" and id > 0 and type(boss) == "table" and boss.ObjectId == id and boss.IsBoss and not boss.IsDead
      and boss.Name == parent.WipeEnemiesOnKill and boss.SpawnedEncounter == encounter
      and stock.IdExists({ Id = id }) == true and stock.IsAlive({ Id = id }) == true then return boss end
  end
end

-- SpawnRoomReward calls the authored post-reward hook with its own option table.
-- GiveRandomConsumables passes that same table through to CreateConsumableItem.
function Guardian.observeTyphonReward(state, stock, name, source, args, cost, spawn)
  local run, profile, map = stock.CurrentRun, stock.GameState, stock.MapState
  local room = run and run.CurrentRoom
  if not room or room.H2TGuardianVariant ~= "Typhon" or not profile or not map then return end
  local visit = state.typhonReward
  if name == "CheckTyphonReward" then
    local data = stock.RoomData[room.Name] or room
    if source == room and data.OnRoomRewardSpawnedFunctionName == name and data.OnRoomRewardSpawnedFunctionArgs == args
      and type(args) == "table" and type(args.LootOptions) == "table"
      and profile.WorldUpgradesAdded.WorldUpgradeStormStop and not profile.TyphonDefeatedWithStormStop then
      state.typhonReward = { run = run, room = room, map = map, options = args.LootOptions, active = true }
    end
  elseif visit and visit.active and visit.run == run and visit.room == room and visit.map == map then
    if name == "CreateConsumableItem" and args == "MixerMythicDrop" and cost == 0
      and type(source) == "number" and spawn and spawn.LootOptions == visit.options then
      visit.id = source
    elseif name == "CheckTyphonRewardReturned" and source == room and args and args.LootOptions == visit.options then
      visit.active = false
      local item = visit.id and map.RoomRequiredObjects and map.RoomRequiredObjects[visit.id]
      if item and item.Name == "MixerMythicDrop" and item.ObjectId == visit.id and item.CanDuplicate == false
        and map.ActiveObstacles[visit.id] == item and profile.TyphonDefeatedWithStormStop == true then
        visit.object = item
      end
    end
  end
end

function Guardian.typhonReward(state, ctx)
  local visit = state.typhonReward
  if visit and visit.run == ctx.run and visit.room == ctx.room and visit.map == ctx.g.MapState then return visit.object end
end

return Guardian
