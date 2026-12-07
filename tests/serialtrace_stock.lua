-- The runtime execution trace (D076, tools/testpkg/serialtrace.lua) on the
-- installed retail scripts: Main.lua's scheduler (thread, wait, resume) and
-- the real hack/game.lua with the seat context on, two seats. Checks that
-- actions are seat scopes and their threads, that reads/writes land at the
-- table+key grain with the versions they saw/overwrote across waits, that
-- effect keys of units are traced, that the proxies never outlive a slice,
-- and dumps two traces for tools/research/serialcheck.py (all.py runs it):
--   <tmp>/serialtrace-stock.json   expected: cycle (the interleaved harvest below
--                                  is a lost update: seat 2 writes the plot between
--                                  the harvest's read and its write)
--   <tmp>/serialtrace-fault.json   personal swap off: out_of_bounds_write
--   arg[1] = installed Content/Scripts, arg[2] = output directory
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local outDir = arg[2] or "."
local function noop() end
local function auto()
  return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end, __call = noop })
end
local stock = setmetatable({}, { __index = function(t, key)
  if key:match("^On%u") then return noop end -- engine trigger registration
  if _G[key] ~= nil then return _G[key] end
  if key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
end })
stock._G, stock.Import = stock, noop
stock.Color = setmetatable({}, { __index = function() return {} end })
stock.ToLookup = function(list)
  local lookup = {}
  for _, value in ipairs(list) do lookup[value] = true end
  return lookup
end
stock._istool = function() return false end
stock._isdebug = function() return false end
stock.GetConfigOptionValue = function() return false end
for _, script in ipairs({ "UtilityLogic", "UIData", "InteractLogic", "UILogic", "EffectLogic", "AmmoLogic", "EnemyAILogic",
    "CombatLogic", "CombatPresentation", "PresentationBiomeI", "RoomLogic", "RoomPresentation", "EncounterLogic", "Main" }) do
  local f = assert(io.open(scripts .. "/" .. script .. ".lua", "rb"))
  local src = f:read("a"):gsub("^\239\187\191", "")
  f:close()
  assert(load(src, "=" .. script .. ".lua", "t", stock))()
end

-- The engine: input blocks (for P7), and a record of the hero-facing calls.
local calls = {}
local function record(what) calls[#calls + 1] = what end
local function clearCalls() for i = #calls, 1, -1 do calls[i] = nil end end
local function callsMatching(prefix)
  local out = {}
  for _, c in ipairs(calls) do if c:sub(1, #prefix) == prefix then out[#out + 1] = c end end
  return table.concat(out, " ")
end
local blocks = {}
stock.AddInputBlock = function(args) blocks[args.Name] = true end
stock.RemoveInputBlock = function(args) if args.All then blocks = {} else blocks[args.Name] = nil end end
stock.IsInputAllowed = function() return next(blocks) == nil end
stock.ToggleMove, stock.ToggleControl = noop, noop
stock.SetInvulnerable = function(args) record("inv:" .. tostring(args.Id)) end
stock.SetVulnerable = function(args) record("vul:" .. tostring(args.Id)) end
stock.SetThingProperty = function(args)
  if args.Property == "ImmuneToForce" then record("force:" .. tostring(args.DestinationId) .. "=" .. tostring(args.Value)) end
  if args.Property == "ElapsedTimeMultiplier" then
    record(("time:%s=%s"):format(args.DestinationId and tostring(args.DestinationId) or table.concat(args.DestinationNames or { "all" }, "+"),
      tostring(args.Value)))
  end
end
local function ids(args)
  if args.Ids then
    local list = {}
    for _, id in ipairs(args.Ids) do list[#list + 1] = tostring(id) end
    return table.concat(list, "+")
  end
  return tostring(args.Id)
end
stock.ClearEffect = function(args) record("clear:" .. ids(args) .. ":" .. tostring(args.Name or (args.All and "All"))) end
stock.ApplyEffect = function(args) record("apply:" .. tostring(args.DestinationId) .. ":" .. tostring(args.EffectName)) end
stock.Teleport = function(args)
  record(("tp:%s>%s@%d,%d"):format(tostring(args.Id), tostring(args.DestinationId), args.OffsetX or 0, args.OffsetY or 0))
end
local function notifyRecord(name)
  return function(args)
    local dest = args.DestinationIds and table.concat((function()
      local l = {}
      for _, id in ipairs(args.DestinationIds) do l[#l + 1] = tostring(id) end
      return l
    end)(), "+") or tostring(args.DestinationId)
    record(("%s:%s>%s:%s"):format(name, ids(args), dest, tostring(args.Notify)))
  end
end
for _, name in ipairs({ "NotifyWithinDistance", "NotifyWithinDistanceAny", "NotifyOutsideDistance", "NotifyOutsideDistanceAll" }) do
  stock[name] = notifyRecord(name)
end
stock.GetClosest = function(args) record("closest:" .. tostring(args.Id)); return 900 end
stock.GetDistance = function() return 9999 end
stock.Move = function(args) record("move:" .. tostring(args.Id) .. ">" .. tostring(args.DestinationId) .. "~" .. tostring(args.SuccessDistance)) end
stock.GetUnitDataValue = function() return 540 end
stock.ScreenCenterX, stock.ScreenCenterY, stock.ScreenScaleX, stock.ScreenScaleY = 960, 540, 1, 1
stock.ScreenState = { NativeAspetRatio = true }
stock.WeaponSets = { ExpireProjectileExcludeProjectileNames = {} }
stock.ScreenAnchors = {}
stock.RandomInt = function(a) return a end
stock.RandomFloat = function(a) return a end
stock.RandomChance = function() return false end
stock.GetIds = function() return { 901, 902, 903, 904 } end
stock.SpawnObstacle = function() return 950 end
stock.SpawnUnit = function() return 951 end
stock.DeepCopyTable = function(t) local c = {}; for k, v in pairs(t or {}) do c[k] = v end; return c end
stock.ObstacleData = { PolyphemusBoulder = {} }
stock.SetupObstacle, stock.SetupUnit = noop, noop
stock.CallFunctionName = function(name, ...) local f = name and stock[name]; if type(f) == "function" then return f(...) end end

-- Retail-ready seat heroes (seat_context.lua Ctx.ready).
local function hero(id)
  return { ObjectId = id, Name = "PlayerUnit", Health = 30, MaxHealth = 30, Mana = 50, MaxMana = 100, UntargetableFlags = {}, Traits = {},
    TraitDictionary = {}, HeroTraitValuesCache = {}, InvulnerableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {},
    IncomingDamageModifiers = {}, LastStands = {}, Weapons = { WeaponLob = true }, Ammo = { WeaponLob = 0 } }
end
local host, guest = hero(40000), hero(1000002)
local room = { Name = "Hub_Main", Encounter = { Name = "BossTest", InProgress = true }, ZoomFraction = 1.0, LastStandsUsed = {} }
local run = { Hero = host, CurrentRoom = room, ExpiredKeepsakes = {} }
stock.CurrentRun = run
stock.GameState = { Resources = { MetaCurrency = 10 }, GardenPlots = { [7] = { ObjectId = 7, SeedName = "Seed", ReadyForHarvest = true }, [8] = { SeedName = nil } }, TextLinesRecord = { LineA = true }, Flags = {} }
stock.SessionState = { MapLoads = 1, GameplaySlows = {}, PlayerGameplaySlows = {} }
local function newMap()
  return setmetatable({ RequirementChecksThisFrame = 0, SecondaryEffectsThisFrame = 0, ElapsedTimeMultiplierIgnores = {},
    PlayerControlBlocks = {}, PlayerMoveBlocks = {} }, { __index = function(t, k) local v = {}; rawset(t, k, v); return v end })
end
stock.SessionMapState = newMap()
stock.MapState = { SimSpeedChanges = {}, EquippedWeapons = {}, Flags = { ChronosPolymorph = {} } }
stock.ActiveScreens, stock.ActiveEnemies = {}, {}
stock.GlobalVoiceLines = {}
stock.EncounterData = { BossTest = {} }
stock.RecordEncounterClearStats = noop
stock.GetHeroTrait = function() return nil end
stock.HeroHasTrait = function() return false end
stock.HasHeroTraitValue = function() return false end
stock.GetTotalHeroTraitValue = function() return 0 end
stock.GetHeroTraitValues = function() return {} end
stock.GetMaxAmmo = function() return 3 end
stock.SetThreadWait = function() return false end
stock.Damage = noop -- the seat context install needs the global
stock.IsInvulnerable = function() return false end
stock.DebugPrint = function(args) if os.getenv("H2T_DEBUG") then print("DebugPrint", args and args.Text) end end

local config = { seatContext = "on", exitVoteSeconds = 30 }
local env = setmetatable({ config = config, rom = { game = stock, log = { warning = error, info = noop }, data = {
  h2t_guest_capacity = true, h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
  end,
} } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then
    local file = path:match("^kit/(.*)$") or path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and ("kit/" .. file) or ("src/" .. path), "t", env))()
  end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local Hooks = env.import("hack/hooks.lua")
local Ctx = env.import("hack/seat_context.lua")
local World = env.import("hack/seat_world.lua")
local session = Session.new("serve")
assert(Session.join(session, "Host") == 1)
local Game = env.import("hack/game.lua")
local game = Game.new(session)
assert(Session.join(session, "Guest2", 2))
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
function game:ActiveRoom() return room end
function game:PushInput() return true end
game:Install()
game:RefreshSeatContext()
assert(game:BoundGuestUnit(2) == guest, "fixture: guest not bound")
local s = game:SeatContext()
assert(Ctx.active(s), "fixture: seat context on")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function has(hay, needle, what)
  if not tostring(hay):find(needle, 1, true) then error(("%s: %q not in %s"):format(what, needle, tostring(hay)), 2) end
end
local function hasNot(hay, needle, what)
  if tostring(hay):find(needle, 1, true) then error(("%s: %q in %s"):format(what, needle, tostring(hay)), 2) end
end

local function frame(dt)
  local t = (stock._worldTime or 0) + (dt or 1 / 30)
  stock.update(t, t)
  game:RefreshSeatContext()
end
local function frames(seconds) for _ = 1, math.ceil(seconds * 30) do frame() end end

-- ---------------------------------------------------------------- the recorder
local ST = env.import("test/serialtrace.lua")
for name, method in pairs(ST.methods) do Game[name] = method end
local console = { session = session }
local handlers = { game = game }
local function cmd(line)
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  local reply = ST.console(console, words, handlers)
  assert(reply:sub(1, 2) == "OK", reply)
  return reply
end
-- In the game `next` is a global of the game's own table (rom.game): live run 4 lost it.
rawset(stock, "next", next)
local realGS, realRun, realNext = stock.GameState, stock.CurrentRun, rawget(stock, "next")
local enemy = { ObjectId = 500, Name = "Brawler", ActiveEffects = {}, Health = 100 }
stock.ActiveEnemies[500] = enemy
local P = s.personal
local Personal = env.import("hack/seat_personal.lua")

local function actionsNamed(T, pattern)
  local out = {}
  for _, a in ipairs(T.actions) do if a.name:match(pattern) then out[#out + 1] = a end end
  return out
end
local function item(set, tbl, key)
  for _, it in pairs(set) do if it.table == tbl and it.key == tostring(key) then return it end end
end
local function clean()
  eq(stock.GameState, realGS, "GameState real outside slices")
  eq(stock.CurrentRun, realRun, "CurrentRun real outside slices")
  eq(rawget(stock, "next"), realNext, "next restored"); assert(realNext ~= nil, "next present")
  eq(getmetatable(enemy.ActiveEffects), nil, "enemy effects refilled")
  eq(getmetatable(realGS), nil, "GameState refilled"); eq(getmetatable(realRun), nil, "CurrentRun refilled")
  eq(getmetatable(realGS.GardenPlots), nil, "first-level table refilled")
  eq(rawget(realGS, "Resources") ~= nil, true, "entries back in the real table")
  eq(game:SerialTrace().open, nil, "no slice open")
end

-- named retail-style functions in the retail environment (the trace names actions by their global)
assert(load([[
function H2TTestFlag(name) GameState.Flags[name] = true; return GameState.Resources.MetaCurrency end
function H2TTestHarvest(plot)
  local ready = plot.ReadyForHarvest
  wait(0.5)
  plot.SeedName, plot.ReadyForHarvest = nil, nil
  GameState.Resources.MetaCurrency = GameState.Resources.MetaCurrency + 1
  return ready
end
function H2TTestTouchPlot(id) GameState.GardenPlots[id].Other = 1 end
function H2TTestVulnerable() ActiveEnemies[500].ActiveEffects.Vulnerable = 1 end
function H2TTestHit()
  local e = ActiveEnemies[500]
  local mult = e.ActiveEffects.Vulnerable and 1.5 or 1
  e.Health = e.Health - 10 * mult
end
function H2TTestLines()
  local n = 0
  for _ in pairs(GameState.TextLinesRecord) do n = n + 1 end
  return n
end
function H2TTestParent()
  GameState.Flags.parent = true
  thread(function() wait(0.2); GameState.Flags.child = true end)
end
function H2TTestSpend() GameState.Resources.MetaCurrency = GameState.Resources.MetaCurrency - 3 end
function H2TTestReadA() return GameState.Flags.a end
function H2TTestOnHit(triggerArgs) triggerArgs.AttackerName = "Brawler"; return GameState.Resources.MetaCurrency end
function H2TTestNothing() return 1 end
function H2TTestHooked(name) GameState.Flags[name] = true end
-- an enemy AI task of seat 2 that retargets seat 1 (P5, hack/aggro.lua) and starts a
-- thread in the same slice that writes a personal key (retail PlayVoiceLines: SpeechRecord)
function H2TTestRetargetAI(retarget)
  wait(0.05)
  retarget()
  thread(function() GameState.Resources.MetaCurrency = (GameState.Resources.MetaCurrency or 0) + 100 end)
end
function H2TTestAppendRoom() table.insert(CurrentRun.RoomHistory, { Name = "B" }) end
function H2TTestIdentity() return CurrentRun, GameState, GameState.GardenPlots, CurrentRun == H2TKeptRun end
]], "=serialtrace_fixture.lua", "t", stock))()

test("identity: inside an action the traced tables are the real objects (live run 3: a proxy kept by H2T unbound seat 2)", function()
  cmd("serialtrace on run=identity")
  stock.H2TKeptRun = realRun
  local run, gs, plots, same = game:InSeatContext(1, stock.H2TTestIdentity)
  eq(run, realRun, "CurrentRun"); eq(gs, realGS, "GameState"); eq(plots, realGS.GardenPlots, "GameState.GardenPlots")
  eq(same, true, "== inside the slice")
  local a = game:SerialTrace().actions[1]
  eq(item(a.reads, "GameState.GardenPlots", "*"), nil, "navigating a first-level table reads none of its keys")
  cmd("serialtrace off")
  clean()
end)

test("on: hooks installed, proxies only inside slices", function()
  cmd("serialtrace on run=stock")
  eq(game:SerialTrace().on, true, "on")
  clean()
end)

test("a synchronous seat scope is one action: seat, write at table+key, personal read with its owner", function()
  local attach = P.n.attach
  local got = game:InSeatContext(2, stock.H2TTestFlag, "a")
  eq(got, 10, "retail result through the proxies")
  clean()
  eq(P.n.attach, attach, "Personal.attach saw the real GameState (no reset)")
  local a = actionsNamed(game:SerialTrace(), "^H2TTestFlag$")[1]
  assert(a, "action recorded")
  eq(a.seat, 2, "seat")
  local w = item(a.writes, "GameState.Flags", "a")
  assert(w, "write GameState.Flags a")
  eq(w.base, "init", "first version"); eq(w.new, true, "new value")
  local r = item(a.reads, "GameState.Resources", "MetaCurrency")
  assert(r, "read of the wallet")
  eq(r.part, "personal", "wallet personal"); eq(r.owner, a.owner, "owner = the seat whose partition is in")
  eq(a.owner, 2, "owner: seat 2's partition was in during the action")
  eq(a.pos, 1, "first commit position")
end)

test("a thread action across a wait: plot argument indexed, interleaved writer is the base", function()
  local T = game:SerialTrace()
  game:ThreadInSeatContext(1, stock.H2TTestHarvest, realGS.GardenPlots[7])
  clean()
  game:InSeatContext(2, stock.H2TTestTouchPlot, 7) -- between the harvest's slices
  frames(1)
  clean()
  local h = actionsNamed(T, "^H2TTestHarvest$")[1]
  local t = actionsNamed(T, "^H2TTestTouchPlot$")[1]
  assert(h and t, "both recorded")
  eq(#actionsNamed(T, "^H2TTestHarvest$"), 1, "the scope's thread is one action, not a second task action")
  eq(h.seat, 1, "harvest seat")
  local r = item(h.reads, "GameState.GardenPlots", 7)
  assert(r, "the plot argument is a read of GardenPlots 7")
  eq(r.saw, "init", "harvest read the initial plot")
  local w = item(h.writes, "GameState.GardenPlots", 7)
  assert(w, "the plot write found by the first-touch copy")
  eq(w.base, "authority#" .. t.id, "the harvest overwrote the interleaved write")
  eq(realGS.GardenPlots[7].SeedName, nil, "retail write landed")
  assert(item(h.writes, "GameState.Resources", "MetaCurrency"), "wallet write in the later slice")
end)

test("effect keys: an enemy's ActiveEffects written by seat 1, read by seat 2 (fence)", function()
  local T = game:SerialTrace()
  game:InSeatContext(1, stock.H2TTestVulnerable)
  game:InSeatContext(2, stock.H2TTestHit)
  clean()
  eq(enemy.Health, 85, "retail read the effect")
  local v = actionsNamed(T, "^H2TTestVulnerable$")[1]
  local hit = actionsNamed(T, "^H2TTestHit$")[1]
  local w = item(v.writes, "Unit.Brawler#500.ActiveEffects", "Vulnerable")
  assert(w, "effect write")
  eq(w.kind, "effect", "kind"); eq(w.part, "world", "another unit: world")
  local r = item(hit.reads, "Unit.Brawler#500.ActiveEffects", "Vulnerable")
  assert(r, "effect read")
  eq(r.saw, "authority#" .. v.id, "seat 2 saw seat 1's write")
end)

test("pairs over a hash table is a whole-table read at a commit position", function()
  local T = game:SerialTrace()
  eq(game:InSeatContext(1, stock.H2TTestLines), 1, "retail pairs through the proxy")
  local a = actionsNamed(T, "^H2TTestLines$")[1]
  local r = item(a.reads, "GameState.TextLinesRecord", "*")
  assert(r, "star read")
  assert(r.saw:match("^pos:%d+$"), "position ref " .. tostring(r.saw))
end)

test("a thread started inside an action belongs to it (its later slice too)", function()
  local T = game:SerialTrace()
  local before = #T.actions
  game:InSeatContext(2, stock.H2TTestParent)
  frames(0.5)
  clean()
  local a = actionsNamed(T, "^H2TTestParent$")[1]
  assert(item(a.writes, "GameState.Flags", "parent"), "parent write")
  assert(item(a.writes, "GameState.Flags", "child"), "child write after its wait")
  eq(#T.actions, before + 1, "the child is no action of its own")
end)

test("a value changed by untraced code is an ext version", function()
  local T = game:SerialTrace()
  realGS.Flags.a = "changed outside"
  game:InSeatContext(1, stock.H2TTestReadA)
  local b = actionsNamed(T, "^H2TTestReadA$")[1]
  local r = item(b.reads, "GameState.Flags", "a")
  assert(r and r.saw:match("^ext:%d+$"), "ext version, got " .. tostring(r and r.saw))
end)

test("a task started at the top level runs in the representative seat's context: a task action", function()
  local T = game:SerialTrace()
  stock.thread(stock.H2TTestFlag, "task")
  clean()
  local a = actionsNamed(T, "^H2TTestFlag$")
  a = a[#a]
  eq(a.task, true, "task action")
  eq(a.where, "task:thread", "started by thread()")
  eq(a.seat, s.stockSeat or 1, "the representative seat")
  assert(item(a.writes, "GameState.Flags", "task"), "its write")
end)

test("pause: an action begun before the pause still closes its slices at its waits (live run 2 stopped the game)", function()
  local T = game:SerialTrace()
  local before = #T.actions
  game:ThreadInSeatContext(1, stock.H2TTestHarvest, realGS.GardenPlots[8])
  cmd("serialtrace pause")
  clean()
  game:InSeatContext(2, stock.H2TTestFlag, "paused") -- not recorded
  frames(1)
  clean()
  cmd("serialtrace resume")
  eq(#T.actions, before + 1, "only the harvest begun before the pause")
  eq(T.stats.stale, 0, "no stale slice")
  game:InSeatContext(2, stock.H2TTestFlag, "resumed")
  eq(#T.actions, before + 2, "recording again")
  clean()
end)

local function dump(name)
  local path = outDir .. "/" .. name
  local reply = cmd("serialtrace dump " .. path)
  has(reply, "path=" .. path, "dump path")
  local f = assert(io.open(path, "r"))
  local text = f:read("a")
  f:close()
  has(text, '"format":"h2t-serialtrace"', "format")
  return text
end

test("dump: the trace", function()
  local text = dump("serialtrace-stock.json")
  has(text, '"name":"H2TTestHarvest"', "harvest in the dump")
  has(text, '"saw":"authority#', "versions")
  cmd("serialtrace off")
  clean()
end)

test("a list (RoomHistory) is a whole key: an append is a write of it, its rooms are not encoded", function()
  cmd("serialtrace on run=list")
  realRun.RoomHistory = { { Name = "A" } }
  game:InSeatContext(1, stock.H2TTestAppendRoom)
  clean()
  eq(#realRun.RoomHistory, 2, "retail table.insert on the real list")
  local a = game:SerialTrace().actions[1]
  assert(item(a.writes, "CurrentRun.RoomHistory", "*"), "the append is a write of the whole list")
  cmd("serialtrace off")
end)

test("an engine trigger's triggerArgs are event parameters, not an incomplete read set", function()
  cmd("serialtrace on run=event")
  local engineDispatch = stock.dispatch
  engineDispatch(stock.H2TTestOnHit, { Victim = guest, AttackerTable = enemy })
  clean()
  local T = game:SerialTrace()
  local a = T.actions[#T.actions]
  eq(a and a.name, "H2TTestOnHit", "the trigger task is an action")
  eq(a.partial.args, nil, "its written triggerArgs are not a blind spot")
  eq(T.stats.eventArgs >= 1, true, "counted as event parameters")
  -- a table argument that is no event's and not in the partition still is one
  stock.H2TTestTouchArg = function(t) t.x = 1 end
  game:InSeatContext(1, stock.H2TTestTouchArg, { y = 1 })
  eq(T.actions[#T.actions].partial.args, true, "an unknown table written by the action")
  cmd("serialtrace off")
end)

test("actions that touch nothing take no room under the cap and are not dumped (live hub run 1: 2010 per-frame tasks)", function()
  cmd("serialtrace on run=empty cap=1")
  for _ = 1, 5 do game:InSeatContext(1, stock.H2TTestNothing) end
  game:InSeatContext(2, stock.H2TTestFlag, "afterEmpty")
  local T = game:SerialTrace()
  eq(next(T.truncated), nil, "nothing truncated")
  local doc = ST.document(T)
  eq(#doc.actions, 1, "only the action that read and wrote")
  eq(doc.emptyActions, 5, "the empty ones counted")
  game:InSeatContext(2, stock.H2TTestFlag, "overCap")
  eq(T.truncated.Hub_Main, 1, "the cap counts the non-empty actions")
  cmd("serialtrace off")
end)

test("a function whose last 50 actions touched nothing is not traced any more (live hub run 2: OnSpawn floods)", function()
  cmd("serialtrace on run=quiet")
  local T = game:SerialTrace()
  for _ = 1, 60 do game:InSeatContext(1, stock.H2TTestNothing) end
  eq(T.quiet.H2TTestNothing, true, "quiet")
  eq(T.stats.quiet, 10, "the 10 after the 50th skipped")
  game:InSeatContext(1, stock.H2TTestFlag, "notQuiet")
  eq(T.actions[#T.actions].name, "H2TTestFlag", "other functions still traced")
  cmd("serialtrace off")
end)

local function wallet(seat) return (Personal.value(P, stock, seat, "GameState", "Resources") or {}).MetaCurrency end
test("seat context: a retarget switches the personal partition with the hero (L2 trace: seat 1's task wrote seat 2's records)", function()
  local w1, w2 = wallet(1), wallet(2)
  game:ThreadInSeatContext(2, stock.H2TTestRetargetAI, function() assert(Ctx.retask(s, stock, game:SeatHero(1)), "retask") end)
  frames(0.5)
  eq(wallet(1), w1 + 100, "the child task wrote the new target's (seat 1's) wallet")
  eq(wallet(2), w2, "seat 2's wallet unchanged")
  eq(s.n.foreignWrite or 0, 0, "no foreign write")
end)

test("trace check: the same retarget recorded and checked has no out-of-bounds write", function()
  -- as live: the AI task runs untraced; the thread it starts after the retarget is a task action of its own
  game:ThreadInSeatContext(2, stock.H2TTestRetargetAI, function() assert(Ctx.retask(s, stock, game:SeatHero(1)), "retask") end)
  cmd("serialtrace on run=retask")
  frames(0.5)
  dump("serialtrace-retask.json") -- before the asserts: all.py's serialcheck reads it either way
  local doc = ST.document(game:SerialTrace())
  local found
  for _, a in ipairs(doc.actions) do
    for _, w in ipairs(a.writes) do
      if w.table == "GameState.Resources" and w.key == "MetaCurrency" then
        found = true
        eq(w.owner, a.seat, "the personal key written is the acting seat's (owner " .. tostring(w.owner) .. ", seat " .. tostring(a.seat) .. ")")
      end
    end
  end
  assert(found, "the child's wallet write is in the trace")
  cmd("serialtrace off")
end)

test("a hook chain's nextFn handed to a seat scope is named by the retail original (story's flashback hooks)", function()
  local Hooks = env.import("hack/hooks.lua")
  Hooks.set(game:Hooks(), stock, "H2TTestHooked", "test.alias", function(nextFn, ...)
    return game:InSeatContext(2, nextFn, ...)
  end)
  cmd("serialtrace on run=hookalias")
  stock.H2TTestHooked("viaHook")
  local T = game:SerialTrace()
  local a = T.actions[#T.actions]
  eq(a and a.name, "H2TTestHooked", "the action is the retail function, not the chain's closure")
  eq(a.seat, 2, "in the hook's seat")
  cmd("serialtrace off")
  Hooks.remove(game:Hooks(), stock, "H2TTestHooked", "test.alias")
end)

test("off while an action's task is waiting: nothing is hollowed or left open afterwards (live run 5)", function()
  cmd("serialtrace on run=offwait")
  realGS.GardenPlots[8] = { SeedName = "Seed", ReadyForHarvest = true }
  game:ThreadInSeatContext(1, stock.H2TTestHarvest, realGS.GardenPlots[8])
  game:ThreadInSeatContext(2, stock.H2TTestParent)
  cmd("serialtrace off")
  frames(1)
  clean()
  eq(realGS.GardenPlots[8].SeedName, nil, "the task finished on the real tables")
  eq(realGS.Flags.child, true, "the child thread ran")
end)

test("fault personal: seat 2's spend writes the partition GameState holds (another seat's)", function()
  cmd("serialtrace on run=fault")
  game:InSeatContext(1, stock.H2TTestFlag, "warm") -- the partition of seat 1 is in
  cmd("serialtrace fault personal on")
  game:InSeatContext(2, stock.H2TTestSpend)
  cmd("serialtrace fault personal off")
  local a = actionsNamed(game:SerialTrace(), "^H2TTestSpend$")[1]
  eq(a.seat, 2, "seat 2")
  local w = item(a.writes, "GameState.Resources", "MetaCurrency")
  assert(w, "wallet write")
  eq(w.owner, 1, "the partition written is seat 1's")
  dump("serialtrace-fault.json")
  cmd("serialtrace off")
  clean()
end)

print(("%d passed, %d failed"):format(passed, failures))
os.exit(failures == 0 and 0 or 1)
