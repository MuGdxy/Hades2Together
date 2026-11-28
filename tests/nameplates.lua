local Nameplates = import("hack/nameplates.lua")
local Messages = import("protocol/messages.lua")
local Connection = import("client/connection.lua")

local function viewport(g, objects)
  local nextId = 2000000
  g.IdExists = function(args) return objects[args.Id] ~= nil end
  g.GetLocation = function(args) return objects[args.Id] end
  g.SpawnObstacle = function(args)
    nextId = nextId + 1
    objects[nextId] = { X = args.LocationX, Y = args.LocationY, spawned = true, group = args.Group }
    return nextId
  end
  g.Attach = function(args)
    assert(objects[args.DestinationId])
    objects[args.Id].parent = args.DestinationId
    objects[args.Id].offsetY = args.OffsetY
  end
  g.CreateTextBox = function(args) objects[args.Id].text = args.RawText end
  g.SetAnimation = function(args) objects[args.DestinationId].animation = args.Name end
  g.SetScale = function(args) objects[args.Id].scale = args.Fraction end
  g.SetColor = function(args) objects[args.Id].color = args.Color end
  g.AddOutline = function(args) objects[args.Id].outline = args end
  g.SetThingProperty = function(args) objects[args.DestinationId][args.Property] = args.Value end
  g.Teleport = function(args)
    local obj = objects[args.Id]
    assert(obj.spawned, "HUD moved a gameplay object")
    obj.X, obj.Y = args.OffsetX, args.OffsetY
  end
  g.SetAngle = function(args) objects[args.Id].angle = args.Angle end
  g.Destroy = function(args)
    assert(objects[args.Id].spawned, "HUD destroyed a gameplay object")
    objects[args.Id] = nil
  end
end

local function hero(seat, name)
  return { id = 10000 + seat, playerId = seat, displayName = name, connected = true,
    alive = true, x = seat * 10, y = seat * 100, facing = 45 }
end

local function run(test, eq)
  test("native world labels follow authenticated actors and only the local seat gets an arrow", function()
    local g, state = { SessionState = { MapLoads = 1 } }, {}
    local room, heroes, objects = { Name = "Hub_Main" }, {}, {}
    for seat, name in ipairs({ "渡鸦 甲", "Guest B", "梅", "Guest D" }) do
      local h = hero(seat, name)
      heroes[seat], objects[h.id] = h, { X = h.x, Y = h.y }
    end
    viewport(g, objects)
    local function refresh(viewer) Nameplates.update(state, g, room, heroes, viewer, heroes[1].id) end
    for viewer = 1, 5 do
      refresh(viewer <= 4 and viewer or nil)
      for seat, h in ipairs(heroes) do
        local p = state.bySeat[seat]
        if viewer == seat then
          eq(p.label, nil)
          local arrow = objects[p.arrow]
          eq(arrow.parent, h.id)
          eq(arrow.animation, "Arrow_DownHighlight")
          assert(arrow.offsetY < -164 and arrow.scale > 0.8)
          assert(arrow.color[1] == 255 and arrow.color[3] < 100 and arrow.outline.Opacity == 1)
        else
          eq(objects[p.label].text, h.displayName)
          eq(objects[p.label].parent, h.id)
          eq(p.arrow, nil)
        end
      end
    end
    local previous = state.bySeat[2].label
    heroes[2].connected = false
    local rows = {}
    Nameplates.write(state, heroes, rows)
    assert(not table.concat(rows, "\n"):find("nameplate seat=2", 1, true))
    refresh(1)
    eq(objects[previous], nil)
    local rebound = hero(2, "重连")
    rebound.id = 903
    objects[903], heroes[2] = {}, rebound
    refresh(1)
    eq(objects[state.bySeat[2].label].parent, 903)
    heroes[4].displayName = nil -- Version 1 snapshots can omit the field.
    heroes[3].alive = false
    refresh(1)
    eq(state.bySeat[3], nil)
    eq(state.bySeat[4], nil)
    local first = state.bySeat[1].arrow
    g.SessionState.MapLoads = 2
    -- The next room has already reused our old native object ID.
    objects[first] = { belongsToNewRoom = true }
    refresh(1)
    assert(objects[first].belongsToNewRoom)
    assert(state.bySeat[1].arrow ~= first)
  end)

  test("hot reload replaces the host label and old arrow exactly once, retaining peers and identity", function()
    local g, room = {}, { Name = "Hub_Main" }
    local heroes = { hero(1, "主机 A"), hero(2, "访客 B") }
    local objects = { [10001] = {}, [10002] = {}, [101] = { spawned = true, text = "主机 A" },
      [102] = { spawned = true, animation = "CodexButton_Down" }, [103] = { spawned = true, text = "访客 B" } }
    viewport(g, objects)
    -- Each old entry uses the shape retained by a running pre-arrow-only plugin.
    local state = { bySeat = {
      { actor = 10001, binding = 10001, name = "主机 A", own = true, label = 101, arrow = 102 },
      { actor = 10002, binding = 10002, name = "访客 B", own = false, label = 103 },
    } }
    local function update() Nameplates.update(state, g, room, heroes, 1, 10001) end
    update()
    local arrow = state.bySeat[1].arrow
    eq(objects[101], nil)
    eq(objects[102], nil)
    eq(state.bySeat[1].label, nil)
    assert(objects[arrow] and objects[103])
    update()
    eq(state.bySeat[1].arrow, arrow)
    local rows = {}
    Nameplates.write(state, heroes, rows)
    eq(rows[1], "nameplate seat=1 actor=10001 target=10001 label=none arrow=" .. arrow .. " name=主机 A")
    eq(rows[2], "nameplate seat=2 actor=10002 target=10002 label=103 arrow=none name=访客 B")
  end)

  test("play draws authoritative peer deltas in its own viewport, with room-scoped recovery", function()
    local g, state, objects = {}, {}, { [777] = { X = 80, Y = 180 } }
    local room, remote = { Name = "Hub_Main" }, { name = "Hub_Main", id = 3 }
    local peers = { hero(1, "甲"), hero(2, "乙") }
    viewport(g, objects)
    local function refresh() Nameplates.update(state, g, room, peers, 2, 777, remote) end
    refresh()
    local guest = state.bySeat[2]
    eq(objects[guest.arrow].parent, 777)
    eq(objects[guest.arrow].animation, "CodexButton_Down")
    eq(objects[guest.label].parent, 777)
    local first = state.bySeat[1]
    eq(first.arrow, nil)
    local avatar = objects[first.replica]
    eq(avatar.GrannyModel, "Melinoe_Mesh")
    eq(avatar.X, 70)
    eq(avatar.Y, 80)
    peers[1] = hero(1, "甲")
    peers[1].x, peers[1].facing = 15, 120
    refresh()
    eq(avatar.animation, "MelinoeRun")
    eq(avatar.angle, 120)
    eq(avatar.X, 75)
    refresh() -- Re-reading the same packet must not interrupt a run animation.
    eq(avatar.animation, "MelinoeRun")
    local label = first.label
    objects[first.replica] = nil
    refresh()
    eq(objects[label], nil)
    eq(objects[first.label].parent, first.replica)
    peers[2] = nil -- Our downed authority actor can disappear before its peers.
    refresh()
    eq(state.bySeat[2], nil)
    eq(objects[first.replica].X, 75)
    remote.id = 4
    refresh()
    eq(state.bySeat[1], nil)
    peers[2] = hero(2, "乙")
    refresh()
    assert(state.bySeat[2].arrow)
    remote.name = "F_Combat01"
    refresh()
    eq(next(state.bySeat), nil)
  end)

  test("partial native creation retires blank objects and retries labels and the local arrow", function()
    local g, state, objects = {}, {}, { [10001] = { X = 0, Y = 0 } }
    local heroes = { hero(1, "Mel") }
    viewport(g, objects)
    local room = { Name = "Hub_Main" }
    local remote = { name = "Hub_Main", id = 3 }
    local function refresh() Nameplates.update(state, g, room, heroes, 1, 10001, remote) end
    local attach = g.Attach
    g.Attach = function() error("attach failed") end
    assert(not pcall(refresh))
    eq(state.bySeat[1].label, nil)
    eq(objects[2000001], nil)
    local label, animation = g.CreateTextBox, g.SetAnimation
    g.Attach = attach
    g.CreateTextBox = function() error("label failed") end
    assert(not pcall(refresh))
    eq(objects[2000002], nil)
    g.CreateTextBox = label
    g.SetAnimation = function() error("arrow failed") end
    assert(not pcall(refresh))
    eq(objects[2000004], nil)
    local p = state.bySeat[1]
    eq(objects[p.label].text, "Mel")
    local rows = {}
    Nameplates.write(state, heroes, rows)
    assert(rows[1]:find("arrow=none name=Mel", 1, true))
    g.SetAnimation = animation
    refresh()
    eq(objects[p.arrow].animation, "CodexButton_Down")
    eq(objects[p.arrow].parent, 10001)
  end)

  test("named snapshots keep one seat and actor per login while accepting legacy entries", function()
    local function accepts(a, b)
      local client = setmetatable({ tick = 0 }, Connection)
      assert(client:accept(Messages.welcome(1, 4)))
      return client:accept(Messages.snapshot(1, { a, b }, {}))
    end
    assert(accepts(hero(1, "我"), hero(2, "友")))
    assert(accepts({ id = 1 }, { id = 2 }))
    assert(not accepts(hero(1, "我"), hero(1, "友")))
    assert(not accepts(hero(1, "我"), hero(2, "我")))
    local peer = hero(2, "友")
    peer.id = 10001
    assert(not accepts(hero(1, "我"), peer))
    assert(not accepts(hero(1, "我"), hero(2, "bad\nname")))
  end)
end

return { viewport = viewport, run = run }
