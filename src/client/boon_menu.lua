-- Guest boon / hammer / pom choice menu (D037, D040, D041, D065) and local
-- reward acquisition presentation.
--
-- Driven by snap2 own.boon (state, not a one-shot ev2: reconnect restores it)
-- and own.gr (monotonic grant sequence: triggers local UpgradeAcquiredPresentation
-- effects once without writing persistence or gameplay state).
-- Clicking a stock-styled BoonSlotBase card calls the exact same `call(choice, op)`
-- function (Client:chooseBoon) as the CLI (D037).

local Text = import("ui/text.lua")

local BoonMenu = {
  GROUP = "Combat_Menu",
  SPACING_Y = 190,
  START_Y = 350,
  RARITY_ANIM = {
    Common = "BoonSlotBase",
    Rare = "BoonSlotRare",
    Epic = "BoonSlotEpic",
    Heroic = "BoonSlotHeroic",
    Legendary = "BoonSlotLegendary",
    Duo = "BoonSlotDuo",
  },
  RARITY_COLOR = {
    Common = { 1.0, 1.0, 1.0, 1.0 },
    Rare = { 0.35, 0.72, 1.0, 1.0 },
    Epic = { 0.75, 0.42, 1.0, 1.0 },
    Heroic = { 1.0, 0.32, 0.32, 1.0 },
    Legendary = { 1.0, 0.78, 0.2, 1.0 },
    Duo = { 0.85, 1.0, 0.45, 1.0 },
  },
}

function BoonMenu.new()
  return {
    shown = false, op = nil, loot = nil, opts = nil,
    ids = {}, buttons = {}, buttonById = {},
    waiterGen = 0, notifyName = nil,
    clicks = 0, created = 0, destroyed = 0, errors = 0,
    lastGrantSeq = nil, grantFxCount = 0, lastGrant = nil,
  }
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function center(g)
  return type(g.ScreenCenterX) == "number" and g.ScreenCenterX or 960,
    type(g.ScreenCenterY) == "number" and g.ScreenCenterY or 540
end

local function cancelWaiter(state, g)
  state.waiterGen = (state.waiterGen or 0) + 1
  if state.notifyName and type(g.killWaitUntilThreads) == "function" then
    pcall(g.killWaitUntilThreads, state.notifyName)
  end
  state.notifyName = nil
end

function BoonMenu.clear(state, g)
  cancelWaiter(state, g)
  for _, id in pairs(state.ids or {}) do
    if present(g, id) then
      if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
  end
  state.ids, state.buttons, state.buttonById = {}, {}, {}
  state.shown, state.op, state.loot, state.opts = false, nil, nil, nil
end

function BoonMenu.isOpen(state)
  return state ~= nil and state.shown == true
end

local function rarityText(rarity)
  local key = "boon.rarity." .. tostring(rarity or "Common"):lower()
  if Text.template(key) then return Text.get(key) end
  return tostring(rarity or "Common")
end

-- Click handler shared by stock button waiter and direct test invocation (D037).
function BoonMenu.click(state, index, call)
  local opts = state and state.opts
  local opt = opts and opts[index]
  if not opt or type(call) ~= "function" then return nil, "no boon option" end
  state.clicks = (state.clicks or 0) + 1
  state.lastClick = opt.n
  return call(opt.n, state.op)
end

local function startWaiter(state, g, call)
  if type(g.thread) ~= "function" or type(g.NotifyOnInteract) ~= "function" or type(g.waitUntil) ~= "function" then
    return
  end
  if type(call) ~= "function" then return end
  local ids = {}
  for _, btn in ipairs(state.buttons) do
    if present(g, btn.id) then ids[#ids + 1] = btn.id end
  end
  if #ids == 0 then return end
  state.waiterGen = (state.waiterGen or 0) + 1
  local gen = state.waiterGen
  local notify = "H2TBoonMenu#" .. gen
  state.notifyName = notify
  pcall(g.thread, function()
    while state.waiterGen == gen and state.shown do
      g.NotifyOnInteract({ Ids = ids, Notify = notify })
      g.waitUntil(notify)
      if state.waiterGen ~= gen or not state.shown then return end
      local hit = type(g.NotifyResultsTable) == "table" and g.NotifyResultsTable[notify] or nil
      local idx = hit and state.buttonById[hit]
      if idx then
        if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/HeatRewardDrop", Id = hit }) end
        BoonMenu.click(state, idx, call)
        return
      end
    end
  end)
end

local function signature(boon)
  if not boon then return nil end
  local parts = { boon.op, boon.loot, tostring(boon.stack == true) }
  for _, o in ipairs(boon.opts or {}) do
    parts[#parts + 1] = ("%s:%s:%s:%s"):format(o.n, tostring(o.r or ""), tostring(o.l or ""), tostring(o.rep or ""))
  end
  return table.concat(parts, "|")
end

local function build(state, g, boon, call)
  local cx, cy = center(g)
  local dim = g.CreateScreenObstacle({ Name = "rectangle01", Group = BoonMenu.GROUP, X = cx, Y = cy, Scale = 9.0, H2TView = true })
  if present(g, dim) then
    state.ids.dim = dim
    state.created = state.created + 1
    if type(g.SetColor) == "function" then pcall(g.SetColor, { Id = dim, Color = { 0.06, 0.04, 0.12, 0.65 } }) end
  end
  local lootData = type(g.LootData) == "table" and g.LootData[boon.loot] or nil
  local titleId = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = BoonMenu.GROUP, X = cx, Y = 140, H2TView = true })
  if present(g, titleId) then
    state.ids.title = titleId
    state.created = state.created + 1
    local titleKey = type(lootData) == "table" and type(lootData.MenuTitle) == "string" and lootData.MenuTitle or nil
    if titleKey then
      g.CreateTextBox({ Id = titleId, Text = titleKey, Font = "P22UndergroundSCMedium", FontSize = 40,
        Justification = "Center", Color = { 1, 0.92, 0.6, 1 }, OutlineThickness = 3, OutlineColor = { 0, 0, 0, 1 },
        ShadowOffset = { 0, 3 }, ShadowColor = { 0, 0, 0, 1 }, Group = BoonMenu.GROUP })
    else
      g.CreateTextBox({ Id = titleId, RawText = Text.get("boon.title", Text.stock(boon.loot)),
        Font = "P22UndergroundSCMedium", FontSize = 40, Justification = "Center", Color = { 1, 0.92, 0.6, 1 },
        OutlineThickness = 3, OutlineColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 3 }, ShadowColor = { 0, 0, 0, 1 },
        Group = BoonMenu.GROUP, AutoSetDataProperties = false })
    end
  end
  local subId = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = BoonMenu.GROUP, X = cx, Y = 195, H2TView = true })
  if present(g, subId) then
    state.ids.sub = subId
    state.created = state.created + 1
    g.CreateTextBox({ Id = subId, RawText = Text.get(boon.stack and "boon.subtitle.stack" or "boon.subtitle"),
      Font = "LatoBold", FontSize = 22, Justification = "Center", Color = { 0.9, 0.9, 0.95, 1 },
      OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 }, Group = BoonMenu.GROUP, AutoSetDataProperties = false })
  end
  local count = #(boon.opts or {})
  local spacing = count > 3 and 140 or BoonMenu.SPACING_Y
  local startY = count > 3 and 280 or BoonMenu.START_Y
  state.buttons, state.buttonById = {}, {}
  for index, opt in ipairs(boon.opts or {}) do
    local y = startY + (index - 1) * spacing
    local btnId = g.CreateScreenObstacle({ Name = "BoonSlotBase", Group = BoonMenu.GROUP, X = cx, Y = y, H2TView = true })
    if present(g, btnId) then
      state.ids["btn" .. index] = btnId
      state.created = state.created + 1
      local anim = BoonMenu.RARITY_ANIM[opt.r or "Common"]
      if anim and anim ~= "BoonSlotBase" and type(g.SetAnimation) == "function" then
        pcall(g.SetAnimation, { DestinationId = btnId, Name = anim })
      end
      if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = btnId }) end
      local traitData = type(g.TraitData) == "table" and g.TraitData[opt.n] or nil
      if type(traitData) == "table" and type(traitData.Icon) == "string" then
        local iconId = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = BoonMenu.GROUP, X = cx - 420, Y = y, Scale = 0.55, H2TView = true })
        if present(g, iconId) then
          state.ids["icon" .. index] = iconId
          state.created = state.created + 1
          if type(g.SetAnimation) == "function" then pcall(g.SetAnimation, { DestinationId = iconId, Name = traitData.Icon }) end
        end
      end
      -- Option name by stock HelpText key (localized in this window's language, D065).
      g.CreateTextBox({ Id = btnId, Text = opt.n, Font = "P22UndergroundSCMedium", FontSize = 26,
        OffsetX = -320, OffsetY = -20, Justification = "Left",
        Color = BoonMenu.RARITY_COLOR[opt.r or "Common"] or { 1, 1, 1, 1 },
        OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, ShadowColor = { 0, 0, 0, 1 },
        Group = BoonMenu.GROUP })
      -- Rarity / level / replace metadata line (ui/strings.lua, D065).
      local meta = rarityText(opt.r)
      if opt.l and opt.l > 1 then meta = meta .. "  " .. Text.get("boon.level", opt.l) end
      if opt.rep then meta = meta .. "  (" .. Text.get("boon.replace", Text.stock(opt.rep)) .. ")" end
      local metaId = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = BoonMenu.GROUP, X = cx + 360, Y = y - 20, H2TView = true })
      if present(g, metaId) then
        state.ids["meta" .. index] = metaId
        state.created = state.created + 1
        g.CreateTextBox({ Id = metaId, RawText = meta, Font = "LatoBold", FontSize = 22, Justification = "Right",
          Color = BoonMenu.RARITY_COLOR[opt.r or "Common"] or { 1, 1, 1, 1 },
          OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 }, Group = BoonMenu.GROUP, AutoSetDataProperties = false })
      end
      state.buttons[index] = { id = btnId, index = index, name = opt.n, rarity = opt.r }
      state.buttonById[btnId] = index
    end
  end
  state.shown = #state.buttons > 0
  if state.shown then
    if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/Menu Sounds/GodBoonInteract" }) end
    startWaiter(state, g, call)
  end
end

-- Once per frame with view.ownBoon (nil when closed) and view.chooseBoon.
function BoonMenu.update(state, g, boon, call, inst)
  if state.inst ~= inst then
    BoonMenu.clear(state, g)
    state.inst, state.sig = inst, nil
  end
  if not boon or type(boon.opts) ~= "table" or #boon.opts == 0 then
    if state.shown or next(state.ids) ~= nil then BoonMenu.clear(state, g) end
    state.sig = nil
    return
  end
  local sig = signature(boon)
  if state.sig == sig and state.shown then return end
  BoonMenu.clear(state, g)
  state.op, state.loot, state.opts, state.sig = boon.op, boon.loot, boon.opts, sig
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    return
  end
  local ok, err = pcall(build, state, g, boon, call)
  if not ok then
    state.errors, state.error = state.errors + 1, tostring(err)
    state.shown = false
  end
end

-- Local reward acquisition presentation (D040 pure presentation: RoomPresentation.lua:1995-2017
-- effects only — no persistence, no trait mutation, no codex/exit side effects).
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
  local ok, err = pcall(function()
    local lootData = type(g.LootData) == "table" and g.LootData[grant.loot] or {}
    if type(g.PlaySound) == "function" then
      pcall(g.PlaySound, { Name = lootData.ConfirmSound or "/SFX/Menu Sounds/GodBoonChoiceConfirm" })
    end
    if type(g.ShakeScreen) == "function" then
      pcall(g.ShakeScreen, { Speed = 1000, Distance = 2, Duration = 0.3 })
    end
    if type(g.AdjustColorGrading) == "function" then
      pcall(g.AdjustColorGrading, { Name = lootData.ColorGrade or "ItemGet", Duration = 0.2 })
      if type(g.thread) == "function" and type(g.wait) == "function" then
        pcall(g.thread, function()
          g.wait(lootData.UpgradeAcquiredAnimationDelay or 0.25)
          pcall(g.AdjustColorGrading, { Name = "Off", Duration = 0.5 })
        end)
      end
    end
    if type(heroId) == "number" and present(g, heroId) then
      if type(g.SetAnimation) == "function" then
        pcall(g.SetAnimation, { Name = lootData.UpgradeAcquiredAnimation or "MelinoeBoonInteractPowerUp", DestinationId = heroId })
      end
      if type(g.CreateAnimation) == "function" then
        pcall(g.CreateAnimation, { Name = "ItemGet", DestinationId = heroId, Scale = 2.0 })
      end
    end
    if type(g.CreateAnimation) == "function" then
      local cx, cy = center(g)
      pcall(g.CreateAnimation, { Name = "ItemGetVignette", OffsetX = cx, OffsetY = cy, Scale = 2.0, UseScreenLocation = true })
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
