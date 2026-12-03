# M0 里程碑实机验收报告（前半段：S0–S5 与多人专属边 X1–X5）

> 对应任务：`mrun`（前半段 `h2t-mrun-a`，依据 D059 / `docs/research/milestone-transitions.md` / `docs/milestone.md`）
> 覆盖范围：累加预设 `P3a`、`P3`、`P4a`、`P4`、`P5`；主线转移 S0（`0.1`–`0.5b`）、S1（`1.1`–`1.4`）、S2（`2.1`–`2.16`）、S3（`3.1`–`3.8` 与 `3.5b`）、S4（`4.1`–`4.9`）、S5（`5.1`–`5.11`）及多人专属边 X1–X5，共 **63 / 63 条边全部通过**，已发布 **7 支中文 OBS 三端联机录像**，真实 `Saved Games\Hades II` 零改动。

---

## 1. 累加区段预设与离线校验

在 `tools/milestone/presets/` 新增前半段所需累加预设，每条字段与原版脚本逐一核对，并由 `tests/milestone_presets_a.lua`（已注册进 `tests/all.py`）离线对本机原版脚本做规则与不变式校验：

| 预设 | 基线 | 关键主线进度 |
| :--- | :--- | :--- |
| `P3a` | `P2` | 赫尔墨斯首遇并完成 `HecateAboutHermes01`（地表开门前置炼金已揭示） |
| `P3` | `P3a` | 购买 `WorldUpgradeAltRunDoor`（地表出发门 `555784` 已开，尚未解咒） |
| `P4a` | `P3` | 购买 `WorldUpgradeQuestLog`、莫洛斯入驻（`WorldUpgradeMorosUnlock` + `MorosSecondAppearance`） |
| `P4` | `P4a` | 带地表诅咒阵亡触发 `MorosGrantsSurfacePenaltyCure01` 并购买解咒咒语 `WorldUpgradeSurfacePenaltyCure` |
| `P5` | `P4` | 地表通关一次（`BossTyphonHead01`、`EnemyKills.TyphonHead`、`ClearedSurfaceRunsCache` 与奥林匹斯宫殿首遇 `ZeusPalaceFirstMeeting` / `PalaceBoonExit01`） |

离线验收脚本：`tests/milestone_presets_a.lua`，已纳入 `tests/all.py`。

---

## 2. 验收过程中发现并修复的真实联机 Bug

所有修复均落在 `src/` 并配套回归单测，经 trio 三端实机复验通过：

1. **首遇祝福主线对白与使用记录缺失（`0.4`、`3.2`）**
   - 文件：`src/hack/stock_reward.lua`、`tests/reward_cli.lua`
   - 根因：D078 祝福直开分享路径未补写 `HandleLootPickup` 的 `RecordUse` / `LootTypeHistory` / `LootBiomeRecord`，且未播放祝福上的主线首遇对白（如 `ApolloFirstPickUp`、`HermesFirstPickUp`）。
   - 修复：新增 `recordLootPickup` 与 `pickupMainlineLines`，主线祝福首遇对白以触发席为主语共享播放，结束后再开放选单。
2. **Boss 战尾对白被错误拉去走 NPC 聚集（`0.5b`、`2.7`、`2.10`）**
   - 文件：`src/hack/dialogue.lua`、`tests/dialogue_stock.lua`
   - 根因：Boss 击杀演出内的主线对白（如 `HecateBossOutro01`）在输入封锁状态下触发，无 `actionSeat`，误入 D066 步行聚集导致卡死。
   - 修复：限定仅由在线席通过 `UseNPC` 触发的主线对白（`actionSeat ~= nil` 且 `source.OnUsedFunctionName == "UseNPC"`）才执行聚集。
3. **斯库拉群体血条在联机缩放后卡在 50% 软锁（`2.9`）**
   - 文件：`src/hack/enemy_scale.lua`、`tests/enemy_scale.lua`
   - 根因：`LockEnemyScale` 放大待生效成员血量后未重算 `enc.GroupMaxHealth` / `GroupHealth`，导致乐队阶段阈值失配。
   - 修复：在 `LockEnemyScale` 缩放完待生效单位后同步重算 `GroupMaxHealth` / `GroupHealth`。
4. **哀悼原野 `H_GhostWall` / `FogEmitter2` 原生崩溃 `Hades2.exe+0x29ed1a`（`2.1`–`2.4`）**
   - 文件：`src/hack/seat_world.lua`、`tests/bossmp_stock.lua`
   - 根因：单元素 `DestinationIds` 未交换入 `Id`、群体 `NotifyOutsideDistanceAll` 丢失 `Id`，且原生 `Thing` 在 `Destroy`/`Kill` 销毁前未取消未决距离通知。
   - 修复：修正单目标与群体通知参数并在 `Destroy`/`Kill` 钩子中先调用 `CancelNotify`。
5. **釜烹饪完成（`UseCauldronCookComplete`）在本地十字路口未走权威领取（`3.4`、`3.5`）**
   - 文件：`src/hack/guest_gate.lua`、`src/hack/hub_claim.lua`、`src/hack/world_purchase.lua`、`src/protocol/messages.lua`、`tests/hub_claim_stock.lua`、`tests/seat_world_buy.lua`
   - 根因：本地十字路口点击烹饪完成的大釜被 guest gate 拦截，未作为 `cook` 申请上报权威端清除 `CookStatus` 并按世界/个人资源规则发奖。
   - 修复：新增 `hubClaim` 的 `cook` 路由（世界产物如 `MixerShadow` 只入世界库存一次；个人产物按 `H2TPayers` 发给每位出资席）。
6. **十字路口主线对白/购买后出口门解锁与 50 s 队列拥堵（`2.14`、`2.15`、`4.8`、`4.9`）**
   - 文件：`src/client/hub_local.lua`、`src/hack/hub_mode.lua`、`src/authority/hub_stream.lua`、`tools/dual/guest-probe.lua`、`tests/hub_local.lua`
   - 根因：
     - `HubLocal.reinstall` 仅传 `"personal"` 未同步 `part=="all"` 时的 `CurrentRun.TextLinesRecord` 主线记录，且未刷新 `Hub_Main` 出口门 `391697` 的 `BlockedByNarrative` 状态；
     - `reinstall` 与本地模式 `Stream.scan` 每次都推送约 3 MB 的整份 `CurrentRun`（`"R"` 单元），在 64 KB/s 限速下耗时 44–62 s，阻塞 `hubMerge` 并导致后续上行提交过时。
   - 修复：将 `CurrentRun` 个人键拆分为独立轻单元 `"Rp"`，`reinstall` 与本地 `Stream.scan` 使用 `partial=true` 跳过世界 `"R"`/`"R$"`，新增 `HubLocal.refreshHubExit(g)` 刷新出口门封锁状态，重装延迟由 ~50 s 降至 < 0.1 s。
7. **开场房 `WaitUntilPickup=true` 与非 `SpawnRoomReward` 掉落的祝福死锁（`3.1`、`3.2`、`3.7`、`4.6`、`4.9`、`5.1`）**
   - 文件：`src/hack/reward.lua`、`src/hack/stock_boon.lua`、`tests/reward_cli.lua`
   - 根因：`OpeningGeneratedF`/`OpeningGeneratedN` 调用 `SpawnRoomReward(enc, { WaitUntilPickup = true })` 在返回前即挂起等待 `UIData.BoonMenuId`，而 `ObserveRoomReward` 在返回后才注册奖励；同时 `HermesFirstPickUp` 通过 `GiveLoot("HermesUpgrade")` 直接 `CreateLoot` 也不经 `SpawnRoomReward`；且 `Stock.firstClaim` 未唤醒 `UIData.BoonMenuId`。
   - 修复：挂钩 `CreateLoot`（`ObserveCreatedLoot`）即时登记免费共享祝福（保持商店付费商品与普通非 `WaitUntilPickup` 掉落路径不变），并在 `Stock.firstClaim` 补发 `notifyExistingWaiters(UIData.BoonMenuId)` 与 `notifyExistingWaiters(source.NotifyName)`。
8. **`SetupHeroForEnding` 在离房期间漏清客机祝福（`5.9`）**
   - 文件：`src/hack/seat_context.lua`、`tests/seat_context.lua`
   - 根因：`Q_Boss01`/`I_Boss01` 在 `LeavePostPresentationEvents` 调用 `SetupHeroForEnding`，此时 `room.Leaving=true` 已使 `guest_input.lua` 将客机单位退场为 `betweenRooms`，`s.seats[2]` 为空，`otherSeats()` 跳过席 2，导致席 2 带着祝福进入结局房。
   - 修复：新增 `HERO_EVENTS_ALL_RUN` / `allRunHeroes`，使 `SetupHeroForEnding` 对 `s.heroes.byKey` 中的全部本夜席位英雄表执行清理、回满血并刷新 `TraitDictionary`（并兜底初始化 `hero.SpeechParams`）。
9. **奥林匹斯宫殿阿波罗 `ActivatePalaceExitPoint` 被误判为本地演出导致 `Q_Story01` 软锁（`5.11`）**
   - 文件：`tools/research/talk_effects.py`、`src/gameplay/talk_effects.lua`、`docs/research/dialogue-talk-effects.md`
   - 根因：`talk_effects.py` 的 `WORLD_SINKS` 未包含 `ProcessTextLines`，导致 `ActivatePalaceExitPoint`（`PresentationBiomeQ.lua:2749`，执行 `UseableOn({ Id = 792347 })` 与 `ProcessTextLines` 激活 `EndRunBoon`）被归类为 `L`，客机私聊播放 `ApolloPalaceFirstMeeting` 时不上报 `talkEffect`，权威端 `792347` 永久不可用。
   - 修复：将 `ProcessTextLines` 加入 `WORLD_SINKS` 并重生成 `talk_effects.lua`（`--check` 通过，仅 `ActivatePalaceExitPoint` 转为 `A`）。

---

## 3. 已发布的中文 OBS 实机验收录像

所有视频均经 `publish.py` 发布至视频站并挂接对应读回表，录屏期间三窗口（席 1 客机 / 席 2 客机 / 权威端）均非黑屏且 `userObsFilesUnchanged = true`：

| Key | 标题 | 文件 | 时长 | 通过边数 |
| :--- | :--- | :--- | ---: | ---: |
| `mrun/s0` | M0 S0 新档开场（0.1-0.5 与 0.5b 赫卡忒首夜抽样） | `videos/mrun-20261202-202419-455879.mp4` | 165.2 s | 6 / 6 |
| `mrun/s1` | M0 S1 十字路口（1.1-1.4：赫卡忒对白、本地换房、冥界出发、二夜解釜） | `videos/mrun-20261202-202524-674047.mp4` | 47.0 s | 4 / 4 |
| `mrun/s2` | M0 S2 冥界一夜（2.1-2.16：四区战斗、奖励笼、发条目标、四守卫、首胜回营与出口锁） | `videos/mrun-20261203-012844-085924.mp4` | 861.6 s | 19 / 19 |
| `mrun/s3` | M0 S3 地表开门（3.1-3.8：赫尔墨斯、炼金、暗影烹饪、地表门与地表诅咒） | `videos/mrun-20261203-015812-203010.mp4` | 144.4 s | 9 / 9 |
| `mrun/s4` | M0 S4 莫洛斯与解咒（4.1-4.9：命运之书、莫洛斯入驻、带咒死亡、花园与解咒） | `videos/mrun-20261203-021544-409669.mp4` | 250.8 s | 9 / 9 |
| `mrun/s5` | M0 S5 地表一夜（5.1-5.11：埃费拉灵魂塔、四守卫、船舵投票、奥林匹斯宫殿回营） | `videos/mrun-20261203-031820-746653.mp4` | 532.6 s | 11 / 11 |
| `mrun/x` | M0 多人专属边 X1-X5（倒地复活、掉线解投票、分票、中途加入与缩放、代表席接管） | `videos/mrun-20261203-034041-250024.mp4` | 108.5 s | 5 / 5 |

---

## 4. 三端实机读回总表（63 / 63 全部通过）

所有分段均在 trio 锁内经 `isolation.py compare` 确认真实 `Saved Games\Hades II`（13 个文件）完全未改动（`equal = true`），所有战斗房木偶数 > 0、十字路口两客机均为 `mode=local`，`viewGuard` 增量为 `+0/+0`，`gatePersist` / `gatePlatform` 增量为 `0/0/0/0`。

### 4.1 S0 新档开场（6 / 6，`tools/milestone/live-mrun-s0s2.ps1`）

| 边 | 前态 | 动作 | 权威与两访客读回 | 结论 |
| :--- | :--- | :--- | :--- | :--- |
| 0.1 | `GameState=nil`（冷启动） | `trio reset new F_Opening01`（原版 `StartNewGame`） | `map=F_Opening01 enc=OpeningEmpty RunHistory={} Completed=0`; 木偶 19/19, vg+0/+0, iso=0/0/0/0 | PASS |
| 0.2 | 0.1 后态（`OpeningEmpty` 完成，出口解锁） | `trio exit 1 start; trio exit 2 confirm`（D039 投票走原版门） | `map=F_Combat01 enc=FIntroFight loot=ApolloUpgrade h1=F_Opening01`; 木偶 18/18, vg+0/+0, iso=0/0/0/0 | PASS |
| 0.3 | 检查点 `mrunFCombat01`，`god all lock` | `trio env clear`（原版逐波 Kill） | `completed=true FIntroFight=1 reward=2000045`; 木偶 19/19, vg+0/+0, iso=0/0/0/0 | PASS |
| 0.4 | 0.3 后态（未写 `ApolloFirstPickUp`） | `reward take 1` → 推进 `ApolloFirstPickUp` → 两席各选祝福 | `ApolloFirstPickUp=true UseRecord=1 seen=True/True 席1=ApolloWeaponBoon 席2=ApolloWeaponBoon`; 木偶 17/17, vg+0/+0, iso=0/0/0/0 | PASS |
| 0.5 | `F_Combat01`（`P1-pre`，已清场，席 1 倒地，席 2 1 HP） | `trio hurt 2 5`（全员倒地触发 `KillHero` 回营） | `map=Hub_Main Completed=0 cauldron=UseLockedSystemObjectPresentation`; G1=local:Hub_Main:peers=1 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |
| 0.5b | `F_Boss01`（`P0` 首夜，赫卡忒推至末阶段） | `boss kill` → 双席回营 → `HecateFirstMeeting_B` | `EnemyKills.Hecate=1 HecateFirstMeeting_B=true hubTalk state=done ok=1,2`; G1=local:Hub_Main:peers=1 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |

### 4.2 S1 十字路口（4 / 4，`tools/milestone/live-mrun-s0s2.ps1`）

| 边 | 前态 | 动作 | 权威与两访客读回 | 结论 |
| :--- | :--- | :--- | :--- | :--- |
| 1.1 | `Hub_Main`（`P1-pre`，`CompletedRunsCache=0`，两席在赫卡忒旁） | `trio hub talk 1 NPC_Hecate_01 HecateFirstMeeting` + 推进 | `server=true G1=true G2=true seen=True/True`; G1=local:Hub_Main:peers=1 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |
| 1.2 | `Hub_Main`（`P1-pre`，未说 `HecateFirstMeeting`，验证 §8 不锁门） | `trio hub switch 1/2 Hub_PreRun`（D068 本地自由换图） | `hubPositions 1:Hub_PreRun 2:Hub_PreRun`; G1=local:Hub_PreRun:peers=1 G2=local:Hub_PreRun:peers=1 vg+0/+0 | PASS |
| 1.3 | 1.2 后态（`P1-pre` 在 `Hub_PreRun`） | `trio hub use 1/2 420947`（冥界出发门同步点） | `hubDepart door=420947 state=done ok=1,2 room=F_Opening01 enc=FCastTutorialFight Completed=1`; 木偶 19/19, vg+0/+0, iso=0/0/0/0 | PASS |
| 1.4 | `Hub_Main`（`P1`，`RunHistory=1`） | `trio hub use 1 558175`（读回釜 558175 可用状态） | `Completed=1 cauldron fn=UseGhostAdmin`; G1=local:Hub_Main:peers=1 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |

### 4.3 S2 冥界一夜（19 / 19，`tools/milestone/live-mrun-s0s2.ps1`）

| 边 | 前态 | 动作 | 权威与两访客读回 | 结论 |
| :--- | :--- | :--- | :--- | :--- |
| 2.1-F | `reset new F_Combat05 --preset P2`，清场领奖 | `trio exit 1 start; trio exit 2 confirm` | `next=F_Shop01 enc=Shop biomes=1`; 木偶 30/30, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.1-G | `reset new G_Combat03 --preset P2`，清场领奖 | `trio exit 1 start; trio exit 2 confirm` | `next=G_Combat16 enc=GeneratedG biomes=2`; 木偶 31/31, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.1-H | `reset new H_Combat04 --preset P2`，清场领奖 | `trio exit 1 start; trio exit 2 confirm` | `next=H_MiniBoss02 enc=MiniBossLamia biomes=3`; 木偶 8/8, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.1-I | `reset new I_Combat01 --preset P2`，清场领奖 | `trio exit 1 start; trio exit 2 confirm` | `next=I_Combat10 enc=GeneratedI_GoalReward biomes=4`; 木偶 44/44, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.2 | `reset new F_MiniBoss01 --preset P2`，`god all lock` | `trio env clear` | `enc=MiniBossTreant completed=true reward=2000034`; 木偶 17/17, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.3 | `reset new H_Combat04 --preset P2`（`cage=2000033`） | `trio use 2 <cage>` → `env clear` → 领取全部笼中奖励 | 领前 `exitsUnlocked=nil`，`cages=2/2/2`，领后 `exitsUnlocked=true`; 木偶 7/7, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.4 | `H_Combat01`（单门，累计 2 H 战）与 `H_Combat01`（累计 4 H 房） | 原版出口投票（D039） | 2 战后=`H_Bridge01`，4 房后=`H_PreBoss01`; 木偶 6/6, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.5 | `reset new I_Intro --preset P2`（`RemainingClockworkGoals=5`）→ `enter I_Combat01` | `env clear` → 领取 `ClockworkGoal` 奖励 | `RemainingClockworkGoals 5 -> 4`（世界级 D061-5）; 木偶 30/30, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.6 | `I_Combat01`（`RemainingClockworkGoals=1` → 领后归 0） | `trio exit 1 start; trio exit 2 confirm` | `RemainingClockworkGoals=0 next=I_PreBoss01`; 木偶 7/7, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.7 | `F_PreBoss01` → `enter F_Boss01`（`P2`） | `boss phase 2` → 末阶段 → `boss kill` → 双席领 `MixerFBossDrop` | phase2 ok，席 1 `MixerFBoss 0->1`，席 2 `0->1`; 木偶 17/17, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.8 | 2.7 后态（`F_Boss01` 出口解锁） | 出门投票进 `F_PostBoss01` 再进 `G_Intro` | `F_PostBoss01 -> G_Intro, EnteredBiomes=2 BiomeDepth=1`; 木偶 26/26, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.9 | `G_PreBoss01` → `enter G_Boss01`（`P2`） | `boss phase 2 --unit all` → `boss kill` → 双席领珠 → 出门到 `H_Intro` | 席 1 `MixerGBoss 0->1`，席 2 `0->1`，`G_PostBoss01 -> H_Intro`（§8 确认无 `BossOutroTextLineSets`）; 木偶 3/3, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.10 | `H_PreBoss01` → `enter H_Boss01`（`P2`） | `boss phase 2` → 末阶段 → `boss kill` → 双席领料 → 出门到 `I_Intro` | 席 1 `MixerHBoss 0->1`，席 2 `0->1`，`H_PostBoss01 -> I_Intro`; 木偶 17/17, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.11 | `I_PreBoss01` → `enter I_Boss01`（`P2`） | `boss phase 2` → 推进至第 2 相第 6 段 | `Chronos#609246 hp=12149/24000 stage=6/8 phase=2/2 inv=none`; 木偶 7/7, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.12 | 2.11 后态（克洛诺斯第 2 相第 6 段） | `boss kill` → `runclear close 1/2` → 双席领黄道沙 | `Cleared=true ClearedRuns 1->2`，席 1 `MixerIBoss 0->1`，席 2 `0->1`; 木偶 2/2, vg+0/+0, iso=0/0/0/0 | PASS |
| 2.13 | `reset new I_PostBoss01 --preset P1`（未见过扎格列欧斯） | `use 1 DreamBed01` → `NightMirror01` → `NPC_Zagreus_Past_01` 推进到底 | `Bed=1 Mirror=1 Zag=true map=Hub_Main`; G1=local:Hub_Main:peers=1 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |
| 2.14 | `Hub_Main`（`P2a` + `CurrentRun.EnemyKills.Chronos=1`，未说 `HecateAboutChronosBossW01`） | `trio hub switch 1 Hub_PreRun`（验证 `BlockHubExitForNarrative` 锁门） | switch 被拒=True，G1 留在 `Hub_Main`; G1=local:Hub_Main:peers=1 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |
| 2.15 | 2.14 后态（出口被锁） | `hub talk 1 NPC_Hecate_01 HecateAboutChronosBossW01` 推进 → `hub switch 1 Hub_PreRun` | `HecateAboutChronosBossW01=true`; G1=local:Hub_PreRun:peers=0 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |
| 2.16 | `F_Combat02` 已清场，席 2 倒地（`hp=0/30`） | `trio enter F_Combat03`（换房复活） | 席 2 新房 `hp=1/30`（D026 1 HP 复活）; 木偶 31/31, vg+0/+0, iso=0/0/0/0 | PASS |

### 4.4 S3 地表开门（9 / 9，`tools/milestone/live-mrun-s3s5.ps1`）

| 边 | 前态 | 动作 | 权威与两访客读回 | 结论 |
| :--- | :--- | :--- | :--- | :--- |
| 3.1 | `F_Opening01`（`P2` + `G_Intro=2` + `ZeusUpgrade`，无 `HermesUpgrade`） | `reset new F_Opening01` → 领开场祝福并 `env clear` | `NPC_Hermes_01` 在场=True; 木偶 20/20, vg+0/+0, iso=0/0/0/0 | PASS |
| 3.2 | 3.1 后态（赫尔墨斯在场） | 与 `NPC_Hermes_01` 对话推进 `HermesFirstPickUp` → 双席领 `HermesUpgrade` 各选祝福 | `UseRecord.HermesUpgrade=1 HermesFirstPickUp=true 席1=HermesCastDiscountBoon 席2=SprintShieldBoon`; 木偶 20/20, vg+0/+0, iso=0/0/0/0 | PASS |
| 3.3 | `Hub_Main`（`P2` + `UseRecord.HermesUpgrade=1`） | `hub talk 1 NPC_Hecate_01 HecateAboutHermes01` + 推进 | `server=true G1=true G2=true`; G1=local:Hub_Main:peers=1 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |
| 3.4 | `Hub_Main`（`P3a`，每席 命运布 3 / 灰 30 / 灵魂 30） | `hub buy 1 WorldUpgradeMixerShadow` + `buy confirm 2` | `hubBuy state=done CookStatus=WorldUpgradeMixerShadow:12` 席 1/2 命运布 `0/0`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 3.5 | `Hub_Main`（`P3a` + `CookStatus[558175]=WorldUpgradeMixerShadow, TimeRemaining=0, MixerShadow=0`） | `trio hub use 1 558175`（`UseCauldronCookComplete`） | `fn=UseCauldronCookComplete CookStatus=nil` 世界库存 `MixerShadow 0->1`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 3.5b | `F_Combat02`（`P3a` + `CookStatus TimeRemaining=1`，出口解锁） | 出门投票进新房（`GamePhaseTick` → `CookTimeTick`） | `next=F_Combat10 TimeRemaining=0`; 木偶 17/17, vg+0/+0, iso=0/0/0/0 | PASS |
| 3.6 | `Hub_Main`（`P3a`，每席 摩利 3 / 余烬 1，世界库存暗影 2） | `hub buy 1 WorldUpgradeAltRunDoor` + `buy confirm 2` → 切 `Hub_PreRun` | `AltRunDoor=true` 暗影 `2->1`，障碍 `558268` 消失=True; G1=local:Hub_PreRun G2=local:Hub_Main vg+0/+0 | PASS |
| 3.7 | `Hub_PreRun`（`P3` 地表已开未解咒） | `trio hub use 1/2 555784`（地表门）→ `N_Opening01` 领开场祝福并清首波 | `hubDepart door=555784 state=done room=N_Opening01` 席 1 咒=True 席 2 咒=True; 木偶 15/15, vg+0/+0, iso=0/0/0/0 | PASS |
| 3.8 | `N_Opening01`（3.7 后态，清场关无敌，满血 30/30） | 轮询地表诅咒每 5 s 扣血与每席累计字段（D061-4） | 席 1 HP `30->27` (`SurfacePenaltyCumulativeDamage=2`)，席 2 HP `30->27` (`SurfacePenaltyCumulativeDamage=2`); 木偶 15/15, vg+0/+0, iso=0/0/0/0 | PASS |

### 4.5 S4 莫洛斯与解咒（9 / 9，`tools/milestone/live-mrun-s3s5.ps1`）

| 边 | 前态 | 动作 | 权威与两访客读回 | 结论 |
| :--- | :--- | :--- | :--- | :--- |
| 4.1 | `Hub_Main`（`P3`，每席 摩利 2 / 灰 2 / 银 1） | `hub buy 1 WorldUpgradeQuestLog` + `buy confirm 2` | `hubBuy state=done WorldUpgradeQuestLog=true`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 4.2 | `F_Combat02`（`P3` + `WorldUpgradeQuestLog`，清场） | 席 1 倒地 + 席 2 致死 → 推进死亡对白 `MorosGrantsQuestLog` | `GameState=true CurrentRun=true seen=True/True`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 4.3 | 4.2 同夜（验证 §8 不可看）+ 次夜 `Hub_Main`（`CurrentRun` 无 `MorosGrantsQuestLog`） | `trio questlog 1 view QuestUnlockMoros` | 同夜被拒=True（§8 证实），次夜 `QuestsViewed=true`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 4.4 | 4.3 后态（`QuestsViewed.QuestUnlockMoros=true`，每席 命运布 3 / 颠茄 1） | `hub buy 1 WorldUpgradeMorosUnlock` + `buy confirm 2` | `hubBuy state=done MorosUnlock=true`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 4.5 | `F_Combat02`（`P3` + `MorosUnlock`，未播 `MorosSecondAppearance`） | 双席致死 → 推进死亡对白 `MorosSecondAppearance` | `MorosSecondAppearance=true seen=True/True`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 4.6 | `N_Opening01`（`P4a`，两席均带 `SurfacePenalty=True/True`） | 双席致死 → 推进 `MorosGrantsSurfacePenaltyCure01` | `MorosGrantsSurfacePenaltyCure01=true seen=True/True`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 4.7 | `Hub_Main`（`P4a` + 花园地块 `558335` 成熟） | `trio hub use 1 558335`（T7 收获申请进席 1 钱包） | 席 1 颠茄 `0->1`，席 2 不变 `0`; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 4.8 | `Hub_Main`（`P4a` + `MorosGrantsSurfacePenaltyCure01`，每席四材各 2） | `hub buy 1 WorldUpgradeSurfacePenaltyCure` + `buy confirm 2` | `hubBuy state=done Cure=true` 两席扣费; G1/G2=local:Hub_Main vg+0/+0 | PASS |
| 4.9 | 4.8 后态（刚购解咒咒语，双席切至 `Hub_PreRun`） | `trio hub use 1/2 555784`（地表门）→ `N_Opening01` 领开场祝福并清首波 | `map=N_Opening01` 席 1 咒=False 席 2 咒=False; 木偶 15/15, vg+0/+0, iso=0/0/0/0 | PASS |

### 4.6 S5 地表一夜（11 / 11，`tools/milestone/live-mrun-s3s5.ps1`）

| 边 | 前态 | 动作 | 权威与两访客读回 | 结论 |
| :--- | :--- | :--- | :--- | :--- |
| 5.1 | `reset new N_Opening01 --preset P4`，清场领奖 | 出门投票两次（`N_Opening01` → `N_PreHub01` → `N_Hub`） | `N_PreHub01 -> N_Hub`; 木偶 37/37, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.2 | `reset new N_Combat01 --preset P4` | `trio env clear`（含摧毁 `SoulPylon`）→ 领奖解锁出口 | `SpawnRecord.SoulPylon=1 exitsUnlocked=true`; 木偶 12/12, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.3 | `reset new N_Hub --preset P4 --set CurrentRun.SpawnRecord.SoulPylon=6`（饮泉 `664734` 解锁后 `door=662586`） | `trio exit 1 start 662586; trio exit 2 confirm` | `map=N_PreBoss01`; 木偶 50/50, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.4 | `N_PreBoss01` → `enter N_Boss01`（`P4`） | `boss phase 2` → 末阶段 → `boss kill` → 双席领料 → 出门进 `O_Intro` | 席 1 `MixerNBoss 0->1`，席 2 `0->1`，`N_PostBoss01 -> O_Intro`; 木偶 24/24, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.5 | `O_Combat01`（首波清完，船舵 `690894` 就绪） | `trio use 1 690894; trio exit 2 confirm`（D061-1 船舵投票） | `exitLast door=690894 result=go reason=all_confirmed elapsed=0.257`; 下一波生成=True; 木偶 23/23, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.6 | `O_PreBoss01` → `enter O_Boss01`（`P4`） | `boss phase 2` → 末阶段 → `boss kill` → 双席领料 → 出门进 `P_Intro` | 席 1 `MixerOBoss 0->1`，席 2 `0->1`，`O_PostBoss01 -> P_Intro`; 木偶 26/26, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.7 | `P_PreBoss01` → `enter P_Boss01`（`P4`） | `boss phase 2` → 末阶段 → `boss kill` → 双席领料 → 出门进 `Q_Intro` | 席 1 `MixerPBoss 0->1`，席 2 `0->1`，`P_PostBoss01 -> Q_Intro`; 木偶 20/20, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.8 | `Q_PreBoss01` → `enter Q_Boss01`（`P4`） | `boss phase 2` → 末阶段 → `boss kill` → `runclear close 1/2` → 双席领虚空镜 | `Cleared=true TyphonKills=1`，席 1 `MixerQBoss 0->1`，席 2 `0->1`; 木偶 2/2, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.9 | 5.8 后态（两席各加祝福） | 出门投票进 `Q_PostBoss01` 再进 `Q_Story01` | `Q_PostBoss01 -> Q_Story01`，两席祝福已清（`1:none, 2:none`）; 木偶 4/4, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.10 | `reset new Q_Story01 --preset P4`（`HeraUpgrade=1`，两席传至宙斯旁） | `use 1 NPC_Zeus_Story_01` + 推进 `ZeusPalaceFirstMeeting` | `ZeusPalaceFirstMeeting=true UseRecord=1`; 木偶 4/4, vg+0/+0, iso=0/0/0/0 | PASS |
| 5.11 | 5.10 后态（阿波罗触发 `ActivatePalaceExitPoint` 激活 `EndRunBoon 792347`） | `trio use 1 792347` → 推进 `PalaceBoonExit01` → `KillHero` 回营 | `PalaceBoonExit01=true map=Hub_Main`; G1=local:Hub_Main:peers=1 G2=local:Hub_Main:peers=1 vg+0/+0 | PASS |

### 4.7 T10 多人专属边 X1–X5（5 / 5，`tools/milestone/live-mrun-x.ps1`）

| 边 | 前态 | 动作 | 权威与两访客读回 | 结论 |
| :--- | :--- | :--- | :--- | :--- |
| X1 | `F_Combat02` 出口解锁，席 2 倒地 `hp=0/30` | 出门投票进下一房（D039 + D026） | 新房=`F_Combat10` 席 2 `hp=1/30`; G1=17/vg+0, G2=17/vg+0 | PASS |
| X2 | `F_Combat02` 出口解锁（`exitVoteSeconds=30`），席 1 发起投票 | `trio net 2 leave`（投票中席 2 掉线） | `exitLast result=go reason=all_confirmed elapsed=0.892 votes=1:confirm,2:offline`; 到达 `F_Combat22`（无须等 30 s）; G1=31/vg+0 | PASS |
| X3 | `F_Story01`，`NemesisRandomEvent` 排主线选项句 `NemesisBecomingCloserGetFreeItem01`，发起者=席 1 | 推进至选项 → 席 1 投 2，席 2 投 1（1:1 分票） | `talkLastLine seat=1 wait=choice key=Choice_NemesisBecomingCloser01 mainline=true result=2 reason=tie_talker`; G1=56/vg+0, G2=56/vg+0 | PASS |
| X4 | `F_Combat01`（2 席在线，席 1 `MetaCurrency=777` 席 2=`333`） | 一夜中新身份 `Newcomer023956` 接入 → 全员回营入座并验证独立复制 | 2 人缩放 `k=1.5=True`; 夜排队=`True`; 回营入座 `seat=3 来源=Guest2 复制=True 独立=True`; G1=local:Hub_Main:vg+0, G2=local:Hub_Main:vg+0 | PASS |
| X5 | `F_Combat02` 清场，初始 `repSeat=1` | 席 1 致死倒地（`hp 1 1; hurt 1 5`）→ 触发房间事件对白 `NemesisAboutWaiting01` | `repSeat=2`，对白主语 `talkCurrent seat=2 name=NemesisAboutWaiting01 shared=true`，由席 2 推进完成; G1=34/vg+0, G2=34/vg+0 | PASS |

---

## 5. `milestone-transitions.md` §8 待实机确认项结论（前半段）

1. **引擎在新档时是否总从 `F_Opening01` 起（`0.1`）**：**是**。冷启动 `StartNewGame("F_Opening01")` 进入 `F_Opening01`，加载 `OpeningEmpty`，`RunHistory={}`，`CompletedRunsCache=0`。
2. **首次 Hub 的赫卡忒对白是否阻塞出口（`1.1` / `1.2`）**：**不阻塞**。`1.2` 在未说 `HecateFirstMeeting` 情况下，两席可直接本地切换至 `Hub_PreRun` 并从 `420947` 正常出发进入第二夜 `F_Opening01`。
3. **斯库拉的结束对白键（`2.9`）**：**无 `BossOutroTextLineSets`**。斯库拉与伴奏乐队击杀后直接掉落 `MixerGBossDrop` 并解锁前往 `G_PostBoss01` 的出口，无击杀后对白阻塞。
4. **`QuestUnlockMoros` 是否要到下一次回营才能看（`4.3`）**：**是**。`4.2` 获赠命运之书的同夜因 `CurrentRun.TextLinesRecord.MorosGrantsQuestLog=true`，`QuestScreenShowDescription` 拒绝显示 `QuestUnlockMoros`；次夜回营无该本夜记录后 `QuestsViewed.QuestUnlockMoros=true` 成功。
5. **`ClearUpgrades`（`SetupHeroForEnding`）是否移除 `SurfacePenalty` 与祝福（`5.9`）**：**是**。原版 `RoomLogic.lua:2664` 将 `CurrentRun.Hero.Traits` 整体置空（仅按参数重挂使魔与死后生效阿卡那），会一并移除所有祝福与 `SurfacePenalty`；修复 `seat_context.lua` 后 `5.9` 实机已确认两席在进入 `Q_Story01` 时祝福均清零（`1:none, 2:none`）。

---

## 6. 全量离线与回归测试

```text
python tests/all.py --tier all --lua "C:\Users\81946\AppData\Local\Programs\MiKTeX\miktex\bin\x64\luatex.exe"
=> 109 PASS, 0 FAIL, 0 SKIP, 0 KNOWN-FAIL in 537.7s (tier=all)
```
（含新增的 `tests/milestone_presets_a.lua` 及上述 9 项联机修复的全部回归单测。）
