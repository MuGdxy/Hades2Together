-- D135: Bounded nativeHero fallback to BlankObstacle (Melinoe_Mesh) when
-- h2t_guest_owner cannot bind (e.g. physical controller plugged in).
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]puppet_native_fallback%.lua$") or "."

local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
  rom = { log = { info = function() end, warning = function() end }, data = {} },
}, { __index = _G })
env._G = env

local modules = {}
function env.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
  end
  return modules[path]
end

local Puppet = env.import("hack/puppet.lua")
local HubLocal = env.import("client/hub_local.lua")

local passed, failed = 0, 0
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

local function makeWorld()
  local objects, nextId, calls = {}, 900000, { destroyed = 0, labels = 0 }
  local g = {
    objects = objects,
    calls = calls,
    SessionState = { MapLoads = 1 },
    SessionMapState = {},
    CurrentHubRoom = { Name = "Hub_Main" },
    CurrentRun = { Hero = { ObjectId = 40000 } },
    CombatControlsDefaults = { "Attack1" },
  }
  local function spawn(kind, args)
    nextId = nextId + 1
    objects[nextId] = {
      kind = kind,
      name = args.Name,
      X = args.LocationX or 0,
      Y = args.LocationY or 0,
      groups = {},
      props = {},
      useable = true,
    }
    return nextId
  end
  g.IdExists = function(args) return args and objects[args.Id] ~= nil end
  g.SpawnObstacle = function(args) return spawn("obstacle", args) end
  g.Destroy = function(args)
    if args and objects[args.Id] then
      objects[args.Id] = nil
      calls.destroyed = calls.destroyed + 1
    end
  end
  g.Teleport = function(args)
    local o = objects[args.Id]
    if o then o.X, o.Y, o.teleports = args.OffsetX, args.OffsetY, (o.teleports or 0) + 1 end
  end
  g.SetAngle = function(args)
    local o = objects[args.Id]
    if o then o.angle = args.Angle end
  end
  g.SetGoalAngle = function(args)
    local o = objects[args.Id]
    if o then o.angle = args.Angle end
  end
  g.SetAnimation = function(args)
    local o = objects[args.DestinationId]
    if o then o.animation = args.Name end
  end
  g.SetThingProperty = function(args)
    local o = objects[args.DestinationId]
    if o then o.props[args.Property] = args.Value end
  end
  g.SetScale = function(args)
    local o = objects[args.Id]
    if o then o.scale = args.Fraction end
  end
  g.RemoveFromGroup = function() end
  g.UseableOff = function(args)
    local o = objects[args.Id]
    if o then o.useable = false end
  end
  g.GetLocation = function(args)
    local o = objects[args.Id]
    return o and { X = o.X, Y = o.Y } or nil
  end
  g.GetAngle = function(args)
    local o = objects[args.Id]
    return o and o.angle or 0
  end
  g.GetThingDataValue = function(args)
    local o = objects[args.Id]
    if not o then return nil end
    if args.Property == "Graphic" then return o.props.GrannyModel end
    if args.Property == "Scale" then return o.scale end
    return nil
  end
  g.CreateTextBox = function(args) calls.labels = calls.labels + 1 end
  g.Attach = function(args)
    local o = objects[args.Id]
    if o then o.attachedTo = args.DestinationId end
  end
  g.SetColor = function() end
  g.AddOutline = function() end
  objects[40000] = { kind = "map", name = "_PlayerUnit", X = 1000, Y = 800, groups = {}, props = {} }
  return g
end

local function makeNative(ownerFn)
  local released = {}
  return {
    released = released,
    h2t_guest_capacity = function() return 4 end,
    register_file_redirect = function() return true end,
    h2t_guest_owner = function(host, load, marker, retain, conn, slot, reserve)
      if not retain then
        released[#released + 1] = slot
        return { status = "released" }
      end
      return ownerFn(host, load, marker, retain, conn, slot, reserve)
    end,
  }
end

test("default NATIVE_HERO_FALLBACK_FRAMES is 45 and falls back after 45 pending frames", function()
  eq(Puppet.NATIVE_HERO_FALLBACK_FRAMES, 45, "default fallback frames")
  local g = makeWorld()
  local state = Puppet.new()
  state.modPath = root .. "/src"
  state.ownHero = 40000
  local native = makeNative(function()
    return { status = "waiting for original input return" }
  end)
  state.native = native

  local ent = { k = "1:1", c = "hero", n = "_PlayerUnit", s = 1, x = 420, y = 310, a = 45 }
  local p
  for frame = 1, Puppet.NATIVE_HERO_FALLBACK_FRAMES do
    p = Puppet.ensure(state, g, ent, 40000, frame * 0.016)
    assert(p ~= nil, "puppet record must exist while pending")
    eq(p.nativeHero, true, "still nativeHero at frame " .. frame)
    eq(p.pending, true, "still pending at frame " .. frame)
    eq(p.id, nil, "no id yet at frame " .. frame)
  end
  eq(state.nativeHeroFallbacks, 0, "no fallback before threshold")

  -- Frame 46: exceeds NATIVE_HERO_FALLBACK_FRAMES -> immediate fallback to BlankObstacle
  p = Puppet.ensure(state, g, ent, 40000, 1.0)
  assert(p ~= nil)
  eq(p.nativeHero, false, "nativeHero cleared")
  eq(p.pending, false, "pending cleared")
  eq(p.nativeFallback, true, "nativeFallback marked")
  assert(type(p.id) == "number" and g.IdExists({ Id = p.id }), "BlankObstacle spawned with valid id")
  eq(g.objects[p.id].name, "BlankObstacle")
  eq(g.objects[p.id].props.GrannyModel, "Melinoe_Mesh")
  eq(g.objects[p.id].scale, Puppet.HERO_SCALE)
  eq(state.nativeHeroFallbacks, 1, "fallback counter incremented")
  eq(p.spawnMarker, nil, "spawnMarker released")
  assert(#native.released == 1, "native slot released")

  -- Subsequent Puppet.place, Puppet.label, and Puppet.lines work cleanly.
  Puppet.place(state, g, p, 450, 340, 90)
  eq(g.objects[p.id].X, 450)
  eq(g.objects[p.id].Y, 340)
  eq(g.objects[p.id].angle, 90)
  Puppet.label(state, g, p, "Alice")
  assert(p.label ~= nil and g.IdExists({ Id = p.label.id }), "label attached to fallback hero")

  local lines = {}
  Puppet.lines(state, g, lines)
  local joined = table.concat(lines, "\n")
  assert(joined:find("fallbacks=1", 1, true), "Puppet.lines includes fallbacks=1: " .. joined)
  assert(joined:find("nativeFallback=true", 1, true), "Puppet.lines includes nativeFallback=true: " .. joined)
end)

test("terminal native status triggers immediate fallback on first frame", function()
  local g = makeWorld()
  local state = Puppet.new()
  state.modPath = root .. "/src"
  state.ownHero = 40000
  state.native = makeNative(function()
    return { status = "requires stock AllowControlHotSwap=false" }
  end)

  local ent = { k = "1:2", c = "hero", n = "_PlayerUnit", s = 2, x = 500, y = 600, a = 0 }
  local p = Puppet.ensure(state, g, ent, 40000, 0.016)
  assert(p ~= nil)
  eq(p.nativeHero, false)
  eq(p.pending, false)
  eq(p.nativeFallback, true)
  eq(state.nativeHeroFallbacks, 1)
  assert(type(p.id) == "number" and g.IdExists({ Id = p.id }))
  eq(g.objects[p.id].props.GrannyModel, "Melinoe_Mesh")
end)

test("normal localPad / h2t_guest_owner success within limit keeps nativeHero with zero fallback", function()
  local g = makeWorld()
  local state = Puppet.new()
  state.modPath = root .. "/src"
  state.ownHero = 40000
  local calls = 0
  state.native = makeNative(function()
    calls = calls + 1
    if calls < 3 then
      return { status = "waiting for original input return" }
    end
    g.objects[77777] = { kind = "unit", name = "H2TGuest", X = 200, Y = 200, groups = {}, props = {} }
    return { id = 77777, publication = 1, status = "active", inputBound = true }
  end)

  local ent = { k = "1:3", c = "hero", n = "_PlayerUnit", s = 3, x = 300, y = 400, a = 180 }
  local p
  for i = 1, 3 do
    p = Puppet.ensure(state, g, ent, 40000, i * 0.016)
  end
  assert(p ~= nil)
  eq(p.nativeHero, true)
  eq(p.pending, false)
  eq(p.id, 77777)
  eq(state.nativeHeroFallbacks, 0)
end)

test("HubLocal.presence shares Puppet.ensure fallback in Crossroads local mode", function()
  local g = makeWorld()
  local st = HubLocal.new()
  st.mode = "local"
  st.seat = 2
  st.peers = {
    { s = 1, name = "Host", map = "Hub_Main", x = 800, y = 600, a = 0 },
  }
  st.puppets = Puppet.new()
  st.puppets.modPath = root .. "/src"
  st.puppets.nativeHeroFallbackFrames = 3
  st.puppets.native = makeNative(function()
    return { status = "waiting for original input return" }
  end)

  for i = 1, 4 do
    HubLocal.presence(st, g, 10.0 + i * 0.016, "AI")
  end
  local p = st.puppets.byKey["peer:1"]
  assert(p ~= nil)
  eq(p.nativeHero, false)
  eq(p.pending, false)
  eq(p.nativeFallback, true)
  eq(st.puppets.nativeHeroFallbacks, 1)
  eq(st.drawn, 1)
  assert(type(p.id) == "number" and g.IdExists({ Id = p.id }))
  eq(g.objects[p.id].props.GrannyModel, "Melinoe_Mesh")
  assert(p.label ~= nil and g.IdExists({ Id = p.label.id }))
end)

print(("puppet_native_fallback: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
