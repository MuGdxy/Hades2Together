-- D136 Constitution Remediation Offline Verification Suite
-- Covers A1-A4, B1-B3, S1-S7, F1-F7, M1-M11 invariants:
--   * B1 & B3: Centralized MpApi explicit whitelist & Fallback.record observability
--   * A1 & S2 & F3: Gate.startRoom state/visual unidirectional separation, 0 FadeOut, explicit spawnSource
--   * A2 & S4: TalkLocal synchronous teardown (0 wait, 0 async thread, CloseDialogScreen preference)
--   * A3 & B2 & M9: HubDepartStepExecute verbatim DeathAreaSwitchRoom + SeatNav AutoActivate door exclusion
--   * A4 & F5: BoonMenu / DialogueView production mock-UI removal + explicit Fallback.record
--   * S1, S3, S5, S6, S7, F1, F2, F4, F6, F7, M11: atomic visual resets, zero silent fallbacks, zero magic numbers
--
--   texlua tests/d136_constitution.lua

local root = (arg and arg[0] or "tests/d136_constitution.lua"):match("^(.*)[/\\]tests[/\\]d136_constitution%.lua$") or "."
package.path = root .. "/src/?.lua;" .. root .. "\\src\\?.lua;" .. package.path

import = function(path)
  local name = path:gsub("%.lua$", ""):gsub("[/\\]", ".")
  return require(name)
end

local Config = import("config.lua")
local Session = import("protocol/session.lua")
local MpApi = import("gameplay/mp_api.lua")
local Fallback = MpApi.Fallback
local Gate = import("hack/guest_gate.lua")
local GateStatus = import("hack/guest_gate_status.lua")
local TalkLocal = import("client/talk_local.lua")
local BoonMenu = import("client/boon_menu.lua")
local DialogueView = import("client/dialogue_view.lua")
local CutscenePlay = import("client/cutscene_play.lua")
local HubLocal = import("client/hub_local.lua")
local RoomIntro = import("client/room_intro.lua")
local Own = import("client/own_seat.lua")
local NetHud = import("client/net_hud.lua")
local View = import("client/view.lua")
local HubStream = import("authority/hub_stream.lua")
local PresentationEffects = import("gameplay/presentation_effects.lua")
local SeatNavPart = import("hack/seat_nav.lua")
local HubModePart = import("hack/hub_mode.lua")
local CutscenePart = import("hack/cutscene.lua")
local DialoguePart = import("hack/dialogue.lua")
local RoomSyncPart = import("hack/room_sync_hook.lua")
local AuthleanPart = import("hack/authlean.lua")

local passed, failed = 0, 0

local function eq(actual, expected, label)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(label or "assert", tostring(expected), tostring(actual)), 2)
  end
end

local function ok(cond, label)
  if not cond then
    error(label or "assertion failed", 2)
  end
end

local function test(name, fn)
  local success, err = pcall(fn)
  if success then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n  " .. tostring(err))
  end
end

local function attachMethods(obj, part)
  for k, v in pairs(part.methods or {}) do obj[k] = v end
  return obj
end

-- ---------------------------------------------------------------------------
-- 1. B1 & B3: Centralized Multiplayer API & Fallback.record
-- ---------------------------------------------------------------------------

test("1. B1 & B3: MpApi enforces explicit whitelist and Fallback.record tracks/formats counts", function()
  local ops = MpApi.listOperations()
  ok(#ops >= 7, "at least 7 explicit operations registered")
  eq(MpApi.isAllowedOperation("scatter"), true)
  eq(MpApi.isAllowedOperation("roomBarrier"), true)
  eq(MpApi.isAllowedOperation("cutsceneBarrier"), true)
  eq(MpApi.isAllowedOperation("exitVote"), true)
  eq(MpApi.isAllowedOperation("hubMerge"), true)
  eq(MpApi.isAllowedOperation("dialogueSync"), true)
  eq(MpApi.isAllowedOperation("fallbacks"), true)
  eq(MpApi.isAllowedOperation("sneaky_unregistered_op"), false)

  local bucket = Fallback.newBucket()
  local logged = {}
  local e1 = Fallback.record(bucket, "test_fallback", "k=v", function(msg) logged[#logged + 1] = msg end)
  eq(e1.count, 1)
  local e2 = Fallback.record(bucket, "test_fallback", "k=v2")
  eq(e2.count, 2)
  eq(Fallback.count(bucket, "test_fallback"), 2)
  eq(Fallback.count(bucket), 2)
  eq(#logged, 1)
  ok(logged[1]:find("test_fallback", 1, true) ~= nil, "log message includes fallback name")
  local line = Fallback.line(bucket, "d136Fallbacks")
  ok(line:find("d136Fallbacks total=2", 1, true) ~= nil, "formatted fallback line: " .. line)
  ok(line:find("test_fallback=2", 1, true) ~= nil, "per-name count in line: " .. line)

  -- Unregistered operation and unknown action are explicitly rejected.
  local fakeClient = {
    exitVote = function(_, op, door) return true, op .. ":" .. tostring(door) end,
  }
  local gw = MpApi.newClientGateway(function() return fakeClient, true end, bucket)
  local okCall, res = gw.call("exitVote", "start", 42)
  eq(okCall, true)
  eq(res, "start:42")
  local badOp, badWhy = gw.call("unknownOp", "do")
  eq(badOp, nil)
  ok(tostring(badWhy):find("unregistered", 1, true) ~= nil)
  local badAct, badActWhy = gw.call("exitVote", "nonexistentAction")
  eq(badAct, nil)
  ok(tostring(badActWhy):find("unregistered action", 1, true) ~= nil)
  local snap = gw.call("fallbacks", "snapshot")
  eq(snap.total, 2)
end)

-- ---------------------------------------------------------------------------
-- 2. A1, S2 & F3: Gate.startRoom State->Visual Separation & Explicit Spawn Source
-- ---------------------------------------------------------------------------

test("2. A1, S2 & F3: Gate.startRoom produces identical state with skipVisuals=true/false, zero FadeOut, explicit spawnSource", function()
  local function runStart(skipVisuals, followSpawn)
    local calls = {}
    local heroPos = { x = 0, y = 0 }
    local g
    g = {
      CurrentRun = { CurrentRoom = { Name = "F_Combat01", HeroStartPoint = 9001 } },
      RoomData = { F_Combat01 = { Name = "F_Combat01", ZoomFraction = 0.85, CameraClamps = { 1, 2 } } },
      MapState = { CombatUIHide = { H2T = true } },
      SessionState = {},
      SetupHeroObject = function()
        calls[#calls + 1] = "SetupHeroObject"
        g.CurrentRun.Hero = { ObjectId = 40000, Health = 100 }
        return g.CurrentRun.Hero
      end,
      SwitchActiveUnit = function() calls[#calls + 1] = "SwitchActiveUnit" end,
      SetPlayerInvulnerable = function() calls[#calls + 1] = "SetPlayerInvulnerable" end,
      Teleport = function(args)
        calls[#calls + 1] = "Teleport"
        if args.OffsetX then heroPos.x, heroPos.y = args.OffsetX, args.OffsetY
        elseif args.DestinationId then heroPos.dest = args.DestinationId end
      end,
      SetupRoomArt = function() calls[#calls + 1] = "SetupRoomArt" end,
      SetConfigOption = function() calls[#calls + 1] = "SetConfigOption" end,
      SetCameraClamp = function() calls[#calls + 1] = "SetCameraClamp" end,
      LockCamera = function() calls[#calls + 1] = "LockCamera" end,
      AdjustZoom = function() calls[#calls + 1] = "AdjustZoom" end,
      ShowCombatUI = function() calls[#calls + 1] = "ShowCombatUI" end,
      FadeOut = function() calls[#calls + 1] = "FadeOut" end,
      FadeIn = function(args) calls[#calls + 1] = "FadeIn:" .. tostring(args and args.Duration) end,
    }
    local state = Gate.new()
    state.skipVisuals = skipVisuals
    state.followSpawn = followSpawn
    Gate.startRoom(state, g, g.CurrentRun, g.CurrentRun.CurrentRoom)
    return state, g, calls, heroPos
  end

  local stVis, gVis, callsVis, posVis = runStart(false, { x = 120, y = 340, source = "own_hero" })
  local stHead, gHead, callsHead, posHead = runStart(true, { x = 120, y = 340, source = "own_hero" })

  -- Identical room state regardless of whether Phase 2 visual projection ran.
  eq(gVis.CurrentRun.CurrentRoom.H2TGuestStarted, true)
  eq(gHead.CurrentRun.CurrentRoom.H2TGuestStarted, true)
  eq(stVis.roomName, stHead.roomName)
  eq(stVis.lastSpawnSource, "own_hero")
  eq(stHead.lastSpawnSource, "own_hero")
  eq(posVis.x, posHead.x)
  eq(posVis.y, posHead.y)
  eq(gVis.SessionState.BlockSpawns, true)
  eq(gHead.SessionState.BlockSpawns, true)
  eq(Fallback.count(stVis.fallbacks), 0, "own_hero records zero fallbacks")

  -- Zero FadeOut called in startRoom; FadeIn is strictly Duration=0 when visuals enabled, skipped when skipVisuals=true.
  local sawFadeOut, sawFadeInVis, sawSetupArtHead = false, false, false
  for _, c in ipairs(callsVis) do
    if c == "FadeOut" then sawFadeOut = true end
    if c == "FadeIn:0.0" or c == "FadeIn:0" then sawFadeInVis = true end
  end
  for _, c in ipairs(callsHead) do
    if c == "SetupRoomArt" or c:sub(1, 6) == "FadeIn" then sawSetupArtHead = true end
  end
  eq(sawFadeOut, false, "zero FadeOut in Gate.startRoom")
  eq(sawFadeInVis, true, "atomic FadeIn(0) in Phase 2 visuals")
  eq(sawSetupArtHead, false, "skipVisuals=true runs zero visual calls")

  -- F3: room_hero_start_point fallback is explicitly recorded and surfaced in status lines.
  local stFb, _, _, posFb = runStart(true, nil)
  eq(stFb.lastSpawnSource, "room_hero_start_point")
  eq(posFb.dest, 9001)
  eq(Fallback.count(stFb.fallbacks, "guest_start_spawn_room_hero_start_point"), 1)
  local statusLines = {}
  GateStatus.lines(stFb, { CurrentRun = { CurrentRoom = { Name = "F_Combat01" } } }, statusLines)
  local joined = table.concat(statusLines, "\n")
  ok(joined:find("spawnSource=room_hero_start_point", 1, true) ~= nil, "status exposes spawnSource")
  ok(joined:find("gateFallbacks total=1", 1, true) ~= nil, "status exposes gateFallbacks")

  -- F3 (View.update side): borrowing another seat's hero coordinates records follow_spawn_borrowed_hero.
  local view = View.new()
  local snap = {
    t = "snap2", v = 2, tick = 1, time = 1.0,
    room = { name = "F_Combat02", inst = 2 },
    ack = { 0, 0 }, hud = { { hp = 100 }, { hp = 100 } },
    ents = { { k = "h1", c = "hero", s = 1, x = 500, y = 600 } },
  }
  View.snapshot(view, snap, 10.0)
  View.update(view, {}, 10.2, 2, 40000, "F_Combat01")
  eq(view.follow.source, "authority_stock_hero")
  eq(Fallback.count(view.fallbacks, "follow_spawn_borrowed_hero"), 1)
end)

-- ---------------------------------------------------------------------------
-- 3. A2 & S4: TalkLocal Atomic Synchronous Teardown
-- ---------------------------------------------------------------------------

test("3. A2 & S4: TalkLocal.closeScreen is synchronous, zero g.thread/g.wait, prefers retail CloseDialogScreen", function()
  eq(TalkLocal.CLOSE_WAIT, nil, "TalkLocal.CLOSE_WAIT removed")

  -- Case A: retail CloseDialogScreen exists -> called synchronously with zero thread/wait.
  local retailClosed, threads, waits = 0, 0, 0
  local gRetail = {
    ActiveScreens = { Dialog = { Name = "Dialog", Components = {} } },
    CloseDialogScreen = function(scr) retailClosed = retailClosed + 1 end,
    thread = function() threads = threads + 1 end,
    wait = function() waits = waits + 1 end,
    RemoveInputBlock = function() end,
  }
  local stRetail = TalkLocal.new()
  TalkLocal.closeScreen(stRetail, gRetail)
  eq(stRetail.screenClosed, 1, "screenClosed incremented")
  eq(retailClosed, 1, "prefers retail CloseDialogScreen")
  eq(threads, 0, "zero g.thread calls")
  eq(waits, 0, "zero g.wait calls")
  eq(gRetail.ActiveScreens.Dialog, nil, "ActiveScreens.Dialog cleared synchronously")

  -- Case B: retail CloseDialogScreen absent -> atomic synchronous teardown (zero wait/thread).
  local destroyed, closeStarted, closeFinished, removedBlock = 0, 0, 0, 0
  local gFallback = {
    ActiveScreens = { Dialog = { Name = "Dialog", Components = { A = { Id = 11 } } } },
    GetAllIds = function() return { 11, 12 } end,
    OnScreenCloseStarted = function() closeStarted = closeStarted + 1 end,
    Destroy = function(args) destroyed = destroyed + #(args.Ids or {}) end,
    OnScreenCloseFinished = function() closeFinished = closeFinished + 1 end,
    RemoveInputBlock = function(args) if args.Name == "PlayTextLines" then removedBlock = removedBlock + 1 end end,
    thread = function() threads = threads + 1 end,
    wait = function() waits = waits + 1 end,
  }
  local stFallback = TalkLocal.new()
  TalkLocal.closeScreen(stFallback, gFallback)
  eq(stFallback.screenClosed, 1)
  eq(closeStarted, 1)
  eq(destroyed, 2)
  eq(closeFinished, 1)
  eq(removedBlock, 1)
  eq(threads, 0, "zero async threads in fallback teardown")
  eq(waits, 0, "zero waits in fallback teardown")
  eq(gFallback.ActiveScreens.Dialog, nil)
end)

-- ---------------------------------------------------------------------------
-- 4. A3, B2 & M9: HubDepart Verbatim Retail Switch & SeatNav AutoActivate Door Exclusion
-- ---------------------------------------------------------------------------

test("4. A3, B2 & M9: HubDepart invokes DeathAreaSwitchRoom verbatim; SeatNav excludes AutoActivate trigger disks", function()
  -- A3: HubDepartStepExecute passes door.OnUsedFunctionArgs untouched & never calls UseableOff.
  local origArgs = { Name = "Hub_PreRun", HeroStartPoint = 555001, HeroEndPoint = 555002 }
  local doorObj = {
    ObjectId = 421119,
    OnUsedFunctionName = "DeathAreaSwitchRoom",
    OnUsedFunctionArgs = origArgs,
    AutoActivate = true,
  }
  local calledFn, calledDoor, calledArgs, useableOffCalls = nil, nil, nil, 0
  local prevRom = rom
  rom = {
    game = {
      HubRoomData = { Hub_Main = {}, Hub_PreRun = {} },
      CurrentHubRoom = { Name = "Hub_Main" },
      MapState = { ActiveObstacles = { [421119] = doorObj } },
      DeathAreaSwitchRoom = function() end,
      UseableOff = function() useableOffCalls = useableOffCalls + 1 end,
      thread = function(fn, d, a) calledFn, calledDoor, calledArgs = fn, d, a end,
    },
    log = { info = function() end, warning = function() end },
  }
  local fakeGame = attachMethods({
    ActiveRoom = function(_, g) return g.CurrentHubRoom end,
  }, HubModePart)
  fakeGame:HubLocalState().depart = { state = "executing", map = "Hub_PreRun", kind = "escape", door = 999 }
  fakeGame:HubDepartStepExecute(1.0)
  eq(calledFn, rom.game.DeathAreaSwitchRoom, "DeathAreaSwitchRoom invoked")
  eq(calledDoor, doorObj, "original door passed")
  eq(calledArgs, origArgs, "door.OnUsedFunctionArgs passed verbatim without cloning/mutating")
  eq(origArgs.HeroStartPoint, 555001, "HeroStartPoint never overwritten")
  eq(useableOffCalls, 0, "zero UseableOff hacks on AutoActivate doors")

  -- B2 & M9: SeatNav excludes AutoActivate DeathAreaSwitchRoom trigger disk (InteractDistance + seatNavAutoDoorClearance).
  local doorX, doorY = 2000, 1000
  local offX, offY = -205, -165
  local centerX, centerY = doorX + offX, doorY + offY -- (1795, 835)
  local triggerR = 420
  local clearance = Config.SCHEMA.seatNavAutoDoorClearance.default -- 48
  local exclR = triggerR + clearance -- 468
  rom.game = {
    CurrentHubRoom = { Name = "Hub_PreRun" },
    SessionState = { MapLoads = 7 },
    MapState = {
      ActiveObstacles = {
        [421119] = {
          ObjectId = 421119,
          OnUsedFunctionName = "DeathAreaSwitchRoom",
          AutoActivate = true,
          InteractDistance = triggerR,
          InteractOffsetX = offX,
          InteractOffsetY = offY,
        },
      },
    },
    GetLocation = function(args)
      if args.Id == 421119 then return { X = doorX, Y = doorY } end
      if args.Id == 1001 then return { X = centerX + 550, Y = centerY } end
      return nil
    end,
    IsLocationBlocked = function() return false end,
  }
  local navGame = attachMethods({
    location = function(_, id)
      local p = rom.game.GetLocation({ Id = id })
      if p then return p.X, p.Y end
    end,
    StockHero = function() return { ObjectId = 1001 } end,
  }, SeatNavPart)

  local dom = navGame:SeatNavDomain({ x = centerX + 550, y = centerY }, { cellSize = 48, maxRadius = 700, maxCells = 400 })
  ok(dom and type(dom.cells) == "table" and #dom.cells > 0, "domain built around safe side of return door")
  for _, cell in ipairs(dom.cells) do
    local d = math.sqrt((cell.x - centerX) ^ 2 + (cell.y - centerY) ^ 2)
    ok(d > exclR - 1e-6, ("walkable cell (%.1f, %.1f) intruded into AutoActivate return door disk: d=%.1f <= %.1f"):format(cell.x, cell.y, d, exclR))
  end
  rom = prevRom
end)

-- ---------------------------------------------------------------------------
-- 5. A4 & F5: BoonMenu & DialogueView Production Mock-UI Removal
-- ---------------------------------------------------------------------------

test("5. A4 & F5: BoonMenu and DialogueView never draw mock obstacles when retail UI is missing", function()
  local createdObstacles = 0
  local gNoRetail = {
    CreateScreenObstacle = function() createdObstacles = createdObstacles + 1; return 999 end,
    CreateTextBox = function() createdObstacles = createdObstacles + 1 end,
    IdExists = function() return false end,
  }

  local bm = BoonMenu.new()
  BoonMenu.update(bm, gNoRetail, { op = "boon", loot = "ZeusUpgrade", opts = { { n = "ZeusWeaponBoon" } } }, function() end, 1)
  eq(createdObstacles, 0, "BoonMenu draws zero mock obstacles without OpenUpgradeChoiceMenu")
  eq(bm.errors, 1)
  eq(Fallback.count(bm.fallbacks, "boon_menu_native_entry_missing"), 1)

  BoonMenu.updateGrant(bm, gNoRetail, { seq = 1, n = "ZeusWeaponBoon", loot = "ZeusUpgrade" }, 40000, false)
  eq(createdObstacles, 0, "BoonMenu.updateGrant draws zero mock obstacles without UpgradeAcquiredPresentation")
  eq(Fallback.count(bm.fallbacks, "boon_grant_presentation_missing"), 1)

  local dv = DialogueView.new()
  DialogueView.update(dv, gNoRetail, { id = 1, n = 1, key = "Line01", raw = "Hello", by = 1, k = "say" }, 1, 1.0, 1.0, {}, function() end)
  eq(createdObstacles, 0, "DialogueView draws zero mock obstacles without DisplayTextLine")
  eq(dv.errors, 1)
  eq(Fallback.count(dv.fallbacks, "dialogue_view_native_entry_missing"), 1)
end)

-- ---------------------------------------------------------------------------
-- 6. S1, S3, S5, S6, S7, F1, F2, F4, F6, F7, M11
-- ---------------------------------------------------------------------------

test("6. S1, F1 & F2: CutscenePlay uses atomic Duration=0 cleanup, zero 540 speed fallback, zero RunIntroData[1] fallback", function()
  local cp = CutscenePlay.new()
  local speedWrites = 0
  local fadeDurs, colorDurs, bloomDurs = {}, {}, {}
  local g = {
    CurrentRun = { Hero = { ObjectId = 40000 } },
    RunIntroData = { { Header = "ExistingIntro" } },
    SetUnitProperty = function(a) if a.Property == "Speed" then speedWrites = speedWrites + 1 end end,
    FadeIn = function(a) fadeDurs[#fadeDurs + 1] = a and a.Duration end,
    AdjustColorGrading = function(a) colorDurs[#colorDurs + 1] = a and a.Duration end,
    AdjustFullscreenBloom = function(a) bloomDurs[#bloomDurs + 1] = a and a.Duration end,
    LockCamera = function() end,
    FocusCamera = function() end,
    ShowCombatUI = function() end,
    RemoveInputBlock = function() end,
    thread = function(fn) fn() end,
  }
  -- F2: missing interstitial key returns nil & records explicit fallback (never returns RunIntroData[1]).
  local resolved = CutscenePlay.resolveInterstitial(g, { tbl = "RunIntroData", key = "MissingKey" }, cp)
  eq(resolved, nil, "missing key must not silently return RunIntroData[1]")
  eq(Fallback.count(cp.fallbacks, "interstitial_entry_missing"), 1)
  eq(speedWrites, 0, "never writes hardcoded 540 speed")

  -- S1: running a real cutscene (death) and cancelling invokes atomic Duration=0 cleanup.
  local cp2 = CutscenePlay.new()
  g.thread = function(fn)
    local co = coroutine.create(fn)
    assert(coroutine.resume(co))
  end
  g.DeathPresentation = function() coroutine.yield() end
  CutscenePlay.update(cp2, g, { id = 2, cue = { op = "death" } }, 1, function() end, 1)
  ok(cp2.active ~= nil, "death cutscene active")
  CutscenePlay.cancel(cp2, g, "test")
  ok(#fadeDurs >= 1, "FadeIn called during cleanup")
  for _, d in ipairs(fadeDurs) do eq(d, 0, "FadeIn Duration must be 0") end
  for _, d in ipairs(colorDurs) do eq(d, 0, "AdjustColorGrading Duration must be 0") end
  for _, d in ipairs(bloomDurs) do eq(d, 0, "AdjustFullscreenBloom Duration must be 0") end
  eq(speedWrites, 0, "death cleanup never overwrites speed with 540")
end)

test("7. S3 & S7: HubLocal.leave uses FadeIn(Duration=0) and HubLocal.presence reads Config.SCHEMA", function()
  local fadeDur = nil
  local g = { FadeIn = function(a) fadeDur = a and a.Duration end }
  local hub = HubLocal.new()
  local gateState = Gate.new()
  HubLocal.leave(hub, g, Gate, gateState)
  eq(fadeDur, 0, "HubLocal.leave FadeIn Duration must be 0")
  eq(HubLocal.STOP_GRACE, Config.SCHEMA.hubPeerStopGraceSec.default)
  eq(HubLocal.INTERP_RATE, Config.SCHEMA.hubPeerInterpRate.default)
  eq(HubLocal.ACT_CLIP_TIMEOUT, Config.SCHEMA.hubPeerActClipTimeoutSec.default)
end)

test("8. S5: RoomIntro never mutates g.CurrentRun.IsDreamRun and records missing retailFn explicitly", function()
  local ri = RoomIntro.new()
  local fadeDur = nil
  local g = {
    CurrentRun = { IsDreamRun = false, CurrentRoom = { Name = "F_Combat01" } },
    FadeIn = function(a) fadeDur = a and a.Duration end,
    thread = function(fn) fn() end,
  }
  RoomIntro.update(ri, g, { inst = 1, name = "F_Combat01", intro = { seq = 1, fn = "NonExistentIntroFn", dream = true } }, 1, 40000, {})
  eq(g.CurrentRun.IsDreamRun, false, "global CurrentRun.IsDreamRun never mutated")
  eq(Fallback.count(ri.fallbacks, "room_intro_retail_fn_missing"), 1)
  eq(fadeDur, 0, "missing retailFn restores visibility atomically with FadeIn(0)")
end)

test("9. S6: Authlean FullScreenFadeOutAnimation is noop (0 waits); WaitForEndOverlookAdvancedInput uses Schema timeout", function()
  eq(PresentationEffects.waitPolicies.FullScreenFadeOutAnimation.kind, "noop")
  eq(PresentationEffects.waitPolicies.WaitForEndOverlookAdvancedInput.kind, "overlook_wait")
  eq(AuthleanPart.DEFAULT_OVERLOOK_TIMEOUT, Config.SCHEMA.authleanOverlookTimeoutSec.default)

  local prevRom, prevCfg = rom, config
  local waitCalls = {}
  local endCalled = 0
  rom = {
    game = {
      MapState = { InOverlookAdvanced = true },
      wait = function(sec) waitCalls[#waitCalls + 1] = sec end,
      CallFunctionName = function(fn) if fn == "EndOverlookAdvanced" then endCalled = endCalled + 1 end end,
    },
    log = { warning = function() end, info = function() end },
  }
  config = { authleanOverlookTimeoutSec = 0.75 }
  local authGame = attachMethods({
    session = Session.new("serve", 2),
    roomSyncClock = function() return 1.0 end,
    fallbacks = Fallback.newBucket(),
  }, AuthleanPart)
  -- Build hooks table and exercise both waitPolicies directly.
  local hooks = authGame:AuthleanHooks()
  local byName = {}
  for _, h in ipairs(hooks) do byName[h[1]] = h[2] end
  byName.FullScreenFadeOutAnimation(function() end)
  eq(#waitCalls, 0, "FullScreenFadeOutAnimation executes 0 waits on authority")
  byName.WaitForEndOverlookAdvancedInput(function() end, {}, {}, "EndOverlookAdvanced")
  eq(#waitCalls, 1)
  eq(waitCalls[1], 0.75, "overlook timeout resolved from Config.SCHEMA")
  eq(endCalled, 1, "EndOverlookAdvanced called after overlook wait")
  eq(Fallback.count(authGame.authlean.fallbacks, "authlean_overlook_wait_poll_fallback"), 1)
  rom, config = prevRom, prevCfg
end)

test("10. F4, F6, F7 & M11: Own pauseDriveMode, NetHud ScreenWidth, waitUntil fallbacks, HubStream missing dt", function()
  -- F4: Own pauseDriveMode tracks move_fallback and teleport_fallback explicitly.
  local own = Own.new()
  local snap = {
    tick = 1, time = 1.0,
    ack = { 0 },
    hud = { { hp = 100, mhp = 100, blk = { "seatNav" } } },
    ents = { { k = "h1", c = "hero", s = 1, x = 50, y = 0 } },
  }
  local gTeleportOnly = {
    GetLocation = function() return { X = 0, Y = 0 } end,
    Teleport = function() end,
    AddInputBlock = function() end,
    RemoveInputBlock = function() end,
  }
  Own.frame(own, gTeleportOnly, 1.0, snap, 1, 40000, false, nil, nil, nil)
  eq(own.pauseDriveMode, "teleport_fallback")
  eq(Fallback.count(own.fallbacks, "own_pause_drive_teleport_fallback"), 1)

  -- F6: NetHud missing ScreenWidth records explicit fallback and uses netHudDefaultScreenWidthPx.
  local hud = NetHud.new()
  local obsX = nil
  local gNoWidth = {
    CreateScreenObstacle = function(a) obsX = a.X; return 501 end,
    CreateTextBox = function() end,
    IdExists = function(a) return a.Id == 501 end,
  }
  NetHud.update(hud, gNoWidth, { connection = "joined", config = { netHudDefaultScreenWidthPx = 2560 } }, 1.0, 1, true)
  eq(obsX, 2560 - NetHud.MARGIN_X)
  eq(Fallback.count(hud.fallbacks, "net_hud_screen_width_missing"), 1)

  -- M11: HubStream.take records hub_stream_missing_dt when dt is omitted.
  local hs = HubStream.new()
  HubStream.take(hs, 1024, 1.0, nil)
  eq(Fallback.count(hs.fallbacks, "hub_stream_missing_dt"), 1)

  -- F7: Cutscene / Dialogue / RoomSyncHook waitUntil poll fallback tracking.
  local prevRom = rom
  local cWait = 0
  rom = {
    game = { wait = function() cWait = cWait + 1; end },
    log = { info = function() end, warning = function() end },
  }
  local cg = attachMethods({
    fallbacks = Fallback.newBucket(),
  }, CutscenePart)
  local cs = cg:CutsceneState()
  cs.active, cs.id = true, 1
  rom.game.wait = function() cWait = cWait + 1; cs.active = false end
  local co1 = coroutine.create(function() cg:WaitCutsceneBarrier(1) end)
  assert(coroutine.resume(co1))
  eq(cs.waitMode, "poll_fallback")
  eq(Fallback.count(cg.fallbacks, "cutscene_barrier_wait_poll_fallback"), 1)

  local dg = attachMethods({
    session = Session.new("serve", 2),
    fallbacks = Fallback.newBucket(),
    OnlineSeats = function() return { 1, 2 } end,
  }, DialoguePart)
  dg.TalkGatherReasons = function() return { [2] = "far" } end
  local ts = dg:TalkState()
  rom.game.wait = function()
    if ts and ts.gather then ts.gather.result = "ready" end
  end
  local co2 = coroutine.create(function() dg:TalkGather(1, { Name = "NPC_Hecate", ObjectId = 10 }, { Name = "Line01" }) end)
  assert(coroutine.resume(co2))
  eq(ts.gatherWaitMode, "poll_fallback")
  eq(Fallback.count(dg.fallbacks, "talk_gather_wait_poll_fallback"), 1)

  local rg = attachMethods({
    session = Session.new("serve", 2),
    roomSyncClock = function() return 1.0 end,
    fallbacks = Fallback.newBucket(),
  }, RoomSyncPart)
  rom.game.wait = function() rg.roomSync.phase = "released" end
  local co3 = coroutine.create(function() rg:HoldRoomStart({ Name = "F_Combat01" }) end)
  assert(coroutine.resume(co3))
  eq(rg.roomSync.waitMode, "poll_fallback")
  eq(Fallback.count(rg.fallbacks, "room_sync_wait_poll_fallback"), 1)
  rom = prevRom
end)

print(("d136_constitution: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
