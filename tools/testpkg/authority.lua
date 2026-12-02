-- Test package (D029; installed by tools/dual/plugin.ps1 as test/authority.lua,
-- never part of the release mod): authority pre-state commands for tests.
--   env kill-all   the stock Kill of every hostile of the loaded room (D035)
--   env cage       the stock use of the next reward cage of a Fields room (D035)
--   enter <map>    direct load of F_Test or F_Combat01 into a process without
--                  a run (/AllowSaveLoad=false)
--   weapon <seat> <WeaponName>
--                  stock EquipPlayerWeapon on the seat's hero (pred2 pre-state;
--                  the first seat only: a guest seat's unit has the native
--                  default staff, native/host-input/guest-staff.hpp)
--   trait <seat> add <TraitName> [Rarity] | remove <TraitName>
--                  stock GetProcessedTraitData + AddTraitToHero / RemoveTrait
--                  in the seat's context (pred2 pre-state: "the seat holds
--                  this boon", D035)
-- The console and control page keep the same commands (D037); test/init.lua
-- registers them and adds these methods to Game.

local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local GuestInput = import("hack/guest_input.lua")
local Personal = import("hack/seat_personal.lua")
local SeatContext = import("hack/seat_context.lua")
local SeatConfig = import("gameplay/seat_config.lua")

local Authority = {}
local Game = {}
Authority.methods = Game

local TEST_MAPS = { F_Test = true, F_Combat01 = true }
local MAIN_HUB = "Hub_Main"
local ENTER_TIMEOUT = 20

local function gameCall(name, args)
  local fn = rom and rom.game[name]
  if type(fn) ~= "function" then return nil end
  return pcall(fn, args)
end

local function stockName(value)
  return type(value) == "string" and #value > 0 and #value <= 128 and not value:find("%c")
end

local function stockId(value)
  return Messages.validTick(value) and value > 0
end

local function activeEnemy(activeEnemies, id)
  local unit = activeEnemies[id]
  if type(unit) == "table" and unit.ObjectId == id and not unit.IsDead then return unit end
end

local function killRoom(self)
  local g = rom.game
  local room = self:ActiveRoom(g)
  local load = room and self:LoadedRoom(room)
  local run = g.CurrentRun
  -- The representative seat's hero attacks (D049: the run's "the hero").
  local hero = self:Representative()
  if not load or room.Leaving or load.mapState.HandlingDeath or self.enterRequest
    or (g.CurrentHubRoom or run.CurrentRoom) ~= room or not stockName(room.Name)
    or type(room.Kills) ~= "table" or type(room.ActiveEncounters) ~= "table"
    or type(g.ActiveEnemies) ~= "table" or type(g.MapState) ~= "table"
    or type(hero) ~= "table" or not stockId(hero.ObjectId) then return end
  return { load = load, run = run, hero = hero, heroId = hero.ObjectId, map = g.MapState, enemies = g.ActiveEnemies,
    attacker = hero, attackerId = hero.ObjectId }, room
end

local function killWorld(self)
  local world, room = killRoom(self)
  if not world then return end
  local ok, alive = gameCall("IsAlive", { Id = world.heroId })
  if ok and alive == true and self:HeroStands(room, world.hero) then return world end
end

local function sameKillRoom(self, world)
  local g = rom.game
  local load, room = world.load, world.load.room
  return self.roomLoad == load and self.map == load.name and not self.enterRequest
    and g.CurrentRun == world.run and self:Representative() == world.hero and world.hero.ObjectId == world.heroId
    and (room.Name == MAIN_HUB or not world.hero.IsDead)
    and (g.CurrentHubRoom or world.run.CurrentRoom) == room and not room.Leaving
    and g.SessionState and g.SessionState.MapLoads == load.generation
    and g.SessionMapState == load.mapState and load.mapState.DeferredObstacleInitializationFinished == true
    and not load.mapState.HandlingDeath and g.MapState == world.map and g.ActiveEnemies == world.enemies
end

local function groupIds(name)
  local ok, ids = gameCall("GetIds", { Name = name })
  if not ok or type(ids) ~= "table" then return end
  local members = {}
  for _, id in ipairs(ids) do
    if stockId(id) then members[id] = true end
  end
  return members
end

local function killTarget(self, world, id, unit, stockBoss)
  if not unit or unit == world.hero or id == world.heroId or unit.Charmed or unit.AlwaysTraitor
    or unit.TrainingTarget or not stockName(unit.Name) or unit.Name:match("^NPC_") then return false end
  for _, group in ipairs(unit.Groups or {}) do
    if group == "HeroTeam" or group == "NPCs" and not stockBoss or group == "Summons" then return false end
  end
  for seat in pairs(self.session.slots) do
    local hero = self:SeatHero(seat)
    if hero and (hero == unit or hero.ObjectId == id) then return false end
  end
  local states = GuestInput.states(self)
  for _, seat in ipairs(GuestInput.seats(self:StockSeat(), self.session.slots, states)) do
    local state = states[seat]
    if state and state.room == world.load.room and state.load == world.load.generation
      and (state.id == id or state.actor == unit) then return false end
    local guest = GuestInput.actor(rom.data, seat)
    if guest and guest.load == world.load.generation and (guest.id == id or guest.actor == unit) then return false end
  end
  local args = { Id = id }
  local existsRead, exists = gameCall("IdExists", args)
  if not existsRead or type(exists) ~= "boolean" then return nil, "cannot read enemy existence" end
  if not exists then return false end
  local nameRead, name = gameCall("GetName", args)
  local aliveRead, alive = gameCall("IsAlive", args)
  local charmRead, charmed = gameCall("IsCharmed", args)
  if not nameRead or not stockName(name) or not aliveRead or type(alive) ~= "boolean"
    or not charmRead or type(charmed) ~= "boolean" then return nil, "cannot verify live enemy identity or allegiance" end
  return name == unit.Name and alive and not charmed
end

local function settleKill(request, outcome, reason)
  if request.pending == 0 then return end
  request.pending = request.pending - 1
  request[outcome] = request[outcome] + 1
  request.reason = request.reason or reason
end

local function killTargets(self, world)
  local members, heroes = groupIds("EnemyTeam"), groupIds("HeroTeam")
  if not members or not heroes then return nil, "cannot read EnemyTeam or HeroTeam" end
  local targets = {}
  for id in pairs(members) do
    local unit = not heroes[id] and activeEnemy(world.enemies, id)
    local eligible, reason = killTarget(self, world, id, unit, false)
    if eligible == nil then return nil, reason .. " id=" .. id end
    if eligible then targets[#targets + 1] = { id = id, unit = unit } end
  end
  -- Units the room needs gone that are not on EnemyTeam (Ephyra's SoulPylon: a
  -- BaseTrap with RoomRequiredObject, EnemyData_Traps.lua:1334-1341). The
  -- player destroys it; the stock Kill drops it from RoomRequiredObjects
  -- (CombatLogic.lua:3858), which the exits wait for (CheckRoomExitsReady).
  local required = type(rom.game.MapState) == "table" and rom.game.MapState.RoomRequiredObjects or {}
  for id, object in pairs(required) do
    local unit = not members[id] and not heroes[id] and activeEnemy(world.enemies, id)
    if unit and object == unit and unit.RoomRequiredObject then
      local eligible, reason = killTarget(self, world, id, unit, false)
      if eligible == nil then return nil, reason .. " id=" .. id end
      if eligible then targets[#targets + 1] = { id = id, unit = unit, required = true } end
    end
  end
  table.sort(targets, function(a, b) return a.id < b.id end)
  return targets
end

-- Room-required units still standing (counted for trio env clear's readback).
function Game:RequiredUnits()
  local g = rom.game
  local required = type(g.MapState) == "table" and g.MapState.RoomRequiredObjects or {}
  local enemies = type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}
  local n = 0
  for id, object in pairs(required) do
    if type(object) == "table" and enemies[id] == object and object.RoomRequiredObject and not object.IsDead then n = n + 1 end
  end
  return n
end

-- keep: "one" leaves the enemy with the most health standing (D047 P5
-- aggro pre-state: one enemy in a combat room; ties: the lowest id).
function Game:KillAll(keep)
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires local authority" end
  local prior = self:KillAllReceipt()
  if prior and prior.pending > 0 then return nil, "request=" .. prior.id .. " still scheduled" end
  local g = rom.game
  local schedule, kill = g.thread, g.Kill
  if type(schedule) ~= "function" or type(kill) ~= "function" then return nil, "stock Kill or scheduler unavailable" end
  local world = killWorld(self)
  if not world then return nil, "wait for a loaded room and live hero" end
  local targets, reason = killTargets(self, world)
  if not targets then return nil, reason end
  local kept
  if keep == "one" and #targets > 0 then
    local index = 1
    for i, target in ipairs(targets) do
      if (target.unit.MaxHealth or 0) > (targets[index].unit.MaxHealth or 0) then index = i end
    end
    kept = table.remove(targets, index)
  end
  local request = { id = prior and prior.id + 1 or 1, room = world.load.name,
    kept = kept and (kept.id .. ":" .. tostring(kept.unit.Name)) or nil,
    total = #targets, pending = #targets, completed = 0, skipped = 0, failed = 0, canceled = 0, world = world }
  self.killAllRequest = request

  -- Stock thread starts immediately and retains a coroutine when Kill yields.
  -- Schedule from the fixed snapshot because even its first resume can change ActiveEnemies.
  for _, target in ipairs(targets) do
    local ok = pcall(schedule, function()
      if request.pending == 0 then return end
      if not sameKillRoom(self, world) then
        settleKill(request, "canceled", "room changed or became unavailable")
        return
      end
      local team, currentHeroes = groupIds("EnemyTeam"), groupIds("HeroTeam")
      if not team or not currentHeroes then
        settleKill(request, "failed", "cannot re-read EnemyTeam or HeroTeam")
        return
      end
      if not (team[target.id] or target.required) or currentHeroes[target.id] or activeEnemy(world.enemies, target.id) ~= target.unit then
        settleKill(request, "skipped")
        return
      end
      local eligible, reason = killTarget(self, world, target.id, target.unit, false)
      if eligible == nil then
        settleKill(request, "failed", reason .. " id=" .. target.id)
        return
      end
      if not eligible then
        settleKill(request, "skipped")
        return
      end
      -- Preserve the stock victim's presentation identity and body-retention flag.
      local returned, err = pcall(kill, target.unit, { triggeredById = target.id, SkipDestroy = target.unit.SkipDestroy })
      -- A receipt can retire this scope while a suspended stock call drains.
      if request.pending == 0 then return end
      if returned then
        settleKill(request, "completed")
      else
        local detail = tostring(err):gsub("%c", " "):sub(1, 200)
        settleKill(request, "failed", "stock Kill failed id=" .. target.id .. " " .. detail)
      end
    end)
    if not ok then settleKill(request, "failed", "stock scheduler failed id=" .. target.id) end
  end
  return request.id
end

function Game:KillAllReceipt()
  local request = self.killAllRequest
  if not request then return end
  if request.pending > 0 and not sameKillRoom(self, request.world) then
    request.canceled = request.canceled + request.pending
    request.pending = 0
    request.reason = request.reason or "room changed before stock Kill returned"
  end
  if request.pending == 0 then request.world = nil end
  local state = "completed"
  if request.pending > 0 then
    state = "scheduled"
  elseif request.failed + request.canceled > 0 then
    state = "failed"
  elseif request.total == 0 then
    state = "empty"
  end
  return { id = request.id, room = request.room, total = request.total, pending = request.pending,
    completed = request.completed, skipped = request.skipped, failed = request.failed, canceled = request.canceled,
    reason = request.reason, state = state, kept = request.kept }
end


function Game:FinishEnter(result)
  self.enterRequest = nil
  self.enterResult = result
end

function Game:CheckEnter(now)
  local request = self.enterRequest
  if not request then
    return
  end
  if request.error then
    self:FinishEnter("failed " .. request.error .. "; restart the game if the room did not finish loading")
  elseif request.done and self:IsRoomReady(request.map) then
    self:FinishEnter("ready " .. request.map)
  elseif now >= request.deadline and not request.timedOut then
    -- The engine may still own a suspended LoadMap coroutine.
    request.timedOut = true
    self.enterResult = "failed " .. request.map .. " did not finish loading; restart with /AllowSaveLoad=false"
  end
end

function Game:IsRoomReady(mapName)
  local room = self:ActiveRoom(rom.game)
  if not room or room.Name ~= mapName or room.Leaving
    or (self.map and not self:LoadedRoom(room)) then return false end
  local hero = self:HeroId()
  return stockId(hero) and self:location(hero) ~= nil
end

function Game:Enter(mapName, now)
  if not TEST_MAPS[mapName] then
    self.enterResult = "failed unsupported map " .. tostring(mapName) .. "; use enter F_Test or enter F_Combat01"
    return true
  end
  if self.enterRequest then
    return true
  end
  local g = rom.game
  if type(g.LoadMap) ~= "function" or type(g.thread) ~= "function"
      or type(g.StartNewGame) ~= "function" or type(g.RoomData) ~= "table" then
    self.enterResult = "waiting for game scripts"
    return false
  end
  local room = g.RoomData[mapName]
  local saveOptionRead, allowSave = gameCall("GetConfigOptionValue", { Name = "AllowSaveLoad" })
  local mapPath = rom.paths.Content() .. "/Maps/" .. mapName .. ".map_text"
  local mapFile = io.open(mapPath, "rb")
  if mapFile then
    mapFile:close()
  end
  if not room or room.GameStart or not mapFile then
    self.enterResult = "failed " .. mapName .. " is unavailable for direct load; use packaged F_Combat01"
  elseif not saveOptionRead or allowSave ~= false then
    self.enterResult = "failed restart with /AllowSaveLoad=false"
  elseif self:IsRoomReady(mapName) then
    self.enterResult = "ready " .. mapName
  elseif g.GameState ~= nil or g.CurrentRun ~= nil then
    self.enterResult = "failed a run is already active; restart with /AllowSaveLoad=false"
  else
    local request = { map = mapName, deadline = now + ENTER_TIMEOUT }
    self.enterRequest = request
    self.enterResult = "loading " .. mapName
    local ok, err = pcall(g.thread, function()
      -- RoomLogic's direct-load path creates a fresh run during PreThingCreation.
      -- LoadMap yields twice, so use the game's coroutine scheduler.
      local loaded, loadError = pcall(g.LoadMap, { Name = mapName })
      if not loaded then
        request.error = tostring(loadError)
        gameCall("RemoveInputBlock", { Name = "LoadMap" })
      end
      request.done = loaded
    end)
    if not ok then
      request.error = tostring(err)
    end
    self:CheckEnter(now)
  end
  return true
end


-- Fields rooms (H): the room's rewards wait in cages (RoomData MaxCageRewards;
-- SpawnRewardCages RoomLogic.lua:5683-5705 spawns one FieldsRewardCage per
-- CurrentRoom.CageRewards entry, its Encounter that entry's). A cage's stock use
-- (ObstacleData FieldsRewardCage OnUsedFunctionName StartFieldsEncounter,
-- EncounterLogic.lua:2890-2945) starts its encounter; the reward becomes usable
-- when it completes, and the exits unlock once every cage reward was taken (the
-- passive main encounter has ExitsDontRequireCompleted). Progress per room:
-- total cages, encounters started, completed.
function Game:CageProgress()
  local g = rom.game
  local room = type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom
  local cages = type(room) == "table" and room.CageRewards
  if type(cages) ~= "table" or #cages == 0 then return nil end
  local started, done = 0, 0
  for _, reward in ipairs(cages) do
    local encounter = type(reward) == "table" and reward.Encounter
    if type(encounter) == "table" then
      if encounter.Completed then done = done + 1 end
      if encounter.Completed or encounter.InProgress then started = started + 1 end
    end
  end
  return { total = #cages, started = started, done = done }
end

-- env cage: the stock use of the next unopened cage (CLI pre-state, D035: "the
-- room cleared" in a Fields room = every cage's encounter cleared). Refused
-- while a cage encounter runs (StartFieldsEncounter refuses it the same way).
function Game:OpenCage()
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires local authority" end
  local g = rom.game
  local progress = self:CageProgress()
  if not progress then return nil, "no reward cages in this room" end
  if progress.started > progress.done then return nil, "a cage encounter is running" end
  local pick
  for id, obstacle in pairs(type(g.MapState) == "table" and g.MapState.ActiveObstacles or {}) do
    if type(obstacle) == "table" and obstacle.OnUsedFunctionName == "StartFieldsEncounter" and type(obstacle.Encounter) == "table"
        and not obstacle.Encounter.Completed and not obstacle.Encounter.InProgress and (not pick or id < pick.ObjectId) then
      pick = obstacle
    end
  end
  if not pick then return nil, "no unopened cage" end
  if type(g.StartFieldsEncounter) ~= "function" or type(g.thread) ~= "function" then return nil, "stock StartFieldsEncounter unavailable" end
  g.thread(g.StartFieldsEncounter, pick, pick.OnUsedFunctionArgs or {})
  return pick.ObjectId
end

-- Status lines for status.txt (hack/menu.lua writes every Game:TestStatusLines line).
function Game:TestStatusLines()
  local lines = {}
  local receipt = self:KillAllReceipt()
  if receipt then
    lines[#lines + 1] = string.format("%s env kill-all request=%d state=%s room=%s targets=%d completed=%d skipped=%d pending=%d failed=%d canceled=%d%s%s",
      receipt.state == "failed" and "ERR" or "OK", receipt.id, receipt.state, receipt.room,
      receipt.total, receipt.completed, receipt.skipped, receipt.pending, receipt.failed, receipt.canceled,
      receipt.kept and (" kept=" .. receipt.kept) or "", receipt.reason and (" reason=" .. receipt.reason) or "")
  end
  if self.enterResult then
    local readyMap = self.enterResult:match("^ready (%S+)$")
    if not readyMap or self:IsRoomReady(readyMap) then
      lines[#lines + 1] = "enter=" .. self.enterResult:gsub("%c+", " ")
    end
  end
  return lines
end

-- Console: env kill-all | env keep-one | env cage | env wheel | enter [map] (the same lines as before D029).
function Authority.env(console, words, handlers)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  if n == 2 and words[2] == "wheel" then
    -- O ship rooms (D061-1, lead request): the next stage waits for the ship's
    -- wheel (ShipsEncounterSetup, RoomLogic.lua:1375-1442). The retail wheel use
    -- as the representative seat, the same function a decided vote runs
    -- (Game:RunVoteUse); a CLI pre-state, so no vote.
    local game = handlers.game
    if not Session.isAuthority(console.session) or not game then return "ERR env wheel requires local authority" .. tail end
    local id = game:ShipWheel()
    if not id then return "ERR env wheel no useable ship wheel" .. tail end
    local task, why = game:RunVoteUse(game:RepresentativeSeat(), id)
    if not task then return "ERR env wheel " .. tostring(why) .. tail end
    return "OK env wheel used=" .. id .. " seat=" .. task.seat .. " task=" .. task.serial .. tail
  end
  if n == 2 and words[2] == "cage" then
    local game = handlers.game
    if not Session.isAuthority(console.session) or not game then return "ERR env cage requires local authority" .. tail end
    local id, reason = game:OpenCage()
    if not id then return "ERR env cage " .. reason .. tail end
    return "OK env cage opened=" .. id .. tail
  end
  if n ~= 2 or (words[2] ~= "kill-all" and words[2] ~= "keep-one") then
    return "ERR usage: env kill-all | env keep-one | env cage | env wheel" .. tail
  end
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR env " .. words[2] .. " requires local authority" .. tail end
  local request, reason = game:KillAll(words[2] == "keep-one" and "one" or nil)
  if not request then return "ERR env " .. words[2] .. " " .. reason .. tail end
  return "OK env " .. words[2] .. " accepted request=" .. request .. tail
end

function Authority.enter(console, words, handlers)
  local mapName = words[2] or "F_Test"
  if #words > 2 or not mapName:match("^[%w_]+$") then
    return "ERR bad map; use enter F_Test"
  end
  if handlers.game then handlers.game.enterMap = mapName end
  return "OK enter " .. mapName
end

local function seatHero(game, seat)
  return game:SeatHero(seat)
end

local function traitList(hero)
  local cfg = SeatConfig.read(hero, rom.game.WeaponSets and rom.game.WeaponSets.HeroPrimaryWeapons) or { tr = {} }
  local out = {}
  for _, t in ipairs(cfg.tr) do out[#out + 1] = ("%s:%s:%d"):format(t.n, t.r or "-", t.l or 1) end
  return cfg.w or "none", #out > 0 and table.concat(out, ",") or "none"
end

function Game:TestWeapon(seat, name)
  local g = rom.game
  -- Binding fact: only the retail player unit's seat can switch weapons (a
  -- native guest unit has the default staff only).
  if self:InputChannel(seat) ~= "stock" then return nil, "a guest unit has only the native default staff" end
  local primary = g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons or {}
  local known = false
  for _, weapon in ipairs(primary) do if weapon == name then known = true end end
  if not known or type(g.WeaponData[name]) ~= "table" then return nil, "not a stock primary weapon" end
  local hero = seatHero(self, seat)
  if type(hero) ~= "table" or type(g.CurrentRun) ~= "table" then return nil, "the seat has no hero" end
  SeatContext.scoped(self:SeatContext(), g.CurrentRun, hero, g.EquipPlayerWeapon, g.WeaponData[name],
    { SkipPresentation = true, LoadPackages = true })
  return traitList(hero)
end

function Game:TestTrait(seat, op, name, rarity)
  local g = rom.game
  local hero, run = seatHero(self, seat), g.CurrentRun
  if type(hero) ~= "table" or type(run) ~= "table" then return nil, "the seat has no hero" end
  if type(g.TraitData[name]) ~= "table" then return nil, "unknown trait" end
  local ok, err = pcall(SeatContext.scoped, self:SeatContext(), run, hero, function()
    if op == "add" then
      local data = g.GetProcessedTraitData({ Unit = hero, TraitName = name, Rarity = rarity })
      if type(data) ~= "table" then error("no processed data") end
      g.AddTraitToHero({ TraitData = data, SkipNewTraitHighlight = true })
    else
      g.RemoveTrait(hero, name)
    end
  end)
  if not ok then return nil, tostring(err):gsub("%s+", " "):sub(1, 160) end
  return traitList(hero)
end

-- A trailing req=<token> (the trio control channel) is echoed at the end of the reply.
local function request(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local out = {}
  for i = 1, req and #words - 1 or #words do out[i] = words[i] end
  return out, req and (" req=" .. req) or ""
end

-- story initiator <seat>|none (M0 G12 pre-state, docs/story.md §2): the seat a
-- remembrance entered by the CLI (reset new / a checkpoint) takes as the one
-- whose dialogue built the room (hack/flashback.lua). story status: the product's.
function Authority.story(console, words, handlers)
  if words[2] ~= "initiator" then
    if not Session.isAuthority(console.session) or not handlers.command then return "ERR story requires local authority" end
    return handlers.command(words)
  end
  local tail
  words, tail = request(words)
  local game = handlers.game
  if #words ~= 3 or not (words[3] == "none" or tonumber(words[3])) then return "ERR usage: story initiator <seat>|none" .. tail end
  if not Session.isAuthority(console.session) or not game then return "ERR story requires local authority" .. tail end
  local ok, why = game:FlashbackSetInitiator(tonumber(words[3]))
  if not ok then return "ERR story initiator " .. tostring(why):gsub("%s", "_") .. tail end
  return "OK story initiator=" .. words[3] .. tail
end

function Authority.weapon(console, words, handlers)
  local tail
  words, tail = request(words)
  local game, seat = handlers.game, tonumber(words[2])
  if #words ~= 3 or not seat or not SeatConfig.validName(words[3]) then return "ERR usage: weapon <seat> <WeaponName>" .. tail end
  if not Session.isAuthority(console.session) or not game then return "ERR weapon requires local authority" .. tail end
  local ok, weapon, traits = pcall(game.TestWeapon, game, seat, words[3])
  if not ok or not weapon then return "ERR weapon " .. (tostring(traits or weapon):gsub("%s", "_")) .. tail end
  return ("OK weapon seat=%d weapon=%s traits=%s%s"):format(seat, weapon, traits, tail)
end

function Authority.trait(console, words, handlers)
  local tail
  words, tail = request(words)
  local game, seat, op, name, rarity = handlers.game, tonumber(words[2]), words[3], words[4], words[5]
  if not seat or (op ~= "add" and op ~= "remove") or not SeatConfig.validName(name)
    or (rarity and (op ~= "add" or not SeatConfig.validName(rarity))) or #words > 5 then
    return "ERR usage: trait <seat> add <TraitName> [Rarity] | remove <TraitName>" .. tail
  end
  if not Session.isAuthority(console.session) or not game then return "ERR trait requires local authority" .. tail end
  local ok, weapon, traits = pcall(game.TestTrait, game, seat, op, name, rarity)
  if not ok or not weapon then return "ERR trait " .. (tostring(traits or weapon):gsub("%s", "_")) .. tail end
  return ("OK trait seat=%d %s %s weapon=%s traits=%s%s"):format(seat, op, name, weapon, traits, tail)
end

-- wallet set <seat> <Resource> <n> (pre-state, perseat): writes the amount
-- into that seat's own wallet, or into the world inventory for a story key
-- (hack/seat_personal.lua). Every other wallet form is the release readback.
function Authority.wallet(console, words, handlers)
  if words[2] ~= "set" then
    if not Session.isAuthority(console.session) or not handlers.command then return "ERR wallet requires local authority" end
    return handlers.command(words)
  end
  local tail
  words, tail = request(words)
  local game, seat, name, amount = handlers.game, tonumber(words[3]), words[4], tonumber(words[5])
  if #words ~= 5 or not seat or not SeatConfig.validName(name) or not amount or amount < 0 then
    return "ERR usage: wallet set <seat> <ResourceName> <n>" .. tail
  end
  if not Session.isAuthority(console.session) or not game then return "ERR wallet requires local authority" .. tail end
  local ok, where, why = pcall(game.TestWalletSet, game, seat, name, amount)
  if not ok or not where then return "ERR wallet set " .. (tostring(why or where):gsub("%s", "_")) .. tail end
  return ("OK wallet set seat=%d %s=%s in=%s%s"):format(seat, name, tostring(amount), where, tail)
end

-- perseat savewithseats on|off | save | load (phase 3 item 4: a live
-- save -> load of the host world while seats are online). save calls the
-- engine SaveCheckpoint through the save guard (Game:GuardSave: with
-- saveWithSeats the players are written by identity, GameState.H2TPersonal);
-- load is the engine LoadCheckpoint of the same profile (the debug key's call,
-- Debug.lua:17-23). Readback: saveGuard and seatPersonal (imported=) lines.
function Authority.perseat(console, words, handlers)
  local tail
  words, tail = request(words)
  local game, op = handlers.game, words[2]
  if not Session.isAuthority(console.session) or not game then return "ERR perseat requires local authority" .. tail end
  local g = rom.game
  if op == "savewithseats" and (words[3] == "on" or words[3] == "off") and #words == 3 then
    config.saveWithSeats = words[3] == "on"
    return "OK perseat savewithseats " .. words[3] .. tail
  elseif (op == "save" or op == "load") and #words == 2 and config.testAllowEngineSave ~= true then
    -- The engine save writes the process's save profile; a test instance may
    -- point at the player's real one. Only with an isolated save directory
    -- (the harness sets config.testAllowEngineSave) does this run.
    return "ERR perseat " .. op .. ": engine save/load refused (config.testAllowEngineSave is not set: no isolated save directory)" .. tail
  elseif op == "save" and #words == 2 then
    if type(g.SaveCheckpoint) ~= "function" then return "ERR perseat save: no SaveCheckpoint" .. tail end
    local ok, err = pcall(g.SaveCheckpoint, {})
    if not ok then return "ERR perseat save " .. tostring(err):gsub("%s", "_") .. tail end
    return "OK perseat save " .. game:SaveGuardLine():gsub("%s", " ") .. tail
  elseif op == "load" and #words == 2 then
    if type(g.LoadCheckpoint) ~= "function" then return "ERR perseat load: no LoadCheckpoint" .. tail end
    local ok, err = pcall(g.LoadCheckpoint, {})
    if not ok then return "ERR perseat load " .. tostring(err):gsub("%s", "_") .. tail end
    return "OK perseat load requested" .. tail
  end
  return "ERR usage: perseat savewithseats on|off | save | load" .. tail
end

function Game:TestWalletSet(seat, name, amount)
  local s = self:SeatContext()
  if not (s and s.personal and s.mode == "on") then return nil, "seat context is off (no per-seat wallets)" end
  if not self.session.slots[seat] then return nil, "seat " .. seat .. " is not in the roster" end
  return Personal.setResource(s.personal, rom.game, seat, name, amount)
end

-- Test-only (P4 item 4): retail ApplyBurn (PowersLogic.lua:2443) on enemies,
-- each in its seat's context, all in this one call. pairs = { {seat, stacks}, ... };
-- the n-th pair burns the n-th live required-kill enemy (by id). The burned
-- enemies are remembered for Game:TestBurnRead.
function Game:TestBurn(pairs_)
  local g = rom.game
  local run = g.CurrentRun
  local enemies = {}
  for id, enemy in pairs(g.RequiredKillEnemies or {}) do
    if type(enemy) == "table" and not enemy.IsDead and type(id) == "number" then enemies[#enemies + 1] = enemy end
  end
  table.sort(enemies, function(a, b) return a.ObjectId < b.ObjectId end)
  if #enemies < #pairs_ then return nil, ("%d enemies for %d burns"):format(#enemies, #pairs_) end
  local out = {}
  self.testBurned = {}
  for i, pair in ipairs(pairs_) do
    local hero, enemy = seatHero(self, pair[1]), enemies[i]
    if type(hero) ~= "table" then return nil, "seat " .. pair[1] .. " has no hero" end
    local ok, err = pcall(SeatContext.scoped, self:SeatContext(), run, hero, g.ApplyBurn, enemy,
      { EffectName = "BurnEffect", NumStacks = pair[2] })
    if not ok then return nil, tostring(err):gsub("%s+", " "):sub(1, 160) end
    self.testBurned[#self.testBurned + 1] = { seat = pair[1], enemy = enemy }
    out[#out + 1] = ("seat%d:enemy=%d"):format(pair[1], enemy.ObjectId)
  end
  return table.concat(out, " ")
end

-- Each burned enemy's BurnEffect stacks now: "seat1:enemy=<id>:stacks=<n> ...".
function Game:TestBurnRead()
  local out = {}
  for _, row in ipairs(self.testBurned or {}) do
    local effects = row.enemy.ActiveEffects
    out[#out + 1] = ("seat%d:enemy=%d:stacks=%s:dead=%s"):format(row.seat, row.enemy.ObjectId,
      tostring(type(effects) == "table" and effects.BurnEffect or 0), tostring(row.enemy.IsDead == true))
  end
  return #out > 0 and table.concat(out, " ") or "none"
end

-- Test-only pre-state (P4): a per-seat world field written in that seat's
-- context (CurrentRun.Hero = its hero, so the world holds its values).
-- value: true | false | nil | a number.
function Game:TestSeatField(seat, key, text)
  local g = rom.game
  local Fields = import("hack/seat_fields.lua")
  local i = Fields.index(key)
  if not i then return nil, "unknown per-seat field " .. key end
  local spec = Fields.LIST[i]
  if spec[1] == "local" then return nil, "file-level locals are not written here" end
  local value
  if text == "true" then value = true elseif text == "false" then value = false
  elseif text == "nil" then value = nil else value = tonumber(text) end
  if value == nil and text ~= "nil" then return nil, "value must be true, false, nil or a number" end
  local hero = seatHero(self, seat)
  if type(hero) ~= "table" then return nil, "seat " .. seat .. " has no hero" end
  local run = g.CurrentRun
  SeatContext.scoped(self:SeatContext(), run, hero, function()
    local box = Fields.containers(g)[spec[1]]
    if box then box[spec[2]] = value end
  end)
  return ("seat=%d %s.%s=%s"):format(seat, spec[1], spec[2], tostring(value))
end

-- Test-only (P4 item 2): retail ManaDelta (ManaLogic.lua:203) on each seat,
-- in its context, all in this one call: a spend kills that hero's
-- "ManaRegenInterval" thread and starts its ManaRegen. pairs = { {seat, delta}, ... }.
function Game:TestMana(pairs_)
  local g = rom.game
  local run = g.CurrentRun
  local out = {}
  for _, pair in ipairs(pairs_) do
    local hero = seatHero(self, pair[1])
    if type(hero) ~= "table" then return nil, "seat " .. pair[1] .. " has no hero" end
    local before = hero.Mana
    local ok, err = pcall(SeatContext.scoped, self:SeatContext(), run, hero, g.ManaDelta, pair[2])
    if not ok then return nil, tostring(err):gsub("%s+", " "):sub(1, 160) end
    out[#out + 1] = ("seat%d:mana=%s->%s/%s"):format(pair[1], tostring(before), tostring(hero.Mana), tostring(hero.MaxMana))
  end
  return table.concat(out, " ")
end

function Authority.mana(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR mana requires local authority" .. tail end
  local pairs_ = {}
  for i = 2, #words, 2 do
    local seat, delta = tonumber(words[i]), tonumber(words[i + 1] or "")
    if not seat or not delta then return "ERR usage: mana <seat> <delta> [<seat> <delta> ...]" .. tail end
    pairs_[#pairs_ + 1] = { seat, delta }
  end
  if #pairs_ == 0 then return "ERR usage: mana <seat> <delta> [<seat> <delta> ...]" .. tail end
  local result, why = game:TestMana(pairs_)
  if not result then return "ERR mana " .. tostring(why):gsub("%s", "_") .. tail end
  return "OK mana " .. result .. tail
end

-- Test-only (P4 rework): retail AddRerolls (ResourceLogic.lua:1073) on each
-- seat, in its context, all in this one call (a negative amount spends).
-- read: each seat's CurrentRun.NumRerolls and its own hero's retail start
-- value GetTotalHeroTraitValue("RerollCount") (RunLogic.lua:489).
function Game:TestRerolls(pairs_)
  local g = rom.game
  local run = g.CurrentRun
  local Fields = import("hack/seat_fields.lua")
  if pairs_ then
    for _, pair in ipairs(pairs_) do
      local hero = seatHero(self, pair[1])
      if type(hero) ~= "table" then return nil, "seat " .. pair[1] .. " has no hero" end
      local ok, err = pcall(SeatContext.scoped, self:SeatContext(), run, hero, g.AddRerolls, nil, { Amount = pair[2] })
      if not ok then return nil, tostring(err):gsub("%s+", " "):sub(1, 160) end
    end
  end
  local out = {}
  for _, seat in ipairs({ 1, 2 }) do
    local hero = seatHero(self, seat)
    if type(hero) == "table" then
      local value, total
      SeatContext.scoped(self:SeatContext(), run, hero, function()
        value, total = g.CurrentRun.NumRerolls, g.GetTotalHeroTraitValue("RerollCount")
      end)
      out[#out + 1] = ("seat%d:rerolls=%s:total=%s"):format(seat, Fields.show(value), Fields.show(total))
    end
  end
  return table.concat(out, " ")
end

function Authority.rerolls(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR rerolls requires local authority" .. tail end
  if words[2] == "read" and #words == 2 then
    local result, why = game:TestRerolls(nil)
    return result and ("OK rerolls " .. result .. tail) or ("ERR rerolls " .. tostring(why) .. tail)
  end
  local pairs_ = {}
  for i = 2, #words, 2 do
    local seat, amount = tonumber(words[i]), tonumber(words[i + 1] or "")
    if not seat or not amount then return "ERR usage: rerolls <seat> <amount> [<seat> <amount> ...] | rerolls read" .. tail end
    pairs_[#pairs_ + 1] = { seat, amount }
  end
  if #pairs_ == 0 then return "ERR usage: rerolls <seat> <amount> [<seat> <amount> ...] | rerolls read" .. tail end
  local result, why = game:TestRerolls(pairs_)
  if not result then return "ERR rerolls " .. tostring(why):gsub("%s", "_") .. tail end
  return "OK rerolls " .. result .. tail
end

function Authority.burn(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR burn requires local authority" .. tail end
  if words[2] == "read" and #words == 2 then return "OK burn " .. game:TestBurnRead() .. tail end
  local pairs_ = {}
  for i = 2, #words, 2 do
    local seat, stacks = tonumber(words[i]), tonumber(words[i + 1] or "")
    if not seat or not stacks then return "ERR usage: burn <seat> <stacks> [<seat> <stacks> ...] | burn read" .. tail end
    pairs_[#pairs_ + 1] = { seat, stacks }
  end
  if #pairs_ == 0 then return "ERR usage: burn <seat> <stacks> [<seat> <stacks> ...] | burn read" .. tail end
  local result, why = game:TestBurn(pairs_)
  if not result then return "ERR burn " .. tostring(why):gsub("%s", "_") .. tail end
  return "OK burn " .. result .. tail
end

function Authority.seatfield(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  local seat = tonumber(words[2] or "")
  if #words ~= 4 or not seat or not words[3]:match("^[%w_.]+$") then
    return "ERR usage: seatfield <seat> <key> <true|false|nil|number>" .. tail
  end
  if not Session.isAuthority(console.session) or not game then return "ERR seatfield requires local authority" .. tail end
  local result, why = game:TestSeatField(seat, words[3], words[4])
  if not result then return "ERR seatfield " .. tostring(why):gsub("%s", "_") .. tail end
  return "OK seatfield " .. result .. tail
end

-- Test pre-state: runclear open [underworld|surface|dream] opens the authority
-- run-clear state directly (same RunClear state machine as OpenRunClearScreen);
-- status and close delegate to Game:RunClearCommand.
function Authority.runclear(console, words, handlers)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR runclear requires local authority" end
  if words[2] == "open" then
    local trimmed, tail = request(words)
    local kind = trimmed[3]
    if #trimmed > 3 or (kind ~= nil and kind ~= "underworld" and kind ~= "surface" and kind ~= "dream") then
      return "ERR usage: runclear open [underworld|surface|dream]" .. tail
    end
    local cur, res = game:OpenRunClearState(kind)
    if not cur then return "ERR runclear open " .. tostring(res) .. tail end
    local out = { ("OK runclear open id=%d kind=%s result=%s"):format(cur.id, tostring(cur.kind), tostring(res or "open")) .. tail }
    for _, line in ipairs(game:RunClearLines()) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  return game:RunClearCommand(words)
end

-- Before each Game:Step: a queued enter starts, a running one is checked.
function Game:UpdateEnter(now)
  self:CheckEnter(now)
  if self.enterMap and self:Enter(self.enterMap, now) then self.enterMap = nil end
end

return Authority
