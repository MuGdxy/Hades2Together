-- The own seat's wallet in a guest window (perseat; docs/testing.md rule 9).
--
-- Display only (the visibility layer, D073): `own.wal` of snap2
-- (gameplay/seat_wallet.lua), kept per version in view.ownWallet, drawn as
-- one HUD line (stock screen obstacle + text box in Combat_UI, the same calls
-- as client/exit_prompt.lua), text from this window's language (D065):
-- resource names are stock keys (Text.stock). This window's GameState is
-- not written here: the guest's local state mirror is one implementation
-- (hub's versioned channel over gameplay/seat_state.lua, lead 2026-12-02).
local Text = import("ui/text.lua")
local Wallet = import("gameplay/seat_wallet.lua")
local SeatState = import("gameplay/seat_state.lua")

local Hud = { GROUP = "Combat_UI", X = 1880, Y = 980, MAX_ITEMS = 6 }
-- Resident state schema (src/reload.lua): view.walletHud.
Hud.STATE_SCHEMA = 1

function Hud.new()
  return { shown = false, created = 0, errors = 0, applied = 0, v = nil, text = nil, id = nil }
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

-- D096: mirror the seat's Gold (Money) onto the native stock MoneyIcon text box
-- in dungeon mode without mutating g.GameState (read-only display sync).
local function syncStockMoneyHud(state, g, r)
  if type(g) ~= "table" or g.CurrentHubRoom ~= nil then return end
  local hud = g.HUDScreen
  local comp = type(hud) == "table" and type(hud.Components) == "table" and hud.Components.MoneyIcon
  local moneyId = type(comp) == "table" and comp.Id or nil
  if not present(g, moneyId) or type(g.ModifyTextBox) ~= "function" then return end
  local amount = type(r) == "table" and tonumber(r.Money) or 0
  if amount ~= amount or amount < 0 then amount = 0 end
  amount = math.floor(amount)
  local showing = g.ShowingCombatUI == true
  if state.moneyHudId == moneyId and state.moneyHudValue == amount and state.moneyHudShowing == showing
    and hud.H2TMoneySynced == amount then return end
  state.moneyHudId, state.moneyHudValue, state.moneyHudShowing = moneyId, amount, showing
  hud.H2TMoneySynced = amount
  pcall(g.ModifyTextBox, { Id = moneyId, Text = amount, AutoSetDataProperties = false })
  if showing and amount > 0 and type(g.SetAlpha) == "function" then
    local opacity = type(g.ConfigOptionCache) == "table" and tonumber(g.ConfigOptionCache.HUDOpacity) or 1.0
    pcall(g.SetAlpha, { Id = moneyId, Duration = 0.2, Fraction = opacity })
  end
end

-- The HUD line for a wallet: at most MAX_ITEMS resources, largest first.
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

-- Once per frame with the kept wallet ({ s, v, r } or nil).
function Hud.update(state, g, wallet)
  if not wallet or type(wallet.r) ~= "table" then return end
  if state.v ~= wallet.v then state.v, state.r, state.applied = wallet.v, wallet.r, state.applied + 1 end
  -- A map load replaces HUDScreen and frees screen obstacle IDs; reset state.id
  -- so a recycled engine ID in the new room is never mistaken for our label.
  if type(g) == "table" and g.HUDScreen ~= nil and state.hudScreen ~= g.HUDScreen then
    state.hudScreen, state.id, state.text = g.HUDScreen, nil, nil
  end
  syncStockMoneyHud(state, g, wallet.r)
  local text = Hud.text(wallet.r)
  if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.text, state.shown = text, false
    return
  end
  local ok, err = pcall(function()
    if not present(g, state.id) then
      state.id = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = Hud.GROUP, X = Hud.X, Y = Hud.Y, H2TView = true })
      state.text = nil
      if present(g, state.id) then state.created = state.created + 1 end
    end
    if present(g, state.id) and state.text ~= text then
      if state.text ~= nil and type(g.DestroyTextBox) == "function" then g.DestroyTextBox({ Id = state.id }) end
      g.CreateTextBox({ Id = state.id, RawText = text, Font = "LatoBold", FontSize = 20, Justification = "Right",
        Color = { 1, 0.92, 0.6, 1 }, OutlineThickness = 3, OutlineColor = { 0.04, 0.07, 0.08, 1 },
        ShadowOffset = { 0, 2 }, ShadowColor = { 0, 0, 0, 1 }, Group = Hud.GROUP, AutoSetDataProperties = false })
      state.text = text
    end
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  state.shown = ok and present(g, state.id)
end

-- Readback: the kept version, its digest (the authority's `wallet` digest of
-- the same table is SeatState.digest too), whether the line is drawn and its text.
function Hud.lines(state, g, wallet, lines)
  local r = wallet and wallet.r
  lines[#lines + 1] = ("walletHud seat=%s v=%s digest=%s shown=%s versions=%d errors=%d wallet=%s text=%s"):format(
    tostring(wallet and wallet.s or "-"), tostring(wallet and wallet.v or "-"),
    r and SeatState.digest(Wallet.clean(r)) or "-", tostring(state and state.shown == true),
    state and state.applied or 0, state and state.errors or 0,
    r and Wallet.text(r) or "none", state and state.text and (state.text:gsub("%s", "_")) or "none")
end

return Hud
