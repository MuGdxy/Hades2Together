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
local Phi = env.import("input/phi.lua")
local Config = env.import("config.lua")
local MpApi = env.import("multiplayer/mp_api.lua")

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

local function hasAction(intent, kind, slot)
  for _, a in ipairs(intent.actions or {}) do
    if a.kind == kind and (slot == nil or a.slot == slot) then return true end
  end
  return false
end

local function assertValidIntent(s)
  local ok, why = Phi.validateIntent(s)
  assert(ok, "invalid Layer-1 Intent: " .. tostring(why))
end

-- 2. Combat: guide-newcomer casts + uses Special at preferred mid-range (330px).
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
assertValidIntent(s1)
assert(s1.aimAngle ~= nil and (s1.aimAngle < 15 or s1.aimAngle > 345), "must aim toward enemy on +X: " .. tostring(s1.aimAngle))
assert(hasAction(s1, "attack_fire", "cast"), "first combat step casts")

local s2 = ai:step(pCombat, 10.2)
assertValidIntent(s2)
assert(hasAction(s2, "attack_fire", "special"), "primary skill Special fires after cast")

-- 3. Projectile evasion triggers dash.
local projSnap = {
  room = { name = "F_Combat01" },
  ents = {
    { k = "h2", c = "hero", s = 2, x = 200, y = 100, hp = 100, mhp = 100, al = true },
    { k = "p1", c = "proj", o = "e1", x = 280, y = 100 },
  },
}
local pProj = makePlay(projSnap)
local sProj = ai:step(pProj, 11.5)
assertValidIntent(sProj)
assert(hasAction(sProj, "dash"), "must dash away from close enemy projectile")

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
assertValidIntent(sFollow)
assert(sFollow.move.x > 0.9, "must move toward distant ally")
assert(hasAction(sFollow, "dash"), "must dash when >480px behind ally")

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
assertValidIntent(sLoot)
assert(hasAction(sLoot, "interact"), "must tap interact on adjacent present loot")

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

-- 7. D135/D137: Play:step hard-locks human SampleIntent when config.aiCompanion == true,
--    ignores menuOpen, routes AI Intent through Predictor -> sendBoundaries, and sends neutral on AI error/nil.
do
  local now = 100.0
  local sampleIntentCalls, sentBatches = 0, {}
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
    sendBoundaries = function(c, list)
      c.seq = c.seq + #(list or {})
      sentBatches[#sentBatches + 1] = list or {}
      return #(list or {})
    end,
    keepStream = function() return false end,
    sendPartyVoice = function() return true end,
    close = function() end,
  }
  local game = {
    SampleIntent = function() sampleIntentCalls = sampleIntentCalls + 1; return Phi.empty() end,
    LocalHeroLocation = function() return 200, 100 end,
    LocalHeroFacing = function() return 0 end,
  }

  local function lastPose(batch)
    for i = #batch, 1, -1 do if batch[i].t == "E_POSE" then return batch[i] end end
  end

  -- Even with menuOpen == true, AI drives Predictor -> sendBoundaries; human SampleIntent is never read.
  play:step(game, true)
  assert(sampleIntentCalls == 0, "SampleIntent must never be called when aiCompanion=true")
  assert(#sentBatches == 1 and #sentBatches[1] >= 1, "AI combat boundaries must be sent despite menuOpen=true")
  local p1 = lastPose(sentBatches[1])
  assert(p1 and (p1.aimAngle < 15 or p1.aimAngle > 345), "AI combat pose aims toward enemy")

  -- AI step returning nil -> neutral E_POSE, never SampleIntent.
  play.aiCompanion = { step = function() return nil end }
  now = now + 0.1
  play:step(game, false)
  assert(sampleIntentCalls == 0)
  assert(#sentBatches == 2)
  local p2 = lastPose(sentBatches[2])
  assert(p2 and p2.vx == 0 and p2.vy == 0, "nil AI return must send neutral E_POSE")

  -- AI step throwing an error -> neutral E_POSE, never SampleIntent.
  play.aiCompanion = { step = function() error("boom") end }
  now = now + 0.1
  play:step(game, false)
  assert(sampleIntentCalls == 0)
  assert(#sentBatches == 3)
  local p3 = lastPose(sentBatches[3])
  assert(p3 and p3.vx == 0 and p3.vy == 0, "erroring AI step must send neutral E_POSE")
end

-- 8. D135/D137: Guest.frame never freezes AI via menuOpen when gui.is_open() == true
--    and runs modals cleanly in both dungeon and Crossroads local mode.
do
  local now = 200.0
  local sampleIntentCalls, sentBatches, ownMenuOpens = 0, {}, {}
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
    sendBoundaries = function(c, list)
      c.seq = c.seq + #(list or {})
      sentBatches[#sentBatches + 1] = list or {}
      return #(list or {})
    end,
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
    SampleIntent = function() sampleIntentCalls = sampleIntentCalls + 1; error("SampleIntent forbidden") end,
    UpdateOwnConfig = function() end,
    LocalWeaponFires = function() return nil end,
    HeroId = function() return 40000 end,
    LocalHeroLocation = function() return 200, 100 end,
    LocalHeroFacing = function() return 0 end,
    ApplyOwnHud = function() return nil, 0 end,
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
  assert(sampleIntentCalls == 0, "SampleIntent must be skipped in dungeon when aiCompanion=true")
  assert(#sentBatches == 1 and #sentBatches[1] >= 1, "AI must keep acting even when gui.is_open() == true")
  assert(#ownMenuOpens == 1 and ownMenuOpens[1] == false, "Own.frame menuOpen must be forced false for AI")

  -- Crossroads local mode (hub.mode == "local"): modals still run!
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
  assert(sampleIntentCalls == 0, "SampleIntent must be skipped in Crossroads local mode when aiCompanion=true")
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
  assertValidIntent(sBuy)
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

-- 9. D137 source symmetry (Axiom A1): human, AI, scripted, and diagnostics all use unified d137-predictor (zero UpdateLocalPad).
do
  local function runPredictorCheck(opts)
    local now = 300.0
    local cfg = {
      playerName = opts.ai and "AI" or "Human",
      aiCompanion = opts.ai == true,
      diagnostics = opts.diag == true,
      welcomeSeconds = 20,
    }
    local play = Play.new({ gettime = function() return now end }, cfg)
    play.seat = 2
    if opts.scripted then play.scriptSample = function() return Phi.empty() end end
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
      sendBoundaries = function(c, list) c.seq = c.seq + #(list or {}); return #(list or {}) end,
      keepStream = function() return false end,
      sendPartyVoice = function() return true end,
      close = function() end,
    }
    local g = opts.hubLocal
      and { CurrentHubRoom = { Name = "Hub_Main" }, HubRoomData = { Hub_Main = { Name = "Hub_Main" } }, GetLocation = function() return { X = 200, Y = 100 } end }
      or { CurrentRun = { CurrentRoom = { Name = "F_Combat01" } }, GetLocation = function() return { X = 200, Y = 100 } end, GetAngle = function() return 0 end }
    local game = {
      SampleIntent = function() return Phi.empty() end,
      UpdateOwnConfig = function() end,
      LocalWeaponFires = function() return nil end,
      HeroId = function() return 40000 end,
      LocalHeroLocation = function() return 200, 100 end,
      LocalHeroFacing = function() return 0 end,
      ApplyOwnHud = function() return nil, 0 end,
    }
    Guest.frame(Guest.new(), {
      g = g, play = play, game = game, gateState = nil,
      modules = { View = View, Own = Own, GuestUi = GuestUi },
      config = cfg, log = { warning = function() end }, puppetReport = function() end,
      gui = { is_open = function() return false end }, generation = 1, now = now,
    })
    return play.own.padPhase, play.predictor ~= nil
  end

  for _, hubLocal in ipairs({ false, true }) do
    for _, mode in ipairs({
      { hubLocal = hubLocal },
      { ai = true, hubLocal = hubLocal },
      { scripted = true, hubLocal = hubLocal },
      { diag = true, hubLocal = hubLocal },
    }) do
      local phase, hasPred = runPredictorCheck(mode)
      assert(phase == "d137-predictor" and hasPred,
        ("all sources must use unified d137-predictor (hubLocal=%s)"):format(tostring(hubLocal)))
    end
  end
end

print("ai_companion: PASS")
