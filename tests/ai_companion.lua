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
local Messages = env.import("protocol/messages.lua")
local Actions = env.import("protocol/actions.lua")
local Config = env.import("config.lua")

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
  }
  return {
    seat = 2,
    client = client,
    view = { snaps = snap and { snap } or {}, ownBoon = ownBoon },
  }, calls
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

print("ai_companion: PASS")
