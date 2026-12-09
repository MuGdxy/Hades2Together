# D126 — 参数手册与声明式配置 Schema（Parameters Reference）

> **单源真相（Single Source of Truth）**：本手册与 [`src/config.lua`](../../src/config.lua) 中的 `Config.SCHEMA` 严格 100% 同步，由离线单测 [`tests/canonical_basis.lua`](../../tests/canonical_basis.lua) 强制校验零漂移（任何 Schema 新增、删改或默认值/上下界变更若未同步更新本手册，离线测试即刻失败）。
>
> **English Summary**: Every tunable numeric parameter across navigation, scatter optimization, client-side prediction/pause tracking, and authority observability/streaming is declared in `Config.SCHEMA` (`src/config.lua`) with explicit `default`, `[min, max]` bounds, optional `integer` constraint, `unit`, `group`, and bilingual `meaning`. Call sites resolve values through `Config.resolve(cfg, key, override)` (with automatic clamping) and validate entire config tables via `Config.validate(cfg)`.

---

## 概览与解析优先级 / Overview & Resolution Precedence

1. **解析顺序（Precedence）**：调用侧显式传入 `opts.<param>` → 运行时 `config.<key>`（支持热重载 `CONFIG_KEYS.reload`）→ `Config.SCHEMA.<key>.default`。
2. **自动边界校验与钳位（Clamping & Validation）**：
   - `Config.resolve(cfg, key, override)` 自动过滤 `NaN`/`±Inf`/非数值（回落到 `default`），对 `integer = true` 参数取整，并严格钳位至 `[min, max]`，同时返回 `(value, clamped, reason)`；
   - `Config.validate(cfg)` 扫描全部 122 项 Schema 参数，返回结构化 `{ ok, checked, issues, clamped }` 报告；
   - `SCHEMA`、`validate`、`resolve`、`KEYS` 均挂载在 `config` 的 metatable `__index` 上，确保 `pairs(config)` 仅遍历真实配置字段。
3. **分组统计（6 Groups · 122 Parameters）**：
   - **Group 1 — `nav_scatter`**（15 项）：局部连通域 Flood-Fill、障碍距离场 SDF、带约束二次散射优化、动态避障与末段单调切线进近；
   - **Group 2 — `seat_nav`**（20 项）：引擎窄适配、三级房间级缓存、活跃 `AutoActivate` 切图门排斥/出盘搜索、编队/入口/出口集结散射参数与权威闭环寻路控制；
   - **Group 3 — `own_seat`**（17 项）：客机本地预测对账、历史/样本容量、受击瞬移窗口与 60 Hz 暂停闭环物理跟踪；
   - **Group 4 — `authority_obs`**（19 项）：十字路状态流控速率与突发桶参数、O(1) 环形缓冲日志容量、服务端连接/请求/步长控制、屏障显式轮询间隔与兜底环形缓冲容量；
   - **Group 5 — `agent_bridge`**（14 项）：AgentBridge 观测/输入轮询周期、视口半宽高、队友状态/交互判定阈值、外部 AI 失活宽限、快照/事件容量上限及全房 A\* 地形网格/雷达参数；
   - **Group 6 — `net_sync`**（37 项）：客户端时钟同步、快照/事件缓冲上限、RFC-3550 自适应抖动缓冲、瞬移判定、RTT 探测、网络状态 HUD 与十字路口队友纯视觉插值/校验参数。

---

## Group 1: `nav_scatter`（Flood-Fill + 二次约束散射 + A\* + 末段进近，15 项）

| Key | Default | Range `[min, max]` | Unit | 模块 / Module | 物理/数学意义与调参影响 / Meaning & Tuning Impact |
| --- | --- | --- | --- | --- | --- |
| `scatterCellSize` | `64` | `[24, 128]` (int) | `px` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 局部 Flood-Fill 网格步长。越小越贴合窄廊与薄墙边界，但相同半径内格数按 $O(1/h^2)$ 增长；64 px 约等于英雄碰撞体直径，兼顾 1–2 ms 预算与 0 跨墙。 |
| `scatterMaxRadius` | `320` | `[128, 960]` | `px` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 局部连通域最大采样半径。决定多人散射或门口集结的最大展开半径；调大可容纳更多人数，调小可收紧编队范围。 |
| `scatterMaxCells` | `144` | `[16, 512]` (int) | `cells` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 有界 Flood-Fill 展开格数上限。硬控单次冷求解在 1–2 ms 主线程实时预算内，避免超宽房间无限扩张。 |
| `scatterMinSep` | `104` | `[40, 400]` | `px` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 角色两两最小期望间距 $d_{\min}$。决定散射后队友站位疏密；增大更舒展但窄房更易触及退化约束。 |
| `scatterWallClearance` | `88` | `[0, 200]` | `px` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 离墙障碍距离场（SDF）安全余量 $r_{\text{wall}}$。在可行域内部推离墙角与障碍边缘，防止角色贴墙卡模。 |
| `scatterAvoidRadius` | `84` | `[32, 240]` | `px` | `src/multiplayer/nav_scatter.lua` | 动态角色避障感知半径。控制行进间优先级礼让与右手切向滑移的触发距离。 |
| `scatterConeDeg` | `160` | `[30, 360]` | `deg` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 避开背后方向的前向散射总扇角（默认 `160°` 即半角 `±80°`）。约束散射落点优先分布在出生朝向前方视野内，`360°` 等价于关闭扇区约束。 |
| `scatterHeadingJitterDeg` | `20` | `[0, 90]` | `deg` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 最终目标朝向的旋转不变随机化幅度（`±20°`）。按 `(mapLoad, anchorQuantized, seat)` 确定性哈希生成，消除克隆人式齐刷刷朝向；`0` 关闭随机化。 |
| `scatterAnchorWeight` | `1.0` | `[0.01, 100]` | `1` | `src/multiplayer/nav_scatter.lua` | 贴近出生锚点二次权重 $w_a$。基准能量尺度，越大则编队越紧靠锚点。 |
| `scatterMoveWeight` | `0.15` | `[0, 50]` | `1` | `src/multiplayer/nav_scatter.lua` | 顺应当前站位防交叉惯性权重 $w_m$。轻度偏好当前所在方位，减少多人互换位置造成的路径交叉。 |
| `scatterSepWeight` | `25.0` | `[0.1, 200]` | `1` | `src/multiplayer/nav_scatter.lua` | 两两防重叠二次惩罚权重 $w_s$。显著大于 $w_a$ 以保证优先拉开安全间距。 |
| `scatterWallWeight` | `6.0` | `[0, 100]` | `1` | `src/multiplayer/nav_scatter.lua` | 障碍距离场余量惩罚权重 $w_b$。在离墙余量不足 $r_{\text{wall}}$ 时提供平滑内推梯度。 |
| `scatterConeWeight` | `36.0` | `[0, 200]` | `1` | `src/multiplayer/nav_scatter.lua` | 前向扇角二阶锥铰链惩罚权重 $w_{\text{cone}}$。高于 $w_s$ 以避免个别席位被挤出前向扇区，同时受可行域硬约束保护（前方死墙时优雅退化）。 |
| `scatterApproachDist` | `75` | `[0, 200]` | `px` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 末段「边走边转身」切线进近作用距离。在此距离内且与目标朝向同半球（`align > 0.35`）时平滑偏转跑动方向；`0` 关闭曲线进近。 |
| `scatterMinContract` | `0.65` | `[0.50, 0.99]` | `1` | `src/multiplayer/nav_scatter.lua`, `src/hack/seat_nav.lua` | 末段进近 Lyapunov 严格单调收缩下界 $\mathbf{v}\cdot\hat{\mathbf{u}}$。保证每步距目标严格递减，从数学上杜绝绕后兜圈或震荡。 |

---

## Group 2: `seat_nav`（引擎窄适配 + 三级缓存 + 闭环巡航，20 项）

| Key | Default | Range `[min, max]` | Unit | 模块 / Module | 物理/数学意义与调参影响 / Meaning & Tuning Impact |
| --- | --- | --- | --- | --- | --- |
| `seatNavL1Limit` | `2048` | `[128, 16384]` (int) | `entries` | `src/hack/seat_nav.lua` | L1 房间静态障碍格缓存上限。切房（`MapLoads` 变更）自动清空，防止同房反复调用 `IsLocationBlocked` FFI，同时硬控内存上界。 |
| `seatNavL2Limit` | `24` | `[4, 256]` (int) | `domains` | `src/hack/seat_nav.lua` | L2 局部连通域与 SDF 的 LRU 缓存上限。复用同房邻近锚点的 Flood-Fill 与距离场计算结果。 |
| `seatNavL3Limit` | `32` | `[4, 256]` (int) | `solutions` | `src/hack/seat_nav.lua` | L3 散射终点解 LRU 缓存上限。重复配置与朝向请求零 QP 开销直接命中。 |
| `seatNavArrivalTol` | `96` | `[24, 240]` | `px` | `src/hack/seat_nav.lua` | 到达距离容差。寻路结束时若距终点仍大于此值，触发带特效的 `TeleportAction.run` 安全兜底，确保绝不卡死在远端。 |
| `seatNavOverlapRadius` | `64` | `[24, 200]` | `px` | `src/hack/seat_nav.lua` | 触发解重叠穿人（`PhasingFlags["H2TSeatNav"]`）与散开的起始两两间距阈值。 |
| `seatNavSteerStepSec` | `0.03` | `[0.01, 0.10]` | `s` | `src/hack/seat_nav.lua` | 权威 ~30 Hz 闭环比例控制步进周期。越小响应越细密但协程调度更频繁，过大易在弯道过冲。 |
| `seatNavStallTimeoutSec` | `0.75` | `[0.20, 5.0]` | `s` | `src/hack/seat_nav.lua` | 无进展卡滞判定超时。若连续此时间内距当前路点未缩进 `> 3 px`，立即转入 `TeleportAction` 安全兜底并释放锁。 |
| `seatNavDefaultTimeoutSec` | `5.0` | `[0.5, 30.0]` | `s` | `src/hack/seat_nav.lua` | 单次 `SeatNavMove` 接管寻路的默认总超时保护，保证极端地形下也必在有限时间内释放 `seatNav` 输入锁。 |
| `seatNavAutoDoorClearance` | `48` | `[0, 240]` | `px` | `src/hack/seat_nav.lua` | 房间内活跃 `AutoActivate` `DeathAreaSwitchRoom` 门触发圆盘外扩安全排斥余量（与门自身 `InteractDistance` 相加），从可行域层面杜绝多人散射误触返回门。 |
| `seatNavAutoDoorDefaultRadius` | `420` | `[60, 1200]` | `px` | `src/hack/seat_nav.lua` | 当 `AutoActivate` `DeathAreaSwitchRoom` 门对象缺失 Lua `InteractDistance` 字段时使用的显式兜底触发半径（同时触发 `Fallback.record(..., "auto_door_radius_missing")`）。 |
| `seatNavAutoDoorSearchRings` | `3` | `[1, 8]` (int) | `rings` | `src/hack/seat_nav.lua` | 锚点落入 `AutoActivate` 切图门触发圆盘内时，向外同心扫描可行投影点的搜索圈数。 |
| `seatNavAutoDoorAngleSteps` | `12` | `[4, 36]` (int) | `steps` | `src/hack/seat_nav.lua` | 锚点出盘扫描半圆角度细分步数（步角由 `math.pi / steps` 导出，零硬编码 `pi/12`）。 |
| `seatNavSpawnDomainMarginPx` | `24` | `[0, 120]` | `px` | `src/hack/seat_bind.lua` | 构筑客机出生连通域时在 `MAX_SPAWN_POINT_DIST` 外附加的搜索半径余量。 |
| `seatNavFormationMinSepPx` | `112` | `[48, 240]` | `px` | `src/hack/seat_bind.lua`, `src/hack/seat_world.lua`, `src/hack/flashback.lua` | 出生落点、回忆归位、世界传送与进房移动扇出的多席最小两两间距。 |
| `seatNavEntranceAlignMinSepPx` | `104` | `[48, 240]` | `px` | `src/hack/seat_bind.lua` | 进房入口对齐与解重叠散开的多席最小两两间距。 |
| `seatNavExitGatherMinSepPx` | `96` | `[48, 240]` | `px` | `src/hack/exit_door.lua` | 出口门前多席集结散射的最小两两间距。 |
| `seatNavExitGatherMaxRadiusPx` | `240` | `[96, 600]` | `px` | `src/hack/exit_door.lua` | 出口门前多席集结散射的最大半径。 |
| `seatNavExitGatherWalkMaxDistPx` | `450` | `[120, 1200]` | `px` | `src/hack/exit_door.lua` | 出口门前集结允许步行趋近的最大距离，超过该距离直接走安全 `TeleportAction`。 |
| `seatNavExitGatherTimeoutSec` | `1.5` | `[0.3, 10.0]` | `s` | `src/hack/exit_door.lua` | 出口门前集结单席步行超时上限，超时自动安全传送落位。 |
| `seatNavResidualTurnTolDeg` | `25.0` | `[2.0, 90.0]` | `deg` | `src/hack/seat_nav.lua` | 末段曲线进近结束后的残余朝向角容差，仅当偏角超过此值时才执行收尾 `SetAngle` 精修。 |

---

## Group 3: `own_seat`（客机本地预测与 60 Hz 暂停闭环跟踪，17 项）

| Key | Default | Range `[min, max]` | Unit | 模块 / Module | 物理/数学意义与调参影响 / Meaning & Tuning Impact |
| --- | --- | --- | --- | --- | --- |
| `ownSnapThreshold` | `96` | `[32, 320]` | `px` | `src/client/own_seat.lua` | 超阈值直接瞬移纠偏的距离边界。预测误差大于此值（或显式传送/受击击退）时立即对齐，避免长距离穿墙滑移。 |
| `ownDeadband` | `4` | `[0, 24]` | `px` | `src/client/own_seat.lua` | 自由移动预测误差死区。小于等于此值时不施加任何微调，消除静止或小步跑时的画面微抖；同时参与不变量 `sync_bounded` 默认容差计算 `max(ownDeadband * 2, 12)`。 |
| `ownSmoothSeconds` | `0.10` | `[0.02, 0.50]` | `s` | `src/client/own_seat.lua` | 误差平滑吸收时间窗。处于 `(ownDeadband, ownSnapThreshold]` 间的自由预测偏差在此时间窗内线性平滑吸收。 |
| `ownTurnThreshold` | `20` | `[2, 90]` | `deg` | `src/client/own_seat.lua` | 自由移动朝向纠偏角度阈值。仅当权威与本地朝向角差超过此值时纠偏，避免与玩家本地转向打架。 |
| `ownPauseDeadzone` | `6` | `[1, 24]` | `px` | `src/client/own_seat.lua` | 暂停闭环 `localPad` 到达停步死区。进入此半径内释放虚拟摇杆并刹停，消除终点往复微震。 |
| `ownPauseFullStickDist` | `18` | `[8, 96]` | `px` | `src/client/own_seat.lua` | 暂停闭环满摇杆推力距离阈值。误差 $\ge$ 此距离时给满摇杆推力，进入其内按比例线性减速停稳。 |
| `ownPauseLeadMax` | `26` | `[0, 64]` | `px` | `src/client/own_seat.lua` | 暂停闭环 1-step 速度前馈上限。抵消 1 帧快照延迟以贴紧权威位置，同时限幅防止冲入墙体或越过终点。 |
| `ownPauseSettleGraceSec` | `0.10` | `[0.02, 0.50]` | `s` | `src/client/own_seat.lua` | 权威停步后的刹停确认宽限时间。在此宽限后确认权威不再移动，调用 `Stop()` 并切回 `AddInputBlock` 静止态。 |
| `ownPauseReleaseGraceSec` | `0.15` | `[0.02, 0.50]` | `s` | `src/client/own_seat.lua` | 暂停驱动释放后的上行静默防回传缓冲时间（`pauseNeutralUntil`），杜绝客机将自身 `localPad` 残余轴值误回传给权威。 |
| `ownPauseTurnDeg` | `2.0` | `[0.5, 20]` | `deg` | `src/client/own_seat.lua` | 暂停静止态朝向精修角度死区。停稳后将本地英雄朝向对齐至权威最终朝向 `authA` 的容差。 |
| `ownHitHoldSec` | `0.5` | `[0.05, 3.0]` | `s` | `src/client/own_seat.lua` | 权威报告本席受击后的瞬移纠偏保持窗口，防止击退期间平滑滤波引入残差。 |
| `ownPauseMinStick` | `0.32` | `[0.05, 1.0]` | `1` | `src/client/own_seat.lua` | 暂停闭环死区外虚拟摇杆最小推力幅值，保证近距收敛利落停稳不爬行。 |
| `ownPauseLeadGain` | `0.65` | `[0.0, 2.0]` | `1` | `src/client/own_seat.lua` | 权威移动期间暂停闭环 1-step 速度前馈比例增益。 |
| `ownPauseMoveSuccessDist` | `6` | `[1, 32]` | `px` | `src/client/own_seat.lua` | 暂停闭环因 `localPad` 不可用显式降级至引擎 `Move()` 时的 `SuccessDistance` 到达阈值。 |
| `ownSteadyIdleSec` | `1.0` | `[0.1, 10.0]` | `s` | `src/client/own_seat.lua` | 连续无输入判定进入稳态误差读数的静止时长阈值（D079 定义）。 |
| `ownHistoryLimit` | `256` | `[16, 2048]` (int) | `samples` | `src/client/own_seat.lua` | 本席本地预测输入序号 `history` 环形历史记录最大条数。 |
| `ownErrorSampleLimit` | `4096` | `[64, 32768]` (int) | `samples` | `src/client/own_seat.lua` | 单局保留用于计算误差中位/P95/最大值的对账误差样本容量上限。 |

---

## Group 4: `authority_obs`（流控、服务端参数、环形日志与显式轮询，19 项）

| Key | Default | Range `[min, max]` | Unit | 模块 / Module | 物理/数学意义与调参影响 / Meaning & Tuning Impact |
| --- | --- | --- | --- | --- | --- |
| `hubStreamBgBytesPerSec` | `65536` | `[8192, 1048576]` (int) | `B/s` | `src/authority/hub_stream.lua`, `src/hack/hub_mode.lua` | 后台预热与增量十字路状态流控速率（默认 `64 KB/s`），避免后台同步挤占战斗帧带宽；兼容旧键 `hubStreamBytesPerSecond`。 |
| `hubStreamSyncBurstBytesPerSec` | `4194304` | `[262144, 33554432]` (int) | `B/s` | `src/authority/hub_stream.lua`, `src/hack/hub_mode.lua` | 同步点阻塞提交（进房/重装/声明/合流）的突发流控速率（默认 `4 MB/s`），确保多 MB 十字路状态在 `< 0.5–1 s` 内完成提交；兼容旧键 `hubStreamCommitBytesPerSecond`。 |
| `ringLogCapacity` | `512` | `[16, 8192]` (int) | `entries` | `src/authority/ring_log.lua`, `src/reload.lua` | 权威 O(1) 固定容量环形缓冲日志条数上限（同时决定 `authority-ring.log` 覆盖写入最大行数与 `/api/logs` 最大保留条数），杜绝内存与磁盘无限增长。 |
| `serverHandshakeTimeoutSec` | `2.0` | `[0.5, 30.0]` | `s` | `src/authority/server.lua` | 新连接完成 `hello` 握手及拒绝/离场优雅关闭的最长等待期限。 |
| `serverMaxWatchers` | `4` | `[0, 32]` (int) | `peers` | `src/authority/server.lua` | 权威端允许并发接入的最大只读 `watch` 观察连接数量。 |
| `serverInputMapLimit` | `256` | `[32, 2048]` (int) | `entries` | `src/authority/server.lua` | 单席位客户端输入 `seq` 到权威内部 `SubmitInput` 序号映射表容量上限。 |
| `serverAcceptsPerPoll` | `16` | `[1, 128]` (int) | `conns` | `src/authority/server.lua` | 单次 `Server:poll` 循环最多接受的新 TCP/Steam 连接数，防止连接风暴拖慢主线程。 |
| `serverStepDtMinSec` | `0.01` | `[0.001, 0.10]` | `s` | `src/authority/server.lua` | 权威每步流控令牌桶时间步长 `stepSeconds` 的钳位下界。 |
| `serverStepDtMaxSec` | `0.25` | `[0.05, 2.0]` | `s` | `src/authority/server.lua` | 权威每步流控令牌桶时间步长 `stepSeconds` 的钳位上界，防止主线程卡顿后瞬时透支大量带宽。 |
| `serverStepDtDefaultSec` | `0.05` | `[0.01, 0.25]` | `s` | `src/authority/server.lua` | 权威首步（尚无上帧时间戳）使用的默认步长时间。 |
| `serverMaxRequestsPerPoll` | `64` | `[8, 1024]` (int) | `reqs` | `src/authority/server.lua` | 单连接在两次权威步进之间允许缓存的最大待处理请求条数。 |
| `hubStreamMissingDtSec` | `0.05` | `[0.005, 0.50]` | `s` | `src/authority/hub_stream.lua` | `Stream.take` 收到缺失或非法 `dt` 时使用的显式兜底步长（独立于突发窗口下限，同时记录 `hub_stream_missing_dt`）。 |
| `hubStreamBurstMinWindowSec` | `0.05` | `[0.005, 0.50]` | `s` | `src/authority/hub_stream.lua` | 同步点突发提交计算单步令牌桶容量时的最小时间窗下限。 |
| `hubStreamCommitStepCapBytes` | `524288` | `[16384, 8388608]` (int) | `B` | `src/authority/hub_stream.lua` | 同步点阻塞提交单步令牌桶字节容量上限（默认 `512 KB`）。 |
| `hubStreamManifestHeadroomBytes` | `256` | `[64, 4096]` (int) | `B` | `src/authority/hub_stream.lua` | 基础令牌桶在单块 `CHUNK` 外附加的清单帧头字节余量。 |
| `cutsceneWaitPollSec` | `0.05` | `[0.001, 0.50]` | `s` | `src/hack/cutscene.lua` | 权威过场屏障缺失 `waitUntil` 时显式降级轮询 `g.wait` 的间隔秒数。 |
| `talkGatherWaitPollSec` | `0.10` | `[0.005, 0.50]` | `s` | `src/hack/dialogue.lua` | 权威主线对话集结缺失 `waitUntil` 时显式降级轮询 `g.wait` 的间隔秒数。 |
| `roomSyncWaitPollSec` | `0.001` | `[0.001, 0.10]` | `s` | `src/hack/room_sync_hook.lua` | 权威进房同步屏障缺失 `waitUntil` 时显式降级轮询 `g.wait` 的间隔秒数。 |
| `fallbackMaxRecent` | `32` | `[4, 512]` (int) | `entries` | `src/multiplayer/mp_api.lua` | `MpApi.Fallback` 环形记录保留的最近兜底事件最大条数。 |

---

## Group 5: `agent_bridge`（纯玩家观测桥接、队友感知与 A\* 导航参数，14 项）

| Key | Default | Range `[min, max]` | Unit | 模块 / Module | 物理/数学意义与调参影响 / Meaning & Tuning Impact |
| --- | --- | --- | --- | --- | --- |
| `agentObservePeriodSec` | `0.10` | `[0.02, 2.0]` | `s` | `src/client/agent_bridge.lua` | `player-observe.json` 原子导出节流周期（默认 10 Hz）。更小则感知延迟更低，更大则降低本地序列化与磁盘写入开销。 |
| `agentViewportHalfW` | `1050` | `[300, 3000]` (int) | `px` | `src/client/agent_bridge.lua` | 导出到 `viewport.halfW` 的玩家可见横向半视距，用于指导上层规划在可视范围内的目标选择。 |
| `agentViewportHalfH` | `650` | `[200, 2000]` (int) | `px` | `src/client/agent_bridge.lua` | 导出到 `viewport.halfH` 的玩家可见纵向半视距，与 `agentViewportHalfW` 配合界定同屏感知窗。 |
| `agentNearInteractableDistPx` | `380` | `[60, 1500]` | `px` | `src/client/agent_bridge.lua` | 同图队友匹配最近可交互对象 `nearInteractable` 的距离上限（像素）。超过此距离时不绑定近邻对象。 |
| `agentAllyMoveSpeedEpsPx` | `15` | `[1, 200]` | `px/s` | `src/client/agent_bridge.lua` | 判定队友 `moving = true` 的瞬时移动速度死区（`px/s`），过滤静止抖动与微小对齐漂移。 |
| `agentMaxInteractables` | `64` | `[8, 256]` (int) | `entries` | `src/client/agent_bridge.lua` | `player-observe.json` 顶层 `interactables[]` 按距离排序后的最大导出条目数，防止超大场景快照膨胀。 |
| `agentMaxAllyTraits` | `12` | `[1, 32]` (int) | `entries` | `src/hack/world_view.lua`, `src/client/agent_bridge.lua` | 权威 `hud[seat].tr` 同步与桥接暴露的队友主要祝福/特性条数上限（过滤 `DummyWeapon*` 与隐藏项并稳定排序）。 |
| `agentNavGridStepPx` | `40` | `[32, 200]` (int) | `px` | `src/client/agent_bridge.lua` | 全房静态地形 BFS 网格步长（像素），用于生成 `nav-grid-<room>.json` 并直接驱动 Python 端全房 A\* 寻路。 |
| `agentNavGridMaxCells` | `14400` | `[256, 16384]` (int) | `cells` | `src/client/agent_bridge.lua` | 单房静态地形 BFS 烘焙的最大访问格数上限，控制单次切图建图耗时上界与网格文件体积。 |
| `agentNavGridMaxRadiusPx` | `7600` | `[1000, 20000]` (int) | `px` | `src/client/agent_bridge.lua` | 全房静态地形 BFS 从英雄出生点出发的最大扫描半径（像素），覆盖大型地牢与十字路口全场域。 |
| `agentRadarProbeDistPx` | `160` | `[60, 500]` (int) | `px` | `src/client/agent_bridge.lua` | 8 方向局部障碍雷达 `nearbyClearance` 基准探测距离（三环探测距离为 `0.625x / 1.375x / 2.125x`，默认 `100 / 220 / 340 px`）。 |
| `agentExternalIdleGraceSec` | `8.0` | `[0.5, 60.0]` | `s` | `src/client/agent_bridge.lua` | 外部 `agy` AI 停止发送控制或文件 RPC 后的宽限时长；超过此值后内置 `ai_companion` 模态兜底自动恢复接管。 |
| `agentInputPeriodSec` | `0.04` | `[0.01, 0.50]` | `s` | `src/client/agent_bridge.lua` | `AgentBridge` 轮询本地 `own-input.txt` 与模态文件 RPC 的节流周期（默认 ~25 Hz）。 |
| `agentMaxEvents` | `32` | `[4, 256]` (int) | `events` | `src/client/agent_bridge.lua` | `AgentBridge` 在观测快照中保留的最近事件环形队列容量上限。 |

---

## Group 6: `net_sync`（时钟同步、自适应抖动缓冲、RTT、HUD 与十字路口纯视觉插值，37 项）

| Key | Default | Range `[min, max]` | Unit | 模块 / Module | 物理/数学意义与调参影响 / Meaning & Tuning Impact |
| --- | --- | --- | --- | --- | --- |
| `viewClockJumpResetSec` | `1.0` | `[0.2, 10.0]` | `s` | `src/client/view.lua` | 本地挂钟跳变超过此阈值（如系统休眠或 `World::Stop()` 恢复）时重置到达样本窗，防止污染速率与抖动估计。 |
| `viewJitterSampleCapSec` | `0.25` | `[0.05, 2.0]` | `s` | `src/client/view.lua` | 单次快照到达间隔抖动样本的钳位上限，防止单帧瞬时卡顿将 EWMA 抖动长期拉爆。 |
| `viewJitterEwmaAlpha` | `0.0625` | `[0.01, 0.5]` | `1` | `src/client/view.lua` | RFC-3550 到达抖动估计的 EWMA 权重系数（默认 `1/16 = 0.0625`）。 |
| `viewRateMinWindowSec` | `0.2` | `[0.05, 2.0]` | `s` | `src/client/view.lua` | 计算权威时钟与本地时钟比率 `view.rate` 所需的最小样本时间跨度。 |
| `viewBufferInitJitterFactor` | `0.5` | `[0.0, 2.0]` | `1` | `src/client/view.lua` | 尚未收到足够抖动样本前，自适应缓冲使用的初始抖动估计（以快照周期倍计）。 |
| `viewBufferMinPeriods` | `1.15` | `[0.5, 3.0]` | `periods` | `src/client/view.lua` | 自适应抖动缓冲的最小渲染延迟下界（以快照周期计）。 |
| `viewBufferMaxPeriods` | `4.0` | `[1.5, 12.0]` | `periods` | `src/client/view.lua` | 自适应抖动缓冲的最大渲染延迟上界（以快照周期计）。 |
| `viewBufferJitterGain` | `3.0` | `[0.5, 8.0]` | `1` | `src/client/view.lua` | 自适应目标缓冲公式 `minDelay + gain * J * rate` 中的抖动增益系数。 |
| `viewBufferShrinkRate` | `0.02` | `[0.001, 0.25]` | `1/s` | `src/client/view.lua` | 网络抖动回落时自适应缓冲窗口平滑收缩的最大斜率，避免渲染时间突跳。 |
| `viewBufferStarveBumpPeriods` | `0.25` | `[0.05, 2.0]` | `periods` | `src/client/view.lua` | 发生渲染缓冲饥饿（`renderTime > newest.time`）时向抖动估计叠加的惩罚步长（周期倍）。 |
| `viewTeleportJumpDistPx` | `350` | `[100, 1500]` | `px` | `src/client/view.lua` | 非弹体实体单步位移超过此阈值时跳过线性插值直接步进，防止未挂钩瞬移造成穿墙滑行。 |
| `viewTeleportMaxSpeedPx` | `2200` | `[600, 8000]` | `px/s` | `src/client/view.lua` | 跨长帧间隔计算非瞬移最大允许速度上限，用于动态放大单步瞬移距离阈值。 |
| `viewFallbackMoveRecoverSec` | `0.35` | `[0.05, 2.0]` | `s` | `src/client/view.lua` | 处于事件兜底动画的木偶持续移动超过此时间后恢复派生步态动画，防止滑步卡姿。 |
| `viewDelayPeriods` | `2` | `[1, 8]` (int) | `periods` | `src/client/view.lua` | 未启用自适应缓冲时的固定快照插值延迟周期数。 |
| `viewOffsetWindow` | `20` | `[4, 120]` (int) | `samples` | `src/client/view.lua` | 用于估算权威时钟偏移与速率的最近快照到达时间戳滑动窗口容量。 |
| `clientRttEwmaAlpha` | `0.25` | `[0.05, 1.0]` | `1` | `src/client/connection.lua` | 客户端 `ping`/`pong` 实测 RTT 的指数滑动平均权重。 |
| `clientPingInitDelaySec` | `0.5` | `[0.05, 5.0]` | `s` | `src/client/connection.lua` | 客户端入房连接后发出首个 RTT `ping` 探测包前的初始延迟。 |
| `clientPingIntervalSec` | `1.0` | `[0.2, 10.0]` | `s` | `src/client/connection.lua` | 客户端周期性发送轻量 RTT `ping` 探测包的时间间隔。 |
| `clientPingWindow` | `16` | `[4, 128]` (int) | `probes` | `src/client/connection.lua` | 客户端在内存中保留用于匹配 `pong` 的最近 `ping` 序号发送时间窗长度。 |
| `netHudRefreshSec` | `0.5` | `[0.1, 5.0]` | `s` | `src/client/net_hud.lua` | 局内右上角网络状态 HUD 的最小文本刷新间隔，避免每帧重建 `TextBox`。 |
| `netHudBwSampleSec` | `0.25` | `[0.05, 2.0]` | `s` | `src/client/net_hud.lua` | 计算下行字节速率（KB/s）的最小时间采样跨度。 |
| `netHudRttWarnMs` | `50` | `[10, 500]` | `ms` | `src/client/net_hud.lua` | 网络 HUD RTT 颜色由绿转黄（警告）的毫秒阈值。 |
| `netHudRttBadMs` | `120` | `[30, 1000]` | `ms` | `src/client/net_hud.lua` | 网络 HUD RTT 颜色由黄转红（高延迟）的毫秒阈值。 |
| `netHudDefaultScreenWidthPx` | `1920` | `[640, 7680]` (int) | `px` | `src/client/net_hud.lua` | 引擎未提供 `ScreenWidth` 时网络 HUD 计算右上角坐标使用的显式兜底屏幕宽度（同时触发 `Fallback.record`）。 |
| `hubPeerStopGraceSec` | `0.15` | `[0.02, 1.0]` | `s` | `src/client/hub_local.lua` | 十字路口队友木偶纯视觉防抖宽限：停步超过此时间后再由 `MelinoeRun` 切回 `MelinoeIdle`。 |
| `hubPeerInterpRate` | `18.0` | `[2.0, 60.0]` | `1/s` | `src/client/hub_local.lua` | 十字路口队友木偶 20 Hz 位置采样到高帧率渲染的纯视觉指数插值平滑速率。 |
| `hubPeerActClipTimeoutSec` | `0.35` | `[0.05, 2.0]` | `s` | `src/client/hub_local.lua` | 十字路口非原生队友木偶播放武器攻击动画后的纯视觉自动回待机超时。 |
| `viewDefaultPeriodSec` | `0.05` | `[0.005, 0.50]` | `s` | `src/client/view.lua` | 仅收到 1 帧权威快照时尚无间隔样本时 `View.period` 使用的默认快照周期（独立于服务端 `serverStepDtDefaultSec`）。 |
| `viewSnapshotKeep` | `40` | `[4, 256]` (int) | `snaps` | `src/client/view.lua` | `View` 缓冲区最多保留的近期权威快照帧数。 |
| `viewMaxEvents` | `8192` | `[256, 65536]` (int) | `events` | `src/client/view.lua` | `View` 最多保留的待播放 `ev2` 呈现事件队列条数。 |
| `viewTeleportMinSpanSec` | `0.10` | `[0.01, 1.00]` | `s` | `src/client/view.lua` | `View.sample` 超过此快照时间跨度时按 `span * viewTeleportMaxSpeedPx` 动态放大单步瞬移判定上限。 |
| `hubPeerPresenceSec` | `0.05` | `[0.01, 0.50]` | `s` | `src/client/hub_local.lua` | 十字路口本地模式下上行发送 `hubPos` 位置同步帧的最小节流间隔。 |
| `hubPeerTeleportJumpPx` | `220` | `[80, 1600]` | `px` | `src/client/hub_local.lua` | 十字路口队友木偶单步位移超过此阈值时判定为瞬移并直接对齐（独立于战斗快照 `viewTeleportJumpDistPx`）。 |
| `hubPeerMoveEpsPx` | `2.0` | `[0.2, 32.0]` | `px` | `src/client/hub_local.lua` | 十字路口队友木偶判定进入移动态 `MelinoeRun` 的最小位移阈值。 |
| `hubPeerConvergeEpsPx` | `0.25` | `[0.05, 4.0]` | `px` | `src/client/hub_local.lua` | 十字路口队友木偶视觉插值残差平方低于此值时直接吸附到目标点。 |
| `hubPeerInterpAlphaCap` | `0.99` | `[0.50, 1.00]` | `1` | `src/client/hub_local.lua` | 十字路口队友木偶单帧平滑系数 `alpha` 超过此上限时直接吸附目标。 |
| `hubCheckTicksDefault` | `100` | `[10, 1000]` (int) | `ticks` | `src/client/hub_local.lua` | 十字路口本地模式定期发送状态摘要校验 `hubCheck` 的默认快照帧间隔。 |
