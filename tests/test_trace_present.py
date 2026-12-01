"""view check (tools/trace/trace.py), D041: act readback, derived clips from
the stock data, the peer hero's weapon phase and projectile entities."""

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

WEAPONS = """{ Weapons = [
    { Name = "WeaponStaffSwing" ChargeStartAnimation = "Melinoe_Staff_Attack1_Start" FireGraphic = "Melinoe_Staff_Attack1_Fire" }
    // a comment
    { Name = "WeaponStaffDash" InheritFrom = "WeaponStaffSwing" ChargeStartAnimation = "null" }
] }"""

ISOLATED = [
    "gatePlatform UnlockAchievement=0 total=0",
    "gatePersist RequestSave=0 total=0",
    "viewLocal checked=1 hero=1 puppet=0 native=0 hidden=0 foreign=0 subset=true ownProjSkipped=1 ids=none",
]


def snap2(peer_act, projs=()):
    peer = {"k": "1:3", "c": "hero", "n": "_PlayerUnit", "s": 1, "x": 5.0, "y": 6.0}
    if peer_act:
        peer["act"] = peer_act
    ents = [peer, {"k": "1:4", "c": "hero", "n": "_PlayerUnit", "s": 2, "x": 1.0, "y": 2.0}, *projs]
    return {"t": "snap2", "v": 2, "tick": 10, "time": 1.0, "room": {"name": "A", "inst": 1, "exits": False, "combat": True},
            "ack": [0, 0], "hud": [False, False], "ents": ents}


def puppet(clip, act="WeaponStaffSwing/fire/9", derived=None, src="derived", cause="act",
           field="PlayerWeapons.sjson:WeaponStaffSwing.FireGraphic"):
    return (f"puppet k=1:3 c=hero n=_PlayerUnit id=900001 gexists=true gx=5.00 gy=6.00 ga=none clip={clip} "
            f"act={act} derived={derived or clip} src={src} cause={cause} field={field} proj=none")


class TracePresentCheck(unittest.TestCase):
    def run_check(self, lines, act={"w": "WeaponStaffSwing", "ph": "fire", "t0": 9}, projs=(), events=()):
        with tempfile.TemporaryDirectory() as tmp:
            content = Path(tmp) / "Content"
            (content / "Game" / "Weapons").mkdir(parents=True)
            (content / "Game" / "Weapons" / "PlayerWeapons.sjson").write_text(WEAPONS, encoding="utf-8")
            trace = Path(tmp) / "t.h2ttrace"
            records = [(0, snap2(act, projs))] + [(0, e) for e in events]
            tracetool.write_trace(trace, 2, 10, 2, records)
            path = Path(tmp) / "status.txt"
            path.write_text("\n".join(["view renderTime=1.0 renderTick=10",
                                       "present derived=8 fallback=2 derivedShare=0.800"] + lines + ISOLATED),
                            encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = tracetool.check(SimpleNamespace(trace=str(trace), status=str(path), content=str(content)))
            return code, json.loads(out.getvalue())

    def test_sjson_reader_inherits_and_drops_null(self):
        index = {r["Name"]: r for r in tracetool.parse_sjson(WEAPONS)["Weapons"]}
        self.assertEqual(tracetool.sjson_field(index, "WeaponStaffDash", "FireGraphic"), "Melinoe_Staff_Attack1_Fire")
        self.assertIsNone(tracetool.sjson_field(index, "WeaponStaffDash", "ChargeStartAnimation"))

    def test_peer_fire_derived_from_the_weapon_data(self):
        code, result = self.run_check([puppet("Melinoe_Staff_Attack1_Fire")])
        self.assertEqual(code, 0, result["failures"])
        self.assertEqual(result["sources"], {"derived": 1})
        self.assertEqual(result["present"]["derivedShare"], "0.800")
        row = result["rows"][0]
        self.assertEqual(row["expectedClip"], "Melinoe_Staff_Attack1_Fire")
        self.assertEqual(row["act"], "WeaponStaffSwing/fire/9")

    def test_wrong_phase_clip_and_act_mismatch_fail(self):
        code, result = self.run_check([puppet("Melinoe_Staff_Attack1_Start",
                                              field="PlayerWeapons.sjson:WeaponStaffSwing.ChargeStartAnimation")])
        self.assertEqual(code, 1)
        self.assertTrue(any("FireGraphic" in f for f in result["failures"]), result["failures"])
        code, result = self.run_check([puppet("Melinoe_Staff_Attack1_Fire", act="none")])
        self.assertTrue(any("act none != trace" in f for f in result["failures"]), result["failures"])

    def test_derived_clip_without_data_field_or_not_applied_fails(self):
        code, result = self.run_check([puppet("MelinoeIdle", act="none", cause="still", field="none")], act=None)
        self.assertTrue(any("no stock data field" in f for f in result["failures"]), result["failures"])
        code, result = self.run_check([puppet("MelinoeIdle", act="none", derived="MelinoeRun", cause="move",
                                              field="PlayerUnits.sjson:_PlayerUnit.MoveGraphic")], act=None)
        self.assertTrue(any("!= derived" in f for f in result["failures"]), result["failures"])

    def test_fallback_clip_must_come_from_an_anim_event(self):
        events = [{"t": "ev2", "v": 2, "tick": 10, "list": [{"k": "anim", "e": "1:3", "clip": "MelinoeInteract"}]}]
        line = puppet("MelinoeInteract", act="none", src="event-fallback", cause="still",
                      derived="MelinoeIdle", field="PlayerUnits.sjson:_PlayerUnit.Thing.Graphic")
        code, result = self.run_check([line], act=None, events=events)
        self.assertEqual(code, 0, result["failures"])
        code, result = self.run_check([line], act=None)
        self.assertTrue(any("fallback clip" in f for f in result["failures"]), result["failures"])

    def test_projectile_entities_are_the_expected_puppets(self):
        projs = [{"k": "1:p1", "c": "proj", "n": "BrawlerMelee", "o": "1:3", "x": 0, "y": 0, "t0": 9},
                 {"k": "1:p2", "c": "proj", "n": "StaffProj", "o": "1:4", "x": 0, "y": 0, "t0": 9}]
        proj = "puppet k=1:p1 c=proj n=BrawlerMelee id=900005 gexists=true gx=0.00 gy=0.00 clip=X proj=state"
        code, result = self.run_check([puppet("Melinoe_Staff_Attack1_Fire"), proj], projs=projs)
        self.assertEqual(code, 0, result["failures"])
        self.assertEqual(result["projectiles"], {"expected": ["1:p1"], "puppets": ["1:p1"]})
        code, result = self.run_check([puppet("Melinoe_Staff_Attack1_Fire")], projs=projs)
        self.assertEqual(code, 1, "missing projectile puppet")


if __name__ == "__main__":
    unittest.main()
