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

return Guardian
