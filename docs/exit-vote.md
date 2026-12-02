# 跨图全员确认（D039）

任何在线玩家在门前发起过门，所有在线玩家投票；全员确认立即过门，全员取消作废，30 秒到点把所有英雄传送到那扇门再执行原版过门。离线席位不参与（D022）。游戏内的确认/取消和 CLI 调用同一个函数（D037）。

## 规则（用户原文，原样执行）

1. 任何一位在线玩家在门前发起过门，**发起即开始 30 秒倒计时**。计时期间其他人再发起，不重置计时。
2. 所有在线玩家的窗口都显示确认提示：要去哪扇门，有房间或奖励预告就一并显示；还显示倒计时和各席状态（确认、取消、未表态）。
3. **全部在线玩家确认 → 立即过门**。
4. **全部在线玩家都选取消 → 本次发起作废**；单人取消不作废。
5. **30 秒到点，既没有全员确认也没有全员取消 → 把所有英雄传送到发起的那扇门，执行原版过门。**
6. 离线席位不参与（D022）。

实现的补充约定：

- 发起者的发起就是它的确认。计时中其他席位对同一扇门发起，算该席确认（不重置）；对另一扇门发起被拒绝（`vote already running for door <id>`）。
- 投票中掉线的席位：它的表态清除，不再阻塞；重连后是“未表态”。所有席位都离线时作废（`no online seat`）。
- 投票属于发起时的房间实例（snap2 `room.inst`）。实例变了，投票作废（`room changed`）。
- 计时用权威的墙钟（`socket.gettime`，与进房屏障同一时钟），`config.exitVoteSeconds` 可改（默认 30）。对话选项投票（D057）共用这一配置，规则见 [dialogue.md](dialogue.md)。
- 没有玩家服务器（单机、无联机）时，首席用门完全是原版。

## 代码

| 文件 | 内容 |
| --- | --- |
| `src/authority/exit_vote.lua` | 纯状态机：`idle → voting{door, initiator, t0, deadline, votes[席]} → decided(go/timeout) → idle`，或 `void → idle`。`start`、`cast`、`update`（每步：房间实例、在线席位、时钟）、`take`（取一次待执行的决定）、`executed`、`arrived`、`view`（snap2 `room.exit`）、`lines`（状态行）。 |
| `src/hack/game.lua` | 接线：`Game:ExitVote(seat, op, door, source)` 是唯一的权威入口；`ExitDoorCheck`（原版可用条件）、`InstallExitVote`/`InterceptDoorUse`（包装原版 `AttemptUseDoor`）、`CarryExitVote`（执行原版过门）、`GatherAtDoor`（到点传送）、`ExitVoteView`、`ExitVoteCommand`（控制队列）、`ExitVoteLines`（状态）。`Game:Step` 每次更新调用 `UpdateExitVote` 和 `UpdateExitPrompt`。 |
| `src/authority/server.lua` | 访客消息 `exitVote` 入队，下一步以连接的席位调用 `Game:ExitVote`；拒绝时回 `error "exitVote <op>: <原因>"`。 |
| `src/hack/world_view.lua` | snap2 `room.exit`。 |
| `src/client/connection.lua` | 发送白名单加 `exitVote`（`choice`）；`Client:exitVote(op, door)`；`view.exitVote` 指向它。 |
| `src/client/exit_prompt.lua` | 提示：原版界面组件显示，ImGui 按钮。 |
| `src/client/view.lua` | 访客按最新快照的 `room.exit` 更新提示；状态行。 |
| `src/hack/guest_gate.lua` | 访客本地用门仍被拒绝；`Gate.exitVoteFromDoor` 计数并把门 id 交给 `Client:exitVote("start", 门)`。 |
| `src/hack/puppet.lua` | 权威报告已解锁的出口门：挂最小交互表并 `UseableOn`；锁上或换房撤销。 |
| `src/reload.lua` | 接线：门禁的转发函数、访客与权威窗口的提示按钮。 |
| `src/dev/console.lua`、`src/hack/menu.lua` | 控制队列 `exit ...` 命令；`status.txt` 写投票状态行。 |
| `tools/exit/exit.ps1` | `h2t.ps1 exit` 与控制页 `/api/exit` 的后端。 |
| `tools/dual/guest-probe.lua` | 测试注入：访客席的 CLI 经 `exit-vote.txt` 调 `Client:exitVote`。 |

## 原版依据（Steam v1.143476 `Content/Scripts`）

- **门的使用入口**：门的 `OnUseEvents = { { FunctionName = "AttemptUseDoor" } }`（`ObstacleData.lua:251–254`，`ObstacleDataN.lua:425/446`，部分 `RoomData` 用 `OnUsedFunctionName = "AttemptUseDoor"`）。`OnUsed` 处理器（`InteractLogic.lua:303–353`）调 `RunEventsGeneric`，后者用 `CallFunctionName`（`EventLogic.lua:62–73`）按名字取全局函数，`AttemptUseAutoExitDoor`（`RoomLogic.lua:742`）也按名字调用。所以包装全局 `AttemptUseDoor` 能看到首席的每一次原版用门。
- **可用条件**（`AttemptUseDoor`，`RoomLogic.lua:749–759`）：`door.InUse`、`door.ReadyToUse`、`CheckRoomExitsReady(CurrentRun.CurrentRoom)`（3100：英雄死亡、必需对象、`BlockExitsReady` 界面、未完成遭遇）、`CheckSpecialDoorRequirement(door)`（876：`HealthCost`）。`EncounterCost` 门（761–806）第一次使用是开遭遇而不是离开，不进投票，照旧交给原版。`ExitDoorCheck` 另外拒绝 `room.Leaving` 和进房屏障挂起中（D036）。
- **执行**：选原版最完整的路径，即完整调用原版 `AttemptUseDoor`（存下来的原函数），而不是只调 `LeaveRoom`：它在 `LeaveRoom` 前还做 `InUse`、`HealthCost` 扣血、`SetPlayerInvulnerable("LeaveRoom")`、门的 `OnUsedPresentationFunctionName` 演出、开门音效、`ReturnToPreviousRoom(Name)`、`CloseOnReturnAnimation`、`OnUseSetRunData`（810–872），最后 `LeaveRoom(CurrentRun, door)`（874）。用原版 `thread` 协程调用，与引擎的使用事件一样可以 `wait`。执行前再检查一次可用条件；不满足时记 `failed=<原因>`，不过门。
- **到点传送**：原版 `Teleport({ Id = 英雄, DestinationId = 门, OffsetX, OffsetY })`，每个在线席位的英雄（首席 `CurrentRun.Hero`，访客席是权威端的访客单位）排在门前一排（`OffsetY = 140`，横向间隔 90），然后执行同一个原版 `AttemptUseDoor`。`LeaveRoom` 之后新房的进房同步屏障（D036，`authority/room_sync.lua`）照常等访客就绪。

## 协议

- 访客 → 权威：`{ t = "exitVote", op = "start"|"confirm"|"cancel", door = <id>? }`。`door` 只允许和 `start` 一起出现；没有其他字段（席位由连接决定）。`Messages.exitVote`、`Messages.validExitVote`；在访客发送白名单 `Client.SEND` 里，类别 `choice`。
- snap2 `room.exit`（D041：提示是状态），细节见 `docs/view-protocol.md`。

## CLI 与控制页

```powershell
.\tools\h2t.ps1 exit start 1 [门id]   # 首席：权威控制队列；不给门 id 时取 id 最小的可用门
.\tools\h2t.ps1 exit start 2 [门id]   # 访客席：经访客自己的客户端发 exitVote
.\tools\h2t.ps1 exit confirm 2
.\tools\h2t.ps1 exit cancel 1
.\tools\h2t.ps1 exit status          # 权威状态；有 dual 包时附带访客窗口的提示读回
```

- 权威：有当前 dual 包时是包里的权威 profile，否则是本机控制队列（`%USERPROFILE%\Hades2Together`）。
- 首席：写 `exit <op> <seat> [door] req=<令牌>`，等 `status.txt` 中带同一令牌的 `OK`/`ERR` 回复（缩进行是状态行）。控制队列只接受首席；访客席回 `ERR ... is a guest seat: it votes from its own client`，CLI 随即改走访客路径。
- 访客席：写访客 profile 的 `exit-vote.txt`（`<id> <op> [door]`），dual 访客探针在 `Play:step` 里调用 `Client:exitVote`（与访客窗口按钮、本地用门转发同一个函数），写 `exit-vote-reply.txt`；CLI 再读权威 `exit status`，直到该席的 `exitRequest n=` 增加，输出权威对这次请求的结果。
- 返回 JSON；首席 `ERR` 或访客请求被权威拒绝时退出码 1。
- 控制页“过门投票（D039）”面板：席位、门 id、发起/确认/取消/状态四个按钮，`POST /api/exit?op=...&seat=...&door=...`，同一后端。

## 提示界面

- **显示**：三行原版界面组件——`CreateScreenObstacle`（`UILogic.lua:542`，`BlankObstacle`，原版 HUD 组 `Combat_UI`，屏幕上方居中）加原版 `CreateTextBox`；文字变化时 `DestroyTextBox` 再 `CreateTextBox`（原版界面同样这样换文字）。三行是：`Exit vote by <发起者>: door <id> -> <房间> (<奖励>)`、`Time left <n> s`（结束后 `Result: ...` 显示 3 秒）、`<席> confirmed | <席> (you) undecided | ...`。访客端倒计时以最新快照的 `left` 为准，按快照到达后经过的本地时间往下数。
- **按钮**：原版按钮只能经打开的原版界面（`HandleScreenInput`，`UILogic.lua:883–932`）按下，打开原版界面会在整个倒计时里拿走操作。所以“Confirm/Cancel”放在模组的游戏内 ImGui 窗口（guestui 时改原版样式，D060-6）。访客按钮调 `Client:exitVote`，权威按钮调 `Game:ExitVote(首席, op)`，与 CLI 相同。
- **访客发起**：访客在自己窗口走到门前按“使用”。视图接管的原生地图对象一律 `UseableOff`，访客的 `SetupObstacle` 也不绑定原版交互表，所以原版门在访客本地本来按不动。`hack/puppet.lua` 只对权威报告 `st = unlocked` 的出口门（`sub = door`）做两件事：`AttachLua` 挂一个最小交互表 `{ ObjectId, Name, ManualRecordUse = true, OnUsedFunctionName = "H2TGuestExitDoor" }`，再 `UseableOn`。原版 `OnUsed` 处理器（`InteractLogic.lua:303–353`）因 `ManualRecordUse` 跳过 `RecordUse`，`OnUseEvents` 为空（门禁把 `RunEventsGeneric(nil)` 视为原版的空操作，不计拒绝），然后按名字调 `H2TGuestExitDoor`，它把门 id 交给 `Gate.exitVoteFromDoor` → `Client:exitVote("start", 门)`。原版 `AttemptUseDoor`、`LeaveRoom`、`RecordUse` 的函数体都不运行。门回到 `locked` 或换房（房间实例变化）时 `UseableOff`，改挂一个没有 `OnUsedFunctionName` 的惰性表。若本地仍有别的路径调到 `AttemptUseDoor`，门禁照旧拒绝（`gateInteract` 计数），同样转成 start。计数：`gateExitVote exitVoteFromDoor=… sent=… failed=… last=…`（门禁），`exitDoors bound=<id>:useable binds=… unbinds=… uses=…`（视图）。

## 读回

权威 `status.txt`（`h2t.ps1 status`、`exit status`）：

```
exitVote phase=idle serial=3 counts=go:1,started:2,timeout:1,void:1
exitVoting id=4 inst=9 door=557120 initiator=1 t0=... startTick=... deadline=... left=21.3 votes=1:confirm,2:pending,3:offline,4:offline restarts=0
exitLast id=3 inst=8 door=... initiator=2 result=go reason=all_confirmed startTick=... decidedTick=... t0=... decidedAt=... elapsed=1.832 votes=... executedTick=... executedAt=... failed=none teleport=none arrived=F_Combat02#9 arrivedTick=... arrivedAt=...
exitRequest seat=2 n=1 op=start door=557120 source=guest status=started why=none tick=... at=...
exitDoorHook installed=true hostDoorUses=0
exitPrompt shown=true vote=4 left=21.3 created=3 destroyed=0 errors=0 error=none
exitPromptText key=title id=... exists=true text=Exit vote by Host: door 557120 -> F_Combat02 (ZeusUpgrade)
```

访客 `view-status.txt`（`view status` 的 `exitState`/`exitSent`/`exitPrompt`/`exitPromptTexts`/`gateExitVote`）：`exitState` 是最新快照的 `room.exit`，`exitPromptText` 是访客窗口中组件的 id、是否存在和文字。

## 离线测试

`texlua tests/exit_vote.lua`（在 `tests/all.py`）：状态机全部分支（全员确认、全员取消、部分取消到点、重复发起不重置、离线席、投票中掉线/重连、门不可用、换房作废、`room.exit` 字段），协议与白名单，权威端三条跳转（访客发起首席确认；首席原版用门被拦截、两席取消作废；首席发起访客不表态到点传送），拒绝路径（锁着的门、无投票、带多余字段的消息、首席用锁着的门照旧走原版拒绝、进房屏障中、无玩家服务器时原版不变），访客本地用门 → 权威收到 start、本地无过门，访客出口门在 locked/unlocked 之间挂上与撤销交互表、本地“使用”经原版 OnUsed 模型发出 start 且原版函数体与拒绝计数都不增加，访客提示组件文字与倒计时、按钮调用同一函数。

## 实机读回（2026-12-01，dual，D035/D038）

前态：`dual start` → `dual enter F_Combat01` → `dual god all on` → 反复 `env kill-all` 到遭遇结束 → `reward take/choose`（首跑 Apollo）→ 出口解锁 → `dual door F_Combat01`（见 `docs/dual-instance.md`）。

| 跳转 | 读回 |
| --- | --- |
| 访客本地用门 | 访客把本席英雄走到门前按 Use：`gateExitVote exitVoteFromDoor=1 sent=1`、`exitDoors bound=560570:useable uses=1`、`gateInteract` 全 0；权威 `exitVoting initiator=2 door=560570`，`exitRequest seat=2 source=guest status=started`。 |
| (a) 席 2 发起、席 1 确认 | `exit start 2`（访客路径）tick 1432 → `exit confirm 1` → `result=go` decidedTick 1459（27 tick，1.51 s）；`arrived=F_Combat01#3 arrivedTick=1488`；进房屏障 startedTick 1488、`reason=ready`、releasedTick 1495。两窗口提示文字一致（标题、`Time left 29 s`、各席状态）。 |
| (b) 席 1 发起、两席取消 | 单人取消后仍在投票；两席取消 `result=void reason=all_cancelled`，没有过门，房间仍是 `F_Combat01 id=2`；访客提示显示 `Result: cancelled by everyone` 后消失（`created=6 destroyed=6`）。 |
| (c) 席 1 发起、席 2 不表态 | t+16 s 访客 `left=14.1`、`Time left 15 s`；`result=timeout elapsed=30.007`，startTick 1034 → decidedTick 1569；`teleport=1:147.1,2:147.1`（传送后到门的距离）；`arrived=F_Combat01#3 arrivedTick=1598`；屏障 startedTick 1598、`reason=ready`、releasedTick 1605。 |
