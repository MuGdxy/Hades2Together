#!/usr/bin/env python3
"""Test-only guest view traces (docs/guest-view.md, §9 of docs/research/guest-render.md).

    trace.py synth <out.h2ttrace | directory> [--scenario main|static|clips] [--seat 2] [--max-players 4]
                   [--room F_Combat01] [--origin X,Y] [--door-id N] [--door-name NAME]
                   [--proj-graphic NAME] [--reward NAME]
    trace.py info <trace>
    trace.py replay <trace> [--port 27780] [--state <json>] [--hold SECONDS] [--wait SECONDS]
    trace.py check <trace> <view-status.txt> [--content <Hades II/Content>]
    trace.py own <view-status.txt>          (own seat assertions only)

Trace file: one ASCII header line ``H2T-TRACE 2 <seat> <start tick> <maxPlayers>``,
then records of a 4-byte big-endian uint32 receive time (ms from the start)
followed by the TCP frame exactly as tcp.lua writes it (4-byte big-endian
length + Codec bytes). A trace holds no welcome.

``replay`` is a stand-in authority: it listens on the player port, takes the
guest's hello, answers with a welcome built from the header seat/maxPlayers
and then writes the records at their timestamps, so the guest receives them
through its real tcp.lua and client/connection.lua.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import select
import socket
import struct
import sys
import time
from pathlib import Path

PROTOCOL = 1

# ---------------------------------------------------------------- codec ----


def _encode_varu(v: int) -> bytes:
    out = bytearray()
    while v >= 128:
        out.append((v & 0x7F) | 0x80)
        v >>= 7
    out.append(v)
    return bytes(out)


def _read_varu(data: bytes, pos: int) -> tuple[int, int]:
    val = 0
    shift = 0
    for _ in range(8):
        if pos >= len(data):
            raise ValueError("codec truncated")
        b = data[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if b < 128:
            return val, pos
        shift += 7
    raise ValueError("codec varint overflow")


def encode(value) -> bytes:
    if value is None:
        return b"\x10"
    if value is False:
        return b"\x11"
    if value is True:
        return b"\x12"
    if isinstance(value, (int, float)):
        if isinstance(value, float) and (math.isnan(value) or math.isinf(value)):
            raise ValueError("non-finite number")
        if isinstance(value, int) or (isinstance(value, float) and value.is_integer()):
            iv = int(value)
            if 0 <= iv <= 63:
                return bytes((0xA0 + iv,))
            if 0 <= iv <= 9007199254740991:
                return b"\x13" + _encode_varu(iv)
            if -9007199254740991 <= iv < 0:
                return b"\x14" + _encode_varu(-iv)
        return b"\x15" + struct.pack(">d", float(value))
    if isinstance(value, str):
        data = value.encode("utf-8")
        n = len(data)
        if n <= 31:
            return bytes((0x80 + n,)) + data
        return b"\x16" + _encode_varu(n) + data
    if isinstance(value, (list, tuple)):
        n = len(value)
        hdr = bytes((0xE0 + n,)) if n <= 15 else (b"\x17" + _encode_varu(n))
        return hdr + b"".join(encode(v) for v in value)
    if isinstance(value, dict):
        if not value:
            return b"\xE0"
        keys = sorted(value)
        n = len(keys)
        out = [bytes((0xF0 + n,)) if n <= 15 else (b"\x18" + _encode_varu(n))]
        for key in keys:
            if not isinstance(key, str):
                raise ValueError("object keys must be strings")
            kb = key.encode("utf-8")
            out.append(_encode_varu(len(kb)))
            out.append(kb)
            out.append(encode(value[key]))
        return b"".join(out)
    raise ValueError(f"cannot encode {type(value)}")


def decode(data: bytes):
    def at(i: int):
        if i >= len(data):
            raise ValueError("codec truncated")
        tag = data[i]
        i += 1
        if tag == 0x10:
            return None, i
        if tag == 0x11:
            return False, i
        if tag == 0x12:
            return True, i
        if tag == 0x13:
            return _read_varu(data, i)
        if tag == 0x14:
            v, i = _read_varu(data, i)
            return -v, i
        if tag == 0x15:
            if i + 8 > len(data):
                raise ValueError("codec truncated")
            return struct.unpack(">d", data[i : i + 8])[0], i + 8
        if tag == 0x16:
            n, i = _read_varu(data, i)
            return data[i : i + n].decode("utf-8"), i + n
        if tag == 0x17:
            n, i = _read_varu(data, i)
            items = []
            for _ in range(n):
                item, i = at(i)
                items.append(item)
            return items, i
        if tag == 0x18:
            n, i = _read_varu(data, i)
            obj = {}
            for _ in range(n):
                klen, i = _read_varu(data, i)
                key = data[i : i + klen].decode("utf-8")
                i += klen
                obj[key], i = at(i)
            return obj, i
        if tag == 0x19:
            n, i = _read_varu(data, i)
            obj = {}
            for _ in range(n):
                k, i = at(i)
                v, i = at(i)
                obj[k] = v
            return obj, i
        if tag == 0x1A:
            u, i = _read_varu(data, i)
            z = (u // 2) if (u % 2 == 0) else -((u + 1) // 2)
            return z / 2.0, i
        if 0x80 <= tag <= 0x9F:
            n = tag - 0x80
            return data[i : i + n].decode("utf-8"), i + n
        if 0xA0 <= tag <= 0xDF:
            return tag - 0xA0, i
        if 0xE0 <= tag <= 0xEF:
            n = tag - 0xE0
            items = []
            for _ in range(n):
                item, i = at(i)
                items.append(item)
            return items, i
        if 0xF0 <= tag <= 0xFF:
            n = tag - 0xF0
            obj = {}
            for _ in range(n):
                klen, i = _read_varu(data, i)
                key = data[i : i + klen].decode("utf-8")
                i += klen
                obj[key], i = at(i)
            return obj, i
        raise ValueError(f"bad tag 0x{tag:02x}")

    value, end = at(0)
    if end != len(data):
        raise ValueError("trailing bytes")
    return value


def frame(msg: dict) -> bytes:
    body = encode(msg)
    if len(body) > 64 * 1024:
        raise ValueError("message byte limit")
    return struct.pack(">I", len(body)) + body


# ----------------------------------------------------------------- file ----


def write_trace(path: Path, seat: int, start_tick: int, max_players: int, records: list[tuple[int, dict]]):
    with open(path, "wb") as out:
        out.write(f"H2T-TRACE 2 {seat} {start_tick} {max_players}\n".encode("ascii"))
        for ms, msg in records:
            out.write(struct.pack(">I", ms) + frame(msg))


def read_trace(path: Path):
    data = Path(path).read_bytes()
    newline = data.index(b"\n")
    words = data[:newline].decode("ascii").split()
    if len(words) != 5 or words[0] != "H2T-TRACE" or words[1] != "2":
        raise ValueError(f"not an H2T-TRACE 2 file: {words}")
    header = {"seat": int(words[2]), "startTick": int(words[3]), "maxPlayers": int(words[4])}
    records = []
    i = newline + 1
    while i < len(data):
        if i + 8 > len(data):
            break
        ms, length = struct.unpack(">II", data[i : i + 8])
        if i + 8 + length > len(data):
            break  # the recorder was stopped mid record (trace info reports "truncated")
        raw = data[i + 4 : i + 8 + length]
        records.append((ms, raw, decode(raw[4:])))
        i += 8 + length
    return header, records


# ------------------------------------------------------------ synthesis ----


def piecewise(t: float, points: list[tuple[float, float, float]]):
    """Linear path through (time, x, y) points; holds outside."""
    if t <= points[0][0]:
        return points[0][1], points[0][2]
    for (t0, x0, y0), (t1, x1, y1) in zip(points, points[1:]):
        if t <= t1:
            f = (t - t0) / (t1 - t0) if t1 > t0 else 1.0
            return x0 + (x1 - x0) * f, y0 + (y1 - y0) * f
    return points[-1][1], points[-1][2]


def angle_path(t: float, points: list[tuple[float, float]]):
    if t <= points[0][0]:
        return points[0][1]
    for (t0, a0), (t1, a1) in zip(points, points[1:]):
        if t <= t1:
            f = (t - t0) / (t1 - t0) if t1 > t0 else 1.0
            delta = (a1 - a0 + 180) % 360 - 180
            return (a0 + delta * f) % 360
    return points[-1][1] % 360


def scenario_main(ox: float, oy: float, args):
    brawler = [(0, ox - 450, oy - 150), (3, ox, oy - 150), (5, ox, oy - 150), (8, ox, oy + 150), (10, ox, oy + 150)]
    brawler_angle = [(0, 0), (4, 0), (5, 270), (10, 270)]
    hero = [(0, ox + 350, oy + 50), (2, ox - 50, oy + 50), (4, ox - 50, oy + 50), (6, ox - 50, oy - 250), (10, ox - 50, oy - 250)]
    hero_angle = [(0, 180), (3, 180), (4, 90), (10, 90)]
    events = {
        0.0: [{"k": "anim", "e": "1:5", "clip": "Enemy_Brawler_Move"}, {"k": "anim", "e": "1:3", "clip": "MelinoeRun"}],
        2.0: [{"k": "anim", "e": "1:3", "clip": "MelinoeIdle"}],
        3.0: [{"k": "anim", "e": "1:5", "clip": "Enemy_Brawler_Idle"}],
        4.0: [{"k": "anim", "e": "1:3", "clip": "MelinoeRun"}],
        5.0: [{"k": "anim", "e": "1:5", "clip": "Enemy_Brawler_Move"}],
        5.5: [{"k": "proj", "p": "1:p41", "n": args.proj, "o": "1:5",
               "x": ox, "y": oy - 100, "a": 0.0, "spd": 150.0, "rng": 600.0}],
        6.0: [{"k": "anim", "e": "1:3", "clip": "MelinoeIdle"}],
        7.5: [{"k": "pend", "p": "1:p41"}],
        8.0: [{"k": "anim", "e": "1:5", "clip": "Enemy_Brawler_Idle"}],
    }

    def ents(t: float):
        bx, by = piecewise(t, brawler)
        hx, hy = piecewise(t, hero)
        nx, ny = piecewise(t + 0.05, hero)
        hvx, hvy = round((nx - hx) / 0.05, 3), round((ny - hy) / 0.05, 3)
        out = [
            {"k": "1:3", "id": 40211, "c": "hero", "n": "_PlayerUnit", "s": 1 if args.seat != 1 else 2,
             "x": hx, "y": hy, "a": angle_path(t, hero_angle), "vx": hvx, "vy": hvy, "hp": 30, "mhp": 30, "al": True, "vis": 1.0, "sc": 1.0},
            {"k": "1:4", "id": 40212, "c": "hero", "n": "_PlayerUnit", "s": args.seat,
             "x": ox, "y": oy, "a": 270.0, "hp": 30, "mhp": 30, "al": True},
            {"k": "1:5", "id": 40388, "c": "unit", "n": "Brawler", "x": bx, "y": by,
             "a": angle_path(t, brawler_angle), "hp": 255, "mhp": 255, "al": True},
        ]
        # D041 state: the Brawler's attack (act), its hit (hitT) and its
        # projectile as an entity; the peer hero's staff swing.
        if 5.0 <= t < 5.5:
            out[2]["act"] = {"w": "BrawlerMelee", "ph": "charge", "t0": 1100}
        elif 5.5 <= t < 6.0:
            out[2]["act"] = {"w": "BrawlerMelee", "ph": "fire", "t0": 1110}
        if t >= 6.5:
            out[2]["hp"], out[2]["hitT"] = 243, 1130
        if 4.0 <= t < 4.5:
            out[0]["act"] = {"w": "WeaponStaffSwing", "ph": "fire", "t0": 1080}
        if 5.5 <= t < 7.5:
            out.append({"k": "1:p41", "c": "proj", "n": args.proj, "o": "1:5", "x": ox + 150.0 * (t - 5.5), "y": oy - 100,
                        "a": 0.0, "spd": 150.0, "rng": 600.0, "t0": 1110})
        if args.door_id:
            out.append({"k": "1:12", "id": args.door_id, "c": "obj", "sub": "door", "n": args.door_name,
                        "st": "locked" if t < 6.0 else "unlocked"})
        if t >= 7.0:
            out.append({"k": "1:20", "id": 610001, "c": "obj", "sub": "pickup", "st": "present", "n": args.reward, "x": ox + 200, "y": oy - 250})
        return out

    return ents, events


def scenario_static(ox: float, oy: float, args):
    def ents(t: float):
        return [
            {"k": "1:5", "id": 40388, "c": "unit", "n": "Brawler", "x": ox - 250, "y": oy - 100, "a": 0.0, "hp": 255, "mhp": 255, "al": True},
            {"k": "1:3", "id": 40211, "c": "hero", "n": "_PlayerUnit", "s": 1 if args.seat != 1 else 2,
             "x": ox + 250, "y": oy - 100, "a": 180.0, "vx": 0, "vy": 0, "hp": 30, "mhp": 30, "al": True},
            {"k": "1:4", "id": 40212, "c": "hero", "n": "_PlayerUnit", "s": args.seat,
             "x": ox, "y": oy, "a": 270.0, "vx": 0, "vy": 0, "hp": 30, "mhp": 30, "al": True},
        ]

    return ents, {}


HERO_CLIPS = ["MelinoeIdle", "Melinoe_Staff_Idle", "Melinoe_Staff_Cast_Start", "Melinoe_Staff_GetHit",
              "Melinoe_Staff_Equip", "MelinoeRun", "Melinoe_Staff_Interact", "MelinoeIdle"]
BRAWLER_CLIPS = ["Enemy_Brawler_Idle", "Enemy_Brawler_MeleePreAttack", "Enemy_Brawler_MeleeFire",
                 "Enemy_Brawler_HitStun", "Enemy_Brawler_Move", "Enemy_Brawler_Spawn", "Enemy_Brawler_MeleeReturnToIdle",
                 "Enemy_Brawler_Idle"]


def scenario_clips(ox: float, oy: float, args):
    ents, _ = scenario_static(ox, oy, args)
    events = {}
    for i, (hero_clip, brawler_clip) in enumerate(zip(HERO_CLIPS, BRAWLER_CLIPS)):
        events[i * 1.25] = [{"k": "anim", "e": "1:3", "clip": hero_clip}, {"k": "anim", "e": "1:5", "clip": brawler_clip}]
    return ents, events


SCENARIOS = {"main": scenario_main, "static": scenario_static, "clips": scenario_clips}


def synthesize(args) -> tuple[int, list[tuple[int, dict]]]:
    ox, oy = (float(v) for v in args.origin.split(","))
    ents, events = SCENARIOS[args.scenario](ox, oy, args)
    start_tick, start_time, rate, seconds = 1000, 600.0, 20, 10
    hud = [False] * args.max_players
    hud[args.seat - 1] = {"hp": 30, "mhp": 30, "mp": 60, "mmp": 60}
    ack = [0] * args.max_players
    by_tick = {}
    for at, items in events.items():
        by_tick.setdefault(start_tick + round(at * rate), []).extend(items)
    records = []
    for i in range(seconds * rate + 1):
        t = i / rate
        tick = start_tick + i
        snap = {"t": "snap2", "v": 2, "tick": tick, "time": round(start_time + t, 6),
                "room": {"name": args.room, "inst": 1, "exits": t >= 6.0, "combat": t < 6.0},
                "ack": ack, "hud": hud, "ents": ents(t)}
        ms = i * 1000 // rate
        records.append((ms, snap))
        if tick in by_tick:
            records.append((ms, {"t": "ev2", "v": 2, "tick": tick, "list": by_tick[tick]}))
    return start_tick, records


# ---------------------------------------------------------------- replay ----


def write_state(path: str | None, state: dict):
    if not path:
        return
    temp = path + ".tmp"
    with open(temp, "w", encoding="utf-8") as out:
        json.dump(state, out)
    os.replace(temp, path)


def read_frames(buffer: bytearray):
    messages = []
    while len(buffer) >= 4:
        (length,) = struct.unpack(">I", bytes(buffer[:4]))
        if len(buffer) < 4 + length:
            break
        messages.append(decode(bytes(buffer[4 : 4 + length])))
        del buffer[: 4 + length]
    return messages


def replay(args) -> int:
    header, records = read_trace(Path(args.trace))
    state = {"state": "listening", "trace": str(Path(args.trace).resolve()), "pid": os.getpid(),
             "port": args.port, "records": len(records), "sent": 0, "header": header}
    write_state(args.state, state)
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", args.port))
    server.listen(1)
    server.settimeout(args.wait)
    try:
        conn, peer = server.accept()
    except socket.timeout:
        state["state"] = "no guest connected"
        write_state(args.state, state)
        return 2
    conn.setblocking(False)
    incoming = bytearray()
    hello = None
    deadline = time.monotonic() + 5
    while hello is None and time.monotonic() < deadline:
        ready, _, _ = select.select([conn], [], [], 0.1)
        if ready:
            chunk = conn.recv(65536)
            if not chunk:
                break
            incoming += chunk
            for msg in read_frames(incoming):
                if msg.get("t") == "hello":
                    hello = msg
    if hello is None:
        state["state"] = "no hello"
        write_state(args.state, state)
        return 2
    state.update(state="replaying", hello={k: hello.get(k) for k in ("name", "protocol", "view")},
                 peer=f"{peer[0]}:{peer[1]}")
    welcome = {"t": "welcome", "protocol": PROTOCOL, "playerId": header["seat"], "maxPlayers": header["maxPlayers"]}
    conn.setblocking(True)
    conn.sendall(frame(welcome))
    conn.setblocking(False)
    start = time.monotonic()
    state["startedUnix"] = time.time()
    write_state(args.state, state)
    inputs = 0
    last_state = 0.0

    def pump():
        nonlocal inputs
        try:
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    raise ConnectionError("guest closed")
                incoming.extend(chunk)
        except BlockingIOError:
            pass
        for msg in read_frames(incoming):
            if msg.get("t") == "in":
                inputs += 1

    try:
        for index, (ms, raw, msg) in enumerate(records):
            while True:
                wait = start + ms / 1000 - time.monotonic()
                if wait <= 0:
                    break
                select.select([conn], [], [], min(wait, 0.02))
                pump()
            conn.setblocking(True)
            conn.sendall(raw)
            conn.setblocking(False)
            state["sent"] = index + 1
            state["lastTick"] = msg.get("tick")
            state["elapsed"] = round(time.monotonic() - start, 3)
            if time.monotonic() - last_state > 0.25:
                last_state = time.monotonic()
                state["inputs"] = inputs
                write_state(args.state, state)
        state.update(state="holding", inputs=inputs, finishedUnix=time.time())
        write_state(args.state, state)
        # Keep the connection: a reconnect would reset the guest view.
        hold_until = time.monotonic() + args.hold
        while time.monotonic() < hold_until:
            select.select([conn], [], [], 0.2)
            pump()
        state.update(state="done", inputs=inputs)
    except (ConnectionError, OSError) as error:
        state.update(state="closed: " + str(error), inputs=inputs)
    write_state(args.state, state)
    conn.close()
    server.close()
    return 0


# ----------------------------------------------------------------- SJSON ----

STEAM_CONTENT = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content")


def parse_sjson(text: str):
    """The SJSON subset of the stock data (same as client/present.lua)."""
    i, n = 0, len(text)
    if text.startswith("\ufeff"):
        i = 1

    def skip():
        nonlocal i
        while i < n:
            while i < n and (text[i].isspace() or text[i] == ","):
                i += 1
            if text.startswith("//", i):
                j = text.find("\n", i)
                i = n if j < 0 else j + 1
            elif text.startswith("/*", i):
                j = text.find("*/", i + 2)
                i = n if j < 0 else j + 2
            else:
                return

    def word():
        nonlocal i
        j = i
        while j < n and not text[j].isspace() and text[j] not in '=,{}[]"':
            j += 1
        if j == i:
            raise ValueError(f"unexpected {text[i:i + 1]!r} at {i}")
        w, i = text[i:j], j
        if w in ("true", "false"):
            return w == "true"
        try:
            return float(w)
        except ValueError:
            return w

    def string():
        nonlocal i
        j = i + 1
        while text[j] != '"':
            j += 2 if text[j] == "\\" else 1
        out, i = text[i + 1:j], j + 1
        return out

    def value():
        nonlocal i
        skip()
        c = text[i:i + 1]
        if c == "{":
            i += 1
            out = {}
            while True:
                skip()
                if text[i:i + 1] == "}":
                    i += 1
                    return out
                key = string() if text[i:i + 1] == '"' else word()
                skip()
                if text[i:i + 1] != "=":
                    raise ValueError(f"expected = after {key}")
                i += 1
                out[key] = value()
        if c == "[":
            i += 1
            out = []
            while True:
                skip()
                if text[i:i + 1] == "]":
                    i += 1
                    return out
                out.append(value())
        if c == '"':
            return string()
        return word()

    return value()


def sjson_index(path: Path) -> dict:
    try:
        parsed = parse_sjson(path.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError, IndexError):
        return {}
    return {r["Name"]: r for lst in parsed.values() if isinstance(lst, list)
            for r in lst if isinstance(r, dict) and "Name" in r}


def sjson_field(index: dict, name: str, field: str, depth: int = 0):
    record = index.get(name)
    if not isinstance(record, dict) or depth > 16:
        return None
    value = record.get(field)
    if value is not None:
        return None if value in ("null", "") else value
    parents = record.get("InheritFrom")
    for parent in [parents] if isinstance(parents, str) else (parents or []):
        found = sjson_field(index, parent, field, depth + 1)
        if found is not None:
            return found
    return None


HERO_PHASE_FIELD = {"charge": "ChargeStartAnimation", "fire": "FireGraphic"}


def act_text(act):
    return "none" if not act else f"{act['w']}/{act['ph']}/{act['t0']}"


# ----------------------------------------------------------------- check ----


def snapshots(records):
    return [msg for _, _, msg in records if msg.get("t") == "snap2"]


def trace_position(snaps, render_time: float, key: str):
    """Interpolated (x, y) of entity key at render_time, the same rule as client/view.lua."""
    before = [s for s in snaps if s["time"] <= render_time]
    if not before:
        return None
    a = before[-1]
    later = [s for s in snaps if s["time"] > render_time]
    b = later[0] if later else a
    ea = next((e for e in a["ents"] if e["k"] == key), None)
    eb = next((e for e in b["ents"] if e["k"] == key), None)
    if ea is None or "x" not in ea:
        return None
    if eb is None or b is a:
        return ea["x"], ea["y"]
    f = (render_time - a["time"]) / (b["time"] - a["time"])
    return ea["x"] + (eb["x"] - ea["x"]) * f, ea["y"] + (eb["y"] - ea["y"]) * f


def parse_status(text: str):
    status = {"puppets": []}
    for line in text.splitlines():
        words = line.split(" ")
        fields = dict(w.split("=", 1) for w in words[1:] if "=" in w)
        if words[0] == "view":
            status["view"] = fields
        elif words[0] == "present":
            status["present"] = fields
        elif words[0] == "puppet":
            status["puppets"].append(fields)
        elif words[0] == "ownHero":
            status["ownHero"] = fields
        elif words[0] in ("ownSeat", "ownInput", "viewLocal", "viewSend", "gatePersist", "gatePlatform", "gateLocal",
                          "gateConfig", "gateStart"):
            status[words[0]] = fields
    return status


def isolation(status, records, seat):
    """D040 readbacks of one view-status.txt: display only from the authority
    (local visible gameplay objects are the local hero, puppets or native
    objects the view took over), zero persistence and zero platform calls,
    and only whitelisted message types sent. Returns (summary, failures)."""
    failures = []
    local = status.get("viewLocal")
    if local is None:
        failures.append("no viewLocal line (local objects not read back)")
    elif local.get("subset") != "true":
        failures.append(f"local gameplay objects not from the authority: {local.get('ids')}")
    for line in ("gatePersist", "gatePlatform"):
        fields = status.get(line)
        if fields is None:
            failures.append(f"no {line} line")
        elif fields.get("total") != "0":
            failures.append(f"{line} total {fields.get('total')}: {fields}")
    send = status.get("viewSend")
    if send is not None and send.get("refused") not in (None, "none"):
        failures.append(f"messages refused by the whitelist: {send.get('refused')}")
    return {"local": local, "persist": status.get("gatePersist"), "platform": status.get("gatePlatform"),
            "send": send, "config": status.get("gateConfig"), "localSpawn": status.get("gateLocal")}, failures


def own_hero_keys(records, seat):
    return {e["k"] for _, _, msg in records if msg.get("t") == "snap2"
            for e in msg.get("ents", []) if e.get("c") == "hero" and e.get("s") == seat}


def own_check(status) -> tuple[dict | None, list[str]]:
    """The own seat (src/client/own_seat.lua): in the steady state (no input for
    1 s) the local hero is within the snap threshold of the seat's authority
    position, and the local HUD shows the authority hud[seat]."""
    own = status.get("ownSeat")
    if own is None:
        return None, []
    failures = []
    if own.get("steady") != "true":
        failures.append("own seat not steady (input within the last second)")
    threshold = float(own.get("threshold", "nan"))
    err = own.get("errNow")
    if err in (None, "none"):
        failures.append("own seat has no local/authority position pair")
    elif not float(err) <= threshold:
        failures.append(f"own seat error {float(err):.2f} > threshold {threshold:g}")
    hud = {}
    for key in ("Hp", "Mhp", "Mp", "Mmp"):
        local, auth = own.get(f"hudLocal{key}"), own.get(f"hudAuth{key}")
        hud[key.lower()] = {"local": local, "authority": auth}
        if key in ("Mp", "Mmp") and own.get("hudAuthMmp") in ("0", "nil", None):
            continue  # the authority seat has no mana pool
        if auth in (None, "nil") or local != auth:
            failures.append(f"own seat HUD {key.lower()} local {local} != authority {auth}")
    result = {"local": own.get("local"), "authority": own.get("authority"), "errNow": err,
              "threshold": threshold, "steady": own.get("steady"), "hud": hud,
              "smooth": own.get("smooth"), "snap": own.get("snap"), "pass": not failures, "failures": failures}
    return result, failures


def check_own(args) -> int:
    status = parse_status(Path(args.status).read_text(encoding="utf-8"))
    result, failures = own_check(status)
    if result is None:
        result, failures = {"failures": ["no ownSeat line in the status"]}, ["no ownSeat line"]
    print(json.dumps(result, indent=2))
    return 0 if not failures else 1


def seat_names(records, tick):
    """Display names by seat from the newest snap2 at or before tick (what the guest labels show)."""
    names = {}
    for _, _, msg in records:
        if msg.get("t") == "snap2" and msg.get("tick", 0) <= tick and isinstance(msg.get("names"), list):
            names = {seat: name for seat, name in enumerate(msg["names"], 1) if isinstance(name, str)}
    return names


def check_label(fields, target, name, kind):
    """Failures of one seat label readback (puppet or ownHero line)."""
    from urllib.parse import unquote
    out = []
    if fields is None or fields.get("labelId") in (None, "none"):
        return [f"no {kind} on {target}"]
    if fields.get("labelAttachedTo") != str(target):
        out.append(f"{kind} attached to {fields.get('labelAttachedTo')} != {target}")
    if fields.get("labelExists") != "true":
        out.append(f"{kind} {fields.get('labelId')} Thing missing")
    if fields.get("labelKind") != kind:
        out.append(f"label kind {fields.get('labelKind')} != {kind}")
    if unquote(fields.get("labelText", "")) != name:
        out.append(f"{kind} text {unquote(fields.get('labelText', ''))!r} != {name!r}")
    return out


def angle_at(snaps, render_time: float, key: str):
    before = [s for s in snaps if s["time"] <= render_time]
    later = [s for s in snaps if s["time"] > render_time]
    if not before:
        return None
    a = before[-1]
    b = later[0] if later else a
    ea = next((e for e in a["ents"] if e["k"] == key), None)
    eb = next((e for e in b["ents"] if e["k"] == key), None)
    if ea is None or ea.get("a") is None:
        return None
    if eb is None or b is a or eb.get("a") is None:
        return ea["a"] % 360
    f = (render_time - a["time"]) / (b["time"] - a["time"])
    delta = (eb["a"] - ea["a"] + 180) % 360 - 180
    return (ea["a"] + delta * f) % 360


def check(args) -> int:
    """Compares the engine readback in view-status.txt with the trace at the same render time (D038)."""
    header, records = read_trace(Path(args.trace))
    snaps = snapshots(records)
    status = parse_status(Path(args.status).read_text(encoding="utf-8"))
    render_time = float(status["view"]["renderTime"])
    render_tick = float(status["view"]["renderTick"])
    seat = header["seat"]
    # The view's bracket snapshot a: by tick (renderTick = a.tick + f * (b.tick - a.tick)),
    # since renderTime is printed rounded to 0.1 ms and may fall just below a.time.
    current = [s for s in snaps if s["tick"] <= render_tick + 1e-6][-1]
    own_keys = own_hero_keys(records, seat)
    # D041: clips are derived from the state (client/present.lua); anim events
    # are the fallback only. Projectiles are snapshot entities; a proj event
    # whose key no snapshot holds is the fallback until its pend.
    content = Path(getattr(args, "content", None) or STEAM_CONTENT)
    weapons = sjson_index(content / "Game" / "Weapons" / "PlayerWeapons.sjson")
    snap_proj = {e["k"] for s in snaps for e in s["ents"] if e["c"] == "proj"}
    clips, live = {}, {}
    for _, _, msg in records:
        if msg.get("t") != "ev2" or msg["tick"] > render_tick:
            continue
        for ev in msg["list"]:
            if ev["k"] == "anim":
                clips.setdefault(ev["e"], set()).add(ev["clip"])
            elif ev["k"] == "proj" and ev["p"] not in snap_proj:
                # The seat's own projectiles are the local hero's (prediction
                # display): the view draws no puppet for them.
                if ev.get("o") is None or ev.get("o") not in own_keys:
                    live[ev["p"]] = ev
            elif ev["k"] == "pend":
                live.pop(ev["p"], None)
    for ent in current["ents"]:
        if ent["c"] == "proj" and (ent.get("o") is None or ent.get("o") not in own_keys):
            live[ent["k"]] = ent
    sources = {}
    puppets = {p["k"]: p for p in status["puppets"]}
    rows, worst, failures = [], 0.0, []
    # Seat labels: every present hero (own seat included) has exactly one
    # label on its Thing whose text is the authority display name.
    names = seat_names(records, current["tick"])
    labels = []
    for ent in current["ents"]:
        if ent["c"] != "hero" or ent.get("s") not in names:
            continue
        name = names[ent["s"]]
        if ent.get("s") == seat:
            own = status.get("ownHero")
            problems = check_label(own, own and own.get("id"), name, "arrow")
            labels.append({"k": ent["k"], "seat": ent["s"], "name": name, "own": True,
                           "labelId": own and own.get("labelId"), "problems": problems})
        else:
            p = puppets.get(ent["k"])
            problems = check_label(p, p and p.get("id"), name, "label")
            labels.append({"k": ent["k"], "seat": ent["s"], "name": name,
                           "labelId": p and p.get("labelId"), "problems": problems})
        failures.extend(f"{ent['k']}: {x}" for x in problems)
    attached = [r["labelId"] for r in labels if r["labelId"] not in (None, "none")]
    if len(attached) != len(set(attached)):
        failures.append(f"a label Thing is shared: {attached}")
    for ent in current["ents"]:
        k = ent["k"]
        if (ent["c"] == "hero" and ent.get("s") == seat) or ent["c"] == "proj":
            continue  # projectiles: compared as a set below
        p = puppets.get(k)
        row = {"k": k, "c": ent["c"], "n": ent.get("n")}
        if p is None:
            row["missing"] = True
            failures.append(f"{k} has no puppet")
            rows.append(row)
            continue
        row["exists"] = p.get("gexists")
        if p.get("gexists") != "true":
            failures.append(f"{k} Thing missing")
        if ent["c"] in ("hero", "unit"):
            expected = trace_position(snaps, render_time, k)
            gx, gy = float(p["gx"]), float(p["gy"])
            error = math.hypot(gx - expected[0], gy - expected[1])
            worst = max(worst, error)
            row.update(expected=[round(v, 3) for v in expected], thing=[gx, gy], error=round(error, 4))
            ea = angle_at(snaps, render_time, k)
            if ea is not None and p.get("ga") not in (None, "nil", "none"):
                angle_error = abs((float(p["ga"]) - ea + 180) % 360 - 180)
                row.update(expectedAngle=round(ea, 2), thingAngle=float(p["ga"]), angleError=round(angle_error, 3))
                if angle_error > 1.0:
                    failures.append(f"{k} angle off by {angle_error:.2f}")
            src = p.get("src", "none")
            sources[src] = sources.get(src, 0) + 1
            row.update(act=act_text(ent.get("act")), puppetAct=p.get("act"), clip=p.get("clip"), derived=p.get("derived"),
                       src=src, cause=p.get("cause"), field=p.get("field"))
            if p.get("act") is not None and p.get("act") != act_text(ent.get("act")):
                failures.append(f"{k} act {p.get('act')} != trace {act_text(ent.get('act'))}")
            if src == "derived":
                if p.get("clip") != p.get("derived"):
                    failures.append(f"{k} clip {p.get('clip')} != derived {p.get('derived')}")
                if p.get("field") in (None, "none"):
                    failures.append(f"{k} derived clip {p.get('derived')} has no stock data field")
            elif src == "event-fallback" and p.get("clip") not in clips.get(k, set()):
                failures.append(f"{k} fallback clip {p.get('clip')} was not in any anim event")
            act = ent.get("act")
            if ent["c"] == "hero" and act and p.get("cause") == "act" and act["ph"] in HERO_PHASE_FIELD:
                expected = sjson_field(weapons, act["w"], HERO_PHASE_FIELD[act["ph"]]) if weapons else None
                row.update(expectedClip=expected)
                if not weapons:
                    row.update(expectedClip="PlayerWeapons.sjson unreadable")
                elif p.get("clip") != expected:
                    failures.append(f"{k} clip {p.get('clip')} != {act['w']}.{HERO_PHASE_FIELD[act['ph']]} {expected}")
        elif ent["c"] == "obj":
            row.update(expectedState=ent.get("st"), state=p.get("st"), native=p.get("native"))
            if ent.get("st") and p.get("st") != ent.get("st"):
                failures.append(f"{k} state {p.get('st')} != {ent.get('st')}")
            if p.get("native") == "true" and ent.get("st") == "broken":
                # R6: a broken native object lets everything through (engine readback).
                body = {f: p.get(f) for f in ("gStopsUnits", "gStopsProjectiles", "gTriggerOnHit", "bodyHidden")}
                row.update(body=body)
                for field in ("gStopsUnits", "gStopsProjectiles"):
                    if body[field] not in ("false", "nil"):
                        failures.append(f"{k} broken but {field}={body[field]}")
                if body["gTriggerOnHit"] == "true":
                    failures.append(f"{k} broken but TriggerOnHit=true")
            if "x" in ent and p.get("gx") not in (None, "none"):
                error = math.hypot(float(p["gx"]) - ent["x"], float(p["gy"]) - ent["y"])
                worst = max(worst, error)
                row.update(error=round(error, 4))
        rows.append(row)
    keys = {e["k"] for e in current["ents"] if not (e["c"] == "hero" and e.get("s") == seat)}
    extra = [k for k, p in puppets.items() if p.get("c") != "proj" and k not in keys]
    projectiles = {"expected": sorted(live), "puppets": sorted(k for k, p in puppets.items() if p.get("c") == "proj")}
    if extra:
        failures.append(f"puppets not in the snapshot: {extra}")
    if projectiles["expected"] != projectiles["puppets"]:
        failures.append(f"projectiles {projectiles}")
    if worst > 1.0:
        failures.append(f"position error {worst:.3f} > 1")
    isolated, isolation_failures = isolation(status, records, seat)
    failures.extend(isolation_failures)
    own, own_failures = own_check(status)
    failures.extend(own_failures)
    result = {"present": status.get("present"), "sources": sources, "ownSeat": own, "renderTime": render_time, "renderTick": render_tick, "snapshotTick": current["tick"], "rows": rows,
              "labels": labels if names else "no snap2 names in the trace",
              "projectiles": projectiles, "isolation": isolated, "worst": round(worst, 4), "failures": failures,
              "pass": not failures}
    print(json.dumps(result, indent=2))
    return 0 if not failures else 1


def whole_snapshots(records):
    """snap2 frames with their parts joined (same tick), in tick order."""
    out, partial = [], {}
    for _, _, msg in records:
        if msg.get("t") != "snap2":
            continue
        if not msg.get("parts"):
            out.append(msg)
            continue
        got = partial.setdefault(msg["tick"], {})
        got[msg["part"]] = msg
        if len(got) == msg["parts"]:
            first = got[1]
            whole = dict(first)
            whole["ents"] = [e for p in range(1, msg["parts"] + 1) for e in got[p]["ents"]]
            out.append(whole)
            del partial[msg["tick"]]
    out.sort(key=lambda s: s["tick"])
    return out


def expected_drops(snaps, seat):
    """The hp drops the guest view shows as numbers (client/view.lua View.hpDrops):
    {(key|'own', tick): amount} between consecutive snapshots of one room instance."""
    drops, last, own, inst = {}, {}, None, None
    for snap in snaps:
        room = snap.get("room")
        if not room:
            continue
        if room["inst"] != inst:
            inst, last, own = room["inst"], {}, None
        seen = {}
        for e in snap["ents"]:
            if e.get("c") not in ("unit", "hero") or (e.get("c") == "hero" and e.get("s") == seat):
                continue
            hp = e.get("hp")
            if not isinstance(hp, (int, float)):
                continue
            prev = last.get(e["k"])
            if prev and prev["n"] == e.get("n") and prev["al"] and hp < prev["hp"]:
                drops[(e["k"], snap["tick"])] = prev["hp"] - hp
            seen[e["k"]] = {"hp": hp, "n": e.get("n"), "al": e.get("al") is not False and hp > 0}
        last = seen
        hud = snap["hud"][seat - 1] if len(snap.get("hud", [])) >= seat else None
        if isinstance(hud, dict) and isinstance(hud.get("hp"), (int, float)):
            if own is not None and own > 0 and hud["hp"] < own:
                drops[("own", snap["tick"])] = own - hud["hp"]
            own = hud["hp"]
        else:
            own = None
    return drops


def dmgtext(args) -> int:
    """Guest damage numbers vs the authority state: every hp drop in the trace
    inside the guest's logged tick range is one view number with the same
    amount (src state/own); no drop is shown twice; every view number has one
    stock call (call lines of view-dmgtext.tsv)."""
    header, records = read_trace(Path(args.trace))
    seat = args.seat or header["seat"]
    drops = expected_drops(whole_snapshots(records), seat)
    views, calls = [], []
    for line in Path(args.log).read_text(encoding="utf-8").splitlines():
        cols = line.split("\t")
        if cols[0] == "view" and len(cols) >= 8:
            views.append({"seq": int(cols[1]), "key": cols[2], "tick": int(float(cols[3])), "amount": float(cols[4]),
                          "src": cols[5], "crit": cols[6] == "1", "id": cols[7]})
        elif cols[0] == "call" and len(cols) >= 6:
            calls.append({"fn": cols[1], "id": cols[2], "amount": float(cols[3]), "crit": cols[4] == "1"})
    state = [v for v in views if v["src"] in ("state", "own")]
    lo = min((v["tick"] for v in views), default=None) if args.from_tick is None else args.from_tick
    hi = max((v["tick"] for v in views), default=None) if args.to_tick is None else args.to_tick
    shown = {}
    duplicates = []
    for v in state:
        k = (v["key"], v["tick"])
        if k in shown:
            duplicates.append(k)
        shown[k] = v
    expected = {k: a for k, a in drops.items() if lo is not None and lo <= k[1] <= hi}
    missing = sorted(f"{k[0]}@{k[1]}:{a}" for k, a in expected.items() if k not in shown)
    wrong = sorted(f"{k[0]}@{k[1]}:{shown[k]['amount']}!={a}" for k, a in expected.items()
                   if k in shown and abs(shown[k]["amount"] - a) > 1e-6)
    extra = sorted(f"{k[0]}@{k[1]}" for k in shown if k not in drops)
    by_src = {}
    for v in views:
        by_src[v["src"]] = by_src.get(v["src"], 0) + 1
    by_fn = {}
    for c in calls:
        by_fn[c["fn"]] = by_fn.get(c["fn"], 0) + 1
    result = {"seat": seat, "ticks": [lo, hi], "expectedDrops": len(expected),
              "expectedOwn": sum(1 for k in expected if k[0] == "own"),
              "shownState": len(state), "views": by_src, "stockCalls": by_fn, "callsEqualViews": len(calls) == len(views),
              "missing": missing[:40], "wrongAmount": wrong[:40], "extra": extra[:40], "duplicates": [f"{k[0]}@{k[1]}" for k in duplicates][:40]}
    result["pass"] = bool(expected) and not missing and not wrong and not extra and not duplicates and result["callsEqualViews"]
    print(json.dumps(result, indent=2))
    return 0 if result["pass"] else 1


def info(args) -> int:
    header, records = read_trace(Path(args.trace))
    kinds = {}
    for _, _, msg in records:
        kinds[msg.get("t")] = kinds.get(msg.get("t"), 0) + 1
    snaps = snapshots(records)
    print(json.dumps({"header": header, "records": len(records), "kinds": kinds,
                      "durationMs": records[-1][0] if records else 0,
                      "ticks": [snaps[0]["tick"], snaps[-1]["tick"]] if snaps else None,
                      "room": snaps[0]["room"] if snaps else None}, indent=2))
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    s = sub.add_parser("synth")
    s.add_argument("out")
    s.add_argument("--scenario", choices=sorted(SCENARIOS), default="main")
    s.add_argument("--seat", type=int, default=2)
    s.add_argument("--max-players", type=int, default=4)
    s.add_argument("--room", default="F_Combat01")
    s.add_argument("--origin", default="0,0", help="local hero start X,Y")
    s.add_argument("--door-id", type=int, default=0)
    s.add_argument("--door-name", default="ErebusExitDoor")
    s.add_argument("--proj", default="BrawlerMelee", help="projectile name")
    s.add_argument("--reward", default="MaxHealthDrop")
    i = sub.add_parser("info")
    i.add_argument("trace")
    r = sub.add_parser("replay")
    r.add_argument("trace")
    r.add_argument("--port", type=int, default=27780)
    r.add_argument("--state")
    r.add_argument("--hold", type=float, default=900)
    r.add_argument("--wait", type=float, default=120)
    c = sub.add_parser("check")
    c.add_argument("trace")
    c.add_argument("status")
    c.add_argument("--content", help="Hades II Content directory (PlayerWeapons.sjson for the hero act check)")
    o = sub.add_parser("own", help="own seat assertions only (no trace)")
    o.add_argument("status")
    d = sub.add_parser("dmgtext", help="guest damage numbers (view-dmgtext.tsv) vs the hp drops of the trace")
    d.add_argument("trace")
    d.add_argument("log")
    d.add_argument("--seat", type=int)
    d.add_argument("--from-tick", type=int)
    d.add_argument("--to-tick", type=int)
    args = parser.parse_args(argv)
    if args.command == "synth":
        if not 1 <= args.seat <= args.max_players:
            parser.error("seat must be within max players")
        start_tick, records = synthesize(args)
        if Path(args.out).is_dir():
            args.out = str(Path(args.out) / f"{args.scenario}.h2ttrace")
        write_trace(Path(args.out), args.seat, start_tick, args.max_players, records)
        print(json.dumps({"out": str(Path(args.out).resolve()), "records": len(records), "scenario": args.scenario}))
        return 0
    return {"info": info, "replay": replay, "check": check, "own": check_own, "dmgtext": dmgtext}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
