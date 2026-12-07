-- Reward kinds decided per seat (lead 1B, D047 P5, D062). Part of the Game
-- class (hack/game.lua). Authority only.
--
-- Retail decides some rewards from "the player's" state: an opened
-- challenge switch gives the consolation prize instead of its reward when
-- the hero took damage in a PerfectClear challenge, and drops its LootDrops
-- only when the hero took no damage (HandleChallengeLoot,
-- EventLogic.lua:506-536); a PerfectClear encounter's room reward likewise
-- (SpawnPerfectClearRoomReward, RewardLogic.lua:460-466; unreachable in the
-- shipped data v1.143476: no room lists that encounter, offline tests only).
-- ChallengeEncounter.PlayerTookDamage and Encounter.PlayerTookDamage are per
-- seat (hack/seat_fields.lua), so each decision is evaluated once per online
-- seat, in that seat's context. The world keeps one object per reward; every
-- seat has its own share of it (multiplayer/shares.lua, record.kinds[seat]):
--
--   challenge switch  retail HandleChallengeLoot runs once: as the opener
--                     when it took no damage, else as the lowest seat that
--                     took none (the normal reward and the drops spawn), else
--                     as the opener (every seat took damage: retail as is).
--                     What it spawned becomes shares: the reward object
--                     (kinds: the consolation prize for a seat that took
--                     damage in a PerfectClear challenge) and each LootDrops
--                     object (Shares.NONE for a seat that took damage). A
--                     loot object (a pom) is a loot share (hack/stock_boon.lua
--                     Stock.register), a consumable a pickup share
--                     (hack/seat_use.lua). Money (GushMoney) and Health (a
--                     heal) are no object and stay retail.
--   room reward       (SpawnPerfectClearRoomReward) any seat that earned the
--                     normal reward: the normal object spawns (retail
--                     SpawnRoomReward, the normal branch); every seat
--                     consolation: retail as is.
--
-- A seat whose kind is not the object's takes its own kind: the retail
-- consumable use on a stand-in in its context (Game:UseOwnKind).
local SeatContext = import("hack/seat_context.lua")
local Shares = import("multiplayer/shares.lua")
local StockBoon = import("hack/stock_boon.lua")

local Part = { methods = {} }
local Game = Part.methods

Part.CONSOLATION = "RoomRewardConsolationPrize"

-- The retail reward-kind decisions, the conditions copied from retail
-- (Fields.RETAIL_BASIS watches their sources): the kind retail gives the
-- hero of the running context instead of the normal reward, or nil.
Part.DECISIONS = {
  -- RewardLogic.lua:460-466
  SpawnPerfectClearRoomReward = function(g)
    local encounter = g.CurrentRun.CurrentRoom.Encounter
    if encounter.PlayerTookDamage then return Part.CONSOLATION end
  end,
  -- EventLogic.lua:511-513
  HandleChallengeLoot = function(g, challengeSwitch, challengeEncounter)
    if challengeEncounter.EncounterType == "PerfectClear" and challengeEncounter.PlayerTookDamage then
      return Part.CONSOLATION
    end
  end,
  -- EventLogic.lua:527: the LootDrops only without damage.
  ChallengeLootDrops = function(g, challengeSwitch, challengeEncounter)
    if challengeEncounter.PlayerTookDamage then return Shares.NONE end
  end,
}

-- decide(g, ...) once per online seat with a hero, in that seat's context.
-- Returns kinds ([seat] = the decided kind or false: the normal reward) and
-- the seats, or nil without an active seat context (retail decides once).
function Game:SeatRewardKinds(decide, ...)
  local g = rom.game
  local run = g.CurrentRun
  local s = self:SeatContext()
  if type(run) ~= "table" or not SeatContext.active(s) then return nil end
  local seats = self:UseSeats()
  if #seats == 0 then return nil end
  local kinds = {}
  for _, seat in ipairs(seats) do
    local hero = self:SeatHero(seat)
    local kind
    if run.Hero == hero then
      kind = decide(g, ...)
    else
      kind = SeatContext.scoped(s, run, hero, decide, g, ...)
    end
    kinds[seat] = kind or false
  end
  return kinds, seats
end

local function anyNormal(kinds)
  for _, kind in pairs(kinds) do
    if not kind then return true end
  end
  return false
end

local function remember(self, line)
  local list = self.rewardKindLines or {}
  self.rewardKindLines = list
  list[#list + 1] = line
  while #list > 4 do table.remove(list, 1) end
end

local function kindsText(kinds, normal)
  local out = {}
  for seat, kind in pairs(kinds) do out[seat] = kind or normal or "normal" end
  return Shares.kindsText(out)
end

-- The per-seat kinds of an object named `name`: [seat] = the decided kind or
-- `name`; nil when every seat's is the same (every share is the object's).
local function objectKinds(kinds, name)
  local out, first, same = {}, nil, true
  for seat, kind in pairs(kinds) do
    out[seat] = kind or name
    if first == nil then first = out[seat] elseif first ~= out[seat] then same = false end
  end
  if same and first == name then return nil end
  return out
end

-- Registry hook (owner "rewardKind"): retail SpawnPerfectClearRoomReward.
function Game:PerfectClearReward(original, eventSource, args, ...)
  local g = rom.game
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local load = room and self:LoadedRoom(room)
  local encounter = room and room.Encounter
  local kinds = load and type(encounter) == "table" and self:SeatRewardKinds(Part.DECISIONS.SpawnPerfectClearRoomReward)
  if not kinds or not anyNormal(kinds) then
    -- Every seat earned the consolation (or nobody is seated): retail.
    if kinds then remember(self, ("rewardKinds decision=SpawnPerfectClearRoomReward kinds=%s spawned=retail"):format(kindsText(kinds))) end
    return original(eventSource, args, ...)
  end
  -- The seats whose share is another kind than the object; the normal
  -- seats' kind is the object's (filled in once it is known).
  local decided = {}
  for seat, kind in pairs(kinds) do
    if kind then decided[seat] = kind end
  end
  Shares.decide(load, encounter, decided)
  -- Retail SpawnPerfectClearRoomReward's normal branch (RewardLogic.lua:466).
  local reward = g.SpawnRoomReward(eventSource, args)
  local name = type(reward) == "table" and reward.Name or nil
  if name and Shares.decided(load, encounter, reward) == decided then
    for seat, kind in pairs(kinds) do
      if not kind then decided[seat] = name end
    end
  end
  remember(self, ("rewardKinds decision=SpawnPerfectClearRoomReward kinds=%s spawned=%s object=%s"):format(
    kindsText(kinds, name), tostring(name), tostring(type(reward) == "table" and reward.ObjectId)))
end

-- The room's objects with a retail use: what a retail call spawned is the
-- difference before and after.
local function useObjects(g)
  local out, map = {}, g.MapState
  for id, object in pairs(type(map) == "table" and type(map.ActiveObstacles) == "table" and map.ActiveObstacles or {}) do
    out[id] = object
  end
  for id, object in pairs(type(g.LootObjects) == "table" and g.LootObjects or {}) do out[id] = object end
  return out
end

-- A spawned reward object becomes a share record with per-seat kinds: a
-- loot object (a pom) a loot share, a consumable a pickup share.
function Game:RegisterRewardShare(load, object, kinds)
  local g = rom.game
  if Shares.find(load, object.ObjectId) then return "known" end
  if StockBoon.isShareLoot(g, object) then
    StockBoon.register(self, g, load, object, kinds)
    return "loot"
  end
  Shares.new(load, "pickup", object, { id = object.ObjectId, kinds = kinds })
  return "pickup"
end

-- Registry hook (owner "rewardKind"): retail HandleChallengeLoot.
function Game:ChallengeLoot(original, challengeSwitch, challengeEncounter, ...)
  local g = rom.game
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local load = room and self:LoadedRoom(room)
  if not load or type(challengeSwitch) ~= "table" or type(challengeEncounter) ~= "table" then
    return original(challengeSwitch, challengeEncounter, ...)
  end
  local kinds, seats = self:SeatRewardKinds(Part.DECISIONS.HandleChallengeLoot, challengeSwitch, challengeEncounter)
  local drops = kinds and self:SeatRewardKinds(Part.DECISIONS.ChallengeLootDrops, challengeSwitch, challengeEncounter)
  if not kinds or not drops then return original(challengeSwitch, challengeEncounter, ...) end
  local run = g.CurrentRun
  local opener = self:SeatOfHero(run.Hero)
  -- The seat retail runs as: the opener when it took no damage, else the
  -- lowest seat that took none; every seat took damage: the opener.
  local as = opener
  if not opener or drops[opener] then
    for _, seat in ipairs(seats) do
      if not drops[seat] then as = seat break end
    end
  end
  local before = useObjects(g)
  local results
  if as and as ~= opener then
    results = table.pack(SeatContext.scoped(self:SeatContext(), run, self:SeatHero(as), original, challengeSwitch,
      challengeEncounter, ...))
  else
    results = table.pack(original(challengeSwitch, challengeEncounter, ...))
  end
  -- What retail spawned: the reward object (RewardLogic MetaCurrency builds a
  -- MetaCurrencyDrop) and the LootDrops.
  local rewardType = challengeSwitch.RewardType
  local main = rewardType == "MetaCurrency" and "MetaCurrencyDrop" or rewardType
  local spawned, ids, after = {}, {}, useObjects(g)
  for id in pairs(after) do
    if before[id] == nil then ids[#ids + 1] = id end
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local object = after[id]
    if type(object) == "table" and object.ObjectId == id and type(object.Name) == "string"
      and type(object.OnUsedFunctionName) == "string" then
      local objectKindsOf
      if object.Name == main then
        objectKindsOf = kinds
      elseif type(challengeEncounter.LootDrops) == "table" and challengeEncounter.LootDrops[object.Name] ~= nil then
        objectKindsOf = drops
      end
      if objectKindsOf then
        local share = self:RegisterRewardShare(load, object, objectKinds(objectKindsOf, object.Name))
        spawned[#spawned + 1] = ("%s:%d:%s"):format(object.Name, id, share)
      end
    end
  end
  remember(self, ("rewardKinds decision=HandleChallengeLoot switch=%s kinds=%s drops=%s opener=%s runsAs=%s spawned=%s"):format(
    tostring(challengeSwitch.ObjectId), kindsText(kinds, main), kindsText(drops, "yes"), tostring(opener or "none"),
    tostring(as or "context"), #spawned > 0 and table.concat(spawned, ",") or "none"))
  return table.unpack(results, 1, results.n)
end

function Game:RewardKindHooks()
  return {
    { "SpawnPerfectClearRoomReward", function(nextFn, ...) return self:PerfectClearReward(nextFn, ...) end },
    { "HandleChallengeLoot", function(nextFn, ...) return self:ChallengeLoot(nextFn, ...) end },
  }
end

function Game:RewardKindLines()
  local lines = {}
  for _, line in ipairs(self.rewardKindLines or {}) do lines[#lines + 1] = line end
  return lines
end

return Part
