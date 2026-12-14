-- Pure-player AgentBridge offline tests (D135 / D107 / D040).
-- Verifies path guard, player-observe.json export (including D107 enemy field strip),
-- own-input.txt single & multi-segment parsing, cid dedup, release neutral frame,
-- guestui-cmd / exit-vote / talk file RPCs + replies, player-thought.txt parsing,
-- and zero bridge/file touches on human clients (agentBridgeDir = nil).

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]agent_bridge%.lua$") or "."
local defaultTmpBase = os.getenv("AGENT_SERVER_TMP") or os.getenv("TEMP") or os.getenv("TMP") or "."
local tmpDir = arg and arg[1] or string.format("%s/h2t_agent_bridge_test_%d_%d", defaultTmpBase, os.time(), math.floor(os.clock() * 100000))

local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
  rom = {
    log = { info = function() end, warning = function() end },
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

local Config = env.import("config.lua")
local AgentBridge = env.import("client/agent_bridge.lua")
local Play = env.import("client/play.lua")
local Guest = env.import("client/guest.lua")
local View = env.import("client/view.lua")
local Own = env.import("client/own_seat.lua")
local GuestUi = env.import("client/guest_ui.lua")
local Phi = env.import("input/phi.lua")

local passed, failed = 0, 0
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function writeText(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function readText(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function mkdir(dir)
  if package.config:sub(1, 1) == "\\" then
    os.execute('mkdir "' .. dir:gsub("/", "\\") .. '" >nul 2>nul')
  else
    os.execute('mkdir -p "' .. dir .. '" >/dev/null 2>&1')
  end
end

mkdir(tmpDir)

local function makeConnectedPlay(cfg, nowRef)
  local sentInputs, calls = {}, {}
  local play = Play.new({ gettime = function() return nowRef[1] end }, cfg)
  play.connection = "joined"
  play.seat = 2
  play.client = {
    playerId = 2,
    seq = 0,
    maxPlayers = 4,
    streamMark = function() return 0 end,
    poll = function() return {}, nil end,
    sendBoundaries = function(c, list)
      c.seq = c.seq + #(list or {})
      sentInputs[#sentInputs + 1] = list or {}
      return #(list or {})
    end,
    keepStream = function() return false end,
    sendPartyVoice = function() return true end,
    close = function() end,
    chooseBoon = function(_, choice, op)
      calls[#calls + 1] = { "chooseBoon", choice, op }
      return true
    end,
    cutscene = function(_, idOrOp, op)
      calls[#calls + 1] = { "cutscene", idOrOp, op }
      return true
    end,
    closeRunClear = function(_)
      calls[#calls + 1] = { "closeRunClear" }
      return true
    end,
    exitVote = function(_, op, door)
      calls[#calls + 1] = { "exitVote", op, door }
      return true
    end,
    talk = function(_, op, k)
      calls[#calls + 1] = { "talk", op, k }
      return true
    end,
  }
  return play, sentInputs, calls
end

test("1. Config schema validates with agentBridgeDir and Saved Games / Profile paths are refused", function()
  local report = Config.validate()
  eq(report.ok, true, "Config.validate ok")
  eq(Config.agentBridgeDir, nil, "default agentBridgeDir is nil")
  local reloadSet = {}
  for _, k in ipairs(Config.KEYS.reload) do reloadSet[k] = true end
  assert(reloadSet.agentBridgeDir == true, "agentBridgeDir in CONFIG_KEYS.reload")

  local ok1, why1 = AgentBridge.pathAllowed("C:\\Users\\Alice\\Saved Games\\Hades II\\Bridge")
  eq(ok1, false, "Saved Games refused")
  assert(why1:find("Saved Games", 1, true), why1)

  local ok2, why2 = AgentBridge.pathAllowed("D:/Games/Hades II/Profile/Save1")
  eq(ok2, false, "Hades II Profile refused")
  assert(why2:find("Profile", 1, true), why2)

  local br, err = AgentBridge.new({ dir = "C:\\Users\\Alice\\Saved Games\\Hades II" })
  eq(br, nil, "AgentBridge.new refuses Saved Games")
  assert(err:find("Saved Games", 1, true), err)
end)

test("2. Human client (agentBridgeDir = nil) never creates bridge or touches files", function()
  local humanDir = tmpDir .. "/human_noop"
  mkdir(humanDir)
  local nowRef = { 10.0 }
  local cfg = { playerName = "Human", agentBridgeDir = nil, welcomeSeconds = 20, diagnostics = false }
  local play = makeConnectedPlay(cfg, nowRef)
  eq(play.agentBridge, nil, "human client must not instantiate agentBridge")
  local state = Guest.new()
  local game = {
    SampleIntent = function() return Phi.empty() end,
    UpdateOwnConfig = function() end,
    LocalWeaponFires = function() return nil end,
    HeroId = function() return 40000 end,
    ApplyOwnHud = function() return nil, 0 end,
  }
  Guest.frame(state, {
    g = { CurrentRun = { CurrentRoom = { Name = "F_Combat01" } } },
    play = play,
    game = game,
    modules = { View = View, Own = Own, GuestUi = GuestUi },
    config = cfg,
    log = { warning = function() end },
    puppetReport = function() end,
    gui = { is_open = function() return false end },
    generation = 1,
    now = nowRef[1],
  })
  eq(readText(humanDir .. "/player-observe.json"), nil, "human client must never write player-observe.json")
end)

test("3. player-observe.json export completeness, D107 enemy strip, hostile projectiles, and Crossroads local mode", function()
  local dir = tmpDir .. "/observe"
  mkdir(dir)
  local nowRef = { 100.0 }
  local cfg = { playerName = "AI", aiCompanion = true, agentBridgeDir = dir, welcomeSeconds = 20, diagnostics = false }
  local play = makeConnectedPlay(cfg, nowRef)
  assert(play.agentBridge ~= nil, "agentBridge initialized")

  -- Write a UTF-8 JSON player-thought.txt first
  writeText(dir .. "/player-thought.txt", '{"id":7,"text":"注意躲避弹幕!","stance":"dodge_first","ttl":15,"personaTag":"starlight"}\n')

  play.view.ownConfig = { s = 2, v = 1, cfg = { w = "WeaponStaffSwing", tr = { { n = "ZeusWeaponBoon", r = "Rare", l = 2 } } } }
  play.view.ownWallet = { resources = { MetaCurrency = 42, GiftPoints = 3 } }
  play.view.ownBoon = { op = "1/2/1", loot = "ZeusUpgrade", opts = { { n = "ZeusWeaponBoon", r = "Rare", l = 2 } } }
  local snap = {
    tick = 88,
    time = 12.5,
    names = { "Host", "AI" },
    hud = {
      { hp = 90, mhp = 100 },
      { hp = 65, mhp = 100, mp = 40, mmp = 50, ls = 2, blk = { "cutscene" }, bmv = false },
    },
    room = {
      name = "F_Combat01",
      inst = 5,
      combat = true,
      exits = false,
      boss = { { id = 901, name = "Hecate", hp = 400, mhp = 800, arm = 100, marm = 200 } },
      exit = { id = 1, door = 557401, initiator = 1, votes = { "confirm", "pending" } },
    },
    ents = {
      { k = "h1", c = "hero", s = 1, id = 40001, x = 150, y = 200, a = 0, hp = 90, mhp = 100, al = true },
      { k = "h2", c = "hero", s = 2, id = 40002, x = 220, y = 240, a = 45, hp = 65, mhp = 100, al = true },
      -- Include D107 forbidden fields on raw entity to verify bridge strips/never leaks them
      {
        k = "e1", c = "unit", id = 901, n = "Hecate", x = 500, y = 240, hp = 400, mhp = 800, al = true,
        act = { w = "Cast", ph = "fire" }, skills = { "Fireball" }, attacks = { "A1" },
        aiState = "Attacking", ai_state = "Attacking", cooldowns = { 1 }, abilities = { "X" },
        behavior = "Boss", nextAttack = "Laser", weapon = "Torch", moveSet = { "Dash" },
      },
      { k = "p_own", c = "proj", n = "StaffBolt", o = "h2", x = 260, y = 240, a = 0, spd = 900, rng = 500 },
      { k = "p_foe", c = "proj", n = "HecateOrb", o = "e1", x = 350, y = 240, a = 180, spd = 400, rng = 800 },
    },
  }
  play.view.snaps = { snap }

  play.agentBridge:step(play, play.client, snap, nowRef[1])
  local rawJson = readText(dir .. "/player-observe.json")
  assert(rawJson ~= nil and #rawJson > 0, "player-observe.json written")
  local obs, decErr = AgentBridge.jsonDecode(rawJson)
  assert(type(obs) == "table", "player-observe.json valid JSON: " .. tostring(decErr))

  eq(obs.schema, 1)
  eq(obs.seat, 2)
  eq(obs.tick, 88)
  eq(obs.room.name, "F_Combat01")
  eq(obs.room.encounterActive, true)
  eq(obs.hero.seat, 2)
  eq(obs.hero.hp, 65)
  eq(obs.hero.weapon, "WeaponStaffSwing")
  eq(obs.inputControl.locked, true)
  eq(obs.inputControl.operable, false)
  eq(#obs.allies, 1)
  eq(obs.allies[1].seat, 1)
  eq(#obs.enemies, 1)
  eq(obs.enemies[1].type, "Hecate")
  eq(obs.enemies[1].armor, 100)
  for _, bad in ipairs({ "act", "skills", "attacks", "aiState", "ai_state", "cooldowns", "abilities", "behavior", "nextAttack", "weapon", "moveSet" }) do
    eq(obs.enemies[1][bad], nil, "D107 forbidden enemy key must be absent: " .. bad)
  end
  eq(#obs.projectiles, 1, "only hostile projectiles exported")
  eq(obs.projectiles[1].hostile, true)
  eq(obs.projectiles[1].type, "HecateOrb")
  assert(obs.modals.boon ~= nil and obs.modals.boon.options[1].name == "ZeusWeaponBoon")
  assert(obs.modals.exitVote ~= nil)
  assert(obs.thought ~= nil and obs.thought.text == "注意躲避弹幕!" and obs.thought.stance == "dodge_first")

  -- Thought expires after TTL
  nowRef[1] = nowRef[1] + 20.0
  play.agentBridge:step(play, play.client, snap, nowRef[1])
  local obsExpired = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(obsExpired.thought, nil, "expired thought cleared")

  -- Crossroads local mode (hub.mode == "local") via Guest.frame
  play.view.hub = {
    mode = "local",
    map = "Hub_Main",
    peers = { { s = 1, name = "Host", map = "Hub_Main", x = 800, y = 600, a = 0 } },
    installs = 1, leaves = 0, chunks = 0, bytes = 0, versions = 0, commits = 0, nacks = 0, errors = 0, staged = {}, stagedV = 0, checks = 0, reinstalls = 0,
  }
  local hubSnap = { tick = 89, room = { name = "Hub_Main", mode = "local", inst = 1, exits = false, combat = false }, ents = {} }
  play.view.snaps = { hubSnap }
  local hubGame = {
    SampleIntent = function() error("SampleIntent forbidden for AI") end,
    LocalHeroLocation = function() return 700, 600 end,
    LocalHeroFacing = function() return 90 end,
  }
  play.game = hubGame
  Guest.frame(Guest.new(), {
    g = {
      CurrentHubRoom = { Name = "Hub_Main" },
      GetLocation = function() return { X = 700, Y = 600 } end,
      GetAngle = function() return 90 end,
    },
    play = play,
    game = hubGame,
    modules = { View = View, Own = Own, GuestUi = GuestUi },
    config = cfg,
    log = { warning = function() end },
    puppetReport = function() end,
    gui = { is_open = function() return true end },
    generation = 1,
    now = nowRef[1] + 1.0,
  })
  local obsHub = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(obsHub.room.hubLocal, true)
  eq(obsHub.room.name, "Hub_Main")
  eq(obsHub.hero.x, 700)
  eq(obsHub.hero.facing, 90)
  eq(#obsHub.allies, 1)
  eq(obsHub.allies[1].seat, 1)
  eq(obsHub.allies[1].hubMap, "Hub_Main")
  eq(obsHub.allies[1].sameMap, true)

  -- Cross-map peer visibility: AI in Hub_Main while human moves to Hub_PreRun -> still exported with hubMap="Hub_PreRun", sameMap=false
  play.view.hub.peers = { { s = 1, name = "Host", map = "Hub_PreRun", x = 350, y = 450, a = 180 } }
  play.agentBridge:step(play, play.client, hubSnap, nowRef[1] + 2.0, {
    CurrentHubRoom = { Name = "Hub_Main" },
    GetLocation = function() return { X = 700, Y = 600 } end,
    GetAngle = function() return 90 end,
  })
  local obsCross = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(obsCross.room.name, "Hub_Main")
  eq(#obsCross.allies, 1, "cross-map ally in Hub_PreRun must be exposed in allies[]")
  eq(obsCross.allies[1].seat, 1)
  eq(obsCross.allies[1].hubMap, "Hub_PreRun")
  eq(obsCross.allies[1].sameMap, false)

  -- Both AI and human now in Hub_PreRun -> sameMap == true
  play.view.hub.map = "Hub_PreRun"
  play.agentBridge:step(play, play.client, { tick = 90, room = { name = "Hub_PreRun", mode = "local", inst = 1, exits = false, combat = false }, ents = {} },
    nowRef[1] + 3.0, {
      CurrentHubRoom = { Name = "Hub_PreRun" },
      GetLocation = function() return { X = 320, Y = 420 } end,
      GetAngle = function() return 0 end,
    })
  local obsPreRun = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(obsPreRun.room.name, "Hub_PreRun")
  eq(#obsPreRun.allies, 1)
  eq(obsPreRun.allies[1].hubMap, "Hub_PreRun")
  eq(obsPreRun.allies[1].sameMap, true)
end)

test("4. own-input.txt multi-segment script, clamping, aimDeg, cid dedup, neutral release, and AI modal fallback", function()
  local dir = tmpDir .. "/input"
  mkdir(dir)
  local nowRef = { 50.0 }
  local cfg = { playerName = "AI", aiCompanion = true, agentBridgeDir = dir, welcomeSeconds = 20 }
  local play, sentInputs, calls = makeConnectedPlay(cfg, nowRef)
  local combatSnap = {
    tick = 10,
    room = {
      name = "F_Combat01",
      exit = { door = 77, initiator = 1, votes = { "confirm", "pending" } },
    },
    ents = {
      { k = "h2", c = "hero", s = 2, x = 200, y = 100, hp = 100, mhp = 100, al = true },
      { k = "e1", c = "unit", x = 500, y = 100, hp = 80, mhp = 80, al = true },
    },
  }
  play.view.snaps = { combatSnap }
  local game = {
    SampleIntent = function() error("SampleIntent forbidden") end,
    LocalHeroLocation = function() return 200, 100 end,
    LocalHeroFacing = function() return 0 end,
  }

  local function lastPose(batch)
    for i = #batch, 1, -1 do if batch[i].t == "E_POSE" then return batch[i] end end
  end
  local function hasType(batch, t)
    for _, m in ipairs(batch or {}) do if m.t == t then return true end end
    return false
  end

  -- Cold start (no own-input.txt): stands still (Phi.empty()) and never hijacks modals or dashes
  play:step(game, true)
  eq(#sentInputs, 1)
  local p1 = lastPose(sentInputs[1])
  assert(p1 and p1.vx == 0 and p1.vy == 0, "idle AgentBridge emits stationary pose")
  eq(#calls, 0, "idle AgentBridge never auto-clicks modals on its own")

  -- Write multi-segment semantic own-input.txt with aimDeg (dash -> mobile cast with 0.60x self-slow)
  writeText(dir .. "/own-input.txt", "101\n1.0 -1.0 dash 0.20 90\n0.0 0.5 cast 0.15 180\n")
  nowRef[1] = 51.0
  play:step(game, false)
  eq(#sentInputs, 2)
  local p2 = lastPose(sentInputs[2])
  assert(p2 and p2.mode == "blink", "segment 1 enters blink mode for dash")
  assert(hasType(sentInputs[2], "E_ATK_FIRE"), "segment 1 emits E_ATK_FIRE for WeaponBlink")
  eq(p2.aimAngle, 90, "aimDeg=90")

  -- While external is active, aiCompanion:stepModals must be suppressed (no duplicate modal calls)
  combatSnap.room.exit = { door = 88, initiator = 1, votes = { "confirm", "pending" } }

  -- Advance into segment 2 (at 51.28 > 51.0 + 0.267s blink duration)
  nowRef[1] = 51.28
  play:step(game, false)
  eq(#sentInputs, 3)
  local p3 = lastPose(sentInputs[3])
  assert(p3 and p3.vy > 0 and p3.vy < 270, "segment 2 active (+Y mobile cast with retail 0.60x WeaponCastSelfSlow)")
  assert(hasType(sentInputs[3], "E_ATK_FIRE"), "segment 2 emits E_ATK_FIRE for cast")
  eq(p3.aimAngle, 180, "aimDeg=180")

  -- Stale cid (<= 101) ignored while segment plays out, then neutral release frame after 51.35
  writeText(dir .. "/own-input.txt", "101\n-1 0 special 1.0\n")
  nowRef[1] = 51.40
  play:step(game, false)
  eq(#sentInputs, 4)
  local p4 = lastPose(sentInputs[4])
  assert(p4 and p4.vx == 0 and p4.vy == 0, "neutral release E_POSE emitted when script finishes")

  -- After script ends (both 52.0s and 61.0s), stays strictly idle until external Agent sends next command
  nowRef[1] = 52.0
  play:step(game, false)
  eq(#calls, 0, "no background bot hijacking after segment finishes")

  nowRef[1] = 61.0
  play:step(game, false)
  eq(#calls, 0, "no background bot hijacking after idle timeout")
end)

test("5. Modal file RPCs (guestui-cmd, exit-vote, talk) execute client methods and write replies", function()
  local dir = tmpDir .. "/rpc"
  mkdir(dir)
  local nowRef = { 10.0 }
  local cfg = { playerName = "AI", aiCompanion = true, agentBridgeDir = dir, welcomeSeconds = 20 }
  local play, _, calls = makeConnectedPlay(cfg, nowRef)
  play.view.ownBoon = { op = "1/2/1", opts = { { n = "ApolloWeaponBoon" }, { n = "ApolloSpecialBoon" } } }

  -- guestui-cmd: click boon 2
  writeText(dir .. "/guestui-cmd.txt", "201 click boon 2\n")
  play.agentBridge:step(play, play.client, nil, nowRef[1])
  local r1 = readText(dir .. "/guestui-reply.txt")
  assert(r1 and r1:match("^201 ok "), "guestui click boon reply: " .. tostring(r1))
  eq(calls[#calls][1], "chooseBoon")
  eq(calls[#calls][2], "ApolloSpecialBoon")

  -- guestui-cmd: cutscene skip
  writeText(dir .. "/guestui-cmd.txt", "202 cutscene skip\n")
  play.agentBridge:step(play, play.client, nil, nowRef[1] + 0.05)
  local r2 = readText(dir .. "/guestui-reply.txt")
  assert(r2 and r2:match("^202 ok "), "guestui cutscene skip reply: " .. tostring(r2))
  eq(calls[#calls][1], "cutscene")
  eq(calls[#calls][2], "skip")

  -- guestui-cmd: runclear close
  writeText(dir .. "/guestui-cmd.txt", "203 runclear close\n")
  play.agentBridge:step(play, play.client, nil, nowRef[1] + 0.10)
  local r3 = readText(dir .. "/guestui-reply.txt")
  assert(r3 and r3:match("^203 ok "), "guestui runclear close reply: " .. tostring(r3))
  eq(calls[#calls][1], "closeRunClear")

  -- exit-vote: confirm 557401
  writeText(dir .. "/exit-vote.txt", "301 confirm 557401\n")
  play.agentBridge:step(play, play.client, nil, nowRef[1] + 0.15)
  local r4 = readText(dir .. "/exit-vote-reply.txt")
  assert(r4 and r4:match("^301 ok "), "exit-vote confirm reply: " .. tostring(r4))
  eq(calls[#calls][1], "exitVote")
  eq(calls[#calls][2], "confirm")
  eq(calls[#calls][3], 557401)

  -- talk: vote 2
  writeText(dir .. "/talk.txt", "401 vote 2\n")
  play.agentBridge:step(play, play.client, nil, nowRef[1] + 0.20)
  local r5 = readText(dir .. "/talk-reply.txt")
  assert(r5 and r5:match("^401 ok "), "talk vote reply: " .. tostring(r5))
  eq(calls[#calls][1], "talk")
  eq(calls[#calls][2], "vote")
  eq(calls[#calls][3], 2)

  -- Duplicate cid 401 does not re-execute
  local before = #calls
  play.agentBridge:step(play, play.client, nil, nowRef[1] + 0.25)
  eq(#calls, before, "duplicate cid ignored")
end)

test("6. Unified 5-table interactables scan, StatusAnimation alerts, sorting & truncation, and dungeon interactables", function()
  local dir = tmpDir .. "/interactables"
  mkdir(dir)
  local nowRef = { 10.0 }
  local cfg = {
    playerName = "AI",
    aiCompanion = true,
    agentBridgeDir = dir,
    welcomeSeconds = 20,
    agentViewportHalfW = 1200,
    agentViewportHalfH = 700,
    agentMaxInteractables = 8,
  }
  local play = makeConnectedPlay(cfg, nowRef)
  play.view.hub = { mode = "local", map = "Hub_Main", peers = {} }
  local hubSnap = { tick = 1, room = { name = "Hub_Main", mode = "local", inst = 1, exits = false, combat = false }, ents = {} }

  local namesMap = {
    WeaponAxe = "月石巨斧",
    UseWeaponKit = "装备",
    NPC_Hecate_01 = "赫卡忒",
    NPCTalk = "交谈",
    ShrineUpgrade = "誓约祭坛",
    UseShrineView = "立誓",
    HubPreRunDoor = "训练场之门",
    ExitToPreRun = "前往训练场",
    Loot_Pom = "力量石榴",
  }
  local locations = {
    [101] = { X = 120, Y = 100 }, -- WeaponKit (also in ActiveObstacles -> deduped as weapon)
    [102] = { X = 300, Y = 100 }, -- NPC in ActiveEnemies with WantsToTalk + NextInteractLines + CanReceiveGift
    [103] = { X = 500, Y = 100 }, -- Hostile enemy (ignored!)
    [104] = { X = 220, Y = 100 }, -- Facility obstacle (Shrine) with NewItems StatusAnimation & InteractOffset
    [105] = { X = 400, Y = 100 }, -- Decorative obstacle (no OnUsedFunctionName/OnUseEvents/UseText -> ignored!)
    [106] = { X = 600, Y = 100 }, -- Locked door (BlockedByNarrative = true, IsUseable = false -> kept with interactable=false)
    [107] = { X = 160, Y = 100 }, -- LootObjects reward
    [108] = { X = 150, Y = 100 }, -- Disabled facility (IsUseable = false -> skipped!)
  }
  local useableMap = {
    [101] = true,
    [102] = true,
    [104] = true,
    [106] = false,
    [107] = true,
    [108] = false,
  }
  local g = {
    CurrentHubRoom = { Name = "Hub_Main" },
    GetDisplayName = function(args) return namesMap[args.Text] or args.Text end,
    GetLocation = function(args) return locations[args.Id] end,
    IdExists = function(args) return locations[args.Id] ~= nil end,
    IsUseable = function(args) return useableMap[args.Id] ~= false end,
    MapState = {
      WeaponKits = {
        [101] = { ObjectId = 101, Name = "WeaponAxe", UseText = "UseWeaponKit", OnUsedFunctionName = "UseWeaponKit", InteractDistance = 180 },
      },
      OfferedExitDoors = {
        [106] = { ObjectId = 106, Name = "HubPreRunDoor", UseText = "ExitToPreRun", OnUsedFunctionName = "DeathAreaSwitchRoom",
          OnUsedFunctionArgs = { Name = "Hub_PreRun" }, BlockedByNarrative = true, InteractOffsetX = 10, InteractOffsetY = -20 },
      },
      ActiveObstacles = {
        [101] = { ObjectId = 101, Name = "WeaponAxe", UseText = "UseWeaponKit", OnUsedFunctionName = "UseWeaponKit" }, -- duplicate of WeaponKits
        [104] = { ObjectId = 104, Name = "ShrineUpgrade", UseText = "UseShrineView", OnUsedFunctionName = "UseShrineScreen",
          StatusAnimation = "StatusIconNewItems", InteractOffsetX = -15, InteractOffsetY = 25, InteractDistance = 240 },
        [105] = { ObjectId = 105, Name = "StonePillar01" }, -- non-interactive
        [108] = { ObjectId = 108, Name = "DisabledCauldron", OnUsedFunctionName = "UseCauldron" }, -- IsUseable = false
      },
    },
    LootObjects = {
      [107] = { ObjectId = 107, Name = "Loot_Pom" },
    },
    ActiveEnemies = {
      [102] = { ObjectId = 102, Name = "NPC_Hecate_01", UseText = "NPCTalk", OnUsedFunctionName = "UseNPC",
        StatusAnimation = "StatusIconWantsToTalk", NextInteractLines = { { Text = "Hi" } }, CanReceiveGift = true },
      [103] = { ObjectId = 103, Name = "Wretch", Health = 50, MaxHealth = 50 },
    },
  }
  play.own.localX, play.own.localY = 100, 100
  play.agentBridge:step(play, play.client, hubSnap, nowRef[1], g)
  local obs = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))

  eq(obs.viewport.halfW, 1200)
  eq(obs.viewport.halfH, 700)
  eq(#obs.interactables, 5, "exactly 5 deduplicated interactables across 5 tables")
  -- Sorted by distance from hero (100, 100): 101 (20), 107 (60), 104 (120), 102 (200), 106 (500)
  eq(obs.interactables[1].id, 101)
  eq(obs.interactables[1].kind, "weapon")
  eq(obs.interactables[1].displayName, "月石巨斧")
  eq(obs.interactables[1].useText, "装备")
  eq(obs.interactables[2].id, 107)
  eq(obs.interactables[2].kind, "reward")
  eq(obs.interactables[3].id, 104)
  eq(obs.interactables[3].kind, "facility")
  eq(obs.interactables[3].statusIcon, "StatusIconNewItems")
  eq(obs.interactables[3].hasAlert, true)
  eq(obs.interactables[3].useX, 205)
  eq(obs.interactables[3].useY, 125)
  eq(obs.interactables[3].interactDistance, 240)
  eq(obs.interactables[4].id, 102)
  eq(obs.interactables[4].kind, "npc")
  eq(obs.interactables[4].canTalk, true)
  eq(obs.interactables[4].canGift, true)
  eq(obs.interactables[4].hasAlert, true)
  eq(obs.interactables[5].id, 106)
  eq(obs.interactables[5].kind, "door")
  eq(obs.interactables[5].interactable, false, "blocked door kept with interactable=false")
  eq(obs.interactables[5].targetMap, "Hub_PreRun")
  -- Backward-compatible arrays populated too
  eq(#obs.doors, 1)
  eq(#obs.npcs, 1)
  eq(#obs.rewards, 1)

  -- Dungeon view mode also aggregates doors/rewards/shopItems/npcs into interactables[] with displayName
  play.view.hub = { mode = "view" }
  local viewSnap = {
    tick = 2,
    room = { name = "F_Combat01", inst = 9, combat = false, exits = true },
    ents = {
      { k = "9:1", c = "hero", s = 2, id = 40002, x = 100, y = 100, hp = 100, mhp = 100, al = true },
      { k = "9:2", c = "unit", id = 501, n = "NPC_Hecate_01", x = 140, y = 100, a = 0 },
      { k = "9:3", c = "obj", id = 502, n = "HubPreRunDoor", sub = "door", st = "unlocked", x = 250, y = 100 },
    },
  }
  nowRef[1] = nowRef[1] + 1.0
  play.agentBridge:step(play, play.client, viewSnap, nowRef[1], g)
  local obsView = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(#obsView.interactables, 2)
  eq(obsView.interactables[1].kind, "npc")
  eq(obsView.interactables[1].displayName, "赫卡忒")
  eq(obsView.interactables[2].kind, "door")
  eq(obsView.interactables[2].displayName, "训练场之门")
end)

test("7. Ally full visible state (motion/moveDir, stats, action, weapon/traits, costume, nearInteractable) and modals.gather + gather_wait", function()
  local dir = tmpDir .. "/allies"
  mkdir(dir)
  local nowRef = { 200.0 }
  local cfg = {
    playerName = "AI",
    aiCompanion = true,
    agentBridgeDir = dir,
    welcomeSeconds = 20,
    agentNearInteractableDistPx = 300,
    agentAllyMoveSpeedEpsPx = 20,
    agentMaxAllyTraits = 2,
  }
  local play = makeConnectedPlay(cfg, nowRef)
  local g = {
    GetDisplayName = function(args)
      local map = {
        WeaponAxe = "月石巨斧",
        ApolloWeaponBoon = "新星打击",
        ZeusDashBoon = "雷霆冲刺",
        ShrineUpgrade = "誓约祭坛",
        UseShrineView = "立誓",
      }
      return map[args.Text] or args.Text
    end,
    GetLocation = function(args)
      if args.Id == 801 then return { X = 180, Y = 100 } end
    end,
    IdExists = function(args) return args.Id == 801 end,
    IsUseable = function() return true end,
    MapState = {
      ActiveObstacles = {
        [801] = { ObjectId = 801, Name = "ShrineUpgrade", UseText = "UseShrineView", OnUsedFunctionName = "UseShrineScreen", StatusAnimation = "StatusIconNewItems" },
      },
    },
  }

  -- Frame 1: Dungeon view mode with rich ally HUD/app/act + gather modal with wait[2] == "far"
  local snap1 = {
    tick = 10,
    names = { "Host", "AI" },
    app = { { costume = "arachne_b", color = { 255, 0, 0, 255 } }, { costume = "default", color = { 0, 255, 0, 255 } } },
    hud = {
      { hp = 80, mhp = 120, mp = 40, mmp = 60, ls = 3, wpn = "WeaponAxe", tr = { "ApolloWeaponBoon", "ZeusDashBoon", "PoseidonSpecialBoon" }, blk = { "talk" } },
      { hp = 100, mhp = 100, mp = 50, mmp = 50 },
    },
    room = {
      name = "F_Combat02", inst = 12, combat = true, exits = false,
      gat = { id = 55, by = 1, npc = "NPC_Hecate_01", name = "F_Combat02", wait = { "ok", "far" } },
    },
    ents = {
      { k = "12:1", c = "hero", s = 1, id = 40001, x = 100, y = 100, a = 0, hp = 80, mhp = 120, al = true, act = { w = "WeaponAxe", ph = "fire", t0 = 10 } },
      { k = "12:2", c = "hero", s = 2, id = 40002, x = 500, y = 500, a = 180, hp = 100, mhp = 100, al = true },
      { k = "12:3", c = "obj", id = 901, n = "ShrineUpgrade", sub = "shop", st = "available", x = 220, y = 100 },
    },
  }
  play.agentBridge:step(play, play.client, snap1, nowRef[1], g)
  local obs1 = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(#obs1.allies, 1)
  local a1 = obs1.allies[1]
  eq(a1.mana, 40)
  eq(a1.maxMana, 60)
  eq(a1.lastStands, 3)
  eq(a1.moveBlocked, true, "blk={'talk'} without bmv=true sets moveBlocked=true")
  eq(a1.action.weapon, "WeaponAxe")
  eq(a1.action.phase, "fire")
  eq(a1.weapon, "WeaponAxe")
  eq(a1.weaponDisplayName, "月石巨斧")
  eq(#a1.traits, 2, "traits truncated to agentMaxAllyTraits=2")
  eq(a1.traits[1].name, "ApolloWeaponBoon")
  eq(a1.traits[1].displayName, "新星打击")
  eq(a1.costume, "arachne_b")
  eq(a1.sameMap, true)
  eq(a1.moving, false)
  eq(a1.moveDir, "idle")
  assert(a1.nearInteractable ~= nil and a1.nearInteractable.id == 901 and a1.nearInteractable.dist == 120, "nearInteractable matched in dungeon")
  assert(obs1.modals.gather ~= nil and obs1.modals.gather.id == 55, "modals.gather exposed")
  local gatherEvs = 0
  for _, ev in ipairs(obs1.events) do
    if ev.kind == "gather_wait" then
      gatherEvs = gatherEvs + 1
      eq(ev.summary, "NPC_Hecate_01:by=1")
    end
  end
  eq(gatherEvs, 1, "gather_wait emitted once for new gat.id when wait[seat]=='far'")

  -- Frame 2: Ally moves northeast (dx=+100, dy=-100 over 0.5s -> vx=200, vy=-200 -> NE), same gat.id does not duplicate event
  nowRef[1] = nowRef[1] + 0.5
  snap1.tick = 11
  snap1.ents[1].x, snap1.ents[1].y = 200, 0
  snap1.hud[1].bmv = true -- now movement allowed despite blk
  play.agentBridge:step(play, play.client, snap1, nowRef[1], g)
  local obs2 = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  local a2 = obs2.allies[1]
  eq(a2.moving, true)
  eq(a2.moveDir, "NE")
  eq(a2.vx, 200)
  eq(a2.vy, -200)
  eq(a2.moveBlocked, false, "bmv=true means moveBlocked=false")
  local gatherEvs2 = 0
  for _, ev in ipairs(obs2.events) do
    if ev.kind == "gather_wait" then gatherEvs2 = gatherEvs2 + 1 end
  end
  eq(gatherEvs2, 1, "same gat.id does not re-emit gather_wait")

  -- Frame 3: Crossroads hubLocal mode with hub.peers busy + wpn + nearInteractable + speed eps
  play.view.hub = {
    mode = "local",
    map = "Hub_Main",
    peers = { { s = 1, name = "Host", map = "Hub_Main", x = 100, y = 100, a = 0, busy = "talk", wpn = "WeaponAxe" } },
  }
  g.CurrentHubRoom = { Name = "Hub_Main" }
  local hubSnap = {
    tick = 12,
    names = { "Host", "AI" },
    app = snap1.app,
    hud = snap1.hud,
    room = { name = "Hub_Main", mode = "local", inst = 1, exits = false, combat = false },
    ents = {},
  }
  nowRef[1] = nowRef[1] + 0.5
  play.agentBridge:step(play, play.client, hubSnap, nowRef[1], g)
  local obsHub = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(obsHub.allies[1].busy, "talk")
  eq(obsHub.allies[1].weapon, "WeaponAxe")
  eq(obsHub.allies[1].weaponDisplayName, "月石巨斧")
  eq(obsHub.allies[1].costume, "arachne_b")
  assert(obsHub.allies[1].nearInteractable ~= nil and obsHub.allies[1].nearInteractable.id == 801 and obsHub.allies[1].nearInteractable.hasAlert == true)
end)

test("8. Reconnect transient seat=nil never mixes own hero into allies[] (dungeon & hubLocal)", function()
  local dir = tmpDir .. "/reconnect_seat"
  mkdir(dir)
  local nowRef = { 300.0 }
  local cfg = { playerName = "AI", aiCompanion = true, agentBridgeDir = dir, welcomeSeconds = 20 }
  local play = makeConnectedPlay(cfg, nowRef)
  play.seat = 1
  play.client.playerId = 1
  local dungeonSnap = {
    tick = 20,
    names = { "AI", "Host" },
    room = { name = "F_Opening01", inst = 3, combat = false, exits = true },
    ents = {
      { k = "3:1", c = "hero", s = 1, id = 40001, x = 200, y = 200, a = 0, hp = 100, mhp = 100, al = true },
      { k = "3:2", c = "hero", s = 2, id = 40002, x = 600, y = 200, a = 180, hp = 100, mhp = 100, al = true },
    },
  }
  play.agentBridge:step(play, play.client, dungeonSnap, nowRef[1])
  local obs1 = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(#obs1.allies, 1)
  eq(obs1.allies[1].seat, 2)

  -- Simulate transient reconnect state (play.seat == nil, view.seat == nil)
  play.seat = nil
  play.view.seat = nil
  play.connection = "connecting"
  nowRef[1] = nowRef[1] + 0.5
  play.agentBridge:step(play, play.client, dungeonSnap, nowRef[1])
  local obs2 = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(#obs2.allies, 1, "own hero seat 1 must not leak into allies[] when seat=nil")
  eq(obs2.allies[1].seat, 2)
  eq(obs2.hero.seat, 1)

  -- Also verify hubLocal peer filtering when seat=nil
  play.view.hub = {
    mode = "local",
    map = "Hub_Main",
    peers = {
      { s = 1, name = "AI", map = "Hub_Main", x = 200, y = 200, a = 0 },
      { s = 2, name = "Host", map = "Hub_Main", x = 500, y = 200, a = 180 },
    },
  }
  local hubSnap = { tick = 21, room = { name = "Hub_Main", mode = "local", inst = 1 }, ents = {} }
  nowRef[1] = nowRef[1] + 0.5
  play.agentBridge:step(play, play.client, hubSnap, nowRef[1], { CurrentHubRoom = { Name = "Hub_Main" } })
  local obs3 = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(#obs3.allies, 1, "own peer seat 1 must not leak into hub allies[] when seat=nil")
  eq(obs3.allies[1].seat, 2)
end)

test("9. nearbyClearance 8-dir radar + whole-room navGridPath BFS bake, readiness guard & cache reuse", function()
  local dir = tmpDir .. "/navgrid"
  mkdir(dir)
  local nowRef = { 400.0 }
  local cfg = {
    playerName = "AI",
    aiCompanion = true,
    agentBridgeDir = dir,
    welcomeSeconds = 20,
    agentNavGridStepPx = 80,
    agentNavGridMaxCells = 512,
    agentNavGridMaxRadiusPx = 2400,
    agentRadarProbeDistPx = 160,
  }
  local play = makeConnectedPlay(cfg, nowRef)
  play.view.puppets = { ownHero = 40002 }

  local probePos = { x = 0, y = 0 }
  local nextProbeId = 9000
  local probes = {}
  local isBlkCalls = 0
  local currentMap = "F_Combat01" -- intentionally mismatched on frame 1!

  -- Walkable room: x in [80, 720], y in [80, 480] (8x5 = 40 walkable cells), surrounded by blocked walls
  local function pointBlocked(x, y)
    return x < 80 or x >= 720 or y < 80 or y >= 480
  end

  local g = {
    SessionMapState = { MapLoads = 7 },
    GetMapName = function() return currentMap end,
    IsInputAllowed = function() return true end,
    SpawnObstacle = function(args)
      assert(args.H2TView == true, "radar probe must set H2TView=true")
      nextProbeId = nextProbeId + 1
      probes[nextProbeId] = { x = args.LocationX or 0, y = args.LocationY or 0 }
      return nextProbeId
    end,
    IdExists = function(args) return probes[args.Id] ~= nil end,
    Destroy = function(args) probes[args.Id] = nil end,
    Teleport = function(args)
      local p = probes[args.Id]
      if p then p.x, p.y = args.OffsetX, args.OffsetY end
      probePos.x, probePos.y = args.OffsetX, args.OffsetY
    end,
    IsLocationBlocked = function(args)
      isBlkCalls = isBlkCalls + 1
      assert(args.CheckUnits == false, "static probe must pass CheckUnits=false")
      local p = probes[args.Id]
      return pointBlocked(p.x, p.y)
    end,
    HasLineOfSight = function(args)
      local p = probes[args.DestinationId]
      if args.StopsProjectiles then
        return p.x < 600 -- enemy at x=500 has clear projectile LOS
      end
      return not pointBlocked(p.x, p.y)
    end,
  }

  local snap = {
    tick = 30,
    room = { name = "F_Opening01", inst = 4, combat = false, exits = true },
    ents = {
      { k = "4:1", c = "hero", s = 2, id = 40002, x = 200, y = 120, a = 0, hp = 100, mhp = 100, al = true },
      { k = "4:2", c = "unit", id = 701, n = "Wretch", x = 500, y = 200, hp = 50, mhp = 50, al = true },
      { k = "4:3", c = "obj", id = 560571, n = "ExitDoor", sub = "door", st = "unlocked", x = 680, y = 280 },
    },
  }

  -- Frame 1: loadedMap ("F_Combat01") ~= curRoomName ("F_Opening01") -> readiness guard blocks navGrid bake
  play.agentBridge:step(play, play.client, snap, nowRef[1], g)
  local obsMismatch = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  assert(obsMismatch.nearbyClearance ~= nil, "nearbyClearance radar still populated")
  eq(obsMismatch.nearbyClearance.navGridPath, nil, "transition mismatch must not bake navGrid")
  eq(obsMismatch.room.navGridPath, nil)
  eq(obsMismatch.nearbyClearance.freeDistPx.N, 0, "north wall < 100px away")
  eq(obsMismatch.nearbyClearance.freeDistPx.E, 340, "east open >= 340px")
  eq(obsMismatch.nearbyClearance.targetProjectileLos, true)

  -- Frame 2: loadedMap matches -> full room BFS bake writes nav-grid-F_Opening01.json inside AgentBridge dir
  currentMap = "F_Opening01"
  nowRef[1] = nowRef[1] + 0.5
  play.agentBridge:step(play, play.client, snap, nowRef[1], g)
  local obsBaked = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  local expectedGridPath = play.agentBridge:filePath("nav-grid-F_Opening01.json")
  eq(obsBaked.nearbyClearance.navGridPath, expectedGridPath)
  eq(obsBaked.room.navGridPath, expectedGridPath)
  local gridDoc = assert(AgentBridge.jsonDecode(readText(expectedGridPath)))
  eq(gridDoc.schema, 10)
  eq(gridDoc.room, "F_Opening01")
  eq(gridDoc.cellSize, 80)
  assert(gridDoc.walkable >= 16, "walkable >= 16: " .. tostring(gridDoc.walkable))
  assert(gridDoc.blocked >= 8, "blocked >= 8: " .. tostring(gridDoc.blocked))

  -- Frame 3: memory cache reuse (only 8 radar checks + 1 projectile LOS check, NO BFS!)
  local callsBefore = isBlkCalls
  nowRef[1] = nowRef[1] + 0.5
  play.agentBridge:step(play, play.client, snap, nowRef[1], g)
  local callsDelta = isBlkCalls - callsBefore
  assert(callsDelta <= 24, "memory cache reuse must skip BFS, delta=" .. tostring(callsDelta))

  -- Frame 4: new AgentBridge instance reuses disk nav-grid-F_Opening01.json without re-baking BFS
  local play2 = makeConnectedPlay(cfg, nowRef)
  play2.view.puppets = { ownHero = 40002 }
  local callsBeforeDisk = isBlkCalls
  play2.agentBridge:step(play2, play2.client, snap, nowRef[1] + 0.5, g)
  local obsDisk = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(obsDisk.room.navGridPath, expectedGridPath)
  local diskDelta = isBlkCalls - callsBeforeDisk
  assert(diskDelta <= 24, "disk cache reuse must skip BFS, delta=" .. tostring(diskDelta))

  -- Frame 5: generic C++ hero-polygon IsLocationValid(Id=localHeroId, DestinationId=probeId, UnitCheckPolygon=true)
  -- detects arbitrary interior colliders (zero hand-listed object names) while keeping walkable alcoves open
  local dirTree = tmpDir .. "/navgrid_tree"
  mkdir(dirTree)
  local cfgTree = {
    playerName = "AI",
    agentBridgeDir = dirTree,
    welcomeSeconds = 20,
    agentNavGridStepPx = 40,
    agentNavGridMaxCells = 2048,
    agentNavGridMaxRadiusPx = 2400,
    agentRadarProbeDistPx = 160,
  }
  local playTree = makeConnectedPlay(cfgTree, nowRef)
  playTree.view.puppets = { ownHero = 40002 }
  local treeProbes = {}
  local treeNextId = 9500
  local locValidCalls = 0
  -- C-shaped alcove rim: back wall x in [380, 420], y in [200, 280], while alcove interior (340, 240) is walkable!
  local function heroBodyCollides(px, py)
    return px >= 375 and px <= 425 and py >= 195 and py <= 285
  end
  local gTree = {
    SessionMapState = { MapLoads = 11 },
    GetMapName = function() return "F_Opening01" end,
    IsInputAllowed = function() return true end,
    SpawnObstacle = function(args)
      treeNextId = treeNextId + 1
      treeProbes[treeNextId] = { x = args.LocationX or 0, y = args.LocationY or 0 }
      return treeNextId
    end,
    IdExists = function(args) return args.Id == 40002 or treeProbes[args.Id] ~= nil end,
    Destroy = function(args) treeProbes[args.Id] = nil end,
    Teleport = function(args)
      local p = treeProbes[args.Id]
      if p then p.x, p.y = args.OffsetX, args.OffsetY end
    end,
    IsLocationBlocked = function(args)
      local p = treeProbes[args.Id]
      return pointBlocked(p.x, p.y)
    end,
    IsLocationValid = function(args)
      locValidCalls = locValidCalls + 1
      eq(args.Id, 40002, "IsLocationValid must test localHeroId collision polygon")
      eq(args.UnitCheckPolygon, true)
      eq(args.CheckObstacles, true)
      local p = treeProbes[args.DestinationId]
      return (not pointBlocked(p.x, p.y)) and (not heroBodyCollides(p.x, p.y))
    end,
    HasLineOfSight = function(args)
      if args.StopsProjectiles then return true end
      local b = treeProbes[args.DestinationId]
      return not pointBlocked(b.x, b.y)
    end,
  }
  playTree.agentBridge:step(playTree, playTree.client, snap, nowRef[1] + 1.0, gTree)
  local treeGridDoc = assert(AgentBridge.jsonDecode(readText(playTree.agentBridge:filePath("nav-grid-F_Opening01.json"))))
  eq(treeGridDoc.cellSize, 40)
  assert(locValidCalls > 50, "IsLocationValid invoked across 40px room grid")
  local rowsT = {}
  for line in treeGridDoc.grid:gmatch("[^\n]+") do rowsT[#rowsT + 1] = line end
  local function cellAt(wx, wy)
    local gx = math.floor(wx / 40) - treeGridDoc.minGx + 1
    local gy = math.floor(wy / 40) - treeGridDoc.minGy + 1
    return rowsT[gy]:sub(gx, gx)
  end
  eq(cellAt(340, 240), ".", "walkable alcove interior must remain '.' (never forbidden)")
  eq(cellAt(395, 240), "#", "physical collider rim detected generically via IsLocationValid")
  local activeProbeCount = 0
  for _ in pairs(treeProbes) do activeProbeCount = activeProbeCount + 1 end
  eq(activeProbeCount, 1, "temporary second LOS probe must be destroyed after navGrid bake")
end)

test("10. dungeon navGrid ignores stale hub.map when GetMapName is absent & Skelly TrainingTarget is attackable", function()
  local dir = tmpDir .. "/dungeon_nav_skelly"
  mkdir(dir)
  local cfg = {
    playerName = "AI",
    aiCompanion = true,
    agentBridgeDir = dir,
    agentObservePeriodSec = 0.01,
    agentNavGridStepPx = 80,
    agentNavGridMaxCells = 512,
    agentNavGridMaxRadiusPx = 2400,
    agentRadarProbeDistPx = 160,
  }
  local nowRef = { 300.0 }
  local play = makeConnectedPlay(cfg, nowRef)
  play.view.puppets = { ownHero = 40002 }
  -- Stale hub.map left over from Hub_PreRun after departing into dungeon F_Combat03!
  play.view.hub = { mode = "view", map = "Hub_PreRun" }
  play.view.loadedRoomName = "F_Combat03"

  local function pointBlocked(px, py)
    return px < 100 or px > 700 or py < 100 or py > 500
  end
  local probes = {}
  local nextId = 80000
  local g = {
    SessionMapState = { MapLoads = 9 },
    SpawnObstacle = function(args)
      nextId = nextId + 1
      probes[nextId] = { x = args.LocationX or 0, y = args.LocationY or 0 }
      return nextId
    end,
    IdExists = function(args) return probes[args.Id] ~= nil end,
    Destroy = function(args) probes[args.Id] = nil end,
    Teleport = function(args)
      local p = probes[args.Id]
      if p then p.x = args.OffsetX or p.x; p.y = args.OffsetY or p.y end
    end,
    IsLocationBlocked = function(args)
      local p = probes[args.Id]
      if not p then return true end
      return pointBlocked(p.x, p.y)
    end,
    HasLineOfSight = function() return true end,
  }
  local snap = {
    tick = 50,
    room = { name = "F_Combat03", inst = 5, combat = false, exits = true },
    ents = {
      { k = "5:1", c = "hero", s = 2, id = 40002, x = 250, y = 250, a = 0, hp = 100, mhp = 100, al = true },
      { k = "5:2", c = "obj", id = 560571, n = "ErebusExitDoor", sub = "door", st = "unlocked", x = 620, y = 250 },
    },
  }
  play.agentBridge:step(play, play.client, snap, nowRef[1], g)
  local obs = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  local expected = play.agentBridge:filePath("nav-grid-F_Combat03.json")
  eq(obs.room.navGridPath, expected, "dungeon navGrid must bake via CurrentRun.CurrentRoom.Name despite stale hub.map")

  -- Hub_PreRun Skelly TrainingTarget is exported with attackable=true & trainingTarget=true
  local playHub = makeConnectedPlay(cfg, nowRef)
  playHub.view.hub = { mode = "local", map = "Hub_PreRun", peers = {} }
  local gHub = {
    CurrentHubRoom = { Name = "Hub_PreRun" },
    CurrentRun = { Hero = { ObjectId = 40002, Health = 50, MaxHealth = 50, Mana = 50, MaxMana = 50 } },
    MapState = { ActiveObstacles = {}, WeaponKits = {}, OfferedExitDoors = {} },
    LootObjects = {},
    ActiveEnemies = {
      [420928] = {
        ObjectId = 420928,
        Name = "NPC_Skelly_01",
        TrainingTarget = true,
        Health = 1320,
        MaxHealth = 1320,
        IsDead = false,
        UseText = "UseTalkToNPC",
      },
    },
    GetLocation = function(args)
      if args.Id == 40002 then return { X = 100, Y = 100 } end
      if args.Id == 420928 then return { X = 300, Y = 100 } end
    end,
    IdExists = function() return true end,
    IsUseable = function() return true end,
    GetDisplayName = function(args) return args.Text == "NPC_Skelly_01" and "瑟勒米乌斯" or args.Text end,
  }
  playHub.agentBridge:step(playHub, playHub.client, { tick = 60, room = { name = "Hub_PreRun", inst = 1, mode = "local" } }, nowRef[1] + 0.5, gHub)
  local hubObs = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  local foundSkelly = nil
  for _, it in ipairs(hubObs.interactables or {}) do
    if it.id == 420928 then foundSkelly = it; break end
  end
  assert(foundSkelly ~= nil, "Skelly exported in Hub_PreRun interactables")
  eq(foundSkelly.trainingTarget, true, "Skelly flagged trainingTarget=true")
  eq(foundSkelly.attackable, true, "Skelly flagged attackable=true")
  eq(foundSkelly.maxHp, 1320)

  -- ActiveScreen structured UI tree + screen click / screen close RPC
  local notified = {}
  gHub.ActiveScreens = {
    MetaUpgradeCardUpgradeLayout = {
      Name = "MetaUpgradeCardUpgradeLayout",
      Components = {
        Card1 = { Id = 589801, CardName = "MetaUpgrade_Titan", OnPressedFunctionName = "EquipMetaUpgradeCard", Unlocked = true, Equipped = false, Cost = 1 },
        CloseButton = { Id = 589899, Name = "Close", OnPressedFunctionName = "CloseMetaUpgradeCardScreen", ControlHotkeys = { "Cancel" } },
      },
    },
  }
  gHub.ActiveScreenOrder = { "MetaUpgradeCardUpgradeLayout" }
  gHub.NotifyResultsTable = {}
  gHub.notifyExistingWaiters = function(name)
    notified[#notified + 1] = { name = name, result = gHub.NotifyResultsTable[name] }
  end
  playHub.agentBridge:step(playHub, playHub.client, { tick = 61, room = { name = "Hub_PreRun", inst = 1, mode = "local" } }, nowRef[1] + 1.0, gHub)
  local scrObs = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(scrObs.modals.activeScreen.name, "MetaUpgradeCardUpgradeLayout")
  eq(#scrObs.modals.activeScreen.buttons, 2, "structured UI tree exports clickable buttons")
  writeText(dir .. "/guestui-cmd.txt", "901 screen click 589801\n")
  playHub.agentBridge:pollGuestUi(playHub, playHub.client, nowRef[1] + 1.1, gHub)
  eq(notified[1].name, "ScreenInputMetaUpgradeCardUpgradeLayout")
  eq(notified[1].result, 589801)
  writeText(dir .. "/guestui-cmd.txt", "902 screen close\n")
  playHub.agentBridge:pollGuestUi(playHub, playHub.client, nowRef[1] + 1.2, gHub)
  eq(notified[2].name, "ScreenInputMetaUpgradeCardUpgradeLayout")
  eq(notified[2].result, "Cancel")

  -- Pure-player HUD ActiveObjectives + hub peer attack action visibility
  gHub.GameState = { ActiveObjectiveSet = "HitSkelly" }
  gHub.ObjectiveSetData = {
    HitSkelly = { ObjectiveIndex = 1, Objectives = { { "HitSkelly", "KillSkelly" } } },
  }
  gHub.ScreenState = {
    ActiveObjectives = {
      HitSkelly = { Name = "HitSkelly", Description = "Objective_HitSkelly", Status = "Active", GoalValue = 20 },
      KillSkelly = { Name = "KillSkelly", Description = "Objective_KillSkelly", Status = "Complete" },
    },
  }
  gHub.GetDisplayName = function(args)
    if args.Text == "Objective_HitSkelly" then return "击中瑟勒米乌斯" end
    if args.Text == "Objective_KillSkelly" then return "击败瑟勒米乌斯" end
    return args.Text
  end
  playHub.view.hub.peers = {
    { s = 1, map = "Hub_PreRun", x = 220, y = 100, a = 0, name = "Host", wpn = "WeaponStaffSwing", act = "WeaponStaffSwing", aseq = 3 },
  }
  playHub.agentBridge:step(playHub, playHub.client, { tick = 62, room = { name = "Hub_PreRun", inst = 1, mode = "local" } }, nowRef[1] + 1.6, gHub)
  local objObs = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(#objObs.objectives, 2, "exports active HUD objectives in set order")
  eq(objObs.objectives[1].name, "HitSkelly")
  eq(objObs.objectives[1].text, "击中瑟勒米乌斯")
  eq(objObs.objectives[1].status, "Active")
  eq(objObs.objectives[1].goal, 20)
  eq(objObs.objectives[2].name, "KillSkelly")
  eq(objObs.objectives[2].status, "Complete")
  eq(objObs.allies[1].action.weapon, "WeaponStaffSwing")
  eq(objObs.allies[1].action.seq, 3)
end)

test("11. AgentBridge screen close Dialog wakes NarrativeLineNextInput / NarrativeLineChoiceInput and refuses when idle", function()
  local dir = tmpDir .. "/dialog_advance"
  mkdir(dir)
  local cfg = { playerName = "AI", aiCompanion = true, agentBridgeDir = dir }
  local nowRef = { 400.0 }
  local play = makeConnectedPlay(cfg, nowRef)
  local woken = {}
  local g = {
    ActiveScreens = { Dialog = { Name = "Dialog" } },
    PlayingTextLines = true,
    NotifyResultsTable = {},
    _eventListeners = { NarrativeLineNextInput = { { tag = "dlg" } } },
    notifyExistingWaiters = function(name) woken[#woken + 1] = name end,
  }
  local snap = { tick = 10, room = { name = "Hub_Main", inst = 1, mode = "local" }, ents = {} }

  -- 1) Normal NPC line -> wakes NarrativeLineNextInput (NOT ScreenInputDialog!)
  writeText(dir .. "/guestui-cmd.txt", "101 screen close Dialog\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1], g)
  local r1 = readText(dir .. "/guestui-reply.txt")
  assert(r1:find("101 ok", 1, true), "normal dialog line advanced: " .. tostring(r1))
  eq(woken[1], "NarrativeLineNextInput")

  -- 2) Choice line -> wakes NarrativeLineChoiceInput with ChoiceIds[1]
  g.ActiveScreens.Dialog.ChoiceIds = { 901, 902 }
  g._eventListeners = { NarrativeLineChoiceInput = { { tag = "dlg" } } }
  writeText(dir .. "/guestui-cmd.txt", "102 screen close Dialog\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.2, g)
  local r2 = readText(dir .. "/guestui-reply.txt")
  assert(r2:find("102 ok", 1, true), "choice dialog selected: " .. tostring(r2))
  eq(woken[2], "NarrativeLineChoiceInput")
  eq(g.NotifyResultsTable["NarrativeLineChoiceInput"], 901)

  -- 3) Nobody waiting (mid-voice / animation delay) -> returns err instead of fake ok!
  g.ActiveScreens.Dialog.ChoiceIds = nil
  g._eventListeners = {}
  writeText(dir .. "/guestui-cmd.txt", "103 screen close Dialog\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.4, g)
  local r3 = readText(dir .. "/guestui-reply.txt")
  assert(r3:find("103 err", 1, true), "idle dialog must not lie ok: " .. tostring(r3))
  eq(#woken, 2, "must not fire fake ScreenInputDialog")
end)

test("12. QuestLog UI extraction (hover-only items, description, requirements, reward) & screen select/scroll/click", function()
  local dir = tmpDir .. "/questlog_ui"
  mkdir(dir)
  local cfg = { playerName = "AI", aiCompanion = true, agentBridgeDir = dir, agentObservePeriodSec = 0.01 }
  local nowRef = { 500.0 }
  local play = makeConnectedPlay(cfg, nowRef)
  local woken = {}
  local hovered = {}
  local cursorPos = {}

  local q1Data = {
    Name = "QuestUnlockMoros",
    RewardResourceName = "MetaCurrency",
    RewardResourceAmount = 40,
    CompleteGameStateRequirements = {
      { Path = { "GameState", "TextLinesRecord" }, HasAll = { "MorosFirstMeeting", "MorosSecondMeeting" } },
    },
  }
  local q2Data = {
    Name = "QuestPetFrog",
    RewardResourceName = "MemPointsCommon",
    RewardResourceAmount = 25,
    CompleteGameStateRequirements = {
      { Path = { "GameState", "FrogPetCount" }, Value = 3 },
    },
  }
  local q3Data = {
    Name = "QuestCashed",
    RewardResourceName = "MetaCurrency",
    RewardResourceAmount = 10,
    CompleteGameStateRequirements = {},
  }

  local screen = {
    Name = "QuestLog",
    NumItems = 3,
    NumToCashOut = 1,
    ScrollOffset = 0,
    ItemsPerPage = 2,
    ProgressPageOffset = 0,
    Components = {},
  }
  local qb1 = { Id = 7001, Index = 1, X = 420, Y = 300, Screen = screen, Data = q1Data, OnPressedFunctionName = "CashOutQuest", OnMouseOverFunctionName = "MouseOverQuest" }
  local qb2 = { Id = 7002, Index = 2, X = 420, Y = 360, Screen = screen, Data = q2Data, OnMouseOverFunctionName = "MouseOverQuest" }
  local qb3 = { Id = 7003, Index = 3, X = 420, Y = 420, Screen = screen, Data = q3Data, OnMouseOverFunctionName = "MouseOverQuest" }
  local closeBtn = { Id = 7099, Name = "Close", OnPressedFunctionName = "CloseQuestLogScreen", ControlHotkeys = { "Cancel" } }
  screen.Components.QuestButton1 = qb1
  screen.Components.QuestButton2 = qb2
  screen.Components.QuestButton3 = qb3
  screen.Components.CloseButton = closeBtn
  screen.SelectedButton = qb1

  local g = {
    ActiveScreens = { QuestLog = screen },
    ActiveScreenOrder = { "QuestLog" },
    GameState = {
      QuestStatus = { QuestCashed = "CashedOut" },
      QuestsViewed = { QuestUnlockMoros = true },
      TextLinesRecord = { MorosFirstMeeting = true, MorosSecondMeeting = true },
      FrogPetCount = 1,
    },
    NotifyResultsTable = {},
    _eventListeners = { ScreenInputQuestLog = { { tag = "qlog" } } },
    notifyExistingWaiters = function(name)
      woken[#woken + 1] = { name = name, result = screen and name }
    end,
    IdExists = function() return true end,
    IsUseable = function() return true end,
    TeleportCursor = function(args) cursorPos.x, cursorPos.y = args.OffsetX, args.OffsetY end,
    QuestLogUpdateVisibility = function(scr) scr.visibilityUpdates = (scr.visibilityUpdates or 0) + 1 end,
    CallFunctionName = function(fn, arg1)
      if fn == "MouseOverQuest" and type(arg1) == "table" then
        hovered[#hovered + 1] = arg1.Data and arg1.Data.Name
        screen.SelectedButton = arg1
      end
    end,
    thread = function(fn, ...) fn(...) end,
    GetDisplayName = function(args)
      local map = {
        QuestUnlockMoros = "毁灭使者",
        QuestPetFrog = "魔宠倾诉",
        MetaCurrency = "骨灰",
        MemPointsCommon = "魂魄",
        MorosFirstMeeting = "召唤摩罗斯",
        MorosSecondMeeting = "再次交谈",
      }
      if args.UseDescription and args.Text == "QuestPetFrog" then
        return "向两栖伙伴倾诉至少 3 个夜晚。"
      end
      return map[args.Text] or args.Text
    end,
  }
  g.notifyExistingWaiters = function(name)
    woken[#woken + 1] = { name = name, payload = g.NotifyResultsTable[name] }
  end

  local snap = { tick = 70, room = { name = "Hub_Main", inst = 1, mode = "local" }, ents = {} }
  play.agentBridge:step(play, play.client, snap, nowRef[1], g)
  local obs = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  local ql = assert(obs.modals.questLog, "modals.questLog exported when QuestLog screen is open")
  eq(ql.totalQuests, 3)
  eq(ql.numToCashOut, 1)
  eq(ql.selectedQuest.name, "QuestUnlockMoros")
  eq(ql.selectedQuest.title, "毁灭使者")
  eq(ql.selectedQuest.status, "ready")
  eq(ql.selectedQuest.rewardDisplayName, "骨灰")
  eq(ql.selectedQuest.rewardAmount, 40)
  eq(ql.selectedQuest.completedCount, 2)
  eq(ql.selectedQuest.totalCount, 2)
  eq(ql.quests[2].status, "incomplete")
  eq(ql.quests[3].status, "cashedout")
  eq(ql.quests[3].visibleOnPage, false, "item #3 off-page when ItemsPerPage=2")
  assert(#obs.modals.activeScreen.items >= 4, "hover-only QuestButton2/3 included in activeScreen.items")

  -- Select off-page QuestPetFrog / item #3 -> auto-scrolls & triggers MouseOverQuest
  writeText(dir .. "/guestui-cmd.txt", "201 screen select QuestPetFrog\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.1, g)
  assert(readText(dir .. "/guestui-reply.txt"):find("201 ok", 1, true))
  eq(screen.SelectedButton, qb2)
  eq(cursorPos.x, 420)
  eq(cursorPos.y, 360)

  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.2, g)
  local obs2 = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(obs2.modals.questLog.selectedQuest.name, "QuestPetFrog")
  eq(obs2.modals.questLog.selectedQuest.description, "向两栖伙伴倾诉至少 3 个夜晚。")
  eq(obs2.modals.questLog.selectedQuest.completedCount, 0)
  eq(obs2.modals.questLog.selectedQuest.totalCount, 1)

  -- Select off-page item #3 -> auto-scrolls ScrollOffset from 0 to 1
  writeText(dir .. "/guestui-cmd.txt", "202 screen select #3\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.3, g)
  assert(readText(dir .. "/guestui-reply.txt"):find("202 ok", 1, true))
  eq(screen.ScrollOffset, 1, "auto-scrolled QuestLog to reveal #3")
  eq(screen.SelectedButton, qb3)

  -- Click ready quest by name -> wakes ScreenInputQuestLog with qb1.Id (7001)
  writeText(dir .. "/guestui-cmd.txt", "203 screen click QuestUnlockMoros\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.4, g)
  assert(readText(dir .. "/guestui-reply.txt"):find("203 ok", 1, true))
  eq(woken[#woken].name, "ScreenInputQuestLog")
  eq(woken[#woken].payload, 7001)
end)

test("13. Local NPC Dialog UI extraction (speaker, line text, choices) & talk.txt local advance/choose", function()
  local dir = tmpDir .. "/local_npc_talk"
  mkdir(dir)
  local cfg = { playerName = "AI", aiCompanion = true, agentBridgeDir = dir, agentObservePeriodSec = 0.01 }
  local nowRef = { 600.0 }
  local play = makeConnectedPlay(cfg, nowRef)
  local woken = {}
  local g = {
    PlayingTextLines = true,
    ActiveScreens = {
      Dialog = {
        Name = "Dialog",
        ClipboardText = "DoraChat01",
        ChoiceIds = { 8801, 8802 },
      },
    },
    ActiveScreenOrder = { "Dialog" },
    EnemyData = {
      NPC_Dora_01 = {
        InteractTextLineSets = {
          DoraChat01 = {
            Name = "DoraChat01",
            {
              Cue = "/VO/Dora_0042",
              Choices = {
                { ChoiceText = "Choice_GreetDora" },
                { ChoiceText = "Choice_AskHaunting" },
              },
            },
          },
        },
      },
    },
    NotifyResultsTable = {},
    _eventListeners = { NarrativeLineChoiceInput = { { tag = "choice" } } },
    notifyExistingWaiters = function(name)
      woken[#woken + 1] = { name = name, payload = nil }
    end,
    GetDisplayName = function(args)
      local map = {
        NPC_Dora_01 = "朵拉",
        Dora_0042 = "嘿，女巫，今天想聊点什么？",
        Choice_GreetDora = "向朵拉问好",
        Choice_AskHaunting = "询问闹鬼进展",
      }
      return map[args.Text] or args.Text
    end,
  }
  g.notifyExistingWaiters = function(name)
    woken[#woken + 1] = { name = name, payload = g.NotifyResultsTable[name] }
  end
  local runtimeCtx = {
    lineHistory = {
      { SpeakerName = "NPC_Dora_01", SourceName = "NPC_Dora_01", Text = "Dora_0042" },
    },
  }
  local snap = { tick = 80, room = { name = "Hub_Main", inst = 1, mode = "local" }, ents = {} }
  play.agentBridge:step(play, play.client, snap, nowRef[1], g, runtimeCtx)
  local obs = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  local dlg = assert(obs.modals.dialogue, "modals.dialogue exported for local NPC Dialog")
  eq(dlg.mode, "local")
  eq(dlg.speakerDisplayName, "朵拉")
  eq(dlg.text, "嘿，女巫，今天想聊点什么？")
  eq(dlg.waitingFor, "choice")
  eq(#dlg.choices, 2)
  eq(dlg.choices[1].label, "向朵拉问好")
  eq(dlg.choices[2].label, "询问闹鬼进展")

  -- Agent sends `talk choose 2` via talk.txt -> wakes local NarrativeLineChoiceInput with ChoiceIds[2] = 8802
  writeText(dir .. "/talk.txt", "301 choose 2\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.1, g, runtimeCtx)
  assert(readText(dir .. "/talk-reply.txt"):find("301 ok", 1, true))
  eq(woken[1].name, "NarrativeLineChoiceInput")
  eq(woken[1].payload, 8802)

  -- Next line without choices -> `talk advance` wakes local NarrativeLineNextInput
  g.ActiveScreens.Dialog.ChoiceIds = {}
  g._eventListeners = { NarrativeLineNextInput = { { tag = "next" } } }
  writeText(dir .. "/talk.txt", "302 advance\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.2, g, runtimeCtx)
  assert(readText(dir .. "/talk-reply.txt"):find("302 ok", 1, true))
  eq(woken[2].name, "NarrativeLineNextInput")

  -- Pure-player `nav target`, `nav point`, `nav stop` RPCs set/clear Own.scriptedNavGoal & export hero.navMoving
  g.ActiveScreens = {}
  g.ActiveScreenOrder = {}
  g.IdExists = function(args) return args.Id == 560662 end
  writeText(dir .. "/guestui-cmd.txt", "401 nav target 560662 180\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.5, g, runtimeCtx)
  assert(readText(dir .. "/guestui-reply.txt"):find("401 ok", 1, true))
  eq(play.own.scriptedNavGoal.targetId, 560662)
  eq(play.own.scriptedNavGoal.successDist, 180)
  local obsNav = assert(AgentBridge.jsonDecode(readText(dir .. "/player-observe.json")))
  eq(obsNav.hero.navMoving, true, "hero.navMoving reflects active engine nav goal")

  writeText(dir .. "/guestui-cmd.txt", "402 nav stop\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 0.8, g, runtimeCtx)
  assert(readText(dir .. "/guestui-reply.txt"):find("402 ok", 1, true))
  eq(play.own.scriptedNavGoal, nil)

  play.agentBridge.segments = { { moveX = 1.0, moveY = 0.0, seconds = 0.5 } }
  play.own.scriptedMove = { x = 1.0, y = 0.0, aimAngle = 0.0 }
  writeText(dir .. "/guestui-cmd.txt", "403 nav point 1250.5 840.0 95 through\n")
  play.agentBridge:step(play, play.client, snap, nowRef[1] + 1.0, g, runtimeCtx)
  assert(readText(dir .. "/guestui-reply.txt"):find("403 ok", 1, true))
  eq(play.agentBridge.segments, nil, "nav point clears pending pad segments immediately")
  eq(play.own.scriptedMove, nil, "nav point clears stale scriptedMove immediately")
  eq(play.own.scriptedNavGoal.x, 1250.5)
  eq(play.own.scriptedNavGoal.y, 840.0)
  eq(play.own.scriptedNavGoal.continueToGoal, true)
end)

test("14. 2-player co-op scriptedNavGoal and HubLocal external AgentBridge are never cancelled or pulled by AiCompanion Follow ally", function()
  local dir = tmpDir .. "/coop_nav_no_leash"
  mkdir(dir)
  local cfg = { playerName = "Starlight", aiCompanion = true, agentBridgeDir = dir, agentObservePeriodSec = 0.01 }
  local nowRef = { 700.0 }
  local play, sentInputs = makeConnectedPlay(cfg, nowRef)
  play.seat = 1
  play.client.playerId = 1
  local heroPos = { x = 200, y = 1000 }
  play.view.hub = {
    mode = "local",
    map = "Hub_Main",
    peers = {
      { s = 1, name = "Starlight", map = "Hub_Main", x = 200, y = 1000, a = 0 },
      { s = 2, name = "Moyuan", map = "Hub_Main", x = 1200, y = 1000, a = 180 }, -- 1000 px away (> 175 px followDist!)
    },
  }
  local snap = {
    tick = 90,
    room = { name = "Hub_Main", inst = 1, mode = "local" },
    ents = {
      { k = "1:1", c = "hero", s = 1, id = 40001, x = 200, y = 1000, hp = 100, mhp = 100, al = true },
      { k = "1:2", c = "hero", s = 2, id = 40002, x = 1200, y = 1000, hp = 100, mhp = 100, al = true },
    },
  }
  play.view.snaps = { snap }
  local game = {
    SampleIntent = function() error("SampleIntent forbidden") end,
    LocalHeroLocation = function() return heroPos.x, heroPos.y end,
    LocalHeroFacing = function() return 0 end,
  }
  local moveCalls = 0
  local g = {
    CurrentHubRoom = { Name = "Hub_Main" },
    IdExists = function(args) return args.Id == 40001 or args.Id == 560662 end,
    GetLocation = function(args)
      if args.Id == 40001 then return { X = heroPos.x, Y = heroPos.y } end
      if args.Id == 560662 then return { X = -2000, Y = 1000 } end
    end,
    AddInputBlock = function() end,
    RemoveInputBlock = function() end,
    Move = function(args)
      if args.Id == 40001 and args.DestinationId == 560662 then moveCalls = moveCalls + 1 end
    end,
    Stop = function() end,
    Halt = function() end,
    AngleTowardTarget = function() end,
  }
  local function lastPose(batch)
    for i = #(batch or {}), 1, -1 do
      if batch[i].t == "E_POSE" then return batch[i] end
    end
  end

  -- 1) Cold start in HubLocal with distant ally: external AgentBridge seat stands still (zero Follow-ally pull)
  play:step(game, false)
  local pCold = lastPose(sentInputs[#sentInputs])
  assert(not pCold or (pCold.vx == 0 and pCold.vy == 0), "cold-start external AgentBridge seat in HubLocal must not leash to ally")
  eq((play.own.scriptedMove and play.own.scriptedMove.x) or 0, 0, "cold-start scriptedMove.x == 0")
  eq((play.own.scriptedMove and play.own.scriptedMove.y) or 0, 0, "cold-start scriptedMove.y == 0")

  -- 2) Issue `nav target 560662 165` walking AWAY from Seat 2 (-X direction, 3200 px from Seat 2)
  writeText(dir .. "/guestui-cmd.txt", "501 nav target 560662 165\n")
  nowRef[1] = nowRef[1] + 0.05
  play.agentBridge:step(play, play.client, snap, nowRef[1], g)
  assert(play.own.scriptedNavGoal ~= nil and play.own.scriptedNavGoal.targetId == 560662, "scriptedNavGoal set")

  for stepIdx = 1, 5 do
    nowRef[1] = nowRef[1] + 0.10
    heroPos.x = heroPos.x - 400
    play:step(game, false)
    Own.driveScriptedLocal(play.own, g, 40001, nowRef[1], { ObjectId = 40001 })
    local pose = lastPose(sentInputs[#sentInputs])
    assert(not pose or (pose.vx == 0 and pose.vy == 0), "AiCompanion must not emit Follow-ally stick while scriptedNavGoal runs")
    eq((play.own.scriptedMove and play.own.scriptedMove.x) or 0, 0, "scriptedMove.x stays 0 during nav")
    eq((play.own.scriptedMove and play.own.scriptedMove.y) or 0, 0, "scriptedMove.y stays 0 during nav")
    assert(play.own.scriptedNavGoal ~= nil, "scriptedNavGoal must remain active on frame " .. tostring(stepIdx))
  end
  eq(moveCalls, 1, "engine Move issued once and kept uninterrupted across frames")

  -- 3) Arrive within 165 px of QuestLog (-1900, 1000): scriptedNavGoal finishes, and subsequent frames STILL do not leash back to Seat 2
  nowRef[1] = nowRef[1] + 0.10
  heroPos.x = -1900
  Own.driveScriptedLocal(play.own, g, 40001, nowRef[1], { ObjectId = 40001 })
  eq(play.own.scriptedNavGoal, nil, "scriptedNavGoal cleared upon arrival")

  nowRef[1] = nowRef[1] + 2.0
  play:step(game, false)
  local pAfter = lastPose(sentInputs[#sentInputs])
  assert(not pAfter or (pAfter.vx == 0 and pAfter.vy == 0), "stationed Agent at QuestLog must not rubber-band back toward distant ally")
  eq((play.own.scriptedMove and play.own.scriptedMove.x) or 0, 0, "stationed scriptedMove.x stays 0")
  eq((play.own.scriptedMove and play.own.scriptedMove.y) or 0, 0, "stationed scriptedMove.y stays 0")
end)

print(("agent_bridge: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
