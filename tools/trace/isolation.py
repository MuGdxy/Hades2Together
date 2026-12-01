#!/usr/bin/env python3
"""D040 zero persistence readback (test tool): file hashes of the guest's
isolated profile (USERPROFILE = DevSave path) and the real Saved Games\\Hades II.

    isolation.py snapshot <out.json> <label> [--profile <dir>] [--saved <dir>]
    isolation.py compare <a.json> <b.json>

snapshot hashes every file (SHA-256, size) below each root. Inside the guest
profile two subtrees are listed apart, not compared: Hades2Together\\ (this
plugin's own control and status files, written by the test CLI and the view
status) and appdata\\local\\{D3DSCache,NVIDIA} (GPU driver shader caches).
compare prints JSON with every added, removed or changed file per root and
exits 1 when a compared file differs.
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import os
import sys
import time
import uuid
from pathlib import Path

EXCLUDED = ("hades2together", "appdata/local/d3dscache", "appdata/local/nvidia")


def saved_games() -> Path:
    class GUID(ctypes.Structure):
        _fields_ = [("b", ctypes.c_byte * 16)]
    gid = GUID()
    ctypes.memmove(ctypes.byref(gid), uuid.UUID("4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4").bytes_le, 16)
    path = ctypes.c_wchar_p()
    ctypes.windll.shell32.SHGetKnownFolderPath(ctypes.byref(gid), 0, None, ctypes.byref(path))
    return Path(path.value) / "Hades II"


def digest(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def walk(root: Path, excluded=()):
    files, skipped = {}, {}
    for dirpath, _, names in os.walk(root):
        for name in names:
            full = Path(dirpath) / name
            rel = full.relative_to(root).as_posix()
            target = skipped if any(rel.lower().startswith(e + "/") for e in excluded) else files
            try:
                target[rel] = {"sha256": digest(full), "size": full.stat().st_size}
            except OSError as error:
                target[rel] = {"error": str(error)}
    return files, skipped


def snapshot(args) -> int:
    roots = {}
    if args.profile:
        files, skipped = walk(Path(args.profile), EXCLUDED)
        roots["profile"] = {"path": str(Path(args.profile).resolve()), "files": files, "excluded": skipped}
    saved = Path(args.saved) if args.saved else saved_games()
    files, _ = walk(saved)
    roots["savedGames"] = {"path": str(saved), "files": files}
    out = {"label": args.label, "utc": time.time(), "roots": roots}
    Path(args.out).write_text(json.dumps(out, indent=1), encoding="utf-8")
    print(json.dumps({"out": args.out, "label": args.label,
                      **{k: len(v["files"]) for k, v in roots.items()}}))
    return 0


def compare(args) -> int:
    a = json.loads(Path(args.a).read_text(encoding="utf-8"))
    b = json.loads(Path(args.b).read_text(encoding="utf-8"))
    result, equal = {"from": a["label"], "to": b["label"], "roots": {}}, True
    for name in sorted(set(a["roots"]) | set(b["roots"])):
        fa = a["roots"].get(name, {}).get("files", {})
        fb = b["roots"].get(name, {}).get("files", {})
        added = sorted(set(fb) - set(fa))
        removed = sorted(set(fa) - set(fb))
        changed = sorted(k for k in set(fa) & set(fb) if fa[k] != fb[k])
        same = not (added or removed or changed)
        equal = equal and same
        result["roots"][name] = {"files": len(fb), "equal": same, "added": added, "removed": removed, "changed": changed}
    result["equal"] = equal
    print(json.dumps(result, indent=1))
    return 0 if equal else 1


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    s = sub.add_parser("snapshot")
    s.add_argument("out")
    s.add_argument("label")
    s.add_argument("--profile")
    s.add_argument("--saved")
    c = sub.add_parser("compare")
    c.add_argument("a")
    c.add_argument("b")
    args = parser.parse_args(argv)
    return {"snapshot": snapshot, "compare": compare}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
