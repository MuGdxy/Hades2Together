"""tools/bots: target assignment, action decisions, output formats, hit tally."""

from __future__ import annotations

import json
import math
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools" / "bots"))

import bots  # noqa: E402
import policy  # noqa: E402


def seats(*ids):
    return {s: policy.Seat() for s in ids}


class AssignTest(unittest.TestCase):
    def setUp(self):
        self.p = policy.Params()

    def test_two_seats_get_different_targets(self):
        # Both heroes are nearest to A; the cheapest distinct assignment wins.
        heroes = {1: (0.0, 0.0), 2: (100.0, 0.0)}
        enemies = {"A": (50.0, 0.0), "B": (600.0, 0.0), "C": (-900.0, 0.0)}
        s = seats(1, 2)
        got = policy.assign(heroes, enemies, s, 0.0, self.p)
        # 1->A (50) + 2->B (500) = 550 beats 1->C + 2->A (950) and 1->B 2->A.
        self.assertEqual(got, {1: "A", 2: "B"})
        self.assertEqual((s[1].target, s[2].target), ("A", "B"))

    def test_shared_only_when_fewer_enemies_than_seats(self):
        heroes = {1: (0.0, 0.0), 2: (100.0, 0.0)}
        got = policy.assign(heroes, {"A": (50.0, 0.0)}, seats(1, 2), 0.0, self.p)
        self.assertEqual(got, {1: "A", 2: "A"})

    def test_reassign_when_target_disappears(self):
        heroes = {1: (0.0, 0.0), 2: (1000.0, 0.0)}
        s = seats(1, 2)
        policy.assign(heroes, {"A": (10.0, 0.0), "B": (990.0, 0.0), "C": (300.0, 0.0)}, s, 0.0, self.p)
        self.assertEqual((s[1].target, s[2].target), ("A", "B"))
        # A dies at t=0.2 (inside min_hold): seat 1 moves on at once, seat 2 keeps B.
        got = policy.assign(heroes, {"B": (990.0, 0.0), "C": (300.0, 0.0)}, s, 0.2, self.p)
        self.assertEqual(got, {1: "C", 2: "B"})
        self.assertEqual(s[1].since, 0.2)
        self.assertEqual(s[1].switches, 1)
        self.assertEqual(s[2].switches, 0)

    def test_min_hold_pins_a_live_target(self):
        heroes = {1: (0.0, 0.0)}
        s = seats(1)
        policy.assign(heroes, {"A": (500.0, 0.0)}, s, 0.0, self.p)
        # A much nearer enemy appears at t=0.5 (< min_hold 1.0): keep A.
        got = policy.assign(heroes, {"A": (500.0, 0.0), "B": (10.0, 0.0)}, s, 0.5, self.p)
        self.assertEqual(got[1], "A")
        # After min_hold: B is 490 nearer, more than switch_margin 200: switch.
        got = policy.assign(heroes, {"A": (500.0, 0.0), "B": (10.0, 0.0)}, s, 1.5, self.p)
        self.assertEqual(got[1], "B")

    def test_shared_pin_released_when_a_second_enemy_appears(self):
        heroes = {1: (0.0, 0.0), 2: (100.0, 0.0)}
        s = seats(1, 2)
        policy.assign(heroes, {"A": (50.0, 0.0)}, s, 0.0, self.p)
        self.assertEqual((s[1].target, s[2].target), ("A", "A"))
        # B appears at t=0.3, inside min_hold: the shared pin does not hold
        # both seats on A; seat 2 (nearer to B) takes it.
        got = policy.assign(heroes, {"A": (50.0, 0.0), "B": (400.0, 0.0)}, s, 0.3, self.p)
        self.assertEqual(got, {1: "A", 2: "B"})

    def test_switch_margin_hysteresis(self):
        heroes = {1: (0.0, 0.0)}
        s = seats(1)
        policy.assign(heroes, {"A": (400.0, 0.0)}, s, 0.0, self.p)
        # B is 150 nearer (< margin 200): stay on A even after min_hold.
        got = policy.assign(heroes, {"A": (400.0, 0.0), "B": (250.0, 0.0)}, s, 2.0, self.p)
        self.assertEqual(got[1], "A")
        # B 250 nearer (> 200): switch.
        got = policy.assign(heroes, {"A": (400.0, 0.0), "B": (150.0, 0.0)}, s, 3.0, self.p)
        self.assertEqual(got[1], "B")
        # Oscillating distances around the edge do not flip back: A is now the
        # challenger and needs to be 200 nearer than B.
        got = policy.assign(heroes, {"A": (100.0, 0.0), "B": (150.0, 0.0)}, s, 5.0, self.p)
        self.assertEqual(got[1], "B")

    def test_absent_hero_and_no_enemies(self):
        s = seats(1, 2)
        got = policy.assign({1: (0.0, 0.0)}, {"A": (1.0, 0.0)}, s, 0.0, self.p)
        self.assertEqual(got, {1: "A", 2: None})
        got = policy.assign({1: (0.0, 0.0), 2: (5.0, 5.0)}, {}, s, 1.0, self.p)
        self.assertEqual(got, {1: None, 2: None})
        self.assertIsNone(s[1].target)

    def test_snapshot_filters(self):
        ents = [
            {"k": "1:1", "c": "hero", "s": 1, "x": 10, "y": 20, "hp": 30, "mhp": 30},
            {"k": "1:2", "c": "hero", "s": 2, "x": 30, "y": 40},
            {"k": "1:3", "c": "unit", "n": "Brawler", "x": 1, "y": 2, "hp": 50, "mhp": 50, "al": True},
            {"k": "1:4", "c": "unit", "n": "Dead", "x": 1, "y": 2, "hp": 0, "al": False},
            {"k": "1:5", "c": "unit", "n": "Zero", "x": 1, "y": 2, "hp": 0},
            {"k": "1:6", "c": "obj", "x": 1, "y": 2},
            {"k": "1:7", "c": "unit", "n": "NoPos"},
        ]
        self.assertEqual(sorted(policy.enemies_of(ents)), ["1:3"])
        self.assertEqual(policy.enemies_of(ents)["1:3"], (1.0, 2.0, 50, 50, "Brawler"))
        self.assertEqual(policy.heroes_of(ents), {1: (10.0, 20.0, 30, 30, None), 2: (30.0, 40.0, None, None, None)})
        ents[0]["a"] = 147.5
        self.assertEqual(policy.heroes_of(ents)[1], (10.0, 20.0, 30, 30, 147.5))


class DecideTest(unittest.TestCase):
    def setUp(self):
        self.p = policy.Params()

    def test_approach_full_stick_toward_target(self):
        s = policy.Seat()
        mx, my, b = policy.decide((0.0, 0.0), (300.0, 400.0), s, 0.0, self.p)
        self.assertAlmostEqual(mx, 0.6)
        self.assertAlmostEqual(my, 0.8)
        self.assertEqual(b, ())
        self.assertEqual(s.mode, "approach")

    def test_in_range_faces_and_presses_on_cadence(self):
        s = policy.Seat()
        # 180 units straight down: attack mode, stick 0.2 toward the target.
        mx, my, b = policy.decide((0.0, 0.0), (0.0, 180.0), s, 10.0, self.p)
        self.assertEqual(s.mode, "attack")
        self.assertAlmostEqual(mx, 0.0)
        self.assertAlmostEqual(my, 0.2)
        self.assertEqual(b, ("attack",))
        self.assertEqual(s.presses, 1)
        self.assertEqual(s.last_press, 10.0)
        # Held for press (0.2 s), released for release (0.2 s), then again.
        self.assertEqual(policy.decide((0, 0), (0, 200), s, 10.15, self.p)[2], ("attack",))
        self.assertEqual(policy.decide((0, 0), (0, 200), s, 10.25, self.p)[2], ())
        self.assertEqual(policy.decide((0, 0), (0, 200), s, 10.35, self.p)[2], ())
        self.assertEqual(policy.decide((0, 0), (0, 200), s, 10.40, self.p)[2], ("attack",))
        self.assertEqual(s.presses, 2)
        self.assertEqual(s.last_press, 10.40)

    def test_attack_range_hysteresis(self):
        s = policy.Seat()
        policy.decide((0, 0), (220, 0), s, 0.0, self.p)
        self.assertEqual(s.mode, "approach")  # 220 > attack_enter 200
        policy.decide((0, 0), (195, 0), s, 0.1, self.p)
        self.assertEqual(s.mode, "attack")
        # Target steps back to 240 (< attack_leave 250): keep swinging.
        mx, _, _ = policy.decide((0, 0), (240, 0), s, 0.2, self.p)
        self.assertEqual(s.mode, "attack")
        self.assertAlmostEqual(mx, 0.2)
        mx, _, b = policy.decide((0, 0), (260, 0), s, 0.3, self.p)
        self.assertEqual(s.mode, "approach")
        self.assertEqual((mx, b), (1.0, ()))

    def test_idle_without_target_and_retreat(self):
        s = policy.Seat()
        self.assertEqual(policy.decide((0, 0), None, s, 0.0, self.p), (0.0, 0.0, ()))
        self.assertEqual(s.mode, "idle")
        p = policy.Params(retreat_hp=0.3)
        mx, my, b = policy.decide((0.0, 0.0, 5, 30), (100.0, 0.0), s, 1.0, p)
        self.assertEqual((mx, my, b), (-1.0, -0.0, ()))
        self.assertEqual(s.mode, "retreat")
        # Retreat off by default even at low HP.
        mx, _, _ = policy.decide((0.0, 0.0, 5, 30), (100.0, 0.0), policy.Seat(), 1.0, self.p)
        self.assertAlmostEqual(mx, 0.2)


class AimTest(unittest.TestCase):
    """Stock angle frame and the aim gate (docs/bots.md, Aim)."""

    def setUp(self):
        self.p = policy.Params()

    def test_screen_angle_frame(self):
        # world y grows downward; stock angle 90 is up the screen.
        self.assertAlmostEqual(policy.screen_angle((0, 0), (10, 0)), 0.0)
        self.assertAlmostEqual(policy.screen_angle((0, 0), (0, -10)), 90.0)
        self.assertAlmostEqual(policy.screen_angle((0, 0), (-10, 0)), 180.0)
        self.assertAlmostEqual(policy.screen_angle((0, 0), (0, 10)), 270.0)
        self.assertAlmostEqual(policy.angle_diff(350, 10), 20.0)
        self.assertAlmostEqual(policy.angle_diff(148, -28), 176.0)
        self.assertAlmostEqual(policy.angle_diff(0, 180), 180.0)

    def test_unaligned_facing_turns_without_pressing(self):
        s = policy.Seat()
        # Target straight right (angle 0); hero faces 148 (the live seat 1 cursor angle).
        mx, my, b = policy.decide((0.0, 0.0, 30, 30, 148.0), (150.0, 0.0), s, 5.0, self.p)
        self.assertEqual(s.mode, "attack")
        self.assertEqual(b, ())
        self.assertAlmostEqual(mx, self.p.face_scale)
        self.assertAlmostEqual(my, 0.0)
        self.assertEqual((s.presses, s.aim_waits), (0, 1))
        # Facing now within tolerance: the press starts this step.
        mx, my, b = policy.decide((0.0, 0.0, 30, 30, 10.0), (150.0, 0.0), s, 5.05, self.p)
        self.assertEqual(b, ("attack",))
        self.assertEqual((s.presses, s.unaligned, s.wait_since), (1, 0, None))
        # A press already held is not cut by a later facing change.
        self.assertEqual(policy.decide((0.0, 0.0, 30, 30, 90.0), (150.0, 0.0), s, 5.15, self.p)[2], ("attack",))

    def test_long_wait_turns_harder(self):
        s = policy.Seat()
        hero = (0.0, 0.0, 30, 30, 148.0)
        mx, _, b = policy.decide(hero, (150.0, 0.0), s, 1.0, self.p)
        self.assertAlmostEqual(mx, self.p.face_scale)
        mx, _, b = policy.decide(hero, (150.0, 0.0), s, 1.0 + self.p.turn_after + 1e-6, self.p)
        self.assertEqual(b, ())
        self.assertAlmostEqual(mx, self.p.turn_scale)
        # Aligned again: the press goes out with the small facing stick.
        mx, _, b = policy.decide((0.0, 0.0, 30, 30, 5.0), (150.0, 0.0), s, 1.3, self.p)
        self.assertEqual(b, ("attack",))
        self.assertAlmostEqual(mx, self.p.face_scale)

    def test_wait_is_bounded(self):
        s = policy.Seat()
        hero = (0.0, 0.0, 30, 30, 148.0)
        self.assertEqual(policy.decide(hero, (150.0, 0.0), s, 1.0, self.p)[2], ())
        self.assertEqual(policy.decide(hero, (150.0, 0.0), s, 1.0 + self.p.aim_wait_max - 0.01, self.p)[2], ())
        self.assertEqual(policy.decide(hero, (150.0, 0.0), s, 1.0 + self.p.aim_wait_max, self.p)[2], ("attack",))
        self.assertEqual((s.presses, s.unaligned), (1, 1))

    def test_gate_off_or_unknown_facing_presses_at_once(self):
        s = policy.Seat()
        off = policy.Params(aim_gate=False)
        self.assertEqual(policy.decide((0.0, 0.0, 30, 30, 148.0), (150.0, 0.0), s, 1.0, off)[2], ("attack",))
        s = policy.Seat()
        self.assertEqual(policy.decide((0.0, 0.0, 30, 30, None), (150.0, 0.0), s, 1.0, self.p)[2], ("attack",))

    def test_approach_clears_a_pending_wait(self):
        s = policy.Seat()
        policy.decide((0.0, 0.0, 30, 30, 148.0), (150.0, 0.0), s, 1.0, self.p)
        self.assertIsNotNone(s.wait_since)
        policy.decide((0.0, 0.0, 30, 30, 148.0), (400.0, 0.0), s, 1.1, self.p)
        self.assertEqual(s.mode, "approach")
        self.assertIsNone(s.wait_since)

    def test_aim_tally(self):
        tally = bots.AimTally([1, 2])
        heroes = {1: (0.0, 0.0, 30, 30, 148.0), 2: (0.0, 0.0, 30, 30, 0.0)}
        enemies = {"e1": (100.0, 0.0, 10, 10, "Brawler"), "e2": (0.0, 100.0, 10, 10, "Guard")}
        keys = {"2:1": 1, "2:41": 2}
        targets = {1: "e1", 2: "e2"}
        row = tally.fired({"k": "proj", "o": "2:1", "a": 148.0, "n": "ProjectileStaffSwing1"}, keys, heroes, enemies,
                          targets, 1.0)
        self.assertEqual((row["seat"], row["diff"], row["targetAngle"], row["facing"]), (1, 148.0, 0.0, 148.0))
        tally.fired({"o": "2:41", "a": 265.0, "n": "ProjectileStaffSwing1"}, keys, heroes, enemies, targets, 1.1)
        tally.fired({"o": "2:41", "a": 275.0}, keys, heroes, enemies, targets, 1.2)
        tally.fired({"o": "2:41", "a": 300.0}, keys, heroes, enemies, targets, 1.3)
        self.assertIsNone(tally.fired({"o": "2:9", "a": 0.0}, keys, heroes, enemies, targets, 1.4))  # not a seat
        self.assertIsNone(tally.fired({"o": "2:41", "a": 0.0}, keys, heroes, enemies, {2: None}, 1.5))
        two = tally.summary(2)
        self.assertEqual((two["fired"], two["untargeted"], two["median"], two["within15"], two["within30"]),
                         (3, 1, 5.0, 2, 3))
        self.assertAlmostEqual(two["p90"], 5 + (30 - 5) * 0.8)
        self.assertEqual(tally.summary(1)["median"], 148.0)
        self.assertIsNone(bots.percentile([], 0.5))


class AimTest(unittest.TestCase):
    """D044: the aim travels in the samples; the tally compares shots with it
    and pairs guest local fires with the authority's shots."""

    def test_aim_formats(self):
        self.assertEqual(bots.guest_command(17, 0.2, 0.0, ("attack",), 359.94), "17\n0.200 0.000 attack 0.35 359.9\n")

    def test_parse_fire(self):
        self.assertEqual(bots.parse_fire("fire\t100.250\t45.0\tnone\t7\n"),
                         {"utc": 100.25, "local": 45.0, "atCount": 45.0, "authority": None, "fired": 7.0})
        # The settled facing (6th field) is the local facing when present.
        self.assertEqual(bots.parse_fire("fire\t1.0\t10.0\t50.0\t3\t48.0")["local"], 48.0)
        self.assertIsNone(bots.parse_fire("bogus\t1"))

    def test_tally_aim_and_local_pairing(self):
        tally = bots.AimTally([2])
        heroes = {2: (0.0, 0.0, 10, 10, 90.0)}
        enemies = {"e": (0.0, -100.0, 10, 10, "Brawler")}  # straight up the screen: 90 degrees
        tally.aims[2] = 0.0  # aimed right, away from the target
        row = tally.fired({"o": "h2", "a": 2.0, "n": "P"}, {"h2": 2}, heroes, enemies, {2: "e"}, 1.0, 100.0)
        self.assertEqual(row["diffAim"], 2.0)
        self.assertEqual(row["diff"], 88.0)
        tally.local_fire({"utc": 200.0, "local": 10.0})  # nothing within the window
        tally.local_fire({"utc": 99.7, "local": 10.0})   # further than the next one
        tally.local_fire({"utc": 99.95, "local": 80.0})  # nearest: pairs
        summary = tally.summary(2)
        row = tally.rows[2][0]
        self.assertEqual(row["diffLocal"], 10.0)  # local facing vs the authority facing 90
        self.assertEqual(row["localDt"], -0.05)
        self.assertEqual(summary["aim"]["median"], 2.0)
        self.assertEqual(summary["local"]["n"], 1)
        self.assertEqual(tally.unpaired_local[2], 2)
        # A later shot nearer to the early fire: global nearest-first pairing.
        tally.fired({"o": "h2", "a": 2.0, "n": "P"}, {"h2": 2}, heroes, enemies, {2: "e"}, 1.0, 99.72)
        tally.summary(2)
        self.assertEqual(tally.rows[2][1]["localDt"], -0.02)
        self.assertEqual(tally.unpaired_local[2], 1)

    def test_skew_turns_attack_stick_only(self):
        p = policy.Params(skew=90.0, aim_gate=False)
        seat = policy.Seat()
        hero, target = (0.0, 0.0), (100.0, 0.0)
        mx, my, b = policy.decide(hero, target, seat, 0.0, p)
        self.assertEqual(b, ("attack",))
        # Target to the right; 90 degrees counter-clockwise on screen is up (y < 0).
        self.assertAlmostEqual(mx, 0.0, places=6)
        self.assertAlmostEqual(my, -p.face_scale, places=6)
        far = policy.decide(hero, (1000.0, 0.0), policy.Seat(), 0.0, p)
        self.assertEqual(far, (1.0, 0.0, ()))  # approach is not skewed


class OutputTest(unittest.TestCase):
    def test_formats(self):
        self.assertEqual(bots.guest_command(17, 0.12345, -1, ("attack",)), "17\n0.123 -1.000 attack 0.35\n")

    def test_guest_command_parses_like_own_seat(self):
        # OwnInput.parseCommand: id line, then `x y tokens seconds`, |x|,|y| <= 1,
        # semantic tokens, seconds 0-600.
        text = bots.guest_command(1733070000123, -1.0, 0.2, ("attack",))
        lines = text.splitlines()
        self.assertTrue(lines[0].isdigit())
        x, y, b, s = lines[1].split()
        self.assertTrue(abs(float(x)) <= 1 and abs(float(y)) <= 1 and b == "attack" and 0 < float(s) <= 600)

    def test_guest_output_replaces_with_new_ids(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = bots.GuestOutput(Path(tmp))
            out.send(1.0, 0.0, (), 0.0)
            first = (Path(tmp) / "own-input.txt").read_text()
            out.send(0.5, 0.0, ("attack",), 0.05)  # within the period: skipped
            self.assertEqual((Path(tmp) / "own-input.txt").read_text(), first)
            out.send(0.5, 0.0, ("attack",), 0.1)
            second = (Path(tmp) / "own-input.txt").read_text()
            self.assertGreater(int(second.split()[0]), int(first.split()[0]))
            self.assertTrue(second.endswith("0.500 0.000 attack 0.35\n"))
            out.stop()
            self.assertEqual(len((Path(tmp) / "own-input.txt").read_text().split()), 1)
            self.assertEqual(sorted(os.listdir(tmp)), ["own-input.txt"])


class TallyTest(unittest.TestCase):
    def test_hits_per_seat_and_distinct_time(self):
        t = bots.Tally([1, 2])
        for line in ("hit\t1.0\t1\t40000\t501\tBrawler\t20\tWeaponStaffSwing\t0",
                     "hit\t1.5\t2\t1000001\t502\tWringer\t25\tWeaponStaffSwing2\t1",
                     "hit\t1.6\t0\t9\t502\tWringer\t3\t-\t0",
                     "bad line"):
            h = bots.parse_hit(line)
            if h:
                t.hit(h)
        self.assertEqual((t.seats[1]["hits"], t.seats[1]["damage"], t.seats[1]["kills"]), (1, 20.0, 0))
        self.assertEqual((t.seats[2]["hits"], t.seats[2]["damage"], t.seats[2]["kills"]), (1, 25.0, 1))
        self.assertEqual(t.other["hits"], 1)
        s = seats(1, 2)
        s[1].mode = s[2].mode = "attack"
        t.clock(0.5, s, {1: "A", 2: "B"}, alive=2)
        t.clock(0.25, s, {1: "A", 2: "A"}, alive=1)
        s[2].mode = "approach"
        t.clock(0.25, s, {1: "A", 2: "B"}, alive=3)
        t.clock(1.0, s, {1: "A", 2: None}, alive=2)
        self.assertEqual(t.time, {"both": 1.0, "assignedDistinct": 0.75, "attackingBoth": 0.75, "attackingDistinct": 0.5,
                                  "twoPlus": 0.75, "twoPlusDistinct": 0.75, "twoPlusAttackingBoth": 0.5,
                                  "twoPlusAttackingDistinct": 0.5})
        t.dmg({"k": "dmg", "e": "1:3", "amt": 20}, {"1:3"})
        t.dmg({"k": "dmg", "e": "1:1", "amt": 5}, {"1:3"})
        self.assertEqual(t.ev2, {"dmg": 2, "amount": 25, "enemyDmg": 1, "enemyAmount": 20})

    def test_tail_reads_only_new_whole_lines(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "dual-hits.tsv"
            path.write_text("old\n")
            tail = bots.Tail(path)
            with open(path, "a") as f:
                f.write("a\nb")
            self.assertEqual(tail.lines(), ["a"])
            with open(path, "a") as f:
                f.write("c\n")
            self.assertEqual(tail.lines(), ["bc"])


class WatchMergeTest(unittest.TestCase):
    def test_parts_merge_by_tick(self):
        w = bots.Watch.__new__(bots.Watch)
        w.parts = {}
        self.assertIsNone(w._merge({"t": "snap2", "tick": 5, "part": 1, "parts": 2, "ents": [{"k": "a"}]}))
        whole = w._merge({"t": "snap2", "tick": 5, "part": 2, "parts": 2, "ents": [{"k": "b"}]})
        self.assertEqual([e["k"] for e in whole["ents"]], ["a", "b"])
        self.assertNotIn("parts", whole)
        self.assertEqual(w._merge({"t": "snap2", "tick": 6, "ents": []})["tick"], 6)


class BinWireProtocolTest(unittest.TestCase):
    """D137 W11-C: Pure BinWire v1 handshake & snapshot decode for DuoBots and trace.py replay."""

    def test_make_hello_advertises_bin_v1(self):
        hello = bots.make_hello()
        self.assertEqual(
            hello,
            {"t": "hello", "name": "DuoBots", "protocol": 1, "view": 2, "watch": True, "bin": 1},
        )

    def test_watch_tcp_handshake_and_binwire_stream(self):
        import socket
        import struct
        import threading

        trace = bots._codec
        got_hello = {}
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
        port = srv.getsockname()[1]
        srv.listen(1)

        snap = {
            "t": "snap2",
            "v": 2,
            "tick": 100,
            "time": 10.0,
            "room": {"name": "F_Combat01", "inst": 3, "exits": False, "combat": True},
            "ack": [0, 0],
            "hud": [False, False],
            "ents": [
                {"k": "3:1", "id": 40000, "c": "hero", "n": "_PlayerUnit", "s": 1, "x": 100.5, "y": 200.0, "a": 90.0, "hp": 50, "mhp": 50, "al": True},
                {"k": "3:5", "id": 50005, "c": "unit", "n": "Brawler", "x": 350.0, "y": 200.5, "a": 180.0, "hp": 120, "mhp": 120, "al": True},
            ],
        }
        ev = {
            "t": "ev2",
            "v": 2,
            "tick": 100,
            "list": [{"k": "proj", "p": "3:p1", "n": "ProjectileStaffSwing1", "o": "3:1", "a": 45.0}],
        }

        def serve():
            conn, _ = srv.accept()
            try:
                conn.settimeout(3.0)
                hdr = conn.recv(4)
                (n,) = struct.unpack(">I", hdr)
                body = b""
                while len(body) < n:
                    body += conn.recv(n - len(body))
                got_hello.update(trace.decode(body))
                enc = trace.BinWireEncoder()
                conn.sendall(trace.frame(trace.make_welcome(watch=True)))
                conn.sendall(trace.frame_bytes(enc.encode_snap(snap)))
                conn.sendall(trace.frame_bytes(enc.encode_ev2(ev)))
            finally:
                conn.close()
                srv.close()

        t = threading.Thread(target=serve, daemon=True)
        t.start()
        watch = bots.Watch("127.0.0.1", port, deadline=5.0)
        try:
            got_snap, got_events = None, []
            deadline = bots.time.monotonic() + 3.0
            while bots.time.monotonic() < deadline and (got_snap is None or not got_events):
                s, evs = watch.poll()
                if s is not None:
                    got_snap = s
                got_events.extend(evs)
                if got_snap is None or not got_events:
                    bots.time.sleep(0.01)
            self.assertEqual(got_hello.get("bin"), 1)
            self.assertTrue(watch.welcomed)
            self.assertIsNone(watch.error)
            self.assertIsNotNone(got_snap)
            heroes = policy.heroes_of(got_snap["ents"])
            enemies = policy.enemies_of(got_snap["ents"])
            self.assertEqual(heroes[1][:2], (100.5, 200.0))
            self.assertEqual(enemies["3:5"][:2], (350.0, 200.5))
            self.assertEqual(enemies["3:5"][4], "Brawler")
            self.assertEqual(len(got_events), 1)
            self.assertEqual(got_events[0]["n"], "ProjectileStaffSwing1")
        finally:
            watch.close()
            t.join(timeout=3.0)

    def test_cross_language_lua_binwire_snap_lane1_ev2_and_server_join(self):
        import shutil
        import subprocess

        texlua = shutil.which("texlua")
        if not texlua:
            self.skipTest("texlua not available on PATH")

        lua_script = r"""
local root = arg[1]
local env = setmetatable({
  rom = { game = {}, data = {}, log = { info = function() end, warning = function() end } },
  config = { allowWatch = true },
}, { __index = _G })
env._G = env
local mods = {}
function env.import(p)
  if not mods[p] then mods[p] = assert(loadfile(root .. "/src/" .. p, "t", env))() end
  return mods[p]
end
local Server = env.import("authority/server.lua")
local Session = env.import("protocol/session.lua")
local BinWire = env.import("protocol/bin_wire.lua")
local Messages = env.import("protocol/messages.lua")
local NetBudget = env.import("protocol/net_budget.lua")
local Codec = env.import("protocol/codec.lua")

local function toHex(b) return (b:gsub(".", function(c) return ("%02x"):format(c:byte()) end)) end
local function frame4(b)
  local n = #b
  return string.char(math.floor(n/16777216)%256, math.floor(n/65536)%256, math.floor(n/256)%256, n%256) .. b
end

-- 1. Verify production Server:join ACCEPTS DuoBots hello with bin=1
local sent, finished = {}, nil
local peer = { stream = {
  send = function(_, msg) sent[#sent + 1] = msg; return true, 10 end,
  finish = function(_, reason) finished = reason end,
  close = function() end,
} }
local srv = setmetatable({ session = Session.new("serve", 4), peers = { peer }, clock = os.clock, game = {} }, { __index = Server })
srv:join(peer, { t = "hello", name = "DuoBots", protocol = 1, view = 2, watch = true, bin = BinWire.VERSION }, 0)
assert(peer.watch == true and finished == nil, "Server:join must accept DuoBots hello")
assert(sent[1] and sent[1].t == "welcome" and sent[1].watch == true and sent[1].bin == 1, "welcome must carry bin=1")

-- 2. Emit real Lua BinWire TAG_SNAP keyframe -> TAG_LANE1 delta -> TAG_EV
local enc = BinWire.newEncoder()
local l1 = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K)
local s1 = Messages.snap2(10, 1.0, { name = "F_Combat01", inst = 5, exits = false, combat = true }, { 0, 0 }, {
  { k = "5:1", id = 40000, c = "hero", n = "_PlayerUnit", s = 1, x = 100.5, y = 200.0, a = 45.0, hp = 50, mhp = 50, al = true },
  { k = "5:2", id = 50002, c = "unit", n = "Brawler", x = 300.0, y = 220.0, a = 180.0, hp = 80, mhp = 80, al = true },
  { k = "5:3", id = 50003, c = "unit", n = "Wringer", x = 500.0, y = 250.0, a = 90.0, hp = 40, mhp = 40, al = true },
}, { { hp = 50, mhp = 50, mp = 50, mmp = 50 }, false }, { "Host", "Bot" })
local bSnap = BinWire.encodeSnap(enc, s1)
BinWire.seedBaseline(l1, 10, { entities = s1.ents, time = 1.0, roomInst = 5 })

local s2Ents = {
  { k = "5:1", c = "hero", x = 140.5, y = 210.5, a = 90.0, hp = 50, mhp = 50, al = true },
  { k = "5:2", c = "unit", x = 280.0, y = 225.0, a = 180.0, hp = 60, mhp = 80, al = true },
  -- 5:3 despawned!
}
local bLane1 = assert(BinWire.encodeDelta(l1, 11, { entities = s2Ents, time = 1.05, roomInst = 5, ack = { 3, 0 } }, 10))
local bEv = BinWire.encodeEv2(enc, Messages.ev2(11, {
  { k = "anim", e = "5:2", clip = "Enemy_Brawler_HitStun" },
  { k = "dmg", e = "5:2", amt = 20 },
}))
local wire = frame4(Codec.encode(sent[1])) .. frame4(bSnap) .. frame4(bLane1) .. frame4(bEv)
io.write(toHex(wire))
"""
        with tempfile.TemporaryDirectory() as tmp:
            script_path = Path(tmp) / "gen_binwire.lua"
            script_path.write_text(lua_script, encoding="utf-8")
            proc = subprocess.run(
                [texlua, str(script_path), str(ROOT)],
                capture_output=True,
                text=True,
                check=True,
                timeout=15,
            )
        wire_bytes = bytes.fromhex(proc.stdout.strip())
        w = bots.Watch.__new__(bots.Watch)
        w.buffer = bytearray()
        w.decoder = bots._codec.BinWireDecoder()
        w.parts = {}
        w.welcomed = False
        w.error = None
        w.closed = False

        snap, events = w.feed_bytes(wire_bytes)
        self.assertTrue(w.welcomed)
        self.assertIsNone(w.error)
        self.assertFalse(w.closed)
        self.assertIsNotNone(snap)
        self.assertEqual(snap["tick"], 11)
        self.assertEqual(snap["ack"], [3, 0])
        self.assertEqual(snap["room"]["name"], "F_Combat01")
        heroes = policy.heroes_of(snap["ents"])
        enemies = policy.enemies_of(snap["ents"])
        self.assertEqual(heroes[1][:2], (140.5, 210.5))
        self.assertEqual(sorted(enemies.keys()), ["5:2"])  # 5:3 despawned!
        self.assertEqual(enemies["5:2"], (280.0, 225.0, 60, 80, "Brawler"))
        self.assertEqual(len(events), 2)
        self.assertEqual(events[0], {"k": "anim", "e": "5:2", "clip": "Enemy_Brawler_HitStun"})
        self.assertEqual(events[1], {"k": "dmg", "e": "5:2", "amt": 20})

    def test_trace_replay_sends_bin_v1_welcome_and_binwire_snaps(self):
        import socket
        import struct
        import threading
        from types import SimpleNamespace

        trace = bots._codec

        def free_port() -> int:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.bind(("127.0.0.1", 0))
            p = s.getsockname()[1]
            s.close()
            return p

        def recv_frame(sock: socket.socket) -> bytes:
            hdr = b""
            while len(hdr) < 4:
                chunk = sock.recv(4 - len(hdr))
                if not chunk:
                    raise EOFError("closed")
                hdr += chunk
            (n,) = struct.unpack(">I", hdr)
            body = b""
            while len(body) < n:
                chunk = sock.recv(n - len(body))
                if not chunk:
                    raise EOFError("closed")
                body += chunk
            return body

        with tempfile.TemporaryDirectory() as tmp:
            trace_path = Path(tmp) / "mini.h2ttrace"
            snap = {
                "t": "snap2",
                "v": 2,
                "tick": 1000,
                "time": 600.0,
                "room": {"name": "F_Combat01", "inst": 1, "exits": False, "combat": True},
                "ack": [0, 0, 0, 0],
                "hud": [False, {"hp": 30, "mhp": 30, "mp": 60, "mmp": 60}, False, False],
                "ents": [{"k": "1:5", "id": 40388, "c": "unit", "n": "Brawler", "x": 550.0, "y": 650.0, "a": 0.0, "hp": 255, "mhp": 255, "al": True}],
            }
            trace.write_trace(trace_path, 2, 1000, 4, [(0, snap)])

            # Case A: legacy hello WITHOUT bin -> rejected with unsupported_bin_version
            port_a = free_port()
            rc_a = []
            th_a = threading.Thread(
                target=lambda: rc_a.append(trace.replay(SimpleNamespace(trace=str(trace_path), port=port_a, state=None, hold=0.05, wait=5.0))),
                daemon=True,
            )
            th_a.start()
            bots.time.sleep(0.05)
            with socket.create_connection(("127.0.0.1", port_a), timeout=3.0) as cli:
                cli.settimeout(3.0)
                cli.sendall(trace.frame({"t": "hello", "name": "Legacy", "protocol": 1, "view": 2}))
                err_msg = trace.decode(recv_frame(cli))
            th_a.join(timeout=3.0)
            self.assertEqual(err_msg, {"t": "error", "reason": "unsupported_bin_version"})
            self.assertEqual(rc_a, [2])

            # Case B: D137 v1 hello WITH bin=1 -> receives welcome(bin=1, generation=1) + BinWire TAG_SNAP
            port_b = free_port()
            rc_b = []
            th_b = threading.Thread(
                target=lambda: rc_b.append(trace.replay(SimpleNamespace(trace=str(trace_path), port=port_b, state=None, hold=0.05, wait=5.0))),
                daemon=True,
            )
            th_b.start()
            bots.time.sleep(0.05)
            with socket.create_connection(("127.0.0.1", port_b), timeout=3.0) as cli:
                cli.settimeout(3.0)
                cli.sendall(trace.frame({"t": "hello", "name": "Guest", "protocol": 1, "view": 2, "bin": 1}))
                welcome = trace.decode(recv_frame(cli))
                raw_snap = recv_frame(cli)
            th_b.join(timeout=3.0)
            self.assertEqual(welcome, {"t": "welcome", "protocol": 1, "playerId": 2, "maxPlayers": 4, "bin": 1, "generation": 1})
            self.assertEqual(raw_snap[0], trace.TAG_SNAP)
            decoded_snap = trace.BinWireDecoder().decode_frame(raw_snap)
            self.assertEqual(decoded_snap["tick"], 1000)
            self.assertEqual(decoded_snap["ents"][0]["n"], "Brawler")
            self.assertEqual(rc_b, [0])


if __name__ == "__main__":
    unittest.main()
