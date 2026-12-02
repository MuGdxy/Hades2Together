-- Runtime execution trace for the serializability checker (D076; test
-- package only; docs/research/serialcheck.md). Off unless `serialtrace on`.
--
-- An action is one seat's piece of retail work the authority runs in that
-- seat's context: every SeatContext.scoped call (InSeatContext, a boon draw
-- and grant, a seat use, a world purchase, an enemy's choice of target, a
-- damage scope ...) and every thread started in such a scope, and every
-- retail task the seat context starts in a seat's context at resume (engine
-- triggers, thread(): enemy AI, a grab ...). An action's later slices after
-- its waits belong to it, and so do threads it starts; a long-lived task is
-- recorded for its first `slices` slices (default 100). For each action the trace keeps its seat, segment (the room),
-- the keys it read with the version it saw and the keys it wrote with the
-- version it overwrote, at the partition's "table + key" grain
-- (gameplay/seat_state.lua), and the authority's commit position.
--
-- A slice is the part of an action that runs without yielding: it opens when
-- the action starts or its task resumes and closes at its next wait (wait,
-- waitUnmodified, waitUntil), when it starts a nested action or thread, and
-- at its end. Only one slice is open at a time (Lua runs one coroutine), and
-- only while it is open:
--   reads   GameState and CurrentRun are hollowed (same objects: their entries
--           move to a shadow store under a recording metatable, back at the
--           slice's close): the top level, and the first level of hash tables
--           (GameState.X[k]), hollowed when navigated; a first-level table that
--           is an array, CurrentRun.CurrentRoom and units are read at the
--           "X *" grain; deeper reads count as a read of their first-level key.
--           Units' ActiveEffects (the seat heroes, the active enemies) are
--           hollowed too (effect keys, D071 supplement).
--   writes  each top-level key the slice touched keeps a before-image (hash
--           tables: the key set, an entry encoded when the slice first reads
--           or writes it), compared when the slice closes; effect writes are
--           recorded by the ActiveEffects metatables. A table argument of the action that is
--           an entry of GameState/CurrentRun (a garden plot) touches its key.
-- Blind spots (the checker lists such actions as "read set incomplete"):
--   * tables reached through a reference taken before the slice that the
--     argument scan does not find (an upvalue, a table argument not in
--     GameState/CurrentRun): flagged `args`;
--   * other units' fields than ActiveEffects (health, position): a unit
--     argument other than the acting seat's own hero is flagged `unit`;
--   * the acting hero's own fields other than ActiveEffects (personal: they
--     cannot order two seats, so they are not flagged);
--   * globals outside GameState/CurrentRun (MapState, SessionState: not in
--     the partition) are not traced.
-- Versions: every key remembers the action that last wrote it ("authority#id")
-- or "init"; a read or write that finds a value no traced action wrote gets
-- an "ext:<n>" version (written by untraced code). A whole-table read of a
-- hash table records the commit position it saw ("pos:<P>"). The position
-- counts the slices that wrote something.
--
-- Console: serialtrace on [run=<label>] [cap=<n>] [slices=<n>] [tasks=on|off] [include=<pattern>] [exclude=<pattern>]
--          | pause | resume | off | status | dump [<file>] | fault personal on|off
-- cap: actions recorded per segment (default 2000; the rest are counted as
-- truncated). fault personal on: the seat context no longer swaps the
-- personal partition (test-only, the deliberate violation of the checker's
-- live proof: a seat's actions write another seat's personal keys).
local SeatState = import("gameplay/seat_state.lua")
local Hooks = import("hack/hooks.lua")
local SeatContext = import("hack/seat_context.lua")
local Personal = import("hack/seat_personal.lua")
local Session = import("protocol/session.lua")
local Fields = import("hack/seat_fields.lua")
-- the recorder's own partition lookups (not the paused wrappers below)
local classifyRow, reachOf = SeatState.classify, SeatState.reach

local ST = { methods = {} }
local OWNER = "test.serialtrace"
ST.FORMAT = "h2t-serialtrace"
ST.QUIET = 50 -- consecutive empty actions after which a function is not traced any more

-- ---------------------------------------------------------------- encoding

local function keyLess(a, b)
  local ta, tb = type(a), type(b)
  if ta ~= tb then return ta < tb end
  if ta == "number" or ta == "string" then return a < b end
  return tostring(a) < tostring(b)
end

-- Hollowed tables (see hollow below): object -> its entries during a slice.
local SHADOW = setmetatable({}, { __mode = "k" })

-- Content encoding for change detection: depth-capped, units by id, cycles cut.
local function enc(v, depth, seen, out, cap)
  local t = type(v)
  if t == "table" then
    v = SHADOW[v] or v
    local id = rawget(v, "ObjectId")
    if type(id) == "number" and depth > 0 then out[#out + 1] = "u" .. id; return end
    if depth >= cap or seen[v] then out[#out + 1] = "~"; return end
    seen[v] = true
    local keys = {}
    for k in next, v do keys[#keys + 1] = k end
    table.sort(keys, keyLess)
    out[#out + 1] = "{"
    for _, k in ipairs(keys) do
      enc(k, depth + 1, seen, out, cap)
      out[#out + 1] = "="
      enc(rawget(v, k), depth + 1, seen, out, cap)
      out[#out + 1] = ";"
    end
    out[#out + 1] = "}"
    seen[v] = nil
  elseif t == "string" then out[#out + 1] = ("s%d:%s"):format(#v, v)
  elseif t == "number" then out[#out + 1] = ("n%.17g"):format(v)
  elseif t == "boolean" then out[#out + 1] = v and "T" or "F"
  elseif t == "nil" then out[#out + 1] = "-"
  else out[#out + 1] = "?" .. t end
end
local function encode(v, cap)
  local out = {}
  enc(v, 0, {}, out, cap or 6)
  return table.concat(out)
end
ST.encode = encode

-- A JSON-able summary of a value for the trace (the checker tests union/max/once forms).
local function summary(v)
  local t = type(v)
  if t == "number" or t == "boolean" then return v end
  if t == "string" then return #v > 60 and (v:sub(1, 57) .. "...") or v end
  if t == "table" then
    v = SHADOW[v] or v
    local id = rawget(v, "ObjectId")
    if type(id) == "number" then return "unit#" .. id end
    local keys, n = {}, 0
    for k, x in next, v do
      n = n + 1
      if x and #keys < 60 then keys[#keys + 1] = tostring(k) end
    end
    table.sort(keys)
    return { keys = keys, n = n }
  end
  if t == "nil" then return nil end
  return "<" .. t .. ">"
end

-- ---------------------------------------------------------------- JSON

local function jsonStr(s)
  return '"' .. s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" elseif c == "\n" then return "\\n" end
    return ("\\u%04x"):format(c:byte())
  end) .. '"'
end
local function isArray(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  for i = 1, n do if t[i] == nil then return false end end
  return true, n
end
local function json(v, out)
  local t = type(v)
  if t == "nil" then out[#out + 1] = "null"
  elseif t == "boolean" then out[#out + 1] = tostring(v)
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then out[#out + 1] = "null"
    elseif v == math.floor(v) and math.abs(v) < 2 ^ 53 then out[#out + 1] = ("%d"):format(v)
    else out[#out + 1] = ("%.17g"):format(v) end
  elseif t == "string" then out[#out + 1] = jsonStr(v)
  elseif t == "table" then
    local arr, n = isArray(v)
    if arr and (n > 0 or getmetatable(v) == ST.ARRAY) then
      out[#out + 1] = "["
      for i = 1, n do if i > 1 then out[#out + 1] = "," end json(v[i], out) end
      out[#out + 1] = "]"
    elseif arr and n == 0 then out[#out + 1] = "{}"
    else
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        if i > 1 then out[#out + 1] = "," end
        out[#out + 1] = jsonStr(k) .. ":"
        json(v[k], out)
      end
      out[#out + 1] = "}"
    end
  else out[#out + 1] = jsonStr("<" .. t .. ">") end
end
ST.ARRAY = {}
local function array(t) return setmetatable(t or {}, ST.ARRAY) end
function ST.json(v)
  local out = {}
  json(v, out)
  return table.concat(out)
end

-- ---------------------------------------------------------------- state

function ST.new(host, seat)
  return {
    on = false, host = host or "authority", seat = seat, run = "", cfg = { cap = 2000 },
    actions = {}, events = {}, pos = 0, nextId = 0,
    lastWriter = {}, lastEnc = {}, extN = {}, fakeV = {}, wrapped = {}, byRef = {}, quiet = {}, emptyRun = {},
    frames = setmetatable({}, { __mode = "k" }), open = nil, childFns = setmetatable({}, { __mode = "k" }),
    eventArgs = setmetatable({}, { __mode = "k" }),
    proxies = setmetatable({}, { __mode = "k" }), reals = setmetatable({}, { __mode = "k" }),
    grain = {}, segCount = {}, truncated = {}, segment = nil,
    stats = { slices = 0, ms = 0, maxMs = 0, actions = 0, stale = 0, touchMs = {} }, names = nil,
  }
end

local function realOf(T, v) return type(v) == "table" and T.reals[v] or v end

local function sidOf(tbl, key, owner) return tbl .. "\0" .. tostring(key) .. "\0" .. tostring(owner or "") end

-- partition info of an item (SeatState.classify, the same rule as tests/lib/rw_trace.lua)
local function classify(item, segment)
  if item.kind == "effect" then
    if item.table:match("^Hero%.") then item.part, item.reach = "personal", "personal"
    else item.part, item.merge, item.reach = "world", "exclusive", segment and ("map:" .. segment) or "global" end
    return item
  end
  local key = item.key ~= "*" and item.key or nil
  local part, merge, row = classifyRow(item.table, key)
  if not part then part, merge, row = classifyRow(item.table:match("^(%a+%.[%w_]+)") or item.table, nil) end
  if part == "derived" then item.part, item.of = "derived", merge
  else item.part, item.merge = part or "world", merge end
  local home = part == "derived" and merge or item.part
  if home == "world" and not item.merge and item.part ~= "derived" then item.merge = "exclusive" end
  item.reach = row and reachOf(row) or "global"
  if home == "personal" then item.reach = "personal" end
  if item.reach == "display" then item.layer, item.reach = "display", "personal" end
  return item
end

local function ref(T, a) return T.host .. "#" .. a.id end

-- The version a key has now: its last traced writer, or ext:<n> when the
-- value (cur, encoded) is not what that writer left.
local function versionOf(T, sid, cur)
  local last = T.lastEnc[sid]
  if cur ~= nil then
    if last == nil then T.lastEnc[sid] = cur
    elseif last ~= cur then
      local n = (T.extN[sid] or 0) + 1
      T.extN[sid] = n
      T.lastWriter[sid] = "ext:" .. n
      T.lastEnc[sid] = cur
    end
  end
  return T.lastWriter[sid] or T.base or "init"
end

local function recording(T)
  local f = T.open
  return f ~= nil and not f.a.skip and coroutine.running() == f.co and f
end

local function readItem(T, f, tbl, key, cur, extra)
  local a = f.a
  local owner = extra and extra.owner
  local kind = extra and extra.kind
  if kind == nil then
    local part = classify({ table = tbl, key = key }).part
    if part == "personal" or part == "derived" then owner = a.owner end
  end
  local sid = sidOf(tbl, key, owner)
  if a.reads[sid] or a.writes[sid] then return end
  if not a.counted then a.counted = true; T.segCount[a.segment] = (T.segCount[a.segment] or 0) + 1 end
  local saw
  if extra and extra.pos then saw = "pos:" .. T.pos else saw = versionOf(T, sid, cur) end
  local item = classify({ table = tbl, key = tostring(key), kind = kind, owner = owner, saw = saw }, a.segment)
  -- a guest's read of a value from a version installed without its commit mark (D074)
  if T.uncommitted and saw == T.base then item.uncommitted = true end
  if item.part == "personal" or item.part == "derived" then item.owner = owner end
  a.reads[sid] = item
  a.order[#a.order + 1] = item
end

local function writeItem(T, f, tbl, key, oldEnc, newEnc, old, new, extra)
  local a = f.a
  local owner = extra and extra.owner
  local kind = extra and extra.kind
  if kind == nil then
    local part = classify({ table = tbl, key = tostring(key) }).part
    if part == "personal" or part == "derived" then owner = a.owner end
  end
  local sid = sidOf(tbl, key, owner)
  local item = a.writes[sid]
  if not a.counted then a.counted = true; T.segCount[a.segment] = (T.segCount[a.segment] or 0) + 1 end
  if not item then
    item = classify({ table = tbl, key = tostring(key), kind = kind, owner = owner, base = versionOf(T, sid, oldEnc), old = old }, a.segment)
    if item.part == "personal" or item.part == "derived" then item.owner = owner end
    a.writes[sid] = item
    a.order[#a.order + 1] = item
  end
  item.new = new
  f.wrote = true
  f.written[#f.written + 1] = item
  T.lastWriter[sid] = ref(T, a)
  T.lastEnc[sid] = newEnc
end

-- ---------------------------------------------------------------- proxies

-- A first-level table is traced key by key unless it is an array (a list
-- retail table.inserts into: Lua 5.2's table functions are raw, so a list is
-- never hollowed) or a unit or the room. An empty table is diffed key by key
-- but not hollowed (it could become a list): a read of it is a whole-table read.
local function keyGrain(v) return rawget(v, 1) == nil end

-- The before-image of a list (RoomHistory: encoding its rooms cost 2.5 s in
-- live run 5): its length and each element's identity (tables) or value.
-- An edit deep inside an old element is not seen (a documented blind spot).
local function encodeList(v)
  v = SHADOW[v] or v
  local out = { "L" }
  for i = 1, #v do
    local x = rawget(v, i)
    out[#out + 1] = type(x) == "table" and tostring(x) or encode(x)
  end
  return table.concat(out, ";")
end
local function wholeImage(v)
  if type(v) == "table" and rawget(SHADOW[v] or v, 1) ~= nil then return encodeList(v) end
  return encode(v, 3)
end
local function proxiable(v) return rawget(v, 1) == nil and next(v) ~= nil and getmetatable(v) == nil end

-- Hollowing (live run 3: proxies are other objects, and H2T code that kept
-- g.CurrentRun from inside a slice compared it with the real run later and
-- retired seat 2's binding). While a slice is open a traced table keeps its
-- identity: its entries move to a shadow store and a metatable on the same
-- object records every access; the slice's close puts the entries back
-- (entries rawset meanwhile win). Tables that have a metatable are not
-- hollowed. raw(obj, k) reads an entry whether or not obj is hollowed.
local function raw(obj, k)
  local store = SHADOW[obj]
  if store then return store[k] end
  return rawget(obj, k)
end

local function hollow(f, obj, mt)
  if SHADOW[obj] or getmetatable(obj) ~= nil then return false end
  local store, keys = {}, {}
  for k, v in next, obj do store[k] = v; keys[#keys + 1] = k end
  for i = 1, #keys do rawset(obj, keys[i], nil) end
  SHADOW[obj] = store
  setmetatable(obj, mt)
  f.hollowed[#f.hollowed + 1] = obj
  return true
end

local function refill(obj)
  local store = SHADOW[obj]
  if not store then return end
  setmetatable(obj, nil)
  SHADOW[obj] = nil
  local direct = {}
  for k, v in next, obj do direct[k] = v end -- rawset during the slice
  for k, v in next, store do rawset(obj, k, v) end
  for k, v in next, direct do rawset(obj, k, v) end
end

-- The snapshot of top-level key `k` of root `root` (first touch in the slice).
-- Key-grain tables are copied lazily: their key set now, and an entry's
-- encoding when the slice first reads or writes it (entryBefore); a whole
-- (*) table or a scalar is encoded at once (tables to depth 3).
local function touch(T, f, rootName, root, k)
  local tbl = rootName .. "." .. tostring(k)
  local snap = f.touched[tbl]
  if snap then return snap, tbl end
  if rootName == "CurrentRun" and k == "Hero" then return nil, tbl end
  local v = raw(root, k)
  local t0 = os.clock()
  snap = { root = root, key = k, value = v, rootName = rootName }
  if type(v) == "table" then
    local grain = T.grain[tbl]
    if grain == nil then
      local unit = type(raw(v, "ObjectId")) == "number"
      grain = (not unit and not (rootName == "CurrentRun" and k == "CurrentRoom") and keyGrain(SHADOW[v] or v)) and "key" or "*"
      T.grain[tbl] = grain
    end
    snap.grain = grain
    if grain == "key" then
      snap.enc, snap.sum, snap.keys = {}, {}, {}
      for ek in next, (SHADOW[v] or v) do snap.keys[ek] = true end
    else
      snap.enc, snap.sum = wholeImage(v), summary(v)
    end
  else
    snap.grain = "scalar"
    snap.enc, snap.sum = encode(v), summary(v)
  end
  f.touched[tbl] = snap
  f.touchOrder[#f.touchOrder + 1] = tbl
  local cost = T.stats.touchMs
  cost[tbl] = (cost[tbl] or 0) + (os.clock() - t0) * 1000
  -- every later slice of the action copies it too: the action may keep a
  -- reference to it across its waits (a local, a table argument)
  local pins = f.a.pins
  if snap.grain ~= "key" and not pins[tbl] then pins[tbl] = true; pins[#pins + 1] = { rootName, root, k } end
  return snap, tbl
end

-- The before-image of entry `k` of a key-grain snapshot (once per slice).
-- A table entry is pinned: later slices of the action copy it again.
local function entryBefore(T, f, snap, tbl, k)
  local e = snap.enc[k]
  if e ~= nil then return e end
  local v = type(snap.value) == "table" and raw(snap.value, k) or nil
  e = encode(v)
  snap.enc[k], snap.sum[k] = e, summary(v)
  if type(v) == "table" then
    local id = tbl .. "\0" .. tostring(k)
    local pins = f.a.pins
    if not pins[id] then pins[id] = true; pins[#pins + 1] = { snap.rootName, snap.root, snap.key, k } end
  end
  return e
end

-- A first-level hash table GameState.X / CurrentRun.X (top = X of root),
-- hollowed for the rest of the slice: key-level reads.
local function attachFirstLevel(T, f, v, tbl, rootName, root, top)
  local store
  local function snapOf(g)
    local snap = touch(T, g, rootName, root, top)
    if snap and snap.grain == "key" and snap.value == v then return snap end
  end
  local mt = {
    __index = function(_, k)
      local val = store[k]
      local g = recording(T)
      if g then
        local snap = snapOf(g)
        readItem(T, g, tbl, k, snap and entryBefore(T, g, snap, tbl, k) or encode(val))
      end
      return val
    end,
    __newindex = function(_, k, val)
      local g = recording(T)
      if g then
        local snap = snapOf(g)
        if snap then entryBefore(T, g, snap, tbl, k) end
      end
      store[k] = val
    end,
    __pairs = function()
      local g = recording(T)
      if g then readItem(T, g, tbl, "*", nil, { pos = true }) end
      return next, store, nil
    end,
    __ipairs = function() return ipairs(store) end,
    __len = function() return #store end,
  }
  if hollow(f, v, mt) then store = SHADOW[v] end
  return store ~= nil
end

-- GameState / CurrentRun during a slice.
local function attachRoot(T, f, root, rootName)
  local store
  local mt = {
    __index = function(_, k)
      local v = store[k]
      local g = recording(T)
      if not g then return v end
      local snap, tbl = touch(T, g, rootName, root, k)
      if not snap then return v end -- CurrentRun.Hero: the unit's effects are hollowed on their own
      if snap.grain == "key" and type(v) == "table" and snap.value == v then
        if not (SHADOW[v] or (proxiable(v) and attachFirstLevel(T, f, v, tbl, rootName, root, k))) then
          readItem(T, g, tbl, "*", nil, { pos = true })
        end
        return v
      end
      readItem(T, g, tbl, "*", snap.value == v and type(snap.enc) == "string" and snap.enc or wholeImage(v))
      return v
    end,
    __newindex = function(_, k, v)
      local g = recording(T)
      if g then touch(T, g, rootName, root, k) end
      store[k] = v
    end,
    __pairs = function()
      local g = recording(T)
      if g then g.a.partial.iterRoot = true end
      return next, store, nil
    end,
    __len = function() return #store end,
  }
  if hollow(f, root, mt) then store = SHADOW[root] end
end

-- ActiveEffects of a unit: key-level reads and writes (effect keys).
local function attachEffects(T, f, ae, tbl, owner)
  local store
  local mt = {
    __index = function(_, k)
      local v = store[k]
      local g = recording(T)
      if g then readItem(T, g, tbl, k, encode(v), { kind = "effect", owner = owner }) end
      return v
    end,
    __newindex = function(_, k, v)
      local g = recording(T)
      local old = store[k]
      store[k] = v
      if g then
        local oe, ne = encode(old), encode(v)
        if oe ~= ne then writeItem(T, g, tbl, k, oe, ne, summary(old), summary(v), { kind = "effect", owner = owner }) end
      end
    end,
    __pairs = function()
      local g = recording(T)
      if g then readItem(T, g, tbl, "*", nil, { kind = "effect", owner = owner, pos = true }) end
      return next, store, nil
    end,
    __len = function() return #store end,
  }
  if hollow(f, ae, mt) then store = SHADOW[ae] end
end

-- ---------------------------------------------------------------- slices

local function units(T)
  local g, out = rom.game, {}
  local s = T.game and T.game.seatContext
  if s then
    if type(s.stock) == "table" then out[#out + 1] = { s.stock, "Hero.ActiveEffects", s.stockSeat } end
    for hero, seat in pairs(s.seatOf or {}) do
      if hero ~= s.stock then out[#out + 1] = { hero, "Hero.ActiveEffects", seat } end
    end
  elseif T.host ~= "authority" then
    -- a guest: its own local hero
    local run = rawget(g, "CurrentRun")
    local hero = type(run) == "table" and raw(run, "Hero") or nil
    if type(hero) == "table" then out[#out + 1] = { hero, "Hero.ActiveEffects", T.seat } end
  end
  for id, unit in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(unit) == "table" then
      out[#out + 1] = { unit, ("Unit.%s#%s.ActiveEffects"):format(tostring(rawget(unit, "Name")), tostring(id)), nil }
    end
  end
  return out
end

local rawNext = next
local function install(T, f)
  local g = rom.game
  if not T.nextInstalled then T.savedNext, T.nextInstalled = rawget(g, "next"), true end
  for _, rootName in ipairs({ "GameState", "CurrentRun" }) do
    local root = g[rootName]
    if type(root) == "table" then attachRoot(T, f, root, rootName) end
  end
  for _, u in ipairs(units(T)) do
    local ae = rawget(u[1], "ActiveEffects")
    if type(ae) == "table" then attachEffects(T, f, ae, u[2], u[3]) end
  end
  -- retail's next (IsEmpty, DeepCopyTable) over a hollowed table walks its store
  g.next = function(t, k)
    local store = SHADOW[t]
    if not store then return rawNext(t, k) end
    if k == nil then
      local mt = getmetatable(t)
      if mt and mt.__pairs then mt.__pairs() end
    end
    return rawNext(store, k)
  end
end

local function uninstall(T, f)
  local g = rom.game
  local list = f and f.hollowed or {}
  for i = #list, 1, -1 do refill(list[i]) end
  if f then f.hollowed = {} end
  -- live run 4: a second uninstall (serialtrace off after the slice closed) set next to nil
  if T.nextInstalled then g.next, T.savedNext, T.nextInstalled = T.savedNext, nil, false end
end

local function dropSlice(T)
  -- a slice left open (never expected): the tables refilled, nothing recorded, counted
  local f = T.open
  T.open = nil
  T.stats.stale = (T.stats.stale or 0) + 1
  uninstall(T, f)
end

local function openSlice(T, f)
  -- live run 5: a thread of an action that started after `off` opened a slice no
  -- wait hook closed, GameState stayed hollowed and the next reset never got ready
  if not T.hooked then return end
  -- test tooling never stops the game thread: a stale slice is dropped and counted
  if T.open ~= nil then dropSlice(T) end
  f.t0 = os.clock()
  f.touched, f.touchOrder, f.written, f.wrote, f.hollowed = {}, {}, {}, false, {}
  T.open = f
  if f.a.skip then return end
  install(T, f)
  local pins = f.a.pins
  for i = 1, #pins do
    local pin = pins[i]
    local snap, tbl = touch(T, f, pin[1], pin[2], pin[3])
    if pin[4] ~= nil and snap and snap.grain == "key" then entryBefore(T, f, snap, tbl, pin[4]) end
  end
end

local function closeSlice(T, f)
  if T.open ~= f then return end
  T.open = nil
  if f.a.skip then return end
  uninstall(T, f)
  -- writes: the touched keys, compared with their first-touch copies
  for _, tbl in ipairs(f.touchOrder) do
    local snap = f.touched[tbl]
    local now = snap.root[snap.key]
    if snap.grain == "key" then
      local nilEnc = encode(nil)
      local nowT = type(now) == "table" and now or {}
      if now ~= snap.value and type(snap.value) == "table" then
        -- the table itself was replaced: every old entry is compared
        for k in next, snap.value do entryBefore(T, f, snap, tbl, k) end
      end
      -- entries the slice read or wrote (or holds), and entries added or removed
      for k, oe in pairs(snap.enc) do
        local e = encode(nowT[k])
        if oe ~= e then writeItem(T, f, tbl, k, oe, e, snap.sum[k], summary(nowT[k])) end
      end
      for k, v in next, nowT do
        if snap.enc[k] == nil and not snap.keys[k] then writeItem(T, f, tbl, k, nilEnc, encode(v), nil, summary(v)) end
      end
      for k in pairs(snap.keys) do
        if snap.enc[k] == nil and nowT[k] == nil then writeItem(T, f, tbl, k, "?", nilEnc, "<removed>", nil) end
      end
    else
      local e = wholeImage(now)
      local oe = type(snap.enc) == "string" and snap.enc or wholeImage(snap.value)
      if e ~= oe then writeItem(T, f, tbl, "*", oe, e, type(snap.enc) == "string" and snap.sum or summary(snap.value), summary(now)) end
    end
  end
  if f.lateTouch then f.a.partial.args = true end
  if f.wrote then
    T.pos = T.pos + 1
    for _, item in ipairs(f.written) do item.pos = item.pos or T.pos end
    f.a.pos = T.pos
  end
  -- a long-lived task (an AI or follower loop) is recorded for its first
  -- cfg.slices slices only: its later reads and writes are a blind spot
  local a = f.a
  a.nslices = (a.nslices or 0) + 1
  if a.nslices >= (T.cfg.slices or 100) then
    a.skip, a.partial.long = true, true
    T.stats.long = (T.stats.long or 0) + 1
  end
  local ms = (os.clock() - f.t0) * 1000
  local st = T.stats
  st.slices, st.ms = st.slices + 1, st.ms + ms
  if ms > st.maxMs then st.maxMs = ms end
end

-- ---------------------------------------------------------------- actions

local function nameOf(T, fn)
  if not T.names then
    local g, names = rom.game, {}
    for k, v in pairs(g) do if type(v) == "function" and type(k) == "string" then names[v] = k end end
    local reg = T.game and T.game.Hooks and T.game:Hooks()
    if reg then
      for k in pairs(names) do
        local name = names[k]
        local orig = Hooks.original(reg, g, name)
        if orig and not names[orig] then names[orig] = name end
      end
    end
    T.names = names
  end
  local n = T.names[fn] or (T.wrapperNames and T.wrapperNames[fn])
  if n then return n end
  -- an H2T wrapper closure (ThreadInSeatContext's park hold, ...): the named
  -- function it calls, from its upvalues
  if type(fn) == "function" and debug.getupvalue then
    for i = 1, 12 do
      local name, v = debug.getupvalue(fn, i)
      if not name then break end
      local inner = type(v) == "function" and (T.names[v] or (T.wrapperNames and T.wrapperNames[v]))
      if inner then return inner end
    end
  end
  if type(fn) ~= "function" then return "<" .. type(fn) .. ">" end
  local info = debug.getinfo(fn, "S")
  return info and ((info.short_src or "?"):match("([^/\\]+)$") or "?") .. ":" .. tostring(info.linedefined) or "?"
end

-- The segment (D072): the map this process is on (the Crossroads map in the
-- hub, else the night's room).
local function roomName(T)
  local g = rom.game
  local hub = rawget(g, "CurrentHubRoom")
  if type(hub) == "table" and raw(hub, "Name") then return raw(hub, "Name") end
  -- a guest loading its local Crossroads: the committed state's map (CurrentHubRoom
  -- comes with the load; live hub run 1 put the load in the night's room)
  local st = T and T.hub
  if st and st.ready and st.ready.head and st.ready.head.map and st.mode == "local" then return st.ready.head.map end
  local run = rawget(g, "CurrentRun")
  local room = type(run) == "table" and raw(run, "CurrentRoom")
  return type(room) == "table" and raw(room, "Name") or "none"
end

-- Index of the entries of GameState/CurrentRun (two levels), for table arguments.
local function argIndex(T)
  local g, idx = rom.game, {}
  for _, rootName in ipairs({ "GameState", "CurrentRun" }) do
    local root = rawget(g, rootName)
    if type(root) == "table" then
      for k, v in next, (SHADOW[root] or root) do
        if type(v) == "table" and not (rootName == "CurrentRun" and k == "Hero") then
          idx[v] = { rootName, k, nil, root }
          if type(rawget(v, "ObjectId")) ~= "number" then
            for k2, v2 in next, (SHADOW[v] or v) do if type(v2) == "table" then idx[v2] = idx[v2] or { rootName, k, k2, root } end end
          end
        end
      end
    end
  end
  return idx
end

local function scanArgs(T, f, args, n)
  local idx
  local s = T.game and T.game.seatContext
  for i = 1, n do
    local v = realOf(T, args[i])
    if type(v) == "table" and v ~= rom.game then
      idx = idx or argIndex(T)
      local at = idx[v]
      local id = rawget(v, "ObjectId")
      if at then
        -- an entry of GameState/CurrentRun (a garden plot is a map object with an
        -- ObjectId and its GameState.GardenPlots entry at once; live hub run 2)
        local rootName, k, k2, root = at[1], at[2], at[3], at[4]
        local snap, tbl = touch(T, f, rootName, root, k)
        if snap and snap.grain == "key" and k2 ~= nil then readItem(T, f, tbl, k2, entryBefore(T, f, snap, tbl, k2))
        elseif snap and snap.grain == "key" then readItem(T, f, tbl, "*", nil, { pos = true })
        elseif snap then readItem(T, f, tbl, "*", snap.enc) end
      elseif type(id) == "number" then
        -- another seat's hero or an enemy: its fields other than ActiveEffects are not traced
        local own = s and (s.seatOf and s.seatOf[v] or (v == s.stock and s.stockSeat))
        local enemies = rom.game.ActiveEnemies
        if (own ~= nil and own ~= f.a.seat) or (type(enemies) == "table" and enemies[id] == v) then f.a.partial.unit = true end
      elseif T.eventArgs[v] then
        T.stats.eventArgs = (T.stats.eventArgs or 0) + 1
      elseif next(v) ~= nil then
        -- not state of the partition, or state reached by a path we do not trace: a write
        -- into it by the action's end makes the action's sets incomplete (static data never changes)
        local snaps = f.a.argSnaps
        if not snaps then snaps = {}; f.a.argSnaps = snaps end
        snaps[#snaps + 1] = { v, encode(v) }
      end
    end
  end
end

local function beginAction(T, fn, seat, where)
  local seg = roomName(T)
  if T.segment ~= seg then
    if T.segment ~= nil then
      T.events[#T.events + 1] = { ev = "barrier", name = "RoomEnd:" .. T.segment, label = "换房（房间结束同步点）",
        desc = ("权威换房：%s → %s（D067 战斗房结束是同步点）"):format(T.segment, seg), segments = array({ T.segment, seg }), pos = T.pos }
    end
    T.segment = seg
  end
  T.nextId = T.nextId + 1
  local name = nameOf(T, fn)
  local a = { id = T.nextId, name = name, seat = seat, segment = seg, where = where, reads = {}, writes = {}, order = {}, partial = {},
    pins = {} }
  local cfg = T.cfg
  if not T.on or (cfg.include and not name:match(cfg.include)) or (cfg.exclude and name:match(cfg.exclude)) then
    a.skip = true
  elseif T.quiet[name] then
    -- a function whose last QUIET actions touched nothing (OnSpawn on a map load:
    -- thousands; live hub run 2 stalled guest 1): no more slices for it
    a.skip = true
    T.stats.quiet = (T.stats.quiet or 0) + 1
  elseif (T.segCount[seg] or 0) >= cfg.cap or #T.actions >= 50000 then
    a.skip = true
    T.truncated[seg] = (T.truncated[seg] or 0) + 1
  else
    -- the cap counts the actions that read or write something (counted in
    -- readItem/writeItem): a guest's per-frame tasks that touch nothing (live
    -- hub run 1: 2010 of them) neither take the room of real actions nor
    -- appear in the dump
    T.actions[#T.actions + 1] = a
    T.byRef[ref(T, a)] = a
    T.stats.actions = T.stats.actions + 1
  end
  return a
end

-- The seat whose personal partition GameState holds now (inside the action's context).
local function personalOwner(T, seat)
  if T.host ~= "authority" then return T.seat end
  local s = T.game and T.game.seatContext
  local P = s and s.personal
  if P and P.attached then return P.owner end
  return seat
end

local function pushFrame(T, f)
  local stack = T.frames[f.co]
  if not stack then stack = {}; T.frames[f.co] = stack end
  stack[#stack + 1] = f
end
local function popFrame(T, f)
  local stack = T.frames[f.co]
  if stack and stack[#stack] == f then stack[#stack] = nil end
  if stack and #stack == 0 then T.frames[f.co] = nil end
end

local function runAction(T, a, fn, ...)
  local f = { a = a, co = coroutine.running() }
  pushFrame(T, f)
  if a.owner == nil then a.owner = personalOwner(T, a.seat) end
  openSlice(T, f)
  if not a.skip then
    local n = select("#", ...)
    local ok, err = pcall(scanArgs, T, f, { ... }, n)
    if not ok then a.partial.scan = tostring(err) end
  end
  local results = table.pack(pcall(fn, ...))
  closeSlice(T, f)
  popFrame(T, f)
  if not a.skip and a.name then
    if a.counted or next(a.partial) ~= nil then T.emptyRun[a.name] = 0
    else
      local n = (T.emptyRun[a.name] or 0) + 1
      T.emptyRun[a.name] = n
      if n >= ST.QUIET then T.quiet[a.name] = true end
    end
  end
  for _, snap in ipairs(a.argSnaps or {}) do
    if encode(snap[1]) ~= snap[2] then a.partial.args = true end
  end
  a.argSnaps = nil
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- ---------------------------------------------------------------- hooks

local function isThread(T, f)
  local g = rom.game
  if f == g.thread then return true end
  local reg = T.game and T.game:Hooks()
  return reg ~= nil and f == Hooks.original(reg, g, "thread")
end

local function scopedHook(T, orig)
  return function(s, run, hero, f, ...)
    if not T.on then return orig(s, run, hero, f, ...) end
    run, hero = realOf(T, run), realOf(T, hero)
    local outer = T.open
    if outer then closeSlice(T, outer) end
    local seat = s and s.seatOf and (s.seatOf[hero] or (hero == s.stock and s.stockSeat)) or nil
    -- the caller: the first Lua frame outside the scope machinery (callers often pcall it)
    local where = ""
    for level = 2, 8 do
      local info = debug.getinfo(level, "Sl")
      if not info then break end
      local file = (info.short_src or "?"):match("([^/\\]+)$") or "?"
      if info.what ~= "C" and file ~= "serialtrace.lua" and file ~= "seat_context.lua" then
        where = file .. ":" .. tostring(info.currentline)
        break
      end
    end
    local results
    if isThread(T, f) and type((...)) == "function" then
      local fn = (...)
      local a = beginAction(T, fn, seat, where)
      local wrapped = function(...) return runAction(T, a, fn, ...) end
      T.childFns[wrapped] = true
      results = table.pack(pcall(orig, s, run, hero, f, wrapped, select(2, ...)))
    else
      local a = beginAction(T, f, seat, where)
      -- retail Damage(victim, triggerArgs): its args are the hit's parameters
      if a.name == "Damage" and type((select(2, ...))) == "table" then T.eventArgs[(select(2, ...))] = true end
      results = table.pack(pcall(orig, s, run, hero, function(...) return runAction(T, a, f, ...) end, ...))
    end
    if outer then openSlice(T, outer) end
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
end

local function waitHook(T)
  return function(nextFn, ...)
    local f = T.open
    -- also while paused: an action that began before the pause still closes its slice here
    if not (f and f.co == coroutine.running()) then return nextFn(...) end
    closeSlice(T, f)
    local results = table.pack(nextFn(...))
    openSlice(T, f)
    return table.unpack(results, 1, results.n)
  end
end

-- Task actions: a retail task (engine trigger or thread) that starts in a
-- seat's context (the seat context switched CurrentRun.Hero at resume) is an
-- action of that seat. Threads started inside an action and the thread of a
-- traced seat scope are that action's already (T.childFns).
local function resumeHook(T, orig)
  return function(s, g, original, fromDispatch, co, threads, func, ...)
    -- An engine trigger's argument (triggerArgs) is the event's parameters, made
    -- for this event: written by its handlers (OnUnitCollision sets AttackerName),
    -- passed on to their threads, never state (serialcheck lead review 2).
    if fromDispatch and type((...)) == "table" then T.eventArgs[(...)] = true end
    if not T.on or type(func) ~= "function" or T.cfg.tasks == false or T.childFns[func] then
      return orig(s, g, original, fromDispatch, co, threads, func, ...)
    end
    local fn = func
    local wrapped = function(...)
      local run = realOf(T, rom.game.CurrentRun)
      local hero = type(run) == "table" and run.Hero or nil
      local seat = s.seatOf and (s.seatOf[hero] or (hero == s.stock and s.stockSeat)) or nil
      if seat == nil or T.open ~= nil or not T.on then return fn(...) end
      local a = beginAction(T, fn, seat, fromDispatch and "task:trigger" or "task:thread")
      a.task = true
      return runAction(T, a, fn, ...)
    end
    T.childFns[wrapped] = true
    local outer = T.open
    if outer then closeSlice(T, outer) end
    local results = table.pack(pcall(orig, s, g, original, fromDispatch, co, threads, wrapped, ...))
    if outer then openSlice(T, outer) end
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
end

local function threadHook(T)
  return function(nextFn, fn, ...)
    local parent = T.open
    if not (parent and parent.co == coroutine.running()) or type(fn) ~= "function" then return nextFn(fn, ...) end
    local a = parent.a
    closeSlice(T, parent)
    local child = function(...)
      local f = { a = a, co = coroutine.running() }
      pushFrame(T, f)
      openSlice(T, f)
      local results = table.pack(pcall(fn, ...))
      closeSlice(T, f)
      popFrame(T, f)
      if not results[1] then error(results[2], 0) end
      return table.unpack(results, 2, results.n)
    end
    T.childFns[child] = true
    local results = table.pack(pcall(nextFn, child, ...))
    openSlice(T, parent)
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
end

-- H2T's own bookkeeping modules compare g.GameState / g.CurrentRun by identity
-- (Personal.attach, the field switch) and walk tables with raw next: while one
-- of their functions runs inside an action the slice is paused (closed and
-- reopened), so they always see the real tables. Their writes are H2T's, not
-- the action's retail writes.
local PAUSED = { { "SeatState", SeatState }, { "Personal", Personal }, { "Fields", Fields }, { "SeatContext", SeatContext } }
local function pauseModules(T)
  T.pausedFns = {}
  for _, m in ipairs(PAUSED) do
    local module = m[2]
    for name, fn in pairs(module) do
      if type(fn) == "function" and not (module == SeatContext and (name == "scoped" or name == "onResume")) then
        T.pausedFns[#T.pausedFns + 1] = { module, name, fn }
        T.wrapperNames = T.wrapperNames or {}
        local wrapper
        wrapper = function(...)
          local f = T.open
          if not (f and f.co == coroutine.running()) then return fn(...) end
          closeSlice(T, f)
          local results = table.pack(pcall(fn, ...))
          openSlice(T, f)
          if not results[1] then error(results[2], 0) end
          return table.unpack(results, 2, results.n)
        end
        module[name] = wrapper
        T.wrapperNames[wrapper] = m[1] .. "." .. name
        T.wrapperNames[fn] = m[1] .. "." .. name
      end
    end
  end
end
local function unpauseModules(T)
  for _, e in ipairs(T.pausedFns or {}) do e[1][e[2]] = e[3] end
  T.pausedFns = nil
end

-- ---------------------------------------------------------------- hub (D068/D074, docs/research/hub-local.md)

local function lazy(path)
  local ok, m = pcall(import, path)
  return ok and m or nil
end
local HubLocal, ClientUplink, HubClaim, Stream, Messages =
  lazy("client/hub_local.lua"), lazy("client/seat_uplink.lua"), lazy("hack/hub_claim.lua"),
  lazy("authority/hub_stream.lua"), lazy("protocol/messages.lua")
local MERGE_OF = { add = "sum", max = "max", union = "union", once = "once" }

-- Replaces module[name] by wrap(orig) until restore (kept in T.wrapped).
local function wrapField(T, module, name, wrap)
  if type(module) ~= "table" or type(module[name]) ~= "function" then return end
  local orig = module[name]
  module[name] = wrap(orig)
  T.wrapped[#T.wrapped + 1] = { module, name, orig }
end
local function restoreFields(T)
  for i = #(T.wrapped or {}), 1, -1 do
    local w = T.wrapped[i]
    w[1][w[2]] = w[3]
  end
  T.wrapped = {}
end

-- An action recorded directly (no slice): a batch of ops applied or sent.
local function opAction(T, name, seat, where, ops, opts)
  if not (T.on and T.hooked) then return nil end
  T.nextId = T.nextId + 1
  local seg = T.segment or "none"
  local a = { id = T.nextId, name = name, seat = seat, segment = seg, where = where, reads = {}, writes = {}, order = {},
    partial = {}, pins = {}, owner = seat, commit = opts and opts.commit }
  if (T.segCount[seg] or 0) >= T.cfg.cap then
    T.truncated[seg] = (T.truncated[seg] or 0) + 1
    return nil
  end
  T.segCount[seg] = (T.segCount[seg] or 0) + 1
  T.actions[#T.actions + 1] = a
  T.stats.actions = T.stats.actions + 1
  local pos = opts and opts.pos
  for _, op in ipairs(ops or {}) do
    local path = op.path or {}
    local tbl = tostring(path[1]) .. "." .. tostring(path[2])
    local key = path[3] ~= nil and tostring(path[3]) or "*"
    local merge = MERGE_OF[op.op]
    local item = classify({ table = tbl, key = key }, seg)
    if merge then item.part, item.merge, item.reach = "world", merge, item.reach == "personal" and "global" or item.reach end
    local accepted = merge ~= nil or item.part == "personal" or item.part == "derived" or not (opts and opts.onlyAccepted)
    if accepted then
      local owner = (item.part == "personal" or item.part == "derived") and seat or nil
      local sid = sidOf(tbl, key, owner)
      if not a.writes[sid] then
        item.owner, item.base, item.pos = owner, T.lastWriter[sid] or T.base or "init", pos
        item.new = op.op == "del" and nil or summary(op.value)
        a.writes[sid] = item
        a.order[#a.order + 1] = item
        if opts and opts.advance then T.lastWriter[sid] = ref(T, a) end
      end
    end
  end
  if pos then a.pos = pos end
  return a
end

-- Authority: the claim judge (read of the plot, in arrival order), the
-- uplink's reduction (the seat's personal ops and commutative increments),
-- each stream version and commit of a seat (publish: version -> position),
-- the merge sync point (barrier).
local function hookHubAuthority(T)
  local game = T.game
  for kind, def in pairs(HubClaim and HubClaim.KINDS or {}) do
    wrapField(T, def, "judge", function(orig)
      return function(g, target, arg)
        if not (T.on and T.hooked) then return orig(g, target, arg) end
        local head = game:HubClaimState().queue[1]
        local a = beginAction(T, orig, head and head.seat, "hubClaim")
        a.name = "HubClaim.judge:" .. kind
        local outer = T.open
        if outer then closeSlice(T, outer) end
        local results = table.pack(pcall(runAction, T, a, orig, g, target, arg))
        if outer then openSlice(T, outer) end
        if not results[1] then error(results[2], 0) end
        return table.unpack(results, 2, results.n)
      end
    end)
  end
  wrapField(T, game, "SeatUplinkMessage", function(orig)
    return function(self, seat, msg, ...)
      if not (T.on and T.hooked) or type(msg) ~= "table" or msg.t ~= "seatCommit" then return orig(self, seat, msg, ...) end
      local p = self:SeatUplink(seat)
      local ops = SeatState.assemble(p.parts[msg.v] or {})
      local before = p.v
      local results = table.pack(orig(self, seat, msg, ...))
      if p.v ~= before and type(ops) == "table" then
        T.pos = T.pos + 1
        opAction(T, "Uplink.apply", seat, "seat_uplink.lua", ops, { pos = T.pos, advance = true, onlyAccepted = true })
        T.events[#T.events + 1] = { ev = "uplink", seat = seat, v = msg.v, pos = T.pos }
      end
      return table.unpack(results, 1, results.n)
    end
  end)
  local function seatOfStream(st)
    for seat, e in pairs(game.HubLocalState and game:HubLocalState().streams or {}) do
      if e.stream == st then return seat end
    end
  end
  wrapField(T, Stream, "close", function(orig)
    return function(st, ...)
      local v = orig(st, ...)
      if T.on and T.hooked and v then
        T.events[#T.events + 1] = { ev = "publish", seat = seatOfStream(st), v = v, pos = T.pos, committed = false }
      end
      return v
    end
  end)
  wrapField(T, Stream, "commitNow", function(orig)
    return function(st, ...)
      local results = table.pack(orig(st, ...))
      if T.on and T.hooked and st.v then
        T.events[#T.events + 1] = { ev = "publish", seat = seatOfStream(st), v = st.v, pos = T.pos, committed = true }
      end
      return table.unpack(results, 1, results.n)
    end
  end)
  wrapField(T, game, "SeatSend", function(orig)
    return function(self, seat, msg, ...)
      if T.on and T.hooked and type(msg) == "table" and msg.t == "hubMergeDone" then
        T.merges = T.merges or {}
        if not T.merges[msg.id] then
          T.merges[msg.id] = true
          local _, map = self:HubMode()
          T.events[#T.events + 1] = { ev = "barrier", name = "HubMerge#" .. tostring(msg.id), label = "汇合同步点",
            desc = ("权威汇合 %s（D072）：参与席的个人与可交换增量归约后提交版本 %s"):format(tostring(map), tostring(msg.v)),
            segments = array({ tostring(map or T.segment or "none") }), pos = T.pos }
        end
      end
      return orig(self, seat, msg, ...)
    end
  end)
end

-- Guest: every retail task that starts while the Crossroads is local is an
-- action of this seat; a committed version installed (install, reinstall,
-- mirror) is the base of the reads that follow ("ver:<seat>:<v>"); each
-- uplink batch is an action whose writes are the ops it sends, committed at
-- the authority's reduction ("upl:<seat>:<v>"), and the task actions since the
-- previous batch are committed with it.
local function guestLocal(T) return T.hub ~= nil and T.hub.mode == "local" end

local function guestResumeHook(T)
  return function(nextFn, co, threads, func, ...)
    if not (T.on and T.hooked) or type(func) ~= "function" or T.childFns[func] or not guestLocal(T) then
      return nextFn(co, threads, func, ...)
    end
    local fn = func
    local wrapped = function(...)
      if T.open ~= nil or not T.on then return fn(...) end
      local a = beginAction(T, fn, T.seat, "task:guest")
      a.task = true
      return runAction(T, a, fn, ...)
    end
    T.childFns[wrapped] = true
    local outer = T.open
    if outer then closeSlice(T, outer) end
    local results = table.pack(pcall(nextFn, co, threads, wrapped, ...))
    if outer then openSlice(T, outer) end
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
end

local function hookHubGuest(T)
  for _, name in ipairs({ "install", "reinstall", "mirror" }) do
    wrapField(T, HubLocal, name, function(orig)
      return function(st, ...)
        local ready = st.ready
        local results = table.pack(orig(st, ...))
        if T.on and T.hooked and ready and st == T.hub then
          T.base = ("ver:%d:%d"):format(T.seat, ready.id)
          -- local writes not sent up yet stay this seat's own (HubLocal.reinstall rebases
          -- them onto the installed state): their writers are kept
          local keep = {}
          for sid, r in pairs(T.lastWriter) do
            local la = T.byRef[r]
            if la and la.commit == nil then keep[sid] = r end
          end
          T.lastWriter, T.lastEnc, T.extN = keep, {}, {}
          T.uncommitted = T.fakeV[ready.id] == true
          T.events[#T.events + 1] = { ev = "install", kind = name, v = ready.id, part = ready.head and ready.head.part,
            committed = not T.uncommitted, after = #T.actions }
        end
        return table.unpack(results, 1, results.n)
      end
    end)
  end
  wrapField(T, ClientUplink, "send", function(orig)
    return function(up, ops, send, owner, ...)
      local results = table.pack(orig(up, ops, send, owner, ...))
      local v = type(up) == "table" and up.inflight and up.inflight.v
      if T.on and T.hooked and v then
        local commit = ("upl:%d:%d"):format(T.seat, v)
        for i = T.uplinkFrom or 1, #T.actions do
          local a = T.actions[i]
          if a.commit == nil and next(a.writes) ~= nil then a.commit = commit end
        end
        opAction(T, "Uplink.send", T.seat, "hub_local.lua uplinkStep", ops, { commit = commit })
        T.uplinkFrom = #T.actions + 1
        T.events[#T.events + 1] = { ev = "uplinkSend", v = v, ops = #ops }
      end
      return table.unpack(results, 1, results.n)
    end
  end)
  -- fault commit: a complete streamed version is installed without waiting for
  -- its commit mark (the commit check off; D074 deliberate violation)
  wrapField(T, HubLocal, "receive", function(orig)
    return function(st, msg, now, ...)
      local results = table.pack(orig(st, msg, now, ...))
      if T.faultCommit and st == T.hub and st.mode == "local" and not st.open and not st.pendingCommit
          and (st.stagedV or 0) > (st.ready and st.ready.id or 0) and Messages and Stream then
        local digests = {}
        for name, text in pairs(st.staged) do digests[name] = Stream.hash(text) end
        local map = st.ready and st.ready.head and st.ready.head.map
        T.fakeV[st.stagedV] = true
        orig(st, Messages.hubCommit(st.stagedV, Stream.versionDigest(digests), "reinstall", map, nil, nil, "world"), now)
        T.stats.fakeCommits = (T.stats.fakeCommits or 0) + 1
      end
      return table.unpack(results, 1, results.n)
    end
  end)
end

-- fault claims: a harvest is not sent as a claim; the guest runs retail's
-- UseGardenPlot itself (an exclusive world write without the request, D069-2)
local function setClaimsFault(T, on)
  local gs = ST.gateState
  if not gs then return false, "no gate state" end
  if on and not T.claimsOrig then
    T.claimsOrig = gs.hubClaim or false
    gs.hubClaim = function(kind, target, ...)
      if kind ~= "harvest" then return T.claimsOrig and T.claimsOrig(kind, target, ...) end
      local g = rom.game
      local plots = g.GameState and g.GameState.GardenPlots
      local plot = type(plots) == "table" and plots[target]
      if type(plot) ~= "table" then return nil, "no plot " .. tostring(target) end
      local Gate = lazy("hack/guest_gate.lua")
      local fn = Gate and Gate.original and Gate.original(gs, g, "UseGardenPlot")
      if type(fn) ~= "function" then return nil, "no retail UseGardenPlot" end
      local hero = g.CurrentRun and g.CurrentRun.Hero
      if type(g.SessionState) == "table" and type(g.SessionState.GlobalCooldowns) == "table" then
        g.SessionState.GlobalCooldowns.UsedGardenPlot = nil
      end
      g.thread(fn, plot, plot.OnUsedFunctionArgs or {}, hero)
      T.stats.localHarvests = (T.stats.localHarvests or 0) + 1
      return true
    end
  elseif not on and T.claimsOrig ~= nil then
    gs.hubClaim = T.claimsOrig or nil
    T.claimsOrig = nil
  end
  return true
end

local function hookAll(T)
  local game, g = T.game, rom.game
  T.hooked = true
  T.wrapped = T.wrapped or {}
  if T.host ~= "authority" then
    local gs = ST.gateState
    if not gs or not gs.hooks then return false, "no gate registry" end
    Hooks.sync(gs.hooks, g, OWNER, {
      { "wait", waitHook(T), 1 }, { "waitUnmodified", waitHook(T), 1 }, { "waitUntil", waitHook(T), 1 },
      { "thread", threadHook(T), 1 }, { "resume", guestResumeHook(T), 1 },
    })
    hookHubGuest(T)
    pauseModules(T)
    return true
  end
  hookHubAuthority(T)
  -- the versions already streamed to each seat are the state at position 0
  local hub = game.HubLocalState and game:HubLocalState()
  for seat, e in pairs(hub and hub.streams or {}) do
    local st = e.stream or {}
    local vs = {}
    for v in pairs(st.versions or {}) do vs[#vs + 1] = v end
    if st.v then vs[#vs + 1] = st.v end
    for _, v in ipairs(vs) do T.events[#T.events + 1] = { ev = "publish", seat = seat, v = v, pos = 0, committed = true } end
  end
  local reg = game:Hooks()
  Hooks.sync(reg, g, OWNER, {
    { "wait", waitHook(T), 1 }, { "waitUnmodified", waitHook(T), 1 }, { "waitUntil", waitHook(T), 1 },
    { "thread", threadHook(T), 1 },
  })
  if not T.scopedOrig then
    T.scopedOrig = SeatContext.scoped
    T.scopedModule = SeatContext
    SeatContext.scoped = scopedHook(T, T.scopedOrig)
    T.resumeOrig = SeatContext.onResume
    SeatContext.onResume = resumeHook(T, T.resumeOrig)
  end
  pauseModules(T)
  return true
end

local function unhookAll(T)
  local game, g = T.game, rom.game
  T.hooked = false
  if T.host ~= "authority" then
    if ST.gateState and ST.gateState.hooks then Hooks.sync(ST.gateState.hooks, g, OWNER, {}) end
    if T.claimsOrig ~= nil then setClaimsFault(T, false) end
    T.faultCommit = false
  else
    Hooks.sync(game:Hooks(), g, OWNER, {})
  end
  restoreFields(T)
  unpauseModules(T)
  if T.scopedOrig then
    T.scopedModule.scoped = T.scopedOrig
    T.scopedModule.onResume = T.resumeOrig
    T.resumeOrig = nil
    T.scopedOrig, T.scopedModule = nil, nil
  end
  if T.open then closeSlice(T, T.open) end
  uninstall(T)
end

-- fault personal: the seat context's personal swap off (test-only deliberate violation)
local function setPersonalFault(T, on)
  if on and not T.personalOrig then
    T.personalOrig = Personal.switch
    Personal.switch = function() end
  elseif not on and T.personalOrig then
    Personal.switch = T.personalOrig
    T.personalOrig = nil
  end
end

-- ---------------------------------------------------------------- document

function ST.document(T)
  local doc = { format = ST.FORMAT, version = 1, host = T.host, seat = T.seat, run = T.run,
    source = ("serialtrace %s run=%s"):format(T.host, T.run), actions = array(), events = array(),
    truncated = T.truncated, stats = T.stats, cap = T.cfg.cap }
  local empty = 0
  for _, a in ipairs(T.actions) do
    if next(a.reads) == nil and next(a.writes) == nil and next(a.partial) == nil then
      empty = empty + 1
      goto continue
    end
    local reads, writes = array(), array()
    for _, item in ipairs(a.order) do
      local out = { table = item.table, key = item.key, part = item.part, merge = item.merge, reach = item.reach,
        layer = item.layer, kind = item.kind, owner = item.owner, pos = item.pos }
      if a.reads[sidOf(item.table, item.key, item.owner)] == item then
        out.saw, out.uncommitted = item.saw, item.uncommitted
        reads[#reads + 1] = out
      else
        out.base, out.old, out.new = item.base, item.old, item.new
        writes[#writes + 1] = out
      end
    end
    local partial = array()
    for k in pairs(a.partial) do partial[#partial + 1] = k end
    table.sort(partial)
    doc.actions[#doc.actions + 1] = { id = a.id, seq = a.id, name = a.name, seat = a.seat, segment = a.segment,
      where = a.where, pos = a.pos, owner = a.owner, partial = partial, reads = reads, writes = writes, commit = a.commit }
    ::continue::
  end
  doc.emptyActions = empty -- actions that read and wrote nothing (not dumped)
  for _, e in ipairs(T.events) do doc.events[#doc.events + 1] = e end
  return doc
end

function ST.statusLine(T)
  local tr = 0
  for _, n in pairs(T.truncated) do tr = tr + n end
  local costly = {}
  for tbl, ms in pairs(T.stats.touchMs or {}) do costly[#costly + 1] = { tbl, ms } end
  table.sort(costly, function(a, b) return a[2] > b[2] end)
  local top = {}
  for i = 1, math.min(3, #costly) do top[i] = ("%s:%.0f"):format(costly[i][1], costly[i][2]) end
  return ("serialtrace on=%s host=%s run=%s actions=%d pos=%d slices=%d ms=%.1f maxMs=%.2f truncated=%d stale=%d segment=%s personalFault=%s open=%s copyMs=%s"):format(
    tostring(T.on), T.host, T.run, #T.actions, T.pos, T.stats.slices, T.stats.ms, T.stats.maxMs, tr, T.stats.stale or 0,
    tostring(T.segment), tostring(T.personalOrig ~= nil), tostring(T.open ~= nil), #top > 0 and table.concat(top, ",") or "none")
end

-- ---------------------------------------------------------------- console

function ST.methods:SerialTrace()
  self.serialTrace = self.serialTrace or ST.new("authority")
  self.serialTrace.game = self
  return self.serialTrace
end

local function request(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local out = {}
  for i = 1, req and #words - 1 or #words do out[i] = words[i] end
  return out, req and (" req=" .. req) or ""
end

-- The verbs shared by the authority console and the guest probe.
-- fresh(): a new trace for `on`; set(T): makes it the current one.
local function command(T, words, fresh, set, tail, defaultPath)
  local verb = words[2] or "status"
  if verb == "on" then
    local nt = fresh()
    for i = 3, #words do
      local k, v = words[i]:match("^(%a+)=(.+)$")
      if k == "cap" and tonumber(v) then nt.cfg.cap = tonumber(v)
      elseif k == "include" then nt.cfg.include = v
      elseif k == "exclude" then nt.cfg.exclude = v
      elseif k == "run" then nt.run = v
      elseif k == "slices" and tonumber(v) then nt.cfg.slices = tonumber(v)
      elseif k == "tasks" and (v == "on" or v == "off") then nt.cfg.tasks = v == "on"
      else return "ERR usage: serialtrace on [run=<label>] [cap=<n>] [slices=<n>] [tasks=on|off] [include=<pattern>] [exclude=<pattern>]" .. tail end
    end
    if T and T.on then unhookAll(T) end
    nt.personalOrig = T and T.personalOrig
    set(nt)
    nt.on = true
    local ok, why = hookAll(nt)
    if not ok then nt.on = false; unhookAll(nt); return "ERR serialtrace on: " .. tostring(why) .. tail end
    return "OK " .. ST.statusLine(nt) .. tail
  end
  if not T then return "ERR serialtrace: no trace (on first)" .. tail end
  if verb == "off" then
    if T.on or T.hooked then unhookAll(T) end
    T.on = false
    return "OK " .. ST.statusLine(T) .. tail
  elseif verb == "pause" or verb == "resume" then
    -- pause: the hooks stay, nothing is recorded (CLI pre-states between the traced actions)
    if T.hooked then T.on = verb == "resume" end
    return "OK " .. ST.statusLine(T) .. tail
  elseif verb == "status" then
    return "OK " .. ST.statusLine(T) .. tail
  elseif verb == "dump" then
    local path = words[3] or defaultPath
    local file, err = io.open(path, "w")
    if not file then return "ERR serialtrace dump: " .. tostring(err) .. tail end
    file:write(ST.json(ST.document(T)), "\n")
    file:close()
    return ("OK serialtrace dump path=%s actions=%d %s%s"):format(path, #T.actions, ST.statusLine(T), tail)
  elseif verb == "fault" and (words[4] == "on" or words[4] == "off") then
    local on = words[4] == "on"
    if words[3] == "personal" and T.host == "authority" then setPersonalFault(T, on)
    elseif words[3] == "commit" and T.host ~= "authority" then T.faultCommit = on
    elseif words[3] == "claims" and T.host ~= "authority" then
      local ok, why = setClaimsFault(T, on)
      if not ok then return "ERR serialtrace fault claims: " .. tostring(why) .. tail end
    else return "ERR usage: serialtrace fault personal (authority) | commit | claims (guest) on|off" .. tail end
    return "OK " .. ST.statusLine(T) .. tail
  end
  return "ERR usage: serialtrace on [run=..] [cap=..] [slices=..] [tasks=..] [include=..] [exclude=..] | pause | resume | off | status | dump [<file>] | fault personal|commit|claims on|off" .. tail
end

local PROFILE = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"

function ST.console(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR serialtrace requires local authority" .. tail end
  local T = game:SerialTrace()
  return command(T, words, function()
    local nt = ST.new("authority")
    nt.game = game
    return nt
  end, function(nt) game.serialTrace = nt end, tail, PROFILE .. "serialtrace-authority.json")
end

-- A guest (tools/dual/guest-probe.lua: serialtrace-test.txt): play is the
-- client/play.lua object (its seat and view.hub).
function ST.guestCommand(play, words)
  local T = play.serialTrace
  local seat = play.seat
  if T then T.hub = play.view and play.view.hub end
  return command(T, words, function()
    local nt = ST.new("guest:" .. tostring(seat), seat)
    nt.play, nt.hub = play, play.view and play.view.hub
    local id = nt.hub and (nt.hub.installedId or nt.hub.mirrorId)
    if id then nt.base = ("ver:%d:%d"):format(seat, id) end
    return nt
  end, function(nt) play.serialTrace = nt end, "", PROFILE .. "serialtrace-guest" .. tostring(seat) .. ".json")
end

-- The guest gate state (the gate's own hook registry), captured each frame by
-- the test package's wrap of Gate.watchFollow (tools/testpkg/init.lua).
function ST.captureGate(state) ST.gateState = state end

return ST
