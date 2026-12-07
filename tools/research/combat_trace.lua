-- Read / write sets of core combat interactions (D070/D071/D072/D073) traced
-- on the installed retail scripts with tests/lib/rw_trace.lua. Writes the
-- graphview trace JSON (docs/research/sync-graph.md).
--
--   luatex --luaonly tools/research/combat_trace.lua <Content/Scripts> [out.json] [--check]
-- (--check compares with the file instead of writing it)
--
-- Segments:
--   F_Combat01  normal combat room (move/dash, fire, hit/damage, status effects,
--               Origination, AI target selection, kill, reward spawn & claim)
--   F_Boss01    guardian room (Hecate combo breaker, health threshold, stage
--               transition, boss kill)
-- Each case's `setup` prepares its pre-state outside the trace; only `fn` is
-- traced. Cross-seat effect dependencies (mem_fence, D071 supplement) are
-- extracted between writers and later readers on shared Unit.* states.
local scripts = assert(arg[1], "usage: combat_trace.lua <Content/Scripts> [out.json] [--check]")
local out, check = "tools/research/combat_trace.json", false
for i = 2, #arg do if arg[i] == "--check" then check = true else out = arg[i] end end
io.stdout:setvbuf("no")
io.stderr:setvbuf("no")
math.randomseed(1)
local SeatState = dofile("src/multiplayer/seat_state.lua")
local Trace = dofile("tests/lib/rw_trace.lua")

local function noop() end

local function keyLess(a, b)
  local ta, tb = type(a), type(b)
  if ta ~= tb then return ta < tb end
  if ta == "number" or ta == "string" then return a < b end
  return tostring(a) < tostring(b)
end
local function sortedPairs(t)
  local mt = getmetatable(t)
  local keys, vals = {}, {}
  if mt and mt.__pairs then
    local f, s, c = mt.__pairs(t)
    for k, v in f, s, c do keys[#keys + 1] = k; vals[k] = v end
  else
    for k, v in next, t do keys[#keys + 1] = k; vals[k] = v end
  end
  table.sort(keys, keyLess)
  local i = 0
  return function()
    i = i + 1
    local k = keys[i]
    if k ~= nil then return k, vals[k] end
  end, t, nil
end

-- Capture retail trigger callbacks registered via OnWeaponFired / OnProjectileArm
-- during stock_world(scripts) load (stock_world falls back to _G for engine globals).
local capturedTriggers = { weaponAny = {}, weaponByName = {}, projArmByName = {} }
local function installTriggerCapture()
  _G.OnWeaponFired = function(arg1)
    if type(arg1) == "table" then
      if type(arg1[1]) == "function" then
        capturedTriggers.weaponAny[#capturedTriggers.weaponAny + 1] = arg1[1]
      elseif type(arg1[1]) == "string" and type(arg1[2]) == "function" then
        local name = arg1[1]
        capturedTriggers.weaponByName[name] = capturedTriggers.weaponByName[name] or {}
        capturedTriggers.weaponByName[name][#capturedTriggers.weaponByName[name] + 1] = arg1[2]
      elseif type(arg1[1]) == "table" and type(arg1[2]) == "function" then
        for _, name in ipairs(arg1[1]) do
          capturedTriggers.weaponByName[name] = capturedTriggers.weaponByName[name] or {}
          capturedTriggers.weaponByName[name][#capturedTriggers.weaponByName[name] + 1] = arg1[2]
        end
      end
    end
  end
  _G.OnProjectileArm = function(arg1)
    if type(arg1) == "table" and type(arg1[1]) == "string" and type(arg1[2]) == "function" then
      local name = arg1[1]
      capturedTriggers.projArmByName[name] = capturedTriggers.projArmByName[name] or {}
      capturedTriggers.projArmByName[name][#capturedTriggers.projArmByName[name] + 1] = arg1[2]
    end
  end
end
local function clearTriggerCapture()
  _G.OnWeaponFired = nil
  _G.OnProjectileArm = nil
end

local COMMON_STUBS = "通用桩（同 hub_trace.lua）：受击/击杀/条血/语音/镜头/震动/UI/成就纯演出函数置空，RandomChance 返回 false（去随机抖动）；ApplyEffect/ClearEffect/OnWeaponFired 路由到被追踪单位的真实原版逻辑"

local unitsById = {}
local nextSpawnId = 90001
local worldRef

local function world()
  installTriggerCapture()
  local g = dofile("tests/lib/stock_world.lua")(scripts)
  clearTriggerCapture()
  rawset(g, "pairs", sortedPairs)

  -- Pure presentation stubs (D078: display/audio/camera/VFX, not state).
  for _, name in ipairs({
    "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus",
    "ConsumableUsedPresentation", "RemoveScreenEdgeIndicator", "RemoveStoreItem",
    "CheckProgressAchievements", "CheckAchievement", "HideCombatUI", "ShowCombatUI",
    "TraitUIAdd", "TraitUIRemove", "TraitUIUpdateText", "UpdateWeaponMana",
    "WeaponFailedNoManaPresentation", "DoWeaponFireSimulationSlow", "DoCameraMotion",
    "DoWeaponScreenshake", "DoRumble", "DamagePresentation", "ArmorDamagePresentation",
    "SpecialHitPresentation", "GenericDamagePresentation", "DisplayDamageText",
    "KillPresentation", "PostEnemyKillPresentation", "BlockedDamageInvulnerablePresentation",
    "EffectApplyPresentation", "UpdateHealthBar", "CreateHealthBar", "CreateScorchHealthBar",
    "StopStatusAnimation", "UpdateEffectStacks", "RoomRewardPreSpawnPresentation",
    "ArmorBreakPresentation", "HealthTickDecrementPresentation", "HeroDamagePresentation",
    "InvulnerabilityFramePresentationStart", "InvulnerabilityFramePresentationEnd",
    "HecateDarkSideTransformPresentation", "HecateDarkSideEndPresentation",
    "MoneyShieldBlockPresentation", "MoneyShieldDeactivatedPresentation",
    "MarkObjectiveComplete", "MarkObjectivesComplete", "CheckBurningHitReaction",
    "CheckAutoSprint", "CheckDashManeuverEnd", "CreateZeusBolt",
    "RemoveEffectBlockOnDelay", "RemoveEffectOnDelay", "HandleBurnStacks",
    "FinishTargetMarker", "HUDTraitAddedPresentation", "TraitUIActivateTrait",
    "SetupElementalTraitUpdatedPresentation", "UpdateManaMeterUI", "MaxHealthIncreaseText",
    "UpdateHeroTraitValuesCache",
  }) do
    g[name] = noop
  end
  g.wait, g.waitUntil, g.waitUnmodified = noop, noop, noop
  g._worldTime, g._worldTimeUnmodified = 1000, 1000
  g.RandomChance = function() return false end
  g.RandomInt = function(a) return a end
  g.RandomFloat = function(a) return a end
  g.GetTime = function() return 1000 end
  g.ScreenCenterX, g.ScreenCenterY, g.ScreenScaleX, g.ScreenScaleY = 960, 540, 1, 1
  g.ScreenCenterNativeOffsetX, g.ScreenCenterNativeOffsetY = 0, 0
  g.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0, EasyMode = false, EasyModeResistanceCap = 0.8 }
  g.GetAngle = function() return 0 end
  g.GetAngleBetween = function() return 0 end
  g.GetDistance = function(args)
    if args and args.Id and args.DestinationId and args.Id ~= args.DestinationId then return 120 end
    return 0
  end
  g.GetClosest = function(args)
    if args and args.DestinationIds and #args.DestinationIds > 0 then return args.DestinationIds[1] end
    return 0
  end
  g.GetClosestIds = function(args) return args and args.DestinationIds or {} end
  g.GetIds = function() return {} end
  g.GetIdsByType = function() return {} end
  g.GetInactiveIdsByType = function() return {} end
  g.IsCharmed = function() return false end
  g.IsAlive = function(args)
    local u = args and unitsById[args.Id]
    return u ~= nil and not u.IsDead
  end
  g.IsMoving = function() return false end
  g.IsControlDown = function() return false end
  g.IsHorizontallyFlipped = function() return false end
  g.IsScreenOpen = function() return false end
  g.IsShownInHUD = function() return true end
  g.GetUnitDataValue = function() return 0 end
  g.GetWeaponDataValue = function() return 0 end
  g.GetBaseDataValue = function() return 500 end
  g.GetLocation = function() return { X = 1000, Y = 800 } end
  g.SpawnObstacle = function() nextSpawnId = nextSpawnId + 1; return nextSpawnId end
  g.SpawnUnit = function() nextSpawnId = nextSpawnId + 1; return nextSpawnId end
  g.SetInvulnerable = noop
  g.SetVulnerable = noop
  g.IsInvulnerable = function(args)
    local u = args and unitsById[args.Id]
    return u ~= nil and not g.IsEmpty(u.InvulnerableFlags)
  end
  g.HasEffect = function(args)
    local u = args and unitsById[args.Id]
    return u ~= nil and u.ActiveEffects ~= nil and u.ActiveEffects[args.EffectName] ~= nil
  end
  g.ApplyEffect = function(args)
    local victim = args and unitsById[args.DestinationId]
    if not victim then return end
    local ed = g.EffectData[args.EffectName]
    local dp = args.DataProperties or (ed and (ed.DataProperties or ed.EffectData)) or {}
    local reapplied = victim.ActiveEffects and victim.ActiveEffects[args.EffectName] ~= nil
    local ta = {
      Victim = victim,
      AttackerId = args.Id,
      triggeredById = args.Id,
      AttackerTable = unitsById[args.Id],
      EffectName = args.EffectName,
      Stacks = args.NumStacks or args.Stacks or dp.Stacks or 1,
      Amount = args.Amount or dp.Amount or 0,
      ElapsedTimeMultiplier = args.ElapsedTimeMultiplier or dp.ElapsedTimeMultiplier or 1,
      Cooldown = args.Cooldown or dp.Cooldown,
      Modifier = dp.Modifier,
      EffectType = dp.Type,
      Duration = dp.Duration,
      IsVulnerabilityEffect = dp.IsVulnerabilityEffect,
      Reapplied = reapplied,
    }
    g.EffectApply(victim, ta)
  end
  g.ClearEffect = function(args)
    if not args then return end
    local ids = args.Ids or (args.Id and { args.Id }) or {}
    local exclude = {}
    for _, ex in ipairs(args.ExcludeNames or {}) do exclude[ex] = true end
    for _, id in ipairs(ids) do
      local u = unitsById[id]
      if u and u.ActiveEffects then
        if args.All then
          local names = {}
          for ename in sortedPairs(u.ActiveEffects) do
            if not exclude[ename] then names[#names + 1] = ename end
          end
          table.sort(names)
          for _, ename in ipairs(names) do
            local ed = g.EffectData[ename]
            local dp = ed and (ed.DataProperties or ed.EffectData) or {}
            g.EffectClear(u, { Victim = u, EffectName = ename, Exists = true, EffectType = dp.Type, IsVulnerabilityEffect = dp.IsVulnerabilityEffect, ElapsedTimeMultiplier = dp.ElapsedTimeMultiplier or 1 })
          end
        elseif args.Name and u.ActiveEffects[args.Name] ~= nil then
          local ed = g.EffectData[args.Name]
          local dp = ed and (ed.DataProperties or ed.EffectData) or {}
          g.EffectClear(u, { Victim = u, EffectName = args.Name, Exists = true, EffectType = dp.Type, IsVulnerabilityEffect = dp.IsVulnerabilityEffect, ElapsedTimeMultiplier = dp.ElapsedTimeMultiplier or 1 })
        end
      end
    end
  end

  -- Run gameplay threads inline; skip async presentation / infinite loop ticks.
  local skipThreads = {
    [g.PlayVoiceLines] = true,
    [g.DamagePresentation] = true,
    [g.ArmorDamagePresentation] = true,
    [g.SpecialHitPresentation] = true,
    [g.GenericDamagePresentation] = true,
    [g.DisplayDamageText] = true,
    [g.PostEnemyKillPresentation] = true,
    [g.BlockedDamageInvulnerablePresentation] = true,
    [g.DoCameraMotion] = true,
    [g.DoWeaponFireSimulationSlow] = true,
    [g.DoRumble] = true,
    [g.CheckAutoSprint] = true,
    [g.CheckDashManeuverEnd] = true,
    [g.CreateZeusBolt] = true,
    [g.RemoveEffectBlockOnDelay] = true,
    [g.RemoveEffectOnDelay] = true,
    [g.HandleBurnTicks] = true,
    [g.HandleBurnStacks] = true,
    [g.ArmorBreakPresentation] = true,
    [g.MoneyShieldBlockPresentation] = true,
    [g.MoneyShieldDeactivatedPresentation] = true,
    [g.MarkObjectiveComplete] = true,
    [g.MarkObjectivesComplete] = true,
    [g.ManaRegen] = true,
    [g.MovingManaRegen] = true,
    [g.IdleManaRegen] = true,
    [g.CastCircleManaRegen] = true,
    [g.ManaRegenPresentation] = true,
    [g.ChaosManaDrainPresentation] = true,
    [g.StopIdleManaRegenerationPresentation] = true,
    [g.CheckInvulnerabilityFrameTrigger] = true,
  }
  g.thread = function(fn, ...)
    if type(fn) ~= "function" or skipThreads[fn] then return end
    return fn(...)
  end

  g.ScreenState.ActiveObjectives = g.ScreenState.ActiveObjectives or {}
  g.HUDScreen = g.DeepCopyTable(g.ScreenData.HUD)
  g.HUDScreen.Components = setmetatable({}, { __index = function(t, k) local c = { Id = 0, Name = k, Data = {} }; rawset(t, k, c); return c end })
  g.CodexInit()
  g.AudioState.ActiveSpeechIds = g.AudioState.ActiveSpeechIds or {}
  g.GameState = {}
  g.GameStateInit()
  g.InitializeMetaUpgradeState()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  g.MapState.RoomRequiredObjects = {}
  g.MapState.RoomKills = {}
  g.SessionMapState.FirstHitRecord = g.SessionMapState.FirstHitRecord or {}
  g.SessionMapState.ProjectileChargeStageReached = g.SessionMapState.ProjectileChargeStageReached or {}
  g.SessionMapState.ChargeStageManaSpend = g.SessionMapState.ChargeStageManaSpend or {}
  g.SessionMapState.FirstBurnRecord = g.SessionMapState.FirstBurnRecord or {}
  g.SessionMapState.RecentDamage = g.SessionMapState.RecentDamage or {}
  g.SessionMapState.PresentationQueue = g.SessionMapState.PresentationQueue or {}
  g.SessionMapState.DestroyRequests = g.SessionMapState.DestroyRequests or {}
  g.SessionMapState.LifeOnKillRecord = g.SessionMapState.LifeOnKillRecord or {}
  g.CurrentRun.Hero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  local h = g.CurrentRun.Hero
  h.ObjectId = 40000
  h.Health, h.MaxHealth = 100, 100
  h.Mana, h.MaxMana = 100, 100
  h.DashManeuverTimeThreshold = 0.25
  for _, k in ipairs({
    "InvulnerableFlags", "UntargetableFlags", "ImmuneToForceFlags", "PhasingFlags",
    "QueuedVoiceLines", "ReserveManaSources", "ReserveHealthSources", "ActiveEffects",
    "IncomingDamageModifiers", "OutgoingDamageModifiers", "OutgoingCritModifiers",
    "OutgoingDoubleDamageModifiers", "OutgoingLifestealModifiers", "ManaRegenSources",
    "ManaDrain", "HeroTraitValuesCache",
  }) do
    h[k] = h[k] or {}
  end
  h.HeroTraitValuesCache.OnDamageEnemyFunction = h.HeroTraitValuesCache.OnDamageEnemyFunction or {}
  h.HeroTraitValuesCache.OnEnemyDeathFunction = h.HeroTraitValuesCache.OnEnemyDeathFunction or {}
  h.HeroTraitValuesCache.AddEnemyOnDeathProjectile = h.HeroTraitValuesCache.AddEnemyOnDeathProjectile or {}
  h.HeroTraitValuesCache.OnWeaponFiredFunctions = h.HeroTraitValuesCache.OnWeaponFiredFunctions or {}
  h.HeroTraitValuesCache.OnWeaponChargeCanceledFunctions = h.HeroTraitValuesCache.OnWeaponChargeCanceledFunctions or {}
  h.HeroTraitValuesCache.SetupFunction = h.HeroTraitValuesCache.SetupFunction or {}
  h.HeroTraitValuesCache.OverrideWeaponFireNames = h.HeroTraitValuesCache.OverrideWeaponFireNames or {}
  h.HeroTraitValuesCache.DamageOnFireWeapons = h.HeroTraitValuesCache.DamageOnFireWeapons or {}
  h.HeroTraitValuesCache.DropOnKill = h.HeroTraitValuesCache.DropOnKill or {}
  h.HeroTraitValuesCache.OnEffectApplyFunction = h.HeroTraitValuesCache.OnEffectApplyFunction or {}
  h.HeroTraitValuesCache.OnSelfDamagedFunction = h.HeroTraitValuesCache.OnSelfDamagedFunction or {}
  h.HeroTraitValuesCache.OnEnemyCrittedFunction = h.HeroTraitValuesCache.OnEnemyCrittedFunction or {}
  h.HeroTraitValuesCache.AddSummonWeaponsToTraits = h.HeroTraitValuesCache.AddSummonWeaponsToTraits or {}
  h.HeroTraitValuesCache.AddWeaponsToTraits = h.HeroTraitValuesCache.AddWeaponsToTraits or {}
  h.FirstTraitWithPropertyCache = h.FirstTraitWithPropertyCache or {}
  h.SpeechParams = h.SpeechParams or {}

  g.ActiveEnemies = {}
  g.RequiredKillEnemies = {}
  g.SurroundEnemiesAttacking = {}
  g.UpdateHeroTraitDictionary()
  return g
end

local g = world()
worldRef = g
local T = Trace.new(g, SeatState)
local hero = g.CurrentRun.Hero
unitsById[40000] = hero

local function fireWeaponTriggers(weaponName, extra)
  local ta = {
    name = weaponName,
    OwnerTable = hero,
    triggeredById = hero.ObjectId,
    ProjectileVolley = 1,
    NumProjectiles = 1,
    Ammo = 1,
  }
  for k, v in pairs(extra or {}) do ta[k] = v end
  for _, fn in ipairs(capturedTriggers.weaponAny) do fn(ta) end
  for _, fn in ipairs(capturedTriggers.weaponByName[weaponName] or {}) do fn(ta) end
end

local function makeEnemy(name, id, maxHealth, armor)
  local raw = g.DeepCopyTable(g.EnemyData[name] or {})
  raw.ObjectId = id
  raw.Name = name
  raw.Health = maxHealth
  raw.MaxHealth = maxHealth
  raw.HealthBuffer = armor
  raw.MaxHealthBuffer = armor
  raw.ActiveEffects = {}
  raw.VulnerabilityEffects = {}
  raw.ActiveEchoes = {}
  raw.QueuedDamageMultipliers = {}
  raw.IncomingDamageModifiers = {}
  raw.OutgoingDamageModifiers = {}
  raw.InvulnerableFlags = {}
  raw.TriggersOnDamageEffects = true
  raw.RequiredKill = true
  raw.ActiveSpawns = nil
  raw.AIThreadName = "AI_" .. id
  raw.AINotifyName = "AINotify_" .. id
  return raw, Trace.unit(T, raw, "Unit." .. name)
end

local function setRoom(roomName, encounterName)
  local room = g.DeepCopyTable(g.RoomData[roomName])
  g.RoomInit(room)
  local enc = g.DeepCopyTable(g.EncounterData[encounterName] or {})
  enc.Name = enc.Name or encounterName
  enc.InProgress = true
  enc.ActiveSpawns = enc.ActiveSpawns or {}
  room.Encounter = enc
  room.ActiveEncounters = { enc }
  room.Kills = room.Kills or {}
  room.ChosenRewardType = room.ChosenRewardType or "MaxHealthDrop"
  g.CurrentRun.CurrentRoom = room
  g.CurrentHubRoom = nil
end

local function equipTrait(traitName)
  -- Install trait onto the hero outside Trace.run using retail AddTraitToHero.
  g.AddTraitToHero({ TraitName = traitName, SkipNewTraitPresentation = true, SkipActivatedTraitUpdate = true })
end

-- Build shared combat units once per segment.
local fx = {}

local function setupCombatRoom()
  setRoom("F_Combat01", "GeneratedF")
  fx.brawlerRaw, fx.brawler = makeEnemy("Mage", 8101, 600, nil)
  fx.armoredRaw, fx.armored = makeEnemy("Guard", 8102, 400, 120)
  fx.hitch2Raw, fx.hitch2 = makeEnemy("Mage", 8103, 500, nil)
  unitsById[8101] = fx.brawler
  unitsById[8102] = fx.armored
  unitsById[8103] = fx.hitch2
  g.ActiveEnemies = { [8101] = fx.brawler, [8102] = fx.armored, [8103] = fx.hitch2 }
  g.RequiredKillEnemies = { [8101] = fx.brawler, [8102] = fx.armored, [8103] = fx.hitch2 }
  g.CurrentRun.CurrentRoom.Encounter.ActiveSpawns = { [8101] = true, [8102] = true, [8103] = true }
end

local function setupBossRoom()
  setRoom("F_Boss01", "BossHecate01")
  fx.hecateRaw, fx.hecate = makeEnemy("Hecate", 8201, 6050, nil)
  fx.hecateRaw.AIEndHealthThreshold = 0.66
  fx.hecateRaw.Phases = 1
  fx.hecateRaw.CurrentPhase = 1
  fx.hecateRaw.SkipTransitionInvulnerability = false
  unitsById[8201] = fx.hecate
  g.ActiveEnemies = { [8201] = fx.hecate }
  g.RequiredKillEnemies = { [8201] = fx.hecate }
  g.CurrentRun.CurrentRoom.Encounter.ActiveSpawns = { [8201] = true }
end

setupCombatRoom()

-- 24 combat interactions covering movement/dash, weapon firing, hit/damage,
-- status effects & Origination, AI target selection, kill/drop, boss phases.
local cases = {
  -- 1. Movement / Dash
  { expect = 2, info = { name = "Combat.MoveDash", label = "移动/冲刺", area = "combat", group = "move", map = "F_Combat01",
      where = "WeaponLogic.lua:295 OnWeaponFired(WeaponBlink) → :265 DashManeuver",
      desc = "按原版冲刺触发器（WeaponBlink）执行冲刺切换（DashManeuver），并按 OnWeaponFired 记录本夜/终身 WeaponsFiredRecord。" },
    why = "Hero 冲刺状态属本席个人，但原版 OnWeaponFired 累加 GameState/CurrentRun.WeaponsFiredRecord（世界 sum），无 exclusive 写，故 2 类",
    serial = "冲刺只改本席英雄自身的武器切换与冲刺标记（Hero 分区），他席互不干涉；物理位置在客户端本地预测、权威按 seq 对账（own_seat.lua），任意交错等价于串行",
    fn = function() fireWeaponTriggers("WeaponBlink") end },

  -- 2. Weapon Fires (Attack / Special / Cast)
  { expect = 2, info = { name = "Combat.FireAttack", label = "普攻出招", area = "combat", group = "fire", map = "F_Combat01",
      where = "CombatLogic.lua:3142 OnWeaponFired(WeaponStaffSwing)",
      desc = "发射主武器普攻（WeaponStaffSwing）：触发出招钩子并累加本夜/终身 WeaponsFiredRecord。" },
    why = "写 GameState.WeaponsFiredRecord 与 CurrentRun.WeaponsFiredRecord（世界 sum），无 exclusive 写，故 2 类",
    serial = "出招统计 WeaponsFiredRecord 是 (x or 0)+1 的单调累加（sum），满足交换律与结合律；英雄自身动作/弹体只影响本席本地预测与权威复算，任意交错等价于按权威提交顺序串行",
    fn = function() fireWeaponTriggers("WeaponStaffSwing", { ProjectileName = "ProjectileStaffSwing1" }) end },

  { expect = 2, info = { name = "Combat.FireSpecial", label = "特攻耗蓝出招", area = "combat", group = "fire", map = "F_Combat01",
      where = "CombatLogic.lua:3142 OnWeaponFired(WeaponStaffBall) → ManaLogic.lua ManaDelta",
      desc = "发射蓄力特攻（WeaponStaffBall，ManaCost=10）：扣除本席 Mana 并累加 WeaponsFiredRecord。" },
    why = "扣除 Hero.Mana 属本席个人，WeaponsFiredRecord 属世界 sum，无 exclusive 写，故 2 类",
    serial = "法力扣除（Hero.Mana）只影响施法者本席；WeaponsFiredRecord 按 sum 归约与顺序无关，等价于串行",
    setup = function()
      g.WeaponData.WeaponStaffBall.ManaCost = g.WeaponData.WeaponStaffBall.ManaCost or 10
    end,
    fn = function() fireWeaponTriggers("WeaponStaffBall", { ProjectileName = "ProjectileStaffBall" }) end },

  { expect = 2, info = { name = "Combat.FireCast", label = "法阵出招与落阵", area = "combat", group = "fire", map = "F_Combat01",
      where = "CombatLogic.lua:3287 OnWeaponFired(WeaponCastArm) + :3299 OnProjectileArm(ProjectileCast)",
      desc = "释放并引爆法阵（WeaponCastArm + ProjectileCast）：写入 WeaponsFiredRecord 并触发法阵装填回调。" },
    why = "写 WeaponsFiredRecord（世界 sum），Hero 冷却/法力为个人，无 exclusive 写，故 2 类",
    serial = "法阵次数累加（WeaponsFiredRecord）满足 sum 可交换；法阵投射物自身物理归权威同步房间，等价于串行",
    fn = function()
      fireWeaponTriggers("WeaponCastArm", { ProjectileName = "ProjectileCast" })
      for _, fn in ipairs(capturedTriggers.projArmByName["ProjectileCast"] or {}) do
        fn({ name = "ProjectileCast", OwnerTable = hero, triggeredById = hero.ObjectId })
      end
    end },

  -- 3. AI Target Selection
  { expect = 1, info = { name = "Combat.EnemyGetTarget", label = "AI 选目标", area = "combat", group = "ai", map = "F_Combat01",
      where = "EnemyAILogic.lua:5372 GetTargetId（P5 接管：src/hack/aggro.lua）",
      desc = "敌人 AI 决策下一目标（GetTargetId）：读取各席英雄 UntargetableFlags、Invisible 与房间 InvisTargetId，返回目标 ObjectId。" },
    why = "只读 Hero.ObjectId/UntargetableFlags 及房间表（读集不进分类），写集为空，故 1 类（P5 在权威调度器按 80/20 决定）",
    serial = "纯决策读，无写集；在当前权威同步房间中由权威按 80/20 最近攻击者规则（src/hack/aggro.lua）串行选中某席并在 AI 协程上下文执行",
    fn = function()
      g.GetTargetId(fx.brawler, { TargetPlayer = false })
    end },

  -- 4. Base Hit & Damage
  { expect = 3, info = { name = "Combat.DamageEnemy.Base", label = "命中与基础伤害", area = "combat", group = "damage", map = "F_Combat01",
      where = "CombatLogic.lua:1138 Damage → :500 CalculateDamageMultipliers → :1470 DamageEnemy",
      desc = "席 1 普攻命中普通敌人（Mage）：计算伤害倍率、扣减敌人 Health、累加 DamageDealtByHeroRecord。" },
    why = "DamageDealtByHeroRecord 是世界 sum；但读/写共享敌人 Unit.Mage.Health 及读 ActiveEffects/VulnerabilityEffects（世界 exclusive，图内可达），故 3 类",
    serial = "基础伤害本身可分解为对 Health 的减法（sum），但必须与敌人当前生命阈值/状态效果/死亡判定串行化；在权威提交位置上形成全序（或按可交换增量归约 + 阈值/屏障校验）",
    fn = function()
      g.Damage(fx.brawler, {
        AttackerId = hero.ObjectId,
        AttackerTable = hero,
        SourceWeapon = "WeaponStaffSwing",
        SourceProjectile = "ProjectileStaffSwing1",
        DamageAmount = 40,
      })
    end },

  { expect = 3, info = { name = "Combat.DamageEnemy.Armored", label = "破甲命中", area = "combat", group = "damage", map = "F_Combat01",
      where = "CombatLogic.lua:1637 ProcessHealthBuffer → :1705 DoEnemyHealthBufferDeplete",
      desc = "命中带护甲（HealthBuffer=120）的敌人（Guard）并击破护甲：清零 HealthBuffer、触发 ArmorBreakStun 眩晕效果。" },
    why = "修改共享敌人 HealthBuffer（非负截断 + 破甲状态跳变）并写入 ActiveEffects.ArmorBreakStun（exclusive），故 3 类",
    serial = "护甲归零瞬间截断溢出伤害并触发 ArmorBreakStun，具有单调阈值语义（不可交换）；由权威串行结算破甲时刻的伤害，等价于按先到达者破甲的串行顺序",
    fn = function()
      g.Damage(fx.armored, {
        AttackerId = hero.ObjectId,
        AttackerTable = hero,
        SourceWeapon = "WeaponStaffSwing",
        SourceProjectile = "ProjectileStaffSwing1",
        DamageAmount = 150,
      })
    end },

  { expect = 3, info = { name = "Combat.DamageHero", label = "英雄受击扣血", area = "combat", group = "damage", map = "F_Combat01",
      where = "CombatLogic.lua:1138 Damage(hero) → :1730 DamageHero",
      desc = "敌人命中某席英雄：扣减该席 Hero.Health、使房间检查点失效，并累加受击与敌人伤害记录。" },
    why = "Hero.Health 属受击席个人，DamageDealtByEnemiesRecord/DamageTakenFromRecord 属 sum；但原版触发 CurrentRun.CurrentRoom.CheckpointInvalidated 与 TotalDamageTaken（世界 exclusive），故 3 类（若剔除房内共享检查点写并改为 per-seat sum 可降为 2 类）",
    serial = "受击席 Hero.Health 只由该席受击修改；伤害统计按 sum 归约与顺序无关；当生命归零倒地（down.lua）时转入全队存活判定屏障",
    fn = function()
      g.Damage(hero, {
        AttackerId = fx.brawler.ObjectId,
        AttackerTable = fx.brawler,
        AttackerName = "Mage",
        SourceWeapon = "MageRanged",
        DamageAmount = 12,
      })
    end },

  -- 5. Status Effects & Stacks (Burn, BurnTick, Blitz, Weak, Freeze, Hitch, Origination)
  { expect = 3, info = { name = "Combat.ApplyBurn", label = "施加灼烧（赫斯提亚）", area = "combat", group = "effect", map = "F_Combat01",
      where = "PowersLogic.lua:2443 ApplyBurn → CombatLogic.lua:4316 EffectApply → EffectLogic.lua:1008 BurnEffectApply",
      desc = "席 1 命中施加灼烧（BurnEffect）：累加敌人 ActiveEffects.BurnEffect 叠层，并写入 VulnerabilityEffects.Burn 诅咒分类。" },
    why = "写入共享敌人 Unit.Mage.ActiveEffects.BurnEffect 与 VulnerabilityEffects.Burn（世界 exclusive，图内可达），构成后续跨席读取的 mem_fence 写端，故 3 类",
    serial = "灼烧叠层与诅咒分类写下后即成为共享敌人状态（mem_fence）：权威按提交顺序写入并随状态快照发布，后续跨席命中必须可见此写或校验读版本",
    fn = function()
      g.ApplyBurn(fx.brawler, { EffectName = "BurnEffect", NumStacks = 30 }, { AttackerId = hero.ObjectId })
    end },

  { expect = 3, info = { name = "Combat.BurnTick", label = "灼烧跳伤与消层", area = "combat", group = "effect", map = "F_Combat01",
      where = "EffectLogic.lua:1050 HandleBurnTicks → CombatLogic.lua:1138 Damage(BurnEffect)",
      desc = "灼烧定时跳伤：读取敌人 ActiveEffects.BurnEffect 叠层、扣减叠层并结算 BurnEffect 伤害，层数归零后清除效果。" },
    why = "读并改写敌人 ActiveEffects.BurnEffect、Health 及 VulnerabilityEffects（exclusive），受他席后续补烧/清除影响，故 3 类",
    serial = "灼烧跳伤依赖当前剩余叠层与在场标记，在权威定时任务里按顺序扣减叠层与生命，与施烧写入按版本偏序排列",
    setup = function()
      fx.brawlerRaw.ActiveEffects.BurnEffect = 16
      fx.brawlerRaw.VulnerabilityEffects.Burn = true
    end,
    fn = function()
      g.HandleBurnTicks({ Victim = fx.brawler, EffectName = "BurnEffect" })
    end },

  { expect = 3, info = { name = "Combat.ApplyBlitz", label = "施加霹雳（宙斯）", area = "combat", group = "effect", map = "F_Combat01",
      where = "CombatLogic.lua:4316 EffectApply(DamageEchoEffect) → EffectLogic.lua:81 DamageEchoApply",
      desc = "席 1 命中施加宙斯霹雳（DamageEchoEffect）：在敌人身上创建 ActiveEchoes 累计阈值结构并标记诅咒。" },
    why = "写入敌人 ActiveEffects.DamageEchoEffect、ActiveEchoes.DamageEchoEffect 与 VulnerabilityEffects.Amplify（exclusive），故 3 类",
    serial = "霹雳阈值状态（ActiveEchoes）会被任意席的后续伤害累加并触发引爆（mem_fence），必须由权威维护唯一版本线，按提交顺序串行",
    fn = function()
      local dp = g.EffectData.DamageEchoEffect.EffectData
      g.ApplyEffect({ DestinationId = fx.brawler.ObjectId, Id = hero.ObjectId, EffectName = "DamageEchoEffect",
        DataProperties = { Duration = dp.Duration, Modifier = 120, IsVulnerabilityEffect = true } })
    end },

  { expect = 3, info = { name = "Combat.TriggerBlitz", label = "跨席触发霹雳引爆", area = "combat", group = "effect", map = "F_Combat01",
      where = "EffectLogic.lua:107 DamageEchoProcess → :190 DamageEchoTrigger",
      desc = "席 2 攻击带霹雳的敌人：DamageEchoProcess 读取并累加 ActiveEchoes.Amount 越过 120 阈值，引爆霹雳并清除 DamageEchoEffect。" },
    why = "读/写敌人 ActiveEchoes、ActiveEffectsAtDamageStart、QueuedDamageMultipliers 与清除 ActiveEffects（exclusive），跨席读到席 1 施加的霹雳即 mem_fence，故 3 类",
    serial = "越过霹雳阈值并引爆是一次性状态转移（不可重复引爆）：本地若未见他席已打出的累计或清除会产生偏差，权威按到达顺序排定唯一引爆者，等价于串行",
    setup = function()
      -- Ensure Burn + Blitz remain active for Origination / Blitz trigger sequence.
      if not fx.brawlerRaw.ActiveEffects.BurnEffect then
        fx.brawlerRaw.ActiveEffects.BurnEffect = 20
        fx.brawlerRaw.VulnerabilityEffects.Burn = true
      end
      if not fx.brawlerRaw.ActiveEffects.DamageEchoEffect then
        local dp = g.EffectData.DamageEchoEffect.EffectData
        g.ApplyEffect({ DestinationId = fx.brawler.ObjectId, Id = hero.ObjectId, EffectName = "DamageEchoEffect",
          DataProperties = { Duration = dp.Duration, Modifier = 120, IsVulnerabilityEffect = true } })
      end
    end,
    fn = function()
      g.Damage(fx.brawler, {
        AttackerId = hero.ObjectId,
        AttackerTable = hero,
        SourceWeapon = "WeaponStaffSwing",
        SourceProjectile = "ProjectileStaffSwing1",
        DamageAmount = 140,
      })
    end },

  { expect = 3, info = { name = "Combat.ApplyWeak", label = "施加虚弱（阿佛洛狄忒）", area = "combat", group = "effect", map = "F_Combat01",
      where = "CombatLogic.lua:4316 EffectApply(WeakEffect)",
      desc = "席 1 施加虚弱（WeakEffect）：写入敌人 ActiveEffects.WeakEffect、OutgoingDamageModifiers 减伤与 VulnerabilityEffects.Weak。" },
    why = "修改共享敌人 ActiveEffects、OutgoingDamageModifiers 与 VulnerabilityEffects（exclusive），影响敌人输出及他席双神触发，故 3 类",
    serial = "虚弱同时修改敌人输出倍率与诅咒集合（mem_fence），由权威按提交顺序落地，后续受击/双神结算读到其之后版本",
    fn = function()
      local dp = g.EffectData.WeakEffect.EffectData
      g.ApplyEffect({ DestinationId = fx.brawler.ObjectId, Id = hero.ObjectId, EffectName = "WeakEffect",
        DataProperties = { Type = dp.Type, Duration = dp.Duration, Modifier = dp.Modifier, IsVulnerabilityEffect = true } })
    end },

  { expect = 3, info = { name = "Combat.ApplyFreeze", label = "施加冰冻/根须（得墨忒耳）", area = "combat", group = "effect", map = "F_Combat01",
      where = "CombatLogic.lua:4316 EffectApply(ChillEffect)",
      desc = "施加得墨忒耳冰冻（ChillEffect）：写入敌人 ActiveEffects.ChillEffect 与共享诅咒类别 VulnerabilityEffects.Root。" },
    why = "修改共享敌人 ActiveEffects 与 VulnerabilityEffects（exclusive），影响全队目标行动速度与双神触发，故 3 类",
    serial = "冰冻状态对所有席均可见且影响敌人行为/诅咒计数（mem_fence），权威提交排序保证全员看到一致的冰冻/解冻状态",
    fn = function()
      local dp = g.EffectData.ChillEffect.EffectData
      g.ApplyEffect({ DestinationId = fx.brawler.ObjectId, Id = hero.ObjectId, EffectName = "ChillEffect",
        DataProperties = { Duration = dp.Duration, IsVulnerabilityEffect = true } })
    end },

  { expect = 3, info = { name = "Combat.ApplyHitch", label = "施加牵连（赫拉）", area = "combat", group = "effect", map = "F_Combat01",
      where = "CombatLogic.lua:4316 EffectApply(DamageShareEffect) → EffectLogic.lua:674 DamageShareApply",
      desc = "给多名敌人施加赫拉牵连（DamageShareEffect）：写入 ActiveEffects.DamageShareEffect 与 VulnerabilityEffects.DamageShare。" },
    why = "写入共享敌人 ActiveEffects 与 VulnerabilityEffects（exclusive），他席打击任一牵连敌人都将触发跨目标传导，故 3 类",
    serial = "牵连状态在敌人间建立共享伤害图边（mem_fence），由权威排序保证他席打击时依据已提交的牵连集合广播伤害",
    fn = function()
      fx.brawlerRaw.DamageShareAmount = 0.3
      fx.hitch2Raw.DamageShareAmount = 0.3
      g.ApplyEffect({ DestinationId = fx.brawler.ObjectId, Id = hero.ObjectId, EffectName = "DamageShareEffect",
        DataProperties = { Duration = 8, IsVulnerabilityEffect = true } })
      g.ApplyEffect({ DestinationId = fx.hitch2.ObjectId, Id = hero.ObjectId, EffectName = "DamageShareEffect",
        DataProperties = { Duration = 8, IsVulnerabilityEffect = true } })
    end },

  { expect = 3, info = { name = "Combat.ProcessHitchShare", label = "牵连跨目标传导伤害", area = "combat", group = "effect", map = "F_Combat01",
      where = "EffectLogic.lua:217 ProcessDamageShare → CombatLogic.lua:1138 Damage",
      desc = "席 2 命中带牵连状态的 Mage：ProcessDamageShare 读取两只敌人的 ActiveEffects.DamageShareEffect 并向 Mage#2 传导 30% 纯伤害。" },
    why = "读取多只敌人的 ActiveEffects/DamageShareAmount 并写入另一只敌人的 Health（exclusive），跨席读取牵连状态即为 mem_fence，故 3 类",
    serial = "牵连传导依赖被打击时刻所有存活敌人的 DamageShareEffect 集合（不可交换于施加/清除），由权威串行结算传导伤害",
    fn = function()
      g.ProcessDamageShare(fx.brawler, { DamageAmount = 100, SourceProjectile = "ProjectileStaffSwing1" })
    end },

  { expect = 3, info = { name = "Combat.DamageWithOrigination", label = "双神触发增伤结算（Origination）", area = "combat", group = "effect", map = "F_Combat01",
      where = "CombatLogic.lua:703 CalculateDamageMultipliers(MinRequiredVulnerabilityEffects)",
      desc = "席 2 装备源起（EffectVulnerabilityMetaUpgrade）攻击已挂≥2种诅咒的 Mage：读取敌人 VulnerabilityEffects（>=2）获得 +50% 乘法增伤。" },
    why = "读取他席叠加的敌人 VulnerabilityEffects 与 ActiveEffects（mem_fence）并扣减 Health（exclusive），故 3 类",
    serial = "源起增伤是典型跨席条件读（席 1 挂诅咒 A，席 2 挂诅咒 B 或直接读 >=2 阈值）：本地若未收到他席挂上的诅咒状态会出现 1.0x vs 1.5x 预测偏差；权威按实际提交顺序（读到则 1.5x，未到则 1.0x）等价于串行",
    setup = function()
      equipTrait("EffectVulnerabilityMetaUpgrade")
      fx.brawlerRaw.ActiveEffects.BurnEffect = 20
      fx.brawlerRaw.ActiveEffects.WeakEffect = 1
      fx.brawlerRaw.VulnerabilityEffects.Burn = true
      fx.brawlerRaw.VulnerabilityEffects.Weak = true
    end,
    fn = function()
      g.Damage(fx.brawler, {
        AttackerId = hero.ObjectId,
        AttackerTable = hero,
        SourceWeapon = "WeaponStaffSwing",
        SourceProjectile = "ProjectileStaffSwing1",
        DamageAmount = 50,
      })
    end },

  -- 6. Kill & Drops
  { expect = 3, info = { name = "Combat.KillEnemy", label = "击杀与清场判定", area = "combat", group = "kill", map = "F_Combat01",
      where = "CombatLogic.lua:3831 Kill → :2845 KillEnemy → :3775 CheckAllRequiredKillEnemiesDead",
      desc = "最后一击击杀敌人（Mage）：置 IsDead=true、清除全部 ActiveEffects、累加击杀记录、从 RequiredKillEnemies 移除并检查清场。" },
    why = "EnemyKills/WeaponKills/TotalRequiredEnemyKills 是 sum；但写 IsDead、清除 ActiveEffects、修改 CurrentRoom.Kills/RequiredKillEnemies（世界 exclusive）属不可逆一次性状态转移，故 3 类",
    serial = "击杀是一次性不可逆转移（victim.IsDead 保护防止二次击杀/重复触发掉落），在权威端串行化后仅首名击杀者触发击杀效果与清场判定",
    fn = function()
      g.Kill(fx.brawler, {
        AttackerId = hero.ObjectId,
        AttackerTable = hero,
        SourceWeapon = "WeaponStaffSwing",
      })
    end },

  { expect = 3, info = { name = "Combat.SpawnRoomReward", label = "战斗房结束生成奖励", area = "combat", group = "drop", map = "F_Combat01",
      where = "RewardLogic.lua:303 SpawnRoomReward",
      desc = "全员清场后在房间结束同步点生成本房奖励（MaxHealthDrop）：写入 MapState.RoomRequiredObjects 与奖励实体数据。" },
    why = "读取 CurrentRun.CurrentRoom（世界 exclusive）并生成全队份额的房间奖励物件，属房末同步点，故 3 类",
    serial = "房间清场后仅在房末同步点（RoomEnd.F_Combat01）由权威执行一次，D062/shares 模型为每席生成独立份额，天然按同步点串行",
    setup = function()
      g.CurrentRun.CurrentRoom.ChosenRewardType = "MaxHealthDrop"
    end,
    fn = function()
      g.SpawnRoomReward(nil, { NotRequiredPickup = false })
    end },

  { expect = 3, info = { name = "Combat.ClaimDrop", label = "拾取战斗掉落/奖励", area = "combat", group = "drop", map = "F_Combat01",
      where = "InteractLogic.lua:979 UseConsumableItem（每席份额：src/hack/seat_use.lua）",
      desc = "每席在各自上下文拾取属于自己份额的战斗掉落（MetaCurrencyDrop）：进本席钱包、累加 ConsumableRecord 并写 LastReward。" },
    why = "钱包 Resources/LifetimeResourcesGained 属个人、ConsumableRecord 属 sum；但原版 UseConsumableItem 还会写 CurrentRun.LastReward 与 CurrentRun.CurrentRoom.Encounter（世界 exclusive），故 3 类（H2T 通过每席份额代理收口；perseat 可归约）",
    serial = "D058-3/D062 每席独立份额，钱包只写本席个人分区，ConsumableRecord 按 sum 归约与顺序无关，等价于串行",
    setup = function()
      g.ActiveEnemies = {}
    end,
    fn = function()
      local it = g.DeepCopyTable(g.ConsumableData.MetaCurrencyDrop)
      it.ObjectId = 50201
      it.Name = "MetaCurrencyDrop"
      it.ResourceCosts = nil
      g.UseConsumableItem(it, {}, hero)
    end },

  -- 7. Boss Room (F_Boss01): Combo Breaker, Threshold, Stage Transition, Boss Kill
  { expect = 3, info = { name = "Combat.BossComboBreaker", label = "守卫连击破除阈值", area = "combat", group = "boss", map = "F_Boss01",
      where = "EventLogic.lua:866 CheckComboBreakerDamageInWindow",
      desc = "赫卡忒受伤窗口累计伤害触发连击破除（R14）：读取 ActiveEffects 要求与最近伤害，达到阈值后写入 ComboBreakersUsed 与 ForcedWeaponInterrupt。" },
    why = "读共享敌人 ActiveEffects 并写 ComboBreakersUsed / ForcedWeaponInterrupt（世界 exclusive，图内可达），多席伤害共同累加触发，故 3 类",
    serial = "连击破除窗口累计多席伤害，跨越阈值的那一下触发反击打断；在权威按提交顺序计算窗口总和并单次触发，等价于串行（combat-risk R14）",
    setup = function()
      setupBossRoom()
      fx.hecateRaw.ActiveEffects.HecateDarkSide = nil
      fx.hecateRaw.DamageInWindow = { { Time = g._worldTime - 0.1, Amount = 500 } }
    end,
    fn = function()
      g.CheckComboBreakerDamageInWindow(fx.hecate, {
        Threshold = 300,
        Window = 1.5,
        MaxComboBreakers = 3,
        ComboBreakerCooldown = 5.0,
        ForcedWeaponInterrupt = "HecateTeleport",
      }, { DamageAmount = 120 })
    end },

  { expect = 3, info = { name = "Combat.BossThreshold", label = "守卫血线阈值截断", area = "combat", group = "boss", map = "F_Boss01",
      where = "CombatLogic.lua:1505 DamageEnemy(AIEndHealthThreshold) → :5098 AIHealthThresholdReached",
      desc = "伤害跨越赫卡忒阶段血线（66% MaxHealth）：DamageEnemy 截断溢出伤害并调用 AIHealthThresholdReached，置 ReachedAIStageEnd 与 InvulnerableFlags。" },
    why = "读/写守卫 Health、ReachedAIStageEnd 与 InvulnerableFlags（世界 exclusive），多席同时输出时谁先跨线会截断后续伤害，故 3 类",
    serial = "阶段血线是单调不可交换阈值屏障：第一笔越线的伤害被截断并置无敌，后续所有席的伤害在权威串行于其后被无敌拦截，等价于按提交顺序串行",
    setup = function()
      fx.hecateRaw.Health = 4100
      fx.hecateRaw.MaxHealth = 6050
      fx.hecateRaw.AIEndHealthThreshold = 0.66
      fx.hecateRaw.ReachedAIStageEnd = nil
      fx.hecateRaw.InvulnerableFlags = {}
    end,
    fn = function()
      g.Damage(fx.hecate, {
        AttackerId = hero.ObjectId,
        AttackerTable = hero,
        SourceWeapon = "WeaponStaffSwing",
        SourceProjectile = "ProjectileStaffSwing1",
        DamageAmount = 400,
      })
    end },

  { expect = 3, info = { name = "Combat.BossStageTransition", label = "守卫换阶段状态切换", area = "combat", group = "boss", map = "F_Boss01",
      where = "EnemyAILogic.lua:6299 HecateStageTransition1",
      desc = "赫卡忒进入下一 AI 阶段：清除 HecateDarkSide 效果、重设武器池 MidPhaseWeapon（世界状态）并传送。" },
    why = "清除并改写守卫 ActiveEffects、MidPhaseWeapon 与 WeaponOptions（世界 exclusive），属阶段同步屏障，故 3 类",
    serial = "守卫换阶段在 AI 协程中由权威统一推进并配合 M5 全员无敌/封锁扇出，阶段前后所有攻击行为按阶段屏障有序排列",
    setup = function()
      fx.hecateRaw.ActiveEffects.HecateDarkSide = 1
      fx.hecateRaw.RestoreWeaponOptions = { "HecateMelee1" }
      fx.hecateRaw.WeaponOptions = {}
      g.RoomData.F_Boss01.HecateStageTransitionPoint = 510277
    end,
    fn = function()
      g.HecateStageTransition1(fx.hecate, g.CurrentRun, { MidPhaseWeapons = { "HecateMeteorShower" } })
    end },

  { expect = 3, info = { name = "Combat.BossKill", label = "守卫击杀与落幕", area = "combat", group = "kill", map = "F_Boss01",
      where = "CombatLogic.lua:3831 Kill(Hecate) → :2845 KillEnemy",
      desc = "击杀赫卡忒：置 IsDead、清效果、累加 EnemyKills/WeaponKills、记录 CurrentRoom.Kills 并通知遭遇完成。" },
    why = "写守卫 IsDead、ActiveEffects 与 CurrentRoom.Kills（世界 exclusive），触发 M5 全员击杀演出与房末奖励同步点，故 3 类",
    serial = "守卫击杀在权威上只发生一次（IsDead 保护），击杀瞬间触发 M5 全员无敌/清场同步点（RoomEnd.F_Boss01），与奖励发放严格串行",
    setup = function()
      fx.hecateRaw.Health = 0
      fx.hecateRaw.InvulnerableFlags = {}
      fx.hecateRaw.OnDeathFunctionName = nil
    end,
    fn = function()
      g.Kill(fx.hecate, {
        AttackerId = hero.ObjectId,
        AttackerTable = hero,
        SourceWeapon = "WeaponStaffSwing",
      })
    end },
}

Trace.install(T)
hero = g.CurrentRun.Hero
unitsById[40000] = hero
local failures = 0
for _, case in ipairs(cases) do
  if case.setup then case.setup() end
  io.stderr:write("TRACE " .. case.info.name .. "\n")
  local _, ok, err = Trace.run(T, case.info, case.fn)
  if not ok then failures = failures + 1; print("ERROR " .. case.info.name .. ": " .. tostring(err)) end
end
Trace.uninstall(T)

local doc = Trace.document(T, "combatgraph tools/research/combat_trace.lua (retail Content/Scripts, stock world)", {
  segments = {
    { name = "F_Combat01", label = "普通战斗房", desc = "战斗同步场景（D072）：移动/冲刺、武器出招、命中伤害、状态效果/Origination、AI 选目标、击杀与房末掉落" },
    { name = "F_Boss01", label = "赫卡忒守卫房", desc = "守卫战斗段（D072）：连击破除、血线阈值截断、阶段切换与守卫击杀" },
  },
  barriers = {
    { name = "RoomEnd.F_Combat01", label = "战斗房清场同步点", desc = "全员清场后权威生成房末奖励并按每席份额发放，归约后进入下一房（D067/D072）",
      where = "RoomLogic.lua:CheckRoomExitsReady / RewardLogic.lua:SpawnRoomReward",
      actions = { "Combat.KillEnemy", "Combat.SpawnRoomReward", "Combat.ClaimDrop" }, segments = { "F_Combat01", "F_Boss01" } },
    { name = "BossStage.F_Boss01", label = "守卫换阶段屏障", desc = "守卫血线阈值截断后由权威执行阶段切换并向全员扇出状态（D081/M5）",
      where = "EnemyAILogic.lua:5601 StagedAI / CombatLogic.lua:5098 AIHealthThresholdReached",
      actions = { "Combat.BossThreshold", "Combat.BossStageTransition", "Combat.BossKill" }, segments = { "F_Boss01" } },
  },
})

-- Canonicalize read/write item order and inject serial/why/mem_fence annotations.
local function byName(a, b) if a.table ~= b.table then return a.table < b.table end return a.key < b.key end
for i, a in ipairs(doc.actions) do
  local case = cases[i]
  a.desc = a.desc .. "。" .. COMMON_STUBS
  a.group = case.info.group
  a.serial, a.why = case.serial, case.why
  table.sort(a.reads, byName)
  table.sort(a.writes, byName)
end

-- Extract cross-seat mem_fence edges on shared Unit.* (non-Hero) effect/combat keys.
-- Supports both exact (table, key) match and whole-table '*' reads (e.g. pairs(ActiveEffects)).
local function isSharedUnitItem(it)
  if it.kind ~= "effect" or it.table:match("^Hero%.") or it.table == "Hero" then return false end
  if not it.table:match("^Unit%.") then return false end
  -- Exclude HP delta target, timestamp, and per-hit scratch snapshot; keep buff/status/stack/threshold fences.
  if it.table:match("%.Health$") or it.table:match("%.TimeOfLastPlayerDamage$") or it.table:match("%.ActiveEffectsAtDamageStart$") then
    return false
  end
  return true
end

local byActionName = {}
for _, a in ipairs(doc.actions) do byActionName[a.name] = a end

local fences, fenceSeen = {}, {}
local writerKeys, readerKeys = {}, {}
local function markFenceKey(map, aname, key)
  map[aname] = map[aname] or {}
  map[aname][key] = true
end

for i = 1, #doc.actions do
  local wa = doc.actions[i]
  for _, w in ipairs(wa.writes) do
    if isSharedUnitItem(w) then
      for j = i + 1, #doc.actions do
        local rb = doc.actions[j]
        if wa.segment == rb.segment then
          for _, r in ipairs(rb.reads) do
            if isSharedUnitItem(r) and r.table == w.table and (r.key == w.key or r.key == "*" or w.key == "*") then
              local kname = (w.key ~= "*" and w.key) or r.key
              local fid = wa.name .. ">" .. rb.name .. ">" .. w.table .. "." .. kname
              if not fenceSeen[fid] then
                fenceSeen[fid] = true
                fences[#fences + 1] = {
                  from = wa.name,
                  to = rb.name,
                  table = w.table,
                  key = kname,
                  mem_fence = true,
                  note = ("跨席内存屏障（mem_fence，D071 补充）：%s 写入共享战斗状态 %s.%s，后续 %s 读取该状态并影响伤害/阈值/目标判定。"):format(
                    wa.label, w.table, kname, rb.label),
                }
                markFenceKey(writerKeys, wa.name, w.table .. "." .. kname)
                markFenceKey(readerKeys, rb.name, w.table .. "." .. kname)
              end
            end
          end
        end
      end
    end
  end
end

table.sort(fences, function(a, b)
  if a.from ~= b.from then return a.from < b.from end
  if a.to ~= b.to then return a.to < b.to end
  return byName(a, b)
end)
doc.fences = fences

for _, a in ipairs(doc.actions) do
  local wset = writerKeys[a.name] or {}
  local rset = readerKeys[a.name] or {}
  local isW, isR = next(wset) ~= nil, next(rset) ~= nil
  local role = (isW and isR) and "writer+reader" or (isW and "writer" or (isR and "reader" or "none"))
  local keys, seenK = {}, {}
  for k in pairs(wset) do if not seenK[k] then seenK[k] = true; keys[#keys + 1] = k end end
  for k in pairs(rset) do if not seenK[k] then seenK[k] = true; keys[#keys + 1] = k end end
  table.sort(keys)
  a.mem_fence = (role ~= "none")
  a.mem_fence_role = role
  a.mem_fence_keys = keys
end

for i, a in ipairs(doc.actions) do
  local case = cases[i]
  local w = {}
  for _, x in ipairs(a.writes) do
    w[#w + 1] = x.table .. "." .. x.key .. "(" .. tostring(x.part) .. (x.merge and ("/" .. x.merge) or "") .. ")"
  end
  print(("%-28s class=%d mem_fence=%s(%s) writes=%s"):format(
    a.name, a.class, tostring(a.mem_fence), a.mem_fence_role, table.concat(w, " ")))
  if check then
    if case.expect and a.class ~= case.expect then
      failures = failures + 1
      print("  expected class " .. case.expect .. ", got " .. a.class)
    end
    if type(a.serial) ~= "string" or a.serial == "" then
      failures = failures + 1
      print("  no serial reason")
    end
  end
end
print(("actions=%d fences=%d"):format(#doc.actions, #doc.fences))
if check and #doc.fences < 5 then
  failures = failures + 1
  print("expected >= 5 combat mem_fence edges")
end

local text = Trace.encodeJson(doc)
if check then
  local f = io.open(out, "rb")
  local disk = f and f:read("*a") or ""
  if f then f:close() end
  if disk:gsub("\r", "") ~= text then
    failures = failures + 1
    print("CHECK " .. out .. " differs; rerun without --check")
  else
    print("CHECK " .. out .. " up to date")
  end
else
  local f = assert(io.open(out, "wb"))
  f:write(text)
  f:close()
  print("wrote " .. out)
end
os.exit(failures == 0 and 0 or 1)
