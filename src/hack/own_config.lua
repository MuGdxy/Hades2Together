-- The seat's prediction configuration (multiplayer/seat_config.lua) on both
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
-- actions; the reasons are in multiplayer/seat_config.lua). D040: none of these
-- stock paths saves or calls the platform; the gate counters prove it live
-- (gatePersist/gatePlatform), the gate test offline (tests/own_config.lua).

local SeatContext = import("hack/seat_context.lua")
local Config = import("multiplayer/seat_config.lua")

local Part = { methods = {} }
local Game = Part.methods

Part.CHECK = 0.5 -- seconds between checks of an unchanged version

------------------------------------------------------------------ authority --

function Game:SeatConfigs(maxPlayers)
  local g = rom.game
  local primary = g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons
  local out = {}
  for seat = 1, maxPlayers do
    -- Every seat's hero the same way (no host seat), whatever the task context.
    local ok, hero = pcall(self.SeatHero, self, seat)
    if not ok then hero = nil end
    local cfg = Config.read(hero, primary)
    if cfg then out[seat] = cfg end
  end
  return out
end

---------------------------------------------------------------------- guest --

function Part.newState()
  return { applied = 0, checks = 0, weapons = 0, added = 0, removed = 0, failed = 0,
    hudRefreshes = 0, hudRefreshErrors = 0,
    excluded = {}, dropped = {}, errors = {} }
end

local function note(list, text)
  if #list < 8 then list[#list + 1] = tostring(text):gsub("%s+", "_"):sub(1, 120) end
end

local function runThreaded(g, fn, ...)
  if type(fn) ~= "function" then return true end
  if type(g.thread) == "function" then return pcall(g.thread, fn, ...) end
  return pcall(fn, ...)
end

-- Weapon-specific HUD gauge anchors and their stock hide helpers (Bucket C:
-- aspect trait names owning each gauge are derived dynamically from TraitData).
Part.WEAPON_UI_SPECS = {
  { weapon = "WeaponAxe",    anchor = "AxeUI",    hide = "HideAxeUI" },
  { weapon = "WeaponLob",    anchor = "LobUI",    hide = "HideLobUI" },
  { weapon = "WeaponDagger", anchor = "DaggerUI", hide = "HideDaggerUI" },
  { weapon = "WeaponSuit",   anchor = "SuitUI",   hide = "HideSuitUI" },
}

local function isUiSetupName(name)
  return type(name) == "string" and (name:match("UI$") ~= nil or name:match("BlockSetup$") ~= nil)
end

local function traitSetsUpWeaponUi(data)
  local sf = rawget(data, "SetupFunction")
  if type(sf) == "table" and isUiSetupName(rawget(sf, "Name")) then return true end
  local sfs = rawget(data, "SetupFunctions")
  if type(sfs) == "table" then
    for i = 1, #sfs do
      local entry = rawget(sfs, i)
      if type(entry) == "table" and isUiSetupName(rawget(entry, "Name")) then return true end
    end
  end
  return false
end

-- Dynamically derives weapon -> sorted list of aspect/trait names that own a
-- weapon HUD gauge from retail TraitData (RequiredWeapon + UI/BlockSetup
-- SetupFunction). Returns nil when TraitData is absent.
function Part.resolveWeaponUiTraits(g)
  local traitData = type(g) == "table" and rawget(g, "TraitData")
  if type(traitData) ~= "table" or next(traitData) == nil then return nil end
  local byWeapon = {}
  for name, data in pairs(traitData) do
    if type(name) == "string" and type(data) == "table" then
      local req = rawget(data, "RequiredWeapon")
      if type(req) == "string" and traitSetsUpWeaponUi(data) then
        local list = byWeapon[req]
        if not list then list = {}; byWeapon[req] = list end
        list[#list + 1] = name
      end
    end
  end
  for _, list in pairs(byWeapon) do table.sort(list) end
  return byWeapon
end

-- True when any equipped weapon in `weapons` declares MaxAmmo in WeaponData
-- (falls back to WeaponLob when WeaponData is absent).
function Part.hasAmmoWeapon(g, weapons)
  local weaponData = type(g) == "table" and rawget(g, "WeaponData")
  if type(weaponData) ~= "table" or next(weaponData) == nil then
    return weapons.WeaponLob == true
  end
  for name, equipped in pairs(weapons) do
    if equipped then
      local data = rawget(weaponData, name)
      if type(data) == "table" and rawget(data, "MaxAmmo") ~= nil then return true end
    end
  end
  return false
end

-- Hides weapon-specific HUD gauges whose weapon/aspect is no longer equipped.
local function hideStaleWeaponUIs(g, hero)
  local anchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors
  if not anchors then return end
  local weapons = type(hero) == "table" and type(hero.Weapons) == "table" and hero.Weapons or {}
  local has = type(g.HeroHasTrait) == "function" and g.HeroHasTrait or function() return false end
  if anchors.AmmoIndicatorUI ~= nil and not Part.hasAmmoWeapon(g, weapons) then
    runThreaded(g, g.HideAmmoUI, {})
  end
  local byWeapon = Part.resolveWeaponUiTraits(g)
  for _, spec in ipairs(Part.WEAPON_UI_SPECS) do
    if anchors[spec.anchor] ~= nil then
      local keep = false
      if byWeapon then
        for _, traitName in ipairs(byWeapon[spec.weapon] or {}) do
          if has(traitName) then keep = true; break end
        end
      else
        keep = weapons[spec.weapon] == true
      end
      if not keep then runThreaded(g, g[spec.hide], {}) end
    end
  end
end

-- D096: refreshes the stock combat HUD & trait sidebar after own_config
-- mutates the local hero or enters a new room. Runs ShowCombatUI /
-- UpdateTraitSummary through g.thread because both contain wait/waitUnmodified.
function Part.refreshHud(state, g, weaponChanged)
  if type(g) ~= "table" or g.CurrentHubRoom ~= nil or type(g.HUDScreen) ~= "table" then return false end
  if type(g.CurrentRun) == "table" and g.CurrentRun.SpellCharge == nil then g.CurrentRun.SpellCharge = 0 end
  if type(g.SessionMapState) == "table" then
    g.SessionMapState.BlockSpellCharge = true
    g.SessionMapState.HUDTraitsShown = g.SessionMapState.HUDTraitsShown or {}
  end
  local hero = SeatContext.taskHero(g)
  if weaponChanged then hideStaleWeaponUIs(g, hero) end
  local ok, err
  if type(g.ShowCombatUI) == "function" then
    local hudArgs = { IgnoreLifePips = g.ShowingCombatUI == true }
    ok, err = runThreaded(g, function()
      g.ShowCombatUI("AutoHide", hudArgs)
      -- ShowMoneyUI inside ShowCombatUI reads local GameState.Resources.Money;
      -- clear the sync marker so WalletHud re-applies the seat's authority gold.
      if type(g.HUDScreen) == "table" then g.HUDScreen.H2TMoneySynced = nil end
    end)
  else
    ok = true
    if type(g.ShowTraitUI) == "function" then ok, err = pcall(g.ShowTraitUI, {}) end
    if ok and type(g.UpdateTraitSummary) == "function" then ok, err = runThreaded(g, g.UpdateTraitSummary, {}) end
  end
  if state then
    state.hudRefreshes = (state.hudRefreshes or 0) + 1
    if not ok then
      state.hudRefreshErrors = (state.hudRefreshErrors or 0) + 1
      note(state.errors, "refreshHud: " .. tostring(err))
    end
  end
  return ok
end

-- True when any HUD-visible trait on the local hero lacks an AnchorId on the
-- current HUDScreen (e.g. first frame after a room load or HUD recreate).
function Part.needsHudSync(g)
  if type(g) ~= "table" or g.CurrentHubRoom ~= nil or type(g.HUDScreen) ~= "table" then return false end
  local hero = SeatContext.taskHero(g)
  if type(hero) ~= "table" or type(hero.Traits) ~= "table" then return false end
  local isShown = type(g.IsShownInHUD) == "function" and g.IsShownInHUD or nil
  for _, trait in ipairs(hero.Traits) do
    if type(trait) == "table" and trait.AnchorId == nil and not trait.Hidden then
      if not isShown or isShown(trait) then return true end
    end
  end
  return false
end

-- Rebuilds the local hero of g from cfg. Returns the number of changes.
function Part.apply(state, g, cfg)
  local hero = SeatContext.taskHero(g)
  if type(hero) ~= "table" or type(hero.ObjectId) ~= "number" then return nil, "no local hero" end
  local changes, weaponChanged = 0, false
  local primary = g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons
  local current = Config.primaryWeapon(hero, primary)
  if cfg.w and cfg.w ~= current then
    local data = type(g.WeaponData) == "table" and g.WeaponData[cfg.w]
    if type(data) ~= "table" then
      note(state.errors, "unknown weapon " .. cfg.w)
    else
      local ok, err = pcall(g.EquipPlayerWeapon, data, { SkipPresentation = true, LoadPackages = true })
      if ok then
        state.weapons, changes, weaponChanged = state.weapons + 1, changes + 1, true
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
    local ok, err = pcall(g.RemoveTraitData, hero, trait, { SkipExpire = true })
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
      -- D096: detach Spell PreEquipWeapons during AddTraitToHero so
      -- EquipReferencedWeapons never equips WeaponSpell* locally, then restore
      -- it on the inserted trait so CreateSpellHUD/UpdateSpellActiveStatus read it safely.
      local spellWeapons
      if data.H2TDisplayOnly and data.Slot == "Spell" and data.PreEquipWeapons ~= nil then
        spellWeapons = data.PreEquipWeapons
        data.PreEquipWeapons = nil
      end
      local added = g.AddTraitToHero({ TraitData = data, SkipNewTraitHighlight = true, SkipQuestStatusCheck = true, SkipAddToHUD = true })
      if spellWeapons ~= nil and type(added) == "table" then
        added.PreEquipWeapons = spellWeapons
      end
    end)
    if ok then
      state.added, changes = state.added + 1, changes + 1
    else
      state.failed = state.failed + 1
      note(state.errors, "AddTraitToHero " .. t.n .. ": " .. tostring(err))
    end
  end
  if changes > 0 or Part.needsHudSync(g) then
    Part.refreshHud(state, g, weaponChanged)
  end
  return changes
end

-- The local hero against cfg: "match" or what still differs.
function Part.compare(g, cfg)
  local hero = SeatContext.taskHero(g)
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
  local hero = SeatContext.taskHero(rom.game)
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
  local hero = SeatContext.taskHero(rom.game)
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

function Part.guestHudLine(state, g)
  local hub = type(g) == "table" and g.CurrentHubRoom
  local hubName = type(hub) == "table" and tostring(hub.Name or "table") or (hub ~= nil and tostring(hub) or "none")
  local hud = type(g) == "table" and g.HUDScreen
  local slotted, active = {}, {}
  if type(hud) == "table" then
    for _, comp in pairs(type(hud.SlottedTraitComponents) == "table" and hud.SlottedTraitComponents or {}) do
      local td = type(comp) == "table" and comp.TraitData
      if type(td) == "table" and td.Name then slotted[#slotted + 1] = tostring(td.Name) end
    end
    for _, comp in pairs(type(hud.ActiveTraitComponents) == "table" and hud.ActiveTraitComponents or {}) do
      local td = type(comp) == "table" and comp.TraitData
      if type(td) == "table" and td.Name then active[#active + 1] = tostring(td.Name) end
    end
  end
  table.sort(slotted); table.sort(active)
  local hero = type(g) == "table" and SeatContext.taskHero(g) or nil
  local dead = type(hero) == "table" and hero.IsDead == true
  local visible = type(hero) == "table" and tonumber(hero.VisibleTraitCount) or 0
  return ("guestHud hub=%s dead=%s showing=%s hudScreen=%s slotted=%d:%s active=%d:%s visibleTraits=%d refreshes=%d refreshErrors=%d"):format(
    hubName:gsub("%s", "_"), tostring(dead), tostring(type(g) == "table" and g.ShowingCombatUI == true),
    tostring(type(hud) == "table"),
    #slotted, #slotted > 0 and table.concat(slotted, ",") or "none",
    #active, #active > 0 and table.concat(active, ",") or "none",
    visible, state and state.hudRefreshes or 0, state and state.hudRefreshErrors or 0)
end

function Game:GuestHudLine()
  return Part.guestHudLine(self.ownConfig, rom and rom.game)
end

return Part
