-- No host seat, C/D guards, the save guard and UpdateTimers (D047 P3,
-- docs/seat-context.md §10). A modeled stock: the retail entries are leaves
-- that record which hero they ran as; the H2T side is the real Game.
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local passed = 0
local function check(name, fn) fn(); passed = passed + 1; print("ok   " .. name) end

local function hero(id)
  return { ObjectId = id, Health = 30, MaxHealth = 30, Traits = {}, TraitDictionary = {}, HeroTraitValuesCache = {},
    InvulnerableFlags = {}, UntargetableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
end

local function world()
  local seen = {}
  local host, guest = hero(40000), hero(1000002)
  local room = { Name = "F_Combat01", Encounter = {} }
  local run = { Hero = host, CurrentRoom = room, TotalTime = 0, GameplayTime = 0, BiomeTime = 100, ActiveBiomeTimer = true }
  local g = { CurrentRun = run, GameState = { TotalTime = 0, GameplayTime = 0 }, SessionState = { MapLoads = 1 },
    SessionMapState = { DeferredObstacleInitializationFinished = true }, MapState = {} }
  local function leaf(name) return function() seen[#seen + 1] = name .. "=" .. tostring(g.CurrentRun.Hero.ObjectId) end end
  g.resume = function() end
  g.Damage = leaf("Damage")
  for _, name in ipairs({ "StartNewRun", "EndRun", "LeaveRoom", "DoPatches", "StartRoom", "SetupHeroObject",
    "UpdateHealthUI", "UpdateManaMeterUI", "UpdateLifePips", "TraitUIAdd", "TraitUIActivateTrait", "TraitUIRemove" }) do
    g[name] = leaf(name)
  end
  g.UpdateTimers = function(elapsed)
    g.GameState.TotalTime = g.GameState.TotalTime + elapsed
    g.CurrentRun.TotalTime = g.CurrentRun.TotalTime + elapsed
    if g.CurrentRun.ActiveBiomeTimer then g.CurrentRun.BiomeTime = g.CurrentRun.BiomeTime - elapsed end
    seen[#seen + 1] = "UpdateTimers=" .. g.CurrentRun.Hero.ObjectId
  end
  g.saves = 0
  g.SaveCheckpoint = function() g.saves = g.saves + 1 end
  local env = setmetatable({ rom = { game = g, data = { h2t_guest_capacity = true,
    h2t_guest_actor = function(seat) if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end end },
    log = { warning = print, info = function() end } }, config = { seatContext = "on" } }, { __index = _G })
  local modules = {}
  function env.import(path)
    if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
    return modules[path]
  end
  local Session = env.import("protocol/session.lua")
  local session = Session.new("serve")
  assert(Session.join(session, "P1") == 1 and Session.join(session, "P2") == 2)
  local game = env.import("hack/game.lua").new(session)
  game.map, game.roomLoad = room.Name, { room = room, name = room.Name, generation = 1, mapState = g.SessionMapState,
    run = run, encounters = {}, encounterSerial = 0 }
  function game:ActiveRoom() return room end
  game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
    slot = session.slots[2], session = session } }
  game:SeatContext()
  local Ctx = env.import("hack/seat_context.lua")
  assert(Ctx.install(game:SeatContext(), g, game:Hooks()))
  game:InstallHooks()
  game:RefreshSeatContext()
  return { g = g, game = game, host = host, guest = guest, run = run, seen = seen, session = session, env = env,
    Hooks = env.import("hack/hooks.lua"), Ctx = Ctx }
end

local function take(seen)
  local out = table.concat(seen, " ")
  for i = #seen, 1, -1 do seen[i] = nil end
  return out
end

check("no host seat: the stock seat is the first joined, every seat answers through SeatHero", function()
  local w = world()
  eq(w.game:StockSeat(), 1, "stock seat")
  eq(w.game:SeatHero(1), w.host, "seat 1's hero is the retail player unit's")
  eq(w.game:SeatHero(2), w.guest, "seat 2's hero is its guest unit's")
  eq(w.game:SeatOfHero(w.host), 1, "SeatOfHero 1")
  eq(w.game:SeatOfHero(w.guest), 2, "SeatOfHero 2")
  eq(w.game:RepresentativeSeat(), 1, "representative: lowest online live seat")
  -- Seat 1 drops (no reconnect): the stock unit stays seat 1's, the
  -- representative and the value at rest move to seat 2.
  w.session.slots[1].connected = false
  w.game:RefreshSeatContext()
  eq(w.game:StockSeat(), 1, "a disconnect does not move the stock unit")
  eq(w.game:RepresentativeSeat(), 2, "representative after seat 1 dropped")
  eq(w.g.CurrentRun.Hero, w.guest, "value at rest = the representative")
  eq(w.game:StockHero(), w.host, "stock hero unchanged")
  w.session.slots[1].connected = true
  w.game:RefreshSeatContext()
  eq(w.game:RepresentativeSeat(), 1, "seat 1 back")
  eq(w.g.CurrentRun.Hero, w.host, "rest back to seat 1")
end)

check("symmetry: the same CLI action on seat 1 and on seat 2 gives mirrored results", function()
  local results = {}
  for _, seat in ipairs({ 1, 2 }) do
    local w = world()
    local words = { "exit", "confirm", tostring(seat) }
    results[seat] = w.game:ExitVoteCommand(words):match("^(%S+ %S+ %S+) seat=%d+ (.-)\n") .. "|" ..
      (w.game:ExitVoteCommand(words):match("seat=%d+ (%S+ %S+ %S+)") or "")
    local hero = w.game:SeatHero(seat)
    local fields = w.game:BodyReport():match(" " .. seat .. ":P" .. seat .. ":(%S+) id=")
    results[seat] = results[seat] .. "|" .. tostring(fields ~= nil) .. "|" .. tostring(hero.Health)
  end
  eq(results[1], results[2], "seat 1 and seat 2 mirror")
end)

check("C guards: night start/end, room change and patches run as the representative; the retail unit's setup as its seat", function()
  local w = world()
  local g, seen = w.g, w.seen
  take(seen)
  w.Ctx.scoped(w.game:SeatContext(), w.run, w.guest, function()
    g.StartNewRun(); g.LeaveRoom(); g.DoPatches(); g.EndRun(); g.StartRoom(); g.SetupHeroObject()
  end)
  eq(take(seen), "StartNewRun=40000 LeaveRoom=40000 DoPatches=40000 EndRun=40000 StartRoom=40000 SetupHeroObject=40000",
    "inside seat 2's task: C entries as the representative (seat 1)")
  w.session.slots[1].connected = false
  w.game:RefreshSeatContext()
  g.StartNewRun(); g.LeaveRoom(); g.StartRoom(); g.SetupHeroObject()
  eq(take(seen), "StartNewRun=1000002 LeaveRoom=1000002 StartRoom=40000 SetupHeroObject=40000",
    "seat 1 offline: C entries as seat 2; the retail unit's setup stays seat 1's hero")
  local s = w.game:SeatContext()
  assert((s.n.repGuard or 0) >= 4 and (s.n.stockGuard or 0) >= 2, "guards counted")
end)

check("D guards: HUD refresh as the window's seat (the representative on a dedicated server); per-trait HUD only for it", function()
  local w = world()
  local g, seen = w.g, w.seen
  take(seen)
  w.Ctx.scoped(w.game:SeatContext(), w.run, w.guest, function()
    g.UpdateHealthUI(); g.UpdateManaMeterUI(); g.TraitUIAdd({}); g.TraitUIActivateTrait({}); g.TraitUIRemove({})
  end)
  eq(take(seen), "UpdateHealthUI=40000 UpdateManaMeterUI=40000", "seat 2's per-trait HUD skipped on the server window")
  g.TraitUIAdd({})
  eq(take(seen), "TraitUIAdd=40000", "the representative's own trait HUD runs")
  eq(w.game:SeatContext().n.viewSkipped, 3, "skips counted")
end)

check("UpdateTimers: the world part once as the representative, timer traits once per other seat", function()
  local w = world()
  local g, seen = w.g, w.seen
  take(seen)
  g.UpdateTimers(0.5)
  eq(take(seen), "UpdateTimers=40000", "no seat holds a timer trait: one call, as the representative")
  eq(g.GameState.TotalTime, 0.5, "world time once")
  w.guest.TraitDictionary.ChaosTimeCurse = { {} }
  g.UpdateTimers(0.5)
  eq(take(seen), "UpdateTimers=40000 UpdateTimers=1000002", "seat 2's timer trait ticks in its own context")
  eq(g.GameState.TotalTime, 1.0, "world time still once per frame")
  eq(w.run.TotalTime, 1.0, "run time once per frame")
  eq(w.run.BiomeTime, 99.0, "biome timer once per frame")
  eq(w.run.ActiveBiomeTimer, true, "biome timer flag restored")
  eq(g.CurrentRun.Hero, w.host, "rest value restored")
end)

check("save guard: refused while any seat is online, read back; retail save when nobody is", function()
  local w = world()
  local g = w.g
  g.SaveCheckpoint({})
  eq(g.saves, 0, "save refused")
  assert(w.game:SaveGuardLine():find("refused=1 allowed=0 last=refused_entry=SaveCheckpoint_reason=seats-online_seats=1,2", 1, true),
    w.game:SaveGuardLine())
  assert(w.game:BodyReport():find("saveGuard refused=1", 1, true))
  w.session.slots[1].connected, w.session.slots[2].connected = false, false
  g.SaveCheckpoint({})
  eq(g.saves, 1, "nobody online: the retail save")
  assert(w.game:SaveGuardLine():find("allowed=1 last=allowed_entry=SaveCheckpoint", 1, true), w.game:SaveGuardLine())
end)

check("input does not depend on the save setting (audit A X3)", function()
  local w = world()
  w.g.GetConfigOptionValue = function() return true end -- AllowSaveLoad on
  local slot, room, hero, load = w.game:PadOwner()
  eq(slot, w.session.slots[1], "pad owner slot with saves on")
  eq(hero, w.host, "pad owner hero")
  assert(room and load == 1)
end)

check("registry: one layer per hooked global, hot reload keeps it", function()
  local w = world()
  local before = {}
  for name, chain in pairs(w.game:Hooks().chains) do
    if chain.original then -- names this fixture defines (the others stay pending)
      eq(w.Hooks.depth(w.game:Hooks(), w.g, name), 1, name .. " one layer")
      before[name] = w.g[name]
    end
  end
  assert(before.Damage and before.resume and before.SaveCheckpoint and before.StartRoom, "fixture globals hooked")
  -- A reload: a new class for the instance; the next step re-syncs.
  local class = getmetatable(w.game).__index
  setmetatable(w.game, { __index = setmetatable({}, { __index = class }) })
  w.game:RefreshHooks()
  w.game:RefreshHooks()
  for name in pairs(before) do
    eq(w.Hooks.depth(w.game:Hooks(), w.g, name), 1, name .. " one layer after reload")
    eq(w.g[name], before[name], name .. " same dispatcher after reload")
  end
  eq(table.concat(w.Hooks.chain(w.game:Hooks(), "Damage"), ","), "seatContext,aggro,seatDown", "Damage order")
end)

print(("seat_guards: %d passed"):format(passed))
