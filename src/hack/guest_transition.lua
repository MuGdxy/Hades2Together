local Transition = { deadStatus = "guest dead for this night" }

function Transition.capture(run, state)
  if not run or state.run ~= run then return end
  local actor = state.actor
  if not actor then return state.health end
  local hp, maxHp = actor.Health, actor.MaxHealth
  if actor.IsDead or hp == 0 then return { dead = true } end
  if type(hp) == "number" and hp > 0 and hp < math.huge
    and type(maxHp) == "number" and maxHp > 0 and maxHp < math.huge then
    return { hp = hp, maxHp = maxHp }
  end
end

return Transition
