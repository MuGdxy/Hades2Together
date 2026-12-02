"""Build the synchronisation compute graph (D070/D071) as graph.json.

Usage:
    python tools/research/sync_graph.py [--partition <seat_state.tsv>]
                                        [--trace <trace.json> ...]
                                        [--out <graph.json> | --site <dir>]
                                        [--check <graph.json>]

Inputs (format: docs/research/sync-graph.md):
  --partition  the partition table (perseat: tools/research/seat_state.tsv);
               one row per table+key, key '*' is the table default.
  --trace      one or more trace files (perseat's R/W tracer, hub's A-E
               interactions): {"source", "actions": [...], "barriers": [...]}.
With neither given, the hand-annotated sample next to this file is used
(tools/research/sync_graph/sample_partition.tsv + sample_trace.json) and
every node and edge is marked sample=true.

--site <dir> writes <dir>/graph.json and copies the page graph.html next to it.
--check validates an existing graph.json and exits non-zero on errors.

Output: graph.json with nodes (action/state/sync) and edges
(read/write/barrier/conflict); every action's class is derived from its
write set and validated:
  all writes personal/derived           -> 1
  some world write, none exclusive      -> 2
  some exclusive (or unclassified) write -> 3
Conflict edges join two actions that touch the same exclusive (or
unclassified) world state, at least one of them writing it (D071).
"""
from __future__ import annotations

import argparse
import csv
import datetime as _dt
import json
import shutil
import sys
from itertools import combinations
from pathlib import Path

HERE = Path(__file__).resolve().parent
SAMPLE_PARTITION = HERE / "sync_graph" / "sample_partition.tsv"
SAMPLE_TRACE = HERE / "sync_graph" / "sample_trace.json"
PAGE = HERE / "sync_graph" / "graph.html"

PARTS = ("personal", "world", "derived", "unknown")
MERGES = ("sum", "union", "max", "once", "exclusive")
COMMUTATIVE = ("sum", "union", "max", "once")
NODE_KINDS = ("action", "state", "sync")
EDGE_KINDS = ("read", "write", "barrier", "conflict")
EDGE_ENDS = {
    "read": ("state", "action"),
    "write": ("action", "state"),
    "barrier": ("sync", "action"),
    "conflict": ("action", "action"),
}
PART_LABEL = {"personal": "本席个人", "world": "世界", "derived": "派生", "unknown": "未分类"}
MERGE_LABEL = {
    "sum": "相加（sum）", "union": "集合并（union）", "max": "取最大（max）",
    "once": "一次性标记（once）", "exclusive": "互斥（exclusive）",
}
PENDING_SERIAL = "待补：缺少可串行化理由（D071）"


class GraphError(ValueError):
    pass


# ---------------------------------------------------------------- inputs

def load_partition(path: Path) -> dict[tuple[str, str], dict]:
    """Rows keyed by (table, key); key '*' is the table default."""
    rows: dict[tuple[str, str], dict] = {}
    with open(path, encoding="utf-8", newline="") as f:
        for i, row in enumerate(csv.DictReader(f, delimiter="\t"), start=2):
            table, key = (row.get("table") or "").strip(), (row.get("key") or "").strip() or "*"
            part = (row.get("part") or "").strip()
            merge = (row.get("merge") or "").strip()
            if not table:
                continue
            if part not in PARTS:
                raise GraphError(f"{path}:{i}: part {part!r} not in {PARTS}")
            if part == "world" and merge not in MERGES:
                raise GraphError(f"{path}:{i}: world key {table}.{key} needs merge in {MERGES}")
            if part != "world" and merge:
                raise GraphError(f"{path}:{i}: {part} key {table}.{key} must not have a merge")
            rows[(table, key)] = {
                "part": part, "merge": merge or None,
                "of": (row.get("of") or "").strip(),
                "where": (row.get("where") or "").strip(),
                "why": (row.get("why") or "").strip(),
            }
    return rows


def resolve(partition: dict, table: str, key: str) -> dict | None:
    return partition.get((table, key)) or partition.get((table, "*"))


def state_id(table: str, key: str) -> str:
    return f"state:{table}.{key}"


def class_of(parts_merges: list[tuple[str, str | None]]) -> int:
    """D070: class from the write set's (part, merge) pairs."""
    world = [(p, m) for p, m in parts_merges if p in ("world", "unknown")]
    if not world:
        return 1
    if any(p == "unknown" or m == "exclusive" for p, m in world):
        return 3
    return 2


def is_exclusive(node: dict) -> bool:
    return node.get("partition") == "unknown" or (
        node.get("partition") == "world" and node.get("merge") == "exclusive")


# ---------------------------------------------------------------- build

def build(partition: dict, traces: list[dict], sample: bool = False) -> dict:
    nodes: dict[str, dict] = {}
    edges: list[dict] = []
    sources = []

    def state_node(table: str, key: str, item: dict, area: str) -> dict:
        sid = state_id(table, key)
        row = resolve(partition, table, key)
        part = item.get("part") or (row["part"] if row else "unknown")
        merge = item.get("merge") or (row["merge"] if row else None)
        if part == "world" and not merge:
            merge = "exclusive"  # a world key without a declared merge is not commutative
        if part != "world":
            merge = None
        node = nodes.get(sid)
        if node is None:
            if row:
                desc = row["why"] or f"{PART_LABEL[part]}键"
            else:
                desc = "分区表里没有这个键（未分类）：按最保守的互斥世界键处理，需 perseat 补充分区。"
            node = nodes[sid] = {
                "id": sid, "kind": "state",
                "label": key if key != "*" else table.split(".")[-1],
                "table": table, "key": key,
                "desc": desc,
                "partition": part, "merge": merge,
                "where": (row or {}).get("where", ""),
                "of": (row or {}).get("of", ""),
                "areas": [], "source": "分区表" if row else "未分类",
                "sample": sample,
            }
        elif node["partition"] != part or node["merge"] != merge:
            raise GraphError(f"{sid}: conflicting partition {node['partition']}/{node['merge']} vs {part}/{merge}")
        if area not in node["areas"]:
            node["areas"].append(area)
        return node

    action_names: dict[str, str] = {}
    for trace in traces:
        src = trace.get("source") or "未注明来源"
        tsample = sample or bool(trace.get("sample"))
        sources.append({"source": src, "sample": tsample,
                        "actions": len(trace.get("actions", [])),
                        "barriers": len(trace.get("barriers", []))})
        for a in trace.get("actions", []):
            name = a["name"]
            aid = f"action:{name}"
            if aid in nodes:
                raise GraphError(f"duplicate action {name}")
            area = a.get("area") or "unknown"
            wpm = []
            node = {
                "id": aid, "kind": "action", "name": name,
                "label": a.get("label") or name,
                "desc": a.get("desc", ""),
                "where": a.get("where", ""),
                "area": area, "group": a.get("group", ""),
                "why": a.get("why", ""),
                "serial": a.get("serial") or PENDING_SERIAL,
                "serial_pending": not a.get("serial"),
                "source": src, "sample": tsample,
            }
            nodes[aid] = node
            action_names[name] = aid
            for kind in ("read", "write"):
                for it in a.get(kind + "s", []):
                    table, key = it["table"], it.get("key") or "*"
                    st = state_node(table, key, it, area)
                    if kind == "write":
                        wpm.append((st["partition"], st["merge"]))
                    eid = f"{kind}:{name}:{table}.{key}"
                    edges.append({
                        "id": eid, "kind": kind,
                        "from": st["id"] if kind == "read" else aid,
                        "to": aid if kind == "read" else st["id"],
                        "desc": edge_desc(kind, it, st),
                        "merge": st["merge"],
                        "sample": tsample,
                    })
            cls = class_of(wpm)
            declared = a.get("class")
            if declared is not None and int(declared) != cls:
                raise GraphError(f"action {name}: declared class {declared} but write set gives {cls}")
            node["class"] = cls
            node["class_reason"] = class_reason(cls, wpm)
        for b in trace.get("barriers", []):
            sid = f"sync:{b['name']}"
            node = nodes.setdefault(sid, {
                "id": sid, "kind": "sync", "name": b["name"],
                "label": b.get("label") or b["name"], "desc": b.get("desc", ""),
                "where": b.get("where", ""), "source": src, "sample": tsample,
            })
            for an in b.get("actions", []):
                edges.append({"id": f"barrier:{b['name']}:{an}", "kind": "barrier",
                              "from": sid, "to": f"action:{an}",
                              "desc": f"“{node['label']}”屏障：此行为在同步点内由权威执行（或其结果在此被归约），屏障前后的所有行为按屏障排序。",
                              "merge": None, "sample": tsample})

    edges.extend(conflict_edges(nodes, edges))
    graph = {
        "version": 1,
        "meta": {
            "title": "同步计算图（D070/D071）",
            "generated": _dt.datetime.now().astimezone().isoformat(timespec="seconds"),
            "sample": sample or any(s["sample"] for s in sources),
            "sources": sources,
            "counts": {k: sum(1 for n in nodes.values() if n["kind"] == k) for k in NODE_KINDS}
            | {"edges": len(edges)},
        },
        "nodes": list(nodes.values()),
        "edges": edges,
    }
    errors = validate(graph)
    if errors:
        raise GraphError("\n".join(errors))
    return graph


def edge_desc(kind: str, item: dict, st: dict) -> str:
    what = item.get("note") or ("读" if kind == "read" else "写") + f" {st['table']}.{st['key']}"
    part = st["partition"]
    if kind == "read":
        if is_exclusive(st):
            tail = "读的是互斥世界键：与他席对此键的写构成读-写冲突，提交时需校验读版本（或持租约）。"
        elif part == "world":
            tail = f"读可交换世界键（{MERGE_LABEL[st['merge']]}）：并发写只会单调合并，读到较旧值相当于串行在那次写之前。"
        else:
            tail = f"读{PART_LABEL[part]}键，不影响分类。"
    else:
        if part in ("personal", "derived"):
            tail = f"写{PART_LABEL[part]}键：只有本席写，不影响分类（仍可为 1 类）。"
        elif part == "unknown":
            tail = "写未分类键：按互斥世界键处理 → 3 类。"
        elif st["merge"] == "exclusive":
            tail = "写互斥世界键 → 3 类（需读版本校验或租约）。"
        else:
            tail = f"写世界键，合并为{MERGE_LABEL[st['merge']]}，可交换 → 至少 2 类。"
    return f"{what}。{tail}"


def class_reason(cls: int, wpm: list) -> str:
    if cls == 1:
        return "写集全部落在本席个人/派生分区 → 1 类：本地立即执行。"
    merges = sorted({m or "未分类" for p, m in wpm if p in ("world", "unknown")})
    if cls == 2:
        return f"写集含世界键，合并算子均可交换（{', '.join(merges)}）→ 2 类：本地执行，增量由权威按合并算子归约。"
    return f"写集含互斥或未分类世界键（{', '.join(merges)}）→ 3 类：乐观提交校验读版本，或先取租约。"


def conflict_edges(nodes: dict, edges: list) -> list:
    """D071: action pairs touching the same exclusive world state, one writing it."""
    touch: dict[str, dict[str, set]] = {}
    for e in edges:
        if e["kind"] == "read":
            st, act = e["from"], e["to"]
        elif e["kind"] == "write":
            act, st = e["from"], e["to"]
        else:
            continue
        if not is_exclusive(nodes[st]):
            continue
        touch.setdefault(act, {}).setdefault(st, set()).add(e["kind"])
    for act, m in touch.items():  # same action on two seats
        selfc = sorted(st for st, ks in m.items() if "write" in ks)
        if selfc:
            nodes[act]["self_conflict"] = selfc
    out = []
    for a, b in combinations(sorted(touch), 2):
        items = []
        for st in sorted(set(touch[a]) & set(touch[b])):
            ka, kb = touch[a][st], touch[b][st]
            if "write" in ka and "write" in kb:
                items.append((st, "写-写"))
            elif "write" in ka or "write" in kb:
                items.append((st, "读-写"))
        if not items:
            continue
        keys = "；".join(f"{nodes[s]['table']}.{nodes[s]['key']}（{t}）" for s, t in items)
        out.append({
            "id": f"conflict:{a[7:]}:{b[7:]}", "kind": "conflict", "from": a, "to": b,
            "desc": f"两个行为在互斥世界键上冲突：{keys}。可串行化要求它们按读版本校验/租约排出先后，不能各自本地直接生效。",
            "merge": "exclusive", "states": [s for s, _ in items],
            "types": sorted({t for _, t in items}),
            "sample": nodes[a].get("sample") or nodes[b].get("sample"),
        })
    return out


# ---------------------------------------------------------------- validate

def validate(graph: dict) -> list[str]:
    errs = []
    nodes = graph.get("nodes")
    edges = graph.get("edges")
    if not isinstance(nodes, list) or not isinstance(edges, list):
        return ["graph needs nodes[] and edges[]"]
    by_id = {}
    for n in nodes:
        nid = n.get("id")
        if not nid or nid in by_id:
            errs.append(f"node id missing or duplicate: {nid!r}")
            continue
        by_id[nid] = n
        kind = n.get("kind")
        if kind not in NODE_KINDS:
            errs.append(f"{nid}: kind {kind!r}")
            continue
        for f in ("label", "desc", "source"):
            if not isinstance(n.get(f), str):
                errs.append(f"{nid}: {f} must be a string")
        if kind == "action":
            if n.get("class") not in (1, 2, 3):
                errs.append(f"{nid}: class {n.get('class')!r}")
            if not n.get("area"):
                errs.append(f"{nid}: area missing")
            if not n.get("serial"):
                errs.append(f"{nid}: serial missing")
        elif kind == "state":
            p, m = n.get("partition"), n.get("merge")
            if p not in PARTS:
                errs.append(f"{nid}: partition {p!r}")
            if p == "world" and m not in MERGES:
                errs.append(f"{nid}: world state needs merge, got {m!r}")
            if p != "world" and m is not None:
                errs.append(f"{nid}: {p} state must not have merge")
    writes: dict[str, list] = {n["id"]: [] for n in nodes if n.get("kind") == "action"}
    eids = set()
    for e in edges:
        eid = e.get("id")
        if not eid or eid in eids:
            errs.append(f"edge id missing or duplicate: {eid!r}")
        eids.add(eid)
        kind = e.get("kind")
        if kind not in EDGE_KINDS:
            errs.append(f"{eid}: kind {kind!r}")
            continue
        a, b = by_id.get(e.get("from")), by_id.get(e.get("to"))
        if a is None or b is None:
            errs.append(f"{eid}: endpoint missing ({e.get('from')} -> {e.get('to')})")
            continue
        if (a["kind"], b["kind"]) != EDGE_ENDS[kind]:
            errs.append(f"{eid}: {kind} edge joins {a['kind']}->{b['kind']}")
        if not isinstance(e.get("desc"), str) or not e["desc"]:
            errs.append(f"{eid}: desc missing")
        if kind == "write":
            writes[a["id"]].append((b.get("partition"), b.get("merge")))
            if e.get("merge") != b.get("merge"):
                errs.append(f"{eid}: merge {e.get('merge')!r} != state merge {b.get('merge')!r}")
    for aid, wpm in writes.items():
        want = class_of(wpm)
        if by_id[aid].get("class") != want:
            errs.append(f"{aid}: class {by_id[aid].get('class')} but write set gives {want}")
    return errs


# ---------------------------------------------------------------- main

def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--partition", type=Path)
    ap.add_argument("--trace", type=Path, action="append", default=[])
    ap.add_argument("--out", type=Path, default=Path("graph.json"))
    ap.add_argument("--site", type=Path, help="write graph.json and copy graph.html into this page directory")
    ap.add_argument("--check", type=Path, help="validate an existing graph.json and exit")
    args = ap.parse_args(argv)
    if args.check:
        errs = validate(json.loads(args.check.read_text(encoding="utf-8")))
        for e in errs:
            print("ERROR", e)
        print(f"{args.check}: {'OK' if not errs else f'{len(errs)} errors'}")
        return 1 if errs else 0
    sample = not args.partition and not args.trace
    partition = load_partition(args.partition or SAMPLE_PARTITION)
    traces = [json.loads(p.read_text(encoding="utf-8")) for p in (args.trace or [SAMPLE_TRACE])]
    try:
        graph = build(partition, traces, sample=sample)
    except GraphError as e:
        print(f"ERROR {e}", file=sys.stderr)
        return 1
    if args.site:
        args.site.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(PAGE, args.site / "graph.html")
        args.out = args.site / "graph.json"
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(graph, ensure_ascii=False, indent=1), encoding="utf-8")
    c = graph["meta"]["counts"]
    print(f"wrote {args.out}: {c['action']} actions, {c['state']} states, {c['sync']} sync, "
          f"{c['edges']} edges{' (sample)' if graph['meta']['sample'] else ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
