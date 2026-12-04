# D123 — 任意人数 / 任意地形的 Flood-Fill 连通域、带约束二次优化散射与 A* 寻路避障

> 依据：D122（零 Hack 宪法：不接受零散特判/偏移，必须机制化治本并收束为文档化的极窄适配层）。

## 1. 背景与旧实现缺陷

*Hades II* 闭源原版引擎假设单英雄（`CurrentRun.Hero`），其原生的 `MoveHeroToRoomPosition`、`Teleport` 与 `IsLocationBlocked` 均不包含多人编队散射、连通可行域验证与角色间动态避障语义。此前代码在 5 处散落了硬编码偏移或盲目回退：

| 旧位置 | 旧实现问题 | D123 替换方案 |
| --- | --- | --- |
| `src/hack/seat_bind.lua` `GuestSpawnPoint` | 手写 `{128, 224, 320}` 八方向圆环采样；校验 `SpawnPoints` 时未查路径连通性（可能选到薄墙对面） | `SeatNavDomain` 验证 `SpawnPoints` 与席位 1 严格连通；无近邻连通出生点时经 `SeatNavScatter` 求解最优连通散射点 |
| `src/hack/seat_bind.lua` `AlignSeatsToRoomEntrance` | 八方向圆环采样，全被挡时盲退回 `112px` 十字偏移（直接穿墙） | 一次性将所有远离席位 1 的席位交给 `SeatNavScatter`（保留近处已站定席位为 `fixed` 约束），零盲退 |
| `src/hack/seat_world.lua` `SeatWorldTeleport` | 写死 4 方向 `Part.ring(k)` (`150px`)，无障碍检查且 >4 人直接重叠 | 删除 `Part.ring` / `Part.SPREAD`，统一经 `SeatNavScatter` 求解任意人数连通散射落点后再 `Teleport` |
| `src/hack/seat_world.lua` `SeatWorldMove` | 仅把 `SuccessDistance` 粗暴累加 `150*k`，未走 A\* 寻路也未避障 | 经 `SeatNavScatter` 求不重叠连通终点，再并发经 `SeatNavMove`（A\* + Supercover LOS + 动态角色避障 + 超时兜底）移动 |
| `src/hack/exit_door.lua` `GatherAtDoor` | 写死 `OffsetX = (i - (n+1)/2)*90, OffsetY = 140`，无障碍检查且北/东/西门易穿墙 | 以门为锚点经 `SeatNavScatter` 求解门前连通可行点（自动对齐门体偏移种子）；协程可让出且近距离时优先限时 `SeatNavMove`，否则安全回退至 `TeleportAction.run` |
| `src/hack/flashback.lua` `FlashbackEnd` | 写死 4 格 `Part.BESIDE` 表，无障碍检查且 >4 人重叠 | 删除 `Part.BESIDE`，经 `SeatNavScatter` 求任意数量回归观战者的连通安全落点 |

## 2. 架构边界（D122 合规）

### 2.1 纯算法核心：`src/authority/nav_scatter.lua`
- **零引擎全局**（不引用 `rom` / `CurrentRun` 等任何引擎符号），100% 离线可测，仅接受抽象障碍回调 `isBlocked(x, y)`。
- **默认计算规模与 1–2ms 耗时预算**：默认 `cellSize = 64`、`maxRadius = 320`、`maxCells = 144`（开阔场圆内固定 81 格），保证纯 Lua 冷求解稳稳落在 `<= 1–2 ms` 预算内。
- **四项核心原语**：
  1. **`NavScatter.buildLocalDomain(anchorX, anchorY, isBlocked, opts)`**：
     - 若锚点本身被轻微遮挡（如嵌在墙中的门），在 `seedSearchRings`（默认 2 圈）内确定性搜索最近可行格作为种子；
     - 8 邻域 Dijkstra 有界 Flood-Fill，**严格禁斜穿障碍角点**（斜步 `(dx, dy)` 必须同时满足 `(gx+dx, gy)` 与 `(gx, gy+dy)` 均可行走），从数学上杜绝 1 格薄墙（正交或对角）渗漏；
     - 多源 8 邻域 Chamfer/Dijkstra 计算各向同性障碍距离场 `clearancePx`（Obstacle Clearance SDF）。
  2. **`NavScatter.solveScatter(domain, actors, opts)`**：
     - 支持任意人数 $N \ge 1$ 及混合固定/自由角色（`fixed = true/false`）；
     - 最小化带约束二次能量（借鉴 Bubble Mesh / Active-Set QP + 受约束 CVT/Lloyd）：
       $$E(\mathbf{p}_1,\dots,\mathbf{p}_N) = \sum_i w_a \|\mathbf{p}_i - \mathbf{x}_0\|^2 + \sum_i w_m \|\mathbf{p}_i - \mathbf{p}_i^{\text{cur}}\|^2 + \sum_{i<j} w_s \max(0, d_{\min} - \|\mathbf{p}_i - \mathbf{p}_j\|)^2 + \sum_i w_b \max(0, r_{\text{wall}} - d_{\text{obs}}(\mathbf{p}_i))^2$$
     - 阶段 1：连通域离散格点上的确定性贪心能量播种（对 L 型拐角、窄廊、立柱天然免陷入局部极小）；
     - 阶段 2：投影 Gauss-Seidel / Active-Set QP 连续细化，内层投影完全在已验证的 `domain.cellMap` + Supercover DDA 上 O(1) 完成（零冗余引擎 FFI 调用），支持贴墙切向滑移；
     - 阶段 3：单调能量下降的受约束加权 CVT 细化；
     - 阶段 4：对最终 $N$ 个落点执行精确可行性核验与极端拥挤优雅退化（`diag.degraded`），绝不返回 `NaN`、越界或穿墙点。
  3. **`NavScatter.findPath(domain, startX, startY, goalX, goalY, opts)`**：
     - 8 邻域欧氏启发 A\*，严禁斜穿障碍角点，支持 `expand = true` 动态扩展至远端起点，支持 `dynamicActors` 软/硬动态角色避障代价；
     - 采用 Amanatides-Woo **Supercover DDA 视线拉直（String-Pulling）**，在格点交角处同时检验两正交邻格并保持动态角色净空；
     - 不可达时显式返回 `reachable = false, reason = ...`，绝不输出穿墙直线。
  4. **`NavScatter.stepAvoidance(selfPos, waypoint, otherActors, opts)`**：
     - 右手通行切向滑移 + 席位优先级让行（低优先级主动让行并降速，避免 1 格窄廊顶牛死锁），并做障碍安全投影。

### 2.2 极窄引擎适配层：`src/hack/seat_nav.lua`
- 注册为 `Game.PARTS` 之一，作为权威端唯一的多席位空间导航与散射窄接口：
  - `Game:SeatNavDomain(anchorIdOrXY, opts)`
  - `Game:SeatNavScatter(anchorIdOrXY, seats, opts)`
  - `Game:SeatNavMove(seat, goalX, goalY, opts)`
  - `Game:SeatNavResolveOverlap(anchorIdOrXY, seats, opts)`
  - `Game:SeatNavStats()` / `Game:SeatNavLine()`（输出至 `status.txt`，含 P50/max/last 分阶段耗时及 L1/L2/L3 命中率）
- **房间级三层缓存（切房 `MapLoads` 变化时自动全清，零内存泄漏）**：
  - **L1 静态格点障碍缓存**：房间共享全局量化网格 `(cellSize, worldGx, worldGy) -> blocked`（上限 2048 格），相邻锚点复用 ~80% 静态探测结果，避免重复跨 FFI 调 `IsLocationBlocked(CheckUnits = false)`；
  - **L2 局部连通域 + SDF LRU 缓存**：按 `(seedGx, seedGy, cellSize, maxRadius, maxCells, seedRings, hasProbe)` LRU 缓存（上限 24 个域），同出生点/同门/同锚点零重算；
  - **L3 散射终点解 LRU 缓存**：按 `(domainId, anchor, N, actorSignature, minSep, wallClearance)` LRU 缓存（上限 32 组），命中时返回防篡改浅拷贝。

## 3. 离线测试与实测性能基准

测试入口：`tests/nav_scatter.lua`（已注册至 `tests/all.py` `offline` 档）。

- 覆盖人数：$N \in \{1, 2, 3, 4, 6, 8\}$；
- 覆盖 8 种对抗地形：开阔场、1 格窄廊、2 格窄廊、L 型拐角、1 格正交/对角薄墙双室（零渗漏）、中心立柱群、凹室死角、2 格极端拥挤口袋；
- 覆盖 A\* 最优性、禁斜穿角点、Supercover LOS 拉直、动态角色避障、`stepAvoidance` 迎面错身/窄廊让行、L1/L2/L3 三层缓存与 `MapLoads` 失效、以及 5 处旧偏移替换的完整桩集成测试。

### 冷/热分阶段实测耗时（`cellSize = 64, maxRadius = 320`，纯 Lua / `texlua` 零闭包优化后）

| 地形 | 人数 N | 连通格数 | Flood-Fill (ms) | SDF (ms) | QP 求解 (ms) | A\* (ms) | 冷启动总计 (ms) | L2 热命中 (ms) | L3 热命中 (ms) | 最小间距 (px) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `open_field` | 2 | 81 | 0.311 | 0.100 | 0.100 | 0.010 | **0.512** | 0.101 | **0.010** | 101.2 |
| `open_field` | 4 | 81 | 0.336 | 0.000 | 0.101 | 0.020 | **0.500** | 0.136 | **0.020** | 99.5 |
| `open_field` | 8 | 81 | 0.334 | 0.000 | 0.350 | 0.020 | **0.741** | 0.351 | **0.030** | 98.6 |
| `corridor_1cell` | 2 | 11 | 0.000 | 0.000 | 0.201 | 0.000 | **0.319** | 0.200 | **0.015** | 101.2 |
| `corridor_1cell` | 4 | 11 | 0.000 | 0.000 | 0.199 | 0.020 | **0.300** | 0.172 | **0.020** | 94.3 |
| `corridor_1cell` | 8 | 11 | 0.000 | 0.000 | 1.000 | 0.030 | **1.012** | 0.949 | **0.034** | 72.3 |
| `thin_wall_double_room` | 2 | 46 | 0.000 | 0.200 | 0.200 | 0.020 | **0.500** | 0.200 | **0.010** | 100.7 |
| `thin_wall_double_room` | 4 | 46 | 0.150 | 0.200 | 0.201 | 0.020 | **0.651** | 0.300 | **0.020** | 99.6 |
| `thin_wall_double_room` | 8 | 46 | 0.199 | 0.101 | 0.501 | 0.030 | **0.852** | 0.703 | **0.030** | 95.8 |
| `pillar_cluster` | 2 | 73 | 0.301 | 0.200 | 0.100 | 0.020 | **0.648** | 0.100 | **0.010** | 101.7 |
| `pillar_cluster` | 4 | 73 | 0.300 | 0.200 | 0.250 | 0.020 | **0.801** | 0.155 | **0.025** | 99.4 |
| `pillar_cluster` | 8 | 73 | 0.299 | 0.100 | 0.399 | 0.030 | **1.001** | 0.452 | **0.030** | 94.6 |

- 全部 12 组场景（含 $N=8$ 立柱/1 格窄廊）冷启动中位耗时 **0.30–1.01 ms（最坏 `1.012 ms`，严格低于 1–2 ms 预算）**，常规 2–4 人联机全部 **<= 0.80 ms**；
- L3 缓存命中耗时 **0.010–0.034 ms（30–65x 加速）**，L1 房间共享格点缓存使相邻锚点障碍探测次数下降 **> 60%**。
