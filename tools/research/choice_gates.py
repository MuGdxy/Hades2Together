"""Static check (D063/D064): which dialogue choices and gift tiers affect the main story.

A dialogue choice is a main story choice when its result (the stock
TextLinesChoiceRecord[<textLines>], NarrativeLogic.lua:1001-1002) is read by a
requirement of something the main story skeleton needs: an entry named in
docs/research/milestone-transitions.md (M0). Such a choice is voted (D057);
every other choice is the talker's own (D063).

A gift tier (*GiftNN text lines) is a main story gift when M0 names it as a
threshold; its earlier tiers are listed with it (the tier chain each gift line
requires through TextLinesRecord). Team gift events use the shared dialogue (D064).

Scans every textLines with Choices, every read of TextLinesChoiceRecord (with
the named entry that reads it), and the gift chains. Writes
docs/research/dialogue-choice-gates.md and src/gameplay/mainline_choices.lua.

  python tools/research/choice_gates.py [--scripts <Hades II>/Content/Scripts] [--check]

--check: exit 1 when the written files are not what the scripts give now.
"""
import argparse
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_SCRIPTS = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts")
M0 = ROOT / "docs" / "research" / "milestone-transitions.md"
OUT_DOC = ROOT / "docs" / "research" / "dialogue-choice-gates.md"
OUT_LUA = ROOT / "src" / "gameplay" / "mainline_choices.lua"

NAMED = re.compile(r"^(\t+)([A-Za-z_][A-Za-z0-9_]*) =\s*$")
CHOICE_READ = re.compile(r'"TextLinesChoiceRecord",\s*"([A-Za-z0-9_]+)"')
GIFT = re.compile(r"\b([A-Za-z]+Gift\d\d[A-Za-z0-9_]*)\b")


def scripts_of(folder: Path):
    for path in sorted(folder.glob("*.lua")):
        yield path, path.read_text(encoding="utf-8", errors="replace").splitlines()


def depth_of(line):
    # Stock scripts occasionally have leading spaces before tabs (e.g. NPCData_Hecate.lua:3447);
    # ignore those spaces so enclosing() does not reset depth to 0 mid-table.
    stripped = line.lstrip(" ")
    return len(stripped) - len(stripped.lstrip("\t"))


def enclosing(lines, index):
    """The named entries whose block contains line `index`, innermost first: a
    `Name =` line at depth d encloses it when every non-empty line in between
    is deeper than d (a sibling's closing brace at depth d ends that block)."""
    names = []
    shallowest = depth_of(lines[index])
    for i in range(index - 1, -1, -1):
        line = lines[i]
        if not line.strip() or line.strip().startswith("--"):
            continue
        d = depth_of(line)
        m = NAMED.match(line)
        if m and len(m.group(1)) < shallowest:
            names.append(m.group(2))
        if d < shallowest:
            # The opening brace of the named entry sits at the name's depth.
            if not (line.strip() == "{" and d == shallowest - 1):
                shallowest = d if not m else len(m.group(1))
        if shallowest <= 1:
            break
    return names


def choice_lines(files):
    """textLines names that contain a Choices table, with file:line."""
    out = {}
    for path, lines in files:
        for i, line in enumerate(lines):
            if line.strip().startswith("Choices =") or line.strip() == "Choices =":
                names = enclosing(lines, i)
                # The textLines set is the named entry two levels up from the line table (a named set).
                for name in names:
                    if name not in ("Choices", "InteractTextLineSets", "GiftTextLineSets", "RepeatableTextLineSets"):
                        out.setdefault(name, f"{path.name}:{i + 1}")
                        break
    return out


def choice_reads(files):
    """{choice textLines: [(file:line, enclosing names)]}."""
    out = {}
    for path, lines in files:
        for i, line in enumerate(lines):
            for m in CHOICE_READ.finditer(line):
                out.setdefault(m.group(1), []).append((f"{path.name}:{i + 1}", enclosing(lines, i)))
    return out


def gift_blocks(files):
    """{gift textLines name: (file:line, set of gift names its block refers to)}."""
    out = {}
    for path, lines in files:
        for i, line in enumerate(lines):
            m = NAMED.match(line)
            if not m or not GIFT.fullmatch(m.group(2)):
                continue
            depth = len(m.group(1))
            refs = set()
            first = i + 2 if i + 1 < len(lines) and lines[i + 1].strip() == "{" else i + 1
            for j in range(first, len(lines)):
                other = lines[j]
                if other.strip() and len(other) - len(other.lstrip("\t")) <= depth and not other.strip().startswith("--"):
                    break
                if "TextLinesRecord" in other or "HasAll" in other or "HasAny" in other or '"' in other:
                    refs.update(g for g in GIFT.findall(other) if g != m.group(2))
            out.setdefault(m.group(2), (f"{path.name}:{i + 1}", refs))
    return out


SETS = re.compile(r"[A-Za-z]*TextLineSets$")
CONCLUDE_FLASHBACK = re.compile(r'"ConcludeFlashback"')


def dialogue_sets(files):
    """{textLines name: file:line} for every named entry directly inside a
    *TextLineSets table (InteractTextLineSets, GiftTextLineSets, ...)."""
    out = {}
    for path, lines in files:
        stack = []  # [(tab_depth, name)]
        just_named_depth = None
        for i, line in enumerate(lines):
            s = line.strip()
            if not s or s.startswith("--"):
                continue
            m = NAMED.match(line)
            if m:
                nd = len(m.group(1))
                while stack and stack[-1][0] >= nd:
                    stack.pop()
                if stack and SETS.match(stack[-1][1]):
                    out.setdefault(m.group(2), f"{path.name}:{i + 1}")
                stack.append((nd, m.group(2)))
                just_named_depth = nd
            else:
                d = depth_of(line)
                if s == "{" and just_named_depth is not None and d == just_named_depth:
                    just_named_depth = None
                else:
                    just_named_depth = None
                    while stack and stack[-1][0] >= d:
                        stack.pop()
    return out


def flashback_concludes(files):
    """{textLines name: file:line} for every *TextLineSets entry whose lines
    call ConcludeFlashback (D089: ending a flashback hub map is a main story
    sync point whose TextLinesRecord is world)."""
    out = {}
    for path, lines in files:
        for i, line in enumerate(lines):
            if not CONCLUDE_FLASHBACK.search(line):
                continue
            outer = enclosing(lines, i)
            for idx, name in enumerate(outer):
                if idx + 1 < len(outer) and SETS.match(outer[idx + 1]):
                    out.setdefault(name, f"{path.name}:{i + 1}")
                    break
    return out


def gift_orders(scripts: Path):
    """{gift line: the gift-track events before it} from the stock
    NarrativeData <NPC>.GiftTextLinePriorities (the order the stock gift track
    advances in, GiftLogic.lua; declines left out)."""
    text = (scripts / "NarrativeData.lua").read_text(encoding="utf-8", errors="replace")
    out = {}
    for block in re.finditer(r"GiftTextLinePriorities\s*=\s*\{(.*?)\}", text, re.S):
        names = [n for n in re.findall(r'"([A-Za-z0-9_]+)"', block.group(1)) if "Decline" not in n]
        for i, name in enumerate(names):
            out.setdefault(name, names[:i])
    return out


def m0_names():
    text = M0.read_text(encoding="utf-8")
    return set(re.findall(r"[A-Za-z_][A-Za-z0-9_]{3,}", text)), text


def gift_chain(name, blocks, seen=None):
    seen = seen or set()
    if name in seen or name not in blocks:
        return []
    seen.add(name)
    chain = []
    for ref in sorted(blocks[name][1]):
        if ref.rsplit("Gift", 1)[0] == name.rsplit("Gift", 1)[0]:
            chain.append(ref)
            chain.extend(gift_chain(ref, blocks, seen))
    return sorted(set(chain))


def priority_lists(scripts: Path):
    """Every InteractTextLinePriorities list in NarrativeData.lua (ordered strings)."""
    text = (scripts / "NarrativeData.lua").read_text(encoding="utf-8", errors="replace")
    out = []
    for block in re.finditer(r"InteractTextLinePriorities\s*=\s*\{(.*?)\n\t\t\}", text, re.S):
        out.append(re.findall(r'"([A-Za-z0-9_]+)"', block.group(1)))
    return out


def named_blocks(path: Path, target_names):
    """Body text of top/second-level named entries in a Lua data file whose name is in target_names."""
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    out = {}
    for i, line in enumerate(lines):
        m = NAMED.match(line)
        if not m or m.group(2) not in target_names:
            continue
        name = m.group(2)
        depth = len(m.group(1))
        first = i + 2 if i + 1 < len(lines) and lines[i + 1].strip() == "{" else i + 1
        end = len(lines)
        for j in range(first, len(lines)):
            other = lines[j]
            if other.strip() and depth_of(other) <= depth and not other.strip().startswith("--"):
                end = j
                break
        out[name] = "\n".join(lines[i:end])
    return out


def m0_derived_dialogues(scripts: Path, files, names, m0_text, sets):
    """Additional *TextLineSets names reached from M0 through stock definitions or M0 shorthand:
    - Name/_B shorthand in M0 (e.g. ChaosAboutChronosNightmare01/_B);
    - PrefixStart...End ranges in M0 expanded along NarrativeData InteractTextLinePriorities
      (e.g. ZagreusPastMeeting02...04_3 -> 02_2, 03, 04);
    - TextLinesRecord entries read by M0-named NamedRequirements or WorldUpgrades
      (e.g. HecateMissing -> HecateBossKidnapped01, WorldUpgradeTaverna -> HecateHideAndSeek01);
    - TextLinesRecord entries read by room/hallway gate functions (e.g. DeathAreaRestoredUpdateHallwayBlocks
      called by HadesTrueEnding01 -> Zagreus/Achilles/Cerberus/PersephoneTrueEnding01);
    - _B/_C sibling variants referenced in an M0 dialogue's own requirements (e.g. ZagreusPastMeeting06_B)."""
    extra = set()
    # 1. Name/_B shorthand in M0 prose.
    for m in re.finditer(r"([A-Za-z_][A-Za-z0-9_]{3,})/_([A-Z0-9_]+)\b", m0_text):
        cand = f"{m.group(1)}_{m.group(2)}"
        if cand in sets:
            extra.add(cand)
    # 2. PrefixStart...End range in M0 prose expanded through NarrativeData priorities.
    plists = priority_lists(scripts)
    for m in re.finditer(r"([A-Za-z_][A-Za-z_]+)(\d+(?:_\d+)?)…(\d+(?:_\d+)?)\b", m0_text):
        prefix, start, end = m.group(1), m.group(2), m.group(3)
        a, b = f"{prefix}{start}", f"{prefix}{end}"
        for plist in plists:
            if a in plist and b in plist:
                lo, hi = sorted((plist.index(a), plist.index(b)))
                for item in plist[lo : hi + 1]:
                    if item.startswith(prefix) and item in sets:
                        extra.add(item)
    # 3. Dialogues referenced by M0-named NamedRequirements and WorldUpgrades.
    for fname in ("RequirementsData.lua", "WorldUpgradeData.lua"):
        p = scripts / fname
        if not p.is_file():
            continue
        for body in named_blocks(p, names).values():
            for q in re.findall(r'"([A-Za-z0-9_]+)"', body):
                if q in sets and not GIFT.fullmatch(q):
                    extra.add(q)
    # 4. Walk direct M0 dialogue blocks for _B/_C siblings and hallway-gate line functions.
    seed = {n for n in sets if (n in names or n in extra) and not GIFT.fullmatch(n)}
    called_funcs = set()
    for path, lines in files:
        for i, line in enumerate(lines):
            m = NAMED.match(line)
            if not m or m.group(2) not in seed:
                continue
            name = m.group(2)
            depth = len(m.group(1))
            first = i + 2 if i + 1 < len(lines) and lines[i + 1].strip() == "{" else i + 1
            end = len(lines)
            for j in range(first, len(lines)):
                other = lines[j]
                if other.strip() and depth_of(other) <= depth and not other.strip().startswith("--"):
                    end = j
                    break
            body = "\n".join(lines[i:end])
            for suf in ("_B", "_C"):
                sib = name + suf
                if sib in sets and f'"{sib}"' in body:
                    extra.add(sib)
            for fm in re.finditer(r'(?:End|PostLine|PreLine)FunctionName\s*=\s*"([A-Za-z0-9_]+)"', body):
                called_funcs.add(fm.group(1))
    # 5. Dialogues whose TextLinesRecord is checked inside a line function called by an M0 dialogue
    # (e.g. DeathAreaRestoredUpdateHallwayBlocks checking the four family TrueEnding01 lines).
    if called_funcs:
        fn_re = re.compile(r"^function\s+([A-Za-z0-9_]+)\s*\(", re.M)
        tl_re = re.compile(r"TextLinesRecord\.([A-Za-z0-9_]+)")
        for path, lines in files:
            text = "\n".join(lines)
            starts = [(m.start(), m.group(1)) for m in fn_re.finditer(text)]
            for idx, (pos, fname) in enumerate(starts):
                if fname not in called_funcs:
                    continue
                end_pos = starts[idx + 1][0] if idx + 1 < len(starts) else len(text)
                for tm in tl_re.finditer(text[pos:end_pos]):
                    if tm.group(1) in sets and not GIFT.fullmatch(tm.group(1)):
                        extra.add(tm.group(1))
    return extra


def build(scripts: Path):
    files = list(scripts_of(scripts))
    names, m0 = m0_names()
    choices = choice_lines(files)
    reads = choice_reads(files)
    blocks = gift_blocks(files)
    rows, mainline = [], []
    for choice in sorted(set(choices) | set(reads)):
        readers = reads.get(choice, [])
        hits = [(where, enc) for where, enc in readers if any(n in names for n in enc)]
        is_main = bool(hits)
        if is_main:
            mainline.append(choice)
        rows.append((choice, choices.get(choice, "(no Choices table found)"), readers, hits, is_main))
    sets = dialogue_sets(files)
    concludes = flashback_concludes(files)
    derived = m0_derived_dialogues(scripts, files, names, m0, sets)
    m0_dialogues = sorted(name for name in sets if (name in names or name in concludes or name in derived) and not GIFT.fullmatch(name))
    gifts_m0 = sorted(g for g in set(GIFT.findall(m0)) if g in blocks)
    orders = gift_orders(scripts)
    gifts = []
    for g in gifts_m0:
        chain = sorted(set(gift_chain(g, blocks)) | set(orders.get(g, [])),
                       key=lambda n: (orders.get(g, []).index(n) if n in orders.get(g, []) else 999, n))
        gifts.append((g, blocks[g][0], chain))
    dialogues = [(name, sets[name]) for name in m0_dialogues]
    flashback_end = [(name, concludes[name]) for name in sorted(concludes)]
    return rows, mainline, gifts, dialogues, flashback_end


def render_doc(rows, mainline, gifts, dialogues=(), flashback_end=()):
    out = ["# 对话选项与送礼档位的主线判定（D063/D064，静态检查）", "",
           "由 `tools/research/choice_gates.py` 生成（不要手改）：扫描已安装原版 `Content/Scripts`，对照 "
           "`docs/research/milestone-transitions.md`（M0 主线骨架）。",
           "", "## 规则", "",
           "- **主线选择**：某句带 `Choices` 的对白，其结果 `TextLinesChoiceRecord[句名]`（NarrativeLogic.lua:1001-1002）"
           "被一个在 M0 里出现的条目的需求读取 → 走 D057 投票；否则由交互者自选（D063）。",
           "- **主线送礼**：M0 把某档 `*GiftNN` 当门槛 → 这一档与它要求的前置档按 D064 用共享对话（全队一起看）、"
           "每席记录；其余送礼是交互者自己的事。",
           "- **主线对白**（D066/D089）：对白集合（`*TextLineSets`）里的句名出现在 M0 门槛里（M0 读它的 `TextLinesRecord`），"
           "或句中调用 `ConcludeFlashback`（D089 闪回结束同步点）"
           "→ 主线对白：发起时先集合全队（所有在线席结束各自对话并走到该 NPC 的交互范围内），再按共享对话播放，选项投票；"
           "M0 用到的送礼档也按此处理。",
           "- 读取者只看一层（读取者所在的具名条目本身是否出现在 M0）；`gameplay/mainline_choices.lua` 是本结果的清单。",
           "", f"## 带选项的对白（{len(rows)} 句）", "",
           "| 对白 | 选项所在 | 结果被谁读取（文件:行 → 所在条目） | 主线读取 | 判定 |", "| --- | --- | --- | --- | --- |"]
    for choice, where, readers, hits, is_main in rows:
        reader_text = "<br>".join(f"{w} → {' / '.join(enc[:3]) or '—'}" for w, enc in readers) or "无"
        hit_text = "<br>".join(f"{w}" for w, _ in hits) or "无"
        out.append(f"| `{choice}` | {where} | {reader_text} | {hit_text} | {'**主线：投票**' if is_main else '交互者自选'} |")
    out += ["", f"主线选择共 {len(mainline)} 句：{', '.join(f'`{c}`' for c in mainline) or '无'}。", "",
            f"## M0 用到的送礼档位（{len(gifts)} 个）", "",
            "前置档 = 原版 `NarrativeData.<NPC>.GiftTextLinePriorities` 里排在它前面的送礼进程事件（原版送礼按此顺序推进，"
            "不含 Decline），加上它自己的需求经 `TextLinesRecord` 点名的同角色档位。", "",
            "| 档位 | 定义 | 前置档 |",
            "| --- | --- | --- |"]
    for gift, where, chain in gifts:
        out.append(f"| `{gift}` | {where} | {', '.join(f'`{c}`' for c in chain) or '无'} |")
    out += ["", "## 主线事件写下的随席记录（D064/D066）", "",
            "- 主线送礼档：`TextLinesRecord[档]`（NarrativeLogic.lua:356）、`GiftRecord[NPC]`（GiftLogic.lua:206-212）、"
            "`GiftTextLinesOrderRecord[NPC]`（229-230）随席（D064）。离线席重新入座时由 perseat 补写给该席（台账见 `docs/dialogue.md`），不扣资源。",
            "- 主线对白：只写世界记录（`TextLinesRecord`、选项的 `TextLinesChoiceRecord`），没有随席部分。",
            "", f"## 主线对白（M0 读取其 TextLinesRecord，{len(dialogues)} 句）", "", "| 对白 | 定义 |", "| --- | --- |"]
    for name, where in dialogues:
        out.append(f"| `{name}` | {where} |")
    if flashback_end:
        out += ["", f"## 闪回结束对白（D089：调用 `ConcludeFlashback`，{len(flashback_end)} 句）", "", "| 对白 | 调用位置 |", "| --- | --- |"]
        for name, where in flashback_end:
            out.append(f"| `{name}` | {where} |")
    return "\n".join(out) + "\n"


def render_lua(mainline, gifts, dialogues=(), flashback_end=()):
    lines = ["-- Main story dialogue choices and gift tiers (D063/D064). Generated by",
             "-- tools/research/choice_gates.py from the installed stock scripts and",
             "-- docs/research/milestone-transitions.md; do not edit by hand.",
             "-- choices: textLines whose choice result a main story gate reads (voted, D057).",
             "-- gifts: gift tiers M0 needs, with their earlier tiers (shared dialogue, D064).",
             "-- dialogues: textLines whose TextLinesRecord M0 reads, or that call ConcludeFlashback (D066/D089).",
             "-- flashbackEnd: textLines whose lines call ConcludeFlashback (D089: ends the flashback hub map).",
             "-- perSeat: the records of a main story event that are per seat (D064 gifts; GiftLogic.lua",
             "-- 206-212, 229-230, NarrativeLogic.lua 356): a seat offline at the event gets them on its return (D066).",
             "return {", "  choices = {"]
    lines += [f"    {c} = true," for c in mainline]
    lines += ["  },", "  gifts = {"]
    for gift, _, chain in gifts:
        lines.append(f"    {gift} = {{ {', '.join(repr(c).replace(chr(39), chr(34)) for c in chain)} }},")
    lines += ["  },", "  perSeat = {", '    gift = { "TextLinesRecord", "GiftRecord", "GiftTextLinesOrderRecord" },',
              "    dialogue = {},", "  },", "  dialogues = {"]
    lines += [f"    {name} = true," for name, _ in dialogues]
    lines += ["  },", "  flashbackEnd = {"]
    lines += [f"    {name} = true," for name, _ in flashback_end]
    lines += ["  },", "}"]
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--scripts", default=os.environ.get("H2T_GAME_SCRIPTS") or str(DEFAULT_SCRIPTS))
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    scripts = Path(a.scripts)
    if not scripts.is_dir():
        print(f"no scripts at {scripts}", file=sys.stderr)
        return 2
    rows, mainline, gifts, dialogues, flashback_end = build(scripts)
    doc, lua = render_doc(rows, mainline, gifts, dialogues, flashback_end), render_lua(mainline, gifts, dialogues, flashback_end)
    if a.check:
        same = OUT_DOC.read_text(encoding="utf-8") == doc and OUT_LUA.read_text(encoding="utf-8") == lua
        print("up to date" if same else "stale: run tools/research/choice_gates.py")
        return 0 if same else 1
    OUT_DOC.write_text(doc, encoding="utf-8", newline="\n")
    OUT_LUA.write_text(lua, encoding="utf-8", newline="\n")
    print(f"{len(rows)} choice lines, {len(mainline)} main story; {len(gifts)} M0 gift tiers; {len(dialogues)} main story dialogues; {len(flashback_end)} flashback end")
    return 0


if __name__ == "__main__":
    sys.exit(main())
