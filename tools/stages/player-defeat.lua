-- Installed only in disposable combat stage packages.
local Session = import("protocol/session.lua")
local Defeat = {}

local function scope(game, stock)
  if not config.stageKillPlayer or game.privateCrossroads or not game.session
    or not Session.isAuthority(game.session) or not config.stagePlayerSeats
    or stock.GetConfigOptionValue({ Name = "AllowSaveLoad" }) ~= false then return end
  local room = game:ActiveRoom(stock)
  local load = room and game:LoadedRoom(room)
  if load and stock.CurrentRun and stock.SessionState.MapLoads == load.generation then
    return load, stock.CurrentRun
  end
end

local function available(game, stock, load, run)
  return load and not stock.CurrentHubRoom and run.CurrentRoom == load.room
    and not load.room.Leaving and not load.mapState.HandlingDeath
    and not stock.PlayingTextLines and not (stock.GetTopScreen and stock.GetTopScreen()) and game:InputAllowed()
end

local function bound(game, run, seat)
  local slot = game.session.slots[seat]
  if not slot or not slot.connected or config.stagePlayerSeats[slot.name] ~= seat then return end
  local unit = seat == game.hostSeat and run.Hero or game:BoundGuestUnit(seat)
  if unit and game:BindHero(seat) == unit.ObjectId then return unit, slot end
end

local function alive(stock, unit)
  return unit and not unit.IsDead and type(unit.Health) == "number" and unit.Health > 0
    and unit.Health < math.huge and stock.IsAlive({ Id = unit.ObjectId }) == true
end

local function positive(value)
  return type(value) == "string" and value:match("^[1-9]%d*$") and tonumber(value)
end

local function otherAction(game)
  local clear = game:KillAllReceipt()
  return clear and clear.pending > 0 or game.campaignActions and game.campaignActions.pending
    or game.guardianActions and game.guardianActions.pending
end

local function observe(row, game, stock, load, run, night)
  if not row.args or not load or run ~= row.run or row.session ~= game.session then return end
  local same = load == row.load
  local unit = row.unit
  if row.result == "pending" and same and row.args.LastStandUsed and alive(stock, unit) then
    row.result, row.revival, row.hpAfter = "revived", "stock-last-stand", unit.Health
  elseif row.result == "pending" and row.args.Killed and (unit.IsDead or unit.Health == 0) then
    row.result, row.hpAfter = "down", unit.Health
  end
  if row.arrival or load.generation <= row.load.generation or night.generation ~= row.night
    or row.result ~= "down" then return end
  if night.phase == "retired" and stock.CurrentHubRoom == load.room and load.name == "Hub_Main" then
    row.arrival, row.arrivalGeneration = load.name, load.generation
  elseif night.phase == "active" and load.generation == row.load.generation + 1 then
    local current, slot = bound(game, run, row.seat)
    if slot == row.slot and current and current.Health == 1 and alive(stock, current) then
      row.result, row.revival, row.revivedActor = "revived", "room-handoff", current.ObjectId
      row.arrival, row.arrivalGeneration = load.name, load.generation
    end
  end
end

function Defeat.submit(game, words)
  local stock = rom.game
  local request, generation, seat, id = words[3], positive(words[4]), positive(words[5]), positive(words[6])
  if #words ~= 6 or not request or not request:match("^%x+$") or #request ~= 32
    or not generation or not seat or seat > 4 or not id then return nil, "invalid-player-defeat-arguments" end
  local load, run = scope(game, stock)
  if not available(game, stock, load, run) or type(stock.Damage) ~= "function" or type(stock.thread) ~= "function" then
    return nil, "player-defeat-combat-scope-unavailable"
  end
  local rows = game.stagePlayerDefeats or {}
  game.stagePlayerDefeats = rows
  for _, row in ipairs(rows) do
    if row.request == request then return nil, "duplicate-player-defeat-request" end
    if row.load == load and (row.worker == "scheduled" or row.worker == "running") then
      return nil, "player-defeat-pending"
    end
  end
  if otherAction(game) then return nil, "stock-action-pending" end
  local unit, slot = bound(game, run, seat)
  if generation ~= load.generation or not unit or unit.ObjectId ~= id or not alive(stock, unit) then
    return nil, "player-defeat-target-changed"
  end
  local row = { request = request, seat = seat, id = id, load = load, run = run, session = game.session,
    unit = unit, slot = slot, connection = slot.connectionGeneration, worker = "scheduled", result = "pending",
    night = game:NightStatus().generation, hpBefore = unit.Health }
  rows[#rows + 1] = row
  if #rows > 16 then table.remove(rows, 1) end
  local scheduled = pcall(stock.thread, function()
    local current, currentRun = scope(game, stock)
    local target, member
    if current == load and currentRun == run and game.session == row.session
      and available(game, stock, current, currentRun) then target, member = bound(game, run, seat) end
    if target ~= unit or not member or member ~= slot or member.connectionGeneration ~= row.connection
      or unit.ObjectId ~= id or not alive(stock, unit) or otherAction(game) then
      row.worker, row.result = "not-dispatched", "target-changed"
      return
    end
    row.args = { Victim = unit, triggeredById = id, DamageAmount = unit.Health + 1,
      PureDamage = true, IgnoreCap = true, IgnoreHealthBuffer = true }
    row.worker = "running"
    local ok = pcall(stock.Damage, unit, row.args)
    row.worker = ok and "returned" or "failed"
    observe(row, game, stock, current, currentRun, game:NightStatus())
    if row.result == "pending" then
      row.result, row.hpAfter = ok and "not-downed" or "damage-error", unit.Health
    end
  end)
  if not scheduled then row.worker, row.result = "not-dispatched", "scheduler-error" end
  return request
end

function Defeat.write(report, game)
  local stock = rom.game
  local load, run = scope(game, stock)
  local night = game:NightStatus()
  local living = {}
  for _, actor in ipairs(game:ReadHeroes()) do
    if actor.playerId and actor.connected and actor.alive and actor.hp and actor.hp > 0 then
      living[#living + 1] = actor.playerId
    end
  end
  report:write(("stagePlayerDefeatScope=1 ready=%s map=%s generation=%s night=%s livingSeats=%s\n"):format(
    tostring(available(game, stock, load, run) == true), load and load.name or "none",
    load and load.generation or "none", night.generation or "none", #living > 0 and table.concat(living, "/") or "none"))
  for _, row in ipairs(game.stagePlayerDefeats or {}) do
    observe(row, game, stock, load, run, night)
    report:write(("stagePlayerDefeat=%s seat=%d actor=%d map=%s generation=%d night=%s worker=%s result=%s hpBefore=%s hpAfter=%s revival=%s revivedActor=%s arrival=%s arrivalGeneration=%s\n"):format(
      row.request, row.seat, row.id, row.load.name, row.load.generation, row.night or "none", row.worker,
      row.result, row.hpBefore, row.hpAfter or "unknown", row.revival or "none", row.revivedActor or "none",
      row.arrival or "none", row.arrivalGeneration or "none"))
  end
end

return Defeat
