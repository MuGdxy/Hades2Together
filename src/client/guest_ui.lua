-- Guest UI coordinator: aggregates modal open state, debug-only ImGui panel
-- (drawn strictly when H2M GUI is open, rom.gui.is_open() == true), and the
-- explicit `guestUi` readback line for view-status.txt.

local Text = import("ui/text.lua")
local ExitPrompt = import("client/exit_prompt.lua")
local DialogueView = import("client/dialogue_view.lua")
local BossBar = import("client/boss_bar.lua")
local BoonMenu = import("client/boon_menu.lua")
local RunClearView = import("client/run_clear_view.lua")
local CutsceneView = import("client/cutscene_view.lua")

local GuestUi = {}

-- True when a modal stock-styled guest screen is open (pauses local hero controls).
function GuestUi.modalOpen(view)
  if not view then return false end
  return BoonMenu.isOpen(view.boonMenu) or RunClearView.isOpen(view.runClear)
end

local function present(g, id)
  return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function countAlive(g, map)
  local n = 0
  for _, id in pairs(map or {}) do if present(g, id) then n = n + 1 end end
  return n
end

-- Debug-only ImGui panel: strictly gated on guiOpen == true (rom.gui.is_open()).
-- Never draws player-facing prompts when H2M GUI is closed.
function GuestUi.draw(view, ui, callbacks, guiOpen)
  if not guiOpen or not view or not ui then return false end
  callbacks = callbacks or {}
  view.imguiDraws = (view.imguiDraws or 0) + 1
  if ui.Begin(Text.get("debug.window") .. "###H2TGuestUiDebug") then
    ui.TextUnformatted(Text.get("debug.status",
      tostring(view.exitPrompt and view.exitPrompt.shown == true),
      tostring(view.talkView and view.talkView.shown == true),
      tostring(view.boonMenu and view.boonMenu.shown == true),
      tostring(view.runClear and view.runClear.phase or "none"),
      view.bossBar and #(view.bossBar.order or {}) or 0,
      tostring(view.downNotice and view.downNotice.shown == true)))
  end
  ui.End()
  if view.exitPrompt and callbacks.exitVote then
    ExitPrompt.draw(view.exitPrompt, ui, callbacks.exitVote, true)
  end
  if view.talkView and callbacks.talk then
    DialogueView.draw(view.talkView, ui, callbacks.talk, true)
  end
  if view.cutsceneView and callbacks.cutscene then
    CutsceneView.draw(view.cutsceneView, ui, callbacks.cutscene, true)
  end
  return true
end

-- Explicit `guestUi` summary line in view-status.txt.
function GuestUi.line(view, g)
  local ep = view and view.exitPrompt
  local tv = view and view.talkView
  local bb = view and view.bossBar
  local bm = view and view.boonMenu
  local rc = view and view.runClear
  local dn = view and view.downNotice
  local exitBtn = ep and countAlive(g, ep.buttons) or 0
  local talkBtn = tv and countAlive(g, tv.buttons) or 0
  local boonOpts = bm and bm.opts and #bm.opts or 0
  local clearPhase = rc and rc.phase or "none"
  local clearBtn = rc and rc.closeBtnId and present(g, rc.closeBtnId) and 1 or 0
  return ("guestUi exit=%s:%d dlg=%s:%d clear=%s:%d boss=%s boon=%s:%d:%s down=%s grantFx=%d imgui=%d"):format(
    tostring(ep and ep.shown == true), exitBtn,
    tostring(tv and tv.shown == true), talkBtn,
    tostring(clearPhase), clearBtn,
    BossBar.summary(bb),
    tostring(bm and bm.shown == true), boonOpts, tostring(bm and bm.loot or "none"),
    tostring(dn and dn.shown == true),
    bm and bm.grantFxCount or 0,
    view and view.imguiDraws or 0)
end

return GuestUi
