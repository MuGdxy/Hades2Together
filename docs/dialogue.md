# NPC 对话：各自进行、主线对白集合、主线选择投票（D056/D057/D063/D064/D065/D066，M0 G7）

NPC 对话在权威上照原版运行，在**交互者自己的席位上下文**里；它的状态（交互者、正在显示哪一行、等什么输入、选项、主线投票）进 snap2，交互者的访客窗口用原版对话界面的同样组件画出这一行（D041：界面是状态）。各席各自对话、互不阻断（D063）。访客不跑原版叙事，不写 `TextLinesRecord`（D040）。

## 规则

| 情形 | 规则 | 依据 |
| --- | --- | --- |
| NPC 对话的发起 | 席位的 Use（`Game:SeatUse`，P3）在**该席的席位上下文**里跑原版 `OnUsed` → `UseNPC`：对话的英雄（原版 `CurrentRun.Hero`：无敌、朝向、`UsePlayerSource` 台词）就是交互者的英雄；对白资格（`IsTextLineEligible`）也在交互者上下文里求值，以后送礼记录换成每席时自然按交互者判定 | D047、D063、D064 |
| 各自进行 | 每席一个对话会话；对话只在交互者自己的窗口显示，只阻断交互者本席（`SeatInputBlock` 原因 `talk` 只作用于交互者）；其他席不被拉去看、照常行动；多席可同时各自对话（不同 NPC，或同一 NPC 先后） | D063 |
| 记录 | 对话记录世界一份：原版 `TextLinesRecord` 照写，一句只播一次，谁先交互谁听到 | D063-4 |
| 无选项的一行 | 交互者推进；交互者离线时由代表席（最低在线席）推进，免得卡住 | D063、D057-1 |
| 有选项的一行 | **交互者自选**；只有“主线选择”走 D057 投票。主线选择 = 该选择结果（`TextLinesChoiceRecord[句]`）被 M0 主线骨架里的条目读取，由静态检查 `tools/research/choice_gates.py` 得出（`docs/research/dialogue-choice-gates.md`、`src/gameplay/mainline_choices.lua`）。现在的结果：原版带选项的 11 句全是亲密事件（Eris、Icarus、Moros、Nemesis 的 `*BecomingCloser*`），**没有一句是主线**；投票机制用测试前态 `trio talk mainline <句> on` 验证 | D063-3 |
| 主线投票（D057） | 所有在线席都能看到选项与投票行；计时与跨图投票同一配置 `config.exitVoteSeconds`（默认 30 s，trio 服务器包 1 s）；全部在线席都投了 → 立即按多数；到点 → 按已投的票多数；平票 → 交互者的票（没投或不在平票项里 → 代表席的票 → 编号最小的平票项）；到点一票都没有 → 之后只等交互者一票（交互者离线 → 代表席）；离线席不参与 | D057，lead 2026-12-02 |
| 共享对话（团队事件） | `Game:RunSharedDialogue(席, fn, ...)` 里由该席开始的对话是共享的：所有席都画、所有席被阻断、只有发起者推进与选择（主线选择仍投票）。供 perseat 的主线送礼（D064：每席各扣礼物、发起者触发、全队一起看、记录写入每一席）；剧情过场（D047-3）不在本任务 | D064 |
| 主线对白（D066） | 主线对白 = 静态检查得出的 M0 读其 `TextLinesRecord` 的对白（现 43 句）与 M0 用到的送礼档，或测试前态 `trio talk mainline <句> on`。由某席对 NPC 的 Use 发起时**先集合**：原版 `PlayTextLines` 入口处，交互者的原版任务原地等待（原版 `wait`）；每步按席重算原因：`talking`（该席正在自己的对话里）、`far`（该席英雄不在该 NPC 的原版交互距离内，`Game:SeatInUseReach`，p5use 合入后用它的）、`ok`、`offline`（离线不计、不阻塞）；全部在线席 `ok` → 按共享对话播放（全队看、交互者推进、选项投票）。交互者可取消（`trio talk <席> cancel`），原版不播，下一步用原版 `SetNextInteractLines` 把这句放回该 NPC。同一时间只有一个集合。boss 前后、拾取等不是 NPC Use 发起的剧情句是过场（D047-3），不在此列 | D066 |
| 集合提示（D066） | 交互者窗口：“需要等待所有在线的人集合”，每个还差的席一行（“席名：对话中”/“席名：太远”）；其他席窗口：“<交互者> 在等待集合，请前往 <NPC>”。文案键 `talk.gather.initiator.title/.talking/.far`、`talk.gather.other`（lang 表） | D066 |
| 离线后补主线状态（D066） | 每次主线对白记一条台账：对白、交互者、在线席、离线席、写下的记录、其中随席的部分（`mainline_choices.lua` 的 `perSeat`：送礼档的 `TextLinesRecord`、`GiftRecord`、`GiftTextLinesOrderRecord`；主线对白只写世界记录）。离线席重新上线时 `Game:TalkMainlineCatchUp(席)` 把它错过的每条交给 perseat 的 `Game:TalkMainlinePerSeatWrite(席, 事件)` 补写一次，**不扣资源** | D066 |
| 文本 | 快照只带键：`textLines` 名、行的帮助文本键（cue 去 `/VO/`）、说话者名、头像与框动画名、选项 `ChoiceText` 键；访客用原版 `CreateTextBox Text=键` 按本窗口语言本地化。原版行没有帮助文本 id 时（`HasDisplayName` 为假，原版单机也直接显示原文）才带 `raw`。H2T 自有文案（投票行、提示、按钮、窗口标题 `talk.window`、席名缺省 `seat.label`）只按键取 `src/ui/strings.lua`（`ui/text.lua` 的 `Text.get`，本窗口语言）；选项按钮的原版 `ChoiceText` 键用 `Text.stock` 本地化 | D065 |
| 原版“自动推进对白”设置 | 有玩家服务器时，权威窗口自己的 `AutoAdvanceNarration` 设置不推进对白（实机 run 2：服务器 profile 开着它，语音一结束就跳句）；脚本标了 `AutoAdvance` 的行照原版等语音后只推进该席。计数 `autoSkipped` | D057-1，NarrativeLogic.lua:977-978、1103 |
| choose 与 vote | 同义：交互者的选择，或主线投票中本席的一票 | — |

## 原版是单人写的：哪些全局按席隔离

原版叙事假设只有一个玩家。权威上同时有多段对话时，下列全局经包装注册表（`hack/hooks.lua`，owner `talk`）按席处理；没有玩家服务器（原版单机）时全部直通：

| 原版全局 | 问题 | 处理 |
| --- | --- | --- |
| `PlayingTextLines`（NarrativeLogic.lua:3/243/302） | 别席在对话时，新对话会被排进 `QueuedTextLines`（227-230），在别人的对话之后、用别人的说话者播放 | 交互者开始自己的对话时把它清为 false 再调原版；之后维持为“有席在对话”（每步检查） |
| `waitUntil("NarrativeLineNextInput"/"NarrativeLineChoiceInput")`（985-991） | 全局事件名：推进一席会唤醒所有席的等待行 | 在对话任务里等待时改名为 `<事件>#<席>`；交付只通知该席（`NotifyResultsTable` 仍按原名写入所选组件 id，唤醒是同步的） |
| `AddInputBlock`/`RemoveInputBlock("PlayTextLines")`（216、989/1005、299）、`FreezePlayerUnit`/`UnfreezePlayerUnit("PlayTextLines")`（217、300） | 引擎级：锁的是引擎唯一玩家的输入与操作，席 2 对话时会把席 1 一起锁住 | 有玩家服务器时不执行；交互者由 `SeatInputBlock(talk)` 只锁本席（计数 `engineBlockSkipped`） |
| `AutoAdvanceNarration`（1103） | 权威窗口的玩家设置 | 见规则表 |
| `ActiveScreens.Dialog`（`OnScreenOpened`） | 单键：两段对话同时开时互相覆盖 | **未处理**：只影响无人看的权威窗口（风险，见报告） |

## 原版依据（Steam v1.143476 `Content/Scripts`）

- `PlayTextLines(source, textLines, args)` NarrativeLogic.lua:190：排队 227-230；`HideCombatUI`/`AddInputBlock`/`FreezePlayerUnit`/`UntargetableFlags`/`SetPlayerInvulnerable`（215-219）作用于 `CurrentRun.Hero` 或引擎；`PlayingTextLines = true`（243）…`false`（302）。
- `PlayTextLine` :350 写 `GameState`/`CurrentRun.TextLinesRecord`（356-357）、Hub 或房间记录（358-362），逐行调用全局 `DisplayTextLine`（507）。
- `DisplayTextLine(screen, source, line, parentLine, nextLine, args)` :652：说话者（685）、头像（700）、文本键（659-673）、对话框/旁白框（801-868）、选项按钮（`screen.ChoiceIds`，949-965）。无选项时等 `NarrativeLineNextInput`（985-987）；有选项时等 `NarrativeLineChoiceInput`，从 `NotifyResultsTable` 取按下的组件 id（989-1006），写 `TextLinesChoiceRecord`（1001-1002），再在同一个 `DisplayTextLine` 里播放所选分支（1069-1072）。
- `UseNPC(npc, args, user)` InteractLogic.lua:61；引擎的 `OnUsed` 处理器 :303-353。NPC 的 `OnUsedFunctionName = "UseNPC"`（NPCData.lua `NPC_Neutral`）。
- `IsTextLineEligible` NarrativeLogic.lua:132、`SetNextInteractLines` RoomLogic.lua:3650、`SetAvailableUseText` :3640（`npc queue`）。

## 实现

| 文件 | 内容 |
| --- | --- |
| `src/authority/dialogue.lua` | 纯状态机，每席一个会话：`start`/`finish`（一次 `PlayTextLines`，可标 shared）、`showLine`/`lineDone`（一次 `DisplayTextLine`；分支行从选项行里面显示时，选项行即结束；主线选择带投票）、`advance`、`vote`（交互者自选或主线投票）、`update`、`take`/`delivered`（把决定交给该席的原版等待者一次）、`view`（snap2 `room.dlg` 列表）、`lines`。 |
| `src/hack/dialogue.lua` | Game 部件：`TalkHooks`（上表的钩子）、`TalkTaskSeat`（当前对话任务属于哪一席）、`RunSharedDialogue`、`TalkMainline`（静态清单 + 测试标记）、`Talk(席, op, k, 来源)` 唯一入口（访客 `talk` 消息、控制队列）、`DeliverTalk`（该席的原版行确实在等 `<事件>#<席>` 才通知）、`TalkBlocks`（交互者本席；共享对话时所有席）、`TalkView`、`TalkNpc` → `UseNpc`（原版 `OnUsed` 的 NPC 部分，在该席上下文里用原版 `thread` 跑）、`TalkCommand`、`TalkLines`。 |
| `src/gameplay/mainline_choices.lua` | 静态检查生成的主线选择清单（现为空）与 M0 用到的送礼档位及前置档。 |
| `src/hack/reward.lua` | P3 的 `Game:SeatUse(席[, 目标])`：Use 在触及范围内取最近的奖励、出口门或 NPC；NPC 交给 `UseNpc`。p5use 合入时收敛到它的 `RunStockUse`/`UseTarget`。 |
| `src/hack/input_route.lua` | 每席唯一的输入阻断状态 `Game:SeatInputBlock(席)` → `{ reasons = { talk = true, … } }` 或 nil（p5use 的过场冻结合并时作为 `cutscene` 接入）；`SubmitInput` 只查它；状态行 `seatInputBlock 2:talk neutralInputs=N`。 |
| `src/hack/world_view.lua` | snap2 `room.dlg`、`hud[席].blk`。 |
| `src/authority/server.lua`、`src/client/connection.lua` | 访客消息 `talk`（白名单 `choice`），`Client:talk(op, k)`。 |
| `src/client/dialogue_view.lua` | 访客窗口：`pick` 选本窗口画哪一段（自己的；否则共享的；否则别席正在进行的主线投票），原版对话界面同样的组件与位置；ImGui 按钮（交互者的 Continue 与选项；主线投票时所有席的选项）调 `Client:talk`；H2T 文案 `DialogueView.text(键)`；读回 `talkView`/`talkViewPart`。 |
| `src/client/view.lua`、`own_seat.lua` | 每帧按最新快照的 `room.dlg` 更新；`hud.blk` 时本席暂停（`pausedBy=blocked`）。 |
| `src/hack/guest_gate.lua` | `PlayTextLines`、`PlayTextLine` 进 `Gate.REJECT`。 |
| `tools/testpkg/npc.lua` | 测试包前态：`npc queue <NPC|id> <TextLines> [席]`（原版资格判定，在该席上下文）、`npc spawn <NPC> [席] [变体]`、`npc bring`、`npc list`（含 NPC 掉落读回）、`mainline <句> on|off|clear`。 |
| `tools/research/choice_gates.py` | 主线选择与送礼档位的静态检查，产出上面两份文件；`tests/test_choice_gates.py`。 |

## 协议

- 访客 → 权威：`{ t = "talk", op = "advance" | "vote", k = <1..8>? }`；席位由连接决定。`advance` 推进本席对话的当前行；`vote k`：本席对话的选项（交互者自选），或正在进行的主线投票（先本席的，再编号最小的交互者的）。
- snap2 `room.dlg`：列表，每个正在对话的席一项（按席号）；没有对话时省略。

| 字段 | 含义 |
| --- | --- |
| `id` | 对话序号（权威会话内递增） |
| `name` | 原版 `textLines.Name` |
| `by` | 交互者席位 |
| `sh` | 共享对话（D064）时为 true |
| `src` | 说话单位的原版名（可省） |
| `n` | 本对话的第几行（0 = 还没显示第一行） |
| `sp`、`key`、`raw`、`pt`、`box`、`nar` | 说话者名、帮助文本键或（无键时）原文、头像动画、框动画、旁白框 |
| `wait` | `advance`、`choice`、`none`（自动） |
| `ch` | 选项的原版 `ChoiceText` 键（只在 `choice`，1–8 项） |
| `vote` | 只在主线选择：`left`、`votes`（每席 `k`/`0` 未投/`-1` 离线）、`res`、`dec`（到点无人投后由哪一席决定） |

- `hud[席].blk`：`Game:SeatInputBlock(席)` 的原因列表（对话中含 `talk`；原版封锁 `stock:<名>`，P7）。
- snap2 `room.gat`（D066，集合中才有）：`{ id, by = 交互者, npc = NPC 原版名, name = textLines 名, wait = 每席 ok|talking|far|offline }`（`Messages.validGather`）。
- 访客 → 权威 `talk` 的 `op` 另有 `cancel`：交互者取消自己的集合。

## CLI

```powershell
.\tools\h2t.ps1 trio npc spawn NPC_Nemesis_01 2 NemesisRandomEvent   # 前态：放在席 2 英雄旁，可选原版变体；回读 id
.\tools\h2t.ps1 trio npc queue <id|NPC> NemesisFirstMeeting 2         # 前态：席 2 上下文里原版 IsTextLineEligible 通过才 SetNextInteractLines
.\tools\h2t.ps1 trio talk mainline NemesisBecomingCloserGetFreeItem01 on   # 前态（测试包）：把这句的选项当主线选择
.\tools\h2t.ps1 trio talk 2 use [NPC名|id]          # 动作：席 2 的 Use（Game:SeatUse）
.\tools\h2t.ps1 trio talk 2 advance                 # 经席 2 访客 Client:talk；返回权威 talkRequest（被拒时退出码 1）
.\tools\h2t.ps1 trio talk 2 choose 1                # = vote
.\tools\h2t.ps1 trio talk status
.\tools\h2t.ps1 trio wait talk=idle|playing|advance|choice|decided    # 任一席
.\tools\h2t.ps1 trio wait talkseat 2 choice         # 席 2 自己的对话
.\tools\h2t.ps1 trio wait talkline 2 3              # 席 2 的对话到第 3 行
.\tools\h2t.ps1 trio wait talkview 1 2              # 访客 1 的窗口画出第 2 行
.\tools\h2t.ps1 trio wait talkgather talking        # D066 集合状态：none|waiting|talking|far
.\tools\h2t.ps1 trio talk 1 cancel                  # 交互者取消集合
```

控制台（权威 `commands.txt`）：`talk use|advance|vote|choose <席> …`（名单里的任何席，与该席客户端消息同一个 `Game:Talk`）、`talk status`；测试包 `npc …`、`mainline …`。

## 读回

权威 `status.txt`（每个有会话的席各自几行）：

```
talk phase=playing seats=1,2 serial=3 lines=4 counts=advanced:1,chosen:1,decided:1,deliveredAdvance:1,engineBlockSkipped:6,started:3
talkCurrent seat=2 id=3 name=NemesisFirstMeeting source=NPC_Nemesis_01 n=1 shared=false startTick=...
talkLine seat=2 n=1 wait=advance speaker=NPC_Nemesis_01 key=Nemesis_0002 portrait=... narration=false choices=none mainline=false advanced=none left=none votes=none result=none reason=none waitTalker=false shownTick=...
talkLast seat=1 id=2 name=NemesisAboutWaiting01 lines=2 startTick=... endTick=... elapsed=...
talkLastLine seat=2 n=2 wait=choice key=Choice_NemesisBecomingCloser01 mainline=false advanced=none advancedTick=none result=1 reason=talker_choice deliveredTick=... doneTick=...
talkRequest seat=1 n=1 op=vote k=2 source=guest status=rejected why=seat_1_has_no_choice_to_make tick=...
talkStock playing=true hooks=11111 blockedInputs=128 waits=1:next,2:next
seatInputBlock 1:talk,2:talk neutralInputs=128
talkGather active=true id=4 by=1 npc=NPC_Nemesis_01 name=NemesisFirstMeeting wait=1:ok,2:talking,3:offline,4:offline result=none startTick=... doneTick=none
talkMainline id=1 name=NemesisFirstMeeting kind=dialogue talker=1 present=1,2 absent=none records=TextLinesRecord.NemesisFirstMeeting perSeat=none applied=none
```

访客另有 `talkGatherView shown= id= by= npc= name= wait= texts=`（集合提示的文字）。

访客 `view-status.txt`：`talkSent ...`；`talkView shown= mode=own|vote|shared talkers=1,2 id= n= name= by= wait= key= ...`；`talkViewPart key=... exists= text=`。

## 离线测试

- `texlua tests/dialogue.lua`：状态机（每席会话、两席同时、交互者推进、交互者自选、主线投票的多数/平票/到点/到点无票/离线、共享对话）、协议（`room.dlg` 列表、`sh`、`hud.blk`、编解码、白名单）、权威经网络的路径（席 2 对话时席 1 不被阻断且看不到、两席同时各自推进、非主线选择交互者自选且席 1 被拒、测试标记的主线投票四种结果、交付等原版监听、共享对话、控制台）、访客 `pick` 与按钮、`Client:talk`、本席暂停、门禁拒绝原版叙事。
- `texlua tests/dialogue_stock.lua <Content/Scripts>`：已安装原版 `Main.lua`/`NarrativeLogic.lua`/`InteractLogic.lua`/`RoomLogic.lua` 不改动地运行：`npc queue` 由原版资格判定（`PlayOnce` 播过后被拒）；席 2 的对话在席 2 上下文（原版 `UntargetableFlags.PlayTextLines` 在席 2 英雄上设与清，跨等待保持）；引擎级输入阻断与冻结不执行；席 1、席 2 同时各自对话，等待事件按席改名、各自推进互不影响、不被排队；交互者自选；测试标记的主线投票经原版 `NotifyResultsTable`；分支只运行一次。
- 同上 `tests/dialogue.lua` 另有 D066：主线对白先集合（席 1 对话中 → `talking`；结束但远 → `far`；走近 → 共享播放、两席阻断）、只有交互者能取消且这句放回 NPC、席 2 离线时不等它、上线后台账交给补写一次且资源不变、分角色的集合提示文字；`tests/dialogue_stock.lua` 在原版调度器上集合等待（原版 `wait`）后共享播放、仍在交互者上下文。
- `python -m pytest tests/test_choice_gates.py`：11 句带选项对白、0 句主线选择、M0 送礼档位与前置档、主线对白清单、生成文件是最新的。
