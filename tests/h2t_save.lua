-- The authority's own save (D083; src/hack/h2t_save.lua) on the installed
-- retail scripts: written at a retail RequestSave, atomic files with digests,
-- a path under Saved Games refused, restored once per authority start with
-- the world and every player's partition equal to the save.
--   luatex --luaonly tests/h2t_save.lua <Content/Scripts> <scratch dir>
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local dir = assert(arg[2], "pass a scratch directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end
for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus" }) do g[name] = noop end
local config = { h2tSaveDir = dir, h2tSaveEnabled = true, h2tSaveRestore = true }
local env = setmetatable({ config = config, rom = { game = g, log = { warning = error, info = noop } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")
local Personal = env.import("hack/seat_personal.lua")
local Session = env.import("protocol/session.lua")
local Save = env.import("hack/h2t_save.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name) else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

local heroes = {}
local function boot()
  g.GameState = {}
  g.GameStateInit()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  for seat = 1, 2 do
    heroes[seat] = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    heroes[seat].ObjectId = 40000 + seat
    Ctx.scoped(Ctx.new(), g.CurrentRun, heroes[seat], g.UpdateHeroTraitDictionary)
  end
  g.CurrentRun.Hero = heroes[1]
  g.CurrentRun.CurrentRoom = { Name = "F_Combat01", Encounter = {} }
  -- an authority process: a Game with a seat context
  local s = Ctx.new("off")
  local reg = Hooks.new()
  assert(Ctx.setMode(s, g, "on", reg))
  local game = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
  function game:SeatContext() return s end
  function game.refresh()
    game:H2TSaveRestoreOnce()
    Ctx.refresh(s, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  end
  return game, s, reg
end

local game, s, reg = boot()
game.refresh()
local P = s.personal
local function as(seat, f, ...) return Ctx.scoped(s, g.CurrentRun, heroes[seat], f, ...) end

check("no save yet: the first start restores nothing", function()
  eq(game.h2tRestore.result, "none", "restore")
end)

local saved
check("a retail RequestSave writes the save (world, players by identity, night) with digests", function()
  as(1, g.AddResource, "MetaCurrency", 11, "Test")
  as(2, g.AddResource, "MetaCurrency", 22, "Test")
  as(2, function() g.GameState.PrimaryWeaponName = "WeaponAxe" end)
  g.GameState.WorldUpgradesViewed.WorldUpgradeToolsShop = true
  g.GameState.WorldUpgradesAdded.WorldUpgradeToolsShop = true
  g.GameState.WorldUpgrades.WorldUpgradeToolsShop = true
  -- retail's autosave moment, with the authority's hook (as Game:PerseatHooks registers it)
  local retailSaves = 0
  local retail = g.RequestSave
  g.RequestSave = function(...) return game:H2TAutoSave(function() retailSaves = retailSaves + 1 end, ...) end
  g.RequestSave({ StartNextMap = "F_Combat02" })
  g.RequestSave = retail
  eq(retailSaves, 1, "retail's own request still runs")
  eq(game.h2tSaveError, nil, "no error")
  saved = game.h2tSave
  eq(saved.seq, 1, "seq"); eq(saved.map, "F_Combat02", "map")
  local now = game:H2TSaveDigests()
  eq(saved.world, now.world, "saved world digest = the live one")
  eq(saved.live.world, saved.world, "the live-view digest at the save moment = the file's")
  eq(saved.live.players.Bob, saved.digests.players.Bob, "and Bob's")
  eq(saved.digests.players.Alice, now.players.Alice, "Alice")
  eq(saved.digests.players.Bob, now.players.Bob, "Bob")
  eq(g.GameState[Personal.SAVE_KEY], nil, "no namespace left in the live state")
  local f = io.open(dir .. "\\h2tsave.cur", "rb"); assert(f, "file written"); f:close()
  eq(io.open(dir .. "\\h2tsave.tmp", "rb"), nil, "no temporary file left")
  -- a second save keeps the first as .prev
  assert(game:H2TSave("F_Combat02"))
  local p = io.open(dir .. "\\h2tsave.prev", "rb"); assert(p, "previous kept"); p:close()
end)

check("off unless the config turns it on: a harness's own config writes and reads nothing", function()
  local before = game.h2tSave and game.h2tSave.seq
  config.h2tSaveEnabled, config.h2tSaveRestore = nil, nil
  local retail = g.RequestSave
  g.RequestSave = function(...) return game:H2TAutoSave(function() end, ...) end
  g.RequestSave({ StartNextMap = "F_Combat02" })
  g.RequestSave = retail
  eq(game.h2tSave and game.h2tSave.seq, before, "no save written")
  local probe = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
  function probe:SeatContext() return s end
  probe:H2TSaveRestoreOnce()
  eq(probe.h2tRestore, nil, "no restore attempted")
  config.h2tSaveEnabled, config.h2tSaveRestore = true, true
end)

check("a seat nobody has named plays as a placeholder that is not saved or copied from", function()
  -- seat 2 as at an authority start before its player's hello: bound, unnamed
  -- (a named seat stays named, Personal.bind)
  as(1, function() end)
  P.seatId[2] = nil
  as(2, g.AddResource, "MetaCurrency", 5, "Test")
  as(1, function() end)
  assert(P.players.seat2, "the placeholder plays")
  eq(Personal.isPlaceholder(P, "seat2"), true, "placeholder")
  local r = assert(game:H2TSave("F_Combat02"))
  eq(r.digests.players.seat2, nil, "not saved")
  eq(r.live.players.seat2, nil, "not digested")
  eq(r.digests.players.Alice ~= nil and r.digests.players.Bob ~= nil, true, "the named players are")
  -- the hello names seat 2 Carol: a new player copies a named player, never the placeholder
  Ctx.refresh(s, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Carol" })
  as(2, function() end)
  eq(P.players.Carol.from, "Alice", "Carol copies Alice")
  eq(Personal.isPlaceholder(P, "Bob"), false, "a named player is not one")
  -- back to Bob in seat 2 for the restart below
  as(1, function() end)
  P.seatId[2] = "Bob"
end)

check("a path under Saved Games is refused", function()
  eq((Save.pathAllowed("C:\\Users\\someone\\Saved Games\\Hades II\\h2tsave.cur")), false, "Saved Games")
  eq((Save.pathAllowed("C:/Users/someone/saved games/x")), false, "any case, any slash")
  eq((Save.pathAllowed(dir .. "\\h2tsave.cur")), true, "the scratch directory")
  local old = config.h2tSaveDir
  config.h2tSaveDir = "C:\\Users\\someone\\Saved Games\\Hades II"
  local r, why = game:H2TSave("F_Combat02")
  config.h2tSaveDir = old
  eq(r, nil, "refused"); assert(why:find("Saved Games", 1, true), why)
end)

check("a restart: the world and every player's partition come back, digests equal", function()
  local want = game:H2TSaveDigests()
  Ctx.setMode(s, g, "off", reg); Hooks.uninstall(reg, g)
  -- the new authority process boots a fresh world (/DirectLoad)
  local game2, s2, reg2 = boot()
  game2.refresh()
  eq(game2.h2tRestore.result, "restored", "restored: " .. tostring(game2.h2tRestore.reason))
  eq(game2.h2tRestore.world, game2.h2tRestore.digests.world, "the restored world's digest at once = the save's")
  local got = game2:H2TSaveDigests()
  eq(got.world, want.world, "world digest")
  eq(got.players.Alice, want.players.Alice, "Alice digest")
  eq(got.players.Bob, want.players.Bob, "Bob digest")
  eq(g.GameState.WorldUpgrades.WorldUpgradeToolsShop, true, "world upgrade back")
  eq(Personal.value(s2.personal, g, 2, "GameState", "PrimaryWeaponName"), "WeaponAxe", "Bob's weapon")
  eq(g.GameState[Personal.SAVE_KEY], nil, "namespace removed after the restore")
  -- once per process: a later refresh does not restore again
  game2.h2tRestore.result = "checked"
  game2.refresh()
  eq(game2.h2tRestore.result, "checked", "once")
  print("     " .. game2:H2TSaveLine())
  Ctx.setMode(s2, g, "off", reg2); Hooks.uninstall(reg2, g)
end)

check("a damaged newest file: the previous one is used", function()
  local f = assert(io.open(dir .. "\\h2tsave.cur", "wb")); f:write("h2t-graph 1\n1 s:kind s:h2tsave\n"); f:close()
  local game3, s3, reg3 = boot()
  game3.refresh()
  eq(game3.h2tRestore.result, "restored", "restored from prev")
  eq(game3.h2tRestore.from, "prev", "from .prev")
  Ctx.setMode(s3, g, "off", reg3); Hooks.uninstall(reg3, g)
end)

check("a save of the old format (h2t-graph 1, digests in the writer's locale order) is refused as such", function()
  local f = assert(io.open(dir .. "\\h2tsave.prev", "rb")); local text = f:read("*a"); f:close()
  local old = text:gsub("^h2t%-graph 2\n", "h2t-graph 1\n", 1)
  for _, which in ipairs({ "cur", "prev" }) do
    local out = assert(io.open(dir .. "\\h2tsave." .. which, "wb")); out:write(old); out:close()
  end
  local game4, s4, reg4 = boot()
  game4.refresh()
  eq(game4.h2tRestore.result, "none", "nothing restored")
  assert(tostring(game4.h2tRestore.reason):find("cur: old format (h2t-graph 1", 1, true), game4.h2tRestore.reason)
  assert(tostring(game4.h2tRestore.reason):find("prev: old format (h2t-graph 1", 1, true), game4.h2tRestore.reason)
  Ctx.setMode(s4, g, "off", reg4); Hooks.uninstall(reg4, g)
end)

print(("h2t_save: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
