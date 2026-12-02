-- Seat input edges on the authority (audit B #2, docs/input.md "短按").
--
-- A guest sends one input frame per 20 Hz step: the buttons held at the
-- sample and `taps`, the press edges since its previous frame. The native
-- stock sampler adopts only the newest sample of a batch, and the server
-- submits once per step, so a press and release inside one step would never
-- reach stock. Edges turns each frame into the button states stock has to
-- see in order (a press between two samples becomes "down" then "up") and
-- hands them out one transition at a time:
--
-- * push: strips the buttons the seat's native sampler does not take
--   (Actions.NATIVE_*: counted per name, never submitted) and appends the
--   frame's intermediate states and the frame itself to the queue;
-- * take: the sample to submit this step. Queued samples with the same
--   buttons collapse to the newest (movement keeps flowing); a change of
--   buttons waits until the native receipt shows the previous change was
--   sampled, so every state lasts at least one stock batch. D079: the
--   receipt is the only release; a wait longer than WAIT seconds is counted
--   once (timeouts) and goes on (it never counts as sampled). The sampler's
--   own reset is the other release (lead, flaky): a receipt that goes back
--   (the native sampler restarted, e.g. a map change) or Edges.reset (the
--   sampler rebuilt) means the new sampler has seen none of the queued
--   intermediate states: they are dropped (expired edges), the newest sample
--   stays, the wait ends, counted once in resets. No time criterion;
-- * submitted: records the transition the caller just submitted.
--
-- Pure (tested in tests/input_edges.lua).

local Actions = import("protocol/actions.lua")

local Edges = {
  WAIT = 0.5, -- seconds after which a transition still waiting for its receipt is counted (timeouts); it keeps waiting
  MAX_QUEUE = 64,
}

function Edges.stats()
  return { frames = 0, taps = 0, expanded = 0, collapsed = 0, submitted = 0, waits = 0, timeouts = 0,
    resets = 0, expired = 0, dropped = 0, presses = 0, unsupported = {} }
end

function Edges.new(stats)
  return { held = 0, raw = 0, emitted = 0, queue = {}, stats = stats or Edges.stats() }
end

local function copy(frame, buttons)
  return { moveX = frame.moveX, moveY = frame.moveY, aimX = frame.aimX, aimY = frame.aimY,
    seq = frame.seq, buttons = buttons }
end

-- The states of one button from `was` to `now` with `n` press edges between.
local function states(was, now, n)
  local list = {}
  if was == 0 then
    if now == 1 and n < 1 then n = 1 end
    for i = 1, n do
      list[#list + 1] = 1
      if i < n or now == 0 then list[#list + 1] = 0 end
    end
  else
    if now == 0 then list[1] = 0 end
    for _ = 1, n do
      if list[#list] ~= 0 then list[#list + 1] = 0 end
      list[#list + 1] = 1
      if now == 0 then list[#list + 1] = 0 end
    end
    if now == 0 and list[#list] ~= 0 then list[#list + 1] = 0 end
  end
  return list
end
Edges.states = states

-- frame: a validated input frame (moveX, moveY, aimX, aimY, buttons, seq,
-- optional taps). supported: the seat's native button mask.
function Edges.push(e, frame, supported)
  local stats = e.stats
  stats.frames = stats.frames + 1
  local raw = frame.buttons or 0
  local taps = frame.taps
  local buttons = Actions.keep(raw, supported)
  local lists, longest = {}, 0
  for index = 1, Actions.COUNT do
    local bit = 2 ^ index / 2
    local was, now = Actions.has(e.raw, bit) and 1 or 0, Actions.has(raw, bit) and 1 or 0
    local n = taps and taps[index] or ((was == 0 and now == 1) and 1 or 0)
    if n > 0 then stats.taps = stats.taps + n end
    if not Actions.has(supported, bit) then
      if n > 0 then
        local label = Actions.name(index)
        stats.unsupported[label] = (stats.unsupported[label] or 0) + n
      end
    else
      if n > 0 then stats.presses = stats.presses + n end
      local list = states(Actions.has(e.held, bit) and 1 or 0, now, n)
      lists[bit] = list
      if #list > longest then longest = #list end
    end
  end
  e.raw, e.held = raw, buttons
  local queue = e.queue
  for step = 1, longest - 1 do
    local mask = 0
    for bit, list in pairs(lists) do
      local state = list[step]
      if state == nil then state = Actions.has(buttons, bit) and 1 or 0 end
      if state == 1 then mask = mask + bit end
    end
    queue[#queue + 1] = copy(frame, mask)
    stats.expanded = stats.expanded + 1
  end
  queue[#queue + 1] = copy(frame, buttons)
  while #queue > Edges.MAX_QUEUE do
    table.remove(queue, 1)
    stats.dropped = stats.dropped + 1
  end
end

-- The sampler was reset or rebuilt: the queued intermediate states (edges the
-- old sampler never took) are expired; the newest sample stays and the wait
-- for the old sampler's receipt ends. Counted once per reset.
function Edges.reset(e)
  local queue = e.queue
  if #queue > 1 then
    e.stats.expired = (e.stats.expired or 0) + #queue - 1
    e.queue = { queue[#queue] }
  end
  e.wait = nil
  e.stats.resets = (e.stats.resets or 0) + 1
end

-- The sample to submit now, or nil. applied: the native receipt (the
-- authority's own sequence) or nil when the seat has none. A receipt lower
-- than the last one seen is the sampler's reset (Edges.reset).
function Edges.take(e, applied, now)
  if type(applied) == "number" then
    if e.lastApplied ~= nil and applied < e.lastApplied then Edges.reset(e) end
    e.lastApplied = applied
  end
  local queue = e.queue
  if #queue == 0 then return nil end
  local wait = e.wait
  if wait then
    if applied ~= nil and applied < wait.internal then
      -- Still unsampled: only the same buttons may replace it. Past WAIT the
      -- wait is reported once; only the receipt ends it.
      if not wait.reported and now - wait.at >= Edges.WAIT then
        wait.reported = true
        e.stats.timeouts = e.stats.timeouts + 1
      end
      local last
      while queue[1] and queue[1].buttons == e.emitted do
        if last then e.stats.collapsed = e.stats.collapsed + 1 end
        last = table.remove(queue, 1)
      end
      if not last then e.stats.waits = e.stats.waits + 1 end
      return last
    end
    e.wait = nil
  end
  local first = table.remove(queue, 1)
  while queue[1] and queue[1].buttons == first.buttons do
    first = table.remove(queue, 1)
    e.stats.collapsed = e.stats.collapsed + 1
  end
  return first
end

-- The caller submitted `sample` as its own sequence `internal`.
function Edges.submitted(e, sample, internal, now)
  e.stats.submitted = e.stats.submitted + 1
  if sample.buttons ~= e.emitted and type(internal) == "number" then
    e.wait = { internal = internal, at = now }
  end
  e.emitted = sample.buttons
end

function Edges.line(seat, stats)
  local names = {}
  for name, n in pairs(stats.unsupported) do names[#names + 1] = name .. ":" .. n end
  table.sort(names)
  return ("inputEdges seat=%d frames=%d taps=%d presses=%d expanded=%d collapsed=%d submitted=%d waits=%d timeouts=%d resets=%d expired=%d dropped=%d unsupported=%s"):format(
    seat, stats.frames, stats.taps, stats.presses, stats.expanded, stats.collapsed, stats.submitted, stats.waits,
    stats.timeouts, stats.resets or 0, stats.expired or 0, stats.dropped, #names > 0 and table.concat(names, ",") or "none")
end

return Edges
