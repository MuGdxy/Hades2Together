-- Exit vote prompt (D039, D060-6), drawn in every game window (guest and
-- authority) from the room.exit state of snap2 (D041: the prompt is state).
--
-- Display & buttons: stock screen obstacles (CreateScreenObstacle) and stock
-- text boxes (CreateTextBox / DestroyTextBox) in the stock HUD group Combat_UI,
-- plus clickable stock ContextualActionButton Confirm/Cancel buttons wired via
-- NotifyOnInteract to the same function the CLI reaches (Client:exitVote on a
-- guest; D037). The optional ImGui draw() is only rendered when the H2M GUI is
-- open (guiOpen ~= false).

local Text = import("ui/text.lua")

local ExitPrompt = { GROUP = "Combat_UI", X = 960, Y = 150, LINE = 34, BTN_Y = 264, BTN_OFFSET_X = 190 }

local KEYS = { "title", "timer", "votes" }
local BTN_KEYS = { "confirmBtn", "cancelBtn" }

function ExitPrompt.new()
  return { ids = {}, texts = {}, buttons = {}, buttonById = {}, waiterGen = 0, notifyName = nil,
    clicks = 0, created = 0, destroyed = 0, errors = 0 }
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

-- Every line comes from this window's language (D065, ui/text.lua): the
-- snapshot carries the door id, the stock room and reward keys, vote enums and
-- player names; the reward is the stock reward text of this window.
local function seatLabel(names, s)
  return (names and names[s]) or Text.get("seat.label", s)
end

-- The three prompt lines for one room.exit record. left: seconds remaining
-- as shown now; names: display names by seat (optional).
function ExitPrompt.texts(exit, left, seat, names)
  local where = Text.get("exit.where.door", tostring(exit.door))
  if exit.to then where = Text.get("exit.where.to", where, exit.to) end
  if exit.reward then where = Text.get("exit.where.reward", where, Text.stock(exit.reward)) end
  local title = Text.get("exit.title", seatLabel(names, exit.initiator), where)
  local timer = exit.res and Text.get("exit.result", Text.get("exit.result." .. exit.res))
    or Text.get("exit.timer", math.ceil(math.max(0, left)))
  local parts = {}
  for s, vote in ipairs(exit.votes) do
    local label = seatLabel(names, s)
    if s == seat then label = Text.get("seat.you", label) end
    parts[#parts + 1] = Text.get("exit.vote.entry", label, Text.get("exit.vote." .. vote))
  end
  return { title = title, timer = timer, votes = table.concat(parts, Text.get("exit.vote.separator")) }
end

local function cancelWaiter(state, g)
  state.waiterGen = (state.waiterGen or 0) + 1
  if state.notifyName and type(g.killWaitUntilThreads) == "function" then
    pcall(g.killWaitUntilThreads, state.notifyName)
  end
  state.notifyName = nil
end

local function clearButtons(state, g)
  cancelWaiter(state, g)
  for _, key in ipairs(BTN_KEYS) do
    local id = state.ids[key]
    if present(g, id) then
      if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
    state.ids[key], state.texts[key] = nil, nil
  end
  state.buttons, state.buttonById = {}, {}
end

local function clear(state, g)
  clearButtons(state, g)
  for _, key in ipairs(KEYS) do
    local id = state.ids[key]
    if present(g, id) then
      if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
    state.ids[key], state.texts[key] = nil, nil
  end
end

local function setText(state, g, key, index, text)
  local id = state.ids[key]
  if not present(g, id) then
    local cx = type(g.ScreenCenterX) == "number" and g.ScreenCenterX or ExitPrompt.X
    id = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = ExitPrompt.GROUP,
      X = cx, Y = ExitPrompt.Y + (index - 1) * ExitPrompt.LINE, H2TView = true })
    if not present(g, id) then return end
    state.ids[key], state.texts[key] = id, nil
    state.created = state.created + 1
  end
  if state.texts[key] == text then return end
  if state.texts[key] ~= nil and type(g.DestroyTextBox) == "function" then g.DestroyTextBox({ Id = id }) end
  g.CreateTextBox({ Id = id, RawText = text, Font = "LatoBold", FontSize = index == 1 and 26 or 22,
    Justification = "Center", Color = index == 2 and { 1, 0.85, 0.3, 1 } or { 1, 1, 1, 1 }, OutlineThickness = 3,
    OutlineColor = { 0.04, 0.07, 0.08, 1 }, ShadowOffset = { 0, 2 }, ShadowColor = { 0, 0, 0, 1 },
    Group = ExitPrompt.GROUP, AutoSetDataProperties = false })
  state.texts[key] = text
end

-- A send failure in this window's language (known reasons; others verbatim).
local REASON_KEYS = { ["seat not connected"] = "exit.error.offline", ["seat not assigned"] = "exit.error.offline" }
local function failure(reason)
  local key = REASON_KEYS[tostring(reason)]
  return Text.get("exit.sent.failed", key and Text.get(key) or tostring(reason))
end

-- Shared click handler for stock Confirm/Cancel buttons and tests (D037: calls
-- the same Client:exitVote function as the CLI).
function ExitPrompt.click(state, op, call)
  if (op ~= "confirm" and op ~= "cancel") or type(call) ~= "function" then return nil, "no exit callback" end
  state.clicks = (state.clicks or 0) + 1
  local sent, reason = call(op)
  state.feedback = sent and Text.get("exit.sent." .. op) or failure(reason)
  return sent, reason
end

local function startButtonWaiter(state, g, call)
  if type(g.thread) ~= "function" or type(g.NotifyOnInteract) ~= "function" or type(g.waitUntil) ~= "function" then
    return
  end
  if type(call) ~= "function" then return end
  local ids = {}
  for _, op in ipairs({ "confirm", "cancel" }) do
    local id = state.buttons[op]
    if present(g, id) then ids[#ids + 1] = id end
  end
  if #ids == 0 then return end
  state.waiterGen = (state.waiterGen or 0) + 1
  local gen = state.waiterGen
  local notify = "H2TExitVote#" .. gen
  state.notifyName = notify
  pcall(g.thread, function()
    while state.waiterGen == gen and state.exit and not state.exit.res do
      g.NotifyOnInteract({ Ids = ids, Notify = notify })
      g.waitUntil(notify)
      if state.waiterGen ~= gen or not state.exit or state.exit.res then return end
      local hit = type(g.NotifyResultsTable) == "table" and g.NotifyResultsTable[notify] or nil
      local op = hit and state.buttonById[hit]
      if op then
        if type(g.PlaySound) == "function" then
          pcall(g.PlaySound, { Name = op == "confirm" and "/SFX/Menu Sounds/GodBoonInteract" or "/SFX/Menu Sounds/IrisMenuBack" })
        end
        ExitPrompt.click(state, op, call)
      end
    end
  end)
end

local function ensureButtons(state, g, call)
  local cx = type(g.ScreenCenterX) == "number" and g.ScreenCenterX or ExitPrompt.X
  local specs = {
    { op = "confirm", key = "confirmBtn", x = cx - ExitPrompt.BTN_OFFSET_X, anim = "NarrativeScreenButton_Confirm",
      label = Text.get("exit.button.confirm"), color = { 0.85, 1.0, 0.85, 1 } },
    { op = "cancel", key = "cancelBtn", x = cx + ExitPrompt.BTN_OFFSET_X, anim = "NarrativeScreenButton_Cancel",
      label = Text.get("exit.button.cancel"), color = { 1.0, 0.82, 0.82, 1 } },
  }
  local rebuilt = false
  state.buttons = state.buttons or {}
  state.buttonById = state.buttonById or {}
  for _, spec in ipairs(specs) do
    local id = state.ids[spec.key]
    if not present(g, id) then
      id = g.CreateScreenObstacle({ Name = "ContextualActionButton", Animation = spec.anim, Group = ExitPrompt.GROUP,
        X = spec.x, Y = ExitPrompt.BTN_Y, Scale = 0.72, H2TView = true })
      if present(g, id) then
        state.ids[spec.key], state.texts[spec.key] = id, nil
        state.created = state.created + 1
        state.buttons[spec.op] = id
        state.buttonById[id] = spec.op
        if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = id }) end
        rebuilt = true
      end
    end
    if present(g, id) and state.texts[spec.key] ~= spec.label then
      if state.texts[spec.key] ~= nil and type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
      g.CreateTextBox({ Id = id, RawText = spec.label, Font = "LatoBold", FontSize = 20,
        Justification = "Center", VerticalJustification = "Center", OffsetY = -3, Color = spec.color,
        OutlineThickness = 2, OutlineColor = { 0.04, 0.07, 0.08, 1 }, Group = ExitPrompt.GROUP, AutoSetDataProperties = false })
      state.texts[spec.key] = spec.label
    end
  end
  if rebuilt then startButtonWaiter(state, g, call) end
end

-- Once per frame. exit: room.exit of the newest snapshot (nil: no prompt);
-- receivedAt: when that snapshot arrived (the countdown runs on locally);
-- call: optional Client:exitVote callback for stock clickable buttons (D037).
function ExitPrompt.update(state, g, exit, seat, now, receivedAt, names, call)
  state.exit, state.seat, state.call = exit, seat, call
  if not exit then
    if state.shown or next(state.ids) ~= nil then clear(state, g) end
    state.shown, state.voteId, state.left = false, nil, nil
    return
  end
  local left = exit.left - math.max(0, now - (receivedAt or now))
  state.left = math.max(0, left)
  if state.voteId ~= exit.id then clear(state, g) end
  state.voteId = exit.id
  local texts = ExitPrompt.texts(exit, left, seat, names)
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown, state.pending = false, texts
    return
  end
  local ok, err = pcall(function()
    for index, key in ipairs(KEYS) do setText(state, g, key, index, texts[key]) end
    if seat ~= nil and not exit.res and type(call) == "function" then
      ensureButtons(state, g, call)
    elseif next(state.buttons or {}) ~= nil then
      clearButtons(state, g)
    end
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  state.shown = ok and present(g, state.ids.title)
end

-- Debug-only ImGui fallback (only drawn when the H2M GUI is open, guiOpen ~= false).
-- Labels follow the window's language; the ImGui ids after ## stay fixed.
function ExitPrompt.draw(state, ui, call, guiOpen)
  if guiOpen == false then return end
  local exit = state.exit
  if not exit or exit.res then return end
  if ui.Begin(Text.get("exit.window") .. "###H2TExitVote") then
    for _, key in ipairs(KEYS) do
      if state.texts[key] then ui.TextUnformatted(state.texts[key]) end
    end
    local mine = state.seat and exit.votes[state.seat]
    if ui.Button(Text.get("exit.button.confirm") .. "##H2TExit") then
      ExitPrompt.click(state, "confirm", call)
    end
    if ui.Button(Text.get("exit.button.cancel") .. "##H2TExitCancel") then
      ExitPrompt.click(state, "cancel", call)
    end
    if mine then ui.TextUnformatted(Text.get("exit.mine", Text.get("exit.vote." .. mine))) end
    if state.feedback then ui.TextUnformatted(state.feedback) end
  end
  ui.End()
end

-- Readback (view status / authority status): component ids and exact texts.
function ExitPrompt.lines(state, g, lines)
  local exit = state and state.exit
  local btnCount = 0
  for _, id in pairs(state and state.buttons or {}) do if present(g, id) then btnCount = btnCount + 1 end end
  lines[#lines + 1] = ("exitPrompt shown=%s vote=%s left=%s buttons=%d clicks=%d created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), tostring(exit and exit.id or "none"),
    state and state.left and ("%.1f"):format(state.left) or "none", btnCount, state and state.clicks or 0,
    state and state.created or 0, state and state.destroyed or 0, state and state.errors or 0,
    state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
  lines[#lines + 1] = Text.line()
  for _, key in ipairs(KEYS) do
    local id = state and state.ids[key]
    if id then
      lines[#lines + 1] = ("exitPromptText key=%s id=%d exists=%s text=%s"):format(key, id,
        tostring(present(g, id)), tostring(state.texts[key]))
    end
  end
end

return ExitPrompt
