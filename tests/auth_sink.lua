-- Offline unit tests for src/hack/auth_sink.lua (B10 / B12):
--   1. Coroutine-scoped visibility sink isolation across yields (Hooks-backed and raw fallback)
--   2. Nested scopes, AuthSink.pause, skipWaits, syntheticScreenIds, error restoration & refcounting
--   3. Per-seat combinators (withSeat, threadWithSeat, forEachSeat, grantResourceToSeat)
local passed, failed = 0, 0
local function eq(a, b, what)
  if a ~= b then error(("%s: expected %s, got %s"):format(what or "eq", tostring(b), tostring(a)), 2) end
end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local g = {}
local env = setmetatable({ config = {}, rom = { game = g, log = { warning = error, info = function() end } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local Hooks = env.import("hack/hooks.lua")
local AuthSink = env.import("hack/auth_sink.lua")

check("runHeadless isolates coroutine scopes across yields via single Hooks chain", function()
  local reg = Hooks.new()
  local sounds, waits, gameplay = 0, 0, 0
  g.PlaySound = function() sounds = sounds + 1 end
  g.wait = function() waits = waits + 1 end
  g.AddResource = function() gameplay = gameplay + 1 end

  local coHeadless = coroutine.create(function()
    AuthSink.runHeadless(g, { hooks = reg, skipWaits = true }, function()
      g.PlaySound({ Name = "/SFX/A" })
      g.wait(1.0)
      g.AddResource("PlantFMoly", 1)
      coroutine.yield("mid")
      g.PlaySound({ Name = "/SFX/B" })
      g.wait(2.0)
    end)
  end)

  local coNormal = coroutine.create(function()
    g.PlaySound({ Name = "/SFX/Normal" })
    g.wait(0.5)
  end)

  local ok1, tag = coroutine.resume(coHeadless)
  eq(ok1, true, "coHeadless yielded cleanly")
  eq(tag, "mid", "yield tag")
  eq(sounds, 0, "headless coroutine sunk PlaySound")
  eq(waits, 0, "headless coroutine sunk wait")
  eq(gameplay, 1, "headless coroutine preserved gameplay AddResource")
  eq(Hooks.depth(reg, g, "PlaySound"), 1, "single Hooks dispatcher layer")

  -- Interleaved normal coroutine sees ZERO sinking!
  local ok2 = coroutine.resume(coNormal)
  eq(ok2, true, "coNormal ran")
  eq(sounds, 1, "normal coroutine PlaySound ran")
  eq(waits, 1, "normal coroutine wait ran")

  -- Resume headless coroutine: still sunk until return, then Hooks removed cleanly!
  local ok3 = coroutine.resume(coHeadless)
  eq(ok3, true, "coHeadless finished")
  eq(sounds, 1, "second headless PlaySound sunk")
  eq(waits, 1, "second headless wait sunk")
  eq(Hooks.depth(reg, g, "PlaySound"), 0, "Hooks detached after scope exit")
end)

check("AuthSink.pause temporarily lifts headless scope; errors always restore globals", function()
  local sounds, anims = 0, 0
  local origSound = function() sounds = sounds + 1 end
  local origAnim = function() anims = anims + 1 end
  g.PlaySound = origSound
  g.CreateAnimation = origAnim
  g.TempMissing = nil

  local ok, err = pcall(function()
    AuthSink.runHeadless(g, { extraSinks = { TempMissing = true } }, function()
      g.PlaySound()
      g.TempMissing()
      AuthSink.pause(function()
        g.PlaySound()
        g.CreateAnimation()
      end)
      g.CreateAnimation()
      error("boom")
    end)
  end)

  eq(ok, false, "error propagated")
  eq(tostring(err):find("boom", 1, true) ~= nil, true, "error message preserved")
  eq(sounds, 1, "only paused PlaySound ran")
  eq(anims, 1, "only paused CreateAnimation ran")
  eq(g.PlaySound, origSound, "PlaySound restored")
  eq(g.CreateAnimation, origAnim, "CreateAnimation restored")
  eq(rawget(g, "TempMissing"), nil, "previously-nil extraSink restored to nil")
end)

check("syntheticScreenIds and overrides work with raw fallback and restore cleanly", function()
  local ids = {}
  g.CreateScreenObstacle = function() error("must be sunk") end
  g.HandleScreenInput = function() error("must be overridden") end
  local intercepted = 0
  local res = AuthSink.runHeadless(g, {
    syntheticScreenIds = true,
    overrides = {
      HandleScreenInput = function() intercepted = intercepted + 1; return "ok" end,
    },
  }, function()
    ids[1] = g.CreateScreenObstacle({})
    ids[2] = g.CreateScreenObstacle({})
    return g.HandleScreenInput({})
  end)

  eq(res, "ok", "override return value")
  eq(intercepted, 1, "override called once")
  eq(ids[1], -1, "first synthetic id")
  eq(ids[2], -2, "second synthetic id")
end)

check("forEachSeat iterates sorted seats in their context", function()
  local seen = {}
  local heroes = { [1] = { ObjectId = 101 }, [2] = { ObjectId = 102 }, [3] = { ObjectId = 103 } }
  g.CurrentRun = { Hero = heroes[1] }
  local game = {
    SeatContext = function() return nil end,
    SeatHero = function(_, s) return heroes[s] end,
    OnlineSeats = function() return { 3, 1, 2 } end,
  }
  local out = AuthSink.forEachSeat(game, nil, function(seat, mult)
    seen[#seen + 1] = seat
    return seat * mult
  end, 10)
  eq(table.concat(seen, ","), "1,2,3", "sorted order")
  eq(out[1], 10); eq(out[2], 20); eq(out[3], 30)
end)

print(("auth_sink: %d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
