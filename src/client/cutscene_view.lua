-- Locking cutscene / presentation barrier view in a guest window (D093 + D093
-- addendum, D037, D040, D041, D065).
--
-- Driven by snap2 room.cut = { id, kind, states = { [seat] = "watching"|"done"|"skipped" }, left }:
--   - When own seat is "watching": shows stock-styled cutscene title, progress
--     (X/Y ready), per-seat status line, and clickable ContextualActionButton
--     "Skip Cutscene" wired to Client:cutscene(id, "skip") (D037 same function
--     as CLI). Local playback completion calls CutsceneView.reportDone ->
--     Client:cutscene(id, "done").
--   - When own seat is "skipped" or "done" while teammates are still "watching":
--     removes the skip button immediately and displays the localized waiting
--     prompt naming every teammate still in the cutscene ("正在等待 <names> 结束过场动画（X/Y）").
--   - When room.cut disappears or room.inst changes: cleanly destroys all
--     obstacles and cancels any button waiter.
-- Strictly D040 compliant (zero persistence / zero platform calls); optional
-- ImGui panel draws only when H2M GUI is open (guiOpen == true).

local Text = import("ui/text.lua")

local CutsceneView = {
  GROUP = "Combat_Menu",
  OVERLAY_GROUP = "Overlay",
  KNOWN_KINDS = {
    bossintro = "cutscene.kind.bossintro",
    phasetransition = "cutscene.kind.phasetransition",
    storycutscene = "cutscene.kind.storycutscene",
    runintro = "cutscene.kind.runintro",
    gameoutro = "cutscene.kind.gameoutro",
    interstitial = "cutscene.kind.interstitial",
    deathpresentation = "cutscene.kind.deathpresentation",
    hubrespawn = "cutscene.kind.hubrespawn",
    hubpostcredits = "cutscene.kind.hubpostcredits",
    biomemap = "cutscene.kind.biomemap",
    restorationillustration = "cutscene.kind.restorationillustration",
    flashbackmemory = "cutscene.kind.flashbackmemory",
  },
}

local TEXT_KEYS = { "title", "status", "seats", "skipBtn" }

function CutsceneView.new()
  return {
    shown = false, phase = "none", cutId = nil, kind = nil, inst = nil,
    own = nil, watching = {}, ready = 0, total = 0, left = nil, cut = nil,
    ids = {}, texts = {}, coords = {}, skipBtnId = nil,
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

function CutsceneView.clear(state, g)
  cancelWaiter(state, g)
  for _, id in pairs(state.ids or {}) do
    if present(g, id) then
      if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
      g.Destroy({ Id = id })
      state.destroyed = state.destroyed + 1
    end
  end
  state.ids, state.texts, state.coords, state.skipBtnId = {}, {}, {}, nil
  state.shown, state.phase, state.cutId, state.kind = false, "none", nil, nil
  state.own, state.watching, state.ready, state.total, state.left, state.cut = nil, {}, 0, 0, nil, nil
  state.onSkip = nil
end

local function seatLabel(names, s)
  return (names and names[s]) or Text.get("seat.label", s)
end

local function kindLabel(kind)
  local key = type(kind) == "string" and CutsceneView.KNOWN_KINDS[string.lower(kind)] or nil
  return Text.get(key or "cutscene.kind.default")
end

-- Computes localized display lines and summary counts for room.cut.
function CutsceneView.texts(cut, seat, names, left)
  local seats = {}
  for s in pairs(cut and cut.states or {}) do seats[#seats + 1] = s end
  table.sort(seats)
  local total, ready = #seats, 0
  local watching, seatParts = {}, {}
  for _, s in ipairs(seats) do
    local st = cut.states[s]
    if st == "watching" then
      watching[#watching + 1] = s
    elseif st == "done" or st == "skipped" then
      ready = ready + 1
    end
    local label = seatLabel(names, s)
    if s == seat then label = Text.get("seat.you", label) end
    seatParts[#seatParts + 1] = Text.get("cutscene.seat.entry", label, Text.get("cutscene.state." .. st))
  end
  local mine = seat and cut and cut.states and cut.states[seat] or nil
  local title = Text.get("cutscene.title", kindLabel(cut and cut.kind))
  local status
  if (mine == "skipped" or mine == "done") and #watching > 0 then
    local waitNames = {}
    for _, s in ipairs(watching) do waitNames[#waitNames + 1] = seatLabel(names, s) end
    status = Text.get("cutscene.waiting", table.concat(waitNames, Text.get("cutscene.names.separator")), ready, total)
  else
    status = Text.get("cutscene.progress", ready, total)
  end
  return {
    title = title,
    status = status,
    seats = table.concat(seatParts, Text.get("cutscene.seat.separator")),
    skip = Text.get("cutscene.button.skip"),
    timer = left and Text.get("cutscene.timer", math.ceil(math.max(0, left))) or nil,
    mine = mine,
    watching = watching,
    ready = ready,
    total = total,
  }
end

-- Shared click / completion entries (D037: stock button, local playback end, CLI all call Client:cutscene).
function CutsceneView.clickSkip(state, call)
  if type(call) ~= "function" then return nil, "no cutscene callback" end
  if not (state and state.cutId) then return nil, "no active cutscene" end
  if type(state.onSkip) == "function" then pcall(state.onSkip) end
  state.clicks = (state.clicks or 0) + 1
  return call(state.cutId, "skip")
end

function CutsceneView.reportDone(state, call)
  if type(call) ~= "function" then return nil, "no cutscene callback" end
  if not (state and state.cutId) then return nil, "no active cutscene" end
  return call(state.cutId, "done")
end

local function startWaiter(state, g, call)
  if type(g.thread) ~= "function" or type(g.waitUntil) ~= "function" or type(call) ~= "function" then
    return
  end
  local btnId = state.skipBtnId
  if not present(g, btnId) then return end
  local notifyFn = type(g.NotifyOnInteractOrControlPressed) == "function" and "both"
    or (type(g.NotifyOnInteract) == "function" and "interact" or nil)
  if not notifyFn then return end
  state.waiterGen = (state.waiterGen or 0) + 1
  local gen = state.waiterGen
  local cutId = state.cutId
  local notify = "H2TCutsceneSkip#" .. gen
  state.notifyName = notify
  pcall(g.thread, function()
    while state.waiterGen == gen and state.phase == "watching" and state.cutId == cutId do
      if notifyFn == "both" then
        g.NotifyOnInteractOrControlPressed({ Ids = { btnId }, Names = { "Confirm" }, Notify = notify })
      else
        g.NotifyOnInteract({ Ids = { btnId }, Notify = notify })
      end
      g.waitUntil(notify)
      if state.waiterGen ~= gen or state.phase ~= "watching" or state.cutId ~= cutId then return end
      if type(g.PlaySound) == "function" then pcall(g.PlaySound, { Name = "/SFX/Menu Sounds/GodBoonInteract" }) end
      CutsceneView.clickSkip(state, call)
      return
    end
  end)
end

local function setBox(state, g, key, x, y, text, opts)
  local group = opts.group or CutsceneView.GROUP
  local coord = ("%s:%s:%s"):format(tostring(x), tostring(y), tostring(group))
  state.coords = state.coords or {}
  local id = state.ids[key]
  local alive = present(g, id)
  if alive and state.texts[key] == text and state.coords[key] == coord then return id end
  -- Recreate the obstacle when text or layout changes: in Hades II's engine,
  -- calling DestroyTextBox + CreateTextBox on the same Id in the same frame can
  -- drop the new text box when switching from watching -> waiting.
  if alive then
    if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
    g.Destroy({ Id = id })
    state.destroyed = state.destroyed + 1
  end
  id = g.CreateScreenObstacle({
    Name = opts.name or "BlankObstacle",
    Animation = opts.anim,
    Group = group,
    X = x, Y = y,
    Scale = opts.scale,
    H2TView = true,
  })
  if not present(g, id) then
    state.ids[key], state.texts[key], state.coords[key] = nil, nil, nil
    return nil
  end
  state.ids[key], state.texts[key], state.coords[key] = id, text, coord
  state.created = state.created + 1
  g.CreateTextBox({
    Id = id,
    RawText = text,
    Font = opts.font or "LatoBold",
    FontSize = opts.size or 22,
    Justification = "Center",
    VerticalJustification = opts.vjust or "Center",
    OffsetY = opts.offsetY or 0,
    Color = opts.color or { 1, 1, 1, 1 },
    OutlineThickness = opts.outline or 3,
    OutlineColor = { 0.04, 0.07, 0.08, 1 },
    ShadowOffset = { 0, 2 },
    ShadowColor = { 0, 0, 0, 1 },
    Group = group,
    AutoSetDataProperties = false,
  })
  return id
end

local function clearSkipButton(state, g)
  cancelWaiter(state, g)
  local id = state.ids and state.ids.skipBtn
  if present(g, id) then
    if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
    g.Destroy({ Id = id })
    state.destroyed = state.destroyed + 1
  end
  if state.ids then state.ids.skipBtn = nil end
  if state.texts then state.texts.skipBtn = nil end
  state.skipBtnId = nil
end

-- Once per frame from newest.room.cut.
-- Optional onSkip callback (D095): immediately cancels local CutscenePlay playback on skip.
function CutsceneView.update(state, g, cut, seat, now, receivedAt, names, call, inst, onSkip)
  if state.inst ~= inst then
    CutsceneView.clear(state, g)
    state.inst = inst
  end
  if not cut then
    if state.shown or state.cutId ~= nil or next(state.ids or {}) ~= nil then
      CutsceneView.clear(state, g)
    end
    return
  end
  local left = math.max(0, (cut.left or 0) - math.max(0, (now or 0) - (receivedAt or now or 0)))
  local info = CutsceneView.texts(cut, seat, names, left)
  local wantPhase = info.mine == "watching" and "watching"
    or ((info.mine == "skipped" or info.mine == "done") and #info.watching > 0 and "waiting" or "done")
  local hasCue = type(cut.cue) == "table"
  local allowSkip = not (hasCue and cut.cue.allowSkip == false)

  if state.cutId ~= cut.id then
    CutsceneView.clear(state, g)
    state.inst = inst
  elseif state.phase ~= wantPhase and wantPhase ~= "watching" then
    clearSkipButton(state, g)
  end

  state.cut, state.cutId, state.kind = cut, cut.id, cut.kind
  state.own, state.watching, state.ready, state.total, state.left = info.mine, info.watching, info.ready, info.total, left
  state.phase = wantPhase
  state.onSkip = type(onSkip) == "function" and onSkip or nil

  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    state.texts = { title = info.title, status = info.status, seats = info.seats }
    return
  end

  local ok, err = pcall(function()
    local cx = center(g)
    local group = hasCue and CutsceneView.OVERLAY_GROUP or CutsceneView.GROUP
    -- While watching a full-screen local major cutscene (D095), tuck the skip
    -- HUD into upper-right clear space so it never collides with RunIntro art,
    -- DeathPresentation filigree/banner, DownNotice, or Hub respawn circle.
    -- Once skipped (phase="waiting"), return to top-center for the waiting banner.
    local sideOverlay = hasCue and wantPhase == "watching"
    local screenW = type(g.ScreenWidth) == "number" and g.ScreenWidth or 1920
    local x = sideOverlay and math.min(screenW - 260, cx + 680) or cx
    local yTitle = sideOverlay and 200 or 118
    local yStatus = sideOverlay and 232 or 156
    local ySeats = sideOverlay and 260 or 192
    local ySkip = sideOverlay and 308 or 248
    setBox(state, g, "title", x, yTitle, info.title, { group = group, size = sideOverlay and 22 or 26, color = { 0.96, 0.98, 1, 1 } })
    local statusColor = wantPhase == "waiting" and { 1, 0.88, 0.35, 1 } or { 0.72, 0.96, 1, 1 }
    setBox(state, g, "status", x, yStatus, info.status, { group = group, size = sideOverlay and 19 or 22, color = statusColor })
    setBox(state, g, "seats", x, ySeats, info.seats, { group = group, size = sideOverlay and 16 or 18, color = { 0.92, 0.92, 0.96, 1 } })
    if wantPhase == "watching" and allowSkip and type(call) == "function" then
      local needWaiter = not present(g, state.skipBtnId)
      local btnId = setBox(state, g, "skipBtn", x, ySkip, info.skip, {
        group = group,
        name = "ContextualActionButton",
        anim = "NarrativeScreenButton_Confirm",
        scale = 0.78,
        size = 22,
        offsetY = -3,
        color = { 1, 0.95, 0.75, 1 },
        outline = 2,
      })
      if present(g, btnId) then
        state.skipBtnId = btnId
        if type(g.UseableOn) == "function" then pcall(g.UseableOn, { Id = btnId }) end
        if needWaiter then startWaiter(state, g, call) end
      end
    elseif state.skipBtnId or state.ids.skipBtn then
      clearSkipButton(state, g)
    end
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  state.shown = ok and present(g, state.ids.title)
end

-- Debug-only ImGui panel (drawn strictly when H2M GUI is open, guiOpen == true).
function CutsceneView.draw(state, ui, call, guiOpen)
  if not guiOpen or not state or not state.cut then return end
  if ui.Begin(Text.get("cutscene.window") .. "###H2TCutscene") then
    if state.texts.title then ui.TextUnformatted(state.texts.title) end
    if state.texts.status then ui.TextUnformatted(state.texts.status) end
    if state.texts.seats then ui.TextUnformatted(state.texts.seats) end
    if state.phase == "watching" and type(call) == "function" then
      if ui.Button(Text.get("cutscene.button.skip") .. "##H2TCutsceneSkip") then
        CutsceneView.clickSkip(state, call)
      end
      if ui.Button(Text.get("cutscene.button.done") .. "##H2TCutsceneDone") then
        CutsceneView.reportDone(state, call)
      end
    end
  end
  ui.End()
end

local function joinList(list)
  if not list or #list == 0 then return "none" end
  local parts = {}
  for _, v in ipairs(list) do parts[#parts + 1] = tostring(v) end
  return table.concat(parts, ",")
end

-- Readback lines for view-status.txt.
function CutsceneView.lines(state, g, lines)
  local alive = 0
  for _, id in pairs(state and state.ids or {}) do if present(g, id) then alive = alive + 1 end end
  lines[#lines + 1] = ("cutscene id=%s kind=%s own=%s watching=%s ready=%d/%d shown=%s phase=%s skipBtn=%s alive=%d clicks=%d created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.cutId or "none"),
    tostring(state and state.kind or "none"):gsub("%s", "_"),
    tostring(state and state.own or "none"),
    joinList(state and state.watching),
    state and state.ready or 0,
    state and state.total or 0,
    tostring(state and state.shown == true),
    tostring(state and state.phase or "none"),
    tostring(state and state.skipBtnId and present(g, state.skipBtnId) or false),
    alive,
    state and state.clicks or 0,
    state and state.created or 0,
    state and state.destroyed or 0,
    state and state.errors or 0,
    state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
  for _, key in ipairs(TEXT_KEYS) do
    local id = state and state.ids and state.ids[key]
    if id and state.texts and state.texts[key] then
      lines[#lines + 1] = ("cutsceneText key=%s id=%d exists=%s text=%s"):format(
        key, id, tostring(present(g, id)), tostring(state.texts[key]))
    end
  end
end

return CutsceneView
