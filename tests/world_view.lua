-- Snapshot v2 / event stream on the authority: messages, entity keys, Lua
-- wrappers and their reload restore, frame splitting and the watch connection.
--   texlua tests/world_view.lua
-- Runs without a game or luasocket: the stock Lua API and sockets are modeled.

local function loader()
  local env = setmetatable({ _PLUGIN = { plugins_mod_folder_path = "src" } }, { __index = _G })
  env._G = env
  local modules = {}
  function env.import(path)
    if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
    return modules[path]
  end
  return env
end

local env = loader()
local BinWire = env.import("protocol/bin_wire.lua")
local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Tcp = env.import("net/tcp.lua")
local WorldView = env.import("hack/world_view.lua")
local Server = env.import("authority/server.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- ---------------------------------------------------------------- stock model
local function stockGame()
  local g = { calls = {}, positions = {}, names = {}, alive = {}, triggers = {}, _worldTime = 10 }
  g.MapState = { OfferedExitDoors = {}, ActiveObstacles = {} }
  g.LootObjects, g.ActiveEnemies = {}, {}
  for _, name in ipairs(WorldView.WRAPPED) do
    g[name] = function(...)
      g.calls[#g.calls + 1] = { name = name, args = { ... } }
      return name .. ":result"
    end
  end
  function g.Damage(victim, args)
    g.calls[#g.calls + 1] = { name = "Damage" }
    victim.Health = victim.Health - (args.DamageAmount or 0)
    return "damaged"
  end
  g.nextProjectile = 900
  function g.CreateProjectileFromUnit(args)
    g.nextProjectile = g.nextProjectile + 1
    return g.nextProjectile
  end
  function g.GetLocation(args)
    local p = g.positions[args.Id]
    return p and { X = p[1], Y = p[2] }
  end
  function g.IdExists(args) return g.positions[args.Id] ~= nil end
  function g.GetName(args) return g.names[args.Id] end
  function g.GetAngle() return 90 end
  function g.GetProjectileDataValue(args)
    if args.Property == "Speed" then return 900 end
    if args.Property == "Range" then return 600 end
  end
  function g.OnProjectileCreation(handlers) g.triggers.created = handlers[1] end
  function g.OnProjectileDeath(handlers) g.triggers.ended = handlers[1] end
  return g
end

local function authorityGame(maxPlayers)
  local session = Session.new("serve", maxPlayers or 4)
  local game = { session = session }
  function game:BoundGuestUnit() return nil end
  function game:SeatHero(seat) return self:BoundGuestUnit(seat) end
  function game:InputApplied(seat)
    local state = self.guestInputs and self.guestInputs[seat]
    return state and state.sequence or nil
  end
  return game
end

local function actorsIn(inst, heroes, enemies, room)
  room = room or {}
  room.id, room.name = inst, room.name or "F_Combat01"
  room.exitsUnlocked = room.exitsUnlocked or false
  return { heroes = heroes or {}, enemies = enemies or {}, room = room }
end

local function hero(id, seat, x, y)
  return { id = id, kind = "_PlayerUnit", x = x or 0, y = y or 0, hp = 30, maxHp = 30, alive = true, playerId = seat, facing = 270 }
end

local function enemy(id, kind)
  return { id = id, kind = kind or "Brawler", x = 5, y = 6, hp = 255, maxHp = 255, alive = true, facing = 90 }
end

local function byKey(snap)
  local out = {}
  for _, e in ipairs(snap.ents) do out[e.k] = e end
  return out
end

local function entity(snap, id)
  for _, e in ipairs(snap.ents) do
    if e.id == id then return e end
  end
end

-- ------------------------------------------------------------------ messages
test("snap2 and ev2 constructors validate and round-trip through the codec", function()
  local snap = Messages.snap2(12, 61.85, { name = "F_Combat01", inst = 7, exits = false, combat = true },
    { 880, 412, 0, 0 },
    { { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 2, x = 1520, y = 830.5, a = 270, hp = 30, mhp = 30, al = true },
      { k = "7:12", id = 557401, c = "obj", n = "ExitDoor", st = "locked", sub = "door" } },
    { false, { hp = 30, mhp = 30, mp = 60, mmp = 60 }, false, false })
  eq(Messages.validSnap2(snap), true, "snap2")
  local decoded = assert(Codec.decode(Codec.encode(snap)))
  eq(Messages.validSnap2(decoded), true, "decoded snap2")
  eq(decoded.ents[2].st, "locked")
  eq(decoded.hud[2].mp, 60)
  eq(decoded.ack[1], 880)
  local ev = Messages.ev2(13, {
    { k = "anim", e = "7:9", clip = "Enemy_Brawler_MeleeFire", sp = 1 },
    { k = "fx", e = "7:9", op = "create", name = "BrawlerSwipeFx", g = "FX_Standing_Top" },
    { k = "fx", x = 1, y = 2, op = "alpha", val = 0.5 },
    { k = "proj", p = "7:p41", n = "BrawlerMelee", o = "7:9", x = 0, y = 0, a = 90, spd = 900, rng = 600 },
    { k = "pend", p = "7:p41" },
  })
  eq(Messages.validEv2(ev), true, "ev2")
  eq(Messages.validEv2(assert(Codec.decode(Codec.encode(ev)))), true, "decoded ev2")
  -- D104a: retired ev2 kinds (ui, dmg, banner) are strictly rejected.
  eq(Messages.validEv2(Messages.ev2(13, { { k = "dmg", e = "7:3", amt = 12, crit = false } })), false, "retired dmg rejected")
  eq(Messages.validEv2(Messages.ev2(13, { { k = "ui", s = 2, kind = "boon", op = "7/1/1", opts = { "PoseidonWeaponBoon" } } })), false, "retired ui rejected")
  eq(Messages.validEv2(Messages.ev2(13, { { k = "banner", id = 1, kind = "biome", text = "Location_BiomeF" } })), false, "retired banner rejected")
end)

test("v2 validation rejects injected resource names, bad keys and sparse seat arrays", function()
  local function snapWith(e) return Messages.snap2(1, 0, nil, { 0 }, { e }, { false }) end
  local good = { k = "1:1", c = "unit", n = "Brawler" }
  eq(Messages.validSnap2(snapWith(good)), true, "baseline")
  -- bossmp M4: room.tm, the seats' time scale, only in [0, 1).
  local function roomWith(tm)
    return Messages.snap2(1, 0, { name = "I_Boss01", inst = 5, exits = false, combat = true, tm = tm }, { 0 }, {}, { false })
  end
  eq(Messages.validSnap2(roomWith(0.3)), true, "room.tm 0.3")
  eq(Messages.validSnap2(roomWith(nil)), true, "no room.tm")
  for _, bad in ipairs({ 1, 1.5, -0.1, 0 / 0, "0.3" }) do eq(Messages.validSnap2(roomWith(bad)), false, "room.tm " .. tostring(bad)) end
  for _, bad in ipairs({ "Brawler Elite", "a.b", "x;y", "../Maps", "", string.rep("a", 65), "Sp\nawn", 7 }) do
    eq(Messages.validSnap2(snapWith({ k = "1:1", c = "unit", n = bad })), false, "entity n " .. tostring(bad))
    eq(Messages.validEv2(Messages.ev2(1, { { k = "anim", e = "1:1", clip = bad } })), false, "clip " .. tostring(bad))
    eq(Messages.validEv2(Messages.ev2(1, { { k = "fx", e = "1:1", op = "create", name = bad } })), false, "fx name")
    eq(Messages.validEv2(Messages.ev2(1, { { k = "proj", p = "1:p1", n = bad } })), false, "proj n")
  end
  eq(Messages.validResourceName(string.rep("a", 64)), true, "64 chars")
  eq(Messages.validSnap2(snapWith({ k = "1:x", c = "unit" })), false, "bad key")
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "npc" })), false, "bad class")
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "unit", script = "x" })), false, "unknown field")
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "obj", st = "open" })), false, "bad state")
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "unit", x = 0 / 0 })), false, "NaN")
  eq(Messages.validSnap2(Messages.snap2(1, 0, nil, { [2] = 5 }, {}, { false })), false, "sparse ack")
  eq(Messages.validSnap2(Messages.snap2(1, 0, nil, { 0 }, {}, { { hp = 1 } })), false, "partial hud")
  eq(Messages.validEv2(Messages.ev2(1, {})), false, "empty event list")
  eq(Messages.validEv2(Messages.ev2(1, { { k = "pend", p = "1:2" } })), false, "pend needs a projectile key")
  eq(Messages.validEv2(Messages.ev2(1, { { k = "fx", e = "1:1", x = 1, y = 1, op = "alpha", val = 1 } })), false, "fx e and x/y")
  eq(Messages.validEv2(Messages.ev2(1, { { k = "eval", e = "1:1" } })), false, "unknown kind")
  -- hello: view and watch are optional and typed.
  eq(Messages.validHello(Messages.hello("A", nil, 2)), true, "hello view")
  eq(Messages.validHello(Messages.hello("A", nil, 2, true)), true, "hello watch")
  eq(Messages.validHello(Messages.hello("A", nil, 3)), false, "hello view 3")
  eq(Messages.validHello(Messages.hello("A", nil, 2, "yes")), false, "hello watch string")
end)

-- ------------------------------------------------------------------ NPCs
test("D075: the room's NPCs are units without health in a valid snapshot", function()
  local g, game = stockGame(), authorityGame()
  local actors = actorsIn(7, { hero(40, 1) }, { enemy(50) })
  actors.npcs = { { id = 500, kind = "NPC_Nemesis_01", x = 10, y = 20, alive = true, npc = true, facing = 90 } }
  local snap = WorldView.snapshot(game, g, actors, 1, 4, {})
  eq(Messages.validSnap2(snap), true, "valid")
  local e = entity(snap, 500)
  eq(e.c, "unit"); eq(e.n, "NPC_Nemesis_01"); eq(e.hp, nil); eq(e.id, 500)
  local again = WorldView.snapshot(game, g, actors, 2, 4, {})
  eq(Messages.validSnap2(again), true, "still valid on the next snapshot")
  eq(entity(again, 500).k, e.k, "same key")
end)

-- -------------------------------------------------------------- entity keys
test("entity keys are stable within a room and renumber when inst changes", function()
  local g, game = stockGame(), authorityGame()
  local first = WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1) }, { enemy(50), enemy(51) }), 1, 4, {})
  eq(Messages.validSnap2(first), true, "valid")
  eq(entity(first, 40).k, "7:1")
  eq(entity(first, 50).k, "7:2")
  eq(entity(first, 51).k, "7:3")
  eq(first.room.inst, 7)
  g._worldTime = 10.5
  -- Same room, new order and a new arrival: old keys stay, the newcomer gets the next serial.
  local second = WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1, 10, 0) }, { enemy(52), enemy(51), enemy(50) }), 2, 4, {})
  eq(entity(second, 40).k, "7:1")
  eq(entity(second, 50).k, "7:2")
  eq(entity(second, 51).k, "7:3")
  eq(entity(second, 52).k, "7:4")
  eq(entity(second, 40).vx > 0, true, "velocity from the previous snapshot")
  -- A native id reused by a different stock unit is a new entity.
  local reused = WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1) }, { enemy(50, "Guard"), enemy(51), enemy(52) }), 3, 4, {})
  eq(entity(reused, 50).k, "7:5")
  -- An id that left and returned is also new.
  WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1) }, { enemy(52) }), 4, 4, {})
  local back = WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1) }, { enemy(51), enemy(52) }), 5, 4, {})
  eq(entity(back, 51).k, "7:6")
  eq(entity(back, 52).k, "7:4")
  -- New map load: everything renumbers under the new instance.
  local moved = WorldView.snapshot(game, g, actorsIn(8, { hero(40, 1) }, { enemy(50) }), 6, 4, {})
  eq(entity(moved, 40).k, "8:1")
  eq(entity(moved, 50).k, "8:2")
  eq(moved.room.inst, 8)
  -- ack and hud are dense arrays over maxPlayers.
  eq(#moved.ack, 4)
  eq(moved.ack[3], 0)
  eq(moved.hud[1].hp, 30)
  eq(moved.hud[2], false)
end)

test("world objects: door lock state, reward appearance, pickup and breakable destruction", function()
  local g, game = stockGame(), authorityGame()
  g.positions = { [100] = { 1, 1 }, [200] = { 2, 2 }, [300] = { 3, 3 } }
  g.MapState.OfferedExitDoors[100] = { ObjectId = 100, Name = "FieldsExitDoor", ReadyToUse = false }
  g.MapState.ActiveObstacles[200] = { ObjectId = 200, Name = "BreakableF01", GenusName = "Breakable" }
  local before = WorldView.snapshot(game, g, actorsIn(3, { hero(40, 1) }, {}, { encounter = { completed = false } }), 1, 4, {})
  eq(before.room.combat, true)
  eq(entity(before, 100).st, "locked")
  eq(entity(before, 100).sub, "door")
  eq(entity(before, 200).st, "intact")
  eq(entity(before, 300), nil)
  -- Clear: the pot breaks, doors unlock, the boon and a pickup appear.
  g.MapState.ActiveObstacles[200], g.positions[200] = nil, nil
  g.MapState.OfferedExitDoors[100].ReadyToUse = true
  g.LootObjects[300] = { ObjectId = 300, Name = "PoseidonUpgrade" }
  g.positions[301] = { 4, 4 }
  g.MapState.ActiveObstacles[301] = { ObjectId = 301, Name = "HealthDrop", OnUsedFunctionName = "UseConsumableItem" }
  local after = WorldView.snapshot(game, g, actorsIn(3, { hero(40, 1) }, {}, { exitsUnlocked = true, encounter = { completed = true } }), 2, 4, {})
  eq(Messages.validSnap2(after), true, "valid")
  eq(after.room.exits, true)
  eq(after.room.combat, false)
  eq(entity(after, 100).st, "unlocked")
  eq(entity(after, 100).k, entity(before, 100).k, "door keeps its key")
  eq(entity(after, 200).st, "broken")
  eq(entity(after, 200).k, entity(before, 200).k, "broken pot keeps its key")
  eq(entity(after, 200).x, 2, "broken pot keeps its last position")
  eq(entity(after, 300).sub, "loot")
  eq(entity(after, 300).n, "PoseidonUpgrade")
  eq(entity(after, 301).sub, "pickup")
  -- The pickup is taken: it leaves the snapshot.
  g.positions[301] = nil
  local taken = WorldView.snapshot(game, g, actorsIn(3, { hero(40, 1) }, {}), 3, 4, {})
  eq(entity(taken, 301), nil)
  eq(entity(taken, 200).st, "broken")
end)

-- ------------------------------------------------------------------ wrappers
test("wrappers record anim/fx/proj events (and dying state on lethal Damage) and call the originals unchanged", function()
  local g, game = stockGame(), authorityGame()
  local originals = {}
  for _, name in ipairs(WorldView.WRAPPED) do originals[name] = g[name] end
  WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1) }, { enemy(50) }), 1, 4, {})
  for _, name in ipairs(WorldView.WRAPPED) do
    if g[name] == originals[name] then error(name .. " is not wrapped") end
  end
  eq(g.SetAnimation({ Name = "Enemy_Brawler_MeleeFire", DestinationId = 50, SpeedMultiplier = 1.5 }), "SetAnimation:result")
  g.SetAnimation({ Name = "Bad Name", DestinationId = 50 })
  g.CreateAnimation({ Name = "BrawlerSwipeFx", DestinationId = 50, Group = "FX_Standing_Top" })
  g.StopAnimation({ Name = "BrawlerSwipeFx", DestinationId = 50 })
  g.SetAlpha({ Id = 50, Fraction = 0.25, Duration = 0.1 })
  g.SetScale({ Id = 50, Fraction = 1.5 })
  g.SetColor({ Id = 50, Color = { 255, 0, 0, 255 } })
  local victim = { ObjectId = 40, Health = 30, Name = "_PlayerUnit" }
  eq(g.Damage(victim, { DamageAmount = 12, IsCrit = true }), "damaged")
  eq(victim.Health, 18, "stock damage still applied")
  g.Damage(victim, { DamageAmount = 0 })
  local pid = g.CreateProjectileFromUnit({ Name = "BrawlerMelee", Id = 50, Angle = 45 })
  g.triggers.created({ ProjectileId = pid, name = "BrawlerMelee", triggeredById = 50 }) -- same projectile, once
  g.triggers.created({ ProjectileId = 77, name = "ProjectileStaffSwing", triggeredById = 40 })
  g.triggers.ended({ ProjectileId = pid })
  eq(#g.calls, 9, "every original ran once (7 presentation calls, 2 Damage)")
  local snap = WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1) }, { enemy(50) }), 2, 4, {})
  eq(entity(snap, 50).vis, 0.25, "alpha tracked on the entity")
  eq(entity(snap, 50).sc, 1.5, "scale tracked on the entity")
  local messages = WorldView.drain(game)
  eq(#messages, 1, "all events in one tick")
  eq(messages[1].tick, 2, "events carry the next snapshot tick")
  eq(Messages.validEv2(messages[1]), true, "valid ev2")
  local list = messages[1].list
  local kinds = {}
  for _, ev in ipairs(list) do kinds[#kinds + 1] = ev.k .. (ev.op and ("/" .. ev.op) or "") end
  eq(table.concat(kinds, ","), "anim,fx/create,fx/stop,fx/alpha,fx/scale,fx/color,proj,proj,pend")
  eq(list[1].e, "7:2")
  eq(list[1].clip, "Enemy_Brawler_MeleeFire")
  eq(list[1].sp, 1.5)
  eq(list[2].g, "FX_Standing_Top")
  eq(list[6].color[1], 255)
  eq(list[7].p, "7:p1")
  eq(list[7].o, "7:2")
  eq(list[7].a, 45)
  eq(list[7].spd, 900)
  eq(list[7].rng, 600)
  eq(list[8].n, "ProjectileStaffSwing")
  eq(list[9].p, "7:p1")
  eq(game.worldView.rejected, 1, "the injected clip name was rejected")
  eq(#WorldView.drain(game), 0, "drained")
end)

test("hot reload: the new copy's recorders replace the old in one registry layer; restore puts retail back", function()
  local g, game = stockGame(), authorityGame()
  local originals = {}
  for _, name in ipairs(WorldView.WRAPPED) do originals[name] = g[name] end
  WorldView.install(game, g)
  local dispatchers = {}
  for _, name in ipairs(WorldView.WRAPPED) do
    dispatchers[name] = g[name]
    if g[name] == originals[name] then error(name .. " is not hooked") end
  end
  -- A reload imports a fresh copy of the module into a new environment.
  local Reloaded = loader().import("hack/world_view.lua")
  if Reloaded == WorldView then error("expected a separate module copy") end
  local Hooks = env.import("hack/hooks.lua")
  for _ = 1, 3 do
    Reloaded.adopt(game, g)
    game.worldView.module = WorldView -- as if the old copy were back: adopt again
  end
  Reloaded.adopt(game, g)
  local reg = game.worldView.registryOf
  for _, name in ipairs(WorldView.WRAPPED) do
    eq(g[name], dispatchers[name], name .. " keeps its one dispatcher")
    eq(Hooks.depth(reg, g, name), 1, name .. " one layer after reloads")
    eq(Hooks.original(reg, g, name), originals[name], name .. " original is retail")
    eq(table.concat(Hooks.chain(reg, name), ","), "worldView", name .. " one recorder")
  end
  local before = #g.calls
  g.SetAnimation({ Name = "Enemy_Brawler_MeleeFire", DestinationId = 50 })
  eq(#g.calls, before + 1, "retail ran once under the one layer")
  Reloaded.restore(game.worldView, g)
  for _, name in ipairs(WorldView.WRAPPED) do eq(g[name], originals[name], name .. " restored") end
  -- Game:Step adopts on the next update; a play session never installs.
  local Game = env.import("hack/game.lua")
  eq(type(Game.ViewSnapshot), "function")
  local client = setmetatable({ session = Session.new("play") }, { __index = Game })
  eq(client:ViewSnapshot({}, 1, {}), nil, "play session gets no snap2")
end)

-- ------------------------------------------------------------------- splitting
test("oversized frames split by entity and every part stays under MAX_BYTES", function()
  local ents = {}
  for index = 1, 1000 do
    ents[index] = { k = "9:" .. index, id = 100000 + index, c = "obj", n = string.rep("N", 60), sub = "breakable",
      st = "intact", x = index * 1.123456789, y = index * 2.987654321 }
  end
  local snap = Messages.snap2(5, 1.5, { name = "F_Combat01", inst = 9, exits = false, combat = true },
    { 1, 2, 3, 4 }, ents, { false, false, false, false })
  local whole = #Codec.encode(snap)
  if whole <= Codec.MAX_BYTES then error("fixture too small: " .. whole) end
  local parts = WorldView.split(snap)
  if #parts < 2 then error("expected a split") end
  local total, seen = 0, {}
  for index, part in ipairs(parts) do
    local bytes = #Codec.encode(part)
    if bytes >= Codec.MAX_BYTES then error("part " .. index .. " is " .. bytes .. " bytes") end
    eq(Messages.validSnap2(part), true, "part valid")
    eq(part.part, index)
    eq(part.parts, #parts)
    eq(part.tick, 5)
    eq(part.room.inst, 9)
    for _, e in ipairs(part.ents) do
      if seen[e.k] then error("duplicate " .. e.k) end
      seen[e.k] = true
    end
    total = total + #part.ents
  end
  eq(total, 1000, "no entity lost")
  local list = {}
  for index = 1, 1000 do list[index] = { k = "anim", e = "9:" .. index, clip = string.rep("C", 64), sp = 1.25 } end
  local events = WorldView.split(Messages.ev2(6, list))
  local count = 0
  for _, part in ipairs(events) do
    if #Codec.encode(part) > WorldView.EVENT_LIMIT then error("ev2 part over 32 KB: " .. #Codec.encode(part)) end
    eq(Messages.validEv2(part), true, "ev2 part valid")
    count = count + #part.list
  end
  eq(count, 1000)
  eq(#WorldView.split(Messages.ev2(6, { list[1] })), 1, "small frame unchanged")
  -- Small events over the item limit split too (1216 alpha events seen at a live hub load).
  local many = {}
  for index = 1, 1216 do many[index] = { k = "fx", e = "2:" .. index, op = "alpha", val = 1 } end
  local burst = WorldView.split(Messages.ev2(7, many))
  eq(#burst, 2, "split by count")
  for _, part in ipairs(burst) do eq(Messages.validEv2(part), true, "count-split part valid") end
end)

-- ------------------------------------------------------------- server / watch
local function header(length)
  return string.char(math.floor(length / 16777216), math.floor(length / 65536) % 256,
    math.floor(length / 256) % 256, length % 256)
end

local function frame(msg)
  local bytes = Codec.encode(msg)
  return header(#bytes) .. bytes
end

local function frames(data)
  local out, index = {}, 1
  while index + 3 <= #data do
    local a, b, c, d = data:byte(index, index + 3)
    local length = ((a * 256 + b) * 256 + c) * 256 + d
    out[#out + 1] = assert(Codec.decode(data:sub(index + 4, index + 3 + length)))
    index = index + 4 + length
  end
  return out
end

local function socketApi()
  local api = { queue = {}, now = 0 }
  function api.gettime() return api.now end
  function api.tcp()
    local listener = {}
    function listener:bind() return true end
    function listener:listen() return true end
    function listener:settimeout() return true end
    function listener:getsockname() return "127.0.0.1", 27780 end
    function listener:close() end
    function listener:accept()
      local client = table.remove(api.queue, 1)
      if client then return client end
      return nil, "timeout"
    end
    return listener
  end
  function api.connect(msg)
    local conn = { incoming = msg and frame(msg) or "", sent = "" }
    local rSock = { incoming = "" }
    function rSock:settimeout() return true end
    function rSock:receive(n)
      local b = self.incoming:sub(1, n)
      self.incoming = self.incoming:sub(#b + 1)
      if #b == n then return b end
      return nil, "timeout", b
    end
    function rSock:send(d) return #d end
    function rSock:close() end
    local reader = assert(Tcp.attach(rSock))
    reader.autoResync = false
    function conn:settimeout() return true end
    function conn:receive(n)
      local bytes = self.incoming:sub(1, n)
      self.incoming = self.incoming:sub(#bytes + 1)
      if #bytes == n then return bytes end
      return nil, "timeout", bytes
    end
    function conn:send(data) self.sent = self.sent .. data; return #data end
    function conn:close() self.closed = true end
    function conn:read()
      rSock.incoming = rSock.incoming .. self.sent
      self.sent = ""
      local out = {}
      while true do
        local batch = reader:drain()
        if #batch == 0 then break end
        for _, it in ipairs(batch) do out[#out + 1] = it.msg end
      end
      return out
    end
    api.queue[#api.queue + 1] = conn
    return conn
  end
  return api
end

local function liveServer(allowWatch)
  local api, g = socketApi(), stockGame()
  local game = authorityGame(4)
  game.inputSequences = {}
  function game:ReadActors()
    local heroes = {}
    for seat, slot in pairs(self.session.slots) do
      if Session.slotOnline(slot) then
        heroes[#heroes + 1] = hero(40 + seat, seat)
        heroes[#heroes].displayName = slot.name -- as Game:ReadHeroes (appendHero)
      end
    end
    return { heroes = heroes, enemies = { enemy(50) }, room = { id = 2, name = "F_Combat01", exitsUnlocked = false, leaving = false } }
  end
  function game:SubmitInput(_, seat)
    self.inputSequences[seat] = (self.inputSequences[seat] or 0) + 1
    return true
  end
  function game:ViewSnapshot(actors, tick, ack) return WorldView.snapshot(self, g, actors, tick, 4, ack) end
  function game:ViewEvents() return WorldView.drain(self) end
  local server = assert(Server.live(api, 27780, game))
  server.allowWatch = allowWatch
  return server, api, game, g
end

local function kinds(list)
  local out = {}
  for _, msg in ipairs(list) do out[#out + 1] = msg.t end
  return table.concat(out, ",")
end

test("watch connections are refused unless allowWatch is set", function()
  local server, api = liveServer(false)
  local conn = api.connect(Messages.hello("Recorder", nil, 2, true, BinWire.VERSION))
  server:step()
  local replies = conn:read()
  eq(replies[1].t, "error")
  eq(replies[1].reason, "watch connections are disabled")
  eq(Session.count(server.session), 0, "no seat taken")
  -- The default comes from the plugin config, which ships with allowWatch = false.
  local shipped = assert(loadfile("src/config.lua"))()
  eq(shipped.allowWatch, false)
end)

test("a watch connection takes no seat and four players keep seats 1-4", function()
  local server, api = liveServer(true)
  local watch = api.connect(Messages.hello("Recorder", nil, 2, true, BinWire.VERSION))
  server:step()
  eq(watch:read()[1].watch, true, "watch welcome")
  local players = {}
  for index = 1, 4 do
    players[index] = api.connect(Messages.hello("P" .. index, nil, 2, nil, BinWire.VERSION))
    server:step()
  end
  for index = 1, 4 do
    local welcome = players[index]:read()[1]
    eq(welcome.t, "welcome")
    eq(welcome.playerId, index, "seat for P" .. index)
  end
  eq(Session.count(server.session), 4)
  server:step()
  -- Every player and the watcher get snap2 only (no v1 snapshot), with the seat names.
  local v2 = players[2]:read()
  eq(kinds(players[1]:read()), "snap2")
  eq(kinds(v2), "snap2")
  local cleanV2 = {}
  for k, v in pairs(v2[1]) do if k ~= "_binWire" and k ~= "_lane1" and k ~= "_lane1Meta" then cleanV2[k] = v end end
  eq(Messages.validSnap2(cleanV2), true, "player snap2 valid")
  eq(table.concat(v2[1].names, ","), "P1,P2,P3,P4", "seat names")
  local watched = watch:read()
  eq(#watched >= 4, true, "watcher received the earlier steps too")
  eq(watched[#watched].t, "snap2")
  eq(#watched[#watched].ents, 5, "four heroes and one enemy")
  -- A fifth player is still refused: the watcher does not free or take capacity.
  local fifth = api.connect(Messages.hello("P5", nil, 2, nil, BinWire.VERSION))
  server:step()
  eq(fifth:read()[1].reason, "full")
  -- A connection that does not declare view 2 is refused.
  local legacy = api.connect(Messages.hello("Old"))
  server:step()
  eq(legacy:read()[1].reason, "invalid hello, protocol or view (view 2 required)")
  -- A non-binary hello without bin = BinWire.VERSION is refused cleanly.
  local noBin = api.connect(Messages.hello("NoBin", nil, 2))
  server:step()
  eq(noBin:read()[1].reason, "unsupported_bin_version")
end)

test("a watch connection that sends input is refused and closed", function()
  local server, api = liveServer(true)
  local watch = api.connect(Messages.hello("Recorder", nil, 2, true, BinWire.VERSION))
  server:step()
  watch:read()
  local env = Messages.env(1, 1, 1, 0, 1, 1.0)
  watch.incoming = frame(Messages.ePose(env, { x = 1, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 }))
  server:step()
  local replies = watch:read()
  eq(replies[1].t, "error")
  eq(replies[1].reason, "watch connection is read-only")
  api.now = api.now + 3
  server:step()
  eq(watch.closed, true, "closed after the error")
  eq(#server.peers, 0)
end)

test("ev2 is split once and broadcast identically to all view peers without per-peer copy", function()
  local server, api, game, g = liveServer(true)
  local watch = api.connect(Messages.hello("Recorder", nil, 2, true, BinWire.VERSION))
  local p1 = api.connect(Messages.hello("P1", nil, 2, nil, BinWire.VERSION))
  server:step()
  local p2 = api.connect(Messages.hello("P2", nil, 2, nil, BinWire.VERSION))
  server:step()
  watch:read(); p1:read(); p2:read()
  -- D137 boundary E_POSE accepted by Adjudicate and shared ev2 broadcast identically to all peers/watchers.
  local env1 = Messages.env(2, 1, 1, 0, 41, 1.0)
  local env2 = Messages.env(2, 1, 1, 0, 42, 1.03)
  p2.incoming = frame(Messages.ePose(env1, { x = 10, y = 0, z = 0, vx = 100, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 1 }))
    .. frame(Messages.ePose(env2, { x = 12, y = 0, z = 0, vx = 100, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 1 }))
  server:step()
  p2:read(); p1:read(); watch:read()
  g.SetAnimation({ Name = "Enemy_Brawler_MeleeFire", DestinationId = 50 })
  server:step()
  local a, b, w = p1:read(), p2:read(), watch:read()
  -- D137 3-lane priority: Lane 0 (ev2) preempts Lane 1 (snap2) on wire flush.
  eq(kinds(a), "ev2,snap2")
  eq(#a[1].list, 1)
  eq(a[1].list[1].k, "anim")
  eq(#b[1].list, 1)
  eq(b[1].list[1].k, "anim")
  eq(#w[1].list, 1, "watcher gets the same shared ev2")
end)

test("D135 hudFor exposes ally wpn, ls, and filtered/sorted tr within protocol limits", function()
  local g, game = stockGame(), authorityGame()
  g.WeaponSets = { HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponDagger" } }
  local units = {
    [1] = {
      Mana = 35, MaxMana = 50,
      Weapons = { WeaponBlink = true, WeaponStaffSwing = true },
      LastStands = { {}, {} },
      Traits = {
        { Name = "DummyWeaponTrait" },
        { Name = "HiddenInternalBuff", Hidden = true },
        { Name = "ZeusWeaponBoon" },
        { Name = "ApolloSpecialBoon" },
        { Name = "ApolloSpecialBoon" }, -- duplicate name deduplicated
        { Name = "PoseidonDashBoon" },
      },
    },
  }
  game.SeatHero = function(_, seat) return units[seat] end
  local snap = WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1), hero(41, 2) }, {}), 1, 4, {})
  eq(Messages.validSnap2(snap), true, "snap2 with hud.wpn/ls/tr valid")
  local h1 = snap.hud[1]
  eq(h1.wpn, "WeaponStaffSwing")
  eq(h1.ls, 2)
  eq(table.concat(h1.tr, ","), "ApolloSpecialBoon,PoseidonDashBoon,ZeusWeaponBoon", "DummyWeapon* and Hidden filtered, sorted")
  eq(snap.hud[2].wpn, nil, "missing unit keeps legacy hud shape")
  eq(snap.hud[2].ls, nil)
  eq(snap.hud[2].tr, nil)
  local decoded = assert(Codec.decode(Codec.encode(snap)))
  eq(Messages.validSnap2(decoded), true, "codec roundtrip valid")
  eq(decoded.hud[1].wpn, "WeaponStaffSwing")
  eq(decoded.hud[1].ls, 2)
  eq(table.concat(decoded.hud[1].tr, ","), "ApolloSpecialBoon,PoseidonDashBoon,ZeusWeaponBoon")

  -- Protocol validation bounds on hud.wpn / hud.ls / hud.tr
  local badWpn = Messages.snap2(1, 0, nil, { 0 }, {}, { { hp = 10, mhp = 10, mp = 0, mmp = 0, wpn = "bad wpn" } })
  eq(Messages.validSnap2(badWpn), false, "bad hud.wpn rejected")
  local badLs = Messages.snap2(1, 0, nil, { 0 }, {}, { { hp = 10, mhp = 10, mp = 0, mmp = 0, ls = 21 } })
  eq(Messages.validSnap2(badLs), false, "hud.ls > 20 rejected")
  local tooMany = {}
  for i = 1, 17 do tooMany[i] = "Trait" .. i end
  local badTr = Messages.snap2(1, 0, nil, { 0 }, {}, { { hp = 10, mhp = 10, mp = 0, mmp = 0, tr = tooMany } })
  eq(Messages.validSnap2(badTr), false, "hud.tr > 16 rejected")
end)

test("SpawnObstacle wrapper strips H2TView before calling C++ luabind while keeping H2TView exclusion from tempAnchors", function()
  local g, game = stockGame(), authorityGame()
  local receivedArgs = nil
  function g.SpawnObstacle(args)
    receivedArgs = args
    if args.H2TView ~= nil then
      error("C++ luabind rejects unknown H2TView property")
    end
    return 9876
  end
  WorldView.snapshot(game, g, actorsIn(7, { hero(40, 1) }, {}), 1, 4, {})
  local callerArgs = {
    Name = "InvisibleTarget",
    Group = "Scripting",
    LocationX = 5869,
    LocationY = 8717,
    H2TView = true,
  }
  local spawnedId = g.SpawnObstacle(callerArgs)
  eq(spawnedId, 9876, "SpawnObstacle succeeded without luabind error")
  eq(receivedArgs ~= nil and receivedArgs.H2TView, nil, "H2TView stripped before C++ SpawnObstacle")
  eq(callerArgs.H2TView, true, "caller table not mutated")
  local wv = game.worldView
  eq(wv and wv.tempAnchors and wv.tempAnchors[9876] or nil, nil, "H2TView probe excluded from tempAnchors")
end)

test("WorldView preserves authoritative hero authVx/authVy across phase-slip ticks without false zero-velocity MelinoeStop", function()
  local g, game = stockGame(), authorityGame()
  g._worldTime = 1.000
  local h1 = hero(40, 2)
  h1.x, h1.y = 5911.0, 8729.0
  WorldView.snapshot(game, g, actorsIn(7, { h1 }, {}), 1, 4, {})

  -- Tick 2: normal motion -> finite-difference velocity
  g._worldTime = 1.033
  local h2 = hero(40, 2)
  h2.x, h2.y, h2.authVx, h2.authVy = 5927.0, 8737.0, 480.0, 240.0
  local s2 = WorldView.snapshot(game, g, actorsIn(7, { h2 }, {}), 2, 4, {})
  assert((s2.ents[1].vx or 0) > 400 and (s2.ents[1].vy or 0) > 200, "tick 2 reports moving velocity")

  -- Tick 3: even if coordinate quantized/repeated on an asynchronous sub-step while authVx/authVy is active,
  -- snap2 preserves non-zero velocity so Present.step never emits a spurious 1-tick MelinoeStop!
  g._worldTime = 1.066
  local h3 = hero(40, 2)
  h3.x, h3.y, h3.authVx, h3.authVy = 5927.0, 8737.0, 480.0, 240.0
  local s3 = WorldView.snapshot(game, g, actorsIn(7, { h3 }, {}), 3, 4, {})
  eq(s3.ents[1].vx, 480, "preserves authVx across zero-delta phase slip")
  eq(s3.ents[1].vy, 240, "preserves authVy across zero-delta phase slip")

  -- Tick 4: actual stop (authVx/authVy nil) immediately reports vx=0, vy=0
  g._worldTime = 1.100
  local h4 = hero(40, 2)
  h4.x, h4.y = 5927.0, 8737.0
  local s4 = WorldView.snapshot(game, g, actorsIn(7, { h4 }, {}), 4, 4, {})
  eq(s4.ents[1].vx or 0, 0, "actual stop emits vx=0")
  eq(s4.ents[1].vy or 0, 0, "actual stop emits vy=0")
end)

print(("world_view: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
