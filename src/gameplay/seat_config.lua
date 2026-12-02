-- A seat's prediction configuration (audit B #1, pred2; docs/view-protocol.md
-- "本席配置"): what the guest's local stock hero needs to move, dash and
-- attack by the same stock rules as the seat's hero on the authority.
--
--   cfg = { w = <primary weapon>, tr = { { n = <trait>, r = <rarity>, l = <level> }, ... } }
--
-- * The authority reads it from the seat's hero table (Config.read) and sends
--   it, as state, only to that seat's connection inside snap2 (`own`), with a
--   version that changes whenever the configuration does (Config.track).
-- * The guest rebuilds its local hero from it with stock functions
--   (hack/own_config.lua): stock EquipPlayerWeapon for `w`, stock
--   GetProcessedTraitData + AddTraitToHero / RemoveTraitData for `tr`.
--   Only the traits Config.localTrait accepts are built: the movement and
--   action rules of the seat. The rest would create local effects outside the
--   authority's display (D040) and is listed with the reason.
-- * Maximum health and mana are not part of it: hud[seat] already carries
--   them as state for every seat (Own.applyHud writes them).
-- * Hero fields that change movement, dash and attacks (unit Speed, sprint
--   velocity, weapon properties, charge stages, ...) are not copied: stock
--   derives them from the weapon and the traits (ProcessHeroTraitChanges,
--   ApplyTraitUpgrade, SetupHeroObject per room), so rebuilding those rebuilds
--   the fields.
--
-- Pure functions (no engine); tested in tests/own_config.lua.

local Config = {
  MAX_TRAITS = 128,
  -- Seconds between full resends of an unchanged configuration (state
  -- refresh; a changed one goes out at once).
  REFRESH = 5,
  -- Bytes kept free in each snap2 part for `own` (the authority splits snap2
  -- below Codec.MAX_BYTES minus this): MAX_TRAITS entries of at most ~70 bytes.
  BUDGET = 10 * 1024,
}

local function name(value)
  return type(value) == "string" and #value >= 1 and #value <= 64 and value:match("^[%w_]+$") ~= nil
end
Config.validName = name

local function level(value)
  return type(value) == "number" and value >= 1 and value <= 99 and value % 1 == 0
end

-- The hero's primary weapon: the first stock HeroPrimaryWeapons entry the
-- hero table has in Weapons (stock EquipPlayerWeapon keeps exactly one).
function Config.primaryWeapon(hero, primaryWeapons)
  local weapons = type(hero) == "table" and hero.Weapons
  if type(weapons) ~= "table" then return nil end
  for _, weapon in ipairs(primaryWeapons or {}) do
    if weapons[weapon] then return weapon end
  end
end

local function entryLess(a, b)
  if a.n ~= b.n then return a.n < b.n end
  if (a.r or "") ~= (b.r or "") then return (a.r or "") < (b.r or "") end
  return (a.l or 1) < (b.l or 1)
end

-- One entry per stock trait instance of hero.Traits: name, Rarity, StackNum
-- (stock "level": Pom of Power raises it). Sorted, so equal configurations
-- give equal lists. Names that are no stock identifier are skipped and counted.
function Config.traits(list)
  local out, skipped = {}, 0
  for _, trait in ipairs(type(list) == "table" and list or {}) do
    if type(trait) == "table" and name(trait.Name) then
      local entry = { n = trait.Name }
      if name(trait.Rarity) then entry.r = trait.Rarity end
      if level(trait.StackNum) and trait.StackNum > 1 then entry.l = trait.StackNum end
      out[#out + 1] = entry
    else
      skipped = skipped + 1
    end
  end
  table.sort(out, entryLess)
  while #out > Config.MAX_TRAITS do
    out[#out] = nil
    skipped = skipped + 1
  end
  return out, skipped
end

-- The configuration of a seat's hero table (authority). nil without a hero.
function Config.read(hero, primaryWeapons)
  if type(hero) ~= "table" then return nil end
  local cfg = { tr = (Config.traits(hero.Traits)) }
  local weapon = Config.primaryWeapon(hero, primaryWeapons)
  if name(weapon) then cfg.w = weapon end
  return cfg
end

-- A string equal for equal configurations.
function Config.signature(cfg)
  if type(cfg) ~= "table" then return "none" end
  local parts = { "w=" .. tostring(cfg.w) }
  for _, t in ipairs(cfg.tr or {}) do parts[#parts + 1] = ("%s:%s:%d"):format(t.n, t.r or "-", t.l or 1) end
  return table.concat(parts, ",")
end

-- Authority: per seat versions. tracker[seat] = { sig, v, cfg }; the version
-- starts at 1 and grows by one with every change. Returns the record.
function Config.track(tracker, seat, cfg)
  local sig = Config.signature(cfg)
  local record = tracker[seat]
  if not record then
    record = { sig = sig, v = 1, cfg = cfg }
    tracker[seat] = record
  elseif record.sig ~= sig then
    record.sig, record.v, record.cfg = sig, record.v + 1, cfg
  else
    record.cfg = cfg
  end
  return record
end

-- Authority: the `own` field of the snap2 for one connection. The full
-- configuration goes with a new version (or a first send) and every REFRESH
-- seconds; otherwise only seat and version. sent = the connection's memory.
function Config.ownField(record, seat, sent, now)
  if not record then return nil end
  local own = { s = seat, v = record.v }
  if sent.v ~= record.v or not sent.at or now - sent.at >= Config.REFRESH then
    own.cfg = record.cfg
    sent.v, sent.at = record.v, now
  end
  return own
end

-------------------------------------------------------------- local build ----

-- Trait slots whose stock effects are not movement or actions of the hero:
-- Keepsake (TimedBuffKeepsake runs a timer in UpdateTimers with its own
-- presentation and use count), Spell (the hex: summons, spell charge and its
-- own area effects), Mana (magick regeneration; the seat's mana is
-- authority state, hud[seat].mp).
Config.EXCLUDED_SLOTS = { Keepsake = "slot Keepsake", Spell = "slot Spell", Mana = "slot Mana" }

-- Traits stock UpdateTimers drives every frame on the guest (RunLogic.lua
-- 2622-2685): their expiry heals, sacrifices health and removes the trait
-- with presentation. docs/guest-view.md, UpdateTimers row.
Config.EXCLUDED_TRAITS = { TimedBuffKeepsake = "UpdateTimers", ChaosTimeCurse = "UpdateTimers" }

-- Stock setup functions (trait SetupFunction/SetupFunctions) a local copy
-- keeps: they only configure the hero's own weapons, movement, animations
-- or its own HUD. Every other one is dropped from the local copy (spawns
-- such as CheckZeusManaSpawn/CheckDrinkSpawn/RandomFogSpawn, enemy effects
-- such as PeriodicMark/CharmCrowd, health/mana/armor regeneration and timers):
-- on the guest they would create objects or effects the authority does not
-- show (D040 display only from the authority).
Config.KEEP_SETUP = {
  SetupLobCast = true, SetupHadesCast = true, SetupCastCast = true, SetupAnywhereCast = true,
  PermanentSwitchWeapon = true, SetBaseChargeTimes = true, SetupMedeaAnimationSwaps = true,
  SetupAnubisAnimationSwaps = true, MassiveAttackSetup = true, SorceryChargeSetup = true,
  SetupTorchAutofire = true, DaggerBlockSetup = true, MultipliedSpeedDodgeSetup = true,
  DiminishingDodgeSetup = true, SprintShieldSetup = true, ApolloExSetup = true,
  SetupFrenzyUI = true, HideGunUI = true, SetupSkullImpulseUI = true, SetupPerfectCritUI = true,
  SetupSuitUI = true,
}

-- Whether the guest builds the trait `n` locally: true, or false and the reason.
function Config.localTrait(n, traitData)
  if not name(n) then return false, "bad name" end
  local data = type(traitData) == "table" and traitData[n] or nil
  if type(data) ~= "table" then return false, "unknown trait" end
  if Config.EXCLUDED_TRAITS[n] then return false, Config.EXCLUDED_TRAITS[n] end
  local slot = Config.EXCLUDED_SLOTS[data.Slot]
  if slot then return false, slot end
  return true
end

-- The local copy of a processed trait: only the kept setup functions.
-- Returns the copy (the same table, edited) and the dropped names.
function Config.localCopy(data)
  local dropped = {}
  if type(data) ~= "table" then return data, dropped end
  local single = data.SetupFunction
  if type(single) == "table" and not Config.KEEP_SETUP[single.Name] then
    dropped[#dropped + 1] = tostring(single.Name)
    data.SetupFunction = nil
  end
  if type(data.SetupFunctions) == "table" then
    local kept = {}
    for _, setup in ipairs(data.SetupFunctions) do
      if type(setup) == "table" and Config.KEEP_SETUP[setup.Name] then kept[#kept + 1] = setup
      else dropped[#dropped + 1] = tostring(type(setup) == "table" and setup.Name) end
    end
    data.SetupFunctions = #kept > 0 and kept or nil
  end
  return data, dropped
end

-- The traits the guest wants on its local hero: the accepted entries of
-- cfg.tr, and the excluded ones as "name(reason)".
function Config.wanted(cfg, traitData)
  local want, excluded = {}, {}
  for _, t in ipairs(type(cfg) == "table" and cfg.tr or {}) do
    local ok, why = Config.localTrait(t.n, traitData)
    if ok then want[#want + 1] = t else excluded[#excluded + 1] = ("%s(%s)"):format(tostring(t.n), why) end
  end
  return want, excluded
end

local function key(n, r, l) return ("%s:%s:%d"):format(n, r or "-", l or 1) end

-- What to change on the local hero: remove = indices into `traits` (the local
-- hero.Traits, in descending order, so removing them one by one keeps the
-- rest valid), add = entries of `want`. Instances are matched by name,
-- rarity and level; an instance that differs in any of them is replaced.
function Config.diff(want, traits)
  local need = {}
  for _, t in ipairs(want) do
    local k = key(t.n, t.r, t.l)
    need[k] = (need[k] or 0) + 1
  end
  local remove = {}
  for index, trait in ipairs(type(traits) == "table" and traits or {}) do
    local stack = type(trait) == "table" and level(trait.StackNum) and trait.StackNum or 1
    local k = type(trait) == "table" and key(tostring(trait.Name), name(trait.Rarity) and trait.Rarity or nil, stack)
    if k and (need[k] or 0) > 0 then need[k] = need[k] - 1 else remove[#remove + 1] = index end
  end
  table.sort(remove, function(a, b) return a > b end)
  local add = {}
  for _, t in ipairs(want) do
    local k = key(t.n, t.r, t.l)
    if (need[k] or 0) > 0 then
      add[#add + 1] = t
      need[k] = need[k] - 1
    end
  end
  return { remove = remove, add = add }
end

return Config
