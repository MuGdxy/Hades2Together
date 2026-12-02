"""Candidates for per-seat world state (D047 P4), with their read/write sites.

Usage:
    python tools/research/seat_fields.py [<Content/Scripts>] [--out <dir>]

Retail keeps part of "the hero's" state outside CurrentRun.Hero: in fields of
the world tables (MapState, SessionMapState, SessionState, CurrentRun) and in
file-level locals. Switching CurrentRun.Hero per task (the seat context) does
not switch those, so two seats would share them.

Candidates:
  world  a field of MapState / SessionMapState / SessionState / CurrentRun /
         CurrentRun.CurrentRoom / its Encounter or ChallengeEncounter
         with at least 4 code uses, at least 70% of them inside functions
         whose own hero references are mostly class A (hero_refs.py's
         classifier: the function handles one particular hero)
  local  a file-level `local` (not a function) that some function assigns

Writes, next to this file unless --out is given:
  seat_fields.tsv   one row per candidate: field, uses, A uses, writes,
                    write sites and read sites (file:line:function)
The hand classification (seat / world / pending, with reasons) is in
docs/seat-context.md §11; the per-seat list the product swaps is
src/hack/seat_fields.lua.
"""
import collections
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hero_refs  # noqa: E402

TABLES = r"(MapState|SessionMapState|SessionState|CurrentRun\.CurrentRoom\.(?:Challenge)?Encounter|CurrentRun\.CurrentRoom|CurrentRun)"
FIELD = re.compile(r"(?<![\w.])" + TABLES + r"\.(\w+)((?:\s*\[[^\]]*\]|\.\w+)*)\s*(=(?!=))?")
INSERT = re.compile(r"(?:table\.insert|IncrementTableValue|DecrementTableValue|AddTableKeysCheckDupes|RemoveValue"
                    r"|RemoveValueAndCollapse|table\.remove)\s*\(\s*" + TABLES + r"\.(\w+)")
LOCAL = re.compile(r"^local\s+(\w+)\s*=\s*(?!function)(.*)$")
FUNC = hero_refs.FUNC


def function_classes(rows):
    tally = collections.defaultdict(collections.Counter)
    for r in rows:
        if r["form"] in ("run", "helper"):
            tally[(r["file"], r["func"])][r["class"]] += 1
    return {k: c.most_common(1)[0][0] for k, c in tally.items()}


def lua_files(scripts):
    for f in sorted(os.listdir(scripts)):
        if f.endswith(".lua") and not hero_refs.DEV_FILE.match(f):
            yield f


def scan_world(scripts, fclass):
    uses = collections.defaultdict(lambda: {"n": 0, "A": 0, "w": [], "r": []})
    for f in lua_files(scripts):
        fn = "<top>"
        for n, line in enumerate(open(os.path.join(scripts, f), encoding="utf-8", errors="replace"), 1):
            m = FUNC.match(line)
            if m:
                fn = next(g for g in m.groups() if g)
            code = line.split("--", 1)[0]
            if not code.strip():
                continue
            inserted = {(a, b) for a, b in INSERT.findall(code)}
            for hit in FIELD.finditer(code):
                table, name = hit.group(1), hit.group(2)
                if table == "CurrentRun" and name in ("Hero", "CurrentRoom"):
                    continue
                if table == "CurrentRun.CurrentRoom" and name in ("Encounter", "ChallengeEncounter"):
                    continue
                key = table + "." + name
                u = uses[key]
                u["n"] += 1
                if fclass.get((f, fn)) == "A":
                    u["A"] += 1
                site = f"{f}:{n}:{fn}"
                (u["w"] if hit.group(4) or (table, name) in inserted else u["r"]).append(site)
    return uses


def scan_locals(scripts):
    """File-level locals that a function assigns."""
    found = []
    for f in lua_files(scripts):
        lines = open(os.path.join(scripts, f), encoding="utf-8", errors="replace").read().split("\n")
        names = {}
        for n, line in enumerate(lines, 1):
            m = LOCAL.match(line)
            if m:
                names[m.group(1)] = (n, m.group(2).strip()[:40])
        for name, (decl, init) in names.items():
            write = re.compile(r"(?<![\w.:])" + re.escape(name) + r"(\s*\[[^\]]*\])*\s*=(?!=)")
            read = re.compile(r"(?<![\w.:\"])" + re.escape(name) + r"\b")
            fn, w, r = "<top>", [], []
            for n, line in enumerate(lines, 1):
                m = FUNC.match(line)
                if m:
                    fn = next(g for g in m.groups() if g)
                if n == decl:
                    continue
                code = line.split("--", 1)[0]
                if fn != "<top>" and write.search(code):
                    w.append(f"{f}:{n}:{fn}")
                elif read.search(code):
                    r.append(f"{f}:{n}:{fn}")
            if w:
                found.append((f"{f}:{decl}:local {name} = {init}", w, r))
    return found


def main(argv):
    scripts = hero_refs.DEFAULT_SCRIPTS
    out = os.path.dirname(os.path.abspath(__file__))
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == "--out":
            out = args.pop(0)
        else:
            scripts = a
    rows, digest = hero_refs.scan(scripts)
    fclass = function_classes(rows)
    uses = scan_world(scripts, fclass)
    cand = [(k, u) for k, u in uses.items() if u["n"] >= 4 and u["A"] >= 0.7 * u["n"]]
    cand.sort(key=lambda ku: (ku[0].split(".")[0], -ku[1]["n"], ku[0]))
    locs = scan_locals(scripts)
    with open(os.path.join(out, "seat_fields.tsv"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write(f"# scripts digest {digest}\n")
        fh.write("kind\tfield\tuses\tA\twrites\twrite_sites\tread_sites\n")
        for k, u in cand:
            fh.write(f"world\t{k}\t{u['n']}\t{u['A']}\t{len(u['w'])}\t{' '.join(u['w'])}\t{' '.join(u['r'])}\n")
        for decl, w, r in locs:
            fh.write(f"local\t{decl}\t{len(w) + len(r)}\t-\t{len(w)}\t{' '.join(w)}\t{' '.join(r)}\n")
    print(f"world={len(cand)} locals={len(locs)} digest={digest[:16]}")


if __name__ == "__main__":
    main(sys.argv[1:])
