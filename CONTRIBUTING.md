# Contributing to Hades2Together / 贡献指南与工程哲学

> **English summary below · 中文在前**

---

## 一、核心工程哲学：有洞见的数学表征（Mapping / Representation First）

Hades2Together 只合并**有价值、高质量、有数学洞见、具通用性**的机制级实现，坚决拒绝「虚假的耐心打磨，实则是写满 hack」的局部补丁。

1. **先把问题映射（Mapping / Representation）为正确的数学问题**：
   - 工程中发明全新数学或算法的概率极低；绝大多数看似棘手的游戏联机难题，只要准确映射为经典数学结构（计算图可串行化、带期限最小费用流、可达性/可见性子图分解、Flood-Fill 连通流形与距离场 SDF、变分网格划分/带约束二次优化、最优最短路 A\*），就必然有解。
   - 如果一个问题看起来“只能靠特判或 hack 绕过”，说明还没有把问题建模对。
2. **数学表示天然给出了最优上界**：
   - 一旦把核心子系统建模为良定义的数学问题，就一定存在系统性的优化路径，并且能够看清理论上的最优边界——即便初版实现尚未达到极限，也总能通过有依据的优化逐步逼近该边界，让性能与体验建立在扎实的底层逻辑而非运气或经验补丁之上。
   - **天然消除无休止的 Corner Case**：窄走廊、薄墙隔断、任意人数、并发交互在正确的数学建模里只是同一可行域与不变量下的普通输入，不必靠堆砌特判去疲于救火，从而把研发精力真正留给打磨玩家体验。

---

## 二、开发铁律：零 Hack 与极窄机制边界（D122）

1. **绝不接受零散 Hack，只能治本**：
   - 严禁按单个房间名、单个 Boss、单个演出函数名或单个测试场景堆叠特判、延迟 `sleep`、静默吞错或手工枚举白名单。
   - 任何缺陷必须追到机制层或通用原语层一次性根治（如 `PresMirror`、`HubStream`、`SeatNav`）。
2. **所有必要引擎适配必须成体系、极窄接口**：
   - 仅允许收敛在有限、正交的窄接口适配层（`SeatContext`、`GuestGate`、`PresMirror`、`CutsceneBarrier`、`AuthSink`、`HubLocal`、`SeatNav`、`native/`），禁止业务模块散落重复钩子或越界修改原版全局。
3. **强制显式文档化闭源必要性**：
   - 留在 `src/hack/` 或 `native/` 中的每处引擎适配，必须在文件头注释与架构/技术文档中明确写清为何无法避免（例如 *Hades II* 闭源引擎仅提供单一 `CurrentRun.Hero` 与进程级单图 `LoadMap`）、其不变量以及引入发行版。
4. **规范动作基（Canonical Action Basis）与不变量封闭性（D126）**：
   - 所有面向用户或用于测试/演出的操作必须收束为少量正交原子动作构成的 **规范动作基 $\mathcal{A}$**，每个原子动作严格守住统一全局状态不变量 $\{I\}\,a\,\{I\}$（控制权与锁洁净、双端位置与朝向同步、物理速度与步态自洽、可见传送必带特效、`seatContext` 零泄漏）。
   - 单个动作合法则任意串行组合必然合法，将验证复杂度从 $O(m^k)$ 组合爆炸降回 $O(m)$；若组合出现异样，直接定位违背不变量的原子动作而非堆补丁。
5. **零魔法数原则（D126）**：
   - 严禁在算法、控制回路、流控或平滑插值逻辑中隐式硬编码魔法数字；
   - 所有可调数值参数必须暴露至集中配置（`src/config.lua` / 对应选项表），并显式声明 **默认值、合法范围（`min`/`max`）、单位与物理/数学含义**，且必须同步文档化。

---

## 三、PR Review 数学标准四问（D124）

提交 PR 前，请先自查并回答以下四个问题——审核将严格围绕它们展开：

1. **核心理论来源（First Principles & Mapping）**：
   你把问题映射成了什么数学/物理/并行计算模型？核心理论或经典文献来源是什么？为什么它是通用机制解而非场景特判？
2. **收敛性、稳定性与复杂度上界（Convergence & Bounds）**：
   在任意输入规模（如任意人数 $N$、任意房间拓扑）下，算法是否保证收敛、无震荡、确定性可复现？时间/空间复杂度与实测 Profile 是否满足实时预算（例如主线程关键路径 `< 1–2ms` 并具备合理缓存与失效边界）？
3. **极端边界与退化（Boundaries & Degeneracy）**：
   在最恶劣的退化输入下（如连通域格数 $< N$、1 格薄墙隔断、非凸死角、同点重合、切房 `MapLoads` 失效、引擎桩缺省、断线重连），核心硬不变量（0 穿墙、0 跨墙、0 死锁、0 内存泄漏、0 串行性违背）是否仍然严格成立？
4. **验证与红线（Verification & Hard Guards）**：
   - 是否通过全量离线测试 `python tests/all.py --tier offline`（及新增针对性对抗用例与性能 Profile）？
   - 是否严格守住红线：**绝不修改真实 `Saved Games\Hades II`**、绝不触碰/绕过 DRM、绝不分发明确受版权保护的原版资产与文本、绝不克隆原版配音演员声线。

---

## English Summary: Mapping-First Engineering & Mathematical PR Bar

Hades2Together merges only **high-value, general, mathematically grounded** mechanism-level implementations—never "fake polish built out of piled-up hacks."

1. **Mapping / Representation First**: Rarely does engineering require inventing new mathematics. Almost every hard co-op problem becomes solvable once mapped onto the right mathematical formulation (computation-graph serializability, deadline-aware min-cost flow, reachability/visibility sink decomposition, flood-fill connected manifolds & SDFs, variational meshing / constrained quadratic optimization, optimal A\*). If a problem seems to require a hack, the representation is wrong.
2. **Systematic Optimization & Fewer Corner Cases**: A sound mathematical representation admits systematic optimization toward a clear theoretical bound and treats narrow corridors, thin walls, arbitrary party sizes, and concurrent interactions as ordinary inputs under the same invariants—freeing engineering effort to polish real player experience instead of playing whack-a-mole with corner cases.
3. **Zero-Hack Narrow-Adapter, Canonical Action Basis & Zero-Magic-Number Constitution (D122 / D126)**:
   - No per-room, per-boss, or per-cutscene whitelists or magic sleeps. Unavoidable adaptations to the closed-source *Hades II* engine must live inside orthogonal, narrow adapter boundaries (`src/hack/`, `native/`) with explicit documentation of why closed-source constraints make them necessary.
   - **Canonical Action Basis ($\{I\}\,a\,\{I\}$)**: Player-facing and test/showcase CLI operations form a small orthogonal basis whose every atomic action preserves global invariant $I$ (clean locks/phasing, tight authority-guest sync, real physics locomotion, VFX-backed teleports, zero context leaks), avoiding $O(m^k)$ combinatorial explosion.
   - **Zero Magic Numbers**: Every tunable numeric parameter in algorithms, control loops, bandwidth budgets, or smoothing must be configurable with explicit defaults, valid `[min, max]` bounds, units, and documented meaning.
4. **Four Mandatory PR Review Questions (D124)**:
   - **Theoretical Lineage**: What mathematical/physical/parallel-computing model does this map to, and why is it general?
   - **Convergence & Performance Bounds**: Does it converge deterministically across arbitrary scale (e.g., arbitrary party size $N$ and topology), with profiled real-time latency and bounded caching?
   - **Adversarial Boundaries**: Under extreme degeneracy (cramped corridors $< N$ cells, 1-cell thin walls, coincident spawns, room transitions, disconnects), do all hard invariants hold?
   - **Verification & Red Lines**: `python tests/all.py --tier offline` passes with adversarial & benchmark tests; zero writes to real `Saved Games\Hades II`; zero retail asset/text redistribution; zero DRM tampering; zero VA cloning.
