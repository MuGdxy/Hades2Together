-- World events on every seat (D081; combat-risk M3/M5/M6, bossmp:
-- hack/seat_world.lua, seat_context world tasks) on the installed retail
-- scripts: Main.lua's scheduler, CombatPresentation.lua
-- GenericBossKillPresentation (O1), PresentationBiomeI.lua
-- ChronosPhaseTransition (L1 offline), PresentationBiomeQ.lua
-- TyphonFakeDeathTransition's capture challenge (EncounterLogic.lua
-- TrackChronosPolymorphChallengeProgressReal, O3/D081-1), EnemyAILogic.lua
-- FogAI (R4/D081-2), RoomLogic.lua PolyphemusBoulderManager (O2/R9),
-- EncounterLogic.lua WaitForWithinDistance (R11). The engine is a fixture
-- that records the calls H2T hands it (flags, effects, teleports,
-- notifications). H2T is the real hack/game.lua with the seat context on.
--   arg[1] = installed Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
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
stock.Destroy = function() end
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
local room = { Name = "I_Boss01", Encounter = { Name = "BossTest", InProgress = true }, ZoomFraction = 1.0, LastStandsUsed = {} }
local run = { Hero = host, CurrentRoom = room, ExpiredKeepsakes = {} }
stock.CurrentRun = run
stock.GameState = {}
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
local function seatTask(seat, fn, ...)
  local args = table.pack(...)
  Ctx.scoped(s, run, game:SeatHero(seat), stock.thread, function() fn(table.unpack(args, 1, args.n)) end)
end
-- A top-level world task (no subject): what an engine trigger without a
-- seat, or a room/encounter thread, is.
local function worldTask(fn, ...) stock.thread(fn, ...) end
local function counter(key) return game:SeatWorldState().n[key] or 0 end
local function ctxCounter(key) return s.n[key] or 0 end
local function reset()
  clearCalls()
  for _, h in ipairs({ host, guest }) do h.InvulnerableFlags, h.ImmuneToForceFlags, h.Health, h.IsDead = {}, {}, 30, nil end
  host.Ammo.WeaponLob, guest.Ammo.WeaponLob = 0, 0
  local st = game:SeatBlockState()
  st.seats, st.all = {}, {}
  blocks = {}
  game:RefreshSeatContext()
end

test("hooks: one layer for every fanned primitive and notification, owner seatWorld", function()
  for _, name in ipairs({ "SetPlayerInvulnerable", "SetPlayerVulnerable", "AddPlayerImmuneToForce", "RemovePlayerImmuneToForce",
      "ClearEffect", "ApplyEffect", "Teleport", "MoveHeroToRoomPosition", "ReloadAmmo", "NotifyWithinDistance",
      "NotifyWithinDistanceAny", "NotifyOutsideDistance", "NotifyOutsideDistanceAll" }) do
    eq(Hooks.depth(game:Hooks(), stock, name), 1, name .. " one layer")
    eq(table.concat(Hooks.chain(game:Hooks(), name), ","), "seatWorld", name .. " chain")
  end
end)

test("outside an all-seats entry nothing fans out (a seat's own invulnerability stays its own)", function()
  reset()
  seatTask(2, stock.SetPlayerInvulnerable, "Dash")
  eq(guest.InvulnerableFlags.Dash, true, "seat 2"); eq(host.InvulnerableFlags.Dash, nil, "seat 1 untouched")
  eq(callsMatching("inv:"), "inv:1000002", "one engine call")
end)

test("O1 retail GenericBossKillPresentation (killer seat 2) inside all-seats scope: every seat invulnerable, cleared, released", function()
  reset()
  local boss = { ObjectId = 700, Name = "Polyphemus", AIThreadName = "AI700", DeathPanSettings = {} }
  seatTask(2, game.SeatBlockNamedEntry, game, "BossKill", stock.GenericBossKillPresentation, boss, {})
  eq(guest.InvulnerableFlags.GenericBossKillPresentation, true, "killer invulnerable")
  eq(host.InvulnerableFlags.GenericBossKillPresentation, true, "other seat invulnerable (D081-3)")
  has(callsMatching("clear:"), "clear:700+1000002:All", "retail clear of victim + killer")
  has(callsMatching("clear:"), "clear:40000:All", "the other seat's effects cleared")
  for _ = 1, 30 * 30 do frame(); if not next(guest.InvulnerableFlags) and not next(host.InvulnerableFlags) then break end end
  eq(guest.InvulnerableFlags.GenericBossKillPresentation, nil, "killer released")
  eq(host.InvulnerableFlags.GenericBossKillPresentation, nil, "other seat released")
  has(callsMatching("vul:"), "vul:40000", "the engine made seat 1 vulnerable again")
  eq(counter("fan:SetPlayerInvulnerable") >= 1 and counter("fan:SetPlayerVulnerable") >= 1, true, "counted")
end)

test("L1 offline: retail ChronosPhaseTransition 1->2 inside all-seats scope moves every seat to the new arena", function()
  reset()
  guest.Ammo.WeaponLob, host.Ammo.WeaponLob = 0, 0
  local boss = { ObjectId = 800, Name = "Chronos", AIThreadName = "AI800", CurrentPhase = 1, BossPhaseChangeTextLineSets = {},
    HitShields = 0, MaxHealth = 20000, Health = 0 }
  stock.ActiveEnemies[800] = boss
  seatTask(2, game.SeatBlockNamedEntry, game, "RoomTransition", stock.ChronosPhaseTransition, boss, run, {})
  eq(guest.InvulnerableFlags.ChronosPhaseTransition, true, "target seat invulnerable")
  eq(host.InvulnerableFlags.ChronosPhaseTransition, true, "other seat invulnerable")
  for _ = 1, 15 * 30 do frame(); if boss.CurrentPhase == 2 and not next(guest.InvulnerableFlags) then break end end
  local tps = callsMatching("tp:")
  has(tps, "tp:1000002>645921@0,0", "retail teleport of the target seat")
  local tx, ty = tps:match("tp:40000>645921@(%-?%d+),(%-?%d+)")
  eq(tx ~= nil and ty ~= nil, true, "the other seat teleported beside 645921: " .. tps)
  local sep = math.sqrt((tonumber(tx) or 0) ^ 2 + (tonumber(ty) or 0) ^ 2)
  eq(sep >= 80, true, ("other seat scattered away from landing point (sep=%.1f): %s"):format(sep, tps))
  has(callsMatching("clear:"), "clear:40000:Inked", "Inked cleared on the other seat too")
  eq(guest.Ammo.WeaponLob, 3, "target seat's lob reloaded"); eq(host.Ammo.WeaponLob, 3, "other seat's lob reloaded")
  eq(host.InvulnerableFlags.ChronosPhaseTransition, nil, "released"); eq(guest.InvulnerableFlags.ChronosPhaseTransition, nil, "released")
  stock.ActiveEnemies[800] = nil
end)

test("an enemy AI started inside an all-seats entry (retail BossIntro -> SetupAI) is not inside it (live run 1, L2)", function()
  reset()
  local boss = { ObjectId = 840, Name = "Polyphemus", AIThreadName = "AI840" }
  local seen = {}
  stock.ProbeStagedAI = function() seen.staged = game:SeatBlockInAll(); stock.wait(30) end
  stock.ProbeAI = function(enemy)
    seen.inAll = game:SeatBlockInAll()
    stock.wait(0.1)
    seen.later = game:SeatBlockInAll()
    stock.SetPlayerInvulnerable("Grab") -- as the AI aiming at seat 1 (its context here)
  end
  local function intro()
    stock.thread(function() stock.thread(stock.SetAI, "ProbeAI", boss) end) -- SetupBoss/SetupAI
    -- a staged guardian: retail SetupAI starts thread(StagedAI, enemy) (live run 5: Polyphemus)
    local staged = { ObjectId = 841, Name = "Staged", AIThreadName = "AI841", AIStages = { { RandomAIFunctionNames = { "ProbeStagedAI" } } } }
    stock.ActiveEnemies[841] = staged
    stock.GetRandomValue = function(list) return type(list) == "table" and list[1] or nil end
    stock.GetRandomArrayValue = stock.GetRandomValue
    stock.thread(function() stock.SetupAI(staged) end)
    stock.thread(function() seen.presentation = game:SeatBlockInAll() end)
  end
  Ctx.scoped(s, run, host, game.SeatBlockNamedEntry, game, "entry", intro)
  frames(0.2)
  eq(seen.presentation, true, "a presentation thread of the entry is inside it")
  eq(seen.inAll, false, "the AI task is not"); eq(seen.later, false, "nor after its wait")
  eq(guest.InvulnerableFlags.Grab, nil, "nothing fanned out from the AI task")
  eq(seen.staged, false, "a staged guardian's AI task (thread(StagedAI)) is not inside either")
  stock.ActiveEnemies[841] = nil
  stock.ProbeAI, stock.ProbeStagedAI = nil, nil
end)

test("D081-1 ApplyEffect on the hero inside an all-seats entry (Typhon's fake death polymorph) reaches every seat", function()
  reset()
  local function polymorph()
    stock.ApplyEffect({ DestinationId = stock.CurrentRun.Hero.ObjectId, Id = 801, EffectName = "ChronosPolymorphStun" })
  end
  Ctx.scoped(s, run, guest, game.SeatBlockNamedEntry, game, "entry", polymorph)
  eq(callsMatching("apply:"), "apply:1000002:ChronosPolymorphStun apply:40000:ChronosPolymorphStun", "both seats")
  clearCalls()
  Ctx.scoped(s, run, guest, polymorph)
  eq(callsMatching("apply:"), "apply:1000002:ChronosPolymorphStun", "outside an entry: the target only")
end)

test("MoveHeroToRoomPosition inside an all-seats entry: one mover per seat, each in its own context", function()
  reset()
  local function entry() stock.thread(stock.MoveHeroToRoomPosition, { DestinationId = 50059, SkipInputBlock = true }) end
  Ctx.scoped(s, run, guest, game.SeatBlockNamedEntry, game, "entry", entry)
  local moves = callsMatching("move:")
  has(moves, "move:1000002>50059~32", "retail mover (seat 2)")
  has(moves, "move:40000>50059~32", "seat 1 moves in its own context (D123 SeatNavMove)")
  -- each mover waits on its own arrival, not widened
  local notes = callsMatching("NotifyWithinDistance")
  has(notes, "NotifyWithinDistance:1000002>50059", "seat 2 waits for itself")
  has(notes, "NotifyWithinDistance:40000>50059", "seat 1 waits for itself")
  hasNot(notes, "Any", "a mover's notification is not widened")
  frames(6)
end)

test("M3 R4 retail FogAI in a world task: in fog = any seat comes in, out = every seat out", function()
  reset()
  local fog = { ObjectId = 910, Name = "FogEmitter", AIThreadName = "AI910", DefaultAIData = { FogRadius = 500, FogRadiusBuffer = 20 } }
  stock.ActiveEnemies[910] = fog
  stock.IsAIActive = function() return true end
  worldTask(stock.SetAI, "FogAI", fog)
  if os.getenv("H2T_DEBUG") then print(table.concat(calls, " ")) end
  -- GetDistance says far: outside the fog, waits for a seat to come in.
  eq(callsMatching("NotifyWithinDistance"), "NotifyWithinDistanceAny:910>40000+1000002:WithinFogDistance910", "within -> Any over both seats")
  clearCalls()
  stock.notify("WithinFogDistance910")
  frame()
  eq(callsMatching("NotifyOutside"), "NotifyOutsideDistanceAll:910>40000+1000002:OutsideFogDistance910", "outside -> All over both seats")
  eq(counter("notifyAny") >= 1 and counter("notifyAll") >= 1, true, "counted")
  stock.ActiveEnemies[910] = nil
  stock.IsAIActive = nil
end)

test("M3 an AI task that chose its target keeps the target only", function()
  reset()
  -- an AI task aiming at seat 2 (P5 retask) asks about its target
  seatTask(2, stock.NotifyWithinDistance, { Id = 911, DestinationId = guest.ObjectId, Distance = 300, Notify = "N911" })
  eq(callsMatching("Notify"), "NotifyWithinDistance:911>1000002:N911", "subject task unchanged")
end)

test("M3 R11 retail WaitForWithinDistance (encounter thread): seat 2 alone can trigger it", function()
  reset()
  worldTask(stock.WaitForWithinDistance, { Name = "Enc" }, { DestinationId = 920, Distance = 400 })
  eq(callsMatching("Notify"), "NotifyWithinDistanceAny:920>40000+1000002:EncWithinDistanceOf920", "the seats on the destination side")
end)

test("M3 NotifyOutsideDistanceAll keeps a non-nil Id (H_GhostWall 1-id DestinationIds swaps; group/multi skips widening)", function()
  reset()
  -- RoomLogic.lua:4705 CheckDistanceTriggerThread passes DestinationIds = { triggerSource.ObjectId }
  worldTask(stock.NotifyOutsideDistanceAll, { Id = host.ObjectId, DestinationIds = { 712345 }, Distance = 660, Notify = "GhostWallOut" })
  eq(callsMatching("Notify"), "NotifyOutsideDistanceAll:712345>40000+1000002:GhostWallOut", "1-id DestinationIds swaps into Id")
  clearCalls()
  -- Group name or multi-id DestinationIds cannot swap into a single Id: leave Id intact rather than stripping Id to nil
  worldTask(stock.NotifyOutsideDistanceAll, { Id = host.ObjectId, DestinationNames = "OverlookOut", DestinationIds = { 901, 902 }, Distance = 300, Notify = "OverlookOut" })
  eq(callsMatching("Notify"), "NotifyOutsideDistanceAll:40000>901+902:OverlookOut", "group/multi keeps valid Id")
  clearCalls()
  -- Destroying/killing a unit with an active widened NotifyOutsideDistanceAll cancels the notify first
  local cancelled = {}
  local prevCancel = stock.CancelNotify
  stock.CancelNotify = function(a) cancelled[#cancelled + 1] = a and a.Name end
  worldTask(stock.NotifyOutsideDistance, { Id = 910, DestinationId = host.ObjectId, Distance = 500, Notify = "OutsideFogDistance910" })
  stock.Destroy({ Id = 910 })
  stock.CancelNotify = prevCancel
  eq(cancelled[1], "OutsideFogDistance910", "Destroy cancels pending widened NotifyOutsideDistanceAll before freeing Thing")
end)

test("D081-1 capture point inside the fake death entry: progress while any seat is in, the challenge thread in seat 2's AI task", function()
  reset()
  local encounter = { Name = "BossTyphon", CapturePointId = 930, CapturePointRadius = 450 }
  local function entry() stock.thread(stock.TrackChronosPolymorphChallengeProgressReal, encounter) end
  -- the transition runs in the AI task aiming at seat 2 (P5), a class C all-seats entry
  Ctx.scoped(s, run, guest, game.SeatBlockNamedEntry, game, "entry", entry)
  has(callsMatching("Notify"), "NotifyWithinDistanceAny:930>40000+1000002:WaitForWithinCapturePoint", "wait for any seat in the circle")
  clearCalls()
  stock.notify("WaitForWithinCapturePoint", false)
  frame()
  has(callsMatching("Notify"), "NotifyOutsideDistanceAll:930>40000+1000002:CapturePointProgress", "progress until every seat is out")
  clearCalls()
  stock.notify("CapturePointProgress", true) -- the tick timed out: still inside
  frame()
  eq(encounter.CapturePointProgress, 1, "progress advanced")
  encounter.CapturePointProgress = 100
  stock.notify("CapturePointProgress", true)
  frames(0.2)
end)

test("O2 M6 retail PolyphemusBoulderManager: the room thread follows the live seat when the representative falls", function()
  reset()
  room.Encounter.InProgress = true
  local before = ctxCounter("repFollowLive")
  worldTask(stock.PolyphemusBoulderManager, room,
    { TotalCountMin = 4, TotalCountMax = 4, StartingCountMin = 0, StartingCountMax = 0, IntervalMin = 0.5, IntervalMax = 0.5 })
  stock.notify("RequiredKillEnemyKilledOrSpawned")
  frames(0.6)
  eq(callsMatching("closest:"), "closest:40000", "first boulder aims at the representative (seat 1)")
  clearCalls()
  host.Health = 0 -- seat 1 down (hack/down.lua writes 0)
  game:RefreshSeatContext()
  eq(game:RepresentativeSeat(), 2, "representative moved to seat 2")
  frames(0.6)
  eq(callsMatching("closest:"), "closest:1000002", "the next boulder aims at seat 2, the thread did not stop")
  eq(ctxCounter("repFollowLive") - before, 1, "repFollowLive counted once")
  clearCalls()
  guest.Health = 0
  game:RefreshSeatContext()
  frames(1.2)
  local followed = ctxCounter("repFollowLive")
  frames(0.6)
  hasNot(callsMatching("closest:"), "closest:40000", "every seat down: no seat to follow, the task stays on its last seat")
  eq(ctxCounter("repFollowLive"), followed, "nothing followed")
  room.Encounter.InProgress = false
  frames(1)
end)

test("world task tracking: a subject scope inside a world task is not world; its threads are not either", function()
  reset()
  local seen = {}
  worldTask(function()
    seen.world = Ctx.inWorld(s)
    Ctx.scoped(s, run, guest, function()
      seen.scoped = Ctx.inWorld(s)
      stock.thread(function() seen.child = Ctx.inWorld(s) end)
    end)
    stock.thread(function() seen.worldChild = Ctx.inWorld(s) end)
  end)
  eq(seen.world, true, "top-level thread"); eq(seen.scoped, false, "subject scope")
  eq(seen.child, false, "thread from a subject scope"); eq(seen.worldChild, true, "thread from the world task")
  seatTask(2, function() seen.seat = Ctx.inWorld(s) end)
  eq(seen.seat, false, "seat task")
end)

test("M4 retail ChronosTimeSlow: the snapshot carries the time scale, the guest seat's unit gets HeroTeam's multiplier", function()
  reset()
  local chronos = { ObjectId = 820, Name = "Chronos", AIThreadName = "AI820" }
  stock.SetElapsedTimeMultiplier, stock.SetAnimationSpeedMultiplier = noop, noop
  stock.waitUnmodified = stock.wait
  seatTask(2, stock.ChronosTimeSlow, chronos, { TimeSlowDuration = 1 }, run, {})
  has(callsMatching("time:"), "time:HeroTeam=0.3", "retail slows HeroTeam")
  eq(game:SeatTimeScaleView(), 0.3, "snap2 room.tm")
  clearCalls()
  game:Step(1 / 30)
  eq(callsMatching("time:"), "time:1000002=0.3", "the guest seat's unit gets the same multiplier (seat 1 is the retail unit)")
  game:Step(1 / 30)
  eq(callsMatching("time:"), "time:1000002=0.3", "applied once")
  frames(1.2)
  clearCalls()
  game:Step(1 / 30)
  eq(game:SeatTimeScaleView(), nil, "time slow ended: no room.tm")
  eq(callsMatching("time:"), "time:1000002=1", "and the guest seat's unit back to 1")
  has(game:SeatWorldLines()[2], "seatTimeScale player=1 sim=1 tm=1 applied=seat2:1", "readback")
end)

test("test package: aggro force pins the AI's pick, effect applies retail data, bossmp status reads every seat", function()
  reset()
  local Bossmp = env.import("test/bossmp.lua")
  for k, f in pairs(Bossmp.methods) do game[k] = f end
  Bossmp.wrapAggro(game)
  local chronos = { ObjectId = 830, Name = "Chronos", AIThreadName = "AI830" }
  stock.ActiveEnemies[830] = chronos
  local reply = game:AggroCommand({ "aggro", "force", "Chronos", "2" })
  has(reply, "OK aggro force enemy=830 name=Chronos seat=2", "force reply")
  for _ = 1, 5 do
    local seat, _, why = game:AggroPick(chronos)
    eq(seat, 2, "forced seat"); eq(why, "forced", "why")
  end
  has(table.concat(game:AggroLines(), " | "), "lastPick=2 why=forced", "aggro readback")
  has(game:AggroCommand({ "aggro", "force", "off" }), "OK aggro force off", "off")
  stock.EffectData = { MatiHypnosis = { DataProperties = { MoveSpeed = 200 } } }
  local hecate = { ObjectId = 831, Name = "Hecate" }
  stock.ActiveEnemies[831] = hecate
  clearCalls()
  local applied = game:TestApplyEffect(2, "HecatePolymorphStun", "Hecate")
  has(applied, "seat=2 unit=1000002 effect=HecatePolymorphStun from=831:Hecate", "effect reply")
  eq(callsMatching("apply:"), "apply:1000002:HecatePolymorphStun", "retail ApplyEffect on seat 2's unit")
  local rows = table.concat(game:TestBossmpRows(), " | ")
  has(rows, "bossmpSeat seat=1 id=40000", "seat 1 row"); has(rows, "bossmpSeat seat=2 id=1000002", "seat 2 row")
  has(rows, "HostilePolymorph=", "P4 field")
  stock.ActiveEnemies[830], stock.ActiveEnemies[831] = nil, nil
end)

test("D6: a seat's hit on the vow Typhon head gets retail single-player's multiplier (no x10 BaseVulnerability)", function()
  reset()
  -- EnemyData_TyphonHead IncomingDamageModifiers: FriendMultiplier 0, BaseVulnerability NonPlayerMultiplier 10.
  local head = { ObjectId = 850, Name = "TyphonHead", Health = 65000, MaxHealth = 65000, DamageType = "Enemy",
    IncomingDamageModifiers = { { FriendMultiplier = 0.0 }, { Name = "BaseVulnerability", NonPlayerMultiplier = 10, Multiplicative = true } } }
  local chronos = { ObjectId = 851, Name = "Chronos", DamageType = "Enemy" }
  rawset(stock, "UnitSets", { PlayerSummons = {} }) -- the fixture's auto-stub would call every unit a player summon
  local function multiplier(attacker)
    local m
    -- the seat context's Damage scope (seat_context.lua Ctx.onDamage) around retail's computation
    Ctx.onDamage(s, stock, function(victim, args) m = stock.CalculateDamageMultipliers(args.AttackerTable, victim, nil, args) end,
      head, { AttackerTable = attacker, DamageAmount = 1000, SourceWeapon = "WeaponStaffSwing" })
    return m
  end
  eq(multiplier(host), 1, "the retail unit's seat (= retail single-player's hero)")
  eq(multiplier(guest), 1, "a guest seat: the same")
  eq(multiplier(chronos), 10, "a non-player attacker (Chronos, the ally of the vow fight) gets x10")
end)

test("hot reload keeps one layer and the world state", function()
  local class = getmetatable(game).__index
  for _ = 1, 3 do
    setmetatable(game, { __index = setmetatable({}, { __index = class }) })
    game:RefreshHooks()
  end
  eq(Hooks.depth(game:Hooks(), stock, "Teleport"), 1, "Teleport one layer")
  eq(Hooks.depth(game:Hooks(), stock, "NotifyWithinDistance"), 1, "notify one layer")
end)

for _, line in ipairs(game:SeatWorldLines()) do print(line) end
print(("bossmp_stock: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
