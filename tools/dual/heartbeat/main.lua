-- Test-only heartbeat for the dual-instance probe (tools/dual). Not part of
-- the released mod. Every 0.5 s it rewrites <USERPROFILE>\Hades2Together\
-- dual-heartbeat.txt with this process's draw-frame count, the game's Lua
-- world time and the current room name, so `h2t.ps1 dual status` can tell
-- whether each Hades II keeps running its Lua update.
local g = rom.game
local path = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\dual-heartbeat.txt"
local frames, nextWrite = 0, 0

local function roomName()
  local hub = g.CurrentHubRoom
  if type(hub) == "table" and hub.Name then return hub.Name end
  local run = g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  return type(room) == "table" and room.Name or "none"
end

rom.gui.add_always_draw_imgui(function()
  frames = frames + 1
  local now = os.clock()
  if now < nextWrite then return end
  nextWrite = now + 0.5
  local hasWorld, world = pcall(function() return g._worldTime end)
  if not hasWorld then world = nil end
  local ok, room = pcall(roomName)
  local line = ("frames=%d worldTime=%s room=%s utc=%d\n"):format(frames,
    type(world) == "number" and ("%.3f"):format(world) or "none", ok and room or "error", os.time())
  local file = io.open(path, "w")
  if file then file:write(line); file:close() end
end)
