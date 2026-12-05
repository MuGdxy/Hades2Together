-- Built-in pure-player AI companion controller tests (D134).
-- Verifies combat range/skill dispatch, projectile evasion, ally follow, loot pickup,
-- cooperative modals (exit vote, boon pick, cutscene done, run-clear close, dialogue vote),
-- valid protocol axes/buttons, and yielding to external scriptSample.

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]ai_companion%.lua$") or "."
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

local AiCompanion = env.import("client/ai_companion.lua")
local Play = env.import("client/play.lua")
local Guest = env.import("client/guest.lua")
local View = env.import("client/view.lua")
local Own = env.import("client/own_seat.lua")
local GuestUi = env.import("client/guest_ui.lua")
local Messages = env.import("protocol/messages.lua")
local Actions = env.import("protocol/actions.lua")
local Config = env.import("config.lua")
local MpApi = env.import("gameplay/mp_api.lua")

-- 1. Config schema includes D134 AI companion keys and validates cleanly.
local cfgReport = Config.validate()
assert(type(cfgReport) == "table" and cfgReport.ok == true, "config validate failed")
assert(Config.aiCompanion == false)

local function makePlay(snap, ownBoon)
  local calls = {}
  local client = {
    exitVote = function(_, op) calls[#calls + 1] = { "exitVote", op } return true end,
    chooseBoon = function(_, choice, op) calls[#calls + 1] = { "chooseBoon", choice, op } return true end,
    cutscene = function(_, id, op) calls[#calls + 1] = { "cutscene", id, op } return true end,
    closeRunClear = function(_) calls[#calls + 1] = { "closeRunClear" } return true end,
    talk = function(_, op, k) calls[#calls + 1] = { "talk", op, k } return true end,
    hubBuy = function(_, op, item) calls[#calls + 1] = { "hubBuy", op, item } return true end,
  }
  local play = {
    seat = 2,
    client = client,
    view = { snaps = snap and { snap } or {}, ownBoon = ownBoon },
  }
  play.mpApi = MpApi.newClientGateway(function() return client, true end)
  return play, calls
end

local function assertValidAxes(s)
  assert(Messages.validAxis(s.moveX), "invalid moveX: " .. tostring(s.moveX))
  assert(Messages.validAxis(s.moveY), "invalid moveY: " .. tostring(s.moveY))
  assert(Messages.validAxis(s.aimX), "invalid aimX: " .. tostring(s.aimX))
  assert(Messages.validAxis(s.aimY), "invalid aimY: " .. tostring(s.aimY))
  assert(type(s.buttons) == "number" and s.buttons >= 0)
end

-- 2. Combat: guide-newcomer casts + uses Special (Attack3) at preferred mid-range (330px).
local ai = AiCompanion.new({ aiPreset = "guide-newcomer", aiPreferredRange = 330, aiPrimarySkill = "special" })
local combatSnap = {
  room = { name = "F_Combat01" },
  ents = {
    { k = "h1", c = "hero", s = 1, x = 100, y = 100, hp = 100, mhp = 100, al = true },
    { k = "h2", c = "hero", s = 2, x = 200, y = 100, hp = 100, mhp = 100, al = true },
    { k = "e1", c = "unit", x = 500, y = 100, hp = 80, mhp = 80, al = true },
  },
}
local pCombat = makePlay(combatSnap)
local s1 = ai:step(pCombat, 10.0)
assertValidAxes(s1)
assert(s1.aimX > 0.9, "must aim toward enemy on +X")
assert(Actions.has(s1.buttons, Actions.bit("Attack1")), "first combat step casts Attack1")

local s2 = ai:step(pCombat, 10.2)
assertValidAxes(s2)
assert(Actions.has(s2.buttons, Actions.bit("Attack3")), "primary skill Special (Attack3) fires after cast")

-- 3. Projectile evasion triggers Rush (Dash).
local projSnap = {
  room = { name = "F_Combat01" },
  ents = {
    { k = "h2", c = "hero", s = 2, x = 200, y = 100, hp = 100, mhp = 100, al = true },
    { k = "p1", c = "proj", o = "e1", x = 280, y = 100 },
  },
}
local pProj = makePlay(projSnap)
local sProj = ai:step(pProj, 11.5)
assertValidAxes(sProj)
assert(Actions.has(sProj.buttons, Actions.bit("Rush")), "must dash away from close enemy projectile")

-- 4. Room clear -> follows ally when far behind.
local followSnap = {
  room = { name = "F_Reprieve01" },
  ents = {
    { k = "h1", c = "hero", s = 1, x = 900, y = 100, hp = 100, mhp = 100, al = true },
    { k = "h2", c = "hero", s = 2, x = 200, y = 100, hp = 100, mhp = 100, al = true },
  },
}
local pFollow = makePlay(followSnap)
local sFollow = ai:step(pFollow, 13.5)
assertValidAxes(sFollow)
assert(sFollow.moveX > 0.9, "must move toward distant ally")
assert(Actions.has(sFollow.buttons, Actions.bit("Rush")), "must dash when >480px behind ally")

-- 5. Room clear -> approaches and interacts with nearby loot.
local lootSnap = {
  room = { name = "F_Combat01" },
  ents = {
    { k = "h2", c = "hero", s = 2, x = 200, y = 100, hp = 100, mhp = 100, al = true },
    { k = "l1", c = "obj", sub = "loot", st = "present", x = 240, y = 100 },
  },
}
local pLoot = makePlay(lootSnap)
local sLoot = ai:step(pLoot, 15.0)
assertValidAxes(sLoot)
assert(Actions.has(sLoot.buttons, Actions.bit("Use")), "must tap Use on adjacent present loot")

-- 6. Cooperative modals: exitVote, chooseBoon, cutscene, closeRunClear, dialogue vote.
local exitSnap = {
  room = { name = "F_Combat01", exit = { door = 77, initiator = 1, votes = { "confirm", "pending" } } },
  ents = { { k = "h2", c = "hero", s = 2, x = 200, y = 100, al = true } },
}
local pExit, exitCalls = makePlay(exitSnap)
ai:step(pExit, 20.0)
assert(#exitCalls == 1 and exitCalls[1][1] == "exitVote" and exitCalls[1][2] == "confirm")

local pBoon, boonCalls = makePlay(followSnap, { op = "1/2/1", opts = { { name = "ApolloWeaponBoon" } } })
ai:step(pBoon, 21.5)
assert(#boonCalls == 1 and boonCalls[1][1] == "chooseBoon" and boonCalls[1][2] == 1 and boonCalls[1][3] == "1/2/1")

local cutSnap = {
  room = { name = "F_Boss01", cut = { id = "cut-9", states = { "done", "playing" } } },
  ents = { { k = "h2", c = "hero", s = 2, x = 200, y = 100, al = true } },
}
local pCut, cutCalls = makePlay(cutSnap)
ai:step(pCut, 23.0)
assert(#cutCalls == 1 and cutCalls[1][1] == "cutscene" and cutCalls[1][2] == "cut-9" and cutCalls[1][3] == "done")

local clearSnap = {
  room = { name = "F_Boss01", clear = { id = "clr-1", closed = { "closed", "open" } } },
  ents = { { k = "h2", c = "hero", s = 2, x = 200, y = 100, al = true } },
}
local pClear, clearCalls = makePlay(clearSnap)
ai:step(pClear, 25.0)
assert(#clearCalls == 1 and clearCalls[1][1] == "closeRunClear")

-- 7. D135: Play:step hard-locks human ReadLocalInput when config.aiCompanion == true,
--    ignores menuOpen, keeps SubmitLocalPad active, and sends neutral on AI error/nil.
do
  local now = 100.0
  local readLocalCalls, padSubmits, sentInputs = 0, {}, {}
  local cfg = { playerName = "AI", aiCompanion = true, welcomeSeconds = 20 }
  local play = Play.new({ gettime = function() return now end }, cfg)
  assert(play:isAiLocked() == true)
  play.seat = 2
  play.view.snaps = { combatSnap }
  play.client = {
    playerId = 2,
    seq = 0,
    maxPlayers = 4,
    streamMark = function() return 0 end,
    poll = function() return {}, nil end,
    sendInput = function(c, st) c.seq = c.seq + 1; sentInputs[#sentInputs + 1] = st; return true end,
    keepStream = function() return false end,
    sendPartyVoice = function() return true end,
    close = function() end,
  }
  local game = {
    localControls = { taps = { 1, 0, 0, 0, 0, 0 } },
    ReadLocalInput = function() readLocalCalls = readLocalCalls + 1; return { moveX = -1, moveY = 0, buttons = 2 } end,
    SubmitLocalPad = function(_, sample, seq) padSubmits[#padSubmits + 1] = { sample = sample, seq = seq }; return true end,
    LocalHeroLocation = function() return 200, 100 end,
    LocalHeroFacing = function() return 0 end,
  }

  -- Even with menuOpen == true, AI drives and submits to localPad; human input is never read.
  play:step(game, true)
  assert(readLocalCalls == 0, "ReadLocalInput must never be called when aiCompanion=true")
  assert(#sentInputs == 1 and sentInputs[1].aimX > 0.9, "AI combat frame must be sent despite menuOpen=true")
  assert(#padSubmits >= 1, "AI must still drive local hero via SubmitLocalPad")
  assert(game.localControls.taps == nil, "stray human taps must be cleared")

  -- AI step returning nil -> neutral frame, never ReadLocalInput.
  play.aiCompanion = { step = function() return nil end }
  now = now + 0.1
  play:step(game, false)
  assert(readLocalCalls == 0)
  assert(#sentInputs == 2)
  assert(sentInputs[2].moveX == 0 and sentInputs[2].moveY == 0 and sentInputs[2].buttons == 0,
    "nil AI return must send neutral frame")

  -- AI step throwing an error -> neutral frame, never ReadLocalInput.
  play.aiCompanion = { step = function() error("boom") end }
  now = now + 0.1
  play:step(game, false)
  assert(readLocalCalls == 0)
  assert(#sentInputs == 3)
  assert(sentInputs[3].moveX == 0 and sentInputs[3].moveY == 0 and sentInputs[3].buttons == 0,
    "erroring AI step must send neutral frame")
end

-- 8. D135: Guest.frame skips SampleLocalControls (dungeon + Crossroads local mode)
--    and never freezes AI via menuOpen when gui.is_open() == true.
do
  local now = 200.0
  local sampleCalls, sentInputs, ownMenuOpens = 0, {}, {}
  local cfg = { playerName = "AI", aiCompanion = true, welcomeSeconds = 20, diagnostics = false }
  local play = Play.new({ gettime = function() return now end }, cfg)
  play.seat = 2
  play.view.snaps = { combatSnap }
  play.view.hub = { mode = "view", installs = 0, leaves = 0, chunks = 0, bytes = 0, versions = 0, commits = 0, nacks = 0, errors = 0, staged = {}, stagedV = 0, checks = 0, reinstalls = 0 }
  play.client = {
    playerId = 2,
    seq = 0,
    maxPlayers = 4,
    streamMark = function() return 0 end,
    poll = function() return {}, nil end,
    sendInput = function(c, st) c.seq = c.seq + 1; sentInputs[#sentInputs + 1] = st; return true end,
    keepStream = function() return false end,
    sendPartyVoice = function() return true end,
    close = function() end,
  }
  local g = {
    CurrentRun = { CurrentRoom = { Name = "F_Combat01" } },
    GetLocation = function() return { X = 200, Y = 100 } end,
    GetAngle = function() return 0 end,
  }
  local game = {
    localControls = { taps = { 0, 1 } },
    ReadLocalInput = function() error("ReadLocalInput forbidden") end,
    SampleLocalControls = function() sampleCalls = sampleCalls + 1 end,
    UpdateLocalPad = function() return "ready", 1 end,
    UpdateOwnConfig = function() end,
    LocalWeaponFires = function() return nil end,
    HeroId = function() return 40000 end,
    LocalHeroLocation = function() return 200, 100 end,
    LocalHeroFacing = function() return 0 end,
    ApplyOwnHud = function() return nil, 0 end,
    SubmitLocalPad = function() return true end,
  }
  local wrappedOwn = setmetatable({
    frame = function(own, gg, t, aligned, seat, heroId, menuOpen, view, hudWriter, padDriver)
      ownMenuOpens[#ownMenuOpens + 1] = menuOpen
      return Own.frame(own, gg, t, aligned, seat, heroId, menuOpen, view, hudWriter, padDriver)
    end,
  }, { __index = Own })
  local state = Guest.new()
  local ctx = {
    g = g,
    play = play,
    game = game,
    gateState = nil,
    modules = { View = View, Own = wrappedOwn, GuestUi = GuestUi },
    config = cfg,
    log = { warning = function() end },
    puppetReport = function() end,
    gui = { is_open = function() return true end },
    generation = 1,
    now = now,
  }

  -- Dungeon mode with gui.is_open() == true
  Guest.frame(state, ctx)
  assert(sampleCalls == 0, "SampleLocalControls must be skipped in dungeon when aiCompanion=true")
  assert(#sentInputs == 1 and sentInputs[1].aimX > 0.9, "AI must keep acting even when gui.is_open() == true")
  assert(#ownMenuOpens == 1 and ownMenuOpens[1] == false, "Own.frame menuOpen must be forced false for AI")

  -- Crossroads local mode (hub.mode == "local"): SampleLocalControls still skipped, modals still run!
  local hubCalls = {}
  play.client.talk = function(_, op, k) hubCalls[#hubCalls + 1] = { "talk", op, k } return true end
  play.client.cutscene = function(_, id, op) hubCalls[#hubCalls + 1] = { "cutscene", id, op } return true end
  play.client.hubBuy = function(_, op, item) hubCalls[#hubCalls + 1] = { "hubBuy", op, item } return true end
  play.view.hub.mode = "local"
  play.view.snaps = {
    {
      room = {
        name = "Hub_Main",
        mode = "local",
        dlg = { id = 11, n = 2, by = 1, wait = "choice", ch = { "OptA", "OptB" }, vote = { left = 10, votes = { 1, 0 } } },
      },
      ents = {},
    },
  }
  now = now + 0.1
  ctx.now = now
  Guest.frame(state, ctx)
  assert(sampleCalls == 0, "SampleLocalControls must be skipped in Crossroads local mode when aiCompanion=true")
  assert(#hubCalls == 1 and hubCalls[1][1] == "talk" and hubCalls[1][2] == "vote" and hubCalls[1][3] == 1,
    "AI must auto-vote shared dialogue in Crossroads local mode")

  -- Crossroads local mode: worldBuy confirm + cutscene done + dialogue advance
  local hubAi = AiCompanion.new({})
  local pHub, pHubCalls = makePlay({
    room = {
      name = "Hub_Main",
      mode = "local",
      buy = { pending = true, item = "WorldUpgradeToolsShop", initiator = 1, confirmed = { [1] = true } },
    },
    ents = {},
  })
  pHub.view.hub = { mode = "local" }
  local sBuy = hubAi:step(pHub, 30.0)
  assertValidAxes(sBuy)
  assert(#pHubCalls == 1 and pHubCalls[1][1] == "hubBuy" and pHubCalls[1][2] == "confirm",
    "AI must auto-confirm pending Crossroads world purchase")

  local pAdv, pAdvCalls = makePlay({
    room = {
      name = "Hub_Main",
      mode = "local",
      dlg = { id = 12, n = 1, by = 2, wait = "advance" },
    },
    ents = {},
  })
  pAdv.view.hub = { mode = "local" }
  hubAi:step(pAdv, 31.0)
  assert(#pAdvCalls == 1 and pAdvCalls[1][1] == "talk" and pAdvCalls[1][2] == "advance",
    "AI must auto-advance shared dialogue when AI seat is initiator")

  local pHubCut, pHubCutCalls = makePlay({
    room = {
      name = "Hub_Main",
      mode = "local",
      cut = { id = "hub-cut-1", states = { "done", "playing" } },
    },
    ents = {},
  })
  pHubCut.view.hub = { mode = "local" }
  hubAi:step(pHubCut, 32.0)
  assert(#pHubCutCalls == 1 and pHubCutCalls[1][1] == "cutscene" and pHubCutCalls[1][2] == "hub-cut-1" and pHubCutCalls[1][3] == "done",
    "AI must auto-complete cutscene barrier in Crossroads local mode")
end

-- 9. UpdateLocalPad must ONLY run when aiLocked, scriptSample ~= nil, or diagnostics == true
--    so human players do not grab SDL Index 0 with virtual controller H2T Scratch Neutral Observer.
do
  local function runPadCheck(opts)
    local padCalls = 0
    local now = 300.0
    local cfg = {
      playerName = opts.ai and "AI" or "Human",
      aiCompanion = opts.ai == true,
      diagnostics = opts.diag == true,
      welcomeSeconds = 20,
    }
    local play = Play.new({ gettime = function() return now end }, cfg)
    play.seat = 2
    if opts.scripted then play.scriptSample = function() return { moveX = 0, moveY = 0, buttons = 0 } end end
    play.view.hub = {
      mode = opts.hubLocal and "local" or "view",
      installs = 0, leaves = 0, chunks = 0, bytes = 0, versions = 0, commits = 0,
      nacks = 0, errors = 0, staged = {}, stagedV = 0, checks = 0, reinstalls = 0,
    }
    play.view.snaps = { opts.hubLocal and { room = { name = "Hub_Main", mode = "local" }, ents = {} } or combatSnap }
    play.client = {
      playerId = 2, seq = 0, maxPlayers = 4,
      streamMark = function() return 0 end,
      poll = function() return {}, nil end,
      sendInput = function(c, st) c.seq = c.seq + 1; return true end,
      keepStream = function() return false end,
      sendPartyVoice = function() return true end,
      close = function() end,
    }
    local g = opts.hubLocal
      and { CurrentHubRoom = { Name = "Hub_Main" }, HubRoomData = { Hub_Main = { Name = "Hub_Main" } }, GetLocation = function() return { X = 200, Y = 100 } end }
      or { CurrentRun = { CurrentRoom = { Name = "F_Combat01" } }, GetLocation = function() return { X = 200, Y = 100 } end, GetAngle = function() return 0 end }
    local game = {
      ReadLocalInput = function() return { moveX = 0, moveY = 0, buttons = 0 } end,
      SampleLocalControls = function() end,
      UpdateLocalPad = function() padCalls = padCalls + 1; return "ready", 7 end,
      UpdateOwnConfig = function() end,
      LocalWeaponFires = function() return nil end,
      HeroId = function() return 40000 end,
      LocalHeroLocation = function() return 200, 100 end,
      LocalHeroFacing = function() return 0 end,
      ApplyOwnHud = function() return nil, 0 end,
      SubmitLocalPad = function() return true end,
    }
    Guest.frame(Guest.new(), {
      g = g, play = play, game = game, gateState = nil,
      modules = { View = View, Own = Own, GuestUi = GuestUi },
      config = cfg, log = { warning = function() end }, puppetReport = function() end,
      gui = { is_open = function() return false end }, generation = 1, now = now,
    })
    return padCalls, play.own.padPhase
  end

  for _, hubLocal in ipairs({ false, true }) do
    local cHuman, phaseHuman = runPadCheck({ hubLocal = hubLocal })
    assert(cHuman == 0 and phaseHuman == "human-native",
      ("human mode must skip UpdateLocalPad (hubLocal=%s)"):format(tostring(hubLocal)))
    local cAi, phaseAi = runPadCheck({ ai = true, hubLocal = hubLocal })
    assert(cAi == 1 and phaseAi == "ready",
      ("AI mode must call UpdateLocalPad (hubLocal=%s)"):format(tostring(hubLocal)))
    local cScript, _ = runPadCheck({ scripted = true, hubLocal = hubLocal })
    assert(cScript == 1, ("scriptSample must call UpdateLocalPad (hubLocal=%s)"):format(tostring(hubLocal)))
    local cDiag, _ = runPadCheck({ diag = true, hubLocal = hubLocal })
    assert(cDiag == 1, ("diagnostics=true must call UpdateLocalPad (hubLocal=%s)"):format(tostring(hubLocal)))
  end
end

print("ai_companion: PASS")
