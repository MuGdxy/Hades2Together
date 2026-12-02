# 对话作为状态、发起者推进与选项投票（D056/D057，M0 G7）

对话在权威上照原版运行一次；它的状态（谁发起、正在显示哪一行、等什么输入、选项与投票）进 snap2，每个访客窗口用原版对话界面的同样组件画出同一行（D041：界面是状态）。访客不跑原版叙事，不写 `TextLinesRecord`（D040）。

## 规则

| 情形 | 规则 | 依据 |
| --- | --- | --- |
| NPC 对话的发起 | 席位的 Use（`Game:SeatUse`，P3）在**该席的席位上下文**里跑原版 `OnUsed` → `UseNPC`：对话的英雄（原版 `CurrentRun.Hero`：冻结、无敌、朝向、`UsePlayerSource` 台词）就是发起席的英雄，发起者是该席 | D047-3（过场主角 = 发起者）、D057 |
| 其他来源的对话（房间事件、死亡演出） | 发起者 = 原版开始播放时任务所在的席（`SeatOfHero(CurrentRun.Hero)`；没有则代表席 `RepresentativeSeat`，再没有则最低在线席）；死亡演出的主角是最后倒下的席（D061-3，属 down 任务） | D049、D061-3 |
| 无选项的一行 | **只有发起者能推进**，其他席看；发起者离线时由代表席（最低在线席）推进 | D057-1 |
| 有选项的一行 | **一律投票**。选项的结果写进全队共享的世界状态（`GameState.TextLinesChoiceRecord`，以及 D057-3 中好感/亲密事件属于世界），所以不区分“是否主线”。原版里带 `Choices` 的对白只有 11 句，全是亲密事件（Eris、Icarus、Moros、Nemesis 的 `*BecomingCloser*`，选项 Accept/Decline） | D056、D057，lead 2026-12-02 |
| 投票计时 | 与跨图投票同一配置 `config.exitVoteSeconds`（默认 30 s，trio 服务器包 1 s），权威墙钟 | D057 |
| 全部在线席都投了 | 立即按多数 | D057 |
| 到点 | 按已投的票多数 | D057 |
| 平票 | 发起者的票；发起者没投或不在平票项里 → 代表席的票；再没有 → 编号最小的平票项 | D057 |
| 到点一票都没有 | “取发起者”：之后只等发起者一票，它投哪项就是哪项（和原版单人对话等待玩家一致）；其他席此时的票被拒绝；发起者离线 → 代表席决定 | D057，lead 2026-12-02 |
| 离线席位 | 不参与；掉线席的票清除，重连后是“未投” | D022 |
| 对话中的输入 | 对话进行时所有席的输入在权威上是中性的（不动、不出招，原版对它唯一的玩家同样 `AddInputBlock("PlayTextLines")`），snap2 `hud[席].blk = true`，访客本地英雄停在权威位置（审计 B #5） | D056、审计 B #5 |
| choose 与 vote | 同义，都是本席投票 | — |
| 原版“自动推进对白”设置 | 有玩家服务器时，权威窗口自己的 `AutoAdvanceNarration` 设置不推进对白（它不是任何席的选择；实机 run 2 服务器 profile 开着它，第 1 行语音一结束就自己跳过）；脚本标了 `AutoAdvance` 的行照原版自动推进。计数 `talk counts=autoSkipped:n` | D057-1，NarrativeLogic.lua:977-978、1103 |

## 原版依据（Steam v1.143476 `Content/Scripts`）

- `PlayTextLines(source, textLines, args)` NarrativeLogic.lua:190：`PlayingTextLines = true`（243）…`false`（302）；`AddInputBlock`/`FreezePlayerUnit`/`SetPlayerInvulnerable` 作用于 `CurrentRun.Hero`（216-219）。
- `PlayTextLine` :350 写 `GameState`/`CurrentRun.TextLinesRecord`（356-357）、Hub 或房间记录（358-362），逐行调用全局 `DisplayTextLine`（507）。
- `DisplayTextLine(screen, source, line, parentLine, nextLine, args)` :652：说话者（685）、头像（700）、文本键（cue 去掉 `/VO/`，`HasDisplayName` 不成立时用原文，659-673）、对话框/旁白框（801-868）、选项按钮（`screen.ChoiceIds`，949-965）。无选项时等 `NarrativeLineNextInput`（985-987，原版 `AutoAdvanceNarration` 用 `notifyExistingWaiters` 推进）；有选项时等 `NarrativeLineChoiceInput`，从 `NotifyResultsTable` 取按下的组件 id（989-1006），写 `TextLinesChoiceRecord`，再在同一个 `DisplayTextLine` 里播放所选分支（1069-1072）。
- `UseNPC(npc, args, user)` InteractLogic.lua:61；引擎的 `OnUsed` 处理器 :303-353（`RecordUse`、`OnUseEvents`、`OnUsedGameStateRequirements`、`OnUsedFunctionName`）。NPC 的 `OnUsedFunctionName = "UseNPC"`（NPCData.lua `NPC_Neutral`）。
- `IsTextLineEligible` NarrativeLogic.lua:132、`SetNextInteractLines` RoomLogic.lua:3650、`SetAvailableUseText` :3640（`npc queue`）。

## 实现

| 文件 | 内容 |
| --- | --- |
| `src/authority/dialogue.lua` | 纯状态机：`start`/`finish`（一次 `PlayTextLines`）、`showLine`/`lineDone`（一次 `DisplayTextLine`；分支行从选项行里面显示时（NarrativeLogic.lua:1072），选项行即结束）、`advance`、`vote`、`update`（每步：在线席、时钟）、`take`/`delivered`（把决定交给原版等待者一次）、`view`（snap2 `room.dlg`）、`lines`。 |
| `src/hack/dialogue.lua` | Game 部件：经包装注册表（`hack/hooks.lua`，owner `talk`，`Game:TalkHooks`）钩住原版 `PlayTextLines`、`DisplayTextLine`（只记录，原样调用下一层）；`Game:Talk(席, op, k, 来源)` 是唯一入口（访客 `talk` 消息、控制队列）；`DeliverTalk`：原版行确实在等（`HasWaitUntil`）才通知——推进 `notifyExistingWaiters("NarrativeLineNextInput")`，选项先写 `NotifyResultsTable.NarrativeLineChoiceInput = screen.ChoiceIds[k]`；`TalkAutoAdvance`（包装原版 `AutoAdvanceNarration`，见规则表）；`TalkBlocks`/`TalkView`；`TalkNpc`（触及范围：NPC 的 `InteractDistance`，否则 200）→ `UseNpc`（原版 `OnUsed` 的 NPC 部分，在该席上下文里用原版 `thread` 跑）；`TalkCommand`、`TalkLines`。 |
| `src/hack/reward.lua` | P3 的 `Game:SeatUse(席[, 目标])`：席位的 Use 在触及范围内取最近的奖励、出口门或 NPC；NPC 交给 `UseNpc`；CLI 给出目标时只用那个 NPC。 |
| `src/hack/world_view.lua` | snap2 `room.dlg`、`hud[席].blk`。 |
| `src/hack/input_route.lua` | 每席唯一的输入阻断状态 `Game:SeatInputBlock(席)` → `{ reasons = { talk = true, … } }` 或 nil（对话给出 `talk`；p5use 的过场冻结合并时作为 `cutscene` 接入）；`SubmitInput` 只查它，阻断时提交中性输入；状态行 `seatInputBlock 1:talk,2:talk neutralInputs=N`。 |
| `src/authority/server.lua` | 访客消息 `talk` 入队，下一步以连接的席位调 `Game:Talk`；拒绝回 `error "talk <op>: <原因>"`。 |
| `src/client/connection.lua` | 发送白名单 `talk = "choice"`；`Client:talk(op, k)`；`view.talk`。 |
| `src/client/dialogue_view.lua` | 访客窗口：原版对话界面同样的组件与位置（头像、对话框或旁白框、说话者名牌、文本、选项、投票行），角色包按 `Portrait_<名>_` 加载；ImGui 按钮（发起者的 Continue、各选项）调 `Client:talk`；读回 `talkView`/`talkViewPart`。 |
| `src/client/view.lua`、`own_seat.lua` | 每帧按最新快照的 `room.dlg` 更新；`hud.blk` 时本席暂停（`pausedBy=blocked`）。 |
| `src/hack/guest_gate.lua` | `PlayTextLines`、`PlayTextLine` 进 `Gate.REJECT`：访客本地原版叙事一律拒绝并计数。 |
| `src/reload.lua` | 访客按钮（`public.talk`）。权威不坐人（D049），没有权威窗口按钮。 |
| `tools/testpkg/npc.lua` | 测试包前态：`npc queue|spawn|bring|list`。 |
| `tools/dual/guest-probe.lua` | 测试：访客 `talk.txt` → `Client:talk`，回 `talk-reply.txt`。 |

## 协议

- 访客 → 权威：`{ t = "talk", op = "advance" | "vote", k = <1..8>? }`；`k` 只和 `vote` 一起且必须有；席位由连接决定（`Messages.talk`/`validTalk`）。
- snap2 `room.dlg`（没有对话时省略）：

| 字段 | 含义 |
| --- | --- |
| `id` | 对话序号（权威会话内递增） |
| `name` | 原版 `textLines.Name` |
| `by` | 发起席 |
| `src` | 说话单位的原版名（可省） |
| `n` | 本对话的第几行（`DisplayTextLine` 次数；0 = 还没显示第一行） |
| `sp`、`key`、`raw`、`pt`、`box`、`nar` | 说话者名、文本键（原版帮助文本 id）或原文、头像动画、对话框动画、旁白框 |
| `wait` | `advance`（等发起者）、`choice`（投票）、`none`（自动） |
| `ch` | 选项的原版 `ChoiceText` 键（只在 `choice`，1–8 项） |
| `vote` | `left`（剩余秒，0.1 精度；访客以它为准往下数）、`votes`（长度 maxPlayers：`k` 已投、`0` 未投、`-1` 离线）、`res`（结果）、`dec`（到点无人投票后由哪一席决定） |

- `hud[席].blk = true`：权威阻断该席输入（`Game:SeatInputBlock`，对话中原因为 talk）。不阻断时省略。

## CLI

```powershell
.\tools\h2t.ps1 trio npc spawn NPC_Nemesis_01 2 NemesisRandomEvent   # 前态（测试包）：原版 SpawnUnit+SetupUnit，放在席 2 英雄旁；可选变体 = 原版 OverwriteSelf(NPCVariantData[变体])
.\tools\h2t.ps1 trio npc queue NPC_Arachne_01 ArachneFirstMeeting   # 前态：原版 IsTextLineEligible 通过才 SetNextInteractLines
.\tools\h2t.ps1 trio npc bring 2 NPC_Arachne_01          # 前态：席 2 英雄传到 NPC 旁
.\tools\h2t.ps1 trio npc list
.\tools\h2t.ps1 trio talk 2 use [NPC名|id]               # 动作：席 2 的 Use（Game:SeatUse），控制队列
.\tools\h2t.ps1 trio talk 2 advance                      # 经席 2 访客 Client:talk；返回权威 talkRequest（被拒时退出码 1）
.\tools\h2t.ps1 trio talk 1 vote 1                       # choose 同义
.\tools\h2t.ps1 trio talk status
.\tools\h2t.ps1 trio wait talk=advance|choice|decided|idle|playing
.\tools\h2t.ps1 trio wait talkline=2
.\tools\h2t.ps1 trio wait talkview 1 2                   # 访客 1 的窗口画出第 2 行
```

控制台（权威 `commands.txt`）：`talk use <席> [npc]`、`talk advance <席>`、`talk vote|choose <席> <k>`（名单里的任何席，与该席客户端的 `talk` 消息同一个 `Game:Talk`；不在名单回 `ERR ... is not in the roster`）、`talk status`。`trio talk <席> advance|vote` 走该席访客客户端（`Client:talk`），`trio talk <席> use` 走控制队列。

## 读回

权威 `status.txt`：

```
talk phase=playing serial=2 lines=3 counts=advanced:1,decided:1,deliveredAdvance:1,deliveredChoice:1,started:2,votes:2
talkCurrent id=2 name=NemesisBecomingCloserGetFreeItem01 initiator=2 source=NPC_Nemesis_01 n=3 startTick=...
talkLine n=3 wait=advance speaker=... key=MelinoeField_5334 portrait=... narration=false choices=none advanced=none left=none votes=none result=none reason=none waitInitiator=false shownTick=...
talkLast id=1 name=... initiator=2 lines=2 startTick=... endTick=... elapsed=...
talkLastLine n=2 wait=choice key=Choice_NemesisBecomingCloser01 advanced=none advancedTick=none result=1 reason=majority deliveredTick=... doneTick=...
talkRequest seat=1 n=2 op=advance k=none source=guest status=rejected why=only_the_initiator_(seat_2)_advances tick=...
talkUse seat=2 npc=NPC_Nemesis_01 id=... ok=true started=true tick=... error=none
talkStock playing=true hooks=true,true,true blockedInputs=... waitNext=... waitChoice=...
```

访客 `view-status.txt`：`talkSent n= op= k= ok= reason=`；`talkView shown= id= n= name= by= wait= key= speaker= portrait= narration= choices= votes= res= left= lines= created= destroyed= errors=`；每个组件一行 `talkViewPart key=<portrait|box|nameplate|choice1..|vote> id= exists= text=`。`ownSeat pausedBy=blocked` 表示本席因对话停住。

## 离线测试

- `texlua tests/dialogue.lua`：状态机（发起者推进、多数、平票、到点、到点无票只等发起者、发起者离线由代表席、离线席）、协议（`talk`、`room.dlg`、`hud.blk`、编解码、白名单）、权威经网络的完整路径（席 2 用 NPC → 两访客的 `room.dlg` 与 `blk`、席 1 推进被拒、席 2 推进、选项四种投票结果各一、决定等原版监听才交付且只一次、控制台）、访客窗口组件与按钮、`Client:talk`、本席暂停、门禁拒绝原版叙事。
- `texlua tests/dialogue_stock.lua <Content/Scripts>`：已安装原版的 `Main.lua` 调度器、`NarrativeLogic.lua`、`InteractLogic.lua` `UseNPC`、`RoomLogic.lua` `SetNextInteractLines` 不改动地运行；`npc queue` 由原版 `IsTextLineEligible` 判定（`PlayOnce` 播过后被拒）；席 2 的 Use 在席 2 上下文里（原版 `FreezePlayerUnit`/`UnfreezePlayerUnit` 看到的 `CurrentRun.Hero` 是席 2 英雄，跨等待保持）；记录只写一次；推进与选项交给原版等待者；选项结果写进原版 `TextLinesChoiceRecord`，分支函数只运行一次。
