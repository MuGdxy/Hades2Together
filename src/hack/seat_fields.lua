-- Per-seat world state (D047 P4, docs/seat-context.md §11). Authority only;
-- driven by hack/seat_context.lua.
--
-- Retail keeps part of "the hero's" state outside CurrentRun.Hero: fields of
-- CurrentRun, CurrentRun.CurrentRoom, MapState, SessionMapState and
-- SessionState, and one file-level local (CombatLogic.lua:1904
-- recentHeroDamage, the invulnerability-frame damage sum). Switching
-- CurrentRun.Hero per task alone leaves those shared by every seat. Here each
-- field listed in Fields.LIST goes with CurrentRun.Hero: whenever the seat
-- context switches CurrentRun.Hero from hero A to hero B, A's values are
-- taken out of the world and kept for A, and B's put in.
--
-- Values are kept per container: a value saved from this room's MapState is
-- put back only into the same MapState table. When the container is new
-- (a room load makes new MapState/SessionMapState tables, a new run a new
-- CurrentRun, a reloaded CombatLogic a new local), a seat gets the value
-- retail starts that container with (`init`, from MapStateInit,
-- SessionMapStateInit, RunStateInit, ...): the per-room reset of retail,
-- for every seat.
--
-- The world always holds the values of exactly one hero, `owner`. A change of
-- CurrentRun.Hero H2T did not make (a new run, a hub load, a checkpoint
-- restore) is adopted: the world then holds that hero's values.
--
-- A file-level local is reached through the retail function that reads and
-- writes it (debug.getupvalue / setupvalue on the original under the hook
-- registry's chain, hack/hooks.lua): Fields.LOCALS names the function.
local Fields = {}

-- init markers: TABLE = a new empty table; a function = its result; any
-- other value = itself (nil included).
local TABLE = {}
Fields.TABLE = TABLE
-- init marker: retail's start value is the hero's trait total (RunLogic.lua:489
-- CurrentRun.NumRerolls = GetTotalHeroTraitValue("RerollCount")): evaluated for
-- the seat being switched in, with its hero as CurrentRun.Hero.
function Fields.heroTrait(name) return { heroTrait = name } end
local function propertyChangeList() return { WeaponChanges = {}, ProjectileChanges = {}, EffectChanges = {} } end

-- { container, key, init, where }. `where` = retail write site (init or first write).
-- Containers: CurrentRun, CurrentRoom (CurrentRun.CurrentRoom), MapState,
-- SessionMapState, SessionState, local (a file-level local, Fields.LOCALS).
Fields.LIST = {
  -- file-level local
  { "local", "recentHeroDamage", 0, "CombatLogic.lua:1904" },
  -- CurrentRun (one value per seat per run)
  { "CurrentRun", "SurfacePenaltyCumulativeDamage", nil, "MetaUpgrades.lua:50" },
  { "CurrentRun", "TotalDamageTaken", 0, "RunLogic.lua:344" },
  { "CurrentRun", "SpellCharge", 0, "RunLogic.lua:431" },
  { "CurrentRun", "LifestealUses", nil, "CombatLogic.lua:1100" },
  { "CurrentRun", "HasMoneyShield", nil, "CombatLogic.lua:1352" },
  { "CurrentRun", "DeathDefianceDamageBoonEligible", nil, "CombatLogic.lua:2212" },
  { "CurrentRun", "NumRerolls", Fields.heroTrait("RerollCount"), "RunLogic.lua:489" },
  { "CurrentRun", "NumTalentPoints", Fields.heroTrait("TalentPointCount"), "RunLogic.lua:490" },
  { "CurrentRun", "PickedTraits", TABLE, "RunLogic.lua:367" },
  { "CurrentRun", "BannedTraits", TABLE, "RunLogic.lua:369" },
  -- CurrentRun.CurrentRoom (one value per seat per room)
  -- Note: CurrentRoom.UsedBlockDeath is intentionally room-level (not swapped
  -- per seat) because it is only read by FatesDiscovered / FatesDiscoveredTooSoon
  -- across RoomHistory (SumPrevRooms = 3); MapState.UsedBlockDeath below stays
  -- per-seat so each player's BlockDeathKeepsake triggers independently.
  { "CurrentRoom", "BloodDropCount", 0, "RunLogic.lua:585" },
  { "CurrentRoom", "BloodDropBonus", 0, "RunLogic.lua:586" },
  { "CurrentRoom", "TimedBuffStartTimes", nil, "RoomLogic.lua:4309" },
  -- CurrentRun.CurrentRoom.Encounter / ChallengeEncounter (lead item 1A: "took damage" per seat)
  { "Encounter", "PlayerTookDamage", nil, "CombatLogic.lua:1778" },
  { "ChallengeEncounter", "PlayerTookDamage", nil, "CombatLogic.lua:1788" },
  { "CurrentRoom", "InvisTargetId", nil, "PowersLogic.lua:5023" },
  -- MapState (MapStateInit, RoomLogic.lua:295)
  { "MapState", "EquippedWeapons", TABLE, "RoomLogic.lua:311" },
  { "MapState", "WeaponCharge", TABLE, "RoomLogic.lua:343" },
  { "MapState", "HealthBufferSources", TABLE, "RoomLogic.lua:326" },
  { "MapState", "HeroNotStopsProjectile", TABLE, "RoomLogic.lua:312" },
  { "MapState", "SprintShields", 0, "RoomLogic.lua:333" },
  { "MapState", "BossShieldTriggers", 0, "RoomLogic.lua:334" },
  { "MapState", "TorchFireIndex", 1, "RoomLogic.lua:337" },
  { "MapState", "HexCooldownDodgeChance", 0, "RoomLogic.lua:339" },
  { "MapState", "ExCastCount", 0, "RoomLogic.lua:335" },
  { "MapState", "HostilePolymorph", nil, "EffectLogic.lua:279" },
  { "MapState", "TransformArgs", nil, "SpellLogic.lua:1440" },
  { "MapState", "WeaponDataValues", nil, "WeaponLogic.lua:1363" },
  { "MapState", "ProjectileDataValues", nil, "WeaponLogic.lua:1391" },
  { "MapState", "ExRelativeProjectileProperties", nil, "WeaponLogic.lua:1377" },
  { "MapState", "BlinkDropTrail", nil, "EventPresentation.lua:2704" },
  { "MapState", "AttachedBallProjectileId", nil, "PowersLogic.lua:6200" },
  { "MapState", "LeapCritCharges", nil, "SpellLogic.lua:2266" },
  { "MapState", "MarkedDaggerTargetId", nil, "WeaponLogic.lua:489" },
  { "MapState", "AttachedStormProjectileIds", nil, "PowersLogic.lua:3023" },
  { "MapState", "AttachedStormProjectileId", nil, "WeaponLogic.lua:239" },
  { "MapState", "AttachedStormTargetId", nil, "PowersLogic.lua:6203" },
  { "MapState", "CastStorms", nil, "PowersLogic.lua:2958" },
  { "MapState", "SprintStorms", nil, "PowersLogic.lua:3008" },
  { "MapState", "LavaProjectiles", nil, "PowersLogic.lua:1919" },
  { "MapState", "DaggerBlockShieldActive", nil, "PowersLogic.lua:4107" },
  { "MapState", "DaggerCharges", nil, "CombatLogic.lua:3598" },
  { "MapState", "DaggerCharging", nil, "WeaponLogic.lua:477" },
  { "MapState", "MarkDaggerEnemyId", nil, "WeaponLogic.lua:485" },
  { "MapState", "MarkedTargetId", nil, "WeaponLogic.lua:2274" },
  { "MapState", "MarkEnemyId", nil, "WeaponLogic.lua:2269" },
  { "MapState", "ThrowWeaponInterval", nil, "PowersLogic.lua:5297" },
  { "MapState", "PlayerAlphaFlags", nil, "EventPresentation.lua:3140" },
  { "MapState", "SprintShieldFx", nil, "PowersLogic.lua:3141" },
  { "MapState", "SprintShieldTrait", nil, "PowersLogic.lua:3140" },
  { "MapState", "BossShieldFx", nil, "RoomLogic.lua:2835" },
  { "MapState", "CrowdCharmedEnemy", nil, "PowersLogic.lua:3371" },
  { "MapState", "UsedBlockDeath", nil, "CombatLogic.lua:2305" },
  { "MapState", "ClearCastWeapons", nil, "EffectLogic.lua:651" },
  { "MapState", "ClearCastPrimed", nil, "PowersLogic.lua:1824" },
  { "MapState", "FrenzyHits", nil, "PowersLogic.lua:6686" },
  { "MapState", "LobCharge", nil, "WeaponLogic.lua:1643" },
  { "MapState", "SpellFireOnRelease", nil, "SpellLogic.lua:1685" },
  { "MapState", "FrenzyPropertyChanges", nil, "EffectLogic.lua:1394" },
  { "MapState", "HexMoveSpeedPropertyChanges", nil, "SpellLogic.lua:363" },
  { "MapState", "HexSpeedPropertyChanges", nil, "SpellLogic.lua:2131" },
  { "MapState", "KeepsakeSpeedPropertyChanges", nil, "PowersLogic.lua:5890" },
  { "MapState", "TimeSlowSpeedPropertyChanges", nil, "SpellLogic.lua:1369" },
  { "MapState", "MiasmaPropertyChanges", nil, "EffectLogic.lua:775" },
  { "MapState", "OverheatSpeedPropertyChanges", nil, "EffectLogic.lua:1307" },
  { "MapState", "ManaChargeIndicatorIds", TABLE, "RoomLogic.lua:313" },
  { "MapState", "ChargedManaWeapons", TABLE, "RoomLogic.lua:336" },
  { "MapState", "CritVolleys", nil, "PowersLogic.lua:4136" },
  { "MapState", "ManaChargeIndicatorData", nil, "CombatPresentation.lua:4351" },
  { "MapState", "ShowManaChargeIndicator", nil, "CombatPresentation.lua:4348" },
  { "MapState", "AdditionalMarkIds", nil, "WeaponLogic.lua:514" },
  { "MapState", "AdditionalTargetIds", nil, "WeaponLogic.lua:513" },
  { "MapState", "CastArmDisable", TABLE, "RoomLogic.lua:314" },
  { "MapState", "TemporaryHealthBufferSources", TABLE, "RoomLogic.lua:344" },
  { "MapState", "BloodDrops", TABLE, "RoomLogic.lua:317" },
  { "MapState", "LastBlinkTimeUnmodified", 0, "RoomLogic.lua:338" },
  -- SessionMapState (SessionMapStateInit, RoomLogic.lua:356)
  { "SessionMapState", "OriginMarkers", TABLE, "RoomLogic.lua:362" },
  { "SessionMapState", "TorchOrbitIds", TABLE, "RoomLogic.lua:375" },
  { "SessionMapState", "LobLock", TABLE, "RoomLogic.lua:377" },
  { "SessionMapState", "SpecialLock", TABLE, "RoomLogic.lua:378" },
  { "SessionMapState", "BlinkLock", TABLE, "RoomLogic.lua:379" },
  { "SessionMapState", "CastLock", TABLE, "RoomLogic.lua:380" },
  { "SessionMapState", "SuitLock", TABLE, "RoomLogic.lua:381" },
  { "SessionMapState", "ChargeStageManaSpend", TABLE, "RoomLogic.lua:382" },
  { "SessionMapState", "TimedBuff", 0, "RoomLogic.lua:387" },
  { "SessionMapState", "TimedBuffStartTimes", TABLE, "RoomLogic.lua:388" },
  { "SessionMapState", "SpellMultiuseCount", 0, "RoomLogic.lua:391" },
  { "SessionMapState", "BlockWeaponFailedToFire", TABLE, "RoomLogic.lua:411" },
  { "SessionMapState", "DifferentOmegaVolleys", TABLE, "RoomLogic.lua:419" },
  { "SessionMapState", "DifferentOmegaProjectileIds", TABLE, "RoomLogic.lua:420" },
  { "SessionMapState", "PendingStageManaRefund", TABLE, "RoomLogic.lua:424" },
  { "SessionMapState", "MaxChargeStageReached", TABLE, "RoomLogic.lua:426" },
  { "SessionMapState", "HitSimSlowOverride", TABLE, "RoomLogic.lua:428" },
  { "SessionMapState", "SprintBonusVolleys", TABLE, "RoomLogic.lua:434" },
  { "SessionMapState", "BlockStagedCharge", TABLE, "RoomLogic.lua:438" },
  { "SessionMapState", "AutoMagnetizeIds", TABLE, "RoomLogic.lua:441" },
  { "SessionMapState", "DarkSide", TABLE, "RoomLogic.lua:445" },
  { "SessionMapState", "MapSpeedMultiplier", 1, "RoomLogic.lua:451" },
  { "SessionMapState", "TempArmorPresentation", TABLE, "RoomLogic.lua:457" },
  { "SessionMapState", "TempArmorPresentationOut", TABLE, "RoomLogic.lua:458" },
  { "SessionMapState", "SprintActive", nil, "WeaponLogic.lua:101" },
  { "SessionMapState", "SprintStartTime", nil, "WeaponLogic.lua:104" },
  { "SessionMapState", "SprintStartEventsFired", nil, "WeaponLogic.lua:103" },
  { "SessionMapState", "SprintSoundId", nil, "PowersLogic.lua:1884" },
  { "SessionMapState", "SprintWeaponSoundId", nil, "WeaponLogic.lua:107" },
  { "SessionMapState", "SprintBonusCharge", nil, "MetaUpgradeLogic.lua:691" },
  { "SessionMapState", "WaitUntilAutoSprintInput", nil, "WeaponLogic.lua:207" },
  { "SessionMapState", "EndAutoSprintThread", nil, "WeaponLogic.lua:163" },
  { "SessionMapState", "TargetedEnemies", nil, "WeaponLogic.lua:2563" },
  { "SessionMapState", "BlockSpellCharge", nil, "SpellLogic.lua:770" },
  { "SessionMapState", "DrinkCritCharges", nil, "PowersLogic.lua:2103" },
  { "SessionMapState", "DaggerCritTicks", nil, "PowersLogic.lua:4162" },
  { "SessionMapState", "SpellWorldReadyFx", nil, "SpellLogic.lua:586" },
  { "SessionMapState", "LaserSpellDown", nil, "SpellLogic.lua:1868" },
  { "SessionMapState", "LaserHitTargets", nil, "SpellLogic.lua:1831" },
  { "SessionMapState", "SuitCost", nil, "WeaponLogic.lua:2567" },
  { "SessionMapState", "SuitBlockGraphic", nil, "WeaponLogic.lua:2496" },
  { "SessionMapState", "CancelSuitExBlinkForce", nil, "WeaponLogic.lua:297" },
  { "SessionMapState", "ExistingMissileTargetId", nil, "WeaponLogic.lua:2404" },
  { "SessionMapState", "SupaySoundId", nil, "PowersLogic.lua:6616" },
  { "SessionMapState", "EmpoweredEx", nil, "WeaponLogic.lua:1860" },
  { "SessionMapState", "TorchExSpecial", nil, "WeaponLogic.lua:1909" },
  { "SessionMapState", "TorchPrimaryCacheDirty", nil, "TraitLogic.lua:604" },
  { "SessionMapState", "TorchSpecialCacheDirty", nil, "TraitLogic.lua:603" },
  { "SessionMapState", "CauseOfDeathOverride", nil, "KeepsakeLogic.lua:465" },
  { "SessionMapState", "BlockDeathCauseOfDeath", nil, "CombatLogic.lua:2321" },
  { "SessionMapState", "BlockDeathCauseOfDeathDisplay", nil, "CombatLogic.lua:2322" },
  { "SessionMapState", "LastHeroDamage", nil, "SpellLogic.lua:2411" },
  { "SessionMapState", "LastSpeedChange", nil, "PowersLogic.lua:1098" },
  { "SessionMapState", "MagnetismMultiplier", nil, "WeaponLogic.lua:1648" },
  { "SessionMapState", "SpellInProgress", nil, "SpellLogic.lua:1786" },
  { "SessionMapState", "SpellUsed", nil, "SpellLogic.lua:389" },
  { "SessionMapState", "InsideCastSpeedPropertyChanges", nil, "PowersLogic.lua:514" },
  { "SessionMapState", "LastCastProjectileId", nil, "MetaUpgradeLogic.lua:313" },
  { "SessionMapState", "LastCastProjectileVolley", nil, "MetaUpgradeLogic.lua:314" },
  { "SessionMapState", "LastHestiaProjectileId", nil, "PowersLogic.lua:1660" },
  { "SessionMapState", "DeactivatePerfectDamageBonus", nil, "PowersLogic.lua:5228" },
  { "SessionMapState", "LowHealthPresentation", nil, "EventPresentation.lua:452" },
  { "SessionMapState", "ValidEffects", nil, "SpellLogic.lua:667" },
  { "SessionMapState", "ActiveSkullImpulse", nil, "PowersLogic.lua:5287" },
  { "SessionMapState", "ThrowWeaponDeferred", nil, "WeaponLogic.lua:1614" },
  { "SessionMapState", "CumulativeManaRegen", nil, "PowersLogic.lua:6695" },
  { "SessionMapState", "NextPerfectChargeTimeStart", nil, "WeaponLogic.lua:1813" },
  { "SessionMapState", "NextPerfectChargeTimeEnd", nil, "WeaponLogic.lua:1814" },
  { "SessionMapState", "OlympianBoonCountBoost", nil, "PowersLogic.lua:3133" },
  { "SessionMapState", "PoseidonRegeneration", nil, "SpellLogic.lua:473" },
  { "SessionMapState", "PoseidonSprintSpent", nil, "PowersLogic.lua:1897" },
  { "SessionMapState", "ShivaMaxStackPresentation", nil, "EffectLogic.lua:1232" },
  { "SessionMapState", "ReverseBurn", nil, "SpellLogic.lua:2471" },
  { "SessionMapState", "SpellDodge", nil, "SpellLogic.lua:355" },
  { "SessionMapState", "SpellSpeed", nil, "SpellLogic.lua:359" },
  { "SessionMapState", "DrinkCritVolleys", TABLE, "RoomLogic.lua:422" },
  { "SessionMapState", "LeapCritVolleys", TABLE, "RoomLogic.lua:431" },
  { "SessionMapState", "DrinkCritProjectileIds", TABLE, "RoomLogic.lua:423" },
  { "SessionMapState", "LeapCritProjectileIds", TABLE, "RoomLogic.lua:432" },
  { "SessionMapState", "ManaDropId", nil, "PowersLogic.lua:1957" },
  { "SessionMapState", "DrinkDropId", nil, "PowersLogic.lua:2058" },
  { "SessionMapState", "QueuedEnemies", nil, "WeaponLogic.lua:2382" },
  { "SessionMapState", "ManaIndicatorCustomColor", nil, "WeaponLogic.lua:2531" },
  { "SessionMapState", "ManaIndicatorCustomHSV", nil, "WeaponLogic.lua:2532" },
  { "SessionMapState", "LastExMove", nil, "PowersLogic.lua:5828" },
  { "SessionMapState", "CurrentExProjectile", nil, "PowersLogic.lua:5360" },
  { "SessionMapState", "ReadiedMassiveAttacks", TABLE, "RoomLogic.lua:389" },
  { "SessionMapState", "ArmCast", nil, "MetaUpgradeLogic.lua:322" },
  { "SessionMapState", "SpellHealWindow", 0, "RoomLogic.lua:413" },
  { "SessionMapState", "CurrentExAttachedProjectiles", nil, "PowersLogic.lua:5362" },
  { "SessionMapState", "ThrowWeaponCharged", nil, "WeaponLogic.lua:1559" },
  { "SessionMapState", "LifeOnKillRecord", TABLE, "RoomLogic.lua:414" },
  { "SessionMapState", "ConsecutiveMissileHits", TABLE, "RoomLogic.lua:429" },
  { "SessionMapState", "ConsecutiveMoonBeamHits", TABLE, "RoomLogic.lua:430" },
  { "SessionMapState", "InvalidRepeatCastIds", nil, "PowersLogic.lua:4397" },
  { "SessionMapState", "SuitChargedAttackIds", TABLE, "RoomLogic.lua:421" },
  { "SessionMapState", "OverrideProjectileStartColor", nil, "SpellLogic.lua:1819" },
  { "SessionMapState", "OverrideProjectileColorName", nil, "SpellLogic.lua:1821" },
  { "SessionMapState", "OverrideProjectileColor", nil, "SpellLogic.lua:1820" },
  { "SessionMapState", "CastAttachTriggered", nil, "MetaUpgradeLogic.lua:315" },
  { "SessionMapState", "BulletCount", 1, "RoomLogic.lua:463" },
  { "SessionMapState", "NextPoseidonManaActiveTime", nil, "PowersLogic.lua:1813" },
  -- SessionState (RoomLogic.lua:108, once per session)
  { "SessionState", "PropertyChangeList", propertyChangeList, "RoomLogic.lua:119" },
}

-- Thread tags of "the hero" (D047 P4, §11.8): the scheduler's thread names
-- (Main.lua wait / SetThreadWait / HasThread / killTaggedThreads) that retail
-- uses for one hero's threads (mana regen, weapon and hex timers). One name
-- for the whole world means two seats share one thread slot: the second
-- seat's ManaRegen finds the first seat's thread and returns (§9.8). While a
-- seat hero runs, these tags get the seat as a suffix (Fields.seatTag).
-- tools/research/seat_fields.py --check keeps this list complete.
Fields.TAGS = {
  "EncounterInvulnerabilityFalloff", "PoseidonRegeneration", "RepeatCastThread", "RepeatWeaponThread",
  "IdleManaRegen", "ManaRegenInterval", "RepeatSpecialThread", "SupayAttackAutofire", "TorchRepeatDetonationThread",
  "SupaySpecialAutofire", "ChargeInterval", "LaserHoldDuration", "ManaRegenStartup", "SpellTransformTimer",
  "DashWeapon", "DropStoredAmmoHero", "MovingManaRegen", "PoisonGasThread", "PoseidonManaInterval",
  "WeaponTimeSlow", "CastCircleRegen", "DaggerBlockShield", "DemeterSprintThread", "LaserHoldDurationFalloff",
  "NoSuitTarget", "SpeedModifierFalloff", "TorchExEmpower", "SuitFireThread",
}
local TAGSET = {}
for _, tag in ipairs(Fields.TAGS) do TAGSET[tag] = true end
-- Tags built from a held trait's name: the trait itself (MassiveAttackSetup,
-- RemoveHealthBufferOnDelay), <Trait>HUD (ActivateTraitAfterDelay),
-- <Trait>Final (RemoveHealthBufferOnDelay).
local TRAIT_TAG_SUFFIXES = { "", "HUD", "Final" }

-- True when `tag` names one hero's thread for `hero`.
function Fields.isSeatTag(hero, tag)
  if type(tag) ~= "string" then return false end
  if TAGSET[tag] then return true end
  local traits = type(hero) == "table" and hero.TraitDictionary
  if type(traits) ~= "table" then return false end
  for _, suffix in ipairs(TRAIT_TAG_SUFFIXES) do
    if suffix == "" then
      if traits[tag] then return true end
    elseif #tag > #suffix and tag:sub(-#suffix) == suffix and traits[tag:sub(1, -#suffix - 1)] then
      return true
    end
  end
  return false
end

function Fields.seatTag(tag, seat) return tag .. "@seat" .. seat end

function Fields.baseTag(tag)
  return type(tag) == "string" and tag:match("^(.-)@seat%d+$") or nil
end

-- Retail looks up SessionMapState.ElapsedTimeMultiplierIgnores by the
-- thread's tag (Main.lua:189/325/351); keys are written with the base name.
-- A per-seat tag reads its base name's entry.
local IGNORES_META = { __index = function(t, key)
  local base = Fields.baseTag(key)
  if base then return rawget(t, base) end
end }
function Fields.ensureIgnores(g)
  local map = type(g.SessionMapState) == "table" and g.SessionMapState or nil
  local ignores = map and map.ElapsedTimeMultiplierIgnores
  if type(ignores) == "table" and getmetatable(ignores) == nil then setmetatable(ignores, IGNORES_META) end
end

-- What retail LeaveRoom carries from "the hero's" state into the next room
-- (RoomLogic.lua:4308-4309: SessionMapState.TimedBuffStartTimes ->
-- nextRoom.TimedBuffStartTimes, read back by the hero's own
-- RestoreLastRoomKillBuff). Retail does it for the hero LeaveRoom runs as;
-- the seat context does it for every other seat (Ctx.carryOnLeave).
Fields.CARRY = { { from = "SessionMapState.TimedBuffStartTimes", to = "TimedBuffStartTimes", where = "RoomLogic.lua:4308" } }

-- The retail functions H2T copies segment by segment or depends on the exact
-- shape of (argument positions, upvalue names), with the digest of the
-- source H2T was written against: sha256 of the function's lines (trailing
-- blanks stripped) from `function <name>(` to the first column-0 `end`
-- (a block `OnUsed{` to its column-0 `}`), first 16 hex digits.
-- tools/research/seat_fields.py --check reports DRIFT when the installed
-- scripts differ: compare that function with the H2T code named here.
-- { file, function, digest, H2T code that follows it }
Fields.RETAIL_BASIS = {
  { "RoomLogic.lua", "SetupHeroObject", "a496e1d7db03a2a8", "seat_context roomSetup (P2: per-hero segments)" },
  { "RoomLogic.lua", "StartRoom", "d519ccbf0a12f052", "seat_context roomSetup (P2: hero part of StartRoom)" },
  { "RoomLogic.lua", "StartEncounterEffects", "a05df164188fd83e", "seat_context encounterStartForHero (§11.9)" },
  { "RoomLogic.lua", "EndEncounterEffects", "efcf439bd43ab2b4", "seat_context encounterEndForHero (§11.9)" },
  { "RoomLogic.lua", "LeaveRoom", "f9255a95cce6aab3", "seat_fields CARRY (§11.9: TimedBuffStartTimes into the next room)" },
  { "TraitLogic.lua", "AddTraitToHeroSource", "a98415e15685241e", "seat_context HERO_EVENTS (§11.10: the grant after waits and presentation)" },
  { "EventLogic.lua", "AwardContractTrait", "6ec2c229c00dcf3f", "seat_context HERO_EVENTS (§11.10: whole function per seat)" },
  { "BiomeStateLogic.lua", "CheckBiomeStateStart", "7b507be9fe525971", "seat_context HERO_EVENTS (§11.10: the hero part of a biome start room)" },
  { "CombatLogic.lua", "CheckInvulnerabilityFrameTrigger", "b56886d72e2709dc", "seat_fields LOCALS (upvalue recentHeroDamage)" },
  { "InteractLogic.lua", "OnUsed{", "ec68acdca2df47f0", "stock_reward stockUse (the OnUsed handler body, D037)" },
  { "Main.lua", "resume", "2e1b3a652bf7d64d", "seat_context onResume (the task switch point, its argument shape)" },
  { "Main.lua", "dispatch", "493b712bef5c3a15", "seat_context detectDispatch (call shape: one argument after func)" },
  { "Main.lua", "thread", "6686ddc5fa9c0b4c", "seat_context detectDispatch (call shape: five arguments after func)" },
  { "Main.lua", "wait", "5f59c06526a9c7da", "seat_context onTag (tag is argument 2)" },
  { "Main.lua", "waitUnmodified", "1429601aeffdf287", "seat_context onTag (tag is argument 2)" },
  { "Main.lua", "SetElapsedTimeMultiplier", "15caeffef32b6073", "seat_context onTag (tag is argument 2)" },
  { "Main.lua", "SetThreadWait", "08739bfe0b9f9075", "seat_context onTag (tag is argument 1)" },
  { "Main.lua", "HasThread", "38f6b585202f8f65", "seat_context onTag (tag is argument 1)" },
  { "Main.lua", "killTaggedThreads", "e3dbab672408b8cf", "seat_context onTag (tag is argument 1)" },
  { "Main.lua", "hurryUpWaitingThreads", "157a02e569ee84b5", "seat_context onTag (tag is argument 1)" },
  -- P7: the per-seat input blocks keep these functions' keys (flag, control
  -- name) and run them only for the retail unit's seat (hack/seat_block.lua).
  { "InteractLogic.lua", "TogglePlayerMove", "47b427f719f69a40", "seat_block SeatMoveBlockCall (move:<flag>)" },
  { "InteractLogic.lua", "ToggleCombatControl", "10138c97e119e5a9", "seat_block SeatControlBlockCall (control:<name>:<flag>, flag default Generic)" },
  { "InteractLogic.lua", "ClearCombatControlBlock", "e7e2c47e70230fdf", "seat_block SeatClearControlCall (every control of a flag)" },
  { "InteractLogic.lua", "AddControlBlock", "e87267ff3f522507", "seat_block SeatOneControlCall" },
  { "InteractLogic.lua", "RemoveControlBlock", "19e720fe3e390861", "seat_block SeatOneControlCall" },
  { "UILogic.lua", "FreezePlayerUnit", "7f8e330ec3b0b9cd", "seat_block (made of ToggleCombatControl + TogglePlayerMove; not hooked itself)" },
  { "UILogic.lua", "UnfreezePlayerUnit", "af8cf6c9a23c6191", "seat_block (ClearCombatControlBlock + TogglePlayerMove; not hooked itself)" },
  { "RoomLogic.lua", "SetupAI", "33d6990c98355e91", "seat_block Part.AI_TASKS (an enemy's AI task starts as thread(StagedAI) or thread(SetAI))" },
  -- lead 1B: reward kinds decided per seat (hack/reward_kinds.lua) and a
  -- seat's own kind taken on a stand-in (hack/seat_use.lua Game:UseOwnKind).
  { "RewardLogic.lua", "SpawnPerfectClearRoomReward", "eabd688df36ed7fb", "reward_kinds DECISIONS (the consolation condition; the normal branch is SpawnRoomReward)" },
  { "EventLogic.lua", "HandleChallengeLoot", "f0f0f404f0c61a4d", "reward_kinds DECISIONS (the PerfectClear consolation condition)" },
  { "RewardLogic.lua", "SpawnRoomReward", "a96c288c1c662e8c", "seat_use SeatKindItem (how a room consumable is built)" },
  { "InteractLogic.lua", "UseConsumableItem", "2638bfc796e32603", "seat_use retire (the object's removal after the last share)" },
  -- P6: per-seat key prefixing on hero-subject tasks (seat_context cooldownKey).
  { "UtilityLogic.lua", "CheckCooldown", "6e576587543006dc", "seat_context cooldownKey (per-seat key prefix in hero-subject tasks)" },
  { "UtilityLogic.lua", "CheckCooldownNoTrigger", "abb6d28d3d41e26c", "seat_context cooldownKey (per-seat key prefix in hero-subject tasks)" },
  { "UtilityLogic.lua", "TriggerCooldown", "3b1f42fe7268d452", "seat_context cooldownKey (per-seat key prefix in hero-subject tasks)" },
  { "UtilityLogic.lua", "ResetCooldown", "d5d6bb1a2761c9c9", "seat_context cooldownKey (per-seat key prefix in hero-subject tasks)" },
  { "UtilityLogic.lua", "CheckCountInWindow", "b6d5e9e83ce3a70d", "seat_context cooldownKey (per-seat key prefix in hero-subject tasks)" },
}

-- File-level locals: the retail function whose upvalue holds each.
Fields.LOCALS = { recentHeroDamage = "CheckInvulnerabilityFrameTrigger" }

-- Every per-seat field of the current room also lives on the previous room
-- (retail GetPreviousRoom, RunLogic.lua:1931): a seat's own setup that reads
-- the room it just left (CarryOverBloodDropBonus, PowersLogic.lua:903) reads
-- its own value there.
do
  local mirrors = {}
  for _, spec in ipairs(Fields.LIST) do
    if spec[1] == "CurrentRoom" then mirrors[#mirrors + 1] = { "PreviousRoom", spec[2], spec[3], spec[4] } end
  end
  for _, spec in ipairs(mirrors) do Fields.LIST[#Fields.LIST + 1] = spec end
end

local CONTAINERS = { "CurrentRun", "CurrentRoom", "PreviousRoom", "Encounter", "ChallengeEncounter", "MapState",
  "SessionMapState", "SessionState", "local" }
local NIL = { __h2tNilSentinel = true } -- a stored nil (survives hot-reload across module reloads)
local function isNilSentinel(v)
  return v == NIL or (type(v) == "table" and v.__h2tNilSentinel == true)
end

local function weakKeys() return setmetatable({}, { __mode = "k" }) end

function Fields.new()
  return {
    owner = nil, set = nil, run = nil,
    -- hero -> { [container table] = { [key] = value (NIL for nil) } }: a
    -- seat's value is tied to the container it was taken from.
    store = weakKeys(),
    upIndex = weakKeys(),    -- retail function -> upvalue index | false
    n = { swaps = 0, adopt = 0, reset = 0, entry = 0, tags = 0, carried = 0 },
  }
end

-- Retail's start value of a field for `hero` (g: the game globals).
local function initValue(init, g, hero)
  if init == TABLE then return {} end
  if type(init) == "function" then return init() end
  if type(init) == "table" and init.heroTrait then
    local run = g and type(g.CurrentRun) == "table" and g.CurrentRun or nil
    if not run or type(g.GetTotalHeroTraitValue) ~= "function" or type(hero) ~= "table" then return 0 end
    -- A read with the seat's hero as "the hero"; no task runs in between.
    local previous = run.Hero
    run.Hero = hero
    local ok, value = pcall(g.GetTotalHeroTraitValue, init.heroTrait)
    run.Hero = previous
    return ok and value or 0
  end
  return init
end

-- The upvalue index of `name` in `fn` (cached per function), or false.
local function upvalue(F, fn, name)
  if type(fn) ~= "function" then return false end
  local index = F.upIndex[fn]
  if index ~= nil then return index end
  index = false
  local getupvalue = debug and debug.getupvalue
  if type(getupvalue) == "function" and type(debug.setupvalue) == "function" then
    for i = 1, 255 do
      local upName = getupvalue(fn, i)
      if upName == nil then break end
      if upName == name then index = i; break end
    end
  end
  F.upIndex[fn] = index
  return index
end

local function previousRoom(g, run, room)
  local ok, prev = false, nil
  if type(g.GetPreviousRoom) == "function" and (g.CurrentHubRoom ~= nil or type(run.RoomHistory) == "table") then
    ok, prev = pcall(g.GetPreviousRoom, run)
  end
  if ok and type(prev) == "table" and prev ~= room then return prev end
end

-- The current container tables. original(name) = the retail function under
-- the hook chain (the "container" of a file-level local is that function).
local function containers(g, original)
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
  local boxes = {
    CurrentRun = run, CurrentRoom = room,
    PreviousRoom = run and previousRoom(g, run, room) or nil,
    Encounter = room and type(room.Encounter) == "table" and room.Encounter or nil,
    ChallengeEncounter = room and type(room.ChallengeEncounter) == "table" and room.ChallengeEncounter or nil,
    MapState = type(g.MapState) == "table" and g.MapState or nil,
    SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or nil,
    SessionState = type(g.SessionState) == "table" and g.SessionState or nil,
  }
  boxes.locals = {}
  for name, fnName in pairs(Fields.LOCALS) do
    local fn = original and original(fnName) or g[fnName]
    if type(fn) == "function" then boxes.locals[name] = fn end
  end
  return boxes
end
Fields.containers = containers

local function boxOf(boxes, spec)
  if spec[1] == "local" then return boxes.locals[spec[2]] end
  return boxes[spec[1]]
end

local function read(F, box, spec)
  if spec[1] == "local" then
    local index = upvalue(F, box, spec[2])
    if not index then return nil end
    local _, value = debug.getupvalue(box, index)
    return value
  end
  return box[spec[2]]
end

local function write(F, box, spec, value)
  if spec[1] == "local" then
    local index = upvalue(F, box, spec[2])
    if index then debug.setupvalue(box, index, value) end
    return
  end
  box[spec[2]] = value
end

local function stored(F, hero, box, key)
  local byBox = F.store[hero]
  local values = byBox and byBox[box]
  local value = values and values[key]
  if value == nil then return nil, false end
  if isNilSentinel(value) then return nil, true end
  return value, true
end

local function keep(F, hero, box, key, value)
  local byBox = F.store[hero]
  if not byBox then byBox = weakKeys(); F.store[hero] = byBox end
  local values = byBox[box]
  if not values then values = {}; byBox[box] = values end
  if value == nil or isNilSentinel(value) then values[key] = NIL else values[key] = value end
end

-- Moves the world's per-seat values from F.owner to `to`. Call with the
-- CurrentRun.Hero H2T is about to set; `run` is g.CurrentRun.
function Fields.switch(F, g, run, to, original)
  -- A CurrentRun.Hero H2T did not set (new run, hub, restore): the world
  -- holds that hero's values now.
  if F.owner == nil or run ~= F.run or run.Hero ~= F.set then
    if F.owner ~= nil and F.owner ~= run.Hero then F.n.adopt = F.n.adopt + 1 end
    F.owner = run.Hero
  end
  F.run = run
  if F.owner == to or to == nil then F.set = to; return end
  local boxes = containers(g, original)
  local from = F.owner
  for _, spec in ipairs(Fields.LIST) do
    local box = boxOf(boxes, spec)
    if box then keep(F, from, box, spec[2], read(F, box, spec)) end
  end
  local reset = false
  for _, spec in ipairs(Fields.LIST) do
    local box = boxOf(boxes, spec)
    if box then
      local value, found = stored(F, to, box, spec[2])
      if found then
        write(F, box, spec, value)
      else
        write(F, box, spec, initValue(spec[3], g, to))
        reset = true
      end
    end
  end
  if reset then F.n.reset = F.n.reset + 1 end
  F.owner, F.set = to, to
  F.n.swaps = F.n.swaps + 1
end

-- `hero`'s value of field `key` in container table `box`, kept for when
-- that container is current (a room the hero is about to enter: the per-seat
-- half of what retail writes into the next room for "the hero").
function Fields.put(F, hero, box, key, value)
  keep(F, hero, box, key, value)
  F.n.carried = (F.n.carried or 0) + 1
end

-- The value `hero` has for field index i now: the world's while it owns the
-- world, else the one kept for it in the same container, else retail's
-- start value. present = false when the container does not exist.
function Fields.value(F, g, hero, i, original)
  local spec = Fields.LIST[i]
  local box = boxOf(containers(g, original), spec)
  if not box then return nil, false end
  if F == nil or F.owner == nil or hero == F.owner then return read(F or Fields.new(), box, spec), true end
  local value, found = stored(F, hero, box, spec[2])
  if found then return value, true end
  return initValue(spec[3], g, hero), true
end

function Fields.index(key)
  for i, spec in ipairs(Fields.LIST) do
    if spec[2] == key or (spec[1] .. "." .. spec[2]) == key then return i end
  end
end

-- A short text of a value: numbers and strings as they are, tables as
-- {k=v,...} (first 4 entries, sorted keys).
local function scalar(value)
  if type(value) == "number" then return ("%.10g"):format(value) end
  return tostring(value)
end

local function show(value)
  if type(value) ~= "table" then return scalar(value) end
  local keys = {}
  for k in pairs(value) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for j = 1, math.min(#keys, 4) do
    local v = value[keys[j]]
    parts[#parts + 1] = tostring(keys[j]) .. "=" .. (type(v) == "table" and "{..}" or scalar(v))
  end
  if #keys > 4 then parts[#parts + 1] = "+" .. (#keys - 4) end
  return "{" .. table.concat(parts, ",") .. "}"
end
Fields.show = show

local function isInit(value, init)
  if type(init) == "table" and init.heroTrait then return false end -- depends on the hero: always shown
  if init == TABLE or type(init) == "function" then
    if type(value) ~= "table" then return false end
    if init == TABLE then return next(value) == nil end
    for _, v in pairs(value) do if type(v) ~= "table" or next(v) ~= nil then return false end end
    return true
  end
  return value == init
end

-- "key=value ..." for one hero: the fields named in `keys` (all when nil);
-- without `keys` only those not at retail's start value.
function Fields.describe(F, g, hero, keys, original)
  local parts = {}
  local function add(i)
    local spec = Fields.LIST[i]
    local label = (spec[1] == "PreviousRoom" or spec[1]:match("Encounter$")) and (spec[1] .. "." .. spec[2]) or spec[2]
    local value, present = Fields.value(F, g, hero, i, original)
    if not present then
      if keys then parts[#parts + 1] = label .. "=-" end
    elseif keys or not isInit(value, spec[3]) then
      parts[#parts + 1] = label .. "=" .. show(value):gsub("%s", "_")
    end
  end
  if keys then
    for _, key in ipairs(keys) do
      local i = Fields.index(key)
      if i then add(i) else parts[#parts + 1] = key .. "=?" end
    end
  else
    for i = 1, #Fields.LIST do add(i) end
  end
  return #parts > 0 and table.concat(parts, " ") or "none"
end

function Fields.line(F, g, original, ownerSeat)
  F = F or Fields.new()
  local missing = {}
  for name, fnName in pairs(Fields.LOCALS) do
    local fn = original and original(fnName) or g[fnName]
    if type(fn) == "function" and not upvalue(F, fn, name) then missing[#missing + 1] = name end
  end
  table.sort(missing)
  return ("seatFields fields=%d tags=%d owner=%s swaps=%d adopt=%d reset=%d entry=%d seatTags=%d locals=%s"):format(
    #Fields.LIST, #Fields.TAGS, tostring(ownerSeat or "-"), F.n.swaps, F.n.adopt, F.n.reset, F.n.entry, F.n.tags or 0,
    #missing > 0 and ("missing:" .. table.concat(missing, ",")) or "ok")
end

Fields.CONTAINERS = CONTAINERS
-- D137 §5.1a / §5.6B: H-18 damageWindow metadata (recentHeroDamage upvalue upgrades
-- to D137Closure.DamageWindow {currentAccum, pendingDeducts, frameInvulnTimerId},
-- with 1.3s invuln duration uniquely owned by XH-03.frame_invuln_end).
Fields.H18_UPVALUE = "recentHeroDamage"
return Fields
