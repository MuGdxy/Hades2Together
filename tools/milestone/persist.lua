-- Test-only checkpoint files (docs/milestone.md, M0 G3): the value-graph text
-- of src/protocol/graph_codec.lua (staged on the trio server as dual_persist.lua;
-- only the server writes these files, guests persist nothing, D040).
if type(import) == "function" then return import("protocol/graph_codec.lua") end
return assert(loadfile("src/protocol/graph_codec.lua"))()
