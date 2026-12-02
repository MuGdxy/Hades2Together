-- trio state set|get|apply|dump with the perseat partition (phase 2 item 7;
-- tools/milestone/state.lua sio.partition, src/hack/seat_personal.lua
-- Personal.stateIO): a personal path needs a seat and is written in that
-- seat's partition through the one write entry; a world path is written as
-- before. Installed retail scripts (tests/lib/stock_world.lua).
--   luatex --luaonly tests/state_partition.lua <Content/Scripts>
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end
for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus" }) do g[name] = noop end
local env = setmetatable({ config = {}, rom = { game = g, log = { warning = error, info = noop } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")
local Personal = env.import("hack/seat_personal.lua")
local State = assert(loadfile("tools/milestone/state.lua"))()

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name) else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

g.GameState = {}
g.GameStateInit()
g.CurrentRun = {}
g.RunStateInit()
g.MapStateInit()
g.SessionMapStateInit()
local heroes = {}
for seat = 1, 2 do
  heroes[seat] = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  heroes[seat].ObjectId = 40000 + seat
  Ctx.scoped(Ctx.new(), g.CurrentRun, heroes[seat], g.UpdateHeroTraitDictionary)
end
g.CurrentRun.Hero = heroes[1]
g.CurrentRun.CurrentRoom = { Name = "F_Opening01", Encounter = {} }
local s = Ctx.new("off")
assert(Ctx.setMode(s, g, "on", Hooks.new()))
Ctx.refresh(s, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "A", [2] = "B" })
local P = s.personal
local sio; sio = { partition = Personal.stateIO(P, g, function(seat, ops) return Personal.applyOps(P, g, seat, ops) end),
  readPreset = function() return nil end, writeDump = function(name, text) sio.dumped = text; return true end,
  now = function() return "now" end }

local function cmd(line)
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  return State.command(g, words, sio)
end
local function wallet(seat, name) return Personal.value(P, g, seat, "GameState", "Resources")[name] end

check("a personal path without a seat is refused", function()
  local ok, summary, rows = cmd("set GameState.Resources.MetaCurrency=5")
  eq(ok, false, summary)
  assert(rows[1]:find("needs --seat", 1, true), rows[1])
end)

check("set --seat 2: the write lands in seat 2's partition only (through the write entry)", function()
  local ok, summary = cmd("set seat=2 GameState.Resources.MetaCurrency=5 GameState.PrimaryWeaponName=WeaponAxe")
  eq(ok, true, summary)
  assert(summary:find("personal=2 seat=2", 1, true), summary)
  eq(wallet(2, "MetaCurrency"), 5, "seat 2 wallet")
  eq(wallet(1, "MetaCurrency"), nil, "seat 1 untouched")
  eq(Personal.value(P, g, 2, "GameState", "PrimaryWeaponName"), "WeaponAxe", "seat 2 weapon")
  eq(P.n.applied >= 2, true, "went through applyOps")
end)

check("deeper personal paths rewrite that entry (gift records)", function()
  local ok, summary = cmd("set seat=1 GameState.GiftRecord.NPC_Hecate_01.GiftPoints=2")
  eq(ok, true, summary)
  eq(Personal.value(P, g, 1, "GameState", "GiftRecord").NPC_Hecate_01.GiftPoints, 2, "seat 1 gift record")
  eq((Personal.value(P, g, 2, "GameState", "GiftRecord").NPC_Hecate_01 or {}).GiftPoints, nil, "not seat 2's")
end)

check("a world path is written as before, with or without a seat; a story key is world", function()
  local ok, summary = cmd("set GameState.WorldUpgradesViewed.WorldUpgradeToolsShop=true GameState.WorldUpgradesAdded.WorldUpgradeToolsShop=true GameState.WorldUpgrades.WorldUpgradeToolsShop=true")
  eq(ok, true, summary)
  eq(g.GameState.WorldUpgrades.WorldUpgradeToolsShop, true, "world upgrade")
  ok, summary = cmd("set seat=2 GameState.Resources.HadesSpearPoints=1")
  eq(ok, true, summary)
  eq(Personal.inventory(P, g).HadesSpearPoints, 1, "the story key in the world inventory")
end)

check("get --seat reads that seat's values", function()
  local ok, summary, rows = cmd("get seat=2 GameState.Resources.MetaCurrency GameState.WorldUpgrades.WorldUpgradeToolsShop")
  eq(ok, true, summary)
  eq(rows[1], "GameState.Resources.MetaCurrency=5", "personal")
  eq(rows[2], "GameState.WorldUpgrades.WorldUpgradeToolsShop=true", "world")
  ok, summary, rows = cmd("get seat=1 GameState.Resources.MetaCurrency")
  eq(rows[1], "GameState.Resources.MetaCurrency=nil", "seat 1")
end)

check("dump --seat exports the seat's view", function()
  local ok, summary = cmd("dump p2view seat=2")
  eq(ok, true, summary)
  assert(sio.dumped:find("seat 2: personal values", 1, true), "header")
  assert(sio.dumped:find("MetaCurrency = 5", 1, true), "seat 2 wallet in the dump")
  assert(sio.dumped:find("HadesSpearPoints = 1", 1, true), "the world inventory in the view")
end)

check("without the seat context (no partition): seat= is refused; plain writes as before", function()
  local saved = sio.partition
  sio.partition = nil
  local ok, summary = cmd("set seat=2 GameState.Resources.MetaCurrency=6")
  eq(ok, false, "refused"); assert(summary:find("seat context", 1, true), summary)
  sio.partition = saved
end)

print(("state_partition: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
