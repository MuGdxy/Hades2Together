-- Stage-only campaign and Guardian authority (D029).
--
-- tools/prepare-stage.ps1 installs this file as hack/campaign_authority.lua in
-- Campaign, Guardian, Cauldron, EndingCredits and HadesSpear stage packages and
-- sets config.stageCampaignAuthority. hack/game.lua then imports it and calls
-- install(Game, kit). The release mod never carries this file; without it the
-- Campaign* requests and the phase-aware KillAll answer "unsupported".
--
-- kit is game.lua's narrow surface for this module: gameCall, finite, stockId,
-- stockName, activeEnemy, groupIds, killRoom, sameKillRoom, killTarget and
-- settleKill. The plain KillAll, KillAllReceipt and UseWhilePrimaryDown that
-- install replaces stay reachable for requests without a campaign scope.

local GuestInput = import("hack/guest_input.lua")
local GuestTransition = import("hack/guest_transition.lua")
local Guardian = import("hack/guardian_scope.lua")
local PrimaryDown = import("hack/primary_down.lua")
local Session = import("protocol/session.lua")

local CampaignAuthority = {}
local Methods = {}

local gameCall, finite, stockId, stockName, activeEnemy, groupIds
local killRoom, sameKillRoom, killTarget, settleKill
local plainKillAll, plainKillAllReceipt, plainUseWhilePrimaryDown

local function campaignRoomScope(load, generation)
  return config and config.stageName == "Campaign" and config.stageMap == "F_Opening01"
    and config.stagePlayerSeats and load and load.generation == generation
    and rom.game.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false
end

local function phaseAwareKillScope(load, generation)
  return campaignRoomScope(load, generation) or Guardian.room(config, rom.game, load, generation)
end

local function currentGuestDown(self, load, seat, slot)
  local state = GuestInput.states(self)[seat]
  local run = rom.game.CurrentRun
  if state and state.session == self.session and state.slot == slot and state.seatId == seat
    and state.room == load.room and state.load == load.generation and state.run == run
    and state.hero == run.Hero and GuestTransition.isDown(state.actor) then
    return state.actor
  end
end

local function campaignRoster(self, load, prior)
  local roster, seen = {}, {}
  for seat = 1, 4 do
    local slot = self.session.slots[seat]
    local id = slot and slot.connected and self:BindHero(seat)
    local read, exists
    if id then read, exists = gameCall("IdExists", { Id = id }) end
    if not slot or not slot.connected or config.stagePlayerSeats[slot.name] ~= seat then return end
    local down = seat ~= self.hostSeat and currentGuestDown(self, load, seat, slot)
    local actorless = not (stockId(id) and read and exists == true)
    if actorless then
      if not down or not stockId(down.ObjectId) then return end
      id = down.ObjectId
    end
    if seen[id] then return end
    local generation = slot.connectionGeneration or 1
    local member = prior and prior[seat]
    if prior and (not member or member.slot ~= slot or member.id ~= id or member.generation ~= generation) then return end
    seen[id] = true
    roster[seat] = { slot = slot, id = id, generation = generation, actorless = actorless }
  end
  return roster
end

local function campaignClearReservations(self, prior)
  if Session.capacity(self.session) ~= 4 or not config or not config.stagePlayerSeats then return end
  local members = prior or {}
  for seat = 1, 4 do
    local slot = self.session.slots[seat]
    if not slot or not slot.connected or config.stagePlayerSeats[slot.name] ~= seat then return end
    if prior then
      if not members[seat] or members[seat].slot ~= slot or members[seat].generation ~= slot.connectionGeneration then return end
    else
      members[seat] = { slot = slot, generation = slot.connectionGeneration }
    end
  end
  return members
end

function Methods:CampaignPrimaryDown(room)
  local stock = rom.game
  local down = PrimaryDown.active(self, stock)
  local load = down and room and self:LoadedRoom(room)
  return load ~= nil and down.room == room and down.generation == load.generation and down.mapState == load.mapState
end

function Methods:CampaignActorlessDownSeats(room)
  local g = rom.game
  local run = g.CurrentRun
  local hero = run and run.Hero
  local generation = g.SessionState and g.SessionState.MapLoads
  local load = room and self:LoadedRoom(room)
  if not self.session or not Session.isAuthority(self.session) or not campaignRoomScope(load, generation)
    or not hero or not stockId(hero.ObjectId) or run.CurrentRoom ~= room
    or g.CurrentHubRoom or room.Leaving or load.mapState.HandlingDeath then return end
  if not self:CampaignPrimaryDown(room) then
    local read, alive = gameCall("IsAlive", { Id = hero.ObjectId })
    if not self:PrimaryAlive(room, hero) or not finite(hero.Health) or hero.Health <= 0 or not read or alive ~= true then return end
  end
  local roster = campaignRoster(self, load)
  if not roster then return end
  local seats = {}
  for seat = 1, 4 do
    if roster[seat].actorless then seats[#seats + 1] = seat end
  end
  return #seats > 0 and table.concat(seats, "/") or "none"
end

-- The campaign world adds the four-seat reservations and, while the primary
-- is down, the connected survivor that acts for the party.
local function killWorld(self, seat)
  local world, room = killRoom(self)
  if not world then return end
  world.session = self.session
  world.reservations = campaignClearReservations(self)
  if not world.reservations then return end
  local g = rom.game
  local ok, alive = gameCall("IsAlive", { Id = world.heroId })
  if not ok or alive ~= true then return end
  if self:PrimaryAlive(room, world.hero) then return not seat and world or nil end
  if self:CampaignPrimaryDown(room) and type(PrimaryDown.connectedSurvivor) == "function" then
    local attacker, _, survivorSeat = PrimaryDown.connectedSurvivor(self, g, world.load, seat)
    local roster = attacker and campaignRoster(self, world.load)
    if roster and roster[survivorSeat].id == attacker.ObjectId then
      world.attacker, world.attackerId, world.survivorSeat, world.roster = attacker, attacker.ObjectId, survivorSeat, roster
      return world
    end
  end
end

local function sameKillAttacker(self, world)
  local g, load = rom.game, world.load
  local room = load.room
  if not world.survivorSeat then
    local read, alive = gameCall("IsAlive", { Id = world.attackerId })
    return read and alive == true and self:PrimaryAlive(room, world.hero)
  end
  if not config or not config.stagePlayerSeats or type(PrimaryDown.connectedSurvivor) ~= "function" then return false end
  local attacker = PrimaryDown.connectedSurvivor(self, g, load, world.survivorSeat)
  return attacker == world.attacker and attacker.ObjectId == world.attackerId
end

local function sameKillRoster(self, world)
  return self.session == world.session and campaignClearReservations(self, world.reservations) ~= nil
    and (not world.survivorSeat or campaignRoster(self, world.load, world.roster) ~= nil)
end

local function killRoomDeparted(world)
  local g = rom.game
  local generation = g.SessionState and g.SessionState.MapLoads
  return type(generation) == "number" and generation > world.load.generation
end

local function retireClear(request)
  -- Retail can drop suspended nonpersistent threads on room change.
  request.departedWorkers, request.departedInFlight = request.pending, request.workerInFlight
  request.pending = 0
end

-- Only the disposable Campaign and Guardian stages request this policy. The retail Damage path
-- owns threshold transitions, hit shields, phase changes and final death.
local function activeCampaignEncounter(room, encounter)
  if room.Encounter == encounter then return true end
  for _, active in pairs(room.ActiveEncounters) do
    if active == encounter then return true end
  end
  return false
end

local function campaignEncounter(g, world, unit)
  local room = world.load.room
  if unit.Encounter then return unit.Encounter end
  local encounter = room.Encounter
  if not encounter or unit.RoomRequiredObject or unit.DamageType == "Ally" or unit.DamageType == "Neutral" then return end
  if g.RequiredKillEnemies and g.RequiredKillEnemies[unit.ObjectId] == unit then return encounter end
  -- Several guardians are restored through ActivatePrePlaced, which does not
  -- attach unit.Encounter. The encounter's exact stock boss is still scoped.
  if unit.IsBoss and encounter.EncounterType == "Boss" and encounter.WipeEnemiesOnKill == unit.Name then
    return encounter
  end
end

local function campaignBoss(g, world, unit)
  local encounter = unit and campaignEncounter(g, world, unit)
  return encounter and encounter.InProgress and not encounter.Completed and unit.IsBoss
    and encounter.EncounterType == "Boss" and encounter.WipeEnemiesOnKill == unit.Name
end

local campaignDamageScalarFields = {
  "OnDamagedWeaponInterrupt", "OnHealthBufferDepleteFunctionName", "OnDeathFunctionName",
  "OnDeathThreadedFunctionName", "SpawnObstaclesOnDeath", "SpawnUnitOnDeath", "RespawnAtIdOnDeath",
  "EndSpawnEncounterOnDeath", "SkipDeathFunction", "Phases", "AIStages", "AIEndHealthThreshold",
  "AIEndGroupHealthThreshold", "HealthTicks", "IsPolymorphed", "UseGroupHealthBar", "IsBoss", "IsSuperElite",
}
local campaignDamageTableFields = {
  "OnDamagedFunctionNames", "OnDamagedEvents", "OnDamagedFireProjectiles", "OnDeathFireWeapons", "LastStands",
}

local function fishmanRotationEffect(g, unit, name)
  local weapons = g.WeaponData or {}
  local weapon = unit.Name == "FishmanMelee" and weapons.FishmanImpale
    or unit.Name == "FishmanMelee_Elite" and weapons.FishmanImpale_Elite
  return weapon and weapon.AIData and weapon.AIData.PreAttackRotationDampening == 0.04
    and name == unit.Name .. "PreAttackRotationDampening"
end

local function screamerAttackEffect(g, unit, name)
  if unit.Name ~= "Screamer" and unit.Name ~= "Screamer_Elite" then return false end
  local cone = g.WeaponData and g.WeaponData.ScreamerCone
  local ai = cone and cone.AIData
  if not ai then return false end
  local clearsOnHit = false
  for _, clear in ipairs(unit.ClearEffectsOnHitStun or {}) do
    if clear == name then clearsOnHit = true break end
  end
  if not clearsOnHit then return false end
  if name == unit.Name .. "PreAttackRotationDampening" then return ai.PreAttackRotationDampening == 0.8 end
  if name == unit.Name .. "FireRotationDampening" then return ai.FireRotationDampening == 0.25 end
  local definitions, effectType, duration, modifier
  if name == "ScreamerChargeSlow" then
    definitions, effectType, duration, modifier = ai.ApplyEffectsOnPreAttackStart, "SPEED", 1, 0.8
  elseif name == "ScreamerFireSlow" then
    definitions, effectType, duration, modifier = ai.ApplyEffectsOnWeaponFire, "SPEED", 3.8, 1.05
  elseif name == "ScreamerGrip" then
    definitions, effectType, duration, modifier = ai.ApplyEffectsOnWeaponFire, "GRIP", 3.8, 1.3
  else
    return false
  end
  for _, effect in ipairs(definitions or {}) do
    local data = effect.DataProperties
    if effect.EffectName == name and effect.ClearEffectOnHit == true and data and data.Type == effectType
      and data.Duration == duration and data.Modifier == modifier and data.HaltOnEnd == (effectType == "GRIP" and true or nil) then
      -- The remaining keys are written by the native weapon during application.
      for key in pairs(effect) do
        if key ~= "EffectName" and key ~= "ClearEffectOnHit" and key ~= "DataProperties"
          and key ~= "Id" and key ~= "DestinationId" then return false end
      end
      for key in pairs(data) do
        if key ~= "Type" and key ~= "Duration" and key ~= "Modifier"
          and key ~= "HaltOnEnd" and key ~= "TimeModifierFraction" then return false end
      end
      return data.TimeModifierFraction == nil or data.TimeModifierFraction == 1
    end
  end
  return false
end

local function campaignDamageMechanics(g, unit, encounter, witchAchievement, fishmanIntro, fishmanDeathWeapon, continuous)
  local screamerEffects
  for name in pairs(unit.ActiveEffects or {}) do
    local effect = g.EffectData and g.EffectData[name]
    if effect == nil and continuous and screamerAttackEffect(g, unit, name) then
      screamerEffects = screamerEffects or {}
      screamerEffects[name] = true
    elseif (effect == nil and not (fishmanIntro and fishmanRotationEffect(g, unit, name)))
      or effect and effect.OnDamagedFunctionName then
      return "ActiveEffects." .. (tostring(name):gsub("[^%w_.-]", "_")):sub(1, 50)
    end
  end
  -- The ordinary Screamer callback only wakes its retaliation movement.
  if unit.OnDamagedFunctionName and unit.OnDamagedFunctionName ~= "SurroundAIRetaliate" then
    return "OnDamagedFunctionName"
  end
  for _, field in ipairs(campaignDamageScalarFields) do
    if unit[field] and (field ~= "OnDeathFunctionName" or not witchAchievement) then return field end
  end
  for _, field in ipairs(campaignDamageTableFields) do
    if next(unit[field] or {}) and (field ~= "OnDeathFireWeapons" or not fishmanDeathWeapon) then return field end
  end
  if encounter.GroupHealth then return "GroupHealth" end
  if encounter.EncounterType == "Boss" then return "BossEncounter" end
  return nil, screamerEffects
end

-- Reviewed retail families. An elite attribute or a live callback can still
-- move any of these to the individual Damage path.
local ordinaryArmorNames = {
  Guard = true, Guard_Elite = true,
  Radiator = true, Radiator_Elite = true,
  Screamer = true, Screamer_Elite = true,
}

local generatedErebusArmor = {
  Mage = true, Mage_Elite = true,
  Brawler = true, Brawler_Elite = true,
  SiegeVine = true, SiegeVine_Elite = true,
}

local fishmanArmor = {
  FishmanMelee = true, FishmanMelee_Elite = true,
  FishmanRanged = true, FishmanRanged_Elite = true,
}

local oceanusArmor = {
  FishSwarmer = true, FishSwarmer_Elite = true,
  Turtle = true, Turtle_Elite = true,
  Radiator2 = true, Radiator2_Elite = true,
  FishmanRanged = true, FishmanRanged_Elite = true,
}

local defaultEncounterEvents = {
  "EncounterAudio", "HandleEnemySpawns", "CheckForAllEnemiesDead", "PostCombatAudio", "SpawnRoomReward",
}

local function hasDefaultEncounterEvents(encounter)
  local events = encounter.UnthreadedEvents
  if type(events) ~= "table" or #events ~= #defaultEncounterEvents or events.Threaded
    or next(encounter.ThreadedEvents or {}) or next(encounter.PreUnthreadedEvents or {})
    or next(encounter.PostUnthreadedEvents or {}) then return false end
  for i, name in ipairs(defaultEncounterEvents) do
    local event = events[i]
    if type(event) ~= "table" or event.FunctionName ~= name or next(event) ~= "FunctionName"
      or next(event, "FunctionName") then return false end
  end
  return true
end

local function stockFishmanIntro(g, room, encounter)
  if encounter.Name ~= "FishmanIntro" or encounter.Generated or encounter.EncounterType ~= "Default"
    or encounter.ForceEnd or type(encounter.SpawnWaves) ~= "table" or #encounter.SpawnWaves ~= 3
    or not room.Name:match("^G_Combat%d%d$") then return false end
  local data = g.EncounterData and g.EncounterData[encounter.Name]
  if not data or not hasDefaultEncounterEvents(data) or not hasDefaultEncounterEvents(encounter) then return false end
  for _, name in ipairs(room.LegalEncounters or {}) do
    if name == encounter.Name then return true end
  end
  return false
end

local generatedIntros = {
  F = { RadiatorIntro = true, ScreamerIntro = true },
  G = { FishSwarmerIntro = true, TurtleIntro = true },
}

local function stockGeneratedIntro(biome, encounter, data)
  local names = generatedIntros[biome]
  if not names or not names[encounter.Name] or not data or type(data.InheritFrom) ~= "table"
    or encounter.ForceEnd or data.InheritFrom[1] ~= "BaseIntroEncounter"
    or data.InheritFrom[2] ~= "Generated" .. biome or data.InheritFrom[3] then return false end
  -- SetupEncounter can substitute an enemy introduction after the normal
  -- room selection, so these need not be listed in room.LegalEncounters.
  return hasDefaultEncounterEvents(data) and hasDefaultEncounterEvents(encounter)
end

local function oceanusClear(room, encounter, continuous)
  return continuous == encounter and room.Encounter == encounter and room.Name:match("^G_Combat%d%d$") ~= nil
end

local function fishmanDeathWeapon(unit)
  -- Stock Kill still runs HandleDeathWeapon, including its warning and hit.
  local weapons = unit.OnDeathFireWeapons
  return (unit.Name == "FishmanRanged" or unit.Name == "FishmanRanged_Elite")
    and weapons and next(weapons) == 1 and weapons[1] == "FishmanRangedSelfDestruct" and next(weapons, 1) == nil
end

local function hecateChild(encounter)
  return encounter.Name == "HecateSpawns01" or encounter.Name == "HecateSpawns02"
end

local function hecateWitch(unit, encounter, continuous)
  return continuous == encounter and hecateChild(encounter)
    and (unit.Name == "LightRanged" or unit.Name == "LightRanged_Elite")
    and unit.OnDeathFunctionName == "CheckAchievement"
    and unit.OnDeathFunctionArgs and unit.OnDeathFunctionArgs.Name == "AchKillWitchAsSheep"
end

local function campaignOrdinaryWave(room, unit, encounter, witchAchievement, fishmanIntro)
  -- ActiveSpawns is the native roster of the current wave, including any
  -- survivor that the generated encounter deliberately carries forward.
  return (witchAchievement or room.Encounter == encounter and (fishmanIntro and fishmanArmor[unit.Name]
    or encounter.Generated == true and encounter.EncounterType == "Default"))
    and not encounter.ProximitySpawnTriggerType and not encounter.OnKillFunctionName
    and not encounter.WipeEnemiesOnKill and not encounter.WipeEnemiesOnKillAllTypes
    and stockId(encounter.CurrentWaveNum) and unit.Encounter == encounter
    and encounter.ActiveSpawns and encounter.ActiveSpawns[unit.ObjectId] == true
    and unit.ActivationFinished == true and not unit.CannotDieFromDamage
end

local function campaignFogDeath(g, world, unit, encounter)
  local room, id = world.load.room, unit.ObjectId
  if world.run.IsDreamRun
    or world.load.name ~= "F_MiniBoss02" or room.Name ~= "F_MiniBoss02"
    or room.Encounter ~= encounter or encounter.Name ~= "MiniBossFogEmitter" or encounter.CurrentWaveNum ~= 2
    or unit.Name ~= "FogEmitter_Elite" or unit.Encounter ~= encounter or unit.ActivationFinished ~= true
    or not g.RequiredKillEnemies or g.RequiredKillEnemies[id] ~= unit
    or not encounter.ActiveSpawns or encounter.ActiveSpawns[id] ~= true
    or not unit.DefaultAIData or unit.DefaultAIData.FogRadius ~= 725
    or not unit.AdditionalAIFunctions or unit.AdditionalAIFunctions[1] ~= "FogAI"
    or unit.CannotDieFromDamage or (unit.HitShields or 0) > 0 then return false end
  -- FogAI's sole protection is the unqualified stock Generic flag. The
  -- standalone elite has no phase to advance through Damage.
  local flags = unit.InvulnerableFlags or {}
  return flags.Generic == true and next(flags) == "Generic" and next(flags, "Generic") == nil
    or not next(flags) and not g.GetLifeDataValue({ Id = id, Property = "Invulnerable" })
end

-- Only reviewed, self-contained stock death entries belong here. A boss name
-- alone cannot authorize abbreviated combat (e.g. split-body guardians).
local fastGuardian = {
  F_Boss01 = { encounter = "BossHecate01", name = "Hecate", death = "HecateKillPresentation" },
  F_Boss02 = { encounter = "BossHecate02", name = "Hecate", death = "HecateKillPresentation" },
  G_Boss01 = { encounter = "BossScylla01", name = "Scylla", death = "ScyllaKillPresentation", group = true },
  G_Boss02 = { encounter = "BossScylla02", name = "Scylla", death = "ScyllaKillPresentation", group = true },
  H_Boss01 = { encounter = "BossInfestedCerberus01", name = "InfestedCerberus", death = "InfestedCerberusKillPresentation" },
  H_Boss02 = { encounter = "BossInfestedCerberus02", name = "InfestedCerberus", death = "InfestedCerberusKillPresentation" },
  I_Boss01 = { encounter = "BossChronos01", alternate = "BossChronos02", name = "Chronos", death = "ChronosKillPresentation" },
  N_Boss01 = { encounter = "BossPolyphemus01", name = "Polyphemus", death = "GenericBossKillPresentation" },
  N_Boss02 = { encounter = "BossPolyphemus02", name = "Polyphemus", death = "GenericBossKillPresentation" },
  O_Boss01 = { encounter = "BossEris01", name = "Eris", death = "ErisKillPresentation" },
  O_Boss02 = { encounter = "BossEris02", name = "Eris", death = "ErisKillPresentation" },
  P_Boss01 = { encounter = "BossPrometheus01", alternate = "BossPrometheus02", name = "Prometheus", death = "PrometheusKillPresentation" },
  Q_Boss01 = { encounter = "BossTyphonHead01", name = "TyphonHead", death = "TyphonHeadKillPresentation" },
  Q_Boss02 = { encounter = "BossTyphonHead02", name = "TyphonHead", death = "TyphonHeadKillPresentation" },
}

local function guardianDeathReady(g, unit, encounter, guard)
  if not guard.group then
    return not encounter.UseGroupHealthBar and not unit.UseGroupHealthBar
  end
  -- Scylla owns the group death notification. Stock Kill wipes the band
  -- before Scylla's callback ends the concert and restores the room.
  if encounter.UseGroupHealthBar ~= true or unit.GroupHealthBarOwner ~= true
    or not finite(encounter.GroupHealth) or encounter.GroupHealth <= 0
    or not g.AudioState or type(g.AudioState.MusicName) ~= "string"
    or not g.GameState or type(g.GameState.ScyllaDefeatMusicRecord) ~= "table" then return false end
  for _, id in ipairs(encounter.HealthBarUnitIds or {}) do
    if id == unit.ObjectId then return true end
  end
  return false
end

local function campaignGuardianDeath(g, world, unit, encounter)
  local room, roster = world.load.room, g.RequiredKillEnemies
  local guard = fastGuardian[world.load.name]
  return guard and not world.run.IsDreamRun and room.Name == world.load.name and room.Encounter == encounter
    and (encounter.Name == guard.encounter or guard.alternate and encounter.Name == guard.alternate)
    and encounter.EncounterType == "Boss"
    and encounter.WipeEnemiesOnKill == guard.name and not encounter.BossKillPresentation
    and unit.Name == guard.name and unit.IsBoss == true and unit.ActivationFinished == true
    and unit.OnDeathFunctionName == guard.death and type(unit.OnDeathFunctionArgs) == "table"
    and type(g[guard.death]) == "function" and not unit.SkipDeathFunction
    and not unit.RoomRequiredObject and not (world.map.RoomRequiredObjects or {})[unit.ObjectId]
    and unit.DamageType ~= "Ally" and unit.DamageType ~= "Neutral"
    and not unit.InTransition and not unit.EarlyExit and not unit.IsDead
    and finite(unit.Health) and unit.Health > 0 and roster and roster[unit.ObjectId] == unit
    and guardianDeathReady(g, unit, encounter, guard)
end

local function campaignKillMode(g, world, unit, encounter, continuous, guardianOwner)
  local room = world.load.room
  if not encounter or not activeCampaignEncounter(room, encounter) then return nil, "enemy_encounter_unconfirmed" end
  if config and config.stageName == "Guardian" and encounter ~= room.Encounter and not guardianOwner then
    return nil, "outside_guardian_encounter"
  end
  if not encounter.InProgress or encounter.Completed then return nil, "enemy_encounter_inactive" end
  -- Kill performs stock wipe, child-encounter cleanup, dialogue and signaling.
  -- Do not wait for an AI stage or its damage threshold to become available.
  if not continuous and (Guardian.configuration(config) or config and config.stageName == "Campaign")
    and campaignGuardianDeath(g, world, unit, encounter) then return "kill", nil, false, nil, true end
  if encounter.PreSpawning and not unit.IsAggroed then return nil, "enemy_pre_spawn_not_aggroed" end
  if unit.RoomRequiredObject or (world.map.RoomRequiredObjects or {})[unit.ObjectId]
    or unit.DamageType == "Ally" or unit.DamageType == "Neutral"
    or unit.ActivateFuseOnDeath then return nil, "enemy_script_object_or_ally" end
  if unit.IgnoreDamage or unit.CannotDieFromDamage and (unit.HealthTicks or 0) <= 0 then
    return nil, "enemy_damage_disabled"
  end
  if unit.IsDead or unit.Health ~= nil and (not finite(unit.Health) or unit.Health <= 0) then
    return nil, "enemy_health_unavailable"
  end
  if unit.InTransition or unit.ReachedAIStageEnd or unit.EarlyExit then return nil, "enemy_ai_transition" end
  -- Retail uses the same truth test for this optional native life property.
  local flags = next(unit.InvulnerableFlags or {})
  local untargetable = next(unit.UntargetableFlags or {})
  if not untargetable and type(g.GetLifeDataValue) == "function" and not continuous and config
    and config.stageName == "Campaign" and unit.Name == "FogEmitter_Elite"
    and campaignFogDeath(g, world, unit, encounter)
    and not campaignDamageMechanics(g, unit, encounter) then
    return "kill", nil, false, true
  end
  if flags then return nil, "enemy_invulnerable_flags" end
  if untargetable then return nil, "enemy_untargetable_flags" end
  if type(g.GetLifeDataValue) ~= "function" then return nil, "enemy_native_life_unavailable" end
  if g.GetLifeDataValue({ Id = unit.ObjectId, Property = "Invulnerable" }) then return nil, "enemy_native_invulnerable" end
  local witchAchievement = hecateWitch(unit, encounter, continuous)
  local fishmanIntro = continuous == encounter and stockFishmanIntro(g, room, encounter)
  local oceanus = oceanusClear(room, encounter, continuous)
  local protected, screamerEffects = campaignDamageMechanics(g, unit, encounter, witchAchievement, fishmanIntro,
    oceanus and fishmanDeathWeapon(unit), continuous == encounter)
  protected = protected or (room.Encounter and room.Encounter.GroupHealth)
  local armored = (unit.HitShields or 0) > 0 or (unit.HealthBuffer or 0) > 0
  local ordinaryWave = not protected and campaignOrdinaryWave(room, unit, encounter, witchAchievement, fishmanIntro)
  if protected or armored or screamerEffects then
    if not finite(unit.Health) or not finite(unit.MaxHealth) or unit.MaxHealth <= 0 then
      return nil, "enemy_health_unavailable"
    end
    if unit.Phases and not finite(unit.CurrentPhase) or unit.AIStages and not finite(unit.AIStageActive) then
      return nil, "enemy_phase_unconfirmed"
    end
    if type(g.Damage) ~= "function" then return nil, "stock_damage_unavailable" end
    return "damage", nil, ordinaryWave and (witchAchievement or fishmanIntro or ordinaryArmorNames[unit.Name]
      or continuous and generatedErebusArmor[unit.Name] or oceanus and oceanusArmor[unit.Name]), nil, nil,
      ordinaryWave and screamerEffects
  end
  -- SetupUnit exposes the native unit before its activation presentation
  -- finishes, then initializes Health. Stock Kill does not require Health;
  -- an ordinary native-live unit still needs confirmed activation.
  if unit.Health == nil and unit.ActivationFinished ~= true then return nil, "enemy_activation_pending" end
  return "kill", nil, ordinaryWave
end

local function campaignKillTarget(g, world, unit, continuous)
  local room = world.load.room
  local encounter = campaignEncounter(g, world, unit)
  local owner = Guardian.spawnOwner(g, room, encounter)
  local mode, reason, ordinaryWave, fogDeath, guardianDeath, screamerEffects =
    campaignKillMode(g, world, unit, encounter, continuous, owner)
  if not mode then return nil, reason end
  return { mode = mode, encounter = encounter, wave = encounter.CurrentWaveNum,
    guardianOwner = owner, guardianActor = owner and owner.ObjectId, guardianParent = owner and room.Encounter,
    ordinaryWave = ordinaryWave == true, fogDeath = fogDeath == true, guardianDeath = guardianDeath == true,
    screamerEffects = screamerEffects,
    phase = not guardianDeath and unit.CurrentPhase or nil, stage = not guardianDeath and unit.AIStageActive or nil,
    threshold = not guardianDeath and unit.AIEndHealthThreshold or nil }
end

local function campaignWaveTargets(targets, anchor, method)
  local kills, ordinary, armor = {}, {}, false
  for _, target in ipairs(targets) do
    if not method and target.guardianDeath then return { target, method = "guardianKill" } end
    if target.encounter == anchor.encounter and target.wave == anchor.wave then
      if target.mode == "kill" and not target.guardianDeath then kills[#kills + 1] = target end
      if target.ordinaryWave then
        ordinary[#ordinary + 1] = target
        armor = armor or target.mode == "damage"
      end
    end
  end
  if method ~= "kill" and armor then
    ordinary.method = "ordinary"
    return ordinary
  end
  if method ~= "ordinary" and #kills > 0 then
    kills.method = "kill"
    return kills
  end
  if method then return {} end
  return { anchor, method = "damage" }
end

local function killTargets(self, world, group, continuous)
  local g = rom.game
  local room = world.load.room
  local oceanus = continuous and oceanusClear(room, continuous, continuous)
  local members, heroes = groupIds("EnemyTeam"), groupIds("HeroTeam")
  if not members or not heroes then return nil, "cannot read EnemyTeam or HeroTeam" end
  local targets, blocked, liveCount, protected = {}, {}, 0
  for id in pairs(members) do
    local unit = not heroes[id] and activeEnemy(world.enemies, id)
    local eligible, reason = killTarget(self, world, id, unit, campaignBoss(g, world, unit))
    if eligible == nil then return nil, reason .. " id=" .. id end
    if eligible then
      liveCount = liveCount + 1
      local target
      target, reason = campaignKillTarget(g, world, unit, continuous)
      if continuous and unit.Encounter == continuous and (continuous.ActiveSpawns or {})[id] then
        local phase = unit.IsBoss or unit.IsSuperElite or unit.Phases or unit.AIStages or unit.UseGroupHealthBar
          or unit.AIEndHealthThreshold or unit.AIEndGroupHealthThreshold
        local script = unit.RoomRequiredObject or unit.ActivateFuseOnDeath or unit.HealthTicks
          or unit.EndSpawnEncounterOnDeath or next(unit.LastStands or {})
        local mechanism = campaignDamageMechanics(g, unit, continuous, hecateWitch(unit, continuous, continuous),
          stockFishmanIntro(g, room, continuous), oceanus and fishmanDeathWeapon(unit), true)
          or unit.ActivateFuseOnDeath and "ActivateFuseOnDeath"
          or unit.RoomRequiredObject and "RoomRequiredObject"
          or target and not target.ordinaryWave and (target.mode == "damage" and "unclassified_armor" or "ordinary_scope")
        if mechanism and (unit.ActivationFinished or phase or script) then
          local guard = { id = id, name = unit.Name, reason = mechanism, handoff = not (phase or script) }
          -- A phase or encounter-driving target can affect the whole batch.
          if not guard.handoff then return nil, "stock_encounter_clear_protected_enemy", guard end
          if not protected or id < protected.id then protected = guard end
          target = nil
        end
      end
      if continuous and target and not target.ordinaryWave then target = nil end
      if target then
        target.id, target.unit = id, unit
        if world.survivorSeat then
          target.survivorSeat, target.survivorActor = world.survivorSeat, world.attackerId
        end
        targets[#targets + 1] = target
      else
        blocked[id] = { name = unit.Name, reason = reason, encounter = unit.Encounter and unit.Encounter.Name,
          aggroed = unit.IsAggroed == true, hp = unit.Health, maxHp = unit.MaxHealth,
          activated = unit.ActivationFinished == true, aiStage = unit.AIStageActive }
      end
    end
  end
  table.sort(targets, function(a, b) return a.id < b.id end)
  if continuous then
    if #targets == 0 and protected then return nil, "stock_encounter_clear_protected_enemy", protected end
    targets.method, targets.reservations = "ordinary", world.reservations
  elseif targets[1] then
    targets = campaignWaveTargets(targets, group and group[1] or targets[1], group and (group.method or group[1].mode))
    targets.reservations = world.reservations
  end
  return targets, nil, blocked, liveCount
end

function Methods:CampaignKillTargets(generation)
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires local authority" end
  if not Guardian.configuration(config) and (not config or config.stageName ~= "Campaign" or not config.stagePlayerSeats) then
    return nil, "campaign room unavailable"
  end
  local world = killWorld(self)
  if not phaseAwareKillScope(world and world.load, generation) then return nil, "campaign room unavailable" end
  return killTargets(self, world)
end

local function sameGuardianOwner(a, b)
  return a.guardianOwner == b.guardianOwner and a.guardianActor == b.guardianActor
    and a.guardianParent == b.guardianParent
end

local function sameCampaignTargets(a, b)
  if not a or #a ~= #b then return false end
  for i, x in ipairs(a) do
    local y = b[i]
    if x.unit ~= y.unit or x.id ~= y.id or x.mode ~= y.mode or x.encounter ~= y.encounter or not sameGuardianOwner(x, y)
      or x.guardianDeath ~= y.guardianDeath or x.wave ~= y.wave
      or x.phase ~= y.phase or x.stage ~= y.stage or x.threshold ~= y.threshold then return false end
  end
  return true
end

local function damageCampaignEnemy(g, world, target)
  local unit = target.unit
  local amount = unit.Health + (unit.HealthBuffer or 0) + 1
  local encounter = target.encounter
  for _, threshold in pairs(g.MapState.GroupHealthWaiters or {}) do
    if finite(threshold) and finite(encounter.GroupHealth) and finite(encounter.GroupMaxHealth) then
      local gap = encounter.GroupHealth - encounter.GroupMaxHealth * threshold
      if gap > 0 then amount = math.min(amount, gap + 1) end
    end
  end
  if finite(unit.AIEndHealthThreshold) and finite(unit.MaxHealth) then
    local gap = unit.Health - unit.MaxHealth * unit.AIEndHealthThreshold
    amount = math.min(amount, math.max(1, gap + 1))
  end
  g.Damage(unit, { DamageAmount = amount, AttackerTable = world.attacker, AttackerId = world.attackerId,
    Victim = unit, triggeredById = target.id, SkipDestroy = unit.SkipDestroy })
end

local function stockArtemisEncounter(biome, name)
  if biome ~= "F" and biome ~= "G" and biome ~= "N" then return false end
  return name == "ArtemisCombat" .. biome or name == "ArtemisCombat" .. biome .. "2"
end

local function hasProtectedEncounterObject(g, lease)
  local required = lease.world.map.RoomRequiredObjects or {}
  local id, object = next(required)
  if not id then return false end
  local encounter = lease.encounter
  -- HandleArtemisSpawn registers this same stock ally while Use is disabled.
  -- The post-combat AI, loot interaction and exit checks retain its record.
  if not lease.artemis or not stockId(id) or id ~= encounter.ArtemisId or next(required, id)
    or type(object) ~= "table" or object.ObjectId ~= id or object.Name ~= "NPC_Artemis_Field_01"
    or object.RequiredRoomInteraction ~= true or object.OnUsedFunctionName ~= "UseLoot"
    or lease.world.enemies[id] ~= object or (encounter.ActiveSpawns or {})[id]
    or (g.RequiredKillEnemies or {})[id] then return true end
  local args = { Id = id }
  local named, name = gameCall("GetName", args)
  local checked, useable = gameCall("IsUseable", args)
  return not named or name ~= object.Name or not checked or useable ~= false
end

local function hecateDefeated(self, g, world, defeat)
  if not defeat or defeat.load ~= world.load or defeat.run ~= world.run
    or defeat.session ~= world.session or defeat.parent ~= world.load.room.Encounter
    or not campaignClearReservations(self, defeat.members) then
    return false
  end
  local boss = defeat.actor
  return boss.IsDead == true and world.enemies[boss.ObjectId] == nil
    and not (g.RequiredKillEnemies or {})[boss.ObjectId]
end

local function protectsFatesPin(g, world)
  if not (world.map.UsedBlockDeath or world.load.room.UsedBlockDeath or g.HeroHasTrait("BlockDeathKeepsake")) then
    return false
  end
  -- Outside the native Fates attempt, stock completion can cancel an
  -- active Pin timer. The native countdown and death logic still own it.
  return not (g.NamedRequirementsData and g.NamedRequirementsData.TrueFatesQuestCanBeCompleted
    and type(g.IsGameStateEligible) == "function" and g.IsGameStateEligible(nil,
      { NamedRequirements = { "TrueFatesQuestCanBeCompleted" } }) == false)
end

local function encounterClearScope(self, lease)
  local g, world, encounter = rom.game, lease.world, lease.encounter
  local load, room = world.load, world.load.room
  if self.CampaignEncounterTargets ~= lease.runtime or self.KillAll ~= lease.kill then
    return "stock_encounter_clear_reloaded"
  end
  if not campaignRoomScope(load, load.generation) or not sameKillRoom(self, world)
    or room.Encounter ~= (lease.parent or encounter) or encounter.Name ~= lease.name or world.run.IsDreamRun
    or (lease.defeat and (not hecateDefeated(self, g, world, lease.defeat) or encounter.ForceEnd
      or not encounter.Completed and not activeCampaignEncounter(room, encounter)))
    or (lease.fishman and not stockFishmanIntro(g, room, encounter))
    or (lease.generatedIntro and not stockGeneratedIntro(lease.biome, encounter,
      g.EncounterData and g.EncounterData[lease.name]))
    or (not lease.defeat and not lease.fishman and (encounter.Generated ~= true or encounter.EncounterType ~= "Default")) then
    return "stock_encounter_clear_scope_changed"
  end
  if not sameKillRoster(self, world) or not campaignRoster(self, load, lease.roster) then
    return "stock_clear_roster_changed"
  end
  if not sameKillAttacker(self, world) or not finite(world.attacker.Health) or world.attacker.Health <= 0 then
    return "stock_clear_attacker_changed"
  end
  if not stockId(encounter.CurrentWaveNum) or lease.parent and encounter.CurrentWaveNum ~= 1
    or lease.fishman and (encounter.CurrentWaveNum > 3 or encounter.Completed and encounter.CurrentWaveNum ~= 3)
    or encounter.CurrentWaveNum < lease.wave
    or encounter.CurrentWaveNum > lease.wave + 1 then return "stock_encounter_clear_wave_changed" end
  if load.mapState.IsPaused or world.map.IsPaused then return "stock_encounter_clear_paused" end
  if encounter.Completed == true then return "stock_encounter_clear_completed" end
  if g.PlayingTextLines or type(g.GetTopScreen) ~= "function" or g.GetTopScreen() then
    return "stock_encounter_clear_presentation"
  end
  if protectsFatesPin(g, world)
    or encounter.ProximitySpawnTriggerType or encounter.OnKillFunctionName or encounter.WipeEnemiesOnKill
    or encounter.WipeEnemiesOnKillAllTypes or encounter.GroupHealth
    or encounter.InProgress and hasProtectedEncounterObject(g, lease) then
    return "stock_encounter_clear_protected_room"
  end
  for _, active in pairs(room.ActiveEncounters) do
    if active ~= encounter and active ~= lease.parent and active.InProgress and not active.Completed
      and (not lease.defeat or not hecateChild(active)) then
      return "stock_encounter_clear_protected_room"
    end
  end
end

function Methods:CampaignEncounterTargets(generation, lease, scopeOnly)
  local g = rom.game
  if not lease then
    if not self.session or not Session.isAuthority(self.session)
      or type(g.GetTopScreen) ~= "function" or type(g.HeroHasTrait) ~= "function" then return end
    local world = killWorld(self)
    local load = world and world.load
    if not campaignRoomScope(load, generation) or world.run.IsDreamRun then return end
    local room = load.room
    -- Fields, ships and Olympus have extra stock objectives or wave scripts.
    local biome = load.name:match("^([FGINQ])_Combat%d%d$")
    local encounter, defeat = room.Encounter, self.campaignHecateDefeat
    if hecateDefeated(self, g, world, defeat) and encounter.InProgress and not encounter.Completed then
      for _, child in ipairs(room.ActiveEncounters) do
        if hecateChild(child) and child.CurrentWaveNum == 1 and child.InProgress and not child.Completed and not child.ForceEnd then
          encounter = child
          break
        end
      end
    end
    if encounter == room.Encounter then defeat = nil end
    local data = encounter and g.EncounterData and g.EncounterData[encounter.Name]
    local artemis = biome and encounter and stockArtemisEncounter(biome, encounter.Name)
    local fishman = biome == "G" and data and stockFishmanIntro(g, room, encounter)
    local generatedIntro = biome and data and stockGeneratedIntro(biome, encounter, data)
    local generated = biome and data and (artemis or generatedIntro or encounter.Name == "Generated" .. biome)
      and encounter.Generated == true and encounter.EncounterType == "Default"
    if not (generated or fishman or defeat and data and encounter.CurrentWaveNum == 1) or encounter.InProgress ~= true
      or not stockId(encounter.CurrentWaveNum) or type(encounter.ActiveSpawns) ~= "table" then return end
    local roster = campaignRoster(self, load)
    if not roster or roster[world.survivorSeat or self.hostSeat].id ~= world.attackerId then return end
    lease = { world = world, encounter = encounter, name = encounter.Name, wave = encounter.CurrentWaveNum, roster = roster,
      artemis = artemis, fishman = fishman, generatedIntro = generatedIntro, biome = biome,
      defeat = defeat, parent = defeat and defeat.parent,
      runtime = self.CampaignEncounterTargets, kill = self.KillAll }
  end
  local reason = encounterClearScope(self, lease)
  if reason then return nil, reason end
  if scopeOnly or not lease.encounter.InProgress or not self:InputAllowed() then return {}, nil, lease end
  local targets, blocked, protected = killTargets(self, lease.world, nil, lease.encounter)
  return targets, blocked, lease, not targets and protected or nil
end

function Methods:KillAll(campaignGeneration, expectedTargets, encounterLease)
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires local authority" end
  local prior = self:KillAllReceipt()
  if prior and prior.pending > 0 then return nil, "request=" .. prior.id .. " still scheduled" end
  local g = rom.game
  local schedule, kill = g.thread, g.Kill
  if type(schedule) ~= "function" or type(kill) ~= "function" then return nil, "stock Kill or scheduler unavailable" end
  local guardianStage = config and config.stageName == "Guardian"
  if campaignGeneration == nil then
    if guardianStage then return nil, "Guardian requires a live phase-aware offer" end
    -- Without a campaign scope this is the release mod's plain stock Kill.
    return plainKillAll(self)
  end
  local first = expectedTargets and expectedTargets[1]
  if not Guardian.configuration(config)
    and (not config or config.stageName ~= "Campaign" or not config.stagePlayerSeats) then
    return nil, "campaign room unavailable"
  end
  local world = encounterLease and encounterLease.world or killWorld(self, first and first.survivorSeat)
  if not world then return nil, "wait for a loaded room and live hero" end
  if not phaseAwareKillScope(world.load, campaignGeneration) then
    return nil, "campaign room unavailable"
  end
  if first and (first.survivorSeat ~= world.survivorSeat
    or world.survivorSeat and first.survivorActor ~= world.attackerId) then
    return nil, "campaign survivor changed"
  end
  if first and expectedTargets.reservations and not campaignClearReservations(self, expectedTargets.reservations) then
    return nil, "stock_clear_roster_changed"
  end
  local method = first and (expectedTargets.method or first.mode)
  local group = (method == "kill" or method == "ordinary") and expectedTargets or nil
  local reason = encounterLease and encounterClearScope(self, encounterLease)
  if reason then return nil, reason end
  local targets
  targets, reason = killTargets(self, world, group, encounterLease and encounterLease.encounter)
  if not targets then return nil, reason end
  if (not first or #targets == 0 or method ~= targets.method
    or not sameGuardianOwner(first, targets[1])
    or (not group or encounterLease) and not sameCampaignTargets(expectedTargets, targets)) then
    return nil, "campaign enemy scope changed"
  end
  local request = { id = prior and prior.id + 1 or 1, room = world.load.name,
    total = #targets, pending = #targets, completed = 0, skipped = 0, failed = 0, canceled = 0, world = world,
    workerStarted = 0, workerReturned = 0, workerInFlight = 0 }
  if method == "ordinary" then
    request.killTargets, request.damageTargets, request.killResolved, request.damageResolved = 0, 0, 0, 0
    for _, target in ipairs(targets) do
      local key = target.mode == "damage" and "damageTargets" or "killTargets"
      request[key] = request[key] + 1
    end
  end
  if encounterLease then request.deaths, request.armorSteps = 0, 0 end
  self.killAllRequest = request

  -- Stock thread starts immediately and retains a coroutine when Kill yields.
  -- Schedule from the fixed snapshot because even its first resume can change ActiveEnemies.
  for _, target in ipairs(targets) do
    local ok = pcall(schedule, function()
      if request.pending == 0 then return end
      if killRoomDeparted(world) then
        retireClear(request)
        return
      end
      if not sameKillRoom(self, world)
        or guardianStage and not Guardian.room(config, g, world.load, campaignGeneration) then
        settleKill(request, "canceled", "room changed or became unavailable")
        return
      end
      if not sameKillAttacker(self, world) then
        request.attackerChanged = true
        settleKill(request, "canceled", "stock_clear_attacker_changed")
        return
      end
      if not sameKillRoster(self, world) then
        request.rosterChanged = true
        settleKill(request, "canceled")
        return
      end
      if encounterLease then
        local reason = encounterClearScope(self, encounterLease)
        if reason then
          settleKill(request, reason == "stock_encounter_clear_completed" and "skipped" or "canceled", reason)
          return
        end
        if not self:InputAllowed() or not encounterLease.encounter.InProgress
          or target.wave ~= encounterLease.encounter.CurrentWaveNum then
          settleKill(request, "skipped")
          return
        end
      end
      local team, currentHeroes = groupIds("EnemyTeam"), groupIds("HeroTeam")
      if not team or not currentHeroes then
        settleKill(request, "failed", "cannot re-read EnemyTeam or HeroTeam")
        return
      end
      if not team[target.id] or currentHeroes[target.id] or activeEnemy(world.enemies, target.id) ~= target.unit then
        settleKill(request, "skipped")
        return
      end
      local eligible, reason = killTarget(self, world, target.id, target.unit, campaignBoss(g, world, target.unit))
      if eligible == nil then
        settleKill(request, "failed", reason .. " id=" .. target.id)
        return
      end
      if not eligible then
        settleKill(request, "skipped")
        return
      end
      local returned, err, effectCleared
      local mode, screamerEffects = target.mode, target.screamerEffects
      local buffer, shields = target.unit.HealthBuffer, target.unit.HitShields
      local current = phaseAwareKillScope(world.load, campaignGeneration)
        and campaignKillTarget(g, world, target.unit, encounterLease and encounterLease.encounter)
      if not current or current.mode ~= target.mode and not (screamerEffects or current.screamerEffects)
        or method == "ordinary" and not current.ordinaryWave
        or current.encounter ~= target.encounter or not sameGuardianOwner(current, target)
        or current.phase ~= target.phase or current.stage ~= target.stage or current.wave ~= target.wave
        or current.threshold ~= target.threshold or current.fogDeath ~= target.fogDeath
        or current.guardianDeath ~= target.guardianDeath
        or target.guardianDeath and not self:InputAllowed() then
        settleKill(request, "canceled", "campaign enemy phase or eligibility changed")
        return
      end
      mode, screamerEffects = current.mode, current.screamerEffects
      if method == "ordinary" and mode ~= target.mode then
        local from = target.mode == "damage" and "damageTargets" or "killTargets"
        local to = mode == "damage" and "damageTargets" or "killTargets"
        request[from], request[to] = request[from] - 1, request[to] + 1
      end
      request.workerStarted, request.workerInFlight = request.workerStarted + 1, request.workerInFlight + 1
      if mode == "damage" then
        local hp, ticks = target.unit.Health, target.unit.HealthTicks
        returned, err = pcall(damageCampaignEnemy, g, world, target)
        if encounterLease and returned then
          returned = target.unit.IsDead == true or (target.unit.HealthBuffer or 0) < (buffer or 0)
            or (target.unit.HitShields or 0) < (shields or 0)
          if not returned then
            for name in pairs(screamerEffects or {}) do
              if not (target.unit.ActiveEffects or {})[name] then effectCleared = true break end
            end
            err = "stock damage made no armor or death progress"
          end
        elseif returned and not target.unit.IsDead and target.unit.CurrentPhase == target.phase
          and target.unit.AIStageActive == target.stage
          and target.unit.Health == hp and target.unit.HealthBuffer == buffer
          and target.unit.HitShields == shields and target.unit.HealthTicks == ticks then
          returned, err = false, "stock damage made no health or phase progress"
        end
      else
        -- Preserve the stock victim's presentation identity and body-retention flag.
        local args = { triggeredById = target.id, SkipDestroy = target.unit.SkipDestroy }
        if world.survivorSeat or encounterLease or target.fogDeath or target.guardianDeath then
          args.AttackerTable, args.AttackerId = world.attacker, world.attackerId
        end
        local required = (target.fogDeath or target.guardianDeath) and g.RequiredKillEnemies
        local kills = target.guardianDeath and (world.load.room.Kills[target.unit.Name] or 0)
        returned, err = pcall(kill, target.unit, args)
        if returned and target.fogDeath and (target.unit.IsDead ~= true
          or world.enemies[target.id] ~= nil or required[target.id] ~= nil
          or target.encounter.ActiveSpawns[target.id]) then
          returned, err = false, "stock Kill did not retire the required fog enemy"
        elseif returned and target.guardianDeath then
          if target.unit.IsDead == true and world.enemies[target.id] == nil and required[target.id] == nil
            and world.load.room.Kills[target.unit.Name] == kills + 1 then
            request.targetDead = true
            if target.unit.Name == "Hecate" and (world.load.name == "F_Boss01" or world.load.name == "F_Boss02") then
              self.campaignHecateDefeat = { load = world.load, run = world.run, parent = target.encounter, session = world.session,
                actor = target.unit, members = world.reservations }
            end
          else
            returned, err = false, "stock Kill did not retire the required guardian"
          end
        elseif method == "ordinary" and returned and not target.unit.IsDead then
          returned, err = false, "stock Kill made no death progress"
        end
      end
      -- A receipt can retire this scope while a suspended stock call drains.
      if request.pending == 0 then return end
      if killRoomDeparted(world) then
        retireClear(request)
        return
      end
      request.workerReturned, request.workerInFlight = request.workerReturned + 1, request.workerInFlight - 1
      if sameKillRoom(self, world) then
        if not sameKillAttacker(self, world) then request.attackerChanged = true end
        if not sameKillRoster(self, world) then request.rosterChanged = true end
      end
      if returned then
        if encounterLease then
          local key = target.unit.IsDead and "deaths" or "armorSteps"
          request[key] = request[key] + 1
        end
        if method == "ordinary" then
          local key = mode == "damage" and "damageResolved" or "killResolved"
          request[key] = request[key] + 1
        end
        settleKill(request, "completed")
      elseif effectCleared then
        -- Stock hit-stun cleared a reviewed attack effect; no armor or death credit.
        settleKill(request, "skipped")
      else
        local detail = tostring(err):gsub("%c", " "):sub(1, 200)
        local path = mode == "damage" and "Damage" or "Kill"
        settleKill(request, "failed", "stock " .. path .. " failed id=" .. target.id .. " " .. detail)
      end
    end)
    if not ok then settleKill(request, "failed", "stock scheduler failed id=" .. target.id) end
  end
  return request.id
end

-- Campaign requests count their stock workers; a plain request keeps the
-- release receipt.
function Methods:KillAllReceipt()
  local request = self.killAllRequest
  if not request or request.workerStarted == nil then return plainKillAllReceipt(self) end
  if request.pending > 0 then
    local world = request.world
    if killRoomDeparted(world) then
      retireClear(request)
    elseif sameKillRoom(self, world) then
      if not sameKillAttacker(self, world) then request.attackerChanged = true end
      if not sameKillRoster(self, world) then request.rosterChanged = true end
    end
  end
  if request.pending == 0 then request.world = nil end
  local state = "completed"
  if request.pending > 0 then
    state = "scheduled"
  elseif request.failed + request.canceled > 0 or request.attackerChanged or request.rosterChanged or request.departedWorkers then
    state = "failed"
  elseif request.total == 0 then
    state = "empty"
  end
  local reason = request.departedWorkers and "stock_clear_room_departed"
    or request.attackerChanged and "stock_clear_attacker_changed"
    or request.rosterChanged and "stock_clear_roster_changed" or request.reason
  local receipt = { id = request.id, room = request.room, total = request.total, pending = request.pending,
    completed = request.completed, skipped = request.skipped, failed = request.failed, canceled = request.canceled,
    reason = reason, state = state }
  receipt.workerPending = request.departedWorkers or request.pending
  receipt.workerInFlight = request.departedInFlight or request.workerInFlight
  receipt.workerStarted, receipt.workerReturned = request.workerStarted, request.workerReturned
  receipt.workerSettled = receipt.workerPending == 0 and receipt.workerInFlight == 0
  receipt.killTargets, receipt.damageTargets = request.killTargets, request.damageTargets
  receipt.killResolved, receipt.damageResolved = request.killResolved, request.damageResolved
  receipt.deaths, receipt.armorSteps = request.deaths, request.armorSteps
  receipt.targetDead = request.targetDead
  return receipt
end

function Methods:CampaignSurvivorUse(generation, seat, prior)
  local stock = rom.game
  local room = self:ActiveRoom(stock)
  local load = room and self:LoadedRoom(room)
  if not self.session or not Session.isAuthority(self.session)
    or not campaignRoomScope(load, generation) or not self:CampaignPrimaryDown(room)
    or room.Leaving
    or type(PrimaryDown.campaignUseTargets) ~= "function"
    or type(PrimaryDown.connectedSurvivor) ~= "function" then return nil, "stock_survivor_use_scope_unavailable" end
  if not self:InputAllowed() then return nil, "stock_input_blocked" end
  if stock.GetTopScreen and stock.GetTopScreen() then return nil, "stock_presentation_active" end
  local actor, slot, actingSeat = PrimaryDown.connectedSurvivor(self, stock, load, seat)
  if not actor then return nil, "stock_living_survivor_unavailable" end
  if prior and (prior.owner ~= self or prior.load ~= load or prior.run ~= stock.CurrentRun
      or prior.actor ~= actor or prior.slot ~= slot or prior.seat ~= actingSeat) then
    return nil, "stock_survivor_binding_changed"
  end
  local roster = campaignRoster(self, load, prior and prior.roster)
  if not roster or roster[actingSeat].actorless or roster[actingSeat].id ~= actor.ObjectId then
    return nil, "stock_survivor_roster_unconfirmed"
  end
  local targets, range, blocked = PrimaryDown.campaignUseTargets(stock)
  return { owner = self, load = load, run = stock.CurrentRun, actor = actor, slot = slot,
    seat = actingSeat, roster = roster, targets = targets, range = range, blocked = blocked }
end

function Methods:UseWhilePrimaryDown(seat, targetId, lease)
  if not lease then return plainUseWhilePrimaryDown(self, seat, targetId) end
  local stock = rom.game
  local original = lease.targets and lease.targets[targetId]
  if lease.owner ~= self or lease.seat ~= seat or lease.useStarted or not original then
    return false, "campaign survivor use scope unavailable"
  end
  local checked = self:CampaignSurvivorUse(lease.load.generation, seat, lease)
  local entry = checked and checked.targets[targetId]
  if not entry or entry.object ~= original.object or entry.handler ~= original.handler
    or entry.zeroCosts ~= original.zeroCosts then
    return false, "campaign stock use target changed"
  end
  local used, reason = PrimaryDown.use(self, stock, seat, targetId, function(target, actor)
    local current = self:CampaignSurvivorUse(lease.load.generation, seat, lease)
    local entry = current and current.targets[targetId]
    if not entry or entry.handler ~= original.handler or entry.zeroCosts ~= original.zeroCosts
      or entry.object ~= target or target ~= original.object
      or actor ~= lease.actor or lease.dispatched then return false end
    lease.dispatched = true
    return true
  end)
  if used then lease.useStarted = true end
  return used, reason
end

function CampaignAuthority.install(Game, kit)
  gameCall, finite, stockId, stockName = kit.gameCall, kit.finite, kit.stockId, kit.stockName
  activeEnemy, groupIds = kit.activeEnemy, kit.groupIds
  killRoom, sameKillRoom, killTarget, settleKill = kit.killRoom, kit.sameKillRoom, kit.killTarget, kit.settleKill
  plainKillAll, plainKillAllReceipt = Game.KillAll, Game.KillAllReceipt
  plainUseWhilePrimaryDown = Game.UseWhilePrimaryDown
  for name, method in pairs(Methods) do Game[name] = method end
  return Game
end

return CampaignAuthority
