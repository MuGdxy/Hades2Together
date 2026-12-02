# 访客窗口原版界面（guestui）

本文说明 `guestui` 任务落地的 7 项访客窗口原版界面与交互机制（D037、D039、D040、D041、D060-6、D061-2、D065、D078、D079），以及协议扩展、离线测试和 trio 实机验收读回。

## 1. 7 项交付与原版组件

| # | 功能 | 访客模块 | 原版屏幕组件 / 演出 | D037 同函数回调 | D065 窗口本地化 |
| --- | --- | --- | --- | --- | --- |
| 1 | ImGui 严格受 H2M GUI 门控（D060-6） | `src/reload.lua`、`src/client/guest_ui.lua` | 所有面向玩家的提示与按钮均已迁出 ImGui；`rom.gui.add_imgui` 首行检查 `rom.gui.is_open() == true`，关闭时零 ImGui 绘制（`imgui=0`） | 调试面板复用相同回调 | `debug.*`（`ui/strings.lua`） |
| 2 | 出门投票原版提示与按钮（D039） | `src/client/exit_prompt.lua` | `BlankObstacle` + `ContextualActionButton`（`NarrativeScreenButton_Confirm` / `NarrativeScreenButton_Cancel`），`UseableOn` + `NotifyOnInteract` | `ExitPrompt.click` → `Client:exitVote`（与 CLI `exit` 同一函数） | `exit.*` + `Text.stock(reward)` |
| 3 | 结算画面每席独立关闭（D061-2） | `src/authority/run_clear.lua`、`src/hack/run_clear.lua`、`src/client/run_clear_view.lua` | `VictoryScreenIllustration_{Underworld,Surface,Dream}` + `VictoryScreenStatsBacking` + `ContextualActionButton` 关闭按钮；本席关闭后切换为顶部紧凑等待提示 | `RunClearView.clickClose` → `Client:closeRunClear` → `Game:RunClearClose`（与 CLI `runclear close` 同一函数） | `runclear.*` + 原版 `Text` 键（`RunClearScreen_Title`、`clear.msg`） |
| 4 | Boss 血条与阶段呈现 | `src/hack/world_view.lua`、`src/client/boss_bar.lua` | `BossHealthBarBack`、`BossHealthBarFillFalloff`、`BossHealthBarFill`、`BossNameShadow`、`SetAnimationFrameTarget`（`EnemyHealthBarFillBoss` / `EnemyHealthBarFillSlowBoss`），支持单 Boss、多 Boss 均分与组血条（Scylla） | 只读状态驱动 | 标题用原版 `Text = bar.name`；副标题阶段/护甲/护盾/无敌用 `boss.*` |
| 5 | 共享对话原版继续/投票按钮（D056/D057） | `src/client/dialogue_view.lua` | 发起席（非自动行）显示 `ContextualActionButton` 继续按钮，其余席显示等待提示；主线选项投票为全部投票席创建可点击 `ContextualActionButton` 选项按钮 | `DialogueView.click` → `Client:talk`（与 CLI `talk` 同一函数） | `talk.*` + 原版 `Text.stock(choice)` |
| 6 | 访客祝福/锤子/石榴选择菜单（D041） | `src/client/boon_menu.lua`、`src/hack/stock_reward.lua`、`src/hack/reward.lua` | `BoonSlotBase` 及稀有度动画（`BoonSlotRare`/`Epic`/`Heroic`/`Legendary`/`Duo`）+ `TraitData[opt.n].Icon` + `UseableOn`/`NotifyOnInteract`；状态走 `own.boon`，断线重连后随下一份 snap2 自动恢复 | `BoonMenu.click` → `Client:chooseBoon` → `StockReward.choose`（与 CLI `reward choose` 同一函数） | 选项名用原版 `Text = opt.n`；稀有度/等级/替换用 `boon.*` |
| 7 | 本席倒地提示 + 本地领奖演出（D026/D040） | `src/client/down_notice.lua`、`src/client/boon_menu.lua`（`updateGrant`） | `hud[seat].hp <= 0` 显示原版风格倒地提示，复活（`hp > 0`）或换房自动销毁；`own.gr` 单调序号 `seq` 触发一次本地领奖演出（`PlaySound`、`ShakeScreen`、`AdjustColorGrading`、`MelinoeBoonInteractPowerUp`、`ItemGet`、`ItemGetVignette`） | 只读状态触发 | `down.*` |

## 2. 协议与关键设计要点

- **状态驱动而非一次性事件（D041）**：`room.boss`、`room.clear`、`own.boon`、`own.gr` 全部随 `snap2` 发送（详见 [view-protocol.md](view-protocol.md)）。分片 `snap2` 中 `own` 仅附在第一片，`View.snapshot` 仅在 `msg.part == nil or msg.part == 1` 时刷新 `view.ownBoon`/`view.ownGrant`，避免分片闪烁。重连调用 `View.reset(view, g)` 清理残留屏幕组件后，下一份 `snap2` 自动恢复所有界面状态。
- **零持久化 / 零平台调用（D040）**：访客不调用原版 `OpenUpgradeChoiceMenu`（内部会 `InvalidateCheckpoint`）与原版 `OpenRunClearScreen`（内部会 `RecordRunCleared` 及 `SetConfigOption`），改为直接用原版屏幕组件 + `NotifyOnInteract` 实现交互，点击消息走白名单（`Client.SEND.boon = "choice"`、`Client.SEND.runClear = "choice"`）。
- **权威无画面（D078）与信号等待（D079）**：权威端 `hack/run_clear.lua` 接管 `OpenRunClearScreen`，执行原版数据记录后用 `waitUntil("H2TRunClearDone#<id>")` 等待全员关闭、D039 倒计时结束或换房信号；不使用固定 `wait` 作为完成判据。
- **模态暂停**：`GuestUi.modalOpen(view)` 在祝福菜单或本席结算画面打开时返回 `true`，接入 `client/guest.lua` 的 `menuOpen`，暂停本席预测与移动输入。
- **显式读回行 `guestUi`**：
  - 权威 `status.txt`：`guestUi exit=<id|none> dlg=<id:wait|none> clear=<id:s1,s2,...|none> boss=<bars|none> boons=<seats|none> down=<seats|none>`
  - 访客 `view-status.txt`：`guestUi exit=<shown>:<btnCount> dlg=<shown>:<btnCount> clear=<none|open|waiting>:<btnCount> boss=<bars|none> boon=<shown>:<optCount>:<loot|none> down=<shown> grantFx=<n> imgui=<n>`

## 3. 离线与本地已安装脚本测试

- 新增 `tests/guest_ui.lua`，并在 `tests/all.py` 同时登记为 offline（`lua/guest_ui`）与 local（`lua/guest_ui (installed scripts, D040 gate)`）：
  - 协议编解码与严格校验（`room.boss`、`room.clear`、`own.boon`、`own.gr`、`boon`、`runClear`、`Client.SEND` 白名单）；
  - `authority/run_clear.lua` 状态机（打开不计时、首关启动 D039 倒计时、全关即完、超时、离线不阻塞、换房结束）；
  - `WorldView.readBossBars` 单 Boss / 组血条（Scylla）/ 死亡清除；
  - 7 项访客 UI 打开、更新、`NotifyOnInteract` 点击（D037）、分片稳定、断线重连恢复、换房全清（0 泄漏）、中英文切换（D065）、ImGui 门控（`guiOpen=false` 零调用）及静态审计；
  - 真实 `hack/guest_gate.lua` 门禁下全流程验证：`gatePersist == 0`、`gatePlatform == 0`、`gateRejected == 0`、`viewGuard errors == 0`。
- 同步更新 `tests/lang.lua`（覆盖全部新 `snap2` 字符串字段防本地化泄漏及 `RawText` 精确计数）和 `tests/run.lua`（登记 `hack/run_clear.lua`）。
- 全套回归：`python tests/all.py --tier all --lua "...\luatex.exe"` → **105 PASS, 0 FAIL, 0 SKIP, 0 KNOWN-FAIL**。

## 4. Trio 实机验收（`tools/trio/live-guestui.ps1`）

命令（池锁内）：

```powershell
.\tools\h2t.ps1 trio run --owner guestui --expect 30m --wait 1800 --cmd "& .\tools\trio\live-guestui.ps1 -Out <dir> -Publish"
```

6 个正交阶段全部通过（合计 **138/138 项通过**；全部阶段 `puppets > 0`、`viewGuard errors +0`、`gatePersist +0`、`gatePlatform +0`、`imgui=0`；实机前后真实 `Saved Games\Hades II` 13 个文件完全一致）：

| 阶段 | 前置态（CLI） | 动作 | 权威与双访客关键读回 | 检查 | 视频键与文件 |
| --- | --- | --- | --- | --- | --- |
| `exit` | `F_Combat01` 清场领奖开门 | `exit 1 start` → `guestui 2 click exit confirm` | 开：`srv exit=1`、`g1/g2 exit=true:2`；点击后切房 `inst 9→10`、`g1/g2 exit=false:0` | 20/20 | `guestui/exit` (`videos/guestui-20261202-184544-641822.mp4`, 4.9 s) |
| `boss` | `reset new F_PreBoss01 --preset P2` → `enter F_Boss01`（赫卡忒） | `boss phase 2 --unit Hecate` → `enter F_Combat01` | 伤前 `srv/g1/g2 = Hecate_Full:9075/9075(:s1/5)`；伤后 `5989/9075(:s2/5)` 一致；离房 `boss=none` | 27/27 | `guestui/boss` (`videos/guestui-20261202-184545-129875.mp4`, 30.5 s) |
| `dialogue` | `F_Story01` 刷涅墨西斯；主线选项 `NemesisBecomingCloserGetFreeItem01` | 发起席点继续按钮；双席点主线投票选项按钮 | 推进：`g1 dlg=true:1`、`g2 dlg=true:0`；投票：`g1/g2 dlg=true:2`；结束后均 `dlg=false:0` | 28/28 | `guestui/dialogue` (`videos/guestui-20261202-184545-359182.mp4`, 13.1 s) |
| `boon` | `F_Combat01` 指定 `ApolloUpgrade` + `met` + 清场 | `reward take 2 <id>` → `guestui 2 click boon 1` | 开：`g2 boon=true:3:ApolloUpgrade`、`g1 boon=false:0:none`；点选后 `g2 boon=false:0:none`、`grantFx 0→1`（`created=12 destroyed=12 errors=0`） | 18/18 | `guestui/boon` (`videos/guestui-20261202-184545-538859.mp4`, 2.3 s) |
| `down` | `F_Combat01` 清场关无敌 | `hp 2 1` + `hurt 2 5` → `enter F_Combat02` | 倒地：`g2 down=true`、`g1 down=false`；换房复活后 `g2 down=false`（`alive=0 created=4 destroyed=4 errors=0`） | 18/18 | `guestui/down` (`videos/guestui-20261202-184545-718742.mp4`, 5.5 s) |
| `runclear` | `F_Combat01` 清场 | `runclear open underworld` → 席 1 关 → 席 2 关 | 开：`srv 1:open,open,...`、`g1/g2 clear=open:1`；席 1 关后 `g1 clear=waiting:0`、`g2 clear=open:1`、`runClearOpen left=... first=1`；席 2 关后 `phase=idle counts=all:1,opened:1,seatClosed:2`、`g1/g2 alive=0` | 27/27 | `guestui/runclear` (`videos/guestui-20261202-184914-034549.mp4`, 3.8 s) |

## 5. 未覆盖边界说明

- **Scylla 组血条与多 Boss 同屏**：已在 `tests/guest_ui.lua` 离线覆盖（`WorldView.readBossBars` 组血条分支 + `BossBar` 多血条布局与销毁），实机本次验证了赫卡忒 `F_Boss01` 单 Boss。
- **克洛诺斯击杀自然触发 `OpenRunClearScreen`**：实机本次通过测试包 `trio runclear open underworld` 触发（与 `OpenRunClearScreen` 共用 `runClearData` 与 `RunClear.open` 状态机，但未走完整克洛诺斯击杀演出协程）。
- **物理鼠标点击事件**：`trio guestui <seat> click ...` 直接调用各 UI 模块与 `NotifyOnInteract` 协程共享的 `click` 处理函数（D037），`NotifyOnInteract` 协程唤醒路径已在 `tests/guest_ui.lua` 离线通过模拟引擎验证。
