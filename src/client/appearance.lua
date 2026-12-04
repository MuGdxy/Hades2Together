-- D120 seat appearance: each seat's retail costume texture, outline colour and
-- an optional foot ring, so a party of identical Melinoes can be told apart.
--
-- Zero extra art: the nine looks are the retail Melinoe texture ("" = the
-- default look, CostumeData.Costume_Default) and the eight Arachne armour
-- textures of TraitData_Arachne.lua (Models/Melinoe/Melinoe_ArachneArmorA..H),
-- painted on the same Melinoe_Mesh, so every weapon animation fits.
--
-- Data (pure, shared by the authority and the windows):
--   Appearance.resolve(seat, opts)   -> { costume, color, model }
--   Appearance.seatsField(...)       -> the snap2 `app` array (authority)
--   Appearance.fromWire(seat, entry) -> the spec a window paints (old
--                                       snapshots without `app`: the seat default)
-- Presentation (a window only, D040: local display, no save, no platform call):
--   Appearance.room / apply / sweep  -> engine calls on the own hero and the
--                                       hero puppets, once per change (idempotent)
--
-- Precedence of a seat's costume: a real retail costume trait of that seat's
-- hero (picked Arachne armour: retail look and armour gameplay are kept) >
-- an explicit choice (CLI `appearance`, config.seatAppearance) > the seat default.
-- `model` is reserved for same-skeleton GrannyModel packs (V5/V6); it is carried
-- and validated but never applied here (nil by default: no foreign model swap).

local Appearance = {}

Appearance.COSTUME_ORDER = { "default", "arachne_a", "arachne_b", "arachne_c", "arachne_d", "arachne_e", "arachne_f",
  "arachne_g", "arachne_h" }
Appearance.COSTUMES = {
  default = "",
  arachne_a = "Models/Melinoe/Melinoe_ArachneArmorA",
  arachne_b = "Models/Melinoe/Melinoe_ArachneArmorB",
  arachne_c = "Models/Melinoe/Melinoe_ArachneArmorC",
  arachne_d = "Models/Melinoe/Melinoe_ArachneArmorD",
  arachne_e = "Models/Melinoe/Melinoe_ArachneArmorE",
  arachne_f = "Models/Melinoe/Melinoe_ArachneArmorF",
  arachne_g = "Models/Melinoe/Melinoe_ArachneArmorG",
  arachne_h = "Models/Melinoe/Melinoe_ArachneArmorH",
}

-- Named tints, RGBA 0..255 (emerald is the retail hero outline turquoise family).
Appearance.TINT_ORDER = { "emerald", "ice", "violet", "crimson", "gold", "orange", "rose", "lime" }
Appearance.TINTS = {
  emerald = { 0, 255, 175, 255 },
  ice = { 120, 200, 255, 255 },
  violet = { 170, 110, 255, 255 },
  crimson = { 255, 60, 80, 255 },
  gold = { 255, 205, 52, 255 },
  orange = { 255, 140, 30, 255 },
  rose = { 255, 105, 200, 255 },
  lime = { 170, 255, 60, 255 },
}

-- Seat n takes entry ((n - 1) % #list) + 1: no seat count is assumed.
Appearance.SEAT_DEFAULTS = {
  { costume = "default", tint = "emerald" },
  { costume = "arachne_b", tint = "ice" },
  { costume = "arachne_d", tint = "violet" },
  { costume = "arachne_a", tint = "crimson" },
  { costume = "arachne_c", tint = "gold" },
  { costume = "arachne_e", tint = "orange" },
  { costume = "arachne_f", tint = "rose" },
  { costume = "arachne_g", tint = "lime" },
}

-- The outline as the retail hero outline (HeroData.Outline): opacity, thickness, threshold.
Appearance.OUTLINE = { Opacity = 0.7, Thickness = 3, Threshold = 0.6 }
-- The foot ring: a view-owned BlankObstacle attached to the hero, playing a
-- retail ground circle (HubPresentation.lua RespawnCircle, FX_Terrain_Add), tinted.
Appearance.RING = { obstacle = "BlankObstacle", group = "FX_Terrain_Add", anim = "RespawnCircle", scale = 0.45 }

local function integer(value, min, max)
  return type(value) == "number" and value >= min and value <= max and value % 1 == 0
end

-- A colour is 3 or 4 integers 0..255 (alpha defaults to 255); returns RGBA or nil.
function Appearance.color(value)
  if type(value) == "string" then
    local named = Appearance.TINTS[value]
    if named then return { named[1], named[2], named[3], named[4] } end
    local hex = value:match("^#?(%x%x%x%x%x%x)$")
    if hex then
      return { tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16), 255 }
    end
    return nil
  end
  if type(value) ~= "table" or (#value ~= 3 and #value ~= 4) then return nil end
  for i = 1, #value do
    if not integer(value[i], 0, 255) then return nil end
  end
  return { value[1], value[2], value[3], value[4] or 255 }
end

function Appearance.validCostume(id)
  return type(id) == "string" and Appearance.COSTUMES[id] ~= nil
end

function Appearance.texture(id)
  return Appearance.COSTUMES[id]
end

-- The catalog id of a retail texture path (an Arachne armour), or nil.
function Appearance.costumeOfTexture(path)
  if type(path) ~= "string" or path == "" then return nil end
  for _, id in ipairs(Appearance.COSTUME_ORDER) do
    if Appearance.COSTUMES[id] == path then return id end
  end
end

-- The retail costume a hero wears through a trait (GetHeroTraitValues("Costume")
-- in CostumeLogic.lua): the first trait with a Costume texture. Returns the
-- texture path and its catalog id (nil when the path is not in the catalog).
function Appearance.traitCostume(hero)
  if type(hero) ~= "table" or type(hero.Traits) ~= "table" then return nil end
  for _, trait in ipairs(hero.Traits) do
    if type(trait) == "table" and type(trait.Costume) == "string" and trait.Costume ~= "" then
      return trait.Costume, Appearance.costumeOfTexture(trait.Costume)
    end
  end
end

local function defaultsList(list)
  if type(list) == "table" and #list > 0 then return list end
  return Appearance.SEAT_DEFAULTS
end

-- opts (all optional): defaults = a list like SEAT_DEFAULTS (config.seatAppearance),
-- override = { costume, tint, model } (the CLI choice for this seat),
-- trait = a catalog id the seat's hero wears through a retail trait.
function Appearance.resolve(seat, opts)
  opts = opts or {}
  local list = defaultsList(opts.defaults)
  local n = (integer(seat, 1, math.huge) and seat or 1)
  local base = list[((n - 1) % #list) + 1]
  if type(base) ~= "table" then base = Appearance.SEAT_DEFAULTS[((n - 1) % #Appearance.SEAT_DEFAULTS) + 1] end
  local fallback = Appearance.SEAT_DEFAULTS[((n - 1) % #Appearance.SEAT_DEFAULTS) + 1]
  local costume = Appearance.validCostume(base.costume) and base.costume or fallback.costume
  local color = Appearance.color(base.tint or base.color) or Appearance.color(fallback.tint)
  local model
  local override = opts.override
  if type(override) == "table" then
    if Appearance.validCostume(override.costume) then costume = override.costume end
    color = Appearance.color(override.tint or override.color) or color
    if type(override.model) == "string" then model = override.model end
  end
  local spec = { costume = costume, color = color, model = model }
  if Appearance.validCostume(opts.trait) then spec.costume, spec.trait = opts.trait, true end
  return spec
end

-- The snap2 `app` field (authority): one entry per seat 1..capacity, false
-- for a seat nobody holds. held(seat) -> true when the seat is in the roster;
-- override(seat) -> the CLI choice; trait(seat) -> the seat hero's retail
-- costume catalog id. Entries: { costume, color[, model] }.
function Appearance.seatsField(capacity, defaults, held, override, trait)
  local app = {}
  for seat = 1, capacity do
    if held(seat) then
      local spec = Appearance.resolve(seat, { defaults = defaults, override = override and override(seat),
        trait = trait and trait(seat) })
      app[seat] = { costume = spec.costume, color = spec.color, model = spec.model }
    else
      app[seat] = false
    end
  end
  return app
end

-- The spec a window paints for a seat from the snap2 entry (validated by
-- Messages.validSnap2). No entry (an older authority, an empty seat): the
-- seat default. A costume this build does not know: the default look.
function Appearance.fromWire(seat, entry)
  local spec = Appearance.resolve(seat)
  if type(entry) ~= "table" then return spec end
  if type(entry.costume) == "string" then
    spec.costume = Appearance.validCostume(entry.costume) and entry.costume or "default"
  end
  spec.color = Appearance.color(entry.color) or spec.color
  if type(entry.model) == "string" then spec.model = entry.model end
  return spec
end

-- A short text of a spec (status lines, CLI replies).
function Appearance.describe(spec)
  local c = spec.color or {}
  return ("%s:%d,%d,%d,%d%s"):format(tostring(spec.costume), c[1] or 0, c[2] or 0, c[3] or 0, c[4] or 0,
    spec.trait and ":trait" or "")
end

-- ------------------------------------------------------------ presentation

function Appearance.new()
  return { targets = {}, applied = 0, skipped = 0, textures = 0, outlines = 0, rings = 0, ringsDropped = 0,
    traitKept = 0, modelDeferred = 0, resets = 0, failures = {} }
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function call(st, g, name, args)
  local fn = g[name]
  if type(fn) ~= "function" then return false end
  local ok, result = pcall(fn, args)
  if not ok then
    st.failures[name] = tostring(result):gsub("[%z\1-\31\127]", " "):sub(1, 160)
    return false
  end
  return true, result
end

local function dropRing(st, g, rec)
  if rec and rec.ring then
    if present(g, rec.ring) then call(st, g, "Destroy", { Id = rec.ring }) end
    rec.ring = nil
    st.ringsDropped = st.ringsDropped + 1
  end
end

-- Per view frame, before apply: a new local map load forgets every record
-- without destroying anything (the scene unload destroyed the rings and the
-- ids may already name new Things); a new room instance within the same load
-- removes the rings this module spawned and keeps the texture records of
-- Things that still exist (the own hero).
function Appearance.room(st, g, inst)
  local load = type(g.SessionState) == "table" and g.SessionState.MapLoads or nil
  if st.mapLoad ~= load or st.mapState ~= g.SessionMapState then
    st.targets, st.mapLoad, st.mapState, st.inst = {}, load, g.SessionMapState, inst
    st.resets = st.resets + 1
    return true
  end
  if st.inst ~= inst then
    for id, rec in pairs(st.targets) do
      dropRing(st, g, rec)
      rec.ringFailed = nil
      if not present(g, id) then st.targets[id] = nil end
    end
    st.inst = inst
    return true
  end
  return false
end

local function colorKey(c)
  return c and table.concat(c, ",") or "none"
end

local function spawnRing(st, g, id, color)
  local ring = Appearance.RING
  -- H2TView: a view spawn, passed by the guest gate's spawn watch (D040).
  local ok, ringId = call(st, g, "SpawnObstacle", { Name = ring.obstacle, Group = ring.group, DestinationId = id, H2TView = true })
  if not ok or not present(g, ringId) then return nil end
  local attached = call(st, g, "Attach", { Id = ringId, DestinationId = id })
  if not attached then
    call(st, g, "Destroy", { Id = ringId })
    return nil
  end
  call(st, g, "SetAnimation", { Name = ring.anim, DestinationId = ringId })
  call(st, g, "SetScale", { Id = ringId, Fraction = ring.scale })
  call(st, g, "SetColor", { Id = ringId, Color = color })
  st.rings = st.rings + 1
  return ringId
end

-- Paints spec on Thing id (the own hero: kind "own"; a hero puppet: "puppet").
-- opts.keepTexture: the Thing wears a retail costume trait, its texture is not
-- touched. opts.ring: draw the foot ring. Returns true when engine calls were made.
function Appearance.apply(st, g, id, seat, spec, kind, opts)
  opts = opts or {}
  if not present(g, id) or type(spec) ~= "table" then return false end
  local rec = st.targets[id]
  if not rec then
    -- A fresh Thing wears the default texture (Melinoe_Mesh as spawned / the stock hero).
    rec = { texture = "", outline = nil }
    st.targets[id] = rec
  end
  rec.seen, rec.seat, rec.kind = true, seat, kind
  local texture = opts.keepTexture and "keep" or (Appearance.texture(spec.costume) or "")
  -- The ring needs a view spawn attached to the Thing; without Attach (an
  -- engine stub) there is no ring rather than a spawn made and destroyed.
  local wantRing = opts.ring == true and type(g.Attach) == "function" and type(g.SpawnObstacle) == "function"
  local sig = texture .. "|" .. colorKey(spec.color) .. "|" .. tostring(wantRing)
  if rec.sig == sig and (not wantRing or rec.ringFailed or present(g, rec.ring)) then
    st.skipped = st.skipped + 1
    return false
  end
  rec.ringFailed = nil
  if spec.model ~= nil and rec.model ~= spec.model then
    rec.model = spec.model
    st.modelDeferred = st.modelDeferred + 1
  end
  if opts.keepTexture then
    if rec.sig == nil or not rec.sig:find("^keep|") then st.traitKept = st.traitKept + 1 end
    rec.texture = nil -- the retail trait owns it; repaint ours if the trait goes
  elseif rec.texture ~= texture then
    if call(st, g, "SetThingProperty", { Property = "GrannyTexture", Value = texture, DestinationId = id }) then
      rec.texture = texture
      st.textures = st.textures + 1
    end
  end
  local key = colorKey(spec.color)
  if rec.outline ~= key and spec.color then
    if rec.outline then call(st, g, "RemoveOutline", { Id = id }) end
    local c, o = spec.color, Appearance.OUTLINE
    if call(st, g, "AddOutline", { Id = id, R = c[1], G = c[2], B = c[3], Opacity = o.Opacity * (c[4] / 255),
      Thickness = o.Thickness, Threshold = o.Threshold }) then
      rec.outline = key
      st.outlines = st.outlines + 1
    end
  end
  if rec.ring and (not wantRing or rec.ringColor ~= key or not present(g, rec.ring)) then dropRing(st, g, rec) end
  if wantRing and not rec.ring then
    rec.ring = spawnRing(st, g, id, spec.color)
    rec.ringColor = rec.ring and key or nil
    rec.ringFailed = rec.ring == nil or nil
  end
  -- One attempt per change: a part the engine refused is not retried every
  -- frame (its failure is in the status line); a new look or room retries it.
  rec.sig = sig
  st.applied = st.applied + 1
  return true
end

-- After the frame's apply calls: a target not painted this frame (its puppet
-- left, the own hero changed id) loses its ring and its record.
function Appearance.sweep(st, g)
  for id, rec in pairs(st.targets) do
    if rec.seen then
      rec.seen = nil
    else
      dropRing(st, g, rec)
      st.targets[id] = nil
    end
  end
end

-- The local hero wears a retail costume trait (picked Arachne armour).
function Appearance.ownTrait(g)
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  return Appearance.traitCostume(run and run.Hero) ~= nil
end

function Appearance.ringEnabled(cfg)
  return not (type(cfg) == "table" and cfg.seatRing == false)
end

function Appearance.line(st)
  local count, rings = 0, 0
  local ids = {}
  for id, rec in pairs(st.targets) do
    count = count + 1
    if rec.ring then rings = rings + 1 end
    ids[#ids + 1] = id
  end
  table.sort(ids)
  local parts = {}
  for _, id in ipairs(ids) do
    local rec = st.targets[id]
    parts[#parts + 1] = ("%d:%s:%s:%s"):format(id, tostring(rec.kind), tostring(rec.seat), rec.texture == nil and "trait"
      or (Appearance.costumeOfTexture(rec.texture) or "default"))
  end
  local failures = {}
  for name, why in pairs(st.failures) do failures[#failures + 1] = name .. "=" .. tostring(why):gsub("%s", "_") end
  table.sort(failures)
  return ("appearance targets=%d rings=%d applied=%d skipped=%d textures=%d outlines=%d ringsMade=%d ringsDropped=%d traitKept=%d modelDeferred=%d resets=%d list=%s failures=%s"):format(
    count, rings, st.applied, st.skipped, st.textures, st.outlines, st.rings, st.ringsDropped, st.traitKept,
    st.modelDeferred, st.resets, #parts > 0 and table.concat(parts, ",") or "none",
    #failures > 0 and table.concat(failures, ",") or "none")
end

return Appearance
