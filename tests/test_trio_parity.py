"""Offline test of tools/trio/parity.py on a synthetic trio package (no game)."""

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location("trio_parity", ROOT / "tools" / "trio" / "parity.py")
parity = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(parity)


def view_status(seat: int, err: str, rejected: int = 0, persist: int = 0) -> str:
    return "\n".join([
        "view=2 utc=1",
        f"connection=joined seat={seat}",
        f"ownSeat run=1 local=1,1 authority=1,1 authTick=5 ack=3 err=0.10 errNow=0.10 samples=40 errMedian={err} errP95=0.80 "
        "errMax=1.20 smooth=1 snap=0 pause=0 skipped=0 pausedBy=none blocked=false steady=true threshold=24 deadband=1 "
        "smoothSeconds=0.1 hudLocalHp=50 hudAuthHp=50 hudLocalMhp=50 hudAuthMhp=50 hudLocalMp=0 hudAuthMp=0 hudLocalMmp=0 "
        "hudAuthMmp=0 hudTooltip=x hudWrites=1 hits=0",
        "ownInput run=1 active=false segment=none pad=ok padSeq=9 padApplied=9 sentSeq=9 localLatencyMs=17.0/33.0/40.0/n12 "
        "ackLatencyMs=60.0/80.0/90.0/n12 authLatencyMs=55.0/70.0/75.0/n12 padRefused=none",
        "ownFacing local=10 authority=10 angleErr=0.5 samples=30 angleMedian=0.4 angleP95=2.0 angleMax=3.0 turns=2 turnThreshold=5",
        f"gateRejected total={rejected} StartRoom={rejected}",
        f"gatePersist total={persist}",
        "gatePlatform total=0",
        "gateStart failed=0",
        "viewLocal checked=3 hero=1 puppet=2 native=0 hidden=0 foreign=0 subset=true ownProjSkipped=0 ids=1",
        "viewSend join=1 input=9 refused=none",
        "dmgText seq=7 state=5 own=2 event=0 crit=0 covered=0 noPuppet=0 errors=0 recent=none",
        f"puppet k=h{3 - seat} c=hero n=x labelText=Guest{3 - seat} labelExists=true",
        "ownHero id=40000 labelId=1 labelAttachedTo=40000 labelText=none labelKind=arrow labelExists=true labelDx=0 labelDy=-182",
        "viewStatus=complete",
    ]) + "\n"


class TrioParityTest(unittest.TestCase):
    def build(self, tmp: Path, err2: str = "0.30", persist2: int = 0):
        root = tmp / "package"
        for seat, err, persist in ((1, "0.20", 0), (2, err2, persist2)):
            profile = root / f"guest{seat}" / "profile" / "Hades2Together"
            profile.mkdir(parents=True)
            (profile / "view-status.txt").write_text(view_status(seat, err, persist=persist), encoding="utf-8")
            (root / f"guest{seat}-baseline.json").write_text(json.dumps(
                {"gateRejected": 0, "gatePersist": 0, "gatePlatform": 0, "gateStartFailed": 0}), encoding="utf-8")
        server = root / "server" / "profile" / "Hades2Together"
        server.mkdir(parents=True)
        (server / "status.txt").write_text(
            "OK role=serve players=2 roster=1:Guest1:up,2:Guest2:up\n"
            "roomSync phase=released inst=7 room=F_Combat01 ready=1@100.400,2@100.650 wait=1,2 startedAt=100.000 "
            "startedTick=5 decidedAt=100.650 releasedAt=100.700 releasedTick=9 timedOut=false missing=none reason=all_ready "
            "timeout=10 holds=1 appeared=1@100.1,2@100.1\n", encoding="utf-8")
        (server / "dual-hits-state.txt").write_text(
            "hits installed=true calls=4 hits=4 hurts=0 errors=0 textQueued=4 queueBy=1:queued=2,2:queued=2 text=4 "
            "textBy=1:shown=2,2:shown=2\n", encoding="utf-8")
        bots = tmp / "bots"
        bots.mkdir()
        (bots / "state.json").write_text(json.dumps({"run": "r", "reason": "cleared", "seats": {
            "1": {"hits": 10, "damage": 200, "kills": 2, "presses": 12},
            "2": {"hits": 11, "damage": 220, "kills": 3, "presses": 13}},
            "aim": {"seats": {"1": {"median": 4.0, "p90": 9.0, "fired": 12, "local": {"median": 1.0, "n": 10}},
                              "2": {"median": 5.0, "p90": 10.0, "fired": 13, "local": {"median": 1.5, "n": 11}}}}}),
            encoding="utf-8")
        return root

    def run_parity(self, root: Path, out: Path):
        import io
        from contextlib import redirect_stdout
        buffer = io.StringIO()
        with redirect_stdout(buffer):
            parity.main(["--root", str(root), "--out", str(out)])
        return json.loads(buffer.getvalue())

    def test_equal_seats_pass(self):
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            result = self.run_parity(self.build(tmp), tmp / "table.md")
            self.assertTrue(result["pass"], result["failures"])
            rows = {r[0]: r[1:] for r in result["rows"]}
            self.assertEqual(rows["seat (readback)"], ["1", "2"])
            self.assertEqual(rows["own position error median"], [0.2, 0.3])
            self.assertEqual(rows["input -> authority median (ms)"], [55.0, 55.0])
            self.assertEqual(rows["room barrier ready after start (s)"], [0.4, 0.65])
            self.assertEqual(rows["server damage numbers shown"], [2, 2])
            self.assertEqual(rows["nameplates on other hero"], [1, 1])
            self.assertEqual(rows["own arrow"], [True, True])
            self.assertEqual(rows["view check own"], [True, True])
            self.assertEqual(rows["gate persist since reset"], [0, 0])
            self.assertIn("| 指标 | 席 1（guest1） | 席 2（guest2） |", (tmp / "table.md").read_text(encoding="utf-8"))

    def test_seat_failures_named(self):
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            result = self.run_parity(self.build(tmp, err2="1.70", persist2=3), tmp / "table.md")
            self.assertFalse(result["pass"])
            joined = " ".join(result["failures"])
            self.assertIn("seat 2: own position error median 1.7", joined)
            self.assertIn("seat 2: gatePersist 3 since reset", joined)
            self.assertNotIn("seat 1", joined)


if __name__ == "__main__":
    sys.exit(unittest.main())
