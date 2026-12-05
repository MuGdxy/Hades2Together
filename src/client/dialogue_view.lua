-- Shared dialogue (D075: main story dialogues, room events, boss intros) and
-- choice voting (D057) in every guest window, driven by snap2 room.dlg (D041,
-- D078, D102).
--
-- Reuses the coroutine-scoped hook pattern (client/ui_helper.lua, same paradigm
-- as client/talk_local.lua) to invoke retail NarrativeLogic DisplayTextLine /
-- AutoAdvanceNarration directly with read-only proxy tables while suppressing
-- local persistence/record mutations and bridging initiator advance & choice
-- votes to the authority via Client:talk (D037). Multi-seat choice votes overlay
-- only a lightweight vote status line.

local Text = import("ui/text.lua")
local UiHelper = import("client/ui_helper.lua")
local TalkLocal = import("client/talk_local.lua")
local present = UiHelper.present

local DialogueView = { GROUP = "Combat_Menu", CHOICE_Y = 395, CHOICE_LINE = 58 }

function DialogueView.new()
  return {
    ids = {}, texts = {}, packages = {},
    created = 0, destroyed = 0, errors = 0, shownLines = 0,
    screen = nil, activeDlgId = nil, scope = nil, lineTag = nil, gen = 0,
    buttons = {}, buttonById = {}, waiterGen = 0, notifyName = nil, clicks = 0,
    native = false,
  }
end

-- H2T's own words on the dialogue view (D065).
function DialogueView.stockText(key)
  return Text.stock(key)
end

function DialogueView.text(key, ...)
  return Text.get(key, ...)
end
local T = DialogueView.text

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
-- (initiator) or "shared" (watcher / main-story voter).
function DialogueView.pick(dlg, seat)
  if type(dlg) ~= "table" or not dlg.id then return nil end
  return dlg, dlg.by == seat and "own" or "shared"
end

local function lineKey(dlg)
  return dlg.id .. ":" .. dlg.n .. ":" .. tostring(dlg.key or dlg.raw)
end

-- Shared click handler for native dialogue input bridge and tests (D037).
function DialogueView.click(state, op, k, call)
  if type(call) ~= "function" then return nil, "no talk callback" end
  state.clicks = (state.clicks or 0) + 1
  local sent, reason = call(op, k)
  state.feedback = sent and T("talk.hint.sent") or tostring(reason)
  return sent, reason
end

local function destroyOverlay(state, g, key)
  local id = state.ids and state.ids[key]
  if id and UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
  if state.ids then state.ids[key] = nil end
  if state.texts then state.texts[key] = nil end
end

local function clearLineParts(state, g)
  UiHelper.cancelWaiter(state, g)
  if state.scope then
    UiHelper.cancelScope(g, state.scope)
    state.scope = nil
  end
  if state.lineTag and type(g) == "table" and type(g.killTaggedThreads) == "function" then
    pcall(g.killTaggedThreads, state.lineTag)
  end
  state.lineTag = nil
  if type(state.restoreRecords) == "function" then
    local restore = state.restoreRecords
    state.restoreRecords = nil
    restore()
  end
  if state.speechId and type(g) == "table" and type(g.StopSound) == "function" then
    pcall(g.StopSound, { Id = state.speechId, Duration = 0.15 })
  end
  state.speechId = nil
  local screen = state.screen
  if type(screen) == "table" and type(g) == "table" then
    for _, field in ipairs({ "BackgroundId", "NameplateId", "NameplateDescriptionId", "PromptId", "DialogueGlowBackgroundId" }) do
      if screen[field] ~= nil then
        if UiHelper.destroyId(g, screen[field]) then state.destroyed = state.destroyed + 1 end
        screen[field] = nil
      end
    end
    for _, listKey in ipairs({ "ChoiceIds", "LeakedIds" }) do
      if type(screen[listKey]) == "table" then
        for _, id in ipairs(screen[listKey]) do
          if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
        end
        screen[listKey] = {}
      end
    end
  end
  for key, id in pairs(state.ids or {}) do
    if key ~= "portrait" and key ~= "contextArt" then
      if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
      state.ids[key] = nil
    end
  end
  state.texts, state.buttons, state.buttonById = {}, {}, {}
end

local function closeDialogScreen(state, g)
  clearLineParts(state, g)
  local screen = state.screen
  state.screen, state.activeDlgId = nil, nil
  if type(screen) ~= "table" or type(g) ~= "table" then
    state.ids = {}
    return
  end
  if screen.CurrentContextArt ~= nil and screen.ContextArtId ~= nil and type(g.SetAnimation) == "function" then
    pcall(g.SetAnimation, { DestinationId = screen.ContextArtId, Name = screen.CurrentContextArt .. "_Out" })
  end
  if screen.CurrentPortrait ~= nil and screen.PortraitId ~= nil and type(g.SetAnimation) == "function" then
    pcall(g.SetAnimation, { DestinationId = screen.PortraitId, Name = screen.CurrentPortrait .. "_Exit" })
  end
  for _, field in ipairs({ "ContextArtId", "PortraitId" }) do
    if screen[field] ~= nil then
      if UiHelper.destroyId(g, screen[field]) then state.destroyed = state.destroyed + 1 end
      screen[field] = nil
    end
  end
  if type(g.OnScreenCloseStarted) == "function" then pcall(g.OnScreenCloseStarted, screen) end
  if type(g.OnScreenCloseFinished) == "function" then pcall(g.OnScreenCloseFinished, screen) end
  if type(g.AltAspectRatioFramesHide) == "function" then pcall(g.AltAspectRatioFramesHide) end
  state.ids = {}
end

local function ensureDialogScreen(state, g, dlgId)
  if state.screen and state.activeDlgId == dlgId then return state.screen end
  closeDialogScreen(state, g)
  local screen
  if type(g.ScreenData) == "table" and type(g.ScreenData.Dialog) == "table" and type(g.DeepCopyTable) == "function" then
    screen = g.DeepCopyTable(g.ScreenData.Dialog)
  else
    screen = {
      Name = "Dialog",
      DefaultGroup = DialogueView.GROUP,
      ComponentData = (type(g.ScreenData) == "table" and type(g.ScreenData.Dialog) == "table" and g.ScreenData.Dialog.ComponentData) or {},
    }
  end
  screen.ChoiceIds = screen.ChoiceIds or {}
  screen.LeakedIds = screen.LeakedIds or {}
  screen.PlayedPortraitEnterSounds = screen.PlayedPortraitEnterSounds or {}
  if type(g.OnScreenOpened) == "function" then pcall(g.OnScreenOpened, screen) end
  state.screen = screen
  state.activeDlgId = dlgId
  return screen
end

-- Retail Hades II portrait names often abbreviate the character token
-- (e.g. Portrait_Hec_Default_01 -> package "Hecate", Portrait_Mel_* -> "Melinoe").
local PORTRAIT_PACKAGE_ALIASES = {
  Hec = "Hecate",
  Mel = "Melinoe",
  Zag = "Zagreus",
  Ody = "Odysseus",
  Nem = "Nemesis",
  Mor = "Moros",
  Char = "Charon",
  Skel = "Skelly",
  Aph = "Aphrodite",
  Apo = "Apollo",
  Art = "Artemis",
  Dem = "Demeter",
  Heph = "Hephaestus",
  Herm = "Hermes",
  Hest = "Hestia",
  Pos = "Poseidon",
  Sel = "Selene",
  Arach = "Arachne",
  Narc = "Narcissus",
  Icar = "Icarus",
  Herac = "Heracles",
  Perse = "Persephone",
  Cerb = "Cerberus",
  Hyp = "Hypnos",
  Dion = "Dionysus",
}

local function loadPortraitPackage(state, g, pt)
  if type(pt) ~= "string" then return end
  local token = pt:match("^Portrait_(%a+)_")
  local character = token and (PORTRAIT_PACKAGE_ALIASES[token] or token) or nil
  if character and type(g.LoadPackages) == "function" and not state.packages[character] then
    state.packages[character] = pcall(g.LoadPackages, { Name = character, IgnoreAssert = true }) and "loaded" or "failed"
  end
end

local function findStockSource(g, sp)
  if type(sp) ~= "string" or type(g) ~= "table" then return nil end
  for _, tbl in ipairs({ g.EnemyData, g.LootData, g.ConsumableData }) do
    if type(tbl) == "table" and type(tbl[sp]) == "table" then return tbl[sp] end
  end
  return nil
end

-- Constructs read-only proxy tables for retail DisplayTextLine(screen, source, line, parentLine, nextLine, args).
function DialogueView.buildLineProxies(g, dlg)
  local stockSet = dlg.name and TalkLocal.findLines(g, nil, dlg.name) or nil
  local stockLine = type(stockSet) == "table" and type(dlg.n) == "number" and stockSet[dlg.n] or nil
  local sourceBase = findStockSource(g, dlg.sp)
  local source = UiHelper.readOnlyProxy(sourceBase, {
    Name = dlg.sp or (sourceBase and sourceBase.Name) or "DialogueSource",
    Speaker = dlg.sp,
  })
  local choices
  if type(dlg.ch) == "table" and #dlg.ch > 0 then
    choices = {}
    for k, key in ipairs(dlg.ch) do choices[k] = { ChoiceText = key } end
  end
  local line = UiHelper.readOnlyProxy(stockLine, {
    Cue = dlg.key and ("/VO/" .. dlg.key) or nil,
    Text = dlg.raw or (type(stockLine) == "table" and stockLine.Text) or nil,
    IgnoreRawText = (dlg.raw == nil and dlg.key ~= nil) or nil,
    Portrait = dlg.pt,
    Speaker = dlg.sp,
    SpeakerNameplateId = dlg.sp,
    IsNarration = dlg.nar == true,
    BoxAnimation = dlg.box,
    AutoAdvance = dlg.au == true,
    Choices = choices,
  })
  local parent = UiHelper.readOnlyProxy(stockSet, {
    Name = dlg.name or ("SharedDlg_" .. tostring(dlg.id)),
    IsNarration = dlg.nar == true,
  })
  return source, line, parent
end

local function updateVoteOverlay(state, g, dlg, seat, now, receivedAt, names)
  if not dlg or not dlg.vote then
    destroyOverlay(state, g, "vote")
    state.left = nil
    return
  end
  local left = math.max(0, dlg.vote.left - math.max(0, (now or 0) - (receivedAt or now or 0)))
  state.left = left
  local text = DialogueView.voteText(dlg, left, seat, names)
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.texts.vote = text
    return
  end
  local id = state.ids.vote
  if not present(g, id) then
    local cx, cy = UiHelper.center(g)
    local count = type(dlg.ch) == "table" and #dlg.ch or 0
    id = g.CreateScreenObstacle({
      Name = "BlankObstacle", Group = DialogueView.GROUP,
      X = cx, Y = cy + DialogueView.CHOICE_Y + count * DialogueView.CHOICE_LINE,
      H2TView = true,
    })
    if not present(g, id) then return end
    state.ids.vote, state.texts.vote = id, nil
    state.created = state.created + 1
  end
  if state.texts.vote == text then return end
  if state.texts.vote ~= nil and type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
  g.CreateTextBox({
    Id = id, RawText = text, FontSize = 20, Font = "LatoBold", Justification = "CENTER",
    Color = { 1, 1, 1, 1 }, OutlineThickness = 3, OutlineColor = { 0.04, 0.07, 0.08, 1 },
    Group = DialogueView.GROUP, AutoSetDataProperties = false,
  })
  state.texts.vote = text
end

local function setWaitHint(state, g, dlg, seat, names)
  if dlg.wait == "advance" and not dlg.au and seat ~= dlg.by
    and type(g.CreateScreenObstacle) == "function" and type(g.CreateTextBox) == "function" then
    local cx, cy = UiHelper.center(g)
    local id = g.CreateScreenObstacle({
      Name = "BlankObstacle", Group = DialogueView.GROUP,
      X = cx + 260, Y = cy + 392, H2TView = true,
    })
    if present(g, id) then
      state.ids.waitHint = id
      state.created = state.created + 1
      local text = T("talk.hint.other", seatLabel(names, dlg.by))
      g.CreateTextBox({
        Id = id, RawText = text, FontSize = 18, Font = "LatoBold", Justification = "CENTER",
        Color = { 0.85, 0.85, 0.9, 1 }, OutlineThickness = 2, OutlineColor = { 0.04, 0.07, 0.08, 1 },
        Group = DialogueView.GROUP, AutoSetDataProperties = false,
      })
      state.texts.waitHint = text
    end
  end
end

local function runNativeLine(state, g, dlg, seat, now, names, talk)
  loadPortraitPackage(state, g, dlg.pt)
  local screen = ensureDialogScreen(state, g, dlg.id)
  local source, line, parent = DialogueView.buildLineProxies(g, dlg)

  -- Ensure tables retail DisplayTextLine touches exist, and snapshot records so
  -- zero persistent/run dialogue records are mutated on a guest (D040).
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  g.CurrentRun.CurrentRoom = type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or {}
  g.AudioState = type(g.AudioState) == "table" and g.AudioState or {}
  g.AudioState.ActiveSpeechIds = type(g.AudioState.ActiveSpeechIds) == "table" and g.AudioState.ActiveSpeechIds or {}
  local savedLineHist = g.CurrentRun.LineHistory
  local savedGsSpeech = g.GameState.SpeechRecord
  local savedRunSpeech = g.CurrentRun.SpeechRecord
  local savedRoomSpeech = g.CurrentRun.CurrentRoom.SpeechRecord
  local savedGsChoice = g.GameState.TextLinesChoiceRecord
  local savedRunChoice = g.CurrentRun.TextLinesChoiceRecord
  g.CurrentRun.LineHistory = {}
  g.GameState.SpeechRecord = {}
  g.CurrentRun.SpeechRecord = {}
  g.CurrentRun.CurrentRoom.SpeechRecord = {}
  g.GameState.TextLinesChoiceRecord = {}
  g.CurrentRun.TextLinesChoiceRecord = {}

  local recordsRestored = false
  local function restoreRecords()
    if recordsRestored then return end
    recordsRestored = true
    g.CurrentRun.LineHistory = savedLineHist
    g.GameState.SpeechRecord = savedGsSpeech
    g.CurrentRun.SpeechRecord = savedRunSpeech
    g.CurrentRun.CurrentRoom.SpeechRecord = savedRoomSpeech
    g.GameState.TextLinesChoiceRecord = savedGsChoice
    g.CurrentRun.TextLinesChoiceRecord = savedRunChoice
  end
  state.restoreRecords = restoreRecords

  state.gen = (state.gen or 0) + 1
  local tag = "H2TSharedDlg#" .. state.gen
  state.lineTag = tag
  local lineKeyNow = state.lineKey
  local canAdvance = seat == dlg.by and not dlg.au
  local canChoose = dlg.wait == "choice" and (seat == dlg.by or dlg.vote ~= nil)
  local isReporter = dlg.au == true and seat == dlg.ad
  if isReporter then state.autoKey = lineKeyNow .. "@" .. seat end

  local scope
  local function waitGuard(nextFn, dur, t, persist, ...)
    if scope.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
    local res = table.pack(nextFn(dur, t or tag, persist, ...))
    if scope.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
    return table.unpack(res, 1, res.n)
  end

  local function reportAutoEnd()
    if scope.cancelled or state.lineKey ~= lineKeyNow or type(talk) ~= "function" then return end
    local sent = talk("advance")
    state.autoReported = { n = dlg.n, sent = sent == true, voice = state.speechId ~= nil, started = now }
    state.autoReports = (state.autoReports or 0) + 1
  end

  local overrides = {
    -- Zero local gameplay/persistence side effects (D040).
    StopStatusAnimation = false,
    CallFunctionName = false,
    PlayTextLine = false,
    PlayTextLines = false,
    AddInputBlock = false,
    RemoveInputBlock = false,
    ToggleCombatControl = false,
    RequestSave = false,
    SaveCheckpoint = false,
    InvalidateCheckpoint = false,
    SetConfigOption = UiHelper.safeSetConfigOption(g),
    wait = waitGuard,
    waitUnmodified = waitGuard,
    CreateScreenObstacle = function(nextFn, args, ...)
      local id = nextFn(args, ...)
      if type(id) == "number" and id > 0 then state.created = state.created + 1 end
      return id
    end,
    CreateScreenComponent = function(nextFn, args, ...)
      local res = nextFn(args, ...)
      if res ~= nil then state.created = state.created + 1 end
      return res
    end,
    PlaySpeechCue = function(nextFn, cue, ...)
      local ok, sid = pcall(nextFn, cue, ...)
      state.voiceCalls = (state.voiceCalls or 0) + 1
      state.lastVoice = ok and tostring(sid) or "error"
      state.speechId = ok and type(sid) == "number" and sid > 0 and sid or nil
      state.voices = (state.voices or 0) + (state.speechId and 1 or 0)
      return ok and sid or 0
    end,
    ShowContinueArrow = function(nextFn, scr, src, cue, ...)
      if not canAdvance then return nil end
      return nextFn(scr, src, cue, ...)
    end,
    AutoAdvanceNarration = function(nextFn, scr, src, cue, ...)
      if not isReporter then return nil end
      return nextFn(scr, src, cue, ...)
    end,
    NotifyOnControlPressed = function(nextFn, args, ...)
      local notify = type(args) == "table" and args.Notify or nil
      if notify == "NarrativeLineNextInput" and not canAdvance then return nil end
      if notify == "NarrativeLineChoiceInput" and not canChoose then return nil end
      return nextFn(args, ...)
    end,
    NotifyOnInteract = function(nextFn, args, ...)
      local notify = type(args) == "table" and args.Notify or nil
      if notify == "NarrativeLineChoiceInput" then
        if not canChoose then return nil end
        state.notifyName = notify
        state.buttons, state.buttonById = {}, {}
        for k, id in ipairs(type(screen.ChoiceIds) == "table" and screen.ChoiceIds or {}) do
          state.buttons["choice" .. k] = id
          state.buttonById[id] = { op = "vote", k = k }
        end
      end
      return nextFn(args, ...)
    end,
    notifyExistingWaiters = function(nextFn, notify, ...)
      if notify == "NarrativeLineNextInput" and dlg.au == true then
        reportAutoEnd()
        return nil
      end
      return nextFn(notify, ...)
    end,
    waitUntil = function(nextFn, event, t, persist, ...)
      if scope.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
      if event == "NarrativeLineNextInput" then
        state.notifyName = event
        while not scope.cancelled and state.lineKey == lineKeyNow do
          nextFn(event, t or tag, persist, ...)
          if scope.cancelled or state.lineKey ~= lineKeyNow then error(UiHelper.CANCEL_SENTINEL, 0) end
          if canAdvance and type(talk) == "function" then
            DialogueView.click(state, "advance", nil, talk)
          end
        end
        error(UiHelper.CANCEL_SENTINEL, 0)
      elseif event == "NarrativeLineChoiceInput" then
        state.notifyName = event
        while not scope.cancelled and state.lineKey == lineKeyNow do
          nextFn(event, t or tag, persist, ...)
          if scope.cancelled or state.lineKey ~= lineKeyNow then error(UiHelper.CANCEL_SENTINEL, 0) end
          local hit = type(g.NotifyResultsTable) == "table" and g.NotifyResultsTable[event] or nil
          local action = hit and state.buttonById[hit]
          if action and canChoose and type(talk) == "function" then
            if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/Menu Sounds/GodBoonInteract" }) end
            DialogueView.click(state, action.op, action.k, talk)
            if dlg.vote == nil then error(UiHelper.CANCEL_SENTINEL, 0) end
            if type(g.NotifyOnInteract) == "function" and type(screen.ChoiceIds) == "table" and #screen.ChoiceIds > 0 then
              pcall(g.NotifyOnInteract, { Ids = screen.ChoiceIds, Notify = event })
            end
          end
        end
        error(UiHelper.CANCEL_SENTINEL, 0)
      end
      local res = table.pack(nextFn(event, t or tag, persist, ...))
      if scope.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
      return table.unpack(res, 1, res.n)
    end,
  }

  scope = UiHelper.newScope(overrides)
  state.scope = scope
  state.native = true
  setWaitHint(state, g, dlg, seat, names)

  UiHelper.spawnScoped(g, scope, function()
    g.DisplayTextLine(screen, source, line, parent, nil, { Group = DialogueView.GROUP })
  end, function(ok, err)
    if state.restoreRecords == restoreRecords then state.restoreRecords = nil end
    restoreRecords()
    if state.scope == scope then state.scope = nil end
    if not ok and err ~= UiHelper.CANCEL_SENTINEL then
      state.errors, state.error = state.errors + 1, tostring(err)
    end
  end)

  if screen.PortraitId then state.ids.portrait = screen.PortraitId end
  if screen.ContextArtId then state.ids.contextArt = screen.ContextArtId end
  if screen.BackgroundId then state.ids.box = screen.BackgroundId end
  state.shown = present(g, screen.BackgroundId) or (state.scope ~= nil)
end

-- Takeover when authority promotes this seat to auto-advance reporter mid-line (D079).
local function triggerAutoTakeover(state, g, dlg, seat, now, talk)
  local key = state.lineKey
  state.autoKey = key .. "@" .. seat
  state.takeovers = (state.takeovers or 0) + 1
  local cue = dlg.key and ("/VO/" .. dlg.key) or nil
  if cue and type(g.PlaySpeechCue) == "function" then
    local ok, sid = pcall(g.PlaySpeechCue, cue, nil, nil, "Interrupt", false)
    state.voiceCalls = (state.voiceCalls or 0) + 1
    state.lastVoice = ok and tostring(sid) or "error"
    state.speechId = ok and type(sid) == "number" and sid > 0 and sid or nil
    state.voices = (state.voices or 0) + (state.speechId and 1 or 0)
  end
  if type(g.AutoAdvanceNarration) == "function" and type(talk) == "function" then
    local scope = UiHelper.newScope({
      notifyExistingWaiters = function(nextFn, notify, ...)
        if notify == "NarrativeLineNextInput" then
          if state.lineKey == key then
            local sent = talk("advance")
            state.autoReported = { n = dlg.n, sent = sent == true, voice = state.speechId ~= nil, started = now }
            state.autoReports = (state.autoReports or 0) + 1
          end
          return nil
        end
        return nextFn(notify, ...)
      end,
    })
    UiHelper.spawnScoped(g, scope, function()
      g.AutoAdvanceNarration(state.screen, nil, cue)
    end)
  end
end

-- Minimal fallback for offline mocks lacking retail DisplayTextLine.
local function runMockFallback(state, g, dlg, seat, talk)
  state.native = false
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    return
  end
  local cx, cy = UiHelper.center(g)
  local boxId = g.CreateScreenObstacle({ Name = dlg.nar and "NarrationBubble" or "DialogueSpeechBubble",
    Group = DialogueView.GROUP, X = cx, Y = cy + 264, H2TView = true })
  if present(g, boxId) then
    state.ids.box = boxId
    state.created = state.created + 1
    g.CreateTextBox({ Id = boxId, Text = dlg.key, RawText = dlg.raw, Group = DialogueView.GROUP })
    state.texts.text = dlg.key or dlg.raw
  end
  state.buttons, state.buttonById = {}, {}
  local ids = {}
  local canChoose = dlg.wait == "choice" and (seat == dlg.by or dlg.vote ~= nil)
  if canChoose then
    for k, choice in ipairs(dlg.ch or {}) do
      local id = g.CreateScreenObstacle({ Name = "ContextualActionButton", Group = DialogueView.GROUP,
        X = cx, Y = cy + DialogueView.CHOICE_Y + (k - 1) * DialogueView.CHOICE_LINE, H2TView = true })
      if present(g, id) then
        state.ids["choice" .. k] = id
        state.created = state.created + 1
        state.buttons["choice" .. k] = id
        state.buttonById[id] = { op = "vote", k = k }
        ids[#ids + 1] = id
        if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = id }) end
        g.CreateTextBox({ Id = id, Text = choice, Group = DialogueView.GROUP })
      end
    end
  elseif dlg.wait == "advance" and not dlg.au and seat == dlg.by then
    local id = g.CreateScreenObstacle({ Name = "ContextualActionButton", Group = DialogueView.GROUP,
      X = cx + 310, Y = cy + 392, H2TView = true })
    if present(g, id) then
      state.ids.continueBtn = id
      state.created = state.created + 1
      state.buttons.continue = id
      state.buttonById[id] = { op = "advance" }
      ids[#ids + 1] = id
      if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = id }) end
      g.CreateTextBox({ Id = id, RawText = T("talk.button.continue"), Group = DialogueView.GROUP })
    end
  end
  if #ids > 0 and type(talk) == "function" then
    local lk = state.lineKey
    UiHelper.startButtonWaiter(state, g, {
      ids = ids,
      prefix = "H2TDialogueBtn#",
      isAlive = function() return state.lineKey == lk end,
      onHit = function(hit)
        local action = hit and state.buttonById[hit]
        if action then
          if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/Menu Sounds/GodBoonInteract" }) end
          DialogueView.click(state, action.op, action.k, talk)
          return action.op == "advance"
        end
      end,
    })
  end
  state.shown = present(g, state.ids.box)
end

-- Once per frame. dlg: room.dlg of the newest snapshot (nil: none).
function DialogueView.update(state, g, dlg, seat, now, receivedAt, names, talk)
  local mode
  dlg, mode = DialogueView.pick(dlg, seat)
  state.dlg, state.seat, state.mode, state.talkers, state.names = dlg, seat, mode, dlg and { dlg.by } or {}, names
  state.packages = state.packages or {}
  if not dlg or dlg.n == 0 or (dlg.key == nil and dlg.raw == nil) then
    if not dlg then
      if state.screen or state.shown or next(state.ids) ~= nil then closeDialogScreen(state, g) end
    elseif state.shown or next(state.ids) ~= nil then
      clearLineParts(state, g)
    end
    state.shown, state.lineKey, state.left = false, nil, nil
    return
  end
  local ok, err = pcall(function()
    local key = lineKey(dlg)
    if state.lineKey ~= key then
      clearLineParts(state, g)
      state.lineKey = key
      state.shownLines = state.shownLines + 1
      if type(g.DisplayTextLine) == "function" then
        runNativeLine(state, g, dlg, seat, now, names, talk)
      else
        runMockFallback(state, g, dlg, seat, talk)
      end
    elseif dlg.au and dlg.ad == seat and state.autoKey ~= key .. "@" .. seat then
      triggerAutoTakeover(state, g, dlg, seat, now, talk)
    end
    updateVoteOverlay(state, g, dlg, seat, now, receivedAt, names)
  end)
  if not ok then
    state.errors, state.error = state.errors + 1, tostring(err)
    state.shown = false
  end
end

-- D066 gathering prompt lines, by role.
function DialogueView.gatherTexts(gat, seat, names)
  local function label(s) return seatLabel(names, s) end
  if seat ~= gat.by then
    local target
    if gat.npc == "UseEscapeDoor" then target = T("hub.depart.escape")
    elseif gat.npc == "UseDreamRunDoor" then target = T("hub.depart.dream")
    else target = DialogueView.stockText(gat.npc) end
    return { T("talk.gather.other", label(gat.by), target) }
  end
  local out = { T("talk.gather.initiator.title") }
  for s, why in ipairs(gat.wait) do
    if why == "talking" then out[#out + 1] = T("talk.gather.initiator.talking", label(s))
    elseif why == "far" then out[#out + 1] = T("talk.gather.initiator.far", label(s)) end
  end
  return out
end

-- Once per frame: the gathering prompt (room.gat of the newest snapshot).
function DialogueView.updateGather(state, g, gat, seat, names)
  state.gather = state.gather or { ids = {}, texts = {} }
  local gs = state.gather
  gs.gat = gat
  local texts = gat and DialogueView.gatherTexts(gat, seat, names) or {}
  local ok, err = pcall(function()
    for i = #texts + 1, #gs.ids do
      if UiHelper.destroyId(g, gs.ids[i]) then state.destroyed = state.destroyed + 1 end
      gs.ids[i], gs.texts[i] = nil, nil
    end
    if #texts > 0 and (type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function") then return end
    local cx = UiHelper.center(g)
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

local function words(value)
  return value == nil and "none" or (tostring(value):gsub("%s", "_"))
end

-- Readback (view status).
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
  local alive = 0
  for _, id in pairs(state and state.ids or {}) do if present(g, id) then alive = alive + 1 end end
  local screen = state and state.screen
  lines[#lines + 1] = ("talkViewParts alive=%d portrait=%s native=%s"):format(alive,
    tostring(screen and screen.CurrentPortrait or "none"), tostring(state and state.native == true))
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
