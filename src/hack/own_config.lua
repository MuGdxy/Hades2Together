-- The seat's prediction configuration (gameplay/seat_config.lua) on both
-- ends. Part of the Game class (hack/game.lua).
--
-- Authority: Game:SeatConfigs reads every seated hero table (the first seat's
-- stock CurrentRun.Hero, a guest seat's hero table, hack/seat_bind.lua); the
-- server versions it and sends it to that seat only (authority/server.lua).
--
-- Guest: Game:UpdateOwnConfig rebuilds the local stock hero (the own seat's
-- prediction) from the newest configuration with stock functions only:
--   weapon  stock EquipPlayerWeapon(WeaponData[w], { SkipPresentation, LoadPackages })
--   traits  stock RemoveTraitData for an instance that is not wanted,
--           stock GetProcessedTraitData{ TraitName, Rarity, StackNum } +
--           AddTraitToHero{ TraitData, SkipNewTraitHighlight,
--           SkipQuestStatusCheck } for a missing one.
-- Then stock SetupHeroObject reapplies them on every new room's unit, as for
-- any hero. Only traits Config.localTrait accepts are built, and their local
-- copies keep only the setup functions of Config.KEEP_SETUP (movement and
-- actions; the reasons are in gameplay/seat_config.lua). D040: none of these
-- stock paths saves or calls the platform; the gate counters prove it live
-- (gatePersist/gatePlatform), the gate test offline (tests/own_config.lua).

local Config = import("gameplay/seat_config.lua")

local Part = { methods = {} }
local Game = Part.methods

Part.CHECK = 0.5 -- seconds between checks of an unchanged version

------------------------------------------------------------------ authority --

function Game:SeatConfigs(maxPlayers)
  local g = rom.game
  local primary = g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons
  local out = {}
  for seat = 1, maxPlayers do
    local hero
    if seat == self.hostSeat then
      hero = type(g.CurrentRun) == "table" and g.CurrentRun.Hero or nil
    elseif type(self.BoundGuestUnit) == "function" then
      local ok, unit = pcall(self.BoundGuestUnit, self, seat)
      if ok then hero = unit end
    end
    -- A seat context scope may have the guest's table as CurrentRun.Hero;
    -- the first seat's table is the primary hero then (hack/seat_context.lua).
    if seat == self.hostSeat and type(self.PrimaryHero) == "function" then
      local ok, primaryHero = pcall(self.PrimaryHero, self)
      if ok and type(primaryHero) == "table" then hero = primaryHero end
    end
    local cfg = Config.read(hero, primary)
    if cfg then out[seat] = cfg end
  end
  return out
end

---------------------------------------------------------------------- guest --

function Part.newState()
  return { applied = 0, checks = 0, weapons = 0, added = 0, removed = 0, failed = 0,
    excluded = {}, dropped = {}, errors = {} }
end

local function note(list, text)
  if #list < 8 then list[#list + 1] = tostring(text):gsub("%s+", "_"):sub(1, 120) end
end

-- Rebuilds the local hero of g from cfg. Returns the number of changes.
function Part.apply(state, g, cfg)
  local run = g.CurrentRun
  local hero = type(run) == "table" and run.Hero or nil
  if type(hero) ~= "table" or type(hero.ObjectId) ~= "number" then return nil, "no local hero" end
  local changes = 0
  local primary = g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons
  local current = Config.primaryWeapon(hero, primary)
  if cfg.w and cfg.w ~= current then
    local data = type(g.WeaponData) == "table" and g.WeaponData[cfg.w]
    if type(data) ~= "table" then
      note(state.errors, "unknown weapon " .. cfg.w)
    else
      local ok, err = pcall(g.EquipPlayerWeapon, data, { SkipPresentation = true, LoadPackages = true })
      if ok then
        state.weapons, changes = state.weapons + 1, changes + 1
      else
        state.failed = state.failed + 1
        note(state.errors, "EquipPlayerWeapon " .. cfg.w .. ": " .. tostring(err))
      end
    end
  end
  local want, excluded = Config.wanted(cfg, g.TraitData)
  state.excluded = excluded
  local diff = Config.diff(want, hero.Traits)
  local remove = {}
  for _, index in ipairs(diff.remove) do remove[#remove + 1] = hero.Traits[index] end
  for _, trait in ipairs(remove) do
    local ok, err = pcall(g.RemoveTraitData, hero, trait)
    if ok then
      state.removed, changes = state.removed + 1, changes + 1
    else
      state.failed = state.failed + 1
      note(state.errors, "RemoveTraitData " .. tostring(trait.Name) .. ": " .. tostring(err))
    end
  end
  for _, t in ipairs(diff.add) do
    local ok, err = pcall(function()
      local data = g.GetProcessedTraitData({ Unit = hero, TraitName = t.n, Rarity = t.r, StackNum = t.l })
      if type(data) ~= "table" then error("no processed data") end
      local _, dropped = Config.localCopy(data)
      for _, name in ipairs(dropped) do state.dropped[t.n .. "." .. name] = true end
      g.AddTraitToHero({ TraitData = data, SkipNewTraitHighlight = true, SkipQuestStatusCheck = true })
    end)
    if ok then
      state.added, changes = state.added + 1, changes + 1
    else
      state.failed = state.failed + 1
      note(state.errors, "AddTraitToHero " .. t.n .. ": " .. tostring(err))
    end
  end
  return changes
end

-- The local hero against cfg: "match" or what still differs.
function Part.compare(g, cfg)
  local run = g.CurrentRun
  local hero = type(run) == "table" and run.Hero or nil
  if type(hero) ~= "table" then return "no hero" end
  local diffs = {}
  local current = Config.primaryWeapon(hero, g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons)
  if cfg.w and cfg.w ~= current then diffs[#diffs + 1] = "weapon:" .. tostring(current) end
  local want = Config.wanted(cfg, g.TraitData)
  local diff = Config.diff(want, hero.Traits)
  if #diff.remove > 0 then diffs[#diffs + 1] = "extra:" .. #diff.remove end
  if #diff.add > 0 then diffs[#diffs + 1] = "missing:" .. #diff.add end
  return #diffs == 0 and "match" or table.concat(diffs, ",")
end

-- Per draw frame on a play client. own: the snap2 `own` the view kept
-- ({ s, v, cfg }), ready: the local hero's room is started and not following.
function Game:UpdateOwnConfig(own, now, ready)
  local state = self.ownConfig or Part.newState()
  self.ownConfig = state
  if type(own) ~= "table" or type(own.cfg) ~= "table" then return end
  state.v, state.cfg = own.v, own.cfg
  if not ready then return end
  local hero = rom.game.CurrentRun and rom.game.CurrentRun.Hero
  local due = own.v ~= state.appliedV or hero ~= state.hero or now >= (state.nextCheck or 0)
  if not due then return end
  state.nextCheck = now + Part.CHECK
  state.checks = state.checks + 1
  local changes, err = Part.apply(state, rom.game, own.cfg)
  if changes == nil then state.waiting = err; return end
  state.waiting = nil
  if changes > 0 or own.v ~= state.appliedV then state.applied = state.applied + 1; state.appliedAt = now end
  state.appliedV, state.hero = own.v, hero
  state.match = Part.compare(rom.game, own.cfg)
end

function Game:OwnConfigLine()
  local s = self.ownConfig
  if not s then return "ownConfig none" end
  local cfg = s.cfg or {}
  local traits = {}
  for _, t in ipairs(cfg.tr or {}) do traits[#traits + 1] = ("%s:%s:%d"):format(t.n, t.r or "-", t.l or 1) end
  local localTraits = {}
  local hero = rom.game.CurrentRun and rom.game.CurrentRun.Hero
  for _, t in ipairs(type(hero) == "table" and type(hero.Traits) == "table" and hero.Traits or {}) do
    localTraits[#localTraits + 1] = ("%s:%s:%d"):format(tostring(t.Name), tostring(t.Rarity or "-"), t.StackNum or 1)
  end
  table.sort(localTraits)
  local dropped = {}
  for name in pairs(s.dropped) do dropped[#dropped + 1] = name end
  table.sort(dropped)
  local weapon = Config.primaryWeapon(hero, rom.game.WeaponSets and rom.game.WeaponSets.HeroPrimaryWeapons)
  return ("ownConfig v=%s appliedV=%s match=%s weapon=%s localWeapon=%s traits=%s localTraits=%s excluded=%s setupDropped=%s applied=%d checks=%d weapons=%d added=%d removed=%d failed=%d waiting=%s errors=%s"):format(
    tostring(s.v or "none"), tostring(s.appliedV or "none"), tostring(s.match or "none"), tostring(cfg.w or "none"),
    tostring(weapon or "none"), #traits > 0 and table.concat(traits, ",") or "none",
    #localTraits > 0 and table.concat(localTraits, ",") or "none",
    #s.excluded > 0 and (table.concat(s.excluded, ","):gsub("%s", "_")) or "none", #dropped > 0 and table.concat(dropped, ",") or "none",
    s.applied, s.checks, s.weapons, s.added, s.removed, s.failed, tostring(s.waiting or "none"):gsub("%s", "_"),
    #s.errors > 0 and table.concat(s.errors, ";") or "none")
end

return Part
