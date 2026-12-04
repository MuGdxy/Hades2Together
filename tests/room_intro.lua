-- D098 room entrance presentation & biome/info banner synchronization:
--   1. Protocol & codec validation for snap2.room.intro, snap2.room.bnr, and
--      ev2 k="banner" (valid payloads & strict rejection of malformed fields).
--   2. Authority hooks (StartRoomPresentation, DisplayBiomeLocationBanner,
--      DisplayInfoBanner): Hooks priority & single dispatcher layer, entrance
--      resolution across all major RoomEntrance* families, no biome->info
--      double capture, ActiveBountyOverrides & DreamRun resolution without
--      caller mutation, authorityPresentation == false parity.
--   3. Guest RoomIntro replay: native banner forwarding & id deduplication
--      across ev2 + snap2.room.bnr, all major RoomEntrance* families
--      (Materialize, Drop, BiomeG, Portal, Boss, BountyStart, Ships, Standard),
--      per-inst deduplication across reconnect/hot-reload, D095 CutscenePlay
--      synergy, mid-flight cancellation / room-change / free-movement recovery
--      (alpha=1, Z=0, FadeIn, zoom, camera release, temp obstacle destroy),
--      D040 zero-violation verification with Gate, View.migrate() & readback.
--   texlua tests/room_intro.lua

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]room_intro%.lua$") or "."

local logs = {}
local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
  config = { diagnostics = true, authorityPresentation = false },
  rom = {
    log = {
      info = function(t) logs[#logs + 1] = tostring(t) end,
      warning = function(t) logs[#logs + 1] = "W " .. tostring(t) end,
    },
    data = {},
  },
}, { __index = _G })
env._G = env

local modules = {}
function env.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
  end
  return modules[path]
end

local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Hooks = env.import("hack/hooks.lua")
local Game = env.import("hack/game.lua")
local Util = env.import("hack/game_util.lua")
local WorldView = env.import("hack/world_view.lua")
local View = env.import("client/view.lua")
local RoomIntro = env.import("client/room_intro.lua")
local CutscenePlay = env.import("client/cutscene_play.lua")
local CameraWindow = env.import("hack/camera.lua")
local Camera = env.import("gameplay/camera.lua")
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function okAssert(cond, label)
  if not cond then error(label or "assertion failed", 2) end
end

-- ----------------------------------------------------- 1. Protocol & Codec
test("protocol & codec: room.intro, room.bnr, and ev2 banner validation & strict rejection", function()
  local intro = {
    fn = "RoomEntranceMaterialize",
    zoomStart = 0.65,
    heroAngle = 315,
    camStart = 550001,
    camEnd = 550002,
    heroStart = 550003,
    dur = 1.5,
    panDur = 6.0,
    wipe = "RoomTransitionOut",
    sfx = "/SFX/Player Sounds/IrisDeathMagic2",
  }
  eq(Messages.validRoomIntro(intro), true, "valid materialize intro")

  local banner = {
    id = 1,
    kind = "biome",
    text = "Location_BiomeF",
    dreamText = "Location_BiomeF_Dream",
    skipDreamSubtitle = true,
    delay = 2.0,
    duration = 2.5,
    fadeColor = { 255, 0, 0, 255 },
    textColor = { 255, 255, 255, 255 },
    fontScale = 1.0,
    anim = "InfoBannerErebusIn",
    animOut = "InfoBannerErebusOut",
    iconAnim = "Blank",
    iconAnimOut = "Blank",
    offsetY = 20,
    revealSfx = "/Leftovers/Menu Sounds/TextReveal2",
  }
  eq(Messages.validBanner(banner), true, "valid biome banner")

  local snap = Messages.snap2(10, 1.5, {
    name = "F_Opening01", inst = 42, exits = false, combat = false,
    intro = intro, bnr = banner,
  }, { 0, 0 }, {}, { false, false }, { "Host", "Guest" })
  eq(Messages.validSnap2(snap), true, "snap2 with intro + bnr")
  local decoded = Codec.decode(Codec.encode(snap))
  eq(Messages.validSnap2(decoded), true, "decoded snap2 valid")
  eq(decoded.room.intro.fn, "RoomEntranceMaterialize", "round-trip intro.fn")
  eq(decoded.room.intro.camEnd, 550002, "round-trip intro.camEnd")
  eq(decoded.room.bnr.text, "Location_BiomeF", "round-trip bnr.text")

  -- D104a: redundant ev2 k="banner" channel retired; banners travel solely via snap2 room.bnr.
  local ev = { k = "banner" }
  for k, v in pairs(banner) do ev[k] = v end
  eq(Messages.validEv2(Messages.ev2(11, { ev })), false, "retired ev2 banner rejected")

  -- Strict rejections
  eq(Messages.validRoomIntro({ fn = "Bad Name With Spaces" }), false, "reject bad intro fn")
  eq(Messages.validRoomIntro({ fn = "RoomEntranceStandard", unknownKey = 1 }), false, "reject unknown intro key")
  eq(Messages.validRoomIntro({ fn = "RoomEntranceStandard", zoomStart = 0 }), false, "reject zero zoomStart")
  eq(Messages.validRoomIntro({ fn = "RoomEntranceStandard", zoomStart = 9 }), false, "reject huge zoomStart")
  eq(Messages.validRoomIntro({ fn = "RoomEntranceStandard", sfx = "no_leading_slash" }), false, "reject bad sfx cue")
  eq(Messages.validBanner({ id = 1, kind = "biome" }), false, "reject empty banner (no text/dream/subtitle)")
  eq(Messages.validBanner({ id = 1, kind = "other", text = "Location_BiomeF" }), false, "reject unknown banner kind")
  eq(Messages.validBanner({ id = 1, kind = "info", text = "Bounty01", extra = true }), false, "reject unknown banner key")
  eq(Messages.validBanner({ id = 1, kind = "info", text = "Bounty01", fadeColor = { 1, 2, 3 } }), false, "reject 3-elem color")
  eq(Messages.validBanner({ id = 1, kind = "info", text = string.rep("A", 80) }), false, "reject long resource text")
  eq(Messages.validBanner({ id = 1, kind = "info", text = "Bounty01", delay = -1 }), false, "reject negative delay")
  eq(Messages.validBanner({ id = 1, kind = "info", text = "Bounty01", duration = 99 }), false, "reject excessive duration")
end)

-- ----------------------------------------------------- 2. Authority hooks
local function makeAuthorityFixture()
  local calls = {}
  local room = {
    Name = "F_Opening01",
    CameraStartPoint = 410001,
    CameraEndPoint = 410002,
    HeroStartPoint = 410003,
    HeroEndPoint = 410004,
    Encounter = { Name = "OpeningEmpty", Completed = false },
  }
  local run = {
    CurrentRoom = room,
    Hero = { ObjectId = 1001, Health = 50, MaxHealth = 50, Mana = 100, MaxMana = 100 },
    RoomHistory = {},
  }
  local g = {
    _worldTime = 10.0,
    CurrentRun = run,
    SessionState = { MapLoads = 7 },
    SessionMapState = { DeferredObstacleInitializationFinished = true },
    MapState = {},
    RoomData = {
      BaseRoom = { IntroSequenceDuration = 0.8 },
      F_Opening01 = {
        EntranceFunctionName = "RoomEntranceMaterialize",
        EntranceFunctionArgs = { HeroGoalAngle = 315, ZoomStartFraction = 0.65 },
        ZoomFraction = 0.84,
      },
      F_Boss01 = {
        EntranceFunctionName = "RoomEntranceBoss",
        EntranceFunctionArgs = { BossIntroSound = "/SFX/HecateIntro", BossIntroShake = true, BossIntroShakeDuration = 0.9 },
        IntroSequenceDuration = 1.4,
        ZoomFraction = 0.75,
      },
      G_Intro = {
        EntranceFunctionName = "EnterBiomeGRoomPresentation",
        ZoomFraction = 0.8,
      },
      Chaos_01 = {
        EntranceFunctionName = "RoomEntrancePortal",
        EntranceFunctionArgs = { SkipLocationBanner = true },
      },
    },
    RoomEventData = {
      EntranceFunctionNamePriorities = { "RoomEntrancePortal" },
    },
    GetPreviousRoom = function(r) return r and r.RoomHistory and r.RoomHistory[#r.RoomHistory] or nil end,
    GetLocation = function() return { X = 500, Y = 400 } end,
    GetAngle = function() return 0 end,
    IdExists = function() return true end,
    StartRoomPresentation = function(curRun, curRoom)
      calls[#calls + 1] = { fn = "StartRoomPresentation", room = curRoom.Name }
    end,
    DisplayInfoBanner = function(src, args)
      calls[#calls + 1] = { fn = "DisplayInfoBanner", text = args and (args.TitleText or args.Text) }
    end,
    DisplayBiomeLocationBanner = function(src, args)
      calls[#calls + 1] = { fn = "DisplayBiomeLocationBanner", text = args and args.Text }
      -- Vanilla DisplayBiomeLocationBanner always calls DisplayInfoBanner internally.
      env.rom.game.DisplayInfoBanner(src, args)
    end,
  }
  for _, name in ipairs(WorldView.WRAPPED) do g[name] = g[name] or function() end end
  env.rom.game = g

  local session = Session.new("serve", 2)
  local game = Game.new(session)
  game:OnMap("F_Opening01")
  game:InstallHooks()
  return game, g, calls, run, room
end

test("authority: StartRoomPresentation & banner hooks capture cleanly with priority order and no biome->info double capture", function()
  local game, g, calls, run, room = makeAuthorityFixture()
  local reg = game:Hooks()
  -- Verify hook priority order and single dispatcher depth.
  eq(Hooks.depth(reg, g, "StartRoomPresentation"), 1, "StartRoomPresentation depth 1")
  eq(Hooks.depth(reg, g, "DisplayBiomeLocationBanner"), 1, "DisplayBiomeLocationBanner depth 1")
  eq(Hooks.depth(reg, g, "DisplayInfoBanner"), 1, "DisplayInfoBanner depth 1")
  local startChain = Hooks.chain(reg, "StartRoomPresentation")
  eq(startChain[1], "roomSync", "roomSync priority 30 first")
  eq(startChain[2], "roomIntro", "roomIntro priority 45 second")

  -- 1) StartRoomPresentation on F_Opening01 -> RoomEntranceMaterialize
  g.StartRoomPresentation(run, room)
  local actors = {
    room = { id = 1, name = "F_Opening01", exitsUnlocked = false, encounter = { completed = false } },
    heroes = { { id = 1001, playerId = 1, kind = "Hero", x = 500, y = 400, facing = 315, hp = 50, maxHp = 50, alive = true } },
    enemies = {}, npcs = {},
  }
  -- Resolve actual tracked room inst
  local load = game:LoadedRoom(room)
  local inst = Util.roomInstance(game, load)
  okAssert(type(inst) == "number" and inst > 0, "tracked room inst")
  actors.room.id = inst

  local snap = game:ViewSnapshot(actors, 1, { 0, 0 })
  eq(Messages.validSnap2(snap), true, "authority snap2 valid")
  eq(snap.room.intro.fn, "RoomEntranceMaterialize", "captured RoomEntranceMaterialize")
  eq(snap.room.intro.heroAngle, 315, "captured heroAngle")
  eq(snap.room.intro.zoomStart, 0.65, "captured zoomStart")
  eq(snap.room.intro.camStart, 410001, "captured camStart")
  eq(snap.room.intro.camEnd, 410002, "captured camEnd")

  -- 2) DisplayBiomeLocationBanner calls DisplayInfoBanner internally -> must emit ONLY ONE ev2 (kind="biome")
  local origArgs = {
    Text = "Location_BiomeF",
    DreamText = "Location_BiomeF_Dream",
    AnimationName = "InfoBannerErebusIn",
    AnimationOutName = "InfoBannerErebusOut",
    Delay = 2.0,
  }
  local bnrDuringCall
  local origInfo = Hooks.original(reg, g, "DisplayInfoBanner")
  -- Observe snap2.room.bnr while DisplayBiomeLocationBanner is active
  local origBiome = g.DisplayBiomeLocationBanner
  Hooks.set(reg, g, "DisplayInfoBanner", "test.probe", function(nextFn, src, a)
    bnrDuringCall = game:RoomBannerView(inst)
    return nextFn(src, a)
  end, 90)
  origBiome(nil, origArgs)
  Hooks.remove(reg, g, "DisplayInfoBanner", "test.probe")

  okAssert(bnrDuringCall ~= nil, "snap2 room.bnr active while banner runs")
  eq(bnrDuringCall.kind, "biome", "active banner kind is biome")
  eq(bnrDuringCall.text, "Location_BiomeF", "active banner text")
  eq(bnrDuringCall.anim, "InfoBannerErebusIn", "active banner anim")
  eq(game:RoomBannerView(inst), nil, "snap2 room.bnr cleared after banner returns")
  eq(game.roomIntro.counts.banners, 1, "exactly one banner captured (no biome->info duplicate)")
  eq(#game:ViewEvents(), 0, "no redundant ev2 banner emitted")
  eq(origArgs.Text, "Location_BiomeF", "caller args untouched")

  -- 3) DisplayInfoBanner with ActiveBountyOverrides resolves CurrentRun.ActiveBounty without mutating caller table
  run.ActiveBounty = "BountyPackage_01"
  local bountyArgs = {
    ActiveBountyOverrides = {
      Delay = 0.45,
      Duration = 1.85,
      AnimationName = "LocationBackingIrisChaosIn",
      AnimationOutName = "LocationBackingIrisChaosOut",
    },
  }
  local bountyBnr
  Hooks.set(reg, g, "DisplayInfoBanner", "test.probe", function(nextFn, src, a)
    bountyBnr = game:RoomBannerView(inst)
    return nextFn(src, a)
  end, 90)
  g.DisplayInfoBanner(nil, bountyArgs)
  Hooks.remove(reg, g, "DisplayInfoBanner", "test.probe")
  eq(bountyArgs.Text, nil, "bounty caller args not mutated")
  okAssert(bountyBnr ~= nil, "bounty banner exposed via snap2 room.bnr")
  eq(bountyBnr.kind, "info", "bounty banner kind=info")
  eq(bountyBnr.text, "BountyPackage_01", "bounty banner resolved text")
  eq(bountyBnr.anim, "LocationBackingIrisChaosIn", "bounty banner resolved anim")
  eq(game.roomIntro.counts.banners, 2, "bounty banner counted")

  -- 4) Suppressed when SessionMapState.ShowingInfoBanner == true
  g.SessionMapState.ShowingInfoBanner = true
  local blockedBnr
  Hooks.set(reg, g, "DisplayInfoBanner", "test.probe", function(nextFn, src, a)
    blockedBnr = game:RoomBannerView(inst)
    return nextFn(src, a)
  end, 90)
  g.DisplayInfoBanner(nil, { Text = "IgnoredBanner" })
  Hooks.remove(reg, g, "DisplayInfoBanner", "test.probe")
  eq(blockedBnr, nil, "no room.bnr when authority ShowingInfoBanner is true")
  eq(game.roomIntro.counts.banners, 2, "suppressed banner not counted")
  g.SessionMapState.ShowingInfoBanner = false

  -- 5) DreamRun biome banner resolves dream text & animations
  run.IsDreamRun = true
  local dreamBnr
  Hooks.set(reg, g, "DisplayInfoBanner", "test.probe", function(nextFn, src, a)
    dreamBnr = game:RoomBannerView(inst)
    return nextFn(src, a)
  end, 90)
  g.DisplayBiomeLocationBanner(nil, { Text = "Location_BiomeG", DreamText = "Location_BiomeG_Dream", Delay = 0.45 })
  Hooks.remove(reg, g, "DisplayInfoBanner", "test.probe")
  okAssert(dreamBnr ~= nil, "dream biome banner exposed via snap2 room.bnr")
  eq(dreamBnr.text, "Location_BiomeG_Dream", "dream text resolved")
  eq(dreamBnr.dream, true, "dream flag set")
  eq(dreamBnr.anim, "InfoBannerDreamIn", "dream anim resolved")
  eq(dreamBnr.subtitle, "Location_DreamBiomeOrder", "dream subtitle resolved")
  run.IsDreamRun = false

  -- 6) Boss & BiomeG & ForcedEntranceFunctionName resolution (real map transitions)
  local function switchRoom(name, forcedFn)
    g.SessionState.MapLoads = g.SessionState.MapLoads + 1
    g.SessionMapState = { DeferredObstacleInitializationFinished = true }
    room = {
      Name = name,
      CameraStartPoint = 410001,
      CameraEndPoint = 410002,
      HeroStartPoint = 410003,
      HeroEndPoint = 410004,
      ForcedEntranceFunctionName = forcedFn,
      Encounter = { Name = "OpeningEmpty", Completed = false },
    }
    run.CurrentRoom = room
    game:OnMap(name)
    g.StartRoomPresentation(run, room)
    return Util.roomInstance(game, game:LoadedRoom(room))
  end

  local bossInst = switchRoom("F_Boss01")
  local bossIntro = game:RoomIntroView(bossInst)
  eq(bossIntro.fn, "RoomEntranceBoss", "F_Boss01 -> RoomEntranceBoss")
  eq(bossIntro.bossSfx, "/SFX/HecateIntro", "boss intro sfx captured")
  eq(bossIntro.bossShake, true, "boss intro shake captured")

  local gInst = switchRoom("G_Intro")
  eq(game:RoomIntroView(gInst).fn, "EnterBiomeGRoomPresentation", "G_Intro -> EnterBiomeGRoomPresentation")

  local bountyInst = switchRoom("G_Intro", "RoomEntranceBountyStart")
  eq(game:RoomIntroView(bountyInst).fn, "RoomEntranceBountyStart", "ForcedEntranceFunctionName honored")

  -- Status line sanity
  local line = game:RoomIntroLine()
  okAssert(line:find("intros=4", 1, true) ~= nil, "status line intros count: " .. line)
  okAssert(line:find("banners=3", 1, true) ~= nil, "status line banners count: " .. line)
end)

-- ----------------------------------------------------- 3. Guest replay, D095 synergy, cancel & D040 gate
local function makeGuestFixture(opts)
  opts = opts or {}
  local log = {}
  local nextObjId = 90000
  local alive = { [7001] = true, [7002] = true, [550001] = true, [550002] = true, [550003] = true }
  local alphaOf = { [7001] = 1.0, [7002] = 1.0 }
  local zOf = { [7001] = 0 }
  local heroPos = { X = 1200, Y = 800 }
  local pendingWaits = {}
  local weaponFired = 0
  local voicePlayed = 0
  local lastZoom = 1.0
  local colorGrade = "Off"
  local bloom = "Off"
  local radialBlur = 0
  local faded = false
  local combatUiHidden = false
  local bannersShown = {}

  local g = {
    Color = { Black = { 0, 0, 0, 1 }, White = { 255, 255, 255, 255 } },
    CurrentRun = {
      Hero = { ObjectId = 7001, AttachedLightId = 7002 },
      CurrentRoom = { Name = "F_Opening01", ZoomFraction = 0.84 },
    },
    RoomData = {
      F_Opening01 = { ZoomFraction = 0.84 },
      F_Boss01 = { ZoomFraction = 0.75 },
      G_Intro = { ZoomFraction = 0.80 },
      H_Intro = { ZoomFraction = 0.80 },
      O_Combat01 = { ZoomFraction = 0.75 },
    },
    SessionMapState = {},
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    ScreenAnchors = {},
    ActiveEnemies = {},
    RequiredKillEnemies = {},
    LootObjects = {},
    ConsumableData = { HealDrop = {} },
    LootData = { ZeusUpgrade = {} },
    IdExists = function(a) return alive[a and a.Id] == true end,
    GetLocation = function(a)
      if a and a.Id == 7001 then return { X = heroPos.X, Y = heroPos.Y } end
      return { X = 1200, Y = 800 }
    end,
    GetIds = function() return {} end,
    GetIdsByType = function(a)
      if a and a.Names then return { 88001 } end
      return {}
    end,
    SpawnObstacle = function(a)
      nextObjId = nextObjId + 1
      alive[nextObjId] = true
      log[#log + 1] = { fn = "SpawnObstacle", id = nextObjId, name = a.Name, h2tView = a.H2TView }
      return nextObjId
    end,
    SpawnUnit = function(a)
      nextObjId = nextObjId + 1
      alive[nextObjId] = true
      return nextObjId
    end,
    Destroy = function(a)
      if a and a.Id then alive[a.Id] = nil end
      log[#log + 1] = { fn = "Destroy", id = a and a.Id }
    end,
    SetAlpha = function(a)
      if a and a.Id then alphaOf[a.Id] = a.Fraction end
      log[#log + 1] = { fn = "SetAlpha", id = a and a.Id, f = a and a.Fraction }
    end,
    SetScale = function(a) log[#log + 1] = { fn = "SetScale", id = a and a.Id, f = a and a.Fraction } end,
    SetGoalAngle = function(a) log[#log + 1] = { fn = "SetGoalAngle", id = a and a.Id, angle = a and a.Angle } end,
    SetAnimation = function(a) log[#log + 1] = { fn = "SetAnimation", id = a and a.DestinationId, name = a and a.Name } end,
    CreateAnimation = function(a) log[#log + 1] = { fn = "CreateAnimation", id = a and a.DestinationId, name = a and a.Name } end,
    LockCamera = function(a) log[#log + 1] = { fn = "LockCamera", id = a and a.Id, ids = a and a.Ids } end,
    PanCamera = function(a) log[#log + 1] = { fn = "PanCamera", id = a and a.Id, dur = a and a.Duration } end,
    AdjustZoom = function(a) lastZoom = a.Fraction; log[#log + 1] = { fn = "AdjustZoom", f = a.Fraction } end,
    FocusCamera = function(a) lastZoom = a.Fraction; log[#log + 1] = { fn = "FocusCamera", f = a.Fraction } end,
    AdjustZLocation = function(a) if a.Id then zOf[a.Id] = (zOf[a.Id] or 0) + (a.Distance or 0) end end,
    GetZLocation = function(a) return a and a.Id and (zOf[a.Id] or 0) or 0 end,
    AngleTowardTarget = function(a) log[#log + 1] = { fn = "AngleTowardTarget", id = a and a.Id, dest = a and a.DestinationId } end,
    ApplyUpwardForce = function(a) log[#log + 1] = { fn = "ApplyUpwardForce", id = a and a.Id } end,
    AdjustColorGrading = function(a) colorGrade = a.Name end,
    AdjustFullscreenBloom = function(a) bloom = a.Name end,
    AdjustRadialBlurDistance = function(a) radialBlur = a.Fraction end,
    AdjustRadialBlurStrength = function(a) radialBlur = a.Fraction end,
    FadeOut = function() faded = true; log[#log + 1] = { fn = "FadeOut" } end,
    FadeIn = function() faded = false; log[#log + 1] = { fn = "FadeIn" } end,
    FullScreenFadeInAnimation = function(w) log[#log + 1] = { fn = "FullScreenFadeInAnimation", wipe = w } end,
    ShakeScreen = function(a) log[#log + 1] = { fn = "ShakeScreen", dur = a and a.Duration } end,
    PlaySound = function(a) log[#log + 1] = { fn = "PlaySound", name = a and a.Name }; return 601 end,
    StopSound = function(a) log[#log + 1] = { fn = "StopSound", id = a and a.Id } end,
    HideCombatUI = function() combatUiHidden = true end,
    ShowCombatUI = function() combatUiHidden = false end,
    UnblockCombatUI = function() combatUiHidden = false end,
    FireWeaponFromUnit = function() weaponFired = weaponFired + 1 end,
    PlayVoiceLines = function() voicePlayed = voicePlayed + 1 end,
    Teleport = function(a)
      log[#log + 1] = { fn = "Teleport", id = a and a.Id, dest = a and a.DestinationId }
      if a and a.OffsetX and a.OffsetY then heroPos.X, heroPos.Y = a.OffsetX, a.OffsetY end
    end,
    UseableOff = function() end,
    SetThingProperty = function() end,
    IsInputAllowed = function() return true end,
    AreScreensActive = function() return false end,
    RequestSave = function() end,
    SaveCheckpoint = function() end,
    UnlockAchievement = function() end,
    SetRichPresence = function() end,
    DisplayBiomeLocationBanner = function(src, a)
      bannersShown[#bannersShown + 1] = { fn = "DisplayBiomeLocationBanner", args = a }
    end,
    DisplayInfoBanner = function(src, a)
      bannersShown[#bannersShown + 1] = { fn = "DisplayInfoBanner", args = a }
    end,
    killTaggedThreads = function(tag)
      for i = #pendingWaits, 1, -1 do
        if pendingWaits[i].tag == tag then table.remove(pendingWaits, i) end
      end
    end,
  }

  -- Retail RoomEntrance* contracts invoked natively by D102 B5 RoomIntro.
  g.RoomEntranceMaterialize = function(run, room, args)
    g.HideCombatUI("RoomEntranceOpening")
    g.PlaySound({ Name = "/Leftovers/World Sounds/MapZoomInShortHigh" })
    g.SetAlpha({ Id = run.Hero.ObjectId, Fraction = 0 })
    if run.Hero.AttachedLightId then g.SetAlpha({ Id = run.Hero.AttachedLightId, Fraction = 0 }) end
    g.LockCamera({ Id = room.CameraStartPoint or run.Hero.ObjectId })
    g.AdjustZoom({ Fraction = args.ZoomStartFraction or 0.65, LerpTime = 0.02 })
    g.wait(0.02)
    g.FadeIn({ Duration = 1.0 })
    g.FullScreenFadeInAnimation()
    g.wait(2.0)
    local healTarget = g.SpawnObstacle({ Name = "InvisibleTarget", DestinationId = room.CameraEndPoint })
    g.CreateAnimation({ Name = "BoonDropFrontFlare", DestinationId = healTarget })
    g.CreateAnimation({ Name = "DeathSequenceFxBack", DestinationId = healTarget })
    g.CreateAnimation({ Name = "DeathSequenceFxFront", DestinationId = healTarget })
    g.thread(g.PlayVoiceLines, {}, true)
    g.wait(0.8)
    g.FireWeaponFromUnit({ Weapon = "WeaponBlink", Id = run.Hero.ObjectId })
    g.SetAlpha({ Id = run.Hero.ObjectId, Fraction = 1.0, Duration = 0.3 })
    if run.Hero.AttachedLightId then g.SetAlpha({ Id = run.Hero.AttachedLightId, Fraction = 1.0, Duration = 0.3 }) end
    g.Destroy({ Id = healTarget })
    g.wait(0.3)
    g.ShowCombatUI("RoomEntranceOpening")
  end
  local function mockDrop(run, room)
    g.AdjustFullscreenBloom({ Name = "NewType09" })
    g.AdjustZLocation({ Id = run.Hero.ObjectId, Distance = 1800, Duration = 0.0 })
    g.wait(0.03)
    g.FadeIn({ Duration = 0.0 })
    g.wait(0.36)
    g.AdjustFullscreenBloom({ Name = "Off", Duration = 1.0 })
    g.AdjustZLocation({ Id = run.Hero.ObjectId, Distance = -1800, Duration = 0.0 })
  end
  g.EnterBiomeGRoomPresentation = mockDrop
  g.RoomEntranceDrop = mockDrop
  g.RoomEntrancePortal = mockDrop
  g.RoomEntranceBoss = function(run, room, args)
    g.HideCombatUI("BossEntrance")
    g.wait(0.03)
    g.FadeIn({ Duration = 0.0 })
    if args.BossIntroShake then
      g.AdjustRadialBlurDistance({ Fraction = 1.5, Duration = 0.2 })
      g.ShakeScreen({ Duration = args.BossIntroShakeDuration or 1.0 })
      g.wait(0.5)
      g.AdjustRadialBlurDistance({ Fraction = 0, Duration = 0.2 })
    end
    g.UnblockCombatUI("BossEntrance")
  end
  g.RoomEntranceBountyStart = function(run)
    g.AdjustColorGrading({ Name = "Team03", Duration = 0.01 })
    g.AdjustFullscreenBloom({ Name = "GoldBloom", Duration = 0.01 })
    g.wait(0.03)
    g.FadeIn({ Duration = 0.3 })
    g.AdjustColorGrading({ Name = "Off", Duration = 1.7 })
    g.AdjustFullscreenBloom({ Name = "Off", Duration = 1.7 })
  end
  g.ShipsRoomEntrancePresentation = function(run, room)
    g.SetAlpha({ Id = run.Hero.ObjectId, Fraction = 0, Duration = 0.0 })
    g.wait(0.03)
    g.FadeIn({ Duration = 0.0 })
    g.SetAlpha({ Id = run.Hero.ObjectId, Fraction = 1, Duration = 0.1 })
  end
  g.RoomEntranceStandard = function(run, room)
    g.wait(0.03)
    g.FadeIn({ Duration = 0.0 })
    g.wait(room.IntroSequenceDuration or 0.4)
  end

  if opts.async then
    g.wait = function(dur, tag)
      coroutine.yield({ dur = dur, tag = tag })
    end
    g.thread = function(fn, ...)
      local co = coroutine.create(fn)
      local ok, info = coroutine.resume(co, ...)
      if not ok then error(info, 0) end
      if coroutine.status(co) ~= "dead" then
        pendingWaits[#pendingWaits + 1] = { co = co, tag = info and info.tag }
      end
    end
  else
    g.wait = function() end
    g.thread = function(fn, ...) fn(...) end
  end

  local function stepThreads()
    local nextList = {}
    for _, item in ipairs(pendingWaits) do
      if coroutine.status(item.co) ~= "dead" then
        local ok, info = coroutine.resume(item.co)
        if not ok then error(info, 0) end
        if coroutine.status(item.co) ~= "dead" then
          nextList[#nextList + 1] = { co = item.co, tag = info and info.tag }
        end
      end
    end
    pendingWaits = nextList
  end

  local gateState = Gate.new()
  Gate.install(gateState, g)

  return {
    g = g,
    gateState = gateState,
    log = log,
    alive = alive,
    alphaOf = alphaOf,
    zOf = zOf,
    heroPos = heroPos,
    bannersShown = bannersShown,
    stepThreads = stepThreads,
    stats = function()
      return {
        weaponFired = weaponFired,
        voicePlayed = voicePlayed,
        lastZoom = lastZoom,
        colorGrade = colorGrade,
        bloom = bloom,
        radialBlur = radialBlur,
        faded = faded,
        combatUiHidden = combatUiHidden,
        pending = #pendingWaits,
      }
    end,
  }
end

test("guest: RoomEntranceMaterialize replays magic circle FX, holds camera, zero D040 violations & restores state", function()
  local fx = makeGuestFixture({ async = true })
  local st = RoomIntro.new()
  local room = {
    name = "F_Opening01",
    inst = 10,
    intro = {
      fn = "RoomEntranceMaterialize",
      zoomStart = 0.65,
      heroAngle = 315,
      camStart = 550001,
      camEnd = 550002,
    },
  }

  RoomIntro.update(st, fx.g, room, 1, 7001, { cutsceneActive = false, blocked = true })
  eq(RoomIntro.isActive(st), true, "intro active while awaiting waits")
  okAssert(RoomIntro.camera(st) ~= nil, "camera hold active during materialize")
  eq(fx.alphaOf[7001], 0, "hero hidden during materialize intro")
  eq(fx.alphaOf[7002], 0, "hero light hidden during materialize intro")

  -- CameraWindow respects RoomIntro camera hold
  local cam = Camera.new()
  local plan = CameraWindow.guest(cam, fx.g, 7001, 1, { room = room, ents = {} }, { byKey = {} }, "F_Opening01", 1.0, RoomIntro.camera(st))
  eq(plan.hold, "roomIntro:RoomEntranceMaterialize", "CameraWindow held by RoomIntro")

  -- Step coroutine to completion
  for _ = 1, 10 do fx.stepThreads() end
  eq(RoomIntro.isActive(st), false, "intro finished")
  eq(RoomIntro.camera(st), nil, "camera hold released after finish")
  eq(st.played, 1, "played count == 1")
  eq(st.lastFn, "RoomEntranceMaterialize", "lastFn recorded")
  eq(st.errors, 0, "zero errors")
  eq(fx.alphaOf[7001], 1.0, "hero alpha restored to 1.0")
  eq(fx.alphaOf[7002], 1.0, "hero light alpha restored to 1.0")
  eq(fx.stats().faded, false, "not left black-screened")
  eq(fx.stats().combatUiHidden, false, "combat UI restored")
  eq(fx.stats().weaponFired, 0, "WeaponBlink NEVER fired on guest (D040)")
  eq(fx.stats().voicePlayed, 0, "PlayVoiceLines NEVER doubled on guest")

  -- Verify magic circle FX + H2TView anchor spawned & destroyed
  local seenFx, anchorId = {}, nil
  for _, e in ipairs(fx.log) do
    if e.fn == "CreateAnimation" then seenFx[e.name] = true end
    if e.fn == "SpawnObstacle" and e.name == "InvisibleTarget" then anchorId = e.id end
  end
  okAssert(seenFx.BoonDropFrontFlare, "BoonDropFrontFlare played")
  okAssert(seenFx.DeathSequenceFxBack, "DeathSequenceFxBack played")
  okAssert(seenFx.DeathSequenceFxFront, "DeathSequenceFxFront played")
  okAssert(anchorId ~= nil, "healTarget anchor spawned")
  eq(fx.alive[anchorId], nil, "healTarget anchor destroyed")

  -- D040 gate & localObjects invariants
  eq(fx.gateState.spawns.view, 1, "anchor passed through Gate as H2TView")
  eq(fx.gateState.spawns.hidden, 0, "zero hidden local spawns")
  eq(GateStatus.total(fx.gateState, Gate.PERSIST), 0, "gatePersist == 0")
  eq(GateStatus.total(fx.gateState, Gate.PLATFORM), 0, "gatePlatform == 0")
  local localObjs = View.localObjects({ puppets = { ownHero = 7001, byId = {}, byKey = {} } }, fx.g, fx.gateState)
  eq(#localObjs.foreign, 0, "foreign == 0")

  -- Deduplication by room.inst (same inst never replays, even after reset)
  RoomIntro.cancel(st, fx.g, "reset")
  RoomIntro.update(st, fx.g, room, 1, 7001, { cutsceneActive = false, blocked = true })
  eq(st.played, 1, "does NOT replay same inst after reconnect/reset")
end)

test("guest: all major RoomEntrance families replay cleanly (Drop, BiomeG, Portal, Boss, BountyStart, Ships, Standard)", function()
  local fx = makeGuestFixture({ async = false })
  local st = RoomIntro.new()
  local cases = {
    { inst = 21, name = "G_Intro", intro = { fn = "EnterBiomeGRoomPresentation", heroEnd = 550003 } },
    { inst = 22, name = "H_Intro", intro = { fn = "RoomEntranceDrop", heroEnd = 550003, zoomStart = 0.7, zoomDur = 1.0 } },
    { inst = 23, name = "Chaos_01", intro = { fn = "RoomEntrancePortal", heroEnd = 550003, skipBanner = true } },
    { inst = 24, name = "F_Boss01", intro = { fn = "RoomEntranceBoss", camEnd = 550002, bossSfx = "/SFX/Boss", bossShake = true, bossShakeDur = 0.5 } },
    { inst = 25, name = "F_Opening01", intro = { fn = "RoomEntranceBountyStart", heroAngle = 270 } },
    { inst = 26, name = "O_Combat01", intro = { fn = "ShipsRoomEntrancePresentation", camStart = 550001, camEnd = 550002, heroEnd = 550003 } },
    { inst = 27, name = "F_Combat01", intro = { fn = "RoomEntranceStandard", camEnd = 550002, dur = 0.4 } },
  }
  for i, c in ipairs(cases) do
    RoomIntro.update(st, fx.g, { name = c.name, inst = c.inst, intro = c.intro }, 1, 7001, { cutsceneActive = false, blocked = true })
    eq(st.played, i, "played count after " .. c.intro.fn)
    eq(st.lastFn, c.intro.fn, "lastFn == " .. c.intro.fn)
    eq(st.errors, 0, "zero errors for " .. c.intro.fn)
    eq(fx.alphaOf[7001], 1.0, "hero visible after " .. c.intro.fn)
    eq(fx.zOf[7001], 0, "hero grounded Z=0 after " .. c.intro.fn)
    eq(fx.stats().bloom, "Off", "bloom off after " .. c.intro.fn)
    eq(fx.stats().radialBlur, 0, "radialBlur 0 after " .. c.intro.fn)
    eq(fx.stats().combatUiHidden, false, "combat UI visible after " .. c.intro.fn)
  end
  eq(fx.gateState.spawns.hidden, 0, "zero hidden local spawns across all families")
  eq(GateStatus.total(fx.gateState, Gate.PERSIST), 0, "gatePersist == 0")
  eq(GateStatus.total(fx.gateState, Gate.PLATFORM), 0, "gatePlatform == 0")
end)

test("guest: mid-intro room change, cancel, and free hero movement restore alpha=1, zoom, FadeIn & camera", function()
  -- A) Mid-intro room change cancels & restores hero visibility + destroys temp anchor
  local fx = makeGuestFixture({ async = true })
  local st = RoomIntro.new()
  RoomIntro.update(st, fx.g, {
    name = "F_Opening01", inst = 31,
    intro = { fn = "RoomEntranceMaterialize", camStart = 550001, camEnd = 550002 },
  }, 1, 7001, { cutsceneActive = false, blocked = true })
  eq(RoomIntro.isActive(st), true, "active in inst 31")
  eq(fx.alphaOf[7001], 0, "hero hidden mid-intro")

  -- Transition to inst 32 before materialize finishes
  RoomIntro.onRoomChange(st, fx.g, 32)
  eq(RoomIntro.isActive(st), false, "cancelled on room change")
  eq(RoomIntro.camera(st), nil, "camera released on room change")
  eq(fx.alphaOf[7001], 1.0, "hero alpha restored on room change")
  eq(fx.stats().faded, false, "FadeIn restored on room change")
  eq(fx.stats().lastZoom, 0.84, "room zoom restored on cancel")
  eq(fx.stats().combatUiHidden, false, "combat UI restored on room change")

  -- B) Free hero movement releases camera hold & restores hero immediately
  RoomIntro.update(st, fx.g, {
    name = "G_Intro", inst = 33,
    intro = { fn = "EnterBiomeGRoomPresentation", heroEnd = 550003 },
  }, 1, 7001, { cutsceneActive = false, blocked = true })
  eq(RoomIntro.isActive(st), true, "drop intro active")
  -- Unblocked, baseline position captured
  RoomIntro.update(st, fx.g, { name = "G_Intro", inst = 33 }, 1, 7001, { cutsceneActive = false, blocked = false })
  eq(RoomIntro.isActive(st), true, "still active while stationary")
  -- Hero moves > 8 units freely
  fx.heroPos.X = fx.heroPos.X + 20
  RoomIntro.update(st, fx.g, { name = "G_Intro", inst = 33 }, 1, 7001, { cutsceneActive = false, blocked = false })
  eq(RoomIntro.isActive(st), false, "released immediately on free hero movement")
  eq(RoomIntro.camera(st), nil, "camera hold released on free movement")
  eq(fx.alphaOf[7001], 1.0, "hero visible on free movement")
  eq(fx.zOf[7001], 0, "hero grounded on free movement")
end)

test("guest: D095 CutscenePlay synergy defers intro & banner during full-screen cutscene, then plays smoothly after", function()
  local fx = makeGuestFixture({ async = true })
  local st = RoomIntro.new()
  local room = {
    name = "F_Opening01",
    inst = 40,
    cut = { id = 1, kind = "RunIntro", left = 10, states = { [1] = "watching" } },
    intro = { fn = "RoomEntranceMaterialize", camStart = 550001, camEnd = 550002 },
    bnr = { id = 99, kind = "biome", text = "Location_BiomeF", anim = "InfoBannerErebusIn", animOut = "InfoBannerErebusOut", delay = 2.0 },
  }

  -- While cutsceneActive / room.cut is set, neither intro nor banner starts.
  RoomIntro.update(st, fx.g, room, 1, 7001, { cutsceneActive = true, blocked = true })
  RoomIntro.onBanner(st, fx.g, room.bnr, 40, { cutsceneActive = true })
  eq(st.played, 0, "intro deferred during CutscenePlay")
  eq(st.banners, 0, "banner deferred during CutscenePlay")
  eq(#fx.bannersShown, 0, "no banner drawn during cutscene")

  -- Cutscene finishes -> both intro and deferred banner start cleanly!
  room.cut = nil
  RoomIntro.update(st, fx.g, room, 1, 7001, { cutsceneActive = false, blocked = true })
  eq(st.played, 1, "intro starts right after cutscene releases")
  eq(st.banners, 1, "deferred banner fires right after cutscene releases")
  eq(#fx.bannersShown, 1, "one biome banner rendered")
  eq(fx.bannersShown[1].fn, "DisplayBiomeLocationBanner", "routed to DisplayBiomeLocationBanner")
  eq(fx.bannersShown[1].args.Text, "Location_BiomeF", "biome banner text preserved")
  eq(fx.bannersShown[1].args.AnimationName, "InfoBannerErebusIn", "biome banner anim preserved")

  -- Duplicate delivery of same banner id (ev2 + snap2.room.bnr) is ignored
  RoomIntro.onBanner(st, fx.g, room.bnr, 40, { cutsceneActive = false })
  RoomIntro.update(st, fx.g, room, 1, 7001, { cutsceneActive = false, blocked = true })
  eq(st.banners, 1, "banner deduplicated by id")
  eq(#fx.bannersShown, 1, "banner never double-rendered")
end)

test("guest: View.update integrates snap2 room.bnr + snap2 room.intro + View.migrate hot-reload + view-status readback", function()
  local fx = makeGuestFixture({ async = false })
  -- Simulate a pre-D098 View state missing roomIntro and migrate it.
  local view = View.new()
  view.roomIntro = nil
  local added = View.migrate(view)
  okAssert(added >= 1 and type(view.roomIntro) == "table", "View.migrate fills roomIntro")

  local biomeBnr = {
    id = 7, kind = "biome", text = "Location_BiomeF", anim = "InfoBannerErebusIn", animOut = "InfoBannerErebusOut", delay = 2.0,
  }
  local snap1 = Messages.snap2(1, 1.0, {
    name = "F_Opening01", inst = 50, exits = false, combat = false,
    intro = { fn = "RoomEntranceMaterialize", camStart = 550001, camEnd = 550002 },
  }, { 0, 0 }, {
    { k = "50:1", id = 1001, c = "hero", n = "Hero", s = 1, x = 1200, y = 800, a = 315, hp = 50, mhp = 50, al = true },
  }, { { hp = 50, mhp = 50, mp = 100, mmp = 100, blk = { "stock:StartRoom" } }, false }, { "Guest1", "Guest2" })
  local snap2 = Messages.snap2(2, 1.05, {
    name = "F_Opening01", inst = 50, exits = false, combat = false,
    intro = { fn = "RoomEntranceMaterialize", camStart = 550001, camEnd = 550002 },
    bnr = biomeBnr,
  }, { 0, 0 }, {
    { k = "50:1", id = 1001, c = "hero", n = "Hero", s = 1, x = 1200, y = 800, a = 315, hp = 50, mhp = 50, al = true },
  }, { { hp = 50, mhp = 50, mp = 100, mmp = 100, blk = { "stock:StartRoom" } }, false }, { "Guest1", "Guest2" })
  local snap3 = Messages.snap2(3, 1.10, {
    name = "F_Opening01", inst = 50, exits = false, combat = false,
    intro = { fn = "RoomEntranceMaterialize", camStart = 550001, camEnd = 550002 },
    bnr = biomeBnr,
  }, { 0, 0 }, {
    { k = "50:1", id = 1001, c = "hero", n = "Hero", s = 1, x = 1200, y = 800, a = 315, hp = 50, mhp = 50, al = true },
  }, { { hp = 50, mhp = 50, mp = 100, mmp = 100 }, false }, { "Guest1", "Guest2" })

  eq(View.snapshot(view, snap1, 10.00), true, "snap1 accepted")
  eq(View.snapshot(view, snap2, 10.05), true, "snap2 accepted")
  eq(View.snapshot(view, snap3, 10.10), true, "snap3 accepted")

  View.update(view, fx.g, 10.20, 1, 7001, "F_Opening01")
  eq(view.roomIntro.played, 1, "View.update triggered RoomEntranceMaterialize")
  eq(view.roomIntro.banners, 1, "View.update played snap2 room.bnr biome banner")
  eq(#fx.bannersShown, 1, "stock DisplayBiomeLocationBanner invoked")

  local lines = {}
  View.lines(view, fx.g, lines)
  local found
  for _, line in ipairs(lines) do
    if line:match("^roomIntro ") then found = line; break end
  end
  okAssert(found ~= nil, "view-status contains roomIntro line")
  okAssert(found:find("played=1", 1, true) ~= nil, "roomIntro played=1: " .. found)
  okAssert(found:find("banners=1", 1, true) ~= nil, "roomIntro banners=1: " .. found)
  okAssert(found:find("lastFn=RoomEntranceMaterialize", 1, true) ~= nil, "roomIntro lastFn: " .. found)
  okAssert(found:find("lastBanner=Location_BiomeF", 1, true) ~= nil, "roomIntro lastBanner: " .. found)
  okAssert(found:find("active=false", 1, true) ~= nil, "roomIntro active=false: " .. found)
  okAssert(found:find("errors=0", 1, true) ~= nil, "roomIntro errors=0: " .. found)
end)

test("guest: RoomEntranceMaterialize restores MelinoeIdle on normal completion and hero_moved cancel (zero weapon fire)", function()
  local function lastHeroAnim(log, heroId)
    local anim = nil
    for _, ev in ipairs(log) do
      if ev.fn == "SetAnimation" and ev.id == heroId then anim = ev.name end
    end
    return anim
  end

  -- 1) Normal completion: stock sets MelinoeDeathReEnter then calls FireWeaponFromUnit(WeaponBlink).
  local fx1 = makeGuestFixture({ async = false })
  fx1.g.RoomEntranceMaterialize = function(run, room)
    fx1.g.SetAnimation({ DestinationId = run.Hero.ObjectId, Name = "MelinoeDeathReEnter" })
    fx1.g.wait(0.8)
    fx1.g.FireWeaponFromUnit({ Weapon = "WeaponBlink", Id = run.Hero.ObjectId })
    fx1.g.wait(0.2)
  end
  local st1 = RoomIntro.new()
  RoomIntro.update(st1, fx1.g, {
    name = "F_Opening02", inst = 61,
    intro = { fn = "RoomEntranceMaterialize", camStart = 550001, camEnd = 550002 },
  }, 1, 7001, { blocked = true })
  eq(fx1.stats().weaponFired, 0, "FireWeaponFromUnit stays strictly blocked (zero D040 weapon side effect)")
  eq(lastHeroAnim(fx1.log, 7001), "MelinoeIdle", "hero animation restored to MelinoeIdle on normal completion")

  -- 2) Early hero_moved interrupt while still crouched in MelinoeDeathReEnter before FireWeaponFromUnit runs.
  local fx2 = makeGuestFixture({ async = true })
  fx2.g.RoomEntranceMaterialize = function(run, room)
    fx2.g.SetAnimation({ DestinationId = run.Hero.ObjectId, Name = "MelinoeDeathReEnter" })
    fx2.g.wait(1.5)
    fx2.g.FireWeaponFromUnit({ Weapon = "WeaponBlink", Id = run.Hero.ObjectId })
  end
  local st2 = RoomIntro.new()
  local room2 = {
    name = "F_Opening02", inst = 62,
    intro = { fn = "RoomEntranceMaterialize", camStart = 550001, camEnd = 550002 },
  }
  RoomIntro.update(st2, fx2.g, room2, 1, 7001, { blocked = true })
  eq(lastHeroAnim(fx2.log, 7001), "MelinoeDeathReEnter", "hero crouched mid-intro before cancel")
  -- Unblocked baseline position captured, then hero moves freely -> RoomIntro cancels with hero_moved and must restore MelinoeIdle!
  RoomIntro.update(st2, fx2.g, room2, 1, 7001, { blocked = false })
  fx2.heroPos.X = fx2.heroPos.X + 20
  RoomIntro.update(st2, fx2.g, room2, 1, 7001, { blocked = false })
  eq(st2.active, nil, "intro cancelled on hero_moved")
  eq(fx2.stats().weaponFired, 0, "zero weapon fire on cancel path too")
  eq(lastHeroAnim(fx2.log, 7001), "MelinoeIdle", "cleanupTask restores MelinoeIdle on hero_moved interrupt")
end)

print(("room_intro: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
