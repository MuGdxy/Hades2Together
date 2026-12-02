-- Own-seat downed status notice in a guest window (D026, D040, D041, D065).
-- Shown whenever snap2 hud[seat].hp <= 0; automatically cleared on revive
-- (hp > 0) or room change. Pure stock screen obstacles + text boxes.

local Text = import("ui/text.lua")

local DownNotice = { GROUP = "Combat_UI", Y = 220, LINE = 38 }

function DownNotice.new()
  return { shown = false, inst = nil, ids = {}, texts = {}, created = 0, destroyed = 0, errors = 0 }
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function centerX(g)
  return type(g.ScreenCenterX) == "number" and g.ScreenCenterX or 960
end

function DownNotice.clear(state, g)
  for _, key in ipairs({ "title", "hint" }) do
    local id = state.ids[key]
    if present(g, id) then
      if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
    state.ids[key], state.texts[key] = nil, nil
  end
  state.shown = false
end

local function setLine(state, g, key, y, text, size, color)
  local id = state.ids[key]
  if not present(g, id) then
    id = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = DownNotice.GROUP, X = centerX(g), Y = y, H2TView = true })
    if not present(g, id) then return end
    state.ids[key], state.texts[key] = id, nil
    state.created = state.created + 1
  end
  if state.texts[key] == text then return end
  if state.texts[key] ~= nil and type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
  g.CreateTextBox({
    Id = id, RawText = text, Font = "LatoBold", FontSize = size, Justification = "Center",
    Color = color, OutlineThickness = 3, OutlineColor = { 0.04, 0.04, 0.06, 1 },
    ShadowOffset = { 0, 2 }, ShadowColor = { 0, 0, 0, 1 },
    Group = DownNotice.GROUP, AutoSetDataProperties = false,
  })
  state.texts[key] = text
end

function DownNotice.update(state, g, hud, inst)
  if state.inst ~= inst then
    DownNotice.clear(state, g)
    state.inst = inst
  end
  local down = type(hud) == "table" and type(hud.hp) == "number" and hud.hp <= 0
  if not down then
    if state.shown or next(state.ids) ~= nil then DownNotice.clear(state, g) end
    return
  end
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    return
  end
  local ok, err = pcall(function()
    setLine(state, g, "title", DownNotice.Y, Text.get("down.title"), 32, { 1.0, 0.35, 0.35, 1.0 })
    setLine(state, g, "hint", DownNotice.Y + DownNotice.LINE, Text.get("down.hint"), 22, { 1.0, 0.92, 0.85, 1.0 })
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  state.shown = ok and present(g, state.ids.title)
end

function DownNotice.lines(state, g, lines)
  local alive = 0
  for _, id in pairs(state and state.ids or {}) do if present(g, id) then alive = alive + 1 end end
  lines[#lines + 1] = ("downNotice shown=%s alive=%d created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), alive, state and state.created or 0,
    state and state.destroyed or 0, state and state.errors or 0,
    state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
end

return DownNotice
