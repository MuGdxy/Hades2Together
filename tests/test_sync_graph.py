"""tools/research/sync_graph.py: schema, endpoints, class rule, conflict edges (D070/D071)."""
import copy
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "research"))
import sync_graph as sg  # noqa: E402

PARTITION_TSV = (
    "table\tkey\tpart\tmerge\tof\twhere\twhy\n"
    "G.Mine\t*\tpersonal\t\t\ta.lua:1\t个人\n"
    "G.Count\t*\tworld\tsum\t\ta.lua:2\t计数\n"
    "G.Flag\t*\tworld\tonce\t\ta.lua:3\t标记\n"
    "G.Plot\t*\tworld\texclusive\t\ta.lua:4\t地块\n"
    "G\tSpecial\tworld\texclusive\t\ta.lua:5\t键级覆盖\n"
    "G\t*\tpersonal\t\t\ta.lua:6\t表级默认\n"
    "R\t*\tderived\t\t\ta.lua:7\t派生\n"
)


def action(name, reads=(), writes=(), **kw):
    a = {"name": name, "label": name, "desc": "d", "area": "hub", "where": "x.lua:1",
         "serial": "理由", "reads": [{"table": t, "key": k} for t, k in reads],
         "writes": [{"table": t, "key": k} for t, k in writes]}
    a.update(kw)
    return a


class SyncGraphTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        p = Path(cls.tmp.name) / "part.tsv"
        p.write_text(PARTITION_TSV, encoding="utf-8")
        cls.part = sg.load_partition(p)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def graph(self, actions, barriers=()):
        return sg.build(self.part, [{"source": "t", "actions": actions, "barriers": list(barriers)}])

    def cls(self, g, name):
        return next(n for n in g["nodes"] if n["id"] == f"action:{name}")["class"]

    def test_class_rule(self):
        g = self.graph([
            action("p", writes=[("G.Mine", "a"), ("R", "x")]),
            action("p2", writes=[("G", "Other")]),
            action("c", writes=[("G.Mine", "a"), ("G.Count", "k"), ("G.Flag", "f")]),
            action("x", writes=[("G.Count", "k"), ("G.Plot", "1")]),
            action("k", writes=[("G", "Special")]),
            action("u", writes=[("Unlisted", "q")]),
            action("r", reads=[("G.Plot", "1")], writes=[("G.Mine", "a")]),
            action("none"),
        ])
        self.assertEqual(
            {n: self.cls(g, n) for n in ("p", "p2", "c", "x", "k", "u", "r", "none")},
            {"p": 1, "p2": 1, "c": 2, "x": 3, "k": 3, "u": 3, "r": 1, "none": 1})
        self.assertEqual(sg.validate(g), [])

    def test_declared_class_mismatch_rejected(self):
        with self.assertRaises(sg.GraphError):
            self.graph([action("c", writes=[("G.Count", "k")], **{"class": 1})])

    def test_edges_and_endpoints(self):
        g = self.graph([action("a", reads=[("G.Flag", "f")], writes=[("G.Mine", "m")])],
                       barriers=[{"name": "B", "label": "屏障", "actions": ["a"]}])
        ids = {n["id"] for n in g["nodes"]}
        for e in g["edges"]:
            self.assertIn(e["from"], ids)
            self.assertIn(e["to"], ids)
            self.assertTrue(e["desc"])
        kinds = {e["kind"]: (e["from"], e["to"]) for e in g["edges"]}
        self.assertEqual(kinds["read"], ("state:G.Flag.f", "action:a"))
        self.assertEqual(kinds["write"], ("action:a", "state:G.Mine.m"))
        self.assertEqual(kinds["barrier"], ("sync:B", "action:a"))

    def test_barrier_to_unknown_action_rejected(self):
        with self.assertRaises(sg.GraphError):
            self.graph([action("a")], barriers=[{"name": "B", "actions": ["nope"]}])

    def test_conflict_edges(self):
        g = self.graph([
            action("w1", writes=[("G.Plot", "1")]),
            action("w2", writes=[("G.Plot", "1")]),
            action("r1", reads=[("G.Plot", "1")]),
            action("r2", reads=[("G.Plot", "1")]),
            action("c1", writes=[("G.Count", "k")]),
            action("c2", writes=[("G.Count", "k")]),
        ])
        conf = {e["id"]: e["types"] for e in g["edges"] if e["kind"] == "conflict"}
        self.assertEqual(conf, {
            "conflict:r1:w1": ["读-写"], "conflict:r1:w2": ["读-写"],
            "conflict:r2:w1": ["读-写"], "conflict:r2:w2": ["读-写"],
            "conflict:w1:w2": ["写-写"],
        })
        node = {n["id"]: n for n in g["nodes"]}
        self.assertEqual(node["action:w1"]["self_conflict"], ["state:G.Plot.1"])
        self.assertNotIn("self_conflict", node["action:r1"])

    def test_missing_serial_is_flagged(self):
        a = action("a")
        del a["serial"]
        n = next(n for n in self.graph([a])["nodes"] if n["kind"] == "action")
        self.assertTrue(n["serial_pending"])
        self.assertTrue(n["serial"].startswith("待补"))

    def test_validate_catches_tampering(self):
        g = self.graph([action("c", writes=[("G.Count", "k")])])
        bad = copy.deepcopy(g)
        next(n for n in bad["nodes"] if n["kind"] == "action")["class"] = 1
        self.assertTrue(any("write set gives 2" in e for e in sg.validate(bad)))
        bad = copy.deepcopy(g)
        bad["edges"][0]["to"] = "state:nope"
        self.assertTrue(any("endpoint missing" in e for e in sg.validate(bad)))
        bad = copy.deepcopy(g)
        next(n for n in bad["nodes"] if n["kind"] == "state")["merge"] = None
        self.assertTrue(any("needs merge" in e for e in sg.validate(bad)))
        bad = copy.deepcopy(g)
        bad["edges"][0]["kind"] = "read"
        self.assertTrue(any("read edge joins action->state" in e for e in sg.validate(bad)))

    def test_partition_rejects_world_without_merge(self):
        p = Path(self.tmp.name) / "bad.tsv"
        p.write_text("table\tkey\tpart\tmerge\nG.X\t*\tworld\t\n", encoding="utf-8")
        with self.assertRaises(sg.GraphError):
            sg.load_partition(p)

    def test_lookup_falls_back_to_parent_and_scalar_spelling(self):
        g = self.graph([
            action("a", writes=[("R.Sub.Deep", "k")]),   # R * derived
            action("b", writes=[("G", "Special")]),       # G.Special * exclusive
            action("c", writes=[("G.Special", "*")]),     # same state, perseat spelling
        ])
        node = {n["id"]: n for n in g["nodes"]}
        self.assertEqual(node["state:R.Sub.Deep.k"]["partition"], "derived")
        self.assertIn("state:G.Special.*", node)
        self.assertNotIn("state:G.Special", node)
        self.assertEqual((self.cls(g, "a"), self.cls(g, "b"), self.cls(g, "c")), (1, 3, 3))

    def test_display_layer_ignored_for_class_and_conflict(self):
        mine = {"table": "Disp.Pos", "key": "*", "part": "display", "reach": "display"}
        a = action("walk1", writes=[("G.Count", "k")])
        a["writes"].append(mine)
        b = action("walk2", reads=[("G.Mine", "x")])
        b["writes"] = [dict(mine)]
        g = self.graph([a, b])
        st = next(n for n in g["nodes"] if n["id"] == "state:Disp.Pos.*")
        self.assertEqual((st["layer"], st["partition"], st["reach"]), ("display", "personal", "personal"))
        self.assertEqual((self.cls(g, "walk1"), self.cls(g, "walk2")), (2, 1))
        self.assertFalse([e for e in g["edges"] if e["kind"] == "conflict"])
        p = Path(self.tmp.name) / "disp.tsv"
        p.write_text("table\tkey\tpart\tmerge\treach\tlayer\nD.Seat\tpos\tdisplay\t\tdisplay\tdisplay\n", encoding="utf-8")
        row = sg.load_partition(p)[("D.Seat", "pos")]
        self.assertEqual((row["part"], row["layer"], row["reach"]), ("personal", "display", "personal"))

    def test_map_reach_only_from_its_segment(self):
        plot = {"table": "G.Plot", "key": "1", "reach": "map:Hub_Main"}
        a = action("plant", segment="Hub_Main")
        a["writes"] = [plot]
        self.assertEqual(sg.validate(self.graph([a])), [])
        b = action("far", segment="Hub_PreRun")
        b["reads"] = [dict(plot)]
        with self.assertRaises(sg.GraphError) as cm:
            self.graph([a, b])
        self.assertIn("D073", str(cm.exception))

    def test_segments_ordered_by_sync_chain(self):
        tr = {"source": "t",
              "segments": [{"name": "C", "label": "丙"}, {"name": "B"}, {"name": "A", "label": "甲"}],
              "actions": [action("x", segment="A"), action("y", segment="B"), action("z", segment="C")],
              "barriers": [{"name": "s1", "segments": ["A", "B"], "actions": ["x"]},
                           {"name": "s2", "segments": ["B", "C"], "actions": ["y"]}]}
        g = sg.build(self.part, [tr])
        self.assertEqual([s["id"] for s in g["meta"]["segments"]], ["A", "B", "C"])
        self.assertEqual(g["meta"]["segments"][0]["label"], "甲")
        sync = next(n for n in g["nodes"] if n["id"] == "sync:s1")
        self.assertEqual(sync["segments"], ["A", "B"])

    def test_fence_edges(self):
        tr = {"source": "t", "actions": [action("w"), action("r")],
              "fences": [{"from": "w", "to": "r", "table": "Unit.X.ActiveEffects", "key": "Vulnerable"}]}
        g = sg.build(self.part, [tr])
        f = [e for e in g["edges"] if e["kind"] == "fence"]
        self.assertEqual([(e["from"], e["to"], e["key"]) for e in f], [("action:w", "action:r", "Vulnerable")])
        tr["fences"][0]["to"] = "nope"
        with self.assertRaises(sg.GraphError):
            sg.build(self.part, [tr])

    def test_violations_layer(self):
        tr = {"source": "t", "actions": [action("w1", writes=[("G.Plot", "1")]), action("w2", writes=[("G.Plot", "1")])],
              "violations": [{"kind": "cycle", "nodes": ["w1", "action:w2"], "edges": ["conflict:w1:w2"],
                              "desc": "环", "trace": [{"seq": 1, "seat": 1, "action": "w1", "op": "commit"}]}]}
        g = sg.build(self.part, [tr])
        v = g["violations"]
        self.assertEqual([(x["id"], x["kind"], x["nodes"]) for x in v],
                         [("violation:1", "cycle", ["action:w1", "action:w2"])])
        self.assertEqual(g["meta"]["counts"]["violations"], 1)
        for bad in ({"kind": "nope"}, {"edges": ["conflict:x:y"]}, {"nodes": ["ghost"]}, {"desc": ""}):
            t2 = copy.deepcopy(tr)
            t2["violations"][0].update(bad)
            with self.assertRaises(sg.GraphError):
                sg.build(self.part, [t2])

    def test_sample_cli(self):
        out = Path(self.tmp.name) / "graph.json"
        r = subprocess.run([sys.executable, str(ROOT / "tools/research/sync_graph.py"), "--out", str(out)],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        g = json.loads(out.read_text(encoding="utf-8"))
        self.assertTrue(g["meta"]["sample"])
        self.assertTrue(all(n["sample"] for n in g["nodes"]))
        self.assertEqual(sg.validate(g), [])
        acts = [n for n in g["nodes"] if n["kind"] == "action"]
        self.assertEqual({n["class"] for n in acts}, {1, 2, 3})
        self.assertFalse(any(n["serial_pending"] for n in acts))
        self.assertTrue(any(e["kind"] == "conflict" for e in g["edges"]))
        r = subprocess.run([sys.executable, str(ROOT / "tools/research/sync_graph.py"), "--check", str(out)],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_mem_fence_and_combat_trace(self):
        tr = {
            "source": "t",
            "actions": [
                {**action("w"), "mem_fence": True, "mem_fence_role": "writer", "mem_fence_keys": ["Unit.Mage.ActiveEffects.BurnEffect"]},
                {**action("r"), "mem_fence": True, "mem_fence_role": "reader", "mem_fence_keys": ["Unit.Mage.ActiveEffects.BurnEffect"]},
            ],
            "fences": [{"from": "w", "to": "r", "table": "Unit.Mage.ActiveEffects", "key": "BurnEffect", "mem_fence": True}],
        }
        g = sg.build(self.part, [tr])
        self.assertEqual(sg.validate(g), [])
        nw = next(n for n in g["nodes"] if n["id"] == "action:w")
        nr = next(n for n in g["nodes"] if n["id"] == "action:r")
        fe = next(e for e in g["edges"] if e["kind"] == "fence")
        self.assertTrue(nw["mem_fence"])
        self.assertEqual(nw["mem_fence_role"], "writer")
        self.assertEqual(nr["mem_fence_role"], "reader")
        self.assertEqual(nw["mem_fence_keys"], ["Unit.Mage.ActiveEffects.BurnEffect"])
        self.assertTrue(fe["mem_fence"])

        combat_path = ROOT / "tools/research/combat_trace.json"
        if combat_path.exists():
            part = sg.load_partition(ROOT / "tools/research/seat_state.tsv")
            ctrace = json.loads(combat_path.read_text(encoding="utf-8"))
            cg = sg.build(part, [ctrace])
            self.assertEqual(sg.validate(cg), [])
            acts = [n for n in cg["nodes"] if n["kind"] == "action"]
            self.assertEqual(len(acts), 24)
            self.assertTrue(any(n.get("mem_fence") for n in acts))
            fences = [e for e in cg["edges"] if e["kind"] == "fence" and e.get("mem_fence")]
            self.assertGreaterEqual(len(fences), 5)


if __name__ == "__main__":
    unittest.main()
