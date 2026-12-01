"""tools/trace/trace.py own seat assertions (view check own)."""

from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("trace_tool", ROOT / "tools" / "trace" / "trace.py")
trace = importlib.util.module_from_spec(spec)
spec.loader.exec_module(trace)

LINE = ("ownSeat run=1 local=10.0,20.0 authority=12.0,20.0 authTick=5 ack=4 err=2.00 errNow={err} samples=9 "
        "errMedian=1.00 errP95=2.00 errMax=3.00 smooth=2 snap=0 pause=0 skipped=0 pausedBy=none blocked=false "
        "steady={steady} threshold=96 deadband=4 smoothSeconds=0.1 hudLocalHp={hp} hudAuthHp=23 hudLocalMhp=30 "
        "hudAuthMhp=30 hudLocalMp=50 hudAuthMp=50 hudLocalMmp=50 hudAuthMmp={mmp} hudTooltip=23 hudWrites=2 hits=1")


def check(**kw):
    values = {"err": "2.00", "steady": "true", "hp": "23", "mmp": "50"}
    values.update(kw)
    return trace.own_check(trace.parse_status(LINE.format(**values)))


class OwnCheckTest(unittest.TestCase):
    def test_pass_in_steady_state(self):
        result, failures = check()
        self.assertEqual(failures, [])
        self.assertTrue(result["pass"])

    def test_error_above_threshold_fails(self):
        _, failures = check(err="120.50")
        self.assertTrue(any("120.50 > threshold 96" in f for f in failures), failures)

    def test_not_steady_fails(self):
        _, failures = check(steady="false")
        self.assertTrue(any("not steady" in f for f in failures), failures)

    def test_hud_mismatch_fails(self):
        _, failures = check(hp="30")
        self.assertTrue(any("hp local 30 != authority 23" in f for f in failures), failures)

    def test_no_own_line(self):
        self.assertEqual(trace.own_check(trace.parse_status("view rate=1")), (None, []))


if __name__ == "__main__":
    unittest.main()
