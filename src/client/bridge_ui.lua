-- Pure-player active screen, QuestLog, and NPC Dialogue read-only inspector
-- and native UI actions for AgentBridge (D094 / D135).

local BridgeIo = import("client/bridge_io.lua")
local isFinite = BridgeIo.isFinite
local arr = BridgeIo.arr
local joinPath = BridgeIo.joinPath
local readFile = BridgeIo.readFile

local BridgeUi = {}

local function listActiveScreens(g)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then return {} end
  local out, seen = {}, {}
  if type(g.ActiveScreenOrder) == "table" then
    for _, name in ipairs(g.ActiveScreenOrder) do
      if type(name) == "string" and name ~= "" and name ~= "HUDScreen" and g.ActiveScreens[name] ~= nil and not seen[name] then
        seen[name] = true
        out[#out + 1] = name
      end
    end
  end
  local extra = {}
  for name, scr in pairs(g.ActiveScreens) do
    if type(name) == "string" and name ~= "" and name ~= "HUDScreen" and scr ~= nil and not seen[name] then
      extra[#extra + 1] = name
    end
  end
  table.sort(extra)
  for _, name in ipairs(extra) do out[#out + 1] = name end
  return out
end

local function safeDisplayName(g, key)
  if type(key) ~= "string" or key == "" then return nil end
  if type(g) == "table" and type(g.GetDisplayName) == "function" then
    local ok, txt = pcall(g.GetDisplayName, { Text = key })
    if ok and type(txt) == "string" and txt ~= "" and txt ~= key then return txt end
  end
  return nil
end

local helpTextDescCache = {}

local function stripTextFormatting(str, g)
  if type(str) ~= "string" then return str end
  local out = str
  if type(g) == "table" then
    out = out:gsub("{%$([%w_%.]+)}", function(pathStr)
      local cur = g
      for part in pathStr:gmatch("[^%.]+") do
        if type(cur) ~= "table" then return "" end
        local idx = tonumber(part)
        cur = cur[idx or part]
      end
      if type(cur) == "number" or type(cur) == "string" then return tostring(cur) end
      return ""
    end)
  end
  out = out:gsub("{#[^}]*}", "")
  out = out:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return out
end

local function loadHelpTextDescriptions(contentDir)
  if type(contentDir) ~= "string" or contentDir == "" then return nil end
  if helpTextDescCache[contentDir] ~= nil then
    return helpTextDescCache[contentDir] or nil
  end
  local map = {}
  local loadedAny = false
  for _, lang in ipairs({ "zh-CN", "en" }) do
    local p = joinPath(joinPath(joinPath(contentDir, "Game"), "Text"), joinPath(lang, "HelpText." .. lang .. ".sjson"))
    local raw = readFile(p)
    if type(raw) == "string" and #raw > 0 then
      for id, tail in raw:gmatch('Id%s*=%s*"([%w_]+)"([^}]+)}') do
        local desc = tail:match('Description%s*=%s*"([^"]+)"')
        if id and desc and not map[id] then
          map[id] = desc
          loadedAny = true
        end
      end
      if loadedAny then break end
    end
  end
  helpTextDescCache[contentDir] = loadedAny and map or false
  return loadedAny and map or nil
end

local function safeDescription(g, key, contentDir)
  if type(key) ~= "string" or key == "" then return nil end
  local disp = safeDisplayName(g, key)
  if type(g) == "table" and type(g.GetDisplayName) == "function" then
    local ok, txt = pcall(g.GetDisplayName, { Text = key, UseDescription = true })
    if ok and type(txt) == "string" and txt ~= "" and txt ~= key and txt ~= disp then
      return stripTextFormatting(txt, g)
    end
  end
  local map = loadHelpTextDescriptions(contentDir)
  if map and type(map[key]) == "string" then
    return stripTextFormatting(map[key], g)
  end
  return nil
end

local function buttonLabelOf(g, key, comp)
  local data = type(comp.Data) == "table" and comp.Data or nil
  local raw = comp.CardName
    or comp.WeaponName
    or comp.TraitName
    or comp.ItemName
    or comp.UpgradeName
    or (data and (data.DisplayName or data.Name or data.ItemName))
    or comp.DisplayName
    or comp.Text
    or comp.Name
    or key
  if type(raw) == "string" and raw ~= "" then
    local disp = safeDisplayName(g, raw)
    if disp then return disp end
    return raw
  end
  return tostring(key or comp.Id or "")
end

local function tableLength(t)
  if type(t) ~= "table" then return 0 end
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

local function evaluateQuestRequirements(g, questData, includeItems)
  if type(g) ~= "table" or type(questData) ~= "table" then
    return { completedCount = 0, totalCount = 0, items = arr({}) }
  end
  local reqs = questData.DisplayedCompleteGameStateRequirements or questData.CompleteGameStateRequirements
  if type(reqs) ~= "table" then
    return { completedCount = 0, totalCount = 0, items = arr({}) }
  end
  local doneCount, totalCount = 0, 0
  local items = {}
  for _, req in ipairs(reqs) do
    if type(req) == "table" then
      local val = g
      local path = req.Path or req.PathTrue or req.PathFalse
      if type(path) == "table" then
        for _, sub in ipairs(path) do
          if type(val) ~= "table" then val = nil; break end
          val = val[sub]
        end
      end
      if req.UseLength then
        val = tableLength(val)
      elseif type(req.CountOf) == "table" then
        local c = 0
        if type(val) == "table" then
          for _, k in ipairs(req.CountOf) do
            if val[k] then c = c + 1 end
          end
        end
        val = c
      end
      if req.Value ~= nil and type(req.Value) == "number" then
        local cur = type(val) == "number" and val or 0
        local goal = req.Value
        local complete = cur >= goal
        totalCount = totalCount + 1
        if complete then doneCount = doneCount + 1 end
        if includeItems and #items < 32 then
          local pKey = (type(path) == "table" and tostring(path[#path])) or "Progress"
          items[#items + 1] = {
            key = pKey,
            label = safeDisplayName(g, pKey) or pKey,
            complete = complete,
            current = cur,
            goal = goal,
          }
        end
      elseif type(req.PathTrue) == "table" and #req.PathTrue > 0 then
        local numKeys = #req.PathTrue
        local finalKey = req.PathTrue[numKeys]
        if questData.DisplaySemiFinalRequirementKey and numKeys >= 2 then
          finalKey = req.PathTrue[numKeys - 1]
        end
        local complete = (val ~= nil and val ~= false)
        totalCount = totalCount + 1
        if complete then doneCount = doneCount + 1 end
        if includeItems and #items < 32 then
          items[#items + 1] = {
            key = tostring(finalKey),
            label = safeDisplayName(g, tostring(finalKey)) or tostring(finalKey),
            complete = complete,
          }
        end
      elseif type(req.HasAll) == "table" then
        for _, k in ipairs(req.HasAll) do
          local complete = type(val) == "table" and (
            val[k] ~= nil and val[k] ~= false
            or (type(req.AllowSubstitutions) == "table" and req.AllowSubstitutions[k] ~= nil and val[req.AllowSubstitutions[k]] ~= nil and val[req.AllowSubstitutions[k]] ~= false)
          ) or false
          totalCount = totalCount + 1
          if complete then doneCount = doneCount + 1 end
          if includeItems and #items < 32 then
            items[#items + 1] = {
              key = tostring(k),
              label = safeDisplayName(g, tostring(k)) or tostring(k),
              complete = complete,
            }
          end
        end
      elseif type(req.HasAny) == "table" then
        for _, k in ipairs(req.HasAny) do
          local complete = (type(val) == "table" and val[k] ~= nil and val[k] ~= false) or false
          totalCount = totalCount + 1
          if complete then doneCount = doneCount + 1 end
          if includeItems and #items < 32 then
            items[#items + 1] = {
              key = tostring(k),
              label = safeDisplayName(g, tostring(k)) or tostring(k),
              complete = complete,
            }
          end
        end
      end
    end
  end
  return {
    completedCount = doneCount,
    totalCount = totalCount,
    items = arr(items),
  }
end

local function questStandingOf(g, questData, comp)
  local gs = type(g) == "table" and type(g.GameState) == "table" and g.GameState or nil
  local statusTbl = gs and type(gs.QuestStatus) == "table" and gs.QuestStatus or nil
  local qName = type(questData) == "table" and questData.Name or nil
  if statusTbl and qName and statusTbl[qName] == "CashedOut" then
    return "cashedout"
  end
  if type(comp) == "table" and comp.OnPressedFunctionName == "CashOutQuest" then
    return "ready"
  end
  if type(g) == "table" and type(g.IsGameStateEligible) == "function" and type(questData) == "table"
    and questData.CompleteGameStateRequirements ~= nil then
    local okE, elig = pcall(g.IsGameStateEligible, questData, questData.CompleteGameStateRequirements)
    if okE and elig == true then return "ready" end
  end
  return "incomplete"
end

local function inspectQuestLogScreen(g, screen, contentDir)
  if type(screen) ~= "table" then return nil end
  local comps = type(screen.Components) == "table" and screen.Components or {}
  local numItems = tonumber(screen.NumItems) or 0
  local scrollOffset = tonumber(screen.ScrollOffset) or 0
  local itemsPerPage = tonumber(screen.ItemsPerPage) or 10
  local gs = type(g) == "table" and type(g.GameState) == "table" and g.GameState or nil
  local viewedTbl = gs and type(gs.QuestsViewed) == "table" and gs.QuestsViewed or {}
  local buttonPrefix = type(screen.ButtonName) == "string" and screen.ButtonName or "QuestButton"
  local quests = {}
  local selectedQuest = nil

  local maxScan = numItems > 0 and numItems or 64
  for idx = 1, maxScan do
    local bKey = buttonPrefix .. tostring(idx)
    local comp = comps[bKey]
    if type(comp) ~= "table" then
      if numItems > 0 then break end
    else
      local qData = type(comp.Data) == "table" and comp.Data or nil
      local qName = qData and type(qData.Name) == "string" and qData.Name or tostring(bKey)
      local qTitle = safeDisplayName(g, qName) or qName
      local status = questStandingOf(g, qData, comp)
      local isSelected = (screen.SelectedButton == comp)
        or (screen.SelectedButton == nil and type(screen.ClipboardText) == "string" and screen.ClipboardText == qName)
      local visIdx = idx - scrollOffset
      local visibleOnPage = (visIdx >= 1 and visIdx <= itemsPerPage)
      local rewardRes = qData and type(qData.RewardResourceName) == "string" and qData.RewardResourceName or nil
      local rewardAmt = qData and isFinite(qData.RewardResourceAmount) and qData.RewardResourceAmount or nil
      local rewardDisp = rewardRes and (safeDisplayName(g, rewardRes) or rewardRes) or nil
      local reqEval = evaluateQuestRequirements(g, qData, isSelected)
      local row = {
        index = idx,
        id = comp.Id,
        key = bKey,
        name = qName,
        title = qTitle,
        status = status,
        viewed = viewedTbl[qName] == true,
        selected = isSelected,
        visibleOnPage = visibleOnPage,
        canCashOut = (comp.OnPressedFunctionName == "CashOutQuest"),
        rewardResource = rewardRes,
        rewardDisplayName = rewardDisp,
        rewardAmount = rewardAmt,
        completedCount = reqEval.completedCount,
        totalCount = reqEval.totalCount,
      }
      quests[#quests + 1] = row
      if isSelected then
        selectedQuest = {
          index = idx,
          id = comp.Id,
          key = bKey,
          name = qName,
          title = qTitle,
          description = safeDescription(g, qName, contentDir),
          status = status,
          viewed = viewedTbl[qName] == true,
          canCashOut = (comp.OnPressedFunctionName == "CashOutQuest"),
          rewardResource = rewardRes,
          rewardDisplayName = rewardDisp,
          rewardAmount = rewardAmt,
          completedCount = reqEval.completedCount,
          totalCount = reqEval.totalCount,
          requirements = reqEval.items,
        }
      end
    end
  end

  return {
    totalQuests = #quests,
    numToCashOut = tonumber(screen.NumToCashOut) or 0,
    scrollOffset = scrollOffset,
    itemsPerPage = itemsPerPage,
    progressPageOffset = tonumber(screen.ProgressPageOffset) or 0,
    selectedQuest = selectedQuest,
    quests = arr(quests),
  }
end

local function hasEventWaiters(g, eventName)
  if type(g) ~= "table" or type(g._eventListeners) ~= "table" then return nil end
  local list = g._eventListeners[eventName]
  return type(list) == "table" and next(list) ~= nil
end

local function findTextLinesTable(g, sourceName, linesName)
  if type(g) ~= "table" or type(linesName) ~= "string" or linesName == "" then return nil end
  local function searchData(data)
    if type(data) ~= "table" then return nil end
    for k, sets in pairs(data) do
      if type(k) == "string" and k:match("TextLineSets$") and type(sets) == "table" and type(sets[linesName]) == "table" then
        return sets[linesName]
      end
    end
    return nil
  end
  if type(sourceName) == "string" and sourceName ~= "" then
    local src = (type(g.EnemyData) == "table" and g.EnemyData[sourceName])
      or (type(g.LootData) == "table" and g.LootData[sourceName])
      or (type(g.NPCVariantData) == "table" and g.NPCVariantData[sourceName])
    local found = searchData(src)
    if found then return found end
  end
  for _, dict in ipairs({ g.ActiveEnemies, g.EnemyData, g.NPCVariantData, g.LootData }) do
    if type(dict) == "table" then
      for _, data in pairs(dict) do
        local found = searchData(data)
        if found then return found end
      end
    end
  end
  return nil
end

local function findChoiceDefsInLines(linesTbl, textKey, wantCount)
  if type(linesTbl) ~= "table" then return nil end
  local fallbackChoices = nil
  local function walk(node, depth)
    if type(node) ~= "table" or depth > 8 then return nil end
    if type(node.Choices) == "table" and #node.Choices > 0 then
      local cueId = type(node.Cue) == "string" and (node.Cue ~= "/EmptyCue" and node.Cue:sub(5) or node.Cue) or nil
      if textKey and (cueId == textKey or node.Text == textKey) then
        return node.Choices
      end
      if not fallbackChoices and (not wantCount or #node.Choices == wantCount) then
        fallbackChoices = node.Choices
      end
    end
    for i = 1, #node do
      local hit = walk(node[i], depth + 1)
      if hit then return hit end
    end
    return nil
  end
  return walk(linesTbl, 0) or fallbackChoices
end

local function inspectDialogueUi(g, room, view, runtimeCtx)
  local sharedDlg = room and type(room.dlg) == "table" and room.dlg or nil
  local dialogScreen = type(g) == "table" and type(g.ActiveScreens) == "table" and g.ActiveScreens.Dialog or nil
  local talkLocalActive = type(view) == "table" and type(view.talkLocal) == "table"
    and (view.talkLocal.active == true or view.talkLocal.current ~= nil)
  local localPlaying = (type(dialogScreen) == "table") or (type(g) == "table" and g.PlayingTextLines == true) or talkLocalActive

  if sharedDlg then
    local spk = type(sharedDlg.spk) == "string" and sharedDlg.spk
      or (type(sharedDlg.src) == "string" and sharedDlg.src) or nil
    local textKey = type(sharedDlg.key) == "string" and sharedDlg.key or nil
    local textVal = (type(sharedDlg.raw) == "string" and sharedDlg.raw ~= "" and sharedDlg.raw)
      or (textKey and safeDisplayName(g, textKey)) or textKey
    local choices = {}
    if type(sharedDlg.choices) == "table" then
      for idx, ch in ipairs(sharedDlg.choices) do
        local cKey = type(ch) == "table" and (ch.key or ch.ChoiceText or ch.text) or (type(ch) == "string" and ch or nil)
        choices[#choices + 1] = {
          index = idx,
          key = cKey,
          label = (cKey and safeDisplayName(g, cKey)) or cKey or ("Option " .. tostring(idx)),
        }
      end
    end
    return {
      active = true,
      shared = true,
      mode = "shared",
      speaker = spk,
      speakerDisplayName = safeDisplayName(g, spk) or spk,
      source = sharedDlg.src,
      sourceDisplayName = safeDisplayName(g, sharedDlg.src) or sharedDlg.src,
      textLinesName = sharedDlg.set or sharedDlg.name,
      textKey = textKey,
      text = textVal,
      waitingFor = (#choices > 0) and "choice" or "next",
      choices = arr(choices),
      vote = sharedDlg.vote,
      data = sharedDlg,
    }
  end

  if not localPlaying then return nil end

  local lineHistory = type(runtimeCtx) == "table" and type(runtimeCtx.lineHistory) == "table" and runtimeCtx.lineHistory or nil
  local lastEntry = lineHistory and #lineHistory > 0 and lineHistory[#lineHistory] or nil
  local spk = type(lastEntry) == "table" and type(lastEntry.SpeakerName) == "string" and lastEntry.SpeakerName or nil
  local srcName = type(lastEntry) == "table" and type(lastEntry.SourceName) == "string" and lastEntry.SourceName or nil
  local textKey = type(lastEntry) == "table" and type(lastEntry.Text) == "string" and lastEntry.Text or nil
  local rawText = type(lastEntry) == "table" and type(lastEntry.RawText) == "string" and lastEntry.RawText or nil
  local textVal = (rawText and rawText ~= "" and rawText)
    or (textKey and safeDisplayName(g, textKey))
    or textKey
  local linesName = (type(dialogScreen) == "table" and type(dialogScreen.ClipboardText) == "string" and dialogScreen.ClipboardText)
    or (type(view) == "table" and type(view.talkLocal) == "table" and type(view.talkLocal.current) == "table"
        and type(view.talkLocal.current.lines) == "table" and view.talkLocal.current.lines.Name)
    or nil

  local choiceIds = (type(dialogScreen) == "table" and type(dialogScreen.ChoiceIds) == "table") and dialogScreen.ChoiceIds or {}
  local choiceWaiting = hasEventWaiters(g, "NarrativeLineChoiceInput")
  local nextWaiting = hasEventWaiters(g, "NarrativeLineNextInput")
  local waitingFor = "playing"
  if choiceWaiting == true or (choiceWaiting == nil and #choiceIds > 0) then
    waitingFor = "choice"
  elseif nextWaiting == true then
    waitingFor = "next"
  end

  local choices = {}
  if #choiceIds > 0 then
    local linesTbl = (type(view) == "table" and type(view.talkLocal) == "table" and type(view.talkLocal.current) == "table" and view.talkLocal.current.lines)
      or findTextLinesTable(g, srcName, linesName)
    local choiceDefs = findChoiceDefsInLines(linesTbl, textKey, #choiceIds)
    for idx, cid in ipairs(choiceIds) do
      local def = type(choiceDefs) == "table" and choiceDefs[idx] or nil
      local cKey = type(def) == "table" and type(def.ChoiceText) == "string" and def.ChoiceText or nil
      choices[#choices + 1] = {
        index = idx,
        id = cid,
        key = cKey,
        label = (cKey and safeDisplayName(g, cKey)) or cKey or ("Choice " .. tostring(idx)),
      }
    end
  end

  return {
    active = true,
    shared = false,
    mode = talkLocalActive and "private" or "local",
    speaker = spk,
    speakerDisplayName = safeDisplayName(g, spk) or spk,
    source = srcName,
    sourceDisplayName = safeDisplayName(g, srcName) or srcName,
    textLinesName = linesName,
    textKey = textKey,
    text = textVal,
    waitingFor = waitingFor,
    choices = arr(choices),
  }
end

local function inspectActiveScreen(g, room, view, runtimeCtx)
  local screens = listActiveScreens(g)
  if #screens == 0 then return nil end
  local topName = screens[#screens]
  local screen = g.ActiveScreens[topName]
  if type(screen) ~= "table" then return nil end
  local screenName = tostring(screen.Name or topName)
  local comps = type(screen.Components) == "table" and screen.Components or {}
  local hasExists = type(g.IdExists) == "function"
  local hasUseable = type(g.IsUseable) == "function"
  local keys = {}
  for k in pairs(comps) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b)
    local ca, cb = comps[a], comps[b]
    local ia = type(ca) == "table" and type(ca.Index) == "number" and ca.Index or nil
    local ib = type(cb) == "table" and type(cb.Index) == "number" and cb.Index or nil
    if ia and ib and ia ~= ib then return ia < ib end
    if ia and not ib then return true end
    if ib and not ia then return false end
    return tostring(a) < tostring(b)
  end)
  local selectedComp = screen.SelectedButton or screen.SelectedItem
  local selectedId, selectedKey, selectedName = nil, nil, nil
  local buttons, items = {}, {}
  for _, k in ipairs(keys) do
    local comp = comps[k]
    if type(comp) == "table" and type(comp.Id) == "number" and comp.Id > 0 then
      local pressFn = type(comp.OnPressedFunctionName) == "string" and comp.OnPressedFunctionName ~= "" and comp.OnPressedFunctionName or nil
      local hoverFn = type(comp.OnMouseOverFunctionName) == "string" and comp.OnMouseOverFunctionName ~= "" and comp.OnMouseOverFunctionName or nil
      if pressFn or hoverFn then
        local existsOk = true
        if hasExists then
          local okEx, ex = pcall(g.IdExists, { Id = comp.Id })
          existsOk = (okEx and ex == true)
        end
        if existsOk then
          local usable = true
          if hasUseable then
            local okUs, us = pcall(g.IsUseable, { Id = comp.Id })
            if okUs and type(us) == "boolean" then usable = us end
          end
          local hotkey = type(comp.ControlHotkey) == "string" and comp.ControlHotkey ~= "" and comp.ControlHotkey or nil
          if not hotkey and type(comp.ControlHotkeys) == "table" and type(comp.ControlHotkeys[1]) == "string" then
            hotkey = comp.ControlHotkeys[1]
          end
          local data = type(comp.Data) == "table" and comp.Data or nil
          local itemName = data and type(data.Name) == "string" and data.Name or nil
          local isSel = (selectedComp ~= nil and selectedComp == comp)
            or (selectedComp == nil and itemName ~= nil and screen.ClipboardText == itemName)
          if isSel then
            selectedId = comp.Id
            selectedKey = tostring(k)
            selectedName = itemName or buttonLabelOf(g, k, comp)
          end
          local label = buttonLabelOf(g, k, comp)
          if pressFn and #buttons < 40 then
            buttons[#buttons + 1] = {
              id = comp.Id,
              key = tostring(k),
              name = itemName,
              label = label,
              usable = usable,
              selected = isSel or nil,
              hotkey = hotkey,
              equipped = (comp.Equipped == true) or (data and data.Equipped == true) or nil,
              unlocked = (comp.Unlocked ~= nil and (comp.Unlocked == true)) or (data and data.Unlocked ~= nil and (data.Unlocked == true)) or nil,
              cost = (isFinite(comp.Cost) and comp.Cost) or (data and isFinite(data.Cost) and data.Cost) or nil,
              fn = pressFn,
            }
          end
          if #items < 64 then
            items[#items + 1] = {
              id = comp.Id,
              index = type(comp.Index) == "number" and comp.Index or nil,
              key = tostring(k),
              name = itemName,
              label = label,
              usable = usable,
              selected = isSel or nil,
              hotkey = hotkey,
              pressFn = pressFn,
              hoverFn = hoverFn,
              cost = (isFinite(comp.Cost) and comp.Cost) or (data and isFinite(data.Cost) and data.Cost) or nil,
            }
          end
        end
      end
    end
  end
  local contentDir = type(runtimeCtx) == "table" and runtimeCtx.contentDir or nil
  local out = {
    name = screenName,
    selectedId = selectedId,
    selectedKey = selectedKey,
    selectedName = selectedName,
    numItems = tonumber(screen.NumItems) or nil,
    scrollOffset = tonumber(screen.ScrollOffset) or nil,
    itemsPerPage = tonumber(screen.ItemsPerPage) or nil,
    buttons = arr(buttons),
    items = arr(items),
  }
  if screenName == "QuestLog" or topName == "QuestLog" then
    out.questLog = inspectQuestLogScreen(g, screen, contentDir)
  elseif screenName == "Dialog" or topName == "Dialog" then
    out.dialogue = inspectDialogueUi(g, room, view, runtimeCtx)
  end
  return out
end

local function matchScreenComponent(g, screen, targetArg, requirePress)
  if type(screen) ~= "table" or type(screen.Components) ~= "table" then return nil, nil end
  local comps = screen.Components
  local rawStr = tostring(targetArg or "")
  local numVal = tonumber(rawStr)
  local explicitIdx = tonumber(rawStr:match("^#(%d+)$") or rawStr:match("^index=(%d+)$") or "")
  if rawStr == "selected" then
    local sel = screen.SelectedButton or screen.SelectedItem
    if type(sel) == "table" and (not requirePress or type(sel.OnPressedFunctionName) == "string") then
      return sel, "selected"
    end
  end

  local keys = {}
  for k in pairs(comps) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)

  local function eligible(comp)
    if type(comp) ~= "table" or type(comp.Id) ~= "number" or comp.Id <= 0 then return false end
    if requirePress then
      return type(comp.OnPressedFunctionName) == "string" and comp.OnPressedFunctionName ~= ""
    end
    return (type(comp.OnMouseOverFunctionName) == "string" and comp.OnMouseOverFunctionName ~= "")
      or (type(comp.OnPressedFunctionName) == "string" and comp.OnPressedFunctionName ~= "")
  end

  -- 1. Exact numeric component Id
  if numVal then
    for _, k in ipairs(keys) do
      local comp = comps[k]
      if eligible(comp) and comp.Id == numVal then return comp, tostring(k) end
    end
  end

  -- 2. Explicit #index / index=N, or 1-based item Index when numVal is not an Id
  local wantIdx = explicitIdx or numVal
  if wantIdx then
    for _, k in ipairs(keys) do
      local comp = comps[k]
      if eligible(comp) and comp.Index == wantIdx then return comp, tostring(k) end
    end
  end

  -- 3. Exact component key, hotkey, Data.Name, or localized label
  local low = rawStr:lower()
  for _, k in ipairs(keys) do
    local comp = comps[k]
    if eligible(comp) then
      local data = type(comp.Data) == "table" and comp.Data or nil
      local dName = data and type(data.Name) == "string" and data.Name or nil
      local lbl = buttonLabelOf(g, k, comp)
      if tostring(k) == rawStr or tostring(k):lower() == low
        or (dName and (dName == rawStr or dName:lower() == low))
        or (lbl == rawStr or lbl:lower() == low)
        or (comp.ControlHotkey == rawStr) then
        return comp, tostring(k)
      end
      if type(comp.ControlHotkeys) == "table" then
        for _, hk in ipairs(comp.ControlHotkeys) do
          if hk == rawStr then return comp, tostring(k) end
        end
      end
    end
  end

  -- 4. Substring match on Data.Name or label
  if #low >= 2 then
    for _, k in ipairs(keys) do
      local comp = comps[k]
      if eligible(comp) then
        local data = type(comp.Data) == "table" and comp.Data or nil
        local dName = data and type(data.Name) == "string" and data.Name or nil
        local lbl = buttonLabelOf(g, k, comp)
        if (dName and dName:lower():find(low, 1, true))
          or (lbl and lbl:lower():find(low, 1, true)) then
          return comp, tostring(k)
        end
      end
    end
  end
  return nil, nil
end

local function selectActiveScreenItem(g, targetArg, wantedName)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then
    return nil, "no_active_screens"
  end
  local screens = listActiveScreens(g)
  if #screens == 0 then return nil, "no_open_screen" end
  local targetName = (type(wantedName) == "string" and wantedName ~= "" and g.ActiveScreens[wantedName] ~= nil)
    and wantedName or screens[#screens]
  local screen = g.ActiveScreens[targetName]
  if type(screen) ~= "table" then return nil, "screen_missing" end

  local comp, compKey = matchScreenComponent(g, screen, targetArg, false)
  if not comp then
    return nil, "screen_item_not_found"
  end

  local function doSelect()
    -- Auto-scroll paged QuestLog lists if the target item index is outside the current page window.
    if type(comp.Index) == "number" and type(screen.ItemsPerPage) == "number" and screen.ItemsPerPage > 0
      and type(g.QuestLogUpdateVisibility) == "function" then
      local curOffset = tonumber(screen.ScrollOffset) or 0
      if comp.Index <= curOffset then
        screen.ScrollOffset = math.max(0, comp.Index - 1)
        g.QuestLogUpdateVisibility(screen, {})
      elseif comp.Index > curOffset + screen.ItemsPerPage then
        screen.ScrollOffset = math.max(0, comp.Index - screen.ItemsPerPage)
        g.QuestLogUpdateVisibility(screen, {})
      end
    end
    if type(g.TeleportCursor) == "function" and isFinite(comp.X) and isFinite(comp.Y) then
      pcall(g.TeleportCursor, { OffsetX = comp.X, OffsetY = comp.Y, ForceUseCheck = true })
    end
    if type(comp.OnMouseOverFunctionName) == "string" and comp.OnMouseOverFunctionName ~= "" then
      if type(g.CallFunctionName) == "function" then
        g.CallFunctionName(comp.OnMouseOverFunctionName, comp)
      elseif type(g[comp.OnMouseOverFunctionName]) == "function" then
        g[comp.OnMouseOverFunctionName](comp)
      end
    else
      screen.SelectedButton = comp
    end
  end

  if type(g.thread) == "function" then
    local okT, errT = pcall(g.thread, doSelect)
    if not okT then return nil, tostring(errT) end
  else
    local okS, errS = pcall(doSelect)
    if not okS then return nil, tostring(errS) end
  end
  local itemName = type(comp.Data) == "table" and comp.Data.Name or compKey
  return true, tostring(targetName) .. ":select:" .. tostring(itemName or comp.Id)
end

local function clickActiveScreen(g, targetArg, wantedName)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then
    return nil, "no_active_screens"
  end
  local screens = listActiveScreens(g)
  if #screens == 0 then return nil, "no_open_screen" end
  local targetName = (type(wantedName) == "string" and wantedName ~= "" and g.ActiveScreens[wantedName] ~= nil)
    and wantedName or screens[#screens]
  local screen = g.ActiveScreens[targetName]
  if type(screen) ~= "table" then return nil, "screen_missing" end
  local numId = tonumber(targetArg)
  local payload = numId or tostring(targetArg or "Cancel")

  -- Retail NPC Dialog screen (NarrativeLogic.lua:984-1000) does NOT wait on
  -- "ScreenInputDialog": normal lines waitUntil("NarrativeLineNextInput") and
  -- branch choices waitUntil("NarrativeLineChoiceInput") with a ChoiceIds entry.
  if (targetName == "Dialog" or screen.Name == "Dialog") and type(g.notifyExistingWaiters) == "function" then
    local choiceWaiting = hasEventWaiters(g, "NarrativeLineChoiceInput")
    local hasChoices = type(screen.ChoiceIds) == "table" and #screen.ChoiceIds > 0
    if choiceWaiting == true or (choiceWaiting == nil and hasChoices) then
      local chosen = nil
      if numId and hasChoices then
        for _, cid in ipairs(screen.ChoiceIds) do
          if cid == numId then chosen = cid; break end
        end
        if not chosen and numId >= 1 and numId <= #screen.ChoiceIds then
          chosen = screen.ChoiceIds[numId]
        end
      end
      chosen = chosen or (hasChoices and screen.ChoiceIds[1]) or numId
      if chosen ~= nil and type(g.NotifyResultsTable) == "table" then
        g.NotifyResultsTable["NarrativeLineChoiceInput"] = chosen
      end
      local okC, errC = pcall(g.notifyExistingWaiters, "NarrativeLineChoiceInput")
      if okC then return true, "Dialog:choice:" .. tostring(chosen) end
      return nil, tostring(errC)
    end
    local nextWaiting = hasEventWaiters(g, "NarrativeLineNextInput")
    if nextWaiting == true or (nextWaiting == nil and g.PlayingTextLines == true) then
      local okL, errL = pcall(g.notifyExistingWaiters, "NarrativeLineNextInput")
      if okL then return true, "Dialog:next" end
      return nil, tostring(errL)
    end
    if nextWaiting == false then
      return nil, "dialog_not_waiting_input"
    end
  end

  local matchedComp = matchScreenComponent(g, screen, targetArg, true)
  if matchedComp and type(matchedComp.Id) == "number" then
    local isHotkey = (not numId) and (matchedComp.ControlHotkey == payload)
    if not isHotkey and not numId and type(matchedComp.ControlHotkeys) == "table" then
      for _, hk in ipairs(matchedComp.ControlHotkeys) do
        if hk == payload then isHotkey = true; break end
      end
    end
    if not isHotkey then
      payload = matchedComp.Id
    end
  end

  local notifyName = "ScreenInput" .. tostring(screen.Name or targetName)
  local screenWaiting = hasEventWaiters(g, notifyName)
  if type(g.NotifyResultsTable) == "table" and type(g.notifyExistingWaiters) == "function"
    and screenWaiting ~= false then
    g.NotifyResultsTable[notifyName] = payload
    local okN, errN = pcall(g.notifyExistingWaiters, notifyName)
    if okN then return true, tostring(targetName) .. ":" .. tostring(payload) end
    return nil, tostring(errN)
  end
  if matchedComp and type(matchedComp.OnPressedFunctionName) == "string" and type(g.CallFunctionName) == "function" then
    local okC, errC = pcall(g.CallFunctionName, matchedComp.OnPressedFunctionName, screen, matchedComp)
    if okC then return true, tostring(targetName) .. ":" .. tostring(payload) end
    return nil, tostring(errC)
  end
  return nil, "screen_button_not_found"
end

local SCROLL_TARGET_KEYS = {
  up = { "ScrollUp", "MenuUp" },
  down = { "ScrollDown", "MenuDown" },
  left = { "ScrollLeft", "MenuLeft" },
  right = { "ScrollRight", "MenuRight" },
}

local function scrollActiveScreen(g, dirArg, wantedName)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then
    return nil, "no_active_screens"
  end
  local screens = listActiveScreens(g)
  if #screens == 0 then return nil, "no_open_screen" end
  local targetName = (type(wantedName) == "string" and wantedName ~= "" and g.ActiveScreens[wantedName] ~= nil)
    and wantedName or screens[#screens]
  local screen = g.ActiveScreens[targetName]
  if type(screen) ~= "table" then return nil, "screen_missing" end
  local dir = tostring(dirArg or ""):lower()
  local candidates = SCROLL_TARGET_KEYS[dir]
  if not candidates then return nil, "invalid_scroll_dir" end
  for _, cand in ipairs(candidates) do
    local comp = matchScreenComponent(g, screen, cand, true)
    if comp then
      local usable = (type(g.IsUseable) ~= "function") or (g.IsUseable({ Id = comp.Id }) ~= false)
      if usable then
        return clickActiveScreen(g, comp.Id, targetName)
      end
    end
  end
  if (dir == "up" or dir == "down") and type(screen.ItemsPerPage) == "number" and type(screen.NumItems) == "number"
    and type(g.QuestLogUpdateVisibility) == "function" then
    local cur = tonumber(screen.ScrollOffset) or 0
    local step = screen.ItemsPerPage
    local nextOff = dir == "down"
      and math.min(math.max(0, screen.NumItems - step), cur + step)
      or math.max(0, cur - step)
    if nextOff == cur then return nil, "scroll_at_boundary" end
    screen.ScrollOffset = nextOff
    if type(g.thread) == "function" then
      pcall(g.thread, g.QuestLogUpdateVisibility, screen, dir == "down" and { ScrolledDown = true } or { ScrolledUp = true })
    else
      pcall(g.QuestLogUpdateVisibility, screen, dir == "down" and { ScrolledDown = true } or { ScrolledUp = true })
    end
    return true, tostring(targetName) .. ":scroll:" .. dir .. ":" .. tostring(nextOff)
  end
  return nil, "scroll_button_unavailable"
end

local function closeActiveScreen(g, wantedName)
  return clickActiveScreen(g, "Cancel", wantedName)
end

BridgeUi.listActiveScreens = listActiveScreens
BridgeUi.safeDisplayName = safeDisplayName
BridgeUi.inspectQuestLogScreen = inspectQuestLogScreen
BridgeUi.inspectDialogueUi = inspectDialogueUi
BridgeUi.inspectActiveScreen = inspectActiveScreen
BridgeUi.selectActiveScreenItem = selectActiveScreenItem
BridgeUi.clickActiveScreen = clickActiveScreen
BridgeUi.scrollActiveScreen = scrollActiveScreen
BridgeUi.closeActiveScreen = closeActiveScreen

return BridgeUi
