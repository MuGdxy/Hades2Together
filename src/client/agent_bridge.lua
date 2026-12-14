-- Pure-player production IPC bridge for external agy dual-brain AI driver (D135).
--
-- Strictly pure-player (D040 / D107):
--   * Active ONLY when agentBridgeDir is valid
--     and outside Saved Games / Hades II\Profile.
--   * Exports ONLY this seat's own synced client observation to player-observe.json
--     (zero authority peeks, zero forbidden enemy internal AI/skill/attack fields).
--   * Reads ONLY pure-player inputs (own-input.txt) and pure-player modal file RPCs
--     (guestui-cmd.txt, exit-vote.txt, talk.txt, player-thought.txt).

local Phi = import("input/phi.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback
local BoonMenu = import("client/boon_menu.lua")
local CutscenePlay = import("client/cutscene_play.lua")
local CutsceneView = import("client/cutscene_view.lua")
local DialogueView = import("client/dialogue_view.lua")
local ExitPrompt = import("client/exit_prompt.lua")
local RunClearView = import("client/run_clear_view.lua")
local BridgeIo = import("client/bridge_io.lua")
local BridgeUi = import("client/bridge_ui.lua")
local BridgeObserve = import("client/bridge_observe.lua")

local isFinite = BridgeIo.isFinite
local clamp = BridgeIo.clamp
local joinPath = BridgeIo.joinPath
local readFile = BridgeIo.readFile
local atomicWrite = BridgeIo.atomicWrite
local writeReply = BridgeIo.writeReply
local selectActiveScreenItem = BridgeUi.selectActiveScreenItem
local clickActiveScreen = BridgeUi.clickActiveScreen
local scrollActiveScreen = BridgeUi.scrollActiveScreen
local closeActiveScreen = BridgeUi.closeActiveScreen

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and type(spec.default) == "number" then return spec.default end
  return fallback
end

local function resolveCfg(cfgTable, key, override, fallback)
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfgTable, key, override)
    if type(val) == "number" then return val end
  end
  if type(override) == "number" then return override end
  if type(cfgTable) == "table" and type(cfgTable[key]) == "number" then return cfgTable[key] end
  return schemaDefault(key, fallback)
end

local AgentBridge = {
  OBSERVE_PERIOD = schemaDefault("agentObservePeriodSec", 0.10),          -- ~10 Hz observation export
  INPUT_PERIOD = schemaDefault("agentInputPeriodSec", 0.04),              -- ~25 Hz input & RPC polling
  EXTERNAL_IDLE_GRACE_SEC = schemaDefault("agentExternalIdleGraceSec", 8.0), -- seconds after last external agy activity before modal fallback resumes
  MAX_EVENTS = schemaDefault("agentMaxEvents", 32),
  VIEWPORT_HALF_W = schemaDefault("agentViewportHalfW", 1050),
  VIEWPORT_HALF_H = schemaDefault("agentViewportHalfH", 650),
  NEAR_INTERACTABLE_DIST_PX = schemaDefault("agentNearInteractableDistPx", 380),
  ALLY_MOVE_SPEED_EPS_PX = schemaDefault("agentAllyMoveSpeedEpsPx", 15),
  MAX_INTERACTABLES = schemaDefault("agentMaxInteractables", 64),
  MAX_ALLY_TRAITS = schemaDefault("agentMaxAllyTraits", 12),
  NAV_GRID_STEP_PX = schemaDefault("agentNavGridStepPx", 40),
  NAV_GRID_MAX_CELLS = schemaDefault("agentNavGridMaxCells", 14400),
  NAV_GRID_MAX_RADIUS_PX = schemaDefault("agentNavGridMaxRadiusPx", 7600),
  RADAR_PROBE_DIST_PX = schemaDefault("agentRadarProbeDistPx", 160),
}
AgentBridge.__index = AgentBridge


AgentBridge.pathAllowed = BridgeIo.pathAllowed
AgentBridge.resolveDir = BridgeIo.resolveDir
AgentBridge.jsonEncode = BridgeIo.jsonEncode
AgentBridge.jsonDecode = BridgeIo.jsonDecode


function AgentBridge.new(opts)
  opts = type(opts) == "table" and opts or {}
  local dir = type(opts.dir) == "string" and opts.dir ~= "" and opts.dir
    or AgentBridge.resolveDir(opts.config)
  if not dir then return nil, "disabled" end
  local allowed, why = AgentBridge.pathAllowed(dir)
  if not allowed then return nil, "refused agentBridgeDir " .. tostring(dir) .. ": " .. tostring(why) end
  local cfgTable = type(opts.config) == "table" and opts.config or Config
  local cleanDir = (dir:gsub("[/\\]+$", ""))
  return setmetatable({
    dir = cleanDir,
    explicitObservePeriod = tonumber(opts.observePeriod),
    observePeriod = resolveCfg(cfgTable, "agentObservePeriodSec", tonumber(opts.observePeriod), AgentBridge.OBSERVE_PERIOD),
    inputPeriod = resolveCfg(cfgTable, "agentInputPeriodSec", tonumber(opts.inputPeriod), AgentBridge.INPUT_PERIOD),
    idleGraceSec = resolveCfg(cfgTable, "agentExternalIdleGraceSec", tonumber(opts.idleGraceSec), AgentBridge.EXTERNAL_IDLE_GRACE_SEC),
    maxEvents = resolveCfg(cfgTable, "agentMaxEvents", tonumber(opts.maxEvents), AgentBridge.MAX_EVENTS),
    viewportHalfW = resolveCfg(cfgTable, "agentViewportHalfW", tonumber(opts.viewportHalfW), AgentBridge.VIEWPORT_HALF_W),
    viewportHalfH = resolveCfg(cfgTable, "agentViewportHalfH", tonumber(opts.viewportHalfH), AgentBridge.VIEWPORT_HALF_H),
    nearInteractableDistPx = resolveCfg(cfgTable, "agentNearInteractableDistPx", tonumber(opts.nearInteractableDistPx), AgentBridge.NEAR_INTERACTABLE_DIST_PX),
    allyMoveSpeedEpsPx = resolveCfg(cfgTable, "agentAllyMoveSpeedEpsPx", tonumber(opts.allyMoveSpeedEpsPx), AgentBridge.ALLY_MOVE_SPEED_EPS_PX),
    maxInteractables = resolveCfg(cfgTable, "agentMaxInteractables", tonumber(opts.maxInteractables), AgentBridge.MAX_INTERACTABLES),
    maxAllyTraits = resolveCfg(cfgTable, "agentMaxAllyTraits", tonumber(opts.maxAllyTraits), AgentBridge.MAX_ALLY_TRAITS),
    navGridStepPx = resolveCfg(cfgTable, "agentNavGridStepPx", tonumber(opts.navGridStepPx), AgentBridge.NAV_GRID_STEP_PX),
    navGridMaxCells = resolveCfg(cfgTable, "agentNavGridMaxCells", tonumber(opts.navGridMaxCells), AgentBridge.NAV_GRID_MAX_CELLS),
    navGridMaxRadiusPx = resolveCfg(cfgTable, "agentNavGridMaxRadiusPx", tonumber(opts.navGridMaxRadiusPx), AgentBridge.NAV_GRID_MAX_RADIUS_PX),
    radarProbeDistPx = resolveCfg(cfgTable, "agentRadarProbeDistPx", tonumber(opts.radarProbeDistPx), AgentBridge.RADAR_PROBE_DIST_PX),
    nextObserveAt = 0,
    nextInputAt = 0,
    lastInputCid = 0,
    lastGuestUiCid = nil,
    lastExitCid = nil,
    lastTalkCid = nil,
    lastThoughtCid = nil,
    lastExternalAt = nil,
    lastInputAt = nil,
    lastValidSeat = nil,
    lastRuntimeCtx = nil,
    radarProbe = nil,
    navGridCache = {},
    segments = nil,
    segmentIndex = 1,
    segmentAt = 0,
    segmentFresh = nil,
    releasePending = nil,
    phiAdapter = Phi.newAdapter(),
    thought = nil,
    allyMotion = {},
    events = { seq = 0, list = {}, prev = {}, init = false },
  }, AgentBridge)
end

function AgentBridge:filePath(name)
  return joinPath(self.dir, name)
end

function AgentBridge:isExternalActive(now)
  if self.segments ~= nil then return true end
  if type(self.lastExternalAt) ~= "number" or type(now) ~= "number" then return false end
  return (now - self.lastExternalAt) <= self.idleGraceSec
end

function AgentBridge:isExternalInputActive(now)
  if self.segments ~= nil then return true end
  if type(self.lastInputAt) ~= "number" or type(now) ~= "number" then return false end
  return (now - self.lastInputAt) <= self.idleGraceSec
end

-- ---- Input script parsing & sampling (own-input.txt) ----------------------

function AgentBridge.parseInputCommand(text)
  if type(text) ~= "string" then return nil, "no text" end
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  local cidText = lines[1] and lines[1]:match("^%s*(%d+)%s*$")
  local cid = cidText and tonumber(cidText) or nil
  if not cid then return nil, "missing cid" end
  local segments = {}
  for i = 2, #lines do
    local seg, err = Phi.parseCliSegmentLine(lines[i])
    if not seg then
      return nil, "bad segment line " .. i .. ": " .. tostring(err)
    end
    seg.moveX = clamp(seg.moveX, -1, 1)
    seg.moveY = clamp(seg.moveY, -1, 1)
    seg.seconds = clamp(seg.seconds, 0.02, 10.0)
    segments[#segments + 1] = seg
  end
  return { cid = cid, segments = segments }
end

function AgentBridge:pollInput(now)
  if type(now) == "number" and now < self.nextInputAt then return false end
  self.nextInputAt = (now or 0) + self.inputPeriod
  local text = readFile(self:filePath("own-input.txt"))
  if not text then return false end
  local cmd, err = AgentBridge.parseInputCommand(text)
  if not cmd then
    self.inputError = err
    return false
  end
  if cmd.cid <= (self.lastInputCid or 0) then return false end
  self.inputError = nil
  self.lastInputCid = cmd.cid
  local stamp = now or os.clock()
  self.lastExternalAt = stamp
  self.lastInputAt = stamp
  if #cmd.segments == 0 then
    self.segments = nil
    self.releasePending = true
  else
    self.segments = cmd.segments
    self.segmentIndex = 1
    self.segmentAt = now or 0
    self.segmentFresh = true
    self.releasePending = nil
  end
  return true
end

function AgentBridge:sample(now)
  self.phiAdapter = self.phiAdapter or Phi.newAdapter()
  local segments = self.segments
  if not segments then
    if self.releasePending then
      self.releasePending = nil
      return Phi.empty()
    end
    return nil
  end
  local seg = segments[self.segmentIndex]
  local fireTokens = self.segmentFresh == true
  self.segmentFresh = nil
  while seg and (now - self.segmentAt) >= seg.seconds do
    self.segmentAt = self.segmentAt + seg.seconds
    self.segmentIndex = self.segmentIndex + 1
    seg = segments[self.segmentIndex]
    fireTokens = true
  end
  if not seg then
    self.segments = nil
    return Phi.empty()
  end
  return Phi.fromCli(self.phiAdapter, {
    moveX = seg.moveX,
    moveY = seg.moveY,
    aimDeg = seg.aimDeg,
    tokens = fireTokens and seg.tokens or nil,
  })
end

-- ---- Thought parsing (player-thought.txt) ---------------------------------

function AgentBridge:pollThought(now)
  local raw = readFile(self:filePath("player-thought.txt"))
  if not raw then return end
  local trimmed = raw:gsub("^%s+", ""):gsub("%s+$", "")
  if trimmed == "" then return end
  local parsed
  if trimmed:sub(1, 1) == "{" then
    local obj = AgentBridge.jsonDecode(trimmed)
    if type(obj) == "table" and obj.id ~= nil then
      parsed = {
        id = obj.id,
        text = type(obj.text) == "string" and obj.text or "",
        stance = type(obj.stance) == "string" and obj.stance or "balanced",
        ttl = tonumber(obj.ttl) or 20,
        personaTag = type(obj.personaTag) == "string" and obj.personaTag or nil,
      }
    end
  else
    local first, rest = raw:match("^([^\r\n]+)\r?\n?(.*)$")
    if first then
      local id, stance, ttl = first:match("^%s*(%S+)%s+(%S+)%s*(%S*)%s*$")
      if id then
        parsed = {
          id = tonumber(id) or id,
          stance = stance or "balanced",
          ttl = tonumber(ttl) or 20,
          text = (rest or ""):gsub("[\r\n]+$", ""),
          personaTag = nil,
        }
      end
    end
  end
  if not parsed then return end
  local key = tostring(parsed.id)
  if key ~= self.lastThoughtCid then
    self.lastThoughtCid = key
    self.lastExternalAt = now
    parsed.receivedAt = now
    self.thought = parsed
  end
end

function AgentBridge:activeThought(now)
  local t = self.thought
  if not t then return nil end
  if t.stance == "clear" or t.text == "" then return nil end
  if t.ttl and t.ttl > 0 and t.receivedAt and (now - t.receivedAt) > t.ttl then
    return nil
  end
  return {
    id = t.id,
    text = t.text,
    stance = t.stance,
    ttl = t.ttl,
    personaTag = t.personaTag,
  }
end


-- ---- Modal file RPCs (guestui-cmd.txt, exit-vote.txt, talk.txt) -----------

function AgentBridge:pollGuestUi(play, client, now, g)
  local raw = readFile(self:filePath("guestui-cmd.txt"))
  if not raw then return end
  local line = raw:match("^([^\r\n]+)") or ""
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  local cid = words[1]
  if not cid or cid == self.lastGuestUiCid then return end
  self.lastGuestUiCid = cid
  self.lastExternalAt = now

  local replyPath = self:filePath("guestui-reply.txt")
  if not client or (play and play.connection ~= "joined") then
    return writeReply(replyPath, cid, false, "seat_not_connected")
  end

  local view = play and play.view or {}
  local mpApi = (play and play.mpApi) or (client and client.mpApi) or (view and view.mpApi)
  local function missingMpApi(action)
    Fallback.record(view and view.fallbacks, "agent_bridge_mp_api_missing",
      ("action=%s"):format(tostring(action)))
    return nil, "mp_api_unavailable"
  end
  local verb = words[2]
  local ok, why
  if verb == "click" and words[3] == "boon" and tonumber(words[4]) then
    local idx = tonumber(words[4])
    if view.boonMenu and type(view.chooseBoon) == "function" and view.boonMenu.opts and view.boonMenu.opts[idx] then
      ok, why = BoonMenu.click(view.boonMenu, idx, view.chooseBoon)
    elseif view.ownBoon and type(view.ownBoon.opts) == "table" and view.ownBoon.opts[idx] then
      if mpApi and type(mpApi.chooseBoon) == "function" then
        local opt = view.ownBoon.opts[idx]
        local optName = type(opt) == "table" and (opt.n or opt.name) or opt
        ok, why = mpApi.chooseBoon(optName or idx, view.ownBoon.op)
      else
        ok, why = missingMpApi("chooseBoon")
      end
    else
      ok, why = nil, "no_boon_option"
    end
  elseif verb == "boon" and words[3] then
    if mpApi and type(mpApi.chooseBoon) == "function" then
      ok, why = mpApi.chooseBoon(words[3], words[4])
    else
      ok, why = missingMpApi("chooseBoon")
    end
  elseif verb == "cutscene" and (words[3] == "skip" or words[3] == "done") then
    if words[3] == "skip" and view.cutscenePlay then
      pcall(CutscenePlay.cancel, view.cutscenePlay, type(g) == "table" and g or self.lastGame, "skipped")
    end
    if mpApi and type(mpApi.cutscene) == "function" then
      if words[4] and tonumber(words[4]) then
        ok, why = mpApi.cutscene(tonumber(words[4]), words[3])
      else
        ok, why = mpApi.cutscene(words[3])
      end
    else
      ok, why = missingMpApi("cutscene")
    end
  elseif verb == "runclear" and words[3] == "close" then
    if mpApi and type(mpApi.closeRunClear) == "function" then
      ok, why = mpApi.closeRunClear()
    else
      ok, why = missingMpApi("closeRunClear")
    end
  elseif verb == "screen" and words[3] == "close" then
    ok, why = closeActiveScreen(type(g) == "table" and g or self.lastGame, words[4])
  elseif verb == "screen" and words[3] == "click" and words[4] then
    ok, why = clickActiveScreen(type(g) == "table" and g or self.lastGame, words[4], words[5])
  elseif verb == "screen" and (words[3] == "select" or words[3] == "hover" or words[3] == "focus") and words[4] then
    ok, why = selectActiveScreenItem(type(g) == "table" and g or self.lastGame, words[4], words[5])
  elseif verb == "screen" and words[3] == "scroll" and words[4] then
    ok, why = scrollActiveScreen(type(g) == "table" and g or self.lastGame, words[4], words[5])
  elseif verb == "click" then
    local kind = words[3]
    if kind == "exit" and words[4] and view.exitPrompt then
      ok, why = ExitPrompt.click(view.exitPrompt, words[4], view.exitVote)
    elseif kind == "talk" and words[4] and view.talkView then
      ok, why = DialogueView.click(view.talkView, words[4], tonumber(words[5]), view.talk)
    elseif kind == "runclear" then
      if view.runClear and type(view.closeRunClear) == "function" then
        ok, why = RunClearView.clickClose(view.runClear, view.closeRunClear)
      elseif mpApi and type(mpApi.closeRunClear) == "function" then
        ok, why = mpApi.closeRunClear()
      else
        ok, why = missingMpApi("closeRunClear")
      end
    elseif kind == "cutscene" and view.cutsceneView then
      if words[4] == "done" then
        ok, why = CutsceneView.reportDone(view.cutsceneView, view.cutscene)
      else
        ok, why = CutsceneView.clickSkip(view.cutsceneView, view.cutscene)
      end
    else
      ok, why = nil, "unknown_click_target"
    end
  elseif verb == "nav" then
    local sub = words[3] and words[3]:lower() or ""
    local own = play and play.own or nil
    local gameTbl = type(g) == "table" and g or self.lastGame
    local OwnMod = import("client/own_seat.lua")
    if type(own) ~= "table" or type(OwnMod) ~= "table" then
      ok, why = nil, "own_seat_unavailable"
    elseif sub == "stop" then
      ok = OwnMod.clearNavGoal(own)
      if not ok then why = "nav_stop_failed" end
    elseif sub == "target" then
      local tid = tonumber(words[4])
      local reach = tonumber(words[5]) or 130
      if not tid or tid <= 0 then
        ok, why = nil, "invalid_nav_target"
      elseif type(gameTbl) == "table" and type(gameTbl.IdExists) == "function" and gameTbl.IdExists({ Id = tid }) ~= true then
        ok, why = nil, "nav_target_not_found"
      else
        ok = OwnMod.setNavGoal(own, { targetId = tid, successDist = reach })
        if ok then
          self.segments = nil
          self.releasePending = nil
          own.scriptedMove = nil
          own.scriptedFires = nil
        else
          why = "nav_target_failed"
        end
      end
    elseif sub == "point" then
      local gx = tonumber(words[4])
      local gy = tonumber(words[5])
      local reach = tonumber(words[6]) or 130
      local flag = words[7] and words[7]:lower() or ""
      local continueToGoal = (flag == "through" or flag == "continue" or flag == "1" or flag == "true") or nil
      if not isFinite(gx) or not isFinite(gy) then
        ok, why = nil, "invalid_nav_point"
      else
        ok = OwnMod.setNavGoal(own, { x = gx, y = gy, successDist = reach, continueToGoal = continueToGoal })
        if ok then
          self.segments = nil
          self.releasePending = nil
          own.scriptedMove = nil
          own.scriptedFires = nil
        else
          why = "nav_point_failed"
        end
      end
    else
      ok, why = nil, "unknown_nav_action"
    end
  else
    ok, why = nil, "unknown_guestui_verb"
  end

  local detail = ("seat=%s verb=%s"):format(tostring(play and play.seat), tostring(verb))
  if not ok then detail = detail .. " reason=" .. tostring(why or "failed"):gsub("%s+", "_") end
  writeReply(replyPath, cid, ok == true, detail)
end

function AgentBridge:pollExitVote(play, client, now)
  local raw = readFile(self:filePath("exit-vote.txt"))
  if not raw then return end
  local line = raw:match("^([^\r\n]+)") or ""
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  local cid = words[1]
  if not cid or cid == self.lastExitCid then return end
  self.lastExitCid = cid
  self.lastExternalAt = now

  local replyPath = self:filePath("exit-vote-reply.txt")
  if not client or (play and play.connection ~= "joined") then
    return writeReply(replyPath, cid, false, "seat_not_connected")
  end
  local op = words[2] and words[2]:lower() or ""
  local doorStr = words[3] or ""
  local door = doorStr ~= "" and tonumber(doorStr) or nil
  local mpApi = (play and play.mpApi) or (client and client.mpApi) or (play and play.view and play.view.mpApi)
  local ok, why
  if doorStr ~= "" and not door then
    ok, why = nil, "invalid_door"
  elseif mpApi and type(mpApi.exitVote) == "function" then
    ok, why = mpApi.exitVote(op, door)
  else
    Fallback.record(play and play.view and play.view.fallbacks, "agent_bridge_mp_api_missing", "action=exitVote")
    ok, why = nil, "mp_api_unavailable"
  end
  local detail = ("seat=%s op=%s door=%s"):format(tostring(play and play.seat), op ~= "" and op or "none",
    doorStr ~= "" and doorStr or "none")
  if not ok then detail = detail .. " reason=" .. tostring(why or "failed"):gsub("%s+", "_") end
  writeReply(replyPath, cid, ok == true, detail)
end

function AgentBridge:pollTalk(play, client, now, g)
  local raw = readFile(self:filePath("talk.txt"))
  if not raw then return end
  local line = raw:match("^([^\r\n]+)") or ""
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  local cid = words[1]
  if not cid or cid == self.lastTalkCid then return end
  self.lastTalkCid = cid
  self.lastExternalAt = now

  local replyPath = self:filePath("talk-reply.txt")
  if not client or (play and play.connection ~= "joined") then
    return writeReply(replyPath, cid, false, "seat_not_connected")
  end
  local op = words[2] and words[2]:lower() or ""
  local kStr = words[3] or ""
  local idx = kStr ~= "" and tonumber(kStr) or nil
  local view = play and play.view or {}
  local snaps = type(view.snaps) == "table" and view.snaps or {}
  local newest = snaps[#snaps]
  local hasSharedDlg = newest and type(newest.room) == "table" and type(newest.room.dlg) == "table"
  local gameTbl = type(g) == "table" and g or self.lastGame
  local hasLocalDialog = type(gameTbl) == "table" and type(gameTbl.ActiveScreens) == "table" and gameTbl.ActiveScreens.Dialog ~= nil
  local mpApi = (play and play.mpApi) or (client and client.mpApi) or (view and view.mpApi)
  local ok, why
  if kStr ~= "" and not idx then
    ok, why = nil, "invalid_choice"
  elseif not hasSharedDlg and hasLocalDialog then
    if op == "advance" then
      ok, why = clickActiveScreen(gameTbl, "next", "Dialog")
    elseif op == "choose" or op == "vote" then
      ok, why = clickActiveScreen(gameTbl, idx or 1, "Dialog")
    else
      ok, why = nil, "invalid_talk_op"
    end
  elseif mpApi and type(mpApi.talk) == "function" then
    ok, why = mpApi.talk(op, idx)
  else
    Fallback.record(view and view.fallbacks, "agent_bridge_mp_api_missing", "action=talk")
    ok, why = nil, "mp_api_unavailable"
  end
  local detail = ("seat=%s op=%s k=%s"):format(tostring(play and play.seat), op ~= "" and op or "none",
    kStr ~= "" and kStr or "none")
  if not ok then detail = detail .. " reason=" .. tostring(why or "failed"):gsub("%s+", "_") end
  writeReply(replyPath, cid, ok == true, detail)
end

-- ---- Pure-player observation & nav-grid delegation ------------------------

AgentBridge.destroyRadarProbe = BridgeObserve.destroyRadarProbe
AgentBridge.sampleClearanceAndBakeNavGrid = BridgeObserve.sampleClearanceAndBakeNavGrid
AgentBridge.buildObserve = BridgeObserve.buildObserve


function AgentBridge:step(play, client, snap, now, g, runtimeCtx)
  now = type(now) == "number" and now or os.clock()
  if type(g) == "table" then self.lastGame = g end
  if type(runtimeCtx) == "table" then self.lastRuntimeCtx = runtimeCtx end
  self:pollThought(now)
  self:pollGuestUi(play, client, now, g)
  self:pollExitVote(play, client, now)
  self:pollTalk(play, client, now, g)
  local cfgSource = (type(play) == "table" and type(play.config) == "table") and play.config or Config
  local period = resolveCfg(cfgSource, "agentObservePeriodSec", self.explicitObservePeriod, self.observePeriod)
  self.observePeriod = period
  if now >= self.nextObserveAt then
    self.nextObserveAt = now + period
    local obs = self:buildObserve(play, snap, now, g, runtimeCtx)
    local jsonText = AgentBridge.jsonEncode(obs)
    if type(jsonText) == "string" then
      local ok, err = atomicWrite(self:filePath("player-observe.json"), jsonText .. "\n")
      self.lastWriteError = not ok and err or nil
    end
  end
end


return AgentBridge
