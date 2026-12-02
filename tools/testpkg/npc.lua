-- Test package (D029; installed as test/npc.lua, never part of the release
-- mod): NPC pre-state commands for dialogue tests (M0 G7, D035). They make a
-- pre-state; the action under test is the seat's use (talk use).
--   npc queue <NPC> <TextLines> [seat]
--       the stock check IsTextLineEligible (NarrativeLogic.lua:132), in that
--       seat's context when given (D064: eligibility is the talker's), on the
--       NPC's own InteractTextLineSets entry (partner data resolved with the
--       stock CheckPartnerConversationData, as GetRandomEligibleTextLines
--       does), then the stock SetNextInteractLines (RoomLogic.lua:3650) and
--       SetAvailableUseText (3640): the NPC's next conversation is this one,
--       so a higher-priority line is excluded. An ineligible line is refused
--       with the stock first failed requirement. With a seat (D075: an NPC's
--       next lines are per seat) the line is queued for that seat's use only
--       (Game:UseNpc puts it in place when that seat uses the NPC).
--   npc spawn <NPC> [seat] [variant]
--       the stock way a script brings an NPC into a room (ShrineLogic.lua:755
--       SpawnErisForCurse): its package (LoadPackages, Content/Packages/<Name>),
--       DeepCopyTable(EnemyData[NPC]), the stock OverwriteSelf with
--       NPCVariantData[variant] if given (the encounters' NPCVariantData, e.g.
--       NemesisRandomEvent, EncounterData_Story.lua:1972, which holds that
--       variant's InteractTextLineSets), SpawnUnit next to the seat's hero
--       (seat 1 by default), SetupUnit.
--   npc play <NPC> <TextLines>
--       a room event's dialogue (D075 shared route, lead ③): the stock
--       PlayTextLines(npc, lines) started in a stock task no seat's action
--       owns, as an encounter or room event starts one. Any *TextLineSets of
--       the NPC.
--   npc record <seat> text|choice <TextLines> [value]
--       pre-state of a seat's own dialogue record (D068-1: non main story
--       records are per seat): GameState.TextLinesRecord[<TextLines>] = true
--       (text) or GameState.TextLinesChoiceRecord[<TextLines>] = <value> (choice),
--       written into that seat's partition through perseat's one write entry
--       Game:SeatPersonalApply (a world path is refused there).
--       TODO(perseat, lead 2026-12-02): a transition; once trio state set takes
--       --seat for personal paths (through SeatPersonalApply), delete this and
--       use state set --seat in tools/trio/live-dialog.ps1.
--   npc bring <seat> <NPC>
--       the stock Teleport of the seat's hero next to the NPC (within the
--       stock use reach), so the seat's use reaches it.
--   mainline <TextLines> on|off|clear
--       test pre-state (D063): treat that dialogue's choices as a main story
--       choice (voted, D057) or not, over the static list
--       gameplay/mainline_choices.lua; clear drops every test mark.
--   npc list
--       the room's stock NPCs: name, id, next conversation, distance to each seat;
--       the room's consumable pickups (a dialogue branch's reward drop).
-- <NPC> is a stock unit name (NPC_Arachne_01) or an object id.

local Session = import("protocol/session.lua")
local Hooks = import("hack/hooks.lua")
local SeatContext = import("hack/seat_context.lua")

local Npc = {}
local Game = {}
Npc.methods = Game

local function valid(word)
  return type(word) == "string" and word:match("^[%w_]+$") ~= nil and #word <= 64
end

local function request(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local out = {}
  for i = 1, req and #words - 1 or #words do out[i] = words[i] end
  return out, req and (" req=" .. req) or ""
end

-- The room's stock NPC (ActiveEnemies, OnUsedFunctionName UseNPC) by name or id.
function Game:TestFindNpc(target)
  local g = rom.game
  local id = tonumber(target)
  for oid, unit in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(unit) == "table" and unit.ObjectId == oid and unit.OnUsedFunctionName == "UseNPC"
      and (oid == id or unit.Name == target) then
      return unit
    end
  end
end

function Game:TestNpcQueue(target, linesName, seat)
  local g = rom.game
  local npc = self:TestFindNpc(target)
  if not npc then return nil, "no npc " .. tostring(target) .. " in this room" end
  local sets = npc.InteractTextLineSets
  local lines = type(sets) == "table" and sets[linesName]
  if type(lines) ~= "table" then return nil, "npc " .. npc.Name .. " has no InteractTextLineSets." .. linesName end
  local check = type(g.CheckPartnerConversationData) == "function" and g.CheckPartnerConversationData(lines) or lines
  local args = {}
  local eligible
  local hero = seat and self:SeatHero(seat)
  local ctx = self:SeatContext()
  if seat and type(hero) ~= "table" then return nil, "seat " .. seat .. " has no hero here" end
  if hero and SeatContext.active(ctx) and g.CurrentRun.Hero ~= hero then
    eligible = SeatContext.scoped(ctx, g.CurrentRun, hero, g.IsTextLineEligible, g.CurrentRun, npc, check, nil, nil, args)
  else
    eligible = g.IsTextLineEligible(g.CurrentRun, npc, check, nil, nil, args)
  end
  if not eligible then
    return nil, "not eligible (stock IsTextLineEligible): " .. tostring(args.FirstFailedRequirement or "GameStateRequirements")
  end
  if seat then
    -- D075: the NPC's next lines are per seat; Game:UseNpc gives these to that seat's use.
    npc.H2TQueued = npc.H2TQueued or {}
    npc.H2TQueued[seat] = lines
    return npc
  end
  npc.NextInteractLines = nil
  g.SetNextInteractLines(npc, lines)
  if type(g.SetAvailableUseText) == "function" then pcall(g.SetAvailableUseText, npc) end
  return npc
end

local function seatHeroId(self, seat)
  local hero = self:SeatHero(seat)
  return type(hero) == "table" and hero.ObjectId or nil
end

-- Readback of a dialogue branch's reward (stock InteractLogic.lua NPCRewardDrop):
-- each call and the consumable its PreProcess selected (args.Consumables.SelectedIndex).
-- Test hook through the registry (owner testNpc), set again by every npc spawn.
function Game:TestDropHook()
  local g = rom.game
  if type(g.NPCRewardDrop) ~= "function" then return end
  Hooks.set(self:Hooks(), g, "NPCRewardDrop", "testNpc", function(nextFn, source, args, ...)
    local list = type(args) == "table" and args.Consumables
    local index = type(list) == "table" and list.SelectedIndex
    local pick = index and type(list[index]) == "table" and list[index].Name or "none"
    self.testDrops = (self.testDrops or 0) + 1
    self.testDropLast = ("%s:%s"):format(tostring(index or "none"), tostring(pick))
    return nextFn(source, args, ...)
  end)
  -- A dropped consumable can be used at once (a heal drop flies to the hero and
  -- auto-activates, InteractLogic.lua OnUsed DidAutoActivate): count the uses of
  -- NPC drops with their item and the user's seat.
  if type(g.UseConsumableItem) == "function" then
    Hooks.set(self:Hooks(), g, "UseConsumableItem", "testNpc", function(nextFn, item, args, user, ...)
      if type(item) == "table" and item.NPCDrop == true then
        self.testDropUses = (self.testDropUses or 0) + 1
        self.testDropUseLast = ("%s:seat%s"):format(tostring(item.Name), tostring(self:SeatOfHero(user) or "?"))
      end
      return nextFn(item, args, user, ...)
    end)
  end
end

function Game:TestNpcSpawn(name, seat, variant)
  local g = rom.game
  pcall(self.TestDropHook, self)
  local data = type(g.EnemyData) == "table" and g.EnemyData[name]
  if type(data) ~= "table" or data.OnUsedFunctionName ~= "UseNPC" then return nil, "no stock NPC " .. name end
  local variantData = variant and type(g.NPCVariantData) == "table" and g.NPCVariantData[variant]
  if variant and type(variantData) ~= "table" then return nil, "no stock NPCVariantData." .. variant end
  local heroId = seatHeroId(self, seat)
  if not heroId then return nil, "seat " .. seat .. " has no hero here" end
  local character = name:match("^NPC_(%a+)_")
  if type(g.LoadPackages) == "function" then
    pcall(g.LoadPackages, { Name = name, IgnoreAssert = true })
    if character then pcall(g.LoadPackages, { Name = character, IgnoreAssert = true }) end
    if type(data.LoadPackages) == "table" then pcall(g.LoadPackages, { Names = data.LoadPackages }) end
  end
  local unit = g.DeepCopyTable(data)
  if variantData then g.OverwriteSelf(unit, variantData) end
  -- The guest that plays a private dialogue with it builds the same speaker (talkLocal var).
  unit.H2TVariant = variant
  unit.ObjectId = g.SpawnUnit({ Name = data.Name, Group = "Standing", DestinationId = heroId, OffsetX = 160, OffsetY = 0 })
  if type(unit.ObjectId) ~= "number" or unit.ObjectId <= 0 then return nil, "SpawnUnit failed" end
  g.SetupUnit(unit, g.CurrentRun)
  if type(g.SetGoalAngle) == "function" then
    pcall(g.SetGoalAngle, { Id = unit.ObjectId, Angle = 180, CompleteAngle = true })
  end
  return unit
end

function Game:TestNpcPlay(target, linesName)
  local g = rom.game
  local npc = self:TestFindNpc(target)
  if not npc then return nil, "no npc " .. tostring(target) .. " in this room" end
  local lines
  for key, sets in pairs(npc) do
    if type(key) == "string" and key:match("TextLineSets$") and type(sets) == "table" and type(sets[linesName]) == "table" then
      lines = sets[linesName]
    end
  end
  if not lines then return nil, "npc " .. npc.Name .. " has no text lines " .. linesName end
  if type(g.thread) ~= "function" or type(g.PlayTextLines) ~= "function" then return nil, "stock narrative unavailable" end
  g.thread(g.PlayTextLines, npc, lines)
  return npc
end

function Game:TestNpcRecord(seat, kind, linesName, value)
  if type(self.SeatPersonalApply) ~= "function" then return nil, "no per-seat partitions (perseat)" end
  local key = kind == "text" and "TextLinesRecord" or "TextLinesChoiceRecord"
  local result, why = self:SeatPersonalApply(seat, { { op = "set", path = { "GameState", key, linesName },
    value = kind == "text" and true or value } })
  if not result then return nil, why end
  if type(result.refused) == "table" and result.refused[1] then return nil, tostring(result.refused[1]) end
  return result
end

function Game:TestNpcBring(seat, target)
  local g = rom.game
  local npc = self:TestFindNpc(target)
  if not npc then return nil, "no npc " .. tostring(target) .. " in this room" end
  local heroId = seatHeroId(self, seat)
  if not heroId then return nil, "seat " .. seat .. " has no hero here" end
  g.Teleport({ Id = heroId, DestinationId = npc.ObjectId, OffsetX = -120, OffsetY = 0 })
  local hx, hy = self:location(heroId)
  local nx, ny = self:location(npc.ObjectId)
  local distance = hx and nx and math.sqrt((hx - nx) ^ 2 + (hy - ny) ^ 2) or nil
  return npc, distance
end

function Game:TestNpcList()
  local g = rom.game
  local out = {}
  for id, unit in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(unit) == "table" and unit.ObjectId == id and unit.OnUsedFunctionName == "UseNPC" then
      local parts = {}
      local nx, ny = self:location(id)
      for seat in pairs(self.session and self.session.slots or {}) do
        local heroId = seatHeroId(self, seat)
        local hx, hy
        if heroId then hx, hy = self:location(heroId) end
        parts[#parts + 1] = seat .. ":" .. ((hx and nx) and ("%.0f"):format(math.sqrt((hx - nx) ^ 2 + (hy - ny) ^ 2)) or "none")
      end
      table.sort(parts)
      out[#out + 1] = ("npc name=%s id=%d next=%s distance=%s"):format(unit.Name, id,
        tostring(unit.NextInteractLines and unit.NextInteractLines.Name or "none"), table.concat(parts, ","))
    end
  end
  table.sort(out)
  -- The room's consumable pickups (stock CreateConsumableItem, InteractLogic.lua:819): a dialogue
  -- branch's reward drop (NPCRewardDrop) shows up here.
  local pickups = {}
  for id, obstacle in pairs(type(g.MapState) == "table" and type(g.MapState.ActiveObstacles) == "table"
      and g.MapState.ActiveObstacles or {}) do
    -- Any consumable of the room (stock CreateConsumableItem); a dialogue branch's drop has NPCDrop = true
    -- (InteractLogic.lua NPCRewardDrop).
    if type(obstacle) == "table" and (obstacle.OnUsedFunctionName == "UseConsumableItem" or obstacle.NPCDrop == true) then
      pickups[#pickups + 1] = tostring(obstacle.Name) .. ":" .. tostring(id) .. (obstacle.NPCDrop == true and ":npcdrop" or "")
    end
  end
  table.sort(pickups)
  return out, pickups
end

function Npc.npc(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  local usage = "ERR usage: npc queue <NPC> <TextLines> [seat] | npc spawn <NPC> [seat] [variant] | npc play <NPC> <TextLines> | npc record <seat> text|choice <TextLines> [value] | npc bring <seat> <NPC> | npc list" .. tail
  if not Session.isAuthority(console.session) or not game then return "ERR npc requires local authority" .. tail end
  local verb = words[2]
  if verb == "list" and #words == 2 then
    local ok, rows, pickups = pcall(game.TestNpcList, game)
    if not ok then return "ERR npc list " .. tostring(rows):gsub("%s", "_") .. tail end
    local out = { ("OK npc list n=%d pickups=%d drops=%d dropLast=%s dropUses=%d dropUseLast=%s%s"):format(#rows, #pickups,
      game.testDrops or 0, tostring(game.testDropLast or "none"), game.testDropUses or 0, tostring(game.testDropUseLast or "none"), tail),
      "  pickups " .. (#pickups > 0 and table.concat(pickups, ",") or "none") }
    for _, row in ipairs(rows) do out[#out + 1] = "  " .. row end
    return table.concat(out, "\n")
  end
  if verb == "queue" and (#words == 4 or #words == 5) and valid(words[3]) and valid(words[4])
    and (#words == 4 or tonumber(words[5])) then
    local ok, npc, why = pcall(game.TestNpcQueue, game, words[3], words[4], tonumber(words[5] or ""))
    if not ok or not npc then return "ERR npc queue " .. (tostring(why or npc):gsub("%s", "_")) .. tail end
    local queued = {}
    for s, l in pairs(type(npc.H2TQueued) == "table" and npc.H2TQueued or {}) do queued[#queued + 1] = s .. ":" .. tostring(l.Name) end
    table.sort(queued)
    return ("OK npc queue npc=%s id=%d lines=%s next=%s queued=%s%s"):format(npc.Name, npc.ObjectId, words[4],
      tostring(npc.NextInteractLines and npc.NextInteractLines.Name), #queued > 0 and table.concat(queued, ",") or "none", tail)
  end
  if verb == "spawn" and (#words >= 3 and #words <= 5) and valid(words[3]) and (#words < 5 or valid(words[5])) then
    local seat = tonumber(words[4] or "1")
    if not seat then return usage end
    local ok, unit, why = pcall(game.TestNpcSpawn, game, words[3], seat, words[5])
    if not ok or not unit then return "ERR npc spawn " .. (tostring(why or unit):gsub("%s", "_")) .. tail end
    return ("OK npc spawn npc=%s id=%d seat=%d variant=%s%s"):format(unit.Name, unit.ObjectId, seat, tostring(words[5] or "none"), tail)
  end
  if verb == "play" and #words == 4 and valid(words[3]) and valid(words[4]) then
    local ok, npc, why = pcall(game.TestNpcPlay, game, words[3], words[4])
    if not ok or not npc then return "ERR npc play " .. (tostring(why or npc):gsub("%s", "_")) .. tail end
    return ("OK npc play npc=%s id=%d lines=%s%s"):format(npc.Name, npc.ObjectId, words[4], tail)
  end
  if verb == "record" and (#words == 5 or #words == 6) and tonumber(words[3]) and (words[4] == "text" or words[4] == "choice")
    and valid(words[5]) and (words[4] == "text" or valid(words[6] or "")) then
    local ok, result, why = pcall(game.TestNpcRecord, game, tonumber(words[3]), words[4], words[5], words[6])
    if not ok or not result then return "ERR npc record " .. (tostring(why or result):gsub("%s", "_")) .. tail end
    return ("OK npc record seat=%s %s=%s value=%s version=%s%s"):format(words[3], words[4], words[5], tostring(words[6] or "true"),
      tostring(result.version), tail)
  end
  if verb == "bring" and #words == 4 and tonumber(words[3]) and valid(words[4]) then
    local seat = tonumber(words[3])
    local ok, npc, distance = pcall(game.TestNpcBring, game, seat, words[4])
    if not ok or not npc then return "ERR npc bring " .. (tostring(distance or npc):gsub("%s", "_")) .. tail end
    return ("OK npc bring seat=%d npc=%s id=%d distance=%s%s"):format(seat, npc.Name, npc.ObjectId,
      distance and ("%.0f"):format(distance) or "none", tail)
  end
  return usage
end

function Npc.mainline(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR mainline requires local authority" .. tail end
  if #words == 2 and words[2] == "clear" then
    game.talkMainlineTest = nil
    return "OK mainline clear" .. tail
  end
  if #words ~= 3 or not valid(words[2]) or (words[3] ~= "on" and words[3] ~= "off") then
    return "ERR usage: mainline <TextLines> on|off | mainline clear" .. tail
  end
  game.talkMainlineTest = game.talkMainlineTest or {}
  game.talkMainlineTest[words[2]] = words[3] == "on"
  return ("OK mainline %s=%s%s"):format(words[2], words[3], tail)
end

return Npc
