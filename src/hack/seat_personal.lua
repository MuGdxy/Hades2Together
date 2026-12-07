-- Per-seat personal state in GameState and CurrentRun (perseat; D057-2,
-- D058-1/3/4/5/7, D064, D068-1; docs/perseat.md). Authority only; driven by
-- hack/seat_context.lua like the per-seat hero fields (P4, hack/seat_fields.lua).
--
-- The partition (multiplayer/seat_state.lua) names the personal top-level keys
-- of GameState (wallet, loadout, gifts, private dialogue records ...) and the
-- night's copies in CurrentRun. Whenever the seat context sets
-- CurrentRun.Hero to a seat's hero, those keys of GameState and CurrentRun
-- are pointed at that seat's tables (and its scalars put in): retail code in
-- that seat's context reads and writes that seat's wallet and loadout, and
-- no retail function changes. Personal state is kept per player identity
-- (D058-4, D060-4: the display name until net gives a Steam id) and lasts
-- across nights.
--
-- Split tables: a personal table some of whose entries are world (the story
-- keys of the world inventory inside Resources, the tools inside
-- WeaponsUnlocked, main story lines inside TextLinesRecord). The world
-- entries live in exactly one place: the tables in GameState/CurrentRun now
-- (those of the seat that holds the world, or the template). A switch moves
-- them (SeatState.worldKeys: a short known list) from the leaving tables
-- into the arriving seat's, so every table retail sees is a plain
-- retail-shaped table: reads, writes, pairs, next, IsEmpty, DeepCopyTable and
-- the save all see the seat's entries plus the world's (phase 2 item 5: the
-- phase-1 forwarding metatable was invisible to raw next). A seat's stored
-- tables hold only its own entries.
--
-- The template: the personal values the save had when the context attached
-- (the host world's own, D058-4). The first player starts from it; a player
-- who joins later copies the personal state of one online player chosen at
-- random (D058-7; deterministic per identity). detach puts the template
-- back with the world entries moved into it (seatctx off, the save).
local SeatState = import("multiplayer/seat_state.lua")
local Personal = {}
-- Resident state schema (src/reload.lua, docs/modules.md): the seat context's
-- `personal` record (players, world tables, template).
Personal.STATE_SCHEMA = 1

local function deepcopy(v) return SeatState.deepcopy(v) end

function Personal.new()
  return {
    attached = false, gs = nil, owner = nil,
    template = {},            -- key -> the save's own value (GameState)
    templateRun = nil,        -- { run = <CurrentRun>, key = value }: the template's night records
    templateStoredGameState = nil, -- the save's own top-level StoredGameState (BountyLogic.lua)
    preJoinStoredGameState = nil,  -- unconsumed retail StoredGameState present before first primary seat bind
    preJoinStoredClaimed = false,
    preJoinStoredPlaceholder = nil,
    preJoinStoredOwnerId = nil,
    storedLiveRef = nil,      -- exact reference placed into g.StoredGameState for current P.owner
    worldRun = nil,           -- the CurrentRun the live run tables belong to
    players = {},             -- identity -> { GameState = {}, CurrentRun = {}, StoredGameState = ..., run = <CurrentRun>, from = ... }
    seatId = {},              -- seat -> identity
    online = {},              -- seat -> true (the last refresh)
    n = { swaps = 0, created = 0, copied = 0, attach = 0, moved = 0, runReset = 0 },
  }
end

local GAME_KEYS = SeatState.personalKeys("GameState")
local RUN_KEYS = SeatState.personalKeys("CurrentRun")
Personal.GAME_KEYS, Personal.RUN_KEYS = GAME_KEYS, RUN_KEYS

local function rowOf(root, key) return (root == "GameState" and SeatState.GAME or SeatState.RUN)[key] end
local function splitOf(root, key) local row = rowOf(root, key); return row and row.split end

-- Moves the world entries of split key `key` from table `from` into table
-- `to` (either may be missing; the same table: nothing to do).
local function move(P, root, key, from, to)
  if type(from) ~= "table" or from == to then return end
  local split = splitOf(root, key)
  if not split then return end
  for _, k in ipairs(SeatState.worldKeys(split)) do
    local v = from[k]
    if v ~= nil then
      if type(to) == "table" then to[k] = v end
      from[k] = nil
      P.n.moved = P.n.moved + 1
    end
  end
end

-- A deep copy of `t` without the world entries of split key `key`.
local function own(root, key, t)
  if type(t) ~= "table" then return deepcopy(t) end
  local split = splitOf(root, key)
  local out = deepcopy(t)
  if split then for _, k in ipairs(SeatState.worldKeys(split)) do out[k] = nil end end
  return out
end

-- A seat nobody has named yet (the stock seat before its player joins, a
-- reconnect before the hello) plays as a placeholder player "seat<n>": it runs
-- like any player, but nobody owns it, so it is never saved, digested or
-- copied from (Personal.isPlaceholder).
local function identity(P, seat)
  local id = P.seatId[seat]
  if id then return id end
  id = "seat" .. tostring(seat)
  P.placeholders = P.placeholders or {}
  P.placeholders[id] = true
  return id
end
local function liveRootOf(g, root) return root == "GameState" and g.GameState or g.CurrentRun end
Personal.identity = identity

local function seatOfIdentity(P, id)
  for seat, other in pairs(P.seatId) do if other == id then return seat end end
end

-- True for a placeholder player no named seat holds (see identity).
function Personal.isPlaceholder(P, id)
  return (P.placeholders or {})[id] == true and seatOfIdentity(P, id) == nil
end

-- D137 W6-B (Astra #6): Pre-join retail StoredGameState belongs strictly to the
-- original host / primary seat (seat 1, or lowest bound seat if seat 1 is absent)
-- and MUST NEVER leak to template or secondary seats.
local function isPrimaryPreJoinSeat(P, seat)
  if seat == 1 then return true end
  if type(seat) ~= "number" then return false end
  if (P.seatId and P.seatId[1] ~= nil) or (P.online and P.online[1]) then return false end
  local minSeat = seat
  for s in pairs(P.seatId or {}) do
    if type(s) == "number" and s < minSeat then minSeat = s end
  end
  for s in pairs(P.online or {}) do
    if type(s) == "number" and s < minSeat then minSeat = s end
  end
  return seat == minSeat
end
Personal.isPrimaryPreJoinSeat = isPrimaryPreJoinSeat

-- A player's GameState values now: the live tables while its seat holds the
-- world, else its stored tables.
local function personalValues(P, g, id)
  local seat = seatOfIdentity(P, id)
  if seat ~= nil and P.owner == seat then
    local out = {}
    for _, key in ipairs(GAME_KEYS) do out[key] = g.GameState[key] end
    return out
  end
  return P.players[id] and P.players[id].GameState
end

-- D058-7: the online player a new identity copies, chosen at random but the
-- same way for the same identity (a hash of it), so a rejoin is stable and
-- tests are reproducible; D088-4: or the one the CLI picked (P.cloneFrom).
-- nil: no online player has state yet.
local function copySource(P, id)
  -- D088-4: a source picked by CLI (`clone <name> <seat|identity>`, Game:CloneCommand)
  -- when that player is online with state; else the random choice below.
  local chosen = P.cloneFrom and P.cloneFrom[id]
  if chosen and chosen ~= id and P.players[chosen] and not Personal.isPlaceholder(P, chosen) then
    for seat in pairs(P.online or {}) do
      if identity(P, seat) == chosen then return chosen end
    end
  end
  local candidates = {}
  for seat in pairs(P.online or {}) do
    local other = identity(P, seat)
    if other ~= id and P.players[other] and not Personal.isPlaceholder(P, other) then candidates[#candidates + 1] = other end
  end
  if #candidates == 0 then return nil end
  table.sort(candidates)
  local h = 0
  for i = 1, #id do h = (h * 31 + id:byte(i)) % 2147483647 end
  return candidates[h % #candidates + 1]
end

local function playerOf(P, id, g)
  local player = P.players[id]
  if player then return player end
  player = { GameState = {}, CurrentRun = {}, run = nil }
  local source = copySource(P, id)
  local values = source and g and personalValues(P, g, source) or nil
  if values then
    player.from = source
    P.n.copied = P.n.copied + 1
  else
    values = P.template
    player.from = "template"
  end
  for _, key in ipairs(GAME_KEYS) do player.GameState[key] = own("GameState", key, values[key]) end
  P.players[id] = player
  P.n.created = P.n.created + 1
  return player
end
Personal.playerOf = playerOf

-- Stores the live personal values for the player of the seat holding the
-- world (their world entries are moved on by the caller).
local function stash(P, g)
  local gs, run = g.GameState, g.CurrentRun
  local out = playerOf(P, identity(P, P.owner), g)
  for _, key in ipairs(GAME_KEYS) do out.GameState[key] = gs[key] end
  if type(run) == "table" then
    out.run = run
    for _, key in ipairs(RUN_KEYS) do out.CurrentRun[key] = run[key] end
  end
  -- D137 W5-C (Astra #9): capture per-seat top-level StoredGameState (BountyLogic.lua:513,753).
  -- If external code updated out.StoredGameState directly behind g.StoredGameState, preserve it.
  local liveStored = rawget(g, "StoredGameState")
  if out.StoredGameState == P.storedLiveRef then
    out.StoredGameState = liveStored
    P.storedLiveRef = liveStored
  elseif liveStored ~= nil and P.templateStoredGameState == nil then
    P.templateStoredGameState = liveStored
  end
end

-- seat -> player identity (the roster's name) and the online seats; called
-- every refresh. When the seat holding the world now belongs to another
-- player, the world's values are first stored for the player who had it
-- (the world entries stay in those live tables until the next switch moves
-- them on).
function Personal.bind(P, g, ids, online)
  if online then P.online = online end
  for seat, id in pairs(ids or {}) do
    local prevId = P.seatId[seat]
    if prevId ~= id then
      local prevPlaceholder = prevId or ("seat" .. tostring(seat))
      if P.attached and P.owner == seat and g and g.GameState == P.gs then
        stash(P, g)
        P.owner = nil
        P.storedLiveRef = nil
      end
      -- If seat 1 held an unconsumed pre-join retail StoredGameState under a temporary
      -- placeholder before its real identity joined, transfer it cleanly to that identity.
      if P.preJoinStoredPlaceholder ~= nil and P.preJoinStoredPlaceholder == prevPlaceholder
        and type(P.players[prevPlaceholder]) == "table" and not Personal.isPlaceholder(P, id) then
        local carried = P.players[prevPlaceholder].StoredGameState
        P.players[prevPlaceholder].StoredGameState = nil
        P.preJoinStoredPlaceholder = nil
        if carried ~= nil then
          if type(P.players[id]) == "table" then
            if P.players[id].StoredGameState == nil then
              P.players[id].StoredGameState = carried
            end
            P.preJoinStoredOwnerId = id
          else
            P.preJoinStoredGameState = carried
            P.preJoinStoredClaimed = false
          end
        end
      end
      P.seatId[seat] = id
    end
  end
end

-- First use (or a new GameState: a load or a new game): the save's personal
-- values become the template; the world entries stay where they are (in the
-- template tables, the live ones now). P.import (the save, below) restores
-- the players a loaded save carries.
function Personal.attach(P, g)
  local gs = g.GameState
  if type(gs) ~= "table" then return false end
  if P.attached and P.gs == gs then return true end
  local isNewWorld = (P.gs ~= gs)
  if isNewWorld then
    -- Another world (a load, a new game): nobody's state carries over.
    P.players, P.worldRun, P.templateRun = {}, nil, nil
    P.templateStoredGameState = nil
    P.preJoinStoredGameState = nil
    P.preJoinStoredClaimed = false
    P.preJoinStoredPlaceholder = nil
    P.preJoinStoredOwnerId = nil
  end
  P.gs, P.attached, P.owner = gs, true, nil
  P.template = {}
  for _, key in ipairs(GAME_KEYS) do P.template[key] = gs[key] end
  if isNewWorld then
    -- D137 W6-B (Astra #6): Capture an already-created retail StoredGameState as pending
    -- pre-join ownership for the primary seat rather than copying it into template.
    local existingStored = rawget(g, "StoredGameState")
    if type(existingStored) == "table" then
      P.preJoinStoredGameState = existingStored
    end
  end
  P.storedLiveRef = nil
  P.n.attach = P.n.attach + 1
  if Personal.importSave then Personal.importSave(P, g) end
  return true
end

-- A new night (retail StartNewRun): its tables are the live ones, holding
-- the night's world entries; they belong to whoever holds the world.
local function runCheck(P, g)
  local run = g.CurrentRun
  if type(run) ~= "table" or run == P.worldRun then return end
  P.worldRun = run
  P.n.runReset = P.n.runReset + 1
  if P.owner == nil then
    P.templateRun = { run = run }
    for _, key in ipairs(RUN_KEYS) do P.templateRun[key] = run[key] end
  else
    playerOf(P, identity(P, P.owner), g).run = run
  end
end
Personal.runCheck = runCheck

-- A player's tables of this night (new empty ones the first time).
local function runTables(P, g, player)
  local run = g.CurrentRun
  if player.run ~= run then
    player.run = run
    for _, key in ipairs(RUN_KEYS) do player.CurrentRun[key] = (not rowOf("CurrentRun", key).scalar) and {} or nil end
  end
  return player.CurrentRun
end

-- Puts seat `seat`'s personal values into GameState and CurrentRun.
function Personal.switch(P, g, seat)
  if seat == nil or not Personal.attach(P, g) then return end
  -- Parked (below): the process holds no seat until unpark.
  if P.parked then P.n.parkedSwitch = (P.n.parkedSwitch or 0) + 1; return end
  -- A seat task holds its seat while park is lifted (Personal.hold).
  if P.pin ~= nil and seat ~= P.pin then P.n.pinnedSwitch = (P.n.pinnedSwitch or 0) + 1; return end
  runCheck(P, g)
  if P.owner == seat then return end
  local gs, run = g.GameState, g.CurrentRun
  if P.owner ~= nil then
    stash(P, g)
  else
    local liveStored = rawget(g, "StoredGameState")
    if type(liveStored) == "table" and P.preJoinStoredGameState == nil
      and not P.preJoinStoredClaimed and P.templateStoredGameState == nil then
      P.preJoinStoredGameState = liveStored
    end
  end
  local id = identity(P, seat)
  local into = playerOf(P, id, g)
  if P.preJoinStoredGameState ~= nil and not P.preJoinStoredClaimed and isPrimaryPreJoinSeat(P, seat) then
    if into.StoredGameState == nil then
      into.StoredGameState = P.preJoinStoredGameState
    end
    P.preJoinStoredGameState = nil
    P.preJoinStoredClaimed = true
    if Personal.isPlaceholder(P, id) then
      P.preJoinStoredPlaceholder = id
    else
      P.preJoinStoredOwnerId = id
    end
  end
  for _, key in ipairs(GAME_KEYS) do
    move(P, "GameState", key, gs[key], into.GameState[key])
    gs[key] = into.GameState[key]
  end
  if type(run) == "table" then
    local tables = runTables(P, g, into)
    for _, key in ipairs(RUN_KEYS) do
      move(P, "CurrentRun", key, run[key], tables[key])
      run[key] = tables[key]
    end
  end
  rawset(g, "StoredGameState", into.StoredGameState)
  P.storedLiveRef = into.StoredGameState
  P.owner = seat
  P.n.swaps = P.n.swaps + 1
end

-- Back to the template: the save's own personal values, the world entries
-- moved into them. Seat values are kept; the next switch attaches again.
function Personal.detach(P, g)
  if not P.attached or g.GameState ~= P.gs then P.attached = false; return end
  local gs, run = g.GameState, g.CurrentRun
  if P.owner ~= nil then stash(P, g) end
  for _, key in ipairs(GAME_KEYS) do
    local value = P.template[key]
    move(P, "GameState", key, gs[key], value)
    gs[key] = value
  end
  local tr = P.templateRun
  if type(run) == "table" and tr and tr.run == run then
    for _, key in ipairs(RUN_KEYS) do
      local value = tr[key]
      if value ~= nil then
        move(P, "CurrentRun", key, run[key], value)
        run[key] = value
      end
    end
  end
  rawset(g, "StoredGameState", P.templateStoredGameState)
  P.storedLiveRef = nil
  P.attached, P.owner = false, nil
end

-- No seat holds the live tables (hub local mode, D068 rule 6: the authority
-- only stores and arbitrates; its own process is nobody's). The holding
-- seat's values are stored; the live personal keys become a scratch copy
-- (without world entries; the world entries of split tables move into it,
-- so world writes stay live). Writes to the scratch are nobody's and are
-- dropped at unpark. Every seat's values are then its stored tables
-- (Personal.value, partition, applyOps). switch does nothing while parked.
-- hub: live run 12 (the authority's own stock hub voice lines went into the
-- rest seat's partition and diverged from that seat's uploaded records).
function Personal.park(P, g)
  if not Personal.attach(P, g) then return false end
  if P.parked then return true end
  runCheck(P, g)
  local gs, run = g.GameState, g.CurrentRun
  if P.owner ~= nil then stash(P, g) end
  for _, key in ipairs(GAME_KEYS) do
    local scratch = own("GameState", key, gs[key])
    move(P, "GameState", key, gs[key], scratch)
    gs[key] = scratch
  end
  if type(run) == "table" then
    for _, key in ipairs(RUN_KEYS) do
      local scratch = own("CurrentRun", key, run[key])
      move(P, "CurrentRun", key, run[key], scratch)
      run[key] = scratch
    end
  end
  rawset(g, "StoredGameState", nil)
  P.storedLiveRef = nil
  P.owner, P.parked = nil, true
  P.n.parks = (P.n.parks or 0) + 1
  return true
end

-- A seat-context task while parked (a world purchase, a gift, a hub claim:
-- the authority runs retail in one seat's context): park is lifted for the
-- task (switch works again) and comes back when the last such task ends.
-- The rest hero is seat 1's hero, so rest and a seat-1 task cannot be told
-- apart by the hero: the tasks say so.
-- restSeat: the seat whose hero is the rest hero (the stock seat). A task of
-- that seat sets no other hero (its hero already is CurrentRun.Hero), so the
-- rest seat's tables are put live here; a task of another seat switches as
-- usual (hub claim stock test: a seat-1 task saw the scratch copy).
-- seat: the task's seat; its tables are put live and pinned while park is
-- lifted: a switch to another seat (the seat context restoring its rest hero
-- between a task's waits; a guest seat has no hero on the authority in local
-- mode) is ignored until the last task ends (hub live run 34).
-- Nested tasks of different seats (a team gift charges the other seats
-- while the giver's task runs; hub live run 37) stack their pins: the inner
-- task's seat is live until it ends, then the outer one's again.
function Personal.hold(P, g, seat)
  P.holds = (P.holds or 0) + 1
  P.holdLoad = type(g.SessionState) == "table" and g.SessionState.MapLoads or P.holdLoad
  if P.parked then P.parked, P.parkSuspended = nil, true end
  if P.parkSuspended then
    P.pins = P.pins or {}
    P.pins[#P.pins + 1] = P.pin or false
    if seat ~= nil then
      P.pin = nil
      Personal.switch(P, g, seat)
      P.pin = seat
    end
  else
    P.holdOwners = P.holdOwners or {}
    P.holdOwners[#P.holdOwners + 1] = P.owner or false
    if seat ~= nil then
      Personal.switch(P, g, seat)
    end
  end
end

function Personal.release(P, g)
  P.holds = math.max(0, (P.holds or 1) - 1)
  if P.holds == 0 and P.parkSuspended then
    P.parkSuspended, P.pin, P.pins = nil, nil, nil
    Personal.park(P, g)
  elseif P.parkSuspended and P.pins and #P.pins > 0 then
    local outer = table.remove(P.pins)
    P.pin = nil
    if outer then Personal.switch(P, g, outer) end
    P.pin = outer or nil
  elseif P.holdOwners and #P.holdOwners > 0 then
    local outer = table.remove(P.holdOwners)
    if P.owner ~= nil and g and g.GameState == P.gs then
      stash(P, g)
    end
    if outer and outer ~= P.owner then
      Personal.switch(P, g, outer)
    end
    if #P.holdOwners == 0 then P.holdOwners = nil end
  end
end

-- D137 W5-C (Astra #9): Read or write a seat/identity's top-level StoredGameState,
-- keeping g.StoredGameState and P.storedLiveRef synchronized when that seat is active.
function Personal.storedGameState(P, g, seatOrId)
  if type(P) ~= "table" then return nil end
  local id = type(seatOrId) == "number" and identity(P, seatOrId) or seatOrId
  if type(id) ~= "string" then return nil end
  if P.attached and P.owner ~= nil and identity(P, P.owner) == id and type(g) == "table" then
    local pl = P.players and P.players[id]
    if type(pl) == "table" and pl.StoredGameState ~= P.storedLiveRef then
      return pl.StoredGameState
    end
    return rawget(g, "StoredGameState")
  end
  local pl = P.players and P.players[id]
  if type(pl) == "table" and pl.StoredGameState ~= nil then
    return pl.StoredGameState
  end
  if P.preJoinStoredGameState ~= nil and not P.preJoinStoredClaimed then
    local seat = type(seatOrId) == "number" and seatOrId or seatOfIdentity(P, id)
    if seat ~= nil and isPrimaryPreJoinSeat(P, seat) then
      return P.preJoinStoredGameState
    end
  end
  return nil
end

function Personal.setStoredGameState(P, g, seatOrId, value, syncGlobal)
  if type(P) ~= "table" then return nil end
  local id = type(seatOrId) == "number" and identity(P, seatOrId) or seatOrId
  if type(id) ~= "string" then return nil end
  local pl = P.players and P.players[id]
  if type(pl) ~= "table" then
    pl = { GameState = {}, CurrentRun = {}, run = nil, from = "save" }
    P.players = P.players or {}
    P.players[id] = pl
  end
  pl.StoredGameState = value
  if type(g) == "table" and P.attached and P.owner ~= nil and identity(P, P.owner) == id then
    if syncGlobal ~= false then
      rawset(g, "StoredGameState", value)
      P.storedLiveRef = value
    end
  end
  return value
end

-- Ends park: `seat` (the rest seat) holds the live tables again.
function Personal.unpark(P, g, seat)
  if P.parkSuspended then P.parkSuspended = nil; return true end
  if not P.parked then return false end
  P.parked = nil
  P.n.unparks = (P.n.unparks or 0) + 1
  if seat ~= nil then Personal.switch(P, g, seat) end
  return true
end

-- The values of `seat` for personal key `key` now (live tables), whether or
-- not the seat holds the world. A seat's stored tables hold only its own
-- entries; the live ones (the seat holding the world) hold the world's too.
function Personal.value(P, g, seat, root, key)
  if not P.attached then return nil end
  if P.owner == seat then return liveRootOf(g, root)[key] end
  local player = playerOf(P, identity(P, seat), g)
  if root == "CurrentRun" then
    if type(g.CurrentRun) ~= "table" then return nil end
    return runTables(P, g, player)[key]
  end
  return player.GameState[key]
end

-- Seat's personal partition, deep-copied and without world entries
-- (SeatState.extract on the seat's values).
function Personal.partition(P, g, seat)
  local gs, run = {}, {}
  for _, key in ipairs(GAME_KEYS) do gs[key] = Personal.value(P, g, seat, "GameState", key) end
  for _, key in ipairs(RUN_KEYS) do run[key] = Personal.value(P, g, seat, "CurrentRun", key) end
  return SeatState.extract(gs, run)
end

function Personal.digest(P, g, seat) return SeatState.digest(Personal.partition(P, g, seat)) end

-- The world entries of a split key, read where they live now (the live table).
local function worldEntries(g, root, key)
  local t = liveRootOf(g, root) and liveRootOf(g, root)[key]
  local out = {}
  if type(t) ~= "table" then return out end
  for _, k in ipairs(SeatState.worldKeys(splitOf(root, key))) do
    if t[k] ~= nil then out[k] = t[k] end
  end
  return out
end
Personal.worldEntries = worldEntries

-- The world inventory (D058-1): the world entries of Resources.
function Personal.inventory(P, g)
  if not P.attached then return {} end
  return worldEntries(g, "GameState", "Resources")
end

-- Seat's wallet: { name = amount } of its own entries (no world entries).
function Personal.wallet(P, g, seat)
  local t = Personal.value(P, g, seat, "GameState", "Resources")
  local isWorld = SeatState.SPLITS.resources.world
  local out = {}
  if type(t) == "table" then for k, v in pairs(t) do if not isWorld(k) then out[k] = v end end end
  return out
end

-- What the seat's retail code sees as its wallet: its own entries and the
-- world inventory (sent to the seat's window, multiplayer/seat_wallet.lua).
function Personal.walletView(P, g, seat)
  local out = Personal.wallet(P, g, seat)
  for k, v in pairs(Personal.inventory(P, g)) do out[k] = v end
  return out
end

-- Writes entry `entry` (nil: the key itself) of personal key `key` for one
-- seat: a world entry goes to the live table (where world entries live), a
-- personal one to the seat's table.
local function writeOne(P, g, seat, root, key, entry, value)
  if entry == nil then
    if P.owner == seat then liveRootOf(g, root)[key] = value
    elseif root == "GameState" then playerOf(P, identity(P, seat), g).GameState[key] = value
    else runTables(P, g, playerOf(P, identity(P, seat), g))[key] = value end
    return true
  end
  local split = splitOf(root, key)
  local t
  if split and SeatState.SPLITS[split].world(entry) then
    t = liveRootOf(g, root)[key]
  else
    t = Personal.value(P, g, seat, root, key)
  end
  if type(t) ~= "table" then
    t = {}
    writeOne(P, g, seat, root, key, nil, t)
  end
  t[entry] = value
  return true
end
Personal.writeOne = writeOne

-- Writes the same entry into each listed seat's partition (root
-- "GameState" | "CurrentRun"): a shared, non-main-story event recorded in
-- every online seat's partition (lead 2026-12-02, dialog). entry nil: the
-- key itself is set (a scalar key). Offline seats are the caller's ledger.
function Personal.writeEach(P, g, seats, root, key, entry, value)
  if not Personal.attach(P, g) then return 0 end
  runCheck(P, g)
  local n = 0
  for _, seat in ipairs(seats) do
    if writeOne(P, g, seat, root, key, entry, SeatState.deepcopy(value)) then n = n + 1 end
  end
  return n
end

-- The one write entry into a seat's personal partition (lead 2026-12-02:
-- dialog's local private talk results and hub's personal deltas both come
-- here). ops: SeatState.diff ops ({ op = "set"|"del", path = { root, top
-- [, entry] }, value }). Each path is classified; only the seat's own
-- personal entries are written (into its tables, whether or not the seat
-- holds the world now); a world path (a story key, a tool, a main story
-- line, any non-personal key) is refused and counted. After the writes the
-- seat's version grows by one and its digest is computed again.
-- Returns { applied, refused = { "<path>: <why>", ... }, version, digest }.
function Personal.applyOps(P, g, seat, ops)
  local result = { applied = 0, refused = {} }
  if not Personal.attach(P, g) then
    result.refused[1] = "*: no GameState"
    return result
  end
  runCheck(P, g)
  local player = playerOf(P, identity(P, seat), g)
  P.n.applyRefused = P.n.applyRefused or 0
  for _, op in ipairs(type(ops) == "table" and ops or {}) do
    local path = type(op) == "table" and op.path or nil
    local root, top, entry = path and path[1], path and path[2], path and path[3]
    local name = tostring(root) .. "." .. tostring(top) .. (entry ~= nil and ("." .. tostring(entry)) or "")
    local why
    if (root ~= "GameState" and root ~= "CurrentRun") or type(top) ~= "string" or (op.op ~= "set" and op.op ~= "del") then
      why = "bad op"
    else
      local part = SeatState.classify(root .. "." .. top, entry)
      local row = rowOf(root, top)
      if not row or SeatState.home(row) ~= "personal" then why = "not a personal key"
      elseif part ~= "personal" and part ~= "derived" then why = "world entry"
      elseif entry == nil and row.split then why = "a split table is written by entry"
      elseif root == "CurrentRun" and type(g.CurrentRun) ~= "table" then why = "no night" end
    end
    if why then
      result.refused[#result.refused + 1] = name .. ": " .. why
      P.n.applyRefused = P.n.applyRefused + 1
    else
      writeOne(P, g, seat, root, top, entry, op.op == "set" and SeatState.deepcopy(op.value) or nil)
      result.applied = result.applied + 1
    end
  end
  player.version = (player.version or 0) + 1
  P.n.applied = (P.n.applied or 0) + result.applied
  result.version = player.version
  result.digest = Personal.digest(P, g, seat)
  return result
end

-- Pre-state writer (test package): sets `name` in the seat's own wallet, or
-- in the world inventory for a story key. Returns where it was written.
function Personal.setResource(P, g, seat, name, amount)
  if not Personal.attach(P, g) then return nil, "no GameState" end
  runCheck(P, g)
  writeOne(P, g, seat, "GameState", "Resources", name, amount)
  return SeatState.SPLITS.resources.world(name) and "world" or "seat"
end

-- "personal" | "world" for a path root.keys (the partition, by table + key).
function Personal.classifyPath(root, keys)
  local part, mergeOrOf = SeatState.classify(root .. "." .. tostring(keys[1]), keys[2])
  if part == "derived" then part = mergeOrOf end
  return part == "personal" and "personal" or "world"
end

-- The seat's whole view as retail sees it in that seat's context: shallow
-- copies of GameState and CurrentRun with the seat's personal values (split
-- tables merged with the world entries).
function Personal.view(P, g, seat)
  local out = {}
  for _, root in ipairs({ "GameState", "CurrentRun" }) do
    local live = liveRootOf(g, root)
    if type(live) == "table" then
      local t = {}
      for k, v in pairs(live) do t[k] = v end
      for _, key in ipairs(root == "GameState" and GAME_KEYS or RUN_KEYS) do
        local v = Personal.value(P, g, seat, root, key)
        if splitOf(root, key) and type(v) == "table" and P.owner ~= seat then
          local merged = {}
          for k, x in pairs(v) do merged[k] = x end
          for k, x in pairs(worldEntries(g, root, key)) do merged[k] = x end
          v = merged
        end
        t[key] = v
      end
      out[root] = t
    end
  end
  return out.GameState, out.CurrentRun
end

-- The partition adapter of the milestone state commands (trio state
-- set|get|apply|dump --seat n; tools/milestone/state.lua io.partition): a
-- personal path is read and written in one seat's partition, the write
-- through the one write entry (Game:SeatPersonalApply, applyFn).
function Personal.stateIO(P, g, applyFn)
  return {
    classify = function(root, keys) return Personal.classifyPath(root, keys) end,
    value = function(seat, root, keys)
      local t = Personal.value(P, g, seat, root, keys[1])
      for i = 2, #keys do
        if type(t) ~= "table" then return nil end
        t = t[keys[i]]
      end
      return t
    end,
    apply = function(seat, ops) return applyFn(seat, ops) end,
    view = function(seat) return Personal.view(P, g, seat) end,
    personalKeys = function() return GAME_KEYS end,
  }
end

-- ---- the save (phase 2 item 6; D058-4, D060-3) ---------------------------
-- A save made while seats are online stores each player's personal state by
-- identity in the host world, under the H2T namespace GameState.H2TPersonal
-- (the engine writes GameState whole), and the retail personal fields as the
-- save's own (the template): the save stays a retail save of the host world
-- plus a table retail never reads. A load gives the players back (attach ->
-- Personal.importSave) and removes the namespace from the live state.
Personal.SAVE_KEY, Personal.SAVE_VERSION = "H2TPersonal", 1

local function exportPlayers(P, g)
  local run = g.CurrentRun
  local token = (P.saveCount or 0) + 1
  P.saveCount = token
  local players = {}
  for id, player in pairs(P.players) do
    if Personal.isPlaceholder(P, id) then goto continue end
    local entry = { GameState = {} }
    for _, key in ipairs(GAME_KEYS) do entry.GameState[key] = own("GameState", key, player.GameState[key]) end
    if type(run) == "table" and player.run == run then
      entry.CurrentRun = {}
      for _, key in ipairs(RUN_KEYS) do entry.CurrentRun[key] = own("CurrentRun", key, player.CurrentRun[key]) end
    end
    players[id] = entry
    ::continue::
  end
  local runId = type(run) == "table" and ("h2t-" .. tostring(os.time()) .. "-" .. token) or nil
  return { version = Personal.SAVE_VERSION, runId = runId, players = players }, runId
end

-- Runs save(...) (the engine save) with the players exported and the save's
-- own personal values in GameState; afterwards the live state is as before.
-- Call in the stock hero's context (CurrentRun.Hero = retail's own hero).
function Personal.saveWith(P, g, save, ...)
  if not Personal.attach(P, g) then return save(...) end
  runCheck(P, g)
  local owner = P.owner
  if owner ~= nil then stash(P, g) end
  local ns, runId = exportPlayers(P, g)
  Personal.detach(P, g)
  local gs, run = g.GameState, g.CurrentRun
  gs[Personal.SAVE_KEY] = ns
  if type(run) == "table" and runId then run.H2TRunId = runId end
  local results = table.pack(pcall(save, ...))
  gs[Personal.SAVE_KEY] = nil
  P.n.saved = (P.n.saved or 0) + 1
  Personal.attach(P, g)
  if owner ~= nil then Personal.switch(P, g, owner) end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- On attach to a loaded world: the players its save carries (by identity),
-- their night records when the loaded night is the saved one.
function Personal.importSave(P, g)
  local gs = g.GameState
  local ns = type(gs) == "table" and gs[Personal.SAVE_KEY] or nil
  if type(ns) ~= "table" or ns.version ~= Personal.SAVE_VERSION or type(ns.players) ~= "table" then return end
  local run = g.CurrentRun
  local sameRun = type(run) == "table" and ns.runId ~= nil and run.H2TRunId == ns.runId
  for id, entry in pairs(ns.players) do
    local player = { GameState = {}, CurrentRun = {}, run = nil, from = "save" }
    for _, key in ipairs(GAME_KEYS) do player.GameState[key] = deepcopy(type(entry.GameState) == "table" and entry.GameState[key] or nil) end
    if sameRun and type(entry.CurrentRun) == "table" then
      player.run = run
      for _, key in ipairs(RUN_KEYS) do
        local v = deepcopy(entry.CurrentRun[key])
        if v == nil and not rowOf("CurrentRun", key).scalar then v = {} end
        player.CurrentRun[key] = v
      end
    end
    P.players[id] = player
  end
  gs[Personal.SAVE_KEY] = nil
  P.n.imported = (P.n.imported or 0) + 1
end

-- Where each player's state came from (template | the copied identity).
function Personal.origins(P)
  local out = {}
  for id, player in pairs(P.players or {}) do out[#out + 1] = id .. "<" .. tostring(player.from) end
  table.sort(out)
  return out
end

function Personal.line(P, g)
  local players = 0
  for _ in pairs(P.players or {}) do players = players + 1 end
  local inv = {}
  local w = (g and P.attached) and Personal.inventory(P, g) or {}
  local names = {}
  for k in pairs(w) do names[#names + 1] = k end
  table.sort(names)
  for _, k in ipairs(names) do inv[#inv + 1] = k .. "=" .. tostring(w[k]) end
  local origins = Personal.origins(P)
  return ("seatPersonal keys=%d runKeys=%d attached=%s owner=%s players=%d swaps=%d created=%d copied=%d attach=%d moved=%d runReset=%d applied=%d applyRefused=%d saved=%d imported=%d inventory=%s origins=%s"):format(
    #GAME_KEYS, #RUN_KEYS, tostring(P.attached), tostring(P.owner or "-"), players, P.n.swaps, P.n.created, P.n.copied or 0,
    P.n.attach, P.n.moved or 0, P.n.runReset, P.n.applied or 0, P.n.applyRefused or 0, P.n.saved or 0, P.n.imported or 0,
    #inv > 0 and table.concat(inv, ",") or "none", #origins > 0 and table.concat(origins, ",") or "none")
end

return Personal
