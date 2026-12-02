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
- 本夜记录（`tools/dual/night.lua` `Night.forNew`，见下节“合法的 RoomHistory 桩”）：冷启动的 run 没有走到目标房的那些房间，`reset new` 在原版 `StartNewRun` 里、目标房的 `CreateRoom` 之前（它要按本夜记录选遭遇），用原版函数把这一夜从路线起点走到目标房前一间，再像从那间的门进来一样建目标房（先奖励后遭遇）。预设的 `CurrentRun` 写入在其后，`--set` 仍可覆盖。由此得到的字段（全部是原版函数按走过的房间写的）：
  - `RoomHistory` 与 `RunDepthCache`/`BiomeDepthCache`（原版 `UpdateRunHistoryCache` 按 `RoomHistory` 算）；`RoomCountCache`/`BiomeRoomCountCache`/`RoomCreations`、`RoomsEntered`（本夜与终身）；`EncountersOccurredCache`/`EncountersCompletedCache`/`EncountersDepthCache`（本夜与终身）、`BiomeEncounterDepth`/`EncounterDepth`、`BiomeRewardsSpawned`。
  - `CurrentRun.EnteredBiomes`：原版只在 `BiomeStartRoom` 加一（RoomLogic.lua:1280-1281），走过的区首房各加一：F 区战斗房/守卫房 1、G 2、H 3、I 4；N–Q 同理。读它的原版：守卫难度 `IsBossDifficultyShrineUpgradeActive`（ShrineLogic.lua:939-963，0 时守卫变成誓约 EM 版本，见 §7）、守卫后的元升级掉落（CombatLogic.lua:3953）、梦境区等级（RoomLogic.lua:3295、DreamRunLogic.lua:73）。
  - `CurrentRun.BiomeVisitOrder`：区首房的 `RoomSetName`（RoomLogic.lua:1282）；`CurrentRun.BiomesReached`：每个房间的 `RoomSetName`（RoomLogic.lua:1082-1085，同时终身 `GameState.BiomeVisits` 加一）。`BiomesReached.F` 决定结算记冥界还是地表（`RecordRunCleared` RunLogic.lua:2090、`OpenRunClearScreen` RunClearLogic.lua:16-22）。
  - 不走：目标是路线第一区的起始房（`F_Opening01`、`N_Opening01`：就是原版开局，`derived=opening:0`）；路线外的房间（Chaos 等，`offroute`，见下节“缺口”）。`reset safe` 就是 `reset new F_Reprieve01`，同样走（doorfid 第二段）；刚 `trio start`/`recover` 的冷启动仍是裸的一夜，`trio run` 取锁后总先 `reset safe`。
  - 本夜给英雄的特性：走过的遭遇里原版 `AddTraitToHeroSource` 给的（地表开局 `OpeningGeneratedN` 的诅咒 `SurfacePenalty`，有 `WorldUpgradeSurfacePenaltyCure` 时不给），走的时候只记下（`derived=...:traits=SurfacePenalty`），房间载完、英雄在场后用原版 `AddTraitToHero` 加上（读回 `granted=SurfacePenalty`）。在写本夜记录时英雄单位还不存在，加诅咒会立刻对英雄 `Damage`。
- 读回：`dual-reset-status.txt` 一行 `ready id=… target=new map=… preset=P0>P1-pre>P1 writes=N written=N derived=walked:12`（结果:走过的房间数，`:gated` 见下节，`:noEncounter=n` 是选不出遭遇而不记遭遇的走过房间数）；两名访客跟随并对齐（同 `trio reset`）。
- 原版只有 `F_Opening01` 带 `GameStart = true`；直载其他地图时原版置 `GameState.IllegalConversationModification = true`（RoomLogic.lua:150-153），只影响存盘（`RequestSave` 跳过，RunLogic.lua:2718），trio 本来就关存档。

### 合法的 RoomHistory 桩（doorfid）

问题（p3 run3/run4，exitvote 报错一）：`reset safe` 或 `reset new X` 后 `trio enter`/出门投票，原版门在 CLI 造的一夜里选到 `F_Opening01`：这一夜从没进过本区起始房，它的 `MaxAppearancesThisBiome`（读 `BiomeRoomCountCache`）不挡，`ForceIfUnseenForRuns` 还把它强制；它的遭遇要么要新档（`OpeningEmpty`：没用过阿波罗）要么要 `OpeningEmpty` 已完成，阿波罗用过之后一个都不合格，`ChooseEncounter` 停在 `DebugAssert`（RunLogic.lua:1071-1079，“No encounters available for F_Opening01”）。离线 `tests/night_stock.lua` 第 1 段原样复现（12/12 次）。

**定义**：CLI 造的一夜，`RoomHistory` 必须是原版一夜走到当前位置会留下的记录，由原版函数沿一条原版路径写出：

| 部分 | 怎么来（原版出处） |
| --- | --- |
| 路径起点 | 路线第一区的起始房，按 `ChooseStartingRoom` 的选法（RunLogic.lua:535-559：`Starting` 且合格，强制优先），原版 `CreateRoom` 建（带奖励） |
| 每一步 | 当前房的一扇出口门，同 `DoUnlockRoomExits`（RoomLogic.lua:3906-3960）：`RandomSynchronize`、`ChooseNextRoomData`、`CreateRoom`（不选遭遇、不选奖励）、`ChooseNextRewardStore` + `ChooseRoomReward` + `SetupRoomReward`；H 区（Fields）房还有门给的笼中奖励（3933-3985，`MinDoorCageRewards..MaxDoorCageRewards`，`Night.cageRewards`） |
| 门 | 房间地图里实际有的出口门（`tools/dual/night_doors.lua`，由 `night_doors_gen.lua` 从 `Content/Maps/bin/<房>.thing_bin` 里继承 `ExitDoor` 的 ObstacleData 类型生成），每扇门按它的原版字段：`ForceRoomName`（+`AvailableRequirements`：埃费拉守卫门 `EphyraExitBossDoor` 要 `SpawnRecord.SoulPylon>=6`）、`ReturnToPreviousRoom`/`ReturnToPreviousRoomName`（埃费拉的房回枢纽，AttemptUseDoor RoomLogic.lua:826-860；没有可回的房时用门本来的房）、`ChooseRoomArgs`（`N_SubRoomDoor` 的 `ForceNextRoomSet N_SubRooms`，奥林匹斯室内/室外门的 `OutdoorRequiresIndoorTag`/`RequireTags`）、房间的 `PredeterminedDoorRooms`（按地图门 id 固定的房：`N_Hub` 的门到 `N_Combat01-22`，3905-3906；门 id 是地图的，所以同一类门取它通向的那组里本夜还没进过的固定房，用过的门本夜关闭）。走一步时在这些门里抽一扇（原版 RNG） |
| 载图 | 每间房载图时原版 `DoPatches`（OnPreThingCreation，RoomLogic.lua:139 → PatchLogic.lua:687-689）以新房为当前房重算 `UpdateRunHistoryCache`：带 `NextRoomSet` 的房（起始房、PostBoss 房）深度为 1，所以它的门给的是下一区的首房（`G_Intro` `ForceAtBiomeDepthMin 0`；`Q_Intro` `ForceAtBiomeDepth 1`，原版注释“Typhon assume[s] the preceding room has a biome depth of 1”，DeathLoopData.lua:7067），`G_PreBoss01`（`ForceAtBiomeDepthMin 8`）、各小守卫房不合格。第一段文档写的“跨区出口一律到下一区起始房、由地图门决定”是推断，读地图与脚本核实后不对：地图门没有指定房间（`PostBossDoor`、`OceanusExitDoor`、`H_PostBossDoor` 都只继承 `ExitDoor`），决定性的是这次载图重算；已改为原版重算，删掉了那条规则 |
| 停在哪 | 目标房第一次能被原版门选中的位置（`Night.offered`：同 `ChooseNextRoomData` 的候选——链接房、`NextRoomSet`、`IsRoomEligible`、`IsRoomForced`，按几率强制的算“可能”，必定强制的房间会挤掉其他房） |
| 每间房的记录 | 进房 = `StartRoom` 的记录（RoomLogic.lua:1080-1087、1280-1283，房间的 `RunOverrides`，`StartUnthreadedEvents` 里只写记录的 `EndBiomeRecords`、`InitClockworkGoalReward`，以及只留下计数的生成：埃费拉战斗房的 `SpawnSoulPylon` 记 `SpawnRecord.SoulPylon`，SetupUnit RoomLogic.lua:3284-3285）；回到的房（枢纽）出口已解锁，载图走 `RestoreUnlockRoomExits` 不走 `StartRoom`（OnAnyLoad 236-239），只重算深度；遭遇 = `LeaveRoom` 的 `ChooseEncounter`+`RecordEncounter`（4376-4383）、`StartEncounter` 的计数（1896-1902，`F_Combat05` 要 `BiomeEncounterDepth>=5`）、完成（1925-1927）；奖励出现（`SpawnRoomReward`：`BiomeRewardsSpawned`，钟表目标 `SpawnClockworkGoalReward`）；离开 = `RoomHistory` 插入 + `UpdateRunHistoryCache`（4372-4374）。每间房换种子同 `LeaveRoom`（`RandomSetNextInitSeed`/`RandomInit`） |
| 不包括 | 拿奖励（英雄的祝福、资源是测试自己的前态）、地图、演出、对话、商店货架 |

两点处理（状态里有标记）：

- **遭遇按今天的状态选**：桩是事后补的，用的是现在的 `GameState`。某间走过的房此刻没有合格遭遇（例如阿波罗用过之后的 `F_Opening01`），就不记遭遇（`noEncounter=n`），而不是撞原版断言。
- **内容门槛**：目标房自己的 `GameStateRequirements` 里，`GameState` 开头的（存档的解锁，如 `F_Reprieve01` 要 `WorldUpgradeErebusReprieve`）和读地图的（`RequiredMinExits` 数现场房间的门，`F_Shop01`）走多远都不会变；原版规则选不中时只按 `CurrentRun` 开头的条件（深度、本夜进过的房）找位置，标 `gated`。CLI 点名要这间房，门槛是测试自己的事。

**目标房按它的门来建**：`reset new` 走过之后按门的顺序建目标房（`Night.createLikeDoor`：先奖励、笼中奖励，后遭遇）。原版冷启动的 `CreateRoom` 先选遭遇后选奖励、也不给笼子：`H_Bridge01` 的 `BridgeShop`（要求房间奖励 `Shop`）选不到会撞同一断言；直载 `H_Combat04` 没有 `CageRewards`，原版 `SpawnRewardCages`（RoomLogic.lua:5689）停住游戏（doorfid 实机第 1 次）。`trio enter`/`trio door` 的门后房间同样按门建（`Night.doorRoom`：不选遭遇，由原版 `LeaveRoom` 在记下离开的房间之后选；带奖励与笼中奖励）。

**enter/door**（`Night.forEnter`，`trio enter`/`trio door` 在建门后房间之前调用，`dual-enter-status.txt`/`dual-door-status.txt` 末尾 `night=`）：

- 这一夜从路线起始房开始（`RoomHistory[1]`，历史为空时是当前房）：不动记录。目标房能被当前房的原版门选中记 `kept`，否则 `jump`（CLI 跳房，如 `F_Combat03` 进 `F_PreBoss01`；记录照旧，不补中间的房）。
- 这一夜没有起始房（刚 `trio start`/`recover`、旧版本留下的检查点）：把同样的路径插在已有历史**前面**，走到“当前房的原版门能选中目标房”为止，`walked`；之后原版 `LeaveRoom` 把当前房接在后面。例：刚启动 → `enter F_Combat01` 得 `RoomHistory = F_Opening01, F_Reprieve01`，深度 3/2。

实机（2026-12-02，常驻 trio，`tools/milestone/live-doorfid.ps1`，提交 7fa1fbd，视频见 h2t-videos 页 task `doorfid`）：

| 边 | 前态 | 动作 | 后态读回（服务器 / 两访客） |
| --- | --- | --- | --- |
| D1（p3 run3/run4 那一夜） | `reset safe`；`loot ApolloUpgrade` + `enter F_Combat02`（`night=walked:2`，`RoomHistory[1]=F_Opening01`）；见过阿波罗；`env clear`；席 1 拿阿波罗祝福（`UseRecord.ApolloUpgrade` 已有） | 出门投票（席 1 发起、席 2 确认），原版门 | `F_Combat03`，遭遇 `GeneratedF`，无断言；两访客跟随，木偶 32/31，`viewGuard` +0，本席误差 0/96 |
| F 直载 | `reset new F_Combat05 --preset P2`（`walked:4`，深度 5/4）；奖励写成阿波罗；清场；席 1 领取 | 同上 | `F_Combat07`，`ScreamerIntro`；木偶 25/25，+0，0/96 |
| G 直载 | `reset new G_Combat03 --preset P2`（`walked:20`，深度 21/7，`EnteredBiomes=2`） | 同上 | `G_MiniBoss01`，`MiniBossWaterUnit`；木偶 38/38，+0，0/96 |
| H 直载 | `reset new H_MiniBoss01 --preset P2`（`walked:27`，深度 28/3，`EnteredBiomes=3`） | 同上 | `H_Bridge01`（原版在 H 区两间战斗房后强制的桥），`Story_Echo_01`；木偶 3/3，+0，0/96 |

H 区战斗房（`H_Combat*`）是 Fields 房：被动遭遇靠笼中奖励推进，第一段时 `trio env clear` 只逐波 `Kill`，做不出“已清场”前态（实机第 2 轮），所以上表 H 用的是 `H_MiniBoss01`。第二段给 `env clear` 加了开笼（下段），Fields 房出门的实机见“第二段实机”。

第二段实机（2026-12-02，提交 97b5269，已合入 P4；视频 task `doorfid`，标题“第二段最终”）：

| 边 | 前态 | 动作 | 后态读回（服务器 / 两访客） |
| --- | --- | --- | --- |
| D1 | `reset safe`（现在走桩，`RoomHistory[1]=F_Opening01`）；`loot ApolloUpgrade` + `enter F_Combat02`（`night=jump`）；见过阿波罗；`env clear`；席 1 拿阿波罗祝福 | 出门投票，原版门 | `F_Shop01`（`Shop`），无断言；木偶 30/30，`viewGuard` +0，本席误差 0/96 |
| F | `reset new F_Combat05 --preset P2`（`walked:4`，深度 5/4） | 同上 | `F_MiniBoss01`（`MiniBossTreant`）；20/20，+0，0/96 |
| G | `reset new G_Combat03 --preset P2`（`walked:19`，深度 20/6） | 同上 | `G_Combat12`（`GeneratedG`）；56/57，+0，0/96 |
| H（Fields） | `reset new H_Combat04 --preset P2`（`walked:26`）；`env clear` 开并清完 2 个笼子（`cages=2/2/2`）；席 1 拿两份笼中奖励 | 同上 | `H_MiniBoss01`（`MiniBossVampire`）；21/21，+0，0/96 |
| N（地表） | `reset new N_Combat01 --preset P2`（从 `N_Opening01` 走 3 间，`traits=SurfacePenalty`，载完 `granted=SurfacePenalty`）；`env clear` 清遭遇与灵塔 | 同上 | 经埃费拉回程门回到 `N_Hub`；37/37，+0，0/96 |
| O（地表） | `reset new O_MiniBoss01 --preset P2`（走 25 间，经枢纽与六座灵塔，诅咒已加） | 同上 | `O_Combat10`（`GeneratedO_Intro01`）；32/32，+0，0/96 |

**Fields 房的清场前态**（`trio env clear`，doorfid 第二段）：H 区战斗房的奖励在笼子里（每个 `CurrentRoom.CageRewards` 一个 `FieldsRewardCage`，SpawnRewardCages RoomLogic.lua:5683-5705）；被动主遭遇有 `ExitsDontRequireCompleted`，不挡出口；笼子的原版使用（`OnUsedFunctionName StartFieldsEncounter`，EncounterLogic.lua:2890-2945）开它的遭遇，清完奖励才能拿，全部笼中奖励拿完出口才开（CheckRoomExitsReady 3100-3131）。`env clear` 在有笼子的房里交替：测试包 `env cage` 用原版 `StartFieldsEncounter` 开下一个未开的笼子（同一时间只开一个，原版也拒绝并行），原版 `Kill` 逐波清它的遭遇，直到每个笼子的遭遇都完成；服务器指纹 `cages=<总数>/<已开>/<已完成>`。离线 `tests/env_cage.lua`。

### 缺口（路线外的房间，暂不实现）

桩只走两条路线（冥界 F→G→H→I，地表 N→O→P→Q，含埃费拉的小房间 `N_SubRooms`）。以下房间直载时 `derived=offroute`，不补本夜记录：

| 房间 | 进入方式（原版） | 用到它们的 M0 跳转 |
| --- | --- | --- |
| 混沌（`Chaos_*`，RoomDataChaos.lua） | 秘密门（`SecretDoorRequirements`，`ChaosUnlocked`、`NoRecentChaosEncounter`，RoomData.lua:495-514），`ChooseNextRoomData(ForceNextRoomSet = "Chaos")`（RoomLogic.lua:4875） | 4.7（混沌门，材料来源）；11.6 混沌噩梦对白链（`ChaosAboutChronosNightmare01/_B` 及其前置） |
| 异常（`Anomaly`，RoomDataAnomaly.lua） | 房间的 `DoAnomalies` 让门的目的地换成 Anomaly 组（RunLogic.lua:847-851） | M0 没有直接依赖的边 |
| 梦境夜（`Dream_*`，RoomDataDream.lua） | 十字路口的梦境门（`UseDreamRunDoor`，`IsDreamRun`、`BiomeDepthCache = 1` 的 RunOverrides，DeathLoopData.lua:7050-7068） | M0 没有直接依赖的边（2.13/6.3 的 `DreamBed01` 在 `I_PostBoss01`，是路线内的房） |

清场前态的缺口（不是选房问题，桩与出门都正常）：O 区战斗房（`O_CombatData`）是船房，`MultipleEncountersData` 按顺序开好几段遭遇（第一段是预生成的 `OEncountersIntros`），船长单位 `SpawnShipCaptainUnit`（`DieOnWheelUse`，EncounterLogic.lua:2950-2970）在用船舵时死，`trio env clear` 只逐波原版 `Kill`，做不出它们的“已清场”前态（doorfid 实机第 9 轮剩 4 个敌人）。要做时与 Fields 的笼子一样：找出船舵的原版使用并在 `env clear` 里交替调用。O 的实机边用的是 `O_MiniBoss01`；O 战斗房的出门在离线 `night_stock` 里覆盖。

要支持时：混沌与异常是“路线内某间房 + 一扇特殊门”，桩先走到那间路线房，再按那扇门的原版选法进；梦境夜要从梦境门的 `RunOverrides` 起一条单独的路线。

为什么不强制目的地或跳过断言：原版门之后的每一次选房、选遭遇都按这些记录走，补齐记录之后用的就是原版自己的选择。离线验证见 §5 `tests/night_stock.lua`。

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
| `credits=done` | `CurrentRun.PlayedTrueEnding`（`EndCreditsExitTimer`，PresentationBiomeI.lua:2465），且每个访客窗口的滚动跑完（G13，[story](story.md) §3）；另有 `credits=scroll`、`flashback=on\|none` | 已实现 |
| `vote=…` | 出门投票阶段 `exitVote phase` | 已实现 |
| `talk=…`、`talkline=<n>`、`talkview <席> <n>` | 对白状态与选项投票（D056/D057，G7） | 已实现，见 `docs/dialogue.md`；前态 `npc queue/spawn/bring` |
| 其余字段型条件（如 `RemainingClockworkGoals=0`、`SpawnRecord.SoulPylon>=6`） | `field <path> <op> <value>` | 已实现，op `== != >= <= > <` |

## 5. 测试

- `tests/milestone_state.lua`：路径/值解析、每条不变量的接受与拒绝（含整体回滚）、RunHistory 规整与缓存重算、预设链与坏预设、dump 与基底差分的往返、`State.command` 四个命令、检查点文件格式往返。
- `tests/dual_reset.lua`：`reset new` 拒绝 Hub/未知地图/违背不变量的预设（不载图）、写入落在原版 `StartNewRun` 两侧（`CreateRoom` 已看到 `GameState` 写入）、本夜记录在目标房 `CreateRoom` 之前写（`Night.forNew`）、走过之后按门的顺序建房、`reset safe` 不走、检查点写文件后在新的服务器状态（重启）里按名读回并恢复（含访客席英雄按席号映射）。
- `tests/night_stock.lua`（local 层，`tests/lib/stock_world.lua` 按引擎的 Import 顺序载入整个已安装原版脚本，引擎函数是空替身；出门用 `night_doors.lua` 的地图门）：① 修复前的 CLI 一夜（刚启动 + 旧 `enter` + 阿波罗用过）原版门全部撞 `No encounters available for F_Opening01`；② 刚启动 + `enter F_Combat01/05/12` 走出合法前缀；②b `reset safe` 走桩 + `enter`；③ P0/P1/P2 × 44 类直载房（F/G/H/I 与 N/O/P/Q 的起始、战斗、`F_Reprieve01`、小守卫、商店、PreBoss、守卫、PostBoss、区首房、`H_Bridge01`、I 区钟表房、埃费拉枢纽，地表的诅咒与六座灵塔）：`RoomHistory[1]` 是 F 起始房、深度来自 `RoomHistory`、`EnteredBiomes` 与之前各区的 `BiomesReached` 对；④ 检查点 + `enter`；每种前态从原版门出门 N 次（每次两扇门，再往后走 2 间），断言不撞原版断言、门后不是本区起始房；走的过程不调原版 `wait`、不起游戏线程。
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
| 战斗房 | F_Combat01（F_Opening01） | 地图、遭遇 `FIntroFight`、奖励类型与强制阿波罗、`NextRoomSet`、门数、英雄最大血量 | `RunDepthCache` 1/2、`BiomeDepthCache` 0/1、`RoomHistory` 0/1、前一房的 `RoomCountCache`/`RoomsEntered`；`IllegalConversationModification` true/nil（A 不是 GameStart 图） |
| 区首房 | G_Intro（F_PostBoss01） | 地图、遭遇 `Empty`、门数；`EnteredBiomes`、`BiomesReached` 已对齐（见下） | 深度、历史、前一房计数 |
| 守卫房 | F_Boss01（F_PreBoss01） | 遭遇 `BossHecate01`、掉落 `MixerFBossDrop` | 深度（`BiomeDepthCache` 0/2）、历史、前一房计数 |
| 带房间事件的区首房 | I_Intro（H_PostBoss01） | 遭遇 `Empty`、`RemainingClockworkGoals=5`（`InitClockworkGoalReward` 照常执行）；`BiomesReached` 已对齐 | 深度、历史、前一房计数 |
| 地表开场 | N_Opening01（—） | 冷启动进 N 区 Starting 房（与原版 `ChooseStartingRoom("N")` 同一个 `StartNewRun`） | 无预设时遭遇是 `OpeningEmpty`、强制奖励 `ZeusUpgrade`（原版新档没用过阿波罗）；真实地表夜要预设（至少 P1-pre），`OpeningGeneratedN` 与诅咒才出现 |

结论：直载建出的房间内容（遭遇、奖励、房间事件、下一区、门）与原版走门进入相同；不同的只是“本夜走到哪了”：深度、`RoomHistory`、前一房计数。**已对齐**：`EnteredBiomes`、`BiomeVisitOrder`、`BiomesReached`（含 `GameState.BiomeVisits`）由 `reset new` 按原版路线推导（§1“本夜位置”）。上表是 2026-12-02 推导之前的实测：当时直载非区首房 `EnteredBiomes=0`（A）而走门是 1（B），直载 G_Intro/I_Intro 的 `BiomesReached` 少前一区；推导后两边都是真实一夜的值（离线 `tests/dual_reset.lua`，原版房间数据 `tests/boss_stock.lua`，实机守卫房见 §7）。`EnteredBiomes` 不只是位置：它改变守卫内容（§7）。上表也在 doorfid 之前：当时直载没有 `RoomHistory`，深度、`RoomHistory`、前一房计数都不同。现在 `reset new` 走出原版一夜的记录（§1“合法的 RoomHistory 桩”），深度是目标房第一次能被选中的位置（`F_Combat01` 2/1、`F_PreBoss01` 12/11、`H_Bridge01` 由它自己的条件落在 H 区第 3 间之后），与走门进来的同类记录；具体房间序列是随机的一条原版路径，不与某次走门逐间相同。`RunDepthCache`/`BiomeDepthCache` 由原版 `UpdateRunHistoryCache` 按 `RoomHistory` 重算，直接写缓存没有用。（`enemies` 只是读回那一刻的 `ActiveEnemies` 数，随生成节奏变化，不作比较项。）

## 7. 守卫阶段与结算画面（M0 G8/G9）

```powershell
.\tools\h2t.ps1 trio boss status [--unit <sel>]
.\tools\h2t.ps1 trio boss hp <n|p%> [--unit <sel>] [--seat 1|2]
.\tools\h2t.ps1 trio boss phase <k> [--unit <sel>] [--seat 1|2] [--timeout s]
.\tools\h2t.ps1 trio boss kill [--unit <sel>] [--seat 1|2] [--timeout s]
.\tools\h2t.ps1 trio boss spawns [--unit <sel>] [--timeout s]
.\tools\h2t.ps1 trio screen status | screen close runclear [--timeout s]
.\tools\h2t.ps1 trio wait boss <field> <op> <value> [--unit <sel>]     # 如 stage >= 2、completed == true、runClear == true
```

- 代码：`tools/milestone/boss.lua`（服务器暂存为 `dual_boss.lua`，走 §2 的状态通道 `<id> boss ...`/`<id> screen ...`）、`tools/trio/boss.ps1`；访客读回由访客视图探针（`tools/trace/view-probe.lua`）每 0.2 s 写 `view-boss.txt`：最新快照里原版 `EnemyData[n].IsBoss` 的单位实体（权威 id、血量、最大血量、存活、木偶 id）与本机 `ActiveScreens`。都是测试工具，不进发行包（D029）。
- 提丰假死（bossmp L6）只在“对手之誓”版本存在：原版 `SetupEvents` 在 `NamedRequirements BossDifficultyActive`（ShrineLogic.lua:939：`BossDifficultyShrineUpgrade >= EnteredBiomes`）下给提丰头 `Phases = 2`，第 4 段 0 线才是换相而不是击杀；誓约下原版门进 `Q_Boss02`（克洛诺斯 793226 在场），不是 `Q_Boss01`。前态：`reset new Q_PreBoss01 --preset P2 --set GameState.ShrineUpgrades.BossDifficultyShrineUpgrade=4`，`enter Q_Boss02`。
- `boss weapon <武器名> [--unit <sel>]`（bossmp）：写原版 `enemy.ForcedNextWeapon`（EnemyAILogic.lua:1246），守卫自己的 AI 下一招用它出手。`--unit` 的名字或 id 不是守卫时，取房里同名/同 id 的存活敌人（小首领如 `FogEmitter_Elite`）。
- 选择 `--unit`：缺省 = 主守卫（组血条持有者 `GroupHealthBarOwner`，即斯库拉；否则有 `AIStages` 的；否则最大血量），`all` = 房里所有存活守卫，或单位名（`SirenDrummer`）、对象 id。主守卫死后 `status` 仍读它（死后离开 `ActiveEnemies`）。
- `--seat`：该席英雄为攻击者（`AttackerTable`，席位上下文照常生效），否则无攻击者（原版 `NonPlayerMultiplier` 只对非空攻击者生效，CombatLogic.lua:566）。

### 前态：本夜的 `EnteredBiomes`

原版的守卫难度判定 `IsBossDifficultyShrineUpgradeActive`（ShrineLogic.lua:939-963）是“`BossDifficultyShrineUpgrade`（未许愿为 0）< `EnteredBiomes` 则否，否则是”。直载非区首房在推导之前 `EnteredBiomes=0`，守卫就成了誓约（EM）版本：`StagedAI` 套用 `EMStageDataOverrides`（赫卡忒召唤 `HecateEMSpawns01`、最大血量 7250 而不是 6050；刻耳柏洛斯 0.65 线等）。实机第 2 次跑就是这样。现在 `reset new` 按原版路线补本夜位置（§1），守卫房前态不再手写 `--set`；实机脚本读回 `CurrentRun.EnteredBiomes` 确认（F 1、G 2、H 3、I 4）。

### 只走原版

不写任何阶段、血量字段；每次扣血是一次原版 `Damage`，每次转换都是原版脚本自己做的（Hades II v1.143476）：

| 环节 | 原版 |
| --- | --- |
| 一次 `Damage` 最多越过一条血线 | `Damage`/`DamageEnemy` 把伤害截到当前 `AIEndHealthThreshold` 线下 1 点（CombatLogic.lua:1229-1235、1505-1514）。`hp` 的目标在线下时停在线下 1 点，读回 `stop=line`；一次动作不会连跨两段 |
| 越线 → 下一段 | `DamageEnemy` 调 `AIHealthThresholdReached`：守卫无敌、`ReachedAIStageEnd`、唤醒 AI 线程（CombatLogic.lua:1556-1558、5098-5109）；`StagedAI` 执行下一段的 `TransitionFunction`、写 `AIStageActive`（EnemyAILogic.lua:5601-5760）。`phase <k>` 只在当前段 = k-1 且该段以血线结束时接受，然后轮询 `AIStageActive >= k` |
| 组血线（斯库拉乐队） | 同一个 `DamageEnemy` 按 `MapState.GroupHealthWaiters` 检查组血量（CombatLogic.lua:1583-1594）；`phase 2 --unit all` 让三名成员各自越过 0.5 线 |
| 线之间的目标 | `MinHealth` 是原版 `Damage` 参数（MetaUpgrades.lua:17、InteractLogic.lua:1292，DamageEnemy 1516-1518）；倍率不是 1 时按实测比例再请求（最多 8 次） |
| 多相（克洛诺斯 `Phases=2`） | `CurrentPhase < Phases` 时 0 血不击杀，原版置无敌（CombatLogic.lua:1440-1445），下一段 `ChronosPhaseTransition` 加 `CurrentPhase` 并回血（PresentationBiomeI.lua:704-716）。`phase 5` 越过第一相的 0 线；`kill` 只在最后一段（0 线且无剩余相） |
| 召唤阶段 | 赫卡忒、刻耳柏洛斯的间奏段以 `SpawnedEncounter.Completed` 结束（EnemyAILogic.lua:5823-5830）；召唤单位 `unit.Encounter == SpawnedEncounter`（EncounterLogic.lua:878/995）。`boss spawns` 用原版 `Kill` 逐波清掉直到遭遇完成或阶段推进：这是 D035 的“CLI 清怪”前态，不靠战斗 |
| 结算画面 | `OpenRunClearScreen` 在原版 `HandleScreenInput` 里等 `ScreenInputRunClear`（RunClearLogic.lua:1-238，UILogic.lua:883-931）；`screen close runclear` 把它的 `CloseButton`（RunClearData.lua:1736，`CloseRunClearScreen`）交给这个等待者，等同一次按键，然后轮询 `ActiveScreens.RunClear` 消失 |

### 守卫数据（离线读原版，`tests/boss_stock.lua`）

| 守卫 | 房间/遭遇 | 段与血线（段号:阈值） | 段间 |
| --- | --- | --- | --- |
| 赫卡忒 | F_Boss01 / BossHecate01 | 1:0.66、3:0.33、5:0 | 2、4 是召唤间奏（`HecateSpawns01/02`，召唤遭遇完成才结束） |
| 斯库拉 | G_Boss01 / BossScylla01 | 1:0.5、2:组 0.5、3:0.2、5:0 | 鼓手、键盘手各 1:0.5、2:组 0.5、3:0；斯库拉第 4 段等 `RequiredKillEnemies <= 1`（两名塞壬死亡） |
| 刻耳柏洛斯 | H_Boss01 / BossInfestedCerberus01 | 1:0.5、3:0 | 2 是随机召唤段（`CerberusSpawns01-05`，20 s 超时也结束）；M0 写的 0.65 是 EM（`EMStageDataOverrides`）的值 |
| 克洛诺斯 | I_Boss01 / BossChronos01 | 1:0.75、2:0.5、3:0.25、4:0（第一相）、5:0.5、6:0（第二相）；7、8 只在 `Phases=3` 的变体 | 5 的 `ChronosPhaseTransition` 回血、`CurrentPhase=2`；击杀后 `ChronosKillPresentation` → 结算画面 |

### 测试

- `tests/boss.lua`（offline）：选择、段结束方式、`hp` 落点（`MinHealth`、倍率重试）、越线停止、无敌时 `blocked`、`phase` 的拒绝（错段、非血线段、最后一段要用 `kill`）、多相 0 血不击杀、斯库拉 `--unit all`、`spawns` 只杀召唤遭遇的单位、死后读回、结算画面的关闭条件与按键送达。
- `tests/boss_stock.lua`（local，读已安装原版）：原版 `Damage`/`DamageEnemy`/`AIHealthThresholdReached` 在原版继承后的四位守卫数据上：越线落在线下 1 点并 `ReachedAIStageEnd`、`InvulnerableFlags.Generic`；无敌时被挡；最后一段原版 `Kill`；克洛诺斯第一相 0 血不死；斯库拉三人各越 0.5 线；四位守卫的血线表。
- `tests/trio_boss.ps1`（offline，替身服务器状态机 + 两访客文件）：`status` 解析、`phase` 等原版转换、拒绝原因透传、`wait boss`、`spawns` 逐波、访客不跟时只报那一席、`kill`、`screen close runclear`、参数检查。

### 实机结果（2026-12-02，常驻 trio，合并 purge1 后的代码，视频见 h2t-videos 页 task `boss`）

`tools/milestone/live-boss.ps1`（`trio run --owner boss --cmd "& .\tools\milestone\live-boss.ps1 -Out <dir> [-Only F,G,H,I]"`）。每位守卫五条边，均为“前态 → 一个动作 → 读回”，读回服务器 + 两访客（`view-boss.txt`）；全程 `godkeep on` + `god all lock`（守卫只打席 1，见缺口 3）。

| 边 | 前态 | 动作 | 赫卡忒 F_Boss01 | 斯库拉 G_Boss01 | 刻耳柏洛斯 H_Boss01 |
| --- | --- | --- | --- | --- | --- |
| enter | `reset new <X>_PreBoss01 --preset P2`（推导 `EnteredBiomes` 1/2/3） | `trio enter <X>_Boss01`（原版门） | `BossHecate01`，6050/6050，第 1 段（线 1:0.66、3:0.33、5:0）；两访客同血 | `BossScylla01`，斯库拉 7750、鼓手 7100、键盘手 5100，第 1 段；两访客三名成员同血 | `BossInfestedCerberus01`，21500，第 1 段（1:0.5、3:0）；两访客同血 |
| 检查点 | enter 的后态 | `trio checkpoint save boss<X>` | `bossF` `stored=file` | `bossG` `stored=file` | `bossH` `stored=file` |
| direct | 冷启动 + P2 | `reset new <X>_Boss01` | 同遭遇、同最大血量与血线（只差深度 1/0 与 2/2） | 同 | 同 |
| line | `reset boss<X>`（第 1 段满血） | `boss phase 2`（斯库拉 `--unit all`） | 6050→3992（0.66 线下 1 点），93 ms 后第 2 段：召唤 `HecateSpawns01`、无敌；两访客 3992 | 三人各到自己 0.5 线下 1 点（3874/3549/2549），组血量越线，500 ms 后第 2 段（`group:0.5`）；两访客三人同血 | 21500→10749，63 ms 后第 2 段：召唤 `CerberusSpawns05`；两访客 10749 |
| kill | `reset boss<X>` + CLI 推进到最后一段（越线、`boss spawns` 原版 `Kill` 召唤、斯库拉第 4 段杀两名塞壬） | `boss kill` | 死亡；遭遇完成；`GameState.EncountersCompletedCache.BossHecate01` 1→2，`EnemyKills.Hecate` 本夜 1/终身 2；`MixerFBossDrop` 在场；两访客显示死亡 | 同（`BossScylla01` 1→2，`MixerGBossDrop`） | 同（`BossInfestedCerberus01` 1→2，`MixerHBossDrop`） |
| drop | 掉落在场 | `reward take 1 <id>` | 席 1 `MixerFBoss` nil→1，出口解锁；席 2 无 | 席 1 `MixerGBoss` 1，出口解锁；席 2 无 | 席 1 `MixerHBoss` 1，出口解锁；席 2 无 |

克洛诺斯（I_Boss01，单独一轮，同一合并代码）：

| 边 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| enter | `reset new I_PreBoss01 --preset P2`（推导 `EnteredBiomes=4`，`BiomesReached` F/G/H） | `trio enter I_Boss01` | `BossChronos01`，20000/20000，第 1 段，第 1/2 相（线 1:0.75、2:0.5、3:0.25、4:0、5:0.5、6:0）；两访客同血；`bossI` `stored=file` |
| direct | 冷启动 + P2 | `reset new I_Boss01` | `BossChronos01`（推导前是誓约 `BossChronos02`），同最大血量与血线 |
| line | `reset bossI` | `boss phase 2` | 20000→14999，92 ms 后第 2 段（0.5）；两访客 14999 |
| kill | `reset bossI` + CLI 推进到第 6 段（第 4 段 0 血不死、`ChronosPhaseTransition` 回血到 16000、第 2 相） | `boss kill` | 死亡；`CurrentRun.Cleared=true`（`RecordRunCleared`），`EnemyKills.Chronos` 本夜 1/终身 2，结算画面打开（`RunClear`+`TraitTrayScreen`）；此时遭遇**尚未**完成、无掉落（原版在画面关闭后才继续） |
| runclear | kill 的后态，画面打开 | `screen close runclear` | 画面与饰品栏关闭；遭遇完成，`GameState.EncountersCompletedCache.BossChronos01` 1→2，`ClearedRunsCache`/`ClearedUnderworldRunsCache` 2（`BiomesReached.F` 推导后记为冥界通关），`MixerIBossDrop` 在场；两访客 `ActiveScreens` 空（缺口 2） |
| drop | 掉落在场 | `reward take 1 <id>` | 席 1 `MixerIBoss` 0→1，出口解锁；席 2 无 |

**访客呈现**：合并 purge1 后曾有回归（两访客 `View.update` 每帧抛 `Optional has no value`，视图无木偶），purge1-fix（h2t-development 75e2f05）修复后整轮重跑（`boss-FGHI` 03:34，0 失败）。`view-boss.txt` 头部增加访客视图的木偶数与 `View.update` 错误计数，每条边按席检查：

| 边 | 两访客读回（四位守卫全部通过） |
| --- | --- |
| enter | 守卫木偶在视图里（`puppet=1000001`，视图木偶 3–33 个），hp 与服务器相同（6050 / 7750 / 21500 / 20000），血线段 0 |
| line | hp 与服务器越线后相同（3992 / 3874 / 10749 / 14999），血线段 1（访客只有 hp，没有服务器的段字段；段 = hp 在第几条血线以下，由同一血线表算） |
| kill | 守卫从访客视图消失或不再存活 |
| 全程 | `View.update` 错误增量 0 |

调试过程（每次都录像发布）：第 2 次赫卡忒是誓约版本（`EnteredBiomes=0`，见上节，改为 `reset new` 推导）；击杀前态曾因召唤段与第 4 段本身无敌而卡住（前态构造顺序，已改）；原版 `Kill` 在死亡演出里等待，必须在原版 `thread()` 里调（`attempt to yield from outside a coroutine`）；按名字读回死后的守卫；克洛诺斯直载曾选到 `BossChronos02`（推导写在 `CreateRoom` 之后，已提前）；结算画面打开演出期间 `KeepOpen=false`，关闭要重试到它接受输入。

### 缺口（不在本任务改 src，交给对应任务）

1. **D058-3 守卫材料每席一份**（perseat）：原版只生成一个 `Mixer?BossDrop`（RoomData `ForcedReward`，如 RoomDataF.lua:2090），`UseConsumableItem` 给 `GameState.Resources`，也就是 `CurrentRun.Hero` 那一席；实机席 1 +1，席 2 既无钱包也无份额。
2. **D061-2 结算画面每席关闭 + D039 规则继续**（guestui/dialog）：结算画面只在服务器（原版 `OpenRunClearScreen`），两访客 `ActiveScreens` 为空（`view-boss.txt screens=none`），快照里没有画面状态、也没有访客的关闭输入。现在 `trio screen close runclear` 关闭服务器那一个；要做的是：画面状态进快照（D041），每席在自己窗口打开/关闭，首个关闭开始 D039 计时，全员关闭或到点时服务器走原版关闭（`CloseRunClearScreen` 之后遭遇才完成、掉落才出现）。
3. **P5 守卫选目标**：原版 AI 只认 `CurrentRun.Hero`：`GetTargetId` 的 `TargetPlayerIfNoTarget`（EnemyAILogic.lua:5590-5592）、`StagedAI` 在 `CurrentRun.Hero.IsDead` 时整段停止（EnemyAILogic.lua:5603-5607）。席 2 不会被守卫当目标，席 1 倒下守卫 AI 停。
4. **访客守卫血条**（guestui）：快照带守卫的 `hp/mhp`（两访客读回一致），但访客视图没有原版 Boss 血条（`UseBossHealthBar`，`CreateBossHealthBar`）与阶段动画的呈现。
5. **房间中途检查点**（M0 缺机制）：击杀前态每次从房间入口检查点用 CLI 推进（越线、清召唤），可重复，但每次 1–2 分钟；中途检查点能把它变成一次恢复。
6. **人数缩放**（scale，D058-7）：已实现（`docs/scale.md`）。trio 两席在线开战时守卫与敌人的最大血量是原版的 1.5 倍（`config.scale.hp[2]`，D086：按开战时人数锁定）；阶段血线是百分比，`boss hp <p%>`/`phase` 不受影响；比较绝对血量时读 `trio scale status` 的 `base`（原版值）与 `k`。
