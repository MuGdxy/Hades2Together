-- Guest UI coordinator: aggregates modal open state and the explicit
-- `guestUi` readback line for view-status.txt.

local UiHelper = import("client/ui_helper.lua")
local BossBar = import("client/boss_bar.lua")
local BoonMenu = import("client/boon_menu.lua")
local RunClearView = import("client/run_clear_view.lua")

local GuestUi = {}

-- True when a modal stock guest screen is open (pauses local hero controls).
function GuestUi.modalOpen(view)
  if not view then return false end
  return BoonMenu.isOpen(view.boonMenu) or RunClearView.isOpen(view.runClear)
end

local function countAlive(g, map)
  local n = 0
  for _, id in pairs(map or {}) do if UiHelper.present(g, id) then n = n + 1 end end
  return n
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
  local clearBtn = rc and rc.closeBtnId and UiHelper.present(g, rc.closeBtnId) and 1 or 0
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
