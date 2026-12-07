-- Test package (D029; installed as test/teleport.lua, never part of the release
-- mod): the one pre-state teleport of a seat's hero (testing.md rule 8: when
-- walking is not what is tested, place the hero by CLI; shared by every task).
--   teleport <seat> <x>,<y>
--       the stock Teleport of the seat's hero unit to that world position
--       (Teleport({ Id, OffsetX = x, OffsetY = y }) without a destination
--       places the unit at (x, y); client/own_seat.lua moves the local hero
--       the same way).
--   teleport <seat> near <object> [dist]
--       next to an object: <object> is an object id, a stock name (the room's
--       NPC/unit of that name in ActiveEnemies, an active obstacle, an offered
--       exit door, a loot object), or seat:<n> (another seat's hero). The stock
--       Teleport with DestinationId and OffsetX = -dist (default 100).
-- Runs on the authority. Readback: the hero's position after the teleport,
-- the distance to the target and, when the build has it, Game:SeatInUseReach
-- (the one "in Use reach" test). The guest's own-seat prediction takes the
-- jump as one normal authority correction (ownSeat snap count; trio teleport
-- reads it back).

local Session = import("protocol/session.lua")
local TeleportAction = import("hack/teleport_action.lua")

local Teleport = {}
local Game = {}
Teleport.methods = Game

local function valid(word)
  return type(word) == "string" and word:match("^[%w_:]+$") ~= nil and #word <= 64
end

local function request(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local out = {}
  for i = 1, req and #words - 1 or #words do out[i] = words[i] end
  return out, req and (" req=" .. req) or ""
end

-- The object `target` names in the loaded room: { id, name, table } or nil.
function Game:TestTeleportTarget(target)
  local g = rom.game
  local seat = target:match("^seat:(%d+)$")
  if seat then
    local hero = self:SeatHero(tonumber(seat))
    if type(hero) == "table" and hero.ObjectId then return { id = hero.ObjectId, name = "seat" .. seat, object = hero } end
    return nil
  end
  local id = tonumber(target)
  local map = type(g.MapState) == "table" and g.MapState or {}
  local sources = { g.ActiveEnemies, map.ActiveObstacles, map.OfferedExitDoors, g.LootObjects }
  local best
  for _, list in ipairs(sources) do
    for oid, object in pairs(type(list) == "table" and list or {}) do
      if type(object) == "table" and object.ObjectId == oid and (oid == id or object.Name == target)
        and (not best or oid < best.id) then
        best = { id = oid, name = tostring(object.Name), object = object }
      end
    end
  end
  return best
end

-- Returns a readback table or nil and why.
function Game:TestTeleport(seat, x, y, target, dist)
  local g = rom.game
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId then return nil, "seat " .. tostring(seat) .. " has no hero here" end
  if type(g.Teleport) ~= "function" then return nil, "stock Teleport unavailable" end
  local found, destArgs
  if target then
    found = self:TestTeleportTarget(target)
    if not found then return nil, "no object " .. target .. " in this room" end
    local d = dist or 100
    destArgs = { DestinationId = found.id, OffsetX = -d, OffsetY = 0 }
    local ok, tpInfo = TeleportAction.run(g, hero.ObjectId, destArgs)
    if not ok then return nil, tostring(tpInfo) end
    if type(g.IsLocationBlocked) == "function" then
      local okB, blk = pcall(g.IsLocationBlocked, { Id = hero.ObjectId, CheckUnits = false })
      if okB and blk == true then
        for _, cand in ipairs({
          { 0, d }, { d, 0 }, { 0, -d }, { -d, d }, { d, d }, { 0, d * 1.5 },
        }) do
          TeleportAction.run(g, hero.ObjectId, { DestinationId = found.id, OffsetX = cand[1], OffsetY = cand[2] })
          local okC, blkC = pcall(g.IsLocationBlocked, { Id = hero.ObjectId, CheckUnits = false })
          if okC and blkC == false then break end
        end
      end
    end
  else
    destArgs = { OffsetX = x, OffsetY = y }
    local ok, tpInfo = TeleportAction.run(g, hero.ObjectId, destArgs)
    if not ok then return nil, tostring(tpInfo) end
  end
  local hx, hy = self:location(hero.ObjectId)
  local out = { seat = seat, id = hero.ObjectId, x = hx, y = hy }
  if found then
    local ox, oy = self:location(found.id)
    out.target, out.targetId = found.name, found.id
    out.distance = hx and ox and math.sqrt((ox - hx) ^ 2 + (oy - hy) ^ 2) or nil
    if type(self.SeatInUseReach) == "function" then
      local inReach, _, reach = self:SeatInUseReach(seat, found.object)
      out.inReach, out.reach = inReach == true, reach
    end
  end
  return out
end

local function fmt(value)
  return value and ("%.1f"):format(value) or "none"
end

function Teleport.teleport(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  local usage = "ERR usage: teleport <seat> <x>,<y> | teleport <seat> near <object|id|seat:n> [dist]" .. tail
  if not Session.isAuthority(console.session) or not game then return "ERR teleport requires local authority" .. tail end
  local seat = tonumber((words[2] or ""):match("^[1-9]%d*$") or "")
  if not seat then return usage end
  local x, y, target, dist
  if #words == 3 then
    x, y = (words[3] or ""):match("^(%-?[%d.]+),(%-?[%d.]+)$")
    x, y = tonumber(x), tonumber(y)
    if not x or not y then return usage end
  elseif (#words == 4 or #words == 5) and words[3] == "near" and valid(words[4]) then
    target = words[4]
    dist = words[5] and tonumber(words[5]:match("^[%d.]+$") or "")
    if words[5] and not dist then return usage end
  else
    return usage
  end
  local ok, out, why = pcall(game.TestTeleport, game, seat, x, y, target, dist)
  if not ok or not out then return "ERR teleport " .. (tostring(why or out):gsub("%s", "_")) .. tail end
  return ("OK teleport seat=%d x=%s y=%s target=%s distance=%s reach=%s inReach=%s%s"):format(seat, fmt(out.x), fmt(out.y),
    out.target and (out.target .. ":" .. out.targetId) or "none", fmt(out.distance), fmt(out.reach),
    out.inReach == nil and "none" or tostring(out.inReach), tail)
end

return Teleport
