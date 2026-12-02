# 命运之书、回忆房、片尾（M0 G11/G12/G13）

依据：`docs/research/milestone-transitions.md` 4.3、9.4、10.1–10.3、11.9 与 §5 G11–G13；决定 D060-2、D061-8、D047-3、D066 补充、D068 细则 3、D078、D079。原版出处是本机 Steam v1.143476 的 `Content/Scripts`。

| 部分 | 代码 | CLI |
| --- | --- | --- |
| 命运之书 | `src/hack/quest_log.lua`（权威）、`src/hack/hub_claim.lua` 的 `quest` 申请、`src/hack/guest_gate.lua` 的本地界面路由 | `trio questlog <席> view\|cashout <任务>`、`trio questlog status [任务]`、`trio hub quest <席> open\|close\|view <任务>\|cashout <任务>` |
| 回忆房 | `src/hack/flashback.lua`（权威）、`src/client/story_view.lua`（访客） | `trio story status`、`trio story initiator <席>\|none`（测试包前态）、`trio wait flashback=on\|back\|none` |
| 片尾 | `src/hack/credits.lua`（权威）、`src/gameplay/credits_time.lua`（片尾时间表）、`src/client/story_view.lua`（访客） | `trio story status`、`trio wait credits=done\|scroll\|rolling\|none` |

快照（snap2 `room`）新增两个状态字段（`docs/view-protocol.md` 同名字段，`protocol/messages.lua` 校验）：`fb = { by, form, ph = on|back }`、`cr = { ph = finale|scroll|ended|done, el, dur }`。

## 1. 命运之书（G11）

### 1.1 两个动作都是世界写入

`Game:QuestLog(席, view|cashout, 任务)`，权威在该席上下文里按原版规则执行（D078：权威跑数据函数，界面在客户端）：

- **查看**（原版 `QuestScreenShowDescription`，QuestPresentation.lua:43-113）：任务必须在列表里（`OpenQuestLogScreen` 的列法，QuestLogLogic.lua:31-49：已领，或 `UnlockGameStateRequirements` 成立），然后 `QuestsViewed[任务] = true`、`QuestsUpdated[任务] = nil`。M0 4.3 读它（`QuestUnlockMoros` 揭示釜里的 `MorosUnlock`）。语音与提示（`OnViewedVoiceLines`、`DisplayInfoToast`）是呈现。`QuestsViewed` 在分区表里是世界 `once`：重复写幂等。
- **领奖**（原版 `CashOutQuest`，QuestLogLogic.lua:211-224）：已列出、已完成、未领，然后 `QuestStatus = CashedOut` 一次；奖励（`RewardResourceName × RewardResourceAmount`，原版 `AddResource "Quest"`）**每个在线席各一份**，各在自己的上下文里进自己的钱包（D060-2）；会话里离线的席直接写进它的个人分区（资源与终身获得，和 perseat 给缺席付款者的产物同法，`Game:GiveProduct`），它上线时已经有了（D066 补充）。`QuestStatus` 是 exclusive：第二次领奖被拒（`already cashed out`），不会再发奖。

**完成按团队判定**：原版完成条件读对白记录（例如 `QuestUnlockMoros` 要 `TextLinesRecord.MorosFirstMeeting`），而非主线对白记录自 D068-1 起按席存。先在发起席上下文判定，不成立再看任一在线席的上下文：任务是全队完成的（D060-2），持有类条件任一席满足即可（D061-7）。离线测试里“席 2 从没见过莫洛斯、席 1 见过”时席 2 可以领，读回 `completeBy=1`。

这不是集合同步点（D068 细则 3）：一席操作，其他席看到结果。

### 1.2 三条入口，同一个函数（D037）

1. CLI：`trio questlog <席> view|cashout <任务>`。
2. 权威窗口上的原版界面（调试用，D078）：`CashOutQuest`、`QuestScreenShowDescription` 经注册表挂钩路由到 `Game:QuestLog`（主语 = 当前任务的席）。领奖后照原版补 `QuestCashedOutPresentation` 再让原版更新按钮。
3. 访客本地十字路口（hub 本地模式）：访客自己的命运之书是原版界面。门禁（`Gate.LOCAL_CLAIMS`）把“第一次查看某条”和“领奖”变成 hub 申请 `quest:<任务>`（`hubClaim kind=quest target=<任务> arg=view|cashout`）。权威按到达顺序服务申请，在申请席上下文里跑 `Game:QuestLog`，被拒时回原版的理由。领奖的回复让所有在线席重装“全部”（各自的奖励在各自分区），查看只重装世界部分。查看在本窗口照原版显示；领奖本地只做按钮的原版反应（不能再按、停闪），状态和奖励随回复的提交到达。

本地模式下从 CLI 或权威界面做的写入，同样提交给每个在线席的串流（`Game:QuestLogPublish`）。

### 1.3 计算图分类

查看：2 类（世界键 `once`，可交换，任意交错都等价于某个串行顺序）。领奖：3 类（`QuestStatus` exclusive）。本地模式下靠 hub 申请的串行服务保证可串行化：权威按到达顺序在原版条件下判定，第二个领奖者读到 `CashedOut` 被拒，与串行执行的结果相同。

### 1.4 待做

- 11.9 的任务 `QuestRescueFatesTrue` 用同一函数。它的解锁要 `FatesQuestUnlocked`（`ChronosNightmare01`、`UseRecord.NPC_Moros_01`、`RequireRunsSinceTextLines MorosFirstMeeting ≥ 2`），前态要 S11 的预设；实机先用 4.3 的 `QuestUnlockMoros` 走查看与领奖两条边。

## 2. 回忆房（G12）

原版：`ZagreusPastMeeting06` 结束时 `ChronosSanctumExitPresentation`（PresentationBiomeI.lua:1577）建 `I_ChronosFlashback01` 并载图；入口 `RoomEntranceIChronosFlashback` 调 `SetupFlashback03`（FlashbackPresentation.lua:357），后者用 `SetupFlashbackPlayerUnitChronos`（720-743）把“那个英雄”的单位换成克洛诺斯的模型和图形、改英雄表的字幕色和偏移，并置 `SessionState.InFlashback`。玩家扮演克洛诺斯，直到小墨利诺厄的对白 `MelinoeHideAndSeek01` → `Flashback03MemoryPresentation` → `MelBackToBedroomPresentation`（PresentationBiomeI.lua:1597）结束回忆、把英雄换回来（1608-1623）。

多人（D061-8、D047-3）：

| | 规则 | 实现 |
| --- | --- | --- |
| 谁扮演 | 发起者：其任务运行了 `ChronosSanctumExitPresentation` 的席（对白的说话人）；没有记录（CLI 直进房、发起者不在）时用代表席（D047-3、D049） | 挂钩 `ChronosSanctumExitPresentation` 记下当前任务的席 |
| 换装 | 原版 `SetupFlashback03` 在扮演席的上下文里跑，原版自己换的就是该席的英雄与单位，镜头、移速、输入封锁也是它的 | 挂钩 `SetupFlashback03`：`InSeatContext(扮演席, 原版)`（等待之后仍在该席上下文） |
| 其余席 | 隐藏（原版 `SetAlpha 0`）并冻结（`Game:SeatInputBlock` 原因 `flashback`），用别的东西被拒（`Game:SeatUse`）：只有克洛诺斯行动 | 同左 |
| 主线对白集合 | 回忆中的主线对白（`HadesHideAndSeek01`、`MelinoeHideAndSeek01` 都在主线集合里）要 D066 集合；被冻结隐藏的观看者本来就在看同一过场，算作已集合 | `Game:TalkGatherReasons`：回忆中的观看者 = `ok` |
| 对白归属 | 回忆中没有记下使用者的主线对白（原版另起任务播的）归扮演者；其余情形归当前任务英雄的席 | `Game:TalkPlay` 的回退（§6 F2 第 1 次） |
| 结束 | 原版 `MelBackToBedroomPresentation` 在扮演席上下文里跑完（它把扮演席换回来、传到床边），之后其余席显形并传到扮演者身旁（D047-3）；换图也结束回忆 | 挂钩 `MelBackToBedroomPresentation` |

根源判断：原版单英雄的叙事过场（第 2 类“原版机制不支持”）。换装本身是原版函数，按 D047 的席位上下文让它作用在扮演席上，不复制换装代码。

**访客呈现**（`client/story_view.lua`，状态 `room.fb`）：扮演者的窗口对自己的本地英雄调原版 `SetupFlashbackPlayerUnitChronos`（与权威同一个函数），`ph = back` 或回忆结束时按原版 1608-1623 的属性表换回；其他窗口把扮演者的木偶设成同样的单位属性，用克洛诺斯的悬浮/移动图形（按速度选，英雄的推导动画是墨利诺厄的，不能用）；观看者自己的英雄与其他观看者的木偶隐藏；镜头只跟扮演者（`hack/camera.lua` 的 `story.only`）。

读回：权威 `flashback state=on by=<席> why=initiator|representative hidden=...`、每席 `flashbackSeat seat=<席> role=actor|hidden|self chronosLook=<英雄表字幕色是克洛诺斯的> animOffsetZ scale blk x y`、`flashbackLast`；访客 `storyFlashback own=form|hidden|self last=by:<席>:<形>:<ph> puppets=<席>:form|hidden`。`trio wait flashback=on` 要求权威 `state=on`、扮演者窗口 `own=form`、其余窗口 `own=hidden`；`flashback=none` 要求每个窗口 `own=self`。

## 3. 片尾（G13）

原版（`EndCredits01`、遭遇 `Story_EndCredits`）：`SetupEndingCredits`（输入封锁、场景特效）→ `RoomEntranceEndCredits`（镜头到战车，“那个英雄”隐藏）→ `TrueEndingFinale01` 对白（`SkipCreditsPreamble` 时跳过）→ `EndingCreditsPresentation`（歌曲、启动 `EndCreditsExitTimer`、逐条 `SpawnCredit`，最后 `notifyExistingWaiters("CreditsScrollEnded")`）→ `EndCreditsExitTimer` 等 `SongDuration`（306 s）再等 `CreditsScrollEnded`，写 `PlayedTrueEnding`、`ReachedTrueEnding`、雕像化妆品，`Kill(CurrentRun.Hero)` 回十字路口。

**D078 等价性**：这条路上的每个等待都是从数据算出的游戏时间（`SpawnCredit` 的 `Delay`、`SpacingY / 速度`），不等任何绘制。`gameplay/credits_time.lua` 按同一算法得出时间表；离线测试用原版 `SpawnCredit` 跑一遍（等待累加为游戏时间）逐条比对，总长 331.53 s ≥ 歌曲 306 s（所以原版的 `waitUntil` 在通知之前已在等）。实机读回权威实际的滚动时长 `scrollSeconds` 与时间表 `expected` 相等，说明权威不依赖绘制推进。

实测（`live-story.ps1 -Only creditsprobe`，每 15 s 采样一次）：权威每一刻已出的条目数都等于时间表在该游戏时刻应出的条数（`spawned == due`，0→103 条），即按游戏时间严格等价；但权威的游戏时钟在滚动约 45 s 后只有墙钟的约 0.58 倍（帧率决定游戏时间步长，权威窗口在画片尾），所以权威的整段片尾按墙钟要约 570 s，访客窗口约 331 s 就滚完。这不影响正确性（结果只看游戏时间），只影响墙钟时长；测试的 `credits=done` 超时（保护值）按此放宽。权威不画片尾时帧率是否回到正常，属于 authlean 的实测项（D078 补充）。

多人：场景隐藏“那个英雄”是 C 类世界呈现（D081-3），所以每席英雄都隐藏（挂钩 `RoomEntranceEndCredits` 之后）。一夜由原版 `Kill` 结束（脚本结束一夜，`hack/down.lua`）。

状态 `room.cr`：`ph = finale`（场景开始）→ `scroll`（`EndingCreditsPresentation`，`el` = 滚动已进行的游戏秒数）→ `ended`（`CreditsScrollEnded`）→ `done`（`PlayedTrueEnding`）。

**访客呈现**：每个窗口进片尾房时跑本房的原版呈现：背景卷动 `HandleEndingCreditsWrapping`（房间数据的参数）、`SetupEndingCredits` 的特效行（不加输入封锁：原版只在退出计时器里移除它，访客没有那条）、战车镜头；`ph = scroll` 时跑 `EndingCreditsPresentation` 的呈现部分（画框、镜头、加速背景、歌曲）和原版 `SpawnCredit` 逐条滚动，从权威 `el` 还没走到的那条开始（晚到的窗口跳过已经滚过的）。滚动结束是本窗口的读回（`local=ended`），不上报：片尾由权威按自己的游戏时间结束。

读回：权威 `credits n= ph= current= hidden=1,2 scrollSeconds= expected= doneAfterScroll= song=306`、`creditsWorld playedTrueEnding= reachedTrueEnding= sculpture=`；访客 `storyCredits` / `storyCreditsLast`（`inst ph local=room|scrolling|ended first spawned of startEl ownHidden`）。`trio wait credits=scroll` 要求权威与两窗口都在滚动；`credits=done` 要求权威真结局已写且两窗口的滚动都跑完。

## 4. 审核清单（docs/architecture-target.md §3）

1. **归属**：命运之书的状态是世界（查看、状态）与每席钱包（奖励），在权威上由数据函数改；界面在客户端（访客本地命运之书）。回忆与片尾的推进在权威（原版的房间与计时），换装、隐藏、滚动、镜头在每个窗口按状态呈现。权威窗口仍跑原版演出（D078 补充：调试时保留），世界结果不依赖它（片尾时长读回）。
2. **计算图**：查看 2 类（`once`）；领奖 3 类，靠申请的串行服务（§1.3）。回忆与片尾在同步场景（权威运行的房间）里，冻结的观看者不产生写入；回忆中的主线对白按 D066 走共享，观看者算已集合。
3. **可达与显示**：`QuestsViewed`、`QuestStatus`、钱包、`InFlashback`、`PlayedTrueEnding` 是可达数据；换装、隐藏、滚动进度只是显示，`room.fb`/`room.cr` 驱动呈现，不进同步判定（`el` 只用来让晚到的窗口跳过已滚过的条目）。
4. **约束与根源**：回忆的换装是“原版单英雄叙事”（原版机制不支持多主角），用席位上下文让原版作用在扮演席上，不复制原版；回忆中的集合与冻结是需求矛盾（D066 与 D061-8），在根源处统一为“观看者已在场”；完成条件读个人记录是 perseat 分区带来的，按团队视图（D061-7）解决。片尾的等价性用数据时间表读回证明，不用时间作判据（D079：等待的是原版自己的游戏时间）。
5. **正交**：每条实机边一个动作，前态用 `reset new`、`--set`、`wallet set`、`story initiator`、`npc queue`、`teleport` 造。

## 5. 测试

- 离线 `tests/story_stock.lua`（local 层，已安装原版脚本，真实席位上下文）：查看写一次、未列出拒绝、未完成拒绝、领奖与原版 `CashOutQuest` 对同一席结果相同、在线两席各一份 + 离线席写分区 + 第二次被拒、权威界面按钮路由到同一函数、`quest` 申请与消息校验；回忆：发起者扮演（原版 `SetupFlashback03` 在其上下文换装）、其余隐藏冻结、原版 `MelBackToBedroomPresentation` 结束后显形并传到身旁、无发起者用代表席、换图结束；片尾：时间表与原版 `SpawnCredit` 逐条相等、滚动长于歌曲、原版函数驱动的阶段、每席隐藏、真结局读回、时长读回等于时间表；`room.fb`/`room.cr` 校验。
- 实机 `tools/milestone/live-story.ps1`（`-Only quest,flashback,credits`），结果见 §6。

## 6. 实机结果（2026-12-02，常驻 trio，视频见 h2t-videos 页 task `story`）

`tools/milestone/live-story.ps1`；每条边读回权威 + 两访客，规则 9（木偶数 > 0、`viewGuard` 增量 0）全部满足；真实 Saved Games 前后相等。

### 命运之书（`-Only quest`，视频 story/quest）

| 边 | 前态 | 动作 | 后态（读回） |
| --- | --- | --- | --- |
| Q1 4.3 查看（CLI） | `reset new Hub_Main --preset P1-pre --night F_Combat05`，命运之书已解锁（咒语 Added/Viewed/Revealed、`MorosGrantsQuestLog`），本夜无 `MorosGrantsQuestLog`：`QuestUnlockMoros` 已列出未看；两访客本地模式 | `trio questlog 1 view QuestUnlockMoros` | 权威 `QuestsViewed.QuestUnlockMoros=true`、`QuestsUpdated` 清除、`published=2`；两访客本地世界 `QuestsViewed.QuestUnlockMoros=true`；木偶 20/20，viewGuard +0/+0 |
| Q2 查看（访客本地界面） | 同 Q1 | 访客 2 本地原版 `OpenQuestLogScreen` → `MouseOverQuest`（`trio hub quest 2 open/view`），门禁转 `quest:QuestUnlockMoros` 申请 | 权威 `hubClaim ... last=2:quest:QuestUnlockMoros:23:ok`、`QuestsViewed=true`；访客 2 `gateQuest view=2`（打开时原版自动选中第一条也算一次查看，两次申请都按 `once` 幂等）；访客 1 世界同样为 true |
| Q3 领奖（CLI） | 同 Q1 加 `MorosFirstMeeting`；两席 `GiftPoints=0` | `trio questlog 2 cashout QuestUnlockMoros` | 权威 `QuestStatus=CashedOut`，`rewarded=1,2`，席 1/席 2 `GiftPoints` 0/0 → 1/1；两访客本地钱包各 1、本地世界 `CashedOut` |
| Q4 重复领奖 | Q3 后态 | 访客 1 本地命运之书按领奖（`trio hub quest 1 cashout`） | 访客 1 原版看到 `CashedOut`，不发申请（`gateQuest cashout=0`）；两席仍 1/1 |

### 回忆房（`-Only flashback`，视频 story/flashback）

| 边 | 前态 | 动作 | 后态（读回） |
| --- | --- | --- | --- |
| F1 9.4 进入 | `trio story initiator 2` | `trio reset new I_ChronosFlashback01 --preset P2`（原版入口 `SetupFlashback03`） | `trio wait flashback=on` 三端满足；权威 `flashback state=on by=2 why=initiator hidden=1`；席 2 英雄 `chronosLook=true animOffsetZ=-40 scale=1.3`，席 1 `blk=flashback`；访客 2 `own=form`，访客 1 `own=hidden` 且把席 2 画成克洛诺斯（`puppets=2:form`） |
| F2 9.4 结束 | F1 后态；`npc queue NPC_Melinoe_Story_01 MelinoeHideAndSeek01 2`；席 2 传送到小墨利诺厄旁 | `trio talk 2 use NPC_Melinoe_Story_01`，推进到底 | 主线对白集合 `wait=1:ok,2:ok`（观看者已在场），席 2 推进；原版 `Flashback03MemoryPresentation` → `MelBackToBedroomPresentation`；`flashback=none` 三端满足；`flashbackLast by=2 ended=back hidden=1 shown=1`；席 2 换回（`chronosLook=false scale=1`），席 1 显形在席 2 身旁（x 6288 / 6168，y 4563），无人被封；两访客 `own=self` |

F2 前两次失败的根源（都在根源处修了）：

1. 第 1 次：这句主线对白开始于原版另起的任务，没有记下使用者，对白归给了代表席（席 1，被冻结的观看者），席 2 推进被拒（`seat_2_has_no_dialogue_line`）。修正（`hack/dialogue.lua`）：没有记录使用者的主线对白，在回忆中归扮演者（D061-8 只有扮演者行动），否则归当前任务英雄的席（席位上下文跨 `thread` 带着它，D047-3）。
2. 第 2 次：对白结束了但回忆没结束。生成的台词函数表把 `Flashback03MemoryPresentation` 判成“只演出”，权威在共享对白里跳过了它，而它调 `MelBackToBedroomPresentation` 结束回忆（写 `SessionState.InFlashback`、换回英雄、传送）。修正（生成器 `tools/research/talk_effects.py`，第 3 类“实现”）：写本夜会话标志（`InFlashback`、`InDreamSequence`、`Block*`、`UnlimitedMana`、`SafeMode`，存档与玩法会读）的台词函数是状态函数；重新生成后只有它和 `HypnosDream01EndPresentation`（结束梦境）改判为 A，单元测试锁定。

### 片尾（`-Only credits`，视频 story/credits）

| 边 | 前态 | 动作 | 后态（读回） |
| --- | --- | --- | --- |
| C1 10.1 开始 | `reset new EndCredits01 --preset P2 --set GameState.TextLinesRecord.HecateHideAndSeekIntro01=true` | 进房（`Story_EndCredits`）→ 推进 `TrueEndingFinale01`（`trio talk advance`） | `trio wait credits=scroll` 三端满足；`TrueEndingFinale01=true`；权威 `credits ph=scroll hidden=1,2`；两窗口 `local=scrolling ownHidden=true`；木偶 2/2，viewGuard +0 |
| C2 10.2 结束 | C1 后态（滚动中） | 等原版 `CreditsScrollEnded` 与歌曲（`trio wait credits=done`，超时保护 1200 s） | `credits=done` 三端满足（两窗口当前片尾 `local=ended spawned=694/694`）；`PlayedTrueEnding`、`ReachedTrueEnding`、雕像化妆品都为 true；权威 `scrollSeconds=336.87 expected=331.53 spawned=694 due=694`，`gameEl=336.87 wallEl=527.72`；权威与两访客回到 `Hub_Main`（访客进本地模式） |

D078 判据：权威每条都在时间表的游戏时刻出现（`spawned == due`）；总长比时间表多 5.3 s（694 次等待，平均每次 7.7 ms），这是引擎在等待到点后的下一帧才恢复任务、误差逐次累积，小于一帧/次。所以检查是“全部条目出现，且差不超过每次等待一帧”，不是 1 s。

C2 前两次失败的根源：

1. 第 1 次：超时保护 480 s 太短。诊断（`creditsprobe`）见 §3：权威游戏时间只有墙钟的约 0.58 倍，片尾按墙钟要约 530 s。
2. 第 2 次：一夜结束后原版载入了 `Flashback_Hub_Main`。不是缺陷：原版按数据选死亡后的图，`Flashback01Unlocked`（`HecateHideAndSeekIntro01` 没说过、本夜到过 `F_Boss01`、完成过 ≥2 夜）成立时进第一次回忆。CLI 造的一夜走过 `F_Boss01`，而 P2 预设没有这句早就说过的对白；前态补上（真结局在它之后很久）。同时发现 `reset` 没有清会话里的故事模式标志：`InFlashback` 从之前中断的回忆一直留着。冷启动的 `SessionState`（RoomLogic.lua:109）没有它们，`reset` 现在清 `InFlashback`、`InDreamSequence`（`tools/dual/reset.lua`，`tests/dual_reset.lua` 锁定），不动 H2T 自己的 `MapLoads`。

第 3 次通过时，最后一项“每个窗口的滚动跑完”读到的是上一轮留下的 `storyCreditsLast`（访客回到十字路口本地模式后本房的记录仍是当前记录）；已改为按 C1 的房间实例读本房的记录（当前或最后一条）。本轮的真实证据是 `credits=done` 条件本身：两窗口本房 `local=ended 694/694`。
