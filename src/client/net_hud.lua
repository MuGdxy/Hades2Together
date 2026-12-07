-- Pure-visual in-game multiplayer latency & bandwidth HUD (D040, D065).
-- Renders a compact top-right status line on Combat_Menu_Overlay showing:
--   <RTT> ms | buf <buffer>ms | <downlink> KB/s
-- Refreshes at most every 0.5 s to avoid per-frame TextBox churn, color-coded
-- by real measured RTT (green <50ms, yellow 50-120ms, red >=120ms / offline).

local Text = import("ui/text.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and type(spec.default) == "number" then return spec.default end
  return fallback
end

local function resolveParam(cfg, key, fallback)
  if Config and type(Config.resolve) == "function" then
    local v = Config.resolve(cfg, key)
    if type(v) == "number" then return v end
  end
  if type(cfg) == "table" and type(tonumber(cfg[key])) == "number" then return tonumber(cfg[key]) end
  return schemaDefault(key, fallback)
end

local NetHud = {
  GROUP = "Combat_Menu_Overlay",
  REFRESH_SECONDS = schemaDefault("netHudRefreshSec", 0.5),
  BW_SAMPLE_SEC = schemaDefault("netHudBwSampleSec", 0.25),
  RTT_WARN_MS = schemaDefault("netHudRttWarnMs", 50),
  RTT_BAD_MS = schemaDefault("netHudRttBadMs", 120),
  DEFAULT_SCREEN_WIDTH = schemaDefault("netHudDefaultScreenWidthPx", 1920),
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
    retireId = nil,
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
    fallbacks = Fallback.newBucket(),
  }
end

local function present(g, id)
  return type(g) == "table" and type(id) == "number" and id > 0
    and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function activeCfg(play)
  if type(play) == "table" and type(play.config) == "table" then return play.config end
  return type(config) == "table" and config or nil
end

local function rightX(state, g, cfg)
  local w = type(g) == "table" and type(g.ScreenWidth) == "number" and g.ScreenWidth > 0 and g.ScreenWidth or nil
  if not w then
    w = resolveParam(cfg, "netHudDefaultScreenWidthPx", NetHud.DEFAULT_SCREEN_WIDTH)
    if type(state) == "table" then
      state.fallbacks = state.fallbacks or Fallback.newBucket()
      Fallback.record(state.fallbacks, "net_hud_screen_width_missing", "default=" .. tostring(w))
    end
  end
  return w - NetHud.MARGIN_X
end

local function colorKey(c)
  return ("%.2f:%.2f:%.2f"):format(c[1] or 1, c[2] or 1, c[3] or 1)
end

function NetHud.clear(state, g)
  if type(state) ~= "table" then return end
  for _, cid in ipairs({ state.retireId, state.id }) do
    if present(g, cid) then
      if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = cid }) end
      if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = cid }) end
      state.destroyed = (state.destroyed or 0) + 1
    end
  end
  state.id, state.retireId, state.text, state.colorKey, state.shown = nil, nil, nil, nil, false
end

local function sampleDownlink(state, play, now, cfg)
  local stream = play and play.client and play.client.transport
  local readBytes = stream and type(stream.readBytes) == "number" and stream.readBytes or nil
  if not readBytes then
    state.lastBytes, state.lastBytesAt, state.downKBps = nil, nil, 0
    return 0
  end
  local bwSampleSec = resolveParam(cfg, "netHudBwSampleSec", NetHud.BW_SAMPLE_SEC)
  if state.lastBytes ~= nil and state.lastBytesAt ~= nil and readBytes >= state.lastBytes then
    local dt = now - state.lastBytesAt
    if dt >= bwSampleSec then
      state.downKBps = (readBytes - state.lastBytes) / (1024 * dt)
      state.lastBytes, state.lastBytesAt = readBytes, now
    end
  else
    state.lastBytes, state.lastBytesAt = readBytes, now
  end
  return state.downKBps or 0
end

function NetHud.format(play, downKBps, cfg)
  cfg = cfg or activeCfg(play)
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
  local warnMs = resolveParam(cfg, "netHudRttWarnMs", NetHud.RTT_WARN_MS)
  local badMs = resolveParam(cfg, "netHudRttBadMs", NetHud.RTT_BAD_MS)
  local color = NetHud.COLOR_GOOD
  if rttMs and rttMs >= badMs then
    color = NetHud.COLOR_BAD
  elseif rttMs and rttMs >= warnMs then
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
  if state.mapLoad ~= mapLoad then
    -- Only hard-clear on actual C++ scene unload (MapLoads change).
    NetHud.clear(state, g)
    state.mapLoad, state.inst, state.nextAt = mapLoad, inst, 0
  else
    if state.inst ~= inst then
      -- Same mapLoad, updated inst tag (e.g. "dungeon" -> room.inst): force an
      -- immediate double-buffered swap without destroying the live obstacle first.
      state.inst, state.nextAt = inst, 0
    end
    if state.retireId ~= nil then
      -- Retire previous double-buffered obstacle one draw frame after newId was
      -- created so Hades II's C++ UI pass never has a 1-frame blank gap.
      local rid = state.retireId
      state.retireId = nil
      if rid ~= state.id and present(g, rid) then
        if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = rid }) end
        if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = rid }) end
        state.destroyed = (state.destroyed or 0) + 1
      end
    end
  end
  if state.shown and present(g, state.id) and now < (state.nextAt or 0) then
    return
  end
  local cfg = activeCfg(play)
  state.nextAt = now + resolveParam(cfg, "netHudRefreshSec", NetHud.REFRESH_SECONDS)

  local downKBps = sampleDownlink(state, play, now, cfg)
  local text, color = NetHud.format(play, downKBps, cfg)
  local cKey = colorKey(color)

  local ok, err = pcall(function()
    local oldId = state.id
    local oldAlive = present(g, oldId)
    if oldAlive and state.text == text and state.colorKey == cKey then return end
    -- Allocate a fresh screen obstacle with FadeOpacity=1.0, FadeTarget=1.0 before
    -- retiring oldId: in Hades II's C++ UI renderer, calling DestroyTextBox +
    -- CreateTextBox on the same Id in one frame drops/re-fades the text from 0%
    -- opacity, causing a visible 0.5s blink strobe.
    local newId = g.CreateScreenObstacle({
      Name = "BlankObstacle",
      Group = NetHud.GROUP,
      X = rightX(state, g, cfg),
      Y = NetHud.Y,
      H2TView = true,
    })
    if not present(g, newId) then return end
    g.CreateTextBox({
      Id = newId,
      RawText = text,
      Font = NetHud.FONT,
      FontSize = NetHud.FONT_SIZE,
      Justification = "Right",
      Color = color,
      FadeOpacity = 1.0,
      FadeTarget = 1.0,
      OutlineThickness = NetHud.OUTLINE_THICKNESS,
      OutlineColor = NetHud.OUTLINE_COLOR,
      ShadowOffset = NetHud.SHADOW_OFFSET,
      ShadowColor = NetHud.SHADOW_COLOR,
      Group = NetHud.GROUP,
      AutoSetDataProperties = false,
    })
    if oldAlive and oldId ~= newId then
      if state.retireId ~= nil and state.retireId ~= oldId and state.retireId ~= newId and present(g, state.retireId) then
        if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = state.retireId }) end
        if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = state.retireId }) end
        state.destroyed = (state.destroyed or 0) + 1
      end
      state.retireId = oldId
    end
    state.id, state.text, state.colorKey = newId, text, cKey
    state.created = (state.created or 0) + 1
  end)
  if not ok then
    state.errors = (state.errors or 0) + 1
    state.error = tostring(err)
  end
  state.shown = ok and present(g, state.id)
end

function NetHud.lines(state, lines)
  lines[#lines + 1] = Fallback.line(state and state.fallbacks, "netHudFallbacks")
end

return NetHud
