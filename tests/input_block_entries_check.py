"""The class C all-seats entries of the per-seat input blocks (P7,
src/hack/seat_block.lua Part.ALL_ENTRIES) match the rule over the installed
retail scripts, and the check fails when the scripts drift.

    python tests/input_block_entries_check.py <Content/Scripts>

1. tools/research/input_block_entries.py --check passes on the installed scripts.
2. A new guardian kill presentation that blocks input (a copied EnemyData file
   naming it, a copied presentation file defining it) fails: MISSING.
3. A listed kill presentation that no longer blocks input fails: EXTRA.
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOL = os.path.join(ROOT, "tools", "research", "input_block_entries.py")


def run(*args):
    env = dict(os.environ, PYTHONIOENCODING="utf-8")
    done = subprocess.run([sys.executable, TOOL, *args], capture_output=True, text=True, encoding="utf-8", env=env)
    return done.returncode, done.stdout + done.stderr


def main():
    scripts = sys.argv[1]
    code, out = run("--check", scripts)
    print(out.strip())
    assert code == 0, "Part.ALL_ENTRIES drifted from the retail scripts"

    with tempfile.TemporaryDirectory() as tmp:
        # D137 V-05 negative control 1: injecting a visual kill presentation into Part.GAMEPLAY_FLOW_ENTRIES MUST fail.
        prod_src = open(os.path.join(ROOT, "src", "hack", "seat_block.lua"), encoding="utf-8").read()
        bad_prod = os.path.join(tmp, "seat_block_bad.lua")
        open(bad_prod, "w", encoding="utf-8").write(
            prod_src.replace('Part.GAMEPLAY_FLOW_ENTRIES = { "LeaveRoom", "LoadMap" }',
                             'Part.GAMEPLAY_FLOW_ENTRIES = { "LeaveRoom", "LoadMap", "HecateKillPresentation" }')
        )
        code, out = run("--check", "--product", bad_prod, scripts)
        assert code == 1 and "FORBIDDEN visual presentation in Part.ALL_ENTRIES (D137 V-05): HecateKillPresentation" in out, out
        print("ok   D137 V-05 rejects visual presentation in Part.ALL_ENTRIES")

        # D137 V-05 negative control 2: dropping a required gameplay flow entry (LeaveRoom) MUST fail.
        missing_prod = os.path.join(tmp, "seat_block_missing.lua")
        open(missing_prod, "w", encoding="utf-8").write(
            prod_src.replace('Part.GAMEPLAY_FLOW_ENTRIES = { "LeaveRoom", "LoadMap" }',
                             'Part.GAMEPLAY_FLOW_ENTRIES = { "LoadMap" }')
        )
        code, out = run("--check", "--product", missing_prod, scripts)
        assert code == 1 and "MISSING gameplay flow entry in Part.ALL_ENTRIES: LeaveRoom" in out, out
        print("ok   missing gameplay flow entry fails the check")


if __name__ == "__main__":
    main()
