"""Line functions of the stock narrative, sorted by what they change (D075, D070).

A private dialogue (non main story, started by one seat's own action) plays on
that seat's guest (docs/research/dialogue-local.md). The stock text lines call
functions by name from their data (NarrativeLogic.lua: PreEventFunctionName
233, PrePortraitExitFunctionName 259, EndFunctionName 327,
PreLineThreadedFunctionName 488, PreLineFunctionName 491, PostLineFunctionName
535, PostLineThreadedFunctionName 538; a choice is played as a line,
DisplayTextLine 1069-1072, so its fields are the same). This scan reads every
function body of the installed scripts and follows the calls (depth limited)
to sort each referenced name:

  menu  opens an interactive screen and changes the hero or the world (a field
        NPC's benefit choice): needs a per-seat menu route like the boon menus;
        the guest refuses it and counts it.
  exit  the NPC leaves the room (the source is moved away or destroyed): the
        authority runs it once every online seat has talked with that NPC
        (lead, D073: the NPC stays reachable for everyone).
  A     changes the room, the hero or world state (spawns, traits, kills, map
        loads, world GameState keys): the authority runs it in the seat's
        context with its own NPC table after checking the call belongs to the
        dialogue (talkEffect).
  L     presentation, or writes only the seat's own records: runs on the guest.

Output: src/gameplay/talk_effects.lua and docs/research/dialogue-talk-effects.md.
`--check` fails when the written files are not what the scripts give.
"""

import argparse
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_SCRIPTS = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts")
OUT_LUA = ROOT / "src" / "gameplay" / "talk_effects.lua"
OUT_DOC = ROOT / "docs" / "research" / "dialogue-talk-effects.md"
SEAT_STATE = ROOT / "src" / "multiplayer" / "seat_state.lua"

FIELDS = ("PreEventFunctionName", "PrePortraitExitFunctionName", "EndFunctionName", "PreLineThreadedFunctionName",
          "PreLineFunctionName", "PostLineFunctionName", "PostLineThreadedFunctionName")
FIELD_RE = re.compile(r"\b(" + "|".join(FIELDS) + r")\s*=\s*\"([A-Za-z0-9_]+)\"")
FUNC_RE = re.compile(r"^function\s+([A-Za-z0-9_]+)\s*\(", re.M)
CALL_RE = re.compile(r"\b([A-Z][A-Za-z0-9_]*)\s*\(")
THREAD_RE = re.compile(r"\bthread\(\s*([A-Z][A-Za-z0-9_]*)")
NAMED_RE = re.compile(r"CallFunctionName\(\s*\"([A-Za-z0-9_]+)\"")

# Engine calls and stock functions whose change lasts beyond the dialogue's
# presentation: gameplay objects (a presentation obstacle or VFX spawn is not
# one: the guest gate hides local gameplay spawns, Gate.SPAWN_WATCH), the
# hero's traits and health (the authority simulates the seat's hero in a
# combat room), kills, map loads, encounters, exits. The wallet (AddResource)
# is the seat's own (D058): local, sent as a personal delta.
WORLD_SINKS = {
    "CreateConsumableItem": "creates a consumable", "CreateConsumableItemFromData": "creates a consumable",
    "CreateLoot": "creates loot", "CreateStackLoot": "creates loot", "GiveLoot": "creates loot",
    "DropMoney": "drops money", "AddTraitToHero": "adds a trait to the hero", "AddTrait": "adds a trait to the hero",
    "RemoveTrait": "removes a hero trait", "RemoveWeaponTrait": "removes a hero trait", "Kill": "kills a unit",
    "LoadMap": "loads a map", "SetupUnit": "sets up a gameplay unit", "StartEncounter": "starts an encounter",
    "UnlockRoomExits": "unlocks the exits", "Heal": "heals the hero", "DamageHero": "damages the hero",
    "AddMaxHealth": "changes the hero's health", "AddLastStand": "changes the hero's last stands",
    "EquipPlayerWeapon": "changes the hero's weapon",
    "ProcessTextLines": "activates an interactive room object's dialogue",
}
MENU_SINKS = ("OpenUpgradeChoiceMenu",)
GS_ASSIGN_RE = re.compile(r"\bGameState\.([A-Za-z0-9_]+)[\w\.\[\]\"']*\s*=[^=]")
# A world table reached through an alias: `for k, plot in pairs( GameState.GardenPlots )`
# or `local plot = GameState.GardenPlots[id]`, then `plot.Field = ...` (GardenTimeTick,
# CookTimeTick: the world clock; hub, serialcheck 2026-12-02).
GS_ALIAS_RE = re.compile(r"\bfor\s+\w+\s*,\s*(\w+)\s+in\s+i?pairs\(\s*GameState\.([A-Za-z0-9_]+)\s*\)"
                         r"|\blocal\s+(\w+)\s*=\s*GameState\.([A-Za-z0-9_]+)\b")
# Session flags of the run that gameplay and the save read (not presentation):
# InFlashback gates the Crossroads save (DeathLoopLogic.lua:309) and the codex
# (CodexLogic.lua:55, 984); InDreamSequence the dream run; the Block* flags and
# UnlimitedMana/SafeMode the hero's damage, death, spawns and mana. A line
# function that sets one starts or ends a story mode (live story run F2:
# Flashback03MemoryPresentation -> MelBackToBedroomPresentation ends the
# remembrance and was skipped as presentation on the authority).
SESSION_FLAGS = ("InFlashback", "InDreamSequence", "BlockSpawns", "BlockHeroDeath", "BlockHeroDamage", "UnlimitedMana", "SafeMode")
SS_ASSIGN_RE = re.compile(r"\bSessionState\.([A-Za-z0-9_]+)\s*=[^=]")
# Room/map state writes that unlock doors, passages or NPCs on the authority
# (UnblockHubExitForNarrative: BlockedByNarrative; UpdateChronosFlashback /
# DeathAreaRestoredUpdateHallwayBlocks: Destroy of pre-placed numeric obstacle IDs;
# RestoreAchillesInteraction / RestoreDemeterInteraction: unpaired RemoveInteractBlock).
MAP_OBSTACLE_WRITE_RE = re.compile(r"\bMapState\.ActiveObstacles\b[^=\n]*\.[A-Za-z_]\w*\s*=[^=]")
LOCAL_NUM_ID_RE = re.compile(r"\blocal\s+([A-Za-z_]\w*)\s*=\s*(\d{5,})\b")
DESTROY_NUM_RE = re.compile(r"\bDestroy\(\s*\{\s*(?:Id\s*=\s*\d{5,}|Ids\s*=\s*\{\s*\d{5,})")
DEPTH = 4


def world_keys():
    """GameState keys the perseat partition (seat_state.lua ROWS) calls world."""
    text = SEAT_STATE.read_text(encoding="utf-8")
    return set(re.findall(r'\{\s*"([A-Za-z0-9_]+)",\s*W\s*,', text))


def bodies(scripts):
    out = {}
    for path in sorted(scripts.glob("*.lua")):
        text = path.read_text(encoding="utf-8", errors="replace")
        starts = [(m.start(), m.group(1)) for m in FUNC_RE.finditer(text)]
        for i, (pos, name) in enumerate(starts):
            end = starts[i + 1][0] if i + 1 < len(starts) else len(text)
            line = text.count("\n", 0, pos) + 1
            out[name] = (text[pos:end], f"{path.name}:{line}")
    return out


def referenced(scripts):
    names = {}
    for path in sorted(scripts.glob("*.lua")):
        text = path.read_text(encoding="utf-8", errors="replace")
        for m in FIELD_RE.finditer(text):
            names[m.group(2)] = names.get(m.group(2), 0) + 1
    return names


def direct(body, worlds):
    """What one body does itself: (kind, why) or None."""
    inner = body[body.find("\n") + 1:] if "\n" in body else body
    for sink in MENU_SINKS:
        if re.search(r"\b" + sink + r"\s*\(", inner):
            return "menu", f"opens a choice screen ({sink})"
    if re.search(r"\bDestroy\(\s*\{[^}]*\b(source|npc|unit)\.ObjectId", inner):
        return "exit", "destroys the NPC"
    for sink, why in WORLD_SINKS.items():
        if re.search(r"\b" + sink + r"\s*\(", inner):
            return "A", why
    for m in SS_ASSIGN_RE.finditer(inner):
        if m.group(1) in SESSION_FLAGS:
            return "A", f"sets the session flag SessionState.{m.group(1)}"
    if MAP_OBSTACLE_WRITE_RE.search(inner):
        return "A", "changes a map obstacle state (MapState.ActiveObstacles)"
    if re.search(r"\bRemoveInteractBlock\s*\(", inner) and not re.search(r"\bAddInteractBlock\s*\(", inner):
        return "A", "unblocks an NPC interaction (RemoveInteractBlock)"
    if DESTROY_NUM_RE.search(inner):
        return "A", "destroys a pre-placed map obstacle"
    for m in LOCAL_NUM_ID_RE.finditer(inner):
        if re.search(r"\bDestroy\(\s*\{[^}]*\bId\s*=\s*" + re.escape(m.group(1)) + r"\b", inner):
            return "A", f"destroys a pre-placed map obstacle ({m.group(1)}={m.group(2)})"
    for m in GS_ASSIGN_RE.finditer(inner):
        # Music bookkeeping (MusicRecord, MusicEndRecord ...) is the window's own audio: presentation.
        if m.group(1) in worlds and not m.group(1).startswith("Music"):
            return "A", f"writes world GameState.{m.group(1)}"
    for m in GS_ALIAS_RE.finditer(inner):
        alias, key = (m.group(1), m.group(2)) if m.group(1) else (m.group(3), m.group(4))
        if key in worlds and not key.startswith("Music") and re.search(r"\b" + alias + r"(\.\w+|\[[^\]]+\])+\s*=[^=]", inner):
            return "A", f"writes world GameState.{key} (through {alias})"
    return None


# Parameters that are not the line's data: the speaker, the dialogue screen, the hero.
NOT_LINE_DATA = {"source", "npc", "unit", "screen", "hero", "enemy", "self"}
PARAMS_RE = re.compile(r"^function\s+[A-Za-z0-9_]+\s*\(([^)]*)\)")


CALL_ARGS_RE = re.compile(r"\b([A-Z][A-Za-z0-9_]*)\s*\(([^()]*)\)")


def params(body):
    m = PARAMS_RE.match(body)
    return [p.strip() for p in m.group(1).split(",")] if m else []


def line_data_write(name, funcs, data, depth=0, stack=(), via=False):
    """A write into another line function's arguments: `data` are the names in
    function `name` that hold the line (its `line` parameter) or, once `via`,
    the other function's argument table itself. Stock data the authority and
    the guest each hold a copy of, so the function that fills it in
    (NPCRewardDropPreProcess -> line.PostLineFunctionArgs...SelectedIndex, read
    by NPCRewardDrop) must run where its reader runs (live run 21). A callee is
    followed for the parameters given such a table (an argument naming a
    *FunctionArgs field, or one already reached)."""
    if name not in funcs or depth > DEPTH or name in stack or not data:
        return None
    body = funcs[name][0]
    names = set(data)
    joined = "|".join(map(re.escape, sorted(names)))
    alias = re.compile(r"\blocal\s+([A-Za-z_]\w*)\s*=\s*(" + joined + r")\b([\w.\[\]\"']*)\s*$", re.M)
    reached = set()
    for a in alias.finditer(body):
        if via or "FunctionArgs" in a.group(3):
            reached.add(a.group(1))
    write = re.compile(r"^\s*(" + joined + r")((?:\.\w+|\[[^\]]+\])+)\s*=[^=]", re.M)
    for w in write.finditer(body):
        if via or "FunctionArgs" in w.group(2):
            return f"{w.group(1)}{w.group(2)} ({funcs[name][1]})"
    if reached:
        rw = re.compile(r"^\s*(" + "|".join(map(re.escape, sorted(reached))) + r")((?:\.\w+|\[[^\]]+\])+)\s*=[^=]", re.M)
        w = rw.search(body)
        if w:
            return f"{w.group(1)}{w.group(2)} ({funcs[name][1]})"
    starts = re.compile(r"^\s*(" + "|".join(map(re.escape, sorted(names | reached))) + r")\b")
    for c in CALL_ARGS_RE.finditer(body):
        callee = c.group(1)
        if callee == name or callee not in funcs:
            continue
        cparams = params(funcs[callee][0])
        passed = set()
        for i, arg in enumerate(c.group(2).split(",")):
            if i >= len(cparams) or not starts.match(arg):
                continue
            if via or "FunctionArgs" in arg or arg.strip() in reached:
                passed.add(cparams[i])
        found = line_data_write(callee, funcs, passed, depth + 1, stack + (name,), True)
        if found:
            return f"via {callee}: {found}"
    return None


def top_line_data(name, funcs):
    """The line a line function is given (stock passes it as `line`, `playLine` ...)."""
    return {p for p in params(funcs[name][0]) if re.fullmatch(r"\w*[Ll]ine\w*", p or "")}


def classify(name, funcs, worlds, memo, depth=0, stack=()):
    if name in memo:
        return memo[name]
    if name not in funcs or depth > DEPTH or name in stack:
        return None
    body = funcs[name][0]
    found = direct(body, worlds)
    if found:
        result = (found[0], f"{found[1]} ({funcs[name][1]})")
    else:
        result = None
        rank = {"menu": 3, "exit": 2, "A": 1}
        callees = set(CALL_RE.findall(body)) | set(THREAD_RE.findall(body)) | set(NAMED_RE.findall(body))
        for callee in sorted(callees):
            if callee == name or callee not in funcs:
                continue
            sub = classify(callee, funcs, worlds, memo, depth + 1, stack + (name,))
            if sub and (result is None or rank[sub[0]] > rank[result[0]]):
                result = (sub[0], f"via {callee}: {sub[1]}")
    if depth == 0 or result is not None:
        memo[name] = result
    return result


def build(scripts):
    funcs = bodies(scripts)
    worlds = world_keys()
    memo = {}
    rows = []
    for name, uses in sorted(referenced(scripts).items()):
        if name not in funcs:
            rows.append((name, "L", "not a script function (engine or missing)", uses))
            continue
        # The NPC leaving the room is its own kind whatever else it does (the name says it).
        if name.endswith("Exit") or name.endswith("ExitPresentation"):
            rows.append((name, "exit", f"the NPC leaves ({funcs[name][1]})", uses))
            continue
        found = classify(name, funcs, worlds, memo)
        if not found:
            written = line_data_write(name, funcs, top_line_data(name, funcs))
            if written:
                found = ("A", f"writes its line data that a later line function reads: {written}")
        rows.append((name, found[0], found[1], uses) if found else (name, "L", f"presentation only ({funcs[name][1]})", uses))
    return rows


def lua_string(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def render_lua(rows):
    out = ["-- Generated by tools/research/talk_effects.py from the installed stock scripts; do not edit.",
           "-- Line functions of the stock narrative by what they change (D075, docs/research/dialogue-local.md):",
           "--   L local (presentation or the seat's own records), A authority (room/hero/world, talkEffect),",
           "--   exit the NPC leaves (after every online seat talked), menu interactive screen (not supported yet).",
           "return {"]
    for name, kind, why, uses in rows:
        out.append(f"  {name} = {{ kind = {lua_string(kind)}, why = {lua_string(why)} }},")
    out.append("}")
    return "\n".join(out) + "\n"


def render_doc(rows):
    counts = {}
    for _, kind, _, _ in rows:
        counts[kind] = counts.get(kind, 0) + 1
    out = ["# 对白句中函数分类（D075，生成文件，勿手改）", "",
           "由 `tools/research/talk_effects.py` 扫本机原版脚本生成（`--check` 防漂移）。私聊在该席访客本地播放；句中函数按它改什么分四类："
           "**L** 本地（演出或只写本席记录）、**A** 权威（房间/英雄/世界，`talkEffect`）、**exit** NPC 离场（每个在线席都聊过才执行）、"
           "**menu** 交互界面（字段 NPC 的选项菜单，本段不支持，访客拒绝并计数）。", "",
           "合计：" + "，".join(f"{k} {counts.get(k, 0)}" for k in ("L", "A", "exit", "menu")) + f"（共 {len(rows)} 个函数名）。", "",
           "| 函数 | 类 | 依据 | 引用次数 |", "| --- | --- | --- | --- |"]
    for name, kind, why, uses in rows:
        out.append(f"| `{name}` | {kind} | {why} | {uses} |")
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--scripts", default=os.environ.get("H2T_GAME_SCRIPTS") or str(DEFAULT_SCRIPTS))
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    rows = build(Path(args.scripts))
    lua, doc = render_lua(rows), render_doc(rows)
    if args.check:
        bad = [p for p, text in ((OUT_LUA, lua), (OUT_DOC, doc)) if not p.is_file() or p.read_text(encoding="utf-8") != text]
        if bad:
            print("stale: " + ", ".join(str(p) for p in bad))
            return 1
        print("talk effects current")
        return 0
    OUT_LUA.write_text(lua, encoding="utf-8", newline="\n")
    OUT_DOC.write_text(doc, encoding="utf-8", newline="\n")
    counts = {}
    for _, kind, _, _ in rows:
        counts[kind] = counts.get(kind, 0) + 1
    print(f"{len(rows)} functions: {counts}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
