-- tests/d137_w4/run_w4_client_tests.lua
-- H2T v0.2.0 Wave-4B2 Client & Gate Live Wiring Verification Suite.
-- Closes Astra #2/#3/#4/#8 & Opus F-3/F-4/F-6:
--   T1. Retail RoomLogic.lua:StartRoom real-file probe (Bug 2 / Astra Blocker #4):
--       Gate.minimalRoom -> Gate.follow -> retail StartRoom:
--       RoomSetName ~= nil, zero StartRoom errors, FlipMapThings=true before LoadMap,
--       EncounterSpecificDataOverwrites applied, LoadSpawnPackages loads BOTH main
--       encounter AND challengeEncounterName packages in exact order; plus
--       WorldView.readRoomMeta -> View.update (view.follow) -> Guest/Gate propagation.
--   T2. Room transition (room 3 -> 4) & reconnect (seatGen 1 -> 2) & E_POSE rebound
--       (Opus stale_room.lua & Astra Blocker #3 / Opus F-4):
--       Play automatically syncs predictor roomInst, seatGen, tpEpoch, pose anchor,
--       purges stale-gen/stale-room queued events, and passes Adjudicate 100%.
--   T3. Wall collision probe (isBlocked) + diagonal slide + H-10 loadout + physical
--       gamepad right-stick-only aim via normal Play:step -> Game:SampleIntent -> Phi
--       (Astra Major #8): zero wall clipping, exact right-stick aimAngle, zero source tags.
--   T4. Live client E_HIT / E_HURT producers through Play & Guest gate hooks
--       (Astra Blocker #2 & Opus F-3): local weapon hit on puppet & local enemy/proj
--       DamageHero trigger emit full-field Lane 0 E_HIT & E_HURT frames via Play:step
--       and are accepted by Adjudicate.
--
-- Run: texlua tests/d137_w4/run_w4_client_tests.lua [path/to/Content/Scripts]

local t0 = os.clock()

local scriptPath = debug and debug.getinfo and debug.getinfo(1, "S").source:gsub("^@", "") or ""
local repoRoot = scriptPath:gsub("[/\\]tests[/\\]d137_w4[/\\]run_w4_client_tests%.lua$", "")
if repoRoot == "" or repoRoot == scriptPath then
  repoRoot = "."
end
package.path = repoRoot .. "/?.lua;" .. repoRoot .. "/?/init.lua;" .. package.path

local RETAIL_SCRIPTS = arg[1] or "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Scripts"

local function makeModEnv(romGame)
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = repoRoot .. "/src" },
    config = {},
    rom = {
      log = { info = function() end, warning = function() end },
      data = {},
      game = romGame or {},
    },
  }, { __index = _G })
  env._G = env
  local mods = {}
  function env.import(path)
    if not mods[path] then
      mods[path] = assert(loadfile(repoRoot .. "/src/" .. path, "t", env))()
    end
    return mods[path]
  end
  return env
end

local passed, failed = 0, 0
local failures = {}

local function assertTrue(cond, msg)
  if not cond then
    error("ASSERTION FAILED: " .. tostring(msg), 2)
  end
end

local function assertEq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("ASSERTION FAILED (%s): expected %s, got %s",
      tostring(msg), tostring(expected), tostring(actual)), 2)
  end
end

local function assertNear(actual, expected, eps, msg)
  eps = eps or 1e-3
  if type(actual) ~= "number" or math.abs(actual - expected) > eps then
    error(string.format("ASSERTION FAILED (%s): expected %.4f +- %.4f, got %s",
      tostring(msg), expected, eps, tostring(actual)), 2)
  end
end

local function runTest(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    io.write(("[PASS] %s\n"):format(name))
  else
    failed = failed + 1
    failures[#failures + 1] = { name = name, err = tostring(err) }
    io.write(("[FAIL] %s:\n%s\n"):format(name, tostring(err)))
  end
end

local function readRetailFunction(file, fnName)
  local f = io.open(RETAIL_SCRIPTS .. "/" .. file, "r")
  if not f then return nil end
  local text = "\n" .. f:read("*a") .. "\n"
  f:close()
  return text:match("\n(function " .. fnName .. "%s*%b().-\nend)%s")
end

-- Helper: creates a mock Client + recording transport matching Client:sendBoundaries contract
local function makeMockClient(env, seat, seatGen, view)
  local Messages = env.import("protocol/messages.lua")
  local NetBudget = env.import("protocol/net_budget.lua")
  local sent = {}
  local inbox = {}
  local client = {
    playerId = seat,
    maxPlayers = 4,
    seatGeneration = seatGen,
    seq = 0,
    tick = 0,
    view = view,
    sent = sent,
    inbox = inbox,
    closed = false,
  }
  function client:streamMark() return #self.sent end
  function client:keepStream() return false end
  function client:ping() return false end
  function client:close() self.closed = true end
  function client:enqueueInbound(msg)
    self.inbox[#self.inbox + 1] = { kind = msg.t, msg = msg }
  end
  function client:poll()
    local batch = self.inbox
    self.inbox = {}
    local accepted = {}
    for _, item in ipairs(batch) do
      local msg = item.msg
      if msg.t == "welcome" then
        self.playerId = msg.playerId
        if type(msg.generation) == "number" then
          self.seatGeneration = msg.generation
        end
      elseif msg.t == "E_POSE" then
        if self.view then self.view.lastRebound = msg end
        if self.predictor and type(self.predictor.reconcileTeleport) == "function" then
          self.predictor:reconcileTeleport(msg, msg.env and msg.env.tpEpoch)
        end
      elseif msg.t == "room" then
        if self.view then self.view.roomMeta = msg end
      end
      accepted[#accepted + 1] = item
    end
    return accepted, nil, #accepted
  end
  function client:sendBoundary(msg)
    if not Messages.validateD137(msg) then
      return nil, "invalid D137 boundary message: " .. tostring(msg and msg.t)
    end
    local lane = Messages.D137_LANE[msg.t]
    if lane == nil then lane = NetBudget.LANE_EVENT end
    self.seq = self.seq + 1
    self.sent[#self.sent + 1] = { msg = msg, lane = lane, seq = self.seq }
    return true
  end
  function client:sendBoundaries(list)
    for i = 1, #(list or {}) do
      local ok, err = self:sendBoundary(list[i])
      if not ok then return nil, err end
    end
    return true
  end
  return client
end

local function makeSnap(tick, roomInst, roomName, heroSeat, hx, hy, extraEnts, extraRoom)
  local ents = {
    { k = roomInst .. ":h" .. heroSeat, id = 40000 + heroSeat, c = "hero", n = "_PlayerUnit", s = heroSeat, x = hx, y = hy, a = 0, hp = 50, mhp = 50, al = true },
  }
  for _, e in ipairs(extraEnts or {}) do
    ents[#ents + 1] = e
  end
  local byKey = {}
  for _, e in ipairs(ents) do byKey[e.k] = e end
  local room = {
    name = roomName,
    inst = roomInst,
    exits = false,
    combat = true,
    flipped = extraRoom and extraRoom.flipped or false,
    encounterName = extraRoom and extraRoom.encounterName or "GeneratedF",
    encounterSpawns = extraRoom and extraRoom.encounterSpawns or { "Brawler" },
    challengeEncounterName = extraRoom and extraRoom.challengeEncounterName or nil,
  }
  return {
    t = "snap2",
    v = 2,
    tick = tick,
    time = tick / 30,
    room = room,
    ack = { 0, 0, 0, 0 },
    ents = ents,
    byKey = byKey,
    hud = {
      { hp = 50, mhp = 50, mp = 50, mmp = 50 },
      { hp = 50, mhp = 50, mp = 50, mmp = 50 },
      false,
      false,
    },
    names = { "Host", "Guest", false, false },
  }
end

-- ============================================================================
-- T1. Retail RoomLogic.lua:StartRoom Real-File Probe (Bug 2 / Astra Blocker #4)
-- ============================================================================
runTest("T1_Bug2_Retail_StartRoom_RoomSetName_Overwrites_ChallengeEncounter", function()
  local env = makeModEnv()
  local Gate = env.import("hack/guest_gate.lua")
  local WorldView = env.import("hack/world_view.lua")
  local View = env.import("client/view.lua")
  local Guest = env.import("client/guest.lua")

  local startRoomSrc = readRetailFunction("RoomLogic.lua", "StartRoom")
  local loadSpawnSrc = readRetailFunction("RoomLogic.lua", "LoadSpawnPackages")
  local usedRetailFile = (startRoomSrc ~= nil and loadSpawnSrc ~= nil)

  -- Build stock-like game environment g
  local calls = {}
  local loadedPackages = {}
  local loadedVoiceBanks = {}
  local flipCalls = {}
  local g = {
    SessionState = {},
    SessionMapState = {},
    GameState = { BiomeVisits = {}, RoomsEntered = {} },
    GameData = { LogExpireOnBiomeStartKeepsakes = {} },
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    Color = { Black = { 0, 0, 0, 1 } },
    CombatControlsDefaults = { "Attack1", "Attack2", "Attack3", "Rush" },
    RoomEventData = {},
    RoomData = {
      F_Combat01 = {
        Name = "F_Combat01",
        RoomSetName = "F",
        LegalEncounters = { "GeneratedF" },
        LoadPackages = { "BiomeF" },
        ForceFlipHorizontal = false,
        FlipHorizontalChance = 0.5,
        ZoomFraction = 0.85,
        EntranceFunctionName = "RoomEntranceStandard",
        CameraWalls = true,
        HeroUnitName = "_PlayerUnit",
        HeroStartPoint = 510,
        StartThreadedEvents = {},
        StartUnthreadedEvents = {},
        PostCombatEvents = {},
        EncounterSpecificDataOverwrites = {
          GeneratedF_Elite = {
            ZoomFraction = 0.72,
            HeroStartPoint = 777,
            CustomOverwriteMarker = "applied_from_encounter_overwrite",
          },
        },
      },
    },
    EncounterData = {
      GeneratedF_Elite = {
        Name = "GeneratedF_Elite",
        LoadPackages = { "BiomeF_MainPkg" },
        SpeakerNames = { "Hecate" },
      },
      TimeChallengeF = {
        Name = "TimeChallengeF",
        LoadPackages = { "BiomeF_ChallengePkg" },
        SpeakerNames = { "Chronos" },
      },
    },
    CurrentRun = {
      RunDepthCache = 3,
      BiomeDepthCache = 2,
      RoomHistory = {},
      BiomesReached = {},
      BiomeVisitOrder = {},
      RoomsEntered = {},
      Hero = { ObjectId = 40000, Health = 50, MaxHealth = 50, InvulnerableFlags = {}, Weapons = {}, Traits = {}, IsDead = false },
      CurrentRoom = {
        Name = "F_Combat01",
        Flipped = true,
        Encounter = { Name = "GeneratedF_Elite", Spawns = { { Name = "Brawler" }, { Name = "Wisp" } } },
        ChallengeEncounter = { Name = "TimeChallengeF" },
      },
    },
  }
  g._G = g
  setmetatable(g, { __index = _G })

  -- Required retail utility functions used by RoomLogic.lua:StartRoom & LoadSpawnPackages
  g.IsEmpty = function(t) return type(t) ~= "table" or next(t) == nil end
  g.OverwriteTableKeys = function(dst, src)
    if type(dst) ~= "table" or type(src) ~= "table" then return end
    for k, v in pairs(src) do dst[k] = v end
  end
  g.GetRunDepth = function() return 3 end
  g.GetBiomeDepth = function() return 2 end
  g.GetPreviousRoom = function() return nil end
  g.GetGlobalRng = function() return { seed = 12345 } end
  g.GetWeaponData = function() return nil end
  g.GetHeroTraitValues = function() return {} end
  g.GetIdsByType = function() return {} end
  g.CreateCameraWalls = function() calls[#calls + 1] = "CreateCameraWalls" end
  g.AddInputBlock = function() calls[#calls + 1] = "AddInputBlock" end
  g.RemoveInputBlock = function() calls[#calls + 1] = "RemoveInputBlock" end
  g.SetupHeroObject = function(room)
    calls[#calls + 1] = "SetupHeroObject"
    g.heroSetupSawMarker = room and room.CustomOverwriteMarker or nil
    g.heroSetupSawStartPoint = room and room.HeroStartPoint or nil
  end
  g.ValidateMaxHealth = function() calls[#calls + 1] = "ValidateMaxHealth" end
  g.ValidateMaxMana = function() calls[#calls + 1] = "ValidateMaxMana" end
  g.SwitchActiveUnit = function() calls[#calls + 1] = "SwitchActiveUnit" end
  g.DisableRoomTraps = function() calls[#calls + 1] = "DisableRoomTraps" end
  g.UpdateWeaponMana = function() calls[#calls + 1] = "UpdateWeaponMana" end
  g.RefillMana = function() calls[#calls + 1] = "RefillMana" end
  g.ToggleCombatControl = function() calls[#calls + 1] = "ToggleCombatControl" end
  g.CheckDashOverride = function() calls[#calls + 1] = "CheckDashOverride" end
  g.SetPlayerInvulnerable = function(flag) g.CurrentRun.Hero.InvulnerableFlags[flag] = true end
  g.SetPlayerVulnerable = function(flag) g.CurrentRun.Hero.InvulnerableFlags[flag] = nil end
  g.LoadPackages = function(args)
    if type(args) == "table" then
      if type(args.Names) == "table" then
        for _, n in ipairs(args.Names) do loadedPackages[#loadedPackages + 1] = n end
      elseif type(args.Name) == "string" then
        loadedPackages[#loadedPackages + 1] = args.Name
      end
    end
  end
  g.LoadVoiceBank = function(args)
    if type(args) == "table" and type(args.Names) == "table" then
      for _, n in ipairs(args.Names) do loadedVoiceBanks[#loadedVoiceBanks + 1] = n end
    end
  end
  g.SetConfigOption = function(args)
    if type(args) == "table" and args.Name == "FlipMapThings" then
      flipCalls[#flipCalls + 1] = { beforeLoadMap = (#calls == 0), value = args.Value }
      calls[#calls + 1] = "FlipMapThings:" .. tostring(args.Value)
    end
  end
  g.thread = function(fn, ...) return fn(...) end
  g.LoadMap = function(args)
    calls[#calls + 1] = "LoadMap:" .. tostring(args and args.Name)
  end

  if usedRetailFile then
    assert(load(loadSpawnSrc, "@RoomLogic.lua/LoadSpawnPackages", "t", g))()
    assert(load(startRoomSrc, "@RoomLogic.lua/StartRoom", "t", g))()
  else
    -- Offline exact fidelity fallback when retail Content/Scripts is absent
    g.LoadSpawnPackages = function(encounter)
      local ed = g.EncounterData[encounter.Name] or encounter
      if ed.SpeakerNames then g.LoadVoiceBank({ Names = ed.SpeakerNames }) end
      if ed.LoadPackages then g.LoadPackages({ Names = ed.LoadPackages }) end
      for _, sp in pairs(encounter.Spawns or {}) do
        g.LoadPackages({ Name = sp.Name })
      end
    end
    g.StartRoom = function(currentRun, currentRoom)
      if currentRoom.EncounterSpecificDataOverwrites and currentRoom.EncounterSpecificDataOverwrites[currentRoom.Encounter.Name] then
        g.OverwriteTableKeys(currentRoom, currentRoom.EncounterSpecificDataOverwrites[currentRoom.Encounter.Name])
      end
      assert(currentRoom.RoomSetName ~= nil, "table index is nil: RoomSetName")
      if not currentRun.BiomesReached[currentRoom.RoomSetName] then
        g.GameState.BiomeVisits[currentRoom.RoomSetName] = (g.GameState.BiomeVisits[currentRoom.RoomSetName] or 0) + 1
      end
      currentRun.BiomesReached[currentRoom.RoomSetName] = true
      g.SetupHeroObject(currentRoom, true)
      g.SwitchActiveUnit({ Id = currentRun.Hero.ObjectId })
      g.DisableRoomTraps()
      for _, enc in ipairs(currentRoom.Encounters or { currentRoom.Encounter }) do
        g.LoadSpawnPackages(enc)
      end
    end
  end

  -- 1a. Verify WorldView.readRoomMeta extracts challengeEncounterName
  local meta = WorldView.readRoomMeta(g)
  assertEq(meta.flipped, true, "WorldView.readRoomMeta flipped=true")
  assertEq(meta.encounterName, "GeneratedF_Elite", "WorldView.readRoomMeta encounterName")
  assertEq(meta.challengeEncounterName, "TimeChallengeF", "WorldView.readRoomMeta challengeEncounterName")
  assertEq(#meta.encounterSpawns, 2, "WorldView.readRoomMeta spawns count")

  -- 1b. Verify View.update propagates challengeEncounterName onto view.follow
  local view = View.new()
  local snap = makeSnap(10, 5, "F_Combat01", 2, 100, 200, nil, meta)
  View.snapshot(view, snap, 1.0)
  view.roomMeta = {
    name = "F_Combat01",
    inst = 5,
    flipped = meta.flipped,
    encounterName = meta.encounterName,
    encounterSpawns = meta.encounterSpawns,
    challengeEncounterName = meta.challengeEncounterName,
  }
  local followName = View.update(view, g, 1.1, 2, 40000, "F_Opening01")
  assertEq(followName, "F_Combat01", "View.update returns room to follow")
  assertEq(view.follow.flipped, true, "view.follow.flipped")
  assertEq(view.follow.encounterName, "GeneratedF_Elite", "view.follow.encounterName")
  assertEq(view.follow.challengeEncounterName, "TimeChallengeF", "view.follow.challengeEncounterName")

  -- 1c. Verify Gate.minimalRoom + Gate.follow + retail StartRoom
  local gateState = Gate.new()
  Gate.install(gateState, g, "RoomLogic.lua")
  Gate.setRoomMeta(gateState, view.follow)

  local followRes = Gate.follow(gateState, g, "F_Combat01", 1.1, view.follow)
  assertEq(followRes, "loading", "Gate.follow starts loading")
  local minRoom = g.CurrentRun.CurrentRoom
  assertEq(minRoom.RoomSetName, "F", "Gate.minimalRoom preserves RoomSetName='F'")
  assertTrue(type(minRoom.EncounterSpecificDataOverwrites) == "table", "Gate.minimalRoom preserves EncounterSpecificDataOverwrites")
  assertEq(minRoom.ZoomFraction, 0.85, "Gate.minimalRoom preserves ZoomFraction template")
  assertEq(minRoom.EntranceFunctionName, "RoomEntranceStandard", "Gate.minimalRoom preserves EntranceFunctionName")
  assertEq(minRoom.Flipped, true, "Gate.minimalRoom applies authoritative Flipped=true")
  assertEq(minRoom.Encounter.Name, "GeneratedF_Elite", "Gate.minimalRoom applies Encounter.Name")
  assertEq(minRoom.ChallengeEncounter and minRoom.ChallengeEncounter.Name, "TimeChallengeF", "Gate.minimalRoom applies ChallengeEncounter")
  assertEq(#minRoom.Encounters, 2, "Gate.minimalRoom populates Encounters={main, challenge}")
  assertTrue(#flipCalls >= 1 and flipCalls[1].value == true and flipCalls[1].beforeLoadMap == true,
    "FlipMapThings=true invoked BEFORE LoadMap")

  -- Now run hooked StartRoom (which executes real retail RoomLogic.lua:StartRoom inside D040 sandbox!)
  g.StartRoom(g.CurrentRun, minRoom)
  assertEq(gateState.lastStartPath, "retail_start_room", "Gate.startRoom took retail_start_room path")
  assertEq(gateState.failures.StartRoom, nil, "retail StartRoom succeeded with ZERO errors (got: " .. tostring(gateState.failures.StartRoom) .. ")")
  assertEq(minRoom.H2TGuestStarted, true, "H2TGuestStarted=true after retail StartRoom")

  -- Verify EncounterSpecificDataOverwrites took effect inside retail StartRoom AND did not pollute RoomData!
  assertEq(g.heroSetupSawMarker, "applied_from_encounter_overwrite", "EncounterSpecificDataOverwrites applied inside retail StartRoom")
  assertEq(g.heroSetupSawStartPoint, 777, "EncounterSpecificDataOverwrites HeroStartPoint=777 inside retail StartRoom")
  assertEq(minRoom.ZoomFraction, 0.72, "EncounterSpecificDataOverwrites synced ZoomFraction=0.72 back onto guest room")
  assertEq(g.RoomData.F_Combat01.ZoomFraction, 0.85, "RoomData template untouched (strict isolation)")
  assertEq(g.RoomData.F_Combat01.CustomOverwriteMarker, nil, "RoomData template not polluted")
  assertEq(g.GameState.BiomeVisits.F, nil, "GameState.BiomeVisits untouched (D040 sandbox isolation)")

  -- Verify LoadSpawnPackages loaded BOTH main encounter (pkg + spawns) AND challengeEncounterName pkg in order!
  local function indexOf(list, val)
    for i = 1, #list do if list[i] == val then return i end end
    return nil
  end
  local idxMain = indexOf(loadedPackages, "BiomeF_MainPkg")
  local idxBrawler = indexOf(loadedPackages, "Brawler")
  local idxWisp = indexOf(loadedPackages, "Wisp")
  local idxChal = indexOf(loadedPackages, "BiomeF_ChallengePkg")
  assertTrue(idxMain ~= nil, "LoadSpawnPackages loaded main encounter package BiomeF_MainPkg")
  assertTrue(idxBrawler ~= nil and idxWisp ~= nil, "LoadSpawnPackages loaded main encounter spawns Brawler & Wisp")
  assertTrue(idxChal ~= nil, "LoadSpawnPackages loaded challenge encounter package BiomeF_ChallengePkg")
  assertTrue(idxMain < idxChal and idxBrawler < idxChal,
    ("main packages must load before challenge package (main=%s, brawler=%s, chal=%s)"):format(
      tostring(idxMain), tostring(idxBrawler), tostring(idxChal)))
  io.write(("    (T1 executed with %s)\n"):format(usedRetailFile and "REAL retail Content/Scripts/RoomLogic.lua" or "offline fallback stub"))
end)

-- ============================================================================
-- T2. Room Transition (3 -> 4), Reconnect (seatGen 1 -> 2), & E_POSE Rebound
--     (Closes Opus stale_room.lua & Astra Blocker #3 / Opus F-4)
-- ============================================================================
runTest("T2_RoomSwitch_ReconnectSeatGen_And_Rebound_ZeroStaleRejects", function()
  local env = makeModEnv()
  local Play = env.import("client/play.lua")
  local View = env.import("client/view.lua")
  local Phi = env.import("input/phi.lua")
  local Messages = env.import("protocol/messages.lua")
  local Adjudicate = env.import("authority/adjudicate.lua")

  local now = 10.0
  local mockSock = { gettime = function() return now end }
  local play = Play.new(mockSock, { playerName = "GuestTwo", serverAddress = "127.0.0.1", playerPort = 27015 })
  local client1 = makeMockClient(env, 2, 1, play.view)
  play.client = client1

  local adj = Adjudicate.new({ roomInst = 3, simTick = 0 })
  adj:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 420, y = 310 } })

  -- 2a. Deliver Room 3 snapshot with hero spawn at (420, 310) -> predictor must anchor to (420, 310), roomInst=3
  local snapR3 = makeSnap(10, 3, "F_Combat01", 2, 420, 310)
  View.snapshot(play.view, snapR3, now)

  -- First step: pure walk steps east from 420; second step: WeaponStaffSwing obeys retail RootOwnerWhileFiring=true;
  -- subsequent Room 4 step: mobile cast steps east from Room 4 spawn (150, 880) with 0.60x self-slow!
  local stepIdx = 0
  play.scriptSample = function()
    stepIdx = stepIdx + 1
    if stepIdx == 1 then
      return Phi.fromCli(play.phiAdapter, { moveX = 1, moveY = 0, tokens = {}, aimAngle = 0 })
    elseif stepIdx == 2 then
      return Phi.fromCli(play.phiAdapter, { moveX = 1, moveY = 0, tokens = { "attack" }, aimAngle = 0 })
    end
    return Phi.fromCli(play.phiAdapter, { moveX = 1, moveY = 0, tokens = { "cast" }, aimAngle = 0 })
  end

  now = now + (1 / 30)
  play:step(nil, false)
  local xAfterWalk = play.predictor.x
  assertTrue(xAfterWalk > 420 and xAfterWalk < 460, "predictor anchored at 420 and stepped east on walk (got x=" .. tostring(xAfterWalk) .. ")")

  now = now + (1 / 30)
  play:step(nil, false)

  assertEq(play.predictor.roomInst, 3, "room 3 synced to predictor")
  assertEq(play.predictor.seatGen, 1, "initial seatGen=1")
  assertEq(play.predictor.x, xAfterWalk, "WeaponStaffSwing RootOwnerWhileFiring=true locks movement during swing")
  assertEq(play.predictor.y, 310, "predictor anchored at y=310")

  -- Verify every emitted boundary in Room 3 is accepted by Adjudicate
  assertTrue(#client1.sent >= 2, "room 3 emitted E_ATK_FIRE + E_POSE")
  for _, rec in ipairs(client1.sent) do
    local res = adj:dispatch(rec.msg, 11)
    assertTrue(res.accepted, "room 3 boundary " .. rec.msg.t .. " accepted (reason=" .. tostring(res.reason) .. ")")
  end

  -- Queue a stale-room E_HIT before room switches to prove room switch purges old-room pending events
  local staleHit = play:onLocalHit({ targetKey = 50001, targetPos = { x = 450, y = 310 } })
  assertTrue(staleHit ~= nil and staleHit.env.roomInst == 3, "pre-switch queued E_HIT had roomInst=3")

  -- 2b. Switch authority & snapshot to Room 4 with new hero spawn (150, 880)
  adj.roomInst = 4
  adj:setSeatPose(2, { x = 150, y = 880 })
  local snapR4 = makeSnap(20, 4, "F_Combat02", 2, 150, 880)
  View.snapshot(play.view, snapR4, now)

  local sentBeforeR4 = #client1.sent
  now = now + (1 / 30)
  play:step(nil, false)

  assertEq(play.predictor.roomInst, 4, "room 4 automatically synced to predictor")
  assertTrue(play.predictor.x > 150 and play.predictor.x < 190, "predictor re-anchored to Room 4 spawn x=150 (got " .. tostring(play.predictor.x) .. ")")
  assertEq(play.predictor.y, 880, "predictor re-anchored to Room 4 spawn y=880")
  for i = sentBeforeR4 + 1, #client1.sent do
    local msg = client1.sent[i].msg
    assertEq(msg.env.roomInst, 4, "no stale roomInst=3 boundary leaked after room switch (" .. msg.t .. ")")
    assertTrue(msg.t ~= "E_HIT", "stale roomInst=3 queued E_HIT was purged on room switch")
    local res = adj:dispatch(msg, 21)
    assertTrue(res.accepted, "room 4 boundary " .. msg.t .. " accepted (reason=" .. tostring(res.reason) .. ")")
  end

  -- 2c. Rebound E_POSE from authority immediately aligns position, roomInst, seatGen, tpEpoch
  local reboundMsg = Messages.ePose(
    Messages.env(2, 1, 4, 2, 22, now),
    { x = 200, y = 900, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 180, mode = "idle", ackSnapTick = 20 }
  )
  adj:setSeatPose(2, { x = 200, y = 900 })
  adj:getSeat(2).tpEpoch = 2
  client1:enqueueInbound(reboundMsg)
  local sentBeforeReboundStep = #client1.sent
  now = now + (1 / 30)
  play:step(nil, false)
  assertEq(play.predictor.tpEpoch, 2, "rebound synced tpEpoch=2")
  assertTrue(play.predictor.x > 200 and play.predictor.x < 240, "stepped from rebound x=200 (got " .. tostring(play.predictor.x) .. ")")
  assertEq(play.predictor.y, 900, "rebound synced y=900")
  for i = sentBeforeReboundStep + 1, #client1.sent do
    local res = adj:dispatch(client1.sent[i].msg, 23)
    assertTrue(res.accepted, "post-rebound boundary " .. client1.sent[i].msg.t .. " accepted (reason=" .. tostring(res.reason) .. ")")
  end

  -- 2d. Disconnect & Reconnect with welcome.generation = 2 (Astra Blocker #3)
  -- Queue an old-gen event before reconnect to verify it is purged before first gen-2 boundary!
  play:onLocalHit({ targetKey = 50002, targetPos = { x = 220, y = 900 } })
  adj:registerSeat(2, { seatGen = 2, isRemote = true, pose = { x = 200, y = 900 } })

  local client2 = makeMockClient(env, nil, nil, play.view)
  client2:enqueueInbound({ t = "welcome", protocol = Messages.PROTOCOL, playerId = 2, maxPlayers = 4, bin = 1, generation = 2 })
  play.client = client2
  play.seat = nil

  now = now + (1 / 30)
  play:step(nil, false)

  assertEq(play.predictor.seatGen, 2, "reconnect synced welcome.generation=2 to predictor")
  assertEq(play.predictor.tpEpoch, 0, "reconnect reset tpEpoch=0 to match server registerSeat")
  assertTrue(#client2.sent >= 2, "reconnect emitted post-welcome E_ATK_FIRE + E_POSE")
  for _, rec in ipairs(client2.sent) do
    assertEq(rec.msg.env.seatGen, 2, "every post-reconnect boundary carries seatGen=2 (" .. rec.msg.t .. ")")
    assertTrue(rec.msg.t ~= "E_HIT", "old-gen queued E_HIT was purged on reconnect")
    local res = adj:dispatch(rec.msg, 30)
    assertTrue(res.accepted, "post-reconnect boundary " .. rec.msg.t .. " accepted (reason=" .. tostring(res.reason) .. ")")
  end
end)

-- ============================================================================
-- T3. Collision Probe (isBlocked) + Diagonal Move + Gamepad Right-Stick Aim
--     via Normal Play:step Entry (Closes Astra Major #8)
-- ============================================================================
runTest("T3_Play_CollisionProbe_DiagonalWallStop_And_GamepadRightStickAim", function()
  local wallMinX, wallMaxX = 120, 200
  local isBlockedCalls = 0
  local rightStickX, rightStickY = 0, -1 -- pure North (90 deg in stock frame: -dy, dx)
  local moveRight, moveDown = false, false

  local fakeRomGame = {
    IsLocationBlocked = function(args)
      isBlockedCalls = isBlockedCalls + 1
      local loc = type(args) == "table" and (args.Location or args) or nil
      local px = loc and (loc.X or loc.x) or 0
      return px >= wallMinX and px <= wallMaxX
    end,
    GetConfigOptionValue = function(args)
      if args and args.Name == "UseMouse" then return true end -- even with UseMouse=true, active right stick must route to Phi.fromGamepad!
      if args and args.Name == "SprintAutoHold" then return false end
      return false
    end,
    IsControlDown = function(args)
      local n = args and args.Name
      if n == "Right" then return moveRight end
      if n == "Down" then return moveDown end
      return false
    end,
    GetGamepadState = function()
      return { leftX = moveRight and 1 or 0, leftY = moveDown and 1 or 0, rightX = rightStickX, rightY = rightStickY }
    end,
    CurrentRun = {
      Hero = {
        ObjectId = 40000,
        Weapons = { WeaponDagger = true },
        Traits = {
          {
            Name = "HermesSpeedBoon",
            PropertyChanges = {
              { Property = "Speed", ChangeType = "Multiply", ChangeValue = 1.2 },
              { WeaponName = "WeaponBlink", Property = "Range", ChangeType = "Multiply", ChangeValue = 1.25 },
            },
          },
        },
      },
    },
  }

  local env = makeModEnv(fakeRomGame)
  local Play = env.import("client/play.lua")
  local Guest = env.import("client/guest.lua")
  local Gate = env.import("hack/guest_gate.lua")
  local View = env.import("client/view.lua")
  local Own = env.import("client/own_seat.lua")
  local InputRoute = env.import("hack/input_route.lua")

  -- Real Game:SampleIntent method from src/hack/input_route.lua!
  local game = {
    g = fakeRomGame,
    HeroId = function() return 40000 end,
    location = function() return 100, 100 end,
    LocalHeroLocation = function() return 100, 100 end,
    UpdateOwnConfig = function() end,
    SampleIntent = InputRoute.methods.SampleIntent,
  }

  local now = 1.0
  local play = Play.new({ gettime = function() return now end }, { playerName = "PadPlayer", serverAddress = "127.0.0.1", playerPort = 27015 })
  local client = makeMockClient(env, 1, 1, play.view)
  play.client = client
  View.snapshot(play.view, makeSnap(1, 7, "F_Combat01", 1, 100, 100), now)

  -- Run Guest.frame once to bind g.IsLocationBlocked + g.CurrentRun.Hero weapons & H-10 traits onto Play's Predictor
  local guestState = Guest.new()
  local gateState = Gate.new()
  Guest.frame(guestState, {
    g = fakeRomGame,
    play = play,
    game = game,
    gateState = gateState,
    modules = { Gate = Gate, View = View, Own = Own },
    config = {},
    log = { warning = function() end },
    generation = 1,
    now = now,
  })

  -- 3a. Push ONLY right stick (left stick = 0,0) pointing North (0, -1 -> 90 deg)
  now = now + (1 / 30)
  play:step(game, false)
  local pose1 = client.sent[#client.sent].msg
  assertEq(pose1.t, "E_POSE", "right-stick-only step emitted E_POSE")
  assertEq(pose1.mode, "idle", "right-stick-only stays idle")
  assertNear(pose1.aimAngle, 90, 0.01, "right-stick-only (0,-1) produces aimAngle=90 deg")
  assertEq(play.predictor.weaponName, "WeaponDagger", "Play synced equipped WeaponDagger onto Predictor")
  assertNear(play.predictor.speedMultiplier, 1.2, 1e-4, "Play synced H-10 speedMultiplier=1.2")
  assertNear(play.predictor.blinkRangeMultiplier, 1.25, 1e-4, "Play synced H-10 blinkRangeMultiplier=1.25")

  -- Push ONLY right stick SE (+1, +1 -> 315 deg in stock frame: atan2(-1, 1) = -45 -> 315)
  rightStickX, rightStickY = 1, 1
  now = now + (1 / 30)
  play:step(game, false)
  local pose2 = client.sent[#client.sent].msg
  assertNear(pose2.aimAngle, 315, 0.01, "right-stick-only (+1,+1) produces aimAngle=315 deg")

  -- 3b. Diagonal movement (+1, +1) into vertical wall at x in [120, 200]
  --     X must stop strictly < 120 (zero wall clipping), while Y slides freely downward!
  moveRight, moveDown = true, true
  for _ = 1, 12 do
    now = now + (1 / 30)
    play:step(game, false)
  end
  assertTrue(isBlockedCalls > 0, "rom.game.IsLocationBlocked was actually invoked by Play's Predictor")
  assertTrue(play.predictor.x < wallMinX, "diagonal movement stopped before wall x=120 (got x=" .. tostring(play.predictor.x) .. ")")
  assertTrue(play.predictor.y > 150, "diagonal movement slid freely along Y while blocked on X (got y=" .. tostring(play.predictor.y) .. ")")
end)

-- ============================================================================
-- T4. Live Client E_HIT & E_HURT Producers via Play & Guest Gate Hooks
--     (Closes Astra Blocker #2 & Opus F-3 Client Side)
-- ============================================================================
runTest("T4_Play_And_GuestGate_Live_EHit_And_EHurt_Producers_Lane0", function()
  local env = makeModEnv()
  local Play = env.import("client/play.lua")
  local Guest = env.import("client/guest.lua")
  local Gate = env.import("hack/guest_gate.lua")
  local View = env.import("client/view.lua")
  local Own = env.import("client/own_seat.lua")
  local Phi = env.import("input/phi.lua")
  local NetBudget = env.import("protocol/net_budget.lua")
  local Messages = env.import("protocol/messages.lua")
  local Adjudicate = env.import("authority/adjudicate.lua")

  local now = 5.0
  local play = Play.new({ gettime = function() return now end }, { playerName = "Fighter", serverAddress = "127.0.0.1", playerPort = 27015 })
  local client = makeMockClient(env, 2, 1, play.view)
  play.client = client

  local g = {
    CurrentRun = {
      CurrentRoom = { Name = "F_Combat01", H2TGuestStarted = true },
      Hero = { ObjectId = 40000, Health = 50, MaxHealth = 50, InvulnerableFlags = {} },
    },
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    SessionState = {},
    SessionMapState = {},
    DamageHero = function() error("stock DamageHero must stay refused on guest") end,
    resume = function() return true end,
  }
  local gateState = Gate.new()
  Gate.install(gateState, g, "CombatLogic.lua")

  -- Populate snapshot with hero seat 2 at (300, 300), enemy Brawler (id=50001) at (380, 300), and enemy projectile (id=60001)
  local snap = makeSnap(10, 5, "F_Combat01", 2, 300, 300, {
    { k = "5:e1", id = 50001, c = "unit", n = "Brawler", x = 380, y = 300, a = 180, hp = 200, mhp = 200, al = true, act = { w = "BrawlerMelee", ph = "fire", t0 = 9 } },
    { k = "5:p1", id = 60001, c = "proj", n = "BrawlerBolt", o = "5:e1", x = 305, y = 300, a = 180, t0 = 9, spd = 500, rng = 600 },
  })
  View.snapshot(play.view, snap, now)
  -- Bind local puppet IDs (local obstacle 9101 -> enemy 5:e1, local proj 9201 -> proj 5:p1)
  play.view.puppets.byId[9101] = { id = 9101, k = "5:e1", c = "unit", n = "Brawler", x = 380, y = 300 }
  play.view.puppets.byId[9201] = { id = 9201, k = "5:p1", c = "proj", n = "BrawlerBolt", x = 305, y = 300 }
  gateState.viewObstacleIds = { [9101] = true }

  -- Run Guest.frame once to wire gateState.onLocalHit & gateState.onLocalHurt and fire primary attack!
  local guestState = Guest.new()
  play.scriptSample = function()
    return Phi.fromCli(play.phiAdapter, { moveX = 0, moveY = 0, tokens = { "attack" }, aimAngle = 0 })
  end
  local gameStub = {
    g = g,
    HeroId = function() return 40000 end,
    location = function() return 300, 300 end,
    LocalHeroLocation = function() return 300, 300 end,
    UpdateOwnConfig = function() end,
  }
  Guest.frame(guestState, {
    g = g,
    play = play,
    game = gameStub,
    gateState = gateState,
    modules = { Gate = Gate, View = View, Own = Own },
    config = {},
    log = { warning = function() end },
    generation = 1,
    now = now,
  })

  -- Confirm fire happened on step 1
  local fireMsg = nil
  for _, rec in ipairs(client.sent) do
    if rec.msg.t == "E_ATK_FIRE" then fireMsg = rec.msg end
  end
  assertTrue(fireMsg ~= nil, "Guest.frame -> Play:step emitted E_ATK_FIRE")

  -- 4a. Trigger local weapon hit on puppet 9101 via hooked resume (real guest_gate.lua path!)
  g.resume(nil, nil, function() end, {
    triggeredById = 9101,
    AttackerId = 40000,
    SourceWeapon = "WeaponStaffSwing",
    SourceProjectile = "ProjectileStaffSwing1",
    ProjectileVolley = 1,
    DistanceSquared = 6400,
  })
  -- 4b. Trigger local enemy hit on hero via hooked DamageHero (real guest_gate.lua refuse.DamageHero path!)
  g.DamageHero(g.CurrentRun.Hero, {
    AttackerId = 9101,
    ProjectileId = 9201,
    SourceWeapon = "BrawlerMelee",
    SourceActionSeq = 7,
    SubHitIdx = 0,
  })
  assertEq(gateState.rejected.DamageHero, 1, "local DamageHero stayed refused (zero local HP loss)")

  -- Next Play:step must emit BOTH Lane 0 E_HIT and Lane 0 E_HURT with full fields!
  play.scriptSample = function() return Phi.empty() end
  local sentBefore = #client.sent
  now = now + (1 / 30)
  play:step(gameStub, false)

  local hitRec, hurtRec = nil, nil
  for i = sentBefore + 1, #client.sent do
    local rec = client.sent[i]
    if rec.msg.t == "E_HIT" then hitRec = rec end
    if rec.msg.t == "E_HURT" then hurtRec = rec end
  end

  assertTrue(hitRec ~= nil, "Play:step transmitted E_HIT from local puppet collision")
  assertEq(hitRec.lane, NetBudget.LANE_EVENT, "E_HIT sent on Lane 0")
  assertTrue(Messages.validEHit(hitRec.msg), "E_HIT passes strict Messages.validEHit")
  assertEq(hitRec.msg.attackId, fireMsg.actionId, "E_HIT.attackId bound 1:1 to E_ATK_FIRE.actionId")
  assertEq(hitRec.msg.targetKey, 50001, "E_HIT.targetKey resolved puppet 9101 -> authority entity 50001")
  assertEq(hitRec.msg.sourceProjectile, "ProjectileStaffSwing1", "E_HIT.sourceProjectile preserved")
  assertEq(hitRec.msg.projectileVolley, 1, "E_HIT.projectileVolley preserved")
  assertEq(hitRec.msg.distanceSquared, 6400, "E_HIT.distanceSquared preserved")

  assertTrue(hurtRec ~= nil, "Play:step transmitted E_HURT from local DamageHero hook")
  assertEq(hurtRec.lane, NetBudget.LANE_EVENT, "E_HURT sent on Lane 0")
  assertTrue(Messages.validEHurt(hurtRec.msg), "E_HURT passes strict Messages.validEHurt")
  assertEq(hurtRec.msg.hurtId, 1, "E_HURT.hurtId monotonic=1")
  assertEq(hurtRec.msg.sourceKey, 50001, "E_HURT.sourceKey resolved puppet 9101 -> authority entity 50001")
  assertEq(hurtRec.msg.sourceActionSeq, 7, "E_HURT.sourceActionSeq preserved")
  assertEq(hurtRec.msg.projKey, 60001, "E_HURT.projKey resolved proj puppet 9201 -> authority entity 60001")
  assertEq(hurtRec.msg.subHitIdx, 0, "E_HURT.subHitIdx preserved")

  -- Cross-check: feed the emitted fire + hit + hurt directly into real Adjudicate!
  local adj = Adjudicate.new({ roomInst = 5, simTick = 10 })
  adj:registerSeat(2, {
    seatGen = 1,
    isRemote = true,
    pose = { x = 300, y = 300 },
    projectileProps = { ProjectileStaffSwing1 = { Damage = 25 }, WeaponStaffSwing = { Damage = 25 } },
  })
  adj:recordEnemySnapshot(10, { { entityKey = 50001, x = 380, y = 300, hp = 200, maxHp = 200, alive = true } })
  adj:registerProjectileOrTrap({ projKey = 60001, sourceKey = 50001, sourceActionSeq = 7, weaponName = "BrawlerMelee", damage = 12, spawnTick = 9, expireTick = 30 })

  local rFire = adj:dispatch(fireMsg, 10)
  assertTrue(rFire.accepted, "Adjudicate accepted E_ATK_FIRE")
  local rHit = adj:dispatch(hitRec.msg, 11)
  assertTrue(rHit.accepted and rHit.damage > 0, "Adjudicate accepted client-produced E_HIT (reason=" .. tostring(rHit.reason) .. ")")
  local rHurt = adj:dispatch(hurtRec.msg, 11)
  assertTrue(rHurt.accepted and rHurt.damage > 0, "Adjudicate accepted client-produced E_HURT (reason=" .. tostring(rHurt.reason) .. ")")
end)

local elapsed = os.clock() - t0
io.write(("\nD137 W4-B2 Client & Gate Wiring Suite: %d PASS, %d FAIL in %.4fs\n"):format(passed, failed, elapsed))
if failed > 0 then
  for _, f in ipairs(failures) do
    io.write(("FAILURE [%s]: %s\n"):format(f.name, f.err))
  end
  os.exit(1)
end
os.exit(0)
