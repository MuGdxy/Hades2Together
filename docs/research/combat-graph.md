# 战斗交互计算图、mem_fence 与本地预测偏差评估（D070 / D071）

本文基于原版脚本只读/写 R/W 计算图追踪（[combat_trace.lua](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/combat_trace.lua)）、展示页计算图接入（[sync_graph.py](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/sync_graph.py)、[graph.html](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/sync_graph/graph.html)）以及 trio 双席实机带祝福战斗采样（[live-combatgraph.ps1](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/trio/live-combatgraph.ps1)），回答两个核心问题：
1. 战斗交互按 D070/D071 分类后，有哪些跨席写后读依赖（`mem_fence`）？频率与跨席概率有多高？
2. 候选方案“**命中在攻击者本地结算、伤害作为可交换增量由权威归约、阈值处为冲突点**”相比现行方案（“**权威单点执行战斗房 + 客端 `own_seat` 本地动作预测**”）可行性与偏差代价如何？

---

## 1. 数据与验证基线

| 来源 | 覆盖范围 | 产出与观测规模 |
|---|---|---|
| 静态原版脚本追踪 [combat_trace.lua](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/combat_trace.lua) | `F_Combat01` + `F_Boss01` 共 **24** 项战斗交互（移动、出招、AI 选目标、命中、破甲、受击、6 种祝福状态、击杀、奖励/掉落、Boss 连击破除/阈值/换阶段/击杀） | [combat_trace.json](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/combat_trace.json)：24 动作、408 状态、2 同步点、**112** 条 `mem_fence` 边（24 个独立共享键） |
| 展示页同步计算图 [serialcheck_page.py](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/serialcheck_page.py) | `seat_trace.json` + `combat_trace.json` + `serialcheck_runs/`（`S1`/`S2`/`S3`/`L1`/`L2`/`L3`/`L4`） | 全图 **114** 行为、**840** 状态、**6** 同步点、**2243** 边、12 条 D076 违例 |
| 历史运行时基线 [serialcheck_runs/](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/serialcheck_runs/) | `L2`（波吕斐摩斯 37 动作）、`L2-before-retask`（68 动作）、`p2`（7 动作） | 无状态祝福建构下仅有少量单位预攻击效果写（`L2` 3 写 0 读；`L2-before-retask` 6 写 0 读；`p2` 0 写 0 读） |
| 双席带祝福实机采样 `live2 phase1`（`F_Combat01`）与 `live3`（`F_Combat01 + F_Combat02`） | 席 1 持 `HestiaWeaponBoon + ZeusSpecialBoon + EffectVulnerabilityMetaUpgrade`；席 2 持 `AphroditeWeaponBoon + HeraSpecialBoon + DemeterCastBoon + EffectVulnerabilityMetaUpgrade`；AI bots 自动对战至两房全部清场 | `live2/phase1`：`serialtrace` **590** 条动作（席 1=328、席 2=262）；`live3`：`phase1` **458** 条 + `phase2` **486** 条；`dual-hits.tsv` 记录 `live2/phase1` 32 击、`live3` 两房 80 击（含 78 英雄击中）、累计 **1525** 击（其中 902+78 英雄对怪击中样本） |

---

## 2. D070 / D071 战斗交互分类全表（24 项）

分类按 [architecture-target.md](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/docs/architecture-target.md) D070 准则由真实写集 W 自动派生：
- **1 类（1 项）**：写集为空或全落本席个人/派生分区 -> 理论上可本地立即决策。
- **2 类（4 项）**：写集含世界键但合并算子全部为可交换 `sum`/`max`/`union` -> 理论上可本地执行并向权威上报增量归约。
- **3 类（19 项）**：写集触及共享敌人/房间 `exclusive` 世界键 -> 必须经读版本校验、租约或权威全序串行化。

| 行为 | 说明 | 段 | 分类 | `mem_fence` 角色（键数） | R / W | 分类原因与 D071 可串行化依据 |
|---|---|---|---:|---|---:|---|
| `Combat.EnemyGetTarget` | AI 选目标 (`GetTargetId`) | `F_Combat01` | **1 类** | `none` | 4 / 0 | 只读 Hero `UntargetableFlags`/房间表，无写集（当前 P5 在权威按 80/20 最近攻击者规则决定） |
| `Combat.MoveDash` | 移动/冲刺 (`WeaponBlink`) | `F_Combat01` | **2 类** | `none` | 22 / 3 | 冲刺状态属本席 `Hero.*`，但原版 `OnWeaponFired` 累加 `WeaponsFiredRecord`（世界 `sum`），任意交错等价于串行 |
| `Combat.FireAttack` | 普攻出招 (`WeaponStaffSwing`) | `F_Combat01` | **2 类** | `none` | 14 / 2 | 写 `GameState/CurrentRun.WeaponsFiredRecord`（世界 `sum`），满足交换律与结合律 |
| `Combat.FireSpecial` | 特攻耗蓝出招 (`WeaponStaffBall`) | `F_Combat01` | **2 类** | `none` | 23 / 4 | 扣除 `Hero.Mana` 为个人，`WeaponsFiredRecord` 为世界 `sum` |
| `Combat.FireCast` | 法阵出招与落阵 (`WeaponCastArm`) | `F_Combat01` | **2 类** | `none` | 26 / 4 | 写 `WeaponsFiredRecord`（`sum`）与 `Hero.Mana`/`HeroTraitValuesCache`（个人） |
| `Combat.DamageEnemy.Base` | 命中与基础伤害 (`DamageEnemy`) | `F_Combat01` | **3 类** | `none` | 46 / 5 | `DamageDealtByHeroRecord` 为 `sum`，但读写共享敌人 `Unit.Mage.Health` / `ActiveEffectsAtDamageStart`（图内 `exclusive`） |
| `Combat.DamageEnemy.Armored` | 破甲命中 (`ProcessHealthBuffer`) | `F_Combat01` | **3 类** | `none` | 50 / 6 | 修改 `Unit.Guard.HealthBuffer`（非负截断）并在破甲瞬间写 `ArmorBreakStun`（不可交换状态跳变） |
| `Combat.DamageHero` | 英雄受击扣血 (`DamageHero`) | `F_Combat01` | **3 类** | `none` | 54 / 10 | `Hero.Health` 属个人、受击记录属 `sum`，但原版同时写 `CurrentRoom.CheckpointInvalidated` 与 `TotalDamageTaken`（`exclusive`；剔除/按席拆分后可降为 2 类） |
| `Combat.ApplyBurn` | 施加赫斯提亚灼烧 (`ApplyBurn`) | `F_Combat01` | **3 类** | `writer` (11) | 12 / 4 | 写共享敌人 `ActiveEffects.BurnEffect` 与 `VulnerabilityEffects.Burn`（`exclusive`），构成 `mem_fence` 写端 |
| `Combat.BurnTick` | 灼烧跳伤与消层 (`HandleBurnTicks`) | `F_Combat01` | **3 类** | `writer+reader` (10) | 51 / 10 | 读并改写 `ActiveEffects.BurnEffect`、`Health` 与 `VulnerabilityEffects.Burn`，依赖并影响他席补烧/源起 |
| `Combat.ApplyBlitz` | 施加宙斯霹雳 (`DamageEchoEffect`) | `F_Combat01` | **3 类** | `writer+reader` (12) | 8 / 6 | 创建 `ActiveEchoes.DamageEchoEffect` 阈值状态与 `VulnerabilityEffects.Amplify`（`exclusive`） |
| `Combat.TriggerBlitz` | 跨席触发霹雳引爆 (`DamageEchoProcess`) | `F_Combat01` | **3 类** | `writer+reader` (14) | 58 / 13 | 读并累加 `ActiveEchoes.Amount` 跨过 120 阈值，引爆并清除效果（一次性不可重复转移） |
| `Combat.ApplyWeak` | 施加阿佛洛狄忒虚弱 (`WeakEffect`) | `F_Combat01` | **3 类** | `writer+reader` (9) | 9 / 5 | 写 `ActiveEffects.WeakEffect`、`OutgoingDamageModifiers.1` 与 `VulnerabilityEffects.Weak` |
| `Combat.ApplyFreeze` | 施加得墨忒耳冰冻 (`ChillEffect`) | `F_Combat01` | **3 类** | `writer+reader` (9) | 17 / 6 | 写 `ActiveEffects.ChillEffect`、`SpeedMultiplier`、`RootActive` 与 `VulnerabilityEffects.Root` |
| `Combat.ApplyHitch` | 施加赫拉牵连 (`DamageShareEffect`) | `F_Combat01` | **3 类** | `writer+reader` (6) | 9 / 4 | 写 `ActiveEffects.DamageShareEffect` 与 `VulnerabilityEffects.DamageShare`，建立跨目标伤害链 |
| `Combat.ProcessHitchShare` | 牵连跨目标传导 (`ProcessDamageShare`) | `F_Combat01` | **3 类** | `reader` (7) | 41 / 3 | 读取场上牵连单位 `ActiveEffects` 并将 30% 纯伤害写入其它活体敌人 `Health` |
| `Combat.DamageWithOrigination` | 源起双神诅咒增伤 (`Origination`) | `F_Combat01` | **3 类** | `reader` (14) | 58 / 6 | 读取他席挂上的 `VulnerabilityEffects`（≥2 种）产生 1.5x 乘法增伤并扣减 `Health` |
| `Combat.KillEnemy` | 击杀与清场判定 (`Kill`) | `F_Combat01` | **3 类** | `reader` (12) | 77 / 24 | 写 `IsDead`、清空全部 `ActiveEffects`、修改 `CurrentRoom.Kills`（一次性不可逆状态转移） |
| `Combat.SpawnRoomReward` | 战斗房结束生成奖励 (`SpawnRoomReward`) | `F_Combat01` | **3 类** | `none` | 23 / 3 | 读写 `CurrentRoom` 与 `BiomeRewardsSpawned`，属 `RoomEnd.F_Combat01` 同步点屏障 |
| `Combat.ClaimDrop` | 拾取战斗掉落 (`UseConsumableItem`) | `F_Combat01` | **3 类** | `none` | 9 / 8 | 钱包写入属个人、`ConsumableRecord` 属 `sum`，但原版同时更新 `LastReward` 与 `CurrentRoom.Encounter`（H2T 经每席独立份额收口） |
| `Combat.BossComboBreaker` | 守卫连击破除阈值 (`CheckComboBreakerDamageInWindow`) | `F_Boss01` | **3 类** | `none` | 8 / 4 | 读 `ActiveEffects` 与 `DamageInWindow`，越过阈值写 `ComboBreakersUsed`/`ForcedWeaponInterrupt`（combat-risk R14） |
| `Combat.BossThreshold` | 守卫阶段血线截断 (`AIEndHealthThreshold`) | `F_Boss01` | **3 类** | `none` | 57 / 8 | 首笔跨越 66% 血线的伤害截断溢出并置 `ReachedAIStageEnd` 与 `InvulnerableFlags.Generic` |
| `Combat.BossStageTransition` | 守卫换阶段状态切换 (`HecateStageTransition1`) | `F_Boss01` | **3 类** | `writer` (3) | 12 / 8 | 清 `HecateDarkSide` 效果并切换 `WeaponOptions`/`MidPhaseWeapon`，对应 `BossStage.F_Boss01` 同步屏障 |
| `Combat.BossKill` | 守卫击杀与落幕 (`Kill(Hecate)`) | `F_Boss01` | **3 类** | `reader` (3) | 72 / 7 | 置守卫 `IsDead`、清效果并推进 `RoomKills` 与全员 M5 击杀演出 |

---

## 3. `mem_fence` 屏障清单与触发频率统计（D071 补充）

在过滤掉纯血量 `Unit.*.Health`（增量归约候选）、时间戳 `TimeOfLastPlayerDamage` 与单次调用快照 `ActiveEffectsAtDamageStart` 后，静态计算图共识别出 **112 条 `mem_fence` 写后读依赖边**（覆盖 **24 个共享状态键**），涉及 **12 / 24（50%）** 项核心战斗行为：

### 3.1 6 类战斗 `mem_fence` 共享状态族
1. **元素与诅咒标记**：`Unit.<E>.ActiveEffects.*` / `BurnEffect` / `WeakEffect` / `ChillEffect` / `DamageShareEffect` / `BurnBlind` / `VulnerabilityIndicator`（读写跨度最大：单次 `Origination` 命中会扫描全表 `*` 与对应 `VulnerabilityEffects`）。
2. **源起双诅咒条件集合**：`Unit.<E>.VulnerabilityEffects.*`（`Burn`、`Amplify`、`Weak`、`Root`、`DamageShare`）。当两席各自持有不同神明时，源起 1.5x 增伤天然依赖跨席写入的诅咒种类数 `>= 2`（`CombatLogic.lua:703`）。
3. **一次性累加引爆阈值**：`Unit.<E>.ActiveEchoes.DamageEchoEffect` + `DamageEchoVulnerabilityPlaceholder`（宙斯霹雳由席 A 挂载、由任意席的后续伤害累加至 120 后一次性引爆并清除）。
4. **跨目标传导链**：`Unit.<E>.DamageShareAmount` + `DamageShareEffect`（赫拉牵连使打击敌人 B 的伤害传导 30% 至敌人 A，跨怪形成写后读耦合）。
5. **敌方减伤/减速/控制状态**：`Unit.<E>.OutgoingDamageModifiers`、`IncomingDamageModifiers`、`SpeedMultiplier`、`RootActive`（同时影响敌人 AI 出手伤害与双方规避判断）。
6. **护甲/无敌/阶段保护标志**：`Unit.<E>.HealthBuffer`、`InvulnerableFlags`、`ReachedAIStageEnd`、`ComboBreakersUsed`、`WeaponOptions`。

### 3.2 实测频率对比（静态 baseline vs Trio 双席实战）

| 观测样本 | 时长 / 样本量 | 共享单位效果写 | 共享单位效果读 | 跨席 `mem_fence` 读（不同席写入后被另一席读） | `mem_fence` 触发频率 | 备注 |
|---|---|---:|---:|---:|---|---|
| 静态图 `combat_trace.json` | 24 动作 | 28 写集项 | 52 读集项 | 112 条边（12 个动作节点） | 50% 战斗原语含 `mem_fence` | 覆盖 `F_Combat01` + `F_Boss01` |
| 历史 `serialcheck` `L2` | 37 动作 | 3 | 0 | 0 | 0 / 场 | 纯基础武器试探，无元素祝福 |
| 历史 `serialcheck` `L2-before-retask` | 68 动作 | 6 | 0 | 0 | 0 / 场 | 含 Polyphemus 抓取标记写 |
| 历史 `serialcheck` `p2` | 7 动作 | 0 | 0 | 0 | 0 / 场 | 仅进房交互 |
| **双席带祝福实战 `live2 phase1`（`F_Combat01`）** | **18.67s / 590 动作**（32 次击中、8 杀） | **42** | **84** | **24**（`OnHitStun` 14、`MagePreAttackRotationDampening` 8、`BurnEffect` 2） | **1.29 次/秒**（跨席 `mem_fence`）；总共享效果读 **4.50 次/秒** | `dual-hits.tsv` 中 **20/32（62.5%）** 命中伴随倍率≠1 或 Burn 跳伤 |
| **双席两房连战 `live3 phase1+2`（`F_Combat01 + F_Combat02`）** | `F_Combat01` 458 动作 + `F_Combat02` 486 动作（80 次击中、20 杀） | **35 + 43** | **81 + 108** | **21 + 18 = 39**（含 `OnHitStun` 32、`OnHitStunHeavy` 4、`BurnEffect` 3） | **~20 次/房**（跨席 `mem_fence`）；两房 **48/80（60.0%）** 命中带倍率/截断，**21/80（26.3%）** 为状态跳伤 proc | `F_Combat02` 实机出现 `BurnEffect`、`OnHitStunHeavy` 等高密度跨席读；录像 `videos/combatgraph-20261202-185004-367783.mp4`（52.3s）已发布 |
| **累计历史 `dual-hits.tsv`（79 场战斗汇总）** | **1367 次击中**（含 902 次英雄攻击） | — | — | — | **520 / 1367（38.0%）** 命中存在倍率修正或非基础伤害 | 含 Boss（Hecate / Chronos / Scylla / TyphonHead）与多房间常态战斗 |

---

## 4. 本地命中预测偏差率评估

假设按候选方案把“**命中判定与伤害计算**”放到攻击者本地立即结算、以 `sum` 增量提交给权威归约，则会暴露 4 类互有叠加的偏差来源，结合本次 `phase1` 与累计 902 次英雄击中实测如下：

| 偏差维度 | 实测口径与观察值 | 在“本地命中 + 可交换 `sum` 伤害”下的影响 |
|---|---|---|
| **1. 1-RTT 跨席同怪并行攻击冲突率** | 以 D084 实测基准 RTT = 110ms 统计 `dual-hits.tsv`：另一席刚命中**同一只怪**后 **≤110ms** 内本席紧接着命中它——`phase1` 为 **1/32（3.12%）**，79 场历史累计 **41/902（4.55%）**；放宽至 **≤150ms** 为 **2/32（6.25%）** / **61/902（6.76%）**；若放宽到状态/受击窗 **≤500ms** 达 **6/32（18.75%）** / **234/902（25.94%）**。若计入**任意敌人**（牵连/全房阶段同步）110ms/150ms 跨席重合达 **13.64% / 18.29%**。 | 在至少 1 个 RTT 窗口内，约 **4.5%–6.8%** 的同怪攻击（多目标联动场景 **13.6%–18.3%**）在客端必然看到陈旧的 `ActiveEffects` / 剩余 HP / 护甲快照。 |
| **2. 残血斩杀与血线阈值截断偏差（Overkill Clamp）** | `phase1` 的 32 次击中中，实测有 **6 次（18.75%）** 发生 `dmg != round(base * mult)` 斩杀截断（例：6.576s 席 2 打出 45 伤后，6.832s 席 1 的 `WeaponStaffSwing2` 基础 25 伤仅实结 `dmg=3` 斩杀，预测误差 **88%**；15.952s 席 2 预期 108 伤仅实结 `dmg=9`，误差 **91.7%**）。 | 若本地算完飘字后再上传“增量 `-108`”，双席同时出招的溢出/死后鞭尸飘字比例在普通房即达 **~3%–19%**；Boss 阶段线处（`BossThreshold` 截断）更是强制互斥，必须整体丢弃/回滚冲突者的数值。 |
| **3. 跨席 `mem_fence` 状态与倍率偏差** | 本次双神带祝福配置中，`phase1` 有 **20/32（62.5%）** 击中带倍率修正（`mult=1.8` 占 16/32）或 Burn 独立跳伤（`weap='-'` 占 8/32）；历史累计 79 场中为 **38.0%**。`serialtrace` 捕获到 **24/84（28.6%）** 的单位效果读直接读取了**另一席写下**的状态键。 | 若攻击端本地没有对方刚挂上的第 2 种诅咒（Origination 1.5x）、或没有看到霹雳剩余门槛 `Amount` 已被对方打掉，本地将按错误倍率飘字（典型 **+50% 源起误差** 或 **120 点霹雳双爆/漏爆**）。 |
| **4. 对照：现行 H2T（权威统一结算 + 客端 `own_seat` 位置/朝向预测）** | 本次 `phase1` `parity` 与 `ownfire` 实测：双席自身位置误差 **median = 0.0 px, p95 = 0.0 px, max = 0.0 px**；权威 vs 客端朝向偏差 >5° 在席 1 为 **0/14（0.0%）**，在席 2 为 **1/20（5.0%，仅出现在切换目标瞬间 166.2°）**；`guestState` 伤害数字与权威 100% 一致，**0 次 `viewGuard` 报错**。 | 移动与出招方向在客端即刻响应且偏差率仅 **0%–5%（仅切换目标首帧）**；所有 `mem_fence` 状态、倍率、破甲、斩杀与 Boss 阈值全部由权威单线一次算准，从根上消除了回滚错伤飘字。 |

---

## 5. 架构对比与对 `netflow` 的建议

### 5.1 为什么“命中本地算伤害、权威按 `sum` 归约、仅阈值作冲突点”不适合作为 Hades II 默认战斗模型
1. **动作图高度重度耦合**：静态追踪的 24 项战斗行为中 **19 项（79.2%）** 为 **3 类**，其中 **12 项直接作为 `mem_fence` 写者或读者** 互相以 **112 条写后读边** 锁死。纯 `sum` 模型只能在“完全不改目标效果、不依赖目标当前状态”的理想场景成立；而 Hades II 几乎每次普攻/特攻都牵连祝福叠层、`ActiveEffectsAtDamageStart`、破甲截断或 `OnDamagedPowers`。
2. **偏差率高出位置预测一个量级**：即便在仅 2 席的常规战斗房中，跨席 `mem_fence` 也以 **1.29 次/秒** 发生，与倍率/斩杀截断相关的非直观结算占击中总数的 **18.75%–62.5%**；而现行 `own_seat` 动作预测的位置误差为 `0 px`、朝向错偏仅 `0%–5%`。把伤害算错再由权威覆写/回滚（飘出假 108 实际掉 9、或本地触发了霹雳权威没爆），玩家主观割裂感显著差于 55ms 单程延迟后的权威确认。
3. **只有 `Hitbox` 命中判定可下放，且仍受移动外推误差约束**：本地命中能节省 1 个 RTT 的触发延迟，但敌我位移本身同样在客端滞后 0.5 RTT（敌人冲刺/僵直受另一席 `ApplyFreeze`/`OnHitStun` 影响），仍需权威校验位置合法性与 `InvulnerableFlags`。

### 5.2 可行的精细化改进方向（供后续迭代与 `netflow` 参考）
1. **保持战斗房默认同步架构**：战斗房（除 `EnemyGetTarget` / `Move` / `Fire` 外观动作外）维持权威协程统一运行 `Damage`、`EffectApply`、`ProcessHealthBuffer`、`AIHealthThresholdReached` 与 `CheckComboBreakerDamageInWindow`，客端只做 `own_seat` 运动与出招前置演出（`display` 图层）。
2. **视觉可预测、账本不可抢跑**：若高延迟（>120ms）下需要更强的本地打击反馈，只允许在客端本地播放“命中震动/受击闪烁/未确认飘字”（标明属 `display` 视图），**严禁把本地算出的 `DamageAmount` 作为 `sum` 不可变增量提交权威**；权威在收到输入/命中声称后仍按当前 `ActiveEffects`/`VulnerabilityEffects`/`HealthBuffer`/`AIEndHealthThreshold` 重新计算真实伤害并广播结果。
3. **两处可直接靠 `perseat` 降类的非核心写**：
   - `Combat.DamageHero` 中仅因 `RunLogic:InvalidateCheckpoint` 写 `CurrentRun.CurrentRoom.CheckpointInvalidated` 及单值 `TotalDamageTaken` 被推高到 3 类；在 H2T 禁用运行中自动存盘与按席归约受击统计后，受击扣血可纯净收敛为“个人血量 + 世界 `sum` 统计”（仅在全员归零触发倒地屏障）。
   - `Combat.ClaimDrop` 经 H2T 独立掉落份额（`seat_use`）绕开全局 `LastReward` 竞争后，也可完全归约为 2 类并行。
4. **实机与计算图交叉展示入口**：
   - 计算图展示页已接入 `combat_trace.json`（含 `mem_fence` 节点紫红描边/角标、写后读边详情与总览清单），见 [graph.html](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/sync_graph/graph.html) 与 [serialcheck_page.py](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/research/serialcheck_page.py)。
   - trio 实机录制流程由 [live-combatgraph.ps1](file:///C:/Users/81946/Projects/GenesisSimEngine/Hades2Together-h2t-combatgraph/tools/trio/live-combatgraph.ps1) 提供，发布键值固定为 `combatgraph/live`（已发布实机双房录像 `videos/combatgraph-20261202-185004-367783.mp4`，52.3s，两房均 `cleared=true`、`parity pass=true`）。
