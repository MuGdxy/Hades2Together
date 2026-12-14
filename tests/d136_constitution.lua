-- D136 Constitution Remediation Offline Verification Suite (Round 2 Hardened)
-- Covers A1-A4, B1-B3, S1-S7, F1-F7, M1-M11 invariants + Opus 5.5 R1-R5 regressions
-- + static source-code zero-bypass audit across src/:
--   * B1 & X-1: MpApi strict scope enforcement + GUI/AI/CLI unified client gateway + zero bypass static audit
--   * A1 & S2 & F3: Gate.startRoom retail StartRoom sandbox + decoupled pure-visual Gate.projectRoomVisuals
--   * A2 & S4 & R4/R5: TalkLocal.closeScreen explicit UI whitelist (zero CloseDialogScreen, zero SpeakerId/SourceId destroy)
--   * A3 & B2 & M9 & R1/R2/R3: verbatim DeathAreaSwitchRoom + SeatNav out-of-disk seed projection, missing radius & relative fallbacks
--   * A4 & F5 & X-8: BoonMenu / DialogueView mock-UI removal + per-signature deduplication
--   * S1, X-2, S3, S5, S6, S7, X-5, X-7, F1-F7, M1-M11: zero visual input locks, zero global mutations, 0-delay overlook, all fallback lines exposed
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
local MpApi = import("multiplayer/mp_api.lua")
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
local UiHelper = import("client/ui_helper.lua")
local Connection = import("client/connection.lua")
local HubStream = import("authority/hub_stream.lua")
local Cutscene = import("multiplayer/cutscene.lua")
local PresentationEffects = import("gameplay/presentation_effects.lua")
local SeatNavPart = import("hack/seat_nav.lua")
local SeatBindPart = import("hack/seat_bind.lua")
local HubModePart = import("hack/hub_mode.lua")
local CutscenePart = import("hack/cutscene.lua")
local DialoguePart = import("hack/dialogue.lua")
local RoomSyncPart = import("hack/room_sync_hook.lua")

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

local function readSource(relPath)
  local f = assert(io.open(root .. "/" .. relPath, "rb"), "cannot read " .. relPath)
  local txt = f:read("*a")
  f:close()
  return txt
end

-- ---------------------------------------------------------------------------
-- 1. B1, B3 & X-1: MpApi Scope Isolation, Fallback Primitive & Zero-Bypass Audit
-- ---------------------------------------------------------------------------

test("1. B1 & B3: MpApi enforces whitelist + scope isolation and Fallback.record tracks/formats counts", function()
  local ops = MpApi.listOperations()
  ok(#ops >= 7, "at least 7 explicit operations registered")
  eq(MpApi.isAllowedForScope("scatter", "authority"), true)
  eq(MpApi.isAllowedForScope("scatter", "client"), false, "scatter is authority-only")
  eq(MpApi.isAllowedForScope("exitVote", "client"), true)
  eq(MpApi.isAllowedForScope("exitVote", "authority"), true)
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

  local fakeClient = {
    exitVote = function(_, op, door) return true, op .. ":" .. tostring(door) end,
  }
  local gw = MpApi.newClientGateway(function() return fakeClient, true end, bucket)
  local okCall, res = gw.call("exitVote", "start", 42)
  eq(okCall, true)
  eq(res, "start:42")

  -- Scope isolation: client gateway MUST reject authority-only "scatter" operation.
  local scopeOk, scopeWhy = gw.call("scatter", "domain", { x = 0, y = 0 })
  eq(scopeOk, nil)
  ok(tostring(scopeWhy):find("scope mismatch", 1, true) ~= nil, "scope mismatch error: " .. tostring(scopeWhy))

  -- Unregistered op & action rejected.
  local badOp, badWhy = gw.call("unknownOp", "do")
  eq(badOp, nil)
  ok(tostring(badWhy):find("unregistered", 1, true) ~= nil)
  local badAct, badActWhy = gw.call("exitVote", "nonexistentAction")
  eq(badAct, nil)
  ok(tostring(badActWhy):find("unregistered action", 1, true) ~= nil)
  local snap = gw.call("fallbacks", "snapshot")
  eq(snap.total, 2)
end)

test("2. B1 + X-1 Static Audit: zero MpApi bypasses and zero SeatNav monkey-patches across authority and client callers", function()
  local checks = {
    { file = "src/authority/server.lua", forbidden = {
      ":RoomSyncReady%(", ":CutsceneReport%(", ":WorldBuy%(", ":HubGift%(",
      ":HubTalk%(", ":HubClaim%(", ":HubDepart%(", ":HubMergeReady%(",
      ":HubStreamReceipt%(", ":HubPosition%(", ":HubCheck%(",
      ":ChooseBoon%(", ":RunClearClose%(", ":TalkLocalMessage%(", ":SeatUplinkMessage%(",
      ":ExitVote%(", ":Talk%(",
    } },
    { file = "src/hack/exit_door.lua", forbidden = {
      "SeatNav%.methods", "self:ExitVote%(",
    } },
    { file = "src/hack/flashback.lua", forbidden = {
      "SeatNav%.methods", "self:SeatNavScatter%(",
    } },
    { file = "src/hack/seat_bind.lua", forbidden = {
      "SeatNav%.methods",
    } },
    { file = "src/hack/seat_use.lua", forbidden = {
      "self:ExitVote%(",
    } },
    { file = "src/hack/seat_world.lua", forbidden = {
      "SeatNav%.methods",
    } },
    { file = "src/client/agent_bridge.lua", forbidden = {
      "client:exitVote%(", "client:talk%(", "client:cutscene%(",
      "client:cutsceneSkip%(", "client:talkAdvance%(", "client:talkVote%(", "client:talkChoose%(",
      "client:chooseBoon%(", "client:closeRunClear%(", "client:runClearClose%(",
      "MpApi%.newClientGateway",
    } },
    { file = "src/client/bridge_io.lua", forbidden = {
      "client:exitVote%(", "client:talk%(", "client:cutscene%(",
      "client:chooseBoon%(", "client:closeRunClear%(", "MpApi%.newClientGateway",
    } },
    { file = "src/client/bridge_ui.lua", forbidden = {
      "client:exitVote%(", "client:talk%(", "client:cutscene%(",
      "client:chooseBoon%(", "client:closeRunClear%(", "MpApi%.newClientGateway",
    } },
    { file = "src/client/bridge_observe.lua", forbidden = {
      "client:exitVote%(", "client:talk%(", "client:cutscene%(",
      "client:chooseBoon%(", "client:closeRunClear%(", "MpApi%.newClientGateway",
    } },
    { file = "src/client/guest.lua", forbidden = {
      "client:sendLocal%(",
    } },
    { file = "src/hack/run_clear.lua", forbidden = {
      "self:RunClearClose%(",
    } },
    { file = "src/hack/stock_reward.lua", forbidden = {
      "Reward%.choose%(game, seat, arg%)",
    } },
    { file = "src/hack/menu.lua", forbidden = {
      "game:ClaimBoon%(",
    } },
    { file = "src/client/connection.lua", forbidden = {
      "view%.exitVote%s*=%s*function", "view%.talk%s*=%s*function", "view%.cutscene%s*=%s*function",
      "view%.chooseBoon%s*=%s*function", "view%.closeRunClear%s*=%s*function",
      "hub%.send%s*=%s*function",
    } },
  }
  local violations = {}
  for _, item in ipairs(checks) do
    local src = readSource(item.file)
    for _, pat in ipairs(item.forbidden) do
      if src:find(pat) then
        violations[#violations + 1] = item.file .. " matched forbidden bypass pattern " .. pat
      end
    end
  end
  eq(#violations, 0, "MpApi bypass violations:\n  " .. table.concat(violations, "\n  "))

  -- F-R3-3 & Round 5 B1: Real Client + recording transport — valid messages pass,
  -- cross-operation forgery (e.g. { t = "leave" }) is refused on EVERY client
  -- gateway entry with 0 frames sent on transport!
  local sentFrames = {}
  local realClient = setmetatable({
    playerId = 2,
    transport = {
      closed = false,
      send = function(_, kind, msg)
        sentFrames[#sentFrames + 1] = { kind = kind, t = type(msg) == "table" and msg.t or nil }
        return true
      end,
      flush = function() end,
    },
  }, Connection)
  local cBucket = Fallback.newBucket()
  local cgw = MpApi.newClientGateway(function() return realClient, true end, cBucket)

  -- Valid per-operation messages succeed:
  eq(cgw.hubReceipt({ t = "hubAck", v = 1 }), true)
  eq(cgw.hubPos({ t = "hubPos", map = "Hub_Main", x = 1, y = 2 }), true)
  eq(cgw.hubCheck({ t = "hubCheck", tick = 1, id = 1 }), true)
  eq(cgw.hubMergeReady({ t = "hubMergeReady", id = 1 }), true)
  eq(cgw.talkLocal({ t = "talkDone", id = 1 }), true)
  eq(cgw.seatUplink({ t = "seatCommit", v = 1 }), true)
  eq(#sentFrames, 6)

  -- Cross-operation { t = "leave" } and mismatched types are ALL rejected (0 transport sends!):
  local beforeBad = #sentFrames
  local badCases = {
    { cgw.hubMergeReady, { t = "leave" }, "hubMergeReady(leave)" },
    { cgw.talkLocal, { t = "leave" }, "talkLocal(leave)" },
    { cgw.seatUplink, { t = "leave" }, "seatUplink(leave)" },
    { cgw.hubReceipt, { t = "leave" }, "hubReceipt(leave)" },
    { cgw.hubPos, { t = "leave" }, "hubPos(leave)" },
    { cgw.hubCheck, { t = "leave" }, "hubCheck(leave)" },
    { cgw.hubReceipt, { t = "hubPos" }, "hubReceipt(hubPos)" },
    { cgw.hubPos, { t = "hubAck" }, "hubPos(hubAck)" },
    { cgw.hubCheck, { t = "bogus" }, "hubCheck(bogus)" },
    { cgw.talkLocal, "not_a_table", "talkLocal(string)" },
  }
  for _, bc in ipairs(badCases) do
    local r, err = bc[1](bc[2])
    eq(r, nil, bc[3] .. " must be refused")
    ok(type(err) == "string" and #err > 0, bc[3] .. " must return explicit error")
  end
  eq(#sentFrames, beforeBad, "Round 5 B1: ZERO cross-operation frames sent on real Client transport!")
  eq(Fallback.count(cBucket, "mp_api_invalid_message"), #badCases)
end)

-- ---------------------------------------------------------------------------
-- 3. A1, S2 & F3: Retail StartRoom Sandbox + Decoupled Pure-Visual Projection
-- ---------------------------------------------------------------------------

test("3. A1, S2 & F3: Gate.startRoom invokes retail StartRoom in sandbox, performs 0 visual calls, and projects visuals read-only", function()
  local function buildGame(withRetailStartRoom)
    local calls = {}
    local heroPos = { x = 0, y = 0 }
    local g
    g = {
      CurrentRun = { CurrentRoom = { Name = "F_Combat01", HeroStartPoint = 9001 }, RoomsEntered = { F_Combat01 = 1 }, BiomesReached = {} },
      GameState = { RoomsEntered = { F_Combat01 = 5 }, BiomeVisits = {} },
      RoomData = { F_Combat01 = { Name = "F_Combat01", ZoomFraction = 0.85, CameraClamps = { 1, 2 } } },
      MapState = { CombatUIHide = { H2T = true } },
      SessionState = {},
      SetupHeroObject = function()
        calls[#calls + 1] = "SetupHeroObject"
        g.CurrentRun.Hero = { ObjectId = 40000, Health = 100, Weapons = {} }
        return g.CurrentRun.Hero
      end,
      SwitchActiveUnit = function() calls[#calls + 1] = "SwitchActiveUnit" end,
      SetPlayerInvulnerable = function() calls[#calls + 1] = "SetPlayerInvulnerable" end,
      DisableRoomTraps = function() calls[#calls + 1] = "DisableRoomTraps" end,
      Teleport = function(args)
        calls[#calls + 1] = "Teleport"
        if args.OffsetX then heroPos.x, heroPos.y = args.OffsetX, args.OffsetY
        elseif args.DestinationId then heroPos.dest = args.DestinationId end
      end,
      SetupPreActivatedEnemies = function() calls[#calls + 1] = "FORBIDDEN:SetupPreActivatedEnemies" end,
      StartEncounter = function() calls[#calls + 1] = "FORBIDDEN:StartEncounter" end,
      SetupRoomArt = function() calls[#calls + 1] = "SetupRoomArt" end,
      SetConfigOption = function() calls[#calls + 1] = "SetConfigOption" end,
      SetCameraClamp = function() calls[#calls + 1] = "SetCameraClamp" end,
      LockCamera = function() calls[#calls + 1] = "LockCamera" end,
      AdjustZoom = function() calls[#calls + 1] = "AdjustZoom" end,
      ShowCombatUI = function() calls[#calls + 1] = "ShowCombatUI" end,
      FadeOut = function() calls[#calls + 1] = "FadeOut" end,
      FadeIn = function(args) calls[#calls + 1] = "FadeIn:" .. tostring(args and args.Duration) end,
    }
    if withRetailStartRoom then
      g.StartRoom = function(run, room)
        calls[#calls + 1] = "RetailStartRoom"
        g.GameState.RoomsEntered[room.Name] = (g.GameState.RoomsEntered[room.Name] or 0) + 1
        g.SetupHeroObject(room, true)
        g.SwitchActiveUnit({ Id = run.Hero.ObjectId })
        g.SetupPreActivatedEnemies(room)
        g.DisableRoomTraps()
        g.FadeOut({ Duration = 0 })
        g.SetupRoomArt(run, room)
        g.StartEncounter(run, room)
      end
    end
    return g, calls, heroPos
  end

  -- Case A: retail StartRoom present -> invoked directly inside D040 sandbox, 0 visual calls in Phase 1.
  local gRet, callsRet, posRet = buildGame(true)
  local stRet = Gate.new()
  stRet.followSpawn = { x = 120, y = 340, source = "own_hero" }
  Gate.startRoom(stRet, gRet, gRet.CurrentRun, gRet.CurrentRun.CurrentRoom)
  eq(stRet.lastStartPath, "retail_start_room", "executed retail StartRoom directly")
  eq(gRet.CurrentRun.CurrentRoom.H2TGuestStarted, true)
  eq(gRet.GameState.RoomsEntered.F_Combat01, 5, "D040: persistent RoomsEntered restored untouched")
  eq(next(gRet.MapState.CombatUIHide), nil, "CombatUIHide cleared in Phase 1 state init")
  eq(posRet.x, 120); eq(posRet.y, 340)
  local sawRetail, sawForbidden, sawVisualInPhase1 = false, false, false
  for _, c in ipairs(callsRet) do
    if c == "RetailStartRoom" then sawRetail = true end
    if c:sub(1, 10) == "FORBIDDEN:" then sawForbidden = true end
    if c == "FadeOut" or c == "SetupRoomArt" or c == "ShowCombatUI" or c:sub(1, 6) == "FadeIn" then
      sawVisualInPhase1 = true
    end
  end
  eq(sawRetail, true, "retail StartRoom actually ran")
  eq(sawForbidden, false, "forbidden gameplay/spawn calls sunk by sandbox")
  eq(sawVisualInPhase1, false, "Phase 1 Gate.startRoom executes 0 visual calls")

  -- Phase 2: independent pure-visual projection runs once when skipVisuals ~= true.
  eq(Gate.projectRoomVisuals(stRet, gRet), true, "Phase 2 projects visuals once")
  eq(Gate.projectRoomVisuals(stRet, gRet), false, "Phase 2 is idempotent per startRoom seq")
  local sawSetupArt, sawFadeIn0, sawFadeOut = false, false, false
  for _, c in ipairs(callsRet) do
    if c == "SetupRoomArt" then sawSetupArt = true end
    if c == "FadeIn:0.0" or c == "FadeIn:0" then sawFadeIn0 = true end
    if c == "FadeOut" then sawFadeOut = true end
  end
  eq(sawSetupArt, true, "Phase 2 runs SetupRoomArt")
  eq(sawFadeIn0, true, "Phase 2 runs atomic FadeIn(0)")
  eq(sawFadeOut, false, "zero FadeOut ever called")

  -- Case B: skipVisuals=true produces identical state with zero visual calls.
  local gHead, callsHead = buildGame(true)
  local stHead = Gate.new()
  stHead.skipVisuals = true
  stHead.followSpawn = { x = 120, y = 340, source = "own_hero" }
  Gate.startRoom(stHead, gHead, gHead.CurrentRun, gHead.CurrentRun.CurrentRoom)
  eq(Gate.projectRoomVisuals(stHead, gHead), false)
  eq(gHead.CurrentRun.CurrentRoom.H2TGuestStarted, true)
  for _, c in ipairs(callsHead) do
    ok(c ~= "SetupRoomArt" and c:sub(1, 6) ~= "FadeIn", "headless skips all visual calls")
  end

  -- Case C: missing retail StartRoom + missing own_hero coords both record explicit fallbacks.
  local gFb, _, posFb = buildGame(false)
  local stFb = Gate.new()
  Gate.startRoom(stFb, gFb, gFb.CurrentRun, gFb.CurrentRun.CurrentRoom)
  eq(stFb.lastStartPath, "fallback_minimal")
  eq(stFb.lastSpawnSource, "room_hero_start_point")
  eq(posFb.dest, 9001)
  eq(Fallback.count(stFb.fallbacks, "guest_start_room_retail_missing"), 1)
  eq(Fallback.count(stFb.fallbacks, "guest_start_spawn_room_hero_start_point"), 1)
  local statusLines = {}
  GateStatus.lines(stFb, { CurrentRun = { CurrentRoom = { Name = "F_Combat01" } } }, statusLines)
  local joined = table.concat(statusLines, "\n")
  ok(joined:find("spawnSource=room_hero_start_point", 1, true) ~= nil, "status exposes spawnSource")
  ok(joined:find("gateFallbacks total=2", 1, true) ~= nil, "status exposes gateFallbacks")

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

  -- P-A1 Regression (F-1 / F-2 / F-R3-2): nested SetupHeroObject preserves HeroHasTrait /
  -- ApplyTraitSetupFunctions / HeroData.SetupEvents (no GodModeTrait stacking!) while
  -- outer StartRoom mutations (EnteredBiomes, BiomeVisitOrder, RunOverrides,
  -- CheckAutoObjectiveSets, CheckInspectPoints, ReduceTraitUses, AllEncountersCompleted,
  -- ForceNextRoom, deep Nested.Inner.x, pairs(CurrentRun)) are 100% isolated with zero leak.
  local godModeAdds, traitSetupCalls, heroSetupEvents, autoObjCalls, inspectCalls, inspectActivates, reduceUsesCalls = 0, 0, 0, 0, 0, 0, 0
  local pairsSeenKeys = 0
  local sawFirstRoom, sawFlagFalse, sawIpairsCount, sawInsertedLen = nil, nil, 0, 0
  local heroSetupList = { { FunctionName = "HeroSetupFn" } }
  local gPA1
  gPA1 = {
    HeroData = { SetupEvents = heroSetupList },
    GameState = { EasyModeEnabled = true, RoomsEntered = { F_Combat01 = 2 }, BiomeVisits = { F = 1 } },
    SessionState = {},
    MapState = { InspectPoints = {} },
    RoomData = { F_Combat01 = { Name = "F_Combat01" } },
    ForceNextRoom = "F_KeepMe",
    ForceNextEncounter = "Enc_KeepMe",
    CurrentRun = {
      Hero = { ObjectId = 40000, Health = 100, Traits = {}, Weapons = {} },
      CurrentRoom = {
        Name = "F_Combat01",
        RoomSetName = "F",
        HeroStartPoint = 9001,
        AllEncountersCompleted = false,
        RunOverrides = { LeakedFlag = true },
        Encounters = { { StartTime = 77 }, { StartTime = 0, UsePreviousStartTime = true } },
      },
      EnteredBiomes = 1,
      BiomeVisitOrder = { "F" },
      RoomHistory = { { Name = "F_Combat00" } },
      FlagFalse = false,
      Items = { { x = 1 }, { x = 2 } },
      RoomsEntered = { F_Combat01 = 1 },
      BiomesReached = { F = true },
      Nested = { Inner = { x = 1 } },
    },
    HeroHasTrait = function(name)
      for _, tr in ipairs(gPA1.CurrentRun.Hero.Traits) do
        if tr.Name == name then return true end
      end
      return false
    end,
    AddTraitToHero = function(args)
      godModeAdds = godModeAdds + 1
      table.insert(gPA1.CurrentRun.Hero.Traits, { Name = args.TraitData.Name })
    end,
    ApplyTraitSetupFunctions = function() traitSetupCalls = traitSetupCalls + 1 end,
    ReduceTraitUses = function() reduceUsesCalls = reduceUsesCalls + 1 end,
    RunEventsGeneric = function(events, source)
      if events == heroSetupList and source == gPA1.CurrentRun.Hero then
        heroSetupEvents = heroSetupEvents + 1
      else
        error("non-hero RunEventsGeneric must not pass!")
      end
    end,
    IncrementTableValue = function(tbl, key) tbl[key] = (tbl[key] or 0) + 1 end,
    OverwriteTableKeys = function(dst, src) for k, v in pairs(src or {}) do dst[k] = v end end,
    CheckAutoObjectiveSets = function() autoObjCalls = autoObjCalls + 1 end,
    SetupInspectPoint = function(id) gPA1.MapState.InspectPoints[id] = true; inspectActivates = inspectActivates + 1 end,
    CheckInspectPoints = function() inspectCalls = inspectCalls + 1; gPA1.SetupInspectPoint(888) end,
    SetupHeroObject = function()
      -- Exact RoomLogic.lua:1647-1750 order inside SetupHeroObject:
      if gPA1.GameState.EasyModeEnabled and not gPA1.HeroHasTrait("GodModeTrait") then
        gPA1.AddTraitToHero({ TraitData = { Name = "GodModeTrait" } })
      end
      gPA1.ApplyTraitSetupFunctions(gPA1.CurrentRun.Hero)
      gPA1.RunEventsGeneric(gPA1.HeroData.SetupEvents, gPA1.CurrentRun.Hero)
      return gPA1.CurrentRun.Hero
    end,
    SwitchActiveUnit = function() end,
    DisableRoomTraps = function() end,
    SetPlayerInvulnerable = function() end,
    StartRoom = function(currentRun, currentRoom)
      -- Exact RoomLogic.lua:1077,1104-1105,1243-1337 side effects:
      gPA1.OverwriteTableKeys(currentRun, currentRoom.RunOverrides)
      gPA1.ForceNextRoom = nil
      gPA1.ForceNextEncounter = nil
      currentRoom.AllEncountersCompleted = true
      -- Exact RoomLogic.lua:1320-1329 multi-encounter mutation on room.Encounters[2].StartTime:
      if type(currentRoom.Encounters) == "table" and currentRoom.Encounters[1] and currentRoom.Encounters[2] then
        currentRoom.Encounters[2].StartTime = currentRoom.Encounters[1].StartTime
      end
      currentRun.Nested.Inner.x = 99
      -- Round 5 A1 Lua 5.2 checks: next(RoomHistory), false fields, ipairs, #, table.insert
      sawFirstRoom = (next(currentRun.RoomHistory) == nil)
      sawFlagFalse = currentRun.FlagFalse
      sawIpairsCount = 0
      for _ in ipairs(currentRun.Items) do sawIpairsCount = sawIpairsCount + 1 end
      table.insert(currentRun.Items, { x = 3 })
      currentRun.Items[1].x = 99
      sawInsertedLen = #currentRun.Items
      pairsSeenKeys = 0
      for _ in pairs(currentRun) do pairsSeenKeys = pairsSeenKeys + 1 end
      gPA1.SetupHeroObject(currentRoom, sawFirstRoom)
      gPA1.SwitchActiveUnit({ Id = currentRun.Hero.ObjectId })
      gPA1.ReduceTraitUses({ Name = "KeepsakeTrait" })
      gPA1.IncrementTableValue(currentRun, "EnteredBiomes")
      table.insert(currentRun.BiomeVisitOrder, "G")
      gPA1.CheckAutoObjectiveSets(currentRun, currentRoom)
      gPA1.CheckInspectPoints(currentRun, currentRoom)
      gPA1.RunEventsGeneric({ { FunctionName = "RoomEventForbidden" } }, currentRoom)
    end,
  }
  local stPA1 = Gate.new()
  Gate.install(stPA1, gPA1, "RoomLogic.lua")
  -- Run StartRoom TWICE consecutively:
  gPA1.StartRoom(gPA1.CurrentRun, gPA1.CurrentRun.CurrentRoom)
  gPA1.StartRoom(gPA1.CurrentRun, gPA1.CurrentRun.CurrentRoom)
  eq(godModeAdds, 1, "F-1: GodModeTrait added ONCE, never stacked across rooms")
  eq(#gPA1.CurrentRun.Hero.Traits, 1, "F-1: exactly 1 GodModeTrait on hero")
  eq(traitSetupCalls, 2, "F-1: ApplyTraitSetupFunctions ran inside SetupHeroObject each room")
  eq(heroSetupEvents, 2, "F-1: HeroData.SetupEvents ran inside SetupHeroObject each room")
  eq(gPA1.CurrentRun.EnteredBiomes, 1, "F-2: CurrentRun.EnteredBiomes zero leak")
  eq(#gPA1.CurrentRun.BiomeVisitOrder, 1, "F-2: CurrentRun.BiomeVisitOrder zero leak")
  eq(gPA1.CurrentRun.LeakedFlag, nil, "F-2: RunOverrides zero leak into real CurrentRun")
  eq(gPA1.CurrentRun.Nested.Inner.x, 1, "F-R3-2: deep nested table write isolated with zero leak")
  eq(sawFirstRoom, false, "Round 5 A1: next(currentRun.RoomHistory) ~= nil (non-first room NOT misclassified!)")
  eq(sawFlagFalse, false, "Round 5 A1: false boolean field preserved (not nil)")
  eq(sawIpairsCount, 2, "Round 5 A1: ipairs iterates concrete nested array")
  eq(sawInsertedLen, 3, "Round 5 A1: table.insert + # works on nested array inside sandbox")
  eq(#gPA1.CurrentRun.Items, 2, "Round 5 A1: real CurrentRun.Items length untouched")
  eq(gPA1.CurrentRun.Items[1].x, 1, "Round 5 A1: real CurrentRun.Items[1].x untouched")
  ok(pairsSeenKeys >= 7, "F-R3-2: pairs iterates real keys on concrete cloned CurrentRun: " .. tostring(pairsSeenKeys))
  eq(reduceUsesCalls, 0, "F-R3-2: ReduceTraitUses blocked")
  eq(gPA1.CurrentRun.CurrentRoom.AllEncountersCompleted, false, "F-R3-2: room.AllEncountersCompleted restored")
  eq(gPA1.CurrentRun.CurrentRoom.Encounters[2].StartTime, 0, "Round 6 A1: room.Encounters[2].StartTime zero leak on normal exit")
  eq(gPA1.ForceNextRoom, "F_KeepMe", "F-R3-2: g.ForceNextRoom restored")
  eq(gPA1.ForceNextEncounter, "Enc_KeepMe", "F-R3-2: g.ForceNextEncounter restored")
  eq(autoObjCalls, 0, "F-2: CheckAutoObjectiveSets blocked")
  eq(inspectCalls, 0, "F-2: CheckInspectPoints blocked")
  eq(inspectActivates, 0, "F-2: SetupInspectPoint / Activate blocked")
  eq(next(gPA1.MapState.InspectPoints), nil, "F-2: MapState.InspectPoints untouched")

  -- Round 6 A1: room.Encounters[2].StartTime ALSO zero leak when StartRoom errors mid-way!
  local origStartRoomPA1 = gPA1.StartRoom
  Gate.uninstall(stPA1, gPA1)
  local prevBody = gPA1.StartRoom
  gPA1.StartRoom = function(currentRun, currentRoom)
    currentRoom.Encounters[2].StartTime = 999
    error("simulated_start_room_crash")
  end
  Gate.install(stPA1, gPA1, "RoomLogic.lua")
  gPA1.StartRoom(gPA1.CurrentRun, gPA1.CurrentRun.CurrentRoom)
  eq(gPA1.CurrentRun.CurrentRoom.Encounters[2].StartTime, 0, "Round 6 A1: room.Encounters[2].StartTime zero leak on error exit")
  Gate.uninstall(stPA1, gPA1)
  gPA1.StartRoom = prevBody

  -- Hub subset path explicitly records guest_start_room_hub_subset fallback.
  local gHubSub = buildGame(false)
  local stHubSub = Gate.new()
  Gate.startRoom(stHubSub, gHubSub, gHubSub.CurrentRun, gHubSub.CurrentRun.CurrentRoom, { Name = "Hub_Main" })
  eq(stHubSub.lastStartPath, "hub_transition")
  eq(Fallback.count(stHubSub.fallbacks, "guest_start_room_hub_subset"), 1)
end)

-- ---------------------------------------------------------------------------
-- 4. A2, S4 & Opus R4/R5 Regressions: TalkLocal.closeScreen Explicit Whitelist
-- ---------------------------------------------------------------------------

test("4. A2, S4 & R4/R5: TalkLocal.closeScreen never calls CloseScreen/CloseDialogScreen and never destroys SpeakerId/SourceId", function()
  eq(TalkLocal.CLOSE_WAIT, nil, "TalkLocal.CLOSE_WAIT removed")

  local destroyedSet, destroyedCount = {}, 0
  local closeStarted, closeFinished, removedBlock, showCombatCalls, modifySubCalls, threads, waits = 0, 0, 0, 0, 0, 0, 0
  local g = {
    PlayingTextLines = true,
    CurrentRun = { Hero = { UntargetableFlags = { PlayTextLines = true } } },
    ActiveScreens = {
      Dialog = {
        Name = "Dialog",
        -- R5 regression trap: gameplay unit ids ending in *Id MUST NEVER be destroyed!
        SpeakerId = 40000,
        SourceId = 583639,
        HeroId = 40000,
        ObjectId = 583639,
        -- Explicit NarrativeLogic.lua Dialog UI anchors that MUST be destroyed:
        PortraitId = 11,
        BackgroundId = 12,
        NameplateId = 13,
        ContextArtId = 17,
        ChoiceIds = { 14 },
        LeakedIds = { 15 },
        Components = { TextBox = { Id = 16 } },
      },
    },
    -- R4 regression trap: yielding CloseScreen / fabricated CloseDialogScreen must NEVER be invoked!
    CloseDialogScreen = function() error("CloseDialogScreen does not exist in retail Hades II!") end,
    CloseScreen = function() coroutine.yield() end,
    GetAllIds = function(comps)
      local out = {}
      for _, c in pairs(comps) do out[#out + 1] = c.Id end
      return out
    end,
    OnScreenCloseStarted = function() closeStarted = closeStarted + 1 end,
    Destroy = function(args)
      for _, id in ipairs(args.Ids or {}) do
        destroyedSet[id] = true
        destroyedCount = destroyedCount + 1
      end
    end,
    OnScreenCloseFinished = function() closeFinished = closeFinished + 1 end,
    RemoveInputBlock = function(args) if args.Name == "PlayTextLines" then removedBlock = removedBlock + 1 end end,
    ModifySubtitles = function(args) if type(args) == "table" and args.SuppressLyrics == false then modifySubCalls = modifySubCalls + 1 end end,
    ShowCombatUI = function(name) if name == "PlayTextLines" then showCombatCalls = showCombatCalls + 1 end end,
    thread = function() threads = threads + 1 end,
    wait = function() waits = waits + 1 end,
  }

  local st = TalkLocal.new()
  TalkLocal.closeScreen(st, g)
  -- State reset synchronously
  eq(g.ActiveScreens.Dialog, nil, "ActiveScreens.Dialog cleared synchronously")
  eq(g.PlayingTextLines, false, "PlayingTextLines reset synchronously")
  eq(g.CurrentRun.Hero.UntargetableFlags.PlayTextLines, nil)
  eq(removedBlock, 1)
  eq(modifySubCalls, 1, "A2: ModifySubtitles({ SuppressLyrics = false }) called per NarrativeLogic.lua:286")
  eq(showCombatCalls, 1)
  eq(threads, 0, "zero async threads")
  eq(waits, 0, "zero waits")
  -- R5: SpeakerId / SourceId / HeroId / ObjectId MUST NOT be destroyed!
  eq(destroyedSet[40000], nil, "R5: Hero/SpeakerId 40000 MUST NOT be destroyed")
  eq(destroyedSet[583639], nil, "R5: NPC SourceId 583639 MUST NOT be destroyed")
  -- All 7 explicit UI anchor ids destroyed
  for _, uiId in ipairs({ 11, 12, 13, 14, 15, 16, 17 }) do
    eq(destroyedSet[uiId], true, "UI anchor id " .. uiId .. " destroyed")
  end
  eq(destroyedCount, 7)
  eq(closeStarted, 1)
  eq(closeFinished, 1)
  eq(st.screenClosed, 1)
end)

-- ---------------------------------------------------------------------------
-- 5. A3, B2, M9 & Opus R1/R2/R3 Regressions: HubDepart & SeatNav Door Exclusion
-- ---------------------------------------------------------------------------

test("5. A3, B2, M9 & R1/R2/R3: verbatim DeathAreaSwitchRoom + SeatNav projects seeds out of door 421119 disk & records R1/R3 fallbacks", function()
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
  eq(calledArgs, origArgs, "door.OnUsedFunctionArgs passed verbatim")
  eq(origArgs.HeroStartPoint, 555001, "HeroStartPoint never overwritten")
  eq(useableOffCalls, 0, "zero UseableOff hacks")

  -- R2 regression (real DeathLoopData.lua door 421119: InteractDistance=420, InteractOffsetX=-205, InteractOffsetY=-165)
  -- Anchor sits INSIDE the return door trigger disk!
  local doorX, doorY = 2000, 1000
  local offX, offY = -205, -165
  local centerX, centerY = doorX + offX, doorY + offY -- (1795, 835)
  local triggerR = 420
  local clearance = Config.SCHEMA.seatNavAutoDoorClearance.default -- 48
  local exclR = triggerR + clearance -- 468
  rom.game = {
    CurrentHubRoom = { Name = "Hub_PreRun", HeroEndPoint = 777001 },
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
      if args.Id == 777001 then return { X = centerX + 700, Y = centerY + 100 } end
      if args.Id == 1001 then return { X = centerX + 100, Y = centerY + 50 } end
      return nil
    end,
    IsLocationBlocked = function() return false end,
  }
  local navGame = attachMethods({
    fallbacks = Fallback.newBucket(),
    location = function(_, id)
      local p = rom.game.GetLocation({ Id = id })
      if p then return p.X, p.Y end
    end,
    StockHero = function() return { ObjectId = 1001 } end,
  }, SeatNavPart)

  -- Anchor (centerX + 100, centerY + 50) is at distance ~111.8 <= 468 (DEEP INSIDE door 421119!).
  local solved, diag, dom = navGame:SeatNavScatter(
    { x = centerX + 100, y = centerY + 50 },
    { { id = 1, seat = 1 }, { id = 2, seat = 2 }, { id = 3, seat = 3 } },
    { cellSize = 48, maxRadius = 400, maxCells = 300, minSep = 96 }
  )
  eq(dom.seedProjected, true, "R2: seed projected out of return door disk")
  ok(#dom.cells > 0, "R2: non-empty domain expanded outside return door disk")
  eq(diag.degraded, false, "R2: scatter did NOT degrade into door disk")
  eq(Fallback.count(navGame.fallbacks, "auto_door_seed_projected"), 1)
  for i = 1, 3 do
    local d = math.sqrt((solved[i].x - centerX) ^ 2 + (solved[i].y - centerY) ^ 2)
    ok(d >= exclR - 1e-6, ("R2: seat %d landed inside door 421119 disk! d=%.1f < %.1f"):format(i, d, exclR))
    for j = i + 1, 3 do
      local sep = math.sqrt((solved[i].x - solved[j].x) ^ 2 + (solved[i].y - solved[j].y) ^ 2)
      ok(sep >= 48, ("R2: seats %d and %d overlapped (sep=%.1f)"):format(i, j, sep))
    end
  end

  -- R1 regression: door missing InteractDistance uses seatNavAutoDoorDefaultRadius (420) + records auto_door_radius_missing.
  rom.game.MapState.ActiveObstacles[421119].InteractDistance = nil
  rom.game.SessionState.MapLoads = 8
  local domR1 = navGame:SeatNavDomain({ x = centerX + 600, y = centerY }, { cellSize = 48, maxRadius = 350, maxCells = 200 })
  eq(Fallback.count(navGame.fallbacks, "auto_door_radius_missing"), 1)
  for _, c in ipairs(domR1.cells) do
    local d = math.sqrt((c.x - centerX) ^ 2 + (c.y - centerY) ^ 2)
    ok(d >= exclR - 1e-6, "R1: missing radius still enforces default 420+48 exclusion")
  end

  -- R3 regression: relative anchor explicitly records auto_door_relative_anchor instead of silently skipping.
  navGame:SeatNavDomain({ id = 1001, x = 0, y = 0, relative = true }, { cellSize = 48 })
  eq(Fallback.count(navGame.fallbacks, "auto_door_relative_anchor"), 1)

  -- R2d & F-R3-4 regression: when every outside-disk candidate is walled off,
  -- NEVER project into a wall AND mark inside-disk fallback points blocked=true /
  -- insideAutoDoor=true so callers skip teleporting into walls OR door disks!
  rom.game.MapState.ActiveObstacles[421119].InteractDistance = triggerR
  rom.game.SessionState.MapLoads = 9
  local function allOutsideWall(px, py)
    local d = math.sqrt((px - centerX) ^ 2 + (py - centerY) ^ 2)
    return d >= exclR - 1e-6 -- everything outside the door disk is solid wall
  end
  local solvedR2d, diagR2d, domR2d = navGame:SeatNavScatter(
    { x = centerX + 40, y = centerY + 20 },
    { { id = 1, seat = 1 }, { id = 2, seat = 2 } },
    { cellSize = 48, maxRadius = 300, maxCells = 200, isBlocked = allOutsideWall }
  )
  eq(domR2d.projectionBlocked, true, "R2d: projectionBlocked flagged when all outside-disk points are walled")
  eq(diagR2d.projectionBlocked, true, "R2d: diagnostic exposes projectionBlocked")
  eq(Fallback.count(navGame.fallbacks, "auto_door_projection_blocked"), 1)
  local blockedPts, insideDisk = 0, 0
  for i = 1, #solvedR2d do
    local pt = solvedR2d[i]
    eq(pt.blocked, true, "F-R3-4: inside-door fallback point marked blocked=true")
    eq(pt.insideAutoDoor, true, "F-R3-4: inside-door fallback point marked insideAutoDoor=true")
    if not pt.blocked then
      if allOutsideWall(pt.x, pt.y) then blockedPts = blockedPts + 1 end
      local d = math.sqrt((pt.x - centerX) ^ 2 + (pt.y - centerY) ^ 2)
      if d < exclR - 1e-6 then insideDisk = insideDisk + 1 end
    end
  end
  eq(blockedPts, 0, "R2d: ZERO unblocked seats projected into walls")
  eq(insideDisk, 0, "F-R3-4: ZERO unblocked seats placed inside AutoActivate door disk")

  -- When even the original anchor is inside a wall, result carries blocked = true so callers skip teleport.
  rom.game.SessionState.MapLoads = 10
  local solvedAllBlk = navGame:SeatNavScatter(
    { x = centerX + 40, y = centerY + 20 },
    { { id = 1, seat = 1 } },
    { cellSize = 48, isBlocked = function() return true end }
  )
  eq(solvedAllBlk[1].blocked, true, "R2d: all-blocked anchor marks result.blocked=true")

  -- Round 5 B2: GuestSpawnPoint real door 421119 geometry (all 4 paths):
  --   1) outside-disk walled off -> returns nil & records guest_spawn_point_blocked (never spawns inside 421119!)
  --   2) stale joining.spawnMarker inside door 421119 -> released, never reused!
  --   3) missing hero coordinates -> returns nil cleanly
  --   4) outside-disk walkable -> spawns marker cleanly OUTSIDE door 421119 disk (dist >= exclR)!
  local nextMarkerId = 6000
  local markers = {}
  local heroLoc = { X = centerX + 100, Y = centerY + 50 } -- 111.8px from door 421119 center (inside 420px disk!)
  local wallOutside = true
  rom.game.SessionState.MapLoads = 11
  rom.game.CurrentRun = { CurrentRoom = { Name = "Hub_PreRun" }, Hero = { ObjectId = 1001 } }
  rom.game.GetLocation = function(args)
    if args.Id == 421119 then return { X = doorX, Y = doorY } end
    if args.Id == 777001 then return { X = centerX + 700, Y = centerY + 100 } end
    if args.Id == 1001 then return heroLoc end
    return markers[args.Id]
  end
  rom.game.IdExists = function(args)
    return args.Id == 1001 or markers[args.Id] ~= nil
  end
  rom.game.GetName = function(args) return markers[args.Id] and "InvisibleTarget" or "Hero" end
  rom.game.SpawnObstacle = function(args)
    nextMarkerId = nextMarkerId + 1
    markers[nextMarkerId] = { X = args.LocationX, Y = args.LocationY }
    return nextMarkerId
  end
  rom.game.Destroy = function(args) markers[args.Id] = nil end
  rom.game.IsLocationBlocked = function(args)
    local px, py
    if args.Id == 1001 and heroLoc then
      px, py = heroLoc.X + (args.OffsetX or 0), heroLoc.Y + (args.OffsetY or 0)
    elseif markers[args.Id] then
      px, py = markers[args.Id].X, markers[args.Id].Y
    else
      return true
    end
    if wallOutside then
      return math.sqrt((px - centerX) ^ 2 + (py - centerY) ^ 2) >= exclR - 1e-6
    end
    return false
  end
  local bindGame = attachMethods({
    fallbacks = Fallback.newBucket(),
    guestInputs = {},
    ActiveRoom = function(_, g) return g.CurrentHubRoom or (g.CurrentRun and g.CurrentRun.CurrentRoom) end,
    location = function(_, id)
      local p = rom.game.GetLocation({ Id = id })
      if p then return p.X, p.Y end
    end,
    StockHero = function() return { ObjectId = 1001 } end,
  }, SeatNavPart)
  attachMethods(bindGame, SeatBindPart)

  -- Path 1: outside-disk walled off -> GuestSpawnPoint returns nil (never places inside 421119 disk)
  local j1 = { seatId = 2 }
  eq(bindGame:GuestSpawnPoint(1001, j1), nil, "Round 5 B2: walled-off door 421119 refuses spawn inside disk")
  eq(j1.spawnMarker, nil)
  eq(Fallback.count(bindGame.fallbacks, "guest_spawn_point_blocked"), 1)

  -- Path 2: stale joining.spawnMarker inside door 421119 -> released, NOT reused!
  markers[5999] = { X = centerX + 80, Y = centerY + 30 }
  local j2 = { seatId = 2, spawnMarker = 5999, room = rom.game.CurrentHubRoom, load = 11 }
  eq(bindGame:GuestSpawnPoint(1001, j2), nil, "Round 5 B2: stale marker inside door disk released, not reused")
  eq(j2.spawnMarker, nil, "Round 5 B2: stale marker reference cleared")
  eq(markers[5999], nil, "Round 5 B2: stale marker destroyed")

  -- Path 3: missing hero coordinates -> returns nil cleanly
  local savedHeroLoc = heroLoc
  heroLoc = nil
  eq(bindGame:GuestSpawnPoint(1001, { seatId = 2 }), nil, "Round 5 B2: missing hero coords returns nil")
  heroLoc = savedHeroLoc

  -- Path 4: outside-disk walkable -> places spawn marker cleanly OUTSIDE door 421119 disk!
  wallOutside = false
  rom.game.SessionState.MapLoads = 12
  local j4 = { seatId = 2 }
  local m4 = bindGame:GuestSpawnPoint(1001, j4)
  ok(type(m4) == "number" and markers[m4] ~= nil, "Round 5 B2: walkable outside-disk spawns marker")
  local d4 = math.sqrt((markers[m4].X - centerX) ^ 2 + (markers[m4].Y - centerY) ^ 2)
  ok(d4 >= exclR - 1e-6, ("Round 5 B2: marker outside door 421119 disk (d=%.1f >= %.1f)"):format(d4, exclR))

  -- Round 6 B2: Active AutoActivate door 421119 exists, but GetLocation(421119) returns nil!
  -- Must refuse unverified spawn marker (binding caller receives 0), release any stale marker,
  -- record auto_door_location_missing + guest_spawn_point_unverified_auto_door, and recover on
  -- the very next call once GetLocation(421119) returns valid coordinates!
  local doorLocVisible = false
  rom.game.GetLocation = function(args)
    if args.Id == 421119 then
      return doorLocVisible and { X = doorX, Y = doorY } or nil
    end
    if args.Id == 777001 then return { X = centerX + 700, Y = centerY + 100 } end
    if args.Id == 1001 then return heroLoc end
    return markers[args.Id]
  end
  rom.game.SessionState.MapLoads = 13
  markers[6999] = { X = centerX + 50, Y = centerY + 20 }
  local jUnv = { seatId = 2, spawnMarker = 6999, room = rom.game.CurrentHubRoom, load = 13 }
  local unvMarker = bindGame:GuestSpawnPoint(1001, jUnv)
  eq(unvMarker, nil, "Round 6 B2: missing AutoActivate door location refuses unverified spawn marker")
  eq(unvMarker or 0, 0, "Round 6 B2: binding caller passes 0 to h2t_guest_owner while door unverified")
  eq(jUnv.spawnMarker, nil, "Round 6 B2: stale marker cleared while door unverified")
  eq(markers[6999], nil, "Round 6 B2: stale marker destroyed while door unverified")
  ok(Fallback.count(bindGame.fallbacks, "auto_door_location_missing") >= 1, "Round 6 B2: auto_door_location_missing recorded")
  eq(Fallback.count(bindGame.fallbacks, "guest_spawn_point_unverified_auto_door"), 1, "Round 6 B2: guest_spawn_point_unverified_auto_door recorded")

  -- Restore GetLocation(421119) on the next frame (same MapLoads!) -> immediately recovers with valid outside-disk marker!
  doorLocVisible = true
  local recoveredMarker = bindGame:GuestSpawnPoint(1001, jUnv)
  ok(type(recoveredMarker) == "number" and markers[recoveredMarker] ~= nil, "Round 6 B2: recovers valid marker once door coords appear")
  local dRec = math.sqrt((markers[recoveredMarker].X - centerX) ^ 2 + (markers[recoveredMarker].Y - centerY) ^ 2)
  ok(dRec >= exclR - 1e-6, ("Round 6 B2: recovered marker strictly outside door 421119 disk (d=%.1f >= %.1f)"):format(dRec, exclR))

  -- Round 7 R6-3: SeatNavResolveOverlap(teleport=true) AND AlignSeatsToRoomEntrance MUST refuse
  -- ALL moves/teleports (moved==0, teleports==0, moves==0) while door 421119 coords are missing,
  -- and recover cleanly outside door 421119 disk once GetLocation(421119) returns valid coordinates!
  local seatPos = {
    [1001] = { X = centerX + 100, Y = centerY + 50 },
    [1002] = { X = centerX + 105, Y = centerY + 52 },
  }
  local tpCount, moveCount = 0, 0
  doorLocVisible = false
  rom.game.SessionState.MapLoads = 14
  rom.game.GetLocation = function(args)
    if args.Id == 421119 then
      return doorLocVisible and { X = doorX, Y = doorY } or nil
    end
    if args.Id == 777001 then return { X = centerX + 700, Y = centerY + 100 } end
    return seatPos[args.Id]
  end
  rom.game.IdExists = function(args) return seatPos[args.Id] ~= nil end
  rom.game.Teleport = function(args)
    tpCount = tpCount + 1
    if seatPos[args.Id] and args.OffsetX and args.OffsetY then
      seatPos[args.Id] = { X = args.OffsetX, Y = args.OffsetY }
    end
  end
  rom.game.Move = function() moveCount = moveCount + 1 end
  rom.game.IsLocationBlocked = function() return false end

  local alignSession = Session.new("serve", 2)
  assert(Session.join(alignSession, "P1", 1))
  assert(Session.join(alignSession, "P2", 2))
  local alignGame = attachMethods({
    session = alignSession,
    fallbacks = Fallback.newBucket(),
    ActiveRoom = function(_, g) return g.CurrentHubRoom or (g.CurrentRun and g.CurrentRun.CurrentRoom) end,
    StockSeat = function() return 1 end,
    StockHero = function() return { ObjectId = 1001 } end,
    OnlineSeats = function() return { 1, 2 } end,
    SeatHero = function(_, s) return s == 1 and { ObjectId = 1001 } or { ObjectId = 1002 } end,
    BindHero = function(_, s) return s == 1 and 1001 or 1002 end,
    location = function(_, id)
      local p = rom.game.GetLocation({ Id = id })
      if p then return p.X, p.Y end
    end,
  }, SeatNavPart)
  attachMethods(alignGame, SeatBindPart)
  alignGame.BindHero = function(_, s) return s == 1 and 1001 or 1002 end
  alignGame.SeatHero = function(_, s) return s == 1 and { ObjectId = 1001 } or { ObjectId = 1002 } end

  -- (a) Door 421119 location missing -> SeatNavResolveOverlap(teleport=true) does 0 moves / 0 teleports!
  local movedOvl, _, diagOvl = alignGame:SeatNavResolveOverlap(
    { id = 1001, x = seatPos[1001].X, y = seatPos[1001].Y },
    { 1, 2 },
    { teleport = true, force = true }
  )
  eq(movedOvl, 0, "Round 7 R6-3: SeatNavResolveOverlap moved==0 when AutoActivate door unverified")
  eq(diagOvl.autoDoorUnverified, true, "Round 7 R6-3: diag.autoDoorUnverified==true")
  eq(tpCount, 0, "Round 7 R6-3: SeatNavResolveOverlap issued 0 teleports")
  eq(moveCount, 0, "Round 7 R6-3: SeatNavResolveOverlap issued 0 moves")
  ok(Fallback.count(alignGame.fallbacks, "seat_nav_overlap_unverified_auto_door") >= 1)

  -- (b) Door 421119 location missing -> AlignSeatsToRoomEntrance does 0 moves / 0 teleports!
  local movedAlign = alignGame:AlignSeatsToRoomEntrance(rom.game.CurrentHubRoom)
  eq(movedAlign, 0, "Round 7 R6-3: AlignSeatsToRoomEntrance moved==0 when AutoActivate door unverified")
  eq(tpCount, 0, "Round 7 R6-3: AlignSeatsToRoomEntrance issued 0 teleports")
  eq(moveCount, 0, "Round 7 R6-3: AlignSeatsToRoomEntrance issued 0 moves")

  -- (c) Restore door 421119 coordinates (same MapLoads!) -> overlap scatter recovers outside door 421119 disk!
  doorLocVisible = true
  local movedRec = alignGame:SeatNavResolveOverlap(
    { id = 1001, x = seatPos[1001].X, y = seatPos[1001].Y },
    { 1, 2 },
    { teleport = true, force = true }
  )
  ok(movedRec >= 1 and tpCount >= 1, "Round 7 R6-3: recovers overlap scatter once door coords appear")
  for _, uid in ipairs({ 1001, 1002 }) do
    local d = math.sqrt((seatPos[uid].X - centerX) ^ 2 + (seatPos[uid].Y - centerY) ^ 2)
    ok(d >= exclR - 1e-6, ("Round 7 R6-3: unit %d settled strictly outside door 421119 disk (d=%.1f >= %.1f)"):format(uid, d, exclR))
  end

  ok(navGame:SeatNavFallbackLine():find("seatNavFallbacks total=", 1, true) ~= nil, "SeatNavFallbackLine exposes fallback summary")
  rom = prevRom
end)

-- ---------------------------------------------------------------------------
-- 6. A4, F5 & X-8: BoonMenu & DialogueView Production Mock-UI Removal + Dedup
-- ---------------------------------------------------------------------------

test("6. A4, F5 & X-8: BoonMenu deduplicates missing native entry per offer and never draws mock UI", function()
  local createdObstacles = 0
  local gNoRetail = {
    CreateScreenObstacle = function() createdObstacles = createdObstacles + 1; return 999 end,
    CreateTextBox = function() createdObstacles = createdObstacles + 1 end,
    IdExists = function() return false end,
  }

  local bm = BoonMenu.new()
  local offer = { op = "boon", loot = "ZeusUpgrade", opts = { { n = "ZeusWeaponBoon" } } }
  -- X-8: calling BoonMenu.update 5 consecutive frames for the same offer counts ONCE, not 5 times!
  for _ = 1, 5 do
    BoonMenu.update(bm, gNoRetail, offer, function() end, 1)
  end
  eq(createdObstacles, 0, "BoonMenu draws zero mock obstacles")
  eq(bm.errors, 1, "X-8: deduplicated error count == 1 across 5 frames")
  eq(Fallback.count(bm.fallbacks, "boon_menu_native_entry_missing"), 1, "X-8: deduplicated fallback count == 1")
  local bmLines = {}
  BoonMenu.lines(bm, gNoRetail, bmLines)
  ok(table.concat(bmLines, "\n"):find("boonMenuFallbacks total=1", 1, true) ~= nil)

  BoonMenu.updateGrant(bm, gNoRetail, { seq = 1, n = "ZeusWeaponBoon", loot = "ZeusUpgrade" }, 40000, false)
  eq(createdObstacles, 0)
  eq(Fallback.count(bm.fallbacks, "boon_grant_presentation_missing"), 1)

  local dv = DialogueView.new()
  DialogueView.update(dv, gNoRetail, { id = 1, n = 1, key = "Line01", raw = "Hello", by = 1, k = "say" }, 1, 1.0, 1.0, {}, function() end)
  eq(createdObstacles, 0)
  eq(dv.errors, 1)
  eq(Fallback.count(dv.fallbacks, "dialogue_view_native_entry_missing"), 1)
  local dvLines = {}
  DialogueView.lines(dv, gNoRetail, dvLines)
  ok(table.concat(dvLines, "\n"):find("dialogueViewFallbacks total=1", 1, true) ~= nil)
end)

-- ---------------------------------------------------------------------------
-- 7. S1, X-2, X-5, X-7, F1 & F2: CutscenePlay Purity & Missing-Fn Semantics
-- ---------------------------------------------------------------------------

test("7. S1, X-2, X-5, X-7, F1 & F2: CutscenePlay holds zero input locks, zero global writes, Duration=0 resets, missing fn != completed", function()
  -- D137 MP-05: synthetic cut payloads without explicit `states` assume subscribed seat for CutscenePlay isolation tests.
  local _rawCutsceneUpdate = CutscenePlay.update
  local CutscenePlay = setmetatable({
    update = function(st, g, cut, seat, ...)
      if type(cut) == "table" and cut.states == nil and seat ~= nil then
        cut = setmetatable({ states = { [seat] = "watching" } }, { __index = cut })
      end
      return _rawCutsceneUpdate(st, g, cut, seat, ...)
    end,
  }, { __index = CutscenePlay })
  local cp = CutscenePlay.new()
  local speedWrites, moveLocks, combatLocks = 0, 0, 0
  local fadeDurs, colorDurs, bloomDurs, soundDurs = {}, {}, {}, {}
  local g = {
    CurrentRun = { Hero = { ObjectId = 40000 }, Cleared = false, ShrineBountiesCompleted = { A = true }, CurrentRoom = { RoomSetName = "F" } },
    GameState = { ReachedTrueEnding = false },
    RunIntroData = { { Header = "ExistingIntro" } },
    SetUnitProperty = function(a) if a.Property == "Speed" then speedWrites = speedWrites + 1 end end,
    TogglePlayerMove = function() moveLocks = moveLocks + 1 end,
    ToggleCombatControl = function() combatLocks = combatLocks + 1 end,
    FadeIn = function(a) fadeDurs[#fadeDurs + 1] = a and a.Duration end,
    AdjustColorGrading = function(a) colorDurs[#colorDurs + 1] = a and a.Duration end,
    AdjustFullscreenBloom = function(a) bloomDurs[#bloomDurs + 1] = a and a.Duration end,
    StopSound = function(a) soundDurs[#soundDurs + 1] = a and a.Duration end,
    LockCamera = function() end,
    FocusCamera = function() end,
    ShowCombatUI = function() end,
    RemoveInputBlock = function() end,
    thread = function(fn) fn() end,
  }

  -- F2: missing interstitial key returns nil & records explicit fallback (never returns RunIntroData[1]).
  eq(CutscenePlay.resolveInterstitial(g, { tbl = "RunIntroData", key = "MissingKey" }, cp), nil)
  eq(Fallback.count(cp.fallbacks, "interstitial_entry_missing"), 1)

  -- X-7: missing retail presentation (DeathPresentation absent) records error + fallback, NEVER increments played/completed.
  CutscenePlay.update(cp, g, { id = 1, states = { [1] = "watching" }, cue = { op = "death", cleared = true, trueEnding = true } }, 1, function() end, 1)
  eq(cp.played, 0, "X-7: missing retail fn must not increment played")
  eq(cp.completed, 0, "X-7: missing retail fn must not increment completed")
  eq(cp.errors, 1, "X-7: missing retail fn increments errors")
  eq(Fallback.count(cp.fallbacks, "cutscene_retail_fn_missing"), 1)
  eq(g.CurrentRun.Cleared, false, "X-2: global CurrentRun.Cleared never mutated")
  eq(g.GameState.ReachedTrueEnding, false, "X-2: global GameState.ReachedTrueEnding never mutated")

  -- S1 + X-2 + F-3: DeathPresentation reads GLOBAL g.CurrentRun.Cleared &
  -- g.GameState.ReachedTrueEnding across a yielding g.wait(), while external
  -- frame checks during suspension see untouched real globals (zero leak/pollution).
  local cp2 = CutscenePlay.new()
  local seenBeforeCleared, seenBeforeTrueEnd, seenAfterCleared, seenAfterTrueEnd
  local externalDuringYieldCleared, externalDuringYieldTrueEnd
  local pendingCo = nil
  g.wait = function() coroutine.yield() end
  g.thread = function(fn)
    pendingCo = coroutine.create(fn)
    assert(coroutine.resume(pendingCo))
  end
  g.DeathPresentation = function()
    seenBeforeCleared = g.CurrentRun.Cleared
    seenBeforeTrueEnd = g.GameState.ReachedTrueEnding
    g.CurrentRun.TempPresentationScratch = 123
    g.ToggleCombatControl({ "Attack1" }, false, "DeathPresentation")
    g.wait(0.1)
    seenAfterCleared = g.CurrentRun.Cleared
    seenAfterTrueEnd = g.GameState.ReachedTrueEnding
  end
  CutscenePlay.update(cp2, g, { id = 2, states = { [1] = "watching" }, cue = { op = "death", cleared = true, trueEnding = true } }, 1, function() end, 1)
  eq(seenBeforeCleared, true, "F-3: DeathPresentation read global g.CurrentRun.Cleared==true before wait")
  eq(seenBeforeTrueEnd, true, "F-3: DeathPresentation read global g.GameState.ReachedTrueEnding==true before wait")
  -- While coroutine is suspended at g.wait(0.1), external tick sees original globals!
  externalDuringYieldCleared = g.CurrentRun.Cleared
  externalDuringYieldTrueEnd = g.GameState.ReachedTrueEnding
  eq(externalDuringYieldCleared, false, "F-3: zero cross-frame global pollution during wait yield (CurrentRun)")
  eq(externalDuringYieldTrueEnd, false, "F-3: zero cross-frame global pollution during wait yield (GameState)")
  assert(coroutine.resume(pendingCo))
  eq(seenAfterCleared, true, "F-3: DeathPresentation still sees global g.CurrentRun.Cleared==true after resume")
  eq(seenAfterTrueEnd, true, "F-3: DeathPresentation still sees global g.GameState.ReachedTrueEnding==true after resume")
  eq(g.CurrentRun.Cleared, false, "F-3: real g.CurrentRun.Cleared untouched after completion")
  eq(g.CurrentRun.TempPresentationScratch, nil, "F-3: scratch writes never leak to real CurrentRun")
  eq(g.GameState.ReachedTrueEnding, false, "F-3: real g.GameState.ReachedTrueEnding untouched after completion")

  -- F-4: BiomeMapPresentation receives source={} (NOT CurrentRun/Hero) as 1st arg,
  -- reads global g.CurrentRun.ShrineBountiesCompleted == {} without crashing, and
  -- leaves real g.CurrentRun.ShrineBountiesCompleted = { A = true } untouched.
  local cp3 = CutscenePlay.new()
  local biomeSourceHasHero, biomeSeenBountiesCount
  g.RoomData = { F_PostBoss01 = { NextRoomSet = { "G" }, LeavePostPresentationEvents = { { FunctionName = "BiomeMapPresentation", Args = { BiomeStart = "BiomeF" } } } } }
  g.thread = function(fn) fn() end
  g.BiomeMapPresentation = function(source, args)
    biomeSourceHasHero = type(source) == "table" and source.Hero ~= nil
    biomeSeenBountiesCount = 0
    for _ in pairs(g.CurrentRun.ShrineBountiesCompleted or {}) do biomeSeenBountiesCount = biomeSeenBountiesCount + 1 end
    ok(type(args) == "table" and args.BiomeStart == "BiomeF", "F-4: BiomeMapPresentation received args")
  end
  CutscenePlay.update(cp3, g, { id = 3, states = { [1] = "watching" }, cue = { op = "biome_map", key = "F_PostBoss01" } }, 1, function() end, 1)
  eq(biomeSourceHasHero, false, "F-4: BiomeMapPresentation 1st arg is source={}, not CurrentRun")
  eq(biomeSeenBountiesCount, 0, "F-4: BiomeMapPresentation saw empty ShrineBountiesCompleted via scoped global proxy")
  eq(g.CurrentRun.ShrineBountiesCompleted.A, true, "F-4: real g.CurrentRun.ShrineBountiesCompleted untouched")

  -- P-S1 Full Main.lua Scheduler Regression (F-R3-1: LIFO execStack across all 4 interleavings
  -- + BiomeMapPresentation spawning yielding child thread PlayVoiceLines before reading globals).
  local function runSchedulerScenario(name, setupFn)
    local nowT = 0
    local tasks = {}
    local realToggle = 0
    local realRun = { Cleared = false, Hero = { ObjectId = 40000 }, ShrineBountiesCompleted = { A = true }, CurrentRoom = { RoomSetName = "F" } }
    local realGs = { ReachedTrueEnding = false }
    local gs
    local function scheduleWait(dur)
      local co = assert(coroutine.running())
      tasks[#tasks + 1] = { at = nowT + (dur or 0), co = co }
      coroutine.yield()
    end
    gs = {
      CurrentRun = realRun,
      GameState = realGs,
      RoomData = { F_PostBoss01 = { NextRoomSet = { "G" }, LeavePostPresentationEvents = { { FunctionName = "BiomeMapPresentation", Args = { BiomeStart = "BiomeF" } } } } },
      wait = scheduleWait,
      waitUnmodified = scheduleWait,
      waitScreenTime = scheduleWait,
      waitUntil = function() scheduleWait(0.05) end,
      thread = function(fn, ...)
        -- Exact Main.lua:413-418 semantics: synchronous immediate resume of child coroutine!
        local co = coroutine.create(fn)
        local okR, errR = coroutine.resume(co, ...)
        if not okR then error(errR, 0) end
        return co
      end,
      ToggleCombatControl = function() realToggle = realToggle + 1 end,
      TogglePlayerMove = function() realToggle = realToggle + 1 end,
      FadeIn = function() end,
      AdjustColorGrading = function() end,
      AdjustFullscreenBloom = function() end,
      ShowCombatUI = function() end,
      LockCamera = function() end,
      FocusCamera = function() end,
      RemoveInputBlock = function() end,
    }
    local cpS = CutscenePlay.new()
    local checkResult = setupFn(gs, cpS)
    local leakedFrames = 0
    for step = 1, 60 do
      nowT = step * 0.005
      if gs.CurrentRun ~= realRun or gs.GameState ~= realGs then
        leakedFrames = leakedFrames + 1
      end
      -- External code write test: must land on realRun while presentation is yielded.
      gs.CurrentRun.ExternalTick = step
      local i = 1
      while i <= #tasks do
        if tasks[i].at <= nowT then
          local item = table.remove(tasks, i)
          if coroutine.status(item.co) == "suspended" then
            assert(coroutine.resume(item.co))
          end
        else
          i = i + 1
        end
      end
    end
    eq(leakedFrames, 0, name .. ": framesWithProxyLeakedToOtherCode == 0")
    eq(gs.CurrentRun == realRun, true, name .. ": finalRestored CurrentRun")
    eq(gs.GameState == realGs, true, name .. ": finalRestored GameState")
    eq(realRun.Cleared, false, name .. ": real CurrentRun.Cleared untouched")
    eq(realGs.ReachedTrueEnding, false, name .. ": real GameState.ReachedTrueEnding untouched")
    eq(realRun.ExternalTick, 60, name .. ": external writes preserved on real CurrentRun")
    eq(realToggle, 0, name .. ": realToggle == 0")
    checkResult()
  end

  -- Case 1: No child coroutine
  runSchedulerScenario("P-S1.1 no-child", function(gs, cpS)
    local seen = {}
    gs.DeathPresentation = function()
      seen[#seen + 1] = gs.CurrentRun.Cleared == true and gs.GameState.ReachedTrueEnding == true
      gs.ToggleCombatControl({ "Attack1" }, false, "DeathPresentation")
      gs.wait(0.02)
      seen[#seen + 1] = gs.CurrentRun.Cleared == true and gs.GameState.ReachedTrueEnding == true
    end
    CutscenePlay.update(cpS, gs, { id = 11, cue = { op = "death", cleared = true, trueEnding = true } }, 1, function() end, 1)
    return function() eq(#seen, 2); eq(seen[1], true); eq(seen[2], true) end
  end)

  -- Case 2: DeathPresentation spawns synchronous thread(DoRumble) that yields on waitUnmodified(0.02),
  -- then parent reads CurrentRun.Cleared immediately on next line and waits 0.05 (child resumes first).
  runSchedulerScenario("P-S1.2 child-yields-parent-reads-child-resumes-first", function(gs, cpS)
    local seenParentAfterThread, seenParentAfterWait, seenChildAfterWait
    gs.DeathPresentation = function()
      gs.thread(function()
        gs.waitUnmodified(0.02)
        seenChildAfterWait = gs.CurrentRun.Cleared == true
      end)
      -- Critical RoomPresentation.lua:1367 read right after synchronous thread(DoRumble) yielded!
      seenParentAfterThread = gs.CurrentRun.Cleared == true and gs.GameState.ReachedTrueEnding == true
      gs.ToggleCombatControl({ "Attack1" }, false, "DeathPresentation")
      gs.wait(0.05)
      seenParentAfterWait = gs.CurrentRun.Cleared == true and gs.GameState.ReachedTrueEnding == true
    end
    CutscenePlay.update(cpS, gs, { id = 12, cue = { op = "death", cleared = true, trueEnding = true } }, 1, function() end, 1)
    return function()
      eq(seenParentAfterThread, true, "parent keeps proxy view right after DoRumble yields")
      eq(seenChildAfterWait, true, "child sees proxy view on resume")
      eq(seenParentAfterWait, true, "parent sees proxy view after wait resume")
    end
  end)

  -- Case 3: Parent resumes & exits BEFORE child (parent waits 0.01, child waits 0.02):
  --   * While yielded, external ticks see realRun (0 leak).
  --   * After parent exits normally, surviving child STILL keeps its isolated view (true, true, true)!
  --   * Once last child finishes, hooks uninstall and realRun is intact.
  runSchedulerScenario("P-S1.3 parent-exits-before-surviving-child", function(gs, cpS)
    local seenParent = false
    local seenChildAfterParentExit = false
    gs.DeathPresentation = function()
      gs.thread(function()
        gs.waitUnmodified(0.02)
        seenChildAfterParentExit = gs.CurrentRun.Cleared == true and gs.GameState.ReachedTrueEnding == true
      end)
      gs.wait(0.01)
      seenParent = gs.CurrentRun.Cleared == true and gs.GameState.ReachedTrueEnding == true
    end
    CutscenePlay.update(cpS, gs, { id = 13, cue = { op = "death", cleared = true, trueEnding = true } }, 1, function() end, 1)
    return function()
      eq(seenParent, true)
      eq(seenChildAfterParentExit, true, "Round 5 S1: surviving child retains isolated view after parent exits")
    end
  end)

  -- Round 5 S1 Counterexample 1: External replacement of g.CurrentRun during ordinary wait() is retained!
  do
    local runOld = { id = "old", Cleared = false }
    local runNew = { id = "new", Cleared = false }
    local waitCo = nil
    local gRep = {
      CurrentRun = runOld,
      wait = function() waitCo = coroutine.running(); coroutine.yield() end,
    }
    local co = coroutine.create(function()
      UiHelper.runWithScopedGlobals(gRep, { CurrentRun = UiHelper.readOnlyProxy(runOld, { Cleared = true }) }, {}, function()
        eq(gRep.CurrentRun.Cleared, true)
        gRep.wait(0.1)
        eq(gRep.CurrentRun.Cleared, true)
      end)
    end)
    assert(coroutine.resume(co))
    eq(gRep.CurrentRun, runOld, "restored to runOld while yielded")
    gRep.CurrentRun = runNew -- external code replaces CurrentRun during wait!
    assert(coroutine.resume(waitCo))
    eq(gRep.CurrentRun, runNew, "Round 5 S1: external CurrentRun replacement during wait() is retained!")
  end

  -- Round 5 S1 Counterexample 2: Same-coroutine 2-layer nested runWithScopedGlobals + killTaggedThreads:
  --   * While yielded, execStack == 0 so g.CurrentRun.tick = 1 writes directly to realRun (not proxy!).
  --   * killTaggedThreads("KillNest") immediately tears down BOTH outer & inner hooks (g.wait == origWait).
  do
    local realRun = { id = "real", tick = 0 }
    local origWait = function() coroutine.yield() end
    local origKill = function() end
    local gNest = {
      CurrentRun = realRun,
      wait = origWait,
      killTaggedThreads = origKill,
    }
    local co = coroutine.create(function()
      UiHelper.runWithScopedGlobals(gNest, { CurrentRun = UiHelper.readOnlyProxy(realRun, { layer = 1 }) }, {}, function()
        UiHelper.runWithScopedGlobals(gNest, { CurrentRun = UiHelper.readOnlyProxy(realRun, { layer = 2 }) }, {}, function()
          eq(gNest.CurrentRun.layer, 2)
          gNest.wait(0.1, "KillNest")
        end)
      end)
    end)
    assert(coroutine.resume(co))
    eq(gNest.CurrentRun, realRun, "Round 5 S1: 2-layer nested wait empties execStack cleanly")
    gNest.CurrentRun.tick = 1
    eq(realRun.tick, 1, "Round 5 S1: external write lands on realRun while nested coroutine is suspended")
    gNest.killTaggedThreads("KillNest")
    eq(gNest.wait, origWait, "Round 5 S1: killTaggedThreads restores original g.wait (waitHooks == 0)")
    eq(gNest.killTaggedThreads, origKill, "Round 5 S1: killTaggedThreads itself cleanly unhooked")
    eq(gNest.CurrentRun, realRun)
  end

  -- Round 5 S1 Counterexample 4: UiHelper.readOnlyProxy Lua 5.2 concrete table semantics
  do
    local base = { flag = false, n = { x = 1 }, arr = { { v = 10 }, { v = 20 } } }
    local proxy = UiHelper.readOnlyProxy(base, { extra = true })
    eq(proxy.flag, false, "Round 5 S1: false boolean preserved (not nil)")
    ok(next(proxy) ~= nil, "Round 5 S1: next(proxy) non-nil")
    local pCount, iCount = 0, 0
    for _ in pairs(proxy) do pCount = pCount + 1 end
    for _ in ipairs(proxy.arr) do iCount = iCount + 1 end
    ok(pCount >= 4, "Round 5 S1: pairs(proxy) iterates all keys")
    eq(iCount, 2, "Round 5 S1: ipairs(proxy.arr) iterates all elements")
    eq(#proxy.arr, 2)
    proxy.n.x = 99
    table.insert(proxy.arr, { v = 30 })
    eq(base.n.x, 1, "Round 5 S1: deep write proxy.n.x never leaks into base.n.x")
    eq(#base.arr, 2, "Round 5 S1: table.insert never leaks into base.arr")
  end

  -- Round 5/6/7 S1 Counterexample 5 & R6-2: DeathPresentation never writes AllowAnyFire,
  -- never calls RunWeaponMethod, and never runs EndAutoSprint / Halt / EndRamWeapons / SetWeaponProperty!
  do
    local allowAnyFireWrites, weaponMethodCalls, weaponPropCalls, haltCalls, endRamCalls, fadeInCleanupCalls = 0, 0, 0, 0, 0, 0
    local retailBodyRan = false
    local gFire
    gFire = {
      CurrentRun = { Hero = { ObjectId = 40000 }, Cleared = false, CurrentRoom = { RoomSetName = "F" } },
      GameState = { ReachedTrueEnding = false },
      SessionMapState = { WaitUntilAutoSprintInput = true },
      SetThingProperty = function(args)
        if type(args) == "table" and args.Property == "AllowAnyFire" then
          allowAnyFireWrites = allowAnyFireWrites + 1
        end
      end,
      RunWeaponMethod = function() weaponMethodCalls = weaponMethodCalls + 1 end,
      SetWeaponProperty = function() weaponPropCalls = weaponPropCalls + 1 end,
      Halt = function() haltCalls = haltCalls + 1 end,
      EndRamWeapons = function() endRamCalls = endRamCalls + 1 end,
      EndAutoSprint = function()
        -- Exact retail WeaponLogic.lua:156-170 side effects:
        gFire.SessionMapState.EndAutoSprintThread = true
        gFire.SetWeaponProperty({ WeaponName = "WeaponSprint", Property = "Enabled", Value = false })
        gFire.Halt({ Id = 40000 })
        gFire.EndRamWeapons({ Id = 40000 })
      end,
      DeathPresentation = function()
        retailBodyRan = true
        gFire.EndAutoSprint({ Halt = true, EndWeapon = true })
        gFire.RunWeaponMethod({ Id = 40000, Weapon = "All", Method = "cancelCharge" })
        gFire.RunWeaponMethod({ Id = 40000, Weapon = "All", Method = "ForceControlRelease" })
        gFire.SetThingProperty({ Property = "AllowAnyFire", Value = false, DestinationId = 40000 })
      end,
      FadeIn = function() fadeInCleanupCalls = fadeInCleanupCalls + 1 end,
      ShowCombatUI = function() end,
      thread = function(fn) fn() end,
    }
    local cpFire = CutscenePlay.new()
    CutscenePlay.update(cpFire, gFire, { id = 99, cue = { op = "death", cleared = false } }, 1, function() end, 1)
    CutscenePlay.cancel(cpFire, gFire, "done")
    eq(retailBodyRan, true, "Round 6 S1: DeathPresentation retail body actually executed (no false positive!)")
    eq(cpFire.errors, 0, "Round 6 S1: zero errors during DeathPresentation")
    eq(cpFire.completed, 1, "Round 6 S1: DeathPresentation completed cleanly")
    eq(allowAnyFireWrites, 0, "Round 6 S1: zero AllowAnyFire writes during playback and cleanup")
    eq(weaponMethodCalls, 0, "Round 6 S1: zero RunWeaponMethod control writes during playback")
    eq(weaponPropCalls, 0, "Round 7 R6-2: zero SetWeaponProperty calls via EndAutoSprint")
    eq(haltCalls, 0, "Round 7 R6-2: zero Halt calls via EndAutoSprint")
    eq(endRamCalls, 0, "Round 7 R6-2: zero EndRamWeapons calls via EndAutoSprint")
    eq(gFire.SessionMapState.EndAutoSprintThread, nil, "Round 7 R6-2: SessionMapState.EndAutoSprintThread never written")
    ok(fadeInCleanupCalls >= 1, "Round 6 S1: cleanup ran cleanly")
  end

  -- Round 6 S1 #1: NIL_SAVED / false / real-table restoration across normal, error, nested, and killed exits
  do
    local origTbl = { ok = true }
    local origWait = function() coroutine.yield() end
    local origKill = function() end
    local gVal = { FalseBefore = false, TableBefore = origTbl, wait = origWait, killTaggedThreads = origKill }
    local function assertExactGlobals(label)
      eq(rawget(gVal, "MissingBefore"), nil, label .. ": nil global restored to real nil (NOT NIL_SAVED table!)")
      eq(rawget(gVal, "FalseBefore"), false, label .. ": false global restored to exact false")
      eq(rawget(gVal, "TableBefore"), origTbl, label .. ": table global restored to exact identity")
    end
    local vSet = { MissingBefore = { temp = 1 }, FalseBefore = { temp = 2 }, TableBefore = { temp = 3 } }
    -- (a) Normal exit
    assert(UiHelper.runWithScopedGlobals(gVal, vSet, {}, function()
      eq(gVal.MissingBefore.temp, 1); eq(gVal.FalseBefore.temp, 2); eq(gVal.TableBefore.temp, 3)
    end))
    assertExactGlobals("normal")
    -- (b) Error exit
    local okErr = UiHelper.runWithScopedGlobals(gVal, vSet, {}, function() error("boom") end)
    eq(okErr, false)
    assertExactGlobals("error")
    -- (c) Nested exit
    assert(UiHelper.runWithScopedGlobals(gVal, { MissingBefore = { a = 1 } }, {}, function()
      assert(UiHelper.runWithScopedGlobals(gVal, { FalseBefore = { b = 2 }, TableBefore = { c = 3 } }, {}, function()
        eq(gVal.MissingBefore.a, 1); eq(gVal.FalseBefore.b, 2); eq(gVal.TableBefore.c, 3)
      end))
      eq(rawget(gVal, "FalseBefore"), false, "inner pop restores FalseBefore")
      eq(rawget(gVal, "TableBefore"), origTbl, "inner pop restores TableBefore")
    end))
    assertExactGlobals("nested")
    -- (d) Killed while yielded
    local coK = coroutine.create(function()
      UiHelper.runWithScopedGlobals(gVal, vSet, {}, function() gVal.wait(0.2, "KillVal") end)
    end)
    assert(coroutine.resume(coK))
    assertExactGlobals("yielded")
    gVal.killTaggedThreads("KillVal")
    assertExactGlobals("killed")
    eq(gVal.wait, origWait, "wait unhooked after kill")
  end

  -- Round 6 S1 #2a: killTaggedThreads("childOnly") retires ONLY child coroutine;
  -- surviving parent ("parentSurvives") retains its isolated view & zero external bleed!
  do
    local realRun = { Cleared = false, ext = 0 }
    local origWait = function() coroutine.yield() end
    local origKill = function() end
    local parentCo, childCo = nil, nil
    local gPar
    gPar = {
      CurrentRun = realRun,
      wait = origWait,
      killTaggedThreads = origKill,
      thread = function(fn, ...)
        local c = coroutine.create(fn)
        childCo = c
        assert(coroutine.resume(c, ...))
        return c
      end,
    }
    local parentSeenAfterChildKill = nil
    parentCo = coroutine.create(function()
      UiHelper.runWithScopedGlobals(gPar, { CurrentRun = UiHelper.readOnlyProxy(realRun, { Cleared = true }) }, {}, function()
        gPar.thread(function()
          gPar.wait(0.02, "childOnly")
        end)
        gPar.wait(0.2, "parentSurvives")
        parentSeenAfterChildKill = gPar.CurrentRun.Cleared
      end)
    end)
    assert(coroutine.resume(parentCo))
    eq(gPar.CurrentRun, realRun, "both suspended -> realRun exposed")
    gPar.killTaggedThreads("childOnly")
    eq(gPar.CurrentRun, realRun, "after killing childOnly -> still realRun while parent suspended")
    gPar.CurrentRun.ext = 42
    eq(realRun.ext, 42, "external write lands on realRun")
    -- Now resume surviving parent: it MUST still see its isolated Cleared=true view!
    assert(coroutine.resume(parentCo))
    eq(parentSeenAfterChildKill, true, "Round 6 S1: killing childOnly does NOT revoke surviving parent's isolated view!")
    eq(gPar.CurrentRun, realRun)
    eq(gPar.wait, origWait, "all hooks released once surviving parent exits")
  end

  -- Round 6 S1 #2b: Untagged wait(0.2) defaults to "Untagged" tag (Main.lua:46-57),
  -- so killTaggedThreads("Untagged") immediately releases hooks (activeCount.wait == 0)!
  do
    local realRun = { Cleared = false }
    local origWait = function() coroutine.yield() end
    local origKill = function() end
    local gUnt = { CurrentRun = realRun, wait = origWait, killTaggedThreads = origKill }
    local coUnt = coroutine.create(function()
      UiHelper.runWithScopedGlobals(gUnt, { CurrentRun = UiHelper.readOnlyProxy(realRun, { Cleared = true }) }, {}, function()
        gUnt.wait(0.2) -- no tag -> "Untagged"
      end)
    end)
    assert(coroutine.resume(coUnt))
    gUnt.killTaggedThreads("Untagged")
    collectgarbage(); collectgarbage()
    eq(gUnt.wait, origWait, "Round 6 S1: killTaggedThreads('Untagged') restores g.wait (activeCount.wait == 0)")
    eq(gUnt.killTaggedThreads, origKill, "Round 6 S1: killTaggedThreads restored cleanly")
    eq(gUnt.CurrentRun, realRun)
  end

  -- Round 7 R6-1: Authentic Main.lua scheduler (_threads + _eventListeners + _threadPool reuse)!
  --   (a) killTaggedThreads("namedEvent") & killTaggedThreads("Untagged") NEVER retire waitUntil
  --       event listeners -> notify wakes them WITH isolated view intact (real eventWrite == 0)!
  --   (b) Returning the coroutine object to _threadPool and running the NEXT independent task on
  --       the EXACT SAME coroutine object across wait() retains its isolated view (pool real write == false)!
  --   (c) killWaitUntilThreads cleans event listeners and drops activeCount to 0!
  do
    local realRun = { Cleared = false, eventWrite = 0, poolWrite = false }
    local threads, listeners, pool = {}, {}, {}
    local origWait, origWaitUntil, origKillTimed, origKillEvent
    origWait = function(dur, tag)
      threads[#threads + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
      coroutine.yield()
    end
    origWaitUntil = function(ev, tag)
      listeners[#listeners + 1] = { co = assert(coroutine.running()), ev = ev, tag = tag or "Untagged" }
      coroutine.yield()
    end
    origKillTimed = function(tag)
      for i = #threads, 1, -1 do
        if threads[i].tag == tag then table.remove(threads, i) end
      end
    end
    origKillEvent = function(arg)
      -- Retail Main.lua:370-376: killWaitUntilThreads matches ONLY event name, NEVER thread tag!
      for i = #listeners, 1, -1 do
        if listeners[i].ev == arg then table.remove(listeners, i) end
      end
    end
    local gPool
    local function spawnPooled(fn)
      local co = table.remove(pool)
      if not co then
        -- Authentic Main.lua:172-174 persistent pooled worker coroutine loop!
        co = coroutine.create(function(firstFn)
          local cur = firstFn
          while cur do
            cur()
            pool[#pool + 1] = co
            cur = coroutine.yield()
          end
        end)
      end
      assert(coroutine.resume(co, fn))
      return co
    end
    local function notifyEvent(ev)
      local i = 1
      while i <= #listeners do
        if listeners[i].ev == ev then
          local item = table.remove(listeners, i)
          assert(coroutine.resume(item.co))
        else
          i = i + 1
        end
      end
    end
    local function resumeTimedAll()
      while #threads > 0 do
        local item = table.remove(threads, 1)
        assert(coroutine.resume(item.co))
      end
    end
    gPool = {
      CurrentRun = realRun,
      wait = origWait,
      waitUntil = origWaitUntil,
      killTaggedThreads = origKillTimed,
      killWaitUntilThreads = origKillEvent,
    }

    -- (a1) Named waitUntil tag + killTaggedThreads("namedEvent") -> notify still sees isolated view!
    local eventView1 = false
    local co1 = spawnPooled(function()
      UiHelper.runWithScopedGlobals(gPool, { CurrentRun = UiHelper.readOnlyProxy(realRun, { Cleared = true }) }, {}, function()
        gPool.waitUntil("Evt1", "namedEvent")
        eventView1 = (gPool.CurrentRun.Cleared == true)
        gPool.CurrentRun.eventWrite = gPool.CurrentRun.eventWrite + 1
      end)
    end)
    gPool.killTaggedThreads("namedEvent") -- must NOT retire waitUntil listener!
    notifyEvent("Evt1")
    eq(eventView1, true, "Round 7 R6-1: named waitUntil listener keeps view after killTaggedThreads")
    eq(realRun.eventWrite, 0, "Round 7 R6-1: real CurrentRun.eventWrite == 0")

    -- (a2) Untagged waitUntil + killTaggedThreads("Untagged") on the REUSED pooled coroutine co1!
    local eventView2 = false
    local co2 = spawnPooled(function()
      UiHelper.runWithScopedGlobals(gPool, { CurrentRun = UiHelper.readOnlyProxy(realRun, { Cleared = true }) }, {}, function()
        gPool.waitUntil("Evt2") -- omitted tag ("Untagged")
        eventView2 = (gPool.CurrentRun.Cleared == true)
        gPool.CurrentRun.eventWrite = gPool.CurrentRun.eventWrite + 1
      end)
    end)
    eq(co2, co1, "Round 7 R6-1: verified exact same coroutine reused from _threadPool")
    gPool.killTaggedThreads("Untagged") -- must NOT retire untagged waitUntil listener!
    notifyEvent("Evt2")
    eq(eventView2, true, "Round 7 R6-1: untagged waitUntil listener keeps view after killTaggedThreads('Untagged')")
    eq(realRun.eventWrite, 0, "Round 7 R6-1: real CurrentRun.eventWrite still 0")

    -- (b) Next independent task reuses the SAME pooled coroutine across timed wait() -> full isolated view!
    local poolNextView = false
    local co3 = spawnPooled(function()
      UiHelper.runWithScopedGlobals(gPool, { CurrentRun = UiHelper.readOnlyProxy(realRun, { Cleared = true }) }, {}, function()
        gPool.wait(0.05, "poolTimed")
        poolNextView = (gPool.CurrentRun.Cleared == true)
        gPool.CurrentRun.poolWrite = true
      end)
    end)
    eq(co3, co1, "Round 7 R6-1: 3rd task reuses exact same coroutine from _threadPool")
    resumeTimedAll()
    eq(poolNextView, true, "Round 7 R6-1: pooled next task retains isolated view across wait()")
    eq(realRun.poolWrite, false, "Round 7 R6-1: pool real write == false")
    eq(gPool.wait, origWait, "Round 7 R6-1: all hooks cleanly released after pooled tasks finish")

    -- (c) killWaitUntilThreads retires waitUntil listener by event name & releases hooks!
    spawnPooled(function()
      UiHelper.runWithScopedGlobals(gPool, { CurrentRun = UiHelper.readOnlyProxy(realRun, { Cleared = true }) }, {}, function()
        gPool.waitUntil("EvtKill", "evKillTag")
      end)
    end)
    gPool.killWaitUntilThreads("EvtKill")
    eq(gPool.waitUntil, origWaitUntil, "Round 7 R6-1: killWaitUntilThreads restores g.waitUntil (activeCount == 0)")
    eq(gPool.killWaitUntilThreads, origKillEvent, "Round 7 R6-1: killWaitUntilThreads cleanly unhooked")
    eq(gPool.CurrentRun, realRun)

    -- (d) Round 8 R7-1: Event name colliding with another waiter's tag MUST NOT cancel survivor!
    -- Two independent scopes wait on ("gone", "unused") and ("kept", "gone").
    -- killWaitUntilThreads("gone") retires ONLY "gone"; notify("kept") runs survivor inside
    -- its isolated view to completion, and hooks restore to 0 only after survivor finishes.
    local keptOk, keptRan, keptView = nil, false, false
    local goneRan = false
    spawnPooled(function()
      UiHelper.runWithScopedGlobals(gPool, { CurrentRun = UiHelper.readOnlyProxy(realRun, { Cleared = true }) }, {}, function()
        gPool.waitUntil("gone", "unused")
        goneRan = true
      end)
    end)
    spawnPooled(function()
      keptOk = UiHelper.runWithScopedGlobals(gPool, { CurrentRun = UiHelper.readOnlyProxy(realRun, { Cleared = true }) }, {}, function()
        gPool.waitUntil("kept", "gone")
        keptRan = true
        keptView = (gPool.CurrentRun.Cleared == true)
        gPool.CurrentRun.eventWrite = gPool.CurrentRun.eventWrite + 1
      end)
    end)
    gPool.killWaitUntilThreads("gone")
    eq(#listeners, 1, "R7-1: only 'gone' listener removed, 'kept' remains in _eventListeners")
    eq(listeners[1].ev, "kept")
    ok(gPool.waitUntil ~= origWaitUntil, "R7-1: waitUntil hook stays active while survivor 'kept' is still waiting")
    notifyEvent("kept")
    eq(goneRan, false, "R7-1: killed 'gone' waiter never ran")
    eq(keptOk, true, "R7-1: survivor 'kept' returned ok=true (not cancelled)")
    eq(keptRan, true, "R7-1: survivor 'kept' body executed")
    eq(keptView, true, "R7-1: survivor 'kept' retained isolated view after resume")
    eq(realRun.eventWrite, 0, "R7-1: survivor 'kept' did not mutate real CurrentRun")
    eq(gPool.waitUntil, origWaitUntil, "R7-1: hooks cleanly restored to 0 after survivor finished")
    eq(gPool.CurrentRun, realRun)

    -- (e) Round 8 R7-2: CutscenePlay delayed pendingCleanup MUST NOT cancel next independent task
    -- reusing the exact same coroutine object from Main.lua's _coroutinePool!
    do
      local gateR72 = Gate.new()
      local cpR72 = CutscenePlay.new()
      local realRun2 = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_Combat01" }, Cleared = false, poolMut = false }
      local realGs2 = { ReachedTrueEnding = false }
      local r72Pool, r72Threads = {}, {}
      local r72DeathCo, r72NextCo = nil, nil
      local function r72Spawn(fn, ...)
        local args = table.pack(...)
        local co = table.remove(r72Pool)
        if not co then
          co = coroutine.create(function(f, a)
            local curF, curA = f, a
            while curF do
              curF(table.unpack(curA, 1, curA.n))
              r72Pool[#r72Pool + 1] = co
              curF, curA = coroutine.yield()
            end
          end)
        end
        assert(coroutine.resume(co, fn, args))
        return co
      end
      local gR72 = {
        CurrentRun = realRun2,
        GameState = realGs2,
        ScreenAnchors = {},
        SessionMapState = {},
        AudioState = {},
        thread = r72Spawn,
        wait = function(dur, tag)
          r72Threads[#r72Threads + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end,
        waitUnmodified = function(dur, tag)
          r72Threads[#r72Threads + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end,
        waitUntil = function() coroutine.yield() end,
        killTaggedThreads = function(tag)
          for i = #r72Threads, 1, -1 do
            if r72Threads[i].tag == tag then table.remove(r72Threads, i) end
          end
        end,
        killWaitUntilThreads = function() end,
        DeathPresentation = function()
          r72DeathCo = coroutine.running()
          -- Completes cleanly, leaving pendingCleanup (keepAfterDone = true).
        end,
        FadeIn = function() end,
        ShowCombatUI = function() end,
        UnblockCombatUI = function() end,
        UnlockCameraMotion = function() end,
        SetConfigOption = function() end,
        StopSpeech = function() end,
        RemoveFromGroup = function() end,
        AddToGroup = function() end,
        SetThingProperty = function() end,
        SetColor = function() end,
        SetAlpha = function() end,
        SetAnimation = function() end,
        IdExists = function() return false end,
      }
      CutscenePlay.attach(gateR72, gR72, cpR72)
      CutscenePlay.update(cpR72, gR72, { id = 72, cue = { op = "death", cleared = true } }, 1, function() end, 1)
      eq(cpR72.completed, 1, "R7-2: DeathPresentation completed")
      eq(cpR72.errors, 0, "R7-2: DeathPresentation zero errors")
      ok(cpR72.pendingCleanup ~= nil, "R7-2: DeathPresentation kept pendingCleanup")

      -- Next independent scoped task leases the EXACT same pooled coroutine and waits on "otherTask".
      local bizRan, bizOk, bizView = false, nil, false
      r72Spawn(function()
        r72NextCo = coroutine.running()
        bizOk = UiHelper.runWithScopedGlobals(gR72, { CurrentRun = UiHelper.readOnlyProxy(realRun2, { Cleared = true }) }, {}, function()
          gR72.wait(0.01, "otherTask")
          bizRan = true
          bizView = (gR72.CurrentRun.Cleared == true)
          gR72.CurrentRun.poolMut = true
        end)
      end)
      eq(r72NextCo, r72DeathCo, "R7-2: verified exact same coroutine leased from _coroutinePool")

      -- Trigger delayed cleanup of finished DeathPresentation while new task is waiting!
      CutscenePlay.cancel(cpR72, gR72, "released")
      eq(cpR72.pendingCleanup, nil, "R7-2: pendingCleanup drained cleanly")
      while #r72Threads > 0 do
        local item = table.remove(r72Threads, 1)
        assert(coroutine.resume(item.co))
      end
      eq(bizRan, true, "R7-2: reused worker business body ran to completion")
      eq(bizOk, true, "R7-2: reused worker finished ok=true (not cancelled by old cleanup)")
      eq(bizView, true, "R7-2: reused worker preserved isolated view")
      eq(realRun2.poolMut, false, "R7-2: real CurrentRun untouched by reused worker")
    end

    -- (f) Round 8 R7-3 & R7-4: Authentic BiomeMapPresentation.lua:1-103 (BiomeMapRecord + ActiveEnemies
    -- Destroy/killTaggedThreads + direct enemy 88001 Destroy/kill) AND RoomPresentation.lua:1307-1309
    -- (Stop({Id=hero}), Halt({Id=hero}), SetThingProperty ElapsedTimeMultiplier=0 on GroundEnemies/FlyingEnemies).
    do
      local gateR73 = Gate.new()
      local cpR73 = CutscenePlay.new()
      local nextObsId = 91000
      local destroyedIds, killedTags, killedEvts = {}, {}, {}
      local stops, halts, freezes, graphicWrites = 0, 0, 0, 0
      local realGs3 = { BiomeMapRecord = { BiomeF = 2 }, ReachedTrueEnding = false }
      local realEnemies3 = { [88001] = { ObjectId = 88001, AIThreadName = "EnemyAI_88001" } }
      local gR73 = {
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_PostBoss01" }, ShrineBountiesCompleted = { A = true } },
        GameState = realGs3,
        ActiveEnemies = realEnemies3,
        ScreenAnchors = {},
        SessionMapState = {},
        AudioState = {},
        RoomData = {
          F_PostBoss01 = {
            LeavePostPresentationEvents = {
              { FunctionName = "BiomeMapPresentation", Args = { BiomeStart = "BiomeF", BiomeEnd = "BiomeG" } },
            },
          },
        },
        thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end,
        wait = function() end,
        waitUnmodified = function() end,
        waitUntil = function() end,
        CreateScreenObstacle = function() nextObsId = nextObsId + 1; return nextObsId end,
        SpawnObstacle = function() nextObsId = nextObsId + 1; return nextObsId end,
        IdExists = function() return true end,
        Destroy = function(args)
          if type(args) ~= "table" then return end
          if args.Id then destroyedIds[args.Id] = (destroyedIds[args.Id] or 0) + 1 end
          for _, id in ipairs(args.Ids or {}) do destroyedIds[id] = (destroyedIds[id] or 0) + 1 end
        end,
        killTaggedThreads = function(tag) killedTags[tag] = (killedTags[tag] or 0) + 1 end,
        killWaitUntilThreads = function(ev) killedEvts[ev] = (killedEvts[ev] or 0) + 1 end,
        Stop = function() stops = stops + 1 end,
        Halt = function() halts = halts + 1 end,
        SetThingProperty = function(args)
          if type(args) == "table" and args.Property == "ElapsedTimeMultiplier" then
            freezes = freezes + 1
          elseif type(args) == "table" and args.Property == "Graphic" and args.Value == "MelinoeDeath" then
            graphicWrites = graphicWrites + 1
          end
        end,
        FadeIn = function() end,
        StopSpeech = function() end,
        LockCamera = function() end,
        AdjustZoom = function() end,
        ShowCombatUI = function() end,
        UnblockCombatUI = function() end,
        UnlockCameraMotion = function() end,
        SetConfigOption = function() end,
        RemoveFromGroup = function() end,
        AddToGroup = function() end,
        SetColor = function() end,
        SetAlpha = function() end,
        SetAnimation = function() end,
      }
      local ownObsId = nil
      gR73.BiomeMapPresentation = function(_, args)
        -- Retail BiomeMapPresentation.lua:78-103: iterates ActiveEnemies + increments GameState.BiomeMapRecord.
        for _, enemy in pairs(gR73.ActiveEnemies) do
          gR73.Destroy({ Id = enemy.ObjectId })
          gR73.killTaggedThreads(enemy.AIThreadName)
        end
        gR73.GameState.BiomeMapRecord[args.BiomeStart] = (gR73.GameState.BiomeMapRecord[args.BiomeStart] or 0) + 1
        -- Direct hostile attempts on pre-existing enemy 88001 & its AI thread (generic ownership boundary).
        ownObsId = gR73.CreateScreenObstacle({ Name = "BlankObstacle" })
        gR73.Destroy({ Id = 88001 })
        gR73.Destroy({ Ids = { 88001, ownObsId } })
        gR73.killTaggedThreads("EnemyAI_88001")
        gR73.killWaitUntilThreads("EnemyEvt_88001")
        -- Own visual wait tag IS allowed to be killed.
        gR73.wait(0.01, "MyBiomeAnim")
        gR73.killTaggedThreads("MyBiomeAnim")
      end
      gR73.DeathPresentation = function(currentRun)
        -- Retail RoomPresentation.lua:1307-1309 exact statements:
        gR73.Stop({ Id = currentRun.Hero.ObjectId })
        gR73.Halt({ Id = currentRun.Hero.ObjectId })
        gR73.SetThingProperty({ Property = "ElapsedTimeMultiplier", Value = 0, DestinationNames = { "GroundEnemies", "FlyingEnemies" } })
        -- Legitimate hero visual property remains allowed:
        gR73.SetThingProperty({ Property = "Graphic", Value = "MelinoeDeath", DestinationId = currentRun.Hero.ObjectId })
      end

      CutscenePlay.attach(gateR73, gR73, cpR73)
      -- 1. BiomeMapPresentation (R7-3)
      CutscenePlay.update(cpR73, gR73, { id = 73, cue = { op = "biome_map", key = "F_PostBoss01", biomeStart = "BiomeF", biomeEnd = "BiomeG" } }, 1, function() end, 1)
      eq(cpR73.errors, 0, "R7-3: BiomeMapPresentation zero errors")
      eq(cpR73.completed, 1, "R7-3: BiomeMapPresentation completed")
      eq(realGs3.BiomeMapRecord.BiomeF, 2, "R7-3: real GameState.BiomeMapRecord.BiomeF stays 2 (never incremented)")
      eq(destroyedIds[88001] or 0, 0, "R7-3: pre-existing enemy 88001 received ZERO Destroy calls")
      ok((destroyedIds[ownObsId] or 0) >= 1, "R7-3: presentation's own visual obstacle WAS destroyed cleanly")
      eq(killedTags["EnemyAI_88001"] or 0, 0, "R7-3: enemy AI thread received ZERO killTaggedThreads calls")
      eq(killedEvts["EnemyEvt_88001"] or 0, 0, "R7-3: external gameplay event received ZERO killWaitUntilThreads calls")
      eq(killedTags["MyBiomeAnim"] or 0, 0, "R8-2: raw external tag 'MyBiomeAnim' NEVER killed directly")
      ok((killedTags["H2TCutscenePlay#1::MyBiomeAnim"] or 0) >= 1, "R8-2: presentation's own animation tag killed ONLY in private namespace")
      eq(gR73.ActiveEnemies, realEnemies3, "R7-3: global ActiveEnemies cleanly restored")

      -- 2. DeathPresentation (R7-4)
      CutscenePlay.update(cpR73, gR73, { id = 74, cue = { op = "death", cleared = false } }, 1, function() end, 2)
      eq(cpR73.errors, 0, "R7-4: DeathPresentation zero errors")
      eq(cpR73.completed, 2, "R7-4: DeathPresentation completed")
      eq(stops, 0, "R7-4: Stop({ Id = hero }) intercepted (stops == 0)")
      eq(halts, 0, "R7-4: Halt({ Id = hero }) intercepted (halts == 0)")
      eq(freezes, 0, "R7-4: ElapsedTimeMultiplier=0 on GroundEnemies/FlyingEnemies intercepted (freezes == 0)")
      eq(graphicWrites, 1, "R7-4: legitimate visual Graphic write on hero still permitted")
    end

    -- (g) Round 9 R8-1: Controlled experiment reproducing RoomPresentation.lua:1228-1262
    -- (RemoveSimSpeedChange, SessionMapState.PrevRequiredKillEnemies, SetThreadWait("DropStoredAmmoHero", 0))
    -- comparing control (no presentation) vs experimental (DeathPresentation via CutscenePlay.attach/update).
    do
      local function runAmmoExperiment(withDeath)
        local now = 0.0
        local timed = {}
        local simSpeedReqs = {}
        local removeModCalls = 0
        local hero = { ObjectId = 40000, StoredAmmo = { { Name = "Ammo1" } } }
        local realSms = { SimSpeedChanges = { NemesisFreeShot = 0.5 }, ElapsedTimeMultiplierIgnores = {} }
        local gExp = {
          CurrentRun = { Hero = hero, CurrentRoom = { Name = "F_Combat01", ActiveEncounters = {} }, Cleared = false },
          GameState = { ReachedTrueEnding = false },
          SessionMapState = realSms,
          RequiredKillEnemies = { [9001] = { Name = "Guard" } },
          ActiveEnemies = {},
          MapState = { EquippedWeapons = {} },
          ScreenAnchors = {},
          AudioState = {},
        }
        gExp.thread = function(fn, ...)
          local co = coroutine.create(fn)
          assert(coroutine.resume(co, ...))
          return co
        end
        gExp.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), resumeTime = now + (dur or 0), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gExp.waitUnmodified = gExp.wait
        gExp.waitUntil = function() coroutine.yield() end
        gExp.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do
            if timed[i].tag == tag then table.remove(timed, i) end
          end
        end
        gExp.killWaitUntilThreads = function() end
        gExp.SetThreadWait = function(tag, dur)
          for _, t in ipairs(timed) do
            if t.tag == tag then t.resumeTime = now + (dur or 0) end
          end
        end
        gExp.AdjustSimulationSpeed = function(args)
          simSpeedReqs[#simSpeedReqs + 1] = args and args.Fraction or true
        end
        gExp.RemoveSimSpeedChange = function(name)
          if gExp.SessionMapState.SimSpeedChanges then
            gExp.SessionMapState.SimSpeedChanges[name] = nil
          end
          gExp.AdjustSimulationSpeed({ Fraction = 1 })
        end
        gExp.RemoveIncomingDamageModifier = function(_, name)
          if name == "StoredAmmoVulnerability" then removeModCalls = removeModCalls + 1 end
        end
        gExp.ClearEffect = function() end
        gExp.FadeIn = function() end
        gExp.ShowCombatUI = function() end
        gExp.UnblockCombatUI = function() end
        gExp.UnlockCameraMotion = function() end
        gExp.SetConfigOption = function() end
        gExp.StopSpeech = function() end
        gExp.RemoveFromGroup = function() end
        gExp.AddToGroup = function() end
        gExp.SetThingProperty = function() end
        gExp.SetColor = function() end
        gExp.SetAlpha = function() end
        gExp.SetAnimation = function() end
        gExp.IdExists = function() return false end
        gExp.DeathPresentation = function()
          -- Retail RoomPresentation.lua:1242, 1249, 1262 exact side effects:
          gExp.RemoveSimSpeedChange("NemesisFreeShot", { LerpTime = 0.0 })
          gExp.SessionMapState.PrevRequiredKillEnemies = { [9001] = true }
          gExp.SetThreadWait("DropStoredAmmoHero", 0)
        end

        -- Schedule external 12s StoredAmmo drop timer (CombatLogic.lua:5248-5292).
        gExp.thread(function()
          gExp.wait(12.0, "DropStoredAmmoHero")
          table.remove(hero.StoredAmmo, 1)
          gExp.RemoveIncomingDamageModifier(hero, "StoredAmmoVulnerability")
        end)

        local gateExp = Gate.new()
        local cpExp = CutscenePlay.new()
        CutscenePlay.attach(gateExp, gExp, cpExp)

        if withDeath then
          CutscenePlay.update(cpExp, gExp, { id = 81, cue = { op = "death", cleared = false } }, 1, function() end, 1)
          eq(cpExp.completed, 1, "R8-1: DeathPresentation completed")
          eq(cpExp.errors, 0, "R8-1: DeathPresentation zero errors")
        end

        local function advanceTo(tTarget)
          now = tTarget
          local i = 1
          while i <= #timed do
            -- Retail Main.lua:500 strict inequality: resumeTime < checkTime.
            if timed[i].resumeTime < now then
              local item = table.remove(timed, i)
              if coroutine.status(item.co) == "suspended" then
                assert(coroutine.resume(item.co))
              end
            else
              i = i + 1
            end
          end
        end

        advanceTo(0.02)
        local deadlineAt002 = nil
        for _, t in ipairs(timed) do
          if t.tag == "DropStoredAmmoHero" then deadlineAt002 = t.resumeTime end
        end
        local snap002 = {
          deadline = deadlineAt002,
          ammoCount = #hero.StoredAmmo,
          removeModCalls = removeModCalls,
          hasNemesisSlow = (realSms.SimSpeedChanges.NemesisFreeShot == 0.5),
          simSpeedReqCount = #simSpeedReqs,
          prevReqWritten = (realSms.PrevRequiredKillEnemies ~= nil),
        }

        advanceTo(12.000001)
        return snap002, { ammoCount = #hero.StoredAmmo, removeModCalls = removeModCalls }
      end

      local ctrl002, ctrl12 = runAmmoExperiment(false)
      local exp002, exp12 = runAmmoExperiment(true)
      eq(exp002.deadline, ctrl002.deadline, "R8-1: ammo deadline remains 12.0s (not rewritten to 0)")
      eq(exp002.deadline, 12.0, "R8-1: deadline == 12.0")
      eq(exp002.ammoCount, ctrl002.ammoCount, "R8-1: remaining StoredAmmo matches control (1)")
      eq(exp002.ammoCount, 1)
      eq(exp002.removeModCalls, ctrl002.removeModCalls, "R8-1: StoredAmmoVulnerability removals == 0 at 0.02s")
      eq(exp002.hasNemesisSlow, ctrl002.hasNemesisSlow, "R8-1: NemesisFreeShot sim-speed entry intact")
      eq(exp002.hasNemesisSlow, true)
      eq(exp002.simSpeedReqCount, ctrl002.simSpeedReqCount, "R8-1: zero AdjustSimulationSpeed requests")
      eq(exp002.prevReqWritten, ctrl002.prevReqWritten, "R8-1: real SessionMapState.PrevRequiredKillEnemies untouched")
      eq(exp002.prevReqWritten, false)
      eq(exp12.ammoCount, 0, "R8-1: ammo drops normally at 12.0s")
      eq(exp12.removeModCalls, 1, "R8-1: StoredAmmoVulnerability removed normally at 12.0s")
      eq(ctrl12.ammoCount, 0)
      eq(ctrl12.removeModCalls, 1)
    end

    -- (h) Round 9 R8-2: Shared timed wait tag AND shared waitUntil event name MUST NOT
    -- cancel external tasks when the presentation kills its own waiters!
    do
      local now = 0.0
      local timed = {}
      local extTimedRuns, extTimedAt = 0, nil
      local presChildTimedRuns = 0
      local extEventRuns, presEventRuns = 0, 0

      local gR82 = {
        _eventListeners = {},
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_Combat01" }, Cleared = false },
        GameState = { ReachedTrueEnding = false },
        SessionMapState = {},
        ActiveEnemies = {},
        ScreenAnchors = {},
        AudioState = {},
      }
      gR82.thread = function(fn, ...)
        local co = coroutine.create(fn)
        assert(coroutine.resume(co, ...))
        return co
      end
      gR82.wait = function(dur, tag)
        timed[#timed + 1] = { co = assert(coroutine.running()), resumeTime = now + (dur or 0), tag = tag or "Untagged" }
        coroutine.yield()
      end
      gR82.waitUnmodified = gR82.wait
      gR82.waitUntil = function(ev, tag)
        local list = gR82._eventListeners[ev]
        if not list then list = {}; gR82._eventListeners[ev] = list end
        list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
        coroutine.yield()
      end
      gR82.killTaggedThreads = function(tag)
        for i = #timed, 1, -1 do
          if timed[i].tag == tag then table.remove(timed, i) end
        end
      end
      gR82.killWaitUntilThreads = function(ev)
        gR82._eventListeners[ev] = nil
      end
      local function notifyR82(ev)
        local list = gR82._eventListeners[ev]
        gR82._eventListeners[ev] = nil
        for _, entry in ipairs(list or {}) do
          if coroutine.status(entry.Thread) == "suspended" then
            assert(coroutine.resume(entry.Thread))
          end
        end
      end
      local function advanceR82(tTarget)
        now = tTarget
        local progressed = true
        while progressed do
          progressed = false
          local i = 1
          while i <= #timed do
            -- Retail Main.lua:500 strict inequality: resumeTime < checkTime.
            if timed[i].resumeTime < now then
              local item = table.remove(timed, i)
              progressed = true
              if coroutine.status(item.co) == "suspended" then
                assert(coroutine.resume(item.co))
              end
            else
              i = i + 1
            end
          end
        end
      end
      for _, noopName in ipairs({ "FadeIn", "ShowCombatUI", "UnblockCombatUI", "UnlockCameraMotion",
        "SetConfigOption", "StopSpeech", "RemoveFromGroup", "AddToGroup", "SetThingProperty",
        "SetColor", "SetAlpha", "SetAnimation" }) do
        gR82[noopName] = function() end
      end
      gR82.IdExists = function() return false end

      gR82.DeathPresentation = function()
        -- Presentation spawns children on BOTH the shared timed tag AND the shared event name,
        -- then kills both by raw name!
        gR82.thread(function()
          gR82.wait(0.05, "shared-animation")
          presChildTimedRuns = presChildTimedRuns + 1
        end)
        gR82.thread(function()
          gR82.waitUntil("shared-event")
          presEventRuns = presEventRuns + 1
        end)
        gR82.wait(0.01, "shared-animation")
        gR82.killTaggedThreads("shared-animation")
        gR82.killWaitUntilThreads("shared-event")
      end

      -- External tasks start FIRST on "shared-animation" (0.2s) and "shared-event".
      gR82.thread(function()
        gR82.wait(0.2, "shared-animation")
        extTimedRuns = extTimedRuns + 1
        extTimedAt = now
      end)
      gR82.thread(function()
        gR82.waitUntil("shared-event")
        extEventRuns = extEventRuns + 1
      end)

      local gateR82 = Gate.new()
      local cpR82 = CutscenePlay.new()
      CutscenePlay.attach(gateR82, gR82, cpR82)
      CutscenePlay.update(cpR82, gR82, { id = 82, cue = { op = "death", cleared = false } }, 1, function() end, 1)

      advanceR82(0.02)
      eq(cpR82.errors, 0, "R8-2: presentation zero errors")
      eq(cpR82.completed, 1, "R8-2: presentation completed")
      eq(extTimedRuns, 0, "R8-2: external 0.2s timer has not fired early at 0.02s")
      -- Advance past presentation child's 0.05s deadline -> child MUST have been cancelled!
      advanceR82(0.10)
      eq(presChildTimedRuns, 0, "R8-2: presentation's own child timed wait WAS cancelled")
      -- Advance past 0.20s (strict inequality Main.lua:500) -> external task MUST fire accurately once!
      advanceR82(0.200001)
      eq(extTimedRuns, 1, "R8-2: external task on 'shared-animation' ran exactly once")
      eq(extTimedAt, 0.200001, "R8-2: external task fired right past its 0.20s deadline")
      advanceR82(0.30)
      eq(extTimedRuns, 1, "R8-2: external task ran only once by 0.30s")
      eq(presChildTimedRuns, 0, "R8-2: presentation child never ran")

      -- Shared event listener: notify("shared-event") MUST wake ONLY the external listener!
      notifyR82("shared-event")
      eq(presEventRuns, 0, "R8-2: presentation child on 'shared-event' was surgically removed and never ran")
      eq(extEventRuns, 1, "R8-2: external listener on 'shared-event' survived and ran exactly once")
      eq(gR82._eventListeners["shared-event"], nil, "R8-2: event bucket empty after notify")
    end

    -- (i) Round 10 R9-1: Dual-ammo controlled experiment (2 embedded ammo at 12s & 20s,
    -- icons 9001/9002 + BloodstoneVignetteId in ScreenAnchors, 1.5x StoredAmmoVulnerability).
    -- Runs through RoomPresentation.lua:1264 (ClearCastEmbededAnchors + ScreenAnchors/MapState/AudioState writes)
    -- and proves 0.26s, 12.000001s, and 20.26s snapshots match control 100%!
    do
      local function runDualAmmoExperiment(withDeath)
        local now = 0.0
        local timed = {}
        local destroyed = {}
        local removeModReqs = 0
        local hero = {
          ObjectId = 40000,
          StoredAmmo = { { Id = 1, IconId = 9001 }, { Id = 2, IconId = 9002 } },
          IncomingDamageModifiers = { { Name = "StoredAmmoVulnerability", ValidWeapons = {}, NonPlayerMultiplier = 1.5 } },
        }
        local realAnchors = { StoredAmmo = { 9001, 9002 }, BloodstoneVignetteId = 9099 }
        local realMapState = { ManaChargeIndicatorIds = { BackingId = 9150 }, EquippedWeapons = {} }
        local realAudioState = { SecretMusicId = 777, AmbientMusicId = 778 }
        local gR91 = {
          CurrentRun = { Hero = hero, CurrentRoom = { Name = "F_Combat01", ActiveEncounters = {} }, Cleared = false },
          GameState = { ReachedTrueEnding = false },
          SessionMapState = { SimSpeedChanges = { NemesisFreeShot = 0.5 } },
          MapState = realMapState,
          AudioState = realAudioState,
          ScreenAnchors = realAnchors,
          ActiveEnemies = {},
          RequiredKillEnemies = { [9901] = true },
        }
        gR91.thread = function(fn, ...)
          local co = coroutine.create(fn)
          assert(coroutine.resume(co, ...))
          return co
        end
        gR91.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), resumeTime = now + (dur or 0), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR91.waitUnmodified = gR91.wait
        gR91.waitUntil = function() coroutine.yield() end
        gR91.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do
            if timed[i].tag == tag then table.remove(timed, i) end
          end
        end
        gR91.killWaitUntilThreads = function() end
        gR91.IdExists = function() return true end
        gR91.Destroy = function(args)
          if type(args) ~= "table" then return end
          if args.Id then destroyed[args.Id] = (destroyed[args.Id] or 0) + 1 end
          for _, id in ipairs(args.Ids or {}) do destroyed[id] = (destroyed[id] or 0) + 1 end
        end
        gR91.RemoveIncomingDamageModifier = function(unit, name)
          if name == "StoredAmmoVulnerability" then
            removeModReqs = removeModReqs + 1
            for i = #(unit.IncomingDamageModifiers or {}), 1, -1 do
              if unit.IncomingDamageModifiers[i].Name == name then
                table.remove(unit.IncomingDamageModifiers, i)
              end
            end
          end
        end
        -- Authentic retail ClearCastEmbededAnchors (destroys ScreenAnchors.StoredAmmo & BloodstoneVignetteId!).
        gR91.ClearCastEmbededAnchors = function()
          if type(gR91.ScreenAnchors.StoredAmmo) == "table" then
            gR91.Destroy({ Ids = gR91.ScreenAnchors.StoredAmmo })
            gR91.ScreenAnchors.StoredAmmo = nil
          end
          if gR91.ScreenAnchors.BloodstoneVignetteId then
            gR91.Destroy({ Id = gR91.ScreenAnchors.BloodstoneVignetteId })
            gR91.ScreenAnchors.BloodstoneVignetteId = nil
          end
        end
        local nextObs = 95000
        gR91.CreateScreenObstacle = function() nextObs = nextObs + 1; return nextObs end
        for _, fnName in ipairs({ "SetThreadWait", "RemoveSimSpeedChange", "ClearEffect", "FadeIn",
          "ShowCombatUI", "UnblockCombatUI", "UnlockCameraMotion", "SetConfigOption", "StopSpeech",
          "RemoveFromGroup", "AddToGroup", "SetThingProperty", "SetColor", "SetAlpha", "SetAnimation" }) do
          gR91[fnName] = function() end
        end

        -- Schedule 2 embedded ammo drop coroutines: ammo #1 at 12s (icon 9001), ammo #2 at 20s (icon 9002).
        local function scheduleDrop(dur, iconId)
          gR91.thread(function()
            gR91.wait(dur, "DropStoredAmmoHero")
            table.remove(hero.StoredAmmo, 1)
            if type(gR91.ScreenAnchors.StoredAmmo) == "table" then
              for i, id in ipairs(gR91.ScreenAnchors.StoredAmmo) do
                if id == iconId then table.remove(gR91.ScreenAnchors.StoredAmmo, i); break end
              end
            end
            gR91.Destroy({ Id = iconId })
            -- Retail CombatLogic: removes StoredAmmoVulnerability ONLY when ScreenAnchors.StoredAmmo is empty!
            if not gR91.ScreenAnchors.StoredAmmo or #gR91.ScreenAnchors.StoredAmmo == 0 then
              gR91.RemoveIncomingDamageModifier(hero, "StoredAmmoVulnerability")
            end
          end)
        end
        scheduleDrop(12.0, 9001)
        scheduleDrop(20.0, 9002)

        gR91.DeathPresentation = function()
          -- Retail RoomPresentation.lua:1249-1285 including ClearCastEmbededAnchors & direct ScreenAnchors/MapState/AudioState writes!
          gR91.SessionMapState.PrevRequiredKillEnemies = { [9901] = true }
          gR91.SetThreadWait("DropStoredAmmoHero", 0)
          gR91.ClearCastEmbededAnchors()
          -- Even direct hostile mutation of ScreenAnchors / MapState / AudioState MUST hit only isolated copies:
          gR91.ScreenAnchors.StoredAmmo = nil
          gR91.ScreenAnchors.BloodstoneVignetteId = nil
          gR91.MapState.ManaChargeIndicatorIds = nil
          gR91.AudioState.SecretMusicId = nil
          gR91.ScreenAnchors.DeathBacking = gR91.CreateScreenObstacle({ Name = "rectangle01" })
        end

        local gateR91 = Gate.new()
        local cpR91 = CutscenePlay.new()
        CutscenePlay.attach(gateR91, gR91, cpR91)

        if withDeath then
          CutscenePlay.update(cpR91, gR91, { id = 91, cue = { op = "death", cleared = false } }, 1, function() end, 1)
          eq(cpR91.completed, 1, "R9-1: DeathPresentation completed")
          eq(cpR91.errors, 0, "R9-1: DeathPresentation zero errors")
          CutscenePlay.cancel(cpR91, gR91, "released")
        end

        local function advanceR91(tTarget)
          now = tTarget
          local i = 1
          while i <= #timed do
            if timed[i].resumeTime < now then
              local item = table.remove(timed, i)
              if coroutine.status(item.co) == "suspended" then
                assert(coroutine.resume(item.co))
              end
            else
              i = i + 1
            end
          end
        end

        advanceR91(0.26)
        local s026 = {
          ammo = #hero.StoredAmmo,
          icons = #(realAnchors.StoredAmmo or {}),
          vignette = realAnchors.BloodstoneVignetteId,
          mods = #hero.IncomingDamageModifiers,
          removeReqs = removeModReqs,
          d9001 = destroyed[9001] or 0,
          d9002 = destroyed[9002] or 0,
          dVig = destroyed[9099] or 0,
          mapIntact = (realMapState.ManaChargeIndicatorIds ~= nil),
          audioIntact = (realAudioState.SecretMusicId == 777),
        }
        advanceR91(12.000001)
        local s12 = {
          ammo = #hero.StoredAmmo,
          icons = #(realAnchors.StoredAmmo or {}),
          mods = #hero.IncomingDamageModifiers,
          removeReqs = removeModReqs,
          d9001 = destroyed[9001] or 0,
          d9002 = destroyed[9002] or 0,
        }
        advanceR91(20.26)
        local s20 = {
          ammo = #hero.StoredAmmo,
          icons = #(realAnchors.StoredAmmo or {}),
          mods = #hero.IncomingDamageModifiers,
          removeReqs = removeModReqs,
          d9001 = destroyed[9001] or 0,
          d9002 = destroyed[9002] or 0,
        }
        return s026, s12, s20
      end

      local c026, c12, c20 = runDualAmmoExperiment(false)
      local e026, e12, e20 = runDualAmmoExperiment(true)
      -- At 0.26s: 2/2 ammo, 2/2 icons, vignette intact, 1 mod, 0 destroys, MapState & AudioState intact!
      eq(e026.ammo, c026.ammo); eq(e026.ammo, 2, "R9-1: 2/2 ammo at 0.26s")
      eq(e026.icons, c026.icons); eq(e026.icons, 2, "R9-1: 2/2 ScreenAnchors.StoredAmmo icons intact at 0.26s")
      eq(e026.vignette, 9099, "R9-1: real BloodstoneVignetteId untouched")
      eq(e026.mods, 1, "R9-1: StoredAmmoVulnerability active at 0.26s")
      eq(e026.d9001, 0); eq(e026.d9002, 0); eq(e026.dVig, 0)
      eq(e026.mapIntact, true, "R9-1: real MapState untouched")
      eq(e026.audioIntact, true, "R9-1: real AudioState untouched")
      -- At 12.000001s: 1/1 ammo & icon remaining, vulnerability STILL active (1)!
      eq(e12.ammo, c12.ammo); eq(e12.ammo, 1, "R9-1: 1/2 ammo remaining at 12.000001s")
      eq(e12.icons, c12.icons); eq(e12.icons, 1, "R9-1: 1/2 icon remaining at 12.000001s")
      eq(e12.mods, c12.mods); eq(e12.mods, 1, "R9-1: StoredAmmoVulnerability STILL active while 2nd ammo embedded")
      eq(e12.removeReqs, c12.removeReqs); eq(e12.removeReqs, 0)
      eq(e12.d9001, 1); eq(e12.d9002, 0)
      -- At 20.26s: both dropped, cumulative remove-mod == 1, icons 9001 & 9002 each destroyed exactly once!
      eq(e20.ammo, c20.ammo); eq(e20.ammo, 0)
      eq(e20.icons, c20.icons); eq(e20.icons, 0)
      eq(e20.mods, c20.mods); eq(e20.mods, 0)
      eq(e20.removeReqs, c20.removeReqs); eq(e20.removeReqs, 1, "R9-1: remove-mod fired exactly once after both drop")
      eq(e20.d9001, 1, "R9-1: icon 9001 destroyed exactly once")
      eq(e20.d9002, 1, "R9-1: icon 9002 destroyed exactly once")
    end

    -- (j) Round 10 R9-2: Strict visual whitelist on non-owned hero 40000 across
    -- RoomPresentation.lua:1419-1435 (SetGoalAngle=315, Grip=99999, ElapsedTimeMultiplier=1.0,
    -- SetUnitProperty, SetAnimation) AND delayed cancel("released") cleanup (NO Grip="Default"!),
    -- covering both pre-existing non-default Grip and external gameplay mutations mid-presentation!
    do
      local heroState = { Grip = 4200, Angle = 90, Speed = 540 }
      local heroGripWrites, heroAngleWrites, heroUnitPropWrites, heroAnimWrites = 0, 0, 0, 0
      local ownedThingWrites, ownedDestroyed = 0, 0
      local nextId = 96000
      local aliveObs = {}
      local pendingWait = nil

      local gR92 = {
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_Combat01" }, Cleared = false },
        GameState = { ReachedTrueEnding = false },
        SessionMapState = {},
        MapState = {},
        AudioState = {},
        ScreenAnchors = {},
        ActiveEnemies = {},
      }
      gR92.thread = function(fn, ...)
        local co = coroutine.create(fn)
        assert(coroutine.resume(co, ...))
        return co
      end
      gR92.wait = function()
        pendingWait = assert(coroutine.running())
        coroutine.yield()
      end
      gR92.waitUnmodified = gR92.wait
      gR92.waitUntil = function() coroutine.yield() end
      gR92.killTaggedThreads = function() end
      gR92.killWaitUntilThreads = function() end
      gR92.CreateScreenObstacle = function() nextId = nextId + 1; aliveObs[nextId] = true; return nextId end
      gR92.CreateScreenComponent = function() local id = gR92.CreateScreenObstacle(); return { Id = id } end
      gR92.IdExists = function(args) return args and args.Id and aliveObs[args.Id] == true or false end
      gR92.Destroy = function(args)
        if type(args) == "table" and args.Id and aliveObs[args.Id] then
          aliveObs[args.Id] = nil
          ownedDestroyed = ownedDestroyed + 1
        end
      end
      gR92.SetThingProperty = function(args)
        if type(args) ~= "table" then return end
        local dst = args.DestinationId or args.Id
        if dst == 40000 then
          if args.Property == "Grip" then
            heroGripWrites = heroGripWrites + 1
            heroState.Grip = args.Value
          end
        elseif dst and aliveObs[dst] then
          ownedThingWrites = ownedThingWrites + 1
        end
      end
      gR92.SetUnitProperty = function(args)
        if type(args) == "table" and (args.DestinationId == 40000 or args.Id == 40000) then
          heroUnitPropWrites = heroUnitPropWrites + 1
          if args.Property == "Speed" then heroState.Speed = args.Value end
        end
      end
      gR92.SetGoalAngle = function(args)
        if type(args) == "table" and (args.Id == 40000 or args.DestinationId == 40000) then
          heroAngleWrites = heroAngleWrites + 1
          heroState.Angle = args.Angle
        end
      end
      gR92.SetAnimation = function(args)
        if type(args) == "table" and args.DestinationId == 40000 then
          heroAnimWrites = heroAnimWrites + 1
        end
      end
      for _, fnName in ipairs({ "FadeIn", "ShowCombatUI", "UnblockCombatUI", "UnlockCameraMotion",
        "SetConfigOption", "StopSpeech", "RemoveFromGroup", "AddToGroup", "SetColor", "SetAlpha" }) do
        gR92[fnName] = function() end
      end

      gR92.DeathPresentation = function(currentRun)
        local ownBg = gR92.CreateScreenObstacle({ Name = "rectangle01" })
        gR92.SetThingProperty({ Property = "SortMode", Value = "Id", DestinationId = ownBg })
        -- Retail RoomPresentation.lua:1419-1435 exact statements on hero 40000:
        gR92.SetGoalAngle({ Id = currentRun.Hero.ObjectId, Angle = 315, CompleteAngle = true })
        gR92.SetThingProperty({ Property = "Grip", Value = 99999, DestinationId = currentRun.Hero.ObjectId })
        gR92.SetThingProperty({ Property = "ElapsedTimeMultiplier", Value = 1.0, DestinationNames = { "HeroTeam" } })
        gR92.SetGoalAngle({ Id = currentRun.Hero.ObjectId, Angle = 315, CompleteAngle = true })
        gR92.SetUnitProperty({ Property = "Speed", Value = 0, DestinationId = currentRun.Hero.ObjectId })
        gR92.SetAnimation({ DestinationId = currentRun.Hero.ObjectId, Name = "MelinoeDeathEscape" })
        gR92.wait(0.05)
        -- Retail line 1541 attempts to write Grip = "Default":
        gR92.SetThingProperty({ Property = "Grip", Value = "Default", DestinationId = currentRun.Hero.ObjectId })
      end

      local gateR92 = Gate.new()
      local cpR92 = CutscenePlay.new()
      CutscenePlay.attach(gateR92, gR92, cpR92)
      CutscenePlay.update(cpR92, gR92, { id = 92, cue = { op = "death", cleared = false } }, 1, function() end, 1)

      -- External gameplay mutates hero Grip & Angle while presentation is yielded!
      heroState.Grip = 7777
      heroState.Angle = 180
      assert(pendingWait and coroutine.resume(pendingWait))
      eq(cpR92.errors, 0, "R9-2: DeathPresentation zero errors")
      eq(cpR92.completed, 1, "R9-2: DeathPresentation completed")

      -- Delayed release cleanup MUST NOT reset Grip="Default" or alter Angle/Speed!
      CutscenePlay.cancel(cpR92, gR92, "released")

      eq(heroGripWrites, 0, "R9-2: ZERO Grip writes on hero 40000 (playback + cleanup)")
      eq(heroAngleWrites, 0, "R9-2: ZERO SetGoalAngle writes on hero 40000")
      eq(heroUnitPropWrites, 0, "R9-2: ZERO SetUnitProperty writes on hero 40000")
      eq(heroState.Grip, 7777, "R9-2: external mid-presentation Grip mutation preserved intact")
      eq(heroState.Angle, 180, "R9-2: external mid-presentation Angle mutation preserved intact")
      eq(heroState.Speed, 540, "R9-2: hero Speed untouched")
      ok(heroAnimWrites >= 1, "R9-2: pure visual SetAnimation on hero still permitted")
      eq(ownedThingWrites, 1, "R9-2: property write on presentation-owned obstacle still permitted")
      eq(ownedDestroyed, 1, "R9-2: presentation-owned obstacle cleanly destroyed on release")
    end

    -- (k) Round 11 R10-1: Cleanup MUST preserve non-owned ScreenAnchors of ALL shapes
    -- (CreateScreenComponent dict table `{ Id = ... }`, scalar ID, non-array dict, and
    -- mixed owned+non-owned ID arrays) while destroying each owned resource exactly ONCE!
    do
      local destroyedCounts = {}
      local nextId = 97000
      local extCompRef = { Id = 77001, Name = "ExternalHudComp", Group = "HUD" }
      local extDictRef = { Kind = "ExternalDict", Label = "KeepMe" }
      local mixedListRef = { 77003 }
      local ownCompId, ownObsId = nil, nil
      local gR101 = {
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_Combat01" }, Cleared = false },
        GameState = { ReachedTrueEnding = false },
        SessionMapState = {},
        MapState = {},
        AudioState = {},
        ScreenAnchors = {
          DeathFxFront = extCompRef,
          DeathBacking = 77002,
          DeathBackground = extDictRef,
          Transition = mixedListRef,
        },
        ActiveEnemies = {},
      }
      gR101.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
      gR101.wait = function() end
      gR101.waitUnmodified = function() end
      gR101.waitUntil = function() end
      gR101.killTaggedThreads = function() end
      gR101.killWaitUntilThreads = function() end
      gR101.CreateScreenObstacle = function() nextId = nextId + 1; return nextId end
      gR101.CreateScreenComponent = function() nextId = nextId + 1; return { Id = nextId, Name = "OwnComp" } end
      -- Deliberately stub IdExists -> true to prove owned resources are still destroyed ONCE!
      gR101.IdExists = function() return true end
      gR101.Destroy = function(args)
        if type(args) ~= "table" then return end
        if args.Id then destroyedCounts[args.Id] = (destroyedCounts[args.Id] or 0) + 1 end
        for _, id in ipairs(args.Ids or {}) do destroyedCounts[id] = (destroyedCounts[id] or 0) + 1 end
      end
      for _, fnName in ipairs({ "FadeIn", "ShowCombatUI", "UnblockCombatUI", "UnlockCameraMotion",
        "SetConfigOption", "StopSpeech", "RemoveFromGroup", "AddToGroup", "SetThingProperty",
        "SetColor", "SetAlpha", "SetAnimation" }) do
        gR101[fnName] = function() end
      end
      gR101.DeathPresentation = function()
        local comp = gR101.CreateScreenComponent({ Name = "DeathFxFront" })
        ownCompId = comp.Id
        gR101.ScreenAnchors.DeathFxFront = comp
        ownObsId = gR101.CreateScreenObstacle({ Name = "DeathBacking" })
        gR101.ScreenAnchors.DeathBacking = ownObsId
      end

      local gateR101 = Gate.new()
      local cpR101 = CutscenePlay.new()
      CutscenePlay.attach(gateR101, gR101, cpR101)
      CutscenePlay.update(cpR101, gR101, { id = 101, cue = { op = "death", cleared = false } }, 1, function() end, 1)
      eq(cpR101.errors, 0, "R10-1: DeathPresentation zero errors")
      eq(cpR101.completed, 1, "R10-1: DeathPresentation completed")
      -- Simulate a mixed array anchor holding BOTH external 77003 and owned ownObsId before release cleanup:
      mixedListRef[#mixedListRef + 1] = ownObsId
      CutscenePlay.cancel(cpR101, gR101, "released")

      eq(gR101.ScreenAnchors.DeathFxFront, extCompRef, "R10-1: external CreateScreenComponent table reference preserved")
      eq(gR101.ScreenAnchors.DeathBacking, 77002, "R10-1: external scalar anchor preserved")
      eq(gR101.ScreenAnchors.DeathBackground, extDictRef, "R10-1: external non-array dict anchor preserved")
      eq(gR101.ScreenAnchors.Transition, mixedListRef, "R10-1: mixed list table reference preserved")
      eq(#mixedListRef, 1, "R10-1: mixed list stripped only owned id and retained external id")
      eq(mixedListRef[1], 77003, "R10-1: external id 77003 retained in mixed list")
      eq(destroyedCounts[77001] or 0, 0, "R10-1: external component 77001 destroyed 0 times")
      eq(destroyedCounts[77002] or 0, 0, "R10-1: external scalar 77002 destroyed 0 times")
      eq(destroyedCounts[77003] or 0, 0, "R10-1: external list element 77003 destroyed 0 times")
      eq(destroyedCounts[ownCompId] or 0, 1, "R10-1: owned component destroyed exactly once")
      eq(destroyedCounts[ownObsId] or 0, 1, "R10-1: owned obstacle destroyed exactly once")
    end

    -- (l) Round 11 R10-2: Semantic subject extraction (Id/Ids only, NEVER DestinationId)
    -- AND retail BiomeMapPresentation H-biome flag Move({ Id = { flag1, flag2 } }) array support!
    do
      local nextId = 98000
      local teleportLog, moveLog = {}, {}
      local ownProp, flag1, flag2 = nil, nil, nil
      local gR102 = {
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "H_PostBoss01" }, ShrineBountiesCompleted = {} },
        GameState = { BiomeMapRecord = {} },
        SessionMapState = {},
        MapState = {},
        AudioState = {},
        ScreenAnchors = {},
        ActiveEnemies = {},
        RoomData = {
          H_PostBoss01 = {
            LeavePostPresentationEvents = {
              { FunctionName = "BiomeMapPresentation", Args = { BiomeStart = "BiomeH", BiomeEnd = "BiomeI" } },
            },
          },
        },
      }
      gR102.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
      gR102.wait = function() end
      gR102.waitUnmodified = function() end
      gR102.waitUntil = function() end
      gR102.killTaggedThreads = function() end
      gR102.killWaitUntilThreads = function() end
      gR102.SpawnObstacle = function() nextId = nextId + 1; return nextId end
      gR102.CreateScreenObstacle = gR102.SpawnObstacle
      gR102.IdExists = function() return false end
      gR102.Destroy = function() end
      gR102.Teleport = function(args) teleportLog[#teleportLog + 1] = args end
      gR102.Move = function(args) moveLog[#moveLog + 1] = args end
      for _, fnName in ipairs({ "FadeIn", "StopSpeech", "LockCamera", "AdjustZoom" }) do
        gR102[fnName] = function() end
      end

      gR102.BiomeMapPresentation = function()
        ownProp = gR102.SpawnObstacle({ Name = "Prop" })
        flag1 = gR102.SpawnObstacle({ Name = "Flag1" })
        flag2 = gR102.SpawnObstacle({ Name = "Flag2" })
        -- 1 & 2. Hostile Teleport / Move of hero 40000 toward owned DestinationId -> MUST be blocked!
        gR102.Teleport({ Id = 40000, DestinationId = ownProp })
        gR102.Move({ Id = 40000, DestinationId = ownProp })
        -- 3. Legitimate Move of owned prop toward hero 40000 -> MUST pass!
        gR102.Move({ Id = ownProp, DestinationId = 40000 })
        -- 4. Retail BiomeMapPresentation.lua:348-352 H-biome flags array in args.Id -> MUST pass!
        gR102.Move({ Id = { flag1, flag2 }, DestinationId = 40000 })
        -- 5. Mixed array { 40000, flag1 } -> MUST pass ONLY { flag1 }, never 40000!
        gR102.Move({ Id = { 40000, flag1 }, DestinationId = 40000 })
      end

      local gateR102 = Gate.new()
      local cpR102 = CutscenePlay.new()
      CutscenePlay.attach(gateR102, gR102, cpR102)
      CutscenePlay.update(cpR102, gR102, { id = 102, cue = { op = "biome_map", key = "H_PostBoss01", biomeStart = "BiomeH", biomeEnd = "BiomeI" } }, 1, function() end, 1)
      eq(cpR102.errors, 0, "R10-2: BiomeMapPresentation zero errors")
      eq(cpR102.completed, 1, "R10-2: BiomeMapPresentation completed")
      eq(#teleportLog, 0, "R10-2: Teleport({ Id = 40000, DestinationId = ownProp }) blocked (0 calls)")
      eq(#moveLog, 3, "R10-2: exactly 3 owned Move calls passed (hero Move blocked)")
      eq(moveLog[1].Id, ownProp, "R10-2: Move({ Id = ownProp, DestinationId = 40000 }) permitted")
      eq(type(moveLog[2].Id), "table", "R10-2: retail H-biome flag array in args.Id permitted")
      eq(#moveLog[2].Id, 2); eq(moveLog[2].Id[1], flag1); eq(moveLog[2].Id[2], flag2)
      eq(type(moveLog[3].Id), "table", "R10-2: mixed array filtered strictly to owned subset")
      eq(#moveLog[3].Id, 1); eq(moveLog[3].Id[1], flag1, "R10-2: hero 40000 stripped from mixed Move Id array")
    end

    -- (m) Round 11 R10-3: Audio ownership isolation (RoomPresentation.lua:1276-1281 +
    -- AudioLogic.lua:172-195 MusicianMusic). Presentation sees empty AudioState = {},
    -- StopAmbientSound({ All = true }) and StopSound on external 79001/79002 are blocked,
    -- while presentation-owned sounds 88001/88002 stop cleanly!
    do
      local playing = { [79001] = true, [79002] = true }
      local stopped, paused, volChanged = {}, {}, {}
      local stopAllAmbient = 0
      local nextSound = 88000
      local ownSound1, ownSound2 = nil, nil
      local realAudio = { SecretMusicId = 79001, AmbientMusicId = 79002 }
      local gR103 = {
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_Combat01" }, Cleared = false },
        GameState = { ReachedTrueEnding = false },
        SessionMapState = {},
        MapState = {},
        AudioState = realAudio,
        ScreenAnchors = {},
        ActiveEnemies = {},
      }
      gR103.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
      gR103.wait = function() end
      gR103.waitUnmodified = function() end
      gR103.waitUntil = function() end
      gR103.killTaggedThreads = function() end
      gR103.killWaitUntilThreads = function() end
      gR103.PlaySound = function() nextSound = nextSound + 1; playing[nextSound] = true; return nextSound end
      gR103.StopSound = function(args)
        if type(args) ~= "table" then return end
        if args.Id then stopped[args.Id] = (stopped[args.Id] or 0) + 1; playing[args.Id] = false end
        for _, id in ipairs(args.Ids or {}) do stopped[id] = (stopped[id] or 0) + 1; playing[id] = false end
      end
      gR103.StopAmbientSound = function(args)
        if type(args) == "table" and args.All then stopAllAmbient = stopAllAmbient + 1; return end
        gR103.StopSound(args)
      end
      gR103.PauseSound = function(args)
        if type(args) == "table" and args.Id then paused[args.Id] = (paused[args.Id] or 0) + 1 end
      end
      gR103.SetVolume = function(args)
        if type(args) == "table" and args.Id then volChanged[args.Id] = (volChanged[args.Id] or 0) + 1 end
      end
      gR103.IdExists = function() return false end
      for _, fnName in ipairs({ "FadeIn", "ShowCombatUI", "UnblockCombatUI", "UnlockCameraMotion",
        "SetConfigOption", "StopSpeech", "RemoveFromGroup", "AddToGroup", "SetThingProperty",
        "SetColor", "SetAlpha", "SetAnimation" }) do
        gR103[fnName] = function() end
      end

      local sawExternalMusic = false
      gR103.DeathPresentation = function()
        -- Retail RoomPresentation.lua:1276-1281:
        sawExternalMusic = (gR103.AudioState.SecretMusicId ~= nil or gR103.AudioState.AmbientMusicId ~= nil)
        gR103.StopAmbientSound({ All = true })
        gR103.StopSound({ Id = gR103.AudioState.SecretMusicId, Duration = 0.25 })
        gR103.StopSound({ Id = gR103.AudioState.AmbientMusicId, Duration = 0.25 })
        gR103.AudioState.SecretMusicId = nil
        gR103.AudioState.AmbientMusicId = nil
        -- Direct hostile attempts on external handles 79001/79002:
        ownSound1 = gR103.PlaySound({ Name = "/SFX/DeathStinger" })
        ownSound2 = gR103.PlaySound({ Name = "/SFX/DeathLoop" })
        gR103.StopSound({ Id = 79001 })
        gR103.StopSound({ Id = 79002 })
        gR103.StopSound({ Ids = { 79001, ownSound1 } })
        gR103.PauseSound({ Id = 79001 })
        gR103.SetVolume({ Id = 79002, Value = 0 })
      end

      local gateR103 = Gate.new()
      local cpR103 = CutscenePlay.new()
      CutscenePlay.attach(gateR103, gR103, cpR103)
      CutscenePlay.update(cpR103, gR103, { id = 103, cue = { op = "death", cleared = false } }, 1, function() end, 1)
      CutscenePlay.cancel(cpR103, gR103, "released")

      eq(cpR103.errors, 0, "R10-3: DeathPresentation zero errors")
      eq(cpR103.completed, 1, "R10-3: DeathPresentation completed")
      eq(sawExternalMusic, false, "R10-3: external AudioState handles invisible inside presentation")
      eq(stopAllAmbient, 0, "R10-3: StopAmbientSound({ All = true }) blocked (0 calls)")
      eq(stopped[79001] or 0, 0, "R10-3: external SecretMusicId 79001 received 0 StopSound calls")
      eq(stopped[79002] or 0, 0, "R10-3: external AmbientMusicId 79002 received 0 StopSound calls")
      eq(paused[79001] or 0, 0, "R10-3: external 79001 received 0 PauseSound calls")
      eq(volChanged[79002] or 0, 0, "R10-3: external 79002 received 0 SetVolume calls")
      eq(playing[79001], true, "R10-3: external 79001 still playing")
      eq(playing[79002], true, "R10-3: external 79002 still playing")
      eq(realAudio.SecretMusicId, 79001, "R10-3: real AudioState.SecretMusicId intact & consistent")
      eq(realAudio.AmbientMusicId, 79002, "R10-3: real AudioState.AmbientMusicId intact & consistent")
      eq(stopped[ownSound1] or 0, 1, "R10-3: presentation-owned sound 1 stopped cleanly once")
      eq(stopped[ownSound2] or 0, 1, "R10-3: presentation-owned sound 2 stopped cleanly on release")
      eq(playing[ownSound1], false); eq(playing[ownSound2], false)
    end

    -- (n) Round 12 R11-1: Isolated AudioState initializes `ActiveSpeechIds = {}` (AudioLogic.lua:6)
    -- and tracks PlaySpeech handles (81010) while protecting external speech 789 & music 79001/79002!
    do
      local now = 0.0
      local timed = {}
      local stoppedSpeech, stoppedSound, cueValues = {}, {}, {}
      local globalStopSpeech = 0
      local ownSpeechRegistered = false
      local realAudio = {
        ActiveSpeechIds = { [789] = true },
        SecretMusicId = 79001,
        AmbientMusicId = 79002,
      }
      local gR111 = {
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_PostBoss01" }, ShrineBountiesCompleted = {} },
        GameState = { BiomeMapRecord = {} },
        SessionMapState = {},
        MapState = {},
        AudioState = realAudio,
        ScreenAnchors = {},
        ActiveEnemies = {},
        RoomData = {
          F_PostBoss01 = {
            LeavePostPresentationEvents = {
              { FunctionName = "BiomeMapPresentation", Args = { BiomeStart = "BiomeF", BiomeEnd = "BiomeG" } },
            },
          },
        },
      }
      gR111.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
      gR111.wait = function(dur, tag)
        timed[#timed + 1] = { co = assert(coroutine.running()), resumeTime = now + (dur or 0), tag = tag or "Untagged" }
        coroutine.yield()
      end
      gR111.waitUnmodified = gR111.wait
      gR111.waitUntil = function() coroutine.yield() end
      gR111.killTaggedThreads = function(tag)
        for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
      end
      gR111.killWaitUntilThreads = function() end
      gR111.PlaySpeech = function() return 81010 end
      gR111.StopSpeech = function(args)
        if type(args) ~= "table" or (args.Id == nil and args.Ids == nil) then
          globalStopSpeech = globalStopSpeech + 1
          return
        end
        if args.Id then stoppedSpeech[args.Id] = (stoppedSpeech[args.Id] or 0) + 1 end
        for _, id in ipairs(args.Ids or {}) do stoppedSpeech[id] = (stoppedSpeech[id] or 0) + 1 end
      end
      gR111.StopSound = function(args)
        if type(args) ~= "table" then return end
        if args.Id then stoppedSound[args.Id] = (stoppedSound[args.Id] or 0) + 1 end
        for _, id in ipairs(args.Ids or {}) do stoppedSound[id] = (stoppedSound[id] or 0) + 1 end
      end
      gR111.SetSoundCueValue = function(args)
        if type(args) == "table" and args.Id then cueValues[args.Id] = (cueValues[args.Id] or 0) + 1 end
      end
      gR111.IdExists = function() return false end
      for _, fnName in ipairs({ "FadeIn", "LockCamera", "AdjustZoom" }) do
        gR111[fnName] = function() end
      end

      gR111.BiomeMapPresentation = function()
        -- Retail BiomeMapPresentation.lua:251 -> AudioLogic.lua:1107-1120:
        gR111.thread(function()
          local speechId = gR111.PlaySpeech({ Name = "/VO/Melinoe_BiomeMap" })
          gR111.AudioState.ActiveSpeechIds[speechId] = true
          ownSpeechRegistered = (gR111.AudioState.ActiveSpeechIds[speechId] == true)
          gR111.SetSoundCueValue({ Names = { "Pitch" }, Id = speechId, Value = 1 })
          -- Hostile attempts to stop external speech 789 / global speech / external music 79001:
          gR111.StopSpeech({ Id = 789, Duration = 0 })
          gR111.StopSpeech({ Duration = 0 })
          gR111.StopSound({ Id = 79001, Duration = 0 })
        end)
        gR111.wait(1.66)
      end

      local gateR111 = Gate.new()
      local cpR111 = CutscenePlay.new()
      CutscenePlay.attach(gateR111, gR111, cpR111)
      CutscenePlay.update(cpR111, gR111, { id = 111, cue = { op = "biome_map", key = "F_PostBoss01", biomeStart = "BiomeF", biomeEnd = "BiomeG" } }, 1, function() end, 1)

      now = 1.67
      while #timed > 0 do
        local item = table.remove(timed, 1)
        if coroutine.status(item.co) == "suspended" then assert(coroutine.resume(item.co)) end
      end

      eq(cpR111.errors, 0, "R11-1: BiomeMapPresentation zero errors (ActiveSpeechIds initialized)")
      eq(cpR111.completed, 1, "R11-1: BiomeMapPresentation completed")
      eq(ownSpeechRegistered, true, "R11-1: own speech 81010 registered in isolated AudioState.ActiveSpeechIds")
      eq(cueValues[81010] or 0, 1, "R11-1: SetSoundCueValue allowed on presentation-owned speech 81010")
      eq(globalStopSpeech, 0, "R11-1: ZERO unscoped global StopSpeech calls (playback + cleanup)")
      eq(stoppedSpeech[789] or 0, 0, "R11-1: external speech 789 received 0 StopSpeech calls")
      eq(stoppedSound[79001] or 0, 0, "R11-1: external music 79001 received 0 StopSound calls")
      eq(stoppedSound[79002] or 0, 0, "R11-1: external music 79002 received 0 StopSound calls")
      eq(realAudio.ActiveSpeechIds[789], true, "R11-1: real AudioState.ActiveSpeechIds[789] intact")
      eq(realAudio.ActiveSpeechIds[81010], nil, "R11-1: real AudioState.ActiveSpeechIds never polluted with 81010")
      eq(realAudio.SecretMusicId, 79001)
      eq(realAudio.AmbientMusicId, 79002)
      eq(stoppedSpeech[81010] or 0, 1, "R11-1: presentation-owned speech 81010 cleanly stopped once on cleanup")
    end

    -- (o) Round 12 R11-2: resetCutsceneVisuals fail-closed on ownedSet + hub_respawn &
    -- hub_post_credits (normal completion AND cancel) preserve external CreateScreenComponent
    -- 9001 written to ScreenAnchors.DeathFxFront while presentation is suspended in wait(0.01)!
    for _, opName in ipairs({ "hub_respawn", "hub_post_credits" }) do
      for _, mode in ipairs({ "complete", "cancel" }) do
        local nextId = 99000
        local destroyed = {}
        local pendingCo = nil
        local ownId = nil
        local gR112 = {
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          HubRoomData = {
            Hub_Main = {
              OnLoadEvents = {
                { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
              },
            },
          },
          SessionState = { MapLoads = 42 },
          AudioState = {},
          ScreenAnchors = {},
          GetUnitDataValue = function() return 540 end,
        }
        gR112.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR112.wait = function() pendingCo = assert(coroutine.running()); coroutine.yield() end
        gR112.waitUnmodified = gR112.wait
        gR112.waitUntil = function() coroutine.yield() end
        gR112.killTaggedThreads = function() end
        gR112.killWaitUntilThreads = function() end
        gR112.notifyExistingWaiters = function() end
        gR112.CreateScreenComponent = function(args)
          if args and args._externalId then return { Id = args._externalId, Name = "ExtHubComp" } end
          nextId = nextId + 1
          return { Id = nextId, Name = "OwnHubComp" }
        end
        gR112.CreateScreenObstacle = function() nextId = nextId + 1; return nextId end
        gR112.SpawnObstacle = gR112.CreateScreenObstacle
        -- Stub IdExists -> true to verify own component is still destroyed strictly ONCE!
        gR112.IdExists = function() return true end
        gR112.Destroy = function(args)
          if type(args) ~= "table" then return end
          if args.Id then destroyed[args.Id] = (destroyed[args.Id] or 0) + 1 end
          for _, id in ipairs(args.Ids or {}) do destroyed[id] = (destroyed[id] or 0) + 1 end
        end
        for _, fnName in ipairs({ "SetUnitProperty", "SetCameraClamp", "UnzeroMouseTether",
          "FadeIn", "AdjustColorGrading", "AdjustFullscreenBloom", "SetColor", "SetAlpha",
          "SetAnimation", "PanCamera", "LockCamera", "ShowCombatUI" }) do
          gR112[fnName] = function() end
        end
        local body = function()
          local comp = gR112.CreateScreenComponent({ Name = "HubOwnBacking" })
          ownId = comp.Id
          gR112.ScreenAnchors.DeathBacking = comp
          gR112.wait(0.01)
        end
        gR112.StartDeathLoopPresentation = body
        gR112.HubPostCreditsStartPresentation = body

        local gateR112 = Gate.new()
        Gate.install(gateR112, gR112, "load")
        Gate.setMode(gateR112, gR112, "local")
        local cpR112 = CutscenePlay.new()
        CutscenePlay.attach(gateR112, gR112, cpR112)

        CutscenePlay.update(cpR112, gR112, {
          id = 112, cue = { op = opName, load = 42, allowSkip = true },
        }, 1, function() end, 1, { localMode = true, hubMode = "local", loading = false })

        -- While presentation is yielded in wait(0.01), EXTERNAL code creates component 9001
        -- and stores it in real ScreenAnchors.DeathFxFront!
        local extComp = gR112.CreateScreenComponent({ _externalId = 9001 })
        gR112.ScreenAnchors.DeathFxFront = extComp

        if mode == "complete" then
          assert(pendingCo and coroutine.resume(pendingCo))
          eq(cpR112.completed, 1, "R11-2 (" .. opName .. "/complete): completed == 1")
        else
          CutscenePlay.cancel(cpR112, gR112, "skipped")
          eq(cpR112.cancelled, 1, "R11-2 (" .. opName .. "/cancel): cancelled == 1")
        end

        eq(cpR112.errors, 0, "R11-2 (" .. opName .. "/" .. mode .. "): zero errors")
        eq(destroyed[9001] or 0, 0, "R11-2 (" .. opName .. "/" .. mode .. "): external component 9001 received 0 Destroy calls")
        eq(gR112.ScreenAnchors.DeathFxFront, extComp, "R11-2 (" .. opName .. "/" .. mode .. "): real ScreenAnchors.DeathFxFront reference preserved")
        eq(destroyed[ownId] or 0, 1, "R11-2 (" .. opName .. "/" .. mode .. "): own hub component destroyed strictly once")
        eq(gR112.ScreenAnchors.DeathBacking, nil, "R11-2 (" .. opName .. "/" .. mode .. "): own ScreenAnchors.DeathBacking cleared")
        Gate.uninstall(gateR112, gR112)
      end
    end

    -- (p) Round 13 R12-1: Controlled experiment for LastLinePlayed, SessionState.GlobalCooldowns,
    -- DeferredPlayVoiceLines, and UiHelper.NIL_VIEW (AudioLogic.lua:850, 1025-1051 + UtilityLogic.lua:859-864).
    -- Covers both non-nil initial LastLinePlayed AND nil initial LastLinePlayed (NIL_VIEW) +
    -- external mid-wait legitimate gameplay updates!
    do
      local function runVoiceCooldownExperiment(withPresentation, initialLastLine, externalMidWaitUpdate)
        local now = 1.0
        local timed = {}
        local realSessionState = { GlobalCooldowns = {}, MapLoads = 5 }
        local gR121 = {
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_PostBoss01" }, ShrineBountiesCompleted = {} },
          GameState = { BiomeMapRecord = {} },
          SessionMapState = {},
          MapState = {},
          SessionState = realSessionState,
          LastLinePlayed = initialLastLine,
          DeferredPlayVoiceLines = {},
          AudioState = { ActiveSpeechIds = {} },
          ScreenAnchors = {},
          ActiveEnemies = {},
          RoomData = {
            F_PostBoss01 = {
              LeavePostPresentationEvents = {
                { FunctionName = "BiomeMapPresentation", Args = { BiomeStart = "BiomeF", BiomeEnd = "BiomeG" } },
              },
            },
          },
        }
        -- Retail UtilityLogic.lua:859-864 CheckCooldownNoTrigger:
        local function checkCooldownNoTrigger(name, duration)
          local last = gR121.SessionState.GlobalCooldowns[name]
          if last == nil then return true end
          return (now - last) >= duration
        end
        gR121.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR121.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), resumeTime = now + (dur or 0), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR121.waitUnmodified = gR121.wait
        gR121.waitUntil = function() coroutine.yield() end
        gR121.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
        end
        gR121.killWaitUntilThreads = function() end
        gR121.PlaySpeech = function() return 82010 end
        gR121.StopSpeech = function() end
        gR121.IdExists = function() return false end
        for _, fnName in ipairs({ "FadeIn", "LockCamera", "AdjustZoom" }) do gR121[fnName] = function() end end

        local presSawOwnLineAfterWait = nil
        gR121.BiomeMapPresentation = function()
          -- Retail AudioLogic.lua:850 + 1025-1051:
          local sid = gR121.PlaySpeech({ Name = "/VO/MelinoeField_2533" })
          gR121.AudioState.ActiveSpeechIds[sid] = true
          gR121.LastLinePlayed = "/VO/MelinoeField_2533"
          gR121.SessionState.GlobalCooldowns["LeftBiomeSpeech"] = now
          gR121.SessionState.GlobalCooldowns["/VO/MelinoeField_2533"] = now
          gR121.DeferredPlayVoiceLines[#gR121.DeferredPlayVoiceLines + 1] = { Cue = "/VO/Deferred" }
          gR121.wait(1.0)
          presSawOwnLineAfterWait = gR121.LastLinePlayed
        end

        local gateR121 = Gate.new()
        local cpR121 = CutscenePlay.new()
        CutscenePlay.attach(gateR121, gR121, cpR121)

        if withPresentation then
          CutscenePlay.update(cpR121, gR121, { id = 121, cue = { op = "biome_map", key = "F_PostBoss01", biomeStart = "BiomeF", biomeEnd = "BiomeG" } }, 1, function() end, 1)
        end

        -- At t = 1.5s (while presentation is yielded in wait(1.0)), external gameplay may update!
        now = 1.5
        if externalMidWaitUpdate then
          gR121.LastLinePlayed = "/VO/External_MidWait"
          gR121.SessionState.GlobalCooldowns["ExternalCd"] = 1.5
        end

        now = 3.1
        while #timed > 0 do
          local item = table.remove(timed, 1)
          if item.resumeTime < now and coroutine.status(item.co) == "suspended" then
            assert(coroutine.resume(item.co))
          end
        end

        if withPresentation then
          eq(cpR121.errors, 0, "R12-1: BiomeMapPresentation zero errors")
          eq(cpR121.completed, 1, "R12-1: BiomeMapPresentation completed")
          eq(presSawOwnLineAfterWait, "/VO/MelinoeField_2533", "R12-1: presentation retained private LastLinePlayed across wait()")
        end
        return {
          lastLine = gR121.LastLinePlayed,
          leftBiomeCd = realSessionState.GlobalCooldowns["LeftBiomeSpeech"],
          fieldCd = realSessionState.GlobalCooldowns["/VO/MelinoeField_2533"],
          extCd = realSessionState.GlobalCooldowns["ExternalCd"],
          canTriggerLeftBiome = checkCooldownNoTrigger("LeftBiomeSpeech", 10),
          deferredLen = #gR121.DeferredPlayVoiceLines,
        }
      end

      -- Case A: Control vs Experimental (initial LastLinePlayed = "/VO/Melinoe_0071", no mid-wait external update)
      local ctrlA = runVoiceCooldownExperiment(false, "/VO/Melinoe_0071", false)
      local expA = runVoiceCooldownExperiment(true, "/VO/Melinoe_0071", false)
      eq(expA.lastLine, ctrlA.lastLine, "R12-1: real LastLinePlayed matches control")
      eq(expA.lastLine, "/VO/Melinoe_0071")
      eq(expA.leftBiomeCd, ctrlA.leftBiomeCd, "R12-1: LeftBiomeSpeech cooldown untouched")
      eq(expA.leftBiomeCd, nil)
      eq(expA.fieldCd, nil, "R12-1: line cooldown untouched")
      eq(expA.canTriggerLeftBiome, ctrlA.canTriggerLeftBiome, "R12-1: CheckCooldownNoTrigger('LeftBiomeSpeech', 10) matches control")
      eq(expA.canTriggerLeftBiome, true)
      eq(expA.deferredLen, 0, "R12-1: real DeferredPlayVoiceLines untouched")

      -- Case B: Initial LastLinePlayed == nil (UiHelper.NIL_VIEW) + no external update -> restores nil cleanly!
      local expNil = runVoiceCooldownExperiment(true, nil, false)
      eq(expNil.lastLine, nil, "R12-1: UiHelper.NIL_VIEW restores real LastLinePlayed back to nil")
      eq(expNil.canTriggerLeftBiome, true)

      -- Case C: External gameplay legitimately updates LastLinePlayed & cooldown while presentation is yielded!
      local ctrlC = runVoiceCooldownExperiment(false, "/VO/Melinoe_0071", true)
      local expC = runVoiceCooldownExperiment(true, "/VO/Melinoe_0071", true)
      eq(expC.lastLine, ctrlC.lastLine, "R12-1: external mid-wait LastLinePlayed update preserved")
      eq(expC.lastLine, "/VO/External_MidWait")
      eq(expC.extCd, 1.5, "R12-1: external mid-wait GlobalCooldowns update preserved")
      eq(expC.leftBiomeCd, nil, "R12-1: presentation cooldown still never leaked")
      eq(expC.canTriggerLeftBiome, true)
    end

    -- (q) Round 13 R12-2: (a) makeHubCleanup strictly checks ownedSoundIds before stopping/clearing
    -- AudioState.RespawnSoundId (protecting external handle 95001 while stopping own 94001 once);
    -- (b) resetCutsceneVisuals with ownedSet == nil and stopSpeech == true is strictly fail-closed!
    for _, opName in ipairs({ "hub_respawn", "hub_post_credits" }) do
      for _, mode in ipairs({ "complete", "cancel" }) do
        local playing = { [95001] = true }
        local stopped = {}
        local pendingCo = nil
        local realAudio = {}
        local gR122 = {
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          HubRoomData = {
            Hub_Main = {
              OnLoadEvents = {
                { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
              },
            },
          },
          SessionState = { MapLoads = 43 },
          AudioState = realAudio,
          ScreenAnchors = {},
          GetUnitDataValue = function() return 540 end,
        }
        gR122.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR122.wait = function() pendingCo = assert(coroutine.running()); coroutine.yield() end
        gR122.waitUnmodified = gR122.wait
        gR122.waitUntil = function() coroutine.yield() end
        gR122.killTaggedThreads = function() end
        gR122.killWaitUntilThreads = function() end
        gR122.notifyExistingWaiters = function() end
        gR122.PlaySound = function() playing[94001] = true; return 94001 end
        gR122.StopSound = function(args)
          if type(args) == "table" and args.Id then
            stopped[args.Id] = (stopped[args.Id] or 0) + 1
            playing[args.Id] = false
          end
        end
        gR122.IdExists = function() return false end
        for _, fnName in ipairs({ "SetUnitProperty", "SetCameraClamp", "UnzeroMouseTether",
          "FadeIn", "AdjustColorGrading", "AdjustFullscreenBloom", "SetColor", "SetAlpha",
          "SetAnimation", "PanCamera", "LockCamera", "ShowCombatUI" }) do
          gR122[fnName] = function() end
        end
        local body = function()
          local sid = gR122.PlaySound({ Name = "/SFX/RespawnAmbience" })
          gR122.AudioState.RespawnSoundId = sid
          gR122.wait(0.01)
        end
        gR122.StartDeathLoopPresentation = body
        gR122.HubPostCreditsStartPresentation = body

        local gateR122 = Gate.new()
        Gate.install(gateR122, gR122, "load")
        Gate.setMode(gateR122, gR122, "local")
        local cpR122 = CutscenePlay.new()
        CutscenePlay.attach(gateR122, gR122, cpR122)

        CutscenePlay.update(cpR122, gR122, {
          id = 122, cue = { op = opName, load = 43, allowSkip = true },
        }, 1, function() end, 1, { localMode = true, hubMode = "local", loading = false })

        -- While yielded, EXTERNAL code sets real AudioState.RespawnSoundId = 95001!
        realAudio.RespawnSoundId = 95001

        if mode == "complete" then
          assert(pendingCo and coroutine.resume(pendingCo))
          eq(cpR122.completed, 1)
        else
          CutscenePlay.cancel(cpR122, gR122, "skipped")
          eq(cpR122.cancelled, 1)
        end
        eq(cpR122.errors, 0, "R12-2 (" .. opName .. "/" .. mode .. "): zero errors")
        eq(stopped[95001] or 0, 0, "R12-2 (" .. opName .. "/" .. mode .. "): external RespawnSoundId 95001 stopped 0 times")
        eq(playing[95001], true, "R12-2 (" .. opName .. "/" .. mode .. "): external 95001 still playing")
        eq(realAudio.RespawnSoundId, 95001, "R12-2 (" .. opName .. "/" .. mode .. "): real AudioState.RespawnSoundId 95001 preserved")
        eq(stopped[94001] or 0, 1, "R12-2 (" .. opName .. "/" .. mode .. "): own hub sound 94001 stopped strictly once")
        eq(playing[94001], false)
        Gate.uninstall(gateR122, gR122)
      end
    end

    -- R12-2(b): Direct call to resetCutsceneVisuals with ownedSet == nil and stopSpeech == true
    -- MUST be strictly fail-closed: 0 global StopSpeech calls and 0 ScreenAnchors mutations!
    do
      local stopSpeechCalls, destroyCalls = 0, 0
      local extAnchor = { Id = 96001, Name = "KeepAnchor" }
      local gFailClosed = {
        ScreenAnchors = { DeathFxFront = extAnchor, Interstitial = 96002 },
        StopSpeech = function() stopSpeechCalls = stopSpeechCalls + 1 end,
        Destroy = function() destroyCalls = destroyCalls + 1 end,
        IdExists = function() return true end,
        FadeIn = function() end,
      }
      CutscenePlay._resetCutsceneVisuals(gFailClosed, nil, {
        anchors = { "DeathFxFront", "Interstitial" },
        ownedSet = nil,
        stopSpeech = true,
      })
      eq(stopSpeechCalls, 0, "R12-2(b): resetCutsceneVisuals(ownedSet=nil, stopSpeech=true) emits 0 global StopSpeech calls")
      eq(destroyCalls, 0, "R12-2(b): resetCutsceneVisuals(ownedSet=nil) destroys 0 anchors")
      eq(gFailClosed.ScreenAnchors.DeathFxFront, extAnchor, "R12-2(b): external component anchor preserved")
      eq(gFailClosed.ScreenAnchors.Interstitial, 96002, "R12-2(b): external scalar anchor preserved")
    end

    -- (r) Round 14 R13-1: mode=local retail Hub_Main hooks (onRetailHubPresentation) share the
    -- exact same runWithScopedGlobals + buildCutsceneGlobalViews + makeHubScopedOverrides isolation
    -- as playHubRespawn! Covers StartDeathLoopPresentation & HubPostCreditsStartPresentation
    -- across BOTH normal completion and mid-wait cancel (4 paths).
    for _, fnName in ipairs({ "StartDeathLoopPresentation", "HubPostCreditsStartPresentation" }) do
      for _, mode in ipairs({ "complete", "cancel" }) do
        local playing = { [79002] = true }
        local stopped = {}
        local pendingCo = nil
        local realAudio = {}
        local realArgs = { PortraitArgs = { Tag = "orig" } }
        local gR131 = {
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          SessionState = { MapLoads = 55 },
          AudioState = realAudio,
          ScreenAnchors = {},
          GetUnitDataValue = function() return 540 end,
        }
        gR131.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR131.wait = function() pendingCo = assert(coroutine.running()); coroutine.yield() end
        gR131.waitUnmodified = gR131.wait
        gR131.waitUntil = function() coroutine.yield() end
        gR131.killTaggedThreads = function() end
        gR131.killWaitUntilThreads = function() end
        gR131.notifyExistingWaiters = function() end
        gR131.PlaySound = function() playing[87000] = true; return 87000 end
        gR131.StopSound = function(args)
          if type(args) == "table" and args.Id then
            stopped[args.Id] = (stopped[args.Id] or 0) + 1
            playing[args.Id] = false
          end
        end
        gR131.IdExists = function() return false end
        for _, noopFn in ipairs({ "SetUnitProperty", "SetCameraClamp", "UnzeroMouseTether",
          "FadeIn", "AdjustColorGrading", "AdjustFullscreenBloom", "SetColor", "SetAlpha",
          "SetAnimation", "PanCamera", "LockCamera", "ShowCombatUI" }) do
          gR131[noopFn] = function() end
        end
        local retailBody = function(_, pArgs)
          local sid = gR131.PlaySound({ Name = "/Music/HubRespawn" })
          gR131.AudioState.RespawnSoundId = sid
          gR131.AudioState.PostCreditsMusicId = sid
          if type(pArgs) == "table" and type(pArgs.PortraitArgs) == "table" then
            pArgs.PortraitArgs.Tag = "mutated_in_retail_hub"
          end
          gR131.wait(0.01)
        end
        gR131.StartDeathLoopPresentation = retailBody
        gR131.HubPostCreditsStartPresentation = retailBody

        local gateR131 = Gate.new()
        Gate.install(gateR131, gR131, "load")
        Gate.setMode(gateR131, gR131, "local")
        local cpR131 = CutscenePlay.new()
        CutscenePlay.attach(gateR131, gR131, cpR131)

        -- Invoke retail Hub entry directly through Hooks in mode=local!
        gR131.thread(function()
          gR131[fnName](gR131.CurrentRun, realArgs)
        end)
        -- During first wait yield: real AudioState MUST NOT be polluted by 87000!
        eq(realAudio.PostCreditsMusicId, nil, "R13-1 (" .. fnName .. "/" .. mode .. "): real PostCreditsMusicId nil during wait")
        eq(realAudio.RespawnSoundId, nil, "R13-1 (" .. fnName .. "/" .. mode .. "): real RespawnSoundId nil during wait")
        -- External code now writes RespawnSoundId = 79002 while yielded!
        realAudio.RespawnSoundId = 79002

        if mode == "complete" then
          assert(pendingCo and coroutine.resume(pendingCo))
          eq(cpR131.completed, 1)
        else
          CutscenePlay.cancel(cpR131, gR131, "skipped")
          eq(cpR131.cancelled, 1)
        end
        eq(cpR131.errors, 0, "R13-1 (" .. fnName .. "/" .. mode .. "): zero errors")
        eq(stopped[79002] or 0, 0, "R13-1 (" .. fnName .. "/" .. mode .. "): external 79002 stopped 0 times")
        eq(playing[79002], true, "R13-1 (" .. fnName .. "/" .. mode .. "): external 79002 still playing")
        eq(realAudio.RespawnSoundId, 79002, "R13-1 (" .. fnName .. "/" .. mode .. "): real RespawnSoundId 79002 preserved")
        eq(realAudio.PostCreditsMusicId, nil, "R13-1 (" .. fnName .. "/" .. mode .. "): real PostCreditsMusicId stays nil")
        eq(realArgs.PortraitArgs.Tag, "orig", "R13-1/R13-3: caller table argument never mutated")
        eq(stopped[87000] or 0, 1, "R13-1 (" .. fnName .. "/" .. mode .. "): own hub sound 87000 stopped strictly once")
        eq(playing[87000], false)
        Gate.uninstall(gateR131, gR131)
      end
    end

    -- (s) Round 14 R13-2 & R13-3: RunInterstitialPresentation (UIData.lua:2283-2314 + UIPresentation.lua:259)
    -- MUST NOT resume externally paused music (79002), MUST NOT clear external SessionMapState.PlayingInterstitial,
    -- and MUST NOT mutate global RunIntroData[1].Animations[1].Id or QuestData.InterstitialData!
    for _, case in ipairs({
      { tbl = "RunIntroData", idx = 1, key = "Intro_Hades", mode = "complete" },
      { tbl = "RunIntroData", idx = 1, key = "Intro_Hades", mode = "cancel" },
      { tbl = "QuestData", key = "QuestTest", mode = "complete" },
    }) do
      local musicPaused = true
      local resumeSound79002 = 0
      local pendingCo = nil
      local nextObs = 9101
      local destroyed = {}
      local realSms = {}
      local realIntroEntry = { Header = "Intro_Hades", Animations = { { Name = "IntroAnim" } } }
      local realQuestInter = { Header = "QuestHdr", Animations = { { Name = "QuestAnim" } } }
      local gR132 = {
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_Opening01" } },
        GameState = { TextLinesRecord = {} },
        SessionMapState = realSms,
        AudioState = { MusicId = 79002 },
        ScreenAnchors = {},
        RunIntroData = { realIntroEntry },
        QuestData = { QuestTest = { InterstitialData = realQuestInter } },
      }
      gR132.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
      gR132.wait = function() pendingCo = assert(coroutine.running()); coroutine.yield() end
      gR132.waitUnmodified = gR132.wait
      gR132.waitUntil = function() coroutine.yield() end
      gR132.killTaggedThreads = function() end
      gR132.killWaitUntilThreads = function() end
      gR132.CreateScreenObstacle = function() nextObs = nextObs + 1; return nextObs end
      gR132.IdExists = function() return true end
      gR132.Destroy = function(args)
        if type(args) == "table" and args.Id then destroyed[args.Id] = (destroyed[args.Id] or 0) + 1 end
      end
      gR132.PauseMusic = function() musicPaused = true end
      gR132.ResumeMusic = function()
        musicPaused = false
        resumeSound79002 = resumeSound79002 + 1
      end
      for _, noopFn in ipairs({ "FadeIn", "FadeOut", "AltAspectRatioFramesShow", "AltAspectRatioFramesHide",
        "UnblockCombatUI", "ShowCombatUI", "ToggleCombatControl", "AddInputBlock", "RemoveInputBlock",
        "StopSpeech" }) do
        gR132[noopFn] = function() end
      end
      local createdAnimId = nil
      gR132.RunInterstitialPresentation = function(data)
        gR132.SessionMapState.PlayingInterstitial = true
        gR132.PauseMusic()
        -- Retail UIPresentation.lua:259 writes AnimationData.Id = CreateScreenObstacle(...) directly onto `data`!
        createdAnimId = gR132.CreateScreenObstacle({ Name = "BlankObstacle" })
        data.Animations[1].Id = createdAnimId
        gR132.wait(1.0, "RunInterstitial")
        gR132.Destroy({ Id = data.Animations[1].Id })
        gR132.ResumeMusic()
        gR132.SessionMapState.PlayingInterstitial = nil
      end

      local gateR132 = Gate.new()
      local cpR132 = CutscenePlay.new()
      CutscenePlay.attach(gateR132, gR132, cpR132)
      CutscenePlay.update(cpR132, gR132, {
        id = 132,
        cue = { op = "interstitial", tbl = case.tbl, idx = case.idx, key = case.key, allowSkip = true },
      }, 1, function() end, 1)

      -- Checkpoint 1 (first update, while yielded): shared global data tables MUST NOT be mutated!
      eq(realIntroEntry.Animations[1].Id, nil, "R13-3 (" .. case.tbl .. "/" .. case.mode .. "): RunIntroData untouched on first update")
      eq(realQuestInter.Animations[1].Id, nil, "R13-3 (" .. case.tbl .. "/" .. case.mode .. "): QuestData untouched on first update")
      -- External code sets SessionMapState.PlayingInterstitial = true while yielded!
      realSms.PlayingInterstitial = true

      if case.mode == "complete" then
        assert(pendingCo and coroutine.resume(pendingCo))
        eq(cpR132.completed, 1)
      else
        CutscenePlay.cancel(cpR132, gR132, "skipped")
        eq(cpR132.cancelled, 1)
      end
      eq(cpR132.errors, 0, "R13-2/R13-3 (" .. case.tbl .. "/" .. case.mode .. "): zero errors")
      eq(resumeSound79002, 0, "R13-2 (" .. case.tbl .. "/" .. case.mode .. "): ResumeMusic / ResumeSound(79002) == 0")
      eq(musicPaused, true, "R13-2 (" .. case.tbl .. "/" .. case.mode .. "): external MusicPaused remains true")
      eq(realSms.PlayingInterstitial, true, "R13-2 (" .. case.tbl .. "/" .. case.mode .. "): external SessionMapState.PlayingInterstitial preserved")
      eq(realIntroEntry.Animations[1].Id, nil, "R13-3 (" .. case.tbl .. "/" .. case.mode .. "): RunIntroData[1].Animations[1].Id stays nil")
      eq(realQuestInter.Animations[1].Id, nil, "R13-3 (" .. case.tbl .. "/" .. case.mode .. "): QuestData.InterstitialData stays clean")
      ok((destroyed[createdAnimId] or 0) >= 1, "R13-2/R13-3: presentation's own interstitial obstacle destroyed")
    end

    -- (t) Round 14 R13-4: Synchronous thread(child) after parent mutates scalar LastLinePlayed
    -- MUST capture top frame before push/pop so child AND returning parent both read "private",
    -- while external sees "base" (or nil -> external replacement) during wait and after exit!
    do
      local function runSyncChildScalarTest(initialVal, externalReplacement)
        local pendingParent = nil
        local gR134 = {
          LastLinePlayed = initialVal,
          thread = function(fn, ...)
            local co = coroutine.create(fn)
            assert(coroutine.resume(co, ...))
            return co
          end,
          wait = function()
            pendingParent = assert(coroutine.running())
            coroutine.yield()
          end,
          killTaggedThreads = function() end,
          killWaitUntilThreads = function() end,
        }
        local childSaw, parentAfterSpawn, parentAfterWait = nil, nil, nil
        gR134.thread(function()
          local views = {
            LastLinePlayed = (gR134.LastLinePlayed ~= nil) and gR134.LastLinePlayed or UiHelper.NIL_VIEW,
          }
          UiHelper.runWithScopedGlobals(gR134, views, {}, function()
            gR134.LastLinePlayed = "private"
            gR134.thread(function()
              childSaw = gR134.LastLinePlayed
            end)
            parentAfterSpawn = gR134.LastLinePlayed
            gR134.wait(0.05)
            parentAfterWait = gR134.LastLinePlayed
          end)
        end)
        -- During wait: external MUST see original value!
        eq(gR134.LastLinePlayed, initialVal, "R13-4: external sees original value during wait")
        if externalReplacement ~= nil then
          gR134.LastLinePlayed = externalReplacement
        end
        assert(pendingParent and coroutine.resume(pendingParent))
        eq(childSaw, "private", "R13-4: synchronous read-only child saw parent's 'private' scalar write")
        eq(parentAfterSpawn, "private", "R13-4: parent retained 'private' immediately after child returned")
        eq(parentAfterWait, "private", "R13-4: parent retained 'private' after wait() resume")
        eq(gR134.LastLinePlayed, (externalReplacement ~= nil) and externalReplacement or initialVal,
          "R13-4: external real LastLinePlayed restored cleanly after exit")
      end
      runSyncChildScalarTest("base", nil)
      runSyncChildScalarTest(nil, nil)
      runSyncChildScalarTest(nil, "ext_replaced")
      runSyncChildScalarTest("base", "ext_replaced")
    end

    -- (u) Round 15 R14-1: Skipping retail Hub presentation (StartDeathLoopPresentation /
    -- HubPostCreditsStartPresentation) at EITHER wait #1 OR wait #2 MUST kill ONLY the
    -- inner presentation coroutine and wake outer StartDeathLoop (DeathLoopLogic.lua:269-285)
    -- so it waits for real input and unlocks DeathLoopStart while keeping other locks!
    for _, fnName in ipairs({ "StartDeathLoopPresentation", "HubPostCreditsStartPresentation" }) do
      for _, skipAt in ipairs({ 1, 2 }) do
        local timed = {}
        local combatLocks = { OtherLock = true }
        local afterWait1, afterWait2 = false, false
        local waitingRealInput, loopFinished = false, false
        local gR141 = {
          _eventListeners = {},
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          SessionState = { MapLoads = 61 },
          AudioState = {},
          ScreenAnchors = {},
        }
        gR141.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR141.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR141.waitUnmodified = gR141.wait
        gR141.waitUntil = function(ev, tag)
          local list = gR141._eventListeners[ev]
          if not list then list = {}; gR141._eventListeners[ev] = list end
          list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR141.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
        end
        gR141.killWaitUntilThreads = function(ev) gR141._eventListeners[ev] = nil end
        gR141.notifyExistingWaiters = function(ev)
          local list = gR141._eventListeners[ev]
          gR141._eventListeners[ev] = nil
          for _, entry in ipairs(list or {}) do
            if coroutine.status(entry.Thread) == "suspended" then assert(coroutine.resume(entry.Thread)) end
          end
        end
        gR141.ToggleCombatControl = function(_, on, name)
          if on then combatLocks[name] = nil else combatLocks[name] = true end
        end
        gR141.IdExists = function() return false end
        for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
          "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
          gR141[noopFn] = function() end
        end
        local presBody = function()
          gR141.wait(0.5)
          afterWait1 = true
          gR141.wait(0.5)
          afterWait2 = true
        end
        gR141.StartDeathLoopPresentation = presBody
        gR141.HubPostCreditsStartPresentation = presBody

        local gateR141 = Gate.new()
        Gate.install(gateR141, gR141, "load")
        Gate.setMode(gateR141, gR141, "local")
        local cpR141 = CutscenePlay.new()
        CutscenePlay.attach(gateR141, gR141, cpR141)

        -- Retail DeathLoopLogic.lua:269-285 outer StartDeathLoop coroutine:
        gR141.thread(function()
          gR141.ToggleCombatControl({ "Rush", "Attack1" }, false, "DeathLoopStart")
          gR141[fnName](gR141.CurrentRun, {})
          waitingRealInput = true
          gR141.waitUntil("PlayerMoveInput")
          gR141.ToggleCombatControl({ "Rush", "Attack1" }, true, "DeathLoopStart")
          loopFinished = true
        end)

        eq(combatLocks.DeathLoopStart, true, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): DeathLoopStart locked initially")
        if skipAt == 2 then
          -- Advance past wait #1 into wait #2 before skipping!
          local item = table.remove(timed, 1)
          assert(item and coroutine.resume(item.co))
          eq(afterWait1, true, "R14-1 (" .. fnName .. "/w2): reached wait #2")
        end
        -- Trigger online cutscene skip!
        CutscenePlay.cancel(cpR141, gR141, "skipped")
        eq(cpR141.errors, 0, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): zero errors on skip")
        eq(waitingRealInput, true, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): outer StartDeathLoop woke and reached post-presentation input wait")
        eq(combatLocks.DeathLoopStart, true, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): DeathLoopStart stays locked until real player input")
        eq(combatLocks.OtherLock, true, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): unrelated OtherLock untouched")
        -- Deliver real player input -> StartDeathLoop unlocks DeathLoopStart cleanly!
        gR141.notifyExistingWaiters("PlayerMoveInput")
        eq(loopFinished, true, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): StartDeathLoop completed lines 280-285")
        eq(combatLocks.DeathLoopStart, nil, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): DeathLoopStart unlocked cleanly (no permanent deadlock)")
        eq(combatLocks.OtherLock, true, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): unrelated OtherLock still preserved")
        -- Stale inner presentation tail NEVER ran!
        eq(afterWait2, false, "R14-1 (" .. fnName .. "/w" .. skipAt .. "): skipped inner presentation body never ran")
        if skipAt == 1 then eq(afterWait1, false) end
        Gate.uninstall(gateR141, gR141)
      end
    end

    -- (v) Round 15 R14-2 + R14-4: Hub cleanup & cancel MUST NOT touch external "MelAwake" /
    -- "ReattachCameraOnInput" event queues AND MUST NOT overwrite external hero Speed=777 /
    -- CollideWithObstacles=false!
    for _, opName in ipairs({ "hub_respawn", "hub_post_credits" }) do
      for _, mode in ipairs({ "complete", "cancel" }) do
        local timed = {}
        local melAwakeRuns, reattachRuns = 0, 0
        local heroState = { Speed = 445, CollideWithObstacles = true }
        local heroUnitPropWrites = 0
        local gR142 = {
          _eventListeners = {},
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          HubRoomData = {
            Hub_Main = {
              OnLoadEvents = {
                { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
              },
            },
          },
          SessionState = { MapLoads = 62 },
          AudioState = {},
          ScreenAnchors = {},
          GetUnitDataValue = function() return 445 end,
        }
        gR142.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR142.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR142.waitUnmodified = gR142.wait
        gR142.waitUntil = function(ev, tag)
          local list = gR142._eventListeners[ev]
          if not list then list = {}; gR142._eventListeners[ev] = list end
          list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR142.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
        end
        gR142.killWaitUntilThreads = function(ev) gR142._eventListeners[ev] = nil end
        gR142.notifyExistingWaiters = function(ev)
          local list = gR142._eventListeners[ev]
          gR142._eventListeners[ev] = nil
          for _, entry in ipairs(list or {}) do
            if coroutine.status(entry.Thread) == "suspended" then assert(coroutine.resume(entry.Thread)) end
          end
        end
        gR142.SetUnitProperty = function(args)
          if type(args) == "table" and (args.DestinationId == 40000 or args.Id == 40000) then
            heroUnitPropWrites = heroUnitPropWrites + 1
            heroState[args.Property] = args.Value
          end
        end
        gR142.IdExists = function() return false end
        for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
          "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
          gR142[noopFn] = function() end
        end
        local hubBody = function(run)
          gR142.SetUnitProperty({ Property = "Speed", Value = 0, DestinationId = run.Hero.ObjectId })
          gR142.SetUnitProperty({ Property = "CollideWithObstacles", Value = false, DestinationId = run.Hero.ObjectId })
          gR142.wait(0.1)
          gR142.SetUnitProperty({ Property = "Speed", Value = 445, DestinationId = run.Hero.ObjectId })
          gR142.SetUnitProperty({ Property = "CollideWithObstacles", Value = true, DestinationId = run.Hero.ObjectId })
        end
        gR142.StartDeathLoopPresentation = hubBody
        gR142.HubPostCreditsStartPresentation = hubBody

        -- External listeners on "MelAwake" & "ReattachCameraOnInput" registered BEFORE presentation!
        gR142.thread(function() gR142.waitUntil("MelAwake"); melAwakeRuns = melAwakeRuns + 1 end)
        gR142.thread(function() gR142.waitUntil("ReattachCameraOnInput"); reattachRuns = reattachRuns + 1 end)

        local gateR142 = Gate.new()
        Gate.install(gateR142, gR142, "load")
        Gate.setMode(gateR142, gR142, "local")
        local cpR142 = CutscenePlay.new()
        CutscenePlay.attach(gateR142, gR142, cpR142)

        CutscenePlay.update(cpR142, gR142, {
          id = 142, cue = { op = opName, load = 62, allowSkip = true },
        }, 1, function() end, 1, { localMode = true, hubMode = "local", loading = false })

        -- While yielded, external gameplay changes hero Speed=777 & CollideWithObstacles=false!
        heroState.Speed = 777
        heroState.CollideWithObstacles = false

        if mode == "complete" then
          local item = table.remove(timed, 1)
          assert(item and coroutine.resume(item.co))
          eq(cpR142.completed, 1)
        else
          CutscenePlay.cancel(cpR142, gR142, "skipped")
          eq(cpR142.cancelled, 1)
        end

        eq(cpR142.errors, 0, "R14-2/R14-4 (" .. opName .. "/" .. mode .. "): zero errors")
        -- R14-2: external event listeners untouched (not prematurely triggered, not deleted)!
        eq(reattachRuns, 0, "R14-2 (" .. opName .. "/" .. mode .. "): external ReattachCameraOnInput NOT prematurely fired")
        eq(melAwakeRuns, 0, "R14-2 (" .. opName .. "/" .. mode .. "): external MelAwake NOT prematurely fired")
        gR142.notifyExistingWaiters("MelAwake")
        gR142.notifyExistingWaiters("ReattachCameraOnInput")
        eq(melAwakeRuns, 1, "R14-2 (" .. opName .. "/" .. mode .. "): external MelAwake listener survived and ran once")
        eq(reattachRuns, 1, "R14-2 (" .. opName .. "/" .. mode .. "): external ReattachCameraOnInput listener survived and ran once")
        -- R14-4: zero hero SetUnitProperty writes & external Speed=777 / CollideWithObstacles=false preserved!
        eq(heroUnitPropWrites, 0, "R14-4 (" .. opName .. "/" .. mode .. "): 0 hero SetUnitProperty writes")
        eq(heroState.Speed, 777, "R14-4 (" .. opName .. "/" .. mode .. "): external Speed=777 preserved")
        eq(heroState.CollideWithObstacles, false, "R14-4 (" .. opName .. "/" .. mode .. "): external CollideWithObstacles=false preserved")
        Gate.uninstall(gateR142, gR142)
      end
    end

    -- (w) Round 15 R14-3: Interstitial & Death playback + cleanup MUST NOT mutate external
    -- MapState.CombatUIHide / MapState.ObjectiveUIHide or call UnblockCombatUI / ShowCombatUI!
    for _, mode in ipairs({ "complete", "cancel" }) do
      local pendingCo = nil
      local hudCalls = 0
      local realMapState = {
        CombatUIHide = { ShowingInterstitial = true },
        ObjectiveUIHide = { ShowingInterstitial = true },
      }
      local gR143 = {
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_Opening01" } },
        GameState = { TextLinesRecord = {} },
        SessionMapState = {},
        MapState = realMapState,
        AudioState = {},
        ScreenAnchors = {},
        RunIntroData = { { Header = "Intro_Hades" } },
      }
      gR143.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
      gR143.wait = function() pendingCo = assert(coroutine.running()); coroutine.yield() end
      gR143.waitUnmodified = gR143.wait
      gR143.waitUntil = function() coroutine.yield() end
      gR143.killTaggedThreads = function() end
      gR143.killWaitUntilThreads = function() end
      gR143.UnblockCombatUI = function(name)
        hudCalls = hudCalls + 1
        realMapState.CombatUIHide[name] = nil
        realMapState.ObjectiveUIHide[name] = nil
      end
      gR143.ShowCombatUI = function() hudCalls = hudCalls + 1 end
      gR143.HideCombatUI = function() hudCalls = hudCalls + 1 end
      gR143.BlockCombatUI = function() hudCalls = hudCalls + 1 end
      gR143.IdExists = function() return false end
      for _, noopFn in ipairs({ "FadeIn", "FadeOut", "AltAspectRatioFramesShow", "AltAspectRatioFramesHide" }) do
        gR143[noopFn] = function() end
      end
      gR143.RunInterstitialPresentation = function()
        gR143.HideCombatUI("ShowingInterstitial")
        gR143.wait(1.0)
        gR143.UnblockCombatUI("ShowingInterstitial")
        gR143.ShowCombatUI("ShowingInterstitial")
      end

      local gateR143 = Gate.new()
      local cpR143 = CutscenePlay.new()
      CutscenePlay.attach(gateR143, gR143, cpR143)
      CutscenePlay.update(cpR143, gR143, {
        id = 143, cue = { op = "interstitial", tbl = "RunIntroData", idx = 1, key = "Intro_Hades", allowSkip = true },
      }, 1, function() end, 1)

      if mode == "complete" then
        assert(pendingCo and coroutine.resume(pendingCo))
        eq(cpR143.completed, 1)
      else
        CutscenePlay.cancel(cpR143, gR143, "skipped")
        eq(cpR143.cancelled, 1)
      end
      eq(cpR143.errors, 0, "R14-3 (" .. mode .. "): zero errors")
      eq(hudCalls, 0, "R14-3 (" .. mode .. "): 0 HUD visibility calls (Block/Unblock/Hide/ShowCombatUI)")
      eq(realMapState.CombatUIHide.ShowingInterstitial, true, "R14-3 (" .. mode .. "): external CombatUIHide.ShowingInterstitial preserved")
      eq(realMapState.ObjectiveUIHide.ShowingInterstitial, true, "R14-3 (" .. mode .. "): external ObjectiveUIHide.ShowingInterstitial preserved")
    end

    -- (x) Round 16 R15-1: Reversed arrival order (network cue starts hub_respawn/hub_post_credits
    -- FIRST, then late retail StartDeathLoop enters onRetailHubPresentation while active!).
    -- Late retail entry MUST NOT invoke bare nextFn; it waits for activeTask to complete or skip,
    -- preserves external 79002 & hero Speed=777/Collide=false, and lets StartDeathLoop unlock!
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation" },
    }) do
      for _, mode in ipairs({ "complete", "skipped" }) do
        local timed = {}
        local actualStarts = 0
        local heroUnitPropWrites = 0
        local heroState = { Speed = 445, CollideWithObstacles = true }
        local playing = { [79002] = true }
        local stopped = {}
        local realAudio = {}
        local combatLocks = { OtherLock = true }
        local outerWaitingInput, outerFinished = false, false
        local sent = {}
        local gR151 = {
          _eventListeners = {},
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          HubRoomData = {
            Hub_Main = {
              OnLoadEvents = {
                { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
              },
            },
          },
          SessionState = { MapLoads = 42 },
          AudioState = realAudio,
          ScreenAnchors = {},
        }
        gR151.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR151.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR151.waitUnmodified = gR151.wait
        gR151.waitUntil = function(ev, tag)
          local list = gR151._eventListeners[ev]
          if not list then list = {}; gR151._eventListeners[ev] = list end
          list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR151.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
        end
        gR151.killWaitUntilThreads = function(ev) gR151._eventListeners[ev] = nil end
        gR151.notifyExistingWaiters = function(ev)
          local list = gR151._eventListeners[ev]
          gR151._eventListeners[ev] = nil
          for _, entry in ipairs(list or {}) do
            if coroutine.status(entry.Thread) == "suspended" then assert(coroutine.resume(entry.Thread)) end
          end
        end
        gR151.ToggleCombatControl = function(_, on, name)
          if on then combatLocks[name] = nil else combatLocks[name] = true end
        end
        gR151.SetUnitProperty = function(args)
          if type(args) == "table" and (args.DestinationId == 40000 or args.Id == 40000) then
            heroUnitPropWrites = heroUnitPropWrites + 1
            heroState[args.Property] = args.Value
          end
        end
        gR151.PlaySound = function() playing[88001] = true; return 88001 end
        gR151.StopSound = function(args)
          if type(args) == "table" and args.Id then
            stopped[args.Id] = (stopped[args.Id] or 0) + 1
            playing[args.Id] = false
          end
        end
        gR151.IdExists = function() return false end
        for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
          "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
          gR151[noopFn] = function() end
        end
        local body = function(run)
          actualStarts = actualStarts + 1
          gR151.SetUnitProperty({ Property = "Speed", Value = 0, DestinationId = run.Hero.ObjectId })
          gR151.SetUnitProperty({ Property = "CollideWithObstacles", Value = false, DestinationId = run.Hero.ObjectId })
          local sid = gR151.PlaySound({ Name = "/SFX/HubRespawn" })
          gR151.AudioState.RespawnSoundId = sid
          gR151.wait(0.2)
          gR151.StopSound({ Id = gR151.AudioState.RespawnSoundId })
          gR151.SetUnitProperty({ Property = "Speed", Value = 445, DestinationId = run.Hero.ObjectId })
          gR151.SetUnitProperty({ Property = "CollideWithObstacles", Value = true, DestinationId = run.Hero.ObjectId })
        end
        gR151.StartDeathLoopPresentation = body
        gR151.HubPostCreditsStartPresentation = body

        local gateR151 = Gate.new()
        Gate.install(gateR151, gR151, "load")
        Gate.setMode(gateR151, gR151, "local")
        local cpR151 = CutscenePlay.new()
        CutscenePlay.attach(gateR151, gR151, cpR151)

        -- 1. Network cue arrives FIRST on Hub_Main / MapLoads=42 / cut.id=55!
        CutscenePlay.update(cpR151, gR151, {
          id = 55, states = { [1] = "watching" },
          cue = { op = spec.op, load = 42, allowSkip = true },
        }, 1, function(id, op) sent[#sent + 1] = { id = id, op = op } end, 1, { localMode = true, hubMode = "local", loading = false })
        eq(actualStarts, 1, "R15-1 (" .. spec.op .. "/" .. mode .. "): cue started once")
        eq(cpR151.played, 1)

        -- External writes during suspension:
        realAudio.RespawnSoundId = 79002
        heroState.Speed = 777
        heroState.CollideWithObstacles = false

        -- 2. Late retail StartDeathLoop arrives while cue presentation is active!
        gR151.thread(function()
          gR151.ToggleCombatControl({ "Rush", "Attack1" }, false, "DeathLoopStart")
          gR151[spec.fn](gR151.CurrentRun, {})
          outerWaitingInput = true
          gR151.waitUntil("PlayerMoveInput")
          gR151.ToggleCombatControl({ "Rush", "Attack1" }, true, "DeathLoopStart")
          outerFinished = true
        end)

        -- MUST NOT launch a second presentation!
        eq(actualStarts, 1, "R15-1 (" .. spec.op .. "/" .. mode .. "): late retail entry did NOT call bare nextFn")
        eq(cpR151.played, 1)
        eq(outerWaitingInput, false, "R15-1 (" .. spec.op .. "/" .. mode .. "): late StartDeathLoop waits until active cue finishes/skips")

        if mode == "complete" then
          local item = table.remove(timed, 1)
          assert(item and coroutine.resume(item.co))
          eq(cpR151.completed, 1)
        else
          CutscenePlay.update(cpR151, gR151, {
            id = 55, states = { [1] = "skipped" },
            cue = { op = spec.op, load = 42, allowSkip = true },
          }, 1, function(id, op) sent[#sent + 1] = { id = id, op = op } end, 1, { localMode = true, hubMode = "local", loading = false })
          eq(cpR151.cancelled, 1)
        end

        eq(cpR151.errors, 0)
        eq(actualStarts, 1, "R15-1 (" .. spec.op .. "/" .. mode .. "): total starts strictly 1")
        eq(cpR151.played, 1, "R15-1 (" .. spec.op .. "/" .. mode .. "): cp.played strictly 1")
        eq(heroUnitPropWrites, 0, "R15-1 (" .. spec.op .. "/" .. mode .. "): 0 hero SetUnitProperty writes")
        eq(heroState.Speed, 777, "R15-1 (" .. spec.op .. "/" .. mode .. "): Speed=777 preserved")
        eq(heroState.CollideWithObstacles, false, "R15-1 (" .. spec.op .. "/" .. mode .. "): CollideWithObstacles=false preserved")
        eq(stopped[79002] or 0, 0, "R15-1 (" .. spec.op .. "/" .. mode .. "): external 79002 stopped 0 times")
        eq(playing[79002], true)
        eq(realAudio.RespawnSoundId, 79002)
        eq(outerWaitingInput, true, "R15-1 (" .. spec.op .. "/" .. mode .. "): late StartDeathLoop woke after active cue ended")
        gR151.notifyExistingWaiters("PlayerMoveInput")
        eq(outerFinished, true, "R15-1 (" .. spec.op .. "/" .. mode .. "): late StartDeathLoop completed and unlocked DeathLoopStart")
        eq(combatLocks.DeathLoopStart, nil)
        eq(combatLocks.OtherLock, true)
        Gate.uninstall(gateR151, gR151)
      end
    end

    -- (y) Round 16 R15-2: Skipped Hub cue records hubPlayedLoads[42] so a late retail entry
    -- on the same MapLoads=42 NEVER replays, NEVER overwrites handled[55]="skipped", NEVER
    -- reports "done", and lets StartDeathLoop continue immediately — while a new MapLoads=43
    -- load still launches cleanly!
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation" },
    }) do
      for _, followSnap in ipairs({ "still_skipped", "released" }) do
        local timed = {}
        local actualStarts = 0
        local doneReports = 0
        local outerContinued = false
        local gR152 = {
          _eventListeners = {},
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          HubRoomData = {
            Hub_Main = {
              OnLoadEvents = {
                { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
              },
            },
          },
          SessionState = { MapLoads = 42 },
          AudioState = {},
          ScreenAnchors = {},
        }
        gR152.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR152.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR152.waitUnmodified = gR152.wait
        gR152.waitUntil = function(ev, tag)
          local list = gR152._eventListeners[ev]
          if not list then list = {}; gR152._eventListeners[ev] = list end
          list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR152.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
        end
        gR152.killWaitUntilThreads = function(ev) gR152._eventListeners[ev] = nil end
        gR152.notifyExistingWaiters = function(ev)
          local list = gR152._eventListeners[ev]
          gR152._eventListeners[ev] = nil
          for _, entry in ipairs(list or {}) do
            if coroutine.status(entry.Thread) == "suspended" then assert(coroutine.resume(entry.Thread)) end
          end
        end
        gR152.IdExists = function() return false end
        for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
          "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
          gR152[noopFn] = function() end
        end
        local body = function()
          actualStarts = actualStarts + 1
          gR152.wait(0.2)
        end
        gR152.StartDeathLoopPresentation = body
        gR152.HubPostCreditsStartPresentation = body

        local sendFn = function(id, op)
          if op == "done" then doneReports = doneReports + 1 end
        end
        local gateR152 = Gate.new()
        Gate.install(gateR152, gR152, "load")
        Gate.setMode(gateR152, gR152, "local")
        local cpR152 = CutscenePlay.new()
        CutscenePlay.attach(gateR152, gR152, cpR152)

        -- 1. Network cue starts on MapLoads=42, cut.id=55, then is skipped at first wait!
        CutscenePlay.update(cpR152, gR152, {
          id = 55, states = { [1] = "watching" },
          cue = { op = spec.op, load = 42, allowSkip = true },
        }, 1, sendFn, 1, { localMode = true, hubMode = "local", loading = false })
        eq(actualStarts, 1)

        CutscenePlay.update(cpR152, gR152, {
          id = 55, states = { [1] = "skipped" },
          cue = { op = spec.op, load = 42, allowSkip = true },
        }, 1, sendFn, 1, { localMode = true, hubMode = "local", loading = false })
        eq(cpR152.handled[55], "skipped")
        eq(cpR152.cancelled, 1)

        if followSnap == "released" then
          CutscenePlay.update(cpR152, gR152, nil, 1, sendFn, 1, { localMode = true, hubMode = "local", loading = false })
        else
          CutscenePlay.update(cpR152, gR152, {
            id = 55, states = { [1] = "skipped" },
            cue = { op = spec.op, load = 42, allowSkip = true },
          }, 1, sendFn, 1, { localMode = true, hubMode = "local", loading = false })
        end

        -- 2. Late retail entry on the SAME MapLoads=42 MUST NOT replay or report done!
        gR152.thread(function()
          gR152[spec.fn](gR152.CurrentRun, {})
          outerContinued = true
        end)
        eq(actualStarts, 1, "R15-2 (" .. spec.op .. "/" .. followSnap .. "): late retail entry did NOT replay on skipped MapLoads=42")
        eq(outerContinued, true, "R15-2 (" .. spec.op .. "/" .. followSnap .. "): outer StartDeathLoop continued immediately")
        eq(cpR152.handled[55], "skipped", "R15-2 (" .. spec.op .. "/" .. followSnap .. "): handled[55] remains 'skipped'")
        eq(cpR152.cancelled, 1, "R15-2 (" .. spec.op .. "/" .. followSnap .. "): no duplicate cancel")
        eq(doneReports, 0, "R15-2 (" .. spec.op .. "/" .. followSnap .. "): 0 'done' reports sent")

        -- 3. New independent load (MapLoads=43) MUST still run normally!
        gR152.SessionState.MapLoads = 43
        gR152.thread(function()
          gR152[spec.fn](gR152.CurrentRun, {})
        end)
        eq(actualStarts, 2, "R15-2 (" .. spec.op .. "/" .. followSnap .. "): fresh MapLoads=43 still starts Hub presentation")
        Gate.uninstall(gateR152, gR152)
      end
    end

    -- (z) Round 17 R16-1: Stale cached snap2 re-read of already-handled cut 55 (load 42, inst 101)
    -- after MapLoads advances to 43 MUST NOT pollute hubPlayedLoads[43], MUST NOT kill a newer
    -- load 43 unbound retail_hub task, and MUST allow load 43 / inst 102 / cut 56 to start once
    -- and reach authority all_done (2 ops x 2 prior terminal states = 4 combinations + unbound safety)!
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation", kind = "HubRespawn" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation", kind = "HubPostCredits" },
    }) do
      for _, oldTerm in ipairs({ "skipped", "done" }) do
        local timed = {}
        local startsOnLoad = {}
        local doneReportsFor = {}
        local auth = Cutscene.new()
        auth.serial = 54 -- next Cutscene.start yields id=55, then id=56
        local now = 10.0

        local gR161 = {
          _eventListeners = {},
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          HubRoomData = {
            Hub_Main = {
              OnLoadEvents = {
                { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
              },
            },
          },
          SessionState = { MapLoads = 42 },
          AudioState = {},
          ScreenAnchors = {},
        }
        gR161.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR161.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR161.waitUnmodified = gR161.wait
        gR161.waitUntil = function(ev, tag)
          local list = gR161._eventListeners[ev]
          if not list then list = {}; gR161._eventListeners[ev] = list end
          list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR161.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
        end
        gR161.killWaitUntilThreads = function(ev) gR161._eventListeners[ev] = nil end
        gR161.notifyExistingWaiters = function(ev)
          local list = gR161._eventListeners[ev]
          gR161._eventListeners[ev] = nil
          for _, entry in ipairs(list or {}) do
            if coroutine.status(entry.Thread) == "suspended" then assert(coroutine.resume(entry.Thread)) end
          end
        end
        gR161.IdExists = function() return false end
        for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
          "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
          gR161[noopFn] = function() end
        end
        local body = function()
          local ld = gR161.SessionState.MapLoads
          startsOnLoad[ld] = (startsOnLoad[ld] or 0) + 1
          gR161.wait(0.2)
        end
        gR161.StartDeathLoopPresentation = body
        gR161.HubPostCreditsStartPresentation = body

        local sendCut = function(id, op)
          if op == "done" then
            doneReportsFor[id] = (doneReportsFor[id] or 0) + 1
          end
          if auth.active and auth.id == id then
            Cutscene.report(auth, 1, op, now)
          end
        end

        local gateR161 = Gate.new()
        Gate.install(gateR161, gR161, "load")
        Gate.setMode(gateR161, gR161, "local")
        local cpR161 = CutscenePlay.new()
        CutscenePlay.attach(gateR161, gR161, cpR161)

        -- 1. Authority opens cut 55 on load 42 / inst 101 (seats 1 & 2).
        local id55 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 101, { op = spec.op, load = 42, allowSkip = true })
        eq(id55, 55)
        CutscenePlay.update(cpR161, gR161, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
        eq(startsOnLoad[42], 1, "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): load 42 started once")

        if oldTerm == "skipped" then
          Cutscene.report(auth, 1, "skipped", now)
          CutscenePlay.update(cpR161, gR161, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
          eq(cpR161.handled[55], "skipped")
        else
          local item = table.remove(timed, 1)
          assert(item and coroutine.resume(item.co))
          eq(cpR161.handled[55], "done")
          eq(doneReportsFor[55], 1)
        end
        -- Seat 2 still watching -> cached snap2 still carries cut 55 with mine == oldTerm!
        local cachedStaleCut55 = Cutscene.wire(auth, now)
        eq(cachedStaleCut55.id, 55)
        eq(cachedStaleCut55.states[1], oldTerm)

        -- 2. Local MapLoads advances to 43 BEFORE new snap2 arrives -> guest.lua re-feeds cached cut 55!
        gR161.SessionState.MapLoads = 43
        CutscenePlay.update(cpR161, gR161, cachedStaleCut55, 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
        eq(cpR161.hubPlayedLoads[43], nil, "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): stale cut 55 MUST NOT pollute hubPlayedLoads[43]")
        eq(cpR161.handled[55], oldTerm, "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): handled[55] unchanged")

        -- 3. Release cut 55 and open load 43 / inst 102 / cut 56!
        now = 11.0
        Cutscene.report(auth, 2, "done", now)
        eq(auth.active, false)
        CutscenePlay.update(cpR161, gR161, nil, 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })

        local id56 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 102, { op = spec.op, load = 43, allowSkip = true })
        eq(id56, 56)
        CutscenePlay.update(cpR161, gR161, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
        eq(startsOnLoad[43], 1, "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): load 43 cut 56 actually started once")
        eq(doneReportsFor[56] or 0, 0, "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): cut 56 did NOT falsely report done before finishing")

        -- Finish load 43 cut 56 -> sends 1 done for 56 -> host reports done -> authority reaches all_done!
        local item56 = table.remove(timed, 1)
        assert(item56 and coroutine.resume(item56.co))
        eq(doneReportsFor[56], 1, "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): cut 56 reported done once after playback")
        eq(cpR161.handled[56], "done")
        eq(cpR161.handled[55], oldTerm, "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): handled[55] preserved")
        now = 12.0
        Cutscene.report(auth, 2, "done", now)
        Cutscene.step(auth, { 1, 2 }, now)
        eq(auth.active, false)
        eq(auth.reason, "all_done", "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): authority reached all_done (no timeout/false-done)")

        -- 4. Bonus safety: on load 44 an unbound retail_hub (id==nil) is active when stale cut 55 is re-fed!
        gR161.SessionState.MapLoads = 44
        gR161.thread(function() gR161[spec.fn](gR161.CurrentRun, {}) end)
        eq(startsOnLoad[44], 1)
        ok(cpR161.active ~= nil and cpR161.active.id == nil and cpR161.active.localLoad == 44)
        local activeRef44 = cpR161.active
        CutscenePlay.update(cpR161, gR161, cachedStaleCut55, 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
        eq(cpR161.active, activeRef44, "R16-1 (" .. spec.op .. "/" .. oldTerm .. "): stale cut 55 MUST NOT cancel load 44 unbound retail_hub")
        eq(activeRef44.cancelled, false)
        local item44 = table.remove(timed, 1)
        assert(item44 and coroutine.resume(item44.co))
        Gate.uninstall(gateR161, gR161)
      end
    end

    -- (aa) Round 17 R16-2: Retail LoadMap (KillNonPersistentThreads) OR MapLoads advance without
    -- KillNonPersistentThreads hook MUST evict stranded load 42 retail_hub zombie st.active and
    -- stale pendingHubCut so load 43 StartDeathLoop & cut 56 run once, unlock Rush.DeathLoopStart
    -- after real input, and reach authority all_done (all orders & completion/skip paths)!
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation", kind = "HubRespawn" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation", kind = "HubPostCredits" },
    }) do
      for _, case in ipairs({
        { withKillHook = true,  order = "retail_first", mode = "complete" },
        { withKillHook = true,  order = "cue_first",    mode = "complete" },
        { withKillHook = true,  order = "retail_first", mode = "skipped"  },
        { withKillHook = false, order = "retail_first", mode = "complete" },
      }) do
        local timed = {}
        local startsOnLoad = {}
        local doneReportsFor = {}
        local combatLocks = { OtherLock = true }
        local outerWaitingInput, outerFinished = false, false
        local auth = Cutscene.new()
        auth.serial = 55 -- next Cutscene.start yields id=56
        local now = 20.0

        local gR162 = {
          _eventListeners = {},
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          HubRoomData = {
            Hub_Main = {
              OnLoadEvents = {
                { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
              },
            },
          },
          SessionState = { MapLoads = 42 },
          AudioState = {},
          ScreenAnchors = {},
        }
        gR162.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR162.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR162.waitUnmodified = gR162.wait
        gR162.waitUntil = function(ev, tag)
          local list = gR162._eventListeners[ev]
          if not list then list = {}; gR162._eventListeners[ev] = list end
          list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR162.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
        end
        gR162.killWaitUntilThreads = function(ev) gR162._eventListeners[ev] = nil end
        gR162.notifyExistingWaiters = function(ev)
          local list = gR162._eventListeners[ev]
          gR162._eventListeners[ev] = nil
          for _, entry in ipairs(list or {}) do
            if coroutine.status(entry.Thread) == "suspended" then assert(coroutine.resume(entry.Thread)) end
          end
        end
        local function wipeEngineScheduler()
          timed = {}
          gR162._eventListeners = {}
        end
        if case.withKillHook then
          gR162.KillNonPersistentThreads = wipeEngineScheduler
        end
        gR162.ToggleCombatControl = function(_, on, name)
          if on then combatLocks[name] = nil else combatLocks[name] = true end
        end
        gR162.IdExists = function() return false end
        for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
          "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
          gR162[noopFn] = function() end
        end
        local body = function()
          local ld = gR162.SessionState.MapLoads
          startsOnLoad[ld] = (startsOnLoad[ld] or 0) + 1
          gR162.wait(0.2)
        end
        gR162.StartDeathLoopPresentation = body
        gR162.HubPostCreditsStartPresentation = body

        local sendCut = function(id, op)
          if op == "done" then doneReportsFor[id] = (doneReportsFor[id] or 0) + 1 end
          if auth.active and auth.id == id then Cutscene.report(auth, 1, op, now) end
        end

        local gateR162 = Gate.new()
        Gate.install(gateR162, gR162, "load")
        Gate.setMode(gateR162, gR162, "local")
        local cpR162 = CutscenePlay.new()
        CutscenePlay.attach(gateR162, gR162, cpR162)

        -- 1. Load 42 retail_hub launches and suspends in wait(0.2); also seed stale pendingHubCut id=55!
        CutscenePlay.update(cpR162, gR162, {
          id = 55, states = { [1] = "watching" },
          cue = { op = spec.op, load = 42, allowSkip = true },
        }, 1, sendCut, 101, { localMode = true, hubMode = "view", loading = true })
        gR162.thread(function() gR162[spec.fn](gR162.CurrentRun, {}) end)
        eq(startsOnLoad[42], 1)
        ok(cpR162.active ~= nil and cpR162.active.localLoad == 42)

        -- 2. Retail LoadMap wipes non-persistent threads and advances MapLoads -> 43!
        if case.withKillHook then
          gR162.KillNonPersistentThreads()
        else
          wipeEngineScheduler()
        end
        gR162.SessionState.MapLoads = 43

        -- 3. Authority opens load 43 / inst 102 / cut 56!
        local id56 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 102, { op = spec.op, load = 43, allowSkip = true })
        eq(id56, 56)

        local function launchStartDeathLoop43()
          gR162.thread(function()
            gR162.ToggleCombatControl({ "Rush", "Attack1" }, false, "DeathLoopStart")
            gR162[spec.fn](gR162.CurrentRun, {})
            outerWaitingInput = true
            gR162.waitUntil("PlayerMoveInput")
            gR162.ToggleCombatControl({ "Rush", "Attack1" }, true, "DeathLoopStart")
            outerFinished = true
          end)
        end

        if case.order == "retail_first" then
          launchStartDeathLoop43()
          eq(startsOnLoad[43], 1, "R16-2 (" .. spec.op .. "/" .. case.order .. "): load 43 retail_hub started once")
          ok(cpR162.active ~= nil and cpR162.active.localLoad == 43, "R16-2: active task is on load 43 (not load 42 zombie)")
          eq(cpR162.active.id, nil, "R16-2: stale load 42 pendingHubCut id=55 NOT adopted by load 43")
          CutscenePlay.update(cpR162, gR162, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
          eq(cpR162.active.id, 56, "R16-2: cut 56 bound to load 43 active task")
        else
          CutscenePlay.update(cpR162, gR162, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
          eq(startsOnLoad[43], 1, "R16-2 (" .. spec.op .. "/cue_first): load 43 cut 56 started once")
          ok(cpR162.active ~= nil and cpR162.active.localLoad == 43 and cpR162.active.id == 56)
          launchStartDeathLoop43()
          eq(startsOnLoad[43], 1, "R16-2 (" .. spec.op .. "/cue_first): late StartDeathLoop deduplicated onto load 43 cut 56")
        end

        if case.mode == "complete" then
          local item = table.remove(timed, 1)
          assert(item and coroutine.resume(item.co))
          eq(doneReportsFor[56], 1, "R16-2: cut 56 reported done exactly once")
          eq(doneReportsFor[55] or 0, 0, "R16-2: zero reports for stale cut 55")
          Cutscene.report(auth, 2, "done", now + 1)
          eq(auth.active, false)
          eq(auth.reason, "all_done", "R16-2: authority barrier reached all_done")
        else
          Cutscene.report(auth, 1, "skipped", now)
          CutscenePlay.update(cpR162, gR162, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
          eq(cpR162.handled[56], "skipped")
          eq(doneReportsFor[56] or 0, 0)
        end

        -- Outer StartDeathLoop on load 43 MUST wake and unlock Rush.DeathLoopStart ONLY after real input!
        eq(outerWaitingInput, true, "R16-2: load 43 StartDeathLoop woke after presentation ended/skipped")
        eq(combatLocks.DeathLoopStart, true, "R16-2: DeathLoopStart stays locked until real player input")
        gR162.notifyExistingWaiters("PlayerMoveInput")
        eq(outerFinished, true, "R16-2: load 43 StartDeathLoop completed and unlocked DeathLoopStart")
        eq(combatLocks.DeathLoopStart, nil)
        eq(combatLocks.OtherLock, true)

        -- Same-load dedup within load 43 still holds (zero second start / zero duplicate report):
        gR162.thread(function() gR162[spec.fn](gR162.CurrentRun, {}) end)
        eq(startsOnLoad[43], 1, "R16-2: same-load dedup preserved within load 43")
        if case.mode == "complete" then eq(doneReportsFor[56], 1) end
        Gate.uninstall(gateR162, gR162)
      end
    end

    -- (ab) Round 18 R17-1: CutscenePlay.cancel(st, g, "done") when authority confirms "done"
    -- while local Hub presentation is still waiting MUST record handled[55]="done" and
    -- hubPlayedLoads[42].status="done" so re-feeding cached cut 55 ("done") on load 43 never
    -- cancels load 43's unbound retail_hub task or pollutes hubPlayedLoads[43]!
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation", kind = "HubRespawn" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation", kind = "HubPostCredits" },
    }) do
      local timed = {}
      local startsOnLoad = {}
      local doneReportsFor = {}
      local auth = Cutscene.new()
      auth.serial = 54 -- yields 55, then 56
      local now = 30.0
      local gR171 = {
        _eventListeners = {},
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
        CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
        HubRoomData = {
          Hub_Main = {
            OnLoadEvents = {
              { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
            },
          },
        },
        SessionState = { MapLoads = 42 },
        AudioState = {},
        ScreenAnchors = {},
      }
      gR171.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
      gR171.wait = function(dur, tag)
        timed[#timed + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
        coroutine.yield()
      end
      gR171.waitUnmodified = gR171.wait
      gR171.waitUntil = function(ev, tag)
        local list = gR171._eventListeners[ev]
        if not list then list = {}; gR171._eventListeners[ev] = list end
        list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
        coroutine.yield()
      end
      gR171.killTaggedThreads = function(tag)
        for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
      end
      gR171.killWaitUntilThreads = function(ev) gR171._eventListeners[ev] = nil end
      gR171.notifyExistingWaiters = function(ev)
        local list = gR171._eventListeners[ev]
        gR171._eventListeners[ev] = nil
        for _, entry in ipairs(list or {}) do
          if coroutine.status(entry.Thread) == "suspended" then assert(coroutine.resume(entry.Thread)) end
        end
      end
      gR171.IdExists = function() return false end
      for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
        "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
        gR171[noopFn] = function() end
      end
      local body = function()
        local ld = gR171.SessionState.MapLoads
        startsOnLoad[ld] = (startsOnLoad[ld] or 0) + 1
        gR171.wait(0.2)
      end
      gR171.StartDeathLoopPresentation = body
      gR171.HubPostCreditsStartPresentation = body

      local sendCut = function(id, op)
        if op == "done" then doneReportsFor[id] = (doneReportsFor[id] or 0) + 1 end
        if auth.active and auth.id == id then Cutscene.report(auth, 1, op, now) end
      end

      local gateR171 = Gate.new()
      Gate.install(gateR171, gR171, "load")
      Gate.setMode(gateR171, gR171, "local")
      local cpR171 = CutscenePlay.new()
      CutscenePlay.attach(gateR171, gR171, cpR171)

      -- 1. Load 42 / inst 101 / cut 55 starts and suspends in wait(0.2).
      local id55 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 101, { op = spec.op, load = 42, allowSkip = true })
      eq(id55, 55)
      CutscenePlay.update(cpR171, gR171, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
      eq(startsOnLoad[42], 1)
      ok(cpR171.active ~= nil and cpR171.active.id == 55)

      -- 2. Authority confirms "done" for seat 1 BEFORE local wait finishes (e.g. CutsceneView.reportDone).
      Cutscene.report(auth, 1, "done", now)
      local cachedDone55 = Cutscene.wire(auth, now)
      eq(cachedDone55.states[1], "done")
      CutscenePlay.update(cpR171, gR171, cachedDone55, 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
      eq(cpR171.handled[55], "done", "R17-1 (" .. spec.op .. "): cancel('done') recorded handled[55]='done'")
      ok(type(cpR171.hubPlayedLoads[42]) == "table" and cpR171.hubPlayedLoads[42].status == "done",
        "R17-1 (" .. spec.op .. "): hubPlayedLoads[42].status == 'done' (not 'cancelled')")

      -- 3. MapLoads advances to 43 -> retail StartDeathLoop starts unbound task (id==nil, localLoad==43)!
      gR171.SessionState.MapLoads = 43
      gR171.thread(function() gR171[spec.fn](gR171.CurrentRun, {}) end)
      eq(startsOnLoad[43], 1)
      local active43 = cpR171.active
      ok(active43 ~= nil and active43.id == nil and active43.localLoad == 43)

      -- 4. Cached stale cut 55 ("done") is re-fed -> MUST NOT cancel active43 or pollute hubPlayedLoads[43]!
      CutscenePlay.update(cpR171, gR171, cachedDone55, 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
      eq(cpR171.active, active43, "R17-1 (" .. spec.op .. "): stale cut 55 ('done') did NOT cancel load 43 unbound retail_hub")
      eq(active43.cancelled, false)
      eq(cpR171.hubPlayedLoads[43], nil, "R17-1 (" .. spec.op .. "): hubPlayedLoads[43] remains nil")

      -- 5. Release cut 55, open load 43 / inst 102 / cut 56 -> binds cleanly to active43!
      now = 31.0
      Cutscene.report(auth, 2, "done", now)
      CutscenePlay.update(cpR171, gR171, nil, 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
      local id56 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 102, { op = spec.op, load = 43, allowSkip = true })
      eq(id56, 56)
      CutscenePlay.update(cpR171, gR171, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
      eq(cpR171.active, active43)
      eq(active43.id, 56)
      eq(startsOnLoad[43], 1, "R17-1 (" .. spec.op .. "): load 43 started strictly once")
      eq(doneReportsFor[56] or 0, 0, "R17-1 (" .. spec.op .. "): 0 done reports for 56 before finish")

      local item43 = table.remove(timed, 1)
      assert(item43 and coroutine.resume(item43.co))
      eq(doneReportsFor[56], 1, "R17-1 (" .. spec.op .. "): 1 done report for 56 after finish")
      eq(cpR171.handled[55], "done", "R17-1 (" .. spec.op .. "): handled[55] preserved as 'done'")
      eq(cpR171.handled[56], "done")
      Cutscene.report(auth, 2, "done", now + 1)
      eq(auth.active, false)
      eq(auth.reason, "all_done", "R17-1 (" .. spec.op .. "): authority barrier reached all_done")
      Gate.uninstall(gateR171, gR171)
    end

    -- (ac) Round 18 R17-2: Advancing MapLoads 42 -> 43 WITHOUT KillNonPersistentThreads MUST NOT
    -- wake load 42's stale outer StartDeathLoop (which would register ReattachCameraOnInput and
    -- prematurely unlock load 43's Rush.DeathLoopStart while cut 56 is still active!).
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation", kind = "HubRespawn" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation", kind = "HubPostCredits" },
    }) do
      for _, order in ipairs({ "retail_first", "cue_first" }) do
        local timed = {}
        local doneReportsFor = {}
        local combatLocks = {
          Rush = {},
          Attack2 = { OtherLock = true },
        }
        local oldOuterReturned, oldOuterUnlocked = false, false
        local newOuterWaitingInput, newOuterReturned = false, false
        local auth = Cutscene.new()
        auth.serial = 54 -- yields 55 (load 42) then 56 (load 43)
        local now = 40.0

        local gR172 = {
          _eventListeners = {},
          CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
          CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
          HubRoomData = {
            Hub_Main = {
              OnLoadEvents = {
                { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
              },
            },
          },
          SessionState = { MapLoads = 42 },
          AudioState = {},
          ScreenAnchors = {},
        }
        gR172.thread = function(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)); return co end
        gR172.wait = function(dur, tag)
          timed[#timed + 1] = { co = assert(coroutine.running()), tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR172.waitUnmodified = gR172.wait
        gR172.waitUntil = function(ev, tag)
          local list = gR172._eventListeners[ev]
          if not list then list = {}; gR172._eventListeners[ev] = list end
          list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = tag or "Untagged" }
          coroutine.yield()
        end
        gR172.killTaggedThreads = function(tag)
          for i = #timed, 1, -1 do if timed[i].tag == tag then table.remove(timed, i) end end
        end
        gR172.killWaitUntilThreads = function(ev) gR172._eventListeners[ev] = nil end
        gR172.notifyExistingWaiters = function(ev)
          local list = gR172._eventListeners[ev]
          gR172._eventListeners[ev] = nil
          for _, entry in ipairs(list or {}) do
            if coroutine.status(entry.Thread) == "suspended" then assert(coroutine.resume(entry.Thread)) end
          end
        end
        gR172.ToggleCombatControl = function(controls, on, name)
          for _, c in ipairs(controls or {}) do
            combatLocks[c] = combatLocks[c] or {}
            if on then combatLocks[c][name] = nil else combatLocks[c][name] = true end
          end
        end
        gR172.IdExists = function() return false end
        for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
          "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
          gR172[noopFn] = function() end
        end
        local body = function() gR172.wait(0.2) end
        gR172.StartDeathLoopPresentation = body
        gR172.HubPostCreditsStartPresentation = body

        local sendCut = function(id, op)
          if op == "done" then doneReportsFor[id] = (doneReportsFor[id] or 0) + 1 end
          if auth.active and auth.id == id then Cutscene.report(auth, 1, op, now) end
        end

        local gateR172 = Gate.new()
        Gate.install(gateR172, gR172, "load")
        Gate.setMode(gateR172, gR172, "local")
        local cpR172 = CutscenePlay.new()
        CutscenePlay.attach(gateR172, gR172, cpR172)

        -- 1. Load 42 starts (retail_first OR cue_first) with outer StartDeathLoop suspended on doneEv!
        local id55 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 101, { op = spec.op, load = 42, allowSkip = true })
        eq(id55, 55)
        local function launchOldOuter42()
          gR172.thread(function()
            gR172.ToggleCombatControl({ "Rush" }, false, "DeathLoopStart")
            gR172[spec.fn](gR172.CurrentRun, {})
            -- Retail DeathLoopLogic.lua:280-285:
            gR172.waitUntil("ReattachCameraOnInput")
            gR172.ToggleCombatControl({ "Rush" }, true, "DeathLoopStart")
            oldOuterUnlocked = true
            oldOuterReturned = true
          end)
        end
        if order == "retail_first" then
          launchOldOuter42()
          CutscenePlay.update(cpR172, gR172, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
        else
          CutscenePlay.update(cpR172, gR172, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
          launchOldOuter42()
        end
        eq(combatLocks.Rush.DeathLoopStart, true)

        -- 2. Advance MapLoads -> 43 WITHOUT calling KillNonPersistentThreads (old outer still in _eventListeners)!
        gR172.SessionState.MapLoads = 43
        now = 41.0
        local id56 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 102, { op = spec.op, load = 43, allowSkip = true })
        eq(id56, 56)

        local function launchNewOuter43()
          gR172.thread(function()
            gR172.ToggleCombatControl({ "Rush" }, false, "DeathLoopStart")
            gR172[spec.fn](gR172.CurrentRun, {})
            newOuterWaitingInput = true
            gR172.waitUntil("ReattachCameraOnInput")
            gR172.ToggleCombatControl({ "Rush" }, true, "DeathLoopStart")
            newOuterReturned = true
          end)
        end
        if order == "retail_first" then
          launchNewOuter43()
          CutscenePlay.update(cpR172, gR172, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
        else
          CutscenePlay.update(cpR172, gR172, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
          launchNewOuter43()
        end

        -- 3. While load 43's cut 56 is STILL actively waiting:
        --    Old load 42 outer MUST NOT have woken or registered ReattachCameraOnInput!
        eq(gR172._eventListeners["ReattachCameraOnInput"], nil,
          "R17-2 (" .. spec.op .. "/" .. order .. "): NO stale ReattachCameraOnInput listener while cut 56 active")
        gR172.notifyExistingWaiters("ReattachCameraOnInput")
        eq(oldOuterReturned, false, "R17-2 (" .. spec.op .. "/" .. order .. "): stale load 42 outer never returned")
        eq(oldOuterUnlocked, false, "R17-2 (" .. spec.op .. "/" .. order .. "): stale load 42 outer never unlocked DeathLoopStart")
        eq(combatLocks.Rush.DeathLoopStart, true, "R17-2 (" .. spec.op .. "/" .. order .. "): load 43 Rush.DeathLoopStart still locked during cut 56")
        eq(combatLocks.Attack2.OtherLock, true, "R17-2 (" .. spec.op .. "/" .. order .. "): Attack2.OtherLock untouched")

        -- 4. Finish load 43's cut 56 -> new outer wakes -> real input unlocks Rush.DeathLoopStart!
        local item43 = table.remove(timed, 1)
        assert(item43 and coroutine.resume(item43.co))
        eq(doneReportsFor[56], 1)
        eq(newOuterWaitingInput, true, "R17-2 (" .. spec.op .. "/" .. order .. "): load 43 new outer waiting for real input")
        eq(combatLocks.Rush.DeathLoopStart, true, "R17-2: Rush.DeathLoopStart locked until real input")
        gR172.notifyExistingWaiters("ReattachCameraOnInput")
        eq(newOuterReturned, true, "R17-2 (" .. spec.op .. "/" .. order .. "): load 43 new outer returned after real input")
        eq(combatLocks.Rush.DeathLoopStart, nil, "R17-2 (" .. spec.op .. "/" .. order .. "): Rush.DeathLoopStart unlocked cleanly")
        eq(combatLocks.Attack2.OtherLock, true)
        eq(oldOuterReturned, false, "R17-2: stale load 42 outer still never ran")
        Cutscene.report(auth, 2, "done", now + 1)
        eq(auth.active, false)
        eq(auth.reason, "all_done", "R17-2 (" .. spec.op .. "/" .. order .. "): authority reached all_done")
        Gate.uninstall(gateR172, gR172)
      end
    end

    -- (ad) Round 19 R18-1: Load 42 outer StartDeathLoop ALREADY left onRetailHubPresentation
    -- and is suspended on retail waitUntil("ReattachCameraOnInput") when MapLoads advances
    -- 42 -> 43 WITHOUT KillNonPersistentThreads!
    --   (1) 2 ops x 3 load-42 prior paths (local_done / auth_done / auth_skipped)
    --       x 2 load-43 orders (retail_first / cue_first) x 2 load-43 endings (complete / skip) = 24 cases:
    --       reconcileActiveLoad MUST surgically prune ONLY stale load-42 outer co from
    --       _eventListeners["ReattachCameraOnInput"] (preserving independent external listener
    --       extWoke!), so input during active cut 56 NEVER wakes oldOuter42 or unlocks
    --       load-43 Rush.DeathLoopStart; after cut 56 ends/skips, real input unlocks cleanly.
    --   (2) Direct-bypass fallback (managed=false) without g.StartDeathLoop also prunes stale
    --       load-42 outer co while preserving extWoke.
    --   (3) Main.lua _coroutinePool reuse: after load-42 StartDeathLoop returns cleanly on input,
    --       the EXACT same coroutine object reused for an independent ReattachCameraOnInput
    --       listener across MapLoads=43 is NEVER falsely pruned!
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation", kind = "HubRespawn" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation", kind = "HubPostCredits" },
    }) do
      for _, prior42 in ipairs({ "local_done", "auth_done", "auth_skipped" }) do
        for _, order43 in ipairs({ "retail_first", "cue_first" }) do
          for _, end43 in ipairs({ "complete", "skip" }) do
            local tag = ("R18-1 (%s/%s/%s/%s)"):format(spec.op, prior42, order43, end43)
            local auth = Cutscene.new()
            auth.serial = 54 -- next Cutscene.start yields 55, then 56
            local now = 50.0
            local combatLocks = { Rush = {}, Attack2 = { OtherLock = true } }
            local rushEnables = 0
            local doneReportsFor = {}
            local oldWaitingInput, oldReturned = false, false
            local newWaitingInput, newReturned = false, false

            local gR181 = {
              _threads = {},
              _workingThreads = {},
              _eventListeners = {},
              CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
              CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
              HubRoomData = {
                Hub_Main = {
                  OnLoadEvents = {
                    { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
                  },
                },
              },
              SessionState = { MapLoads = 42 },
              AudioState = {},
              ScreenAnchors = {},
            }
            gR181.thread = function(fn, ...)
              local co = coroutine.create(fn)
              assert(coroutine.resume(co, ...))
              return co
            end
            gR181.wait = function(dur, wtag)
              gR181._threads[#gR181._threads + 1] = { thread = assert(coroutine.running()), tag = wtag or "Untagged" }
              coroutine.yield()
            end
            gR181.waitUnmodified = gR181.wait
            gR181.waitUntil = function(ev, wtag)
              local list = gR181._eventListeners[ev]
              if not list then list = {}; gR181._eventListeners[ev] = list end
              list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = wtag or "Untagged" }
              coroutine.yield()
            end
            gR181.killTaggedThreads = function(wtag)
              for i = #gR181._threads, 1, -1 do
                if gR181._threads[i].tag == wtag then table.remove(gR181._threads, i) end
              end
            end
            gR181.killWaitUntilThreads = function(ev) gR181._eventListeners[ev] = nil end
            gR181.notifyExistingWaiters = function(ev)
              local list = gR181._eventListeners[ev]
              gR181._eventListeners[ev] = nil
              for _, entry in ipairs(list or {}) do
                if coroutine.status(entry.Thread) == "suspended" then
                  assert(coroutine.resume(entry.Thread))
                end
              end
            end
            gR181.ToggleCombatControl = function(controls, on, name)
              for _, c in ipairs(controls or {}) do
                combatLocks[c] = combatLocks[c] or {}
                if on then
                  combatLocks[c][name] = nil
                  if c == "Rush" and name == "DeathLoopStart" then
                    rushEnables = rushEnables + 1
                  end
                else
                  combatLocks[c][name] = true
                end
              end
            end
            gR181.StartDeathLoop = function(_source, args)
              gR181.ToggleCombatControl({ "Rush" }, false, "DeathLoopStart")
              gR181[args.PresentationFunctionName](gR181.CurrentRun, args.PresentationFunctionArgs or {})
              if args._onWaitInput then args._onWaitInput() end
              gR181.waitUntil("ReattachCameraOnInput")
              gR181.ToggleCombatControl({ "Rush" }, true, "DeathLoopStart")
              if args._onReturn then args._onReturn() end
            end
            gR181.IdExists = function() return false end
            for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
              "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
              gR181[noopFn] = function() end
            end
            local body = function() gR181.wait(0.2) end
            gR181.StartDeathLoopPresentation = body
            gR181.HubPostCreditsStartPresentation = body

            local sendCut = function(id, op)
              if op == "done" then doneReportsFor[id] = (doneReportsFor[id] or 0) + 1 end
              if auth.active and auth.id == id then Cutscene.report(auth, 1, op, now) end
            end

            local gateR181 = Gate.new()
            Gate.install(gateR181, gR181, "load")
            Gate.setMode(gateR181, gR181, "local")
            local cpR181 = CutscenePlay.new()
            CutscenePlay.attach(gateR181, gR181, cpR181)

            -- 1. Load 42: StartDeathLoop finishes presentation via prior42 and parks on ReattachCameraOnInput.
            local id55 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 101, { op = spec.op, load = 42, allowSkip = true })
            eq(id55, 55, tag .. ": id55")
            gR181.thread(gR181.StartDeathLoop, nil, {
              PresentationFunctionName = spec.fn,
              _onWaitInput = function() oldWaitingInput = true end,
              _onReturn = function() oldReturned = true end,
            })
            CutscenePlay.update(cpR181, gR181, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
            if prior42 == "local_done" then
              local item42 = table.remove(gR181._threads, 1)
              assert(item42 and coroutine.resume(item42.thread))
            elseif prior42 == "auth_done" then
              Cutscene.report(auth, 1, "done", now)
              CutscenePlay.update(cpR181, gR181, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
            else
              Cutscene.report(auth, 1, "skip", now)
              CutscenePlay.update(cpR181, gR181, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
            end
            Cutscene.report(auth, 2, "done", now)
            eq(oldWaitingInput, true, tag .. ": old load-42 outer parked on ReattachCameraOnInput")
            eq(oldReturned, false, tag .. ": old load-42 outer has not returned yet")

            -- 2. Register an independent external listener on ReattachCameraOnInput, reset lock table,
            --    and advance MapLoads 42 -> 43 WITHOUT calling KillNonPersistentThreads!
            local extWoke = false
            gR181.thread(function()
              gR181.waitUntil("ReattachCameraOnInput")
              extWoke = true
            end)
            combatLocks = { Rush = {}, Attack2 = { OtherLock = true } }
            rushEnables = 0
            gR181.SessionState.MapLoads = 43
            now = 51.0
            local id56 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 102, { op = spec.op, load = 43, allowSkip = true })
            eq(id56, 56, tag .. ": id56")

            local function launchNewOuter43()
              gR181.thread(gR181.StartDeathLoop, nil, {
                PresentationFunctionName = spec.fn,
                _onWaitInput = function() newWaitingInput = true end,
                _onReturn = function() newReturned = true end,
              })
            end
            if order43 == "retail_first" then
              launchNewOuter43()
              CutscenePlay.update(cpR181, gR181, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
            else
              CutscenePlay.update(cpR181, gR181, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
              launchNewOuter43()
            end

            -- 3. While cut 56 is STILL active on load 43, fire real ReattachCameraOnInput!
            --    Old load-42 outer MUST be pruned; independent extWoke MUST wake; Rush.DeathLoopStart MUST stay locked!
            gR181.notifyExistingWaiters("ReattachCameraOnInput")
            eq(oldReturned, false, tag .. ": oldReturned stays false during active cut 56")
            eq(newReturned, false, tag .. ": newReturned stays false during active cut 56")
            eq(rushEnables, 0, tag .. ": rushEnables == 0 during active cut 56")
            eq(combatLocks.Rush.DeathLoopStart, true, tag .. ": Rush.DeathLoopStart stays locked during cut 56")
            eq(combatLocks.Attack2.OtherLock, true, tag .. ": Attack2.OtherLock preserved")
            eq(extWoke, true, tag .. ": independent external ReattachCameraOnInput listener woke untouched")

            -- 4. Finish or skip cut 56 -> new outer wakes -> real input unlocks Rush.DeathLoopStart cleanly!
            if end43 == "complete" then
              local item43 = table.remove(gR181._threads, 1)
              assert(item43 and coroutine.resume(item43.thread))
              eq(doneReportsFor[56], 1, tag .. ": cut 56 reported done once")
            else
              Cutscene.report(auth, 1, "skip", now + 0.5)
              CutscenePlay.update(cpR181, gR181, Cutscene.wire(auth, now + 0.5), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
            end
            eq(newWaitingInput, true, tag .. ": load-43 outer parked on ReattachCameraOnInput after cut 56")
            eq(rushEnables, 0, tag .. ": Rush.DeathLoopStart remains locked until real input")
            eq(combatLocks.Rush.DeathLoopStart, true)
            gR181.notifyExistingWaiters("ReattachCameraOnInput")
            eq(newReturned, true, tag .. ": load-43 outer returned on real input")
            eq(rushEnables, 1, tag .. ": rushEnables == 1 after real input")
            eq(combatLocks.Rush.DeathLoopStart, nil, tag .. ": Rush.DeathLoopStart unlocked cleanly")
            eq(combatLocks.Attack2.OtherLock, true, tag .. ": Attack2.OtherLock still intact")
            eq(oldReturned, false, tag .. ": stale load-42 outer still never ran")
            Cutscene.report(auth, 2, "done", now + 1)
            eq(auth.active, false)
            eq(auth.reason, "all_done", tag .. ": authority reached all_done")
            Gate.uninstall(gateR181, gR181)
          end
        end
      end
    end

    -- (ad-2) Round 19 R18-1 direct-bypass (managed=false) + Main.lua _coroutinePool reuse:
    --   (i) Caller invokes StartDeathLoopPresentation directly (bypassing g.StartDeathLoop):
    --       stale load-42 outer waiting on ReattachCameraOnInput is STILL pruned across MapLoads 42 -> 43
    --       while preserving independent extWoke.
    --   (ii) Main.lua _coroutinePool reuse (both managed via StartDeathLoop AND unmanaged via
    --        direct presentation + ToggleCombatControl unlock): once load-42 outer receives input
    --        and returns to _coroutinePool, the EXACT same coroutine object reused for an independent
    --        ReattachCameraOnInput listener across MapLoads=43 is NEVER falsely pruned!
    for _, mode in ipairs({ "managed_StartDeathLoop", "unmanaged_direct_bypass" }) do
      local pool = {}
      local combatLocks = { Rush = {}, Attack2 = { OtherLock = true } }
      local rushEnables = 0
      local gPool18 = {
        _threads = {},
        _workingThreads = {},
        _eventListeners = {},
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
        CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
        HubRoomData = { Hub_Main = { OnLoadEvents = {} } },
        SessionState = { MapLoads = 42 },
        AudioState = {},
        ScreenAnchors = {},
      }
      gPool18.thread = function(fn, ...)
        local co = table.remove(pool)
        if not co then
          -- Exact Main.lua:20-27 pooled coroutineRunner loop!
          co = coroutine.create(function(f, a1, a2, a3)
            while true do
              f(a1, a2, a3)
              f, a1, a2, a3 = coroutine.yield("task done")
            end
          end)
        end
        local okR, info = coroutine.resume(co, fn, ...)
        assert(okR, info)
        if info == "task done" then pool[#pool + 1] = co end
        return co
      end
      gPool18.wait = function(dur, wtag)
        gPool18._threads[#gPool18._threads + 1] = { thread = assert(coroutine.running()), tag = wtag or "Untagged" }
        coroutine.yield()
      end
      gPool18.waitUnmodified = gPool18.wait
      gPool18.waitUntil = function(ev, wtag)
        local list = gPool18._eventListeners[ev]
        if not list then list = {}; gPool18._eventListeners[ev] = list end
        list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = wtag or "Untagged" }
        coroutine.yield()
      end
      gPool18.killTaggedThreads = function(wtag)
        for i = #gPool18._threads, 1, -1 do
          if gPool18._threads[i].tag == wtag then table.remove(gPool18._threads, i) end
        end
      end
      gPool18.killWaitUntilThreads = function(ev) gPool18._eventListeners[ev] = nil end
      gPool18.notifyExistingWaiters = function(ev)
        local list = gPool18._eventListeners[ev]
        gPool18._eventListeners[ev] = nil
        for _, entry in ipairs(list or {}) do
          if coroutine.status(entry.Thread) == "suspended" then
            local okR, info = coroutine.resume(entry.Thread)
            assert(okR, info)
            if info == "task done" then pool[#pool + 1] = entry.Thread end
          end
        end
      end
      gPool18.ToggleCombatControl = function(controls, on, name)
        for _, c in ipairs(controls or {}) do
          combatLocks[c] = combatLocks[c] or {}
          if on then
            combatLocks[c][name] = nil
            if c == "Rush" and name == "DeathLoopStart" then rushEnables = rushEnables + 1 end
          else
            combatLocks[c][name] = true
          end
        end
      end
      gPool18.StartDeathLoop = function(_source, args)
        gPool18.ToggleCombatControl({ "Rush" }, false, "DeathLoopStart")
        gPool18.StartDeathLoopPresentation(gPool18.CurrentRun, {})
        gPool18.waitUntil("ReattachCameraOnInput")
        gPool18.ToggleCombatControl({ "Rush" }, true, "DeathLoopStart")
        if args and args._onReturn then args._onReturn() end
      end
      gPool18.IdExists = function() return false end
      for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
        "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
        gPool18[noopFn] = function() end
      end
      gPool18.StartDeathLoopPresentation = function() end -- immediate presentation finish
      gPool18.HubPostCreditsStartPresentation = function() end

      local gateP = Gate.new()
      Gate.install(gateP, gPool18, "load")
      Gate.setMode(gateP, gPool18, "local")
      local cpP = CutscenePlay.new()
      CutscenePlay.attach(gateP, gPool18, cpP)

      -- Part A: Load-42 outer completes normally on input and returns co1 to _coroutinePool!
      local firstReturned = false
      local co1
      if mode == "managed_StartDeathLoop" then
        co1 = gPool18.thread(gPool18.StartDeathLoop, nil, { _onReturn = function() firstReturned = true end })
      else
        co1 = gPool18.thread(function()
          gPool18.ToggleCombatControl({ "Rush" }, false, "DeathLoopStart")
          gPool18.StartDeathLoopPresentation(gPool18.CurrentRun, {})
          gPool18.waitUntil("ReattachCameraOnInput")
          gPool18.ToggleCombatControl({ "Rush" }, true, "DeathLoopStart")
          firstReturned = true
        end)
      end
      eq(firstReturned, false)
      gPool18.notifyExistingWaiters("ReattachCameraOnInput")
      eq(firstReturned, true, "R18-1 pool (" .. mode .. "): load-42 outer finished on input")
      eq(rushEnables, 1)
      eq(combatLocks.Rush.DeathLoopStart, nil)

      -- Part B: Exact same pooled coroutine co1 is reused for an INDEPENDENT listener on ReattachCameraOnInput!
      -- Pick the exact pooled co1 back from pool (drain any inner coroutine returned earlier if needed).
      local reusedExtWoke = false
      local reusedCo = nil
      -- Find co1 at top of pool by putting it on top if inner presentation coroutine was also pooled:
      for i = #pool, 1, -1 do
        if pool[i] == co1 then
          table.remove(pool, i)
          pool[#pool + 1] = co1
          break
        end
      end
      reusedCo = gPool18.thread(function()
        gPool18.waitUntil("ReattachCameraOnInput")
        reusedExtWoke = true
      end)
      eq(reusedCo, co1, "R18-1 pool (" .. mode .. "): exact same coroutine object reused from _coroutinePool")

      -- Advance MapLoads -> 43 and trigger reconcileActiveLoad via CutscenePlay.update!
      gPool18.SessionState.MapLoads = 43
      CutscenePlay.update(cpP, gPool18, nil, 1, nil, 102, { localMode = true, hubMode = "local", loading = false })

      -- Fire input on load 43 -> reused independent listener MUST wake untouched!
      gPool18.notifyExistingWaiters("ReattachCameraOnInput")
      eq(reusedExtWoke, true, "R18-1 pool (" .. mode .. "): reused independent listener NOT falsely pruned across MapLoads=43")

      -- Part C (unmanaged direct bypass stale prune check): on load 43, direct presentation parks on
      -- ReattachCameraOnInput WITHOUT receiving input; advancing MapLoads -> 44 prunes it while keeping extWoke!
      if mode == "unmanaged_direct_bypass" then
        local staleBypassReturned = false
        local ext44Woke = false
        gPool18.thread(function()
          gPool18.ToggleCombatControl({ "Rush" }, false, "DeathLoopStart")
          gPool18.StartDeathLoopPresentation(gPool18.CurrentRun, {})
          gPool18.waitUntil("ReattachCameraOnInput")
          gPool18.ToggleCombatControl({ "Rush" }, true, "DeathLoopStart")
          staleBypassReturned = true
        end)
        gPool18.thread(function()
          gPool18.waitUntil("ReattachCameraOnInput")
          ext44Woke = true
        end)
        combatLocks = { Rush = { DeathLoopStart = true }, Attack2 = { OtherLock = true } }
        rushEnables = 0
        gPool18.SessionState.MapLoads = 44
        CutscenePlay.update(cpP, gPool18, nil, 1, nil, 103, { localMode = true, hubMode = "local", loading = false })
        gPool18.notifyExistingWaiters("ReattachCameraOnInput")
        eq(staleBypassReturned, false, "R18-1 unmanaged bypass: stale load-43 outer pruned on MapLoads=44")
        eq(rushEnables, 0, "R18-1 unmanaged bypass: Rush.DeathLoopStart NOT prematurely unlocked")
        eq(combatLocks.Rush.DeathLoopStart, true)
        eq(ext44Woke, true, "R18-1 unmanaged bypass: independent listener preserved")
      end
      Gate.uninstall(gateP, gPool18)
    end

    -- (ae) Round 20 R19-1: ZERO independent external listeners + authentic retail Main.notify
    -- (`_events[ev] = true` cache when bucket is empty, `waitUntil` consumes `_events[ev]` first)!
    -- 2 ops x 3 load-42 prior paths (local_done / auth_done / auth_skipped)
    -- x 2 load-43 arrival orders (retail_first / cue_first) x 2 load-43 endings (complete / skip) = 24 cases:
    --   1) Pruning the last stale load-42 ReattachCameraOnInput waiter leaves bucket nil.
    --   2) Early retail Main.notify("ReattachCameraOnInput") during active cut 56 sets
    --      g._events["ReattachCameraOnInput"] = true without waking oldOuter42 or unlocking Rush.DeathLoopStart.
    --   3) When cut 56 completes or skips, load-43 StartDeathLoop clears the stale cached event
    --      before waiting (onRetailHubPresentation return + NotifyOnPlayerInput hook), so BEFORE
    --      the second input: newReturned == false, Rush.DeathLoopStart == true, rushEnables == 0!
    --   4) Second Main.notify("ReattachCameraOnInput") cleanly wakes load-43 outer and unlocks Rush.DeathLoopStart!
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation", kind = "HubRespawn" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation", kind = "HubPostCredits" },
    }) do
      for _, prior42 in ipairs({ "local_done", "auth_done", "auth_skipped" }) do
        for _, order43 in ipairs({ "retail_first", "cue_first" }) do
          for _, end43 in ipairs({ "complete", "skip" }) do
            local tag = ("R19-1 (%s/%s/%s/%s)"):format(spec.op, prior42, order43, end43)
            local auth = Cutscene.new()
            auth.serial = 54 -- yields cut 55, then cut 56
            local now = 60.0
            local combatLocks = { Rush = {}, Attack2 = { OtherLock = true } }
            local rushEnables = 0
            local doneReportsFor = {}
            local oldWaitingInput, oldReturned = false, false
            local newWaitingInput, newReturned = false, false

            local gR191 = {
              _threads = {},
              _workingThreads = {},
              _eventListeners = {},
              _events = {},
              CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
              CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
              HubRoomData = {
                Hub_Main = {
                  OnLoadEvents = {
                    { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
                  },
                },
              },
              SessionState = { MapLoads = 42 },
              AudioState = {},
              ScreenAnchors = {},
            }
            gR191.thread = function(fn, ...)
              local co = coroutine.create(fn)
              assert(coroutine.resume(co, ...))
              return co
            end
            gR191.wait = function(dur, wtag)
              gR191._threads[#gR191._threads + 1] = { thread = assert(coroutine.running()), tag = wtag or "Untagged" }
              coroutine.yield()
            end
            gR191.waitUnmodified = gR191.wait
            -- Exact retail Main.lua:60-70 waitUntil consuming _events[ev] first!
            gR191.waitUntil = function(ev, wtag)
              if gR191._events[ev] ~= nil then
                gR191._events[ev] = nil
                return
              end
              local list = gR191._eventListeners[ev]
              if not list then list = {}; gR191._eventListeners[ev] = list end
              list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = wtag or "Untagged" }
              coroutine.yield()
            end
            gR191.killTaggedThreads = function(wtag)
              for i = #gR191._threads, 1, -1 do
                if gR191._threads[i].tag == wtag then table.remove(gR191._threads, i) end
              end
            end
            gR191.killWaitUntilThreads = function(ev) gR191._eventListeners[ev] = nil end
            gR191.notifyExistingWaiters = function(ev)
              local list = gR191._eventListeners[ev]
              gR191._eventListeners[ev] = nil
              for _, entry in ipairs(list or {}) do
                if coroutine.status(entry.Thread) == "suspended" then
                  assert(coroutine.resume(entry.Thread))
                end
              end
            end
            -- Exact retail Main.lua:254-269 notify caching _events[ev] = true when empty!
            gR191.notify = function(ev)
              local list = gR191._eventListeners[ev]
              if list ~= nil then
                gR191._eventListeners[ev] = nil
                for _, entry in ipairs(list) do
                  if coroutine.status(entry.Thread) == "suspended" then
                    assert(coroutine.resume(entry.Thread))
                  end
                end
              else
                gR191._eventListeners[ev] = nil
                gR191._events[ev] = true
              end
            end
            gR191.NotifyOnPlayerInput = function() end
            gR191.ToggleCombatControl = function(controls, on, name)
              for _, c in ipairs(controls or {}) do
                combatLocks[c] = combatLocks[c] or {}
                if on then
                  combatLocks[c][name] = nil
                  if c == "Rush" and name == "DeathLoopStart" then
                    rushEnables = rushEnables + 1
                  end
                else
                  combatLocks[c][name] = true
                end
              end
            end
            -- Exact retail DeathLoopLogic.lua:268-287 StartDeathLoop!
            gR191.StartDeathLoop = function(_source, args)
              gR191.ToggleCombatControl({ "Rush" }, false, "DeathLoopStart")
              gR191[args.PresentationFunctionName](gR191.CurrentRun, args.PresentationFunctionArgs or {})
              if args._onWaitInput then args._onWaitInput() end
              gR191.NotifyOnPlayerInput({ Notify = "ReattachCameraOnInput" })
              gR191.waitUntil("ReattachCameraOnInput")
              gR191.ToggleCombatControl({ "Rush" }, true, "DeathLoopStart")
              if args._onReturn then args._onReturn() end
            end
            gR191.IdExists = function() return false end
            for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
              "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
              gR191[noopFn] = function() end
            end
            local body = function() gR191.wait(0.2) end
            gR191.StartDeathLoopPresentation = body
            gR191.HubPostCreditsStartPresentation = body

            local sendCut = function(id, op)
              if op == "done" then doneReportsFor[id] = (doneReportsFor[id] or 0) + 1 end
              if auth.active and auth.id == id then Cutscene.report(auth, 1, op, now) end
            end

            local gateR191 = Gate.new()
            Gate.install(gateR191, gR191, "load")
            Gate.setMode(gateR191, gR191, "local")
            local cpR191 = CutscenePlay.new()
            CutscenePlay.attach(gateR191, gR191, cpR191)

            -- 1. Load 42 finishes via prior42 and parks on ReattachCameraOnInput (NO other listeners!).
            local id55 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 101, { op = spec.op, load = 42, allowSkip = true })
            eq(id55, 55, tag .. ": id55")
            gR191.thread(gR191.StartDeathLoop, nil, {
              PresentationFunctionName = spec.fn,
              _onWaitInput = function() oldWaitingInput = true end,
              _onReturn = function() oldReturned = true end,
            })
            CutscenePlay.update(cpR191, gR191, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
            if prior42 == "local_done" then
              local item42 = table.remove(gR191._threads, 1)
              assert(item42 and coroutine.resume(item42.thread))
            elseif prior42 == "auth_done" then
              Cutscene.report(auth, 1, "done", now)
              CutscenePlay.update(cpR191, gR191, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
            else
              Cutscene.report(auth, 1, "skip", now)
              CutscenePlay.update(cpR191, gR191, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
            end
            Cutscene.report(auth, 2, "done", now)
            eq(oldWaitingInput, true, tag .. ": old load-42 outer parked on ReattachCameraOnInput")
            eq(oldReturned, false)

            -- 2. Advance MapLoads 42 -> 43 WITHOUT KillNonPersistentThreads and with ZERO external listeners!
            combatLocks = { Rush = {}, Attack2 = { OtherLock = true } }
            rushEnables = 0
            gR191.SessionState.MapLoads = 43
            now = 61.0
            local id56 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 102, { op = spec.op, load = 43, allowSkip = true })
            eq(id56, 56, tag .. ": id56")

            local function launchNewOuter43()
              gR191.thread(gR191.StartDeathLoop, nil, {
                PresentationFunctionName = spec.fn,
                _onWaitInput = function() newWaitingInput = true end,
                _onReturn = function() newReturned = true end,
              })
            end
            if order43 == "retail_first" then
              launchNewOuter43()
              CutscenePlay.update(cpR191, gR191, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
            else
              CutscenePlay.update(cpR191, gR191, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
              launchNewOuter43()
            end

            -- 3. Early retail Main.notify("ReattachCameraOnInput") during active cut 56!
            --    Bucket was emptied -> retail Main.notify sets _events["ReattachCameraOnInput"] = true!
            gR191.notify("ReattachCameraOnInput")
            eq(gR191._events["ReattachCameraOnInput"], true, tag .. ": retail Main.notify cached _events['ReattachCameraOnInput']")
            eq(oldReturned, false, tag .. ": oldReturned == false during active cut 56")
            eq(newReturned, false, tag .. ": newReturned == false during active cut 56")
            eq(rushEnables, 0, tag .. ": rushEnables == 0 during active cut 56")
            eq(combatLocks.Rush.DeathLoopStart, true, tag .. ": Rush.DeathLoopStart stays locked during cut 56")
            eq(combatLocks.Attack2.OtherLock, true)

            -- 4. Finish or skip cut 56 -> CHECKPOINT BEFORE SECOND INPUT:
            --    Stale _events["ReattachCameraOnInput"] MUST have been cleared so load-43 outer waits!
            if end43 == "complete" then
              local item43 = table.remove(gR191._threads, 1)
              assert(item43 and coroutine.resume(item43.thread))
              eq(doneReportsFor[56], 1, tag .. ": cut 56 reported done once")
            else
              Cutscene.report(auth, 1, "skip", now + 0.5)
              CutscenePlay.update(cpR191, gR191, Cutscene.wire(auth, now + 0.5), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
            end
            eq(newWaitingInput, true, tag .. ": load-43 outer reached NotifyOnPlayerInput/waitUntil")
            eq(gR191._events["ReattachCameraOnInput"], nil, tag .. ": stale _events cache cleared before waitUntil")
            eq(newReturned, false, tag .. ": BEFORE 2nd input, newReturned MUST remain false")
            eq(rushEnables, 0, tag .. ": BEFORE 2nd input, rushEnables MUST remain 0")
            eq(combatLocks.Rush.DeathLoopStart, true, tag .. ": BEFORE 2nd input, Rush.DeathLoopStart MUST remain true")
            eq(combatLocks.Attack2.OtherLock, true, tag .. ": Attack2.OtherLock untouched")

            -- 5. Fire SECOND real Main.notify("ReattachCameraOnInput") -> unlocks cleanly!
            gR191.notify("ReattachCameraOnInput")
            eq(newReturned, true, tag .. ": AFTER 2nd input, load-43 outer returned")
            eq(rushEnables, 1, tag .. ": AFTER 2nd input, rushEnables == 1")
            eq(combatLocks.Rush.DeathLoopStart, nil, tag .. ": AFTER 2nd input, Rush.DeathLoopStart unlocked")
            eq(combatLocks.Attack2.OtherLock, true, tag .. ": Attack2.OtherLock still true")
            eq(oldReturned, false, tag .. ": stale load-42 outer never ran")
            Cutscene.report(auth, 2, "done", now + 1)
            eq(auth.active, false)
            eq(auth.reason, "all_done", tag .. ": authority reached all_done")
            Gate.uninstall(gateR191, gR191)
          end
        end
      end
    end

    -- (af) Round 20 R19-2: Direct call to BOTH production-hooked Hub presentations
    -- (StartDeathLoopPresentation / HubPostCreditsStartPresentation) WITHOUT StartDeathLoop
    -- and WITHOUT DeathLoopStart lock + authentic Main.lua _coroutinePool reuse!
    -- Returning to _coroutinePool and reusing the EXACT same coroutine object as an independent
    -- ReattachCameraOnInput listener on MapLoads=43 MUST NEVER be pruned by reconcileActiveLoad!
    for _, spec in ipairs({
      { op = "hub_respawn", fn = "StartDeathLoopPresentation" },
      { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation" },
    }) do
      local gR192 = {
        _coroutinePool = {},
        _threads = {},
        _workingThreads = {},
        _eventListeners = {},
        _events = {},
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
        CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
        HubRoomData = { Hub_Main = { OnLoadEvents = {} } },
        SessionState = { MapLoads = 42 },
        AudioState = {},
        ScreenAnchors = {},
      }
      gR192.thread = function(fn, ...)
        local co = table.remove(gR192._coroutinePool)
        if not co then
          co = coroutine.create(function(f, a1, a2, a3)
            while true do
              f(a1, a2, a3)
              f, a1, a2, a3 = coroutine.yield("task done")
            end
          end)
        end
        local okR, info = coroutine.resume(co, fn, ...)
        assert(okR, info)
        if info == "task done" then gR192._coroutinePool[#gR192._coroutinePool + 1] = co end
        return co
      end
      gR192.wait = function(dur, wtag)
        gR192._threads[#gR192._threads + 1] = { thread = assert(coroutine.running()), tag = wtag or "Untagged" }
        coroutine.yield()
      end
      gR192.waitUnmodified = gR192.wait
      gR192.waitUntil = function(ev, wtag)
        if gR192._events[ev] ~= nil then
          gR192._events[ev] = nil
          return
        end
        local list = gR192._eventListeners[ev]
        if not list then list = {}; gR192._eventListeners[ev] = list end
        list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = wtag or "Untagged" }
        coroutine.yield()
      end
      gR192.killTaggedThreads = function(wtag)
        for i = #gR192._threads, 1, -1 do
          if gR192._threads[i].tag == wtag then table.remove(gR192._threads, i) end
        end
      end
      gR192.killWaitUntilThreads = function(ev) gR192._eventListeners[ev] = nil end
      gR192.notifyExistingWaiters = function(ev)
        local list = gR192._eventListeners[ev]
        gR192._eventListeners[ev] = nil
        for _, entry in ipairs(list or {}) do
          if coroutine.status(entry.Thread) == "suspended" then
            local okR, info = coroutine.resume(entry.Thread)
            assert(okR, info)
            if info == "task done" then gR192._coroutinePool[#gR192._coroutinePool + 1] = entry.Thread end
          end
        end
      end
      gR192.notify = function(ev)
        local list = gR192._eventListeners[ev]
        if list ~= nil then
          gR192._eventListeners[ev] = nil
          for _, entry in ipairs(list) do
            if coroutine.status(entry.Thread) == "suspended" then
              local okR, info = coroutine.resume(entry.Thread)
              assert(okR, info)
              if info == "task done" then gR192._coroutinePool[#gR192._coroutinePool + 1] = entry.Thread end
            end
          end
        else
          gR192._eventListeners[ev] = nil
          gR192._events[ev] = true
        end
      end
      gR192.IdExists = function() return false end
      for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
        "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera" }) do
        gR192[noopFn] = function() end
      end
      local directBody = function() gR192.wait(0.1) end
      gR192.StartDeathLoopPresentation = directBody
      gR192.HubPostCreditsStartPresentation = directBody

      local gateR192 = Gate.new()
      Gate.install(gateR192, gR192, "load")
      Gate.setMode(gateR192, gR192, "local")
      local cpR192 = CutscenePlay.new()
      CutscenePlay.attach(gateR192, gR192, cpR192)

      -- 1. Directly invoke production-hooked Hub presentation via pooled thread (NO StartDeathLoop, NO DeathLoopStart lock)!
      local oldCo = gR192.thread(gR192[spec.fn], gR192.CurrentRun, {})
      local innerItem = table.remove(gR192._threads, 1)
      assert(innerItem)
      local okInner, infoInner = coroutine.resume(innerItem.thread)
      assert(okInner, infoInner)
      if infoInner == "task done" then gR192._coroutinePool[#gR192._coroutinePool + 1] = innerItem.thread end

      -- Verify oldCo returned to gR192._coroutinePool and was NEVER registered in cpR192.hubOuterCos!
      local foundOldInPool = false
      for i = #gR192._coroutinePool, 1, -1 do
        if gR192._coroutinePool[i] == oldCo then
          foundOldInPool = true
          -- Place oldCo at top of pool so the next thread() deterministically rents oldCo!
          table.remove(gR192._coroutinePool, i)
          gR192._coroutinePool[#gR192._coroutinePool + 1] = oldCo
          break
        end
      end
      eq(foundOldInPool, true, "R19-2 (" .. spec.op .. "): oldCo returned cleanly to _coroutinePool")
      eq(cpR192.hubOuterCos[oldCo], nil, "R19-2 (" .. spec.op .. "): direct presentation call did NOT pollute hubOuterCos")

      -- 2. Advance MapLoads -> 43, rent EXACT SAME oldCo for an independent ReattachCameraOnInput listener,
      --    plus a peer listener on the same event, then trigger reconcileActiveLoad via CutscenePlay.update!
      gR192.SessionState.MapLoads = 43
      local reusedHits, otherHits = 0, 0
      local reusedCo = gR192.thread(function()
        gR192.waitUntil("ReattachCameraOnInput")
        reusedHits = reusedHits + 1
      end)
      eq(reusedCo, oldCo, "R19-2 (" .. spec.op .. "): exact coroutine object reused from _coroutinePool")
      gR192.thread(function()
        gR192.waitUntil("ReattachCameraOnInput")
        otherHits = otherHits + 1
      end)
      CutscenePlay.update(cpR192, gR192, nil, 1, nil, 102, { localMode = true, hubMode = "local", loading = false })

      -- 3. Fire Main.notify("ReattachCameraOnInput") -> BOTH reused independent listener AND peer listener receive 1 hit!
      gR192.notify("ReattachCameraOnInput")
      eq(reusedHits, 1, "R19-2 (" .. spec.op .. "): reused pooled independent listener notified == 1")
      eq(otherHits, 1, "R19-2 (" .. spec.op .. "): peer listener on same event notified == 1")
      Gate.uninstall(gateR192, gR192)
    end

    -- (ag) Round 21 R20-1: Stale ReattachCameraOnInput listener cleared EXTERNALLY before
    -- MapLoads=43 (NOT by CutscenePlay itself):
    --   * Path A (`hub_local_leave`): real production `HubLocal.frame` -> `HubLocal.leave`
    --   * Path B (`retail_kill_wait`): external `killWaitUntilThreads("ReattachCameraOnInput")`
    --     (e.g. retail HubPresentation.lua:5007 BountyBoardUnlockedFirstPresentation)
    -- Covers 2 clearPaths x 2 ops x 3 load-42 prior paths x 2 load-43 arrival orders x 2 load-43
    -- endings (48 zero-external-listener cases) + 4 independent-listener control cases!
    local function runR201Case(clearPath, spec, prior42, order43, end43, withExtListener)
      local tag = ("R20-1 (%s/%s/%s/%s/%s/ext=%s)"):format(
        clearPath, spec.op, prior42, order43, end43, tostring(withExtListener))
      local auth = Cutscene.new()
      auth.serial = 54 -- yields cut 55, then cut 56
      local now = 70.0
      local combatLocks = { Rush = {}, Attack2 = { OtherLock = true } }
      local rushEnables = 0
      local doneReportsFor = {}
      local oldWaitingInput, oldReturned = false, false
      local newWaitingInput, newReturned = false, false

      local gR201 = {
        _threads = {},
        _workingThreads = {},
        _eventListeners = {},
        _events = {},
        CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "Hub_Main" } },
        CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } },
        HubRoomData = {
          Hub_Main = {
            OnLoadEvents = {
              { FunctionName = "StartDeathLoop", Args = { PresentationFunctionName = "HubPostCreditsStartPresentation", PresentationFunctionArgs = {} } },
            },
          },
        },
        SessionState = { MapLoads = 42 },
        AudioState = {},
        ScreenAnchors = {},
      }
      gR201.thread = function(fn, ...)
        local co = coroutine.create(fn)
        assert(coroutine.resume(co, ...))
        return co
      end
      gR201.wait = function(dur, wtag)
        gR201._threads[#gR201._threads + 1] = { thread = assert(coroutine.running()), tag = wtag or "Untagged" }
        coroutine.yield()
      end
      gR201.waitUnmodified = gR201.wait
      gR201.waitUntil = function(ev, wtag)
        if gR201._events[ev] ~= nil then
          gR201._events[ev] = nil
          return
        end
        local list = gR201._eventListeners[ev]
        if not list then list = {}; gR201._eventListeners[ev] = list end
        list[#list + 1] = { Event = ev, Thread = assert(coroutine.running()), Tag = wtag or "Untagged" }
        coroutine.yield()
      end
      gR201.killTaggedThreads = function(wtag)
        for i = #gR201._threads, 1, -1 do
          if gR201._threads[i].tag == wtag then table.remove(gR201._threads, i) end
        end
      end
      gR201.killWaitUntilThreads = function(ev) gR201._eventListeners[ev] = nil end
      gR201.notifyExistingWaiters = function(ev)
        local list = gR201._eventListeners[ev]
        gR201._eventListeners[ev] = nil
        for _, entry in ipairs(list or {}) do
          if coroutine.status(entry.Thread) == "suspended" then
            assert(coroutine.resume(entry.Thread))
          end
        end
      end
      gR201.notify = function(ev)
        local list = gR201._eventListeners[ev]
        if list ~= nil then
          gR201._eventListeners[ev] = nil
          for _, entry in ipairs(list) do
            if coroutine.status(entry.Thread) == "suspended" then
              assert(coroutine.resume(entry.Thread))
            end
          end
        else
          gR201._eventListeners[ev] = nil
          gR201._events[ev] = true
        end
      end
      gR201.NotifyOnPlayerInput = function() end
      gR201.ToggleCombatControl = function(controls, on, name)
        for _, c in ipairs(controls or {}) do
          combatLocks[c] = combatLocks[c] or {}
          if on then
            combatLocks[c][name] = nil
            if c == "Rush" and name == "DeathLoopStart" then rushEnables = rushEnables + 1 end
          else
            combatLocks[c][name] = true
          end
        end
      end
      gR201.StartDeathLoop = function(_source, args)
        gR201.ToggleCombatControl({ "Rush" }, false, "DeathLoopStart")
        gR201[args.PresentationFunctionName](gR201.CurrentRun, args.PresentationFunctionArgs or {})
        if args._onWaitInput then args._onWaitInput() end
        gR201.NotifyOnPlayerInput({ Notify = "ReattachCameraOnInput" })
        gR201.waitUntil("ReattachCameraOnInput")
        gR201.ToggleCombatControl({ "Rush" }, true, "DeathLoopStart")
        if args._onReturn then args._onReturn() end
      end
      gR201.IdExists = function() return false end
      for _, noopFn in ipairs({ "SetCameraClamp", "FadeIn", "AdjustColorGrading",
        "AdjustFullscreenBloom", "SetColor", "SetAlpha", "SetAnimation", "PanCamera", "LockCamera",
        "ShowCombatUI" }) do
        gR201[noopFn] = function() end
      end
      local body = function() gR201.wait(0.2) end
      gR201.StartDeathLoopPresentation = body
      gR201.HubPostCreditsStartPresentation = body

      local sendCut = function(id, op)
        if op == "done" then doneReportsFor[id] = (doneReportsFor[id] or 0) + 1 end
        if auth.active and auth.id == id then Cutscene.report(auth, 1, op, now) end
      end

      local gateR201 = Gate.new()
      Gate.install(gateR201, gR201, "load")
      Gate.setMode(gateR201, gR201, "local")
      local cpR201 = CutscenePlay.new()
      CutscenePlay.attach(gateR201, gR201, cpR201)

      -- 1. Load 42 finishes via prior42 and parks on ReattachCameraOnInput.
      local id55 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 101, { op = spec.op, load = 42, allowSkip = true })
      eq(id55, 55, tag .. ": id55")
      gR201.thread(gR201.StartDeathLoop, nil, {
        PresentationFunctionName = spec.fn,
        _onWaitInput = function() oldWaitingInput = true end,
        _onReturn = function() oldReturned = true end,
      })
      CutscenePlay.update(cpR201, gR201, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
      if prior42 == "local_done" then
        local item42 = table.remove(gR201._threads, 1)
        assert(item42 and coroutine.resume(item42.thread))
      elseif prior42 == "auth_done" then
        Cutscene.report(auth, 1, "done", now)
        CutscenePlay.update(cpR201, gR201, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
      else
        Cutscene.report(auth, 1, "skip", now)
        CutscenePlay.update(cpR201, gR201, Cutscene.wire(auth, now), 1, sendCut, 101, { localMode = true, hubMode = "local", loading = false })
      end
      Cutscene.report(auth, 2, "done", now)
      eq(oldWaitingInput, true, tag .. ": load-42 outer parked on ReattachCameraOnInput")

      -- 2. Clear load-42 ReattachCameraOnInput listener EXTERNALLY (NOT by CutscenePlay)!
      if clearPath == "hub_local_leave" then
        local hubSt = HubLocal.new()
        hubSt.mode = "local"
        local leaveView = {
          snaps = { { tick = 10, room = { mode = "view", name = "F_Opening01" } } },
          cutscenePlay = cpR201,
        }
        HubLocal.frame(hubSt, leaveView, gR201, Gate, gateR201)
        eq(hubSt.mode, "view", tag .. ": production HubLocal.frame triggered HubLocal.leave")
        eq(gR201._eventListeners["ReattachCameraOnInput"], nil, tag .. ": HubLocal.leave cleared old listener")
        -- Re-enter Hub local mode for load 43:
        Gate.setMode(gateR201, gR201, "local")
        gR201.CurrentHubRoom = { Name = "Hub_Main", CameraClamps = { 1, 2 } }
      else
        gR201.killWaitUntilThreads("ReattachCameraOnInput")
        eq(gR201._eventListeners["ReattachCameraOnInput"], nil, tag .. ": external killWaitUntilThreads cleared old listener")
      end

      -- Optional independent external listener control (must wake exactly once on first notify!):
      local extHits = 0
      if withExtListener then
        gR201.thread(function()
          gR201.waitUntil("ReattachCameraOnInput")
          extHits = extHits + 1
        end)
      end

      -- 3. Advance MapLoads -> 43 and start cut 56!
      combatLocks = { Rush = {}, Attack2 = { OtherLock = true } }
      rushEnables = 0
      gR201.SessionState.MapLoads = 43
      now = 71.0
      local id56 = Cutscene.start(auth, spec.kind, { 1, 2 }, now, 60, 102, { op = spec.op, load = 43, allowSkip = true })
      eq(id56, 56, tag .. ": id56")
      local function launchNewOuter43()
        gR201.thread(gR201.StartDeathLoop, nil, {
          PresentationFunctionName = spec.fn,
          _onWaitInput = function() newWaitingInput = true end,
          _onReturn = function() newReturned = true end,
        })
      end
      if order43 == "retail_first" then
        launchNewOuter43()
        CutscenePlay.update(cpR201, gR201, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
      else
        CutscenePlay.update(cpR201, gR201, Cutscene.wire(auth, now), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
        launchNewOuter43()
      end

      -- 4. Deliver early retail Main.notify("ReattachCameraOnInput") during active cut 56!
      gR201.notify("ReattachCameraOnInput")
      if withExtListener then
        eq(extHits, 1, tag .. ": independent external listener woke == 1")
      else
        eq(gR201._events["ReattachCameraOnInput"], true, tag .. ": early Main.notify cached _events['ReattachCameraOnInput']")
      end
      eq(oldReturned, false, tag .. ": oldReturned == false during active cut 56")
      eq(newReturned, false, tag .. ": newReturned == false during active cut 56")
      eq(rushEnables, 0, tag .. ": rushEnables == 0 during active cut 56")
      eq(combatLocks.Rush.DeathLoopStart, true)
      eq(combatLocks.Attack2.OtherLock, true)

      -- 5. Finish or skip cut 56 -> CHECKPOINT BEFORE SECOND INPUT!
      if end43 == "complete" then
        local item43 = table.remove(gR201._threads, 1)
        assert(item43 and coroutine.resume(item43.thread))
        eq(doneReportsFor[56], 1, tag .. ": cut 56 reported done once")
      else
        Cutscene.report(auth, 1, "skip", now + 0.5)
        CutscenePlay.update(cpR201, gR201, Cutscene.wire(auth, now + 0.5), 1, sendCut, 102, { localMode = true, hubMode = "local", loading = false })
      end
      eq(newWaitingInput, true, tag .. ": load-43 outer reached NotifyOnPlayerInput/waitUntil")
      eq(oldReturned, false, tag .. ": BEFORE 2nd input, oldReturned == false")
      eq(newReturned, false, tag .. ": BEFORE 2nd input, newReturned == false")
      eq(rushEnables, 0, tag .. ": BEFORE 2nd input, rushEnables == 0")
      eq(combatLocks.Rush.DeathLoopStart, true, tag .. ": BEFORE 2nd input, Rush.DeathLoopStart == true")
      eq(combatLocks.Attack2.OtherLock, true, tag .. ": BEFORE 2nd input, Attack2.OtherLock == true")

      -- 6. Second real Main.notify("ReattachCameraOnInput") -> unlocks cleanly!
      gR201.notify("ReattachCameraOnInput")
      eq(newReturned, true, tag .. ": AFTER 2nd input, newReturned == true")
      eq(rushEnables, 1, tag .. ": AFTER 2nd input, rushEnables == 1")
      eq(combatLocks.Rush.DeathLoopStart, nil, tag .. ": AFTER 2nd input, Rush.DeathLoopStart == nil")
      eq(combatLocks.Attack2.OtherLock, true, tag .. ": AFTER 2nd input, Attack2.OtherLock == true")
      if withExtListener then
        eq(extHits, 1, tag .. ": independent external listener stayed == 1")
      end
      Cutscene.report(auth, 2, "done", now + 1)
      eq(auth.active, false)
      eq(auth.reason, "all_done", tag .. ": authority reached all_done")
      Gate.uninstall(gateR201, gR201)
    end

    for _, clearPath in ipairs({ "hub_local_leave", "retail_kill_wait" }) do
      for _, spec in ipairs({
        { op = "hub_respawn", fn = "StartDeathLoopPresentation", kind = "HubRespawn" },
        { op = "hub_post_credits", fn = "HubPostCreditsStartPresentation", kind = "HubPostCredits" },
      }) do
        for _, prior42 in ipairs({ "local_done", "auth_done", "auth_skipped" }) do
          for _, order43 in ipairs({ "retail_first", "cue_first" }) do
            for _, end43 in ipairs({ "complete", "skip" }) do
              runR201Case(clearPath, spec, prior42, order43, end43, false)
            end
          end
        end
        -- Independent external listener control for each clearPath x op:
        runR201Case(clearPath, spec, "local_done", "retail_first", "complete", true)
      end
    end
  end

  -- Case 4: Error / cancel mid-presentation restores globals immediately with zero leak.
  runSchedulerScenario("P-S1.4 error-and-cancel-exit", function(gs, cpS)
    gs.DeathPresentation = function()
      gs.thread(function() gs.waitUnmodified(0.03) end)
      gs.wait(0.01)
      error("simulated_presentation_error")
    end
    CutscenePlay.update(cpS, gs, { id = 14, cue = { op = "death", cleared = true, trueEnding = true } }, 1, function() end, 1)
    return function() eq(cpS.errors, 1) end
  end)

  -- Case 5: BiomeMapPresentation spawns thread(PlayVoiceLines) with wait(0.1), then reads
  -- global CurrentRun.ShrineBountiesCompleted + verifies source={} (not CurrentRun).
  runSchedulerScenario("P-S1.5 biome-map-with-yielding-voiceline-child", function(gs, cpS)
    local sourceHasHero, seenBounties = nil, nil
    gs.BiomeMapPresentation = function(source)
      sourceHasHero = type(source) == "table" and source.Hero ~= nil
      gs.thread(function() gs.wait(0.1) end)
      seenBounties = 0
      for _ in pairs(gs.CurrentRun.ShrineBountiesCompleted or {}) do seenBounties = seenBounties + 1 end
    end
    CutscenePlay.update(cpS, gs, { id = 15, cue = { op = "biome_map", key = "F_PostBoss01" } }, 1, function() end, 1)
    return function()
      eq(sourceHasHero, false, "BiomeMapPresentation 1st arg is source={}, not CurrentRun")
      eq(seenBounties, 0, "BiomeMapPresentation still sees empty ShrineBountiesCompleted after child yield")
      eq(gs.CurrentRun.ShrineBountiesCompleted.A, true, "real ShrineBountiesCompleted untouched")
    end
  end)

  -- Duration=0 cancel cleanup & zero locks
  local cpCancel = CutscenePlay.new()
  g.thread = function(fn) local co = coroutine.create(fn); assert(coroutine.resume(co)) end
  g.DeathPresentation = function() g.wait(0.5) end
  CutscenePlay.update(cpCancel, g, { id = 4, cue = { op = "death", cleared = true } }, 1, function() end, 1)
  cpCancel.active.soundIds = { 77 }
  CutscenePlay.cancel(cpCancel, g, "test")
  ok(#fadeDurs >= 1)
  for _, d in ipairs(fadeDurs) do eq(d, 0, "FadeIn Duration == 0") end
  for _, d in ipairs(colorDurs) do eq(d, 0, "AdjustColorGrading Duration == 0") end
  for _, d in ipairs(bloomDurs) do eq(d, 0, "AdjustFullscreenBloom Duration == 0") end
  for _, d in ipairs(soundDurs) do eq(d, 0, "X-5: StopSound Duration == 0") end
  eq(moveLocks, 0, "X-2: visual playback holds zero TogglePlayerMove locks")
  eq(combatLocks, 0, "S1/X-2: visual playback holds zero ToggleCombatControl locks")
  eq(speedWrites, 0, "F1: never writes hardcoded 540 speed")
  local cpLines = {}
  CutscenePlay.lines(cp, cpLines)
  ok(table.concat(cpLines, "\n"):find("cutscenePlayFallbacks total=2", 1, true) ~= nil)
end)

test("8. S3, S5, S6, S7 & X-5/X-7: HubLocal Duration=0, RoomIntro no-false-play, Authlean 0-delay overlook", function()
  -- S3 & X-5: HubLocal.leave and HubLocal.install flashback exit both use Duration = 0.
  local durs = {}
  local gHub = {
    SessionState = { InFlashback = true },
    AudioState = { SecretMusicId = 88 },
    FadeIn = function(a) durs[#durs + 1] = a and a.Duration end,
    AdjustColorGrading = function(a) durs[#durs + 1] = a and a.Duration end,
    AdjustFullscreenBloom = function(a) durs[#durs + 1] = a and a.Duration end,
    StopSound = function(a) durs[#durs + 1] = a and a.Duration end,
    ShowCombatUI = function() end,
  }
  local hub = HubLocal.new()
  HubLocal.leave(hub, gHub, Gate, Gate.new())
  ok(#durs >= 3)
  for _, d in ipairs(durs) do eq(d, 0, "HubLocal Duration must be 0") end

  -- S5 & X-7 (D137 Layer-3): RoomIntro never mutates CurrentRun.IsDreamRun and missing local fn records explicit fallback without incrementing played.
  local ri = RoomIntro.new()
  local fadeDur = nil
  local gRi = {
    CurrentRun = { IsDreamRun = false, CurrentRoom = { Name = "F_Combat01" } },
    RoomData = { F_Combat01 = { EntranceFunctionName = "NonExistentIntroFn" } },
    FadeIn = function(a) fadeDur = a and a.Duration end,
    thread = function(fn) fn() end,
  }
  RoomIntro.update(ri, gRi, { inst = 1, name = "F_Combat01" }, 1, 40000, { enableLocalIntro = true })
  eq(gRi.CurrentRun.IsDreamRun, false, "global CurrentRun.IsDreamRun never mutated")
  eq(ri.played, 0, "X-7: missing local intro must NOT increment played")
  eq(Fallback.count(ri.fallbacks, "room_intro_local_fn_missing"), 1)
  eq(fadeDur, 0)
  local riLines = {}
  RoomIntro.lines(ri, riLines)
  ok(table.concat(riLines, "\n"):find("roomIntroFallbacks total=1", 1, true) ~= nil)

  -- S6 (D137): authlean.lua is retired; PresentationEffects policies enforce wait handling.
  eq(PresentationEffects.waitPolicies.FullScreenFadeOutAnimation.kind, "noop")
  eq(PresentationEffects.waitPolicies.WaitForEndOverlookAdvancedInput.kind, "overlook_immediate")
end)

test("9. F4, F6, F7 & M11: Own teleport_unavailable, NetHud ScreenWidth, waitUntil fallbacks, HubStream missing dt", function()
  -- F4: Own tracks teleport_fallback AND teleport_unavailable distinctly.
  local snap = {
    tick = 1, time = 1.0,
    ack = { 0 },
    hud = { { hp = 100, mhp = 100, blk = { "seatNav" } } },
    ents = { { k = "h1", c = "hero", s = 1, x = 50, y = 0 } },
  }
  local own1 = Own.new()
  Own.frame(own1, {
    GetLocation = function() return { X = 0, Y = 0 } end,
    Teleport = function() end,
    AddInputBlock = function() end,
    RemoveInputBlock = function() end,
  }, 1.0, snap, 1, 40000, false, nil, nil)
  eq(own1.pauseDriveMode, "teleport_fallback")
  eq(Fallback.count(own1.fallbacks, "own_pause_drive_teleport_fallback"), 1)

  local own2 = Own.new()
  Own.frame(own2, {
    GetLocation = function() return { X = 0, Y = 0 } end,
    AddInputBlock = function() end,
    RemoveInputBlock = function() end,
  }, 1.0, snap, 1, 40000, false, nil, nil)
  eq(own2.pauseDriveMode, "teleport_unavailable", "F4: missing Teleport must not be labeled teleport_fallback")
  eq(Fallback.count(own2.fallbacks, "own_pause_drive_teleport_unavailable"), 1)

  -- F6: NetHud missing ScreenWidth records explicit fallback and exposes netHudFallbacks line.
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
  local hudLines = {}
  NetHud.lines(hud, hudLines)
  ok(hudLines[1]:find("netHudFallbacks total=1", 1, true) ~= nil)

  -- M11: HubStream.take records hub_stream_missing_dt and exposes fallbacks via Stream.fallbackLine.
  local hs = HubStream.new()
  HubStream.take(hs, 1024, 1.0, nil)
  eq(Fallback.count(hs.fallbacks, "hub_stream_missing_dt"), 1)
  ok(HubStream.fallbackLine(hs, 1):find("hubStreamFallbacks_1 total=1", 1, true) ~= nil)

  -- B3: Fallback.setDefaultLogger fires automatically when logFn is omitted.
  local logged = {}
  local prevDef = Fallback.getDefaultLogger()
  Fallback.setDefaultLogger(function(msg) logged[#logged + 1] = msg end)
  Fallback.record(Fallback.newBucket(), "test_default_logger_probe", "reason=unit")
  Fallback.setDefaultLogger(prevDef)
  eq(#logged, 1, "B3: defaultLogger received fallback warning")
  ok(logged[1]:find("[H2T-fallback] test_default_logger_probe", 1, true) ~= nil)

  -- F7: Cutscene / Dialogue / RoomSyncHook waitUntil poll fallback tracking.
  local prevRom = rom
  rom = {
    game = { wait = function() end },
    log = { info = function() end, warning = function() end },
  }
  -- D137 MP-05: CutscenePart never blocks authority coroutines (WaitCutsceneBarrier retired, CutsceneHooks empty).
  eq(CutscenePart.methods.WaitCutsceneBarrier, nil, "D137 MP-05: WaitCutsceneBarrier retired")
  local cg = attachMethods({ fallbacks = Fallback.newBucket() }, CutscenePart)
  eq(next(cg:CutsceneHooks()), nil, "D137 MP-05: CutsceneHooks installs zero world-freeze hooks")

  local dg = attachMethods({
    session = Session.new("serve", 2),
    fallbacks = Fallback.newBucket(),
    OnlineSeats = function() return { 1, 2 } end,
  }, DialoguePart)
  dg.TalkGatherReasons = function() return { [2] = "far" } end
  local ts = dg:TalkState()
  rom.game.wait = function() if ts and ts.gather then ts.gather.result = "ready" end end
  assert(coroutine.resume(coroutine.create(function() dg:TalkGather(1, { Name = "NPC_Hecate", ObjectId = 10 }, { Name = "Line01" }) end)))
  eq(ts.gatherWaitMode, "poll_fallback")
  eq(Fallback.count(dg.fallbacks, "talk_gather_wait_poll_fallback"), 1)

  local rg = attachMethods({
    session = Session.new("serve", 2),
    roomSyncClock = function() return 1.0 end,
    fallbacks = Fallback.newBucket(),
  }, RoomSyncPart)
  rom.game.wait = function() rg.roomSync.phase = "released" end
  assert(coroutine.resume(coroutine.create(function() rg:HoldRoomStart({ Name = "F_Combat01" }) end)))
  eq(rg.roomSync.waitMode, "poll_fallback")
  eq(Fallback.count(rg.fallbacks, "room_sync_wait_poll_fallback"), 1)
  rom = prevRom
end)

-- ---------------------------------------------------------------------------
-- 10. D137 v0.2.0 Mechanical Architectural Constitution Guards
-- ---------------------------------------------------------------------------

test("10. D137 constitution: 18 deleted modules purged (0 files, 0 dead refs), zero #queue in src/net/, zero Bug-2 hardcodes, Layer-2 isolation, 0 .ps1", function()
  local function gitLines(cmd)
    local p = assert(io.popen(cmd, "r"))
    local out = {}
    for line in p:lines() do
      local trimmed = line:gsub("\r$", "")
      if trimmed ~= "" then out[#out + 1] = trimmed end
    end
    p:close()
    return out
  end

  local deletedFiles = {
    -- 7 deleted C++ virtual-pad / sampler headers
    "native/host-input/local-device.hpp",
    "native/host-input/active-sample-core.hpp",
    "native/host-input/active-sample-runtime.hpp",
    "native/host-input/observe-sampler-candidate.hpp",
    "native/host-input/observe-sampler-core.hpp",
    "native/host-input/observe-sampler-lua.hpp",
    "native/host-input/observe-sampler-runtime.hpp",
    -- 11 deleted Lua modules
    "src/protocol/actions.lua",
    "src/client/input.lua",
    "src/client/local_seat.lua",
    "src/authority/input_edges.lua",
    "src/hack/host_input.lua",
    "src/hack/guest_input.lua",
    "src/hack/aim.lua",
    "src/hack/pres_mirror.lua",
    "src/client/pres_mirror.lua",
    "src/hack/authlean.lua",
    "src/hack/room_intro.lua",
    "src/multiplayer/camera.lua",
  }

  for _, rel in ipairs(deletedFiles) do
    local f = io.open(root .. "/" .. rel, "rb")
    if f then f:close() end
    eq(f, nil, "deleted legacy module must not exist on disk: " .. rel)
  end

  local deletedLuaImports = {
    "protocol/actions.lua",
    "client/input.lua",
    "client/local_seat.lua",
    "authority/input_edges.lua",
    "hack/host_input.lua",
    "hack/guest_input.lua",
    "hack/aim.lua",
    "hack/pres_mirror.lua",
    "client/pres_mirror.lua",
    "hack/authlean.lua",
    "hack/room_intro.lua",
    "multiplayer/camera.lua",
  }
  local deletedCppIncludes = {
    "local-device.hpp",
    "active-sample-core.hpp",
    "active-sample-runtime.hpp",
    "observe-sampler-candidate.hpp",
    "observe-sampler-core.hpp",
    "observe-sampler-lua.hpp",
    "observe-sampler-runtime.hpp",
  }

  local tracked = gitLines('git -C "' .. root .. '" ls-files src native launcher tools tests')
  local deadHits = {}
  for _, rel in ipairs(tracked) do
    if rel ~= "tests/d136_constitution.lua" and not rel:match("%.bin$") and not rel:match("%.png$") and not rel:match("%.exe$") then
      local f = io.open(root .. "/" .. rel, "rb")
      if f then
        local txt = f:read("*a")
        f:close()
        for _, mod in ipairs(deletedLuaImports) do
          local esc = mod:gsub("([%.%-])", "%%%1")
          if txt:match('import%s*%(?%s*["\']' .. esc .. '["\']')
            or txt:match('require%s*%(?%s*["\']' .. esc .. '["\']')
            or txt:match('dofile%s*%(?%s*["\'][^"\']*' .. esc .. '["\']') then
            deadHits[#deadHits + 1] = rel .. " -> " .. mod
          end
        end
        for _, hdr in ipairs(deletedCppIncludes) do
          local esc = hdr:gsub("([%.%-])", "%%%1")
          if txt:match('#include%s*["<][^">]*' .. esc .. '[">]') then
            deadHits[#deadHits + 1] = rel .. " -> " .. hdr
          end
        end
      end
    end
  end
  eq(#deadHits, 0, "zero dead import/require/dofile/#include refs to 18 deleted modules: " .. table.concat(deadHits, "; "))

  -- Guard B: Bug 1A — src/net/ must never use #queue / #self.queue (strict head/tail ring arithmetic).
  for _, netRel in ipairs({ "src/net/tcp.lua", "src/net/steam_transport.lua" }) do
    local txt = readSource(netRel)
    eq(txt:match("#[%w_%.]*queue%f[^%w_]"), nil, netRel .. " must have zero #queue usage (Bug 1A)")
  end

  -- Guard C: Bug 2 — src/hack/guest_gate.lua minimalRoom must never hardcode Flipped = false or "H2TGuestView".
  local gateTxt = readSource("src/hack/guest_gate.lua"):gsub("%-%-[^\n]*", "")
  eq(gateTxt:match("Flipped%s*=%s*false"), nil, "guest_gate.lua must have zero Flipped = false hardcode (Bug 2)")
  eq(gateTxt:match('Encounter%s*=%s*%{%s*Name%s*=%s*"H2TGuestView"'), nil, "guest_gate.lua must have zero H2TGuestView encounter hardcode (Bug 2)")

  -- Guard D: Layer-2 core (src/authority/, src/multiplayer/, and src/gameplay/) must have zero Leaf-1 peripheral/source-tag calls.
  local forbiddenLayer2 = {
    "IsControlDown", "GetCursorPosition", "UseMouse", "aiLocked",
    "human%-native", "needsLocalPad", "h2t_observe", "h2t_active", "h2t_guest_submit",
  }
  local layer2Hits = {}
  local l2Files = gitLines('git -C "' .. root .. '" ls-files src/authority src/multiplayer src/gameplay')
  for _, rel in ipairs(l2Files) do
    if rel:match("%.lua$") then
      local txt = readSource(rel)
      for _, pat in ipairs(forbiddenLayer2) do
        if txt:match(pat) then
          layer2Hits[#layer2Hits + 1] = rel .. ":" .. pat
        end
      end
    end
  end
  eq(#layer2Hits, 0, "src/authority, src/multiplayer & src/gameplay must have zero Leaf-1 peripheral/source-tag calls: " .. table.concat(layer2Hits, "; "))

  -- Guard E: Zero .ps1 files in git index.
  local ps1Files = gitLines('git -C "' .. root .. '" ls-files "*.ps1"')
  eq(#ps1Files, 0, "git ls-files *.ps1 must be 0: " .. table.concat(ps1Files, ", "))
end)

print(("d136_constitution: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
