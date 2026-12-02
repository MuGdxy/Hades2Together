# Milestone 跳转清单（M0，D059）

离线调研：未启动、未连接游戏，未拿 trio 锁，未改 `src/`。这份文档是 milestone 的蓝图。milestone 指在常驻 trio（专用服务器 `serve` 加两名对等访客 `play`）上，从新存档到片尾和尾声，逐个跳转做确定性验证。

**事实来源**：本机 Steam v1.143476 的原版脚本 `C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts`。下文 `文件.lua:行` 都指这里的文件，行号对应该版本。

**参考资料**：astra 的 13 章节目录、`docs/campaign-*.md` 和 `tools/campaign/*.py` 只作线索（D050），用到的原版事实都回原版脚本重新核对过。核对中发现的偏差列在 §6。

**未定的标注**：原版脚本没写明、要看引擎行为的地方，写作 **待实机确认**。需要用户或 lead 定的地方，写作 **待定**。

记号：

- **前态**：CLI 写入的原版字段，或要恢复的检查点。
- **动作**：一个原版函数或交互，由 CLI 触发。
- **后态**：带超时轮询读回（D053）。分三端：服务器（权威）、G1（席 1 访客）、G2（席 2 访客）。
- **必经**：原版主线不可绕过。
- **抽样**：可选内容，或同一模板的重复实例，抽一个代表即可。
- 依赖的计划任务沿用 plan.json 的 id：`p3`/`p4`/`p5`/`p7`/`perseat`/`dialog`/`scale`/`authweb`。现有 CLI 做不到、计划里也没有的，写成 **缺机制：xxx**，汇总在 §5。

---

## 0. 测试原则落到本清单

1. **每行是一条边**：前态 → 一个原版动作 → 后态（D035）。整条主线等于按 §2 的顺序把边串起来。验收时每条边都单独跑：先造前态，不靠前一条边真实跑出来的结果。
2. **前态只有两种来源**：CLI 写入原版字段，或恢复检查点（D054 中的 D035 补充）。与被测对象无关的过程，在前态里排除掉。例如：
   - 测领奖时，前态写“已见过该神”。
   - 测釜购买时，前态直接写好材料，不去采集。
   - 测守卫胜利时，前态直接是守卫房的检查点，不去走前面的房间。
3. **跨房和携带**都从“已持有”的前态出发。例如矛之精华已在世界库存，再测止风购买。
4. **只轮询状态**：一律用 `trio wait <条件> --timeout`，不用固定等待（D053）。原版演出本身要的时长（对白语音、片尾歌曲）照实标出，等待条件仍按状态写。
5. **三端读回**（D038）：服务器读原版字段；两名访客读自己的 `view status` / 快照投影（房间实例、位置、界面、本席资源），截图只作附件。
6. **原版字段写入要守住不变量**（D035 成立条件②）。已知的几条：
   - `CompletedRunsCache` 由 `#GameState.RunHistory` 重算（`RunLogic.lua:1940-1942`、`1848-1849`）。前态要写入相同数量的 `RunHistory` 桩，不能只写计数。
   - 购买咒语前，`WorldUpgradesViewed[name]` 必须已为真（`GhostAdminLogic.lua:550` 的 DebugAssert）。
   - 对白记录要同时写 `GameState.TextLinesRecord` 和与之一致的 `CurrentRun` 记录：原版两处一起写（`NarrativeLogic.lua:356-361`），部分判定读的是 `CurrentRun`（例如 `QuestData.lua:166-171`）。

---

## 1. 主线骨架（原版必经）

### 1.1 一页总览

```
S0 新档开场 ─ F_Opening01(OpeningEmpty) → F_Combat01(FIntroFight+强制阿波罗) → … → 首次死亡/击败赫卡忒 → Hub_Main
S1 十字路口 ─ Hub_Main → Hub_PreRun → 冥界门(UseEscapeDoor F) → 第二夜（釜自此解锁）
S2 冥界一夜 ─ F(赫卡忒) → G(斯库拉) → H(刻耳柏洛斯, 奖励笼) → I(发条目标 → 克洛诺斯) → I_PostBoss01(床→镜→扎格列欧斯) → KillHero → Hub
S3 地表开门 ─ 赫尔墨斯首次拾取 → HecateAboutHermes01 → 釜:暗影(烹饪 12) → 领取暗影 → 釜:AltRunDoor → 地表门
S4 莫洛斯与解咒 ─ 釜:QuestLog → 死亡:MorosGrantsQuestLog → 查看 QuestUnlockMoros → 釜:MorosUnlock → 死亡:MorosSecondAppearance
                 → 带诅咒死亡:MorosGrantsSurfacePenaltyCure01 → 釜:SurfacePenaltyCure
S5 地表一夜 ─ N(6 灵魂塔 → 波吕斐摩斯) → O(船舵 → 厄里斯) → P(普罗米修斯) → Q(提丰) → Q_Story01(宙斯, EndRunBoon) → KillHero → Hub
S6 扎格列欧斯链与矛 ─ I_Story01 → ZagreusPastMeeting02…04_3 → 05 那一夜：床 → 矛(HadesSpearPoints) → 镜 → 05；宫殿 ZeusPalaceMeeting02
S7 止风 ─ HecateAboutTyphonFight03/_B → HecateAboutStormStop01 → 釜:StormStop → 止风提丰 → MixerMythic
S8 止时 ─ ChronosBossWonAgainstHim01 → 釜:TimeStop（出口在可买未买时被锁）
S9 终局 ─ 最终克洛诺斯(无限死亡抗拒) → I_PostBoss01 → ZagreusPastMeeting06 → I_ChronosFlashback01 → I_DeathAreaRestored → SeleneTrueEnding01
S10 片尾 ─ EndCredits01(TrueEndingFinale01) → EndCreditsExitTimer(ReachedTrueEnding) → Kill → Hub
S11 尾声 ─ 结局后支线与礼物线 → MorosAboutEpilogueProgress01 → G 区连续三房 BlockDeath → 死亡:FatesEpilogue01
```

### 1.2 各段门槛与原版判定

**S0 新档开场**

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| 新档起点 | `GameState == nil` 时，加载钩子调 `StartNewGame(地图)`，其中 `GameState = {}` → `GameStateInit` → `StartNewRun(nil,{RoomName=地图, StartingBiome="F"})`。只有 `F_Opening01` 带 `GameStart = true`；地图不带它时，存档被禁用。引擎是否总从 `F_Opening01` 起：**待实机确认**（exe 里有该字符串） | `RoomLogic.lua:147-155`、`RunLogic.lua:312-325`、`RoomDataF.lua:372` |
| 开场遭遇 | `OpeningEmpty` 在 `UseRecord.ApolloUpgrade` 为假时 `AlwaysForce`，不生成奖励 | `EncounterData.lua:435-470` |
| 第一场战斗 | `F_Combat01` 的 `ForceIfEncounterNotCompleted="FIntroFight"`，强制奖励阿波罗。`FIntroFight` 在 `TextLinesRecord.ApolloFirstPickUp` 出现前一直 `AlwaysForce` | `RoomDataF.lua:1278,1283-1298`、`EncounterData.lua:515-523` |
| 首夜结束 | 首夜没有脚本化死亡：死亡（`KillHero`）回 `Hub_Main`，打赢赫卡忒也是合法路径（`HecateFirstMeeting_B` 需 `CurrentRun.EnemyKills.Hecate`） | `DeathLoopLogic.lua:2-248`、`NPCData_Hecate.lua:599-621` |
| “开场完成”的记录 | `EncountersCompletedCache.OpeningEmpty/FIntroFight`、`UseRecord.ApolloUpgrade`、`TextLinesRecord.ApolloFirstPickUp`、`RoomCountCache.F_Opening01` | `RoomLogic.lua:1921-1927`、`NarrativeLogic.lua:356` |

**S1 十字路口**

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| Hub 地图 | `GameData.HubMapName="Hub_Main"`。`Hub_Main` 加载时走 `StartDeathLoop` → `DeathAreaRoomTransition`，设 `CurrentHubRoom` | `DeathLoopData.lua:1,104-117`、`DeathLoopLogic.lua:268-396`、`RoomLogic.lua:248-255` |
| Hub_Main → Hub_PreRun | 对象 391697 调 `DeathAreaSwitchRoom{Name="Hub_PreRun"}`。以下情况出口被锁：`BlockHubExitForNarrative` 有排队的剧情事件（`GameData.BlockPreRunExitDoorEvents`，例如 `HecateAboutChronosBossW01`）；止时咒语买得起但还没买 | `DeathLoopData.lua:4464-4504`、`NarrativeData.lua:8286-8293` |
| 开新一夜 | 冥界门 420947 调 `UseEscapeDoor{StartingBiome="F"}`。地表门 555784 调 `UseEscapeDoor{StartingBiome="N"}`，需要 `WorldUpgrades.WorldUpgradeAltRunDoor` 且不满足 `SurfaceRouteLockedByTyphonKill`。`StartOver` 依次做 `EndRun`（RunHistory +1、`CompletedRunsCache` 重算）、`StartNewRun`、`LoadMap` | `DeathLoopData.lua:6882-6889,6945-6961`、`DeathLoopLogic.lua:524-609`、`RunLogic.lua:1848-1849` |
| 釜可用 | 釜 558175 在 `CompletedRunsCache <= 0` 时为 `SetupCauldronLocked`，所以首次回 Hub 时锁着，第二夜开始后解锁 | `DeathLoopData.lua:3970-3997` |
| 死亡回营 | `KillHero` 依次：`RecordRunStats`（未 Cleared 时）、`DeathPresentation`（莫洛斯等死亡对白在这里）、清零局内资源、`RequestSave`、`LoadMap(deathMap)`。`deathMap` 默认 `Hub_Main`，有覆盖规则（回忆地图等）。`PlayedTrueEnding` 时跳过普通死亡演出 | `DeathLoopLogic.lua:2-248,103`、`RoomPresentation.lua:1228,1631,1676-1682` |

**S2 冥界一夜**

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| 选房 | 选房用 `ChooseNextRoomData`，优先级依次为：`ForceNextRoomSet`/`NextRoomSet`、`LinkedRoom(s)`、`RoomSets[set]` 经 `IsRoomEligible` 筛选后取 `IsRoomForced` 为真者。有 `NextRoomSet` 的房间之后，`BiomeDepth` 归零 | `RunLogic.lua:782-1015,1893-1910` |
| F 厄瑞玻斯 | 小首领在深度 4–6 强制出现；`F_PreBoss01` 在深度 10 强制出现，链到 `F_Boss01/02`；`F_PostBoss01` 的 `NextRoomSet={"G"}` | `RoomDataF.lua:1061,1921-1955,2522-2542` |
| G 大洋 | `G_Intro` → … → `G_PreBoss01`（深度 8）→ `G_Boss01/02` → `G_PostBoss01`（`NextRoomSet={"H"}`）。额外出口的 `EncounterCost` 是可选的 | `RoomDataG.lua:420-426,1022-1038,1292-1347,2097`、`RoomLogic.lua:762-806,4136-4157` |
| H 原野 | 战斗房 `NoReward`，开场时 `SpawnRewardCages`，每扇门 2–3 个笼子。用笼子调 `StartFieldsEncounter`。笼中奖励是房间必需对象，不领出口不开（`ExitBlockedByFieldsLoot`）。两间战斗房后强制 `H_Bridge01`；4 间及以上后强制 `H_PreBoss01`。`H_PostBoss01` 链到 `I_Intro` | `RoomDataH.lua:480-481,787-858,1269-1296,1852-1882,2161-2182,2202`、`RoomLogic.lua:5683-5756`、`EncounterLogic.lua:2890-2948`、`ObstacleDataH.lua:14,373-376` |
| I 塔耳塔罗斯 | `I_Intro` 调 `InitClockworkGoalReward{GoalRewards=5}`。战斗房 `ForcedFirstReward="ClockworkGoal"`，没有祝福。`RemainingClockworkGoals<=0` 且未达真结局时，`I_PreBoss01` 才可选，它链到 `I_Boss01` | `RoomDataI.lua:439-509,795-836,2471-2490`、`RewardLogic.lua:277-287` |
| 四守卫 | 见下表 | — |
| 首胜克洛诺斯之后 | 克洛诺斯被击杀后：结束对白 → 开门 625868 → `OpenRunClearScreen` → `RecordRunCleared`（`CurrentRun.Cleared=true`，`ClearedRunsCache` 等加一）。之后进 `I_PostBoss01`，次序为床 `DreamBed01` → 镜 `NightMirror01`（需本夜用过床）→ `ZagreusPastFirstMeeting`，最后一句 `KillHero`。房内可见的出口是假的 | `PresentationBiomeI.lua:11-155`、`RunClearLogic.lua:1-24`、`RunLogic.lua:2037-2081`、`RoomDataI.lua:3451-3720`、`NPCData.lua:7785-7891` |
| 回营后的阻塞 | `HecateAboutChronosBossW01` 需要 `CurrentRun.EnemyKills.Chronos` 和 `ZagreusPastFirstMeeting`，在 `BlockPreRunExitDoorEvents` 里：不说完，Hub_PreRun 出口不开 | `NPCData_Hecate.lua:2576-2622`、`NarrativeData.lua:8286-8293` |

| 守卫 | 房间与遭遇 | 阶段 | 掉落 | 出处 |
| --- | --- | --- | --- | --- |
| 赫卡忒 | `F_Boss01/02`，`BossHecate01/02` | AI 段 0.66 / 0.33，伴随召唤；首胜有 `HecateBossOutro01` | `MixerFBossDrop` → `MixerFBoss` | `RoomDataF.lua:2019-2090,2271-2344`、`EnemyData_Hecate.lua:285-407,4696` |
| 斯库拉 | `G_Boss01/02`，`BossScylla01/02`，与塞壬共用组合血条 | 0.5 / 0.2；结束对白键未找到，**待实机确认** | `MixerGBossDrop`（`UseScyllaPearl`） | `RoomDataG.lua:625-649,845-871`、`EncounterData_Boss.lua:772-830`、`EnemyData_Scylla.lua:325-622` |
| 刻耳柏洛斯 | `H_Boss01/02`，`BossInfestedCerberus01/02` | 0.65 / 0.5；`CerberusBossOutro01` | `MixerHBossDrop` | `RoomDataH.lua:1460-1484,1675-1704`、`EnemyData_InfestedCerberus.lua:170-486,737` |
| 克洛诺斯 | `I_Boss01`，`BossChronos01/02` | `Phases=2`，血线 0.75 / 0.5 / 0.25；`ChronosBossOutro01`；结算画面 | `MixerIBossDrop` → `MixerIBoss`（黄道沙） | `RoomDataI.lua:1200-1260`、`EncounterData_Boss.lua:712-752`、`EnemyData_Chronos.lua:18,3584` |

01 和 02 两个版本由 `BossDifficultyActive` 决定（`RequirementsData.lua:2587-2592`）。主线用 01。

**S3 地表开门**

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| 赫尔墨斯 | 厄瑞玻斯开场房的强制奖励 `SpawnHermesInPerson`，条件是 `RoomCountCache.G_Intro>=2`、用过宙斯、从未用过赫尔墨斯。首次拾取对白 `HermesFirstPickUp`，记 `UseRecord.HermesUpgrade` | `RoomDataF.lua:584-611`、`NPCData_Hermes.lua:227-238` |
| 炼金解锁 | Hub 的 `HecateAboutHermes01` 需 `UseRecord.HermesUpgrade`、没说过 `HecateBossAboutHermes01/02`、不在 `HecateMissing`。另一条路是守卫战开场的 `HecateBossAboutHermes01` → `02`。`AlchemyUnlocked` 等于两者之一已说过 | `NPCData_Hecate.lua:3269-3299`、`EnemyData_Hecate.lua:3138-3184`、`RequirementsData.lua:563-568` |
| 暗影 | `WorldUpgradeMixerShadow`：命运布 3、灰 30、灵魂 30，需 `AlchemyUnlocked`，可重复。`CookTime = 12`：每进一间本夜没进过的房，`GamePhaseTick` → `CookTimeTick` 减 1。归零后用釜，经 `UseCauldronCookComplete` 得 `MixerShadow` +1 | `WorldUpgradeData.lua:3621-3644`、`GhostAdminLogic.lua:521-527,676-718`、`RoomLogic.lua:4207-4208`、`DeathLoopLogic.lua:776-780` |
| 地表门咒语 | `WorldUpgradeAltRunDoor`：摩利 3、余烬 `MixerFBoss` 1、暗影 1，前置同上，立即揭示 | `WorldUpgradeData.lua:433-451` |
| 购买函数 | 釜按钮调 `HandleGhostAdminPurchase`：先 `HasResources`；扣料在演出 `CauldronResourceSpendPresentation` 里调 `SpendResource`；然后 `AddWorldUpgrade` 设 `WorldUpgrades`/`WorldUpgradesAdded`（GameState 与 CurrentRun 都设）；最后 `DoGhostAdminPurchase` 跑激活与烹饪 | `GhostAdminLogic.lua:477-557`、`GhostAdminPresentation.lua:140-194` |
| 揭示限制 | 每类每夜最多揭示 3 个，`AlwaysRevealImmediately` 例外 | `GhostAdminData.lua:171`、`GhostAdminLogic.lua:175,242` |
| 诅咒 | `N_Opening01` 的 `OpeningGeneratedN` 在 `WorldUpgrades.WorldUpgradeSurfacePenaltyCure` 为假时 `AddTraitToHeroSource{SurfacePenalty}`。效果是每 5 s 一次递增伤害（`PureDamage`，不触发死亡抗拒），累计值 `CurrentRun.SurfacePenaltyCumulativeDamage` 跨房保留 | `EncounterData_Opening.lua:30-52`、`TraitData.lua:1215-1234`、`MetaUpgrades.lua:49-66` |

**S4 莫洛斯与解咒**

莫洛斯只在死亡演出里出现：`DeathPresentation` → `DoomAppearancePresentation`，按优先级选句（`RoomPresentation.lua:1631,1676-1682`、`NarrativeData.lua:1335-1341`）。

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| 命运之书 | `WorldUpgradeQuestLog`：摩利 2、灰 2、银 1，无前置。之后死一次播 `MorosGrantsQuestLog`（需 `WorldUpgradesAdded.WorldUpgradeQuestLog`）。`QuestLogUnlocked` 等于两者都有 | `WorldUpgradeData.lua:153-168`、`NPCData_Moros.lua:292-301`、`RequirementsData.lua:93-101` |
| 查看任务 | `QuestUnlockMoros` 只在 `CurrentRun.TextLinesRecord` 里没有 `MorosGrantsQuestLog` 时列出，查看后写 `GameState.QuestsViewed`。所以要在播完那一夜之后的下一次回营才能看（**待实机确认**） | `QuestData.lua:166-171`、`QuestPresentation.lua:112` |
| 莫洛斯入驻 | `WorldUpgradeMorosUnlock`：命运布 3、颠茄 1，需 `QuestsViewed.QuestUnlockMoros`，立即揭示。之后死一次播 `MorosSecondAppearance` | `WorldUpgradeData.lua:226-242`、`NPCData_Moros.lua:332-341` |
| 解咒对白 | `MorosGrantsSurfacePenaltyCure01` 的条件 `MorosFirstSurfaceAppearance`：英雄带 `SurfacePenalty`、已说过 `MorosSecondAppearance`、本夜没买 MorosUnlock。死因不限 | `NPCData_Moros.lua:371-377`、`RequirementsData.lua:604-618` |
| 解咒 | `WorldUpgradeSurfacePenaltyCure`：莲花、颠茄、苔藓、丘脑各 2，需上一条对白 | `WorldUpgradeData.lua:509-526` |
| 材料（不是门槛） | 丘脑只来自混沌种子（铲子，`ToolShovel` 需 `WorldUpgradeToolsShop`）。进混沌需 `ChaosUnlocked`（用过赫尔墨斯、身上无诅咒）。颠茄来自花园（`WorldUpgradeGarden` 需累计摩利 ≥6）。苔藓来自埃费拉采集点 | `GardenData.lua:161-171,304-314`、`HarvestData.lua:97-113,204-224`、`RequirementsData.lua:1400-1411`、`WorldUpgradeData.lua:2493-2534`、`WeaponShopData.lua:3156-3215,3777-3784` |

**S5 地表一夜**

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| 入口 | 地表门 → `ChooseStartingRoom` 选 N 区唯一 `Starting` 房 `N_Opening01` → `N_PreHub01` → `N_Hub` | `RunLogic.lua:535-557`、`RoomDataN.lua:423-436,860` |
| 灵魂塔 | N 侧房各生成一座 `SoulPylon`（260 HP，房间必需对象）。`CurrentRun.SpawnRecord.SoulPylon>=6` 时，守卫门 `EphyraExitBossDoor` 可用（`ForceRoomName="N_PreBoss01"`），Hub 屏障同时撤销。`N_PreBoss01` 需 `CurrentRun.RoomCountCache.N_Hub` | `RoomDataN.lua:376-379,1098-1100,1251-1274,2035-2040`、`EnemyData_Traps.lua:1333-1342`、`ObstacleDataN.lua:130-141` |
| 波吕斐摩斯 | `N_Boss01`，`BossPolyphemus01`，`MixerNBossDrop` → `N_PostBoss01` → O | `RoomDataN.lua:2249-2250,2548` |
| 船舵 | O 的战斗房等玩家用 `ShipsSteeringWheel` 选下一奖励；`O_PreBoss01` 在深度 7 | `RoomLogic.lua:1375-1476`、`ObstacleDataO.lua:14-19`、`RoomDataO.lua:850-853` |
| 厄里斯 | `O_Boss01`，`BossEris01`，`MixerOBossDrop` → P | `RoomDataO.lua:1056-1057,1432` |
| 普罗米修斯 | `P_Boss01`，`BossPrometheus01`，`MixerPBossDrop` → Q | `RoomDataP.lua:749-751,1000-1001,1461`、`EncounterData_Boss.lua:976-1012` |
| 提丰 | `Q_Boss01`，`BossTyphonHead01`，`MixerQBossDrop`。击杀 → `OpenRunClearScreen`；离开时 `SetupHeroForEnding`（清祝福、回满血）→ `Q_PostBoss01` → `Q_Story01` | `RoomDataQ.lua:2003-2047,2583,2882`、`PresentationBiomeQ.lua:1-43`、`RoomLogic.lua:2716-2720` |
| 宫殿回营 | 宙斯 `ZeusPalaceFirstMeeting`，没用过赫拉时是 `ZeusPalaceFirstMeetingAlt`。说过之后，`EndRunBoon`（792347）→ `UseDummyLoot` → `PalaceBoonExit01` → `KillHero` → 回营。`EndRunBoon` 可用的条件：用过宙斯（或 `NPC_Chronos_02`），有得墨忒耳时也要用过她 | `NPCData.lua:9490-9576`、`RoomDataQ.lua:3024-3099`、`PresentationBiomeQ.lua:2765-2772` |

**S6 扎格列欧斯链与矛**（全部在 `I_PostBoss01`，每次进房按优先级挑一场会面：`RoomDataI.lua:3505-3533`）

| 会面 | 条件 | 出处 |
| --- | --- | --- |
| `ZagreusPastFirstMeeting`、`02`、`02_2` | 无 | `NPCData.lua:7785,7904,7989` |
| `03` | `GameState.RoomsEntered.I_Story01`。`I_Story01` 是首胜克洛诺斯后、本房只提供一扇门时的强制房 | `NPCData.lua:8085-8089`、`RoomDataI.lua:3026,3159-3173` |
| `04`、`04_2`、`04_3` | 03 → 04_2（且无 05）→ 04_3 | `NPCData.lua:8156-8327` |
| `05` | 04_3，且**没买**止风 | `NPCData.lua:8414-8422` |
| 矛 `HadesSpear01` | 只在“有 04_3、无 05”这一夜生成。使用 → `UseHadesSpearPresentation` → `HadesSpearPoints` +1。矛在场且没用时，镜子不可用，所以这一夜的次序固定为床 → 矛 → 镜 → 05 | `RoomDataI.lua:3571-3589,3612-3626`、`PresentationBiomeI.lua:1156`、`EventPresentation.lua:1966` |
| 每场会面 | `PlayOnce`；05 及以前的会面最后一句都是 `KillHero`，所以每场会面要单独打赢一次克洛诺斯。脚本注释把 06 列为“最早第 9 次” | `NPCData.lua:7889,8503,11868-11992` |
| `ZeusPalaceMeeting02` | 无额外条件，宙斯的第二次宫殿会面，所以要第二次打赢提丰 | `NPCData.lua:9640-9645`、`NarrativeData.lua:7622-7633` |

**S7 止风**

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| `HecateAboutTyphonFight03` | Hub 句。条件：没买止风；本夜进过 `Q_Boss01/02` 且 `CurrentRun.Cleared`；`GameState.EnemyKills.TyphonHead>=2`；`Resources.MixerQBoss>=1` | `NPCData_Hecate.lua:2209-2233` |
| `HecateAboutTyphonFight03_B` | 另一条路：提丰只杀过 1 次，且 `RoomsEntered.Q_Boss01>1` | `NPCData_Hecate.lua:2268-2292` |
| `HecateAboutStormStop01` | 条件：`ZagreusPastMeeting02` 与 `ZeusPalaceMeeting02` 都说过；本夜进过 `Q_Boss01/Q_Boss02/I_Boss01`；03 或 03_B 说过 | `NPCData_Hecate.lua:6233-6273` |
| 止风 | `WorldUpgradeStormStop`：黄道沙 `MixerIBoss` 1、虚空镜 `MixerQBoss` 4、矛之精华 `HadesSpearPoints` 1，需上一条对白，立即揭示 | `WorldUpgradeData.lua:370-400` |
| 止风后的提丰 | 提丰得特殊击杀（`EnemyData_TyphonHead.lua:23-31`）。`CheckTyphonReward` 只在 `WorldUpgradesAdded.WorldUpgradeStormStop` 为真且 `TyphonDefeatedWithStormStop` 为假时生成 `MixerMythicDrop`，并置 `TyphonDefeatedWithStormStop`。此后地表门被 `SurfaceRouteLockedByTyphonKill` 锁住，直到真结局 | `PresentationBiomeQ.lua:2400-2421`、`RoomDataQ.lua:2012-2023`、`RequirementsData.lua:3250-3256`、`DeathLoopData.lua:6945-6961` |

**S8 止时**

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| `ChronosBossWonAgainstHim01` | 克洛诺斯守卫战的开场句，条件 `LastBossHealthBarRecord.Chronos<=0`，也就是上次打赢过 | `EnemyData_Chronos.lua:1817-1830` |
| 止时 | `WorldUpgradeTimeStop`：黄道沙 7、神话材料 `MixerMythic` 1。需 `ChronosBossWonAgainstHim01` 与累计黄道沙 ≥1。`MixerMythic` 的唯一来源是 `CheckTyphonReward` | `WorldUpgradeData.lua:298-334`、`ConsumableData.lua:2038-2043` |
| 出口锁 | 止时买得起但没买时，Hub_PreRun 出口被锁 | `DeathLoopData.lua:4488-4504` |

**S9 终局**（`I_DeathAreaRestored` 属于 I 区的房间，不是 Hub）

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| 最终克洛诺斯 | 同一个 `I_Boss01`/`BossChronos01`。差别在第 3 段：满足 `InfiniteChronosDeathDefiance`（买了止时且未达真结局）时置 `SessionMapState.InfiniteDeathDefiance`，英雄死亡抗拒无限，每次抗拒回 90% 血和法力，出伤 ×1.3 | `PresentationBiomeI.lua:875-877`、`RequirementsData.lua:2631-2639`、`CombatLogic.lua:2293-2302` |
| `ZagreusPastMeeting06` | 需：买了止时；04_2、04_3、05 都说过；没说过 06_B。句中先调 `BedroomToChronosSanctumPresentation`，后调 `ChronosSanctumExitPresentation`，后者建房并载入 `I_ChronosFlashback01` | `NPCData.lua:8519-8534,8590,8684`、`PresentationBiomeI.lua:1577-1580` |
| 回忆 | 玩家扮演克洛诺斯（`SetupFlashback03`）。`HadesHideAndSeek01` 开厨房；`MelinoeHideAndSeek01` → `MelBackToBedroomPresentation`；出口门 420896 → `I_DeathAreaRestored` | `RoomDataI.lua:3855-4026`、`FlashbackPresentation.lua:357,489-538`、`NPCData_Hades.lua:5584,5616`、`NPCData.lua:11347,11447` |
| 恢复之家 | 依次：`TrueEnding01`（赫卡忒突发事件）→ 用对象 774464（`UseFamilyRescue`）→ `TrueEnding02` → `DeathAreaRestorationPresentation`。走廊 1 在扎格列欧斯、阿基里斯、刻耳柏洛斯、珀耳塞福涅四句后开；走廊 2 在 `HadesTrueEnding01` 后开 | `EncounterData_Story.lua:2417-2570`、`RoomDataI.lua:4028-4333`、`PresentationBiomeI.lua:1838-2090` |
| 进片尾 | `SeleneTrueEnding01` 最后一句 `DeathAreaRestoredToCreditsPresentation` → 建房并载入 `EndCredits01` | `NPCData_Selene.lua:251-394`、`PresentationBiomeI.lua:2198-2212` |

**S10 片尾**

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| 片尾房 | `EndCredits01`，遭遇 `Story_EndCredits`。先播 `TrueEndingFinale01`（`SessionMapState.SkipCreditsPreamble` 时跳过），再 `EndingCreditsPresentation` | `RoomDataI.lua:4442-4464`、`EncounterData_Story.lua:2612-2699`、`PresentationBiomeI.lua:2346-2371` |
| 结束 | `EndCreditsExitTimer` 依次：等歌曲时长 `CreditsData.SongDuration` → 等 `CreditsScrollEnded` → `CurrentRun.PlayedTrueEnding=true`、`GameState.ReachedTrueEnding=true`、解锁 `Cosmetic_SunMoonTimeSculpture01` → `Kill(CurrentRun.Hero)` → 回 Hub，不播普通死亡演出，Hub 放彩纸 | `PresentationBiomeI.lua:2447-2472`、`DeathLoopLogic.lua:103`、`HubPresentation.lua:3355-3356` |

**S11 尾声**（D027 默认含尾声）

| 门槛 | 原版判定 | 出处 |
| --- | --- | --- |
| 任务解锁 | `TrueFatesQuestUnlocked` = `ReachedTrueEnding` 且 `MorosPostTrueEnding02`。后者需要一句塔耳塔罗斯新克洛诺斯（`NeoChronosAboutTartarus01/_B`，在 `I_PreBoss01/02`）和一句奥林匹斯新克洛诺斯（`NeoChronosAboutOlympus01/_B`，在 `P_PostBoss01`） | `RequirementsData.lua:633-641`、`NPCData_Moros.lua:5138-5156`、`NPCData_Chronos.lua:2700-2894` |
| 可完成 | `TrueFatesQuestCanBeCompleted`：`PrometheusAboutMortals01`、`HecateFishing02`、`MorosTaverna02`、`MorosAboutEpilogueProgress01` 都说过；混沌噩梦句 `ChaosAboutChronosNightmare01/_B` 说过一句；`FatesEpilogue01` 没说过 | `RequirementsData.lua:643-670` |
| 进度句 | `MorosAboutEpilogueProgress01` 需：`MorosPostTrueEnding02`、`MorosTaverna02`、`NeoChronosAboutFates01`、`PrometheusAboutFates02`、`HeraclesFieldAboutFates01`、`HecateFishing02`，加混沌句 | `NPCData_Moros.lua:5206-5235` |
| 礼物与咒语 | 送礼线：`HeraclesFieldAboutFates01` 需 `HeraclesGift03`，`MorosTaverna02` 需 `MorosGift09` 和酒馆，`HecateFishing02` 需 `HecateGift08` 和 `HecateBathHouse02`。咒语与价格见 `docs/research/per-seat-resources.md` §1.2 | `NPCData_Heracles.lua:1400-1410`、`NPCData_Moros.lua:7514-7526`、`NPCData_Hecate.lua:8396-8408` |
| 触发 | `FatesDiscovered` 要求同时满足：可完成、当前房在 G 区、最近 3 房的 `UsedBlockDeath` 都为真、不在梦境。`UsedBlockDeath` 来自莫洛斯信物 `BlockDeathKeepsake` 的 `BlockDeathTimer`。`FatesEpilogue01` 是莫洛斯死亡对白里优先级最高的一句 | `RequirementsData.lua:3198-3214`、`CombatLogic.lua:2303-2306`、`TraitData_Keepsake.lua:99-124`、`NPCData_Moros.lua:290,1287-1293`、`NarrativeData.lua:1335-1337` |
| 完成 | 记 `TextLinesRecord.FatesEpilogue01`；`PostEpiloguePresentation` 置 `PlayedQuestInterstitials.QuestRescueFatesTrue`；`ReachedEpilogue` 成立；任务 `QuestRescueFatesTrue` 可领奖 | `NPCData_Moros.lua:1411-1412`、`EventPresentation.lua:3837-3866`、`RequirementsData.lua:3281-3288`、`QuestData.lua:3557-3571` |

---

## 2. 模板（重复跳转只写一次）

先说明下文用到的 CLI 名字。已有的照 `docs/trio.md` 原样写：`reset`、`checkpoint save`、`enter`、`door`、`env clear|kill-all`、`reward list|take|choose`、`exit start|confirm|cancel`、`god`、`hurt`、`input`、`wait`。新提议的名字在 §5 统一定义，下文写到时都标 **缺机制**。

### T1 普通战斗房（F/G/H/I/N/O/P/Q 所有生成战斗房）

| 边 | 前态 | 动作 | 后态（服务器 / G1 / G2） | 多人相关 | 依赖 |
| --- | --- | --- | --- | --- | --- |
| T1a 进房 | 上一房出口已解锁（检查点 `<区>Cleared`，或 `trio door <房>`） | 跨图投票 `exit start 1`，`exit confirm 2` | 服务器 `room=<房>`，新实例，`roomSync reason=ready`；G1、G2 自动跟随到同一实例，`seat-ready` 两席都在，英雄各在原版出生点 | D039 投票、D036 屏障、D026（倒地席以 1 HP 复活） | 已有（exitvote、sync） |
| T1b 清场 | 房间入口检查点，`god all lock` | `trio env clear`（原版逐波 `Kill`） | `encounterDone=true`，奖励物件出现（`wait reward`）；两访客的敌人投影清空、奖励物件可见 | 敌人选目标属于 p5 | 已有；`scale` 后血量按人数放大，读回要对得上 |
| T1c 领奖 | 检查点 `<房>Cleared`，前态写“已见过该神”（排除首次对白） | `reward take <席>`，`wait menu <席>`，`reward choose <席> <n>` | 该席英雄 `Traits` 多一项；**每席各自一份选择**（D056）；出口解锁（`wait door=unlocked`） | 每席奖励份额：现在席 1 走原版、席 2 走 `guest_boon`，是 D049 待消除项 | p2（进行中）、p4 |
| T1d 出门 | 出口已解锁 | `exit start <席>`，另一席确认、不表态或取消 | `exitLast result=go|timeout|void`，下一房到达 | D039 | 已有 |

实例化范围：每区普通战斗房、小首领房（另有小首领血条，同样走 `env clear`）、商店房（见 T8）、`G_Intro`、`I_Intro` 等。

区内变体：

- **H 奖励笼**：T1b 换成 `use <席> FieldsRewardCage` → `StartFieldsEncounter` → `env clear` → 笼中奖励出现。出口要等笼中奖励领完（房间必需对象）。
- **I 发条目标**：每间战斗房的首个奖励是 `ClockworkGoal`。领取后 `CurrentRun.RemainingClockworkGoals` 减 1。
- **N 灵魂塔**：T1b 之外，要对 `SoulPylon` 走原版 `Damage` 直到摧毁。读回 `CurrentRun.SpawnRecord.SoulPylon`，以及必需对象被移除。
- **O 船舵**：T1a 后多一条 `use <席> ShipsSteeringWheel`。读回所选的下一奖励，遭遇开始。
- **G 额外门**（抽样）：`EncounterCost` 门第一次用是开遭遇，不过门，不进投票（`docs/exit-vote.md`）。

### T2 守卫房（8 位守卫各实例化一次）

| 边 | 前态 | 动作 | 后态 | 多人 | 依赖 |
| --- | --- | --- | --- | --- | --- |
| T2a 开场 | `<区>_PreBoss01` 出口已解锁的检查点；前态写开场句的已播记录，排除对白 | T1a 进守卫房 | `BossIntro` 结束，守卫可受伤，血条出现；两访客看到守卫与血条 | 测开场对白时另走 T4 | dialog |
| T2b 过一道阶段血线 | 守卫房检查点，`god all lock` | **缺机制：boss**（对守卫走原版 `Damage`，打到血线下 1 点） | 守卫的 `AIStage`/`CurrentPhase` 加一；召唤物或无敌阶段开始（赫卡忒 0.66/0.33、斯库拉 0.5/0.2、刻耳柏洛斯 0.65/0.5、克洛诺斯 0.75/0.5/0.25 与 `Phases=2`、提丰 52500/40000/25000）；两访客的血条和阶段动画一致 | 守卫选目标属于 p5；血量随人数放大属于 scale | boss、p5、scale |
| T2c 击杀 | 最后一段前的检查点（**缺机制：mid-room checkpoint**，或从 T2a 用 `boss` 原版 Damage 推进） | 原版 `Damage` 致死 | `EncountersCompletedCache.Boss*` 加一；结束对白（首胜，T4）；克洛诺斯和提丰还有 `OpenRunClearScreen`，`CurrentRun.Cleared=true`；`Mixer?BossDrop` 出现 | **D058-3：守卫材料每席各一份** | boss、dialog、perseat |
| T2d 结算画面 | 结算画面打开中（克洛诺斯、提丰） | **缺机制：screen**（原版 `CloseRunClearScreen`） | 画面关闭，`ScreenInputRunClear` 消耗；两访客的界面状态同步关闭 | 谁关画面：任一席关闭即全队关，**待定** | screen、dialog |
| T2e 领材料 | 掉落物件在场 | `reward take <席>`（原版 `UseConsumableItem`，斯库拉是 `UseScyllaPearl`） | 每席钱包 `Mixer?Boss` 加一，**不是只给拾取者**；物件移除 | D058-3 | perseat |
| T2f 区间过渡 | `<区>_PostBoss01` 出口已解锁 | T1d | 新区 `Intro` 房：`BiomeDepth` 归零，`EnteredBiomes` 加一，`NextRoomSet` 生效 | — | 已有 |

### T3 跑结束与回营（`KillHero` → Hub）

| 边 | 前态 | 动作 | 后态 | 多人 | 依赖 |
| --- | --- | --- | --- | --- | --- |
| T3a 全队倒下 | 任意战斗房检查点 | `hurt 1 <满血>`，再 `hurt 2 <满血>` | 只有一席倒下时：该席倒地，本夜继续（D026、D047-2 代表席位）。两席都倒下时：`KillHero` → `DeathPresentation` → `LoadMap(Hub_Main)`，局内资源清零，`RunHistory` 不变（`EndRun` 在下次出发时才执行）；两访客都跟随进 `Hub_Main` | **多人“一夜结束”的判定**：原版在 `CurrentRun.Hero` 死亡时结束一夜 | **缺机制：runend**、p3、hub |
| T3b 脚本回营 | `ZagreusPast*`、`PalaceBoonExit01`、`EndCreditsExitTimer` 的最后一句 | 原版 `KillHero`/`Kill(Hero)` | 同上，结束对象是整队 | 脚本主语是“那个英雄”；整队一起走 | runend、hub |
| T3c 死亡对白 | 前态写好该句前置，**用 `npc queue` 指定这一句**（排除优先级更高的句子） | T3a | `TextLinesRecord[句]` 置真；两访客在死亡演出里看到对白（D056） | 死亡演出的主角是谁：D047-3 默认首席，**待定** | dialog、hub |

### T4 对话（NPC 交互，或守卫、房间的剧情句）

| 边 | 前态 | 动作 | 后态 | 多人 | 依赖 |
| --- | --- | --- | --- | --- | --- |
| T4a 开始对话 | NPC 在场，`NextInteractLines` 就是目标句（**缺机制：npc queue**：原版 `IsTextLineEligible` 校验后 `SetNextInteractLines`；它属于前态 CLI，不是动作），其余前置写入 | `use <席> <NPC>`（原版 `UseNPC`，`InteractLogic.lua:61-140`） | `dialogue playing=true name=<句>`；`GameState.TextLinesRecord[句]` 在开场就写入（`NarrativeLogic.lua:356`）；两访客窗口显示同一句（D056），发起者为主角，其余席传送到身旁并冻结（D047-3） | 发起席位上下文 | dialog、p5 |
| T4b 推进 | 对话中 | **缺机制：talk advance**（通知 `NarrativeLineNextInput`，`NarrativeLogic.lua:985`） | 下一行；最后一行之后 `dialogue=idle`，句末函数执行（例如 `KillHero`、`UnblockHubExitForNarrative`） | D057-1：没有选项的对白由发起者推进 | dialog |
| T4c 选项 | 对话中带 `Choices` | **缺机制：talk choose <席> <n>**（D057 多数决；平票或到点取发起者；测试 1 s） | `NarrativeLineChoiceInput` 收到所选项；结果只在世界里生效一次 | D056/D057 | dialog |

主线句子都是 T4 的实例。按 D035，测某个门槛时，前态直接写它前置句子的记录，不逐句播。

### T5 釜（世界级购买）

| 边 | 前态 | 动作 | 后态 | 多人 | 依赖 |
| --- | --- | --- | --- | --- | --- |
| T5a 购买 | `Hub_Main`；前置记录写好；`WorldUpgradesRevealed/Viewed[项]` 为真；**每席钱包各有原价**（D058-2）；止风、止时的唯一钥匙在世界库存（D058-1） | **缺机制：cauldron buy <席> <项>**（与釜按钮同一函数 `HandleGhostAdminPurchase`；主线项先走 D057 投票） | `GameState.WorldUpgrades[项]` 与 `WorldUpgradesAdded[项]` 为真；**每名在线席位各扣原价**；世界钥匙只扣一份；两访客看到施咒演出、自己的钱包读数下降 | D057 投票、D058-2（有人不够就拒绝，并读回原因） | perseat、dialog、hub |
| T5b 不够钱 | 一席钱包不足 | 同上 | 拒绝；所有钱包不变；`WorldUpgrades` 不变 | D058-2 | perseat |
| T5c 烹饪完成 | `GameState.CookStatus[558175].TimeRemaining=0`（前态写入，排除 12 次换房） | `use <席> GhostAdmin`（原版 `UseCauldronCookComplete`） | `CookStatus` 清空，发起席钱包 `MixerShadow` 加一（可重复配方，属个人，per-seat-resources §1.1） | 个人产物进施法者钱包 | perseat、hub |

### T6 Hub 出发（`UseEscapeDoor`）与 Hub 内换房

| 边 | 前态 | 动作 | 后态 | 多人 | 依赖 |
| --- | --- | --- | --- | --- | --- |
| T6a Hub_Main → Hub_PreRun | `Hub_Main`，没有阻塞出口的剧情事件 | `use <席> PreRunExit`（原版 `DeathAreaSwitchRoom`） | `Hub_PreRun`，两访客跟随 | 这是跨图：走 D039 投票还是自由移动，**待定** | hub、exitvote 扩展 |
| T6b 出发 | `Hub_PreRun` | `use <席> 420947`（冥界）或 `555784`（地表） | `EndRun`：`RunHistory` 加一，`CompletedRunsCache` 重算；`StartNewRun`；`N_Opening01` 或 `F_Opening0x`；每席个人装备装到各自英雄（D058-4，`RunLogic.lua:481-484`） | D039 投票；每席武器、塔罗、信物、使魔 | hub、p2、perseat |
| T6c 出口被锁 | 有排队的剧情事件，或止时买得起没买 | 同 T6a | 拒绝（原版 `BlockHubExitForNarrative`），地图不变 | — | hub |

### T7 采集、花园、工具（抽样；主线前态直接写资源）

用 `use <席> <采集点/地块>`，读回该席钱包和 `GardenPlots`。依赖 perseat 与 hub。花园地块是世界共享的，收获进收获者钱包（per-seat-resources §6）。

### T8 商店、泉水、喘息房（抽样）

局内商店（`ResourceCosts`，金币属个人）。读回购买席的 `Money` 和英雄特质。依赖 perseat、p5。

### T9 送礼（尾声的礼物线）

`use <席> <NPC>` 选送礼（原版 `GiftLogic`）。读回：付款席钱包减少；`GiftRecord` 与对白记录全队一份（D057-3）。依赖 perseat、dialog、hub。

### T10 多人专属边（D035 成立条件④，抽样）

| 边 | 前态 | 动作 | 后态 |
| --- | --- | --- | --- |
| X1 一席倒地时换房 | 席 2 HP 0，席 1 存活，出口已解锁 | T1d | 新房里席 2 以 1 HP 复活（D026） |
| X2 投票中掉线 | 投票进行中 | 断开 G2 | 该席表态清除，不再阻塞（D039） |
| X3 对白选项分票 | 选项对白中 | 席 1 选 1，席 2 选 2 | 平票取发起者（D057-1） |
| X4 中途加入 | 一夜进行中 | 新访客加入 | 敌人血量按人数放大；新席随机复制一名在线玩家的个人状态（D058-7） |
| X5 首席倒地时的代表席 | 席 1 倒地 | 剧情句或 C 类效果 | 主语转给编号最小的存活席（D047-2） |

---

## 3. 跳转表（按主线顺序）

表头：编号｜区域｜前态（关键字段 / 如何造）｜动作（原版函数 / CLI）｜期望后态（服务器；G1/G2）｜多人相关｜依赖｜必经/抽样。

“前态”列先写关键字段，再写造法：`P<n>` 指 §4 的区域预设，`cp:<名>` 指检查点，`+写` 指额外写入的字段。

### S0 新档开场

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0.1 | F_Opening01 | `GameState=nil`。造法 **缺机制：reset new <地图>**（现在 `reset safe` 固定载入 `F_Reprieve01`） | 冷启动：原版 `StartNewGame("F_Opening01")` | `room=F_Opening01`，遭遇 `OpeningEmpty`；`GameState.RunHistory` 为空；无奖励。G1、G2 在席，跟随到同一实例，`roomSync ready` | 首次加入的屏障（D036） | reset new、sync | 必经 |
| 0.2 | F_Opening01→F_Combat01 | 0.1 的后态（`OpeningEmpty` 完成，出口解锁） | T1d | `room=F_Combat01`，遭遇 `FIntroFight`，强制奖励阿波罗 | D039 | 已有 | 必经 |
| 0.3 | F_Combat01 | `cp:F_Combat01` | T1b | `FIntroFight` 完成，阿波罗物件出现 | — | 已有 | 必经 |
| 0.4 | F_Combat01 | 0.3 的后态，**不写** `ApolloFirstPickUp`（这里测的就是首次拾取对白） | `reward take 1` → T4b 推进 → `reward choose` 每席 | `UseRecord.ApolloUpgrade`、`TextLinesRecord.ApolloFirstPickUp` 为真；两席各有一份阿波罗祝福；两访客窗口显示该对白 | 对白主角为拾取席；每席一份选择 | dialog、p2、p4 | 必经 |
| 0.5 | F 任意房 → Hub_Main | `cp:F_Combat01` 加 0.4 的写入 | T3a（两席都倒下） | `Hub_Main`，`CurrentHubRoom` 有值，`CompletedRunsCache` 仍为 0，釜锁着；G1、G2 进 Hub 并看到自己的英雄 | 整队结束一夜 | runend、hub | 必经 |
| 0.5b | F_Boss01 → Hub_Main | `cp:F_Boss01`（首夜） | 击杀赫卡忒 → 回营 | `CurrentRun.EnemyKills.Hecate`；Hub 句会换成 `HecateFirstMeeting_B` | — | boss、hub | 抽样（另一条合法路径） |

### S1 十字路口

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1.1 | Hub_Main | P1-pre（首次 Hub，`CompletedRunsCache=0`） | T4a/b 与赫卡忒说话 | `HecateFirstMeeting` 记录；两访客显示对白 | 发起者为主角 | dialog、hub | 抽样（不阻塞出口，**待实机确认**） |
| 1.2 | Hub_Main→Hub_PreRun | P1-pre | T6a | `Hub_PreRun` | 投票或自由移动，待定 | hub | 必经 |
| 1.3 | Hub_PreRun→F | P1-pre，在 `Hub_PreRun` | T6b（420947） | `RunHistory` 长度 1，`CompletedRunsCache=1`；`F_Opening0x`；第二夜 `FCastTutorialFight` 被强制（`EncounterData.lua:622-636`） | 每席个人装备 | hub、p2 | 必经 |
| 1.4 | Hub_Main | P1（`RunHistory` 有 1 个桩） | 进 Hub（`hub enter Hub_Main`） | 釜 558175 不再是 `SetupCauldronLocked` | — | hub | 必经（读回型） |

### S2 冥界一夜（模板实例与必经特殊房）

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2.1 | F/G/H/I 战斗房 | `cp:<房>` | T1a–T1d | 见 T1 | 见 T1 | 已有、p2、p4 | 必经（模板；每区抽 1 房） |
| 2.2 | F_MiniBoss | `cp:F_MiniBoss01` | T1b | 小首领遭遇完成 | — | 已有 | 抽样 |
| 2.3 | H 战斗房 | `cp:H_Combat*`（笼子已生成） | `use <席> FieldsRewardCage` → `env clear` → `reward take` | 笼中遭遇完成；笼中奖励领完前出口被挡（`ExitBlockedByFieldsLoot`），领完后解锁 | 笼由哪席打开就在哪席上下文 | p5、use | 必经 |
| 2.4 | H 路线 | P1 加 `CurrentRun` 中 H 区已清 2 间 | T1d | `H_Bridge01` 被强制；4 间后强制 `H_PreBoss01` | — | 已有 | 必经（读回型） |
| 2.5 | I_Intro→I 战斗房 | `cp:I_Combat*` | T1b、T1c | 首个奖励是 `ClockworkGoal`；`RemainingClockworkGoals` 减 1 | 发条目标是世界级，不是每席一份（**待定**） | perseat、p4 | 必经 |
| 2.6 | I→I_PreBoss01 | `cp:I_Combat*`，`+写 CurrentRun.RemainingClockworkGoals=0` | T1d | 下一房是 `I_PreBoss01` → `I_Boss01` | — | state | 必经 |
| 2.7 | F_Boss01 赫卡忒 | `cp:F_Boss01`，`+写` 开场句的已播记录 | T2b ×2（0.66、0.33，召唤 `HecateSpawns`）→ T2c | `BossHecate01` 完成；`HecateBossOutro01`（首胜）；`MixerFBossDrop` | 每席一份余烬 | boss、dialog、perseat | 必经 |
| 2.8 | F_PostBoss01→G_Intro | 2.7 的后态（材料已领） | T2e → T2f | `MixerFBoss` 每席加一；`G_Intro` | — | perseat | 必经 |
| 2.9 | G_Boss01 斯库拉 | `cp:G_Boss01` | T2b（组合血量 0.5、0.2）→ T2c → T2e（`UseScyllaPearl`）→ T2f | `BossScylla01` 完成，每席 `MixerGBoss` 加一，`H_Intro` | — | boss、perseat | 必经 |
| 2.10 | H_Boss01 刻耳柏洛斯 | `cp:H_Boss01` | T2b（0.65、0.5）→ T2c → T2e → T2f | `BossInfestedCerberus01` 完成，`CerberusBossOutro01`，`MixerHBoss` 每席加一，`I_Intro` | — | boss、perseat | 必经 |
| 2.11 | I_Boss01 克洛诺斯 | `cp:I_Boss01` | T2b（0.75、0.5、0.25，`ChronosPhaseTransition`，`Phases=2`） | `CurrentPhase` 与 `AIStage` 按血线变化；两访客的血条一致 | 守卫选目标 | boss、p5 | 必经 |
| 2.12 | I_Boss01 | 2.11 最后一段（`cp` 或 boss 推进） | T2c → T4b（`ChronosBossOutro01`）→ T2d → T2e | `BossChronos01` 完成；`CurrentRun.Cleared`；`ClearedRunsCache` 加一；门 625868 开；每席 `MixerIBoss` 加一 | 结算画面状态同步 | boss、dialog、screen、perseat | 必经 |
| 2.13 | I_PostBoss01 | `cp:I_PostBoss01`（首胜后的那一夜） | `use <席> DreamBed01` → `use <席> NightMirror01` → T4a（扎格列欧斯）→ T4b 推进到底 | `UseRecord.DreamBed01`；镜子可用；`ZagreusPastFirstMeeting`；最后一句 `KillHero` → `Hub_Main` | 过场主角为交互者，其余席冻结（D047-3）；床的梦境演出 | use、p5、dialog、runend、hub | 必经 |
| 2.14 | Hub_Main | P2（首胜克洛诺斯：`+写 ZagreusPastFirstMeeting`、`CurrentRun.EnemyKills.Chronos`） | T6a | 被拒：`HecateAboutChronosBossW01` 排队，出口锁住 | — | hub | 必经 |
| 2.15 | Hub_Main | 同 2.14 | T4a/b（赫卡忒 `HecateAboutChronosBossW01`）→ T6a | 记录写入，出口解锁，进 `Hub_PreRun` | — | dialog、hub | 必经 |
| 2.16 | 任意房 | `cp:<房>` | 一席倒地 → 换房（X1） | 1 HP 复活 | D026 | 已有/p3 | 抽样 |

### S3 地表开门

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 3.1 | F 开场房 | P2，`+写 RoomCountCache.G_Intro=2`、`UseRecord.ZeusUpgrade`，无 `HermesUpgrade` | T1d 进 `F_Opening0x` | 强制奖励 `SpawnHermesInPerson`，赫尔墨斯在场 | — | state | 必经 |
| 3.2 | 同上 | 3.1 的后态 | T4（`HermesFirstPickUp`）→ `reward choose` 每席 | `UseRecord.HermesUpgrade`；两席各一份赫尔墨斯祝福 | 每席一份 | dialog、p2 | 必经 |
| 3.3 | Hub_Main | P2，`+写 UseRecord.HermesUpgrade` | T4a/b 与赫卡忒（`HecateAboutHermes01`） | 记录写入，`AlchemyUnlocked` 成立；釜里显示暗影、AltRunDoor | — | dialog、hub | 必经 |
| 3.4 | Hub_Main | P3a（`AlchemyUnlocked`、暗影已揭示），每席钱包 命运布 3、灰 30、灵魂 30 | T5a（`WorldUpgradeMixerShadow`） | 每席扣料；`CookStatus[558175]={ItemName=WorldUpgradeMixerShadow, TimeRemaining=12}` | 可重复配方是个人：只扣施法者，还是按世界购买每席付？**待定**（per-seat-resources 把它归个人） | perseat、hub | 必经 |
| 3.5 | Hub_Main | 3.4 的后态，`+写 TimeRemaining=0` | T5c | `MixerShadow` 加一，`CookStatus` 清空 | 产物进施法者钱包 | perseat、hub | 必经 |
| 3.5b | 一夜中 | `CookStatus` 剩 1，进新房 | T1d | `TimeRemaining=0`（`GamePhaseTick`） | — | 已有 | 抽样 |
| 3.6 | Hub_Main | P3a，每席 摩利 3、余烬 1、暗影 1 | T5a（`WorldUpgradeAltRunDoor`） | `WorldUpgrades.WorldUpgradeAltRunDoor`；每席扣料；`Hub_PreRun` 出现地表门 555784，锁着的 558268 消失 | D057 投票；D058-2 每席付 | perseat、dialog、hub | 必经 |
| 3.7 | Hub_PreRun→N_Opening01 | P3（地表已开） | T6b（555784） | `N_Opening01`；首次进入时有 Hub 镜头平移演出（`DeathLoopData.lua:6089-6114`）；`OpeningGeneratedN` 给**每席**英雄加 `SurfacePenalty`（两访客看到诅咒演出） | 诅咒应作用于每席（P4/P2 席位上下文里执行 `AddTraitToHeroSource`），**待定** | hub、p2、p4 | 必经 |
| 3.8 | N 任意房 | 3.7 的后态 | 轮询 | `CurrentRun.SurfacePenaltyCumulativeDamage` 每 5 s 递增；每席 HP 按原版公式下降 | 累计值是每夜一份还是每席一份：`CurrentRun` 字段，**待定** | p4 | 抽样 |

### S4 莫洛斯与解咒

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 4.1 | Hub_Main | P3，每席 摩利 2、灰 2、银 1 | T5a（`WorldUpgradeQuestLog`） | `WorldUpgrades.WorldUpgradeQuestLog` | D058-2 | perseat、hub | 必经 |
| 4.2 | 任意房→Hub | P3 加 QuestLog，`npc queue Moros MorosGrantsQuestLog` | T3a/T3c | `MorosGrantsQuestLog`；`QuestLogUnlocked` | 死亡演出的主角，待定 | runend、dialog、hub | 必经 |
| 4.3 | Hub_Main | 4.2 的后态，新的一夜回营（`CurrentRun.TextLinesRecord` 里没有 `MorosGrantsQuestLog`） | **缺机制：questlog view <席> QuestUnlockMoros**（原版打开命运之书、查看该条的函数） | `GameState.QuestsViewed.QuestUnlockMoros`；釜里揭示 MorosUnlock | 命运之书界面谁开、谁看：世界状态 | questlog、hub | 必经 |
| 4.4 | Hub_Main | 4.3 的后态，每席 命运布 3、颠茄 1 | T5a（`WorldUpgradeMorosUnlock`） | `WorldUpgrades.WorldUpgradeMorosUnlock` | D058-2 | perseat、hub | 必经 |
| 4.5 | 任意房→Hub | 4.4 的后态，`npc queue Moros MorosSecondAppearance` | T3a/T3c | `MorosSecondAppearance` | — | runend、dialog | 必经 |
| 4.6 | N 区房→Hub | P4a（`MorosSecondAppearance`），`cp:N_*`，每席带 `SurfacePenalty`，本夜没买 MorosUnlock | T3a（诅咒或 `hurt`） | `MorosGrantsSurfacePenaltyCure01`；`MorosFirstSurfaceAppearance` 的判定读 `CurrentRun.Hero.TraitDictionary`，所以多人时是哪一席的英雄要明确 | `CurrentRun.Hero` = 死亡演出时的代表席（D049），**待定** | runend、dialog、p4 | 必经 |
| 4.7 | 各处 | — | T7 采集/花园/铲；`ToolsShop`、`Garden`、`ToolShovel` 购买；混沌门 | 资源进采集席钱包 | — | perseat、hub | 抽样（主线前态直接写资源） |
| 4.8 | Hub_Main | P4a 加 4.6 的记录，每席 莲花、颠茄、苔藓、丘脑各 2 | T5a（`WorldUpgradeSurfacePenaltyCure`） | `WorldUpgrades.WorldUpgradeSurfacePenaltyCure` | D057、D058-2 | perseat、dialog、hub | 必经 |
| 4.9 | N_Opening01 | P4（已解咒） | T6b（地表门） | 没有任何一席带 `SurfacePenalty` | — | hub | 必经 |

### S5 地表一夜

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 5.1 | N_Opening01→N_PreHub01→N_Hub | `cp:N_Opening01` | T1d ×2 | `N_Hub`，9–10 扇门 | — | 已有 | 必经 |
| 5.2 | N 侧房 | `cp:N_Combat*` | T1b 加 `SoulPylon` 原版 `Damage` 至摧毁 → T1c | `SpawnRecord.SoulPylon` 加一；塔移除；出口解锁 | — | boss（对象伤害） | 必经（模板，抽 1） |
| 5.3 | N_Hub | `cp:N_Hub`，`+写 CurrentRun.SpawnRecord.SoulPylon=6` | `exit start <席> EphyraExitBossDoor` | 门可用，屏障撤销，→ `N_PreBoss01` | D039 | state | 必经 |
| 5.4 | N_Boss01 | `cp:N_Boss01` | T2b（0.66、0.33）→ T2c → T2e → T2f | `BossPolyphemus01` 完成，每席 `MixerNBoss` 加一，`O_Intro` | 羊和友方按原版目标规则 | boss、perseat | 必经 |
| 5.5 | O 战斗房 | `cp:O_Combat*` | `use <席> ShipsSteeringWheel` | 下一奖励确定，遭遇开始 | 舵由一席操作，影响全队：是否投票，**待定** | use、p5 | 必经 |
| 5.6 | O_Boss01 | `cp:O_Boss01` | T2b（约 68/36/5%）→ T2c → T2e → T2f | `BossEris01` 完成，`MixerOBoss` 每席加一，`P_Intro` | — | boss、perseat | 必经 |
| 5.7 | P_Boss01 | `cp:P_Boss01` | T2b（0.66、0.33 记忆火焰过场）→ T2c → T2e → T2f | `BossPrometheus01` 完成，`MixerPBoss` 每席加一，`Q_Intro` | — | boss、perseat | 必经 |
| 5.8 | Q_Boss01 | `cp:Q_Boss01` | T2b（52500/40000/25000）→ T2c → T2d → T2e | `BossTyphonHead01` 完成；`EnemyKills.TyphonHead` 加一；`CurrentRun.Cleared`；`MixerQBoss` 每席加一；`QuestFirstSurfaceClear` 满足 | — | boss、screen、perseat | 必经 |
| 5.9 | Q_PostBoss01→Q_Story01 | 5.8 的后态 | T1d ×2 | `Q_Story01`，`Story_Palace_01`；`SetupHeroForEnding`：每席祝福清空、满血 | `ClearUpgrades` 作用于每席英雄 | p4 | 必经 |
| 5.10 | Q_Story01 | `cp:Q_Story01` | T4（宙斯 `ZeusPalaceFirstMeeting`/`Alt`） | 记录写入；`UseRecord.NPC_Zeus_Story_01`；`EndRunBoon` 可用 | — | dialog | 必经 |
| 5.11 | Q_Story01→Hub | 5.10 的后态 | `use <席> EndRunBoon`（`UseDummyLoot`）→ T4（`PalaceBoonExit01`）→ `KillHero` | `PalaceBoonExit01`；`Hub_Main`；`ClearedSurfaceRunsCache` 加一 | 整队回营 | use、dialog、runend、hub | 必经 |

### S6 扎格列欧斯链与矛

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 6.1 | I 路线 | P2，`cp:I_Combat*`，只提供一扇门 | T1d | 强制 `I_Story01`；`RoomsEntered.I_Story01` | — | 已有 | 必经 |
| 6.2 | I_PostBoss01 | P6(k)：写入第 k 场之前的会面记录 | 床 → 镜 → T4（第 k 场）→ `KillHero` | 第 k 场的记录写入，回营。实例：`02`、`02_2`、`03`、`04`、`04_2`、`04_3`（会面模板，每场一行） | 同 2.13 | 同 2.13 | 必经（模板 ×6，每场跑一次） |
| 6.3 | I_PostBoss01 | P6(05)：有 `04_3`、无 `05`、没买止风；世界库存 `HadesSpearPoints=0` | `use DreamBed01` → `use HadesSpear01` → `use NightMirror01` → T4（`05`） | 矛在场；使用后 **世界库存** `HadesSpearPoints=1`（D058-1，不进使用者个人钱包）；镜子在用矛之后才可用；`ZagreusPastMeeting05` 写入 | 唯一剧情钥匙 | perseat（世界库存）、use、p5 | 必经 |
| 6.3b | I_PostBoss01 | 矛在场未用 | `use NightMirror01` | 被拒（镜子不可用） | — | use | 抽样（负向） |
| 6.4 | Q_Story01 | P5 加 `ZeusPalaceFirstMeeting` | T4（宙斯，`ZeusPalaceMeeting02`） | 记录写入 | — | dialog | 必经 |

### S7 止风

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 7.1 | Hub_Main | P7a：`EnemyKills.TyphonHead=2`，每席 `MixerQBoss>=1`，本夜 `Q_Boss01` 已清 | T4（赫卡忒 `HecateAboutTyphonFight03`） | 记录写入 | `Resources.MixerQBoss>=1` 读的是代表席的钱包还是世界视图？per-seat-resources R5 建议团队视图，**待定** | dialog、perseat | 必经 |
| 7.2 | Hub_Main | P7a 加 03、`ZagreusPastMeeting02`、`ZeusPalaceMeeting02`，本夜进过 `Q_Boss01` | T4（`HecateAboutStormStop01`） | 记录写入，`UnblockHubExitForNarrative`；釜里揭示止风 | — | dialog、hub | 必经 |
| 7.3 | Hub_Main | P7b：世界库存 `HadesSpearPoints=1`，每席 `MixerIBoss>=1`、`MixerQBoss>=4` | T5a（`WorldUpgradeStormStop`） | `WorldUpgrades.WorldUpgradeStormStop`；世界库存矛之精华归零；每席扣黄道沙 1、虚空镜 4 | D057、D058-1/2 | perseat、dialog、hub | 必经 |
| 7.4 | Q_Boss01 | P7（止风已买），`cp:Q_Boss01` | T2c（止风特殊击杀） | `CheckTyphonReward` 生成 `MixerMythicDrop`；`TyphonDefeatedWithStormStop=true` | — | boss | 必经 |
| 7.5 | Q_Boss01 | 7.4 的后态 | T2e（拾取 Mythic） | **世界库存** `MixerMythic=1`（D058-1），不论哪席拾取 | 唯一钥匙 | perseat | 必经 |
| 7.6 | Hub_PreRun | P7 加 `TyphonDefeatedWithStormStop` | 进 `Hub_PreRun` | 555784 不生成，558268 显示锁住（`SurfaceRouteLockedByTyphonKill`） | — | hub | 必经（读回型） |
| 7.7 | Q_Boss01 | P7 加 `TyphonDefeatedWithStormStop` | T2c | 不再生成 Mythic | — | boss | 抽样（负向） |

### S8 止时

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 8.1 | I_Boss01 | P2 加 `LastBossHealthBarRecord.Chronos=0`，`cp:I_Boss01` | T2a（开场句不排除） | `ChronosBossWonAgainstHim01` 记录；`StartFinalBossChronos` | — | dialog | 必经 |
| 8.2 | Hub_Main | P8a：8.1 的记录、`LifetimeResourcesGained.MixerIBoss>=1`；每席 `MixerIBoss>=7`；世界库存 `MixerMythic=1` | T6a | 被拒：止时买得起没买（`RequireAffordableGhostAdminItems`） | “买得起”按团队视图（R5），待定 | hub、perseat | 必经 |
| 8.3 | Hub_Main | 同 8.2 | T5a（`WorldUpgradeTimeStop`）→ T6a | `WorldUpgrades.WorldUpgradeTimeStop`；每席扣 7，世界库存 Mythic 归零；出口解锁 | D057、D058 | perseat、dialog、hub | 必经 |

### S9 终局

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 9.1 | I_Boss01 | P9（止时已买，`ReachedTrueEnding` 假），`cp:I_Boss01` | T2b 打到第 3 段 | `SessionMapState.InfiniteDeathDefiance=true`；英雄死亡时触发无限抗拒（90% 回血） | 抗拒作用于每席英雄（`CheckLastStand` 在席位上下文里） | boss、p4 | 必经 |
| 9.2 | I_Boss01→I_PostBoss01 | 9.1 推进到底 | T2c → T2d → T1d | `BossChronos01` 完成；`I_PostBoss01`；`SetupHeroForEnding` | — | boss、screen | 必经 |
| 9.3 | I_PostBoss01 | P9 加 `ZagreusPastMeeting04_2/04_3/05` | 床 → 镜 → T4（`ZagreusPastMeeting06`）推进到底 | 先 `BedroomToChronosSanctumPresentation`，再 `ChronosSanctumExitPresentation` → `room=I_ChronosFlashback01` | 回忆里玩家扮演克洛诺斯：访客席在回忆里是什么？**缺机制：flashback** | dialog、flashback | 必经 |
| 9.4 | I_ChronosFlashback01 | `cp:I_ChronosFlashback01` | T4（`HadesHideAndSeek01`）→ T4（`MelinoeHideAndSeek01`）→ `use 420896` | 厨房开（`UpdateChronosFlashback`）；`MelBackToBedroomPresentation`；`room=I_DeathAreaRestored` | 同上 | dialog、flashback、use | 必经 |
| 9.5 | I_DeathAreaRestored | `cp:I_DeathAreaRestored` | 进房（`Story_DeathAreaRestored`） | 突发事件 `TrueEnding01` | 过场主角 | dialog、p5 | 必经 |
| 9.6 | I_DeathAreaRestored | 9.5 的后态 | `use <席> 774464`（`UseFamilyRescue`）→ T4（`TrueEnding02`） | `DeathAreaRestorationPresentation`；恢复之家中各 NPC 在场 | 同上 | use、dialog、p5 | 必经 |
| 9.7 | I_DeathAreaRestored | 9.6 的后态 | T4 ×4（扎格列欧斯、阿基里斯、刻耳柏洛斯、珀耳塞福涅 `*TrueEnding01`）→ T4（`HadesTrueEnding01`） | 走廊 1 开，然后走廊 2 开（`PresentationBiomeI.lua:2073-2090`）。各句能否跳过：**待实机确认** | 每句发起者可以不同 | dialog | 必经 |
| 9.8 | I_DeathAreaRestored→EndCredits01 | 9.7 的后态 | T4（`SeleneTrueEnding01`）推进到底 | `DeathAreaRestoredToCreditsPresentation` → `room=EndCredits01` | — | dialog | 必经 |

### S10 片尾

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 10.1 | EndCredits01 | `cp:EndCredits01` | 进房（`Story_EndCredits`）→ T4 推进 `TrueEndingFinale01` | 记录写入；`EndingCreditsPresentation` 开始滚动；两访客显示片尾滚动 | 片尾是界面状态，需进快照 | dialog、**缺机制：credits** | 必经 |
| 10.2 | EndCredits01 | 滚动中 | 等原版 `CreditsScrollEnded`（`wait credits=done`，超时 = `SongDuration` 加余量） | `PlayedTrueEnding`、`ReachedTrueEnding`、`Cosmetic_SunMoonTimeSculpture01`；`Kill(Hero)` → `Hub_Main`（不播死亡演出、放彩纸）；两访客进 Hub | 原版演出时长照实标出（D053） | credits、runend、hub | 必经 |
| 10.3 | Hub_PreRun | P10（`ReachedTrueEnding`） | 进 `Hub_PreRun` | 地表门重新可用（锁解除） | — | hub | 必经（读回型） |

### S11 尾声

| # | 区域 | 前态 | 动作 | 期望后态 | 多人 | 依赖 | 类 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 11.1 | I_PreBoss01 | P10，`cp:I_PreBoss01` | T4（`NeoChronosAboutTartarus01`） | 记录写入 | — | dialog | 必经 |
| 11.2 | P_PostBoss01 | P10，`cp:P_PostBoss01` | T4（`NeoChronosAboutOlympus01`） | 记录写入 | — | dialog | 必经 |
| 11.3 | 回营 | P10 加 11.1、11.2 | T3c（`MorosPostTrueEnding02`） | 记录写入，`TrueFatesQuestUnlocked` 成立 | — | dialog、runend | 必经 |
| 11.4 | Hub | P11a | T5a（`WorldUpgradeTaverna`、`WorldUpgradeBathHouse`、`WorldUpgradeFishingPoint`）、`ToolFishingRod` | 世界升级写入；工具按个人还是世界，per-seat-resources §5.3 **待定** | D058 | perseat、hub | 必经（3 次购买共用 T5 模板） |
| 11.5 | Hub/局内 | P11a | T9 送礼（赫卡忒到 `HecateGift08`、莫洛斯到 `MorosGift09`、赫拉克勒斯到 `HeraclesGift03`） | `GiftRecord` 与送礼句记录；付款席钱包减少 | D057-3 | perseat、dialog、hub | 必经（模板；每条线抽一档，其余前态写入） |
| 11.6 | 各处 | P11b | T4：`HecateBathHouse02`、`MorosTaverna02`、`HecateFishing02`、`HeraclesFieldAboutFates01`、`PrometheusAboutMortals01`、`PrometheusAboutFates02`、`NeoChronosAboutFates01`（`F_PostBoss01`）、混沌噩梦链（`ChaosAboutChronosNightmare01/_B` 及其前置） | 各句记录 | — | dialog | 必经（模板，每句一行，共约 8 行） |
| 11.7 | 回营 | P11c（11.6 全部） | T3c 或 Hub 中的莫洛斯句（`MorosAboutEpilogueProgress01`） | 记录写入；`QuestRescueFatesTrue` 排队；`TrueFatesQuestCanBeCompleted` 成立 | — | dialog | 必经 |
| 11.8 | G 区三房 | P11（可完成），一席装备 `BlockDeathKeepsake`；`cp:G_Combat*`；`+写` 前两房的 `UsedBlockDeath=true`（`SumPrevRooms` 是否含当前房：**待实机确认**） | 本房 `hurt` 致死一次（`BlockDeathTimer` 触发）→ 再致死 → T3a | `MapState.UsedBlockDeath`；`FatesDiscovered`；死亡演出 `FatesEpilogue01`；`PostEpiloguePresentation`；`ReachedEpilogue` 成立 | 信物只在一席身上：`HasHeroTraitValue` 的主语是该席；`FatesDiscovered` 求值时用哪一席，**待定** | runend、dialog、p4 | 必经 |
| 11.9 | Hub | P11 加 `FatesEpilogue01` | **缺机制：questlog cashout QuestRescueFatesTrue** | 任务完成，奖励发放（每席还是世界，待定） | D058 | questlog、perseat | 必经 |

**合计**：主线表 90 行（S0 6、S1 4、S2 16、S3 9、S4 9、S5 11、S6 5、S7 7、S8 3、S9 8、S10 3、S11 9 行）。其中必经 81，抽样或负向 9（0.5b、1.1、2.2、2.16、3.5b、3.8、4.7、6.3b、7.7）。

有几行是“模板 × 多实例”，展开后约 104 条：
- 6.2 扎格列欧斯会面 6 场；
- 11.6 尾声对白约 8 句；
- 11.4 三次购买；
- 2.1 每区抽 1 房，冥界共 4 房。

另有模板边：T1 4 条、T2 6、T3 3、T4 3、T5 3、T6 3、T10 5，共 27 条；T7–T9 是抽样模板，另计。模板边按 §2 写明的区域实例化后，才与主线行一起构成完整验收面。

---

## 4. 前态构造方式

### 4.1 现有原语与它们的限制

`tools/dual/reset.lua`（trio 复用）：

- `reset safe`：在 `OnPreThingCreation` 第一句把 `GameState` 和 `CurrentRun` 置空，再走原版 `StartNewGame("F_Reprieve01")`，等价于新档冷启动，但固定在 `F_Reprieve01`。
- 检查点：在原版 `LeaveRoom` → `RequestSave` 时，捕获进房前的 `GameState`、`CurrentRun` 和随机种子（`RoomLogic.lua:4403`）；`checkpoint save <名>` 把当前房的入口快照存成命名检查点；`reset <名>` 恢复后重跑原版 `StartRoom`。`cleared` 阶段的检查点会再用原版 `Kill` 把遭遇推到完成。
- 限制 1：检查点**只在服务器进程内存里**。服务器重启（D043 中改原生代码或崩溃时）就丢失。
- 限制 2：检查点只能捕获“进房那一刻”，不能存房间中途的状态（守卫阶段、对话中）。
- 限制 3：没有任何写原版字段的 CLI。
- 限制 4：Hub 不在 `enter`/`door` 的覆盖面内。`enter` 用 `CreateRoom(RoomData[map])` 走出口门；Hub 走的是 `DeathAreaSwitchRoom`/`StartDeathLoop`。

D040 要求访客零持久化，所以**检查点和预设只存在服务器端**。恢复后，访客靠进房屏障（D036）跟随，加上快照重建视图，不读本地状态。验收时附带检查：两个访客在 reset 前后的 `gatePersist`/`gatePlatform` 计数增量为 0。

### 4.2 建议：区域预设 + 少量检查点

**一条原则**：主线门槛几乎都是 `GameState` 里的布尔或计数，例如 `TextLinesRecord`、`WorldUpgrades(Added/Viewed/Revealed)`、`Resources`、`EncountersCompletedCache`、`RoomsEntered`、`UseRecord`、`EnemyKills`、`RunHistory`。所以大多数前态等于“某区域预设 + 少量字段写入 + 载入某地图”。

**新原语**（§5 缺口 G1–G3）：

- `trio reset <地图> [--preset <名>] [--set path=value ...]`：在 `reset safe` 置空的同一位置，先让原版 `StartNewGame(<地图>)` 建出新档，再在 `StartRoom` 之前（`OnAnyLoad` 之前）应用预设和写入。这样房间的 `SetupGameStateRequirements`、`AlwaysForce` 和 NPC 选句都能看到这些字段。
- `trio checkpoint save <名>` 扩展为同时**落盘**到服务器 profile（测试工具目录，不进 `src/`，D029）。`trio state dump <名>` 把当前 `GameState` 导出成预设文件。
- 预设文件是按区域的 Lua 表，**累积**：每个预设 = 上一个预设 + 本区新增字段。理想来源：上一区跳转实测通过后，用 `state dump` 导出真实后态（D035 成立条件②“前态优先取自真实运行捕获的后态”）。手写只作起步版本，并通过 §0 第 6 条的不变量检查。

**区域预设**：

| 预设 | 覆盖 | 关键字段（在上一个预设之上新增） |
| --- | --- | --- |
| P0 | 新档 | 无（`reset new F_Opening01`） |
| P1-pre | 首次 Hub | `UseRecord.ApolloUpgrade`、`TextLinesRecord.ApolloFirstPickUp`、`EncountersCompletedCache.OpeningEmpty/FIntroFight`、`RoomCountCache.F_Opening01`；`RunHistory` 为空 |
| P1 | 第二夜起 | `RunHistory` 1 个桩（`CompletedRunsCache=1`），`HecateFirstMeeting`，`FCastTutorialFight` 完成 |
| P2 | 冥界通关一次 | `EncountersCompletedCache.BossHecate01/BossScylla01/BossInfestedCerberus01/BossChronos01`；`RoomsEntered.*`；`ChronosBossOutro01`、`ZagreusPastFirstMeeting`、`HecateAboutChronosBossW01`；`ClearedRunsCache>=1`；`EnemyKills.Chronos`；`LastBossHealthBarRecord.Chronos=0` |
| P3a | 炼金可用 | `UseRecord.HermesUpgrade`、`HermesFirstPickUp`、`HecateAboutHermes01`；暗影与 AltRunDoor 的 `WorldUpgradesRevealed/Viewed` |
| P3 | 地表已开 | `WorldUpgrades(Added).WorldUpgradeAltRunDoor` |
| P4a | 莫洛斯入驻 | QuestLog、`MorosGrantsQuestLog`、`QuestsViewed.QuestUnlockMoros`、MorosUnlock、`MorosSecondAppearance` |
| P4 | 已解咒 | `MorosGrantsSurfacePenaltyCure01`、`WorldUpgradeSurfacePenaltyCure` |
| P5 | 地表通关一次 | `BossPolyphemus01/BossEris01/BossPrometheus01/BossTyphonHead01`、`ZeusPalaceFirstMeeting`、`PalaceBoonExit01`、`EnemyKills.TyphonHead=1` |
| P6(k) | 扎格列欧斯链第 k 场之前 | `RoomsEntered.I_Story01`；`ZagreusPastMeeting02…(k-1)`；`ZeusPalaceMeeting02`（k≥05 时） |
| P7a / P7b / P7 | 止风前、可买、已买 | 03 或 03_B、`HecateAboutStormStop01`；世界库存 `HadesSpearPoints=1`；`WorldUpgradeStormStop` |
| P8a | 止时可买 | `ChronosBossWonAgainstHim01`、`TyphonDefeatedWithStormStop`、世界库存 `MixerMythic=1`、`LifetimeResourcesGained.MixerIBoss` |
| P9 | 终局前 | `WorldUpgradeTimeStop`、`ZagreusPastMeeting04_2/04_3/05` |
| P10 | 真结局后 | `ReachedTrueEnding`、`TrueEnding*`、`TrueEndingFinale01` |
| P11a / P11b / P11c / P11 | 尾声各步 | 见 S11 各行 |

**资源**不放进预设，由每个测试按需写入**每席钱包**（D058-2 要求每席各付原价），形如 `--set seat1.Resources.PlantFMoly=3`。钱包按席存放的结构由 perseat 定；在它落地之前，只能写首席的原版 `GameState.Resources`，测试只能覆盖席 1。

**检查点**（房间入口快照：预设管不了，因为要原版选房、生成的结果）：

| 检查点 | 用途 | 造法 |
| --- | --- | --- |
| `cp:<区>Combat` ×8（F、G、H、I、N、O、P、Q 各一间战斗房） | T1 全部、2.3、2.5、5.2、5.5、11.8 | `reset <区Intro> --preset P*` → `door` → `checkpoint save` |
| `cp:<守卫房>` ×8 | T2 全部 | `reset <PreBoss> --preset P*` → `door <Boss>` → `checkpoint save` |
| `cp:I_PostBoss01`、`cp:Q_Story01` | 2.13、6.2、6.3、9.3、5.10、6.4 | 守卫胜利后出门进房时保存（检查点捕获的就是 `SetupHeroForEnding` 之后的状态） |
| `cp:I_ChronosFlashback01`、`cp:I_DeathAreaRestored`、`cp:EndCredits01` | 9.4–10.2 | 9.3/9.4/9.8 实测通过时保存（这些房间由演出函数建房，不是 `RoomSets` 选房） |
| `cp:N_Hub`、`cp:N_Opening01` | 3.7、5.1、5.3 | `reset N_Opening01 --preset P3/P4` |
| Hub | 所有 Hub 行 | 不需要检查点：`reset Hub_Main --preset P*`（**缺机制：hub**，冷启动直进 Hub 需构造一个已结束的 `CurrentRun`，原版读档进 Hub 走同一个 `DeathAreaRoomTransition`） |

**最少集合**：17 个预设，加 8 + 8 + 2 + 3 + 2 = 23 个检查点，覆盖全表。如果 `reset <地图> --preset` 能直接载入守卫房和战斗房（就像 `reset safe` 直载 `F_Reprieve01`），那 16 个战斗房和守卫房检查点都退化成“预设 + 地图”，必须保留的检查点只剩 7 个，都是演出建房的房间（`I_PostBoss01`、`Q_Story01`、回忆、恢复之家、片尾、`N_Hub`、`N_Opening01`）。直载是否等价于原版选房进入：`ChooseNextRoomData`、`LinkedRoom` 的副作用要比对，**待实机确认**。

**房间中途状态**（守卫第 k 段、对话中）不存检查点，按 D035 用原版动作从入口推进：`boss damage` 把血线推到阈值，`npc queue` 指定对话。如果之后发现推进不稳定，再考虑“`MapState` 快照”。这件事难度高：引擎侧对象和在途协程都要恢复（D035 成立条件①），不建议先做。

---

## 5. 缺口清单（现有 CLI/机制做不到的）

| # | 缺口 | 影响的行 | 方案建议 |
| --- | --- | --- | --- |
| G1 | **reset new <地图>**：新档冷启动到任意地图（现在固定 `F_Reprieve01`） | 0.1，所有预设 | `Reset.SAFE` 参数化，`StartNewGame(map)` 本来就收地图参数（`RunLogic.lua:312`） |
| G2 | **state set/apply/dump**：写原版字段、应用预设、导出 | 几乎所有行 | 测试工具（`tools/trio`、`tools/dual/reset.lua`），在 `Reset.apply` 之后、`StartRoom` 之前应用；自带 §0 第 6 条的不变量检查（`RunHistory` 与计数、`WorldUpgradesViewed`、对白记录两处） |
| G3 | **检查点落盘** | 全部 | 服务器 profile 下 `checkpoints/<名>.lua`，启动时载入；访客不写（D040） |
| G4 | **hub**：在 Hub 进入、选位、交互、跟随，包括访客的 Hub 视图、Hub 内换房（`DeathAreaSwitchRoom`）、出发门 | S1、S3–S4、S7–S8、S10–S11 的 Hub 行 | 新任务 `hub`。Hub 的 `OnUsed` 交互走 p5；`UseEscapeDoor`、`DeathAreaSwitchRoom` 接入 D039 投票（与 `AttemptUseDoor` 同一个投票状态机）；旧 `hub_*.lua`、`crossroads_*.lua` 等 purge 结论（D050） |
| G5 | **runend**：多人下“一夜结束”的判定 | 0.5、2.13、4.x、5.11、10.2、11.8 | 原版只看 `CurrentRun.Hero` 死亡（`DeathLoopLogic.lua:2`）。建议：一席死亡 → D026 倒地；**全队倒地或脚本 `KillHero`/`Kill(Hero)`** → 整队走原版 `KillHero`（在代表席上下文，D049）。p3 守卫白名单要包含 `KillHero` |
| G6 | **use <席> <对象>**：以某席身份执行原版对象的 `OnUsed` | 床、镜、矛、笼、船舵、`EndRunBoon`、774464、Hub 门、釜、NPC | 这就是 p5 的“OnUsed 按使用者”。CLI 调用的函数与按键交互相同（D037）：引擎的使用事件 → `InteractLogic.lua:303-353` |
| G7 | **dialog**：对白状态进快照、`talk advance`、`talk choose`（D057 投票）、`npc queue`（前态） | 所有 T4 行 | dialog 任务。`npc queue` 是前态 CLI，原版 `IsTextLineEligible` 判定不通过就拒绝；推进就是通知 `NarrativeLineNextInput`/`NarrativeLineChoiceInput` |
| G8 | **boss**：按原版 `Damage` 把守卫或对象推到指定血线 | T2b、T2c、5.2、9.1 | 测试工具 `env damage <目标> <到血量|比例>`。单次请求按血线截断，不跳阶段；转换由原版 `DamageEnemy`、`ChronosPhaseTransition` 等执行（astra 的 `damageCampaignEnemy` 思路，§6） |
| G9 | **screen**：关闭原版界面（结算画面） | 2.12、5.8、9.2 | `screen close runclear` 调原版 `CloseRunClearScreen`（`RunClearLogic.lua:241`）；界面状态进快照（D041） |
| G10 | **cauldron buy** 与每席付费、世界库存 | T5、3.4–3.6、4.1–4.8、7.3、8.3、11.4 | perseat（per-seat-resources R1–R7）+ dialog（D057 投票）。CLI 与釜按钮共用 `HandleGhostAdminPurchase` |
| G11 | **questlog**：命运之书查看和领奖 | 4.3、11.9 | 调原版查看与领奖的函数（`QuestPresentation.lua:112` 一带），具体函数**待查**；命运之书是世界界面 |
| G12 | **flashback**：回忆里玩家扮演克洛诺斯 | 9.3、9.4 | `SetupFlashback03` 把英雄换成克洛诺斯。多人下：其余席隐藏或冻结（D047-3 过场规则），回忆结束后恢复。是否让每席都扮演，**待定** |
| G13 | **credits**：片尾滚动状态进快照，`wait credits=done` | 10.1、10.2 | 快照带 `screen=credits, scrollEnded=<bool>`；访客用原版片尾界面显示 |
| G14 | **wait 条件扩展** | 全部 | `textline=<名>`、`upgrade=<名>`、`resource <席> <名> <比较> <n>`、`map=<名>`（含 Hub）、`dialogue=idle|playing`（p2 已在做）、`credits=done`、`vote=…` |
| G15 | **访客读回扩展** | 全部 | 访客 `view status` 增加：对话框文字、界面（结算画面、釜、命运之书、片尾）、本席钱包、Hub 房间名；与服务器同名字段可以逐项比对 |
| G16 | **mid-room 状态**（可选） | 守卫中段、对话中 | 先不做，见 §4.2 末段 |
| G17 | **直载房间与原版选房的等价性** | 预设代替检查点时 | 一次性实机比对（`ChooseNextRoomData` 和 `LinkedRoom` 的副作用、`BiomeDepth`、`RoomCountCache`） |
| G18 | **scale** 对读回的影响 | T2 | 守卫血线按比例写，绝对血量读回按 `scale` 系数换算 |

各段需要用户或 lead 定的事（文中标作 **待定**）：

1. 可重复配方（暗影）是个人还是世界：3.4。
2. 诅咒和 `SurfacePenaltyCumulativeDamage` 每席一份还是每夜一份：3.7、3.8。
3. 死亡演出的主角，以及莫洛斯判定用哪一席的英雄：4.6、11.8。
4. 结算画面谁来关：T2d。
5. 船舵由谁操作、是否投票：5.5。
6. 读钱包的对白条件用代表席还是团队视图：7.1、8.2。
7. 回忆的多人表现：G12。
8. 发条目标是世界级还是每席：2.5。
9. 工具是个人还是世界：11.4。
10. Hub 内换房是否投票：T6a。

---

## 6. 与 astra 路线的对照

| astra 章节 | 本清单 | astra 的做法 | 能否沿用 |
| --- | --- | --- | --- |
| `fresh_opening` | 0.1 | 四席绑定原房角色；拍摄前把客席移到首席旁 | 只能沿用“新档从 `F_Opening01` 起”这一事实。四席绑定不等于访客呈现，要按 D040 读回。移动客席是拍摄捷径，不是被测动作 |
| `underworld` | 2.1–2.15 | “分别结算四位守卫”；守卫用 `damageCampaignEnemy` 按血线截断走原版 `Damage`；普通战斗用“持续清场”直接 `Kill` | 截断到血线的思路可借给 G8。“持续清场”合在一起会把整场遭遇折叠成一个动作，按 D035 要拆成 T1b、T2b、T2c 各自的边。四场在“一夜”内连续跑是流程测试，不是跳转测试 |
| `surface_open` | 3.6 | 釜上直接购买，前态“原釜有足额材料” | 事实相符（`WorldUpgradeData.lua:433-451`）。但 astra 漏了暗影的 `CookTime=12` 和 `UseCauldronCookComplete` 这一步（3.4、3.5），也漏了 `AlchemyUnlocked` 的来源（3.1–3.3）。材料直接写钱包可以沿用，但要按 D058 写每席 |
| `surface_curse_witnessed` | 4.6 | “原版死亡演出选中莫洛斯的解咒对白” | 门槛事实相符。astra 把 QuestLog、`MorosGrantsQuestLog`、查看 `QuestUnlockMoros`、MorosUnlock、`MorosSecondAppearance` 全部压进前态，本清单拆成 4.1–4.5 五条必经边。`docs/campaign-route.md` 写的“Cast QuestLog, open the Fated List and actually view QuestUnlockMoros”漏了中间的 `MorosGrantsQuestLog` 死亡对白（`RequirementsData.lua:93-101`） |
| `surface_cured` | 4.8 | 交配方付四种材料 | 事实相符 |
| `surface` | 5.1–5.11 | 四个独立守卫场景，各自领奖、出门、四席重绑 | 独立场景符合 D035。但灵魂塔（5.2、5.3）、船舵（5.5）、宫殿回营（5.10、5.11）在 astra 中只是路线代码的报价，不是独立验收的边 |
| `spear_used` | 6.3 | 前态 `ZagreusPastMeeting04_3`，“五项计数各增一次” | 前态条件相符（`RoomDataI.lua:3616-3626`）。“五项计数”是 astra 自己的证据格式（`UseRecord` 等），本清单的后态改为世界库存 `HadesSpearPoints` 和镜子解锁。astra 也漏了 01–04_3 会面链本身（6.1、6.2），以及每场会面以 `KillHero` 结束、需要单独一夜 |
| `storm_stop` | 7.3 | “满足原配方前置” | 漏了 `HecateAboutStormStop01` 的三条前置（`ZeusPalaceMeeting02`、03/03_B、本夜进过守卫房）。本清单拆成 7.1、7.2、6.4 |
| `typhon_after_storm_stop` | 7.4、7.5 | “两种材料从 0 增至 1” | 事实相符（`CheckTyphonReward`）。多人下 Mythic 要进世界库存（D058-1），不能进拾取者钱包。7.6 的地表门锁 astra 没列 |
| `time_stop` | 8.1–8.3 | 同上 | 漏了出口锁（8.2，`DeathLoopData.lua:4488-4504`），这是可以单独测试的门槛 |
| `finale` | 9.1–9.8 | “从塞勒涅的原生交互进入终局叙事，推进十一句对白”，证据是 `TrueEndingFinale01` | **偏差**：`TrueEndingFinale01` 播在 `EndCredits01` 里（`EncounterData_Story.lua:2612-2693`），不是塞勒涅交互。塞勒涅的是 `SeleneTrueEnding01`（`NPCData_Selene.lua:251-394`）。astra 用 `EndingCredits` 场景直接起步，跳过了最终克洛诺斯（无限抗拒）、`ZagreusPastMeeting06`、回忆、恢复之家，这些在本清单是 8 条必经边 |
| `credits_started`、`credits_finished` | 10.1、10.2 | 等原版滚动结束 | 事实相符（`EndCreditsExitTimer`）。本清单补充：退出用 `Kill(Hero)`，跳过死亡演出 |
| 尾声（`campaign-route.md` Three Fates） | 11.1–11.9 | 路线代码，有礼物、信物、G 区三房 | 事实大致相符（`FatesDiscovered`）。连续战役靠流程攒出礼物线；本清单每条只抽一档，其余写入前态 |

**不能沿用的 astra 捷径与原因**：

1. **连续战役与路线策略**（`route.py` 的 `next_action`、runner 一路跑完）：这是流程测试。D035 和 D059 要求每条边独立造前态，所以整条路线只能当作导出预设的来源，不能当验收。
2. **持续清场**（一次请求清完整场遭遇，含多波）：把多个状态跳转合成了一个；守卫的阶段转换也被吞进清场回执。按 D035，拆成 T1b、T2b、T2c。
3. **单进程四席**（零席权威 + 四个 CLI 客户端，访客不是原生呈现）：它不验证 D040 的隔离、D041 的状态推导呈现、D036 的屏障，也不覆盖三端读回。D059 明确说 astra 只证明了原版主线可走。
4. **首席即原版英雄、访客为旁表**（例如钱包 `hub_wallet` 的不对称、送礼在首席英雄上运行）：与 D049 和 D058 冲突，见 per-seat-resources §6。
5. **拍摄前把客席移到首席旁、独立场景重演和历史实机混用作章节证据**：截图和视频只是附件（D038）。章节证据要换成本清单每行的数据读回。
6. **`stage prepare` 的场景预设**：在旧的 Campaign 舞台上运行（D029 冻结）。前态构造改用 trio 的 `reset --preset` 与检查点（§4）。

---

## 7. 建议的实现顺序

1. **原语先行**：G1（reset new）、G2（state set/apply/dump 与不变量检查）、G3（检查点落盘）、G14（wait 条件）。都是测试工具，不碰 `src/`，可马上开工。做完即可在现有能力下跑通：S0 的 0.1–0.3、所有 T1 实例、2.5、2.6、5.3、6.1。
2. **boss（G8）与 screen（G9）**：解锁 S2 四守卫、S5 四守卫，以及 7.4、7.7、9.1、9.2。依赖少，只需测试工具，外加读回字段。
3. **p2、p4、perseat**：每席奖励、每席钱包、世界库存。解锁 T2e、T5、6.3、7.5，以及所有釜购买行。
4. **runend（G5）与 hub（G4）**：解锁所有回营行与 Hub 行（S1、S3–S4、S7–S8、S10）。hub 要等 purge 阶段对旧 `hub_*`/`crossroads_*` 的结论。
5. **dialog（G7）与 p5（G6 use）**：解锁所有 T4 行，以及床、镜、矛、笼、船舵、宫殿。投票与 D057 共用。
6. **flashback（G12）与 credits（G13）**：S9 后半段、S10。
7. **尾声 S11**：最后做；送礼线抽样。
8. scale 与 X 类多人边穿插进行（X1、X2 已有基础）。

按区域分批实机验收的顺序：S0 → S2 → S1 → S3 → S5 → S4 → S6 → S7 → S8 → S9 → S10 → S11。S5 排在 S4 前，是因为解咒前可以用 `god lock` 屏蔽诅咒伤害，先验地表房间与守卫。每批跑通后，用 `state dump` 导出下一批的预设。

## 8. 待实机确认

- 引擎在新档时是否总从 `F_Opening01` 起（0.1）。
- 首次 Hub 的赫卡忒对白是否阻塞出口（1.1）。
- `QuestUnlockMoros` 是否要到下一次回营才能看（4.3）。
- `SumPrevRooms=3` 是否含当前房（11.8）。
- 斯库拉的结束对白键（2.9）。
- 恢复之家各句能否跳过（9.7）。
- 直载房间与原版选房是否等价（G17）。已实测，结果见 `docs/milestone.md` §6：房间内容相同，本夜位置（深度、历史、前一房计数）不同。
- `ClearUpgrades` 是否移除 `SurfacePenalty`（5.9）。
- `HecateAboutTyphonFight03_B` 的实际触发场景（7.1）。
