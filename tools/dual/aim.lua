-- Test-only attack direction readback for the dual pair (tools/dual,
-- docs/bots.md). prepare.ps1 copies this file into both staged plugins as
-- dual_aim.lua; the authority and guest probes call Aim.step every step.
-- Never part of src/.
--
-- D044: src/hack/aim.lua holds stock UseMouse false in memory in both
-- processes; this probe only reads back. Nothing here sets a config option.
--
-- dual-aim-state.txt (every 0.5 s): the stock GetConfigOptionValue UseMouse
--   readback, how many steps it was seen true (`trueSteps`, must stay 0
--   after the first H2T step) and the product line `Game:AimModeLine()`.
-- dual-ownfire.tsv (guest only): one line per local stock fire of the own
--   seat hero, `fire <socket.gettime> <localFacing> <authorityFacing> <fired>`,
--   localFacing = stock GetAngle of the local hero at the step the stock
--   WeaponsFiredRecord sum grew, authorityFacing = the seat's snap2 `a` the
--   own seat last saw (client/own_seat.lua own.authA).

local Aim = {}

function Aim.new()
  return { nextState = 0, steps = 0, trueSteps = 0, fired = nil, fires = 0 }
end

-- The stock value, or nil when it cannot be read.
function Aim.read(g)
  if type(g) ~= "table" or type(g.GetConfigOptionValue) ~= "function" then return nil end
  local ok, value = pcall(g.GetConfigOptionValue, { Name = "UseMouse" })
  if ok and type(value) == "boolean" then return value end
  return nil
end

-- Sum of the stock CurrentRun.WeaponsFiredRecord counts.
function Aim.firedCount(g)
  local run = type(g) == "table" and g.CurrentRun
  local record = type(run) == "table" and run.WeaponsFiredRecord
  local fired = 0
  for _, count in pairs(type(record) == "table" and record or {}) do
    if type(count) == "number" then fired = fired + count end
  end
  return fired
end

function Aim.facing(g)
  local run = type(g) == "table" and g.CurrentRun
  local hero = type(run) == "table" and run.Hero
  local id = type(hero) == "table" and hero.ObjectId
  if type(id) ~= "number" or type(g.GetAngle) ~= "function" then return nil end
  local ok, a = pcall(g.GetAngle, { Id = id })
  if ok and type(a) == "number" and a == a then return a % 360 end
end

function Aim.line(state, g, modeLine)
  local value = Aim.read(g)
  return ("useMouse=%s steps=%d trueSteps=%d fires=%d %s"):format(
    value == nil and "unknown" or tostring(value), state.steps, state.trueSteps, state.fires,
    modeLine or "aimMode=none")
end

-- opts: io (test double), modeLine (Game:AimModeLine()), own (guest own seat
-- table, enables dual-ownfire.tsv), clock (socket.gettime value).
function Aim.step(state, g, root, now, opts)
  opts = opts or {}
  local io_ = opts.io or io
  state.steps = state.steps + 1
  if Aim.read(g) == true then state.trueSteps = state.trueSteps + 1 end
  if opts.own then
    local fired = Aim.firedCount(g)
    if state.fired and fired > state.fired then
      state.fires = state.fires + 1
      local a, auth = Aim.facing(g), opts.own.authA
      local out = io_.open(root .. "dual-ownfire.tsv", "a")
      if out then
        out:write(("fire\t%.3f\t%s\t%s\t%d\n"):format(opts.clock or now, a and ("%.1f"):format(a) or "none",
          type(auth) == "number" and ("%.1f"):format(auth) or "none", fired))
        out:close()
      end
    end
    state.fired = fired
  end
  if now >= state.nextState then
    state.nextState = now + 0.5
    local out = io_.open(root .. "dual-aim-state.txt", "w")
    if out then out:write(Aim.line(state, g, opts.modeLine), "\n"); out:close() end
  end
end

return Aim
