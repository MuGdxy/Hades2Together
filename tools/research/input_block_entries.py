"""Class C "all seats" entries of the per-seat input blocks (combat-risk R7/M5,
P7, src/hack/seat_block.lua Part.ALL_ENTRIES), generated from the retail
scripts, and the drift check against the product's list.

    python tools/research/input_block_entries.py [<Content/Scripts>]          print the generated list
    python tools/research/input_block_entries.py --check [<Content/Scripts>]  exit 1 when the product differs

Rule (the R7 sources of docs/research/combat-risk.md are the boss and
miniboss world presentations: kill presentations, stage/phase transitions):
  candidates  EnemyData_*.lua values of OnDeathFunctionName ending in
              KillPresentation, of TransitionFunction, and of FunctionName
              ending in StageTransition / StageTransitionEM;
  kept        the candidates whose retail body calls an input block primitive
              (AddInputBlock, FreezePlayerUnit, ToggleCombatControl,
              TogglePlayerMove, AddControlBlock), directly or through another
              kept candidate;
  flow        FLOW below (a guardian's intro, the last kill of an encounter,
              the room change, the map load): each must exist and block input.
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
PRODUCT = os.path.join(ROOT, "src", "hack", "seat_block.lua")
DEFAULT_SCRIPTS = r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts"
PRIMITIVE = re.compile(r"\b(AddInputBlock|FreezePlayerUnit|ToggleCombatControl|TogglePlayerMove|AddControlBlock)\s*\(")
FLOW = ["LeaveRoom", "LoadMap"]
VISUAL_FLOW_UNBOUND = ["BossIntro", "LastKillPresentation"]


def read(path):
    text = open(path, encoding="utf-8", errors="replace").read()
    return text[1:] if text.startswith("\ufeff") else text


def functions(scripts):
    """Every global function of the scripts: name -> (file, body)."""
    out = {}
    for file in sorted(os.listdir(scripts)):
        if not file.endswith(".lua"):
            continue
        lines = read(os.path.join(scripts, file)).split("\n")
        i = 0
        while i < len(lines):
            m = re.match(r"^function ([A-Za-z_][A-Za-z0-9_]*)\s*\(", lines[i])
            if m:
                end = next((j for j in range(i + 1, len(lines)) if lines[j].rstrip() == "end"), len(lines) - 1)
                body = "\n".join(l for l in lines[i:end + 1] if not l.lstrip().startswith("--"))
                out.setdefault(m.group(1), (file, body))
                i = end + 1
            else:
                i += 1
    return out


def candidates(scripts):
    names = set()
    for file in sorted(os.listdir(scripts)):
        if not (file.startswith("EnemyData_") and file.endswith(".lua")):
            continue
        text = read(os.path.join(scripts, file))
        names.update(n for n in re.findall(r'OnDeathFunctionName\s*=\s*"(\w+)"', text) if n.endswith("KillPresentation"))
        names.update(re.findall(r'TransitionFunction\s*=\s*"(\w+)"', text))
        names.update(n for n in re.findall(r'FunctionName\s*=\s*"(\w+)"', text) if re.search(r"StageTransition(EM)?$", n))
    return names


def generate(scripts):
    """(kept candidates, flow entries, problems)."""
    fns = functions(scripts)
    cands = sorted(n for n in candidates(scripts) if n in fns)
    kept = {n for n in cands if PRIMITIVE.search(fns[n][1])}
    changed = True
    while changed:
        changed = False
        for n in cands:
            if n not in kept and any(re.search(r"\b" + k + r"\s*\(", fns[n][1]) for k in kept):
                kept.add(n)
                changed = True
    problems = []
    for n in FLOW:
        if n not in fns:
            problems.append("FLOW entry missing from the scripts: " + n)
        elif not PRIMITIVE.search(fns[n][1]):
            problems.append("FLOW entry blocks no input: " + n)
    return sorted(kept), FLOW, problems


def product(path=PRODUCT):
    src = open(path, encoding="utf-8").read()
    m = re.search(r"Part\.GAMEPLAY_FLOW_ENTRIES = \{(.*?)\}", src, re.S)
    if not m:
        m = re.search(r"Part\.ALL_ENTRIES = \{(.*?)\n\}", src, re.S)
    assert m is not None, "Part.GAMEPLAY_FLOW_ENTRIES / Part.ALL_ENTRIES not found in seat_block.lua"
    block = "\n".join(l for l in m.group(1).split("\n") if not l.strip().startswith("--"))
    return re.findall(r'"(\w+)"', block)


def check(scripts, product_path=PRODUCT):
    kept, flow, problems = generate(scripts)
    want = set(flow)
    forbidden_visuals = (set(kept) | set(VISUAL_FLOW_UNBOUND)) - want
    have = set(product(product_path))
    print(f"visuals_unbound={len(forbidden_visuals)} flow={len(flow)} product={len(have)}")
    for n in sorted(want - have):
        print("MISSING gameplay flow entry in Part.ALL_ENTRIES: " + n)
    for n in sorted(have & forbidden_visuals):
        print("FORBIDDEN visual presentation in Part.ALL_ENTRIES (D137 V-05): " + n)
    for n in sorted(have - want - forbidden_visuals):
        print("EXTRA in Part.ALL_ENTRIES: " + n)
    for p in problems:
        print("PROBLEM: " + p)
    bad = bool((want - have) or (have - want) or (have & forbidden_visuals) or problems)
    print("drift=" + ("1" if bad else "0"))
    return 1 if bad else 0


def main(argv):
    args = list(argv)
    mode = "print"
    scripts = DEFAULT_SCRIPTS
    product_path = PRODUCT
    while args:
        a = args.pop(0)
        if a == "--check":
            mode = "check"
        elif a == "--product":
            product_path = args.pop(0)
        else:
            scripts = a
    if mode == "check":
        return check(scripts, product_path)
    kept, flow, problems = generate(scripts)
    fns = functions(scripts)
    for n in kept:
        print(f"generated\t{n}\t{fns[n][0]}")
    for n in flow:
        print(f"flow\t{n}\t{fns.get(n, ('missing',))[0]}")
    for p in problems:
        print("PROBLEM: " + p)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
