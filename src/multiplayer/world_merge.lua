-- Commutative world keys (D070 class 2): their increments, as merge
-- operator ops, and their reduction (docs/research/hub-local.md §1.3, §4.1).
--
-- A world key whose merge operator (perseat multiplayer/seat_state.lua classify)
-- is sum, max, union or once may be written by every seat's local play in
-- any order: each seat sends its increment since the value it last had in
-- common with the authority, and the authority reduces the increments with
-- the operator (add, max, set-when-absent). Both roots: GameState and the
-- night's CurrentRun (perseat item 5 made the night's counters sum: fishing,
-- health records, use records). Exclusive world keys are never sent this way
-- (requests, D069-2). A key nested below a night table (CurrentRoom's
-- UseRecord) is not: each window has its own room table. Pure data: no game
-- tables are named here.

local SeatState = import("multiplayer/seat_state.lua")

local WorldMerge = {}

-- merge operator -> op name in the uplink (protocol/messages.lua SEAT_MERGE_OPS)
WorldMerge.OP = { sum = "add", max = "max", union = "union", once = "once" }
local MERGE_OF = { add = "sum", max = "max", union = "union", once = "once" }
WorldMerge.ROOTS = { "GameState", "CurrentRun" }

local function mergeOf(root, key, entry)
  local part, merge = SeatState.classify(root .. "." .. tostring(key), entry)
  if part ~= "world" or not WorldMerge.OP[merge] then return nil end
  return merge
end

local function splitRow(root, key)
  local _, _, row = SeatState.classify(root .. "." .. tostring(key))
  return row and row.split
end

local function snapRoot(root, t)
  local out = {}
  for key, value in pairs(t or {}) do
    if type(key) == "string" then
      if splitRow(root, key) then
        if type(value) == "table" then
          for entry, v in pairs(value) do
            if mergeOf(root, key, entry) then
              out[key] = out[key] or {}
              out[key][entry] = SeatState.deepcopy(v)
            end
          end
        end
      elseif mergeOf(root, key) then
        out[key] = SeatState.deepcopy(value)
      end
    end
  end
  return out
end

-- The commutative world values of GameState `gs` and CurrentRun `run` (deep
-- copy): whole world keys with an operator, and the world entries (with an
-- operator) of split personal tables. { GameState = {...}, CurrentRun = {...} }
function WorldMerge.snapshot(gs, run)
  return { GameState = snapRoot("GameState", gs), CurrentRun = snapRoot("CurrentRun", run) }
end

local function valueOps(ops, root, key, entry, merge, old, new)
  local path = entry == nil and { root, key } or { root, key, entry }
  if type(new) == "number" then
    if merge == "sum" then
      local d = new - (type(old) == "number" and old or 0)
      if d ~= 0 then ops[#ops + 1] = { op = "add", path = path, value = d } end
    elseif merge == "max" then
      if type(old) ~= "number" or new > old then ops[#ops + 1] = { op = "max", path = path, value = new } end
    elseif old == nil then
      ops[#ops + 1] = { op = WorldMerge.OP[merge], path = path, value = new }
    end
  elseif type(new) == "table" and entry == nil then
    -- A table under the key's operator: per entry (one level, the uplink path depth).
    for k, v in pairs(new) do
      if type(k) == "string" or type(k) == "number" then
        valueOps(ops, root, key, k, merge, type(old) == "table" and old[k] or nil, v)
      end
    end
  elseif new ~= nil and old == nil and (merge == "union" or merge == "once") then
    ops[#ops + 1] = { op = WorldMerge.OP[merge], path = path, value = SeatState.deepcopy(new) }
  end
end

-- This seat's increments from snapshot `old` to snapshot `new`, as ops.
-- A removal is not an increment of any operator (it is a request, D069-2).
function WorldMerge.ops(old, new)
  old, new = old or {}, new or {}
  local ops = {}
  for _, root in ipairs(WorldMerge.ROOTS) do
    local o, n = old[root] or {}, new[root] or {}
    local keys = {}
    for key in pairs(n) do keys[#keys + 1] = key end
    table.sort(keys)
    for _, key in ipairs(keys) do
      if splitRow(root, key) then
        local oe, ne = o[key] or {}, n[key] or {}
        for entry, v in pairs(ne) do valueOps(ops, root, key, entry, mergeOf(root, key, entry), oe[entry], v) end
      else
        valueOps(ops, root, key, nil, mergeOf(root, key), o[key], n[key])
      end
    end
  end
  return ops
end

-- Whether `op` is a merge op this key may take: its path names a world key
-- (or a world entry) of GameState or CurrentRun whose operator is the op's.
function WorldMerge.allowed(op)
  local merge = MERGE_OF[op.op]
  if not merge then return false, "not a merge op" end
  local root, key, entry = op.path[1], op.path[2], op.path[3]
  if root ~= "GameState" and root ~= "CurrentRun" then return false, "root " .. tostring(root) end
  local actual = splitRow(root, key) and mergeOf(root, key, entry) or mergeOf(root, key)
  if actual ~= merge then return false, "key " .. tostring(key) .. " merges by " .. tostring(actual) end
  return true
end

-- Reduces `op` into `roots` (a table with GameState and CurrentRun: the game
-- table itself on either side), in place.
function WorldMerge.apply(roots, op)
  local ok, why = WorldMerge.allowed(op)
  if not ok then return false, why end
  local t0 = roots[op.path[1]]
  if type(t0) ~= "table" then return false, "no " .. tostring(op.path[1]) end
  local key, entry = op.path[2], op.path[3]
  local t, slot = t0, key
  if entry ~= nil then
    if type(t0[key]) ~= "table" then t0[key] = {} end
    t, slot = t0[key], entry
  end
  if op.op == "add" then t[slot] = (type(t[slot]) == "number" and t[slot] or 0) + op.value
  elseif op.op == "max" then
    if type(t[slot]) ~= "number" or op.value > t[slot] then t[slot] = op.value end
  elseif t[slot] == nil then t[slot] = SeatState.deepcopy(op.value) end
  return true
end

return WorldMerge
