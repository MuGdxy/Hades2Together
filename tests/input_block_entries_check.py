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
        for f in os.listdir(scripts):
            if f.endswith(".lua"):
                shutil.copyfile(os.path.join(scripts, f), os.path.join(tmp, f))
        with open(os.path.join(tmp, "EnemyData_H2TTest.lua"), "w", encoding="utf-8") as fh:
            fh.write('UnitSetData.H2TTest = { H2TTestBoss = { OnDeathFunctionName = "H2TTestKillPresentation" } }\n')
        with open(os.path.join(tmp, "PresentationBiomeZ.lua"), "w", encoding="utf-8") as fh:
            fh.write('function H2TTestKillPresentation( unit, args )\n\tAddInputBlock({ Name = "H2TTest" })\nend\n')
        code, out = run("--check", tmp)
        assert code == 1 and "MISSING in Part.ALL_ENTRIES: H2TTestKillPresentation" in out, out
        print("ok   a new blocking kill presentation fails the check")

        path = os.path.join(tmp, "PresentationBiomeF.lua")
        text = open(path, encoding="utf-8-sig").read()
        start = text.index("function HecateKillPresentation(")
        end = text.index("\nend\n", start)
        body = text[start:end]
        for prim in ("AddInputBlock", "ToggleCombatControl", "FreezePlayerUnit", "TogglePlayerMove", "AddControlBlock"):
            body = body.replace(prim + "(", "H2TNot" + prim + "(")
        body = body.replace("GenericBossKillPresentation(", "H2TNotGeneric(")
        open(path, "w", encoding="utf-8").write(text[:start] + body + text[end:])
        code, out = run("--check", tmp)
        assert code == 1 and "EXTRA in Part.ALL_ENTRIES (no longer generated): HecateKillPresentation" in out, out
        print("ok   a listed entry that no longer blocks input fails the check")


if __name__ == "__main__":
    main()
