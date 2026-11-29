-- Run write and read in separate Lua processes against a new disposable directory.
package.path = "src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
local Journal = import("hack/crossroads_checkpoint.lua")
local State = import("hack/crossroads_state.lua")
local Session = import("protocol/session.lua")
local Wallet = import("hack/hub_wallet.lua")
local mode, root = assert(arg[1]), assert(arg[2])
for _, path in ipairs({ "src/reload.lua", "src/hack/menu.lua", "src/hack/crossroads_profile.lua",
  "src/authority/server.lua", "src/dev/hub_rewards.lua" }) do
  assert(loadfile(path))
end
local profile = { name = "proof", names = { "Ari", "Kai with space", "Mo", "Sol" } }
local function crop(name) return { AddResources = { [name] = 1 } } end
local g = {
  GardenData = { PlotOrder = { 630, 631 }, Seeds = { SeedMystery = { RandomOutcomes = { crop("Plant") } } } },
  ResourceData = { Plant = { IconPath = "plant.png" } }, GetFirstKey = next,
  CurrentRun = { Hero = { ObjectId = 900 } },
  GameState = { GardenPlots = {}, GiftRecord = {}, GiftTextLinesOrderRecord = {} },
}
local session = Session.new("serve", 4)
local members, outcomes = {}, {}
for seat, name in ipairs(profile.names) do
  assert(Session.join(session, name, seat))
  members[seat] = { name = name, primary = seat == 1 }
  outcomes[seat] = { key = seat, resources = { Plant = 1 }, bonusSeed = "SeedMystery" }
end
local game = { session = session, hostSeat = 1, BindHero = function() return 900 end }
local planting = { captured = { members = members }, outcomes = outcomes, hostKey = 1, basis = "planted" }
local prophecies = { [1] = { GiftPoints = 1 }, [2] = { GiftPoints = 1 },
  [3] = { GiftPoints = 1 }, [4] = { GiftPoints = 1 } }
local harvest = { [1] = { Plant = 1 }, [2] = { Plant = 1, SeedMystery = 1 },
  [3] = { Plant = 1 }, [4] = { Plant = 1 } }
local state = g.GameState

if mode == "write" then
  assert(Journal.read(root) == nil)
  state.Resources = { GiftPoints = 1, Plant = 1, SeedMystery = 1 }
  state.GardenPlots = { [630] = { TimesUsed = 8, ObjectId = 630, PlantId = 1111, ReadyForHarvest = false },
    [631] = { TimesUsed = 2, SeedName = "SeedMystery", StartingGrowTime = 11,
      GrowTimeRemaining = 0, ReadyForHarvest = true, OutcomeKey = 1, PlantId = 1112 } }
  state.QuestStatus = { QuestUnlockMoros = "CashedOut" }
  state.TextLinesRecord = { DoraGift01 = true }
  state.GiftPresentation = { DoorHealReserveKeepsake = true }
  state.GiftRecord = { NPC_Dora_01 = { "GiftPoints", GiftPoints = 1 } }
  state.GiftTextLinesOrderRecord = { NPC_Dora_01 = { "DoraGift01" } }
  state[State.quests] = { QuestUnlockMoros = { phase = "settled", resource = "GiftPoints", amount = 1 } }
  state[State.garden] = { version = 1, salt = 90, pending = {},
    records = {
      ["garden:630:8"] = { captured = planting.captured, outcomes = outcomes, phase = "settled",
        primaryBonus = { seat = 1, seed = "SeedMystery" }, bonuses = { [2] = { won = true, seed = "SeedMystery" } } },
      ["garden:631:2"] = planting,
    } }
  assert(Wallet.settle(game, g, { members = members }, "quest:QuestUnlockMoros", prophecies))
  assert(Wallet.settle(game, g, { members = members }, "garden:630:8", harvest))
  assert(Wallet.debit(game, g, 2, session.slots[2], "gift:dora-first", { GiftPoints = 1 }))
  local older = Journal.encode(State.capture(g, profile))
  assert(Journal.commit(root, 1, older))
  state.Resources.GiftPoints = 0 -- Later native spending becomes the new absolute balance.
  local latest = Journal.encode(State.capture(g, profile))
  assert(Journal.commit(root, 2, latest))
  assert(Journal.readSlot(root, 1).payload == older)
  assert(Journal.readSlot(root, 0).payload == latest)
  local torn = assert(io.open(root .. "/checkpoint.1.tmp", "wb"))
  assert(torn:write("H2TCP1 3 999 00000000\npartial"))
  assert(torn:close())
  print("published checkpoints 1 and 2; left an unpublished partial write")
elseif mode == "read" then
  local checkpoint, warning = Journal.read(root)
  assert(not warning and checkpoint.generation == 2)
  local save = checkpoint.value
  assert(save.ledgers.garden.records["garden:1:8"] and not save.ledgers.garden.records["garden:630:8"])
  assert(save.plots[1].ObjectId == nil and save.plots[2].PlantId == nil)
  assert(not pcall(State.restore, g, { name = "other", names = profile.names }, save))
  assert(not pcall(State.restore, g, { name = "proof", names = { "Ari", "Mo", "Kai with space", "Sol" } }, save))
  g.GardenData.PlotOrder = { 730, 731 }
  State.restore(g, profile, save)
  assert(state.QuestStatus.QuestUnlockMoros == "CashedOut")
  assert(state.GiftRecord.NPC_Dora_01.GiftPoints == 1 and state.GiftRecord.NPC_Dora_01[1] == "GiftPoints")
  assert(state.TextLinesRecord.DoraGift01 and state.GiftPresentation.DoorHealReserveKeepsake)
  assert(state.GardenPlots[730].TimesUsed == 8 and state.GardenPlots[730].SeedName == nil)
  assert(state.GardenPlots[731].TimesUsed == 2 and state.GardenPlots[731].ReadyForHarvest)
  assert(state[State.garden].records["garden:730:8"].primaryBonus.seed == "SeedMystery")
  assert(state[State.garden].records["garden:730:8"].bonuses[2].won)
  assert(state[State.garden].records["garden:731:2"].outcomes[4].key == 4)
  assert(Wallet.balance(game, g, 1, "GiftPoints") == 0 and Wallet.balance(game, g, 1, "SeedMystery") == 1)
  assert(Wallet.balance(game, g, 2, "GiftPoints") == 0 and Wallet.balance(game, g, 3, "GiftPoints") == 1)
  assert(Wallet.receipt(game, g, 2, "garden:730:8").resources.SeedMystery == 1)
  assert(Wallet.paidUse(game, g, "gift:dora-first").name == profile.names[2])
  assert(Wallet.settle(game, g, { members = members }, "quest:QuestUnlockMoros", prophecies))
  assert(Wallet.balance(game, g, 2, "GiftPoints") == 0 and Wallet.balance(game, g, 3, "GiftPoints") == 1)
  local damaged = assert(io.open(root .. "/checkpoint.0", "ab"))
  assert(damaged:write("corrupt"))
  assert(damaged:close())
  local older, errorText = Journal.read(root)
  assert(older.generation == 1 and errorText)
  print("restored checkpoint 2 with roster, stock spend, quest, gift, crops and wallets; rejected stale identity and replayed without a duplicate; recovered checkpoint 1 after slot damage")
else
  error("expected write or read")
end
