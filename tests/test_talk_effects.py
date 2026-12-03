"""Line functions of the stock narrative by what they change (D075,
tools/research/talk_effects.py) against the installed stock scripts."""

import os
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "research"))
import talk_effects  # noqa: E402

SCRIPTS = Path(os.environ.get("H2T_GAME_SCRIPTS") or talk_effects.DEFAULT_SCRIPTS)


@unittest.skipUnless((SCRIPTS / "NarrativeLogic.lua").is_file(), "installed Hades II scripts not found")
class TalkEffectTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = talk_effects.build(SCRIPTS)
        cls.kind = {name: kind for name, kind, _, _ in cls.rows}

    def test_known_functions(self):
        self.assertEqual(self.kind["NPCRewardDrop"], "A", "the Nemesis drop is a room object")
        # It fills in NPCRewardDrop's arguments (SelectedIndex): it runs where its reader runs (live run 21).
        self.assertEqual(self.kind["NPCRewardDropPreProcess"], "A")
        self.assertEqual(self.kind["ApplyErisCurse"], "A", "a hero trait")
        self.assertEqual(self.kind["ArtemisExitPresentation"], "exit")
        self.assertEqual(self.kind["HeraclesExit"], "exit")
        self.assertEqual(self.kind["IcarusBenefitChoice"], "menu")
        # Ends the remembrance (MelBackToBedroomPresentation sets SessionState.InFlashback): not
        # presentation (live story run F2: skipped on the authority, the flashback never ended).
        self.assertEqual(self.kind["Flashback03MemoryPresentation"], "A")
        self.assertEqual(self.kind["HypnosDream01EndPresentation"], "A", "ends the dream sequence")
        # S7-S9 room passability, Hub exit unlock, and NPC interaction unblock on the authority (live mrun S6-S11):
        self.assertEqual(self.kind["UnblockHubExitForNarrative"], "A", "clears BlockedByNarrative on Hub exit 391697")
        self.assertEqual(self.kind["UpdateChronosFlashback"], "A", "destroys kitchen impassability 818405")
        self.assertEqual(self.kind["DeathAreaRestoredUpdateHallwayBlocks"], "A", "destroys hallway impassability 800606/800607")
        self.assertEqual(self.kind["RestoreAchillesInteraction"], "A", "unblocks Achilles in I_DeathAreaRestored")
        for name in ("PlayCharacterAnim", "GenericPresentation", "BoonInteractPresentation", "PlayEmoteAnimFromSource"):
            self.assertEqual(self.kind[name], "L", f"{name} is presentation")

    def test_written_files_are_current(self):
        self.assertEqual(talk_effects.OUT_LUA.read_text(encoding="utf-8"), talk_effects.render_lua(self.rows))
        self.assertEqual(talk_effects.OUT_DOC.read_text(encoding="utf-8"), talk_effects.render_doc(self.rows))


if __name__ == "__main__":
    unittest.main()
