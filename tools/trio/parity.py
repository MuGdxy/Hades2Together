#!/usr/bin/env python3
"""Seat parity readback of the resident trio (docs/trio.md, D048).

    python tools/trio/parity.py --root <trio package root> [--bots <state.json>] [--out <table.md>]

One table, seat 1 (guest1) against seat 2 (guest2), from the files the
instances write (no game calls):
  own seat error and facing  view-status.txt ownSeat / ownFacing (own_seat.lua)
  aim angle                  bots state.json aim.seats[s] (projectile vs target)
  latencies                  ownInput localLatencyMs / authLatencyMs / ackLatencyMs
  view check own             tools/trace/trace.py own_check on each status
  nameplates                 puppet / ownHero label fields (hack/puppet.lua)
  isolation                  gate counters since the last trio reset (D040)
  damage numbers             guest dmgText; server dual-hits-state textBy
  room barrier ready time    server roomSync ready=<seat>@<t> - startedAt
Prints JSON {rows, seats, pass, failures}; --out also writes a Markdown table.
PASS (D048): per seat errMedian <= 1 and aim median < 15 degrees, isolation 0.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import math
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("h2t_trace", HERE.parent / "trace" / "trace.py")
_trace = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_trace)

GUESTS = {1: "guest1", 2: "guest2"}


def read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def fields(line: str) -> dict:
    return dict(w.split("=", 1) for w in line.split(" ")[1:] if "=" in w)


def status_lines(text: str) -> dict:
    """First word -> fields; repeated words (puppet) -> list under key + 's'."""
    out: dict = {"puppet": []}
    for line in text.splitlines():
        head = line.split(" ", 1)[0]
        if head == "puppet":
            out["puppet"].append(fields(line))
        elif head and head not in out:
            out[head] = fields(line)
    return out


def num(value):
    try:
        v = float(value)
    except (TypeError, ValueError):
        return None
    return v if math.isfinite(v) else None


def lat(text):
    """`med/p95/max/nN` (own_seat.lua) -> dict."""
    if not text:
        return {"median": None, "p95": None, "max": None, "n": 0}
    parts = text.split("/")
    n = parts[3][1:] if len(parts) > 3 and parts[3].startswith("n") else "0"
    return {"median": num(parts[0]), "p95": num(parts[1]) if len(parts) > 1 else None,
            "max": num(parts[2]) if len(parts) > 2 else None, "n": int(n) if n.isdigit() else 0}


def gate_counters(s: dict) -> dict:
    rejected = sum(int(v) for k, v in (s.get("gateRejected") or {}).items() if k != "total" and v.isdigit())
    return {"gateRejected": rejected, "gatePersist": int((s.get("gatePersist") or {}).get("total", 0) or 0),
            "gatePlatform": int((s.get("gatePlatform") or {}).get("total", 0) or 0),
            "gateStartFailed": int((s.get("gateStart") or {}).get("failed", 0) or 0)}


def labels(s: dict, seat: int) -> dict:
    heroes = [p for p in s["puppet"] if p.get("c") == "hero"]
    shown = [p for p in heroes if p.get("labelExists") == "true" and p.get("labelText") not in (None, "", "none", "nil")]
    own = s.get("ownHero") or {}
    return {"otherHeroPuppets": len(heroes), "labelled": len(shown), "texts": sorted(p.get("labelText") for p in shown),
            "ownArrow": own.get("labelKind") == "arrow" and own.get("labelExists") == "true"}


def ready_times(server_status: str) -> dict:
    for line in server_status.splitlines():
        if line.startswith("roomSync "):
            f = fields(line)
            start = num(f.get("startedAt"))
            out = {"phase": f.get("phase"), "room": f.get("room"), "inst": f.get("inst"), "timedOut": f.get("timedOut"),
                   "releasedAfter": None, "seats": {}}
            released = num(f.get("releasedAt"))
            if start is not None and released is not None:
                out["releasedAfter"] = round(released - start, 3)
            for item in (f.get("ready") or "none").split(","):
                seat, _, at = item.partition("@")
                if seat.isdigit() and start is not None and num(at) is not None:
                    out["seats"][int(seat)] = round(num(at) - start, 3)
            return out
    return {}


def seat_block(root: Path, seat: int, bots: dict, store: Path) -> dict:
    guest = GUESTS[seat]
    profile = root / guest / "profile" / "Hades2Together"
    text = read(profile / "view-status.txt")
    s = status_lines(text)
    own, facing, inp = s.get("ownSeat") or {}, s.get("ownFacing") or {}, s.get("ownInput") or {}
    view_status = _trace.parse_status(text) if text else {}
    check, failures = _trace.own_check(view_status) if text else (None, ["no view-status"])
    counters = gate_counters(s)
    baseline_path = root / f"{guest}-baseline.json"
    since = None
    if baseline_path.exists():
        base = json.loads(baseline_path.read_text(encoding="utf-8-sig"))
        since = {k: counters.get(k, 0) - int(base.get(k, 0) or 0) for k in counters}
    aim = ((bots.get("aim") or {}).get("seats") or {}).get(str(seat)) or {}
    hits = (bots.get("seats") or {}).get(str(seat)) or {}
    dmg = s.get("dmgText") or {}
    return {
        "guest": guest, "seat": (s.get("connection") or {}).get("seat") or fields("x " + next(
            (l for l in text.splitlines() if l.startswith("connection=")), "")).get("seat"),
        "ownErr": {"median": num(own.get("errMedian")), "p95": num(own.get("errP95")), "max": num(own.get("errMax")),
                   "samples": int(own.get("samples", 0) or 0), "now": num(own.get("errNow")), "steady": own.get("steady")},
        "ownFacing": {"median": num(facing.get("angleMedian")), "p95": num(facing.get("angleP95")),
                      "max": num(facing.get("angleMax")), "samples": int(facing.get("samples", 0) or 0)},
        "aim": {"median": aim.get("median"), "p90": aim.get("p90"), "fired": aim.get("fired"),
                "localMedian": (aim.get("local") or {}).get("median"), "localN": (aim.get("local") or {}).get("n")},
        "latency": {"inputToLocal": lat(inp.get("localLatencyMs")), "inputToAuthority": lat(inp.get("authLatencyMs")),
                    "ack": lat(inp.get("ackLatencyMs"))},
        "viewCheckOwn": {"pass": bool(check and check.get("pass")), "failures": failures},
        "nameplates": labels(s, seat),
        "isolation": {"counters": counters, "sinceReset": since,
                      "viewLocalForeign": (s.get("viewLocal") or {}).get("foreign"),
                      "viewSendRefused": (s.get("viewSend") or {}).get("refused")},
        "damageNumbers": {"guestSeq": int(dmg.get("seq", 0) or 0), "guestOwn": int(dmg.get("own", 0) or 0),
                          "guestState": int(dmg.get("state", 0) or 0), "guestEvent": int(dmg.get("event", 0) or 0),
                          "guestErrors": int(dmg.get("errors", 0) or 0)},
        "combat": {"hits": hits.get("hits"), "damage": hits.get("damage"), "kills": hits.get("kills"), "presses": hits.get("presses")},
    }


def authority_text(root: Path) -> dict:
    line = read(root / "server" / "profile" / "Hades2Together" / "dual-hits-state.txt").strip()
    out = {}
    for item in (fields(line).get("textBy") or "none").split(","):
        key, _, n = item.partition("=")
        seat, _, result = key.partition(":")
        if seat.isdigit() and n.isdigit():
            out.setdefault(int(seat), {})[result] = int(n)
    return out


def rows_of(seats: dict, ready: dict, text_by: dict) -> list[list]:
    def g(seat, *path):
        v = seats[seat]
        for p in path:
            v = (v or {}).get(p) if isinstance(v, dict) else None
        return v
    rows = []
    spec = [
        ("seat (readback)", ("seat",)),
        ("own position error median", ("ownErr", "median")), ("own position error p95", ("ownErr", "p95")),
        ("own position error samples", ("ownErr", "samples")),
        ("own facing error median (deg)", ("ownFacing", "median")),
        ("aim angle median (deg)", ("aim", "median")), ("aim angle p90 (deg)", ("aim", "p90")), ("shots", ("aim", "fired")),
        ("local fire vs authority facing median (deg)", ("aim", "localMedian")),
        ("input -> local picture median (ms)", ("latency", "inputToLocal", "median")),
        ("input -> authority median (ms)", ("latency", "inputToAuthority", "median")),
        ("input -> authority p95 (ms)", ("latency", "inputToAuthority", "p95")),
        ("ack median (ms)", ("latency", "ack", "median")),
        ("view check own", ("viewCheckOwn", "pass")),
        ("nameplates on other hero", ("nameplates", "labelled")), ("own arrow", ("nameplates", "ownArrow")),
        ("gate rejected since reset", ("isolation", "sinceReset", "gateRejected")),
        ("gate persist since reset", ("isolation", "sinceReset", "gatePersist")),
        ("gate platform since reset", ("isolation", "sinceReset", "gatePlatform")),
        ("viewLocal foreign", ("isolation", "viewLocalForeign")),
        ("viewSend refused", ("isolation", "viewSendRefused")),
        ("guest damage numbers (seq)", ("damageNumbers", "guestSeq")), ("guest damage numbers own", ("damageNumbers", "guestOwn")),
        ("hits", ("combat", "hits")), ("damage", ("combat", "damage")), ("kills", ("combat", "kills")),
    ]
    for label, path in spec:
        rows.append([label, g(1, *path), g(2, *path)])
    rows.append(["server damage numbers shown", (text_by.get(1) or {}).get("shown"), (text_by.get(2) or {}).get("shown")])
    rows.append(["room barrier ready after start (s)", (ready.get("seats") or {}).get(1), (ready.get("seats") or {}).get(2)])
    return rows


def verdict(seats: dict) -> list[str]:
    failures = []
    for s, b in seats.items():
        err = b["ownErr"]["median"]
        if err is None or err > 1.0:
            failures.append(f"seat {s}: own position error median {err} > 1")
        aim = b["aim"]["median"]
        if aim is None or aim >= 15:
            failures.append(f"seat {s}: aim angle median {aim} >= 15")
        since = b["isolation"]["sinceReset"] or {}
        for key in ("gatePersist", "gatePlatform"):
            if since.get(key):
                failures.append(f"seat {s}: {key} {since[key]} since reset")
        if b["isolation"]["viewLocalForeign"] not in (None, "0"):
            failures.append(f"seat {s}: viewLocal foreign {b['isolation']['viewLocalForeign']}")
    return failures


def markdown(rows: list[list]) -> str:
    def cell(v):
        return "—" if v is None else (f"{v:.2f}" if isinstance(v, float) else str(v))
    out = ["| 指标 | 席 1（guest1） | 席 2（guest2） |", "| --- | --- | --- |"]
    out += [f"| {r[0]} | {cell(r[1])} | {cell(r[2])} |" for r in rows]
    return "\n".join(out) + "\n"


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", required=True, help="trio package root (trio.json)")
    parser.add_argument("--bots", help="bots state.json (default <store>/bots/state.json)")
    parser.add_argument("--out", help="also write the Markdown table here")
    args = parser.parse_args(argv)
    root = Path(args.root)
    store = root.parent
    bots_path = Path(args.bots) if args.bots else store / "bots" / "state.json"
    bots = json.loads(read(bots_path) or "{}")
    if isinstance(bots.get("state"), dict):  # a `bots status` reply wraps the state
        bots = bots["state"]
    seats = {s: seat_block(root, s, bots, store) for s in GUESTS}
    # The server rewrites status.txt on every poll: retry a read that lands mid-write.
    server_status = ""
    for _ in range(20):
        server_status = read(root / "server" / "profile" / "Hades2Together" / "status.txt")
        if "roomSync " in server_status:
            break
        time.sleep(0.05)
    ready = ready_times(server_status)
    rows = rows_of(seats, ready, authority_text(root))
    failures = verdict(seats)
    result = {"rows": rows, "seats": seats, "roomSync": ready, "bots": {"run": bots.get("run"), "reason": bots.get("reason"),
              "room": bots.get("room")}, "pass": not failures, "failures": failures}
    if args.out:
        Path(args.out).write_text(markdown(rows), encoding="utf-8")
        result["markdown"] = args.out
    print(json.dumps(result, indent=1, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
