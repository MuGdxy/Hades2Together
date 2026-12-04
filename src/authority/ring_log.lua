-- Fixed-capacity O(1) authority ring log (D122).
-- Keeps at most `capacity` entries (default 512) in a circular array,
-- overwriting the oldest slot in O(1) time with zero unbounded memory or disk
-- growth. Writes a bounded snapshot file (`authority-ring.log`) via full
-- overwrite (never append) and serves filtered queries for HTTP GET /api/logs.

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local capSpec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA.ringLogCapacity or nil

local RingLog = {
  DEFAULT_CAPACITY = (type(capSpec) == "table" and capSpec.default) or 512,
  MIN_CAPACITY = (type(capSpec) == "table" and capSpec.min) or 16,
  MAX_CAPACITY = (type(capSpec) == "table" and capSpec.max) or 8192,
  MAX_MSG_LEN = 512,
  MAX_SRC_LEN = 48,
  FLUSH_INTERVAL = 1.0,
}

local VALID_LEVELS = {
  debug = "debug",
  info = "info",
  warn = "warn",
  warning = "warn",
  error = "error",
}

local function normCap(cap)
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(Config, "ringLogCapacity", cap)
    if type(val) == "number" then return val end
  end
  if type(cap) ~= "number" or cap ~= cap then
    return RingLog.DEFAULT_CAPACITY
  end
  cap = math.floor(cap + 0.5)
  if cap < RingLog.MIN_CAPACITY then return RingLog.MIN_CAPACITY end
  if cap > RingLog.MAX_CAPACITY then return RingLog.MAX_CAPACITY end
  return cap
end

local function normLevel(level)
  local s = type(level) == "string" and level:lower() or "info"
  return VALID_LEVELS[s] or "info"
end

local function sanitize(text, maxLen)
  local s = tostring(text or ""):gsub("[\r\n]+", " "):gsub("[%z\1-\31\127]", " ")
  if #s > maxLen then s = s:sub(1, maxLen) end
  return s
end

function RingLog.new(capacity, snapshotPath)
  return {
    cap = normCap(capacity),
    slots = {},
    head = 1,
    count = 0,
    seq = 0,
    dropped = 0,
    path = type(snapshotPath) == "string" and snapshotPath ~= "" and snapshotPath or nil,
    lastFlushSeq = 0,
    lastFlushAt = 0,
    flushErrors = 0,
  }
end

local function ensure(st)
  if type(st) ~= "table" or type(st.slots) ~= "table" or type(st.cap) ~= "number" then
    return RingLog.new()
  end
  return st
end

-- O(1) circular write; overwrites oldest slot once full.
function RingLog.push(st, level, source, message, now)
  st = ensure(st)
  st.seq = (st.seq or 0) + 1
  local entry = {
    seq = st.seq,
    at = type(now) == "number" and now or os.clock(),
    level = normLevel(level),
    src = sanitize(source or "authority", RingLog.MAX_SRC_LEN),
    msg = sanitize(message, RingLog.MAX_MSG_LEN),
  }
  st.slots[st.head] = entry
  st.head = (st.head % st.cap) + 1
  if st.count < st.cap then
    st.count = st.count + 1
  else
    st.dropped = (st.dropped or 0) + 1
  end
  return entry
end

-- Returns entries chronologically (oldest -> newest) with optional filters:
--   opts.sinceSeq (number): only entries with seq > sinceSeq
--   opts.level (string): exact normalized level filter
--   opts.source (string): exact or prefix match on entry.src
--   opts.limit (number): return at most the last `limit` matching entries
function RingLog.query(st, opts)
  st = ensure(st)
  opts = type(opts) == "table" and opts or {}
  local sinceSeq = type(opts.sinceSeq) == "number" and opts.sinceSeq or nil
  local wantLevel = type(opts.level) == "string" and opts.level ~= "" and normLevel(opts.level) or nil
  local wantSource = type(opts.source) == "string" and opts.source ~= "" and opts.source or nil
  local limit = type(opts.limit) == "number" and opts.limit > 0 and math.min(math.floor(opts.limit), st.cap) or st.cap

  local matched = {}
  local count = st.count or 0
  if count > 0 then
    local startIdx = count < st.cap and 1 or st.head
    for i = 0, count - 1 do
      local idx = ((startIdx - 1 + i) % st.cap) + 1
      local e = st.slots[idx]
      if e then
        local ok = true
        if sinceSeq and e.seq <= sinceSeq then ok = false end
        if ok and wantLevel and e.level ~= wantLevel then ok = false end
        if ok and wantSource and e.src:sub(1, #wantSource) ~= wantSource then ok = false end
        if ok then matched[#matched + 1] = e end
      end
    end
  end

  if #matched > limit then
    local sliced = {}
    local offset = #matched - limit
    for i = 1, limit do
      sliced[i] = matched[offset + i]
    end
    return sliced
  end
  return matched
end

function RingLog.formatEntry(e)
  return ("#%d %.3f [%s] [%s] %s"):format(
    e.seq or 0, e.at or 0, tostring(e.level or "info"), tostring(e.src or "authority"), tostring(e.msg or ""))
end

-- Writes a bounded snapshot (at most st.cap lines) via full overwrite.
function RingLog.flush(st, path, force, now)
  st = ensure(st)
  local target = (type(path) == "string" and path ~= "" and path) or st.path
  if not target then return false, "no path" end
  now = type(now) == "number" and now or os.clock()
  if not force then
    if st.seq == st.lastFlushSeq then return false, "unchanged" end
    if st.lastFlushAt and (now - st.lastFlushAt) < RingLog.FLUSH_INTERVAL then
      return false, "throttled"
    end
  end
  local entries = RingLog.query(st)
  local lines = {}
  for i = 1, #entries do
    lines[i] = RingLog.formatEntry(entries[i])
  end
  local payload = #lines > 0 and (table.concat(lines, "\n") .. "\n") or ""
  local f, err = io.open(target, "wb")
  if not f then
    st.flushErrors = (st.flushErrors or 0) + 1
    return false, err
  end
  f:write(payload)
  f:close()
  st.lastFlushSeq = st.seq
  st.lastFlushAt = now
  return true, #lines
end

function RingLog.summary(st)
  st = ensure(st)
  return {
    capacity = st.cap,
    count = st.count or 0,
    seq = st.seq or 0,
    dropped = st.dropped or 0,
    snapshotPath = st.path,
  }
end

function RingLog.line(st)
  st = ensure(st)
  return ("ringLog cap=%d count=%d seq=%d dropped=%d"):format(
    st.cap, st.count or 0, st.seq or 0, st.dropped or 0)
end

return RingLog
