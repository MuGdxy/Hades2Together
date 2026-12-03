# 对话选项与送礼档位的主线判定（D063/D064，静态检查）

由 `tools/research/choice_gates.py` 生成（不要手改）：扫描已安装原版 `Content/Scripts`，对照 `docs/research/milestone-transitions.md`（M0 主线骨架）。

## 规则

- **主线选择**：某句带 `Choices` 的对白，其结果 `TextLinesChoiceRecord[句名]`（NarrativeLogic.lua:1001-1002）被一个在 M0 里出现的条目的需求读取 → 走 D057 投票；否则由交互者自选（D063）。
- **主线送礼**：M0 把某档 `*GiftNN` 当门槛 → 这一档与它要求的前置档按 D064 用共享对话（全队一起看）、每席记录；其余送礼是交互者自己的事。
- **主线对白**（D066/D089）：对白集合（`*TextLineSets`）里的句名出现在 M0 门槛里（M0 读它的 `TextLinesRecord`），或句中调用 `ConcludeFlashback`（D089 闪回结束同步点）→ 主线对白：发起时先集合全队（所有在线席结束各自对话并走到该 NPC 的交互范围内），再按共享对话播放，选项投票；M0 用到的送礼档也按此处理。
- 读取者只看一层（读取者所在的具名条目本身是否出现在 M0）；`gameplay/mainline_choices.lua` 是本结果的清单。

## 带选项的对白（11 句）

| 对白 | 选项所在 | 结果被谁读取（文件:行 → 所在条目） | 主线读取 | 判定 |
| --- | --- | --- | --- | --- |
| `ErisBecomingCloser01` | NPCData_Eris.lua:2908 | EnemyData_Eris.lua:2403 → ErisBossAboutBecomingCloser01 / BossIntroTextLineSets<br>LootData_Aphrodite.lua:1548 → GameStateRequirements / AphroditeAboutEris02 / InteractTextLineSets<br>LootData_Hera.lua:1596 → OrRequirements / GameStateRequirements / HeraAboutRelationships01<br>NPCData.lua:3179 → ErisGreeting<br>NPCData.lua:3197 → ErisGreeting<br>NPCData.lua:3206 → ErisGreeting<br>NPCData_Eris.lua:168 → RotatorRequirements / NPC_Eris_01<br>NPCData_Eris.lua:1968 → ErisAboutRelationship03 / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:2015 → ErisAboutRelationship03_B / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:2063 → GameStateRequirements / ErisAboutRelationship04 / InteractTextLineSets<br>NPCData_Eris.lua:2868 → ErisBecomingCloser01 / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:2890 → EndVoiceLines / ErisBecomingCloser01 / InteractTextLineSets<br>NPCData_Eris.lua:3489 → ErisBecomingCloserChat01 / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:3544 → ErisBecomingCloserChat02 / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:3601 → ErisBecomingCloserChat03 / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:3658 → ErisBecomingCloserChat04 / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:3716 → ErisBecomingCloserChat05 / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:3774 → ErisBecomingCloserChat06 / InteractTextLineSets / NPC_Eris_01<br>NPCData_Eris.lua:4032 → ErisChat20 / InteractTextLineSets / NPC_Eris_01 | 无 | 交互者自选 |
| `IcarusBecomingCloser01` | NPCData_Icarus.lua:6368 | AudioData.lua:11227 → GameStateRequirements<br>LootData_Aphrodite.lua:1612 → GameStateRequirements / AphroditeAboutIcarus02 / InteractTextLineSets<br>LootData_Hera.lua:1602 → OrRequirements / GameStateRequirements / HeraAboutRelationships01<br>NPCData_Dora.lua:4092 → DoraAboutIcarusRelationship01 / InteractTextLineSets / NPC_Dora_01<br>NPCData_Icarus.lua:2016 → IcarusAboutBecomingCloser01 / InteractTextLineSets / NPC_Icarus_01<br>NPCData_Icarus.lua:2065 → IcarusAboutBecomingCloser01_B / InteractTextLineSets / NPC_Icarus_01<br>NPCData_Icarus.lua:4225 → GameStateRequirements / IcarusBecomingCloserChat01 / GiftTextLineSets<br>NPCData_Icarus.lua:4296 → GameStateRequirements / IcarusBecomingCloserChat02 / GiftTextLineSets<br>NPCData_Icarus.lua:4367 → GameStateRequirements / IcarusBecomingCloserChat03 / GiftTextLineSets<br>NPCData_Icarus.lua:4436 → GameStateRequirements / IcarusBecomingCloserChat04 / GiftTextLineSets<br>NPCData_Icarus.lua:4506 → GameStateRequirements / IcarusBecomingCloserChat05 / GiftTextLineSets<br>NPCData_Icarus.lua:4576 → GameStateRequirements / IcarusBecomingCloserChat06 / GiftTextLineSets<br>NPCData_Icarus.lua:5877 → IcarusHomeAboutRelationships01 / InteractTextLineSets / IcarusHome<br>NPCData_Icarus.lua:6333 → IcarusBecomingCloser01 / InteractTextLineSets / IcarusHome<br>NPCData_Icarus.lua:6349 → EndVoiceLines / IcarusBecomingCloser01 / InteractTextLineSets<br>RequirementsData.lua:1713 → OrRequirements / IcarusBecomingCloserEligible | 无 | 交互者自选 |
| `MorosBecomingCloser01` | NPCData_Moros.lua:668 | DeathLoopData.lua:11074 → OrRequirements / GameStateRequirements<br>DeathLoopData.lua:11109 → OrRequirements / GameStateRequirements<br>FamiliarData.lua:412 → OrRequirements / GameStateRequirements / FrogFamiliar<br>LootData_Aphrodite.lua:1095 → OrRequirements / GameStateRequirements / AphroditeAboutMoros02<br>LootData_Hera.lua:1578 → OrRequirements / GameStateRequirements / HeraAboutRelationships01<br>NPCData_Moros.lua:621 → MorosBecomingCloser01 / DeathPresentationTextLineSets / NPC_Moros_01<br>NPCData_Moros.lua:637 → EndVoiceLines / MorosBecomingCloser01 / DeathPresentationTextLineSets<br>NPCData_Moros.lua:649 → EndVoiceLines / MorosBecomingCloser01 / DeathPresentationTextLineSets<br>NPCData_Moros.lua:3178 → OrRequirements / GameStateRequirements / MorosAboutRelationship03<br>NPCData_Moros.lua:3231 → OrRequirements / GameStateRequirements / MorosAboutRelationship03_B<br>NPCData_Moros.lua:3289 → OrRequirements / GameStateRequirements / MorosAboutRelationship04<br>NPCData_Moros.lua:3353 → OrRequirements / GameStateRequirements / MorosAboutRelationships01<br>NPCData_Moros.lua:6485 → OrRequirements / GameStateRequirements / MorosChat28<br>NPCData_Moros.lua:6632 → OrRequirements / GameStateRequirements / MorosChat36<br>NPCData_Moros.lua:6719 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat01<br>NPCData_Moros.lua:6760 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat02<br>NPCData_Moros.lua:6801 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat03<br>NPCData_Moros.lua:6842 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat04<br>NPCData_Moros.lua:6883 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat05<br>NPCData_Moros.lua:6924 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat06<br>NPCData_Nemesis.lua:4776 → GameStateRequirements / NemesisWithMorosAboutRelationships01 / InteractTextLineSets | 无 | 交互者自选 |
| `MorosBecomingCloser01_B` | NPCData_Moros.lua:859 | DeathLoopData.lua:11080 → OrRequirements / GameStateRequirements<br>DeathLoopData.lua:11115 → OrRequirements / GameStateRequirements<br>FamiliarData.lua:418 → OrRequirements / GameStateRequirements / FrogFamiliar<br>LootData_Aphrodite.lua:1101 → OrRequirements / GameStateRequirements / AphroditeAboutMoros02<br>LootData_Hera.lua:1584 → OrRequirements / GameStateRequirements / HeraAboutRelationships01<br>NPCData_Moros.lua:812 → MorosBecomingCloser01_B / DeathPresentationTextLineSets / NPC_Moros_01<br>NPCData_Moros.lua:828 → EndVoiceLines / MorosBecomingCloser01_B / DeathPresentationTextLineSets<br>NPCData_Moros.lua:840 → EndVoiceLines / MorosBecomingCloser01_B / DeathPresentationTextLineSets<br>NPCData_Moros.lua:3184 → OrRequirements / GameStateRequirements / MorosAboutRelationship03<br>NPCData_Moros.lua:3237 → OrRequirements / GameStateRequirements / MorosAboutRelationship03_B<br>NPCData_Moros.lua:3295 → OrRequirements / GameStateRequirements / MorosAboutRelationship04<br>NPCData_Moros.lua:3359 → OrRequirements / GameStateRequirements / MorosAboutRelationships01<br>NPCData_Moros.lua:6491 → OrRequirements / GameStateRequirements / MorosChat28<br>NPCData_Moros.lua:6638 → OrRequirements / GameStateRequirements / MorosChat36<br>NPCData_Moros.lua:6725 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat01<br>NPCData_Moros.lua:6766 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat02<br>NPCData_Moros.lua:6807 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat03<br>NPCData_Moros.lua:6848 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat04<br>NPCData_Moros.lua:6889 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat05<br>NPCData_Moros.lua:6930 → OrRequirements / GameStateRequirements / MorosBecomingCloserChat06 | 无 | 交互者自选 |
| `NemesisBecomingCloserGetFreeItem01` | NPCData_Nemesis.lua:9047 | NPCData_Nemesis.lua:7755 → NPC_Nemesis_01<br>NPCData_Nemesis.lua:7799 → OrRequirements / GameStateRequirements / GivingItemVoiceLines<br>NPCData_Nemesis.lua:7855 → OrRequirements / GameStateRequirements / GivingItemVoiceLines | 无 | 交互者自选 |
| `NemesisBecomingCloserGetFreeItem02` | NPCData_Nemesis.lua:9179 | NPCData_Nemesis.lua:7805 → OrRequirements / GameStateRequirements / GivingItemVoiceLines<br>NPCData_Nemesis.lua:7861 → OrRequirements / GameStateRequirements / GivingItemVoiceLines | 无 | 交互者自选 |
| `NemesisBecomingCloserGetFreeItem03` | NPCData_Nemesis.lua:9313 | NPCData_Nemesis.lua:7764 → NPC_Nemesis_01<br>NPCData_Nemesis.lua:7811 → OrRequirements / GameStateRequirements / GivingItemVoiceLines<br>NPCData_Nemesis.lua:7867 → OrRequirements / GameStateRequirements / GivingItemVoiceLines | 无 | 交互者自选 |
| `NemesisBecomingCloserGetFreeItem04` | NPCData_Nemesis.lua:9445 | NPCData_Nemesis.lua:7773 → NPC_Nemesis_01<br>NPCData_Nemesis.lua:7817 → OrRequirements / GameStateRequirements / GivingItemVoiceLines<br>NPCData_Nemesis.lua:7873 → OrRequirements / GameStateRequirements / GivingItemVoiceLines | 无 | 交互者自选 |
| `NemesisBecomingCloserGetFreeItem05` | NPCData_Nemesis.lua:9577 | NPCData_Nemesis.lua:7782 → NPC_Nemesis_01<br>NPCData_Nemesis.lua:7823 → OrRequirements / GameStateRequirements / GivingItemVoiceLines<br>NPCData_Nemesis.lua:7879 → OrRequirements / GameStateRequirements / GivingItemVoiceLines | 无 | 交互者自选 |
| `NemesisBecomingCloserGetFreeItem06` | NPCData_Nemesis.lua:9709 | NPCData_Nemesis.lua:7829 → OrRequirements / GameStateRequirements / GivingItemVoiceLines<br>NPCData_Nemesis.lua:7885 → OrRequirements / GameStateRequirements / GivingItemVoiceLines | 无 | 交互者自选 |
| `NemesisPostCombatBecomingCloser01` | NPCData_Nemesis.lua:12582 | LootData_Aphrodite.lua:1143 → GameStateRequirements / AphroditeAboutNemesis02 / InteractTextLineSets<br>LootData_Hera.lua:1590 → OrRequirements / GameStateRequirements / HeraAboutRelationships01<br>NPCData.lua:2225 → VoiceLines / NemesisRandomEventGreeting<br>NPCData.lua:2234 → VoiceLines / NemesisRandomEventGreeting<br>NPCData.lua:2243 → VoiceLines / NemesisRandomEventGreeting<br>NPCData.lua:2284 → VoiceLines / NemesisRandomEventGreeting<br>NPCData.lua:2337 → VoiceLines / NemesisRandomEventGreeting<br>NPCData_Artemis.lua:2422 → GameStateRequirements / ArtemisAboutNemesis03 / InteractTextLineSets<br>NPCData_Nemesis.lua:3694 → NemesisAboutRelationship01 / InteractTextLineSets / NPC_Nemesis_01<br>NPCData_Nemesis.lua:3749 → NemesisAboutRelationship01_B / InteractTextLineSets / NPC_Nemesis_01<br>NPCData_Nemesis.lua:4780 → GameStateRequirements / NemesisWithMorosAboutRelationships01 / InteractTextLineSets<br>NPCData_Nemesis.lua:8986 → NemesisBecomingCloserGetFreeItem01 / InteractTextLineSets / NemesisRandomEvent<br>NPCData_Nemesis.lua:9118 → NemesisBecomingCloserGetFreeItem02 / InteractTextLineSets / NemesisRandomEvent<br>NPCData_Nemesis.lua:9252 → NemesisBecomingCloserGetFreeItem03 / InteractTextLineSets / NemesisRandomEvent<br>NPCData_Nemesis.lua:9384 → NemesisBecomingCloserGetFreeItem04 / InteractTextLineSets / NemesisRandomEvent<br>NPCData_Nemesis.lua:9516 → NemesisBecomingCloserGetFreeItem05 / InteractTextLineSets / NemesisRandomEvent<br>NPCData_Nemesis.lua:9648 → NemesisBecomingCloserGetFreeItem06 / InteractTextLineSets / NemesisRandomEvent | 无 | 交互者自选 |

主线选择共 0 句：无。

## M0 用到的送礼档位（3 个）

前置档 = 原版 `NarrativeData.<NPC>.GiftTextLinePriorities` 里排在它前面的送礼进程事件（原版送礼按此顺序推进，不含 Decline），加上它自己的需求经 `TextLinesRecord` 点名的同角色档位。

| 档位 | 定义 | 前置档 |
| --- | --- | --- |
| `HecateGift08` | NPCData_Hecate.lua:7850 | `HecateGift01`, `HecateBathHouse01`, `HecateGift02`, `HecateGift03`, `HecateFishing01`, `HecateGift04`, `HecateGift05`, `HecateBathHouse02`, `HecateGift06`, `HecateGift06_B`, `HecateTaverna01`, `HecateTaverna02`, `HecateGift07` |
| `HeraclesGift03` | NPCData_Heracles.lua:2422 | `HeraclesGift01`, `HeraclesGift02` |
| `MorosGift09` | NPCData_Moros.lua:7329 | `MorosGift01`, `MorosBathHouse01`, `MorosGift02`, `MorosFishing01`, `MorosGift03`, `MorosGift04`, `MorosBathHouse02`, `MorosGift05`, `MorosTaverna01`, `MorosGift06`, `MorosGift07`, `MorosGift08` |

## 主线事件写下的随席记录（D064/D066）

- 主线送礼档：`TextLinesRecord[档]`（NarrativeLogic.lua:356）、`GiftRecord[NPC]`（GiftLogic.lua:206-212）、`GiftTextLinesOrderRecord[NPC]`（229-230）随席（D064）。离线席重新入座时由 perseat 补写给该席（台账见 `docs/dialogue.md`），不扣资源。
- 主线对白：只写世界记录（`TextLinesRecord`、选项的 `TextLinesChoiceRecord`），没有随席部分。

## 主线对白（M0 读取其 TextLinesRecord，60 句）

| 对白 | 定义 |
| --- | --- |
| `AchillesTrueEnding01` | NPCData.lua:11493 |
| `ApolloFirstPickUp` | LootData_Apollo.lua:301 |
| `CerberusBossOutro01` | EnemyData_InfestedCerberus.lua:737 |
| `CerberusTrueEnding01` | NPCData_Hades.lua:6625 |
| `ChaosAboutChronosNightmare01` | LootData_Chaos.lua:1418 |
| `ChaosAboutChronosNightmare01_B` | LootData_Chaos.lua:1494 |
| `ChronosBossOutro01` | EnemyData_Chronos.lua:3584 |
| `ChronosBossWonAgainstHim01` | EnemyData_Chronos.lua:1817 |
| `ChronosNightmare01` | NPCData_Chronos.lua:1538 |
| `FatesEpilogue01` | NPCData_Moros.lua:1287 |
| `HadesHideAndSeek01` | NPCData_Hades.lua:5584 |
| `HadesTrueEnding01` | NPCData_Chronos.lua:2944 |
| `HecateAboutChronosBossW01` | NPCData_Hecate.lua:2576 |
| `HecateAboutHermes01` | NPCData_Hecate.lua:3269 |
| `HecateAboutStormStop01` | NPCData_Hecate.lua:6233 |
| `HecateAboutTyphonFight03` | NPCData_Hecate.lua:2204 |
| `HecateAboutTyphonFight03_B` | NPCData_Hecate.lua:2263 |
| `HecateBathHouse02` | NPCData_Hecate.lua:8730 |
| `HecateBossAboutHermes01` | EnemyData_Hecate.lua:3138 |
| `HecateBossAboutHermes02` | EnemyData_Hecate.lua:3160 |
| `HecateBossKidnapped01` | EnemyData_Hecate.lua:4064 |
| `HecateBossOutro01` | EnemyData_Hecate.lua:4696 |
| `HecateFirstMeeting` | NPCData_Hecate.lua:490 |
| `HecateFirstMeeting_B` | NPCData_Hecate.lua:599 |
| `HecateFishing02` | NPCData_Hecate.lua:8381 |
| `HecateHideAndSeek01` | NPCData_Hecate.lua:9145 |
| `HecateHideAndSeek03` | NPCData_Hecate.lua:9255 |
| `HeraclesFieldAboutFates01` | NPCData_Heracles.lua:1396 |
| `HermesFirstPickUp` | NPCData_Hermes.lua:227 |
| `MelinoeHideAndSeek01` | NPCData.lua:11347 |
| `MorosAboutEpilogueProgress01` | NPCData_Moros.lua:5206 |
| `MorosGrantsQuestLog` | NPCData_Moros.lua:292 |
| `MorosGrantsSurfacePenaltyCure01` | NPCData_Moros.lua:371 |
| `MorosPostTrueEnding02` | NPCData_Moros.lua:5138 |
| `MorosSecondAppearance` | NPCData_Moros.lua:332 |
| `MorosTaverna02` | NPCData_Moros.lua:7501 |
| `NeoChronosAboutFates01` | NPCData_Chronos.lua:2037 |
| `NeoChronosAboutOlympus01` | NPCData_Chronos.lua:2823 |
| `NeoChronosAboutOlympus01_B` | NPCData_Chronos.lua:2876 |
| `NeoChronosAboutTartarus01` | NPCData_Chronos.lua:2696 |
| `NeoChronosAboutTartarus01_B` | NPCData_Chronos.lua:2749 |
| `PalaceBoonExit01` | RoomDataQ.lua:3058 |
| `PersephoneTrueEnding01` | NPCData_Hades.lua:5827 |
| `PrometheusAboutFates02` | EnemyData_Prometheus.lua:2891 |
| `PrometheusAboutMortals01` | EnemyData_Prometheus.lua:2158 |
| `SeleneTrueEnding01` | NPCData.lua:7626 |
| `ZagreusPastFirstMeeting` | NPCData.lua:7785 |
| `ZagreusPastMeeting02` | NPCData.lua:7904 |
| `ZagreusPastMeeting02_2` | NPCData.lua:7989 |
| `ZagreusPastMeeting03` | NPCData.lua:8076 |
| `ZagreusPastMeeting04` | NPCData.lua:8147 |
| `ZagreusPastMeeting04_2` | NPCData.lua:8217 |
| `ZagreusPastMeeting04_3` | NPCData.lua:8313 |
| `ZagreusPastMeeting05` | NPCData.lua:8405 |
| `ZagreusPastMeeting06` | NPCData.lua:8510 |
| `ZagreusPastMeeting06_B` | NPCData.lua:8688 |
| `ZagreusTrueEnding01` | NPCData.lua:9317 |
| `ZeusPalaceFirstMeeting` | NPCData.lua:9490 |
| `ZeusPalaceFirstMeetingAlt` | NPCData.lua:9564 |
| `ZeusPalaceMeeting02` | NPCData.lua:9640 |

## 闪回结束对白（D089：调用 `ConcludeFlashback`，2 句）

| 对白 | 调用位置 |
| --- | --- |
| `ChronosNightmare01` | NPCData_Chronos.lua:1600 |
| `HecateHideAndSeek03` | NPCData_Hecate.lua:9319 |
