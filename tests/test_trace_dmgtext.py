"""trace dmgtext (tools/trace/trace.py): guest damage numbers vs the hp drops
of the authority trace (docs/guest-view.md, damage numbers)."""

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools" / "trace"))
import trace as tracetool  # noqa: E402


def snap(tick, unit_hp, own_hp, inst=1, al=True, parts=None):
    unit = {"k": f"{inst}:9", "c": "unit", "n": "Brawler", "x": 0.0, "y": 0.0, "hp": unit_hp, "mhp": 255, "al": al}
    own = {"k": f"{inst}:4", "c": "hero", "n": "_PlayerUnit", "s": 2, "x": 1.0, "y": 2.0, "hp": 99}
    msg = {"t": "snap2", "v": 2, "tick": tick, "time": tick * 0.05, "room": {"name": "A", "inst": inst, "exits": False, "combat": True},
           "ack": [0, 0], "hud": [False, {"hp": own_hp, "mhp": 30, "mp": 0, "mmp": 0}], "ents": [unit, own]}
    return msg


class DmgText(unittest.TestCase):
    def run_check(self, snaps, lines):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "t.h2ttrace"
            tracetool.write_trace(trace, 2, snaps[0]["tick"], 2, [(i * 50, s) for i, s in enumerate(snaps)])
            log = Path(tmp) / "view-dmgtext.tsv"
            log.write_text("\n".join(lines) + "\n", encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = tracetool.dmgtext(SimpleNamespace(trace=str(trace), log=str(log), seat=None, from_tick=None, to_tick=None))
            return code, json.loads(out.getvalue())

    def snaps(self):
        # Unit 255 -> 235 (t11) -> 175 (t13) -> dead 0 (t15) -> dead; own 30 -> 26 (t12); new room at t17 (no baseline).
        rows = [(10, 255, 30), (11, 235, 30), (12, 235, 26), (13, 175, 26), (14, 175, 26)]
        snaps = [snap(t, u, o) for t, u, o in rows]
        snaps += [snap(15, 0, 26, al=False), snap(16, 0, 26, al=False)]
        snaps += [snap(17, 100, 12, inst=2), snap(18, 100, 12, inst=2)]
        return snaps

    def good(self):
        return ["view\t1\t1:9\t11\t20\tstate\t0\t900", "call\tDisplayDamageText\t900\t20\t0\t1.0",
                "view\t2\town\t12\t4\town\t0\t40000", "call\tDisplayPlayerDamageText\t40000\t4\t0\t1.1",
                "view\t3\t1:9\t13\t60\tstate\t1\t900", "call\tDisplayDamageText\t900\t60\t1\t1.2",
                "view\t4\t1:9\t15\t175\tstate\t0\t900", "call\tDisplayDamageText\t900\t175\t0\t1.3",
                "view\t5\t2:9\t18\t0\tstate\t0\t901"][:-1]

    def test_every_drop_once_with_its_amount(self):
        code, r = self.run_check(self.snaps(), self.good())
        self.assertEqual(code, 0, r)
        self.assertEqual(r["expectedDrops"], 4)
        self.assertEqual(r["expectedOwn"], 1)
        self.assertTrue(r["callsEqualViews"])

    def test_missing_wrong_duplicate_and_extra_fail(self):
        lines = self.good()
        code, r = self.run_check(self.snaps(), [l for l in lines if "\t13\t" not in l])
        self.assertEqual(code, 1); self.assertEqual(r["missing"], ["1:9@13:60"])
        code, r = self.run_check(self.snaps(), [l.replace("\t20\tstate", "\t21\tstate") for l in lines])
        self.assertEqual(r["wrongAmount"], ["1:9@11:21.0!=20"])
        code, r = self.run_check(self.snaps(), lines + ["view\t9\t1:9\t11\t20\tstate\t0\t900", "call\tDisplayDamageText\t900\t20\t0\t2"])
        self.assertEqual(r["duplicates"], ["1:9@11"])
        code, r = self.run_check(self.snaps(), lines + ["view\t9\t2:9\t17\t75\tstate\t0\t901", "call\tDisplayDamageText\t901\t75\t0\t2"])
        self.assertEqual(r["extra"], ["2:9@17"], "a room change is no drop")
        code, r = self.run_check(self.snaps(), lines + ["view\t9\t1:9\t14\t3\tevent\t0\t900"])
        self.assertFalse(r["callsEqualViews"]); self.assertEqual(code, 1)

    def test_parts_are_joined(self):
        snaps = []
        for s in self.snaps():
            unit, own = s["ents"]
            a, b = dict(s, ents=[unit], parts=2, part=1), dict(s, ents=[own], parts=2, part=2)
            snaps += [a, b]
        joined = tracetool.whole_snapshots([(0, b"", s) for s in snaps])
        self.assertEqual(len(joined), 9)
        self.assertEqual(len(joined[0]["ents"]), 2)


if __name__ == "__main__":
    unittest.main()
