---@meta _
---@diagnostic disable: lowercase-global

-- Build the runtime module graph without registering callbacks or polling.

local Session = import("protocol/session.lua")
local Menu = import("hack/menu.lua")
local Game = import("hack/game.lua")

assert(type(Game.NightStatus) == "function", "hack/game.lua is missing night status")

assert(type(Game.ObserveHeroSetup) == "function" and type(Game.InstallHubObserver) == "function",
  "hack/game.lua is missing hub observation callbacks")
assert(type(Game.ReadGiftResource) == "function" and type(Game.PayGiftResources) == "function"
  and type(Game.ObserveWalletGiftDialogue) == "function",
  "hack/game.lua is missing wallet gift callbacks")
assert(type(Game.GuestCombatRun) == "function" and type(Game.UpdatePrivateCrossroads) == "function",
  "hack/game.lua is missing guest room or private Crossroads callbacks")

import("protocol/codec.lua")
import("protocol/messages.lua")
import("gameplay/party.lua")
import("gameplay/death.lua")
import("gameplay/scaling.lua")
import("gameplay/loot.lua")
import("authority/loop.lua")
import("hack/engine.lua")
import("net/loopback.lua")
import("client/input.lua")

assert(type(Game.ObserveGardenPlant) == "function" and type(Game.ObserveGardenSpend) == "function"
  and type(Game.ObserveGardenUse) == "function" and type(Game.ObserveGardenSynchronize) == "function"
  and type(Game.ObserveGardenBonus) == "function" and type(Game.ObserveGardenBonusResource) == "function",
  "hack/game.lua is missing garden callbacks")

-- Older reload coordinators still import ready.lua before adopting Game.
-- These methods are called by the retained wrappers in the stock globals.
for _, method in ipairs({ "InstallPrimaryDown", "ObservePrimaryDown", "StagePrimaryDown", "UseWhilePrimaryDown",
  "InstallQuestHooks", "CashOutQuest", "ClaimHubQuest", "QuestCashOutStatus",
  "ObserveQuestCashOut", "ObserveQuestResource", "ObserveQuestCallback",
  "ObserveQuestPresentation", "ObserveQuestScreenOpened" }) do
  assert(type(Game[method]) == "function", "hack/game.lua is missing " .. method)
end

return { Session = Session, Menu = Menu, Game = Game }
