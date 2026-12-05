-- Built-in pure-player AI companion controller (D134).
--
-- Strictly pure-player:
--   * Observes ONLY this guest seat's own synced view snapshot (`play.view.snaps[#snaps]`)
--     and own modal state (`play.view.ownBoon`).
--   * Drives ONLY standard player inputs (`{ moveX, moveY, buttons, aimX, aimY }`) and
--     standard client cooperative choices (`exitVote`, `chooseBoon`, `cutscene`,
--     `closeRunClear`, `talk`).
--   * Yields automatically whenever an external controller (`play.scriptSample`) is active.
--   * Zero cheats, zero authority mutations, zero D040 platform/save touches.

local Actions = import("protocol/actions.lua")
local MpApi = import("gameplay/mp_api.lua")
local Fallback = MpApi.Fallback

local AiCompanion = {}
AiCompanion.STATE_SCHEMA = 1
AiCompanion.__index = AiCompanion

local BIT_CAST = Actions.bit("Attack1")     -- 1
local BIT_PRIMARY = Actions.bit("Attack2")  -- 2
local BIT_SPECIAL = Actions.bit("Attack3")  -- 4
local BIT_DASH = Actions.bit("Rush")        -- 8
local BIT_USE = Actions.bit("Use")          -- 16

local PRESET_DEFAULTS = {
  ["guide-newcomer"] = { range = 330, primary = "special", useCast = true, followDist = 175 },
  ["guide-veteran"]  = { range = 190, primary = "primary", useCast = true, followDist = 195 },
  ["rookie"]         = { range = 250, primary = "primary", useCast = true, followDist = 145 },
}

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function normalize(dx, dy)
  local d = math.sqrt(dx * dx + dy * dy)
  if d < 1e-4 then return 0, 0, 0 end
  return clamp(dx / d, -1, 1), clamp(dy / d, -1, 1), d
end

local function primaryBitFor(skill)
  local s = type(skill) == "string" and skill:lower() or ""
  if s == "special" or s == "attack3" then return BIT_SPECIAL end
  if s == "cast" or s == "attack1" then return BIT_CAST end
  return BIT_PRIMARY
end

function AiCompanion.new(config)
  config = type(config) == "table" and config or {}
  local presetId = type(config.aiPreset) == "string" and config.aiPreset or "guide-newcomer"
  local def = PRESET_DEFAULTS[presetId] or PRESET_DEFAULTS["guide-newcomer"]
  local range = type(config.aiPreferredRange) == "number" and config.aiPreferredRange > 40
    and config.aiPreferredRange or def.range
  local skill = type(config.aiPrimarySkill) == "string" and config.aiPrimarySkill ~= ""
    and config.aiPrimarySkill or def.primary
  return setmetatable({
    preset = presetId,
    preferredRange = range,
    primaryBit = primaryBitFor(skill),
    useCast = def.useCast ~= false,
    followDist = def.followDist or 170,
    lastDashAt = -10,
    lastCastAt = -10,
    lastUseAt = -10,
    lastModalAt = -10,
    lastExitKey = nil,
    lastBoonOp = nil,
    lastCutId = nil,
    lastClearId = nil,
    lastDlgKey = nil,
    lastBuyKey = nil,
    strafeSign = 1,
    nextStrafeFlip = 0,
    attackPulseUntil = 0,
    nextAttackAt = 0,
  }, AiCompanion)
end

-- Automatically cooperates on team votes, boons, cutscenes, dialogue, and run-clear screens
-- so a human teammate is never blocked waiting for the AI window.
function AiCompanion:stepModals(play, snap, now)
  local client = play.client
  local seat = play.seat
  if not client or not seat then return false end

  local view = play.view
  local room = snap and snap.room
  local mpApi = play.mpApi or (client and client.mpApi) or (view and view.mpApi)
  if type(mpApi) ~= "table" then
    Fallback.record(view and view.fallbacks, "ai_companion_mp_api_missing", "seat=" .. tostring(seat))
    return false
  end

  -- 1. Boon selection modal (own seat)
  local boon = view and view.ownBoon
  if boon and boon.op and type(boon.opts) == "table" and #boon.opts > 0 then
    if self.lastBoonOp ~= boon.op and now >= self.lastModalAt + 0.8 then
      self.lastBoonOp = boon.op
      self.lastModalAt = now
      pcall(mpApi.chooseBoon, 1, boon.op)
    end
    return true
  end

  -- 2. Exit door vote
  local exit = room and room.exit
  if exit and not exit.res and type(exit.votes) == "table" and exit.votes[seat] == "pending" then
    local key = tostring(exit.door) .. ":" .. tostring(exit.initiator)
    if self.lastExitKey ~= key and now >= self.lastModalAt + 0.5 then
      self.lastExitKey = key
      self.lastModalAt = now
      pcall(mpApi.exitVote, "confirm")
    end
  end

  -- 3. Cutscene barrier
  local cut = room and room.cut
  if cut and cut.id and type(cut.states) == "table" and cut.states[seat] == "playing" then
    if self.lastCutId ~= cut.id and now >= self.lastModalAt + 0.4 then
      self.lastCutId = cut.id
      self.lastModalAt = now
      pcall(mpApi.cutscene, cut.id, "done")
    end
    return true
  end

  -- 4. Run-clear summary screen
  local clear = room and room.clear
  if clear and clear.id and type(clear.closed) == "table" and clear.closed[seat] == "open" then
    if self.lastClearId ~= clear.id and now >= self.lastModalAt + 0.8 then
      self.lastClearId = clear.id
      self.lastModalAt = now
      pcall(mpApi.closeRunClear)
    end
    return true
  end

  -- 5. Shared dialogue choice / advance waiting on AI seat
  local dlg = room and room.dlg
  if type(dlg) == "table" then
    local dkey = tostring(dlg.id or "") .. ":" .. tostring(dlg.n or dlg.line or "")
    local vote = dlg.vote
    if type(vote) == "table" and type(vote.votes) == "table" and not vote.res and vote.votes[seat] == 0 then
      if self.lastDlgKey ~= dkey and now >= self.lastModalAt + 0.7 then
        self.lastDlgKey = dkey
        self.lastModalAt = now
        pcall(mpApi.talk, "vote", 1)
      end
      return true
    elseif type(dlg.opts) == "table" and #dlg.opts > 0 and type(dlg.votes) == "table"
        and (dlg.votes[seat] == nil or dlg.votes[seat] == 0) then
      if self.lastDlgKey ~= dkey and now >= self.lastModalAt + 0.7 then
        self.lastDlgKey = dkey
        self.lastModalAt = now
        pcall(mpApi.talk, "vote", 1)
      end
      return true
    elseif (dlg.by == seat and dlg.wait == "advance") or (dlg.au == true and dlg.ad == seat) then
      if self.lastDlgKey ~= dkey and now >= self.lastModalAt + 0.7 then
        self.lastDlgKey = dkey
        self.lastModalAt = now
        pcall(mpApi.talk, "advance")
      end
      return true
    end
  end

  -- 6. Crossroads world purchase confirmation waiting on AI seat
  local buy = room and room.buy
  if type(buy) == "table" and buy.pending then
    local confirmed = type(buy.confirmed) == "table" and buy.confirmed[seat] == true
    if not confirmed and type(mpApi.hubBuy) == "function" then
      local bkey = tostring(buy.item or "") .. ":" .. tostring(buy.initiator or "")
      if self.lastBuyKey ~= bkey and now >= self.lastModalAt + 0.5 then
        self.lastBuyKey = bkey
        self.lastModalAt = now
        pcall(mpApi.hubBuy, "confirm")
      end
    end
    return true
  end

  return false
end

function AiCompanion:step(play, now, opts)
  local view = play and play.view
  local snaps = view and view.snaps
  local snap = snaps and snaps[#snaps]
  local seat = play and play.seat
  if not snap or not seat then
    return { moveX = 0, moveY = 0, buttons = 0, aimX = 0, aimY = 0 }
  end

  local skipModals = type(opts) == "table" and opts.skipModals == true
  if not skipModals and self:stepModals(play, snap, now) then
    return { moveX = 0, moveY = 0, buttons = 0, aimX = 0, aimY = 0 }
  end

  -- Scan only this seat's own synced snapshot entities.
  local me, ally, nearestEnemy, dangerProj, nearestLoot
  local bestAllyDist, bestEnemyDist, bestProjDist, bestLootDist = math.huge, math.huge, math.huge, math.huge
  local ents = snap.ents or {}

  for _, ent in ipairs(ents) do
    if ent.c == "hero" and ent.s == seat and type(ent.x) == "number" and type(ent.y) == "number" then
      me = ent
      break
    end
  end

  if not me then
    return { moveX = 0, moveY = 0, buttons = 0, aimX = 0, aimY = 0 }
  end

  for _, ent in ipairs(ents) do
    if type(ent.x) == "number" and type(ent.y) == "number" then
      local dx, dy = ent.x - me.x, ent.y - me.y
      local dist = math.sqrt(dx * dx + dy * dy)
      if ent.c == "hero" and ent.s ~= seat and ent.al ~= false then
        if dist < bestAllyDist then
          bestAllyDist = dist
          ally = ent
        end
      elseif ent.c == "unit" and ent.al ~= false and (ent.hp == nil or ent.hp > 0) then
        if dist < bestEnemyDist then
          bestEnemyDist = dist
          nearestEnemy = ent
        end
      elseif ent.c == "proj" and ent.o ~= me.k and dist <= 155 then
        if dist < bestProjDist then
          bestProjDist = dist
          dangerProj = ent
        end
      elseif ent.c == "obj" and (ent.sub == "loot" or ent.sub == "pickup") and ent.st == "present" and dist <= 520 then
        if dist < bestLootDist then
          bestLootDist = dist
          nearestLoot = ent
        end
      end
    end
  end

  if now >= self.nextStrafeFlip then
    self.strafeSign = -self.strafeSign
    self.nextStrafeFlip = now + 2.4
  end

  local moveX, moveY, aimX, aimY, buttons = 0, 0, 0, 0, 0
  local lowHp = type(me.hp) == "number" and type(me.mhp) == "number" and me.mhp > 0 and (me.hp / me.mhp) < 0.35

  -- Priority 1: Evade close hostile projectile with perpendicular dash.
  if dangerProj then
    local px, py = normalize(me.x - dangerProj.x, me.y - dangerProj.y)
    -- Strafe perpendicular + slightly away from incoming projectile
    local sx, sy = normalize(px - py * self.strafeSign * 0.7, py + px * self.strafeSign * 0.7)
    moveX, moveY = sx, sy
    aimX, aimY = -px, -py
    if now >= self.lastDashAt + 0.95 then
      buttons = buttons + BIT_DASH
      self.lastDashAt = now
    end
    return { moveX = moveX, moveY = moveY, buttons = buttons, aimX = aimX, aimY = aimY }
  end

  -- Priority 2: Engage active enemies using preset combat range & primary skill.
  if nearestEnemy then
    local ex, ey, edist = normalize(nearestEnemy.x - me.x, nearestEnemy.y - me.y)
    aimX, aimY = ex, ey
    local pref = self.preferredRange
    local tooClose = (lowHp and edist < pref + 40) or (pref >= 240 and edist < pref - 95)

    if tooClose then
      -- Kite away & dash if cornered
      moveX, moveY = normalize(-ex - ey * self.strafeSign * 0.45, -ey + ex * self.strafeSign * 0.45)
      if edist < 125 and now >= self.lastDashAt + 1.1 then
        buttons = buttons + BIT_DASH
        self.lastDashAt = now
      end
    elseif edist > pref + 70 then
      -- Approach enemy (gap-close dash if far)
      moveX, moveY = ex, ey
      if edist > pref + 260 and now >= self.lastDashAt + 1.3 then
        buttons = buttons + BIT_DASH
        self.lastDashAt = now
      end
    else
      -- Maintain comfortable combat distance with gentle orbit strafe
      moveX, moveY = normalize(-ey * self.strafeSign, ex * self.strafeSign)
    end

    -- Crisp pulsed attacks so press edges fire reliably without holding buttons permanently.
    if self.useCast and edist <= pref + 130 and now >= self.lastCastAt + 3.2 then
      buttons = buttons + BIT_CAST
      self.lastCastAt = now
    elseif edist <= pref + 100 then
      if now >= self.nextAttackAt then
        self.attackPulseUntil = now + 0.14
        self.nextAttackAt = now + 0.38
      end
      if now <= self.attackPulseUntil then
        local attackBit = edist <= 135 and BIT_PRIMARY or self.primaryBit
        buttons = buttons + attackBit
      end
    end

    return { moveX = moveX, moveY = moveY, buttons = buttons, aimX = aimX, aimY = aimY }
  end

  -- Priority 3: Room clear — pick up nearby unclaimed reward/loot.
  if nearestLoot then
    local lx, ly, ldist = normalize(nearestLoot.x - me.x, nearestLoot.y - me.y)
    aimX, aimY = lx, ly
    if ldist > 85 then
      moveX, moveY = lx, ly
    elseif now >= self.lastUseAt + 0.9 then
      buttons = buttons + BIT_USE
      self.lastUseAt = now
    end
    return { moveX = moveX, moveY = moveY, buttons = buttons, aimX = aimX, aimY = aimY }
  end

  -- Priority 4: Follow human ally smoothly so AI stays by their side across rooms.
  if ally and bestAllyDist > self.followDist then
    local ax, ay = normalize(ally.x - me.x, ally.y - me.y)
    moveX, moveY = ax, ay
    aimX, aimY = ax, ay
    if bestAllyDist > 480 and now >= self.lastDashAt + 1.4 then
      buttons = buttons + BIT_DASH
      self.lastDashAt = now
    end
  end

  return { moveX = moveX, moveY = moveY, buttons = buttons, aimX = aimX, aimY = aimY }
end

return AiCompanion
