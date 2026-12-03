-- D099 test-package-only showcase helper (tools/testpkg/, never shipped in src/).
-- Console command: presdemo <overhead|combat|emote|toast|entityfx|screenfx|sound|traitui>
-- Invokes real retail stock presentation functions on the authority so live trio
-- verification can deterministically exercise and visually inspect every D099
-- presentation domain end-to-end across all three windows.

local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")

local PresDemo = {}

local function reqTail(words)
  local last = words[#words]
  local req = type(last) == "string" and last:match("^req=([%w_%-]+)$")
  return req and (" req=" .. req) or ""
end

local function onlineHeroes(game)
  local out = {}
  for _, seat in ipairs(game:OnlineSeats()) do
    local hero = game:SeatHero(seat)
    if type(hero) == "table" and type(hero.ObjectId) == "number" and hero.ObjectId > 0 then
      out[#out + 1] = { seat = seat, hero = hero }
    end
  end
  return out
end

local function firstVisibleTrait(g, hero)
  if type(hero) ~= "table" or type(hero.Traits) ~= "table" then return nil end
  for _, t in ipairs(hero.Traits) do
    if type(t) == "table" and type(t.Name) == "string" and not t.Hidden then
      if type(g.IsShownInHUD) ~= "function" or g.IsShownInHUD(t) then
        return t
      end
    end
  end
  return hero.Traits[1]
end

function PresDemo.cmd(_, words, handlers)
  local tail = reqTail(words)
  local game = handlers and handlers.game
  if not game or not game.session or not Session.isAuthority(game.session) then
    return "ERR presdemo requires the authority" .. tail
  end
  local kind = words[2]
  local g = rom and rom.game
  if type(g) ~= "table" then return "ERR no game" .. tail end
  local heroes = onlineHeroes(game)
  if #heroes == 0 then return "ERR no online heroes" .. tail end
  local h1 = heroes[1].hero
  local h2 = heroes[2] and heroes[2].hero or h1
  local color = type(g.Color) == "table" and g.Color or {}

  if kind == "overhead" then
    if type(g.PopOverheadText) ~= "function" then return "ERR no PopOverheadText" .. tail end
    g.thread(g.PopOverheadText, {
      TargetId = h1.ObjectId, Amount = 125, Text = "HealingAmount",
      Color = color.UpgradeGreen or { 80, 255, 120, 255 }, SkipShadow = true, GroupName = "Combat_UI",
    })
    g.thread(g.PopOverheadText, {
      TargetId = h2.ObjectId, Amount = 50, Text = "MoneyAmount",
      Color = color.Gold or { 255, 220, 80, 255 }, IconPath = "GUI\\Icons\\Currency",
      HoldDuration = 1.2, GroupName = "Combat_UI",
    })
    return "OK presdemo overhead" .. tail
  elseif kind == "combat" then
    if type(g.InCombatTextArgs) ~= "function" then return "ERR no InCombatTextArgs" .. tail end
    g.thread(g.InCombatTextArgs, {
      TargetId = h1.ObjectId, Text = "Combat_Dodge", Duration = 1.3,
      SkipShadow = true, FlashAnimation = "SkillProcFeedbackFx_MissDodge", FlashGroup = "Combat_UI",
    })
    g.thread(g.InCombatTextArgs, {
      TargetId = h2.ObjectId, Text = "Hint_ExtraChance", Duration = 1.3,
      TextColor = color.Gold or { 255, 220, 80, 255 },
    })
    return "OK presdemo combat" .. tail
  elseif kind == "emote" then
    if type(g.PlayEmoteSimple) ~= "function" then return "ERR no PlayEmoteSimple" .. tail end
    g.thread(g.PlayEmoteSimple, nil, {
      TargetId = h1.ObjectId, AnimationName = "StatusIconSmile",
      OffsetZ = 150, DurationMin = 2.2, DurationMax = 2.2,
      Sound = "/SFX/Menu Sounds/HeartGained", ShakeSpeed = 150, ShakeDistance = 1.25,
    })
    g.thread(g.PlayEmoteSimple, nil, {
      TargetId = h2.ObjectId, AnimationName = "StatusIconOhBoy",
      OffsetZ = 150, DurationMin = 2.2, DurationMax = 2.2,
    })
    return "OK presdemo emote" .. tail
  elseif kind == "toast" then
    if type(g.DisplayInfoToast) ~= "function" then return "ERR no DisplayInfoToast" .. tail end
    g.thread(g.DisplayInfoToast, nil, {
      Title = "ThingUnlocked", Text = "Codex_Unlocked_Subtitle",
      Animation = "NewUnlock", WaitTime = 0, Duration = 1.6,
    })
    return "OK presdemo toast" .. tail
  elseif kind == "entityfx" then
    for _, entry in ipairs(heroes) do
      local id = entry.hero.ObjectId
      if type(g.AddOutline) == "function" then
        pcall(g.AddOutline, { Id = id, R = 255, G = 210, B = 40, Opacity = 0.9, Thickness = 4, Threshold = 0.5 })
      end
      if type(g.Flash) == "function" then
        pcall(g.Flash, { Id = id, Speed = 2.0, MinFraction = 0.1, MaxFraction = 0.9, Color = color.Gold or { 255, 220, 80, 255 }, Duration = 1.2, ExpireAfterCycle = true })
      end
      if type(g.Shake) == "function" then
        pcall(g.Shake, { Id = id, Speed = 500, Distance = 8, Duration = 0.45 })
      end
      if type(g.AdjustZLocation) == "function" then
        pcall(g.AdjustZLocation, { Id = id, Distance = 120, Duration = 0.25 })
      end
    end
    g.thread(function()
      if type(g.wait) == "function" then g.wait(0.35) end
      for _, entry in ipairs(heroes) do
        local id = entry.hero.ObjectId
        if type(g.AdjustZLocation) == "function" then pcall(g.AdjustZLocation, { Id = id, Distance = -120, Duration = 0.25 }) end
      end
      if type(g.wait) == "function" then g.wait(1.2) end
      for _, entry in ipairs(heroes) do
        if type(g.RemoveOutline) == "function" then pcall(g.RemoveOutline, { Id = entry.hero.ObjectId }) end
      end
    end)
    return "OK presdemo entityfx" .. tail
  elseif kind == "screenfx" then
    if type(g.ShakeScreen) == "function" then
      pcall(g.ShakeScreen, { Speed = 900, Distance = 10, Duration = 0.5, FalloffSpeed = 1400 })
    end
    if type(g.AdjustColorGrading) == "function" then
      pcall(g.AdjustColorGrading, { Name = "Team03", Duration = 0.35 })
    end
    if type(g.AdjustFullscreenBloom) == "function" then
      pcall(g.AdjustFullscreenBloom, { Name = "GoldBloom", Duration = 0.35 })
    end
    if type(g.AdjustRadialBlurStrength) == "function" then
      pcall(g.AdjustRadialBlurStrength, { Fraction = 1.2, Duration = 0.35 })
    end
    if type(g.AdjustRadialBlurDistance) == "function" then
      pcall(g.AdjustRadialBlurDistance, { Fraction = 1.2, Duration = 0.35 })
    end
    g.thread(function()
      if type(g.wait) == "function" then g.wait(1.4) end
      if type(g.AdjustColorGrading) == "function" then pcall(g.AdjustColorGrading, { Name = "Off", Duration = 0.4 }) end
      if type(g.AdjustFullscreenBloom) == "function" then pcall(g.AdjustFullscreenBloom, { Name = "Off", Duration = 0.4 }) end
      if type(g.AdjustRadialBlurStrength) == "function" then pcall(g.AdjustRadialBlurStrength, { Fraction = 0, Duration = 0.4 }) end
      if type(g.AdjustRadialBlurDistance) == "function" then pcall(g.AdjustRadialBlurDistance, { Fraction = 0, Duration = 0.4 }) end
    end)
    return "OK presdemo screenfx" .. tail
  elseif kind == "sound" then
    if type(g.PlaySound) ~= "function" then return "ERR no PlaySound" .. tail end
    pcall(g.PlaySound, { Name = "/SFX/GoldPickup", Id = h1.ObjectId })
    pcall(g.PlaySound, { Name = "/SFX/DeathDefianceActivate" })
    return "OK presdemo sound" .. tail
  elseif kind == "traitui" then
    local s = game:SeatContext()
    local run = g.CurrentRun
    local triggered = 0
    for _, entry in ipairs(heroes) do
      local trait = firstVisibleTrait(g, entry.hero)
      if trait then
        SeatContext.scoped(s, run, entry.hero, function()
          if type(g.TraitUIActivateTrait) == "function" then
            pcall(g.TraitUIActivateTrait, trait, { Duration = 2.5, FlashOnActive = true })
          end
          if type(g.UpdateTraitNumber) == "function" then
            pcall(g.UpdateTraitNumber, trait)
          end
        end)
        triggered = triggered + 1
      end
    end
    return ("OK presdemo traitui count=%d%s"):format(triggered, tail)
  end
  return "ERR usage: presdemo overhead|combat|emote|toast|entityfx|screenfx|sound|traitui" .. tail
end

return PresDemo
