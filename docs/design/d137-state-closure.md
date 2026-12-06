# D137：《黑帝斯 2》联机完整状态闭包（最小独立自由度 DOF）第一性原理统计与形式化规格

> **文档状态**：只读规格定义（零业务代码改动）
> **基线仓库**：`Hades2Together` @ `h2t-development` (`076c5aa`)；原版脚本真值源：`C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts\`（479 个零售 Lua 脚本，Steam `v1.143476`）。
> **工程红线**：禁止历史包袱，禁止回退兼容；凡不满足五条公理的量一律逐出状态空间 $\mathcal{S}$。

---

## 第 1 节：严格单向三层架构收束、动力学定义与公理体系

### 1.1 最终三层架构收束（Strict Unidirectional 3-Layer Constitution）

整个联机系统的全部代码严格收束为**唯一、单向、无回环的三层架构**，作为 Astra & Carbon 双全量审查的代码边界硬门禁：

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│  第 1 层：输入操作转义层 Φ  (Input Translation Layer — 位于演化核之外)        │
│    人类键鼠 / 人类手柄 / AI 代理 / CLI 测试脚本 / 零输入 ∅                     │
│        ──── Φ_src ────▶  标准语义边界条件 B(t) = (Δt, B_pose, B_atk, B_int, B_mp) │
└──────────────────────────────────────┬───────────────────────────────────────┘
                                       │  仅允许单向下行 B(t)（零来源标签、零按键码）
                                       ▼
┌──────────────────────────────────────────────────────────────────────────────┐
│  第 2 层：核心运转层 T  (Clean DOF Dynamical Core)                            │
│    干净独立状态闭包 q = S(t) = S_combat × S_build × S_story × S_kin × S_mp ⊥ S_dbg │
│    确定性状态演化：S(t+) = T(S(t), B(t); K)  （仅表达状态与状态转移）           │
│    ┌────────────────────────────────────────────────────────────────────┐    │
│    │ 极薄 Wrap「偏导耦合层」J = ∂u/∂q（外接原版杂糅引擎 u，详见第 8 节）  │    │
│    │   读观测：q = π(u)          写注入：Δu = (∂u/∂q) · Δq              │    │
│    └────────────────────────────────────────────────────────────────────┘    │
└──────────────────────────────────────┬───────────────────────────────────────┘
                                       │  仅允许单向下行 (S(t), ΔS(t))（零视觉指令）
                                       ▼
┌──────────────────────────────────────────────────────────────────────────────┐
│  第 3 层：输出视觉/听觉层 f  (Read-Only Presentation Layer — 100% 可删除)     │
│    V(t) = f(S(t), ΔS(t); K)  —— 动画/过场/特效/镜头/音效/UI 控件               │
│    严格单向：∂T/∂V ≡ 0，τ_visual_wait(T) ≡ 0；删光整层，第 2 层仍自发演进      │
└──────────────────────────────────────────────────────────────────────────────┘
```

**三层代码边界审查准绳（Code Boundary Lint Rules — 越界即一票否决）**：
1. **层 1 边界（$\Phi$）**：只读外部外设/策略/脚本，只输出标准边界条件 $\mathcal{B}(t)$；**严禁**直接修改 $\mathcal{S}$、**严禁**读写原版 `GameState`/`CurrentRun`、**严禁**把输入源类型（`human`/`ai`/`mouse`/`pad`）漏进 $\mathcal{B}(t)$；
2. **层 2 边界（$T$ + 薄 Wrap）**：上层核心运转代码**只操作干净 DOF 符号 $\mathbf{q}=\mathcal{S}$ 与边界 $\mathcal{B}(t)$**，**严禁**夹带任何镜头/淡入淡出/音效/UI/演出 `wait()`，**严禁**散落直接操作原版杂糅表 $\mathbf{u}$；与原版引擎的一切交互全部收敛到第 8 节极薄偏导耦合层 `wrap`；
3. **层 3 边界（$f$）**：只读订阅 $(\mathcal{S}(t), \Delta\mathcal{S}(t))$ 渲染视觉与音频；**严禁**反写 $\mathcal{S}$、**严禁**向第 2 层发送“演出播完才放行”的阻塞回调、**严禁**让核心层感知渲染帧率或窗口是否存在。

### 1.2 科学计算动力学方程与边界条件模型

将 $N$ 人联机《黑帝斯 2》严格建模为受静态只读规则集（物性常数与几何域）$\mathcal{K}$ 约束的确定性离散-连续混合动力学系统：

$$\mathcal{S}(t) \in \Omega, \qquad \mathcal{S}(t^+) = T\big(\mathcal{S}(t), \mathcal{B}(t); \mathcal{K}\big), \qquad \mathcal{B}(t) = \big(\Delta t,\; \mathcal{B}_{\text{ext}}(t)\big)$$
$$\mathcal{D}(t) = g\big(\mathcal{S}(t); \mathcal{K}\big), \qquad \mathcal{V}(t) = f\big(\mathcal{S}(t), \Delta\mathcal{S}(t); \mathcal{K}\big)$$

其中：
- **静态只读知识库 $\mathcal{K}$**（方程常数与静态域，绝不纳入动态状态 $\mathcal{S}$）：全部 `*Data.lua`（`HeroData`、`EnemyData*`、`RoomData*`、`HubRoomData`、`EncounterData*`、`WeaponData*`、`WeaponSets`、`ProjectileData*`、`EffectData`、`TraitData*`、`LootData*`、`ObstacleData*`、`ResourceData`、`BountyData`、`ShrineData`、`QuestData`、`GhostAdminData*`、`NPCData*`、`GamePhaseData`、`GameData`）、地图静态碰撞几何/导航网格/默认镜头边界、引擎常数与配置规则（`Config.SCHEMA`）。
- **完整独立状态闭包 $\mathcal{S}(t)$**（按**业务域与逻辑因果权重**正交分解，详见第 2 节）：

$$\mathcal{S}(t) = \underbrace{\mathcal{S}_{\text{combat}}}_{\text{域 A：战斗核心 (Tier-1)}} \times \underbrace{\mathcal{S}_{\text{build}}}_{\text{域 B：构建成长 (Tier-1)}} \times \underbrace{\mathcal{S}_{\text{story}}}_{\text{域 C：剧情叙事 (Tier-1)}} \times \underbrace{\mathcal{S}_{\text{kin}}}_{\text{域 D：空间运动学 (Tier-2)}} \times \underbrace{\mathcal{S}_{\text{mp}}}_{\text{域 E：多人与时钟 (Tier-1)}} \;\;\perp\;\; \underbrace{\mathcal{S}_{\text{debug}}}_{\text{域 F：Debug/诊断 (Tier-D)}}$$

  - **Tier-1（核心逻辑真值）**：决定战斗胜负（怪血/人血/甲/蓝/Debuff/伤害结算/阶段）、角色构建（武器/祝福/阿卡纳/资源）与剧情推进（故事线/对话记录/任务/结局）的强因果独立自由度；
  - **Tier-2（视觉主导弱耦合自由度）**：人物与实体的空间位置/朝向/运动态（`H-01..H-03, H-16, E-02, O-02`）；对战斗核心逻辑（怪血、人血、伤害结算）不构成强同步真值，仅作为视觉呈现与松耦合空间参考；
  - **Tier-D（正交 Debug/诊断域 `DBG-*`）**：测试检查点、无头开关、确定性时钟/种子覆写、回退遥测与故障注入，严格正交于生产态：$\frac{\partial T_{\text{prod}}}{\partial \mathcal{S}_{\text{debug}}} \equiv 0$。

- **统一外部边界条件 $\mathcal{B}(t) = (\Delta t, \mathcal{B}_{\text{ext}}(t))$**（由第 1 层 $\Phi$ 统一产出）：
  - **时间边界推进 $\Delta t \ge 0$**：驱动所有自治动力学（时钟、AI、弹体积分、DOT/Buff 衰减、冷却回复）的唯一时间步长；
  - **外部语义边界条件 $\mathcal{B}_{\text{ext}}(t) = (\mathcal{B}_{\text{pose}}, \mathcal{B}_{\text{atk}}, \mathcal{B}_{\text{interact}}, \mathcal{B}_{\text{mp}})$**：连续位姿边界、离散语义出招边界、离散语义交互边界、多人共识边界（完整映射见第 5 节）。
  - **边界条件源对称性（Boundary-Condition Source Symmetry）**：人类使用鼠标键盘、人类使用手柄、AI 代理、CLI 自动化脚本、乃至**零外部输入（$\mathcal{B}_{\text{ext}}(t) \equiv \varnothing$，即自由边界条件）**，在物理与计算本质上**完全等价**——它们只是第 1 层外部生成边界条件 $\mathcal{B}(t)$ 的不同转义函数 $\Phi_{\text{src}} \mapsto \mathcal{B}(t)$：
    $$\forall\,\text{src}_1, \text{src}_2 \in \{\text{人类键鼠},\; \text{人类手柄},\; \text{AI},\; \text{CLI},\; \varnothing\}: \quad \mathcal{B}_{\text{src}_1}(t) = \mathcal{B}_{\text{src}_2}(t) \implies T\big(\mathcal{S}(t), \mathcal{B}_{\text{src}_1}(t); \mathcal{K}\big) \equiv T\big(\mathcal{S}(t), \mathcal{B}_{\text{src}_2}(t); \mathcal{K}\big)$$
    **演化算子 $T$ 内部不存在任何针对输入源的特殊分支、标志位或渠道特判**（无人类特判、无键鼠特判、无手柄特判、无 `aiLocked`/`human-native`/`needsLocalPad`、无虚拟手柄）。
- **派生量集合 $\mathcal{D}(t) = g(\mathcal{S}(t); \mathcal{K})$**：任何可由 $\mathcal{S}(t)$ 与 $\mathcal{K}$ 唯一确定的冗余量（例如 `RunHistory` 派生的通关计数缓存、`ActiveEffects` 派生的 `VulnerabilityEffects`、连续坐标差商派生的速度 `(vx, vy)`、`Δhp` 派生的受击飘字与受击时刻 `hitT`）。$\mathcal{D} \cap \mathcal{S} = \varnothing$。
- **视觉/音频/UI 投影 $\mathcal{V}(t) = f(\mathcal{S}(t), \Delta\mathcal{S}(t); \mathcal{K})$**：一切状态转移动画、过场、粒子/闪光/屏幕震动、镜头平移缩放、淡入淡出、BGM/SFX、文字框与 `ScreenAnchors` 控件句柄。严格满足**绝对单向因果律与零反向阻塞律**：
  $$\frac{\partial T}{\partial \mathcal{V}} \equiv 0, \qquad \tau_{\text{visual\_wait}}(T) \equiv 0$$
  即：**再复杂的视觉演出与过场，在逻辑层都只对应极简的精确状态转移 $\Delta\mathcal{S}$；演出/动画/音效/UI 既不得反写 $\mathcal{S}$，也不得通过 `wait()` 或视觉完成回调阻塞 $T$ 的时间演化。**

### 1.3 五条准入公理（Five Iron Laws of State Closure）

任一候选变量 $s_i$ 当且仅当同时满足全部 5 条公理，方得进入 $\mathcal{S}$：

| 公理 | 形式化条件 | 判否示例（严禁混入 $\mathcal{S}$ 与 $T$） |
|---|---|---|
| **A1 边界条件源对称性（输入方式无关）** | $\mathcal{S}$ 与 $T$ 仅接受第 1 层 $\Phi$ 输出的统一语义边界 $\mathcal{B}(t)$，完全不感知也不分支区分外设或生成源（人类键鼠/手柄/AI/CLI/$\varnothing$ 零特判） | `Attack1/2/3`、`Rush`、`Use`、`moveX/moveY`、`aimX/aimY`、`taps`、`UseMouse`、鼠标屏幕坐标、虚拟手柄句柄、`aiLocked`、`human-native`、`needsLocalPad` |
| **A2 零视觉/零 I/O 呈现无关性** | 删光第 3 层全部渲染、动画、过场、特效、音频、UI 及第 1 层全部外设后，$\mathcal{S}(t)$ 在给定 $(\mathcal{S}(0), \mathcal{B}(t))$ 下自发、无阻塞演进，且与 144 Hz 完整客户端轨迹严格同构 | `ScreenAnchors`、`CreateTextBox` ID、动画名 `clip`、`FadeIn/FadeOut`、镜头平滑位置、`room.intro`/`room.bnr`/`room.bgm`、`ev2 pres`、权威端演出 `wait()`、视觉完成阻塞屏障 |
| **A3 完备性 / 马尔可夫充分性** | $\forall t$，给定 $(\mathcal{S}(t), \mathcal{K})$ 及未来边界条件流 $\mathcal{B}(\ge t)$，后续语义轨迹唯一确定，零隐自由度 | 漏掉 `CurrentRoom.Flipped` 导致 50% 房间碰撞镜像撕裂；漏掉 `ActiveEffects` 导致冰冻/虚弱/焦灼不同步 |
| **A4 最小性 / 独立性（零冗余）** | $\nexists$ 确定函数 $h$ 使 $s_i = h(\mathcal{S}\setminus\{s_i\}; \mathcal{K})$ 对所有可达态恒成立 | `vx/vy`（坐标微分）、`VulnerabilityEffects`（由 `ActiveEffects`+`EffectData` 唯一推出）、`ClearedRunsCache`（由 `RunHistory` 推出）、`hud.hp` 与 `ents[hero].hp` 双份重复 |
| **A5 零歧义与唯一写权** | 每项具备精确符号、业务域与因果权重、数学域/单位、原版 `File:Line`、生命周期、唯一写权 Owner | 模糊项如“房间杂项”“战斗状态”；或同一变量同时被客端与权威端无序改写（如常规位置拉扯） |

### 1.4 两条决定性检验判据（Completeness & Zero-Visual Evolution Theorems）

> **定理 1.4a（任意时刻销毁重建等价性判据）**：
> 状态闭包 $\mathcal{S}$ 完备且最小，当且仅当对任意游戏时刻 $t$（Hub、准备区、战斗房、Boss 转阶段、祝福选择、主线对话、过场、死亡血池、断线重连），执行以下实验：
> 1. **完备性（Sufficiency）**：销毁客户端 $p$ 的全部内存与本地游戏进程，启动一个空客户端，**仅注入** $\mathcal{S}(t)$ 与静态 $\mathcal{K}$。重建后的客户端在碰撞几何、实体存在性/位置/血盾/异常状态、可交互物状态、技能与祝福规则、当前锁定/投票/屏障界面上与原客户端 **100% 语义同构**，且对后续任意边界条件序列 $\mathcal{B}(\ge t)$ 演化结果完全一致；
> 2. **最小性（Minimality）**：从 $\mathcal{S}(t)$ 中删去任一分量 $s_i$，必然存在至少一个可达场景，使得仅凭 $\mathcal{S}(t)\setminus\{s_i\}$ 无法唯一确定当前语义局面或后续状态转移 $T$。

> **定理 1.4b（零视觉 + 零 I/O 自发演进判据，完整证明见第 7.2 节）**：
> 系统实现满足严格三层解耦，当且仅当把第 3 层全部渲染、动画、过场、特效、音效、UI 与第 1 层全部物理输入/输出外设**100% 删除**后，仅给定初值 $\mathcal{S}(0)$ 与边界条件序列 $\mathcal{B}(t) = (\Delta t, \mathcal{B}_{\text{ext}}(t))$（包括零外部边界 $\mathcal{B}_{\text{ext}} \equiv \varnothing$ 情形），第 2 层核心核 $T$ 仍能**自发、无阻塞、无死锁地完成全部自由度 $\mathcal{S}(t)$ 的演进**，且其轨迹与带完整视觉及任意外设运行时在状态投影 $\pi_{\mathcal{S}}$ 下**严格同构**。

---

## 第 2 节：按业务域与因果权重重构的全游戏独立 DOF 总表 & 场景矩阵

> **全量扫描基线**：自动化扫描原版 479 个脚本共检出 `GameState.*` 写键 **250** 项、`CurrentRun.*` 写键 **210** 项、`CurrentRoom.*` 写键 **126** 项、`MapState.*` 写键 **130** 项、`SessionMapState.*` 写键 **298** 项、`SessionState.*` 写键 **32** 项、`CurrentRun.Hero.*` 写键 **87** 项、`EffectData` 条目 **200** 项、`WeaponData_*` 玩家武器 **42** 个与形态 **24** 个；另核对 `SaveLogic.lua:1-15` 全部 12 个顶层存档全局与 H2T `src/config.lua` / `mp_api.lua` 全部诊断开关。
> **重构原则**：彻底打破原版 Lua 全局表（`GameState`/`CurrentRun`/`MapState`）的杂糅边界，将全部 **95 个唯一独立自由度**（原 89 个玩法/协调 DOF + 新增 6 个显式正交 `DBG-*`）按 **6 大业务域（A–F）** 与 **3 级逻辑因果权重（Tier-1 核心逻辑真值 / Tier-2 视觉主导弱耦合 / Tier-D 正交 Debug 隔离域）** 严格归类；原版杂糅表到干净 DOF 的连接统一收束到第 8 节极薄 Wrap 偏导耦合层。
> **写权缩写**：`AW` = Authority World、`AE` = Authority Enemy/Combat、`SL(p)` = Seat-Local Client $p$（权威接收验证后归约）、`CB` = Consensus Barrier（权威按接口二协议仲裁）。

### 2.1 域 A：战斗核心 DOF（Combat Core — **Tier-1 核心逻辑真值**，35 项）

> **战斗第一性原理**：战斗最本质的逻辑核心只是 **怪的血量/护甲/盾/存活/Boss 阶段（`E-03/E-04/E-08`）、人的血量/护甲/蓝量/死里逃生/生死态（`H-04..H-08`）、Debuff 与伤害结算因子（`E-05/E-06/H-11/H-12`）、遭遇波次/清房条件/房间几何镜像（`M-01..M-08`）以及持续弹体/交互物（`PR-*/O-*`）**。它与“人精确站在哪一像素”或“玩家怎么按键”没有任何直接强耦合（人物空间位姿降级归入 2.4 节 Tier-2）。

| ID | 因果权重 | 状态变量 | 数学域/类型/单位 | 原版/H2T 出处 (`File:Line`) | 生命周期 | 唯一写权 | 因果依赖与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|---|
| `E-01` | **Tier-1** | `enemy(k).key`, `objectId`, `templateName`, `isNpc`, `isBoss`, `eliteAttributes` | `EntityKey`, `ℕ+`, `EnemyId\|NpcId`, `bool×2`, `set<AttrId>` | `RoomLogic.lua:3214`, `EnemyData*.lua`, `actors.lua:251-270` | 单实体 | `AE` | 实体身份、原版模板、NPC/Boss 类别与精英词缀（护甲/克隆/速度/护盾等） | **部分覆盖**（缺 `eliteAttributes` 与 `isNpc`/`isBoss` 显式标志） |
| `E-03` | **Tier-1** | `enemy(k).health`, `maxHealth`, `healthBuffer`, `maxHealthBuffer`, `hitShields`, `alive` (`not IsDead`) | `ℝ≥0`, `ℝ+`, `ℝ≥0`, `ℝ≥0`, `ℕ`, `bool` | `CombatLogic.lua:1503-1524, 1637-1682, 4989-4998`, `world_view.lua:1214-1218` | 单实体 | `AE` | **护甲 `HealthBuffer`（黄条，免疫常规硬直）与受击盾 `HitShields`（蓝心按次抵挡）在所有精英/小怪上都存在**，绝不只属于 Boss！ | **严重缺失！**（`world_view.lua:1214-1218` 仅给 `boss` 血条传 `arm`/`marm`/`sh`，普通精英怪的护甲与受击盾完全未下发！） |
| `E-04` | **Tier-1** | `enemy(k).invulnerableFlags`, `untargetable`, `charmed` | `set<FlagName>`, `bool`, `bool` | `CombatLogic.lua:2095-2116`, `EffectLogic.lua:132-140` | 单实体瞬态 | `AE` | 无敌态（转阶段/护盾）、不可选中（潜地/升空）、被魅惑阵营翻转（阿佛洛狄忒魅惑打友军） | **严重缺失！**（仅 `boss.inv` 有布尔，普通单位无敌/魅惑/不可选中全缺） |
| `E-05` | **Tier-1** | **`enemy(k).activeEffects`**（全量 Debuff/异常状态：`map<EffectName, {Stacks, RemainingSec, Modifier}>`） | 映射表 | `CombatLogic.lua:4309-4547`, `EffectData.lua`（200 项） | 单实体瞬态 | `AE` | 含**焦灼 `BurnEffect`(1..999层)、冰冻/霜冻 `ChillEffect`、束缚 `Rooted`、虚弱 `WeakEffect`、连携 `DamageShareEffect`(Hitch)、雷击 `DamageEchoEffect`(Blitz)、致盲 `BlindEffect`(Daze)、创伤 `AresStatus`(Wounds)、湿滑/击退增伤 `AmplifyKnockbackEffect`、蒸汽 `SteamEffect`、眩晕 `StunEffect`、变形 `Polymorph`、延迟爆发 `DelayedDamageEffect`、过热 `HelOverheat`、狂乱 `Frenzy`、墨盲 `Inked` 等**。`VulnerabilityEffects` 为其确定性派生量（见第 4 节） | **完全缺失！**（`messages.lua` / `world_view.lua` 零字段覆盖，客端完全看不到 Debuff 层数、状态图标与冻结减速！） |
| `E-06` | **Tier-1** | `enemy(k).activeEchoes`（宙斯雷击 Blitz 累计伤害进度：`map<EffectName, {Amount, Threshold, Payoff}>`） | 映射表 | `EffectLogic.lua:81-130` | 单实体瞬态 | `AE` | **独立性证明**：雷击 `DamageEchoEffect` 在达到 `Threshold` 伤害前不断累加 `echoData.Amount`，无法由当前 `hp` 或 `ActiveEffects` 推出 | **缺失**（权威本地存在，未纳入显式状态模型与重连重建） |
| `E-07` | **Tier-1** | `enemy(k).speedMultiplier`（单位个体时间/移速倍率，含冰冻/狂乱叠加） | `ℝ+` | `RoomLogic.lua:3348-3354`, `EnemyAILogic.lua:6523`, `EffectLogic.lua:1360` | 单实体瞬态 | `AE` | 驱动单位自身物理、动画速率与 AI 线程时钟倍率 | **缺失**（未同步至客端木偶动画速率） |
| `E-08` | **Tier-1** | `enemy(k).aiStageActive`, `aiStagesTotal`, `currentPhase`, `phasesTotal`, `inTransition`, `earlyExit` | `ℕ`, `ℕ`, `ℕ`, `ℕ`, `bool`, `bool` | `EnemyAILogic.lua:5601-5660`, `EnemyData_Chronos.lua:18, 220, 344-540`, `PresentationBiomeI.lua:715` | 单实体（Boss） | `AE` | Boss 多阶段状态机（如赫卡忒/斯库拉/克洛诺斯/提丰）；`currentPhase` 同时决定 `I_Boss01` 竞技场分区 | **仅在 `boss` 血条部分覆盖**（实体本身缺 `inTransition` 与阶段归属） |
| `E-09` | **Tier-1** | `enemy(k).activeAttackState = {weaponName, phase, startedTick}`（`phase` $\in \{\text{spawn}, \text{charge}, \text{fire}, \text{recover}\}$） | `{WeaponId, enum, ℕ}?` | `EnemyAILogic.lua:3648-3855`, `world_view.lua:323-350, 927-940` | 瞬态 | `AE` | 语义招式与前摇/出招/后摇阶段（用于客户端派生前摇动画与提示，**非具体动画文件名**） | **已覆盖（但实现为反推 `SetAnimation` 剪辑）**（应改为直接由 AI 招式状态驱动而非钩 `SetAnimation` 反推） |
| `E-10` | **Tier-1** | `enemy(k).forcedDisplacement` — **归属证明（非独立 DOF）** | — | `CombatLogic.lua:2622-2623, 4549-4559, 4964` | — | `AE` 物理封闭 | **证明**：海神击退（`ApplyForce`）、击飞（`ApplyUpwardForce`）、聚怪牵引均作用在权威 C++ 物理速度积分器上，其对外全部可观测状态等价于 `E-02` 的实时 `(x, y, z)` 轨迹与 `E-05` 的 `DelayedKnockback` / `ImmuneToForce` 效果状态。无需为怪物额外定义冗余的“击退向量”状态；而**对玩家英雄施加的外力击退/拉扯**属于跨权威边界事件 $\mathcal{E}_{\text{impulse}}$（见第 3 节与第 5 节）。 | 归入 `E-02` + `E-05` + $\mathcal{E}_{\text{impulse}}$ |
| `H-04` | **Tier-1** | `hero(p).health`, `maxHealth`, `reserveHealthSources`, `reserveHealthExtra` | `ℝ≥0`, `ℝ+`, `map<Src, ℝ≥0>`, `ℝ≥0` | `HeroData.lua:6-7`, `RunLogic.lua:4`, `DeathLoopLogic.lua:151-156` | 单夜 Run | `AW` | 当前血量、上限及保留血量（如部分祝福/魔宠封血）；仅存一份，**禁止在 `ents` 与 `hud` 双份冗余** | **部分覆盖且冗余**（`hp/mhp` 在 `ents` 和 `hud` 重复发送，缺 `reserveHealth`） |
| `H-05` | **Tier-1** | `hero(p).mana`, `maxMana`, `reserveManaSources`, `manaDrain`, `manaRegenSources` | `ℝ≥0`, `ℝ+`, `map<Src, ℝ≥0>`, `map<Src, bool>`, `map<Src, ℝ>` | `HeroData.lua:8-9`, `RunLogic.lua:5-7`, `CombatLogic.lua:2136`, `WeaponLogic.lua:312` | 单夜 Run | `AW` | 当前蓝量、上限、保留蓝量（如 `ReserveManaHitShieldBoon`）、持续耗蓝与回蓝源 | **部分覆盖**（有 `mp/mmp`，缺 `reserveManaSources`） |
| `H-06` | **Tier-1** | `hero(p).healthBuffer`（护甲值，含 `MapState.HealthBufferSources` / `TemporaryHealthBufferSources`）与 `hero(p).hitShields` | `ℝ≥0`, `ℕ` | `CombatLogic.lua:1860`, `RoomLogic.lua:326, 344`, `DeathLoopLogic.lua:152` | 单夜/单房 | `AW` | 护甲优先吸收血量伤害（蜘蛛甲/赫菲斯托斯等）；`HitShields`（如阿卡纳/神佑受击次数盾）按次抵挡而非按值，两者独立 | **缺失**（`HUD_FIELDS` 与 `ENTITY_FIELDS` 均无英雄 `healthBuffer`/`hitShields`！） |
| `H-07` | **Tier-1** | `hero(p).lastStands`（死里逃生栈：`[{Name, Icon, HealFraction, HealAmount, ManaFraction, WeaponName, ExpiresKeepsake}, ...]`）与 `maxLastStands`, `lastStandsUsed` | 结构化栈 + `ℕ` + `ℕ` | `HeroData.lua:10, 18-23`, `RunLogic.lua:45-56`, `CombatLogic.lua:2274-2370` | 单夜 Run | `AW` | 必须保留栈序与条目属性（如莫罗斯/图勒/猫宠各条目回血与过期信物不同），**不能简并为一个整数 `ls`** | **错误降维**（`world_view.lua:1149` 仅发长度整数 `ls`，丢失栈内容与图标类型） |
| `H-08` | **Tier-1** | `hero(p).lifeState` $\in \{\text{alive}, \text{downed}, \text{dead\_run}, \text{dead\_hub}\}$ | 4 值枚举 | `DeathLoopLogic.lua:52, 151-156`, `HeroData.lua:116, 130`, `src/hack/down.lua:5-25` | 单夜/Hub | `AW` | **独立性证明**：① Hub 中 `IsDead == true` 且 `Health == MaxHealth`；② `CheckLastStand` 期间 `Health <= 0` 但未死；③ 多人中倒地 `downed`（`Health=0` 但不触发 `KillHero`，下房 1 HP 复活）与全灭 `dead_run` 语义完全不同！ | **错误降维**（仅用 `al: bool` + `hp <= 0` 推断，混淆 `downed` 与 `dead_hub`） |
| `H-11` | **Tier-1** | `hero(p).activeEffects`（`map<EffectName, {Stacks, RemainingSec, Modifier}>`） | 映射表 | `CombatLogic.lua:4327-4330, 4446-4447`, `EffectData.lua`（200 项） | 单房/瞬态 | `AW`（受 `SL(p)` 武器触发同步） | 涵盖全部英雄自身 Buff/Debuff：`ExAttackSuitShield`、`ExAttackSuitDefense`、`CastInvulnerable`、`BuffInvulnerable`、`ReserveManaInvulnerability`、`SafeZone`、`HecateDarkSide`、`PlayerSprintPhasing`、`OmegaBuff`、`StaffSelfBuff`、`ShivaAttackBoost`、`HelOverheat`、`Frenzy`、`Inked`、中毒 `CurrentlyPoisoned`、冰冻/变形等 | **完全缺失！**（`messages.lua` / `world_view.lua` 零字段覆盖） |
| `H-12` | **Tier-1** | `hero(p).invulnerableFlags`, `phasingFlags`, `immuneToForceFlags`, `uninterruptibleFlags`, `untargetableFlags`, `notStopsProjectilesFlags` | 6 个 `set<FlagName>` | `CombatLogic.lua:1962-2075`, `src/hack/down.lua:154-170` | 单房/瞬态 | `AW`（冲刺无敌/穿怪窗口与 `H-03` 协同） | 原版以引用计数集合管理无敌、穿单位碰撞（`CollideWithUnits`）、免击退、霸体、不可选中与不挡弹体；`InvulnerableFlags` 非空时一切非穿透伤害归零 | **完全缺失！**（仅客端 `guest_gate.lua:298` 硬设本地 `H2TGuest` 无敌，从未同步权威真值标志集） |
| `H-13` | **Tier-1** | `hero(p).ammo`（`map<WeaponName, ℕ>`，如 `WeaponLob` 剩余骷髅弹 0..MaxAmmo）与 `lobAmmoInFlight` | `map<WeaponId, ℕ>`, `ℕ` | `RunLogic.lua:12`, `AmmoLogic.lua:1-66`, `WeaponLogic.lua:2060-2096` | 单房/瞬态 | `AW` | 银白之颅（`WeaponLob`）核心独立资源，发射扣减、捡地面 `LobAmmoPack` 或阶段切换回收 | **缺失**（未同步至客端 HUD 与预测状态） |
| `H-15` | **Tier-1** | `hero(p).polymorphType`（及 `MapState.HostilePolymorph` / `MapState.BabyPolymorph`）与 `SessionMapState.DarkSide` | `PolymorphId?`, `bool`, `set<Flag>` | `EffectLogic.lua:279, 435-506`, `CombatLogic.lua:1974-1997` | 单房/瞬态 | `AW` | 赫卡忒变羊、克洛诺斯变幼年梅利诺厄、暗面形态会替换整套可用武器与碰撞/移速规则 | **缺失**（`messages.lua` 未显式同步变形态） |
| `H-17` | **Tier-1** | `hero(p).inputBlockReasons`（语义锁原因集与能力掩码：`{moveBlocked, attackBlocked, interactBlocked, reasons: set<ReasonId>}`） | `{bool×3, set<ReasonId>}` | `InteractLogic.lua:1553`, `UILogic.lua:848`, `src/hack/input_route.lua:260-344` | 瞬态 | `AW` | **语义能力锁而非硬件按键**：对话/过场/进房屏障/冰冻/抓取/死亡动画期间禁止移动或出招 | **已覆盖**（`hud[s].blk` / `bmv`，但 `own_seat.lua` 将其与虚拟手柄拉回耦合） |
| `H-18` | **Tier-1** | `hero(p).recentHeroDamage`（无敌帧累计伤害滑窗，文件级 upvalue） | `ℝ≥0` | `CombatLogic.lua:1904-1935`, `seat_fields.lua:45` | 滑窗 0.6 s | `AW` | 决定短时间累计受伤超过阈值是否触发 1.3 s 受击无敌帧 `InvulnerableFlags.Frame` | **已覆盖（权威内部）**（`seat_fields.lua:45`；客端无需知晓，只需收 `H-12` 结果） |
| `M-01` | **Tier-1** | `room.Name`, `room.Inst`（单调房间实例号） | `RoomId`, `ℕ+` | `RunLogic.lua:596`, `SaveLogic.lua:89`, `actors.lua:170` | 单房 Room | `AW` | 唯一标识当前加载地图资产与房间实例代数（防跨房串包） | **已覆盖**（`snap2.room.name`, `inst`） |
| `M-02` | **Tier-1** | **`room.Flipped`**（水平镜像布尔位） | `bool` | `RoomLogic.lua:166-175, 4362-4370`, `DeathLoopLogic.lua:245` | 单房 Room | `AW` | **决定整张地图静态碰撞几何、障碍、出生点与门的水平镜像**（50% 概率 `FlipHorizontalChance or 0.5`）。客端必须在 `LoadMap` 前写入 `CurrentRoom.Flipped` 让 `OnPreThingCreation` 调用 `SetConfigOption("FlipMapThings", Flipped)`；回 Hub 强制置 `false` | **严重缺失 / 错误！**（`messages.lua:289` 缺字段，`guest_gate.lua:1510` 硬编码 `Flipped = false`，直接导致 50% 房间空气墙！） |
| `M-03` | **Tier-1** | **`room.Encounter.Name`** 与 **`room.Encounter.Spawns`（所需敌人原型名集）** 及 `room.Encounters` 列表 | `EncounterId`, `set<EnemyTemplateId>` | `RunLogic.lua:609-616`, `RoomLogic.lua:1070-1073, 1134-1144, 1593-1616` | 单房 Room | `AW` | 客端 `StartRoom` 需据此运行 `EncounterSpecificDataOverwrites` 与 `LoadSpawnPackages` 预加载全部敌人/Boss `.pkg` 与语音包 | **缺失 / 错误！**（`guest_gate.lua:554, 1512` 用空表 `{}`/`H2TGuestView`，导致 `.pkg` 零预加载！） |
| `M-04` | **Tier-1** | `room.Encounter` 运行态：`InProgress`, `Completed`, `CurrentWaveNum`, `WaveCount`, `ActiveEnemyCap`, `TimeLimit/ElapsedTime`, `GroupHealth`, `GroupMaxHealth`, `UseGroupHealthBar`, `HealthBarUnitIds`, `ChronosTransition`, `PlayerTookDamage(p)` | `bool`, `bool`, `ℕ`, `ℕ`, `ℕ`, `ℝ≥0` (s), `ℝ≥0`, `bool`, `map<Seat, bool>` | `EncounterLogic.lua:67-73, 387-413, 546-570`, `CombatLogic.lua:1583-1595, 1777-1790`, `PresentationBiomeI.lua:705` | 单房 Room | `AW` | 决定战斗进行状态、波次进度、群体 Boss 血条（如斯库拉）、无伤判定（`PlayerTookDamage` 按席独立） | **部分覆盖**（仅下发 `combat` 布尔与 `boss` 组血条，缺波次/计时/完美清房标记） |
| `M-05` | **Tier-1** | `room.ScaleLock`（联机难度锁：`onlineCount`, `hpFactor`, `damageFactor`） | `{n: ℕ+, hp: ℝ+, dmg: ℝ+}` | `src/gameplay/enemy_scale.lua:7-15`, `src/hack/enemy_scale.lua:5-15` | 单房遭遇锁 | `AW` | 开战瞬间按在线席数锁定，全程不随掉线/重连浮动（D086） | **已覆盖**（权威持有；无需同步至客端因数值已体现在实体 `maxHp` 与伤害结果） |
| `M-06` | **Tier-1** | `room.ExitsUnlocked`, `room.Leaving`, `room.HeroStartPoint`, `room.ExitDoorRooms`, `room.UnavailableDoors`, `room.ForceSecretDoor`, `room.LockExtraExits` | `bool`, `bool`, `ObjId?`, `map<DoorId, RoomPreview>`, `set<DoorId>` | `RunLogic.lua:569, 575, 648-650`, `RoomLogic.lua:3778-3871`, `SaveLogic.lua:106-110` | 单房 Room | `AW` | 控制出口总锁、房间离开中标志、进房出生锚点与各门预览目标/奖励 | **部分覆盖**（有 `exits` 与门状态 `locked/unlocked`，缺门目标房/奖励预览写入 `O-04`） |
| `M-07` | **Tier-1** | 全局/玩家时间倍率：`SessionState.GameplaySlows`, `SessionState.PlayerGameplaySlows`, `MapState.SimSpeedChanges`, `SessionMapState.ElapsedTimeMultiplierIgnores` | `map<Name, {Amount: ℝ+, IgnoreId?}>`, `map<Name, ℝ+>`, `set<UnitId>` | `CombatLogic.lua:4562-4626`, `EnemyAILogic.lua:10-12, 6403-6415`, `RoomLogic.lua:307, 418` | 单房/瞬态 | `AW` | 克洛诺斯时停（`0.3`）、月神时缓、命中顿帧；须拆分为**世界时间倍率**与**玩家时间倍率**（Chronos 自身在 `Ignores` 中不受时停） | **部分覆盖**（`snap2.room.tm` 仅传单个标量给客端英雄，缺“忽略列表/世界与玩家分离”） |
| `M-08` | **Tier-1** | 房间机关/陷阱与环境状态：`trapsEnabled`（`DisableRoomTraps`/`ActivateRoomTraps`）, `MapState.Flags`, `MapState.OilPuddleIds`（油洼燃烧/熄灭状态）, `MapState.UsedSafeZones`, `room.ArenaZone`（多阶段 Boss 切换物理竞技场与 `CameraClamps`，如 Chronos Phase 1/2/3） | `bool`, `map<Flag, any>`, `map<ObjId, enum>`, `set<ObjId>`, `ℕ+` | `RoomLogic.lua:327, 340, 353, 1130`, `PresentationBiomeI.lua:821-871`, `EffectLogic.lua:1141` | 单房 Room | `AW` | 决定陷阱是否伤害、油洼是否引燃、安全区是否失效、Boss 转阶段后合法竞技场与镜头钳制区 | **缺失**（`ArenaZone`、油洼/陷阱启用态均未显式建模，旧代码靠 `ev2 pres cam_clamp` 弱同步，重连即丢！） |
| `M-10` | **Tier-1** | 房间内每席瞬态战斗计数（权威 `seat_fields.lua` 隔离）：`room.BloodDropCount(p)/Bonus(p)`, `room.TimedBuffStartTimes(p)`, `MapState.UsedBlockDeath(p)`, `MapState.ExCastCount(p)`, `MapState.SprintShields(p)`, `MapState.BossShieldTriggers(p)`, `MapState.TorchFireIndex(p)`, `SessionMapState.InfiniteDeathDefiance` | 每席标量/集合 | `RunLogic.lua:585-586`, `RoomLogic.lua:333-344`, `PresentationBiomeI.lua:876`, `seat_fields.lua:62-130` | 单房×席位 | `AW` | 影响阿瑞斯血滴叠层、跨房限时增益、火炬序列、莫罗斯护符触发一次、Chronos P3 无限死里逃生 | **已覆盖（权威内部）**（`seat_fields.lua` 完整换席；`InfiniteDeathDefiance` 未同步至客端 HUD） |
| `PR-01` | **Tier-1** | `proj(k).key`, `projectileName`, `ownerKey`, `team` (`hero(p)` / `enemy` / `trap`) | `ProjKey`, `ProjId`, `EntityKey?`, `enum` | `CombatLogic.lua:3692-3716`, `WeaponSets.lua:229-475`, `world_view.lua:656-755` | 弹体存活期 | `AW` | 唯一标识弹体类型、施法者与敌我阵营 | **已覆盖**（缺显式 `team`，靠 `ownerKey` 间接推） |
| `PR-02` | **Tier-1** | `proj(k).kinematics = (x, y, z, angle, speed, range, scaleMul, blastRadiusMul, speedMul)` + `targetKey?` + `fireFromTarget` | 数值组 + `EntityKey?` + `bool` | `world_view.lua:662-722`（`GetLocation(IsProjectile=true)`, `GetProjectileDataValue`） | 弹体存活期 | `AW` | 支持直线、追踪（`tgt`）、弧线、定点落雷（`ft`）、缩放/范围祝福修正的完整弹体几何 | **已覆盖（缺 `z` 轴）** |
| `PR-03` | **Tier-1** | `proj(k).semanticState`（`armed`：法阵是否已被 `WeaponCastArm` 蓄力引爆；`attachedToKey`：是否附着于某单位如风暴/轨道；`spawnTick`） | `bool`, `EntityKey?`, `ℕ` | `CombatLogic.lua:3287-3307`, `WeaponLogic.lua:316-322` | 弹体存活期 | `AW` | 区分普通法阵与已武装 Ω 法阵，以及附着随动弹体（如火炬环绕/德墨忒尔奔跑风暴） | **缺失**（`snap2` 弹体缺 `armed` 与 `attachedToKey`） |
| `O-01` | **Tier-1** | `obj(k).key`, `objectId`（原生地图 ID 或动态生成 ID）, `templateName`, `kind` $\in \{\text{door}, \text{loot}, \text{pickup}, \text{breakable}, \text{shopItem}, \text{fountain}, \text{harvest}, \text{challengeSwitch}, \text{ammoPack}, \text{shrine/hubObj}\}$ | 标识与枚举 | `RunLogic.lua:2289`, `RoomLogic.lua:316-325`, `WeaponLogic.lua:2085`, `world_view.lua:1065-1093` | 单房 Room | `AW` | 地图固有物体按 `objectId` 原位绑定；动态物体（奖励/掉落/骷髅弹/商店）按模板生成 | **部分覆盖**（`OBJECT_KINDS` 仅 4 类：`door`/`loot`/`pickup`/`breakable`，缺 `shopItem`/`fountain`/`harvest`/`challengeSwitch`/`ammoPack`！） |
| `O-03` | **Tier-1** | `obj(k).state` $\in \{\text{intact}, \text{broken}, \text{locked}, \text{unlocked}, \text{present}, \text{available}, \text{used}, \text{taken}\}$ | 8 值枚举 | `RoomLogic.lua:757, 3778`, `InteractLogic.lua:979`, `world_view.lua:1076-1093, 1313-1325` | 单房 Room | `AW` | 决定可否交互与碰撞开关（如可破坏罐子破坏后消除碰撞） | **部分覆盖**（`messages.lua:269` 仅允许 5 值，与 `bin_wire.lua:51-54` 的 8 值甚至不一致！） |
| `O-04` | **Tier-1** | `obj(k).metadata`：门目标与奖励预览 `{nextRoomName, rewardType, lootName, isSecret, cost}`；奖励/商品元数据 `{godName, lootType, costResource, costAmount, shareBySeat: map<Seat, "available"\|"claimed"\|"consumed">}`；`ammoPack` 归属席位 `{ownerSeat}` | 判别联合结构 | `RoomLogic.lua:749-812`, `RewardLogic.lua`, `StoreLogic.lua`, `src/gameplay/shares.lua`, `WeaponLogic.lua:2080-2100` | 单房 Room | `AW` | 客户端呈现门牌图标、商品价格、个人份额是否可领及骷髅弹归属的唯一真值源 | **严重缺失！**（`snap2` 的 `obj` 仅传 `n/sub/st`，门目标房/奖励图标/价格/份额状态均未随 `obj` 同步！） |

### 2.2 域 B：构建与成长 DOF（Build & Progression — **Tier-1 核心逻辑真值**，25 项）

> **构建第一性原理**：非战斗成长与出征构筑的核心是角色携带的**武器/形态（`P-02/H-09`）、祝福/锤子/咒术实例（`H-10/H-14/P-10`）、阿卡纳（`P-04`）、魔宠（`P-05/H-19`）、信物（`P-03`）、个人与世界钱包（`P-01/W-03`）、局外设施/坩埚/花园/誓约/试炼备份（`W-01/02/04/07/09/14/P-09`）以及单夜奖励池与规则（`R-01..R-06`）**。战斗场景中它们作为只读物性参数进入伤害与技能规则；非战斗场景中它们是核心活跃状态。

| ID | 因果权重 | 状态变量 | 数学域/类型/单位 | 原版/H2T 出处 (`File:Line`) | 生命周期 | 唯一写权 | 因果依赖与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|---|
| `H-09` | **Tier-1** | `hero(p).weapons`（当前装备武器集合：`Primary`, `Secondary`, `Dash`, `Blink`, `Sprint`, `Cast`, `Spell`）与当前形态 `aspect` | `set<WeaponId>`, `AspectId?` | `HeroData.lua:4, 161-166`, `RunLogic.lua:14-24`, `WeaponSets.lua:40-197` | 单夜 Run | `AW`（Hub 由 `P-02` 写入） | 决定全部合法出招集合；客端需同步以运行本地原版武器规则 | **部分覆盖**（`seat_config.lua` 仅同步 `PrimaryWeapon` 单名，未显式含 `SlottedSpell`/变身武器替换） |
| `H-10` | **Tier-1** | `hero(p).traits`（有序实例表：`[{Name, Rarity, StackNum, RemainingUses, Uses, CurrentRoom, CurrentTime, RoomCooldown, TimeCooldown, ActivatedThisBiome, CustomTrayText, Hidden}, ...]`） | 结构化数组 | `HeroData.lua:11`, `TraitLogic.lua`, `RunLogic.lua:2602-2690` | 单夜 Run | `AW` | **核心成长自由度**：包含祝福、锤子、信物、阿卡纳、混沌诅咒、蜘蛛甲、月神咒术；`TraitDictionary`/`HeroTraitValuesCache`/`Elements`/`OlympianBoonCount` 均为派生量 $\mathcal{D}$ | **部分缺失**（`seat_config.lua:64-75` 仅发 `{n, r, l}`，丢失 `RemainingUses`/`CurrentTime`/冷却/激活态） |
| `H-14` | **Tier-1** | `hero(p).slottedSpell`（月神咒术）与 `spellCharge`（已消耗蓝量充能进度，范围 `0..Need`）及 `spellInProgress` / `spellMultiuseCount` | `TraitId?`, `ℝ≥0`, `bool`, `ℕ` | `RunLogic.lua:431, 493`, `SpellLogic.lua:389, 770, 1786` | 单夜/单房 | `AW` | 决定月神六芒星咒术是否就绪及多段使用剩余次数 | **缺失**（`guest_gate.lua:755` 仅禁用本地充能，从未下发权威 `SpellCharge`） |
| `H-19` | **Tier-1** | `hero(p).familiarUnit`（本席在场魔宠实体引用及冷却/激活态） | `EntityKey?`, 冷却状态 | `FamiliarLogic.lua`, `PresentationBiomeI.lua:831-834` | 单房 | `AW` | 魔宠挡弹/采集/攻击（青蛙/猫/乌鸦/猎犬/雪貂）归属对应席位并在 Boss 转阶段随席传送 | **部分覆盖**（仅作为普通 `unit` 投影，缺席位归属标记） |
| `P-01` | **Tier-1** | `Personal.Resources[r]`（$r \notin \text{WORLD\_RESOURCES}$），含 `LifetimeResourcesGained/Spent[r]`, `ResourcesInEscrow[r]`, `MoneySpentTowardCharonPoints`, `NextCharonPointCache`, `MailboxStatus`, `MailboxSales`, `MarketSales` | `map<ResId, ℕ>`, `ℕ`, 订单/兑换表 | `RunLogic.lua:202, 228-235`, `ResourceLogic.lua` | 席位持久 | `AW`（Hub 本地经 `seatUplink` 合并） | 每席独立钱包与卡戎邮箱/经纪人交易；`Money` 在 `KillHero` (`DeathLoopLogic.lua:136`) 与 `RunResource` (`:168-172`) 归零 | **已覆盖**（`seat_state.lua:126-137`、`seat_wallet.lua`） |
| `P-02` | **Tier-1** | `Personal.PrimaryWeaponName`, `LastWeaponUpgradeName`, `WeaponsUnlocked[w]`（非工具）, `WeaponsTouched`, `WeaponUnlocks` | `WeaponId`, `map<WeaponId, AspectId>`, `map<Id, true>` | `RunLogic.lua:144-145, 250, 483`, `WeaponUpgradeLogic.lua` | 席位持久 | `SL(p)`（Hub）→ `AW` 归约 | 决定出征时装备的 6 把主武器与 24 个形态之一（`RunLogic.lua:483`） | **已覆盖**（`seat_state.lua:142-146`） |
| `P-03` | **Tier-1** | `Personal.LastAwardTrait`, `KeepsakeChambers`, `SaveFirstKeepsakeName` | `TraitId?`, `map<TraitId, ℕ>`, `TraitId?` | `RunLogic.lua:226, 481`, `KeepsakeLogic.lua` | 席位持久 | `SL(p)`（Hub）→ `AW` 归约 | 本席装备信物及其满级房数进度 | **已覆盖**（`seat_state.lua:148-150`） |
| `P-04` | **Tier-1** | `Personal.MetaUpgradeState`, `MetaUpgradeCardLayout`, `CurrentMetaUpgradeLayout`, `PrevMetaUpgradeLayout`, `SavedMetaUpgradeLayouts`, `MetaUpgradeLimitLevel` | 塔罗牌激活/等级/领悟槽位容量表 | `RunLogic.lua:225, 319, 484`, `MetaUpgradeLogic.lua` | 席位持久 | `SL(p)`（Hub）→ `AW` 归约 | 决定出征时的阿卡纳卡组与容量；4 个 `MetaUpgrade*Cache` 属派生量 $\mathcal{D}$ | **已覆盖**（`seat_state.lua:158-164, 382-385`） |
| `P-05` | **Tier-1** | `Personal.EquippedFamiliar`, `FamiliarUpgrades`, `FamiliarCostumes`, `FamiliarStatus`, `FamiliarUses`, `FamiliarResourceSpawnChance` | `FamiliarId?`, 升级/状态/概率表 | `RunLogic.lua:146, 148, 482`, `FamiliarLogic.lua` | 席位持久 | `SL(p)`（Hub）→ `AW` 归约 | 本席携带的魔宠及升级与资源加成 | **已覆盖**（`seat_state.lua:152-157`） |
| `P-06` | **Tier-1** | `Personal.BadgeRank`, `Appearance(costume, color, model)` | `ℕ`, `{costume, rgba, model?}` | `BadgeLogic.lua`, `src/client/appearance.lua` | 席位持久 | `SL(p)` → `AW` 广播 | 本席徽章等级与联机席位外观（被 `Trait` 如蜘蛛甲覆写时为派生优先） | **已覆盖**（`seat_state.lua:165`、`server.lua:974`） |
| `P-09` | **Tier-1** | `Personal.StoredGameState`（个人分区：`PrimaryWeaponName`, `LastWeaponUpgradeName`, `LastAwardTrait`, `EquippedFamiliar`, `MetaUpgradeState`） | 试炼前个人配装备份对象或 `nil` | `SaveLogic.lua:4`, `BountyLogic.lua:513-522` | 席位持久（试炼期） | `AW` | 混沌试炼临时覆写每席配装，结束时按席恢复原配装 | **缺失**（`seat_state.lua` / `h2t_save.lua` 均未分片保存） |
| `P-10` | **Tier-1** | `Personal.LastPickedTraitName` | `TraitId?` | `UpgradeChoiceLogic.lua` | 席位持久 | `AW` | 记录本席最近拾取的祝福（影响特定对白/条件检查） | **已覆盖**（`seat_state.lua:167`） |
| `R-01` | **Tier-1** | `CurrentRun.RunId`（H2T 单夜代数）, `Revision`, `ActiveBounty`, `IsDreamRun`, `DreamCleared`, `Cleared`, `BountyCleared`, `PlayedTrueEnding`, `UsedStoryReset`, `VictoryMessage`, `EndingRoomName`, `KilledByName`, `EasyModeLevel` | `ℕ`, `ℕ`, `BountyId?`, `bool`, `string?`, `ℕ` | `RunLogic.lua:447, 457, 496`, `SaveLogic.lua:22-47`, `DeathLoopLogic.lua:38, 108` | 单夜 Run | `AW` | 决定本夜规则模式（冥界/地表/混沌试炼/梦境/神明抗性）及结算分支 | **已覆盖**（权威 `CurrentRun` + `h2t_save.lua`） |
| `R-02` | **Tier-1** | `CurrentRun.RoomHistory`, `RoomsEntered`, `RoomCreations`, `BiomesReached`, `BiomeVisitOrder`, `EnteredBiomes`, `ClosedDoors`, `BlockedEncounters`, `Blacklist`, `DreamBiomePool`, `NumSubRoomsSpawned` | 房间历史序列与禁止/计数集合 | `RunLogic.lua:393-425`, `RoomLogic.lua:4373-4374` | 单夜 Run | `AW` | 驱动下一房间与遭遇的合法性筛选（`IsRoomEligible`/`IsEncounterEligible`）；`RunDepthCache`/`BiomeDepthCache` 可由 `RoomHistory` 推导归入 $\mathcal{D}$ | **已覆盖**（权威持有；`h2t_save.lua` 整表保存） |
| `R-03` | **Tier-1** | `CurrentRun.RewardStores`, `RewardPriorities`, `LootTypeHistory`, `LootBiomeRecord`, `BonusUnusedWeaponName`, `BannedEliteAttributes`, `ForceNextEncounterData` | 奖励池队列、稀有/权重状态、武器加成标记 | `RunLogic.lua:377, 398-399, 421, 458, 487, 502` | 单夜 Run | `AW` | 决定全夜房间奖励与精英词缀抽取序列（受 `W-13` RNG 驱动） | **已覆盖**（权威持有） |
| `R-04` | **Tier-1** | `CurrentRun.ShrineUpgrades`, `ShrineUpgradesDisabled`, `TemporaryMetaUpgrades`, `ActiveBiomeTimer`, `BiomeTime`, `BiomeTotalTimes`, `BiomeGameplayTimes`, `TotalTime`, `GameplayTime`, `BiomeTimeKeepsake`, `BlockTimerFlags` | 誓约生效表、计时器 `ℝ≥0` (s)、暂停原因集 | `RunLogic.lua:354-361, 371-373, 391, 488` | 单夜 Run | `AW` | 本夜誓约与限时计时器；`RunClear` 结算直接读取 `GameplayTime` | **已覆盖**（权威持有，`room.clear.time` 下发） |
| `R-05` | **Tier-1** | `CurrentRun` 本夜世界统计与共享事件记录：`EncounterDepth`, `EnemyKills`, `EncounterClearStats`, `SpawnRecord`, `UseRecord`, `BiomeUseRecord`, `ActivationRecord`, `ConsumableRecord`, `TriggerRecord`, `WellShopPurchases`, `SurfaceShopPurchases`, `ShadeMercsCollected`, `BiomeStateChangeCount`, `PoseidonDoubleRewardCount`, `RemainingClockworkGoals`, `BiomeHarvestPointsSeen`, `ToolElementsSpawned`, `BiomeBoonSkipCount`, `WorldUpgradesAdded` | 计数/集合表 | `RunLogic.lua:332-427`, `seat_state.lua:428-489` | 单夜 Run | `AW` | 影响本夜房间刷点上限、NPC 事件资格、任务与结算统计 | **已覆盖**（`seat_state.lua:428-489`） |
| `R-06` | **Tier-1** | 每席单夜状态 `RunSeat(p)`：`NumRerolls`, `NumTalentPoints`, `SpellCharge`, `PickedTraits`, `BannedTraits`, `ExpiredKeepsakes`, `BlockedKeepsakes`, `SurfacePenaltyCumulativeDamage`, `TotalDamageTaken`, `LifestealUses`, `HasMoneyShield`, `DeathDefianceDamageBoonEligible`, `BadgePurchased`, `RelationshipsAdvanced`, 本夜个人版 `TextLinesRecord/HubTextLinesRecord/TextLinesChoiceRecord/SpeechRecord/GiftRecord/ResourcesGained/ResourcesSpent` | 每席独立数值与记录表 | `RunLogic.lua:344-431, 489-493`, `src/hack/seat_fields.lua:47-56`, `seat_state.lua:391-420` | 单夜×席位 | `AW`（Hub 私聊经 `seatUplink`） | `seat_fields.lua` 已按席交换，但 **`NumRerolls` / `NumTalentPoints` / `SpellCharge` 尚未下发到客端 HUD 状态**！ | **部分缺失**（权威已隔离，协议未下发 `NumRerolls`/`SpellCharge`/`NumTalentPoints`） |
| `W-01` | **Tier-1** | `GameState.WorldUpgrades`, `WorldUpgradesAdded`, `WorldUpgradesRevealed` | `map<UpgradeId, true>` | `RunLogic.lua:276-279` | 世界持久 | `AW`（经 `CB` 购买） | 单调 `once` 合并；决定全队三岔路口建筑/配方/系统解锁与主线门槛 | **已覆盖**（`seat_state.lua:199-201`、`world_purchase.lua`） |
| `W-02` | **Tier-1** | `GameState.CookStatus`, `LastGhostAdminPurchase`, `CauldronWitchcraftCount` | `map<ObjId, {ItemName, TimeRemaining}>`, `UpgradeId?`, `ℕ` | `RunLogic.lua:201`, `GhostAdminLogic.lua:677` | 世界持久 | `AW`（`exclusive`/`sum`） | 坩埚炼制剩余格数随 `W-13` 世界时钟递减，完成后单次领取 | **已覆盖**（`seat_state.lua:204-206`、`hub_claim.lua`） |
| `W-03` | **Tier-1** | `GameState.Resources[k]`（$k \in \text{WORLD\_RESOURCES}$：`HadesSpearPoints`, `MixerMythic`, `MixerShadow`）及对应 `LifetimeResourcesGained/Spent`, `ResourcesInEscrow[k]` | `map<WorldResId, ℕ>` | `RunLogic.lua:228-231`, `PresentationBiomeI.lua:1156`, `PresentationBiomeQ.lua:2400-2422` | 世界持久 | `AW`（`sum`） | 剧情唯一钥匙/世界材料全队共享库存；从个人钱包表分片转发 | **已覆盖**（`seat_state.lua:42, 99`） |
| `W-04` | **Tier-1** | `GameState.WeaponsUnlocked[t]`（$t \in \text{TOOLS}$：镐/铲/钓竿/驱魔书 1-2 阶）与 `FamiliarsUnlocked` | `map<ToolId\|FamiliarId, true>` | `RunLogic.lua:145, 147`, `WeaponShopLogic.lua:515` | 世界持久 | `AW`（`once`） | 工具与魔宠解锁为世界共有，装备与升级归 `P-02`/`P-05` | **已覆盖**（`seat_state.lua:47-48, 101, 207`） |
| `W-07` | **Tier-1** | `GameState.ShrineUpgrades`, `ActiveShrineBounty`, `StoredActiveShrineBounty`, `BountiesCompleted`, `ShrineBountiesCompleted`, `PackagedBountyClears/Attempts/ClearRecordTime/ClearStreak/HighestClearStreak`, `RandomBountyClearStreak/HighestClearStreak`, `LastRandomBountyWeaponName/KeepsakeName` | `map<ShrineId, ℕ>`, `BountyId?`, 计数与记录表 | `RunLogic.lua:150, 265-272`, `ShrineLogic.lua`, `BountyLogic.lua:507-565` | 世界持久 | `AW`（祭坛租约 `MP-09`） | 誓约恐惧热力与混沌试炼规则全队统一；`SpentShrinePointsCache` 为派生量剔除 | **已覆盖**（`seat_state.lua:208-223`、`hub_claim.lua`） |
| `W-09` | **Tier-1** | `GameState.GardenPlots`, `ActiveLitter` | `map<PlotId, {SeedName, TicksRemaining, ReadyForHarvest}>`, `map<Id, true>` | `RunLogic.lua:200, 203`, `GardenLogic.lua:15-124`, `DeathLoopLogic.lua:635` | 世界持久 | `AW`（地块互斥） | 花园地块与营地杂物状态世界一份；`GardenLastSeedPlanted` 属个人 UI 偏好（见第 4 节） | **已覆盖**（`seat_state.lua:228, 245`） |
| `W-14` | **Tier-1** | `StoredGameState`（世界分区：`ShrineUpgrades`, `ActiveShrineBounty`） | `{ShrineUpgrades, ActiveShrineBounty}?` | `SaveLogic.lua:4`, `BountyLogic.lua:513-522` | 跨夜持久（试炼期） | `AW` | 混沌试炼（Packaged Bounty）开始时备份试炼前誓约，结束后由 `RestorePackagedBountyGameState` 还原 | **缺失**（`seat_state.lua` 与 `h2t_save.lua` 均未纳入！） |

### 2.3 域 C：剧情与叙事 DOF（Story & Narrative — **Tier-1 核心逻辑真值**，12 项）

> **叙事第一性原理**：剧情与对话的本质不是文本框与语音演出，而是**主线/私聊对话记录（`W-05/P-08`）、对话与选项引起的单调故事线状态转移（`W-06`）、命运之书任务状态机（`W-08`）、NPC 好感送礼进度（`P-07`）、历史夜与统计门槛（`W-10/W-11/W-12/W-15/W-16`）以及 Hub/闪回/梦境上下文（`M-09/R-07`）**。
> *注*：`src/gameplay/seat_state.lua` 已覆盖原版全部 **250 / 250** 个 `GameState.*` 写键；但遗漏了 `SaveLogic.lua:1-15` 顶层持久态（`W-13`/`W-14`/`W-15`/`P-09`），且含 14 个纯 UI 红点偏好键应剔除出 $\mathcal{S}$（见第 4 节与第 10 节 Q7）。

| ID | 因果权重 | 状态变量 | 数学域/类型/单位 | 原版/H2T 出处 (`File:Line`) | 生命周期 | 唯一写权 | 因果依赖与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|---|
| `W-05` | **Tier-1** | `GameState.TextLinesRecord[l]`, `TextLinesChoiceRecord[l]`（$l \in \text{MAINLINE}$） | `map<LineId, true>`, `map<LineId, ChoiceId>` | `RunLogic.lua:184, 187`, `NarrativeLogic.lua:356` | 世界持久 | `AW`（经 `CB` 投票） | 仅主线剧情句与主线选项为世界态（`once`）；私聊句归 `P-09` | **已覆盖**（`seat_state.lua:103, 174-175`、`mainline_choices.lua`） |
| `W-06` | **Tier-1** | `GameState.GamePhase`, `GamePhaseRunsRemaining`, `FatedStatus`, `StoryResetCount`, `ReachedTrueEnding`, `TyphonDefeatedWithStormStop`, `TyphonFakeDeathCount`, `Flags`（单调 `true` 集） | `ℕ`, `ℕ`, `enum`, `ℕ`, `bool`, `bool`, `ℕ`, `map<Flag, true>` | `RunLogic.lua:211, 306-309, 479`, `DeathLoopLogic.lua:141-148` | 世界持久 | `AW` | 决定全游戏月相/剧情推进/真结局/提丰止风/重置次数；全表扫描确认 `GameState.Flags.*` 原版零置 `false/nil` 写点 | **已覆盖**（`seat_state.lua:230-241`） |
| `W-08` | **Tier-1** | `GameState.QuestStatus`, `QuestsCompleted`, `QuestsViewed`, `QuestsUpdated` | `map<QuestId, "Unlocked"\|"CashedOut">`, `map<QuestId, true>` | `RunLogic.lua:261-264`, `QuestLogLogic.lua:222, 616` | 世界持久 | `AW`（`exclusive` 领奖） | 命运之书状态机；`CashedOut` 触发每席发奖一次，严禁重入 | **已覆盖**（`seat_state.lua:224-227`、`quest_log.lua`） |
| `W-10` | **Tier-1** | `GameState.RunHistory`（含精简后历史夜记录）, `WeaponHistory`, `LastUnderworldRunRecord`, `LastSurfaceRunRecord`, `LastDreamStartingBiome`, `LastDreamRunCleared`, `LastKilledByName`, `CauseOfDeath`, `CauseOfDeathDisplay`, `ConsecutiveClears`, `ConsecutiveClearsRecord`, `TimesCleared`, `TimesClearedWeapon`, `WeaponRecordsClearTime`, `WeaponRecordsShrinePoints`, `RecordClearedShrineThreshold`, `RecordLastClearedShrineReward`, `ClearedWith*`（6 张并集表） | 历史数组与统计映射 | `RunLogic.lua:143, 149, 256-260, 290-291`, `SaveLogic.lua:17-67, 142-205` | 世界持久 | `AW`（`EndRun` 追加） | 全部 16 个 `GameState.*Cache`（`ClearedRunsCache`、`RoomsEntered`、`RoomCountCache` 等）均由 `RunHistory` 确定性重算，归入 $\mathcal{D}$ | **已覆盖**（`seat_state.lua:285-317, 365-380`） |
| `W-11` | **Tier-1** | `GameState` 世界累计统计集：`EnemyKills`, `EnemyEliteAttributeKills`, `TotalRequiredEnemyKills`, `WeaponKills`, `SpawnRecord`, `WeaponsFiredRecord`, `ProjectileRecord`, `Damage*Record`（5 表）, `HealthRecord`, `ActualHealthRecord`, `LastBossHealthBarRecord`, `LastBossDifficultyRecord`, `UseRecord`, `LootPickups`, `TraitsTaken/Seen/Sold/Uses`, `LifetimeTraitStats`, `LifetimeWeaponStats`, `FishCaught`, `ExorcisedNames`, 采集/钓鱼/驱魔成功失败计数（17 键）, `BiomeVisits`, `BiomeMapRecord`, `BiomeStateRecord`, `NextBiomeStateName`, `NemesisTake*Record`, `NemesisBetWinnings`, `NPCShopItemStolenRecord`, `ErisCurseRewardTaken`, `NightmaresOccurred`, `SurfaceShopPurchases`, `PolymorphRecord`, `TriggerRecord`, `SpellSummons`, `FieldsRewardFindersActivated`, `OlympianFinalBattleAssists`, `LastRemembranceCompletedRunCount`, `FrogPetRunCount`, `UnlockedMusicPlayerSongs`, `MusicPlayerSongName/Playlist` | 计数/集合/状态表 | `RunLogic.lua:152-299` | 世界持久 | `AW`（按 `sum`/`union`/`exclusive` 归约） | 被大量 `GameStateRequirements`（任务/剧情/解锁条件）读取，缺一不可 | **已覆盖**（`seat_state.lua:242-362`） |
| `W-12` | **Tier-1** | `GameState.EasyModeLevel`, `NextRunSeed`, `LocationName`, `TotalTime`, `GameplayTime`, `IllegalConversationModification`, `Patched*`（10 个版本迁移标记） | `ℕ`, `int32?`, `string`, `ℝ≥0` (s), `bool` | `RunLogic.lua:141-142, 301`, `DeathLoopLogic.lua:59-64`, `PatchLogic.lua` | 世界持久 | `AW` | 神明模式抗性公式依赖 `EasyModeLevel`；`NextRunSeed` 决定下一夜 RNG | **已覆盖**（`seat_state.lua:271-289`） |
| `W-15` | **Tier-1** | `CodexStatus.Enabled`（及历史已解锁图鉴持久化位 `CodexStatus[ch][entry][idx].Unlocked`） | `bool`, `map<...>` | `SaveLogic.lua:9`, `CodexLogic.lua:9-40` | 世界持久 | `AW` | 图鉴系统是否启用（`CodexStatus.SelectedChapterName`/`SelectedEntryNames` 属纯本地 UI 光标，剔除出 $\mathcal{S}$） | **缺失**（`h2t_save.lua` 未存 `CodexStatus`） |
| `W-16` | **Tier-1** | 世界叙事轮换队列：`PlayedRandomRunIntroData`, `PlayedRunOutros`, `RemainingRunOutros`, `PlayedGhostEavesdroppers`, `RemainingGhostEavesdroppers`, `PlayedRunClearMessages`, `RemainingRunClearMessages`, `PlayedQuestInterstitials`, `ReturnedRandomEligibleSourceNames` | 集合与有序队列 | `RunLogic.lua:212-221` | 世界持久 | `AW` | 控制去重与顺序抽取（非纯视觉，改变可选内容集合） | **已覆盖**（`seat_state.lua:354-362`） |
| `P-07` | **Tier-1** | `Personal.GiftRecord`, `GiftTextLinesOrderRecord`, `GiftResourceRecord`, `SpecialInteractRecord`, `NPCInteractions` | 好感度/送礼计数与顺序记录 | `RunLogic.lua:155, 159, 195-197`, `GiftLogic.lua` | 席位持久 | `SL(p)`（私礼）/ `AW`（主线礼全席同写） | 每席独立 NPC 好感与送礼进程；主线送礼层由 `team_gift.lua` 同步写全席 | **已覆盖**（`seat_state.lua:169-172, 181-182`） |
| `P-08` | **Tier-1** | `Personal.TextLinesRecord[l]`, `TextLinesChoiceRecord[l]`（$l \notin \text{MAINLINE}$）, `SpeechRecord`, `SpeechRecordContexts`, `PlayedRandomLines`, `LastPlayedRandomLines`, `PlayedRandomTextLines` | 私聊与语音去重记录 | `RunLogic.lua:180-187, 193, 274`, `NarrativeLogic.lua` | 席位持久 | `SL(p)` → `AW` `seatUplink` | 私聊各自独立进行，防止重复触发同一段对白/语音 | **已覆盖**（`seat_state.lua:174-180`、`talk_local.lua`） |
| `M-09` | **Tier-1** | Hub 上下文标识（仅当处于三岔路口时有效）：`CurrentHubRoom.Name`（`nil \| "Hub_Main" \| "Hub_PreRun"`）, `PreviousDeathAreaRoom.Name`, `SessionState.InFlashback`, `SessionState.InDreamSequence` | `HubMapId?`, `HubMapId?`, `bool`, `bool` | `SaveLogic.lua:8`, `DeathLoopLogic.lua:268-397`, `hub_local.lua:697-701` | 跨 Hub 房间 | `AW`（Hub 模式同步） | **唯一区分“死亡血池复活 `StartDeathLoop` (`CurrentHubRoom == nil`)”与“断线重连/门切换 `resume` (`CurrentHubRoom ~= nil`)”的独立自由度**！ | **已覆盖**（`hub_mode.lua` + `hub_local.lua:700`；`h2t_save.lua:94-101`） |
| `R-07` | **Tier-1** | 每席 Hub 内换图/状态记忆：`CurrentRun.MapStates`（仅 Hub 同夜重返重放）、`NextHeroStartPoint`, `NextHeroEndPoint`, `StoredHeroLocation`, `StoredHeroAngle` | `map<MapName, ObjStateMap>`, `ObjId?`, `(x,y)?`, `deg?` | `RunLogic.lua:333`, `DeathLoopLogic.lua:293-294`, `seat_state.lua:411-420` | 单夜×席位（Hub） | `SL(p)`（Hub 本地） | 仅三岔路口内 `Hub_Main ↔ Hub_PreRun` 重返时恢复已破坏/已送礼/已对话本地地图状态与进出点位 | **已覆盖**（`seat_state.lua:411-420`、`hub_local.lua`） |

### 2.4 域 D：空间运动学 DOF（Spatial / Kinematic — **Tier-2 视觉主导 / 弱耦合**，6 项）

> **因果降级声明（Tier-2 弱耦合原则）**：人物与实体的空间坐标 `(x, y, z)`、朝向 `angle`、瞬态运动模式与蓄力瞬态**主要影响视觉呈现，而非战斗核心逻辑真值**（速度 `(vx, vy)` 更是纯派生量 $\mathcal{D}$，根本不在 $\mathcal{S}$ 内）。
> - 在战斗中，人物位姿 `H-01` 仅作为怪物仇恨/距离判定/命中范围的**松耦合空间参考**；
> - 席位 $p$ 拥有本席 `H-01` 的独占写权 `SL(p)`，权威端**绝不因像素误差反向拉扯玩家**，仅在切房/Boss 转阶段/复活时通过递增 `H-02 tpEpoch` 原子重定位。

| ID | 因果权重 | 状态变量 | 数学域/类型/单位 | 原版/H2T 出处 (`File:Line`) | 生命周期 | 唯一写权 | 因果依赖与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|---|
| `H-01` | **Tier-2** | `hero(p).pose = (x, y, z, angle)` | `ℝ³ × [0, 360)` (px, px, px, deg) | `GetLocation`, `GetZLocation`, `GetAngle` (`RoomLogic.lua`, `CombatLogic.lua:3283`) | 房间内实时 | **`SL(p)`**（权威在合法可行域边界内采信；`tpEpoch` 变更时重置） | 本席实时运动学真值；权威端用于碰撞/受击/怪物仇恨与转发给其他席位；**无 `vx/vy`**（属派生量 $\mathcal{D}$） | **错误！**（当前为权威虚拟手柄计算+客端 `own_seat.lua` 拉扯对账，且缺 `z` 轴！） |
| `H-02` | **Tier-2** | `hero(p).tpEpoch`（与权威强传目标坐标 `(tpX, tpY, tpAngle)`） | `ℕ` + `(ℝ, ℝ, deg)` | `Teleport` (`RoomLogic.lua`, `PresentationBiomeI.lua:826, 862`), `world_view.lua:212-292` | 单房内单调 | **`AW`** | 仅在进房出生、剧情/Boss 转阶段强传、复活回位时递增；客端见到新 `tpEpoch` 才原子瞬移并丢弃旧运动帧 | **已覆盖（雏形）**（`e.tp` 存在，但仍混在常规 `reconcile` 拉扯逻辑内） |
| `H-03` | **Tier-2** | `hero(p).locomotionState`（瞬态运动模式：`idle \| move \| dash \| sprint \| air \| channel` + `dashInvulnUntil` / `sprintStartTime`） | 枚举 + `ℝ≥0` (s) | `WeaponLogic.lua:88-350` (`WeaponBlink`, `WeaponSprint`, `SessionMapState.SprintActive/StartTime`) | 帧级瞬态 | `SL(p)` 声明 + `AW` 校验冷却/消耗 | 决定冲刺穿怪/无敌帧窗口、奔跑祝福持续触发（`CheckSprintBoons`）、引导减速；**非动画名，乃物理/判定模式** | **缺失**（旧模型依赖权威虚拟手柄重跑冲刺/奔跑，延迟与失步严重） |
| `H-16` | **Tier-2** | `hero(p).weaponChargeState`（当前各武器 Ω 蓄力阶段 `MapState.WeaponCharge[w]`、火炬完美时机窗、黑衣导弹锁敌集合 `TargetedEnemies`） | `map<WeaponId, ℕ>`, `set<UnitId>` | `RoomLogic.lua:343`, `WeaponLogic.lua:2013, 2028-2039, 2563` | 帧级瞬态 | `SL(p)` 驱动蓄力起止 → `AW` 判定阶段与耗蓝 | 决定松手时触发普通招式还是 Ω 强化招式及对应耗蓝（详见第 5 节） | **部分覆盖**（仅 `act.ph = "charge"`，无阶段数与锁敌目标集） |
| `E-02` | **Tier-2** | `enemy(k).pose = (x, y, z, angle)` 与 `tpEpoch` | `ℝ³ × [0, 360) × ℕ` | `GetLocation`, `GetZLocation`, `GetAngle`, `EnemyAILogic.lua:1203, 2962, 5231` | 单实体实时 | `AE` | 权威物理引擎积分结果（**已自然包含所有击退/拉扯/击飞 `ApplyForce`/`ApplyUpwardForce`**，见下证明）；`tpEpoch` 消除瞬移插值拖影 | **部分覆盖**（缺 `z` 轴高度，击飞/跳跃如赫卡忒/海神击飞无垂直坐标） |
| `O-02` | **Tier-2** | `obj(k).pose = (x, y, z)` 与 `tpEpoch` | `ℝ³ × ℕ` | `GetLocation`, `SpawnObstacle`, `world_view.lua:1071-1073` | 单房 Room | `AW` | 动态掉落物位置（含弹跳落点）；原生静态物体以地图 ID 为准 | **已覆盖（缺 `z`）** |

### 2.5 域 E：多人协调与确定性基座 DOF（Multiplayer Coordination & Clock — **Tier-1 协议真值**，11 项）

> 所有多人专属协调状态严格收敛于 `src/gameplay/mp_api.lua`（接口二，D136），连同驱动全系统自治演进的全局 RNG 种子与单调时钟 `W-13`，构成多人共识与确定性基座。

| ID | 因果权重 | 状态变量 | 数学域/类型/单位 | 原版/H2T 出处 (`File:Line`) | 生命周期 | 唯一写权 | 因果依赖与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|---|
| `MP-01` | **Tier-1** | `mp.roster`（席位表 `1..maxPlayers`：`{seat, playerName, online, presenceState("ok"\|"suspect"\|"offline"), connectionGeneration, joinedAt}`）与 `mp.queued`（夜间排队未入席身份） | 数组 + 队列 | `src/protocol/session.lua`, `presence.lua`, `server.lua:260-308` | 会话 Session | `AW` | 席位绑定与断线重连代数；决定在线席集合、难度缩放人数与全灭判定（D084：掉线未倒地席不触发团灭） | **已覆盖**（但 `snap2` 仅下发 `names`，未下发每席 `online`/`presence` 显式状态） |
| `MP-02` | **Tier-1** | `mp.roomBarrier`（进房加载屏障：`{inst, phase("waiting"\|"running"), readySeats, deadline}`） | 状态机 | `src/authority/room_sync.lua`, `src/hack/room_sync_hook.lua` | 单房进场 | `CB` | 阻塞 `SetupPreActivatedEnemies` 直至全部在线席完成 `LoadMap`（含正确 `Flipped` 与 `.pkg` 预加载）并上报 `roomReady` | **已覆盖**（`snap2.room.sync`, `wait`） |
| `MP-03` | **Tier-1** | `mp.exitVote`（过门共识投票：`{id, doorId, toRoom, rewardPreview, initiator, deadline, votes[p], result}`） | 共识状态机 | `src/authority/exit_vote.lua`, `messages.lua:326-329` | 单次投票 | `CB` | 统一全队过门时机，共识通过后触发 `LeaveRoom` | **已覆盖**（`snap2.room.exit`） |
| `MP-04` | **Tier-1** | `mp.sharedDialogue`（主线共享对话与选项投票：`{id, name, initiator, lineIndex, speaker, textKey, choices, waitKind, vote{votes[p], deadline, res}, autoAdvance}`）与 `mp.gatherBarrier`（主线集合状态 `wait[p]`） | 状态机 | `src/authority/dialogue.lua`, `messages.lua:495-533` | 单次共享对话 | `CB` | 仅主线对话走权威共享推进与选项投票；非主线私聊完全在本地运行并经 `seatUplink` 回写 `P-08` | **已覆盖**（`snap2.room.dlg`, `gat`） |
| `MP-05` | **Tier-1** | `mp.cutsceneBarrier`（全局锁定过场屏障：`{id, kind, states[p]("watching"\|"done"\|"skipped"), leftSec, cue{op, tbl, key, idx, flags...}}`） | 屏障状态机 | `src/authority/cutscene.lua`, `src/client/cutscene_play.lua`, `messages.lua:298-317` | 单次过场 | `CB` | 权威不跑视觉演出，发布最小不可约 `cue` 描述符，客端各自按原版演出并回报 `done`/`skip` | **已覆盖**（`snap2.room.cut`） |
| `MP-06` | **Tier-1** | `mp.runClearBarrier`（通关/结算屏幕屏障：`{id, kind, clearTime, shrinePoints, msgKey, closed[p], leftSec}`）与 `mp.storyScene`（闪回 `fb{by, form, ph}` / 制作人员表 `cr{ph, el, dur}`） | 屏障 + 场景态 | `src/authority/run_clear.lua`, `hack/flashback.lua`, `hack/credits.lua`, `messages.lua:292-295, 321-324` | 单次结算/过场 | `CB` / `AW` | 同步多人结算关闭倒计时与主线闪回/片尾阶段 | **已覆盖**（`snap2.room.clear`, `fb`, `cr`） |
| `MP-07` | **Tier-1** | `mp.boonOffers(p)`（每席独立祝福/升级待选池：`{opportunity("room/reward/round"), lootName, stackUpgrade, options[{name, rarity, level, replaces}]}`）与 `mp.lastGrant(p)`（最近确认序号） | 每席对象 | `src/gameplay/boon.lua`, `src/gameplay/shares.lua`, `messages.lua:347-350` | 单次选祝福 | `AW`（仅向席位 $p$ 下发） | 每席独立份额与幂等机会令牌 `opportunity`，彻底避免重复领奖或抢占他人祝福 | **已覆盖**（`snap2.own.boon`, `gr`） |
| `MP-08` | **Tier-1** | `mp.hubMode`（`"local" \| "sync"`）、`mp.hubStateVersion`（跨席 Hub 流版本号与内容摘要 `digest`）、`mp.hubMapLoad`（权威加载代数）、`mp.hubPresence(p)`（各席在 Hub 内的地图名与 `(x, y, angle)`） | 枚举 + `ℕ` + `hash` + 映射 | `src/authority/hub_stream.lua`, `src/hack/hub_mode.lua`, `src/client/hub_local.lua` | Hub 期 | `AW`（位置由 `SL(p)` 上报） | D068 三岔路口本地自由模式的状态版本号与同伴可见位置同步 | **已覆盖**（`room.mode`, `ld`, `hubCommit`, `hubPeers`） |
| `MP-09` | **Tier-1** | `mp.hubLeasesAndBuys`：① 誓约祭坛独占写租约 `shrineLease = {holderSeat?, expiresAt}`；② 世界坩埚共同购买确认态 `worldBuy = {id, item, initiator, confirms[p], status}`；③ 出发合流请求 `hubDepart = {kind("escape"\|"dream"), doorId, map, initiator, ready[p]}` | 租约 + 共识态 | `src/hack/hub_claim.lua`, `src/hack/world_purchase.lua`, `src/hack/hub_mode.lua` | Hub 单次互斥/购买 | `CB` | 防止多人并发写不可交换世界键（`ShrineUpgrades`、坩埚世界购买、出发开夜）；注意 `room.buy` 尚未进入 `messages.lua` 白名单（D135 已记录） | **部分缺失**（`world_purchase.lua` 存在，但 `snap2.room` 缺 `buy` 显式状态字段） |
| `MP-10` | **Tier-1** | `mp.stateEpoch` / `mp.tick`（权威全局单调状态序号） | `ℕ+` | `src/authority/server.lua:756` | 会话单调 | `AW` | 全局因果偏序与增量/快照基线对齐（**注意**：不含任何输入序列号 `ack`） | **已覆盖**（但当前与输入 `ack[seat]` 耦合，须剥离 `ack`） |
| `W-13` | **Tier-1** | `NextSeeds`（全量表 `NextSeeds[rngId]`）与世界逻辑单调时钟 `(_worldTime, _worldTimeUnmodified)` | `map<ℕ, int32>`, `ℝ≥0 × ℝ≥0` (s) | `SaveLogic.lua:10-11, 14`, `RandomLogic.lua:48-97` | 世界/会话持久 | `AW` | `NextSeeds[1]` 决定下一次 `LoadMap` 的 `RandomInit()`；`h2t_save.lua:195` 仅存 `NextSeeds[1]`，未存其他 `rngId` 与 `_worldTime` | **部分缺失**（`h2t_save.lua:103-106` 仅存 `NextSeeds[1]`） |

### 2.6 域 F：Debug / 诊断与测试前置 DOF（Debug & Diagnostic — **Tier-D 正交隔离域**，6 项）

> **显式入表与零污染隔离律**：Debug、测试夹具、房间存档直入、无头运行模式、回退遥测与故障注入**同样是系统的真实状态自由度**，严禁藏在散落的隐式全局变量或魔法开关里。本规格将其全部显式收束为正交子空间 $\mathcal{S}_{\text{debug}}$（`DBG-01..DBG-06`），并强制满足生产隔离不变式：
> $$\frac{\partial T_{\text{prod}}}{\partial \mathcal{S}_{\text{debug}}} \equiv 0 \qquad (\text{诊断/探针/日志/无头开关绝不篡改任何域 A–E 的玩法状态转移})$$

| ID | 因果权重 | 状态变量 | 数学域/类型/单位 | 原版/H2T 出处 (`File:Line`) | 生命周期 | 唯一写权 | 因果依赖与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|---|
| `DBG-01` | **Tier-D** | `debug.runMode`（`prod / headless_sim / replay / diag`）及无头泵开关（`headlessAudioStub`, `headlessUpdatePump`, `authorityPresentation`） | 枚举 + `bool×3` | `src/config.lua:1331, 1341, 1347, 1352` | 进程/会话 | 诊断控制器 | 仅控制是否启用无头零视觉内核、音频桩或诊断面板，严禁改变生产转移算子 $T_{\text{prod}}$ 语义 | **散落于隐式开关**（须收束入显式正交域 $\mathcal{S}_{\text{debug}}$） |
| `DBG-02` | **Tier-D** | `debug.seedAndClockOverride`（测试确定性种子注入与离线单步时钟步长 `stepDt` 覆盖） | `{seed?: int32, manualStep?: bool, fixedDt?: ℝ+}` | `src/config.lua:1429-1431`, `src/hack/h2t_save.lua:19-26` | 单次测试 | 诊断控制器 | 用于离线/无头确定性回归测试复现轨迹；生产模式恒为 `nil` | **部分存在**（`serverStepDt*` 存在，缺显式离线步进模式字段） |
| `DBG-03` | **Tier-D** | `debug.checkpointFixture`（房间存档直入 / 测试检查点注入夹具态：`{saveDir, roomOverride, isolatedFromSavedGames: true}`） | 结构化夹具对象 | `src/hack/h2t_save.lua:19-26, 45-58` | 测试启动期 | 诊断控制器 | 支持 D135 房间存档直入与任意时刻重建验证（定理 1.4a）；`Part.pathAllowed` 硬禁止写入用户真实 `Saved Games` | **已具备基础**（`h2t_save.lua:52-58` 路径红线已存在，需纳入统一 `DBG` 域） |
| `DBG-04` | **Tier-D** | `debug.fallbackTelemetry`（显式命名回退计数桶与近期记录 `Fallback.global()`：`{total, byName, recent}`） | 计数映射 + 环形缓冲 | `src/gameplay/mp_api.lua:39-90`, `src/config.lua:594, 1440` | 会话期 | 只增遥测 | D136 强制任何降级/回退显式记账，严禁静默吞错；对生产玩法逻辑零反向影响 | **已覆盖**（`mp_api.lua:82-90`） |
| `DBG-05` | **Tier-D** | `debug.ringLogAndStatusPanel`（权威环形日志 `ringLogCapacity`、只读 HTTP 状态面板 `webEnabled/webBind/webPort`、客端 `diagnostics` 状态快照） | 环形缓冲 + 只读面板态 | `src/config.lua:459, 1325-1331, 1424` | 会话期 | 只读观测 | 供运维、AI 诊断与自动化断言读取状态快照；纯只读观测，零状态写权 | **已覆盖**（`src/config.lua:1325-1331`） |
| `DBG-06` | **Tier-D** | `debug.faultInjection`（测试用断线/丢包/乱序/超时故障注入策略：`{dropRate, reorder, forceDisconnectAtTick}`） | 可选测试故障表 | 测试夹具（生产恒 `nil`） | 单次测试 | 诊断控制器 | 专门复现并验证 `BinWire` 乱序、断线重连重建（场景 3）与零视觉超时保护；与生产域 A–E 严格正交 | **待规范化入表** |

### 2.7 场景—活跃 DOF 矩阵（Scene-to-Active-DOF Matrix）

不同游戏场景关心的核心自由度完全不同。下表显式划定 **8 大核心场景**中哪些 DOF 处于**活跃演化态（$\partial q/\partial t \neq 0$）**、哪些是**Tier-2 弱耦合运动学**、哪些退化为**冻结常数（$\partial q/\partial t \equiv 0$）**——直接指导代码按场景域解耦，避免在非战斗场景牵扯战斗逻辑、或在战斗场景被剧情/像素坐标绑架：

| 场景 | 核心活跃 DOF（Tier-1 Active，$\partial q/\partial t \neq 0$） | 弱耦合 / 视觉主导 DOF（Tier-2） | 冻结常数 / 空集 DOF（$\partial q/\partial t \equiv 0$） | 该场景最本质的状态转移方程 |
|---|---|---|---|---|
| **1. 三岔路口 Hub（`Hub_Main`）** | **域 B（局外构建）**：`W-01/02/03/04/09`, `P-01/03/05/06`<br>**域 C（剧情叙事）**：`W-05/06/08/15/16`, `P-07/08`, `M-09`, `R-07`<br>**域 E**：`MP-01/04/08/09`, `W-13` | `H-01`, `H-02`, `MP-08.hubPresence`（仅用于让同伴看见彼此走动） | **整个域 A 战斗核心**（`E-*`, `PR-*`, `M-04/05/07/08/10`, `H-04..H-08/H-11..H-15` 恒定/空集） | 局外设施建设、坩埚/花园推进、送礼与私聊/主线对话驱动 `W-01..09`/`P-01..08` 跃迁 |
| **2. 备战区（`Hub_PreRun`）** | **域 B（出征配装）**：`P-02`(武器/形态), `P-03`(信物), `P-04`(阿卡纳), `P-05`(魔宠), `W-07`(誓约热力), `W-14`/`P-09`(混沌试炼备份), `H-09`<br>**域 E**：`MP-08`, `MP-09`(祭坛租约与出发合流 `hubDepart`) | `H-01`, `H-02`（走近武器台/祭坛/出发门触发边界） | 战斗怪物 `E-*`、弹体 `PR-*`、故事主线大部分 `W-05/06` 冻结 | 锁定各席出征配置 `(P-02..P-05, W-07)` → 出发合流生成新 `R-01..R-06` 与首房 `M-01..M-03` |
| **3. 普通战斗房（`Combat`）** | **域 A（战斗核心）**：**`E-03`(怪血/甲/盾/活)、`H-04..H-08`(人血/蓝/甲/死里逃生/倒地)、`E-05/E-06/H-11`(Debuff/Buff/雷击)、`E-04/H-12`(无敌标志)、`M-02/03/04/05/06/07`(镜像/遭遇波次/清房/开门/时停)、`PR-01..03`、`O-01/03/04`**<br>**域 E**：`MP-02`(进房屏障), `MP-03`(过门投票), `W-13` | `H-01/02/03/16`, `E-02`, `O-02`（**人物/怪物位置朝向为弱耦合参考，绝不反向拉扯**） | **整个域 C 剧情叙事**（`W-05/06/08`, `P-07/08` 冻结）；**域 B 局外构建**冻结（仅只读 `H-09/H-10` 参与伤害公式） | $\Delta(\text{怪血}, \text{人血}, \text{Debuff}, \text{波次}) = T_{\text{combat}}(\mathcal{S}_{\text{combat}}, \mathcal{B}_{\text{atk}}, \Delta t; \mathcal{S}_{\text{build}})$ |
| **4. Boss 战与转阶段（`Boss / Phase`）** | 同场景 3，外加：**`E-08`(Boss 阶段/转阶段标志)、`M-04.GroupHealth/ChronosTransition`、`M-07`(克洛诺斯时停与忽略表)、`M-08`(ArenaZone 竞技场切换)、`M-10`(P3 无限死里逃生)、`W-06`(提丰假死/止风/真结局位)** | `H-01/02/03/16`, `E-02`（转阶段由权威递增 `H-02`/`E-02 tpEpoch` 原子换场） | 局外设施与私聊冻结；仅在 Boss 开场/击杀原子边界触发对应 `W-05`/`W-10`/`W-11` | 血量达阈值 $\implies$ 原子推进 `E-08` + 清场 `E-*/PR-*` + `H-02`/`M-08` 换区（零 4–15s 视觉等待） |
| **5. 祝福 / 商店 / 采集交互（`Boon / Shop`）** | **域 B（局内构建跃迁）**：`H-10`(祝福/锤子实例)、`H-14`(月神咒术)、`P-01`(金币扣减)、`R-03`(奖励池)、`R-06`(重随骰子/天赋点)、`P-10`(最近祝福)<br>**域 A**：`O-03/O-04`(掉落/商品状态与份额)、`H-04/05/07`(血泉/买血上限)<br>**域 E**：`MP-07`(每席独立祝福池 `boonOffers`) | `H-01`（走近触发 `E_INTERACT`，选单期间位置无关） | 怪物 `E-*` 与弹体 `PR-*` 为空集；剧情主线冻结 | `E_BOON_CHOOSE` / `E_INTERACT` $\implies$ 原子更新 `(H-10, P-01, R-06, O-03/04, MP-07)` |
| **6. 共享主线与私聊对话（`Dialogue`）** | **域 C（剧情跃迁核心）**：共享主线修改 `W-05`(主线对话/选项记录)、`W-06`(故事线标记)、`W-01/W-08`(对话解锁建筑/任务)；私聊仅修改本席 `P-07/P-08`(好感/私聊去重)<br>**域 E**：`MP-04`(共享对话进度与选项投票) | 基本冻结（角色站位不影响对话逻辑转移） | **整个域 A 战斗核心**（`E-*`, `PR-*`, `H-04..H-08` 完全冻结/空集） | `E_TALK(choice)` $\implies$ 原子推进 `MP-04` 与故事线 `W-05/W-06`（或私聊 `P-07/P-08`） |
| **7. 死亡回归与血池复活（`Death & Respawn`）** | **域 A → 域 C 跨夜边界转移**：`H-08: alive/downed → dead_hub`、`H-04/05 → 满`、`P-01 Money/RunResource → 0`、`W-06 GamePhaseRunsRemaining -= 1`、`W-10 RunHistory` 追加、`M-02 → false`、**`M-09: nil → "Hub_Main"`**、`H-17 → ∅`、`MP-08 hubMode → "local"` | `H-02 tpEpoch += 1` 重置到血池出口点 | 战斗实体 `E-*/PR-*/O-*` 全部清空销毁 | 全灭边界 $\implies$ 原子结算单夜并复位至 Hub 可控态（零 `DeathPresentation` / `ReattachCameraOnInput` 阻塞） |
| **8. 闪回、记忆与真结局（`Flashback & Ending`）** | **域 C**：`M-09(InFlashback/InDreamSequence)`、`W-05/W-06(ReachedTrueEnding)`、`W-10/W-16`、`R-01(Cleared/VictoryMessage)`<br>**域 E**：`MP-06(runClearBarrier, storyScene)` | 仅闪回可控步的 `H-01`（纯演出播片期位置无关） | 常规战斗遭遇 `M-04/E-*/PR-*` 冻结为空 | 原子提交 `W-06/R-01/W-10` 并切回 `Hub_Main`（剥离 43s 插画 / 67s 记忆 / 数分钟片尾字幕等待） |
---

## 第 3 节：闭源 C++ 引擎隐态（Hidden Engine DOFs）穷举与边界证明

原版《黑帝斯 2》为闭源 C++ 引擎，Lua 层无法直接读写引擎内部对象内存。若假装这些隐态不存在，两端必然产生不可解释的撕裂。下表对全部 **9 类 C++ 隐态**逐一给出独立性判定、单端封闭边界与必须显式投影的跨端耦合点：

| 编号 | 闭源 C++ 引擎隐态 | 是否为独立自由度？ | 在“客户端主位运动 + 语义事件 + 权威战斗”下的封闭归属 | 必须显式投影到 $\mathcal{S}$ 或 $\mathcal{E}$ 的跨端耦合点（否则必撕裂） |
|---|---|---|---|---|
| **C-01** | **2D/2.5D 物理积分器与碰撞多边形**（单位当前速度向量、摩擦力 `Grip`、`ApplyForce` 冲量衰减、重力与 Z 轴弹道、`StopsUnits`/`CollideWithUnits`、`FlipMapThings` 水平镜像变换、`CameraWalls`） | **是**（动力学动量与几何变换是独立物理自由度） | • **怪物/NPC/陷阱/掉落物物理**：100% 封闭在**权威端 C++ 引擎**；<br>• **席位 $p$ 英雄常规移动物理**：100% 封闭在**客户端 $p$ 本地 C++ 引擎**。 | 1. **`M-02` `CurrentRoom.Flipped`**：必须在 `LoadMap` 前同步到所有客户端，否则两端碰撞多边形左右镜像，产生 50% 空气墙；<br>2. **`H-01` `(x,y,z,angle)`**：客户端向权威上报位姿供权威体同步（权威用 `Teleport`/位置写入跟随，不再跑一套独立输入物理积分）；<br>3. **`H-12` `PhasingFlags`/`ImmuneToForceFlags`** 与 **`M-08` `ArenaZone`**：影响穿怪碰撞与合法墙体边界；<br>4. **外力击退玩家 $\mathcal{E}_{\text{impulse}}$**（如敌方强击退/海神波/抓取）与 **`H-02` `tpEpoch`**（强传）：权威显式通知客户端施加同参数 `ApplyForce` 或瞬移。 |
| **C-02** | **引擎 PRNG 内部状态**（`Randoms[rngId]` 梅森旋转/内部状态寄存器，由 `RandomLogic.lua:17, 60` `randomseed(NextSeeds[rngId], rngId)` 驱动） | **是**（随机序列状态是独立自由度） | **100% 封闭在权威端**（房内所有刷怪、暴击、闪避、祝福选项、下房选择、概率掉落均只在权威端抽取；客户端 `guest_gate.lua` 禁止一切本地玩法随机）。 | 仅持久化跨重启边界需保存 **`W-13` `NextSeeds`**（与 `W-12` `NextRunSeed`）；局内客户端**不需要**同步 C++ PRNG 内部寄存器，因为随机结果已完全物化为权威发布的 $\mathcal{S}$。 |
| **C-03** | **C++ 武器状态机与对象池**（`GunWeapon::POOL` `0x550A80`、`BlinkWeapon::POOL` `0x5509C0`、`RamWeapon::POOL` `0x550B40` 内的当前连段步、冷却剩余计时、蓄力阶段计时器、完美蓄力窗、弹夹计数、控制交换栈 `SwapWeapon`） | **是**（连段相位、冷却计时、蓄力计时均为历史依赖自由度） | • **本席英雄武器执行与手感反馈**：封闭在**客户端 $p$ 本地原版引擎**（彻底释放键鼠/手柄原生手感，零网络 RTT 输入延迟）；<br>• **伤害/弹体/法力/弹药合法性与命中仲裁**：由权威端收到语义出招事件 $\mathcal{E}_{\text{attack}}$ 后执行（见第 5 节）。 | 1. **`H-09` `Weapons`/`Aspect`** 与 **`H-10` `Traits`**（含修改攻速/蓄力时间/连段/法阵形态的祝福）：权威同步至客户端以重建一致的本地武器属性；<br>2. **语义出招事件 $\mathcal{E}_{\text{attack}}$**（`weaponName`, `stage`, `isPerfectCharge`, `origin`, `aimAngle`, `targetIds`）：客户端在原版 `OnWeaponCharging`/`OnWeaponFired`/`OnWeaponChargeCanceled`/`OnRamWeaponComplete` 触发时上报权威；<br>3. **`H-05` `Mana`**、**`H-13` `Ammo`**、**`H-14` `SpellCharge`**：权威裁定真实消耗与回复并下发，客户端同步对齐。 |
| **C-04** | **C++ 弹体运动积分器**（直线、抛物线、追踪转向角速度 `AutoLock`/`Homing`、环绕轨道半径角速度、回旋折返、激光射线碰撞） | **是**（瞬时位置、速度、生命周期计时器） | • **全部敌方/Boss/陷阱弹体与持续场（`PR-*`）**：封闭在**权威端**积分碰撞；<br>• **本席纯视觉瞬时出招弹体**：客户端本地即时预测，命中伤害一律以权威为准。 | 1. 对 `PR-*` 实体弹体，权威在快照中持续同步 **`PR-02` 实时位置/角度/参数** 与 **`PR-03` `armed`/`attachedToKey`**，客户端木偶弹体只做无伤可视化投影（`guest_gate.lua:1271` 屏蔽本地回调）；<br>2. 必须使用 `GetLocation({ Id = pid, IsProjectile = true })` 与 `ProjectileExists`（`world_view.lua:98-119`，原版 `GetLocation` 不带 `IsProjectile` 对弹体返回空表）。 |
| **C-05** | **Root Motion / 动画驱动位移与冲刺曲线**（某些攻击自带前冲位移、冲刺 `WeaponBlink` 瞬移/位移曲线、冲锋怪 `RamWeapon`） | **是**（动画帧推进耦合到空间位移） | • **怪物 Root Motion**：封闭在权威端，结果通过 `E-02` `(x,y,z)` 输出；<br>• **玩家 Root Motion / 冲刺位移**：封闭在客户端 $p$ 本地引擎，结果通过 `H-01` `(x,y,z)` 输出。 | 冲刺的**物理穿怪与无敌帧窗口**（`WeaponBlink`）通过 **`H-03` `locomotionState`** 与 **`H-12` `InvulnerableFlags`/`PhasingFlags`** 同步至权威，避免客户端“已闪过弹幕”而权威端因未获知冲刺无敌窗口误判掉血。 |
| **C-06** | **引擎 Effect 状态机内部计时器**（`ApplyEffect` 创建的 C++ Effect 节点：剩余时长 `Duration`、DOT 下次跳伤时刻、当前堆叠数 `Stacks`、效果免疫列表 `AddEffectBlock`） | **是**（剩余时间、跳伤相位、层数均为独立自由度） | **100% 封闭在权威端**（一切 DOT 跳伤、减速倍率、易伤、眩晕打断、免疫冷却均由权威端计算）。 | 权威通过挂接原版 `OnEffectApply`（`CombatLogic.lua:4309`）、`OnEffectCleared`（`:4409`）、`OnEffectStackDecrease`（`:4540`）将效果投影为 **`H-11` / `E-05` `activeEffects`（含名称、层数、剩余时长）** 以及 **`E-07` `speedMultiplier`** 与 **`H-12` 标志集**。 |
| **C-07** | **Lua/C++ 协程调度器状态**（`Main.lua` 中的 `_threads`、`_eventListeners`、`_events`、`wait` 剩余时间、受 `ElapsedTimeMultiplier` 缩放的线程时间流） | **是**（活跃协程的续延点与等待计时是完整系统态的一部分） | • **玩法协程**（AI 线程 `StagedAI`/`SetAI`、Encounter 刷怪波次、DOT/延迟伤害、房间逻辑）：100% 封闭在**权威端**；<br>• **纯演出协程**（客户端本地播放 `CutscenePlay` / `RoomIntro` / 私聊 `TalkLocal`）：100% 封闭在**各客户端本地**（D136 已用隔离沙箱与 `hubOuterCos` 严防污染玩法态）。 | 1. 跨房/切图时客户端必须清理陈旧演出协程与 `_events` 缓存（D136 R17-R21 已证明）；<br>2. **绝不同步协程对象本身**——在任意时刻重连时，权威端协程继续推进并持续产出最新 $\mathcal{S}(t)$，新客户端只需投影 $\mathcal{S}(t)$ 即可无缝加入。 |
| **C-08** | **引擎 NavMesh / 寻路网格与动态障碍掩码**（`IsLocationBlocked`、障碍物 `StopsUnits` 标记、`MapState.SpawnPoints`） | 静态部分属 $\mathcal{K}$，动态开关属 $\mathcal{S}$ | 由地图静态资产 $\mathcal{K}$ + `M-02` `Flipped` + `O-03` 障碍物破坏状态 + `M-08` 竞技场分区在两端各自确定性还原。 | 凡动态改变可行域的要素——`M-02` `Flipped`、`O-03`（可破坏物 `intact→broken` / 门锁 / 临时路障）、`M-08` `ArenaZone`——全部显式纳入 $\mathcal{S}$，确保两端碰撞网格零分歧。 |
| **C-09** | **引擎输入/外设子系统**（`InputHandler`、`MouseHandler`、`Cursor::HandleInput`、`SDL_GameController` 虚拟/实体手柄通道、`UseMouse` 配置、`AllowControlHotSwap`） | **否（非游戏状态！）** | **完全位于状态空间 $\mathcal{S}$ 之外（A1 输入方式无关性）**。每个客户端直接使用原版引擎原生键鼠/手柄/AI 驱动本地英雄；权威端无头运行，**不需要任何虚拟手柄或外设输入通道**！ | **零跨端耦合！** 仅当本地输入被本地原版引擎解析为位姿变化（$\mathcal{E}_{\text{pose}}$）或语义出招/交互事件（$\mathcal{E}_{\text{act}}$）后才跨越网络边界。现有 `native/host-input` 中全部虚拟手柄采样与鼠标内存读取均属历史包袱（见第 6.2 节）。 |

---

## 第 4 节：严格排除清单（非状态污染物与派生量）

### 4.1 输入方式层（Non-State Inputs — 违反公理 A1，严禁混入 $\mathcal{S}$）

| 现存污染物 | 所在 H2T 位置 | 违反公理 | 语义事件 $\mathcal{E}$ 替代方案 |
|---|---|---|---|
| 原始按键位掩码 `buttons` (`Attack1/2/3/Rush/Use/Shout/Select/Cancel`) | `src/protocol/actions.lua:4`, `src/protocol/messages.lua:17-30`, `src/protocol/bin_wire.lua:173-266` | A1（绑定手柄/键盘键位编码） | 替换为语义出招边界 `E_ATK`（`weaponName`, `phase`, `chargeStage`, `aimAngle`, `origin`）与语义交互边界 `E_INTERACT`（`targetObjectId`, `interactKind`） |
| 摇杆轴 `moveX/moveY`、`aimX/aimY`、鼠标世界坐标 `cursorWorldX/Y` | `src/hack/input_route.lua:73-121`, `native/host-input/local-device.hpp:80-182` | A1（外设采样，导致强耦合死区与鼠标内存偏移） | 移动替换为本席连续位姿边界 `E_POSE(x, y, z, angle, locomotionState)`；瞄准方向直接由边界生成器解析后的出招 `aimAngle` / 锁敌 `targetIds` 上报 |
| 短按边沿计数 `taps` 与 `input_edges.lua` 展开队列 | `src/protocol/messages.lua:125-137`, `src/authority/input_edges.lua:1-185` | A1（只因 30 Hz 按键采样丢失短按而生的补丁） | 语义事件 `OnWeaponFired` / `OnUsed` 天然为可靠离散边界，零短按丢失，整模块删除 |
| `UseMouse = false` 强制内存覆写与 `Aim.STICK` 假推杆 | `src/hack/aim.lua:25-140`, `src/hack/guest_gate.lua:1170-1172` | A1（破坏键鼠原生鼠标瞄准体验） | 彻底删除；客户端键鼠玩家恢复 100% 原版鼠标指哪打哪，出招后上报最终 `aimAngle` |
| 虚拟手柄通道（`h2t_active_*`, `h2t_guest_*`, `h2t_sampler_*`, `h2t_local_device`） | `src/hack/host_input.lua`, `src/hack/guest_input.lua`, `native/host-input/*sampler*` | A1（用伪造外设反向注入权威端） | 权威端直接按 $\mathcal{B}_{\text{pose}}$ 与 $\mathcal{B}_{\text{atk}}$ 驱动各席位逻辑，不再向 C++ 注入任何虚拟手柄 |
| 输入对账序号 `ack[seat]` 与本地预测回滚历史 `own.history[seq]` | `src/protocol/messages.lua:337`, `src/client/own_seat.lua:208-401`, `src/authority/server.lua:860-890` | A1 + A5（双端输入重放与位置拉扯根源） | 客户端主位运动（`H-01` 席位写权）+ 权威 `H-02` `tpEpoch` 强传，彻底消除 `ack` 与 `reconcile` 拉回 |
| `GameState.SprintAutoHoldDetected` | `WeaponLogic.lua:118`, `seat_state.lua:166` | A1（仅检测玩家是否习惯长按冲刺键） | 移出联机状态闭包，仅作本地配置项 |

### 4.2 派生量 $\mathcal{D} = g(\mathcal{S}; \mathcal{K})$ 与纯视觉/音频/UI 投影 $\mathcal{V} = f(\mathcal{S}, \mathcal{E}; \mathcal{K})$（违反公理 A2 / A4）

| 排除项 | 类别 | 精确映射公式（从 $\mathcal{S}$ 与 $\mathcal{K}$ 推导） | 当前 H2T 污染现状 |
|---|---|---|---|
| 实体速度 `(vx, vy)` | $\mathcal{D}$ | $\mathbf{v}(t) = \frac{\mathbf{x}(t) - \mathbf{x}(t-\Delta t)}{\Delta t}$（当 `tpEpoch` 不变）；`tpEpoch` 变化时 $\mathbf{v}=\mathbf{0}$ | **严重污染**：`world_view.lua:893-903` 写入 `snap2.ents[].vx/vy`，`bin_wire.lua:701-714` 又花逻辑做“0字节推导+偏差回传” |
| 受击时刻 `hitT` 与伤害飘字 `DamageText` | $\mathcal{D}$ / $\mathcal{V}$ | `hitT` 由 $\Delta \text{hp} < 0$ 或 $\Delta \text{healthBuffer} < 0$ 或 $\Delta \text{hitShields} < 0$ 瞬时触发；飘字 $= f(\Delta\text{hp}, \Delta\text{arm}, \text{isCrit})$ | **污染**：`world_view.lua:919-921` 在 `snap2.ents[]` 持久化 `hitT`；`pres_mirror.lua` 通过 `ev2 pres combat_text` 转发飘字 |
| `ents[hero].hp/mhp` 与 `hud[seat].hp/mhp` 双份副本 | $\mathcal{D}$（重复） | 同一英雄的 `H-04` 在同一 `snap2` 帧中发送两次 | **污染**：`world_view.lua:908` 与 `1142` 双重发送 |
| `victim.VulnerabilityEffects`（源起增伤计数表） | $\mathcal{D}$ | $\{ \text{cat}(e) \mid e \in \text{ActiveEffects}, \text{EffectData}[e].\text{IsVulnerabilityEffect} = \text{true} \}$（`CombatLogic.lua:4389-4406`，全脚本扫描证实 `IsVulnerabilityEffect` 仅存在于静态 `*Data.lua` 中 18 处） | 权威本地缓存，绝不纳入同步 $\mathcal{S}$ |
| `Hero.TraitDictionary`, `HeroTraitValuesCache`, `FirstTraitWithPropertyCache`, `AllLinkedWeaponsCache`, `Elements`, `OlympianBoonCount`, `UniqueGodCount`, `HammerCount`, `WeaponDataOverride` | $\mathcal{D}$ | 全部由 `(H-09 Weapons, H-10 Traits)` 经原版 `UpdateHeroTraitDictionary` / `ProcessHeroTraitChanges` 确定性重建（`SaveLogic.lua:76-85` 原版存档黑名单亦佐证其为派生缓存） | 无需同步，由客端/权威按 `H-09`/`H-10` 各自重建 |
| 16 个 `GameState.*Cache` 与 `CurrentRun.RunDepthCache`/`BiomeDepthCache`/`ErisCurseDamageMultiplierDisplay`/`CurrentRoom.AcquiredSlot` | $\mathcal{D}$ | `ClearedRunsCache`、`RoomsEntered`、`RoomCountCache`、`Encounters*Cache`、`Highest*Cache`、`Fastest*Cache` 等由 `W-10 RunHistory` 算出；`SpentShrinePointsCache` 由 `W-07 ShrineUpgrades` 算出；`CosmeticsPurchasedCountCache` 由 `W-01` 算出；4 个 `MetaUpgrade*Cache` 由 `P-04` 算出 | `seat_state.lua:365-386, 493-504` 已正确标注为 `derived`，但在 `h2tsave` 中仍随原版表整份落盘 |
| 动画剪辑 `clip`、透明度 `vis`、缩放 `sc`、实体特效锚点 `c="fx"`（`sr/g/sp/att/oz/mkr`） | $\mathcal{V}$ | $\text{clip} = f(\text{pose}, \text{locomotionState}, \text{activeAttackState}, \text{activeEffects}, \text{lifeState}; \mathcal{K})$；预警圈由 `E-09` 招式阶段与 `PR-*` 弹体投影 | **重度污染**：`messages.lua:268-277` 与 `world_view.lua:381-475, 976-1048` 把大量纯视觉 `c="fx"` 塞进实体快照，并把 `ev2 anim/fx/between` 与状态字典绑定！ |
| 进房镜头元数据 `room.intro`、区域横幅 `room.bnr`、动态 BGM `room.bgm`、`ev2 k="pres"`（11 类视觉/音效原语）与 `ev2 k="speech"` | $\mathcal{V}$ | 进房镜头与横幅 $= f(M\text{-}01, M\text{-}03, M\text{-}06, R\text{-}02; \mathcal{K})$；BGM $= f(M\text{-}01, M\text{-}04, E\text{-}08; \mathcal{K})$；受击闪白/震屏/飘字/音效 $= f(\Delta \mathcal{S}, \mathcal{E})$ | **重度污染**：`messages.lua:289, 362-432` 把纯渲染指令（`fontScale`, `offsetY`, `color`, `Flash`, `ShakeScreen`, `FadeIn/FadeOut`, `PanCamera`, `PlaySound`）塞进 `snap2.room` 与 `ev2`！ |
| 交互提示文字 `Prompt`、Boss 血条 UI 句柄、纯本地界面状态（`ScreenAnchors`、`ActiveScreens`、`ResourcesViewed`、`ItemsViewed`、`ScreensViewed`、`CodexEntriesViewed`、`CodexStatus.Selected*`、`StoreItemPins*`、`InventoryCategoryIndex`、`RunHistoryGameStatsSortMode`、`GardenLastSeedPlanted`、`TextLinePanel*Count`、`ActiveObjectiveSet`） | $\mathcal{V}$ | 提示 $= f(\mathcal{S}_{\text{obj}}, \text{hero.pose})$；已看红点/排序/光标纯属本机 UI 呈现，不影响任何语义规则 | `seat_state.lua:129-130, 138-140, 183-197, 229` 将其归入个人状态同步，应降级为纯本地客户端偏好 |

---

## 第 5 节：第 1 层「输入操作转义层 $\Phi$」与统一边界条件 $\mathcal{B}(t)$

### 5.1 边界条件源对称性与「输入方式 → 边界条件」显式映射表（$\text{Input} \xrightarrow{\Phi} \mathcal{B}(t)$）

在严格单向三层架构（第 1.1 节）中，**第 1 层 $\Phi$ 的唯一职责**是将一切异构外部操作源（人类键鼠、人类手柄、AI 代理、CLI/测试脚本、或无输入）转义为同一套抽象边界条件 $\mathcal{B}(t) = (\Delta t, \mathcal{B}_{\text{pose}}, \mathcal{B}_{\text{atk}}, \mathcal{B}_{\text{interact}}, \mathcal{B}_{\text{mp}})$。**第 1 层 $\Phi$ 永远位于核心演化核 $T$ 之外**，且严禁读写状态闭包 $\mathcal{S}$ 或原版引擎表 $\mathbf{u}$：

```text
  人类键鼠 (KB+M)  ──▶ Φ_kbm  ──┐
  人类手柄 (Pad)   ──▶ Φ_pad  ──┤                              统一抽象边界条件 B(t)
  AI 代理 (Agent)  ──▶ Φ_ai   ──┼──(极薄转义层 Φ，零来源标签)──▶ B(t) = (Δt, B_pose, B_atk, B_interact, B_mp)
  CLI / 测试脚本   ──▶ Φ_cli  ──┤                                       │
  零输入 (∅)       ──▶ Φ_null ──┘  (仅时间步进 Δt > 0, B_ext ≡ ∅)        ▼
                                                            第 2 层核心核 T(S(t), B(t); K) ──▶ S(t+)
```

**全 5 类输入源 → 标准边界条件 $\mathcal{B}(t)$ 显式转义矩阵（$\text{Input} \xrightarrow{\Phi} \mathcal{B}(t)$）**：

| 外部输入源 | 时间边界 $\Delta t$ | 位姿边界 $\mathcal{B}_{\text{pose}}$ (`E_POSE`, Tier-2) | 出招边界 $\mathcal{B}_{\text{atk}}$ (`E_ATK_*`, Tier-1 触发) | 交互边界 $\mathcal{B}_{\text{interact}}$ (`E_INTERACT`) | 多人共识边界 $\mathcal{B}_{\text{mp}}$ (`E_EXIT_VOTE` / `E_BOON_CHOOSE` / `E_TALK` / `E_HUB_*`) | 严禁越界触碰 |
|---|---|---|---|---|---|---|
| **1. 人类键鼠（KB+M）** | 由权威单调时钟推进 | 本地原版引擎执行 WASD/冲刺移动，采样最终世界位姿 `(x,y,z,angle,locomotionState)` 上报 | 本地原版引擎解析鼠标左/右键+指哪打哪方向，在 `OnWeaponCharging`/`DoWeaponCharge`/`OnWeaponFired` 挂钩点产出 `E_ATK_*`（含精确 `aimAngle` 与 `targetIds`） | 玩家按原版交互/送礼/重随键，本地原版 `OnUsed` 解析出目标 `targetObjectId` 后产出 `E_INTERACT` | 玩家在本地只读 UI 点击选项/投票，本地 UI 转义产出 `E_BOON_CHOOSE`/`E_EXIT_VOTE`/`E_TALK` 等 | 严禁传 `buttons`/`UseMouse=false`/鼠标屏幕坐标/像素偏移 `local-device.hpp` |
| **2. 人类手柄（Gamepad）** | 同上 | 本地原版引擎执行左摇杆移动，产出与键鼠**字节级同构**的 `E_POSE` | 本地原版引擎解析右摇杆/自动锁敌与肩键蓄力，在同一挂钩点产出与键鼠**字节级同构**的 `E_ATK_*` | 与键鼠走同一 `OnUsed` 语义出口，产出同一 `E_INTERACT` | 手柄菜单确认转义产出同一 `E_BOON_CHOOSE`/`E_EXIT_VOTE`/`E_TALK` | 严禁传 `moveX/aimX`/手柄按键掩码/`taps`；权威端零虚拟 SDL 手柄 |
| **3. AI 代理（AI Companion / Bot）** | 同上 | AI 策略读取只读快照 $\mathcal{S}(t)$，由路径规划直接计算目标步进位姿 `(x,y,z,angle,locomotionState)` 产出 `E_POSE` | AI 决策器直接选定武器、蓄力阶段与目标角/目标 ID，直接发射 `E_ATK_CHARGE_*` / `E_ATK_FIRE` | AI 靠近目标后直接发射 `E_INTERACT(targetId, kind)` | AI 按预设构建/跟随策略直接发射 `E_BOON_CHOOSE`/`E_EXIT_VOTE`/`E_TALK` | 严禁伪造虚拟手柄推杆（删 `aiLocked`/`needsLocalPad`/`SubmitLocalPad`） |
| **4. CLI / 自动化测试脚本** | 支持实时 $\Delta t$ 或配合 `DBG-02` 离线步进 | 脚本直接注入确定性测试位姿 `E_POSE` | 脚本直接注入确定性 `E_ATK_FIRE`（用于伤害/Boss 阶段/武器回归测试） | 脚本直接发射 `E_INTERACT` 模拟开箱/商店/送礼 | 脚本直接发射全套 `E_BOON_CHOOSE`/`E_EXIT_VOTE`/`E_TALK`/`E_HUB_*` | 严禁绕过 $\mathcal{B}(t)$ 偷改核心表（测试前置仅经 `DBG-02/03`） |
| **5. 零输入（$\varnothing$，自由边界）** | 仅时间步长 $\Delta t > 0$ 推进 | $\mathcal{B}_{\text{pose}} \equiv \varnothing$（保持当前位姿不变） | $\mathcal{B}_{\text{atk}} \equiv \varnothing$（不出招） | $\mathcal{B}_{\text{interact}} \equiv \varnothing$ | $\mathcal{B}_{\text{mp}} \equiv \varnothing$（无观影订阅则屏障瞬时透传） | 核心核 $T$ 仍自发完成怪物刷出、攻击、DOT、死里逃生、全灭回 Hub（定理 1.4b） |

**边界条件源对称性铁律（Astra & Carbon 审查一票否决项）**：
1. **零来源标签**：边界条件协议载荷 $\mathcal{B}(t)$ 中**禁止携带任何输入源标识**（无 `source="human"|"ai"|"cli"|"mouse"|"pad"` 字段，无按键掩码 `buttons`，无摇杆轴 `moveX/aimX`）；
2. **零内部特判**：第 2 层核心核 $T$ 与客户端同步层内部**严禁出现任何针对某类输入源的条件分支**（严禁 `aiLocked`、`human-native`、`needsLocalPad`、`UseMouse = false`、`NATIVE_FIRST/SECONDARY`、虚拟手柄注入）；
3. **自由边界（零输入 $\mathcal{B}_{\text{ext}} \equiv \varnothing$）合法且完备**：当所有外部边界源断开或静默时，$\mathcal{B}(t) = (\Delta t, \varnothing)$ 仍是合法输入，系统仅由 $\Delta t$ 驱动自发完成全部自治演进（第 7.2 节严格证明）。

### 5.2 外部边界条件注入集 $\mathcal{B}_{\text{ext}}(t)$（客户端/外部源 → 权威核 $T$）

#### A. 时间边界 $\Delta t$ 与连续位姿边界 $\mathcal{B}_{\text{pose}}$（30–60 Hz，可丢弃覆写 `LATEST`，仅作用于席位写权的 `H-01`/`H-03`）
- **时间推进边界 $\Delta t \in \mathbb{R}_{>0}$**：权威单调时钟步长，驱动所有实体物理、AI 协程、弹体积分、DOT/Buff 衰减与无敌帧过期；
- **`E_POSE(seat, roomInst, tpEpoch, x, y, z, angle, locomotionState, clientTime)`**（即 $\mathcal{B}_{\text{pose}}(p, t)$）：
  - **代数防重放**：权威端仅接受 `roomInst == currentInst` 且 `tpEpoch == hero(seat).tpEpoch` 的位姿边界；若权威刚刚递增了 `tpEpoch`（强传），在收到新 `tpEpoch` 确认前忽略旧代位姿；
  - **合理性护栏（非拉扯）**：当 `hero(seat).inputBlockReasons.moveBlocked == true` 或 `lifeState ~= "alive"` 时，权威直接拒绝位移；其余时刻权威按该位姿边界更新权威侧席位实体坐标（用于怪物寻路/仇恨、敌方弹体命中检测与广播给其他席位），**绝不向本席发常规位置拉回**；
  - **源无关性**：无论是人类用 WASD/左摇杆在本地原版引擎走出 `(x, y, z, angle)`，还是 AI 导航器直接输出目标位姿 `(x, y, z, angle)`，还是无头 CLI 注入坐标，到达 $T$ 的都是完全相同的 `E_POSE`。

#### B. 离散语义出招边界 $\mathcal{B}_{\text{atk}}$（可靠有序，零按键编码，全量覆盖原版 6 把武器 + 24 形态 + 法阵 + 冲刺/奔跑 + 7 咒术 + 4 魔宠）

对于人类端，本地原版引擎执行原生键鼠/手柄武器解析后，于 `CombatLogic.lua:83, 3032, 3083, 3142, 3287` 与 `WeaponLogic.lua:88, 295, 308, 436, 2018, 2060` 触发原生语义钩子；对于 AI 或 CLI 端，决策器直接发射同等结构的语义边界原语。两者汇入以下 **5 个统一出招边界原语**：

| 边界原语 | 载荷字段 | 人类端本地挂钩点（AI/CLI 直接发射） | 权威算子 $T$ 执行语义（源无关） |
|---|---|---|---|
| **`E_ATK_CHARGE_START`** | `{seat, roomInst, weaponName, chargeStage, origin(x,y,z), aimAngle, targetIds?}` | `OnWeaponCharging` (`CombatLogic.lua:3032`)、黑衣锁敌 `WeaponLogic.lua:2563` | 更新 `H-16` 蓄力态；若为黑衣 Ω 蓄力盾 (`WeaponSuitCharged`) 则挂 `ExAttackSuitShield`/`ExAttackSuitDefense`；若带 `RushOverride` 则同步约束 |
| **`E_ATK_CHARGE_STAGE`** | `{seat, roomInst, weaponName, chargeStage, targetIds?}` | `DoWeaponCharge` 阶段跃迁 (`WeaponLogic.lua:1015, 1151`)、黑衣导弹锁敌追加 | 同步 `MapState.WeaponCharge[w]` 阶段（供 `IsExWeapon` 与法力校验）；记录黑衣锁敌列表 |
| **`E_ATK_FIRE`** | `{seat, roomInst, weaponName, chargeStage, isPerfectCharge, origin(x,y,z), aimAngle, targetPoint(x,y)?, targetIds?}` | `OnWeaponFired` (`CombatLogic.lua:3142, 3287`, `WeaponLogic.lua:88, 295, 436, 2060`, `SpellLogic.lua:1031`) | 在本席 `SeatContext` 下校验 `H-09/H-17`、蓝量 `H-05`、弹药 `H-13`、咒术充能 `H-14`；执行扣蓝/扣弹与原版 `FireWeaponFromUnit` / `CreateProjectileFromUnit` / 命中与祝福 `OnWeaponFiredFunctions` 回调；若为 `WeaponCastArm` 则武装本席现有 `ProjectileCast` |
| **`E_ATK_CHARGE_CANCEL`** | `{seat, roomInst, weaponName}` | `OnWeaponChargeCanceled` (`CombatLogic.lua:3083`, `WeaponLogic.lua:397, 406, 1761`) | 清理 `H-16` 蓄力态及护盾（如取消黑衣格挡、取消匕首瞬移/骷髅蓄力） |
| **`E_ATK_SPRINT_END`** | `{seat, roomInst}` | `OnRamWeaponComplete{"WeaponSprint"}` (`WeaponLogic.lua:308`) | 结束 `WeaponSprint` 持续奔跑、清除 `ManaDrain` 与附着风暴弹体 `DetachProjectiles` |

**全 6 把主武器 + 衍生系统完备覆盖核验（依据 `WeaponSets.lua` & `WeaponData_*.lua` & `TraitData_Aspect.lua`）**：

| 武器类别 | 原版全量武器与衍生名（核对源码） | 特殊机制与对应语义边界 |
|---|---|---|
| **1. 女巫法杖 (`WeaponStaffSwing`)** | `WeaponStaffSwing/2/3/5`, `WeaponStaffDash`, `WeaponStaffBolt/Charged`, `WeaponStaffBall/2` (`WeaponData_Staff.lua:4-556`)；4 形态 (`TraitData_Aspect.lua:4-269`) | 3 段连斩、冲刺斩、Ω 挥斩 (`Swing5`)、特攻法球与 Ω 法球 (`Ball` 含 `ChargeWeaponStages`)、阿努比斯区域法场——全部落入 `E_ATK_CHARGE_*` + `E_ATK_FIRE` |
| **2. 姊妹双刃 (`WeaponDagger`)** | `WeaponDagger/2/5`, `WeaponDaggerDash`, `WeaponDaggerMultiStab`, `WeaponDaggerDouble`, `WeaponDaggerThrow` (`WeaponData_Dagger.lua:4-366`)；4 形态 (`:874-1156`) | 连段、Ω 背刺瞬移 (`WeaponDagger5` 携带 `MarkDaggerTarget` 的 `targetIds` + `WeaponDaggerBlink` 落点)、扇形投掷与 Ω 蓄力投掷、潘/阿耳忒弥斯格挡反击 (`DaggerBlockAspect`)——全部由 `targetIds` + `E_ATK_*` 覆盖 |
| **3. 月石之斧 (`WeaponAxe`)** | `WeaponAxe/2/3/4/5`, `WeaponAxeDash`, `WeaponAxeSpin`, `WeaponAxeBlock2`, `WeaponAxeSpecial/Swing` (`WeaponData_Axe.lua:4-500`)；4 形态 (`:3406-3752`) | 慢速重连段、Ω 旋风斩 (`WeaponAxeSpin` 引导持续旋转)、特攻横扫与 Ω 冲击波 (`WeaponAxeSpecialSwing`)、卡戎引爆法阵 (`AxeArmCastAspect`)——`WeaponAxeSpin` 的持续旋风由 `E_ATK_FIRE` 启动、位移由 `E_POSE` 跟随 |
| **4. 幽冥火炬 (`WeaponTorch`)** | `WeaponTorch`, `WeaponTorchSpecial` (`WeaponData_Torch.lua:4-173`)；4 形态 (`:2396-2907`) | **最苛刻武器**：① 连续引导发射（`TorchRepeatedFire` 维护 `MapState.TorchFireIndex`）且松手早射完美蓄力（原版 `WeaponLogic.lua:2018` `OnControlReleased{"Attack2"}`）：边界生成器捕获完美窗口后直接产出带 `isPerfectCharge = true` 的 `E_ATK_FIRE`，**零按键上报**；② 环绕火球 `ProjectileTorchOrbit`/`OrbitEx` 由权威归入 `PR-*` 附着弹体；③ 厄俄斯晨星 (`TorchSprintRecallAspect`) 与苏帕伊自动火 (`TorchAutofireAspect`) 均通过 `E_ATK_FIRE` + 权威弹体模拟闭环 |
| **5. 银白之颅 (`WeaponLob`)** | `WeaponLob`, `WeaponLobSpecial`, `WeaponLobGun`, `WeaponSkullImpulse`, `WeaponLobPulse/ChargedPulse` (`WeaponData_Lob.lua:4-477`)；4 形态 (`:1646-2097`) | 4 发实体弹药 (`H-13` `ammo`)：发射 `E_ATK_FIRE("WeaponLob")` 扣弹并生成 `ProjectileLob` (`PR-*`)，落地生成可拾取 `LobAmmoPack` (`O-01/O-04`)，实体走近由权威自动吸取回弹（或美狄亚近身引爆 / 赫尔无弹枪 `WeaponLobGun`）；Ω 特攻冲撞含无敌窗口 `LobShortInvulnerable` (`H-11`) |
| **6. 漆黑战衣 (`WeaponSuit`)** | `WeaponSuit/2/3`, `WeaponSuitDash`, `WeaponSuitDouble`, `WeaponSuitCharged`, `WeaponSuitRanged` (`WeaponData_Suit.lua:4-439`)；4 形态 (`:4607-4989`) | ① Ω 攻击前蓄力举盾格挡（`E_ATK_CHARGE_START("WeaponSuitCharged")` → 权威挂 `ExAttackSuitShield` + `ExAttackSuitDefense`，松手 `E_ATK_FIRE` 爆发轰拳）；② Ω 特攻多目标导弹锁敌（`E_ATK_CHARGE_STAGE("WeaponSuitRanged", targetIds=[...])` → 松手 `E_ATK_FIRE` 向已锁 `targetIds` 齐射 `ProjectileSuitRangedGuided`） |
| **7. 法阵 / 冲刺 / 奔跑 / 咒术 / 魔宠** | `WeaponCast`, `WeaponCastArm`, `WeaponCastProjectile*`, `WeaponAnywhereCast`, `WeaponCastLob`, `WeaponBlink`, `WeaponSprint`, `WeaponSpell*` (7个), `WeaponTransform*` (2个) (`WeaponSets.lua:9-187`) | • `WeaponBlink`：`E_ATK_FIRE("WeaponBlink")` 启动冲刺无敌/穿怪窗口与冲刺祝福；<br>• `WeaponSprint`：`E_ATK_FIRE("WeaponSprint")` 启动 + `E_ATK_SPRINT_END` 结束；<br>• `WeaponCast` / `WeaponCastArm`：放置/武装持续法阵（`PR-03`）；<br>• `WeaponSpell*`：校验 `H-14` `SpellCharge` 后触发（含变身 `WeaponTransform*` 替换 `H-09` 与时缓 `M-07`）；<br>• 魔宠主动效果由权威 AI/交互闭环驱动。 |

#### C. 离散语义交互边界 $\mathcal{B}_{\text{interact}}$ 与多人共识边界 $\mathcal{B}_{\text{mp}}$（可靠有序）
- **`E_INTERACT(seat, roomInst, targetObjectId, interactKind)`**（`interactKind` $\in \{\text{use}, \text{gift}, \text{special}, \text{reroll}\}$）：替代旧的 `Use` 按键位与 `OnControlPressed{"Gift"/"Reroll"/"SpecialInteract"}`；权威校验距离与所有权后执行对应 `UseLoot`/`UseConsumableItem`/`UseHealthFountain`/`UseNPC`/`AttemptUseDoor`（转为过门投票）等。
- **接口二多人共识边界 $\mathcal{B}_{\text{mp}}$**（严格对应 `src/gameplay/mp_api.lua`）：`E_ROOM_READY(inst)`、`E_EXIT_VOTE(op, doorId)`、`E_TALK(op, choiceIdx)`、`E_BOON_CHOOSE(opportunity, choice)`、`E_CUTSCENE(id, op)`、`E_RUN_CLEAR_CLOSE`、`E_HUB_CLAIM(op, target, args)`、`E_HUB_BUY(op, item)`、`E_HUB_GIFT(...)`、`E_HUB_TALK(...)`、`E_HUB_DEPART(kind, doorId)`、`E_SEAT_UPLINK(delta/commit)`、`E_CLOSURE_SYNC`、`E_LEAVE`。

### 5.3 权威核状态输出流（权威核 $T$ → 观察者/客户端投影 $\mathcal{V}$）

| 输出信道 | 传输特性 | 载荷语义（零视觉指令） |
|---|---|---|
| **世界状态快照 / 增量 (`S_STATE`)** | `LATEST` 可覆写，**严禁与可靠事件共享可变字典** | 完整或基于独立状态字典的 `M-*`, `H-02..H-19`, `E-*`, `O-*`, `PR-*`, `MP-*` 状态（**绝不对本席 `H-01` 做常规位移覆写**） |
| **强传与外力冲量事件 (`E_HERO_FORCE`)** | 可靠有序 | ① 显式强传 `{seat, tpEpoch, x, y, z, angle, reason}`（仅房切/转阶段/复活）；② 外部击退/拉扯冲量 `{seat, speed, angle, upwardSpeed, loseFootingSec}`（客户端本机物理自然执行受击击退，或无头端直接积分坐标，不硬拉） |
| **离散语义状态跃迁 (`E_STATE_EVENT`)** | 可靠有序，**仅含玩法事实，不含视觉参数** | 实体受击事实（`victimKey, dmgHp, dmgArm, shBroken, isCrit, sourceWeapon, effectName`）、效果施加/清除事实、弹体生成/消亡事实、奖励确认回执；有视觉的观察者据此本地派生飘字/闪白/音效/粒子 $\mathcal{V} = f(\mathcal{S}, \mathcal{B})$，无头端直接忽略 |
| **持久/Hub 状态流 (`S_PERSIST_STREAM`)** | 可靠分块 + `commit` 原子切换 | $\mathcal{S}_{\text{world}}$ 与 $\mathcal{S}_{\text{seat}}(p)$ 完整快照与增量提交（进出 Hub、离开保存闭包） |

---

## 第 6 节：当前 H2T 代码库的完备性差距与历史包袱清单（Audit Gap Matrix）

### 6.1 缺失或错误的自由度清单（Missing / Broken DOFs）

| 优先级 | 闭包 ID | 现状缺陷描述 | 当前 H2T 精确代码位置 | 实机故障表现 |
|---|---|---|---|---|
| **P0** | `M-02` | **`CurrentRoom.Flipped` 彻底缺失**，客端硬编码 `Flipped = false` | `src/protocol/messages.lua:289`（`ROOM_FIELDS` 无 `flipped`）；`src/hack/guest_gate.lua:1510`（`Flipped = false`） | **50% 战斗房碰撞几何左右镜像反转，玩家直接撞空气墙、穿实墙、门位错乱** |
| **P0** | `M-03` | **客端 `StartRoom` 使用空/假 `Encounter`**，完全跳过 `.pkg` 预加载与遭遇覆写 | `src/hack/guest_gate.lua:554`（`{ Encounter = {} }`）与 `:1512`（`Encounter = { Name = "H2TGuestView" }`） | 客端从未执行 `LoadSpawnPackages` 预载敌怪与 Boss 包，导致首帧掉帧、贴图缺失或音频缺包 |
| **P0** | `H-01` | **英雄位姿归属错误**：采用“客端报按键 → 权威虚拟手柄算位移 → 客端预测对账拉回” | `src/client/own_seat.lua:288-401`, `src/client/play.lua:275-289`, `src/hack/input_route.lua:73-175` | PvE 手感拉扯、键鼠鼠标瞄准被强关（`UseMouse=false`）、高延迟下频繁 `snap`/`smooth` 瞬移 |
| **P0** | `E-05`, `H-11` | **怪物与英雄全量状态效果 `ActiveEffects` 彻底缺失**（含 `E-06` 雷击 `ActiveEchoes`、`E-07` `speedMultiplier`） | `src/protocol/messages.lua:276-277`, `src/hack/world_view.lua:905-924` | 客端完全看不到敌我冰冻、焦灼层数、虚弱、连携、雷击、眩晕、致盲、变形与单位减速 |
| **P0** | `H-12`, `E-04` | **无敌/穿怪/免击退/不可选中/魅惑标志集缺失** | `src/protocol/messages.lua:276, 333`, `src/hack/world_view.lua:1140-1157, 1223` | 冲刺穿怪/无敌窗口不同步；普通单位无敌/魅惑/潜地态在客端无任何表现 |
| **P1** | `E-03`, `H-06` | **普通精英怪与玩家英雄的护甲 `HealthBuffer` 与受击盾 `HitShields` 缺失** | `src/hack/world_view.lua:1142`（无 `arm/sh`）、`:1214-1218`（仅 `boss` 血条读取） | 精英怪黄条护甲与蓝心盾、玩家蜘蛛甲/护甲在客端完全不可见 |
| **P1** | `H-07`, `H-08` | `LastStands` 降维为单个整数 `ls`；`lifeState` 降维为 `al: bool` | `src/hack/world_view.lua:1148-1152`, `src/hack/actors.lua:253, 311` | 客端无法区分不同图标/规则的死里逃生条目，且混淆倒地 `downed`、全灭与 Hub `IsDead` |
| **P1** | `H-10`, `H-13`, `H-14`, `R-06` | `Traits` 缺剩余次数/冷却/限时；缺 `WeaponLob` 弹药 `Ammo`、`SpellCharge`、`NumRerolls`/`NumTalentPoints`、`ReserveMana`/`ReserveHealth` | `src/gameplay/seat_config.lua:64-75`, `src/hack/world_view.lua:1140-1156` | 客端原生 HUD 无法准确显示骷髅弹数、月神咒术充能、骰子次数、祝福剩余次数与保留蓝量 |
| **P1** | `O-01`, `O-03`, `O-04` | 场景物件类型不全、状态枚举在 `messages.lua`（5 值）与 `bin_wire.lua`（8 值）间不一致、缺门目标/奖励预览/商店价格/份额/骷髅弹归属元数据 | `src/protocol/messages.lua:269-270`, `src/protocol/bin_wire.lua:48-55`, `src/hack/world_view.lua:1065-1093` | 客端无法按纯状态渲染门牌预览、商品价格、个人是否已领份额 |
| **P1** | `M-08`, `PR-03`, `H-01/E-02/PR-02` | 缺 `z` 轴坐标、缺 Boss `ArenaZone`、缺环境油洼/陷阱启用态、缺弹体 `armed`/`attachedToKey` | `src/protocol/messages.lua:276-289`, `src/hack/world_view.lua:905-972` | 击飞/跳跃无 Z 高度；重连 Chronos P2/P3 时 `CameraClamps` 错停在 P1 竞技场；法阵武装态不可见 |
| **P1** | `W-14`, `P-09`, `W-15`, `W-13` | `StoredGameState`（混沌试炼配装与誓约备份）、`CodexStatus`、完整 `NextSeeds` 未纳入 `seat_state.lua` / `h2t_save.lua` | `src/hack/h2t_save.lua:103-106, 194-196`, `src/gameplay/seat_state.lua` | 混沌试炼中途存读档丢失试炼前配装与誓约备份；重启丢失图鉴启用态 |
| **P2** | `MP-09` | `room.buy` 未列入 `messages.lua:289` `ROOM_FIELDS` 白名单 | `src/protocol/messages.lua:289`（D135 汇报已记录） | 坩埚世界购买确认提示无法通过 `snap2.room` 驱动客端与 AI 响应 |

### 6.2 必须彻底删除的历史包袱清单（Zero-Compat Purge List）

> 严格执行用户指令：**「禁止历史包袱，代码不做回退兼容。」** 以下文件/模块/字段全部源于“原始按键上报 + 权威虚拟手柄 + 位置拉扯 + 视觉指令塞进状态流”的旧范式，在 D137 新状态闭包落地时**直接整块删除，不保留任何兼容分支或旧字段**：

| 分类 | 待彻底删除的文件 / 代码段 | 删除理由（状态闭包归因） |
|---|---|---|
| **C++ 原生外设与虚拟手柄层** | • `native/host-input/local-device.hpp`（183 行，含硬编码鼠标内存偏移与 `game_base` Bug）<br>• `native/host-input/active-sample-core.hpp`（232 行）<br>• `native/host-input/active-sample-runtime.hpp`（193 行）<br>• `native/host-input/observe-sampler-candidate.hpp`（196 行）<br>• `native/host-input/observe-sampler-core.hpp`（150 行）<br>• `native/host-input/observe-sampler-lua.hpp`（266 行）<br>• `native/host-input/observe-sampler-runtime.hpp`（258 行） | 全部用于“客户端抓实体手柄/鼠标 → 权威端虚拟 SDL 手柄回放”；废除原始按键上报后 100% 冗余。<br>*（注：保留 `known-folder-redirect.hpp`、`native/headless/*`、`native/live-pause/*`、`native/steam-bridge/*`；仅评估是否保留极薄的多实体 `PlayerUnit` 创建/武器装备原语 `player-slots/private-player/secondary-owner/guest-staff` 供权威端执行 `FireWeaponFromUnit`）* |
| **Lua 按键采样、边沿队列与假瞄准层** | • `src/protocol/actions.lua`（92 行，8 键位掩码与 `NATIVE_FIRST/SECONDARY`）<br>• `src/client/input.lua`（60 行）<br>• `src/authority/input_edges.lua`（185 行，短按边沿展开状态机）<br>• `src/hack/host_input.lua`（172 行，首席虚拟手柄采样器）<br>• `src/hack/guest_input.lua`（229 行，访客虚拟手柄采样器）<br>• `src/hack/input_route.lua`（432 行中 `SampleLocalControls`/`ReadLocalInput`/`PushInput`/`PadOwner` 等全部按键路由，仅保留语义锁注册表 `SeatInputBlock` 迁移至独立模块）<br>• `src/hack/aim.lua`（151 行，强制 `UseMouse=false` 与 `Aim.STICK`） | 全部属于公理 A1 严禁的“输入方式编码与虚拟手柄桥”；删除后键鼠与手柄恢复 100% 原版引擎原生体验 |
| **客端预测拉扯与输入源特判层** | • `src/client/own_seat.lua`（1011 行中全部 `history`/`ack`/`reconcile`/`DEADBAND`/`THRESHOLD`/`SMOOTH`/`pausePadDriving`/`DriveLocalPad` 逻辑，重写为极简 `<150` 行纯 `tpEpoch` 接收 + 语义锁 + 外力冲量执行器）<br>• `src/client/play.lua:104-110, 226-276, 402-418`（`isAiLocked()`、`aiCompanion` vs `ReadLocalInput()` 双分支、`SubmitLocalPad`、`padEdges`、`sentButtons`）<br>• `src/client/guest.lua:62-74, 107-113, 212-226, 269-303`（`aiLocked`、`needsLocalPad`、`"human-native"`、`SampleLocalControls` 特判） | 彻底消灭位置拉扯、预测回滚、虚拟手柄回声循环与违反边界条件源对称性（公理 A1）的“人类 vs AI”分支耦合 |
| **协议层旧字段、视觉反向阻塞与演出镜像层** | • `src/protocol/messages.lua`：`t="in"` 输入帧、`snap2.ack`、实体 `vx/vy/vis/sc/hitT/clip/sr/g/sp/att/oz/mkr`、实体类 `c="fx"`、`room.intro`/`room.bnr`/`room.bgm`、`ev2 k="pres"`/`anim`/`fx`/`between`/`speech`（纯视觉投影应由客端从 $\mathcal{S}$ 与语义事件 `E_STATE_EVENT` 本地派生，不再由权威打包屏幕像素/字体/颜色/淡入淡出指令）<br>• `src/hack/pres_mirror.lua`（1126 行）与 `src/client/pres_mirror.lua`（用纯视觉钩子镜像权威渲染调用的历史补丁）<br>• `src/hack/room_intro.lua`（365 行）与 `src/client/room_intro.lua`（637 行，若保留本地进房镜头演出须仅从 `M-01/M-02/M-06` 派生且零阻塞）<br>• `src/hack/authlean.lua`（188 行：仅吞画图原语却保留原版演出 `wait()` 阻塞权威的半成品方案，须替换为第 7.2 节的纯状态核抽离）<br>• `src/hack/cutscene.lua:295-487, 574-670`（`applyWorldLock` 冻结全图并阻塞权威协程等待客户端播完视觉的反向因果屏障）<br>• `src/protocol/bin_wire.lua`：`TAG_IN`、派生速度重建、与 `ev2` 耦合的共享 `strList` 状态字典（见 6.3 节） | 违反公理 A1/A2/A4 与 $\partial T/\partial \mathcal{V} \equiv 0$，破坏零视觉自发演进，并直接诱发 6.3 节 `BinWire` 乱序断连 |

### 6.3 现存三大隐藏 Bug 的状态闭包本质归因补证

#### Bug 1：`BinWire` 关键帧 / `ev2` 乱序导致字符串表错位与立即断连
- **精确代码链**：
  1. `src/authority/server.lua:927-941`：每帧 `BinWire.encodeSnap` 与 `BinWire.encodeEv2` 共享同一个可变字符串字典 `self.binEnc.strList`（`bin_wire.lua:121-130, 1202-1257`）；
  2. `src/authority/server.lua:1106-1136`：当某 peer 发生轻微拥塞、发送队列里留有前帧未发的 `snap2(T1)` 和其后的 `ev2(T1)` 时，下一帧 `hasQueued == true`，`server.lua:1120` 生成包含 `T2` 全量字典的 `binKeyframe(T2)`，但 `server.lua:1129` 因 `not hasQueued` 为假而将其标记为**可覆写** `wireKind = "snap2"`；
  3. `src/net/tcp.lua:143-201`：`supersede(self, "snap2", T2)` 将队首附近的 `snap2(T1)` **就地摘除**，再把 `binKeyframe(T2)` **追加到队列末尾（排在 `ev2(T1)` 之后！）**；
  4. 客户端收到帧顺序变为 **`ev2(T1)` → `binKeyframe(T2)`**！`tcp.lua:311-323` 先解码 `ev2(T1)` 时，它引用的字符串 ID 原先定义在刚被删掉的 `snap2(T1)` 中（或与旧 `dec.inst` 错位），`bin_wire.lua:165` 直接抛出 `error("bin bad string id")` → `tcp.lua:321` **`self:close("invalid encoded message")` 立即断连**！
- **状态闭包本质归因**：把**可丢弃最新覆盖的状态快照流（`S_STATE`）**与**不可丢弃的纯视觉事件垃圾流（`ev2`）**耦合在同一个有状态压缩字典上。按本规格分离后：① 剔除全部纯视觉 `ev2` 噪音；② `S_STATE`（`LATEST`）与 `E_STATE_EVENT`（可靠 FIFO）使用**完全正交、互不共享的编码上下文**，永不可能因队列置换触发字典错位。

#### Bug 2：`StartRoom` 空 `Encounter` 漏预加载 `.pkg` 与 `Flipped = false` 硬编码
- **精确代码链**：
  1. `src/hack/guest_gate.lua:1510-1512`：`Gate.minimalRoom` 硬编码 `Flipped = false` 与 `Encounter = { Name = "H2TGuestView" }`；
  2. `src/hack/guest_gate.lua:554`：`cloneIsolated(room, nil, { Encounter = {} })` 将空表交给沙箱版原版 `StartRoom`；
  3. 原版 `RoomLogic.lua:173-175`（`OnPreThingCreation`）读取 `CurrentRoom.Flipped` 设置 `SetConfigOption("FlipMapThings", Flipped)`；随后 `RoomLogic.lua:1070-1073` 读取 `EncounterSpecificDataOverwrites[Encounter.Name]`，`RoomLogic.lua:1134-1144` 调用 `LoadSpawnPackages`（`RoomLogic.lua:1593-1616`）预加载 `EncounterData[Name].LoadPackages`、`SpeakerNames` 与全部 `encounter.Spawns` 的 `.pkg` 资源包；
  4. 因为 `snap2.room` 遗漏了 `M-02`（`Flipped`）与 `M-03`（`Encounter.Name` + `Spawns` 模板集），客户端既画反了 50% 的地图碰撞，又 0 预加载整房敌怪资产包！
- **状态闭包本质归因**：违反公理 A3（完备性）。`Flipped` 与 `Encounter` 元数据是房间加载前就决定物理几何与资源完备性的独立房间自由度，必须在触发 `LoadMap` 之前作为 `M-02`/`M-03` 抵达客户端。

#### Bug 3：`native/host-input/local-device.hpp` `game_base` 未初始化导致鼠标瞄准静默失效
- **精确代码链**：
  - `native/host-input/local-device.hpp:135-137`（`read_local`）对 `h2t_observe::game_base` 做了空值回退：`h2t_observe::game_base ? h2t_observe::game_base : reinterpret_cast<Addr>(GetModuleHandleW(nullptr))`；
  - 但在同一文件 40 行以上的 `native/host-input/local-device.hpp:94-95`（`read_foreground_mouse_world`）却直接写 `const Addr base = h2t_observe::game_base; if (!base) return false;`——未回退到 `GetModuleHandleW(nullptr)`！只要 `observe-sampler` 尚未初始化 `game_base`（例如人类客户端不跑虚拟手柄探针），`mouseActive` 永远静默返回 `false`，鼠标瞄准彻底失灵！
- **状态闭包本质归因**：违反公理 A1（输入方式无关性）。整个 `local-device.hpp` 通过脆弱的 EXE 硬编码偏移（`base+0x65cc160`、`0x837558`、`0x2b86c0`）窃取鼠标/手柄裸信号，本身就是“跨网传输原始外设输入”错误范式的产物。废除按键上报、改用语义边界 $\mathcal{B}(t)$ 后，整份 `local-device.hpp` 直接删除，根本不存在此类脆弱内存偏移 Bug。

### 6.4 破坏「严格三层架构 / 零视觉自发演进 / 边界条件源对称性」的违宪代码整改清单（Astra & Carbon 逐条必查项）

以下精确列出当前 H2T 及原版脚本中**直接破坏第 1.1 节三层边界、定理 1.4b（零视觉 + 零 I/O 自发演进）或公理 A1（零输入源特判）**的全部违宪代码位点，供实施阶段逐条清除与 Astra & Carbon 极严审查核验：

| 序号 | 违宪类别 | 精确代码位点 (`File:Line`) | 破坏机制（为何违宪） | D137 强制整改方案 |
|---|---|---|---|---|
| **V-01** | **视觉耗时反向阻塞权威演化** | `src/hack/authlean.lua:1-12, 62-133` | 虽在 `authorityPresentation=false` 时吞掉了绘制/音效原语，但注释明确声明**刻意保留原版全部演出 `wait()` 阻塞时长**（进房 1–3s、离房 1.12s、Boss 登场/转阶段 4–10s、死亡动画、片尾字幕 `SpawnCredit` 数分钟），导致无头权威被迫按视觉演出时长空转睡眠 | 废弃“只吞画图不除 `wait`”的 `authlean` 策略；权威端对表 7.1 全部演出函数执行**状态核抽离（只执行 $\Delta\mathcal{S}$、演出 `wait()` 归零）** |
| **V-02** | **过场视觉屏障反向锁死状态机** | `src/hack/cutscene.lua:17, 295-407, 451-487, 574-670`；`src/client/cutscene_play.lua:1-21` | `applyWorldLock` 强制把全房敌怪与弹体 `ElapsedTimeMultiplier = 0`、`AddInputBlock`、`AddTimerBlock`、`InvulnerableFlags`，并用 `WaitCutsceneBarrier` / `waitBarrier` 挂起权威协程等待客户端播完视觉后回报 `cutscene done`（否则死等至超时）——显式构造了 $\mathcal{V} \to \mathcal{S}$ 反向因果边 | 彻底移除“以客户端视觉播放完成为条件冻结权威演化”的耦合：权威瞬时完成 $\Delta\mathcal{S}$ 并继续演化；若保留可选的多人同步观影暂停，仅可作为纯协议层显式共识边界 $\mathcal{B}_{\text{mp}}$，且在无头/零视觉或零观影订阅时 0 ms 透传 |
| **V-03** | **原版 `*Presentation` 函数内夹带写状态与 `LoadMap`** | `PresentationBiomeI.lua:704-890, 1550-1583, 2198-2213, 2447-2474`；`PresentationBiomeQ.lua:291-411, 1574-1891`；`RoomPresentation.lua:5-102, 945-1019, 1228-1378`；`HubPresentation.lua:105-225, 5558-5678`；`FlashbackPresentation.lua:788-828` | 原版将核心状态跃迁（`CurrentPhase+=1`、清理弹体/Debuff、强传 `Teleport`、更新 `CameraClamps`/`ArenaZone`、`LoadMap`、写 `GameState.TyphonFakeDeathCount`）与长达 1.5s–67s 的镜头/黑屏/语音 `wait()` 写死在同一个 `*Presentation` 函数中；删掉该函数会丢状态，保留该函数则被视觉阻塞 | 权威端按表 7.1 第 3 列逐个抽离纯原子 $\Delta\mathcal{S}$ 函数替换原版 `*Presentation` 入口，零视觉调用、零演出 `wait()`；客户端仅消费权威产出的 $\mathcal{S}$ 变化派生本地演出 |
| **V-04** | **镜头/玩家输入事件锁死复活后控制权** | `DeathLoopLogic.lua:268-287`；`HubPresentation.lua:105-225` | `StartDeathLoop` 把解锁战斗移动 `ToggleCombatControl(..., true, "DeathLoopStart")` 放在 `StartDeathLoopPresentation`（8 处 `wait()`）与 `NotifyOnPlayerInput("ReattachCameraOnInput")`（等玩家按键回挂镜头）之后！零输入/无头环境下英雄永久锁死，这正是 D136 R14–R21 跨 8 轮才排查出的灾难根因 | 权威端进 `Hub_Main` 后瞬时置位 `M-09`/`H-08`/`H-17` 解除所有控制锁，**永不等待 `StartDeathLoopPresentation` 或 `ReattachCameraOnInput` 视觉镜头回调** |
| **V-05** | **全员输入锁按原版演出函数名列表硬编码触发** | `src/hack/seat_block.lua:51-119` | `ALL_ENTRIES` 挂接全部 `*KillPresentation` / `*StageTransition` / `BossIntro` / `LastKillPresentation`，把原版视觉演出生命周期直接绑定为全席位逻辑冻结窗口 `H-17` | 解绑演出函数与 `H-17` 语义锁：仅真正的非视觉玩法约束（如被抓取 `PolyphemusGrab`、倒地 `H-08=downed`、跨房加载屏障 `MP-02`）可写 `H-17`，纯击杀慢动作/播片不再锁死逻辑 |
| **V-06** | **纯视觉原语从权威反向打包镜像进状态信道** | `src/hack/pres_mirror.lua:1-58`；`src/hack/room_intro.lua:317-340`；`src/protocol/messages.lua:289, 362-432` | 在权威端挂钩 `PanCamera`/`FadeOut`/`ShakeScreen`/`PlaySound`/`SetAnimation`/`DisplayInfoBanner` 并编码进 `snap2.room` 与 `ev2`，直接违背“权威零视觉、客端由 $\mathcal{S}$ 派生 $\mathcal{V}$” | 整块删除 `pres_mirror.lua` 及 `messages.lua` 中全部视觉字段；客端从 $\mathcal{S}$ 与 `E_STATE_EVENT` 确定性派生镜头/横幅/音效/粒子 |
| **V-07** | **输入源不对称与人类/AI/键鼠/手柄特判（一票否决项）** | `src/client/play.lua:104-110, 226-276, 402-418`；`src/client/guest.lua:62-74, 107-113, 212-226, 269-303`；`src/hack/aim.lua:25-140`；`src/hack/input_route.lua:127-144, 203-230`；`src/client/own_seat.lua:636-724, 857-912`；`native/host-input/local-device.hpp:80-182` | 代码中充斥 `isAiLocked()`、`aiLocked`、`needsLocalPad`、`"human-native"`、`NATIVE_FIRST/SECONDARY`、`UseMouse = false`、`pausePadDriving`、前景窗口鼠标准星读取——把人类键鼠、人类手柄、AI、CLI 拆成截然不同的内核路径，彻底违反公理 A1 边界条件源对称性 | 全部删除上述源特判代码；统一所有外部源（人类键鼠/手柄、AI、CLI、$\varnothing$）到第 5 节单一语义边界接口 $\mathcal{B}(t)$，内核 $T$ 零源分支 |

---

## 第 7 节：第 3 层「输出视觉/听觉层 $f$」——全量 DOF 跃迁 $\Delta\mathcal{S} \mapsto \mathcal{V}_{\text{anim/cutscene/fx}}$ 分解与「零视觉 + 零 I/O 自发演进」证明

> **第一性原理核心命题**：在严格单向三层架构中，**第 3 层 $f$ 只是 $(\mathcal{S}(t), \Delta\mathcal{S}(t))$ 的只读投影**。再复杂的动画、过场与特效，都只对应极简且精确的几个 DOF 跳变 $\Delta\mathcal{S}$。本节对原版脚本与 H2T 实扫得到的**全部 10 大类 35 项状态转移动画、演出与过场**进行穷举分解，并严格证明：**哪怕将第 3 层一切渲染、动画、过场、特效、音效、UI 与第 1 层全部输入输出外设 100% 删除，第 2 层的全部自由度 $\mathcal{S}(t)$ 依然会在初值 $\mathcal{S}(0)$ 与边界条件 $\mathcal{B}(t)$ 驱动下自发、无阻塞、无死锁地完成演进，且与完整视觉运行时严格同构。**

### 7.1 全量 DOF 跃迁 → 动画 / 过场 / 特效映射表（$\Delta\mathcal{S} \mapsto \mathcal{V}_{\text{anim/cutscene/fx}}$，实扫 479 原版脚本 + H2T）

> 表格严格限定第 3 列只允许引用第 2 节定义的精确 DOF ID（`W-*`/`P-*`/`R-*`/`M-*`/`H-*`/`E-*`/`O-*`/`PR-*`/`MP-*`）并写明变更前后值；第 4 列全部元素标注为 **100% 可删除**。

#### 类别 A：进房、离房与区域横幅演出

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 (Boundary Condition / Guard) | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点（视觉反向阻塞/污染） |
|---|---|---|---|---|
| **标准/坠落/传送门/Boss 进房演出** `StartRoomPresentation` (`RoomPresentation.lua:5-102`), `RoomEntranceStandard` (`:323-363`), `RoomEntranceBoss` (`:405-494`), `RoomEntranceDrop` (`:496-555`), `RoomEntrancePortal` (`:557-608`), `RoomEntranceChronos` (`PresentationBiomeI.lua:426-531`), `RoomEntranceBossPrometheus` (`PresentationBiomeP.lua:2-47`), `RoomEntranceTyphonHead/EM` (`PresentationBiomeQ.lua:1263-1478`) | `LoadMap` 完成且 `MP-02 roomBarrier.phase: "waiting" → "running"`（或单房加载边界到达） | `M-01 room.Inst += 1`；`M-02 room.Flipped` 应用到物理碰撞；`H-02 hero(p).tpEpoch += 1` 且 `H-01 hero(p).pose → HeroStartPoint`；`M-08 CameraClamps` 置为初始区；`H-17 inputBlockReasons` 进房锁置入并立即解除（`∅`）；随后触发 `M-04 Encounter.InProgress: false → true` | 英雄入场行走/坠落/传送门动画、`AdjustZLocation`、黑屏淡入 `FadeIn`、镜头 `PanCamera`/`FocusCamera`、进门音效、长达 `0.5s–3.5s` 的 `wait(roomIntroSequenceDuration)` 与多段 `wait(0.03..2.5)` | • 原版 `StartRoomPresentation` 内夹带 `Teleport` + `AddInputBlock` 并阻塞 `StartEncounter`；<br>• `src/hack/authlean.lua:8` 保留 `wait()` 阻塞权威；<br>• `src/hack/room_intro.lua:317-340` 把 `room.intro` 视觉元数据打包进状态快照；`src/client/room_intro.lua:1-18` 在客端重跑原版演出 |
| **离开战斗房 / 离开 Hub 演出** `LeaveRoomPresentation` (`RoomPresentation.lua:945-1019`), `LeaveHubRoomPresentation` (`HubPresentation.lua:40-103`), `LeaveRoom` (`RoomLogic.lua:4159-4299`) | 过门共识 `MP-03 exitVote.result == "approved"` 或 Hub 出发 `MP-09 hubDepart` 达成 | `M-06 room.Leaving: false → true`；`H-17 inputBlockReasons += {"LeaveRoom"}`；`H-12 CollideWithObstacles → false`；清理当前房 `E-*`/`O-*`/`PR-*`；`R-02 RoomHistory` 追加当前房；`W-13 NextSeeds` 步进并触发下一房 `M-01/M-02/M-03` | 英雄走过门动画、黑屏 `FadeOut`、角色台词 `WaitForSpeechFinished`、门光效、强制 `wait(0.7)+wait(0.4)+wait(0.02)`（Hub 为 `wait(0.5)+wait(0.25)`） | • 原版 `LeaveRoomPresentation` 强塞 `1.12s + WaitForSpeechFinished` 才推进 `LoadMap`；<br>• `src/hack/seat_block.lua:60` 锁全席输入；`src/hack/authlean.lua:8` 权威仍睡完离房 `wait()` |
| **区域/提示横幅** `DisplayInfoBanner` (`UIPresentation.lua:1-151`), `DisplayBiomeLocationBanner` (`src/hack/room_intro.lua:325-338`) | 首次进入新区域（`R-02 EnteredBiomes` 变更）或达成世界事件 | **$\Delta\mathcal{S} = \varnothing$**（纯只读投影，零状态修改） | 横幅 UI 控件、字体缩放、淡入淡出、`wait(0.25..)` 与音效 | • `src/hack/room_intro.lua:325-340` 污染 `snap2.room.bnr`；`src/hack/pres_mirror.lua:13-15` 转发 `toast` 视觉事件 |

#### 类别 B：关门 / 开门与遭遇起止演出

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **关门与锁定出口** `CloseDoorForRun` (`RunLogic.lua:2217-2220`), `StartEncounter` (`EncounterLogic.lua:67-73`) | 进入含战斗遭遇房间，边界 `M-04 Encounter.InProgress: false → true` | `M-06 room.ExitsUnlocked → false`；`R-02 ClosedDoors[doorId] = true`；`O-03 obj(door).state → "locked"`；`M-05 room.ScaleLock` 锁定在线席数 | 关门石闸动画、尘土粒子、关门重低音 SFX | 无反向阻塞（原版 `CloseDoorForRun` 0 `wait`）；但 H2T `pres_mirror.lua:30-31` 冗余镜像了静态门 `SetAnimation` |
| **清房结算与开门解锁演出** `EndEncounterEffects` (`RoomLogic.lua:2869-3009`), `EncounterEndPresentation` (`EncounterPresentation.lua:156-158`), `UnlockRoomExits` (`RoomLogic.lua:3778-3845`), `DoUnlockRoomExits` (`RoomLogic.lua:3871-4021`), `ExitDoorUnlockedPresentation` (`RoomPresentation.lua:1080-1098`) | 必杀敌数归零（`CheckAllRequiredKillEnemiesDead == true`）或生存计时 `M-04 ElapsedTime >= TimeLimit` | `M-04 Encounter.InProgress → false`, `Completed → true`；`R-05 EncounterClearStats` 累加；`M-06 room.ExitsUnlocked: false → true`；为每扇可用门写入 `O-03 obj(door).state: "locked" → "unlocked"` 及 `O-04 metadata(nextRoomName, rewardType, lootName)`；触发清房回复/祝福回调（`H-04/H-05/H-10`） | 胜利号角音效、清房闪光、门锁碎裂 VFX、门牌图标浮现动画、`wait(UnlockExitsWait)` + 多次 `wait(0.02..0.1)` | • 原版 `UnlockRoomExits` / `EndEncounterEffects` 在逻辑状态切换前插了 `wait(0.2..UnlockExitsWait)`；<br>• H2T 遗漏了 `O-04` 门目标/奖励元数据，客端只能靠旧视觉钩子猜门牌 |
| **特殊遭遇助战/挑战登场演出** `EliteChallengeSpawnPresentation` (`EncounterPresentation.lua:78-111`), `SurvivalEncounterStartPresentation` (`:625-664`), `Artemis/Icarus/Heracles/Athena/NemesisSpawnPresentation` (`:267-302, 1032-1064, 1146-1257, 1416-1536, 1605-1731`) | 房间配置特殊遭遇（厄里斯/赫拉克勒斯/复仇女神/雅典娜/阿尔忒弥斯/伊卡洛斯/生存/精英挑战） | 生成对应 NPC/挑战怪实体加入 `E-01..E-09`；`AthenaSpawnPresentation` 清除在场敌弹 `PR-*` 并暂停/恢复 `R-04 BlockTimerFlags`；`Heracles`/`Nemesis` 写入 `R-05` 遭遇竞速计数与对话记录 `P-08`/`W-05` | 角色降临特效、全屏变暗、镜头拉向助战 NPC、开场台词 `PlayTextLines`、多达 `2.0s–5.0s` 的 `wait()`/`waitUnmodified()` | • 原版 `Heracles`/`Nemesis`/`AthenaSpawnPresentation` 在演出函数内调用 `AddInputBlock`/`AddTimerBlock`/`ExpireProjectiles`/`Teleport` 并夹带数秒 `wait()`；<br>• `authlean.lua` 保留了全部 `wait()` 阻塞刷怪 |

#### 类别 C：怪物生成、受击、击退、硬直与死亡动画

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **怪物波次生成与唤醒** `HandleEnemySpawns` (`EncounterLogic.lua:458-608`), `SetupAI` (`RoomLogic.lua:3557-3592`) | 遭遇开启或前一波怪清空，且逻辑波次间隔 `Δt` 到达 | `M-04 CurrentWaveNum += 1`；新增 `E-01..E-09`（模板、位置 `E-02`、缩放后 `E-03 maxHp/maxArm/sh`、精英词缀）；唤醒计时满后进入 `DoAttack`（`EnemyAILogic.lua:2032-2182`）更新 `E-09 activeAttackState` | 传送阵地面光圈 VFX、怪物破土/现身动画、生成音效 | • `src/hack/cutscene.lua:574-595` 的 `waitBarrier` 钩住 `SetupAI`/`DoAttack`，在过场屏障未收客户端视觉回报前强行挂起全部怪物 AI 协程 |
| **怪物受击、护甲/盾消耗、击退、硬直与 Debuff** `DamageEnemy` (`CombatLogic.lua:1470-1590`), `ApplyForce`/`ApplyUpwardForce` (`:2622-2623`), `DisplayDamageText` (`CombatPresentation.lua:1302-1422`), `UnitInvulnerableHitPresentation` (`:1665-1673`) | 玩家弹体/招式命中怪物碰撞体且 `E-04 invulnerableFlags == ∅` | 扣减 `E-03 hitShields` 或 `healthBuffer` 或 `health`；若带效果则更新 `E-05 activeEffects` / `E-06 activeEchoes` / `E-07 speedMultiplier`；若有击退/击飞则权威物理更新 `E-02 (x,y,z)`；若有硬直则中断 `E-09 activeAttackState` | 受击闪白 `Flash`、抖动 `Shake`、受击飘字 `DisplayDamageText`、命中顿帧音效、免疫金属音 VFX、受击粒子 | • `src/hack/world_view.lua:919-921` 冗余写入 `hitT`；`src/hack/pres_mirror.lua:13-25` 镜像 `Flash`/`Shake`/`combat_text`；同时真正独立的状态 `E-03`(普通怪黄甲/盾) 与 `E-05/E-06/E-07` 反倒缺失！ |
| **普通怪死亡与最后一击慢动作** `KillEnemy` (`CombatLogic.lua:2845-2919`), `Kill` (`:3831-3951`), `KillPresentation` (`CombatPresentation.lua:3397-3455`), `PostEnemyKillPresentation` (`:1228-1275`), `LastKillPresentation` (`:2506-2546`) | `E-03 enemy(k).health <= 0`（且无待触发阶段过渡） | `E-03 alive: true → false` 并移出活跃实体表；清除该实体 `E-05`/`E-06`；`W-11 EnemyKills`/`R-05 EnemyKills` 递增；若为房间最后必杀怪则触发清房判定（见类别 B） | 死亡消散动画、击杀粒子、最后一只怪的慢动作缩放 + 镜头特写 + `waitUnmodified(0.15+0.5+0.1+0.2 = 0.95s)` | • 原版 `LastKillPresentation` 加 `AddInputBlock` 并 `waitUnmodified(0.95s)`；<br>• `src/hack/seat_block.lua:60` 将 `LastKillPresentation` 列为全员锁输入，视觉慢动作反向冻结所有席位 0.95s |

#### 类别 D：主角普攻、Ω 蓄力、冲刺、受伤、死里逃生、倒地与复活演出

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **普攻 / Ω 蓄力 / 释放与冲刺奔跑** `DoWeaponCharge` (`WeaponLogic.lua:1015-1135`), `DashManeuver`/`CheckDashManeuverEnd` (`:235-293`), `OnWeaponFired` (`CombatLogic.lua:3142, 3287`) | 外部边界 `E_ATK_CHARGE_START/STAGE/FIRE/CANCEL` 或 `E_ATK_SPRINT_END` + `E_POSE` | 更新 `H-16 weaponChargeState`；扣减 `H-05 mana` / `H-13 ammo` / `H-14 spellCharge`；更新 `H-03 locomotionState` 与 `H-12 InvulnerableFlags.Blink / PhasingFlags.Blink`；更新 `H-11 activeEffects`（如黑衣盾）；生成持续场弹体 `PR-01..PR-03` 或掉落 `O-01 LobAmmoPack` | 挥砍刀光、Ω 蓄力法阵光环、完美时机闪光/叮声、冲刺残影、奔跑脚底尾迹、武器动画剪辑 | • 现存 H2T 通过 `hack/host_input.lua`/`guest_input.lua`/`input_route.lua` 走虚拟手柄回放按键而非语义边界；`world_view.lua` 钩 `SetAnimation` 反推动作并传 `clip`/`c="fx"` |
| **主角受伤与受击无敌帧** `DamageHero` (`CombatLogic.lua:1730-1850`), `HeroDamagePresentation` (`EventPresentation.lua:147-289`) | 敌弹/陷阱/碰撞命中英雄且 `H-12 invulnerableFlags == ∅` | 依序扣减 `H-06 hitShields` → `healthBuffer` → `H-04 health`；累加 `H-18 recentHeroDamage` 与 `R-06 TotalDamageTaken`、`M-04 PlayerTookDamage(p)=true`；若累计超阈值则置 `H-12 InvulnerableFlags.Frame = true`（1.3s 后由 $\Delta t$ 自动清除）；若带强击退发 `E_HERO_FORCE` | 屏幕红边血雾、手柄震动、镜头微震、受击台词、飘字、受击红闪 | • 原版 `HeroDamagePresentation` 无 `wait()`，但 H2T 缺失 `H-06`/`H-12` 导致客端无法同步受击无敌帧与护甲消耗 |
| **死里逃生（Death Defiance）触发演出** `CheckLastStand` (`CombatLogic.lua:2274-2424`), `PlayerLastStandPresentationStart/End` (`CombatPresentation.lua:693-772`), `BlockDeathLastStandPresentationStart/End` (`:870-939`), `InfiniteLastStandPresentationStart/End` (`:1095-1161`) | `H-04 health <= 0` 且 `H-07 #lastStands > 0`（或 `M-10 InfiniteDeathDefiance == true` 或 `MapState.UsedBlockDeath == false`） | 弹出 `H-07 lastStands` 栈顶条目，`lastStandsUsed += 1`；恢复 `H-04 health` 与 `H-05 mana`；清除敌弹 `PR-*` 与负状态 `H-11`；置 `H-12 InvulnerableFlags.LastStand` 限时无敌；若条目含 `ExpiresKeepsake` 则写入 `R-06 ExpiredKeepsakes` | 全屏时停慢放、黑白高对比滤镜、莲花/符文爆裂 VFX、特写镜头、复活语音、强制 `wait(0.06)+waitUnmodified(0.3+1.1)=1.46s` | • 原版 `CheckLastStand` 同步调用 `PlayerLastStandPresentationStart`（含 `1.46s` `waitUnmodified`）与 `ToggleCombatControl`，阻塞权威协程；<br>• H2T 把 `H-07` 降维为整数 `ls`，丢弃具体条目属性 |
| **联机单席倒地与下房 1 HP 复活** `Down.kill`/`Down.confirm` (`src/hack/down.lua:151-170, 211-235, 322-345`) | 某席 `H-04 health <= 0` 且 `H-07 #lastStands == 0`，但尚有其他在线席 `H-08 == "alive"`；随后全队进入下一房 | **倒地**：`H-04 health → 0`、`H-08 lifeState: "alive" → "downed"`、`H-12 InvulnerableFlags/UntargetableFlags/PhasingFlags += {"H2TInert"}`、`H-17 inputBlockReasons += {"down"}`；<br>**下房复活**：进新房 `M-01` 变化后 `H-08: "downed" → "alive"`、`H-04 health → 1`、`H-12`/`H-17` 移除 `"H2TInert"` | 倒地跪地姿态动画、头顶倒地标记、屏幕灰显、队友救援/下房复活光效 | • `src/hack/down.lua` 状态转移本身已接近纯逻辑（0 `wait`），但协议层 `H-08` 降维为 `al: bool` 混淆了 `downed` 与 `dead_hub` |

#### 类别 E：全部 8 大 Boss + 迷你 Boss 登场、转阶段、假死与击杀过场

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **通用 Boss 登场过场** `BossIntro` (`EncounterLogic.lua:1824-1968`) | 进入 8 大 Boss 房且 `Encounter.SpawnsSkipped ~= true` | 激活 Boss 实体 `E-01..E-09`；若触发首见/主线开场对白则推进 `W-05`/`P-08 TextLinesRecord`；设 `M-08 CameraClamps`；置 `M-04 Encounter.InProgress = true`；解除开场锁 `H-17 → ∅` | 镜头拉向 Boss、Boss 名牌横幅、Boss 登场台词 `PlayTextLines`、挑衅动画、5 处 `wait()`（约 `2–6s`） | • `src/hack/cutscene.lua:598-630` 自动把 `BossIntro` 包进 `HoldCutsceneBarrier`，全图冻结等全部客户端播完；<br>• `src/hack/seat_block.lua:60` 锁全席；`authlean.lua` 保留全部 `wait()` |
| **通用 Boss 阶段过渡** `BossStageTransition` (`EncounterLogic.lua:1996-2071`)（波吕斐摩斯/赫卡忒/斯库拉/厄里斯/普罗米修斯/提丰共用） | Boss `E-03 health / maxHealth <= stage.TransitionHealthThreshold` | `E-08 aiStageActive += 1`, `inTransition: true → false`；切换 Boss 可用招式集与 `E-04 invulnerableFlags`（转阶段无敌开关）；按阶段配置生成召唤怪加入 `E-*` | 转阶段怒吼动画、无敌护盾粒子、镜头微震、语音台词、`wait(aiStage.WaitDuration or 2.0)` | • 原版 `wait(aiStage.WaitDuration or 2.0)` 将逻辑阶段切换拖延 2s；`cutscene.lua` 进一步施加全局屏障 |
| **赫卡忒转阶段 / 暗面 / 击杀** `HecateStageTransition1/2` (`EnemyAILogic.lua:6299-6333`), `HecateDarkSideTransform/EndPresentation` (`PresentationBiomeF.lua:374-433`), `HecateKillPresentation` (`:76-196`), `HecateKidnappingExitPresentation` (`:444-473`) | 赫卡忒血量达 66%/33% 阈值（`EnemyData_Hecate.lua:312, 367`）或 `E-03 health <= 0`（`:216`） | **转阶段**：`E-08 aiStageActive += 1`、`E-02 Teleport` 到中场、置 `E-04 invulnerableFlags` 并生成火环/女巫小怪 `E-*`；<br>**暗面**：`H-15 SessionMapState.DarkSide` 切换、`E-02 Teleport`；<br>**击杀**：`E-03 alive → false`、清弹体 `PR-*`、清效果 `E-05/H-11`、记 `W-11 EnemyKills`、触发 `M-06 ExitsUnlocked → true` | 分身幻影特效、月环火柱动画、暗面滤镜、击杀台词、慢动作与 `wait(1.5..3.2)` | • 原版 `HecateKillPresentation` / `DarkSide` 夹带 `Teleport`/`ClearEffect`/`ExpireProjectiles`/`AddInputBlock` 与多段 `waitUnmodified`；<br>• `seat_block.lua:54` 与 `cutscene.lua` 锁全图 |
| **斯库拉聚光灯 / 击杀 / 迷你 Boss 击杀** `ScyllaSpotlightPresentation` (`PresentationBiomeG.lua:71-130`), `ScyllaNewSongPresentation` (`:1038-1128`), `ScyllaKillPresentation` (`:55-69`), `CrawlerMiniBossKillPresentation` (`:1-13`) | 斯库拉血量阶段变更（`EnemyData_Scylla.lua:362-607`）或乐队全灭（`:281`） | 切换聚光灯强化成员 `E-05` 增益与清除在场弹体 `PR-*`；更新群体血条 `M-04 GroupHealth`；击杀后 `E-03 alive → false`、记 `W-11`/`R-05` 并解锁出口 `M-06` | 舞台灯光/音轨 Stem 独奏、聚光灯移动特效、演出台词、高达 `5.4s–10s` 的 `waitUnmodified` / `wait` | • 原版 `ScyllaSpotlightPresentation` 含 `5.4s` 视觉 `waitUnmodified` 夹带 `ExpireProjectiles`；`seat_block.lua:53-54` 锁全席 |
| **刻耳柏洛斯潜地转场与击杀** `CerberusStageExit/Enter` (`PresentationBiomeH.lua:388-480`), `InfestedCerberusKillPresentation` (`:1-141`) | 刻耳柏洛斯血量阶段阈值（`EnemyData_InfestedCerberus.lua:382, 480`）或击杀（`:17`） | `CerberusStageExit`：清 `E-05` 效果、`E-04 untargetable/invulnerable → true`、召唤小怪波次 `E-*`；`CerberusStageEnter`：小怪清完后 `E-02 Teleport` 回场、`E-04 → false`、`E-08 aiStageActive += 1`；击杀：`E-03 alive → false`、`W-11`/`M-06` 更新 | 岩浆潜地/破土特效、黑瘴净化动画、多段 `wait(0.85+0.5+1.2+0.2)` 与镜头摇晃 | • 原版 `CerberusStageEnter` 将 `Teleport` 埋在 6 处视觉 `wait()` 之后；`seat_block.lua:54` 锁全席 |
| **克洛诺斯小阶段 / 大转阶段 / 击杀 / 圣殿出口** `ChronosMinorStageTransition` (`PresentationBiomeI.lua:694-702`), `ChronosPhaseTransition` (`:704-890`), `ChronosKillPresentation` (`:11-131`), `ChronosSanctumExitPresentation` (`:1550-1583`) | 血量达小阶段或 P1→P2 / P2→P3 阈值（`EnemyData_Chronos.lua:375-593`）或终结击杀（`:30`） | **大转阶段**：`E-08 currentPhase: 1→2`（或 `2→3`）、`M-04 ChronosTransition` 开关、`E-04/H-12 invulnerableFlags` 开关、清召唤怪 `E-*` 与弹体 `PR-*`、清 `E-05/H-11`、回收并满载 `H-13 ammo`、**`E-02/H-02 tpEpoch += 1` 强传至 P2/P3 竞技场**、**`M-08 ArenaZone: 1→2→3`**、P3 置 `M-10 InfiniteDeathDefiance = true`；<br>**击杀/出口**：`E-03 alive → false`、`R-01 Cleared → true`、`W-06`/`W-10`/`W-11` 更新、`ChronosSanctumExitPresentation` 触发 `LoadMap` | 沙漏破碎、金色时空裂缝、全屏倒计时钟盘 VFX、台词 `PlayTextLines`、长达 `4.77s`（转阶段）与 `10.8s`（击杀）与 `3.4s`（圣殿出口）的 `wait()` | • **全游戏最典型违宪耦合**：`ChronosPhaseTransition` 与 `ChronosSanctumExitPresentation` 将最关键的跨竞技场强传、`ArenaZone` 切换与 `LoadMap` 夹在 5–10 秒纯视觉 `wait()` 中间；<br>• `cutscene.lua` 又额外冻结全图等客端播完；`M-08 ArenaZone` 尚未纳入状态闭包 |
| **波吕斐摩斯抓取与击杀** `PolyphemusPlayerGrabApply/ClearPresentation` (`PresentationBiomeN.lua:5-45`), `GenericBossKillPresentation` (`CombatPresentation.lua:2590-2710`) | 独眼巨人抓取命中某席或 `E-03 health <= 0`（`EnemyData_Polyphemus.lua:25`） | **抓取**：仅对被抓席 $p$ 施加 `H-17 inputBlockReasons += {"PolyphemusGrab"}` 与 `H-02` 跟随位移，释放/Boss 死亡时清除 `H-17`；<br>**击杀**：`E-03 alive → false`、清 `PR-*`/`E-05`、`W-11`/`M-06` 更新 | 被抓咀嚼动画、巨手特效、击杀爆炸慢放、台词与 `wait(1.17+0.3)` | • 原版 `PolyphemusPlayerGrabClearPresentation` 把 `RemoveInputBlock` 押后 `1.47s` 演出时长；`seat_block.lua:53` 锁全席 |
| **厄里斯自强化与击杀** `ErisSelfBuffApply/Clear` (`PresentationBiomeO.lua:60-99`), `ErisKillPresentation` (`:101-221`) | 厄里斯阶段自伤增益或 `E-03 health <= 0`（`EnemyData_Eris.lua:59`） | 更新厄里斯伤害倍率效果 `E-05`；击杀后 `E-03 alive → false`、清 `PR-*`/`E-05`、`W-11`/`M-06` 更新 | 苹果爆炸粒子、火焰光环、击杀飞走演出、`waitUnmodified(0.2+2.0)` | • 原版 `ErisSelfBuffApply` 睡 `2.2s` 视觉演出；`seat_block.lua:53` 锁全席 |
| **普罗米修斯记忆火浪与击杀** `PrometheusMemoryIntro/OutroPresentation` (`PresentationBiomeP.lua:610-727`), `PrometheusKillPresentation` (`:134-212`) | 普罗米修斯阶段触发记忆火浪或 `E-03 health <= 0`（`EnemyData_Prometheus.lua:40`） | **记忆阶段**：`E-04 invulnerableFlags` 开关、`E-05` 清控、按安全区顺序发射火浪弹体 `PR-*`；<br>**击杀**：`E-03 alive → false`、清 `PR-*`、`W-11`/`M-06` 更新 | 预知闪光、三道跑道高亮投影、击杀离场台词、高达 `9.45s` 的 `wait()` | • 原版 `PrometheusKillPresentation` 把 `RemoveInputBlock`/`RemoveTimerBlock` 押后到 `9.45s` 视觉结束；`seat_block.lua:54` 锁全席 |
| **提丰转阶段 / 假死 / 击杀（含极端措施与札格柔斯）** `TyphonHeadStageTransition/EM` (`PresentationBiomeQ.lua:1574-1891`), `TyphonChronosStageTransition` (`:1936-1959`), `TyphonFakeDeathTransition` (`:291-411`), `TyphonFakeDeathKillPresentation` (`:443-563`), `TyphonHeadKillPresentation` (`:1-44`), `TyphonSpecialKillPresentation` (`:46-166`), `ZagreusDeathDefiancePresentation` (`EventPresentation.lua:3869-3944`), `ZagreusKillPresentation` (`CombatPresentation.lua:4596-4716`) | 提丰血量阈值（`EnemyData_TyphonHead.lua:336-444`）、假死分支或终结击杀（`:13`）；札格柔斯复生/击杀 | **转阶段**：`E-08 aiStageActive += 1`、清召唤怪 `E-*` 与弹体 `PR-*`、清 `E-05`、EM 形态含 `E-02/H-02` 强传与 `Chronos` 协同；<br>**假死**：`W-06 GameState.TyphonFakeDeathCount += 1`、`E-08 currentPhase += 1`、回血 `E-03`、`H-02` 强传、清召唤怪；<br>**击杀**：`E-03 alive → false`、`R-01 Cleared → true`、`W-06 TyphonDefeatedWithStormStop`、`W-03` 世界资源、`W-10`/`W-11` 更新；<br>**札格柔斯**：复生回满 `E-03` / 击杀置 `alive → false` | 巨首咆哮、暴雨雷电特效、宙斯/奥林匹斯助战雷击 VFX、假死黑屏与复起、长达 `10–15s` 的 6–13 处 `wait()` | • `TyphonFakeDeathTransition` 内含 10 处 `wait()` 夹带写 `GameState.TyphonFakeDeathCount` 与 `Health`/`CurrentPhase`；<br>• `cutscene.lua:571-573` 曾因 `TyphonHeadStageTransition` 同步调 `SetupAI` 导致过自死锁补丁；`seat_block.lua:55-58` 全员锁输入 |

#### 类别 F：祝福、掉落、商店、血泉与采集交互演出

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **房间奖励生成演出** `SpawnRoomReward` (`RewardLogic.lua:303-423`) | 清房完成（`M-04 Completed == true`） | 按 `R-03 RewardStores` + `W-13 RNG` 抽取奖励，新增 `O-01..O-04`（位置、类型 `loot`/`pickup`、每席份额 `shareBySeat`） | 奖励从天坠落弹跳动画、光柱、叮声、`wait(currentRoom.SpawnRewardDelay)` | • 原版 `SpawnRoomReward` 睡 `SpawnRewardDelay` 后才把实体写入世界态；零视觉下应瞬时生成 `O-*` |
| **拾取祝福与选择界面** `UseLoot` (`InteractLogic.lua:621-691`), `OpenUpgradeChoiceMenu` (`UpgradeChoiceLogic.lua:2-111`), `HandleUpgradeChoiceSelection` (`:940-1071`) | 边界 `E_INTERACT(p, lootId, "use")` → 随后 `E_BOON_CHOOSE(p, opportunity, choice)`（或 `reroll`） | **交互开启**：生成本席 `MP-07 boonOffers(p)`，`O-04 shareBySeat[p]: "available" → "claimed"`（商店祝福同步扣 `P-01 Money`）；<br>**选择确认**：追加/升级 `H-10 hero(p).traits`、更新 `P-10 LastPickedTraitName`、`W-11 TraitsTaken`、消耗 `O-04 → "consumed"`（全席领完则 `O-03 → "taken"`）、递增 `MP-07 lastGrant(p)`；若骰子重随则 `R-06 NumRerolls -= 1` 并刷新 `MP-07` | 神明立绘浮现、祝福卡片滑入、粒子爆发、神明语音、菜单打开/关闭 `waitUnmodified(0.25+0.5)` 与选后 `waitUnmodified(0.8+0.4+0.8+0.2 = 2.2s)` | • 原版 `OpenUpgradeChoiceMenu` 与 `HandleUpgradeChoiceSelection` 合计阻塞约 `3.0s` 视觉 `waitUnmodified` 才提交并释放输入锁；H2T 协议层 `MP-07` 已实现无菜单直选，但权威端如调用原版路径仍会吃等待 |
| **商店购买与消耗品/血泉拾取** `SpawnStoreItemInWorld` (`StoreLogic.lua:619-675`), `UseConsumableItem` (`InteractLogic.lua:979-1099`), `UseHealthFountain` (`:741-817`) | 边界 `E_INTERACT(p, objId, "use")` 且钱包 `P-01 Money >= O-04 costAmount` | 扣减 `P-01 Money`；增加 `P-01`/`W-03 Resources` 或恢复 `H-04 health`（血泉）或增 `H-04 maxHealth`/`H-05 maxMana`/`H-07 lastStands`；`O-03 state → "used"/"taken"`；更新 `R-05 WellShopPurchases`/`SurfaceShopPurchases` | 喷泉水流动画、加血绿光、金币飞散、买东西音效、血泉 `wait(0.4+0.2)` | • 原版 `UseHealthFountain` 含 `0.6s` `wait()`；H2T 缺 `O-04` 商品价格与血泉类型元数据 |
| **资源采集小游戏（徒手/铲/镐/驱魔/钓鱼）** `UseHarvestPoint`/`Shovel`/`Pickaxe`/`Exorcism`/`FishingPoint` (`HarvestLogic.lua:329-388, 418-520, 556-658, 696-813, 976-1042`) | 边界 `E_INTERACT(p, nodeId, "use")` 且已解锁对应工具 `W-04` | `O-03 obj(node).state: "available" → "used"`；发放资源至 `P-01 Resources`（或世界资源 `W-03`）；更新 `W-11` 采集/钓鱼/驱魔统计 | 弯腰采药/挥铲/挥镐动画、驱魔节拍 UI、浮漂上钩 QTE 动画、`wait(0.25..0.3)` | • 原版采集函数内含工具动画 `wait()` 与 QTE UI 阻塞；零视觉内核下按语义边界直接判定完成并写入 `O-03`/`P-01`/`W-11` |

#### 类别 G：共享主线对话与私聊对话演出

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **共享主线对话与选项投票** `PlayTextLines` (`NarrativeLogic.lua:190-310`), `DisplayTextLine` (`:652-772`), H2T `src/authority/dialogue.lua` | 触发主线 NPC 交互或 Boss/剧情钩子，随后收到边界 `E_TALK(p, op, choiceIdx)` | 启动/推进 `MP-04 sharedDialogue(lineIndex, vote)`；结束时写入 `W-05 TextLinesRecord[l] = true`、`TextLinesChoiceRecord[l] = choice`、`R-06` 本夜记录，并执行该段对话绑定的解锁/发奖回调（如 `W-01`/`W-06`/`W-08`/`P-07`） | 角色立绘进出动画、打字机文本框、角色配音语音、镜头微拉、`wait(0.3)+waitUnmodified(0.1+0.2+0.3)` | • 原版 `PlayTextLines` 强等语音/打字机/确认键并加 `AddInputBlock`；H2T 权威应只推进 `MP-04` 状态机与 `W-05` 写入，绝不等配音时长 |
| **非主线私聊与送礼对话** `PlayTextLines`（非 `MAINLINE`），H2T `src/client/talk_local.lua` / `src/hack/team_gift.lua` | 席位 $p$ 触发非主线对话或送礼边界 `E_INTERACT(p, npc, "use" / "gift")` | 仅修改本席 `P-08 TextLinesRecord/SpeechRecord` 与 `P-07 GiftRecord`（扣除 `P-01` 礼物资源、可能获得首次回礼信物写入 `P-03`/`H-10`），经 `E_SEAT_UPLINK` 回写权威；**不影响其他席位与世界时钟** | 本地立绘、对话框、配音、送礼爱心粒子 | • 已正确本地化隔离（D068）；零视觉模式下直接推进 `P-07`/`P-08` 无需打开对话框 UI |

#### 类别 H：死亡回三岔路口与复活循环演出

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **全灭死亡与血池回归** `KillHero` (`DeathLoopLogic.lua:2-152`), `DeathPresentation` (`RoomPresentation.lua:1228-1378`) | 全部在线席均无 `H-07 lastStands` 且 `H-04 health <= 0`（单人直接触发，多人见 `down.lua:231-252`） | `H-08 lifeState → "dead_hub"`；`H-04 health → maxHealth`、`H-05 mana → maxMana`；清 `H-11`/`E-*`/`PR-*`；`P-01 Money` 与 `RunResource` 清零；`W-06 GamePhaseRunsRemaining -= 1`；`W-10 RunHistory` 追加本夜记录并写 `CauseOfDeath`/`LastKilledByName`；`M-02 Flipped → false`；**`M-09 CurrentHubRoom → nil, PreviousDeathAreaRoom → nil`**；`MP-08 hubMode → "local"`；`LoadMap("Hub_Main")` | 死亡慢动作定格、梅利诺厄消散“返归暗影”VFX、黑屏血色横幅 `DeathEscapeVFX`、死亡语音、`wait(0.5)` + `DeathPresentation` 多秒演出 | • 原版 `DeathPresentation` 夹带 `CleanupEnemies`/`ExpireProjectiles`/`ClearEffect`/`AddInputBlock`/`ToggleCombatControl`；<br>• `cutscene.lua:150-168, 647-670` 在死亡时挂起 `CutsceneBarrier` 等客户端播完 `DeathPresentation` 才继续 `LoadMap`！ |
| **血池爬出复活 & 通关后回归 & Hub 内换区** `StartDeathLoop` (`DeathLoopLogic.lua:268-287`), `StartDeathLoopPresentation` (`HubPresentation.lua:105-225`), `HubPostCreditsStartPresentation` (`:5558-5678`), `DeathAreaSwitchRoom` (`DeathLoopLogic.lua:289-329`) | 刚加载 `Hub_Main` 且 `M-09 CurrentHubRoom == nil`（血池复活）vs `CurrentHubRoom ~= nil`（Hub 换区/重连） | **血池复活**：`M-09 CurrentHubRoom → "Hub_Main"`、`H-02 tpEpoch += 1`、`H-01 pose → 血池出口点`、递增花园/坩埚世界刻（`W-02`/`W-09`）、**立即解除 `H-17 inputBlockReasons → ∅`**（`HubPostCredits` 另更新 `W-06 ReachedTrueEnding` 等）；<br>**Hub 换区**：`M-09 PreviousDeathAreaRoom → prev`, `CurrentHubRoom → next`、`R-07 MapStates` 保存并恢复目标区 | 血池水面波纹、爬出起身动画、镜头渐近、8 处 `wait(0.01..1.1)`、**`NotifyOnPlayerInput("ReattachCameraOnInput")`** 等玩家动按键才回挂镜头 | • **重大违宪（D136 R14–R21 根因）**：原版 `StartDeathLoop` 把解锁控制权挂在 `StartDeathLoopPresentation` 与 `NotifyOnPlayerInput("ReattachCameraOnInput")` 之后！零输入/无头模式下英雄永久锁死；<br>• `src/client/cutscene_play.lua:3-12` 仍通过拦截原版函数做复杂补丁 |

#### 类别 I：闪回、记忆插画、区域地图与全屏过场

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **闪回 01/02/03 与记忆序列** `SetupFlashback01/02/03` (`FlashbackPresentation.lua:2-76, 214-269, 357-444`), `Flashback03MemoryPresentation` (`:489-539`), `ShowMemorySequence` (`:662-692`), `SetupFlashbackPlayerUnit*` (`:695-743`), `ConcludeFlashback` (`:788-828`) | 满足特定夜数与剧情条件触发闪回房 | `M-09 SessionState.InFlashback: false → true → false`；临时切换可控角色形态 `H-09`/`MP-06 storyScene.fb`；推进对应主线记录 `W-05`/`W-06`；`ConcludeFlashback` 写入结束标记并调用 `LoadMap` 返回 `Hub_Main`（更新 `M-01/M-09`） | 黑白/暖色回忆滤镜、镜头钳制、旁白字幕、`ShowMemorySequence` 长达 **`waitUnmodified(67.0)`** 的 67 秒纯播片！ | • 原版 `ShowMemorySequence` 硬睡 **67 秒**、`ConcludeFlashback` 把 `LoadMap` 放在 `2.1s` `wait()` 后；<br>• `cutscene.lua` 将其裹进全图冻结屏障等待客端播完 |
| **跨区域地图展示 / 复原插画 / 幕间字幕** `BiomeMapPresentation` (`BiomeMapPresentation.lua:1-141`), `DeathAreaRestorationIllustrationPresentation` (`PresentationBiomeI.lua:2048-2071`), `RunInterstitialPresentation` (`UIPresentation.lua:185-335`) | 跨 Biome 过渡（如 F→G→H→I）或真结局复原剧情节点或夜初幕间语 | `BiomeMap` 更新 `W-11 BiomeMapRecord`；`Interstitial` 更新 `W-16 PlayedRandomRunIntroData`/`PlayedQuestInterstitials`；`RestorationIllustration` 本身 $\Delta\mathcal{S} = \varnothing$（仅由调用方推进 `W-06`） | 手绘地图路线移动动画、魔宠图标动画、43 秒静帧插画 **`waitUnmodified(43.0)`**、幕间黑屏文字淡入淡出（`wait(0.25+2.2+5.0)`） | • 原版复原插画硬睡 **43 秒**、幕间字幕硬睡 **7.45 秒**；<br>• `cutscene.lua:104-149, 184-236` 全部用 `CutsceneBarrier` 阻塞权威等客户端播完 |

#### 类别 J：通关结算与制作人员名单

| 演出/过场名称与原版出处 (`File:Line`) | 触发边界条件 / 前置条件 | 真正发生变化的精确状态自由度 $\Delta\mathcal{S}$ | 纯视觉外壳清单（**100% 可删除**） | 当前 H2T 与原版违宪耦合位点 |
|---|---|---|---|---|
| **通关结算面板** `OpenRunClearScreen` (`RunClearLogic.lua:1-121`), `CloseRunClearScreen` (`:241-254`) | 击败最终 Boss 离开终局房，随后收到 `E_RUN_CLEAR_CLOSE` 边界（或自动完成） | `R-01 Cleared → true`, `VictoryMessage` 确定；`W-10 ConsecutiveClears/TimesCleared/WeaponRecords*` 与 `W-16 PlayedRunClearMessages` 写入；开启并释放 `MP-06 runClearBarrier` | 结算全屏面板 UI、祝福图标逐个弹出动画、印章盖戳音效、5 处 `wait(0.05..0.3)` | • 原版 `OpenRunClearScreen` 阻塞等待用户点击关闭 UI 才推进后续 `KillHero`/`LoadMap`；零视觉模式下应直接提交 `R-01/W-10/W-16` 并自动推进 |
| **真结局片尾制作人员名单** `DeathAreaRestoredToCreditsPresentation` (`PresentationBiomeI.lua:2198-2213`), `SetupEndingCredits`/`EndingCreditsPresentation`/`SpawnCredit`/`EndCreditsExitTimer` (`:2307-2474`) | 真结局触发后进入片尾地图 | `LoadMap` 切入片尾房并置 `MP-06 storyScene.cr`；`EndCreditsExitTimer` 结束时写入真结局完成标记 `W-06 ReachedTrueEnding → true`、移除 `H-17` 并切回 `Hub_Main`（`M-09`） | 飞舟星空背景、星座特效、歌曲播放、`SpawnCredit` 逐行滚动字幕（耗时数分钟 `CreditsData.SongDuration`） | • `src/hack/authlean.lua:108-133` 为 `SpawnCredit` 写了专门的跳过补丁，却仍未从根上把 `EndCreditsExitTimer` 的 `wait(CreditsData.SongDuration)` 与 `W-06` 状态提交彻底解耦！ |

---

### 7.2 「零视觉 + 零 I/O 自发演进」科学计算形式化证明（Zero-Visual / Zero-IO Evolution Proof）

#### 定义 7.1（无头纯动力学内核 $\mathcal{M}_0$）
从完整系统 $\mathcal{M}_{\text{full}} = (\Omega, \mathcal{K}, T, g, f, \{\Phi_{\text{src}}\})$ 中执行**彻底剥离变换 $\Pi_0$**：
1. **删除 100% 视觉/音频/UI 投影**：置 $f \equiv \varnothing$（零渲染帧率、零动画、零粒子/VFX、零镜头/淡入淡出、零 BGM/SFX、零对话框/横幅/结算 UI 控件、零原版 `*Presentation` 纯视觉 `wait()`）；
2. **删除 100% 物理 I/O 外设驱动**：删除全部键鼠钩子、手柄轮询、虚拟手柄、扬声器与窗口渲染上下文；
3. **保留最小演化核**：仅保留状态空间 $\Omega$（第 2 节完整闭包 $\mathcal{S}$）、静态知识库 $\mathcal{K}$、纯逻辑演化算子 $T_0: \Omega \times \mathbb{B} \to \Omega$（其中全部表 7.1 演出入口均替换为仅执行第 3 列 $\Delta\mathcal{S}$ 且耗时 $0\text{ s}$ 的原子转移函数）。

#### 定理 7.1（零视觉 + 零 I/O 自发演进与状态轨迹严格同构定理）
在满足公理 A1–A5、单向因果律 $\partial T/\partial \mathcal{V} \equiv 0$（清除第 6.4 节全部违宪位点 `V-01..V-07`）的前提下：

1. **命题 1（自由边界 $\mathcal{B}_{\text{ext}} \equiv \varnothing$ 下的自发无阻塞演进）**：
   给定任意可达初值 $\mathcal{S}(0) \in \Omega$，即使外部零输入（$\mathcal{B}(t) = (\Delta t, \varnothing)$，即仅推进逻辑时钟 $\Delta t > 0$），内核 $\mathcal{M}_0$ 绝不发生死锁或无限等待，全部自治自由度按以下确定性因果链自发推进：
   - **时钟与环境层**：`W-13 (_worldTime)`、`R-04 (BiomeTime/GameplayTime)`、`M-07 (GameplaySlows)` 随 $\Delta t$ 严格单调推进或到期清除；
   - **刷怪与 AI 层**：进入战斗房后 `M-04 Encounter.InProgress` 立即激活（零 `StartRoomPresentation` / `BossIntro` 视觉阻塞），波次按逻辑间隔 $\Delta t$ 刷出 `E-01..E-09`，怪物 AI 按自身逻辑冷却推进 `E-02` 位移与 `E-09` 攻击并生成敌弹 `PR-01..PR-03`；
   - **弹体、效果与伤害层**：`PR-02` 弹体按物理方程积分碰撞；英雄与怪物身上的 `H-11`/`E-05` 效果（焦灼 DOT、冰冻减速、虚弱、无敌帧 `H-12`/`H-18`）随 $\Delta t$ 跳伤与到期；蓝量回复 `H-05` 与冷却计时 `H-10` 自动推进；
   - **死里逃生、倒地与全灭回归闭环**：即使零外部输入（英雄原地不动），敌方攻击仍会自然扣减 `H-06` → `H-04` → 自动触发 `CheckLastStand` 消耗 `H-07`（0 s 视觉等待）→ 耗尽后转 `H-08 = "downed"` → 全席耗尽后自动执行 `KillHero` 原子状态转移（更新 `W-06`/`W-10`/`P-01`/`M-02=false`/`M-09=nil`）→ 自动切回 `Hub_Main` 并瞬间解除 `H-17`（零 `DeathPresentation` / `StartDeathLoopPresentation` / `ReattachCameraOnInput` 阻塞）进入可交互静息态。**全程零阻塞、零死锁、零对任何 UI/镜头/渲染回调的依赖。**

2. **命题 2（一般外部边界条件序列 $\{\mathcal{B}(t_k)\}$ 下的全周期完备演进）**：
   当外部向 $\mathcal{M}_0$ 注入任意合法抽象边界条件序列 $\{\mathcal{B}(t_k) = (\Delta t_k, \mathcal{B}_{\text{pose}}, \mathcal{B}_{\text{atk}}, \mathcal{B}_{\text{interact}}, \mathcal{B}_{\text{mp}})\}$ 时：
   - 依据表 7.1 的穷举分解，游戏全流程中**每一个**复杂过场与动画（进房、开战、6 把武器与 Ω 蓄力、8 大 Boss 多阶段强传与竞技场切换、提丰假死、祝福选择、主线对话与投票、闪回、通关结算、片尾名单、死亡回营）的逻辑内核均为**有限步原子状态转移 $\Delta\mathcal{S}$**，不依赖任何帧渲染、贴图加载、语音播放或屏幕控件句柄；
   - 因此仅凭边界条件变化，系统即可在 $\mathcal{M}_0$ 中完整演进出从 Hub 配装出发 → 穿越大区与镜像战斗房 → 击败克洛诺斯/提丰 → 真结局通关 → 回到 Hub 持久存档的**完整长程轨迹**。

3. **命题 3（完整视觉/外设运行时与零视觉内核的严格同构性）**：
   设 $\mathcal{S}_0(t)$ 为无头内核 $\mathcal{M}_0$ 在 $(\mathcal{S}(0), \{\mathcal{B}(t_k)\})$ 下的演化轨迹；设 $\mathcal{S}_{\text{full}}(t) = \pi_{\mathcal{S}}\big(\mathcal{M}_{\text{full}}(t)\big)$ 为带有任意帧率视觉投影 $\mathcal{V}=f(\mathcal{S}, \mathcal{B}; \mathcal{K})$（例如 144 Hz 客户端 A 与 30 Hz 客户端 B）以及任意外部边界条件生成源 $\Phi_{\text{src}} \in \{\text{人类键鼠}, \text{人类手柄}, \text{AI}, \text{CLI}, \varnothing\}$ 的完整运行时在状态空间 $\Omega$ 上的投影。
   - **基础步（$t = 0$）**：$\mathcal{S}_{\text{full}}(0) = \mathcal{S}(0) = \mathcal{S}_0(0)$；
   - **归纳步（$t_k \to t_{k+1}$）**：假设 $\mathcal{S}_{\text{full}}(t_k) = \mathcal{S}_0(t_k)$ 且两系统在时刻 $t_k$ 收到相同语义边界 $\mathcal{B}(t_k)$。
     1. 由公理 A1（边界条件源对称性），$T$ 不读取 $\Phi_{\text{src}}$ 来源标签，故不同外设源产出相同 $\mathcal{B}(t_k)$ 时驱动同一转移；
     2. 由公理 A2 与单向因果律 $\partial T / \partial \mathcal{V} \equiv 0$、$\tau_{\text{visual\_wait}}(T) \equiv 0$，视觉投影 $\mathcal{V}(t_k) = f(\mathcal{S}(t_k), \mathcal{B}(t_k); \mathcal{K})$ 既不修改 $\mathcal{S}$，也不改变逻辑步长 $\Delta t_k$ 或阻塞协程；
     3. 由公理 A3（完备性）与第 3 节 C++ 隐态单端封闭证明，不存在游离于 $\mathcal{S}$ 之外的隐藏跨端状态；
     4. 因此：
        $$\mathcal{S}_{\text{full}}(t_{k+1}) = \pi_{\mathcal{S}}\Big(T\big(\mathcal{S}_{\text{full}}(t_k), \mathcal{B}(t_k); \mathcal{K}\big),\, \mathcal{V}(t_{k+1})\Big) = T_0\big(\mathcal{S}_0(t_k), \mathcal{B}(t_k); \mathcal{K}\big) = \mathcal{S}_0(t_{k+1})$$
   - 由数学归纳法，$\forall k \ge 0,\; \pi_{\mathcal{S}}\big(\mathcal{M}_{\text{full}}(t_k)\big) \equiv \mathcal{S}_0(t_k)$，即状态演化轨迹**逐拍严格同构**。$\blacksquare$

#### 推论 7.1（工程实现铁律：State-Kernel Extraction）
要使上述证明在《黑帝斯 2》闭源引擎之上 100% 成立，实施阶段必须严格遵守三条落地规则：
1. **权威端零演出等待**：对表 7.1 中所有夹带 $\Delta\mathcal{S}$ 的原版 `*Presentation` 函数，权威端**严禁调用原版演出体**（也不再用 `authlean.lua` 留着 `wait()` 空睡），而是一律替换为仅执行第 3 列 $\Delta\mathcal{S}$ 的纯状态转移钩子；
2. **客户端纯异步投影**：客户端视觉层完全作为 $\mathcal{S}(t)$ 与 `E_STATE_EVENT` 的**只读异步订阅者**，按本机帧率播放进房、受击、死里逃生、转阶段与过场动画；客户端随时跳过、加速、掉帧甚至关闭渲染，**零反作用力回传给权威状态演化**；
3. **可选多人同步观影降级为纯边界协议**：若产品层希望多名人类玩家共同观看某段主线剧情过场，该暂停只能由权威以显式共识状态 `MP-05` 表达（进入条件为存在明确声明 `wantCutscenePause = true` 的外部订阅者），且解除条件是外部边界条件 `E_CUTSCENE(done|skip)` 或超时 $\Delta t$；在无头/零视觉/无观影订阅者场景下自动 0 ms 透传，绝不以渲染器内部回调锁死内核。

---

## 第 8 节：第 2 层极薄 Wrap「偏导耦合层」（Jacobian Coupling Layer：干净 DOF $\mathbf{q}$ ↔ 原版杂糅引擎 $\mathbf{u}$）

> **核心工程洞察**：原版《黑帝斯 2》的代码并不像第 2 节划分的那样清爽——它把战斗血量、成长祝福、剧情标记、视觉句柄、输入锁与单人假定全部杂糅在 `GameState`、`CurrentRun`、`CurrentRoom`、`MapState`、`SessionMapState` 与 C++ 引擎全局函数之中。**我们既不需要重写整款游戏，也不允许让原版的杂糅结构污染联机核心代码**：只需在干净独立自由度空间 $\mathbf{q} = \mathcal{S}$ 与原版杂糅引擎态 $\mathbf{u}$ 之间建立一层**极薄的偏导耦合 `wrap` 层**，让上层联机状态机与协议**只表达干净的状态与状态转移**。

### 8.1 形式化偏导耦合模型（Read Projection & Jacobian Write Injection）

设原版杂糅引擎全局表与 C++ 对象集合为广义坐标 $\mathbf{u} \in \mathcal{U}$（维度高、耦合重、含视觉句柄与单人隐式假设），第 2 节定义的 95 维干净独立自由度向量为 $\mathbf{q} = \mathcal{S} \in \Omega$。极薄 `wrap` 层严格由两个无状态算子构成：

1. **读观测投影算子 $\pi: \mathcal{U} \to \Omega$**（将原版杂糅态投影到干净 DOF，自动丢弃全部视觉句柄 $\mathcal{V}$ 与派生缓存 $\mathcal{D}$）：
   $$\mathbf{q} = \pi(\mathbf{u}), \qquad \delta \mathbf{q} = \frac{\partial \pi}{\partial \mathbf{u}} \delta \mathbf{u}$$
2. **切空间偏导写注入算子 $J = \frac{\partial \mathbf{u}}{\partial \mathbf{q}}$**（当干净状态机 $T$ 产生自由度增量 $\Delta \mathbf{q}$ 时，通过局部偏导雅可比矩阵把变更精确翻译为原版引擎的一组最小原子写/原语调用）：
   $$\Delta \mathbf{u} = \left.\frac{\partial \mathbf{u}}{\partial \mathbf{q}}\right|_{\mathbf{q}} \Delta \mathbf{q} = \sum_{i} \frac{\partial \mathbf{u}}{\partial q_i}\, \Delta q_i$$
3. **恒等闭环自洽律与杂糅隔离不变式**：
   $$\pi\!\left(\mathbf{u} + \frac{\partial \mathbf{u}}{\partial \mathbf{q}}\Delta \mathbf{q}\right) = \mathbf{q} + \Delta \mathbf{q}, \qquad \text{Core } T \text{ 只引用 } \mathbf{q} \text{ 与 } \mathcal{B}\text{，零直接访问 } \mathbf{u}$$
   - **稀疏块对角结构**：虽然原版 $\mathbf{u}$ 杂糅在一起，但在按业务域（A–F）分解的 $\mathbf{q}$ 坐标下，雅可比矩阵 $J = \frac{\partial \mathbf{u}}{\partial \mathbf{q}}$ 是**高度稀疏的分块矩阵**——改动战斗血量 `E-03` 绝不会碰剧情表 `W-05`，改动剧情 `W-05` 绝不会碰物理坐标 `H-01`！

### 8.2 全域极薄 Wrap 偏导耦合映射总表（$\mathbf{q} \xleftrightarrow{\;\pi,\;\partial \mathbf{u}/\partial \mathbf{q}\;} \mathbf{u}$）

| 业务域 | 干净自由度子块 $\mathbf{q}_i$ | 原版杂糅引擎目标 $\mathbf{u}_j$ (`File:Line`) | 读观测算子 $\mathbf{q} = \pi(\mathbf{u})$ | 偏导写注入算子 $\Delta\mathbf{u} = \frac{\partial\mathbf{u}}{\partial\mathbf{q}}\Delta\mathbf{q}$ | 杂糅副作用隔离策略（剥离 $\mathcal{V}$ 与单人假设） |
|---|---|---|---|---|---|
| **域 A：战斗核心** (Tier-1) | `E-01, E-03..E-09`（怪血/甲/盾/无敌/Debuff/雷击/阶段/招式） | `ActiveEnemies[id]`、`CombatLogic.lua:1470-1590, 4309-4547`、`EffectLogic.lua:81-130`、`EnemyAILogic.lua:5601-5660` | 钩 `DamageEnemy`/`OnEffectApply`/`OnEffectCleared`/`Kill` 投影数值与状态表；忽略飘字/闪白/音效 | 权威由原版战斗计算推进；客端木偶仅写入血/甲/盾/速率/异常态镜像，绝不跑本地伤害结算 | 屏蔽客端一切 `Damage`/`Kill`/`ApplyEffect` 本地玩法写（`guest_gate.lua`）；权威跳过 `*KillPresentation` 视觉等待 |
| **域 A：战斗核心** (Tier-1) | `H-04..H-08, H-11..H-15, H-17, H-18`（人血/蓝/甲/死里逃生/生死态/异常/无敌/弹药/语义锁） | `CurrentRun.Hero`、`MapState.HealthBufferSources/ActiveEffects`、`SessionMapState`、`CombatLogic.lua:1730-2424`、`src/hack/seat_fields.lua:45-130` | 在 `SeatContext(p)` 下读取本席 `Hero` 及外置每席表；合成 4 值 `H-08 lifeState` | 按 `SeatContext(p)` 切换原版单人全局引用后写入对应席位；`H-17` 仅由玩法约束驱动（解绑演出名列表） | `SeatContext` 将原版“单人 `CurrentRun.Hero`”偏导映射到 $N$ 席数组；剥离 `CheckLastStand` 内 `1.46s` 视觉 `wait` |
| **域 A：战斗核心** (Tier-1) | `M-01..M-08, M-10`, `O-01/03/04`, `PR-01..03`（房间镜像/遭遇/波次/时停/竞技场/交互物/持续弹体） | `CurrentRoom`、`Encounter`、`SessionState.GameplaySlows`、`RoomLogic.lua:166-175, 1070-1144, 3778-4021`、`PresentationBiomeI.lua:704-890` | 读取 `Name/Flipped/Encounter/ExitsUnlocked/ArenaZone`、`GetLocation(IsProjectile=true)` 与 `ActiveObstacles` | 进房前写入 `CurrentRoom.Flipped` 让 `SetConfigOption("FlipMapThings")` 生效并注入 `Encounter.Spawns` 预载 `.pkg`；按 `M-08 ArenaZone` 设 `CameraClamps` | 用表 7.1 抽离后的原子 $\Delta\mathcal{S}$ 替换 `ChronosPhaseTransition` 等杂糅演出；彻底删除 `pres_mirror.lua` |
| **域 B：构建成长** (Tier-1) | `P-01..P-06, P-09..P-10`, `H-09/10/14/19`, `R-01..R-06`, `W-01..04, W-07/09/14` | `GameState`（钱包/设施/武器/信物/阿卡纳/魔宠/誓约）、`StoredGameState`（`BountyLogic.lua:513-522`）、`CurrentRun`（`RunLogic.lua:332-502`）、`Hero.Traits`（`TraitLogic.lua`） | 经 `SeatState` 分区规则将原版单一 `GameState` 投影为世界表 $\mathcal{S}_{\text{world}}$ 与每席表 $\mathcal{S}_{\text{seat}}(p)$；过滤全部 16 个 `*Cache` 派生量 | 原子写入 `W-*`/`P-*`/`H-09/10` 后调用原版 `UpdateHeroTraitDictionary`/`ProcessHeroTraitChanges` 自动重建全部派生缓存 $\mathcal{D}$ | 剔除 14 个纯 UI 红点键（`ItemsViewed` 等）不入核心态；`StoredGameState` 拆成 `W-14` + `P-09` 防止混沌试炼串席 |
| **域 C：剧情叙事** (Tier-1) | `W-05/06/08/10/11/12/15/16`, `P-07/08`, `M-09`, `R-07` | `GameState.TextLinesRecord/Flags/QuestStatus/RunHistory`、`CodexStatus`（`CodexLogic.lua:9-40`）、`CurrentHubRoom`（`DeathLoopLogic.lua:268-329`）、`NarrativeLogic.lua:190-310` | 按主线/私聊白名单分离 `W-05` 与 `P-08`；读取 `CurrentHubRoom` 形成 `M-09` 独立自由度 | 主线经 `MP-04` 投票提交 `W-05/W-06`；私聊仅写本席 `P-07/P-08`；死亡归营原子写 `M-09=nil→"Hub_Main"` 并立解 `H-17` | 权威端彻底跳过 `PlayTextLines`/`StartDeathLoopPresentation`/`ReattachCameraOnInput` 与 67s 记忆/43s 插画等待 |
| **域 D：空间运动学** (Tier-2 弱耦合) | `H-01/02/03/16`, `E-02`, `O-02`（位姿、强传代数、运动态、蓄力态） | `GetLocation`/`GetZLocation`/`GetAngle`/`Teleport`/`ApplyForce`、`WeaponLogic.lua:88-350, 1015-1135` | 客户端本地引擎观测本席 `(x,y,z,angle,locomotionState)`；权威观测怪物/掉落物理坐标 | 权威按 `E_POSE` 直接 `Teleport`/定位该席 `PlayerUnit`（零虚拟手柄积分！）；仅在 `H-02 tpEpoch` 递增时向客端下发强传；外力击退发 `E_HERO_FORCE` | 彻底删除 `own_seat.lua` 拉扯对账、`local-device.hpp`、`host_input.lua`/`guest_input.lua` 与虚拟 SDL 手柄 |
| **域 E：多人协调** (Tier-1 协议) | `MP-01..MP-10`, `W-13` | `NextSeeds`（`SaveLogic.lua:14`）、`_worldTime`、以及纯 H2T `src/gameplay/mp_api.lua` 状态机 | 零原版耦合（原生就在干净域）；仅 `W-13` 经 `RandomLogic.lua:48-97` 读/存全量 `NextSeeds` | 共识达成（过门/祝福/购买/出发/对话）后通过域 A–C 的偏导写注入调用一次原子玩法转移 | 严禁原版单人代码绕过 `mp_api.lua` 触发并发冲突；`MP-05` 降级为可选协议边界，零视觉时 0 ms 透传 |
| **域 F：Debug/诊断** (Tier-D 正交) | `DBG-01..DBG-06` | `src/config.lua:1325-1352`、`src/hack/h2t_save.lua:19-58`、`src/gameplay/mp_api.lua:39-90` | 仅只读采样权威态与 `Fallback` 遥测桶 | 仅在测试启动/离线单步阶段注入初值 $\mathcal{S}(0)$ 或夹具步长 $\Delta t$；`Part.pathAllowed` 硬隔绝 `Saved Games` | 满足 $\partial T_{\text{prod}}/\partial \mathcal{S}_{\text{debug}} \equiv 0$，零隐式魔法开关污染域 A–E |

### 8.3 极薄 Wrap 层设计铁律（Zero-Logic Thin Adapter Contract）

1. **零业务逻辑**：`wrap` 层只做字段翻译（$\pi$）与原语调用（$\partial \mathbf{u}/\partial \mathbf{q}$），**禁止**在 `wrap` 中写任何游戏规则、共识投票、AI 策略或输入源判断；
2. **零视觉阻塞**：凡经由 `wrap` 触发的原版接口，若原版函数同时包含状态修改与视觉 `wait()`，必须按表 7.1 拆解只注入纯 $\Delta\mathbf{u}$ 原子写，绝不穿透调用视觉等待；
3. **可替换纯内存测试桩（Mockable Backend）**：因为上层第 2 层核心 $T$ 只面向干净接口 $\mathbf{q}$ 工作，把 `wrap` 后端替换为纯 Lua 内存表（不启动闭源《黑帝斯 2》C++ 进程），即可在毫秒级离线单元测试中完整运行战斗核心、构建跃迁、剧情转移与多人共识全部状态机——彻底兑现**“代码本质上只是表达状态与状态转移，原版引擎不过是外接的一层偏导 Wrap”**。

---

## 第 9 节：闭包完备性与三层架构自检证明（5 大极端场景任意时刻重建推演）

以下对 5 个最严苛场景执行第 1.4 节**定理 1.4a（销毁客户端 → 仅给定 $\mathcal{S}(t)$ 与静态 $\mathcal{K}$ 重建）**与**定理 1.4b（零视觉/零 I/O 自发演进同构性）**双闭环检验：

### 场景 1：镜像战斗房（`Flipped = true`）+ 双人打怪 + 海神击退 + 冰冻/虚弱 Debuff + 玩家冲刺穿怪
1. **初始房间建立**：权威生成战斗房 `F_Combat05`，摇得 `M-02 Flipped = true`、`M-03 Encounter = { Name = "GeneratedF", Spawns = {"Guard", "Wisp", "Mage"} }`。两客户端收到 `(M-01, M-02, M-03)` 后，在 `LoadMap` 前置 `CurrentRoom.Flipped = true`，原版 `RoomLogic.lua:174` 自动水平镜像全部碰撞多边形与障碍物，`LoadSpawnPackages` 预载全部 3 类怪 `.pkg`，完成后上报 `E_ROOM_READY` 解锁 `MP-02`。**零空气墙、零缺包**；权威侧瞬时完成 `M-04` 开战，零 `StartRoomPresentation` 视觉等待。
2. **双人移动与冲刺穿怪（源对称）**：席位 1 用键鼠（或 AI）向右上冲刺，输出统一边界 `E_POSE`（`locomotionState = "dash"`）+ `E_ATK_FIRE("WeaponBlink")`。权威不区分输入源，同步挂上 `H-12` `InvulnerableFlags.Blink` 与 `PhasingFlags.Blink`，因此穿过敌方弹体与怪物碰撞盒时权威零误判掉血。
3. **海神击退 + 冰冻/虚弱**：席位 2 用手柄（或 CLI）释放带海神/德墨忒尔祝福的特攻，输出同一语义边界 `E_ATK_FIRE`。权威执行原版伤害与 `ApplyForce` / `ApplyEffect("ChillEffect")` / `ApplyEffect("WeakEffect")`：
   - 怪物 $k$ 物理被海神波击退：权威物理引擎积分结果体现在 `E-02 (x, y, z)` 连续变化；
   - 怪物 $k$ 挂上冰冻与虚弱：权威更新 `E-05 activeEffects = { ChillEffect={stacks=1, rem=10}, WeakEffect={stacks=1, rem=3} }` 与 `E-07 speedMultiplier = 0.6`；
   - 客户端 1/2 收到后：① 按 `E-02` 渲染击退轨迹；② 按 `E-05` + 静态 `EffectData` 派生冰霜/虚弱 VFX 与 `VulnerabilityEffects`（源起增伤激活图标）；③ 按 `E-07` 放慢木偶动画速率；无头零视觉模式下状态轨迹完全同构。
4. **任意时刻 $t$ 重建校验**：若席位 1 在击退中途销毁重启，仅凭 $\mathcal{S}(t)$ 即可重建镜像地图（`M-02`）、怪物当前被击退后坐标（`E-02`）、血盾（`E-03`）、冰冻/虚弱剩余时长与减速（`E-05/E-07`）、队友位置与冲刺态（`H-01/H-03/H-12`），**零漏项**。

### 场景 2：玩家刚死亡切回 `Hub_Main`（血池复活 `StartDeathLoop` vs 断线重连 `resume` 的状态区分）
1. **全灭触发（含零输入自发演进校验）**：两席均倒地后（即使零外部输入被怪打死），权威在最后倒地席上下文执行 `KillHero` 原子状态转移（`DeathLoopLogic.lua:2-152`，零 `DeathPresentation` 视觉等待）：
   - `H-08 lifeState` 变为 `dead_hub`（`Hero.IsDead = true`），但 `H-04/H-05` 恢复满血满蓝（`DeathLoopLogic.lua:151-156`）；
   - `W-06 GamePhaseRunsRemaining` 递减、`W-10 RunHistory` 追加本夜记录、`P-01 Money` 与 `RunResource` 清零、`M-02 Flipped` 复位 `false`（`DeathLoopLogic.lua:245`）；
   - **`M-09` 置为 `CurrentHubRoom = nil, PreviousDeathAreaRoom = nil`**，`MP-08 hubMode = "local"`，随即直接切入 `Hub_Main` 并瞬间解除 `H-17`（**绝不等待 `StartDeathLoopPresentation` 或 `ReattachCameraOnInput`**）。
2. **分支 A — 刚死亡首次入营**：有视觉的客户端收到 `M-09 (CurrentHubRoom = nil)` + `MP-08` 新版本，本地注入 $\mathcal{S}_{\text{world}} \times \mathcal{S}_{\text{seat}}(p)$ 后加载 `Hub_Main`，异步播放血池爬出视觉投影，且不阻塞任何权威逻辑。
3. **分支 B — 玩家已在 Hub 逛街时断线重连**：此时权威与 `Hub` 版本中的 **`M-09` 为 `CurrentHubRoom = "Hub_Main"`**（非 `nil`！）。重连客户端仅凭 `M-09` 即可唯一判定执行 `DeathAreaRoomTransition`（`resume`）直接站立恢复，**绝不重播血池复活演出**。两场景虽然 `Hero.IsDead == true` 且 `Health == MaxHealth` 完全相同，但因 `M-09` 在闭包中独立存在，状态 100% 唯一可分！

### 场景 3：战斗中途断线重连 / 新客户端空状态重建整个战斗房
假设战斗房进行到第 2 波，场上存在 1 只带黄甲的精英怪（身上 12 层焦灼 + 雷击累计 80/120）、2 个已打碎与 1 个完好的罐子、1 个地上的 `ProjectileCast` 已武装 Ω 法阵、1 颗落地的骷髅弹 `LobAmmoPack`、队友已倒地 `downed`、本席尚余 1 个死里逃生与 35/50 蓝量：
1. 空客户端连入握手拿到 `MP-01` 席位与当前全量快照 $\mathcal{S}(t)$；
2. 根据 `M-01`（房名）+ `M-02`（`Flipped`）+ `M-03`（`Encounter.Name` + `Spawns`）加载正确镜像的地图并预载全部 `.pkg`；
3. 按 `H-09/H-10` 重建本席武器与祝福（含 `RemainingUses`/冷却），按 `H-02` `tpEpoch` 瞬移到权威记录的最后离线位置，恢复 `H-04..H-08` 血/蓝/护甲/完整死里逃生栈/`lifeState`、`H-11/H-12` 效果与标志、`H-13/H-14` 弹药与咒术充能；
4. 按 `E-01..E-09` 生成精英怪木偶（含实时 `(x,y,z,angle)`、血+黄甲+12层焦灼+雷击指示+当前招式阶段）与倒地队友木偶（`H-08 = downed`）；
5. 按 `O-01..O-04` 隐藏/破坏 2 个已碎罐子碰撞、保留 1 个完好罐子、生成归属正确的 `LobAmmoPack` 与锁定的出口门；
6. 按 `PR-01..PR-03` 生成已武装（`armed = true`）的 `ProjectileCast` 持续法阵；
7. 全部就绪后，本地渲染器 $\mathcal{V} = f(\mathcal{S})$ 自动投影血条、Debuff 图标、法阵光效与倒地提示，与未断线客户端**逐项语义等价**。

### 场景 4：Boss 转阶段（克洛诺斯 `ChronosTimeSlow` + 强传 `tpEpoch` + 阶段与竞技场切换）
依据 `EnemyAILogic.lua:6403-6415`、`CombatLogic.lua:4586-4626`、`PresentationBiomeI.lua:704-890`：
1. **时停窗口**：克洛诺斯释放 `ChronosTimeSlow` → 权威更新 `M-07`（`GameplaySlows.ChronosTimeSlow = {0.3}`、`PlayerGameplaySlows.ChronosTimeSlow = {0.3}`、`ElapsedTimeMultiplierIgnores[Chronos] = true`）。客户端据此将本席英雄与非免疫单位时间倍率设为 `0.3`、克洛诺斯保持 `1.0`；时停结束清除条目即恢复 `1.0`。
2. **P1 → P2（及 P2 → P3）转阶段（状态核抽离，零 4.77s 视觉睡眠）**：
   - 权威执行表 7.1 抽离后的原子转阶段状态转移：递增 `E-08 boss.CurrentPhase`（`1→2` 或 `2→3`），短暂置并释放 `E-04 boss.InvulnerableFlags`、`H-12 hero.InvulnerableFlags.ChronosPhaseTransition`；
   - 清理全部召唤怪与弹体（从 `E-*`/`PR-*` 移除）、清空 `E-05` Boss Debuff 与 `H-11` 英雄 `Inked`、回收所有 `LobAmmoPack` 并回满 `H-13 WeaponLob` 弹药；
   - 若为 P3 且满足条件，置 `M-10 InfiniteDeathDefiance = true`；
   - **跨竞技场强传**：权威将 Boss 传送至 `625757`/`772105`（递增 `E-02 tpEpoch`），将全部存活席位英雄按 `SeatNav` 散射传送至 `645921`/`772106` 附近并**递增每席 `H-02 tpEpoch`**，同时更新 **`M-08 room.ArenaZone = 2`（或 `3`）**；
   - 客户端收到后：① 因 `H-02 tpEpoch` 递增立即原子瞬移至 P2/P3 竞技场并丢弃旧 `E_POSE`；② 根据 `M-08 ArenaZone` 派生设置 `CameraClamps2`/`CameraClamps3`（重连亦准确！）；③ 客户端本地异步播放时空裂隙 VFX，零反阻塞权威演化。

### 场景 5：全 6 把武器 + Ω 蓄力 + 法阵 + 奔跑 + 咒术完备覆盖检验
对每把武器验证“任意外部源（人类键鼠/手柄/AI/CLI） → 统一语义边界 $\mathcal{B}(t)$ → 无特判算子 $T$ 更新 $\mathcal{S}$ → 全端一致”闭环，零按键上报、零源特判：
1. **法杖**：普攻 1-2-3 连段与 Ω 挥斩 `WeaponStaffSwing5` → `E_ATK_CHARGE_START/STAGE` + `E_ATK_FIRE` → 扣蓝 `H-05`、权威出招判伤；
2. **双刃**：Ω 背刺 `WeaponDagger5` 蓄力锁定目标 `targetIds` → `E_ATK_FIRE` 后瞬移落点由 `E_POSE`（或权威瞬移 `H-02`）闭环同步；
3. **战斧**：Ω 旋风斩 `WeaponAxeSpin` 引导期间由 `E_ATK_FIRE` 触发持续判定、`E_POSE` 实时更新旋风中心坐标；
4. **火炬**：连续引导与松手早射完美蓄力 → 外部边界生成器捕获完美窗口产出 `E_ATK_FIRE(isPerfectCharge=true)`，轨道火球 `ProjectileTorchOrbit` 由 `PR-01..PR-03` 附着同步；
5. **骷髅头**：4 发弹药扣减（`H-13`）→ 落地 `LobAmmoPack`（`O-01/O-04` 标明 `ownerSeat`）→ 走近拾取回复 `H-13`，零本地伪造掉落（彻底替代 `guest_gate.lua:128` 拦截补丁）；
6. **黑衣**：Ω 攻击举盾（`E_ATK_CHARGE_START` → 权威挂 `H-11 ExAttackSuitShield/Defense` 抵挡敌弹）+ Ω 特攻多目标导弹锁敌（`E_ATK_CHARGE_STAGE` 携带 `targetIds` → `E_ATK_FIRE` 齐射追踪弹 `PR-02 tgt`）；
7. **法阵 & 奔跑 & 咒术**：`WeaponCast` 放阵（`PR-01..03`）→ `WeaponCastArm` 武装（`PR-03 armed=true`）；`WeaponSprint` 启停（`E_ATK_FIRE` / `E_ATK_SPRINT_END` + `H-03`）；7 种 `WeaponSpell*` 消耗 `H-14` 并触发各自效果（含变身 `H-09` 武器集切换与时缓 `M-07`）。

---

## 第 10 节：面向 Astra & Carbon 双全量审查的自证检查表（Adversarial Self-Audit）

主动暴露全部 **15 个边界争议点**并给出原版行号级证据，供 Codex GPT 6.2 Astra 与 Carbon 做最高标准双全量对抗性审查：

| # | 潜在争议 / 薄弱点 | 原版代码证据与形式化自证 |
|---|---|---|
| **Q1** | **`IsDead` 与 `Health <= 0` 是否冗余？** | **不冗余（严格独立）**。证据：① `DeathLoopLogic.lua:52, 151-156` 在 `KillHero` 末尾先置 `Hero.IsDead = true`，再立即恢复 `Hero.Health = Hero.MaxHealth` 并切入 `Hub_Main`，整个 Hub 期间 `IsDead == true && Health > 0`；② `CombatLogic.lua:2274-2337` 触发 `CheckLastStand` 时 `Health` 瞬时 $\le 0$ 但 `IsDead` 保持假；③ 多人中倒地 `downed`（`src/hack/down.lua:217` `Health=0` 但不结束本夜）与全灭 `dead_run` 语义不同。故 `H-08 lifeState` 必须为独立 4 值自由度。 |
| **Q2** | **`VulnerabilityEffects` 为何剔除，而 `ActiveEchoes` 为何保留？** | 扫描全原版 479 个脚本，`IsVulnerabilityEffect` 仅在静态 `*Data.lua` 中出现 18 次（`EffectData.lua` 17 处 + `WeaponData_Automaton.lua:129`），`CombatLogic.lua:4389-4406, 4448-4469` 对 `VulnerabilityEffects` 的增删完全是 `ActiveEffects` 经静态表 `EffectData` 映射的纯函数，故属 $\mathcal{D}$；而 `ActiveEchoes`（`EffectLogic.lua:86-128`）在雷击 `DamageEchoEffect` 存活期间持续累加历史伤害 `echoData.Amount`，无法从当前 `hp` 或 `ActiveEffects` 推导，故 `E-06` 必须为独立 DOF。 |
| **Q3** | **为何客户端主位运动（`H-01` 席位写权）不违反权威一致性？** | PvE 合作模式中，位置冲突不是对抗性作弊问题而是手感与边界解耦问题。`H-01` 满足**唯一写权（A5）**：常规移动仅由外部边界 $\mathcal{B}_{\text{pose}}(p)$ 经 `SL(p)` 写，权威在 `H-17` 语义锁检查与 `H-02 tpEpoch` 代数检查下采信；强传/过场/进房/Boss 转阶段仅由 `AW` 递增 `tpEpoch` 写，切代后交回控制权。两者写权按 `(tpEpoch, blocked)` 严格互斥，永不竞态拉扯。 |
| **Q4** | **`WeaponTorch` 的 `OnControlReleased{"Attack2"}` 是否破坏公理 A1？** | **不破坏**。`WeaponLogic.lua:2018-2041` 监听释放 `Attack2` 仅是在外部人类边界生成器（本地引擎）中判断当前时刻是否落入 `[NextPerfectChargeTimeStart, NextPerfectChargeTimeEnd]` 完美时机窗并设置 `setPerfectChargeWindow(0.01)`；跨进演化核 $T$ 的只是抽象语义边界 `E_ATK_FIRE(..., isPerfectCharge = true)`，权威核完全不感知这是鼠标右键、手柄 X、AI 计时器还是 CLI 注入。 |
| **Q5** | **本席本地武器触发与权威端执行的法力/冷却瞬态差异如何收敛？** | 人类客户端本地执行武器仅作为零延迟视觉表现与外部边界条件生成器；权威核 $T$ 对 `E_ATK_FIRE` 做最终蓝量（`H-05`）、弹药（`H-13`）、咒术（`H-14`）与冷却裁定。若因网络延迟本地在蓝量恰好不足时触发了局部前摇，权威拒绝出招并下发最新 `H-05/H-13/H-14`，客户端立即对齐权威数值，**不回滚玩家坐标**。 |
| **Q6** | **`StoredGameState` 为什么必须同时出现在 `W-14` 和 `P-09`？** | 见 `BountyLogic.lua:513-522`：`StoredGameStateInit` 同时备份了 5 个**个人配装键**（`PrimaryWeaponName`, `LastWeaponUpgradeName`, `LastAwardTrait`, `EquippedFamiliar`, `MetaUpgradeState`）和 2 个**世界誓约键**（`ShrineUpgrades`, `ActiveShrineBounty`）。多人进入混沌试炼时，每位玩家都有自己试炼前的独立配装，若不拆成 `W-14` + `P-09` 并落盘 `h2tsave`，试炼结束或中途重启将导致队友配装被首席覆盖或永久丢失！ |
| **Q7** | **`GameState` 中的 UI 偏好键（`ItemsViewed` 等 14 键）到底在不在 $\mathcal{S}$？** | 严格按公理 A1/A2，这 14 键（`ResourcesViewed`, `UnviewedLastResourceGained`, `ItemsViewed`, `ScreensViewed`, `CodexEntriesViewed`, `LayoutSetArtViewed`, `InspectData`, `InventoryCategoryIndex`, `RunHistoryGameStatsSortMode`, `StoreItemPins`, `StoreItemPinsPurchased`, `GardenLastSeedPlanted`, `TextLinePanelCount/SkipCount`, `SprintAutoHoldDetected`）以及 `CodexStatus.SelectedChapterName/SelectedEntryNames` **不在**核心玩法状态闭包 $\mathcal{S}$ 内——删去它们不影响任何战斗、剧情、任务、解锁或经济规则。它们可作为各客户端纯本地 UI 偏好存储，绝不进入权威同步与冲突合并。*(注：`QuestsViewed` 例外！主线门槛确有读取 `GameState.QuestsViewed`，故保留在 `W-08`)*。 |
| **Q8** | **为什么 `SaveLogic.lua:125-130` 的 `MapStateWhitelist` 只有 3 个键，而我们的 `M-*` 远不止 3 个？** | 原版 `Save()` 只在**房间入口（进房前 / 选门前）**触发（`RoomLogic.lua:4403`, `DeathLoopLogic.lua:243`），从不支持战斗中途存档重启！因此原版存档白名单不需要保存战斗中实体的 `ActiveEffects`、`HealthBuffer`、`HitShields`、`ProjectileCast`、`CurrentWaveNum`、`GameplaySlows` 与 `ArenaZone`。而联机必须支持**战斗中途任意帧的跨端同步与断线重连重建（定理 1.4a）**，因此所有房内运行时自由度（`M-04..M-10`, `H-*`, `E-*`, `O-*`, `PR-*`）都是联机闭包的刚性必需项。 |
| **Q9** | **原版 `MapState` / `SessionMapState` 共有 400+ 个键，如何证明没有漏掉关键自由度？** | 400+ 键可穷尽划分为 4 类：① **纯视觉/音频/缓存句柄**（`PresentationQueue`, `DistanceCache`, `ProjectileSounds`, `SprintSoundId`, `Reticles`, `MarkImages`, `DestroyRequests`, `CombatUIHide` 等）→ 归 $\mathcal{V}$/$\mathcal{D}$；② **权威单端协程/帧统计内部表**（`OnHitsThisFrame`, `RequirementChecksThisFrame`, `EnemySpawnDelays`, `WaveHitRecord`, `FirstHitRecord` 等）→ 被权威引擎封闭吸收（第 3 节 C-07）；③ **房间共享玩法态**（`OfferedExitDoors`, `ActiveObstacles`, `Flags`, `OilPuddleIds`, `UsedSafeZones`, `SimSpeedChanges`, `GroupHealthWaiters`）→ 已全部收入 `M-04..M-09` 与 `O-*`；④ **单席英雄外置状态**（`seat_fields.lua` 已自动化校验覆盖的全部 120+ 键与 28 个线程标签）→ 在权威端按席隔离，其中对客端可见/可重建的子集已显式收入 `R-06`, `M-10`, `H-06`, `H-11..H-16`。 |
| **Q10** | **C++ 权威端若彻底删除虚拟手柄，多席位英雄实体在权威端如何运行？** | 权威端仅需要每个席位有一个真实的 `PlayerUnit` 实体挂载 `CurrentRun.Hero` 数据表（用于原版 `FireWeaponFromUnit` 发射弹体、`GetClosestIds` 怪物索敌与仇恨、敌方弹体与 `HeroTeam` 碰撞检测），这只需保留极薄的实体创建/武器池检查接口，并由权威根据统一边界 `E_POSE` 直接同步其坐标朝向、根据 `E_ATK_*` 直接调用原版武器/弹体发射接口，**彻底剥离全部虚拟 SDL 手柄设备、`active-sample-*`、`observe-sampler-*` 与 `local-device.hpp`**。 |
| **Q11** | **原版大量 `*Presentation`（如 `ChronosPhaseTransition`、`TyphonFakeDeathTransition`、`DeathPresentation`、`ConcludeFlashback`）把 $\Delta\mathcal{S}$ 与数秒至 67 秒 `wait()` 写死在同一个函数内，删掉演出不会丢状态吗？** | **不会！前提是做精确的「状态核抽离（State-Kernel Extraction）」而非粗暴空置函数**。表 7.1 已逐条实扫出原版每个 `*Presentation` 内部真正修改的全部精确 DOF（第 3 列）与 100% 纯视觉外壳（第 4 列）。权威端挂接这些入口时，执行且仅执行第 3 列的原子 $\Delta\mathcal{S}$（如 `CurrentPhase+=1`、清理弹体与召唤怪、`Teleport`、`ArenaZone` 切换、`LoadMap`），并将第 4 列镜头/淡入淡出/语音/滚动字幕与全部演出 `wait()` 彻底跳过（0 s 阻塞），同时彻底废弃 `src/hack/authlean.lua:8`“吞画图但保留演出 `wait()`”的错误折中方案。 |
| **Q12** | **若按定理 1.4b 删除全部视觉，多人 `MP-05` 过场屏障与 `MP-04` 对话推进如何不违宪？** | 关键在于**区分「渲染器反向阻塞（违宪）」与「外部共识边界条件（合法）」**。旧 `src/hack/cutscene.lua:295-487` 之所以违宪，是因为权威端被客户端播完 `DeathPresentation`/`ShowMemorySequence` 的视觉回调锁死（无视觉即死等 60s）。按推论 7.1 重构后：① 权威核永不等待客户端渲染进度；② `MP-04`（主线选项投票）与可选的 `MP-05`（玩家显式声明观影暂停）都是纯粹的协议层外部边界条件 $\mathcal{B}_{\text{mp}}$；当某席为无头/零视觉或未订阅观影暂停时，该席默认不参与暂停阻塞，零视觉模式下瞬时 0 ms 通过并推进状态。 |
| **Q13** | **如何保证实现彻底根除人类键鼠 / 手柄 / AI / CLI 的任何输入源特判（Astra & Carbon 一票否决项）？** | 设立三条可自动化机械审查的红线：① 静态审计第 2 层与协议源码，确保零出现 `aiLocked`/`isAiLocked`/`human-native`/`needsLocalPad`/`UseMouse`/`NATIVE_FIRST`/`NATIVE_SECONDARY`/`pausePadDriving`/按键位掩码与虚拟手柄符号（第 6.4 节 `V-07` 清单归零）；② 外部生成源对称性测试：对同一段战斗/进房/转阶段轨迹，分别由人类键鼠录制器、AI 代理、CLI 脚本经第 1 层 $\Phi$ 生成完全相同的语义边界序列 $\{\mathcal{B}(t_k)\}$ 喂给第 2 层权威核，断言逐拍状态哈希 $\text{hash}(\mathcal{S}(t_k))$ 100% 比特级一致；③ 零视觉零输入回归测试：置 $\mathcal{V} \equiv \varnothing,\; \mathcal{B}_{\text{ext}} \equiv \varnothing$，仅步进 $\Delta t$，验证怪物刷出、攻击、死里逃生消耗、全灭回 `Hub_Main` 并自动解除 `H-17` 锁全链自发完成、零超时、零死锁。 |
| **Q14** | **为什么把人物位置、朝向归为 Tier-2（弱耦合），而速度彻底剔除？会不会破坏战斗逻辑真值？** | **不仅不会破坏，反而正中 PvE 合作联机的物理本质**。① 战斗最核心的强逻辑真值（Tier-1）是怪血/甲/盾（`E-03`）、人血/蓝/甲/死里逃生（`H-04..08`）、Debuff/无敌（`E-05/H-11/H-12`）与伤害计算——它们全部由第 2 层权威核确定性结算；② 人物精确到像素的 `(x, y, z, angle)` 主要服务于本机画面流畅与队友视觉可见，对伤害结算只起松耦合的空间命中/仇恨参考作用；让本席独占写权 `SL(p)` 并仅用 `H-02 tpEpoch` 处理强传，既消灭了 100% 拉扯感，又保留了全部碰撞与战斗真值一致性；③ 速度 `(vx, vy)` 只是坐标的一阶时间差商，属纯派生量 $\mathcal{D}$，绝不占独立自由度。 |
| **Q15** | **第 8 节的极薄 Wrap 偏导耦合层会不会演化成新的“第二套耦合黑洞”？** | 靠三条硬契约机械防死（第 8.3 节）：① **单向薄映射**：`wrap` 仅允许包含 `read(u) -> q`（投影 $\pi$）与 `apply(dq) -> du`（偏导注入 $J$），禁止包含状态机、计时器、投票、AI 或 `wait()`；② **域边界分块**：按 6 大业务域（A–F）拆分独立的子适配器（`wrap_combat`/`wrap_build`/`wrap_story`/`wrap_kin`/`wrap_debug`），雅可比矩阵保持稀疏块对角，严禁跨域偷写；③ **离线无引擎可测试性**：任何第 2 层核心模块必须能在“零原版游戏进程、仅挂纯 Lua 内存 Mock Wrap”的条件下通过全套单测——只要能脱离原版引擎跑通第 2 层，就从结构上证明了 `wrap` 没有反向渗漏业务逻辑。 |
