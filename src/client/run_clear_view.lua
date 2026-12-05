-- Per-seat run-clear screen presentation in a guest window (D061-2, D037,
-- D040, D041, D065, D102).
--
-- Driven by snap2 room.clear:
--   - When closed[seat] == "open": invokes retail OpenRunClearScreen() inside
--     coroutine-scoped hooks (suppressing RecordRunCleared, SetConfigOption
--     ShowGameplayTimer/TooltipShowDelay, and persistence/platform calls) and
--     intercepts CloseRunClearScreen to forward Client:closeRunClear (D037).
--   - When closed[seat] == "closed": closes the native screen immediately and
--     shows a compact waiting line until room.clear disappears.
--   - When room.clear == nil or room.inst changes: cleanly cancels and destroys
--     everything.

local Text = import("ui/text.lua")
local UiHelper = import("client/ui_helper.lua")
local present = UiHelper.present

local RunClearView = { GROUP = "Combat_Menu" }

function RunClearView.new()
  return {
    phase = "none", shown = false, native = false, clearId = nil, inst = nil, left = nil,
    screen = nil, scope = nil, taskTag = nil, gen = 0, restoreFn = nil,
    ids = {}, texts = {}, trackedIds = {}, closeBtnId = nil,
    waiterGen = 0, notifyName = nil,
    clicks = 0, created = 0, destroyed = 0, errors = 0,
  }
end

local function closeNativeScreen(state, g, screen)
  screen = screen or state.screen
  state.screen = nil
  if type(g) ~= "table" then return end
  if type(g.TraitTrayScreenClose) == "function" and type(g.ActiveScreens) == "table" and g.ActiveScreens.TraitTrayScreen then
    pcall(g.TraitTrayScreenClose, g.ActiveScreens.TraitTrayScreen)
  end
  if type(screen) == "table" then
    screen.KeepOpen = false
    if type(g.OnScreenCloseStarted) == "function" then pcall(g.OnScreenCloseStarted, screen) end
    local ids = {}
    for _, comp in pairs(type(screen.Components) == "table" and screen.Components or {}) do
      local id = type(comp) == "table" and comp.Id or comp
      if type(id) == "number" and id > 0 then ids[#ids + 1] = id end
    end
    if type(g.HideTopMenuScreenTooltips) == "function" then pcall(g.HideTopMenuScreenTooltips, {}) end
    if #ids > 0 then
      if type(g.Destroy) == "function" then
        pcall(g.Destroy, { Ids = ids })
        state.destroyed = state.destroyed + #ids
      else
        for _, id in ipairs(ids) do
          if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
        end
      end
      if type(g.ClearUseTarget) == "function" then pcall(g.ClearUseTarget, {}) end
    end
    if type(g.AltAspectRatioFramesHide) == "function" then pcall(g.AltAspectRatioFramesHide) end
    if type(g.ShowMoneyUI) == "function" then pcall(g.ShowMoneyUI) end
    if type(g.ShowRerollUI) == "function" then pcall(g.ShowRerollUI) end
    if type(g.ShowResourceUIs) == "function" then pcall(g.ShowResourceUIs) end
    if type(g.OnScreenCloseFinished) == "function" then pcall(g.OnScreenCloseFinished, screen) end
  end
end

function RunClearView.clear(state, g)
  UiHelper.cancelWaiter(state, g)
  if state.scope then
    UiHelper.cancelScope(g, state.scope)
    state.scope = nil
  end
  if state.taskTag and type(g) == "table" and type(g.killTaggedThreads) == "function" then
    pcall(g.killTaggedThreads, state.taskTag)
  end
  state.taskTag = nil
  if type(g) == "table" then
    closeNativeScreen(state, g, state.screen)
    for _, id in pairs(state.ids or {}) do
      if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
    end
    for _, id in ipairs(state.trackedIds or {}) do
      if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
    end
  end
  if type(state.restoreFn) == "function" then
    pcall(state.restoreFn)
    state.restoreFn = nil
  end
  state.ids, state.texts, state.trackedIds, state.closeBtnId = {}, {}, {}, nil
  state.phase, state.shown, state.native, state.clearId, state.left = "none", false, false, nil, nil
end

function RunClearView.isOpen(state)
  return state ~= nil and state.phase == "open" and state.shown == true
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

-- Shared close callback (retail CloseRunClearScreen hook + mock waiter + tests, D037).
function RunClearView.clickClose(state, call)
  if type(call) ~= "function" then return nil, "no close callback" end
  state.clicks = (state.clicks or 0) + 1
  return call()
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
  g.CreateTextBox({
    Id = id, RawText = text, Font = opts.font or "LatoBold", FontSize = opts.size or 22,
    Justification = "Center", Color = opts.color or { 1, 1, 1, 1 },
    OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, ShadowColor = { 0, 0, 0, 1 },
    Group = RunClearView.GROUP, AutoSetDataProperties = false,
  })
  state.texts[key] = text
  return id
end

local function trackId(state, id)
  if type(id) == "table" and type(id.Id) == "number" then id = id.Id end
  if type(id) == "number" and id > 0 then
    state.trackedIds[#state.trackedIds + 1] = id
    state.created = state.created + 1
  end
end

-- Temporarily overlays read-only snapshot run-clear fields onto g.CurrentRun /
-- g.GameState for retail OpenRunClearScreen and returns an idempotent restore fn.
local function overlayReadOnlyRunClear(g, clear)
  g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.FrameState = type(g.FrameState) == "table" and g.FrameState or {}
  g.MapState = type(g.MapState) == "table" and g.MapState or {}
  g.ActiveScreens = type(g.ActiveScreens) == "table" and g.ActiveScreens or {}
  local run, gs = g.CurrentRun, g.GameState
  local savedRun = {
    IsDreamRun = run.IsDreamRun,
    BiomesReached = run.BiomesReached,
    GameplayTime = run.GameplayTime,
    ShrinePointsCache = run.ShrinePointsCache,
    DamageDealtByHeroRecord = run.DamageDealtByHeroRecord,
    DamageDealtByCharmedEnemiesRecord = run.DamageDealtByCharmedEnemiesRecord,
    DamageTakenFromRecord = run.DamageTakenFromRecord,
    VictoryMessage = run.VictoryMessage,
  }
  local savedGs = {
    FastestUnderworldClearTimeCache = gs.FastestUnderworldClearTimeCache,
    HighestShrinePointClearUnderworldCache = gs.HighestShrinePointClearUnderworldCache,
    FastestSurfaceClearTimeCache = gs.FastestSurfaceClearTimeCache,
    HighestShrinePointClearSurfaceCache = gs.HighestShrinePointClearSurfaceCache,
    PlayedRunClearMessages = gs.PlayedRunClearMessages,
    RemainingRunClearMessages = gs.RemainingRunClearMessages,
  }

  run.IsDreamRun = clear.kind == "dream"
  run.BiomesReached = { F = clear.kind == "underworld" or nil, Q = clear.kind == "surface" or nil }
  run.GameplayTime = clear.time or 0
  run.ShrinePointsCache = clear.shrine or 0
  run.DamageDealtByHeroRecord = type(run.DamageDealtByHeroRecord) == "table" and run.DamageDealtByHeroRecord or {}
  run.DamageDealtByCharmedEnemiesRecord = type(run.DamageDealtByCharmedEnemiesRecord) == "table" and run.DamageDealtByCharmedEnemiesRecord or {}
  run.DamageTakenFromRecord = type(run.DamageTakenFromRecord) == "table" and run.DamageTakenFromRecord or {}

  -- Safe read-only cache bounds so retail `<= prevRecordTime` never indexes nil.
  if gs.FastestUnderworldClearTimeCache == nil then gs.FastestUnderworldClearTimeCache = -1 end
  if gs.HighestShrinePointClearUnderworldCache == nil then gs.HighestShrinePointClearUnderworldCache = 999999 end
  if gs.FastestSurfaceClearTimeCache == nil then gs.FastestSurfaceClearTimeCache = -1 end
  if gs.HighestShrinePointClearSurfaceCache == nil then gs.HighestShrinePointClearSurfaceCache = 999999 end
  gs.PlayedRunClearMessages = {}
  gs.RemainingRunClearMessages = {}

  local restored = false
  return function()
    if restored then return end
    restored = true
    for k, v in pairs(savedRun) do run[k] = v end
    for k, v in pairs(savedGs) do gs[k] = v end
  end
end

local function updateOverlay(state, g, clear, seat, left, names)
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then return end
  local cx, cy = UiHelper.center(g)
  if #(clear.closed or {}) > 1 then
    setBox(state, g, "seats", cx, cy + 440, RunClearView.seatsText(clear, seat, names),
      { size = 20, color = { 0.92, 0.92, 0.96, 1 } })
  end
  if left then
    setBox(state, g, "timer", cx, cy + 472, Text.get("runclear.timer", math.ceil(math.max(0, left))),
      { size = 20, color = { 1, 0.85, 0.3, 1 } })
  end
end

local function openNative(state, g, clear, seat, left, names, call)
  local restore = overlayReadOnlyRunClear(g, clear)
  state.restoreFn = restore
  state.gen = (state.gen or 0) + 1
  local tag = "H2TRunClear#" .. state.gen
  state.taskTag = tag
  state.trackedIds = {}

  local scope
  local function waitGuard(nextFn, dur, t, persist, ...)
    if scope.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
    local res = table.pack(nextFn(dur, t or tag, persist, ...))
    if scope.cancelled then error(UiHelper.CANCEL_SENTINEL, 0) end
    return table.unpack(res, 1, res.n)
  end

  local overrides = {
    -- Zero persistence, zero platform, zero gameplay writes (D040).
    RecordRunCleared = false,
    RequestSave = false,
    SaveCheckpoint = false,
    InvalidateCheckpoint = false,
    Save = false,
    UnlockAchievement = false,
    SetRichPresence = false,
    SendProgressionEvents = false,
    PlayVoiceLines = false,
    CallFunctionName = function(nextFn, fnName, arg1, ...)
      local fam = type(g.MapState) == "table" and g.MapState.FamiliarUnit or nil
      if fam ~= nil and arg1 == fam and fnName == fam.StopAIFunctionName then return nil end
      return nextFn(fnName, arg1, ...)
    end,
    AddInputBlock = false,
    RemoveInputBlock = false,
    SetConfigOption = UiHelper.safeSetConfigOption(g),
    GetRandomEligiblePrioritizedItem = function()
      return clear.msg and { Name = clear.msg } or nil
    end,
    wait = waitGuard,
    waitUnmodified = waitGuard,
    waitUntil = waitGuard,
    CreateScreenObstacle = function(nextFn, args, ...)
      local id = nextFn(args, ...)
      trackId(state, id)
      return id
    end,
    CreateScreenComponent = function(nextFn, args, ...)
      local res = nextFn(args, ...)
      trackId(state, res)
      return res
    end,
    OnScreenOpened = function(nextFn, screen, ...)
      if type(screen) == "table" and (screen.Name == "RunClear" or state.screen == nil) then
        state.screen = screen
      end
      return nextFn(screen, ...)
    end,
    CreateScreenFromData = function(nextFn, screen, ...)
      local res = table.pack(nextFn(screen, ...))
      if screen == state.screen and type(screen.Components) == "table"
        and type(screen.Components.CloseButton) == "table" then
        state.closeBtnId = screen.Components.CloseButton.Id
      end
      return table.unpack(res, 1, res.n)
    end,
    CloseRunClearScreen = function(_, screen)
      if not scope.cancelled then
        RunClearView.clickClose(state, call)
      end
      closeNativeScreen(state, g, screen)
      return nil
    end,
  }

  scope = UiHelper.newScope(overrides)
  state.scope = scope
  state.phase, state.shown, state.native = "open", true, true
  updateOverlay(state, g, clear, seat, left, names)

  UiHelper.spawnScoped(g, scope, function()
    g.OpenRunClearScreen()
  end, function(ok, err)
    restore()
    if state.restoreFn == restore then state.restoreFn = nil end
    if state.scope == scope then state.scope = nil end
    if not ok and err ~= UiHelper.CANCEL_SENTINEL then
      state.errors, state.error = state.errors + 1, tostring(err)
      state.shown = false
    end
  end)
end

-- Minimal fallback for offline mocks lacking retail OpenRunClearScreen.
local function openMockFallback(state, g, clear, seat, left, names, call)
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.phase, state.shown, state.native = "open", false, false
    return
  end
  local cx, cy = UiHelper.center(g)
  local btnId = setBox(state, g, "closeBtn", cx + 520, cy + 430, Text.get("runclear.button.close"),
    { name = "ContextualActionButton", size = 24, color = { 1, 1, 1, 1 } })
  if present(g, btnId) then
    state.closeBtnId = btnId
    if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = btnId }) end
  end
  updateOverlay(state, g, clear, seat, left, names)
  state.phase, state.shown, state.native = "open", present(g, btnId), false
  if state.shown and type(call) == "function" then
    UiHelper.startButtonWaiter(state, g, {
      ids = { btnId },
      prefix = "H2TRunClear#",
      controls = { "Cancel" },
      isAlive = function() return state.phase == "open" end,
      onHit = function()
        if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/Menu Sounds/IrisMenuBack" }) end
        RunClearView.clickClose(state, call)
        return true
      end,
    })
  end
end

local function buildWaiting(state, g, clear, seat, left, names)
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.phase, state.shown, state.native = "waiting", false, false
    return
  end
  local cx = UiHelper.center(g)
  local text = left and Text.get("runclear.waiting", math.ceil(math.max(0, left))) or Text.get("runclear.waiting.notimer")
  setBox(state, g, "wait", cx, 120, text, { size = 24, color = { 1, 0.88, 0.45, 1 } })
  setBox(state, g, "seats", cx, 156, RunClearView.seatsText(clear, seat, names), { size = 20, color = { 1, 1, 1, 1 } })
  state.phase, state.shown, state.native = "waiting", present(g, state.ids.wait), false
end

-- Once per frame from newest.room.clear.
function RunClearView.update(state, g, clear, seat, now, receivedAt, names, call, inst)
  if state.inst ~= inst then
    RunClearView.clear(state, g)
    state.inst = inst
  end
  if not clear then
    if state.shown or state.scope ~= nil or next(state.ids) ~= nil then RunClearView.clear(state, g) end
    return
  end
  local left
  if clear.left ~= nil then
    left = math.max(0, clear.left - math.max(0, now - (receivedAt or now)))
  end
  state.left = left
  local mine = seat and clear.closed and clear.closed[seat] or "open"
  local wantPhase = mine == "closed" and "waiting" or "open"
  local ok, err = pcall(function()
    if state.clearId ~= clear.id or state.phase ~= wantPhase then
      RunClearView.clear(state, g)
      state.inst, state.clearId, state.left = inst, clear.id, left
      if wantPhase == "open" then
        if type(g.OpenRunClearScreen) == "function" then
          openNative(state, g, clear, seat, left, names, call)
        else
          openMockFallback(state, g, clear, seat, left, names, call)
        end
      else
        buildWaiting(state, g, clear, seat, left, names)
      end
    else
      if wantPhase == "open" then
        updateOverlay(state, g, clear, seat, left, names)
      elseif type(g.CreateScreenObstacle) == "function" and type(g.CreateTextBox) == "function" then
        local cx = UiHelper.center(g)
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
