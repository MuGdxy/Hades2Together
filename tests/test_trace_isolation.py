"""view check (tools/trace/trace.py): D040 isolation assertions on a status readback."""

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_trace_labels import ISOLATED, snap2, tracetool  # noqa: E402

BASE = ["view renderTime=1.0 renderTick=10",
        "puppet k=1:3 c=hero n=_PlayerUnit id=900001 gexists=true gx=5.00 gy=6.00 ga=none clip=MelinoeIdle"]


def ev2(*events):
    return {"t": "ev2", "v": 2, "tick": 9, "list": list(events)}


class IsolationCheck(unittest.TestCase):
    def run_check(self, lines, extra=()):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "t.h2ttrace"
            records = [(0, snap2()), *[(0, r) for r in extra]]
            tracetool.write_trace(trace, 2, 10, 2, records)
            path = Path(tmp) / "status.txt"
            path.write_text("\n".join(lines), encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = tracetool.check(SimpleNamespace(trace=str(trace), status=str(path)))
            return code, json.loads(out.getvalue())

    def test_clean_session_passes(self):
        code, result = self.run_check(BASE + ISOLATED)
        self.assertEqual(code, 0, result["failures"])
        self.assertEqual(result["isolation"]["local"]["subset"], "true")

    def test_foreign_local_object_fails(self):
        lines = BASE + [l.replace("foreign=0 subset=true", "foreign=1 subset=false").replace("ids=none", "ids=5001:LobAmmoPack:LootObjects")
                        for l in ISOLATED]
        code, result = self.run_check(lines)
        self.assertEqual(code, 1)
        self.assertTrue(any("LobAmmoPack" in f for f in result["failures"]))

    def test_missing_readback_and_persist_attempt_fail(self):
        lines = BASE + [l.replace("SaveCheckpoint=0 total=0", "SaveCheckpoint=1 total=1") for l in ISOLATED if not l.startswith("viewLocal")]
        code, result = self.run_check(lines)
        self.assertEqual(code, 1)
        text = " ".join(result["failures"])
        self.assertIn("no viewLocal line", text)
        self.assertIn("gatePersist total 1", text)

    def test_own_projectile_is_not_expected_as_puppet(self):
        own = {"k": "proj", "p": "1:4#1", "n": "ProjectileLob", "o": "1:4", "x": 0, "y": 0}
        peer = {"k": "proj", "p": "1:3#1", "n": "ProjectileLob", "o": "1:3", "x": 0, "y": 0}
        lines = BASE + ["puppet k=1:3#1 c=proj n=ProjectileLob id=900005 gexists=true gx=0 gy=0 ga=none clip=x"] + ISOLATED
        code, result = self.run_check(lines, extra=[ev2(own, peer)])
        self.assertEqual(result["projectiles"]["expected"], ["1:3#1"])
        self.assertEqual(code, 0, result["failures"])


if __name__ == "__main__":
    unittest.main()
