import unittest
from pathlib import Path
from types import SimpleNamespace
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools" / "campaign"))
from runner import Blocked, CREDITS, Evidence


class EndingOrderTest(unittest.TestCase):
    @staticmethod
    def snapshot(room, phase, *, finale=False, finished=False):
        values = {("text", "TrueEndingFinale01"): str(finale).lower(),
                  ("flag", "ReachedTrueEnding"): str(finished).lower()}
        return SimpleNamespace(map=room, phase=phase, night=1, generation=2 if room == CREDITS else 1,
                               value=lambda kind, key: values.get((kind, key)))

    def test_stock_map_load_precedes_the_original_finale_and_scroll(self):
        proof = Evidence("test-credits")
        proof.milestones["time_stop"] = {"record": 1}
        snapshots = [self.snapshot("I_DeathAreaRestored", "active"),
                     self.snapshot(CREDITS, "credits"),
                     self.snapshot(CREDITS, "credits", finale=True),
                     self.snapshot("Hub_Main", "retired", finale=True, finished=True)]
        for index, (before, current) in enumerate(zip(snapshots, snapshots[1:]), 2):
            proof.record_story(before, current, {"seq": index, "at": index * 3})
        self.assertEqual([proof.milestones[key]["record"] for key in
                          ("credits_started", "finale", "credits_finished")], [2, 3, 4])

    def test_missing_finale_or_stop_time_does_not_complete_the_route(self):
        proof = Evidence("test-credits")
        start = self.snapshot(CREDITS, "credits")
        with self.assertRaises(Blocked):
            proof.record_story(self.snapshot("I_DeathAreaRestored", "active"), start, {"seq": 2, "at": 1})
        proof.milestones["time_stop"] = {"record": 1}
        proof.record_story(self.snapshot("I_DeathAreaRestored", "active"), start, {"seq": 2, "at": 2})
        with self.assertRaises(Blocked):
            proof.record_story(start, self.snapshot(CREDITS, "credits", finished=True), {"seq": 3, "at": 3})
        self.assertNotIn("credits_finished", proof.milestones)
