-- Authority capture for room entrance presentations (StartRoomPresentation /
-- RoomEntrance*) and biome/info banners (DisplayBiomeLocationBanner /
-- DisplayInfoBanner) (D098). Part of the Game class (hack/game.lua).
--
-- Hooks run via the central registry (owner "roomIntro", priority 45, before
-- worldView=50 and authlean=55) and never alter retail logic or caller tables:
--   - StartRoomPresentation: resolves the exact entrance function name and
--     whitelisted scalar parameters and exposes them on snap2 room.intro.
--   - DisplayBiomeLocationBanner / DisplayInfoBanner: captures whitelisted
--     display scalars (resolving ActiveBountyOverrides and IsDreamRun on a
--     local copy), emits an ev2 "banner" event and holds snap2 room.bnr while
--     active so guests never lose a banner across transitions/reconnects.

local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local WorldView = import("hack/world_view.lua")
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

local function finite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function stockId(v)
  return finite(v) and v > 0 and v % 1 == 0 and v <= 9007199254740991
end

local function validName(v)
  return Messages.validResourceName(v) and v or nil
end

local function validCue(v)
  return Messages.validCue(v) and v or nil
end

local function clampNum(v, min, max, openMin)
  if not finite(v) then return nil end
  if openMin then
    if v <= min or v > max then return nil end
  else
    if v < min or v > max then return nil end
  end
  return v
end

local function normalizeColor(color)
  if type(color) ~= "table" then return nil end
  local r = color[1] or color.R or color.r
  local g = color[2] or color.G or color.g
  local b = color[3] or color.B or color.b
  local a = color[4] or color.A or color.a or 255
  if finite(r) and finite(g) and finite(b) and finite(a) then
    return { r, g, b, a }
  end
end

local function stateOf(self)
  local st = self.roomIntro
  if not st then
    st = {
      bannerSeq = 0,
      inBiome = setmetatable({}, { __mode = "k" }),
      counts = { intros = 0, banners = 0, biome = 0, info = 0 },
    }
    self.roomIntro = st
  end
  st.inBiome = st.inBiome or setmetatable({}, { __mode = "k" })
  st.counts = st.counts or { intros = 0, banners = 0, biome = 0, info = 0 }
  return st
end

local function currentInst(self, room)
  local g = rom and rom.game
  local active = type(room) == "table" and room or (type(g) == "table" and self:ActiveRoom(g) or nil)
  if not active then return nil end
  local load = self:LoadedRoom(active)
  return load and roomInstance(self, load) or nil
end

-- Mirrors Content/Scripts/RoomPresentation.lua:9-85 without mutating anything.
function Part.resolveEntrance(g, run, room)
  local roomData = (type(g) == "table" and type(g.RoomData) == "table" and type(room) == "table"
    and room.Name and g.RoomData[room.Name]) or (type(room) == "table" and room or {})
  local prevRoom
  if type(g) == "table" and type(g.GetPreviousRoom) == "function" and type(run) == "table" then
    local ok, prev = pcall(g.GetPreviousRoom, run)
    if ok and type(prev) == "table" then prevRoom = prev end
  end
  local prevRoomData = prevRoom and type(g) == "table" and type(g.RoomData) == "table"
    and prevRoom.Name and g.RoomData[prevRoom.Name] or nil

  local fn = "RoomEntranceStandard"
  local args = {}
  local nextFn, nextArgs
  if type(prevRoomData) == "table" and prevRoomData.NextRoomEntranceFunctionName ~= nil then
    nextFn = prevRoomData.NextRoomEntranceFunctionName
    nextArgs = prevRoomData.NextRoomEntranceFunctionArgs
  end
  if type(prevRoom) == "table" then
    nextFn = prevRoom.NextRoomEntranceFunctionNameOverride or nextFn
    nextArgs = prevRoom.NextRoomEntranceFunctionArgsOverride or nextArgs
  end
  fn = nextFn or fn
  args = nextArgs or args

  fn = (type(room) == "table" and room.ForcedEntranceFunctionName) or roomData.EntranceFunctionName or fn
  args = (type(room) == "table" and room.ForcedEntranceFunctionArgs) or roomData.EntranceFunctionArgs or args

  local priorities = type(g) == "table" and type(g.RoomEventData) == "table"
    and g.RoomEventData.EntranceFunctionNamePriorities or nil
  if type(priorities) == "table" then
    for _, priority in ipairs(priorities) do
      if prevRoomData ~= nil and priority == nextFn then
        fn, args = nextFn, nextArgs
        break
      elseif priority == roomData.EntranceFunctionName then
        fn, args = roomData.EntranceFunctionName, roomData.EntranceFunctionArgs
        break
      end
    end
  end
  return fn, type(args) == "table" and args or {}, roomData
end

local function extractIntro(g, run, room)
  local fn, args, roomData = Part.resolveEntrance(g, run, room)
  local name = validName(fn)
  if not name then return nil end
  local isDream = type(run) == "table" and run.IsDreamRun == true
  local baseRoom = type(g) == "table" and type(g.RoomData) == "table" and g.RoomData.BaseRoom or nil
  local dur = roomData.IntroSequenceDuration or (type(baseRoom) == "table" and baseRoom.IntroSequenceDuration) or nil
  if isDream and finite(args.DreamIntroSequenceDuration) then
    dur = args.DreamIntroSequenceDuration
  elseif finite(args.EnterWait) and (dur == nil or args.EnterWait > dur) then
    dur = args.EnterWait
  end
  local panDur = roomData.IntroPanDuration or roomData.IntroCameraPanDuration or nil
  if isDream and finite(args.DreamIntroPanDuration) then
    panDur = args.DreamIntroPanDuration
  end
  local rec = {
    fn = name,
    zoomStart = clampNum(args.ZoomStartFraction or args.StartZoomFraction or (type(room) == "table" and room.ZoomStartFraction) or roomData.ZoomStartFraction, 0, 4, true),
    zoomDur = clampNum(args.ZoomDuration, 0, 30),
    heroAngle = clampNum(args.HeroGoalAngle or roomData.AltHeroSpawnAngle, -360, 720),
    camStart = type(room) == "table" and stockId(room.CameraStartPoint) and room.CameraStartPoint or nil,
    camEnd = type(room) == "table" and stockId(room.CameraEndPoint) and room.CameraEndPoint or nil,
    heroStart = type(room) == "table" and stockId(room.HeroStartPoint) and room.HeroStartPoint or nil,
    heroEnd = type(room) == "table" and stockId(room.HeroEndPoint) and room.HeroEndPoint or nil,
    dur = clampNum(dur, 0, 30),
    panDur = clampNum(panDur, 0, 30),
    wipe = validName((type(room) == "table" and room.EnterWipeAnimationOverride) or roomData.EnterWipeAnimation),
    sfx = validCue(args.Sound or (type(room) == "table" and room.EnterSound) or roomData.EnterSound),
    bossSfx = validCue(args.BossIntroSound),
    bossShake = args.BossIntroShake == true or nil,
    bossShakeDur = clampNum(args.BossIntroShakeDuration, 0, 15),
    bossDelay = clampNum(isDream and (args.BossDreamIntroDelay or args.BossIntroDelay) or args.BossIntroDelay, 0, 15),
    landAnim = validName(args.LandingAnimation),
    skipBanner = args.SkipLocationBanner == true or nil,
    dream = isDream or nil,
    angleTo = stockId(args.AngleTowardsIdOnEnd) and args.AngleTowardsIdOnEnd or (stockId(args.ScyllaId) and args.ScyllaId or nil),
  }
  if not Messages.validRoomIntro(rec) then return nil end
  return rec
end

function Part.extractBanner(g, kind, rawArgs, seq)
  if type(rawArgs) ~= "table" or not Messages.BANNER_KINDS[kind] then return nil end
  local args = {}
  for k, v in pairs(rawArgs) do args[k] = v end
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local isDream = run and run.IsDreamRun == true or false

  -- Mirror UIPresentation.lua:20-25 (ActiveBountyOverrides) on our local copy.
  if type(args.ActiveBountyOverrides) == "table" and run and run.ActiveBounty ~= nil then
    args.Text = run.ActiveBounty
    for k, v in pairs(args.ActiveBountyOverrides) do args[k] = v end
  end

  -- Mirror UIPresentation.lua:171-181 (DisplayBiomeLocationBanner dream overrides).
  if kind == "biome" and isDream then
    if args.DreamText ~= nil then args.Text = args.DreamText end
    args.AnimationName = "InfoBannerDreamIn"
    args.AnimationOutName = "InfoBannerDreamOut"
    if not args.SkipDreamSubtitle then
      args.SubtitleText = "Location_DreamBiomeOrder"
      args.SubtitleOffsetY = 0
      args.SubtitleDelay = 1
    end
  end

  local subData = type(args.SubtitleData) == "table" and args.SubtitleData or nil
  local subVal
  if subData and (finite(subData.LuaValue) or Messages.validResourceName(subData.LuaValue)) then
    subVal = subData.LuaValue
  end

  local bnr = {
    id = seq,
    kind = kind,
    text = validName(args.TitleText or args.Text),
    subtitle = validName(args.SubtitleText),
    dreamText = validName(args.DreamText),
    dream = isDream or nil,
    skipDreamSubtitle = args.SkipDreamSubtitle == true or nil,
    delay = clampNum(args.Delay, 0, 30),
    duration = clampNum(args.Duration, 0, 30),
    subDelay = clampNum(args.SubtitleDelay, 0, 30),
    color = normalizeColor(args.Color),
    fadeColor = normalizeColor(args.FadeColor or args.TextFadeColor),
    textColor = normalizeColor(args.TitleTextColor or args.TextColor),
    subColor = normalizeColor(args.SubTextColor),
    fontScale = clampNum(args.FontScale, 0, 10, true),
    anim = validName(args.AnimationName),
    animOut = validName(args.AnimationOutName),
    iconAnim = validName(args.IconBackingAnimationName),
    iconAnimOut = validName(args.IconBackingAnimationOutName),
    icon = validName(args.Icon),
    iconScale = clampNum(args.IconScale, 0, 10, true),
    addAnim = validName(args.AdditionalAnimation),
    gradAnim = validName(args.BackingGradientAnimationName),
    layer = validName(args.Layer),
    offsetY = clampNum(args.TextOffsetY, -2000, 2000),
    subOffsetY = clampNum(args.SubtitleOffsetY, -2000, 2000),
    bgY = clampNum(args.BackgroundY, -2000, 2000),
    revealSfx = validCue(args.TextRevealSound),
    subRevealSfx = validCue(args.SubtitleTextRevealSound),
    appearSfx = validCue(args.AppearSound),
    skipScale = args.SkipTextScaling == true or nil,
    titleFont = validName(args.TitleFont),
    subFont = validName(args.SubtitleFont),
    subKey = subData and validName(subData.LuaKey) or nil,
    subVal = subVal,
  }
  if not Messages.validBanner(bnr) then return nil end
  return bnr
end

function Game:RecordRoomIntro(run, room)
  if not self.session or not Session.isAuthority(self.session) then return nil end
  local g = rom and rom.game
  local inst = currentInst(self, room)
  if not inst then return nil end
  local rec = extractIntro(g, run, room)
  if not rec then return nil end
  local st = stateOf(self)
  st.introInst = inst
  st.introRoom = type(room) == "table" and room or nil
  st.introBase = rec
  st.counts.intros = (st.counts.intros or 0) + 1
  st.lastFn = rec.fn
  return rec
end

-- snap2 room.intro (called from WorldView.snapshot).
function Game:RoomIntroView(inst)
  local st = self.roomIntro
  if not st or not st.introBase or st.introInst ~= inst then return nil end
  local out = {}
  for k, v in pairs(st.introBase) do out[k] = v end
  local room = st.introRoom
  if type(room) == "table" then
    if out.camStart == nil and stockId(room.CameraStartPoint) then out.camStart = room.CameraStartPoint end
    if out.camEnd == nil and stockId(room.CameraEndPoint) then out.camEnd = room.CameraEndPoint end
    if out.heroStart == nil and stockId(room.HeroStartPoint) then out.heroStart = room.HeroStartPoint end
    if out.heroEnd == nil and stockId(room.HeroEndPoint) then out.heroEnd = room.HeroEndPoint end
  end
  if not Messages.validRoomIntro(out) then return nil end
  return out
end

-- snap2 room.bnr (called from WorldView.snapshot).
function Game:RoomBannerView(inst)
  local st = self.roomIntro
  local active = st and st.activeBanner
  if not active or active.inst ~= inst then return nil end
  return active.data
end

local function bannerBlockedOnAuthority(g)
  local sm = type(g) == "table" and type(g.SessionMapState) == "table" and g.SessionMapState or nil
  return sm ~= nil and (sm.BlockInfoBanners == true or sm.ShowingInfoBanner == true)
end

local function emitBanner(self, kind, args)
  if not self.session or not Session.isAuthority(self.session) then return nil end
  local g = rom and rom.game
  if bannerBlockedOnAuthority(g) then return nil end
  local inst = currentInst(self)
  if not inst then return nil end
  local st = stateOf(self)
  local seq = (st.bannerSeq or 0) + 1
  local bnr = Part.extractBanner(g, kind, args, seq)
  if not bnr then return nil end
  st.bannerSeq = seq
  st.activeBanner = { inst = inst, seq = seq, data = bnr }
  st.counts.banners = (st.counts.banners or 0) + 1
  st.counts[kind] = (st.counts[kind] or 0) + 1
  st.lastBanner = bnr.text or bnr.dreamText or bnr.subtitle
  local ev = { k = "banner" }
  for k, v in pairs(bnr) do ev[k] = v end
  WorldView.recordEvent(self, ev, inst)
  return seq
end

local function clearBanner(self, seq)
  if not seq then return end
  local st = self.roomIntro
  if st and st.activeBanner and st.activeBanner.seq == seq then
    st.activeBanner = nil
  end
end

function Game:RoomIntroHooks()
  if not self.session or not Session.isAuthority(self.session) then return {} end
  return {
    { "StartRoomPresentation", function(nextFn, run, room, ...)
      pcall(self.RecordRoomIntro, self, run, room)
      local res = table.pack(nextFn(run, room, ...))
      if type(self.AlignSeatsToRoomEntrance) == "function" then
        pcall(self.AlignSeatsToRoomEntrance, self, room)
      end
      return table.unpack(res, 1, res.n)
    end },
    { "DisplayBiomeLocationBanner", function(nextFn, source, args, ...)
      local st = stateOf(self)
      local co = coroutine.running() or "main"
      local seq
      if not st.inBiome[co] then
        local ok, id = pcall(emitBanner, self, "biome", args)
        if ok then seq = id end
      end
      st.inBiome[co] = true
      local results = table.pack(pcall(nextFn, source, args, ...))
      st.inBiome[co] = nil
      clearBanner(self, seq)
      if not results[1] then error(results[2], 0) end
      return table.unpack(results, 2, results.n)
    end },
    { "DisplayInfoBanner", function(nextFn, source, args, ...)
      local st = stateOf(self)
      local co = coroutine.running() or "main"
      if st.inBiome[co] then
        return nextFn(source, args, ...)
      end
      local ok, seq = pcall(emitBanner, self, "info", args)
      if not ok then seq = nil end
      local results = table.pack(pcall(nextFn, source, args, ...))
      clearBanner(self, seq)
      if not results[1] then error(results[2], 0) end
      return table.unpack(results, 2, results.n)
    end },
  }
end

function Game:RoomIntroLine()
  local st = self.roomIntro
  local c = st and st.counts or {}
  return ("roomIntro intros=%d banners=%d biome=%d info=%d lastFn=%s lastBanner=%s"):format(
    c.intros or 0, c.banners or 0, c.biome or 0, c.info or 0,
    tostring(st and st.lastFn or "none"):gsub("%s", "_"),
    tostring(st and st.lastBanner or "none"):gsub("%s", "_"))
end

return Part
