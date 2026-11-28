local HubRoom = import("hack/hub_room.lua")
local Transition = { deadStatus = "guest dead for this night" }

function Transition.run(stock, room)
  local run = stock.CurrentRun
  if not run or not room or room == stock.CurrentHubRoom or room.Name == HubRoom.name
    or (stock.HubRoomData and stock.HubRoomData[room.Name])
    or (stock.SessionMapState and stock.SessionMapState.HandlingDeath)
    or (run.Hero and run.Hero.IsDead) then return end
  return run
end

function Transition.capture(stock, state)
  if not state.run or state.run ~= Transition.run(stock, state.room) then return end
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
