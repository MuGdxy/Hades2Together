-- The shared dialogue (D075: main story dialogues and gifts, room events,
-- boss intros) and its choice vote (D057) in every guest window, drawn from
-- the room.dlg state of snap2 (D041: the dialogue is state; D078: the
-- authority shows nothing, every window presents it by keys). A private
-- dialogue is not here: it plays on its seat's guest with the stock narrative
-- (client/talk_local.lua).
--
-- Voice: each window plays the line's stock voice cue (PlaySpeechCue, as
-- DisplayTextLine 928). A line the script advances itself (au) is timed by
-- presentation (D079): the reporting window (ad: the initiator, or the
-- representative seat once the initiator is offline) reports the end of its
-- voice (stock AutoAdvanceNarration 1103-1110: waitUntil(cue), or 3 s for
-- /EmptyCue) through the advance message; a window that takes the report over
-- mid-line plays the line again and reports its end.
--
-- Display: the stock dialogue look with the stock screen calls
-- (NarrativeLogic.lua DisplayTextLine 724-868, 900-918): a portrait obstacle
-- (BlankObstacle + the portrait animation) at ScreenCenter -490/+105, the
-- speech bubble ("DialogueSpeechBubble", or the line's box animation) or the
-- narration bubble ("NarrationBubble") at ScreenCenter +198/+264, the speaker
-- nameplate (CaesarDressing 32) and the line text with the stock
-- ScreenData.Dialog DialogueText arguments (help text key or raw text). The
-- choices are shown as text below the bubble with the vote state.
-- Nothing here runs the stock narrative: no PlayTextLines, no TextLinesRecord
-- (the guest gate refuses PlayTextLines outside a local private dialogue).
--
-- Buttons: stock ContextualActionButton components (NarrativeData.lua ChoiceButtons)
-- for Continue (initiator when wait == "advance") and option voting (initiator or
-- main-story vote when wait == "choice"), wired via NotifyOnInteract to the same
-- function the CLI reaches (Client:talk; D037). ImGui draw() is debug-only when
-- the H2M GUI is open (guiOpen ~= false).

-- PORTRAIT_EXIT: the stock wait between a portrait's _Exit animation and the
-- next portrait or its Destroy (NarrativeLogic.lua 737-738 PortraitExitWait 0.3,
-- 266-282 the close: _Exit, waits, Destroy).
local DialogueView = { GROUP = "Combat_Menu", CHOICE_Y = 395, CHOICE_LINE = 58, PORTRAIT_EXIT = 0.3 }

function DialogueView.new()
  return { ids = {}, texts = {}, packages = {}, created = 0, destroyed = 0, errors = 0, shownLines = 0,
    portrait = nil, portraitNext = nil, dying = {}, portraitExits = 0,
    buttons = {}, buttonById = {}, waiterGen = 0, notifyName = nil, clicks = 0 }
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

local function clear(state, g)
  cancelWaiter(state, g)
  for key, id in pairs(state.ids) do
    if present(g, id) then
      if type(g.DestroyTextBox) == "function" and (state.texts[key] ~= nil or key == "box") then pcall(g.DestroyTextBox, { Id = id }) end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
  end
  state.ids, state.texts, state.buttons, state.buttonById = {}, {}, {}, {}
end

-- The portrait, as the stock dialogue screen keeps it (NarrativeLogic.lua
-- 731-770, 266-282): one obstacle for the whole dialogue whose animation is
-- swapped; a different portrait first plays the old one's _Exit animation and
-- the new one is set after PORTRAIT_EXIT; at the end (and on any interruption:
-- the dialogue gone from room.dlg, another dialogue) it plays _Exit and is
-- destroyed after PORTRAIT_EXIT. Destroying it without its _Exit left pieces of
-- the portrait art on screen (lead, run 29 videos).
local function portraitExit(state, g, now)
  local p = state.portrait
  state.portrait, state.portraitNext = nil, nil
  if not p then return end
  if present(g, p.id) then
    pcall(g.SetAnimation, { DestinationId = p.id, Name = p.anim .. "_Exit" })
    state.portraitExits = (state.portraitExits or 0) + 1
  end
  state.dying = state.dying or {}
  state.dying[#state.dying + 1] = { id = p.id, at = now + DialogueView.PORTRAIT_EXIT }
end

local function portraitShow(state, g, dlg, now)
  if state.portrait and state.portrait.dlg ~= dlg.id then portraitExit(state, g, now) end
  if not dlg.pt then return end -- a line without a portrait keeps the current one (stock)
  -- The portrait art is in the character's package (Content/Packages/<Name>.pkg,
  -- Portrait_<Name>_...); the authority loaded it with its encounter.
  local character = dlg.pt:match("^Portrait_(%a+)_")
  if character and type(g.LoadPackages) == "function" and not state.packages[character] then
    state.packages[character] = pcall(g.LoadPackages, { Name = character, IgnoreAssert = true }) and "loaded" or "failed"
  end
  local p = state.portrait
  if p and present(g, p.id) then
    if p.anim ~= dlg.pt then
      g.SetAnimation({ DestinationId = p.id, Name = p.anim .. "_Exit" })
      state.portraitExits = (state.portraitExits or 0) + 1
      state.portraitNext = { anim = dlg.pt, at = now + DialogueView.PORTRAIT_EXIT }
      p.anim = dlg.pt
    end
    return
  end
  local cx, cy = center(g)
  local id = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = DialogueView.GROUP, X = cx - 490, Y = cy + 105, H2TView = true })
  if not present(g, id) then return end
  state.created = state.created + 1
  g.SetAnimation({ DestinationId = id, Name = dlg.pt })
  state.portrait = { id = id, anim = dlg.pt, dlg = dlg.id }
end

-- Every frame: the pending portrait swap and the exiting portraits' Destroy.
local function portraitTick(state, g, now)
  local nextP, p = state.portraitNext, state.portrait
  if nextP and now >= nextP.at then
    state.portraitNext = nil
    if p and present(g, p.id) then g.SetAnimation({ DestinationId = p.id, Name = nextP.anim }) end
  end
  local keep = {}
  for _, d in ipairs(state.dying or {}) do
    if now >= d.at then
      if present(g, d.id) then g.Destroy({ Id = d.id }); state.destroyed = state.destroyed + 1 end
    else
      keep[#keep + 1] = d
    end
  end
  state.dying = keep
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

-- H2T's own words on the dialogue view (D065): keys of ui/strings.lua in this
-- window's language (ui/text.lua). Stock text never goes through this: it
-- travels as keys and is resolved by the stock localization.
local Text = import("ui/text.lua")

-- A stock display name key (an NPC's stock name) in this window's language.
function DialogueView.stockText(key)
  return Text.stock(key)
end

function DialogueView.text(key, ...)
  return Text.get(key, ...)
end
local T = DialogueView.text

-- A seat's label: its player name, else the seat label in this window's language.
local function seatLabel(names, s)
  return (names and names[s]) or Text.get("seat.label", s)
end

-- The vote line (raw text): votes per seat, time left or the result.
function DialogueView.voteText(dlg, left, seat, names)
  local vote = dlg.vote
  if not vote then return nil end
  local parts = {}
  for s, v in ipairs(vote.votes) do
    local label = seatLabel(names, s)
    if s == seat then label = label .. T("talk.vote.you") end
    if v == -1 then parts[#parts + 1] = T("talk.vote.offline", label)
    elseif v == 0 then parts[#parts + 1] = T("talk.vote.undecided", label)
    else parts[#parts + 1] = T("talk.vote.option", label, v) end
  end
  local tail
  if vote.res then tail = T("talk.vote.result", vote.res)
  elseif vote.dec then tail = T("talk.vote.timeup", seatLabel(names, vote.dec))
  else tail = T("talk.vote.left", math.ceil(math.max(0, left))) end
  return table.concat(parts, " | ") .. " -- " .. tail
end

-- The shared dialogue of room.dlg and how this window takes part: "own"
-- (its seat is the initiator: advances, chooses) or "shared" (watches, votes
-- on a main story choice).
function DialogueView.pick(dlg, seat)
  if type(dlg) ~= "table" or not dlg.id then return nil end
  return dlg, dlg.by == seat and "own" or "shared"
end

local function lineKey(dlg)
  return dlg.id .. ":" .. dlg.n .. ":" .. tostring(dlg.key or dlg.raw)
end

-- Shared click handler for stock Continue / option buttons and tests (D037:
-- calls the same Client:talk function as the CLI).
function DialogueView.click(state, op, k, call)
  if type(call) ~= "function" then return nil, "no talk callback" end
  state.clicks = (state.clicks or 0) + 1
  local sent, reason = call(op, k)
  state.feedback = sent and T("talk.hint.sent") or tostring(reason)
  return sent, reason
end

local function startButtonWaiter(state, g, call)
  if type(g.thread) ~= "function" or type(g.NotifyOnInteract) ~= "function" or type(g.waitUntil) ~= "function" then
    return
  end
  if type(call) ~= "function" then return end
  local ids = {}
  for id in pairs(state.buttonById or {}) do
    if present(g, id) then ids[#ids + 1] = id end
  end
  if #ids == 0 then return end
  table.sort(ids)
  state.waiterGen = (state.waiterGen or 0) + 1
  local gen = state.waiterGen
  local notify = "H2TDialogueBtn#" .. gen
  state.notifyName = notify
  local lineKeyNow = state.lineKey
  pcall(g.thread, function()
    while state.waiterGen == gen and state.lineKey == lineKeyNow do
      g.NotifyOnInteract({ Ids = ids, Notify = notify })
      g.waitUntil(notify)
      if state.waiterGen ~= gen or state.lineKey ~= lineKeyNow then return end
      local hit = type(g.NotifyResultsTable) == "table" and g.NotifyResultsTable[notify] or nil
      local action = hit and state.buttonById[hit]
      if action then
        if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/Menu Sounds/GodBoonInteract" }) end
        DialogueView.click(state, action.op, action.k, call)
        if action.op == "advance" then return end
      end
    end
  end)
end

local function build(state, g, dlg, colors, seat, names, talk)
  local cx, cy = center(g)
  local narration = dlg.nar == true or dlg.pt == nil
  local boxX = (dlg.pt or state.portrait) and 198 or 0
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
  state.buttons, state.buttonById = {}, {}
  local canChoose = dlg.wait == "choice" and (seat == dlg.by or dlg.vote ~= nil)
  for k, choice in ipairs(dlg.ch or {}) do
    local y = cy + DialogueView.CHOICE_Y + (k - 1) * DialogueView.CHOICE_LINE
    if canChoose then
      local id = g.CreateScreenObstacle({ Name = "ContextualActionButton", Animation = "NarrativeScreenButton_Confirm",
        Group = DialogueView.GROUP, X = cx + boxX, Y = y, Scale = 0.82, H2TView = true })
      if present(g, id) then
        state.ids["choice" .. k] = id
        state.created = state.created + 1
        state.buttons["choice" .. k] = id
        state.buttonById[id] = { op = "vote", k = k }
        if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = id }) end
        setText(state, g, "choice" .. k, { raw = Text.get("talk.button.option", k, Text.stock(choice)) }, {
          FontSize = 22, Font = "LatoBold", Justification = "CENTER", VerticalJustification = "CENTER", OffsetY = -3,
          Color = colors.choice, OutlineThickness = 3, OutlineColor = { 0.04, 0.07, 0.08, 1 }, Group = DialogueView.GROUP,
          AutoSetDataProperties = false })
      end
    else
      obstacle(state, g, "choice" .. k, "BlankObstacle", cx + boxX, y)
      setText(state, g, "choice" .. k, { key = choice }, { FontSize = 24, Font = "LatoBold", Justification = "CENTER",
        Color = colors.choice, OutlineThickness = 3, OutlineColor = { 0.04, 0.07, 0.08, 1 }, Group = DialogueView.GROUP })
    end
  end
  if dlg.ch then
    obstacle(state, g, "vote", "BlankObstacle", cx + boxX, cy + DialogueView.CHOICE_Y + #dlg.ch * DialogueView.CHOICE_LINE)
  elseif dlg.wait == "advance" and not dlg.au then
    if seat == dlg.by then
      local id = g.CreateScreenObstacle({ Name = "ContextualActionButton", Animation = "NarrativeScreenButton_Confirm",
        Group = DialogueView.GROUP, X = cx + boxX + 310, Y = cy + 392, Scale = 0.72, H2TView = true })
      if present(g, id) then
        state.ids.continueBtn = id
        state.created = state.created + 1
        state.buttons.continue = id
        state.buttonById[id] = { op = "advance" }
        if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = id }) end
        setText(state, g, "continueBtn", { raw = Text.get("talk.button.continue") }, {
          FontSize = 20, Font = "LatoBold", Justification = "CENTER", VerticalJustification = "CENTER", OffsetY = -3,
          Color = { 1, 0.95, 0.75, 1 }, OutlineThickness = 2, OutlineColor = { 0.04, 0.07, 0.08, 1 },
          Group = DialogueView.GROUP, AutoSetDataProperties = false })
      end
    else
      obstacle(state, g, "waitHint", "BlankObstacle", cx + boxX + 260, cy + 392)
      setText(state, g, "waitHint", { raw = Text.get("talk.hint.other", seatLabel(names, dlg.by)) }, {
        FontSize = 18, Font = "LatoBold", Justification = "CENTER", Color = { 0.85, 0.85, 0.9, 1 },
        OutlineThickness = 2, OutlineColor = { 0.04, 0.07, 0.08, 1 }, Group = DialogueView.GROUP, AutoSetDataProperties = false })
    end
  end
  if next(state.buttonById) ~= nil then startButtonWaiter(state, g, talk) end
end

-- The line's voice (stock DisplayTextLine 928) and, for an auto line in the
-- reporting window, the report of its end (advance through talk).
local function voice(state, g, dlg, seat, now, talk)
  if state.speechId and type(g.StopSound) == "function" then pcall(g.StopSound, { Id = state.speechId, Duration = 0.15 }) end
  state.speechId = nil
  local cue = dlg.key and ("/VO/" .. dlg.key) or nil
  if cue and type(g.PlaySpeechCue) == "function" then
    local ok, id = pcall(g.PlaySpeechCue, cue, nil, nil, "Interrupt", false)
    -- voiceCalls: the stock asked to play it; voices: the engine gave a speech id
    -- (0 without sound, e.g. a muted test instance).
    state.voiceCalls = (state.voiceCalls or 0) + 1
    state.lastVoice = ok and tostring(id) or "error"
    state.speechId = ok and type(id) == "number" and id > 0 and id or nil
    state.voices = (state.voices or 0) + (state.speechId and 1 or 0)
  end
  if not (dlg.au and seat == dlg.ad and type(talk) == "function" and type(g.thread) == "function") then return end
  local key, started = state.lineKey, now
  state.autoKey = key .. "@" .. seat
  pcall(g.thread, function()
    if state.speechId and cue then g.waitUntil(cue) else g.wait(3.0) end
    if state.lineKey ~= key then return end
    local sent = talk("advance")
    state.autoReported = { n = dlg.n, sent = sent == true, voice = state.speechId ~= nil, started = started }
    state.autoReports = (state.autoReports or 0) + 1
  end)
end

-- Once per frame. dlg: room.dlg of the newest snapshot (the shared dialogue;
-- nil: none); receivedAt: when that snapshot arrived (the vote countdown runs
-- on locally); talk(op, k): this window's seat's talk message (Client:talk).
function DialogueView.update(state, g, dlg, seat, now, receivedAt, names, talk)
  local mode
  dlg, mode = DialogueView.pick(dlg, seat)
  state.dlg, state.seat, state.mode, state.talkers, state.names = dlg, seat, mode, dlg and { dlg.by } or {}, names
  state.packages = state.packages or {}
  portraitTick(state, g, now)
  if not dlg or dlg.n == 0 or (dlg.key == nil and dlg.raw == nil) then
    if state.shown or next(state.ids) then clear(state, g) end
    -- The end, or any interruption (another map, a dropped connection): the stock close of the portrait.
    if not dlg then portraitExit(state, g, now) end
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
      portraitShow(state, g, dlg, now)
      build(state, g, dlg, colors, seat, names, talk)
      voice(state, g, dlg, seat, now, talk)
    elseif dlg.au and dlg.ad == seat and state.autoKey ~= key .. "@" .. seat then
      -- D079: the reporting window changed to this one (the initiator went offline).
      state.takeovers = (state.takeovers or 0) + 1
      voice(state, g, dlg, seat, now, talk)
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

-- D066 gathering prompt lines, by role: the talker's window says it waits for
-- everyone online and lists who is missing and why; every other window says
-- who waits and where to go.
function DialogueView.gatherTexts(gat, seat, names)
  local function label(s) return seatLabel(names, s) end
  if seat ~= gat.by then
    return { T("talk.gather.other", label(gat.by), DialogueView.stockText(gat.npc)) }
  end
  local out = { T("talk.gather.initiator.title") }
  for s, why in ipairs(gat.wait) do
    if why == "talking" then out[#out + 1] = T("talk.gather.initiator.talking", label(s))
    elseif why == "far" then out[#out + 1] = T("talk.gather.initiator.far", label(s)) end
  end
  return out
end

-- Once per frame: the gathering prompt (room.gat of the newest snapshot; nil:
-- none), drawn in every window with stock text boxes at the top of the screen.
function DialogueView.updateGather(state, g, gat, seat, names)
  state.gather = state.gather or { ids = {}, texts = {} }
  local gs = state.gather
  gs.gat = gat
  local texts = gat and DialogueView.gatherTexts(gat, seat, names) or {}
  local ok, err = pcall(function()
    for i = #texts + 1, #gs.ids do
      if present(g, gs.ids[i]) then g.Destroy({ Id = gs.ids[i] }); state.destroyed = state.destroyed + 1 end
      gs.ids[i], gs.texts[i] = nil, nil
    end
    if #texts > 0 and (type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function") then return end
    local cx = center(g)
    for i, text in ipairs(texts) do
      if not present(g, gs.ids[i]) then
        gs.ids[i] = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = DialogueView.GROUP, X = cx, Y = 230 + (i - 1) * 32,
          H2TView = true })
        gs.texts[i] = nil
        state.created = state.created + 1
      end
      if gs.texts[i] ~= text then
        if gs.texts[i] ~= nil and type(g.DestroyTextBox) == "function" then g.DestroyTextBox({ Id = gs.ids[i] }) end
        g.CreateTextBox({ Id = gs.ids[i], RawText = text, Font = "LatoBold", FontSize = i == 1 and 26 or 22,
          Justification = "Center", Color = i == 1 and { 1, 0.85, 0.3, 1 } or { 1, 1, 1, 1 }, OutlineThickness = 3,
          OutlineColor = { 0.04, 0.07, 0.08, 1 }, Group = DialogueView.GROUP })
        gs.texts[i] = text
      end
    end
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  gs.shown = ok and #texts > 0 and present(g, gs.ids[1])
end

-- Debug-only ImGui fallback (only drawn when the H2M GUI is open, guiOpen ~= false).
function DialogueView.draw(state, ui, call, guiOpen)
  if guiOpen == false then return end
  local dlg = state.dlg
  if not dlg or not dlg.wait or dlg.wait == "none" then return end
  if ui.Begin(Text.get("talk.window") .. "###H2TDialogue") then
    ui.TextUnformatted(("%s line %d (%s)"):format(dlg.name, dlg.n, tostring(dlg.sp or "narration")))
    if dlg.wait == "advance" then
      if state.seat == dlg.by then
        if ui.Button(Text.get("talk.button.continue") .. "##H2TTalk") then
          DialogueView.click(state, "advance", nil, call)
        end
      else
        ui.TextUnformatted(Text.get("talk.hint.other", seatLabel(state.names, dlg.by)))
      end
    elseif dlg.wait == "choice" and (state.seat == dlg.by or dlg.vote) then
      -- The initiator's choice, or every seat's vote on a main story choice (D057).
      for k, choice in ipairs(dlg.ch or {}) do
        if ui.Button(Text.get("talk.button.option", k, Text.stock(choice)) .. "##H2TTalk" .. k) then
          DialogueView.click(state, "vote", k, call)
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
  local btnCount = 0
  for _, id in pairs(state and state.buttons or {}) do if present(g, id) then btnCount = btnCount + 1 end end
  lines[#lines + 1] = ("talkView shown=%s mode=%s talkers=%s id=%s n=%s name=%s by=%s wait=%s key=%s speaker=%s portrait=%s narration=%s choices=%s votes=%s res=%s left=%s lines=%d buttons=%d clicks=%d created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), tostring(state and state.mode or "none"),
    state and state.talkers and #state.talkers > 0 and table.concat(state.talkers, ",") or "none",
    tostring(dlg and dlg.id or "none"), tostring(dlg and dlg.n or "none"),
    words(dlg and dlg.name), tostring(dlg and dlg.by or "none"), tostring(dlg and dlg.wait or "none"),
    words(dlg and (dlg.key or (dlg.raw and "raw"))), words(dlg and dlg.sp), words(dlg and dlg.pt),
    tostring(dlg and dlg.nar == true), dlg and dlg.ch and table.concat(dlg.ch, "|") or "none",
    dlg and dlg.vote and table.concat(dlg.vote.votes, ",") or "none", tostring(dlg and dlg.vote and dlg.vote.res or "none"),
    state and state.left and ("%.1f"):format(state.left) or "none", state and state.shownLines or 0,
    btnCount, state and state.clicks or 0,
    state and state.created or 0, state and state.destroyed or 0, state and state.errors or 0,
    state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
  -- Every component of the shared dialogue this window still has (line parts,
  -- the portrait and portraits still in their _Exit): 0 once a dialogue is over.
  local alive = 0
  for _, id in pairs(state and state.ids or {}) do if present(g, id) then alive = alive + 1 end end
  local portrait = state and state.portrait
  if portrait and present(g, portrait.id) then alive = alive + 1 end
  for _, d in ipairs(state and state.dying or {}) do if present(g, d.id) then alive = alive + 1 end end
  lines[#lines + 1] = ("talkViewParts alive=%d portrait=%s exits=%d dying=%d"):format(alive,
    tostring(portrait and portrait.anim or "none"), state and state.portraitExits or 0, state and state.dying and #state.dying or 0)
  local auto = state and state.autoReported
  lines[#lines + 1] = ("talkViewVoice auto=%s reporter=%s calls=%d lastId=%s voices=%d speech=%s autoReports=%d takeovers=%d lastAuto=%s"):format(
    tostring(dlg and dlg.au == true), tostring(dlg and dlg.ad or "none"), state and state.voiceCalls or 0,
    tostring(state and state.lastVoice or "none"), state and state.voices or 0,
    tostring(state and state.speechId or "none"), state and state.autoReports or 0, state and state.takeovers or 0,
    auto and ("n%d:sent=%s:voice=%s"):format(auto.n, tostring(auto.sent), tostring(auto.voice)) or "none")
  local gs = state and state.gather
  local gat = gs and gs.gat
  lines[#lines + 1] = ("talkGatherView shown=%s id=%s by=%s npc=%s name=%s wait=%s texts=%s"):format(
    tostring(gs ~= nil and gs.shown == true), tostring(gat and gat.id or "none"), tostring(gat and gat.by or "none"),
    tostring(gat and gat.npc or "none"), tostring(gat and gat.name or "none"), gat and table.concat(gat.wait, ",") or "none",
    gs and #gs.texts > 0 and words(table.concat(gs.texts, " / ")) or "none")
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
