import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tools.campaign.cauldron_scene import verify
from tools.campaign.milestones import CAULDRON


class NativeCauldronEvidenceTest(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.trace = Path(self.tmp.name) / "trace.jsonl"
        self.key = "storm_stop"
        self.recipe, *self.seeds = CAULDRON[self.key]
        self.frames = []
        actors = [dict(requestedName="Player" + name, managed="joined", connected="true", connection=f"{seat:032x}",
                       actor=str(40 + seat), inputBound="true", eligible="true") for seat, name in enumerate("ABCD", 1)]
        cost = {name.split(":")[1]: int(n) for seed in self.seeds if seed.startswith("resource:")
                for name, n in [seed.split("=")]}
        for step, screen in enumerate(("none", "GhostAdmin", "none", "GhostAdmin", "none"), 1):
            owned = "true" if step >= 3 else "false"
            lines = [f"cauldronWorld=1 scoped=true map=Hub_Main generation=1 instance=9 night=2 historyCount=1 "
                     f"completedRuns=1 screen={screen} menuInstance={step} menuReady=true cauldronId=558175",
                     f"cauldronFact=upgrade key={self.recipe} value={owned} added={owned} run={owned}",
                     "stagePrerequisite=dialogue key=HecateAboutStormStop01 seeded=true current=true",
                     "pid=1 endpoint=127.0.0.1:27780",
                     "OK role=serve players=4 roster=1:PlayerA:up 2:PlayerB:up 3:PlayerC:up 4:PlayerD:up"]
            for name, amount in cost.items():
                spent = amount if step >= 3 else 0
                lines += [f"stagePrerequisite=resource key={name} seeded={amount} current={amount-spent}",
                          f"cauldronFact=resource key={name} value={amount-spent} lifetimeSpent={spent} runSpent={spent}"]
            if step >= 2:
                lines.append("cauldronAck=a kind=interact key=GhostAdmin state=completed sourceId=558175 "
                             "reason=stock_use_observed handlerObserved=UseGhostAdmin")
            if step == 2:
                price = "+".join(f"{k}/{v}" for k, v in cost.items())
                lines.append(f"cauldronOffer=c2 kind=recipe key={self.recipe} handler=HandleGhostAdminPurchase id=555 cost={price}")
            if step >= 3:
                lines.append(f"cauldronAck=b kind=recipe key={self.recipe} state=completed reason=stock_component_dispatched token=c2")
            if step == 4:
                lines.append(f"cauldronFact=purchased key={self.recipe} value=true registered=false sourceId=558175")
            self.frames.append(dict(authority={"authority.pid":"1","authority-start.txt":"2"}, players=actors, seq=step,
                                    snapshot="\n".join(lines)))

    def check(self):
        self.trace.write_text("\n".join(json.dumps(row) for row in self.frames) + "\n", encoding="utf8")
        return verify(self.trace, self.key, self.recipe, self.seeds)

    def test_original_spend_and_reopen_are_independent(self):
        notes, sha = self.check()
        self.assertEqual(64, len(sha))
        self.assertTrue(any("resource=MixerQBoss before=4 cost=4 after=0" in row for row in notes))
        for row in self.frames:
            row["snapshot"] = row["snapshot"].replace("value=0 lifetimeSpent=4", "value=0 lifetimeSpent=0")
        with self.assertRaises(ValueError):
            self.check()

    def test_mismatched_source_or_duplicate_charge_cannot_pass(self):
        self.frames[3]["snapshot"] = self.frames[3]["snapshot"].replace("registered=false", "registered=true")
        with self.assertRaises(ValueError):
            self.check()
        self.frames[3]["snapshot"] = self.frames[3]["snapshot"].replace("registered=true", "registered=false")
        self.frames[-1]["snapshot"] += (f"\ncauldronAck=c kind=recipe key={self.recipe} state=completed "
                                        "reason=stock_component_dispatched token=c3")
        with self.assertRaises(ValueError):
            self.check()
