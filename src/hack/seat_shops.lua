-- Well / Surface / Store operations (`E_SHOP_OP`) and Crossroads hub claims
-- (`E_HUB_CLAIM`: Market, Garden, Cauldron, Shrine, Mailbox, Familiar).
-- Part of the Game class (hack/game.lua). Authority only.

local SeatUse = import("hack/seat_use.lua")

local Part = { methods = {} }
local Game = Part.methods

local runInSeat = SeatUse.runInSeat
local recordInteractDispatch = SeatUse.recordInteractDispatch
local deepCopyTable = SeatUse.deepCopyTable
local resourceAmountOf = SeatUse.resourceAmountOf
local canAffordCosts = SeatUse.canAffordCosts
local spendResources = SeatUse.spendResources
local addResource = SeatUse.addResource

-- ---- Well / Surface / World Store Helpers ----------------------------------

local function resolveShopItem(g, room, shopKind, slotIdx)
  if type(room) == "table" and type(room.Store) == "table" then
    if type(room.Store.StoreOptions) == "table" and room.Store.StoreOptions[slotIdx] ~= nil then
      return room.Store.StoreOptions[slotIdx], room.Store.StoreOptions, slotIdx
    end
    if type(room.Store.SpawnedStoreItems) == "table" and room.Store.SpawnedStoreItems[slotIdx] ~= nil then
      return room.Store.SpawnedStoreItems[slotIdx], room.Store.SpawnedStoreItems, slotIdx
    end
  end
  if shopKind == "world" and type(g.MapState) == "table" and type(g.MapState.ActiveObstacles) == "table" then
    local items = {}
    for id, obj in pairs(g.MapState.ActiveObstacles) do
      if type(obj) == "table" and (obj.OnUsedFunctionName == "UseStoreItem"
        or obj.OnUsedFunctionName == "PurchaseConsumableItem"
        or (obj.ResourceCosts ~= nil and obj.Purchased ~= true)) then
        items[#items + 1] = { id = id, obj = obj }
      end
    end
    table.sort(items, function(a, b) return a.id < b.id end)
    if items[slotIdx] then
      return items[slotIdx].obj, nil, nil
    end
  end
  return nil, nil, nil
end

local function shopCostsOf(item)
  if type(item) ~= "table" then return nil end
  if type(item.ResourceCosts) == "table" then return item.ResourceCosts end
  if type(item.Cost) == "number" and item.Cost > 0 then
    return { Money = item.Cost }
  end
  return nil
end

local function deliverShopItem(self, g, run, seat, item)
  if type(g.PurchaseConsumableItem) == "function" and item.ObjectId ~= nil then
    g.PurchaseConsumableItem(run, item)
  elseif type(g.UseStoreItem) == "function" and item.ObjectId ~= nil then
    g.UseStoreItem(item)
  elseif item.Type == "Trait" and type(g.AddTraitToHero) == "function" then
    g.AddTraitToHero({ TraitName = item.Name })
  elseif type(g.AddConsumableItem) == "function" then
    g.AddConsumableItem(run, item)
  elseif type(item.AddResources) == "table" and type(g.AddResources) == "function" then
    g.AddResources(item.AddResources, item.Name or "ShopOp")
  else
    local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
    if type(hero) == "table" then
      if item.Type == "Trait" and type(item.Name) == "string" then
        hero.Traits = hero.Traits or {}
        hero.Traits[#hero.Traits + 1] = { Name = item.Name }
      end
      if type(item.HealAmount) == "number" and item.HealAmount > 0 and type(hero.Health) == "number" then
        local maxHp = type(hero.MaxHealth) == "number" and hero.MaxHealth or (hero.Health + item.HealAmount)
        hero.Health = math.min(maxHp, hero.Health + item.HealAmount)
      end
    end
    if type(item.AddResources) == "table" then
      for rName, rAmt in pairs(item.AddResources) do
        addResource(g, rName, rAmt, item.Name or "ShopOp")
      end
    end
  end
end

-- Deep-copy and normalize a Hermes surface-shop delivery item per retail
-- SurfaceShopLogic.lua:478-490 & StoreLogic.lua:624-674 so delivered items
-- spawn at 0 cost with PendingShopItem=true (never re-listed as full price).
local function normalizeSurfaceDeliveryItem(item)
  local copy = deepCopyTable(item)
  if type(copy) ~= "table" then return copy end
  copy.Cost = 0
  copy.ResourceCosts = { Money = 0 }
  copy.CostOverride = 0
  copy.PendingShopItem = true
  copy.Purchased = nil
  copy.PendingDelivery = nil
  copy.BoughtFromShop = nil
  if type(copy.Args) == "table" then
    copy.Args.Cost = 0
    copy.Args.ResourceCosts = { Money = 0 }
    copy.Args.CostOverride = 0
    copy.Args.PendingShopItem = true
    copy.Args.BoughtFromShop = nil
  end
  return copy
end

local function isWorldSpawnableSurfaceItem(item)
  if type(item) ~= "table" then return false end
  return item.Name == "WeaponUpgradeDrop"
    or item.Name == "ShopHermesUpgrade"
    or item.Type == "Consumable"
    or item.Type == "Boon"
end

local function removePendingDeliveryTrait(g, hero, trait)
  if not trait then return end
  if type(g.RemoveTraitData) == "function" then
    g.RemoveTraitData(hero, trait, { SkipExpire = true })
    return
  end
  if type(hero) ~= "table" then return end
  if type(hero.TraitDictionary) == "table"
    and type(hero.TraitDictionary.StorePendingDeliveryItem) == "table" then
    local list = hero.TraitDictionary.StorePendingDeliveryItem
    for k, v in pairs(list) do
      if v == trait then
        if type(k) == "number" then table.remove(list, k) else list[k] = nil end
        break
      end
    end
  end
  if type(hero.Traits) == "table" then
    for i = #hero.Traits, 1, -1 do
      if hero.Traits[i] == trait then
        table.remove(hero.Traits, i)
        break
      end
    end
  end
end

local function collapseArray(g, tbl)
  if type(g.CollapseTable) == "function" then
    local res = g.CollapseTable(tbl)
    if type(res) == "table" then return res end
  end
  local keys, out = {}, {}
  for k in pairs(tbl) do
    if type(k) == "number" then keys[#keys + 1] = k end
  end
  table.sort(keys)
  for i = 1, #keys do
    out[#out + 1] = tbl[keys[i]]
  end
  return out
end

-- Execute validated & deduplicated E_SHOP_OP (`buy` | `speedup` | `sell` | `reroll`)
-- in the seat's context with real resource accounting, Hermes surface-shop speedup
-- delivery, and crash-free headless Well/Store reroll.
function Game:HandleShopOp(seat, msg)
  if type(msg) ~= "table" or msg.t ~= "E_SHOP_OP" then
    return nil, "invalid E_SHOP_OP"
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then
    return recordInteractDispatch(self, seat, msg.slotIdx, "shop:" .. tostring(msg.op), nil, "no_game")
  end
  local op, shopKind, slotIdx = msg.op, msg.shopKind, msg.slotIdx

  local function execute()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil

    if op == "buy" then
      local item, container, containerKey = resolveShopItem(g, room, shopKind, slotIdx)
      if type(item) ~= "table" or item.Purchased == true then
        return nil, "shop_slot_empty"
      end
      local costs = shopCostsOf(item)
      local canAfford, affordErr = canAffordCosts(g, costs)
      if not canAfford then return nil, affordErr end
      spendResources(g, costs, item.Name or "ShopOp")

      local isDelayedSurface = (shopKind == "surface")
        and (type(item.SpeedUpResourceCosts) == "table" or (type(item.RoomDelay) == "number" and item.RoomDelay > 0))
      if isDelayedSurface then
        item.Purchased = true
        item.PendingDelivery = true
        if run then run.SurfaceShopPurchases = (run.SurfaceShopPurchases or 0) + 1 end
        if type(g.GameState) == "table" then
          g.GameState.SurfaceShopPurchases = (g.GameState.SurfaceShopPurchases or 0) + 1
        end
        if type(g.TraitData) == "table" and type(g.TraitData.StorePendingDeliveryItem) == "table"
          and type(g.AddTraitToHero) == "function" then
          local shopTrait = deepCopyTable(g.TraitData.StorePendingDeliveryItem)
          shopTrait.RemainingUses = item.RoomDelay
          shopTrait.ShopItemName = item.Name
          shopTrait.AcquiredDepth = run and run.RunDepthCache or nil
          shopTrait.OnExpire = { SpawnShopItem = normalizeSurfaceDeliveryItem(item) }
          if item.Name == "SpellDrop" and run then run.PendingSpellDrop = true end
          g.AddTraitToHero({ TraitData = shopTrait, SkipUIUpdate = true })
        end
        return "shop:buy:" .. tostring(item.Name or slotIdx)
      end

      deliverShopItem(self, g, run, seat, item)
      item.Purchased = true
      if container ~= nil and containerKey ~= nil then
        container[containerKey] = nil
      end
      if room and type(containerKey) == "number" then
        room.IndexesPurchased = room.IndexesPurchased or {}
        room.IndexesPurchased[#room.IndexesPurchased + 1] = containerKey
      end
      if run then run.WellPurchases = (run.WellPurchases or 0) + 1 end
      return "shop:buy:" .. tostring(item.Name or slotIdx)
    end

    if op == "speedup" then
      if shopKind ~= "surface" then return nil, "speedup_requires_surface_shop" end
      local item, container, containerKey = resolveShopItem(g, room, shopKind, slotIdx)
      if type(item) ~= "table" then return nil, "shop_slot_empty" end
      if item.Purchased ~= true then return nil, "not_purchased" end
      if item.Delivered == true or item.SpeedUpCompleted == true then return nil, "already_delivered" end
      local costs = type(item.SpeedUpResourceCosts) == "table" and item.SpeedUpResourceCosts
        or (type(item.SpeedUpCost) == "number" and item.SpeedUpCost > 0 and { Money = item.SpeedUpCost })
        or nil
      local canAfford, affordErr = canAffordCosts(g, costs)
      if not canAfford then return nil, affordErr end

      local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
      local matchedTrait = nil
      if type(hero) == "table" and type(hero.TraitDictionary) == "table"
        and type(hero.TraitDictionary.StorePendingDeliveryItem) == "table" then
        for _, trait in pairs(hero.TraitDictionary.StorePendingDeliveryItem) do
          if type(trait) == "table" and trait.ShopItemName == item.Name then
            matchedTrait = trait
            break
          end
        end
      end

      local rawSpawnItem = (matchedTrait and type(matchedTrait.OnExpire) == "table"
        and type(matchedTrait.OnExpire.SpawnShopItem) == "table")
        and matchedTrait.OnExpire.SpawnShopItem or item
      local spawnPayload = normalizeSurfaceDeliveryItem(rawSpawnItem)
      local useWorldSpawn = (type(g.SpawnStoreItemInWorld) == "function")
        and (isWorldSpawnableSurfaceItem(spawnPayload) or type(spawnPayload.AddResources) ~= "table")

      if useWorldSpawn then
        local spawnPointId = type(g.SelectSurfaceItemSpawnPoint) == "function" and g.SelectSurfaceItemSpawnPoint() or nil
        -- Atomic guard: never charge rush cost or remove pending trait if world spawn fails.
        local okSpawn, spawnedItem = pcall(g.SpawnStoreItemInWorld, spawnPayload, spawnPointId)
        if not okSpawn or spawnedItem == nil then
          return nil, okSpawn and "surface_delivery_spawn_failed" or ("surface_delivery_spawn_failed:" .. tostring(spawnedItem))
        end
        if type(spawnedItem) == "table" then spawnedItem.BlockBoughtTextLines = true end
        spendResources(g, costs, item.Name or "SurfaceShopSpeedUp")
      else
        spendResources(g, costs, item.Name or "SurfaceShopSpeedUp")
        deliverShopItem(self, g, run, seat, item)
      end

      if matchedTrait then removePendingDeliveryTrait(g, hero, matchedTrait) end
      item.Delivered = true
      item.SpeedUpCompleted = true
      item.PendingDelivery = false
      if container ~= nil and containerKey ~= nil then container[containerKey] = nil end
      if run then run.SurfaceShopPurchases = (run.SurfaceShopPurchases or 0) + 1 end
      if type(g.GameState) == "table" then
        g.GameState.SurfaceShopPurchases = (g.GameState.SurfaceShopPurchases or 0) + 1
      end
      return "shop:speedup:" .. tostring(item.Name or slotIdx)
    end

    if op == "sell" then
      local sellOpts = room and type(room.SellOptions) == "table" and room.SellOptions or nil
      local sellData = sellOpts and sellOpts[slotIdx] or nil
      if type(sellData) ~= "table" then return nil, "sell_slot_empty" end
      local traitName = sellData.Name or sellData.UpgradeName
      local sellValue = tonumber(sellData.Value) or 0
      if type(g.RemoveWeaponTrait) == "function" and traitName then
        g.RemoveWeaponTrait(traitName, { Silent = true })
      elseif type(g.RemoveTrait) == "function" and run and run.Hero and traitName then
        g.RemoveTrait(run.Hero, traitName)
      elseif type(g.SellTrait) == "function" and traitName then
        g.SellTrait(run, traitName)
      else
        local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
        if type(hero) == "table" and type(hero.Traits) == "table" and traitName then
          for i = #hero.Traits, 1, -1 do
            local tr = hero.Traits[i]
            if (type(tr) == "table" and tr.Name == traitName) or tr == traitName then
              table.remove(hero.Traits, i)
              break
            end
          end
        end
      end
      if sellValue > 0 then addResource(g, "Money", sellValue, "TraitSell") end
      sellOpts[slotIdx] = nil
      room.TraitsSold = (room.TraitsSold or 0) + 1
      return "shop:sell:" .. tostring(traitName or slotIdx)
    end

    -- Headless retail store reroll (StoreLogic.lua:261-278): never passes nil
    -- screen into DestroyStoreButtons; commits NumRerolls strictly after success.
    if op == "reroll" then
      if run and type(run.NumRerolls) == "number" and run.NumRerolls <= 0 then
        return nil, "no_rerolls"
      end
      if shopKind == "sell" and type(g.GenerateSellTraitShop) == "function" and room then
        local prevSell = room.SellOptions
        local okSell, errSell = pcall(function()
          room.SellOptions = nil
          g.GenerateSellTraitShop(room, {})
        end)
        if not okSell then
          room.SellOptions = prevSell
          return nil, "sell_reroll_failed:" .. tostring(errSell)
        end
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        return "shop:reroll:sell"
      end

      if room and type(room.Store) == "table" and type(g.FillInShopOptions) == "function" then
        local curOpts = room.Store.StoreOptions
        if type(curOpts) ~= "table" or next(curOpts) == nil then
          return nil, "shop_empty"
        end
        local exclusionNames = nil
        if type(g.GetRandomValue) == "function" then
          local picked = g.GetRandomValue(curOpts)
          if type(picked) == "table" and type(picked.Name) == "string" then
            exclusionNames = { picked.Name }
          end
        end
        if not exclusionNames then
          for _, opt in pairs(curOpts) do
            if type(opt) == "table" and type(opt.Name) == "string" then
              exclusionNames = { opt.Name }
              break
            end
          end
        end
        local storeData = nil
        if type(g.StoreData) == "table" then
          storeData = (shopKind == "surface") and (g.StoreData.SurfaceShop or g.StoreData.WorldShop) or g.StoreData.RoomShop
        end
        local okFill, res = pcall(g.FillInShopOptions, {
          StoreData = storeData or room.Store,
          RoomName = room.Name,
          ExclusionNames = exclusionNames,
        })
        if not okFill then
          return nil, "shop_reroll_failed:" .. tostring(res)
        end
        local newOptions = type(res) == "table"
          and (type(res.StoreOptions) == "table" and res.StoreOptions or (next(res) ~= nil and res or nil))
          or nil
        if type(newOptions) ~= "table" or next(newOptions) == nil then
          return nil, "shop_reroll_failed"
        end
        if type(room.IndexesPurchased) == "table" and next(room.IndexesPurchased) ~= nil then
          for _, idx in pairs(room.IndexesPurchased) do
            newOptions[idx] = nil
          end
          newOptions = collapseArray(g, newOptions)
        end
        room.Store.StoreOptions = newOptions
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        return "shop:reroll:headless"
      end

      if type(g.RerollStore) == "function" then
        local headlessScreen = { Name = "Store", Components = {} }
        local okReroll, errReroll = pcall(g.RerollStore, headlessScreen, { Data = room and room.Store or nil })
        if not okReroll then
          return nil, "shop_reroll_failed:" .. tostring(errReroll)
        end
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        return "shop:reroll:store"
      end
      return nil, "shop_reroll_unavailable"
    end

    return nil, "unsupported_shop_op:" .. tostring(op)
  end

  local res, why = runInSeat(self, seat, execute)
  return recordInteractDispatch(self, seat, slotIdx, "shop:" .. tostring(op), res, why)
end

-- ---- Crossroads Hub Claims (Market / Garden / Cauldron / Shrine / Mailbox / Familiar)

-- Resolve market stock strictly from live generated CurrentRun.MarketItems /
-- GameState.MarketItems (MarketLogic.lua:10-42, 554-557). Enforces symmetric
-- FlipSides buy vs sell direction on every lookup path (including slotIdx) and
-- never reads/mutates static ScreenData as live stock.
local function findMarketItem(g, run, mode, itemKey, slotIdx)
  if mode ~= "buy" and mode ~= "sell_one" and mode ~= "sell_all" then return nil end
  local isSell = (mode == "sell_one" or mode == "sell_all")
  local staticCategories = type(g.ScreenData) == "table"
    and type(g.ScreenData.MarketScreen) == "table"
    and type(g.ScreenData.MarketScreen.ItemCategories) == "table"
    and g.ScreenData.MarketScreen.ItemCategories or nil

  local function isItemEntry(tbl)
    return type(tbl) == "table"
      and (tbl.BuyName ~= nil or tbl.SellName ~= nil or type(tbl.Cost) == "table" or tbl.BuyAmount ~= nil)
  end

  local function categoryEligible(catIdx)
    if not staticCategories or type(catIdx) ~= "number" then return true end
    local cat = staticCategories[catIdx]
    if type(cat) == "table" and type(cat.GameStateRequirements) == "table"
      and type(g.IsGameStateEligible) == "function"
      and not g.IsGameStateEligible(cat, cat.GameStateRequirements) then
      return false
    end
    return true
  end

  local function resolveFlipSides(catIdx, containerEntry, item)
    if type(item) == "table" and type(item.FlipSides) == "boolean" then return item.FlipSides end
    if type(containerEntry) == "table" and type(containerEntry.FlipSides) == "boolean" then return containerEntry.FlipSides end
    if staticCategories and type(catIdx) == "number" and type(staticCategories[catIdx]) == "table" then
      return staticCategories[catIdx].FlipSides == true
    end
    return false
  end

  local function itemEligible(item)
    if item.HasUnmetRequirements == true then return false end
    if type(item.GameStateRequirements) == "table" and type(g.IsGameStateEligible) == "function"
      and not g.IsGameStateEligible(item, item.GameStateRequirements) then
      return false
    end
    return true
  end

  local function matchesEntry(item)
    if not isItemEntry(item) then return false end
    if isSell then
      return (type(item.Cost) == "table" and item.Cost[itemKey] ~= nil)
        or item.SellName == itemKey or item.Name == itemKey
    end
    return item.BuyName == itemKey or item.Name == itemKey
  end

  local containers = {}
  if type(run) == "table" and type(run.MarketItems) == "table" then containers[#containers + 1] = run.MarketItems end
  if type(g.GameState) == "table" and type(g.GameState.MarketItems) == "table" then containers[#containers + 1] = g.GameState.MarketItems end

  local soldOutMatch = nil
  local function consider(candidate, catIdx, containerEntry)
    if type(candidate) ~= "table" then return nil end
    if resolveFlipSides(catIdx, containerEntry, candidate) ~= isSell then return nil end
    if not matchesEntry(candidate) or not itemEligible(candidate) then return nil end
    if candidate.SoldOut == true then
      soldOutMatch = soldOutMatch or candidate
      return nil
    end
    return candidate
  end

  local function sortedKeys(tbl)
    local numKeys, otherKeys = {}, {}
    for k in pairs(tbl) do
      if type(k) == "number" then numKeys[#numKeys + 1] = k else otherKeys[#otherKeys + 1] = k end
    end
    table.sort(numKeys)
    table.sort(otherKeys, function(a, b) return tostring(a) < tostring(b) end)
    for i = 1, #otherKeys do numKeys[#numKeys + 1] = otherKeys[i] end
    return numKeys
  end

  for _, root in ipairs(containers) do
    for _, catKey in ipairs(sortedKeys(root)) do
      local entry = root[catKey]
      if type(entry) == "table" and categoryEligible(catKey) then
        if isItemEntry(entry) then
          if slotIdx == nil or catKey == slotIdx then
            local direct = consider(entry, catKey, nil)
            if direct then return direct end
          end
        elseif type(slotIdx) == "number" then
          local slotHit = consider(entry[slotIdx], catKey, entry)
          if slotHit then return slotHit end
        else
          for _, subKey in ipairs(sortedKeys(entry)) do
            local subHit = consider(entry[subKey], catKey, entry)
            if subHit then return subHit end
          end
        end
      end
    end
  end
  return soldOutMatch
end

local function findMailboxItem(run, orderId)
  local items = type(run) == "table" and type(run.MailboxItems) == "table" and run.MailboxItems or nil
  if not items then return nil end
  for _, entry in pairs(items) do
    if type(entry) == "table" then
      if entry.BuyName == orderId or entry.Name == orderId then
        return entry
      end
      for _, sub in pairs(entry) do
        if type(sub) == "table" and (sub.BuyName == orderId or sub.Name == orderId) then
          return sub
        end
      end
    end
  end
  return nil
end

function Game:HandleHubClaim(seat, msg)
  if type(msg) ~= "table" or msg.t ~= "E_HUB_CLAIM" or type(msg.payload) ~= "table" then
    return nil, "invalid E_HUB_CLAIM"
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then
    return recordInteractDispatch(self, seat, msg.opToken, "hub_claim", nil, "no_game")
  end
  local p = msg.payload
  local kind = p.kind
  local isLocalHub = (type(self.HubMode) == "function" and self:HubMode() == "local")

  local function execute()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil

    if kind == "market_trade" then
      local mode, itemKey, slotIdx = p.mode, p.itemKey, p.slotIdx
      local item = findMarketItem(g, run, mode, itemKey, slotIdx)
      if type(item) ~= "table" then return nil, "market_item_not_found" end
      if item.SoldOut == true then return nil, "market_item_sold_out" end
      local buyName = item.BuyName or itemKey
      local buyAmount = tonumber(item.BuyAmount) or 1
      local costs = type(item.Cost) == "table" and item.Cost or nil

      if mode == "sell_all" then
        local sellKey, unitCost = nil, 1
        if type(costs) == "table" then
          if costs[itemKey] ~= nil then
            sellKey, unitCost = itemKey, tonumber(costs[itemKey]) or 1
          else
            for k, v in pairs(costs) do
              sellKey, unitCost = k, tonumber(v) or 1
              break
            end
          end
        else
          sellKey = itemKey
        end
        if not sellKey or unitCost <= 0 then return nil, "invalid_market_cost" end
        local count = math.floor(resourceAmountOf(g, sellKey) / unitCost)
        if count <= 0 then return nil, "insufficient_" .. tostring(sellKey) end
        spendResources(g, { [sellKey] = unitCost * count }, "ResourceShop")
        addResource(g, buyName, buyAmount * count, "ResourceShop")
        item.SoldOut = true
      else
        local canAfford, affordErr = canAffordCosts(g, costs)
        if not canAfford then return nil, affordErr end
        spendResources(g, costs, "ResourceShop")
        addResource(g, buyName, buyAmount, "ResourceShop")
        if not item.Priority then item.SoldOut = true end
      end
      if type(g.GameState) == "table" then
        g.GameState.MarketSales = (tonumber(g.GameState.MarketSales) or 0) + 1
      end
      return "hub_claim:market_trade:" .. tostring(itemKey)
    end

    if kind == "garden_plant" then
      if isLocalHub and type(self.HubClaim) == "function" then
        return self:HubClaim(seat, {
          id = msg.opToken, kind = "plant", target = p.plotId, arg = p.seedName, multi = p.multiMode,
        }, self:UseClock())
      end
      local plots = type(g.GameState) == "table" and type(g.GameState.GardenPlots) == "table" and g.GameState.GardenPlots or nil
      local plot = plots and plots[p.plotId] or nil
      if type(plot) ~= "table" then return nil, "no_plot_" .. tostring(p.plotId) end
      if plot.SeedName ~= nil then return nil, "already_planted" end
      if resourceAmountOf(g, p.seedName) < 1 then return nil, "insufficient_" .. tostring(p.seedName) end
      spendResources(g, { [p.seedName] = 1 }, "GardenPlant")
      plot.SeedName = p.seedName
      plot.GrowTimeRemaining = (type(g.GardenData) == "table" and type(g.GardenData.Seeds) == "table"
        and type(g.GardenData.Seeds[p.seedName]) == "table" and g.GardenData.Seeds[p.seedName].GrowTime) or 1
      plot.ReadyForHarvest = false
      return "hub_claim:garden_plant:" .. tostring(p.seedName)
    end

    if kind == "cauldron_cook" then
      local cookStatus = type(g.GameState) == "table" and type(g.GameState.CookStatus) == "table" and g.GameState.CookStatus or nil
      if cookStatus then
        local matchKey, matchRec = nil, nil
        if type(cookStatus[p.recipeId]) == "table" then
          matchKey, matchRec = p.recipeId, cookStatus[p.recipeId]
        else
          for k, rec in pairs(cookStatus) do
            if type(rec) == "table" and rec.ItemName == p.recipeId then
              matchKey, matchRec = k, rec
              break
            end
          end
        end
        if matchRec then
          if isLocalHub and type(self.HubClaim) == "function" then
            return self:HubClaim(seat, { id = msg.opToken, kind = "cook", target = matchKey }, self:UseClock())
          end
          if (tonumber(matchRec.TimeRemaining) or 0) > 0 then return nil, "cauldron_not_ready" end
          local itemName = matchRec.ItemName or p.recipeId
          local recipeData = type(g.WorldUpgradeData) == "table" and g.WorldUpgradeData[itemName] or nil
          cookStatus[matchKey] = nil
          if type(recipeData) == "table" and type(recipeData.AddResources) == "table" then
            for rName, rAmt in pairs(recipeData.AddResources) do
              addResource(g, rName, rAmt, "CauldronCook")
            end
          end
          if type(g.GameState) == "table" then
            g.GameState.WorldUpgradesAdded = g.GameState.WorldUpgradesAdded or {}
            g.GameState.WorldUpgradesAdded[itemName] = true
          end
          return "hub_claim:cauldron_cook:" .. tostring(itemName)
        end
      end
      local recipe = type(g.WorldUpgradeData) == "table" and g.WorldUpgradeData[p.recipeId] or nil
      if type(recipe) == "table" then
        local canAfford, affordErr = canAffordCosts(g, recipe.Cost)
        if not canAfford then return nil, affordErr end
        spendResources(g, recipe.Cost, p.recipeId)
        if type(g.GameState) == "table" then
          g.GameState.CookStatus = g.GameState.CookStatus or {}
          g.GameState.CookStatus[p.recipeId] = { ItemName = p.recipeId, TimeRemaining = tonumber(recipe.CookTime) or 0 }
        end
        return "hub_claim:cauldron_cook:" .. tostring(p.recipeId)
      end
      return nil, "cauldron_recipe_not_found"
    end

    if kind == "shrine_lease" then
      if isLocalHub and type(self.HubClaim) == "function" then
        local mapped = (p.op == "acquire") and "shrine" or "shrineClose"
        return self:HubClaim(seat, { id = msg.opToken, kind = mapped, target = 1 }, self:UseClock())
      end
      local c = type(self.HubClaimState) == "function" and self:HubClaimState() or nil
      if not c then
        self.hubClaims = self.hubClaims or { queue = {}, served = 0, denied = 0, failed = 0 }
        c = self.hubClaims
      end
      if p.op == "acquire" then
        if c.shrine and c.shrine.seat ~= seat then
          return nil, "held_by_seat_" .. tostring(c.shrine.seat)
        end
        c.shrine = { seat = seat, id = msg.opToken, load = g.SessionState and g.SessionState.MapLoads }
        return "hub_claim:shrine_lease:acquire"
      elseif p.op == "release" or p.op == "commit" then
        if not c.shrine or c.shrine.seat ~= seat then return nil, "no_shrine_lease" end
        c.shrine = nil
        return "hub_claim:shrine_lease:" .. tostring(p.op)
      end
      return nil, "invalid_shrine_lease_op"
    end

    if kind == "mailbox_order" then
      local item = findMailboxItem(run, p.orderId)
      if type(item) ~= "table" then return nil, "mailbox_order_not_found" end
      if item.SoldOut == true then return nil, "mailbox_order_sold_out" end
      local canAfford, affordErr = canAffordCosts(g, item.Cost)
      if not canAfford then return nil, affordErr end
      spendResources(g, item.Cost, "MailboxOrder")
      item.SoldOut = true
      if item.BuyName then
        addResource(g, item.BuyName, tonumber(item.BuyAmount) or 1, "MailboxOrder")
      end
      if type(g.GameState) == "table" then
        g.GameState.MailboxSales = (tonumber(g.GameState.MailboxSales) or 0) + 1
      end
      return "hub_claim:mailbox_order:" .. tostring(p.orderId)
    end

    if kind == "familiar_equip" then
      if type(g.FamiliarData) == "table" and next(g.FamiliarData) ~= nil and g.FamiliarData[p.familiarId] == nil then
        return nil, "unknown_familiar"
      end
      if type(g.GameState) == "table" and type(g.GameState.FamiliarsUnlocked) == "table"
        and next(g.GameState.FamiliarsUnlocked) ~= nil and not g.GameState.FamiliarsUnlocked[p.familiarId] then
        return nil, "familiar_locked"
      end
      if type(g.EquipFamiliar) == "function" then
        local famObj = type(g.FamiliarData) == "table" and g.FamiliarData[p.familiarId] or { Name = p.familiarId }
        g.EquipFamiliar(famObj, { FamiliarName = p.familiarId, EnableAI = true })
      end
      if type(g.GameState) == "table" then
        g.GameState.EquippedFamiliar = p.familiarId
      end
      return "hub_claim:familiar_equip:" .. tostring(p.familiarId)
    end

    return nil, "unsupported_hub_claim:" .. tostring(kind)
  end

  local res, why = runInSeat(self, seat, execute)
  return recordInteractDispatch(self, seat, msg.opToken, "hub_claim:" .. tostring(kind), res, why)
end

return Part
