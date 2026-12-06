-- src/gameplay/d137_closure.lua
-- D137 v0.2.0 Missing Semantic DOF Models & Deterministic Closure Rules (§1.1, §5.1-§5.3, §10).
-- Pure Lua (zero Leaf-1 peripheral calls, zero engine globals required).
--
-- Implements:
--   1. H-18 DamageWindow: threshold-reset accumulator `currentAccum` + `pendingDeducts`
--      (clamped at 0 on expiry) + `frameInvulnTimerId` handle uniquely owned by XH-03 (Astra F-01/R3-13).
--   2. E-01 EncounterRoster: `encounterOwner` ("main"|"challenge"|"none") + `requiredKill: bool`
--      with derived `ActiveEnemies`, `encounter.ActiveSpawns`, and `RequiredKill` filtering (Astra R3-04).
--   3. E-11 DamageModifiers (`ModSpec`): ordered templated union `{templateId?, name?, capturedParams,
--      conditionRef, temporary?}` supporting anonymous order-sensitive modifiers, Moon Beam Omega
--      `ex_only`, summon first-hit non-hero `+500` reusing `M-12.summonFirstHitUsed`, and neutral
--      trap `0x` strictly distinct from `non_player_only` (Astra R5-04/R4-04, Opus R2-05).
--   4. H-06 ArmorState: `sourcesByKey` full-source map + `tempSourceFlags` + independent `currentArmor`
--      + `hitShields` (Astra R3-07).
--   5. M-12 GlobalCooldowns: dual-clock `{lastTriggeredSec, clockDomain = "world"|"unscaled"}` +
--      `summonFirstHitUsed` set (Astra R2-13).
--   6. W-09 Garden: `SeedMystery` pre-rolled `outcomeKey` persisted at plant time (zero re-roll on restore).
--   7. W-11 / W-18 MusicPlayer: `MusicPlayerPlaylist` transitive closure into `musicPlayerSongName`
--      guarded by `W-18.hasAdvancedMusicPlayerPlaylist` (Carbon R2-02).
--   8. StoryResetCount EpochMerge: epoch-partitioned `once` / `questStatus` merge law (W-01/W-05/W-08).
--   9. W-14 / P-09 StoredGameState: Chaos Trial dual-shard backup/restore (world vow + per-seat loadout).
--  10. M-08 FishingSession: authority-owned resumable fishing minigame (`fakeBitesRemaining`, sub-phases,
--      `windowSeq`, dual deadlines `{successEndSec, tooLateEndSec}`) (Astra R3-06).
--  11. CheckpointGuard: Global Quiescent Barrier (incl. Hub_PreRun Skelly combat XH-08 classification, Astra R3-05).

local max = math.max
local min = math.min
local floor = math.floor

local D137Closure = {}

local function deepCopy(val, seen)
  if type(val) ~= "table" then
    return val
  end
  seen = seen or {}
  if seen[val] then
    return seen[val]
  end
  local out = {}
  seen[val] = out
  for k, v in pairs(val) do
    out[deepCopy(k, seen)] = deepCopy(v, seen)
  end
  return out
end

D137Closure.deepCopy = deepCopy

-- ============================================================================
-- 1. H-18 DamageWindow (CombatLogic.lua:1903-1935, HeroData.lua:42-45)
-- ============================================================================
-- Single authority invariant (Astra R3-13):
--   * 1.3s invuln remaining time lives UNIQUELY in XH-03 (`frame_invuln_end` timer in ClockRng).
--   * H-18 holds ONLY `currentAccum`, `pendingDeducts` list, and read-only handle `frameInvulnTimerId`.
--   * Crossing `threshold` resets `currentAccum = 0` WITHOUT erasing already-scheduled `pendingDeducts`;
--     as each old deduct expires at `expireAtSec`, `currentAccum = max(0, currentAccum - entry.amount)`.

local DamageWindow = {}
D137Closure.DamageWindow = DamageWindow

function DamageWindow.new(opts)
  opts = opts or {}
  return {
    currentAccum = tonumber(opts.currentAccum) or 0,
    pendingDeducts = deepCopy(opts.pendingDeducts or {}),
    frameInvulnTimerId = opts.frameInvulnTimerId,
    nextSeq = floor(tonumber(opts.nextSeq) or 0),
    threshold = tonumber(opts.threshold) or 15,
    windowSec = tonumber(opts.windowSec) or 0.6,
    invulnDurationSec = tonumber(opts.invulnDurationSec) or 1.3,
  }
end

function DamageWindow.flushExpired(dw, nowSec)
  local kept = {}
  local deducted = 0
  for i = 1, #dw.pendingDeducts do
    local entry = dw.pendingDeducts[i]
    if entry.expireAtSec <= nowSec + 1e-9 then
      dw.currentAccum = max(0, (dw.currentAccum or 0) - entry.amount)
      deducted = deducted + entry.amount
    else
      kept[#kept + 1] = entry
    end
  end
  dw.pendingDeducts = kept
  return dw.currentAccum, deducted
end

function DamageWindow.isInvulnerable(dw, clock)
  if dw.frameInvulnTimerId == nil then
    return false
  end
  if clock and type(clock.getPendingTimers) == "function" then
    local timers = clock:getPendingTimers()
    for i = 1, #timers do
      if timers[i].timerId == dw.frameInvulnTimerId then
        return true
      end
    end
    -- Timer already fired & cleared
    dw.frameInvulnTimerId = nil
    return false
  end
  return true
end

function DamageWindow.recordDamage(dw, amount, nowSec, clock, opts)
  opts = opts or {}
  assert(type(amount) == "number" and amount > 0, "DamageWindow.recordDamage requires positive amount")
  DamageWindow.flushExpired(dw, nowSec)

  dw.nextSeq = (dw.nextSeq or 0) + 1
  local seq = dw.nextSeq
  dw.currentAccum = (dw.currentAccum or 0) + amount
  dw.pendingDeducts[#dw.pendingDeducts + 1] = {
    amount = amount,
    expireAtSec = nowSec + (dw.windowSec or 0.6),
    seq = seq,
  }

  local triggered = false
  if dw.currentAccum >= (dw.threshold or 15) then
    -- Threshold-reset accumulator clears ONLY currentAccum (old pendingDeducts remain queued!)
    dw.currentAccum = 0
    triggered = true
    if clock and type(clock.scheduleTimer) == "function" then
      if dw.frameInvulnTimerId ~= nil and type(clock.cancelTimer) == "function" then
        clock:cancelTimer(dw.frameInvulnTimerId)
      end
      local timerId = clock:scheduleTimer({
        kind = "frame_invuln_end",
        delaySec = dw.invulnDurationSec or 1.3,
        clockDomain = "gameplay",
        priority = 20,
        cancelToken = opts.cancelToken or ("frame_invuln:" .. tostring(opts.seat or 1)),
        targetKey = opts.targetKey,
        payload = { t = "flag_clear", flag = "FrameInvuln" },
        callback = function()
          dw.frameInvulnTimerId = nil
          if type(opts.onInvulnEnd) == "function" then
            opts.onInvulnEnd(dw)
          end
        end,
      })
      dw.frameInvulnTimerId = timerId
    else
      dw.frameInvulnTimerId = (dw.frameInvulnTimerId or 0) + 1
    end
    if type(opts.onInvulnStart) == "function" then
      opts.onInvulnStart(dw, dw.frameInvulnTimerId)
    end
  end

  return {
    triggered = triggered,
    currentAccum = dw.currentAccum,
    pendingCount = #dw.pendingDeducts,
    frameInvulnTimerId = dw.frameInvulnTimerId,
  }
end

function DamageWindow.snapshot(dw)
  return deepCopy({
    currentAccum = dw.currentAccum,
    pendingDeducts = dw.pendingDeducts,
    frameInvulnTimerId = dw.frameInvulnTimerId,
    nextSeq = dw.nextSeq,
    threshold = dw.threshold,
    windowSec = dw.windowSec,
    invulnDurationSec = dw.invulnDurationSec,
  })
end

function DamageWindow.restore(snap)
  return DamageWindow.new(snap)
end

-- ============================================================================
-- 2. E-01 EncounterRoster (encounterOwner: "main"|"challenge"|"none" + requiredKill)
-- ============================================================================

local EncounterRoster = {}
D137Closure.EncounterRoster = EncounterRoster

EncounterRoster.VALID_OWNERS = { main = true, challenge = true, none = true }

function EncounterRoster.new()
  return {
    entities = {},     -- entityKey -> identity record
    order = {},        -- deterministic insertion order of entityKeys
  }
end

function EncounterRoster.spawn(roster, spec)
  assert(type(spec) == "table" and spec.entityKey ~= nil, "EncounterRoster.spawn requires entityKey")
  local owner = spec.encounterOwner or "none"
  assert(EncounterRoster.VALID_OWNERS[owner], "invalid E-01 encounterOwner: " .. tostring(owner))
  local key = spec.entityKey
  if not roster.entities[key] then
    roster.order[#roster.order + 1] = key
  end
  local rec = {
    entityKey = key,
    templateName = spec.templateName or "UnknownEnemy",
    isNpc = spec.isNpc == true,
    isBoss = spec.isBoss == true,
    encounterOwner = owner,
    requiredKill = spec.requiredKill == true,
    eliteAttributes = deepCopy(spec.eliteAttributes or {}),
    heraclesBounty = floor(tonumber(spec.heraclesBounty) or 0),
    summonOwnerKey = spec.summonOwnerKey,
    alive = spec.alive ~= false,
  }
  roster.entities[key] = rec
  return rec
end

function EncounterRoster.kill(roster, entityKey)
  local rec = roster.entities[entityKey]
  if not rec then return false end
  rec.alive = false
  return true
end

-- Derived set 1: ActiveEnemies = ALL alive non-NPC units (main + challenge + none)
function EncounterRoster.activeEnemies(roster)
  local out = {}
  for i = 1, #roster.order do
    local e = roster.entities[roster.order[i]]
    if e and e.alive and not e.isNpc then
      out[#out + 1] = e.entityKey
    end
  end
  return out
end

-- Derived set 2: encounter.ActiveSpawns = ONLY alive units with encounterOwner == "main" | "challenge"
-- Off-encounter units (encounterOwner == "none", e.g. trap spawns / Shades) NEVER enter ActiveSpawns!
function EncounterRoster.activeSpawns(roster, owner)
  assert(owner == "main" or owner == "challenge", "activeSpawns owner must be 'main' or 'challenge'")
  local out = {}
  for i = 1, #roster.order do
    local e = roster.entities[roster.order[i]]
    if e and e.alive and not e.isNpc and e.encounterOwner == owner then
      out[#out + 1] = e.entityKey
    end
  end
  return out
end

-- Derived set 3: RequiredKill = alive units with requiredKill == true (optionally scoped by owner)
function EncounterRoster.requiredKills(roster, owner)
  local out = {}
  for i = 1, #roster.order do
    local e = roster.entities[roster.order[i]]
    if e and e.alive and not e.isNpc and e.requiredKill == true then
      if owner == nil or e.encounterOwner == owner then
        out[#out + 1] = e.entityKey
      end
    end
  end
  return out
end

-- Encounter clears iff no alive requiredKill unit belonging to that owner remains.
-- Off-encounter units (encounterOwner == "none") NEVER block main or challenge clearance!
function EncounterRoster.isEncounterCleared(roster, owner)
  assert(owner == "main" or owner == "challenge", "isEncounterCleared owner must be 'main' or 'challenge'")
  return #EncounterRoster.requiredKills(roster, owner) == 0
end

-- ============================================================================
-- 3. E-11 ModSpec Ordered Templated Damage Modifiers (Astra R5-04 / R4-04 / Opus R2-05)
-- ============================================================================

local DamageModifiers = {}
D137Closure.DamageModifiers = DamageModifiers

DamageModifiers.VALID_CONDITIONS = {
  always = true,
  ex_only = true,
  non_ex_only = true,
  player_only = true,
  non_player_only = true,
  summon_first_hit_non_hero = true,
  neutral_trap_only = true,
  weapon_proj_set = true,
}

function DamageModifiers.new()
  return {
    incoming = {},
    outgoing = {},
  }
end

local function normalizeModSpec(spec)
  assert(type(spec) == "table", "ModSpec must be a table")
  local cond = spec.conditionRef or "always"
  assert(DamageModifiers.VALID_CONDITIONS[cond], "invalid E-11 conditionRef: " .. tostring(cond))
  return {
    templateId = spec.templateId,
    name = spec.name, -- may be nil (anonymous modifiers allowed & insertion order preserved!)
    capturedParams = deepCopy(spec.capturedParams or {}),
    conditionRef = cond,
    temporary = spec.temporary == true or nil,
  }
end

function DamageModifiers.addIncoming(mods, spec)
  mods.incoming[#mods.incoming + 1] = normalizeModSpec(spec)
  return mods.incoming[#mods.incoming]
end

function DamageModifiers.addOutgoing(mods, spec)
  mods.outgoing[#mods.outgoing + 1] = normalizeModSpec(spec)
  return mods.outgoing[#mods.outgoing]
end

function DamageModifiers.removeByName(list, name)
  if type(name) ~= "string" then return 0 end
  local kept = {}
  local removed = 0
  for i = 1, #list do
    if list[i].name == name then
      removed = removed + 1
    else
      kept[#kept + 1] = list[i]
    end
  end
  for i = 1, #list do list[i] = kept[i] end
  return removed
end

local function matchesCondition(mod, ctx, m12)
  local cond = mod.conditionRef
  if cond == "always" then
    return true
  elseif cond == "ex_only" then
    return ctx.isEx == true
  elseif cond == "non_ex_only" then
    return not ctx.isEx
  elseif cond == "player_only" then
    return ctx.isPlayer == true
  elseif cond == "non_player_only" then
    -- Strictly distinguishes regular non-player damage from neutral traps when isNeutralTrap is tested separately
    return not ctx.isPlayer
  elseif cond == "neutral_trap_only" then
    return ctx.isNeutralTrap == true
  elseif cond == "summon_first_hit_non_hero" then
    if ctx.isSummon ~= true or ctx.targetIsHero == true or ctx.targetKey == nil then
      return false
    end
    if m12 and m12.summonFirstHitUsed and m12.summonFirstHitUsed[ctx.targetKey] then
      return false
    end
    return true
  elseif cond == "weapon_proj_set" then
    local p = mod.capturedParams or {}
    if type(p.weaponNames) == "table" and ctx.weaponName and p.weaponNames[ctx.weaponName] then
      return true
    end
    if type(p.projectileNames) == "table" and ctx.sourceProjectile and p.projectileNames[ctx.sourceProjectile] then
      return true
    end
    return false
  end
  return false
end

-- Evaluates an ordered list of E-11 ModSpecs against `baseDamage`.
-- Preserves exact insertion order for anonymous/named modifiers, mutates `m12.summonFirstHitUsed`
-- on `summon_first_hit_non_hero` triggers, and returns `(finalDamage, trace)`.
function DamageModifiers.evaluate(modList, baseDamage, ctx, m12)
  ctx = ctx or {}
  local dmg = tonumber(baseDamage) or 0
  local trace = {}
  for i = 1, #(modList or {}) do
    local m = modList[i]
    if matchesCondition(m, ctx, m12) then
      local params = m.capturedParams or {}
      local before = dmg
      if m.conditionRef == "summon_first_hit_non_hero" then
        if m12 then
          m12.summonFirstHitUsed = m12.summonFirstHitUsed or {}
          m12.summonFirstHitUsed[ctx.targetKey] = true
        end
        local bonus = tonumber(params.firstSummonHitDamageAddition or params.add) or 0
        dmg = dmg + bonus
      else
        if type(params.add) == "number" then
          dmg = dmg + params.add
        end
        if type(params.mult) == "number" then
          dmg = dmg * params.mult
        end
      end
      trace[#trace + 1] = {
        index = i,
        templateId = m.templateId,
        name = m.name,
        conditionRef = m.conditionRef,
        before = before,
        after = dmg,
      }
    end
  end
  return max(0, dmg), trace
end

-- ============================================================================
-- 4. H-06 ArmorState (sourcesByKey full-source map + tempSourceFlags + currentArmor)
-- ============================================================================

local ArmorState = {}
D137Closure.ArmorState = ArmorState

function ArmorState.new(opts)
  opts = opts or {}
  return {
    currentArmor = tonumber(opts.currentArmor) or 0,
    sourcesByKey = deepCopy(opts.sourcesByKey or {}),
    tempSourceFlags = deepCopy(opts.tempSourceFlags or {}),
    hitShields = floor(tonumber(opts.hitShields) or 0),
  }
end

function ArmorState.totalCapacity(st)
  local sum = 0
  for _, amt in pairs(st.sourcesByKey or {}) do
    sum = sum + (tonumber(amt) or 0)
  end
  return sum
end

function ArmorState.addSource(st, sourceKey, amount, isTemp)
  assert(type(sourceKey) == "string" and sourceKey ~= "", "ArmorState.addSource requires string sourceKey")
  local amt = tonumber(amount)
  assert(amt and amt >= 0, "ArmorState.addSource requires non-negative amount")
  local prev = st.sourcesByKey[sourceKey] or 0
  st.sourcesByKey[sourceKey] = amt
  if isTemp then
    st.tempSourceFlags[sourceKey] = true
  else
    st.tempSourceFlags[sourceKey] = nil
  end
  local delta = amt - prev
  st.currentArmor = max(0, (st.currentArmor or 0) + delta)
  return st.currentArmor
end

-- Removing a source deletes its entry from sourcesByKey & tempSourceFlags,
-- recomputes capacity from all remaining sources, and clamps currentArmor (Astra R3-07).
function ArmorState.removeSource(st, sourceKey)
  if st.sourcesByKey[sourceKey] == nil then
    return false, st.currentArmor
  end
  st.sourcesByKey[sourceKey] = nil
  st.tempSourceFlags[sourceKey] = nil
  local cap = ArmorState.totalCapacity(st)
  st.currentArmor = min(st.currentArmor or 0, cap)
  return true, st.currentArmor
end

-- Direct clear (KeepsakeLogic.lua:464-471 zeroes HealthBuffer independently of sourcesByKey)
function ArmorState.clearDirect(st)
  st.currentArmor = 0
  return 0
end

function ArmorState.absorbDamage(st, amount)
  local dmg = max(0, tonumber(amount) or 0)
  if dmg <= 0 then return 0, { shielded = false, armorAbsorbed = 0 } end
  if (st.hitShields or 0) > 0 then
    st.hitShields = st.hitShields - 1
    return 0, { shielded = true, armorAbsorbed = 0, hitShields = st.hitShields }
  end
  if (st.currentArmor or 0) > 0 then
    local absorbed = min(st.currentArmor, dmg)
    st.currentArmor = st.currentArmor - absorbed
    return dmg - absorbed, { shielded = false, armorAbsorbed = absorbed, currentArmor = st.currentArmor }
  end
  return dmg, { shielded = false, armorAbsorbed = 0 }
end

function ArmorState.snapshot(st)
  return deepCopy(st)
end

function ArmorState.restore(snap)
  return ArmorState.new(snap)
end

-- ============================================================================
-- 5. M-12 GlobalCooldowns (Dual-Clock {lastTriggeredSec, clockDomain} + summonFirstHitUsed)
-- ============================================================================

local GlobalCooldowns = {}
D137Closure.GlobalCooldowns = GlobalCooldowns

function GlobalCooldowns.new(opts)
  opts = opts or {}
  return {
    globalCooldowns = deepCopy(opts.globalCooldowns or {}),
    summonFirstHitUsed = deepCopy(opts.summonFirstHitUsed or {}),
  }
end

local function domainNow(domain, worldTime, worldTimeUnmodified)
  if domain == "unscaled" or domain == "unmodified" then
    return tonumber(worldTimeUnmodified) or 0
  end
  return tonumber(worldTime) or 0
end

-- Matches retail UtilityLogic.lua:813-863: stores lastTriggeredSec + clockDomain (no duration on trigger!)
function GlobalCooldowns.trigger(m12, id, worldTime, worldTimeUnmodified, unscaled)
  local domain = unscaled and "unscaled" or "world"
  m12.globalCooldowns[id] = {
    lastTriggeredSec = domainNow(domain, worldTime, worldTimeUnmodified),
    clockDomain = domain,
  }
  return m12.globalCooldowns[id]
end

function GlobalCooldowns.checkNoTrigger(m12, id, duration, worldTime, worldTimeUnmodified, unscaled)
  local rec = m12.globalCooldowns[id]
  if not rec then
    return true
  end
  local domain = rec.clockDomain or (unscaled and "unscaled" or "world")
  local now = domainNow(domain, worldTime, worldTimeUnmodified)
  return (now - rec.lastTriggeredSec) >= (tonumber(duration) or 0) - 1e-9
end

function GlobalCooldowns.check(m12, id, duration, worldTime, worldTimeUnmodified, unscaled)
  if not GlobalCooldowns.checkNoTrigger(m12, id, duration, worldTime, worldTimeUnmodified, unscaled) then
    return false
  end
  GlobalCooldowns.trigger(m12, id, worldTime, worldTimeUnmodified, unscaled)
  return true
end

function GlobalCooldowns.reset(m12, id)
  m12.globalCooldowns[id] = nil
end

function GlobalCooldowns.snapshot(m12)
  return deepCopy(m12)
end

function GlobalCooldowns.restore(snap)
  return GlobalCooldowns.new(snap)
end

-- ============================================================================
-- 6. W-09 Garden (SeedMystery Pre-Rolled OutcomeKey Persistence, Zero Re-Roll)
-- ============================================================================

local Garden = {}
D137Closure.Garden = Garden

Garden.DEFAULT_MYSTERY_POOL = { "PlantNightshade", "PlantCattail" }

function Garden.new(opts)
  opts = opts or {}
  return {
    gardenPlots = deepCopy(opts.gardenPlots or {}),
    activeLitter = deepCopy(opts.activeLitter or {}),
  }
end

-- Plants a seed into `plotId`; for `SeedMystery`, pre-rolls `outcomeKey` immediately using `rng`
-- (GardenLogic.lua:97-112) and persists it so restore/harvest NEVER re-rolls.
function Garden.plantSeed(garden, plotId, seedName, opts)
  opts = opts or {}
  local outcomeKey = opts.explicitOutcomeKey
  if not outcomeKey then
    if seedName == "SeedMystery" then
      local pool = opts.mysteryPool or Garden.DEFAULT_MYSTERY_POOL
      local idx = 1
      if opts.rng and type(opts.rng.randomint) == "function" then
        idx = opts.rng:randomint(1, #pool)
      elseif type(opts.rngFn) == "function" then
        idx = opts.rngFn(1, #pool)
      end
      outcomeKey = pool[idx] or pool[1]
    else
      outcomeKey = opts.seedOutcomeMap and opts.seedOutcomeMap[seedName] or seedName
    end
  end
  local ticks = floor(tonumber(opts.growTicks) or 5)
  local plot = {
    seedName = seedName,
    outcomeKey = outcomeKey,
    ticksRemaining = max(0, ticks),
    readyForHarvest = ticks <= 0,
  }
  garden.gardenPlots[plotId] = plot
  return plot
end

-- OnRoomExit GamePhaseTick edge (RoomLogic.lua:4202-4215, DeathLoopLogic.lua:776-779)
function Garden.tick(garden, steps)
  local n = floor(tonumber(steps) or 1)
  local matured = {}
  for plotId, plot in pairs(garden.gardenPlots) do
    if not plot.readyForHarvest then
      plot.ticksRemaining = max(0, (plot.ticksRemaining or 0) - n)
      if plot.ticksRemaining == 0 then
        plot.readyForHarvest = true
        matured[#matured + 1] = plotId
      end
    end
  end
  table.sort(matured, function(a, b) return tostring(a) < tostring(b) end)
  return matured
end

function Garden.harvest(garden, plotId)
  local plot = garden.gardenPlots[plotId]
  if not plot or not plot.readyForHarvest then
    return nil, "plot_not_ready"
  end
  local outcome = plot.outcomeKey
  garden.gardenPlots[plotId] = nil
  return outcome
end

function Garden.snapshot(garden)
  return deepCopy(garden)
end

function Garden.restore(snap)
  return Garden.new(snap)
end

-- ============================================================================
-- 7. W-11 MusicPlayerPlaylist Transitive Closure + W-18.hasAdvancedMusicPlayerPlaylist
-- ============================================================================

local MusicPlayer = {}
D137Closure.MusicPlayer = MusicPlayer

-- Matches Content/Scripts/AudioLogic.lua:271-277:
-- Returning to Hub pops the front of W-11.musicPlayerPlaylist to overwrite W-11.musicPlayerSongName
-- once per run, gated by W-18.hasAdvancedMusicPlayerPlaylist (Carbon R2-02).
function MusicPlayer.onReturnToHub(w11, w18)
  if w18.hasAdvancedMusicPlayerPlaylist then
    return false, w11.musicPlayerSongName
  end
  local playlist = w11.musicPlayerPlaylist
  if type(playlist) ~= "table" or #playlist == 0 then
    return false, w11.musicPlayerSongName
  end
  local nextSong = table.remove(playlist, 1)
  w11.musicPlayerSongName = nextSong
  w18.hasAdvancedMusicPlayerPlaylist = true
  return true, nextSong
end

function MusicPlayer.resetForNewRun(w18)
  w18.hasAdvancedMusicPlayerPlaylist = false
end

-- ============================================================================
-- 8. StoryResetCount Epoch-Based `once` / Quest Merge Law (W-01 / W-05 / W-08)
-- ============================================================================

local EpochMerge = {}
D137Closure.EpochMerge = EpochMerge

EpochMerge.QUEST_RANK = {
  Unlocked = 1,
  Complete = 2,
  CashedOut = 3,
}

-- Merges an epoch-versioned world table (W-01 upgrades, W-05 mainlineDialogue, W-08 quests).
-- Higher StoryResetCount epoch COMPLETELY REPLACES lower epoch (enabling non-monotonic removals
-- and quest rollbacks in StoryResetLogic.lua:102-145); equal epoch merges commutatively.
function EpochMerge.mergeWorldTable(localTbl, incomingTbl)
  local l = deepCopy(localTbl or { epoch = 0 })
  local r = deepCopy(incomingTbl or { epoch = 0 })
  local le = floor(tonumber(l.epoch) or 0)
  local re = floor(tonumber(r.epoch) or 0)

  if re > le then
    return r, "replaced_by_higher_epoch"
  elseif re < le then
    return l, "kept_higher_epoch"
  end

  -- Same epoch: merge known set/map structures commutatively
  local out = deepCopy(l)
  out.epoch = le

  for k, v in pairs(r) do
    if k ~= "epoch" then
      if k == "status" and type(v) == "table" then
        -- W-08 QuestStatus: Unlocked < Complete < CashedOut
        out.status = type(out.status) == "table" and out.status or {}
        for qid, qst in pairs(v) do
          local curRank = EpochMerge.QUEST_RANK[out.status[qid]] or 0
          local newRank = EpochMerge.QUEST_RANK[qst] or 0
          if newRank > curRank then
            out.status[qid] = qst
          end
        end
      elseif type(v) == "table" then
        out[k] = type(out[k]) == "table" and out[k] or {}
        for sk, sv in pairs(v) do
          if out[k][sk] == nil then
            out[k][sk] = deepCopy(sv)
          elseif sv == true then
            out[k][sk] = true
          end
        end
      elseif out[k] == nil then
        out[k] = v
      end
    end
  end
  return out, "merged_same_epoch"
end

-- ============================================================================
-- 9. W-14 / P-09 Chaos Trial StoredGameState Dual Shards (BountyLogic.lua:513-522)
-- ============================================================================

local StoredGameState = {}
D137Closure.StoredGameState = StoredGameState

StoredGameState.WORLD_KEYS = { "shrineUpgrades", "activeShrineBounty" }
StoredGameState.PERSONAL_KEYS = {
  "primaryWeapon",
  "aspectByWeapon",
  "equippedKeepsake",
  "equippedFamiliar",
  "metaUpgradeState",
}

function StoredGameState.backup(worldState, personalBySeat)
  local w14 = {
    shrineUpgrades = deepCopy((worldState and worldState.shrineUpgrades) or {}),
    activeShrineBounty = worldState and worldState.activeShrineBounty or nil,
  }
  local p09BySeat = {}
  for seat, p in pairs(personalBySeat or {}) do
    p09BySeat[seat] = {
      primaryWeapon = p.primaryWeapon,
      aspectByWeapon = deepCopy(p.aspectByWeapon or {}),
      equippedKeepsake = p.equippedKeepsake,
      equippedFamiliar = p.equippedFamiliar,
      metaUpgradeState = deepCopy(p.metaUpgradeState or {}),
    }
  end
  return w14, p09BySeat
end

function StoredGameState.restore(worldState, personalBySeat, w14, p09BySeat)
  if type(worldState) == "table" and type(w14) == "table" then
    worldState.shrineUpgrades = deepCopy(w14.shrineUpgrades or {})
    worldState.activeShrineBounty = w14.activeShrineBounty
  end
  if type(personalBySeat) == "table" and type(p09BySeat) == "table" then
    for seat, shard in pairs(p09BySeat) do
      personalBySeat[seat] = personalBySeat[seat] or {}
      local dst = personalBySeat[seat]
      dst.primaryWeapon = shard.primaryWeapon
      dst.aspectByWeapon = deepCopy(shard.aspectByWeapon or {})
      dst.equippedKeepsake = shard.equippedKeepsake
      dst.equippedFamiliar = shard.equippedFamiliar
      dst.metaUpgradeState = deepCopy(shard.metaUpgradeState or {})
    end
  end
  return worldState, personalBySeat
end

-- ============================================================================
-- 10. M-08.activeMinigames Resumable Fishing Session (HarvestData.lua:855-856,
--     HarvestLogic.lua:1087-1128, Astra R3-06)
-- ============================================================================

local FishingSession = {}
D137Closure.FishingSession = FishingSession

FishingSession.DEFAULT_SUCCESS_WINDOW_SEC = 0.34
FishingSession.DEFAULT_TOO_LATE_WINDOW_SEC = 0.70

function FishingSession.newStore()
  return {
    nextSessionId = 0,
    activeMinigames = {},
  }
end

function FishingSession.start(store, opts)
  opts = opts or {}
  store.nextSessionId = (store.nextSessionId or 0) + 1
  local sessionId = opts.sessionId or store.nextSessionId
  local fakeBites = floor(tonumber(opts.fakeBitesRemaining) or 0)
  local nowSec = tonumber(opts.nowSec) or 0
  local fakeIntervalSec = tonumber(opts.fakeIntervalSec) or 1.2
  local realBiteDelaySec = tonumber(opts.realBiteDelaySec) or 1.5

  local phase = fakeBites > 0 and "waiting_fake_bite" or "waiting_real_bite"
  local nextEventSec = nowSec + (fakeBites > 0 and fakeIntervalSec or realBiteDelaySec)

  local sess = {
    sessionId = sessionId,
    ownerSeat = opts.ownerSeat or 1,
    targetObjectId = opts.targetObjectId or 0,
    kind = "fishing",
    phase = phase,
    fakeBitesRemaining = fakeBites,
    fakeIntervalSec = fakeIntervalSec,
    realBiteDelaySec = realBiteDelaySec,
    successWindowSec = tonumber(opts.successWindowSec) or FishingSession.DEFAULT_SUCCESS_WINDOW_SEC,
    tooLateWindowSec = tonumber(opts.tooLateWindowSec) or FishingSession.DEFAULT_TOO_LATE_WINDOW_SEC,
    windowSeq = 0,
    startedTick = floor(tonumber(opts.startedTick) or 0),
    nextEventSec = nextEventSec,
    successEndSec = 0,
    tooLateEndSec = 0,
    inputTick = nil,
    outcome = nil,
  }
  store.activeMinigames[sessionId] = sess
  return sess
end

function FishingSession.step(store, nowSec)
  local events = {}
  for sessionId, sess in pairs(store.activeMinigames) do
    if sess.kind == "fishing" and sess.phase ~= "completed" then
      if sess.phase == "waiting_fake_bite" and nowSec >= sess.nextEventSec - 1e-9 then
        sess.fakeBitesRemaining = max(0, sess.fakeBitesRemaining - 1)
        events[#events + 1] = { sessionId = sessionId, event = "fake_bite", remaining = sess.fakeBitesRemaining }
        if sess.fakeBitesRemaining > 0 then
          sess.nextEventSec = sess.nextEventSec + sess.fakeIntervalSec
        else
          sess.phase = "waiting_real_bite"
          sess.nextEventSec = sess.nextEventSec + sess.realBiteDelaySec
        end
      end
      if sess.phase == "waiting_real_bite" and nowSec >= sess.nextEventSec - 1e-9 then
        sess.phase = "window_open"
        sess.windowSeq = sess.windowSeq + 1
        sess.successEndSec = sess.nextEventSec + sess.successWindowSec
        sess.tooLateEndSec = sess.nextEventSec + sess.tooLateWindowSec
        events[#events + 1] = {
          sessionId = sessionId,
          event = "window_open",
          windowSeq = sess.windowSeq,
          successEndSec = sess.successEndSec,
          tooLateEndSec = sess.tooLateEndSec,
        }
      end
      if sess.phase == "window_open" and nowSec > sess.tooLateEndSec + 1e-9 then
        sess.phase = "completed"
        sess.outcome = "way_late"
        events[#events + 1] = { sessionId = sessionId, event = "timeout", outcome = "way_late" }
      end
    end
  end
  return events
end

function FishingSession.submitPress(store, sessionId, pressSec, inputTick, windowSeq)
  local sess = store.activeMinigames[sessionId]
  if not sess then
    return nil, "unknown_session"
  end
  if sess.phase == "completed" then
    return nil, "session_already_completed"
  end
  -- Advance session deterministically up to pressSec first
  FishingSession.step(store, pressSec)
  if sess.phase == "completed" then
    return { sessionId = sessionId, outcome = sess.outcome, phase = sess.phase }
  end
  if windowSeq ~= nil and sess.windowSeq > 0 and windowSeq ~= sess.windowSeq then
    return nil, "stale_window_seq"
  end
  sess.inputTick = inputTick
  if sess.phase == "waiting_fake_bite" or sess.phase == "waiting_real_bite" then
    sess.phase = "completed"
    sess.outcome = "too_early"
  elseif sess.phase == "window_open" then
    sess.phase = "resolving"
    if pressSec <= sess.successEndSec + 1e-9 then
      sess.outcome = "success"
    elseif pressSec <= sess.tooLateEndSec + 1e-9 then
      sess.outcome = "too_late"
    else
      sess.outcome = "way_late"
    end
    sess.phase = "completed"
  end
  return {
    sessionId = sessionId,
    outcome = sess.outcome,
    phase = sess.phase,
    windowSeq = sess.windowSeq,
    successEndSec = sess.successEndSec,
    tooLateEndSec = sess.tooLateEndSec,
  }
end

function FishingSession.snapshot(store)
  return deepCopy(store)
end

function FishingSession.restore(snap)
  return deepCopy(snap)
end

-- ============================================================================
-- 11. Global Quiescent Barrier Guard (§1.1, Astra R3-05)
-- ============================================================================

local CheckpointGuard = {}
D137Closure.CheckpointGuard = CheckpointGuard

-- Determines whether cold-restart serialization is legal at the current tick:
-- Requires XH-08 = empty (no re-entrant callbacks, no pending atomic tx, no sleeping combat
-- coroutines, and in Hub_PreRun NO seat actively fighting NPC_Skelly_01!).
function CheckpointGuard.checkGlobalQuiescentBarrier(ctx)
  ctx = ctx or {}
  local blockers = {}
  if (ctx.reentrantDepth or 0) > 0 then
    blockers[#blockers + 1] = "reentrant_callback"
  end
  if (ctx.pendingAtomicTx or 0) > 0 then
    blockers[#blockers + 1] = "pending_atomic_tx"
  end
  if (ctx.inFlightCombatEvents or 0) > 0 then
    blockers[#blockers + 1] = "in_flight_combat_events"
  end
  if (ctx.activeCombatCoroutines or 0) > 0 then
    blockers[#blockers + 1] = "xh08_combat_coroutines"
  end
  if ctx.roomName == "Hub_PreRun" and (ctx.activeSkellyCombatSeats or 0) > 0 then
    blockers[#blockers + 1] = "xh08_skelly_combat_active"
  end
  return {
    quiescent = #blockers == 0,
    xh08Empty = #blockers == 0,
    blockers = blockers,
  }
end

return D137Closure
