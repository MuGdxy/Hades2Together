-- Authority-side declarative presentation primitive mirror (D099 + D122).
-- Part of the Game class (hack/game.lua); registry owner "presMirror"
-- (priority 48: before worldView=50 and authlean=55, never mutating retail
-- state, caller tables, or simulation timing).
--
-- D122 closed-source engine necessity: Hades II renders camera pans/clamps,
-- static map obstacle visuals, fullscreen fade transitions, and SFX directly
-- inside closed-source C++ engine calls with no native replication hook.
-- Observing these engine-level presentation primitives once at the authority
-- boundary avoids per-room / per-cutscene hardcoding while keeping guests D040-pure.
--
-- Covers 8 presentation domains in one unified, zero-hardcoding capture layer:
--   1. Overhead text / combat text / emotes / info toast
--      (PopOverheadText, InCombatTextArgs, PlayEmote, PlayEmoteSimple,
--       PlayEmoteAnimFromSource, DisplayInfoToast)
--   2. Entity advanced visual primitives (declarative table):
--      Flash, StopFlashing, Shake, AdjustZLocation, SetHSV, SetRGB,
--      SetScaleX, SetScaleY, FlipHorizontal, AddOutline, RemoveOutline,
--      SetAnimationFrameTarget, SwapAnimation
--   3. Fullscreen post-processing, camera shake & animated transitions:
--      ShakeScreen, AdjustColorGrading, AdjustFullscreenBloom,
--      AdjustRadialBlurStrength, AdjustRadialBlurDistance, FadeIn, FadeOut,
--      FullScreenFadeOutAnimation, FullScreenFadeInAnimation
--   4. Dynamic BGM state (snap2 room.bgm via AudioState + music hooks) and
--      deduplicated, budgeted global/world SFX (PlaySound / StopSound)
--   5. Per-seat sidebar boon activation flash & stack/use number updates
--      (TraitUIActivateTrait, UpdateTraitNumber)
--   6. Camera presentation primitives (PanCamera, FocusCamera, LockCamera)
--   7. Room camera clamp updates (SetCameraClamp, ClearCameraClamp)
--   8. Static map obstacle visual primitives (SetAlpha, SetAnimation,
--      CreateAnimation, StopAnimation, Destroy on non-entity map Things)

local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local WorldView = import("hack/world_view.lua")
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

-- Per-tick event budgets to stay well inside WorldView.EVENT_LIMIT (32 KB).
Part.BUDGET = {
  overhead = 16,
  combat_text = 16,
  emote = 12,
  toast = 4,
  entity_fx = 48,
  screen_fx = 16,
  sound = 12,
  trait_ui = 16,
  cam_fx = 12,
  cam_clamp = 4,
  map_obj = 32,
}
Part.STATIC_MAP_ID_MAX = 1000000
Part.MAX_SOUND_HANDLES = 256

local OWN_SFX_PREFIXES = {
  "/SFX/Player Sounds/",
  "/VO/MelinoeEmotes/",
  "/Leftovers/SFX/Footsteps",
  "/SFX/Melinoe",
  "/SFX/Weapon",
}

local function finite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function stockId(v)
  return finite(v) and v > 0 and v % 1 == 0 and v <= 9007199254740991
end

local function clamp(v, lo, hi, openLo)
  if not finite(v) then return nil end
  if openLo then
    if v <= lo or v > hi then return nil end
  else
    if v < lo or v > hi then return nil end
  end
  return v
end

local function validName(v)
  return Messages.validResourceName(v) and v or nil
end

local function validAnim(v)
  return Messages.validAnimName(v) and v or nil
end

local function validPath(v)
  return Messages.validAssetPath(v) and v or nil
end

local function validText(v)
  return Messages.validTextKey(v) and v or nil
end

local function validCue(v)
  return Messages.validCue(v) and v or nil
end

local function normColor(color)
  if type(color) ~= "table" then return nil end
  local r = color[1] or color.R or color.r
  local g = color[2] or color.G or color.g
  local b = color[3] or color.B or color.b
  local a = color[4] or color.A or color.a or 255
  if finite(r) and finite(g) and finite(b) and finite(a) then
    return { r, g, b, a }
  end
end

local function normHsv(hsv)
  if type(hsv) ~= "table" then return nil end
  local h = hsv[1] or hsv.H or hsv.h
  local s = hsv[2] or hsv.S or hsv.s
  local v = hsv[3] or hsv.V or hsv.v
  if finite(h) and finite(s) and finite(v) then
    return { h, s, v }
  end
end

local function validNameList(list)
  if type(list) ~= "table" then return nil end
  local out = {}
  for i = 1, math.min(#list, 16) do
    if Messages.validResourceName(list[i]) then
      out[#out + 1] = list[i]
    end
  end
  return #out > 0 and out or nil
end

local LUA_VAL_KEYS = { "Amount", "Name", "DisplayName", "Text", "Count", "Value", "IconPath" }

local function extractLuaValue(v)
  if v == nil then return nil end
  if finite(v) or type(v) == "boolean" then return v end
  if Messages.validTextKey(v) then return v end
  if type(v) ~= "table" then return nil end
  local out, n = {}, 0
  for _, k in ipairs(LUA_VAL_KEYS) do
    local val = v[k]
    if val ~= nil then
      if k == "IconPath" then
        if Messages.validAssetPath(val) then out[k] = val; n = n + 1 end
      elseif finite(val) or type(val) == "boolean" or Messages.validTextKey(val) then
        out[k] = val; n = n + 1
      end
    end
  end
  return n > 0 and out or nil
end

local function targetsOf(args)
  local ids = {}
  if type(args) ~= "table" then return ids end
  local one = args.DestinationId or args.Id
  if stockId(one) then ids[#ids + 1] = one end
  local many = args.DestinationIds or args.Ids
  if type(many) == "table" then
    for _, id in ipairs(many) do
      if stockId(id) then ids[#ids + 1] = id end
    end
  end
  return ids
end

local function stateOf(self)
  local st = self.presMirror
  if not st then
    st = {
      counts = {
        overhead = 0, combatText = 0, emote = 0, toast = 0,
        entityFx = 0, screenFx = 0, sound = 0, traitUi = 0, bgm = 0,
        camFx = 0, camClamp = 0, mapObj = 0,
        dedup = 0, throttled = 0,
      },
      inOverhead = setmetatable({}, { __mode = "k" }),
      inCombatText = setmetatable({}, { __mode = "k" }),
      inEmote = setmetatable({}, { __mode = "k" }),
      inToast = setmetatable({}, { __mode = "k" }),
      inMusic = setmetatable({}, { __mode = "k" }),
      inFullScreenFade = setmetatable({}, { __mode = "k" }),
      soundIds = {},
      soundOrder = {},
      soundInst = nil,
      bgmGen = 0,
      bossMusicInst = nil,
      budgetTick = nil,
      budget = {},
      seen = {},
    }
    self.presMirror = st
  end
  st.inOverhead = st.inOverhead or setmetatable({}, { __mode = "k" })
  st.inCombatText = st.inCombatText or setmetatable({}, { __mode = "k" })
  st.inEmote = st.inEmote or setmetatable({}, { __mode = "k" })
  st.inToast = st.inToast or setmetatable({}, { __mode = "k" })
  st.inMusic = st.inMusic or setmetatable({}, { __mode = "k" })
  st.inFullScreenFade = st.inFullScreenFade or setmetatable({}, { __mode = "k" })
  st.soundIds = st.soundIds or {}
  st.soundOrder = st.soundOrder or {}
  st.counts = st.counts or {}
  return st
end

local function coKey()
  return coroutine.running() or "main"
end

local function inHighLevelPresentation(st, co)
  return st.inOverhead[co] or st.inCombatText[co] or st.inEmote[co] or st.inToast[co]
end

local function currentInst(self, room)
  local g = rom and rom.game
  local active = type(room) == "table" and room or (type(g) == "table" and self:ActiveRoom(g) or nil)
  if not active then return nil end
  local load = self:LoadedRoom(active)
  return load and roomInstance(self, load) or nil
end

local function resetTickBudgetIfNeeded(self, st)
  local wv = self.worldView
  local tick = wv and wv.tick or 0
  if st.budgetTick ~= tick then
    st.budgetTick = tick
    st.budget = {}
    st.seen = {}
  end
end

local function takeBudget(self, st, op, dedupKey)
  resetTickBudgetIfNeeded(self, st)
  if dedupKey ~= nil and st.seen[dedupKey] then
    st.counts.dedup = (st.counts.dedup or 0) + 1
    return false
  end
  local limit = Part.BUDGET[op] or 16
  local used = st.budget[op] or 0
  if used >= limit then
    st.counts.throttled = (st.counts.throttled or 0) + 1
    return false
  end
  if dedupKey ~= nil then st.seen[dedupKey] = true end
  st.budget[op] = used + 1
  return true
end

local function emitPres(self, st, counterKey, ev, dedupKey)
  if not self.session or not Session.isAuthority(self.session) then return false end
  local inst = currentInst(self)
  if not inst then return false end
  if not takeBudget(self, st, ev.op, dedupKey) then return false end
  ev.k = "pres"
  if not Messages.validViewEvent(ev) then return false end
  WorldView.recordEvent(self, ev, inst)
  st.counts[counterKey] = (st.counts[counterKey] or 0) + 1
  return true
end

local function heroIdOf(g)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local hero = run and type(run.Hero) == "table" and run.Hero or nil
  return hero and stockId(hero.ObjectId) and hero.ObjectId or nil
end

local function seatOfId(self, id)
  if not stockId(id) then return nil end
  local stockSeat = type(self.StockSeat) == "function" and self:StockSeat() or nil
  local stockHero = type(self.StockHero) == "function" and self:StockHero() or nil
  if stockSeat and type(stockHero) == "table" and stockHero.ObjectId == id then
    return stockSeat
  end
  local slots = self.session and self.session.slots or {}
  for seat in pairs(slots) do
    if seat ~= stockSeat and type(self.SeatHero) == "function" then
      local h = self:SeatHero(seat)
      if type(h) == "table" and h.ObjectId == id then return seat end
    end
  end
  return nil
end

local function currentSeat(self, g)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local hero = run and type(run.Hero) == "table" and run.Hero or nil
  if type(hero) == "table" and type(self.SeatOfHero) == "function" then
    local seat = self:SeatOfHero(hero)
    if seat then return seat end
  end
  if hero and hero == (type(self.StockHero) == "function" and self:StockHero() or nil) then
    return type(self.StockSeat) == "function" and self:StockSeat() or nil
  end
  return nil
end

local function isOwnWeaponCue(cue)
  for _, prefix in ipairs(OWN_SFX_PREFIXES) do
    if cue:sub(1, #prefix) == prefix then return true end
  end
  return false
end

local function isUiHoverCue(cue)
  return cue:find("MouseOver", 1, true) ~= nil or cue:find("Hover", 1, true) ~= nil
end

local function recordSoundHandle(st, inst, handle, cue)
  if st.soundInst ~= inst then
    st.soundIds, st.soundOrder, st.soundInst = {}, {}, inst
  end
  if st.soundIds[handle] == nil then
    st.soundOrder[#st.soundOrder + 1] = handle
    while #st.soundOrder > Part.MAX_SOUND_HANDLES do
      local old = table.remove(st.soundOrder, 1)
      st.soundIds[old] = nil
    end
  end
  st.soundIds[handle] = cue
end

------------------------------------------------- Module 1: High-level text/emote/toast --

local function captureOverhead(self, st, g, args)
  if type(args) ~= "table" then return end
  local text = validText(args.Text)
  if not text then return end
  local targetId = stockId(args.TargetId) and args.TargetId or heroIdOf(g)
  local key = targetId and WorldView.entityKey(self, g, targetId) or nil
  local ev = {
    op = "overhead",
    e = key,
    text = text,
    amt = finite(args.Amount) and args.Amount or nil,
    col = normColor(args.Color),
    icon = validPath(args.IconPath),
    delay = clamp(args.Delay, 0, 15),
    hold = clamp(args.HoldDuration, 0, 30),
    fade = clamp(args.FadeOutDuration, 0, 15),
    ox = clamp(args.OffsetX, -2000, 2000),
    oy = clamp(args.OffsetY, -2000, 2000),
    toy = clamp(args.TextOffsetY, -2000, 2000),
    taoy = clamp(args.TextAnchorOffsetY, -2000, 2000),
    shAnim = validAnim(args.ShadowAnimName),
    shSc = clamp(args.ShadowScale, 0, 10, true),
    skipSh = args.SkipShadow == true or nil,
    g = validName(args.GroupName),
    scr = args.UseScreenLocation == true or nil,
  }
  emitPres(self, st, "overhead", ev, nil)
end

local function captureCombatText(self, st, g, args)
  if type(args) ~= "table" then return end
  local text = validText(args.Text)
  if not text then return end
  local targetId = args.TargetHero and heroIdOf(g) or (stockId(args.TargetId) and args.TargetId or nil)
  if not targetId then return end
  local key = WorldView.entityKey(self, g, targetId)
  local ev = {
    op = "combat_text",
    e = key,
    text = text,
    dur = clamp(args.Duration, 0, 30),
    delay = clamp(args.PreDelay, 0, 15),
    fade = clamp(args.FadeDuration, 0, 15),
    a = clamp(args.Angle, -360, 720),
    g = validName(args.Group),
    ox = clamp(args.OffsetX, -2000, 2000),
    oy = clamp(args.OffsetY, -2000, 2000),
    rise = clamp(args.RiseDistance, 0, 2000),
    skipRise = args.SkipRise == true or nil,
    skipSh = args.SkipShadow == true or nil,
    skipFl = args.SkipFlash == true or nil,
    flAnim = validAnim(args.FlashAnimation),
    flG = validName(args.FlashGroup),
    sfx = validCue(args.SoundName),
    col = normColor(args.TextColor),
    fsize = clamp(args.FontSize, 1, 200),
    img = validPath(args.ImagePath),
    lkey = validName(args.LuaKey),
    lval = extractLuaValue(args.LuaValue),
    useDesc = args.UseDescription == true or nil,
    stack = args.UseProgressiveStack == true or nil,
    scr = args.ScreenSpace == true or nil,
  }
  emitPres(self, st, "combatText", ev, "ct:" .. tostring(key or "") .. ":" .. text)
end

local function capturePlayEmote(self, st, g, args)
  if type(args) ~= "table" then return end
  local target = type(args.Target) == "table" and args.Target or nil
  local targetId = stockId(args.TargetId) and args.TargetId or (target and stockId(target.ObjectId) and target.ObjectId or nil)
  if not target and targetId and type(g.MapState) == "table" and type(g.MapState.ActiveObstacles) == "table" then
    target = g.MapState.ActiveObstacles[targetId]
  end
  local emoteData = (target and type(target.Emotes) == "table" and args.EmoteName and target.Emotes[args.EmoteName]) or {}
  local anim = validAnim(args.AnimationName or emoteData.AnimationName)
  if not anim then return end
  local key = targetId and WorldView.entityKey(self, g, targetId) or nil
  local ev = {
    op = "emote",
    e = key,
    anim = anim,
    g = validName(args.Group or "Combat_UI_World"),
    oz = clamp(args.OffsetZ or (target and target.EmoteOffsetZ), -2000, 2000),
    sfx = args.PlaySound and validCue(args.SoundName or emoteData.SoundName) or nil,
    shSpd = args.Shake and 150 or nil,
    shDist = args.Shake and 1.25 or nil,
    dur = clamp(args.DurationMax or args.DurationMin or 1.5, 0, 30),
    delay = clamp(args.DelayMax or args.delayMin, 0, 15),
    mode = "emote",
  }
  emitPres(self, st, "emote", ev, "em:" .. tostring(key or "") .. ":" .. anim)
end

local function capturePlayEmoteSimple(self, st, g, source, args, originalArgs)
  if type(args) ~= "table" then return end
  local targetId = stockId(args.TargetId) and args.TargetId or (type(source) == "table" and stockId(source.ObjectId) and source.ObjectId or nil)
  if args.UseOriginalSource and type(originalArgs) == "table" and type(originalArgs.OriginalSource) == "table"
    and stockId(originalArgs.OriginalSource.ObjectId) then
    targetId = originalArgs.OriginalSource.ObjectId
  end
  local anim = validAnim(args.AnimationName)
  if not anim and type(args.AnimationNames) == "table" and #args.AnimationNames > 0 then
    anim = validAnim(args.AnimationNames[1])
  end
  if not anim then return end
  local key = targetId and WorldView.entityKey(self, g, targetId) or nil
  local ev = {
    op = "emote",
    e = key,
    anim = anim,
    g = validName(args.Group or "Combat_UI_World"),
    oz = clamp(args.OffsetZ or (type(source) == "table" and source.EmoteOffsetZ or nil), -2000, 2000),
    sfx = validCue(args.Sound),
    shSpd = clamp(args.ShakeSpeed, 0, 5000),
    shDist = clamp(args.ShakeDistance, 0, 500),
    dur = clamp(args.DurationMax or args.DurationMin or 1.5, 0, 30),
    delay = clamp(args.Delay, 0, 15),
    mode = "simple",
  }
  emitPres(self, st, "emote", ev, "em:" .. tostring(key or "") .. ":" .. anim)
end

local function capturePlayEmoteFromSource(self, st, g, source, args)
  if type(args) ~= "table" then return end
  if args.Emote == nil or args.Emote == "None" then return end
  local anim = validAnim(args.Emote)
  if not anim then return end
  local targetId = type(source) == "table" and stockId(source.ObjectId) and source.ObjectId or nil
  local key = targetId and WorldView.entityKey(self, g, targetId) or nil
  local ev = {
    op = "emote",
    e = key,
    anim = anim,
    g = "Combat_UI_World",
    oz = clamp(type(source) == "table" and source.EmoteOffsetZ or nil, -2000, 2000),
    delay = clamp(args.WaitTime, 0, 15),
    dur = 1.5,
    mode = "source",
  }
  emitPres(self, st, "emote", ev, "em:" .. tostring(key or "") .. ":" .. anim)
end

local function captureToast(self, st, args)
  if type(args) ~= "table" then return end
  local title = validText(args.Title)
  if not title then return end
  local ev = {
    op = "toast",
    title = title,
    text = validText(args.Text),
    anim = validAnim(args.Animation),
    wait = clamp(args.WaitTime, 0, 15),
    dur = clamp(args.Duration, 0, 30),
  }
  emitPres(self, st, "toast", ev, "toast:" .. title)
end

------------------------------------------------- Module 2: Declarative Entity FX --

local ENTITY_FX_SPECS = {
  Flash = function(args)
    return {
      spd = clamp(args.Speed, 0, 10000),
      minF = clamp(args.MinFraction, -10, 10),
      maxF = clamp(args.MaxFraction, -10, 10),
      col = normColor(args.Color),
      dur = clamp(args.Duration, 0, 60),
      exp = args.ExpireAfterCycle == true or nil,
    }
  end,
  StopFlashing = function()
    return {}
  end,
  Shake = function(args)
    return {
      spd = clamp(args.Speed, 0, 10000),
      dist = clamp(args.Distance, -5000, 5000),
      dur = clamp(args.Duration, 0, 60),
      fall = clamp(args.FalloffSpeed, 0, 50000),
      a = clamp(args.Angle, -360, 720),
    }
  end,
  AdjustZLocation = function(args)
    local dist = clamp(args.Distance, -5000, 5000)
    if dist == nil then return nil end
    return {
      dist = dist,
      dur = clamp(args.Duration, 0, 60),
      easeIn = clamp(args.EaseIn, 0, 1),
      easeOut = clamp(args.EaseOut, 0, 1),
    }
  end,
  SetHSV = function(args)
    local hsv = normHsv(args.HSV)
    if not hsv then return nil end
    local vct = (args.ValueChangeType == "Absolute" or args.ValueChangeType == "Multiply" or args.ValueChangeType == "Add")
      and args.ValueChangeType or nil
    return { hsv = hsv, vct = vct, dur = clamp(args.Duration, 0, 60) }
  end,
  SetRGB = function(args)
    local col = normColor(args.Color)
    if not col then return nil end
    return {
      col = col,
      dur = clamp(args.Duration, 0, 60),
      easeIn = clamp(args.EaseIn, 0, 1),
      easeOut = clamp(args.EaseOut, 0, 1),
    }
  end,
  SetScaleX = function(args)
    local val = clamp(args.Fraction, -100, 100)
    if val == nil then return nil end
    return {
      val = val,
      dur = clamp(args.Duration, 0, 60),
      easeIn = clamp(args.EaseIn, 0, 1),
      easeOut = clamp(args.EaseOut, 0, 1),
    }
  end,
  SetScaleY = function(args)
    local val = clamp(args.Fraction, -100, 100)
    if val == nil then return nil end
    return {
      val = val,
      dur = clamp(args.Duration, 0, 60),
      easeIn = clamp(args.EaseIn, 0, 1),
      easeOut = clamp(args.EaseOut, 0, 1),
    }
  end,
  FlipHorizontal = function()
    return {}
  end,
  AddOutline = function(args)
    return {
      r = clamp(args.R, 0, 255),
      gr = clamp(args.G, 0, 255),
      b = clamp(args.B, 0, 255),
      opa = clamp(args.Opacity, 0, 1),
      thk = clamp(args.Thickness, 0, 50),
      thr = clamp(args.Threshold, 0, 1),
    }
  end,
  RemoveOutline = function()
    return {}
  end,
  SetAnimationFrameTarget = function(args)
    local name = validAnim(args.Name)
    local val = clamp(args.Fraction, 0, 1)
    if not name or val == nil then return nil end
    return {
      name = name,
      val = val,
      inst = args.Instant == true or nil,
    }
  end,
  SwapAnimation = function(args)
    local name = validAnim(args.Name)
    if not name then return nil end
    return {
      name = name,
      dest = validAnim(args.DestinationName),
      rev = args.Reverse == true or nil,
    }
  end,
}

local ENTITY_FX_NAMES = {}
for fn in pairs(ENTITY_FX_SPECS) do ENTITY_FX_NAMES[#ENTITY_FX_NAMES + 1] = fn end
table.sort(ENTITY_FX_NAMES)
Part.ENTITY_FX_NAMES = ENTITY_FX_NAMES

local function captureEntityFx(self, st, g, fn, args)
  if type(args) ~= "table" then return end
  local co = coKey()
  if inHighLevelPresentation(st, co) then return end
  local spec = ENTITY_FX_SPECS[fn]
  local fields = spec and spec(args)
  if not fields then return end
  if fn == "SwapAnimation" then
    local ev = { op = "entity_fx", fn = fn }
    for k, v in pairs(fields) do ev[k] = v end
    emitPres(self, st, "entityFx", ev, "efx:" .. fn .. ":" .. tostring(ev.name) .. ":" .. tostring(ev.dest))
    return
  end
  for _, id in ipairs(targetsOf(args)) do
    local key = WorldView.entityKey(self, g, id)
    if key then
      local ev = { op = "entity_fx", fn = fn, e = key }
      for k, v in pairs(fields) do ev[k] = v end
      emitPres(self, st, "entityFx", ev, "efx:" .. fn .. ":" .. key)
    end
  end
end

------------------------------------------------- Module 3: Declarative Screen FX --

local SCREEN_FX_SPECS = {
  ShakeScreen = function(args)
    return {
      spd = clamp(args.Speed, 0, 10000),
      dist = clamp(args.Distance, 0, 500),
      dur = clamp(args.Duration, 0, 60),
      fall = clamp(args.FalloffSpeed, 0, 50000),
      a = clamp(args.Angle, -360, 720),
    }
  end,
  AdjustColorGrading = function(args)
    local name = validName(args.Name)
    if not name then return nil end
    return { name = name, dur = clamp(args.Duration, 0, 60) }
  end,
  AdjustFullscreenBloom = function(args)
    local name = validName(args.Name)
    if not name then return nil end
    return { name = name, dur = clamp(args.Duration, 0, 60) }
  end,
  AdjustRadialBlurStrength = function(args)
    local val = clamp(args.Fraction, 0, 10)
    if val == nil then return nil end
    return { val = val, dur = clamp(args.Duration, 0, 60) }
  end,
  AdjustRadialBlurDistance = function(args)
    local val = clamp(args.Fraction, 0, 10)
    if val == nil then return nil end
    return { val = val, dur = clamp(args.Duration, 0, 60) }
  end,
  FadeIn = function(args)
    return { dur = clamp(args.Duration, 0, 60), col = normColor(args.Color) }
  end,
  FadeOut = function(args)
    return { dur = clamp(args.Duration, 0, 60), col = normColor(args.Color) }
  end,
}

local SCREEN_FX_NAMES = {}
for fn in pairs(SCREEN_FX_SPECS) do SCREEN_FX_NAMES[#SCREEN_FX_NAMES + 1] = fn end
table.sort(SCREEN_FX_NAMES)
Part.SCREEN_FX_NAMES = SCREEN_FX_NAMES

local function captureScreenFx(self, st, fn, args)
  if type(args) ~= "table" then return end
  local co = coKey()
  if st.inFullScreenFade[co] then return end
  local spec = SCREEN_FX_SPECS[fn]
  local fields = spec and spec(args)
  if not fields then return end
  local ev = { op = "screen_fx", fn = fn }
  for k, v in pairs(fields) do ev[k] = v end
  local dkey = "sfx:" .. fn .. ":" .. tostring(ev.name or ev.val or ev.dist or "")
  emitPres(self, st, "screenFx", ev, dkey)
end

local function captureFullScreenFade(self, st, fn, animationName, colorGradeName, colorGradeFadeDuration)
  local ev = {
    op = "screen_fx",
    fn = fn,
    name = validAnim(animationName),
    dest = validName(colorGradeName),
    dur = clamp(colorGradeFadeDuration, 0, 60),
  }
  emitPres(self, st, "screenFx", ev, "fsf:" .. fn .. ":" .. tostring(ev.name or "default"))
end

------------------------------------------------- Module 6/7/8: Camera, Clamps & Static Map Objects --

local function isScreenAnchorId(g, id)
  local anchors = type(g) == "table" and type(g.ScreenAnchors) == "table" and g.ScreenAnchors or nil
  if not anchors then return false end
  for _, v in pairs(anchors) do
    if v == id then return true end
    if type(v) == "table" then
      for _, sub in ipairs(v) do
        if sub == id then return true end
      end
    end
  end
  return false
end

local function isTrackedDynamicEntity(self, g, id)
  if seatOfId(self, id) ~= nil or id == heroIdOf(g) then return true end
  if type(g) == "table" then
    if type(g.ActiveEnemies) == "table" and g.ActiveEnemies[id] ~= nil then return true end
    if type(g.RequiredKillEnemies) == "table" and g.RequiredKillEnemies[id] ~= nil then return true end
    if type(g.LootObjects) == "table" and g.LootObjects[id] ~= nil then return true end
    local ms = type(g.MapState) == "table" and g.MapState or nil
    if ms and type(ms.OfferedExitDoors) == "table" and ms.OfferedExitDoors[id] ~= nil then return true end
  end
  if WorldView.entityKey(self, g, id) ~= nil then return true end
  return false
end

local function staticMapIds(self, g, args)
  local out, seen = {}, {}
  for _, id in ipairs(targetsOf(args)) do
    if stockId(id) and id < Part.STATIC_MAP_ID_MAX and not seen[id]
      and not isScreenAnchorId(g, id) and not isTrackedDynamicEntity(self, g, id) then
      seen[id] = true
      out[#out + 1] = id
      if #out >= 64 then break end
    end
  end
  return out
end

local function captureCamFx(self, st, g, fn, args)
  if type(args) ~= "table" then return end
  if fn == "LockCamera" then
    if self.authorityCamera and self.authorityCamera._inFrame == true then return end
    if type(args.Ids) == "table" and #args.Ids > 1 then return end
  end
  local ev = {
    op = "cam_fx",
    fn = fn,
    dur = clamp(args.Duration, 0, 30),
    ox = clamp(args.OffsetX, -4000, 4000),
    oy = clamp(args.OffsetY, -4000, 4000),
    fromCur = args.FromCurrentLocation == true or nil,
    retarget = args.Retarget == true or nil,
    easeIn = clamp(args.EaseIn, 0, 1),
    easeOut = clamp(args.EaseOut, 0, 1),
  }
  if fn == "FocusCamera" then
    ev.frac = clamp(args.Fraction, 0.1, 4, true)
    if ev.frac == nil then return end
    ev.ztype = validName(args.ZoomType)
  else
    local id = stockId(args.Id) and args.Id
      or (type(args.Ids) == "table" and #args.Ids == 1 and stockId(args.Ids[1]) and args.Ids[1] or nil)
    if not id then return end
    if seatOfId(self, id) ~= nil or id == heroIdOf(g) then
      ev.hero = true
    else
      local key = WorldView.entityKey(self, g, id)
      if key then
        ev.e = key
      elseif id < Part.STATIC_MAP_ID_MAX then
        ev.tid = id
      else
        return
      end
    end
  end
  local dkey = "cam:" .. fn .. ":" .. tostring(ev.tid or ev.e or (ev.hero and "hero") or ev.frac or "")
  emitPres(self, st, "camFx", ev, dkey)
end

local function captureCamClamp(self, st, fn, args)
  local ev = { op = "cam_clamp", fn = fn }
  if fn == "SetCameraClamp" then
    if type(args) ~= "table" or type(args.Ids) ~= "table" then return end
    local ids = {}
    for _, id in ipairs(args.Ids) do
      if stockId(id) then
        ids[#ids + 1] = id
        if #ids >= 64 then break end
      end
    end
    if #ids == 0 then return end
    ev.ids = ids
    ev.soft = clamp(args.SoftClamp, 0, 10)
  end
  local dkey = "clamp:" .. fn .. ":" .. tostring(ev.ids and ev.ids[1] or "clr") .. ":" .. tostring(ev.ids and #ev.ids or 0)
  emitPres(self, st, "camClamp", ev, dkey)
end

local MAP_OBJ_NAMES = { "SetAlpha", "SetAnimation", "CreateAnimation", "StopAnimation", "Destroy" }
Part.MAP_OBJ_NAMES = MAP_OBJ_NAMES

local function captureMapObj(self, st, g, fn, args)
  if type(args) ~= "table" then return end
  local co = coKey()
  if inHighLevelPresentation(st, co) or st.inFullScreenFade[co] then return end
  local ids = staticMapIds(self, g, args)
  if #ids == 0 then return end
  local ev = { op = "map_obj", fn = fn, ids = ids }
  if fn == "SetAlpha" then
    ev.val = clamp(args.Fraction, 0, 1)
    if ev.val == nil then return end
    ev.dur = clamp(args.Duration, 0, 60)
    ev.easeIn = clamp(args.EaseIn, 0, 1)
    ev.easeOut = clamp(args.EaseOut, 0, 1)
  elseif fn == "SetAnimation" or fn == "CreateAnimation" or fn == "StopAnimation" then
    ev.anim = validAnim(args.Name)
    if not ev.anim then return end
    if fn == "CreateAnimation" then
      ev.g = validName(args.Group)
      ev.ox = clamp(args.OffsetX, -2000, 2000)
      ev.oy = clamp(args.OffsetY, -2000, 2000)
      ev.oz = clamp(args.OffsetZ, -2000, 2000)
      ev.sc = clamp(args.Scale, 0, 10, true)
    end
  end
  local dkey = "mo:" .. fn .. ":" .. tostring(ids[1]) .. ":" .. tostring(#ids) .. ":" .. tostring(ev.anim or ev.val or "")
  emitPres(self, st, "mapObj", ev, dkey)
end

------------------------------------------------- Module 4: Dynamic BGM & SFX --

local MUSIC_HOOKS = {
  "MusicPlayer", "SecretMusicPlayer", "SetMusicSection", "EndMusic",
  "PauseMusic", "ResumeMusic", "StopSecretMusic", "StopSecretMusicTheme",
  "PauseSecretMusic", "ResumeSecretMusic", "StartBossRoomMusic",
}
Part.MUSIC_HOOKS = MUSIC_HOOKS

-- snap2 room.bgm (called from WorldView.snapshot).
function Game:PresMirrorBgmView(inst)
  local g = rom and rom.game
  local as = type(g) == "table" and type(g.AudioState) == "table" and g.AudioState or nil
  if not as then return nil end
  local track = validCue(as.MusicName)
  local secret = validCue(as.SecretMusicName)
  if not track and not secret then return nil end
  local st = self.presMirror
  local bgm = {
    track = track,
    secret = secret,
    sec = clamp(as.MusicSection, 0, 100),
    paused = as.MusicPaused == true or nil,
    spaused = as.SecretMusicPaused == true or nil,
    stems = validNameList(as.MusicActiveStems),
    muted = validNameList(as.MusicMutedStems),
    boss = (st ~= nil and st.bossMusicInst ~= nil and st.bossMusicInst == inst) or nil,
    gen = (st ~= nil and stockId(st.bgmGen)) and st.bgmGen or nil,
  }
  if not Messages.validBgm(bgm) then return nil end
  return bgm
end

local function capturePlaySound(self, st, g, args, handle)
  if type(args) ~= "table" then return end
  local co = coKey()
  if st.inMusic[co] or inHighLevelPresentation(st, co) then return end
  local cue = validCue(args.Name)
  if not cue or cue == "/EmptyCue" then return end
  -- Music tracks are synced via snap2 room.bgm, never as one-shot ev2 sounds.
  if cue:sub(1, 7) == "/Music/" then return end
  local key, seat, own
  if stockId(args.Id) then
    key = WorldView.entityKey(self, g, args.Id)
    if not key and isUiHoverCue(cue) then return end
    seat = seatOfId(self, args.Id)
    if seat and isOwnWeaponCue(cue) then own = true end
  end
  local sid = stockId(handle) and handle or nil
  local ev = {
    op = "sound",
    fn = "play",
    cue = cue,
    sid = sid,
    e = key,
    delay = clamp(args.Delay, 0, 15),
    vol = clamp(args.Volume, 0, 4),
    s = seat,
    own = own,
  }
  local dedup = "snd:" .. cue .. ":" .. tostring(key or "g")
  if emitPres(self, st, "sound", ev, dedup) and sid then
    local inst = currentInst(self)
    if inst then recordSoundHandle(st, inst, sid, cue) end
  end
end

local function captureStopSound(self, st, args)
  if type(args) ~= "table" then return end
  local co = coKey()
  if st.inMusic[co] or inHighLevelPresentation(st, co) then return end
  local sid = stockId(args.Id) and args.Id or nil
  if not sid or st.soundIds[sid] == nil then return end
  local cue = st.soundIds[sid]
  st.soundIds[sid] = nil
  local ev = {
    op = "sound",
    fn = "stop",
    sid = sid,
    cue = validCue(cue),
    dur = clamp(args.Duration, 0, 30),
  }
  emitPres(self, st, "sound", ev, "stp:" .. tostring(sid))
end

------------------------------------------------- Module 5: Sidebar Trait UI --

local function captureTraitActivate(self, st, g, trait, args)
  if type(trait) ~= "table" then return end
  local name = validName(trait.Name)
  if not name then return end
  local seat = currentSeat(self, g)
  if not seat then return end
  args = type(args) == "table" and args or {}
  local ev = {
    op = "trait_ui",
    fn = "activate",
    s = seat,
    name = name,
    anim = validAnim(args.CustomAnimation),
    sp = clamp(args.PlaySpeed, 0, 100),
    dur = clamp(args.Duration, 0, 300),
    flash = args.FlashOnActive == true or nil,
    ignFl = args.IgnoreFlash == true or nil,
    g = validName(args.GroupName),
  }
  emitPres(self, st, "traitUi", ev, "ta:" .. tostring(seat) .. ":" .. name)
end

local function captureTraitNumber(self, st, g, trait)
  if type(trait) ~= "table" then return end
  local name = validName(trait.Name)
  if not name then return end
  local seat = currentSeat(self, g)
  if not seat then return end
  local uses = trait.Uses
  if type(trait.RarityUpgradeData) == "table" and finite(trait.RarityUpgradeData.Uses) then
    uses = trait.RarityUpgradeData.Uses
  elseif finite(trait.BoonConversionUses) then
    uses = trait.BoonConversionUses
  end
  local ev = {
    op = "trait_ui",
    fn = "number",
    s = seat,
    name = name,
    uses = finite(uses) and uses or nil,
    rem = finite(trait.RemainingUses) and trait.RemainingUses or nil,
    stack = finite(trait.StackNum) and trait.StackNum >= 1 and trait.StackNum <= 99 and math.floor(trait.StackNum) or nil,
    mana = finite(trait.TotalManaRecovered) and trait.TotalManaRecovered or nil,
    heal = finite(trait.DoorHealReserve) and trait.DoorHealReserve or nil,
    rar = validName(trait.Rarity),
  }
  emitPres(self, st, "traitUi", ev, "tn:" .. tostring(seat) .. ":" .. name)
end

------------------------------------------------- Hook Registration & Diagnostics --

local function guarded(st, mapName, beforeFn, nextFn, ...)
  local co = coKey()
  local map = st[mapName]
  local top = not map[co]
  if top then
    pcall(beforeFn, ...)
    map[co] = true
  end
  local res = table.pack(pcall(nextFn, ...))
  if top then map[co] = nil end
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

function Game:PresMirrorHooks()
  if not self.session or not Session.isAuthority(self.session) then return {} end
  local specs = {
    -- Module 1: Overhead text, in-combat text, emotes, toast.
    { "PopOverheadText", function(nextFn, args, ...)
      local st, g = stateOf(self), rom and rom.game
      return guarded(st, "inOverhead", function(a) captureOverhead(self, st, g, a) end, nextFn, args, ...)
    end },
    { "InCombatTextArgs", function(nextFn, args, ...)
      local st, g = stateOf(self), rom and rom.game
      return guarded(st, "inCombatText", function(a) captureCombatText(self, st, g, a) end, nextFn, args, ...)
    end },
    { "PlayEmote", function(nextFn, args, ...)
      local st, g = stateOf(self), rom and rom.game
      return guarded(st, "inEmote", function(a) capturePlayEmote(self, st, g, a) end, nextFn, args, ...)
    end },
    { "PlayEmoteSimple", function(nextFn, source, args, originalArgs, ...)
      local st, g = stateOf(self), rom and rom.game
      return guarded(st, "inEmote", function(src, a, orig) capturePlayEmoteSimple(self, st, g, src, a, orig) end,
        nextFn, source, args, originalArgs, ...)
    end },
    { "PlayEmoteAnimFromSource", function(nextFn, source, args, ...)
      local st, g = stateOf(self), rom and rom.game
      return guarded(st, "inEmote", function(src, a) capturePlayEmoteFromSource(self, st, g, src, a) end,
        nextFn, source, args, ...)
    end },
    { "DisplayInfoToast", function(nextFn, source, args, ...)
      local st = stateOf(self)
      return guarded(st, "inToast", function(_, a) captureToast(self, st, a) end, nextFn, source, args, ...)
    end },
    -- Module 4: PlaySound / StopSound.
    { "PlaySound", function(nextFn, args, ...)
      local st, g = stateOf(self), rom and rom.game
      local res = table.pack(nextFn(args, ...))
      pcall(capturePlaySound, self, st, g, args, res[1])
      return table.unpack(res, 1, res.n)
    end },
    { "StopSound", function(nextFn, args, ...)
      local st = stateOf(self)
      pcall(captureStopSound, self, st, args)
      return nextFn(args, ...)
    end },
    -- Module 5: Sidebar trait UI flash & number update.
    { "TraitUIActivateTrait", function(nextFn, trait, args, ...)
      local st, g = stateOf(self), rom and rom.game
      pcall(captureTraitActivate, self, st, g, trait, args)
      return nextFn(trait, args, ...)
    end },
    { "UpdateTraitNumber", function(nextFn, trait, ...)
      local st, g = stateOf(self), rom and rom.game
      pcall(captureTraitNumber, self, st, g, trait)
      return nextFn(trait, ...)
    end },
  }

  -- Module 2: Declarative entity visual primitives.
  for _, fn in ipairs(ENTITY_FX_NAMES) do
    local name = fn
    specs[#specs + 1] = { name, function(nextFn, args, ...)
      local st, g = stateOf(self), rom and rom.game
      pcall(captureEntityFx, self, st, g, name, args)
      return nextFn(args, ...)
    end }
  end

  -- Module 3: Declarative fullscreen post-processing & screen shake.
  for _, fn in ipairs(SCREEN_FX_NAMES) do
    local name = fn
    specs[#specs + 1] = { name, function(nextFn, args, ...)
      local st = stateOf(self)
      pcall(captureScreenFx, self, st, name, args)
      return nextFn(args, ...)
    end }
  end
  for _, fn in ipairs({ "FullScreenFadeOutAnimation", "FullScreenFadeInAnimation" }) do
    local name = fn
    specs[#specs + 1] = { name, function(nextFn, animationName, colorGradeName, colorGradeFadeDuration, ...)
      local st = stateOf(self)
      return guarded(st, "inFullScreenFade", function(a, cg, dur)
        captureFullScreenFade(self, st, name, a, cg, dur)
      end, nextFn, animationName, colorGradeName, colorGradeFadeDuration, ...)
    end }
  end

  -- Module 6: Camera presentation primitives (PanCamera, FocusCamera, LockCamera).
  for _, fn in ipairs({ "PanCamera", "FocusCamera", "LockCamera" }) do
    local name = fn
    specs[#specs + 1] = { name, function(nextFn, args, ...)
      local st, g = stateOf(self), rom and rom.game
      pcall(captureCamFx, self, st, g, name, args)
      return nextFn(args, ...)
    end }
  end

  -- Module 7: Room camera clamps (SetCameraClamp, ClearCameraClamp).
  for _, fn in ipairs({ "SetCameraClamp", "ClearCameraClamp" }) do
    local name = fn
    specs[#specs + 1] = { name, function(nextFn, args, ...)
      local st = stateOf(self)
      pcall(captureCamClamp, self, st, name, args)
      return nextFn(args, ...)
    end }
  end

  -- Module 8: Static map obstacle visual primitives (non-entity map Things only).
  for _, fn in ipairs(MAP_OBJ_NAMES) do
    local name = fn
    specs[#specs + 1] = { name, function(nextFn, args, ...)
      local st, g = stateOf(self), rom and rom.game
      pcall(captureMapObj, self, st, g, name, args)
      return nextFn(args, ...)
    end }
  end

  -- Module 4: Music state hooks (suppresses nested PlaySound/StopSound & bumps bgmGen).
  for _, fn in ipairs(MUSIC_HOOKS) do
    local name = fn
    specs[#specs + 1] = { name, function(nextFn, ...)
      local st = stateOf(self)
      local co = coKey()
      local top = not st.inMusic[co]
      if top then st.inMusic[co] = true end
      local res = table.pack(pcall(nextFn, ...))
      if top then st.inMusic[co] = nil end
      st.bgmGen = (st.bgmGen or 0) + 1
      st.counts.bgm = (st.counts.bgm or 0) + 1
      if name == "StartBossRoomMusic" then
        st.bossMusicInst = currentInst(self)
      elseif name == "EndMusic" then
        st.bossMusicInst = nil
      end
      if not res[1] then error(res[2], 0) end
      return table.unpack(res, 2, res.n)
    end }
  end

  return specs
end

function Game:PresMirrorLine()
  local st = self.presMirror
  local c = st and st.counts or {}
  return ("presMirror overhead=%d combatText=%d emote=%d toast=%d entityFx=%d screenFx=%d sound=%d bgm=%d traitUi=%d dedup=%d throttled=%d camFx=%d camClamp=%d mapObj=%d"):format(
    c.overhead or 0, c.combatText or 0, c.emote or 0, c.toast or 0,
    c.entityFx or 0, c.screenFx or 0, c.sound or 0, c.bgm or 0, c.traitUi or 0,
    c.dedup or 0, c.throttled or 0, c.camFx or 0, c.camClamp or 0, c.mapObj or 0)
end

return Part
