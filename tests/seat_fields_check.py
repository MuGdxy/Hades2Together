"""The per-seat classification is complete (D047 P4, docs/seat-context.md §11).

    python tests/seat_fields_check.py <Content/Scripts>

1. tools/research/seat_fields.py --check passes: every candidate field, file
   local and thread tag of the installed scripts is classified (per seat in
   src/hack/seat_fields.lua, world / pending in tools/research/seat_world.tsv).
2. The check fails on an unclassified candidate: with the first world entry
   left out of a copy of seat_world.tsv it exits 1 and names that entry.
"""
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOL = os.path.join(ROOT, "tools", "research", "seat_fields.py")
WORLD = os.path.join(ROOT, "tools", "research", "seat_world.tsv")


def run(scripts, *extra):
    done = subprocess.run([sys.executable, TOOL, "--check", scripts, *extra], capture_output=True, text=True,
                          encoding="utf-8")
    return done.returncode, done.stdout + done.stderr


def main():
    scripts = sys.argv[1]
    code, out = run(scripts)
    print(out.strip())
    assert code == 0, "classification incomplete"
    lines = open(WORLD, encoding="utf-8").read().split("\n")
    first = next(i for i, l in enumerate(lines) if l and not l.startswith("#"))
    kind, name = lines[first].split("\t")[:2]
    missing = name if kind == "field" else kind + ":" + name
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "world.tsv")
        open(path, "w", encoding="utf-8").write("\n".join(lines[:first] + lines[first + 1:]))
        code, out = run(scripts, "--world", path)
    assert code == 1 and ("UNCLASSIFIED: " + missing) in out, out
    print(f"ok   an unclassified candidate fails the check ({missing})")


if __name__ == "__main__":
    main()
