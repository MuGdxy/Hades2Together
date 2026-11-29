import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest

from tools.campaign.milestones import catalog, check_cauldron_settlement, collect, read_segment
from tools.campaign.runner import Blocked, CREDITS, MILESTONES, load_milestone_journal


class CampaignMilestonesTest(unittest.TestCase):
    def test_catalog_uses_main_journal_labels_and_keeps_guardians_separate(self):
        journal = SimpleNamespace(path="events.jsonl", seq=10, partial_tail=False)
        journal.evidence = SimpleNamespace(milestones={"surface_open": {"record": 5}},
                                           guardian_milestones={"F": {"record": 7}})
        args = SimpleNamespace(journal=Path("."), id=None, segment=[], prepared=[])
        report = collect(args, lambda *_: journal)
        main = {row["id"]: row for row in report["milestones"]}
        expected = {label for _, _, _, label in MILESTONES if not label.startswith("fates_")}
        self.assertEqual(set(main), expected | {"fresh_opening", "underworld", "surface", "credits_started"})
        self.assertEqual(main["credits_started"]["scope"], CREDITS)
        self.assertEqual(main["surface_open"]["campaign"]["evidence"]["record"], 5)
        self.assertEqual(main["underworld"]["campaign"]["status"], "missing")
        self.assertEqual([len(group) for group in report["guardians"].values()], [4, 4])
        self.assertEqual(report["guardians"]["underworld"][0]["campaign"]["evidence"]["record"], 7)

    def test_journal_replay_repeats_without_trimming_the_partial_tail(self):
        with TemporaryDirectory() as folder:
            path = Path(folder)
            owner = {"schema": 1, "id": "acceptance", "runId": "1" * 32}
            (path / "owner.json").write_text(json.dumps(owner), encoding="utf-8")
            events = path / "events.jsonl"
            original = (json.dumps({"seq": 1, "runId": owner["runId"], "kind": "driver"}) + "\n{").encode()
            events.write_bytes(original)
            for _ in range(2):
                journal = load_milestone_journal(path, "acceptance")
                self.assertEqual(journal.seq, 1)
                self.assertTrue(journal.partial_tail)
                with self.assertRaisesRegex(Blocked, "read-only"):
                    journal.add("driver")
                self.assertEqual(events.read_bytes(), original)

    def test_independent_index_needs_its_exact_scoped_evidence_artifact(self):
        with TemporaryDirectory() as folder:
            path = Path(folder)
            index, artifact = path / "index.json", path / "evidence.log"
            check = "check=stockUse object=HadesSpear01 reward=HadesSpearPoints"
            marker = "milestoneEvidence=spear_used source=installed-script scope=HadesSpear01 outcome=verified"
            result = {"schema": 1, "milestone": "spear_used", "source": "installed-script", "status": "verified",
                      "checks": [check], "evidence": {"artifact": artifact.name}}
            for contents, reason in ((check, "single independent"), (marker, "absent"),
                                     (check + "\n" + marker, None)):
                artifact.write_text(contents + "\n", encoding="utf-8")
                result["evidence"]["artifactSha256"] = hashlib.sha256(artifact.read_bytes()).hexdigest()
                index.write_text(json.dumps(result), encoding="utf-8")
                if reason:
                    with self.assertRaisesRegex(ValueError, reason):
                        read_segment(index, catalog())
                else:
                    key, observed = read_segment(index, catalog())
                    self.assertEqual(key, "spear_used")
                    self.assertEqual(observed["source"], "installed-script")
                    self.assertEqual(observed["status"], "verified")
            artifact.write_text("different file", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                read_segment(index, catalog())

    def test_cauldron_reopen_affordability_uses_actual_remaining_resources(self):
        costs = {"PlantFMoly": 3, "MixerFBoss": 1, "MixerShadow": 1}
        for after in ({"PlantFMoly": 0, "MixerFBoss": 0, "MixerShadow": 0},
                      {"PlantFMoly": 3, "MixerFBoss": 1, "MixerShadow": 1},
                      {"PlantFMoly": 2, "MixerFBoss": 1, "MixerShadow": 1}):
            with self.subTest(after=after):
                base = ["check=upgrade-record before=false owned=true lifetimeAdded=true runAdded=true"]
                for resource, cost in costs.items():
                    left = after[resource]
                    base += [
                        f"settlement resource={resource} before={left + cost} cost={cost} after={left} "
                        f"lifetimeSpent={cost} runSpent={cost} afterRepeat={left}",
                        f"check=shortage-rejected ingredient={resource} available={cost - 1} "
                        f"required={cost} spent=0 upgrade=false",
                    ]
                affordable = all(after[resource] >= cost for resource, cost in costs.items())
                reopen = "check=reopen-purchased repeatRegistered=false affordable={} chargeCount=1"
                check_cauldron_settlement("receipt.log", base + [reopen.format(str(affordable).lower())], "surface_open")
                with self.assertRaisesRegex(ValueError, "duplicate-charge"):
                    check_cauldron_settlement("receipt.log", base + [reopen.format(str(not affordable).lower())],
                                              "surface_open")
