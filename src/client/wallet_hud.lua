-- The own seat's wallet in a guest window (perseat; D073, D096, D102).
--
-- Mirrors snap2 `own.wal.r` into the guest's in-memory `g.GameState.Resources`
-- (strictly read-only display mirror; D040 guest_gate refuses every save/disk
-- write) and drives retail `ShowResourceUIs` / `UpdateMoneyUI` directly without
-- drawing a redundant `(1880, 980)` text line or polluting `HUDScreen`.

local Text = import("ui/text.lua")
local Wallet = import("multiplayer/seat_wallet.lua")
local SeatState = import("multiplayer/seat_state.lua")

local Hud = { MAX_ITEMS = 6 }
-- Resident state schema (src/reload.lua): view.walletHud.
Hud.STATE_SCHEMA = 1

function Hud.new()
  return { shown = false, created = 0, errors = 0, applied = 0, v = nil, text = nil, mirroredKeys = {} }
end

-- Formats a wallet summary for diagnostics/readback: at most MAX_ITEMS resources, largest first.
function Hud.text(r)
  local items = Wallet.items(r)
  table.sort(items, function(a, b) if a[2] ~= b[2] then return a[2] > b[2] end return a[1] < b[1] end)
  local parts = {}
  for i = 1, math.min(#items, Hud.MAX_ITEMS) do
    parts[#parts + 1] = Text.get("wallet.entry", Text.stock(items[i][1]), ("%.10g"):format(items[i][2]))
  end
  if #items > Hud.MAX_ITEMS then parts[#parts + 1] = Text.get("wallet.more", #items - Hud.MAX_ITEMS) end
  if #parts == 0 then return Text.get("wallet.title", Text.get("wallet.empty")) end
  return Text.get("wallet.title", table.concat(parts, Text.get("wallet.separator")))
end

-- Mirrors `r` into in-memory `g.GameState.Resources` without mutating `r`.
local function mirrorResources(state, g, r)
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.GameState.Resources = type(g.GameState.Resources) == "table" and g.GameState.Resources or {}
  local res = g.GameState.Resources
  local prev = state.mirroredKeys or {}
  local nextKeys = {}
  for k, v in pairs(r) do
    if type(k) == "string" and type(v) == "number" and v == v then
      res[k] = v
      nextKeys[k] = true
    end
  end
  for k in pairs(prev) do
    if not nextKeys[k] then res[k] = nil end
  end
  state.mirroredKeys = nextKeys
end

local function hasMoneyComponent(g)
  local hud = type(g) == "table" and type(g.HUDScreen) == "table" and g.HUDScreen or nil
  local comps = hud and type(hud.Components) == "table" and hud.Components or nil
  local icon = comps and type(comps.MoneyIcon) == "table" and comps.MoneyIcon or nil
  local id = icon and icon.Id or nil
  if type(id) ~= "number" or id <= 0 then return false end
  if type(g.IdExists) == "function" then return g.IdExists({ Id = id }) == true end
  return true
end

-- Once per frame with the kept wallet ({ s, v, r } or nil).
function Hud.update(state, g, wallet)
  if not wallet or type(wallet.r) ~= "table" then return end
  if state.v ~= wallet.v then
    state.v, state.r, state.applied = wallet.v, wallet.r, (state.applied or 0) + 1
  end
  state.text = Hud.text(wallet.r)
  if type(g) ~= "table" or g.CurrentHubRoom ~= nil then
    state.shown = false
    return
  end

  local ok, err = pcall(function()
    mirrorResources(state, g, wallet.r)
    local amount = tonumber(wallet.r.Money) or 0
    if amount ~= amount or amount < 0 then amount = 0 end
    amount = math.floor(amount)

    local hudChanged = g.HUDScreen ~= nil and state.hudScreen ~= g.HUDScreen
    if hudChanged then
      state.hudScreen = g.HUDScreen
      state.moneyHudValue = nil
      state.moneyHudShowing = nil
    end

    g.MapState = type(g.MapState) == "table" and g.MapState or {}
    if type(g.MapState.MoneyUI) ~= "table" then
      g.MapState.MoneyUI = { LastValue = amount, Floating = 0 }
    elseif hudChanged then
      -- Room transition: anchor LastValue to avoid a spurious gain pop.
      g.MapState.MoneyUI.LastValue = amount
      g.MapState.MoneyUI.Floating = 0
    end

    local showing = g.ShowingCombatUI == true
    local moneyReady = hasMoneyComponent(g)
    local needsSync = hudChanged or state.moneyHudValue ~= amount or state.moneyHudShowing ~= showing
    if needsSync and moneyReady then
      state.moneyHudValue = amount
      state.moneyHudShowing = showing
      if showing and type(g.ShowResourceUIs) == "function" then
        pcall(g.ShowResourceUIs)
      end
      if type(g.UpdateMoneyUI) == "function" then
        g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
        g.CurrentRun.CurrentRoom = type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or {}
        g.UpdateMoneyUI(true)
      end
    end
    state.shown = moneyReady and showing
  end)
  if not ok then
    state.errors, state.error = (state.errors or 0) + 1, tostring(err)
    state.shown = false
  end
end

-- Readback: the kept version, its digest, whether the native HUD synced, and its summary.
function Hud.lines(state, g, wallet, lines)
  local r = wallet and wallet.r
  lines[#lines + 1] = ("walletHud seat=%s v=%s digest=%s shown=%s versions=%d errors=%d wallet=%s text=%s"):format(
    tostring(wallet and wallet.s or "-"), tostring(wallet and wallet.v or "-"),
    r and SeatState.digest(Wallet.clean(r)) or "-", tostring(state and state.shown == true),
    state and state.applied or 0, state and state.errors or 0,
    r and Wallet.text(r) or "none", state and state.text and (state.text:gsub("%s", "_")) or "none")
end

return Hud
