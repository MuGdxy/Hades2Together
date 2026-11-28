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

function Guardian.encounter(stock, room, encounter)
  if encounter == room.Encounter then return true end
  for _, boss in pairs(stock.ActiveEnemies) do
    if boss.IsBoss and not boss.IsDead and boss.Name == room.Encounter.WipeEnemiesOnKill
      and boss.SpawnedEncounter == encounter then return true end
  end
  return false
end

return Guardian
