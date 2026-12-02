# Milestone 前态原语（M0 G1/G2/G3/G14，测试工具）

milestone（D059）的每条边 = 前态 + 一个原版动作 + 带超时轮询读回（`docs/testing.md`，D035/D053）。本文件说明造前态和读后态的四个原语。它们都是测试工具：代码在 `tools/milestone/`、`tools/dual/reset.lua`、`tools/dual/authority-probe.lua`、`tools/trio/`，只装进 trio 服务器的暂存插件（`tools/dual/plugin.ps1`），不进发行包（D029）；访客既不读也不写预设和检查点（D040）。清单与预设内容的依据见 `docs/research/milestone-transitions.md`（M0）。

## 1. `trio reset new <地图>`（G1）

```powershell
.\tools\h2t.ps1 trio reset new F_Opening01
.\tools\h2t.ps1 trio reset new G_Intro --preset P2 --set GameState.TextLinesRecord.HecateAboutHermes01=true
```

- 与 `reset safe` 同一条路：`OnPreThingCreation` 第一句（`RandomInit`）把 `GameState`、`CurrentRun` 置空，原版处理器调 `StartNewGame(<地图>)` → `GameStateInit` → `StartNewRun` → `CreateRoom(RoomData[地图])`，再 `OnAnyLoad` → `StartRoom`（RoomLogic.lua:125-255、303-322）。`reset safe` 就是 `reset new F_Reprieve01`。
- 只接受 `RoomData` 里的地图。Hub 地图（`HubRoomData`）被拒：冷启动不能进 Hub，Hub 要一个已结束的 run（`DeathAreaRoomTransition`），属于 G4 hub 任务。
- `--preset`/`--set` 的写入包在原版 `StartNewRun` 两侧：`GameState` 部分在 `GameStateInit` 之后、`StartNewRun` 之前写（`CreateRoom` 选遭遇、选奖励、房间的 `GameStateRequirements` 都看得到）；`CurrentRun` 部分在 `StartNewRun` 之后、`StartRoom` 之前写。写入在载图前先在空状态上整体校验一遍（与 §2 同一事务），违背不变量就拒绝，什么都不载。
- 读回：`dual-reset-status.txt` 一行 `ready id=… target=new map=… preset=P0>P1-pre>P1 writes=N written=N`；两名访客跟随并对齐（同 `trio reset`）。
- 原版只有 `F_Opening01` 带 `GameStart = true`；直载其他地图时原版置 `GameState.IllegalConversationModification = true`（RoomLogic.lua:150-153），只影响存盘（`RequestSave` 跳过，RunLogic.lua:2718），trio 本来就关存档。

### 直载与原版进房是否等价（G17）

`tools/milestone/equivalence.ps1` 按房间类别各比一对：直载 `reset new X` 与“`reset new <前一房>` → `trio enter X`（原版 `LeaveRoom` 走门）”，读回同一组服务器字段。结果见 §6。

## 2. `trio state get|set|apply|dump`（G2）

```powershell
.\tools\h2t.ps1 trio state get GameState.TextLinesRecord.ApolloFirstPickUp map credits
.\tools\h2t.ps1 trio state set GameState.Resources.PlantFMoly=3 CurrentRun.RemainingClockworkGoals=0
.\tools\h2t.ps1 trio state apply P2 --set GameState.Resources.MixerFBoss=1
.\tools\h2t.ps1 trio state dump P3a --base P2            # 写 tools/milestone/presets/P3a.lua（已存在要 --force 或 --out）
```

- 路径：`GameState.` 或 `CurrentRun.` 开头，`.Name`、`[n]`、`["带-号的键"]`。值：`true`、`false`、`nil`（删除）、`{}`（确保是表，不清空）、数字、名字、`"带空格的文本"`。
- `get` 另有两个合成读回：`map`（在 Hub 时取 `CurrentHubRoom.Name`，否则 `CurrentRun.CurrentRoom.Name`）、`credits`（`done`/`rolling`/`none`）。对话状态用 p2 已有的 `trio wait dialogue=…`。
- `set` 与 `apply` 是一个事务：全部写入 → 原版规整（RunHistory 条目）→ 检查被写到的字段的不变量 → 有违背就全部回滚，回读每条原因。
- 通道：CLI 往服务器 profile 的 `dual-state-control.txt` 追加 `<id> <命令>`，探针每步先改名再读（写入方持有文件时改名失败、下一步重试，改名后追加的行进新文件，所以不丢行），结果写 `dual-state-reply-<id>.txt`。

### 守住的原版不变量（`tools/milestone/state.lua` 头注释有出处）

| 不变量 | 原版依据 | 违背时 |
| --- | --- | --- |
| 本夜记录 ⊆ 终身记录：`CurrentRun.<F>[k]` 存在则 `GameState.<F>[k]` 存在且不小于它。F = `TextLinesRecord`、`UseRecord`、`EnemyKills`、`RoomsEntered`、`RoomCountCache`、`EncountersOccurredCache`、`EncountersCompletedCache`、`SpeechRecord`、`WorldUpgradesAdded` | 原版总是两处一起写（NarrativeLogic.lua:356-357、InteractLogic.lua:295-296、CombatLogic.lua:2908-2909、RoomLogic.lua:1086-1087/1926-1927/4455-4456、RunLogic.lua:1874-1876、AudioLogic.lua:857-864、GhostAdminLogic.lua:555-556） | 拒绝。只写 `GameState` = “以前某夜发生过”，两处都写 = “本夜发生过” |
| 记录值的形状：标记为 `true`，计数为 ≥1 的整数 | 同上 | 拒绝 |
| `CurrentRun.HubTextLinesRecord[k]` ⇒ `CurrentRun.TextLinesRecord[k]` | NarrativeLogic.lua:357-359 | 拒绝 |
| `WorldUpgrades[k]` ⇒ `WorldUpgradesAdded[k]` ⇒ `WorldUpgradesViewed[k]` | `AddWorldUpgrade` 的 DebugAssert 与写法（GhostAdminLogic.lua:550-563） | 拒绝 |
| `CompletedRunsCache = #RunHistory`；`Cleared(Underworld/Surface)RunsCache` = 成功的夜数 | RunLogic.lua:1848-1849、1940-1942、2004-2018 | 这些缓存不能直接写（拒绝）；写 `RunHistory` 时按原版公式重算 |
| `RunHistory` 是无洞列表，条目是原版 run 表，`RunResult` 是 `RunResultData` 值 | `StartNewRun` 建表（RunStateInit）；`StripRunForSave` 与 `EventLogic.lua:406` 直接索引最后一夜的 `Hero`、`ActivationRecord` | 结构错拒绝；条目缺的表由原版 `RunStateInit` 和 `Hero = {}` 补齐 |
| 名字是原版名字：资源（`ResourceData`）、遭遇（`EncounterData`）、房间（`RoomData`/`HubRoomData`）、咒语（`WorldUpgradeData`）、敌人（`EnemyData`）；资源为 ≥0 的数 | 原版数据表 | 拒绝 |

文本行名没有单一的原版索引，所以运行时不校验；`tests/milestone_presets_stock.lua` 离线检查每个预设用到的所有名字（文本行、遭遇、房间、敌人、咒语……）都在已安装的原版脚本里有定义。

### 预设（`tools/milestone/presets/*.lua`）

- 每个文件 `return { base = "<上一个>", doc = "...", GameState = {...}, CurrentRun = {...} }`，只有数据（空环境加载）。`apply P2` 按 `base` 链从 P0 起依次合并（只写叶子，不删已有字段）。
- 已有 S0–S2：`P0`（新档）、`P1-pre`（首次 Hub：开场夜的记录，`RunHistory` 空）、`P1`（第二夜起：`RunHistory[1]` 为开场夜，`HecateFirstMeeting`，`FCastTutorialFight` 完成）、`P2a`（冥界通关一次，`RunHistory[2]` 为通关夜，四守卫、首胜结束句、`ZagreusPastFirstMeeting`、`LastBossHealthBarRecord.Chronos = 0`）、`P2`（P2a 加 `HecateAboutChronosBossW01`）。P2a 是 M0 §4.2 之外加的一档：M0 2.14 测的正是这句之前出口被锁，而合并预设不能删字段。
- 资源不进预设（M0 §4.2）：每个测试用 `--set GameState.Resources.<名>=<n>` 写。每席钱包（perseat）落地前只能写原版 `GameState.Resources`，也就是 `CurrentRun.Hero` 那一席。
- 预设描述“某夜开始时”的世界：`reset new <房间> --preset P` 新建一个 `CurrentRun`。M0 里“在 Hub、刚打完那一夜”的前态（例如 2.14 读 `CurrentRun.EnemyKills.Chronos`）要 G4 hub 先能冷启动进 Hub，再用 `--set CurrentRun....` 补本夜记录。
- `state dump <名> --base <预设>` 的基底 = 最近一次冷启动在 `GameStateInit` 之后、任何写入之前的 `GameState`（原版自动解锁在内）再按 `reset new` 同样的方式应用基底预设；只写与它不同的叶子（基底有而现在没有的字段在文件头注释里列出，合并表达不了删除）；默认导出终身记录、咒语、任务、`LastBossHealthBarRecord`、`CookStatus`、`RunHistory`（按原版存盘白名单裁剪，SaveLogic.lua:17-66）；`--run` 加本夜记录，`--path` 加任意字段。理想来源是真实跑出来的后态（D035 ②）。

## 3. 检查点落盘（G3）

- `trio checkpoint save <名>` 照旧在服务器内存保存房间入口快照，同时写服务器 profile 的 `milestone\checkpoints\<名>.h2tcp`（`tools/milestone/persist.lua`：值图文本，保留共享表与环；和原版存盘一样只存数据，函数/userdata 跳过并计数）。回读 `saved ... stored=file skipped=N`。
- `trio reset <名>`：内存没有就读文件（回读 `fromFile=true`），所以 trio 重启后仍可恢复。访客席英雄（p2 的 `seatContext.heroes`，按名单 slot 表索引）在文件里按席号存，读盘时映射回当前会话的 slot。
- `trio checkpoint list`（文件 + 内存）、`forget <名>`（只丢内存，下次从文件读，等于重启后的情形）、`delete <名>`（文件和内存都删）。
- 只有服务器写这些文件；访客零持久化不变（D040），验收读两访客 `gatePersist`/`gatePlatform` 增量为 0。

## 4. `trio wait` 新条件（G14）

M0 表里用到而原来没有的条件，逐个列出：

| M0 用法 | 条件 | 状态 |
| --- | --- | --- |
| `textline=<名>` | `GameState.TextLinesRecord[名]` 为 true | 已实现 |
| `upgrade=<名>` | `GameState.WorldUpgrades[名]` 为 true | 已实现 |
| `resource <席> <名> <比较> <n>` | 该席钱包 | 已实现；perseat 之前只有席 1（原版 `GameState.Resources`），其他席明确拒绝 |
| `map=<名>`（含 Hub） | Hub 房间优先 | 已实现（服务器侧）；`guests=<地图>` 读两访客 |
| `dialogue=idle\|playing` | p2 已实现（`dual-dialogue.txt`） | 沿用 |
| `credits=done` | `CurrentRun.PlayedTrueEnding`（`EndCreditsExitTimer`，PresentationBiomeI.lua:2465） | 已实现；片尾的访客读回属 G13 |
| `vote=…` | 出门投票阶段 `exitVote phase` | 已实现；主线对白投票（D057）尚无机制，等 dialog 任务 |
| 其余字段型条件（如 `RemainingClockworkGoals=0`、`SpawnRecord.SoulPylon>=6`） | `field <path> <op> <value>` | 已实现，op `== != >= <= > <` |

## 5. 测试

- `tests/milestone_state.lua`：路径/值解析、每条不变量的接受与拒绝（含整体回滚）、RunHistory 规整与缓存重算、预设链与坏预设、dump 与基底差分的往返、`State.command` 四个命令、检查点文件格式往返。
- `tests/dual_reset.lua`：`reset new` 拒绝 Hub/未知地图/违背不变量的预设（不载图）、写入落在原版 `StartNewRun` 两侧（`CreateRoom` 已看到 `GameState` 写入）、检查点写文件后在新的服务器状态（重启）里按名读回并恢复（含访客席英雄按席号映射）。
- `tests/milestone_presets_stock.lua`（local 层，读已安装原版脚本）：预设里所有名字都有原版定义。
- `tests/trio_milestone.ps1`：CLI 侧（见 `docs/trio.md`）。

## 6. 实机结果（2026-12-02，常驻 trio，视频见 h2t-videos 页 task `mprim`）

### S0 前三条边（`tools/milestone/live-s0.ps1 -Restart`）

| 边 | 前态 | 动作 | 后态读回（服务器 / G1 / G2） |
| --- | --- | --- | --- |
| 0.1 | `GameState = nil`（冷启动） | `trio reset new F_Opening01` | `map=F_Opening01`，遭遇 `OpeningEmpty`，`RunHistory={}`，`CompletedRunsCache=0`，`IllegalConversationModification=nil`（`GameStart` 图，可存盘）；两访客席 1/席 2，本地与视图房间都是 F_Opening01、实例对齐；`gatePersist`/`gatePlatform` 增量 0 |
| 0.2 | 0.1 的后态（`OpeningEmpty` 自行完成，出口开） | `trio exit 1 start`、`trio exit 2 confirm`（D039 投票，原版门） | `map=F_Combat01`，遭遇 `FIntroFight`，`ForceLootName=ApolloUpgrade`，`RoomHistory[1]=F_Opening01`；两访客跟随对齐。随后 `checkpoint save mprimFCombat01` → `stored=file skipped=0` |
| G3 | 检查点已写盘 | 杀掉服务器进程，`trio recover`；`trio reset mprimFCombat01` | 新进程内存里没有检查点，从文件恢复：`fromFile=true`，房间与遭遇同保存时 |
| 0.3 | 检查点 `mprimFCombat01`（来自文件）+ `god all lock` | `trio env clear`（原版逐波 `Kill`） | 遭遇完成，`GameState.EncountersCompletedCache.FIntroFight=1`，奖励 `ApolloUpgrade` 在场；两访客在场、隔离增量 0 |

### 预设、不变量、等待、导出（`tools/milestone/live-presets.ps1`）

| # | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| P1 | 冷启动 + `P1-pre` | `reset new F_Opening01 --preset P1-pre` | 10 条写入全部生效；原版选遭遇看到预设：`FCastTutorialFight`（`OpeningEmpty` 要求没用过阿波罗，`FCastTutorialFight` 在 `OpeningEmpty` 完成且自身未完成时强制） |
| P2 | 冷启动 + `P2` | `reset new F_Opening01 --preset P2` | `OpeningGeneratedF`；`CompletedRunsCache=2`、`ClearedRunsCache=1`、`ClearedUnderworldRunsCache=1` 由 `RunHistory` 重算；`RunHistory[2].Hero`、`.ActivationRecord` 是表 |
| P3 | P2 的房间 | 四种违背不变量的 `state set` | 全部拒绝，各报原因（本夜记录超出终身记录、派生缓存、未 Added 的咒语、非原版资源名），状态不变 |
| P4 | P2 的房间 | `state set` 6 条，再 `wait textline/upgrade/resource/field/map/credits/vote` | 全部满足（6–102 ms） |
| P5 | P2 + P4 的写入 | `state dump P3x --base P2` | 只含新字段：`HecateAboutHermes01`、AltRunDoor 的 `WorldUpgrades/Added/Viewed`、本夜的 `RoomsEntered.F_Opening01=2` 与 `EncountersOccurredCache.OpeningGeneratedF=1`。（第 1 次跑带出冷启动的自动解锁与 RunHistory 规整空表；第 2 次因 StartNewRun 钩子热更新不生效没有基线；第 3 次通过） |

### 直载与原版进房（G17，`tools/milestone/equivalence.ps1`）

每类一对：A = `reset new X`；B = `reset new <前一房>` → `trio enter X`（原版 `LeaveRoom`）。

| 类别 | X（B 的前一房） | 相同 | 不同（A / B） |
| --- | --- | --- | --- |
| 新档开场 | F_Opening01（—） | 冷启动就是原版新档路径（`StartNewGame("F_Opening01")`） | — |
| 战斗房 | F_Combat01（F_Opening01） | 地图、遭遇 `FIntroFight`、奖励类型与强制阿波罗、`NextRoomSet`、门数、英雄最大血量 | `RunDepthCache` 1/2、`BiomeDepthCache` 0/1、`EnteredBiomes` 0/1、`RoomHistory` 0/1、前一房的 `RoomCountCache`/`RoomsEntered`；`IllegalConversationModification` true/nil（A 不是 GameStart 图） |
| 区首房 | G_Intro（F_PostBoss01） | 地图、遭遇 `Empty`、`EnteredBiomes=1`、门数 | 深度、历史、前一房计数，`BiomesReached` 少前一区 F |
| 守卫房 | F_Boss01（F_PreBoss01） | 遭遇 `BossHecate01`、掉落 `MixerFBossDrop` | 深度（`BiomeDepthCache` 0/2）、历史、前一房计数 |
| 带房间事件的区首房 | I_Intro（H_PostBoss01） | 遭遇 `Empty`、`RemainingClockworkGoals=5`（`InitClockworkGoalReward` 照常执行） | 深度、历史、前一房计数，`BiomesReached` 少 H |
| 地表开场 | N_Opening01（—） | 冷启动进 N 区 Starting 房（与原版 `ChooseStartingRoom("N")` 同一个 `StartNewRun`） | 无预设时遭遇是 `OpeningEmpty`、强制奖励 `ZeusUpgrade`（原版新档没用过阿波罗）；真实地表夜要预设（至少 P1-pre），`OpeningGeneratedN` 与诅咒才出现 |

结论：直载建出的房间内容（遭遇、奖励、房间事件、下一区、门）与原版走门进入相同；不同的只是“本夜走到哪了”：深度、`RoomHistory`、前一房计数、`BiomesReached`、非区首房的 `EnteredBiomes`。依赖这些的跳转（M0 2.4 H 区第 3 间强制 `H_Bridge01`、`F_PreBoss01` 在深度 10、按 `BiomeDepthCache` 的奖励几率）不能只靠直载：用检查点，或从前一房 `trio enter`/投票走门。`RunDepthCache`/`BiomeDepthCache` 由原版 `UpdateRunHistoryCache` 按 `RoomHistory` 重算，直接写缓存没有用。（`enemies` 只是读回那一刻的 `ActiveEnemies` 数，随生成节奏变化，不作比较项。）
