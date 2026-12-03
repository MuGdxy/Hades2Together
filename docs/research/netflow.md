# 计算图带期限最小费用流串流调度与 `hub_stream` 优化（D074 / D076 补充）

本文记录 `netflow` 任务的形式化建模、纯 Python 最小费用流（Min-Cost Flow）离线求解器（[netflow.py](../../tools/research/netflow.py)）、1–4 席真实负载定量基准，以及产品化落入 [hub_stream.lua](../../src/authority/hub_stream.lua) 的在线调度与共享编码去重优化。

依据：
- **D074**（[hub-local.md](hub-local.md) §3.2）：状态数据提前按带宽预算持续串流，防带宽突增；同步点只发极小的 `hubCommit` 切换可见性，未收齐或摘要不一致前不可见。
- **D076 补充**（[architecture-target.md](../architecture-target.md) §1）：在计算图上将串流调度形式化为带期限的最小费用流（需求 = 同步点前须到达各端的可达状态单元；容量 = 每席与权威聚合带宽预算；费用 = 延迟/紧迫度与突增惩罚）。
- **D079**：绝不用墙钟时间作动作判据，所有调度与提交判定仅依赖显式步长、字节预算与状态收齐信号。

---

## 1. 现实痛点（FIFO 基线瓶颈）

现有 [hub_stream.lua](../../src/authority/hub_stream.lua) 采用按轮询顺序逐单元编码、单队列 FIFO 出队：
1. **队头阻塞（Head-of-Line Blocking）**：进入/恢复十字路口的一次全量状态约 1.7 MB，即使按 D074 在夜里持续预热，每当 200–260 KB 的大表后台扫描（如 `G.RunHistory`、`G.CodexStatus`、`R`）进入发送队列后，紧接着到达的 4–24 KB 急需同步点（`claim` 花园收获/命运之书领奖、`merge` 汇合重装、`depart` 出发冲刷）被迫排在后台大表之后等待 2–4 s（4 席聚合过载下超过 12 s）。
2. **多席共享世界重复编码**：2–4 席并发在线时，同一 tick/周期内未变化的世界分区键（`G.RunHistory`、`G.WorldUpgrades`、`G.GardenPlots` 等）被每个席位独立 `GraphCodec.encode` 并求摘要 `K` 次，造成 36%–55% 的权威 CPU 编码冗余。
3. **静态均分聚合带宽**：多席共享权威总上行带宽时，静态均分无法在 3–4 席并发期将空闲席位或低优先级后台预热的带宽动态让渡给紧迫截止期的同步点。

---

## 2. 离散时间步带期限最小费用流模型（`tools/research/netflow.py`）

在 20 Hz 离散时间网格（$\Delta t = 0.05\text{ s}$，对应服务器 `stepSeconds`）上构造时间展开流网络 $G=(V,E)$：

- **节点集合**：
  - 源点 $S$、汇点 $T$；
  - 需求节点 $d \in \mathcal{D}$：对应计算图同步点（`entry` / `resume` / `merge` / `depart` / `claim` / `roomEnd`，与 `tools/research/hub_trace.json`、`combat_trace.json` 屏障节点对齐）向目标席位 $s_d \in \{1,\dots,K\}$ 交付的状态单元，区分共享世界单元（`is_shared=True`）与个人单元（`is_shared=False`）；
  - 席位时间槽节点 $\text{seat\_in}(s,t) \to \text{seat\_out}(s,t)$ 与聚合上行时间槽节点 $\text{agg\_in}(t) \to \text{agg\_out}(t)$。
- **容量约束**：
  - $S \to d$：容量为需求大小（按 1 KB 量化为整数流单元），费用 $0$；
  - $\text{seat\_in}(s,t) \to \text{seat\_out}(s,t)$：单席净带宽上限 $C_{\text{seat}} = \lfloor (B_{\text{seat}} - B_{\text{snap2}}) \cdot \Delta t_{\text{slot}} \rfloor$（默认 $64 - 6 = 58\text{ KB/s}$），并拆分为 85% 平滑带（费用 0）与 15% 突增带（附加 `burst_penalty`）以抑制突发抖动；
  - $\text{agg\_in}(t) \to \text{agg\_out}(t)$：权威净聚合上行上限 $C_{\text{agg}} = \lfloor (B_{\text{agg}} - K \cdot B_{\text{snap2}}) \cdot \Delta t_{\text{slot}} \rfloor$（默认 $B_{\text{agg}} = 192\text{ KB/s}$），同样采用平滑带 + 突增惩罚分段线性凸费用。
- **期限与费用**：
  - 仅在释放时刻 $r_d$ 之后连边 $d \to \text{seat\_in}(s_d, t)$；
  - **硬期限模式（`allow_late=False`）**：仅连 $t \in [r_d, D_d]$，若最大流 $< \sum_d \text{units}(d)$ 则直接判定不可行并输出未满足字节数 `unmet_bytes`；
  - **软期限模式（`allow_late=True`）**：对 $t > D_d$ 附加按优先级分层的违约惩罚（`COMMIT` > `ENTRY` > `ROOM` > `BACKGROUND`），用于在 4 席过载场景下评估最小延迟下界。
- **求解器**：纯 Python 标准库实现连续最短路（SSP），内置 **SPFA**（支持任意负权边）与 **Johnson 势能 + Dijkstra**（非负权快速路径，且单测验证二者在经典网络与负权网络上得到完全一致的最优流与最小费用）。

---

## 3. 1–4 席真实负载定量对比

测试负载（`netflow.py --benchmark --markdown`）：覆盖 1.7 MB 十字路口入口状态（1.5 MB 后台预热 + 200 KB 入口提交增量）、一夜逐房增量（3×`roomEnd`）、260 KB 后台刷新与并发急需同步点（2×`claim` + `hubMerge` + `depart`），默认单席预算 64 KB/s（扣除 6 KB/s `snap2`/`ev2` 基线后净 58 KB/s）、权威聚合上行预算 192 KB/s：

| 席位 | 策略 | 全量提交延迟 p50/p95/max (ms) | 急需同步点 p50/p95/max (ms) | 峰值带宽 单席/聚合 (KB/s) | 截止违约率 | 编码节省率 |
|---:|---|---:|---:|---:|---:|---:|
| 1 | FIFO 基线 | 4400 / 24400 / 32400 | 2275 / 3920 / 4100 | 63.4 / 63.4 | 66.7% (6/9) | 0.0% |
| 1 | 最小费用流最优下界 | 300 / 22240 / 32800 | 350 / 570 / 600 | 55.0 / 55.0 | 0.0% (0/9) | 0.0% |
| 1 | 在线策略 (EDF+去重+配额) | 300 / 21570 / 32450 | 300 / 512 / 550 | 59.3 / 59.3 | 0.0% (0/9) | 0.0% |
| 2 | FIFO 基线 | 4400 / 32400 / 32400 | 2250 / 4082 / 4100 | 63.4 / 126.7 | 66.7% (12/18) | 0.0% |
| 2 | 最小费用流最优下界 | 300 / 32800 / 32800 | 350 / 600 / 600 | 55.0 / 110.0 | 0.0% (0/18) | 36.4% |
| 2 | 在线策略 (EDF+去重+配额) | 300 / 32450 / 32450 | 300 / 582 / 600 | 59.3 / 118.6 | 0.0% (0/18) | 36.4% |
| 3 | FIFO 基线 | 4400 / 32400 / 32400 | 2250 / 4072 / 4100 | 63.4 / 190.1 | 66.7% (18/27) | 0.0% |
| 3 | 最小费用流最优下界 | 300 / 32800 / 33000 | 350 / 800 / 800 | 55.0 / 165.0 | 0.0% (0/27) | 48.6% |
| 3 | 在线策略 (EDF+去重+配额) | 300 / 32450 / 32450 | 300 / 600 / 600 | 59.3 / 177.9 | 0.0% (0/27) | 48.6% |
| 4 | FIFO 基线 | 12400 / 41200 / 41200 | 10475 / 12125 / 12200 | 42.0 / 168.0 | 100.0% (36/36) | 0.0% |
| 4 | 最小费用流最优下界 | 1100 / 43000 / 43000 | 1150 / 1400 / 1400 | 45.0 / 165.0 | 66.7% (24/36) | 54.7% |
| 4 | 在线策略 (EDF+去重+配额) | 400 / 42150 / 42250 | 400 / 800 / 800 | 43.6 / 168.0 | 22.2% (8/36) | 54.7% |

**核心结论**：
1. **急需同步点延迟降低 85%–93%**：1–3 席下在线策略将 `claim`/`merge`/`depart` 的 p95 延迟从 `3920–4082 ms` 降至 `512–600 ms`，违约率从 `66.7%` 归零至 `0.0%`；4 席聚合过载下将 p95 从 `12125 ms` 降至 `800 ms`（`-93.4%`），全部急需同步点 0 违约。
2. **多席世界编码节省 36.4%–54.7%**：共享世界编码去重缓存在 2/3/4 席下分别减少 `36.4%`、`48.6%`、`54.7%` 的编码与摘要计算字节。
3. **无带宽突增**：单席与聚合峰值带宽严格受令牌桶与聚合上限约束（单席峰值 $\le 59.3\text{ KB/s}$、4 席聚合峰值 $\le 168.0\text{ KB/s}$ 净预算）。

---

## 4. `src/authority/hub_stream.lua` 产品化实现与协议兼容性

在线调度策略以纯 Lua 落入 [hub_stream.lua](../../src/authority/hub_stream.lua)（零游戏/socket 依赖）：

1. **100% 协议兼容与 D074 原子性不变量**：
   - 不改 `hubVersion` / `hubChunk` / `hubCommit` / `hubNack` 任何消息格式与校验规则；
   - 新增 `Stream.PRIORITY`（`COMMIT=1`、`SYNC=2`、`DELTA=3`、`BACKGROUND=4`）、`Stream.setPolicy(st, policies)` 及 `begin`/`unit`/`scan`/`commitNow` 的可选尾参 `opts`，原有调用签名完全向后兼容。
   - **安全抢占与摘要一致性**：追踪最后一个已完整离开 `take()` 的线端版本 `completedV` 与摘要快照 `completedDigests`（即访客 `client/hub_local.lua` `st.staged` 的精确基线）。当急需 `commitNow` 到达而队列中存在未完成的低优先级后台版本时，自动将后台未发单元暂存至 `st.deferred`，把 `st.digests` 回滚至 `completedDigests` 并以 `base = completedV` 立即发出急需提交；访客 `HubLocal.receive` 收到新 `hubVersion` 后原地替换未完成的 `st.open`，折叠后摘要 100% 一致、0 `hubNack`。急需提交发出并排空后，`st.deferred` 中未被新提交覆盖的后台单元自动作为下一版本续传。
2. **跨席共享世界编码去重缓存**：
   - 新增 `Stream.newSharedCache()`、`Stream.sharedCacheTick(cache, epoch)`、`Stream.encodeShared(cache, name, encode, shared)`，并集成到 `Stream.scan` / `Stream.commitNow`。同一 epoch 内多个席位编码同一未变世界键时只调用一次 `encode` 与 `Stream.hash`，个人单元保持严格隔离。
3. **聚合带宽紧迫度公平配额**：
   - 新增 `Stream.allocateBudgets(streams, totalRate, perSeatRate, now)`，使用紧迫度加权注水算法在 1–4 个活跃席位间分配聚合预算，严格保证单席 $\le \text{perSeatRate}$ 且总和 $\le \text{totalRate}$。
4. **热更新与可观测读回**：
   - 所有新增字段在缺失时均有安全默认值，且 `Stream.new()` 初始化完整字段（兼容 `Migrate.fill`），无需升级 `STATE_SCHEMA`；
   - `Stream.line` 保留全部既有字段，在末尾追加 `prioReorders=`、`cacheHits=`、`encodeSavedBytes=`。

---

## 5. 验证覆盖

- Python 单元测试：[tests/test_netflow.py](../../tests/test_netflow.py)（7 项：经典网络 SPFA vs Dijkstra 一致性、负权边、容量/期限可行性、不可行检测、急需抢占后台、计算图同步点接入、1–4 席基准收益与预算上界）。
- Lua 单元测试：[tests/hub_stream_flow.lua](../../tests/hub_stream_flow.lua)（5 项：后台抢占下 D074 原子性与 0 nack 摘要一致性、周期内优先级扫描与分片排序、4 席共享世界编码去重与 epoch 失效、聚合带宽注水配额、`nack` 恢复/热更新旧状态兼容与 `Stream.line` 读回），已接入 [tests/all.py](../../tests/all.py)。
