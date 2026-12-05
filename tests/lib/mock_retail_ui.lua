-- D136 A4: Offline retail UI test stubs (moved out of src/client/boon_menu.lua
-- and src/client/dialogue_view.lua so zero mock UI code exists in production).
--
-- Implements minimal contracts of retail NarrativeLogic.DisplayTextLine and
-- UpgradeChoiceLogic.OpenUpgradeChoiceMenu for offline Lua unit tests.

local MockRetailUi = {}

function MockRetailUi.attachDisplayTextLine(g, hooks)
  hooks = hooks or {}
  g.NotifyOnControlPressed = g.NotifyOnControlPressed or function(args)
    if args and args.Notify and type(hooks.onControlNotify) == "function" then
      hooks.onControlNotify(args)
    end
  end
  g.AutoAdvanceNarration = g.AutoAdvanceNarration or function(_, _, cue)
    if cue and type(g.waitUntil) == "function" then
      g.waitUntil(cue)
    end
    if type(g.notifyExistingWaiters) == "function" then
      g.notifyExistingWaiters("NarrativeLineNextInput")
    end
  end
  g.DisplayTextLine = function(screen, source, line)
    if type(hooks.onDisplayLine) == "function" then hooks.onDisplayLine(screen, source, line) end
    if line.Portrait then
      if not screen.PortraitId then
        screen.PortraitId = g.CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_Menu" })
      end
      screen.CurrentPortrait = line.Portrait
      if type(g.SetAnimation) == "function" then
        g.SetAnimation({ DestinationId = screen.PortraitId, Name = line.Portrait })
      end
    end
    screen.BackgroundId = g.CreateScreenObstacle({
      Name = line.IsNarration and "NarrationBubble" or "DialogueSpeechBubble",
      Group = "Combat_Menu",
    })
    g.CreateTextBox({
      Id = screen.BackgroundId,
      Text = line.Cue and line.Cue:sub(5) or line.Text,
      RawText = (not line.IgnoreRawText) and line.Text or nil,
      Group = "Combat_Menu",
    })
    if line.Cue and type(g.PlaySpeechCue) == "function" then
      g.PlaySpeechCue(line.Cue, nil, nil, "Interrupt", false)
    end
    screen.ChoiceIds = {}
    if type(line.Choices) == "table" and #line.Choices > 0 then
      for k, ch in ipairs(line.Choices) do
        local cid = g.CreateScreenObstacle({ Name = "ContextualActionButton", Group = "Combat_Menu" })
        if type(g.UseableOn) == "function" then g.UseableOn({ Id = cid }) end
        g.CreateTextBox({ Id = cid, Text = ch.ChoiceText, Group = "Combat_Menu" })
        screen.ChoiceIds[k] = cid
      end
      g.NotifyOnInteract({ Ids = screen.ChoiceIds, Notify = "NarrativeLineChoiceInput" })
      g.waitUntil("NarrativeLineChoiceInput")
    else
      if line.AutoAdvance then
        g.thread(g.AutoAdvanceNarration, screen, source, line.Cue)
      end
      g.NotifyOnControlPressed({ Names = { "Confirm" }, Notify = "NarrativeLineNextInput" })
      g.waitUntil("NarrativeLineNextInput")
    end
  end
end

return MockRetailUi
