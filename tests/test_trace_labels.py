"""view check (tools/trace/trace.py): seat label assertions on a status readback."""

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

HEROES = [{"id": 40211, "playerId": 1, "displayName": "Host", "connected": True, "alive": True, "x": 0, "y": 0},
          {"id": 40212, "playerId": 2, "displayName": "Guest Two", "connected": True, "alive": True, "x": 0, "y": 0}]


def snap2():
    return {"t": "snap2", "v": 2, "tick": 10, "time": 1.0, "room": {"name": "A", "inst": 1, "exits": False, "combat": False},
            "ack": [0, 0], "hud": [False, False],
            "ents": [{"k": "1:3", "c": "hero", "n": "_PlayerUnit", "s": 1, "x": 5.0, "y": 6.0},
                     {"k": "1:4", "c": "hero", "n": "_PlayerUnit", "s": 2, "x": 1.0, "y": 2.0}]}


def status(peer_label, own_label):
    return "\n".join([
        "view renderTime=1.0 renderTick=10",
        "puppet k=1:3 c=hero n=_PlayerUnit id=900001 gexists=true gx=5.00 gy=6.00 ga=none clip=MelinoeIdle " + peer_label,
        "ownHero id=40000 " + own_label,
    ] + ISOLATED)


# D040 readbacks of a clean guest session (tools/trace/trace.py isolation()).
ISOLATED = [
    "gatePlatform UnlockAchievement=0 SetRichPresence=0 total=0",
    "gatePersist RequestSave=0 SaveCheckpoint=0 total=0",
    "viewLocal checked=1 hero=1 puppet=0 native=0 hidden=0 foreign=0 subset=true ownProjSkipped=0 ids=none",
    "viewSend hello=1 in=40 roomReady=1 refused=none",
]


GOOD_PEER = "labelId=900002 labelAttachedTo=900001 labelText=Host labelKind=label labelExists=true labelDx=0.00 labelDy=-164.00"
GOOD_OWN = "labelId=900003 labelAttachedTo=40000 labelText=Guest%20Two labelKind=arrow labelExists=true labelDx=0.00 labelDy=-182.00"


class TraceLabelCheck(unittest.TestCase):
    def run_check(self, text, with_names=True):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "t.h2ttrace"
            records = [(0, {"t": "snap", "tick": 10, "heroes": HEROES, "enemies": []})] if with_names else []
            records.append((0, snap2()))
            tracetool.write_trace(trace, 2, 10, 2, records)
            path = Path(tmp) / "status.txt"
            path.write_text(text, encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = tracetool.check(SimpleNamespace(trace=str(trace), status=str(path)))
            return code, json.loads(out.getvalue())

    def test_every_hero_has_its_label(self):
        code, result = self.run_check(status(GOOD_PEER, GOOD_OWN))
        self.assertEqual(code, 0, result["failures"])
        self.assertEqual([r["name"] for r in result["labels"]], ["Host", "Guest Two"])

    def test_wrong_text_target_and_missing(self):
        bad_peer = GOOD_PEER.replace("labelText=Host", "labelText=Other").replace("labelAttachedTo=900001", "labelAttachedTo=7")
        code, result = self.run_check(status(bad_peer, "labelId=none labelAttachedTo=none labelText=none labelKind=none"))
        self.assertEqual(code, 1)
        text = " ".join(result["failures"])
        self.assertIn("label attached to 7 != 900001", text)
        self.assertIn("'Other' != 'Host'", text)
        self.assertIn("no arrow on 40000", text)

    def test_shared_label_thing(self):
        code, result = self.run_check(status(GOOD_PEER, GOOD_OWN.replace("labelId=900003", "labelId=900002")))
        self.assertEqual(code, 1)
        self.assertTrue(any("shared" in f for f in result["failures"]))

    def test_trace_without_names(self):
        code, result = self.run_check(status("", ""), with_names=False)
        self.assertEqual(code, 0, result["failures"])
        self.assertEqual(result["labels"], "no v1 snap names in the trace")


if __name__ == "__main__":
    unittest.main()
