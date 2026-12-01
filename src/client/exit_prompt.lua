-- Exit vote prompt (D039), drawn in every game window (guest and authority)
-- from the room.exit state of snap2 (D041: the prompt is state).
--
-- Display: stock screen obstacles with stock text boxes (UILogic.lua
-- CreateScreenObstacle 542, CreateTextBox / DestroyTextBox, the same calls the
-- stock screens use), in the stock HUD group Combat_UI. Stock buttons are only
-- pressed through an open stock screen (UILogic.lua HandleScreenInput 883-932),
-- which would take the controls away for the whole countdown; the Confirm and
-- Cancel buttons are therefore in the mod's in-game ImGui window (the same
-- surface as client/boon_menu.lua), and call the function given to draw():
-- the same function the CLI reaches (Client:exitVote on a guest,
-- Game:ExitVote on the authority; D037).

local ExitPrompt = { GROUP = "Combat_UI", X = 960, Y = 150, LINE = 34 }

local KEYS = { "title", "timer", "votes" }

function ExitPrompt.new()
  return { ids = {}, texts = {}, created = 0, destroyed = 0, errors = 0 }
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local VOTE_TEXT = { confirm = "confirmed", cancel = "cancelled", pending = "undecided", offline = "offline" }
local RESULT_TEXT = { go = "all confirmed - leaving", void = "cancelled by everyone", timeout = "time is up - everyone goes" }

-- The three prompt lines for one room.exit record. left: seconds remaining
-- as shown now; names: display names by seat (optional).
function ExitPrompt.texts(exit, left, seat, names)
  local where = "door " .. exit.door
  if exit.to then where = where .. " -> " .. exit.to end
  if exit.reward then where = where .. " (" .. exit.reward .. ")" end
  local who = (names and names[exit.initiator]) or ("Seat " .. exit.initiator)
  local title = "Exit vote by " .. who .. ": " .. where
  local timer = exit.res and ("Result: " .. RESULT_TEXT[exit.res])
    or ("Time left " .. math.ceil(math.max(0, left)) .. " s")
  local parts = {}
  for s, vote in ipairs(exit.votes) do
    local label = (names and names[s]) or ("Seat " .. s)
    if s == seat then label = label .. " (you)" end
    parts[#parts + 1] = label .. " " .. VOTE_TEXT[vote]
  end
  return { title = title, timer = timer, votes = table.concat(parts, " | ") }
end

local function clear(state, g)
  for _, key in ipairs(KEYS) do
    local id = state.ids[key]
    if present(g, id) then g.Destroy({ Id = id }); state.destroyed = state.destroyed + 1 end
    state.ids[key], state.texts[key] = nil, nil
  end
end

local function setText(state, g, key, index, text)
  local id = state.ids[key]
  if not present(g, id) then
    id = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = ExitPrompt.GROUP,
      X = ExitPrompt.X, Y = ExitPrompt.Y + (index - 1) * ExitPrompt.LINE, H2TView = true })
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

-- Once per frame. exit: room.exit of the newest snapshot (nil: no prompt);
-- receivedAt: when that snapshot arrived (the countdown runs on locally).
function ExitPrompt.update(state, g, exit, seat, now, receivedAt, names)
  state.exit, state.seat = exit, seat
  if not exit then
    if state.shown then clear(state, g) end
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
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  state.shown = ok and present(g, state.ids.title)
end

-- ImGui buttons (rom.gui). call(op) -> sent, reason.
function ExitPrompt.draw(state, ui, call)
  local exit = state.exit
  if not exit or exit.res then return end
  if ui.Begin("Hades2Together | Exit vote") then
    for _, key in ipairs(KEYS) do
      if state.texts[key] then ui.TextUnformatted(state.texts[key]) end
    end
    local mine = state.seat and exit.votes[state.seat]
    if ui.Button("Confirm##H2TExit") then
      local sent, reason = call("confirm")
      state.feedback = sent and "Confirm sent" or tostring(reason)
    end
    if ui.Button("Cancel##H2TExit") then
      local sent, reason = call("cancel")
      state.feedback = sent and "Cancel sent" or tostring(reason)
    end
    if mine then ui.TextUnformatted("Your vote: " .. mine) end
    if state.feedback then ui.TextUnformatted(state.feedback) end
  end
  ui.End()
end

-- Readback (view status / authority status): component ids and exact texts.
function ExitPrompt.lines(state, g, lines)
  local exit = state and state.exit
  lines[#lines + 1] = ("exitPrompt shown=%s vote=%s left=%s created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), tostring(exit and exit.id or "none"),
    state and state.left and ("%.1f"):format(state.left) or "none", state and state.created or 0,
    state and state.destroyed or 0, state and state.errors or 0,
    state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
  for _, key in ipairs(KEYS) do
    local id = state and state.ids[key]
    if id then
      lines[#lines + 1] = ("exitPromptText key=%s id=%d exists=%s text=%s"):format(key, id,
        tostring(present(g, id)), tostring(state.texts[key]))
    end
  end
end

return ExitPrompt
