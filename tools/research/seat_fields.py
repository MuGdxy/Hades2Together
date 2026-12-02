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
         with at least 4 code uses, at least 30% of them inside functions
         whose own hero references are mostly class A (hero_refs.py's
         classifier: the function handles one particular hero)
  local  a file-level `local` (not a function) that some function assigns
  tag    a thread tag (the scheduler's thread name) with at least 2 uses, at
         least 70% of them in class-A functions (scan_tags)

Writes, next to this file unless --out is given:
  seat_fields.tsv   one row per candidate: field, uses, A uses, writes,
                    write sites and read sites (file:line:function)

    python tools/research/seat_fields.py --check [<Content/Scripts>]

checks that every candidate is classified: per seat in the product
(src/hack/seat_fields.lua: Fields.LIST, Fields.TAGS) or world / pending in
seat_world.tsv. Exit 1 on an unclassified candidate (a new retail script or
field), listed as UNCLASSIFIED; and that every retail function H2T copies
or depends on (Fields.RETAIL_BASIS) still has the recorded source digest,
listed as DRIFT otherwise (`--drift <scripts>` runs only that part).
tests/all.py runs it (local tier).
docs/seat-context.md §11 explains the classes.
"""
import collections
import hashlib
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hero_refs  # noqa: E402

TABLES = r"(MapState|SessionMapState|SessionState|CurrentRun\.CurrentRoom\.(?:Challenge)?Encounter|CurrentRun\.CurrentRoom|CurrentRun)"
FIELD = re.compile(r"(?<![\w.])" + TABLES + r"\.(\w+)((?:\s*\[[^\]]*\]|\.\w+)*)\s*(=(?!=))?")
INSERT = re.compile(r"(?:table\.insert|IncrementTableValue|DecrementTableValue|AddTableKeysCheckDupes|RemoveValue"
                    r"|RemoveValueAndCollapse|table\.remove)\s*\(\s*" + TABLES + r"\.(\w+)")
SESSION_HELPERS = {
    "CheckCooldown": ("SessionState.GlobalCooldowns", True),
    "CheckCooldownNoTrigger": ("SessionState.GlobalCooldowns", False),
    "TriggerCooldown": ("SessionState.GlobalCooldowns", True),
    "ResetCooldown": ("SessionState.GlobalCooldowns", True),
    "CheckCountInWindow": ("SessionState.GlobalCounts", True),
}
SESSION_HELPER_CALL = re.compile(r"(?<![\w.:])(" + "|".join(SESSION_HELPERS) + r")\s*\(")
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
            for hit in SESSION_HELPER_CALL.finditer(code):
                key, writes = SESSION_HELPERS[hit.group(1)]
                u = uses[key]
                u["n"] += 1
                if fclass.get((f, fn)) == "A":
                    u["A"] += 1
                site = f"{f}:{n}:{fn}"
                (u["w"] if writes else u["r"]).append(site)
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


TAG_CALL = re.compile(r"(?<![\w.:])(wait|waitUnmodified|SetThreadWait|HasThread|killTaggedThreads|hurryUpWaitingThreads"
                      r"|SetElapsedTimeMultiplier)\s*\(([^\n]*)")
LOCAL_LITERAL = re.compile(r"^\s*local\s+(\w+)\s*=\s*\"(\w+)\"\s*$")
DATA_THREAD = re.compile(r"(?<![\w])ThreadName\s*=\s*\"(\w+)\"")


def split_args(text):
    """Top-level comma-separated arguments of a call's argument text."""
    out, depth, cur = [], 0, ""
    for ch in text:
        if ch in "({[":
            depth += 1
        elif ch in ")}]":
            if depth == 0:
                out.append(cur)
                return [a.strip() for a in out]
            depth -= 1
        elif ch == "," and depth == 0:
            out.append(cur)
            cur = ""
            continue
        cur += ch
    out.append(cur)
    return [a.strip() for a in out]


def scan_tags(scripts, fclass):
    """Thread tags (the scheduler's thread names): string tags of wait /
    waitUnmodified (2nd argument), SetElapsedTimeMultiplier (2nd) and
    SetThreadWait / HasThread / killTaggedThreads / hurryUpWaitingThreads
    (1st), a local assigned a literal in the same function resolved to it,
    plus weapon data `ThreadName = "..."` (WeaponData*.lua, used by the
    weapon's own functions)."""
    uses = collections.defaultdict(lambda: {"n": 0, "A": 0, "sites": []})
    for f in lua_files(scripts):
        fn, local = "<top>", {}
        for n, line in enumerate(open(os.path.join(scripts, f), encoding="utf-8", errors="replace"), 1):
            m = FUNC.match(line)
            if m:
                fn, local = next(g for g in m.groups() if g), {}
            code = line.split("--", 1)[0]
            lm = LOCAL_LITERAL.match(code)
            if lm:
                local[lm.group(1)] = lm.group(2)
            for call in TAG_CALL.finditer(code):
                name, args = call.group(1), split_args(call.group(2))
                index = 1 if name in ("wait", "waitUnmodified", "SetElapsedTimeMultiplier") else 0
                if len(args) <= index:
                    continue
                arg = args[index]
                lit = re.fullmatch(r'"(\w+)"', arg)
                tag = lit.group(1) if lit else local.get(arg)
                if not tag:
                    continue
                u = uses[tag]
                u["n"] += 1
                if fclass.get((f, fn)) == "A":
                    u["A"] += 1
                u["sites"].append(f"{f}:{n}:{fn}:{name}")
        if f.startswith("WeaponData"):
            for n, line in enumerate(open(os.path.join(scripts, f), encoding="utf-8", errors="replace"), 1):
                for dm in DATA_THREAD.finditer(line.split("--", 1)[0]):
                    if re.search(r"(AI|Spawner|DumbFire)ThreadName\s*=", line):
                        continue
                    u = uses[dm.group(1)]
                    u["n"] += 1
                    u["A"] += 1
                    u["sites"].append(f"{f}:{n}:data:ThreadName")
    return uses


def candidates(scripts):
    rows, digest = hero_refs.scan(scripts)
    fclass = function_classes(rows)
    uses = scan_world(scripts, fclass)
    fields = [(k, u) for k, u in uses.items() if u["n"] >= 4 and u["A"] >= 0.3 * u["n"]]
    fields.sort(key=lambda ku: (ku[0].split(".")[0], -ku[1]["n"], ku[0]))
    tags = [(k, u) for k, u in scan_tags(scripts, fclass).items()
            if (u["n"] >= 2 or any(":data:" in site for site in u["sites"])) and u["A"] >= 0.7 * u["n"]]
    tags.sort(key=lambda ku: (-ku[1]["n"], ku[0]))
    return fields, scan_locals(scripts), tags, digest


# ------------------------------------------------------------ classification

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
PRODUCT = os.path.join(ROOT, "src", "hack", "seat_fields.lua")
WORLD = os.path.join(HERE, "seat_world.tsv")
CONTAINER = {"CurrentRoom": "CurrentRun.CurrentRoom", "Encounter": "CurrentRun.CurrentRoom.Encounter",
             "ChallengeEncounter": "CurrentRun.CurrentRoom.ChallengeEncounter"}


def classified(world_path=None):
    """Per seat: the product lists (Fields.LIST containers/keys, Fields.TAGS);
    world / pending: seat_world.tsv (kind, name, class, reason)."""
    src = open(PRODUCT, encoding="utf-8").read()
    seat = set()
    for container, key in re.findall(r'\{ "(\w+)", "(\w+)", [^,]+, "[\w.]+:\d+"', src):
        if container == "local":
            seat.add("local:" + key)
        else:
            seat.add(CONTAINER.get(container, container) + "." + key)
    block = re.search(r"Fields\.TAGS = \{(.*?)\n\}", src, re.S)
    for tag in re.findall(r'"(\w+)"', block.group(1) if block else ""):
        seat.add("tag:" + tag)
    world = {}
    for line in open(world_path or WORLD, encoding="utf-8"):
        if line.startswith("#") or not line.strip():
            continue
        kind, name, cls, reason = line.rstrip("\n").split("\t", 3)
        world[(name if kind == "field" else kind + ":" + name)] = (cls, reason)
    return seat, world


def retail_digest(scripts, file, name):
    """sha256 (first 16 hex) of a retail function's source: `function <name>(`
    to the first column-0 `end`, or a block `<name>` (e.g. `OnUsed{`) to the
    first column-0 `}`; trailing blanks stripped. None when absent."""
    path = os.path.join(scripts, file)
    if not os.path.exists(path):
        return None
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    if name.endswith("{"):
        start = next((i for i, l in enumerate(lines) if l.startswith(name)), None)
        close = "}"
    else:
        start = next((i for i, l in enumerate(lines) if re.match(r"^function " + re.escape(name) + r"\s*\(", l)), None)
        close = "end"
    if start is None:
        return None
    end = next((i for i in range(start + 1, len(lines)) if lines[i].rstrip() == close), None)
    if end is None:
        return None
    text = "\n".join(l.rstrip() for l in lines[start:end + 1])
    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]


def basis():
    """Fields.RETAIL_BASIS: (file, function, recorded digest, H2T code)."""
    src = open(PRODUCT, encoding="utf-8").read()
    block = re.search(r"Fields\.RETAIL_BASIS = \{(.*?)\n\}", src, re.S).group(1)
    return re.findall(r'\{ "([\w.]+)", "([\w{]+)", "(\w+)", "([^"]*)" \}', block)


def drift(scripts):
    """Every Fields.RETAIL_BASIS entry against the installed scripts: the list
    of (file, function, recorded, now, H2T code) that differ."""
    out = []
    for file, name, recorded, user in basis():
        now = retail_digest(scripts, file, name)
        if now != recorded:
            out.append((file, name, recorded, now or "missing", user))
    return out


def check(scripts, world_path=None):
    """Every candidate the scan finds must be classified (per seat in the
    product, or world / pending in seat_world.tsv). New retail scripts or
    fields show up here as unclassified."""
    fields, locs, tags, digest = candidates(scripts)
    seat, world = classified(world_path)
    names = [k for k, _ in fields] + ["local:" + d.split(":local ")[1].split(" =")[0] for d, _, _ in locs] + \
        ["tag:" + k for k, _ in tags]
    unclassified = [n for n in names if n not in seat and n not in world]
    both = [n for n in names if n in seat and n in world]
    found = set(names)
    by_hand = sorted(n for n in seat | set(world) if n not in found)
    print(f"candidates={len(names)} fields={len(fields)} locals={len(locs)} tags={len(tags)} digest={digest[:16]}")
    print(f"perSeat={len(seat)} worldOrPending={len(world)} notCandidates(kept by hand)={len(by_hand)}")
    for n in by_hand:
        print("  by hand: " + n)
    for n in both:
        print("CONFLICT (per seat and world): " + n)
    for n in unclassified:
        print("UNCLASSIFIED: " + n)
    hero_init = hero_init_fields(scripts)
    broken = [(n, site) for n, site in hero_init if n not in seat]
    print(f"hero-init rule: {len(hero_init)} fields assigned from a hero-trait accessor, {len(broken)} not per seat")
    for n, site in broken:
        print(f"RULE hero-init: {n} ({site}) is retail's value of the hero's traits and must be per seat")
    drifted = drift(scripts)
    print(f"retail basis={len(basis())} drift={len(drifted)}")
    for file, name, recorded, now, user in drifted:
        print(f"DRIFT: {file} {name} recorded {recorded} now {now}: compare with {user}")
    return 1 if unclassified or both or broken or drifted else 0


HERO_ACCESSORS = ("GetTotalHeroTraitValue", "GetHeroTraitValues", "GetHeroTrait", "HasHeroTraitValue", "HeroHasTrait")
ASSIGN = re.compile(r"(?<![\w.])(CurrentRun\.CurrentRoom|CurrentRun|MapState|SessionMapState|SessionState)\.(\w+)\s*=(?!=)(.*)")


def hero_init_fields(scripts):
    """Rule (lead, P4 rework): a world-table field that retail assigns, in one
    statement, from a hero-trait accessor (CurrentRun.NumRerolls =
    GetTotalHeroTraitValue("RerollCount")) holds a value of one hero and is
    per seat whatever its use counts. [(field, first site)], sorted."""
    found = {}
    for f in lua_files(scripts):
        for n, line in enumerate(open(os.path.join(scripts, f), encoding="utf-8", errors="replace"), 1):
            m = ASSIGN.search(line.split("--", 1)[0])
            if not m or not re.search(r"\b(" + "|".join(HERO_ACCESSORS) + r")\s*\(", m.group(3)):
                continue
            name = m.group(1) + "." + m.group(2)
            found.setdefault(name, f"{f}:{n}")
    return sorted(found.items())


def main(argv):
    scripts = hero_refs.DEFAULT_SCRIPTS
    out = HERE
    args = list(argv)
    mode, world_path = "write", None
    while args:
        a = args.pop(0)
        if a == "--out":
            out = args.pop(0)
        elif a == "--check":
            mode = "check"
        elif a == "--world":
            world_path = args.pop(0)
        elif a == "--product":
            # a copy of src/hack/seat_fields.lua to check against (tests)
            global PRODUCT
            PRODUCT = args.pop(0)
        elif a == "--drift":
            mode = "drift"
        else:
            scripts = a
    if mode == "check":
        sys.exit(check(scripts, world_path))
    if mode == "drift":
        drifted = drift(scripts)
        for file, name, recorded, now, user in drifted:
            print(f"DRIFT: {file} {name} recorded {recorded} now {now}: compare with {user}")
        print(f"drift={len(drifted)}")
        sys.exit(1 if drifted else 0)
    fields, locs, tags, digest = candidates(scripts)
    with open(os.path.join(out, "seat_fields.tsv"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write(f"# scripts digest {digest}\n")
        fh.write("kind\tfield\tuses\tA\twrites\twrite_sites\tread_sites\n")
        for k, u in fields:
            fh.write(f"world\t{k}\t{u['n']}\t{u['A']}\t{len(u['w'])}\t{' '.join(u['w'])}\t{' '.join(u['r'])}\n")
        for decl, w, r in locs:
            fh.write(f"local\t{decl}\t{len(w) + len(r)}\t-\t{len(w)}\t{' '.join(w)}\t{' '.join(r)}\n")
        for k, u in tags:
            fh.write(f"tag\t{k}\t{u['n']}\t{u['A']}\t-\t{' '.join(u['sites'])}\t\n")
    print(f"world={len(fields)} locals={len(locs)} tags={len(tags)} digest={digest[:16]}")


if __name__ == "__main__":
    main(sys.argv[1:])
