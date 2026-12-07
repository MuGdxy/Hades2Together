-- Read / write set tracer (D070/D071/D073; perseat): which retail state an
-- action actually reads and writes, at the partition's "table + key" grain
-- (src/multiplayer/seat_state.lua). Test-side only: it runs on the stock world
-- (tests/lib/stock_world.lua), never in the game.
--
--   local Trace = dofile("tests/lib/rw_trace.lua")
--   local T = Trace.new(g, SeatState)          -- g: the stock world env
--   Trace.install(T)                           -- proxies GameState, CurrentRun
--   Trace.unit(T, hero, "Hero")                -- a unit table, kind=effect
--   local a = Trace.run(T, { name = "...", label = "...", ... }, fn, ...)
--   Trace.uninstall(T)
--   Trace.json(T, source) -> graphview trace JSON (docs/research/sync-graph.md)
--
-- How: g.GameState and g.CurrentRun are replaced by empty proxy tables whose
-- metatable forwards every access to the real table and records it; nested
-- tables come back as proxies of their own (one per real table). Grain:
--   GameState.X (a scalar)        -> table GameState.X, key *
--   GameState.X.k (and deeper)    -> table GameState.X, key k
--   CurrentRun.X... likewise; CurrentRun.Hero is a unit
--   <unit>.X.k (and deeper)       -> table <unit>.X, key k, kind=effect
-- pairs / next / # over a proxied table read its key *. The stock world's
-- global `next` is replaced while installed so retail `next(t)` (IsEmpty,
-- DeepCopyTable) sees the real contents. A value written through a proxy is
-- stored unwrapped.
local Trace = {}

function Trace.new(g, SeatState)
  return { g = g, S = SeatState, actions = {}, current = nil, proxies = setmetatable({}, { __mode = "k" }),
    reals = setmetatable({}, { __mode = "k" }), installed = false, order = 0 }
end

local function record(T, mode, tbl, key, kind)
  local a = T.current
  if not a then return end
  local set = mode == "w" and a.writes or a.reads
  local id = tbl .. "\0" .. tostring(key)
  if not set[id] then
    T.order = T.order + 1
    set[id] = { table = tbl, key = tostring(key), kind = kind, order = T.order }
  end
end

-- proxy(real, path): path = { root = "GameState"|unit name, depth, tbl, key, kind }
local proxyOf
local function realOf(T, v) return type(v) == "table" and T.reals[v] or v end

local function childPath(path, k)
  if path.depth == 0 then
    -- GameState.X / CurrentRun.X / <unit>.X
    if path.root == "CurrentRun" and k == "Hero" then return { root = "Hero", depth = 0, kind = "effect", unit = true } end
    return { root = path.root, depth = 1, tbl = path.root .. "." .. tostring(k), key = "*", kind = path.kind }
  elseif path.depth == 1 then
    return { root = path.root, depth = 2, tbl = path.tbl, key = tostring(k), kind = path.kind }
  end
  return path -- deeper: attributed to the same table + key
end

local function access(T, path, k)
  -- table, key of an access to entry k of the table at `path`
  if path.depth == 0 then return path.root .. "." .. tostring(k), "*" end
  if path.depth == 1 then return path.tbl, tostring(k) end
  return path.tbl, path.key
end

proxyOf = function(T, real, path)
  local p = T.proxies[real]
  if p then return p end
  p = setmetatable({}, {
    __index = function(_, k)
      local v = real[k]
      local child = childPath(path, k)
      if type(v) == "table" and not (path.depth == 0 and child.depth == 1 and false) then
        -- navigation into a table: recorded when an entry is touched
        if path.depth >= 1 then record(T, "r", path.tbl, path.depth == 1 and k or path.key, path.kind) end
        return proxyOf(T, v, child)
      end
      local tbl, key = access(T, path, k)
      record(T, "r", tbl, key, path.kind)
      return v
    end,
    __newindex = function(_, k, v)
      local tbl, key = access(T, path, k)
      record(T, "w", tbl, key, path.kind)
      real[k] = realOf(T, v)
    end,
    __pairs = function()
      if path.depth == 0 then record(T, "r", path.root, "*", path.kind) else record(T, "r", path.tbl, path.depth == 1 and "*" or path.key, path.kind) end
      local last
      return function()
        local k, v = next(real, last)
        last = k
        if type(v) == "table" then v = proxyOf(T, v, childPath(path, k)) end
        return k, v
      end, nil, nil
    end,
    __len = function()
      if path.depth >= 1 then record(T, "r", path.tbl, path.depth == 1 and "*" or path.key, path.kind) end
      return #real
    end,
  })
  T.proxies[real] = p
  T.reals[p] = real
  return p
end

function Trace.install(T)
  local g = T.g
  T.saved = { GameState = g.GameState, CurrentRun = g.CurrentRun, next = rawget(g, "next"), wait = rawget(g, "wait"),
    waitUntil = rawget(g, "waitUntil") }
  -- D078/D079: fixedWait = the seconds retail's own wait(n) holds (a game rule
  -- the authority keeps); eventWait = the events retail waits on (waitUntil):
  -- without the presentation the authority waits for a client notice instead.
  local wait, waitUntil = g.wait, g.waitUntil
  rawset(g, "wait", function(seconds, ...)
    local a = T.current
    if a then
      if type(seconds) == "number" then a.fixedWait = (a.fixedWait or 0) + seconds
      else a.eventWaits = a.eventWaits or {}; a.eventWaits[#a.eventWaits + 1] = "wait(" .. tostring(seconds) .. ")" end
    end
    if wait then return wait(seconds, ...) end
  end)
  rawset(g, "waitUntil", function(event, ...)
    local a = T.current
    if a then a.eventWaits = a.eventWaits or {}; a.eventWaits[#a.eventWaits + 1] = tostring(event) end
    if waitUntil then return waitUntil(event, ...) end
  end)
  g.GameState = proxyOf(T, g.GameState, { root = "GameState", depth = 0, kind = "state" })
  g.CurrentRun = proxyOf(T, g.CurrentRun, { root = "CurrentRun", depth = 0, kind = "state" })
  rawset(g, "next", function(t, k)
    local real = T.reals[t]
    if not real then return next(t, k) end
    local mt = getmetatable(t)
    mt.__pairs() -- records the read of the whole table
    local nk, nv = next(real, k)
    if type(nv) == "table" then nv = T.proxies[nv] or nv end
    return nk, nv
  end)
  T.installed = true
end

function Trace.uninstall(T)
  local g = T.g
  g.GameState, g.CurrentRun = T.saved.GameState, T.saved.CurrentRun
  rawset(g, "next", T.saved.next)
  rawset(g, "wait", T.saved.wait)
  rawset(g, "waitUntil", T.saved.waitUntil)
  T.installed = false
end

-- A unit table (hero, enemy) traced as kind=effect under `name`.
function Trace.unit(T, real, name)
  return proxyOf(T, real, { root = name, depth = 0, kind = "effect", unit = true })
end
function Trace.real(T, v) return realOf(T, v) end

-- Runs fn(...) as one action; info: name, label, desc, area, map, where.
function Trace.run(T, info, fn, ...)
  local a = { info = info, reads = {}, writes = {} }
  T.actions[#T.actions + 1] = a
  T.current = a
  local ok, err = xpcall(fn, debug.traceback, ...)
  T.current = nil
  if not ok then a.error = err end
  return a, ok, err
end

-- Partition info of one item (SeatState rows; effect items: the acting
-- seat's own hero is personal, any other unit world/exclusive).
local function classifyItem(T, item, map)
  if item.kind == "effect" then
    if item.table:match("^Hero%.") or item.table == "Hero" then
      item.part, item.reach = "personal", "personal"
    else
      item.part, item.merge, item.reach = "world", "exclusive", map and ("map:" .. map) or "global"
    end
    return item
  end
  local S = T.S
  local key = item.key ~= "*" and item.key or nil
  local part, merge, row = S.classify(item.table, key)
  if not part then
    -- a key no row names (a nested CurrentRun table, say CurrentRun.CurrentRoom)
    part, merge, row = S.classify(item.table:match("^(%a+%.[%w_]+)") or item.table, nil)
  end
  item.part = part or "world"
  if part == "derived" then item.of = merge; item.merge = nil else item.merge = merge end
  local home = part == "derived" and merge or part
  if home == "world" and not merge then item.merge = "exclusive" end
  item.reach = row and S.reach(row) or "global"
  if home == "personal" then item.reach = "personal" end
  if part == "world" and key and row and row.split then item.reach = "global" end
  return item
end

local function sorted(set)
  local out = {}
  for _, item in pairs(set) do out[#out + 1] = item end
  table.sort(out, function(a, b) return a.order < b.order end)
  return out
end

-- Class (D070) and the serializability reason (D071) from the write set.
local function classOf(writes, reads)
  local world, exclusive = {}, {}
  for _, w in ipairs(writes) do
    local home = w.part == "derived" and w.of or w.part
    if home == "world" then
      if w.merge == "exclusive" then exclusive[#exclusive + 1] = w.table .. "." .. w.key
      else world[#world + 1] = w.table .. "." .. w.key .. ":" .. tostring(w.merge) end
    end
  end
  if #exclusive > 0 then
    return 3, "写不可交换的世界键（" .. table.concat(exclusive, "、") .. "）：并行时靠读版本校验或租约排出冲突顺序，冲突者拒绝并走原版回退，因而等价于按提交顺序的串行执行"
  elseif #world > 0 then
    local serial = "世界写入只用可交换算子（" .. table.concat(world, "、") .. "）：增量按算子归约与顺序无关，任意交错等价于某个串行顺序；其余写入只落在本席个人分区"
    -- A read of a world key the action also writes is fine for an increment
    -- ((x or 0) + 1) but not for a gate (x == nil then do it once): the
    -- trace cannot tell them apart, so the reason names them.
    local readWritten = {}
    local readSet = {}
    for _, r in ipairs(reads or {}) do readSet[r.table .. "." .. r.key] = true end
    for _, w in ipairs(writes) do
      local home = w.part == "derived" and w.of or w.part
      if home == "world" and readSet[w.table .. "." .. w.key] then readWritten[#readWritten + 1] = w.table .. "." .. w.key end
    end
    if #readWritten > 0 then
      serial = serial .. "。前提：对 " .. table.concat(readWritten, "、") .. " 的读只用于增量；若读作门槛（未用过才执行），则不可交换，应归 3 类"
    end
    return 2, serial
  end
  return 1, "写集只在本席个人分区（及本席英雄）：与他席行为的写集不相交，任意交错等价于串行"
end

-- Fences (D071 supplement): writer -> later reader of the same effect key.
function Trace.fences(T)
  local out, seen = {}, {}
  for i, a in ipairs(T.actions) do
    for _, w in pairs(a.writes) do
      if w.kind == "effect" then
        for j = i + 1, #T.actions do
          local b = T.actions[j]
          if b.reads[w.table .. "\0" .. w.key] then
            local id = a.info.name .. ">" .. b.info.name .. ">" .. w.table .. "." .. w.key
            if not seen[id] then
              seen[id] = true
              out[#out + 1] = { from = a.info.name, to = b.info.name, table = w.table, key = w.key }
            end
          end
        end
      end
    end
  end
  return out
end

-- The graphview trace document (a Lua table; Trace.encodeJson writes it).
function Trace.document(T, source, extra)
  local doc = { source = source, actions = {}, barriers = extra and extra.barriers or {},
    segments = extra and extra.segments or {} }
  for _, a in ipairs(T.actions) do
    local info = a.info
    local function items(set)
      local out = {}
      for _, item in ipairs(sorted(set)) do
        local c = classifyItem(T, { table = item.table, key = item.key, kind = item.kind }, info.map)
        out[#out + 1] = c
      end
      return out
    end
    local reads, writes = items(a.reads), items(a.writes)
    local class, serial = classOf(writes, reads)
    -- D078: an action whose write set holds no state or effect key only presents
    -- (an authority keeps its fixedWait and waits for a client notice for its eventWait, D079).
    local presentationOnly = #writes == 0 and not a.error
    doc.actions[#doc.actions + 1] = { name = info.name, label = info.label, desc = info.desc, area = info.area,
      segment = info.map, map = info.map, where = info.where, class = class, serial = serial, why = serial,
      reads = reads, writes = writes, error = a.error, presentationOnly = presentationOnly, fixedWait = a.fixedWait or 0,
      eventWait = a.eventWaits or {} }
  end
  doc.fences = Trace.fences(T)
  return doc
end

-- Minimal JSON writer (sorted object keys, arrays as arrays).
local function isArray(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  for i = 1, n do if t[i] == nil then return false end end
  return true
end
local function esc(s)
  return (s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" elseif c == "\n" then return "\\n"
    elseif c == "\t" then return "\\t" end
    return ("\\u%04x"):format(c:byte())
  end))
end
local function enc(v, indent, out)
  local t = type(v)
  if t == "nil" then out[#out + 1] = "null"
  elseif t == "boolean" then out[#out + 1] = tostring(v)
  elseif t == "number" then out[#out + 1] = (v == math.floor(v)) and ("%d"):format(v) or ("%.17g"):format(v)
  elseif t == "string" then out[#out + 1] = '"' .. esc(v) .. '"'
  else
    local pad = "\n" .. ("  "):rep(indent + 1)
    if next(v) == nil then out[#out + 1] = isArray(v) and "[]" or "{}"; return end
    if isArray(v) then
      out[#out + 1] = "["
      for i, x in ipairs(v) do out[#out + 1] = (i > 1 and "," or "") .. pad; enc(x, indent + 1, out) end
      out[#out + 1] = "\n" .. ("  "):rep(indent) .. "]"
    else
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        out[#out + 1] = (i > 1 and "," or "") .. pad .. '"' .. esc(k) .. '": '
        enc(v[k], indent + 1, out)
      end
      out[#out + 1] = "\n" .. ("  "):rep(indent) .. "}"
    end
  end
end
function Trace.encodeJson(doc)
  local out = {}
  enc(doc, 0, out)
  return table.concat(out) .. "\n"
end

return Trace
