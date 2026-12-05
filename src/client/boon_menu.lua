-- Guest boon / hammer / pom choice menu (D037, D040, D041, D102) and local
-- reward acquisition presentation.
--
-- Driven by snap2 own.boon (state, not a one-shot ev2: reconnect restores it)
-- and own.gr (monotonic grant sequence). Constructs a read-only loot proxy and
-- invokes retail OpenUpgradeChoiceMenu / UpgradeAcquiredPresentation inside
-- coroutine-scoped hooks (client/ui_helper.lua) that suppress local trait,
-- reroll, codex, and checkpoint writes and forward player choice to the
-- authority via `call(choice, op)` (Client:chooseBoon).

local UiHelper = import("client/ui_helper.lua")
local present = UiHelper.present

local BoonMenu = { GROUP = "Combat_Menu" }

function BoonMenu.new()
  return {
    shown = false, op = nil, loot = nil, opts = nil, native = false,
    screen = nil, scope = nil, taskTag = nil,
    ids = {}, buttons = {}, buttonById = {},
    waiterGen = 0, notifyName = nil, gen = 0,
    clicks = 0, created = 0, destroyed = 0, errors = 0,
    lastGrantSeq = nil, grantFxCount = 0, lastGrant = nil,
  }
end

local function restoreLinkedSecondaryWeapons(g)
  if type(g) ~= "table" or type(g.SetWeaponProperty) ~= "function" then return end
  local heroId = type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero.ObjectId
  local linked = type(g.WeaponSetLookups) == "table" and g.WeaponSetLookups.HeroSecondaryWeaponsLinked
  local equipped = type(g.MapState) == "table" and g.MapState.EquippedWeapons
  if type(heroId) ~= "number" or type(linked) ~= "table" or type(equipped) ~= "table" then return end
  for weaponName in pairs(linked) do
    if equipped[weaponName] then
      pcall(g.SetWeaponProperty, { WeaponName = weaponName, DestinationId = heroId, Property = "Enabled", Value = true })
    end
  end
end

local function releaseUpgradeChoiceBlocks(g, screenName)
  if type(g) ~= "table" then return end
  local name = (type(screenName) == "string" and screenName ~= "") and screenName or "UpgradeChoice"
  local sm = type(g.SessionMapState) == "table" and g.SessionMapState or nil
  local stuck = (type(g.ActiveScreens) == "table" and g.ActiveScreens[name] ~= nil)
    or (sm and type(sm.PlayerMoveBlocks) == "table" and sm.PlayerMoveBlocks[name] ~= nil)
  if not stuck and sm and type(sm.PlayerControlBlocks) == "table" then
    for _, flags in pairs(sm.PlayerControlBlocks) do
      if type(flags) == "table" and flags[name] ~= nil then stuck = true; break end
    end
  end
  if stuck then
    if type(g.DisableGamepadCursor) == "function" then pcall(g.DisableGamepadCursor, name) end
    if type(g.UnfreezePlayerUnit) == "function" then pcall(g.UnfreezePlayerUnit, name) end
    if type(g.ActiveScreens) == "table" then g.ActiveScreens[name] = nil end
    if type(g.ShowCombatUI) == "function" then pcall(g.ShowCombatUI, name) end
  end
  restoreLinkedSecondaryWeapons(g)
end

local function closeNativeScreen(state, g, screen)
  screen = screen or state.screen
  if type(screen) ~= "table" then return end
  state.screen = nil
  screen.KeepOpen = false
  local ids = {}
  for _, comp in pairs(type(screen.Components) == "table" and screen.Components or {}) do
    local id = type(comp) == "table" and comp.Id or comp
    if type(id) == "number" and id > 0 then ids[#ids + 1] = id end
  end
  if type(g.killTaggedThreads) == "function" then pcall(g.killTaggedThreads, "RarifyPulse") end
  if type(g.OnScreenCloseStarted) == "function" then pcall(g.OnScreenCloseStarted, screen) end
  -- Synchronous teardown: never call yielding retail CloseScreen (waitUnmodified(0.2)),
  -- which gets killed by BoonMenu.clear on fast localhost grants before OnScreenCloseFinished
  -- / UnfreezePlayerUnit("UpgradeChoice") can run, permanently freezing local Move & Combat!
  if type(g.HideTopMenuScreenTooltips) == "function" then pcall(g.HideTopMenuScreenTooltips, {}) end
  if #ids > 0 then
    if type(g.Destroy) == "function" then
      pcall(g.Destroy, { Ids = ids })
      state.destroyed = state.destroyed + #ids
    else
      for _, id in ipairs(ids) do
        if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
      end
    end
    if type(g.ClearUseTarget) == "function" then pcall(g.ClearUseTarget, {}) end
  end
  if type(g.AltAspectRatioFramesHide) == "function" then pcall(g.AltAspectRatioFramesHide) end
  restoreLinkedSecondaryWeapons(g)
  if type(g.OnScreenCloseFinished) == "function" then pcall(g.OnScreenCloseFinished, screen) end
  if type(g.ShowCombatUI) == "function" then pcall(g.ShowCombatUI, screen.Name or "UpgradeChoice") end
  if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.ChoiceScreen == screen then
    g.ScreenAnchors.ChoiceScreen = nil
  end
end

function BoonMenu.clear(state, g)
  local screenName = type(state.screen) == "table" and state.screen.Name or "UpgradeChoice"
  UiHelper.cancelWaiter(state, g)
  if state.scope then
    UiHelper.cancelScope(g, state.scope)
    state.scope = nil
  end
  if state.taskTag and type(g) == "table" and type(g.killTaggedThreads) == "function" then
    pcall(g.killTaggedThreads, state.taskTag)
  end
  state.taskTag = nil
  if type(g) == "table" then
    closeNativeScreen(state, g, state.screen)
    releaseUpgradeChoiceBlocks(g, screenName)
    for _, id in pairs(state.ids or {}) do
      if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
    end
  end
  state.ids, state.buttons, state.buttonById = {}, {}, {}
  state.shown, state.native, state.op, state.loot, state.opts = false, false, nil, nil, nil
end

function BoonMenu.isOpen(state)
  return state ~= nil and state.shown == true
end

-- Click handler shared by stock selection hook, mock waiter, and tests (D037).
function BoonMenu.click(state, index, call)
  local opts = state and state.opts
  local opt = opts and opts[index]
  if not opt or type(call) ~= "function" then return nil, "no boon option" end
  state.clicks = (state.clicks or 0) + 1
  state.lastClick = opt.n
  return call(opt.n, state.op)
end

-- Builds a read-only proxy loot table from g.LootData[boon.loot] + snap2 opts.
function BoonMenu.buildLootProxy(g, boon)
  local base = type(g) == "table" and type(g.LootData) == "table" and g.LootData[boon.loot] or nil
  local options = {}
  for i, opt in ipairs(boon.opts or {}) do
    options[i] = {
      ItemName = opt.n,
      Type = "Trait",
      Rarity = opt.r or "Common",
      StackNum = opt.l,
      TraitToReplace = opt.rep,
    }
  end
  return UiHelper.readOnlyProxy(base, {
    Name = boon.loot,
    ObjectId = -1,
    DestroyOnPickup = false,
    StackOnly = boon.stack == true,
    StackNum = 1,
    BlockReroll = true,
    UpgradeOptions = options,
  })
end

local function signature(boon)
  if not boon then return nil end
  local parts = { boon.op, boon.loot, tostring(boon.stack == true) }
  for _, o in ipairs(boon.opts or {}) do
    parts[#parts + 1] = ("%s:%s:%s:%s"):format(o.n, tostring(o.r or ""), tostring(o.l or ""), tostring(o.rep or ""))
  end
  return table.concat(parts, "|")
end

local function trackId(state, id)
  if type(id) == "table" and type(id.Id) == "number" then id = id.Id end
  if type(id) == "number" and id > 0 then
    state.ids[#state.ids + 1] = id
    state.created = state.created + 1
  end
end

local function openNative(state, g, boon, call)
  local lootProxy = BoonMenu.buildLootProxy(g, boon)
  state.gen = (state.gen or 0) + 1
  local tag = "H2TBoonMenu#" .. state.gen
  state.taskTag = tag
  state.buttons, state.buttonById = {}, {}

  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.GameState.Flags = type(g.GameState.Flags) == "table" and g.GameState.Flags or {}
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  g.MapState = type(g.MapState) == "table" and g.MapState or {}
  g.MapState.EquippedWeapons = type(g.MapState.EquippedWeapons) == "table" and g.MapState.EquippedWeapons or {}
  local savedSeenUnity = g.GameState.Flags.SeenUnityBoons
  local savedSeenElem = g.GameState.Flags.SeenElementalIcons
  -- Prevent first-time unity/elemental tutorial popups and GameState.Flags writes.
  g.GameState.Flags.SeenUnityBoons = true
  g.GameState.Flags.SeenElementalIcons = true

  local scope
  local function waitGuard(nextFn, dur, t, persist, ...)
    if scope.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
    local res = table.pack(nextFn(dur, t or tag, persist, ...))
    if scope.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
    return table.unpack(res, 1, res.n)
  end

  local overrides = {
    -- Zero persistence / zero platform / zero gameplay mutations (D040).
    InvalidateCheckpoint = false,
    RequestSave = false,
    SaveCheckpoint = false,
    Save = false,
    ValidateCheckpoint = false,
    SetConfigOption = UiHelper.safeSetConfigOption(g),
    RandomSynchronize = false,
    SetTraitsOnLoot = false,
    CalcNumLootChoices = function() return #(lootProxy.UpgradeOptions or {}) end,
    OpenElementalPromptScreen = false,
    ElementalIconsUnlockedPresentation = false,
    FirstUnityBoonPresentation = false,
    AddTraitToHero = false,
    RemoveWeaponTrait = false,
    IncreaseTraitLevel = false,
    LogUpgradeChoice = false,
    CheckCodexUnlock = false,
    CheckAndAddOlympianDuo = false,
    CheckNewTraitManaReserveShrineUpgrade = false,
    UseHeroTraitsWithValue = false,
    RemoveTraitData = false,
    CreateLoot = false,
    GiveLoot = false,
    SpawnRoomReward = false,
    CheckObjectiveSet = false,
    DoubleBoonPresentation = false,
    DoubleRewardPresentation = false,
    UpgradeAcquiredPresentation = false,
    SetPlayerInvulnerable = false,
    SetPlayerVulnerable = false,
    RerollBoonLoot = false,
    AttemptPanelReroll = false,
    wait = waitGuard,
    waitUnmodified = waitGuard,
    waitUntil = waitGuard,
    CreateScreenObstacle = function(nextFn, args, ...)
      local id = nextFn(args, ...)
      trackId(state, id)
      return id
    end,
    CreateScreenComponent = function(nextFn, args, ...)
      local res = nextFn(args, ...)
      trackId(state, res)
      return res
    end,
    SpawnObstacle = function(nextFn, args, ...)
      if type(args) == "table" and args.H2TView == nil then args.H2TView = true end
      local id = nextFn(args, ...)
      trackId(state, id)
      return id
    end,
    OnScreenOpened = function(nextFn, screen, ...)
      state.screen = screen
      return nextFn(screen, ...)
    end,
    CreateUpgradeChoiceButton = function(nextFn, screen, lootData, itemIndex, itemData, args, ...)
      local btn = nextFn(screen, lootData, itemIndex, itemData, args, ...)
      if type(btn) == "table" and type(btn.Id) == "number" then
        state.buttons[itemIndex] = { id = btn.Id, index = itemIndex, name = itemData.ItemName, rarity = itemData.Rarity }
        state.buttonById[btn.Id] = itemIndex
      end
      return btn
    end,
    HandleUpgradeChoiceSelection = function(_, screen, button)
      if scope.cancelled then return nil end
      local choiceName = (type(button) == "table" and type(button.Data) == "table" and button.Data.Name)
        or (type(button) == "table" and button.UpgradeName)
        or (type(button) == "table" and button.Index and state.opts and state.opts[button.Index] and state.opts[button.Index].n)
      if choiceName and type(call) == "function" then
        if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/HeatRewardDrop" }) end
        state.clicks = (state.clicks or 0) + 1
        state.lastClick = choiceName
        call(choiceName, state.op)
      end
      if type(screen) == "table" then screen.KeepOpen = false end
      closeNativeScreen(state, g, screen)
      return nil
    end,
    CloseUpgradeChoiceScreen = function(_, screen)
      closeNativeScreen(state, g, screen)
      return nil
    end,
  }

  scope = UiHelper.newScope(overrides)
  state.scope = scope
  state.shown, state.native = true, true

  UiHelper.spawnScoped(g, scope, function()
    g.OpenUpgradeChoiceMenu(lootProxy, {})
  end, function(ok, err)
    g.GameState.Flags.SeenUnityBoons = savedSeenUnity
    g.GameState.Flags.SeenElementalIcons = savedSeenElem
    if state.scope == scope then state.scope = nil end
    if not ok and err ~= UiHelper.CANCEL_SENTINEL then
      state.errors, state.error = state.errors + 1, tostring(err)
      state.shown = false
    end
  end)
end

-- Minimal crash-free fallback for offline Lua mocks lacking OpenUpgradeChoiceMenu.
local function openMockFallback(state, g, boon, call)
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    return
  end
  local cx = UiHelper.center(g)
  state.buttons, state.buttonById = {}, {}
  local ids = {}
  for index, opt in ipairs(boon.opts or {}) do
    local btnId = g.CreateScreenObstacle({ Name = "BoonSlotBase", Group = BoonMenu.GROUP, X = cx, Y = 320 + (index - 1) * 160, H2TView = true })
    if present(g, btnId) then
      state.ids["btn" .. index] = btnId
      state.created = state.created + 1
      if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = btnId }) end
      g.CreateTextBox({ Id = btnId, Text = opt.n, Group = BoonMenu.GROUP })
      state.buttons[index] = { id = btnId, index = index, name = opt.n, rarity = opt.r }
      state.buttonById[btnId] = index
      ids[#ids + 1] = btnId
    end
  end
  state.shown, state.native = #state.buttons > 0, false
  if state.shown and type(call) == "function" then
    UiHelper.startButtonWaiter(state, g, {
      ids = ids,
      prefix = "H2TBoonMenu#",
      isAlive = function() return state.shown end,
      onHit = function(hit)
        local idx = hit and state.buttonById[hit]
        if idx then
          if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/HeatRewardDrop", Id = hit }) end
          BoonMenu.click(state, idx, call)
          return true
        end
      end,
    })
  end
end

-- Once per frame with view.ownBoon (nil when closed) and view.chooseBoon.
function BoonMenu.update(state, g, boon, call, inst)
  if state.inst ~= inst then
    BoonMenu.clear(state, g)
    state.inst, state.sig = inst, nil
  end
  if not boon or type(boon.opts) ~= "table" or #boon.opts == 0 then
    if state.shown or state.scope ~= nil or next(state.ids) ~= nil then BoonMenu.clear(state, g) end
    state.sig = nil
    return
  end
  local sig = signature(boon)
  if state.sig == sig and state.shown then return end
  BoonMenu.clear(state, g)
  state.op, state.loot, state.opts, state.sig = boon.op, boon.loot, boon.opts, sig
  if type(g.OpenUpgradeChoiceMenu) == "function" then
    local ok, err = pcall(openNative, state, g, boon, call)
    if not ok then
      state.errors, state.error = state.errors + 1, tostring(err)
      state.shown = false
    end
  else
    local ok, err = pcall(openMockFallback, state, g, boon, call)
    if not ok then
      state.errors, state.error = state.errors + 1, tostring(err)
      state.shown = false
    end
  end
end

-- Local reward acquisition presentation via retail UpgradeAcquiredPresentation
-- under coroutine-scoped hooks (D040: no persistence / no duplicate VO).
function BoonMenu.updateGrant(state, g, grant, heroId, initial)
  if type(grant) ~= "table" or type(grant.seq) ~= "number" then return false end
  if state.lastGrantSeq == nil then
    if initial then
      state.lastGrantSeq = grant.seq
      return false
    end
    state.lastGrantSeq = 0
  end
  if grant.seq <= state.lastGrantSeq then return false end
  state.lastGrantSeq = grant.seq
  state.lastGrant = { seq = grant.seq, loot = grant.loot, n = grant.n }
  state.grantFxCount = (state.grantFxCount or 0) + 1

  local lootBase = type(g.LootData) == "table" and g.LootData[grant.loot] or nil
  local lootProxy = UiHelper.readOnlyProxy(lootBase, { Name = grant.loot })

  if type(g.UpgradeAcquiredPresentation) == "function" then
    local addedHeroVo = g.HeroVoiceLines == nil
    local addedGlobalVo = g.GlobalVoiceLines == nil
    if addedHeroVo then g.HeroVoiceLines = {} end
    if addedGlobalVo then g.GlobalVoiceLines = {} end
    local scope = UiHelper.newScope({
      PlayFirstEligibleVoiceLines = false,
      PlayVoiceLines = false,
      RequestSave = false,
      SaveCheckpoint = false,
      InvalidateCheckpoint = false,
    })
    UiHelper.spawnScoped(g, scope, function()
      g.UpgradeAcquiredPresentation({ Source = lootProxy }, lootProxy)
    end, function(ok, err)
      if addedHeroVo then g.HeroVoiceLines = nil end
      if addedGlobalVo then g.GlobalVoiceLines = nil end
      if not ok and err ~= UiHelper.CANCEL_SENTINEL then
        state.errors, state.error = state.errors + 1, tostring(err)
      end
    end)
    return true
  end

  -- Minimal offline mock path when UpgradeAcquiredPresentation is absent.
  local ok, err = pcall(function()
    if type(g.PlaySound) == "function" then
      pcall(g.PlaySound, { Name = lootProxy.ConfirmSound or "/SFX/Menu Sounds/GodBoonChoiceConfirm" })
    end
    if type(g.ShakeScreen) == "function" then
      pcall(g.ShakeScreen, { Speed = 1000, Distance = 2, Duration = 0.3 })
    end
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  return true
end

function BoonMenu.lines(state, g, lines)
  local alive = 0
  for _, id in pairs(state and state.ids or {}) do if present(g, id) then alive = alive + 1 end end
  local opts = {}
  for _, o in ipairs(state and state.opts or {}) do opts[#opts + 1] = o.n .. (o.r and (":" .. o.r) or "") end
  local lg = state and state.lastGrant
  lines[#lines + 1] = ("boonMenu shown=%s op=%s loot=%s opts=%s buttons=%d alive=%d clicks=%d grantFx=%d lastGrant=%s created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), tostring(state and state.op or "none"),
    tostring(state and state.loot or "none"), #opts > 0 and table.concat(opts, ",") or "none",
    state and #(state.buttons or {}) or 0, alive, state and state.clicks or 0,
    state and state.grantFxCount or 0,
    lg and ("%d:%s:%s"):format(lg.seq, tostring(lg.loot), tostring(lg.n or "none")) or "none",
    state and state.created or 0, state and state.destroyed or 0, state and state.errors or 0,
    state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
end

return BoonMenu
