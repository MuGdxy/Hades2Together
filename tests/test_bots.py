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
        self.assertEqual(b, 0)
        self.assertEqual(s.mode, "approach")

    def test_in_range_faces_and_presses_on_cadence(self):
        s = policy.Seat()
        # 180 units straight down: attack mode, stick 0.2 toward the target.
        mx, my, b = policy.decide((0.0, 0.0), (0.0, 180.0), s, 10.0, self.p)
        self.assertEqual(s.mode, "attack")
        self.assertAlmostEqual(mx, 0.0)
        self.assertAlmostEqual(my, 0.2)
        self.assertEqual(b, 2)
        self.assertEqual(s.presses, 1)
        self.assertEqual(s.last_press, 10.0)
        # Held for press (0.2 s), released for release (0.2 s), then again.
        self.assertEqual(policy.decide((0, 0), (0, 200), s, 10.15, self.p)[2], 2)
        self.assertEqual(policy.decide((0, 0), (0, 200), s, 10.25, self.p)[2], 0)
        self.assertEqual(policy.decide((0, 0), (0, 200), s, 10.35, self.p)[2], 0)
        self.assertEqual(policy.decide((0, 0), (0, 200), s, 10.40, self.p)[2], 2)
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
        self.assertEqual((mx, b), (1.0, 0))

    def test_idle_without_target_and_retreat(self):
        s = policy.Seat()
        self.assertEqual(policy.decide((0, 0), None, s, 0.0, self.p), (0.0, 0.0, 0))
        self.assertEqual(s.mode, "idle")
        p = policy.Params(retreat_hp=0.3)
        mx, my, b = policy.decide((0.0, 0.0, 5, 30), (100.0, 0.0), s, 1.0, p)
        self.assertEqual((mx, my, b), (-1.0, -0.0, 0))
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
        self.assertEqual(b, 0)
        self.assertAlmostEqual(mx, self.p.face_scale)
        self.assertAlmostEqual(my, 0.0)
        self.assertEqual((s.presses, s.aim_waits), (0, 1))
        # Facing now within tolerance: the press starts this step.
        mx, my, b = policy.decide((0.0, 0.0, 30, 30, 10.0), (150.0, 0.0), s, 5.05, self.p)
        self.assertEqual(b, 2)
        self.assertEqual((s.presses, s.unaligned, s.wait_since), (1, 0, None))
        # A press already held is not cut by a later facing change.
        self.assertEqual(policy.decide((0.0, 0.0, 30, 30, 90.0), (150.0, 0.0), s, 5.15, self.p)[2], 2)

    def test_long_wait_turns_harder(self):
        s = policy.Seat()
        hero = (0.0, 0.0, 30, 30, 148.0)
        mx, _, b = policy.decide(hero, (150.0, 0.0), s, 1.0, self.p)
        self.assertAlmostEqual(mx, self.p.face_scale)
        mx, _, b = policy.decide(hero, (150.0, 0.0), s, 1.0 + self.p.turn_after + 1e-6, self.p)
        self.assertEqual(b, 0)
        self.assertAlmostEqual(mx, self.p.turn_scale)
        # Aligned again: the press goes out with the small facing stick.
        mx, _, b = policy.decide((0.0, 0.0, 30, 30, 5.0), (150.0, 0.0), s, 1.3, self.p)
        self.assertEqual(b, 2)
        self.assertAlmostEqual(mx, self.p.face_scale)

    def test_wait_is_bounded(self):
        s = policy.Seat()
        hero = (0.0, 0.0, 30, 30, 148.0)
        self.assertEqual(policy.decide(hero, (150.0, 0.0), s, 1.0, self.p)[2], 0)
        self.assertEqual(policy.decide(hero, (150.0, 0.0), s, 1.0 + self.p.aim_wait_max - 0.01, self.p)[2], 0)
        self.assertEqual(policy.decide(hero, (150.0, 0.0), s, 1.0 + self.p.aim_wait_max, self.p)[2], 2)
        self.assertEqual((s.presses, s.unaligned), (1, 1))

    def test_gate_off_or_unknown_facing_presses_at_once(self):
        s = policy.Seat()
        off = policy.Params(aim_gate=False)
        self.assertEqual(policy.decide((0.0, 0.0, 30, 30, 148.0), (150.0, 0.0), s, 1.0, off)[2], 2)
        s = policy.Seat()
        self.assertEqual(policy.decide((0.0, 0.0, 30, 30, None), (150.0, 0.0), s, 1.0, self.p)[2], 2)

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
        self.assertEqual(bots.host_line(1, 0.2, 0.0, 2, 90.0), "input 1 0.200 0.000 Attack2 aim 90.0")
        self.assertEqual(bots.guest_command(17, 0.2, 0.0, 2, 359.94), "17\n0.200 0.000 2 0.35 359.9\n")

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
        self.assertEqual(b, 2)
        # Target to the right; 90 degrees counter-clockwise on screen is up (y < 0).
        self.assertAlmostEqual(mx, 0.0, places=6)
        self.assertAlmostEqual(my, -p.face_scale, places=6)
        far = policy.decide(hero, (1000.0, 0.0), policy.Seat(), 0.0, p)
        self.assertEqual(far, (1.0, 0.0, 0))  # approach is not skewed


class OutputTest(unittest.TestCase):
    def test_formats(self):
        self.assertEqual(bots.host_line(1, 0.6, -0.8, 0), "input 1 0.600 -0.800")
        self.assertEqual(bots.host_line(1, 0.0, 0.2, 2), "input 1 0.000 0.200 Attack2")
        self.assertEqual(bots.guest_command(17, 0.12345, -1, 2), "17\n0.123 -1.000 2 0.35\n")

    def test_guest_command_parses_like_own_seat(self):
        # Own.parseCommand: id line, then `x y buttons seconds`, |x|,|y| <= 1,
        # buttons 0-3 or 16, seconds 0-600.
        text = bots.guest_command(1733070000123, -1.0, 0.2, 2)
        lines = text.splitlines()
        self.assertTrue(lines[0].isdigit())
        x, y, b, s = lines[1].split()
        self.assertTrue(abs(float(x)) <= 1 and abs(float(y)) <= 1 and b in "0123" and 0 < float(s) <= 600)

    def test_guest_output_replaces_with_new_ids(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = bots.GuestOutput(Path(tmp))
            out.send(1.0, 0.0, 0, 0.0)
            first = (Path(tmp) / "own-input.txt").read_text()
            out.send(0.5, 0.0, 2, 0.05)  # within the period: skipped
            self.assertEqual((Path(tmp) / "own-input.txt").read_text(), first)
            out.send(0.5, 0.0, 2, 0.1)
            second = (Path(tmp) / "own-input.txt").read_text()
            self.assertGreater(int(second.split()[0]), int(first.split()[0]))
            self.assertTrue(second.endswith("0.500 0.000 2 0.35\n"))
            out.stop()
            self.assertEqual(len((Path(tmp) / "own-input.txt").read_text().split()), 1)
            self.assertEqual(sorted(os.listdir(tmp)), ["own-input.txt"])

    def test_host_output_appends_on_change_or_refresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = bots.HostOutput(Path(tmp))
            out.send(1, 0, 0, 0.0)
            out.send(1, 0, 0, 0.1)   # unchanged, before refresh
            out.send(0.2, 0, 2, 0.15)
            out.send(0.2, 0, 2, 0.7)  # unchanged, refresh after 0.5 s
            lines = (Path(tmp) / "commands.txt").read_text().splitlines()
            self.assertEqual(lines, ["input 1 1.000 0.000", "input 1 0.200 0.000 Attack2", "input 1 0.200 0.000 Attack2"])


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


if __name__ == "__main__":
    unittest.main()
