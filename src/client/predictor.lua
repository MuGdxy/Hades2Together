-- src/client/predictor.lua
-- D137 v0.2.0 Layer-2a Source-Symmetric Local Seat Predictor (P_p).
--
-- Hard architectural gates (§1.2, §2.1–2.3, §3.3):
--   1. ZERO Leaf-1 peripheral calls: all hardware queries are strictly enclosed in `src/input/phi.lua`.
--   2. True source symmetry (Axiom A1): KB+M, Gamepad, AI, CLI, and ∅ all feed canonical
--      zero-source-tag `Intent` into `Predictor:step(intent, dt)` and share the EXACT same
--      movement, 16-frame cancelable dash, collision feasibility, charge/early-window,
--      24-aspect weapon guards, and bilateral E_HIT / E_HURT contracts.
--   3. Dynamic displacement envelope (§2.1): uses `NetBudget.HERO_BASE_SPEED = 540`,
--      `NetBudget.BLINK_MAX_RANGE = 450` (scaled by H-10 trait modifiers), and authority
--      `E_HERO_FORCE` impulses (e.g. Polyphemus 1100 u/s) so legal dashes/knockbacks
--      never trigger false-positive snapbacks, while collision raymarching prevents wall-clipping.
--   4. Local BLINK prediction for `WeaponDagger5` / `WeaponDaggerBlink` (§2.3).
--   5. Dual-entry Torch early powershot `E_ATK_EARLY_WINDOW(blink|release)` strictly separated
--      from `E_ATK_FIRE` (Astra R2-11).
--   6. Explicit market trade `E_HUB_CLAIM(market_trade: buy|sell_one|sell_all)` (Astra R5-02).
--   7. Bilateral combat: `E_HIT` carries full `triggerArgs` (never final HP/damage), and
--      `E_HURT` carries monotonic `hurtId` + shared authority `sourceActionSeq`.

local function loadMod(relPath, reqName)
  if type(import) == "function" then
    return import(relPath)
  end
  return require(reqName)
end

local NetBudget = loadMod("protocol/net_budget.lua", "src.protocol.net_budget")
local Messages = loadMod("protocol/messages.lua", "src.protocol.messages")
local Phi = loadMod("input/phi.lua", "src.input.phi")
local SjsonLoader = loadMod("core/sjson_loader.lua", "src.core.sjson_loader")

local DEFAULT_SJSON = nil
local function getDefaultSjson()
  if not DEFAULT_SJSON then
    DEFAULT_SJSON = SjsonLoader.new({ includeDefaults = true })
  end
  return DEFAULT_SJSON
end

local MAX_RECENT_FIRES = 32
local MAX_PROJ_ACTION_MAP = 128

local Predictor = {}
Predictor.__index = Predictor

local floor = math.floor
local sqrt = math.sqrt
local max = math.max
local min = math.min
local abs = math.abs

local function round4(v)
  local r = floor(v * 10000 + 0.5) / 10000
  return r == 0 and 0 or r
end

local function finite(v)
  return type(v) == "number" and v == v and abs(v) < math.huge
end

-- Weapons whose damaging entities are authority-owned persistent fields / parabolic
-- shells (D137 §3.3 Row 2): client P_p MUST NOT emit E_HIT for these.
Predictor.AUTHORITY_PERSISTENT_WEAPONS = {
  WeaponCast = true,
  WeaponCastStorm = true,
  WeaponLob = true,
  WeaponSpellSummon = true,
}

-- Weapons that perform local BLINK backstab/teleport prediction (§2.3)
Predictor.LOCAL_BLINK_ATTACK_WEAPONS = {
  WeaponDagger5 = true,
  WeaponDaggerBlink = true,
}

-- Weapons with dual-entry Torch early powershot window (Astra R2-11)
Predictor.TORCH_WEAPONS = {
  WeaponTorch = true,
  WeaponTorchSpecial = true,
}

-- Aspect-specific guard metadata across all 6 primary weapons (24 aspects, §2.3)
Predictor.WEAPON_GUARDS = {
  -- Staff (4 aspects)
  WeaponStaffSwing = { family = "staff", supportsTargetPoint = false, supportsCharge = true },
  WeaponStaffBall = { family = "staff", supportsTargetPoint = true, supportsCharge = true },
  -- Dagger / Sister Blades (4 aspects)
  WeaponDagger = { family = "dagger", supportsMarkedTargets = true, supportsCharge = true },
  WeaponDagger5 = { family = "dagger", localBlink = true, supportsMarkedTargets = true },
  WeaponDaggerBlink = { family = "dagger", localBlink = true, supportsMarkedTargets = true },
  WeaponDaggerThrow = { family = "dagger", supportsMarkedTargets = true, supportsCharge = true },
  -- Lob / Argent Skull (4 aspects)
  WeaponLob = { family = "lob", authorityPersistent = true, supportsContinuousCharge = true },
  WeaponLobSpecial = { family = "lob", locomotionEndOnBlock = true, supportsContinuousCharge = true },
  -- Torch / Umbral Flames (4 aspects)
  WeaponTorch = { family = "torch", dualEarlyWindow = true, resetFireOnRelease = true, supportsMarkedTargets = true },
  WeaponTorchSpecial = { family = "torch", dualEarlyWindow = true, resetFireOnRelease = true },
  -- Axe / Moonstone Axe (4 aspects)
  WeaponAxe = { family = "axe", supportsCharge = true },
  WeaponAxeBlock2 = { family = "axe", blockHoldChannel = "block" },
  WeaponAxeSpin = { family = "axe", spinRelease = true, supportsCharge = true },
  -- Suit / Black Coat (4 aspects)
  WeaponSuit = { family = "suit", supportsCharge = true, shieldOnCharge = true },
  WeaponSuitCharged = { family = "suit", supportsTargetStack = true, supportsCharge = true },
  WeaponSkullImpulse = { family = "suit", locomotionEndOnBlock = true },
  -- Spells / Hex
  WeaponSpellLaser = { family = "hex", aimTargetChannel = "hex" },
  WeaponBlink = { family = "dash", localBlink = true },
}

-- ---- Dynamic Displacement Envelope (§2.1) ---------------------------------

-- Computes maximum legal displacement for a simulation step dt under mode,
-- active effects, H-10 blink modifiers, and authority-granted E_HERO_FORCE impulses.
function Predictor.maxDisplacementForStep(mode, dt, opts)
  opts = type(opts) == "table" and opts or {}
  local stepDt = (finite(dt) and dt > 0) and dt or NetBudget.SIM_DT
  local eta = finite(opts.eta) and opts.eta >= 0 and opts.eta or 0.10
  local speedMul = finite(opts.speedMul) and opts.speedMul > 0 and opts.speedMul or 1.0
  local baseSpeed = NetBudget.HERO_BASE_SPEED * speedMul
  if mode == "sprint" then
    baseSpeed = baseSpeed * (finite(opts.sprintMul) and opts.sprintMul or 1.25)
  elseif mode == "downed" then
    baseSpeed = 0
  end

  local dBlink = 0
  if opts.isBlink == true or mode == "blink" then
    local blinkMul = finite(opts.blinkRangeMul) and opts.blinkRangeMul > 0 and opts.blinkRangeMul or 1.0
    dBlink = NetBudget.BLINK_MAX_RANGE * blinkMul
  end

  local dForce = 0
  if type(opts.activeForces) == "table" then
    for i = 1, #opts.activeForces do
      local f = opts.activeForces[i]
      if type(f) == "table" then
        local fSpeed = sqrt((f.vx or 0) ^ 2 + (f.vy or 0) ^ 2)
        local fImp = finite(f.impulse) and f.impulse or 0
        dForce = dForce + max(fSpeed, fImp) * stepDt * (1 + eta)
      end
    end
  elseif finite(opts.forceSpeed) and opts.forceSpeed > 0 then
    dForce = opts.forceSpeed * stepDt * (1 + eta)
  end

  return baseSpeed * stepDt * (1 + eta) + dBlink + dForce
end

function Predictor.validatePoseDisplacement(prevPose, nextPose, dt, opts)
  if type(prevPose) ~= "table" or type(nextPose) ~= "table" then
    return false, 0, 0
  end
  local dx = (nextPose.x or 0) - (prevPose.x or 0)
  local dy = (nextPose.y or 0) - (prevPose.y or 0)
  local dist = sqrt(dx * dx + dy * dy)
  local maxAllowed = Predictor.maxDisplacementForStep(nextPose.mode or "walk", dt, opts)
  return dist <= maxAllowed + 1e-6, dist, maxAllowed
end

-- ---- Constructor ----------------------------------------------------------

function Predictor.new(opts)
  opts = type(opts) == "table" and opts or {}

  local isBlockedFn = type(opts.isBlocked) == "function" and opts.isBlocked or nil

  return setmetatable({
    seat = opts.seat or 1,
    seatGen = opts.seatGen or 1,
    roomInst = opts.roomInst or 1,
    tpEpoch = opts.tpEpoch or 0,
    viewTick = opts.viewTick or 0,
    clientTime = opts.clientTime or 0,
    ackSnapTick = opts.ackSnapTick or 0,

    x = opts.x or 0,
    y = opts.y or 0,
    z = opts.z or 0,
    angle = opts.angle or 0,
    vx = opts.vx or 0,
    vy = opts.vy or 0,
    vz = opts.vz or 0,
    mode = opts.mode or "idle",

    weaponName = opts.weaponName or "WeaponStaffSwing",
    specialWeapon = opts.specialWeapon or "WeaponStaffBall",
    castWeapon = opts.castWeapon or "WeaponCast",
    hexWeapon = opts.hexWeapon or "WeaponSpellLaser",
    aspectName = opts.aspectName,

    moveSpeed = opts.moveSpeed or NetBudget.HERO_BASE_SPEED,
    speedMultiplier = opts.speedMultiplier or 1.0,
    sprintMultiplier = opts.sprintMultiplier or 1.25,
    blinkRangeMultiplier = opts.blinkRangeMultiplier or 1.0,
    backstabDistance = opts.backstabDistance or 95,
    earlyWindowDurationSec = opts.earlyWindowDurationSec or 0.35,

    dashRemainingSec = 0,
    dashActionId = nil,
    iframeRemainingSec = 0,
    moveLockRemainingSec = 0,
    moveSlowRemainingSec = 0,
    moveSlowMul = 1.0,
    sprintActive = false,
    downed = opts.downed == true,

    activeForces = {},
    targetPositions = type(opts.targetPositions) == "table" and opts.targetPositions or {},
    isBlocked = isBlockedFn,

    charge = {
      active = false,
      actionId = nil,
      weaponName = nil,
      stage = 0,
      value = 0,
      elapsedSec = 0,
      perfectStart = 0.35,
      perfectEnd = 0.50,
    },
    earlyWindow = nil,

    holds = {
      cast = false,
      use = false,
      sprint = false,
      hex = false,
      block = false,
      exorcismL = false,
      exorcismR = false,
    },

    -- Monotonic per-seat sequence generators
    nextActionId = 0,
    nextHoldSeq = 0,
    nextHitSeq = 0,
    nextHurtId = 0,
    nextOpId = 0,
    nextOpToken = 0,
    nextSessionId = 0,
    nextVoteId = 0,
    nextUplinkVersion = 0,

    sjson = opts.sjson or getDefaultSjson(),
    lastFireActionId = nil,
    activeFires = {},
    recentFires = {},
    fireSeq = 0,
    projectileActionMap = {},
    projectileActionOrder = {},
    pendingEvents = {},
  }, Predictor)
end

-- ---- Envelope & Message Helpers -------------------------------------------

function Predictor:makeEnv()
  return Messages.env(
    self.seat,
    self.seatGen,
    self.roomInst,
    self.tpEpoch,
    self.viewTick,
    round4(self.clientTime)
  )
end

function Predictor:nextId(field)
  self[field] = (self[field] or 0) + 1
  return self[field]
end

local function routeOf(msg)
  return Messages.D137_LANE[msg.t] or NetBudget.LANE_EVENT
end

local function pushValidated(outEvents, outRouted, msg)
  if not Messages.validateD137(msg) then
    error("Predictor produced invalid D137 message: " .. tostring(msg and msg.t), 2)
  end
  outEvents[#outEvents + 1] = msg
  outRouted[#outRouted + 1] = { msg = msg, lane = routeOf(msg) }
  return msg
end

-- ---- Authority Sync / Teleport / Force Inputs -----------------------------

function Predictor:clearPendingEvents()
  self.pendingEvents = {}
end

function Predictor:queueEvent(msg)
  if type(msg) ~= "table" or not Messages.validateD137(msg) then
    return false, "invalid_d137_event"
  end
  self.pendingEvents = self.pendingEvents or {}
  self.pendingEvents[#self.pendingEvents + 1] = msg
  return true
end

function Predictor:drainPendingEvents()
  local queued = self.pendingEvents
  if type(queued) ~= "table" or #queued == 0 then
    return {}
  end
  self.pendingEvents = {}
  local out = {}
  for i = 1, #queued do
    local msg = queued[i]
    local env = type(msg) == "table" and msg.env or nil
    if type(env) == "table"
      and env.roomInst == self.roomInst
      and env.seatGen == self.seatGen
      and env.seat == self.seat then
      out[#out + 1] = msg
    end
  end
  return out
end

function Predictor:setCollisionProbe(isBlockedFn)
  if type(isBlockedFn) == "function" then
    self.isBlocked = isBlockedFn
    return true
  end
  return false
end

function Predictor:anchorPose(x, y, angle, z)
  local updated = false
  if finite(x) then self.x = x; updated = true end
  if finite(y) then self.y = y; updated = true end
  if finite(z) then self.z = z; updated = true end
  if finite(angle) then self.angle = angle % 360; updated = true end
  if updated then
    self.vx, self.vy, self.vz = 0, 0, 0
  end
  return updated
end

function Predictor:syncHeroConfig(cfg)
  if type(cfg) ~= "table" then return false end
  if type(cfg.weaponName) == "string" and cfg.weaponName ~= "" then
    self.weaponName = cfg.weaponName
  end
  if type(cfg.specialWeapon) == "string" and cfg.specialWeapon ~= "" then
    self.specialWeapon = cfg.specialWeapon
  end
  if type(cfg.castWeapon) == "string" and cfg.castWeapon ~= "" then
    self.castWeapon = cfg.castWeapon
  end
  if type(cfg.hexWeapon) == "string" and cfg.hexWeapon ~= "" then
    self.hexWeapon = cfg.hexWeapon
  end
  if type(cfg.aspectName) == "string" and cfg.aspectName ~= "" then
    self.aspectName = cfg.aspectName
  end
  if finite(cfg.speedMultiplier) and cfg.speedMultiplier > 0 then
    self.speedMultiplier = cfg.speedMultiplier
  end
  if finite(cfg.sprintMultiplier) and cfg.sprintMultiplier > 0 then
    self.sprintMultiplier = cfg.sprintMultiplier
  end
  if finite(cfg.blinkRangeMultiplier) and cfg.blinkRangeMultiplier > 0 then
    self.blinkRangeMultiplier = cfg.blinkRangeMultiplier
  end
  return true
end

function Predictor:setRoomContext(roomInst, seatGen, tpEpoch)
  local roomChanged, genChanged, tpChanged = false, false, false
  if type(roomInst) == "number" and roomInst >= 1 then
    local nextInst = floor(roomInst)
    if nextInst ~= self.roomInst then
      self.roomInst = nextInst
      roomChanged = true
    end
  end
  if type(seatGen) == "number" and seatGen >= 1 then
    local nextGen = floor(seatGen)
    if nextGen ~= self.seatGen then
      self.seatGen = nextGen
      genChanged = true
    end
  end
  if type(tpEpoch) == "number" and tpEpoch >= 0 then
    local nextTp = floor(tpEpoch)
    if nextTp ~= self.tpEpoch then
      self.tpEpoch = nextTp
      tpChanged = true
    end
  end
  if roomChanged or genChanged then
    self:clearPendingEvents()
    self._reboundedRoomInst = nil
    self.activeFires = {}
    self.recentFires = {}
    self.projectileActionMap = {}
    self.projectileActionOrder = {}
    self.lastFireActionId = nil
    if type(self.charge) == "table" then
      self.charge.active = false
      self.charge.actionId = nil
      self.charge.weaponName = nil
      self.charge.stage = 0
      self.charge.value = 0
      self.charge.elapsedSec = 0
    end
    self.earlyWindow = nil
    self.dashRemainingSec = 0
    self.dashActionId = nil
    self.iframeRemainingSec = 0
    self.moveLockRemainingSec = 0
    self.moveSlowRemainingSec = 0
    self.moveSlowMul = 1.0
    self.activeForces = {}
  elseif tpChanged then
    self:clearPendingEvents()
    self.dashRemainingSec = 0
    self.activeForces = {}
  end
  return roomChanged or genChanged or tpChanged
end

function Predictor:setAckSnapTick(tick)
  if type(tick) == "number" and tick >= 0 then
    self.ackSnapTick = floor(tick)
  end
end

function Predictor:syncTargets(ents)
  if type(ents) ~= "table" then return end
  local map = {}
  for i = 1, #ents do
    local e = ents[i]
    if type(e) == "table" and finite(e.x) and finite(e.y) then
      local key = type(e.id) == "number" and floor(e.id) or (type(e.entityKey) == "number" and floor(e.entityKey) or nil)
      if key and key > 0 then
        map[key] = { x = e.x, y = e.y, angle = finite(e.a) and e.a or (finite(e.angle) and e.angle or 0) }
      end
    end
  end
  self.targetPositions = map
end

function Predictor:applyHeroForce(forceMsg)
  if type(forceMsg) ~= "table" or not Messages.validEHeroForce(forceMsg) then
    return false, "invalid_hero_force"
  end
  local dur = finite(forceMsg.durationSec) and forceMsg.durationSec > 0 and forceMsg.durationSec or 0.25
  self.activeForces[#self.activeForces + 1] = {
    forceId = forceMsg.forceId,
    vx = forceMsg.vx,
    vy = forceMsg.vy,
    vz = forceMsg.vz or 0,
    impulse = forceMsg.impulse or sqrt(forceMsg.vx * forceMsg.vx + forceMsg.vy * forceMsg.vy),
    remainingSec = dur,
  }
  return true
end

-- Authority teleport / rejection snapback (H-02 tpEpoch strictly supersedes local pose;
-- enforces strict lexicographical (seatGen, roomInst, tpEpoch) ordering to reject stale rebounds).
function Predictor:reconcileTeleport(authPose, newTpEpoch)
  local env = type(authPose) == "table" and type(authPose.env) == "table" and authPose.env or nil
  local targetRoom = env and type(env.roomInst) == "number" and env.roomInst >= 1 and floor(env.roomInst) or nil
  local targetGen = env and type(env.seatGen) == "number" and env.seatGen >= 1 and floor(env.seatGen) or nil
  local targetTp = type(newTpEpoch) == "number" and newTpEpoch >= 0 and floor(newTpEpoch)
    or (env and type(env.tpEpoch) == "number" and env.tpEpoch >= 0 and floor(env.tpEpoch))
    or nil
  -- Lexicographical (seatGen, roomInst, tpEpoch) guard:
  --   1. targetGen < self.seatGen -> reject stale connection generation.
  --   2. targetGen == self.seatGen and targetRoom < self.roomInst -> reject stale old-room rebound.
  --   3. Same seatGen and same roomInst and targetTp <= self.tpEpoch -> reject stale/duplicate epoch.
  if targetGen ~= nil and targetGen < self.seatGen then
    return false
  end
  local sameGen = (targetGen == nil or targetGen == self.seatGen)
  if sameGen and targetRoom ~= nil and targetRoom < self.roomInst then
    return false
  end
  local sameRoom = sameGen and (targetRoom == nil or targetRoom == self.roomInst)
  if sameRoom and (targetTp == nil or targetTp <= self.tpEpoch) then
    return false
  end
  local contextChanged = (targetRoom ~= nil and targetRoom ~= self.roomInst)
    or (targetGen ~= nil and targetGen ~= self.seatGen)
  if targetRoom ~= nil then self.roomInst = targetRoom end
  if targetGen ~= nil then self.seatGen = targetGen end
  if targetTp ~= nil then self.tpEpoch = targetTp end
  if type(authPose) == "table" then
    if finite(authPose.x) then self.x = authPose.x end
    if finite(authPose.y) then self.y = authPose.y end
    if finite(authPose.z) then self.z = authPose.z end
    local ang = finite(authPose.angle) and authPose.angle or (finite(authPose.aimAngle) and authPose.aimAngle or nil)
    if ang ~= nil then self.angle = ang % 360 end
  end
  self.vx, self.vy, self.vz = 0, 0, 0
  self.dashRemainingSec = 0
  self.activeForces = {}
  self:clearPendingEvents()
  self._reboundedRoomInst = self.roomInst
  if contextChanged then
    self.activeFires = {}
    self.lastFireActionId = nil
    if type(self.charge) == "table" then
      self.charge.active = false
      self.charge.actionId = nil
      self.charge.weaponName = nil
      self.charge.stage = 0
      self.charge.value = 0
      self.charge.elapsedSec = 0
    end
    self.earlyWindow = nil
    self.dashActionId = nil
    self.iframeRemainingSec = 0
  end
  return true
end

-- ---- Collision Feasibility (shared identically by KB+M, Gamepad, AI, CLI) -

function Predictor:resolveMovePosition(targetX, targetY)
  if not self.isBlocked then
    return round4(targetX), round4(targetY), false
  end
  local function march(sx, sy, tx, ty)
    local mdx = tx - sx
    local mdy = ty - sy
    local mdist = sqrt(mdx * mdx + mdy * mdy)
    if mdist < 1e-6 then
      return sx, sy, false
    end
    local steps = max(1, math.ceil(mdist / 24))
    local lx, ly = sx, sy
    for i = 1, steps do
      local t = i / steps
      local px = sx + mdx * t
      local py = sy + mdy * t
      if self.isBlocked(px, py) then
        return lx, ly, true
      end
      lx, ly = px, py
    end
    return tx, ty, false
  end

  local dx = targetX - self.x
  local dy = targetY - self.y
  local fx, fy, hit = march(self.x, self.y, targetX, targetY)
  if not hit then
    return round4(fx), round4(fy), false
  end
  -- Axis-separated wall slide when diagonal movement hits a barrier: keep blocked axis
  -- outside the obstacle while sliding smoothly along the unblocked axis.
  if abs(dx) > 1e-6 and abs(dy) > 1e-6 then
    local sxY, syY = march(fx, fy, fx, targetY)
    local sxX, syX = march(fx, fy, targetX, fy)
    local gainY = (sxY - fx) ^ 2 + (syY - fy) ^ 2
    local gainX = (sxX - fx) ^ 2 + (syX - fy) ^ 2
    if gainY >= gainX and gainY > 1e-9 then
      fx, fy = sxY, syY
    elseif gainX > 1e-9 then
      fx, fy = sxX, syX
    end
  end
  return round4(fx), round4(fy), true
end

-- ---- Internal Dash / Weapon Transitions -----------------------------------

function Predictor:isInvulnerable()
  return self.iframeRemainingSec > 0
end

local function cancelDashIframes(self, outEvents, outRouted, emitLocomotionEnd)
  local wasDashing = self.dashRemainingSec > 0 or self.iframeRemainingSec > 0
  self.iframeRemainingSec = 0
  self.dashRemainingSec = 0
  if wasDashing and emitLocomotionEnd then
    local actId = self.dashActionId or self:nextId("nextActionId")
    self.dashActionId = nil
    pushValidated(outEvents, outRouted, Messages.eAtkLocomotionEnd(self:makeEnv(), {
      actionId = actId,
      weaponName = "WeaponBlink",
      blocked = false,
      continueSprint = false,
      canceled = true,
      endPose = { x = round4(self.x), y = round4(self.y), z = round4(self.z), angle = round4(self.angle) },
    }))
    if self.holds.sprint then
      self.holds.sprint = false
      self.sprintActive = false
      pushValidated(outEvents, outRouted, Messages.eHold(self:makeEnv(), {
        holdSeq = self:nextId("nextHoldSeq"),
        channel = "sprint",
        pressed = false,
        reason = "sprint_cancel",
      }))
    end
  end
end

local function computeBlinkLanding(self, desiredDist, aimAngle, targetPoint, markedTargetKeys, isBackstab)
  local maxRange = NetBudget.BLINK_MAX_RANGE * self.blinkRangeMultiplier
  local targetX, targetY

  if isBackstab and type(markedTargetKeys) == "table" and markedTargetKeys[1] then
    local tgt = self.targetPositions[markedTargetKeys[1]]
    if type(tgt) == "table" and finite(tgt.x) and finite(tgt.y) then
      -- Land behind the target along hero -> target vector (BackstabDistance)
      local dx, dy = tgt.x - self.x, tgt.y - self.y
      local d = sqrt(dx * dx + dy * dy)
      if d > 1e-4 then
        local ux, uy = dx / d, dy / d
        local totalDist = min(maxRange, d + self.backstabDistance)
        targetX = self.x + ux * totalDist
        targetY = self.y + uy * totalDist
        aimAngle = Phi.angleFromVector(-ux, -uy) or aimAngle
      end
    end
  end

  if targetX == nil then
    if type(targetPoint) == "table" and finite(targetPoint.x) and finite(targetPoint.y) then
      local dx, dy = targetPoint.x - self.x, targetPoint.y - self.y
      local d = sqrt(dx * dx + dy * dy)
      if d > 1e-4 then
        local clamped = min(maxRange, min(d, desiredDist or maxRange))
        targetX = self.x + (dx / d) * clamped
        targetY = self.y + (dy / d) * clamped
      end
    end
  end

  if targetX == nil then
    local ux, uy = Phi.vectorFromAngle(aimAngle or self.angle)
    local clamped = min(maxRange, desiredDist or NetBudget.BLINK_BASE_RANGE)
    targetX = self.x + (ux or 1) * clamped
    targetY = self.y + (uy or 0) * clamped
  end

  local landX, landY, blocked = self:resolveMovePosition(targetX, targetY)
  return {
    x = landX,
    y = landY,
    z = round4(self.z),
    angle = round4((aimAngle or self.angle) % 360),
  }, blocked
end

local function resolveWeaponForAction(self, act)
  if type(act.weaponName) == "string" and act.weaponName ~= "" then
    return act.weaponName
  end
  if act.slot == "special" then return self.specialWeapon end
  if act.slot == "cast" then return self.castWeapon end
  if act.slot == "hex" then return self.hexWeapon end
  return self.weaponName
end

-- ---- Core Step: Intent -> Validated D137 Boundary Sequence ----------------

function Predictor:step(intent, dt, opts)
  intent = intent or Phi.empty()
  local okIntent, intentErr = Phi.validateIntent(intent)
  if not okIntent then
    error("Predictor.step rejected non-canonical intent: " .. tostring(intentErr), 2)
  end

  opts = type(opts) == "table" and opts or {}
  local stepDt = (finite(dt) and dt > 0) and dt or NetBudget.SIM_DT
  self.clientTime = self.clientTime + stepDt
  self.viewTick = type(opts.viewTick) == "number" and floor(opts.viewTick) or (self.viewTick + 1)
  if type(opts.ackSnapTick) == "number" then
    self.ackSnapTick = floor(opts.ackSnapTick)
  end

  local outEvents = {}
  local outRouted = {}

  -- Update facing from aimAngle or movement vector
  local mx, my = intent.move.x, intent.move.y
  local moving = (mx ~= 0 or my ~= 0)
  if finite(intent.aimAngle) then
    self.angle = round4(intent.aimAngle % 360)
  elseif moving then
    local moveAng = Phi.angleFromVector(mx, my)
    if moveAng then self.angle = round4(moveAng) end
  end

  -- Step active dash & 16-frame cancelable invulnerability window
  if self.iframeRemainingSec > 0 then
    self.iframeRemainingSec = self.iframeRemainingSec - stepDt
    if self.iframeRemainingSec <= 1e-4 then
      self.iframeRemainingSec = 0
    end
  end
  if self.dashRemainingSec > 0 then
    self.dashRemainingSec = self.dashRemainingSec - stepDt
    if self.dashRemainingSec <= 1e-4 then
      self.dashRemainingSec = 0
    end
  end
  if (self.moveLockRemainingSec or 0) > 0 then
    self.moveLockRemainingSec = self.moveLockRemainingSec - stepDt
    if self.moveLockRemainingSec <= 1e-4 then
      self.moveLockRemainingSec = 0
    end
  end
  if (self.moveSlowRemainingSec or 0) > 0 then
    self.moveSlowRemainingSec = self.moveSlowRemainingSec - stepDt
    if self.moveSlowRemainingSec <= 1e-4 then
      self.moveSlowRemainingSec = 0
      self.moveSlowMul = 1.0
    end
  end

  -- Step charge elapsed time if charging
  if self.charge.active then
    self.charge.elapsedSec = self.charge.elapsedSec + stepDt
  end

  -- 1. Process discrete semantic actions
  local didBlinkThisStep = false
  local blinkBlockedThisStep = false
  local handledSprintHold = false

  for i = 1, #intent.actions do
    local act = intent.actions[i]
    local kind = act.kind

    if kind == "dash" then
      if self.dashRemainingSec <= 0 or act.force == true then
        local dashId = self:nextId("nextActionId")
        self.dashActionId = dashId
        self.dashRemainingSec = NetBudget.BLINK_DURATION_SEC
        self.iframeRemainingSec = NetBudget.DASH_IFRAME_MS / 1000.0
        -- Retail Hades II dash-cancel clears active weapon root / self-slow windows
        self.moveLockRemainingSec = 0
        self.moveSlowRemainingSec = 0
        self.moveSlowMul = 1.0
        local dashAngle = finite(act.aimAngle) and act.aimAngle
          or (moving and Phi.angleFromVector(mx, my))
          or self.angle
        local desiredDist = finite(act.distance) and act.distance or NetBudget.BLINK_BASE_RANGE
        local origin = { x = round4(self.x), y = round4(self.y), z = round4(self.z) }
        local landing, blocked = computeBlinkLanding(self, desiredDist, dashAngle, act.targetPoint, nil, false)
        self.x, self.y, self.z, self.angle = landing.x, landing.y, landing.z, landing.angle
        self.mode = "blink"
        didBlinkThisStep = true
        blinkBlockedThisStep = blocked

        pushValidated(outEvents, outRouted, Messages.eAtkFire(self:makeEnv(), {
          actionId = dashId,
          weaponName = "WeaponBlink",
          chargeStage = 0,
          chargeValue = 0,
          isPerfectCharge = false,
          origin = origin,
          aimAngle = round4(dashAngle % 360),
          blinkLandingPose = landing,
        }))

        -- Astra R2-11: Torch dual-entry early powershot window on WeaponBlink
        if Predictor.TORCH_WEAPONS[self.weaponName] and act.suppressEarlyWindow ~= true then
          local winId = self:nextId("nextActionId")
          local startSec = round4(self.clientTime)
          local endSec = round4(self.clientTime + self.earlyWindowDurationSec)
          self.earlyWindow = { actionId = winId, triggerKind = "blink", startSec = startSec, endSec = endSec }
          pushValidated(outEvents, outRouted, Messages.eAtkEarlyWindow(self:makeEnv(), {
            actionId = winId,
            weaponName = self.weaponName,
            triggerKind = "blink",
            windowStartSec = startSec,
            windowEndSec = endSec,
          }))
        end
      end

    elseif kind == "attack_start" then
      cancelDashIframes(self, outEvents, outRouted, self.dashRemainingSec > 0)
      local actId = self:nextId("nextActionId")
      local wpn = resolveWeaponForAction(self, act)
      if self.sjson and type(self.sjson.getWeaponMovePolicy) == "function" then
        local pol = self.sjson:getWeaponMovePolicy(wpn)
        if pol and not pol.isBlink then
          if (pol.rootSec or 0) > 0 then
            self.moveLockRemainingSec = math.max(self.moveLockRemainingSec or 0, pol.rootSec)
          elseif (pol.slowSec or 0) > 0 and (pol.speedMul or 1) < 1 then
            self.moveSlowRemainingSec = math.max(self.moveSlowRemainingSec or 0, pol.slowSec)
            self.moveSlowMul = pol.speedMul
          end
        end
      end
      self.charge = {
        active = true,
        actionId = actId,
        weaponName = wpn,
        stage = act.chargeStage or 0,
        value = 0,
        elapsedSec = 0,
        perfectStart = act.perfectStart or 0.35,
        perfectEnd = act.perfectEnd or 0.50,
      }
      pushValidated(outEvents, outRouted, Messages.eAtkChargeStart(self:makeEnv(), {
        actionId = actId,
        weaponName = wpn,
        chargeStage = self.charge.stage,
        origin = { x = round4(self.x), y = round4(self.y), z = round4(self.z) },
        aimAngle = round4(self.angle),
        targetPoint = act.targetPoint or intent.aimPoint,
        targetStack = act.targetStack or intent.targetStack,
        markedTargetKeys = act.markedTargetKeys or intent.markedTargetKeys,
      }))

    elseif kind == "attack_charge" then
      local actId = (self.charge.active and self.charge.actionId) or self:nextId("nextActionId")
      local wpn = (self.charge.active and self.charge.weaponName) or resolveWeaponForAction(self, act)
      local stage = act.chargeStage or (self.charge.stage + 1)
      local value = finite(act.chargeValue) and act.chargeValue or round4(self.charge.elapsedSec)
      self.charge.active = true
      self.charge.actionId = actId
      self.charge.weaponName = wpn
      self.charge.stage = stage
      self.charge.value = value
      pushValidated(outEvents, outRouted, Messages.eAtkChargeStage(self:makeEnv(), {
        actionId = actId,
        weaponName = wpn,
        chargeStage = stage,
        chargeValue = value,
        targetPoint = act.targetPoint or intent.aimPoint,
        targetStack = act.targetStack or intent.targetStack,
        markedTargetKeys = act.markedTargetKeys or intent.markedTargetKeys,
      }))

    elseif kind == "attack_fire" then
      -- Canceling active dash immediately truncates Cancelable=true 16-frame invuln
      cancelDashIframes(self, outEvents, outRouted, self.dashRemainingSec > 0)
      local wpn = resolveWeaponForAction(self, act)
      if self.sjson and type(self.sjson.getWeaponMovePolicy) == "function" then
        local pol = self.sjson:getWeaponMovePolicy(wpn)
        if pol and not pol.isBlink then
          if (pol.rootSec or 0) > 0 then
            self.moveLockRemainingSec = math.max(self.moveLockRemainingSec or 0, pol.rootSec)
          elseif (pol.slowSec or 0) > 0 and (pol.speedMul or 1) < 1 then
            self.moveSlowRemainingSec = math.max(self.moveSlowRemainingSec or 0, pol.slowSec)
            self.moveSlowMul = pol.speedMul
          end
        end
      end
      local actId = (self.charge.active and self.charge.weaponName == wpn and self.charge.actionId)
        or self:nextId("nextActionId")
      local chargeStage = act.chargeStage ~= nil and act.chargeStage or (self.charge.active and self.charge.stage or 0)
      local chargeValue = finite(act.chargeValue) and act.chargeValue or (self.charge.active and self.charge.value or 0)
      local isPerfect = act.isPerfectCharge == true
        or (self.charge.active and self.charge.elapsedSec >= self.charge.perfectStart and self.charge.elapsedSec <= self.charge.perfectEnd)
      self.charge.active = false

      local origin = { x = round4(self.x), y = round4(self.y), z = round4(self.z) }
      local aimAng = round4((finite(act.aimAngle) and act.aimAngle or self.angle) % 360)
      local marked = act.markedTargetKeys or intent.markedTargetKeys
      local stack = act.targetStack or intent.targetStack
      local guard = Predictor.WEAPON_GUARDS[wpn]
      local tgtPoint = act.targetPoint or (guard and guard.supportsTargetPoint and intent.aimPoint) or nil
      local blinkLanding = nil

      -- D137 §2.3: WeaponDagger5 / WeaponDaggerBlink local BLINK prediction
      if Predictor.LOCAL_BLINK_ATTACK_WEAPONS[wpn] then
        local landing, blocked = computeBlinkLanding(
          self,
          finite(act.distance) and act.distance or NetBudget.BLINK_MAX_RANGE,
          aimAng,
          tgtPoint,
          marked,
          true
        )
        self.x, self.y, self.z, self.angle = landing.x, landing.y, landing.z, landing.angle
        blinkLanding = landing
        didBlinkThisStep = true
        blinkBlockedThisStep = blocked
      end

      self:recordFireEntry(actId, wpn, {
        origin = origin,
        aimAngle = aimAng,
        fireTime = self.clientTime,
        tick = self.viewTick,
        authorityPersistent = Predictor.AUTHORITY_PERSISTENT_WEAPONS[wpn] == true,
      })

      pushValidated(outEvents, outRouted, Messages.eAtkFire(self:makeEnv(), {
        actionId = actId,
        weaponName = wpn,
        chargeStage = chargeStage,
        chargeValue = chargeValue,
        isPerfectCharge = isPerfect,
        origin = origin,
        aimAngle = aimAng,
        targetPoint = tgtPoint,
        targetStack = stack,
        markedTargetKeys = marked,
        blinkLandingPose = blinkLanding,
      }))

    elseif kind == "attack_cancel" then
      local actId = (self.charge.active and self.charge.actionId) or self:nextId("nextActionId")
      local wpn = (self.charge.active and self.charge.weaponName) or resolveWeaponForAction(self, act)
      self.charge.active = false
      pushValidated(outEvents, outRouted, Messages.eAtkChargeCancel(self:makeEnv(), {
        actionId = actId,
        weaponName = wpn,
      }))

    elseif kind == "attack_release" then
      local actId = (self.charge.active and self.charge.actionId) or self.lastFireActionId or self:nextId("nextActionId")
      local wpn = resolveWeaponForAction(self, act)
      self.charge.active = false
      pushValidated(outEvents, outRouted, Messages.eAtkRelease(self:makeEnv(), {
        actionId = actId,
        weaponName = wpn,
      }))
      -- Astra R2-11: Torch Attack2 release opens early powershot window WITHOUT firing
      if Predictor.TORCH_WEAPONS[wpn] and act.openEarlyWindow ~= false then
        local winId = self:nextId("nextActionId")
        local startSec = round4(self.clientTime)
        local endSec = round4(self.clientTime + self.earlyWindowDurationSec)
        self.earlyWindow = { actionId = winId, triggerKind = "release", startSec = startSec, endSec = endSec }
        pushValidated(outEvents, outRouted, Messages.eAtkEarlyWindow(self:makeEnv(), {
          actionId = winId,
          weaponName = wpn,
          triggerKind = "release",
          windowStartSec = startSec,
          windowEndSec = endSec,
        }))
      end

    elseif kind == "early_window" then
      local winId = self:nextId("nextActionId")
      local wpn = resolveWeaponForAction(self, act)
      local startSec = finite(act.windowStartSec) and act.windowStartSec or round4(self.clientTime)
      local endSec = finite(act.windowEndSec) and act.windowEndSec or round4(startSec + self.earlyWindowDurationSec)
      local trig = (act.triggerKind == "blink") and "blink" or "release"
      self.earlyWindow = { actionId = winId, triggerKind = trig, startSec = startSec, endSec = endSec }
      pushValidated(outEvents, outRouted, Messages.eAtkEarlyWindow(self:makeEnv(), {
        actionId = winId,
        weaponName = wpn,
        triggerKind = trig,
        windowStartSec = startSec,
        windowEndSec = endSec,
      }))

    elseif kind == "locomotion_end" then
      local actId = act.actionId or self.dashActionId or self:nextId("nextActionId")
      local wpn = resolveWeaponForAction(self, act)
      pushValidated(outEvents, outRouted, Messages.eAtkLocomotionEnd(self:makeEnv(), {
        actionId = actId,
        weaponName = wpn,
        blocked = act.blocked == true,
        continueSprint = act.continueSprint,
        canceled = act.canceled,
        endPose = { x = round4(self.x), y = round4(self.y), z = round4(self.z), angle = round4(self.angle) },
      }))

    elseif kind == "interact" then
      local opId = act.opId or self:nextId("nextOpId")
      pushValidated(outEvents, outRouted, Messages.eInteract(self:makeEnv(), {
        opId = opId,
        targetObjectId = act.targetObjectId or 1,
        interactKind = act.interactKind or "use",
        heroPos = { x = round4(self.x), y = round4(self.y) },
        itemName = act.itemName,
        amount = act.amount,
        multiMode = act.multiMode,
      }))

    elseif kind == "interact_result" then
      pushValidated(outEvents, outRouted, Messages.eInteractResult(self:makeEnv(), {
        sessionId = act.sessionId or self:nextId("nextSessionId"),
        windowSeq = act.windowSeq or 0,
        targetObjectId = act.targetObjectId or 1,
        kind = act.minigameKind or act.kindName or "fishing",
        outcome = act.outcome or "success",
        inputTick = act.inputTick or self.viewTick,
        harvestCount = act.harvestCount or 0,
      }))

    elseif kind == "hub_claim" then
      pushValidated(outEvents, outRouted, Messages.eHubClaim(self:makeEnv(), {
        opToken = act.opToken or self:nextId("nextOpToken"),
        payload = act.payload,
      }))

    elseif kind == "seat_uplink" then
      pushValidated(outEvents, outRouted, Messages.eSeatUplink(self:makeEnv(), {
        version = act.version or self:nextId("nextUplinkVersion"),
        patch = act.patch,
      }))

    elseif kind == "room_ready" then
      pushValidated(outEvents, outRouted, Messages.eRoomReady(self:makeEnv()))

    elseif kind == "exit_vote" then
      pushValidated(outEvents, outRouted, Messages.eExitVote(self:makeEnv(), {
        voteId = act.voteId or self:nextId("nextVoteId"),
        op = act.op or "propose",
        doorId = act.doorId,
      }))

    elseif kind == "talk" then
      pushValidated(outEvents, outRouted, Messages.eTalk(self:makeEnv(), {
        dlgId = act.dlgId or 1,
        op = act.op or "advance",
        choiceIdx = act.choiceIdx,
      }))

    elseif kind == "boon_choose" then
      pushValidated(outEvents, outRouted, Messages.eBoonChoose(self:makeEnv(), {
        opToken = act.opToken or self:nextId("nextOpToken"),
        choiceIdx = act.choiceIdx or 1,
        reroll = act.reroll,
      }))

    elseif kind == "cutscene" then
      pushValidated(outEvents, outRouted, Messages.eCutscene(self:makeEnv(), {
        cutId = act.cutId or 1,
        op = act.op or "done",
      }))

    elseif kind == "run_clear_close" then
      pushValidated(outEvents, outRouted, Messages.eRunClearClose(self:makeEnv(), {
        clearId = act.clearId or 1,
      }))

    elseif kind == "hub_buy" then
      pushValidated(outEvents, outRouted, Messages.eHubBuy(self:makeEnv(), {
        buyId = act.buyId or self:nextId("nextOpToken"),
        op = act.op or "propose",
        itemName = act.itemName,
      }))

    elseif kind == "hub_gift" then
      pushValidated(outEvents, outRouted, Messages.eHubGift(self:makeEnv(), {
        opToken = act.opToken or self:nextId("nextOpToken"),
        npcId = act.npcId,
        resourceName = act.resourceName,
        amount = act.amount or 1,
      }))

    elseif kind == "hub_depart" then
      pushValidated(outEvents, outRouted, Messages.eHubDepart(self:makeEnv(), {
        kind = act.departKind or "escape",
        doorId = act.doorId or 1,
      }))

    elseif kind == "leave" then
      pushValidated(outEvents, outRouted, Messages.eLeave(self:makeEnv(), {
        reason = act.reason or "normal",
      }))
    end
  end

  -- 2. Process normalized SprintAutoHold transition from Layer-1 Φ (Astra R5-03)
  local st = intent.sprintTransition
  if type(st) == "table" then
    if type(st.locomotionEnd) == "table" then
      local le = st.locomotionEnd
      local actId = self.dashActionId or self:nextId("nextActionId")
      self.dashActionId = nil
      self.dashRemainingSec = 0
      if le.canceled == true then
        self.iframeRemainingSec = 0
        self.sprintActive = false
      elseif le.continueSprint == true then
        self.sprintActive = true
      else
        self.sprintActive = false
      end
      pushValidated(outEvents, outRouted, Messages.eAtkLocomotionEnd(self:makeEnv(), {
        actionId = actId,
        weaponName = "WeaponBlink",
        blocked = le.blocked == true or blinkBlockedThisStep,
        continueSprint = le.continueSprint == true,
        canceled = le.canceled == true,
        endPose = { x = round4(self.x), y = round4(self.y), z = round4(self.z), angle = round4(self.angle) },
      }))
    end
    if type(st.holdSprint) == "table" then
      local hs = st.holdSprint
      self.holds.sprint = hs.pressed == true
      self.sprintActive = hs.pressed == true
      handledSprintHold = true
      pushValidated(outEvents, outRouted, Messages.eHold(self:makeEnv(), {
        holdSeq = self:nextId("nextHoldSeq"),
        channel = "sprint",
        pressed = hs.pressed == true,
        reason = hs.reason,
      }))
    end
  end

  -- 3. Process semantic hold channel transitions (E_HOLD)
  for i = 1, #Phi.HOLD_CHANNELS do
    local ch = Phi.HOLD_CHANNELS[i]
    if not (ch == "sprint" and handledSprintHold) then
      local want = intent.holds[ch] == true
      if want ~= (self.holds[ch] == true) then
        self.holds[ch] = want
        if ch == "sprint" then
          self.sprintActive = want
        end
        pushValidated(outEvents, outRouted, Messages.eHold(self:makeEnv(), {
          holdSeq = self:nextId("nextHoldSeq"),
          channel = ch,
          pressed = want,
          reason = "manual",
        }))
      end
    end
  end

  -- 4. Continuous locomotion + active authority E_HERO_FORCE integration
  local forceVx, forceVy, forceVz = 0, 0, 0
  if #self.activeForces > 0 then
    local kept = {}
    for i = 1, #self.activeForces do
      local f = self.activeForces[i]
      if f.remainingSec > 0 then
        forceVx = forceVx + f.vx
        forceVy = forceVy + f.vy
        forceVz = forceVz + (f.vz or 0)
        f.remainingSec = f.remainingSec - stepDt
        if f.remainingSec > 0 then
          kept[#kept + 1] = f
        end
      end
    end
    self.activeForces = kept
  end

  if self.downed then
    self.vx, self.vy, self.vz = 0, 0, 0
    self.mode = "downed"
  elseif not didBlinkThisStep then
    local moveLocked = (self.moveLockRemainingSec or 0) > 0
    local effMx = moveLocked and 0 or mx
    local effMy = moveLocked and 0 or my
    local effMoving = (not moveLocked) and moving
    local effSpeed = self.moveSpeed * self.speedMultiplier
    if self.sprintActive and not moveLocked then
      effSpeed = effSpeed * self.sprintMultiplier
    end
    if not moveLocked and (self.moveSlowRemainingSec or 0) > 0 then
      effSpeed = effSpeed * (self.moveSlowMul or 1.0)
    end
    local vx = effMx * effSpeed + forceVx
    local vy = effMy * effSpeed + forceVy
    local vz = forceVz
    local nextX = self.x + vx * stepDt
    local nextY = self.y + vy * stepDt
    local resolvedX, resolvedY, hitWall = self:resolveMovePosition(nextX, nextY)
    self.x, self.y = resolvedX, resolvedY
    self.z = max(0, round4(self.z + vz * stepDt))
    if hitWall then
      self.vx, self.vy = 0, 0
    else
      self.vx, self.vy = round4(vx), round4(vy)
    end
    self.vz = round4(vz)
    if forceVx ~= 0 or forceVy ~= 0 then
      self.mode = "knockback"
    elseif self.dashRemainingSec > 0 then
      self.mode = "blink"
    elseif effMoving then
      self.mode = self.sprintActive and "sprint" or "walk"
    else
      self.mode = "idle"
    end
  else
    self.vx, self.vy, self.vz = 0, 0, 0
  end

  -- 5. Continuous aim target (Lane 1 E_AIM_TARGET for laser / aimed channels)
  if intent.aimPoint ~= nil and (self.holds.hex or self.charge.active or opts.emitAimTarget == true) then
    pushValidated(outEvents, outRouted, Messages.eAimTarget(self:makeEnv(), {
      actionId = self.charge.active and self.charge.actionId or self.lastFireActionId,
      targetPoint = intent.aimPoint,
      aimAngle = round4(self.angle),
      markedTargetKeys = intent.markedTargetKeys,
    }))
  end

  -- 6. Emit Lane 1 E_POSE
  local poseMsg = pushValidated(outEvents, outRouted, Messages.ePose(self:makeEnv(), {
    x = round4(self.x),
    y = round4(self.y),
    z = round4(self.z),
    vx = round4(self.vx),
    vy = round4(self.vy),
    vz = round4(self.vz),
    aimAngle = round4(self.angle),
    mode = self.mode,
    ackSnapTick = self.ackSnapTick,
  }))

  return {
    pose = poseMsg,
    events = outEvents,
    routed = outRouted,
  }
end

-- ---- Bilateral Combat Reporting (§3.3) ------------------------------------

local function buildFireProjectileSet(sjson, weaponName, fire)
  local set = {}
  local primary = type(fire) == "table" and fire.sourceProjectile or nil
  local function add(p)
    if type(p) == "string" and p ~= "" and p ~= "null" then
      set[p] = true
      if primary == nil then primary = p end
    end
  end
  if type(fire) == "table" and type(fire.projectiles) == "table" then
    for i = 1, #fire.projectiles do add(fire.projectiles[i]) end
    for k, v in pairs(fire.projectiles) do
      if type(k) == "string" and v then add(k) end
    end
  end
  if sjson and type(weaponName) == "string" and weaponName ~= "" then
    if type(sjson.getWeapon) == "function" then
      local wdef = sjson:getWeapon(weaponName)
      if type(wdef) == "table" and type(wdef.Projectile) == "string" then
        add(wdef.Projectile)
      end
    end
    if type(sjson.getWeaponProjectiles) == "function" then
      local projs = sjson:getWeaponProjectiles(weaponName)
      if type(projs) == "table" then
        for i = 1, #projs do add(projs[i]) end
      end
    end
  end
  add(primary)
  return set, primary
end

-- D137 W8-A (Astra Major #2): Record a predicted fire entry with resolved projectile set
-- in both `activeFires[actionId]` and the bounded `recentFires` ring.
function Predictor:recordFireEntry(actionId, weaponName, meta)
  if type(actionId) ~= "number" or actionId < 1 then return nil end
  actionId = floor(actionId)
  meta = type(meta) == "table" and meta or {}
  local sjson = self.sjson or getDefaultSjson()
  self.sjson = sjson
  local projSet, primaryProj = buildFireProjectileSet(sjson, weaponName, meta)
  self.fireSeq = (self.fireSeq or 0) + 1
  local entry = {
    actionId = actionId,
    weaponName = weaponName,
    sourceProjectile = meta.sourceProjectile or primaryProj,
    projectiles = projSet,
    origin = meta.origin,
    aimAngle = meta.aimAngle,
    fireTime = meta.fireTime or self.clientTime,
    tick = meta.tick or self.viewTick,
    fireSeq = self.fireSeq,
    authorityPersistent = meta.authorityPersistent ~= nil and (meta.authorityPersistent == true)
      or (Predictor.AUTHORITY_PERSISTENT_WEAPONS[weaponName] == true),
  }
  self.lastFireActionId = actionId
  self.activeFires = self.activeFires or {}
  self.activeFires[actionId] = entry
  self.recentFires = self.recentFires or {}
  for i = #self.recentFires, 1, -1 do
    if self.recentFires[i] and self.recentFires[i].actionId == actionId then
      table.remove(self.recentFires, i)
      break
    end
  end
  self.recentFires[#self.recentFires + 1] = entry
  while #self.recentFires > MAX_RECENT_FIRES do
    table.remove(self.recentFires, 1)
  end
  return entry
end

-- Collect active/recent predicted fires newest-first, seamlessly including entries added
-- directly to `self.activeFires[id]` as well as those recorded through `recordFireEntry`.
function Predictor:_collectCandidateFires()
  local out = {}
  local seen = {}
  if type(self.recentFires) == "table" then
    for i = #self.recentFires, 1, -1 do
      local f = self.recentFires[i]
      if type(f) == "table" and type(f.actionId) == "number" and not seen[f.actionId] then
        seen[f.actionId] = true
        out[#out + 1] = f
      end
    end
  end
  if type(self.activeFires) == "table" then
    local extras = {}
    for id, f in pairs(self.activeFires) do
      if type(id) == "number" and type(f) == "table" and not seen[id] then
        extras[#extras + 1] = { id = id, fire = f }
      end
    end
    table.sort(extras, function(a, b)
      local sa = type(a.fire.fireSeq) == "number" and a.fire.fireSeq or a.id
      local sb = type(b.fire.fireSeq) == "number" and b.fire.fireSeq or b.id
      if sa ~= sb then return sa > sb end
      return a.id > b.id
    end)
    for i = 1, #extras do
      local item = extras[i]
      local f = item.fire
      if f.actionId == nil then f.actionId = item.id end
      seen[item.id] = true
      out[#out + 1] = f
    end
  end
  return out
end

-- D137 W8-A (Astra Major #2): Resolve the firing actionId for a local hit or spawned
-- projectile in strict priority order:
--   1. Explicit `spec.attackId` / `spec.actionId`;
--   2. `projectileId -> actionId` map binding;
--   3. Most recent predicted fire matching `SourceWeapon` AND/OR owning `SourceProjectile`
--      via SjsonLoader (NEVER matching WeaponDagger for ProjectileDaggerThrow!);
--   4. Fallback to `self.lastFireActionId` ONLY when no weapon/projectile metadata is given.
function Predictor:resolveFireActionId(spec)
  spec = type(spec) == "table" and spec or {}
  local explicitId = spec.attackId or spec.actionId
  if type(explicitId) == "number" and explicitId >= 1 then
    return floor(explicitId)
  end

  local pid = spec.projectileId or spec.ProjectileId
  if pid ~= nil and type(self.projectileActionMap) == "table" then
    local bound = self.projectileActionMap[pid]
    if type(bound) == "number" and bound >= 1 then
      return bound
    end
  end

  local wName = spec.weaponName or spec.SourceWeapon or spec.WeaponName
  local pName = spec.sourceProjectile or spec.SourceProjectile
  local hasWeapon = type(wName) == "string" and wName ~= ""
  local hasProj = type(pName) == "string" and pName ~= ""

  if not hasWeapon and not hasProj then
    return self.lastFireActionId
  end

  local sjson = self.sjson or getDefaultSjson()
  self.sjson = sjson
  local projOwners = (hasProj and type(sjson.getProjectileOwners) == "function")
    and sjson:getProjectileOwners(pName) or nil
  local hasKnownProjOwners = type(projOwners) == "table" and next(projOwners) ~= nil
  local candidates = self:_collectCandidateFires()

  local function fireWeaponCompat(fire, projSet)
    if not hasWeapon then return true end
    if wName == fire.weaponName or wName == fire.sourceProjectile then
      return true
    end
    -- Combo sub-weapon compatibility (e.g. WeaponStaffSwing2 -> ProjectileStaffSwing2 under WeaponStaffSwing)
    if hasProj and projSet[pName] == true and type(sjson.getWeapon) == "function" then
      local wdef = sjson:getWeapon(wName)
      if type(wdef) == "table" and wdef.Projectile == pName and projSet[wdef.Projectile] == true then
        return true
      end
    end
    return false
  end

  -- Pass 1: Strict match on weaponName (if given) AND exact projectile ownership (if given).
  for i = 1, #candidates do
    local fire = candidates[i]
    local projSet, primaryProj = buildFireProjectileSet(sjson, fire.weaponName, fire)
    if fireWeaponCompat(fire, projSet) then
      if not hasProj then
        return fire.actionId
      end
      if projSet[pName] == true or pName == primaryProj or pName == fire.weaponName
        or (hasKnownProjOwners and projOwners[fire.weaponName] == true) then
        return fire.actionId
      end
    end
  end

  -- Pass 2: Weapon match for independent procs / unregistered projectiles (NOT owned by any
  -- other weapon in SJSON, e.g. ZeusOnHitStrike with SourceWeapon="WeaponStaffSwing") so
  -- authority handleHit receives the hit and cleanly rejects it with `proc_native`.
  if hasWeapon and not hasKnownProjOwners then
    for i = 1, #candidates do
      local fire = candidates[i]
      if fire.weaponName == wName or fire.sourceProjectile == wName then
        return fire.actionId
      end
    end
  end

  return nil, "no_matching_fire_action"
end

-- D137 W8-A (Astra Major #2): Bind a locally spawned ProjectileId (from OnProjectileCreation)
-- to its originating predicted fire actionId (critical when two shots of the same weapon overlap).
function Predictor:bindProjectileAction(projectileId, spec)
  if projectileId == nil then return nil end
  spec = type(spec) == "table" and spec or {}
  local actionId = self:resolveFireActionId({
    attackId = spec.attackId or spec.actionId,
    weaponName = spec.weaponName or spec.SourceWeapon or spec.WeaponName,
    sourceProjectile = spec.sourceProjectile or spec.SourceProjectile or spec.Name,
  })
  if type(actionId) ~= "number" or actionId < 1 then
    return nil
  end
  self.projectileActionMap = self.projectileActionMap or {}
  self.projectileActionOrder = self.projectileActionOrder or {}
  if self.projectileActionMap[projectileId] == nil then
    self.projectileActionOrder[#self.projectileActionOrder + 1] = projectileId
    while #self.projectileActionOrder > MAX_PROJ_ACTION_MAP do
      local oldest = table.remove(self.projectileActionOrder, 1)
      if oldest ~= nil then
        self.projectileActionMap[oldest] = nil
      end
    end
  end
  self.projectileActionMap[projectileId] = actionId
  local pName = spec.sourceProjectile or spec.SourceProjectile or spec.Name
  local fire = self.activeFires and self.activeFires[actionId]
  if type(fire) == "table" and type(pName) == "string" and pName ~= "" and pName ~= "null" then
    fire.projectiles = fire.projectiles or {}
    fire.projectiles[pName] = true
  end
  return actionId
end

-- Shooter-side E_HIT: bound 1:1 to E_ATK_FIRE.actionId, carrying full triggerArgs
-- (sourceProjectile, projectileVolley, distanceSquared, chargeMul, effectArgs).
-- Never transmits client final damage/HP; rejects authority-owned persistent fields.
function Predictor:reportHit(spec)
  spec = type(spec) == "table" and spec or {}
  local reqWeapon = spec.weaponName or spec.SourceWeapon or spec.WeaponName
  local reqProj = spec.sourceProjectile or spec.SourceProjectile
  if reqWeapon and Predictor.AUTHORITY_PERSISTENT_WEAPONS[reqWeapon] then
    return nil, "authority_owned_persistent_field"
  end

  local attackId, resolveErr = self:resolveFireActionId(spec)
  if type(attackId) ~= "number" or attackId < 1 then
    return nil, resolveErr or "missing_attack_id"
  end
  local fire = self.activeFires[attackId]
  local weaponName = reqWeapon or (fire and fire.weaponName) or self.weaponName
  if Predictor.AUTHORITY_PERSISTENT_WEAPONS[weaponName] or (fire and fire.authorityPersistent) then
    return nil, "authority_owned_persistent_field"
  end
  if type(spec.targetKey) ~= "number" or spec.targetKey < 0 then
    return nil, "invalid_target_key"
  end
  local targetPos = spec.targetPos
  if type(targetPos) ~= "table" or not finite(targetPos.x) or not finite(targetPos.y) then
    local cached = self.targetPositions[spec.targetKey]
    if cached then
      targetPos = { x = round4(cached.x), y = round4(cached.y) }
    else
      return nil, "missing_target_pos"
    end
  end

  local distSq = spec.distanceSquared
  if not finite(distSq) then
    local ox = (fire and fire.origin and fire.origin.x) or self.x
    local oy = (fire and fire.origin and fire.origin.y) or self.y
    local dx, dy = targetPos.x - ox, targetPos.y - oy
    distSq = round4(dx * dx + dy * dy)
  end

  local msg = Messages.eHit(self:makeEnv(), {
    attackId = attackId,
    hitSeq = spec.hitSeq or self:nextId("nextHitSeq"),
    targetKey = floor(spec.targetKey),
    targetPos = { x = round4(targetPos.x), y = round4(targetPos.y) },
    weaponName = weaponName,
    sourceProjectile = reqProj,
    projectileVolley = spec.projectileVolley or 0,
    distanceSquared = distSq,
    chargeMul = spec.chargeMul or 1.0,
    effectArgs = spec.effectArgs,
  })
  if not Messages.validateD137(msg) then
    return nil, "invalid_e_hit"
  end
  return msg, routeOf(msg)
end

-- Victim-side E_HURT: respects uncanceled 16-frame dash invulnerability, carries
-- monotonic hurtId and authority-assigned shared sourceActionSeq for cross-producer deduplication.
function Predictor:reportHurt(spec)
  spec = type(spec) == "table" and spec or {}
  if self.iframeRemainingSec > 0 and spec.ignoreInvuln ~= true then
    return nil, "dodged_iframe"
  end
  if type(spec.sourceKey) ~= "number" or spec.sourceKey < 0 then
    return nil, "invalid_source_key"
  end
  if type(spec.sourceActionSeq) ~= "number" or spec.sourceActionSeq < 0 then
    return nil, "invalid_source_action_seq"
  end
  local msg = Messages.eHurt(self:makeEnv(), {
    hurtId = spec.hurtId or self:nextId("nextHurtId"),
    producer = spec.producer or "client",
    sourceKey = floor(spec.sourceKey),
    sourceActionSeq = floor(spec.sourceActionSeq),
    projKey = spec.projKey and floor(spec.projKey) or nil,
    subHitIdx = spec.subHitIdx or 0,
    weaponName = spec.weaponName or "EnemyWeapon",
    heroPos = { x = round4(self.x), y = round4(self.y) },
  })
  if not Messages.validateD137(msg) then
    return nil, "invalid_e_hurt"
  end
  return msg, routeOf(msg)
end

-- Direct convenience emitters for Hub market trades & seat uplinks
function Predictor:emitHubClaim(payload, opToken)
  local msg = Messages.eHubClaim(self:makeEnv(), {
    opToken = opToken or self:nextId("nextOpToken"),
    payload = payload,
  })
  if not Messages.validateD137(msg) then
    return nil, "invalid_e_hub_claim"
  end
  return msg, routeOf(msg)
end

function Predictor:emitSeatUplink(patch, version)
  local msg = Messages.eSeatUplink(self:makeEnv(), {
    version = version or self:nextId("nextUplinkVersion"),
    patch = patch,
  })
  if not Messages.validateD137(msg) then
    return nil, "invalid_e_seat_uplink"
  end
  return msg, routeOf(msg)
end

return Predictor
