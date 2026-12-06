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
import copy
import json
import math
import os
import re
import select
import socket
import struct
import sys
import time
from pathlib import Path

PROTOCOL = 1
BIN_WIRE_VERSION = 1
TAG_SNAP = 0x02
TAG_EV = 0x03
TAG_LANE0 = 0x04
TAG_LANE1 = 0x05
ACK_BASELINE_RING_K = 32

ENTITY_CLASS_LIST = ("hero", "unit", "proj", "obj", "fx")
OBJECT_KIND_LIST = ("door", "loot", "pickup", "breakable", "fountain", "other")
OBJECT_STATE_LIST = ("intact", "broken", "locked", "unlocked", "used", "present", "taken", "available")
ACT_PH_LIST = ("charge", "fire", "recover", "spawn")
FX_OP_LIST = ("create", "stop", "alpha", "scale", "color")
PROJ_OP_LIST = ("spawn", "death")
EXTRA_ENTITY_KEYS = ("t0", "spd", "rng", "br", "sm", "ft", "tgt", "pid")
LANE0_TYPE_LIST = (
    "E_ATK_CHARGE_START",
    "E_ATK_CHARGE_STAGE",
    "E_ATK_FIRE",
    "E_ATK_CHARGE_CANCEL",
    "E_ATK_RELEASE",
    "E_ATK_EARLY_WINDOW",
    "E_ATK_LOCOMOTION_END",
    "E_HOLD",
    "E_HIT",
    "E_HURT",
    "E_INTERACT",
    "E_INTERACT_RESULT",
    "E_HUB_CLAIM",
    "E_SEAT_UPLINK",
    "E_HERO_FORCE",
    "E_ROOM_READY",
    "E_EXIT_VOTE",
    "E_TALK",
    "E_BOON_CHOOSE",
    "E_SPELL_CHOOSE",
    "E_TALENT_INVEST",
    "E_SHOP_OP",
    "E_CUTSCENE",
    "E_RUN_CLEAR_CLOSE",
    "E_HUB_BUY",
    "E_HUB_GIFT",
    "E_HUB_DEPART",
    "E_LEAVE",
    "room",
    "E_POSE",
    "E_AIM_TARGET",
    "snap_resync_req",
)

CLS_TO_ID = {name: i + 1 for i, name in enumerate(ENTITY_CLASS_LIST)}
ID_TO_CLS = {i + 1: name for i, name in enumerate(ENTITY_CLASS_LIST)}
SUB_TO_ID = {name: i + 1 for i, name in enumerate(OBJECT_KIND_LIST)}
ID_TO_SUB = {i + 1: name for i, name in enumerate(OBJECT_KIND_LIST)}
ST_TO_ID = {name: i + 1 for i, name in enumerate(OBJECT_STATE_LIST)}
ID_TO_ST = {i + 1: name for i, name in enumerate(OBJECT_STATE_LIST)}
ACT_PH_TO_ID = {name: i + 1 for i, name in enumerate(ACT_PH_LIST)}
ID_TO_ACT_PH = {i + 1: name for i, name in enumerate(ACT_PH_LIST)}
FX_OP_TO_ID = {name: i + 1 for i, name in enumerate(FX_OP_LIST)}
ID_TO_FX_OP = {i + 1: name for i, name in enumerate(FX_OP_LIST)}
PROJ_OP_TO_ID = {name: i + 1 for i, name in enumerate(PROJ_OP_LIST)}
ID_TO_PROJ_OP = {i + 1: name for i, name in enumerate(PROJ_OP_LIST)}
LANE0_ID_TO_TYPE = {i + 1: name for i, name in enumerate(LANE0_TYPE_LIST)}
_ENTITY_KEY_RE = re.compile(r"^\d+:p?\d+$")


class UnknownBaselineError(ValueError):
    """Raised when a Lane 1 delta references an unknown or evicted baseline tick."""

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


def _encode_zigzag(v: int) -> bytes:
    return _encode_varu(v * 2 if v >= 0 else (-v * 2 - 1))


def _read_zigzag(data: bytes, pos: int) -> tuple[int, int]:
    u, pos = _read_varu(data, pos)
    return (u // 2 if (u % 2 == 0) else -((u + 1) // 2)), pos


def _read_f64(data: bytes, pos: int) -> tuple[float, int]:
    if pos + 8 > len(data):
        raise ValueError("codec truncated f64")
    return struct.unpack(">d", data[pos : pos + 8])[0], pos + 8


def _is_num(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _q_half(v) -> int | None:
    if not _is_num(v):
        return None
    return math.floor(v * 2.0 + 0.5)


def _q_angle(v) -> int | None:
    if not _is_num(v):
        return None
    return math.floor((v % 360.0) * 2.0 + 0.5) % 720


def decode_at(data: bytes, i: int):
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
        if i + n > len(data):
            raise ValueError("codec truncated string")
        return data[i : i + n].decode("utf-8"), i + n
    if tag == 0x17:
        n, i = _read_varu(data, i)
        items = []
        for _ in range(n):
            item, i = decode_at(data, i)
            items.append(item)
        return items, i
    if tag == 0x18:
        n, i = _read_varu(data, i)
        obj = {}
        for _ in range(n):
            klen, i = _read_varu(data, i)
            if i + klen > len(data):
                raise ValueError("codec truncated key")
            key = data[i : i + klen].decode("utf-8")
            i += klen
            obj[key], i = decode_at(data, i)
        return obj, i
    if tag == 0x19:
        n, i = _read_varu(data, i)
        obj = {}
        for _ in range(n):
            k, i = decode_at(data, i)
            v, i = decode_at(data, i)
            obj[k] = v
        return obj, i
    if tag == 0x1A:
        u, i = _read_varu(data, i)
        z = (u // 2) if (u % 2 == 0) else -((u + 1) // 2)
        return z / 2.0, i
    if 0x80 <= tag <= 0x9F:
        n = tag - 0x80
        if i + n > len(data):
            raise ValueError("codec truncated short string")
        return data[i : i + n].decode("utf-8"), i + n
    if 0xA0 <= tag <= 0xDF:
        return tag - 0xA0, i
    if 0xE0 <= tag <= 0xEF:
        n = tag - 0xE0
        items = []
        for _ in range(n):
            item, i = decode_at(data, i)
            items.append(item)
        return items, i
    if 0xF0 <= tag <= 0xFF:
        n = tag - 0xF0
        obj = {}
        for _ in range(n):
            klen, i = _read_varu(data, i)
            if i + klen > len(data):
                raise ValueError("codec truncated key")
            key = data[i : i + klen].decode("utf-8")
            i += klen
            obj[key], i = decode_at(data, i)
        return obj, i
    raise ValueError(f"bad tag 0x{tag:02x}")


def decode(data: bytes):
    value, end = decode_at(data, 0)
    if end != len(data):
        raise ValueError("trailing bytes")
    return value


def frame_bytes(body: bytes) -> bytes:
    if len(body) > 64 * 1024:
        raise ValueError("message byte limit")
    return struct.pack(">I", len(body)) + body


def frame(msg: dict) -> bytes:
    return frame_bytes(encode(msg))


# --------------------------------------------------------------- BinWire ----


def is_bin_frame(data: bytes) -> bool:
    return bool(data) and data[0] in (TAG_SNAP, TAG_EV, TAG_LANE0, TAG_LANE1)


def _encode_key(key: str, inst: int | None) -> bytes:
    if inst is not None:
        prefix = f"{inst}:"
        if key.startswith(prefix):
            rest = key[len(prefix) :]
            if rest.startswith("p") and rest[1:].isdigit():
                num = int(rest[1:])
                if str(num) == rest[1:]:
                    return b"\x02" + _encode_varu(num)
            elif rest.isdigit():
                num = int(rest)
                if str(num) == rest:
                    return b"\x01" + _encode_varu(num)
    kb = key.encode("utf-8")
    return b"\x03" + _encode_varu(len(kb)) + kb


def _decode_key(data: bytes, pos: int, inst: int | None) -> tuple[str, int]:
    if pos >= len(data):
        raise ValueError("bin truncated key")
    mode = data[pos]
    pos += 1
    if mode == 1:
        num, pos = _read_varu(data, pos)
        return f"{inst or 0}:{num}", pos
    if mode == 2:
        num, pos = _read_varu(data, pos)
        return f"{inst or 0}:p{num}", pos
    if mode == 3:
        length, pos = _read_varu(data, pos)
        if pos + length > len(data):
            raise ValueError("bin truncated raw key")
        return data[pos : pos + length].decode("utf-8"), pos + length
    raise ValueError("bin bad key mode")


def _decode_lane1_key(data: bytes, pos: int):
    if pos >= len(data):
        raise ValueError("bin truncated lane1 key")
    mode = data[pos]
    pos += 1
    if mode == 1:
        return _read_varu(data, pos)
    if mode == 2:
        length, pos = _read_varu(data, pos)
        if pos + length > len(data):
            raise ValueError("bin truncated lane1 string key")
        return data[pos : pos + length].decode("utf-8"), pos + length
    raise ValueError("bin bad lane1 key mode")


def _write_new_strings(strings: list[str]) -> bytes:
    parts = [_encode_varu(len(strings))]
    for s in strings:
        sb = s.encode("utf-8")
        parts.append(_encode_varu(len(sb)) + sb)
    return b"".join(parts)


class BinWireEncoder:
    """Byte-exact Python BinWire v1 encoder matching src/protocol/bin_wire.lua."""

    def __init__(self):
        self.str_list: list[str] = []
        self.str_to_id: dict[str, int] = {}
        self.inst: int | None = None

    def _intern(self, s: str | None, pending: list[str] | None = None) -> int:
        if s is None:
            return 0
        sid = self.str_to_id.get(s)
        if sid is not None:
            return sid
        sid = len(self.str_list) + 1
        self.str_list.append(s)
        self.str_to_id[s] = sid
        if pending is not None:
            pending.append(s)
        return sid

    def encode_snap(self, snap: dict) -> bytes:
        """Encode snap2 as a self-contained BinWire TAG_SNAP (0x02) keyframe."""
        self.str_list = []
        self.str_to_id = {}
        room = snap.get("room")
        inst = room.get("inst") if isinstance(room, dict) else None
        self.inst = inst
        hud = snap.get("hud")
        names = snap.get("names")
        app = snap.get("app")
        ack = snap.get("ack")
        own = snap.get("own")
        ents = snap.get("ents") or []

        for e in ents:
            if e.get("n") is not None:
                self._intern(e["n"])
            if e.get("o") is not None:
                self._intern(e["o"])
            act = e.get("act")
            if isinstance(act, dict) and act.get("w") is not None:
                self._intern(act["w"])

        flags = (
            (2 if room is not None else 0)
            | (4 if hud is not None else 0)
            | (8 if names is not None else 0)
            | (16 if app is not None else 0)
            | (32 if ack is not None else 0)
            | (64 if own is not None else 0)
            | (128 if self.str_list else 0)
        )
        out = [
            bytes((TAG_SNAP, flags)),
            _encode_varu(int(snap["tick"])),
            struct.pack(">d", float(snap["time"])),
        ]
        if self.str_list:
            out.append(_write_new_strings(self.str_list))
        if room is not None:
            out.append(encode(room))
        if hud is not None:
            out.append(encode(hud))
        if names is not None:
            out.append(encode(names))
        if app is not None:
            out.append(encode(app))
        if ack is not None:
            out.append(bytes((len(ack),)))
            for v in ack:
                out.append(_encode_varu(int(v or 0)))

        out.append(_encode_varu(len(ents)))
        for e in ents:
            out.append(_encode_key(e["k"], inst))
            cls_id = CLS_TO_ID.get(e.get("c"), 0)
            qx = _q_half(e.get("x"))
            qy = _q_half(e.get("y"))
            qa = _q_angle(e.get("a"))
            extra = {k: e[k] for k in EXTRA_ENTITY_KEYS if e.get(k) is not None} or None

            has_id = e.get("id") is not None
            has_n = e.get("n") is not None
            has_sub = e.get("sub") is not None
            has_s = e.get("s") is not None
            has_o = e.get("o") is not None
            has_pos = qx is not None and qy is not None
            has_a = qa is not None
            has_hp = e.get("hp") is not None or e.get("mhp") is not None or e.get("al") is not None
            m1 = (
                (1 if has_id else 0)
                | (2 if has_n else 0)
                | (4 if has_sub else 0)
                | (8 if has_s else 0)
                | (16 if has_o else 0)
                | (32 if has_pos else 0)
                | (64 if has_a else 0)
                | (128 if has_hp else 0)
            )

            has_st = e.get("st") is not None
            has_tp = e.get("tp") is not None
            has_hit_t = e.get("hitT") is not None
            has_vis_sc = e.get("vis") is not None or e.get("sc") is not None
            has_act = e.get("act") is not None
            has_vel = e.get("vx") is not None or e.get("vy") is not None
            has_extra = extra is not None
            m2 = (
                (1 if has_st else 0)
                | (2 if has_tp else 0)
                | (4 if has_hit_t else 0)
                | (8 if has_vis_sc else 0)
                | (16 if has_act else 0)
                | (32 if has_vel else 0)
                | (64 if has_extra else 0)
            )

            out.append(bytes((cls_id, m1, m2)))
            if has_id:
                out.append(_encode_varu(int(e["id"])))
            if has_n:
                out.append(_encode_varu(self._intern(e["n"])))
            if has_sub:
                out.append(bytes((SUB_TO_ID.get(e["sub"], 0),)))
            if has_s:
                out.append(bytes((int(e["s"]),)))
            if has_o:
                out.append(_encode_varu(self._intern(e["o"])))
            if has_pos:
                out.append(_encode_zigzag(qx) + _encode_zigzag(qy))
            if has_a:
                out.append(_encode_varu(qa))
            if has_hp:
                al = e.get("al")
                hflags = (
                    (1 if e.get("hp") is not None else 0)
                    | (2 if e.get("mhp") is not None else 0)
                    | (4 if al is True else (8 if al is False else 0))
                )
                out.append(bytes((hflags,)))
                if e.get("hp") is not None:
                    out.append(encode(e["hp"]))
                if e.get("mhp") is not None:
                    out.append(encode(e["mhp"]))
            if has_st:
                out.append(bytes((ST_TO_ID.get(e["st"], 0),)))
            if has_tp:
                out.append(_encode_varu(int(e["tp"])))
            if has_hit_t:
                out.append(_encode_varu(int(e["hitT"])))
            if has_vis_sc:
                vf = (1 if e.get("vis") is not None else 0) | (2 if e.get("sc") is not None else 0)
                out.append(bytes((vf,)))
                if e.get("vis") is not None:
                    out.append(encode(e["vis"]))
                if e.get("sc") is not None:
                    out.append(encode(e["sc"]))
            if has_act:
                act = e["act"]
                out.append(
                    _encode_varu(self._intern(act["w"]))
                    + bytes((ACT_PH_TO_ID.get(act["ph"], 0),))
                    + _encode_varu(int(act["t0"]))
                )
            if has_vel:
                vx = math.floor(float(e.get("vx") or 0) + 0.5)
                vy = math.floor(float(e.get("vy") or 0) + 0.5)
                out.append(_encode_zigzag(vx) + _encode_zigzag(vy))
            if has_extra:
                out.append(encode(extra))

        if own is not None:
            out.append(encode(own))
        return b"".join(out)

    def encode_ev2(self, msg: dict) -> bytes:
        """Encode ev2 batch as BinWire TAG_EV (0x03) sharing the encoder string table."""
        ev_list = msg.get("list") or []
        pending: list[str] = []
        body = []
        inst = self.inst
        for ev in ev_list:
            k = ev.get("k")
            if k == "anim" and ev.get("e") and ev.get("clip"):
                ef = (
                    (1 if ev.get("sp") is not None else 0)
                    | (2 if ev.get("sr") is not None else 0)
                    | (4 if ev.get("g") is not None else 0)
                )
                body.append(bytes((1, ef)))
                body.append(_encode_key(ev["e"], inst))
                body.append(_encode_varu(self._intern(ev["clip"], pending)))
                if ev.get("sp") is not None:
                    body.append(encode(ev["sp"]))
                if ev.get("sr") is not None:
                    body.append(encode(ev["sr"]))
                if ev.get("g") is not None:
                    body.append(_encode_varu(self._intern(ev["g"], pending)))
            elif (
                k == "fx"
                and ev.get("op") in FX_OP_TO_ID
                and ev.get("color") is None
                and ev.get("ox") is None
                and ev.get("oy") is None
                and ev.get("sc") is None
                and ev.get("sr") is None
            ):
                ef = (
                    (1 if ev.get("e") is not None else 0)
                    | (2 if ev.get("x") is not None else 0)
                    | (4 if ev.get("name") is not None else 0)
                    | (8 if ev.get("g") is not None else 0)
                    | (16 if ev.get("val") is not None else 0)
                    | (32 if ev.get("dur") is not None else 0)
                    | (64 if ev.get("a") is not None else 0)
                )
                body.append(bytes((2, FX_OP_TO_ID[ev["op"]], ef)))
                if ev.get("e") is not None:
                    body.append(_encode_key(ev["e"], inst))
                if ev.get("x") is not None:
                    body.append(_encode_zigzag(_q_half(ev["x"])) + _encode_zigzag(_q_half(ev["y"])))
                if ev.get("name") is not None:
                    body.append(_encode_varu(self._intern(ev["name"], pending)))
                if ev.get("g") is not None:
                    body.append(_encode_varu(self._intern(ev["g"], pending)))
                if ev.get("val") is not None:
                    body.append(encode(ev["val"]))
                if ev.get("dur") is not None:
                    body.append(encode(ev["dur"]))
                if ev.get("a") is not None:
                    body.append(_encode_varu(_q_angle(ev["a"])))
            elif (
                k == "proj"
                and ev.get("op") in PROJ_OP_TO_ID
                and ev.get("e") is not None
                and ev.get("br") is None
                and ev.get("sm") is None
                and ev.get("sc") is None
            ):
                ef = (
                    (1 if ev.get("n") is not None else 0)
                    | (2 if ev.get("o") is not None else 0)
                    | (4 if ev.get("x") is not None else 0)
                    | (8 if ev.get("a") is not None else 0)
                    | (16 if ev.get("spd") is not None else 0)
                    | (32 if ev.get("rng") is not None else 0)
                    | (64 if ev.get("tgt") is not None else 0)
                )
                body.append(bytes((4, PROJ_OP_TO_ID[ev["op"]], ef)))
                body.append(_encode_key(ev["e"], inst))
                if ev.get("n") is not None:
                    body.append(_encode_varu(self._intern(ev["n"], pending)))
                if ev.get("o") is not None:
                    body.append(_encode_key(ev["o"], inst))
                if ev.get("x") is not None:
                    body.append(_encode_zigzag(_q_half(ev["x"])) + _encode_zigzag(_q_half(ev["y"])))
                if ev.get("a") is not None:
                    body.append(_encode_varu(_q_angle(ev["a"])))
                if ev.get("spd") is not None:
                    body.append(encode(ev["spd"]))
                if ev.get("rng") is not None:
                    body.append(encode(ev["rng"]))
                if ev.get("tgt") is not None:
                    body.append(_encode_key(ev["tgt"], inst))
            else:
                body.append(b"\x00" + encode(ev))

        out = [bytes((TAG_EV, 1 if pending else 0)), _encode_varu(int(msg.get("tick") or 0))]
        if pending:
            out.append(_write_new_strings(pending))
        out.append(_encode_varu(len(ev_list)))
        if body:
            out.append(b"".join(body))
        return b"".join(out)


def encode_bin_snap(snap: dict) -> bytes:
    """Encode a snap2 dictionary as a standalone BinWire v1 TAG_SNAP keyframe."""
    return BinWireEncoder().encode_snap(snap)


class BinWireDecoder:
    """Stateful BinWire v1 + Codec decoder matching src/protocol/bin_wire.lua and src/net/tcp.lua."""

    def __init__(self, ring_k: int = ACK_BASELINE_RING_K):
        self.ring_k = ring_k
        self._reset_snap()
        self.lane1_ring: list[dict | None] = [None] * ring_k
        self.lane1_by_tick: dict[int, int] = {}
        self.lane1_write_idx = -1
        self.last_snap2_meta: dict | None = None

    def _reset_snap(self):
        self.str_list: list[str] = []
        self.slots: list[dict] = []
        self.tick = 0
        self.time = 0.0
        self.inst: int | None = None
        self.room = None
        self.hud = None
        self.names = None
        self.app = None
        self.ack = None

    def _read_new_strings(self, data: bytes, pos: int) -> int:
        count, pos = _read_varu(data, pos)
        if count > 4096:
            raise ValueError("bin string table overflow")
        for _ in range(count):
            length, pos = _read_varu(data, pos)
            if pos + length > len(data):
                raise ValueError("bin truncated string")
            self.str_list.append(data[pos : pos + length].decode("utf-8"))
            pos += length
        return pos

    def _get_str(self, sid: int) -> str | None:
        if sid == 0:
            return None
        if sid < 1 or sid > len(self.str_list):
            raise ValueError(f"bin bad string id {sid}")
        return self.str_list[sid - 1]

    def _read_spawn_entity(self, data: bytes, pos: int, inst: int | None) -> tuple[dict, int]:
        k, pos = _decode_key(data, pos, inst)
        if pos + 3 > len(data):
            raise ValueError("bin truncated spawn entity")
        cls_id, m1, m2 = data[pos], data[pos + 1], data[pos + 2]
        pos += 3
        cls = ID_TO_CLS.get(cls_id)
        if not cls:
            raise ValueError(f"bin bad entity class {cls_id}")
        slot: dict = {"k": k, "c": cls, "dx": 0, "dy": 0}
        if m1 & 1:
            slot["id"], pos = _read_varu(data, pos)
        if m1 & 2:
            nid, pos = _read_varu(data, pos)
            slot["n"] = self._get_str(nid)
        if m1 & 4:
            slot["sub"] = ID_TO_SUB.get(data[pos])
            pos += 1
        if m1 & 8:
            slot["s"] = data[pos]
            pos += 1
        if m1 & 16:
            oid, pos = _read_varu(data, pos)
            slot["o"] = self._get_str(oid)
        if m1 & 32:
            slot["qx"], pos = _read_zigzag(data, pos)
            slot["qy"], pos = _read_zigzag(data, pos)
        if m1 & 64:
            slot["qa"], pos = _read_varu(data, pos)
        if m1 & 128:
            hf = data[pos]
            pos += 1
            if hf & 1:
                slot["hp"], pos = decode_at(data, pos)
            if hf & 2:
                slot["mhp"], pos = decode_at(data, pos)
            if hf & 4:
                slot["al"] = True
            elif hf & 8:
                slot["al"] = False
        if m2 & 1:
            slot["st"] = ID_TO_ST.get(data[pos])
            pos += 1
        if m2 & 2:
            slot["tp"], pos = _read_varu(data, pos)
        if m2 & 4:
            slot["hitT"], pos = _read_varu(data, pos)
        if m2 & 8:
            vf = data[pos]
            pos += 1
            if vf & 1:
                slot["vis"], pos = decode_at(data, pos)
            if vf & 2:
                slot["sc"], pos = decode_at(data, pos)
        if m2 & 16:
            wid, pos = _read_varu(data, pos)
            phid = data[pos]
            pos += 1
            t0, pos = _read_varu(data, pos)
            slot["act"] = {"w": self._get_str(wid), "ph": ID_TO_ACT_PH.get(phid), "t0": t0}
        if m2 & 32:
            slot["vx"], pos = _read_zigzag(data, pos)
            slot["vy"], pos = _read_zigzag(data, pos)
        if m2 & 64:
            slot["extra"], pos = decode_at(data, pos)
        if m2 & 128:
            slot["dx"], pos = _read_zigzag(data, pos)
            slot["dy"], pos = _read_zigzag(data, pos)
        return slot, pos

    @staticmethod
    def _materialize_ent(slot: dict) -> dict:
        ent: dict = {"k": slot["k"], "c": slot["c"]}
        for field in ("id", "n", "sub", "s", "o", "vx", "vy", "hp", "mhp", "al", "st", "tp", "hitT", "vis", "sc"):
            if slot.get(field) is not None:
                ent[field] = slot[field]
        if slot.get("qx") is not None:
            ent["x"] = slot["qx"] * 0.5
        if slot.get("qy") is not None:
            ent["y"] = slot["qy"] * 0.5
        if slot.get("qa") is not None:
            ent["a"] = slot["qa"] * 0.5
        if slot.get("act") is not None:
            act = slot["act"]
            ent["act"] = {"w": act["w"], "ph": act["ph"], "t0": act["t0"]}
        if isinstance(slot.get("extra"), dict):
            for k, v in slot["extra"].items():
                ent[k] = copy.deepcopy(v)
        return ent

    @staticmethod
    def _read_ack_delta(data: bytes, pos: int, prev_ack: list | None, is_delta: bool) -> tuple[list[int], int]:
        if pos >= len(data):
            raise ValueError("bin truncated ack")
        length = data[pos]
        pos += 1
        ack = []
        if not is_delta or not prev_ack or len(prev_ack) != length:
            for _ in range(length):
                v, pos = _read_varu(data, pos)
                ack.append(v)
        else:
            for i in range(length):
                d, pos = _read_zigzag(data, pos)
                ack.append((prev_ack[i] or 0) + d)
        return ack, pos

    def _ring_store(self, tick: int, entry: dict):
        idx = (self.lane1_write_idx + 1) % self.ring_k
        self.lane1_write_idx = idx
        old = self.lane1_ring[idx]
        if old is not None and self.lane1_by_tick.get(old["tick"]) == idx:
            del self.lane1_by_tick[old["tick"]]
        self.lane1_ring[idx] = entry
        self.lane1_by_tick[tick] = idx

    def _ring_get(self, tick: int) -> dict | None:
        if not isinstance(tick, int) or tick <= 0:
            return None
        idx = self.lane1_by_tick.get(tick)
        if idx is None:
            return None
        entry = self.lane1_ring[idx]
        return entry if (entry is not None and entry["tick"] == tick) else None

    def _canonicalize_lane1_ent(self, e: dict) -> dict:
        key = e.get("key")
        if key is None:
            key = e.get("k")
        if key is None:
            key = e.get("id")
        cls = e.get("c") or e.get("class") or "unit"
        ang = e.get("a") if e.get("a") is not None else e.get("angle")
        tp = e.get("tpEpoch") if e.get("tpEpoch") is not None else e.get("tp")
        act = e.get("act")
        if not (isinstance(act, dict) and isinstance(act.get("w"), str) and act["w"] and act.get("ph") in ACT_PH_TO_ID):
            act = None
        else:
            act = {"w": act["w"], "ph": act["ph"], "t0": int(act.get("t0") or 0)}
        st = e.get("st") if e.get("st") in ST_TO_ID else None
        return {
            "key": key,
            "c": cls,
            "qx": _q_half(e.get("x")),
            "qy": _q_half(e.get("y")),
            "qz": _q_half(e.get("z")) if e.get("z") is not None else None,
            "vx": math.floor(e["vx"] + 0.5) if _is_num(e.get("vx")) else None,
            "vy": math.floor(e["vy"] + 0.5) if _is_num(e.get("vy")) else None,
            "vz": math.floor(e["vz"] + 0.5) if _is_num(e.get("vz")) else None,
            "qa": _q_angle(ang) if ang is not None else None,
            "hp": e.get("hp"),
            "mhp": e.get("mhp"),
            "arm": e.get("arm"),
            "sh": e.get("sh"),
            "al": e.get("al"),
            "tpEpoch": tp,
            "isBoss": True if e.get("isBoss") is True else None,
            "st": st,
            "hitT": int(e["hitT"]) if _is_num(e.get("hitT")) and e["hitT"] >= 0 else None,
            "act": act,
            "vis": e.get("vis") if _is_num(e.get("vis")) else None,
            "sc": e.get("sc") if _is_num(e.get("sc")) else None,
        }

    def _cache_snap2_meta(self, msg: dict):
        ents = msg.get("ents") or []
        ents_by_key = {e["k"]: copy.deepcopy(e) for e in ents if isinstance(e, dict) and e.get("k") is not None}
        self.last_snap2_meta = {
            "room": copy.deepcopy(msg.get("room")),
            "ack": copy.deepcopy(msg.get("ack")),
            "hud": copy.deepcopy(msg.get("hud")),
            "names": copy.deepcopy(msg.get("names")),
            "app": copy.deepcopy(msg.get("app")),
            "own": copy.deepcopy(msg.get("own")),
            "entsByKey": ents_by_key,
        }
        tick = msg.get("tick")
        if msg.get("parts") is None and isinstance(tick, int) and tick > 0:
            by_key = {}
            for e in ents:
                ce = self._canonicalize_lane1_ent(e)
                if ce["key"] is not None:
                    by_key[ce["key"]] = ce
            room = msg.get("room")
            self._ring_store(
                tick,
                {
                    "tick": tick,
                    "time": msg.get("time", tick / 30.0),
                    "roomInst": room.get("inst") if isinstance(room, dict) else None,
                    "entitiesByKey": by_key,
                },
            )

    def _decode_snap(self, data: bytes) -> dict:
        if len(data) < 4 or data[0] != TAG_SNAP:
            raise ValueError("bin bad snap header")
        flags = data[1]
        is_delta = bool(flags & 1)
        has_room = bool(flags & 2)
        has_hud = bool(flags & 4)
        has_names = bool(flags & 8)
        has_app = bool(flags & 16)
        has_ack = bool(flags & 32)
        has_own = bool(flags & 64)
        has_str = bool(flags & 128)
        pos = 2

        if not is_delta:
            self._reset_snap()
            tick, pos = _read_varu(data, pos)
            t, pos = _read_f64(data, pos)
            if has_str:
                pos = self._read_new_strings(data, pos)
            if has_room:
                self.room, pos = decode_at(data, pos)
            if has_hud:
                self.hud, pos = decode_at(data, pos)
            if has_names:
                self.names, pos = decode_at(data, pos)
            if has_app:
                self.app, pos = decode_at(data, pos)
            if has_ack:
                self.ack, pos = self._read_ack_delta(data, pos, None, False)
            self.inst = self.room.get("inst") if isinstance(self.room, dict) else None

            count, pos = _read_varu(data, pos)
            if count > 4096:
                raise ValueError("bin entity count overflow")
            ents = []
            for _ in range(count):
                slot, pos = self._read_spawn_entity(data, pos, self.inst)
                self.slots.append(slot)
                ents.append(self._materialize_ent(slot))
            own = None
            if has_own:
                own, pos = decode_at(data, pos)
            if pos != len(data):
                raise ValueError("bin trailing keyframe bytes")
            self.tick, self.time = tick, t
        else:
            tick_delta, pos = _read_varu(data, pos)
            base_tick, pos = _read_varu(data, pos)
            if base_tick != self.tick:
                raise UnknownBaselineError(f"bin delta base mismatch: got {base_tick} expected {self.tick}")
            tick = base_tick + tick_delta
            time_mode = data[pos]
            pos += 1
            if time_mode == 1:
                dt_us, pos = _read_zigzag(data, pos)
                t = self.time + dt_us * 1e-6
            elif time_mode == 2:
                t, pos = _read_f64(data, pos)
            else:
                raise ValueError("bin bad time mode")
            dt = t - self.time

            if has_str:
                pos = self._read_new_strings(data, pos)
            if has_room:
                self.room, pos = decode_at(data, pos)
            if has_hud:
                self.hud, pos = decode_at(data, pos)
            if has_names:
                self.names, pos = decode_at(data, pos)
            if has_app:
                self.app, pos = decode_at(data, pos)
            if has_ack:
                self.ack, pos = self._read_ack_delta(data, pos, self.ack, True)
            self.inst = self.room.get("inst") if isinstance(self.room, dict) else None

            desp_count, pos = _read_varu(data, pos)
            removed = set()
            prev_desp = 0
            for _ in range(desp_count):
                d, pos = _read_varu(data, pos)
                prev_desp += d
                removed.add(prev_desp)
            surviving = [slot for idx, slot in enumerate(self.slots, 1) if idx not in removed]
            surv_count = len(surviving)
            bitmap_len = (surv_count + 7) // 8
            if pos + bitmap_len > len(data):
                raise ValueError("bin truncated bitmap")
            bm_start = pos
            pos += bitmap_len

            ents = []
            for idx, slot in enumerate(surviving):
                prev_qx, prev_qy = slot.get("qx"), slot.get("qy")
                prev_tp = slot.get("tp")
                is_dirty = bool((data[bm_start + (idx // 8)] >> (idx % 8)) & 1)
                vel_explicit = False
                if not is_dirty:
                    if slot.get("qx") is not None:
                        slot["qx"] += slot.get("dx", 0)
                        slot["qy"] += slot.get("dy", 0)
                else:
                    emask = data[pos]
                    pos += 1
                    if emask & 1:
                        pm = data[pos]
                        pos += 1
                        if pm == 1:
                            ex, pos = _read_zigzag(data, pos)
                            ey, pos = _read_zigzag(data, pos)
                            slot["qx"] = (slot.get("qx") or 0) + slot.get("dx", 0) + ex
                            slot["qy"] = (slot.get("qy") or 0) + slot.get("dy", 0) + ey
                        elif pm == 2:
                            slot["qx"], pos = _read_zigzag(data, pos)
                            slot["qy"], pos = _read_zigzag(data, pos)
                        elif pm == 0:
                            slot["qx"], slot["qy"] = None, None
                        else:
                            raise ValueError("bin bad pos mode")
                    elif slot.get("qx") is not None:
                        slot["qx"] += slot.get("dx", 0)
                        slot["qy"] += slot.get("dy", 0)
                    if emask & 2:
                        am = data[pos]
                        pos += 1
                        if am == 1:
                            da, pos = _read_zigzag(data, pos)
                            slot["qa"] = ((slot.get("qa") or 0) + da) % 720
                        elif am == 2:
                            slot["qa"], pos = _read_varu(data, pos)
                        elif am == 0:
                            slot["qa"] = None
                        else:
                            raise ValueError("bin bad angle mode")
                    if emask & 4:
                        hf = data[pos]
                        pos += 1
                        if hf & 1:
                            hm = data[pos]
                            pos += 1
                            if hm == 1:
                                dhp, pos = _read_zigzag(data, pos)
                                slot["hp"] = (slot.get("hp") or 0) + dhp
                            elif hm == 2:
                                slot["hp"], pos = decode_at(data, pos)
                            else:
                                raise ValueError("bin bad hp mode")
                        if hf & 2:
                            slot["mhp"], pos = decode_at(data, pos)
                        if hf & 4:
                            if hf & 8:
                                slot["al"] = True
                            elif hf & 16:
                                slot["al"] = False
                            else:
                                slot["al"] = None
                    if emask & 8:
                        sf = data[pos]
                        pos += 1
                        if sf & 1:
                            slot["st"] = ID_TO_ST.get(data[pos])
                            pos += 1
                        if sf & 2:
                            slot["vis"], pos = decode_at(data, pos)
                        if sf & 4:
                            slot["sc"], pos = decode_at(data, pos)
                    if emask & 16:
                        af = data[pos]
                        pos += 1
                        if af & 1:
                            tp, pos = _read_varu(data, pos)
                            slot["tp"] = tp if tp > 0 else None
                        if af & 2:
                            ht, pos = _read_varu(data, pos)
                            slot["hitT"] = ht if ht > 0 else None
                        if af & 4:
                            if af & 8:
                                wid, pos = _read_varu(data, pos)
                                phid = data[pos]
                                pos += 1
                                t0, pos = _read_varu(data, pos)
                                slot["act"] = {"w": self._get_str(wid), "ph": ID_TO_ACT_PH.get(phid), "t0": t0}
                            else:
                                slot["act"] = None
                    if emask & 32:
                        vel_explicit = True
                        vm = data[pos]
                        pos += 1
                        if vm == 0:
                            slot["vx"], slot["vy"] = None, None
                        elif vm == 1:
                            slot["vx"], pos = _read_zigzag(data, pos)
                            slot["vy"], pos = _read_zigzag(data, pos)
                        else:
                            raise ValueError("bin bad vel mode")
                    if emask & 64:
                        slot["extra"], pos = decode_at(data, pos)

                if prev_qx is not None and slot.get("qx") is not None:
                    slot["dx"] = slot["qx"] - prev_qx
                    slot["dy"] = slot["qy"] - prev_qy
                else:
                    slot["dx"], slot["dy"] = 0, 0
                if not vel_explicit:
                    if (
                        slot["c"] in ("hero", "unit")
                        and dt > 0
                        and slot.get("tp") == prev_tp
                        and prev_qx is not None
                        and slot.get("qx") is not None
                    ):
                        slot["vx"] = math.floor(((slot["qx"] - prev_qx) * 0.5) / dt + 0.5)
                        slot["vy"] = math.floor(((slot["qy"] - prev_qy) * 0.5) / dt + 0.5)
                    else:
                        slot["vx"], slot["vy"] = None, None
                ents.append(self._materialize_ent(slot))

            spawn_count, pos = _read_varu(data, pos)
            if surv_count + spawn_count > 4096:
                raise ValueError("bin spawn count overflow")
            for _ in range(spawn_count):
                slot, pos = self._read_spawn_entity(data, pos, self.inst)
                surviving.append(slot)
                ents.append(self._materialize_ent(slot))
            self.slots = surviving

            own = None
            if has_own:
                own, pos = decode_at(data, pos)
            if pos != len(data):
                raise ValueError("bin trailing delta bytes")
            self.tick, self.time = tick, t

        msg: dict = {
            "t": "snap2",
            "v": 2,
            "tick": tick,
            "time": t,
            "room": copy.deepcopy(self.room),
            "ack": copy.deepcopy(self.ack if self.ack is not None else []),
            "ents": ents,
            "hud": copy.deepcopy(self.hud if self.hud is not None else []),
        }
        if self.names is not None:
            msg["names"] = copy.deepcopy(self.names)
        if self.app is not None:
            msg["app"] = copy.deepcopy(self.app)
        if own is not None:
            msg["own"] = own
        self._cache_snap2_meta(msg)
        return msg

    def _decode_ev2(self, data: bytes) -> dict:
        if len(data) < 4 or data[0] != TAG_EV:
            raise ValueError("bin bad ev header")
        flags = data[1]
        pos = 2
        tick, pos = _read_varu(data, pos)
        if flags & 1:
            pos = self._read_new_strings(data, pos)
        count, pos = _read_varu(data, pos)
        if count > 4096:
            raise ValueError("bin ev count overflow")
        ev_list = []
        inst = self.inst
        for _ in range(count):
            op = data[pos]
            pos += 1
            if op == 0:
                ev, pos = decode_at(data, pos)
                ev_list.append(ev)
            elif op == 1:
                ef = data[pos]
                pos += 1
                e, pos = _decode_key(data, pos, inst)
                cid, pos = _read_varu(data, pos)
                ev = {"k": "anim", "e": e, "clip": self._get_str(cid)}
                if ef & 1:
                    ev["sp"], pos = decode_at(data, pos)
                if ef & 2:
                    ev["sr"], pos = decode_at(data, pos)
                if ef & 4:
                    gid, pos = _read_varu(data, pos)
                    ev["g"] = self._get_str(gid)
                ev_list.append(ev)
            elif op == 2:
                fop, ef = data[pos], data[pos + 1]
                pos += 2
                ev = {"k": "fx", "op": ID_TO_FX_OP.get(fop)}
                if ef & 1:
                    ev["e"], pos = _decode_key(data, pos, inst)
                if ef & 2:
                    qx, pos = _read_zigzag(data, pos)
                    qy, pos = _read_zigzag(data, pos)
                    ev["x"], ev["y"] = qx * 0.5, qy * 0.5
                if ef & 4:
                    nid, pos = _read_varu(data, pos)
                    ev["name"] = self._get_str(nid)
                if ef & 8:
                    gid, pos = _read_varu(data, pos)
                    ev["g"] = self._get_str(gid)
                if ef & 16:
                    ev["val"], pos = decode_at(data, pos)
                if ef & 32:
                    ev["dur"], pos = decode_at(data, pos)
                if ef & 64:
                    qa, pos = _read_varu(data, pos)
                    ev["a"] = qa * 0.5
                ev_list.append(ev)
            elif op == 4:
                pop, ef = data[pos], data[pos + 1]
                pos += 2
                e, pos = _decode_key(data, pos, inst)
                ev = {"k": "proj", "op": ID_TO_PROJ_OP.get(pop), "e": e}
                if ef & 1:
                    nid, pos = _read_varu(data, pos)
                    ev["n"] = self._get_str(nid)
                if ef & 2:
                    ev["o"], pos = _decode_key(data, pos, inst)
                if ef & 4:
                    qx, pos = _read_zigzag(data, pos)
                    qy, pos = _read_zigzag(data, pos)
                    ev["x"], ev["y"] = qx * 0.5, qy * 0.5
                if ef & 8:
                    qa, pos = _read_varu(data, pos)
                    ev["a"] = qa * 0.5
                if ef & 16:
                    ev["spd"], pos = decode_at(data, pos)
                if ef & 32:
                    ev["rng"], pos = decode_at(data, pos)
                if ef & 64:
                    ev["tgt"], pos = _decode_key(data, pos, inst)
                ev_list.append(ev)
            else:
                raise ValueError(f"bin bad ev op {op}")
        if pos != len(data):
            raise ValueError("bin trailing ev bytes")
        return {"t": "ev2", "v": 2, "tick": tick, "list": ev_list}

    def _decode_lane0(self, data: bytes) -> dict:
        if len(data) < 4 or data[0] != TAG_LANE0:
            raise ValueError("bin bad lane0 header")
        flags, type_id = data[1], data[2]
        pos = 3
        if flags & 2:
            tag = LANE0_ID_TO_TYPE.get(type_id)
            if not tag:
                raise ValueError(f"bin bad lane0 type id {type_id}")
        else:
            length, pos = _read_varu(data, pos)
            if pos + length > len(data):
                raise ValueError("bin truncated lane0 type")
            tag = data[pos : pos + length].decode("utf-8")
            pos += length
        msg: dict = {"t": tag}
        if flags & 1:
            seat, pos = _read_varu(data, pos)
            seat_gen, pos = _read_varu(data, pos)
            room_inst, pos = _read_varu(data, pos)
            tp_epoch, pos = _read_varu(data, pos)
            view_tick, pos = _read_varu(data, pos)
            client_time, pos = _read_f64(data, pos)
            msg["env"] = {
                "seat": seat,
                "seatGen": seat_gen,
                "roomInst": room_inst,
                "tpEpoch": tp_epoch,
                "viewTick": view_tick,
                "clientTime": client_time,
            }
        has_rest = data[pos]
        pos += 1
        if has_rest == 1:
            rest, pos = decode_at(data, pos)
            if not isinstance(rest, dict):
                raise ValueError("bin bad lane0 payload")
            msg.update(rest)
        elif has_rest != 0:
            raise ValueError("bin bad lane0 body marker")
        if pos != len(data):
            raise ValueError("bin trailing lane0 bytes")
        return msg

    def _decode_lane1_record(self, data: bytes, pos: int, base_by_key: dict | None) -> tuple[object, dict, int]:
        key, pos = _decode_lane1_key(data, pos)
        if pos >= len(data):
            raise ValueError("bin truncated lane1 emask")
        emask = data[pos]
        pos += 1
        base = base_by_key.get(key) if base_by_key is not None else None
        cur = copy.deepcopy(base) if base is not None else {"key": key, "c": "unit"}

        if emask & 1:
            cur["c"] = ID_TO_CLS.get(data[pos], "unit")
            pos += 1
        if emask & 2:
            pm = data[pos]
            pos += 1
            if pm == 1:
                dx, pos = _read_zigzag(data, pos)
                dy, pos = _read_zigzag(data, pos)
                cur["qx"] = (cur.get("qx") or 0) + dx
                cur["qy"] = (cur.get("qy") or 0) + dy
            elif pm == 2:
                cur["qx"], pos = _read_zigzag(data, pos)
                cur["qy"], pos = _read_zigzag(data, pos)
            elif pm == 0:
                cur["qx"], cur["qy"] = None, None
            else:
                raise ValueError("bin bad lane1 pos mode")
        if emask & 4:
            zm = data[pos]
            pos += 1
            if zm == 1:
                dz, pos = _read_zigzag(data, pos)
                cur["qz"] = (cur.get("qz") or 0) + dz
            elif zm == 2:
                cur["qz"], pos = _read_zigzag(data, pos)
            elif zm == 0:
                cur["qz"] = None
            else:
                raise ValueError("bin bad lane1 z mode")
        if emask & 8:
            vm = data[pos]
            pos += 1
            if vm == 1:
                cur["vx"], pos = _read_zigzag(data, pos)
                cur["vy"], pos = _read_zigzag(data, pos)
            elif vm == 0:
                cur["vx"], cur["vy"] = None, None
            else:
                raise ValueError("bin bad lane1 vel mode")
        if emask & 16:
            vzm = data[pos]
            pos += 1
            if vzm == 1:
                cur["vz"], pos = _read_zigzag(data, pos)
            elif vzm == 0:
                cur["vz"] = None
            else:
                raise ValueError("bin bad lane1 vz mode")
        if emask & 32:
            am = data[pos]
            pos += 1
            if am == 1:
                cur["qa"], pos = _read_varu(data, pos)
            elif am == 0:
                cur["qa"] = None
            else:
                raise ValueError("bin bad lane1 ang mode")
        if emask & 64:
            vmask = data[pos]
            pos += 1
            cur["hp"], pos = decode_at(data, pos) if (vmask & 1) else (None, pos)
            cur["mhp"], pos = decode_at(data, pos) if (vmask & 2) else (None, pos)
            cur["arm"], pos = decode_at(data, pos) if (vmask & 4) else (None, pos)
            cur["sh"], pos = _read_varu(data, pos) if (vmask & 8) else (None, pos)
            if vmask & 16:
                cur["al"] = True
            elif vmask & 32:
                cur["al"] = False
            else:
                cur["al"] = None
        if emask & 128:
            mf = data[pos]
            pos += 1
            cur["tpEpoch"], pos = _read_varu(data, pos) if (mf & 1) else (None, pos)
            cur["isBoss"] = True if (mf & 2) else None
            if mf & 4:
                cur["st"] = ID_TO_ST.get(data[pos])
                pos += 1
            else:
                cur["st"] = None
            cur["hitT"], pos = _read_varu(data, pos) if (mf & 8) else (None, pos)
            if mf & 16:
                ph_id = data[pos]
                pos += 1
                t0, pos = _read_varu(data, pos)
                wlen, pos = _read_varu(data, pos)
                if pos + wlen > len(data):
                    raise ValueError("bin truncated lane1 act w")
                w = data[pos : pos + wlen].decode("utf-8")
                pos += wlen
                ph = ID_TO_ACT_PH.get(ph_id)
                cur["act"] = {"w": w, "ph": ph, "t0": t0} if (ph and wlen > 0) else None
            else:
                cur["act"] = None
            cur["vis"], pos = decode_at(data, pos) if (mf & 32) else (None, pos)
            cur["sc"], pos = decode_at(data, pos) if (mf & 64) else (None, pos)
        return key, cur, pos

    def _decode_lane1(self, data: bytes) -> dict:
        if len(data) < 11 or data[0] != TAG_LANE1:
            raise ValueError("bin bad lane1 header")
        flags = data[1]
        is_delta = bool(flags & 1)
        has_room_inst = bool(flags & 2)
        truncated = bool(flags & 4)
        has_ack = bool(flags & 8)
        pos = 2

        tick, pos = _read_varu(data, pos)
        baseline_tick = 0
        if is_delta:
            baseline_tick, pos = _read_varu(data, pos)
        t, pos = _read_f64(data, pos)
        room_inst = None
        if has_room_inst:
            room_inst, pos = _read_varu(data, pos)
        ack = None
        if has_ack:
            ack_len = data[pos]
            pos += 1
            if ack_len > 16:
                raise ValueError("bin bad lane1 ack")
            ack = []
            for _ in range(ack_len):
                v, pos = _read_varu(data, pos)
                ack.append(v)

        next_by_key: dict = {}
        despawned_keys: list = []
        if is_delta:
            base_entry = self._ring_get(baseline_tick)
            if base_entry is None:
                raise UnknownBaselineError("unknown_baseline")
            for k, be in base_entry["entitiesByKey"].items():
                next_by_key[k] = copy.deepcopy(be)
            desp_count, pos = _read_varu(data, pos)
            if desp_count > 4096:
                raise ValueError("bin lane1 despawn overflow")
            for _ in range(desp_count):
                dk, pos = _decode_lane1_key(data, pos)
                next_by_key.pop(dk, None)
                despawned_keys.append(dk)

        ent_count, pos = _read_varu(data, pos)
        if ent_count > 4096:
            raise ValueError("bin lane1 entity overflow")
        for _ in range(ent_count):
            key, ent, pos = self._decode_lane1_record(data, pos, next_by_key if is_delta else None)
            next_by_key[key] = ent

        if pos != len(data):
            raise ValueError("bin trailing lane1 bytes")

        self._ring_store(tick, {"tick": tick, "time": t, "roomInst": room_inst, "entitiesByKey": next_by_key})

        meta = self.last_snap2_meta
        meta_room = meta.get("room") if meta else None
        meta_room_inst = meta_room.get("inst") if isinstance(meta_room, dict) else None
        inst = room_inst if room_inst is not None else (meta_room_inst if meta_room_inst is not None else 1)
        ents_by_key = meta.get("entsByKey") if meta else None
        same_room_meta = (
            ents_by_key is not None
            and (room_inst is None or meta_room_inst is None or meta_room_inst == room_inst)
        )

        if same_room_meta and despawned_keys:
            for dk in despawned_keys:
                ents_by_key.pop(dk, None)
                if isinstance(dk, int):
                    ents_by_key.pop(f"{inst}:{dk}", None)
                    ents_by_key.pop(f"{inst}:p{dk}", None)

        ents = []
        emitted_keys = set()
        for idx, k_raw in enumerate(sorted(next_by_key, key=lambda v: str(v)), 1):
            src = next_by_key[k_raw]
            cls = src.get("c") or "unit"
            k = src.get("key")
            if isinstance(k, int):
                k = f"{inst}:p{k}" if cls == "proj" else f"{inst}:{k}"
            elif not (isinstance(k, str) and _ENTITY_KEY_RE.match(k)):
                k = f"{inst}:p{idx}" if cls == "proj" else f"{inst}:{idx}"
            base = (ents_by_key.get(k) or ents_by_key.get(src.get("key"))) if same_room_meta else None
            e = copy.deepcopy(base) if base is not None else {}
            e["k"], e["c"] = k, cls
            if src.get("qx") is not None:
                e["x"] = src["qx"] * 0.5
            if src.get("qy") is not None:
                e["y"] = src["qy"] * 0.5
            if src.get("vx") is not None:
                e["vx"] = src["vx"]
            else:
                e.pop("vx", None)
            if src.get("vy") is not None:
                e["vy"] = src["vy"]
            else:
                e.pop("vy", None)
            if src.get("qa") is not None:
                e["a"] = src["qa"] * 0.5
            for field in ("hp", "mhp", "al"):
                if src.get(field) is not None:
                    e[field] = src[field]
            tp = src.get("tpEpoch")
            if isinstance(tp, int) and tp >= 1:
                e["tp"] = tp
            for dyn in ("act", "hitT", "st", "vis", "sc"):
                val = src.get(dyn)
                if val is not None:
                    e[dyn] = copy.deepcopy(val)
                else:
                    e.pop(dyn, None)
            ents.append(e)
            emitted_keys.add(k)
            if same_room_meta:
                ents_by_key[k] = copy.deepcopy(e)

        if same_room_meta and truncated:
            for mk in sorted(k for k in ents_by_key if k not in emitted_keys):
                ents.append(copy.deepcopy(ents_by_key[mk]))
        elif same_room_meta and (not is_delta) and (not truncated):
            for mk in [k for k in ents_by_key if k not in emitted_keys]:
                del ents_by_key[mk]

        room = copy.deepcopy(meta_room) if meta_room is not None else None
        if isinstance(room, dict) and room_inst is not None and room.get("inst") != room_inst:
            room = None
        final_ack = ack if (ack is not None and len(ack) > 0) else (copy.deepcopy(meta["ack"]) if meta and meta.get("ack") is not None else [])
        if meta is not None and ack is not None and len(ack) > 0:
            meta["ack"] = copy.deepcopy(ack)
        snap: dict = {
            "t": "snap2",
            "v": 2,
            "tick": tick,
            "time": t,
            "room": room,
            "ack": final_ack,
            "ents": ents,
            "hud": copy.deepcopy(meta["hud"]) if (meta and meta.get("hud") is not None) else [],
        }
        if meta and meta.get("names") is not None:
            snap["names"] = copy.deepcopy(meta["names"])
        if meta and meta.get("app") is not None:
            snap["app"] = copy.deepcopy(meta["app"])
        if meta and meta.get("own") is not None:
            snap["own"] = copy.deepcopy(meta["own"])
        return snap

    def decode_frame(self, data: bytes):
        if is_bin_frame(data):
            tag = data[0]
            if tag == TAG_SNAP:
                return self._decode_snap(data)
            if tag == TAG_EV:
                return self._decode_ev2(data)
            if tag == TAG_LANE0:
                return self._decode_lane0(data)
            if tag == TAG_LANE1:
                return self._decode_lane1(data)
            raise ValueError(f"unknown bin tag 0x{tag:02x}")
        return decode(data)


def decode_wire_frame(data: bytes, decoder: BinWireDecoder | None = None):
    return (decoder or BinWireDecoder()).decode_frame(data)


def make_welcome(player_id: int | None = None, max_players: int | None = None, *, watch: bool = False, generation: int = 1) -> dict:
    """Build a canonical D137 v1 BinWire welcome message."""
    if watch:
        return {"t": "welcome", "protocol": PROTOCOL, "watch": True, "bin": BIN_WIRE_VERSION}
    return {
        "t": "welcome",
        "protocol": PROTOCOL,
        "playerId": player_id,
        "maxPlayers": max_players,
        "bin": BIN_WIRE_VERSION,
        "generation": generation,
    }


def build_replay_welcome(header: dict) -> dict:
    return make_welcome(header["seat"], header["maxPlayers"], generation=1)


def handle_replay_hello(header: dict, hello: dict) -> tuple[dict, bool]:
    """Validate incoming client hello for trace replay and return (reply_msg, accepted)."""
    if not isinstance(hello, dict) or hello.get("t") != "hello" or hello.get("protocol") != PROTOCOL or hello.get("view") != 2:
        return {"t": "error", "reason": "invalid hello, protocol or view (view 2 required)"}, False
    if hello.get("bin") != BIN_WIRE_VERSION:
        return {"t": "error", "reason": "unsupported_bin_version"}, False
    return build_replay_welcome(header), True


# ----------------------------------------------------------------- file ----


def write_trace(path: Path, seat: int, start_tick: int, max_players: int, records: list[tuple[int, dict]]):
    enc = BinWireEncoder()
    with open(path, "wb") as out:
        out.write(f"H2T-TRACE 2 {seat} {start_tick} {max_players}\n".encode("ascii"))
        for ms, msg in records:
            if isinstance(msg, dict) and msg.get("t") == "snap2":
                body = enc.encode_snap(msg)
            elif isinstance(msg, dict) and msg.get("t") == "ev2":
                body = enc.encode_ev2(msg)
            else:
                body = encode(msg)
            out.write(struct.pack(">I", ms) + frame_bytes(body))


def read_trace(path: Path):
    data = Path(path).read_bytes()
    newline = data.index(b"\n")
    words = data[:newline].decode("ascii").split()
    if len(words) != 5 or words[0] != "H2T-TRACE" or words[1] != "2":
        raise ValueError(f"not an H2T-TRACE 2 file: {words}")
    header = {"seat": int(words[2]), "startTick": int(words[3]), "maxPlayers": int(words[4])}
    records = []
    wire_dec = BinWireDecoder()
    i = newline + 1
    while i < len(data):
        if i + 8 > len(data):
            break
        ms, length = struct.unpack(">II", data[i : i + 8])
        if i + 8 + length > len(data):
            break  # the recorder was stopped mid record (trace info reports "truncated")
        raw = data[i + 4 : i + 8 + length]
        try:
            decoded = wire_dec.decode_frame(raw[4:])
        except UnknownBaselineError:
            i += 8 + length
            continue
        records.append((ms, raw, decoded))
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


def read_frames(buffer: bytearray, wire_dec: BinWireDecoder | None = None):
    messages = []
    dec = wire_dec or BinWireDecoder()
    while len(buffer) >= 4:
        (length,) = struct.unpack(">I", bytes(buffer[:4]))
        if len(buffer) < 4 + length:
            break
        body = bytes(buffer[4 : 4 + length])
        del buffer[: 4 + length]
        try:
            messages.append(dec.decode_frame(body))
        except UnknownBaselineError:
            continue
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
        server.close()
        return 2
    conn.setblocking(False)
    incoming = bytearray()
    wire_dec = BinWireDecoder()
    hello = None
    deadline = time.monotonic() + 5
    while hello is None and time.monotonic() < deadline:
        ready, _, _ = select.select([conn], [], [], 0.1)
        if ready:
            chunk = conn.recv(65536)
            if not chunk:
                break
            incoming += chunk
            for msg in read_frames(incoming, wire_dec):
                if isinstance(msg, dict) and msg.get("t") == "hello":
                    hello = msg
    if hello is None:
        state["state"] = "no hello"
        write_state(args.state, state)
        conn.close()
        server.close()
        return 2
    reply_msg, accepted = handle_replay_hello(header, hello)
    state.update(state="replaying" if accepted else f"refused: {reply_msg.get('reason')}",
                 hello={k: hello.get(k) for k in ("name", "protocol", "view", "bin")},
                 peer=f"{peer[0]}:{peer[1]}")
    conn.setblocking(True)
    conn.sendall(frame(reply_msg))
    if not accepted:
        write_state(args.state, state)
        conn.close()
        server.close()
        return 2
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
        for msg in read_frames(incoming, wire_dec):
            if isinstance(msg, dict) and msg.get("t") in ("E_POSE", "in"):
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


def welcome_cmd(args) -> int:
    header, _ = read_trace(Path(args.trace))
    if args.hello_hex:
        raw = bytes.fromhex(args.hello_hex.strip())
        body = raw[4:] if (len(raw) >= 4 and struct.unpack(">I", raw[:4])[0] == len(raw) - 4) else raw
        hello = decode(body)
        reply_msg, _ = handle_replay_hello(header, hello)
    else:
        reply_msg = build_replay_welcome(header)
    print(frame(reply_msg).hex())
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
    w = sub.add_parser("welcome", help="emit hex-encoded replay welcome frame for a trace (optionally validating client hello)")
    w.add_argument("trace")
    w.add_argument("--hello-hex", help="hex-encoded length-prefixed client hello frame to validate via handle_replay_hello")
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
    return {"info": info, "replay": replay, "check": check, "own": check_own, "dmgtext": dmgtext, "welcome": welcome_cmd}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
