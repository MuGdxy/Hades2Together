#!/usr/bin/env python3
"""D040 zero persistence readback (test tool): file hashes of the guest's
isolated profile (USERPROFILE = DevSave path) and the real Saved Games\\Hades II.

    isolation.py snapshot <out.json> <label> [--profile <dir>] [--saved <dir>]
    isolation.py compare <a.json> <b.json>

snapshot hashes every file (SHA-256, size, modification time) and lists
every directory below each root, subfolders such as Screenshots\\ included.
Inside the guest profile two subtrees are listed apart, not compared:
Hades2Together\\ (this plugin's own control and status files, written by the
test CLI and the view status) and appdata\\local\\{D3DSCache,NVIDIA} (GPU
driver shader caches). The real Saved Games\\Hades II is the known folder
Saved Games (SHGetKnownFolderPath, as the game resolves it), or --saved, or
the environment variable H2T_SAVED_GAMES_DIR (offline tests).
compare prints JSON with every added, removed or changed file and every added
or removed directory per root (added and changed files with size and time;
`screenshots` repeats the added files under Screenshots\\, the engine's
screenshot folder, shotiso) and exits 1 when anything differs.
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
    files, skipped, dirs = {}, {}, []

    def outside(rel):
        return any(rel.lower() == e or rel.lower().startswith(e + "/") for e in excluded)
    for dirpath, subdirs, names in os.walk(root):
        for sub in subdirs:
            rel = (Path(dirpath) / sub).relative_to(root).as_posix()
            if not outside(rel):
                dirs.append(rel)
        for name in names:
            full = Path(dirpath) / name
            rel = full.relative_to(root).as_posix()
            target = skipped if outside(rel) else files
            try:
                stat = full.stat()
                target[rel] = {"sha256": digest(full), "size": stat.st_size,
                               "mtime": time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(stat.st_mtime))}
            except OSError as error:
                target[rel] = {"error": str(error)}
    return files, skipped, sorted(dirs)


def real_saved(args) -> Path:
    if getattr(args, "saved", None):
        return Path(args.saved)
    if os.environ.get("H2T_SAVED_GAMES_DIR"):
        return Path(os.environ["H2T_SAVED_GAMES_DIR"])
    return saved_games()


def snapshot(args) -> int:
    roots = {}
    if args.profile:
        files, skipped, dirs = walk(Path(args.profile), EXCLUDED)
        roots["profile"] = {"path": str(Path(args.profile).resolve()), "files": files, "excluded": skipped, "dirs": dirs}
    saved = real_saved(args)
    files, _, dirs = walk(saved)
    roots["savedGames"] = {"path": str(saved), "exists": saved.is_dir(), "files": files, "dirs": dirs}
    out = {"label": args.label, "utc": time.time(), "roots": roots}
    Path(args.out).write_text(json.dumps(out, indent=1), encoding="utf-8")
    print(json.dumps({"out": args.out, "label": args.label,
                      **{k: len(v["files"]) for k, v in roots.items()}}))
    return 0


def content(entry: dict):
    return entry.get("sha256"), entry.get("size"), entry.get("error")


def compare(args) -> int:
    a = json.loads(Path(args.a).read_text(encoding="utf-8"))
    b = json.loads(Path(args.b).read_text(encoding="utf-8"))
    result, equal = {"from": a["label"], "to": b["label"], "roots": {}}, True
    for name in sorted(set(a["roots"]) | set(b["roots"])):
        fa = a["roots"].get(name, {}).get("files", {})
        fb = b["roots"].get(name, {}).get("files", {})
        ra, rb = a["roots"].get(name, {}), b["roots"].get(name, {})
        added = sorted(set(fb) - set(fa))
        removed = sorted(set(fa) - set(fb))
        # The content decides (mtime is listed, not compared; older snapshots have none).
        changed = sorted(k for k in set(fa) & set(fb) if content(fa[k]) != content(fb[k]))
        # Directories are compared when both snapshots list them.
        both = "dirs" in ra and "dirs" in rb
        dirs_added = sorted(set(rb.get("dirs", [])) - set(ra.get("dirs", []))) if both else []
        dirs_removed = sorted(set(ra.get("dirs", [])) - set(rb.get("dirs", []))) if both else []
        same = not (added or removed or changed or dirs_added or dirs_removed)
        equal = equal and same

        def detail(keys):
            return [{"file": k, "size": fb[k].get("size"), "mtime": fb[k].get("mtime")} for k in keys]
        result["roots"][name] = {"path": rb.get("path"), "files": len(fb), "equal": same,
                                 "added": detail(added), "removed": removed, "changed": detail(changed),
                                 "dirsAdded": dirs_added, "dirsRemoved": dirs_removed,
                                 "screenshots": [k for k in added if k.lower().startswith("screenshots/")]}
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
