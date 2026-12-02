"""tools/research/serialcheck.py: the D076 runtime checks on hand-made traces
(docs/research/serialcheck.md), and the export through sync_graph."""
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "research"))
import serialcheck as sc  # noqa: E402
import sync_graph as sg  # noqa: E402

PARTITION_TSV = (
    "table\tkey\tpart\tmerge\tof\twhere\twhy\treach\n"
    "GameState.Resources\t*\tpersonal\t\t\ta.lua:1\t钱包\t\n"
    "GameState.Resources\tMixerShadow\tworld\tsum\t\ta.lua:2\t世界库存\t\n"
    "GameState.GardenPlots\t*\tworld\texclusive\t\ta.lua:3\t地块\tmap:Hub_Main\n"
    "GameState.Flags\t*\tworld\tonce\t\ta.lua:4\t标记\t\n"
    "GameState.Seen\t*\tworld\tunion\t\ta.lua:5\t集合\t\n"
    "GameState.Best\t*\tworld\tmax\t\ta.lua:6\t最大\t\n"
    "CurrentRun\t*\tworld\texclusive\t\ta.lua:7\t本夜\t\n"
)


def rd(table, key, saw="init", **kw):
    return dict(table=table, key=key, saw=saw, **kw)


def wr(table, key, base="init", **kw):
    return dict(table=table, key=key, base=base, **kw)


def act(id, name, seat, reads=(), writes=(), segment="Hub_Main", **kw):
    a = {"id": id, "seq": id, "name": name, "seat": seat, "segment": segment,
         "reads": list(reads), "writes": list(writes)}
    a.update(kw)
    return a


def trace(host, actions, events=(), seat=None):
    return {"format": sc.FORMAT, "version": 1, "host": host, "seat": seat, "source": "test",
            "actions": list(actions), "events": list(events)}


class SerialCheckTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        p = Path(cls.tmp.name) / "part.tsv"
        p.write_text(PARTITION_TSV, encoding="utf-8")
        cls.part_path = p
        cls.part = sg.load_partition(p)
        cls.n = 0

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def check(self, *docs):
        paths = []
        for d in docs:
            SerialCheckTest.n += 1
            p = Path(self.tmp.name) / f"t{self.n}.json"
            p.write_text(json.dumps(d), encoding="utf-8")
            paths.append(p)
        _, checker, tdoc, vdoc = sc.run_check(paths, "r", self.part)
        return checker, tdoc, vdoc

    def kinds(self, checker):
        return sorted(v["kind"] for v in checker.violations)

    # ------------------------------------------------------------ serial runs

    def test_authority_serial_claims_are_clean(self):
        # H5 shape: two harvest claims on one plot served one at a time; the
        # second reads the first's write (and is refused by retail's condition)
        c, tdoc, vdoc = self.check(trace("authority", [
            act(1, "Garden.harvest", 1, pos=1, reads=[rd("GameState.GardenPlots", "7")],
                writes=[wr("GameState.GardenPlots", "7"), wr("GameState.Resources", "PlantA", old=0, new=1)]),
            act(2, "Garden.harvest", 2, pos=2, reads=[rd("GameState.GardenPlots", "7", saw="authority#1")],
                result="denied"),
        ]))
        self.assertEqual(self.kinds(c), [])
        self.assertIn(("authority#1", "authority#2"), c.edges)
        self.assertEqual(c.edges[("authority#1", "authority#2")][0]["type"], "wr")
        names = sorted(a["name"] for a in tdoc["actions"])
        self.assertEqual(names, ["r/Garden.harvest@s1", "r/Garden.harvest@s2"])
        self.assertEqual(vdoc["violations"], [])

    def test_personal_keys_are_per_seat(self):
        # both seats write their own wallet entry: no edge between them
        c, _, _ = self.check(trace("authority", [
            act(1, "Wallet.add", 1, pos=1, reads=[rd("GameState.Resources", "MetaCurrency")],
                writes=[wr("GameState.Resources", "MetaCurrency", old=5, new=6)]),
            act(2, "Wallet.add", 2, pos=2, reads=[rd("GameState.Resources", "MetaCurrency")],
                writes=[wr("GameState.Resources", "MetaCurrency", old=1, new=2)]),
        ]))
        self.assertEqual(self.kinds(c), [])
        self.assertEqual(dict(c.edges), {})

    def test_commutative_increments_from_guests_commute(self):
        # H3.5 shape: two guests add to the world inventory locally (sum), the
        # authority reduces both; increments do not order each other
        g1 = trace("guest:1", [act(1, "Craft.add", 1, writes=[wr("GameState.Resources", "MixerShadow", base="pos:0", old=4, new=6)],
                                   commit="pos:1")], seat=1)
        g2 = trace("guest:2", [act(1, "Craft.add", 2, writes=[wr("GameState.Resources", "MixerShadow", base="pos:0", old=4, new=7)],
                                   commit="pos:2")], seat=2)
        au = trace("authority", [
            act(1, "Uplink.reduce", 1, pos=1, writes=[wr("GameState.Resources", "MixerShadow", old=4, new=6)]),
            act(2, "Uplink.reduce", 2, pos=2, writes=[wr("GameState.Resources", "MixerShadow", base="authority#1", old=6, new=9)]),
        ])
        c, _, _ = self.check(au, g1, g2)
        self.assertEqual(self.kinds(c), [])

    # ------------------------------------------------------------ 1. cycle

    def test_lost_update_on_two_guests_is_a_cycle(self):
        # both guests harvest the same plot locally from the same version
        # (the claim gate switched off): r1 r2 w1 w2 -> 1 -> 2 -> 1
        g1 = trace("guest:1", [act(1, "Garden.harvest", 1, checked=True,
                                   reads=[rd("GameState.GardenPlots", "7", saw="pos:3")],
                                   writes=[wr("GameState.GardenPlots", "7", base="pos:3")])], seat=1)
        g2 = trace("guest:2", [act(1, "Garden.harvest", 2, checked=True,
                                   reads=[rd("GameState.GardenPlots", "7", saw="pos:3")],
                                   writes=[wr("GameState.GardenPlots", "7", base="pos:3")])], seat=2)
        au = trace("authority", [act(1, "Garden.plant", 1, pos=3, writes=[wr("GameState.GardenPlots", "7")])])
        c, tdoc, vdoc = self.check(au, g1, g2)
        self.assertEqual(self.kinds(c), ["cycle"])
        v = vdoc["violations"][0]
        self.assertEqual(sorted(v["nodes"]), ["action:r/Garden.harvest@s1", "action:r/Garden.harvest@s2"])
        self.assertIn("conflict:r/Garden.harvest@s1:r/Garden.harvest@s2", v["edges"])
        self.assertTrue(any(s["op"] == "read" for s in v["trace"]))
        # the violation document loads into the graph exporter
        g = sg.build(self.part, [tdoc, vdoc])
        self.assertEqual(len(g["violations"]), 1)

    def test_write_skew_is_a_cycle(self):
        # each reads what the other writes (both exclusive), neither sees the other
        g1 = trace("guest:1", [act(1, "A", 1, checked=True, reads=[rd("CurrentRun", "X", saw="pos:0")],
                                   writes=[wr("CurrentRun", "Y", base="pos:0")])], seat=1)
        g2 = trace("guest:2", [act(1, "B", 2, checked=True, reads=[rd("CurrentRun", "Y", saw="pos:0")],
                                   writes=[wr("CurrentRun", "X", base="pos:0")])], seat=2)
        c, _, _ = self.check(trace("authority", []), g1, g2)
        self.assertEqual(self.kinds(c), ["cycle"])

    # ------------------------------------------------------------ 2. out of bounds

    def test_out_of_bounds_writes(self):
        au = trace("authority", [
            act(1, "Reach", 1, pos=1, segment="Hub_PreRun", writes=[wr("GameState.GardenPlots", "7")]),
            act(2, "Other", 1, pos=2, writes=[wr("GameState.Resources", "MetaCurrency", owner=2)]),
            act(3, "One", 1, pos=3, **{"class": 1}, writes=[wr("GameState.Flags", "f", old=None, new=True)]),
            act(4, "Two", 1, pos=4, **{"class": 2}, writes=[wr("CurrentRun", "Z")]),
            act(5, "Max", 1, pos=5, writes=[wr("GameState.Best", "t", old=9, new=3)]),
            act(6, "Once", 1, pos=6, writes=[wr("GameState.Flags", "g", old=True, new=None)]),
            act(7, "Union", 1, pos=7, writes=[wr("GameState.Seen", "s", old={"keys": ["a", "b"]}, new={"keys": ["a"]})]),
            act(8, "OkMax", 1, pos=8, writes=[wr("GameState.Best", "u", old=3, new=9)]),
        ])
        g1 = trace("guest:1", [act(1, "Local", 1, writes=[wr("CurrentRun", "W", base="pos:0")])], seat=1)
        c, tdoc, vdoc = self.check(au, g1)
        bad = sorted(v["acts"][0].name for v in c.violations)
        self.assertEqual(bad, ["Local", "Max", "Once", "One", "Other", "Reach", "Two", "Union"])
        self.assertTrue(all(v["kind"] == "out_of_bounds_write" for v in c.violations))
        # the reach-breaking write edge is accepted by the exporter as the finding
        reach = next(v for v in vdoc["violations"] if "Reach" in v["nodes"][0])
        self.assertIn("write:r/Reach@s1:GameState.GardenPlots.7", reach["edges"])
        sg.build(self.part, [tdoc, vdoc])

    # ------------------------------------------------------------ 3. missing barrier

    def test_missing_barrier_on_effect_key(self):
        # seat 1 applies vulnerability on the authority (pos 1); seat 2's guest
        # computed its hit from the version before and was committed at pos 2
        au = trace("authority", [
            act(1, "ApplyVulnerable", 1, pos=1, segment="F_Combat01",
                writes=[wr("Unit.Brawler.ActiveEffects", "Vulnerable", kind="effect", part="world", merge="exclusive")]),
            act(2, "Uplink.hit", 2, pos=2, segment="F_Combat01"),
        ])
        g2 = trace("guest:2", [act(1, "Hit", 2, segment="F_Combat01", commit="pos:2",
                                   reads=[rd("Unit.Brawler.ActiveEffects", "Vulnerable", saw="pos:0", kind="effect",
                                             part="world", merge="exclusive")])], seat=2)
        c, _, _ = self.check(au, g2)
        self.assertEqual(self.kinds(c), ["missing_barrier"])
        # the same read made after seeing the write: a fence, no violation
        g2ok = trace("guest:2", [act(1, "Hit", 2, segment="F_Combat01", commit="pos:2",
                                     reads=[rd("Unit.Brawler.ActiveEffects", "Vulnerable", saw="pos:1", kind="effect",
                                               part="world", merge="exclusive")])], seat=2)
        c, tdoc, _ = self.check(au, g2ok)
        self.assertEqual(self.kinds(c), [])
        self.assertEqual([(f["from"], f["to"]) for f in tdoc["fences"]],
                         [("r/ApplyVulnerable@s1", "r/Hit@s2")])
        # or with a version-checked commit
        g2chk = trace("guest:2", [act(1, "Hit", 2, segment="F_Combat01", commit="pos:2", checked=True,
                                      reads=[rd("Unit.Brawler.ActiveEffects", "Vulnerable", saw="pos:0", kind="effect",
                                                part="world", merge="exclusive")])], seat=2)
        c, _, _ = self.check(au, g2chk)
        self.assertEqual(self.kinds(c), [])

    # ------------------------------------------------------------ 4. visibility

    def test_uncommitted_and_display_reads(self):
        au = trace("authority", [act(1, "Publish", None, pos=1, writes=[wr("GameState.Flags", "f", old=None, new=True)])],
                   events=[{"ev": "publish", "seat": 1, "v": 5, "pos": 1}])
        g1 = trace("guest:1", [
            act(1, "Judge", 1, reads=[rd("GameState.Flags", "f", saw="ver:1:5", uncommitted=True)]),
            act(2, "Aim", 1, reads=[rd("Display.Seat2", "position", layer="display")],
                writes=[wr("GameState.Resources", "MetaCurrency", old=1, new=2)]),
            act(3, "Look", 1, reads=[rd("Display.Seat2", "position", layer="display")]),
        ], seat=1)
        c, tdoc, vdoc = self.check(au, g1)
        self.assertEqual(self.kinds(c), ["uncommitted_visible", "uncommitted_visible"])
        self.assertEqual(sorted(v["acts"][0].name for v in c.violations), ["Aim", "Judge"])
        # the ver: ref resolved through the authority's publish event
        self.assertIn(("authority#1", "guest:1#1"), c.edges)

    def test_unresolved_version_is_a_writerless_version(self):
        c, _, _ = self.check(trace("guest:1", [act(1, "X", 1, reads=[rd("CurrentRun", "X", saw="ver:1:9")])], seat=1))
        self.assertEqual(self.kinds(c), [])
        self.assertGreater(c.V.unresolved, 0)
        with self.assertRaises(sc.TraceError):  # a writer ref must name a write
            self.check(trace("authority", [act(1, "Y", 1, pos=1, reads=[rd("CurrentRun", "X", saw="authority#7")])]))

    def test_uplink_reduction_is_the_batch_committed(self):
        # H3.5 shape: guest 1 writes its personal key and a commutative increment locally,
        # sends them up (batch committed at pos 2); guest 1 later reads the reduced state
        # (ver at pos 3). No cycle: the reduction is the batch's write, not a rival version.
        au = trace("authority", [
            act(1, "Uplink.apply", 2, pos=1, writes=[wr("GameState.Resources", "MixerShadow", base="init", merge="sum", part="world")]),
            act(2, "Uplink.apply", 1, pos=2, writes=[wr("GameState.Resources", "MetaCurrency", base="init", owner=1),
                                                     wr("GameState.Resources", "MixerShadow", base="authority#1", merge="sum", part="world")])],
            events=[{"ev": "publish", "seat": 1, "v": 1, "pos": 0}, {"ev": "publish", "seat": 1, "v": 2, "pos": 2},
                    {"ev": "uplink", "seat": 1, "v": 1, "pos": 2}])
        g1 = trace("guest:1", [
            act(1, "Load", 1, commit="upl:1:1", reads=[rd("GameState.Resources", "MixerShadow", saw="ver:1:1", merge="sum", part="world")],
                writes=[wr("GameState.Resources", "MetaCurrency", base="ver:1:1", owner=1)]),
            act(2, "Uplink.send", 1, commit="upl:1:1", writes=[wr("GameState.Resources", "MetaCurrency", base="guest:1#1", owner=1),
                                                                  wr("GameState.Resources", "MixerShadow", base="ver:1:1", merge="sum", part="world")]),
            act(3, "Load", 1, reads=[rd("GameState.Resources", "MetaCurrency", saw="ver:1:2", owner=1),
                                     rd("GameState.Resources", "MixerShadow", saw="ver:1:2", merge="sum", part="world")]),
        ], seat=1)
        c, _, _ = self.check(au, g1)
        self.assertEqual(self.kinds(c), [])
        apply1 = next(a for a in c.actions if a.gid == "authority#2")
        self.assertEqual(next(w for w in apply1.writes if w.key == "MetaCurrency").ref, "guest:1#2")

    def test_guest_uplink_commit_and_local_exclusive_harvests(self):
        # H5 with the claim switched off: both guests harvest the plot locally from the
        # version they hold (an exclusive write without a request): out of bounds, and a cycle
        au = trace("authority", [act(1, "Garden.ripe", None, pos=1, writes=[wr("GameState.GardenPlots", "7")]),
                                 act(2, "Uplink.apply", 1, pos=2, writes=[wr("GameState.Resources", "PlantA", base="init")]),
                                 act(3, "Uplink.apply", 2, pos=3, writes=[wr("GameState.Resources", "PlantA", base="init")])],
                   events=[{"ev": "publish", "seat": 1, "v": 4, "pos": 1}, {"ev": "publish", "seat": 2, "v": 6, "pos": 1},
                           {"ev": "uplink", "seat": 1, "v": 1, "pos": 2}, {"ev": "uplink", "seat": 2, "v": 1, "pos": 3}])
        g1 = trace("guest:1", [act(1, "UseGardenPlot", 1, commit="upl:1:1", reads=[rd("GameState.GardenPlots", "7", saw="ver:1:4")],
                                   writes=[wr("GameState.GardenPlots", "7", base="ver:1:4")])], seat=1)
        g2 = trace("guest:2", [act(1, "UseGardenPlot", 2, commit="upl:2:1", reads=[rd("GameState.GardenPlots", "7", saw="ver:2:6")],
                                   writes=[wr("GameState.GardenPlots", "7", base="ver:2:6")])], seat=2)
        c, tdoc, vdoc = self.check(au, g1, g2)
        self.assertEqual(self.kinds(c), ["cycle", "out_of_bounds_write", "out_of_bounds_write"])
        guests = [a for a in c.actions if a.host != "authority"]
        self.assertEqual(sorted(a.commit_pos for a in guests), [2, 3])
        self.assertEqual(c.V.unresolved, 0)
        sg.build(self.part, [tdoc, vdoc])

    def test_cli_expect(self):
        p = Path(self.tmp.name) / "cli.json"
        p.write_text(json.dumps(trace("authority", [act(1, "One", 1, pos=1, **{"class": 1},
                                                        writes=[wr("GameState.Flags", "f", old=None, new=True)])])),
                     encoding="utf-8")
        out = Path(self.tmp.name) / "out"
        base = [sys.executable, str(ROOT / "tools/research/serialcheck.py"), str(p), "--run", "cli",
                "--partition", str(self.part_path), "--trace-out", str(out / "t.json"),
                "--violations-out", str(out / "v.json"), "--report", str(out / "r.md")]
        self.assertEqual(subprocess.run(base, capture_output=True).returncode, 1)
        self.assertEqual(subprocess.run(base + ["--expect", "out_of_bounds_write"], capture_output=True).returncode, 0)
        g = subprocess.run([sys.executable, str(ROOT / "tools/research/sync_graph.py"), "--partition", str(self.part_path),
                            "--trace", str(out / "t.json"), "--violations", str(out / "v.json"), "--out", str(out / "g.json")],
                           capture_output=True, text=True)
        self.assertEqual(g.returncode, 0, g.stderr)
        self.assertEqual(len(json.loads((out / "g.json").read_text(encoding="utf-8"))["violations"]), 1)
        self.assertIn("越界写", (out / "r.md").read_text(encoding="utf-8"))


class LiveRunsTest(unittest.TestCase):
    """The committed live traces (tools/research/serialcheck_runs, live run 6) give
    their recorded verdicts again, and the showcase graph built from them validates."""

    def test_live_runs_and_page(self):
        import serialcheck_page as page
        with tempfile.TemporaryDirectory() as tmp:
            graph, errors = page.build(Path(tmp))
            self.assertEqual(errors, [])
            self.assertEqual(sg.validate(graph), [])
            self.assertFalse(graph["meta"]["sample"])
            kinds = sorted({v["kind"] for v in graph["violations"]})
            self.assertEqual(kinds, ["cycle", "out_of_bounds_write", "uncommitted_visible"])
            hosts = {s.split(":")[0] for v in graph["violations"] for step in v["trace"] for s in [str(step.get("host", ""))]}
            self.assertIn("guest", hosts)  # the hub runs' violations come from the guests' traces
            names = {n["name"] for n in graph["nodes"] if n["kind"] == "action"}
            self.assertTrue(any(n.startswith("L2/") for n in names))
            self.assertTrue(any(n.startswith("p2/") for n in names))
            self.assertTrue(any(n.startswith("hub-h5/") for n in names))
            self.assertIn("读集不完整", (Path(tmp) / "L2-report.md").read_text(encoding="utf-8"))
            out = Path(tmp) / "site"
            self.assertEqual(page.main(["--site", str(out)]), 0)
            node = shutil.which("node")
            if node:
                r = subprocess.run([node, str(ROOT / "tools/research/sync_graph/check_page.mjs"), str(out)],
                                   capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
