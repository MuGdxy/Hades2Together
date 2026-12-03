"""Static check of main story dialogue choices and gift tiers (D063/D064,
tools/research/choice_gates.py) against the installed stock scripts."""

import os
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "research"))
import choice_gates  # noqa: E402

SCRIPTS = Path(os.environ.get("H2T_GAME_SCRIPTS") or choice_gates.DEFAULT_SCRIPTS)


@unittest.skipUnless((SCRIPTS / "NarrativeLogic.lua").is_file(), "installed Hades II scripts not found")
class ChoiceGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows, cls.mainline, cls.gifts, cls.dialogues, cls.flashback_end = choice_gates.build(SCRIPTS)

    def test_every_stock_choice_line_is_found(self):
        names = {row[0] for row in self.rows}
        self.assertEqual(len(self.rows), 11)
        for name in ("ErisBecomingCloser01", "IcarusBecomingCloser01", "MorosBecomingCloser01", "MorosBecomingCloser01_B",
                     "NemesisPostCombatBecomingCloser01", "NemesisBecomingCloserGetFreeItem01"):
            self.assertIn(name, names)
        for row in self.rows:
            self.assertRegex(row[1], r"\.lua:\d+", f"{row[0]} has its Choices table located")

    def test_no_choice_is_main_story(self):
        # D063: the BecomingCloser events are relationship events; no M0 entry reads their result.
        self.assertEqual(self.mainline, [])

    def test_m0_gift_tiers_and_their_earlier_tiers(self):
        gifts = {g: chain for g, _, chain in self.gifts}
        self.assertEqual(sorted(gifts), ["HecateGift08", "HeraclesGift03", "MorosGift09"])
        self.assertEqual(gifts["HeraclesGift03"], ["HeraclesGift01", "HeraclesGift02"])
        self.assertIn("HecateGift07", gifts["HecateGift08"])
        self.assertIn("HecateTaverna02", gifts["HecateGift08"], "the tier's own TextLinesRecord requirement")
        self.assertNotIn("HecateFishingDecline01", gifts["HecateGift08"])

    def test_main_story_dialogues(self):
        # D066/D089: dialogues whose TextLinesRecord M0 reads, plus flashback conclusion dialogues.
        names = [name for name, _ in self.dialogues]
        for name in ("ZeusPalaceFirstMeeting", "HecateAboutChronosBossW01", "MorosGrantsQuestLog", "ZagreusPastMeeting02",
                     "ZagreusPastMeeting02_2", "ZagreusPastMeeting03", "ZagreusPastMeeting04",
                     "HecateAboutStormStop01", "HecateBossKidnapped01", "HecateHideAndSeek01",
                     "ZagreusTrueEnding01", "AchillesTrueEnding01", "CerberusTrueEnding01", "PersephoneTrueEnding01",
                     "ChaosAboutChronosNightmare01_B", "NeoChronosAboutTartarus01_B", "NeoChronosAboutOlympus01_B",
                     "HecateHideAndSeek03", "ChronosNightmare01"):
            self.assertIn(name, names)
        self.assertEqual([name for name, _ in self.flashback_end], ["ChronosNightmare01", "HecateHideAndSeek03"])
        self.assertFalse([n for n in names if choice_gates.GIFT.fullmatch(n)], "gift tiers are listed apart")

    def test_written_files_are_current(self):
        rows, mainline, gifts, dialogues, flashback_end = self.rows, self.mainline, self.gifts, self.dialogues, self.flashback_end
        self.assertEqual(choice_gates.OUT_DOC.read_text(encoding="utf-8"), choice_gates.render_doc(rows, mainline, gifts, dialogues, flashback_end))
        self.assertEqual(choice_gates.OUT_LUA.read_text(encoding="utf-8"), choice_gates.render_lua(mainline, gifts, dialogues, flashback_end))


if __name__ == "__main__":
    unittest.main()
