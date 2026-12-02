-- Guardian / boss health bar presentation in a guest window (D041, D065, D078).
-- Driven per frame from snap2 room.boss; uses the stock BossHealthBarBack,
-- BossHealthBarFillFalloff and BossHealthBarFill screen obstacles and
-- EnemyHealthBarFillBoss animation (UILogic.lua:1343-1415) without touching
-- retail ActiveEnemies or gameplay state (D040).

local Text = import("ui/text.lua")

local BossBar = { GROUP = "Combat_UI", Y = 70, SUB_OFFSET_Y = 26 }

function BossBar.new()
  return { inst = nil, bars = {}, order = {}, created = 0, destroyed = 0, errors = 0, shown = false }
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function screenWidth(g)
  return type(g.ScreenWidth) == "number" and g.ScreenWidth > 0 and g.ScreenWidth or 1920
end

local function destroyEntry(state, g, entry)
  if not entry then return end
  for _, key in ipairs({ "back", "falloff", "fill", "sub" }) do
    local id = entry[key]
    if present(g, id) then
      if (key == "back" or key == "sub") and type(g.DestroyTextBox) == "function" then
        pcall(g.DestroyTextBox, { Id = id })
      end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
  end
end

function BossBar.clear(state, g)
  for _, entry in pairs(state.bars or {}) do destroyEntry(state, g, entry) end
  state.bars, state.order, state.shown = {}, {}, false
end

-- Subtitle text for phase / stage / armor / hit shields / impervious (D065).
function BossBar.subtitle(bar)
  local parts = {}
  if bar.phs and bar.phs > 1 and bar.ph then
    parts[#parts + 1] = Text.get("boss.phase", bar.ph, bar.phs)
  elseif bar.sts and bar.sts > 1 and bar.st then
    parts[#parts + 1] = Text.get("boss.stage", bar.st, bar.sts)
  end
  if bar.arm and bar.arm > 0 then
    parts[#parts + 1] = Text.get("boss.armor", math.ceil(bar.arm))
  end
  if bar.sh and bar.sh > 0 then
    parts[#parts + 1] = Text.get("boss.shields", bar.sh)
  end
  if bar.inv then
    parts[#parts + 1] = Text.get("boss.invulnerable")
  end
  if #parts == 0 then return nil end
  return table.concat(parts, Text.get("boss.separator"))
end

local function barFraction(bar)
  if bar.sh and bar.sh > 0 then return 1 end
  if bar.arm and bar.arm > 0 and bar.marm and bar.marm > 0 then
    return math.max(0, math.min(1, bar.arm / bar.marm))
  end
  if bar.mhp and bar.mhp > 0 then
    return math.max(0, math.min(1, (bar.hp or 0) / bar.mhp))
  end
  return 0
end

local function barColor(g, bar)
  local color = type(g.Color) == "table" and g.Color or {}
  if bar.sh and bar.sh > 0 then return color.HitShield or { 0.45, 0.78, 1.0, 1.0 } end
  if bar.arm and bar.arm > 0 then return color.HealthBuffer or { 1.0, 0.78, 0.25, 1.0 } end
  return color.Red or { 0.86, 0.14, 0.18, 1.0 }
end

local function createEntry(state, g, bar, index, total)
  local w = screenWidth(g)
  local xScale = 1 / math.max(1, total)
  local totalWidth = w * xScale
  local x = ((totalWidth / (2 * total)) * (1 + (index - 1) * 2)) + (w - totalWidth) / 2
  local y = BossBar.Y
  local back = g.CreateScreenObstacle({ Name = "BossHealthBarBack", Group = BossBar.GROUP, X = x, Y = y, H2TView = true })
  if not present(g, back) then return nil end
  state.created = state.created + 1
  local falloff = g.CreateScreenObstacle({ Name = "BossHealthBarFillFalloff", Group = BossBar.GROUP, X = x, Y = y + 2, H2TView = true })
  if present(g, falloff) then state.created = state.created + 1 end
  local fill = g.CreateScreenObstacle({ Name = "BossHealthBarFill", Group = BossBar.GROUP, X = x, Y = y + 2, H2TView = true })
  if present(g, fill) then state.created = state.created + 1 end
  if type(g.CreateAnimation) == "function" then
    pcall(g.CreateAnimation, { Name = "BossNameShadow", DestinationId = back })
  end
  if type(g.SetScaleX) == "function" then
    local ids = { back }
    if present(g, fill) then ids[#ids + 1] = fill end
    if present(g, falloff) then ids[#ids + 1] = falloff end
    pcall(g.SetScaleX, { Ids = ids, Fraction = xScale, Duration = 0 })
  end
  if present(g, falloff) and type(g.SetColor) == "function" then
    local color = type(g.Color) == "table" and g.Color.HealthFalloff or { 1.0, 0.9, 0.3, 1.0 }
    pcall(g.SetColor, { Id = falloff, Color = color })
  end
  -- Stock boss title by HelpText key (localized automatically by the engine, D065).
  g.CreateTextBox({
    Id = back, Text = bar.name, Font = "CaesarDressing", FontSize = 22,
    ShadowRed = 0, ShadowBlue = 0, ShadowGreen = 0, OutlineColor = { 0, 0, 0, 1 }, OutlineThickness = 2,
    ShadowAlpha = 1.0, ShadowBlur = 0, ShadowOffsetY = 3, ShadowOffsetX = 0, Justification = "Center", OffsetY = -30,
    Group = BossBar.GROUP, DataProperties = { OpacityWithOwner = false },
  })
  local sub = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = BossBar.GROUP, X = x, Y = y + BossBar.SUB_OFFSET_Y, H2TView = true })
  if present(g, sub) then state.created = state.created + 1 end
  return { id = bar.id, name = bar.name, back = back, falloff = falloff, fill = fill, sub = sub,
    x = x, total = total, frac = nil, subText = nil, hp = bar.hp, mhp = bar.mhp, st = bar.st, sts = bar.sts,
    ph = bar.ph, phs = bar.phs, arm = bar.arm, sh = bar.sh, inv = bar.inv }
end

local function syncEntry(g, entry, bar)
  local frac = barFraction(bar)
  if entry.frac ~= frac then
    entry.frac = frac
    if type(g.SetAnimationFrameTarget) == "function" then
      if present(g, entry.fill) then
        pcall(g.SetAnimationFrameTarget, { Name = "EnemyHealthBarFillBoss", Fraction = 1 - frac, DestinationId = entry.fill, Instant = true })
      end
      if present(g, entry.falloff) then
        pcall(g.SetAnimationFrameTarget, { Name = "EnemyHealthBarFillSlowBoss", Fraction = 1 - frac, DestinationId = entry.falloff, Instant = true })
      end
    end
  end
  if present(g, entry.fill) and type(g.SetColor) == "function" then
    local mode = (bar.sh and bar.sh > 0) and "sh" or ((bar.arm and bar.arm > 0) and "arm" or "hp")
    if entry.colorMode ~= mode then
      entry.colorMode = mode
      pcall(g.SetColor, { Id = entry.fill, Color = barColor(g, bar) })
    end
  end
  local subText = BossBar.subtitle(bar)
  if present(g, entry.sub) and entry.subText ~= subText then
    if entry.subText ~= nil and type(g.DestroyTextBox) == "function" then
      pcall(g.DestroyTextBox, { Id = entry.sub })
    end
    if subText ~= nil then
      g.CreateTextBox({
        Id = entry.sub, RawText = subText, Font = "LatoBold", FontSize = 17,
        Justification = "Center", Color = { 1, 0.92, 0.65, 1 }, OutlineThickness = 2,
        OutlineColor = { 0.04, 0.07, 0.08, 1 }, ShadowOffset = { 0, 2 }, ShadowColor = { 0, 0, 0, 1 },
        Group = BossBar.GROUP, AutoSetDataProperties = false,
      })
    end
    entry.subText = subText
  end
  entry.hp, entry.mhp, entry.arm, entry.sh = bar.hp, bar.mhp, bar.arm, bar.sh
  entry.st, entry.sts, entry.ph, entry.phs, entry.inv = bar.st, bar.sts, bar.ph, bar.phs, bar.inv
end

-- Once per frame from newest.room.boss and newest.room.inst.
function BossBar.update(state, g, bossList, inst)
  if state.inst ~= inst then
    BossBar.clear(state, g)
    state.inst = inst
  end
  if type(bossList) ~= "table" or #bossList == 0 then
    if state.shown or next(state.bars) ~= nil then BossBar.clear(state, g) end
    return
  end
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    return
  end
  local ok, err = pcall(function()
    local total = #bossList
    local want = {}
    for _, bar in ipairs(bossList) do want[bar.id] = bar end
    -- Destroy bars for bosses that left or whose layout count / name changed.
    for id, entry in pairs(state.bars) do
      local bar = want[id]
      if not bar or entry.total ~= total or entry.name ~= bar.name or not present(g, entry.back) then
        destroyEntry(state, g, entry)
        state.bars[id] = nil
      end
    end
    local order = {}
    for index, bar in ipairs(bossList) do
      local entry = state.bars[bar.id]
      if not entry then
        entry = createEntry(state, g, bar, index, total)
        state.bars[bar.id] = entry
      end
      if entry then
        syncEntry(g, entry, bar)
        order[#order + 1] = bar.id
      end
    end
    state.order = order
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  state.shown = ok and #(state.order or {}) > 0
end

function BossBar.summary(state)
  if not state or not state.shown or #(state.order or {}) == 0 then return "none" end
  local parts = {}
  for _, id in ipairs(state.order) do
    local e = state.bars[id]
    if e then
      local s = ("%s:%d/%d"):format(tostring(e.name), math.floor((e.hp or 0) + 0.5), math.floor((e.mhp or 0) + 0.5))
      if e.ph and e.phs then s = s .. (":p%d/%d"):format(e.ph, e.phs)
      elseif e.st and e.sts then s = s .. (":s%d/%d"):format(e.st, e.sts) end
      parts[#parts + 1] = s
    end
  end
  return #parts > 0 and table.concat(parts, ",") or "none"
end

function BossBar.lines(state, g, lines)
  local alive = 0
  for _, e in pairs(state and state.bars or {}) do
    if present(g, e.back) then alive = alive + 1 end
  end
  lines[#lines + 1] = ("bossBar shown=%s count=%d alive=%d bars=%s created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), state and #(state.order or {}) or 0, alive,
    BossBar.summary(state), state and state.created or 0, state and state.destroyed or 0,
    state and state.errors or 0, state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
end

return BossBar
