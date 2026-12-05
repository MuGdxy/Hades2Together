-- Pure-player AgentBridge offline tests (D135 / D107 / D040).
-- Verifies path guard, player-observe.json export (including D107 enemy field strip),
-- own-input.txt single & multi-segment parsing, cid dedup, release neutral frame,
-- fallback to ai_companion, modal pause during active agy and recovery after idle timeout,
-- guestui-cmd / exit-vote / talk file RPCs + replies, player-thought.txt parsing,
-- and zero bridge/file touches on human clients (aiCompanion = false).

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]agent_bridge%.lua$") or "."
local tmpDir = arg and arg[1] or (os.getenv("AGENT_SERVER_TMP") or ".") .. "/h2t_agent_bridge_test"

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
local Actions = env.import("protocol/actions.lua")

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
    sendInput = function(c, st)
      c.seq = c.seq + 1
      sentInputs[#sentInputs + 1] = st
      return true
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

test("2. Human client (aiCompanion = false) never creates bridge or touches files", function()
  local humanDir = tmpDir .. "/human_noop"
  mkdir(humanDir)
  local nowRef = { 10.0 }
  local cfg = { playerName = "Human", aiCompanion = false, agentBridgeDir = humanDir, welcomeSeconds = 20, diagnostics = false }
  local play = makeConnectedPlay(cfg, nowRef)
  eq(play.agentBridge, nil, "human client must not instantiate agentBridge")
  local state = Guest.new()
  local game = {
    SampleLocalControls = function() end,
    ReadLocalInput = function() return { moveX = 0, moveY = 0, buttons = 0 } end,
    UpdateLocalPad = function() return "ready", 1 end,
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
    SampleLocalControls = function() error("SampleLocalControls forbidden for AI") end,
    UpdateLocalPad = function() return "ready", 1 end,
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
    ReadLocalInput = function() error("ReadLocalInput forbidden") end,
    SubmitLocalPad = function() return true end,
    LocalHeroLocation = function() return 200, 100 end,
    LocalHeroFacing = function() return 0 end,
  }

  -- Cold start (no own-input.txt): falls back seamlessly to built-in aiCompanion (combat + exitVote modal)
  play:step(game, true)
  eq(#sentInputs, 1)
  assert(sentInputs[1].aimX > 0.9, "built-in AI drives during cold start")
  assert(#calls == 1 and calls[1][1] == "exitVote", "built-in AI handles modal during cold start")

  -- Write multi-segment own-input.txt with out-of-range values to test clamping + aimDeg
  writeText(dir .. "/own-input.txt", "101\n2.5 -3.0 8 0.20 90\n0.0 0.5 2 0.15 180\n")
  nowRef[1] = 51.0
  play:step(game, false)
  eq(#sentInputs, 2)
  eq(sentInputs[2].moveX, 1, "moveX clamped to 1")
  eq(sentInputs[2].moveY, -1, "moveY clamped to -1")
  eq(sentInputs[2].buttons, 8, "buttons=8 (Rush)")
  assert(sentInputs[2].aimDeg == 90 and math.abs(sentInputs[2].aimY - (-1)) < 1e-4, "aimDeg=90 -> aimY=-1")

  -- While external is active, aiCompanion:stepModals must be suppressed (no duplicate modal calls)
  combatSnap.room.exit = { door = 88, initiator = 1, votes = { "confirm", "pending" } }

  -- Advance into segment 2 (at 51.22 >= 51.0 + 0.20)
  nowRef[1] = 51.22
  play:step(game, false)
  eq(#sentInputs, 3)
  eq(sentInputs[3].moveY, 0.5, "segment 2 active")
  eq(sentInputs[3].buttons, 2, "segment 2 buttons=2")
  assert(sentInputs[3].aimDeg == 180 and math.abs(sentInputs[3].aimX - (-1)) < 1e-4, "aimDeg=180 -> aimX=-1")

  -- Stale cid (<= 101) ignored while segment plays out, then neutral release frame after 51.35
  writeText(dir .. "/own-input.txt", "101\n-1 0 4 1.0\n")
  nowRef[1] = 51.40
  play:step(game, false)
  eq(#sentInputs, 4)
  eq(sentInputs[4].moveX, 0)
  eq(sentInputs[4].moveY, 0)
  eq(sentInputs[4].buttons, 0, "neutral release frame emitted when script finishes")

  -- Immediately after script ends (still within idleGraceSec=8s), built-in AI moves again,
  -- but stepModals stays paused so external agy keeps modal authority.
  nowRef[1] = 52.0
  play:step(game, false)
  eq(#sentInputs, 5)
  assert(sentInputs[5].aimX > 0.9, "built-in AI resumes combat movement after agy segment finishes")
  eq(#calls, 1, "aiCompanion:stepModals stays paused while external agy is within idleGraceSec")

  -- After idleGraceSec (8s) elapses without new agy commands, aiCompanion:stepModals resumes fallback!
  nowRef[1] = 61.0
  play:step(game, false)
  eq(#calls, 2, "aiCompanion:stepModals resumes after external idle grace expires")
  eq(calls[2][1], "exitVote")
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

print(("agent_bridge: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
