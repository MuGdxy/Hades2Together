"""Unit tests for tools/research/netflow.py (D074 / D076 Min-Cost Flow streaming scheduler)."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "research"))

import netflow  # noqa: E402


class TestMinCostFlowSolver(unittest.TestCase):
    def test_classic_min_cost_max_flow_spfa_matches_dijkstra(self) -> None:
        # 4-node diamond: S=0 -> 1 (cap 3, cost 1), 0 -> 2 (cap 2, cost 4),
        # 1 -> 2 (cap 2, cost 1), 1 -> 3 (cap 1, cost 5), 2 -> 3 (cap 4, cost 1).
        # Max flow = 5:
        #   0->1->2->3: 2 units, cost 2*(1+1+1) = 6
        #   0->2->3:    2 units, cost 2*(4+1)   = 10
        #   0->1->3:    1 unit,  cost 1*(1+5)   = 6
        # Total flow = 5, optimal cost = 22.
        for method in ("spfa", "dijkstra"):
            g = netflow.MinCostFlowSolver(4)
            g.add_edge(0, 1, 3, 1)
            g.add_edge(0, 2, 2, 4)
            g.add_edge(1, 2, 2, 1)
            g.add_edge(1, 3, 1, 5)
            g.add_edge(2, 3, 4, 1)
            flow, cost = g.solve(0, 3, method=method)
            self.assertEqual(flow, 5, method)
            self.assertEqual(cost, 22, method)

    def test_negative_edge_cost_handled_by_spfa_and_dijkstra(self) -> None:
        for method in ("spfa", "dijkstra"):
            g = netflow.MinCostFlowSolver(4)
            g.add_edge(0, 1, 2, 5)
            g.add_edge(1, 2, 2, -3)
            g.add_edge(2, 3, 2, 2)
            g.add_edge(0, 3, 2, 6)
            flow, cost = g.solve(0, 3, max_flow=2, method=method)
            self.assertEqual(flow, 2, method)
            self.assertEqual(cost, 8, method)  # 2 * (5 - 3 + 2) = 8 < 2 * 6 = 12


class TestDeadlineMinCostFlow(unittest.TestCase):
    def test_capacity_and_deadline_feasibility(self) -> None:
        cfg = netflow.NetworkConfig(
            num_seats=2,
            seat_budget_bps=64 * 1024,
            snap_baseline_bps=4 * 1024,
            agg_budget_bps=128 * 1024,
            slot_ticks=2,
        )
        # Effective per-seat = 60 KB/s => 6 KB per 0.1s slot.
        # 20 KB over 10 ticks (0.5s = 5 slots => 30 KB capacity) is feasible.
        demands = [
            netflow.StreamDemand(
                demand_id="d1", sync_kind="claim", seat=1, unit_name="G.GardenPlots",
                is_shared=True, size_bytes=20 * 1024, release_tick=0, deadline_tick=10,
                priority=netflow.PRIO_COMMIT_SYNC, urgency_weight=30, epoch=1,
            ),
            netflow.StreamDemand(
                demand_id="d2", sync_kind="claim", seat=2, unit_name="G.GardenPlots",
                is_shared=True, size_bytes=20 * 1024, release_tick=0, deadline_tick=10,
                priority=netflow.PRIO_COMMIT_SYNC, urgency_weight=30, epoch=1,
            ),
        ]
        res_dijk = netflow.solve_min_cost_flow(demands, cfg, allow_late=False, method="dijkstra")
        res_spfa = netflow.solve_min_cost_flow(demands, cfg, allow_late=False, method="spfa")
        self.assertTrue(res_dijk.feasible)
        self.assertEqual(res_dijk.unmet_bytes, 0)
        self.assertEqual(res_dijk.min_cost, res_spfa.min_cost)
        self.assertEqual(res_dijk.deadline_violations, 0)
        self.assertLessEqual(res_dijk.peak_seat_bps, cfg.effective_seat_bps + 1)
        self.assertLessEqual(res_dijk.peak_agg_bps, cfg.effective_agg_bps + 1)
        # 2 seats sharing one 20 KB world unit => 50% encode bytes saved.
        self.assertAlmostEqual(res_dijk.encode_saved_ratio, 0.5, places=3)

    def test_infeasible_deadline_detection(self) -> None:
        cfg = netflow.NetworkConfig(
            num_seats=1,
            seat_budget_bps=32 * 1024,
            snap_baseline_bps=0,
            agg_budget_bps=64 * 1024,
            slot_ticks=2,
        )
        # 100 KB demanded in 0.5 s (10 ticks = 5 slots -> max 16 KB) => infeasible!
        demands = [
            netflow.StreamDemand(
                demand_id="impossible", sync_kind="entry", seat=1, unit_name="G.RunHistory",
                is_shared=True, size_bytes=100 * 1024, release_tick=0, deadline_tick=9,
                priority=netflow.PRIO_ENTRY_SYNC, urgency_weight=10, epoch=1,
            ),
        ]
        res = netflow.solve_min_cost_flow(demands, cfg, allow_late=False)
        self.assertFalse(res.feasible)
        self.assertGreater(res.unmet_bytes, 50 * 1024)

    def test_urgent_preempts_background_in_mcf_and_online(self) -> None:
        cfg = netflow.NetworkConfig(
            num_seats=1,
            seat_budget_bps=64 * 1024,
            snap_baseline_bps=4 * 1024,
            agg_budget_bps=128 * 1024,
            slot_ticks=2,
        )
        # 240 KB background starts at t=0, urgent 12 KB claim arrives at t=0.2s (tick 4) with 0.6s deadline.
        demands = [
            netflow.StreamDemand(
                demand_id="bg", sync_kind="resume", seat=1, unit_name="G.RunHistory",
                is_shared=True, size_bytes=240 * 1024, release_tick=0, deadline_tick=160,
                priority=netflow.PRIO_BACKGROUND, urgency_weight=1, epoch=1, commit_group="bg",
            ),
            netflow.StreamDemand(
                demand_id="claim", sync_kind="claim", seat=1, unit_name="G.GardenPlots",
                is_shared=True, size_bytes=12 * 1024, release_tick=4, deadline_tick=16,
                priority=netflow.PRIO_COMMIT_SYNC, urgency_weight=40, epoch=2, commit_group="claim",
            ),
        ]
        fifo = netflow.simulate_fifo(demands, cfg)
        mcf = netflow.solve_min_cost_flow(demands, cfg, allow_late=True)
        online = netflow.simulate_online_edf(demands, cfg)

        # FIFO blocks the 12 KB claim behind the 240 KB background (>3000 ms, violates deadline).
        self.assertGreater(fifo.urgent_max_ms, 2500.0)
        self.assertEqual(fifo.deadline_violations, 1)

        # Both MCF and Online EDF deliver the urgent claim well before its 600 ms deadline.
        self.assertLess(mcf.urgent_max_ms, 600.0)
        self.assertEqual(mcf.deadline_violations, 0)
        self.assertLess(online.urgent_max_ms, 600.0)
        self.assertEqual(online.deadline_violations, 0)

    def test_compute_graph_sync_points_loaded(self) -> None:
        syncs = netflow.load_compute_graph_sync_points(ROOT)
        self.assertIn("Sync.HubMerge", syncs["hub"])
        self.assertIn("Sync.Departure", syncs["hub"])
        self.assertIn("RoomEnd.F_Combat01", syncs["combat"])

    def test_benchmark_1_to_4_seats_improvements_and_bounds(self) -> None:
        rows = netflow.run_benchmark(seats_list=(1, 2, 3, 4))
        by_key = {(r["num_seats"], r["policy"]): r for r in rows}

        for k in (1, 2, 3, 4):
            fifo = by_key[(k, "fifo")]
            mcf = by_key[(k, "mcf_opt")]
            online = by_key[(k, "online_edf")]

            # Urgent sync-point latency strictly improved over FIFO
            self.assertLess(online["urgent_p95_ms"], fifo["urgent_p95_ms"], f"seats={k}")
            self.assertLess(mcf["urgent_p95_ms"], fifo["urgent_p95_ms"], f"seats={k}")
            self.assertLessEqual(online["deadline_violations"], fifo["deadline_violations"], f"seats={k}")
            self.assertLessEqual(mcf["deadline_violations"], fifo["deadline_violations"], f"seats={k}")

            # Bandwidth caps respected (online allows at most one bucket ~8.25 KB burst above rate)
            eff_seat_kbps = (netflow.DEFAULT_SEAT_BUDGET_BPS - netflow.DEFAULT_SNAP_BASELINE_BPS) / 1024.0
            eff_agg_kbps = (netflow.DEFAULT_AGG_BUDGET_BPS - netflow.DEFAULT_SNAP_BASELINE_BPS * k) / 1024.0
            self.assertLessEqual(mcf["peak_seat_kbps"], eff_seat_kbps + 0.5, f"mcf seat peak k={k}")
            self.assertLessEqual(mcf["peak_agg_kbps"], eff_agg_kbps + 0.5, f"mcf agg peak k={k}")
            self.assertLessEqual(online["peak_seat_kbps"], eff_seat_kbps + 9.0, f"online seat peak k={k}")
            self.assertLessEqual(online["peak_agg_kbps"], eff_agg_kbps + 9.0 * k, f"online agg peak k={k}")

            # Shared world encode cache savings grow with seat count
            self.assertEqual(fifo["encode_saved_pct"], 0.0)
            if k == 1:
                self.assertEqual(online["encode_saved_pct"], 0.0)
            else:
                self.assertGreater(online["encode_saved_pct"], 30.0, f"seats={k}")
                self.assertAlmostEqual(online["encode_saved_pct"], mcf["encode_saved_pct"], places=1)


if __name__ == "__main__":
    unittest.main()
