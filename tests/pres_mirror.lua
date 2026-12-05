-- D099: Unified declarative presentation primitive mirror & Crossroads spawn
-- point alignment unit tests (offline, repo only).
--   luatex --luaonly tests/pres_mirror.lua

local root = (arg and arg[0] or "tests/pres_mirror.lua"):match("^(.*)[/\\]tests[/\\]pres_mirror%.lua$") or "."
package.path = root .. "/src/?.lua;" .. root .. "\\src\\?.lua;" .. package.path

import = function(path)
  local name = path:gsub("%.lua$", ""):gsub("[/\\]", ".")
  return require(name)
end

local Codec = import("protocol/codec.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local GameMod = import("hack/game.lua")
local WorldView = import("hack/world_view.lua")
local View = import("client/view.lua")
local PresMirror = import("client/pres_mirror.lua")
local Puppet = import("hack/puppet.lua")
local SeatBind = import("hack/seat_bind.lua")

local passed, failed = 0, 0
local function eq(a, b, what)
  if a ~= b then error(("%s: expected %s, got %s"):format(what or "assert", tostring(b), tostring(a)), 2) end
end
local function ok(cond, what)
  if not cond then error("expected truthy: " .. tostring(what), 2) end
end
local function test(name, fn)
  local ran, err = xpcall(fn, debug.traceback)
  if ran then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

-- Helper: creates an authority Game + mock rom.game world with two seats + enemy + npc.
local function makeAuthorityWorld()
  local g = {
    _worldTime = 1.0,
    SessionState = { MapLoads = 1 },
    SessionMapState = {},
    AudioState = {},
    ActiveEnemies = {},
    LootObjects = {},
    MapState = { ActiveObstacles = {}, OfferedExitDoors = {}, Reticles = {} },
    CurrentRun = {
      Hero = { ObjectId = 101, Name = "Hero", Health = 100, MaxHealth = 100, Mana = 50, MaxMana = 50 },
      CurrentRoom = { Name = "F_Combat01", HeroStartPoint = 10, HeroEndPoint = 20 },
    },
  }
  local locations = {
    [101] = { X = 100, Y = 100 },
    [102] = { X = 180, Y = 100 },
    [201] = { X = 400, Y = 200 },
    [301] = { X = 300, Y = 150 },
    [501] = { X = 300, Y = 150 },
    [10] = { X = 100, Y = 100 },
    [20] = { X = 1200, Y = 800 },
  }
  g.ActiveEnemies[201] = { ObjectId = 201, Name = "Guard", Health = 80, MaxHealth = 80 }
  g.MapState.ActiveObstacles[301] = {
    ObjectId = 301, Name = "NPC_Hecate", EmoteOffsetZ = 150,
    Emotes = { Smile = { AnimationName = "StatusIconSmile", SoundName = "/SFX/Menu Sounds/HeartGained" } },
  }
  g.IdExists = function(args) return type(args) == "table" and locations[args.Id] ~= nil end
  g.GetLocation = function(args) return locations[args.Id] end
  g.GetAngle = function() return 0 end
  g.GetName = function(args)
    if args.Id == 501 then return "BlankObstacle" end
    return "Thing"
  end
  g.IsLocationBlocked = function() return false end
  g.Teleport = function(args)
    if args.DestinationId and locations[args.DestinationId] then
      locations[args.Id] = { X = locations[args.DestinationId].X + (args.OffsetX or 0), Y = locations[args.DestinationId].Y + (args.OffsetY or 0) }
    elseif args.OffsetX and args.OffsetY then
      locations[args.Id] = { X = args.OffsetX, Y = args.OffsetY }
    end
  end

  local nextSoundId = 700
  local calls = {}
  local function stub(name, impl)
    g[name] = function(...)
      calls[#calls + 1] = { name = name, args = { ... } }
      if impl then return impl(...) end
    end
  end
  stub("PopOverheadText", function()
    -- Nested inner engine calls must be suppressed by coroutine guard.
    g.PlaySound({ Name = "/SFX/GoldPickup", Id = 101 })
    g.SetRGB({ Id = 101, Color = { 255, 255, 255, 255 } })
  end)
  stub("InCombatTextArgs", function(args)
    if args.SoundName then g.PlaySound({ Name = args.SoundName, Id = args.TargetId }) end
  end)
  stub("InCombatText", function(targetId, text, dur, extra)
    local a = extra or {}
    a.TargetId, a.Text, a.Duration = targetId, text, dur
    return g.InCombatTextArgs(a)
  end)
  stub("PlayEmote", function(args)
    g.PlaySound({ Name = "/SFX/Menu Sounds/HeartGained", Id = args.TargetId })
    g.Shake({ Id = args.TargetId, Speed = 150, Distance = 1.25, Duration = 1 })
  end)
  stub("PlayEmoteSimple", function() end)
  stub("PlayEmoteAnimFromSource", function() end)
  stub("DisplayInfoToast", function()
    g.PlaySound({ Name = "/SFX/Menu Sounds/BiomeMapRewardIcon" })
  end)
  for _, name in ipairs({
    "Flash", "StopFlashing", "Shake", "AdjustZLocation", "SetHSV", "SetRGB",
    "SetScaleX", "SetScaleY", "FlipHorizontal", "AddOutline", "RemoveOutline",
    "SetAnimationFrameTarget", "SwapAnimation",
    "ShakeScreen", "AdjustColorGrading", "AdjustFullscreenBloom",
    "AdjustRadialBlurStrength", "AdjustRadialBlurDistance", "FadeIn", "FadeOut",
    "SetAnimation", "CreateAnimation", "StopAnimation", "SetAlpha", "SetScale", "SetColor",
    "Damage", "CreateProjectileFromUnit", "PlaySpeech", "CreateAnimationsBetween",
    "TraitUIActivateTrait", "UpdateTraitNumber", "StartRoomPresentation",
  }) do
    stub(name)
  end
  g.SpawnObstacle = function(args)
    local id = 501
    if args.DestinationId and locations[args.DestinationId] then
      locations[id] = { X = locations[args.DestinationId].X, Y = locations[args.DestinationId].Y }
    elseif args.LocationX and args.LocationY then
      locations[id] = { X = args.LocationX, Y = args.LocationY }
    end
    return id
  end
  g.PlaySound = function(args)
    nextSoundId = nextSoundId + 1
    calls[#calls + 1] = { name = "PlaySound", args = { args }, id = nextSoundId }
    return nextSoundId
  end
  g.StopSound = function(args)
    calls[#calls + 1] = { name = "StopSound", args = { args } }
  end
  g.MusicPlayer = function(track)
    g.AudioState.MusicName = track
    g.AudioState.MusicId = 9001
    g.AudioState.MusicPaused = nil
    g.PlaySound({ Name = track })
  end
  g.SecretMusicPlayer = function(track)
    g.AudioState.SecretMusicName = track
    g.AudioState.SecretMusicId = 9002
    g.PlaySound({ Name = track })
  end
  g.SetMusicSection = function(sec)
    g.AudioState.MusicSection = sec
  end
  g.StartBossRoomMusic = function()
    g.SetMusicSection(2)
    g.AudioState.MusicActiveStems = { "Guitar", "Bass", "Drums" }
  end
  g.PauseMusic = function() g.AudioState.MusicPaused = true end
  g.ResumeMusic = function() g.AudioState.MusicPaused = false end
  g.EndMusic = function()
    g.StopSound({ Id = g.AudioState.MusicId, Duration = 0.25 })
    g.AudioState.MusicId = nil
    g.AudioState.MusicName = nil
    g.AudioState.MusicSection = nil
    g.AudioState.MusicPaused = nil
  end
  g.StopSecretMusic = function()
    g.AudioState.SecretMusicId = nil
    g.AudioState.SecretMusicName = nil
  end
  g.PauseSecretMusic = function() g.AudioState.SecretMusicPaused = true end
  g.ResumeSecretMusic = function() g.AudioState.SecretMusicPaused = false end
  g.StopSecretMusicTheme = function() g.AudioState.SecretMusicName = nil end

  rom = { game = g, data = {}, log = { warning = function() end, info = function() end } }
  config = { authorityPresentation = false }

  local session = Session.new("serve")
  Session.join(session, "P1")
  Session.join(session, "P2")
  local game = GameMod.new(session)
  local hero1 = g.CurrentRun.Hero
  local hero2 = { ObjectId = 102, Name = "Hero", Health = 100, MaxHealth = 100, Mana = 50, MaxMana = 50 }
  game.ActiveRoom = function() return g.CurrentRun.CurrentRoom end
  game.LoadedRoom = function() return { id = 1, generation = 1, room = g.CurrentRun.CurrentRoom } end
  game.SeatHero = function(_, seat)
    if seat == 1 then return hero1 end
    if seat == 2 then return hero2 end
  end
  game.StockSeat = function() return 1 end
  game.StockHero = function() return hero1 end
  game.SeatOfHero = function(_, h)
    if h == hero1 then return 1 end
    if h == hero2 then return 2 end
  end
  game:InstallHooks()
  local actors = {
    room = { id = 1, name = "F_Combat01", exitsUnlocked = false, encounter = { completed = false } },
    heroes = {
      { id = 101, playerId = 1, kind = "Hero", x = 100, y = 100, facing = 0, hp = 100, maxHp = 100, alive = true },
      { id = 102, playerId = 2, kind = "Hero", x = 180, y = 100, facing = 0, hp = 100, maxHp = 100, alive = true },
    },
    enemies = {
      { id = 201, kind = "Guard", x = 400, y = 200, facing = 0, hp = 80, maxHp = 80, alive = true },
    },
    npcs = {
      { id = 301, kind = "NPC_Hecate", x = 300, y = 150, facing = 0, hp = 0, maxHp = 0, alive = true },
    },
  }
  local snap = WorldView.snapshot(game, g, actors, 1, 2, { 0, 0 })
  return game, g, actors, snap, locations, hero2, calls
end

-- Helper: creates a guest View + mock guest game environment.
local function makeGuestEnv(seat, ownKey, puppetsByKey)
  local log = {}
  local nextSnd = 3000
  local heroTraits = {
    { Name = "ZeusWeaponBoon", Rarity = "Common", StackNum = 1, Uses = 3, RemainingUses = 3 },
  }
  local g = {
    CurrentRun = { Hero = { ObjectId = 9001, Traits = heroTraits } },
    AudioState = { MusicId = nil, MusicName = nil },
    IdExists = function(args) return type(args) == "table" and type(args.Id) == "number" and args.Id > 0 end,
    thread = function(fn, ...) return fn(...) end,
  }
  local function rec(name, fn)
    g[name] = function(...)
      log[#log + 1] = { name = name, args = { ... } }
      if fn then return fn(...) end
    end
  end
  for _, name in ipairs({
    "PopOverheadText", "InCombatTextArgs", "PlayEmoteSimple", "DisplayInfoToast",
    "Flash", "StopFlashing", "Shake", "AdjustZLocation", "SetHSV", "SetRGB",
    "SetScaleX", "SetScaleY", "FlipHorizontal", "AddOutline", "RemoveOutline",
    "SetAnimationFrameTarget", "SwapAnimation",
    "ShakeScreen", "AdjustColorGrading", "AdjustFullscreenBloom",
    "AdjustRadialBlurStrength", "AdjustRadialBlurDistance", "FadeIn", "FadeOut",
    "RemoveInputBlock", "StopSound", "SetMusicSection", "PauseMusic", "ResumeMusic",
    "EndMusic", "StopSecretMusic", "PauseSecretMusic", "ResumeSecretMusic",
    "SetSoundCueValue", "TraitUIActivateTrait", "UpdateTraitNumber", "Attach",
    "Teleport", "SetAngle", "SetGoalAngle", "SetAnimation",
  }) do
    rec(name)
  end
  g.PlaySound = function(args)
    nextSnd = nextSnd + 1
    log[#log + 1] = { name = "PlaySound", args = { args }, id = nextSnd }
    return nextSnd
  end
  g.MusicPlayer = function(track, info, dest, opts)
    g.AudioState.MusicName = track
    g.AudioState.MusicId = 8001
    log[#log + 1] = { name = "MusicPlayer", args = { track, info, dest, opts } }
  end
  g.SecretMusicPlayer = function(track)
    g.AudioState.SecretMusicName = track
    g.AudioState.SecretMusicId = 8002
    log[#log + 1] = { name = "SecretMusicPlayer", args = { track } }
  end
  local view = View.new()
  view.seat = seat
  view.ownKey = ownKey
  view.puppets.ownHero = 9001
  view.puppets.ownKey = ownKey
  view.puppets.byKey = puppetsByKey or {}
  return view, g, log, heroTraits
end

------------------------------------------------------------------ 1. Protocol --

test("1. protocol validates pres events, bgm, attached fx entities & codec roundtrip", function()
  local goodEvents = {
    { k = "pres", op = "overhead", e = "1:1", text = "HealingAmount", amt = 25, col = { 1, 1, 1, 1 }, icon = "GUI\\Icons\\Currency" },
    { k = "pres", op = "combat_text", e = "1:2", text = "Combat_Dodge", dur = 0.4, lkey = "TempTextData", lval = { Amount = 10, IconPath = "GUI/Icons/Health" } },
    { k = "pres", op = "emote", e = "1:3", anim = "StatusIconSmile", oz = 150, sfx = "/SFX/Menu Sounds/HeartGained", dur = 1.5, mode = "simple" },
    { k = "pres", op = "toast", title = "ThingUnlocked", text = "Codex_Unlocked_Subtitle", anim = "NewUnlock", dur = 2 },
    { k = "pres", op = "entity_fx", fn = "Flash", e = "1:2", spd = 1, minF = 0, maxF = 0.8, col = { 1, 1, 1, 1 }, dur = 0.5, exp = true },
    { k = "pres", op = "entity_fx", fn = "AdjustZLocation", e = "1:2", dist = 300, dur = 0.4 },
    { k = "pres", op = "entity_fx", fn = "SetHSV", e = "1:2", hsv = { 10, 0.5, 1 }, vct = "Absolute" },
    { k = "pres", op = "entity_fx", fn = "AddOutline", e = "1:2", r = 230, gr = 23, b = 0, opa = 0.8, thk = 3, thr = 0.6 },
    { k = "pres", op = "entity_fx", fn = "SwapAnimation", name = "FireFootstepL-Spawner", dest = "HeroFootstep", rev = true },
    { k = "pres", op = "screen_fx", fn = "ShakeScreen", spd = 900, dist = 6, dur = 0.5, fall = 1400 },
    { k = "pres", op = "screen_fx", fn = "AdjustColorGrading", name = "Team03", dur = 1.0 },
    { k = "pres", op = "screen_fx", fn = "AdjustRadialBlurStrength", val = 1.5, dur = 0.5 },
    { k = "pres", op = "sound", fn = "play", cue = "/SFX/GoldPickup", sid = 42, e = "1:1" },
    { k = "pres", op = "sound", fn = "stop", sid = 42, dur = 0.2 },
    { k = "pres", op = "trait_ui", fn = "activate", s = 2, name = "ZeusWeaponBoon", dur = 5, flash = true },
    { k = "pres", op = "trait_ui", fn = "number", s = 2, name = "ZeusWeaponBoon", rem = 2, stack = 3 },
  }
  for i, ev in ipairs(goodEvents) do
    eq(Messages.validViewEvent(ev), true, "valid pres event #" .. i)
    local rt = Codec.decode(Codec.encode(ev))
    eq(Messages.validViewEvent(rt), true, "roundtrip pres event #" .. i)
  end

  -- Invalid events must be rejected.
  eq(Messages.validViewEvent({ k = "pres", op = "unknown" }), false, "unknown op")
  eq(Messages.validViewEvent({ k = "pres", op = "overhead", text = "OK", extraBogus = 1 }), false, "extra key")
  eq(Messages.validViewEvent({ k = "pres", op = "combat_text", text = "A", lval = { Amount = { nested = 1 } } }), false, "nested lval rejected")
  eq(Messages.validViewEvent({ k = "pres", op = "entity_fx", fn = "Flash", spd = 1 }), false, "missing entity key on Flash")
  eq(Messages.validViewEvent({ k = "pres", op = "entity_fx", fn = "SetHSV", e = "1:1", hsv = { 1, 2 } }), false, "short hsv")
  eq(Messages.validViewEvent({ k = "pres", op = "screen_fx", fn = "AdjustColorGrading", dur = 1 }), false, "missing grading name")
  eq(Messages.validViewEvent({ k = "pres", op = "sound", fn = "play", cue = "not_a_cue" }), false, "invalid cue")
  eq(Messages.validViewEvent({ k = "pres", op = "trait_ui", fn = "activate", s = 0, name = "ZeusWeaponBoon" }), false, "invalid seat")

  -- View.validEv2 enforces seat <= capacity for pres events with seat s.
  eq(View.validEv2(Messages.ev2(1, { { k = "pres", op = "trait_ui", fn = "activate", s = 3, name = "ZeusWeaponBoon" } }), 2), false, "seat > capacity")
  eq(View.validEv2(Messages.ev2(1, { { k = "pres", op = "trait_ui", fn = "activate", s = 2, name = "ZeusWeaponBoon" } }), 2), true, "seat <= capacity")

  -- BGM validation & snap2 integration.
  local bgm = { track = "/Music/MusicHecate_MC", sec = 2, stems = { "Guitar", "Bass", "Drums" }, boss = true, gen = 3 }
  eq(Messages.validBgm(bgm), true, "valid bgm")
  eq(Messages.validBgm({}), false, "empty bgm rejected")
  eq(Messages.validBgm({ track = "bad_cue" }), false, "bad bgm cue rejected")
  local snap = Messages.snap2(1, 0.5, { name = "F_Boss01", inst = 1, exits = false, combat = true, bgm = bgm },
    { 0, 0 }, { { k = "1:9", c = "fx", n = "BlankObstacle", x = 10, y = 20, clip = "StatusIconChatting", att = "1:1", oz = 150, mkr = "speechBubble_00_M_JNT" } },
    { false, false })
  eq(Messages.validSnap2(snap), true, "snap2 with bgm + attached fx")
  eq(Messages.validViewEntity({ k = "1:2", c = "unit", n = "Guard", att = "1:1" }), false, "att only valid on fx")
end)

-------------------------------------------------------- 2. Module 1 + ChatBubble --

test("2. Module 1 captures overhead/combat_text/emote/toast without nested duplicates and syncs ChatBubbleId Attach", function()
  local game, g, actors = makeAuthorityWorld()
  WorldView.drain(game) -- clear any initial events

  g.PopOverheadText({ TargetId = 101, Amount = 50, Text = "HealingAmount", Color = { 1, 1, 1, 1 }, IconPath = "GUI\\Icons\\Currency" })
  g.InCombatText(201, "Combat_Dodge", 0.4, { SoundName = "/VO/MelinoeEmotes/EmoteDodging", FlashAnimation = "SkillProcFeedbackFx_MissDodge" })
  g.PlayEmote({ TargetId = 301, EmoteName = "Smile", PlaySound = true, Shake = true })
  g.DisplayInfoToast(nil, { Title = "ThingUnlocked", Text = "Codex_Unlocked_Subtitle", Duration = 2 })

  local msgs = WorldView.drain(game)
  local pres = {}
  for _, m in ipairs(msgs) do
    for _, ev in ipairs(m.list) do
      if ev.k == "pres" then pres[#pres + 1] = ev end
    end
  end
  -- Nested PlaySound/Shake/SetRGB inside the 4 high-level entries must be suppressed -> exactly 4 events!
  eq(#pres, 4, "no duplicate inner events")
  eq(pres[1].op, "overhead")
  eq(pres[1].text, "HealingAmount")
  eq(pres[1].amt, 50)
  eq(pres[2].op, "combat_text")
  eq(pres[2].text, "Combat_Dodge")
  eq(pres[3].op, "emote")
  eq(pres[3].anim, "StatusIconSmile")
  eq(pres[3].sfx, "/SFX/Menu Sounds/HeartGained")
  eq(pres[4].op, "toast")
  eq(pres[4].title, "ThingUnlocked")

  -- ChatBubbleId: SpawnObstacle(..., Group="Combat_UI", Attach=true) + SetAnimation("StatusIconChatting")
  local bubbleId = g.SpawnObstacle({
    Name = "BlankObstacle", DestinationId = 301, OffsetZ = 180,
    Group = "Combat_UI", Attach = true, AttachToMarkerName = "speechBubble_00_M_JNT",
  })
  g.SetAnimation({ DestinationId = bubbleId, Name = "StatusIconChatting" })
  local snap2 = WorldView.snapshot(game, g, actors, 2, 2, { 0, 0 })
  eq(Messages.validSnap2(snap2), true, "snap2 with ChatBubbleId valid")
  local fxEnt, npcKey
  for _, e in ipairs(snap2.ents) do
    if e.id == 301 then npcKey = e.k end
    if e.id == bubbleId and e.c == "fx" then fxEnt = e end
  end
  ok(fxEnt ~= nil, "ChatBubbleId promoted to fx entity")
  eq(fxEnt.att, npcKey, "ChatBubbleId carries NPC host key")
  eq(fxEnt.oz, 180, "ChatBubbleId carries OffsetZ")
  eq(fxEnt.mkr, "speechBubble_00_M_JNT", "ChatBubbleId carries AttachToMarkerName")

  -- Guest side: Puppet.fxState attaches bubble to NPC puppet and Puppet.place respects attachment.
  local view, gg, glog = makeGuestEnv(1, "1:1", {
    [npcKey] = { k = npcKey, c = "unit", id = 4401 },
    [pres[2].e] = { k = pres[2].e, c = "unit", id = 4201 },
  })
  local bubblePuppet = { k = fxEnt.k, c = "fx", id = 4501, animCalls = 0, clips = {} }
  Puppet.fxState(view.puppets, gg, bubblePuppet, fxEnt)
  eq(bubblePuppet.attachedTo, 4401, "bubble attached to NPC puppet")
  local beforeLog = #glog
  Puppet.place(view.puppets, gg, bubblePuppet, 999, 999, 0)
  eq(#glog, beforeLog, "attached fx anchor skips Teleport override")

  -- Guest side: dispatch all 4 Module 1 events.
  for _, ev in ipairs(pres) do PresMirror.onEvent(view.presMirror, view, gg, ev, {}) end
  eq(view.presMirror.counts.overhead, 1)
  eq(view.presMirror.counts.combatText, 1)
  eq(view.presMirror.counts.emote, 1)
  eq(view.presMirror.counts.toast, 1)
  eq(view.presMirror.counts.errors, 0)
end)

-------------------------------------------------------- 3. Module 2: Entity FX --

test("3. Module 2 captures all 13 entity_fx for world entities, excludes UI widgets, and protects native map objects", function()
  local game, g = makeAuthorityWorld()
  WorldView.drain(game)

  -- Valid enemy entity (201) + global SwapAnimation + bogus UI screen id (99999)
  g.Flash({ Id = 201, Speed = 1.2, MinFraction = 0, MaxFraction = 0.8, Color = { 1, 1, 1, 1 }, Duration = 0.5, ExpireAfterCycle = true })
  g.Flash({ Id = 99999, Speed = 1.0, Color = { 1, 1, 1, 1 } }) -- pure UI widget -> MUST be ignored!
  g.StopFlashing({ Id = 201 })
  g.Shake({ Id = 201, Speed = 400, Distance = 6, Duration = 0.2, Angle = 45 })
  g.AdjustZLocation({ Id = 201, Distance = 400, Duration = 0.3 })
  g.SetHSV({ Id = 201, HSV = { 10, 0.5, 1.0 }, ValueChangeType = "Absolute" })
  g.SetRGB({ Id = 201, Color = { 255, 0, 0, 255 }, Duration = 0.25 })
  g.SetScaleX({ Id = 102, Fraction = 2.0, Duration = 0.1 }) -- peer hero
  g.SetScaleY({ Id = 201, Fraction = 1.5, Duration = 0.1 })
  g.FlipHorizontal({ Id = 201 })
  g.AddOutline({ Id = 201, R = 230, G = 23, B = 0, Opacity = 0.8, Thickness = 3, Threshold = 0.6 })
  g.RemoveOutline({ Id = 201 })
  g.SetAnimationFrameTarget({ DestinationId = 201, Name = "EnemyBar", Fraction = 0.5, Instant = true })
  g.SwapAnimation({ Name = "FireFootstepL-Spawner", DestinationName = "HeroFootstepL", Reverse = true })

  local msgs = WorldView.drain(game)
  local efxs = {}
  for _, m in ipairs(msgs) do
    for _, ev in ipairs(m.list) do
      if ev.k == "pres" and ev.op == "entity_fx" then efxs[#efxs + 1] = ev end
    end
  end
  eq(#efxs, 13, "all 13 entity_fx captured, UI widget excluded")

  local enemyKey = WorldView.entityKey(game, g, 201)
  local peerKey = WorldView.entityKey(game, g, 102)
  local view, gg, glog = makeGuestEnv(1, "1:1", {
    [enemyKey] = { k = enemyKey, c = "unit", id = 4201 },
    [peerKey] = { k = peerKey, c = "hero", id = 4102 },
    ["1:99"] = { k = "1:99", c = "obj", id = 5500, native = true },
  })
  for _, ev in ipairs(efxs) do PresMirror.onEvent(view.presMirror, view, gg, ev, {}) end
  eq(view.presMirror.counts.entityFx, 13, "guest dispatched all 13 entity_fx")
  eq(view.presMirror.counts.errors, 0)

  -- Verify peer hero SetScaleX applied Puppet.HERO_SCALE (2.0 * 0.7 = 1.4).
  local sawScaled = false
  for _, entry in ipairs(glog) do
    if entry.name == "SetScaleX" and entry.args[1].Id == 4102 then
      ok(math.abs(entry.args[1].Fraction - 2.0 * Puppet.HERO_SCALE) < 1e-6, "hero puppet scale factor preserved")
      sawScaled = true
    end
  end
  ok(sawScaled, "SetScaleX ran on peer hero puppet")

  -- Native map objects must be skipped (zero nativeFx conflict).
  PresMirror.onEvent(view.presMirror, view, gg, { k = "pres", op = "entity_fx", fn = "Flash", e = "1:99", spd = 1 }, {})
  eq(view.presMirror.counts.entityFx, 13, "native map object not touched by entity_fx")
  eq(view.presMirror.counts.skipped, 1)
end)

-------------------------------------- 4. Module 3: Screen FX, Synergy & Cleanup --

test("4. Module 3 handles screen_fx, dedup/throttling, D095/D098 suppression, and room-change cleanup", function()
  local game, g = makeAuthorityWorld()
  WorldView.drain(game)

  g.ShakeScreen({ Speed = 800, Distance = 8, Duration = 0.5, FalloffSpeed = 1200 })
  g.ShakeScreen({ Speed = 800, Distance = 8, Duration = 0.5, FalloffSpeed = 1200 }) -- same-tick duplicate -> deduped
  g.AdjustColorGrading({ Name = "Team03", Duration = 0.5 })
  g.AdjustFullscreenBloom({ Name = "GoldBloom", Duration = 0.5 })
  g.AdjustRadialBlurStrength({ Fraction = 1.5, Duration = 0.5 })
  g.AdjustRadialBlurDistance({ Fraction = 1.2, Duration = 0.5 })
  g.FadeOut({ Color = { 0, 0, 0, 255 }, Duration = 0.2 })

  local msgs = WorldView.drain(game)
  local sfxs = {}
  for _, m in ipairs(msgs) do
    for _, ev in ipairs(m.list) do
      if ev.k == "pres" and ev.op == "screen_fx" then sfxs[#sfxs + 1] = ev end
    end
  end
  eq(#sfxs, 6, "6 distinct screen_fx (duplicate ShakeScreen deduped)")
  ok(game.presMirror.counts.dedup >= 1, "dedup counter incremented")

  local view, gg, glog = makeGuestEnv(1, "1:1", {})
  -- Suppressed during D095 cutscene or D098 room intro.
  PresMirror.onEvent(view.presMirror, view, gg, sfxs[1], { cutsceneActive = true })
  PresMirror.onEvent(view.presMirror, view, gg, sfxs[1], { roomIntroActive = true })
  eq(view.presMirror.counts.screenFx, 0)
  eq(view.presMirror.counts.skipped, 2)

  -- Normal playback marks dirty state; room change cleans every dirty channel.
  for _, ev in ipairs(sfxs) do PresMirror.onEvent(view.presMirror, view, gg, ev, {}) end
  eq(view.presMirror.counts.screenFx, 6)
  eq(view.presMirror.screenDirty.color, true)
  eq(view.presMirror.screenDirty.bloom, true)
  eq(view.presMirror.screenDirty.radialStrength, true)
  eq(view.presMirror.screenDirty.radialDist, true)
  eq(view.presMirror.screenDirty.fade, true)

  local beforeCleanup = #glog
  view.presMirror.inst = 1
  PresMirror.onRoomChange(view.presMirror, gg, 2)
  local cleaned = {}
  for i = beforeCleanup + 1, #glog do cleaned[glog[i].name] = glog[i].args[1] end
  eq(cleaned.AdjustColorGrading.Name, "Off")
  eq(cleaned.AdjustFullscreenBloom.Name, "Off")
  eq(cleaned.AdjustRadialBlurStrength.Fraction, 0)
  eq(cleaned.AdjustRadialBlurDistance.Fraction, 0)
  ok(cleaned.FadeIn ~= nil, "FadeIn restored on room change")
  eq(view.presMirror.screenDirty.color, false)
  eq(view.presMirror.screenDirty.fade, false)
end)

------------------------------------------------- 5. Module 4: Dynamic BGM & SFX --

test("5. Module 4 syncs dynamic BGM via snap2.room.bgm, releases in Hub, and deduplicates/budgets SFX", function()
  local game, g, actors = makeAuthorityWorld()
  WorldView.drain(game)

  g.MusicPlayer("/Music/MusicHecate_MC")
  g.StartBossRoomMusic()
  local snap = WorldView.snapshot(game, g, actors, 2, 2, { 0, 0 })
  ok(snap.room.bgm ~= nil, "snap2 carries room.bgm")
  eq(snap.room.bgm.track, "/Music/MusicHecate_MC")
  eq(snap.room.bgm.sec, 2)
  eq(snap.room.bgm.boss, true)

  -- MusicPlayer's internal PlaySound("/Music/...") must NOT leak into ev2 sound events!
  local musicDrain = WorldView.drain(game)
  for _, m in ipairs(musicDrain) do
    for _, ev in ipairs(m.list) do
      if ev.k == "pres" and ev.op == "sound" then error("music PlaySound leaked into ev2") end
    end
  end

  -- Guest BGM takeover -> pause -> resume -> hub release -> end.
  local view1, gg1, glog1 = makeGuestEnv(1, WorldView.entityKey(game, g, 101), {
    [WorldView.entityKey(game, g, 102)] = { k = WorldView.entityKey(game, g, 102), c = "hero", id = 4102 },
  })
  PresMirror.updateBgm(view1.presMirror, gg1, snap.room, {})
  eq(gg1.AudioState.MusicName, "/Music/MusicHecate_MC")
  eq(view1.presMirror.counts.bgm, 1)
  -- Unchanged room.bgm is a no-op.
  PresMirror.updateBgm(view1.presMirror, gg1, snap.room, {})
  eq(view1.presMirror.counts.bgm, 1)

  -- Hub local mode releases BGM without stopping Crossroads local music.
  local beforeHub = #glog1
  PresMirror.cleanup(view1.presMirror, gg1, "hub_local")
  eq(view1.presMirror.bgm.takingOver, false)
  for i = beforeHub + 1, #glog1 do
    ok(glog1[i].name ~= "EndMusic", "hub_local must not kill Crossroads music")
  end

  -- SFX forwarding: own weapon SFX skipped on Seat 1, played on Seat 2; StopSound mapped by handle.
  local sid1 = g.PlaySound({ Name = "/SFX/Player Sounds/MelStaffSwipe", Id = 101 })
  local sid2 = g.PlaySound({ Name = "/SFX/GoldPickup", Id = 101 })
  g.StopSound({ Id = sid2, Duration = 0.1 })
  -- Flood 20 distinct sounds in same tick -> capped at budget 12 total!
  for i = 1, 20 do g.PlaySound({ Name = "/SFX/FloodCue_" .. i }) end
  local sndMsgs = WorldView.drain(game)
  local snds = {}
  for _, m in ipairs(sndMsgs) do
    for _, ev in ipairs(m.list) do
      if ev.k == "pres" and ev.op == "sound" then snds[#snds + 1] = ev end
    end
  end
  eq(#snds, 12, "per-tick sound budget enforced (12)")
  ok(game.presMirror.counts.throttled >= 11, "throttled counter incremented")
  eq(snds[1].own, true)
  eq(snds[1].s, 1)
  eq(snds[2].own, nil)
  eq(snds[3].fn, "stop")
  eq(snds[3].sid, sid2)

  -- Seat 1 skips own weapon SFX (snds[1]), plays global gold pickup (snds[2]) + stops it (snds[3]).
  PresMirror.onEvent(view1.presMirror, view1, gg1, snds[1], {})
  eq(view1.presMirror.counts.sound, 0, "Seat 1 skips own weapon SFX")
  PresMirror.onEvent(view1.presMirror, view1, gg1, snds[2], {})
  PresMirror.onEvent(view1.presMirror, view1, gg1, snds[3], {})
  eq(view1.presMirror.counts.sound, 2, "Seat 1 plays + stops non-weapon SFX")

  -- Seat 2 DOES play Seat 1's weapon SFX!
  local view2, gg2 = makeGuestEnv(2, WorldView.entityKey(game, g, 102), {
    [WorldView.entityKey(game, g, 101)] = { k = WorldView.entityKey(game, g, 101), c = "hero", id = 4101 },
  })
  PresMirror.onEvent(view2.presMirror, view2, gg2, snds[1], {})
  eq(view2.presMirror.counts.sound, 1, "Seat 2 hears Seat 1's weapon SFX")
end)

--------------------------------------------------- 6. Module 5: Sidebar Trait UI --

test("6. Module 5 delivers TraitUIActivateTrait and UpdateTraitNumber strictly to owning seat", function()
  local game, g, _, _, _, hero2 = makeAuthorityWorld()
  WorldView.drain(game)

  -- Seat 1 context
  g.TraitUIActivateTrait({ Name = "ZeusWeaponBoon" }, { Duration = 4.0, FlashOnActive = true })
  -- Switch context to Seat 2
  local savedHero = g.CurrentRun.Hero
  g.CurrentRun.Hero = hero2
  g.UpdateTraitNumber({ Name = "ZeusWeaponBoon", RemainingUses = 7, StackNum = 4, Rarity = "Epic" })
  g.CurrentRun.Hero = savedHero

  local msgs = WorldView.drain(game)
  local tuis = {}
  for _, m in ipairs(msgs) do
    for _, ev in ipairs(m.list) do
      if ev.k == "pres" and ev.op == "trait_ui" then tuis[#tuis + 1] = ev end
    end
  end
  eq(#tuis, 2)
  eq(tuis[1].fn, "activate")
  eq(tuis[1].s, 1)
  eq(tuis[2].fn, "number")
  eq(tuis[2].s, 2)
  eq(tuis[2].rem, 7)
  eq(tuis[2].stack, 4)

  local view1, gg1 = makeGuestEnv(1, "1:1", {})
  local view2, gg2, _, traits2 = makeGuestEnv(2, "1:2", {})
  for _, ev in ipairs(tuis) do
    PresMirror.onEvent(view1.presMirror, view1, gg1, ev, {})
    PresMirror.onEvent(view2.presMirror, view2, gg2, ev, {})
  end
  eq(view1.presMirror.counts.traitUi, 1, "Seat 1 only ran its own activate")
  eq(view2.presMirror.counts.traitUi, 1, "Seat 2 only ran its own number update")
  eq(traits2[1].RemainingUses, 7, "Seat 2 local trait RemainingUses updated")
  eq(traits2[1].StackNum, 4, "Seat 2 local trait StackNum updated")
  eq(traits2[1].Rarity, "Epic", "Seat 2 local trait Rarity updated")
end)

------------------------------------ 7. Module 6: Hub Spawn & RoomEntrance Align --

test("7. Module 6 ignores SpawnPoints completely via NavScatter and aligns seats within 220px (with or without HeroEndPoint)", function()
  local game, g, _, _, locations = makeAuthorityWorld()

  -- Simulate Hub_Main: both far (888) and nearby (889) map SpawnPoints exist; GuestSpawnPoint must NEVER query SpawnPoints!
  locations[888] = { X = 900, Y = 700 }
  locations[889] = { X = 260, Y = 140 }
  local spawnedMarkers = {}
  g.GetClosest = function(args)
    if args and args.DestinationName == "SpawnPoints" then error("SpawnPoints must never be queried") end
    return args and args.DestinationIds and args.DestinationIds[1]
  end
  g.GetIds = function(args)
    if args and args.Name == "SpawnPoints" then error("SpawnPoints must never be queried") end
    return {}
  end
  local nextMarker = 6000
  g.SpawnObstacle = function(args)
    nextMarker = nextMarker + 1
    locations[nextMarker] = { X = args.LocationX, Y = args.LocationY }
    spawnedMarkers[nextMarker] = args.Name
    return nextMarker
  end
  g.Destroy = function(args) locations[args.Id] = nil; spawnedMarkers[args.Id] = nil end
  g.GetName = function(args) return spawnedMarkers[args.Id] or "Thing" end

  local joining = { room = g.CurrentRun.CurrentRoom, load = 1 }
  local pt = game:GuestSpawnPoint(101, joining)
  ok(pt ~= nil and pt ~= 888 and pt ~= 889 and spawnedMarkers[pt] == "InvisibleTarget",
    "GuestSpawnPoint ignores all SpawnPoints and spawns NavScatter marker")
  local px, py = locations[pt].X, locations[pt].Y
  local dist = math.sqrt((px - 100)^2 + (py - 100)^2)
  ok(dist <= SeatBind.MAX_SPAWN_POINT_DIST and dist >= 80, "NavScatter spawn placed beside seat 1: dist=" .. tostring(dist))

  -- H_Intro RoomEntrancePortal: StartRoomPresentation teleports Seat 1 to HeroEndPoint (1200, 800),
  -- Seat 2 stayed at HeroStartPoint (180, 100) -> AlignSeatsToRoomEntrance brings Seat 2 beside Seat 1 within 220px!
  locations[101] = { X = 1200, Y = 800 }
  locations[102] = { X = 180, Y = 100 }
  local moved = game:AlignSeatsToRoomEntrance(g.CurrentRun.CurrentRoom)
  eq(moved, 1, "far Seat 2 moved to HeroEndPoint")
  local dAfter = math.sqrt((locations[102].X - 1200)^2 + (locations[102].Y - 800)^2)
  ok(dAfter <= SeatBind.ENTRANCE_ALIGN_MAX_DIST and dAfter >= 70, "Seat 2 aligned tightly beside Seat 1: dist=" .. tostring(dAfter))

  -- Without room.HeroEndPoint: still anchors on stockHero (101) and pulls Seat 2 (> 220px away at 260px) back within <= 220px!
  local savedEndPoint = g.CurrentRun.CurrentRoom.HeroEndPoint
  g.CurrentRun.CurrentRoom.HeroEndPoint = nil
  locations[102] = { X = 1460, Y = 800 } -- 260px > 220px entrance align threshold
  local movedNoEnd = game:AlignSeatsToRoomEntrance(g.CurrentRun.CurrentRoom)
  eq(movedNoEnd, 1, "without HeroEndPoint, Seat 2 (>220px) still pulled to doorway anchor")
  local dNoEnd = math.sqrt((locations[102].X - 1200)^2 + (locations[102].Y - 800)^2)
  ok(dNoEnd <= SeatBind.ENTRANCE_ALIGN_MAX_DIST and dNoEnd >= 70, "Seat 2 within 220px without HeroEndPoint: dist=" .. tostring(dNoEnd))
  g.CurrentRun.CurrentRoom.HeroEndPoint = savedEndPoint
end)

------------------------------------------ 8. Hot-Reload & Diagnostics Contract --

test("8. View.migrate fills presMirror cleanly and diagnostic lines match contract", function()
  eq(View.STATE_SCHEMA, 1, "View.STATE_SCHEMA unchanged")
  local legacy = View.new()
  legacy.presMirror = nil
  local added = View.migrate(legacy)
  ok(added >= 1 and type(legacy.presMirror) == "table", "View.migrate restores presMirror")
  local lines = {}
  PresMirror.lines(legacy.presMirror, lines)
  eq(#lines, 1)
  ok(lines[1]:match("^presMirror overhead=%d+ combatText=%d+ emote=%d+ toast=%d+ entityFx=%d+ screenFx=%d+ sound=%d+ bgm=%d+ traitUi=%d+ errors=%d+") ~= nil,
    "presMirror diagnostic line format: " .. tostring(lines[1]))
  ok(lines[1]:match("camFx=%d+ camClamp=%d+ mapObj=%d+$") ~= nil, "includes D122 camFx/camClamp/mapObj counters")
end)

------------------------------------------ 9. D122 General Primitives (cam_fx, cam_clamp, map_obj, FullScreenFade) --

test("9. D122 general primitives: PanCamera/FocusCamera/LockCamera, SetCameraClamp, static map_obj (D040 protected), and FullScreenFadeOut/In", function()
  local Hooks = import("hack/hooks.lua")
  local game, g = makeAuthorityWorld()
  WorldView.drain(game)
  g.PanCamera = function() end
  g.FocusCamera = function() end
  g.LockCamera = function() end
  g.SetCameraClamp = function() end
  g.ClearCameraClamp = function() end
  g.SetAlpha = function() end
  g.SetAnimation = function() end
  g.CreateAnimation = function() end
  g.StopAnimation = function() end
  g.Destroy = function() end
  g.FullScreenFadeOutAnimation = function()
    -- Internal AdjustColorGrading inside FullScreenFadeOutAnimation must NOT double-emit!
    g.AdjustColorGrading({ Name = "Rain", Duration = 1.0 })
  end
  g.FullScreenFadeInAnimation = function()
    g.AdjustColorGrading({ Name = "Off", Duration = 1.0 })
  end
  g.ScreenAnchors = { Transition = 90001 }

  local reg = Hooks.new()
  Hooks.sync(reg, g, "presMirror", game:PresMirrorHooks())

  -- 1) Authority frame-all LockCamera (_inFrame = true) must NOT be echoed; retail PanCamera/FocusCamera/LockCamera MUST be echoed.
  game.authorityCamera = { _inFrame = true }
  g.LockCamera({ Id = 101, Duration = 0.4 })
  game.authorityCamera._inFrame = false
  g.PanCamera({ Id = 800300, Duration = 5.0, FromCurrentLocation = true })
  g.FocusCamera({ Fraction = 0.9, Duration = 3.0 })
  g.LockCamera({ Id = 101, Duration = 0.5, Retarget = true })

  -- 2) SetCameraClamp + ClearCameraClamp.
  g.SetCameraClamp({ Ids = { 555717, 422050, 422049 }, SoftClamp = 0.75 })
  g.ClearCameraClamp()

  -- 3) Static map objects (< 1,000,000, non-entity, non-ScreenAnchor) vs protected dynamic entities / runtime UI.
  g.SetAlpha({ Ids = { 746879, 800279, 101, 90001, 1000042 }, Fraction = 1.0, Duration = 0.25 })
  g.SetAnimation({ DestinationId = 390021, Name = "HouseMirror02" })
  g.CreateAnimation({ DestinationId = 390021, Name = "ZagMirrorPortalLoop", OffsetZ = 0 })
  g.StopAnimation({ DestinationId = 390021, Name = "ZagMirrorPortalLoop" })
  g.Destroy({ Ids = { 800606, 800607 } })

  -- 4) FullScreenFadeOutAnimation & FullScreenFadeInAnimation (no double AdjustColorGrading).
  g.FullScreenFadeOutAnimation("RoomTransitionIn_Right", "Rain", 1.0)
  g.FullScreenFadeInAnimation("RoomTransitionOut_Down", "Off", 0.5)

  local msgs = WorldView.drain(game)
  local byOp = {}
  for _, m in ipairs(msgs) do
    for _, ev in ipairs(m.list) do
      if ev.k == "pres" then
        ok(Messages.validViewEvent(ev), "valid wire event op=" .. tostring(ev.op) .. " fn=" .. tostring(ev.fn))
        byOp[ev.op] = byOp[ev.op] or {}
        byOp[ev.op][#byOp[ev.op] + 1] = ev
      end
    end
  end

  eq(#(byOp.cam_fx or {}), 3, "only 3 retail cam_fx events (authority _inFrame LockCamera suppressed)")
  eq(byOp.cam_fx[1].fn, "PanCamera"); eq(byOp.cam_fx[1].tid, 800300)
  eq(byOp.cam_fx[2].fn, "FocusCamera"); eq(byOp.cam_fx[2].frac, 0.9)
  eq(byOp.cam_fx[3].fn, "LockCamera"); eq(byOp.cam_fx[3].hero, true)

  eq(#(byOp.cam_clamp or {}), 2, "SetCameraClamp + ClearCameraClamp captured")
  eq(#byOp.cam_clamp[1].ids, 3); eq(byOp.cam_clamp[1].soft, 0.75)

  eq(#(byOp.map_obj or {}), 5, "all 5 static map_obj ops captured")
  eq(#byOp.map_obj[1].ids, 2, "hero 101, ScreenAnchor 90001, and runtime ID 1000042 filtered out")
  eq(byOp.map_obj[1].ids[1], 746879); eq(byOp.map_obj[1].ids[2], 800279)

  eq(#(byOp.screen_fx or {}), 2, "only FullScreenFadeOut/In emitted (nested AdjustColorGrading suppressed)")
  eq(byOp.screen_fx[1].fn, "FullScreenFadeOutAnimation"); eq(byOp.screen_fx[1].name, "RoomTransitionIn_Right")
  eq(byOp.screen_fx[2].fn, "FullScreenFadeInAnimation"); eq(byOp.screen_fx[2].name, "RoomTransitionOut_Down")

  -- Replay on guest and verify camera hold, clamp persistence during cutscene, D040 protection, and fade cleanup!
  local view, gg, called = makeGuestEnv(1, "1:1", {})
  local rec = {}
  local function track(name)
    gg[name] = function(...) rec[#rec + 1] = { name = name, args = { ... } } end
  end
  for _, name in ipairs({ "PanCamera", "FocusCamera", "LockCamera", "SetCameraClamp", "ClearCameraClamp",
    "SetAlpha", "SetAnimation", "CreateAnimation", "StopAnimation", "Destroy",
    "FullScreenFadeOutAnimation", "FullScreenFadeInAnimation" }) do
    track(name)
  end
  gg.IdExists = function() return true end
  gg.ScreenAnchors = { Transition = 77777 }

  -- PanCamera sets camera hold; LockCamera releases it.
  PresMirror.onEvent(view.presMirror, view, gg, byOp.cam_fx[1], { now = 10.0 })
  ok(PresMirror.camera(view.presMirror, 12.0) ~= nil, "PanCamera holds guest camera during pan")
  PresMirror.onEvent(view.presMirror, view, gg, byOp.cam_fx[3], { now = 12.5 })
  eq(PresMirror.camera(view.presMirror, 12.5), nil, "LockCamera releases guest camera hold")

  -- SetCameraClamp applies even while cutsceneActive == true!
  PresMirror.onEvent(view.presMirror, view, gg, byOp.cam_clamp[1], { cutsceneActive = true, now = 13.0 })
  eq(view.presMirror.counts.camClamp, 1, "cam_clamp applied regardless of cutsceneActive")

  -- map_obj executes on static map IDs, and NEVER touches ownHero or ScreenAnchor (77777)!
  local ownId = view.puppets.ownHero
  PresMirror.onEvent(view.presMirror, view, gg, { k = "pres", op = "map_obj", fn = "Destroy", ids = { ownId, 77777, 800606 } }, {})
  local lastRec = rec[#rec]
  eq(lastRec.name, "Destroy")
  eq(#lastRec.args[1].Ids, 1, "ownHero and ScreenAnchor protected on guest D040")
  eq(lastRec.args[1].Ids[1], 800606)

  -- FullScreenFadeOutAnimation marks transition dirty -> room change cleans up ScreenAnchors.Transition!
  PresMirror.onEvent(view.presMirror, view, gg, byOp.screen_fx[1], { now = 14.0 })
  eq(view.presMirror.screenDirty.transition, true)
  PresMirror.cleanup(view.presMirror, gg, "room_change")
  eq(view.presMirror.screenDirty.transition, false)
  eq(gg.ScreenAnchors.Transition, nil, "Transition destroyed on room_change cleanup")
end)

if failed > 0 then
  print(("%d passed, %d failed"):format(passed, failed))
  os.exit(1)
end
print(("all %d pres_mirror tests passed"):format(passed))
