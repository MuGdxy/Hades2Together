import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from tools.campaign.milestones import catalog, check_cauldron_settlement, collect, read_segment
from tools.campaign.runner import BOSS_ENCOUNTERS, Blocked, CREDITS, Evidence, MILESTONES, load_milestone_journal


class CampaignMilestonesTest(unittest.TestCase):
    def test_native_coverage_unions_journal_and_verified_scenes_once_and_preserves_same_night(self):
        journal = SimpleNamespace(path="events.jsonl", seq=50, partial_tail=False,
                                  evidence=SimpleNamespace(milestones={"fresh_opening": {"record": 2}},
                                                           guardian_milestones={"F": {"record": 7}}))
        entries = catalog()
        with TemporaryDirectory() as directory:
            folder = Path(directory)

            def segment(key, source, status):
                marker = f"milestoneEvidence={key} source={source} scope={entries[key]['scope']} outcome={status}"
                text = f"observed {key}\n{marker}\n"
                artifact = folder / f"{key}.log"
                artifact.write_bytes(text.encode())
                index = folder / f"{key}.json"
                index.write_text(json.dumps({"schema": 1, "milestone": key, "source": source, "status": status,
                                             "evidence": {"artifact": artifact.name, "checks": [f"observed {key}"],
                                                          "sha256": hashlib.sha256(text.encode()).hexdigest()}}))
                return index

            scylla = segment("guardian_scylla", "scene", "verified")
            segment("guardian_hecate", "scene", "verified")
            segment("guardian_cerberus", "scene", "verified")
            segment("guardian_chronos", "scene", "prepared")
            segment("guardian_eris", "installed-script", "verified")
            segment("finale", "scene", "verified")
            args = SimpleNamespace(journal=folder, id=None, segment=[folder, scylla], prepared=[])
            report = collect(args, lambda *_: journal)
            rows = {row["id"]: row for row in report["milestones"]}
            self.assertEqual(report["coverage"]["coveredMilestones"], ["fresh_opening", "finale"])
            self.assertEqual(rows["underworld"]["coverage"]["remainingGuardians"], ["guardian_chronos"])
            self.assertEqual(rows["surface"]["coverage"]["coveredGuardians"], [])
            segment("guardian_chronos", "scene", "verified")
            replay = collect(args, lambda *_: journal)
            self.assertEqual(replay["coverage"]["covered"], 3)
            self.assertEqual(replay["coverage"]["journalVerified"], 1)
            route = next(row for row in replay["milestones"] if row["id"] == "underworld")
            self.assertEqual(route["coverage"]["sources"], ["guardian_segments"])
            self.assertEqual(route["coverage"]["sameNight"], "missing")
            self.assertEqual(route["campaign"]["status"], "missing")
            self.assertEqual(len(route["coverage"]["coveredGuardians"]), 4)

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
        for route, names in {
            "underworld": ("hecate", "scylla", "cerberus", "chronos"),
            "surface": ("polyphemus", "eris", "prometheus", "typhon"),
        }.items():
            guardian_ids = [f"guardian_{name}" for name in names]
            self.assertEqual(main[route]["guardians"], guardian_ids)
            self.assertEqual([item["id"] for item in report["guardians"][route]], guardian_ids)
            self.assertIn(f"-k test_{route}_route", main[route]["verify"])
            self.assertEqual(main[route]["verifyScope"], "Journal aggregation fixtures only.")

    def test_curse_entry_requires_its_story_script_selector(self):
        with TemporaryDirectory() as folder, patch("tools.campaign.milestones.TESTS", Path(folder)):
            script = Path(folder) / "campaign_milestone_story.lua"
            script.write_text("local segments = {spear_used = spear}\n", encoding="utf-8")
            self.assertIsNone(catalog()["surface_curse_witnessed"]["verify"])
            script.write_text("local segments = {surface_curse_witnessed = surfaceCurse}\n", encoding="utf-8")
            self.assertTrue(catalog()["surface_curse_witnessed"]["verify"].endswith(" surface_curse_witnessed"))

    def test_underworld_route_requires_ordered_native_guardian_receipts(self):
        self.assert_guardian_route("underworld", ("F", "G", "H", "I"))

    def test_surface_route_requires_ordered_native_guardian_receipts(self):
        self.assert_guardian_route("surface", ("N", "O", "P", "Q"))

    def assert_guardian_route(self, route, order):
        # Each case starts with a fresh reducer and supplies only room observations and receipts.
        def replay(biomes, *, other_night=None, dream=None, unbound=None, no_receipt=None):
            proof = Evidence("fixture")
            for generation, biome in enumerate(biomes, 1):
                encounter = sorted(BOSS_ENCOUNTERS[biome])[0]
                world = {"encounter": encounter, "encounterState": "active",
                         "dream": str(biome == dream).lower()}
                snapshot = SimpleNamespace(generation=generation, night=4 if biome == other_night else 5,
                                           map=f"{biome}_Boss01", world=world,
                                           actors=[] if biome == unbound else ["1", "2", "3", "4"])
                proof.record_boss(snapshot, [], {"seq": generation * 3})
                world["encounterState"] = "complete"
                proof.record_boss(snapshot, [], {"seq": generation * 3 + 1})
                if biome != no_receipt:
                    proof.clears.add((generation, encounter))
                    proof.record_boss(snapshot, [], {"seq": generation * 3 + 2})
            return proof

        ordered = replay(order).milestones[route]
        self.assertEqual([(boss["map"], boss["night"]) for boss in ordered],
                         [(f"{biome}_Boss01", 5) for biome in order])
        for name, biomes, options in (
            ("missing guardian", order[:1] + order[2:], {}),
            ("different nights", order, {"other_night": order[0]}),
            ("wrong order", (order[1], order[0], *order[2:]), {}),
            ("no clear receipt", order, {"no_receipt": order[-1]}),
            ("dream guardian", order, {"dream": order[-1]}),
            ("no four actor bindings", order, {"unbound": order[-1]}),
        ):
            with self.subTest(route=route, case=name):
                self.assertNotIn(route, replay(biomes, **options).milestones)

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
