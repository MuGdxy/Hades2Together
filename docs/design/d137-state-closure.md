# D137：《黑帝斯 2》联机完整状态闭包、三层四单元架构与实网边界形式化规格（Round-2 四模型对抗闭环版）

> **文档状态**：只读规格定义（零业务代码改动）；已逐条闭环 Round-1 四模型对抗审计全部 **93 项 Findings**（Astra `F-01..F-27`、Opus `F-01..F-20`、Carbon v2 `F-01..F-23`、Fable `F-01..F-23`）。
> **基线仓库**：`Hades2Together` @ `h2t-development` (`076c5aa`)；原版真值源：`Content/Scripts/`（479 个零售 Lua 脚本，Steam `v1.143476`）与 `Content/Game/**/*.sjson`（单位/武器/弹体物理与无敌帧参数）。
> **工程红线**：可控、可分析、可评估、可优化；**零历史包袱、零向后兼容**；每条数学断言显式声明适用域与前提，绝不写自相矛盾的伪定理。
> **文档双视图结构**：**第一部分（第 1–4 节）**聚焦核心数学理论、架构收束、实网工程上下界与 5 大端到端案例；**第二部分（第 5–10 节）**提供完整三态 DOF 总表、机械扫描全量索引（`seat_state` 253 键 / `seat_fields` 180 键 / 控制钩子 65 处 / 写状态演出 82 函数 / C++ Leaf 340 原语）、双向 Lens 契约、差距与 Bug 实证及 `Q1–Q15` 诚实自证。

---

# 第一部分：核心理论、架构收束、实网工程与端到端案例

## 第 1 节：三态分离数学模型、严格单向三层（四单元）架构与公理体系

### 1.1 三个严格区分的数学对象：$\mathcal{S}_{\text{Markov}}$ / $\mathcal{S}_{\text{obs}}$ / $\mathcal{S}_{\text{wire}}$

Round-1 四模型审计揭示的根本纠偏是：**绝不能将“决定权威下一步演化的完整马尔可夫状态”、“客户端任意时刻重建画面所需的观测投影”、以及“实网传输的压缩同步流”混为同一个符号 $\mathcal{S}$**。本规格严格区分以下三个数学对象：

1. **权威完整马尔可夫状态 $\mathcal{S}_{\text{Markov}}(t) = \big(\mathcal{S}_{\text{rep}}(t),\; X_h(t)\big) \in \Omega_{\text{Markov}}$**：
   - 满足严格一步马尔可夫演进方程的**最小充分统计量**：
     $$\mathcal{S}_{\text{Markov}}(t^+) = T\big(\mathcal{S}_{\text{Markov}}(t),\; \mathcal{B}(t);\; \mathcal{K}\big)$$
   - 由两部分正交构成：
     - **可复制/持久化语义状态 $\mathcal{S}_{\text{rep}}(t)$**（第 5.1 节）：战斗核心、构建成长、剧情叙事、空间动力学/运动学等显式业务 DOF；
     - **权威内部演进隐态 $X_h(t)$**（第 5.2 节，`XH-01..XH-07`）：全部玩法 PRNG 流读指针（`Content/Scripts/RandomLogic.lua:50-102`）与 H2T 仇恨 Park-Miller 流（`src/gameplay/aggro.lua:17-36`）、敌方 AI 内部连招/链式状态（`Content/Scripts/EnemyAILogic.lua:3059`）、确定性待执行玩法计时器与 DOT 跳伤相位队列（`Content/Scripts/EffectLogic.lua:1064-1100`、`Content/Scripts/CombatLogic.lua:1915-1934`、`Content/Scripts/EncounterLogic.lua:2070`）、弹体已命中单位集合（`Content/Scripts/WeaponLogic.lua:2948-2975`）、C++ 动态属性/触发器池与 `ObjectId ↔ EntityKey` 双射分配器。
   - **权威检查点边界**：房间入口官方保存点仅需持久化 $\mathcal{S}_{\text{rep}}$ 与新房种子 `NextSeeds`；若要求**房内任意帧冷启权威确定性重放**，则必须同时序列化 $X_h$。
2. **客户端任意时刻可重建观测态 $\mathcal{S}_{\text{obs}}(p, t) = \Pi_p\big(\mathcal{S}_{\text{rep}}(t),\; \mathcal{S}_{\text{proto}}(t)\big)$**：
   - 客户端 $p$ 在任意时刻 $t$ 销毁进程并重启后，仅注入 $\mathcal{S}_{\text{obs}}(p, t)$ 与静态 $\mathcal{K}$，即可 100% 语义等价地重建本机碰撞几何、实体可观状态、构建规则、可交互物与共识界面；**它不要求客户端能独立推进权威仿真**，故无需向客户端同步 $X_h$。
3. **实网率失真最小同步流 $\mathcal{S}_{\text{wire}}(p, t)$**：
   - 在已确认基线（ACKed baseline）下，将 $\mathcal{S}_{\text{obs}}(p, t)$ 按**离散无损（Class R0）**与**有界失真连续（Class R1）**分层编码传输至客户端 $p$ 的最小码率表示（第 3 节给出香农/率失真上下界）。
4. **多人协调协议状态 $\mathcal{S}_{\text{proto}}(t)$**（第 5.3 节，`MP-01..MP-10`）：
   - 独立于单人游戏语义闭包单列，专门表达席位在线代数、进房加载屏障、过门投票、主线对话共识、祝福独立份额与 Hub 本地流版本；不计入单人玩法语义自由度维数。
5. **完备静态只读知识库 $\mathcal{K} = (\mathcal{K}_{\text{lua}},\; \mathcal{K}_{\text{sjson}},\; \mathcal{K}_{\text{env}})$**：
   - $\mathcal{K}_{\text{lua}}$：`Content/Scripts/*Data*.lua` 全部静态规则与数值表；
   - $\mathcal{K}_{\text{sjson}}$：`Content/Game/**/*.sjson` 全部闭源数据资产（含 `Content/Game/Units/PlayerUnits.sjson:26` 英雄基础移速 540 u/s、`Content/Game/Weapons/PlayerWeapons.sjson:60-76` 冲刺无敌帧 `RushWeaponInvulnerable` `DurationFrames=16` 即 267ms 与 `NoUnitCollision=true`、`Content/Game/Units/Enem*.sjson` 163 个敌人移速与 `Content/Game/Projectiles/*.sjson` 266 个弹体速度）；
   - $\mathcal{K}_{\text{env}}$：运行宿主环境静态配置（如 `src/config.lua:1325-1352` 端口、无头泵模式等，不混入运行态 DOF）。
6. **原 `DBG-*` 严格数学归位（彻底移出 $\mathcal{S}_{\text{Markov}}$）**：
   - 运行模式与宿主选项 $\to \mathcal{K}_{\text{env}}$（特别声明：`headlessAudioStub` 不再是 debug 开关，而升格为第 2 层音频叙事脱耦的规范语义契约，见第 7.2 节）；
   - 种子覆写、房间存档直入夹具、离线单步步长 $\to$ 初值构造器 $\mathcal{S}_{\text{Markov}}(0)$ 与时间边界 $\Delta t$；
   - 网络丢包/乱序/强制断连故障注入 $\to$ 外部传输信道扰动算子 $\mathcal{B}_{\text{net}}$（从而不再破坏生产隔离律）；
   - `Fallback` 遥测桶、环形日志、HTTP 只读面板 $\to$ 第 3 层只读诊断投影 $\mathcal{V}_{\text{diag}}$。

### 1.2 严格单向三层（四清晰逻辑单元）架构收束（$\Phi \to P_p / T \to f$）

为彻底消除 Round-1 暴露的“人类端 $\Phi$ 实际在读 `CurrentRun` 跑本地引擎而 AI/CLI 没跑，导致源不对称与穿墙”的架构自相矛盾（Astra F-12、Opus F-12、Fable F-13），我们将系统收束为**严格单向三层、内部划分为四个清晰逻辑单元**：

```text
┌──────────────────────────────────────────────────────────────────────────────────┐
│  第 1 层：纯设备/策略转义层 Φ  (Pure Translation Layer — 零读 S、零读原版 u)      │
│    人类键鼠 / 人类手柄 / AI 策略 / CLI 测试脚本 / 零输入 ∅                        │
│        ──── Φ_src ────▶  零来源标签语义意图流 Intent(p, t)                        │
│                          (移动期望方向 / 语义保持通道 E_HOLD / 指向点 / 共识选择)  │
└────────────────────────────────────────┬─────────────────────────────────────────┘
                                         │ 仅单向下行 Intent（无键位码、无来源标签）
                                         ▼
┌──────────────────────────────────────────────────────────────────────────────────┐
│  第 2 层：核心运转层  (Clean DOF Dynamical Core — 分 2a / 2b 两协同单元)         │
│  ┌────────────────────────────────────────────────────────────────────────────┐  │
│  │  2a. 席位本地预测/子权威器 P_p  (所有源共享同一物理/武器/冷却预测契约!)     │  │
│  │    • 人类端：有头本地副本执行移动/冲刺/蓄力/武器与局部碰撞                 │  │
│  │    • AI/CLI 端：无头运行同一预测器契约与碰撞可行域校验（零穿墙、真源对称） │  │
│  │    • 输出统一语义边界 B(t) = (Δt, B_pose, B_atk, B_hit/hurt, B_int, B_mp) │  │
│  └─────────────────────────────────────┬──────────────────────────────────────┘  │
│                                        │ 统一语义边界条件 B(t)（3-Lane 传输）    │
│                                        ▼                                         │
│  ┌────────────────────────────────────────────────────────────────────────────┐  │
│  │  2b. 权威核心演化核 T  +  极薄双向 Lens Wrap & C++ Leaf 契约（第 8 节）     │  │
│  │    • 推进 S_Markov(t+) = T(S_Markov(t), B(t); K)，统一仲裁血/甲/构建/剧情   │  │
│  │    • 校核 E_POSE 可行域（拒绝非法位移时必须递增 H-02 tpEpoch 纠偏回弹!）    │  │
│  │    • 校核 E_HIT（0.5s 敌位历史环缓冲）与 E_HURT（存在性/防重放）           │  │
│  │    • 与原版杂糅引擎 u 仅通过双向 Lens(get/put) + Leaf-1/2/3 契约解耦       │  │
│  └────────────────────────────────────────────────────────────────────────────┘  │
└────────────────────────────────────────┬─────────────────────────────────────────┘
                                         │ 仅单向下行 S_obs(p, t) 与语义跃迁事实
                                         ▼
┌──────────────────────────────────────────────────────────────────────────────────┐
│  第 3 层：只读输出投影层 f  (100% 单向可删除)                                     │
│    V(t) = (V_render, V_audio, V_diag) = f(S_obs(t), ΔS(t); K)                    │
│    • 渲染/动画/过场/特效/BGM/SFX/UI/诊断面板；∂T/∂V ≡ 0，零反向阻塞演化核 T      │
└──────────────────────────────────────────────────────────────────────────────────┘
```

**三层代码边界硬门禁（Astra / Opus / Carbon / Fable 审查一票否决项）**：
1. **层 1（$\Phi$）门禁**：严禁读写 $\mathcal{S}$、严禁触碰原版表 $\mathbf{u}$、严禁在 `Intent` 或 $\mathcal{B}(t)$ 中携带任何输入源标识（`human`/`ai`/`mouse`/`pad`）或硬件按键位掩码；
2. **层 2a/2b（$P_p$ 与 $T$）门禁**：所有输入源必须经同一套物理可行域与武器冷却校验契约；核心核 $T$ 严禁调用 Leaf-1 设备查询原语（`IsControlDown`/`GetCursorWorldLocation`/`UseMouse`/`NotifyOnControl*`）；所有对原版杂糅表 $\mathbf{u}$ 的读写收敛到第 8 节双向 Lens，严禁在演出函数中阻塞权威推进；
3. **层 3（$f$）门禁**：严禁反写 $\mathcal{S}_{\text{Markov}}$；严禁构造“等客户端播完动画才释放世界锁”的反向因果边；删光整层后第 2 层核心在给定 $(\mathcal{S}_{\text{Markov}}(0), \mathcal{B}(t))$ 下仍无死锁自发演进。

### 1.3 五条准入公理（A1–A5）与三条严格定理

| 公理 | 形式化条件 | 判否示例（严禁混入） |
|---|---|---|
| **A1 边界条件源对称性** | 对同一初始态与同一合法语义边界序列 $\mathcal{B}(t)$，无论由键鼠/手柄/AI/CLI/$\varnothing$ 经 $\Phi \to P_p$ 生成，$T$ 执行完全同一转移且零源分支 | `Attack1/2/3`、`moveX/aimX`、`taps`、`UseMouse`、`GetCursorWorldLocation`、`aiLocked`、`human-native`、`needsLocalPad`、虚拟手柄 |
| **A2 零视觉/零 I/O 单向因果律** | $\partial T / \partial \mathcal{V} \equiv 0$；音频叙事触发由 $(\mathcal{S},\mathcal{K})$ 确定而非依赖音频句柄返回值；纯视觉 `wait()` 从 $T$ 彻底剥离 | `ScreenAnchors`、`clip`、`FadeIn/Out`、`room.intro/bnr/bgm`、`ev2 pres`、依赖 `playedSpeechId>0` 才写 `SpeechRecord`、以客户端播完为条件锁死权威 |
| **A3 马尔可夫充分性（按态分层）** | 仅对 $\mathcal{S}_{\text{Markov}}=(\mathcal{S}_{\text{rep}}, X_h)$ 断言下一步演化唯一性；对 $\mathcal{S}_{\text{obs}}(p)$ 断言客户端任意时刻画面与本地交互重建充分性 | 漏 `Flipped`、漏 `SeedMystery.OutcomeKey`、漏 `H-10` 随机倍率、漏 `SlottedSpell.Talents`、漏 `recentHeroDamage` 到期队列、漏 PRNG 流游标 |
| **A4 最小独立性（零冗余）** | $\mathcal{S}_{\text{rep}}$ 中每一条目均须有“删去该项后存在两个可达局面分叉”的独立性见证，零占位项、零双记、零派生缓存 | 把 `E-10` 计入独立维数；`SpellCharge` 同时列在 `H-14`/`R-06`；`HealthBuffer` 与 `HealthBufferSources` 双记；`ArenaZone` 重复 `E-08` |
| **A5 闭合强类型与唯一写权** | 每项具备闭合类型定义（**零 `any`、零“120+ 键”打包**）、完整仓库/零售 `File:Line`、生命周期与唯一写权 | `map<Flag, any>`、裸文件名（如省略 `src/hack/` 前缀）、未解决的双写权冲突（如 `H-03` 与 `H-12` 争写冲刺无敌） |

> **定理 1.3a（权威马尔可夫充分性定理）**：给定静态知识库 $\mathcal{K}$、任意时刻的完整权威马尔可夫状态 $\mathcal{S}_{\text{Markov}}(t) = (\mathcal{S}_{\text{rep}}(t), X_h(t))$ 以及后续全部外部边界条件流 $\mathcal{B}(\ge t)$（含显式交付次序），权威核 $T$ 的后续全部语义状态轨迹唯一确定。
>
> **定理 1.3b（客户端任意时刻观测重建等价性定理）**：在任意时刻 $t$ 销毁客户端 $p$ 全部内存与进程，启动空客户端并仅注入 $\mathcal{S}_{\text{obs}}(p, t)$ 与 $\mathcal{K}$，重建后的客户端在地图碰撞几何、实体存在性与血/甲/盾/异常态、可交互物、构建规则及多人共识界面上与未销毁客户端语义等价。
>
> **定理 1.3c（零视觉 + 零 I/O 自发演进与模逻辑时间重参数化同构定理，详见第 7.3 节）**：将第 3 层 $\mathcal{V}\equiv\varnothing$ 与物理外设完全剥离、将表 7.1 全部纯视觉 `wait()` 归零、同时把所有含玩法语义的等待窗口保留为显式计时器 DOF $(\text{pendingTransition}, \tau_{\text{rem}}) \in X_h$ 并将音频叙事触发脱耦为确定性规则后：① 在有敌活跃场景中，即使外部零输入（$\mathcal{B}_{\text{ext}}\equiv\varnothing$）仅推进 $\Delta t$，系统仍自发完成刷怪→受击→死里逃生→全灭回营并解除控制锁；在安静场景（Hub/已清房/商店）合法停留在可响应静息态而非死锁；② 在相同初值与边界条件序列下，改造后带完整 144Hz 视觉的运行时与零视觉无头内核的离散语义轨迹在状态投影 $\pi_{\mathcal{S}}$ 下**模逻辑时间重参数化严格同构**。

### 1.4 二维正交分级矩阵：因果耦合度 × 率失真传输等级（Class R0 / R1）

严格落实率失真（Rate-Distortion）工程本质，**废除把“因果重要性”与“传输压缩等级”混为一谈的旧 Tier-1/2 定义**，改用二维正交标注：

- **轴 1（玩法因果耦合度）**：
  - `Core-Semantic`：直接进入战斗胜负、伤害公式、构建规则、剧情门槛或共识判定的状态；
  - `Auxiliary-Spatial`：高频连续空间坐标/朝向/动量，既驱动画面呈现又通过空间阈值谓词 $\phi(x)$（命中、半径 950 施法充能 `Content/Scripts/SpellLogic.lua:278`、交互距离、占点圈 `Content/Scripts/EncounterLogic.lua:2602`）间接进入玩法；
  - `Pure-Visual`：不进入任何玩法规则，一律逐出 $\mathcal{S}_{\text{Markov}}$ 归第 3 层 $\mathcal{V}$。
- **轴 2（实网传输保真等级 — Rate-Distortion Class）**：
  - **Class R0（离散零失真可靠态）**：低熵离散状态（血/甲/盾/无敌/Debuff/Boss 阶段/构建/剧情/经济/共识/强传 `tpEpoch`），走 **Lane 0 可靠有序**，内容失真恒为 0；
  - **Class R1（高频有界失真连续态）**：高频连续位姿/朝向/动量（`H-01`, `E-02`, `O-02`），走 **Lane 1 不可靠最新覆盖**，采用**任务加权失真度量**：
    $$d(x, \hat{x}) = \|x - \hat{x}\|^2 + \lambda \cdot \mathbf{1}\big[\phi(x) \neq \phi(\hat{x})\big]$$
    为使离散谓词 $\phi(x)$ 的翻转代价归零（避免任何有界误差 $e$ 在临界带 $|s|\le e$ 翻转命中/闪避/充能判定），采用**分布式函数压缩原则**：**所有以 Class R1 连续位姿为输入的离散阈值谓词 $\phi(x)$，一律在持有该位姿无损真值的一端判定**，再将极低熵的离散结果（`E_HIT`、`E_HURT`、`E_INTERACT`、施法充能脉冲）通过 Class R0 无损上报，权威核仅做几何裕度容差校核（保证 $|s| > e$，角误差引入端点偏差 $\le 2L\sin(|\delta\theta|/2)$，插值加速度残差 $\le A h^2/8$）。

---

## 第 2 节：第 1 层输入转义层 $\Phi$、源无关边界条件 $\mathcal{B}(t)$ 与全量输入原语契约

### 2.1 五类外部源 $\xrightarrow{\Phi} \text{Intent} \xrightarrow{P_p} \mathcal{B}(t)$ 显式映射矩阵

所有输入源在进入权威核 $T$ 之前，均经过同一套本地预测器 $P_p$（含统一移速上限 $v_{\max}(1+\eta)$、英雄基础速度 `540 px/s` `Content/Game/Units/PlayerUnits.sjson:26` 与 `IsLocationBlocked` 碰撞可行域校验），彻底消灭“人类受碰撞约束、AI 直接瞬移穿墙”的伪源对称：

| 外部输入源 | 第 1 层 $\Phi$ 产出（零来源标签 `Intent`） | 第 2 层a 预测器 $P_p$ 统一产出标准边界 $\mathcal{B}(t)$ | 严禁越界触碰 |
|---|---|---|---|
| **1. 人类键鼠（KB+M）** | 移动期望向量、世界指向点 `aimPoint(x,y)`、语义通道按下/保持/松开（`attack/special/cast/dash/hex/interact/gift/reroll`）、菜单语义选择 | 有头本地 $P_p$ 运行移动/冲刺/蓄力/武器状态机与命中判定，产出 `E_POSE`、`E_ATK_*`、`E_HOLD`、`E_AIM_TARGET`、`E_HIT`/`E_HURT`、`E_INTERACT*`、`B_mp` | 严禁传按键位掩码、`UseMouse=false`、`native/host-input/local-device.hpp` 鼠标偏移 |
| **2. 人类手柄（Gamepad）** | 左摇杆期望向量、右摇杆/辅助锁敌指向点、同构语义通道保持/松开、菜单语义选择 | 走与键鼠**完全同一套 $P_p$**，产出字节级同构的 $\mathcal{B}(t)$ | 严禁传 `moveX/aimX`/`taps`；权威端零虚拟 SDL 手柄 |
| **3. AI 代理（AI Bot）** | 导航期望向量、策略选定的目标点/目标实体 ID、语义攻击/保持/交互/共识决策 | **经无头同构 $P_p$** 执行可行域碰撞约束、蓄力/冷却计时器与武器状态机，产出与人类同构的 $\mathcal{B}(t)$ | 严禁绕过碰撞直接发穿墙 `E_POSE`；删 `aiLocked`/`needsLocalPad`/`SubmitLocalPad` |
| **4. CLI / 自动化测试脚本** | 确定性意图脚本（支持离线单步 $\Delta t$） | 经同一 $P_p$ 校验可行域后产出 $\mathcal{B}(t)$（测试前置初值仅通过独立初值装载器注入，不混入运行态） | 严禁绕过 $\mathcal{B}(t)$ 在运行中偷改原版全局表 |
| **5. 零输入（$\varnothing$，自由边界）** | $\text{Intent} \equiv \varnothing$ | 仅时间边界 $\Delta t > 0$ 推进，$\mathcal{B}_{\text{ext}} \equiv \varnothing$ | 有敌活跃房自发演进至全灭回 Hub；安静房合法静息 |

### 2.2 完备的源无关语义边界原语集（覆盖机械实扫全部 65 处原版控制钩子）

机械扫描原版全部逻辑脚本检出 **65 处**控制/鼠标调用点（完整穷举映射见第 6.3 节），旧版 5 个出招原语无法覆盖持续按住/释放（`SelfCastBoon`、挖矿、驱魔、战斧格挡/旋风、月神激光）、持续瞄准指向（`ForceLaserFacing`）、位移招式结束（`WeaponLobSpecial`、`WeaponSkullImpulse`）、小游戏时序结果（钓鱼 QTE）及跨流延迟命中裁定。完整无损原语集定义如下：

| 边界类别 | 原语名称与强类型载荷（**零 `any`、零 `...`**） | 传输通道 | 权威核 $T$ 校验与执行语义 |
|---|---|---|---|
| **时间边界** | $\Delta t \in \mathbb{R}_{>0}$（权威单调逻辑步长，固定仿真步 $T_s = 33.33\text{ms}$ @ 30Hz） | 权威内部 | 驱动物理积分、AI 协程、弹体、DOT 跳伤相位、无敌/冷却/玩法等待计时器 |
| **位姿动量** | `E_POSE{seat, roomInst, tpEpoch, x, y, z, angle, vx, vy, vz, locomotionState, clientTime, ackSnapTick}` | Lane 1 (R1) | 校验 `roomInst`、`tpEpoch`、`v <= v_max*(1+η)`、`not IsLocationBlocked` 及 `H-17`；内嵌 `2 B ackSnapTick` 驱动每连接已确认基线差分；**若因 `H-17`/倒地/越界拒绝且偏差超阈值，权威必须递增 `H-02 tpEpoch` 经 Lane 0 下发强传纠偏**（彻底根治 RTT 窗口永久隔墙分叉！） |
| **出招蓄力** | `E_ATK_CHARGE_START{actionId, seat, seatGen, roomInst, tpEpoch, clientTime, viewTick, weaponName, chargeStage, origin(x,y,z), aimAngle, targetPoint(x,y)?, targetStack?}`<br>`E_ATK_CHARGE_STAGE{actionId, seat, roomInst, tpEpoch, clientTime, weaponName, chargeStage, chargeValue, targetPoint(x,y)?, targetStack?}` | Lane 0 (R0) | 同步 `H-16` 蓄力阶段、连续 `chargeValue`（`Content/Scripts/WeaponLogic.lua:1643, 1697-1705`）与 **LIFO 有序锁敌栈 `targetStack`**（`Content/Scripts/WeaponLogic.lua:2633, 2379-2380`）；黑衣 Ω 盾挂 `ExAttackSuitShield/Defense`；支持远程投掷类武器蓄力期 2D 落点 `targetPoint` |
| **出招释放** | `E_ATK_FIRE{actionId, seat, seatGen, roomInst, tpEpoch, clientTime, viewTick, weaponName, chargeStage, chargeValue, isPerfectCharge, origin(x,y,z), aimAngle, targetPoint(x,y)?, targetStack?}`<br>`E_ATK_CHARGE_CANCEL{actionId, seat, roomInst, weaponName}`<br>`E_ATK_RELEASE{actionId, seat, roomInst, weaponName, t_local}` | Lane 0 (R0) | 校验 `H-09/H-17`/蓝量 `H-05`/弹药 `H-13`/咒术充能 `H-14` 及基于 `Content/Game/Weapons/*.sjson` 的最小出招间隔上限；`E_ATK_RELEASE` 覆盖 `Content/Scripts/CombatLogic.lua:83` `OnWeaponTriggerRelease`（战斧 `CheckSpinControl` `Content/Scripts/WeaponLogic.lua:1456-1476`、火炬 `ResetFireSequence` `:2044-2058` 及火炬早射清冷却重设窗口 `:2031-2039`）；**BLINK 类位移武器不由权威覆写坐标（避免与 `E_POSE` 双写冲突），权威仅挂 `RushWeaponInvulnerable` 等判定状态** |
| **持续保持与指向** | `E_HOLD{seat, roomInst, channel, pressed: bool, t_local}`（`channel` $\in \{\text{cast}, \text{use}, \text{sprint}, \text{hex}, \text{block}, \text{exorcismL}, \text{exorcismR}\}$）<br>`E_AIM_TARGET{seat, roomInst, actionId, targetPoint(x,y), aimAngle, t_local}` | Lane 0 (`E_HOLD`) / Lane 1 (`E_AIM_TARGET`) | `E_HOLD` 彻底替代零售内核对 `IsControlDown` / `NotifyOnControlReleased` 的全部直接查询（`SelfCastBoon` `Content/Scripts/PowersLogic.lua:1537-1545, 1677, 2973`、`WeaponAxeBlock2`、`WeaponSpellLaser` `LaserFireCancelable` `Content/Scripts/SpellLogic.lua:1864-1866`、挖矿/驱魔 `Content/Scripts/HarvestLogic.lua:638, 905-906`）；`E_AIM_TARGET` 彻底替代 `ForceLaserFacing`（`Content/Scripts/SpellLogic.lua:1952-1967`）对 `UseMouse`/`GetCursorWorldLocation` 的硬编码耦合 |
| **位移招式结束** | `E_ATK_LOCOMOTION_END{actionId, seat, roomInst, tpEpoch, weaponName, blocked: bool, endPose(x,y,z,angle)}` | Lane 0 (R0) | 统一覆盖 `OnRamWeaponComplete{"WeaponSprint"}`（`Content/Scripts/WeaponLogic.lua:308`）、`OnBlinkFinished{"WeaponBlink"}`（`:1670`）、`OnBlinkFinished{"WeaponLobSpecial"}`（`:1694-1759`，清除 3600s `LobWeaponInvulnerable` 并传递美狄亚撞障引爆 `blocked` 标志）及 `OnRamWeaponComplete{"WeaponSkullImpulse"}`（`Content/Scripts/PowersLogic.lua:5327-5332`） |
| **PvE 延迟命中/受击** | `E_HIT{attackId, seat, seatGen, roomInst, viewTick, targetKey, targetPos(x,y), weaponName, hitIndex}`<br>`E_HURT{seat, seatGen, roomInst, viewTick, sourceKey, projKey?, weaponName, dodgedByIFrame: bool, heroPos(x,y)}` | Lane 0 (R0) | **玩家→怪（`E_HIT`）**：权威在 0.5s 敌人历史环缓冲（$W_{\max}=250\text{ms}$）校核目标存活、位置误差 $\le q + A h^2/8 + v_{\max}\delta_{\text{clock}}$、武器射程与每 `attackId` 命中上限后，由权威 RNG 统一结算 `E-03/E-05/E-06`；<br>**怪→玩家（`E_HURT`）**：受击方本地按含 16 帧 `RushWeaponInvulnerable` 画面裁定是否闪避，权威校验弹体/攻击存在性与防重放后结算 `H-04/H-06/H-07/H-08` |
| **交互与小游戏** | `E_INTERACT{seat, roomInst, targetObjectId, interactKind, heroPos(x,y), itemName?, amount?, multiMode?}`<br>`E_INTERACT_RESULT{sessionId, seat, roomInst, targetObjectId, kind("mining"\|"exorcism"\|"fishing"), outcome("too_early"\|"success"\|"too_late"\|"way_late"\|"timeout"), harvestCount}` | Lane 0 (R0) | 携带发起时 `heroPos` 消除与 `E_POSE` 跨信道超距竞态；`itemName/amount/multiMode` 补齐送礼（`Content/Scripts/GiftLogic.lua:171, 195-199`）与花园单/多种（`Content/Scripts/GardenLogic.lua:79, 85, 123`）；`E_INTERACT_RESULT` 忠实保留钓鱼 4 分支（`Content/Scripts/HarvestLogic.lua:1057-1138`）与挖矿/驱魔结果，无输入超时按 `outcome="timeout"` 失败而非伪造必然成功 |
| **多人共识与构建操作** | `E_ROOM_READY{inst}`、`E_EXIT_VOTE{op, doorId}`、`E_TALK{id, op, choiceIdx?}`、`E_BOON_CHOOSE{opportunity, choiceIdx, reroll?: bool}`、`E_SPELL_CHOOSE{opportunity, spellIdx}`、`E_TALENT_INVEST{col, row, payGold?: bool}`、`E_SHOP_OP{shopKind("world"\|"well"\|"surface"\|"sell"), slotIdx, op("buy"\|"speedup"\|"sell"\|"reroll")}`、`E_CUTSCENE{id, op("done"\|"skip")}`、`E_RUN_CLEAR_CLOSE{id}`、`E_HUB_CLAIM{op, target, args}`、`E_HUB_BUY{id, op, itemName}`、`E_HUB_GIFT{npcId, resourceName, amount}`、`E_HUB_DEPART{kind, doorId}`、`E_SEAT_UPLINK{version, typedPatch}`、`E_LEAVE{reason}` | Lane 0 (R0) | 严格强类型 Schema（消灭 `E_HUB_GIFT(...)` 与无约束 `delta`）；补齐月神初选（`Content/Scripts/SpellScreenLogic.lua:1-120`）、星途二维图点亮（`Content/Scripts/TalentScreenLogic.lua:138-250`）与卡戎井/地表赫尔墨斯神龛二段加速/净化池（`StoreLogic.lua`、`SurfaceShopLogic.lua`、`SellTraitLogic.lua`）；全部带操作代数/幂等令牌防重连重放 |

### 2.3 全 6 把主武器（24 形态）+ 5 只魔宠 + 7 咒术完备性核验

- **6 把主武器 × 4 形态（24 形态）**：实核 `Content/Scripts/WeaponSets.lua:40-47` 与 `Content/Scripts/TraitData_Aspect.lua:4-269`（法杖）、`:874-1156`（双刃）、`:1646-2097`（骷髅头）、`:2396-2907`（火炬）、`:3406-3752`（战斧）、`:4607-4989`（黑衣），以及全部蓄力段 `Content/Scripts/WeaponData_Staff.lua:474`、`Content/Scripts/WeaponData_Dagger.lua:386`、`Content/Scripts/WeaponData_Axe.lua:332-338`、`Content/Scripts/WeaponData_Torch.lua:105, 195`、`Content/Scripts/WeaponData_Lob.lua:250`、`Content/Scripts/WeaponData_Suit.lua:368`——均由上述 2.2 节原语无损覆盖（包括双刃 `WeaponDagger5` 权威计算背刺落点并递增 `H-02 tpEpoch` 唯一写权、战斧 `WeaponAxeBlock2` 走 `E_HOLD("block")`、火炬早射清冷却走 `E_ATK_RELEASE`、骷髅头美狄亚撞障引爆走 `E_ATK_LOCOMOTION_END`、黑衣多导弹 LIFO 栈走 `targetStack`）。
- **5 只魔宠（更正旧版“4 魔宠”笔误）**：实核 `Content/Scripts/FamiliarData.lua:1-8, 51, 1879, 2286, 2556, 2915`（`FrogFamiliar` 弗里诺斯、`CatFamiliar` 图勒、`RavenFamiliar` 拉基、`HoundFamiliar` 赫库芭、`PolecatFamiliar` 盖尔，共 5 只），归属席位并在 Boss 转阶段由权威事务一并重定位。
- **7 种月神咒术 + 2 种变身**：含持续激光 `WeaponSpellLaser`（`E_HOLD("hex")` + `E_AIM_TARGET`）、陨石/跳跃落点（`targetPoint`）、时间减缓（`M-07`）与暗面变身（替换 `H-09` 运行武器集）。

---

## 第 3 节：实网多人系统工程、GDC 最佳实践与严谨理论上下界

### 3.1 网络工况基准矩阵与原版物理参数真值

所有计算均基于机械实扫原版 `Content/Game/**/*.sjson` 得到的真实游戏参数：
- **英雄基础移速**：$v_p = 540\text{ u/s}$（`Content/Game/Units/PlayerUnits.sjson:26`）；
- **敌方单位移速**（`Content/Game/Units/Enem*.sjson`，163 个非零速度条目，连同 191 单位全集）：中位数 **$390\text{–}400\text{ u/s}$**、P90 **$650\text{ u/s}$**、最大值 **$1275\text{ u/s}$**；
- **敌方弹体移速**（`Content/Game/Projectiles/*.sjson`，266 个非零速度条目 / 548 弹体定义）：中位数 **$900\text{–}1200\text{ u/s}$**、P90 **$2400\text{–}3000\text{ u/s}$**；
- **零售冲刺无敌窗口与参数**：$W = 16\text{ frames} = 266.7\text{ ms}$（`Content/Game/Weapons/PlayerWeapons.sjson:6-68`，`WeaponRange = 320 px`、`BlinkDuration = 0.20 s`、`RushWeaponInvulnerable`）；现行客户端默认插值缓冲 `viewDelayPeriods = 2`（`src/client/view.lua:72, 387-420`，20Hz 下 `100 ms`，30Hz 下 `66.7 ms`）；
- **权威仿真与快照解耦拍率**：权威模拟可匹配原版 60fps 帧表（`60 Hz / 16.67 ms`）或 30Hz（`33.33 ms`，`src/authority/server.lua:434-435`），下行快照默认 $f_s = 30\text{ Hz}$（$T_s = 33.33\text{ ms}$）。

| 工况档位 | 往返延迟 RTT ($R$) | 单程抖动 $\sigma_j$ | 丢包率 $p$ | 建议最小抖动缓冲 $T_{\text{buf}}$（@30Hz） |
|---|---:|---:|---:|---:|
| **本机回环（Localhost）** | `0.2–1 ms` | `~0.3 ms` | `0%` | `0–34 ms`（同机可零插值） |
| **局域网（LAN）** | `2–5 ms` | `~1 ms` | `< 0.1%` | `36–40 ms` |
| **国内同区公网（WAN）** | `40–80 ms` | `5–15 ms` | `1–2%` | `67–112 ms`（$\ge 2T_s + 3\sigma_j$） |
| **跨区公网（Inter-Region）** | `150–250 ms` | `20–40 ms` | `3–5%` | `127–187 ms` |

### 3.2 延迟—空间误差严格推导与“纯权威判定”的公网崩溃点

记上行延迟 $u$、下行延迟 $d$（$u + d = R = \text{RTT}$；非对称链路不能默认 $u=d=R/2$），插值缓冲 $T_{\text{buf}}$，拍采样/排队等待上界 $T_s$。客户端在时刻 $t$ 看到的敌人/敌弹位于权威历史时刻 $t - (d + T_{\text{buf}})$；客户端发射的指令再经 $u + T_s$ 到达权威并被执行，故**玩家瞄准/闪避瞬间与权威执行瞬间的总龄差上界**为（显式修正早先漏算上行 $R/2$ 与拍量化的公式）：

$$\Delta_{\text{worst}} = u + d + T_{\text{buf}} + T_s = \text{RTT} + T_{\text{buf}} + T_s, \qquad \Delta x_{\text{uncomp}} \le v \cdot \Delta_{\text{worst}}$$

若坚持“纯权威判定敌弹命中”，玩家在画面上完美时机区间 $(0, W)$ 与权威接受区间 $(\Delta, \Delta + W)$ 的重叠比例仅为 $\max(0,\; 1 - \Delta / W)$：

| 网络工况 | RTT | $\Delta_{\text{worst}}$（含 $T_{\text{buf}}\ge 38\text{ms}, T_s=33\text{ms}$） | 敌人移速偏差（400 / 650 u/s） | 敌弹偏差（1000 / 2400 u/s） | 纯权威闪避窗口重叠率 $\max(0, 1-\Delta/267\text{ms})$ |
|---|---:|---:|---:|---:|---:|
| **本机** | `0.2 ms` | `71 ms`（零缓冲时 `33.5 ms`） | `28 / 46 u` | `71 / 170 u` | `73%`（零缓冲 `87%`） |
| **局域网** | `2 ms` | `73 ms` | `29 / 47 u` | `73 / 175 u` | `73%` |
| **国内公网 40ms** | `40 ms` | `111 ms` | `44 / 72 u` | `111 / 266 u` | `58%` |
| **国内公网 80ms** | `80 ms` | `151 ms` | `60 / 98 u` | `151 / 362 u` | **`43%`**（过半肉眼完美闪避判中！） |
| **跨区 150ms** | `150 ms` | `221 ms` | `88 / 144 u` | `221 / 530 u` | **`17%`** |
| **跨区 200ms** | `200 ms` | `271 ms` | `108 / 176 u` | `271 / 650 u` | **`0%`**（肉眼完美闪避 100% 暴毙！） |

**铁证结论**：在 $80\text{ ms}$ 以上公网环境下，任何“客户端主位移动 + 权威端直接裁定命中/闪避”的朴素方案在数学上必然崩溃。

### 3.3 GDC 最佳实践与 *Hades II* PvE 合作联机判定方案

结合业界成熟实践（Valve Source 延迟补偿 Yahn Bernier、*Overwatch* GDC 2017 Tim Ford 有界回溯与防御优先、*Halo: Reach* GDC 2011 David Aldridge 优先级封包、Glenn Fiedler *Gaffer on Games* 基线增量快照、Warframe “NPCs don't complain” / Bungie 2017 玩家自有权威 / *Risk of Rain* PvE 协作实践、Valve Steam Datagram Relay Multi-Lane），受限于闭源 C++ 引擎无法把全场物理体整体回溯多帧，本规格采用**PvE 合作最优双边判定 + 权威有界校核**：

1. **玩家 $\to$ 怪物命中（Shooter-side `E_HIT` + 权威历史环缓冲宽容校核）**：
   - 本席 $P_p$ 对本地敌人木偶执行原版武器命中检测，通过 Lane 0 上报 `E_HIT{attackId, targetKey, viewTick, targetPos, weaponName, hitIndex}`；
   - 权威端维护近 $\Delta_{\text{hist}} = 0.5\text{–}1.07\text{ s}$（`30` 怪 × `15–64` 拍，内存仅 `15–46 KB`、查询 `< 0.03 ms/拍`）的敌人位姿与存活历史环缓冲，校核窗口上限取 **`W_max = 180–200 ms`**（推荐目标硬截断防滥用，极端宽容上限 `250 ms`；慢速实体弹不套瞬发回溯而采用发射点扫掠追赶积分 $W_{\text{catch}} = 100\text{ ms}$）：
     $$\|x^{\text{hist}}_{\text{auth}}(\text{viewTick}) - x_{\text{claim}}\| \le q + \frac{A h^2}{8} + 2L_{\text{atk}}\sin\frac{\delta\theta}{2} + V\big[\varepsilon_{\text{clk}} + \max(0, \Delta - W_{\max})\big]$$
     同时校核目标在 `viewTick` 存活或死于容差窗内、攻击距离 $\le \text{Range}(1+\eta)$、同一 `attackId` 命中次数不超上限，**禁止跨 `tpEpoch`/转阶段插值，禁止回溯重触发已结算掉落**。校核通过后由权威 RNG 统一结算伤害与 Debuff。
   - **超窗降级**：当 $\Delta > W_{\max}$ 时，超出部分按上式优雅有界退化为权威当前位姿判定，并在第 3 层 HUD 显示高延迟提示（诚实声明：无网络延迟上界时不存在无条件零误判保证）。
2. **怪物 $\to$ 玩家受击与闪避（Defender-side `E_HURT` + 权威存在性与防重放校核）**：
   - 受击方客户端在自己无损位姿与本地 16 帧 `RushWeaponInvulnerable` 窗口下判定敌弹/敌招命中与闪避，命中时上报 `E_HURT`；
   - 权威在有界闪避核验窗 **`W_dodge = 120–150 ms`** 内校验该弹体/敌招存在性、冲刺冷却与最大位移包络（`<= 450 px`）及防重放后扣减 `H-06`/`H-04` 并触发 `CheckLastStand`/`Down.kill`。**受击方闪避公平率恢复至 100%**；旁观者视觉偏差 $\le v_p\Delta$，属无害视觉延迟。
   - 为避免致死一击与迟到闪避冲突，在窗口 $D = W_{\text{dodge}} \le 150\text{ ms}$ 内暂缓不可逆全灭/掉落广播，超时按明文确定性规则定案并记入遥测。
3. **其余空间阈值谓词（分布式函数压缩）**：施法半径 950（`Content/Scripts/SpellLogic.lua:278`）、交互距离、骷髅弹拾取、岩浆/安全区判定均在持有无损位姿的一端触发离散边界，权威做容差几何校核。

### 3.4 3-Lane 传输通道架构（根治单流 HoL 阻塞）

**实证现状缺陷（闭环 Carbon F-22 & Opus F-17 & Fable F-17）**：
1. **双后端全为单一可靠流**：`src/net/tcp.lua:24` 虽在应用层对 `snap2` 做队列置换，但底层仍是单一 TCP 字节流；`native/steam-bridge/steam_bridge.hpp:507` 与 `src/net/steam_transport.lua:99, 300` 对全部消息硬编码 `k_nSteamNetworkingSend_ReliableNoNagle`——尽管 `native/steam-bridge/steam_abi.hpp:69-74, 161, 347` 已预留 `k_nSteamNetworkingSend_Unreliable`、`m_idxLane` 与多 Lane 接口却未绑定 `ConfigureConnectionLanes`！
2. **216 KB `hubStream` 队头阻塞实算**：`src/authority/hub_stream.lua:45-53` 虽按 `8 KiB` 分块，但同步点突发预算高达 `COMMIT_BURST_RATE = 4 MiB/s` / `COMMIT_STEP_CAP = 512 KiB`（`src/config.lua:450-458, 552-559`），单步即将整包 216 KiB 一次性灌入唯一可靠队列，在 1–10 Mbps 瓶颈下串行阻塞战斗帧 `0.5–5.1 s`；30 pps 下单次丢包冻结全流 $\text{RTT} + 100\text{ ms}$，5% 丢包、80 ms RTT 下**约 27% 的会话时间处于全流冻结**；
3. **现行 `BinWire` 无法跑在真不可靠通道上（Carbon F-22 致命点）**：`src/protocol/bin_wire.lua:11-16, 679-800` 维护全局唯一顺序步进的 `enc.slots`（`predX = slot.qx + slot.dx`）与 `enc.strList`，隐含**零丢包有序送达假设**。一旦切到真不可靠 UDP/SDR 通道，**任意丢失 1 帧 `snap2`**，客户端槽位预测基准、位图下标与字符串字典即刻永久失步崩溃！

**D137 强制 3-Lane 分离与 Per-Peer ACKed-Baseline 契约（三通道拥有完全正交、互不共享的编码上下文）**：

| 通道 | 传输语义与优先级 | 承载内容 | 编码基线、LOD 与防饥饿机制 |
|---|---|---|---|
| **Lane 0** | **Reliable-Ordered（最高优先级，权重 4）**；UDP/SDR 下对小载荷附带未确认事件捎带重传（piggyback） | Class R0 离散真值跃迁、伤害/Debuff/阶段事实、字符串字典与实体生成定义、`H-02 tpEpoch` 强传、`E_HERO_FORCE`、`E_HIT`/`E_HURT`、`E_ATK_*`、`E_HOLD`、全部 $\mathcal{B}_{\text{mp}}$ 共识 | 独立自描述事件编解码器，**绝不与 Lane 1 共享可变字符串字典**；$p=5\%$ 时捎带重传 p99.9 尾延迟 $\le d + 3T_s$（远优于 TCP RTO） |
| **Lane 1** | **Unreliable-NoDelay-Latest（中优先级，权重 4，可丢弃）** | Class R1 连续高频位姿/动量快照（`H-01`, `E-02`, `O-02`）与客户端上行 `E_POSE`、`E_AIM_TARGET` | **彻底取代旧 `bin_wire.lua` 顺序差分，改用 Glenn Fiedler Per-Peer ACKed-Baseline Ring Buffer（$K=32$ 拍 $\approx 1.07\text{ s}$ @30Hz）**：客户端经 `E_POSE.ackSnapTick` 确认基线，服务端仅相对已确认基线做二阶差分；**单包严格 $\le 1150\text{ B}$ 防 UDP 分片**；配合 *Halo: Reach* `Priority × Relevance` 网络 LOD（近战威胁区 `30 Hz`、远景非威胁体降频至 `15 Hz`）；单包/连丢包 `<=32` 拍内下一包零重传直恢（`33.3 ms`），连续断流 `>32` 拍发单次 `~1.1 KB` 独立 keyframe |
| **Lane 2** | **Reliable Bulk Paced（最低优先级，权重 1，保障最低份额 $w_{\min} > 0$ 防饥饿）** | `hubStream`、跨夜持久化全量快照、断线重连初始化分块 | Steam 路径启用 `ConfigureConnectionLanes(hConn, 3, prio={0,1,2}, weight={4,4,1})`，Lane 2 限片 `1.2–4 KiB` 且未确认在途上限 `cbPendingReliable <= 16 KiB`，将战斗帧线端串行抖动封顶在 **1 个 MTU（$\Delta t_{\text{HoL,max}} \le \text{MTU}/B_{\text{link}} \approx 1.92\text{ ms}$ @ 5 Mbps）**；TCP 兜底采用独立 bulk 连接或 $\le 2\text{ KB}$ 切片令牌桶插帧 |

### 3.5 严谨理论上下界与工程验收预算总表

重压战斗房基准：**4 玩家 + 30 敌人 + 50 投射物 @ 30 Hz**（加速度上界 $a_{\max}=6000\text{ u/s}^2$、量化步长 $q=0.5\text{ u}$；静止实体 0 字节、直线/规则弹体仅发生成/变更/消亡事件）：

| 工程指标 | 严格理论下界（香农 / 率失真 / 排队论） | D137 推荐工程目标预算 | 退化 / 无压缩理论上界 |
|---|---|---|---|
| **单客户端下行总带宽（重压房）** | 载荷 $1.3\text{–}2.3\text{ KB/s}$（运动体线性预测残差 $\le 1.6\text{ B/体/拍}$ + 弹体事件 + 离散事件）+ UDP/SDR 头 $1.4\text{ KB/s}$ $\approx$ **3.7 KB/s** | 稳态 **$\le 8\text{ KB/s}$**；突发令牌桶 **$\le 32\text{ KB/s}$** | 未压缩全量浮点快照 84 实体 × 24B × 30Hz $\approx$ **60 KB/s** |
| **主机总上行带宽（3 远程席）** | $\approx$ **11 KB/s**（~90 kbit/s） | 稳态 **$\le 24\text{–}30\text{ KB/s}$** | $\approx$ **180 KB/s**（1.44 Mbit/s，逼近家宽瓶颈） |
| **客户端上行带宽（`E_POSE` + 意图）** | 载荷 ~0.3 KB/s + 30pps 头 ~1.4 KB/s $\approx$ **1.7 KB/s** | **$\le 3\text{ KB/s}$**（30 pps 与权威拍率对齐） | 60 Hz 时包头翻倍 |
| **采样率下界与插值误差** | 线性插值残差 $\le a_{\max}T_s^2/8$；要求 $D \le 8\text{ u}$ 需 $\ge 9.7\text{ Hz}$，$D \le 2\text{ u}$ 需 $\ge 19.4\text{ Hz}$ | **30 Hz**（残差 $0.83\text{ u}$；配合 `E_HIT`/`E_HURT` 无需 60Hz） | 60 Hz 边际收益 $<15\%$ 而 pps 翻倍 |
| **不可靠通道抖动缓冲下界（Carbon F-23）** | $T_{\text{buf}} \ge (1 + m)T_s + Q_{1-\alpha}(J)$（容忍连续 $m$ 丢包，Cantelli 尾界 $Q_{1-\alpha}\le \mu + \sigma\sqrt{(1-\alpha)/\alpha}$） | 默认开启自适应缓冲（修补 `src/client/view.lua:120-135, 390-420` 未计 $m$ 且默认关闭 `adaptiveBuffer` 缺陷）：最小值 **$\ge 2T_s \approx 67\text{ ms}$**，上限 **`110 ms`**（超限改用 `<= 35 ms` 静态障碍钳位外推防永久粘滞） | $p=5\%$、$m=1$ + 1 拍有界外推下饥饿断帧率压至 $p^3 = \mathbf{0.0125\%}$；极端断流木偶外推硬上限 **250 ms** 后冻结 |
| **权威帧 CPU 与网络 LOD 预算** | 硬实时周期 $16.67\text{ ms}$ (`@60Hz`) / $33.33\text{ ms}$ (`@30Hz`) | 模拟 `60 Hz` + 快照 `30 Hz` 解耦：单步整耗时 **$p_{99.9} \le 12.0\text{ ms}$ (`@60Hz`) / $24\text{–}25\text{ ms}$ (`@30Hz`)**；单包严格 `<= 1150 B` 防分片 | 超载降级顺序：Halo `Priority × Relevance` 远景非威胁体降频至 `15 Hz` → Lane 2 Bulk 限流 → **严禁跳过碰撞或静默丢 Lane 0 伤害/共识事件** |
| **RTT 突变与掉线保护** | 单向时钟同步误差 $\delta_{\text{clk}} \le \lvert\text{RTT}_{\text{asym}}\rvert/2$ | 某席 `E_POSE` 超 **250 ms** 未更新：木偶冻结、标 `MP-01 suspect` 暂停怪物仇恨防站桩暴毙；超 `presenceOfflineSeconds` 正常离线 | 10% 连续突发丢包或服务率低于不可丢到达率时触发显式降级/重连 |

---

## 第 4 节：端到端典型场景数学与代码走查（5 大核心案例）

### 案例 1：镜像战斗房（`Flipped`）+ 击退动量重启重建 + 冲刺 16 帧无敌闪避（`E_HIT` / `E_HURT`）
1. **房前几何闭合**：权威根据 `Content/Scripts/RoomLogic.lua:4362-4369`（先按出入口门向决定，余者按 `FlipHorizontalChance` 抽取）得出 `M-02 Flipped=true`、`M-03 Encounter={Name, Spawns}`，在 `LoadMap` 前下发至客户端；客户端设置 `CurrentRoom.Flipped=true` 使 `SetConfigOption("FlipMapThings", true)` 镜像碰撞几何，并加载对应敌人 `.pkg`（根治 Bug 2）。
2. **冲刺无敌与受击方闪避（修正旧版不存在的 `InvulnerableFlags.Blink`）**：席位 1 发动 `WeaponBlink`，本地 $P_1$ 立即激活 `Content/Game/Weapons/PlayerWeapons.sjson:60-66` 的真实 16 帧（267ms）引擎效果 `RushWeaponInvulnerable`（`NoUnitCollision=true`），经 Lane 0 上报 `E_ATK_FIRE("WeaponBlink")`（权威挂 `H-11` 对应效果，**不覆写客户端坐标**）。敌弹穿过席位 1 时，席位 1 本地判定 `dodgedByIFrame=true`（闪避公平率 100%）。
3. **海神击退中途重启重建（修正 Fable/Opus 动量反例）**：席位 2 释放海神击退命中精英怪 $k$，上报 `E_HIT` → 权威 0.5s 历史环缓冲校核通过 → 施加 `ApplyForce`/`ApplyUpwardForce` 并记录瞬时动量 `E-02.momentum = (vx, vy, vz, gripRemaining)` 与 `E-03` 血/黄甲/蓝盾、`E-05` 冰冻/虚弱、`E-06` 雷击累计、`XH-03` DOT 下次跳伤相位。若此时席位 1 销毁重启，注入 $\mathcal{S}_{\text{obs}}(1, t)$ 后，精英怪不仅出现在精确坐标，而且带有精确残余滑行/滞空动量与护甲/异常层数，零分叉。

### 案例 2：Charybdis / Chronos Boss 战——玩法计时器（9.0s）vs 纯视觉等待 & 跨竞技场全量事务
1. **玩法计时器不归零（修正 Opus F-03 / Fable F-07）**：`Content/Scripts/EncounterLogic.lua:2002, 2070` 在 `BossStageTransition` 中先设 Boss 无敌再 `wait(aiStage.WaitDuration or 2.0)`（如 `Content/Scripts/EnemyData_Charybdis.lua:315` `WaitDuration = 9.0`），随后恢复可受伤并选出下一招式（`:2056-2058`）。该 9.0s 是**玩法无敌窗**而非纯视觉演出，建模为显式计时器 DOF `(pendingTransition="BossStageEnd", τ_rem=9.0)` $\in X_h$ 随仿真时钟 $\Delta t$ 递减——无头端删光特效但保持精确 9.0s 逻辑无敌窗，既不破坏原版难度也与 144Hz 客户端模逻辑时间同构。
2. **Chronos P1→P2→P3 完整事务（修正 Astra F-15）**：依据 `Content/Scripts/PresentationBiomeI.lua:704-936`，权威端用纯原子事务替换该演出体，严格包含：① `E-08 currentPhase += 1`（`CameraClamps2/3` 由 `E-08` 直接派生，零冗余 `ArenaZone`）；② 清理召唤怪、弹体、**地面蓝瓶/饮品掉落**（`:811-820`）并切换活跃出生点组（`:821-825`）；③ 清 Boss Debuff 与英雄 `Inked`、回满 `H-13` 弹药；④ **按 `SeatNav` 强传全部英雄（递增 `H-02 tpEpoch`）、同时强传助战单位与各席魔宠 `H-19`（`:831-834`）**；⑤ P3 满足条件置 `M-10 InfiniteDeathDefiance=true`；⑥ 将原版 4.77s 纯视觉沙漏镜头等待剥离给第 3 层异步渲染。

### 案例 3：幽冥火炬早射 + 月神激光持续指向 + 银白之颅 LIFO/蓄力 + 混沌/蜘蛛甲实例重放
1. **火炬早射与战斧释放（Astra F-12 / Carbon F-08）**：本地 $P_p$ 捕获早射释放时机后发射 `E_ATK_RELEASE` + `E_ATK_FIRE(isPerfectCharge=true)`，权威核同步执行 `Content/Scripts/WeaponLogic.lua:2031-2039` 的强制清冷却/重设窗口与 `ResetFireSequence`（`:2044-2058`），彻底消灭按键依赖。
2. **月神激光源对称（Carbon F-08 / Astra F-12）**：`Content/Scripts/SpellLogic.lua:1952-1967` 原版 `ForceLaserFacing` 违宪查询 `UseMouse` 与 `GetCursorWorldLocation`。重构后无论人类键鼠、手柄还是 AI，统一通过 `E_HOLD("hex", true/false)` 控制 `LaserFireCancelable`（`Content/Scripts/EffectData.lua:38-50`）起止，通过 `E_AIM_TARGET(targetPoint, aimAngle)` 更新激光朝向，权威核零设备查询。
3. **黑衣 LIFO 栈与骷髅蓄力（Astra F-05）**：`Content/Scripts/WeaponLogic.lua:2633, 2379-2380` 按 LIFO 顺序消费锁定目标，因此 `H-16` 保存**有序目标栈 `targetStack`**（先锁 A 后锁 B 与先 B 后 A 严格可分）与连续 `chargeValue`（`:1643, 1697-1705`）。
4. **混沌/蜘蛛甲/星途完整重建（Carbon F-01/02）**：`H-10` 持久化词条随机浮点倍率 `RolledValues`、`OnExpire` 赫尔墨斯包裹、蜘蛛甲 `CurrentArmor` 与珀耳塞福涅 `Charge`；`H-14` 持久化完整 `SlottedSpell.Talents` 二维天赋图。任意时刻重启 100% 复现完全相同的伤害倍率与星途拓扑。

### 案例 4：Hub 购置扣费 + 混合种子 `OutcomeKey` + 命运之书钉选预言 + 故事重置分纪元合并
1. **Hub 演出内扣费抽离（Carbon F-09）**：坩埚施咒（`Content/Scripts/GhostAdminPresentation.lua:194`）、装饰购买（`Content/Scripts/CosmeticsPresentation.lua:49`）、魔宠皮肤（`Content/Scripts/FamiliarCostumePresentation.lua:121`）、点唱机（`Content/Scripts/MusicPlayerPresentation.lua:86`）的 `SpendResource` 全部从 `*Presentation` 抽离为第 2 层原子事务，删光视觉后钱包 `P-01` 仍精确扣款。
2. **混合种子播种预抽（Astra F-01）**：`Content/Scripts/GardenLogic.lua:97-112` 在播种 `SeedMystery` 时立即抽定 `OutcomeKey`（夜影或香蒲），`W-09` 显式持久化该 `OutcomeKey`，禁止恢复时重抽。
3. **命运之书钉选任务与规则读点（Carbon F-11 / Opus F-09）**：保留 `StoreItemPins` / `StoreItemPinsPurchased`（门控 `Content/Scripts/QuestData.lua:1122-1141` `QuestPurchasePinnedItems`）、`ScreensViewed`（65+ 处门控）、`CodexEntriesViewed`、`GardenLastSeedPlanted`、`MusicPlayerSongName` 于 $\mathcal{S}_{\text{rep}}$，任务与对白资格 100% 闭合。
4. **故事重置分纪元合并（Fable F-12 / Astra F-23）**：针对 `Content/Scripts/StoryResetLogic.lua:102-145` 与 `Content/Scripts/GhostAdminLogic.lua:492-499` 的非单调置 `nil`/移除操作，全部跨夜世界表引入 `StoryResetCount` 纪元号与可串行化替换事务，高纪元整体覆盖低纪元，彻底杜绝旧席副本让已重置建筑/任务复活。

### 案例 5：跨区 180 ms RTT / 3% 丢包 + 216 KB `hubStream` 并发下的 3-Lane 同步与战斗中途重建
1. **3-Lane 零阻塞**：某席重连触发 216 KB 持久化同步走 **Lane 2**（最低优先级 + $\le 2\text{ KB}$ 切片限速），战斗中的 `E_HIT`/`E_HURT`/Boss 阶段跃迁走 **Lane 0**（最高优 + 捎带重传，3% 丢包下 p99.9 额外延迟 $\le 2T_s = 67\text{ ms}$），高频位姿走 **Lane 1**（不可靠 Per-Peer ACKed baseline 增量，完全隔离于 Lane 0 字典，彻底消灭队列空洞断连 Bug 1A 与分片污染 Bug 1B）。
2. **战斗中途空客户端重建**：空客户端载入 `M-01/M-02/M-03` 正确镜像房与 `.pkg`，恢复 `H-04..H-19`、`E-01..E-09`（含黄甲/蓝盾/Debuff/雷击/动量）、主遭遇 + `ChallengeEncounter`、`O-01..O-04`（含商店/笼门/船舵/掩体碰撞态）与 `PR-01..PR-03`，第 3 层投影立即渲染出与未掉线客户端语义等价的战局，实测稳态下行 $\le 8\text{ KB/s}$。

---

# 第二部分：完整自由度总表、机械扫描全量索引、Lens/Leaf 契约与整改清单

## 第 5 节：全游戏独立自由度总表（三态正交分账 + 严格最小无冗余）

> **精确分账总览（彻底消除 Round-1 “95 维混算”硬伤）**：
> - **可复制游戏语义状态 $\mathcal{S}_{\text{rep}}$**：共 **87 个独立语义 DOF 组**（域 A 战斗核心 **38 项** + 域 B 构建成长 **26 项** + 域 C 剧情叙事 **17 项** + 域 D 空间动力学 **6 项**）——已删除非独立占位 `E-10`、合并去重 `SpellCharge`/`ExitDoorRooms`/`HealthBuffer`/`ArenaZone`/`M-05 倍率`、剥离纯表现字段（`P-06 RGBA/model`、`H-07.Icon`、`CustomTrayText`、`CauseOfDeathDisplay`）、剥离全部 `DBG-*`、并补齐 4 位审计员实证的全部遗漏 DOF；
> - **权威内部演进隐态 $X_h$**：**7 类（`XH-01..XH-07`）**，仅在权威冷启/确定性重放时必需，不逐帧发往客户端；
> - **多人协调协议状态 $\mathcal{S}_{\text{proto}}$**：**10 项（`MP-01..MP-10`）**，独立于单人语义闭包单列；
> - **静态知识库 $\mathcal{K}$ 与原 `DBG-*` 归位**：`DBG-01..06` 按数学角色分归 $\mathcal{K}_{\text{env}}$、$\mathcal{S}(0)/\Delta t$、$\mathcal{B}_{\text{net}}$ 与 $\mathcal{V}_{\text{diag}}$（见 5.4 节）。
> - **路径引用规范**：零售脚本一律写 `Content/Scripts/<File>.lua:<Line>` 或 `Content/Game/<Sub>/<File>.sjson:<Line>`；H2T 代码一律写仓库相对路径（`src/...`、`native/...`、`launcher/...`、`tools/...`），**零裸文件名**。
> - **写权缩写**：`AW` = Authority World、`AE` = Authority Enemy/Combat、`SL(p)` = Seat-Local Predictor $P_p$（权威按容差/可行域校验，拒绝时递增 `H-02 tpEpoch` 回弹）、`CB` = Consensus Barrier。

### 5.1 可复制语义状态 $\mathcal{S}_{\text{rep}}$（87 项，二维正交标注：`因果耦合 / 传输类 R0|R1`）

#### 5.1a 域 A：战斗核心 DOF（Combat Core — 38 项，全部 `Core-Semantic / Class R0`）

| ID | 属性 (`因果/传输`) | 状态变量与闭合强类型（零 `any`） | 真值源码出处 (`File:Line`) | 生命周期 | 写权 | 因果依赖、独立性见证与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|
| `E-01` | `Core / R0` | `enemy(k).identity`: `{entityKey: uint32, templateName: EnemyId\|NpcId, isNpc: bool, isBoss: bool, eliteAttributes: set<AttrId>, heraclesBounty: uint32, summonOwnerKey?: uint32}` | `Content/Scripts/RoomLogic.lua:3214`, `Content/Scripts/EncounterLogic.lua:2336`, `src/hack/actors.lua:251-270` | 单实体 | `AE` | 身份、精英词缀与赫拉克勒斯悬赏值（决定竞速归属）；动态 `ObjectId` 映射归 `XH-07` | 部分覆盖（缺 `eliteAttributes`/`heraclesBounty`/`summonOwnerKey`） |
| `E-03` | `Core / R0` | `enemy(k).vitals`: `{health: ℝ≥0, maxHealth: ℝ+, healthBuffer: ℝ≥0, maxHealthBuffer: ℝ≥0, hitShields: ℕ, alive: bool}` | `Content/Scripts/CombatLogic.lua:1498-1524, 1637-1682`, `src/hack/world_view.lua:1214-1218` | 单实体 | `AE` | 血、黄甲（免常规硬直）、蓝心受击盾（按次抵挡）与存活态；全精英/小怪均存在，绝不只属 Boss | 严重缺失（普通怪无 `arm`/`sh`） |
| `E-04` | `Core / R0` | `enemy(k).combatFlags`: `{invulnerableFlags: set<FlagId>, untargetableFlags: set<FlagId>, effectBlockFlags: set<EffectId>, charmed: bool, allowDodge: bool}` | `Content/Scripts/CombatLogic.lua:2095-2116`, `Content/Scripts/EffectLogic.lua:132-140`, `Content/Scripts/WeaponLogic.lua:1574`, `Content/Scripts/PowersLogic.lua:4108` | 单实体 | `AE` | 引用计数集合（防多来源误清空）、效果免疫表 `AddEffectBlock`、魅惑阵营与闪避允许位 | 严重缺失 |
| `E-05` | `Core / R0` | `enemy(k).activeEffects`: `map<EffectId, {stacks: ℕ+, remainingSec: ℝ≥0, modifier: ℝ, sourceKey?: uint32}>` | `Content/Scripts/CombatLogic.lua:4309-4547`, `Content/Scripts/EffectData.lua:1-291` | 单实体 | `AE` | 200 项状态效果（焦灼/冰冻/虚弱/连携/雷击/致盲/创伤/眩晕/变形等）；DOT 下次跳伤相位归 `XH-03` | 完全缺失 |
| `E-06` | `Core / R0` | `enemy(k).activeEchoes`: `map<EffectId, {accumulatedAmount: ℝ≥0}>` | `Content/Scripts/EffectLogic.lua:81-130` | 单实体 | `AE` | 宙斯雷击 Blitz 历史累计伤害（`Threshold` 由静态 `EffectData` 决定，仅累计量为独立 DOF） | 缺失 |
| `E-07` | `Core / R0` | `enemy(k).baseSpeedScale`: `ℝ+`（基础速度缩放，与 `E-05` 效果倍率分离） | `Content/Scripts/RoomLogic.lua:3348-3354`, `Content/Scripts/EnemyAILogic.lua:6523`, `Content/Scripts/EffectLogic.lua:1360` | 单实体 | `AE` | 独立基础移速/攻速缩放；实际当前倍率由 `baseSpeedScale` × `E-05` 效果确定性归约 | 缺失 |
| `E-08` | `Core / R0` | `enemy(k).bossStage`: `{aiStageActive: ℕ+, currentPhase: ℕ+, inTransition: bool, earlyExit: bool}` | `Content/Scripts/EnemyAILogic.lua:5601-5660`, `Content/Scripts/EnemyData_Chronos.lua:18, 344-540`, `Content/Scripts/PresentationBiomeI.lua:715` | Boss 实体 | `AE` | 多阶段 Boss 状态机；**Chronos 竞技场分区 `CameraClamps2/3` 由 `currentPhase` 确定性派生（`Content/Scripts/PresentationBiomeI.lua:835, 871`），不再重复建模 `ArenaZone`** | 仅血条部分覆盖 |
| `E-09` | `Core / R0` | `enemy(k).attackIntent`: `{weaponName: WeaponId, phase: "spawn"\|"charge"\|"fire"\|"recover", startedTick: ℕ, targetKey?: uint32, selectedMidPhaseWeapon?: WeaponId}?` | `Content/Scripts/EnemyAILogic.lua:3648-3855, 6317`, `Content/Scripts/EncounterLogic.lua:2056-2058` | 瞬态 | `AE` | 当前可见招式意图与已抽定的中段/过渡武器；深层 AI 连段链归 `XH-02` | 反推 `SetAnimation`（应改语义驱动） |
| `E-11` | `Core / R0` | `enemy(k).damageModifiers`: `{incoming: list<{name: string, mult: ℝ, additive: ℝ, weaponFilter?: string}>, outgoing: list<...>}` | `Content/Scripts/CombatLogic.lua:98-124, 5221`, `Content/Scripts/EnemyAILogic.lua:1004, 6543` | 单实体 | `AE` | 动态增减伤修饰器（31 处 `AddIncoming` / 344 处 `AddOutgoing`，如投弹镶嵌易伤与怪物闭眼/蓄力姿态） | 缺失 |
| `H-04` | `Core / R0` | `hero(p).healthState`: `{health: ℝ≥0, maxHealth: ℝ+, reserveHealthSources: map<SourceId, ℝ≥0>, reserveHealthExtra: ℝ≥0}` | `Content/Scripts/HeroData.lua:6-7`, `Content/Scripts/RunLogic.lua:4`, `Content/Scripts/DeathLoopLogic.lua:151-156` | 单夜 | `AW` | 单份真值（严禁在 `ents` 与 `hud` 双份发送）；死亡回 Hub 须显式清空保留源 | 冗余且缺保留源 |
| `H-05` | `Core / R0` | `hero(p).manaState`: `{mana: ℝ≥0, maxMana: ℝ+, reserveManaSources: map<SourceId, ℝ≥0>, manaDrainSources: map<SourceId, ℝ≥0>, manaRegenSources: map<SourceId, ℝ>}` | `Content/Scripts/HeroData.lua:8-9`, `Content/Scripts/RunLogic.lua:5-7`, `Content/Scripts/CombatLogic.lua:2136`, `Content/Scripts/WeaponLogic.lua:312` | 单夜 | `AW` | 蓝量、保留蓝量、持续耗蓝与回蓝源；死亡清空保留源 | 缺保留/耗蓝源 |
| `H-06` | `Core / R0` | `hero(p).armorAndShields`: `{healthBufferSources: map<SourceId, ℝ≥0>, tempHealthBufferSources: map<SourceId, ℝ≥0>, hitShields: ℕ}` | `Content/Scripts/CombatLogic.lua:1860`, `Content/Scripts/RoomLogic.lua:326, 344`, `Content/Scripts/CostumeLogic.lua:51-58` | 单夜/单房 | `AW` | **总护甲 `HealthBuffer` 恒等于来源映射之和（归入 $\mathcal{D}$ 不双记！）**；出房按临时来源清除；`hitShields` 按次抵挡 | 缺失 |
| `H-07` | `Core / R0` | `hero(p).lastStands`: `{stack: list<{name: string, healFraction: ℝ, healAmount: ℝ, manaFraction: ℝ, weaponName?: WeaponId, expiresKeepsake?: TraitId}>, maxLastStands: ℕ, lastStandsUsed: ℕ}` | `Content/Scripts/HeroData.lua:10, 18-23`, `Content/Scripts/RunLogic.lua:45-56`, `Content/Scripts/CombatLogic.lua:2274-2370` | 单夜 | `AW` | 保留栈序与每条规则参数；**纯视觉 `Icon` 已剔除至 $\mathcal{V}$**；复生顺序见第 7.1 节三分支互斥 Guard | 错误降维为整数 `ls` |
| `H-08` | `Core / R0` | `hero(p).lifeState`: `{status: "alive"\|"downed"\|"hub_dead", downMeta?: {runId: ℕ, gen: ℕ, lethal: bool, order: ℕ}}` | `Content/Scripts/DeathLoopLogic.lua:52, 151-156`, `Content/Scripts/HeroData.lua:116`, `src/hack/down.lua:5-25, 211-235` | 单夜/Hub | `AW` | 去除不可停留的瞬态 `dead_run`，精确保留 `alive`/`downed`（含 `down.lua` 元数据防离线席/迟到误判）/`hub_dead` 三值 | 错误降维为 `al: bool` |
| `H-11` | `Core / R0` | `hero(p).activeEffects`: `map<EffectId, {stacks: ℕ+, remainingSec: ℝ≥0, modifier: ℝ}>`（**含 `Content/Game/Weapons/PlayerWeapons.sjson:60-76` 真实冲刺 16 帧效果 `RushWeaponInvulnerable` / `RushWeaponImmuneToForce`**） | `Content/Scripts/CombatLogic.lua:4327-4330, 4446-4447`, `Content/Game/Weapons/PlayerWeapons.sjson:60-76`, `Content/Scripts/EffectData.lua:38-50` | 单房 | `AW`（`WeaponBlink` 由 `P_p` 同步触发） | 覆盖全部英雄 Buff/Debuff（含黑衣盾、激光取消锁 `LaserFireCancelable`、3600s 骷髅冲刺无敌、16 帧冲刺无敌）；彻底删除不存在的 `InvulnerableFlags.Blink` | 完全缺失 |
| `H-12` | `Core / R0` | `hero(p).protectionFlags`: `{invulnerableFlags: set<FlagId>, phasingFlags: set<FlagId>, immuneToForceFlags: set<FlagId>, uninterruptibleFlags: set<FlagId>, untargetableFlags: set<FlagId>, notStopsProjFlags: set<FlagId>, effectBlockFlags: set<EffectId>}` | `Content/Scripts/CombatLogic.lua:1962-2075`, `Content/Scripts/WeaponLogic.lua:1574`, `src/hack/down.lua:154-170` | 单房 | `AW` | 全部采用引用计数集合（多来源共存时删除其一绝不清空其他）；补齐 `effectBlockFlags` | 完全缺失 |
| `H-13` | `Core / R0` | `hero(p).ammo`: `map<WeaponId, {current: ℕ, max: ℕ, inFlight: ℕ}>` | `Content/Scripts/RunLogic.lua:12`, `Content/Scripts/AmmoLogic.lua:1-66`, `Content/Scripts/TraitData_Lob.lua:35-39` | 单房 | `AW` | 显式存储动态 `max`（锤子可改上限，非硬编码 4）与在途弹数 | 缺失 |
| `H-15` | `Core / R0` | `hero(p).polymorphAndDarkSide`: `{polymorphType?: PolymorphId, hostilePolymorph: bool, babyPolymorph: bool, darkSideFlags: set<FlagId>}` | `Content/Scripts/EffectLogic.lua:279, 435-506`, `Content/Scripts/CombatLogic.lua:1974-1997`, `Content/Scripts/PresentationBiomeN.lua:5-45` | 单房 | `AW` | 赫卡忒变羊、克洛诺斯幼年态、波吕斐摩斯抓取写 `HostilePolymorph`、暗面变身 | 缺失 |
| `H-17` | `Core / R0` | `hero(p).inputBlockReasons`: `{reasons: set<ReasonId>}`（3 个能力掩码 `move/attack/interactBlocked` 由 `reasons` + 静态分类表确定性归约，不冗余双存） | `Content/Scripts/InteractLogic.lua:1553`, `Content/Scripts/UILogic.lua:848`, `src/hack/input_route.lua:260-344` | 瞬态 | `AW` | 仅由真正玩法约束写入（抓取、倒地、房切加载屏障）；彻底解绑视觉演出名列表 | 与演出列表与拉扯耦合 |
| `H-18` | `Core / R0` | `hero(p).damageWindowQueue`: `list<{amount: ℝ+, expireAtSec: ℝ≥0, seq: ℕ}>`（**修正旧版单标量反例**；注：原版 `Content/Scripts/CombatLogic.lua:1903` 为全局单 upvalue，H2T 按席隔离） | `Content/Scripts/CombatLogic.lua:1903-1935`, `Content/Scripts/HeroData.lua:42-45`, `src/hack/seat_fields.lua:45` | 0.6 s 队列 | `AW` | **Astra F-02 / Fable F-01 纠偏**：同额历史伤因到期时刻不同导致是否触发 1.3s 无敌帧分叉，必须记录未到期扣款队列 | 权威仅单标量 upvalue |
| `H-20` | `Core / R0` | `hero(p).damageModifiers`: `{incoming: list<ModSpec>, outgoing: list<ModSpec>, crit: list<CritSpec>, lastStandTimeMul: ℝ+}` | `Content/Scripts/CombatLogic.lua:98-124, 2301`, `Content/Scripts/PowersLogic.lua:457, 1239`, `Content/Scripts/CombatPresentation.lua:834` | 单房/单夜 | `AW` | 动态增减伤/必暴修饰器（含死里逃生 1.3x 临时增伤、`LastStandTimeMultiplier = 4.5`） | 缺失 |
| `M-01` | `Core / R0` | `room.identity`: `{name: RoomId, roomSetName: string}`（协议实例号 `inst` 移至 `MP-02`） | `Content/Scripts/RunLogic.lua:596`, `Content/Scripts/SaveLogic.lua:89`, `src/hack/actors.lua:170` | 单房 | `AW` | 标识当前加载地图资产与房间集 | 已覆盖 |
| `M-02` | `Core / R0` | `room.flipped`: `bool`（依据 `Content/Scripts/RoomLogic.lua:4362-4369` 先按门向判定，余按 `FlipHorizontalChance` 抽取；回 Hub 置 `false`） | `Content/Scripts/RoomLogic.lua:166-175, 4362-4370`, `Content/Scripts/DeathLoopLogic.lua:245` | 单房 | `AW` | 必须在客户端 `LoadMap` 前注入以驱动 `SetConfigOption("FlipMapThings", flipped)` | **P0 严重缺失**（`src/hack/guest_gate.lua:1510` 硬编码 `false`） |
| `M-03` | `Core / R0` | `room.encounterTemplates`: `{mainEncounterName: EncounterId, challengeEncounterName?: EncounterId, spawnTemplates: set<EnemyId>}` | `Content/Scripts/RunLogic.lua:609-616`, `Content/Scripts/RoomLogic.lua:1070-1073, 1134-1144, 1593-1616` | 单房 | `AW` | 客户端 `StartRoom` 需据此运行 `EncounterSpecificDataOverwrites` 与 `LoadSpawnPackages` 预载敌怪 `.pkg` | **P0 缺失**（`src/hack/guest_gate.lua:1512` 伪名） |
| `M-04` | `Core / R0` | `room.encounters`: `{main: EncounterRuntime, challenge?: ChallengeRuntime}`，含双套独立生命周期：`inProgress`, `completed`, `spawnsComplete`, `spawnsSkipped`, `currentWave`, `waveCount`, `activeEnemyCap`, `elapsedSec`, `timeLimitSec`, `groupHealth/Max`, `useGroupHealthBar`, `chronosTransition`, `playerTookDamage: map<Seat, bool>`，及特殊遭遇字段：`challengeDecayValue`, `capturePointId`, `capturePointProgress(0..100)`, `playerKills`, `nemesisKills`, `playerMoneyObj`, `heraclesMoneyObj`, `devotionLootA/B`, `spurnedGodName`, `prometheusFireWaves/Hit`, `typhonHighDamagePhaseSkip`, `typhonHiding`, `obstaclesToRestore` | `Content/Scripts/EncounterLogic.lua:67-73, 2099-2114, 2283-2382, 2542-2680`, `Content/Scripts/CombatLogic.lua:1778-1790`, `Content/Scripts/InteractLogic.lua:212-275, 1411-1422`, `Content/Scripts/RoomLogic.lua:4992` | 单房 | `AW` | **闭环 Astra F-08 & Carbon F-04**：完整支持主遭遇 + 可选挑战遭遇并行生命周期及全部特殊遭遇胜负变量 | 极度残缺 |
| `M-05` | `Core / R0` | `room.scaleLockOnlineCount`: `ℕ+`（**`hpFactor`/`damageFactor` 由锁定人数 + 静态 `src/config.lua:1495-1499` 确定性派生，不再双存**） | `src/gameplay/enemy_scale.lua:7-15, 72-83`, `src/hack/enemy_scale.lua:5-15` | 单房遭遇锁 | `AW` | 开战瞬间锁定在线席数，全程不随掉线/重连浮动 | 已覆盖（权威） |
| `M-06` | `Core / R0` | `room.exitGate`: `{exitsUnlocked: bool, leaving: bool, heroStartPoint?: ObjId, unavailableDoors: set<ObjId>, forceSecretDoor: bool, lockExtraExits: bool, requiredObjects: set<ObjId>, blockSpawns: bool}`（**门预览元数据归 `O-04` 不双存**） | `Content/Scripts/RunLogic.lua:569, 575, 648-650`, `Content/Scripts/RoomLogic.lua:3081-3082, 3778-3871`, `Content/Scripts/RewardLogic.lua:411`, `Content/Scripts/DeathLoopLogic.lua:12` | 单房 | `AW` | **闭环 Astra F-08 & Fable F-02**：补齐必拾放行阻塞集 `RoomRequiredObjects` 与 `MapState.BlockSpawns` | 部分覆盖 |
| `M-07` | `Core / R0` | `room.timeScales`: `{gameplaySlows: map<SlowId, {amount: ℝ+, ignoreId?: uint32, expireAtSec?: ℝ}>, playerSlows: map<SlowId, ℝ+>, simSpeedChanges: map<SlowId, ℝ+>, ignoreUnits: set<uint32>}` | `Content/Scripts/CombatLogic.lua:4562-4626`, `Content/Scripts/EnemyAILogic.lua:10-12, 6403-6415`, `Content/Scripts/RoomLogic.lua:307, 418` | 单房/瞬态 | `AW` | 克洛诺斯时停、月神时缓与免疫单位分离 | 仅单标量 `tm` |
| `M-08` | `Core / R0` | `room.environment`: `{trapsEnabled: bool, oilPuddles: map<ObjId, "unlit"\|"burning"\|"extinguished">, usedSafeZones: set<ObjId>, coverStates: map<ObjId, bool>, activeSpawnGroup?: string, aggroedUnits: set<uint32>, tauntTargetIds: list<uint32>, roomSpeechRecord: map<CueId, ℕ>}`（**消灭 `map<Flag, any>` 与冗余 `ArenaZone`!**） | `Content/Scripts/RoomLogic.lua:327-353`, `Content/Scripts/EncounterLogic.lua:2505-2531`, `Content/Scripts/EnemyAILogic.lua:2813, 3059, 5548-5549`, `Content/Scripts/AudioLogic.lua:853-862` | 单房 | `AW` | 闭合枚举全部房间环境与战斗隐含共享态（动态掩体 `ToggleCover`、`AggroedUnits`、`TauntTargetIds`、`CurrentRoom.SpeechRecord`） | 缺失 |
| `M-10` | `Core / R0` | `room.seatCombatCounters(p)`: `{bloodDropCount: ℕ, bloodDropBonus: ℝ, timedBuffStartTimes: map<TraitId, ℝ>, usedBlockDeath: bool, exCastCount: ℕ, sprintShields: ℕ, bossShieldTriggers: ℕ, torchFireIndex: ℕ, daggerCharges: ℕ, leapCritCharges: ℕ, drinkCritCharges: ℕ, sandwichCount: ℕ, raiseDeadCount: ℕ, nextPoseidonManaActiveTime: ℝ, frenzyHits: ℕ, clearCastPrimed: bool, lastExMove?: WeaponId, consecutiveMissileHits: ℕ, consecutiveMoonBeamHits: ℕ}` + 房共享 `infiniteDeathDefiance: bool` | `Content/Scripts/RoomLogic.lua:332-344`, `Content/Scripts/PowersLogic.lua:1129, 4135`, `Content/Scripts/SpellLogic.lua:781, 2266`, `Content/Scripts/PresentationBiomeI.lua:876`, `src/hack/seat_fields.lua:62-235` | 单房×席位 | `AW` | **闭环 Carbon F-05 & Fable F-02**：彻底具名核心战斗计数，完整 180 项 `seat_fields.lua` 全量归属表见第 5.6 节 | 权威隔离，协议缺下发 |
| `M-11` | `Core / R0` | `room.shopsAndRoutes`: `{worldStore?: {options: list<StoreSlot>, indexesPurchased: set<ℕ>, firstPurchaseUsed: bool}, surfaceShop?: {options: list<SurfaceSlot>, firstSpeedUpUsed: bool}, sellOptionsBySeat: map<Seat, list<{traitName: TraitId, sellValue: ℕ}>>, cageRewards: map<ObjId, RewardSpec>, shipWheels: map<ObjId, {rewardType: string, roomName: RoomId, used: bool}>, spentRerolls: map<ObjId, ℕ>}` | `Content/Scripts/StoreLogic.lua:14-278, 331-356, 758`, `Content/Scripts/SurfaceShopLogic.lua:23-137, 355-474`, `Content/Scripts/SellTraitLogic.lua:14-98`, `Content/Scripts/InteractLogic.lua:1373-1478`, `Content/Scripts/SaveLogic.lua:128` | 单房 | `AW` | **闭环 Carbon F-03 & Fable F-02**：卡戎井、地表赫尔墨斯神龛（二段购买+加速）、净化池、原野笼门与 `Content/Scripts/SaveLogic.lua:128` 船舵全覆盖 | 缺失 |
| `M-12` | `Core / R0` | `room.globalCooldownsAndFirstHits`: `{globalCooldowns: map<CooldownId, {expireAtSec: ℝ}>, summonFirstHitUsed: set<uint32>}` | `Content/Scripts/CombatLogic.lua:439-441, 1498-1503`, `Content/Scripts/EnemyData_Prometheus.lua:228`, `Content/Scripts/UtilityLogic.lua:813-827` | 单房 | `AE` | **闭环 Astra F-03**：每召唤物实例首击 500 加伤与 12s 闪避等玩法全局冷却 | 缺失 |
| `O-01` | `Core / R0` | `obj(k).identity`: `{entityKey: uint32, isStaticMapObj: bool, mapObjectId?: ℕ+, templateName: string, kind: "door"\|"loot"\|"pickup"\|"breakable"\|"shopItem"\|"fountain"\|"harvest"\|"challengeSwitch"\|"ammoPack"\|"cover"\|"hubFacility"}` | `Content/Scripts/RunLogic.lua:2289`, `Content/Scripts/RoomLogic.lua:316-325`, `src/hack/world_view.lua:1065-1093` | 单房 | `AW` | 区分原生地图静态 ID 与动态生成物生命周期 | 仅 4 类 |
| `O-03` | `Core / R0` | `obj(k).lifecycleState`: 判别联合（按 `kind` 闭合）：`door={locked\|unlocked\|used}`, `breakable={intact\|broken}`, `cover={raised\|lowered}`, `loot/pickup/shop/harvest={present\|available\|used\|taken}` | `Content/Scripts/RoomLogic.lua:757, 3778`, `Content/Scripts/InteractLogic.lua:979`, `Content/Scripts/EncounterLogic.lua:2512-2525` | 单房 | `AW` | 消除 `src/protocol/messages.lua:269`（5 值）与 `src/protocol/bin_wire.lua:51-54`（8 值）冲突及同物互斥二义性 | 枚举冲突 |
| `O-04` | `Core / R0` | `obj(k).metadata`: 判别联合：`door={nextRoomName, rewardType, lootName?, isSecret, cost?}` / `reward={godName?, lootType, costRes?, costAmt?, shareBySeat: map<Seat, "available"\|"claimed"\|"consumed">}` / `ammoPack={ownerSeat}` | `Content/Scripts/RoomLogic.lua:749-812`, `Content/Scripts/RewardLogic.lua:187`, `src/gameplay/shares.lua:1-60` | 单房 | `AW` | 唯一门牌/商品/份额真值源（已从 `M-06` 去重） | 严重缺失 |
| `PR-01` | `Core / R0` | `proj(k).identity`: `{projKey: uint32, projectileName: ProjId, ownerKey?: uint32, team: "hero"\|"enemy"\|"trap", ownerSeat?: Seat}` | `Content/Scripts/CombatLogic.lua:3692-3716`, `Content/Scripts/WeaponSets.lua:229-475`, `src/hack/world_view.lua:656-755` | 弹体存活 | `AW` | 敌弹、陷阱弹与玩家持续场弹体归属 | 缺显式 `team` |
| `PR-02` | `Core / R0(spawn)+R1(track)` | `proj(k).spawnParams`: `{x, y, z, angle, speed, range, scaleMul, blastRadiusMul, speedMul, targetKey?, fireFromTarget: bool, spawnTick: ℕ}` | `src/hack/world_view.lua:662-722`, `Content/Game/Projectiles/*.sjson` | 弹体存活 | `AW` | 规则弹体**仅在生成/转向/销毁时通过 Lane 0 发送参数（0 持续带宽）**，追踪弹附 `targetKey` | 每帧重发（浪费 9 KB/s） |
| `PR-03` | `Core / R0` | `proj(k).semanticState`: `{armed: bool, attachedToKey?: uint32, orbitPhaseRad?: ℝ}`（已命中单位记忆归 `XH-04`） | `Content/Scripts/CombatLogic.lua:3287-3307`, `Content/Scripts/WeaponLogic.lua:316-322` | 弹体存活 | `AW` | 区分普通/已武装 Ω 法阵及附着轨道弹体 | 缺失 |

#### 5.1b 域 B：构建与成长 DOF（Build & Progression — 26 项，全部 `Core-Semantic / Class R0`）

| ID | 属性 (`因果/传输`) | 状态变量与闭合强类型 | 真值源码出处 (`File:Line`) | 生命周期 | 写权 | 因果依赖、独立性见证与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|
| `H-09` | `Core / R0` | `hero(p).activeWeapons`: `{basePrimary: WeaponId, aspect?: AspectId, activeSet: set<WeaponId>, temporaryOverride?: set<WeaponId>}` | `Content/Scripts/HeroData.lua:4, 161-166`, `Content/Scripts/RunLogic.lua:14-24`, `Content/Scripts/SpellLogic.lua:1440`, `Content/Scripts/FlashbackPresentation.lua:697-700` | 单夜 | `AW` | 区分基础配装武器与暗面/变羊/闪回临时武器覆写 | 仅同步 `PrimaryWeapon` |
| `H-10` | `Core / R0` | `hero(p).traits`: `list<{name: TraitId, rarity?: RarityId, stackNum: ℕ+, remainingUses?: ℕ, uses?: ℕ, currentRoom: ℕ, currentTime: ℝ≥0, roomCooldown?: ℕ, timeCooldown?: ℝ, activatedThisBiome: bool, hidden: bool, rolledRarityMultiplier?: ℝ, rolledPropertyValues?: map<string, ℝ>, onExpire?: ExpirePayload, currentArmor?: ℝ≥0, charge?: ℝ≥0, shrineManaReserve?: ℝ≥0, chamberThresholds?: map<string, ℕ>}>` | `Content/Scripts/HeroData.lua:11`, `Content/Scripts/TraitLogic.lua:158-161, 174, 205-252`, `Content/Scripts/SurfaceShopLogic.lua:478-495`, `Content/Scripts/CostumeLogic.lua:26, 90, 160-165`, `Content/Scripts/PowersLogic.lua:5289-5324`, `Content/Scripts/ShrineLogic.lua:850` | 单夜 | `AW` | **闭环 Carbon F-01 & Astra F-07**：完整保存混沌随机浮点倍率、赫尔墨斯快递 `OnExpire`、蜘蛛甲 `CurrentArmor`、珀耳塞福涅 `Charge`、誓约封蓝；**剥离 `CustomTrayText` 至 $\mathcal{V}$** | `src/gameplay/seat_config.lua:64-75` 仅发 `{n,r,l}` |
| `H-14` | `Core / R0` | `hero(p).spellSystem`: `{slottedSpell?: {name: SpellId, traitName: TraitId, hasDuoTalent: bool, talentGraph: list<list<{name: TalentId, rarity: RarityId, gridX: ℤ, gridY: ℤ, linkTo: list<string>, invested: bool}>>}, spellCharge: ℝ≥0, spellInProgress: bool, spellMultiuseCount: ℕ, generatedSpells: set<SpellId>}` | `Content/Scripts/RunLogic.lua:431, 493`, `Content/Scripts/SpellLogic.lua:335, 389, 770`, `Content/Scripts/TalentScreenLogic.lua:46-70, 118, 138-250` | 单夜 | `AW` | **闭环 Carbon F-02 & Astra F-06**：完整建模随机星途二维 DAG；**`SpellCharge` 唯一归属此处，已从 `R-06` 去重** | 缺失 |
| `H-19` | `Core / R0` | `hero(p).familiarRuntime`: `{familiarId?: FamiliarId, entityKey?: uint32, active: bool, cooldownRemSec: ℝ≥0, targetKey?: uint32, usesRemaining?: ℕ}` | `Content/Scripts/FamiliarLogic.lua:1-60`, `Content/Scripts/FamiliarData.lua:1-8`, `Content/Scripts/PresentationBiomeI.lua:831-834` | 单房 | `AW` | 5 只魔宠在场运行时（消灭模糊“冷却状态”）；Chronos 转阶段单独随席强传 | 缺席位归属与冷却 |
| `P-01` | `Core / R0` | `seat(p).economy`: `{resources: map<PersonalResId, ℕ>, lifetimeGained: map<PersonalResId, ℕ>, lifetimeSpent: map<PersonalResId, ℕ>, escrow: map<PersonalResId, ℕ>, moneySpentCharon: ℕ, mailboxStatus: map<ObjId, OrderState>, mailboxSales: map<ItemId, ℕ>, marketSales: map<ItemId, ℕ>, storeItemPins: set<ItemId>, storeItemPinsPurchased: set<ItemId>}` | `Content/Scripts/RunLogic.lua:202, 228-235`, `Content/Scripts/ResourceLogic.lua:728-736`, `Content/Scripts/QuestData.lua:1122-1141`, `src/gameplay/seat_state.lua:126-140` | 席位持久 | `AW` | **闭环 Carbon F-11**：保留 `StoreItemPins`/`StoreItemPinsPurchased`（门控 `QuestPurchasePinnedItems` 命运预言！） | 已覆盖（权威） |
| `P-02` | `Core / R0` | `seat(p).weapons`: `{primaryWeapon: WeaponId, aspectByWeapon: map<WeaponId, AspectId>, weaponsUnlocked: set<WeaponId>, weaponsTouched: set<WeaponId>, weaponUnlocks: map<WeaponId, ℕ>}` | `Content/Scripts/RunLogic.lua:144-145, 250, 483`, `src/gameplay/seat_state.lua:142-146` | 席位持久 | `SL(p)→AW` | 6 主武器与 24 形态永久解锁与当前装备 | 已覆盖 |
| `P-03` | `Core / R0` | `seat(p).keepsakes`: `{equippedKeepsake?: TraitId, keepsakeChambers: map<TraitId, ℕ>, saveFirstKeepsake?: TraitId}` | `Content/Scripts/RunLogic.lua:226, 481`, `src/gameplay/seat_state.lua:148-150` | 席位持久 | `SL(p)→AW` | 本席信物装备与升星房数进度 | 已覆盖 |
| `P-04` | `Core / R0` | `seat(p).arcana`: `{metaUpgradeState: map<CardId, {unlocked: bool, equipped: bool, level: ℕ}>, currentLayout: ℕ, prevLayout: ℕ, savedLayouts: list<set<CardId>>, limitLevel: ℕ}` | `Content/Scripts/RunLogic.lua:225, 319, 484`, `src/gameplay/seat_state.lua:158-164` | 席位持久 | `SL(p)→AW` | 阿卡纳卡组、激活态、等级与悟性上限；4 个 `MetaUpgrade*Cache` 归 $\mathcal{D}$ | 已覆盖 |
| `P-05` | `Core / R0` | `seat(p).familiars`: `{equippedFamiliar?: FamiliarId, upgrades: map<FamiliarId, ℕ>, costumes: map<FamiliarId, CostumeId>, status: map<FamiliarId, FamiliarStatus>, uses: map<FamiliarId, ℕ>, resourceSpawnChance: map<FamiliarId, ℝ>}` | `Content/Scripts/RunLogic.lua:146, 148, 482`, `Content/Scripts/FamiliarData.lua:1-8`, `src/gameplay/seat_state.lua:152-157` | 席位持久 | `SL(p)→AW` | 全 5 只魔宠装备、升级与加成状态 | 已覆盖 |
| `P-06` | `Core / R0` | `seat(p).badgeRank`: `ℕ`（**纯视觉 `Appearance(costume, rgba, model)` 已剔除出 Tier-1 语义闭包，移入第 3 层本地外观偏好 $\mathcal{V}$！**） | `Content/Scripts/BadgeLogic.lua:1-60`, `src/gameplay/seat_state.lua:165` | 席位持久 | `AW` | **闭环 Astra F-06 & Carbon F-06**：仅保留有游戏逻辑消费者的徽章等级 `BadgeRank` | 已覆盖 |
| `P-09` | `Core / R0` | `seat(p).storedGameState`: `{primaryWeapon, aspectByWeapon, equippedKeepsake, equippedFamiliar, metaUpgradeState}?` | `Content/Scripts/SaveLogic.lua:4`, `Content/Scripts/BountyLogic.lua:513-522` | 席位试炼期 | `AW` | 混沌试炼前个人 5 键配装备份 | **缺失**（`src/hack/h2t_save.lua` 未分片存） |
| `P-10` | `Core / R0` | `seat(p).lastPickedTraitName`: `TraitId?` | `Content/Scripts/UpgradeChoiceLogic.lua:940-1071`, `src/gameplay/seat_state.lua:167` | 席位持久 | `AW` | 影响特定神明对白资格 | 已覆盖 |
| `R-01` | `Core / R0` | `run.modeAndOutcome`: `{runId: ℕ, activeBounty?: BountyId, isDreamRun: bool, dreamCleared: bool, cleared: bool, bountyCleared: bool, playedTrueEnding: bool, usedStoryReset: bool, victoryMessage?: string, endingRoomName?: RoomId, killedByName?: string, easyModeLevel: ℕ, pendingSpellDrop: bool}` | `Content/Scripts/RunLogic.lua:447, 457, 496`, `Content/Scripts/SurfaceShopLogic.lua:492`, `Content/Scripts/BountyPresentation.lua:131`, `Content/Scripts/PresentationBiomeI.lua:2465` | 单夜 | `AW` | 单夜规则模式、通关/试炼/真结局标志与待发月神掉落 | 部分覆盖 |
| `R-02` | `Core / R0` | `run.topologyHistory`: `{roomHistory: list<RoomSummary>, roomsEntered: map<RoomId, ℕ>, roomCreations: map<RoomId, ℕ>, biomesReached: set<BiomeId>, biomeVisitOrder: list<BiomeId>, enteredBiomes: set<BiomeId>, closedDoors: map<RoomId, set<ObjId>>, blockedEncounters: set<EncounterId>, blacklist: set<string>, dreamBiomePool: list<BiomeId>, numSubRoomsSpawned: ℕ}` | `Content/Scripts/RunLogic.lua:393-425, 2218-2219`, `Content/Scripts/RoomLogic.lua:4373-4374` | 单夜 | `AW` | 注意 `closedDoors` 为 `room -> door` 二层索引（`Content/Scripts/RunLogic.lua:2218-2219`）；`RunDepthCache` 归 $\mathcal{D}$ | 已覆盖（权威） |
| `R-03` | `Core / R0` | `run.rewardPools`: `{rewardStores: map<StoreName, list<RewardSpec>>, rewardPriorities: map<string, ℝ>, lootTypeHistory: map<LootId, ℕ>, lootBiomeRecord: map<LootId, ℕ>, bonusUnusedWeapon?: WeaponId, bannedEliteAttributes: set<AttrId>, forceNextEncounter?: EncounterId, chosenGods: list<LootId>, maxClockworkNonGoalRewards: ℕ}` | `Content/Scripts/RunLogic.lua:377-502`, `Content/Scripts/RewardLogic.lua:267-279` | 单夜 | `AW` | 含已选双神与发条房非目标上限等单夜掉落状态 | 已覆盖（权威） |
| `R-04` | `Core / R0` | `run.shrineAndTimers`: `{shrineUpgrades: map<ShrineId, ℕ>, shrineDisabled: bool, tempMetaUpgrades: set<CardId>, activeBiomeTimer: bool, biomeTime: ℝ≥0, biomeTotalTimes: map<BiomeId, ℝ≥0>, biomeGameplayTimes: map<BiomeId, ℝ≥0>, totalTime: ℝ≥0, gameplayTime: ℝ≥0, biomeTimeKeepsake: ℝ≥0, blockTimerFlags: set<FlagId>}` | `Content/Scripts/RunLogic.lua:354-391, 488`, `Content/Scripts/BountyPresentation.lua:147`, `Content/Scripts/DreamRunPresentation.lua:276` | 单夜 | `AW` | 单夜誓约、限时时钟与暂停原因集（注意时钟有暂停，非纯墙钟） | 已覆盖（权威） |
| `R-05` | `Core / R0` | `run.worldRunStats`: `{encounterDepth: ℕ, erisCurseStartingDepth?: ℕ, enemyKills: map<EnemyId, ℕ>, encounterClearStats: map<EncounterId, ℕ>, spawnRecord: map<string, ℕ>, useRecord: map<string, ℕ>, biomeUseRecord: map<string, ℕ>, activationRecord: map<string, ℕ>, consumableRecord: map<string, ℕ>, triggerRecord: map<string, ℕ>, wellShopPurchases: ℕ, surfaceShopPurchases: ℕ, shadeMercsCollected: ℕ, biomeStateChangeCount: ℕ, poseidonDoubleRewardCount: ℕ, remainingClockworkGoals: ℕ, biomeHarvestPointsSeen: map<string, ℕ>, toolElementsSpawned: map<string, ℕ>, biomeBoonSkipCount: ℕ, worldUpgradesAdded: set<UpgradeId>, fishCaught: map<FishId, ℕ>, fishingStats: {succ, manual, fam, fail}}` | `Content/Scripts/RunLogic.lua:332-427`, `Content/Scripts/ShrineLogic.lua:788-826`, `Content/Scripts/HarvestLogic.lua:1060, 1192`, `Content/Scripts/EventPresentation.lua:3198`, `src/gameplay/seat_state.lua:428-489` | 单夜 | `AW` | **闭环 Carbon F-05**：补齐 `ErisCurseStartingDepth`（源自由度，缺失将导致厄里斯灾厄血伤倍率分叉！）与单夜钓鱼统计 | 缺 `ErisCurseStartingDepth` |
| `R-06` | `Core / R0` | `run.seatProgress(p)`: `{numRerolls: ℕ, numTalentPoints: ℕ, pickedTraits: set<TraitId>, bannedTraits: set<TraitId>, expiredKeepsakes: set<TraitId>, blockedKeepsakes: set<TraitId>, surfacePenaltyDmg: ℝ≥0, totalDamageTaken: ℝ≥0, lifestealUses: ℕ, hasMoneyShield: bool, ddDamageBoonEligible: bool, badgePurchased: bool, relationshipsAdvanced: set<NpcId>, runPersonalNarrative: {textLines, hubTextLines, choices, speech, gifts, resGained, resSpent}}`（**已去重 `SpellCharge`→`H-14`**） | `Content/Scripts/RunLogic.lua:344-431`, `Content/Scripts/GiftPresentation.lua:9`, `Content/Scripts/DeathLoopLogic.lua:136-156`, `src/hack/seat_fields.lua:47-56`, `src/gameplay/seat_state.lua:391-420` | 单夜×席位 | `AW` | 死亡时重置 `numRerolls`/`numTalentPoints`；协议需补下发 `numRerolls`/`numTalentPoints` | 协议未下发骰子/天赋点 |
| `W-01` | `Core / R0` | `world.upgrades`: `{epoch: ℕ (StoryResetCount), active: set<UpgradeId>, added: set<UpgradeId>, revealed: set<UpgradeId>, viewed: set<UpgradeId>}` | `Content/Scripts/RunLogic.lua:276-279`, `Content/Scripts/GhostAdminLogic.lua:492-499`, `Content/Scripts/StoryResetLogic.lua:102-108` | 世界持久 | `AW`（`CB`） | **闭环 Fable F-12 & Astra F-23**：支持 `GhostAdmin` 替换移除与 `StoryReset` 清空，采用**分纪元串行事务**而非伪单调 `once` | 缺纪元与删除事务 |
| `W-02` | `Core / R0` | `world.cauldron`: `{cookStatus: map<ObjId, {itemName: UpgradeId, timeRemainingTicks: ℕ}>, lastPurchase?: UpgradeId, witchcraftCount: ℕ}` | `Content/Scripts/RunLogic.lua:201`, `Content/Scripts/GhostAdminLogic.lua:677`, `Content/Scripts/HubPresentation.lua:3997-3998` | 世界持久 | `AW` | 剩余格数由离散 `CookTimeTick` 递减（非连续墙钟）；补齐 `CauldronWitchcraftPresentation` 写点 | 已覆盖 |
| `W-03` | `Core / R0` | `world.sharedResources`: `{resources: map<WorldResId, ℕ>, lifetimeGained: map<WorldResId, ℕ>, lifetimeSpent: map<WorldResId, ℕ>, escrow: map<WorldResId, ℕ>}` | `Content/Scripts/RunLogic.lua:228-231`, `Content/Scripts/PresentationBiomeI.lua:1156`, `Content/Scripts/PresentationBiomeQ.lua:2400-2422` | 世界持久 | `AW` | 剧情唯一钥匙/世界材料（与 `P-01` 键空间严格互斥） | 已覆盖 |
| `W-04` | `Core / R0` | `world.toolsAndFamiliarsUnlocked`: `{toolsUnlocked: set<ToolId>, familiarsUnlocked: set<FamiliarId>}` | `Content/Scripts/RunLogic.lua:145, 147`, `Content/Scripts/WeaponShopLogic.lua:515`, `Content/Scripts/FamiliarPresentation.lua:112` | 世界持久 | `AW` | 工具与 5 魔宠世界解锁（含 `FamiliarRecruitPresentation` 写点） | 已覆盖 |
| `W-07` | `Core / R0` | `world.shrinesAndBounties`: `{shrineUpgrades: map<ShrineId, ℕ>, activeShrineBounty?: BountyId, storedActiveShrineBounty?: BountyId, bountiesCompleted: set<BountyId>, shrineBountiesCompleted: set<BountyId>, packagedStats: map<BountyId, {clears, attempts, bestTime}>, streaks: {pkgCur, pkgBest, rndCur, rndBest}, lastRndWeapon?: WeaponId, lastRndKeepsake?: TraitId}` | `Content/Scripts/RunLogic.lua:150, 265-272`, `Content/Scripts/ShrineLogic.lua:372`, `Content/Scripts/BountyLogic.lua:507-565` | 世界持久 | `AW`（祭坛租约） | 誓约热力与混沌试炼永久记录；`SpentShrinePointsCache` 归 $\mathcal{D}$ | 已覆盖 |
| `W-09` | `Core / R0` | `world.gardenAndLitter`: `{gardenPlots: map<ObjId, {seedName: SeedId, outcomeKey: ResourceId, ticksRemaining: ℕ, readyForHarvest: bool}>, activeLitter: map<ObjId, {name: string, locationId: ObjId}>, lastSeedPlanted?: SeedId}` | `Content/Scripts/RunLogic.lua:200, 203`, `Content/Scripts/GardenLogic.lua:42-48, 97-112`, `Content/Scripts/HeroData.lua:740`, `Content/Scripts/DeathLoopLogic.lua:635` | 世界持久 | `AW` | **闭环 Astra F-01 & Carbon F-11**：显式持久化 `SeedMystery` 播种即抽定的 **`outcomeKey`**（禁止恢复重抽）与被 `Content/Scripts/HeroData.lua:740` 读取的 `lastSeedPlanted` | 缺 `outcomeKey` 显式建模 |
| `W-14` | `Core / R0` | `world.storedGameState`: `{shrineUpgrades: map<ShrineId, ℕ>, activeShrineBounty?: BountyId}?` | `Content/Scripts/SaveLogic.lua:4`, `Content/Scripts/BountyLogic.lua:513-522` | 世界试炼期 | `AW` | 混沌试炼世界誓约备份（与 `P-09` 配对） | **缺失** |
| `W-17` | `Core / R0` | `world.specialFlags`: `{typhonTremorPresented: bool, introducedEagle: bool, skyEntranceIntroduced: bool, skyEntranceInputSuccess: bool, easyModeHadMaxPresentation: bool}` | `Content/Scripts/PresentationBiomeQ.lua:746-785`, `Content/Scripts/PresentationBiomeP.lua:848-868`, `Content/Scripts/RoomPresentation.lua:1755-1799, 3307-3460`, `src/gameplay/seat_state.lua:237-240` | 世界持久 | `AW` | **闭环 Carbon F-06**：原 `seat_state.lua` 中未具名的 5 个一次性世界门控标志全部显式入表 | 权威在 `seat_state` 但规格漏名 |

#### 5.1c 域 C：剧情与叙事 DOF（Story & Narrative — 17 项，全部 `Core-Semantic / Class R0`）

| ID | 属性 (`因果/传输`) | 状态变量与闭合强类型 | 真值源码出处 (`File:Line`) | 生命周期 | 写权 | 因果依赖、独立性见证与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|
| `W-05` | `Core / R0` | `world.mainlineDialogue`: `{epoch: ℕ (StoryResetCount), textLinesRecord: set<LineId>, choiceRecord: map<LineId, ChoiceId>}` | `Content/Scripts/RunLogic.lua:184, 187`, `Content/Scripts/NarrativeLogic.lua:356`, `Content/Scripts/StoryResetLogic.lua:122-125` | 世界持久 | `AW`（`CB`） | **修正 Carbon F-19 笔误**：私聊句归 **`P-08`**（非 `P-09`）；采用 `StoryResetCount` 分纪元合并 | 已覆盖（缺纪元） |
| `W-06` | `Core / R0` | `world.storyProgress`: `{gamePhase: ℕ, gamePhaseRunsRemaining: ℕ, fatedStatus: string, storyResetCount: ℕ, reachedTrueEnding: bool, typhonDefeatedWithStormStop: bool, typhonFakeDeathCount: ℕ, flags: set<FlagId>}` | `Content/Scripts/RunLogic.lua:211, 306-309, 479`, `Content/Scripts/DeathLoopLogic.lua:141-148`, `Content/Scripts/StoryResetLogic.lua:138-139` | 世界持久 | `AW` | 全脚本核实 `GameState.Flags` 零置 `false/nil` 写点；月相计数归零后循环重置 | 已覆盖 |
| `W-08` | `Core / R0` | `world.quests`: `{epoch: ℕ, status: map<QuestId, "Unlocked"\|"Complete"\|"CashedOut">, completed: set<QuestId>, viewed: set<QuestId>, updated: set<QuestId>}` | `Content/Scripts/RunLogic.lua:261-264`, `Content/Scripts/QuestLogLogic.lua:222, 616, 623-627`, `Content/Scripts/StoryResetLogic.lua:110-115` | 世界持久 | `AW` | **闭环 Astra F-07**：补全原版 3 值枚举 `"Complete"`（`Content/Scripts/QuestLogLogic.lua:626`）与故事重置回退 `"Unlocked"` | 缺 `"Complete"` 与纪元 |
| `W-10` | `Core / R0` | `world.runHistoryAndRecords`: `{runHistory: list<RunRecord>, weaponHistory: map<WeaponId, ℕ>, lastUnderworldRecord?, lastSurfaceRecord?, lastDreamBiome?, lastDreamCleared: bool, lastKilledByName?: string, causeOfDeath?: string, consecutiveClears: ℕ, consecutiveClearsRecord: ℕ, timesCleared: ℕ, timesClearedWeapon: map<WeaponId, ℕ>, weaponRecordClearTime: map<WeaponId, ℝ>, weaponRecordShrinePoints: map<WeaponId, ℕ>, recordClearedShrineThreshold: map<string, ℕ>, recordLastClearedShrineReward: map<string, string>, clearedWithMaps: {weapons, aspects, keepsakes, traits, metaUpgrades, familiars, fullRunKeepsakes, dreamWeapons}}`（**剥离 `CauseOfDeathDisplay` 至 $\mathcal{V}$**） | `Content/Scripts/RunLogic.lua:143, 149, 256-260, 290-291`, `Content/Scripts/SaveLogic.lua:17-67, 142-205` | 世界持久 | `AW` | 注意 `RunHistory` 随局数裁剪，仅未受裁剪影响的缓存归 $\mathcal{D}$；**`GameState.RoomsEntered` 因裁剪与重置不可派生，已移回 `W-11`！** | 已覆盖 |
| `W-11` | `Core / R0` | `world.cumulativeGates`: 明确具名被 `GameStateRequirements` 读取的全部世界累计表：`roomsEntered`（**从 $\mathcal{D}$ 移回！**`Content/Scripts/RoomLogic.lua:1087`, `Content/Scripts/StoryResetLogic.lua:140`）、`enemyKills`、`enemyEliteAttributeKills`、`totalRequiredEnemyKills`、`weaponKills`、`spawnRecord`、`weaponsFiredRecord`、`projectileRecord`、`damage*Record(5表)`、`healthRecord`、`actualHealthRecord`、`lastBossHealthBarRecord`、`lastBossDifficultyRecord`、`useRecord`、`lootPickups`、`traitsTaken/Seen/Sold/Uses`、`lifetimeTraitStats`、`lifetimeWeaponStats`、`fishCaught`、`exorcisedNames`、采集/钓鱼/驱魔成败计数（17 键，全量名见 5.6 节）、`biomeVisits`、`biomeMapRecord`、`biomeStateRecord`、`nextBiomeStateName`、`nemesisTake*Record`、`nemesisBetWinnings`、`npcShopItemStolenRecord`、`erisCurseRewardTaken`、`nightmaresOccurred`、`surfaceShopPurchases`、`polymorphRecord`、`triggerRecord`、`spellSummons`、`fieldsRewardFindersActivated`、`olympianFinalBattleAssists`、`lastRemembranceCompletedRunCount`、`frogPetRunCount`、`unlockedMusicPlayerSongs`、`musicPlayerSongName`（被 `Content/Scripts/AudioData.lua:6904` 7 处读取！**`MusicPlayerPlaylist` 零读点已剔除至 $\mathcal{V}$**） | `Content/Scripts/RunLogic.lua:152-299`, `Content/Scripts/RoomLogic.lua:1087`, `Content/Scripts/AudioData.lua:6904`, `src/gameplay/seat_state.lua:242-362` | 世界持久 | `AW` | **闭环 Fable F-12 & Astra F-06**：移回 `RoomsEntered`、保留被读 `MusicPlayerSongName`、剔除未读 `MusicPlayerPlaylist`，253 键明细全列于 5.6 节 | 已覆盖（权威） |
| `W-12` | `Core / R0` | `world.metaAndSaveRevision`: `{easyModeLevel: ℕ, nextRunSeed?: int32, locationName: string, totalTime: ℝ≥0, gameplayTime: ℝ≥0, illegalConvMod: bool, saveRevision: ℕ, revisionFirstSave: ℕ}`（**闭环 Carbon F-18**：纳入 `Content/Scripts/SaveLogic.lua:12-13` 顶层 `Revision` / `RevisionFirstSave`；旧 `Patched*` 迁移位在零兼容下仅作初始版本基准，不占动态演化 DOF） | `Content/Scripts/SaveLogic.lua:12-13`, `Content/Scripts/RunLogic.lua:141-142, 301`, `Content/Scripts/DeathLoopLogic.lua:59-64` | 世界持久 | `AW` | 顶层存档版本元数据与世界总时长 | 缺 `RevisionFirstSave` |
| `W-15` | `Core / R0` | `world.codexStatus`: `{enabled: bool, unlockedEntries: map<ChapterId, map<EntryId, set<ℕ>>>}`（**闭合强类型，消灭 `map<...>`**；`SelectedChapterName`/`SelectedEntryNames` 纯光标归 $\mathcal{V}$） | `Content/Scripts/SaveLogic.lua:9`, `Content/Scripts/CodexLogic.lua:9-40` | 世界持久 | `AW` | 拆分启用位与条目解锁位 | **缺失**（`src/hack/h2t_save.lua` 未存） |
| `W-16` | `Core / R0` | `world.narrativeQueues`: `{playedRandomRunIntroData, playedRunOutros, remainingRunOutros, playedGhostEavesdroppers, remainingGhostEavesdroppers, playedRunClearMessages, remainingRunClearMessages, playedQuestInterstitials, returnedRandomEligibleSourceNames}` | `Content/Scripts/RunLogic.lua:212-221`, `Content/Scripts/EventPresentation.lua:3856` | 世界持久 | `AW` | 控制去重与资格抽取（含 `PostEpiloguePresentation` 写点） | 已覆盖 |
| `P-07` | `Core / R0` | `seat(p).npcAffinity`: `{giftRecord: map<NpcId, ℕ>, giftTextLinesOrder: map<NpcId, list<LineId>>, giftResourceRecord: map<NpcId, map<ResId, ℕ>>, specialInteractRecord: map<NpcId, ℕ>, npcInteractions: map<NpcId, ℕ>}` | `Content/Scripts/RunLogic.lua:155-197`, `Content/Scripts/GiftLogic.lua:171-216`, `src/gameplay/seat_state.lua:169-182` | 席位持久 | `SL(p)/AW` | 保留送礼顺序与计数；主线礼同步写全席 | 已覆盖 |
| `P-08` | `Core / R0` | `seat(p).privateNarrative`: `{textLinesRecord: set<LineId>, choiceRecord: map<LineId, ChoiceId>, speechRecord: map<CueId, ℕ>, speechRecordContexts: map<CtxId, set<CueId>>, playedRandomLines: set<CueId>, lastPlayedRandomLines: set<CueId>, playedRandomTextLines: set<LineId>}` | `Content/Scripts/RunLogic.lua:180-193, 274`, `Content/Scripts/AudioLogic.lua:853-873`, `src/gameplay/seat_state.lua:174-180` | 席位持久 | `SL(p)→AW` | 每席私聊与确定性语音记录（音频脱耦见第 7.2 节） | 已覆盖 |
| `P-11` | `Core / R0` | `seat(p).ruleReadUiMilestones`: `{screensViewed: set<ScreenId>, codexEntriesViewed: set<EntryId>}` | `Content/Scripts/UILogic.lua:603`, `Content/Scripts/DeathLoopData.lua:306, 2910`, `Content/Scripts/CodexData.lua:1707, 1731`, `Content/Scripts/EnemyData_Scylla.lua:1919`, `Content/Scripts/NPCData_Circe.lua:1149` | 席位持久 | `SL(p)→AW` | **闭环 Carbon F-11 & Opus F-09 & Astra F-22**：机械实扫证实 `ScreensViewed` 有 **65 处**、`CodexEntriesViewed` 有 **4 处**被 `GameStateRequirements` 读取门控剧情/图鉴，绝不可误删！ | 在 `seat_state` 但旧 `Q7` 误剔除 |
| `M-09` | `Core / R0` | `hub.context`: `{currentHubRoom?: HubMapId, previousDeathAreaRoom?: HubMapId, inFlashback: bool, inDreamSequence: bool, hubEntryReason: "death"\|"flashback_end"\|"room_switch"\|"resume"}` | `Content/Scripts/SaveLogic.lua:8`（仅 `CurrentHubRoom`）, `Content/Scripts/DeathLoopLogic.lua:268-397`, `Content/Scripts/FlashbackPresentation.lua:817` | 跨 Hub 房 | `AW` | **闭环 Carbon F-18 & Astra L202**：修正 `Content/Scripts/SaveLogic.lua:8` 仅存 `CurrentHubRoom`；显式加入 `hubEntryReason`（因为 `Content/Scripts/FlashbackPresentation.lua:817` 亦置 `CurrentHubRoom=nil`，不能仅靠 `nil` 区分刚死亡与闪回结束！） | 缺 `hubEntryReason` |
| `R-07` | `Core / R0` | `seat(p).hubLocalMemory`: `{mapStates: map<HubMapId, ObjStateMap>, nextHeroStartPoint?: ObjId, nextHeroEndPoint?: ObjId, storedHeroLocation?: {x,y}, storedHeroAngle?: deg}` | `Content/Scripts/RunLogic.lua:333`, `Content/Scripts/DeathLoopLogic.lua:293-294`, `src/gameplay/seat_state.lua:411-420` | 单夜×席位 | `SL(p)` | 仅 Hub 内换区重返时保留已交互/破坏本地态与瞬态进出点 | 已覆盖 |
| `W-13` | `Core / R0` | `world.clockAndNextSeeds`: `{nextSeeds: map<ℕ+, int32>, worldTime: ℝ≥0, worldTimeUnmodified: ℝ≥0}`（**注意**：当前流已抽指针归权威隐态 `XH-01`，不再声称仅 `NextSeeds` 可重启房内 PRNG！） | `Content/Scripts/SaveLogic.lua:10-11, 14`, `Content/Scripts/RandomLogic.lua:48-97` | 世界持久 | `AW` | 决定下次 `LoadMap` 的 `RandomInit()` 播种与单调逻辑时钟基准 | `src/hack/h2t_save.lua:103-106` 仅存 `NextSeeds[1]` |
| `W-18` | `Core / R0` | `world.runTransientFlags`: `{timePassageOccurred: bool, cauldronWitchcraftOccurred: bool, nightmareOccurred: bool, blockDoraSpawn: bool, erisExitedHub: bool, icarusExitedHub: bool, spawnedChronosForTaunt: bool, hadBoughtLootConv: bool, hadDuoConv: bool, inDreamState: bool, familyPortraitHidden: bool, numGhostGroupsActive: ℕ, useExorcisedGhostsPreRun: bool, ghostFollowersSpawned: bool, blockDeathAreaTransitions: bool}` | `Content/Scripts/HubPresentation.lua:1269-5454`, `Content/Scripts/EventPresentation.lua:1312-1386`, `Content/Scripts/PresentationBiomeI.lua:1061-1137`, `Content/Scripts/RoomPresentation.lua:1622, 2556`, `Content/Scripts/FlashbackPresentation.lua:214-356` | 单夜 | `AW` | **闭环机械实扫 82 个写状态演出函数**：全部在 `*Presentation.lua` 内改写的单夜剧情/Hub 事件布尔标志显式闭合入表 | 散落于 `CurrentRun` |
| `W-19` | `Core / R0` | `world.creditsPermanentUnlocks`: `{sunMoonStatuesUnlocked: bool}`（及片尾触发 `EndCreditsExitTimer` 永久解锁与最终 `Kill(hero)` 事务标记） | `Content/Scripts/PresentationBiomeI.lua:2447-2475` | 世界持久 | `AW` | **闭环 Astra F-15**：片尾计时器除置 `ReachedTrueEnding` 外，还写 `PlayedTrueEnding`、解锁日月雕塑永久购买资格并触发英雄死亡链 | 缺失 |
| `P-12` | `Core / R0` | `seat(p).hubMetaEvents`: `{screenViewRecord: map<ScreenId, ℕ>, resourceAssertIgnored: bool}` | `src/gameplay/seat_state.lua:132, 417` | 席位持久/单夜 | `SL(p)→AW` | 补齐 `seat_state.lua` 剩余已具名个人规则记录位 | 在 `seat_state` 但规格漏名 |

#### 5.1d 域 D：空间动力学与运动学 DOF（Spatial & Kinematic — 6 项，二维标注显式拆分 R0/R1）

> **Round-1 重大纠偏（闭环 Astra F-05/09、Opus F-02/05、Carbon F-07、Fable F-08）**：
> 1. **修正瞬时动量 DOF**：对于受击退/击飞/滑行外力作用的实体，瞬时速度与残余摩擦 `(vx, vy, vz, gripRemaining)` 是独立物理自由度（不可由单一当前坐标推出，且 `Content/Scripts/EnemyAILogic.lua:4220-4225` 用 `GetVelocity` 做真实弹道外推！）；仅纯自驱静态移动帧可省略冗余速度；
> 2. **拆清传输类**：连续 `(x, y, z, angle, vx, vy, vz)` 属 **Class R1（有界失真高频连续流）**，而强传代数 `H-02 tpEpoch`、离散蓄力阶段、连续蓄力时长与 **LIFO 有序锁敌栈 `targetStack`** 属 **Class R0（离散零失真可靠态）**，不再误放进可丢弃通道！

| ID | 属性 (`因果/传输`) | 状态变量与闭合强类型 | 真值源码出处 (`File:Line`) | 生命周期 | 写权 | 因果依赖、独立性见证与同步语义 | 当前 H2T 状态 |
|---|---|---|---|---|---|---|---|
| `H-01` | `Aux-Spatial / R1` | `hero(p).kinematics`: `{x: ℝ, y: ℝ, z: ℝ, angle: [0, 360), vx: ℝ, vy: ℝ, vz: ℝ, gripRemainingSec: ℝ≥0}` | `Content/Game/Units/PlayerUnits.sjson:26`, `Content/Scripts/CombatLogic.lua:3283`, `Content/Scripts/EnemyAILogic.lua:4220-4225` | 房间实时 | `SL(p)`（权威校验；拒绝时递增 `H-02` 回弹！） | 客户端主位运动，零常规拉扯；权威用于远端可见与容差校核；空间阈值谓词由拥有端判定 | 缺 `z`/动量且与拉扯耦合 |
| `H-02` | `Core / R0` | `hero(p).tpEpoch`: `{epoch: ℕ, targetPose?: (x, y, z, angle), reason: "spawn"\|"phase"\|"revive"\|"backstab"\|"reject_rebound"}` | `Content/Scripts/PresentationBiomeI.lua:826, 862`, `Content/Scripts/WeaponLogic.lua:436-465`, `src/hack/world_view.lua:212-292` | 单房单调 | `AW` | **唯一强传与越界拒绝纠偏信道**（含双刃 `WeaponDagger5` 背刺落点唯一写权与被拒 `E_POSE` 强制回弹） | 雏形（混在拉扯内） |
| `H-03` | `Core / R0(mode)` | `hero(p).locomotionMode`: `{mode: "idle"\|"move"\|"dash"\|"sprint"\|"air"\|"channel", sprintStartTime?: ℝ≥0, holdChannels: set<HoldChannel>}`（**已移除重复的 `dashInvulnUntil`，冲刺 16 帧无敌唯一归 `H-11`！**） | `Content/Scripts/WeaponLogic.lua:88-350`, `Content/Scripts/PowersLogic.lua:1537-1677` | 帧级瞬态 | `SL(p)→AW` | 离散运动模式与语义持续按住通道集合（`cast/sprint/hex/block/use/exorcism`） | 缺失 |
| `H-16` | `Core / R0` | `hero(p).weaponChargeState`: `{chargeByWeapon: map<WeaponId, {stage: ℕ, chargeValue: ℝ≥0}>, missileTargetStack: list<uint32>, perfectWindow?: {startSec: ℝ, endSec: ℝ}}` | `Content/Scripts/RoomLogic.lua:343`, `Content/Scripts/WeaponLogic.lua:1643, 1697-1705, 2013-2041, 2379-2380, 2633` | 帧级瞬态 | `SL(p)→AW` | **闭环 Astra F-05**：`missileTargetStack` 为 **LIFO 有序栈**（非集合），且保留骷髅持续效果乘数所需的连续 `chargeValue` | 仅 `act.ph="charge"` |
| `E-02` | `Aux-Spatial / R1` | `enemy(k).kinematics`: `{x: ℝ, y: ℝ, z: ℝ, angle: [0, 360), vx: ℝ, vy: ℝ, vz: ℝ, gripRemainingSec: ℝ≥0, tpEpoch: ℕ}` | `Content/Scripts/EnemyAILogic.lua:1203, 2129, 2962, 5231`, `Content/Scripts/CombatLogic.lua:2622-2623` | 单实体实时 | `AE` | **闭环 Opus F-02 & Astra F-09**：显式纳入受击退/击飞瞬时动量 `(vx, vy, vz, gripRemaining)`，击退中途重启零分叉；`tpEpoch` 消除跨瞬移插值 | 缺 `z` 与动量 |
| `O-02` | `Aux-Spatial / R1` | `obj(k).kinematics`: `{x: ℝ, y: ℝ, z: ℝ, vz: ℝ, tpEpoch: ℕ}` | `Content/Scripts/CombatLogic.lua:4299`, `src/hack/world_view.lua:1071-1073` | 单房 | `AW` | 含高抛掉落物垂直速度 `vz`（`Content/Scripts/CombatLogic.lua:4299`） | 缺 `z`/`vz` |

---

### 5.2 权威内部演进隐态 $X_h$（7 类，仅权威确定性冷启/检查点必需，不逐帧发往客户端）

| ID | 权威隐态名称与结构 | 真值源码出处 (`File:Line`) | 为何必须独立于 $\mathcal{S}_{\text{rep}}$（反例证明） | 同步与检查点策略 |
|---|---|---|---|---|
| `XH-01` | **全部玩法 PRNG 流状态与读游标**：`rngStreams: map<rngId, {seed: int32, drawCount: ℕ}>` + H2T 仇恨私有 Park-Miller 流 `aggroRng: {x: uint32, draws: ℕ, lastAttackerByEnemy: map<uint32, Seat>}` | `Content/Scripts/RandomLogic.lua:11-17, 50-102`, `src/gameplay/aggro.lua:17-36` | `RandomInt` 不更新 `NextSeeds`；两个 $\mathcal{S}_{\text{rep}}$ 全同但 `drawCount` 差 1 的权威态，下一次暴击/掉落/仇恨立刻分叉 | 房入口存档只需 `NextSeeds`；房内任意帧冷启检查点必须序列化 `drawCount` 与 `aggroRng` |
| `XH-02` | **敌方 AI 内部链式状态**：`enemyAiInternal(k): {chainedWeapon?, activeWeaponCombo?, comboIndex: ℕ, hitsTaken: ℕ, orbiting: bool, rushing: bool, moveTarget?, aiCooldowns: map<WeaponId, ℝ>}` | `Content/Scripts/EnemyAILogic.lua:2032-2182, 3059` | 同位置同招式的怪物因 `ChainedWeapon` / `ActiveWeaponComboIndex` 不同，下一拍连招完全分叉 | 封闭在权威；房内冷启检查点序列化 |
| `XH-03` | **确定性玩法计时器与 DOT 跳伤相位队列**：`pendingTimers: list<{timerId: ℕ, kind: "boss_stage_wait"\|"last_stand_window"\|"dot_tick"\|"spawn_wave"\|"decay_tick"\|"audio_cue_done", clockDomain: "gameplay"\|"unmodified", targetKey?: uint32, remainingSec: ℝ≥0, payload: TimerPayload}>` | `Content/Scripts/EffectData.lua:291`, `Content/Scripts/EffectLogic.lua:1064-1100`, `Content/Scripts/EncounterLogic.lua:2070`, `Content/Scripts/EnemyData_Charybdis.lua:315`, `Content/Scripts/CombatLogic.lua:2293-2336` | 同叠层同剩余总时长但 DOT 下次跳伤相位不同，下一拍伤害不同；Charybdis 9.0s Boss 无敌窗与 `CheckLastStand` 1.46s 窗是玩法计时器，必须保留而非归零！ | 权威单调推进；彻底替代原版黑盒协程 `wait()` |
| `XH-04` | **弹体按 volley/wave/unit 的已命中记忆集**：`projHitMemory(k): map<VolleyKey, set<uint32>>` | `Content/Scripts/WeaponLogic.lua:2948-2975` | 穿透/多段弹体记录已命中过的单位防重复判定 | 封闭在权威 |
| `XH-05` | **权威端 0.5 s 敌人位姿与存活历史环缓冲**：`enemyHistoryRing: ring[15]<{tick, enemies: map<uint32, {x,y,z,alive,tpEpoch}>}>` | 第 3.3 节 `E_HIT` 宽容校核契约 | 仅用于公网 $W_{\max}=250\text{ ms}$ 射击方命中校核，内存 $< 15\text{ KB}$ | 权威运行期环形缓冲，不落盘 |
| `XH-06` | **C++ 条件触发器订阅池与动态属性覆写表**：`activeTriggers`（`NotifyWithinDistance` / `NotifyOnWeaponCharge`）与 `dynamicEngineProps`（非 Trait 派生的 `SetUnit/Thing/WeaponProperty` 运行时覆写） | `Content/Scripts/EncounterLogic.lua:2568-2626`, `Content/Scripts/WeaponLogic.lua:1157-1594`, 第 6.1 节 `C-10/C-11` | 占点圈与动态掩体依赖活跃空间监听与 C++ 内存属性 | 权威与 Leaf-2 契约对齐 |
| `XH-07` | **动态 `ObjectId ↔ EntityKey` 双射分配表与重入栈深度** | `src/hack/actors.lua:251`, 第 6.1 节 `C-12` | 引擎分配的本地 `ObjectId` 在跨端/重启时非确定，需显式双射表稳定绑定逻辑键 `EntityKey` | 各端局部双射表 |

---

### 5.3 多人协调协议状态 $\mathcal{S}_{\text{proto}}$（10 项，独立于单人语义闭包单列）

| ID | 协议状态变量（已剔除派生 `digest` 与纯视觉 `cue`/`msgKey`） | 源码出处 (`File:Line`) | 生命周期 | 写权 | 协议契约与防重放语义 |
|---|---|---|---|---|---|
| `MP-01` | `mp.roster`: `list<{seat, online: bool, presence: "ok"\|"suspect"\|"offline", connGen: ℕ}>` + `queuedSeats`（显示名归 $\mathcal{V}$） | `src/protocol/session.lua:1`, `src/protocol/presence.lua:1`, `src/authority/server.lua:260-308` | Session | `AW` | 唯一状态机；`suspect`（>250ms 无位姿）暂停怪物仇恨防站桩挨打 |
| `MP-02` | `mp.roomBarrier`: `{roomInst: ℕ+, phase: "waiting"\|"running", readySeats: set<Seat>, deadlineSec: ℝ}` | `src/authority/room_sync.lua:1`, `src/hack/room_sync_hook.lua:1` | 单房进场 | `CB` | 明确超时、掉线与迟到就绪的同拍次序；`roomInst` 归协议层不计入单人语义 |
| `MP-03` | `mp.exitVote`: `{voteId: ℕ, roomInst: ℕ+, doorId: ObjId, initiator: Seat, votes: map<Seat, bool>, deadlineSec: ℝ, result: "open"\|"approved"\|"rejected"}` | `src/authority/exit_vote.lua:1`, `src/protocol/messages.lua:326-329` | 单次投票 | `CB` | 绑定 `roomInst` 与 `voteId` 防重连重复提交 |
| `MP-04` | `mp.sharedDialogue`: `{dlgId: ℕ, lineId: LineId, nodeIdx: ℕ, choiceVotes: map<Seat, ℕ>, gatherReady: set<Seat>, deadlineSec: ℝ}` | `src/authority/dialogue.lua:1`, `src/protocol/messages.lua:495-533` | 单次主线对话 | `CB` | 说话人/文案/立绘由 `lineId+nodeIdx` + $\mathcal{K}$ 在第 3 层派生 |
| `MP-05` | `mp.cutsceneConsensus`: `{cutId: ℕ, kind: string, subscribedSeats: set<Seat>, states: map<Seat, "watching"\|"done"\|"skipped">, deadlineSec: ℝ}` | `src/authority/cutscene.lua:1`, `src/protocol/messages.lua:298-317` | 可选观影共识 | `CB` | **仅按显式协议订阅集运行**（不偷看客户端是否无头）；无订阅时瞬时通过，且不篡改玩法计时器 `XH-03` |
| `MP-06` | `mp.runClearAndStoryScene`: `{clearId?: ℕ, closedSeats: set<Seat>, deadlineSec: ℝ, flashbackSeat?: Seat, creditsPhase?: string}` | `src/authority/run_clear.lua:1`, `src/hack/flashback.lua:1`, `src/hack/credits.lua:1` | 单次结算 | `CB` | 结算文案 `msgKey` 移出至 $\mathcal{V}$ |
| `MP-07` | `mp.seatOffers(p)`: `{opportunityToken: string, kind: "boon"\|"spell"\|"talent"\|"shop", options: list<OfferSpec>, grantedTokens: set<string>}` | `src/gameplay/boon.lua:1`, `src/gameplay/shares.lua:1`, `src/protocol/messages.lua:347-350` | 单次选单 | `AW` | 幂等令牌集防重放；补齐月神初选与星途投资 |
| `MP-08` | `mp.hubSync`: `{mode: "local"\|"sync", stateVersion: ℕ, mapLoadGen: ℕ}`（**已移除派生 `digest` 与重复 `hubPresence` 坐标**） | `src/authority/hub_stream.lua:1`, `src/hack/hub_mode.lua:1`, `src/client/hub_local.lua:1` | Hub 期 | `AW` | D068 本地自由模式版本协调；同伴坐标复用 `H-01` |
| `MP-09` | `mp.hubTransactions`: `{shrineLease?: {holder: Seat, expiresAt: ℝ}, worldBuy?: {buyId: ℕ, item: UpgradeId, confirms: set<Seat>, deadline: ℝ}, hubDepart?: {kind: "escape"\|"dream", doorId: ObjId, ready: set<Seat>}}` | `src/hack/hub_claim.lua:1`, `src/hack/world_purchase.lua:1`, `src/hack/hub_mode.lua:1` | Hub 互斥事务 | `CB` | 三类独立可串行化事务；补齐 `room.buy` 协议白名单 |
| `MP-10` | `mp.wireBaselines(p)`: `{serverTick: ℕ+, ackedBaselineTick: ℕ, lane0Seq: ℕ, lane2ChunkOffset: ℕ}` | `src/authority/server.lua:756`, 第 3.4 节 | 每连接 | `AW` | Per-Peer ACKed 基线与 3-Lane 序列状态，彻底替代旧全局共享字典 |

---

### 5.4 原 `DBG-*` 精确数学归位表（移出 $\mathcal{S}_{\text{Markov}}$，消灭伪正交矛盾）

| 原标识 | 真实内容与源码位置 (`File:Line`) | 精确数学归位 | 生产隔离不变式 |
|---|---|---|---|
| 原 `DBG-01` | 运行模式、`headlessUpdatePump`、`authorityPresentation`（`src/config.lua:1331, 1341, 1352`）；`headlessAudioStub`（`:1347`） | 运行宿主配置 $\mathcal{K}_{\text{env}}$；**`headlessAudioStub` 升格为第 2 层规范音频脱耦语义（第 7.2 节），不再是 debug 开关！** | 同一 $(\mathcal{S}_{\text{Markov}}(0), \mathcal{B})$ 下切换宿主运行模式不改变 $T$ 输出 |
| 原 `DBG-02` | 确定性测试种子覆写与离线单步步长（注：撤回旧版对 `src/config.lua:1429-1431` 的误引，该 3 项实为 `hubStream` token bucket 步长钳位 `src/config.lua:503-526`） | 初值构造器 $\mathcal{S}_{\text{Markov}}(0)$ 与时间边界生成器 $\Delta t \in \mathcal{B}(t)$ | 它们本身即方程的初值与步长输入 |
| 原 `DBG-03` | 房间存档直入 / 测试检查点夹具（`src/hack/h2t_save.lua:19-26, 45-58`，`Part.pathAllowed` 硬禁止写入真实 `Saved Games`） | 初值装载器 $\mathcal{S}_{\text{Markov}}(0)$ | 装载完成后的状态进入 $\mathcal{S}_{\text{Markov}}(0)$，装载器本身非运行态 DOF |
| 原 `DBG-04/05` | `Fallback.global()` 遥测桶（`src/gameplay/mp_api.lua:39-90`）、环形日志与只读 HTTP 状态面板（`src/config.lua:459, 1325-1331, 1424, 1440`） | **第 3 层只读诊断投影 $\mathcal{V}_{\text{diag}} = f_{\text{diag}}(\mathcal{S}, \Delta\mathcal{S})$** | 删去不影响任何 $T$ 转移，彻底消除对最小性的冲突 |
| 原 `DBG-06` | 测试用断线/丢包/乱序故障注入 | **外部传输信道扰动算子 $\mathcal{B}_{\text{net}}$** | 强断连经真实传输层改变 `MP-01`，不再与“生产隔离”自相矛盾 |

---

### 5.5 机械校验版「场景—活跃 DOF 矩阵」（4 档分级，全量吸收 4 模型源码反例）

彻底废除手写“整个域冻结”的错误断言，按零售脚本实际可达写点划分为 4 档：**高频逐帧活跃** / **低频事件活跃** / **实体空集** / **不可达冻结**：

| 场景 | 高频逐帧活跃（每拍变化） | 低频事件活跃（由明确业务事件写入，附源码调用链） | 实体空集 / 不可达冻结（附不可达条件） |
|---|---|---|---|
| **1. 三岔路口 Hub（`Hub_Main`）** | `H-01`（移动可见）、`W-12.totalTime`、`W-13.worldTime` | **构建/经济**：`W-01/02/03/04/09`, `P-01/03/05/06/11`（施咒/花园多种/购装饰扣费 `Content/Scripts/GhostAdminPresentation.lua:194`）；<br>**剧情/送礼**：`W-05/06/08/15/16/18`, `P-07/08`, `H-12`（送礼短时无敌 `Content/Scripts/GiftLogic.lua:175-179`）；<br>**协议**：`MP-01/04/08/09` | 战斗敌人 `E-*`（非 NPC）、`M-04/05/07` 战斗遭遇与 `PR-*` 敌弹为空集 |
| **2. 备战区（`Hub_PreRun`）** | `H-01`、`W-12.totalTime`、`W-13`、攻击训练假人时的 `PR-*`/`E-03`/`H-05`/`H-13` | **闭环 4 模型反例**：训练假人 `NPC_Skelly_01` 可受击/击杀（`Content/Scripts/DeathLoopLogic.lua:611-620`, `Content/Scripts/NPCData_Skelly.lua:32`, `Content/Scripts/CombatLogic.lua:4180-4183`）；解锁武器/形态/阿卡纳/魔宠扣 **`P-01`**、写 `P-02..05/W-07/W-14/P-09` 并触发存档（`Content/Scripts/DeathLoopLogic.lua:736-745`, `Content/Scripts/ShrineLogic.lua:372`）；与柏勒修斯/朵拉/涅墨西斯对话写 `W-05/06/P-07/08`；`MP-08/09` | Boss 阶段 `E-08`、单夜房遭遇 `M-04/05` 为空集 |
| **3. 普通战斗房（`Combat`）** | `H-01/03/16`, `E-02/03/05/06/09`, `H-04/05/06/11/12/13/18`, `PR-01..03`, `R-04`（计时）, `W-12`（总时）, `W-13`, `XH-01..05` | **闭环 4 模型反例（绝非冻结！）**：每次击杀写 `W-11 EnemyKills/WeaponKills`（`Content/Scripts/CombatLogic.lua:2908-2909, 3905`）与 `R-05`；清房检查写 `W-08 QuestStatus`（`Content/Scripts/RoomLogic.lua:2920`, `Content/Scripts/QuestLogLogic.lua:623-627`）；战斗喊话写 `P-08`/`M-08.roomSpeechRecord`（`Content/Scripts/AudioLogic.lua:853-863`）；破甲删丝绸礼服 `H-10`（`Content/Scripts/CostumeLogic.lua:184`）、限时诅咒递减 `H-10`（`Content/Scripts/RunLogic.lua:2625-2676`）、暗面换 `H-09`（`Content/Scripts/SpellLogic.lua:1440`）、耗蓝充能 `H-14`（`Content/Scripts/SpellLogic.lua:228`）、捡钱/金盾改 `P-01`、助战遭遇改 `W-05/P-08`、死里逃生耗 `H-07`/`R-06`；`MP-02/03` | 仅 Hub 设施 `W-02/09`（坩埚/花园交互）与 `M-09`（Hub 房名）在战斗房内不可达冻结 |
| **4. Boss 战与转阶段（`Boss / Phase`）** | 同场景 3 + `E-08`、`M-07`（Chronos 时停）、`XH-03`（如 Charybdis 9.0s 无敌计时器） | 同场景 3 + Boss 阶段事务（`H-02`/`E-02` 跨竞技场强传、清掉落、传魔宠 `H-19`、`M-10 InfiniteDeathDefiance`）、提丰假死/助战写 `W-06`/`W-11`（`Content/Scripts/PresentationBiomeQ.lua:291-442, 1748`）、击杀写 `R-01`/`W-10`/`W-11` | Hub 设施交互 `W-02/09` 不可达冻结 |
| **5. 祝福 / 商店 / 采集（`Boon / Shop / Harvest`）** | `H-01`、`W-12`、`W-13` | `H-10`/`H-14`/`P-01`/`P-10`/`W-03`/`W-08`/`W-11`/`R-03`/`R-05`/`R-06`/`O-03`/`O-04`/`M-11`/`MP-07`；钓鱼回血写 `H-04` 与 `R-05.fishCaught`/`W-11`（`Content/Scripts/HarvestLogic.lua:1060, 1192`, `Content/Scripts/HarvestPresentation.lua:947-1090`）；注意商店内卡戎仍为在场 `E-01`（`isNpc=true`）！ | 敌对战斗怪与敌弹为空集（当且仅当清房或非战斗商店房） |
| **6. 共享与私聊对话（`Dialogue`）** | `W-12.totalTime`、`W-13` | 共享主线写 `MP-04`/`W-05`/`W-06`/`W-01`/`W-08`；私聊/送礼写 `P-07`/`P-08`/`P-01`/`P-03`/`H-10`/`H-12`（送礼短时无敌） | 仅在对话锁定席位期间该席战斗输入冻结；私聊时**其他席位绝不自动冻结** |
| **7. 死亡回归与血池复活（`Death & Respawn`）** | 离散原子跃迁（非连续导数零） | `H-08: alive/downed → hub_dead`、`H-04/05 → 满`（**清空保留血蓝与护甲** `Content/Scripts/DeathLoopLogic.lua:136-156`）、`R-06` 重置骰子/天赋点、`P-01 Money/RunResource → 0`、`W-06` 月相递减/循环、`W-10 RunHistory` 追加、`W-11 NightmaresOccurred`、`M-02 → false`、`M-09: currentHubRoom=nil, hubEntryReason="death" → "Hub_Main"`、`H-17 → ∅`、`MP-08 mode="local"` | 房内所有 `E-*/PR-*/O-*` 在原子切换时清空销毁 |
| **8. 闪回、记忆与真结局（`Flashback & Ending`）** | 闪回可控步 `H-01`、`W-12`、`W-13` | `M-09(InFlashback/hubEntryReason="flashback_end")`、闪回临时替换武器 `H-09`（`Content/Scripts/FlashbackPresentation.lua:697-700`）、`W-05`/`W-06`/`W-16`/`R-01`/`MP-06`；**片尾 `EndCreditsExitTimer`（`Content/Scripts/PresentationBiomeI.lua:2465-2472`）同步写 `R-01 PlayedTrueEnding`、`W-06 ReachedTrueEnding`、`W-19` 解锁日月雕塑并 `Kill(hero)` 触发回营链** | 常规战斗遭遇为空集 |

---

### 5.6 机械扫描全量键归属索引（消灭“120+ 键”与“93 键未具名”打包）

通过机械脚本对 `src/gameplay/seat_state.lua`（**全部 253 个 `GameState` 键**）与 `src/hack/seat_fields.lua`（**全部 180 项每席字段**）逐一完成闭合映射，**表外剩余数为 0**：

#### A. `src/gameplay/seat_state.lua` 全部 253 键闭合归属（`W=161, P=69, D=23`）
- **归入世界语义 DOF（161 键全覆盖）**：
  - `W-01`（4 键）：`WorldUpgrades`, `WorldUpgradesAdded`, `WorldUpgradesRevealed`, `WorldUpgradesViewed`；
  - `W-02`（3 键）：`CookStatus`, `LastGhostAdminPurchase`, `CauldronWitchcraftCount`；
  - `W-04`（1 键）：`FamiliarsUnlocked`（工具子集由 `P-02 WeaponsUnlocked` 分片转发）；
  - `W-05`（主线分片）：`TextLinesRecord`, `TextLinesChoiceRecord`；
  - `W-06`（8 键）：`GamePhase`, `GamePhaseRunsRemaining`, `FatedStatus`, `StoryResetCount`, `ReachedTrueEnding`, `TyphonDefeatedWithStormStop`, `TyphonFakeDeathCount`, `Flags`；
  - `W-07`（15 键）：`ShrineUpgrades`, `ActiveShrineBounty`, `StoredActiveShrineBounty`, `BountiesCompleted`, `ShrineBountiesCompleted`, `PackagedBountyClears`, `PackagedBountyAttempts`, `PackagedBountyClearRecordTime`, `PackagedBountyClearStreak`, `PackagedBountyHighestClearStreak`, `RandomBountyClearStreak`, `RandomBountyHighestClearStreak`, `LastRandomBountyWeaponName`, `LastRandomBountyKeepsakeName`, `PackgedBountyAttempts`（历史拼写键，零兼容删除）；
  - `W-08`（4 键）：`QuestStatus`, `QuestsCompleted`, `QuestsViewed`, `QuestsUpdated`；
  - `W-09`（3 键）：`GardenPlots`, `ActiveLitter`, `GardenLastSeedPlanted`；
  - `W-10`（24 键）：`RunHistory`, `WeaponHistory`, `LastUnderworldRunRecord`, `LastSurfaceRunRecord`, `LastDreamStartingBiome`, `LastDreamRunCleared`, `LastKilledByName`, `CauseOfDeath`, `ConsecutiveClears`, `ConsecutiveClearsRecord`, `TimesCleared`, `TimesClearedWeapon`, `WeaponRecordsClearTime`, `WeaponRecordsShrinePoints`, `RecordClearedShrineThreshold`, `RecordLastClearedShrineReward`, `ClearedWithWeapons`, `ClearedWithAspects`, `ClearedWithKeepsakes`, `ClearedWithTraits`, `ClearedWithMetaUpgrades`, `ClearedWithFamiliars`, `ClearedFullRunWithKeepsakes`, `DreamRunClearedWithWeapons`（另 `CauseOfDeathDisplay` 移入 $\mathcal{V}$）；
  - `W-11`（69 键）：`RoomsEntered`, `EnemyKills`, `EnemyEliteAttributeKills`, `TotalRequiredEnemyKills`, `WeaponKills`, `SpawnRecord`, `WeaponsFiredRecord`, `ProjectileRecord`, `DamageDealtRecord`, `DamageTakenRecord`, `DamageDealtByWeaponRecord`, `DamageTakenByEnemyRecord`, `DamageBlockedRecord`, `HealthRecord`, `ActualHealthRecord`, `LastBossHealthBarRecord`, `LastBossDifficultyRecord`, `UseRecord`, `LootPickups`, `TraitsTaken`, `TraitsSeen`, `TraitsSold`, `TraitUses`, `LifetimeTraitStats`, `LifetimeWeaponStats`, `FishCaught`, `ExorcisedNames`, 17 个采集/钓鱼/驱魔计数（`HarvestSuccesses`, `PickaxeSuccesses`, `ShovelSuccesses`, `ExorcismSuccesses`, `ExorcismSuccessesManual`, `ExorcismSuccessesFamiliar`, `ExorcismFails`, `FishingSuccesses`, `FishingSuccessesManual`, `FishingSuccessesFamiliar`, `FishingFails`, `HarvestCount`, `PickaxeCount`, `ShovelCount`, `ExorcismCount`, `FishingCount`, `GardenHarvestCount`）, `BiomeVisits`, `BiomeMapRecord`, `BiomeStateRecord`, `NextBiomeStateName`, `NemesisTakeDamageRecord`, `NemesisTakeExitRecord`, `NemesisTakeRewardRecord`, `NemesisBetWinnings`, `NPCShopItemStolenRecord`, `ErisCurseRewardTaken`, `NightmaresOccurred`, `SurfaceShopPurchases`, `PolymorphRecord`, `TriggerRecord`, `SpellSummons`, `FieldsRewardFindersActivated`, `OlympianFinalBattleAssists`, `LastRemembranceCompletedRunCount`, `FrogPetRunCount`, `UnlockedMusicPlayerSongs`, `MusicPlayerSongName`（另 `MusicPlayerPlaylist` 零读点移入 $\mathcal{V}$）；
  - `W-12`（6 键 + 12 迁移历史位在零兼容下归初始数据版本）：`EasyModeLevel`, `NextRunSeed`, `LocationName`, `TotalTime`, `GameplayTime`, `IllegalConversationModification`；
  - `W-16`（9 键）：9 个叙事轮换去重队列；
  - `W-17`（5 键）：`TyphonTremorPresentation`, `IntroducedEagle`, `SkyEntranceIntroduced`, `SkyEntranceInputSuccess`, `EasyModeHadMaxPresentation`。
- **归入个人语义 DOF（69 键中 57 键保留入 $\mathcal{S}_{\text{rep}}$，12 键零规则读点逐出至 $\mathcal{V}$）**：
  - `P-01`（11 键，含 `StoreItemPins`/`StoreItemPinsPurchased` + 世界资源分片 `W-03`）；`P-02`（5 键）；`P-03`（3 键）；`P-04`（6 键）；`P-05`（6 键）；`P-06`（1 键 `BadgeRank`）；`P-07`（5 键）；`P-08`（7 键）；`P-10`（1 键）；`P-11`（2 键 `ScreensViewed`, `CodexEntriesViewed`）；`P-12`（2 键）；其余 8 个辅助记录键随 `P-01/04/07/08` 分组；
  - **真正零 `GameStateRequirements` 读点、确认逐出至 $\mathcal{V}$ 的 12 键**：`ResourcesViewed`, `UnviewedLastResourceGained`, `ItemsViewed`, `LayoutSetArtViewed`, `InventoryCategoryIndex`, `RunHistoryGameStatsSortMode`, `SprintAutoHoldDetected`, `RemovedMaxRankMetaUpgradePins`, `MusicPlayerPlaylist`, 以及零售 `Content/Scripts/PatchLogic.lua:202, 250-251` 已置 `nil` 的 `InspectData`, `TextLinePanelCount`, `TextLinePanelSkipCount`。
- **派生缓存（23 键全归 $\mathcal{D}$）**：`CosmeticsPurchasedCountCache`, `SpentShrinePointsCache`, 17 个 `Cleared*/Completed*/Highest*/Fastest*Cache`（受 `RunHistory` 裁剪保护者从 `W-10` 持久计数器算），4 个 `MetaUpgrade*Cache`（由 `P-04` 算）。

#### B. `src/hack/seat_fields.lua` 全部 180 项每席字段闭合归属
| 容器 | 数量 | 精确归属分类（零遗漏） |
|---|---:|---|
| Upvalue (`Content/Scripts/CombatLogic.lua:1903`) | 1 | `recentHeroDamage` $\to$ **`H-18`**（升级为到期扣款队列） |
| `CurrentRun` | 10 | `SpellCharge` $\to$ **`H-14`**；其余 9 项（`SurfacePenaltyCumulativeDamage`, `TotalDamageTaken`, `LifestealUses`, `HasMoneyShield`, `DeathDefianceDamageBoonEligible`, `NumRerolls`, `NumTalentPoints`, `PickedTraits`, `BannedTraits`）$\to$ **`R-06`** |
| `CurrentRoom` | 4 | `BloodDropCount`, `BloodDropBonus`, `TimedBuffStartTimes` $\to$ **`M-10`**；`InvisTargetId` $\to$ **`XH-07`** |
| `Encounter` / `ChallengeEncounter` | 2 | `PlayerTookDamage`（主/挑战两份）$\to$ **`M-04`** |
| `SessionState` | 1 | `PropertyChangeList` $\to$ **`XH-06`**（运行时属性覆写缓存） |
| `MapState`（60 项） | 60 | • **入 $\mathcal{S}_{\text{rep}}$（31 项）**：`EquippedWeapons` (`H-09`)、`WeaponCharge`/`LobCharge` (`H-16`)、`HealthBufferSources`/`TemporaryHealthBufferSources` (`H-06`)、`HeroNotStopsProjectile` (`H-12`)、`HostilePolymorph`/`TransformArgs` (`H-15`)、`SprintShields`/`BossShieldTriggers`/`TorchFireIndex`/`HexCooldownDodgeChance`/`ExCastCount`/`LeapCritCharges`/`DaggerBlockShieldActive`/`DaggerCharges`/`DaggerCharging`/`UsedBlockDeath`/`ClearCastWeapons`/`ClearCastPrimed`/`FrenzyHits`/`BloodDrops`/`CastArmDisable`/`SpellFireOnRelease` (`M-10`)、`CritVolleys`/`AdditionalTargetIds`/`MarkedDaggerTargetId`/`MarkDaggerEnemyId`/`MarkedTargetId`/`MarkEnemyId`/`CrowdCharmedEnemy` (`XH-04`/`H-16`)；<br>• **入 $X_h$（17 项）**：`WeaponDataValues`/`ProjectileDataValues`/`ExRelativeProjectileProperties`/`BlinkDropTrail`/`AttachedBallProjectileId`/`AttachedStormProjectileIds`/`AttachedStormProjectileId`/`AttachedStormTargetId`/`CastStorms`/`SprintStorms`/`LavaProjectiles`/`ThrowWeaponInterval`/`FrenzyPropertyChanges`/`HexMoveSpeedPropertyChanges`/`HexSpeedPropertyChanges`/`KeepsakeSpeedPropertyChanges`/`TimeSlowSpeedPropertyChanges`/`MiasmaPropertyChanges`/`OverheatSpeedPropertyChanges`/`ChargedManaWeapons`/`LastBlinkTimeUnmodified`；<br>• **入 $\mathcal{V}$（8 项）**：`PlayerAlphaFlags`, `SprintShieldFx`, `SprintShieldTrait`, `BossShieldFx`, `ManaChargeIndicatorIds`, `ManaChargeIndicatorData`, `ShowManaChargeIndicator`, `AdditionalMarkIds` |
| `SessionMapState`（102 项） | 102 | • **入 $\mathcal{S}_{\text{rep}}$（28 项）**：`DarkSide` (`H-15`)、`SprintActive`/`SprintStartTime`/`LaserSpellDown` (`H-03`)、`TargetedEnemies`/`MaxChargeStageReached`/`NextPerfectChargeTimeStart`/`NextPerfectChargeTimeEnd`/`SuitCost`/`ThrowWeaponCharged` (`H-16`)、`SpellMultiuseCount`/`SpellInProgress`/`SpellUsed`/`BlockSpellCharge` (`H-14`)、`TimedBuff`/`TimedBuffStartTimes`/`DrinkCritCharges`/`DaggerCritTicks`/`EmpoweredEx`/`TorchExSpecial`/`ReverseBurn`/`SpellDodge`/`SpellSpeed`/`LastExMove`/`ArmCast`/`SpellHealWindow`/`ConsecutiveMissileHits`/`ConsecutiveMoonBeamHits`/`NextPoseidonManaActiveTime` (`M-10`)；<br>• **入 $X_h$（54 项）**：`LobLock`/`SpecialLock`/`BlinkLock`/`CastLock`/`SuitLock`/`ChargeStageManaSpend`/`BlockWeaponFailedToFire`/`DifferentOmegaVolleys`/`DifferentOmegaProjectileIds`/`PendingStageManaRefund`/`HitSimSlowOverride`/`SprintBonusVolleys`/`BlockStagedCharge`/`AutoMagnetizeIds`/`MapSpeedMultiplier`/`SprintStartEventsFired`/`SprintBonusCharge`/`WaitUntilAutoSprintInput`/`EndAutoSprintThread`/`LaserHitTargets`/`CancelSuitExBlinkForce`/`ExistingMissileTargetId`/`TorchPrimaryCacheDirty`/`TorchSpecialCacheDirty`/`CauseOfDeathOverride`/`BlockDeathCauseOfDeath`/`LastHeroDamage`/`LastSpeedChange`/`MagnetismMultiplier`/`InsideCastSpeedPropertyChanges`/`LastCastProjectileId`/`LastCastProjectileVolley`/`LastHestiaProjectileId`/`DeactivatePerfectDamageBonus`/`ValidEffects`/`ActiveSkullImpulse`/`ThrowWeaponDeferred`/`CumulativeManaRegen`/`OlympianBoonCountBoost`/`PoseidonRegeneration`/`PoseidonSprintSpent`/`DrinkCritVolleys`/`LeapCritVolleys`/`DrinkCritProjectileIds`/`LeapCritProjectileIds`/`ManaDropId`/`DrinkDropId`/`QueuedEnemies`/`CurrentExProjectile`/`ReadiedMassiveAttacks`/`CurrentExAttachedProjectiles`/`LifeOnKillRecord`/`InvalidRepeatCastIds`/`SuitChargedAttackIds`/`CastAttachTriggered`/`BulletCount`；<br>• **入 $\mathcal{V}$（18 项）**：`OriginMarkers`, `TorchOrbitIds`, `TempArmorPresentation`, `TempArmorPresentationOut`, `SprintSoundId`, `SprintWeaponSoundId`, `SpellWorldReadyFx`, `SuitBlockGraphic`, `SupaySoundId`, `BlockDeathCauseOfDeathDisplay`, `LowHealthPresentation`, `ShivaMaxStackPresentation`, `ManaIndicatorCustomColor`, `ManaIndicatorCustomHSV`, `OverrideProjectileStartColor`, `OverrideProjectileColorName`, `OverrideProjectileColor` |

---

## 第 6 节：闭源 C++ 引擎隐态（`C-01..C-12`）、严格排除清单与零售 65 处控制钩子穷举

### 6.1 闭源 C++ 引擎隐态穷举（补齐 Carbon F-15 / Opus F-10 遗漏的 `C-10..C-12`）

| 编号 | 闭源 C++ 引擎隐态 | 独立性 | 单端封闭归属 | 跨端投影或权威隐态映射 |
|---|---|---|---|---|
| `C-01` | 2D/2.5D 物理积分器（速度/动量/`Grip` 衰减/`ApplyForce`/`ApplyUpwardForce`/碰撞多边形/`FlipMapThings`） | 是 | 怪/弹物理封闭权威；本席常规物理封闭本地 $P_p$ | `M-02 Flipped`、`H-01`/`E-02`/`O-02` 位姿与**瞬时动量**、`H-02 tpEpoch`、`E_HERO_FORCE` |
| `C-02` | 引擎 PRNG 内部寄存器（`Randoms[rngId]`） | 是 | 100% 封闭权威 | 房入口存 `W-13 NextSeeds`；房内冷启存 `XH-01 (seed, drawCount)` |
| `C-03` | C++ 武器状态机与对象池（连段/冷却/蓄力计时/完美窗/弹夹） | 是 | 本席手感封闭本地 $P_p$；权威仅按 `Content/Game/Weapons/*.sjson` 做最小间隔与资源上限校验（**闭环 Fable F-15，不再声称权威裁定不可见冷却**） | `H-09/H-10`、`H-16`（有序栈 + 连续蓄力值）、`E_ATK_*`、`E_ATK_RELEASE`、`E_ATK_LOCOMOTION_END` |
| `C-04` | C++ 弹体运动积分器（直线/追踪/轨道/激光） | 是 | 敌弹/持续场封闭权威；本席纯视觉瞬发弹在本地 $P_p$ | `PR-01..PR-03`（规则弹仅发生成/销毁事件）、`XH-04` 已命中记忆；必带 `IsProjectile=true` 读坐标 |
| `C-05` | Root Motion 与冲刺位移曲线（`WeaponBlink` 16 帧效果 `Content/Game/Weapons/PlayerWeapons.sjson:60-76`） | 是 | 怪封闭权威；玩家封闭本地 $P_p$ | 冲刺无敌唯一归 `H-11 RushWeaponInvulnerable`，权威不覆写 BLINK 坐标防双写冲突 |
| `C-06` | 引擎 Effect 状态机内部计时器（剩余时长、DOT 下次跳伤相位、层数） | 是 | 100% 封闭权威 | `H-11`/`E-05`（层数/剩余时长）+ `XH-03`（DOT 跳伤相位） |
| `C-07` | Lua/C++ 协程调度器（`_threads`、`_eventListeners`、`wait` 续延） | 是 | 玩法协程封闭权威（逐步替换为 `XH-03` 显式计时器队列）；视觉协程封闭客端 | 绝不同步协程对象本身；关键待到期扣款/等待提升为 `H-18` 与 `XH-03` |
| `C-08` | NavMesh 与动态障碍掩码（`IsLocationBlocked`、`ToggleCover` `StopsUnits`） | 静态 $\in\mathcal{K}$，动态 $\in\mathcal{S}$ | 两端由 `K + M-02 + O-03 + M-08` 确定性还原 | `M-02`、`O-03(cover raised/lowered)`、`M-08` |
| `C-09` | 物理输入外设子系统（键鼠/手柄/`SDL_GameController`） | 否（非状态） | 严格封闭在第 1 层 $\Phi$ | 仅通过零来源标签语义边界 $\mathcal{B}(t)$ 进入第 2 层 |
| **`C-10`** | **C++ 空间/蓄力/控制条件触发器订阅池**（`NotifyWithinDistance` 56 处、`NotifyOutsideDistance`、`NotifyOnWeaponCharge`） | 是 | 玩法空间触发器封闭权威（归 `XH-06`）；距离谓词按分布式函数压缩在无损位姿端触发 | `XH-06` + `E_INTERACT` / `E_ATK_CHARGE_STAGE` |
| **`C-11`** | **C++ `Thing`/`Unit`/`Weapon` 运行时动态属性与效果免疫表**（`SetUnitProperty` 198 处、`SetThingProperty` 292 处、`SetWeaponProperty` 147 处、`AddEffectBlock` 17 处） | 是 | Trait 派生部分由 `H-10` 重建；非 Trait 运行时覆写归 `XH-06` 与 `H-12/E-04.effectBlockFlags` | `H-12`/`E-04`、`O-03.cover`、`XH-06` |
| **`C-12`** | **C++→Lua 同步回调重入栈与 `ObjectId` 分配/帧末延迟回收器** | 是 | 各端本地引擎维护；跨端以稳定 `EntityKey` 隔离 | `XH-07`（`ObjectId ↔ EntityKey` 双射表与重入保护，防止 `ClearEffect`/`FireWeaponFromUnit` 同步重入错乱 `SeatContext`） |

### 6.2 严格排除清单（修正 `VulnerabilityEffects` 公式与 `Q7` 机械划界）

1. **违反公理 A1（输入外设污染）**：`buttons` 8 键位掩码（`src/protocol/actions.lua:4`）、`moveX/aimX`、`taps`/`src/authority/input_edges.lua`、`UseMouse=false`/`src/hack/aim.lua`、虚拟 SDL 手柄与 `native/host-input/local-device.hpp`、`ack[seat]` 与 `src/client/own_seat.lua` 拉扯对账、`aiLocked`/`human-native`/`needsLocalPad`。
2. **派生量 $\mathcal{D} = g(\mathcal{S}; \mathcal{K})$（违反公理 A4）**：
   - **纯自驱帧平均速度**（注：外力击退/击飞瞬时动量已归 `E-02`/`H-01`/`O-02` 独立 DOF！）；`hitT`（由 $\Delta\text{hp}/\Delta\text{arm}/\Delta\text{sh}$ 瞬时派生）；`ents[hero].hp` 与 `hud[seat].hp` 重复副本；
   - **`victim.VulnerabilityEffects`（修正 Astra F-22 边界）**：完整投影需同时读取静态 `EffectData[e].IsVulnerabilityEffect`、动态触发参数 `triggerArgs.IsVulnerabilityEffect`（`Content/Scripts/CombatLogic.lua:4389-4398`、`Content/Scripts/WeaponData_Automaton.lua:122-129`）以及跳过 `BlockedEffect` 免疫项后按共享类别归约，故仍为 `(E-05, E-04.effectBlockFlags, K)` 的确定性派生量；
   - `Hero.TraitDictionary` / `HeroTraitValuesCache` / `Elements` / `OlympianBoonCount`（由 `H-09/H-10` 重建）；`HealthBuffer` 总量（由 `H-06` 来源映射求和）；`M-08.ArenaZone`（由 `E-08.currentPhase` 派生）；`M-05` 血伤倍率（由锁定人数派生）；`MP-08.digest`（内容哈希）；23 个 `GameState.*Cache`（`GameState.RoomsEntered` 已移回 `W-11`！）。
3. **纯视觉/音频/UI 投影 $\mathcal{V}$（违反公理 A2）**：
   - `Content/Scripts/SaveLogic.lua:7` **`AudioState`**（补齐 Fable F-22 漏分类）；`P-06 Appearance(costume, rgba, model)`、`H-07.Icon`、`H-10.CustomTrayText`、`W-10.CauseOfDeathDisplay`、`MP-05.cue`、`MP-06.msgKey`、`MP-01.playerName`；`clip`/`vis`/`sc`/`c="fx"`、`room.intro/bnr/bgm`、`ev2 pres/anim/fx/between/speech`；
   - **机械验证零 `GameStateRequirements` 读点的 12 个纯 UI 偏好键**（见 5.6A，其余被规则读取的 6 键已保留在 `P-01`/`P-11`/`W-08`/`W-09`/`W-11`！）。

### 6.3 零售逻辑脚本全部 65 处控制/按键/鼠标调用穷举映射表（表外为空）

机械扫描原版全部非 `*Data*.lua` 脚本共得 **65 处**控制/鼠标调用，逐类归口确保内核 $T$ **0 处直接读设备**：

| 零售文件与精确行号 (`Content/Scripts/...`) | 数量 | 零售 API 与用途 | D137 源无关映射归属 |
|---|---:|---|---|
| `Content/Scripts/CombatLogic.lua:83` | 1 | `OnWeaponTriggerRelease`（战斧/火炬松手重置） | 映射至 **`E_ATK_RELEASE`** |
| `Content/Scripts/PowersLogic.lua:1537, 1541, 1677, 2973`、`Content/Scripts/MetaUpgradeLogic.lua:460` | 5 | `IsControlDown`/`NotifyOnControlReleased{"Attack1"}`（得墨忒耳随身法阵 `SelfCastBoon` 与 `WeaponCastArm`） | 映射至 **`E_HOLD("cast", pressed)`**，权威内核零 `IsControlDown` |
| `Content/Scripts/SpellLogic.lua:1865, 1953, 1954, 1957` | 4 | `UseMouse`、`GetCursorWorldLocation`、`IsControlDown{"Shout"}`（月神激光 `ForceLaserFacing` 违宪耦合！） | 映射至 **`E_HOLD("hex", pressed)` + `E_AIM_TARGET(targetPoint, aimAngle)`** |
| `Content/Scripts/WeaponLogic.lua:126, 143, 146, 185, 190, 209, 217, 226, 308, 493, 1670, 1694, 2018`、`Content/Scripts/PowersLogic.lua:5327` | 14 | 冲刺转奔跑按住、`UseMouse` 瞄准辅助、`OnRamWeaponComplete`（奔跑/骷髅冲锋）、`OnBlinkFinished`（冲刺/骷髅特攻）、火炬 `OnControlReleased{"Attack2"}` | 冲刺/奔跑/早射/鼠标辅助封闭在本地 $P_p$；跨网仅发 **`E_HOLD("sprint")`**、**`E_ATK_LOCOMOTION_END`**、**`E_ATK_RELEASE`** + **`E_ATK_FIRE(isPerfectCharge)`** |
| `Content/Scripts/HarvestLogic.lua:638, 905, 906, 1136` | 4 | 挖矿按住 `Use`、驱魔按住 `ExorcismLeft/Right`、钓鱼 `NotifyOnControlPressed{"Use"}` | 映射至 **`E_HOLD("use"/"exorcismL"/"exorcismR")`** 或本地小游戏判定上报 **`E_INTERACT_RESULT`** |
| `Content/Scripts/GiftLogic.lua:1, 52, 79` | 3 | `OnControlPressed{"Gift" / "Reroll" / "SpecialInteract"}` | 映射至 **`E_INTERACT(..., interactKind)`** |
| `Content/Scripts/NarrativeLogic.lua:986, 993` | 2 | 对话推进与选项热键 `NotifyOnControlPressed` | 映射至 **`E_TALK(id, op, choiceIdx)`** |
| `Content/Scripts/UILogic.lua:233, 237, 532, 899`、`Content/Scripts/MetaUpgradeCardScreenLogic.lua:197, 1385, 1622, 1821`、`Content/Scripts/MetaUpgradeCardUpgradeScreenLogic.lua:389`、`Content/Scripts/ResourceLogic.lua:177, 1096, 1099, 1102`、`Content/Scripts/CodexLogic.lua:166`、`Content/Scripts/TraitTrayLogic.lua:1, 23`、`Content/Scripts/HUDLogic.lua:91` | 17 | 纯客户端本地菜单滚动、鼠标悬停热键、打开图鉴/背包/祝福栏 | 100% 封闭在第 1/3 层本地 UI；操作确认仅发标准 `E_BOON_CHOOSE` / `E_SHOP_OP` / `E_HUB_CLAIM` |
| `Content/Scripts/CombatLogic.lua:4858`、`Content/Scripts/FlashbackPresentation.lua:274`、`Content/Scripts/HubPresentation.lua:240, 4826, 4969`、`Content/Scripts/PresentationBiomeN.lua:463`、`Content/Scripts/PresentationBiomeQ.lua:1552`、`Content/Scripts/RoomPresentation.lua:3371`、`Content/Scripts/SpellPresentation.lua:326`、`Content/Scripts/UIPresentation.lua:373, 382` | 11 | 纯视觉跳过/镜头回挂/演示按键提示（含 `Content/Scripts/RoomPresentation.lua:3371` 天空坠落冲刺 QTE 提示） | 纯视觉提示归第 3 层 `f` 零阻塞；`SkyEntranceInputSuccess` 若保留语义映射至 `E_ATK_FIRE("WeaponBlink")` |
| `Content/Scripts/Debug.lua:358`、`Content/Scripts/TestPerf.lua:108, 114, 122` | 4 | 开发调试脚本，非生产路径 | 零生产调用 |

---

## 第 7 节：第 3 层「输出视觉/听觉层 $f$」——全量 `*Presentation*.lua` 状态核抽离、音频脱耦与定理 7.1 严格重证

### 7.1 全量 `*Presentation*.lua` 写状态函数穷举分解表（机械实扫 50 文件、82 个写状态函数，表外为 0）

> **Round-1 重大升级（闭环 Astra F-14/15/17、Opus F-03、Carbon F-09/14、Fable F-06/07）**：
> 1. 逐条机械覆盖原版全部 **82 个**实际写状态的 `*Presentation*.lua` 函数 + 核心逻辑内的演出入口（**含 4 处 Hub 扣钱演出、钓鱼发鱼结算、魔宠招募/抚摸、混沌/梦境结算、退礼、女巫炼药、世界钥匙、死亡噩梦、提丰助战与片尾雕塑解锁**）；
> 2. 每一条严格区分 **「玩法计时器（入 `XH-03`，由仿真时钟 $\Delta t$ 推进，绝不归零！）」** 与 **「纯视觉 `wait()`（100% 可删除归零）」**——判别铁律：**凡 `wait` 期间存在无敌/免疫/伤害/AI 生效，或 `wait` 前后存在不同状态写且时长由玩法数据决定（如 Charybdis `WaitDuration = 9.0`），即属玩法计时器 `XH-03`；仅等待镜头/淡入淡出/配音/动画播完且期间无玩法演化者，方为纯视觉外壳可归零**。

| 类别与演出函数全量出处 (`Content/Scripts/...`) | 触发守卫 (Guard) | 精确原子状态转移 $\Delta\mathcal{S}$ | 计时器归属：**玩法计时器 (`XH-03`)** vs **纯视觉外壳（100% 可删）** | 当前违宪耦合位点 (`File:Line`) |
|---|---|---|---|---|
| **A1. 进/离战斗房与 Hub** `Content/Scripts/RoomPresentation.lua:5-102` (`StartRoomPresentation`), `:323-608` (`RoomEntrance*`), `:945-1019` (`LeaveRoomPresentation`), `:1122-1210` (`GatherRoomPresentationObjects`), `Content/Scripts/HubPresentation.lua:7-103` (`EnterHubRoomPresentation`, `LeaveHubRoomPresentation`), `Content/Scripts/PresentationBiomeI.lua:426-531`, `Content/Scripts/PresentationBiomeP.lua:2-47, 287-487`, `Content/Scripts/PresentationBiomeQ.lua:1263-1478` | `LoadMap` 完成且 `MP-02` 放行；或 `MP-03`/`MP-09` 离房共识达成 | 进房：设 `M-02 Flipped`、`H-02 tpEpoch+=1` 定位出生点、更新 `R-07 NextHeroStart/EndPoint` 与 `StoredHeroLocation/Angle`、释放 `H-17`（**注**：非战斗房不开启 `M-04`）；离房：`M-06 leaving=true`、记录 `R-02 roomHistory`、`NextRoomEntranceFunction*Override`、触发 `LoadMap` | **玩法计时器**：无；<br>**纯视觉可删**：入/离房行走、坠落 `AdjustZLocation`、镜头平移、淡入淡出、`WaitForSpeechFinished` 与 `0.5–3.5s` `wait()` | `src/hack/authlean.lua:8` 保留 `wait()`；`src/hack/room_intro.lua:317-340` 污染状态流；`src/hack/seat_block.lua:60` 锁全席 |
| **A2. 区域横幅与天空坠落引导** `Content/Scripts/UIPresentation.lua:1-151` (`DisplayInfoBanner`), `Content/Scripts/RoomPresentation.lua:3307-3460` (`OlympusSkyEntrancePresentation`), `:1755-1799` (`EasyModeLevelUpPresentation`), `Content/Scripts/PresentationBiomeP.lua:848-868` (`OlympusEagleFirstSpawnPresentation`), `Content/Scripts/PresentationBiomeQ.lua:746-785, 1207-1230` (`TyphonTremorPresentation`, `BiomeOverlookTyphonThread`) | 首次进入区域/神明模式升级/首次遇鹰或提丰震动 | `DisplayInfoBanner` 为 $\Delta\mathcal{S}=\varnothing$；其余 4 项分别写入 **`W-17`**（`SkyEntranceIntroduced`/`SkyEntranceInputSuccess`/`EasyModeHadMaxPresentation`/`IntroducedEagle`/`TyphonTremorPresented`）与 `M-08` 瞭望标记 | **玩法计时器**：无；<br>**纯视觉可删**：横幅控件、坠落云层镜头、远景拉镜与 `0.25–4.0s` `wait()` | `src/hack/room_intro.lua:325-340` 与 `src/hack/pres_mirror.lua:13-15` 打包 UI 视觉进状态流 |
| **B1. 关门/清房/开门与多遭遇** `Content/Scripts/RunLogic.lua:2217-2220` (`CloseDoorForRun`), `Content/Scripts/RoomLogic.lua:2869-3009` (`EndEncounterEffects`), `:3778-4021` (`UnlockRoomExits`/`DoUnlockRoomExits`), `Content/Scripts/RoomPresentation.lua:1080-1098`, `Content/Scripts/EncounterPresentation.lua:718-730` (`CapturePointEncounterEndPresentation`), `Content/Scripts/PresentationBiomeH.lua:369-379` (`FieldsEncounterEndPresentation`), `Content/Scripts/EventPresentation.lua:2648-2680` (`MultipleEncounterStartPresentation`), `Content/Scripts/PresentationBiomeN.lua:211-231` (`HandleNHubWingDimmers`) | 战斗起止或占点/原野多遭遇完成 | 关门：`R-02 ClosedDoors[room][door]=true`、`M-06 exitsUnlocked=false`、`O-03 locked`；清房：`M-04 completed=true`、清 `M-10 ExCastCount`（`Content/Scripts/RoomLogic.lua:2892`）、**检查任务更新 `W-08`（`:2920`）**、若 `M-06 requiredObjects==∅` 则开 `O-03 unlocked` 并填 `O-04`、写 `UnavailableDoors`/`SpawnPoints`/`EncountersCleared` | **玩法计时器**：无；<br>**纯视觉可删**：门闸动画、门锁碎裂、号角音效与 `wait(0.02..UnlockExitsWait)` | `src/hack/pres_mirror.lua:30-31` 镜像静态门动画；`UnlockRoomExits` 逻辑前插视觉 `wait` |
| **B2. 特殊助战/挑战遭遇登场离场** `Content/Scripts/EncounterPresentation.lua:78-111, 267-302, 625-664, 1032-1064, 1146-1257, 1416-1536, 1605-1731` 及离场 `Artemis/Icarus/Heracles/Athena/Nemesis/ArachneExit`, `Content/Scripts/RoomPresentation.lua:2556-2566` (`SpawnChronosForTaunt`), `SeleneExitPresentation`/`ChronosExit`, `Content/Scripts/EventPresentation.lua:3509-3567` (`SpawnHermesInPerson`) | 特殊助战/挑战/NPC 遭遇触发或结束 | 生成/离场 NPC `E-*`；`AthenaSpawn` 给玩家短时无敌 `H-12`、封 `R-04` 计时器、选择性清敌弹 `PR-*`（`Content/Scripts/EncounterPresentation.lua:1420-1511`）；`SpawnHermesInPerson` 移出快递词条 `H-10`；`SpawnChronosForTaunt` 置 `W-18`；Heracles/Nemesis 写 `M-04`/`W-05`/`P-08` | **玩法计时器**：雅典娜无敌窗入 `XH-03`；<br>**纯视觉可删**：降临特效、全屏变暗、对白与 `2–5s` 镜头 `wait()` | `src/hack/authlean.lua:8` 睡完数秒阻塞刷怪 |
| **C. 怪物生成/受击/闪避/死亡与慢动作** `Content/Scripts/EncounterLogic.lua:458-608`, `Content/Scripts/CombatLogic.lua:1470-1590, 2845-2919, 3831-3951`, `Content/Scripts/CombatPresentation.lua:1228-1276` (`PostEnemyKillPresentation`), `:1302-1422`, `:2506-2546` (`LastKillPresentation`), `:3397-3455` | 刷怪间隔到达、命中发生或 `E-03 health<=0` | 刷怪：更新 `M-04 currentWave/spawnsComplete/spawnsSkipped`、增 `E-*`；受击：先查 `M-12` 闪避冷却（`Content/Scripts/CombatLogic.lua:1498-1503`），再扣 `E-03 sh/arm/hp`、写 `E-05/06/02.momentum`；死亡：`E-03 alive=false`、写 `W-11 EnemyKills/WeaponKills`（`:2908-2909, 3905`）、`R-05`、`W-10 LastKilledByName` | **玩法计时器**：波次逻辑间隔 `wave.StartDelay` 入 `XH-03`；<br>**纯视觉可删**：破土动画、闪白飘字、`LastKillPresentation` 0.95s 慢动作 `waitUnmodified` | `src/hack/seat_block.lua:60` 把 `LastKillPresentation` 绑定为全员锁输入；`src/hack/cutscene.lua:574-595` 挂起全部 AI |
| **D. 主角出招/受伤/三分支死里逃生/倒地** `Content/Scripts/CombatLogic.lua:1730-1850, 2274-2424`, `Content/Scripts/CombatPresentation.lua:693-1161`（含 `:834` `PlayerLastStandHealingPresentation`）, `src/hack/down.lua:151-345` | 边界 `E_ATK_*`/`E_HURT`、`H-04<=0` 或倒地后进新房 | **三分支互斥死里逃生 Guard（Astra F-14）**：① 若 `M-10 InfiniteDeathDefiance` → 回血并加 `H-20` 1.3x 临时增伤（**不弹栈**）；② 否则若持 `BlockDeathTimer` 且 `not M-10.usedBlockDeath` → 置 `usedBlockDeath=true` 暂缓致死（**不弹栈**）；③ 否则若 `H-07 #stack>0` → 弹栈回血回蓝、`lastStandsUsed+=1`、清敌弹与负状态、写 `H-20 lastStandTimeMul=4.5`（`:834`）、置 `R-06 ExpiredKeepsakes`；④ 否则多人还有活席进 `H-08 downed`（下房 1HP 复活），全倒触发 `KillHero` | **玩法计时器（入 `XH-03`！）**：死里逃生 1.46s 时停无敌窗与 `H-18` 0.6s 伤害到期队列；<br>**纯视觉可删**：黑白滤镜、莲花特效、手柄震动、镜头缩放 | 原版把 1.46s 时停写死在 `CombatPresentation.lua` 协程 `waitUnmodified` 中；旧表漏三分支互斥 Guard 与 `:834` |
| **E1. Boss 登场与通用阶段过渡** `Content/Scripts/EncounterLogic.lua:1824-1968` (`BossIntro`), `:1996-2071` (`BossStageTransition`) | 进 Boss 房且 `not spawnsSkipped`；或 `E-03` 达阶段血量阈值 | `BossIntro`：激活 Boss、`W-05/P-08` 开场对白、`M-04 inProgress=true`；`BossStageTransition`：置 `E-04` 转阶段无敌、`E-08 aiStageActive+=1`、抽选过渡招式写入 `E-09`（`:2056-2058`）、到期恢复可受伤 | **玩法计时器（入 `XH-03`！）**：`Content/Scripts/EncounterLogic.lua:2070` `wait(aiStage.WaitDuration or 2.0)`（如 `Content/Scripts/EnemyData_Charybdis.lua:315` `9.0s` 无敌窗）绝不归零！<br>**纯视觉可删**：`BossIntro` 镜头拉近、名牌横幅、语音 `2–6s` `wait()` | `src/hack/cutscene.lua:598-630` 冻结全图等客端播完；旧表误把 `WaitDuration` 当视觉等待归零 |
| **E2. 全部 8 大 Boss + 迷你 Boss + 札格柔斯专有过渡与击杀** `Content/Scripts/EnemyAILogic.lua:6299-6333` (`HecateStageTransition1/2`), `Content/Scripts/PresentationBiomeF.lua:76-196, 374-473`, `Content/Scripts/PresentationBiomeG.lua:1-131, 934-1128`, `Content/Scripts/PresentationBiomeH.lua:1-141, 388-481`, `Content/Scripts/PresentationBiomeI.lua:11-156, 694-936, 1550-1596`, `Content/Scripts/PresentationBiomeN.lua:5-45`, `Content/Scripts/PresentationBiomeO.lua:1-221`, `Content/Scripts/PresentationBiomeP.lua:134-240, 610-736`, `Content/Scripts/PresentationBiomeQ.lua:1-166, 291-563, 1574-1959, 2009-2074, 2400-2423` (`TyphonHeadKillPresentation`, `TyphonFakeDeathTransition`, `TyphonHeadStageTransition`, `CheckTyphonReward`), `Content/Scripts/CombatPresentation.lua:2590-2710, 4596-4716`, `Content/Scripts/EventPresentation.lua:3869-3945` | Boss 达阶段阈值、抓取、假死或击杀 | **完整原子事务（闭环 Astra F-15/17 & Carbon F-14）**：① 赫卡忒：抽 `MidPhaseWeapon`（`Content/Scripts/EnemyAILogic.lua:6317`）、写遭遇开火权限（`Content/Scripts/PresentationBiomeF.lua:84, 120`）、暗面 `H-15`；② 斯库拉：无敌/选择性清弹/倍率（`Content/Scripts/PresentationBiomeG.lua:77, 86, 92`）；③ 刻耳柏洛斯：重建 `SpawnPoints` 与并行攻击（`Content/Scripts/PresentationBiomeH.lua:391-414`）；④ 克洛诺斯：清蓝/饮品掉落、切出生点组、强传英雄+助战+**魔宠 `H-19`**（`Content/Scripts/PresentationBiomeI.lua:811-834`）、写 `ObstaclesToRestore`（`:113`）、圣殿出口 `LoadMap`（`:1550`）；⑤ 波吕斐摩斯：抓取取消武器/斧旋/冲刺（`Content/Scripts/EffectLogic.lua:553-582`），释放施 **1100 冲量**（`Content/Scripts/PresentationBiomeN.lua:39`）；⑥ 厄里斯：改时间与摩擦（`Content/Scripts/PresentationBiomeO.lua:79, 90, 168, 208`）；⑦ 普罗米修斯：仇恨锁/波次/速度忽略 + `PrometheusFireWaves/Hit`（`Content/Scripts/PresentationBiomeP.lua:613-624, 730`）；⑧ 提丰/札格柔斯：假死清重施效果 + `W-06 TyphonFakeDeathCount`、`W-11 OlympianFinalBattleAssists` + `TyphonHighDamagePhaseSkip`（`Content/Scripts/PresentationBiomeQ.lua:1748, 1754`）、`TyphonHiding`（`:2009`）、`CheckTyphonReward` 写 `W-03/W-06`（`:2400-2423`）；札格柔斯按梦境倍率复生（`Content/Scripts/EventPresentation.lua:3905-3909`） | **玩法计时器（入 `XH-03`）**：各阶段显式无敌/召唤保护窗；<br>**纯视觉可删**：沙漏裂缝、雷电风暴、聚光灯音轨、台词、`4.77s–15s` 纯播片 `wait()` | `src/hack/cutscene.lua:295-487` 全局锁死；`src/hack/seat_block.lua:51-61` 按演出名锁全席；旧表漏列上述多处写点 |
| **F1. 4 大 Hub 扣费演出 + 魔宠/徽章/点唱机/女巫炼药/退礼/双倍奖（Carbon F-09 / Fable F-06 全量补齐！）** `Content/Scripts/GhostAdminPresentation.lua:177-212` (`CauldronResourceSpendPresentation`), `Content/Scripts/CosmeticsPresentation.lua:30-78` (`PreActivateCosmeticPresentation`), `Content/Scripts/FamiliarCostumePresentation.lua:103-158` (`FamiliarCostumePurchasePresentation`), `Content/Scripts/MusicPlayerPresentation.lua:72-93, 112-180` (`MusicPlayerPurchasePreActivatePresentation`), `Content/Scripts/BadgePresentation.lua:1-93` (`BadgePurchasePresentation`), `Content/Scripts/FamiliarPresentation.lua:112-288` (`FamiliarRecruitPresentation`, `PetFamiliarFrog`, `*SpecialInteractUnlockedInHub`), `Content/Scripts/HubPresentation.lua:3994-4035, 4683-4709` (`CauldronWitchcraftPresentation`, `SpecialInteractChangeNextRunRNG`), `Content/Scripts/MetaUpgradeCardScreenPresentation.lua:424-454`, `Content/Scripts/ShrinePresentation.lua:641-694`, `Content/Scripts/EventPresentation.lua:1922-1981, 3197-3213` (`GiftPoint*RefundPresentation`, `ResourceGifted*`, `DoubleRewardPresentation`), `Content/Scripts/GiftPresentation.lua:9` (`RelationshipAdvancedPresentation`), `Content/Scripts/PresentationBiomeH.lua:833-860` (`UseFieldsRewardFinderPresentation`) | Hub 购买/招募/抚摸/退礼/双倍奖触发 | **核心经济与构建写入**：4 大购置演出执行 `SpendResource` 扣 **`P-01`**；`BadgePurchase` 写 `P-06 BadgeRank`；`FamiliarRecruit` 写 `W-04 FamiliarsUnlocked`、`PetFamiliarFrog` 写 `W-11 FrogPetRunCount`、`*UnlockedInHub` 写 `P-05 EquippedFamiliar`；`CauldronWitchcraft` 写 `W-02`/`W-18`；`ChangeNextRunRNG` 写 `W-12 NextRunSeed`；`UpdateLayoutSets` 写 `P-04 CurrentMetaUpgradeLayout`；`UpdateShrineRunDoorArrow` 写 `W-07 ActiveShrineBounty`；`MusicPlayer` 写 `W-11 MusicPlayerSongName`；`GiftPoint*Refund`/`ResourceGifted*` 执行 `AddResource` 写 `P-01`；`DoubleReward` 写 `R-05 PoseidonDoubleRewardCount`；`RelationshipAdvanced` 写 `R-06`；`UseFieldsRewardFinder` 写 `W-11` | **玩法计时器**：无；<br>**纯视觉可删**：坩埚烟雾、魔宠跳跃、装饰渐现、金币飞散音效与 `1–6` 处 `wait()` | **此前漏列**：若直接删 `*Presentation`，买东西不扣钱、魔宠不解锁、退礼不到账！全部抽离为第 2 层原子写 |
| **F2. 战斗奖励/祝福/商店/血泉/采集与钓鱼结算** `Content/Scripts/RewardLogic.lua:303-423`, `Content/Scripts/InteractLogic.lua:621-1099`, `Content/Scripts/UpgradeChoiceLogic.lua:2-111, 940-1071`, `Content/Scripts/StoreLogic.lua:619-675`, `Content/Scripts/HarvestLogic.lua:329-1042`, **`Content/Scripts/HarvestPresentation.lua:510-570, 947-1090`** (`ExorcismStartPresentation`, `FishingEndPresentation`), `Content/Scripts/EventPresentation.lua:1312-1386` (`LootPickupPresentation`) | 清房发奖或 `E_INTERACT` / `E_BOON_CHOOSE` / `E_SHOP_OP` / `E_INTERACT_RESULT` | 奖励写入 `O-01..04` 与 `M-06 requiredObjects`（`Content/Scripts/RewardLogic.lua:411`）；选祝福更新 `H-10`/`P-10`/`W-11`/`MP-07`；商店写 `M-11`/`P-01`；**`FishingEndPresentation` 执行 `AddResource` 发鱼写 `P-01`、按 4 分支时机结果更新 `R-05`/`W-11` 钓鱼成败计数（`Content/Scripts/HarvestPresentation.lua:956-1066`），钓鱼成功可回血 `H-04`（`Content/Scripts/HarvestLogic.lua:1057-1061`）**；`ExorcismStart` 写 `W-11 ExorcismSuccesses`；`LootPickup` 写 `W-18` | **玩法计时器**：钓鱼/驱魔小游戏窗口由 `E_INTERACT_RESULT` 忠实反映成败与超时，绝不默认成功；<br>**纯视觉可删**：立绘滑入、光柱、喷泉水流、`3.0s` 选单 `waitUnmodified` | 旧表漏 `Content/Scripts/HarvestPresentation.lua:947-1090` 与钓鱼 4 分支失败统计 |
| **G. 共享主线对话与私聊/送礼** `Content/Scripts/NarrativeLogic.lua:190-310, 652-772`, `Content/Scripts/GiftLogic.lua:171-216`, `Content/Scripts/HubPresentation.lua:1269-2027, 4100-5454` (`TimePasses`/`LoungeRevelry`/`BecomingCloser`/`Ghost*`/`Dora/Eris/IcarusExit`) | 触发主线/私聊/送礼边界 `E_TALK` / `E_HUB_GIFT` | 共享主线写 `MP-04`/`W-05`/`W-06`/`W-01`/`W-08`；私聊/送礼按 `itemName/amount` 扣 `P-01`、写 `P-07`/`P-08`/`H-12`（送礼短时无敌/不可选中 `Content/Scripts/GiftLogic.lua:175-181`）；Hub 剧情离场演出写 `W-18` | **玩法计时器**：无；<br>**纯视觉可删**：立绘、打字机、配音时长、`waitUnmodified` 与 `LoungeRevelry` 13 处 `wait()` | 原版 `PlayTextLines` 等配音与确认键阻塞；音频记录须走 7.2 节脱耦规则 |
| **H. 死亡回营、复活循环与噩梦** `Content/Scripts/DeathLoopLogic.lua:2-156, 268-329`, **`Content/Scripts/RoomPresentation.lua:1228-1652`** (`DeathPresentation`, 修正截断行号!), `Content/Scripts/HubPresentation.lua:105-225, 370-1043, 5558-5680` (`StartDeathLoopPresentation`, `HubPostDreamStartPresentation`, `HubPostCreditsStartPresentation`) | 全灭触发 `KillHero` 或加载 `Hub_Main` | `KillHero` 原子置 `H-08 hub_dead`、回满 `H-04/05` 并**清空保留血蓝/护甲/重置 `R-06` 骰子与天赋点**（`Content/Scripts/DeathLoopLogic.lua:136-156`）、清 `P-01 Money/RunResource`、递减/循环 `W-06` 月相、追加 `W-10`、置 `M-02=false`、`M-09(nil, "death")`；**`DeathPresentation:1622-1623` 写 `W-11 NightmaresOccurred` 与 `W-18 NightmareOccurred`**；`StartDeathLoop` 置 `M-09="Hub_Main"`、推进 `W-02/W-09`、**瞬时解除 `H-17`**；`HubPostCredits` 执行 `AddResource` 写 `P-01` | **玩法计时器**：无；<br>**纯视觉可删**：死亡慢放、`DeathEscapeVFX`、22 处 `wait()`、血池爬出动画与 **`NotifyOnPlayerInput("ReattachCameraOnInput")`** | `Content/Scripts/DeathLoopLogic.lua:278-285` 等玩家按键回挂镜头才解锁控制权（D136 R14-R21 灾难根因）；`src/hack/cutscene.lua:647-670` 锁全图 |
| **I. 闪回、记忆插画、试炼/梦境结算与区域地图** `Content/Scripts/FlashbackPresentation.lua:2-76, 214-356, 489-539, 662-743, 788-828`, `Content/Scripts/BiomeMapPresentation.lua:1-397`, `Content/Scripts/PresentationBiomeI.lua:1061-1160` (`DreamBedPresentation`), `:2048-2071`, `Content/Scripts/UIPresentation.lua:185-335`, **`Content/Scripts/BountyPresentation.lua:118-153`** (`EndBountyRunPresentation`), **`Content/Scripts/DreamRunPresentation.lua:249-291`** (`EndDreamRunPresentation`), `Content/Scripts/EventPresentation.lua:3856, 3946-3950`, `Content/Scripts/RoomPresentation.lua:1836-1882` | 闪回、跨区、梦境、试炼结算或幕间触发 | 闪回置 `M-09.inFlashback`、临时替换 `H-09`（`Content/Scripts/FlashbackPresentation.lua:697-700`）、写 `W-18`、`ConcludeFlashback` 置 `M-09(nil, "flashback_end")` 并 `LoadMap`；`DreamBedPresentation` 写 `W-03` 世界钥匙与 `W-18 InDreamState`；`EndBountyRun` 写 **`R-01 BountyCleared=true`** 与 `R-04 ActiveBiomeTimer=false`；`EndDreamRun`/`EndEarlyAccess`/`HideGameplayTimers` 关 `R-04` 计时器；`BiomeMap` 写 `W-11 BiomeMapRecord`；`Interstitial`/`PostEpilogue` 写 `W-16` | **玩法计时器**：无；<br>**纯视觉可删**：**67s** `ShowMemorySequence`、**43s** 复原插画、7.45s 幕间字幕、地图动画与全部播片 `wait()` | 旧表漏 `EndBountyRun`/`EndDreamRun`/`DreamBed`/`PostEpilogue`；`cutscene.lua` 锁全图等播完 |
| **J. 通关结算与真结局片尾** `Content/Scripts/RunClearLogic.lua:1-121, 241-254`, `Content/Scripts/PresentationBiomeI.lua:2198-2214` (`DeathAreaRestoredToCreditsPresentation`), `:2307-2475` (`SetupEndingCredits`/`EndingCreditsPresentation`/`SpawnCredit`/`EndCreditsExitTimer`) | 击败终局 Boss 离开终局房或真结局片尾完成 | `OpenRunClearScreen` 幂等提交 `R-01`/`W-10`/`W-16`（禁止重复打开重计通关）并管理 `MP-06`；**`EndCreditsExitTimer`（`Content/Scripts/PresentationBiomeI.lua:2465-2472`）原子写入 `R-01 PlayedTrueEnding=true`、`W-06 ReachedTrueEnding=true`、`W-19` 解锁日月雕塑永久购买资格，并执行 `Kill(hero)` 触发死亡回营链** | **玩法计时器**：无；<br>**纯视觉可删**：结算印章面板、飞舟星空与耗时数分钟的 `SpawnCredit` / `CreditsData.SongDuration` 滚动字幕 | `src/hack/authlean.lua:108-133` 仅跳过 `SpawnCredit` 未解耦 `EndCreditsExitTimer` 的 `wait(SongDuration)` 与 `W-19`/`Kill` 链 |

### 7.2 音频叙事副作用硬脱耦契约（闭环 Opus F-04）

零售脚本 `Content/Scripts/AudioLogic.lua:840-875` 仅在底层音频引擎返回 `if playedSpeechId > 0 then` 时才写入 `CurrentRoom.SpeechRecord`、`GameState.SpeechRecord`、`CurrentRun.SpeechRecord`、`PlayedRandomLines`、`SpeechRecordContexts` 并触发 `OnLinePlayedSomething` 与 `PlayedThreadedFunctionName`！因此**在未改造的原版引擎中，$\partial T/\partial \mathcal{V}_{\text{audio}} \neq 0$**（禁用音频直接破坏 `P-08`/`M-08`/`W-16` 演进）。
- **规范脱耦契约（升格为第 2 层必选语义，非 debug 开关）**：
  1. 在第 2 层核心核 $T$ 中，一条语音是否被记录为“已播放”定义为**仅依赖 $(\mathcal{S}_{\text{Markov}}, \mathcal{K})$ 的确定性逻辑规则**：只要台词资格校验通过且被选中，`T` 立即确定性写入 `SpeechRecord` / `PlayedRandomLines` / `SpeechRecordContexts` 并调度 `OnLinePlayedSomething`（若需等待台词结束触发后续剧情回调，则按静态 $\mathcal{K}$ 语音元数据表推入 `XH-03` 的 `audio_cue_done` 计时器，绝不依赖 C++ 声卡句柄 `playedSpeechId > 0` 或音频设备回调）；
  2. 第 3 层音频投影 $f_{\text{audio}}$ 仅只读订阅该逻辑事件并在有声客户端播放声音；无声/无头模式下 100% 保持同构演进。

### 7.3 定理 7.1（零视觉 + 零 I/O 自发演进与模逻辑时间重参数化同构定理）严格重证

针对 Round-1 审计指出的三处漏洞（Astra F-16、Opus F-03/04、Fable F-07），现给出无逻辑漏洞的严格重证：

- **比较对象明确定义**：比较的是**同一套经 D137 改造后的第 2 层核心核 $T$** 在两种外挂组合下的运行轨迹：
  - **无头零视觉内核 $\mathcal{M}_0$**：$\mathcal{V} \equiv \varnothing$（第 3 层整层删除）、物理外设删除、所有表 7.1 纯视觉 `wait()` 归零、所有玩法计时器由 `XH-03` 统一推进、音频按 7.2 节确定性脱耦；
  - **完整视觉有头运行时 $\mathcal{M}_{\text{full}}$**：挂载同一核心核 $T$ + 任意帧率第 3 层投影 $\mathcal{V}=f(\mathcal{S}_{\text{obs}}, \Delta\mathcal{S}; \mathcal{K})$ + 任意第 1 层边界源 $\Phi_{\text{src}}$，**并规定相同的 `MP-05` 显式协议订阅集与截止时间（绝不因“无头”就偷偷改写 $T$ 的暂停逻辑！）**。
- **证明（三命题）**：
  1. **命题 1（自由边界 $\mathcal{B}_{\text{ext}} \equiv \varnothing$ 下的无死锁自发演进与合法静息）**：
     - 若 $\mathcal{S}_{\text{Markov}}(0)$ 处于**有敌活跃战斗态**，仅步进 $\Delta t > 0$，自治动力学按确定链推进：时钟 `W-13`/`R-04` 与玩法计时器 `XH-03` 步进 $\to$ 波次刷怪 `E-*` 与 AI `XH-02` 生成敌弹 `PR-*` $\to$ 伤害/DOT/死里逃生三分支（含 1.46s `XH-03` 窗）消耗 `H-06`/`H-04`/`H-07` $\to$ 全灭执行 `KillHero` 原子事务 $\to$ 切入 `Hub_Main` 瞬时解除 `H-17`（零 `ReattachCameraOnInput` 阻塞）进入可响应静息态；
     - 若 $\mathcal{S}_{\text{Markov}}(0)$ 处于**安静非敌对态**（`Hub_Main`、已清房、纯商店房），系统仅推进逻辑时钟 `W-12`/`W-13` 并停留在可响应任意后续 $\mathcal{B}_{\text{ext}}$ 的**合法静息态**（明确区分“合法静息”与“被视觉回调卡死的死锁”）。
  2. **命题 2（与原版实机的细化关系 — 玩法保真）**：原版演出中一切夹带玩法无敌/召唤保护/冷却的等待（如 Charybdis 9.0s、死里逃生 1.46s）均被保留为 `XH-03` 显式逻辑计时器；仅零状态语义的镜头/淡入淡出/配音/67s 记忆/43s 插画/片尾字幕被移至第 3 层，因此 $T$ 与原版在剥离纯视觉时间轴后**模逻辑时间重参数化（modulo logical-time reparameterization）保持离散语义轨迹等价**。
  3. **命题 3（$\mathcal{M}_{\text{full}}$ 与 $\mathcal{M}_0$ 逐拍状态严格同构）**：在相同初始完整马尔可夫态 $\mathcal{S}_{\text{Markov}}(0)$、相同逻辑步序列 $\{\Delta t_k\}$ 与相同语义边界交付序列 $\{\mathcal{B}_{\text{ext}}(t_k)\}$ 下：
     - 由 1.2 节单向门禁与 7.2 节音频脱耦，第 3 层 $\mathcal{V}(t_k)$ 既不写 $\mathcal{S}_{\text{Markov}}$ 也不阻塞 $T$；
     - 由 1.2 节统一预测器契约 $P_p$ 与公理 A1，不同输入源产出相同 $\mathcal{B}(t_k)$ 时触发完全同一转移；
     - 由定理 1.3a（完整 $\mathcal{S}_{\text{Markov}}=(\mathcal{S}_{\text{rep}}, X_h)$ 零隐自由度），数学归纳法立得 $\forall k \ge 0,\; \pi_{\mathcal{S}_{\text{Markov}}}(\mathcal{M}_{\text{full}}(t_k)) \equiv \mathcal{M}_0(t_k)$。$\blacksquare$

---

## 第 8 节：第 2 层双向 Lens Wrap 契约、副作用足迹矩阵与 C++ Engine Leaf 离线验证层

> **Round-1 重大数学纠偏（4/4 审计共识：Astra F-18、Opus F-13/14、Carbon F-10、Fable F-04）**：
> 彻底删除形式不良定义的“偏导雅可比 $J=\partial\mathbf{u}/\partial\mathbf{q}$”与被 `KillEnemy` 证伪的“稀疏块对角矩阵”比喻，以及“把战斗 Wrap 换成空 Lua 表就能跑战斗核心”的虚假宣称。改用可自动化属性测试验证的**双向偏函数 Lens 定律 + 真实副作用足迹矩阵 + C++ Engine Leaf 离线验证层契约**。

### 8.1 双向偏函数 Lens 形式化（严格分离 `restore` 与 `command`）

设原版杂糅引擎态为 $u \in \mathcal{U}$，干净独立状态为 $q \in \Omega$。极薄 Wrap 层由**观测投影 `get`** 与**两类受控写入算子**构成：
- **观测算子**：$\text{get}: \mathcal{U} \to \Omega$（无副作用只读投影，自动过滤 $\mathcal{V}$ 与 $\mathcal{D}$）；
- **幂等状态恢复算子（仅用于存档加载/重连重建，严禁重触发增量玩法副作用！）**：$\text{restore}: \mathcal{U} \times \Omega \to (\mathcal{U}',\; \text{err}?)$
  - 典型反例修复（Astra F-18）：`Content/Scripts/UpgradeLogic.lua:633-655` 的 `ProcessHeroTraitChanges` 在重放时会对 `Content/Scripts/TraitData_Lob.lua:35-39` 重复执行 `AddAmmo` 或删除回蓝源！因此 `restore` 必须采用**直写终态属性 + 幂等派生缓存刷新**，绝不重跑一次性增量钩子；
- **单次玩法事务算子**：$\text{apply}: \mathcal{U} \times \text{Cmd} \to (\mathcal{U}',\; \Delta q,\; \text{err}?)$（显式返回引擎拒绝错误，如 `AddEffectBlock` 免疫拒绝 `ApplyEffect` 或导航网格钳位 `Teleport`）。
- **三条可机测 Lens 属性定律**（用于离线 Property-Based Testing）：
  1. **GetPut（零副作用写回）**：$\text{restore}\big(u,\; \text{get}(u)\big) = (u,\; \text{ok})$；
  2. **PutGet（带显式错误域的读后一致）**：若 $\text{restore}(u, q) = (u', \text{ok})$，则 $\text{get}(u') = q$；若引擎拒绝，必须显式返回 `err` 而非静默吞错；
  3. **PutPut（幂等覆盖律）**：$\text{restore}\big(\text{restore}(u, q_1), q_2\big) = \text{restore}(u, q_2)$（保障断线重连重试 100% 幂等，不会多加一颗骷髅弹）。

### 8.2 真实副作用足迹矩阵（Side-Effect Footprint Matrix — 如实披露跨域耦合）

| 原版核心操作 / 事务 | 主目标 DOF | **真实跨域写入足迹（诚实暴露非块对角耦合）** | 隔离事务封装策略 |
|---|---|---|---|
| `KillEnemy` (`Content/Scripts/CombatLogic.lua:2845-2919`) | `E-03.alive=false` | 同步写入 **域 C** `W-11 EnemyKills/WeaponKills`（`:2908, 3905`）、**域 B** `R-05`、清房检查触发 **域 C** `W-08 QuestStatus`（`Content/Scripts/RoomLogic.lua:2920`） | 归口为单一 `T` 原子死亡事务，由 $T$ 统一产出全部派生增量 $\Delta q$，Wrap 只做顺序落地 |
| `AddTraitToHero` / `ProcessHeroTraitChanges` (`Content/Scripts/UpgradeLogic.lua:633-655`) | `H-10` | 可改写 **域 A** `H-04/05/06/13`（如 `AddAmmo`、删回蓝源）、触发 `CheckQuestStatus` 写 **域 C** `W-08`（`Content/Scripts/TraitLogic.lua:890`） | `apply`（首次获得）执行一次增量；`restore`（重连重建）跳过增量钩子直接恢复 `H-04/05/06/10/13` 终态 |
| `SpendResource` / `AddResource` (`Content/Scripts/ResourceLogic.lua:95`) | `P-01` / `W-03` | 触发 `CheckQuestStatus` 写 **域 C** `W-08`；购买钉选物品写 `P-01 StoreItemPinsPurchased`（`:728-736`） | 从 4 大 `*Presentation.lua` 抽离到第 2 层事务，统一记账并检查任务 |
| `KillHero` (`Content/Scripts/DeathLoopLogic.lua:2-156`) | `H-08` | 跨 4 域同步改写 `H-04/05/06/11`、`R-06`（骰子/天赋点）、`P-01`、`W-06/10/11`、`M-02/09`、`MP-08` | 封装为不可分割的夜终原子切换事务，剥离 `DeathPresentation` 与 `ReattachCameraOnInput` |
| `EndCreditsExitTimer` (`Content/Scripts/PresentationBiomeI.lua:2465-2472`) | `W-06` | 同步改写 `R-01 PlayedTrueEnding`、`W-19` 永久雕塑解锁，并调用 `Kill(hero)` 连锁触发 `KillHero` | 抽离为片尾终结原子事务，绝不省略经济解锁与死亡链 |

### 8.3 面向 v0.2.0 离线验证层的 C++ Engine Leaf API 契约（340 个原版叶函数三分类）

明确划清**两类离线验证边界**，彻底修正旧版“空内存表跑战斗核心”的空头支票（对齐仓库已有实践 `tests/boss_stock.lua:1-7`）：
1. **纯离线零引擎 100% 闭环域**（纯 `lua`/`luajit`/`texlua` 毫秒级全量回归，无需游戏进程）：叙事/对白（`W-05/06/08/16`, `P-07/08`, `MP-04`）、构建/祝福/星途（`H-10/14`, `P-02..05`, `MP-07`）、经济/商城/花园/坩埚（`P-01`, `W-01..04/07/09`, `M-11`）、多人协调与 3-Lane 传输协议（`MP-01..10`）。
2. **战斗域离线验证契约（零售 Lua + 确定性 Leaf-2 引擎替身 + 实机 Trace-Oracle 校准）**：机械扫描零售全部非 Data 脚本共得 **340 个**未在 Lua 定义的大写 C++ 原生函数，严格分为三类契约：

| Leaf 分类 | 机械扫描数量 | 代表性 C++ 原生叶函数（全部实扫验证） | 离线验证层契约与实机对标规则 |
|---|---:|---|---|
| **Leaf-1：外设/配置查询（第 2 层 $T$ 严禁调用！）** | **9** | `IsControlDown`, `NotifyOnControlPressed`, `NotifyOnControlReleased`, `NotifyOnPlayerInput`, `GetCursorWorldLocation`, `TeleportCursor`, `Rumble`, `GetConfigOptionValue("UseMouse")`, `SetConfigOption`（`FlipMapThings` 仅允许在 `LoadMap` 前由 Wrap 注入 `M-02`） | 仅允许存在于第 1 层 $\Phi$ 与第 3 层本地 UI；**在离线验证层中一旦被核心逻辑 $T$ 调用立即 `error()` 抛错，充当机械越界探针！** |
| **Leaf-2：确定性状态/几何/物理/武器/效果 Oracle** | **219** | `SpawnUnit`, `SpawnObstacle`, `Destroy`, `Teleport`, `Move`, `Stop`, `Halt`, `ApplyForce`, `ApplyUpwardForce`, `GetLocation`, `GetZLocation`, `GetAngle`, `GetAngleBetween`, `GetDistance`, `GetClosest`, `GetClosestIds`, `GetIds`, `GetIdsByType`, `IsAlive`, `IsLocationBlocked`, `SetUnitProperty`, `SetThingProperty`, `SetWeaponProperty`, `GetWeaponDataValue`, `RunWeaponMethod`, `CreateProjectileFromUnit`, `ExpireProjectiles`, `ApplyEffect`, `ClearEffect`, `AddEffectBlock`, `AddInputBlock`, `RemoveInputBlock`, `UseableOn`, `UseableOff`, `NotifyWithinDistance`, `AttachLua`, `LoadPackages` | 离线验证层提供最小确定性几何/属性/计时器模型运行真实零售 Lua（`CombatLogic`/`WeaponLogic`/`EncounterLogic`），并用 **实机录制 Trace-Oracle**（记录实机 `(\mathcal{S}_{\text{Markov}}(t_k), \mathcal{B}(t_k), \text{Leaf-2 调用→返回值})`）离线重放校验逐拍状态哈希 100% 一致！ |
| **Leaf-3：纯视听/UI/调试 No-op Sink** | **112** | `PlaySound`, `StopSound`, `SetSoundCueValue`, `SetAnimation`, `CreateAnimation`, `StopAnimation`, `SetAnimationFrameTarget`, `SetAlpha`, `SetScale`, `SetColor`, `Flash`, `Shake`, `ShakeScreen`, `PanCamera`, `FocusCamera`, `LockCamera`, `AdjustZoom`, `FadeIn`, `AdjustColorGrading`, `AdjustFullscreenBloom`, `AdjustRadialBlurStrength/Distance`, `CreateTextBox`, `ModifyTextBox`, `AngleTowardTarget`, `SetGoalAngle`, `AdjustZLocation`, `DebugPrint`, `DebugAssert` | 离线验证层全部置为 `void` / 返回不透明句柄（音频叙事已按 7.2 节脱耦，绝不读回音频句柄决定玩法），验证删除整层对 $\mathcal{S}_{\text{Markov}}$ 零影响 |

---

## 第 9 节：H2T 代码库差距矩阵、全依赖闭合清理清单与三大 Bug 实证归因

### 9.1 缺失或错误的自由度与传输差距矩阵（P0–P2）

| 优先级 | 闭包 / 系统项 | 现状缺陷描述 | 精确仓库代码位置 (`File:Line`) | 实机故障表现 |
|---|---|---|---|---|
| **P0** | **3-Lane 传输与 ACKed-Baseline 缺失（HoL + 不可靠丢包崩坏）** | TCP 与 Steam SDR 全塞入单可靠流；`src/protocol/bin_wire.lua:11-16, 679-800` 单状态顺序差分丢 1 包即全流失步；`src/client/view.lua:120-135, 390-420` 缺不可靠丢包分位数缓冲与网络 LOD | `src/net/tcp.lua:24, 180-272`、`src/net/steam_transport.lua:99, 300`、`native/steam-bridge/steam_bridge.hpp:507`、`native/steam-bridge/steam_abi.hpp:69-74, 161, 347`、`src/protocol/bin_wire.lua:11-16, 679-800`、`src/client/view.lua:120-135, 390-420` | 216KB `hubStream` 阻塞战斗 0.5–5.1s；5% 丢包下 ~27% 时间冻结；切真不可靠通道丢 1 包即永久失步 |
| **P0** | **队列空洞丢可靠帧（Bug 1A 主因）** | 部分写提前 `return` 留下前导 `nil` 空洞，后续 `#queue` 追加/遍历错位静默覆盖/丢弃可靠帧 | `src/net/tcp.lua:148, 169, 197, 258, 266-268`、`src/net/steam_transport.lua:272, 312` | 背压下必现 `bin bad string id` / `bin delta base mismatch` 断连（Fable 复现 124/150） |
| **P0** | **`M-02` `Flipped` & `M-03` `Encounter`** | 协议无 `flipped` 字段；客端 `Gate.minimalRoom` 硬编码 `Flipped=false` 与假遭遇名 | `src/protocol/messages.lua:289`、`src/hack/guest_gate.lua:1510-1512, 1557` | 镜像房碰撞反转撞空气墙、漏预载敌怪 `.pkg` |
| **P0** | **`H-01`/`E-02` 动量与延迟命中模型缺失** | 采用权威虚拟手柄算位移+客端拉扯；无 `E_HIT`/`E_HURT` 与 `E-02` 动量 | `src/client/own_seat.lua:288-401`、`src/client/play.lua:275-289`、`src/hack/input_route.lua:73-175` | 80ms 公网闪避重叠率暴跌至 43%、200ms 归 0%、击退重连停滞 |
| **P0** | **`E-05`/`H-11`/`E-04`/`H-12`/`E-11`/`H-20`** | 全量状态效果、免疫标志集、16 帧冲刺无敌、动态增减伤修饰器彻底缺失 | `src/protocol/messages.lua:276-277, 333`、`src/hack/world_view.lua:905-924, 1140-1157` | 客端无 Debuff 层数/减速/护甲/无敌与增减伤态 |
| **P1** | **`H-10`/`H-14`/`M-04`/`M-11`/`M-12`/`H-16`/`H-18`/`W-09`** | 漏词条随机倍率/`OnExpire`/蜘蛛甲、漏星途二维图、漏 `ChallengeEncounter`/特殊遭遇/商店/船舵、漏 `GlobalCooldowns`/首击、漏黑衣 LIFO 栈、漏伤害队列、漏混合种子 `OutcomeKey` | `src/gameplay/seat_config.lua:64-75`、`src/hack/world_view.lua:1140-1218`、`src/hack/h2t_save.lua:103-106` | 重连/房内重建或混沌/星途/商店/挑战遭遇直接分叉 |
| **P1** | **`E-03`/`H-06`/`H-07`/`H-08`/`O-01..04`** | 普通怪黄甲/盾缺失、`LastStands` 降维整数、`lifeState` 降维布尔、物件枚举 `src/protocol/messages.lua:269`（5 值）与 `src/protocol/bin_wire.lua:51-54`（8 值）冲突且缺 `O-04` 元数据 | `src/protocol/messages.lua:269-270`、`src/protocol/bin_wire.lua:48-55`、`src/hack/world_view.lua:1065-1093, 1148-1218` | 精英甲盾不可见、门牌/价格/份额缺失 |
| **P1** | **`W-14`/`P-09`/`W-15`/`W-12`/`W-13`/`MP-09`** | 漏混沌试炼备份 `StoredGameState`、`CodexStatus`、`RevisionFirstSave`、完整 `NextSeeds`、`room.buy` 白名单 | `src/hack/h2t_save.lua:103-106, 194-196`、`src/protocol/messages.lua:289` | 试炼存档丢配装、重启丢图鉴与版本元数据 |

### 9.2 全依赖闭合「零历史包袱清理与迁移清单」（机械扫描 49 文件，零断链）

使用统一正则机械扫描仓库 `src/`、`native/`、`launcher/`、`tools/` 全部 49 个引用旧按键/摇杆/虚拟手柄/鼠标覆写的文件（闭环 Carbon F-16、Fable F-14、Astra F-21），确保删除后**零残留 `import` 断链**：

| 处置类别 | 精确仓库文件路径清单（49 文件全闭合） | 依赖闭合与迁移说明 |
|---|---|---|
| **整块删除（C++ 虚拟手柄与外设窃取层，7 文件）** | `native/host-input/local-device.hpp`、`active-sample-core.hpp`、`active-sample-runtime.hpp`、`observe-sampler-candidate.hpp`、`observe-sampler-core.hpp`、`observe-sampler-lua.hpp`、`observe-sampler-runtime.hpp` | **无手柄多席创建硬约束（Astra F-21）**：当前 `native/host-input/secondary-owner.hpp:253, 292` 在 `join()` 中依赖 `fixed pads` 标志位与 `secondary controller slot`；删除虚拟手柄采样器时，必须同步剥离 `native/host-input/secondary-owner.hpp:250-298` 对 `fixed pads` / controller slot 的前置耦合，提供纯无设备 2–4 席 `PlayerUnit` 创建/武器切换/命中/回收原生原语并单测验收！ |
| **整块删除（Lua 按键/边沿/假瞄准/演出镜像层，11 文件）** | `src/protocol/actions.lua`、`src/client/input.lua`、`src/client/local_seat.lua`、`src/authority/input_edges.lua`、`src/hack/host_input.lua`、`src/hack/guest_input.lua`、`src/hack/aim.lua`、`src/hack/pres_mirror.lua`、`src/client/pres_mirror.lua`、`src/hack/authlean.lua`、`src/hack/room_intro.lua` | 彻底消灭原始按键掩码、边沿展开、强制 `UseMouse=false`、视觉原语镜像与“吞画图但保留演出 `wait()`”半成品 |
| **核心重构迁移（生产运行时 18 文件，消除所有断链 `import` 与源特判）** | `src/hack/input_route.lua`（仅保留语义锁注册表迁移出）、`src/client/own_seat.lua`（删全部拉扯/`pausePadDriving` 重写为极简 `tpEpoch`+外力接收器）、`src/client/play.lua`（删 `isAiLocked`/`ReadLocalInput`/`SubmitLocalPad`）、`src/client/guest.lua`（删 `aiLocked`/`human-native`/`needsLocalPad`/`SampleLocalControls`）、`src/client/ai_companion.lua`（从 `protocol/actions.lua` 按键掩码迁至第 1 层 $\Phi_{\text{ai}} \to P_p$）、`src/client/agent_bridge.lua`（删 `hack/aim` & `protocol/actions`，改输出标准 $\mathcal{B}(t)$）、`src/authority/server.lua:11-12, 739, 791`（删 `NATIVE_SECONDARY`/`input_edges`）、`src/reload.lua:118`（删 `ReadLocalInput` 迁移）、`src/hack/puppet.lua:373`（删 `AllowControlHotSwap` 特判）、`src/hack/game.lua:8-69`、`src/hack/guest_gate.lua:1165-1172`、`src/hack/exit_door.lua:5`、`src/hack/menu.lua:63`、`src/hack/seat_bind.lua:6`、`src/hack/seat_block.lua:29, 51-120`、`src/hack/seat_context_game.lua:6`、`src/hack/seat_nav.lua:27, 170-192`、`src/hack/seat_use.lua:35`、`src/hack/seat_world.lua:56`、`src/dev/console.lua:1`、`src/dev/status.lua:4`、`src/protocol/messages.lua`、`src/protocol/bin_wire.lua`、`src/hack/cutscene.lua`、`src/client/cutscene_play.lua`、`src/client/room_intro.lua` | 全部清理对被删模块的 `import`，实现严格三层边界；`native/live-pause/live_pause_hooks.hpp:37, 199, 202` 与 `native/live-pause/live_pause_loader_bind.hpp:51` 中 `UseMouse` 仅用于本地暂停 UI 光标，严禁反向介入第 2 层 |
| **启动器与工具链同步迁移（13 文件）** | `launcher/crates/h2t-core/src/room.rs:610, 673`（移除 `/AllowControlHotSwap=false` 强锁）与 `launcher/crates/h2t-core/tests/core_tests.rs:3571-3582`；AI 玩家与测试夹具：`tools/player/run_dual_brain.py:72, 1616`、`tools/player/cli.py:56-57, 1064`、`tools/player/party_inspector.py:351, 1314`、`tools/bots/bots.py:22-29`、`tools/testpkg/own_input.lua`、`tools/testpkg/authority.lua`、`tools/testpkg/init.lua`、`tools/testpkg/seatnav.lua`、`tools/dual/aim.lua`、`tools/dual/authority-probe.lua`、`tools/dual/guest-probe.lua` | 全部从 `BUTTON_BITS` / `SubmitLocalPad` 迁移至统一标准边界原语 `E_POSE`/`E_ATK_*`/`E_HOLD`/`E_INTERACT`，彻底闭合工具链依赖 |

### 9.3 三大实机隐藏 Bug 实证归因（全面修正 Round-1 失真根因）

#### Bug 1：`Hub_Main` / 背压下 TCP/SDR 协议失步断连（**全面重写，撤回被证伪旧链**）
> **纠偏说明**：Round-1 将根因误归结为“旧 `snap2(T1)` 定义新串被 `supersede` 摘除后 `ev2(T1)` 引用失效”。Opus（`F-15`）、Carbon（`F-17`）与 Fable（`F-05`，0/750 触发）共同证伪了该链条——因为 `src/authority/server.lua:1129` 已有 `or view.binHasNewStr` 将带新字符串的快照标为不可驱逐的 `"snap2_sync"`。经实证与 124/150 确定性复现，**真实根因包含两条叠加缺陷**：
- **根因 1A（主因，确定性复现 `bin bad string id` 与 `bin delta base mismatch`）**：
  1. `src/net/tcp.lua:258` 发完队首帧后执行 `queue[self.head] = nil` 并递增 `self.head`；
  2. `src/net/tcp.lua:266-268` 当网络背压发生**部分写（`count < total`）**时直接 `return`，不压实队列，于是在数组头部留下 `nil` 空洞；
  3. 随后的 `src/net/tcp.lua:197`（`queue[#queue + 1] = ...`）与 `:148, 169`（`for index = head, #queue`）对**带前导 `nil` 空洞的 Lua 表求 `#queue`**——Lua 长度算子对稀疏数组返回值不确定，导致新入队的可靠帧被写到 `head` 之前或覆盖已有槽位，造成可靠帧静默丢失/乱序，客户端在 `src/protocol/bin_wire.lua:165`（`bin bad string id`）或 `:951`（`bin delta base mismatch`）立即断连！
  4. `src/net/steam_transport.lua:272, 312` 复用同一份 `queue[self.head] = nil` + `#queue` 队列实现，完全同源中招！
  - **根治方案**：发送队列改为显式 `head`/`tail` 整数指针（严禁对队列用 `#`），并建立含“部分写（几十字节截断）”的自动化模糊回归测试。
- **根因 1B（编码器有状态污染与降级漏洞，Carbon `F-17` 实证）**：
  1. `src/authority/server.lua:933-939`：第 933 行先调用 `BinWire.encodeEv2(self.binEnc, message)` 将新字符串就地写入共享 `self.binEnc.strList` / `strToId`；当第 934 行判定 `#encEv > Codec.MAX_BYTES` 走第 937–939 行 `WorldView.split` 分片重编码时，所有分片的 `pendingStrings` 已变空（`hasStr=false`），线上分片必然引用未下发的字符串 ID！
  2. `src/authority/server.lua:1129`：当 `hasQueued == true` 且 `view.binHasNewStr == false`（例如跨房重置 `resetState` 首帧无新实体，或新入局 peer 恰好滞留旧快照）时，本应不可丢弃的关键帧被降级为可覆写的 `"snap2"`。
  - **根治方案**：第 3.4 节 **3-Lane 完全正交编码上下文**（Lane 0 自描述事件与 Lane 1 Per-Peer ACKed 基线彻底解耦，禁止先污染字典再分片）。

#### Bug 2：客端 `Flipped = false` 硬编码与假 `Encounter` 漏预加载敌人 `.pkg`（修正机制链）
- **精确代码链（修正 Opus F-16 & Astra F-20）**：
  1. `src/hack/guest_gate.lua:1510-1512` 的 `Gate.minimalRoom` 硬编码 `Flipped = false` 与 `Encounter = { Name = "H2TGuestView" }`，经 `:1557` 传入客户端 `StartRoom`（注：`:554` 的 `cloneIsolated(room, nil, { Encounter = {} })` 仅在 `out.Encounter == nil` 时补默认值，不覆写已有表）；
  2. 原版 `Content/Scripts/RoomLogic.lua:4362-4369` 先按出入口门向决定 `Flipped`、余者按 `FlipHorizontalChance` 抽取（部分房间如 `Content/Scripts/RoomDataF.lua:1052` 概率为 0，非笼统恒定 50%），再于 `Content/Scripts/RoomLogic.lua:173-175` 设置 `FlipMapThings`；
  3. 原版 `Content/Scripts/RoomLogic.lua:1595-1613` 在 `Encounter.Spawns` 为空时仍会加载英雄 Trait 资源包，但完全跳过本房敌人与 Boss `.pkg` 预载与 `EncounterSpecificDataOverwrites`（`:1070-1073`）。
  - **根治方案**：将 `M-02`（`Flipped`）与 `M-03`（真实 `Encounter.Name` + `Spawns` 列表）作为进房前必达元数据在 `LoadMap` 前注入客户端。

#### Bug 3：`native/host-input/local-device.hpp` 基址回退差异（修正条件归因）
- **精确代码链（修正 Astra F-20）**：`native/host-input/local-device.hpp:94-95`（`read_foreground_mouse_world`）未像同文件 `:135-137` 那样在 `h2t_observe::game_base == 0` 时回退至 `GetModuleHandleW(nullptr)`；当 `native/host-input/observe-sampler-candidate.hpp:182` 未执行初始化时，鼠标采样静默返回 `false`（属条件触发，而非无条件永久失效）。废除原始外设采样并删除整份 `local-device.hpp` 后根除。

### 9.4 违宪代码整改清单（`V-01..V-09`，供四模型逐条机械核验）

| 编号 | 违宪类别 | 精确代码位点 (`File:Line`) | D137 强制整改方案 |
|---|---|---|---|
| `V-01` | 权威睡纯视觉 `wait()` | `src/hack/authlean.lua:1-12, 62-133` | 整文件删除；权威对表 7.1 纯视觉等待归零，仅玩法计时器保留入 `XH-03` |
| `V-02` | 视觉屏障反向锁死权威 | `src/hack/cutscene.lua:17, 295-487, 574-670`、`src/client/cutscene_play.lua:1-21` | 移除渲染回调锁权威；`MP-05` 仅按显式协议订阅运行且零视觉下不篡改 `T` 语义 |
| `V-03` | 原版 82 个 `*Presentation` 夹带写状态 | 第 7.1 节全部 82 函数（含 4 处 Hub 扣费、`FishingEndPresentation`、`ChronosPhaseTransition`、`TyphonFakeDeathTransition`、`EndCreditsExitTimer`、`DeathPresentation:1228-1652` 等） | 逐一抽离原子状态事务至第 2 层，剥离纯视觉外壳 |
| `V-04` | 视觉输入回调锁死复活控制 | `Content/Scripts/DeathLoopLogic.lua:268-287`、`Content/Scripts/HubPresentation.lua:105-225` | 权威进 `Hub_Main` 瞬时置 `M-09` 并解 `H-17`，永不等 `ReattachCameraOnInput` |
| `V-05` | 演出名列表驱动全员输入锁 | `src/hack/seat_block.lua:51-119` | 解绑演出名与 `H-17`，仅真正玩法约束写 `H-17` |
| `V-06` | 纯视觉镜像进状态信道 | `src/hack/pres_mirror.lua:1-58`、`src/hack/room_intro.lua:317-340`、`src/protocol/messages.lua:289, 362-432` | 整块删除 `pres_mirror.lua`/`room_intro.lua` 与协议视觉字段 |
| `V-07` | 输入源特判（一票否决项） | 9.2 节全部 49 文件（`play.lua`/`guest.lua`/`aim.lua`/`input_route.lua`/`own_seat.lua`/`local_seat.lua`/`ai_companion.lua`/`agent_bridge.lua`/`local-device.hpp`/`tools/player/*` 等） | 统一归口第 1 层 $\Phi \to$ 同构预测器 $P_p \to$ 标准 $\mathcal{B}(t)$，内核零源分支 |
| **`V-08`** | **零售内核直接读鼠标/按键与音频句柄** | `Content/Scripts/SpellLogic.lua:1865, 1953-1957` (`ForceLaserFacing`)、`Content/Scripts/PowersLogic.lua:1537-1677, 2973` (`SelfCastBoon`)、`Content/Scripts/HarvestLogic.lua:638, 905-906, 1136`、`Content/Scripts/AudioLogic.lua:840-875` | 按 6.3 节改消费 `E_HOLD`/`E_AIM_TARGET`/`E_INTERACT_RESULT`；音频记录按 7.2 节确定性脱耦；Leaf-1 在离线验证层调用即抛错 |
| **`V-09`** | **单可靠流 HoL 与队列空洞丢帧** | `src/net/tcp.lua:148, 169, 197, 258, 266-268`、`src/net/steam_transport.lua:99, 272, 300, 312`、`native/steam-bridge/steam_bridge.hpp:507`、`src/authority/server.lua:933-939, 1129` | 队列改显式 `head`/`tail`；升级为第 3.4 节正交 3-Lane（Steam `ConfigureConnectionLanes` + TCP 独立 bulk 限块） |

---

## 第 10 节：面向 Astra / Opus / Carbon / Fable 四模型二轮核验的诚实对抗自证表（`Q1–Q15`）

> 每条自证均如实披露 Round-1 已证伪与已修正项，并给出**可独立自动化复现的验收断言**，绝不做循环论证或伪自证：

| # | 核心对抗质询 | Round-1 审计结果与 Round-2 诚实闭环自证 |
|---|---|---|
| **Q1** | **`IsDead` 与 `Health <= 0` 是否冗余？`H-08` 应取几值？** | **已修正（闭环 Fable F-11 & Astra L145）**：原版 `Content/Scripts/DeathLoopLogic.lua:52, 151-156` 证实 `IsDead` 不能由 `Health` 推出；但 `dead_run` 在原子 `KillHero` 下不可停留，故精简为 3 值 `alive / downed(含 downMeta) / hub_dead`，其中 `hub_dead` 与 `M-09.hubEntryReason` 配合区分“刚死亡”与“闪回结束”（`Content/Scripts/FlashbackPresentation.lua:817`）。 |
| **Q2** | **`VulnerabilityEffects` 为何派生、`ActiveEchoes` 为何独立？** | **已修正公式（闭环 Astra F-22）**：`VulnerabilityEffects` 并非只查静态 `EffectData[e]`，还需纳入动态 `triggerArgs.IsVulnerabilityEffect`（`Content/Scripts/CombatLogic.lua:4389-4398`、`Content/Scripts/WeaponData_Automaton.lua:122-129`）与跳过 `E-04.effectBlockFlags` 后归约；`E-06 ActiveEchoes` 只存独立历史累计量 `accumulatedAmount`（`Content/Scripts/EffectLogic.lua:81-130`）。 |
| **Q3** | **客户端主位 `H-01` 如何在 RTT 窗口与越界拒绝时保持一致？** | **已修正（闭环 Carbon F-07 & Astra F-25）**：撤回旧版“权威拒绝位移但绝不拉回”的错误承诺！新契约规定：① 常规合法移动零拉扯；② **凡权威因 `H-17` 锁/倒地/掩体越界拒绝 `E_POSE` 且偏差超阈值，权威必须递增 `H-02 tpEpoch` 经 Lane 0 纠偏回弹**；③ 攻击/交互均携带 `tpEpoch`、`viewTick` 与 `heroPos` 消除跨流竞态。 |
| **Q4** | **`WeaponTorch` 早射与 `OnWeaponTriggerRelease` 如何满足源对称？** | **已修正（闭环 Astra F-12 & Carbon F-08）**：除早射 `isPerfectCharge` 外，补齐 `E_ATK_RELEASE` 触发权威执行 `Content/Scripts/WeaponLogic.lua:2031-2039`（强制清冷却重设窗口）与 `ResetFireSequence`（`:2044-2058`）及战斧 `CheckSpinControl`（`:1456-1476`），完全无按键依赖。 |
| **Q5** | **权威端如何校验封闭在本地 $P_p$ 中的武器冷却？** | **已修正（闭环 Fable F-15 & Astra Q5）**：消除旧版与 `C-03` 的矛盾——不再声称权威读取客户端 C++ 私有武器池冷却；明确采用 PvE 合作信任模型：由本地 $P_p$ 执行完整连段/手感，权威仅按 `Content/Game/Weapons/*.sjson` 的最小出招间隔、最小蓄力时长与 `H-05/H-13/H-14` 资源做合法性上限校验。 |
| **Q6** | **`StoredGameState` 为何拆成 `W-14` + `P-09`？** | **4/4 已核实通过**：`Content/Scripts/BountyLogic.lua:513-522` 确含 2 个世界誓约键（`W-14`）与 5 个个人配装键（`P-09`），多人混沌试炼必须分片持久化。 |
| **Q7** | **UI 偏好键的剔除边界如何划定（诚实纠错）？** | **已证伪旧结论并机械重建（闭环 Carbon F-11 / Opus F-09 / Astra F-22）**：撤回旧版“14 键不影响任何规则”的错误断言！经机械扫描全部 479 脚本 `GameStateRequirements`：`ScreensViewed`（65 处）、`MusicPlayerSongName`（7 处）、`CodexEntriesViewed`（4 处）、`QuestsViewed`（4 处）、`StoreItemPinsPurchased`（1 处 `Content/Scripts/QuestData.lua:1136` + `StoreItemPins`）、`GardenLastSeedPlanted`（1 处 `Content/Scripts/HeroData.lua:740`）全部保留入 $\mathcal{S}_{\text{rep}}$；**仅 12 个经机扫证实 0 规则读点的纯 UI 键**（见 5.6A）逐出至 $\mathcal{V}$。 |
| **Q8** | **官方保存点与房内任意帧检查点边界如何区分？** | **已修正（闭环 Astra F-23 & Carbon Q8）**：补齐 `Content/Scripts/DeathLoopLogic.lua:736-745`、`Content/Scripts/ShrineLogic.lua:372`（备战配装变更存档）与 `Content/Scripts/RoomLogic.lua:3837`（`PostReward` 存档），并将原版 `Content/Scripts/SaveLogic.lua:128` 遗漏的 `MapState.ShipWheels` 补入 `M-11`；明确区分“房入口/配装官方存档点（只需 $\mathcal{S}_{\text{rep}}$ + `NextSeeds`）”与“房内任意帧确定性权威冷启（需 $\mathcal{S}_{\text{rep}} \times X_h$）”。 |
| **Q9** | **`MapState`/`SessionMapState` 400+ 键如何证明无遗漏？** | **彻底消灭“120+ 键打包”（闭环 Fable F-02 & Carbon F-06 & Astra F-03）**：第 5.6 节已将 `src/gameplay/seat_state.lua` 全部 **253 键**与 `src/hack/seat_fields.lua` 全部 **180 项**逐一闭合归口，并增补了 `M-08.aggroedUnits/tauntTargetIds`、`M-06.blockSpawns`、`M-10` 全部暴击/三明治/招魂计数、`M-11` 商店/笼门/船舵、`M-12` 召唤首击与全局冷却、`H-18` 伤害队列；验收门禁为自动化脚本断言 `vanilla_gameplay_write_keys - spec_classified_keys == ∅`。 |
| **Q10** | **删除虚拟手柄后，权威多席 `PlayerUnit` 与原版设备读取如何运行？** | **已修正（闭环 Astra F-21 & Carbon Q10）**：① `native/host-input/secondary-owner.hpp:253, 292` 须剥离 `fixed pads` / controller slot 前置校验，提供无设备 2–4 席创建/换武器/命中/回收验收用例；② `Content/Scripts/SpellLogic.lua:1953`（`ForceLaserFacing`）与 `Content/Scripts/PowersLogic.lua:1537`（`SelfCastBoon`）全部改消费 `E_HOLD`/`E_AIM_TARGET`（`V-08`）。 |
| **Q11** | **原版 `*Presentation` 状态核抽离如何既不丢状态又不破坏玩法时序？** | **已修正（闭环 Carbon F-09/14、Fable F-06、Opus F-03、Astra F-14/15/17）**：机械穷举全部 **82 个**写状态 `*Presentation*.lua` 函数（表 7.1，含 4 处 Hub 扣费、`FishingEndPresentation`、片尾雕塑与 `Kill` 等），并严格将玩法无敌/保护计时器（如 Charybdis 9.0s、死里逃生 1.46s）保留在 `XH-03` 而非粗暴归零。 |
| **Q12** | **无头零视觉模式下 `MP-05` 过场共识如何与有头模式保持轨迹一致？** | **已修正（闭环 Astra F-16 & Fable F-07）**：`MP-05` 仅读取协议层显式声明的 `subscribedSeats` 与 `deadlineSec`——**严禁根据观察者是否无头分叉 $T$ 逻辑**！两端在相同订阅集与相同边界串下运行同一状态机，零订阅时两端一致 0 ms 透传。 |
| **Q13** | **如何真正验证全链路源对称性（不跳过 $\Phi \to P_p$）？** | **已修正（闭环 Astra Q13、Opus F-12、Fable F-13）**：① 人类键鼠、手柄、AI、CLI 全部流经**同一套 $P_p$ 碰撞可行域与武器契约**，杜绝 AI 穿墙；② 跨源回放测试覆及**同射线不同世界指点（`ForceLaserFacing`）、火炬窗口端点、掉线续引导**三大边界案例；③ 静态审计 9.2 节全部 49 文件清除旧符号 + Leaf-1 在离线核内调用即抛错。 |
| **Q14** | **为什么采用 Class R0/R1 率失真分层，同时保留权威动量与双边判定？** | **已修正（闭环 Astra F-09/14/25、Opus F-02/05、Fable F-08/16）**：废除“位姿不重要”的错误话术；承认位姿通过动量与空间阈值谓词影响战斗，采用二维正交定义（因果耦合 × R0/R1 传输类）：① 权威保留受外力实体动量 `(vx,vy,vz,grip)` 消除击退重建分叉；② 玩家→怪走 `E_HIT` + 0.5s 历史环缓冲校核、怪→玩家走 `E_HURT` 受击方判定、空间谓词在无损端判定（分布式函数压缩），使 80–200ms 公网闪避公平率从 43%/0% 恢复至 100% 且稳态带宽 $\le 8\text{ KB/s}$。 |
| **Q15** | **第 8 节如何支撑 v0.2.0 离线验证而不靠自洽 Mock 欺骗自己？** | **已彻底重构（闭环 Astra F-18、Opus F-13/14、Carbon F-10、Fable F-04）**：改用严格双向 Lens（GetPut/PutGet/PutPut + `restore` vs `command` 分离防止 `AddAmmo` 重入）、如实披露副作用足迹矩阵；纯 Lua 域 100% 离线回归，战斗域按 8.3 节 340 个 C++ Leaf-1/2/3 契约运行真实零售 Lua + 实机录制 Trace-Oracle 对标逐拍哈希一致。 |

### 附：最小可复审切片验收清单（直接响应 Astra 二轮复审门槛）
以下 6 个最小切片必须在实现阶段全部具备确定性离线/实机回归测试，任一分叉即拒绝放行：
1. **混合种子切片**：两枚同显示态 `SeedMystery`（分别预抽夜影与香蒲），从纯 $\mathcal{S}_{\text{rep}}$ 重建后收获严格还原原资源（零重抽）；
2. **召唤物首击与全局冷却切片**：互换两同型召唤物首击历史 + 普罗米修斯 12s 闪避冷却边界，重建后下一击伤害/闪避分支 100% 一致；
3. **黑衣 LIFO 栈与骷髅蓄力切片**：先锁 A 后锁 B vs 先 B 后 A，及不同 `chargeValue` 骷髅，重建后首弹命中对象与持续时长 100% 一致；
4. **加弹祝福幂等恢复切片**：携带 `Content/Scripts/TraitData_Lob.lua:35-39` 弹药上限祝福连续执行两次 `restore(u, q)`，断言最终弹药数不变（绝不额外 `AddAmmo`）；
5. **公网延迟与跨流切片**：80ms/180ms RTT + 3% 丢包 + 216KB `hubStream` 并发下，验证 3-Lane 零 HoL、`E_HIT`/`E_HURT` 闪避公平率 $\ge 95\%$、部分写队列模糊测试 0 次丢帧断连；
6. **零视觉 + 零输入对照切片**：战斗房零输入自发演进至全灭回 `Hub_Main` 并立解 `H-17`；安静 `Hub_Main` 零输入合法静息无死锁；Charybdis 9.0s 无敌窗在有头与无头端保持精确 9.0s 逻辑时长。
