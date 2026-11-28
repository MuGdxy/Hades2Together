-- One persistent TCP player. The terminal appends commands to this connection's
-- private journal so waiting for a console line never stops snapshot polling.
local root, journal = assert(arg[1], "expected plugin directory"), assert(arg[2], "expected empty command file")
package.path = root .. "/?.lua;" .. package.path
function import(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
local Connection = import("client/connection.lua")
local Input = import("client/input.lua")
local Status = import("dev/observer_status.lua")
local socket = require("socket")
local config = assert(loadfile(root .. "/config.lua"))()
assert(config.role == "play", "expected a play configuration")
local initial = assert(io.open(journal, "rb"))
assert(initial:seek("end") == 0, "use a fresh command file for each connection")
initial:close()
io.stdout:setvbuf("no")
local transcript = assert(io.open(journal .. ".log", "wb"))
local function report(line)
  print(line)
  assert(transcript:write(line, "\n"))
  assert(transcript:flush())
end
local client = assert(Connection.connect(socket, config.playerPort, config.playerName, config.serverAddress))
report("connected name=" .. config.playerName .. " waiting for seat")
-- The game opens its listener before loading the room. Network polling runs
-- on the game thread and can start several seconds after TCP connects.
local untilWelcome = socket.gettime() + 90
local offset, partial, reason = 0, ""

local function command(line)
  local words = {}
  for word in line:gmatch("%S+") do words[#words + 1] = word end
  if words[1] == "quit" and #words == 1 then return false end
  if words[1] == "status" and #words == 1 then
    report(Status.format(client.snapshot, { connection = client.playerId and "joined" or "connecting",
      seat = client.playerId, sentSeq = client.seq, reason = reason }))
  elseif words[1] == "input" then
    local state, err = Input.parse(words, 2)
    if state then
      local ok
      ok, err = client:sendInput(state)
      if ok then report(("sent_input seat=%d seq=%d x=%g y=%g buttons=%d"):format(
        client.playerId, client.seq, state.moveX, state.moveY, state.buttons)) end
    end
    if err then report("ERR " .. err) end
  elseif words[1] == "boon" and #words == 3 then
    local ok, err = client:chooseBoon(words[2], words[3])
    if ok then report("sent_boon seat=" .. client.playerId .. " opportunity=" .. words[2] .. " option=" .. words[3])
    else report("ERR " .. err) end
  elseif words[1] == "quest" and words[2] == "claim" and (#words == 3 or #words == 4) then
    local room = words[4] and words[4]:match("^@([1-9]%d*)$")
    if words[4] and not room then
      report("ERR invalid Crossroads instance")
    else
      local sent, failure = client:claimHubQuest(words[3], tonumber(room))
      if sent then report("sent_quest seat=" .. client.playerId .. " quest=" .. words[3])
      else report("ERR " .. failure) end
    end
  elseif words[1] == "wallet" then
    local generation = line:match(" @([1-9]%d*)$")
    if generation then words[#words] = nil end
    local op, action, quote = words[2], words[3], words[4]
    if (op == "quote" and #words ~= 3) or (op == "spend" and #words ~= 4)
      or (quote and not quote:match("^[1-9]%d*$")) then
      report("ERR commands: wallet quote gift:dora-first | wallet spend gift:dora-first <quoteId>")
    else
      local sent, failure = client:wallet(op, action, tonumber(quote), tonumber(generation))
      if sent then report("sent_wallet seat=" .. client.playerId .. " op=" .. op)
      else report("ERR " .. failure) end
    end
  else
    report("ERR commands: status | input <x> <y> [V1 action ...] | boon <room/reward/round> <option> | quest claim <quest> | wallet quote|spend gift:dora-first [quoteId] | quit")
  end
  return true
end

while true do
  local events, failure = client:poll()
  for _, event in ipairs(events or {}) do
    if event.kind == "welcome" then
      report("joined name=" .. config.playerName .. " seat=" .. client.playerId)
      local ready = assert(io.open(journal .. ".joined", "w"))
      ready:write(tostring(client.playerId))
      ready:close()
    elseif event.kind == "error" then
      reason = event.msg.reason
      report("ERR authority " .. reason)
      if not client.playerId then
        client:close()
        transcript:close()
        error(reason, 0)
      end
    elseif event.kind == "wallet-result" then
      report(event.msg.line)
      local receipt = assert(io.open(journal .. ".wallet", "ab"))
      assert(receipt:write(event.msg.line, "\n"))
      assert(receipt:close())
    elseif event.kind == "hub-quest-result" then
      report(event.msg.line)
    end
  end
  assert(not failure, reason or failure)
  assert(client.playerId or socket.gettime() < untilWelcome, "welcome timeout")
  local file = assert(io.open(journal, "rb"))
  assert(file:seek("set", offset))
  local chunk = file:read(4096) or ""
  file:close()
  offset = offset + #chunk
  partial = partial .. chunk
  while true do
    local newline = partial:find("\n", 1, true)
    if not newline then break end
    local line = partial:sub(1, newline - 1)
    partial = partial:sub(newline + 1)
    if not command(line) then client:close(); transcript:close(); return end
  end
  assert(#partial <= 4096, "command too long")
  socket.sleep(0.01)
end
