"""Tests for tools/research/authlean_audit.py (D078/D079)."""

import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "research"))
import authlean_audit  # noqa: E402

SCRIPTS = Path(os.environ.get("H2T_GAME_SCRIPTS") or authlean_audit.DEFAULT_SCRIPTS)


class AuthleanAuditSyntheticTests(unittest.TestCase):
    """Offline tests on synthetic Lua snippets (no game install required)."""

    def _audit_snippet(self, lua_source: str) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "SamplePresentation.lua"
            p.write_text(lua_source, encoding="utf-8-sig")
            return authlean_audit.build_audit(Path(tmp))

    def test_comments_ignored_and_pure_visual_wait_summed(self):
        data = self._audit_snippet(
            """
function SamplePurePresentation( unit )
    -- Teleport({ Id = unit.ObjectId, DestinationId = 123 })
    --[[ Destroy({ Id = unit.ObjectId }) ]]
    CreateAnimation({ Name = "Spark", DestinationId = unit.ObjectId })
    PlaySound({ Name = "/SFX/Hit" })
    wait( 0.25 )
    waitUnmodified( 0.5 )
end
"""
        )
        row = {r["name"]: r for r in data["presentations"]}["SamplePurePresentation"]
        self.assertEqual(row["category"], "PureVisual")
        self.assertEqual(row["fixed_wait"], 0.75)
        self.assertFalse(row["dynamic_wait"])
        self.assertFalse(row["has_wait_until"])

    def test_screen_anchor_destroy_vs_gameplay_destroy(self):
        data = self._audit_snippet(
            """
function FadeHelper()
    if ScreenAnchors.Transition ~= nil then
        Destroy({ Id = ScreenAnchors.Transition })
    end
    NotifyOnAnimationTimeRemaining({ Id = ScreenAnchors.Transition, Notify = "FadeDone" })
    waitUntil( "FadeDone" )
end

function ScreenFadePresentation()
    FadeHelper()
end

function RemovePropPresentation()
    local removeIds = { 813561 }
    Destroy({ Ids = removeIds })
end
"""
        )
        by_name = {r["name"]: r for r in data["presentations"]}
        self.assertEqual(by_name["ScreenFadePresentation"]["category"], "WaitEvent")
        self.assertTrue(by_name["ScreenFadePresentation"]["has_wait_until"])
        self.assertEqual(by_name["RemovePropPresentation"]["category"], "StateOrEngine")

    def test_threaded_gameplay_propagates_but_threaded_audio_wait_does_not(self):
        data = self._audit_snippet(
            """
function AsyncAudio()
    waitUntil( "CueDone" )
end

function AsyncReward()
    AddResource( "MetaCurrency", 5, "Test" )
end

function SafeBannerPresentation()
    CreateAnimation({ Name = "Banner", DestinationId = 1 })
    thread( AsyncAudio )
    wait( 0.3 )
end

function HiddenRewardPresentation()
    PlaySound({ Name = "/SFX/Chime" })
    thread( AsyncReward )
end
"""
        )
        by_name = {r["name"]: r for r in data["presentations"]}
        self.assertEqual(by_name["SafeBannerPresentation"]["category"], "PureVisual")
        self.assertEqual(by_name["HiddenRewardPresentation"]["category"], "StateOrEngine")

    def test_verify_policy_lua_enforces_visual_only_sinks_and_wait_coverage(self):
        with tempfile.TemporaryDirectory() as tmp:
            scripts_dir = Path(tmp) / "scripts"
            scripts_dir.mkdir()
            (scripts_dir / "Sample.lua").write_text(
                """
function RootFadeAnimation()
    NotifyOnAnimationTimeRemaining({ Id = 1, Notify = "FadeDone" })
    waitUntil( "FadeDone" )
end
function CallerFadePresentation()
    RootFadeAnimation()
    wait( 0.5 )
end
""",
                encoding="utf-8-sig",
            )
            data = authlean_audit.build_audit(scripts_dir)

            good = Path(tmp) / "good.lua"
            good.write_text(
                'return { sinks = { "PlaySound", "CreateAnimation" }, '
                'waitPolicies = { RootFadeAnimation = { kind = "fade_wait", duration = 0.05 } } }\n',
                encoding="utf-8",
            )
            self.assertEqual(authlean_audit.verify_policy_lua(scripts_dir, data, good), [])

            bad_gameplay = Path(tmp) / "bad_gameplay.lua"
            bad_gameplay.write_text(
                'return { sinks = { "PlaySound", "Teleport" }, '
                'waitPolicies = { RootFadeAnimation = { kind = "fade_wait" } } }\n',
                encoding="utf-8",
            )
            errs = authlean_audit.verify_policy_lua(scripts_dir, data, bad_gameplay)
            self.assertTrue(any("Teleport" in e for e in errs), errs)

            bad_uncovered = Path(tmp) / "bad_uncovered.lua"
            bad_uncovered.write_text(
                'return { sinks = { "PlaySound" }, waitPolicies = {} }\n',
                encoding="utf-8",
            )
            errs = authlean_audit.verify_policy_lua(scripts_dir, data, bad_uncovered)
            self.assertTrue(any("CallerFadePresentation" in e for e in errs), errs)

            bad_legacy = Path(tmp) / "bad_legacy.lua"
            bad_legacy.write_text(
                'return { sinks = { "PlaySound" }, fixedWait = 0.5, '
                'waitPolicies = { RootFadeAnimation = { kind = "fade_wait" } } }\n',
                encoding="utf-8",
            )
            errs = authlean_audit.verify_policy_lua(scripts_dir, data, bad_legacy)
            self.assertTrue(any("fixedWait" in e for e in errs), errs)


@unittest.skipUnless((SCRIPTS / "RoomPresentation.lua").is_file(), "installed Hades II scripts not found")
class AuthleanAuditStockTests(unittest.TestCase):
    """Regression assertions against the installed Hades II scripts."""

    @classmethod
    def setUpClass(cls):
        cls.data = authlean_audit.build_audit(SCRIPTS)
        cls.pres = {r["name"]: r for r in cls.data["presentations"]}
        cls.eng = {r["name"]: r for r in cls.data["engine_calls"]}

    def test_all_engine_calls_categorized(self):
        self.assertEqual(self.data["unknown_engine_calls"], [])
        for name in ("CreateAnimation", "PlaySound", "PanCamera", "ShakeScreen", "FadeOut", "FadeIn", "SetAlpha"):
            self.assertEqual(self.eng[name]["category"], "pure_visual", name)
            self.assertTrue(self.eng[name]["skip_on_authority"], name)
        for name in (
            "Teleport", "Destroy", "SpawnUnit", "FireWeaponFromUnit",
            "CreateProjectileFromUnit", "SetUnitProperty", "SetInvulnerable",
            "SetVulnerable", "LoadMapInternal", "SaveCheckpoint",
        ):
            self.assertEqual(self.eng[name]["category"], "gameplay", name)
            self.assertFalse(self.eng[name]["skip_on_authority"], name)
        for name in ("AddInputBlock", "RemoveInputBlock", "AdjustSimulationSpeed", "SetConfigOption"):
            self.assertEqual(self.eng[name]["category"], "input_or_time", name)
            self.assertFalse(self.eng[name]["skip_on_authority"], name)

    def test_known_state_or_engine_traps(self):
        traps = (
            # Cauldron resource deduction & completion
            "CauldronResourceSpendPresentation",
            "PreActivateCriticalItemPresentation",
            "CauldronIncantationPresentation",
            # Fishing result & state writes (Note: GiftActivityFishingEndPresentation only waits)
            "FishingEndPresentation",
            "FishingStartPresentation",
            "GiftActivityFishingStartPresentation",
            # Remembrance flashback exit (sets SessionState.InFlashback, Teleports, restores hero)
            "Flashback03MemoryPresentation",
            "MelBackToBedroomPresentation",
            "SetupFlashback03",
            # Boss phase transitions, invulnerability, teleports, time slows, grabs, kills
            "HecateKillPresentation",
            "ChronosKillPresentation",
            "ChronosGigarosKillPresentation",
            "HecateDarkSideTransformPresentation",
            "HecateKidnappingEntrancePresentation",
            "PolyphemusPlayerGrabApplyPresentation",
            "PrometheusMemoryIntroPresentation",
            "TyphonHeadSummonPresentation",
            "TyphonFakeDeathKillPresentation",
            # End credits exit timer & notification
            "EndingCreditsPresentation",
        )
        for name in traps:
            self.assertIn(name, self.pres, f"missing {name}")
            self.assertEqual(
                self.pres[name]["category"], "StateOrEngine",
                f"{name} classified as {self.pres[name]['category']} ({self.pres[name]['reason']})",
            )

    def test_known_wait_event_and_pure_visual(self):
        for name in (
            "SpellHintPresentation",
            "FullScreenFadeOutAnimation",
            "AltTavernaStartPresentation",
            "WaitForEndOverlookAdvancedInput",
        ):
            self.assertEqual(self.pres[name]["category"], "WaitEvent", name)
            self.assertTrue(self.pres[name]["has_wait_until"], name)

        # InterstitialWaitForInput waits on input AND clears SessionMapState.PlayingInterstitial
        self.assertEqual(self.pres["InterstitialWaitForInput"]["category"], "StateOrEngine")
        self.assertTrue(self.pres["InterstitialWaitForInput"]["has_wait_until"])
        # ReattachCameraOnInput waits on input AND calls UnzeroMouseTether (SetConfigOption)
        self.assertEqual(self.pres["ReattachCameraOnInput"]["category"], "StateOrEngine")
        self.assertTrue(self.pres["ReattachCameraOnInput"]["has_wait_until"])

        for name in (
            "ArmorBreakPresentation",
            "BossHealthBarPresentation",
            "ActivateFusePresentation",
            "ArtemisStartSingingPresentation",
            "BiomeStateStartedPresentation",
            "AltarExitPresentation",
            "BoonSkipShrineUpgradePresentation",
            "GiftActivityFishingEndPresentation",
            "HecateDarkSideEndPresentation",
            "ChronosTimeSlowPresentation",
        ):
            self.assertEqual(self.pres[name]["category"], "PureVisual", name)
            self.assertFalse(self.pres[name]["has_wait_until"], name)

    def test_written_inventory_files_are_current(self):
        self.assertEqual(
            authlean_audit.OUT_JSON.read_text(encoding="utf-8"),
            authlean_audit.render_json(self.data),
        )
        self.assertEqual(
            authlean_audit.OUT_DOC.read_text(encoding="utf-8"),
            authlean_audit.render_doc(self.data),
        )
        self.assertEqual(
            authlean_audit.verify_policy_lua(SCRIPTS, self.data, authlean_audit.OUT_LUA),
            [],
        )


if __name__ == "__main__":
    unittest.main()
