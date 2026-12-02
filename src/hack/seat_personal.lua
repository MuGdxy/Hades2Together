-- Per-seat personal state in GameState and CurrentRun (perseat; D057-2,
-- D058-1/3/4/5, D064, D068-1; docs/perseat.md). Authority only; driven by
-- hack/seat_context.lua like the per-seat hero fields (P4, hack/seat_fields.lua).
--
-- The partition (gameplay/seat_state.lua) names the personal top-level keys
-- of GameState (wallet, loadout, gifts, private dialogue records ...) and the
-- night's copies in CurrentRun. Whenever the seat context sets
-- CurrentRun.Hero to a seat's hero, those keys of GameState and CurrentRun
-- are pointed at that seat's tables (and its scalars put in): retail code in
-- that seat's context reads and writes that seat's wallet and loadout, and
-- no retail function changes. Unlike the P4 fields (kept per hero table,
-- reset by a new run), personal state is kept per player identity (D058-4,
-- D060-4: the display name until net gives a Steam id) and lasts across
-- nights.
--
-- Split tables: a personal table some of whose entries are world (the story
-- keys of the world inventory inside Resources, the tools inside
-- WeaponsUnlocked, main story lines inside TextLinesRecord). Each seat's
-- table holds only its own entries; a metatable forwards the world entries
-- to one world table shared by every seat (read, write and pairs), so a
-- retail condition on a story key reads the same value in every context
-- (D058-1). Retail `next` on such a table sees only the seat's entries.
--
-- The world holds exactly one seat's values, `owner`, or the template (the
-- personal values the save had when the context attached: the host world's
-- own, D058-4). A seat seen for the first time starts as a deep copy of the
-- template (D058-7 mid-join copy is the next phase). detach puts the template
-- back with the world entries merged in (seatctx off; later the save).
local SeatState = import("gameplay/seat_state.lua")
local Personal = {}
-- Resident state schema (src/reload.lua, docs/modules.md): the seat context's
-- `personal` record (players, world tables, template).
Personal.STATE_SCHEMA = 1

local function deepcopy(v) return SeatState.deepcopy(v) end

function Personal.new()
  return {
    attached = false, gs = nil, owner = nil,
    template = {},            -- key -> the save's own value (GameState)
    world = { GameState = {}, CurrentRun = {} }, -- split key -> world entries table
    worldRun = nil,           -- the CurrentRun the world's run tables belong to
    players = {},             -- identity -> { GameState = {}, CurrentRun = {}, run = <CurrentRun> }
    seatId = {},              -- seat -> identity
    n = { swaps = 0, created = 0, attach = 0, wrapped = 0, runReset = 0 },
  }
end

local GAME_KEYS = SeatState.personalKeys("GameState")
local RUN_KEYS = SeatState.personalKeys("CurrentRun")
Personal.GAME_KEYS, Personal.RUN_KEYS = GAME_KEYS, RUN_KEYS

local function rowOf(root, key) return (root == "GameState" and SeatState.GAME or SeatState.RUN)[key] end

-- The forwarding metatable of one split key. The world table is looked up
-- at each access (P.world[root][key]), so a new night's world table needs no
-- re-wrapping of every seat's table.
local function forwarder(P, root, key)
  P.mts = P.mts or { GameState = {}, CurrentRun = {} }
  local mt = P.mts[root][key]
  if mt then return mt end
  local isWorld = SeatState.SPLITS[rowOf(root, key).split].world
  local function worldTable()
    local w = P.world[root][key]
    if not w then w = {}; P.world[root][key] = w end
    return w
  end
  mt = {
    h2tPersonal = root .. "." .. key,
    __index = function(_, k) if isWorld(k) then return worldTable()[k] end end,
    __newindex = function(t, k, v) if isWorld(k) then worldTable()[k] = v else rawset(t, k, v) end end,
    __pairs = function(t)
      local w, inWorld, last = worldTable(), false, nil
      return function()
        if not inWorld then
          local k, v = next(t, last)
          if k ~= nil then last = k; return k, v end
          inWorld, last = true, nil
        end
        local k, v = next(w, last)
        last = k
        return k, v
      end, t, nil
    end,
  }
  P.mts[root][key] = mt
  return mt
end

-- Makes `t` a seat table of split key `key`: its world entries move to the
-- world table (the value retail last wrote wins), the forwarder is set.
local function wrap(P, root, key, t)
  if type(t) ~= "table" then return t end
  local mt = getmetatable(t)
  if mt and mt.h2tPersonal then return t end
  local isWorld = SeatState.SPLITS[rowOf(root, key).split].world
  local w = P.world[root][key] or {}
  P.world[root][key] = w
  for k, v in pairs(t) do
    if isWorld(k) then w[k] = v; t[k] = nil end
  end
  P.n.wrapped = P.n.wrapped + 1
  return setmetatable(t, forwarder(P, root, key))
end

-- A fresh personal value for `key` from the template (GameState) or
-- retail's RunStateInit start value {} (CurrentRun).
local function fresh(P, root, key)
  local row = rowOf(root, key)
  local value
  if root == "GameState" then
    local t = P.template[key]
    if row.split and type(t) == "table" then
      value = {}
      local isWorld = SeatState.SPLITS[row.split].world
      for k, v in pairs(t) do if not isWorld(k) then value[k] = deepcopy(v) end end
    else
      value = deepcopy(t)
    end
  else
    value = {}
  end
  if row.split then value = wrap(P, root, key, value) end
  return value
end

local function identity(P, seat) return P.seatId[seat] or ("seat" .. tostring(seat)) end
Personal.identity = identity

-- seat -> player identity (the roster's name); called every refresh. When
-- the seat holding the world now belongs to another player, the world's
-- values are first stored for the player who had it.
local stash
function Personal.bind(P, g, ids)
  for seat, id in pairs(ids or {}) do
    if P.seatId[seat] ~= id then
      if P.attached and P.owner == seat and g and g.GameState == P.gs then
        stash(P, g)
        P.owner = nil
      end
      P.seatId[seat] = id
    end
  end
end

local function playerOf(P, id)
  local player = P.players[id]
  if not player then
    player = { GameState = {}, CurrentRun = {}, run = nil, fresh = true }
    for _, key in ipairs(GAME_KEYS) do player.GameState[key] = fresh(P, "GameState", key) end
    P.players[id] = player
    P.n.created = P.n.created + 1
  end
  return player
end

-- First use (or a new GameState: a load or a new game): the save's personal
-- values become the template, its split tables' world entries the world.
function Personal.attach(P, g)
  local gs = g.GameState
  if type(gs) ~= "table" then return false end
  if P.attached and P.gs == gs then return true end
  if P.gs ~= gs then
    -- Another world (a load, a new game): nobody's state carries over.
    P.players, P.mts, P.worldRun, P.templateRun = {}, nil, nil, nil
  end
  P.gs, P.attached, P.owner = gs, true, nil
  P.template, P.world.GameState = {}, {}
  for _, key in ipairs(GAME_KEYS) do
    local value = gs[key]
    P.template[key] = value
    local row = rowOf("GameState", key)
    if row.split and type(value) == "table" then
      local w = {}
      local isWorld = SeatState.SPLITS[row.split].world
      for k, v in pairs(value) do if isWorld(k) then w[k] = v end end
      P.world.GameState[key] = w
    end
  end
  P.n.attach = P.n.attach + 1
  return true
end

-- The night's world tables follow the CurrentRun they were made for; a new
-- run (retail StartNewRun) starts them from its own tables.
local function runCheck(P, g)
  local run = g.CurrentRun
  if type(run) ~= "table" or run == P.worldRun then return end
  P.worldRun = run
  P.world.CurrentRun = {}
  P.n.runReset = P.n.runReset + 1
  if P.owner == nil then
    -- The template's own night records (restored by detach).
    P.templateRun = { run = run }
    for _, key in ipairs(RUN_KEYS) do P.templateRun[key] = run[key] end
    return
  end
  -- The tables retail built for the new run belong to the seat holding the world.
  if P.owner ~= nil then
    local player = playerOf(P, identity(P, P.owner))
    player.run = run
    for _, key in ipairs(RUN_KEYS) do
      if rowOf("CurrentRun", key).split then run[key] = wrap(P, "CurrentRun", key, run[key]) end
    end
  end
end

-- Stores the world's personal values for the player of the seat holding it.
function stash(P, g)
  local gs, run = g.GameState, g.CurrentRun
  local out = playerOf(P, identity(P, P.owner))
  for _, key in ipairs(GAME_KEYS) do
    local value = gs[key]
    if rowOf("GameState", key).split then value = wrap(P, "GameState", key, value) end
    out.GameState[key] = value
  end
  if type(run) == "table" then
    out.run = run
    for _, key in ipairs(RUN_KEYS) do
      local value = run[key]
      if rowOf("CurrentRun", key).split then value = wrap(P, "CurrentRun", key, value) end
      out.CurrentRun[key] = value
    end
  end
end

-- Puts seat `seat`'s personal values into GameState and CurrentRun.
function Personal.switch(P, g, seat)
  if seat == nil or not Personal.attach(P, g) then return end
  runCheck(P, g)
  if P.owner == seat then return end
  local gs, run = g.GameState, g.CurrentRun
  if P.owner ~= nil then stash(P, g) end
  local into = playerOf(P, identity(P, seat))
  for _, key in ipairs(GAME_KEYS) do gs[key] = into.GameState[key] end
  if type(run) == "table" then
    if into.run ~= run then
      into.run = run
      for _, key in ipairs(RUN_KEYS) do into.CurrentRun[key] = fresh(P, "CurrentRun", key) end
    end
    for _, key in ipairs(RUN_KEYS) do run[key] = into.CurrentRun[key] end
  end
  into.fresh = nil
  P.owner = seat
  P.n.swaps = P.n.swaps + 1
end

-- Back to the template: the save's own personal values with the world
-- entries merged in (plain tables, no forwarder). Seat values are kept; the
-- next switch attaches again from the template.
function Personal.detach(P, g)
  if not P.attached or g.GameState ~= P.gs then P.attached = false; return end
  local gs, run = g.GameState, g.CurrentRun
  if P.owner ~= nil then stash(P, g) end
  for _, key in ipairs(GAME_KEYS) do
    local value = P.template[key]
    local w = P.world.GameState[key]
    if type(value) == "table" and w then
      setmetatable(value, nil)
      for k, v in pairs(w) do rawset(value, k, v) end
    end
    gs[key] = value
  end
  local tr = P.templateRun
  if tr and tr.run == run and type(run) == "table" then
    for _, key in ipairs(RUN_KEYS) do
      local value = tr[key]
      local w = P.world.CurrentRun[key]
      if type(value) == "table" and w then
        setmetatable(value, nil)
        for k, v in pairs(w) do rawset(value, k, v) end
      end
      run[key] = value
    end
  end
  P.attached, P.owner = false, nil
end

-- The values of `seat` for personal key `key` now (live tables), whether or
-- not the seat holds the world.
function Personal.value(P, g, seat, root, key)
  if not P.attached then return nil end
  if P.owner == seat then return (root == "GameState" and g.GameState or g.CurrentRun)[key] end
  -- A seat read before it ever held the world: its player state is made once
  -- (a copy of the template), not a throwaway copy per read.
  local player = playerOf(P, identity(P, seat))
  if root == "CurrentRun" and player.run ~= g.CurrentRun then return nil end
  return player[root][key]
end

-- Seat's personal partition, deep-copied and without world entries
-- (SeatState.extract on the seat's live values).
function Personal.partition(P, g, seat)
  local gs, run = {}, {}
  for _, key in ipairs(GAME_KEYS) do gs[key] = Personal.value(P, g, seat, "GameState", key) end
  for _, key in ipairs(RUN_KEYS) do run[key] = Personal.value(P, g, seat, "CurrentRun", key) end
  return SeatState.extract(gs, run)
end

function Personal.digest(P, g, seat) return SeatState.digest(Personal.partition(P, g, seat)) end

-- The world inventory (D058-1): the world entries of Resources.
function Personal.inventory(P, g)
  if not P.attached then return {} end
  return P.world.GameState.Resources or {}
end

-- Seat's wallet: { name = amount } of its own entries (no world entries).
function Personal.wallet(P, g, seat)
  local t = Personal.value(P, g, seat, "GameState", "Resources")
  local out = {}
  if type(t) == "table" then for k, v in next, t do out[k] = v end end
  return out
end

-- Writes the same entry into each listed seat's own table of personal key
-- `key` (root "GameState" | "CurrentRun"): a shared, non-main-story event
-- recorded in every online seat's partition (lead 2026-12-02, dialog ③).
-- entry nil: the key itself is set (a scalar key). Offline seats are the
-- caller's ledger (D066 supplement, second part).
function Personal.writeEach(P, g, seats, root, key, entry, value)
  if not Personal.attach(P, g) then return 0 end
  runCheck(P, g)
  local n = 0
  for _, seat in ipairs(seats) do
    if P.owner ~= seat then playerOf(P, identity(P, seat)) end
    local t = Personal.value(P, g, seat, root, key)
    if root == "CurrentRun" and t == nil and P.owner ~= seat then
      -- the seat has no table of this night yet: give it one now
      local player = playerOf(P, identity(P, seat))
      player.run = g.CurrentRun
      for _, k in ipairs(RUN_KEYS) do player.CurrentRun[k] = fresh(P, "CurrentRun", k) end
      t = player.CurrentRun[key]
    end
    if entry == nil then
      if P.owner == seat then (root == "GameState" and g.GameState or g.CurrentRun)[key] = value
      else playerOf(P, identity(P, seat))[root][key] = value end
      n = n + 1
    elseif type(t) == "table" then
      t[entry] = value
      n = n + 1
    end
  end
  return n
end

-- The one write entry into a seat's personal partition (lead 2026-12-02:
-- dialog's local private talk results and hub's personal deltas both come
-- here). ops: SeatState.diff ops ({ op = "set"|"del", path = { root, top
-- [, entry] }, value }). Each path is classified; only the seat's own
-- personal entries are written (into its live tables, whether or not the
-- seat holds the world now); a world path (a story key, a tool, a main story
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
  local player = playerOf(P, identity(P, seat))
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
      local value = op.op == "set" and SeatState.deepcopy(op.value) or nil
      if root == "CurrentRun" and P.owner ~= seat and player.run ~= g.CurrentRun then
        player.run = g.CurrentRun
        for _, k in ipairs(RUN_KEYS) do player.CurrentRun[k] = fresh(P, "CurrentRun", k) end
      end
      local live = P.owner == seat and (root == "GameState" and g.GameState or g.CurrentRun) or player[root]
      if entry == nil then
        live[top] = value
      else
        if type(live[top]) ~= "table" then
          live[top] = rowOf(root, top).split and wrap(P, root, top, {}) or {}
        end
        rawset(live[top], entry, value)
      end
      result.applied = result.applied + 1
    end
  end
  player.version = (player.version or 0) + 1
  P.n.applied = (P.n.applied or 0) + result.applied
  result.version = player.version
  result.digest = Personal.digest(P, g, seat)
  return result
end

-- What the seat's retail code sees as its wallet: its own entries and the
-- world inventory (sent to the seat's window, gameplay/seat_wallet.lua).
function Personal.walletView(P, g, seat)
  local out = Personal.wallet(P, g, seat)
  for k, v in pairs(Personal.inventory(P, g)) do out[k] = v end
  return out
end

-- Pre-state writer (test package): sets `name` in the seat's own wallet, or
-- in the world inventory for a world key. Returns the table written.
function Personal.setResource(P, g, seat, name, amount)
  if not Personal.attach(P, g) then return nil, "no GameState" end
  local isWorld = SeatState.SPLITS.resources.world
  if isWorld(name) then
    P.world.GameState.Resources = P.world.GameState.Resources or {}
    P.world.GameState.Resources[name] = amount
    return "world"
  end
  local t = Personal.value(P, g, seat, "GameState", "Resources")
  if P.owner ~= seat and not P.players[identity(P, seat)] then
    playerOf(P, identity(P, seat)); t = Personal.value(P, g, seat, "GameState", "Resources")
  end
  rawset(t, name, amount)
  return "seat"
end

function Personal.line(P)
  local players = 0
  for _ in pairs(P.players or {}) do players = players + 1 end
  local inv = {}
  local w = P.world and P.world.GameState.Resources or {}
  local names = {}
  for k in pairs(w) do names[#names + 1] = k end
  table.sort(names)
  for _, k in ipairs(names) do inv[#inv + 1] = k .. "=" .. tostring(w[k]) end
  return ("seatPersonal keys=%d runKeys=%d attached=%s owner=%s players=%d swaps=%d created=%d attach=%d wrapped=%d runReset=%d applied=%d applyRefused=%d inventory=%s"):format(
    #GAME_KEYS, #RUN_KEYS, tostring(P.attached), tostring(P.owner or "-"), players, P.n.swaps, P.n.created, P.n.attach,
    P.n.wrapped, P.n.runReset, P.n.applied or 0, P.n.applyRefused or 0, #inv > 0 and table.concat(inv, ",") or "none")
end

return Personal
