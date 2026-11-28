local Actions = import("protocol/actions.lua")

local Messages = {}

Messages.PROTOCOL = 1

function Messages.accepts(protocol)
  return protocol == Messages.PROTOCOL
end

function Messages.input(tick, playerId, moveX, moveY, buttons, aimX, aimY, seq)
  return {
    t = "in",
    tick = tick,
    playerId = playerId,
    moveX = moveX,
    moveY = moveY,
    buttons = buttons == nil and 0 or buttons,
    aimX = aimX == nil and 0 or aimX,
    aimY = aimY == nil and 0 or aimY,
    seq = seq,
  }
end

function Messages.hello(name, protocol)
  return {
    t = "hello",
    name = name,
    protocol = protocol or Messages.PROTOCOL,
  }
end

function Messages.roster(slots)
  return {
    t = "roster",
    slots = slots,
  }
end

function Messages.welcome(playerId, maxPlayers)
  return { t = "welcome", protocol = Messages.PROTOCOL, playerId = playerId, maxPlayers = maxPlayers }
end

function Messages.error(reason)
  return { t = "error", reason = reason }
end

local function integer(value, min, max)
  return type(value) == "number" and value >= min and value <= max and value % 1 == 0
end

function Messages.validAxis(value)
  return type(value) == "number" and value >= -1 and value <= 1
end

function Messages.validPlayerName(name)
  return type(name) == "string" and #name <= 64 and name:find("%S") ~= nil and not name:find("%c")
end

function Messages.validHello(msg)
  return Messages.accepts(msg.protocol) and Messages.validPlayerName(msg.name)
end

function Messages.validTick(tick)
  return integer(tick, 0, 9007199254740991)
end

function Messages.boonScope(opportunity)
  if type(opportunity) ~= "string" or #opportunity > 50 then return end
  local room, reward, round = opportunity:match("^([1-9]%d*)/([1-9]%d*)/([1-9]%d*)$")
  room, reward, round = tonumber(room), tonumber(reward), tonumber(round)
  if Messages.validTick(room) and Messages.validTick(reward) and Messages.validTick(round) then
    return room, reward, round
  end
end

-- The transport supplies the owner. No seat, actor or result is on this wire.
function Messages.validBoon(msg)
  if type(msg) ~= "table" or msg.t ~= "boon" or not Messages.boonScope(msg.opportunity)
    or type(msg.option) ~= "string" or #msg.option > 128 or not msg.option:match("^[%w_]+$") then return false end
  for key in pairs(msg) do
    if key ~= "t" and key ~= "opportunity" and key ~= "option" then return false end
  end
  return true
end

function Messages.validWallet(msg)
  if msg.t ~= "wallet" or msg.action ~= "gift:dora-first"
    or not Messages.validTick(msg.generation) or msg.generation < 1 then return false end
  if msg.op == "quote" then
    if msg.quote ~= nil then return false end
  elseif msg.op == "spend" then
    if not Messages.validTick(msg.quote) or msg.quote < 1 then return false end
  else
    return false
  end
  for key in pairs(msg) do
    if key ~= "t" and key ~= "op" and key ~= "action" and key ~= "generation" and key ~= "quote" then return false end
  end
  return true
end

function Messages.validHubQuest(msg)
  if msg.t ~= "hub-quest" or not Messages.validTick(msg.room) or msg.room < 1 or type(msg.quest) ~= "string"
    or #msg.quest > 128 or not msg.quest:match("^[%w_]+$") then return false end
  for key in pairs(msg) do
    if key ~= "t" and key ~= "quest" and key ~= "room" then return false end
  end
  return true
end

function Messages.validHubQuestResult(msg)
  return type(msg.line) == "string" and #msg.line <= 512 and not msg.line:find("%c")
end

function Messages.validWalletResult(msg)
  return (msg.op == "quote" or msg.op == "spend")
    and Messages.validTick(msg.generation) and msg.generation > 0
    and (msg.quote == nil or msg.op == "quote" and Messages.validTick(msg.quote) and msg.quote > 0)
    and type(msg.line) == "string" and #msg.line <= 512 and not msg.line:find("%c")
end

function Messages.validHubRows(room)
  if room.hubGeneration == nil then return room.hubRows == nil end
  if room.name ~= "Hub_Main" or not Messages.validTick(room.hubGeneration) or room.hubGeneration < 1
    or type(room.hubRows) ~= "table" or #room.hubRows > 128 then return false end
  for key, line in pairs(room.hubRows) do
    if not integer(key, 1, #room.hubRows) or type(line) ~= "string"
      or #line > 1024 or line:find("%c") then return false end
  end
  return true
end

local inputFields = {
  t = true, tick = true, playerId = true, seq = true,
  moveX = true, moveY = true, aimX = true, aimY = true, buttons = true,
}

function Messages.validInput(msg, maxPlayers)
  if type(msg) ~= "table" or msg.t ~= "in" then
    return false
  end
  for key in pairs(msg) do
    if not inputFields[key] then
      return false
    end
  end
  return integer(msg.playerId, 1, maxPlayers)
    and integer(msg.seq, 1, 9007199254740991)
    and Messages.validTick(msg.tick)
    and Messages.validAxis(msg.moveX) and Messages.validAxis(msg.moveY)
    and Messages.validAxis(msg.aimX) and Messages.validAxis(msg.aimY)
    and Actions.validMask(msg.buttons)
end

function Messages.snapshot(tick, heroes, enemies, room)
  return {
    t = "snap",
    tick = tick,
    heroes = heroes,
    enemies = enemies,
    room = room,
  }
end

function Messages.event(name, fields)
  local msg = { t = "ev", e = name }
  if fields then
    for key, value in pairs(fields) do
      msg[key] = value
    end
  end
  return msg
end

return Messages
