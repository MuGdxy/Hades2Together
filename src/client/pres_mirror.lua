-- Guest-side declarative presentation primitive dispatcher & dynamic BGM sync
-- (D099 + D040).
--
-- Receives validated ev2 k="pres" events and snap2 room.bgm state from the
-- authority and executes native stock presentation calls on view-owned puppets,
-- the own local hero, or screen post-processing / audio channels:
--   - overhead / combat_text / emote / toast: native stock thread calls
--   - entity_fx: declarative dispatch on non-native puppets or ownHero only
--     (never mutates native map objects; zero nativeFx conflicts)
--   - screen_fx: fullscreen shake/grading/bloom/radial blur/fade, yielding to
--     D095 CutscenePlay & D098 RoomIntro and auto-clearing on room change/reset
--   - bgm / sound: state-driven BGM sync (releases in D068 local Crossroads)
--     and deduplicated SFX (skips own-seat locally predicted weapon cues)
--   - trait_ui: per-seat sidebar boon flash & stack/use counter refresh

local Puppet = import("hack/puppet.lua")

local PresMirror = {
  MAX_SOUND_HANDLES = 256,
}

local function ensureState(st)
  st.counts = st.counts or {
    overhead = 0, combatText = 0, emote = 0, toast = 0,
    entityFx = 0, screenFx = 0, sound = 0, bgm = 0, traitUi = 0,
    camFx = 0, camClamp = 0, mapObj = 0,
    skipped = 0, errors = 0,
  }
  st.screenDirty = st.screenDirty or {
    color = false, bloom = false, radialStrength = false, radialDist = false, fade = false, transition = false,
  }
  st.soundMap = st.soundMap or {}
  st.soundOrder = st.soundOrder or {}
  st.bgm = st.bgm or {
    takingOver = false,
    track = nil, sec = nil, paused = false,
    secret = nil, spaused = false,
    stems = nil, muted = nil, boss = false,
  }
  return st
end

function PresMirror.new()
  return ensureState({
    inst = nil,
    toastActive = false,
    lastError = nil,
  })
end

local function bump(st, key)
  st.counts[key] = (st.counts[key] or 0) + 1
end

local function fail(st, label, err)
  st.counts.errors = (st.counts.errors or 0) + 1
  st.lastError = (label .. ":" .. tostring(err)):gsub("%s+", "_"):sub(1, 160)
end

local function exists(g, id)
  if type(id) ~= "number" or id <= 0 then return false end
  if type(g.IdExists) ~= "function" then return true end
  local ok, res = pcall(g.IdExists, { Id = id })
  return ok and res == true
end

local function call(st, label, fn, ...)
  if type(fn) ~= "function" then return false end
  local ok, res = pcall(fn, ...)
  if not ok then
    fail(st, label, res)
    return false
  end
  return true, res
end

local function runThreaded(st, label, g, fn, ...)
  if type(fn) ~= "function" then return false end
  local ok, res
  if type(g.thread) == "function" then
    ok, res = pcall(g.thread, fn, ...)
  else
    ok, res = pcall(fn, ...)
  end
  if not ok then
    fail(st, label, res)
    return false
  end
  return true, res
end

-- Resolves an authority entity key to a local guest Thing id.
-- When allowNative is false (entity_fx), native map objects are excluded so
-- view-owned puppets and ownHero are driven without any nativeFx conflict.
local function resolveTarget(view, g, key, allowNative)
  if type(key) ~= "string" then return nil, false end
  local puppets = view and view.puppets
  if not puppets then return nil, false end
  if view.ownKey ~= nil and key == view.ownKey then
    if exists(g, puppets.ownHero) then return puppets.ownHero, false end
    return nil, false
  end
  local p = puppets.byKey and puppets.byKey[key]
  if not p or not exists(g, p.id) then return nil, false end
  if p.native and not allowNative then return nil, false end
  return p.id, p.c == "hero"
end

local function sameList(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function copyList(list)
  if type(list) ~= "table" then return nil end
  local out = {}
  for i = 1, #list do out[i] = list[i] end
  return out
end

local function recordLocalSound(st, sid, handle)
  if st.soundMap[sid] == nil then
    st.soundOrder[#st.soundOrder + 1] = sid
    while #st.soundOrder > PresMirror.MAX_SOUND_HANDLES do
      local old = table.remove(st.soundOrder, 1)
      st.soundMap[old] = nil
    end
  end
  st.soundMap[sid] = handle
end

------------------------------------------------- Module 1: Text / Emote / Toast --

local function playOverhead(st, view, g, ev)
  if type(g.PopOverheadText) ~= "function" then return end
  local targetId = resolveTarget(view, g, ev.e, true)
  if not targetId then
    local own = view and view.puppets and view.puppets.ownHero
    if exists(g, own) then targetId = own end
  end
  local args = {
    TargetId = targetId,
    Text = ev.text,
    Amount = ev.amt,
    Color = ev.col,
    IconPath = ev.icon,
    Delay = ev.delay,
    HoldDuration = ev.hold,
    FadeOutDuration = ev.fade,
    OffsetX = ev.ox,
    OffsetY = ev.oy,
    TextOffsetY = ev.toy,
    TextAnchorOffsetY = ev.taoy,
    ShadowAnimName = ev.shAnim,
    ShadowScale = ev.shSc,
    SkipShadow = ev.skipSh,
    GroupName = ev.g,
    UseScreenLocation = ev.scr,
  }
  if runThreaded(st, "PopOverheadText", g, g.PopOverheadText, args) then
    bump(st, "overhead")
  end
end

local function playCombatText(st, view, g, ev)
  local targetId = resolveTarget(view, g, ev.e, true)
  if not targetId then
    local own = view and view.puppets and view.puppets.ownHero
    if exists(g, own) then targetId = own end
  end
  if not targetId then
    bump(st, "skipped")
    return
  end
  local args = {
    TargetId = targetId,
    Text = ev.text,
    Duration = ev.dur,
    PreDelay = ev.delay,
    FadeDuration = ev.fade,
    Angle = ev.a,
    Group = ev.g,
    OffsetX = ev.ox,
    OffsetY = ev.oy,
    RiseDistance = ev.rise,
    SkipRise = ev.skipRise,
    SkipShadow = ev.skipSh,
    SkipFlash = ev.skipFl,
    FlashAnimation = ev.flAnim,
    FlashGroup = ev.flG,
    SoundName = ev.sfx,
    TextColor = ev.col,
    FontSize = ev.fsize,
    ImagePath = ev.img,
    LuaKey = ev.lkey,
    LuaValue = ev.lval,
    UseDescription = ev.useDesc,
    UseProgressiveStack = ev.stack,
    ScreenSpace = ev.scr,
  }
  if type(g.InCombatTextArgs) == "function" then
    if runThreaded(st, "InCombatTextArgs", g, g.InCombatTextArgs, args) then
      bump(st, "combatText")
    end
  elseif type(g.InCombatText) == "function" then
    if runThreaded(st, "InCombatText", g, g.InCombatText, targetId, ev.text, ev.dur, args) then
      bump(st, "combatText")
    end
  end
end

local function playEmote(st, view, g, ev)
  local targetId = resolveTarget(view, g, ev.e, true)
  if not targetId then
    local own = view and view.puppets and view.puppets.ownHero
    if exists(g, own) then targetId = own end
  end
  if not targetId then
    bump(st, "skipped")
    return
  end
  -- Stock PlayEmote requires MapState.ActiveObstacles[targetId] which puppets
  -- intentionally stay out of (D040). PlayEmoteSimple renders identically on
  -- any world entity id without touching gameplay registries.
  if type(g.PlayEmoteSimple) == "function" then
    local args = {
      TargetId = targetId,
      AnimationName = ev.anim,
      Group = ev.g or "Combat_UI_World",
      OffsetZ = ev.oz,
      Sound = ev.sfx,
      ShakeSpeed = ev.shSpd,
      ShakeDistance = ev.shDist,
      DurationMin = ev.dur or 1.2,
      DurationMax = ev.dur or 1.2,
      Delay = ev.delay or 0,
    }
    if runThreaded(st, "PlayEmoteSimple", g, g.PlayEmoteSimple, nil, args) then
      bump(st, "emote")
    end
  elseif type(g.PlayEmote) == "function" then
    local args = {
      TargetId = targetId,
      AnimationName = ev.anim,
      Group = ev.g or "Combat_UI_World",
      OffsetZ = ev.oz,
      PlaySound = ev.sfx ~= nil,
      SoundName = ev.sfx,
      Shake = ev.shSpd ~= nil,
      DurationMin = ev.dur or 1.2,
      DurationMax = ev.dur or 1.2,
    }
    if runThreaded(st, "PlayEmote", g, g.PlayEmote, args) then
      bump(st, "emote")
    end
  elseif type(g.CreateAnimation) == "function" then
    if call(st, "CreateAnimation", g.CreateAnimation, {
      Name = ev.anim, DestinationId = targetId, Group = ev.g or "Combat_UI_World", OffsetZ = ev.oz,
    }) then
      bump(st, "emote")
    end
  end
end

local function playToast(st, g, ev, ctx)
  if ctx.cutsceneActive then
    bump(st, "skipped")
    return
  end
  if type(g.DisplayInfoToast) ~= "function" then return end
  local args = {
    Title = ev.title,
    Text = ev.text,
    Animation = ev.anim,
    WaitTime = 0,
    Duration = ev.dur or 1.0,
  }
  st.toastActive = true
  local ok = runThreaded(st, "DisplayInfoToast", g, function()
    local ran, err = pcall(g.DisplayInfoToast, nil, args)
    st.toastActive = false
    if not ran then
      if type(g.RemoveInputBlock) == "function" then
        pcall(g.RemoveInputBlock, { Name = "DisplayInfoToast" })
      end
      fail(st, "DisplayInfoToast", err)
    end
  end)
  if ok then bump(st, "toast") end
end

------------------------------------------------- Module 2: Declarative Entity FX --

local ENTITY_FX_DISPATCH = {
  Flash = function(g, id, ev)
    return g.Flash, {
      Id = id, Speed = ev.spd, MinFraction = ev.minF, MaxFraction = ev.maxF,
      Color = ev.col, Duration = ev.dur, ExpireAfterCycle = ev.exp,
    }
  end,
  StopFlashing = function(g, id)
    return g.StopFlashing, { Id = id }
  end,
  Shake = function(g, id, ev)
    return g.Shake, {
      Id = id, Speed = ev.spd, Distance = ev.dist, Duration = ev.dur,
      FalloffSpeed = ev.fall, Angle = ev.a,
    }
  end,
  AdjustZLocation = function(g, id, ev)
    return g.AdjustZLocation, {
      Id = id, Distance = ev.dist, Duration = ev.dur,
      EaseIn = ev.easeIn, EaseOut = ev.easeOut,
    }
  end,
  SetHSV = function(g, id, ev)
    return g.SetHSV, { Id = id, HSV = ev.hsv, ValueChangeType = ev.vct, Duration = ev.dur }
  end,
  SetRGB = function(g, id, ev)
    return g.SetRGB, { Id = id, Color = ev.col, Duration = ev.dur, EaseIn = ev.easeIn, EaseOut = ev.easeOut }
  end,
  SetScaleX = function(g, id, ev, isHeroPuppet)
    local factor = isHeroPuppet and Puppet.HERO_SCALE or 1
    return g.SetScaleX, { Id = id, Fraction = ev.val * factor, Duration = ev.dur, EaseIn = ev.easeIn, EaseOut = ev.easeOut }
  end,
  SetScaleY = function(g, id, ev, isHeroPuppet)
    local factor = isHeroPuppet and Puppet.HERO_SCALE or 1
    return g.SetScaleY, { Id = id, Fraction = ev.val * factor, Duration = ev.dur, EaseIn = ev.easeIn, EaseOut = ev.easeOut }
  end,
  FlipHorizontal = function(g, id)
    return g.FlipHorizontal, { Id = id }
  end,
  AddOutline = function(g, id, ev)
    return g.AddOutline, {
      Id = id, R = ev.r, G = ev.gr, B = ev.b,
      Opacity = ev.opa, Thickness = ev.thk, Threshold = ev.thr,
    }
  end,
  RemoveOutline = function(g, id)
    return g.RemoveOutline, { Id = id }
  end,
  SetAnimationFrameTarget = function(g, id, ev)
    return g.SetAnimationFrameTarget, {
      Name = ev.name, Fraction = ev.val, DestinationId = id, Instant = ev.inst,
    }
  end,
  SwapAnimation = function(g, _, ev)
    return g.SwapAnimation, { Name = ev.name, DestinationName = ev.dest, Reverse = ev.rev }
  end,
}

local function playEntityFx(st, view, g, ev)
  local builder = ENTITY_FX_DISPATCH[ev.fn]
  if not builder then return end
  local id, isHeroPuppet
  if ev.fn ~= "SwapAnimation" then
    id, isHeroPuppet = resolveTarget(view, g, ev.e, false)
    if not id then
      bump(st, "skipped")
      return
    end
  end
  local fn, args = builder(g, id, ev, isHeroPuppet)
  if call(st, ev.fn, fn, args) then
    bump(st, "entityFx")
  end
end

------------------------------------------------- Module 3: Declarative Screen FX --

local SCREEN_FX_DISPATCH = {
  ShakeScreen = function(_, g, ev)
    return g.ShakeScreen, {
      Speed = ev.spd, Distance = ev.dist, Duration = ev.dur,
      FalloffSpeed = ev.fall, Angle = ev.a,
    }
  end,
  AdjustColorGrading = function(st, g, ev)
    st.screenDirty.color = ev.name ~= "Off"
    return g.AdjustColorGrading, { Name = ev.name, Duration = ev.dur or 0 }
  end,
  AdjustFullscreenBloom = function(st, g, ev)
    st.screenDirty.bloom = ev.name ~= "Off"
    return g.AdjustFullscreenBloom, { Name = ev.name, Duration = ev.dur or 0 }
  end,
  AdjustRadialBlurStrength = function(st, g, ev)
    st.screenDirty.radialStrength = ev.val > 0
    return g.AdjustRadialBlurStrength, { Fraction = ev.val, Duration = ev.dur or 0 }
  end,
  AdjustRadialBlurDistance = function(st, g, ev)
    st.screenDirty.radialDist = ev.val > 0
    return g.AdjustRadialBlurDistance, { Fraction = ev.val, Duration = ev.dur or 0 }
  end,
  FadeOut = function(st, g, ev)
    st.screenDirty.fade = true
    return g.FadeOut, { Color = ev.col or { 0, 0, 0, 255 }, Duration = ev.dur or 0 }
  end,
  FadeIn = function(st, g, ev)
    st.screenDirty.fade = false
    return g.FadeIn, { Color = ev.col, Duration = ev.dur or 0 }
  end,
}

local function playScreenFx(st, g, ev, ctx)
  if ctx.cutsceneActive or ctx.roomIntroActive then
    bump(st, "skipped")
    return
  end
  if ev.fn == "FullScreenFadeOutAnimation" or ev.fn == "FullScreenFadeInAnimation" then
    local fn = g[ev.fn]
    if type(fn) ~= "function" then return end
    if ev.fn == "FullScreenFadeOutAnimation" then
      st.screenDirty.transition = true
      st.screenDirty.color = true
    else
      st.screenDirty.transition = false
      st.screenDirty.color = false
      st.screenDirty.bloom = false
    end
    if runThreaded(st, ev.fn, g, fn, ev.name, ev.dest, ev.dur) then
      bump(st, "screenFx")
    end
    return
  end
  local builder = SCREEN_FX_DISPATCH[ev.fn]
  if not builder then return end
  local fn, args = builder(st, g, ev)
  if call(st, ev.fn, fn, args) then
    bump(st, "screenFx")
  end
end

------------------------------------------------- Module 6/7/8: Camera, Clamps & Static Map Objects --

-- Camera hold for CameraWindow.guest while a mirrored PanCamera/FocusCamera runs.
function PresMirror.camera(st, now)
  if not st or not st.camHoldUntil then return nil end
  local t = type(now) == "number" and now or 0
  if t < st.camHoldUntil then
    return { hold = "pres:cam" }
  end
  st.camHoldUntil = nil
  return nil
end

local function playCamFx(st, view, g, ev, ctx)
  if ctx.cutsceneActive or ctx.roomIntroActive then
    bump(st, "skipped")
    return
  end
  local now = type(ctx.now) == "number" and ctx.now or 0
  if ev.fn == "FocusCamera" then
    if call(st, "FocusCamera", g.FocusCamera, {
      Fraction = ev.frac,
      Duration = ev.dur,
      ZoomType = ev.ztype,
    }) then
      local hold = math.min(12, (ev.dur or 1.0) + 0.5)
      st.camHoldUntil = math.max(st.camHoldUntil or 0, now + hold)
      bump(st, "camFx")
    end
    return
  end
  local targetId
  if ev.hero then
    local own = view and view.puppets and view.puppets.ownHero
    if exists(g, own) then targetId = own end
  elseif ev.e then
    targetId = resolveTarget(view, g, ev.e, true)
  elseif ev.tid and exists(g, ev.tid) then
    targetId = ev.tid
  end
  if not targetId then
    bump(st, "skipped")
    return
  end
  if ev.fn == "PanCamera" then
    if call(st, "PanCamera", g.PanCamera, {
      Id = targetId,
      Duration = ev.dur,
      OffsetX = ev.ox,
      OffsetY = ev.oy,
      FromCurrentLocation = ev.fromCur,
      Retarget = ev.retarget,
      EaseIn = ev.easeIn,
      EaseOut = ev.easeOut,
    }) then
      local hold = math.min(12, (ev.dur or 1.0) + 0.5)
      st.camHoldUntil = math.max(st.camHoldUntil or 0, now + hold)
      bump(st, "camFx")
    end
  elseif ev.fn == "LockCamera" then
    st.camHoldUntil = nil
    if call(st, "LockCamera", g.LockCamera, {
      Id = targetId,
      Duration = ev.dur,
      Retarget = ev.retarget,
      FromCurrentLocation = ev.fromCur,
    }) then
      bump(st, "camFx")
    end
  end
end

local function playCamClamp(st, g, ev)
  -- Persistent room camera clamp: never skipped during cutscene/intro transitions.
  if ev.fn == "ClearCameraClamp" then
    if call(st, "ClearCameraClamp", g.ClearCameraClamp) then
      bump(st, "camClamp")
    end
    return
  end
  local ids = {}
  for _, id in ipairs(ev.ids or {}) do
    if exists(g, id) then ids[#ids + 1] = id end
  end
  if #ids == 0 then
    bump(st, "skipped")
    return
  end
  if call(st, "SetCameraClamp", g.SetCameraClamp, { Ids = ids, SoftClamp = ev.soft }) then
    bump(st, "camClamp")
  end
end

local function isGuestProtectedId(view, g, id)
  local puppets = view and view.puppets
  if puppets then
    if puppets.ownHero == id then return true end
    if puppets.byId and puppets.byId[id] ~= nil then return true end
  end
  local anchors = type(g) == "table" and type(g.ScreenAnchors) == "table" and g.ScreenAnchors or nil
  if anchors then
    for _, v in pairs(anchors) do
      if v == id then return true end
    end
  end
  return false
end

local function playMapObj(st, view, g, ev)
  -- Strictly D040 visual-only operations on static map Things (never heroes, puppets, or UI).
  local ids = {}
  for _, id in ipairs(ev.ids or {}) do
    if not isGuestProtectedId(view, g, id) and exists(g, id) then
      ids[#ids + 1] = id
    end
  end
  if #ids == 0 then
    bump(st, "skipped")
    return
  end
  local fn = ev.fn
  if fn == "SetAlpha" then
    if call(st, "SetAlpha", g.SetAlpha, {
      Ids = ids,
      Fraction = ev.val,
      Duration = ev.dur,
      EaseIn = ev.easeIn,
      EaseOut = ev.easeOut,
    }) then
      bump(st, "mapObj")
    end
  elseif fn == "SetAnimation" then
    local args = #ids == 1
      and { DestinationId = ids[1], Name = ev.anim }
      or { DestinationIds = ids, Name = ev.anim }
    if call(st, "SetAnimation", g.SetAnimation, args) then
      bump(st, "mapObj")
    end
  elseif fn == "CreateAnimation" then
    local any = false
    for _, id in ipairs(ids) do
      if call(st, "CreateAnimation", g.CreateAnimation, {
        Name = ev.anim,
        DestinationId = id,
        Group = ev.g,
        OffsetX = ev.ox,
        OffsetY = ev.oy,
        OffsetZ = ev.oz,
        Scale = ev.sc,
      }) then
        any = true
      end
    end
    if any then bump(st, "mapObj") end
  elseif fn == "StopAnimation" then
    local any = false
    for _, id in ipairs(ids) do
      if call(st, "StopAnimation", g.StopAnimation, { Name = ev.anim, DestinationId = id }) then
        any = true
      end
    end
    if any then bump(st, "mapObj") end
  elseif fn == "Destroy" then
    if call(st, "Destroy", g.Destroy, { Ids = ids }) then
      bump(st, "mapObj")
    end
  end
end

------------------------------------------------- Module 4: Sound & Dynamic BGM --

local function playSound(st, view, g, ev, ctx)
  if ctx.cutsceneActive or ctx.roomIntroActive then
    bump(st, "skipped")
    return
  end
  if ev.fn == "play" then
    if ev.own == true and ((view and ev.s == view.seat) or (view and view.ownKey ~= nil and ev.e == view.ownKey)) then
      bump(st, "skipped")
      return
    end
    local targetId = resolveTarget(view, g, ev.e, true)
    local ok, handle = call(st, "PlaySound", g.PlaySound, {
      Name = ev.cue,
      Id = targetId,
      Delay = ev.delay,
      Volume = ev.vol,
    })
    if ok then
      bump(st, "sound")
      if ev.sid and type(handle) == "number" and handle > 0 then
        recordLocalSound(st, ev.sid, handle)
      end
    end
  elseif ev.fn == "stop" then
    local handle = ev.sid and st.soundMap[ev.sid] or nil
    if handle then
      st.soundMap[ev.sid] = nil
      if call(st, "StopSound", g.StopSound, { Id = handle, Duration = ev.dur }) then
        bump(st, "sound")
      end
    else
      bump(st, "skipped")
    end
  end
end

function PresMirror.releaseBgm(st, g, stopActive)
  ensureState(st)
  local b = st.bgm
  if stopActive and b.takingOver and type(g) == "table" then
    if b.secret ~= nil and type(g.StopSecretMusic) == "function" then
      call(st, "StopSecretMusic", g.StopSecretMusic, false)
    end
    if b.track ~= nil and type(g.EndMusic) == "function" then
      call(st, "EndMusic", g.EndMusic, nil, nil, 0.25, { IgnoreRecords = true })
    end
  end
  b.takingOver = false
  b.track, b.sec, b.paused = nil, nil, false
  b.secret, b.spaused = nil, false
  b.stems, b.muted, b.boss = nil, nil, false
end

function PresMirror.updateBgm(st, g, room, ctx)
  ensureState(st)
  ctx = ctx or {}
  if type(g) ~= "table" or ctx.localMode or ctx.cutsceneActive then return end
  local want = type(room) == "table" and room.bgm or nil
  local b = st.bgm
  if want == nil then
    if b.takingOver and (b.track ~= nil or b.secret ~= nil) then
      if b.secret ~= nil then call(st, "StopSecretMusic", g.StopSecretMusic, false) end
      if b.track ~= nil then call(st, "EndMusic", g.EndMusic, nil, nil, 0.25, { IgnoreRecords = true }) end
      b.track, b.sec, b.paused = nil, nil, false
      b.secret, b.spaused = nil, false
      b.stems, b.muted, b.boss = nil, nil, false
      bump(st, "bgm")
    end
    return
  end

  b.takingOver = true
  local changed = false

  if want.track ~= b.track then
    if want.track == nil then
      call(st, "EndMusic", g.EndMusic, nil, nil, 0.25, { IgnoreRecords = true })
    else
      call(st, "MusicPlayer", g.MusicPlayer, want.track, nil, nil, { IgnoreRecords = true })
    end
    b.track = want.track
    b.sec = nil
    b.paused = false
    b.stems, b.muted = nil, nil
    changed = true
  end

  if want.secret ~= b.secret then
    if want.secret == nil then
      call(st, "StopSecretMusic", g.StopSecretMusic, false)
    else
      call(st, "SecretMusicPlayer", g.SecretMusicPlayer, want.secret)
    end
    b.secret = want.secret
    b.spaused = false
    changed = true
  end

  if want.sec ~= nil and want.sec ~= b.sec then
    call(st, "SetMusicSection", g.SetMusicSection, want.sec)
    b.sec = want.sec
    changed = true
  end

  local wantBoss = want.boss == true
  if wantBoss and not b.boss then
    if want.sec == nil then call(st, "SetMusicSection", g.SetMusicSection, 2) end
    b.boss = true
    changed = true
  elseif not wantBoss then
    b.boss = false
  end

  local musicId = type(g.AudioState) == "table" and g.AudioState.MusicId or nil
  if want.stems ~= nil and not sameList(want.stems, b.stems) then
    if musicId ~= nil then
      call(st, "SetSoundCueValue", g.SetSoundCueValue, { Names = want.stems, Id = musicId, Value = 1, Duration = 0.75 })
    end
    b.stems = copyList(want.stems)
    changed = true
  end
  if want.muted ~= nil and not sameList(want.muted, b.muted) then
    if musicId ~= nil then
      call(st, "SetSoundCueValue", g.SetSoundCueValue, { Names = want.muted, Id = musicId, Value = 0, Duration = 0.75 })
    end
    b.muted = copyList(want.muted)
    changed = true
  end

  local wantPaused = want.paused == true
  if wantPaused ~= (b.paused == true) then
    if wantPaused then
      call(st, "PauseMusic", g.PauseMusic, {})
    else
      call(st, "ResumeMusic", g.ResumeMusic, {})
    end
    b.paused = wantPaused
    changed = true
  end

  local wantSpaused = want.spaused == true
  if wantSpaused ~= (b.spaused == true) then
    if wantSpaused then
      call(st, "PauseSecretMusic", g.PauseSecretMusic, {})
    else
      call(st, "ResumeSecretMusic", g.ResumeSecretMusic, {})
    end
    b.spaused = wantSpaused
    changed = true
  end

  if changed then bump(st, "bgm") end
end

------------------------------------------------- Module 5: Sidebar Trait UI --

local function findLocalTrait(g, name)
  if type(g.GetExistingUITrait) == "function" then
    local ok, found = pcall(g.GetExistingUITrait, { Name = name })
    if ok and type(found) == "table" then return found end
  end
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local hero = run and type(run.Hero) == "table" and run.Hero or nil
  for _, trait in ipairs(hero and type(hero.Traits) == "table" and hero.Traits or {}) do
    if type(trait) == "table" and trait.Name == name then return trait end
  end
  return nil
end

local function playTraitUi(st, view, g, ev)
  if not view or ev.s ~= view.seat then return end
  local trait = findLocalTrait(g, ev.name)
  if not trait then
    bump(st, "skipped")
    return
  end
  if ev.fn == "activate" then
    if call(st, "TraitUIActivateTrait", g.TraitUIActivateTrait, trait, {
      CustomAnimation = ev.anim,
      PlaySpeed = ev.sp,
      Duration = ev.dur,
      FlashOnActive = ev.flash,
      IgnoreFlash = ev.ignFl,
      GroupName = ev.g,
    }) then
      bump(st, "traitUi")
    end
  elseif ev.fn == "number" then
    if ev.rem ~= nil then trait.RemainingUses = ev.rem end
    if ev.uses ~= nil then trait.Uses = ev.uses end
    if ev.stack ~= nil then trait.StackNum = ev.stack end
    if ev.mana ~= nil then trait.TotalManaRecovered = ev.mana end
    if ev.heal ~= nil then trait.DoorHealReserve = ev.heal end
    if ev.rar ~= nil then trait.Rarity = ev.rar end
    if call(st, "UpdateTraitNumber", g.UpdateTraitNumber, trait) then
      bump(st, "traitUi")
    end
  end
end

------------------------------------------------- Lifecycle & Diagnostics --

function PresMirror.onEvent(st, view, g, ev, ctx)
  ensureState(st)
  if type(ev) ~= "table" or ev.k ~= "pres" or type(g) ~= "table" then return end
  ctx = ctx or {}
  local op = ev.op
  if op == "overhead" then playOverhead(st, view, g, ev)
  elseif op == "combat_text" then playCombatText(st, view, g, ev)
  elseif op == "emote" then playEmote(st, view, g, ev)
  elseif op == "toast" then playToast(st, g, ev, ctx)
  elseif op == "entity_fx" then playEntityFx(st, view, g, ev)
  elseif op == "screen_fx" then playScreenFx(st, g, ev, ctx)
  elseif op == "sound" then playSound(st, view, g, ev, ctx)
  elseif op == "trait_ui" then playTraitUi(st, view, g, ev)
  elseif op == "cam_fx" then playCamFx(st, view, g, ev, ctx)
  elseif op == "cam_clamp" then playCamClamp(st, g, ev)
  elseif op == "map_obj" then playMapObj(st, view, g, ev)
  end
end

function PresMirror.cleanup(st, g, reason)
  ensureState(st)
  if type(g) == "table" then
    local d = st.screenDirty
    if d.color then call(st, "AdjustColorGrading", g.AdjustColorGrading, { Name = "Off", Duration = 0 }); d.color = false end
    if d.bloom then call(st, "AdjustFullscreenBloom", g.AdjustFullscreenBloom, { Name = "Off", Duration = 0 }); d.bloom = false end
    if d.radialStrength then call(st, "AdjustRadialBlurStrength", g.AdjustRadialBlurStrength, { Fraction = 0, Duration = 0 }); d.radialStrength = false end
    if d.radialDist then call(st, "AdjustRadialBlurDistance", g.AdjustRadialBlurDistance, { Fraction = 0, Duration = 0 }); d.radialDist = false end
    if d.fade then call(st, "FadeIn", g.FadeIn, { Duration = 0 }); d.fade = false end
    if d.transition then
      if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.Transition ~= nil then
        if exists(g, g.ScreenAnchors.Transition) then
          call(st, "Destroy", g.Destroy, { Id = g.ScreenAnchors.Transition })
        end
        g.ScreenAnchors.Transition = nil
      end
      call(st, "FadeIn", g.FadeIn, { Duration = 0 })
      d.transition = false
    end
    if st.toastActive then
      call(st, "RemoveInputBlock", g.RemoveInputBlock, { Name = "DisplayInfoToast" })
      st.toastActive = false
    end
  end
  st.soundMap, st.soundOrder = {}, {}
  st.camHoldUntil = nil
  if reason == "hub_local" then
    PresMirror.releaseBgm(st, g, false)
  elseif reason == "reset" then
    PresMirror.releaseBgm(st, g, true)
  end
end

function PresMirror.onRoomChange(st, g, inst)
  ensureState(st)
  if inst ~= nil and st.inst ~= inst then
    if st.inst ~= nil then PresMirror.cleanup(st, g, "room_change") end
    st.inst = inst
  end
end

function PresMirror.lines(st, lines)
  st = ensureState(st or PresMirror.new())
  local c = st.counts
  local track = st.bgm and (st.bgm.secret or st.bgm.track) or "none"
  lines[#lines + 1] = ("presMirror overhead=%d combatText=%d emote=%d toast=%d entityFx=%d screenFx=%d sound=%d bgm=%d traitUi=%d errors=%d skipped=%d track=%s sec=%s camFx=%d camClamp=%d mapObj=%d"):format(
    c.overhead or 0, c.combatText or 0, c.emote or 0, c.toast or 0,
    c.entityFx or 0, c.screenFx or 0, c.sound or 0, c.bgm or 0,
    c.traitUi or 0, c.errors or 0, c.skipped or 0,
    tostring(track):gsub("%s", "_"), tostring(st.bgm and st.bgm.sec or "none"),
    c.camFx or 0, c.camClamp or 0, c.mapObj or 0)
end

return PresMirror
