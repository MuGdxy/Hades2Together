-- D120 seat appearance (client/appearance.lua): the nine retail looks, per-seat
-- defaults past four seats, explicit choices, the snap2 app field, idempotent
-- engine calls on the own hero and hero puppets, map/room cleanup, the D040
-- view-spawn gate and the retail Arachne costume trait precedence. Offline.
--   lua tests/appearance.lua
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]appearance%.lua$") or "."

local function loader(cfg)
  local env = setmetatable({ config = cfg }, { __index = _G })
  env._G = env
  local modules = {}
  function env.import(path)
    if not modules[path] then
      modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
    end
    return modules[path]
  end
  return env
end

local env = loader({ maxPlayers = 8 })
local Appearance = env.import("client/appearance.lua")
local Messages = env.import("protocol/messages.lua")
local Codec = env.import("protocol/codec.lua")
local Session = env.import("protocol/session.lua")
local View = env.import("client/view.lua")
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")
local Console = env.import("dev/console.lua")
local Server = env.import("authority/server.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name); print(tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "eq") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function ok(cond, label)
  if not cond then error(label or "assertion failed", 2) end
end
local function key(c) return c and table.concat(c, ",") or "nil" end

-- ------------------------------------------------------------- catalog ----

test("the nine retail looks: default plus Arachne armour A..H, exact retail texture paths", function()
  eq(#Appearance.COSTUME_ORDER, 9, "nine looks")
  local count = 0
  for _ in pairs(Appearance.COSTUMES) do count = count + 1 end
  eq(count, 9, "catalog size")
  eq(Appearance.COSTUME_ORDER[1], "default")
  eq(Appearance.COSTUMES.default, "", "default = retail CostumeData.Costume_Default GrannyTexture")
  local seen = {}
  for i, letter in ipairs({ "A", "B", "C", "D", "E", "F", "G", "H" }) do
    local id = "arachne_" .. letter:lower()
    eq(Appearance.COSTUME_ORDER[i + 1], id, "order " .. i)
    eq(Appearance.COSTUMES[id], "Models/Melinoe/Melinoe_ArachneArmor" .. letter, id)
    eq(Appearance.costumeOfTexture(Appearance.COSTUMES[id]), id, "reverse lookup " .. id)
    ok(not seen[Appearance.COSTUMES[id]], "unique texture " .. id)
    seen[Appearance.COSTUMES[id]] = true
  end
  for _, id in ipairs(Appearance.COSTUME_ORDER) do
    ok(Messages.validResourceName(id), "catalog id fits the wire: " .. id)
  end
  eq(Appearance.costumeOfTexture(""), nil, "the default texture is not a trait costume")
  eq(Appearance.costumeOfTexture("Models/Melinoe/Other"), nil)
  for _, name in ipairs(Appearance.TINT_ORDER) do
    local c = Appearance.color(name)
    ok(c and #c == 4, "tint " .. name)
  end
end)

-- ------------------------------------------------------------ resolving ----

test("seats 1-4 take the designed looks, 6 and 8 seats stay distinct, seat 9 wraps to seat 1", function()
  local expect = {
    { "default", "emerald" }, { "arachne_b", "ice" }, { "arachne_d", "violet" }, { "arachne_a", "crimson" },
  }
  for seat, e in ipairs(expect) do
    local spec = Appearance.resolve(seat)
    eq(spec.costume, e[1], "seat " .. seat .. " costume")
    eq(key(spec.color), key(Appearance.TINTS[e[2]]), "seat " .. seat .. " tint")
    eq(spec.model, nil, "no model by default")
  end
  for _, n in ipairs({ 6, 8 }) do
    local looks, colors = {}, {}
    for seat = 1, n do
      local spec = Appearance.resolve(seat)
      ok(not looks[spec.costume], n .. " seats: costume of seat " .. seat .. " repeats")
      ok(not colors[key(spec.color)], n .. " seats: color of seat " .. seat .. " repeats")
      looks[spec.costume], colors[key(spec.color)] = true, true
    end
  end
  for seat = 1, 8 do
    local a, b = Appearance.resolve(seat), Appearance.resolve(seat + 8)
    eq(b.costume, a.costume, "seat " .. (seat + 8) .. " wraps")
    eq(key(b.color), key(a.color), "seat " .. (seat + 8) .. " wraps color")
  end
  eq(Appearance.resolve(16).costume, Appearance.resolve(8).costume, "seat 16 = seat 8 (protocol max 16 seats)")
end)

test("config defaults cycle by their own length; explicit costume and tint win; bad values fall back", function()
  local defaults = { { costume = "arachne_h", tint = "gold" }, { costume = "arachne_c", tint = "#102030" } }
  eq(Appearance.resolve(1, { defaults = defaults }).costume, "arachne_h")
  eq(key(Appearance.resolve(2, { defaults = defaults }).color), "16,32,48,255", "hex tint")
  eq(Appearance.resolve(3, { defaults = defaults }).costume, "arachne_h", "seat 3 wraps on a 2-entry list")
  eq(Appearance.resolve(6, { defaults = defaults }).costume, "arachne_c")
  local bad = Appearance.resolve(2, { defaults = { { costume = "nope", tint = "nocolor" } } })
  eq(bad.costume, "arachne_b", "unknown costume in config -> the seat default")
  eq(key(bad.color), key(Appearance.TINTS.ice), "unknown tint in config -> the seat default")
  local chosen = Appearance.resolve(1, { override = { costume = "arachne_f", tint = { 1, 2, 3 } } })
  eq(chosen.costume, "arachne_f")
  eq(key(chosen.color), "1,2,3,255", "rgb tint gets alpha 255")
  local partial = Appearance.resolve(3, { override = { tint = "lime" } })
  eq(partial.costume, "arachne_d", "tint-only override keeps the seat costume")
  eq(key(partial.color), key(Appearance.TINTS.lime))
  local refused = Appearance.resolve(4, { override = { costume = "../evil", tint = { 300, 0, 0 } } })
  eq(refused.costume, "arachne_a", "invalid override costume ignored")
  eq(key(refused.color), key(Appearance.TINTS.crimson), "out of range tint ignored")
  local trait = Appearance.resolve(1, { override = { costume = "arachne_f" }, trait = "arachne_c" })
  eq(trait.costume, "arachne_c", "a retail costume trait wins over the CLI choice")
  eq(trait.trait, true)
end)

-- ------------------------------------------------------------- protocol ----

local function baseSnap(capacity, app)
  local ack, hud, names = {}, {}, {}
  for seat = 1, capacity do ack[seat], hud[seat], names[seat] = 0, false, false end
  local msg = Messages.snap2(5, 1.5, { name = "F_Combat01", inst = 7, exits = false, combat = true }, ack, {}, hud, names)
  msg.app = app
  return msg
end

test("snap2 app: seatsField for 8 seats validates, empty seats are false, the codec round-trips it", function()
  local held = { [1] = true, [2] = true, [3] = true, [5] = true, [6] = true, [8] = true }
  local app = Appearance.seatsField(8, nil, function(seat) return held[seat] == true end,
    function(seat) return seat == 6 and { costume = "arachne_h", tint = "#FF0000" } or nil end,
    function(seat) return seat == 3 and "arachne_e" or nil end)
  eq(#app, 8)
  eq(app[4], false); eq(app[7], false)
  eq(app[1].costume, "default"); eq(app[2].costume, "arachne_b")
  eq(app[3].costume, "arachne_e", "seat 3 hero wears Arachne armour E: the authority sends it")
  eq(app[6].costume, "arachne_h"); eq(key(app[6].color), "255,0,0,255")
  eq(app[8].costume, "arachne_g", "seat 8 has its own default past four seats")
  local msg = baseSnap(8, app)
  ok(Messages.validSnap2(msg), "snap2 with app is valid")
  local back = Codec.decode(Codec.encode(msg))
  ok(Messages.validSnap2(back), "decoded snap2 with app is valid")
  eq(back.app[6].costume, "arachne_h"); eq(key(back.app[6].color), "255,0,0,255"); eq(back.app[4], false)
  ok(Messages.validSnap2(baseSnap(4, nil)), "a snapshot without app (older authority) stays valid")
end)

test("snap2 app: malformed entries are refused", function()
  local good = { costume = "arachne_a", color = { 1, 2, 3, 255 } }
  ok(Messages.validSeatAppearance(good))
  ok(Messages.validSeatAppearance({ costume = "default", color = { 0, 0, 0, 0 }, model = "Models/Melinoe/Pack_Mesh" }),
    "a reserved model path is accepted")
  local bad = {
    { costume = "arachne a", color = { 1, 2, 3, 255 } },
    { costume = "arachne_a", color = { 1, 2, 3 } },
    { costume = "arachne_a", color = { 1, 2, 3, 256 } },
    { costume = "arachne_a", color = { 1, 2, 3.5, 255 } },
    { costume = "arachne_a", color = { 1, 2, 3, 255 }, extra = 1 },
    { costume = "arachne_a", color = { 1, 2, 3, 255 }, model = "../x" },
    { color = { 1, 2, 3, 255 } },
  }
  for i, entry in ipairs(bad) do
    eq(Messages.validSeatAppearance(entry), false, "bad entry " .. i)
    eq(Messages.validSnap2(baseSnap(2, { entry, false })), false, "snap2 with bad entry " .. i)
  end
  eq(Messages.validSnap2(baseSnap(2, { good, true })), false, "true is not an empty seat")
  local tooMany = {}
  for i = 1, Messages.VIEW_LIMITS.seats + 1 do tooMany[i] = false end
  eq(Messages.validSnap2(baseSnap(2, tooMany)), false, "more entries than the protocol seat limit")
end)

test("fromWire: no entry = seat default, an unknown costume = the default look, the model is carried", function()
  eq(Appearance.fromWire(3, nil).costume, "arachne_d")
  eq(Appearance.fromWire(3, false).costume, "arachne_d")
  local unknown = Appearance.fromWire(2, { costume = "future_pack", color = { 9, 8, 7, 255 } })
  eq(unknown.costume, "default", "unknown costume id from a newer authority")
  eq(key(unknown.color), "9,8,7,255")
  eq(Appearance.fromWire(1, { costume = "arachne_b", color = { 1, 1, 1, 255 }, model = "M/X" }).model, "M/X")
end)

-- ---------------------------------------------------------- presentation ----

-- An engine with a call log: Things, their texture, outline, attachments.
local function world()
  local objects, nextId = {}, 900000
  local log = { list = {}, n = {} }
  local function record(name, args)
    log.n[name] = (log.n[name] or 0) + 1
    log.list[#log.list + 1] = { name = name, args = args }
  end
  local g = { objects = objects, log = log, SessionState = { MapLoads = 1 }, SessionMapState = {},
    GameState = { Resources = { Money = 10 }, WorldUpgrades = {} },
    CurrentRun = { Hero = { ObjectId = 40000, Traits = {} } } }
  local engine = { "SetUnitProperty", "SetScale", "RemoveFromGroup", "UseableOff", "SetInvulnerable", "Activate",
    "CreateAnimation", "SetGoalAngle", "SetAngle" }
  for _, name in ipairs(engine) do g[name] = function(args) record(name, args) end end
  g.IdExists = function(args) return objects[args.Id] ~= nil end
  g.SpawnObstacle = function(args)
    record("SpawnObstacle", args)
    nextId = nextId + 1
    objects[nextId] = { name = args.Name, group = args.Group, h2tView = args.H2TView, props = {}, X = args.LocationX or 0, Y = args.LocationY or 0 }
    return nextId
  end
  g.Destroy = function(args)
    record("Destroy", args)
    assert(objects[args.Id], "destroyed a missing Thing")
    assert(objects[args.Id].kind ~= "map", "destroyed a map object")
    objects[args.Id] = nil
  end
  g.Teleport = function(args) local o = objects[args.Id]; o.X, o.Y = args.OffsetX, args.OffsetY end
  g.GetLocation = function(args) local o = objects[args.Id]; return o and { X = o.X, Y = o.Y } end
  g.SetThingProperty = function(args)
    record("SetThingProperty:" .. args.Property, args)
    objects[args.DestinationId].props[args.Property] = args.Value
  end
  g.SetAnimation = function(args) record("SetAnimation", args); objects[args.DestinationId].animation = args.Name end
  g.AddOutline = function(args)
    record("AddOutline", args)
    objects[args.Id].outline = { args.R, args.G, args.B }
  end
  g.RemoveOutline = function(args) record("RemoveOutline", args); objects[args.Id].outline = nil end
  g.Attach = function(args) record("Attach", args); objects[args.Id].attachedTo = args.DestinationId end
  g.SetColor = function(args) record("SetColor", args); objects[args.Id].color = args.Color end
  objects[40000] = { kind = "map", name = "_PlayerUnit", X = 1000, Y = 800, props = {} }
  return g
end

local CAP = 6
local function hero(seat, x)
  return { k = "7:" .. (10 + seat), id = 40100 + seat, c = "hero", n = "_PlayerUnit", s = seat, x = x or seat * 100, y = 50, a = 0 }
end
local function snap(tick, time, inst, ents, app)
  local ack, hud = {}, {}
  for seat = 1, CAP do ack[seat], hud[seat] = 0, false end
  hud[2] = { hp = 30, mhp = 30, mp = 60, mmp = 60 }
  return { t = "snap2", v = 2, tick = tick, time = time, room = { name = "F_Combat01", inst = inst, exits = false, combat = true },
    ack = ack, hud = hud, ents = ents, app = app }
end
local function allHeroes() local list = {}; for seat = 1, CAP do list[#list + 1] = hero(seat) end; return list end
local function defaultApp()
  return Appearance.seatsField(CAP, nil, function() return true end)
end

-- One frame: a new snapshot (receive time = time + 90) and a view update.
local function frame(view, g, tick, inst, ents, app)
  local s = snap(tick, 10 + tick * 0.05, inst, ents, app)
  assert(View.validSnap2(s, CAP), "invalid test snapshot")
  View.snapshot(view, s, s.time + 90)
  View.update(view, g, s.time + 90.2, 2, 40000, "F_Combat01")
end

local function puppetOf(view, seat) return view.puppets.byKey["7:" .. (10 + seat)] end
local function ringOf(view, id) local rec = view.appearance.targets[id]; return rec and rec.ring end

test("own hero and hero puppets get their seat texture, outline and an attached tinted H2TView ring", function()
  local g, view = world(), View.new()
  local app = defaultApp()
  frame(view, g, 1, 7, allHeroes(), app)
  frame(view, g, 2, 7, allHeroes(), app)
  -- Own seat 2 (local hero 40000): Arachne armour B, ice outline.
  local own = g.objects[40000]
  eq(own.props.GrannyTexture, "Models/Melinoe/Melinoe_ArachneArmorB", "own hero texture")
  eq(key(own.outline), "120,200,255", "own hero outline = seat 2 ice")
  for _, seat in ipairs({ 1, 3, 4, 5, 6 }) do
    local p = puppetOf(view, seat)
    ok(p and g.objects[p.id], "puppet of seat " .. seat)
    local o = g.objects[p.id]
    local spec = Appearance.resolve(seat)
    local want = Appearance.COSTUMES[spec.costume]
    if want == "" then
      eq(o.props.GrannyTexture, nil, "seat 1 default look: no texture call needed on a fresh Melinoe_Mesh")
    else
      eq(o.props.GrannyTexture, want, "seat " .. seat .. " texture")
    end
    eq(key(o.outline), table.concat({ spec.color[1], spec.color[2], spec.color[3] }, ","), "seat " .. seat .. " outline")
    local ring = g.objects[ringOf(view, p.id)]
    ok(ring, "seat " .. seat .. " ring")
    eq(ring.attachedTo, p.id, "ring attached to its hero")
    eq(ring.h2tView, true, "ring is a view spawn (H2TView)")
    eq(ring.animation, Appearance.RING.anim)
    eq(key(ring.color), key(spec.color), "ring tinted with the seat color")
  end
  local ownRing = g.objects[ringOf(view, 40000)]
  ok(ownRing and ownRing.attachedTo == 40000, "own hero ring")
  eq(view.appearance.textures, 5, "textures: own (B) + seats 3,4,5,6; seat 1 default needs none")
  eq(view.appearance.outlines, 6)
  eq(view.appearance.rings, 6)
  local lines = {}
  View.lines(view, g, lines)
  local text = table.concat(lines, "\n")
  ok(text:find("appearance targets=6 rings=6", 1, true), text:match("appearance[^\n]*") or "no appearance line")
  ok(text:find("40000:own:2:arachne_b", 1, true), "readback names the own hero look")
end)

test("idempotent: steady frames make no engine call; a changed seat repaints only that seat", function()
  local g, view = world(), View.new()
  local app = defaultApp()
  frame(view, g, 1, 7, allHeroes(), app)
  frame(view, g, 2, 7, allHeroes(), app)
  local before = {}
  for name, n in pairs(g.log.n) do before[name] = n end
  for tick = 3, 12 do frame(view, g, tick, 7, allHeroes(), app) end
  for _, name in ipairs({ "SetThingProperty:GrannyTexture", "AddOutline", "RemoveOutline", "SpawnObstacle", "Attach",
    "SetColor", "Destroy" }) do
    eq(g.log.n[name], before[name], name .. " repeated on steady frames")
  end
  ok(view.appearance.skipped >= 60, "skips counted: " .. view.appearance.skipped)
  -- The CLI gives seat 3 Arachne armour H and gold.
  local changed = defaultApp()
  changed[3] = { costume = "arachne_h", color = { 255, 205, 52, 255 } }
  frame(view, g, 13, 7, allHeroes(), changed)
  local p3 = g.objects[puppetOf(view, 3).id]
  eq(p3.props.GrannyTexture, "Models/Melinoe/Melinoe_ArachneArmorH")
  eq(key(p3.outline), "255,205,52")
  eq(g.log.n["SetThingProperty:GrannyTexture"], before["SetThingProperty:GrannyTexture"] + 1, "one texture call")
  eq(g.log.n.RemoveOutline, (before.RemoveOutline or 0) + 1, "old outline removed once")
  eq(g.log.n.AddOutline, before.AddOutline + 1, "one outline call")
  eq(g.log.n.SpawnObstacle, before.SpawnObstacle + 1, "one new ring (recolored)")
  eq(g.log.n.Destroy, (before.Destroy or 0) + 1, "the old ring destroyed")
  eq(key(g.objects[ringOf(view, puppetOf(view, 3).id)].color), "255,205,52,255")
end)

test("a new map load forgets ids without destroying; a new room instance removes the rings it made", function()
  local g, view = world(), View.new()
  local app = defaultApp()
  frame(view, g, 1, 7, allHeroes(), app)
  frame(view, g, 2, 7, allHeroes(), app)
  local oldOwnRing = ringOf(view, 40000)
  local destroys = g.log.n.Destroy or 0
  -- Same map, new authority room instance: puppets rebuilt, every ring of ours destroyed and remade.
  frame(view, g, 3, 8, allHeroes(), app)
  frame(view, g, 4, 8, allHeroes(), app)
  eq(g.objects[oldOwnRing], nil, "own hero ring of the previous instance destroyed")
  ok(ringOf(view, 40000) and g.objects[ringOf(view, 40000)], "own hero ring remade")
  ok((g.log.n.Destroy or 0) > destroys, "rings destroyed on the instance change")
  local textures = g.log.n["SetThingProperty:GrannyTexture"]
  eq(g.objects[40000].props.GrannyTexture, "Models/Melinoe/Melinoe_ArachneArmorB", "own texture kept")
  -- New local map load: the scene unload already destroyed everything; ids may be reused.
  local stale = ringOf(view, 40000)
  local mark = #g.log.list
  g.SessionState.MapLoads = 2
  frame(view, g, 5, 8, allHeroes(), app)
  for i = mark + 1, #g.log.list do
    ok(g.log.list[i].name ~= "Destroy", "a Destroy after the map load (ids may be reused)")
  end
  ok(g.objects[stale] ~= nil, "an old ring id is not destroyed after a map load (may be reused)")
  eq(view.appearance.resets, 2, "first frame + map load")
  ok(ringOf(view, 40000) ~= stale, "the own hero got a fresh ring")
  ok(g.log.n["SetThingProperty:GrannyTexture"] > textures, "own texture painted again on the new map")
end)

test("a hero puppet leaving the snapshot takes its ring with it", function()
  local g, view = world(), View.new()
  local app = defaultApp()
  frame(view, g, 1, 7, allHeroes(), app)
  frame(view, g, 2, 7, allHeroes(), app)
  local p5 = puppetOf(view, 5)
  local ring5 = ringOf(view, p5.id)
  ok(g.objects[ring5], "seat 5 ring exists")
  local rest = {}
  for _, ent in ipairs(allHeroes()) do if ent.s ~= 5 then rest[#rest + 1] = ent end end
  frame(view, g, 3, 7, rest, app)
  frame(view, g, 4, 7, rest, app)
  eq(puppetOf(view, 5), nil, "seat 5 puppet gone")
  eq(g.objects[ring5], nil, "seat 5 ring destroyed")
  eq(view.appearance.targets[p5.id], nil, "seat 5 record dropped")
end)

test("an older authority without app: windows paint the seat defaults", function()
  local g, view = world(), View.new()
  frame(view, g, 1, 7, allHeroes(), nil)
  frame(view, g, 2, 7, allHeroes(), nil)
  eq(g.objects[40000].props.GrannyTexture, "Models/Melinoe/Melinoe_ArachneArmorB")
  eq(g.objects[puppetOf(view, 4).id].props.GrannyTexture, "Models/Melinoe/Melinoe_ArachneArmorA")
end)

test("config.seatRing = false: texture and outline only, no ring spawn", function()
  local cenv = loader({ seatRing = false })
  local CView = cenv.import("client/view.lua")
  local g, view = world(), CView.new()
  local app = defaultApp()
  for tick = 1, 2 do
    local s = snap(tick, 10 + tick * 0.05, 7, allHeroes(), app)
    CView.snapshot(view, s, s.time + 90)
    CView.update(view, g, s.time + 90.2, 2, 40000, "F_Combat01")
  end
  eq(view.appearance.rings, 0)
  eq(g.objects[40000].props.GrannyTexture, "Models/Melinoe/Melinoe_ArachneArmorB")
  ok(g.objects[40000].outline ~= nil, "outline still painted")
  for _, entry in ipairs(g.log.list) do
    if entry.name == "SpawnObstacle" then ok(entry.args.Name ~= Appearance.RING.obstacle or entry.args.Group ~= Appearance.RING.group, "a ring spawned") end
  end
end)

test("D040: the ring passes the guest gate as a view spawn; no save, platform or state write", function()
  local g, view = world(), View.new()
  g.RequestSave = function() error("save called") end
  g.SetRichPresence = function() error("platform called") end
  local gateState = Gate.new()
  Gate.install(gateState, g, "RoomLogic.lua")
  local gameState = Codec.encode(g.GameState)
  local app = defaultApp()
  frame(view, g, 1, 7, allHeroes(), app)
  frame(view, g, 2, 7, allHeroes(), app)
  eq(view.appearance.rings, 6, "rings made through the gate")
  eq(gateState.spawns.hidden, 0, "no view spawn hidden as a local gameplay spawn")
  ok(gateState.spawns.view >= 6, "ring spawns counted as view spawns: " .. tostring(gateState.spawns.view))
  for id, o in pairs(g.objects) do
    eq(o.h2tView, nil, "the gate strips H2TView before the engine sees it (" .. id .. ")")
  end
  eq(GateStatus.total(gateState, Gate.PERSIST), 0, "gatePersist == 0")
  eq(GateStatus.total(gateState, Gate.PLATFORM), 0, "gatePlatform == 0")
  eq(Codec.encode(g.GameState), gameState, "GameState untouched")
  local result = View.localObjects(view, g, gateState)
  eq(#result.foreign, 0, "no foreign local gameplay object")
  Gate.uninstall(gateState, g)
end)

test("a real retail Arachne costume trait: own texture left to retail, the authority sends the trait look", function()
  local g, view = world(), View.new()
  g.CurrentRun.Hero.Traits = { { Name = "ArachneCostumeC", Costume = "Models/Melinoe/Melinoe_ArachneArmorC" } }
  g.objects[40000].props.GrannyTexture = "Models/Melinoe/Melinoe_ArachneArmorC" -- retail SetupCostume
  local app = defaultApp()
  frame(view, g, 1, 7, allHeroes(), app)
  frame(view, g, 2, 7, allHeroes(), app)
  for _, entry in ipairs(g.log.list) do
    if entry.name == "SetThingProperty:GrannyTexture" then ok(entry.args.DestinationId ~= 40000, "own hero texture overwritten") end
  end
  eq(g.objects[40000].props.GrannyTexture, "Models/Melinoe/Melinoe_ArachneArmorC", "retail armour kept")
  eq(key(g.objects[40000].outline), "120,200,255", "seat outline still painted")
  eq(view.appearance.traitKept, 1)
  ok(Appearance.line(view.appearance):find("40000:own:2:trait", 1, true), "readback shows the trait")
  -- The trait is gone (a new night): our look comes back on the next frame.
  g.CurrentRun.Hero.Traits = {}
  frame(view, g, 3, 7, allHeroes(), app)
  eq(g.objects[40000].props.GrannyTexture, "Models/Melinoe/Melinoe_ArachneArmorB")
  -- Authority: a seat hero wearing the trait sends that armour above a CLI choice.
  local session = Session.new("serve", 4)
  Session.join(session, "A"); Session.join(session, "B")
  session.appearance = { [2] = { costume = "arachne_h", tint = "rose" } }
  local game = { SeatHero = function(_, seat)
    if seat == 2 then return { Traits = { { Name = "x" }, { Costume = "Models/Melinoe/Melinoe_ArachneArmorE" } } } end
    return { Traits = {} }
  end }
  local field = Server.seatAppearance({ session = session, game = game }, 4)
  eq(field[1].costume, "default")
  eq(field[2].costume, "arachne_e", "trait armour wins")
  eq(key(field[2].color), key(Appearance.TINTS.rose), "the CLI tint stays")
  eq(field[3], false); eq(field[4], false)
  ok(Messages.validSnap2(baseSnap(4, field)), "server field validates")
end)

test("authority snap2 carries app for every held seat; config defaults and CLI choices reach it", function()
  local cenv = loader({ seatAppearance = { { costume = "arachne_g", tint = "lime" } } })
  local CServer = cenv.import("authority/server.lua")
  local session = Session.new("serve", 8)
  for i = 1, 6 do Session.join(session, "P" .. i) end
  session.appearance = { [5] = { costume = "arachne_a", tint = "#00FF00" } }
  local field = CServer.seatAppearance({ session = session, game = {} }, 8)
  for seat = 1, 6 do
    if seat ~= 5 then eq(field[seat].costume, "arachne_g", "config default seat " .. seat) end
  end
  eq(field[5].costume, "arachne_a"); eq(key(field[5].color), "0,255,0,255")
  eq(field[7], false); eq(field[8], false)
  -- viewFrames attaches app to the canonical binary snapshot.
  local CBinWire = cenv.import("protocol/bin_wire.lua")
  local server = setmetatable({ session = session, peers = { { view = Messages.VIEW, bin = CBinWire.VERSION } }, tick = 3,
    game = { ViewSnapshot = function() return baseSnap(8, nil) end, ViewEvents = function() return {} end } }, CServer)
  server.acks = function() return {} end
  local frames = server:viewFrames({})
  ok(frames and frames.binSnap, "binary snap2 produced")
  local decoded = assert(CBinWire.decodeSnap(CBinWire.newDecoder(), frames.binSnap))
  ok(decoded.app, "decoded binary snap2 carries app")
  eq(decoded.app[5].costume, "arachne_a")
  ok(Messages.validSnap2(decoded), "the built binary snap2 validates")
end)

test("CLI appearance: status, set costume and tint, tint only, clear, errors", function()
  local session = Session.new("serve", 6)
  Session.join(session, "A")
  local console = Console.new(session)
  local reply = Console.execute(console, "appearance")
  ok(reply:find("^OK appearance 1=default:0,255,175,255 2=arachne_b"), reply)
  ok(reply:find("6=arachne_e", 1, true), "six seats listed: " .. reply)
  eq(Console.execute(console, "appearance 2 arachne_h gold"), "OK appearance 2=arachne_h:255,205,52,255")
  eq(session.appearance[2].costume, "arachne_h")
  eq(Console.execute(console, "appearance 2 tint #010203"), "OK appearance 2=arachne_h:1,2,3,255")
  eq(Console.execute(console, "appearance 3 arachne_c"), "OK appearance 3=arachne_c:170,110,255,255")
  ok(Console.execute(console, "appearance status"):find("2=arachne_h:1,2,3,255:cli", 1, true))
  eq(Console.execute(console, "appearance 2 clear"), "OK appearance 2=arachne_b:120,200,255,255")
  eq(session.appearance[2], nil)
  ok(Console.execute(console, "appearance 2 nope"):find("^ERR appearance unknown costume"))
  ok(Console.execute(console, "appearance 2 arachne_a mauve"):find("^ERR appearance unknown tint"))
  ok(Console.execute(console, "appearance 7 default"):find("^ERR usage"), "seat beyond capacity")
  local play = Console.new(Session.new("play", 4))
  ok(Console.execute(play, "appearance"):find("^ERR appearance requires local authority"))
end)

test("config: seatAppearance and seatRing are hot-reloadable keys, the ring defaults on", function()
  local cfg = loader({}).import("config.lua")
  eq(cfg.seatRing, true)
  eq(cfg.seatAppearance, nil, "nil = the built-in eight distinct seat looks")
  local reload = {}
  for _, k in ipairs(cfg.KEYS.reload) do reload[k] = true end
  ok(reload.seatAppearance and reload.seatRing, "reload keys")
  eq(Appearance.ringEnabled(cfg), true)
  eq(Appearance.ringEnabled({ seatRing = false }), false)
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
