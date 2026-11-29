return function(root, test)
  test("Campaign boot attests the stock opening and retains world identity", function()
    -- Exercise the boot attestation without launching the retail engine.
    local room = { Name = "F_Opening01" }
    local stock = {
      GameData = { WorldUpgradeAutomaticUnlocks = { "Cosmetic_TentBlanket01" } },
      RoomData = { F_Opening01 = { GameStart = true } },
      SessionState = { MapLoads = 1 },
      GameState = {
        RunHistory = {},
        QuestStatus = {},
        QuestsCompleted = {},
        WorldUpgrades = { Cosmetic_TentBlanket01 = true },
        WorldUpgradesAdded = { Cosmetic_TentBlanket01 = true },
      },
    }
    local saveAllowed = false
    stock.GetConfigOptionValue = function(option)
      assert(option.Name == "AllowSaveLoad")
      return saveAllowed
    end
    local env = setmetatable({
      rom = { game = stock },
      config = { stageName = "Campaign", stageWorldId = "test-world" },
    }, { __index = _G })
    local load = assert(loadfile(root .. "/tools/stages/campaign-boot.lua", "t", env))
    local Boot = load()
    local authority = {
      ActiveRoom = function() return room end,
      IsRoomReady = function(_, name) return name == room.Name end,
    }
    local function read(game)
      local line
      Boot.write({ write = function(_, row) line = row end }, game)
      return line
    end
    local function assertUnconfirmed(game)
      assert(read(game) == nil)
      local rejected, reason = Boot.submit({}, game, "campaign", {})
      assert(rejected == nil and reason == "campaign-world-unconfirmed")
    end

    local profile = stock.GameState
    profile.WorldUpgrades.WorldUpgradeQuestLog = true
    assertUnconfirmed(authority)
    profile.WorldUpgrades.WorldUpgradeQuestLog = nil
    profile.QuestStatus.QuestUnlockMoros = "Complete"
    assertUnconfirmed(authority)
    profile.QuestStatus.QuestUnlockMoros = nil
    saveAllowed = true
    assertUnconfirmed(authority)
    saveAllowed = false

    local baseline = "campaignBoot=test-world source=new-game fresh=true map=F_Opening01 generation=1 "
      .. "illegal=false runs=0 questFlags=0 stockWorldUpgrades=1 nonDefaultWorldUpgrades=0 intact="
    assert(read(authority) == baseline .. "true\n")
    local words = { "env", "campaign", "request", "1", "offer" }
    local adapter = { submit = function(game, verb, received)
      assert(game == authority and verb == "campaign" and received == words)
      return received[3]
    end }
    assert(Boot.submit(adapter, authority, "campaign", words) == "request")

    -- An ordinary stock transition may archive a run and replace the current run.
    room = { Name = "Hub_Main" }
    stock.CurrentRun = { CurrentRoom = room }
    stock.SessionState.MapLoads = 12
    profile.RunHistory[1] = {}
    Boot = load() -- The staged module may reload while the authority stays alive.
    assert(read(authority) == baseline .. "true\n")
    stock.GameState = {}
    assert(read(authority) == baseline .. "false\n")
    local rejected, reason = Boot.submit(adapter, authority, "campaign", words)
    assert(rejected == nil and reason == "campaign-world-unconfirmed")
  end)
end
