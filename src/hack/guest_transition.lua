local Transition = { deadStatus = "guest down in this room" }

local function positive(value)
  return type(value) == "number" and value > 0 and value < math.huge
end

function Transition.isDown(actor)
  return actor and (actor.IsDead or actor.Health == 0)
end

function Transition.capture(run, state)
  if not run or state.run ~= run then return end
  local actor = state.actor
  if not actor then return state.health end
  local hp, maxHp = actor.Health, actor.MaxHealth
  if Transition.isDown(actor) then return { dead = true, maxHp = positive(maxHp) and maxHp or nil } end
  if positive(hp) and positive(maxHp) then
    return { hp = hp, maxHp = maxHp }
  end
end

-- The caller has confirmed the destination exists. The old table can be
-- absent in a retained state from before room identity was kept.
function Transition.arrive(state, run, room, load)
  if not run or state.run ~= run then return end
  local health = state.health
  if health and health.dead and type(state.load) == "number" then
    if load == state.load and not state.room then state.room = room end
    if load > state.load and room ~= state.room then
      return { hp = 1, maxHp = health.maxHp }
    end
  end
  return health
end

return Transition
