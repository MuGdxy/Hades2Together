-- Per-seat run-clear screen presentation in a guest window (D061-2, D037,
-- D040, D041, D065).
--
-- Driven by snap2 room.clear:
--   - When closed[seat] == "open": shows stock-styled RunClear screen
--     (VictoryScreenIllustration_*, VictoryScreenStatsBacking, localized title/
--     time/shrine/seat statuses, clickable ContextualActionButton Close button).
--     Clicking Close calls `call()` (Client:closeRunClear), the same function as CLI.
--   - When closed[seat] == "closed": closes the full screen immediately and
--     shows a compact waiting line until room.clear disappears.
--   - When room.clear == nil or room.inst changes: cleanly destroys everything.
-- Does not call retail OpenRunClearScreen (which calls RecordRunCleared and
-- SetConfigOption ShowGameplayTimer / TooltipShowDelay, violating D040).

local Text = import("ui/text.lua")

local RunClearView = {
  GROUP = "Combat_Menu",
  ILLUSTRATION = {
    underworld = "VictoryScreenIllustration_Underworld",
    surface = "VictoryScreenIllustration_Surface",
    dream = "VictoryScreenIllustration_Dream",
  },
}

function RunClearView.new()
  return {
    phase = "none", shown = false, clearId = nil, inst = nil, left = nil,
    ids = {}, texts = {}, closeBtnId = nil,
    waiterGen = 0, notifyName = nil,
    clicks = 0, created = 0, destroyed = 0, errors = 0,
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

function RunClearView.clear(state, g)
  cancelWaiter(state, g)
  for _, id in pairs(state.ids or {}) do
    if present(g, id) then
      if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
  end
  state.ids, state.texts, state.closeBtnId = {}, {}, nil
  state.phase, state.shown, state.clearId, state.left = "none", false, nil, nil
end

function RunClearView.isOpen(state)
  return state ~= nil and state.phase == "open" and state.shown == true
end

local function formatTime(seconds)
  local s = math.max(0, tonumber(seconds) or 0)
  local mins = math.floor(s / 60)
  local rem = s - mins * 60
  return ("%02d:%05.2f"):format(mins, rem)
end

local function seatLabel(names, s)
  return (names and names[s]) or Text.get("seat.label", s)
end

function RunClearView.seatsText(clear, seat, names)
  local parts = {}
  for s, st in ipairs(clear.closed or {}) do
    local label = seatLabel(names, s)
    if s == seat then label = Text.get("seat.you", label) end
    parts[#parts + 1] = Text.get("runclear.seat.entry", label, Text.get("runclear.seat." .. st))
  end
  return table.concat(parts, Text.get("runclear.seat.separator"))
end

-- Shared close callback (stock button waiter + direct test invocation, D037).
function RunClearView.clickClose(state, call)
  if type(call) ~= "function" then return nil, "no close callback" end
  state.clicks = (state.clicks or 0) + 1
  return call()
end

local function startWaiter(state, g, call)
  if type(g.thread) ~= "function" or type(g.waitUntil) ~= "function" or type(call) ~= "function" then return end
  local btnId = state.closeBtnId
  if not present(g, btnId) then return end
  local notifyFn = type(g.NotifyOnInteractOrControlPressed) == "function" and "both"
    or (type(g.NotifyOnInteract) == "function" and "interact" or nil)
  if not notifyFn then return end
  state.waiterGen = (state.waiterGen or 0) + 1
  local gen = state.waiterGen
  local notify = "H2TRunClear#" .. gen
  state.notifyName = notify
  pcall(g.thread, function()
    while state.waiterGen == gen and state.phase == "open" do
      if notifyFn == "both" then
        g.NotifyOnInteractOrControlPressed({ Ids = { btnId }, Names = { "Cancel" }, Notify = notify })
      else
        g.NotifyOnInteract({ Ids = { btnId }, Notify = notify })
      end
      g.waitUntil(notify)
      if state.waiterGen ~= gen or state.phase ~= "open" then return end
      if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/Menu Sounds/IrisMenuBack" }) end
      RunClearView.clickClose(state, call)
      return
    end
  end)
end

local function setBox(state, g, key, x, y, text, opts)
  local id = state.ids[key]
  if not present(g, id) then
    id = g.CreateScreenObstacle({ Name = opts.name or "BlankObstacle", Group = RunClearView.GROUP, X = x, Y = y, H2TView = true })
    if not present(g, id) then return nil end
    state.ids[key], state.texts[key] = id, nil
    state.created = state.created + 1
  end
  if state.texts[key] == text then return id end
  if state.texts[key] ~= nil and type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
  local box = {
    Id = id, Font = opts.font or "LatoBold", FontSize = opts.size or 24,
    Justification = opts.just or "Center", Color = opts.color or { 1, 1, 1, 1 },
    OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, ShadowColor = { 0, 0, 0, 1 },
    Group = RunClearView.GROUP, AutoSetDataProperties = false,
  }
  if opts.stockKey then box.Text = text else box.RawText = text end
  g.CreateTextBox(box)
  state.texts[key] = text
  return id
end

local function buildOpen(state, g, clear, seat, left, names, call)
  local cx, cy = center(g)
  local dim = g.CreateScreenObstacle({ Name = "rectangle01", Group = RunClearView.GROUP, X = cx, Y = cy, Scale = 9.0, H2TView = true })
  if present(g, dim) then
    state.ids.dim = dim; state.created = state.created + 1
    if type(g.SetColor) == "function" then pcall(g.SetColor, { Id = dim, Color = { 0.09, 0.055, 0.157, 0.8 } }) end
  end
  local bg = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = RunClearView.GROUP, X = cx, Y = cy, H2TView = true })
  if present(g, bg) then
    state.ids.bg = bg; state.created = state.created + 1
    local art = RunClearView.ILLUSTRATION[clear.kind] or RunClearView.ILLUSTRATION.underworld
    if type(g.SetAnimation) == "function" then pcall(g.SetAnimation, { DestinationId = bg, Name = art }) end
  end
  setBox(state, g, "title", cx, 95, Text.get("runclear.title." .. clear.kind),
    { font = "P22UndergroundSCMedium", size = 46, color = { 0.96, 1.0, 0.88, 1 } })
  if clear.msg then
    setBox(state, g, "msg", cx, 150, clear.msg,
      { font = "P22UndergroundSCLight", size = 24, color = { 0.55, 0.99, 0.94, 1 }, stockKey = true })
  end
  setBox(state, g, "time", cx, cy + 160, Text.get("runclear.time", formatTime(clear.time)),
    { size = 26, color = { 1.0, 0.91, 0.51, 1 } })
  if clear.shrine and clear.shrine > 0 then
    setBox(state, g, "shrine", cx, cy + 200, Text.get("runclear.shrine", clear.shrine),
      { size = 22, color = { 1.0, 0.82, 0.45, 1 } })
  end
  setBox(state, g, "seats", cx, cy + 250, RunClearView.seatsText(clear, seat, names),
    { size = 22, color = { 0.92, 0.92, 0.96, 1 } })
  if left then
    setBox(state, g, "timer", cx, cy + 290, Text.get("runclear.timer", math.ceil(math.max(0, left))),
      { size = 22, color = { 1, 0.85, 0.3, 1 } })
  end
  local btnId = setBox(state, g, "closeBtn", cx + 520, cy + 430, Text.get("runclear.button.close"),
    { name = "ContextualActionButton", size = 24, color = { 1, 1, 1, 1 } })
  if present(g, btnId) then
    state.closeBtnId = btnId
    if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = btnId }) end
  end
  state.phase, state.shown = "open", present(g, state.ids.title)
  if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/Leftovers/Menu Sounds/AscensionConfirm2" }) end
  startWaiter(state, g, call)
end

local function buildWaiting(state, g, clear, seat, left, names)
  local cx = center(g)
  local text = left and Text.get("runclear.waiting", math.ceil(math.max(0, left))) or Text.get("runclear.waiting.notimer")
  setBox(state, g, "wait", cx, 120, text, { size = 24, color = { 1, 0.88, 0.45, 1 } })
  setBox(state, g, "seats", cx, 156, RunClearView.seatsText(clear, seat, names), { size = 20, color = { 1, 1, 1, 1 } })
  state.phase, state.shown = "waiting", present(g, state.ids.wait)
end

-- Once per frame from newest.room.clear.
function RunClearView.update(state, g, clear, seat, now, receivedAt, names, call, inst)
  if state.inst ~= inst then
    RunClearView.clear(state, g)
    state.inst = inst
  end
  if not clear then
    if state.shown or next(state.ids) ~= nil then RunClearView.clear(state, g) end
    return
  end
  local left
  if clear.left ~= nil then
    left = math.max(0, clear.left - math.max(0, now - (receivedAt or now)))
  end
  state.left = left
  local mine = seat and clear.closed and clear.closed[seat] or "open"
  local wantPhase = mine == "closed" and "waiting" or "open"
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.phase, state.clearId, state.shown = wantPhase, clear.id, false
    return
  end
  local ok, err = pcall(function()
    if state.clearId ~= clear.id or state.phase ~= wantPhase then
      RunClearView.clear(state, g)
      state.inst, state.clearId, state.left = inst, clear.id, left
      if wantPhase == "open" then
        buildOpen(state, g, clear, seat, left, names, call)
      else
        buildWaiting(state, g, clear, seat, left, names)
      end
    else
      local cx, cy = center(g)
      if wantPhase == "open" then
        setBox(state, g, "seats", cx, cy + 250, RunClearView.seatsText(clear, seat, names),
          { size = 22, color = { 0.92, 0.92, 0.96, 1 } })
        if left then
          setBox(state, g, "timer", cx, cy + 290, Text.get("runclear.timer", math.ceil(math.max(0, left))),
            { size = 22, color = { 1, 0.85, 0.3, 1 } })
        end
      else
        local text = left and Text.get("runclear.waiting", math.ceil(math.max(0, left))) or Text.get("runclear.waiting.notimer")
        setBox(state, g, "wait", cx, 120, text, { size = 24, color = { 1, 0.88, 0.45, 1 } })
        setBox(state, g, "seats", cx, 156, RunClearView.seatsText(clear, seat, names), { size = 20, color = { 1, 1, 1, 1 } })
      end
    end
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
end

function RunClearView.lines(state, g, lines)
  local alive = 0
  for _, id in pairs(state and state.ids or {}) do if present(g, id) then alive = alive + 1 end end
  lines[#lines + 1] = ("runClearView shown=%s phase=%s id=%s left=%s closeBtn=%s alive=%d clicks=%d created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), tostring(state and state.phase or "none"),
    tostring(state and state.clearId or "none"),
    state and state.left and ("%.1f"):format(state.left) or "none",
    tostring(state and state.closeBtnId and present(g, state.closeBtnId) or false),
    alive, state and state.clicks or 0, state and state.created or 0, state and state.destroyed or 0,
    state and state.errors or 0, state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
end

return RunClearView
