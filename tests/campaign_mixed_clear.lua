-- Isolated Campaign authority and text API, with the installed retail buffer code.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
local Campaign = dofile("tools/stages/campaign-actions.lua")
local Game = import("hack/game.lua")
-- D029: the campaign authority ships only in stage packages.
Game.InstallStageAuthority(dofile("tools/stages/campaign-authority.lua"))
local Session = import("protocol/session.lua")
local PrimaryDown = import("hack/primary_down.lua")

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
local roomLogic = retail("RoomLogic")
local encounterLogic = retail("EncounterLogic")
local bufferStart = assert(combat:find("function ProcessHealthBuffer(", 1, true))
local bufferEnd = assert(combat:find("function DoEnemyHealthBuffered(", bufferStart, true))
local encounterStart = assert(roomLogic:find("function StartEncounter(", 1, true))
local encounterEnd = assert(roomLogic:find("function GiveRandomConsumables(", encounterStart, true))
local allyStart = assert(encounterLogic:find("function HandleArtemisSpawn(", 1, true))
local allyEnd = assert(encounterLogic:find("function CheckIcarusSpawn(", allyStart, true))
contains(combat, "local healthProtected = ProcessHealthBuffer( victim, triggerArgs )")
contains(combat, "if not healthProtected then")
contains(combat, "victim.Health = victim.Health - triggerArgs.DamageAmount")
contains(combat, "CallFunctionName( victim.OnDeathFunctionName, victim, victim.OnDeathFunctionArgs )")
contains(retail("EnemyData_Guard"), 'InheritFrom = { "Elite", "Guard" }')
contains(retail("EnemyData_Guard"), "HealthBuffer = 80")
contains(retail("EnemyData_Radiator"), 'InheritFrom = { "Elite", "Radiator" }')
contains(retail("EnemyData_Radiator"), "HealthBuffer = 85")
contains(retail("EnemyData_Mage"), 'InheritFrom = { "Elite", "Mage" }')
contains(retail("EnemyData_Mage"), "HealthBuffer = 155")
contains(retail("EnemyData_Brawler"), 'InheritFrom = { "Elite", "Brawler" }')
contains(retail("EnemyData_SiegeVine"), 'InheritFrom = { "Elite", "SiegeVine" }')
contains(retail("EnemyData_Screamer"), 'OnDamagedFunctionName = "SurroundAIRetaliate"')
contains(retail("EnemyData_Screamer"), "HealthBuffer = 190")
contains(retail("EnemyAILogic"), "enemy.DoSurroundAIRetaliate = true")
contains(retail("EnemyData"), "OnDamagedFireProjectiles =")
contains(retail("EncounterData"), "WaveRequiredRemainingCount = 1")
contains(retail("EncounterLogic"), "encounter.ActiveSpawns[newEnemy.ObjectId] = true")
contains(retail("EncounterLogic"), "newEnemy.Encounter = encounter")
contains(roomLogic, 'unit.HitShields = GetNumShrineUpgrades( "EnemyShieldShrineUpgrade" )')
contains(retail("EncounterData_Artemis"), 'InheritFrom = { "BaseArtemisCombat", "GeneratedF" }')
contains(retail("EncounterData_Artemis"), 'InheritFrom = { "BaseArtemisCombat", "GeneratedG" }')
contains(retail("EncounterData_Artemis"), 'InheritFrom = { "BaseArtemisCombat", "GeneratedN" }')
contains(retail("EncounterSets"), '{ FunctionName = "BeginArtemisEncounter" }')
contains(retail("NPCData_Artemis"), 'PostPickupFunctionName = "ArtemisExitPresentation"')

local function fixture(continuous)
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
  if continuous then
    room.ActiveEncounters = { encounter }
    stock.EncounterData = { GeneratedF = { Generated = true, EncounterType = "Default" } }
    stock.GetTopScreen = function() return stock.screen end
    stock.HeroHasTrait = function(name) return name == "BlockDeathKeepsake" and stock.pin end
    stock._worldTime = 10
    local exists = stock.IdExists
    stock.IdExists = function(args) return args.Id >= 101 and args.Id <= 104 or exists(args) end
    game.BindHero = function(_, seat) return seat == 1 and 1 or 100 + seat end
  end
  rom = { game = stock }
  local bufferEnvironment = {
    CurrentRun = stock.CurrentRun, WeaponData = {}, ProjectileData = {},
    DoEnemyHealthBufferDeplete = function(unit) armorBreaks[unit.ObjectId] = true end,
    thread = function() end,
  }
  assert(load(combat:sub(bufferStart, bufferEnd - 1), "retail ProcessHealthBuffer", "t", bufferEnvironment))()
  function stock.Damage(unit, args)
    assert(enemies[unit.ObjectId] == unit and args.Victim == unit and args.triggeredById == unit.ObjectId)
    local actor = stock.expectedAttacker or hero
    assert(args.AttackerTable == actor and args.AttackerId == actor.ObjectId)
    assert(not args.PureDamage and not args.IgnoreHealthBuffer and not args.IgnoreHitShields)
    calls[#calls + 1] = "Damage:" .. unit.ObjectId
    if unit.YieldDamage then coroutine.yield() end
    if not bufferEnvironment.ProcessHealthBuffer(unit, args) then
      assert(unit.OnDeathFunctionName == "FixtureDeath" and args.DamageAmount > unit.Health)
      unit.IsDead = true
      stock[unit.OnDeathFunctionName](unit)
    end
  end
  function stock.Kill(unit, args)
    assert(enemies[unit.ObjectId] == unit and args.triggeredById == unit.ObjectId)
    assert(unit.HealthBuffer == nil or unit.HealthBuffer == 0)
    assert(unit.HitShields == nil or unit.HitShields == 0)
    local actor = stock.expectedAttacker or hero
    if continuous then assert(args.AttackerTable == actor and args.AttackerId == actor.ObjectId) end
    calls[#calls + 1] = "Kill:" .. unit.ObjectId
    if unit.YieldKill then coroutine.yield() end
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
  local function startNativeEncounter(child, runEvents)
    local function noop() end
    local run = stock.CurrentRun
    local subject = child or encounter
    if not child then room.ActiveEncounters = {} end
    subject.SpawnWaves = subject.SpawnWaves or {}
    room.EncountersOccurredCache, run.EncountersCompletedCache = {}, {}
    hero.MaxHealth = hero.Health
    local env = {
      CurrentRun = run, GameState = { EncountersCompletedCache = {} },
      RoomData = { [room.Name] = {} }, EncounterData = stock.EncounterData,
      table = table, pairs = pairs, HealthUI = { LowHealthThreshold = 0 },
      StartEncounterEffects = noop, StartTriggers = noop, RecordEncounterClearStats = noop,
      EndEncounterEffects = noop, DisableRoomTraps = noop, CheckRoomExitsReady = function() return false end,
      RemoveValueAndCollapse = function(active, target)
        for i, value in ipairs(active) do
          if value == target then table.remove(active, i) return end
        end
        error("native encounter missing from active room")
      end,
      wait = noop,
      RunEvents = runEvents or function(subject)
        coroutine.yield()
        if child then return end
        subject.InProgress = false
        stock.MapState.RoomRequiredObjects[99] = { Name = "Boon", OnUsedFunctionName = "UseLoot" }
        coroutine.yield()
      end,
    }
    assert(load(roomLogic:sub(encounterStart, encounterEnd - 1), "retail StartEncounter", "t", env))()
    local worker = coroutine.create(env.StartEncounter)
    assert(coroutine.resume(worker, run, room, subject))
    return worker
  end
  return { game = game, stock = stock, session = session, encounter = encounter, concurrent = concurrent, hero = hero,
    spawn = spawn, report = report, submit = submit, scheduled = scheduled, calls = calls, armorBreaks = armorBreaks,
    startNativeEncounter = startNativeEncounter }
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

local function encounterOffer(f)
  for _, row in ipairs(f.report()) do
    if row.campaignOffer and row.method == "encounter" then return row end
  end
end

local function encounterAck(f, id)
  local ack = assert(find(f.report(), "campaignAck", id or "sustained"))
  return ack
end

local function pinFixture(ready)
  local f = fixture(true)
  f.stock.pin = true
  f.stock.NamedRequirementsData = { TrueFatesQuestCanBeCompleted = {} }
  f.stock.IsGameStateEligible = function(_, requirements)
    assert(requirements.NamedRequirements[1] == "TrueFatesQuestCanBeCompleted")
    return ready
  end
  f.stock.MapState.UsedBlockDeath = true
  f.stock.CurrentRun.CurrentRoom.UsedBlockDeath = true
  return f
end

local function runNativePinTimer(f)
  local source = retail("KeepsakeLogic")
  local first = assert(source:find("function DamageAfterInterval(", 1, true))
  local last = assert(source:find("function BlockDeathCanceled(", first, true))
  local result = {}
  local env = {
    CurrentRun = f.stock.CurrentRun, MapState = f.stock.MapState, SessionMapState = {},
    math = math, Color = {}, FrameState = {},
    GetBlockDeathCurrentEncounter = function() return f.encounter end,
    SetPlayerInvulnerable = function(reason) assert(reason == "BlockDeath") result.invulnerable = true end,
    SetPlayerVulnerable = function(reason) assert(reason == "BlockDeath") result.invulnerable = false end,
    StartBlockDeathPresentation = function(ticks) assert(ticks == 2) end,
    IsScreenOpen = function() return false end,
    TickBlockDeathPresentation = function() end,
    wait = function(seconds) assert(seconds == 1) coroutine.yield() end,
    BlockDeathCanceled = function() result.canceled = true end,
    SacrificeHealth = function(args) assert(args.SacrificeHealthMin == 1000) result.expired = true end,
  }
  assert(load(source:sub(first, last - 1), "retail DamageAfterInterval", "t", env))()
  local timer = coroutine.create(env.DamageAfterInterval)
  assert(coroutine.resume(timer, 2, 1000) and result.invulnerable)
  return timer, result
end

local function pinAttackerLoss(alreadyUsed)
  local f = pinFixture(false)
  local room = f.stock.CurrentRun.CurrentRoom
  room.Name, f.game.roomLoad.name, f.game.map = "G_Combat19", "G_Combat19", "G_Combat19"
  f.encounter.Name, f.encounter.CurrentWaveNum = "GeneratedG", 1
  f.stock.EncounterData.GeneratedG = f.stock.EncounterData.GeneratedF
  room.UsedBlockDeath, f.stock.MapState.UsedBlockDeath = alreadyUsed, alreadyUsed
  f.game.PrimaryAlive = function(_, _, hero) return hero.Health > 0 end
  local first, surviving = f.spawn(2, "Turtle"), f.spawn(3, "Turtle")
  first.YieldKill = true
  local offer = assert(encounterOffer(f))
  assert(f.submit("pre-pin", offer.campaignOffer))
  local worker = coroutine.create(f.scheduled[1])
  assert(coroutine.resume(worker))
  f.hero.Health = 0
  assert(encounterAck(f, "pre-pin").workerInFlight == "1")
  f.scheduled[2]()
  room.UsedBlockDeath, f.stock.MapState.UsedBlockDeath = true, true
  f.hero.Health = 1
  assert(not encounterOffer(f) and encounterAck(f, "pre-pin").state == "accepted")
  assert(coroutine.resume(worker) and first.IsDead and not surviving.IsDead)
  local failed = encounterAck(f, "pre-pin")
  assert(failed.state == "failed" and failed.reason == "stock_clear_attacker_changed"
    and failed.workerStarted == "1" and failed.workerReturned == "1" and failed.workerSettled == "true"
    and failed.workerPending == "0" and failed.workerInFlight == "0")
  return f, surviving, offer
end

do
  local f, surviving, retired = pinAttackerLoss(false)
  local recover = assert(encounterOffer(f))
  assert(recover.clearSettled == "pre-pin" and recover.wave == "1" and not recover.survivorSeat)
  for _, row in ipairs(f.report()) do
    assert(not row.clearSettled or row.method == "encounter")
  end
  assert(not f.submit("stale-pin", retired.campaignOffer))
  assert(encounterOffer(f).campaignOffer == recover.campaignOffer)
  assert(f.submit("recovered-pin", recover.campaignOffer) and #f.scheduled == 3)
  f.submit("recovered-pin", recover.campaignOffer)
  assert(#f.scheduled == 3)
  f.scheduled[3]()
  assert(surviving.IsDead and encounterAck(f, "pre-pin").state == "failed" and f.hero.Health == 1)
  assert(not encounterOffer(f))
  print("ok same primary Pin recovery links a single native clear after the prior worker drains")
end

for _, invalid in ipairs({
  function(f) f.stock.IsGameStateEligible = function() return true end end,
  function(f) f.stock.NamedRequirementsData = nil end,
  function(f) f.stock.MapState.UsedBlockDeath = false end,
  function(f) f.stock.CurrentRun.Hero = { ObjectId = f.hero.ObjectId, Health = 1 } end,
  function(f) f.hero.Health = 2 end,
  function(f) f.encounter.CurrentWaveNum = 2 end,
  function(f) f.stock.SessionState.MapLoads = 43 end,
  function(f) assert(Session.release(f.session, 4) and Session.join(f.session, "Player4", 4)) end,
}) do
  local f = pinAttackerLoss(false)
  invalid(f)
  local offer = encounterOffer(f)
  assert(not offer or not offer.clearSettled)
end

do
  local f = pinAttackerLoss(true)
  assert(not assert(encounterOffer(f)).clearSettled)
end

do
  contains(retail("RequirementsData"), 'NamedRequirements = { "TrueFatesQuestCanBeCompleted" }')
  contains(combat, "CurrentRun.CurrentRoom.UsedBlockDeath = true")
  local f = pinFixture(false)
  local native = f.startNativeEncounter()
  local unit = f.spawn(2, "Guard")
  local timer, result = runNativePinTimer(f)
  local offer = assert(encounterOffer(f))
  assert(f.submit("pin-clear", offer.campaignOffer))
  f.scheduled[1]()
  assert(unit.IsDead and not result.canceled and f.hero.Health == 30)
  assert(encounterAck(f, "pin-clear").state == "accepted")
  assert(coroutine.resume(native) and coroutine.resume(native))
  assert(encounterAck(f, "pin-clear").state == "completed")
  assert(coroutine.resume(timer) and result.canceled and not result.expired and not result.invulnerable)
  assert(f.stock.pin and f.stock.MapState.UsedBlockDeath and f.stock.CurrentRun.CurrentRoom.UsedBlockDeath)

  local eligible = pinFixture(true)
  eligible.spawn(2, "Guard")
  assert(not encounterOffer(eligible) and clear(eligible).method == "kill" and #eligible.scheduled == 0)
  local expiry, outcome = runNativePinTimer(eligible)
  assert(coroutine.resume(expiry) and coroutine.resume(expiry))
  assert(outcome.expired and not outcome.canceled and not outcome.invulnerable)
  print("ok ordinary early Pin clear and protected Fates exposure leave both native timer outcomes to the stock script")
end

local function stockEntry(source, entry, following, env)
  local first = assert(source:find(entry .. " =", 1, true))
  local last = assert(source:find("\n\t" .. following .. " =", first, true))
  return assert(load("return {" .. source:sub(first, last - 1) .. "}", entry, "t", env))()[entry]
end

local function screamerFixture(name)
  local f = fixture(true)
  local unit = f.spawn(1000013, name)
  unit.OnDamagedFunctionName = "SurroundAIRetaliate"
  unit.StunAnimations = { Default = "ScreamerHit" }
  unit.ActiveEffects, unit.ClearEffectsOnHitStun = {}, {}
  local weapon = stockEntry(retail("WeaponData_Screamer"), "ScreamerCone", "ScreamerVacuum", {})
  f.stock.WeaponData = { ScreamerCone = weapon }
  local powers = retail("PowersLogic")
  local first = assert(powers:find("function OnHitStunApply(", 1, true))
  local last = assert(powers:find("function OnHitStunClear(", first, true))
  local env = { IsEmpty = function(tbl) return not tbl or next(tbl) == nil end,
    thread = function() end, notifyExistingWaiters = function() end, ClearEffect = function(args)
      assert(args.Id == unit.ObjectId)
      for _, effect in ipairs(args.Names) do unit.ActiveEffects[effect] = nil end
    end }
  assert(load(powers:sub(first, last - 1), "retail OnHitStunApply", "t", env))()
  local ai = retail("EnemyAILogic")
  first = assert(ai:find("function SurroundAIRetaliate(", 1, true))
  last = assert(ai:find("\nend", first, true))
  assert(load(ai:sub(first, last + 3), "retail SurroundAIRetaliate", "t", env))()
  contains(combat, "thread( CallFunctionName, victim.OnDamagedFunctionName, victim, attacker, triggerArgs )")
  local applyDamage = f.stock.Damage
  f.stock.Damage = function(target, args)
    assert(target == unit and not args.PureDamage and not args.IgnoreHealthBuffer and not args.IgnoreHitShields)
    env[target.OnDamagedFunctionName](target)
    env.OnHitStunApply({ Victim = target })
    if target.EffectOnly then
      f.calls[#f.calls + 1] = "Damage:" .. target.ObjectId
    elseif (target.HealthBuffer or 0) > 0 then
      applyDamage(target, args)
    else
      f.calls[#f.calls + 1] = "Damage:" .. target.ObjectId
      assert(args.DamageAmount > target.Health and args.AttackerId == f.hero.ObjectId)
      -- Native Damage can reach Kill. The fixture stock Kill stands in for
      -- native body retirement, after the installed retaliation and hit-stun.
      f.stock.Kill(target, args)
    end
  end
  local function attackEffects(...)
    for _, effect in ipairs({ ... }) do
      unit.ActiveEffects[effect] = 1
      unit.ClearEffectsOnHitStun[#unit.ClearEffectsOnHitStun + 1] = effect
    end
  end
  return f, unit, attackEffects
end

do
  local f, elite, attackEffects = screamerFixture("Screamer_Elite")
  local native = f.startNativeEncounter()
  elite.HealthBuffer = 190
  attackEffects("ScreamerFireSlow", "ScreamerGrip", "Screamer_EliteFireRotationDampening")
  assert(f.submit("screamer-elite", assert(encounterOffer(f)).campaignOffer))
  f.scheduled[1]()
  assert(elite.HealthBuffer == 0 and f.armorBreaks[elite.ObjectId] and not elite.IsDead
    and elite.DoSurroundAIRetaliate and not next(elite.ActiveEffects))
  assert(encounterAck(f, "screamer-elite").state == "accepted")
  f.scheduled[2]()
  assert(elite.IsDead and coroutine.resume(native) and coroutine.resume(native))
  local ack = encounterAck(f, "screamer-elite")
  assert(ack.reason == "stock_encounter_clear_completed" and ack.deaths == "1" and ack.armorSteps == "1"
    and ack.workerStarted == "2" and ack.workerReturned == "2")
  assert(table.concat(f.calls, ",") == "Damage:1000013,Kill:1000013")
end

do
  local f, plain, attackEffects = screamerFixture("Screamer")
  local native = f.startNativeEncounter()
  assert(f.submit("screamer-hit", assert(encounterOffer(f)).campaignOffer))
  -- The queued stock actor enters windup after its quote. Only this
  -- reviewed transition can replace the original Kill with native Damage.
  attackEffects("ScreamerChargeSlow", "ScreamerPreAttackRotationDampening")
  plain.EffectOnly = true
  f.scheduled[1]()
  local running = encounterAck(f, "screamer-hit")
  assert(running.state == "accepted" and running.armorSteps == "0" and running.deaths == "0")
  assert(plain.DoSurroundAIRetaliate and not next(plain.ActiveEffects))
  plain.EffectOnly = false
  f.scheduled[2]()
  assert(plain.IsDead and coroutine.resume(native) and coroutine.resume(native))
  local ack = encounterAck(f, "screamer-hit")
  assert(ack.state == "completed" and ack.workerStarted == "2" and ack.workerReturned == "2"
    and ack.resolved == "1" and ack.deaths == "1" and ack.armorSteps == "0")
  assert(table.concat(f.calls, ",") == "Damage:1000013,Kill:1000013")
end

do
  local f, plain, attackEffects = screamerFixture("Screamer")
  local native = f.startNativeEncounter()
  attackEffects("ScreamerFireSlow")
  assert(f.submit("screamer-plain", assert(encounterOffer(f)).campaignOffer))
  f.scheduled[1]()
  assert(plain.IsDead and plain.DoSurroundAIRetaliate and coroutine.resume(native) and coroutine.resume(native))
  local ack = encounterAck(f, "screamer-plain")
  assert(ack.state == "completed" and ack.deaths == "1" and ack.armorSteps == "0"
    and ack.workerStarted == "1" and ack.workerReturned == "1")
end

for _, test in ipairs({
  { "Screamer", "ScreamerFireSpeed" }, -- belongs to the Fields variant
  { "Screamer2", "ScreamerFireSlow" },
  { "Screamer_Elite", "UnreviewedMovement" },
  { "Screamer_Elite", "ScreamerFireSlow", function(f)
    f.stock.EffectData = { ScreamerFireSlow = { OnDamagedFunctionName = "QuestCallback" } }
  end },
  { "Screamer_Elite", "ScreamerFireSlow", function(_, unit) unit.OnDeathFunctionName = "QuestDeath" end },
  { "Screamer_Elite", "ScreamerFireSlow", function(_, unit) unit.ClearEffectsOnHitStun = {} end },
  { "Screamer_Elite", "ScreamerFireSlow", function(f)
    f.stock.WeaponData.ScreamerCone.AIData.ApplyEffectsOnWeaponFire[2].DataProperties.CustomHook = true
  end },
}) do
  local f, unit, attackEffects = screamerFixture(test[1])
  local prior = assert(encounterOffer(f))
  attackEffects(test[2])
  if test[3] then test[3](f, unit) end
  assert(not encounterOffer(f) and not f.submit("protected-screamer", prior.campaignOffer))
  assert(#f.scheduled == 0)
end
print("ok reviewed Screamer attack effects use stock Damage and preserve custom protections and receipts")

local function fishmanFixture(mapName)
  local f = fixture(true)
  local room, encounter = f.stock.CurrentRun.CurrentRoom, f.encounter
  room.Name, f.game.roomLoad.name, f.game.map = mapName, mapName, mapName
  room.LegalEncounters = stockEntry(retail("EncounterSets"), "GEncountersDefault", "HEncountersDefault", {})
  local events = stockEntry(retail("EncounterSets"), "EncounterEventsDefault", "EncounterEventsH", {})
  local stock = stockEntry(retail("EncounterData_Intro"), "FishmanIntro", "FishSwarmerIntro",
    { EncounterSets = { EncounterEventsDefault = events } })
  contains(retail("RunData"), 'encounterData.EncounterType = "Default"')
  contains(retail("RoomDataG"), "LegalEncounters = EncounterSets.GEncountersDefault")
  encounter.Name, encounter.Generated, encounter.CurrentWaveNum = "FishmanIntro", nil, 1
  encounter.SpawnWaves, encounter.UnthreadedEvents = stock.SpawnWaves, stock.UnthreadedEvents
  f.stock.EncounterData.FishmanIntro = stock
  local weapon = stockEntry(retail("WeaponData_Fishman"), "FishmanImpale", "FishmanImpale_Elite", {})
  f.stock.WeaponData = { FishmanImpale = weapon }
  contains(retail("EnemyAILogic"), 'EffectName = enemy.Name .. "PreAttackRotationDampening"')
  local deaths = {}
  local first = assert(combat:find("function HandleDeathWeapon(", 1, true))
  local last = assert(combat:find("function SkellyDeath(", first, true))
  local env = { pairs = pairs, GetWeaponAIData = function() return {} end, DoAttack = function(unit)
    deaths[#deaths + 1] = unit.WeaponName
    coroutine.yield()
  end }
  assert(load(combat:sub(first, last - 1), "retail HandleDeathWeapon", "t", env))()
  local start = assert(combat:find("\tif not triggerArgs.SkipDeathWeapons and victim.OnDeathFireWeapons", 1, true))
  local stop = assert(combat:find("\n\tif victim.FuseWarningAnimation", start, true))
  local deathWeapons = assert(load("return function(victim, triggerArgs)\n" .. combat:sub(start, stop - 1) .. "\nend", nil, "t", env))()
  local kill = f.stock.Kill
  f.stock.Kill = function(unit, args)
    kill(unit, args)
    assert(not args.SkipDeathWeapons)
    deathWeapons(unit, args)
  end
  f.stockDeathWeapons = deaths
  return f
end

local function turtleFixture()
  local f = fishmanFixture("G_Combat05")
  local intro = stockEntry(retail("EncounterData_Intro"), "TurtleIntro", "WaterUnitIntro", { IntroWaveOverrideValues = {} })
  assert(intro.MinWaves == 3 and intro.MaxWaves == 3 and intro.SpawnWaves[1].Spawns[1].Name == "Turtle")
  intro.UnthreadedEvents = f.encounter.UnthreadedEvents -- Inherited from GeneratedG.
  f.encounter.Name, f.encounter.Generated, f.encounter.SpawnWaves = "TurtleIntro", true, intro.SpawnWaves
  f.stock.EncounterData.TurtleIntro = intro
  return f
end

do
  local f = turtleFixture()
  contains(retail("EnemyData_Radiator"), 'InheritFrom = { "Elite", "Radiator2" }')
  contains(retail("EnemyData_Radiator"), "HealthBuffer = 135")
  contains(retail("EnemyData_FishmanRanged"), 'OnDeathFireWeapons = { "FishmanRangedSelfDestruct" }')
  local native = f.startNativeEncounter()
  local first, arriving = f.spawn(2, "Turtle"), f.spawn(3, "Turtle")
  arriving.ActivationFinished, arriving.NativeInvulnerable = false, true
  assert(f.submit("turtle-intro", assert(encounterOffer(f)).campaignOffer) and #f.scheduled == 1)
  f.scheduled[1]()
  assert(first.IsDead and not arriving.IsDead and encounterAck(f, "turtle-intro").state == "accepted")
  arriving.ActivationFinished = true
  assert(encounterAck(f, "turtle-intro").state == "accepted" and #f.scheduled == 1)
  arriving.NativeInvulnerable = false
  assert(encounterAck(f, "turtle-intro").state == "accepted" and #f.scheduled == 2)
  f.scheduled[2]()
  assert(arriving.IsDead)

  f.encounter.CurrentWaveNum = 2
  local radiator = f.spawn(1000006, "Radiator2_Elite")
  radiator.HealthBuffer = 135
  assert(encounterAck(f, "turtle-intro").state == "accepted" and #f.scheduled == 3)
  f.scheduled[3]()
  assert(f.armorBreaks[radiator.ObjectId] and radiator.HealthBuffer == 0 and not radiator.IsDead)
  assert(encounterAck(f, "turtle-intro").state == "accepted" and #f.scheduled == 4)
  f.scheduled[4]()
  assert(radiator.IsDead)

  f.encounter.CurrentWaveNum = 3
  local secondRadiator, ranged = f.spawn(1000007, "Radiator2_Elite"), f.spawn(1000011, "FishmanRanged")
  secondRadiator.HealthBuffer = 135
  ranged.OnDeathFireWeapons = { "FishmanRangedSelfDestruct" }
  assert(encounterAck(f, "turtle-intro").state == "accepted" and #f.scheduled == 6)
  local death = coroutine.create(f.scheduled[6])
  assert(coroutine.resume(death) and coroutine.status(death) == "suspended")
  f.scheduled[5]()
  assert(f.armorBreaks[secondRadiator.ObjectId] and not secondRadiator.IsDead)
  local waiting = encounterAck(f, "turtle-intro")
  assert(waiting.state == "accepted" and waiting.workerInFlight == "1" and #f.scheduled == 6)
  assert(coroutine.resume(death) and encounterAck(f, "turtle-intro").state == "accepted" and #f.scheduled == 7)
  f.scheduled[7]()
  assert(secondRadiator.IsDead and ranged.IsDead and f.stockDeathWeapons[1] == "FishmanRangedSelfDestruct")
  assert(encounterAck(f, "turtle-intro").encounterCompleted == "false")
  assert(coroutine.resume(native) and coroutine.resume(native))
  local ack = encounterAck(f, "turtle-intro")
  assert(ack.state == "completed" and ack.lastWave == "3" and ack.deaths == "5" and ack.armorSteps == "2"
    and ack.workerStarted == "7" and ack.workerReturned == "7" and ack.encounterCompleted == "true")
  print("ok TurtleIntro waits for native activation and settles Radiator2 armor and FishmanRanged death weapon across waves")
end

for _, change in ipairs({
  function(unit) unit.OnDeathFireWeapons[2] = "ScriptedDeathWeapon" end,
  function(unit) unit.OnDeathFunctionName = "QuestDeath" end,
  function(unit) unit.Name = "Turtle" end,
}) do
  local f = turtleFixture()
  local ranged = f.spawn(1000011, "FishmanRanged")
  ranged.OnDeathFireWeapons = { "FishmanRangedSelfDestruct" }
  local offer = assert(encounterOffer(f))
  change(ranged)
  assert(not encounterOffer(f) and not f.submit("protected-turtle-intro", offer.campaignOffer) and #f.scheduled == 0)
end

do
  local f = fishmanFixture("G_Combat08")
  local id, waveUnits = 1, {}
  local native = f.startNativeEncounter(nil, function(encounter)
    for wave, data in ipairs(encounter.SpawnWaves) do
      encounter.CurrentWaveNum = wave
      for _, entry in ipairs(data.Spawns) do
        for _ = 1, entry.CountMin do
          id = id + 1
          local unit = f.spawn(id, entry.Name)
          if entry.Name == "FishmanRanged" then unit.OnDeathFireWeapons = { "FishmanRangedSelfDestruct" } end
          if id == 3 then unit.HitShields = 1 end
          if id == 7 then unit.HealthBuffer = 335 end
          waveUnits[#waveUnits + 1] = unit
        end
      end
      coroutine.yield()
      for _, unit in ipairs(waveUnits) do assert(unit.IsDead) end
    end
    encounter.InProgress = false
    f.stock.MapState.RoomRequiredObjects[99] = { Name = "Boon", OnUsedFunctionName = "UseLoot" }
    coroutine.yield()
  end)
  local offer = assert(encounterOffer(f))
  local first = waveUnits[1]
  first.ActiveEffects = { FishmanMeleePreAttackRotationDampening = 1 }
  assert(not find(f.report(), "method", "kill") and find(f.report(), "method", "damage"))
  assert(offer.key == "FishmanIntro" and offer.wave == "1" and encounterOffer(f).campaignOffer == offer.campaignOffer
    and f.submit("fishman", offer.campaignOffer))
  local index = 1
  for wave = 1, 3 do
    while index <= #f.scheduled do
      local worker = coroutine.create(f.scheduled[index])
      assert(coroutine.resume(worker))
      if coroutine.status(worker) == "suspended" then
        local inflight = encounterAck(f, "fishman")
        assert(inflight.state == "accepted" and tonumber(inflight.workerInFlight) > 0)
        assert(coroutine.resume(worker))
      end
      index = index + 1
      assert(encounterAck(f, "fishman").state == "accepted")
    end
    assert(f.encounter.CurrentWaveNum == wave and coroutine.resume(native))
    assert(encounterAck(f, "fishman").state == "accepted")
  end
  assert(not f.encounter.Completed and f.stock.MapState.RoomRequiredObjects[99].Name == "Boon")
  assert(coroutine.resume(native))
  local ack = encounterAck(f, "fishman")
  assert(ack.state == "completed" and ack.lastWave == "3" and ack.deaths == "10" and ack.armorSteps == "2"
    and ack.workerStarted == "12" and ack.workerReturned == "12" and #f.stockDeathWeapons == 4)
  print("ok FishmanIntro clears 10 foes, two armor steps and four native death weapons through three stock waves")
end

do
  local f = fishmanFixture("G_Combat08")
  local melee = f.spawn(2, "FishmanMelee")
  melee.ActiveEffects = { FishmanMeleePreAttackRotationDampening = 1 }
  f.stock.EffectData = { FishmanMeleePreAttackRotationDampening = { OnDamagedFunctionName = "ScriptedEffect" } }
  assert(not encounterOffer(f))
  f.stock.EffectData = nil
  melee.ActiveEffects = { UnreviewedMovement = 1 }
  assert(not encounterOffer(f))
end

do
  local f = fishmanFixture("G_Combat09")
  local one, two = f.spawn(2, "FishmanMelee"), f.spawn(3, "FishmanMelee")
  assert(f.submit("first-fishman", assert(encounterOffer(f)).campaignOffer))
  f.scheduled[1]()
  assert(one.IsDead and not two.IsDead)
  local prior = PrimaryDown.connectedSurvivor
  local guest = { ObjectId = 104, Health = 1 }
  f.hero.Health = 0
  f.game.PrimaryAlive = function() return false end
  f.game.CampaignPrimaryDown = function() return true end
  PrimaryDown.connectedSurvivor = function() return guest, f.session.slots[4], 4 end
  f.scheduled[2]()
  local failure = encounterAck(f, "first-fishman")
  assert(failure.reason == "stock_clear_attacker_changed" and failure.workerStarted == "1"
    and failure.workerReturned == "1" and failure.workerSettled == "true")
  local survivor = assert(encounterOffer(f))
  assert(survivor.clearSettled == "first-fishman" and survivor.survivorActor == "104")
  for _, row in ipairs(f.report()) do
    assert(not row.clearSettled or row.method == "encounter")
  end
  f.encounter.CurrentWaveNum = 2
  local successor = assert(encounterOffer(f))
  assert(successor.clearPriorWave == "first-fishman" and not successor.clearSettled)
  assert(f.submit("next-fishman", successor.campaignOffer))
  f.stock.expectedAttacker = guest
  f.scheduled[3]()
  assert(two.IsDead and encounterAck(f, "first-fishman").state == "failed")
  PrimaryDown.connectedSurvivor = prior
  print("ok a different original actor can take the unique FishmanIntro continuation offer")
end

for _, change in ipairs({
  function(f) f.encounter.UnthreadedEvents[5].FunctionName = "StoryEvent" end,
  function(f) f.stock.CurrentRun.CurrentRoom.LegalEncounters = { "GeneratedG" } end,
  function(f) f.encounter.CurrentWaveNum = 4 end,
  function(f) f.encounter.ForceEnd = true end,
  function(f, unit) unit.OnDeathFireWeapons = { "FishmanRangedSelfDestruct", "Other" } end,
  function(f, unit) unit.OnDeathFunctionName = "ScriptedDeath" end,
  function(f) f.stock.pin = true end,
}) do
  local f = fishmanFixture("G_Combat08")
  local unit = f.spawn(2, "FishmanRanged")
  unit.OnDeathFireWeapons = { "FishmanRangedSelfDestruct" }
  local original = assert(encounterOffer(f))
  change(f, unit)
  assert(not encounterOffer(f) and not f.submit("invalid-fishman", original.campaignOffer) and #f.scheduled == 0)
end

for _, setup in ipairs({
  { "G_Combat09", "EncounterData_Intro", "FishSwarmerIntro", "TurtleIntro", "FishSwarmer_Elite", 160 },
  { "G_Combat08", "EncounterData_Intro", "TurtleIntro", "WaterUnitIntro", "Turtle_Elite", 230 },
  { "F_Combat13", "EncounterData", "RadiatorIntro", "ScreamerIntro", "Radiator_Elite", 85 },
  { "F_Combat17", "EncounterData", "ScreamerIntro", "SiegeVineIntro", "Screamer_Elite", 190 },
}) do
  local f = fishmanFixture(setup[1])
  local encounter = f.encounter
  local data = stockEntry(retail(setup[2]), setup[3], setup[4], { IntroWaveOverrideValues = {} })
  data.UnthreadedEvents = encounter.UnthreadedEvents -- Inherited from Generated in RunData.
  encounter.Name, encounter.Generated = setup[3], true
  f.stock.EncounterData[encounter.Name] = data
  local unit = f.spawn(2, setup[5])
  unit.HealthBuffer = setup[6]
  unit.NativeInvulnerable = true
  assert(not encounterOffer(f))
  unit.NativeInvulnerable = false
  assert(f.submit("ordinary-intro", assert(encounterOffer(f)).campaignOffer))
  f.scheduled[1]()
  assert(unit.HealthBuffer == 0 and not unit.IsDead and f.armorBreaks[2])
  assert(encounterAck(f, "ordinary-intro").state == "accepted")
  f.scheduled[2]()
  assert(unit.IsDead)
end

local function artemisFixture()
  local f = fixture(true)
  local stock, encounter = f.stock, f.encounter
  local room = stock.CurrentRun.CurrentRoom
  room.Name, f.game.map, f.game.roomLoad.name = "F_Combat05", "F_Combat05", "F_Combat05"
  encounter.Name, encounter.CurrentWaveNum = "ArtemisCombatF", 3
  stock.EncounterData.ArtemisCombatF = stock.EncounterData.GeneratedF
  local native = f.startNativeEncounter()
  local function noop() end
  local usable = false
  local env = {
    CurrentRun = stock.CurrentRun, MapState = stock.MapState, RoomData = { [room.Name] = {} },
    EnemyData = { NPC_Artemis_Field_01 = { Name = "NPC_Artemis_Field_01", DamageType = "Ally",
      RequiredRoomInteraction = true, OnUsedFunctionName = "UseLoot" } },
    DeepCopyTable = function(data)
      local copy = {}
      for key, value in pairs(data) do copy[key] = value end
      return copy
    end,
    GetRandomValue = function(ids) return ids[1] end, GetIds = function() return { 90 } end,
    SetAlpha = noop, SetAnimation = noop, SetThingProperty = noop, thread = noop, wait = noop,
    ArtemisPreSpawnPresentation = noop, SetupAI = noop,
    SpawnUnit = function(args) assert(args.Name == "NPC_Artemis_Field_01") return 91 end,
    SetupUnit = function(unit) stock.ActiveEnemies[unit.ObjectId] = unit end,
    UseableOff = function(args) assert(args.Id == 91) usable = false end,
  }
  stock.IsUseable = function(args) return args.Id == 91 and usable end
  assert(load(encounterLogic:sub(allyStart, allyEnd - 1), "retail HandleArtemisSpawn", "t", env))()
  env.HandleArtemisSpawn(encounter, {})
  local ally = assert(stock.MapState.RoomRequiredObjects[91])
  assert(encounter.ArtemisId == 91 and stock.ActiveEnemies[91] == ally)
  return f, native, ally, function() usable = true end
end

do
  local f, native, ally, enableReward = artemisFixture()
  local connectedSurvivor = PrimaryDown.connectedSurvivor
  local guest = { ObjectId = 102, Health = 1 }
  f.stock.expectedAttacker = guest
  f.hero.Health = 0
  f.game.PrimaryAlive = function() return false end
  f.game.CampaignPrimaryDown = function() return true end
  PrimaryDown.connectedSurvivor = function(_, _, _, seat)
    assert(not seat or seat == 2)
    return guest, f.session.slots[2], 2
  end
  local thirdWave = f.spawn(2, "Brawler")
  local offer = assert(encounterOffer(f))
  assert(offer.key == "ArtemisCombatF" and offer.wave == "3" and offer.survivorSeat == "2")
  local legacy = assert(find(f.report(), "method", "kill"))
  assert(legacy.campaignOffer)
  -- The encounter quote survives the native change from Kill to Damage.
  thirdWave.IsDead = true
  local replacement = f.spawn(3, "Brawler_Elite")
  replacement.HealthBuffer = 330
  local damage = assert(find(f.report(), "method", "damage"))
  assert(damage.campaignOffer and damage.campaignOffer ~= legacy.campaignOffer)
  assert(encounterOffer(f).campaignOffer == offer.campaignOffer)
  assert(f.submit("artemis", offer.campaignOffer))
  f.scheduled[1]()
  assert(replacement.HealthBuffer == 0 and not replacement.IsDead)
  assert(encounterAck(f, "artemis").state == "accepted" and #f.scheduled == 2)
  f.scheduled[2]()
  assert(replacement.IsDead)
  f.encounter.CurrentWaveNum = 4
  local final = f.spawn(4, "Brawler")
  assert(encounterAck(f, "artemis").state == "accepted" and #f.scheduled == 3)
  f.scheduled[3]()
  assert(final.IsDead and not ally.IsDead and f.stock.MapState.RoomRequiredObjects[91] == ally)
  assert(encounterAck(f, "artemis").encounterCompleted == "false" and not f.stock.IsUseable({ Id = 91 }))
  assert(coroutine.resume(native)) -- Stock end events own the transition out of combat.
  enableReward()
  assert(encounterAck(f, "artemis").state == "accepted")
  assert(coroutine.resume(native))
  local ack = encounterAck(f, "artemis")
  assert(ack.state == "completed" and ack.lastWave == "4" and ack.workerSettled == "true")
  assert(ack.workerStarted == "3" and ack.workerReturned == "3" and ack.deaths == "2" and ack.armorSteps == "1")
  assert(f.stock.MapState.RoomRequiredObjects[91] == ally and f.stock.IsUseable({ Id = 91 }))
  assert(table.concat(f.calls, ",") == "Damage:3,Kill:3,Kill:4")
  PrimaryDown.connectedSurvivor = connectedSurvivor
  print("ok stock Artemis registration and survivor clear across waves preserve the ally and reward")
end

for _, change in ipairs({
  function(f) f.stock.MapState.RoomRequiredObjects[92] = { Name = "UnrelatedRequiredObject" } end,
  function(f) f.stock.MapState.RoomRequiredObjects[91] = { Name = "NPC_Artemis_Field_01", ObjectId = 91 } end,
  function(f) f.encounter.ActiveSpawns[91] = true end,
  function(f) f.stock.ActiveEnemies[91].OnUsedFunctionName = "OtherUse" end,
  function(f) f.encounter.Name = "ArtemisCombatIntro" end,
  function(f) f.encounter.Name = "ArtemisCombatG" end,
}) do
  local f = artemisFixture()
  f.spawn(2, "Brawler")
  local offer = assert(encounterOffer(f))
  f.stock.EncounterData.ArtemisCombatIntro = {}
  f.stock.EncounterData.ArtemisCombatG = {}
  change(f)
  assert(not encounterOffer(f) and not f.submit("invalid-artemis", offer.campaignOffer))
  assert(#f.scheduled == 0)
end

do
  local f, _, _, enableReward = artemisFixture()
  f.spawn(2, "Brawler")
  assert(f.submit("artemis-ready", assert(encounterOffer(f)).campaignOffer))
  enableReward()
  f.scheduled[1]()
  assert(#f.calls == 0 and encounterAck(f, "artemis-ready").reason == "stock_encounter_clear_protected_room")
end

do
  local f = fixture(true)
  local nativeEncounter = f.startNativeEncounter()
  local spawn = f.spawn(2, "Guard")
  spawn.YieldKill = true
  local armor = f.spawn(3, "Mage_Elite")
  armor.HealthBuffer, armor.HitShields = 155, 1
  local later = f.spawn(4, "Screamer")
  later.ActivationFinished = false
  local quoted = assert(encounterOffer(f))
  assert(quoted.kind == "clear" and quoted.wave == "2")
  assert(f.submit("sustained", quoted.campaignOffer))
  assert(#f.scheduled == 2)
  local first = coroutine.create(f.scheduled[1])
  assert(coroutine.resume(first))
  f.scheduled[2]()
  later.ActivationFinished = true
  local pending = encounterAck(f)
  assert(pending.state == "accepted" and pending.workerStarted == "2" and pending.workerReturned == "1")
  assert(pending.resolved == "0" and #f.scheduled == 2 and not later.IsDead)
  assert(armor.HitShields == 0 and armor.HealthBuffer == 155 and not armor.IsDead)
  assert(coroutine.resume(first))
  assert(encounterAck(f).state == "accepted" and #f.scheduled == 4)
  f.scheduled[3]()
  f.scheduled[4]()
  assert(armor.HealthBuffer == 0 and f.armorBreaks[3] and not armor.IsDead)
  assert(later.IsDead and encounterAck(f).state == "accepted" and #f.scheduled == 5)
  f.scheduled[5]()
  assert(armor.IsDead and encounterAck(f).state == "accepted")
  f.encounter.CurrentWaveNum = 3
  local nextWave = f.spawn(5, "Guard")
  assert(encounterAck(f).state == "accepted" and #f.scheduled == 6)
  f.scheduled[6]()
  local alive = encounterAck(f)
  assert(nextWave.IsDead and alive.state == "accepted" and alive.encounterCompleted == "false")
  assert(coroutine.resume(nativeEncounter))
  assert(encounterAck(f).state == "accepted")
  assert(coroutine.resume(nativeEncounter))
  local ack = encounterAck(f)
  assert(ack.state == "completed" and ack.reason == "stock_encounter_clear_completed")
  assert(ack.workerSettled == "true" and ack.workerPending == "0" and ack.workerInFlight == "0")
  assert(ack.batches == "4" and ack.workerStarted == "6" and ack.workerReturned == "6")
  assert(ack.targets == "6" and ack.resolved == "6" and ack.deaths == "4" and ack.armorSteps == "2")
  assert(ack.wave == "2" and ack.lastWave == "3" and ack.encounterCompleted == "true")
  assert(find(f.report(), "campaignWorld", "1").encounterState == "complete")
  assert(table.concat(f.calls, ",") == "Kill:2,Damage:3,Damage:3,Kill:4,Kill:3,Kill:5")
  print("ok sustained stock clear", ack.batches, ack.workerStarted, ack.workerReturned, ack.deaths, ack.armorSteps,
    ack.wave, ack.lastWave, ack.encounterCompleted)
end

for _, test in ipairs({
  { reason = "stock_clear_attacker_changed", change = function(f) f.hero.Health = 0 end },
  { reason = "stock_encounter_clear_scope_changed", change = function(f) f.stock.SessionState.MapLoads = 43 end },
  { reason = "stock_encounter_clear_scope_changed", change = function(f)
    f.stock.CurrentRun.CurrentRoom.Encounter = { Name = f.encounter.Name }
  end },
  { reason = "stock_encounter_clear_paused", change = function(f) f.stock.SessionMapState.IsPaused = true end },
  { reason = "stock_encounter_clear_reloaded", change = function(f)
    f.game.CampaignEncounterTargets = function(self, ...) return Game.CampaignEncounterTargets(self, ...) end
  end },
  { reason = "stock_encounter_clear_protected_room", change = function(f) f.stock.pin = true end },
  { reason = "stock_encounter_clear_protected_room", change = function(f)
    f.stock.MapState.RoomRequiredObjects[99] = { Name = "SoulPylon" }
  end },
  { reason = "stock_clear_roster_changed", change = function(f)
    assert(Session.release(f.session, 4) and Session.join(f.session, "Player4", 4))
  end },
}) do
  local f = fixture(true)
  f.spawn(2, "Guard").YieldKill = true
  local untouched = f.spawn(3, "Guard")
  local quote = assert(encounterOffer(f))
  assert(f.submit("sustained", quote.campaignOffer))
  local worker = coroutine.create(f.scheduled[1])
  assert(coroutine.resume(worker))
  test.change(f)
  f.scheduled[2]()
  assert(#f.calls == 1 and not untouched.IsDead)
  assert(coroutine.resume(worker))
  local ack = encounterAck(f)
  assert(ack.state == "failed" and ack.encounterCompleted == "false")
  if f.stock.SessionState.MapLoads == 43 then
    assert(ack.reason == "stock_clear_room_departed" and ack.workerSettled == "false" and ack.resolved == "0")
  else
    assert(ack.reason == test.reason, tostring(ack.reason))
    assert(ack.workerStarted == "1" and ack.workerReturned == "1" and ack.workerSettled == "true")
  end
  if test.reason == "stock_encounter_clear_paused" then
    f.stock.SessionMapState.IsPaused = false
    local fresh = assert(encounterOffer(f))
    assert(not f.submit("sustained", quote.campaignOffer))
    assert(fresh.campaignOffer ~= quote.campaignOffer and f.submit("resumed", fresh.campaignOffer))
    f.scheduled[3]()
    assert(untouched.IsDead and encounterAck(f, "resumed").state == "accepted")
  end
end

do
  local f = fixture(true)
  f.spawn(2, "Guard")
  f.stock.pin = true
  assert(not encounterOffer(f) and clear(f).method == "kill")
  f.stock.pin = false
  local quoted = assert(encounterOffer(f))
  f.spawn(3, "Guard_Elite").OnDeathFunctionName = "ScriptedDeath"
  f.stock.ActiveEnemies[2].IsDead = true
  assert(not f.submit("stale-sustained", quoted.campaignOffer))
  assert(#f.scheduled == 0 and clear(f).method == "damage")
  f.stock.ActiveEnemies[3].IsDead = true
  f.spawn(4, "Guard")
  local restored = assert(encounterOffer(f))
  assert(restored.campaignOffer ~= quoted.campaignOffer and f.submit("restored", restored.campaignOffer))
  f.scheduled[1]()
  assert(encounterAck(f, "restored").state == "accepted")
  f.stock._worldTime = 22.1
  assert(encounterAck(f, "restored").reason == "stock_encounter_clear_no_progress")
end

local function g10Handoff(effect)
  local f = fixture(true)
  f.spawn(2, "Brawler")
  assert(f.submit("g10", assert(encounterOffer(f)).campaignOffer))
  f.scheduled[1]()
  f.encounter.CurrentWaveNum = 3
  local screamer = f.spawn(9, "Screamer")
  screamer.OnDamagedFunctionName = "SurroundAIRetaliate"
  local guarded = f.spawn(10, "Mage")
  guarded.OnDeathFunctionName = "FixtureDeath"
  if effect then guarded.ActiveEffects = { [effect] = 1 } end
  local mageOne, mageTwo = f.spawn(11, "Mage"), f.spawn(12, "Mage")
  assert(encounterAck(f, "g10").state == "accepted")
  assert(#f.scheduled == 4)
  for i = 2, 4 do f.scheduled[i]() end
  assert(screamer.IsDead and mageOne.IsDead and mageTwo.IsDead and not guarded.IsDead)
  local ack = encounterAck(f, "g10")
  assert(ack.reason == "stock_encounter_clear_protected_enemy" and ack.workerSettled == "true")
  assert(ack.method == "encounter" and ack.lastWave == "3" and ack.encounterCompleted == "false")
  assert(ack.protectedId == "10" and ack.protectedName == "Mage")
  assert(ack.protectedReason == (effect and "ActiveEffects.Fixture_Shock" or "OnDeathFunctionName"))
  assert(ack.workerStarted == "4" and ack.workerReturned == "4" and ack.deaths == "4")
  return f, guarded
end

do
  local f = g10Handoff("Fixture Shock")
  assert(clear(f).clearFallback == "g10")
end

do
  local f, guarded = g10Handoff()
  local fallback = clear(f)
  assert(fallback.clearFallback == "g10" and fallback.method == "damage" and not encounterOffer(f))
  assert(not f.submit("g10", fallback.campaignOffer))
  assert(not f.submit("unissued", "stale-token") and clear(f).clearFallback == "g10")
  local stockCallbacks = 0
  f.stock.FixtureDeath = function(unit)
    assert(unit == guarded)
    stockCallbacks = stockCallbacks + 1
  end
  assert(f.submit("new-legacy", fallback.campaignOffer) and #f.scheduled == 5)
  f.scheduled[5]()
  assert(encounterAck(f, "new-legacy").reason == "stock_clear_returned")
  assert(encounterAck(f, "g10").state == "failed" and stockCallbacks == 1 and guarded.IsDead)
  assert(not clearOffer(f.report()) and not f.encounter.Completed)
  print("ok G10 ordinary peers, drained protected failure and exact fresh legacy Damage callback")
end

for _, invalidate in ipairs({
  function(f) f.encounter.CurrentWaveNum = 4 end,
  function(f) f.hero.Health = 0 end,
  function(f) assert(Session.release(f.session, 4) and Session.join(f.session, "Player4", 4)) end,
  function(f)
    local room = f.stock.CurrentRun.CurrentRoom
    room.Encounter = { Name = f.encounter.Name, EncounterType = "Default", Generated = true,
      InProgress = true, CurrentWaveNum = 3, ActiveSpawns = f.encounter.ActiveSpawns }
    room.ActiveEncounters = { room.Encounter }
    f.stock.ActiveEnemies[10].Encounter = room.Encounter
  end,
}) do
  local f = g10Handoff()
  local quoted = clear(f)
  assert(quoted.clearFallback == "g10")
  invalidate(f)
  local fresh = clearOffer(f.report())
  assert(not fresh or fresh.clearFallback == nil)
  assert(not f.submit("invalid-legacy", quoted.campaignOffer) and #f.scheduled == 4)
end

do
  local f = fixture(true)
  f.spawn(2, "Guard")
  assert(f.submit("phase", assert(encounterOffer(f)).campaignOffer))
  f.scheduled[1]()
  local boss = f.spawn(3, "Hecate")
  boss.IsBoss, boss.Phases, boss.CurrentPhase = true, 2, 1
  local clean = f.spawn(4, "Guard")
  assert(encounterAck(f, "phase").protectedName == "Hecate")
  local legacy = clear(f)
  assert(legacy.clearFallback == nil and not clean.IsDead and not boss.IsDead and #f.scheduled == 1)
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

local function fogFixture()
  local f = fixture()
  local room = f.stock.CurrentRun.CurrentRoom
  room.Name, f.game.roomLoad.name, f.game.map = "F_MiniBoss02", "F_MiniBoss02", "F_MiniBoss02"
  room.ActiveEncounters = { f.encounter }
  f.encounter.Name = "MiniBossFogEmitter"
  local fog = f.spawn(1000001, "FogEmitter_Elite")
  fog.IsAggroed, fog.Health, fog.MaxHealth, fog.HealthBuffer = false, 510, 510, 1450
  fog.DefaultAIData, fog.AdditionalAIFunctions = { FogRadius = 725 }, { "FogAI" }
  fog.InvulnerableFlags, fog.NativeInvulnerable = { Generic = true }, true
  f.stock.RequiredKillEnemies = { [fog.ObjectId] = fog }
  return f, fog
end

do
  local fogData, fogAI, encounters = retail("EnemyData_FogEmitter"), retail("EnemyAILogic"), retail("EncounterData")
  contains(fogData, 'AdditionalAIFunctions = { "FogAI" }')
  contains(fogData, "FogRadius = 725")
  contains(fogData, "HealthBuffer = 1450")
  contains(fogAI, 'local distanceNotify = "WithinFogDistance"..enemy.ObjectId')
  contains(fogAI, "SetUnitInvulnerable( enemy )")
  contains(encounters, 'CancelSpawnsOnKill = { "FogEmitter_Elite" }')
  contains(combat, "RequiredKillEnemies[victim.ObjectId] = nil")
  contains(combat, "CheckAllRequiredKillEnemiesDead( victim.Encounter )")

  if arg[2] then
    local snapshot = assert(io.open(arg[2], "r"))
    local source = snapshot:read("*a")
    snapshot:close()
    local world = assert(source:match("campaignWorld=[^\r\n]+"))
    local enemy = assert(source:match("campaignFact=blockedEnemy[^\r\n]+"))
    local clearAck = assert(source:match("campaignAck=rd33bffd3cadc43408a414c61f53e90e4[^\r\n]+"))
    contains(world, "generation=65")
    contains(world, "map=F_MiniBoss02")
    contains(world, "encounter=MiniBossFogEmitter")
    contains(world, "wave=2")
    contains(enemy, "key=FogEmitter_Elite")
    contains(enemy, "hp=510")
    contains(enemy, "id=1000001")
    contains(enemy, "value=enemy_invulnerable_flags")
    contains(clearAck, "token=c1761")
    contains(clearAck, "resolved=3")
  end

  local f, fog = fogFixture()
  function f.stock.Kill(unit, args)
    assert(unit == fog and args.triggeredById == fog.ObjectId and args.AttackerTable == f.hero)
    assert(args.AttackerId == f.hero.ObjectId and fog.InvulnerableFlags.Generic and fog.HealthBuffer == 1450)
    f.calls[#f.calls + 1] = "Kill"
    unit.IsDead = true
    f.stock.ActiveEnemies[unit.ObjectId] = nil
    f.stock.RequiredKillEnemies[unit.ObjectId] = nil
    f.encounter.ActiveSpawns[unit.ObjectId] = nil
  end
  local quote = clear(f)
  assert(quote.method == "kill" and quote.wave == "2" and quote.key == "MiniBossFogEmitter")
  assert(f.submit("fog-clear", quote.campaignOffer) and #f.scheduled == 1)
  f.scheduled[1]()
  local ack = assert(find(f.report(), "campaignAck", "fog-clear"))
  assert(ack.state == "completed" and ack.reason == "stock_clear_returned" and ack.resolved == "1")
  assert(ack.workerStarted == "1" and ack.workerReturned == "1" and #f.calls == 1)
  assert(not clearOffer(f.report()) and not f.encounter.Completed)
end

for _, invalidate in ipairs({
  function(f, fog) fog.InvulnerableFlags.Phase = true end,
  function(f, fog) fog.UntargetableFlags = { Generic = true } end,
  function(f, fog) fog.IsBoss, fog.Phases = true, 2 end,
  function(f, fog) f.stock.RequiredKillEnemies[fog.ObjectId] = {} end,
  function(f, fog) f.encounter.ActiveSpawns[fog.ObjectId] = nil end,
  function(f) f.encounter.CurrentWaveNum = 1 end,
  function(f) f.encounter.Name = "MiniBossFogEmitter_Shrine" end,
  function(f) f.stock.CurrentRun.IsDreamRun = true end,
}) do
  local f, fog = fogFixture()
  invalidate(f, fog)
  assert(not clearOffer(f.report()) and #f.scheduled == 0)
end

do
  local f, fog = fogFixture()
  assert(f.submit("invalidated-fog", clear(f).campaignOffer))
  fog.InvulnerableFlags.Script = true
  f.scheduled[1]()
  assert(f.game:KillAllReceipt().workerStarted == 0 and #f.calls == 0)
end

do
  local f, fog = fogFixture()
  f.stock.Kill = function(unit)
    unit.IsDead = true
    f.stock.RequiredKillEnemies[unit.ObjectId] = nil
    f.encounter.ActiveSpawns[unit.ObjectId] = nil
  end
  assert(f.submit("partial-fog-death", clear(f).campaignOffer))
  f.scheduled[1]()
  local ack = assert(find(f.report(), "campaignAck", "partial-fog-death"))
  assert(ack.state == "failed" and ack.resolved == "0" and ack.workerReturned == "1")
  assert(f.stock.ActiveEnemies[fog.ObjectId] == fog)
end

local function hecateFixture(continuous)
  local f = fixture(continuous)
  local room = f.stock.CurrentRun.CurrentRoom
  room.Name, f.game.roomLoad.name, f.game.map = "F_Boss01", "F_Boss01", "F_Boss01"
  room.ActiveEncounters = { f.encounter }
  f.encounter.Name, f.encounter.EncounterType = "BossHecate01", "Boss"
  f.encounter.WipeEnemiesOnKill, f.encounter.CurrentWaveNum = "Hecate", nil
  local boss = f.spawn(510167, "Hecate")
  boss.Encounter, boss.Health, boss.MaxHealth = nil, 6050, 6050
  boss.Groups, boss.IsBoss, boss.AIStages = { "NPCs", "GroundEnemies" }, true, { {}, {} }
  boss.OnDeathFunctionName, boss.OnDeathFunctionArgs = "HecateKillPresentation", {}
  f.stock.HecateKillPresentation = function() end
  f.stock.RequiredKillEnemies = { [boss.ObjectId] = boss }
  return f, boss, room
end

local function hecateAddFixture()
  local f, boss, room = hecateFixture(true)
  local child = { Name = "HecateSpawns01", CurrentWaveNum = 1, ActiveSpawns = {} }
  f.stock.EncounterData[child.Name] = {}
  local started = f.startNativeEncounter(child)
  local achievements = {}
  f.stock.CheckAchievement = function(_, args) achievements[#achievements + 1] = args.Name end
  f.stock.Kill = function(unit, args)
    assert(unit == boss or unit.Encounter == child)
    local attacker = f.stock.expectedAttacker or f.hero
    assert(args.AttackerTable == attacker and args.AttackerId == attacker.ObjectId)
    assert(not args.SkipOnDeathFunction and (unit.HealthBuffer or 0) == 0)
    room.Kills[unit.Name] = (room.Kills[unit.Name] or 0) + 1
    unit.IsDead = true
    f.stock[unit.OnDeathFunctionName](unit, unit.OnDeathFunctionArgs)
    f.stock.ActiveEnemies[unit.ObjectId], f.stock.RequiredKillEnemies[unit.ObjectId] = nil, nil
    if unit.Encounter then unit.Encounter.ActiveSpawns[unit.ObjectId] = nil end
  end
  local function witch(id, elite)
    local unit = f.spawn(id, elite and "LightRanged_Elite" or "LightRanged", child)
    unit.OnDeathFunctionName, unit.OnDeathFunctionArgs = "CheckAchievement", { Name = "AchKillWitchAsSheep" }
    if elite then unit.HealthBuffer = 130 end
    f.stock.RequiredKillEnemies[id] = unit
    return unit
  end
  local first = witch(1000004)
  assert(not encounterOffer(f))
  local bossQuote = clear(f)
  assert(bossQuote.method == "guardianKill" and f.submit("hecate", bossQuote.campaignOffer))
  assert(not encounterOffer(f))
  f.scheduled[1]()
  local death = encounterAck(f, "hecate")
  assert(death.state == "completed" and death.targetDead == "true")
  return f, child, started, first, witch, achievements
end

do
  contains(retail("EncounterData"), "HecateSpawns01 =")
  contains(retail("EncounterSets"), "EncounterEventsBossSpawnedEncounter =")
  contains(retail("EnemyData_LightRanged"), 'OnDeathFunctionArgs = { Name = "AchKillWitchAsSheep", }')
  local f, child, native, first, witch, achievements = hecateAddFixture()
  local offer = assert(encounterOffer(f))
  assert(offer.key == child.Name and offer.wave == "1" and offer.guardianParent == "BossHecate01"
    and offer.guardianActor == "510167")
  assert(f.submit("child", offer.campaignOffer))
  f.scheduled[2]()
  assert(first.IsDead and #achievements == 1)
  local reinforcement = witch(1000005, true)
  assert(encounterAck(f, "child").state == "accepted")
  f.scheduled[3]()
  assert(reinforcement.HealthBuffer == 0 and not reinforcement.IsDead)
  assert(encounterAck(f, "child").state == "accepted")
  f.scheduled[4]()
  assert(reinforcement.IsDead and #achievements == 2)
  assert(encounterAck(f, "child").encounterCompleted == "false")
  assert(coroutine.resume(native))
  local rows = f.report()
  local ack = assert(find(rows, "campaignAck", "child"))
  assert(ack.state == "completed" and ack.encounterCompleted == "true" and ack.workerReturned == "3"
    and ack.guardianParent == "BossHecate01" and ack.guardianActor == "510167" and ack.deaths == "2")
  local complete
  for _, row in ipairs(rows) do
    if row.kind == "guardianChild" and row.value == "complete" then complete = row end
  end
  assert(complete and complete.key == child.Name and complete.detail == "1")
  assert(not f.encounter.Completed and not next(f.stock.MapState.RoomRequiredObjects))
  print("ok Hecate's real child scope clears late witches and preserves achievement and parent settlement")
end

do
  local f, child = hecateAddFixture()
  local candidate = assert(encounterOffer(f))
  child.ForceEnd = true
  assert(not encounterOffer(f) and not f.submit("ended-child", candidate.campaignOffer))
  assert(#f.scheduled == 1)
end

do
  local f, child, native, first, witch = hecateAddFixture()
  local second = witch(1000005)
  assert(f.submit("original-child", assert(encounterOffer(f)).campaignOffer))
  f.scheduled[2]()
  assert(first.IsDead ~= second.IsDead)
  local survivor = { ObjectId = 104, Health = 1 }
  local connectedSurvivor = PrimaryDown.connectedSurvivor
  f.hero.Health = 0
  f.game.PrimaryAlive = function() return false end
  f.game.CampaignPrimaryDown = function() return true end
  PrimaryDown.connectedSurvivor = function(_, _, _, seat)
    assert(not seat or seat == 4)
    return survivor, f.session.slots[4], 4
  end
  f.scheduled[3]()
  local failed = encounterAck(f, "original-child")
  assert(failed.state == "failed" and failed.reason == "stock_clear_attacker_changed"
    and failed.workerSettled == "true" and failed.workerStarted == "1" and failed.workerReturned == "1")
  local offer = assert(encounterOffer(f))
  assert(offer.key == child.Name and offer.guardianActor == "510167" and offer.survivorSeat == "4"
    and offer.survivorActor == "104" and offer.clearSettled == "original-child" and not offer.clearPriorWave)
  f.stock.expectedAttacker = survivor
  assert(f.submit("surviving-child", offer.campaignOffer))
  f.scheduled[4]()
  assert(first.IsDead and second.IsDead and coroutine.resume(native))
  assert(encounterAck(f, "surviving-child").state == "completed")
  assert(encounterAck(f, "original-child").state == "failed")
  PrimaryDown.connectedSurvivor = connectedSurvivor
  print("ok the living original seat can take over an exact drained Hecate child")
end

do
  contains(retail("EnemyData_Hecate"), 'OnDeathFunctionName = "HecateKillPresentation"')
  contains(retail("EnemyData_Hecate"), "EndSpawnEncounterOnDeath = true")
  contains(retail("EncounterData"), 'WipeEnemiesOnKill = "Hecate"')
  contains(retail("PresentationBiomeF"), "PlayTextLines( unit, textLines )")
  contains(combat, "DestroyRequiredKills( { BlockLoot = true, SkipIds = { victim.ObjectId } } )")
  contains(combat, 'notifyExistingWaiters( "RequiredEnemyKilled" )')
  local f, boss, room = hecateFixture()
  local stock = f.stock
  stock.ActiveScreens, stock.NotifyResultsTable = {}, {}
  stock.GetTopScreen = function() return stock.ActiveScreens.Dialog end
  stock.HasWaitUntil = function(event) return event == "NarrativeLineNextInput" and stock.ActiveScreens.Dialog ~= nil end
  stock.DisplayTextLine = function() end
  stock.CancelNotify = function() end
  stock.notifyExistingWaiters = function() end
  local seenDeath
  stock.HecateKillPresentation = function(unit)
    seenDeath = unit
    local screen = { Name = "Dialog", ClipboardText = "HecateBossOutro01" }
    stock.ActiveScreens.Dialog = screen
    stock.DisplayTextLine(screen, unit, {})
    coroutine.yield()
    stock.ActiveScreens.Dialog = nil
  end
  stock.Kill = function(unit, args)
    assert(unit == boss and args.AttackerTable == f.hero and args.AttackerId == f.hero.ObjectId)
    assert(unit.Health == 6050 and not args.SkipOnDeathFunction)
    room.Kills[unit.Name] = 1
    unit.IsDead = true
    stock[unit.OnDeathFunctionName](unit, unit.OnDeathFunctionArgs)
    stock.ActiveEnemies[unit.ObjectId], stock.RequiredKillEnemies[unit.ObjectId] = nil, nil
  end
  f.spawn(3, "Mage").Encounter = f.encounter
  local quote = clear(f)
  assert(quote.method == "guardianKill" and quote.targetId == "510167" and quote.wave == "none")
  local fact = assert(find(f.report(), "campaignFact", "guardianTarget"))
  assert(fact.id == quote.targetId and fact.value == "alive" and fact.hp == "6050" and fact.transitioning == "false")
  boss.AIStageActive, boss.AIEndHealthThreshold = 1, 0.66
  assert(clear(f).campaignOffer == quote.campaignOffer)
  assert(f.submit("fast-hecate", quote.campaignOffer) and #f.scheduled == 1)
  local worker = coroutine.create(f.scheduled[1])
  assert(coroutine.resume(worker))
  assert(seenDeath == boss and coroutine.status(worker) == "suspended")
  local rows = f.report()
  local ack = assert(find(rows, "campaignAck", "fast-hecate"))
  assert(ack.state == "accepted" and not ack.targetDead and ack.workerInFlight == "1")
  local line = assert(find(rows, "kind", "advance"))
  assert(line.parentRequest == "fast-hecate" and line.sourceId == quote.targetId)
  assert(f.submit("fast-hecate-line", line.campaignOffer))
  assert(coroutine.resume(worker) and coroutine.status(worker) == "dead")
  ack = assert(find(f.report(), "campaignAck", "fast-hecate"))
  assert(ack.state == "completed" and ack.reason == "stock_clear_returned" and ack.targetDead == "true")
  assert(ack.method == "guardianKill" and ack.targetId == quote.targetId and ack.targetName == "Hecate")
  assert(ack.workerStarted == "1" and ack.workerReturned == "1" and not f.encounter.Completed)
  assert(not f.submit("fast-hecate-replay", quote.campaignOffer))
end

for _, invalidate in ipairs({
  function(f, boss) f.stock.RequiredKillEnemies[boss.ObjectId] = {} end,
  function(f) f.stock.CurrentRun.IsDreamRun = true end,
  function(f, boss) boss.OnDeathFunctionName = "CustomDeath" end,
  function(f, boss) boss.InTransition = true end,
  function(f, boss) boss.ActivationFinished = false end,
  function(f) f.encounter.Name = "OtherBoss" end,
}) do
  local f, boss = hecateFixture()
  invalidate(f, boss)
  local quote = clearOffer(f.report())
  assert(not quote or quote.method ~= "guardianKill")
end

do
  local f, boss = hecateFixture()
  f.stock.Kill = function(unit) unit.IsDead = true end
  assert(f.submit("unconfirmed-guardian", clear(f).campaignOffer))
  f.scheduled[1]()
  local ack = assert(find(f.report(), "campaignAck", "unconfirmed-guardian"))
  assert(ack.state == "failed" and not ack.targetDead and ack.resolved == "0")
  assert(f.stock.ActiveEnemies[boss.ObjectId] == boss)
end

do
  local stockCases = {
    { "G_Boss01", "BossScylla01", "Scylla", "ScyllaKillPresentation" },
    { "G_Boss02", "BossScylla02", "Scylla", "ScyllaKillPresentation" },
    { "H_Boss01", "BossInfestedCerberus01", "InfestedCerberus", "InfestedCerberusKillPresentation" },
    { "H_Boss02", "BossInfestedCerberus02", "InfestedCerberus", "InfestedCerberusKillPresentation" },
    { "I_Boss01", "BossChronos01", "Chronos", "ChronosKillPresentation" },
    { "I_Boss01", "BossChronos02", "Chronos", "ChronosKillPresentation" },
    { "N_Boss01", "BossPolyphemus01", "Polyphemus", "GenericBossKillPresentation" },
    { "N_Boss02", "BossPolyphemus02", "Polyphemus", "GenericBossKillPresentation" },
    { "O_Boss01", "BossEris01", "Eris", "ErisKillPresentation" },
    { "O_Boss02", "BossEris02", "Eris", "ErisKillPresentation" },
    { "P_Boss01", "BossPrometheus01", "Prometheus", "PrometheusKillPresentation" },
    { "P_Boss01", "BossPrometheus02", "Prometheus", "PrometheusKillPresentation" },
    { "Q_Boss01", "BossTyphonHead01", "TyphonHead", "TyphonHeadKillPresentation" },
    { "Q_Boss02", "BossTyphonHead02", "TyphonHead", "TyphonHeadKillPresentation" },
  }
  local encounters = retail("EncounterData_Boss")
  contains(retail("EnemyData_Scylla"), "GroupHealthBarOwner = true")
  contains(retail("PresentationBiomeG"), 'Activate({ Names = { "EndConcert" } })')
  contains(retail("PresentationBiomeP"), "thread( Kill, ActiveEnemies[unit.ComboPartnerId]")
  contains(retail("PresentationBiomeI"), "OpenRunClearScreen()")
  contains(retail("PresentationBiomeQ"), "OpenRunClearScreen()")
  contains(retail("RoomDataQ"), 'OnRoomRewardSpawnedFunctionName = "CheckTyphonReward"')
  for _, case in ipairs(stockCases) do
    local map, encounter, name, callback = table.unpack(case)
    contains(retail("RoomData" .. map:sub(1, 1)), encounter)
    contains(encounters, 'WipeEnemiesOnKill = "' .. name .. '"')
    contains(retail("EnemyData_" .. name), 'OnDeathFunctionName = "' .. callback .. '"')
    local f, boss, room = hecateFixture()
    local stock = f.stock
    room.Name, f.game.roomLoad.name, f.game.map = map, map, map
    f.encounter.Name, f.encounter.WipeEnemiesOnKill = encounter, name
    boss.Name, boss.OnDeathFunctionName = name, callback
    stock[callback] = function(unit) assert(unit == boss) end
    if name == "Scylla" then
      f.encounter.UseGroupHealthBar, f.encounter.GroupHealth = true, 5000
      stock.AudioState, stock.GameState.ScyllaDefeatMusicRecord = {MusicName = "StockMusic"}, {}
      boss.UseGroupHealthBar = true
      local drummer = f.spawn(3, "SirenDrummer")
      drummer.UseGroupHealthBar = true
      f.encounter.HealthBarUnitIds = {drummer.ObjectId}
      local offer = clearOffer(f.report())
      assert(not offer or offer.method ~= "guardianKill")
      boss.GroupHealthBarOwner = true
      offer = clearOffer(f.report())
      assert(not offer or offer.method ~= "guardianKill")
      f.encounter.HealthBarUnitIds[2] = boss.ObjectId
    end
    stock.Kill = function(unit, args)
      assert(unit == boss and args.AttackerTable == f.hero and not args.SkipOnDeathFunction)
      room.Kills[name], unit.IsDead = 1, true
      stock[callback](unit)
      stock.ActiveEnemies[unit.ObjectId], stock.RequiredKillEnemies[unit.ObjectId] = nil, nil
    end
    local quote = clear(f)
    assert(quote.method == "guardianKill" and quote.targetName == name and quote.key == encounter)
    assert(f.submit("stock-guardian", quote.campaignOffer) and #f.scheduled == 1)
    f.scheduled[1]()
    local ack = assert(find(f.report(), "campaignAck", "stock-guardian"))
    assert(ack.state == "completed" and ack.targetDead == "true" and ack.workerStarted == "1")
    assert(not f.encounter.Completed)
  end
end

do
  local f, scylla, room = hecateFixture()
  local encounter, stock = f.encounter, f.stock
  room.Name, f.game.roomLoad.name, f.game.map = "G_Boss01", "G_Boss01", "G_Boss01"
  room.H2TGuardianVariant = "Scylla"
  encounter.Name, encounter.WipeEnemiesOnKill, encounter.UseGroupHealthBar = "BossScylla01", "Scylla", true
  config.stageName, config.stageMap = "Guardian", room.Name
  config.stageGuardian = { name = "Scylla", encounter = encounter.Name }
  scylla.Name, scylla.Health, scylla.MaxHealth = "Scylla", 7750, 7750
  scylla.OnDeathFunctionName, scylla.GroupHealthBarOwner = "ScyllaKillPresentation", true
  local members = {}
  stock.ActiveEnemies[scylla.ObjectId], stock.RequiredKillEnemies[scylla.ObjectId] = nil, nil
  scylla.ObjectId = 557843
  stock.ActiveEnemies[557843], stock.RequiredKillEnemies[557843], members[557843] = scylla, scylla, scylla
  for _, band in ipairs({ { 558409, "SirenDrummer", 7100 }, { 569244, "SirenKeytarist", 5100 } }) do
    local id, name, health = table.unpack(band)
    local source = retail("EnemyData_" .. name)
    contains(source, 'Groups = { "NPCs", "GroundEnemies" }')
    contains(source, 'OnDeathFunctionName = "SirenKillPresentation"')
    local unit = f.spawn(id, name)
    unit.Encounter, unit.IsBoss = nil, true
    unit.Groups = { "NPCs", "GroundEnemies" }
    unit.Health, unit.MaxHealth, unit.AIStageActive, unit.AIEndHealthThreshold = health, health, 1, 0.5
    unit.OnDeathFunctionName, unit.MusicStem = "SirenKillPresentation", name
    stock.RequiredKillEnemies[id], members[id] = unit, unit
  end
  contains(retail("EncounterData_Boss"), 'GroupHealthBarTypes = { "Scylla", "SirenDrummer", "SirenKeytarist" }')
  contains(combat, "DestroyRequiredKills( { BlockLoot = true, SkipIds = { victim.ObjectId } } )")
  local ended, stinger, silenced = 0, 0, {}
  local function noop() end
  local env = setmetatable({
    GetIdsByType = function(args) return args.Names and { 557843, 558409, 569244 } or {} end,
    CheckRemoveGroupHealthBar = noop, SetAlpha = noop, SpawnObstacle = noop, wait = noop,
    GetDistance = function() return 600 end,
    Activate = function(args) assert(args.Names[1] == "EndConcert"); ended = ended + 1 end,
    GenericBossKillPresentation = function(unit) assert(unit == scylla); stinger = stinger + 1 end,
    GenericPresentation = function(_, args) silenced[args.SetSoundCueValues[1].Name] = true end,
    ShallowCopyTable = function(source)
      local copy = {}
      for id, unit in pairs(source) do copy[id] = unit end
      return copy
    end,
    Contains = function(ids, target) return ids[1] == target end,
    thread = function(fn, ...) fn(...) end,
  }, { __index = function(_, key) return stock[key] or _G[key] end })
  local function bind(source, name, after)
    local first = assert(source:find("function " .. name .. "(", 1, true))
    local last = assert(source:find("function " .. after .. "(", first, true))
    assert(load(source:sub(first, last - 1), "retail " .. name, "t", env))()
  end
  bind(encounterLogic, "SetupGroupHealthBar", "BoatRopeSwing")
  bind(roomLogic, "DestroyRequiredKills", "DisableTrap")
  local presentation = retail("PresentationBiomeG")
  bind(presentation, "SirenKillPresentation", "SirenKillScreenEffects")
  bind(presentation, "ScyllaKillPresentation", "ScyllaSpotlightPresentation")
  stock.ScyllaKillPresentation = env.ScyllaKillPresentation
  stock.AudioState, stock.GameState.ScyllaDefeatMusicRecord = { MusicName = "StockMusic" }, {}
  encounter.GroupHealthBarTypes = { "Scylla", "SirenDrummer", "SirenKeytarist" }
  env.SetupGroupHealthBar(encounter)
  assert(encounter.GroupHealth == 19950)

  -- Frozen views seq25 and seq35: the original damage stops after the
  -- singer's first phase; both musicians retain their registered health.
  scylla.AIStageActive, scylla.AIEndHealthThreshold = 1, 0.5
  local initial = assert(f.game:CampaignKillTargets(42))
  assert(#initial == 1 and initial.method == "guardianKill" and initial[1].unit == scylla)
  scylla.Health, scylla.AIStageActive, scylla.AIEndHealthThreshold = 3874, 2, nil
  encounter.GroupHealth, scylla.InvulnerableFlags = 16074, { Phase = true }
  members[558409].NativeInvulnerable = true

  -- Without the exact group-owner predicate, the stage must not fall back
  -- to an invulnerable singer or independently dispatch either musician.
  scylla.GroupHealthBarOwner = false
  local blocked, _, reasons = f.game:CampaignKillTargets(42)
  assert(#blocked == 0 and reasons[557843].reason == "enemy_invulnerable_flags")
  scylla.GroupHealthBarOwner = true

  local targets = assert(f.game:CampaignKillTargets(42))
  assert(#targets == 1 and targets.method == "guardianKill" and targets[1].unit == scylla,
    "the scoped Guardian stage omitted the native Scylla death entry")
  stock.Damage = function() error("Guardian completion must use the native Kill callback") end
  stock.Kill = function(unit, args)
    assert(members[unit.ObjectId] == unit and not args.SkipOnDeathFunction)
    if unit == scylla then
      assert(args.AttackerTable == f.hero and args.triggeredById == 557843)
      assert(scylla.InvulnerableFlags.Phase and encounter.WipeEnemiesOnKill == unit.Name)
      env.DestroyRequiredKills({ BlockLoot = true, SkipIds = { unit.ObjectId } })
    else
      assert(args.BlockRespawns and args.SkipDeathWeapons)
    end
    room.Kills[unit.Name], unit.IsDead = 1, true
    stock.ActiveEnemies[unit.ObjectId], stock.RequiredKillEnemies[unit.ObjectId] = nil, nil
    env[unit.OnDeathFunctionName](unit, unit.OnDeathFunctionArgs)
  end

  local quote = assert(find(f.report(), "guardianOffer", "c1"))
  assert(quote.method == "guardianKill" and quote.targetId == "557843")
  assert(Campaign.submit(f.game, "guardian", { "env", "guardian", "scylla-native", "42", quote.guardianOffer }))
  assert(#f.scheduled == 1)
  f.scheduled[1]()
  local ack = assert(find(f.report(), "guardianAck", "scylla-native"))
  assert(ack.state == "completed" and ack.targetDead == "true" and ack.workerReturned == "1")
  assert(next(stock.RequiredKillEnemies) == nil and next(stock.ActiveEnemies) == nil)
  assert(silenced.SirenDrummer and silenced.SirenKeytarist and ended == 1 and stinger == 1)
  assert(stock.GameState.ScyllaDefeatMusicRecord.StockMusic and not encounter.Completed)
  print("ok scoped Guardian Scylla uses native band cleanup and concert end; encounter completion remains independent")
end

print("ok mixed Campaign clear uses installed retail armor/hit-shield consumption and scoped worker receipts")
