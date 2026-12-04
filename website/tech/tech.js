import { buildStateHash, getInitialLanguage, saveLanguage } from "../assets/spoilers.js";
import { initScatterDemo, refreshScatterLanguage } from "./scatter.js?v=v012-3";

const copy = {
  en: {
    pageTitle: "Tech: Computation-Graph Minimal Synchronization | Hades2Together",
    skip: "Skip to content",
    navHome: "Downloads",
    navTheory: "Minimal Sync",
    navExplorer: "Graph Explorer",
    navVisual: "Visibility Subgraph",
    navAdapters: "Narrow Adapters",
    navScatter: "Formation & A*",
    navBasis: "Action Basis",
    navMilestones: "Live Proof",
    back: "Back to downloads",
    heroEyebrow: "TECH DEEP DIVE · COMPUTATION-GRAPH MINIMAL SYNCHRONIZATION",
    heroTitle: "Minimal Synchronization via Computation Graph",
    heroDesc: "Formalizing Hades II co-op as a single minimal-synchronization problem on the program computation graph: Class 1/2/3 shared-state ordering, deadline-aware min-cost flow streaming, runtime conflict-graph checking, and collection & abstraction of visibility-only sink primitives executed directly on the guest's native engine.",
    heroCtaExplorer: "Open interactive graph explorer",
    heroCtaScatter: "Formation QP & A* live simulator",
    heroCtaBasis: "Canonical action basis & zero magic numbers",
    heroCtaVisual: "Visibility-only subgraph (479 scripts)",
    heroCtaAdapters: "Narrow-interface adapters & releases",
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
    reachBody: "Correctness depends strictly on state reachability (personal, map-scoped, or global). Presentation nodes—remote animations, VFX, camera, and non-locking combat speech (ev2 speech)—are visibility-only sinks that converge without entering sync barriers.",
    reachPt1: "Map-scoped states (reach = map:Room) never conflict with players in another map, enabling free local Crossroads navigation (D068).",
    reachPt2: "Visibility-only sinks have zero outgoing write edges into shared gameplay state; serialcheck flags any violation as uncommitted_visible.",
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
    vkOobDesc: "Writing another seat's personal key, writing beyond map reach, or performing a non-commutative overwrite on a commutative key—structurally blocking cross-seat state corruption.",
    vkBarrierTitle: "Missing mem_fence",
    vkBarrierDesc: "Reading a stale version of an effect state after another seat already committed an update without read-version validation.",
    vkUncomTitle: "Uncommitted Visible",
    vkUncomDesc: "Reading streamed data before hubCommit arrives (D074), or allowing visibility-only sink data to feed correctness writes (D073).",
    explorerEyebrow: "MODULE B · LIVE INTERACTIVE COMPUTATION GRAPH",
    explorerTitle: "Interactive Local Subgraph & Full Catalog Explorer",
    explorerIntro: "Directly powered by the real exported graph.json (954 nodes, 2,222 edges, 11 violations). To keep the canvas crisp and immediately legible, the canvas renders focused local subgraphs with compact local relayout, while the All Nodes / All Edges tabs search the entire 954-node graph and jump into any node's 1-hop or 2-hop neighborhood.",
    presetLabel: "Local subgraphs:",
    presetMemfence: "Combat mem_fence barriers",
    presetC1C3: "Class 1 local vs Class 3 barrier",
    presetViolations: "Violation chains",
    presetHub: "Crossroads sync & claims",
    searchPlaceholder: "Search all 954 nodes & 2,222 edges (name, key, file)…",
    filterSeg: "Segment",
    allSegments: "Current preset",
    filterHop: "Local depth",
    hopPreset: "Curated subgraph",
    hop1: "1-hop around selected",
    hop2: "2-hop around selected",
    tabCanvas: "Local Canvas",
    tabNodes: "All Nodes",
    tabEdges: "All Edges",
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
    canvasHint: "Drag to pan · Wheel / pinch to zoom · Click node/edge to inspect · Double-click node for 1-hop local subgraph",
    loadMore: "Load more",
    loadingGraph: "Loading graph.json…",
    failedGraph: "Could not load graph.json.",
    footer: "Hades2Together · Minimal Synchronization & Computation Graph",
    sourceAction: "Source on GitHub",
    colSync: "Sync Barriers",
    colAction: "Player Actions",
    colState: "State Keys",
    fullScaleLabel: (tn, te, tv) => `Full graph: ${tn.toLocaleString()} nodes · ${te.toLocaleString()} edges · ${tv} violations`,
    localScaleLabel: (vn, ve) => `Local canvas: ${vn} nodes · ${ve} edges`,
    focusPresetLabel: (name) => `Local preset: ${name}`,
    focusNodeLabel: (hops, label) => `${hops}-hop local around ${label}`,
    focusSegmentLabel: (seg) => `Segment subgraph: ${seg}`,
    focusSearchLabel: (q) => `Search subgraph: "${q}"`,
    noticeDense: (n) => `This local view has ${n} nodes — click any node or switch to 1-hop focus for a cleaner view.`,
    btnFocusLocal: "Focus local",
    listNodesMeta: (shown, total, fullTotal) => `Showing ${shown} of ${total} matching nodes (full graph: ${fullTotal}) — click "Focus local" to open 1-hop canvas`,
    listEdgesMeta: (shown, total, fullTotal) => `Showing ${shown} of ${total} matching edges (full graph: ${fullTotal}) — click "Focus local" to open 1-hop canvas`,
    listViolMeta: (total) => `${total} runtime violations detected by serialcheck — click "Focus local" to inspect on canvas`,
    overviewTitle: "Local Subgraph Overview",
    overviewTip: "The canvas shows a compact local subgraph with automatic relayout. Click any node/edge to inspect, double-click a node to center its 1-hop neighborhood, or search all 954 nodes in the All Nodes tab.",
    btnShowOnCanvas: "Center on Canvas",
    btnFocus1Hop: "1-hop local view",
    btnFocus2Hop: "2-hop local view",
    btnReturnPreset: "Back to preset",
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
    cutTag: "STRUCTURAL PREVENTION ON THE MINIMAL CUT",
    cutTitle: "Four Failure Classes Prevented by Aligning Visibility Sink Edges",
    cutBody: "Aligning both state read edges (e.g., clearing CurrentHubRoom on run entry so stock HUDLogic reads valid run context) and event trigger edges (e.g., CreateProjectileFromUnit, MapState.Reticles, StartRoomPresentation, PopOverheadText) on the minimal sync cut—and delegating execution directly to the guest's stock engine—structurally prevents four failure classes: (1) missing animations, Boss AoE warning rings, rotating lasers, and detonations caused by hand-rebuilding proxy puppets; (2) hidden HUD panels and sidebars caused by unaligned run-entry state; (3) per-Boss and per-content hardcoded maintenance overhead; and (4) gameplay or save side effects, since visibility-only sink nodes have zero outgoing write edges to shared state (D040).",
    route1Badge: "Cut 1 · Full Lockstep",
    route1Title: "Replicating the Entire Non-Deterministic Graph",
    route1Body: "Cloning every node across every client diverges within seconds under non-deterministic wait(dt) coroutines, C++ physics/pathfinding, and randomized AI branching.",
    route2Badge: "Cut 2 · Hand-Built Proxies",
    route2Title: "Severing Stock Visibility Sinks & Rebuilding Approximations",
    route2Body: "Replacing native sinks with ad-hoc BlankObstacle proxies, custom HUD rewrites, or skipped room-entry scripts severs downstream stock subgraphs—inviting missing Boss telegraphs/lasers, stale-state UI hiding, and unbounded per-Boss hardcoding.",
    route3Badge: "Cut 3 · H2T Minimal Cut (Chosen)",
    route3Title: "Unified Minimal Sync: Shared State + Native Visibility Sinks",
    route3Body: "On one unified computation graph, synchronize only minimal shared state and upstream inputs (state read edges & scalar trigger edges) of visibility sink nodes, then execute those sinks natively in the guest's stock engine: HUDLogic.lua (D096), harmless CreateProjectileFromUnit + ExpireProjectiles & MapState.Reticles (D097), 7 major cutscenes (D095), StartRoomPresentation & banners (D098), and the D099 presmirror forwarder. Zero outgoing write edges guarantee D040 zero-side-effect isolation by construction.",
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
    adaptersEyebrow: "MODULE D · ZERO-HACK CONSTITUTION & NARROW-INTERFACE ADAPTER LEDGER (D122)",
    adaptersTitle: "Mechanized Narrow-Interface Adapters & Release Provenance",
    adaptersIntro: "Hades2Together rejects ad-hoc hacks, per-room special cases, and hardcoded cutscene whitelists. Every engine adaptation forced by the closed-source Hades II runtime must live inside a documented, orthogonal mechanism with a narrow interface and clear release provenance.",
    adaptersRuleTag: "D122 · ZERO-HACK ENGINEERING CONSTITUTION",
    adaptersRuleTitle: "Root-Cause Only · Mechanized Narrow Interfaces · Documented Necessity",
    adaptersRuleBody: "1) Never patch individual rooms, bosses, or cutscenes—fix the underlying mechanism or general primitive layer. 2) Confine unavoidable closed-source engine adaptations to narrow, orthogonal boundaries (src/hack/ & native/). 3) Explicitly document why each adapter is unavoidable (e.g., closed-source Hades II engine cannot be modified) and which release introduced it.",
    adaptersAllReleases: "All releases",
    adaptersCount: (shown, total) => `Showing ${shown} / ${total} mechanized adapter boundaries`,
    adaptersFailed: "Could not load adapters.json.",
    adaptersIntroduced: "Introduced",
    adaptersEvolved: "Evolved",
    adaptersLayerLua: "Lua Narrow Boundary (src/hack)",
    adaptersLayerNative: "C++20 Native Bridge (d3d12.dll)",
    adaptersWhyLabel: "Why Unavoidable (Closed-Source Constraint)",
    adaptersInterfaceLabel: "Narrow Interface & Mechanism",
    adaptersInvariantsLabel: "Invariants & Regression Gate",
    adaptersFilesLabel: "Boundary Files",
    scatterEyebrow: "MODULE E · TERRAIN-ADAPTIVE FORMATION SCATTER & A* NAVIGATION (D123)",
    scatterTitle: "Flood-Fill Constrained Quadratic Scatter & A* Pathfinding for Arbitrary N",
    scatterIntro: "Replacing 5 legacy hardcoded offset sites with one orthogonal mechanism (SeatNav): computing the anchor-connected walkable domain via bounded Flood-Fill, solving a mesh-generation-inspired constrained quadratic optimization problem for arbitrary party size N, and routing every seat along 8-neighbor A* + LOS pulled trajectories with dynamic character avoidance.",
    scatterMotivTag: "D122 / D123 · FROM HARDCODED OFFSETS TO GENERAL MECHANISM",
    scatterMotivTitle: "Why Fixed-Ring Offsets & Naive Teleports Break on Real Hades II Rooms",
    scatterMotivBody: "Fixed circular offsets around an anchor fail structurally on irregular room geometries: seats clip into solid walls or doorway jambs, teleport right across 1-cell thin partition walls onto walkable but unreachable opposite chambers (invisible to point-only IsLocationBlocked checks), cannot generalize to arbitrary party size N, and deadlock during scripted story walks when naively loosening SuccessDistance.",
    scatterMathTag: "GEOMETRY PROCESSING LINEAGE · CONSTRAINED QUADRATIC FORMULATION",
    scatterMathTitle: "Borrowing Tetrahedral Mesh Optimization for Arbitrary-N Formation Equilibrium",
    scatterMathIntro: "Instead of hand-tuning geometric patterns per room or player count, we formulate multi-seat scattering as a bounded-domain variational equilibrium problem directly grounded in three classic mesh generation and geometry processing frameworks:",
    lit1Title: "Constrained Centroidal Voronoi Tessellation (CVT)",
    lit1Desc: "Minimizes weighted Voronoi quadratic energy inside a bounded domain Ω so generators naturally distribute with uniform density while respecting irregular boundary geometry.",
    lit2Title: "Variational Tetrahedral Meshing / ODT",
    lit2Desc: "Couples iterative variational quadratic energy relaxation with strict boundary manifold projection so vertices settle smoothly without ever escaping the valid domain.",
    lit3Title: "Bubble Mesh & Active-Set QP Vertex Smoothing",
    lit3Desc: "Converts pairwise minimum-spacing and wall anti-penetration bounds into active-set quadratic penalty potentials solved to local force equilibrium.",
    mathSubjectTo: "subject to",
    mathHardNote: "(hard topological constraint: strictly inside the anchor's Flood-Fill connected walkable component)",
    termATitle: "Anchor Attraction",
    termADesc: "Keeps the formation compactly centered around target anchor x₀ (doorway, portal, NPC, or boss trigger).",
    termMTitle: "Current-Slot Inertia",
    termMDesc: "Biases each seat toward its prior position so moving anchors shift formations smoothly without crossing paths.",
    termSTitle: "Pairwise Anti-Overlap",
    termSTDesc: "Bubble-mesh quadratic repulsion activates below d_min, guaranteeing crisp spacing for any party size N.",
    termBTitle: "Obstacle SDF Clearance",
    termBDesc: "Pushes seats along the obstacle distance field gradient ∇d_obs away from walls and pillars.",
    termHTitle: "Connected-Domain Projection",
    termHDesc: "Projects every iterate onto Flood-Fill Ω_walk(x₀), structurally eliminating thin-wall leaks and stuck spawns.",
    stage1Badge: "Stage 1 · Topology",
    stage1Title: "Bounded Flood-Fill Domain & Multi-Source BFS SDF",
    stage1Rule: "Queries only engine IsLocationBlocked on a local grid to extract Ω_walk(x₀) and exact obstacle distance d_obs.",
    stage1Why: "4-connected BFS strictly isolates the anchor's reachable side—completely eliminating cross-thin-wall placements across arbitrary room shapes without exporting navmeshes.",
    stage2Badge: "Stage 2 · Equilibrium",
    stage2Title: "Arbitrary-N Projected Gauss-Seidel / Active-Set QP",
    stage2Rule: "Iterative quadratic relaxation with exact feasible-domain projection Π_Ω after every sweep.",
    stage2Why: "Scales seamlessly to N = 2, 3, 4, 6, 8, 12+ seats, degrades gracefully to staggered queues inside narrow corridors, and converges deterministically in <1 ms in pure Lua.",
    stage3Badge: "Stage 3 · Locomotion",
    stage3Title: "8-Neighbor A* (No Corner-Cutting) + LOS Pulling + Avoidance",
    stage3Rule: "Octile A* forbids diagonal corner-cutting; supercover LOS raycast pulls jagged cells into smooth paths.",
    stage3Why: "Combined with dynamic pairwise character avoidance steering so spawn scatter, overlap resolution, and scripted walks all travel along real walkable routes.",
    budgetTag: "<100-CELL SCALE · 1–2MS REAL-TIME BUDGET",
    budgetTitle: "CPU L1-Resident Small Active Set Stays Well Inside 1–2ms",
    budgetBody: "Running inside single-threaded retail Lua at 60 FPS (16.67 ms/frame) forbids global room scans or heavy dense matrix solves. Fixing the local uniform grid to cellSize = 64px and maxRadius = 320px (r = 5 cells) caps the circular walkable domain at π·r² ≤ 80 cells (<100 cells hard bound).",
    budgetPt1: "The entire active set and ≤ 80-cell domain fit squarely inside CPU L1 Cache, keeping pure Lua QP convergence well under 1ms with zero external native solver overhead.",
    budgetPt2: "Cold end-to-end execution (Flood-Fill + SDF + Active-Set QP + 8-neighbor A* + LOS) stays steadily within a 1–2ms real-time budget regardless of total room size.",
    budgetPt3: "Live 4-stage timing telemetry (Flood-Fill / SDF / QP / A* / Total ms) is instrumented directly in the interactive sandbox below.",
    cacheTag: "THREE-TIER CACHE ARCHITECTURE · MAPLOADS INVALIDATION",
    cacheTitle: "L1 / L2 / L3 Hierarchy Drops Hot Hits to Microseconds (<0.01ms)",
    cacheBody: "Engine FFI point queries (IsLocationBlocked) and recurring room anchors—spawns, exit doors, and high-frequency party pulls—are amortized across three cache tiers that automatically clear on MapLoads++ to prevent stale leaks:",
    cacheL1Title: "Room Static Grid Obstacle Cache",
    cacheL1Desc: "Memoizes engine IsLocationBlocked(x, y) FFI results per cell across the room lifetime, eliminating redundant Lua→C++ boundary crossings.",
    cacheL2Title: "Local Connected Domain & SDF LRU Cache",
    cacheL2Desc: "Caches bounded Flood-Fill Ω_walk and obstacle SDF keyed by anchor cell—changing party size N or revisiting a doorway triggers L2 Domain HIT (~0ms Stage 1).",
    cacheL3Title: "Scatter Solution LRU Cache (<0.01ms Hot Hit)",
    cacheL3Desc: "Caches converged QP endpoint slots & A* paths keyed by (anchor, N); repeated spawns, gates, and pulls hit L3 Solution HIT in microseconds (<0.01ms) and auto-invalidate on MapLoads++.",
    simTag: "LIVE IN-BROWSER SIMULATION · ISOMORPHIC TO LUA D123",
    simTitle: "Interactive Flood-Fill QP Scatter & A* Sandbox",
    simPresetLabel: "Terrain presets:",
    simSeatsLabel: "Party size N:",
    simToolLabel: "Canvas brush:",
    simLayersLabel: "Layers:",
    simCacheLabel: "3-Tier Cache:",
    telCells: "Connected |Ω_walk| (<100c)",
    telSolve: "Flood / SDF / QP / A* (Total)",
    telDist: "Min Pairwise d_min",
    telWall: "Worst Wall Margin",
    telErrors: "Cross-Wall / Blocked Errors",
    scLgWall: "Solid Wall",
    scLgRoad: "Walkable Road (Ω_walk)",
    scLgAnchor: "Anchor x₀",
    scLgSeat: "D123 Optimal Slot",
    scLgLegacy: "Legacy Cross-Wall / Blocked",
    scLgUnreach: "Unreachable Floor",
    scatterEvolveBadge: "v0.1.1+ Evolution (D125)",
    scatterEvolveText: "Extended with a configurable 160° forward scatter cone (scatterConeDeg = 160, avoiding backward placements), rotation-invariant ±20° final heading jitter (scatterHeadingJitterDeg = 20), and Lyapunov monotonic-contraction terminal approach (v · û ≥ 0.65) for smooth turn-while-walking without looping.",
    basisEyebrow: "MODULE F · CANONICAL ACTION BASIS & ZERO MAGIC NUMBERS (D125 / D126)",
    basisTitle: "Canonical Action Basis, Hoare Invariant Closure & Zero-Magic-Number Schema",
    basisIntro: "Eliminating O(m^k) multi-action combinatorial explosion in co-op engines and test harnesses by collapsing player-visible operations into an orthogonal basis A whose atoms each satisfy {I} a {I}, enforced by a 6-check machine invariant gate and a single zero-magic-number Config.SCHEMA.",
    basisProbTag: "THE O(m^k) COMBINATORIAL EXPLOSION TRAP",
    basisProbTitle: "Why Chaining Co-op Actions Triggers Unexplainable Drift, Stuck Locks & Mystery Teleports",
    basisProbBody: "Traditional co-op mods and multi-step demo scripts easily fall into an O(m^k) testing trap: individual actions appear fine in isolation, yet chaining k actions suddenly causes phantom drift, stuck input locks, or unexplained teleports—so even frame-by-frame video review cannot tell which layer broke. The root cause is that one action quietly violates the global state invariant I (e.g., an engine InputBlock surviving LoadMap, paused takeover feeding its own virtual stick back to the authority, or silent staging teleports leaking into visible locomotion), poisoning every subsequent action.",
    basisMathTag: "HOARE LOGIC · INVARIANT CLOSURE THEOREM",
    basisMathTitle: "Collapsing Verification & Debugging Complexity from O(m^k) to O(m)",
    basisComplexityTag: "COMPLEXITY COLLAPSE",
    basisTheoremNote: "If every atomic action in basis A preserves global invariant I, any serial composition is provably valid by induction—reducing verification from exponential sequence testing to linear per-atom gating.",
    basisMathCorollary: "Engineering corollary: compress all player-visible interactions and test CLI operations into a small, orthogonal Canonical Action Basis A (size m). When every atom a ∈ A independently satisfies {I} a {I}—starting in a clean state and restoring I before returning—any k-step composition a₁ ∘ a₂ ∘ … ∘ aₖ is guaranteed valid without enumerating m^k sequences, and any defect is isolated to the single failing atom in O(m) effort.",
    basisInvTag: "D126 · MACHINE-CHECKED INVARIANT GATE",
    basisInvTitle: "assertInvariant(I): Six Orthogonal Post-Conditions Checked After Every Atom",
    basisInvIntro: "Implemented in CanonicalInvariant.check (and exposed read-only via seatnav invariant), these six checks replace subjective visual guesswork with deterministic pass/fail telemetry across authority and guest windows:",
    invLocksTitle: "Clean Input Control & Locks",
    invLocksDesc: "seatInputBlock == none with zero stale seatNav/talk/cutscene locks, and authority/guest IsInputAllowed strictly agree across room loads.",
    invPhasingTitle: "Zero Leftover Temporary Phasing",
    invPhasingDesc: "Temporary H2TSeatNav anti-jamming phasing is 100% cleared on every exit path, while orthogonal downed H2TInert phasing remains intact.",
    invSyncTitle: "Bounded Dual-End Synchronization",
    invSyncDesc: "Terminal divergence stays bounded (|local − auth| ≤ ε), facing angles match within tolerance, and zero runaway snap teleports occur.",
    invRestTitle: "Zero Drift at Rest",
    invRestDesc: "Velocity decays cleanly to zero into MelinoeIdle upon stopping, with post-stop stationary drift strictly equal to 0 px.",
    invContextTitle: "Clean SeatContext Isolation",
    invContextDesc: "Coroutine hero-swapping unwinds completely with seatContext leak = 0 and cross-seat foreignWrite = 0.",
    invSaveTitle: "Retail Save Isolation",
    invSaveDesc: "User's real Saved Games\\Hades II directory passes full SHA-256 verification (13/13 files, 0 bytes modified) before and after every run.",
    basisTaxTag: "D125 · ACTION TAXONOMY & HUMAN-LEGIBLE COHERENCE",
    basisTaxTitle: "Three-Class Action Partition (A / B / R) & Five-Dimensional Coherence",
    basisTaxIntro: "Every runtime action and CLI command is declaratively classified into one of three disjoint tiers so human-visible gameplay footage never mixes in silent test scaffolding:",
    dimLabel: "5-Dim Coherence:",
    dim1: "1. Animation (MelinoeRun / Idle)",
    dim2: "2. Physics Velocity (60 Hz localPad)",
    dim3: "3. VFX / SFX (3-Stage TeleportAction)",
    dim4: "4. Facing (160° Cone & ±20° Jitter)",
    dim5: "5. Input Lock (seatInputBlock)",
    taxABadge: "Class A · Basis",
    taxATitle: "Human-Legible Whitelist (Canonical Basis A)",
    taxARule: "100% coherent across all five dimensions: Animation, Physics Velocity, VFX/SFX, Facing, and Input Lock.",
    taxAWhy: "Teleports always run 3-stage TeleportAction (depart VFX/SFX → relocate → arrive VFX) so humans recognize intentional travel rather than a snap bug; takeover walks lock player input and drive 60 Hz localPad real-velocity running along the 160° forward cone with Lyapunov monotonic contraction.",
    taxBBadge: "Class B · Staging",
    taxBTitle: "Off-Camera Staging & Debug Primitives",
    taxBRule: "Silent overlap setup, reset, god, kill-all, stage-gather — strictly isolated outside recorded gameplay frames.",
    taxBWhy: "Tagged staging_only in legible_actions.lua so test scripts construct exact reproducible room preconditions off-camera without ever leaking silent displacements into visible player motion.",
    taxRBadge: "Class R · Read-Only",
    taxRTitle: "Zero-Side-Effect Diagnostic Primitives",
    taxRRule: "seatnav invariant, seatnav status, seatnav actions, status.txt — pure observation with an empty write set.",
    taxRWhy: "Safe to query at any cadence between or during atomic actions to audit assertInvariant(I), cache hit rates, and dual-end telemetry without perturbing physics, locks, or gameplay state.",
    caseTag: "D125 v2 → v3 · REAL ATOM-ISOLATION CASE STUDY",
    caseTitle: "Isolating One Atom (\"Takeover + Scatter\") Exposed 3 Hidden Root Causes",
    caseBody: "Splitting a chained multi-action video back to the single canonical atom \"Takeover + Scatter\" immediately surfaced and eliminated three deep engine-boundary defects that had previously blurred together:",
    casePt1: "g.Move() reverse obstacle detour (+70 px): stock pathfinding pushed Guest 2 backward during paused tracking → replaced with 60 Hz closed-loop localPad real-velocity tracking.",
    casePt2: "Stale cross-map InputBlock in Gate.start: engine AddInputBlock persisted across LoadMap and muted guest sticks → cleared via RemoveInputBlock({ All = true }) on room handoff.",
    casePt3: "Play:step virtual stick echo to authority: ReadLocalInput read back guest-injected localPad samples and echoed them upstream → muted during pausePadDriving plus a bounded settle grace window.",
    caseKpiErr: "Terminal dual-end error (Seat 1 / Seat 2)",
    caseKpiDrift: "Post-stop stationary drift (snap = 0)",
    schemaTag: "D126 · ZERO-MAGIC-NUMBER PARAMETER SCHEMA",
    schemaTitle: "36 Numeric Parameters Centralized in Config.SCHEMA with Zero-Drift Gate",
    schemaBody: "Zero scattered numeric literals: all 36 tunable parameters across nav_scatter, seat_nav, own_seat, and authority_obs are declaratively registered in src/config.lua Config.SCHEMA with explicit default / [min, max] / unit / meaning and automatic clamping, enforced by offline unit tests for zero drift against docs/design/parameters.md.",
    schemaThModule: "Subsystem",
    schemaThParams: "Representative Config.SCHEMA Entries",
    schemaThContract: "Bounds & Guard",
    schemaRow1Contract: "Clamped [min, max] + deg / px units",
    schemaRow2Contract: "Monotonic contraction & timeout bounds",
    schemaRow3Contract: "60 Hz localPad stability & grace clamp",
    schemaRow4Contract: "O(1) ring bound & bandwidth cap",
    schemaNote: "Single source of truth: src/config.lua (Config.SCHEMA, 36 parameters) ↔ docs/design/parameters.md, verified on every offline test run.",
  },
  "zh-CN": {
    pageTitle: "技术分享：基于计算图的最小同步｜Hades2Together",
    skip: "跳到主要内容",
    navHome: "下载页",
    navTheory: "最小同步理论",
    navExplorer: "计算图浏览器",
    navVisual: "纯可见性子图",
    navAdapters: "机制化适配总账",
    navScatter: "散射优化与寻路",
    navBasis: "基础动作基",
    navMilestones: "全流程实机",
    back: "返回下载页",
    heroEyebrow: "技术分享 · 基于计算图的最小同步",
    heroTitle: "基于计算图的最小同步",
    heroDesc: "将《哈迪斯 II》联机统一建模为同一个程序计算图上的最小同步问题：以 1/2/3 类读写集划分、带期限最小费用流串流与运行时冲突图保障可串行化，并对 479 个原版脚本中的纯可见性汇节点（呈现原语）完成收集与抽象，直接交还原版引擎执行。",
    heroCtaExplorer: "进入交互式计算图浏览器",
    heroCtaScatter: "散射优化与 A* 实时仿真",
    heroCtaBasis: "基础动作基与零魔法数纪律",
    heroCtaVisual: "纯可见性子图（479 脚本）",
    heroCtaAdapters: "机制化窄接口适配总账",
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
    reachBody: "正确性只取决于状态可达性（本席个人、单图内可达 map:<Room>、全局世界）。动画、特效、镜头以及非锁操作战斗语音（ev2 speech）归属纯可见性汇节点子图，无需阻塞同步点。",
    reachPt1: "图内可达状态（reach = map:Room）与处于另一张图的队友零冲突，支撑十字路口本地自由探索与换房（D068）。",
    reachPt2: "纯可见性汇节点禁止向共享玩法状态写出；serialcheck 会将任何此类越界自动捕获为 uncommitted_visible 违例。",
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
    vkOobDesc: "写入他席个人键、越出当前图可达范围，或对可交换世界键执行不可交换覆写，从而在运行时拦截跨席状态污染。",
    vkBarrierTitle: "漏屏障（missing_barrier）",
    vkBarrierDesc: "一席已提交效果键写后，另一席随后仍读到写前旧版本且未做读版本校验（D071）。",
    vkUncomTitle: "未提交可见（uncommitted_visible）",
    vkUncomDesc: "未收到 hubCommit 便读取已串流版本（D074），或纯可见性汇节点数据流入正确性写入（D073）。",
    explorerEyebrow: "模块 B · 真实计算图局部浏览器与全量检索",
    explorerTitle: "可交互「计算图节点与边」展示器",
    explorerIntro: "直接驱动真实导出的 graph.json（全图 954 节点 / 2,222 条边 / 11 条违例）。画布默认仅渲染清晰可读的局部子图并自动紧凑重排，避免全图毛球；切换到「全部节点 / 全部边」可检索全量 954 节点并一键以任意节点为中心展开 1-hop / 2-hop 局部图。",
    presetLabel: "精选局部子图：",
    presetMemfence: "战斗 mem_fence 跨席屏障",
    presetC1C3: "1 类本地 vs 3 类屏障对比",
    presetViolations: "可串行化违例局部链路",
    presetHub: "十字路口汇合与申请",
    searchPlaceholder: "搜索全部 954 节点与 2,222 边（节点名、共享键、文件）…",
    filterSeg: "单段子图",
    allSegments: "按当前局部预设",
    filterHop: "局部半径",
    hopPreset: "当前精选局部图",
    hop1: "以选中项为中心 1-hop",
    hop2: "以选中项为中心 2-hop",
    tabCanvas: "局部画布",
    tabNodes: "全部节点",
    tabEdges: "全部边",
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
    canvasHint: "拖拽平移 · 滚轮/双指缩放 · 点击节点/边检视详情 · 双击节点切入 1-hop 局部子图",
    loadMore: "加载更多",
    loadingGraph: "正在读取 graph.json…",
    failedGraph: "读取 graph.json 失败。",
    footer: "Hades2Together · 基于计算图的最小同步技术分享",
    sourceAction: "在 GitHub 查看源代码",
    colSync: "同步点（屏障）",
    colAction: "玩家行为",
    colState: "状态：表 + 键",
    fullScaleLabel: (tn, te, tv) => `全图实测规模：${tn.toLocaleString()} 节点 · ${te.toLocaleString()} 边 · ${tv} 违例`,
    localScaleLabel: (vn, ve) => `当前局部画布：${vn} 节点 · ${ve} 边`,
    focusPresetLabel: (name) => `当前局部预设：${name}`,
    focusNodeLabel: (hops, label) => `以「${label}」为中心 ${hops}-hop 局部图`,
    focusSegmentLabel: (seg) => `单段局部图：${seg}`,
    focusSearchLabel: (q) => `关键词局部图：“${q}”`,
    noticeDense: (n) => `当前局部画布包含 ${n} 个节点，建议点击任意节点切入 1-hop 局部聚焦以获得更佳可读性。`,
    btnFocusLocal: "查看局部",
    listNodesMeta: (shown, total, fullTotal) => `已显示 ${shown} / ${total} 个匹配节点（全图共 ${fullTotal}）— 点击「查看局部」在画布展开 1-hop 邻域`,
    listEdgesMeta: (shown, total, fullTotal) => `已显示 ${shown} / ${total} 条匹配边（全图共 ${fullTotal}）— 点击「查看局部」在画布展开 1-hop 邻域`,
    listViolMeta: (total) => `serialcheck 运行时共捕获 ${total} 条违例 — 点击「查看局部」在画布聚焦该违例链路`,
    overviewTitle: "局部子图总览",
    overviewTip: "画布自动对当前局部子图执行紧凑重排。点击任意节点或边查看详情，双击节点以它为中心展开 1-hop 邻域，或在「全部节点 / 全部边」检索全图 954 节点。",
    btnShowOnCanvas: "画布居中",
    btnFocus1Hop: "1-hop 局部图",
    btnFocus2Hop: "2-hop 局部图",
    btnReturnPreset: "回到精选局部图",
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
    cutTag: "最小同步切面的结构性防呆",
    cutTitle: "对齐纯可见性汇节点依赖边，从结构上避免四类问题",
    cutBody: "在最小同步切面上同时对齐纯可见性汇节点的状态读边（如进局对齐 CurrentHubRoom = nil 供原版 HUDLogic 读取）与事件触发边（如 CreateProjectileFromUnit、MapState.Reticles、StartRoomPresentation、PopOverheadText），并将执行直接交还原版引擎，可从结构上避免四类问题：① 避免手工拼装近似木偶导致的动画、Boss 红圈、旋转激光与爆裂特效缺失；② 避免跳过原版进局状态对齐导致的 HUD 与侧边栏隐身；③ 避免逐 Boss、逐内容硬编码维护成本；④ 借助汇节点无写回共享状态的出边，天然守恒零玩法与零存档副作用（D040）。",
    route1Badge: "切面方案 1 · 全图锁步",
    route1Title: "逐帧复制整张非确定性计算图",
    route1Body: "在每台客机复制整张计算图会受制于非确定性协程 wait(dt)、引擎 C++ 物理寻路与随机 AI 分支，数秒内即发生不可逆分叉。",
    route2Badge: "切面方案 2 · 手工近似代理",
    route2Title: "剪断原版可见性子图并手工重建木偶与界面",
    route2Body: "用人工 BlankObstacle 近似弹体、重写局部 UI 或跳过进场脚本会直接剪断原版下游可见性子图，带来 Boss 红圈/激光/爆裂缺失、脏状态导致界面隐身，以及逐 Boss 硬编码维护负担。",
    route3Badge: "切面方案 3 · H2T 统一最小切面（采用）",
    route3Title: "共享状态最小同步 + 纯可见性汇节点直交原版引擎",
    route3Body: "在同一张计算图上，只同步共享状态的最小集合及纯可见性汇节点的上游状态读边与标量触发边，再由客机原版引擎原生执行：HUDLogic.lua（D096）、无害原版 CreateProjectileFromUnit + ExpireProjectiles 与 MapState.Reticles（D097）、7 类大型过场（D095）、StartRoomPresentation 与横幅（D098）及 D099 presmirror 转发层。汇节点无写回共享状态的出边，从结构上保证 D040 零玩法与零存档副作用。",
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
    adaptersEyebrow: "模块 D · 零 Hack 工程宪法与机制化窄接口适配总账（D122）",
    adaptersTitle: "机制化窄接口适配文档与发行版演进账本",
    adaptersIntro: "Hades2Together 拒绝任何零散 Hack、单房间特判与逐演出手工白名单。所有因《哈迪斯 II》闭源引擎约束而必须存在的适配层，必须收束为成体系、正交的极窄接口，并显式文档化其不可替代的必要性与引入发行版。",
    adaptersRuleTag: "D122 · 开发铁律：不接受任何 Hack，只能治本",
    adaptersRuleTitle: "只做治本 · 成体系极窄接口 · 强制显式文档化必要性",
    adaptersRuleBody: "1) 严禁针对单个房间、Boss 或演出名打补丁，必须追到机制层与通用原语层一次性治本；2) 所有必要的底层适配必须集中在有限正交的窄接口体系中（src/hack/ 与 native/）；3) 每一条适配都必须写明为何无法绕开（例如《哈迪斯 II》闭源引擎源代码无法修改）以及是在哪个发行版引入的。",
    adaptersAllReleases: "全部发行版",
    adaptersCount: (shown, total) => `当前显示 ${shown} / ${total} 个机制化窄接口边界`,
    adaptersFailed: "读取 adapters.json 失败。",
    adaptersIntroduced: "引入版本",
    adaptersEvolved: "后续演进",
    adaptersLayerLua: "Lua 窄接口边界（src/hack）",
    adaptersLayerNative: "C++20 原生桥接（d3d12.dll）",
    adaptersWhyLabel: "必要性说明（原版闭源约束）",
    adaptersInterfaceLabel: "极窄机制化接口",
    adaptersInvariantsLabel: "不变量与测试门禁",
    adaptersFilesLabel: "边界模块文件",
    scatterEyebrow: "模块 E · 任意人数/任意地形的散射二次优化与 A* 寻路（D123）",
    scatterTitle: "有界 Flood-Fill 带约束二次优化散射与 A* 避障寻路",
    scatterIntro: "用一套正交底层机制（SeatNav）彻底收口原有 5 处硬编码偏移补丁：基于引擎 IsLocationBlocked 实时提取锚点连通可行域与障碍距离场，借鉴四面体网格划分的带约束二次优化求解任意 N 人编队平衡点，再经 8 邻域 A* 寻路、LOS 拉直与动态角色避障完成真实走位。",
    scatterMotivTag: "D122 / D123 · 从硬编码偏移到通用机制",
    scatterMotivTitle: "为何传统固定圆环与硬编码偏移瞬移会在真实房间结构性翻车",
    scatterMotivBody: "围绕锚点叠加固定圆环或固定偏移在复杂地形下存在根本缺陷：贴墙或门框处直接嵌墙卡死；遇到单格薄墙隔断时会隔空落入对面“虽可通行却与锚点不连通”的隔室（单点 IsLocationBlocked 根本查不出来）；写死席位数无法适配任意人数 N；剧情接管走位若粗暴放大 SuccessDistance 则极易原地顶牛死锁。",
    scatterMathTag: "计算几何与网格划分脉络 · 带约束二次优化建模",
    scatterMathTitle: "借鉴四面体网格划分的变分二次优化，求解任意 N 人地形自适应平衡",
    scatterMathIntro: "我们拒绝按房间或人数写特判几何模板，而是将多人散射建模为有界连通域上的变分二次能量平衡问题，直接沿袭三条经典计算几何与网格划分思想：",
    lit1Title: "有界域受限质心 Voronoi 剖分（Constrained CVT）",
    lit1Desc: "在有界域 Ω 内最小化加权 Voronoi 二次能量，使生成点在任意不规则边界内自适应均匀分布，天然避免边缘扎堆。",
    lit2Title: "变分四面体网格划分 / 最优 Delaunay 三角剖分（ODT）",
    lit2Desc: "将变分二次能量迭代松弛与严格的边界流形投影结合，使顶点平滑收敛且永不越出合法几何域。",
    lit3Title: "气泡网格与积极集 QP 顶点平滑（Bubble Mesh / Active-Set QP）",
    lit3Desc: "把两两最小间距与防穿墙余量约束转化为积极集局部二次惩罚势能，迭代收敛至多体力学平衡。",
    mathSubjectTo: "满足硬约束",
    mathHardNote: "（严格限制在与锚点 x₀ 连通的 Flood-Fill 可行域 Ω_walk 内，彻底杜绝跨薄墙落点）",
    termATitle: "锚点吸引项",
    termADesc: "将编队紧凑凝聚在目标锚点 x₀（门洞、传送阵、NPC 或 Boss 触发点）附近，防止过度发散。",
    termMTitle: "当前站位惯性项",
    termMDesc: "轻微牵引各席靠近上一时刻站位，使锚点移动时队形平滑跟随，避免角色间路线交叉打架。",
    termSTitle: "两两防重叠二次惩罚",
    termSTDesc: "间距低于 d_min 时激活气泡网格二次斥力，无需写死人数即可保证任意 N 席舒展不重叠。",
    termBTitle: "障碍距离场余量项",
    termBDesc: "沿多源 BFS 障碍距离场梯度 ∇d_obs 将角色温和推离墙体与立柱，保证充足视觉与走位余量。",
    termHTitle: "连通可行域硬投影",
    termHDesc: "每轮松弛后严格投影回 Flood-Fill 连通域 Ω_walk(x₀)，从数学结构上保证 0 嵌墙、0 跨薄墙。",
    stage1Badge: "阶段 1 · 拓扑可行域",
    stage1Title: "有界 Flood-Fill 连通可行域 + 多源 BFS 障碍距离场 SDF",
    stage1Rule: "仅在局部网格调用引擎 IsLocationBlocked，O(|V|) 提取锚点连通域 Ω_walk(x₀) 与精确障碍距离 d_obs。",
    stage1Why: "4 邻域 Flood-Fill 严格封锁在与锚点连通的一侧，无需导出原版导航网格即可彻底消灭跨薄墙落点，天然适配任意房间拓扑。",
    stage2Badge: "阶段 2 · 二次优化求解",
    stage2Title: "任意人数 N 的投影高斯-赛德尔 / 积极集 QP 求解器",
    stage2Rule: "确定性交替松弛四项二次能量，每步对每个席位施加可行域硬投影 Π_Ω。",
    stage2Why: "原生支持 N = 2, 3, 4, 6, 8, 12 等任意人数；窄走廊内自动优雅退化为错位纵队；纯 Lua 确定性亚毫秒级收敛。",
    stage3Badge: "阶段 3 · 路径与避障",
    stage3Title: "8 邻域 A*（禁斜穿角点）+ LOS 拉直 + 动态角色避障",
    stage3Rule: "八方向 A* 强制双正交邻格可通以禁斜穿角点；超覆盖射线 LOS 拉直锯齿网格路径。",
    stage3Why: "结合实时角色间动态避障转向，使出生散开、重叠解除与剧情接管走位全部沿真实可通行路径丝滑到达。",
    budgetTag: "<100 格规模 · 1–2ms 实时预算",
    budgetTitle: "小矩阵/活跃集全驻留 CPU L1 Cache，纯 Lua 稳守 1–2ms 预算",
    budgetBody: "在 60 FPS（16.67 ms/帧）的原版单线程 Lua 中严禁全图扫描或大矩阵求解。我们将局部网格硬控为 cellSize = 64px、maxRadius = 320px（半径 5 格），圆内有效连通格上限仅为 π·5² ≤ 80 格（严格 <100 格）。",
    budgetPt1: "整个活跃集与 ≤ 80 格连通域完全驻留 CPU L1 Cache，纯 Lua 二次优化求解远低于 1ms，零外部原生求解器依赖。",
    budgetPt2: "冷启动全链路（Flood-Fill + SDF + 投影 QP + 8 邻域 A* + LOS）与房间总面积彻底解耦，稳稳落在 1–2ms 实时预算内。",
    budgetPt3: "下方交互仿真遥测条已接入真实 4 阶段计时（Flood-Fill / SDF / QP / A* / Total ms），可直观观察每一步耗时。",
    cacheTag: "三级缓存体系 · 按 MapLoads 自动失效防泄漏",
    cacheTitle: "L1 / L2 / L3 分级缓存把热命中压至微秒级（<0.01ms）",
    cacheBody: "针对引擎跨 FFI 点查询（IsLocationBlocked）以及出生点、出口门、高频拉人等重复锚点，SeatNav 构筑三级缓存并按切房 MapLoads++ 自动失效，彻底杜绝跨房泄漏：",
    cacheL1Title: "L1：房间静态格点 IsLocationBlocked 缓存",
    cacheL1Desc: "在当前房间生命周期内缓存每个格点的 IsLocationBlocked(x, y) 结果，彻底消除重复跨 FFI 引擎点查询。",
    cacheL2Title: "L2：局部连通域与 SDF LRU 缓存",
    cacheL2Desc: "按锚点格索引缓存有界 Flood-Fill 连通域 Ω_walk 与障碍 SDF；同锚点改人数或复访门洞直接触发 L2 Domain HIT（阶段 1 ~0ms）。",
    cacheL3Title: "L3：散射终点解 LRU 缓存（热命中 <0.01ms）",
    cacheL3Desc: "按 (锚点, N) 缓存收敛后的 QP 终点站位与 A* 路径；重复出生点/出口门/高频拉人触发 L3 Solution HIT 压至微秒级（<0.01ms），切房 MapLoads++ 自动清零。",
    simTag: "浏览器内实时交互仿真 · 算法与 LUA D123 核心同构",
    simTitle: "Flood-Fill 二次优化散射与 A* 寻路实时沙盒",
    simPresetLabel: "对抗地形预设：",
    simSeatsLabel: "任意人数 N：",
    simToolLabel: "画布交互：",
    simLayersLabel: "叠加图层：",
    simCacheLabel: "三级缓存实时状态：",
    telCells: "连通可行格 |Ω_walk| (<100格)",
    telSolve: "分阶段耗时（Flood / SDF / QP / A*）",
    telDist: "两两最小间距 d_min",
    telWall: "最差离墙余量",
    telErrors: "跨墙 / 阻挡错误对比",
    scLgWall: "墙体障碍",
    scLgRoad: "可行走路面 (Ω_walk)",
    scLgAnchor: "锚点 x₀",
    scLgSeat: "D123 最优站位",
    scLgLegacy: "传统环跨墙 / 嵌墙错点",
    scLgUnreach: "不可达隔室地面",
    scatterEvolveBadge: "v0.1.1+ 演进（D125）",
    scatterEvolveText: "后续演进中引入可调 160° 前向扇角（scatterConeDeg = 160，避开背后方向）、±20° 旋转不变最终朝向随机化（scatterHeadingJitterDeg = 20），以及 Lyapunov 单调收缩末段进近（v · û ≥ 0.65），实现边走边自然转正且零兜圈折返。",
    basisEyebrow: "模块 F · 基础动作基、不变量封闭与零魔法数纪律（D125 / D126）",
    basisTitle: "基础动作基、Hoare 不变量封闭与零魔法数参数体系",
    basisIntro: "将玩家可见操作与测试 CLI 收束为正交的基础动作基 A，令每个原子动作独立满足 Hoare 不变量封闭 {I} a {I}，并辅以 6 项机器自检门禁与全仓零魔法数 Config.SCHEMA，彻底消除多动作串联时的 O(m^k) 组合爆炸。",
    basisProbTag: "核心问题 · 如何避免 O(m^k) 组合爆炸？",
    basisProbTitle: "为何传统联机模组与测试脚本“多动作一串联就炸”？",
    basisProbBody: "传统联机模组与长链路测试脚本极易陷入 O(m^k) 组合爆炸陷阱：单个脚本看似正常，一旦把多个动作串联起来就会突然出现莫名其妙的漂移、卡锁或瞬移，连人工逐帧看视频都分不清究竟哪一层坏了。根因在于某个动作悄悄破坏了全局状态不变量 I（例如切图后残留引擎 InputBlock、暂停代走把虚拟摇杆回传给权威、或把无特效布景瞬移混进可见走位），污染了后续所有动作的前置状态。",
    basisMathTag: "数学表征 · HOARE 不变量封闭定理",
    basisMathTitle: "以不变量封闭将验证与排错复杂度从 O(m^k) 坍缩为 O(m)",
    basisComplexityTag: "复杂度坍缩",
    basisTheoremNote: "只要动作基 A 中的每个原子动作都保持全局不变量 I，任意长度的串行组合按数学归纳法必然合法——验证与排错从指数级序列穷举坍缩为线性逐原子门禁。",
    basisMathCorollary: "工程推论：将玩家可见动作与测试 CLI 收束为少量正交原子动作组成的基础动作基（Canonical Action Basis A，基数 m）。只要每个原子动作 a ∈ A 单独满足 {I} a {I}——在洁净不变量下启动并在结束前完整恢复 I——任意串行组合 a₁ ∘ a₂ ∘ … ∘ aₖ 必然合法；验证与排错复杂度从 O(m^k) 坍缩为 O(m)。",
    basisInvTag: "D126 · 全局状态不变量 I 的 6 项机器自检门禁",
    basisInvTitle: "assertInvariant(I)：每个原子动作后自动校验的 6 项硬性不变量",
    basisInvIntro: "由 CanonicalInvariant.check 落地实现（并经只读原语 seatnav invariant 暴露），用权威端与客机端的确定性遥测门禁取代主观肉眼猜测，任意一项失守即刻拦截：",
    invLocksTitle: "控制权与输入锁洁净",
    invLocksDesc: "seatInputBlock 归零（none），无残留 seatNav/对话/过场锁，且权威与客机双端 IsInputAllowed 状态跨图严格一致。",
    invPhasingTitle: "零残留临时穿人标记",
    invPhasingDesc: "所有退出路径 100% 清理临时防顶牛穿人 H2TSeatNav，同时完整保留倒地态正交标记 H2TInert 不被误删。",
    invSyncTitle: "双端有界同步",
    invSyncDesc: "终态双端误差严格有界（|local − auth| ≤ ε），角色朝向一致，且全程无失控瞬移（snap）。",
    invRestTitle: "静止态零漂移",
    invRestDesc: "停步后真实物理速度归零并自然进入 MelinoeIdle 待机，静止观测窗内漂移严格等于 0 px。",
    invContextTitle: "席位隔离洁净",
    invContextDesc: "协程级席位上下文切换 100% 对称回滚，seatContext leak = 0 且跨席写入 foreignWrite = 0。",
    invSaveTitle: "原版存档绝对隔离",
    invSaveDesc: "真实 Saved Games\\Hades II 目录在运行前后经全量 SHA-256 校验，13/13 文件零字节改动。",
    basisTaxTag: "D125 · 动作三分法与「人类可看懂」五维自洽原则",
    basisTaxTitle: "A / B / R 三类动作隔离分区与五维自洽标准",
    basisTaxIntro: "全仓运行时动作与测试 CLI 命令均在声明式注册表中严格划归三类互斥分区，彻底杜绝无特效布景脚本混入人类可见的实机操作流：",
    dimLabel: "五维自洽：",
    dim1: "1. 动画步态（MelinoeRun / Idle）",
    dim2: "2. 物理速度（60Hz localPad）",
    dim3: "3. 特效与音效（三段式 TeleportAction）",
    dim4: "4. 角色朝向（160° 扇区 ±20°）",
    dim5: "5. 输入锁同步（seatInputBlock）",
    taxABadge: "A 类 · 基础动作基",
    taxATitle: "人类可看懂白名单（基础动作基 A）",
    taxARule: "动画、物理速度、VFX/SFX、朝向、输入锁五维 100% 自洽。",
    taxAWhy: "例如：传送必走三段式 TeleportAction（消失特效/音效 → 坐标直落 → 现身特效），人类一眼认出是有意传送而非瞬移 Bug；接管走位必锁输入，以 60Hz localPad 真实物理速度跑动，配合 160° 前向扇区与 Lyapunov 单调收缩平滑到位。",
    taxBBadge: "B 类 · 离镜布景",
    taxBTitle: "仅限离镜布景与调试原语",
    taxBRule: "静默叠点、reset、god、kill-all、stage-gather — 严格隔离在录制镜头之外。",
    taxBWhy: "在 legible_actions.lua 中显式标为 staging_only，仅用于开拍前构造精确可复现的房间前态，绝不允许无特效静默位移混入可见玩家动作。",
    taxRBadge: "R 类 · 只读诊断",
    taxRTitle: "零副作用只读诊断原语",
    taxRRule: "seatnav invariant、seatnav status、seatnav actions、status.txt — 写集为空的纯观测接口。",
    taxRWhy: "可在任意原子动作之间高频调用以审计 assertInvariant(I)、缓存命中率与双端同步遥测，绝不干扰物理运动、输入锁或共享玩法状态。",
    caseTag: "D125 v2 → v3 · 真实原子隔离排错案例",
    caseTitle: "拆回单原子「仅接管 + Scatter」，瞬间揪出 3 个隐藏底层缺陷",
    caseBody: "把多动作串联视频拆回单个原子动作「仅接管 + Scatter」后，原本互相掩盖的 3 个引擎边界缺陷立刻暴露并被一次性根治：",
    casePt1: "g.Move() 反向绕障偏移（+70 px）：暂停代走期调用原版 Move 引发反向绕障 → 替换为 60Hz 闭环 localPad 真实物理速度跟踪。",
    casePt2: "Gate.start 跨图残留引擎 InputBlock：原版输入锁跨 LoadMap 持久残留导致客机摇杆失效 → 进房交接控制权前统一执行 RemoveInputBlock({ All = true }) 清理。",
    casePt3: "Play:step 虚拟摇杆回传权威：客机 ReadLocalInput 误读回自己注入的暂停代走摇杆并回传权威 → 暂停驱动期及短暂缓冲窗内静默上行。",
    caseKpiErr: "终态双端实测误差（席 1 / 席 2）",
    caseKpiDrift: "停稳后静止漂移（snap = 0）",
    schemaTag: "D126 · 零魔法数参数 SCHEMA 纪律",
    schemaTitle: "全仓 36 项数值参数集中声明于 Config.SCHEMA，单测锁死零漂移",
    schemaBody: "严禁可调阈值以散落魔法数藏在代码中：全仓 nav_scatter / seat_nav / own_seat / authority_obs 全部 36 项数值参数统一集中声明于 src/config.lua 的 Config.SCHEMA（显式给出 default / [min, max] / unit / meaning 并自动钳位），由离线单测强制校验与 docs/design/parameters.md 零漂移。",
    schemaThModule: "所属子系统",
    schemaThParams: "代表性 Config.SCHEMA 声明",
    schemaThContract: "范围钳位与单测门禁",
    schemaRow1Contract: "自动钳位 [min, max] + deg / px 单位",
    schemaRow2Contract: "单调收缩阈值与超时边界校验",
    schemaRow3Contract: "60Hz localPad 稳态死区与缓冲钳位",
    schemaRow4Contract: "O(1) 环形日志容量与串流预算上限",
    schemaNote: "单一真值源：src/config.lua（Config.SCHEMA 共 36 项参数）↔ docs/design/parameters.md，每次离线单测自动校验零漂移。",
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

let localCol = { sync: 130, action: 460, state: 910, hasSync: true, hasAction: true, hasState: true };
const ROW_H = 44;
const SEG_GAP = 48;
const STATE_H = 30;
const LIST_PAGE = 80;
const DENSE_THRESHOLD = 75;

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

let activePreset = "memfence";
let activeView = "canvas";
let focusCenter = null; // { type: "node"|"edge"|"violation", id: string } when user focuses a local neighborhood
let selected = null; // { type: "node"|"edge"|"violation", id: string }
let hoveredId = null;
let currentFocusDesc = { kind: "preset", value: "memfence" };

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
  if (adaptersData) {
    renderAdapters();
  }
  refreshScatterLanguage();
}

// ------------------------------------------------------------------ layout
function segOf(n) {
  return n.segment || "(unsegmented)";
}

function computeLocalLayout(nodesSet, edgesSet) {
  POS.clear();
  EDGE_PTS.clear();
  SEGBOX.clear();

  const localNodes = [...nodesSet].map((id) => N.get(id)).filter(Boolean);
  const localSyncs = localNodes.filter((n) => n.kind === "sync");
  const localActs = localNodes.filter((n) => n.kind === "action");
  const localStates = localNodes.filter((n) => n.kind === "state");

  const hasSync = localSyncs.length > 0;
  const hasAction = localActs.length > 0;
  const hasState = localStates.length > 0;

  // Dynamic compact horizontal columns (no dead empty left column when no sync nodes!)
  const syncX = 115;
  const actionX = hasSync ? 425 : 225;
  const stateX = hasAction ? actionX + 380 : (hasSync ? 410 : 120);
  localCol = { sync: syncX, action: actionX, state: stateX, hasSync, hasAction, hasState };

  // 1. Actions grouped compactly by present segments
  const presentSegs = [];
  const seenSeg = new Set();
  for (const s of SEGS) {
    if (localActs.some((n) => segOf(n) === s.id)) {
      presentSegs.push(s);
      seenSeg.add(s.id);
    }
  }
  for (const n of localActs) {
    const sid = segOf(n);
    if (!seenSeg.has(sid)) {
      presentSegs.push({ id: sid, label: sid });
      seenSeg.add(sid);
    }
  }

  let y = 78;
  for (const s of presentSegs) {
    const mine = localActs.filter((n) => segOf(n) === s.id);
    mine.sort((a, b) => a.class - b.class || String(a.label).localeCompare(String(b.label)));
    const top = y - 28;
    y += 12;
    for (const n of mine) {
      POS.set(n.id, { x: actionX, y });
      y += ROW_H;
    }
    SEGBOX.set(s.id, { top, bottom: y - ROW_H / 2 + 16 });
    y += SEG_GAP;
  }
  const actsBottom = localActs.length ? y - SEG_GAP : 78;

  // Helper: local barycenter relative to currently laid-out actions
  const localBary = (n) => {
    const ys = [];
    for (const e of [...(OUT.get(n.id) || []), ...(IN.get(n.id) || [])]) {
      if (!edgesSet.has(e.id)) continue;
      const other = e.from === n.id ? e.to : e.from;
      const p = POS.get(other);
      if (p && p.x === actionX) ys.push(p.y);
    }
    return ys.length ? ys.reduce((a, b) => a + b, 0) / ys.length : 0;
  };

  // 2. States sorted by partition & local barycenter
  const partOrder = (n) => {
    if (n.partition === "personal") return 0;
    if (n.partition === "derived") return 1;
    if (n.partition === "world") return n.merge === "exclusive" ? 3 : 2;
    return 4;
  };
  localStates.sort((a, b) => partOrder(a) - partOrder(b) || localBary(a) - localBary(b) || nodeTitle(a).localeCompare(nodeTitle(b)));
  let sy = 78;
  let prevOrd = null;
  for (const n of localStates) {
    const ord = partOrder(n);
    if (prevOrd !== null && ord !== prevOrd) sy += 20;
    POS.set(n.id, { x: stateX, y: sy });
    sy += STATE_H;
    prevOrd = ord;
  }
  const statesBottom = localStates.length ? sy : 78;

  // Vertically center the shorter of Actions vs States columns so the local subgraph looks balanced!
  const targetH = Math.max(actsBottom, statesBottom);
  if (localActs.length && actsBottom < targetH - 40) {
    const shift = Math.round((targetH - actsBottom) / 2);
    for (const n of localActs) {
      POS.get(n.id).y += shift;
    }
    for (const box of SEGBOX.values()) {
      box.top += shift;
      box.bottom += shift;
    }
  } else if (localStates.length && statesBottom < targetH - 40) {
    const shift = Math.round((targetH - statesBottom) / 2);
    for (const n of localStates) {
      POS.get(n.id).y += shift;
    }
  }

  // 3. Sync nodes aligned to local actions/segments
  const segIdx = new Map(presentSegs.map((s, i) => [s.id, i]));
  const syncItems = localSyncs.map((n) => {
    const segs = (n.segments || []).filter((s) => SEGBOX.has(s)).sort((a, b) => segIdx.get(a) - segIdx.get(b));
    let want = localBary(n) || 96;
    n._boundary = false;
    if (segs.length >= 2) {
      n._boundary = true;
      want = (SEGBOX.get(segs[0]).bottom + SEGBOX.get(segs[1]).top) / 2;
    } else if (segs.length === 1) {
      const box = SEGBOX.get(segs[0]);
      want = Math.min(Math.max(want, box.top + 26), box.bottom - 14);
    }
    return { n, want };
  }).sort((a, b) => a.want - b.want);

  let ly = 56;
  for (const { n, want } of syncItems) {
    const yy = Math.max(want, ly + 46);
    POS.set(n.id, { x: syncX, y: yy });
    ly = yy;
  }

  // 4. Cubic Bezier paths for local edges
  for (const eid of edgesSet) {
    const e = E.get(eid);
    if (!e) continue;
    const a = POS.get(e.from);
    const b = POS.get(e.to);
    if (!a || !b) continue;
    if (e.kind === "conflict" || e.kind === "fence") {
      const dy = Math.abs(b.y - a.y);
      const bulge = Math.min((e.kind === "fence" ? 42 : 68) + dy * 0.28, 185);
      const x0 = actionX - 96;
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

  let minX = Infinity;
  let minY = 0;
  let maxX = -Infinity;
  let maxY = 260;
  for (const id of nodesSet) {
    const n = N.get(id);
    const p = POS.get(id);
    if (!n || !p) continue;
    const padL = n.kind === "action" ? 160 : (n.kind === "sync" ? 80 : 24);
    const padR = n.kind === "state" ? 230 : (n.kind === "action" ? 120 : 85);
    minX = Math.min(minX, p.x - padL);
    maxX = Math.max(maxX, p.x + padR);
    maxY = Math.max(maxY, p.y + 42);
  }
  if (!Number.isFinite(minX)) {
    worldBounds = { minX: 0, minY: 0, maxX: 900, maxY: 420 };
  } else {
    worldBounds = { minX: minX - 16, minY, maxX: maxX + 16, maxY: maxY + 32 };
  }
}

// ------------------------------------------------------------------ filtering & local presets
function getCheckedSet(containerId) {
  return new Set(
    [...document.querySelectorAll(`#${containerId} input:checked`)].map((inp) => inp.value),
  );
}

function collectHopNeighborhood(seedIds, maxHops, allowedEdgeKinds) {
  const visited = new Set(seedIds);
  let frontier = new Set(seedIds);
  for (let h = 0; h < maxHops; h += 1) {
    const next = new Set();
    for (const id of frontier) {
      for (const e of [...(OUT.get(id) || []), ...(IN.get(id) || [])]) {
        if (allowedEdgeKinds && !allowedEdgeKinds.has(e.kind)) continue;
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

function buildCuratedPresetSet(name) {
  const nodes = new Set();
  const edges = new Set();

  if (name === "memfence") {
    const mfActs = new Set(graph.nodes.filter((n) => n.kind === "action" && n.mem_fence).map((n) => n.id));
    for (const id of mfActs) nodes.add(id);
    const sharedStates = new Set();
    for (const e of graph.edges) {
      if (e.kind === "fence" && mfActs.has(e.from) && mfActs.has(e.to)) {
        edges.add(e.id);
        const stId = `state:${e.table}.${e.key}`;
        if (N.has(stId)) sharedStates.add(stId);
      }
    }
    for (const stId of sharedStates) nodes.add(stId);
    for (const e of graph.edges) {
      if (e.kind === "write" && mfActs.has(e.from) && sharedStates.has(e.to)) {
        edges.add(e.id);
      }
    }
  } else if (name === "c1vsc3") {
    const seeds = new Set([
      "action:Wallet.AddResource",
      "action:Wallet.SpendResource",
      "action:Combat.EnemyGetTarget",
      "action:Combat.MoveDash",
      "action:Combat.FireAttack",
      "action:Combat.DamageEnemy.Base",
      "action:Combat.ApplyBurn",
      "action:Combat.DamageWithOrigination",
      "sync:RoomEnd.F_Combat01",
    ].filter((id) => N.has(id)));
    for (const id of seeds) nodes.add(id);
    for (const e of graph.edges) {
      if ((seeds.has(e.from) && seeds.has(e.to)) || (e.kind === "write" && seeds.has(e.from)) || (e.kind === "barrier" && seeds.has(e.from))) {
        edges.add(e.id);
        nodes.add(e.from);
        nodes.add(e.to);
      }
    }
  } else if (name === "violations") {
    for (const v of VIOL) {
      for (const nid of v.nodes || []) if (N.has(nid)) nodes.add(nid);
      for (const eid of v.edges || []) {
        const e = E.get(eid);
        if (e) {
          edges.add(eid);
          nodes.add(e.from);
          nodes.add(e.to);
        }
      }
    }
    for (const e of graph.edges) {
      if (nodes.has(e.from) && nodes.has(e.to)) edges.add(e.id);
    }
  } else if (name === "hub") {
    const seeds = new Set([
      "sync:hub-h35/HubMerge#3",
      "sync:hub-h35/RoomEnd:Hub_PreRun",
      "action:Wallet.SpendResource",
      "action:hub-h5/UseGardenPlot@s1",
      "action:hub-h5/UseGardenPlot@s2",
      "action:hub-h5/HubClaim.judge:harvest@s1",
      "action:hub-h5/HubClaim.judge:harvest@s2",
      "action:hub-h35/Uplink.send@s1",
    ].filter((id) => N.has(id)));
    for (const id of seeds) nodes.add(id);
    for (const e of graph.edges) {
      if ((seeds.has(e.from) && seeds.has(e.to))
          || (e.kind === "write" && seeds.has(e.from))
          || (e.kind === "barrier" && seeds.has(e.from))
          || (e.kind === "read" && (e.to.includes("HubClaim.judge") || e.to.includes("UseGardenPlot@s2")) && seeds.has(e.to))) {
        edges.add(e.id);
        nodes.add(e.from);
        nodes.add(e.to);
      }
    }
  }
  return { nodes, edges };
}

function seedsForItem(item) {
  const seeds = new Set();
  if (!item) return seeds;
  if (item.type === "node" && N.has(item.id)) seeds.add(item.id);
  else if (item.type === "edge") {
    const e = E.get(item.id);
    if (e) {
      seeds.add(e.from);
      seeds.add(e.to);
    }
  } else if (item.type === "violation") {
    const v = VIOL.find((x) => x.id === item.id);
    if (v) {
      for (const nid of v.nodes || []) if (N.has(nid)) seeds.add(nid);
      for (const eid of v.edges || []) {
        const e = E.get(eid);
        if (e) {
          seeds.add(e.from);
          seeds.add(e.to);
        }
      }
    }
  }
  return seeds;
}

function computeFilteredSets({ autoFit = false } = {}) {
  const seg = $("filter-segment").value;
  const hop = $("filter-hop").value;
  const q = $("graph-search").value.trim().toLowerCase();
  const nodeKinds = getCheckedSet("node-filters");
  const edgeKinds = getCheckedSet("edge-filters");

  const allowNodeKind = (n) => {
    if (n.kind === "action") return nodeKinds.has(`c${n.class}`);
    if (n.kind === "state") return nodeKinds.has("state");
    if (n.kind === "sync") return nodeKinds.has("sync");
    return false;
  };

  const matchesQuery = (n) => {
    if (!q) return true;
    const hay = [n.id, n.name, n.label, n.table, n.key, n.where, n.desc, n.segment, n.source]
      .filter(Boolean)
      .join(" ")
      .toLowerCase();
    return hay.includes(q);
  };

  // A) Full-graph searchable lists (ALWAYS span all 954 nodes & 2,222 edges!)
  const listNodes = [];
  for (const n of graph.nodes) {
    if (!allowNodeKind(n)) continue;
    if (seg) {
      if (n.kind === "action" && segOf(n) !== seg) continue;
      if (n.kind === "sync" && !(n.segments || []).includes(seg)) continue;
    }
    if (!matchesQuery(n)) continue;
    listNodes.push(n);
  }
  const listNodeIdSet = new Set(listNodes.map((n) => n.id));
  const listEdges = [];
  for (const e of graph.edges) {
    if (!edgeKinds.has(e.kind)) continue;
    if (q) {
      const edgeHay = [e.id, e.desc, e.table, e.key, ...(e.states || [])].filter(Boolean).join(" ").toLowerCase();
      if (!listNodeIdSet.has(e.from) && !listNodeIdSet.has(e.to) && !edgeHay.includes(q)) continue;
    } else if (seg && !listNodeIdSet.has(e.from) && !listNodeIdSet.has(e.to)) {
      continue;
    }
    listEdges.push(e);
  }

  filteredNodeList = listNodes.sort((a, b) => {
    const ord = { sync: 0, action: 1, state: 2 };
    return ord[a.kind] - ord[b.kind] || (a.class || 0) - (b.class || 0) || nodeTitle(a).localeCompare(nodeTitle(b));
  });
  filteredEdgeList = listEdges.sort((a, b) => {
    const ord = { fence: 0, conflict: 1, barrier: 2, write: 3, read: 4 };
    return ord[a.kind] - ord[b.kind] || a.id.localeCompare(b.id);
  });

  // B) Local Canvas subgraph (NEVER renders 954-node hairball by default!)
  let candNodes = new Set();
  let candEdges = new Set();

  if (hop !== "preset" && (focusCenter || selected)) {
    const centerItem = focusCenter || selected;
    const seeds = seedsForItem(centerItem);
    const maxHops = hop === "2" ? 2 : 1;
    const raw = collectHopNeighborhood(seeds, maxHops, edgeKinds);
    for (const id of raw) {
      const n = N.get(id);
      if (n && (seeds.has(id) || allowNodeKind(n))) candNodes.add(id);
    }
    for (const e of graph.edges) {
      if (!edgeKinds.has(e.kind)) continue;
      if (candNodes.has(e.from) && candNodes.has(e.to)) candEdges.add(e.id);
    }
    const label = centerItem.type === "node"
      ? nodeTitle(N.get(centerItem.id))
      : centerItem.type === "edge"
        ? (copy[language].edgeLabels[E.get(centerItem.id)?.kind] || centerItem.id)
        : centerItem.id;
    currentFocusDesc = { kind: "node", hops: maxHops, value: label };
  } else if (q) {
    // Search-driven local subgraph (cap gracefully to keep canvas clean)
    const matched = filteredNodeList.slice(0, 48);
    for (const n of matched) candNodes.add(n.id);
    for (const e of graph.edges) {
      if (!edgeKinds.has(e.kind)) continue;
      if (candNodes.has(e.from) && candNodes.has(e.to)) candEdges.add(e.id);
    }
    currentFocusDesc = { kind: "search", value: q };
  } else if (seg) {
    // Single-segment local subgraph
    const segActs = new Set();
    for (const n of graph.nodes) {
      if (n.kind === "action" && segOf(n) === seg && allowNodeKind(n)) {
        segActs.add(n.id);
        candNodes.add(n.id);
      }
      if (n.kind === "sync" && (n.segments || []).includes(seg) && allowNodeKind(n)) {
        candNodes.add(n.id);
      }
    }
    for (const e of graph.edges) {
      if (!edgeKinds.has(e.kind)) continue;
      if (e.kind === "conflict" || e.kind === "fence") {
        if (segActs.has(e.from) && segActs.has(e.to)) candEdges.add(e.id);
      } else if (e.kind === "barrier" && candNodes.has(e.from) && segActs.has(e.to)) {
        candEdges.add(e.id);
      } else if (e.kind === "write" && segActs.has(e.from) && allowNodeKind(N.get(e.to))) {
        candEdges.add(e.id);
        candNodes.add(e.to);
      } else if (e.kind === "read" && segActs.has(e.to) && allowNodeKind(N.get(e.from)) && candNodes.size < 65) {
        candEdges.add(e.id);
        candNodes.add(e.from);
      }
    }
    const segObj = SEGS.find((s) => s.id === seg);
    currentFocusDesc = { kind: "segment", value: segObj?.label || seg };
  } else {
    // Curated local preset (memfence / c1vsc3 / violations / hub)
    const preset = buildCuratedPresetSet(activePreset);
    for (const id of preset.nodes) {
      const n = N.get(id);
      if (n && allowNodeKind(n)) candNodes.add(id);
    }
    for (const eid of preset.edges) {
      const e = E.get(eid);
      if (e && edgeKinds.has(e.kind) && candNodes.has(e.from) && candNodes.has(e.to)) {
        candEdges.add(eid);
      }
    }
    currentFocusDesc = { kind: "preset", value: activePreset };
  }

  visibleNodes = candNodes;
  visibleEdges = candEdges;
  computeLocalLayout(visibleNodes, visibleEdges);

  nodesLimit = LIST_PAGE;
  edgesLimit = LIST_PAGE;
  updateStatus();
  renderLists();
  if (autoFit) fitVisible();
  else requestDraw();
}

function updateStatus() {
  if (!graph) return;
  const strings = copy[language];
  const fullEl = $("graph-full-scale");
  const localEl = $("graph-local-scale");
  const focusEl = $("graph-focus-label");
  if (fullEl) fullEl.textContent = strings.fullScaleLabel(graph.nodes.length, graph.edges.length, VIOL.length);
  if (localEl) localEl.textContent = strings.localScaleLabel(visibleNodes.size, visibleEdges.size);
  if (focusEl) {
    if (currentFocusDesc.kind === "preset") {
      const pNames = {
        memfence: strings.presetMemfence,
        c1vsc3: strings.presetC1C3,
        violations: strings.presetViolations,
        hub: strings.presetHub,
      };
      focusEl.textContent = strings.focusPresetLabel(pNames[currentFocusDesc.value] || currentFocusDesc.value);
    } else if (currentFocusDesc.kind === "node") {
      focusEl.textContent = strings.focusNodeLabel(currentFocusDesc.hops, trunc(currentFocusDesc.value, 32));
    } else if (currentFocusDesc.kind === "segment") {
      focusEl.textContent = strings.focusSegmentLabel(currentFocusDesc.value);
    } else if (currentFocusDesc.kind === "search") {
      focusEl.textContent = strings.focusSearchLabel(currentFocusDesc.value);
    }
  }

  const notice = $("canvas-notice");
  if (notice) {
    const dense = visibleNodes.size > DENSE_THRESHOLD;
    notice.hidden = !dense;
    if (dense) $("canvas-notice-text").textContent = strings.noticeDense(visibleNodes.size);
  }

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
  fitBounds(worldBounds, 34);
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

  // Column headings (only for columns present in this local subgraph)
  ctx.font = "600 13px system-ui, 'Microsoft YaHei', sans-serif";
  ctx.fillStyle = "#8ea095";
  ctx.textAlign = "center";
  if (localCol.hasSync) ctx.fillText(t("colSync"), localCol.sync, 26);
  if (localCol.hasAction) ctx.fillText(t("colAction"), localCol.action, 26);
  ctx.textAlign = "left";
  if (localCol.hasState) ctx.fillText(t("colState"), localCol.state - 10, 26);

  // Segment frames
  for (const [sid, box] of SEGBOX.entries()) {
    const segObj = SEGS.find((s) => s.id === sid);
    drawRoundedRect(localCol.action - 110, box.top, 220, box.bottom - box.top, 10);
    ctx.fillStyle = COLORS.segFill;
    ctx.fill();
    ctx.lineWidth = 1.2;
    ctx.strokeStyle = COLORS.segStroke;
    ctx.stroke();

    ctx.fillStyle = "#b8c7bc";
    ctx.font = "600 12px system-ui, 'Microsoft YaHei', sans-serif";
    ctx.textAlign = "left";
    ctx.fillText(trunc(segObj?.label || sid, 18), localCol.action - 100, box.top + 16);
  }

  // Sync boundary dashed lines
  ctx.save();
  ctx.setLineDash([6, 4]);
  ctx.strokeStyle = "#e4bd8455";
  ctx.lineWidth = 1.2;
  for (const nid of visibleNodes) {
    const n = N.get(nid);
    if (n && n.kind === "sync" && n._boundary) {
      const p = POS.get(n.id);
      if (!p) continue;
      ctx.beginPath();
      ctx.moveTo(localCol.sync + 68, p.y);
      ctx.lineTo(localCol.action + 110, p.y);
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

      // Compact edge-type label pill for selected edges or sparse key dependency edges
      const showEdgeTag = isSel
        || (isViol && visibleEdges.size <= 35)
        || (isHi && visibleEdges.size <= 28 && (e.kind === "fence" || e.kind === "conflict" || e.kind === "barrier"));
      if (showEdgeTag) {
        const [x0, y0, x1, y1, x2, y2, x3, y3] = pts;
        const mx = 0.125 * x0 + 0.375 * x1 + 0.375 * x2 + 0.125 * x3;
        const my = 0.125 * y0 + 0.375 * y1 + 0.375 * y2 + 0.125 * y3;
        const tag = copy[language].edgeLabels[e.kind] || e.kind;
        ctx.font = "600 10px system-ui, 'Microsoft YaHei', sans-serif";
        const tw = ctx.measureText(tag).width + 10;
        ctx.setLineDash([]);
        ctx.globalAlpha = 0.92;
        drawRoundedRect(mx - tw / 2, my - 8, tw, 16, 4);
        ctx.fillStyle = "#0e1713";
        ctx.fill();
        ctx.lineWidth = 1;
        ctx.strokeStyle = isSel ? COLORS.sel : edgeColor(e);
        ctx.stroke();
        ctx.fillStyle = isSel ? COLORS.sel : COLORS.paper;
        ctx.textAlign = "center";
        ctx.textBaseline = "middle";
        ctx.fillText(tag, mx, my + 0.5);
      }
      ctx.restore();
    }
  };

  drawEdgePass(false);
  drawEdgePass(true);

  // Nodes
  const showAllLabels = cam.s >= 0.38 || visibleNodes.size <= 75;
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
function selectItem(type, id, { center = false, switchCanvas = false, focusHops = null } = {}) {
  selected = type && id ? { type, id } : null;
  if (switchCanvas) setView("canvas");

  if (focusHops) {
    focusCenter = selected;
    $("filter-hop").value = String(focusHops);
    $("filter-segment").value = "";
    $("graph-search").value = "";
    setAllChecks("node-filters", null);
    setAllChecks("edge-filters", null);
    for (const btn of document.querySelectorAll("[data-preset]")) {
      btn.setAttribute("aria-pressed", "false");
    }
    computeFilteredSets({ autoFit: true });
    renderInspector();
    return;
  }

  if ($("filter-hop").value !== "preset" && selected) {
    focusCenter = selected;
    computeFilteredSets({ autoFit: true });
    renderInspector();
    return;
  }

  updateStatus();
  renderLists();
  requestDraw();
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
  focusCenter = null;
  for (const btn of document.querySelectorAll("[data-preset]")) {
    btn.setAttribute("aria-pressed", String(btn.dataset.preset === name));
  }

  $("graph-search").value = "";
  $("filter-segment").value = "";
  $("filter-hop").value = "preset";
  setAllChecks("node-filters", null);
  setAllChecks("edge-filters", null);

  if (name === "memfence") {
    selected = N.has("action:Combat.DamageWithOrigination")
      ? { type: "node", id: "action:Combat.DamageWithOrigination" }
      : null;
  } else if (name === "c1vsc3") {
    selected = N.has("action:Combat.DamageEnemy.Base")
      ? { type: "node", id: "action:Combat.DamageEnemy.Base" }
      : null;
  } else if (name === "violations") {
    const cycleViol = VIOL.find((v) => v.kind === "cycle") || VIOL[0];
    selected = cycleViol ? { type: "violation", id: cycleViol.id } : null;
  } else if (name === "hub") {
    selected = N.has("sync:hub-h35/HubMerge#3")
      ? { type: "node", id: "sync:hub-h35/HubMerge#3" }
      : null;
  } else {
    selected = null;
  }

  computeFilteredSets({ autoFit: true });
  renderInspector();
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
    fitVisible();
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

  // Nodes list (searches ALL 954 nodes!)
  const nSlice = filteredNodeList.slice(0, nodesLimit);
  $("nodes-list-meta").textContent = strings.listNodesMeta(nSlice.length, filteredNodeList.length, graph.nodes.length);
  const nBox = $("nodes-list");
  nBox.replaceChildren();
  for (const n of nSlice) {
    const row = el("div", "", "list-row");
    if (selected?.type === "node" && selected.id === n.id) row.classList.add("selected");

    const main = el("div", "", "list-row-main");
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
    main.append(top);
    const subParts = [];
    if (n.segment) subParts.push(n.segment);
    if (n.where) subParts.push(n.where);
    if (n.desc) subParts.push(trunc(n.desc, 86));
    main.append(el("span", subParts.join(" · "), "list-row-sub"));

    const localBtn = el("button", strings.btnFocusLocal, "list-local-btn");
    localBtn.type = "button";
    localBtn.addEventListener("click", (ev) => {
      ev.stopPropagation();
      selectItem("node", n.id, { switchCanvas: true, focusHops: 1 });
    });

    row.addEventListener("click", () => selectItem("node", n.id));
    row.append(main, localBtn);
    nBox.append(row);
  }
  $("nodes-more").hidden = nSlice.length >= filteredNodeList.length;

  // Edges list (searches ALL 2,222 edges!)
  const eSlice = filteredEdgeList.slice(0, edgesLimit);
  $("edges-list-meta").textContent = strings.listEdgesMeta(eSlice.length, filteredEdgeList.length, graph.edges.length);
  const eBox = $("edges-list");
  eBox.replaceChildren();
  for (const e of eSlice) {
    const row = el("div", "", "list-row");
    if (selected?.type === "edge" && selected.id === e.id) row.classList.add("selected");

    const main = el("div", "", "list-row-main");
    const top = el("div", "", "list-row-top");
    top.append(makePill(strings.edgeLabels[e.kind] || e.kind, edgeColor(e)));
    if (VIOL_EDGES.has(e.id)) top.append(makePill("D076", COLORS.conflict));
    const fromN = N.get(e.from);
    const toN = N.get(e.to);
    top.append(el("span", `${nodeTitle(fromN)} → ${nodeTitle(toN)}`, "list-row-title"));
    main.append(top);
    const sub = e.table ? `${e.table}.${e.key} · ${trunc(e.desc, 80)}` : trunc(e.desc, 100);
    main.append(el("span", sub, "list-row-sub"));

    const localBtn = el("button", strings.btnFocusLocal, "list-local-btn");
    localBtn.type = "button";
    localBtn.addEventListener("click", (ev) => {
      ev.stopPropagation();
      selectItem("edge", e.id, { switchCanvas: true, focusHops: 1 });
    });

    row.addEventListener("click", () => selectItem("edge", e.id));
    row.append(main, localBtn);
    eBox.append(row);
  }
  $("edges-more").hidden = eSlice.length >= filteredEdgeList.length;

  // Violations list
  $("violations-list-meta").textContent = strings.listViolMeta(VIOL.length);
  const vBox = $("violations-list");
  vBox.replaceChildren();
  for (const v of VIOL) {
    const row = el("div", "", "list-row");
    if (selected?.type === "violation" && selected.id === v.id) row.classList.add("selected");

    const main = el("div", "", "list-row-main");
    const top = el("div", "", "list-row-top");
    top.append(makePill(strings.violLabels[v.kind] || v.kind, COLORS.conflict));
    top.append(el("span", v.id, "list-row-title"));
    main.append(top);
    main.append(el("span", trunc(v.desc, 120), "list-row-sub"));

    const localBtn = el("button", strings.btnFocusLocal, "list-local-btn");
    localBtn.type = "button";
    localBtn.addEventListener("click", (ev) => {
      ev.stopPropagation();
      selectItem("violation", v.id, { switchCanvas: true, focusHops: 1 });
    });

    row.addEventListener("click", () => selectItem("violation", v.id));
    row.append(main, localBtn);
    vBox.append(row);
  }
}

// ------------------------------------------------------------------ inspector
function makeLink(label, type, id, { center = true } = {}) {
  const btn = el("button", label, "ins-link");
  btn.type = "button";
  btn.addEventListener("click", () => {
    const visible = type === "node" ? visibleNodes.has(id) : type === "edge" ? visibleEdges.has(id) : true;
    selectItem(type, id, { center, focusHops: visible ? null : 1 });
  });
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

  const h1 = el("button", strings.btnFocus1Hop, "ins-btn");
  h1.type = "button";
  h1.addEventListener("click", () => {
    if (selected) selectItem(selected.type, selected.id, { switchCanvas: true, focusHops: 1 });
  });
  bar.append(h1);

  const h2 = el("button", strings.btnFocus2Hop, "ins-btn");
  h2.type = "button";
  h2.addEventListener("click", () => {
    if (selected) selectItem(selected.type, selected.id, { switchCanvas: true, focusHops: 2 });
  });
  bar.append(h2);

  if ($("filter-hop").value !== "preset") {
    const back = el("button", strings.btnReturnPreset, "ins-btn");
    back.type = "button";
    back.addEventListener("click", () => applyPreset(activePreset));
    bar.append(back);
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

  canvas.addEventListener("dblclick", (ev) => {
    if (!graph) return;
    const rect = canvas.getBoundingClientRect();
    const { x, y } = screenToWorld(ev.clientX - rect.left, ev.clientY - rect.top);
    const nid = hitTestNode(x, y);
    if (nid) selectItem("node", nid, { focusHops: 1 });
  });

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

// ------------------------------------------------------------------ Module D: Narrow Adapters (D122)

let adaptersData = null;
let adaptersReleaseFilter = "all";

function renderAdapters() {
  if (!adaptersData) return;
  const strings = copy[language];
  const relBar = $("adapters-rel-bar");
  const grid = $("adapters-grid");
  const countEl = $("adapters-count");
  if (!relBar || !grid) return;

  const list = adaptersData.adapters || [];
  const releases = adaptersData.releases || [];

  relBar.replaceChildren();
  const mkPill = (value, label) => {
    const btn = el("button", label, "vp-pill");
    btn.type = "button";
    btn.setAttribute("aria-pressed", String(adaptersReleaseFilter === value));
    btn.addEventListener("click", () => {
      adaptersReleaseFilter = value;
      renderAdapters();
    });
    return btn;
  };
  relBar.append(mkPill("all", `${strings.adaptersAllReleases} (${list.length})`));
  for (const rel of releases) {
    const n = list.filter(
      (a) => a.introducedIn === rel || (a.evolvedIn || []).includes(rel),
    ).length;
    relBar.append(mkPill(rel, `${rel} (${n})`));
  }

  const filtered =
    adaptersReleaseFilter === "all"
      ? list
      : list.filter(
          (a) =>
            a.introducedIn === adaptersReleaseFilter ||
            (a.evolvedIn || []).includes(adaptersReleaseFilter),
        );

  if (countEl) {
    countEl.textContent = strings.adaptersCount(filtered.length, list.length);
  }

  grid.replaceChildren();
  for (const a of filtered) {
    const card = el("article", "", "detail-card adapter-card");
    const head = el("div", "", "adapter-head");
    const badges = el("div", "", "adapter-badges");
    badges.append(
      el("span", `${strings.adaptersIntroduced}: ${a.introducedIn}`, "adapter-ver-badge"),
    );
    if (Array.isArray(a.evolvedIn) && a.evolvedIn.length) {
      badges.append(
        el(
          "span",
          `${strings.adaptersEvolved}: ${a.evolvedIn.join(" · ")}`,
          "adapter-evolve-badge",
        ),
      );
    }
    badges.append(
      el(
        "span",
        a.layer === "native" ? strings.adaptersLayerNative : strings.adaptersLayerLua,
        `adapter-layer-badge layer-${a.layer}`,
      ),
    );
    if (a.decisions) {
      badges.append(el("span", a.decisions, "adapter-dec-badge"));
    }
    head.append(badges);
    card.append(head);

    card.append(el("h3", a.name?.[language] || a.name?.en || a.id));

    const dl = el("dl", "", "adapter-dl");
    const addRow = (dtText, ddText, cls) => {
      const wrap = el("div", "", cls || "");
      wrap.append(el("dt", dtText), el("dd", ddText));
      dl.append(wrap);
    };
    addRow(
      strings.adaptersWhyLabel,
      a.whyUnavoidable?.[language] || a.whyUnavoidable?.en || "",
      "adapter-row-why",
    );
    addRow(
      strings.adaptersInterfaceLabel,
      a.narrowInterface?.[language] || a.narrowInterface?.en || "",
    );
    addRow(
      strings.adaptersInvariantsLabel,
      a.invariants?.[language] || a.invariants?.en || "",
    );
    if (Array.isArray(a.files) && a.files.length) {
      const wrap = el("div", "", "adapter-row-files");
      wrap.append(el("dt", strings.adaptersFilesLabel));
      const dd = el("dd");
      for (const f of a.files) {
        dd.append(el("code", f, "adapter-file-pill"));
      }
      wrap.append(dd);
      dl.append(wrap);
    }
    card.append(dl);
    grid.append(card);
  }
}

async function loadAdapters() {
  try {
    const res = await fetch(new URL("./adapters.json?v=v012-1", import.meta.url), {
      signal: AbortSignal.timeout(15000),
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const data = await res.json();
    if (!Array.isArray(data.adapters)) throw new Error("Invalid adapters.json");
    adaptersData = data;
    renderAdapters();
  } catch (err) {
    const countEl = $("adapters-count");
    if (countEl) countEl.textContent = `${t("adaptersFailed")} (${err.message || err})`;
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

  $("graph-search").addEventListener("input", () => computeFilteredSets({ autoFit: true }));
  $("filter-segment").addEventListener("change", () => {
    focusCenter = null;
    $("filter-hop").value = "preset";
    for (const btn of document.querySelectorAll("[data-preset]")) {
      btn.setAttribute("aria-pressed", String(!$("filter-segment").value && btn.dataset.preset === activePreset));
    }
    computeFilteredSets({ autoFit: true });
  });
  $("filter-hop").addEventListener("change", () => {
    if ($("filter-hop").value !== "preset" && !focusCenter && !selected) {
      const firstAct = [...visibleNodes].find((id) => N.get(id)?.kind === "action");
      if (firstAct) selected = { type: "node", id: firstAct };
    }
    if ($("filter-hop").value === "preset") focusCenter = null;
    else focusCenter = selected;
    computeFilteredSets({ autoFit: true });
    renderInspector();
  });
  $("node-filters").addEventListener("change", () => computeFilteredSets({ autoFit: true }));
  $("edge-filters").addEventListener("change", () => computeFilteredSets({ autoFit: true }));
  $("btn-notice-focus").addEventListener("click", () => {
    const target = selected || (visibleNodes.size ? { type: "node", id: [...visibleNodes].find((id) => N.get(id)?.kind === "action") || [...visibleNodes][0] } : null);
    if (target) selectItem(target.type, target.id, { focusHops: 1 });
  });

  $("btn-zoom-in").addEventListener("click", () => zoomBy(1.25));
  $("btn-zoom-out").addEventListener("click", () => zoomBy(1 / 1.25));
  $("btn-fit").addEventListener("click", () => fitVisible());
  $("btn-center-sel").addEventListener("click", () => centerOnSelection());
  $("btn-clear-sel").addEventListener("click", () => {
    focusCenter = null;
    $("filter-hop").value = "preset";
    selected = null;
    computeFilteredSets({ autoFit: true });
    renderInspector();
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
  loadAdapters();
  initScatterDemo(() => language);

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
    $("graph-local-scale").textContent = `${t("failedGraph")} (${err.message || err})`;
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

  applyTranslations();
  applyPreset("memfence");
}

init();
