import { buildStateHash, getInitialLanguage, saveLanguage } from "../assets/spoilers.js";

const copy = {
  en: {
    pageTitle: "Tech: Computation-Graph Minimal Synchronization | Hades2Together",
    skip: "Skip to content",
    navHome: "Downloads",
    navTheory: "Minimal Sync",
    navExplorer: "Graph Explorer",
    navVisual: "Visibility Subgraph",
    navMilestones: "M0 Milestones",
    back: "Back to downloads",
    heroEyebrow: "TECH DEEP DIVE · COMPUTATION-GRAPH MINIMAL SYNCHRONIZATION",
    heroTitle: "Minimal Synchronization via Computation Graph",
    heroDesc: "Formalizing Hades II co-op as a single minimal-synchronization problem on the program computation graph: Class 1/2/3 shared-state ordering, deadline-aware min-cost flow streaming, runtime conflict-graph checking, and collection & abstraction of visibility-only sink primitives executed directly on the guest's native engine.",
    heroCtaExplorer: "Open interactive graph explorer",
    heroCtaVisual: "Visibility-only subgraph (479 scripts)",
    heroCtaTheory: "Read theory & benchmarks",
    statNodesLabel: "Traced nodes (112 actions · 836 states · 6 sync points)",
    statEdgesLabel: "Edges (113 mem_fence · 279 conflicts · 1,822 R/W)",
    statNetflowLabel: "Urgent sync p95 latency reduction (netflow EDF + dedup)",
    statViolLabel: "Runtime serializability violations caught by serialcheck",
    theoryEyebrow: "MODULE A · MINIMAL SYNC THEORY & PRACTICE",
    theoryTitle: "From Lockstep to Provably Minimal Synchronization",
    theoryIntro: "Instead of synchronizing every frame or blindly replicating every Lua table, Hades2Together models every player action as a computation-graph node with explicit Read/Write sets on partitioned table keys (D070–D073).",
    formalTag: "D071 · SERIALIZABILITY FORMALIZATION",
    formalTitle: "Co-op = Multi-Core Serializable Computation",
    formalBody: "Correctness means the outcome of concurrent player actions is equivalent to some serial execution order on the authority. Two actions whose write sets are disjoint—or whose shared writes commute—need zero waiting. Only non-commutative writes or cross-seat read-after-write dependencies (mem_fence) require synchronization barriers.",
    c1Badge: "Class 1",
    c1Title: "Personal State Only",
    c1Rule: "Writes only seat-local / derived keys → execute locally immediately, zero sync wait.",
    c1Why: "No second writer exists for a seat's private wallet, hero state, or private NPC talk, so any interleaving is trivially serializable.",
    c2Badge: "Class 2",
    c2Title: "Commutative World Reduction",
    c2Rule: "Writes world keys with commutative operators (sum / union / max / once) → run locally, authority reduces.",
    c2Why: "Because sum, union, max, and once are associative and commutative, applying deltas in any arrival order produces the identical world state.",
    c3Badge: "Class 3",
    c3Title: "Exclusive Write & mem_fence Barriers",
    c3Rule: "Writes exclusive world keys or reads cross-seat effects (buffs, stacks, world purchases, cutscene locks) → barrier, lease, or read-version check.",
    c3Why: "Order changes the outcome (e.g., Origination 1.5x dual-curse check, Zeus Blitz 120-damage burst, garden plot harvest), so a total order is enforced.",
    reachTag: "D073 / D078 · SEPARATION OF CONCERNS",
    reachTitle: "Reachability vs. Visibility",
    reachBody: "Correctness depends strictly on state reachability (personal, map-scoped, or global). Visual presentation—remote animations, VFX, camera, and non-locking combat speech (ev2 speech)—lives in the display layer and converges eventually without entering sync barriers.",
    reachPt1: "Map-scoped states (reach = map:Room) never conflict with players in another map, enabling free local Crossroads navigation (D068).",
    reachPt2: "Display-layer reads are explicitly barred from feeding correctness writes; serialcheck flags any violation as uncommitted_visible.",
    combatTag: "D070 / D071 · COMBAT MEM_FENCE REALITY",
    combatTitle: "Why Combat Uses Authority Ledger + Local own_seat Prediction",
    combatBody: "Static tracing of 24 retail combat actions revealed 19/24 (79.2%) are Class 3, with 12/24 linked by 112 mem_fence edges across 24 shared keys. In live dual-seat blessed combat, cross-seat mem_fence fires at 1.29/s (~20/room) and 38%–62.5% of hits carry multipliers or overkill clamps.",
    combatPt1: "Naive client-side damage sum would suffer 4.5%–18.3% stale-state conflicts per RTT and up to 88%–91.7% overkill misprediction.",
    combatPt2: "H2T's own_seat local movement/aim prediction + authority damage ledger achieved 0.0 px position error (median/p95/max) and 0 viewGuard errors.",
    netflowTag: "D074 / D076 · MIN-COST FLOW STREAMING (NETFLOW)",
    netflowTitle: "Deadline-Aware Bandwidth Scheduling & Shared Encoding Dedup",
    netflowBody: "Background state units stream continuously under per-seat (64 KB/s) and authority aggregate (192 KB/s) budgets, while sync points emit only tiny hubCommit markers. Modeling stream scheduling as a discrete-time min-cost flow eliminates FIFO head-of-line blocking and redundant multi-seat world encoding.",
    kpiLatency: "Urgent sync p95 latency",
    kpiEncode: "Shared world encode savings",
    thSeats: "Seats",
    thFifoP95: "FIFO Urgent p95",
    thOnlineP95: "EDF + Dedup Urgent p95",
    thMiss: "Deadline Miss (FIFO → Online)",
    thEncode: "World Encode Saved",
    netflowNote: "Source: docs/research/netflow.md (1.7 MB Crossroads entry + 3× roomEnd + 260 KB refresh + concurrent claim/merge/depart; netflow.py SSP solver & hub_stream.lua online scheduler).",
    serialTag: "D076 · RUNTIME SERIALIZABILITY CHECKER (SERIALCHECK)",
    serialTitle: "Automated Conflict-Graph Verification Across 4 Violation Classes",
    serialBody: "serialtrace.lua records live Authority & Guest read/write slices without altering table identity, and serialcheck.py builds a multi-version precedence graph (wr/rw/ww) to prove serializability or pinpoint the exact failing trace.",
    vkCycleTitle: "Precedence Cycle",
    vkCycleDesc: "Tarjan SCC > 1 in the conflict graph (e.g., two guests harvesting the same garden plot without claims → lost update).",
    vkOobTitle: "Out-of-Bounds Write",
    vkOobDesc: "Writing another seat's personal key, writing beyond map reach, or non-commutative mutation—caught the real Ctx.retask bug in L2-before-retask.",
    vkBarrierTitle: "Missing mem_fence",
    vkBarrierDesc: "Reading a stale version of an effect state after another seat already committed an update without read-version validation.",
    vkUncomTitle: "Uncommitted Visible",
    vkUncomDesc: "Reading streamed data before hubCommit arrives (D074), or allowing display-layer data to drive correctness writes (D073).",
    explorerEyebrow: "MODULE B · LIVE INTERACTIVE COMPUTATION GRAPH",
    explorerTitle: "Interactive Node & Edge Explorer",
    explorerIntro: "Directly powered by the real exported graph.json (retail Content/Scripts traces + live trio serialcheck runs). Pick a guided preset, filter by class/edge/segment, click any node or edge on the Canvas, or browse the searchable lists on mobile.",
    presetLabel: "Guided presets:",
    presetOverview: "Full overview",
    presetC1C3: "Class 1 local vs Class 3 barrier",
    presetMemfence: "Combat mem_fence barriers",
    presetViolations: "Serialcheck violations",
    presetHub: "Crossroads sync & claims",
    searchPlaceholder: "Search nodes, keys, files, descriptions…",
    filterSeg: "Segment",
    allSegments: "All segments",
    filterHop: "Neighborhood",
    hopAll: "All matching",
    hop1: "Selected 1-hop",
    hop2: "Selected 2-hop",
    tabCanvas: "Canvas",
    tabNodes: "Nodes",
    tabEdges: "Edges",
    tabViolations: "Violations",
    filterNodes: "Nodes:",
    chkC1: "Class 1",
    chkC2: "Class 2",
    chkC3: "Class 3",
    chkState: "States",
    chkSync: "Sync",
    filterEdges: "Edges:",
    chkRead: "Read",
    chkWrite: "Write",
    chkBarrier: "Barrier",
    chkConflict: "Conflict",
    chkFence: "mem_fence",
    lgC1: "Class 1 Action (Local)",
    lgC2: "Class 2 Action (Commutative)",
    lgC3: "Class 3 Action (Exclusive / Fence)",
    lgPersonal: "Personal / Derived State",
    lgWorldComm: "World Commutative",
    lgWorldExcl: "World Exclusive",
    lgSync: "Sync Barrier",
    lgFence: "mem_fence (RAW)",
    lgViol: "Violation (D076)",
    btnFit: "Fit",
    btnCenter: "Center",
    btnClear: "Clear",
    canvasHint: "Drag to pan · Wheel / pinch to zoom · Click any node or edge to inspect",
    loadMore: "Load more",
    loadingGraph: "Loading graph.json…",
    failedGraph: "Could not load graph.json.",
    footer: "Hades2Together · Minimal Synchronization & Computation Graph",
    sourceAction: "Source on GitHub",
    colSync: "Sync Barriers",
    colAction: "Player Actions (by Segment)",
    colState: "State Keys (by Partition)",
    statusCount: (vn, tn, ve, te) => `Showing ${vn}/${tn} nodes · ${ve}/${te} edges`,
    listNodesMeta: (shown, total) => `Showing ${shown} of ${total} matching nodes — click any item to inspect`,
    listEdgesMeta: (shown, total) => `Showing ${shown} of ${total} matching edges — click any item to inspect`,
    listViolMeta: (total) => `${total} runtime violations detected by serialcheck (1 real historical bug + 10 fault-injection checks)`,
    overviewTitle: "Graph Overview",
    overviewTip: "Click any node or edge on the Canvas (or switch to Nodes/Edges/Violations tabs) to inspect read/write sets, D071 serializability proof, and mem_fence dependencies.",
    btnShowOnCanvas: "Locate on Canvas",
    btnFocus1Hop: "Focus 1-hop neighborhood",
    btnFocus2Hop: "Focus 2-hop neighborhood",
    btnShowAll: "Exit neighborhood focus",
    kindLabels: { action: "Action", state: "State", sync: "Sync Barrier" },
    classLabels: { 1: "Class 1 · Personal (Local)", 2: "Class 2 · Commutative World", 3: "Class 3 · Exclusive / Barrier" },
    partLabels: { personal: "Personal", world: "World", derived: "Derived", unknown: "Unclassified" },
    mergeLabels: { sum: "sum", union: "union", max: "max", once: "once", exclusive: "exclusive" },
    edgeLabels: { read: "Read", write: "Write", barrier: "Barrier", conflict: "Conflict", fence: "mem_fence (RAW)" },
    violLabels: {
      cycle: "Precedence Cycle",
      out_of_bounds_write: "Out-of-Bounds Write",
      missing_barrier: "Missing Barrier",
      uncommitted_visible: "Uncommitted Visible",
      other: "Other Violation",
    },
    kvId: "ID",
    kvKind: "Kind",
    kvSegment: "Segment",
    kvArea: "Area",
    kvWhere: "File / Function",
    kvSource: "Trace Source",
    kvTable: "Table",
    kvKey: "Key",
    kvPartition: "Partition",
    kvMerge: "Merge Operator",
    kvReach: "Reachability",
    kvFrom: "From",
    kvTo: "To",
    kvTypes: "Conflict Types",
    kvSharedKey: "Shared Key",
    kvSyncRole: "Sync Role",
    secDesc: "Description",
    secClassReason: "Classification Rationale",
    secSerial: "Why Serializable (D071)",
    secWriteSet: "Write Set (W)",
    secReadSet: "Read Set (R)",
    secInEdges: "Incoming Edges",
    secOutEdges: "Outgoing Edges",
    secConflictStates: "Conflicting State Keys",
    secViolations: "Related Violations (D076)",
    secTrace: "Execution Trace",
    secNodesInvolved: "Involved Nodes",
    secEdgesInvolved: "Involved Edges",
    secFeaturedNodes: "Representative Nodes",
    secFeaturedViols: "Runtime Violations",
    syncRoleMinimal: "Minimal Sync Barrier / mem_fence",
    syncRoleConflict: "Requires Ordering (Exclusive Conflict)",
    syncRoleLocal: "Local / Commutative Data Edge",
    syncRoleViolation: "Violation Link (D076)",
    none: "None",
    inspectEdge: "edge",
    visualEyebrow: "MODULE C · VISIBILITY-ONLY SUBGRAPH (D073 / D095–D099)",
    visualTitle: "Visibility-Only Subgraph: Collection & Abstraction of Retail Presentation Primitives",
    visualIntro: "Gameplay computation and audio-visual rendering are not separate systems—they belong to the same program computation graph. The sole topological difference is that presentation nodes are visibility-only sinks: their outputs go only to the player's screen and speakers, with zero outgoing write edges back to shared gameplay state (D073).",
    cutTag: "COMPUTATION-GRAPH CUT PERSPECTIVE",
    cutTitle: "Why Sidebars, Boss Telegraphs & VFX Used to Disappear",
    cutBody: "Missing effects never meant rendering needed a separate architecture—it meant our minimal sync cut omitted upstream dependencies of visibility sink nodes: missing state read edges (failing to clear CurrentHubRoom caused state-driven sink HUDLogic to read stale camp state and hide itself) and missing event trigger edges (omitting CreateProjectileFromUnit, MapState.Reticles, StartRoomPresentation, or PopOverheadText from the cut and approximating them with fake BlankObstacle severed the stock engine's entire downstream visibility subgraph).",
    route1Badge: "Cut 1 · Rejected",
    route1Title: "Replicating the Entire Non-Deterministic Graph (Lockstep)",
    route1Body: "Cloning every node across every client diverges within seconds under non-deterministic wait(dt) coroutines, C++ physics/pathfinding, and randomized AI branching.",
    route2Badge: "Cut 2 · Early Phase 1 (Deprecated)",
    route2Title: "Severing the Stock Visibility Subgraph & Hand-Building Proxies",
    route2Body: "Cutting off stock presentation sinks and rebuilding ad-hoc BlankObstacle fakes, custom UI, and skipped StartRoomPresentation drops upstream state/event edges—losing sidebars (stale CurrentHubRoom), Boss rings/lasers (wrong GetProjectileDataValue(\"Graphic\") & dropped MapState.Reticles), and overhead cues.",
    route3Badge: "Cut 3 · H2T Unified Minimal Sync",
    route3Title: "Unified Minimal Cut: Shared State + Stock Visibility Sinks",
    route3Body: "On one unified computation graph, synchronize only minimal shared state and minimal upstream inputs to visibility sink nodes, then execute those sinks directly in the guest's stock engine: HUDLogic.lua (CurrentHubRoom = nil, D096), harmless CreateProjectileFromUnit + ExpireProjectiles & MapState.Reticles (D097), 7 major cutscenes (D095), StartRoomPresentation & banners (D098), and the D099 ev2 pres forwarder. Because sink nodes have zero outgoing write edges to shared state, D040 zero-side-effect isolation holds naturally.",
    scanScriptsLabel: "Stock Hades II Lua scripts statically scanned",
    scanFuncsLabel: "Stock Lua functions analyzed",
    scanSymbolsLabel: "Native engine C++ symbols audited",
    scanCatalogLabel: "Cataloged & abstracted visibility sink families & primitives",
    vpSearchPlaceholder: "Search symbol, decision (D095–D099), role, or sync strategy…",
    vpAllCats: "All 7 categories",
    vpAllStatuses: "All statuses",
    vpThCat: "Category",
    vpThSym: "Native Symbols",
    vpThCalls: "Call Sites",
    vpThStatus: "Status / Decision",
    vpThRole: "Visibility Sink Role",
    vpThDetail: "Cut & Execution",
    vpLoading: "Loading visual-primitives.json…",
    vpFailed: "Could not load visual-primitives.json.",
    vpEmpty: "No matching visibility primitives found.",
    vpExpand: "Details",
    vpCollapse: "Hide",
    vpDetailStatus: "Current status",
    vpDetailStrategy: "Minimal sync cut & native sink execution",
    vpCount: (shown, total) => `Showing ${shown} / ${total} primitives`,
  },
  "zh-CN": {
    pageTitle: "技术分享：基于计算图的最小同步｜Hades2Together",
    skip: "跳到主要内容",
    navHome: "下载页",
    navTheory: "最小同步理论",
    navExplorer: "计算图浏览器",
    navVisual: "纯可见性子图",
    navMilestones: "M0 剧情里程碑",
    back: "返回下载页",
    heroEyebrow: "技术分享 · 基于计算图的最小同步",
    heroTitle: "基于计算图的最小同步",
    heroDesc: "将《哈迪斯 II》联机统一建模为同一个程序计算图上的最小同步问题：以 1/2/3 类读写集划分、带期限最小费用流串流与运行时冲突图保障可串行化，并对 479 个原版脚本中的纯可见性汇节点（呈现原语）完成收集与抽象，直接交还原版引擎执行。",
    heroCtaExplorer: "进入交互式计算图浏览器",
    heroCtaVisual: "纯可见性子图（479 脚本）",
    heroCtaTheory: "阅读理论与实测数据",
    statNodesLabel: "真实追踪节点（112 行为 · 836 状态 · 6 同步点）",
    statEdgesLabel: "真实依赖边（113 mem_fence · 279 冲突 · 1,822 读写）",
    statNetflowLabel: "急需同步点 p95 延迟降低（netflow EDF + 编码去重）",
    statViolLabel: "serialcheck 运行时捕获的可串行化违例",
    theoryEyebrow: "模块 A · 基于计算图的最小同步理论与工程实践",
    theoryTitle: "从逐帧锁步到可证明的最小同步集合",
    theoryIntro: "Hades2Together 不再盲目逐帧同步或全表复制，而是把每个玩家行为建模为计算图节点，将其读集（R）与写集（W）落到分区的“表+键”上，在保证正确性的前提下求取最小同步集合（D070–D073）。",
    formalTag: "D071 · 问题形式化",
    formalTitle: "联机 = 多核可串行化计算",
    formalBody: "正确性标准是可串行化：多人并行执行的最终真值，必须等价于所有玩家行为按某个串行顺序在权威端执行的结果。写集不相交或满足交换律的行为零等待并发，仅对不可交换写或跨席写后读依赖（mem_fence）施加最小同步屏障。",
    c1Badge: "Class 1 · 一类",
    c1Title: "纯个人状态",
    c1Rule: "只写本席个人 / 派生表键 → 本地即刻执行，零同步等待。",
    c1Why: "个人钱包、英雄本地状态与私聊记录不存在第二个写者，任意并发交错天然等价于串行。",
    c2Badge: "Class 2 · 二类",
    c2Title: "可交换世界归约",
    c2Rule: "写世界键但合并满足交换律（sum / union / max / once）→ 本地执行，权威归约。",
    c2Why: "由于相加、集合并、取最大、一次性算子满足交换律与结合律，无论到达先后都能归约出唯一世界真值。",
    c3Badge: "Class 3 · 三类",
    c3Title: "互斥写与跨席屏障（mem_fence）",
    c3Rule: "不可交换世界写或读取他席效果状态（灼烧/霹雳/源起/世界购买/过场锁）→ 同步点、租约或读版本校验。",
    c3Why: "执行先后会改变游戏结果（如源起双诅咒 1.5x、宙斯霹雳 120 伤引爆、花园地块争抢），必须排出严格全序。",
    reachTag: "D073 / D078 · 可达性与可见性分离",
    reachTitle: "可达性决定正确性，可见性不进同步屏障",
    reachBody: "正确性只取决于状态可达性（本席个人、单图内可达 map:<Room>、全局世界）。动画、特效、镜头以及非锁操作战斗语音（ev2 speech）归属显示数据图层，只需最终一致，永不阻塞同步点。",
    reachPt1: "图内可达状态（reach = map:Room）与处于另一张图的队友零冲突，支撑十字路口本地自由探索与换房（D068）。",
    reachPt2: "禁止显示数据反向写入正确性状态；serialcheck 会将此类越界自动捕获为 uncommitted_visible 违例。",
    combatTag: "D070 / D071 · 战斗 mem_fence 屏障实测",
    combatTitle: "为何战斗采用权威账本 + 客端 own_seat 本地预测",
    combatBody: "对 24 项原版战斗原语静态追踪显示：19/24（79.2%）属 3 类互斥，12 项构成 112 条 mem_fence 写后读边（覆盖 24 个共享键）。双席带祝福实战中，跨席 mem_fence 频率达 1.29 次/秒（约 20 次/房），38%–62.5% 命中带倍率修正或残血截断。",
    combatPt1: "若强行客户端本地算伤害再按 sum 上报，单 RTT 就有 4.5%–18.3% 陈旧状态冲突，残血斩杀误差高达 88%–91.7%。",
    combatPt2: "现行 own_seat 本地移动/瞄准预测 + 权威伤害结算实测位置误差 0.0 px（中位/p95/最大）、viewGuard 0 报错且零假伤回滚。",
    netflowTag: "D074 / D076 · 带期限最小费用流串流调度（netflow）",
    netflowTitle: "按带宽预算持续串流，彻底消除 FIFO 队头阻塞",
    netflowBody: "后台状态在单席 64 KB/s 与权威聚合 192 KB/s 预算下持续预热串流，同步点仅发极小 hubCommit 切换可见性。将串流调度建模为离散时间带期限最小费用流并引入跨席共享世界编码缓存，在 1–4 席真实负载下大幅压缩延迟。",
    kpiLatency: "急需同步点 p95 延迟降低",
    kpiEncode: "多席共享世界编码节省",
    thSeats: "席位数",
    thFifoP95: "FIFO 急需 p95",
    thOnlineP95: "在线 EDF+去重 p95",
    thMiss: "截止违约率（FIFO → 在线）",
    thEncode: "世界编码节省",
    netflowNote: "数据来源：docs/research/netflow.md（1.7 MB 十字路口入口 + 3×换房增量 + 260 KB 后台刷新 + 并发 claim/merge/depart；netflow.py 最小费用流求解器与 hub_stream.lua 在线调度）。",
    serialTag: "D076 · 运行时可串行化检查器（serialcheck）",
    serialTitle: "从实机读写轨迹自动构建冲突图，精准揪出 4 类违例",
    serialBody: "serialtrace.lua 在不改变 Lua 表身份的前提下记录权威与访客的实时读写片段，serialcheck.py 构建多版本优先图（wr/rw/ww），自动证明可串行化或定位具体违例链路。",
    vkCycleTitle: "冲突图成环（cycle）",
    vkCycleDesc: "优先图存在强连通分量 > 1（例如两访客绕过申请同时本地收获同一花园地块导致丢失更新）。",
    vkOobTitle: "越界写（out_of_bounds_write）",
    vkOobDesc: "写了别席个人键、跨图写或对可交换键做不可交换操作——曾在 L2-before-retask 中揪出 Ctx.retask 真实缺陷。",
    vkBarrierTitle: "漏屏障（missing_barrier）",
    vkBarrierDesc: "一席已提交效果键写后，另一席随后仍读到写前旧版本且未做读版本校验（D071）。",
    vkUncomTitle: "未提交可见（uncommitted_visible）",
    vkUncomDesc: "未收到 hubCommit 便读取已串流版本（D074），或显示数据进入正确性判定（D073）。",
    explorerEyebrow: "模块 B · 真实计算图交互式浏览器",
    explorerTitle: "可交互「计算图节点与边」展示器",
    explorerIntro: "直接驱动真实导出的 graph.json（原版 Content/Scripts 追踪 + trio 实机 serialcheck 轨迹）。点击快捷导览预设、按类型/边/段筛选搜索，在画布点选任意节点或边，或在手机端切换列表视图逐条检视。",
    presetLabel: "精选导览：",
    presetOverview: "全部概览",
    presetC1C3: "1 类纯本地 vs 3 类屏障对比",
    presetMemfence: "战斗 mem_fence 跨席屏障",
    presetViolations: "可串行化违例链路",
    presetHub: "十字路口汇合与申请",
    searchPlaceholder: "搜索节点名、共享表键、文件/函数、说明…",
    filterSeg: "所属段",
    allSegments: "全部段",
    filterHop: "邻域聚焦",
    hopAll: "全部匹配",
    hop1: "仅选中 1-hop 邻域",
    hop2: "仅选中 2-hop 邻域",
    tabCanvas: "画布视图",
    tabNodes: "节点列表",
    tabEdges: "边列表",
    tabViolations: "违例列表",
    filterNodes: "节点：",
    chkC1: "1 类",
    chkC2: "2 类",
    chkC3: "3 类",
    chkState: "状态键",
    chkSync: "同步点",
    filterEdges: "边：",
    chkRead: "读",
    chkWrite: "写",
    chkBarrier: "屏障",
    chkConflict: "冲突",
    chkFence: "mem_fence",
    lgC1: "1 类行为（本地）",
    lgC2: "2 类行为（可交换）",
    lgC3: "3 类行为（互斥 / 屏障）",
    lgPersonal: "个人 / 派生状态",
    lgWorldComm: "世界·可交换",
    lgWorldExcl: "世界·互斥",
    lgSync: "同步点屏障",
    lgFence: "mem_fence（写后读）",
    lgViol: "违例链路（D076）",
    btnFit: "重置视角",
    btnCenter: "居中选中",
    btnClear: "清除选中",
    canvasHint: "拖拽平移 · 滚轮/双指缩放 · 点击任意节点或边查看详情",
    loadMore: "加载更多",
    loadingGraph: "正在读取 graph.json…",
    failedGraph: "读取 graph.json 失败。",
    footer: "Hades2Together · 基于计算图的最小同步技术分享",
    sourceAction: "在 GitHub 查看源代码",
    colSync: "同步点（屏障）",
    colAction: "玩家行为（按图分段）",
    colState: "状态：表 + 键（按分区）",
    statusCount: (vn, tn, ve, te) => `当前显示 ${vn}/${tn} 节点 · ${ve}/${te} 条边`,
    listNodesMeta: (shown, total) => `已显示 ${shown} / ${total} 个匹配节点 — 点击任意行查看详情并联动画布`,
    listEdgesMeta: (shown, total) => `已显示 ${shown} / ${total} 条匹配边 — 点击任意行查看详情并联动画布`,
    listViolMeta: (total) => `serialcheck 运行时共记录 ${total} 条违例（含 1 组历史真实缺陷复现 + 故意违例验证）`,
    overviewTitle: "计算图总览",
    overviewTip: "点击画布中的任意节点或边（或在上方切换到「节点列表 / 边列表 / 违例列表」），即可检视读写集、D071 可串行化理由、mem_fence 屏障与执行轨迹。",
    btnShowOnCanvas: "在画布中定位",
    btnFocus1Hop: "仅看 1-hop 邻域",
    btnFocus2Hop: "仅看 2-hop 邻域",
    btnShowAll: "退出邻域聚焦",
    kindLabels: { action: "行为节点", state: "状态键节点", sync: "同步点 / 屏障" },
    classLabels: { 1: "1 类：只写本席个人（本地）", 2: "2 类：可交换世界归约", 3: "3 类：互斥写 / 跨席屏障" },
    partLabels: { personal: "本席个人", world: "世界状态", derived: "派生状态", unknown: "未分类" },
    mergeLabels: { sum: "相加 sum", union: "集合并 union", max: "取最大 max", once: "一次性 once", exclusive: "互斥 exclusive" },
    edgeLabels: { read: "读边", write: "写边", barrier: "屏障边", conflict: "冲突边", fence: "mem_fence 写后读边" },
    violLabels: {
      cycle: "冲突图成环 (cycle)",
      out_of_bounds_write: "越界写 (out_of_bounds_write)",
      missing_barrier: "漏屏障 (missing_barrier)",
      uncommitted_visible: "未提交可见 (uncommitted_visible)",
      other: "其他违例",
    },
    kvId: "节点标识",
    kvKind: "类型",
    kvSegment: "所属段",
    kvArea: "区域",
    kvWhere: "所在文件 / 函数",
    kvSource: "追踪来源",
    kvTable: "状态表",
    kvKey: "键",
    kvPartition: "分区",
    kvMerge: "合并算子",
    kvReach: "可达范围",
    kvFrom: "起点节点",
    kvTo: "终点节点",
    kvTypes: "冲突类型",
    kvSharedKey: "涉及共享键",
    kvSyncRole: "同步语义",
    secDesc: "文字说明",
    secClassReason: "分类理由",
    secSerial: "可串行化依据（D071）",
    secWriteSet: "写集 W",
    secReadSet: "读集 R",
    secInEdges: "全部入边",
    secOutEdges: "全部出边",
    secConflictStates: "冲突的共享状态键",
    secViolations: "关联违例（D076）",
    secTrace: "运行时执行轨迹",
    secNodesInvolved: "涉及节点",
    secEdgesInvolved: "涉及边",
    secFeaturedNodes: "代表性节点",
    secFeaturedViols: "运行时违例清单",
    syncRoleMinimal: "最小同步屏障 / mem_fence",
    syncRoleConflict: "需排序仲裁（互斥冲突）",
    syncRoleLocal: "本地 / 可交换数据读写边",
    syncRoleViolation: "可串行化违例链路（D076）",
    none: "无",
    inspectEdge: "查看边",
    visualEyebrow: "模块 C · 纯可见性子图（D073 / D095–D099）",
    visualTitle: "纯可见性子图：原版呈现原语的收集与抽象",
    visualIntro: "玩法计算与画面/声音呈现没有本质区别，它们同属同一张程序计算图。唯一的拓扑差异在于：呈现节点是纯可见性问题（visibility-only 汇节点）——输出只流向玩家的屏幕与扬声器，没有写回共享玩法状态的出边（直接对应前文 D073 的可达性与可见性分离）。",
    cutTag: "从计算图最小切面看漏特效根因",
    cutTitle: "为什么之前会漏侧边栏、Boss 红圈与过场动画",
    cutBody: "漏特效并不是“呈现需要另一套独立架构”，而是最小同步切面遗漏了可见性汇节点的上游依赖：一方面漏掉了状态读边（例如客机进局未清 CurrentHubRoom，导致状态驱动汇节点 HUDLogic 读到脏状态而自我隐藏）；另一方面漏掉了事件触发边（例如 CreateProjectileFromUnit、MapState.Reticles、StartRoomPresentation、PopOverheadText 未被纳入最小切面，改用人工 BlankObstacle 近似反而剪断了原版引擎自带的下游可见性子图）。",
    route1Badge: "切面方案 1 · 已淘汰",
    route1Title: "全锁步复制整张非确定性图",
    route1Body: "在每台客机复制整张计算图会受制于非确定性协程 wait(dt)、引擎 C++ 物理寻路与随机 AI 分支，数秒内即发生不可逆分叉。",
    route2Badge: "切面方案 2 · 早期一期（已弃用）",
    route2Title: "剪断原版可见性子图再手工拼近似木偶",
    route2Body: "用假 BlankObstacle 近似弹体、手绘 UI 并跳过 StartRoomPresentation，会不断遗漏上游状态/事件边——引发侧边栏消失（CurrentHubRoom 脏状态）、Boss 红圈/激光/爆炸丢失（查错 GetProjectileDataValue(\"Graphic\") 且丢 MapState.Reticles）与飘字漏同步。",
    route3Badge: "切面方案 3 · H2T 统一最小同步",
    route3Title: "在统一计算图上做最小同步：共享状态 + 纯可见性汇节点直交原版",
    route3Body: "在同一张计算图上，只同步共享状态的最小集合以及纯可见性汇节点的最小上游输入（状态对齐或受控标量触发），再把汇节点直接交由客机原版引擎执行：HUDLogic.lua（清 CurrentHubRoom = nil，D096）、无害原版 CreateProjectileFromUnit + ExpireProjectiles 与 MapState.Reticles（D097）、7 类大型过场（D095）、StartRoomPresentation 与横幅（D098），以及 D099 统一转发层。因汇节点无写回共享状态的出边，天然满足 D040 零玩法与零持久化副作用。",
    scanScriptsLabel: "原版《哈迪斯 II》Lua 脚本全量静态扫描",
    scanFuncsLabel: "原版 Lua 函数深度分析",
    scanSymbolsLabel: "引擎原生 C++ 符号盘点",
    scanCatalogLabel: "全部纯可见性汇节点盘点与抽象出的原语大类与条目",
    vpSearchPlaceholder: "搜索原语符号、决定号（D095–D099）、汇节点用途或切面策略…",
    vpAllCats: "全部 7 大类",
    vpAllStatuses: "全部状态",
    vpThCat: "所属类别",
    vpThSym: "原版原生符号",
    vpThCalls: "调用点",
    vpThStatus: "状态 / 决定号",
    vpThRole: "可见性汇节点用途",
    vpThDetail: "切面与执行",
    vpLoading: "正在读取 visual-primitives.json…",
    vpFailed: "读取 visual-primitives.json 失败。",
    vpEmpty: "没有匹配的纯可见性原语。",
    vpExpand: "展开策略",
    vpCollapse: "收起",
    vpDetailStatus: "当前进展",
    vpDetailStrategy: "最小同步切面与原生汇节点执行",
    vpCount: (shown, total) => `当前显示 ${shown} / ${total} 项原语`,
  },
};

const COLORS = {
  c1: "#2ec488",
  c2: "#4aa3f5",
  c3: "#f07d47",
  personal: "#9b8cf2",
  derived: "#8f9b93",
  unknown: "#ef5e5b",
  sync: "#e4bd84",
  read: "#6c8296",
  conflict: "#ef5e5b",
  fence: "#e872a8",
  sel: "#f7c948",
  paper: "#f2eee3",
  muted: "#95a59a",
  segFill: "#131e18",
  segStroke: "#2b3e34",
};

const COL = { sync: 130, action: 490, state: 980 };
const ROW_H = 38;
const SEG_GAP = 66;
const STATE_H = 26;
const LIST_PAGE = 80;

const $ = (id) => document.getElementById(id);

let language = getInitialLanguage();
let graph = null;
const N = new Map();
const E = new Map();
const OUT = new Map();
const IN = new Map();
const POS = new Map();
const EDGE_PTS = new Map();
const SEGBOX = new Map();
let SEGS = [];
let VIOL = [];
const VIOL_NODES = new Set();
const VIOL_EDGES = new Set();

let activePreset = "overview";
let activeView = "canvas";
let presetMode = { segs: null, onlyMemFence: false, onlyViolations: false };
let selected = null; // { type: "node"|"edge"|"violation", id: string }
let hoveredId = null;

let visibleNodes = new Set();
let visibleEdges = new Set();
let filteredNodeList = [];
let filteredEdgeList = [];
let nodesLimit = LIST_PAGE;
let edgesLimit = LIST_PAGE;

// Visual primitives state (Module C)
let vpData = null;
let vpActiveCat = "all";
let vpActiveStatus = "all";
const vpExpanded = new Set();

// Canvas camera: world -> screen: sx = x * cam.s + cam.tx, sy = y * cam.s + cam.ty
const cam = { s: 0.45, tx: 40, ty: 20 };
let worldBounds = { minX: 0, minY: 0, maxX: 1300, maxY: 1200 };
let rafPending = false;

const canvas = $("graph-canvas");
const ctx = canvas.getContext("2d");

function t(key) {
  return copy[language][key] ?? copy.en[key] ?? key;
}

function el(tag, text, className) {
  const node = document.createElement(tag);
  if (text !== undefined && text !== null && text !== "") node.textContent = String(text);
  if (className) node.className = className;
  return node;
}

function trunc(str, max) {
  const s = String(str ?? "");
  return s.length > max ? `${s.slice(0, max - 1)}…` : s;
}

function nodeTitle(n) {
  if (!n) return "";
  if (n.kind === "state") {
    return n.key === "*" ? n.table : `${n.table}.${n.key}`;
  }
  return n.label || n.name || n.id;
}

function nodeShort(n) {
  if (!n) return "";
  if (n.kind === "state") {
    if (n.key === "*") return trunc(n.table, 32);
    const tail = n.table.split(".").pop();
    return trunc(`${tail}.${n.key}`, 32);
  }
  return trunc(n.label || n.name || n.id, 18);
}

function nodeColor(n) {
  if (!n) return COLORS.muted;
  if (n.kind === "action") return COLORS[`c${n.class}`] || COLORS.c2;
  if (n.kind === "sync") return COLORS.sync;
  if (n.partition === "world") return n.merge === "exclusive" ? COLORS.c3 : COLORS.c2;
  return COLORS[n.partition] || COLORS.unknown;
}

function edgeColor(e) {
  if (VIOL_EDGES.has(e.id) && (activePreset === "violations" || selected?.type === "violation")) {
    return COLORS.conflict;
  }
  if (e.kind === "conflict") return COLORS.conflict;
  if (e.kind === "fence") return COLORS.fence;
  if (e.kind === "barrier") return COLORS.sync;
  if (e.kind === "write") return nodeColor(N.get(e.to));
  return COLORS.read;
}

function updateCrossPageLinks() {
  const hash = buildStateHash({ lang: language });
  for (const id of ["brand-link", "nav-home-link", "back-link"]) {
    const a = $(id);
    if (a) a.href = `../${hash}`;
  }
  const ms = $("nav-milestones-link");
  if (ms) ms.href = `../milestones/${hash}`;
}

function applyTranslations() {
  document.documentElement.lang = language;
  document.title = t("pageTitle");

  for (const node of document.querySelectorAll("[data-t]")) {
    const val = t(node.dataset.t);
    if (typeof val === "string") node.textContent = val;
  }
  const search = $("graph-search");
  if (search) search.placeholder = t("searchPlaceholder");
  const vpSearch = $("vp-search");
  if (vpSearch) vpSearch.placeholder = t("vpSearchPlaceholder");

  const segSel = $("filter-segment");
  if (segSel && segSel.options.length > 0) {
    segSel.options[0].textContent = t("allSegments");
  }

  for (const btn of document.querySelectorAll("[data-language]")) {
    btn.setAttribute("aria-pressed", String(btn.dataset.language === language));
  }

  const pv = document.querySelector('[data-preset="violations"]');
  if (pv && graph) {
    pv.textContent = `${t("presetViolations")} (${VIOL.length})`;
  }
  const tv = document.querySelector('[data-view="violations"]');
  if (tv && graph) {
    tv.textContent = `${t("tabViolations")} (${VIOL.length})`;
  }

  updateCrossPageLinks();
  if (graph) {
    updateStatus();
    renderLists();
    renderInspector();
    requestDraw();
  }
  if (vpData) {
    renderVisualPrimitives();
  }
}

// ------------------------------------------------------------------ layout
function segOf(n) {
  return n.segment || "(unsegmented)";
}

function computeLayout() {
  POS.clear();
  EDGE_PTS.clear();
  SEGBOX.clear();

  const acts = graph.nodes.filter((n) => n.kind === "action");
  let y = 76;
  for (const s of SEGS) {
    const mine = acts.filter((n) => segOf(n) === s.id);
    mine.sort((a, b) => a.class - b.class || String(a.label).localeCompare(String(b.label)));
    const top = y - 28;
    y += 10;
    for (const n of mine) {
      POS.set(n.id, { x: COL.action, y });
      y += ROW_H;
    }
    if (!mine.length) y += ROW_H;
    SEGBOX.set(s.id, { top, bottom: y - ROW_H / 2 + 12 });
    y += SEG_GAP;
  }

  const bary = (n) => {
    const ys = [];
    for (const e of [...(OUT.get(n.id) || []), ...(IN.get(n.id) || [])]) {
      const other = e.from === n.id ? e.to : e.from;
      const p = POS.get(other);
      if (p && p.x === COL.action) ys.push(p.y);
    }
    return ys.length ? ys.reduce((a, b) => a + b, 0) / ys.length : 0;
  };

  const partOrder = (n) => {
    if (n.partition === "personal") return 0;
    if (n.partition === "derived") return 1;
    if (n.partition === "world") return n.merge === "exclusive" ? 3 : 2;
    return 4;
  };

  const states = graph.nodes.filter((n) => n.kind === "state");
  states.sort((a, b) => partOrder(a) - partOrder(b) || bary(a) - bary(b));
  let sy = 76;
  let prevOrd = null;
  for (const n of states) {
    const ord = partOrder(n);
    if (prevOrd !== null && ord !== prevOrd) sy += 24;
    POS.set(n.id, { x: COL.state, y: sy });
    sy += STATE_H;
    prevOrd = ord;
  }

  const segIdx = new Map(SEGS.map((s, i) => [s.id, i]));
  const syncs = graph.nodes.filter((n) => n.kind === "sync").map((n) => {
    const segs = (n.segments || []).filter((s) => SEGBOX.has(s)).sort((a, b) => segIdx.get(a) - segIdx.get(b));
    let want = bary(n) || 76;
    if (segs.length >= 2) {
      n._boundary = true;
      want = (SEGBOX.get(segs[0]).bottom + SEGBOX.get(segs[1]).top) / 2;
    } else if (segs.length === 1) {
      const box = SEGBOX.get(segs[0]);
      want = Math.min(Math.max(want, box.top + 24), box.bottom - 14);
    }
    return { n, want };
  }).sort((a, b) => a.want - b.want);

  let ly = -Infinity;
  for (const { n, want } of syncs) {
    const yy = Math.max(want, ly + 42);
    POS.set(n.id, { x: COL.sync, y: yy });
    ly = yy;
  }

  for (const e of graph.edges) {
    const a = POS.get(e.from);
    const b = POS.get(e.to);
    if (!a || !b) continue;
    if (e.kind === "conflict" || e.kind === "fence") {
      const dy = Math.abs(b.y - a.y);
      const bulge = Math.min((e.kind === "fence" ? 36 : 62) + dy * 0.28, 210);
      const x0 = COL.action - 96;
      EDGE_PTS.set(e.id, [x0, a.y, x0 - bulge, a.y, x0 - bulge, b.y, x0, b.y]);
    } else {
      let x1;
      let x2;
      if (e.kind === "barrier") {
        x1 = a.x + 68;
        x2 = b.x - 96;
      } else if (e.kind === "read") {
        x1 = a.x - 10;
        x2 = b.x + 96;
      } else {
        x1 = a.x + 96;
        x2 = b.x - 10;
      }
      const mx = (x1 + x2) / 2;
      EDGE_PTS.set(e.id, [x1, a.y, mx, a.y, mx, b.y, x2, b.y]);
    }
  }

  let maxY = 500;
  for (const p of POS.values()) {
    if (p.y > maxY) maxY = p.y;
  }
  worldBounds = { minX: 20, minY: 0, maxX: COL.state + 280, maxY: maxY + 60 };
}

// ------------------------------------------------------------------ filtering
function getCheckedSet(containerId) {
  return new Set(
    [...document.querySelectorAll(`#${containerId} input:checked`)].map((inp) => inp.value),
  );
}

function collectHopNeighborhood(seedIds, maxHops) {
  const visited = new Set(seedIds);
  let frontier = new Set(seedIds);
  for (let h = 0; h < maxHops; h += 1) {
    const next = new Set();
    for (const id of frontier) {
      for (const e of [...(OUT.get(id) || []), ...(IN.get(id) || [])]) {
        const other = e.from === id ? e.to : e.from;
        if (!visited.has(other)) {
          visited.add(other);
          next.add(other);
        }
      }
    }
    frontier = next;
  }
  return visited;
}

function computeFilteredSets() {
  const seg = $("filter-segment").value;
  const hop = $("filter-hop").value;
  const q = $("graph-search").value.trim().toLowerCase();
  const nodeKinds = getCheckedSet("node-filters");
  const edgeKinds = getCheckedSet("edge-filters");

  const allowNodeBase = (n) => {
    if (n.kind === "action") {
      if (!nodeKinds.has(`c${n.class}`)) return false;
      if (seg && segOf(n) !== seg) return false;
      if (presetMode.segs && !presetMode.segs.has(segOf(n))) return false;
      if (presetMode.onlyMemFence && !n.mem_fence) return false;
      return true;
    }
    if (n.kind === "state") return nodeKinds.has("state");
    if (n.kind === "sync") {
      if (!nodeKinds.has("sync")) return false;
      if (seg && !(n.segments || []).includes(seg)) return false;
      if (presetMode.segs && !(n.segments || []).some((s) => presetMode.segs.has(s))) return false;
      return true;
    }
    return false;
  };

  let candNodes = new Set();
  let candEdges = new Set();

  if (presetMode.onlyViolations) {
    const seeds = new Set(VIOL_NODES);
    for (const eid of VIOL_EDGES) {
      const e = E.get(eid);
      if (e) {
        seeds.add(e.from);
        seeds.add(e.to);
      }
    }
    candNodes = collectHopNeighborhood(seeds, 1);
    for (const e of graph.edges) {
      if (!edgeKinds.has(e.kind)) continue;
      if (candNodes.has(e.from) && candNodes.has(e.to) && (VIOL_EDGES.has(e.id) || seeds.has(e.from) || seeds.has(e.to))) {
        candEdges.add(e.id);
      }
    }
  } else {
    const activeActions = new Set();
    for (const n of graph.nodes) {
      if (n.kind === "action" && allowNodeBase(n)) activeActions.add(n.id);
    }

    for (const n of graph.nodes) {
      if (n.kind === "action" && activeActions.has(n.id)) candNodes.add(n.id);
      if (n.kind === "sync" && allowNodeBase(n)) candNodes.add(n.id);
    }

    for (const e of graph.edges) {
      if (!edgeKinds.has(e.kind)) continue;
      if (presetMode.onlyMemFence && e.kind !== "fence") continue;
      const a = N.get(e.from);
      const b = N.get(e.to);
      if (!a || !b) continue;

      if (e.kind === "read") {
        if (activeActions.has(b.id) && allowNodeBase(a)) {
          candEdges.add(e.id);
          candNodes.add(a.id);
        }
      } else if (e.kind === "write") {
        if (activeActions.has(a.id) && allowNodeBase(b)) {
          candEdges.add(e.id);
          candNodes.add(b.id);
        }
      } else if (e.kind === "barrier") {
        if (activeActions.has(b.id) && allowNodeBase(a)) {
          candEdges.add(e.id);
          candNodes.add(a.id);
        }
      } else if (e.kind === "conflict" || e.kind === "fence") {
        if (activeActions.has(a.id) && activeActions.has(b.id)) {
          candEdges.add(e.id);
        }
      }
    }
  }

  // Keyword search
  if (q) {
    const matched = new Set();
    for (const nid of candNodes) {
      const n = N.get(nid);
      const hay = [n.id, n.name, n.label, n.table, n.key, n.where, n.desc, n.segment, n.source]
        .filter(Boolean)
        .join(" ")
        .toLowerCase();
      if (hay.includes(q)) matched.add(nid);
    }
    const nextNodes = new Set(matched);
    const nextEdges = new Set();
    for (const eid of candEdges) {
      const e = E.get(eid);
      const edgeHay = [e.id, e.desc, e.table, e.key, ...(e.states || [])].filter(Boolean).join(" ").toLowerCase();
      if (matched.has(e.from) || matched.has(e.to) || edgeHay.includes(q)) {
        nextEdges.add(eid);
        nextNodes.add(e.from);
        nextNodes.add(e.to);
      }
    }
    candNodes = nextNodes;
    candEdges = nextEdges;
  }

  // Neighborhood hop focus around selected item
  if (hop !== "all" && selected) {
    const seeds = new Set();
    if (selected.type === "node") seeds.add(selected.id);
    else if (selected.type === "edge") {
      const e = E.get(selected.id);
      if (e) {
        seeds.add(e.from);
        seeds.add(e.to);
      }
    } else if (selected.type === "violation") {
      const v = VIOL.find((x) => x.id === selected.id);
      if (v) {
        for (const nid of v.nodes || []) seeds.add(nid);
        for (const eid of v.edges || []) {
          const e = E.get(eid);
          if (e) {
            seeds.add(e.from);
            seeds.add(e.to);
          }
        }
      }
    }
    if (seeds.size > 0) {
      const maxHops = hop === "2" ? 2 : 1;
      const keep = collectHopNeighborhood(seeds, maxHops);
      candNodes = new Set([...candNodes].filter((id) => keep.has(id) || seeds.has(id)));
      for (const s of seeds) if (N.has(s)) candNodes.add(s);
      candEdges = new Set(
        [...candEdges].filter((eid) => {
          const e = E.get(eid);
          return e && candNodes.has(e.from) && candNodes.has(e.to);
        }),
      );
    }
  }

  visibleNodes = candNodes;
  visibleEdges = candEdges;

  filteredNodeList = [...visibleNodes]
    .map((id) => N.get(id))
    .filter(Boolean)
    .sort((a, b) => {
      const ord = { sync: 0, action: 1, state: 2 };
      return ord[a.kind] - ord[b.kind] || (a.class || 0) - (b.class || 0) || nodeTitle(a).localeCompare(nodeTitle(b));
    });

  filteredEdgeList = [...visibleEdges]
    .map((id) => E.get(id))
    .filter(Boolean)
    .sort((a, b) => {
      const ord = { fence: 0, conflict: 1, barrier: 2, write: 3, read: 4 };
      return ord[a.kind] - ord[b.kind] || a.id.localeCompare(b.id);
    });

  nodesLimit = LIST_PAGE;
  edgesLimit = LIST_PAGE;
  updateStatus();
  renderLists();
  requestDraw();
}

function updateStatus() {
  const status = $("graph-status");
  if (!status || !graph) return;
  status.textContent = copy[language].statusCount(
    visibleNodes.size,
    graph.nodes.length,
    visibleEdges.size,
    graph.edges.length,
  );
  $("btn-center-sel").disabled = !selected;
  $("btn-clear-sel").disabled = !selected;
}

// ------------------------------------------------------------------ camera
function fitBounds(bounds, pad = 42) {
  const rect = canvas.getBoundingClientRect();
  const w = Math.max(rect.width, 320);
  const h = Math.max(rect.height, 260);
  const bw = Math.max(bounds.maxX - bounds.minX, 240);
  const bh = Math.max(bounds.maxY - bounds.minY, 180);
  const s = Math.min((w - pad * 2) / bw, (h - pad * 2) / bh, 1.45);
  cam.s = Math.max(s, 0.08);
  cam.tx = (w - bw * cam.s) / 2 - bounds.minX * cam.s;
  cam.ty = (h - bh * cam.s) / 2 - bounds.minY * cam.s;
  requestDraw();
}

function fitVisible() {
  if (!visibleNodes.size) {
    fitBounds(worldBounds);
    return;
  }
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  for (const id of visibleNodes) {
    const p = POS.get(id);
    if (!p) continue;
    minX = Math.min(minX, p.x - 110);
    maxX = Math.max(maxX, p.x + 170);
    minY = Math.min(minY, p.y - 30);
    maxY = Math.max(maxY, p.y + 30);
  }
  if (!Number.isFinite(minX)) {
    fitBounds(worldBounds);
    return;
  }
  fitBounds({ minX, minY, maxX, maxY }, 48);
}

function centerOnSelection() {
  if (!selected) return;
  const pts = [];
  if (selected.type === "node") {
    const p = POS.get(selected.id);
    if (p) pts.push(p);
    for (const e of [...(OUT.get(selected.id) || []), ...(IN.get(selected.id) || [])]) {
      if (!visibleEdges.has(e.id)) continue;
      const op = POS.get(e.from === selected.id ? e.to : e.from);
      if (op) pts.push(op);
    }
  } else if (selected.type === "edge") {
    const e = E.get(selected.id);
    if (e) {
      if (POS.has(e.from)) pts.push(POS.get(e.from));
      if (POS.has(e.to)) pts.push(POS.get(e.to));
    }
  } else if (selected.type === "violation") {
    const v = VIOL.find((x) => x.id === selected.id);
    if (v) {
      for (const nid of v.nodes || []) if (POS.has(nid)) pts.push(POS.get(nid));
      for (const eid of v.edges || []) {
        const e = E.get(eid);
        if (e) {
          if (POS.has(e.from)) pts.push(POS.get(e.from));
          if (POS.has(e.to)) pts.push(POS.get(e.to));
        }
      }
    }
  }

  if (!pts.length) return;
  if (pts.length === 1) {
    const p = pts[0];
    fitBounds({ minX: p.x - 240, minY: p.y - 160, maxX: p.x + 280, maxY: p.y + 160 }, 30);
    return;
  }
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  for (const p of pts) {
    minX = Math.min(minX, p.x - 130);
    maxX = Math.max(maxX, p.x + 170);
    minY = Math.min(minY, p.y - 60);
    maxY = Math.max(maxY, p.y + 60);
  }
  fitBounds({ minX, minY, maxX, maxY }, 48);
}

function zoomBy(factor, cx, cy) {
  const rect = canvas.getBoundingClientRect();
  const px = cx ?? rect.width / 2;
  const py = cy ?? rect.height / 2;
  const wx = (px - cam.tx) / cam.s;
  const wy = (py - cam.ty) / cam.s;
  const nextScale = Math.min(Math.max(cam.s * factor, 0.06), 2.8);
  cam.s = nextScale;
  cam.tx = px - wx * cam.s;
  cam.ty = py - wy * cam.s;
  requestDraw();
}

// ------------------------------------------------------------------ canvas draw
function requestDraw() {
  if (rafPending) return;
  rafPending = true;
  requestAnimationFrame(() => {
    rafPending = false;
    drawCanvas();
  });
}

function resizeCanvas() {
  const rect = canvas.getBoundingClientRect();
  if (!rect.width || !rect.height) return;
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  canvas.width = Math.round(rect.width * dpr);
  canvas.height = Math.round(rect.height * dpr);
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  requestDraw();
}

function getHighlightSets() {
  const hiNodes = new Set();
  const hiEdges = new Set();
  if (selected) {
    if (selected.type === "node") {
      hiNodes.add(selected.id);
      for (const e of [...(OUT.get(selected.id) || []), ...(IN.get(selected.id) || [])]) {
        if (!visibleEdges.has(e.id)) continue;
        hiEdges.add(e.id);
        hiNodes.add(e.from);
        hiNodes.add(e.to);
      }
    } else if (selected.type === "edge") {
      const e = E.get(selected.id);
      if (e) {
        hiEdges.add(e.id);
        hiNodes.add(e.from);
        hiNodes.add(e.to);
        for (const sid of e.states || []) hiNodes.add(sid);
      }
    } else if (selected.type === "violation") {
      const v = VIOL.find((x) => x.id === selected.id);
      if (v) {
        for (const nid of v.nodes || []) hiNodes.add(nid);
        for (const eid of v.edges || []) {
          hiEdges.add(eid);
          const e = E.get(eid);
          if (e) {
            hiNodes.add(e.from);
            hiNodes.add(e.to);
          }
        }
      }
    }
  } else if (hoveredId && N.has(hoveredId)) {
    hiNodes.add(hoveredId);
    for (const e of [...(OUT.get(hoveredId) || []), ...(IN.get(hoveredId) || [])]) {
      if (!visibleEdges.has(e.id)) continue;
      hiEdges.add(e.id);
      hiNodes.add(e.from);
      hiNodes.add(e.to);
    }
  }
  return { hiNodes, hiEdges, active: hiNodes.size > 0 || hiEdges.size > 0 };
}

function drawRoundedRect(x, y, w, h, r) {
  ctx.beginPath();
  ctx.moveTo(x + r, y);
  ctx.lineTo(x + w - r, y);
  ctx.quadraticCurveTo(x + w, y, x + w, y + r);
  ctx.lineTo(x + w, y + h - r);
  ctx.quadraticCurveTo(x + w, y + h, x + w - r, y + h);
  ctx.lineTo(x + r, y + h);
  ctx.quadraticCurveTo(x, y + h, x, y + h - r);
  ctx.lineTo(x, y + r);
  ctx.quadraticCurveTo(x, y, x + r, y);
  ctx.closePath();
}

function drawCanvas() {
  if (!graph || activeView !== "canvas") return;
  const rect = canvas.getBoundingClientRect();
  const W = rect.width;
  const H = rect.height;
  if (!W || !H) return;

  ctx.clearRect(0, 0, W, H);
  ctx.fillStyle = "#0b110e";
  ctx.fillRect(0, 0, W, H);

  ctx.save();
  ctx.translate(cam.tx, cam.ty);
  ctx.scale(cam.s, cam.s);

  // Column headings
  ctx.font = "600 13px system-ui, 'Microsoft YaHei', sans-serif";
  ctx.fillStyle = "#8ea095";
  ctx.textAlign = "center";
  ctx.fillText(t("colSync"), COL.sync, 26);
  ctx.fillText(t("colAction"), COL.action, 26);
  ctx.textAlign = "left";
  ctx.fillText(t("colState"), COL.state - 10, 26);

  // Segment frames
  for (const s of SEGS) {
    const box = SEGBOX.get(s.id);
    if (!box) continue;
    const hasAct = graph.nodes.some((n) => n.kind === "action" && segOf(n) === s.id && visibleNodes.has(n.id));
    if (!hasAct) continue;
    drawRoundedRect(COL.action - 110, box.top, 220, box.bottom - box.top, 10);
    ctx.fillStyle = COLORS.segFill;
    ctx.fill();
    ctx.lineWidth = 1.2;
    ctx.strokeStyle = COLORS.segStroke;
    ctx.stroke();

    ctx.fillStyle = "#b8c7bc";
    ctx.font = "600 12px system-ui, 'Microsoft YaHei', sans-serif";
    ctx.textAlign = "left";
    ctx.fillText(trunc(s.label || s.id, 18), COL.action - 100, box.top + 16);
  }

  // Sync boundary dashed lines
  ctx.save();
  ctx.setLineDash([6, 4]);
  ctx.strokeStyle = "#e4bd8455";
  ctx.lineWidth = 1.2;
  for (const n of graph.nodes) {
    if (n.kind === "sync" && n._boundary && visibleNodes.has(n.id)) {
      const p = POS.get(n.id);
      ctx.beginPath();
      ctx.moveTo(COL.sync + 68, p.y);
      ctx.lineTo(COL.action + 110, p.y);
      ctx.stroke();
    }
  }
  ctx.restore();

  const { hiNodes, hiEdges, active: hasFocus } = getHighlightSets();

  // Edges: draw background edges first, highlighted/selected edges on top
  const drawEdgePass = (onlyHighlighted) => {
    for (const eid of visibleEdges) {
      const isHi = hiEdges.has(eid);
      if (onlyHighlighted !== isHi) continue;
      const e = E.get(eid);
      const pts = EDGE_PTS.get(eid);
      if (!e || !pts) continue;

      const isSel = selected?.type === "edge" && selected.id === eid;
      const isViol = VIOL_EDGES.has(eid);

      ctx.save();
      ctx.beginPath();
      ctx.moveTo(pts[0], pts[1]);
      ctx.bezierCurveTo(pts[2], pts[3], pts[4], pts[5], pts[6], pts[7]);

      if (isSel) {
        ctx.strokeStyle = COLORS.sel;
        ctx.lineWidth = 3.6;
        ctx.globalAlpha = 1;
      } else if (isViol && (activePreset === "violations" || selected?.type === "violation" || isHi)) {
        ctx.strokeStyle = COLORS.conflict;
        ctx.lineWidth = 3.2;
        ctx.globalAlpha = 0.95;
      } else {
        ctx.strokeStyle = edgeColor(e);
        if (e.kind === "read") ctx.setLineDash([4, 3]);
        else if (e.kind === "barrier") ctx.setLineDash([2, 4]);
        else if (e.kind === "conflict") ctx.setLineDash([7, 3]);
        ctx.lineWidth = isHi ? 2.4 : (e.kind === "fence" || e.kind === "conflict" ? 1.8 : 1.15);
        ctx.globalAlpha = hasFocus ? (isHi ? 0.92 : 0.08) : (e.kind === "fence" || e.kind === "conflict" ? 0.72 : 0.34);
      }
      ctx.stroke();
      ctx.restore();
    }
  };

  drawEdgePass(false);
  drawEdgePass(true);

  // Nodes
  const showAllLabels = cam.s >= 0.42 || visibleNodes.size <= 90;
  for (const nid of visibleNodes) {
    const n = N.get(nid);
    const p = POS.get(nid);
    if (!n || !p) continue;

    const isSel = selected?.type === "node" && selected.id === nid;
    const isHi = hiNodes.has(nid);
    const isViol = VIOL_NODES.has(nid);
    const fill = nodeColor(n);

    ctx.save();
    ctx.globalAlpha = hasFocus ? (isHi ? 1 : 0.16) : 1;

    if (n.kind === "action") {
      drawRoundedRect(p.x - 96, p.y - 13, 192, 26, 6);
      ctx.fillStyle = `${fill}30`;
      ctx.fill();
      ctx.lineWidth = isSel ? 3.2 : (isViol ? 3 : (n.mem_fence ? 2.2 : 1.5));
      ctx.strokeStyle = isSel ? COLORS.sel : (isViol ? COLORS.conflict : (n.mem_fence ? COLORS.fence : fill));
      ctx.stroke();

      // Left class bar
      drawRoundedRect(p.x - 96, p.y - 13, 6, 26, 2);
      ctx.fillStyle = fill;
      ctx.fill();

      // Indicator dots (self_conflict / mem_fence)
      if (n.self_conflict) {
        ctx.beginPath();
        ctx.arc(p.x + 88, p.y - 6, 3.6, 0, Math.PI * 2);
        ctx.fillStyle = COLORS.conflict;
        ctx.fill();
      }
      if (n.mem_fence) {
        ctx.beginPath();
        ctx.arc(p.x + 88, p.y + 6, 3.6, 0, Math.PI * 2);
        ctx.fillStyle = COLORS.fence;
        ctx.fill();
      }

      if (showAllLabels || isHi || isSel) {
        ctx.font = "500 12px system-ui, 'Microsoft YaHei', sans-serif";
        ctx.fillStyle = COLORS.paper;
        ctx.textAlign = "left";
        ctx.textBaseline = "middle";
        ctx.fillText(trunc(n.label || n.name, 14), p.x - 84, p.y + 0.5);
      }
    } else if (n.kind === "state") {
      ctx.beginPath();
      if (n.partition === "world") {
        ctx.moveTo(p.x, p.y - 7.5);
        ctx.lineTo(p.x + 7.5, p.y);
        ctx.lineTo(p.x, p.y + 7.5);
        ctx.lineTo(p.x - 7.5, p.y);
        ctx.closePath();
      } else {
        ctx.arc(p.x, p.y, n.partition === "derived" ? 5 : 6.5, 0, Math.PI * 2);
      }
      ctx.fillStyle = fill;
      ctx.fill();
      if (isSel || isViol) {
        ctx.lineWidth = 2.8;
        ctx.strokeStyle = isSel ? COLORS.sel : COLORS.conflict;
        ctx.stroke();
      }

      if (showAllLabels || isHi || isSel) {
        ctx.font = "400 11.5px ui-monospace, SFMono-Regular, Consolas, monospace";
        ctx.fillStyle = isSel || isHi ? COLORS.paper : "#c5d1c8";
        ctx.textAlign = "left";
        ctx.textBaseline = "middle";
        ctx.fillText(nodeShort(n), p.x + 13, p.y + 0.5);
      }
    } else {
      // Sync hexagon
      ctx.beginPath();
      ctx.moveTo(p.x - 68, p.y);
      ctx.lineTo(p.x - 54, p.y - 14);
      ctx.lineTo(p.x + 54, p.y - 14);
      ctx.lineTo(p.x + 68, p.y);
      ctx.lineTo(p.x + 54, p.y + 14);
      ctx.lineTo(p.x - 54, p.y + 14);
      ctx.closePath();
      ctx.fillStyle = "#e4bd8424";
      ctx.fill();
      ctx.lineWidth = isSel ? 3.2 : 1.8;
      ctx.strokeStyle = isSel ? COLORS.sel : COLORS.sync;
      ctx.stroke();

      ctx.font = "600 11.5px system-ui, 'Microsoft YaHei', sans-serif";
      ctx.fillStyle = COLORS.paper;
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText(trunc(n.label || n.name, 10), p.x, p.y + 0.5);
    }

    ctx.restore();
  }

  ctx.restore();
}

// ------------------------------------------------------------------ hit-testing
function screenToWorld(sx, sy) {
  return { x: (sx - cam.tx) / cam.s, y: (sy - cam.ty) / cam.s };
}

function hitTestNode(wx, wy) {
  const pad = Math.max(6, 10 / cam.s);
  for (const nid of visibleNodes) {
    const n = N.get(nid);
    const p = POS.get(nid);
    if (!n || !p) continue;
    if (n.kind === "action") {
      if (wx >= p.x - 98 && wx <= p.x + 98 && wy >= p.y - 15 && wy <= p.y + 15) return nid;
    } else if (n.kind === "sync") {
      if (wx >= p.x - 70 && wx <= p.x + 70 && wy >= p.y - 16 && wy <= p.y + 16) return nid;
    } else {
      // Circle/diamond + label hit area
      if (wx >= p.x - pad && wx <= p.x + 175 && wy >= p.y - 11 && wy <= p.y + 11) return nid;
    }
  }
  return null;
}

function cubicDistSq(wx, wy, pts) {
  const [x0, y0, x1, y1, x2, y2, x3, y3] = pts;
  // Quick bounding box rejection
  const minX = Math.min(x0, x1, x2, x3) - 18;
  const maxX = Math.max(x0, x1, x2, x3) + 18;
  const minY = Math.min(y0, y1, y2, y3) - 18;
  const maxY = Math.max(y0, y1, y2, y3) + 18;
  if (wx < minX || wx > maxX || wy < minY || wy > maxY) return Infinity;

  let best = Infinity;
  const steps = 14;
  for (let i = 0; i <= steps; i += 1) {
    const u = i / steps;
    const inv = 1 - u;
    const bx = inv * inv * inv * x0 + 3 * inv * inv * u * x1 + 3 * inv * u * u * x2 + u * u * u * x3;
    const by = inv * inv * inv * y0 + 3 * inv * inv * u * y1 + 3 * inv * u * u * y2 + u * u * u * y3;
    const dx = wx - bx;
    const dy = wy - by;
    const d2 = dx * dx + dy * dy;
    if (d2 < best) best = d2;
  }
  return best;
}

function hitTestEdge(wx, wy) {
  const threshWorld = Math.max(9 / cam.s, 7);
  const threshSq = threshWorld * threshWorld;
  let bestId = null;
  let bestD2 = threshSq;
  for (const eid of visibleEdges) {
    const pts = EDGE_PTS.get(eid);
    if (!pts) continue;
    const d2 = cubicDistSq(wx, wy, pts);
    if (d2 < bestD2) {
      bestD2 = d2;
      bestId = eid;
    }
  }
  return bestId;
}

// ------------------------------------------------------------------ selection & presets
function selectItem(type, id, { center = false, switchCanvas = false } = {}) {
  selected = type && id ? { type, id } : null;
  if (switchCanvas) setView("canvas");
  if ($("filter-hop").value !== "all") {
    computeFilteredSets();
  } else {
    updateStatus();
    renderLists();
    requestDraw();
  }
  renderInspector();
  if (center && selected) centerOnSelection();
}

function setAllChecks(containerId, allowedSet) {
  for (const inp of document.querySelectorAll(`#${containerId} input`)) {
    inp.checked = allowedSet ? allowedSet.has(inp.value) : true;
  }
}

function applyPreset(name) {
  activePreset = name;
  for (const btn of document.querySelectorAll("[data-preset]")) {
    btn.setAttribute("aria-pressed", String(btn.dataset.preset === name));
  }

  $("graph-search").value = "";
  $("filter-segment").value = "";
  $("filter-hop").value = "all";
  presetMode = { segs: null, onlyMemFence: false, onlyViolations: false };

  if (name === "overview") {
    setAllChecks("node-filters", null);
    setAllChecks("edge-filters", null);
    selected = null;
    computeFilteredSets();
    renderInspector();
    fitVisible();
  } else if (name === "c1vsc3") {
    setAllChecks("node-filters", new Set(["c1", "c3", "state", "sync"]));
    setAllChecks("edge-filters", new Set(["read", "write", "conflict", "barrier"]));
    presetMode.segs = new Set(["F_Combat01", "F_Boss01"]);
    selected = N.has("action:Combat.DamageEnemy.Base")
      ? { type: "node", id: "action:Combat.DamageEnemy.Base" }
      : null;
    $("filter-hop").value = "1";
    computeFilteredSets();
    renderInspector();
    fitVisible();
  } else if (name === "memfence") {
    setAllChecks("node-filters", new Set(["c1", "c2", "c3", "sync"]));
    setAllChecks("edge-filters", new Set(["fence"]));
    presetMode.onlyMemFence = true;
    selected = N.has("action:Combat.DamageWithOrigination")
      ? { type: "node", id: "action:Combat.DamageWithOrigination" }
      : null;
    computeFilteredSets();
    renderInspector();
    fitVisible();
  } else if (name === "violations") {
    setAllChecks("node-filters", null);
    setAllChecks("edge-filters", null);
    presetMode.onlyViolations = true;
    const cycleViol = VIOL.find((v) => v.kind === "cycle") || VIOL[0];
    selected = cycleViol ? { type: "violation", id: cycleViol.id } : null;
    computeFilteredSets();
    renderInspector();
    fitVisible();
  } else if (name === "hub") {
    setAllChecks("node-filters", null);
    setAllChecks("edge-filters", null);
    presetMode.segs = new Set(["Hub_Main", "Hub_PreRun"]);
    selected = N.has("sync:hub-h35/HubMerge#3")
      ? { type: "node", id: "sync:hub-h35/HubMerge#3" }
      : null;
    computeFilteredSets();
    renderInspector();
    fitVisible();
  }
}

function setView(view) {
  activeView = view;
  for (const tab of document.querySelectorAll("[data-view]")) {
    tab.setAttribute("aria-selected", String(tab.dataset.view === view));
  }
  $("canvas-pane").hidden = view !== "canvas";
  $("nodes-pane").hidden = view !== "nodes";
  $("edges-pane").hidden = view !== "edges";
  $("violations-pane").hidden = view !== "violations";
  if (view === "canvas") {
    resizeCanvas();
    requestDraw();
  }
}

// ------------------------------------------------------------------ lists
function makePill(text, color) {
  const pill = el("span", text, "ins-pill");
  pill.style.color = color;
  return pill;
}

function renderLists() {
  if (!graph) return;
  const strings = copy[language];

  // Nodes list
  const nSlice = filteredNodeList.slice(0, nodesLimit);
  $("nodes-list-meta").textContent = strings.listNodesMeta(nSlice.length, filteredNodeList.length);
  const nBox = $("nodes-list");
  nBox.replaceChildren();
  for (const n of nSlice) {
    const btn = el("button", "", "list-row");
    btn.type = "button";
    if (selected?.type === "node" && selected.id === n.id) btn.classList.add("selected");
    const top = el("div", "", "list-row-top");
    const badgeText = n.kind === "action"
      ? `C${n.class}`
      : n.kind === "sync"
        ? strings.kindLabels.sync
        : (strings.partLabels[n.partition] || n.partition);
    top.append(makePill(badgeText, nodeColor(n)));
    if (n.mem_fence) top.append(makePill("mem_fence", COLORS.fence));
    if (VIOL_NODES.has(n.id)) top.append(makePill("D076", COLORS.conflict));
    top.append(el("span", nodeTitle(n), "list-row-title"));
    btn.append(top);
    const subParts = [];
    if (n.segment) subParts.push(n.segment);
    if (n.where) subParts.push(n.where);
    if (n.desc) subParts.push(trunc(n.desc, 90));
    btn.append(el("span", subParts.join(" · "), "list-row-sub"));
    btn.addEventListener("click", () => selectItem("node", n.id));
    nBox.append(btn);
  }
  $("nodes-more").hidden = nSlice.length >= filteredNodeList.length;

  // Edges list
  const eSlice = filteredEdgeList.slice(0, edgesLimit);
  $("edges-list-meta").textContent = strings.listEdgesMeta(eSlice.length, filteredEdgeList.length);
  const eBox = $("edges-list");
  eBox.replaceChildren();
  for (const e of eSlice) {
    const btn = el("button", "", "list-row");
    btn.type = "button";
    if (selected?.type === "edge" && selected.id === e.id) btn.classList.add("selected");
    const top = el("div", "", "list-row-top");
    top.append(makePill(strings.edgeLabels[e.kind] || e.kind, edgeColor(e)));
    if (VIOL_EDGES.has(e.id)) top.append(makePill("D076", COLORS.conflict));
    const fromN = N.get(e.from);
    const toN = N.get(e.to);
    top.append(el("span", `${nodeTitle(fromN)} → ${nodeTitle(toN)}`, "list-row-title"));
    btn.append(top);
    const sub = e.table ? `${e.table}.${e.key} · ${trunc(e.desc, 84)}` : trunc(e.desc, 110);
    btn.append(el("span", sub, "list-row-sub"));
    btn.addEventListener("click", () => selectItem("edge", e.id));
    eBox.append(btn);
  }
  $("edges-more").hidden = eSlice.length >= filteredEdgeList.length;

  // Violations list
  $("violations-list-meta").textContent = strings.listViolMeta(VIOL.length);
  const vBox = $("violations-list");
  vBox.replaceChildren();
  for (const v of VIOL) {
    const btn = el("button", "", "list-row");
    btn.type = "button";
    if (selected?.type === "violation" && selected.id === v.id) btn.classList.add("selected");
    const top = el("div", "", "list-row-top");
    top.append(makePill(strings.violLabels[v.kind] || v.kind, COLORS.conflict));
    top.append(el("span", v.id, "list-row-title"));
    btn.append(top);
    btn.append(el("span", trunc(v.desc, 130), "list-row-sub"));
    btn.addEventListener("click", () => selectItem("violation", v.id));
    vBox.append(btn);
  }
}

// ------------------------------------------------------------------ inspector
function makeLink(label, type, id, { center = true } = {}) {
  const btn = el("button", label, "ins-link");
  btn.type = "button";
  btn.addEventListener("click", () => selectItem(type, id, { center }));
  return btn;
}

function makeKV(rows) {
  const dl = el("dl", "", "ins-kv");
  for (const [k, v] of rows) {
    if (v === undefined || v === null || v === "") continue;
    dl.append(el("dt", k));
    const dd = el("dd");
    if (typeof v === "string") dd.textContent = v;
    else dd.append(v);
    dl.append(dd);
  }
  return dl;
}

function appendRelatedViolations(root, itemId) {
  const strings = copy[language];
  const rel = VIOL.filter((v) => (v.nodes || []).includes(itemId) || (v.edges || []).includes(itemId));
  if (!rel.length) return;
  root.append(el("h4", `${strings.secViolations} (${rel.length})`));
  const ul = el("ul", "", "ins-list");
  for (const v of rel) {
    const li = el("li");
    li.append(makeLink(strings.violLabels[v.kind] || v.kind, "violation", v.id));
    li.append(el("span", trunc(v.desc, 110), "ins-sub"));
    ul.append(li);
  }
  root.append(ul);
}

function appendCanvasActionButtons(root) {
  const strings = copy[language];
  const bar = el("div", "", "ins-actions");

  const locBtn = el("button", strings.btnShowOnCanvas, "ins-btn");
  locBtn.type = "button";
  locBtn.addEventListener("click", () => {
    setView("canvas");
    centerOnSelection();
  });
  bar.append(locBtn);

  const hopSel = $("filter-hop");
  if (hopSel.value === "all") {
    const h1 = el("button", strings.btnFocus1Hop, "ins-btn");
    h1.type = "button";
    h1.addEventListener("click", () => {
      hopSel.value = "1";
      computeFilteredSets();
      fitVisible();
      renderInspector();
    });
    bar.append(h1);
  } else {
    const exit = el("button", strings.btnShowAll, "ins-btn");
    exit.type = "button";
    exit.addEventListener("click", () => {
      hopSel.value = "all";
      computeFilteredSets();
      fitVisible();
      renderInspector();
    });
    bar.append(exit);
  }

  root.append(bar);
}

function renderInspector() {
  const panel = $("inspector");
  panel.replaceChildren();
  if (!graph) {
    panel.append(el("p", t("loadingGraph"), "muted"));
    return;
  }

  const strings = copy[language];

  if (!selected) {
    panel.append(el("h3", strings.overviewTitle));
    panel.append(el("p", strings.overviewTip));

    const acts = graph.nodes.filter((n) => n.kind === "action");
    const c1 = acts.filter((n) => n.class === 1).length;
    const c2 = acts.filter((n) => n.class === 2).length;
    const c3 = acts.filter((n) => n.class === 3).length;
    const mf = acts.filter((n) => n.mem_fence).length;

    panel.append(makeKV([
      [strings.chkC1, `${c1}`],
      [strings.chkC2, `${c2}`],
      [strings.chkC3, `${c3} (mem_fence: ${mf})`],
      [strings.chkState, `${graph.nodes.filter((n) => n.kind === "state").length}`],
      [strings.chkSync, `${graph.nodes.filter((n) => n.kind === "sync").length}`],
      [strings.tabViolations, `${VIOL.length}`],
    ]));

    panel.append(el("h4", strings.secFeaturedNodes));
    const featuredIds = [
      "action:Wallet.AddResource",
      "action:Combat.MoveDash",
      "action:Combat.DamageWithOrigination",
      "action:Combat.TriggerBlitz",
      "sync:hub-h35/HubMerge#3",
    ].filter((id) => N.has(id));
    const ful = el("ul", "", "ins-list");
    for (const id of featuredIds) {
      const n = N.get(id);
      const li = el("li");
      li.append(makeLink(nodeTitle(n), "node", n.id));
      li.append(el("span", trunc(n.desc, 80), "ins-sub"));
      ful.append(li);
    }
    panel.append(ful);

    panel.append(el("h4", `${strings.secFeaturedViols} (${VIOL.length})`));
    const vul = el("ul", "", "ins-list");
    for (const v of VIOL.slice(0, 6)) {
      const li = el("li");
      li.append(makeLink(`${strings.violLabels[v.kind] || v.kind} · ${v.id}`, "violation", v.id));
      li.append(el("span", trunc(v.desc, 84), "ins-sub"));
      vul.append(li);
    }
    panel.append(vul);
    return;
  }

  if (selected.type === "node") {
    const n = N.get(selected.id);
    if (!n) return;
    panel.append(el("h3", nodeTitle(n)));

    const badges = el("div", "", "ins-badges");
    if (n.kind === "action") {
      badges.append(makePill(strings.classLabels[n.class] || `C${n.class}`, nodeColor(n)));
      if (n.mem_fence) {
        badges.append(makePill(`mem_fence · ${n.mem_fence_role || "barrier"}`, COLORS.fence));
      }
    } else if (n.kind === "state") {
      const label = n.partition === "world"
        ? `${strings.partLabels.world} · ${strings.mergeLabels[n.merge] || n.merge}`
        : (strings.partLabels[n.partition] || n.partition);
      badges.append(makePill(label, nodeColor(n)));
    } else {
      badges.append(makePill(strings.kindLabels.sync, COLORS.sync));
    }
    if (VIOL_NODES.has(n.id)) badges.append(makePill("D076 Violation", COLORS.conflict));
    panel.append(badges);

    appendCanvasActionButtons(panel);

    const rows = [
      [strings.kvId, el("code", n.id)],
      [strings.kvKind, strings.kindLabels[n.kind] || n.kind],
    ];
    if (n.kind === "action") {
      rows.push([strings.kvSegment, n.segment || "—"]);
      rows.push([strings.kvArea, n.area || "—"]);
      if (n.where) rows.push([strings.kvWhere, el("code", n.where)]);
    } else if (n.kind === "state") {
      rows.push([strings.kvTable, el("code", n.table)]);
      rows.push([strings.kvKey, el("code", n.key)]);
      rows.push([strings.kvPartition, strings.partLabels[n.partition] || n.partition]);
      if (n.merge) rows.push([strings.kvMerge, strings.mergeLabels[n.merge] || n.merge]);
      if (n.reach) rows.push([strings.kvReach, n.reach]);
      if (n.where) rows.push([strings.kvWhere, el("code", n.where)]);
    } else if (n.kind === "sync") {
      rows.push([strings.kvSegment, (n.segments || []).join(" ↔ ") || "—"]);
      if (n.where) rows.push([strings.kvWhere, el("code", n.where)]);
    }
    if (n.source) rows.push([strings.kvSource, n.source]);
    panel.append(makeKV(rows));

    if (n.desc) {
      panel.append(el("h4", strings.secDesc));
      panel.append(el("p", n.desc));
    }
    if (n.class_reason) {
      panel.append(el("h4", strings.secClassReason));
      panel.append(el("p", n.class_reason));
    }
    if (n.serial) {
      panel.append(el("h4", strings.secSerial));
      panel.append(el("div", n.serial, "ins-serial"));
    }
    if (n.self_conflict && n.self_conflict.length) {
      const warn = el("div", "", "ins-warn");
      warn.append(el("span", language === "zh-CN" ? "两席并发自冲突键：" : "Self-conflict keys: "));
      n.self_conflict.forEach((sid, idx) => {
        if (idx > 0) warn.append(document.createTextNode(", "));
        warn.append(makeLink(nodeTitle(N.get(sid)) || sid, "node", sid));
      });
      panel.append(warn);
    }

    appendRelatedViolations(panel, n.id);

    const outEdges = OUT.get(n.id) || [];
    const inEdges = IN.get(n.id) || [];

    const renderEdgeGroup = (titleText, edges, isOutgoing) => {
      panel.append(el("h4", `${titleText} (${edges.length})`));
      if (!edges.length) {
        panel.append(el("p", strings.none, "muted"));
        return;
      }
      const ul = el("ul", "", "ins-list");
      for (const e of edges.slice(0, 60)) {
        const otherId = isOutgoing ? e.to : e.from;
        const other = N.get(otherId);
        const li = el("li");
        const pill = makePill(strings.edgeLabels[e.kind] || e.kind, edgeColor(e));
        li.append(pill, document.createTextNode(" "));
        li.append(makeLink(nodeTitle(other) || otherId, "node", otherId));
        li.append(document.createTextNode(" · "));
        li.append(makeLink(strings.inspectEdge, "edge", e.id, { center: false }));
        if (e.table) {
          li.append(el("span", `${e.table}.${e.key}`, "ins-sub"));
        } else if (e.desc) {
          li.append(el("span", trunc(e.desc, 95), "ins-sub"));
        }
        ul.append(li);
      }
      if (edges.length > 60) {
        ul.append(el("li", `… +${edges.length - 60}`, "muted"));
      }
      panel.append(ul);
    };

    renderEdgeGroup(strings.secOutEdges, outEdges, true);
    renderEdgeGroup(strings.secInEdges, inEdges, false);
    return;
  }

  if (selected.type === "edge") {
    const e = E.get(selected.id);
    if (!e) return;
    const fromN = N.get(e.from);
    const toN = N.get(e.to);

    panel.append(el("h3", `${strings.edgeLabels[e.kind] || e.kind}`));

    const badges = el("div", "", "ins-badges");
    badges.append(makePill(strings.edgeLabels[e.kind] || e.kind, edgeColor(e)));
    const isViol = VIOL_EDGES.has(e.id);
    const roleText = isViol
      ? strings.syncRoleViolation
      : (e.kind === "fence" || e.kind === "barrier")
        ? strings.syncRoleMinimal
        : e.kind === "conflict"
          ? strings.syncRoleConflict
          : strings.syncRoleLocal;
    badges.append(makePill(roleText, isViol ? COLORS.conflict : (e.kind === "fence" ? COLORS.fence : COLORS.sync)));
    panel.append(badges);

    appendCanvasActionButtons(panel);

    const rows = [
      [strings.kvFrom, makeLink(nodeTitle(fromN) || e.from, "node", e.from)],
      [strings.kvTo, makeLink(nodeTitle(toN) || e.to, "node", e.to)],
      [strings.kvSyncRole, roleText],
    ];
    if (e.table) rows.push([strings.kvSharedKey, el("code", `${e.table}.${e.key}`)]);
    if (e.merge) rows.push([strings.kvMerge, strings.mergeLabels[e.merge] || e.merge]);
    if (e.types && e.types.length) rows.push([strings.kvTypes, e.types.join(" / ")]);
    panel.append(makeKV(rows));

    if (e.desc) {
      panel.append(el("h4", strings.secDesc));
      panel.append(el("p", e.desc));
    }

    if (e.states && e.states.length) {
      panel.append(el("h4", `${strings.secConflictStates} (${e.states.length})`));
      const ul = el("ul", "", "ins-list");
      for (const sid of e.states) {
        const st = N.get(sid);
        const li = el("li");
        li.append(makeLink(nodeTitle(st) || sid, "node", sid));
        if (st?.reach) li.append(el("span", st.reach, "ins-sub"));
        ul.append(li);
      }
      panel.append(ul);
    }

    appendRelatedViolations(panel, e.id);
    return;
  }

  if (selected.type === "violation") {
    const v = VIOL.find((x) => x.id === selected.id);
    if (!v) return;
    panel.append(el("h3", strings.violLabels[v.kind] || v.kind));

    const badges = el("div", "", "ins-badges");
    badges.append(makePill(v.kind, COLORS.conflict));
    panel.append(badges);

    appendCanvasActionButtons(panel);

    panel.append(makeKV([
      [strings.kvId, el("code", v.id)],
      [strings.kvSource, v.source || "—"],
    ]));

    panel.append(el("h4", strings.secDesc));
    panel.append(el("div", v.desc || "", "ins-warn"));

    panel.append(el("h4", `${strings.secNodesInvolved} (${(v.nodes || []).length})`));
    const nul = el("ul", "", "ins-list");
    for (const nid of v.nodes || []) {
      const li = el("li");
      li.append(N.has(nid) ? makeLink(nodeTitle(N.get(nid)), "node", nid) : el("code", nid));
      nul.append(li);
    }
    panel.append(nul);

    panel.append(el("h4", `${strings.secEdgesInvolved} (${(v.edges || []).length})`));
    const eul = el("ul", "", "ins-list");
    for (const eid of v.edges || []) {
      const li = el("li");
      const e = E.get(eid);
      if (e) {
        li.append(makeLink(`${strings.edgeLabels[e.kind] || e.kind}: ${nodeTitle(N.get(e.from))} → ${nodeTitle(N.get(e.to))}`, "edge", eid));
      } else {
        li.append(el("code", eid));
      }
      eul.append(li);
    }
    panel.append(eul);

    if (Array.isArray(v.trace) && v.trace.length) {
      panel.append(el("h4", `${strings.secTrace} (${v.trace.length})`));
      const wrap = el("div", "", "trace-wrap");
      const table = el("table", "", "trace-table");
      const cols = ["seq", "seat", "action", "op", "table", "key", "version", "note"].filter((c) =>
        v.trace.some((step) => step && typeof step === "object" && step[c] !== undefined),
      );
      const thead = el("thead");
      const trH = el("tr");
      for (const c of cols) trH.append(el("th", c));
      thead.append(trH);
      table.append(thead);

      const tbody = el("tbody");
      for (const step of v.trace) {
        const tr = el("tr");
        for (const c of cols) {
          const td = el("td");
          const val = step?.[c];
          if (c === "action" && val && N.has(`action:${val}`)) {
            td.append(makeLink(val, "node", `action:${val}`));
          } else if (val !== undefined && val !== null) {
            td.textContent = typeof val === "object" ? JSON.stringify(val) : String(val);
          }
          tr.append(td);
        }
        tbody.append(tr);
      }
      table.append(tbody);
      wrap.append(table);
      panel.append(wrap);
    }
  }
}

// ------------------------------------------------------------------ pointer & touch events
function setupCanvasInput() {
  const pointers = new Map();
  let dragStart = null;
  let pinchStart = null;

  canvas.addEventListener("pointerdown", (ev) => {
    canvas.setPointerCapture(ev.pointerId);
    pointers.set(ev.pointerId, { x: ev.clientX, y: ev.clientY });
    if (pointers.size === 1) {
      dragStart = { x: ev.clientX, y: ev.clientY, tx: cam.tx, ty: cam.ty, moved: false };
      pinchStart = null;
      canvas.classList.add("dragging");
    } else if (pointers.size === 2) {
      const [p1, p2] = [...pointers.values()];
      const dist = Math.hypot(p2.x - p1.x, p2.y - p1.y);
      const rect = canvas.getBoundingClientRect();
      pinchStart = {
        dist: Math.max(dist, 1),
        scale: cam.s,
        midX: (p1.x + p2.x) / 2 - rect.left,
        midY: (p1.y + p2.y) / 2 - rect.top,
        tx: cam.tx,
        ty: cam.ty,
      };
      dragStart = null;
    }
  });

  canvas.addEventListener("pointermove", (ev) => {
    const rect = canvas.getBoundingClientRect();
    if (pointers.has(ev.pointerId)) {
      pointers.set(ev.pointerId, { x: ev.clientX, y: ev.clientY });
      if (pointers.size === 2 && pinchStart) {
        const [p1, p2] = [...pointers.values()];
        const dist = Math.max(Math.hypot(p2.x - p1.x, p2.y - p1.y), 1);
        const factor = dist / pinchStart.dist;
        const nextScale = Math.min(Math.max(pinchStart.scale * factor, 0.06), 2.8);
        const wx = (pinchStart.midX - pinchStart.tx) / pinchStart.scale;
        const wy = (pinchStart.midY - pinchStart.ty) / pinchStart.scale;
        cam.s = nextScale;
        cam.tx = pinchStart.midX - wx * cam.s;
        cam.ty = pinchStart.midY - wy * cam.s;
        requestDraw();
        return;
      }
      if (pointers.size === 1 && dragStart) {
        const dx = ev.clientX - dragStart.x;
        const dy = ev.clientY - dragStart.y;
        if (Math.abs(dx) + Math.abs(dy) > 4) dragStart.moved = true;
        cam.tx = dragStart.tx + dx;
        cam.ty = dragStart.ty + dy;
        requestDraw();
        return;
      }
    }

    // Hover feedback (desktop mouse)
    if (ev.pointerType === "mouse" && graph) {
      const { x, y } = screenToWorld(ev.clientX - rect.left, ev.clientY - rect.top);
      const nid = hitTestNode(x, y);
      if (nid !== hoveredId) {
        hoveredId = nid;
        canvas.style.cursor = nid ? "pointer" : "grab";
        requestDraw();
      }
    }
  });

  const endPointer = (ev) => {
    const wasTap = pointers.size === 1 && dragStart && !dragStart.moved;
    pointers.delete(ev.pointerId);
    if (pointers.size === 0) {
      canvas.classList.remove("dragging");
      dragStart = null;
      pinchStart = null;
    }
    if (wasTap && graph) {
      const rect = canvas.getBoundingClientRect();
      const { x, y } = screenToWorld(ev.clientX - rect.left, ev.clientY - rect.top);
      const nid = hitTestNode(x, y);
      if (nid) {
        selectItem("node", nid);
        return;
      }
      const eid = hitTestEdge(x, y);
      if (eid) {
        selectItem("edge", eid);
        return;
      }
      selectItem(null, null);
    }
  };

  canvas.addEventListener("pointerup", endPointer);
  canvas.addEventListener("pointercancel", endPointer);

  canvas.addEventListener("wheel", (ev) => {
    ev.preventDefault();
    const rect = canvas.getBoundingClientRect();
    const factor = ev.deltaY < 0 ? 1.18 : 1 / 1.18;
    zoomBy(factor, ev.clientX - rect.left, ev.clientY - rect.top);
  }, { passive: false });
}

// ------------------------------------------------------------------ Module C: visual primitives
function renderVisualPrimitives() {
  if (!vpData) return;
  const strings = copy[language];
  const catMap = new Map(vpData.categories.map((c) => [c.id, c]));
  const statusMap = new Map(vpData.statuses.map((s) => [s.id, s]));

  // Category filter pills
  const catBar = $("vp-cat-bar");
  catBar.replaceChildren();
  const allCatBtn = el("button", `${strings.vpAllCats} (${vpData.primitives.length})`, "vp-pill");
  allCatBtn.type = "button";
  allCatBtn.setAttribute("aria-pressed", String(vpActiveCat === "all"));
  allCatBtn.addEventListener("click", () => {
    vpActiveCat = "all";
    renderVisualPrimitives();
  });
  catBar.append(allCatBtn);

  for (const cat of vpData.categories) {
    const count = vpData.primitives.filter((p) => p.category === cat.id).length;
    const btn = el("button", "", "vp-pill");
    btn.type = "button";
    btn.setAttribute("aria-pressed", String(vpActiveCat === cat.id));
    const sw = el("span", "", "vp-swatch");
    sw.style.background = cat.color;
    const loc = cat[language] || cat.en;
    btn.append(sw, el("span", `${loc.shortName} (${count})`));
    btn.addEventListener("click", () => {
      vpActiveCat = cat.id;
      renderVisualPrimitives();
    });
    catBar.append(btn);
  }

  // Status filter pills (show live counts; skip empty status buckets)
  const statusBar = $("vp-status-bar");
  statusBar.replaceChildren();
  const allStBtn = el("button", `${strings.vpAllStatuses} (${vpData.primitives.length})`, "vp-status-btn");
  allStBtn.type = "button";
  allStBtn.setAttribute("aria-pressed", String(vpActiveStatus === "all"));
  allStBtn.addEventListener("click", () => {
    vpActiveStatus = "all";
    renderVisualPrimitives();
  });
  statusBar.append(allStBtn);

  for (const st of vpData.statuses) {
    const cnt = vpData.primitives.filter((p) => p.status === st.id).length;
    if (!cnt) continue;
    const btn = el("button", `${st[language] || st.en} (${cnt})`, "vp-status-btn");
    btn.type = "button";
    btn.setAttribute("aria-pressed", String(vpActiveStatus === st.id));
    btn.addEventListener("click", () => {
      vpActiveStatus = st.id;
      renderVisualPrimitives();
    });
    statusBar.append(btn);
  }

  // Category summary banner when a single category is active
  const summaryBox = $("vp-cat-summary");
  if (vpActiveCat !== "all" && catMap.has(vpActiveCat)) {
    const cat = catMap.get(vpActiveCat);
    const loc = cat[language] || cat.en;
    summaryBox.replaceChildren(el("strong", `${cat.order}. ${loc.name}`), document.createTextNode(loc.summary));
    summaryBox.hidden = false;
  } else {
    summaryBox.hidden = true;
  }

  // Filter rows
  const q = ($("vp-search")?.value || "").trim().toLowerCase();
  const rows = vpData.primitives.filter((item) => {
    if (vpActiveCat !== "all" && item.category !== vpActiveCat) return false;
    if (vpActiveStatus !== "all" && item.status !== vpActiveStatus) return false;
    if (!q) return true;
    const loc = item[language] || item.en;
    const cat = catMap.get(item.category);
    const catLoc = cat ? (cat[language] || cat.en) : null;
    const hay = [
      item.symbols,
      item.calls,
      item.decision,
      loc.role,
      loc.statusNote,
      loc.strategy,
      catLoc?.name,
    ]
      .filter(Boolean)
      .join(" ")
      .toLowerCase();
    return hay.includes(q);
  });

  $("vp-count").textContent = strings.vpCount(rows.length, vpData.primitives.length);

  const tbody = $("vp-tbody");
  tbody.replaceChildren();
  if (!rows.length) {
    const tr = el("tr");
    const td = el("td", strings.vpEmpty, "vp-empty");
    td.colSpan = 6;
    tr.append(td);
    tbody.append(tr);
    return;
  }

  for (const item of rows) {
    const cat = catMap.get(item.category);
    const catLoc = cat ? (cat[language] || cat.en) : { shortName: item.category };
    const st = statusMap.get(item.status);
    const loc = item[language] || item.en;
    const isOpen = vpExpanded.has(item.id);

    const tr = el("tr", "", `vp-row${isOpen ? " expanded" : ""}`);

    const tdCat = el("td");
    const chip = el("span", "", "vp-cat-chip");
    const sw = el("span", "", "vp-swatch");
    sw.style.background = cat?.color || COLORS.sync;
    chip.append(sw, el("span", catLoc.shortName));
    tdCat.append(chip);

    const tdSym = el("td");
    tdSym.append(el("code", item.symbols, "vp-sym-code"));

    const tdCalls = el("td", item.calls, "vp-calls");

    const tdStatus = el("td");
    tdStatus.append(el("span", st ? (st[language] || st.en) : item.status, `vp-status-pill ${item.status}`));
    if (item.decision) tdStatus.append(el("span", item.decision, "vp-decision"));

    const tdRole = el("td", loc.role, "vp-role");

    const tdAct = el("td");
    const expBtn = el("button", isOpen ? strings.vpCollapse : strings.vpExpand, "vp-expand-btn");
    expBtn.type = "button";
    expBtn.setAttribute("aria-expanded", String(isOpen));
    tdAct.append(expBtn);

    const toggle = () => {
      if (vpExpanded.has(item.id)) vpExpanded.delete(item.id);
      else vpExpanded.add(item.id);
      renderVisualPrimitives();
    };
    tr.addEventListener("click", toggle);
    expBtn.addEventListener("click", (ev) => {
      ev.stopPropagation();
      toggle();
    });

    tr.append(tdCat, tdSym, tdCalls, tdStatus, tdRole, tdAct);
    tbody.append(tr);

    if (isOpen) {
      const dtr = el("tr", "", "vp-detail-row");
      const dtd = el("td");
      dtd.colSpan = 6;
      const box = el("div", "", "vp-detail-box");
      if (cat?.color) box.style.borderLeftColor = cat.color;

      const pStatus = el("p");
      pStatus.append(el("span", `${strings.vpDetailStatus}:`, "vp-detail-label"), document.createTextNode(loc.statusNote));
      const pStrat = el("p");
      pStrat.append(el("span", `${strings.vpDetailStrategy}:`, "vp-detail-label"), document.createTextNode(loc.strategy));
      box.append(pStatus, pStrat);
      dtd.append(box);
      dtr.append(dtd);
      tbody.append(dtr);
    }
  }
}

async function loadVisualPrimitives() {
  const search = $("vp-search");
  if (search) {
    search.addEventListener("input", () => renderVisualPrimitives());
  }
  try {
    const res = await fetch(new URL("./visual-primitives.json", import.meta.url), {
      signal: AbortSignal.timeout(15000),
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const data = await res.json();
    if (!Array.isArray(data.categories) || !Array.isArray(data.primitives)) {
      throw new Error("Invalid visual-primitives.json");
    }
    vpData = data;
    if (data.scanStats) {
      $("scan-scripts").textContent = Number(data.scanStats.scripts).toLocaleString();
      $("scan-funcs").textContent = Number(data.scanStats.luaFunctions).toLocaleString();
      $("scan-symbols").textContent = Number(data.scanStats.engineSymbols).toLocaleString();
      $("scan-catalog").textContent = `${data.scanStats.categories} · ${data.scanStats.primitivesLabel}`;
    }
    renderVisualPrimitives();
  } catch (err) {
    $("vp-count").textContent = `${t("vpFailed")} (${err.message || err})`;
    const tbody = $("vp-tbody");
    const tr = el("tr");
    const td = el("td", t("vpFailed"), "vp-empty");
    td.colSpan = 6;
    tr.append(td);
    tbody.replaceChildren(tr);
  }
}

// ------------------------------------------------------------------ init
async function init() {
  for (const btn of document.querySelectorAll("[data-language]")) {
    btn.addEventListener("click", () => {
      language = btn.dataset.language;
      saveLanguage(language);
      applyTranslations();
    });
  }

  for (const btn of document.querySelectorAll("[data-preset]")) {
    btn.addEventListener("click", () => applyPreset(btn.dataset.preset));
  }

  for (const tab of document.querySelectorAll("[data-view]")) {
    tab.addEventListener("click", () => setView(tab.dataset.view));
  }

  $("graph-search").addEventListener("input", () => computeFilteredSets());
  $("filter-segment").addEventListener("change", () => {
    presetMode.segs = null;
    computeFilteredSets();
    fitVisible();
  });
  $("filter-hop").addEventListener("change", () => {
    computeFilteredSets();
    fitVisible();
    renderInspector();
  });
  $("node-filters").addEventListener("change", () => computeFilteredSets());
  $("edge-filters").addEventListener("change", () => computeFilteredSets());

  $("btn-zoom-in").addEventListener("click", () => zoomBy(1.25));
  $("btn-zoom-out").addEventListener("click", () => zoomBy(1 / 1.25));
  $("btn-fit").addEventListener("click", () => fitVisible());
  $("btn-center-sel").addEventListener("click", () => centerOnSelection());
  $("btn-clear-sel").addEventListener("click", () => {
    $("filter-hop").value = "all";
    selectItem(null, null);
  });

  $("nodes-more").addEventListener("click", () => {
    nodesLimit += LIST_PAGE;
    renderLists();
  });
  $("edges-more").addEventListener("click", () => {
    edgesLimit += LIST_PAGE;
    renderLists();
  });

  setupCanvasInput();
  window.addEventListener("resize", resizeCanvas);

  applyTranslations();
  resizeCanvas();
  loadVisualPrimitives();

  try {
    const res = await fetch(new URL("./graph.json", import.meta.url), {
      signal: AbortSignal.timeout(15000),
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    graph = await res.json();
    if (!Array.isArray(graph.nodes) || !Array.isArray(graph.edges)) {
      throw new Error("Invalid graph.json");
    }
  } catch (err) {
    $("graph-status").textContent = `${t("failedGraph")} (${err.message || err})`;
    $("inspector").replaceChildren(el("p", t("failedGraph"), "ins-warn"));
    return;
  }

  for (const n of graph.nodes) {
    N.set(n.id, n);
    OUT.set(n.id, []);
    IN.set(n.id, []);
  }
  for (const e of graph.edges) {
    E.set(e.id, e);
    OUT.get(e.from)?.push(e);
    IN.get(e.to)?.push(e);
  }

  SEGS = (graph.meta?.segments || []).map((s) => ({ ...s }));
  if (graph.nodes.some((n) => n.kind === "action" && !n.segment)) {
    SEGS.push({ id: "(unsegmented)", label: "(unsegmented)" });
  }
  VIOL = graph.violations || [];
  for (const v of VIOL) {
    for (const nid of v.nodes || []) VIOL_NODES.add(nid);
    for (const eid of v.edges || []) VIOL_EDGES.add(eid);
  }

  // Populate live numbers
  const acts = graph.nodes.filter((n) => n.kind === "action");
  $("stat-nodes").textContent = graph.nodes.length.toLocaleString();
  $("stat-edges").textContent = graph.edges.length.toLocaleString();
  $("stat-violations").textContent = String(VIOL.length);
  $("count-c1").textContent = String(acts.filter((n) => n.class === 1).length);
  $("count-c2").textContent = String(acts.filter((n) => n.class === 2).length);
  $("count-c3").textContent = String(acts.filter((n) => n.class === 3).length);

  const segSel = $("filter-segment");
  for (const s of SEGS) {
    const opt = el("option", s.label && s.label !== s.id ? `${s.label} (${s.id})` : s.id);
    opt.value = s.id;
    segSel.append(opt);
  }

  computeLayout();
  applyTranslations();
  applyPreset("overview");
}

init();
