"""Offline unit tests for D118 tools/player/party_inspector.py and squad-tactics SKILL.md."""

from __future__ import annotations

import json
import math
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
TOOLS_PLAYER = REPO_ROOT / "tools" / "player"
if str(TOOLS_PLAYER) not in sys.path:
    sys.path.insert(0, str(TOOLS_PLAYER))

import party_inspector as pi  # noqa: E402
import skills as player_skills  # noqa: E402


def _make_party_snapshot() -> dict:
    return {
        "schema": 1,
        "seat": 2,
        "room": {"name": "F_Combat03", "combat": True, "exitsUnlocked": False},
        "viewport": {"centerX": 500.0, "centerY": 400.0, "halfW": 1050.0, "halfH": 650.0},
        "hero": {
            "seat": 2,
            "name": "墨渊",
            "x": 500.0,
            "y": 400.0,
            "hp": 90,
            "maxHp": 100,
            "mana": 80,
            "maxMana": 100,
            "weapon": "WeaponStaffSwing",
            "traits": [
                {"name": "DemeterSpecialBoon", "rarity": "Rare", "level": 1},
                {"name": "EffectVulnerabilityMetaUpgrade", "rarity": "Epic", "level": 1},
            ],
            "alive": True,
        },
        "wallet": {"Money": 180, "MetaCurrency": 40, "PlantFMoly": 2, "MixerShadow": 1},
        "party": {
            "v": 5,
            "seats": {
                "1": {
                    "seat": 1,
                    "name": "星光",
                    "online": True,
                    "alive": True,
                    "x": 320.0,
                    "y": 410.0,
                    "hp": 55,
                    "maxHp": 100,
                    "mana": 0,
                    "maxMana": 100,
                    "weapon": "WeaponDagger",
                    "aspect": "BaseDaggerAspect",
                    "traits": [
                        {"name": "ApolloWeaponBoon", "rarity": "Rare", "level": 1},
                        {"name": "ApolloManaBoon", "rarity": "Common", "level": 1},
                        {"name": "DemeterSprintBoon", "rarity": "Common", "level": 1},
                    ],
                    "wallet": {"Money": 95, "MetaCurrency": 15, "PlantFMoly": 0, "MixerShadow": 1},
                    "openBoon": {
                        "op": "3/1/1",
                        "loot": "HestiaUpgrade",
                        "lootDisplayName": "赫斯提亚的祝福",
                        "stack": False,
                        "options": [
                            {"index": 1, "name": "HestiaSprintBoon", "displayName": "烈焰疾行", "rarity": "Common", "level": 1},
                            {"index": 2, "name": "HestiaSpecialBoon", "displayName": "烈焰绝技", "rarity": "Epic", "level": 1},
                            {"index": 3, "name": "ApolloWeaponBoon", "displayName": "光耀打击", "rarity": "Rare", "level": 1, "replaces": "ApolloWeaponBoon"},
                        ],
                    },
                },
                "2": {
                    "seat": 2,
                    "name": "墨渊",
                    "online": True,
                    "alive": True,
                    "x": 500.0,
                    "y": 400.0,
                    "hp": 90,
                    "maxHp": 100,
                    "mana": 80,
                    "maxMana": 100,
                    "weapon": "WeaponStaffSwing",
                    "aspect": "BaseStaffAspect",
                    "traits": [
                        {"name": "DemeterSpecialBoon", "rarity": "Rare", "level": 1},
                        {"name": "EffectVulnerabilityMetaUpgrade", "rarity": "Epic", "level": 1},
                    ],
                    "wallet": {"Money": 180, "MetaCurrency": 40, "PlantFMoly": 2, "MixerShadow": 1},
                },
            },
        },
        "enemies": [
            {
                "key": "3:10",
                "id": 1001,
                "type": "Wringer",
                "x": 380.0,
                "y": 420.0,
                "hp": 120,
                "maxHp": 150,
                "alive": True,
                # Forbidden internal fields that MUST be stripped:
                "cooldowns": {"Slam": 2.4},
                "aiState": "chase",
                "skills": ["WringerSlam"],
                "nextAttack": "WringerSlam",
                "act": {"w": "WringerSlam", "ph": "charge"},
                "aggroTable": {"1": 0.8},
            },
            {
                "key": "3:99",
                "id": 1099,
                "type": "OffscreenSniper",
                "x": 3800.0,
                "y": 2900.0,
                "hp": 200,
                "maxHp": 200,
                "alive": True,
                "cooldowns": {"Snipe": 1.0},
            },
        ],
        # Authority secret fields that MUST be stripped:
        "rngState": {"seed": 123456},
        "enemyCooldowns": {"1001": 1.2},
        "camp": {
            "cauldronRecipes": [
                {
                    "name": "WorldUpgradeFishingPoint",
                    "displayName": "水边垂钓之咒",
                    "purchased": False,
                    "cost": {"PlantFMoly": 1, "MixerShadow": 1},
                },
                {
                    "name": "WorldUpgradeGarden",
                    "displayName": "肥沃泥土之咒",
                    "purchased": False,
                    "cost": {"MetaCurrency": 10},
                },
            ],
            "weaponUnlocks": [
                {
                    "name": "StaffClearCastAspect",
                    "displayName": "喀耳刻形态",
                    "seat": 2,
                    "unlocked": False,
                    "cost": {"MetaCurrency": 30},
                },
            ],
        },
        "shopItems": [
            {"id": 501, "type": "RoomRewardHealDrop", "displayName": "半人马料理", "cost": 50},
            {"id": 502, "type": "ZeusUpgrade", "displayName": "宙斯的祝福", "cost": 220},
        ],
    }


class TestPartyInspectorBuildsAndOrigination(unittest.TestCase):
    def test_curse_category_collapse_and_non_curse_exclusion(self) -> None:
        snap = _make_party_snapshot()
        res = pi.inspect_party_builds(snap)

        self.assertEqual(res["seatCount"], 2)
        # Seat 1 holds ApolloWeaponBoon (NOT Blind!) + DemeterSprintBoon (LegacyChillEffect -> Root)
        # Seat 2 holds DemeterSpecialBoon (ChillEffect -> Root)
        # Both Demeter curses collapse to SharedVulnerabilityCategory "Root" -> only 1 unique category!
        self.assertEqual(len(res["partyCurses"]), 1)
        self.assertEqual(res["partyCurses"][0]["category"], "Root")

        orig = res["origination"]
        self.assertFalse(orig["ready"])
        self.assertEqual(orig["uniqueCurseCount"], 1)
        self.assertEqual(orig["curseGap"], 1)
        self.assertEqual(orig["holders"], [2])
        self.assertEqual(len(orig["overlappingCurses"]), 1)
        self.assertEqual(orig["overlappingCurses"][0]["seats"], [1, 2])
        self.assertGreaterEqual(len(orig["recommendations"]), 3)
        self.assertIn("差 1 种", orig["summary"])

    def test_cross_seat_origination_ready_when_two_distinct_curses(self) -> None:
        snap = _make_party_snapshot()
        snap["party"]["seats"]["1"]["traits"].append({"name": "HeraWeaponBoon", "rarity": "Epic", "level": 1})
        res = pi.inspect_party_builds(snap)

        cats = [c["category"] for c in res["partyCurses"]]
        self.assertEqual(cats, ["DamageShare", "Root"])
        self.assertTrue(res["origination"]["ready"])
        self.assertEqual(res["origination"]["curseGap"], 0)
        self.assertIn("满足「源起」", res["origination"]["summary"])

    def test_ares_shared_vulnerability_category_collapse(self) -> None:
        snap = {
            "seat": 1,
            "party": {
                "seats": {
                    "1": {"seat": 1, "traits": [{"name": "AresWeaponBoon"}]},
                    "2": {"seat": 2, "traits": [{"name": "AresSpecialBoon"}]},
                }
            },
        }
        res = pi.inspect_party_builds(snap)
        self.assertEqual([c["category"] for c in res["partyCurses"]], ["Curse"])
        self.assertFalse(res["origination"]["ready"])
        self.assertEqual(res["origination"]["curseGap"], 1)

    def test_camp_economy_team_shortfall_and_world_key(self) -> None:
        snap = _make_party_snapshot()
        camp = pi.inspect_camp_economy(snap)

        fishing = next(r for r in camp["cauldronRecipes"] if r["name"] == "WorldUpgradeFishingPoint")
        # MixerShadow is a world resource (both have 1), PlantFMoly is personal (Seat 1 has 0 < 1)
        self.assertFalse(fishing["affordableByTeam"])
        self.assertEqual(len(fishing["shortfalls"]), 1)
        self.assertEqual(fishing["shortfalls"][0]["seat"], 1)
        self.assertEqual(fishing["shortfalls"][0]["resource"], "PlantFMoly")

        garden = next(r for r in camp["cauldronRecipes"] if r["name"] == "WorldUpgradeGarden")
        self.assertTrue(garden["affordableByTeam"])
        self.assertEqual(garden["shortfalls"], [])

        # Weapon unlock for seat 2 affordable (40 >= 30)
        self.assertTrue(camp["weaponUnlocks"][0]["affordable"])

        # Charon shop for seat 2 (Money=180): heal 50 affordable, Zeus 220 short 40
        shop = camp["charonShop"]["items"]
        self.assertTrue(shop[0]["affordable"])
        self.assertFalse(shop[1]["affordable"])
        self.assertEqual(shop[1]["goldShortfall"], 40)

        # D110 wiki suggestion emitted for missing material PlantFMoly
        self.assertTrue(any(w["query"] == "PlantFMoly" and w["topic"] == "material" for w in camp["wikiSuggestions"]))


class TestTeammateBoonChoices(unittest.TestCase):
    def test_recommends_origination_gap_filling_boon(self) -> None:
        snap = _make_party_snapshot()
        res = pi.inspect_teammate_boon_choices(snap, target_seat=1)

        self.assertTrue(res["open"])
        self.assertEqual(res["seat"], 1)
        self.assertEqual(len(res["options"]), 3)
        # Option #2 HestiaSpecialBoon (Epic + Burn curse fills Origination gap + empty Secondary slot) wins
        self.assertEqual(res["recommendedIndex"], 2)
        self.assertEqual(res["recommendedName"], "HestiaSpecialBoon")
        opt2 = next(o for o in res["options"] if o["index"] == 2)
        self.assertTrue(opt2["fillsOriginationGap"])
        self.assertEqual(opt2["inflictsCurse"], "Burn")
        self.assertIn("origination_gap_fill", opt2["synergyTags"])
        self.assertIn("烈焰绝技", res["summaryText"])

    def test_closed_boon_modal_handled_gracefully(self) -> None:
        snap = _make_party_snapshot()
        res = pi.inspect_teammate_boon_choices(snap, target_seat=2)
        self.assertFalse(res["open"])
        self.assertIsNone(res["recommendedIndex"])
        self.assertEqual(res["options"], [])


class TestDiagnosePlayerAbilityIssue(unittest.TestCase):
    def test_out_of_mana_with_apollo_gain_and_custom_keybinds(self) -> None:
        state = {
            "hp": 72,
            "maxHp": 100,
            "mana": 0,
            "maxMana": 100,
            "requiredManaCost": 20,
            "traits": [{"name": "ApolloManaBoon", "rarity": "Rare", "level": 1}],
            "alive": True,
        }
        kb = {
            "deviceType": "keyboard_mouse",
            "Attack1": "Q",
            "Attack2": "左键",
            "Attack3": "右键",
        }
        diag = pi.diagnose_player_ability_issue(state, keybinds=kb, ability="special")

        self.assertFalse(diag["ready"])
        self.assertEqual(diag["primaryCause"], "out_of_mana")
        self.assertEqual(diag["deviceType"], "keyboard_mouse")
        self.assertIn("蓝都空了", diag["coachReply"])
        self.assertIn("Q", diag["coachReply"])
        self.assertIn("右键", diag["coachReply"])

    def test_reserved_mana_and_xbox_gamepad_keybinds(self) -> None:
        state = {
            "hp": 80,
            "maxHp": 100,
            "mana": 5,
            "maxMana": 100,
            "reservedMana": 90,
            "requiredManaCost": 20,
            "traits": [{"name": "HeraManaBoon"}],
        }
        diag = pi.diagnose_player_ability_issue(state, keybinds={"deviceType": "xbox"}, ability="Attack3")
        self.assertEqual(diag["primaryCause"], "mana_reserved")
        self.assertEqual(diag["deviceType"], "gamepad_xbox")
        self.assertEqual(diag["resolvedKeybinds"]["Attack3"], "Y")

    def test_input_blocked_unbound_hex_cooldown_and_ready(self) -> None:
        # Input blocked (move-only combat lock)
        blk = pi.diagnose_player_ability_issue({"blocked": ["stock:LastStand"], "blockMoveOnly": True, "mana": 100, "maxMana": 100})
        self.assertEqual(blk["primaryCause"], "combat_control_blocked")

        # Unbound key
        unb = pi.diagnose_player_ability_issue({"mana": 100, "maxMana": 100}, keybinds={"Attack1": "--"}, ability="cast")
        self.assertEqual(unb["primaryCause"], "key_unbound")
        self.assertIsNone(unb["resolvedKeybinds"]["Attack1"])

        # Hex uncharged
        hx = pi.diagnose_player_ability_issue(
            {"mana": 60, "maxMana": 100, "traits": [{"name": "SpellLaserTrait"}], "spellCharge": 40, "spellManaRequired": 100},
            keybinds={"deviceType": "ps5"},
            ability="hex",
        )
        self.assertEqual(hx["primaryCause"], "hex_not_charged")
        self.assertIn("R2", hx["actionableSteps"][0])

        # Cooldown
        cd = pi.diagnose_player_ability_issue({"mana": 80, "maxMana": 100, "cooldowns": {"HephaestusBlast": 4.2}})
        self.assertEqual(cd["primaryCause"], "on_cooldown")

        # Ready
        ok = pi.diagnose_player_ability_issue({"hp": 100, "maxHp": 100, "mana": 100, "maxMana": 100})
        self.assertTrue(ok["ready"])
        self.assertEqual(ok["primaryCause"], "ready")


class TestComputeSquadDirectiveAndAntiCheat(unittest.TestCase):
    def test_come_here_and_clearance_avoidance(self) -> None:
        res = pi.compute_squad_directive(
            "你过来一下",
            self_pos=(100.0, 100.0),
            teammate_pos=(500.0, 100.0),
            nearby_clearance={"open": ["NE", "SE", "N", "S"], "blocked": ["E"]},
            teammate_seat=1,
        )
        self.assertTrue(res["valid"])
        self.assertEqual(res["normalizedIntent"], "come_here")
        self.assertEqual(res["directFast"]["objective"], "go_to_ally")
        self.assertTrue(res["astarTarget"]["clearanceAdjusted"])
        self.assertNotEqual(res["astarTarget"]["y"], 100.0)

    def test_spread_aoe_respects_min_distance_and_forbidden_zone(self) -> None:
        res = pi.compute_squad_directive(
            "离我远点防 AOE",
            self_pos=(460.0, 400.0),
            teammate_pos=(400.0, 400.0),
            forbidden_zones=[{"x": 820.0, "y": 400.0, "radius": 220.0}],
            teammate_seat=1,
        )
        self.assertTrue(res["valid"])
        self.assertEqual(res["normalizedIntent"], "spread_aoe")
        self.assertEqual(res["combatPlan"]["stance"], "dodge_first")
        wx, wy = res["astarTarget"]["x"], res["astarTarget"]["y"]
        self.assertGreaterEqual(math.hypot(wx - 400.0, wy - 400.0), 360.0)
        self.assertGreaterEqual(math.hypot(wx - 820.0, wy - 400.0), 220.0)

    def test_crowd_control_and_pull_aggro_use_only_visible_enemies_and_d047_rule(self) -> None:
        snap = _make_party_snapshot()
        # Add an offscreen enemy right next to an offscreen coordinate & confirm it is strictly excluded
        cc = pi.compute_squad_directive(
            "帮我控怪",
            self_pos=(500.0, 400.0),
            teammate_pos=(320.0, 410.0),
            enemies=snap["enemies"],
            viewport=snap["viewport"],
            teammate_seat=1,
        )
        self.assertTrue(cc["valid"])
        self.assertEqual(cc["normalizedIntent"], "crowd_control")
        self.assertEqual(cc["visibleEnemyCount"], 1)
        self.assertEqual(cc["combatPlan"]["primarySkill"], "cast")
        self.assertEqual([e["key"] for e in cc["targetEnemies"]], ["3:10"])

        pull = pi.compute_squad_directive(
            "拉一下追我的怪",
            self_pos=(500.0, 400.0),
            teammate_pos=(320.0, 410.0),
            enemies=snap["enemies"],
            viewport=snap["viewport"],
            teammate_seat=1,
        )
        self.assertTrue(pull["valid"])
        self.assertEqual(pull["normalizedIntent"], "pull_aggro")
        self.assertEqual(pull["targetEnemy"]["key"], "3:10")
        self.assertEqual(pull["combatPlan"]["squadDirective"]["aggroProbability"], 0.8)
        self.assertIn("80%", pull["aggroRuleNote"])
        self.assertGreaterEqual(
            math.hypot(pull["astarTarget"]["kiteX"] - 320.0, pull["astarTarget"]["kiteY"] - 410.0),
            340.0,
        )

    def test_visit_poi_fishing_and_cauldron_with_unlock_gate(self) -> None:
        locked = pi.compute_squad_directive(
            "去码头钓鱼",
            self_pos=(200.0, 200.0),
            room_name="Hub_Main",
            world_upgrades={},
            unlocked_tools={},
        )
        self.assertTrue(locked["valid"])
        self.assertEqual(locked["normalizedIntent"], "visit_poi")
        self.assertEqual(locked["poiMetadata"]["poiId"], "fishing_pier")
        self.assertFalse(locked["unlocked"])
        self.assertIn("WorldUpgradeFishingPoint", locked["missingPrerequisites"])
        self.assertIn("ToolFishingRod", locked["missingPrerequisites"])

        cauldron = pi.compute_squad_directive(
            "visit_poi",
            self_pos=(200.0, 200.0),
            poi="去大釜看配方",
            room_name="Hub_PreRun",
        )
        self.assertTrue(cauldron["valid"])
        self.assertTrue(cauldron["unlocked"])
        self.assertTrue(cauldron["needsRoomSwitch"])
        self.assertEqual(cauldron["poiMetadata"]["objectId"], 558175)
        self.assertEqual(cauldron["directFast"]["objective"], "go_to_door")

    def test_anti_cheat_sanitization_strips_offscreen_and_internal_fields(self) -> None:
        snap = _make_party_snapshot()
        clean = pi.sanitize_snapshot(snap)

        self.assertNotIn("rngState", clean)
        self.assertNotIn("enemyCooldowns", clean)
        self.assertEqual(len(clean["enemies"]), 1)
        enemy = clean["enemies"][0]
        self.assertEqual(enemy["key"], "3:10")
        for forbidden in ("cooldowns", "aiState", "skills", "nextAttack", "act", "aggroTable"):
            self.assertNotIn(forbidden, enemy)


class TestUnixCLIAndSkillContract(unittest.TestCase):
    def test_cli_help_and_json_subcommands(self) -> None:
        script = str(TOOLS_PLAYER / "party_inspector.py")

        help_proc = subprocess.run(
            [sys.executable, script, "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(help_proc.returncode, 0, help_proc.stderr)
        for sub in ("party", "boon", "diagnose", "directive", "camp"):
            self.assertIn(sub, help_proc.stdout)

        with tempfile.TemporaryDirectory() as td:
            snap_path = Path(td) / "snap.json"
            snap_path.write_text(json.dumps(_make_party_snapshot(), ensure_ascii=False), encoding="utf-8")

            p_party = subprocess.run(
                [sys.executable, script, "party", "--snapshot", str(snap_path), "--json"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_party.returncode, 0, p_party.stderr)
            party_out = json.loads(p_party.stdout)
            self.assertEqual(party_out["seatCount"], 2)
            self.assertEqual(party_out["origination"]["curseGap"], 1)

            p_boon = subprocess.run(
                [sys.executable, script, "boon", "--snapshot", str(snap_path), "--seat", "1", "--json"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_boon.returncode, 0, p_boon.stderr)
            boon_out = json.loads(p_boon.stdout)
            self.assertEqual(boon_out["recommendedName"], "HestiaSpecialBoon")

            p_dir = subprocess.run(
                [
                    sys.executable,
                    script,
                    "directive",
                    "--intent",
                    "pull_aggro",
                    "--self-pos",
                    "500,400",
                    "--teammate-pos",
                    "320,410",
                    "--snapshot",
                    str(snap_path),
                    "--json",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_dir.returncode, 0, p_dir.stderr)
            dir_out = json.loads(p_dir.stdout)
            self.assertTrue(dir_out["valid"])
            self.assertEqual(dir_out["visibleEnemyCount"], 1)

            # Stdin '-' support on diagnose
            state_json = json.dumps({
                "mana": 0,
                "maxMana": 100,
                "requiredManaCost": 15,
                "traits": [{"name": "ApolloManaBoon"}],
            })
            p_diag = subprocess.run(
                [sys.executable, script, "diagnose", "--state", "-", "--ability", "Attack3", "--json"],
                input=state_json,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_diag.returncode, 0, p_diag.stderr)
            diag_out = json.loads(p_diag.stdout)
            self.assertEqual(diag_out["primaryCause"], "out_of_mana")
            self.assertIn("Q", diag_out["coachReply"])

    def test_squad_tactics_skill_no_bom_slow_only_and_no_glyph_restriction(self) -> None:
        skill_path = TOOLS_PLAYER / "skills" / "squad-tactics" / "SKILL.md"
        self.assertTrue(skill_path.is_file(), f"missing {skill_path}")
        raw_bytes = skill_path.read_bytes()
        self.assertFalse(raw_bytes.startswith(b"\xef\xbb\xbf"), "SKILL.md must be UTF-8 without BOM")

        text = raw_bytes.decode("utf-8")
        # Strictly assert ZERO Chinese font/glyph whitelist restrictions in SKILL.md
        forbidden_glyph_terms = (
            "字库",
            "缺字",
            "白名单字",
            "zh_cn_glyphs",
            "LatoBold",
            "星号",
            "glyph",
        )
        for term in forbidden_glyph_terms:
            self.assertNotIn(term.lower(), text.lower(), f"SKILL.md must not mention glyph restriction term: {term}")

        # Verify UTF-8 without BOM for party_inspector.py and this test file as well
        self.assertFalse((TOOLS_PLAYER / "party_inspector.py").read_bytes().startswith(b"\xef\xbb\xbf"))
        self.assertFalse(Path(__file__).read_bytes().startswith(b"\xef\xbb\xbf"))

        # Verify discovery and role filtering via tools/player/skills.py
        slow_docs = player_skills.load_skills(role="slow")
        fast_docs = player_skills.load_skills(role="fast")
        self.assertIn("squad-tactics", player_skills.skill_names(slow_docs))
        self.assertNotIn("squad-tactics", player_skills.skill_names(fast_docs))
        doc = next(d for d in slow_docs if d.name == "squad-tactics")
        self.assertEqual(doc.applies_to, ("slow",))


if __name__ == "__main__":
    unittest.main()
