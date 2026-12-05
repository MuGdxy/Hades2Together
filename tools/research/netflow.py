"""Deadline-Constrained Min-Cost Flow model & scheduler benchmark for H2T hub_stream (D074 / D076).

Models continuous state streaming across 1-4 seats on the H2T sync compute graph
(entry / resume / merge / depart / claim / roomEnd) as a discrete-time (20 Hz)
Min-Cost Flow problem, and compares:
  1. FIFO baseline (current src/authority/hub_stream.lua round-robin / FIFO behavior)
  2. Offline Min-Cost Flow optimal lower bound (Successive Shortest Path: SPFA / Dijkstra)
  3. Online heuristic policy (EDF + priority/SRPT preemption + shared world encode cache
     + aggregate bandwidth urgency-fair quota)

Zero third-party dependencies (Python standard library only).

Usage:
    python tools/research/netflow.py --benchmark
    python tools/research/netflow.py --benchmark --seats 1 2 3 4 --markdown
    python tools/research/netflow.py --benchmark --json out.json
"""
from __future__ import annotations

import argparse
import heapq
import json
import math
import sys
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterable

TICK_HZ = 20
DT_TICK = 1.0 / TICK_HZ  # 0.05 s
CHUNK_BYTES = 8 * 1024   # Stream.CHUNK = 8192 B
DEFAULT_SEAT_BUDGET_BPS = 64 * 1024       # 64 KB/s per seat (hub-local.md §3.2)
DEFAULT_SNAP_BASELINE_BPS = 6 * 1024      # ~6 KB/s snap2/ev2 baseline per seat
DEFAULT_AGG_BUDGET_BPS = 192 * 1024       # 192 KB/s authority uplink cap (contention at 3-4 seats)

SYNC_KINDS = ("entry", "resume", "merge", "depart", "claim", "roomEnd")

# Priority tiers (lower integer = higher urgency)
PRIO_COMMIT_SYNC = 1   # Tight interactive sync point (claim / merge / depart)
PRIO_ENTRY_SYNC = 2    # Hub entry / resume commit
PRIO_ROOM_DELTA = 3    # Night roomEnd incremental state
PRIO_BACKGROUND = 4    # Large background table warmup / cold pre-stream


# ---------------------------------------------------------------------------
# Pure Python Min-Cost Max-Flow Solver (SPFA + Johnson-potential Dijkstra)
# ---------------------------------------------------------------------------

class _Edge:
    __slots__ = ("to", "rev", "cap", "cost", "flow")

    def __init__(self, to: int, rev: int, cap: int, cost: int) -> None:
        self.to = to
        self.rev = rev
        self.cap = cap
        self.cost = cost
        self.flow = 0


class MinCostFlowSolver:
    """Successive Shortest Path Min-Cost Max-Flow solver (pure Python stdlib).

    Supports both SPFA (handles arbitrary negative-cost edges without negative
    cycles) and Dijkstra with Johnson potentials (fast path for non-negative
    initial edge costs, falling back to SPFA automatically if negative costs exist).
    """

    def __init__(self, n_nodes: int) -> None:
        self.n = n_nodes
        self.adj: list[list[_Edge]] = [[] for _ in range(n_nodes)]
        self._has_negative_cost = False

    def add_edge(self, u: int, v: int, cap: int, cost: int = 0) -> _Edge:
        if cap < 0:
            raise ValueError(f"negative capacity {cap} on edge {u}->{v}")
        if cost < 0:
            self._has_negative_cost = True
        fwd = _Edge(v, len(self.adj[v]), cap, cost)
        rev = _Edge(u, len(self.adj[u]), 0, -cost)
        self.adj[u].append(fwd)
        self.adj[v].append(rev)
        return fwd

    def solve(self, source: int, sink: int, max_flow: int | None = None, method: str = "auto") -> tuple[int, int]:
        """Compute minimum-cost flow from source to sink up to max_flow.

        Returns (total_flow, total_cost).
        """
        if method == "auto":
            method = "spfa" if self._has_negative_cost else "dijkstra"
        if method == "spfa":
            return self._solve_spfa(source, sink, max_flow)
        if method == "dijkstra":
            return self._solve_dijkstra(source, sink, max_flow)
        raise ValueError(f"unknown method: {method}")

    def _solve_spfa(self, source: int, sink: int, max_flow: int | None) -> tuple[int, int]:
        INF = 10**18
        total_flow = 0
        total_cost = 0
        n = self.n
        adj = self.adj

        while max_flow is None or total_flow < max_flow:
            dist = [INF] * n
            in_q = [False] * n
            parent_v = [-1] * n
            parent_e: list[_Edge | None] = [None] * n
            dist[source] = 0
            q = deque([source])
            in_q[source] = True

            while q:
                u = q.popleft()
                in_q[u] = False
                du = dist[u]
                for e in adj[u]:
                    if e.cap > e.flow:
                        nd = du + e.cost
                        if nd < dist[e.to]:
                            dist[e.to] = nd
                            parent_v[e.to] = u
                            parent_e[e.to] = e
                            if not in_q[e.to]:
                                q.append(e.to)
                                in_q[e.to] = True

            if dist[sink] == INF:
                break

            push = INF if max_flow is None else (max_flow - total_flow)
            v = sink
            while v != source:
                e = parent_e[v]
                assert e is not None
                rem = e.cap - e.flow
                if rem < push:
                    push = rem
                v = parent_v[v]

            v = sink
            while v != source:
                e = parent_e[v]
                assert e is not None
                e.flow += push
                adj[v][e.rev].flow -= push
                v = parent_v[v]

            total_flow += push
            total_cost += push * dist[sink]

        return total_flow, total_cost

    def _solve_dijkstra(self, source: int, sink: int, max_flow: int | None) -> tuple[int, int]:
        INF = 10**18
        total_flow = 0
        total_cost = 0
        n = self.n
        adj = self.adj
        potential = [0] * n

        # If any negative edge exists, initialize potentials with SPFA once.
        if self._has_negative_cost:
            potential = [INF] * n
            potential[source] = 0
            in_q = [False] * n
            q = deque([source])
            in_q[source] = True
            while q:
                u = q.popleft()
                in_q[u] = False
                pu = potential[u]
                for e in adj[u]:
                    if e.cap > e.flow and pu + e.cost < potential[e.to]:
                        potential[e.to] = pu + e.cost
                        if not in_q[e.to]:
                            q.append(e.to)
                            in_q[e.to] = True
            for i in range(n):
                if potential[i] == INF:
                    potential[i] = 0

        # Flat adjacency lists of [to, rev_idx, rem_cap, cost] for fast inner loops.
        f_adj: list[list[list[int]]] = [
            [[e.to, e.rev, e.cap - e.flow, e.cost] for e in adj[u]] for u in range(n)
        ]
        heappop = heapq.heappop
        heappush = heapq.heappush

        while max_flow is None or total_flow < max_flow:
            dist = [INF] * n
            parent_v = [-1] * n
            parent_e: list[list[int] | None] = [None] * n
            dist[source] = 0
            heap: list[tuple[int, int]] = [(0, source)]

            while heap:
                d, u = heappop(heap)
                if d != dist[u]:
                    continue
                if u == sink:
                    break
                pu = potential[u]
                for fe in f_adj[u]:
                    if fe[2] > 0:
                        v = fe[0]
                        nd = d + fe[3] + pu - potential[v]
                        if nd < dist[v]:
                            dist[v] = nd
                            parent_v[v] = u
                            parent_e[v] = fe
                            heappush(heap, (nd, v))

            d_sink = dist[sink]
            if d_sink == INF:
                break

            for i in range(n):
                di = dist[i]
                potential[i] += di if di < d_sink else d_sink

            push = INF if max_flow is None else (max_flow - total_flow)
            v = sink
            while v != source:
                fe = parent_e[v]
                assert fe is not None
                rem = fe[2]
                if rem < push:
                    push = rem
                v = parent_v[v]

            v = sink
            while v != source:
                fe = parent_e[v]
                assert fe is not None
                fe[2] -= push
                f_adj[v][fe[1]][2] += push
                v = parent_v[v]

            total_flow += push
            total_cost += push * potential[sink]

        for u in range(n):
            for e, fe in zip(adj[u], f_adj[u]):
                e.flow = e.cap - fe[2]

        return total_flow, total_cost


# ---------------------------------------------------------------------------
# Streaming Demand & Scenario Model (Compute Graph Grounded)
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class StreamDemand:
    """One state-unit delivery requirement for a target seat before a sync point."""
    demand_id: str
    sync_kind: str        # entry | resume | merge | depart | claim | roomEnd
    seat: int             # 1..num_seats
    unit_name: str        # e.g. "G.GardenPlots", "G.RunHistory", "R", "R$"
    is_shared: bool       # True = shared world unit (dedupable across seats)
    size_bytes: int       # payload size in bytes
    release_tick: int     # 20 Hz tick when data is ready on authority
    deadline_tick: int    # 20 Hz tick by which data must arrive (sync point)
    priority: int = PRIO_ENTRY_SYNC
    urgency_weight: int = 10
    epoch: int = 0        # shared-world encoding epoch (same epoch + unit_name => cache hit)
    commit_group: str = ""  # demands in the same commit_group complete together as one commit

    @property
    def is_urgent(self) -> bool:
        return self.priority <= PRIO_COMMIT_SYNC


@dataclass
class NetworkConfig:
    num_seats: int = 2
    seat_budget_bps: int = DEFAULT_SEAT_BUDGET_BPS
    snap_baseline_bps: int = DEFAULT_SNAP_BASELINE_BPS
    agg_budget_bps: int = DEFAULT_AGG_BUDGET_BPS
    tick_hz: int = TICK_HZ
    unit_bytes: int = 1024       # quantization unit for integer flow (1 KB)
    slot_ticks: int = 4          # time-slot aggregation for MCF (4 ticks = 0.2s)
    burst_threshold_ratio: float = 0.85
    burst_penalty: int = 40
    late_penalty: int = 2000

    @property
    def effective_seat_bps(self) -> int:
        return max(1024, self.seat_budget_bps - self.snap_baseline_bps)

    @property
    def effective_agg_bps(self) -> int:
        baseline = self.snap_baseline_bps * self.num_seats
        return max(1024, self.agg_budget_bps - baseline)


@dataclass
class ScheduleResult:
    policy: str
    num_seats: int
    feasible: bool
    total_demand_bytes: int
    delivered_bytes: int
    unmet_bytes: int
    min_cost: int | None
    commit_latencies_ms: list[float]
    urgent_latencies_ms: list[float]
    peak_seat_bps: float
    peak_agg_bps: float
    deadline_violations: int
    total_commits: int
    raw_encode_bytes: int
    actual_encode_bytes: int
    demand_completion_tick: dict[str, int] = field(default_factory=dict)

    @property
    def p50_ms(self) -> float:
        return percentile(self.commit_latencies_ms, 50)

    @property
    def p95_ms(self) -> float:
        return percentile(self.commit_latencies_ms, 95)

    @property
    def max_ms(self) -> float:
        return max(self.commit_latencies_ms) if self.commit_latencies_ms else 0.0

    @property
    def urgent_p50_ms(self) -> float:
        return percentile(self.urgent_latencies_ms, 50)

    @property
    def urgent_p95_ms(self) -> float:
        return percentile(self.urgent_latencies_ms, 95)

    @property
    def urgent_max_ms(self) -> float:
        return max(self.urgent_latencies_ms) if self.urgent_latencies_ms else 0.0

    @property
    def violation_rate(self) -> float:
        if self.total_commits == 0:
            return 0.0
        return self.deadline_violations / self.total_commits

    @property
    def encode_saved_ratio(self) -> float:
        if self.raw_encode_bytes == 0:
            return 0.0
        return (self.raw_encode_bytes - self.actual_encode_bytes) / self.raw_encode_bytes

    def to_dict(self) -> dict:
        return {
            "policy": self.policy,
            "num_seats": self.num_seats,
            "feasible": self.feasible,
            "total_demand_bytes": self.total_demand_bytes,
            "delivered_bytes": self.delivered_bytes,
            "unmet_bytes": self.unmet_bytes,
            "min_cost": self.min_cost,
            "p50_ms": round(self.p50_ms, 1),
            "p95_ms": round(self.p95_ms, 1),
            "max_ms": round(self.max_ms, 1),
            "urgent_p50_ms": round(self.urgent_p50_ms, 1),
            "urgent_p95_ms": round(self.urgent_p95_ms, 1),
            "urgent_max_ms": round(self.urgent_max_ms, 1),
            "peak_seat_kbps": round(self.peak_seat_bps / 1024.0, 2),
            "peak_agg_kbps": round(self.peak_agg_bps / 1024.0, 2),
            "deadline_violations": self.deadline_violations,
            "total_commits": self.total_commits,
            "violation_rate_pct": round(self.violation_rate * 100.0, 2),
            "raw_encode_kb": round(self.raw_encode_bytes / 1024.0, 1),
            "actual_encode_kb": round(self.actual_encode_bytes / 1024.0, 1),
            "encode_saved_pct": round(self.encode_saved_ratio * 100.0, 2),
        }


def percentile(values: list[float], pct: float) -> float:
    if not values:
        return 0.0
    xs = sorted(values)
    idx = (len(xs) - 1) * (pct / 100.0)
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return xs[lo]
    return xs[lo] + (xs[hi] - xs[lo]) * (idx - lo)


# ---------------------------------------------------------------------------
# Compute-Graph Integration (hub_trace.json & combat_trace.json)
# ---------------------------------------------------------------------------

def load_compute_graph_sync_points(repo_root: Path | None = None) -> dict[str, list[str]]:
    """Read real sync point names from tools/research/hub_trace.json and combat_trace.json."""
    root = repo_root or Path(__file__).resolve().parent.parent.parent
    out: dict[str, list[str]] = {"hub": [], "combat": []}
    for key, rel in (("hub", "tools/research/hub_trace.json"), ("combat", "tools/research/combat_trace.json")):
        p = root / rel
        if p.is_file():
            data = json.loads(p.read_text(encoding="utf-8"))
            out[key] = [b["name"] for b in data.get("barriers", []) if isinstance(b, dict) and "name" in b]
    return out


# ---------------------------------------------------------------------------
# Shared-World Encoding Cost Accounting
# ---------------------------------------------------------------------------

def compute_encode_bytes(demands: list[StreamDemand], deduplicate: bool) -> tuple[int, int]:
    """Return (raw_encode_bytes, actual_encode_bytes) with or without shared-world caching."""
    raw = sum(d.size_bytes for d in demands)
    if not deduplicate:
        return raw, raw
    seen_shared: set[tuple[int, str]] = set()
    actual = 0
    for d in demands:
        if d.is_shared:
            key = (d.epoch, d.unit_name)
            if key in seen_shared:
                continue
            seen_shared.add(key)
        actual += d.size_bytes
    return raw, actual


# ---------------------------------------------------------------------------
# Commit Latency Aggregation
# ---------------------------------------------------------------------------

def _summarize_commits(
    demands: list[StreamDemand],
    completion_tick: dict[str, int],
    tick_hz: int,
) -> tuple[list[float], list[float], int, int]:
    groups: dict[str, list[StreamDemand]] = {}
    for d in demands:
        gk = d.commit_group or d.demand_id
        groups.setdefault(gk, []).append(d)

    all_lat: list[float] = []
    urg_lat: list[float] = []
    violations = 0
    for gk, members in groups.items():
        release = min(m.release_tick for m in members)
        deadline = min(m.deadline_tick for m in members)
        finish = max(completion_tick.get(m.demand_id, 10**9) for m in members)
        lat_ms = max(0.0, (finish - release) * (1000.0 / tick_hz))
        all_lat.append(lat_ms)
        if any(m.is_urgent for m in members):
            urg_lat.append(lat_ms)
        if finish > deadline:
            violations += 1
    return all_lat, urg_lat, violations, len(groups)


# ---------------------------------------------------------------------------
# 1. Offline Min-Cost Flow Solver on Discrete Time-Expanded Graph
# ---------------------------------------------------------------------------

def solve_min_cost_flow(
    demands: list[StreamDemand],
    cfg: NetworkConfig,
    *,
    allow_late: bool = False,
    horizon_ticks: int | None = None,
    method: str = "auto",
) -> ScheduleResult:
    """Solve the deadline-constrained Min-Cost Flow scheduling problem."""
    if not demands:
        return ScheduleResult(
            policy="mcf_opt", num_seats=cfg.num_seats, feasible=True,
            total_demand_bytes=0, delivered_bytes=0, unmet_bytes=0, min_cost=0,
            commit_latencies_ms=[], urgent_latencies_ms=[], peak_seat_bps=0.0,
            peak_agg_bps=0.0, deadline_violations=0, total_commits=0,
            raw_encode_bytes=0, actual_encode_bytes=0,
        )

    slot_ticks = max(1, cfg.slot_ticks)
    slot_sec = slot_ticks / float(cfg.tick_hz)
    unit_b = cfg.unit_bytes

    max_dead = max(d.deadline_tick for d in demands)
    if horizon_ticks is None:
        # In soft-deadline mode, allow tail slots to drain any overload cleanly.
        horizon_ticks = max_dead + (400 if allow_late else slot_ticks)
    num_slots = max(1, int(math.ceil((horizon_ticks + 1) / slot_ticks)))

    # Capacity per slot in flow units (exact floor so rate NEVER exceeds budget).
    seat_cap = max(1, int(math.floor(cfg.effective_seat_bps * slot_sec / unit_b)))
    agg_cap = max(1, int(math.floor(cfg.effective_agg_bps * slot_sec / unit_b)))
    seat_nom = max(1, int(math.floor(seat_cap * cfg.burst_threshold_ratio)))
    seat_burst = max(0, seat_cap - seat_nom)
    agg_nom = max(1, int(math.floor(agg_cap * cfg.burst_threshold_ratio)))
    agg_burst = max(0, agg_cap - agg_nom)

    # Node indexing:
    # 0: source, 1: sink
    # 2 .. 2+D-1: demand nodes
    # seat_in(s, t), seat_out(s, t) for s in 0..K-1, t in 0..num_slots-1
    # agg_in(t), agg_out(t) for t in 0..num_slots-1
    D = len(demands)
    K = cfg.num_seats
    SOURCE = 0
    SINK = 1
    DEM_BASE = 2
    SEAT_IN_BASE = DEM_BASE + D
    SEAT_OUT_BASE = SEAT_IN_BASE + K * num_slots
    AGG_IN_BASE = SEAT_OUT_BASE + K * num_slots
    AGG_OUT_BASE = AGG_IN_BASE + num_slots
    N_NODES = AGG_OUT_BASE + num_slots

    def seat_in(s_idx: int, t: int) -> int:
        return SEAT_IN_BASE + s_idx * num_slots + t

    def seat_out(s_idx: int, t: int) -> int:
        return SEAT_OUT_BASE + s_idx * num_slots + t

    solver = MinCostFlowSolver(N_NODES)
    demand_units: list[int] = []
    demand_edges: list[list[tuple[int, _Edge]]] = [[] for _ in range(D)]

    for i, d in enumerate(demands):
        u_cnt = max(1, int(math.ceil(d.size_bytes / unit_b)))
        demand_units.append(u_cnt)
        solver.add_edge(SOURCE, DEM_BASE + i, u_cnt, 0)
        s_idx = d.seat - 1
        r_slot = max(0, d.release_tick // slot_ticks)
        d_slot = min(num_slots - 1, d.deadline_tick // slot_ticks)
        end_slot = (num_slots - 1) if allow_late else d_slot
        prio_base = (d.priority - 1) * 5
        prio_late_mult = 100 if d.priority == PRIO_COMMIT_SYNC else (10 if d.priority == PRIO_ENTRY_SYNC else (4 if d.priority == PRIO_ROOM_DELTA else 1))

        for t in range(r_slot, end_slot + 1):
            delay_slots = t - r_slot
            if t <= d_slot:
                edge_cost = prio_base + d.urgency_weight * delay_slots
            else:
                late_slots = t - d_slot
                edge_cost = prio_base + d.urgency_weight * delay_slots + cfg.late_penalty * prio_late_mult * late_slots
            e = solver.add_edge(DEM_BASE + i, seat_in(s_idx, t), min(u_cnt, seat_cap), edge_cost)
            demand_edges[i].append((t, e))

    # Seat capacity edges (with smooth/burst convex split) and aggregate edges
    seat_slot_edges: dict[tuple[int, int], list[_Edge]] = {}
    agg_slot_edges: dict[int, list[_Edge]] = {}
    for t in range(num_slots):
        ai = AGG_IN_BASE + t
        ao = AGG_OUT_BASE + t
        e_an = solver.add_edge(ai, ao, agg_nom, 0)
        agg_slot_edges[t] = [e_an]
        if agg_burst > 0:
            e_ab = solver.add_edge(ai, ao, agg_burst, cfg.burst_penalty)
            agg_slot_edges[t].append(e_ab)
        solver.add_edge(ao, SINK, agg_cap, 0)

        for s_idx in range(K):
            si = seat_in(s_idx, t)
            so = seat_out(s_idx, t)
            e_sn = solver.add_edge(si, so, seat_nom, 0)
            seat_slot_edges[(s_idx, t)] = [e_sn]
            if seat_burst > 0:
                e_sb = solver.add_edge(si, so, seat_burst, cfg.burst_penalty // 2)
                seat_slot_edges[(s_idx, t)].append(e_sb)
            solver.add_edge(so, ai, seat_cap, 0)

    req_units = sum(demand_units)
    flow, cost = solver.solve(SOURCE, SINK, max_flow=req_units, method=method)
    feasible = (flow == req_units)

    # Reconstruct completion ticks and 1-second peak bandwidth windows
    completion_tick: dict[str, int] = {}
    for i, d in enumerate(demands):
        last_slot = -1
        delivered_u = 0
        for t, e in demand_edges[i]:
            if e.flow > 0:
                delivered_u += e.flow
                if t > last_slot:
                    last_slot = t
        if delivered_u >= demand_units[i] and last_slot >= 0:
            # Completion tick is the end of last_slot (clamped to >= release_tick + 1)
            fin = max(d.release_tick + 1, (last_slot + 1) * slot_ticks)
            completion_tick[d.demand_id] = fin
        else:
            completion_tick[d.demand_id] = horizon_ticks + 1000

    # Peak 1-second sliding window bandwidth (bytes/s)
    slots_per_sec = max(1, int(round(1.0 / slot_sec)))
    peak_seat_bps = 0.0
    for s_idx in range(K):
        series = [sum(e.flow for e in seat_slot_edges[(s_idx, t)]) * unit_b for t in range(num_slots)]
        win = 0
        for t, val in enumerate(series):
            win += val
            if t >= slots_per_sec:
                win -= series[t - slots_per_sec]
            rate = win / (slots_per_sec * slot_sec)
            if rate > peak_seat_bps:
                peak_seat_bps = rate

    agg_series = [sum(e.flow for e in agg_slot_edges[t]) * unit_b for t in range(num_slots)]
    peak_agg_bps = 0.0
    win = 0
    for t, val in enumerate(agg_series):
        win += val
        if t >= slots_per_sec:
            win -= agg_series[t - slots_per_sec]
        rate = win / (slots_per_sec * slot_sec)
        if rate > peak_agg_bps:
            peak_agg_bps = rate

    all_lat, urg_lat, violations, n_commits = _summarize_commits(demands, completion_tick, cfg.tick_hz)
    raw_enc, act_enc = compute_encode_bytes(demands, deduplicate=True)
    total_b = sum(d.size_bytes for d in demands)
    delivered_b = min(total_b, flow * unit_b) if not feasible else total_b

    return ScheduleResult(
        policy="mcf_opt",
        num_seats=K,
        feasible=feasible,
        total_demand_bytes=total_b,
        delivered_bytes=delivered_b,
        unmet_bytes=max(0, total_b - delivered_b),
        min_cost=cost,
        commit_latencies_ms=all_lat,
        urgent_latencies_ms=urg_lat,
        peak_seat_bps=peak_seat_bps,
        peak_agg_bps=peak_agg_bps,
        deadline_violations=violations,
        total_commits=n_commits,
        raw_encode_bytes=raw_enc,
        actual_encode_bytes=act_enc,
        demand_completion_tick=completion_tick,
    )


# ---------------------------------------------------------------------------
# 2. Discrete-Time 20 Hz Simulators: FIFO Baseline vs Online EDF+Preempt+Cache
# ---------------------------------------------------------------------------

def _simulate_policy(
    demands: list[StreamDemand],
    cfg: NetworkConfig,
    *,
    policy: str,
) -> ScheduleResult:
    """Simulate 20 Hz streaming under 'fifo' (current hub_stream) or 'online_edf'."""
    assert policy in ("fifo", "online_edf")
    K = cfg.num_seats
    dt = 1.0 / cfg.tick_hz
    seat_bps = cfg.effective_seat_bps
    agg_bps = cfg.effective_agg_bps

    # Group arrivals by release tick
    by_release: dict[int, list[StreamDemand]] = {}
    for d in demands:
        by_release.setdefault(d.release_tick, []).append(d)

    max_release = max((d.release_tick for d in demands), default=0)
    # Per-seat active queue of [demand, remaining_bytes]
    queues: dict[int, list[list]] = {s: [] for s in range(1, K + 1)}
    # Token bucket credits (capped at 1 chunk + 256 B like Stream.take)
    bucket_cap = CHUNK_BYTES + 256
    credits: dict[int, float] = {s: 0.0 for s in range(1, K + 1)}

    completion_tick: dict[str, int] = {}
    seat_tick_bytes: dict[int, list[int]] = {s: [] for s in range(1, K + 1)}
    agg_tick_bytes: list[int] = []

    tick = 0
    max_ticks = max_release + 6000  # hard safety cap (300 s)
    while tick <= max_ticks:
        if tick in by_release:
            for d in by_release[tick]:
                queues[d.seat].append([d, d.size_bytes])

        active_seats = [s for s in range(1, K + 1) if queues[s]]
        if not active_seats and tick > max_release:
            break

        # Bandwidth allocation per tick
        if policy == "fifo":
            # Static equal split of aggregate bandwidth, capped by per-seat budget
            static_share = min(seat_bps, agg_bps / float(K))
            alloc_bps = {s: static_share for s in range(1, K + 1)}
        else:
            # Online urgency-weighted fair allocation across currently active seats
            alloc_bps = {s: 0.0 for s in range(1, K + 1)}
            if active_seats:
                # Weight each active seat by highest urgency / tightest slack in its queue
                weights: dict[int, float] = {}
                for s in active_seats:
                    best = min(queues[s], key=lambda item: (item[0].priority, item[0].deadline_tick, item[1]))
                    d0 = best[0]
                    slack = max(1, d0.deadline_tick - tick)
                    prio_boost = 8.0 if d0.priority == PRIO_COMMIT_SYNC else (3.0 if d0.priority == PRIO_ENTRY_SYNC else 1.0)
                    weights[s] = prio_boost * (20.0 / slack + 1.0)
                rem_agg = float(agg_bps)
                rem_seats = set(active_seats)
                # Water-filling under per-seat cap
                while rem_seats and rem_agg > 1e-6:
                    w_sum = sum(weights[s] for s in rem_seats)
                    capped = []
                    for s in list(rem_seats):
                        share = rem_agg * (weights[s] / w_sum)
                        room = seat_bps - alloc_bps[s]
                        if share >= room - 1e-6:
                            alloc_bps[s] = float(seat_bps)
                            rem_agg -= room
                            capped.append(s)
                    if not capped:
                        for s in rem_seats:
                            alloc_bps[s] += rem_agg * (weights[s] / w_sum)
                        rem_agg = 0.0
                        break
                    for s in capped:
                        rem_seats.remove(s)

        agg_sent = 0
        for s in range(1, K + 1):
            credits[s] = min(float(bucket_cap), credits[s] + alloc_bps[s] * dt)
            q = queues[s]
            sent_s = 0
            if q:
                if policy == "online_edf":
                    # EDF + priority + SRPT (smallest remaining bytes first on tie)
                    q.sort(key=lambda item: (item[0].priority, item[0].deadline_tick, item[1]))
                while q and credits[s] >= 1.0:
                    item = q[0]
                    take = min(int(credits[s]), item[1])
                    if take <= 0:
                        break
                    item[1] -= take
                    credits[s] -= take
                    sent_s += take
                    if item[1] <= 0:
                        completion_tick[item[0].demand_id] = tick + 1
                        q.pop(0)
            seat_tick_bytes[s].append(sent_s)
            agg_sent += sent_s
        agg_tick_bytes.append(agg_sent)
        tick += 1

    # Compute 1-second sliding window peak bandwidth
    win_ticks = cfg.tick_hz
    peak_seat_bps = 0.0
    for s in range(1, K + 1):
        series = seat_tick_bytes[s]
        win = 0
        for i, val in enumerate(series):
            win += val
            if i >= win_ticks:
                win -= series[i - win_ticks]
            if win > peak_seat_bps:
                peak_seat_bps = float(win)

    peak_agg_bps = 0.0
    win = 0
    for i, val in enumerate(agg_tick_bytes):
        win += val
        if i >= win_ticks:
            win -= agg_tick_bytes[i - win_ticks]
        if win > peak_agg_bps:
            peak_agg_bps = float(win)

    all_lat, urg_lat, violations, n_commits = _summarize_commits(demands, completion_tick, cfg.tick_hz)
    raw_enc, act_enc = compute_encode_bytes(demands, deduplicate=(policy == "online_edf"))
    total_b = sum(d.size_bytes for d in demands)
    delivered_b = sum(d.size_bytes for d in demands if d.demand_id in completion_tick)

    return ScheduleResult(
        policy=policy,
        num_seats=K,
        feasible=(violations == 0 and delivered_b == total_b),
        total_demand_bytes=total_b,
        delivered_bytes=delivered_b,
        unmet_bytes=total_b - delivered_b,
        min_cost=None,
        commit_latencies_ms=all_lat,
        urgent_latencies_ms=urg_lat,
        peak_seat_bps=peak_seat_bps,
        peak_agg_bps=peak_agg_bps,
        deadline_violations=violations,
        total_commits=n_commits,
        raw_encode_bytes=raw_enc,
        actual_encode_bytes=act_enc,
        demand_completion_tick=completion_tick,
    )


def simulate_fifo(demands: list[StreamDemand], cfg: NetworkConfig) -> ScheduleResult:
    return _simulate_policy(demands, cfg, policy="fifo")


def simulate_online_edf(demands: list[StreamDemand], cfg: NetworkConfig) -> ScheduleResult:
    return _simulate_policy(demands, cfg, policy="online_edf")


# ---------------------------------------------------------------------------
# Realistic H2T Workload Generator (1-4 Seats)
# ---------------------------------------------------------------------------

def build_realistic_workload(num_seats: int) -> list[StreamDemand]:
    """Construct a realistic 1-4 seat H2T streaming workload grounded in hub-local.md §3.2 & §8.

    Covers:
      - Night room-by-room deltas (roomEnd: CurrentRun + shared world keys)
      - 1.7 MB Hub Entry state (1.5 MB background pre-stream + 200 KB final entry delta)
      - Concurrent urgent hubMerge (world reinstall when seats enter same Hub map)
      - Concurrent urgent hubClaim (garden harvest/plant, quest cashout) while background
        warmup / cold resume is active
      - Cold reconnect / resume of a seat
      - Hub departure flush (depart sync point)
    """
    demands: list[StreamDemand] = []
    epoch = 1

    # Phase 1 (t = 0..20s, ticks 0..400): Night rooms + background pre-stream of 1.7 MB Hub state
    # Split the 1.7 MB state into ~1.05 MB shared world tables (G.RunHistory, G.WorldUpgrades,
    # G.TextLinesRecord, G.QuestStatus, etc.) + ~450 KB personal tables + 200 KB final entry delta.
    bg_world_units = [
        ("G.RunHistory", 520 * 1024),
        ("G.WorldUpgrades", 180 * 1024),
        ("G.TextLinesRecord.World", 240 * 1024),
        ("G.QuestStatus", 110 * 1024),
    ]
    bg_personal_units = [
        ("G.Resources.Personal", 160 * 1024),
        ("G.MetaUpgradeState", 140 * 1024),
        ("R", 150 * 1024),
    ]
    # Staggered release across t = 0..10s, deadline at hub entry t = 34s (tick 680)
    for idx, (uname, sz) in enumerate(bg_world_units):
        rel = idx * 40
        for s in range(1, num_seats + 1):
            demands.append(StreamDemand(
                demand_id=f"bg_w_{uname}_s{s}", sync_kind="entry", seat=s,
                unit_name=uname, is_shared=True, size_bytes=sz,
                release_tick=rel, deadline_tick=680,
                priority=PRIO_BACKGROUND, urgency_weight=1, epoch=epoch,
                commit_group=f"entry_s{s}",
            ))
    for idx, (uname, sz) in enumerate(bg_personal_units):
        rel = 160 + idx * 40
        for s in range(1, num_seats + 1):
            demands.append(StreamDemand(
                demand_id=f"bg_p_{uname}_s{s}", sync_kind="entry", seat=s,
                unit_name=uname, is_shared=False, size_bytes=sz,
                release_tick=rel, deadline_tick=680,
                priority=PRIO_BACKGROUND, urgency_weight=1, epoch=epoch,
                commit_group=f"entry_s{s}",
            ))

    # Room-end incremental deltas during the night (t = 4s, 9s, 14s)
    for r_idx, rel_t in enumerate((80, 180, 280), start=1):
        epoch += 1
        for s in range(1, num_seats + 1):
            demands.append(StreamDemand(
                demand_id=f"room{r_idx}_world_s{s}", sync_kind="roomEnd", seat=s,
                unit_name="G.BiomeVisits", is_shared=True, size_bytes=6 * 1024,
                release_tick=rel_t, deadline_tick=rel_t + 30,
                priority=PRIO_ROOM_DELTA, urgency_weight=6, epoch=epoch,
                commit_group=f"roomEnd{r_idx}_s{s}",
            ))
            demands.append(StreamDemand(
                demand_id=f"room{r_idx}_run_s{s}", sync_kind="roomEnd", seat=s,
                unit_name="R$", is_shared=False, size_bytes=4 * 1024,
                release_tick=rel_t, deadline_tick=rel_t + 30,
                priority=PRIO_ROOM_DELTA, urgency_weight=6, epoch=epoch,
                commit_group=f"roomEnd{r_idx}_s{s}",
            ))

    # Phase 2 (t = 29s, tick 580): Final Entry Commit delta (~200 KB: 120 KB world + 80 KB personal)
    epoch += 1
    for s in range(1, num_seats + 1):
        demands.append(StreamDemand(
            demand_id=f"entry_final_w_s{s}", sync_kind="entry", seat=s,
            unit_name="G.EntryState", is_shared=True, size_bytes=120 * 1024,
            release_tick=580, deadline_tick=680,
            priority=PRIO_ENTRY_SYNC, urgency_weight=12, epoch=epoch,
            commit_group=f"entry_s{s}",
        ))
        demands.append(StreamDemand(
            demand_id=f"entry_final_p_s{s}", sync_kind="entry", seat=s,
            unit_name="R", is_shared=False, size_bytes=80 * 1024,
            release_tick=580, deadline_tick=680,
            priority=PRIO_ENTRY_SYNC, urgency_weight=12, epoch=epoch,
            commit_group=f"entry_s{s}",
        ))

    # Phase 3 (t = 35s..52s, ticks 700..1040): Hub local mode with background refresh + urgent sync points!
    # A large background resync / mirror warmup starts at t = 35s (tick 700, 260 KB per seat),
    # while urgent hubClaim (garden harvest, quest cashout) and hubMerge arrive right behind it!
    epoch += 1
    for s in range(1, num_seats + 1):
        demands.append(StreamDemand(
            demand_id=f"hub_bg_warmup_s{s}", sync_kind="resume", seat=s,
            unit_name="G.CodexStatus", is_shared=True, size_bytes=260 * 1024,
            release_tick=700, deadline_tick=900,
            priority=PRIO_BACKGROUND, urgency_weight=1, epoch=epoch,
            commit_group=f"warmup_s{s}",
        ))

    # Urgent Claim #1 (t = 35.5s, tick 710): Garden harvest -> 8 KB world delta + 4 KB claimant wallet
    epoch += 1
    for s in range(1, num_seats + 1):
        demands.append(StreamDemand(
            demand_id=f"claim1_w_s{s}", sync_kind="claim", seat=s,
            unit_name="G.GardenPlots", is_shared=True, size_bytes=8 * 1024,
            release_tick=710, deadline_tick=726,  # 0.8 s deadline
            priority=PRIO_COMMIT_SYNC, urgency_weight=40, epoch=epoch,
            commit_group=f"claim1_s{s}",
        ))
        if s == 1:
            demands.append(StreamDemand(
                demand_id=f"claim1_p_s{s}", sync_kind="claim", seat=s,
                unit_name="G.Resources.Wallet", is_shared=False, size_bytes=4 * 1024,
                release_tick=710, deadline_tick=726,
                priority=PRIO_COMMIT_SYNC, urgency_weight=40, epoch=epoch,
                commit_group=f"claim1_s{s}",
            ))

    # Urgent HubMerge (t = 37s, tick 740): Seat 1 enters Seat 2's Hub map -> 16 KB world delta
    epoch += 1
    for s in range(1, num_seats + 1):
        demands.append(StreamDemand(
            demand_id=f"merge1_w_s{s}", sync_kind="merge", seat=s,
            unit_name="G.WorldMerge", is_shared=True, size_bytes=16 * 1024,
            release_tick=740, deadline_tick=760,  # 1.0 s deadline
            priority=PRIO_COMMIT_SYNC, urgency_weight=35, epoch=epoch,
            commit_group=f"merge1_s{s}",
        ))

    # Urgent Claim #2 (t = 38.5s, tick 770): Quest cashout -> 12 KB world + 4 KB personal per seat
    epoch += 1
    for s in range(1, num_seats + 1):
        demands.append(StreamDemand(
            demand_id=f"claim2_w_s{s}", sync_kind="claim", seat=s,
            unit_name="G.QuestsCompleted", is_shared=True, size_bytes=12 * 1024,
            release_tick=770, deadline_tick=790,  # 1.0 s deadline
            priority=PRIO_COMMIT_SYNC, urgency_weight=40, epoch=epoch,
            commit_group=f"claim2_s{s}",
        ))
        demands.append(StreamDemand(
            demand_id=f"claim2_p_s{s}", sync_kind="claim", seat=s,
            unit_name="G.Resources.Reward", is_shared=False, size_bytes=4 * 1024,
            release_tick=770, deadline_tick=790,
            priority=PRIO_COMMIT_SYNC, urgency_weight=40, epoch=epoch,
            commit_group=f"claim2_s{s}",
        ))

    # Phase 4 (t = 46s, tick 920): Depart sync point flush (20 KB shared world + 12 KB personal)
    epoch += 1
    for s in range(1, num_seats + 1):
        demands.append(StreamDemand(
            demand_id=f"depart_w_s{s}", sync_kind="depart", seat=s,
            unit_name="G.ShrineUpgrades", is_shared=True, size_bytes=20 * 1024,
            release_tick=920, deadline_tick=944,  # 1.2 s deadline
            priority=PRIO_COMMIT_SYNC, urgency_weight=35, epoch=epoch,
            commit_group=f"depart_s{s}",
        ))
        demands.append(StreamDemand(
            demand_id=f"depart_p_s{s}", sync_kind="depart", seat=s,
            unit_name="R.Depart", is_shared=False, size_bytes=12 * 1024,
            release_tick=920, deadline_tick=944,
            priority=PRIO_COMMIT_SYNC, urgency_weight=35, epoch=epoch,
            commit_group=f"depart_s{s}",
        ))

    return demands


def run_benchmark(
    seats_list: Iterable[int] = (1, 2, 3, 4),
    seat_budget_bps: int = DEFAULT_SEAT_BUDGET_BPS,
    snap_baseline_bps: int = DEFAULT_SNAP_BASELINE_BPS,
    agg_budget_bps: int = DEFAULT_AGG_BUDGET_BPS,
) -> list[dict]:
    """Run FIFO vs MCF Optimal vs Online EDF+Preempt+Cache across 1-4 seats."""
    rows: list[dict] = []
    for k in seats_list:
        cfg = NetworkConfig(
            num_seats=k,
            seat_budget_bps=seat_budget_bps,
            snap_baseline_bps=snap_baseline_bps,
            agg_budget_bps=agg_budget_bps,
        )
        demands = build_realistic_workload(k)
        res_fifo = simulate_fifo(demands, cfg)
        res_mcf = solve_min_cost_flow(demands, cfg, allow_late=True)
        res_online = simulate_online_edf(demands, cfg)
        for r in (res_fifo, res_mcf, res_online):
            rows.append(r.to_dict())
    return rows


def format_markdown_table(rows: list[dict]) -> str:
    header = (
        "| 席位 | 策略 | 全量提交延迟 p50/p95/max (ms) | 急需同步点 p50/p95/max (ms) "
        "| 峰值带宽 单席/聚合 (KB/s) | 截止违约率 | 编码节省率 |"
    )
    sep = "|---:|---|---:|---:|---:|---:|---:|"
    lines = [header, sep]
    labels = {
        "fifo": "FIFO 基线",
        "mcf_opt": "最小费用流最优下界",
        "online_edf": "在线策略 (EDF+去重+配额)",
    }
    for r in rows:
        lines.append(
            f"| {r['num_seats']} | {labels.get(r['policy'], r['policy'])} "
            f"| {r['p50_ms']:.0f} / {r['p95_ms']:.0f} / {r['max_ms']:.0f} "
            f"| {r['urgent_p50_ms']:.0f} / {r['urgent_p95_ms']:.0f} / {r['urgent_max_ms']:.0f} "
            f"| {r['peak_seat_kbps']:.1f} / {r['peak_agg_kbps']:.1f} "
            f"| {r['violation_rate_pct']:.1f}% ({r['deadline_violations']}/{r['total_commits']}) "
            f"| {r['encode_saved_pct']:.1f}% |"
        )
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--benchmark", action="store_true", help="Run 1-4 seat benchmark comparison")
    ap.add_argument("--seats", type=int, nargs="+", default=[1, 2, 3, 4], help="Seat counts to evaluate")
    ap.add_argument("--seat-kbps", type=int, default=64, help="Per-seat bandwidth budget in KB/s (default 64)")
    ap.add_argument("--snap-kbps", type=int, default=6, help="Per-seat snap2/ev2 baseline in KB/s (default 6)")
    ap.add_argument("--agg-kbps", type=int, default=192, help="Authority aggregate uplink cap in KB/s (default 192)")
    ap.add_argument("--markdown", action="store_true", help="Print Markdown table")
    ap.add_argument("--json", type=Path, help="Write benchmark results as JSON")
    args = ap.parse_args(argv)

    if not args.benchmark:
        ap.print_help()
        return 0

    rows = run_benchmark(
        seats_list=args.seats,
        seat_budget_bps=args.seat_kbps * 1024,
        snap_baseline_bps=args.snap_kbps * 1024,
        agg_budget_bps=args.agg_kbps * 1024,
    )
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(rows, ensure_ascii=False, indent=2), encoding="utf-8")
    if args.markdown or not args.json:
        print(format_markdown_table(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
