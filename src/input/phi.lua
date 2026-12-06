-- src/input/phi.lua
-- D137 v0.2.0 Layer-1 Pure Device/Strategy Translation Layer (Φ).
--
-- Hard architectural gates (§1.2, §2.1–2.3, §6.3, §8.3):
--   1. ZERO reads of authoritative or stock game state S / u (GameState, CurrentRun, MapState).
--   2. ZERO source tags (`human`/`ai`/`mouse`/`pad`/`aiLocked`/`human-native`/`needsLocalPad`)
--      and ZERO hardware button bitmasks (`Attack1/2/3`, `buttons`, `taps`) in emitted `Intent`.
--   3. Complete containment of all 11 Leaf-1 peripheral primitives and 74 retail Leaf-1 control
--      hook sites (§6.3): Predictor P_p and Authority T_mp never touch Leaf-1 APIs.
--   4. Cross-device SprintAutoHold normalization (Astra R5-03): local SprintAutoHold preference
--      is resolved inside Φ into source-agnostic `sprintIntent` -> E_ATK_LOCOMOTION_END + E_HOLD("sprint").
--   5. Market trade decoupling (Astra R5-02): selection state lives inside the Φ adapter and
--      emits explicit `hub_claim` market_trade (`buy` | `sell_one` | `sell_all`, `itemKey`, `slotIdx?`),
--      bypassing mouse hover `screen.SelectedItem`.

local Phi = {}

local atan2 = math.atan2 or math.atan
local floor = math.floor
local abs = math.abs
local sqrt = math.sqrt
local cos = math.cos
local sin = math.sin
local rad = math.rad
local deg = math.deg

Phi.DEADZONE = 0.05

-- Canonical semantic hold channels (matches Messages.HOLD_CHANNELS)
Phi.HOLD_CHANNELS = { "cast", "use", "sprint", "hex", "block", "exorcismL", "exorcismR" }
Phi.HOLD_CHANNEL_SET = {}
for _, ch in ipairs(Phi.HOLD_CHANNELS) do
  Phi.HOLD_CHANNEL_SET[ch] = true
end

-- Exact 11 Leaf-1 peripheral primitives enclosed exclusively in Layer-1 Φ (§8.3)
Phi.LEAF1_PRIMITIVES = {
  "GetAutoLockId",
  "GetConfigOptionValue",
  "GetCursorScreenLocation",
  "GetCursorWorldLocation",
  "IsControlDown",
  "NotifyOnControlPressed",
  "NotifyOnControlReleased",
  "NotifyOnInteract",
  "NotifyOnInteractOrControlPressed",
  "NotifyOnPlayerInput",
  "Rumble",
}
Phi.LEAF1_SET = {}
for _, name in ipairs(Phi.LEAF1_PRIMITIVES) do
  Phi.LEAF1_SET[name] = true
end

-- Complete declarative mapping of all 74 retail Leaf-1 control hook sites (§6.3)
-- Sum of counts: 1 + 5 + 5 + 16 + 4 + 3 + 3 + 20 + 13 + 4 = 74.
Phi.LEAF1_HOOK_COVERAGE = {
  {
    id = "combat_trigger_release",
    count = 1,
    retailSites = { "Content/Scripts/CombatLogic.lua:83" },
    boundary = "E_ATK_RELEASE",
  },
  {
    id = "self_cast_hold",
    count = 5,
    retailSites = {
      "Content/Scripts/PowersLogic.lua:1537",
      "Content/Scripts/PowersLogic.lua:1541",
      "Content/Scripts/PowersLogic.lua:1677",
      "Content/Scripts/PowersLogic.lua:2973",
      "Content/Scripts/MetaUpgradeLogic.lua:460",
    },
    boundary = "E_HOLD(cast)",
  },
  {
    id = "spell_laser_aim_hold",
    count = 5,
    retailSites = {
      "Content/Scripts/SpellLogic.lua:1865",
      "Content/Scripts/SpellLogic.lua:1953",
      "Content/Scripts/SpellLogic.lua:1954",
      "Content/Scripts/SpellLogic.lua:1957",
      "Content/Scripts/SpellLogic.lua:1958",
    },
    boundary = "E_HOLD(hex)+E_AIM_TARGET",
  },
  {
    id = "weapon_sprint_autolock_early_window",
    count = 16,
    retailSites = {
      "Content/Scripts/WeaponLogic.lua:126",
      "Content/Scripts/WeaponLogic.lua:143",
      "Content/Scripts/WeaponLogic.lua:146",
      "Content/Scripts/WeaponLogic.lua:185",
      "Content/Scripts/WeaponLogic.lua:190",
      "Content/Scripts/WeaponLogic.lua:209",
      "Content/Scripts/WeaponLogic.lua:217",
      "Content/Scripts/WeaponLogic.lua:226",
      "Content/Scripts/WeaponLogic.lua:308",
      "Content/Scripts/WeaponLogic.lua:482",
      "Content/Scripts/WeaponLogic.lua:493",
      "Content/Scripts/WeaponLogic.lua:1670",
      "Content/Scripts/WeaponLogic.lua:1694",
      "Content/Scripts/WeaponLogic.lua:2018",
      "Content/Scripts/WeaponLogic.lua:2266",
      "Content/Scripts/PowersLogic.lua:5327",
    },
    boundary = "E_HOLD(sprint)+E_ATK_EARLY_WINDOW+E_ATK_LOCOMOTION_END+E_ATK_RELEASE+E_ATK_FIRE(markedTargetKeys)",
  },
  {
    id = "harvest_minigame_holds",
    count = 4,
    retailSites = {
      "Content/Scripts/HarvestLogic.lua:638",
      "Content/Scripts/HarvestLogic.lua:905",
      "Content/Scripts/HarvestLogic.lua:906",
      "Content/Scripts/HarvestLogic.lua:1136",
    },
    boundary = "E_HOLD(use|exorcismL|exorcismR)+E_INTERACT_RESULT",
  },
  {
    id = "gift_reroll_special_interact",
    count = 3,
    retailSites = {
      "Content/Scripts/GiftLogic.lua:1",
      "Content/Scripts/GiftLogic.lua:52",
      "Content/Scripts/GiftLogic.lua:79",
    },
    boundary = "E_INTERACT",
  },
  {
    id = "narrative_advance_choice",
    count = 3,
    retailSites = {
      "Content/Scripts/NarrativeLogic.lua:986",
      "Content/Scripts/NarrativeLogic.lua:992",
      "Content/Scripts/NarrativeLogic.lua:993",
    },
    boundary = "E_TALK",
  },
  {
    id = "local_ui_menus_and_hover",
    count = 20,
    retailSites = {
      "Content/Scripts/UILogic.lua:233",
      "Content/Scripts/UILogic.lua:237",
      "Content/Scripts/UILogic.lua:532",
      "Content/Scripts/UILogic.lua:899",
      "Content/Scripts/UILogic.lua:910",
      "Content/Scripts/MetaUpgradeCardScreenLogic.lua:197",
      "Content/Scripts/MetaUpgradeCardScreenLogic.lua:1385",
      "Content/Scripts/MetaUpgradeCardScreenLogic.lua:1622",
      "Content/Scripts/MetaUpgradeCardScreenLogic.lua:1821",
      "Content/Scripts/MetaUpgradeCardUpgradeScreenLogic.lua:389",
      "Content/Scripts/ResourceLogic.lua:177",
      "Content/Scripts/ResourceLogic.lua:1096",
      "Content/Scripts/ResourceLogic.lua:1099",
      "Content/Scripts/ResourceLogic.lua:1102",
      "Content/Scripts/ResourceLogic.lua:1104",
      "Content/Scripts/CodexLogic.lua:166",
      "Content/Scripts/TraitTrayLogic.lua:1",
      "Content/Scripts/TraitTrayLogic.lua:23",
      "Content/Scripts/HUDLogic.lua:91",
      "Content/Scripts/UpgradeChoiceLogic.lua:1325",
    },
    boundary = "E_BOON_CHOOSE+E_SHOP_OP+E_HUB_CLAIM",
  },
  {
    id = "visual_input_hints_zero_block",
    count = 13,
    retailSites = {
      "Content/Scripts/DeathLoopLogic.lua:281",
      "Content/Scripts/RoomPresentation.lua:801",
      "Content/Scripts/RoomPresentation.lua:3371",
      "Content/Scripts/CombatLogic.lua:4858",
      "Content/Scripts/FlashbackPresentation.lua:274",
      "Content/Scripts/HubPresentation.lua:240",
      "Content/Scripts/HubPresentation.lua:4826",
      "Content/Scripts/HubPresentation.lua:4969",
      "Content/Scripts/PresentationBiomeN.lua:463",
      "Content/Scripts/PresentationBiomeQ.lua:1552",
      "Content/Scripts/SpellPresentation.lua:326",
      "Content/Scripts/UIPresentation.lua:373",
      "Content/Scripts/UIPresentation.lua:382",
    },
    boundary = "LAYER3_ZERO_BLOCK|E_ATK_FIRE(WeaponBlink)",
  },
  {
    id = "dev_debug_non_production",
    count = 4,
    retailSites = {
      "Content/Scripts/Debug.lua:358",
      "Content/Scripts/TestPerf.lua:108",
      "Content/Scripts/TestPerf.lua:114",
      "Content/Scripts/TestPerf.lua:122",
    },
    boundary = "NONE_NON_PRODUCTION",
  },
}

-- Forbidden source/hardware keys that must NEVER appear in any Intent table.
Phi.FORBIDDEN_INTENT_KEYS = {
  source = true,
  inputSource = true,
  device = true,
  deviceKind = true,
  useMouse = true,
  UseMouse = true,
  sprintAutoHold = true,
  SprintAutoHold = true,
  SprintAutoHoldDetected = true,
  aiLocked = true,
  needsLocalPad = true,
  humanNative = true,
  buttons = true,
  taps = true,
  Attack1 = true,
  Attack2 = true,
  Attack3 = true,
  Rush = true,
  Shout = true,
  moveX = true,
  moveY = true,
  aimX = true,
  aimY = true,
}

-- Semantic CLI token aliases (zero numeric bitmasks)
Phi.SEMANTIC_TOKENS = {
  attack = "attack",
  primary = "attack",
  special = "special",
  cast = "cast",
  dash = "dash",
  blink = "dash",
  sprint = "sprint",
  hex = "hex",
  interact = "interact",
  use = "interact",
  gift = "gift",
  reroll = "reroll",
  special_interact = "special_interact",
  block = "block",
  exorcism_l = "exorcismL",
  exorcism_r = "exorcismR",
  exorcismL = "exorcismL",
  exorcismR = "exorcismR",
  release = "release",
  cancel = "cancel",
}

-- ---- Pure Geometry Helpers (replaces legacy hack/aim.lua math) ------------

function Phi.finite(v)
  return type(v) == "number" and v == v and abs(v) < math.huge
end

local function round6(v)
  local s = floor(v * 1000000 + 0.5) / 1000000
  return s == 0 and 0 or s
end

-- Stock world angle (degrees in [0, 360), 0 = +x, 90 = up / -y).
function Phi.angleFromVector(dx, dy)
  dx, dy = dx or 0, dy or 0
  if not Phi.finite(dx) or not Phi.finite(dy) then
    return nil, "vector is not finite"
  end
  if dx == 0 and dy == 0 then
    return nil
  end
  if dx * dx + dy * dy < Phi.DEADZONE * Phi.DEADZONE then
    return nil, "vector shorter than deadzone"
  end
  return round6(deg(atan2(-dy, dx)) % 360)
end

-- Unit direction vector (ux, uy) in stock world frame from degrees.
function Phi.vectorFromAngle(degrees)
  if not Phi.finite(degrees) then
    return nil
  end
  local r = rad(degrees)
  return round6(cos(r)), round6(-sin(r))
end

-- Smallest unsigned angular distance in degrees [0, 180].
function Phi.angleDiff(a, b)
  if not Phi.finite(a) or not Phi.finite(b) then
    return 0
  end
  return abs((a - b + 180) % 360 - 180)
end

-- Clamps desired movement vector to unit disk [-1, 1] with deadzone.
function Phi.normalizeMove(mx, my)
  mx = Phi.finite(mx) and mx or 0
  my = Phi.finite(my) and my or 0
  local magSq = mx * mx + my * my
  if magSq < Phi.DEADZONE * Phi.DEADZONE then
    return 0, 0
  end
  local mag = sqrt(magSq)
  if mag > 1 then
    mx, my = mx / mag, my / mag
  end
  return round6(mx), round6(my)
end

local function copyU32List(list)
  if type(list) ~= "table" or #list == 0 then return nil end
  local out = {}
  for i = 1, #list do
    local v = list[i]
    if type(v) == "number" and v >= 0 and v % 1 == 0 then
      out[#out + 1] = v
    end
  end
  return #out > 0 and out or nil
end

local function copyVec2(pt)
  if type(pt) ~= "table" then return nil end
  local x = pt.x or pt.X
  local y = pt.y or pt.Y
  if Phi.finite(x) and Phi.finite(y) then
    return { x = round6(x), y = round6(y) }
  end
  return nil
end

-- ---- Adapter Lifecycle (Local Preferences & UI Selection) -----------------

function Phi.newAdapter(opts)
  opts = type(opts) == "table" and opts or {}
  return {
    prefs = {
      sprintAutoHold = opts.sprintAutoHold == true,
      sprintAutoHoldDetected = opts.sprintAutoHoldDetected == true,
      useMouse = opts.useMouse == true,
    },
    uiSelection = {
      marketItemKey = nil,
      marketSlotIdx = nil,
    },
    sprintActive = false,
    sprintContinueReason = nil,
    prevPressed = {
      attack = false,
      special = false,
      cast = false,
      dash = false,
      hex = false,
      interact = false,
      gift = false,
      reroll = false,
      specialInteract = false,
      block = false,
    },
  }
end

function Phi.setSprintAutoHold(adapter, enabled, detected)
  if type(adapter) ~= "table" then return end
  adapter.prefs = adapter.prefs or {}
  adapter.prefs.sprintAutoHold = enabled == true
  if detected ~= nil then
    adapter.prefs.sprintAutoHoldDetected = detected == true
  end
end

-- Astra R5-02: Market item selection lives strictly inside Layer-1 Φ adapter,
-- never reading/writing retail hover UI `screen.SelectedItem` in Layer 2.
function Phi.selectMarketItem(adapter, itemKey, slotIdx)
  if type(adapter) ~= "table" then return nil, "invalid_adapter" end
  if type(itemKey) ~= "string" or itemKey == "" then
    adapter.uiSelection.marketItemKey = nil
    adapter.uiSelection.marketSlotIdx = nil
    return true
  end
  adapter.uiSelection.marketItemKey = itemKey
  adapter.uiSelection.marketSlotIdx = type(slotIdx) == "number" and floor(slotIdx) or nil
  return true
end

function Phi.marketTradeAction(adapter, mode, itemKey, slotIdx)
  if mode ~= "buy" and mode ~= "sell_one" and mode ~= "sell_all" then
    return nil, "invalid_market_trade_mode"
  end
  local key = itemKey or (type(adapter) == "table" and adapter.uiSelection and adapter.uiSelection.marketItemKey) or nil
  local slot = slotIdx
  if slot == nil and type(adapter) == "table" and adapter.uiSelection and key == adapter.uiSelection.marketItemKey then
    slot = adapter.uiSelection.marketSlotIdx
  end
  if type(key) ~= "string" or key == "" then
    return nil, "missing_market_item_key"
  end
  return {
    kind = "hub_claim",
    payload = {
      kind = "market_trade",
      mode = mode,
      itemKey = key,
      slotIdx = type(slot) == "number" and floor(slot) or nil,
    },
  }
end

-- ---- Astra R5-03: SprintAutoHold Cross-Device Source Normalization --------

-- Resolves local SprintAutoHold preference + dash hold + movement + cancel state
-- inside Layer 1 into purely source-agnostic sprint continuation semantics.
-- Neither `SprintAutoHold` nor device kind ever crosses into Predictor/Authority.
function Phi.normalizeSprintTransition(adapter, spec)
  spec = type(spec) == "table" and spec or {}
  local autoHold = type(adapter) == "table" and type(adapter.prefs) == "table" and adapter.prefs.sprintAutoHold == true
  local dashHeld = spec.dashHeld == true
  local moveActive = spec.moveActive == true
  local canceledByAction = spec.canceledByAction == true
  local blocked = spec.blocked == true
  local blinkEnded = spec.blinkEnded == true

  local out = {
    locomotionEnd = nil,
    holdSprint = nil,
    sprintActive = adapter and adapter.sprintActive == true or false,
  }

  if blinkEnded then
    if canceledByAction then
      if adapter then
        adapter.sprintActive = false
        adapter.sprintContinueReason = nil
      end
      out.sprintActive = false
      out.locomotionEnd = {
        blocked = blocked,
        continueSprint = false,
        canceled = true,
      }
      out.holdSprint = {
        pressed = false,
        reason = "sprint_cancel",
      }
      return out
    end

    if dashHeld or (autoHold and moveActive) then
      local reason = dashHeld and "manual" or "auto_continue"
      if adapter then
        adapter.sprintActive = true
        adapter.sprintContinueReason = reason
      end
      out.sprintActive = true
      out.locomotionEnd = {
        blocked = blocked,
        continueSprint = true,
        canceled = false,
      }
      out.holdSprint = {
        pressed = true,
        reason = reason,
      }
      return out
    end

    local wasActive = adapter and adapter.sprintActive == true
    if adapter then
      adapter.sprintActive = false
      adapter.sprintContinueReason = nil
    end
    out.sprintActive = false
    out.locomotionEnd = {
      blocked = blocked,
      continueSprint = false,
      canceled = false,
    }
    if wasActive then
      out.holdSprint = {
        pressed = false,
        reason = "manual",
      }
    end
    return out
  end

  -- Ongoing sprint maintenance / termination after blink already ended
  if adapter and adapter.sprintActive then
    if canceledByAction then
      adapter.sprintActive = false
      adapter.sprintContinueReason = nil
      out.sprintActive = false
      out.holdSprint = {
        pressed = false,
        reason = "sprint_cancel",
      }
    elseif adapter.sprintContinueReason == "manual" and not dashHeld then
      adapter.sprintActive = false
      adapter.sprintContinueReason = nil
      out.sprintActive = false
      out.holdSprint = {
        pressed = false,
        reason = "manual",
      }
    elseif adapter.sprintContinueReason == "auto_continue" and not moveActive then
      adapter.sprintActive = false
      adapter.sprintContinueReason = nil
      out.sprintActive = false
      out.holdSprint = {
        pressed = false,
        reason = "auto_continue",
      }
    end
  end

  return out
end

-- ---- Canonical Source-Agnostic Intent Constructor & Validator -------------

local function emptyHolds()
  return {
    cast = false,
    use = false,
    sprint = false,
    hex = false,
    block = false,
    exorcismL = false,
    exorcismR = false,
  }
end

function Phi.empty()
  return {
    move = { x = 0, y = 0 },
    aimAngle = nil,
    aimPoint = nil,
    markedTargetKeys = nil,
    targetStack = nil,
    holds = emptyHolds(),
    actions = {},
    sprintTransition = nil,
  }
end
Phi.fromNone = Phi.empty

-- Validates that an Intent table has zero source tags and zero hardware bitmasks.
function Phi.validateIntent(intent)
  if type(intent) ~= "table" then return false, "intent_not_table" end
  for k in pairs(intent) do
    if Phi.FORBIDDEN_INTENT_KEYS[k] then
      return false, "forbidden_key:" .. tostring(k)
    end
  end
  if type(intent.move) ~= "table" or not Phi.finite(intent.move.x) or not Phi.finite(intent.move.y) then
    return false, "invalid_move"
  end
  if intent.move.x * intent.move.x + intent.move.y * intent.move.y > 1.0001 then
    return false, "move_exceeds_unit"
  end
  if intent.aimAngle ~= nil and not Phi.finite(intent.aimAngle) then
    return false, "invalid_aimAngle"
  end
  if intent.aimPoint ~= nil then
    if type(intent.aimPoint) ~= "table" or not Phi.finite(intent.aimPoint.x) or not Phi.finite(intent.aimPoint.y) then
      return false, "invalid_aimPoint"
    end
  end
  if type(intent.holds) ~= "table" then
    return false, "invalid_holds"
  end
  for k, v in pairs(intent.holds) do
    if not Phi.HOLD_CHANNEL_SET[k] or type(v) ~= "boolean" then
      return false, "invalid_hold_channel:" .. tostring(k)
    end
  end
  if type(intent.actions) ~= "table" then
    return false, "invalid_actions"
  end
  for i = 1, #intent.actions do
    local act = intent.actions[i]
    if type(act) ~= "table" or type(act.kind) ~= "string" then
      return false, "invalid_action_entry"
    end
    for k in pairs(act) do
      if Phi.FORBIDDEN_INTENT_KEYS[k] then
        return false, "forbidden_action_key:" .. tostring(k)
      end
    end
  end
  return true
end

-- Internal canonical builder shared by ALL 4 active input sources so that
-- identical semantic state ALWAYS produces field-for-field identical Intent.
local function buildCanonicalIntent(adapter, raw)
  raw = type(raw) == "table" and raw or {}
  local mx, my = Phi.normalizeMove(raw.moveX, raw.moveY)
  local moveActive = (mx ~= 0 or my ~= 0)

  local aimPoint = copyVec2(raw.aimPoint)
  local aimAngle = nil
  if Phi.finite(raw.aimAngle) then
    aimAngle = round6(raw.aimAngle % 360)
  elseif Phi.finite(raw.aimDirX) or Phi.finite(raw.aimDirY) then
    aimAngle = Phi.angleFromVector(raw.aimDirX or 0, raw.aimDirY or 0)
  elseif aimPoint and type(raw.heroPos) == "table" and Phi.finite(raw.heroPos.x) and Phi.finite(raw.heroPos.y) then
    aimAngle = Phi.angleFromVector(aimPoint.x - raw.heroPos.x, aimPoint.y - raw.heroPos.y)
  end

  local holds = emptyHolds()
  if type(raw.holds) == "table" then
    for _, ch in ipairs(Phi.HOLD_CHANNELS) do
      if raw.holds[ch] == true then
        holds[ch] = true
      end
    end
  end

  local actions = {}
  local function pushAction(act)
    if type(act) == "table" and type(act.kind) == "string" then
      local clean = {}
      for k, v in pairs(act) do
        if not Phi.FORBIDDEN_INTENT_KEYS[k] then
          clean[k] = v
        end
      end
      actions[#actions + 1] = clean
    end
  end

  if type(raw.actions) == "table" then
    for i = 1, #raw.actions do
      pushAction(raw.actions[i])
    end
  end

  -- Edge-derived semantic actions if adapter tracks pressed state
  local pressed = type(raw.pressed) == "table" and raw.pressed or nil
  if pressed then
    local prev = adapter and adapter.prevPressed or {}
    if pressed.dash and not prev.dash then
      pushAction({ kind = "dash" })
    end
    if pressed.attack and not prev.attack then
      pushAction({ kind = "attack_fire", slot = "primary", weaponName = raw.primaryWeapon })
    elseif not pressed.attack and prev.attack then
      pushAction({ kind = "attack_release", slot = "primary", weaponName = raw.primaryWeapon })
    end
    if pressed.special and not prev.special then
      pushAction({ kind = "attack_fire", slot = "special", weaponName = raw.specialWeapon })
    elseif not pressed.special and prev.special then
      pushAction({ kind = "attack_release", slot = "special", weaponName = raw.specialWeapon })
    end
    if pressed.cast and not prev.cast then
      pushAction({ kind = "attack_fire", slot = "cast", weaponName = raw.castWeapon or "WeaponCast" })
    end
    if pressed.hex and not prev.hex then
      pushAction({ kind = "attack_fire", slot = "hex", weaponName = raw.hexWeapon })
    end
    if pressed.interact and not prev.interact then
      pushAction({ kind = "interact", interactKind = "use", targetObjectId = raw.targetObjectId })
    end
    if pressed.gift and not prev.gift then
      pushAction({ kind = "interact", interactKind = "gift", targetObjectId = raw.targetObjectId, itemName = raw.giftItemName, amount = raw.giftAmount })
    end
    if pressed.reroll and not prev.reroll then
      pushAction({ kind = "interact", interactKind = "reroll", targetObjectId = raw.targetObjectId })
    end
    if pressed.specialInteract and not prev.specialInteract then
      pushAction({ kind = "interact", interactKind = "special", targetObjectId = raw.targetObjectId })
    end

    if adapter then
      adapter.prevPressed = adapter.prevPressed or {}
      for _, k in ipairs({ "attack", "special", "cast", "dash", "hex", "interact", "gift", "reroll", "specialInteract", "block" }) do
        adapter.prevPressed[k] = pressed[k] == true
      end
    end
  end

  local sprintTransition = nil
  if raw.blinkEnded == true or raw.canceledByAction == true or (adapter and adapter.sprintActive) then
    sprintTransition = Phi.normalizeSprintTransition(adapter, {
      blinkEnded = raw.blinkEnded == true,
      dashHeld = (pressed and pressed.dash == true) or raw.dashHeld == true or holds.sprint == true,
      moveActive = moveActive,
      canceledByAction = raw.canceledByAction == true,
      blocked = raw.blinkBlocked == true,
    })
    if sprintTransition.holdSprint then
      holds.sprint = sprintTransition.holdSprint.pressed == true
    elseif sprintTransition.sprintActive then
      holds.sprint = true
    end
  end

  return {
    move = { x = mx, y = my },
    aimAngle = aimAngle,
    aimPoint = aimPoint,
    markedTargetKeys = copyU32List(raw.markedTargetKeys),
    targetStack = copyU32List(raw.targetStack),
    holds = holds,
    actions = actions,
    sprintTransition = sprintTransition,
  }
end

-- ---- 5 Canonical Source Translators (KB+M / Gamepad / AI / CLI / ∅) -------

-- 1. Human Keyboard + Mouse (KB+M)
function Phi.fromKeyboardMouse(adapter, hw, ctx)
  hw = type(hw) == "table" and hw or {}
  ctx = type(ctx) == "table" and ctx or {}
  local keys = type(hw.keys) == "table" and hw.keys or {}
  local mx = (keys.right and 1 or 0) - (keys.left and 1 or 0)
  local my = (keys.down and 1 or 0) - (keys.up and 1 or 0)

  if adapter and hw.sprintAutoHold ~= nil then
    Phi.setSprintAutoHold(adapter, hw.sprintAutoHold == true, true)
  end

  local aimPoint = copyVec2(hw.cursorWorld)
  local heroPos = copyVec2(ctx.heroPos or hw.heroPos)
  local aimAngle = nil
  if aimPoint and heroPos then
    aimAngle = Phi.angleFromVector(aimPoint.x - heroPos.x, aimPoint.y - heroPos.y)
  elseif Phi.finite(hw.aimAngle) then
    aimAngle = hw.aimAngle
  end

  local marked = copyU32List(hw.markedTargetKeys)
  if not marked and type(hw.autoLockId) == "number" and hw.autoLockId > 0 then
    marked = { floor(hw.autoLockId) }
  end

  local holds = {
    cast = keys.cast == true,
    use = keys.interact == true or keys.use == true,
    sprint = keys.sprint == true,
    hex = keys.hex == true,
    block = keys.block == true,
    exorcismL = keys.exorcismL == true,
    exorcismR = keys.exorcismR == true,
  }

  local actions = {}
  if type(hw.actions) == "table" then
    for i = 1, #hw.actions do actions[#actions + 1] = hw.actions[i] end
  end
  if type(hw.marketTrade) == "table" then
    local act = Phi.marketTradeAction(adapter, hw.marketTrade.mode, hw.marketTrade.itemKey, hw.marketTrade.slotIdx)
    if act then actions[#actions + 1] = act end
  end

  return buildCanonicalIntent(adapter, {
    moveX = mx,
    moveY = my,
    aimPoint = aimPoint,
    aimAngle = aimAngle,
    heroPos = heroPos,
    markedTargetKeys = marked,
    targetStack = hw.targetStack,
    holds = holds,
    actions = actions,
    pressed = hw.useEdges and {
      attack = keys.attack == true,
      special = keys.special == true,
      cast = keys.cast == true,
      dash = keys.dash == true,
      hex = keys.hex == true,
      interact = keys.interact == true or keys.use == true,
      gift = keys.gift == true,
      reroll = keys.reroll == true,
      specialInteract = keys.specialInteract == true,
      block = keys.block == true,
    } or nil,
    dashHeld = keys.dash == true,
    blinkEnded = hw.blinkEnded == true,
    blinkBlocked = hw.blinkBlocked == true,
    canceledByAction = hw.canceledByAction == true,
    primaryWeapon = ctx.primaryWeapon,
    specialWeapon = ctx.specialWeapon,
    castWeapon = ctx.castWeapon,
    hexWeapon = ctx.hexWeapon,
    targetObjectId = hw.targetObjectId,
  })
end

-- 2. Human Gamepad
function Phi.fromGamepad(adapter, pad, ctx)
  pad = type(pad) == "table" and pad or {}
  ctx = type(ctx) == "table" and ctx or {}
  local btns = type(pad.controls) == "table" and pad.controls or {}
  local lx = pad.leftX ~= nil and pad.leftX or (type(pad.leftStick) == "table" and pad.leftStick.x or 0)
  local ly = pad.leftY ~= nil and pad.leftY or (type(pad.leftStick) == "table" and pad.leftStick.y or 0)
  local rx = pad.rightX ~= nil and pad.rightX or (type(pad.rightStick) == "table" and pad.rightStick.x or 0)
  local ry = pad.rightY ~= nil and pad.rightY or (type(pad.rightStick) == "table" and pad.rightStick.y or 0)

  if adapter and pad.sprintAutoHold ~= nil then
    Phi.setSprintAutoHold(adapter, pad.sprintAutoHold == true, true)
  end

  local aimPoint = copyVec2(pad.aimPoint)
  local heroPos = copyVec2(ctx.heroPos or pad.heroPos)
  local aimAngle = nil
  if Phi.finite(pad.aimAngle) then
    aimAngle = pad.aimAngle
  elseif rx ~= 0 or ry ~= 0 then
    aimAngle = Phi.angleFromVector(rx, ry)
  elseif aimPoint and heroPos then
    aimAngle = Phi.angleFromVector(aimPoint.x - heroPos.x, aimPoint.y - heroPos.y)
  end

  local marked = copyU32List(pad.markedTargetKeys)
  if not marked and type(pad.autoLockId) == "number" and pad.autoLockId > 0 then
    marked = { floor(pad.autoLockId) }
  end

  local holds = {
    cast = btns.cast == true,
    use = btns.interact == true or btns.use == true,
    sprint = btns.sprint == true,
    hex = btns.hex == true,
    block = btns.block == true,
    exorcismL = btns.exorcismL == true,
    exorcismR = btns.exorcismR == true,
  }

  local actions = {}
  if type(pad.actions) == "table" then
    for i = 1, #pad.actions do actions[#actions + 1] = pad.actions[i] end
  end
  if type(pad.marketTrade) == "table" then
    local act = Phi.marketTradeAction(adapter, pad.marketTrade.mode, pad.marketTrade.itemKey, pad.marketTrade.slotIdx)
    if act then actions[#actions + 1] = act end
  end

  return buildCanonicalIntent(adapter, {
    moveX = lx,
    moveY = ly,
    aimPoint = aimPoint,
    aimAngle = aimAngle,
    heroPos = heroPos,
    markedTargetKeys = marked,
    targetStack = pad.targetStack,
    holds = holds,
    actions = actions,
    pressed = pad.useEdges and {
      attack = btns.attack == true,
      special = btns.special == true,
      cast = btns.cast == true,
      dash = btns.dash == true,
      hex = btns.hex == true,
      interact = btns.interact == true or btns.use == true,
      gift = btns.gift == true,
      reroll = btns.reroll == true,
      specialInteract = btns.specialInteract == true,
      block = btns.block == true,
    } or nil,
    dashHeld = btns.dash == true,
    blinkEnded = pad.blinkEnded == true,
    blinkBlocked = pad.blinkBlocked == true,
    canceledByAction = pad.canceledByAction == true,
    primaryWeapon = ctx.primaryWeapon,
    specialWeapon = ctx.specialWeapon,
    castWeapon = ctx.castWeapon,
    hexWeapon = ctx.hexWeapon,
    targetObjectId = pad.targetObjectId,
  })
end

-- 3. AI Strategy / Companion
function Phi.fromAi(adapter, decision, ctx)
  decision = type(decision) == "table" and decision or {}
  ctx = type(ctx) == "table" and ctx or {}
  local heroPos = copyVec2(ctx.heroPos or decision.heroPos)
  local aimPoint = copyVec2(decision.aimPoint)
  local aimAngle = decision.aimAngle
  if aimAngle == nil and (decision.aimDirX ~= nil or decision.aimDirY ~= nil) then
    aimAngle = Phi.angleFromVector(decision.aimDirX or 0, decision.aimDirY or 0)
  elseif aimAngle == nil and aimPoint and heroPos then
    aimAngle = Phi.angleFromVector(aimPoint.x - heroPos.x, aimPoint.y - heroPos.y)
  end

  local actions = {}
  if type(decision.actions) == "table" then
    for i = 1, #decision.actions do actions[#actions + 1] = decision.actions[i] end
  end
  if type(decision.marketTrade) == "table" then
    local act = Phi.marketTradeAction(adapter, decision.marketTrade.mode, decision.marketTrade.itemKey, decision.marketTrade.slotIdx)
    if act then actions[#actions + 1] = act end
  end

  local mx = decision.moveX ~= nil and decision.moveX or (type(decision.move) == "table" and decision.move.x or 0)
  local my = decision.moveY ~= nil and decision.moveY or (type(decision.move) == "table" and decision.move.y or 0)

  return buildCanonicalIntent(adapter, {
    moveX = mx,
    moveY = my,
    aimPoint = aimPoint,
    aimAngle = aimAngle,
    heroPos = heroPos,
    markedTargetKeys = decision.markedTargetKeys,
    targetStack = decision.targetStack,
    holds = decision.holds,
    actions = actions,
    pressed = decision.pressed,
    dashHeld = decision.dashHeld == true,
    blinkEnded = decision.blinkEnded == true,
    blinkBlocked = decision.blinkBlocked == true,
    canceledByAction = decision.canceledByAction == true,
    primaryWeapon = ctx.primaryWeapon,
    specialWeapon = ctx.specialWeapon,
    castWeapon = ctx.castWeapon,
    hexWeapon = ctx.hexWeapon,
    targetObjectId = decision.targetObjectId,
  })
end

-- 4. CLI / Automated Test Script
function Phi.fromCli(adapter, cmd, ctx)
  cmd = type(cmd) == "table" and cmd or {}
  ctx = type(ctx) == "table" and ctx or {}
  local heroPos = copyVec2(ctx.heroPos or cmd.heroPos)
  local aimPoint = copyVec2(cmd.aimPoint)
  local aimAngle = cmd.aimAngle
  if aimAngle == nil and Phi.finite(cmd.aimDeg) then
    aimAngle = cmd.aimDeg
  elseif aimAngle == nil and aimPoint and heroPos then
    aimAngle = Phi.angleFromVector(aimPoint.x - heroPos.x, aimPoint.y - heroPos.y)
  end

  local holds = emptyHolds()
  if type(cmd.holds) == "table" then
    for _, ch in ipairs(Phi.HOLD_CHANNELS) do
      if cmd.holds[ch] == true then holds[ch] = true end
    end
  end

  local actions = {}
  if type(cmd.actions) == "table" then
    for i = 1, #cmd.actions do actions[#actions + 1] = cmd.actions[i] end
  end

  local dashHeld = cmd.dashHeld == true
  if type(cmd.tokens) == "table" then
    for i = 1, #cmd.tokens do
      local tok = Phi.SEMANTIC_TOKENS[tostring(cmd.tokens[i])]
      if tok == "cast" then
        holds.cast = true
        actions[#actions + 1] = { kind = "attack_fire", slot = "cast", weaponName = ctx.castWeapon or "WeaponCast" }
      elseif tok == "attack" then
        actions[#actions + 1] = { kind = "attack_fire", slot = "primary", weaponName = ctx.primaryWeapon }
      elseif tok == "special" then
        actions[#actions + 1] = { kind = "attack_fire", slot = "special", weaponName = ctx.specialWeapon }
      elseif tok == "dash" then
        dashHeld = true
        actions[#actions + 1] = { kind = "dash", aimAngle = aimAngle }
      elseif tok == "sprint" then
        holds.sprint = true
      elseif tok == "hex" then
        holds.hex = true
        actions[#actions + 1] = { kind = "attack_fire", slot = "hex", weaponName = ctx.hexWeapon }
      elseif tok == "block" then
        holds.block = true
      elseif tok == "exorcismL" then
        holds.exorcismL = true
      elseif tok == "exorcismR" then
        holds.exorcismR = true
      elseif tok == "interact" then
        holds.use = true
        actions[#actions + 1] = { kind = "interact", interactKind = "use", targetObjectId = cmd.targetObjectId }
      elseif tok == "gift" then
        actions[#actions + 1] = { kind = "interact", interactKind = "gift", targetObjectId = cmd.targetObjectId }
      elseif tok == "reroll" then
        actions[#actions + 1] = { kind = "interact", interactKind = "reroll", targetObjectId = cmd.targetObjectId }
      elseif tok == "special_interact" then
        actions[#actions + 1] = { kind = "interact", interactKind = "special", targetObjectId = cmd.targetObjectId }
      elseif tok == "release" then
        actions[#actions + 1] = { kind = "attack_release", slot = "primary", weaponName = ctx.primaryWeapon }
      elseif tok == "cancel" then
        actions[#actions + 1] = { kind = "attack_cancel", weaponName = ctx.primaryWeapon }
      end
    end
  end

  if type(cmd.marketTrade) == "table" then
    local act = Phi.marketTradeAction(adapter, cmd.marketTrade.mode, cmd.marketTrade.itemKey, cmd.marketTrade.slotIdx)
    if act then actions[#actions + 1] = act end
  end

  return buildCanonicalIntent(adapter, {
    moveX = cmd.moveX or 0,
    moveY = cmd.moveY or 0,
    aimPoint = aimPoint,
    aimAngle = aimAngle,
    heroPos = heroPos,
    markedTargetKeys = cmd.markedTargetKeys,
    targetStack = cmd.targetStack,
    holds = holds,
    actions = actions,
    pressed = cmd.pressed,
    dashHeld = dashHeld,
    blinkEnded = cmd.blinkEnded == true,
    blinkBlocked = cmd.blinkBlocked == true,
    canceledByAction = cmd.canceledByAction == true,
    primaryWeapon = ctx.primaryWeapon,
    specialWeapon = ctx.specialWeapon,
    castWeapon = ctx.castWeapon,
    hexWeapon = ctx.hexWeapon,
    targetObjectId = cmd.targetObjectId,
  })
end

-- ---- Live Hardware Leaf-1 Sampler (ONLY place calling Leaf-1 APIs) --------

-- Helper: reads physical gamepad left/right stick axes from explicit opts.gamepad,
-- hardware axis query hooks, or Leaf-1 IsControlDown aim controls.
local function readAxisPair(api, xNames, yNames)
  local queryFn = nil
  if type(api) == "table" then
    if type(api.GetControlAxis) == "function" then
      queryFn = api.GetControlAxis
    elseif type(api.GetInputAxis) == "function" then
      queryFn = api.GetInputAxis
    elseif type(api.GetAxisValue) == "function" then
      queryFn = api.GetAxisValue
    end
  end
  if not queryFn then return nil, nil end
  local function readOne(names)
    for i = 1, #names do
      local ok, val = pcall(queryFn, { Name = names[i] })
      if ok and Phi.finite(val) then return val end
    end
    return nil
  end
  return readOne(xNames), readOne(yNames)
end

local function sampleGamepadAxes(leaf1Api, opts, down)
  local pad = nil
  if type(opts.gamepad) == "table" then
    pad = opts.gamepad
  elseif type(opts.readGamepad) == "function" then
    local okP, resP = pcall(opts.readGamepad)
    if okP and type(resP) == "table" then pad = resP end
  elseif type(leaf1Api) == "table" then
    local reader = (type(leaf1Api.GetGamepadState) == "function" and leaf1Api.GetGamepadState)
      or (type(leaf1Api.ReadGamepadState) == "function" and leaf1Api.ReadGamepadState)
      or nil
    if reader then
      local okP, resP = pcall(reader)
      if okP and type(resP) == "table" then pad = resP end
    end
  end

  local lx, ly, rx, ry = nil, nil, nil, nil
  if type(pad) == "table" then
    if Phi.finite(pad.leftX) then lx = pad.leftX
    elseif type(pad.leftStick) == "table" and Phi.finite(pad.leftStick.x) then lx = pad.leftStick.x end
    if Phi.finite(pad.leftY) then ly = pad.leftY
    elseif type(pad.leftStick) == "table" and Phi.finite(pad.leftStick.y) then ly = pad.leftStick.y end
    if Phi.finite(pad.rightX) then rx = pad.rightX
    elseif type(pad.rightStick) == "table" and Phi.finite(pad.rightStick.x) then rx = pad.rightStick.x end
    if Phi.finite(pad.rightY) then ry = pad.rightY
    elseif type(pad.rightStick) == "table" and Phi.finite(pad.rightStick.y) then ry = pad.rightStick.y end
  end

  if lx == nil and ly == nil then
    lx, ly = readAxisPair(leaf1Api, { "MoveX", "LeftStickX" }, { "MoveY", "LeftStickY" })
  end
  if rx == nil and ry == nil then
    rx, ry = readAxisPair(leaf1Api, { "AimX", "RightStickX" }, { "AimY", "RightStickY" })
  end

  local hasAnalogLeft = lx ~= nil or ly ~= nil
  local hasAnalogRight = rx ~= nil or ry ~= nil
  lx = Phi.finite(lx) and lx or 0
  ly = Phi.finite(ly) and ly or 0
  rx = Phi.finite(rx) and rx or 0
  ry = Phi.finite(ry) and ry or 0

  -- Fallback to Leaf-1 IsControlDown right-stick / aim directional controls when analog axes are silent.
  if rx == 0 and ry == 0 then
    local aimL = down("AimLeft") or down("RightStickLeft")
    local aimR = down("AimRight") or down("RightStickRight")
    local aimU = down("AimUp") or down("RightStickUp")
    local aimD = down("AimDown") or down("RightStickDown")
    if aimL or aimR or aimU or aimD then
      rx = (aimR and 1 or 0) - (aimL and 1 or 0)
      ry = (aimD and 1 or 0) - (aimU and 1 or 0)
      hasAnalogRight = true
    end
  end

  local dzSq = Phi.DEADZONE * Phi.DEADZONE
  local rightActive = (rx * rx + ry * ry) >= dzSq
  local analogLeftActive = hasAnalogLeft and ((lx * lx + ly * ly) >= dzSq)
  return lx, ly, rx, ry, hasAnalogLeft, hasAnalogRight, analogLeftActive, rightActive
end

-- Reads real peripheral Leaf-1 primitives (`IsControlDown`, `GetCursorWorldLocation`,
-- `GetAutoLockId`, `GetConfigOptionValue("UseMouse"|"SprintAutoHold")`) plus physical
-- gamepad left/right stick axes strictly inside Layer-1 Φ and outputs a zero-source-tag
-- canonical `Intent`.
function Phi.sampleHardware(adapter, leaf1Api, heroPose, opts)
  if type(leaf1Api) ~= "table" then
    return Phi.empty()
  end
  opts = type(opts) == "table" and opts or {}
  local isDownFn = leaf1Api.IsControlDown
  local function down(controlName)
    if type(isDownFn) ~= "function" then return false end
    local ok, val = pcall(isDownFn, { Name = controlName })
    return ok and val == true
  end

  local useMouse = false
  local sprintAutoHold = nil
  if type(leaf1Api.GetConfigOptionValue) == "function" then
    local okM, valM = pcall(leaf1Api.GetConfigOptionValue, { Name = "UseMouse" })
    if okM and type(valM) == "boolean" then useMouse = valM end
    local okS, valS = pcall(leaf1Api.GetConfigOptionValue, { Name = "SprintAutoHold" })
    if okS and type(valS) == "boolean" then sprintAutoHold = valS end
  end

  local lx, ly, rx, ry, hasAnalogLeft, _, analogLeftActive, rightActive = sampleGamepadAxes(leaf1Api, opts, down)
  local useGamepad = (not useMouse) or rightActive or analogLeftActive

  local cursorWorld = nil
  if (not useGamepad) and useMouse and type(leaf1Api.GetCursorWorldLocation) == "function" then
    local okC, pt = pcall(leaf1Api.GetCursorWorldLocation, {})
    if okC and type(pt) == "table" then
      cursorWorld = copyVec2(pt)
    end
  end

  local autoLockId = nil
  if type(leaf1Api.GetAutoLockId) == "function" and opts.heroId then
    local okA, lockId = pcall(leaf1Api.GetAutoLockId, {
      Id = opts.heroId,
      Arc = opts.autoLockArc,
      Range = opts.autoLockRange,
      UseController = useGamepad,
    })
    if okA and type(lockId) == "number" and lockId > 0 then
      autoLockId = floor(lockId)
    end
  end

  local keys = {
    left = down("Left"),
    right = down("Right"),
    up = down("Up"),
    down = down("Down"),
    cast = down("Attack1"),
    attack = down("Attack2"),
    special = down("Attack3"),
    dash = down("Rush"),
    use = down("Use"),
    interact = down("Use"),
    hex = down("Shout"),
    gift = down("Gift"),
    reroll = down("Reroll"),
    specialInteract = down("SpecialInteract"),
    exorcismL = down("ExorcismLeft"),
    exorcismR = down("ExorcismRight"),
  }

  local ctx = {
    heroPos = heroPose,
    primaryWeapon = opts.primaryWeapon,
    specialWeapon = opts.specialWeapon,
    castWeapon = opts.castWeapon,
    hexWeapon = opts.hexWeapon,
  }

  if useGamepad then
    if not hasAnalogLeft then
      lx = (keys.right and 1 or 0) - (keys.left and 1 or 0)
      ly = (keys.down and 1 or 0) - (keys.up and 1 or 0)
    end
    return Phi.fromGamepad(adapter, {
      leftX = lx,
      leftY = ly,
      rightX = rx,
      rightY = ry,
      controls = keys,
      autoLockId = autoLockId,
      sprintAutoHold = sprintAutoHold,
      useEdges = opts.useEdges ~= false,
      blinkEnded = opts.blinkEnded == true,
      blinkBlocked = opts.blinkBlocked == true,
      canceledByAction = opts.canceledByAction == true,
      targetObjectId = opts.targetObjectId,
    }, ctx)
  end

  return Phi.fromKeyboardMouse(adapter, {
    keys = keys,
    cursorWorld = cursorWorld,
    autoLockId = autoLockId,
    sprintAutoHold = sprintAutoHold,
    useEdges = opts.useEdges ~= false,
    blinkEnded = opts.blinkEnded == true,
    blinkBlocked = opts.blinkBlocked == true,
    canceledByAction = opts.canceledByAction == true,
    targetObjectId = opts.targetObjectId,
  }, ctx)
end

-- ---- Semantic CLI Segment Parser (zero bitmasks) --------------------------

-- Parses a semantic intent segment line:
--   `<moveX> <moveY> <tokens_csv_or_none> <seconds> [aimDeg]`
-- Example: `0.707 -0.707 attack,dash 0.25 45` or `1 0 none 0.5`
function Phi.parseCliSegmentLine(line)
  if type(line) ~= "string" then return nil, "bad_line" end
  local sx, sy, tokField, ss, sa = line:match("^%s*(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s*(%S*)%s*$")
  local mx, my, sec = tonumber(sx), tonumber(sy), tonumber(ss)
  if not (Phi.finite(mx) and Phi.finite(my) and Phi.finite(sec)) then
    return nil, "invalid_numbers"
  end
  if abs(mx) > 1 or abs(my) > 1 or sec < 0 or sec > 600 then
    return nil, "out_of_range"
  end
  local tokens = {}
  if tokField and tokField ~= "none" and tokField ~= "-" and tokField ~= "" then
    for rawTok in tokField:gmatch("[^,+|]+") do
      local mapped = Phi.SEMANTIC_TOKENS[rawTok]
      if not mapped then
        return nil, "unknown_semantic_token:" .. tostring(rawTok)
      end
      tokens[#tokens + 1] = mapped
    end
  end
  local aimDeg = nil
  if sa and sa ~= "" then
    local parsed = tonumber(sa)
    if not Phi.finite(parsed) then return nil, "invalid_aim_deg" end
    aimDeg = parsed % 360
  end
  return {
    moveX = mx,
    moveY = my,
    tokens = tokens,
    seconds = sec,
    aimDeg = aimDeg,
  }
end

return Phi
