-- Pure-visual in-game multiplayer latency & bandwidth HUD (D040, D065).
-- Renders a compact top-right status line on Combat_Menu_Overlay showing:
--   <RTT> ms | buf <buffer>ms | <downlink> KB/s
-- Refreshes at most every 0.5 s to avoid per-frame TextBox churn, color-coded
-- by real measured RTT (green <50ms, yellow 50-120ms, red >=120ms / offline).

local Text = import("ui/text.lua")

local NetHud = {
  GROUP = "Combat_Menu_Overlay",
  REFRESH_SECONDS = 0.5,
  MARGIN_X = 24,
  Y = 24,
  FONT = "LatoBold",
  FONT_SIZE = 18,
  OUTLINE_THICKNESS = 2,
  OUTLINE_COLOR = { 0.04, 0.04, 0.06, 0.95 },
  SHADOW_OFFSET = { 0, 2 },
  SHADOW_COLOR = { 0, 0, 0, 0.95 },
  COLOR_GOOD = { 0.42, 0.95, 0.52, 0.92 },
  COLOR_WARN = { 1.00, 0.86, 0.32, 0.95 },
  COLOR_BAD = { 1.00, 0.40, 0.36, 0.95 },
}

function NetHud.new()
  return {
    id = nil,
    text = nil,
    colorKey = nil,
    mapLoad = nil,
    inst = nil,
    nextAt = 0,
    lastBytes = nil,
    lastBytesAt = nil,
    downKBps = 0,
    shown = false,
    created = 0,
    destroyed = 0,
    errors = 0,
    error = nil,
  }
end

local function present(g, id)
  return type(g) == "table" and type(id) == "number" and id > 0
    and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function rightX(g)
  local w = type(g) == "table" and type(g.ScreenWidth) == "number" and g.ScreenWidth or 1920
  return w - NetHud.MARGIN_X
end

local function colorKey(c)
  return ("%.2f:%.2f:%.2f"):format(c[1] or 1, c[2] or 1, c[3] or 1)
end

function NetHud.clear(state, g)
  if type(state) ~= "table" then return end
  if present(g, state.id) then
    if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = state.id }) end
    if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = state.id }) end
    state.destroyed = (state.destroyed or 0) + 1
  end
  state.id, state.text, state.colorKey, state.shown = nil, nil, nil, false
end

local function sampleDownlink(state, play, now)
  local stream = play and play.client and play.client.transport
  local readBytes = stream and type(stream.readBytes) == "number" and stream.readBytes or nil
  if not readBytes then
    state.lastBytes, state.lastBytesAt, state.downKBps = nil, nil, 0
    return 0
  end
  if state.lastBytes ~= nil and state.lastBytesAt ~= nil and readBytes >= state.lastBytes then
    local dt = now - state.lastBytesAt
    if dt >= 0.25 then
      state.downKBps = (readBytes - state.lastBytes) / (1024 * dt)
      state.lastBytes, state.lastBytesAt = readBytes, now
    end
  else
    state.lastBytes, state.lastBytesAt = readBytes, now
  end
  return state.downKBps or 0
end

function NetHud.format(play, downKBps)
  local conn = play and play.connection or "connecting"
  if conn ~= "joined" and conn ~= "connected" then
    if conn == "queued" then
      return Text.get("nethud.queued"), NetHud.COLOR_WARN
    end
    return Text.get("nethud.reconnecting"), NetHud.COLOR_BAD
  end
  local client = play and play.client
  local view = play and play.view
  local rttMs = (client and type(client.rttMs) == "number" and client.rttMs)
    or (view and type(view.rttMs) == "number" and view.rttMs)
    or nil
  local bufMs = view and type(view.bufDelay) == "number" and math.floor(view.bufDelay * 1000 + 0.5) or nil
  local rttText = rttMs and Text.get("nethud.rtt", math.floor(rttMs + 0.5)) or Text.get("nethud.rtt.pending")
  local parts = { rttText }
  if bufMs then parts[#parts + 1] = Text.get("nethud.buf", bufMs) end
  if type(downKBps) == "number" and downKBps > 0 then
    parts[#parts + 1] = Text.get("nethud.bw", downKBps)
  end
  local color = NetHud.COLOR_GOOD
  if rttMs and rttMs >= 120 then
    color = NetHud.COLOR_BAD
  elseif rttMs and rttMs >= 50 then
    color = NetHud.COLOR_WARN
  end
  return table.concat(parts, " | "), color
end

function NetHud.update(state, g, play, now, inst, enabled)
  if type(state) ~= "table" then return end
  if enabled == false then
    if state.shown or state.id ~= nil then NetHud.clear(state, g) end
    return
  end
  if type(g) ~= "table" or type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    return
  end
  local mapLoad = g.SessionState and g.SessionState.MapLoads or nil
  if state.mapLoad ~= mapLoad or state.inst ~= inst then
    NetHud.clear(state, g)
    state.mapLoad, state.inst, state.nextAt = mapLoad, inst, 0
  end
  if state.shown and present(g, state.id) and now < (state.nextAt or 0) then
    return
  end
  state.nextAt = now + NetHud.REFRESH_SECONDS

  local downKBps = sampleDownlink(state, play, now)
  local text, color = NetHud.format(play, downKBps)
  local cKey = colorKey(color)

  local ok, err = pcall(function()
    local id = state.id
    if not present(g, id) then
      id = g.CreateScreenObstacle({
        Name = "BlankObstacle",
        Group = NetHud.GROUP,
        X = rightX(g),
        Y = NetHud.Y,
        H2TView = true,
      })
      if not present(g, id) then return end
      state.id, state.text, state.colorKey = id, nil, nil
      state.created = (state.created or 0) + 1
    end
    if state.text == text and state.colorKey == cKey then return end
    if state.text ~= nil and type(g.DestroyTextBox) == "function" then
      pcall(g.DestroyTextBox, { Id = id })
    end
    g.CreateTextBox({
      Id = id,
      RawText = text,
      Font = NetHud.FONT,
      FontSize = NetHud.FONT_SIZE,
      Justification = "Right",
      Color = color,
      OutlineThickness = NetHud.OUTLINE_THICKNESS,
      OutlineColor = NetHud.OUTLINE_COLOR,
      ShadowOffset = NetHud.SHADOW_OFFSET,
      ShadowColor = NetHud.SHADOW_COLOR,
      Group = NetHud.GROUP,
      AutoSetDataProperties = false,
    })
    state.text, state.colorKey = text, cKey
  end)
  if not ok then
    state.errors = (state.errors or 0) + 1
    state.error = tostring(err)
  end
  state.shown = ok and present(g, state.id)
end

return NetHud
