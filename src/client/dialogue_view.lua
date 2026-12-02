-- Dialogue line (D056) and choice vote (D057) in every guest window, drawn
-- from the room.dlg state of snap2 (D041: the dialogue is state).
--
-- Display: the stock dialogue look with the stock screen calls
-- (NarrativeLogic.lua DisplayTextLine 724-868, 900-918): a portrait obstacle
-- (BlankObstacle + the portrait animation) at ScreenCenter -490/+105, the
-- speech bubble ("DialogueSpeechBubble", or the line's box animation) or the
-- narration bubble ("NarrationBubble") at ScreenCenter +198/+264, the speaker
-- nameplate (CaesarDressing 32) and the line text with the stock
-- ScreenData.Dialog DialogueText arguments (help text key or raw text). The
-- choices are shown as text below the bubble with the vote state.
-- Nothing here runs the stock narrative: no PlayTextLines, no TextLinesRecord,
-- no speech record (D040; the guest gate refuses PlayTextLines).
--
-- Buttons: stock choice buttons only work inside the stock dialogue screen
-- (NotifyOnInteract on its ChoiceIds), so Advance and the option buttons are
-- in the mod's ImGui window and call the function given to draw(): the same
-- function the CLI reaches (Client:talk on a guest, Game:Talk on the
-- authority; D037).

local DialogueView = { GROUP = "Combat_Menu", CHOICE_Y = 410, CHOICE_LINE = 38 }

function DialogueView.new()
  return { ids = {}, texts = {}, packages = {}, created = 0, destroyed = 0, errors = 0, shownLines = 0 }
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function center(g)
  return type(g.ScreenCenterX) == "number" and g.ScreenCenterX or 960,
    type(g.ScreenCenterY) == "number" and g.ScreenCenterY or 540
end

local function clear(state, g)
  for key, id in pairs(state.ids) do
    if present(g, id) then
      if type(g.DestroyTextBox) == "function" and (state.texts[key] ~= nil or key == "box") then pcall(g.DestroyTextBox, { Id = id }) end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
  end
  state.ids, state.texts = {}, {}
end

local function obstacle(state, g, key, name, x, y)
  local id = g.CreateScreenObstacle({ Name = name, Group = DialogueView.GROUP, X = x, Y = y, H2TView = true })
  if present(g, id) then
    state.ids[key] = id
    state.created = state.created + 1
  end
  return id
end

-- Text on component `key`; text = { key = helpTextKey } or { raw = text }.
-- The line text is on the bubble itself (stock DisplayTextLine data.Id =
-- screen.BackgroundId): onto = the component key that carries it.
local function setText(state, g, key, text, args, onto)
  local id = state.ids[onto or key]
  if not present(g, id) then return end
  local label = text.key or text.raw
  if state.texts[key] == label then return end
  if state.texts[key] ~= nil and type(g.DestroyTextBox) == "function" then g.DestroyTextBox({ Id = id }) end
  local box = {}
  for k, v in pairs(args) do box[k] = v end
  box.Id, box.Text, box.RawText = id, text.key, text.raw
  g.CreateTextBox(box)
  state.texts[key] = label
end

local VOTE_TEXT = { [-1] = "offline", [0] = "undecided" }

-- The vote line (raw text): votes per seat, time left or the result.
function DialogueView.voteText(dlg, left, seat, names)
  local vote = dlg.vote
  if not vote then return nil end
  local parts = {}
  for s, v in ipairs(vote.votes) do
    local label = (names and names[s]) or ("Seat " .. s)
    if s == seat then label = label .. " (you)" end
    parts[#parts + 1] = label .. " " .. (VOTE_TEXT[v] or ("option " .. v))
  end
  local tail
  if vote.res then tail = "Result: option " .. vote.res
  elseif vote.dec then tail = "Time is up: " .. ((names and names[vote.dec]) or ("Seat " .. vote.dec)) .. " decides"
  else tail = "Time left " .. math.ceil(math.max(0, left)) .. " s" end
  return table.concat(parts, " | ") .. " -- " .. tail
end

local function lineKey(dlg)
  return dlg.id .. ":" .. dlg.n .. ":" .. tostring(dlg.key or dlg.raw)
end

local function build(state, g, dlg, colors)
  local cx, cy = center(g)
  local narration = dlg.nar == true or dlg.pt == nil
  local boxX = dlg.pt and 198 or 0
  -- The portrait shows whenever the line has one, narration included (stock 724-799).
  if dlg.pt then
    -- The portrait art is in the character's package (Content/Packages/<Name>.pkg,
    -- Portrait_<Name>_...); the authority loaded it with its encounter.
    local character = dlg.pt:match("^Portrait_(%a+)_")
    if character and type(g.LoadPackages) == "function" and not state.packages[character] then
      state.packages[character] = pcall(g.LoadPackages, { Name = character, IgnoreAssert = true }) and "loaded" or "failed"
    end
    local id = obstacle(state, g, "portrait", "BlankObstacle", cx - 490, cy + 105)
    if present(g, id) then g.SetAnimation({ DestinationId = id, Name = dlg.pt }) end
  end
  if narration then
    -- Stock 853-862: the NarrationBubble obstacle, the line's box animation played on it.
    local id = obstacle(state, g, "box", "NarrationBubble", cx + boxX, cy + 264)
    if dlg.box and present(g, id) then g.SetAnimation({ DestinationId = id, Name = dlg.box }) end
  else
    -- Stock 803-805: the speech bubble obstacle is the box animation itself.
    obstacle(state, g, "box", dlg.box or "DialogueSpeechBubble", cx + boxX, cy + 264)
  end
  if not narration and dlg.sp then
    obstacle(state, g, "nameplate", "BlankObstacle", cx - 12, cy + 103)
    setText(state, g, "nameplate", { key = dlg.sp }, { FontSize = 32, Font = "CaesarDressing", Justification = "CENTER",
      Color = colors.speaker, ShadowBlur = 1, ShadowColor = { 0, 0, 0, 0 }, ShadowOffset = { 0, 3 }, Group = DialogueView.GROUP })
  end
  local args = {}
  local stock = g.ScreenData and g.ScreenData.Dialog and g.ScreenData.Dialog.ComponentData
    and g.ScreenData.Dialog.ComponentData.DialogueText and g.ScreenData.Dialog.ComponentData.DialogueText.TextArgs
  for k, v in pairs(type(stock) == "table" and stock or {}) do args[k] = v end
  args.Width, args.OffsetX, args.OffsetY = 833, -397, narration and 35 or 45
  args.FontSize, args.VerticalJustification = 24, "CENTER"
  args.Color = narration and colors.narration or colors.text
  args.DataProperties = nil
  setText(state, g, "text", { key = dlg.key, raw = dlg.raw }, args, "box")
  for k, choice in ipairs(dlg.ch or {}) do
    obstacle(state, g, "choice" .. k, "BlankObstacle", cx + boxX, cy + DialogueView.CHOICE_Y + (k - 1) * DialogueView.CHOICE_LINE)
    setText(state, g, "choice" .. k, { key = choice }, { FontSize = 24, Font = "LatoBold", Justification = "CENTER",
      Color = colors.choice, OutlineThickness = 3, OutlineColor = { 0.04, 0.07, 0.08, 1 }, Group = DialogueView.GROUP })
  end
  if dlg.ch then
    obstacle(state, g, "vote", "BlankObstacle", cx + boxX, cy + DialogueView.CHOICE_Y + #dlg.ch * DialogueView.CHOICE_LINE)
  end
end

-- Once per frame. dlg: room.dlg of the newest snapshot (nil: no dialogue);
-- receivedAt: when that snapshot arrived (the vote countdown runs on locally).
function DialogueView.update(state, g, dlg, seat, now, receivedAt, names)
  state.dlg, state.seat = dlg, seat
  state.packages = state.packages or {}
  if not dlg or dlg.n == 0 or (dlg.key == nil and dlg.raw == nil) then
    if state.shown or next(state.ids) then clear(state, g) end
    state.shown, state.lineKey, state.left = false, nil, nil
    return
  end
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    return
  end
  local colors = {
    text = g.Color and g.Color.DialogueText or { 0.1, 0.1, 0.1, 1 },
    narration = g.Color and g.Color.NarrationText or { 1, 1, 1, 1 },
    speaker = g.Color and g.Color.DialogueSpeakerName or { 1, 1, 1, 1 },
    choice = { 1, 0.85, 0.3, 1 },
  }
  local ok, err = pcall(function()
    local key = lineKey(dlg)
    if state.lineKey ~= key then
      clear(state, g)
      state.lineKey = key
      state.shownLines = state.shownLines + 1
      build(state, g, dlg, colors)
    end
    if dlg.vote then
      local left = dlg.vote.left - math.max(0, now - (receivedAt or now))
      state.left = math.max(0, left)
      setText(state, g, "vote", { raw = DialogueView.voteText(dlg, left, seat, names) }, { FontSize = 20,
        Font = "LatoBold", Justification = "CENTER", Color = { 1, 1, 1, 1 }, OutlineThickness = 3,
        OutlineColor = { 0.04, 0.07, 0.08, 1 }, Group = DialogueView.GROUP })
    end
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  state.shown = ok and present(g, state.ids.box)
end

-- ImGui buttons (rom.gui). call(op, k) -> sent, reason.
function DialogueView.draw(state, ui, call)
  local dlg = state.dlg
  if not dlg or not dlg.wait or dlg.wait == "none" then return end
  if ui.Begin("Hades2Together | Dialogue") then
    ui.TextUnformatted(("%s line %d (%s)"):format(dlg.name, dlg.n, tostring(dlg.sp or "narration")))
    if dlg.wait == "advance" then
      if state.seat == dlg.by then
        if ui.Button("Continue##H2TTalk") then
          local sent, reason = call("advance")
          state.feedback = sent and "Continue sent" or tostring(reason)
        end
      else
        ui.TextUnformatted("Seat " .. dlg.by .. " moves this dialogue on")
      end
    elseif dlg.wait == "choice" then
      for k, choice in ipairs(dlg.ch or {}) do
        if ui.Button(k .. ". " .. choice .. "##H2TTalk" .. k) then
          local sent, reason = call("vote", k)
          state.feedback = sent and ("Vote " .. k .. " sent") or tostring(reason)
        end
      end
      if state.texts.vote then ui.TextUnformatted(state.texts.vote) end
    end
    if state.feedback then ui.TextUnformatted(state.feedback) end
  end
  ui.End()
end

local function words(value)
  return value == nil and "none" or (tostring(value):gsub("%s", "_"))
end

-- Readback (view status): the state drawn and each component's id, whether it
-- exists and its text.
function DialogueView.lines(state, g, lines)
  local dlg = state and state.dlg
  lines[#lines + 1] = ("talkView shown=%s id=%s n=%s name=%s by=%s wait=%s key=%s speaker=%s portrait=%s narration=%s choices=%s votes=%s res=%s left=%s lines=%d created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), tostring(dlg and dlg.id or "none"), tostring(dlg and dlg.n or "none"),
    words(dlg and dlg.name), tostring(dlg and dlg.by or "none"), tostring(dlg and dlg.wait or "none"),
    words(dlg and (dlg.key or (dlg.raw and "raw"))), words(dlg and dlg.sp), words(dlg and dlg.pt),
    tostring(dlg and dlg.nar == true), dlg and dlg.ch and table.concat(dlg.ch, "|") or "none",
    dlg and dlg.vote and table.concat(dlg.vote.votes, ",") or "none", tostring(dlg and dlg.vote and dlg.vote.res or "none"),
    state and state.left and ("%.1f"):format(state.left) or "none", state and state.shownLines or 0,
    state and state.created or 0, state and state.destroyed or 0, state and state.errors or 0,
    state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
  local keys = {}
  for key in pairs(state and state.ids or {}) do keys[#keys + 1] = key end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local id = state.ids[key]
    lines[#lines + 1] = ("talkViewPart key=%s id=%d exists=%s text=%s"):format(key, id, tostring(present(g, id)),
      words(state.texts[key == "box" and "text" or key]))
  end
end

return DialogueView
