# 私聊本地化（D075）设计说明（第二段，待 lead 审，未实现）

依据：D068–D075（个人行为本地跑、只同步数据；计算图 1/2/3 类；可串行化；可达/可见；串流 + 提交标记），D064（送礼好感每席）、D066（主线对话集合）。原版出处：Steam v1.143476 `Content/Scripts`。

## 1. 一条规则

原版 `PlayTextLines(source, textLines)` 被调用时，按“谁触发、是不是主线”分三路：

| 路 | 条件 | 谁执行对白 | 谁看 | 记录写到 |
| --- | --- | --- | --- | --- |
| **本地** | 非主线，由某席自己的动作触发（`UseNPC`、拾取 `UseLoot` 等，席位上下文里的调用） | 该席访客进程里的原版 `PlayTextLines` | 只有该席 | 该席个人分区（本地写，增量上报） |
| **共享**（保留） | 主线对白 / 主线送礼（`mainline_choices.lua`，D066/D064 补充），以及非席位动作触发的对白（房间事件、Boss 开场、过场，D047-3） | 权威 | 全员（快照画，现有 `DialogueView` 共享模式） | 主线句：世界一份；非主线句：每个在线席的个人分区各写一份（每人都听过） |
| **集合**（保留） | 共享路中由 NPC 使用发起的主线对话 | 先集合（talking/far/ok/offline），再走共享 | 同上 | 同上 |

## 2. 两种场景

**战斗房（木偶模式）**：NPC 是权威的单位，访客只有它的木偶。
1. 席 2 按使用 → 现有 `Game:SeatUse` → 权威在席 2 上下文跑原版 `UseNPC`：前置检查读的是活的房间实体（`RequiresRoomCleared`、`RequiredKillEnemies`、挡交互的敌人、搭档 NPC，InteractLogic.lua:61–134），只有权威有；选句 `CheckAvailableTextLines` 在席 2 上下文读席 2 的个人分区（perseat 的随席交换）。
2. 走到 `PlayTextLines` 时权威不播：发 `talkLocal {call, seat, textLines, source=<NPC 对象 id>, args}` 给席 2，自己的线程 `waitUntil("talkDone#"..call)` 挂起（唯一事件名，不碰原版全局）。席 2 的英雄在权威上按原版同样的标记处理：`UntargetableFlags.PlayTextLines`、`SetPlayerInvulnerable`（NarrativeLogic.lua:218–219），输入中性（`SeatInputBlock(2).reasons.talk`）。
3. 席 2 访客：说话源 = 该 NPC 的木偶（`source.ObjectId` 换成木偶 id，其余字段取原版 NPC 数据与变体），在本地任务里调原版 `PlayTextLines`。本地原版照常：本窗口的对话框、选项（自己选）、冻结本地英雄、写 `TextLinesRecord`/`CurrentRun.TextLinesRecord`/`TextLinesChoiceRecord`/`SpeechRecord`/`PlayedRandomTextLines` 等。
4. 句中函数（`PreLineFunctionName`、`PostLineFunctionName`、`EndFunctionName`、选项分支，共 191 个函数名）按生成表分类：**L** 只演出或只写个人分区 → 本地执行；**A** 写房间/英雄/世界（`NPCRewardDrop` 生成掉落、`*BenefitChoice` 给英雄加特性、`HeraclesExit` 等 NPC 离场）→ 本地不执行，发 `talkEffect {call, line, fn}`；权威按原版数据核对该函数确实属于这句（不信任访客传的参数），在席 2 上下文用权威的 NPC 表执行。结果经快照回到所有窗口。
5. 结束：席 2 发个人增量（§4）与 `talkDone {call, v}`；权威确认版本 v 已应用后唤醒 `UseNPC` 线程，继续原版后半段（`CheckAvailableTextLines`、`UseNPCPostTextLines`、图鉴、`SetAvailableUseText`）。两席同时私聊就是两个挂起的线程，互不相干。

**十字路口（本地模式，hub 任务的 D068 方案）**：NPC 是访客自己图里的原版单位，`UseNPC` 整个在本地跑，无需往返。A 类函数在这里按 D070 归类：可交换的世界写（`Flags` 置真、集合并、计数）作为 2 类合并上报；不可交换的（一次性世界物件、地块）走 hub-local §1.3 的申请/提交。主线句不在本地播：本地门禁拦下，发 `hubSync start kind=dialog`，进入集合 → 权威共享播放（复用本任务的集合与共享代码）。

## 3. 门禁放行清单（访客）

- 只在 `talkLocal` 任务（或 hub 本地模式）内放行：`PlayTextLines`、`PlayTextLine`（从 `Gate.REJECT` 移出，改为“任务内放行、任务外照拒并计数”）；对白界面与选项界面本来不拦。
- 任务内照拦：`Gate.PERSIST`、`Gate.PLATFORM`、`Gate.LOCAL_SPAWN`（掉落只能来自权威）、`Gate.REJECT` 其余项、`Gate.INTERACT`；A 类函数换成 `talkEffect` 转发。
- 主线句（`TalkMainlineDialogue` 同一张表）在本地 `PlayTextLines` 入口拦下转同步点。
- 计数读回：`gate talkLocal=<放行次数> talkEffect=<转发次数> refusedOutside=<任务外被拒>`。

## 4. 增量上报格式（对齐 perseat `gameplay/seat_state.lua`）

- 访客持有本席个人分区的已确认版本 `v0`（来自权威下行）。对话结束时 `ops = SeatState.diff(已确认副本, SeatState.extract(GameState, CurrentRun) 的个人部分)`，`SeatState.chunk(ops, {version=v0+1, base=v0, maxBytes=4096})` 分片发 `seatDelta {seat, v, base, i, n, ops}`，再发提交标记 `seatCommit {seat, v, base, digest}`（`SeatState.commit`）。
- 权威：`assemble` → 每条路径 `SeatState.classify` 必须是个人（世界路径整条拒收并计数，说明本地误写了世界）→ 应用到该席副本 → `verify` 摘要 → 回 `seatAck {seat, v}`。单写者，不会冲突；`base` 不等于权威当前版本时回 `seatAck {v=当前, resend=true}`，访客从那个版本重算。
- 世界合并（只在 hub 本地模式出现）：`worldMerge {seat, worldV, ops}`，每条带分区表里的合并算子（sum/union/max/once），权威按算子归约；exclusive 不允许出现在这里（必须先申请）。
- 前置：访客本地 `GameState`/`CurrentRun` = `SeatState.compose(世界, 本席个人)` + 本夜，由 perseat/hub 的下行串流（D074 版本 + 提交标记）提供，战斗房同样需要（私聊的选项条件、`PlayOnce` 判定读它）。**请 lead 定由谁实现这条下行镜像**：perseat 未合入前，dialog 可先按同一 API 做最小版（进房时整份 + 之后差分），hub 复用。

## 5. 权威侧删 / 留

- **删**（D050）：`authority/dialogue.lua` 的每席会话表（`sessions[seat]`、`take` 每席待送、`view` 多条）→ 一个共享会话；`hack/dialogue.lua` 的 `waitUntil` 事件按席改名、`talkCo` 协程表、`PlayingTextLines` 按席、`AutoAdvanceNarration` 按席、引擎冻结/输入阻断跳过（共享模式本来全员阻断）；`DialogueView` 的 own/other 模式（访客本地对话由原版自己画）；并发对话的离线/实机测试；`talkseat`/`talkline <席>` 等待项。
- **留**：共享模式（发起者推进、全员画、全员阻断）、集合（含取消、恢复 NPC 句子、离线不等）、主线投票 D057、主线清单与静态检查 `choice_gates.py`、主线事件账本与上线补写、`SeatInputBlock` 的 talk 原因（共享 = 全员；本地私聊 = 该席，由访客 `talkLocal` 状态驱动）、CLI `trio talk use|advance|vote|cancel|status`、测试包 `npc queue|spawn|bring|list`、`talk mainline`、`trio teleport`。
- **新**：`talkLocal`/`talkEffect`/`talkDone` 三条消息与校验；A/L 函数分类表 `src/gameplay/talk_effects.lua`（`tools/research/talk_effects.py` 静态列出 191 个函数名，`tests/lib/rw_trace.lua` 在原版脚本上逐个跑出写集定类，`--check` 防漂移）。

## 6. 验收（正交，一个动作一组读回，录像中文）

- 战斗房私聊：前态 CLI 刷 Nemesis、`npc queue <id> <句> 2`；动作 `trio talk 2 use <id>`；读回：权威 `PlayTextLines` 未执行、`talkLocal call=1 seat=2 name=<句>`；访客 2 本地原版播放（门禁 `talkLocal=1`），访客 1 无对话、可移动；席 2 英雄在权威上无敌/不可选中；结束后权威上席 2 个人分区 `TextLinesRecord.<句>` 为真、席 1 的没有、世界分区不变；`seatAck v` 前进 1。
- 选项 + A 类：动作 `trio talk 2 choose 1`（访客 2 本地选）；读回 `TextLinesChoiceRecord` 只在席 2，`talkEffect NPCRewardDrop` 权威执行一次、掉落在快照里出现一次。
- 并发：两席各自私聊（两个挂起线程），各自读回只改自己分区。
- 共享与集合：沿用第一段的 vote/gather 两段（主线标记前态），读回不变。
- 十字路口：等 hub 本地模式落地后，同样三组（私聊本地、2 类合并、主线转同步点）。

## 7. 需要 lead 定

1. 访客本地状态镜像（§4 前置）的归属：perseat、hub 还是 dialog 先做最小版。
2. 战斗房里会让 NPC 离场的 A 类函数（`HeraclesExit` 等）：每个在线席都私聊过（或出门）才离场，还是第一个说完的人就离场。建议前者（与 D062 每席奖励一致：每席都有机会拿自己的选项奖励）。
3. 非主线的共享对白（Boss 开场、房间事件）记录写入每个在线席的个人分区——确认。
