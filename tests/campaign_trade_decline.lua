-- Replay the frozen screen identity, then execute the installed waiter's decline path.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end

local Campaign = dofile("tools/stages/campaign-actions.lua")
local Session = import("protocol/session.lua")
local stock = assert(arg[1])

local function read(path)
  local file = assert(io.open(path, "r"))
  local contents = file:read("*a")
  file:close()
  return contents
end

if arg[2] then
  local frozen = read(arg[2])
  local world = assert(frozen:match("campaignWorld=[^\r\n]+"))
  for _, field in ipairs({ "generation=235", "map=F_Combat05", "encounter=NemesisRandomEvent",
    "encounterState=complete", "screen=TradeScreen", "menuInstance=219", "menuReady=true",
    "focusedObject=1000001", "required=1" }) do
    assert(world:find(field, 1, true), field)
  end
  assert(not frozen:find("campaignOffer=", 1, true))
end

local script = read(stock .. "/TradeLogic.lua")
local ui = read(stock .. "/UILogic.lua")
local decline = script:sub((assert(script:find("function TradeScreenDecline(", 1, true))))
local handle = ui:sub(assert(ui:find("function HandleScreenInput(", 1, true)),
  assert(ui:find("function CloseScreenButton(", 1, true)) - 1)
local voice = assert(read(stock .. "/TradePresentation.lua"):match("(function TradeScreenDeclinePresentation.-\nend)"))
assert(read(stock .. "/TradeData.lua"):find('OnPressedFunctionName = "TradeScreenDecline"', 1, true))

local function fixture()
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  local session = Session.new("serve")
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local name = "PoseidonWeaponBoon"
  local traits = { { Name = name }, { Name = name } }
  local hero = { ObjectId = 40000, TraitDictionary = { [name] = traits } }
  local room = { Name = "F_Combat05", Encounter = { Name = "NemesisRandomEvent", Completed = true },
    SellOptions = { { Name = name } } }
  local npc = { ObjectId = 1000001, Name = "NPC_Nemesis_01",
    DealDeclinedVoiceLines = {}, PostTradeEvents = { { FunctionName = "NemesisPostTradeCheckExits" } } }
  local map = { Nemesis = npc }
  local screen = { Name = "TradeScreen", Source = npc, Args = {},
    ChosenGiveOption = { SellTrait = true }, ChosenGetOption = {} }
  local button = { Id = 2000074, Screen = screen, OnPressedFunctionName = "TradeScreenDecline" }
  screen.Components = {
    CloseButton = button, AcceptButton = { Id = 2000078, Screen = screen, OnPressedFunctionName = "TradeScreenAccept" },
    Decorative = { Id = 2000065, Screen = screen, OnPressedFunctionName = "TradeScreenDecline" },
    Background = { Id = 2000072 },
  }
  local live = { [hero.ObjectId] = true, [npc.ObjectId] = true }
  for _, component in pairs(screen.Components) do live[component.Id] = true end
  local waiter, submitted, post, spoken
  local function noop() end
  local g = setmetatable({
    CurrentRun = { CurrentRoom = room, Hero = hero }, GameState = { Resources = {} },
    SessionState = { MapLoads = 235 }, SessionMapState = map,
    MapState = { RoomRequiredObjects = { [npc.ObjectId] = npc } }, ActiveEnemies = { [npc.ObjectId] = npc },
    ActiveScreens = { TradeScreen = screen }, NotifyResultsTable = {},
    IdExists = function(args) return live[args.Id] == true end, IsUseable = function() return true end,
    GetUseTargetId = function() return -1 end, GetConfigOptionValue = function() return false end,
    GetTopScreen = function() return rom.game.ActiveScreens.TradeScreen end,
    HasWaitUntil = function(event) return waiter == event end, IsInputAllowed = function() return true end,
    NotifyOnInteractOrControlPressed = function(args) assert(args.Notify == "ScreenInputTradeScreen") end,
    waitUntil = function(event) waiter = event; coroutine.yield("awaiting_input"); waiter = nil end,
    waitUnmodified = function() coroutine.yield("closing") end, wait = noop, SetAnimation = noop,
    HideTopMenuScreenTooltips = noop, ModifyTextBox = noop, SetAlpha = noop, ClearUseTarget = noop,
    ShowCombatUI = noop, OnScreenCloseStarted = function(s) assert(s == screen); s.KeepOpen = false end,
    OnScreenCloseFinished = function(s) assert(s == screen); rom.game.ActiveScreens.TradeScreen = nil end,
    CancelNotify = function(args) assert(args.Name == waiter) end,
    PlayVoiceLines = function(lines, _, source) assert(lines == npc.DealDeclinedVoiceLines and source == npc); spoken = true end,
    RunEventsGeneric = function(events, source)
      assert(events == npc.PostTradeEvents and source == npc and spoken)
      coroutine.yield("post_trade")
      post = true
    end,
    thread = function(fn, ...) fn(...) end,
    TradeScreenAccept = function() error("stock acceptance must never run") end,
    Destroy = function(args) for _, id in ipairs(args.Ids) do live[id] = nil end end,
    GetAllIds = function(components)
      local ids = {}
      for _, component in pairs(components) do ids[#ids + 1] = component.Id end
      return ids
    end,
    GetComponentById = function(components, id)
      for _, component in pairs(components) do if component.Id == id then return component end end
    end,
    CallFunctionName = function(handler, ...) return rom.game[handler](...) end,
  }, { __index = _G })
  rom = { game = g }
  assert(load(decline .. "\n" .. handle .. "\n" .. voice, "installed TradeLogic and UILogic", "t", g))()
  local worker = coroutine.create(function() g.HandleScreenInput(screen) end)
  local function advance(expected)
    local ok, result = coroutine.resume(worker)
    assert(ok, result)
    assert(result == expected, tostring(result))
  end
  advance("awaiting_input")
  g.notifyExistingWaiters = function(event)
    assert(event == waiter and not submitted and g.NotifyResultsTable[event] == button.Id)
    submitted = true
  end
  local loadRoom = { room = room, mapState = map, name = room.Name }
  local game = { session = session, hostSeat = 1,
    ActiveRoom = function() return room end, LoadedRoom = function() return loadRoom end,
    NightStatus = function() return { phase = "active", generation = 21, roomId = 235 } end,
    InputAllowed = function() return true end, PrimaryAlive = function() return true end,
    BindHero = function(_, seat) return seat == 1 and hero.ObjectId or nil end,
    ReadActors = function() return { enemies = {} } end }
  game.campaignActions = { session = session, menuScreen = screen, menuSerial = 219, serial = 0,
    offers = {}, byToken = {}, requests = {}, acks = {}, events = {}, eventSerial = 0, observed = {} }
  local function publish()
    local report, rows = {}, {}
    Campaign.write({ write = function(_, ...) report[#report + 1] = table.concat({...}) end }, game)
    for line in table.concat(report):gmatch("[^\n]+") do
      local row = {}
      for key, value in line:gmatch("(%w+)=([^%s]+)") do row[key] = value end
      rows[#rows + 1] = row
    end
    return rows
  end
  local function quote()
    local found
    for _, row in ipairs(publish()) do
      if row.campaignOffer then
        assert(not found and row.id == tostring(button.Id) and row.handler == "TradeScreenDecline")
        found = row
      end
    end
    return found
  end
  local function ack()
    for _, row in ipairs(publish()) do if row.campaignAck == "decline" then return row end end
  end
  local function submit(id, token)
    return Campaign.submit(game, "campaign", { "env", "campaign", id, "235", token })
  end
  return { quote = quote, ack = ack, submit = submit, advance = advance, g = g, screen = screen, npc = npc,
    traits = traits, room = room, posted = function() return post end }
end

local blocked = fixture()
blocked.g.SessionMapState.Nemesis = { ObjectId = blocked.npc.ObjectId }
assert(not blocked.quote())
blocked.g.SessionMapState.Nemesis = blocked.npc
blocked.g.ActiveScreens.Other = { IgnoreOtherScreenInput = true }
assert(not blocked.quote())
blocked.g.ActiveScreens.Other = nil
local original = assert(blocked.quote())
blocked.screen.Components.CloseButton.OnPressedFunctionName = "TradeScreenAccept"
assert(not blocked.quote() and not blocked.submit("stale", original.campaignOffer))

for _, removeTrait in ipairs({ false, true }) do
  local visit = fixture()
  local offer = assert(visit.quote())
  assert(offer.kind == "close" and offer.key == "TradeScreen" and offer.mode == "notify"
    and offer.event == "ScreenInputTradeScreen" and offer.source == "NPC_Nemesis_01"
    and offer.sourceId == "1000001" and offer.menuInstance == "219"
    and offer.traitName == "PoseidonWeaponBoon" and offer.traitCount == "2")
  assert(visit.submit("decline", offer.campaignOffer))
  local ack = assert(visit.ack())
  assert(ack.state == "accepted" and ack.dispatched == "true" and ack.pressed == "false")
  visit.advance("closing")
  assert(visit.ack().state == "accepted")
  visit.advance("closing")
  visit.advance("post_trade")
  assert(visit.g.ActiveScreens.TradeScreen == nil and visit.ack().state == "accepted")
  if removeTrait then table.remove(visit.traits) end
  visit.advance(nil)
  ack = assert(visit.ack())
  assert(visit.posted() and ack.handlerReturned == "true" and ack.screenClosed == "true"
    and ack.tradeAccepted == "false" and ack.traitCountBefore == "2" and ack.buttonId == offer.id
    and ack.sourceId == offer.sourceId and ack.sourceName == offer.source and ack.menuInstance == offer.menuInstance
    and ack.handlerObserved == offer.handler and ack.waiter == offer.event and ack.traitName == offer.traitName)
  if removeTrait then
    assert(ack.state == "failed" and ack.reason == "stock_trade_trait_changed"
      and ack.traitRetained == "false" and ack.traitCountAfter == "1")
  else
    assert(ack.state == "completed" and ack.reason == "stock_trade_declined"
      and ack.traitRetained == "true" and ack.traitCountAfter == "2")
  end
  assert(not visit.submit("duplicate", offer.campaignOffer))
end
print("ok G235 stock TradeScreen waiter, Nemesis decline return, and exact retained traits")
