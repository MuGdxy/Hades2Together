-- Test checkpoint files (docs/milestone.md, M0 G3) use the product's value
-- graph (src/gameplay/value_graph.lua, D083: one format for the authority's
-- save and the checkpoints). Staged on the trio server as dual_persist.lua,
-- where `import` reaches the plugin's copy of src; offline tests load it from
-- the repository.
if type(import) == "function" then
  local ok, graph = pcall(import, "gameplay/value_graph.lua")
  if ok and type(graph) == "table" then return graph end
end
return assert(loadfile("src/gameplay/value_graph.lua"))()
