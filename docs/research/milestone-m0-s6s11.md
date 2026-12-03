# M0 里程碑后半程（S6–S11）三端实机验收与读回报告

- **任务分片**：`h2t-mrun-b`（M0 主线后半程：S6 扎格列欧斯链与长矛 → S7 止风 → S8 止时 → S9 决战与回忆 → S10 完整片尾 → S11 命运三女神尾声）
- **基线提交**：`9c6e597`（分支 `h2t-mrun-b`）
- **验收日期**：2026-12-02 ～ 2026-12-03
- **验收脚本**：
  - `tools/milestone/live-mrun-s6s8.ps1`（S6–S8）
  - `tools/milestone/live-mrun-s9s11.ps1`（S9–S11）
- **三端架构**：Authority（主机进程）+ Guest 1（席 1）+ Guest 2（席 2），全程按 Rule 9 与 D040 视图隔离检验（`viewGuard +0/+0`、`persist +0/+0`、真实玩家存档目录 `C:\Users\81946\Saved Games\Hades II` 13 文件哈希对比 `equal = true`）。

---

## 1. 验收总览

| 分区 | 覆盖项 | 实机通过 | 发布视频键 | 发布文件名 | 时长 | 真实存档未变 |
| --- | --- | --- | --- | --- | ---: | :---: |
| **S6** | 6.1, 6.2a–6.2f, 6.3b, 6.3a, 6.3, 6.4 | **11 / 11 PASS** | `mrun/s6` | `videos/mrun-20261202-215440-274959.mp4` | 967.4 s | `true` |
| **S7** | 7.1, 7.1b, 7.2, 7.3, 7.4, 7.5, 7.6, 7.7 | **8 / 8 PASS** | `mrun/s7` | `videos/mrun-20261202-222743-481790.mp4` | 713.6 s | `true` |
| **S8** | 8.1, 8.2, 8.3 | **3 / 3 PASS** | `mrun/s8` | `videos/mrun-20261202-222954-336501.mp4` | 111.7 s | `true` |
| **S9** | 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 9.7, 9.8 | **8 / 8 PASS** | `mrun/s9` | `videos/mrun-20261203-025513-942189.mp4` | 616.0 s | `true` |
| **S10** | 10.1, 10.2（全 694 行自然滚完）, 10.3 | **3 / 3 PASS** | `mrun/s10` | `videos/mrun-20261202-232948-033227.mp4` | 1170.2 s | `true` |
| **S11** | 11.1–11.9（含 11.6 全部 8 句尾声前置） | **9 / 9 PASS** | `mrun/s11` | `videos/mrun-20261203-024230-769225.mp4` | 712.5 s | `true` |
| **合计** | **6 个分区，42 项边缘验证** | **42 / 42 PASS** | **6 / 6 已发布** | 全部通过非黑帧校验、`userObsFilesUnchanged = true` | 4291.4 s | **全部 `true`** |

---

## 2. 18 个区段预设与离线门槛检验

在 `tools/milestone/presets/` 新增 18 个增量区段预设，沿 `P2` 严格链式继承，全部通过原版门控静态校验与 `tests/milestone_presets_b.lua`（已注册进 `tests/all.py`）：

| 预设 | 父预设 | 对应验证段 | 关键增量状态 |
| --- | --- | --- | --- |
| `P6_base` | `P2` | 6.1, 7.1b, 8.1 | 地下/地表 Boss 各胜 1 次（`EnemyKills.Chronos=1`, `TyphonHead=1`, `LastBossHealthBarRecord.Chronos=0`） |
| `P6_02` | `P6_base` | 6.1, 6.2a, 6.4 | 已完成 `ZagreusPastMeeting01` 与首次入梦前置，备好 `ZagreusPastMeeting02` |
| `P6_02_2` | `P6_02` | 6.2b | 写入 `ZagreusPastMeeting02`，满足 `ZagreusPastMeeting02_2` |
| `P6_03` | `P6_02_2` | 6.2c | 写入 `ZagreusPastMeeting02_2`，满足 `ZagreusPastMeeting03` |
| `P6_04` | `P6_03` | 6.2d | 写入 `ZagreusPastMeeting03`，满足 `ZagreusPastMeeting04` |
| `P6_04_2` | `P6_04` | 6.2e | 写入 `ZagreusPastMeeting04`，满足 `ZagreusPastMeeting04_2` |
| `P6_04_3` | `P6_04_2` | 6.2f | 写入 `ZagreusPastMeeting04_2`，满足 `ZagreusPastMeeting04_3` |
| `P6_05` | `P6_04_3` | 6.3b, 6.3a, 6.3 | 写入 `ZagreusPastMeeting04_3`，`HadesSpearPoints=0`，卧室生成 `HadesSpear01`（`800279`） |
| `P7a` | `P6_05` | 7.1, 7.2 | 写入 `ZagreusPastMeeting05`、`HadesSpearPoints=1`、`WorldUpgradeStormStop` 待解锁 |
| `P7b` | `P7a` | 7.3 | 写入 `HecateAboutTyphonFight03`、`HecateAboutStormStop01`，釜可购 `WorldUpgradeStormStop` |
| `P7` | `P7b` | 7.4, 7.5, 7.6, 7.7 | 写入 `WorldUpgrades.WorldUpgradeStormStop=true`，消耗世界矛 `HadesSpearPoints=0` |
| `P8a` | `P7` | 8.2, 8.3 | 写入 `TyphonDefeatedWithStormStop=true`、`MixerMythic=1`，釜可购 `WorldUpgradeTimeStop`（锁营地门） |
| `P9` | `P8a` | 9.1–9.8, 10.1–10.2 | 写入 `WorldUpgrades.WorldUpgradeTimeStop=true`、`HecateMissing=true`，最终 3 相克洛诺斯与真结局链就绪 |
| `P10` | `P9` | 10.3, 11.1–11.3 | 写入 `ReachedTrueEnding=true`、`PlayedTrueEnding=true` 与 `TrueEnding*`/`SeleneTrueEnding01`，地表门解锁 |
| `P11a` | `P10` | 11.4 | 写入 `NeoChronosAboutTartarus01`/`Olympus01`、`MorosPostTrueEnding02` 及 `GiftRecord.NPC_Hecate_01.GiftPoints=2` |
| `P11b` | `P11a` | 11.5, 11.6 | 写入酒馆/浴场/钓点设施、`ToolFishingRod` 与主线送礼前置（含 `HecateGift08`/`MorosGift09`/`HeraclesGift03`） |
| `P11c` | `P11b` | 11.7 | 写入 11.6 全部 8 句尾声前置对白，满足 `MorosAboutEpilogueProgress01` |
| `P11` | `P11c` | 11.8, 11.9 | 写入 `MorosAboutEpilogueProgress01`，就绪 G 区三房莫洛斯信物与命运之书尾声领奖 |

---

## 3. 分区三端实机读回明细

### S6 扎格列欧斯链与长矛（11 / 11 PASS）

- 视频：`mrun/s6` → `videos/mrun-20261202-215440-274959.mp4`（967.4 s）

| 项 | 预置状态 | 实机操作 | 三端读回（Authority / Guest 1 / Guest 2） | 结果 |
| --- | --- | --- | --- | :---: |
| **6.1** 强制进 `I_Story01` | `P6_02` 在 `I_Combat02` 清场领 `ClockworkGoal`，未进过 `I_Story01` | `exit 1 start` + `exit 2 confirm` 走原版单门 | `map=I_Story01`，遭遇 `Story_Hades_01`，`RoomsEntered.I_Story01=1`；木偶 25/25，`viewGuard +0/+0`，`persist +0/+0`，真存档未变=`True` | PASS |
| **6.2a** `ZagreusPastMeeting02` | `P6_02` 在 `I_PostBoss01` 用床 | 用镜 `741588` → 推进 21 次 → `KillHero` 回营 | `map=Hub_Main`，权威=`true`，G1/G2 均读回 `TextLinesRecord.ZagreusPastMeeting02=true`；`hubPeers 1/1`，`viewGuard +0/+0`，`hubErr 0/0` | PASS |
| **6.2b** `ZagreusPastMeeting02_2` | `P6_02_2` 在 `I_PostBoss01` 用床 | 用镜 `741588` → 推进 19 次 → `KillHero` 回营 | `map=Hub_Main`，权威=`true`，G1/G2 均 `true`；`hubPeers 1/1`，`viewGuard +0/+0`，`hubErr 0/0` | PASS |
| **6.2c** `ZagreusPastMeeting03` | `P6_03` 在 `I_PostBoss01` 用床 | 用镜 `741588` → 推进 17 次 → `KillHero` 回营 | `map=Hub_Main`，权威=`true`，G1/G2 均 `true`；`hubPeers 1/1`，`viewGuard +0/+0`，`hubErr 0/0` | PASS |
| **6.2d** `ZagreusPastMeeting04` | `P6_04` 在 `I_PostBoss01` 用床 | 用镜 `741588` → 推进 16 次 → `KillHero` 回营 | `map=Hub_Main`，权威=`true`，G1/G2 均 `true`；`hubPeers 1/1`，`viewGuard +0/+0`，`hubErr 0/0` | PASS |
| **6.2e** `ZagreusPastMeeting04_2` | `P6_04_2` 在 `I_PostBoss01` 用床 | 用镜 `741588` → 推进 18 次 → `KillHero` 回营 | `map=Hub_Main`，权威=`true`，G1/G2 均 `true`；`hubPeers 1/1`，`viewGuard +0/+0`，`hubErr 0/0` | PASS |
| **6.2f** `ZagreusPastMeeting04_3` | `P6_04_3` 在 `I_PostBoss01` 用床 | 用镜 `741588` → 推进 18 次 → `KillHero` 回营 | `map=Hub_Main`，权威=`true`，G1/G2 均 `true`；`hubPeers 1/1`，`viewGuard +0/+0`，`hubErr 0/0` | PASS |
| **6.3b** 负向：未取矛不可用镜 | `P6_05` 已用床，`HadesSpear01`（`800279`）在场未拾 | `trio use 1 741588`（`NightMirror01`） | `OnUsedGameStateRequirements` 拒绝 `TimeMirrorPresentation`（镜仍可用=`True`，席 1 距扎格列欧斯=8649，`05=nil`）；木偶 3/3，`viewGuard +0/+0` | PASS |
| **6.3a** 拾取长矛进世界库存 | 6.3b 后态，`HadesSpearPoints=0` | `trio use 1 800279`（`HadesSpear01`） | 世界库存 `HadesSpearPoints 0->1`（席 1=`1`、席 2=`1`，D058-1）；木偶 3/3，`viewGuard +0/+0` | PASS |
| **6.3** `ZagreusPastMeeting05` | `P6_05` 用床+拾矛 | 用镜 `741588` → 推进 22 次 → `KillHero` 回营 | `map=Hub_Main`，权威=`true`，G1/G2 均 `TextLinesRecord.ZagreusPastMeeting05=true`；`hubPeers 1/1`，`viewGuard +0/+0` | PASS |
| **6.4** 宫殿宙斯二次会面 | `P6_02` 在 `Q_Story01`，排队 `ZeusPalaceMeeting02` | `talk 1 use NPC_Zeus_Story_01` 推进 8 次 | `ZeusPalaceMeeting02=true`；G1 `talkView shown=true mode=own` / G2 `mode=shared`（`errors=0`）；木偶 4/4，`viewGuard +0/+0` | PASS |

### S7 止风（8 / 8 PASS）

- 视频：`mrun/s7` → `videos/mrun-20261202-222743-481790.mp4`（713.6 s）

| 项 | 预置状态 | 实机操作 | 三端读回（Authority / Guest 1 / Guest 2） | 结果 |
| --- | --- | --- | --- | :---: |
| **7.1** 赫卡忒提丰对白（D061-7 团队视图） | `P7a` + `Q_Boss01` 通关回营，仅席 2 持 `MixerQBoss=1`（席 1=0） | `hub talk 1 NPC_Hecate_01 HecateAboutTyphonFight03`（3 次） | 权威=`true`，G1/G2 均 `TextLinesRecord.HecateAboutTyphonFight03=true`；`hubPeers 1/1 puppets 20/20`，`viewGuard +0/+0` | PASS |
| **7.1b** §8 确认：`HecateAboutTyphonFight03_B` | `P6_base`（`TyphonHead` 击杀=1）+ `RoomsEntered.Q_Boss01=2` + 本夜通关 | `hub talk 1 NPC_Hecate_01 HecateAboutTyphonFight03_B` | 权威=`true`，G1/G2 均 `true`；`hubPeers 1/1 puppets 20/20`，`viewGuard +0/+0` | PASS |
| **7.2** 赫卡忒止风对白 | `P7a` + `HecateAboutTyphonFight03`，`Q_Boss01` 通关回营 | `hub talk 2 NPC_Hecate_01 HecateAboutStormStop01`（4 次） | 权威=`true`，G1/G2 均 `true`；`hubPeers 1/1 puppets 20/20`，`viewGuard +0/+0` | PASS |
| **7.3** 釜购止风（D058-1/2） | `P7b`，世界矛 `HadesSpearPoints=1`；席 1 沙 1/镜 4，席 2 沙 2/镜 5 | `hub buy 1 WorldUpgradeStormStop` + `buy confirm 2` | `StormStop=true`，世界矛 `0`，席 1 沙 0/镜 0，席 2 沙 1/镜 1；G1/G2 均 `WorldUpgrades.WorldUpgradeStormStop=true`；`viewGuard +0/+0` | PASS |
| **7.4** 止风击杀提丰掉神话材料 | `P7` 在 `Q_Boss01` 推进 `TyphonHead` 到末段 | `boss kill` + 关结算（`runclear all_closed 1.910s`） | `TyphonDefeatedWithStormStop=true`，掉落 `MixerMythicDrop id=2000161`；木偶 4/4，`viewGuard +0/+0` | PASS |
| **7.5** 拾取神话材料进世界库存 | 7.4 后态，`MixerMythic=0` | 席 2 拾取 `use 2 2000161` | 世界库存 `MixerMythic 0->1`（席 1=`1`、席 2=`1`）；木偶 4/4，`viewGuard +0/+0` | PASS |
| **7.6** 止风后地表门锁定 | `P7` + `TyphonDefeatedWithStormStop=true` 进 `Hub_PreRun` | 读回 `use list 1` | 解锁门 `555784=False`，锁定门 `558268=True`；`hubPeers 1/1 puppets 4/4`，`viewGuard +0/+0` | PASS |
| **7.7** 负向：二次击杀不再掉神话材料 | `P7` + `TyphonDefeatedWithStormStop=true` 在 `Q_Boss01` | `boss kill` + 关结算（`runclear all_closed 0.929s`） | `MixerQBossDrop=True`，`MixerMythicDrop=False`；木偶 3/3，`viewGuard +0/+0` | PASS |

### S8 止时（3 / 3 PASS）

- 视频：`mrun/s8` → `videos/mrun-20261202-222954-336501.mp4`（111.7 s）

| 项 | 预置状态 | 实机操作 | 三端读回（Authority / Guest 1 / Guest 2） | 结果 |
| --- | --- | --- | --- | :---: |
| **8.1** 胜后克洛诺斯开场句 | `P6_base`（`LastBossHealthBarRecord.Chronos=0`）进 `I_Boss01` | 推进开场共享对白 12 次 | `ChronosBossWonAgainstHim01=true`，`Chronos#609246 hp=30000/30000 stage=1/8 phase=1/2`；木偶 10/10，`viewGuard +0/+0` | PASS |
| **8.2** 止时可买未买锁出口 | `P8a` 在 `Hub_Main`，世界神话=1，两席各 `MixerIBoss=7` | `hub switch 1 Hub_PreRun`（尝试走门 `391697`） | 仍留 `Hub_Main`（`localHub=Hub_Main`, `hubPositions 1:Hub_Main 2:Hub_Main`）；`hubPeers 1/1 puppets 11/11`，`viewGuard +0/+0` | PASS |
| **8.3** 釜购止时并解锁出口 | 8.2 后态，席 2 调为 `MixerIBoss=8` | `hub buy 1 WorldUpgradeTimeStop` + `buy confirm 2` → `hub switch 1 Hub_PreRun` | `TimeStop=true`，世界神话 `0`，席 1 沙 0、席 2 沙 1；席 1 成功进 `Hub_PreRun`（`1:Hub_PreRun:2309,4924 2:Hub_Main:3420,7106`）；`viewGuard +0/+0` | PASS |

### S9 决战与回忆（8 / 8 PASS）

- 视频：`mrun/s9` → `videos/mrun-20261203-025513-942189.mp4`（616.0 s）

| 项 | 预置状态 | 实机操作 | 三端读回（Authority / Guest 1 / Guest 2） | 结果 |
| --- | --- | --- | --- | :---: |
| **9.1** 最终克洛诺斯第 3 相无限死亡抗拒 | `P9`（止时已买 + `HecateMissing`）在 `I_Boss01` 推进至第 3 相 | 席 2 关无敌、连续两次设为 1 血并 `hurt 2 50` | `Phase=3/3`，席 2 连续两次触发无限死亡抗拒 `LastStandsUsed 0->2`，回血 `hp=27/28`（未倒地）；木偶 3/3，`viewGuard +0/+0` | PASS |
| **9.2** 击杀最终克洛诺斯进卧室 | 9.1 后态推进到末段 | `boss kill` → 关结算（`runclear all_closed 0.862s`）→ 跨图投票 | `map=I_PostBoss01`，`CurrentRun.Cleared=true`；木偶 3/3，`viewGuard +0/+0` | PASS |
| **9.3** `06` 对白直达回忆房（重点） | `P9` 在 `I_PostBoss01`，席 2 用床+镜 | 席 2 发起 `talk 2 use NPC_Zagreus_Past_01` 推进 `ZagreusPastMeeting06`（26 次） | `map=I_ChronosFlashback01`；权威 `flashback state=on by=2 why=initiator form=Chronos hidden=1`；G1 `storyFlashback own=hidden puppets=2:form errors=0`；G2 `own=form puppets=1:hidden errors=0`；木偶 5/5，`viewGuard +0/+0` | PASS |
| **9.4** 回忆房全流程→恢复之家 | 9.3 后态（`I_ChronosFlashback01`，席 2 扮克洛诺斯） | `HadesHideAndSeek01`（4）→ `MelinoeHideAndSeek01`（57）→ 门 `420896` 跨图投票 | `HadesHideAndSeek01=true`、`MelinoeHideAndSeek01=true`、`flashbackLast ended=back`，G1/G2 均恢复 `own=self last=by:2:Chronos:back errors=0`，`map=I_DeathAreaRestored`；木偶 7/7，`viewGuard +0/+0` | PASS |
| **9.5** 恢复之家开场突发 `TrueEnding01` | 9.4 后态刚进入 `I_DeathAreaRestored` | 推进突发共享对白 `TrueEnding01`（24 次） | `TrueEnding01=true`；木偶 7/7，`viewGuard +0/+0` | PASS |
| **9.6** 解救家人与恢复之家演出 | 9.5 后态（`TrueEnding01` 完成） | `use 1 774464` → 推进 `TrueEnding02`（68 次）并等 `FamilyRescuePresentation` 解锁 | `TrueEnding02=true`，恢复之家全员（`NPC_Zagreus_01`/`NPC_Hades_02`/`NPC_Selene_01` 等）在场；木偶 11/11，`viewGuard +0/+0` | PASS |
| **9.7** 恢复之家家人对白与走廊解锁 | 9.6 后态 | 席 1/席 2 交替完成扎格列欧斯/阿基里斯/刻耳柏洛斯/珀耳塞福涅/哈迪斯 5 句对白 | 5 句全部 `True`（`ZagreusTrueEnding01`→解锁阿基里斯→前 4 句破 `800606`→`HadesTrueEnding01` 破 `800607`）；木偶 11/11，`viewGuard +0/+0` | PASS |
| **9.8** 塞勒涅对白进片尾 | 9.7 后态，两席近 `NPC_Selene_01` | `talk 1 use NPC_Selene_01` 推进 22 次 | `SeleneTrueEnding01=true`，三端全进 `map=EndCredits01`；木偶 2/2，`viewGuard +0/+0` | PASS |

### S10 完整片尾（3 / 3 PASS）

- 视频：`mrun/s10` → `videos/mrun-20261202-232948-033227.mp4`（1170.2 s）

| 项 | 预置状态 | 实机操作 | 三端读回（Authority / Guest 1 / Guest 2） | 结果 |
| --- | --- | --- | --- | :---: |
| **10.1** 片尾开始与三端滚动 | `reset new EndCredits01 --preset P9` | 推进 `TrueEndingFinale01`（13 次）至 `credits=scroll` | 权威 `credits ph=scroll hidden=1,2 expected=331.53 song=306 of=694`；G1/G2 均 `storyCredits inst=123 ph=scroll local=scrolling ownHidden=true`；木偶 2/2，`viewGuard +0/+0` | PASS |
| **10.2** 片尾自然完成写真结局回营 | 10.1 后态（滚动中） | 轮询 `wait credits=done` 自然滚完全部 694 行 | 权威 `ph=done scrollSeconds=335.39 expected=331.53 wallEl=986.56 spawned=694/694`，`PlayedTrueEnding=true ReachedTrueEnding=true sculpture=true`，`map=Hub_Main`；G1/G2 均 `ph=done local=ended spawned=694/694`；`hubPeers 1/1`，`viewGuard +0/+0` | PASS |
| **10.3** 真结局后地表门解锁 | `P10`（`ReachedTrueEnding=true`）进 `Hub_PreRun` | 读回 `use list 1` | 解锁门 `555784=True`，锁定门 `558268=False`；`hubPeers 1/1 puppets 2/2`，`viewGuard +0/+0` | PASS |

### S11 命运三女神尾声（9 / 9 PASS）

- 视频：`mrun/s11` → `videos/mrun-20261203-024230-769225.mp4`（712.5 s）

| 项 | 预置状态 | 实机操作 | 三端读回（Authority / Guest 1 / Guest 2） | 结果 |
| --- | --- | --- | --- | :---: |
| **11.1** 新克洛诺斯（塔耳塔罗斯） | `P10` 在 `I_PreBoss01` | `talk 1 use NPC_Chronos_02`（5 次） | `NeoChronosAboutTartarus01=true`；木偶 8/8，`viewGuard +0/+0` | PASS |
| **11.2** 新克洛诺斯（奥林匹斯） | `P10` 在 `P_PostBoss01` | `talk 2 use NPC_Chronos_02`（5 次） | `NeoChronosAboutOlympus01=true`；木偶 11/11，`viewGuard +0/+0` | PASS |
| **11.3** 莫洛斯真结局后对白解锁尾声 | `P10` + 11.1 + 11.2 在 `Hub_Main` | `hub talk 1 NPC_Moros_01 MorosPostTrueEnding02` | 权威=`true`，G1/G2 均 `TextLinesRecord.MorosPostTrueEnding02=true`；`hubPeers 1/1 puppets 11/11`，`viewGuard +0/+0` | PASS |
| **11.4** 三设施购买与钓竿世界解锁 | `P11a` 在 `Hub_Main`，两席备足三设施材料 | 依次 `hub buy + confirm` 购酒馆/浴场；世界解锁 `ToolFishingRod`；购钓点 | 酒馆=`True`、浴场=`True`、G1/G2 均 `WeaponsUnlocked.ToolFishingRod=true`、钓点=`True`；`hubPeers 1/1`，`viewGuard +0/+0` | PASS |
| **11.5** 主线送礼抽样（D064 团队事件） | `P11b` 清除目标档位，两席备足礼券 | 依次送 `HecateGift08`、`MorosGift09`（Hub）与 `HeraclesGift03`（局内） | `HecateGift08`（两席 3->2，G1/G2 `true`）、`MorosGift09`（两席 2->1，G1/G2 `true`）、`HeraclesGift03`（两席 `gp=1`，`rec=true/true`）；木偶 13/13，`viewGuard +0/+0` | PASS |
| **11.6** 尾声对白链（8 句全覆） | `P11b`，分别在 Hub / `N_Combat01` / `P_Boss01` / `Chaos_01` / `F_PostBoss01` | 依次触发并推进全部 8 句尾声前置对白（含 `Chaos_01` 混沌赐福 `TrialUpgrade` 拾取对白） | 8 句全 `true`：`HecateBathHouse02`、`MorosTaverna02`、`HecateFishing02`、`HeraclesFieldAboutFates01`、`PrometheusAboutFates02`、`PrometheusAboutMortals01`、`ChaosAboutChronosNightmare01_B`、`NeoChronosAboutFates01`；木偶 14/14，`viewGuard +0/+0` | PASS |
| **11.7** 莫洛斯尾声进度对白 | `P11c`（11.6 全部完成）在 `Hub_Main` | `hub talk 1 NPC_Moros_01 MorosAboutEpilogueProgress01` | 权威=`true`，G1/G2 均 `TextLinesRecord.MorosAboutEpilogueProgress01=true`；`hubPeers 1/1 puppets 14/14`，`viewGuard +0/+0` | PASS |
| **11.8** G 区三房莫洛斯信物触发命运三女神尾声 | `P11` 在 `G_Combat03`，`RoomHistory[18..19].UsedBlockDeath=true`，仅席 2 装 `BlockDeathKeepsake` | 席 1 倒地；席 2 致死触发 `BlockDeath`（第 3 房）→ 死亡演出 `FatesEpilogue01`（席 2 推进 123 次） | `UsedBlockDeath=true`、`FatesEpilogue01=true`、`Interstitial=true`，`down ended=2:forced killHeroAs=2`，G1/G2 均 `TextLinesRecord.FatesEpilogue01=true`；`hubPeers 1/1 puppets 35/35`，`viewGuard +0/+0` | PASS |
| **11.9** 命运之书尾声任务领奖（D060-2） | `P11` + `FatesEpilogue01=true` 在 `Hub_Main`，两席 `WeaponPointsRare=0` | `trio questlog 2 cashout QuestRescueFatesTrue` | `QuestStatus=CashedOut`，`WeaponPointsRare` 席 1=`3`、席 2=`3`（G1/G2 均 `Resources.WeaponPointsRare=3`）；`hubPeers 1/1 puppets 35/35`，`viewGuard +0/+0` | PASS |

---

## 4. §8 原版脚本与实机细节确认

1. **`7.1b`（`HecateAboutTyphonFight03_B`）**：原版门槛为 `EnemyKills.TyphonHead == 1` 且 `RoomsEntered.Q_Boss01 >= 2`（至少与提丰交手 2 次并击败过 1 次），且本夜在 `Q_Boss01` 通关回营触发；已在 `mrun/s7` 实机三端验证为 `true`。
2. **`9.7`（`I_DeathAreaRestored` 走廊与 NPC 顺序）**：
   - `DeathAreaRestorationPresentation`（`PresentationBiomeI.lua:2003-2090`）在激活 `NPC_Selene_01` 等 NPC 后还会持续约 4 s 淡入（`FamilyRescuePresentation` 输入锁在此期间仍有效）。
   - `NPC_Achilles_01` 初始被 `BlockAchillesInteraction` 锁定，须先完成 `ZagreusTrueEnding01` 触发 `RestoreAchillesInteraction`。
   - `DeathAreaRestoredUpdateHallwayBlocks` 在 `CurrentRun.TextLinesRecord` 集齐 `ZagreusTrueEnding01`、`AchillesTrueEnding01`、`CerberusTrueEnding01`、`PersephoneTrueEnding01` 后销毁第一道走廊阻挡 `800606`；完成 `HadesTrueEnding01` 后销毁第二道阻挡 `800607`，随后通过 `NPC_Selene_01`（`SeleneTrueEnding01`，`Partner = NPC_Nyx_Story_01`）进入 `EndCredits01`。
3. **`11.8`（`SumPrevRooms = 3` 对 `UsedBlockDeath` 的统计口径）**：原版 `IsGameStateEligible` 在 `G_Combat03` 判定 `SumPrevRooms = 3` 时**包含 `CurrentRoom` 本身**（即 `RoomHistory` 中最近 2 房 + `CurrentRoom.UsedBlockDeath = true` 共计 3 房即可触发 `FatesDiscovered` 与 `FatesEpilogue01`）。

---

## 5. 实机验收暴露并修复的产品缺陷（共 11 项）

所有实机暴露的产品问题均已定位根因、完成产品代码修复、补充离线回归测试，并在后续实机验收中复测通过：

| # | 发现项 | 涉及文件 | 根因与修复 | 回归测试 |
| --- | --- | --- | --- | --- |
| 1 | 8.3 | `src/client/hub_local.lua` | 客端重装本地营地世界后未刷新营地出口锁状态；新增 `refreshHubExit(g)` 在世界重装后同步刷新出口门。 | `tests/hub_local.lua` |
| 2 | 7.6 | `src/hack/exit_door.lua` | `Hub_PreRun` 存在无 `Name` 静态障碍物导致匹配异常；为 `object.Name` 增加 `type(...) == "string"` 保护。 | `tests/exit_vote.lua` |
| 3 | 8.1 / 11.6e–f | `src/hack/dialogue.lua` | Boss 开场及房内突发主线对白无主动交互发起席时误进 `TalkGather` 导致死锁；仅在 `actionSeat == by` 时启用 `TalkGather`。 | `tests/dialogue.lua` |
| 4 | 10.2 | `src/authority/hub_stream.lua` | 帧/字节偏移超过 2 GiB 时 `%d` 发生 32 位有符号整数溢出；改为 `%.0f` 格式化。 | `tests/hub_local.lua` |
| 5 | 实机通用 | `src/hack/menu.lua` | `Menu.publish` 在打开 `status.txt` 后逐行拼接易产生半写；改为先在内存拼装缓冲再一次写入 `wb`。 | 实机验证 |
| 6 | 9.1 / 11.8 | `tools/dual/authority-probe.lua` | `hurt` 探针未在 `ThreadInSeatContext` 内执行 `g.Damage`，导致客席 `LastStand`/`BlockDeath` 命中错误上下文；改为切入目标席上下文执行。 | 实机 9.1 & 11.8 |
| 7 | 11.5a | `tools/milestone/presets/P11a.lua` | 补齐 `GiftRecord.NPC_Hecate_01.GiftPoints = 2` 以匹配原版主线送礼前置。 | `tests/milestone_presets_b.lua` |
| 8 | 11.6b–c | `src/hack/guest_gate.lua`, `src/hack/team_gift.lua` | 满级后的主线送礼约会（`MorosTaverna02`、`HecateFishing02`）未并入 `mainlineGift` 判定；将 `Mainline.dialogues` 纳入 `mainlineGift` 以走 `TeamGift` 团队事件。 | `tests/hub_local.lua`, `tests/seat_gift.lua` |
| 9 | 11.6g | `src/hack/stock_boon.lua`, `src/hack/guest_boon.lua`, `src/hack/stock_reward.lua` | ① 共享赐福未支持混沌 `TransformingTraits`（`TrialUpgrade`），且回滚 `RemoveTraitData` 缺 `{ SkipExpire = true }` 会在拒收时意外发放祝福；② 共享拾取未播放主线赐福对话，且 `RecordUse` 先于 `PlayTextLines` 写入 `CurrentRun.UseRecord.TrialUpgrade` 导致原版 `PathFalse` 门控失效。已完整支持 `TransformingTraits`、安全回滚及 `PlayTextLines` 后再 `RecordUse`。 | `tests/reward_cli.lua`（11/11） |
| 10 | 11.8 | `src/hack/seat_fields.lua`, `tools/research/seat_state.tsv` | `CurrentRoom.UsedBlockDeath` 原在逐席切换列表中，导致切席后 `RoomHistory` 丢失房间级 `UsedBlockDeath` 标记；将其移出逐席切换（保留 `MapState.UsedBlockDeath` 逐席）使 `SumPrevRooms=3` 正确统计。 | `tests/seat_fields.lua` + `seat_fields_check.py`（`drift=0`） |
| 11 | 9.4c | `src/hack/room_sync_hook.lua` | `ChronosSanctumExitPresentation` 直接 `LoadMap` 进 `I_ChronosFlashback01` 而不调用 `LeaveRoom`/`killTaggedThreads`，上一房残留的 `UseNPCPostTextLines` 在 `HoldRoomStart` 暂停 `StartRoom`（`AssignObstacles` 尚未填充 `OfferedExitDoors`）期间抢先调用 `UnlockRoomExits`，把 `ExitsUnlocked` 置 `true` 却未解锁门 `420896`。在 `RoomSyncHooks` 维护 `roomPendingExits`，拦截 `LoadMap`→`StartRoomPresentation` 及 D036 等待期内的过早 `UnlockRoomExits`。 | `tests/room_sync.lua`（18/18） |

---

## 6. 离线全量回归与静态校验

- `python tests/all.py --tier all --lua "...\luatex.exe"`：**`110 PASS, 0 FAIL, 0 SKIP, 0 KNOWN-FAIL`**（含 `lua/milestone_presets_b`、`lua/reward_cli` 11/11、`lua/room_sync` 18/18、`py/seat_fields_check` `drift=0`）
- `python tools/research/choice_gates.py --check --scripts "..."`：**`up to date`**
- `python tools/research/talk_effects.py --check --scripts "..."`：**`talk effects current`**
- UTF-8 BOM 卫生校验：`.ps1`（2 个）全部带 UTF-8 BOM（`EF BB BF`），所有 `.lua`/`.py`/`.md`/`.tsv`（49 个）均无 BOM。
