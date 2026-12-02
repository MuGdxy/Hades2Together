# NPC 对话：私聊本地播放、共享对话只推进状态、主线集合与投票（D056/D057/D063–D066/D075/D078/D079，M0 G7）

设计说明见 `docs/research/dialogue-local.md`（lead 审过）。一句话：**私聊在说话席自己的进程里按原版播放，只把个人记录交给权威**；**同步点对话（主线对白、主线送礼、房间事件/Boss 开场/过场）在权威上只推进状态，台词与演出由各客户端按键呈现**。

## 三条路线

原版 `PlayTextLines(source, textLines)` 在权威上被调用时（钩子 `hack/dialogue.lua` `Game:TalkPlay`，owner `talk`；没有玩家服务器时直通）：

| 路线 | 条件 | 谁执行 | 谁看 | 记录 |
| --- | --- | --- | --- | --- |
| **本地**（D075） | 非主线，由某席自己的动作触发（该席的 NPC Use：`Game:UseNpc` 标记任务） | 该席访客的原版叙事（`client/talk_local.lua`） | 只有该席 | 该席个人分区（访客差分上报，权威按分区校验后写入） |
| **共享**（D078） | 主线对白/主线送礼（D066、D064 补充）；非席位动作触发的对白（房间事件、Boss 开场、过场） | 权威跑原版 `PlayTextLines`/`PlayTextLine` 只为状态，不显示 | 所有窗口按键画 `room.dlg` | 主线句世界一份；非主线句写入每个在线席（lead ③），离线席上线补写 |
| **集合**（D066） | 由 NPC Use 发起的主线对白 | 先集合，再共享 | 同上 | 同上 |

## 本地路线（D075）

战斗房（木偶模式）：
1. 席位 Use → `Game:SeatUse` → `Game:UseNpc`：权威在该席上下文跑原版 `OnUsed`/`UseNPC`。前置检查读的是活的房间实体（`RequiresRoomCleared`、`RequiredKillEnemies`、挡交互的敌人、搭档 NPC，InteractLogic.lua:61–134），只有权威有。NPC 的下一句按席：测试包为该席排的句子，否则别席把它用完时在该席上下文里用原版 `CheckAvailableTextLines` 重选。
2. 走到 `PlayTextLines` 时权威不播：发 `talkLocal` 给该席访客，原版任务 `waitUntil("H2TTalkDone#<call>")` 挂起（唯一事件名）。该席英雄按原版同样处理（`UntargetableFlags.PlayTextLines`、`SetPlayerInvulnerable`，NarrativeLogic.lua:218–219），输入中性（`SeatInputBlock` 原因 `talk`）；其他席照常行动。
3. 访客：说话源 = 该 NPC 的木偶（`ObjectId` = 木偶本地 id，其余取原版 NPC 数据与 `NPCVariantData` 变体），在一个原版任务里调原版 `PlayTextLines`（带原版的 `IgnoreRequirements`：整组资格已由权威在该席上下文判过；**过渡做法，TODO**：hub 的本地状态镜像（D074 通道）合入前访客的 `GameState` 不是该席的权威状态，镜像合入后去掉它，整组与逐行条件都由访客按该席镜像状态原版判定；现在组内逐行条件读的是访客自己的状态）。门禁 `Gate.allowTalk` 只对这个任务放行 `PlayTextLines`/`PlayTextLine`；写盘、平台、本地生成照拦。对白框、选项、推进都是这个窗口自己的原版界面；CLI 的推进/选择走同一个 `Client:talk` → `TalkLocal.input`，按原版控制的方式唤醒原版等待（`NarrativeLineNextInput`，或 `NarrativeLineChoiceInput` + `ActiveScreens.Dialog.ChoiceIds[k]` 写入 `NotifyResultsTable`）。
4. 句中函数按 `src/gameplay/talk_effects.lua`（`tools/research/talk_effects.py` 静态扫描生成，`docs/research/dialogue-talk-effects.md`）分类：**L** 本地执行；**A**（改房间/英雄/世界：`NPCRewardDrop` 等）本地不执行，发 `talkEffect {call, fn, occ}`（`occ` = 该函数在原版 TextLines 表里按固定顺序遍历的第几次出现，`gameplay/talk_lines.lua`），权威在自己那份原版数据里找到同一处、核对属于这句、每处只执行一次，在该席上下文用权威的 NPC 表执行；**exit**（NPC 离场）权威推迟到每个在线席都与该 NPC 聊过（离线席不等，lead ②）；**menu**（字段 NPC 的选项菜单）本段不支持，访客拒绝并计数。
5. 结束：访客 `SeatState.extract` 前后差分 → `chunk` → `seatDelta` 分片 + `seatCommit {v, base, digest}` → `talkDone {call, v}`。权威逐条 `SeatState.classify` 必须是 personal（世界路径拒收计数），写入该席分区（perseat 的唯一写入口 `Game:SeatPersonalApply`；它也逐路径拒收世界路径；席位上下文关时不写，按拒收计数并在 `talkPersonal error=` 报出），回 `seatAck`；版本对上后唤醒挂起的 `UseNPC`，原版后半段（`CheckAvailableTextLines`、`UseNPCPostTextLines`、图鉴、`SetAvailableUseText`）照常。该席掉线或超时（`LOCAL_TIMEOUT`）放弃这次调用，原版任务继续。

十字路口（hub 本地模式）：`UseNPC` 整个在访客本地；A 类按 D070 申请/归约；主线句本地拦下转同步点（hub 任务的 `hubSync`）。

## 共享路线（D078）

- 权威照跑原版 `PlayTextLines`/`PlayTextLine`：合格判定、`TextLinesRecord`、改状态的句中函数、下一组对白、`CheckQuestStatus` 等都是原版的。
- 开关 `config.authorityPresentation`（默认 false，运行时）：关时共享任务里 `DisplayTextLine` 只做数据部分（行进 `room.dlg`，等发起者推进或决定的选项，选项记录按原版 1001–1002 写、分支按 1069–1072 播放），对话屏开关与战斗 UI（`OnScreenOpened`/`OnScreenCloseStarted`/`OnScreenCloseFinished`/`Hide`/`ShowCombatUI`/`AltAspectRatioFrames*`）跳过（计数 `displaySkipped`），只演出的 L 类句中函数跳过（`presentSkipped`）；开时（调试）权威窗口跑原版显示，选项经原版 `ChoiceIds` 交付。两种模式写的世界状态相同（离线测试比对）。
- 团队事件（D064，如主线送礼 `hack/team_gift.lua`）用 `Game:RunSharedDialogue(seat, fn)`：共享模式与发起者绑定在跑 `fn` 的任务及其派生任务上（`thread` 钩子传递，任务函数返回即清，原版协程池复用），该任务里经过任意多次 wait 后的 `PlayTextLines` 都按共享、发起者不变；别的任务不受影响（lead，hub h7gift：原版 `GiveGift` 先 wait 再进 `PlayTextLines`，旧做法挂在"下一次调用"上，跨 wait 失效；离线回归 `tests/dialogue.lua` "team event"）。
- 发起者推进；发起者离线时代表席（最低在线席）推进。选项行：发起者选；主线选项（静态检查 `choice_gates.py` 或测试标记）走 D057 投票：全部在线席投完按多数、到点按已投多数、平票取发起者的票（再代表席、再最小编号）、到点无票等发起者一票（离线 → 代表席），离线席不参与；倒计时用 `config.exitVoteSeconds`。
- 自动推进行（`AutoAdvance`，D079）：时长属于呈现。`room.dlg` 带 `au = true`、`ad = 上报席`（发起者，离线时代表席）；上报席的客户端用原版 `PlaySpeechCue` 播该行语音，按原版 `AutoAdvanceNarration` 的方式等它播完（`waitUntil(cue)`；`/EmptyCue` 的 3 秒也在客户端）后走 advance 同一路径上报；上报席换人时新上报席重新播放并上报。权威不计演出时长，只有超时保护 `config.talkAutoTimeout`（读回 `auto-timeout`）。
- 每个窗口（`client/dialogue_view.lua`）按键画：头像、对话框/旁白框、名牌、文本、选项、投票行，并播放该行原版语音。头像照原版对话屏：整段对话一个头像物件、换头像先播旧头像的 `_Exit`，0.3 s 后换新（NarrativeLogic.lua 737-738）；对话结束或任何中断（`room.dlg` 消失：换图、重置、断线）也先播 `_Exit`、0.3 s 后销毁（266-282）——直接销毁不播 `_Exit` 会在屏幕上留下头像的边缘贴图（用户在第 29 轮视频里看到）。访客私聊被换图中断时（原版任务随地图丢失、关闭代码没跑到），`TalkLocal.closeScreen` 照原版 262-303 关闭对话屏：美术 `_Out`/头像 `_Exit`、等待、销毁美术/头像/遗留组件/本行组件/选项，屏幕关闭与 PlayTextLines 的各项解除。读回 `talkViewParts alive=0`（本窗口对话组件全部消失）、`talkLocalScreen open=false`；ImGui 按钮（发起者的继续与选项；主线投票时所有席的选项）调 `Client:talk`。
- 非主线共享对白的记录写入每个在线席的个人分区；台账记下当时的在线/离线席，离线席上线时补写一次，不扣资源。

## 集合（D066）

**席位事件**（D085，`Game:RunSeatEvent`）：一夜以某席结束（down 的 `killHeroAs`）时，原版死亡演出整个任务及其派生任务都算该席的动作，标记随任务跨 wait 传递（与 Use 的 `talkOwner` 同一套）。其中的主线句（Moros 的 `DeathPresentationTextLineSets`：MorosGrantsQuestLog 等）走共享，发起者是该席，不集合——这是房间事件，没有 NPC 可走近；非主线句是该席自己的，走私聊路线，在该席访客上播放。

由某席对 NPC 的 Use 发起的主线对白先集合：每步按席重算原因 `talking`（该席有一次打开的本地私聊）、`far`（不在该 NPC 的原版交互距离内，`Game:SeatInUseReach`）、`ok`、`offline`（不计、不阻塞）；全部在线席 `ok` 后共享播放。发起者可取消（`trio talk <席> cancel`），原版不播，这句用原版 `SetNextInteractLines` 放回该 NPC。提示按角色（lang 键 `talk.gather.initiator.title/.talking/.far`、`talk.gather.other`）。同一时间只有一个集合。

## 文本（D065）

快照只带键：`textLines` 名、帮助文本键（cue 去 `/VO/`）、说话者名、头像与框动画、选项 `ChoiceText` 键；没有帮助文本 id 的原版行才带 `raw`。H2T 自有文案只按键取 `src/ui/strings.lua`。

## 协议

| 方向 | 消息 | 内容 |
| --- | --- | --- |
| 访客 → 权威 | `talk` | `op = advance｜vote｜cancel`，`k`（vote）：共享对话的推进、选择或投票、取消集合 |
| 权威 → 访客 | `talkLocal` | `id, name（TextLines）, npc（对象 id）, src（原版 NPC 名）, var（变体）, pv（该席个人版本）` |
| 访客 → 权威 | `talkEffect` | `id, fn, occ` |
| 访客 → 权威 | `seatDelta` / `seatCommit` | perseat ops 分片 `{v, base, i, n, ops}`；提交 `{v, base, digest}`（现为 ops 摘要，hub 的镜像落地后改为状态摘要） |
| 访客 → 权威 | `talkDone` | `id, v, played, why?` |
| 权威 → 访客 | `seatAck` | `v, resend?, why?` |
| snap2 | `room.dlg` | 共享对话（一个）：`id name by src n sh sp key raw pt box nar wait ch vote au ad` |
| snap2 | `room.gat` | 集合：`id by npc name wait[]` |
| snap2 | `hud[席].blk` | `Game:SeatInputBlock(席)` 的原因列表（含 `talk`：共享对话 = 所有席；本地私聊 = 该席；P7 的原版封锁为 `stock:<名>`） |

访客发送白名单：`talk`（choice）、`talkEffect`/`seatDelta`/`seatCommit`/`talkDone`（dialogue）。

## CLI

```powershell
.\tools\h2t.ps1 trio npc spawn NPC_Nemesis_01 2 [NemesisRandomEvent]   # 前态：放在席 2 英雄旁；回读 id
.\tools\h2t.ps1 trio npc queue <id> NemesisFirstMeeting 2               # 前态：席 2 上下文里原版资格判定，只给席 2 的 Use
.\tools\h2t.ps1 trio npc play <id> NemesisAboutWaiting01                # 动作：房间事件的对白（共享路线）
.\tools\h2t.ps1 trio talk mainline <TextLines> on|off|clear              # 前态：测试标记为主线
.\tools\h2t.ps1 trio talk 2 use [npc]          # 动作：席 2 的 Use
.\tools\h2t.ps1 trio talk 2 advance|choose 1   # 经席 2 访客 Client:talk：本地私聊在进行就作用于它（回 to=local），否则共享对话（等权威 talkRequest）
.\tools\h2t.ps1 trio talk 2 cancel             # 发起者取消集合
.\tools\h2t.ps1 trio wait talklocal 2 open|done|none      # 服务器：该席的私聊调用
.\tools\h2t.ps1 trio wait talklocalview 2 playing|sent    # 访客：本窗口的私聊
.\tools\h2t.ps1 trio wait talk=idle|playing|advance|choice|decided ; talkseat <席> <态> ; talkline <席> <n> ; talkview <席> <n> ; talkgather none|waiting|talking|far
.\tools\h2t.ps1 trio teleport <席> near <id> [距离]       # 放置英雄（testing.md 第 8 条）
```

## 读回

权威 `status.txt`：

```
talk phase=playing shared=1 local=2 serial=7 lines=3 counts=displaySkipped:2,localDone:1,localStarted:2,presentSkipped:1,...
talkCurrent seat=1 id=7 name=NemesisAboutWaiting01 source=NPC_Nemesis_01 n=1 shared=true mainline=false startTick=...
talkLine seat=1 n=1 wait=advance auto=false speaker=NPC_Nemesis_01 key=Nemesis_0077 ... advanced=none ...
talkLocal id=5 seat=2 name=NemesisBecomingCloserGetFreeItem01 source=NPC_Nemesis_01 npc=1000002 state=done v=2 effects=NPCRewardDrop:A:ran why=none ...
talkPersonal seat=2 v=2 applied=6 rejected=0 resends=0 digest=<perseat 分区摘要> error=none last=set:GameState.TextLinesRecord.X,...
talkRecord id=5 seat=2 name=X text=1:none,2:true choice=1:none,2:Choice_Y    # 每席自己的分区（Personal.value）
talkNpc id=1000003 name=NPC_Heracles_01 talked=2 exitsWaiting=HeraclesExit@2
talkMainline id=1 name=... kind=shared|dialogue|gift talker=1 present=1,2 absent=none records=... applied=1@..,2@..
talkGather active=... wait=1:ok,2:talking ...
talkStock playing=false hooks=1111 blockedInputs=... waits=next
seatInputBlock 2:talk neutralInputs=...
```

访客 `view-status.txt`：`talkView shown= mode=own|shared ...`、`talkViewPart ...`、`talkViewParts alive= portrait= exits= dying=`（对话组件仍存在的个数，结束后应为 0）、`talkLocalScreen open= portrait= closedAfterInterrupt=`（原版对话屏是否仍开着）、`talkViewVoice auto= reporter= voices= autoReports= takeovers= lastAuto=`、`talkLocalView v= acked= playing= id= name= npc= speaker= state=playing|sent played= ops= commitV= effects= inputs=`、`talkSent ... to=local|authority`；门禁 `gateTalk tasks= active= PlayTextLines= PlayTextLine=`。

## 离线测试

- `texlua tests/dialogue.lua`（24）：状态机（共享会话、发起者推进与代表席、非主线选择、D057 投票各情形、本地调用、自动行上报席）、协议（`room.dlg`、`au/ad`、六种新消息、白名单）、权威经网络：私聊交给访客且权威不播放、两席同时私聊、个人路径校验与重发、A 效果核对执行一次、exit 等所有在线席、掉线放弃；房间事件按数据共享播放、显示开关两种模式状态一致、自动行上报/接替/超时、主线投票、集合与取消、离线补写；访客：按键画与语音、自动行上报与接替、私聊在门禁后用原版播放并上报、`Client:talk`。
- `texlua tests/dialogue_stock.lua <Content/Scripts>`（6）：已安装原版脚本：`npc queue` 按席；原版 `UseNPC` 在席 2 上下文把私聊交出、后半段在访客结束后继续；访客侧原版叙事在门禁后播放、CLI 推进走 `TalkLocal.input`、差分全是个人路径；房间事件按数据共享播放；显示开关两种模式状态一致；集合（本地私聊中 → talking、远 → far）后共享播放、平票取发起者。
- `python -m unittest tests/test_choice_gates.py tests/test_talk_effects.py`：主线选择/送礼/对白清单；句中函数分类（`NPCRewardDrop` A、`HeraclesExit` exit、`IcarusBenefitChoice` menu、演出类 L）与生成文件最新。
