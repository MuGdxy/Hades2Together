local Wallet = import("hack/hub_wallet.lua")
local Session = import("protocol/session.lua")
local Gift = {}

local action = "gift:dora-first"
local npc, conversation = "NPC_Dora_01", "DoraGift01"
local resource, keepsake = "GiftPoints", "DoorHealReserveKeepsake"
local maxDistance = 150

local function member(tableValue, key)
  if type(tableValue) == "table" then return tableValue[key] end
end

local function stockProgress(state)
  local order = member(state.GiftTextLinesOrderRecord, npc)
  local gifts = member(member(state.GiftRecord, npc), resource)
  local giftRecorded = false
  if type(gifts) == "number" and gifts > 0 and type(order) == "table" then
    for _, name in ipairs(order) do
      if name == conversation then giftRecorded = true break end
    end
  end
  return giftRecorded, member(state.TextLinesRecord, conversation) == true,
    member(state.GiftPresentation, keepsake) == true
end

local function currentRequest(game, g)
  local request = game.walletGiftRequest
  if request and request.running and request.state == g.GameState and request.run == g.CurrentRun
    and request.hero == request.run.Hero and request.hub == g.CurrentHubRoom and request.mapState == g.SessionMapState
    and request.load == member(g.SessionState, "MapLoads") then return request end
end

local function readQuote(game, g, seat)
  local balance, reason = Wallet.balance(game, g, seat, resource)
  if balance == nil then return nil, reason end
  if seat == game.hostSeat then return nil, "stock hero uses the original gift menu" end
  local state = g.GameState
  local paid, failure = Wallet.paidUse(game, g, action)
  if failure then return nil, failure end
  if member(state.TextLinesRecord, conversation) or member(state.GiftPresentation, keepsake) then
    return nil, "Dora's first gift is shared and has already been given"
  end
  if paid then return nil, "Dora's first gift is shared and has already been paid for" end
  if currentRequest(game, g) then return nil, "shared gift is in progress" end
  local run, hub = g.CurrentRun, g.CurrentHubRoom
  local slot = game.session.slots[seat]
  if not slot.connected or not run or not hub or hub.Name ~= "Hub_Main" or hub.Leaving or game:ActiveRoom(g) ~= hub
    or not member(g.SessionState, "MapLoads") then
    return nil, "requires a connected guest in the active Crossroads"
  end
  local actor = game:BoundGuestUnit(seat)
  local hero = run.Hero
  if not actor or actor.IsDead or not actor.ObjectId or g.IsAlive({ Id = actor.ObjectId }) ~= true
    or not hero or not game:PrimaryAlive(hub, hero) then
    return nil, "requires a live bound guest and stock hero"
  end
  if g.PlayingTextLines or type(g.ActiveScreens) ~= "table" or next(g.ActiveScreens)
    or not g.IsInputAllowed({}) then return nil, "Crossroads input is blocked" end
  local target
  for id, unit in pairs(g.ActiveEnemies or {}) do
    if type(unit) == "table" and unit.Name == npc and unit.ObjectId == id and not unit.IsDead
      and g.IdExists({ Id = id }) then
      if target then return nil, "multiple active Dora targets" end
      target = unit
    end
  end
  if not target or target.ReceivingGift or target.InPartnerConversation or target.MetaConversionEligible
    or target.ReceiveGiftFunctionName or target.GiftFunctionName or g.GetGenusName(target) ~= npc then
    return nil, "Dora is unavailable for a first gift"
  end
  local distance = g.GetDistance({ Id = actor.ObjectId, DestinationId = target.ObjectId })
  if type(distance) ~= "number" or not (distance >= 0 and distance <= maxDistance) then
    return nil, "move the guest closer to Dora"
  end
  local lines = member(target.GiftTextLineSets, conversation)
  local cost = lines and lines.Cost
  if not lines or lines.Name ~= conversation or not lines.PlayOnce or not lines.OnGiftTrack
    or type(cost) ~= "table" or cost[resource] ~= 1 or next(cost) ~= resource or next(cost, resource) then
    return nil, "Dora's original first gift is unavailable"
  end
  if not member(state.UseRecord, npc) then return nil, "Dora's first gift requires a prior interaction with Dora" end
  if balance < cost[resource] then return nil, "insufficient guest GiftPoints" end

  -- CanReceiveGift checks funds through HasResource. Scope that read to
  -- this coroutine and call so the stock eligibility code sees the payer.
  game.walletGiftEligibility = { coroutine = coroutine.running(), seat = seat }
  local ok, canReceive = pcall(g.CanReceiveGift, target)
  game.walletGiftEligibility = nil
  if not ok or not canReceive
    or not g.IsTextLineEligible(run, target, lines, nil, nil, { Spending = cost }) then
    return nil, "Dora's original first gift requirements are unmet"
  end
  return { seat = seat, name = slot.name, slot = slot, generation = slot.connectionGeneration,
    actor = actor, target = target, lines = lines, amount = cost[resource], balance = balance,
    state = state, run = run, hero = hero, hub = hub, mapState = g.SessionMapState, load = g.SessionState.MapLoads }
end

local function sameQuote(a, b)
  return b and a.seat == b.seat and a.name == b.name and a.slot == b.slot and a.generation == b.generation
    and a.actor == b.actor and a.target == b.target and a.lines == b.lines and a.amount == b.amount
    and a.state == b.state and a.run == b.run and a.hero == b.hero and a.hub == b.hub
    and a.mapState == b.mapState and a.load == b.load
end

function Gift.quote(game, g, seat, requestedAction)
  if requestedAction ~= action then return nil, "unsupported wallet action" end
  if not Gift.install(game, g) then return nil, "stock gift hooks unavailable" end
  local candidate, reason = readQuote(game, g, seat)
  if not candidate then return nil, reason end
  game.walletGiftQuotes = game.walletGiftQuotes or {}
  local previous = game.walletGiftQuotes[seat]
  if sameQuote(candidate, previous) then
    candidate.id = previous.id
  else
    game.walletGiftQuoteSerial = (game.walletGiftQuoteSerial or 0) + 1
    candidate.id = game.walletGiftQuoteSerial
  end
  game.walletGiftQuotes[seat] = candidate
  return { id = candidate.id, action = action, seat = seat, cost = { [resource] = candidate.amount },
    balance = candidate.balance, target = npc }
end

function Gift.receipt(game, g, seat, requestedAction)
  if requestedAction ~= action then return nil, "unsupported wallet action" end
  local paid, reason = Wallet.paidUse(game, g, action)
  if reason then return nil, reason end
  local slot = game.session.slots[seat]
  if not slot then return nil, "seat has no reserved identity" end
  if paid and paid.name == slot.name then
    local gifted, talked, unlocked = stockProgress(g.GameState)
    local request = game.walletGiftRequest
    local failure = request and request.state == g.GameState and request.name == paid.name and request.failure
    return { action = action, seat = seat, name = paid.name, payer = "guest", target = npc, cost = paid.cost,
      status = gifted and talked and unlocked and "completed" or "paid",
      giftRecorded = gifted, conversationRecorded = talked, keepsakeUnlocked = unlocked, reason = failure or nil }
  end
  local pending = currentRequest(game, g)
  if pending and pending.slot == slot and pending.name == slot.name then
    return { action = action, seat = seat, name = slot.name, payer = "guest", target = npc,
      cost = { [resource] = pending.amount }, status = "scheduled",
      giftRecorded = false, conversationRecorded = false, keepsakeUnlocked = false }
  end
end

-- GiveGift freezes the original hero before the debit. Release the specific
-- stock blocks if the call throws in the same world, regardless of payment.
local function releaseGiftControls(game, g, request)
  if currentRequest(game, g) ~= request then return end
  local failed
  local function release(fn, ...)
    if not pcall(fn, ...) then failed = true end
  end
  local hero, target = request.hero, request.target
  local liveTarget = member(g.ActiveEnemies, target.ObjectId) == target
  release(g.RemoveInputBlock, { Name = "Gifting" })
  release(g.UnfreezePlayerUnit, "Gift")
  if hero.UntargetableFlags then hero.UntargetableFlags.Gift = nil end
  release(g.RemovePlayerImmuneToForce, "Gift")
  release(g.SetPlayerVulnerable, "Gift")
  release(g.RemoveTimerBlock, request.run, "Gifting")
  if liveTarget then
    target.ReceivingGift = false
    release(g.SetAvailableUseText, target)
  end

  -- The stock conversation uses separate input, HUD and screen flags. Touch
  -- only the conversation started by this gift and its own Dialog instance.
  local screen = member(g.ActiveScreens, "Dialog")
  if request.dialogue and (not screen or (screen.Source == target and screen.ClipboardText == conversation)) then
    release(g.RemoveInputBlock, { Name = "PlayTextLines" })
    release(g.UnfreezePlayerUnit, "PlayTextLines")
    if hero.UntargetableFlags then hero.UntargetableFlags.PlayTextLines = nil end
    release(g.SetPlayerVulnerable, "PlayTextLines")
    if liveTarget and member(target.InvulnerableFlags, "PlayTextLines") then
      release(g.SetUnitVulnerable, target, "PlayTextLines")
    end
    g.PlayingTextLines = false
    if screen then
      if not screen.Closing then release(g.OnScreenCloseStarted, screen) end
      release(g.OnScreenCloseFinished, screen)
      release(g.UnfreezePlayerUnit, "Dialog")
      if screen.CurrentPortraitId then release(g.Destroy, { Id = screen.CurrentPortraitId }) end
      if screen.LeakedIds then release(g.Destroy, { Ids = screen.LeakedIds }) end
    end
    local background = member(g.ScreenAnchors, "DialogueBackgroundId")
    if background and background ~= request.previousDialogueBackground then
      release(g.Destroy, { Id = background })
      g.ScreenAnchors.DialogueBackgroundId = request.previousDialogueBackground
    end
    release(g.ModifySubtitles, { SuppressLyrics = false })
    release(g.ShowCombatUI, "PlayTextLines")
  end
  release(g.ShowCombatUI, "GiveSelectedGift")
  return failed
end

function Gift.spend(game, g, seat, requestedAction, quoteId)
  local prior, reason = Gift.receipt(game, g, seat, requestedAction)
  if prior or reason then return prior, reason end
  local issued = game.walletGiftQuotes and game.walletGiftQuotes[seat]
  if not issued or issued.id ~= quoteId then return nil, "stale or missing gift quote" end
  game.walletGiftQuotes[seat] = nil
  local request, failure = readQuote(game, g, seat)
  if not request then return nil, failure end
  if not sameQuote(request, issued) then return nil, "stale gift quote" end

  local scheduled = pcall(g.thread, function()
    local fresh, invalid = readQuote(game, g, seat)
    if not sameQuote(request, fresh) then
      request.failure = invalid or "stale gift quote"
      return
    end
    request.running, request.coroutine = true, coroutine.running()
    game.walletGiftRequest = request
    local ok, err = pcall(g.GiveGift, request.target, resource, request.amount, request.lines)
    if not ok then
      request.failure = "stock Dora gift failed: " .. tostring(err):gsub("%c", " "):sub(1, 160)
    elseif not request.paid then
      request.failure = "stock Dora gift did not reach its payment boundary"
    end
    if request.failure and releaseGiftControls(game, g, request) then
      request.failure = request.failure .. ". Stock gift control cleanup incomplete"
    end
    request.running, request.coroutine = false, nil
  end)
  if not scheduled then return nil, "stock gift scheduler failed" end
  local receipt = Gift.receipt(game, g, seat, action)
  if receipt then return receipt end
  return nil, request.failure
end

function Gift.observeDialogue(game, g, original, target, lines, ...)
  local request = currentRequest(game, g)
  if not request or request.coroutine ~= coroutine.running() or request.target ~= target or request.lines ~= lines
    or g.PlayingTextLines or member(g.ActiveScreens, "Dialog") then
    return original(target, lines, ...)
  end
  request.dialogue = true
  request.previousDialogueBackground = member(g.ScreenAnchors, "DialogueBackgroundId")
  local results = table.pack(original(target, lines, ...))
  request.dialogue = false
  return table.unpack(results, 1, results.n)
end

function Gift.hasResource(game, g, original, name, amount, ...)
  local scoped = game.walletGiftEligibility
  if not scoped or scoped.coroutine ~= coroutine.running() then return original(name, amount, ...) end
  if amount == 0 then return true end
  local balance = Wallet.balance(game, g, scoped.seat, name)
  return balance ~= nil and balance >= (amount or 1)
end

function Gift.spendResources(game, g, original, cost, source, args, ...)
  local request = game.walletGiftRequest
  if not request or not request.running or request.coroutine ~= coroutine.running() then
    return original(cost, source, args, ...)
  end
  -- GiveGift calls SpendResources directly before the gift bookkeeping and
  -- first presentation wait. Never route a mismatched call to stock funds.
  if currentRequest(game, g) ~= request or request.paid or source ~= npc
    or type(args) ~= "table" or args.ShadowAnimName ~= "InCombatTextShadow_GiftBacking"
    or args.SkipQuestStatusCheck ~= true or type(cost) ~= "table" or next(cost) ~= resource
    or cost[resource] ~= request.amount or next(cost, resource) ~= nil
    or request.slot.connectionGeneration ~= request.generation then
    error("Dora gift payment context changed", 0)
  end
  local paid, reason = Wallet.debit(game, g, request.seat, request.slot, action, cost)
  if not paid then error(reason, 0) end
  request.paid = true
end

function Gift.install(game, g)
  if not game.session or not Session.isAuthority(game.session) then return false end
  local has, spend, dialogue = g.HasResource, g.SpendResources, g.PlayTextLines
  if type(has) ~= "function" or type(spend) ~= "function" or type(dialogue) ~= "function" then return false end
  -- The retained receiver dispatches to the current methods after Lua reload.
  if not game.walletGiftInstalled then
    g.HasResource = function(...) return game:ReadGiftResource(g, has, ...) end
    g.SpendResources = function(...) return game:PayGiftResources(g, spend, ...) end
    game.walletGiftInstalled = true
  end
  if not game.walletGiftDialogueInstalled then
    g.PlayTextLines = function(...) return game:ObserveWalletGiftDialogue(g, dialogue, ...) end
    game.walletGiftDialogueInstalled = true
  end
  return true
end

return Gift
