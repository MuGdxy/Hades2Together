-- Room reward kinds decided per seat (lead 1B, D047 P5, D062). Part of the
-- Game class (hack/game.lua). Authority only.
--
-- Retail decides some rewards from "the player's" state: a PerfectClear
-- encounter gives the consolation prize when the hero took damage
-- (SpawnPerfectClearRoomReward, RewardLogic.lua:460-466), an opened
-- PerfectClear challenge switch likewise (HandleChallengeLoot,
-- EventLogic.lua:506-513). Encounter.PlayerTookDamage and
-- ChallengeEncounter.PlayerTookDamage are per seat (hack/seat_fields.lua), so
-- the decision is evaluated once per online seat, in that seat's context.
--
--   room reward       one world object stays the room's reward. Any seat
--                     that earned the normal reward: the normal object
--                     spawns (retail SpawnRoomReward, the normal branch);
--                     every seat consolation: retail as is. The per-seat
--                     kinds go into the reward's share record
--                     (gameplay/shares.lua record.kinds): a seat whose kind
--                     is not the object's takes its own kind, the retail
--                     consumable use on a stand-in in its context
--                     (Game:UseOwnKind, hack/seat_use.lua).
--   challenge switch  its opening is one world event (no share): the kinds
--                     are read back; when the opener earned the consolation
--                     and another seat the normal reward, retail
--                     HandleChallengeLoot runs as the lowest such seat (its
--                     normal reward spawns). The per-seat consolation and
--                     the per-seat challenge drops are perseat's (1C).
local SeatContext = import("hack/seat_context.lua")
local Shares = import("gameplay/shares.lua")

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
  -- EventLogic.lua:506-513
  HandleChallengeLoot = function(g, challengeSwitch, challengeEncounter)
    if challengeEncounter.EncounterType == "PerfectClear" and challengeEncounter.PlayerTookDamage then
      return Part.CONSOLATION
    end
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

-- Registry hook (owner "reward"): retail SpawnPerfectClearRoomReward.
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

-- Registry hook (owner "reward"): retail HandleChallengeLoot.
function Game:ChallengeLoot(original, challengeSwitch, challengeEncounter, ...)
  local g = rom.game
  if type(challengeSwitch) ~= "table" or type(challengeEncounter) ~= "table" then
    return original(challengeSwitch, challengeEncounter, ...)
  end
  local kinds, seats = self:SeatRewardKinds(Part.DECISIONS.HandleChallengeLoot, challengeSwitch, challengeEncounter)
  if not kinds then return original(challengeSwitch, challengeEncounter, ...) end
  local run = g.CurrentRun
  local opener = self:SeatOfHero(run.Hero)
  local as
  if opener and kinds[opener] and anyNormal(kinds) then
    for _, seat in ipairs(seats) do
      if not kinds[seat] then as = seat break end
    end
  end
  remember(self, ("rewardKinds decision=HandleChallengeLoot switch=%s kinds=%s opener=%s runsAs=%s"):format(
    tostring(challengeSwitch.ObjectId), kindsText(kinds, challengeSwitch.RewardType), tostring(opener or "none"),
    tostring(as or opener or "context")))
  if as then
    return SeatContext.scoped(self:SeatContext(), run, self:SeatHero(as), original, challengeSwitch, challengeEncounter, ...)
  end
  return original(challengeSwitch, challengeEncounter, ...)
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
