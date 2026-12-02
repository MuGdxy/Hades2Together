-- Exit vote prompt (D039), drawn in every game window (guest and authority)
-- from the room.exit state of snap2 (D041: the prompt is state).
--
-- Display: stock screen obstacles with stock text boxes (UILogic.lua
-- CreateScreenObstacle 542, CreateTextBox / DestroyTextBox, the same calls the
-- stock screens use), in the stock HUD group Combat_UI. Stock buttons are only
-- pressed through an open stock screen (UILogic.lua HandleScreenInput 883-932),
-- which would take the controls away for the whole countdown; the Confirm and
-- Cancel buttons are therefore in the mod's in-game ImGui window, and call
-- the function given to draw():
-- the same function the CLI reaches (Client:exitVote on a guest,
-- Game:ExitVote on the authority; D037).

local Text = import("ui/text.lua")

local ExitPrompt = { GROUP = "Combat_UI", X = 960, Y = 150, LINE = 34 }

local KEYS = { "title", "timer", "votes" }

function ExitPrompt.new()
  return { ids = {}, texts = {}, created = 0, destroyed = 0, errors = 0 }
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

-- A send failure in this window's language (known reasons; others verbatim).
local REASON_KEYS = { ["seat not connected"] = "exit.error.offline", ["seat not assigned"] = "exit.error.offline" }
local function failure(reason)
  local key = REASON_KEYS[tostring(reason)]
  return Text.get("exit.sent.failed", key and Text.get(key) or tostring(reason))
end

-- ImGui buttons (rom.gui). call(op) -> sent, reason. Labels follow the window's
-- language; the ImGui ids after ## stay fixed.
function ExitPrompt.draw(state, ui, call)
  local exit = state.exit
  if not exit or exit.res then return end
  if ui.Begin(Text.get("exit.window") .. "###H2TExitVote") then
    for _, key in ipairs(KEYS) do
      if state.texts[key] then ui.TextUnformatted(state.texts[key]) end
    end
    local mine = state.seat and exit.votes[state.seat]
    if ui.Button(Text.get("exit.button.confirm") .. "##H2TExit") then
      local sent, reason = call("confirm")
      state.feedback = sent and Text.get("exit.sent.confirm") or failure(reason)
    end
    if ui.Button(Text.get("exit.button.cancel") .. "##H2TExitCancel") then
      local sent, reason = call("cancel")
      state.feedback = sent and Text.get("exit.sent.cancel") or failure(reason)
    end
    if mine then ui.TextUnformatted(Text.get("exit.mine", Text.get("exit.vote." .. mine))) end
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
