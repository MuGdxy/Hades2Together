-- The retail function an H2T wrapper runs (D076; docs/research/serialcheck.md).
--
-- H2T wraps a retail function f in a closure of its own before handing it to
-- thread() or a seat scope (Game:ThreadInSeatContext's personal hold, the
-- dialogue's task marks, the all-seats entry mark, a dialogue line function's
-- arguments, the hub claims' retail tasks, every link of a hook chain - a
-- hook's nextFn that story's flashback hands to a seat scope - and the quest
-- log's requirement check). Whoever wraps declares it here, so the runtime trace names that
-- task by f (an action's identity is the retail work it runs); a wrapper that
-- forgets to declare shows up under its own file:line, which the trace tests
-- catch by name. Weak keys: a wrapper lives as long as its task.
--   TaskAlias.wrap(wrapper, inner) -> wrapper   (chains resolve to the innermost)
--   TaskAlias.inner(fn) -> the declared inner function, or fn
local TaskAlias = {}

TaskAlias.of = setmetatable({}, { __mode = "k" })

function TaskAlias.wrap(wrapper, inner)
  if type(wrapper) == "function" and type(inner) == "function" then
    TaskAlias.of[wrapper] = TaskAlias.of[inner] or inner
  end
  return wrapper
end

function TaskAlias.inner(fn)
  return TaskAlias.of[fn] or fn
end

return TaskAlias
