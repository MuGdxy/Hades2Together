"""Test-only duo bots for the dual package (docs/bots.md).

    python tools/bots/bots.py start [--seats 1,2] [--seconds N]   # background run
    python tools/bots/bots.py status                              # JSON
    python tools/bots/bots.py stop
    python tools/bots/bots.py run [--seats 1,2] [--seconds N]     # foreground (start uses this)

Perception: a seatless watch connection to the authority (hello view = 2,
watch = true; the dual authority has allowWatch). Each step assigns every
present seat an enemy (policy.assign) and turns it into a stock input
(policy.decide):
  seat 1: lines `input 1 <x> <y> [Attack2]` appended to the authority's
          commands.txt (the queue `h2t.ps1 input` writes, as tools/trace/fight.lua);
  seat 2: the guest's own seat CLI file own-input.txt (src/client/own_seat.lua),
          replaced every 0.1 s with a new id and one 0.35 s segment, so the same
          sample drives the guest's local hero (stock pad sampler) and goes with
          its seq to the authority.
Hits per seat come from the authority probe's dual-hits.tsv (stock
DamageEnemy, triggerArgs.AttackerId -> seat; tools/dual/hits.lua); ev2 `dmg`
totals are kept as a cross-check. Local fires of seat 2 come from the guest
probe's dual-probe-state.txt (CurrentRun.WeaponsFiredRecord, padSeq/padApplied).
Aim: every ev2 `proj` owned by a seat hero is compared with the direction
to that seat's target (AimTally, aim-<run>.jsonl). `--mouse off` (default)
writes `usemouse off` to the authority's dual-aim.txt first: stock aims at
the cursor while UseMouse is true, and /AllowControlHotSwap=false keeps it
there for a virtual pad (tools/dual/aim.lua).
No window input, no GUI.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import math
import os
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import policy  # noqa: E402

_spec = importlib.util.spec_from_file_location("h2t_trace_codec", HERE.parent / "trace" / "trace.py")
_codec = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_codec)

STEP = 0.05          # control loop period (20 Hz)
GUEST_PERIOD = 0.1   # own-input.txt rewrite period (Own.poll reads every 0.1 s)
GUEST_SEGMENT = 0.35 # each rewrite holds its sample this long (covers a late poll)
HOST_REFRESH = 0.5   # seat 1: resend an unchanged sample this often
TIMELINE_PERIOD = 1.0
STATE_PERIOD = 0.25


# ------------------------------------------------------------------ paths ----


def bots_dir() -> Path:
    path = Path(os.environ.get("H2T_BOTS_DIR") or Path(os.environ["USERPROFILE"]) / "Hades2Together" / "bots")
    path.mkdir(parents=True, exist_ok=True)
    return path


def dual_info() -> dict:
    store = Path(os.environ.get("H2T_DUAL_ROOT") or Path(os.environ["USERPROFILE"]) / "Hades2Together" / "dual")
    pointer = store / "current.txt"
    if not pointer.exists():
        raise SystemExit("No dual package. Run h2t.ps1 dual prepare first.")
    root = Path(pointer.read_text(encoding="utf-8-sig").strip())
    info = json.loads((root / "dual.json").read_text(encoding="utf-8-sig"))
    host, _, port = str(info.get("Endpoint") or "127.0.0.1:27780").partition(":")
    return {
        "root": root,
        "host": host or "127.0.0.1",
        "port": int(port or 27780),
        "authority": root / "authority" / "profile" / "Hades2Together",
        "guest": root / "guest" / "profile" / "Hades2Together",
        "guestView": bool(info.get("GuestView")),
    }


# ---------------------------------------------------------------- outputs ----


class HostOutput:
    """Seat 1: the authority command queue (commands.txt, Bridge.sync)."""

    def __init__(self, control: Path, seat: int = 1):
        self.path, self.seat = control / "commands.txt", seat
        self.last, self.sent_at, self.lines = None, -1.0, 0

    def send(self, mx: float, my: float, buttons: int, now: float, force: bool = False):
        line = host_line(self.seat, mx, my, buttons)
        if not force and line == self.last and now - self.sent_at < HOST_REFRESH:
            return
        with open(self.path, "ab") as f:
            f.write(line.encode("ascii") + b"\n")
        self.last, self.sent_at, self.lines = line, now, self.lines + 1


def host_line(seat: int, mx: float, my: float, buttons: int) -> str:
    action = " Attack2" if buttons & 2 else (" Attack1" if buttons & 1 else "")
    return f"input {seat} {mx:.3f} {my:.3f}{action}"


class GuestOutput:
    """Seat 2: the guest's own seat command file (own-input.txt, Own.poll)."""

    def __init__(self, control: Path):
        self.path = control / "own-input.txt"
        self.id = int(time.time() * 1000)
        self.written_at, self.writes, self.failures = -1.0, 0, 0

    def send(self, mx: float, my: float, buttons: int, now: float, force: bool = False):
        if not force and now - self.written_at < GUEST_PERIOD - 1e-3:
            return
        self.id = max(self.id + 1, int(time.time() * 1000))
        self._replace(guest_command(self.id, mx, my, buttons))
        self.written_at = now

    def stop(self):
        self.id = max(self.id + 1, int(time.time() * 1000))
        self._replace(f"{self.id}\n")

    def _replace(self, text: str):
        temp = self.path.with_name(f"own-input.txt.{self.id}.tmp")
        temp.write_bytes(text.encode("ascii"))
        # Atomic replace; the guest may hold the file open for a moment.
        for _ in range(20):
            try:
                os.replace(temp, self.path)
                self.writes += 1
                return
            except PermissionError:
                time.sleep(0.005)
        self.failures += 1
        try:
            temp.unlink()
        except OSError:
            pass


def guest_command(command_id: int, mx: float, my: float, buttons: int) -> str:
    return f"{command_id}\n{mx:.3f} {my:.3f} {int(buttons)} {GUEST_SEGMENT}\n"


# ------------------------------------------------------------- perception ----


class Watch:
    def __init__(self, host: str, port: int, deadline: float = 60.0):
        stop = time.monotonic() + deadline
        while True:
            try:
                self.sock = socket.create_connection((host, port), timeout=2)
                break
            except OSError:
                if time.monotonic() > stop:
                    raise SystemExit(f"authority port {host}:{port} unavailable")
                time.sleep(0.5)
        self.sock.sendall(_codec.frame({"t": "hello", "name": "DuoBots", "protocol": 1, "view": 2, "watch": True}))
        self.sock.setblocking(False)
        self.buffer = bytearray()
        self.parts: dict = {}
        self.closed = False

    def poll(self):
        """New messages: (latest whole snap2 or None, list of ev2 events)."""
        while True:
            try:
                data = self.sock.recv(65536)
            except BlockingIOError:
                break
            except OSError:
                self.closed = True
                break
            if not data:
                self.closed = True
                break
            self.buffer += data
        latest, events = None, []
        while len(self.buffer) >= 4:
            (length,) = struct.unpack(">I", self.buffer[:4])
            if len(self.buffer) < 4 + length:
                break
            msg = _codec.decode(bytes(self.buffer[4 : 4 + length]))
            del self.buffer[: 4 + length]
            if not isinstance(msg, dict):
                continue
            if msg.get("t") == "snap2":
                whole = self._merge(msg)
                if whole:
                    latest = whole
            elif msg.get("t") == "ev2":
                events.extend(e for e in msg.get("list") or [] if isinstance(e, dict))
        return latest, events

    def _merge(self, msg):
        parts = msg.get("parts")
        if not parts:
            return msg
        tick = msg.get("tick")
        got = self.parts.setdefault(tick, {})
        got[msg.get("part")] = msg
        for old in [t for t in self.parts if t != tick and (t or 0) < (tick or 0)]:
            del self.parts[old]
        if len(got) < parts:
            return None
        whole = dict(msg)
        whole["ents"] = [e for i in sorted(got) for e in got[i].get("ents") or []]
        whole.pop("part", None)
        whole.pop("parts", None)
        del self.parts[tick]
        return whole

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


class Tail:
    """Lines appended to a file after construction."""

    def __init__(self, path: Path):
        self.path = path
        self.offset = path.stat().st_size if path.exists() else 0
        self.rest = b""

    def lines(self):
        if not self.path.exists():
            return []
        try:
            with open(self.path, "rb") as f:
                f.seek(self.offset)
                data = f.read()
        except OSError:
            return []
        self.offset += len(data)
        data = self.rest + data
        *whole, self.rest = data.split(b"\n")
        return [w.decode("utf-8", "replace").rstrip("\r") for w in whole if w.strip()]


def parse_hit(line: str):
    """A dual-hits.tsv `hit` line -> dict, or None."""
    cols = line.split("\t")
    if len(cols) < 9 or cols[0] != "hit":  # later columns: damage intermediates (tools/dual/hits.lua)
        return None
    try:
        return {"t": float(cols[1]), "seat": int(cols[2]), "attacker": cols[3], "victim": cols[4], "name": cols[5],
                "amount": float(cols[6]), "weapon": cols[7], "killed": cols[8] == "1"}
    except ValueError:
        return None


def read_fields(path: Path) -> dict:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return {}
    out = {}
    for word in text.split():
        key, eq, value = word.partition("=")
        if eq:
            out[key] = value
    return out


# ----------------------------------------------------------------- tallies ----


def percentile(values, q: float):
    """Linear-interpolated percentile of a list (None when empty)."""
    if not values:
        return None
    v = sorted(values)
    pos = (len(v) - 1) * q
    lo = int(math.floor(pos))
    hi = min(lo + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (pos - lo)


class AimTally:
    """Per seat: the angle between each fired hero projectile (ev2 `proj`
    `a`, the stock projectile Angle) and the direction from the hero to the
    seat's target at that moment; also the hero facing (snap2 `a`)."""

    def __init__(self, seats):
        self.rows = {s: [] for s in seats}
        self.untargeted = {s: 0 for s in seats}

    def fired(self, event: dict, hero_keys: dict, heroes: dict, enemies: dict, targets: dict, t: float):
        seat = hero_keys.get(event.get("o"))
        if seat not in self.rows:
            return None
        a = event.get("a")
        hero = heroes.get(seat)
        key = targets.get(seat)
        target = enemies.get(key) if key else None
        if not isinstance(a, (int, float)) or hero is None or target is None:
            self.untargeted[seat] += 1
            return None
        want = policy.screen_angle(hero, target)
        facing = hero[4] if len(hero) >= 5 else None
        row = {"t": round(t, 3), "seat": seat, "proj": event.get("n"), "projAngle": round(float(a) % 360.0, 1),
               "facing": None if facing is None else round(facing % 360.0, 1), "targetAngle": round(want, 1),
               "target": key, "distance": round(policy.distance(hero, target), 1),
               "diff": round(policy.angle_diff(float(a), want), 1)}
        self.rows[seat].append(row)
        return row

    def summary(self, seat) -> dict:
        diffs = [r["diff"] for r in self.rows.get(seat, [])]

        def r1(v):
            return None if v is None else round(v, 1)
        return {"fired": len(diffs), "untargeted": self.untargeted.get(seat, 0), "median": r1(percentile(diffs, 0.5)),
                "p90": r1(percentile(diffs, 0.9)), "max": r1(max(diffs) if diffs else None),
                "within15": sum(1 for d in diffs if d <= 15), "within30": sum(1 for d in diffs if d <= 30)}


class Tally:
    """Per seat hits from dual-hits.tsv, ev2 dmg totals, the distinct-target clock."""

    def __init__(self, seats):
        self.seats = {s: {"hits": 0, "damage": 0.0, "kills": 0, "firstHitAt": None, "lastHitAt": None,
                          "victims": {}} for s in seats}
        self.other = {"hits": 0, "damage": 0.0, "kills": 0}
        self.ev2 = {"dmg": 0, "amount": 0.0, "enemyDmg": 0, "enemyAmount": 0.0}
        self.time = {"both": 0.0, "assignedDistinct": 0.0, "attackingBoth": 0.0, "attackingDistinct": 0.0,
                     "twoPlus": 0.0, "twoPlusDistinct": 0.0, "twoPlusAttackingBoth": 0.0,
                     "twoPlusAttackingDistinct": 0.0}

    def hit(self, h: dict):
        row = self.seats.get(h["seat"])
        if row is None:
            self.other["hits"] += 1
            self.other["damage"] += h["amount"]
            self.other["kills"] += int(h["killed"])
            return
        row["hits"] += 1
        row["damage"] += h["amount"]
        row["kills"] += int(h["killed"])
        row["firstHitAt"] = row["firstHitAt"] or h["t"]
        row["lastHitAt"] = h["t"]
        row["victims"][h["name"]] = row["victims"].get(h["name"], 0) + 1

    def dmg(self, event: dict, enemy_keys):
        amount = event.get("amt") if isinstance(event.get("amt"), (int, float)) else 0
        self.ev2["dmg"] += 1
        self.ev2["amount"] += amount
        if event.get("e") in enemy_keys:
            self.ev2["enemyDmg"] += 1
            self.ev2["enemyAmount"] += amount

    def clock(self, dt: float, seats: dict, targets: dict, pair=(1, 2), alive: int = 0):
        """Distinct-target time. The twoPlus* clocks count only while at least
        two enemies are alive (with one enemy the seats must share it)."""
        a, b = pair
        if a not in seats or b not in seats:
            return
        ta, tb = targets.get(a), targets.get(b)
        if ta is None or tb is None:
            return
        distinct = ta != tb
        attacking = seats[a].mode == "attack" and seats[b].mode == "attack"
        time = self.time
        time["both"] += dt
        time["assignedDistinct"] += dt if distinct else 0.0
        time["attackingBoth"] += dt if attacking else 0.0
        time["attackingDistinct"] += dt if attacking and distinct else 0.0
        if alive >= 2:
            time["twoPlus"] += dt
            time["twoPlusDistinct"] += dt if distinct else 0.0
            time["twoPlusAttackingBoth"] += dt if attacking else 0.0
            time["twoPlusAttackingDistinct"] += dt if attacking and distinct else 0.0


# --------------------------------------------------------------------- run ----


def parse_seats(text: str) -> list[int]:
    seats = sorted({int(s) for s in text.split(",") if s.strip()})
    if not seats or any(s not in (1, 2) for s in seats):
        raise SystemExit("--seats takes 1, 2 or 1,2 (seat 1 = authority host, seat 2 = guest own seat)")
    return seats


def set_mouse(info: dict, mode: str, only=("authority",)):
    """Queue `usemouse on|off` for the authority's aim probe (tools/dual/aim.lua).

    Only the authority: the guest's default-deny gate refuses SetConfigOption
    UseMouse (a player setting) and counts it in gatePersist, and the guest's
    local hero does not deal the seat's damage. The guest probe only reads
    the value back."""
    for name in only:
        with open(info[name] / "dual-aim.txt", "a", encoding="ascii") as f:
            f.write(f"usemouse {mode}\n")


def write_json(path: Path, value):
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_text(json.dumps(value, indent=1, sort_keys=False), encoding="utf-8")
    for _ in range(20):
        try:
            os.replace(temp, path)
            return
        except PermissionError:
            time.sleep(0.01)


def run(args) -> int:
    seats_wanted = parse_seats(args.seats)
    info = dual_info()
    out_dir = bots_dir()
    run_id = time.strftime("%Y%m%d-%H%M%S")
    state_path, timeline_path = out_dir / "state.json", out_dir / f"timeline-{run_id}.jsonl"
    stop_path = out_dir / "stop.txt"
    if stop_path.exists():
        stop_path.unlink()
    p = policy.Params(aim_gate=not args.no_aim_gate)
    seats = {s: policy.Seat() for s in seats_wanted}
    outputs = {}
    if 1 in seats:
        outputs[1] = HostOutput(info["authority"])
    if 2 in seats:
        if not info["guestView"]:
            raise SystemExit("seat 2 needs a guest view package (dual prepare ... guestview)")
        outputs[2] = GuestOutput(info["guest"])
    hits_tail = Tail(info["authority"] / "dual-hits.tsv")
    probe_path = info["guest"] / "dual-probe-state.txt"
    probe_start = read_fields(probe_path)
    tally = Tally(seats_wanted)
    aim = AimTally(seats_wanted)
    aim_path = out_dir / f"aim-{run_id}.jsonl"
    aim_state = {"authority": info["authority"] / "dual-aim-state.txt", "guest": info["guest"] / "dual-aim-state.txt"}
    # The stock value before this run; restored at the end so a later normal
    # game exit cannot write UseMouse=false back into the settings file.
    mouse_before = {k: read_fields(v).get("useMouse") for k, v in aim_state.items()}
    if args.mouse == "off":
        set_mouse(info, "off")
    watch = Watch(info["host"], info["port"])
    started = time.time()
    t0 = time.monotonic()
    finish = t0 + args.seconds
    snap, last_step, next_timeline, next_state = None, t0, t0, t0
    combat_seen, cleared_at, reason = False, None, "seconds"
    enemy_keys: set = set()
    distances = {s: None for s in seats}
    room = None
    timeline = open(timeline_path, "a", encoding="utf-8")
    aim_log = open(aim_path, "a", encoding="utf-8")
    targets: dict = {}

    def status(now_m: float, final: bool = False) -> dict:
        probe = read_fields(probe_path)
        guest = {}
        if 2 in seats:
            def delta(key):
                def number(v):
                    try:
                        return int(v)
                    except (TypeError, ValueError):
                        return 0
                if key not in probe:
                    return None
                return number(probe.get(key)) - number(probe_start.get(key))
            guest = {"firedLocal": delta("fired"), "padSeq": probe.get("padSeq"), "padApplied": probe.get("padApplied"),
                     "padSeqDelta": delta("padSeq"), "ownRun": probe.get("ownRun"),
                     "writes": outputs[2].writes, "writeFailures": outputs[2].failures}
        both = tally.time["both"]
        return {
            "run": run_id, "pid": os.getpid(), "state": "finished" if final else "running", "reason": reason if final else None,
            "startedAt": started, "elapsed": round(now_m - t0, 2), "seconds": args.seconds,
            "room": room, "combatSeen": combat_seen, "enemies": len(enemy_keys),
            "seats": {str(s): {
                "target": seats[s].target, "targetName": seats[s].extra.get("name"),
                "distance": None if distances[s] is None else round(distances[s], 1), "mode": seats[s].mode,
                "presses": seats[s].presses,
                "lastPressAt": None if seats[s].last_press is None else round(started + seats[s].last_press, 3),
                "switches": seats[s].switches,
                "hits": tally.seats[s]["hits"], "damage": tally.seats[s]["damage"], "kills": tally.seats[s]["kills"],
                "victims": tally.seats[s]["victims"],
                "inputs": getattr(outputs[s], "lines", None) or getattr(outputs[s], "writes", None),
            } for s in seats},
            "otherHits": tally.other, "ev2": tally.ev2,
            "time": {k: round(v, 2) for k, v in tally.time.items()},
            "distinctAttackingFraction": round(tally.time["attackingDistinct"] / tally.time["attackingBoth"], 3)
            if tally.time["attackingBoth"] > 0 else None,
            "distinctAssignedFraction": round(tally.time["assignedDistinct"] / both, 3) if both > 0 else None,
            "twoPlusDistinctFraction": round(tally.time["twoPlusDistinct"] / tally.time["twoPlus"], 3)
            if tally.time["twoPlus"] > 0 else None,
            "twoPlusAttackingDistinctFraction": round(
                tally.time["twoPlusAttackingDistinct"] / tally.time["twoPlusAttackingBoth"], 3)
            if tally.time["twoPlusAttackingBoth"] > 0 else None,
            "guest": guest, "timeline": str(timeline_path), "params": vars(p),
            "aim": {"mouse": args.mouse, "file": str(aim_path), "useMouseBefore": mouse_before,
                    "useMouse": {k: read_fields(v).get("useMouse") for k, v in aim_state.items()},
                    "seats": {str(s): dict(aim.summary(s), waits=seats[s].aim_waits, unaligned=seats[s].unaligned)
                              for s in seats}},
        }

    try:
        while True:
            now = time.monotonic()
            if now >= finish:
                reason = "seconds"
                break
            if stop_path.exists():
                reason = "stopped"
                break
            latest, events = watch.poll()
            if watch.closed:
                reason = "connection closed"
                break
            snap = latest or snap
            if snap is None:
                time.sleep(STEP)
                continue
            ents = snap.get("ents") or []
            enemies = policy.enemies_of(ents)
            # Every unit key, alive or not: a dmg event may name a unit that
            # dies before it is ever seen alive.
            enemy_keys |= {e["k"] for e in ents if e.get("c") == "unit" and "k" in e}
            heroes = policy.heroes_of(ents)
            hero_keys = {e["k"]: e["s"] for e in ents if e.get("c") == "hero" and isinstance(e.get("s"), int)}
            for e in events:
                if e.get("k") == "dmg":
                    tally.dmg(e, enemy_keys)
                elif e.get("k") == "proj":
                    # The targets of the previous step: the press that fired this.
                    row = aim.fired(e, hero_keys, heroes, enemies, targets, now - t0)
                    if row:
                        aim_log.write(json.dumps(row) + "\n")
            for line in hits_tail.lines():
                h = parse_hit(line)
                if h:
                    tally.hit(h)
            r = snap.get("room") or {}
            room = {"name": r.get("name"), "inst": r.get("inst"), "combat": r.get("combat"), "exits": r.get("exits"),
                    "sync": r.get("sync"), "tick": snap.get("tick")}
            if r.get("combat"):
                combat_seen = True
            if combat_seen and not r.get("combat") and not enemies:
                cleared_at = cleared_at or now
                if now - cleared_at >= 2.0:
                    reason = "cleared"
                    break
            else:
                cleared_at = None
            waiting = r.get("sync") == "waiting"
            targets = policy.assign(heroes, {} if waiting else enemies, seats, now - t0, p)
            for s, state in seats.items():
                hero, key = heroes.get(s), targets.get(s)
                target = enemies.get(key) if key else None
                state.extra["name"] = target[4] if target else None
                distances[s] = policy.distance(hero, target) if hero and target else None
                mx, my, buttons = policy.decide(hero, target, state, now - t0, p)
                outputs[s].send(mx, my, buttons, now)
            tally.clock(now - last_step, seats, targets, alive=len(enemies))
            last_step = now
            if now >= next_state:
                next_state = now + STATE_PERIOD
                write_json(state_path, status(now))
            if now >= next_timeline:
                next_timeline = now + TIMELINE_PERIOD
                st = status(now)
                timeline.write(json.dumps({"t": st["elapsed"], "room": room, "enemies": len(enemies), "seats": {
                    k: {f: v[f] for f in ("target", "targetName", "distance", "mode", "presses", "hits", "damage", "kills")}
                    for k, v in st["seats"].items()}, "guest": st["guest"]}) + "\n")
                timeline.flush()
            time.sleep(max(0.0, STEP - (time.monotonic() - now)))
    finally:
        if args.mouse == "off":
            set_mouse(info, "on", only=[k for k in ("authority",) if mouse_before.get(k) == "true"])
        for s, out in outputs.items():
            try:
                if s == 2:
                    out.stop()
                else:
                    out.send(0, 0, 0, time.monotonic(), force=True)
            except OSError:
                pass
        watch.close()
        # Late hit lines (the probe appends after the step that dealt them).
        time.sleep(0.5)
        for line in hits_tail.lines():
            h = parse_hit(line)
            if h:
                tally.hit(h)
        final = status(time.monotonic(), final=True)
        write_json(state_path, final)
        timeline.write(json.dumps({"final": final}) + "\n")
        timeline.close()
        aim_log.close()
    print(json.dumps(final, indent=1))
    return 0


# -------------------------------------------------------------- start/stop ----


def pid_alive(pid: int) -> bool:
    if os.name == "nt":
        out = subprocess.run(["tasklist", "/FI", f"PID eq {pid}", "/NH", "/FO", "CSV"], capture_output=True, text=True)
        return f'"{pid}"' in out.stdout
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def start(args) -> int:
    parse_seats(args.seats)
    out_dir = bots_dir()
    pid_path = out_dir / "bots.pid"
    if pid_path.exists():
        try:
            old = int(pid_path.read_text().split()[0])
        except (ValueError, IndexError):
            old = 0
        if old and pid_alive(old):
            raise SystemExit(f"bots already running (pid {old}); h2t.ps1 bots stop first")
    stop_path = out_dir / "stop.txt"
    if stop_path.exists():
        stop_path.unlink()
    state_path = out_dir / "state.json"
    if state_path.exists():
        state_path.unlink()
    log = open(out_dir / "bots.log", "ab")
    flags = 0
    if os.name == "nt":
        flags = subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS | subprocess.CREATE_NO_WINDOW
    extra = ["--mouse", args.mouse] + (["--no-aim-gate"] if args.no_aim_gate else [])
    process = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "run", "--seats", args.seats,
                                "--seconds", str(args.seconds)] + extra, stdout=log, stderr=log, stdin=subprocess.DEVNULL,
                               creationflags=flags, close_fds=True)
    pid_path.write_text(f"{process.pid}\n")
    print(json.dumps({"started": True, "pid": process.pid, "seats": parse_seats(args.seats), "seconds": args.seconds,
                      "state": str(state_path), "log": str(out_dir / "bots.log")}, indent=1))
    return 0


def status_cmd(args) -> int:
    out_dir = bots_dir()
    state_path = out_dir / "state.json"
    pid_path = out_dir / "bots.pid"
    pid = None
    if pid_path.exists():
        try:
            pid = int(pid_path.read_text().split()[0])
        except (ValueError, IndexError):
            pid = None
    result = {"running": bool(pid and pid_alive(pid)), "pid": pid}
    if state_path.exists():
        try:
            result.update(state=json.loads(state_path.read_text(encoding="utf-8")))
        except (OSError, ValueError):
            result.update(state=None)
    else:
        result.update(state=None)
    print(json.dumps(result, indent=1))
    return 0


def stop(args) -> int:
    out_dir = bots_dir()
    (out_dir / "stop.txt").write_text("stop\n")
    pid_path = out_dir / "bots.pid"
    pid = None
    if pid_path.exists():
        try:
            pid = int(pid_path.read_text().split()[0])
        except (ValueError, IndexError):
            pid = None
    deadline = time.monotonic() + 5
    while pid and pid_alive(pid) and time.monotonic() < deadline:
        time.sleep(0.2)
    killed = False
    if pid and pid_alive(pid):
        subprocess.run(["taskkill", "/PID", str(pid), "/F"], capture_output=True)
        killed = True
    state = None
    if (out_dir / "state.json").exists():
        try:
            state = json.loads((out_dir / "state.json").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            pass
    print(json.dumps({"stopped": True, "pid": pid, "killed": killed, "state": state}, indent=1))
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    for name in ("run", "start"):
        sp = sub.add_parser(name)
        sp.add_argument("--seats", default="1,2")
        sp.add_argument("--seconds", type=float, default=120.0)
        sp.add_argument("--mouse", choices=("off", "keep"), default="off",
                        help="off: stock UseMouse false on both instances first (default); keep: leave it")
        sp.add_argument("--no-aim-gate", action="store_true", help="press without waiting for the facing (old policy)")
    sub.add_parser("status")
    sub.add_parser("stop")
    args = parser.parse_args(argv)
    if getattr(args, "seconds", 1) <= 0 or getattr(args, "seconds", 1) > 1200:
        raise SystemExit("--seconds must be in (0, 1200]")
    return {"run": run, "start": start, "status": status_cmd, "stop": stop}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
