"""The per-seat classification is complete and the copied retail code has not
drifted (D047 P4, docs/seat-context.md §11).

    python tests/seat_fields_check.py <Content/Scripts>

1. tools/research/seat_fields.py --check passes: every candidate field, file
   local and thread tag of the installed scripts is classified (per seat in
   src/hack/seat_fields.lua, world / pending in tools/research/seat_world.tsv),
   and every retail function H2T copies or depends on (Fields.RETAIL_BASIS)
   has the recorded source digest.
2. The check fails on an unclassified candidate: with the first world entry
   left out of a copy of seat_world.tsv it exits 1 and names that entry.
3. The drift check fails on a changed retail function: copies of the basis
   files with one line added to EndEncounterEffects give exit 1 and name that
   function; unchanged copies give exit 0.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOL = os.path.join(ROOT, "tools", "research", "seat_fields.py")
WORLD = os.path.join(ROOT, "tools", "research", "seat_world.tsv")
PRODUCT = os.path.join(ROOT, "src", "hack", "seat_fields.lua")


def run(*args):
    env = dict(os.environ, PYTHONIOENCODING="utf-8")
    done = subprocess.run([sys.executable, TOOL, *args], capture_output=True, text=True, encoding="utf-8", env=env)
    return done.returncode, done.stdout + done.stderr


def main():
    scripts = sys.argv[1]
    code, out = run("--check", scripts)
    print(out.strip())
    assert code == 0, "classification incomplete or retail drift"

    lines = open(WORLD, encoding="utf-8").read().split("\n")
    first = next(i for i, l in enumerate(lines) if l and not l.startswith("#"))
    kind, name = lines[first].split("\t")[:2]
    missing = name if kind == "field" else kind + ":" + name
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "world.tsv")
        open(path, "w", encoding="utf-8").write("\n".join(lines[:first] + lines[first + 1:]))
        code, out = run("--check", scripts, "--world", path)
    assert code == 1 and ("UNCLASSIFIED: " + missing) in out, out
    print(f"ok   an unclassified candidate fails the check ({missing})")

    files = sorted(set(re.findall(r'\{ "(\w+\.lua)", "[\w{]+", "\w+", "[^"]*" \}', open(PRODUCT, encoding="utf-8").read())))
    with tempfile.TemporaryDirectory() as tmp:
        for f in files:
            shutil.copyfile(os.path.join(scripts, f), os.path.join(tmp, f))
        code, out = run("--drift", tmp)
        assert code == 0 and "drift=0" in out, out
        path = os.path.join(tmp, "RoomLogic.lua")
        text = open(path, encoding="utf-8").read()
        text = re.sub(r"(?m)^(function EndEncounterEffects\(.*)$", r"\1\n\tlocal retailChanged = true", text, count=1)
        open(path, "w", encoding="utf-8").write(text)
        code, out = run("--drift", tmp)
    assert code == 1 and "DRIFT: RoomLogic.lua EndEncounterEffects" in out and "drift=1" in out, out
    print("ok   a changed retail function fails the drift check (RoomLogic.lua EndEncounterEffects)")

    # 4. The hero-init rule: a field retail assigns from a hero-trait accessor
    # (RunLogic.lua:489 NumRerolls) must be per seat; a product list without it fails.
    with tempfile.TemporaryDirectory() as tmp:
        product = os.path.join(tmp, "seat_fields.lua")
        text = open(PRODUCT, encoding="utf-8").read()
        text = re.sub(r'(?m)^  \{ "CurrentRun", "NumRerolls", .*\n', "", text, count=1)
        open(product, "w", encoding="utf-8").write(text)
        code, out = run("--check", scripts, "--product", product)
    assert code == 1 and "RULE hero-init: CurrentRun.NumRerolls" in out, out
    print("ok   a field from a hero-trait accessor that is not per seat fails the rule (CurrentRun.NumRerolls)")

    # 5. The cooldown-helper rule: SessionState fields accessed via helpers
    # (CheckCooldown -> SessionState.GlobalCooldowns) appear as candidates
    # and fail if unclassified.
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "world.tsv")
        filtered = [l for l in lines if not l.startswith("field\tSessionState.GlobalCooldowns\t")]
        open(path, "w", encoding="utf-8").write("\n".join(filtered))
        code, out = run("--check", scripts, "--world", path)
    assert code == 1 and "UNCLASSIFIED: SessionState.GlobalCooldowns" in out, out
    print("ok   a helper-accessed SessionState field that is not classified fails the check (SessionState.GlobalCooldowns)")


if __name__ == "__main__":
    main()
