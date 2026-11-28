-- Isolated Campaign authority and text API, with the installed retail buffer code.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
local Campaign = dofile("tools/stages/campaign-actions.lua")
local Game = import("hack/game.lua")
local Session = import("protocol/session.lua")

local retailPath = assert(arg[1], "pass the installed Hades II Content/Scripts directory")
local function retail(name)
  local file = assert(io.open(retailPath .. "/" .. name .. ".lua", "r"))
  local source = file:read("*a")
  file:close()
  return source
end
local function contains(source, fragment)
  assert(source:find(fragment, 1, true), "missing retail source: " .. fragment)
end

local combat = retail("CombatLogic")
local bufferStart = assert(combat:find("function ProcessHealthBuffer(", 1, true))
local bufferEnd = assert(combat:find("function DoEnemyHealthBuffered(", bufferStart, true))
contains(combat, "local healthProtected = ProcessHealthBuffer( victim, triggerArgs )")
contains(combat, "if not healthProtected then")
contains(combat, "victim.Health = victim.Health - triggerArgs.DamageAmount")
contains(combat, "CallFunctionName( victim.OnDeathFunctionName, victim, victim.OnDeathFunctionArgs )")
contains(retail("EnemyData_Guard"), 'InheritFrom = { "Elite", "Guard" }')
contains(retail("EnemyData_Guard"), "HealthBuffer = 80")
contains(retail("EnemyData_Radiator"), 'InheritFrom = { "Elite", "Radiator" }')
contains(retail("EnemyData_Radiator"), "HealthBuffer = 85")
contains(retail("EnemyData_Screamer"), 'OnDamagedFunctionName = "SurroundAIRetaliate"')
contains(retail("EnemyData_Screamer"), "HealthBuffer = 190")
contains(retail("EnemyAILogic"), "enemy.DoSurroundAIRetaliate = true")
contains(retail("EnemyData"), "OnDamagedFireProjectiles =")
contains(retail("EncounterData"), "WaveRequiredRemainingCount = 1")
contains(retail("EncounterLogic"), "encounter.ActiveSpawns[newEnemy.ObjectId] = true")
contains(retail("EncounterLogic"), "newEnemy.Encounter = encounter")
contains(retail("RoomLogic"), 'unit.HitShields = GetNumShrineUpgrades( "EnemyShieldShrineUpgrade" )')

local function fixture()
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 1, Health = 30 }
  local encounter = { Name = "GeneratedF", EncounterType = "Default", Generated = true, CurrentWaveNum = 2,
    InProgress = true, ActiveSpawns = {} }
  local concurrent = { Name = "Concurrent", EncounterType = "Boss", CurrentWaveNum = 2,
    InProgress = true, WipeEnemiesOnKill = "Hecate" }
  local room = { Name = "F_Combat17", Encounter = encounter, ActiveEncounters = { encounter, concurrent }, Kills = {} }
  local map = { DeferredObstacleInitializationFinished = true }
  local loadScope = { room = room, generation = 42, mapState = map, name = room.Name }
  local enemies, scheduled, calls, armorBreaks = {}, {}, {}, {}
  local game = setmetatable({ session = session, hostSeat = 1, roomLoad = loadScope, map = room.Name,
    ActiveRoom = function() return room end, LoadedRoom = function() return loadScope end,
    NightStatus = function() return { phase = "active", generation = 7, roomId = 42 } end,
    InputAllowed = function() return true end, PrimaryAlive = function() return true end,
    ReadActors = function() return { enemies = {} } end, BindHero = function(_, seat) return seat == 1 and 1 end,
  }, { __index = Game })
  local stock = {
    CurrentRun = { CurrentRoom = room, Hero = hero }, SessionMapState = map, SessionState = { MapLoads = 42 },
    MapState = { RoomRequiredObjects = {} }, ActiveEnemies = enemies,
    GameState = { UseRecord = {}, Resources = {}, WorldUpgrades = {}, TextLinesRecord = {}, QuestStatus = {} },
    GetConfigOptionValue = function() return false end, IsCharmed = function() return false end,
    IsUseable = function() return false end,
    IsAlive = function(args) return args.Id == 1 or not enemies[args.Id].IsDead end,
    IdExists = function(args) return args.Id == 1 or enemies[args.Id] ~= nil end,
    GetName = function(args) return enemies[args.Id].Name end,
    GetLifeDataValue = function(args) return enemies[args.Id].NativeInvulnerable end,
    GetIds = function(args)
      if args.Name == "HeroTeam" then return { 1 } end
      local ids = {}
      for id in pairs(enemies) do ids[#ids + 1] = id end
      return ids
    end,
    thread = function(fn) scheduled[#scheduled + 1] = fn end,
  }
  rom = { game = stock }
  local bufferEnvironment = {
    CurrentRun = stock.CurrentRun, WeaponData = {}, ProjectileData = {},
    DoEnemyHealthBufferDeplete = function(unit) armorBreaks[unit.ObjectId] = true end,
    thread = function() end,
  }
  assert(load(combat:sub(bufferStart, bufferEnd - 1), "retail ProcessHealthBuffer", "t", bufferEnvironment))()
  function stock.Damage(unit, args)
    assert(enemies[unit.ObjectId] == unit and args.Victim == unit and args.triggeredById == unit.ObjectId)
    assert(args.AttackerTable == hero and args.AttackerId == hero.ObjectId)
    assert(not args.PureDamage and not args.IgnoreHealthBuffer and not args.IgnoreHitShields)
    calls[#calls + 1] = "Damage:" .. unit.ObjectId
    if unit.YieldDamage then coroutine.yield() end
    assert(bufferEnvironment.ProcessHealthBuffer(unit, args), "test Damage expected a protected HP layer")
  end
  function stock.Kill(unit, args)
    assert(enemies[unit.ObjectId] == unit and args.triggeredById == unit.ObjectId)
    assert(unit.HealthBuffer == nil or unit.HealthBuffer == 0)
    assert(unit.HitShields == nil or unit.HitShields == 0)
    calls[#calls + 1] = "Kill:" .. unit.ObjectId
    unit.IsDead = true
  end

  local function spawn(id, name, scope)
    local unit = { ObjectId = id, Name = name, Encounter = scope or encounter, Health = 20, MaxHealth = 20,
      ActivationFinished = true, IsAggroed = true }
    enemies[id] = unit
    if unit.Encounter.ActiveSpawns then unit.Encounter.ActiveSpawns[id] = true end
    return unit
  end
  local function report()
    local chunks = {}
    Campaign.write({ write = function(_, ...) chunks[#chunks + 1] = table.concat({ ... }) end }, game)
    local rows, lines = {}, {}
    for line in table.concat(chunks):gmatch("[^\n]+") do
      local row = {}
      for key, value in line:gmatch("(%w+)=([^%s]+)") do row[key] = value end
      rows[#rows + 1], lines[row.campaignAck or "unused"] = row, line
    end
    return rows, lines
  end
  local function submit(id, token)
    return Campaign.submit(game, "campaign", { "env", "campaign", id, "42", token })
  end
  return { game = game, stock = stock, session = session, encounter = encounter, concurrent = concurrent,
    spawn = spawn, report = report, submit = submit, scheduled = scheduled, calls = calls, armorBreaks = armorBreaks }
end

local function find(rows, key, value)
  for _, row in ipairs(rows) do
    if row[key] == value then return row end
  end
end

local function clearOffer(rows)
  for _, row in ipairs(rows) do
    if row.campaignOffer and row.kind == "clear" then return row end
  end
end

local function clear(f)
  return assert(clearOffer(f.report()))
end

do
  local f = fixture()
  local guard = f.spawn(2, "Guard_Elite")
  guard.HealthBuffer, guard.YieldDamage = 80, true
  local screamer = f.spawn(3, "Screamer")
  screamer.OnDamagedFunctionName = "SurroundAIRetaliate"
  local shielded = f.spawn(4, "Screamer")
  shielded.HitShields = 2
  f.spawn(5, "Guard_Elite").OnDamagedFireProjectiles = { {} }
  f.spawn(6, "Guard_Elite").OnDeathFunctionName = "UnclassifiedDeath"
  local unknown = f.spawn(7, "Unknown_Elite")
  unknown.HealthBuffer = 100
  local sameWaveBoss = f.spawn(8, "Phased")
  sameWaveBoss.IsBoss, sameWaveBoss.Phases, sameWaveBoss.CurrentPhase = true, 2, 1
  f.spawn(10, "Hecate", f.concurrent).IsBoss = true
  local invulnerable = f.spawn(11, "Guard_Elite")
  invulnerable.NativeInvulnerable, invulnerable.HealthBuffer = true, 80
  local objective = f.spawn(12, "Guard_Elite")
  f.stock.MapState.RoomRequiredObjects[12], objective.HealthBuffer = objective, 80
  local unregistered = f.spawn(13, "Radiator_Elite")
  unregistered.HealthBuffer, f.encounter.ActiveSpawns[13] = 85, nil
  local offered = clear(f)
  assert(offered.method == "ordinary" and offered.wave == "2" and offered.key == "GeneratedF")
  assert(offered.targetId == nil and offered.targetName == nil and offered.killTargets == "1" and offered.damageTargets == "2")
  local radiator = f.spawn(9, "Radiator_Elite")
  radiator.HealthBuffer = 85
  assert(clear(f).campaignOffer == offered.campaignOffer)
  assert(f.submit("mixed", offered.campaignOffer))
  assert(#f.scheduled == 4 and f.game.campaignActions.pending.clearAction.damageUnit == nil)
  assert(not f.submit("busy", offered.campaignOffer))
  local worker = coroutine.create(f.scheduled[1])
  assert(coroutine.resume(worker))
  local rows, lines = f.report()
  local running = assert(find(rows, "campaignAck", "mixed"))
  assert(running.state == "accepted" and running.workerInFlight == "1" and running.workerPending == "4")
  assert(running.method == "ordinary" and running.wave == "2" and running.workerReturned == "0")
  assert(not clearOffer(rows))
  print(lines.mixed)
  assert(coroutine.resume(worker))
  for i = 2, #f.scheduled do f.scheduled[i]() end
  rows, lines = f.report()
  local ack = assert(find(rows, "campaignAck", "mixed"))
  assert(ack.state == "completed" and ack.reason == "stock_clear_returned" and ack.workerSettled == "true")
  assert(ack.targets == "4" and ack.resolved == "4" and ack.workerStarted == "4" and ack.workerReturned == "4")
  assert(ack.killTargets == "1" and ack.damageTargets == "3" and ack.killResolved == "1" and ack.damageResolved == "3")
  assert(table.concat(f.calls, ",") == "Damage:2,Kill:3,Damage:4,Damage:9")
  assert(screamer.IsDead and guard.Health == 20 and guard.HealthBuffer == 0 and f.armorBreaks[2])
  assert(shielded.Health == 20 and shielded.HitShields == 1 and not f.armorBreaks[4])
  assert(radiator.Health == 20 and radiator.HealthBuffer == 0 and f.armorBreaks[9])
  assert(find(rows, "campaignWorld", "1").encounterState == "active")
  print(lines.mixed)
  guard.YieldDamage = nil
  local nextGroup = clear(f)
  assert(nextGroup.campaignOffer ~= offered.campaignOffer and nextGroup.method == "ordinary")
  assert(nextGroup.killTargets == "2" and nextGroup.damageTargets == "1")
  assert(f.submit("next-layer", nextGroup.campaignOffer))
  assert(#f.scheduled == 7)
  for i = 5, #f.scheduled do f.scheduled[i]() end
  assert(guard.IsDead and radiator.IsDead and shielded.HitShields == 0 and not shielded.IsDead)
  assert(find(f.report(), "campaignWorld", "1").encounterState == "active")
end

do
  local f = fixture()
  local guard = f.spawn(2, "Guard_Elite")
  guard.HealthBuffer = 80
  f.spawn(3, "Radiator_Elite").HealthBuffer = 85
  local quoted = clear(f)
  assert(quoted.method == "ordinary" and quoted.killTargets == "0" and quoted.damageTargets == "2")
  assert(f.submit("armor-only", quoted.campaignOffer))
  assert(f.game.campaignActions.pending.clearAction.damageUnit == nil)
  -- The native ID is still live, but its original Lua victim changed.
  local replacement = f.spawn(2, guard.Name)
  replacement.HealthBuffer = 80
  f.scheduled[1]()
  f.encounter.CurrentWaveNum = 3
  f.scheduled[2]()
  local rows, lines = f.report()
  local ack = assert(find(rows, "campaignAck", "armor-only"))
  assert(#f.calls == 0 and ack.state == "failed" and ack.targets == "2" and ack.canceled == "1")
  assert(ack.workerStarted == "0" and ack.workerReturned == "0" and ack.workerSettled == "true")
  print(lines["armor-only"])
end

do
  local f = fixture()
  local guard = f.spawn(2, "Guard_Elite")
  guard.HealthBuffer, guard.YieldDamage = 80, true
  f.spawn(3, "Guard")
  local direct = assert(f.game:CampaignKillTargets(42))
  assert(Session.release(f.session, 4) and Session.join(f.session, "Player4", 4))
  assert(not f.game:KillAll(42, direct))
  assert(f.submit("roster", clear(f).campaignOffer))
  local worker = coroutine.create(f.scheduled[1])
  assert(coroutine.resume(worker))
  assert(Session.release(f.session, 4) and Session.join(f.session, "Player4", 4))
  f.scheduled[2]()
  assert(coroutine.resume(worker))
  local ack = assert(find(f.report(), "campaignAck", "roster"))
  assert(#f.calls == 1 and ack.reason == "stock_clear_roster_changed" and ack.state == "failed")
  assert(ack.workerStarted == "1" and ack.workerReturned == "1" and ack.resolved == "1" and ack.canceled == "1")
end

for _, readBeforeReturn in ipairs({ true, false }) do
  local f = fixture()
  local guard = f.spawn(2, "Guard_Elite")
  guard.HealthBuffer, guard.YieldDamage = 80, true
  f.spawn(3, "Guard")
  assert(f.submit("departed", clear(f).campaignOffer))
  local worker = coroutine.create(f.scheduled[1])
  assert(coroutine.resume(worker))
  f.stock.SessionState.MapLoads = 43
  if readBeforeReturn then
    local before = f.game:KillAllReceipt()
    assert(before.reason == "stock_clear_room_departed" and before.workerInFlight == 1 and not before.workerSettled)
  end
  assert(coroutine.resume(worker))
  f.scheduled[2]()
  local after = f.game:KillAllReceipt()
  assert(#f.calls == 1 and after.workerReturned == 0 and after.completed == 0 and after.damageResolved == 0)
  assert(after.reason == "stock_clear_room_departed" and after.workerInFlight == 1 and not after.workerSettled)
end

do
  local f = fixture()
  local boss = f.spawn(2, "Hecate", f.concurrent)
  boss.IsBoss, boss.Phases, boss.CurrentPhase = true, 2, 1
  f.spawn(3, "Guard_Elite").HealthBuffer = 80
  local original = clear(f)
  assert(original.method == "damage" and original.targetId == "2" and original.targetName == "Hecate")
  boss.Health = 19
  local changed = clear(f)
  assert(original.campaignOffer ~= changed.campaignOffer)
  assert(not f.submit("stale-guardian", original.campaignOffer))
  local rows, lines = f.report()
  local ack = assert(find(rows, "campaignAck", "stale-guardian"))
  assert(ack.state == "rejected" and ack.quotedMethod == "damage" and ack.quotedId == "2" and ack.quotedWave == "2")
  print(lines["stale-guardian"])
end

print("ok mixed Campaign clear uses installed retail armor/hit-shield consumption and scoped worker receipts")
