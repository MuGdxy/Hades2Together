-- Player-side view of the last complete authority snapshot.
local Menu = {}

function Menu.draw(player, ui)
  if ui.Begin("Hades2Together | My rewards") then
    ui.TextUnformatted(player.seat and ("Seat " .. player.seat) or player.connection)
    local room = player.snapshot and player.snapshot.room
    if room and room.hubGeneration and not room.leaving then
      for _, quest in ipairs(room.quests or {}) do
        if quest.status == "Complete" or quest.status == "CashedOut" or quest.screenEligibility then
          ui.TextUnformatted(quest.quest .. " | " .. quest.status .. (quest.settlement and (" | " .. quest.settlement) or ""))
          for _, receipt in ipairs(quest.receipts or {}) do
            ui.TextUnformatted(receipt.status .. " | " .. quest.resource .. " x" .. quest.amount)
          end
          if (quest.status == "Complete" or quest.screenEligibility) and ui.Button("Claim " .. quest.quest) then
            local sent, reason = player:claimHubQuest(quest.quest)
            player.questFeedback = sent and "Claim sent" or reason
          end
        end
      end
      if player.questFeedback then ui.TextUnformatted(player.questFeedback) end
      for _, line in ipairs(room.hubRows) do ui.TextUnformatted(line) end
      local result = player.walletResult
      if result then ui.TextUnformatted(result.line) end
      if ui.Button("Quote Dora's first gift") then
        local _, reason = player:wallet("quote")
        player.reason = reason
      elseif result and result.quote and ui.Button("Give Dora the quoted gift") then
        local _, reason = player:wallet("spend", result.quote)
        player.reason = reason
      end
    end
    local hasClaim = false
    for _, reward in ipairs(room and room.rewards or {}) do
      for _, claim in ipairs(reward.claims or {}) do
        if claim.playerId == player.seat then
          hasClaim = true
          ui.TextUnformatted(reward.kind .. " #" .. reward.id .. " | " .. claim.state)
          if claim.choice then ui.TextUnformatted(claim.choice) end
          if claim.opportunity and not room.leaving then
            for _, option in ipairs(claim.grantOptions or { claim.grantOption }) do
              if ui.Button(option .. "##" .. claim.opportunity) then
                local sent, reason = player:chooseBoon(claim.opportunity, option)
                player.boonFeedback = { opportunity = claim.opportunity,
                  text = sent and ("Sent: " .. option) or tostring(reason) }
              end
            end
            local feedback = player.boonFeedback
            if feedback and feedback.opportunity == claim.opportunity then ui.TextUnformatted(feedback.text) end
          end
        end
      end
    end
    if not hasClaim and not (room and room.hubGeneration) then
      ui.TextUnformatted("No reward for this seat in the current snapshot.")
    end
    if player.reason then ui.TextUnformatted("Last message: " .. player.reason) end
  end
  ui.End()
end

return Menu
