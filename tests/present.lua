-- D041: gameplay state in snap2 (act, hitT, projectile entities) and the
-- guest's state -> clip derivation (client/present.lua), offline.
--   lua tests/present.lua                 fixture extracts of the stock data
--   lua tests/present.lua <Content/Scripts>  also the installed SJSON files (local tier)
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]present%.lua$") or "."
local scripts = arg and arg[1]

local function loader()
  local env = setmetatable({ _PLUGIN = { plugins_mod_folder_path = "src" } }, { __index = _G })
  env._G = env
  local modules = {}
  function env.import(path)
    if not modules[path] then modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))() end
    return modules[path]
  end
  return env
end

local env = loader()
local Messages = env.import("protocol/messages.lua")
local Present = env.import("client/present.lua")
local View = env.import("client/view.lua")
local WorldView = env.import("hack/world_view.lua")
local Session = env.import("protocol/session.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name); print(tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- ------------------------------------------------------- stock data extracts
-- Field values copied from the installed game (Content/Game/*.sjson,
-- Content/Scripts/EnemyData_*.lua, WeaponData_*.lua, HeroData.lua).
local SJSON = {
  ["Game/Units/Enemies.sjson"] = [[
{ Units = [
	{
		Name = "1_BaseEnemy"
		DefaultAngle = 270.0
		Speed = 400.0
		Life = { TriggerOnHit = true }
	}
	/* Mage */
	{
		Name = "Mage"
		InheritFrom = "1_BaseEnemy"
		StartGraphic = "Enemy_Mage_MoveStart"
		MoveGraphic = "Enemy_Mage_Move"
		StopGraphic = "Enemy_Mage_MoveStop"
		Thing = { Graphic = "Enemy_Mage_Idle" }
	}
	{
		Name = "Guard"
		InheritFrom = "1_BaseEnemy"
		MoveGraphic = "Enemy_Guard_Move"
		StartGraphic = "Enemy_Guard_MoveStart"
		StopGraphic = "Enemy_Guard_MoveStop"
		Thing = { Graphic = "Enemy_Guard_Idle" }
	}
	{
		Name = "Brawler"
		InheritFrom = "1_BaseEnemy"
		MoveGraphic = "Enemy_Brawler_Move"
		Speed = 160.0
		StopGraphic = "null"
		Thing =
		{
			GrannyModel = "Brawler_Mesh"
			Graphic = "Enemy_Brawler_Idle"
			Points = [ { X = 0 Y = 32 } { X = 64 Y = 0 } ]
		}
	}
	{
		Name = "Brawler_Elite"
		InheritFrom = "Brawler"
		Speed = 280.0
	}
] }
]],
  ["Game/Units/PlayerUnits.sjson"] = [[
{ Units = [
	{
		Name = "1_BasePlayerUnit"
		PlayerControlled = true
	}
	{
		Name = "_PlayerUnit"
		InheritFrom = "1_BasePlayerUnit"
		MoveGraphic = "MelinoeRun"
		StartGraphic = "MelinoeStart"
		StopGraphic = "MelinoeStop"
		Thing = { GrannyModel = "Melinoe_Mesh" Graphic = "MelinoeIdle" Scale = 0.7 }
	}
] }
]],
  ["Game/Weapons/PlayerWeapons.sjson"] = [[
{ Weapons = [
	{
		Name = "WeaponBlink"
		ChargeStartAnimation = "MelinoeDashStart"
		FireGraphic = "MelinoeDash"
	}
	{
		Name = "WeaponStaffSwing"
		ChargeStartAnimation = "Melinoe_Staff_Attack1_Start"
		FireGraphic = "Melinoe_Staff_Attack1_Fire"
	}
	{
		Name = "WeaponStaffSwing2"
		ChargeStartAnimation = "Melinoe_Staff_Attack2_Start"
		FireGraphic = "Melinoe_Staff_Attack2_Fire"
	}
	{
		Name = "WeaponStaffDash"
		InheritFrom = "WeaponStaffSwing"
		ChargeStartAnimation = "Melinoe_Staff_AttackDash1_Start"
		FireGraphic = "Melinoe_Staff_AttackDash1_Fire"
	}
	{
		Name = "WeaponCast"
		ChargeStartAnimation = "Melinoe_Cast_Start"
		FireGraphic = "null"
	}
] }
]],
}

local function fixtureReader(relative) return SJSON[relative] end

local function stockTables()
  return {
    HeroData = { DamagedAnimation = "MelinoeGetHit" },
    EnemyData = {
      Brawler = { Name = "Brawler", ActivateAnimation = "Enemy_Brawler_Spawn", DeathAnimation = "Enemy_Brawler_Death",
        DeathFx = "EnemyDeathFxIris", WeaponOptions = { "BrawlerMelee" }, DefaultAIData = {},
        StunAnimations = { Default = "Enemy_Brawler_HitStun", Heavy = "Enemy_Brawler_HitStunLong" } },
      Guard = { Name = "Guard", DeathAnimation = "Enemy_Guard_Death", WeaponOptions = { "GuardMelee" }, DefaultAIData = {},
        StunAnimations = { Default = "Enemy_Guard_HitStun" } },
      Mage = { Name = "Mage", ActivateAnimation = "Enemy_Mage_Spawn", DeathAnimation = "Enemy_Mage_Death",
        WeaponOptions = { "MageRanged" }, DefaultAIData = {}, StunAnimations = { Default = "Enemy_Mage_HitStun" } },
    },
    WeaponData = {
      BrawlerMelee = { AIData = { PreAttackAnimation = "Enemy_Brawler_MeleePreAttack", FireAnimation = "Enemy_Brawler_MeleeFire",
        PostAttackAnimation = "Enemy_Brawler_MeleeReturnToIdle" } },
      GuardMelee = { AIData = { PreAttackAnimation = "Enemy_Guard_MeleePreAttack", FireAnimation = "Enemy_Guard_MeleeFire",
        PostAttackAnimation = "Enemy_Guard_MeleeReturnToIdle" } },
      MageRanged = { AIData = { PreAttackAnimation = "Enemy_Mage_CastPreAttack", FireAnimation = "Enemy_Mage_CastFire" } },
    },
  }
end

-- ------------------------------------------------------------------- SJSON --

test("the SJSON reader parses the stock subset and resolves InheritFrom", function()
  local parsed = assert(Present.parseSjson(SJSON["Game/Units/Enemies.sjson"]))
  eq(#parsed.Units, 5)
  eq(parsed.Units[4].Thing.Points[2].X, 64)
  local P = Present.new(fixtureReader)
  local d = Present.unit(P, stockTables(), "unit", "Brawler_Elite")
  eq(d.move, "Enemy_Brawler_Move", "inherited MoveGraphic")
  eq(d.idle, "Enemy_Brawler_Idle", "inherited Thing.Graphic")
  eq(d.stop, nil, "\"null\" is no clip")
  eq(select(2, Present.parseSjson("{ A = [ 1 ")) ~= nil, true, "unterminated input is an error")
  local hero = Present.unit(P, stockTables(), "hero", "_PlayerUnit")
  eq(hero.start, "MelinoeStart"); eq(hero.hit, "MelinoeGetHit")
  eq(Present.weapon(P, stockTables(), hero, "WeaponStaffSwing").fire, "Melinoe_Staff_Attack1_Fire")
  eq(Present.weapon(P, stockTables(), hero, "WeaponCast").fire, nil, "FireGraphic null")
end)

-- -------------------------------------------------------------- rule by rule

local function ent(fields)
  local e = { k = "7:9", c = "unit", n = "Brawler", x = 0, y = 0, hp = 255, mhp = 255, al = true }
  for k, v in pairs(fields or {}) do e[k] = v end
  return e
end

-- Runs Present.step over a list of entity states (one per tick from 100).
local function run(states, c)
  local P, g, prev, out = Present.new(fixtureReader), stockTables(), nil, {}
  for i, state in ipairs(states) do
    prev = Present.step(P, g, state, prev, 99 + i)
    out[i] = prev
  end
  return out
end

test("rule: velocity 0 -> non-0 plays the start graphic (chains to move), non-0 -> 0 the stop graphic", function()
  local r = run({ ent({ n = "Guard" }), ent({ n = "Guard", vx = 100 }), ent({ n = "Guard", vx = 100 }), ent({ n = "Guard" }) })
  eq(r[1].clip, "Enemy_Guard_Idle"); eq(r[1].cause, "still")
  eq(r[2].clip, "Enemy_Guard_MoveStart"); eq(r[2].field, "Enemies.sjson:Guard.StartGraphic")
  eq(r[3].clip, "Enemy_Guard_MoveStart", "no restart while moving")
  eq(r[4].clip, "Enemy_Guard_MoveStop")
  -- Without Start/Stop graphics: Move and idle.
  r = run({ ent(), ent({ vy = -50 }), ent() })
  eq(r[2].clip, "Enemy_Brawler_Move"); eq(r[3].clip, "Enemy_Brawler_Idle")
end)

test("rule: act phases play the weapon's clips (AI enemy and peer hero)", function()
  local function act(w, ph, t0) return { w = w, ph = ph, t0 = t0 } end
  local r = run({ ent(), ent({ act = act("BrawlerMelee", "charge", 101) }), ent({ act = act("BrawlerMelee", "fire", 102) }),
    ent({ act = act("BrawlerMelee", "recover", 103) }), ent(), ent({ act = act("Brawler", "spawn", 105) }) })
  eq(r[2].clip, "Enemy_Brawler_MeleePreAttack"); eq(r[2].field, "AIData.PreAttackAnimation"); eq(r[2].cause, "act")
  eq(r[3].clip, "Enemy_Brawler_MeleeFire"); eq(r[4].clip, "Enemy_Brawler_MeleeReturnToIdle")
  eq(r[5].clip, "Enemy_Brawler_Idle", "act over: back to idle, not a stop graphic")
  eq(r[6].clip, "Enemy_Brawler_Spawn"); eq(r[6].field, "EnemyData.ActivateAnimation")
  -- Mage has no PostAttackAnimation: recover falls back to locomotion.
  r = run({ ent({ n = "Mage", act = act("MageRanged", "recover", 100) }) })
  eq(r[1].clip, "Enemy_Mage_Idle")
  local hero = function(f) local e = ent(f); e.c, e.n, e.s = "hero", "_PlayerUnit", 1; return e end
  r = run({ hero({ vx = 300 }), hero({ act = act("WeaponStaffSwing", "charge", 101) }),
    hero({ act = act("WeaponStaffSwing", "fire", 102) }), hero({ act = act("WeaponBlink", "fire", 103), vx = 900 }) })
  eq(r[1].clip, "MelinoeRun")
  eq(r[2].clip, "Melinoe_Staff_Attack1_Start"); eq(r[2].field, "PlayerWeapons.sjson:WeaponStaffSwing.ChargeStartAnimation")
  eq(r[3].clip, "Melinoe_Staff_Attack1_Fire"); eq(r[3].field, "PlayerWeapons.sjson:WeaponStaffSwing.FireGraphic")
  eq(r[4].clip, "MelinoeDash", "a newer act wins over the velocity change of the dash")
end)

test("rule: an hp drop (hitT) plays the hit clip, a newer act or move replaces it; al false plays death and its fx once", function()
  local r = run({ ent(), ent({ hp = 240, hitT = 101 }), ent({ hp = 240, hitT = 101 }),
    ent({ hp = 240, hitT = 101, act = { w = "BrawlerMelee", ph = "charge", t0 = 103 } }),
    ent({ hp = 200, hitT = 104, act = { w = "BrawlerMelee", ph = "charge", t0 = 103 } }),
    ent({ hp = 0, hitT = 105, al = false }), ent({ hp = 0, hitT = 105, al = false }) })
  eq(r[2].clip, "Enemy_Brawler_HitStun"); eq(r[2].field, "EnemyData.StunAnimations.Default")
  eq(r[3].clip, "Enemy_Brawler_HitStun")
  eq(r[4].clip, "Enemy_Brawler_MeleePreAttack")
  eq(r[5].clip, "Enemy_Brawler_HitStun", "a hit after the charge interrupts it")
  eq(r[6].clip, "Enemy_Brawler_Death"); eq(r[6].deathFx, "EnemyDeathFxIris")
  eq(r[7].clip, "Enemy_Brawler_Death"); eq(r[7].deathFx, nil, "fx only on the change")
  local hero = run({ { k = "7:3", c = "hero", n = "_PlayerUnit", s = 1, hp = 20, hitT = 100, al = true } })
  eq(hero[1].clip, "MelinoeGetHit"); eq(hero[1].field, "HeroData.DamagedAnimation")
  -- A down seat (D026): retail heroes have no death clip; the puppet hides, and shows when alive again.
  local down = run({ { k = "7:3", c = "hero", n = "_PlayerUnit", s = 1, hp = 1, al = true },
    { k = "7:3", c = "hero", n = "_PlayerUnit", s = 1, hp = 0, hitT = 101, al = false },
    { k = "7:3", c = "hero", n = "_PlayerUnit", s = 1, hp = 1, al = true } })
  eq(down[1].hidden, nil); eq(down[2].hidden, true, "down hero hidden"); eq(down[2].cause, "down")
  eq(down[3].hidden, nil, "alive again: shown")
end)

test("join: the first snapshot alone gives the current clip, without any event", function()
  eq(run({ ent({ vx = 10 }) })[1].clip, "Enemy_Brawler_Move", "moving: move graphic, no start")
  eq(run({ ent({ n = "Guard" }) })[1].clip, "Enemy_Guard_Idle")
  eq(run({ ent({ act = { w = "BrawlerMelee", ph = "fire", t0 = 90 }, vx = 700 }) })[1].clip, "Enemy_Brawler_MeleeFire")
  eq(run({ ent({ al = false }) })[1].clip, "Enemy_Brawler_Death")
  eq(run({ ent({ al = false }) })[1].deathFx, nil, "no fx for a death that was not seen")
end)

-- --------------------------------------------------------------- the view --

local function world()
  local objects, nextId = {}, 900000
  local g = stockTables()
  g.SessionState, g.SessionMapState = { MapLoads = 1 }, {}
  g.ObstacleData = {}
  g.objects, g.anims, g.fx = objects, {}, {}
  local function spawn(kind, args)
    nextId = nextId + 1
    objects[nextId] = { kind = kind, name = args.Name, X = args.LocationX or 0, Y = args.LocationY or 0 }
    return nextId
  end
  g.IdExists = function(args) return objects[args.Id] ~= nil end
  g.SpawnUnit = function(args) return spawn("unit", args) end
  g.SpawnObstacle = function(args) return spawn("obstacle", args) end
  g.Destroy = function(args) objects[args.Id] = nil end
  g.Teleport = function(args) objects[args.Id].X, objects[args.Id].Y = args.OffsetX, args.OffsetY end
  g.SetAngle = function(args) objects[args.Id].angle = args.Angle end
  g.SetGoalAngle = g.SetAngle
  g.SetAnimation = function(args)
    objects[args.DestinationId].clip = args.Name
    g.anims[#g.anims + 1] = args.DestinationId .. ":" .. args.Name
  end
  g.CreateAnimation = function(args) g.fx[#g.fx + 1] = args.DestinationId .. ":" .. args.Name end
  g.GetName = function(args) return objects[args.Id] and objects[args.Id].name end
  g.GetLocation = function(args) local o = objects[args.Id]; return o and { X = o.X, Y = o.Y } end
  for _, name in ipairs({ "SetThingProperty", "SetUnitProperty", "SetScale", "RemoveFromGroup", "UseableOff",
    "SetInvulnerable", "Activate", "LoadPackages" }) do g[name] = function() end end
  objects[40000] = { kind = "map", name = "_PlayerUnit", X = 0, Y = 0 }
  return g
end

local function snap(tick, ents)
  return { t = "snap2", v = 2, tick = tick, time = 10 + (tick - 100) * 0.05,
    room = { name = "F_Combat01", inst = 7, exits = false, combat = true },
    ack = { 0, 0 }, hud = { false, { hp = 30, mhp = 30, mp = 0, mmp = 0 } }, ents = ents }
end

local function copy(t)
  if type(t) ~= "table" then return t end
  local out = {}
  for k, v in pairs(t) do out[k] = copy(v) end
  return out
end

-- A 3 s fight: the Brawler walks, attacks (charge, fire, recover), is hit,
-- walks again and dies; the peer hero runs, swings the staff and dashes; one
-- projectile lives 0.5 s; the own hero (seat 2) fires one too. Events are the
-- ev2 the authority would send next to it (anim, proj, pend, dmg).
local function fight()
  local frames, events = {}, {}
  for i = 0, 60 do
    local tick = 100 + i
    local brawler = { k = "7:9", id = 40388, c = "unit", n = "Brawler", x = 100 + i, y = 200, a = 90, hp = 255, mhp = 255, al = true }
    if i < 10 or (i >= 40 and i < 50) then brawler.vx = 20 end
    if i >= 15 and i < 20 then brawler.act = { w = "BrawlerMelee", ph = "charge", t0 = 115 } end
    if i >= 20 and i < 24 then brawler.act = { w = "BrawlerMelee", ph = "fire", t0 = 120 }; brawler.vx = 700 end
    if i >= 24 and i < 32 then brawler.act = { w = "BrawlerMelee", ph = "recover", t0 = 124 } end
    if i >= 35 then brawler.hp, brawler.hitT = 120, 135 end
    if i >= 55 then brawler.hp, brawler.al = 0, false end
    local peer = { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = 300, y = 300, a = 0, hp = 30, mhp = 30, al = true }
    if i < 8 then peer.vx = 540 end
    if i >= 12 and i < 14 then peer.act = { w = "WeaponStaffSwing", ph = "charge", t0 = 112 } end
    if i >= 14 and i < 24 then peer.act = { w = "WeaponStaffSwing", ph = "fire", t0 = 114 } end
    if i >= 30 and i < 40 then peer.act = { w = "WeaponBlink", ph = "fire", t0 = 130 }; peer.vx = 900 end
    local own = { k = "7:4", id = 40212, c = "hero", n = "_PlayerUnit", s = 2, x = 0, y = 0, a = 0, hp = 30, mhp = 30, al = true }
    local ents = { brawler, peer, own }
    if i >= 20 and i < 30 then
      ents[#ents + 1] = { k = "7:p1", c = "proj", n = "BrawlerMelee", o = "7:9", x = 100 + (i - 20) * 45, y = 200, a = 0, spd = 900, rng = 600, t0 = 120 }
    end
    if i >= 22 and i < 26 then
      ents[#ents + 1] = { k = "7:p2", c = "proj", n = "StaffProj", o = "7:4", x = (i - 22) * 50, y = 0, a = 0, spd = 1000, t0 = 122 }
    end
    frames[#frames + 1] = snap(tick, ents)
  end
  local function at(tick, list) events[#events + 1] = { t = "ev2", v = 2, tick = tick, list = list } end
  at(110, { { k = "anim", e = "7:9", clip = "Enemy_Brawler_Idle" } })
  at(115, { { k = "anim", e = "7:9", clip = "Enemy_Brawler_MeleePreAttack" } })
  at(120, { { k = "anim", e = "7:9", clip = "Enemy_Brawler_MeleeFire" },
    { k = "proj", p = "7:p1", n = "BrawlerMelee", o = "7:9", x = 100, y = 200, a = 0, spd = 900, rng = 600 } })
  at(122, { { k = "proj", p = "7:p2", n = "StaffProj", o = "7:4", x = 0, y = 0, a = 0, spd = 1000 } })
  at(124, { { k = "anim", e = "7:9", clip = "Enemy_Brawler_MeleeReturnToIdle" } })
  -- A projectile born and dead between two snapshots: only the events know it.
  at(126, { { k = "proj", p = "7:p3", n = "BrawlerMelee", o = "7:9", x = 100, y = 200, a = 0, spd = 900, rng = 600 } })
  at(127, { { k = "pend", p = "7:p3" } })
  at(130, { { k = "pend", p = "7:p1" } })
  at(135, { { k = "dmg", e = "7:9", amt = 135 }, { k = "anim", e = "7:9", clip = "Enemy_Brawler_HitStun" } })
  -- A clip of a custom AI script (no weapon phase names it): the fallback.
  at(137, { { k = "anim", e = "7:9", clip = "Enemy_Brawler_Taunt" } })
  at(155, { { k = "anim", e = "7:9", clip = "Enemy_Brawler_Death" }, { k = "fx", op = "create", e = "7:9", name = "EnemyDeathFxIris" } })
  return frames, events
end

-- Plays the fight through View.update at 60 Hz; returns per frame the derived
-- clip of each key and the puppet clip, plus the view and world.
local function play(withEvents, startAt)
  local frames, events = fight()
  local g, view = world(), View.new(fixtureReader)
  local log = {}
  local nextFrame, nextEvent = startAt or 1, 1
  if startAt then
    while events[nextEvent] and events[nextEvent].tick < frames[startAt].tick do nextEvent = nextEvent + 1 end
  end
  for step = 0, 200 do
    local now = 100 + step / 60
    while frames[nextFrame] and 90 + frames[nextFrame].time <= now do
      assert(View.validSnap2(frames[nextFrame], 2), "invalid frame " .. nextFrame)
      View.snapshot(view, copy(frames[nextFrame]), 90 + frames[nextFrame].time)
      nextFrame = nextFrame + 1
    end
    while withEvents and events[nextEvent] and frames[nextFrame - 1] and events[nextEvent].tick <= frames[nextFrame - 1].tick do
      assert(View.validEv2(events[nextEvent], 2), "invalid ev2")
      View.events(view, copy(events[nextEvent]))
      nextEvent = nextEvent + 1
    end
    View.update(view, g, now, 2, 40000, "F_Combat01")
    local row = {}
    for k, rec in pairs(view.derived) do row[k] = tostring(rec.clip) end
    for k, p in pairs(view.puppets.byKey) do row["clip " .. k] = tostring(p.clip) end
    log[#log + 1] = { tick = view.presentTick, row = row }
  end
  return log, view, g
end

test("dropping every ev2 leaves the derived clips unchanged", function()
  local with, viewWith = play(true)
  local without, viewWithout = play(false)
  local compared, differences = 0, {}
  for i = 1, #with do
    eq(with[i].tick, without[i].tick, "same derivation tick at frame " .. i)
    for k, clip in pairs(with[i].row) do
      if not k:find("^clip ") then
        compared = compared + 1
        if without[i].row[k] ~= clip then differences[#differences + 1] = i .. ":" .. k .. ":" .. clip end
      end
    end
  end
  eq(#differences, 0, "differences " .. table.concat(differences, ","))
  if compared < 200 then error("only " .. compared .. " derived clips compared") end
  -- Puppet clips only differ while the custom clip (fallback) holds.
  local custom = 0
  for i = 1, #with do
    local a, b = with[i].row["clip 7:9"], without[i].row["clip 7:9"]
    if a ~= b then
      eq(a, "Enemy_Brawler_Taunt", "only the fallback clip differs at frame " .. i)
      custom = custom + 1
    end
    eq(with[i].row["clip 7:3"], without[i].row["clip 7:3"], "peer hero clip at frame " .. i)
  end
  if custom == 0 then error("the custom clip never played") end
  eq(viewWithout.presentCalls.fallback, 0)
  eq(viewWith.presentCalls.fallback, 1, "one fallback call")
  eq(viewWith.fallbackClips["Brawler:Enemy_Brawler_Taunt"], 1)
  eq(viewWith.presentCovered >= 5, true, "stock clips in anim events are covered by the state")
  eq(viewWith.presentCalls.derived, viewWithout.presentCalls.derived)
end)

test("the derived clips follow the fight and the peer hero swings the staff", function()
  local log, view, g = play(false)
  local seen = { ["7:9"] = {}, ["7:3"] = {} }
  for _, frame in ipairs(log) do
    for k, list in pairs(seen) do
      local clip = frame.row[k]
      if clip and list[#list] ~= clip then list[#list + 1] = clip end
    end
  end
  eq(table.concat(seen["7:9"], ","), "Enemy_Brawler_Move,Enemy_Brawler_Idle,Enemy_Brawler_MeleePreAttack,Enemy_Brawler_MeleeFire,"
    .. "Enemy_Brawler_MeleeReturnToIdle,Enemy_Brawler_Idle,Enemy_Brawler_HitStun,Enemy_Brawler_Move,Enemy_Brawler_Idle,Enemy_Brawler_Death")
  eq(table.concat(seen["7:3"], ","), "MelinoeRun,MelinoeStop,Melinoe_Staff_Attack1_Start,Melinoe_Staff_Attack1_Fire,MelinoeIdle,MelinoeDash,MelinoeStop")
  local fx = table.concat(g.fx, ",")
  eq(select(2, fx:gsub("EnemyDeathFxIris", "")), 1, "death fx once: " .. fx)
end)

test("a guest joining mid fight derives the current clip from its first snapshot", function()
  local log, view = play(false, 22) -- joins during the Brawler's fire and the peer's swing
  local first
  for _, frame in ipairs(log) do if frame.row["7:9"] then first = frame; break end end
  eq(first.row["7:9"], "Enemy_Brawler_MeleeFire")
  eq(first.row["7:3"], "Melinoe_Staff_Attack1_Fire")
  eq(view.presentCalls.fallback, 0)
end)

test("projectile entities: puppet while in the snapshot, own seat skipped, event-only fallback ends on pend", function()
  local frames, events = fight()
  local g, view = world(), View.new(fixtureReader)
  local seenP1, seenP3, p1Gone = false, false, false
  local nextFrame, nextEvent = 1, 1
  for step = 0, 200 do
    local now = 100 + step / 60
    while frames[nextFrame] and 90 + frames[nextFrame].time <= now do
      View.snapshot(view, copy(frames[nextFrame]), 90 + frames[nextFrame].time); nextFrame = nextFrame + 1
    end
    while events[nextEvent] and events[nextEvent].tick <= frames[nextFrame - 1].tick do
      View.events(view, copy(events[nextEvent])); nextEvent = nextEvent + 1
    end
    View.update(view, g, now, 2, 40000, "F_Combat01")
    local p1, p3 = view.puppets.byKey["7:p1"], view.puppets.byKey["7:p3"]
    if p1 then
      seenP1 = true
      eq(p1.fromSnap, true)
      local tick = view.renderTick
      eq(g.objects[p1.id].X >= 100, true)
    elseif seenP1 then p1Gone = true end
    if p3 then seenP3 = true; eq(p3.fromSnap, nil, "event-only projectile") end
    eq(view.puppets.byKey["7:p2"], nil, "own seat projectile is the local hero's")
  end
  eq(seenP1, true); eq(p1Gone, true, "swept when it left the snapshot")
  eq(seenP3, true, "event-only projectile drawn as fallback")
  eq(view.puppets.byKey["7:p3"], nil, "ended by its pend")
  eq(view.projCovered, 1, "p1's proj event was covered by the snapshot")
  eq(view.projFallback, 1)
  eq(view.ownProjSkipped, 2, "own projectile: entity and event, once each")
end)

-- Network jitter: snapshots leave every 0.05 s and arrive after 100 ± 20 ms
-- (in order, TCP), drawn at 60 Hz. The derivation applied to a puppet must
-- belong to the same snapshot as the act the render bracket reads.
local function jitterPlay(seed, frames, g)
  g = g or world()
  local view = View.new(fixtureReader)
  local rng = seed
  local function rand() rng = (rng * 1103515245 + 12345) % 2147483648; return rng / 2147483648 end
  local arrive, last = {}, 0
  for i, frame in ipairs(frames) do
    last = math.max(last, 90 + frame.time + 0.1 + (rand() - 0.5) * 0.04)
    arrive[i] = last
  end
  local stats = { frames = 0, compared = 0, mismatched = {}, backward = 0 }
  local nextFrame, lastA = 1, nil
  for step = 0, math.floor((arrive[#arrive] - 100 + 0.5) * 60) do
    local now = 100 + step / 60
    while frames[nextFrame] and arrive[nextFrame] <= now do
      View.snapshot(view, copy(frames[nextFrame]), arrive[nextFrame]); nextFrame = nextFrame + 1
    end
    View.update(view, g, now, 2, 40000, "F_Combat01")
    if view.renderTime then
      local a = View.bracket(view, view.renderTime)
      if a then
        stats.frames = stats.frames + 1
        if lastA and a.tick < lastA then stats.backward = stats.backward + 1 end
        lastA = a.tick
        for k, p in pairs(view.puppets.byKey) do
          if p.c == "hero" or p.c == "unit" then
            stats.compared = stats.compared + 1
            local ent = a.byKey[k]
            local act = ent and ent.act and (ent.act.w .. "/" .. ent.act.ph .. "/" .. ent.act.t0) or "none"
            local rec = p.rec and p.rec.act and (p.rec.act.w .. "/" .. p.rec.act.ph .. "/" .. p.rec.act.t0) or "none"
            local pact = p.act and (p.act.w .. "/" .. p.act.ph .. "/" .. p.act.t0) or "none"
            if act ~= rec or pact ~= act or (p.rec and p.rec.tick ~= a.tick) then
              stats.mismatched[#stats.mismatched + 1] = ("step %d a=%d %s act=%s derivedAct=%s derivedTick=%s"):format(
                step, a.tick, k, act, rec, tostring(p.rec and p.rec.tick))
            end
          end
        end
      end
    end
  end
  return stats, view
end

-- The peer hero chains three swings back to back (A3: Swing2/fire then Swing3 charge).
local function combo()
  local frames = {}
  for i = 0, 120 do
    local tick = 100 + i
    local peer = { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = 300, y = 300, a = 0, hp = 30, mhp = 30, al = true }
    local phase = i % 12
    local swing = ({ "WeaponStaffSwing", "WeaponStaffSwing2", "WeaponStaffSwing3" })[math.floor(i / 12) % 3 + 1]
    local base = tick - phase
    if phase < 2 then peer.act = { w = swing, ph = "charge", t0 = base }
    elseif phase < 10 then peer.act = { w = swing, ph = "fire", t0 = base + 2 } end
    local brawler = { k = "7:9", id = 40388, c = "unit", n = "Brawler", x = 100, y = 200, a = 90, hp = 255, mhp = 255, al = true }
    if i % 7 < 3 then brawler.vx = 20 end
    if i % 20 >= 10 and i % 20 < 14 then brawler.act = { w = "BrawlerMelee", ph = "charge", t0 = tick - i % 20 + 10 } end
    frames[#frames + 1] = snap(tick, { peer, brawler, { k = "7:4", id = 40212, c = "hero", n = "_PlayerUnit", s = 2, x = 0, y = 0, a = 0, hp = 30, mhp = 30, al = true } })
  end
  return frames
end

test("jitter replay: the derived clip belongs to the render bracket's snapshot (act 100% aligned)", function()
  local total, backward = 0, 0
  for seed = 1, 20 do
    local stats = jitterPlay(seed, combo())
    if #stats.mismatched > 0 then
      error(("seed %d: %d of %d puppet frames misaligned (render bracket stepped back %d times), first: %s"):format(
        seed, #stats.mismatched, stats.compared, stats.backward, stats.mismatched[1]))
    end
    total, backward = total + stats.compared, backward + stats.backward
  end
  if total < 5000 then error("only " .. total .. " puppet frames compared") end
  print(("     %d puppet frames compared, bracket stepped back %d times"):format(total, backward))
end)

-- ------------------------------------------------------- damage numbers --
-- D041: a number is an hp drop seen in the state (snap2 hp, hud[seat].hp for
-- the own hero), shown with the stock DisplayDamageText on the puppet (the
-- stock DisplayPlayerDamageText on the own hero); ev2 dmg only adds the crit
-- or, when no drop covers it, is the fallback number.

local function textWorld()
  local g = world()
  g.EnemyData.Brawler.HealthBarOffsetY = -150
  g.HeroData.HealthBarOffsetY = nil
  g.texts, g.playerTexts = {}, {}
  g.thread = function(f, ...) return f(...) end
  g.DisplayDamageText = function(victim, args)
    g.texts[#g.texts + 1] = { id = victim.ObjectId, amount = args.DamageAmount, crit = args.IsCrit, offset = victim.HealthBarOffsetY }
  end
  g.DisplayPlayerDamageText = function(args)
    g.playerTexts[#g.playerTexts + 1] = { id = args.triggeredById, amount = args.DamageAmount, crit = args.IsCrit, pct = args.PercentMaxDealt }
  end
  return g
end

-- Plays frames (and ev2 lists by tick) at 60 Hz; snap i arrives at 90 + time.
local function textPlay(frames, events, g)
  g = g or textWorld()
  local view = View.new(fixtureReader)
  local nextFrame = 1
  for step = 0, math.floor((frames[#frames].time - 10 + 0.5) * 60) + 30 do
    local now = 100 + step / 60
    while frames[nextFrame] and 90 + frames[nextFrame].time <= now do
      local frame = frames[nextFrame]
      View.snapshot(view, copy(frame), 90 + frame.time)
      if events and events[frame.tick] then View.events(view, { t = "ev2", v = 2, tick = frame.tick, list = copy(events[frame.tick]) }) end
      nextFrame = nextFrame + 1
    end
    View.update(view, g, now, 2, 40000, "F_Combat01")
  end
  return view, g
end

local function unitAt(tick, hp, extra)
  local e = { k = "7:9", id = 40388, c = "unit", n = "Brawler", x = 100, y = 200, a = 90, hp = hp, mhp = 255, al = true }
  for k, v in pairs(extra or {}) do e[k] = v end
  return e
end

local function ownHero() return { k = "7:4", id = 40212, c = "hero", n = "_PlayerUnit", s = 2, x = 0, y = 0, a = 0, hp = 30, mhp = 30, al = true } end

test("damage numbers: each hp drop is one stock DisplayDamageText on the puppet, amount = the drop; a heal is none", function()
  local frames = {}
  local hps = { 255, 255, 235, 235, 210, 210, 250, 250, 190, 190 }
  for i, hp in ipairs(hps) do frames[#frames + 1] = snap(99 + i, { unitAt(99 + i, hp), ownHero() }) end
  local view, g = textPlay(frames)
  local p = view.puppets.byKey["7:9"]
  eq(#g.texts, 3, "three drops")
  eq(g.texts[1].id, p.id); eq(g.texts[1].amount, 20); eq(g.texts[2].amount, 25); eq(g.texts[3].amount, 60)
  eq(g.texts[1].offset, -150, "the victim reads the stock record of its kind")
  eq(g.texts[1].crit, nil)
  eq(view.damageText.counts.state, 3); eq(view.damageText.counts.event, 0)
end)

test("damage numbers: an ev2 dmg inside a drop's window only adds the crit (one number, not two)", function()
  local frames = {}
  for i, hp in ipairs({ 255, 255, 195, 195, 175, 175 }) do frames[#frames + 1] = snap(99 + i, { unitAt(99 + i, hp), ownHero() }) end
  local events = { [102] = { { k = "dmg", e = "7:9", amt = 60, crit = true } }, [104] = { { k = "dmg", e = "7:9", amt = 20 } } }
  local view, g = textPlay(frames, events)
  eq(#g.texts, 2, "one number per drop")
  eq(g.texts[1].amount, 60); eq(g.texts[1].crit, true, "crit from the event")
  eq(g.texts[2].amount, 20); eq(g.texts[2].crit, nil)
  eq(view.damageText.counts.covered, 2); eq(view.damageText.counts.event, 0); eq(view.damageText.counts.crit, 1)
end)

test("damage numbers: a dmg the state never shows (hp back within a period) is the event fallback, once", function()
  local frames = {}
  for i = 1, 8 do frames[#frames + 1] = snap(99 + i, { unitAt(99 + i, 255), ownHero() }) end
  local events = { [103] = { { k = "dmg", e = "7:9", amt = 25 } } }
  local view, g = textPlay(frames, events)
  eq(#g.texts, 1); eq(g.texts[1].amount, 25)
  eq(view.damageText.counts.event, 1); eq(view.damageText.counts.state, 0)
end)

test("damage numbers: the killing hit is one number; the dead hold and its end are none", function()
  local frames = {}
  local function at(i, ents) frames[#frames + 1] = snap(99 + i, ents) end
  at(1, { unitAt(100, 40), ownHero() }); at(2, { unitAt(101, 40), ownHero() })
  -- Killed: the stock unit leaves, the dead record (hp 0, al false) stays DEATH_HOLD.
  for i = 3, 8 do at(i, { unitAt(99 + i, 0, { al = false }), ownHero() }) end
  for i = 9, 12 do at(i, { ownHero() }) end
  local events = { [102] = { { k = "dmg", e = "7:9", amt = 40 } } }
  local view, g = textPlay(frames, events)
  eq(#g.texts, 1, "one number for the killing hit"); eq(g.texts[1].amount, 40)
  eq(view.damageText.counts.event, 0)
  -- A dead record whose hp changes again is no hit either.
  frames = {}
  at(1, { unitAt(100, 40), ownHero() }); at(2, { unitAt(101, 0, { al = false }), ownHero() })
  at(3, { unitAt(102, 0, { al = false, hp = -5 }), ownHero() })
  local _, g2 = textPlay(frames)
  eq(#g2.texts, 1)
end)

test("damage numbers: a new room instance is no baseline (no number on the change), a key that came back neither", function()
  local frames = {}
  frames[1] = snap(100, { unitAt(100, 255), ownHero() })
  frames[2] = snap(101, { unitAt(101, 255), ownHero() })
  for i = 3, 6 do
    local f = snap(99 + i, { unitAt(99 + i, 100), ownHero() })
    f.room = { name = "F_Combat01", inst = 8, exits = false, combat = true }
    f.hud[2] = { hp = 12, mhp = 30, mp = 0, mmp = 0 }
    frames[i] = f
  end
  local view, g = textPlay(frames)
  eq(#g.texts, 0, "hp of the previous room is no baseline"); eq(#g.playerTexts, 0)
  frames = {}
  frames[1] = snap(100, { unitAt(100, 255), ownHero() })
  frames[2] = snap(101, { ownHero() })
  frames[3] = snap(102, { unitAt(102, 200), ownHero() })
  frames[4] = snap(103, { unitAt(103, 200), ownHero() })
  local _, g2 = textPlay(frames)
  eq(#g2.texts, 0, "a key that left lost its baseline")
end)

test("damage numbers: the own hero's hud hp drop is the stock player number on the local hero", function()
  local frames = {}
  for i, hp in ipairs({ 30, 30, 26, 26, 30, 30, 21, 21 }) do
    local f = snap(99 + i, { unitAt(99 + i, 255), ownHero() })
    f.hud[2] = { hp = hp, mhp = 30, mp = 0, mmp = 0 }
    frames[i] = f
  end
  local events = { [102] = { { k = "dmg", e = "7:4", amt = 4 } }, [106] = { { k = "dmg", e = "7:4", amt = 9, crit = true } } }
  local view, g = textPlay(frames, events)
  eq(#g.playerTexts, 2); eq(#g.texts, 0)
  eq(g.playerTexts[1].id, 40000, "the local stock hero"); eq(g.playerTexts[1].amount, 4)
  eq(math.abs(g.playerTexts[1].pct - 4 / 30) < 1e-9, true)
  eq(g.playerTexts[2].amount, 9); eq(g.playerTexts[2].crit, true)
  eq(view.damageText.counts.own, 2); eq(view.damageText.counts.event, 0); eq(view.damageText.counts.covered, 2)
end)

test("damage numbers under jitter: one number per drop, none twice", function()
  local frames = combo()
  local drops = 0
  for i, f in ipairs(frames) do
    for _, e in ipairs(f.ents) do
      if e.k == "7:9" then e.hp = 255 - math.floor((i - 1) / 9) * 5 end
    end
    if i > 1 and (i - 1) % 9 == 0 then drops = drops + 1 end
  end
  for seed = 1, 10 do
    local g = textWorld()
    jitterPlay(seed, frames, g)
    eq(#g.texts, drops, "seed " .. seed)
    for _, t in ipairs(g.texts) do eq(t.amount, 5) end
  end
end)

-- ------------------------------------------------------------ the authority --

local function stockGame()
  local g = stockTables()
  g.calls, g.positions, g.names, g.triggers, g._worldTime = {}, {}, {}, {}, 10
  g.MapState = { OfferedExitDoors = {}, ActiveObstacles = {} }
  g.LootObjects, g.ActiveEnemies = {}, {}
  for _, name in ipairs(WorldView.WRAPPED) do g[name] = function() end end
  g.Damage = function(victim) end
  g.nextProjectile = 900
  g.CreateProjectileFromUnit = function() g.nextProjectile = g.nextProjectile + 1; return g.nextProjectile end
  g.GetLocation = function(args) local p = g.positions[args.Id]; return p and { X = p[1], Y = p[2] } end
  g.IdExists = function(args) return g.positions[args.Id] ~= nil end
  g.GetName = function(args) return g.names[args.Id] end
  g.GetAngle = function() return 0 end
  g.GetProjectileDataValue = function(args)
    if args.Property == "Speed" then return 900 end
    if args.Property == "Range" then return 600 end
  end
  g.OnProjectileCreation = function(h) g.triggers.created = h[1] end
  g.OnProjectileDeath = function(h) g.triggers.ended = h[1] end
  g.OnWeaponCharging = function(h) g.triggers.charging = h[1] end
  g.OnWeaponFired = function(h) g.triggers.fired = h[1] end
  -- The stock merge (EnemyAILogic.lua GetWeaponAIData), without conditionals.
  g.GetWeaponAIData = function(enemy)
    local out = {}
    for k, v in pairs(enemy.DefaultAIData or {}) do out[k] = v end
    for k, v in pairs(g.WeaponData[enemy.WeaponName].AIData) do out[k] = v end
    out.WeaponName = enemy.WeaponName
    return out
  end
  return g
end

local function authority()
  local game = { session = Session.new("serve", 2) }
  function game:BoundGuestUnit() return nil end
  function game:SeatHero(seat) return self:BoundGuestUnit(seat) end
  return game
end

local function actors(heroes, enemies)
  return { heroes = heroes, enemies = enemies, room = { id = 7, name = "F_Combat01", exitsUnlocked = false } }
end

local function find(snap, id)
  for _, e in ipairs(snap.ents) do if e.id == id then return e end end
end

test("authority: AI clips become act phases, hero weapons act by the stock triggers, hp drops set hitT", function()
  local g, game = stockGame(), authority()
  local brawler = { Name = "Brawler", ObjectId = 40388, WeaponName = "BrawlerMelee", ActivateAnimation = "Enemy_Brawler_Spawn",
    DeathAnimation = "Enemy_Brawler_Death", StunAnimations = { Default = "Enemy_Brawler_HitStun" }, DefaultAIData = {} }
  g.ActiveEnemies[40388] = brawler
  local heroActor = { id = 40211, kind = "_PlayerUnit", x = 0, y = 0, hp = 30, maxHp = 30, alive = true, playerId = 1, facing = 0 }
  local enemyActor = { id = 40388, kind = "Brawler", x = 5, y = 6, hp = 255, maxHp = 255, alive = true, facing = 90 }
  local s1 = WorldView.snapshot(game, g, actors({ heroActor }, { enemyActor }), 1, 2, { 0, 0 })
  eq(find(s1, 40388).act, nil)
  g.SetAnimation({ DestinationId = 40388, Name = "Enemy_Brawler_MeleePreAttack" })
  g.triggers.charging({ name = "WeaponStaffSwing", triggeredById = 40211 })
  local s2 = WorldView.snapshot(game, g, actors({ heroActor }, { enemyActor }), 2, 2, { 0, 0 })
  assert(Messages.validSnap2(s2), "snap2 with act validates")
  local e, h = find(s2, 40388), find(s2, 40211)
  eq(e.act.w, "BrawlerMelee"); eq(e.act.ph, "charge"); eq(e.act.t0, 2)
  eq(h.act.w, "WeaponStaffSwing"); eq(h.act.ph, "charge")
  g.SetAnimation({ DestinationId = 40388, Name = "Enemy_Brawler_MeleeFire" })
  g.triggers.fired({ name = "WeaponStaffSwing", OwnerTable = { ObjectId = 40211 } })
  enemyActor.hp = 200
  g._worldTime = 10.05
  local s3 = WorldView.snapshot(game, g, actors({ heroActor }, { enemyActor }), 3, 2, { 0, 0 })
  eq(find(s3, 40388).act.ph, "fire"); eq(find(s3, 40388).hitT, 3)
  eq(find(s3, 40211).act.ph, "fire"); eq(find(s3, 40211).act.t0, 3)
  -- A hit stun keeps the act (the hit is hitT), a stock idle ends it, the
  -- hero's fire is held HERO_FIRE_HOLD.
  g.SetAnimation({ DestinationId = 40388, Name = "Enemy_Brawler_HitStun" })
  g._worldTime = 10.05 + WorldView.HERO_FIRE_HOLD + 0.01
  local s4 = WorldView.snapshot(game, g, actors({ heroActor }, { enemyActor }), 4, 2, { 0, 0 })
  eq(find(s4, 40388).act.ph, "fire")
  eq(find(s4, 40211).act, nil, "hero fire held then over")
  eq(find(s4, 40388).hitT, 3, "hitT stays the last drop")
  g.SetAnimation({ DestinationId = 40388, Name = "Enemy_Brawler_Taunt" })
  local s5 = WorldView.snapshot(game, g, actors({ heroActor }, { enemyActor }), 5, 2, { 0, 0 })
  eq(find(s5, 40388).act, nil, "an unnamed clip ends the act")
  eq(game.worldView.custom["Brawler:Enemy_Brawler_Taunt"], 1, "custom clip listed")
  g.SetAnimation({ DestinationId = 40388, Name = "Enemy_Brawler_MeleeReturnToIdle" })
  local moving = WorldView.snapshot(game, g, actors({ heroActor }, { enemyActor }), 6, 2, { 0, 0 })
  eq(find(moving, 40388).act.ph, "recover")
  enemyActor.x = 50
  g._worldTime = g._worldTime + 0.05
  eq(find(WorldView.snapshot(game, g, actors({ heroActor }, { enemyActor }), 7, 2, { 0, 0 }), 40388).act, nil,
    "walking after a still recovery ends the act")
end)

test("authority: projectiles are snap2 entities from launch to their death or range", function()
  local g, game = stockGame(), authority()
  g.positions[40388] = { 100, 200 }
  local enemyActor = { id = 40388, kind = "Brawler", x = 100, y = 200, hp = 255, maxHp = 255, alive = true, facing = 0 }
  WorldView.snapshot(game, g, actors({}, { enemyActor }), 1, 2, { 0, 0 })
  local pid = g.CreateProjectileFromUnit({ Name = "BrawlerMelee", Id = 40388, Angle = 0 })
  g._worldTime = 10.1
  local s2 = WorldView.snapshot(game, g, actors({}, { enemyActor }), 2, 2, { 0, 0 })
  assert(Messages.validSnap2(s2), "snap2 with a projectile validates")
  local p
  for _, e in ipairs(s2.ents) do if e.c == "proj" then p = e end end
  eq(p.k, "7:p1"); eq(p.n, "BrawlerMelee"); eq(p.t0, 2); eq(p.o, find(s2, 40388).k)
  eq(math.abs(p.x - (100 + 90)) < 1e-6, true, "x after 0.1 s at 900"); eq(p.y, 200); eq(p.spd, 900)
  g.triggers.ended({ ProjectileId = pid })
  local s3 = WorldView.snapshot(game, g, actors({}, { enemyActor }), 3, 2, { 0, 0 })
  for _, e in ipairs(s3.ents) do eq(e.c ~= "proj", true, "ended projectile left the snapshot") end
  -- Without a death report it leaves past its range.
  g.CreateProjectileFromUnit({ Name = "BrawlerMelee", Id = 40388, Angle = 0 })
  g._worldTime = 11.5
  local s4 = WorldView.snapshot(game, g, actors({}, { enemyActor }), 4, 2, { 0, 0 })
  local live = 0
  for _, e in ipairs(s4.ents) do if e.c == "proj" then live = live + 1 end end
  eq(live, 0, "past range + margin")
  -- Messages: a projectile entity needs a projectile key, others take no projectile fields.
  eq(Messages.validViewEntity({ k = "7:p1", c = "proj", n = "X", x = 0, y = 0 }), true)
  eq(Messages.validViewEntity({ k = "7:1", c = "proj", n = "X", x = 0, y = 0 }), false)
  eq(Messages.validViewEntity({ k = "7:1", c = "unit", n = "X", t0 = 3 }), false)
  eq(Messages.validViewEntity({ k = "7:1", c = "unit", n = "X", act = { w = "W", ph = "swing", t0 = 1 } }), false)
end)

test("authority: a dead unit stays in snap2 with al = false for DEATH_HOLD, same key", function()
  local g, game = stockGame(), authority()
  local brawler = { Name = "Brawler", ObjectId = 40388, Health = 10, DeathAnimation = "Enemy_Brawler_Death", DefaultAIData = {} }
  g.ActiveEnemies[40388] = brawler
  g.positions[40388] = { 5, 6 }
  local enemyActor = { id = 40388, kind = "Brawler", x = 5, y = 6, hp = 10, maxHp = 255, alive = true, facing = 90 }
  local s1 = WorldView.snapshot(game, g, actors({}, { enemyActor }), 1, 2, { 0, 0 })
  local key = find(s1, 40388).k
  -- Stock order (trace evidence): the kill removes the unit from
  -- ActiveEnemies, then KillPresentation sets its DeathAnimation.
  g.ActiveEnemies[40388] = nil
  g.SetAnimation({ DestinationId = 40388, Name = "Enemy_Brawler_Death" })
  -- ReadActors drops the dead unit (alive only).
  g._worldTime = 10.05
  local s2 = WorldView.snapshot(game, g, actors({}, {}), 2, 2, { 0, 0 })
  assert(Messages.validSnap2(s2), "valid")
  local dead = find(s2, 40388)
  eq(dead and dead.k, key, "same key"); eq(dead.al, false); eq(dead.hp, 0); eq(dead.x, 5)
  g._worldTime = 10.05 + WorldView.DEATH_HOLD + 0.01
  eq(find(WorldView.snapshot(game, g, actors({}, {}), 3, 2, { 0, 0 }), 40388), nil, "gone after the hold")
  -- A unit that leaves without dying (despawn) is not reported dead.
  local other = { id = 40400, kind = "Guard", x = 1, y = 1, hp = 50, maxHp = 50, alive = true }
  WorldView.snapshot(game, g, actors({}, { other }), 4, 2, { 0, 0 })
  eq(find(WorldView.snapshot(game, g, actors({}, {}), 5, 2, { 0, 0 }), 40400), nil)
end)

-- --------------------------------------------------- installed data (local) --

if scripts then
  local content = scripts:gsub("[/\\]Scripts[/\\]?$", "")
  local function reader(relative)
    local f = io.open(content .. "/" .. relative, "rb")
    if not f then return nil end
    local text = f:read("*a"); f:close(); return text
  end
  test("installed SJSON: every file parses and the F_Combat01 units and staff weapons resolve", function()
    for _, rel in pairs(Present.FILES) do
      local text = assert(reader(rel), rel)
      local parsed, err = Present.parseSjson(text)
      if not parsed then error(rel .. ": " .. tostring(err)) end
    end
    local P = Present.new(reader)
    local g = stockTables()
    for _, case in ipairs({ { "Brawler", "Enemy_Brawler_Move", "Enemy_Brawler_Idle" }, { "Guard", "Enemy_Guard_Move", nil },
      { "Mage", "Enemy_Mage_Move", nil }, { "Guard_Elite", "Enemy_Guard_Move", nil } }) do
      local d = Present.unit(P, g, "unit", case[1])
      eq(d.move, case[2], case[1] .. " move")
      if case[3] then eq(d.idle, case[3], case[1] .. " idle") end
      if not d.idle then error(case[1] .. " has no idle graphic") end
    end
    local hero = Present.unit(P, g, "hero", "_PlayerUnit")
    eq(hero.move, "MelinoeRun"); eq(hero.start, "MelinoeStart"); eq(hero.stop, "MelinoeStop"); eq(hero.idle, "MelinoeIdle")
    for w, clips in pairs({ WeaponStaffSwing = { "Melinoe_Staff_Attack1_Start", "Melinoe_Staff_Attack1_Fire" },
      WeaponStaffSwing2 = { "Melinoe_Staff_Attack2_Start", "Melinoe_Staff_Attack2_Fire" },
      WeaponBlink = { "MelinoeDashStart", "MelinoeDash" }, WeaponStaffDash = { "Melinoe_Staff_AttackDash1_Start", "Melinoe_Staff_AttackDash1_Fire" } }) do
      local known = Present.weapon(P, g, hero, w)
      eq(known.charge, clips[1], w .. " charge"); eq(known.fire, clips[2], w .. " fire")
    end
  end)
end

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
