-- D100: self-consistent three-stage teleport action:
--   1. Start (disappear): origin TeleportDisappear VFX on a temporary world
--      anchor at the pre-teleport coordinate + stock teleport SFX;
--   2. Move (direct coordinate change): stock Teleport({ Id = id, ... })
--      (automatically increments snap2 entity `tp` and zeroes velocity via
--      WorldView, guaranteeing zero interpolation on guests);
--   3. End (appear): destination ThanatosTeleport (Scale = 0.5) VFX on `id`.
--
-- Pass `opts.silent = true` ONLY for pre-visibility initial room placement
-- where no disappear/appear visual should play.

local TeleportAction = {
  START_FX = "TeleportDisappear",
  END_FX = "ThanatosTeleport",
  END_SCALE = 0.5,
  SOUND = "/SFX/Menu Sounds/ChaosRoomEnterExit",
  ANCHOR_TTL = 1.5,
}

local function finite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function stockId(v)
  return finite(v) and v > 0 and v % 1 == 0 and v <= 9007199254740991
end

local function location(g, id)
  if type(g) ~= "table" or not stockId(id) or type(g.GetLocation) ~= "function" then return nil end
  local ok, pt = pcall(g.GetLocation, { Id = id })
  if ok and type(pt) == "table" then
    local x, y = pt.X or pt.x, pt.Y or pt.y
    if finite(x) and finite(y) then return x, y end
  end
end

local function cleanupAnchor(g, anchorId, ttl)
  if not stockId(anchorId) or type(g.Destroy) ~= "function" then return end
  if type(g.thread) == "function" and type(g.wait) == "function" then
    pcall(g.thread, function()
      pcall(g.wait, ttl or TeleportAction.ANCHOR_TTL)
      if type(g.IdExists) ~= "function" or g.IdExists({ Id = anchorId }) == true then
        pcall(g.Destroy, { Id = anchorId })
      end
    end)
  end
end

-- Stage 1 (Start / Disappear): plays origin vanish VFX at (x, y) on a temporary
-- world anchor (falling back to opts.fallbackId when SpawnObstacle is absent)
-- and plays the stock teleport sound cue.
function TeleportAction.playStartFx(g, x, y, opts)
  if type(g) ~= "table" then return nil end
  opts = type(opts) == "table" and opts or {}
  local startFx = opts.startFx == nil and TeleportAction.START_FX or opts.startFx
  local anchorId
  if startFx and type(g.CreateAnimation) == "function" then
    if finite(x) and finite(y) and type(g.SpawnObstacle) == "function" then
      local spawnArgs = {
        Name = "BlankObstacle",
        Group = opts.group or "Standing",
        LocationX = x,
        LocationY = y,
      }
      if opts.h2tView == true then spawnArgs.H2TView = true end
      local ok, id = pcall(g.SpawnObstacle, spawnArgs)
      if ok and stockId(id) then
        anchorId = id
        pcall(g.CreateAnimation, { Name = startFx, DestinationId = anchorId })
        cleanupAnchor(g, anchorId, opts.anchorTtl)
      end
    end
    if not anchorId and stockId(opts.fallbackId) then
      pcall(g.CreateAnimation, { Name = startFx, DestinationId = opts.fallbackId })
    end
  end
  local sound = opts.sound == nil and TeleportAction.SOUND or opts.sound
  if sound and type(g.PlaySound) == "function" then
    local soundTarget = anchorId or (stockId(opts.fallbackId) and opts.fallbackId or nil)
    pcall(g.PlaySound, { Name = sound, Id = soundTarget })
  end
  return anchorId
end

-- Stage 3 (End / Appear): plays arrival VFX on the teleported entity `id`.
function TeleportAction.playEndFx(g, id, opts)
  if type(g) ~= "table" or not stockId(id) or type(g.CreateAnimation) ~= "function" then return false end
  opts = type(opts) == "table" and opts or {}
  local endFx = opts.endFx == nil and TeleportAction.END_FX or opts.endFx
  if not endFx then return false end
  local args = { Name = endFx, DestinationId = id }
  local scale = opts.endScale == nil and TeleportAction.END_SCALE or opts.endScale
  if finite(scale) and scale > 0 then args.Scale = scale end
  local ok = pcall(g.CreateAnimation, args)
  return ok
end

-- Runs the complete three-stage teleport action for entity `id`:
--   Stage 1: origin disappear VFX + SFX (unless opts.silent == true)
--   Stage 2: direct stock Teleport({ Id = id, ... })
--   Stage 3: destination appear VFX (unless opts.silent == true)
function TeleportAction.run(g, id, destArgs, opts)
  if type(g) ~= "table" then return false, "game unavailable" end
  if not stockId(id) then return false, "invalid entity id" end
  opts = type(opts) == "table" and opts or {}
  local tpFn = type(opts.teleportFn) == "function" and opts.teleportFn or g.Teleport
  if type(tpFn) ~= "function" then return false, "stock Teleport unavailable" end

  local startX, startY = location(g, id)
  local silent = opts.silent == true
  local anchorId
  if not silent then
    anchorId = TeleportAction.playStartFx(g, startX, startY, {
      startFx = opts.startFx,
      sound = opts.sound,
      group = opts.group,
      anchorTtl = opts.anchorTtl,
      h2tView = opts.h2tView,
      fallbackId = id,
    })
  end

  local tpArgs = {}
  if type(destArgs) == "table" then
    for k, v in pairs(destArgs) do tpArgs[k] = v end
  end
  tpArgs.Id = id
  local ok, err = pcall(tpFn, tpArgs)
  if not ok then return false, tostring(err) end

  local endX, endY = location(g, id)
  if not silent then
    TeleportAction.playEndFx(g, id, {
      endFx = opts.endFx,
      endScale = opts.endScale,
    })
  end

  return true, {
    startX = startX,
    startY = startY,
    endX = endX,
    endY = endY,
    anchorId = anchorId,
    silent = silent,
  }
end

return TeleportAction
