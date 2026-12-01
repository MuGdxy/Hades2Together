"""Inventory of the retail scripts' single-hero references (seatctx research).

Usage:
    python tools/research/hero_refs.py [<Content/Scripts>] [--out <dir>]

Scans every *.lua under the installed Hades II Content/Scripts (default: the
Steam install) and writes, next to this file unless --out is given:

  hero_refs.tsv          one row per reference
  hero_refs_summary.md   counts per class and form, identity tests, top files
                         and functions per class, the scripts' digest

Forms (what counts as "the hero"):
  run       `CurrentRun.Hero` in code (the 4870 the brief counts)
  path      `"CurrentRun", "Hero"` in a data requirement Path (read through
            IsGameStateEligible with whatever CurrentRun.Hero is at the time)
  helper    a call of a stock helper that reads CurrentRun.Hero without taking
            a unit (HeroHasTrait, GetTotalHeroTraitValue, ManaDelta,
            SetPlayerInvulnerable, ...; HELPERS below)
  global    a name that holds one hero's state outside the hero table
            (recentHeroDamage is a file-local of CombatLogic.lua, shared by
            every hero; GLOBALS below)

Classes (docs/research/seat-context.md):
  A  subject    code handles one particular hero: its hit, shot, traits, HP,
                mana, effects. Must hold for every seat. Sub `fx` = the
                feedback (sound, flash, animation) of such an event.
  B  selection  code picks a hero from the world: enemy target, nearest hero,
                camera, who interacts / picks up. Needs a multi-seat rule.
  C  global     run- or world-level state that borrows the hero table:
                save patching, run start/end, story staging, progress.
  D  view       HUD, menus, screens, text: only the local window's own seat.
  X  dev        Debug.lua / Test*.lua, and commented-out lines (not behaviour).

The classifier is rule-based (file role, enclosing function name, line
pattern; first matching rule wins) and each row names the rule that decided
it. hero_refs_audit.tsv is a hand-checked sample (`--audit 100 --seed 99`
writes the unchecked sample hero_refs_sample.tsv): 92/100 correct; most
errors are per-hero rules in RoomLogic/EncounterLogic counted as C.
"""
import collections
import hashlib
import os
import random
import re
import sys

DEFAULT_SCRIPTS = r"C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Scripts"

# Stock helpers that read CurrentRun.Hero and take no unit (TraitLogic.lua,
# ManaLogic.lua, CombatLogic.lua, HealthLogic.lua). A call is an implicit
# reference to "the hero".
HELPERS = [
    "HeroHasTrait", "GetTotalHeroTraitValue", "GetHeroTrait", "GetHeroTraitValues", "HasHeroTraitValue",
    "UseHeroTraitsWithValue", "AddTraitToHero", "AddTraitToHeroSource", "HeroSlotFilled", "GetHeroMaxAvailableMana",
    "GetHeroMaxAvailableHealth", "ManaDelta", "SetPlayerInvulnerable", "SetPlayerVulnerable", "IsPlayerInterruptible",
    "OnlySourceOfInvulnerability", "AddInputBlock", "RemoveInputBlock", "IsInputAllowed", "GetEquippedWeaponValue",
    "IsExWeapon", "GetManaCost",
]

# Globals that keep one hero's state outside CurrentRun.Hero.
GLOBALS = ["recentHeroDamage", "LastHeroDamage", "LastHeroHealth", "StoredHeroLocation", "StoredHeroAngle"]

DEV_FILE = re.compile(r"^(Debug|Test|DebugData)")
PRESENTATION_FILE = re.compile(r"Presentation")
# Presentation files whose functions are mostly the feedback of one hero's
# combat event; the other presentation files stage the world's story.
PRESENT_SUBJECT_FILE = re.compile(r"^(Combat|Weapon|Spell|Mana|Effect|Powers|Event)Presentation")
VIEW_FILE = re.compile(r"^(HUD|UI|TraitTray|Codex|BoonInfo|Mailbox|MusicPlayer|Badge|GameStats|Credits|Localization)"
                       r"|Screen|CardScreen|TalentScreen|SpellScreen")
GLOBAL_FILE = re.compile(r"^(Patch|Run|Room|Encounter|DeathLoop|Event|Narrative|Requirements|MetaUpgrade|Store|Shrine"
                         r"|Audio|Resource|Garden|Cosmetics|Costume|Ghost|Bounty|BiomeState|StoryReset|Trade|Gift"
                         r"|Familiar|Harvest|Market|SurfaceShop|WeaponShop|Achievement|Quest|GhostAdmin|NPCData|DreamRun)")
SELECT_FILE = re.compile(r"^EnemyAILogic")
SUBJECT_FILE = re.compile(r"^(Combat|Powers|Trait|Weapon|Spell|Effect|Mana|Health|Ammo|Keepsake|Upgrade|WeaponUpgrade"
                          r"|SellTrait|UpgradeChoice|Reward|Interact|Loot)")

FN_VIEW = re.compile(r"(UI$|UI[A-Z_]|HUD|Screen|Menu|Button|Tooltip|Tray|Codex|Display|ShowHealth|UpdateHealth"
                     r"|Indicator|Icon|TraitText|SetTraitTextData|FormatExtractedValue|Format[A-Z]|Hint|Subtitle)")
FN_SELECT = re.compile(r"(Target|Aggro|Closest|Nearest|Camera|^Use[A-Z]|OnUsed|Pickup|Interact(?!.*Presentation)|Grab"
                       r"|Teleport.*Hero|Spawn.*AtHero|DropToward)")
FN_GLOBAL = re.compile(r"(Patch|^StartNewRun|^EndRun|Save|Load(?!out)|Story|Cutscene|Flashback|Credits|Ending|Hub[A-Z]"
                       r"|Taverna|BathHouse|FishingPier|Fishing|Garden|Bedroom|Rescue|Chamber|Entrance|Exit|LeaveRoom"
                       r"|Intro|Outro|Portal|Door|PhaseTransition|BossFight|Relationship|Gift|Quest|Bounty|Shrine|Dream"
                       r"|Narrative|TextLines|Emote|CharacterAnim|Familiar|Pet0|Hug|Salute|Taverna|PostCredits"
                       r"|TimePasses|Ambient|Conversation|Dialogue|NPC|Mirror)")
FN_SUBJECT = re.compile(r"(Damage|Hit|Weapon|Spell|Mana|Health|Heal|Trait|Effect|Polymorph|LastStand|Invulnerab|Blink"
                        r"|Dash|Sprint|Charge|Fire|Attack|Cast|Ammo|Keepsake|Boon|Upgrade|Kill|Death|Die|Shield|Armor"
                        r"|Elemental|Leap|Transform|Laser|Suit|Autofire|Torch|Lob|Dagger|Axe|Staff|Hex|Omega|Curse|^On[A-Z])")

LINE_TARGET = re.compile(r"(GetTargetId|Aggro|SetTarget|TargetPlayer|[Tt]argetId\s*=\s*CurrentRun\.Hero|FollowId)")
LINE_CAMERA = re.compile(r"(Camera|ZoomOnPlayer)")
LINE_RUMBLE = re.compile(r"(Rumble|ShakeScreen|Vibrat)")
LINE_NEAR = re.compile(r"(GetClosest|GetDistance|IsWithinDistance|GetIdsInRange|FindClosest)")
LINE_FX = re.compile(r"(PlaySound|CreateAnimation|SetAnimation|StopAnimation|Flash|Shake\(|CreateTextBox|ModifyTextBox"
                     r"|PlayVoiceLines|thread\(\s*\w*Presentation|SetColor|SetAlpha|AdjustColor|Destroy\(\s*\{\s*Id\s*=\s*\w*Fx)")
LINE_SAVE = re.compile(r"(RequestSave|GameState\.|PrevRun|RunHistory)")

RUN = re.compile(r"CurrentRun\.Hero\b(?:\.(\w+))?")
PATH = re.compile(r'"CurrentRun"\s*,\s*"Hero"(?:\s*,\s*"(\w+)")?')
HELPER = re.compile(r"(?<![\w.:])(" + "|".join(HELPERS) + r")\s*\(")
GLOBAL = re.compile(r"(?<![\w.:\"])(" + "|".join(GLOBALS) + r")\b")
FUNC = re.compile(r"^(?:local\s+)?function\s+([\w.:]+)|^([\w.]+)\s*=\s*function|^(On\w+)\s*\{|^(\w+)\s*=\s*$|^(\w+)\s*=\s*\{")
IDENTITY = re.compile(r"(==|~=)\s*CurrentRun\.Hero\b(?!\.)|CurrentRun\.Hero\b(?!\.)\s*(==|~=)"
                      r"|(==|~=)\s*CurrentRun\.Hero\.ObjectId\b|CurrentRun\.Hero\.ObjectId\s*(==|~=)")


def classify(f, fn, line, form):
    """(class, sub, rule) for one reference."""
    if DEV_FILE.match(f):
        return "X", "dev", "file:dev"
    if form == "path":
        # Requirement data: whoever is CurrentRun.Hero when IsGameStateEligible runs.
        if re.match(r"^(Trait|Loot|Weapon|Spell|Keepsake|Upgrade|Boon|Enemy|Effect|Power|Familiar|Ammo)", f):
            return "A", "eligibility", "path:offer"
        if re.match(r"^(NPC|Text|Codex|Voice|Audio|Narrative|Quest|Room|Encounter|Event|Hub|Gift|Story|Achiev|Biome"
                    r"|Ghost|Bounty|Shrine|MetaUpgrade|Store|Market|Cosmetic|Garden|Harvest|Resource|Deat|Dream|Credit"
                    r"|Flashback|Obstacle|Condition|Global|Costume|Mail|Music|Trade|Surface)", f):
            return "C", "story", "path:world"
        return "A", "eligibility", "path:default"
    if form == "global":
        return "A", "state", "global"
    if LINE_TARGET.search(line) and "CombatText" not in line:
        return "B", "target", "line:target"
    if LINE_CAMERA.search(line):
        return "B", "camera", "line:camera"
    if LINE_RUMBLE.search(line):
        return "D", "feedback", "line:rumble"
    if SELECT_FILE.match(f):
        return "B", "target", "file:enemyai"
    if VIEW_FILE.search(f) or FN_VIEW.search(fn):
        return "D", "view", "view"
    if PRESENTATION_FILE.search(f):
        if FN_GLOBAL.search(fn):
            return "C", "story", "presentation:story"
        if FN_SUBJECT.search(fn) or re.search(r"Hero|Player", fn):
            return "A", "fx", "presentation:subject"
        if PRESENT_SUBJECT_FILE.match(f):
            return "A", "fx", "presentation:subject-file"
        return "C", "story", "presentation:default"
    if FN_SELECT.search(fn) and not SUBJECT_FILE.match(f) and not FN_SUBJECT.search(fn):
        return "B", "select", "fn:select"
    if FN_SELECT.search(fn) and re.search(r"Pickup|Interact|^Use[A-Z]|OnUsed|Grab", fn):
        return "B", "select", "fn:select"
    if LINE_NEAR.search(line) and not SUBJECT_FILE.match(f):
        return "B", "nearest", "line:nearest"
    if GLOBAL_FILE.match(f):
        if FN_SUBJECT.search(fn) and not FN_GLOBAL.search(fn):
            return "A", "rule", "global-file:subject-fn"
        if LINE_SAVE.search(line) or FN_GLOBAL.search(fn):
            return "C", "run", "global-file:fn"
        return "C", "run", "global-file:default"
    if SUBJECT_FILE.match(f):
        if FN_GLOBAL.search(fn) and not FN_SUBJECT.search(fn):
            return "C", "run", "subject-file:global-fn"
        if LINE_FX.search(line):
            return "A", "fx", "subject-file:fx"
        return "A", "rule", "subject-file"
    if FN_SUBJECT.search(fn):
        return "A", "rule", "fn:subject"
    return "C", "run", "default"


def scan(scripts):
    rows = []
    digest = hashlib.sha256()
    for f in sorted(os.listdir(scripts)):
        if not f.endswith(".lua"):
            continue
        raw = open(os.path.join(scripts, f), "rb").read()
        digest.update(f.encode() + b"\0" + hashlib.sha256(raw).digest())
        fn = "<top>"
        for n, line in enumerate(raw.decode("utf-8", "replace").split("\n"), 1):
            m = FUNC.match(line)
            if m:
                fn = next(g for g in m.groups() if g)
            code = line
            comment = code.lstrip().startswith("--")
            ident = bool(IDENTITY.search(code))
            for form, rx in (("run", RUN), ("path", PATH), ("helper", HELPER), ("global", GLOBAL)):
                for hit in rx.finditer(code):
                    if form == "helper" and re.match(r"^\s*function\s", code):
                        continue
                    field = hit.group(1) or ("" if form in ("run", "path") else hit.group(1))
                    if form in ("helper", "global"):
                        field = hit.group(1)
                    cls, sub, rule = ("X", "comment", "comment") if comment else classify(f, fn, code, form)
                    rows.append({"file": f, "line": n, "form": form, "func": fn, "field": field or "-",
                                 "identity": int(ident and form == "run"), "class": cls, "sub": sub, "rule": rule,
                                 "text": code.strip().replace("\t", " ")[:160]})
    return rows, digest.hexdigest()


STATE = re.compile(r"(?<![\w.])(MapState|SessionMapState|SessionState)\.(\w+)")


def state_fields(scripts, rows):
    """World-table fields (MapState, SessionMapState, SessionState) and the
    classes of the functions that touch them. A function's class is the most
    common class of its own hero references; functions without any are '-'.
    A field touched mostly from class-A functions is hero state kept outside
    the hero table (one copy for the whole world)."""
    fclass = {}
    tally = collections.defaultdict(collections.Counter)
    for r in rows:
        if r["form"] in ("run", "helper"):
            tally[(r["file"], r["func"])][r["class"]] += 1
    for k, c in tally.items():
        fclass[k] = c.most_common(1)[0][0]
    fields = collections.defaultdict(collections.Counter)
    for f in sorted(os.listdir(scripts)):
        if not f.endswith(".lua") or DEV_FILE.match(f):
            continue
        fn = "<top>"
        for line in open(os.path.join(scripts, f), encoding="utf-8", errors="replace"):
            m = FUNC.match(line)
            if m:
                fn = next(g for g in m.groups() if g)
            if line.lstrip().startswith("--"):
                continue
            for hit in STATE.finditer(line):
                fields[hit.group(1) + "." + hit.group(2)][fclass.get((f, fn), "-")] += 1
    return fields


def summary(rows, digest, scripts, world):
    out = []
    w = out.append
    by = collections.Counter((r["form"], r["class"]) for r in rows)
    forms = ["run", "path", "helper", "global"]
    classes = ["A", "B", "C", "D", "X"]
    w("# Retail single-hero references (generated by tools/research/hero_refs.py)\n")
    w(f"Scripts: `{scripts}`  \nDigest (sha256 over file names + file sha256): `{digest}`\n")
    files = collections.defaultdict(set)
    for r in rows:
        files[r["form"]].add(r["file"])
    w("| form | " + " | ".join(classes) + " | total | files |")
    w("|---|" + "---|" * (len(classes) + 2))
    for form in forms:
        cells = [str(by[(form, c)]) for c in classes]
        w(f"| {form} | " + " | ".join(cells) + f" | {sum(by[(form, c)] for c in classes)} | {len(files[form])} |")
    tot = collections.Counter(r["class"] for r in rows)
    w("| all | " + " | ".join(str(tot[c]) for c in classes) + f" | {len(rows)} | |\n")
    ident = [r for r in rows if r["identity"]]
    ic = collections.Counter(r["class"] for r in ident)
    w(f"Identity tests (`==`/`~=` against `CurrentRun.Hero` or its ObjectId, form run): {len(ident)} — "
      + ", ".join(f"{c} {ic[c]}" for c in classes) + "\n")
    w("Sub-classes (all forms): " + ", ".join(f"{c}.{s} {n}" for (c, s), n in sorted(
        collections.Counter((r["class"], r["sub"]) for r in rows).items())) + "\n")
    w("Rules (all forms): " + ", ".join(f"{k} {n}" for k, n in sorted(
        collections.Counter(r["rule"] for r in rows).items(), key=lambda x: -x[1])) + "\n")
    for c in classes:
        sel = [r for r in rows if r["class"] == c and r["form"] == "run"]
        w(f"## Class {c} (form run: {len(sel)})\n")
        fc = collections.Counter(r["file"] for r in sel)
        w("Top files: " + ", ".join(f"{k} {n}" for k, n in fc.most_common(12)) + "\n")
        fnc = collections.Counter((r["file"], r["func"]) for r in sel)
        w("Top functions: " + ", ".join(f"{k[0]}:{k[1]} {n}" for k, n in fnc.most_common(15)) + "\n")
        fields = collections.Counter(r["field"] for r in sel)
        w("Fields: " + ", ".join(f"{k} {n}" for k, n in fields.most_common(15)) + "\n")
    w("## World-table fields touched from class-A functions\n")
    w("Fields of MapState / SessionMapState / SessionState with at least 5 uses, at least 70% of them inside "
      "functions whose hero references are mostly class A (full list: hero_state_fields.tsv). These hold one "
      "hero's state outside the hero table, so swapping CurrentRun.Hero alone does not make them per seat.\n")
    hot = [(k, c) for k, c in world.items() if sum(c.values()) >= 5 and c["A"] / sum(c.values()) >= 0.7]
    hot.sort(key=lambda kc: -kc[1]["A"])
    w(f"{len(hot)} fields: " + ", ".join(f"{k} {c['A']}/{sum(c.values())}" for k, c in hot) + "\n")
    return "\n".join(out) + "\n"


def main(argv):
    scripts = DEFAULT_SCRIPTS
    out = os.path.dirname(os.path.abspath(__file__))
    audit = 0
    seed = 20261201
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == "--out":
            out = args.pop(0)
        elif a == "--audit":
            audit = int(args.pop(0))
        elif a == "--seed":
            seed = int(args.pop(0))
        else:
            scripts = a
    rows, digest = scan(scripts)
    cols = ["file", "line", "form", "func", "field", "identity", "class", "sub", "rule", "text"]
    with open(os.path.join(out, "hero_refs.tsv"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\t".join(cols) + "\n")
        for r in rows:
            fh.write("\t".join(str(r[c]) for c in cols) + "\n")
    fields = state_fields(scripts, rows)
    with open(os.path.join(out, "hero_state_fields.tsv"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write("field\ttotal\tA\tB\tC\tD\tnone\n")
        for k, c in sorted(fields.items(), key=lambda kc: -sum(kc[1].values())):
            fh.write(f"{k}\t{sum(c.values())}\t{c['A']}\t{c['B']}\t{c['C']}\t{c['D']}\t{c['-']}\n")
    with open(os.path.join(out, "hero_refs_summary.md"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write(summary(rows, digest, scripts, fields))
    if audit:
        # A fixed-seed sample of form-run rows (not X) for hand checking.
        rng = random.Random(seed)
        pool = [r for r in rows if r["form"] == "run" and r["class"] != "X"]
        with open(os.path.join(out, "hero_refs_sample.tsv"), "w", encoding="utf-8", newline="\n") as fh:
            fh.write("\t".join(cols) + "\n")
            for r in rng.sample(pool, audit):
                fh.write("\t".join(str(r[c]) for c in cols) + "\n")
    n = collections.Counter(r["form"] for r in rows)
    print(f"rows={len(rows)} " + " ".join(f"{k}={v}" for k, v in sorted(n.items())) + f" digest={digest[:16]}")


if __name__ == "__main__":
    main(sys.argv[1:])
