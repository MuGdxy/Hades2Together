-- Players carry their own closure in and out (D088: src/multiplayer/closure.lua,
-- src/hack/closure_link.lua, src/client/closure_file.lua; docs/scale.md §8) on
-- the installed retail scripts: the whole stock script tree
-- (tests/lib/stock_world.lua), retail GameStateInit / RunStateInit and the
-- real seat context with its per-seat personal partitions (hack/seat_personal.lua).
--   luatex --luaonly tests/closure.lua <Content/Scripts> <scratch dir>
-- Every check is pre-state (written directly) -> one action (a closure
-- adopted, a closure made for leaving, a brand-new identity's clone, a file
-- written by the window) -> readback in every seat's context and the file.
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local scratch = assert(arg[2], "pass a scratch directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end

local config = { closureDir = scratch }
local env = setmetatable({ config = config, rom = { game = g, log = { warning = error, info = noop } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local SeatState = env.import("multiplayer/seat_state.lua")
local Closure = env.import("multiplayer/closure.lua")
local Personal = env.import("hack/seat_personal.lua")
local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")
local Link = env.import("hack/closure_link.lua")
local ClosureFile = env.import("client/closure_file.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus" }) do g[name] = noop end
g.wait, g.waitUntil = noop, noop

-- ---- a world: retail GameStateInit, a night, two seat heroes ----------------
g.GameState = {}
g.GameStateInit()
g.InitializeMetaUpgradeState()
g.GameState.Resources.MetaCurrency = 100
g.GameState.Resources.HadesSpearPoints = 0
g.CurrentRun = {}
g.RunStateInit()
g.MapStateInit()
g.MapState.RoomRequiredObjects = g.MapState.RoomRequiredObjects or {}
g.SessionMapStateInit()
g.SessionState = g.SessionState or { MapLoads = 1 }
local host = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
local guest = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
host.ObjectId, guest.ObjectId = 40000, 1000002
g.CurrentRun.Hero = host
g.CurrentRun.CurrentRoom = { Name = "F_Combat01", Encounter = {} }
local run = g.CurrentRun

local s = Ctx.new()
local reg = Hooks.new()
local units = { [2] = guest }
local online = { [1] = true, [2] = true }
local names = { [1] = "Alice", [2] = "Bob" }
local function refresh() Ctx.refresh(s, g, 1, units, online, names) end
Ctx.scoped(Ctx.new(), run, host, g.UpdateHeroTraitDictionary)
Ctx.scoped(Ctx.new(), run, guest, g.UpdateHeroTraitDictionary)
assert(Ctx.setMode(s, g, "on", reg))
refresh()
local hero = { host, guest }
local function as(seat, f, ...) return Ctx.scoped(s, run, hero[seat], f, ...) end
local P = s.personal
local function amount(seat, name) return as(seat, g.GetResourceAmount, name) end

-- The authority's Game: the closure part plus the seat context's write entry.
local session = { role = "serve", slots = { [1] = { name = "Alice" }, [2] = { name = "Bob" } } }
local game = setmetatable({ session = session }, { __index = Link.methods })
function game:SeatContext() return s end
function game:SeatPersonalApply(seat, ops) return Personal.applyOps(P, g, seat, ops) end
SeatState.setMainline({ CerberusBossOutro01 = true })

check("closure document: strip keeps the personal partition only; encode/decode; a changed file is refused", function()
  local personal, dropped = Closure.strip({ Resources = { MetaCurrency = 5, HadesSpearPoints = 9 },
    WorldUpgrades = { WorldUpgradeX = true }, TextLinesRecord = { CerberusBossOutro01 = true, HecateGift01 = true } })
  eq(personal.Resources.MetaCurrency, 5, "personal resource kept")
  eq(personal.Resources.HadesSpearPoints, nil, "story key dropped")
  eq(personal.WorldUpgrades, nil, "world key dropped")
  eq(personal.TextLinesRecord.HecateGift01, true, "personal line kept")
  eq(personal.TextLinesRecord.CerberusBossOutro01, nil, "main story line dropped")
  eq(table.concat(dropped, ","), "Resources.HadesSpearPoints,TextLinesRecord.CerberusBossOutro01,WorldUpgrades", "dropped list")
  local doc = Closure.make("Bob", { Resources = { MetaCurrency = 5 } }, 1)
  local back = assert(Closure.decode(Closure.encode(doc)))
  eq(back.GameState.Resources.MetaCurrency, 5, "round trip"); eq(back.identity, "Bob", "identity")
  local text = Closure.encode(doc):gsub("n:5", "n:6")
  local bad, why = Closure.decode(text)
  eq(bad, nil); eq(why, "digest mismatch", "tampered value")
  eq(select(2, Closure.decode("h2t-graph 2\n1\n")), "not a closure", "another document")
  eq(select(2, Closure.decode((Closure.encode(doc):gsub("^h2t%-graph 2", "h2t-graph 1")))), "old format (h2t-graph 1)", "the format before byte-ordered digests")
  local buf = {}
  local parts = Closure.parts(("x"):rep(100), 30)
  eq(#parts, 4, "parts")
  local whole
  for i, p in ipairs(parts) do whole = Closure.receive(buf, 7, i, #parts, p) end
  eq(whole, ("x"):rep(100), "assembled")
end)

check("the canonical text and digest do not depend on the process locale (strcoll)", function()
  local value = { NPCInteractions = 1, NewKeepsakeItem = 2, a_b = 3, aB = 4, Ab = 5 }
  local c = SeatState.digest(value)
  local before = os.setlocale(nil, "collate")
  local switched
  for _, name in ipairs({ "English_United States.1252", "en_US.UTF-8", "German_Germany.1252", "" }) do
    if os.setlocale(name, "collate") then switched = name; break end
  end
  local other = SeatState.digest(value)
  local caseless = ("NPCInteractions" < "NewKeepsakeItem")
  os.setlocale(before, "collate")
  eq(other, c, "digest under locale " .. tostring(switched) .. " (NPC<New there: " .. tostring(caseless) .. ")")
  assert(SeatState.encode(value):find("s15:NPCInteractions=i1;s15:NewKeepsakeItem", 1, true), "byte order: uppercase before lowercase")
end)

check("join with a closure: the personal record is overwritten, world keys / story keys / main story lines dropped", function()
  refresh()
  as(2, function() g.GameState.Resources.MetaCurrency = 100 end)
  local spear = as(1, function() return g.GameState.Resources.HadesSpearPoints end)
  local worldUpgrades = SeatState.digest(g.GameState.WorldUpgrades)
  local text = Closure.encode({ kind = Closure.KIND, version = Closure.VERSION, identity = "Bob", savedAt = 1,
    GameState = { Resources = { MetaCurrency = 4242, HadesSpearPoints = 9 }, WorldUpgrades = { WorldUpgradeX = true },
      TextLinesRecord = { CerberusBossOutro01 = true, BobOwnLine = true } },
    digest = SeatState.digest({ Resources = { MetaCurrency = 4242, HadesSpearPoints = 9 }, WorldUpgrades = { WorldUpgradeX = true },
      TextLinesRecord = { CerberusBossOutro01 = true, BobOwnLine = true } }) })
  local result = assert(game:AdoptClosure(2, text))
  eq(result.dropped, 3, "three paths dropped"); eq(result.identity, "Bob", "Bob's record")
  eq(amount(2, "MetaCurrency"), 4242, "Bob's wallet from his closure")
  eq(amount(1, "MetaCurrency") ~= 4242, true, "Alice untouched")
  eq(as(2, function() return g.GameState.Resources.HadesSpearPoints end), spear, "the story key is the world's")
  eq(SeatState.digest(g.GameState.WorldUpgrades), worldUpgrades, "world upgrades untouched")
  eq(as(2, function() return g.GameState.TextLinesRecord.CerberusBossOutro01 end), nil, "main story line not written")
  eq(as(2, function() return g.GameState.TextLinesRecord.BobOwnLine end), true, "Bob's own line written")
  eq(as(1, function() return g.GameState.TextLinesRecord.BobOwnLine end), nil, "only Bob's")
  assert(as(2, function() return g.GameState.LastPlayedRandomLines end) ~= nil, "a key the closure does not carry keeps the world's value")
  assert(as(2, function() return g.GameState.WeaponsUnlocked end) ~= nil, "and another")
  local line = game:ClosureLines()[1]
  assert(line:match("^closure seat=2 sent=0 lastSent=none adopted=1 lastAdopt=adopted:Bob<Bob:applied=%d+:refused=0:dropped=3:%x+ dropped=Resources.HadesSpearPoints,TextLinesRecord.CerberusBossOutro01,WorldUpgrades$"), line)
  local refused = game:AdoptClosure(2, "garbage")
  eq(refused, nil, "an unreadable closure is refused")
end)

check("leave: the seat's closure holds its personal partition only, under retail field names", function()
  as(2, function() g.GameState.Resources.MetaCurrency = 555 end)
  local id, parts = game:ClosureParts(2)
  assert(id, parts)
  local doc = assert(Closure.decode(table.concat(parts)))
  eq(doc.identity, "Bob"); eq(doc.GameState.Resources.MetaCurrency, 555, "the wallet now")
  local _, dropped = Closure.strip(doc.GameState)
  eq(#dropped, 0, "nothing in it is world")
  for key in pairs(doc.GameState) do
    local row = SeatState.GAME[key]
    assert(row and SeatState.home(row) == "personal", "personal key " .. tostring(key))
  end
  eq(doc.GameState.Resources.HadesSpearPoints, nil, "no story key")
  assert(doc.GameState.WeaponsUnlocked ~= nil and doc.GameState.WeaponsUnlocked.ToolPickaxe == nil, "weapons without the world tools")
  assert(game:ClosureLines()[1]:match("sent=1 lastSent=%d+:Bob:%d+:%x+"), game:ClosureLines()[1])
end)

check("clone: a brand-new identity copies the player the CLI picked, else a random online one", function()
  as(1, function() g.GameState.Resources.MetaCurrency = 11 end)
  as(2, function() g.GameState.Resources.MetaCurrency = 22 end)
  session.slots[3] = { name = "Carol" }
  eq(game:CloneCommand({ "clone", "Carol", "2" }), "OK clone Carol from=Bob", "picked by seat")
  eq(game:CloneCommand({ "clone", "Dave", "Alice", "req=ab" }), "OK clone Dave from=Alice req=ab", "picked by identity")
  local carol = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon }); carol.ObjectId = 1000003
  Ctx.scoped(Ctx.new(), run, carol, g.UpdateHeroTraitDictionary)
  units[3], online[3], names[3], hero[3] = carol, true, "Carol", carol
  refresh()
  eq(Personal.playerOf(P, "Carol", g).from, "Bob", "Carol copied Bob as picked")
  eq(amount(3, "MetaCurrency"), 22, "Bob's wallet")
  local dave = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon }); dave.ObjectId = 1000004
  Ctx.scoped(Ctx.new(), run, dave, g.UpdateHeroTraitDictionary)
  units[4], online[4], names[4], hero[4] = dave, true, "Dave", dave
  session.slots[4] = { name = "Dave" }
  refresh()
  eq(Personal.playerOf(P, "Dave", g).from, "Alice", "Dave copied Alice as picked")
  eq(game:CloneCommand({ "clone", "Erin", "random" }), "OK clone Erin from=random", "random")
  eq(P.cloneFrom.Erin, nil, "no pick for Erin")
  local usage = game:CloneCommand({ "clone", "Erin" })
  assert(usage:match("^ERR usage"), usage)
  local missing = game:CloneCommand({ "clone", "Erin", "9" })
  assert(missing:match("^ERR seat 9"), missing)
end)

check("window file: written whole, brought once, adopted; a Saved Games path is refused", function()
  local doc = Closure.make("Bob", { Resources = { MetaCurrency = 7 } }, 1)
  local text = Closure.encode(doc)
  local w = assert(ClosureFile.write("Bob", text))
  eq(w.path, scratch .. "\\Bob.h2tclosure", "path"); eq(w.digest, doc.digest, "digest"); eq(w.keys, 1, "keys")
  local brought, back = ClosureFile.pending("Bob")
  eq(brought, text, "pending text"); eq(back.digest, doc.digest, "decoded")
  assert(ClosureFile.adopted("Bob"))
  eq(ClosureFile.pending("Bob"), nil, "not brought again after the authority adopted it")
  local f = io.open(scratch .. "\\Bob.adopted", "rb"); assert(f, "adopted file kept"); f:close()
  eq(ClosureFile.name("A b/c"), "A%20b%2Fc", "file name of an identity")
  eq(select(2, ClosureFile.write("Bob", "junk")), "unreadable", "a write that does not decode")
  -- The loader's rom.path (Hell2Modding lua::path::exists / create_directory) creates a missing folder.
  local sub = scratch .. "\\made"
  env.rom.path = { exists = function(d) return lfs.attributes(d, "mode") == "directory" end,
    create_directory = function(d) return lfs.mkdir(d) == true end }
  config.closureDir = sub
  local made = assert(ClosureFile.write("Bob", text))
  eq(made.dir, "created", "folder created through rom.path"); eq(made.path, sub .. "\\Bob.h2tclosure", "in it")
  eq(assert(ClosureFile.write("Bob", text)).dir, "exists", "then it exists")
  env.rom.path.create_directory = function() return false end
  config.closureDir = sub .. "\\nope"
  local failed, fwhy = ClosureFile.write("Bob", text)
  eq(failed, nil); assert(tostring(fwhy):find("(dir failed:false)", 1, true), fwhy)
  env.rom.path = nil
  config.closureDir = "C:\\Users\\x\\Saved Games\\Hades II"
  local none, why = ClosureFile.write("Bob", text)
  config.closureDir = scratch
  eq(none, nil); assert(tostring(why):match("under Saved Games"), why)
end)

check("window: Play brings the pending closure once after the welcome, marks it adopted on the receipt, writes the one sent on leave, stays away", function()
  local Play = env.import("client/play.lua")
  local doc = Closure.make("Bob", { Resources = { MetaCurrency = 9 } }, 1)
  assert(ClosureFile.write("Bob", Closure.encode(doc)))
  local client = { playerId = 2 }
  function client:sendClosure(text, id) self.sent = (self.sent or 0) + 1; self.text, self.id = text, id; return 1 end
  function client:sendLeave() self.leaveSent = true; return true end
  local play = setmetatable({ config = { playerName = "Bob" }, client = client, connection = "joined" }, Play)
  play:closureStep(1)
  eq(client.sent, 1, "brought"); eq(play.closure.state, "sent"); eq(play.closure.digest, doc.digest)
  play:closureStep(2)
  eq(client.sent, 1, "brought once")
  client.closureAck = { result = "adopted", applied = 1, refused = 0, dropped = 0 }
  play:closureStep(3)
  eq(play.closure.state, "adopted"); eq(ClosureFile.pending("Bob"), nil, "file marked adopted")
  assert(play:leave()); eq(client.leaveSent, true); eq(play.left, true)
  local out = Closure.make("Bob", { Resources = { MetaCurrency = 31 } }, 2)
  client.closureText = Closure.encode(out)
  play:closureStep(4)
  eq(play.closure.state, "written"); eq(play.closure.written.digest, out.digest)
  local _, back = ClosureFile.pending("Bob")
  eq(back.GameState.Resources.MetaCurrency, 31, "the file holds the closure the authority sent")
  eq(select(2, Play.leave(setmetatable({ config = {} }, Play))), "not joined", "leave needs a seat")
  play:rejoin(); eq(play.left, nil, "rejoin clears the leave")
end)

print(("%d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
