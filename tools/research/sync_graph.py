"""Build the synchronisation compute graph (D070-D073) as graph.json.

Usage:
    python tools/research/sync_graph.py [--partition <seat_state.tsv>]
                                        [--trace <trace.json> ...]
                                        [--out <graph.json> | --site <dir>]
                                        [--check <graph.json>]

Inputs (format: docs/research/sync-graph.md):
  --partition  the partition table (perseat: tools/research/seat_state.tsv);
               one row per table+key, key '*' is the table default; lookup
               falls back table+key -> table+* -> parent table+* ...
  --trace      one or more trace files (perseat's R/W tracer, hub's A-E
               interactions): {"source", "segments", "actions", "barriers", "fences",
               "violations"}.
  --violations serialcheck output (D076): {"source", "violations": [{kind, nodes,
               edges, desc, trace}]}; kinds: cycle, out_of_bounds_write,
               missing_barrier, uncommitted_visible, other.
Without --partition the sample table next to this file is used; without
--trace the hand-annotated sample trace is (tools/research/sync_graph/);
nodes and edges from the sample trace are marked sample=true.

--site <dir> writes <dir>/graph.json and copies the page graph.html next to it.
--check validates an existing graph.json and exits non-zero on errors.

Output: graph.json with nodes (action/state/sync) and edges
(read/write/barrier/conflict/fence). Every action's class is derived from
the correctness-layer part of its write set and validated (D070):
  all writes personal/derived            -> 1
  some world write, none exclusive       -> 2
  some exclusive (or unclassified) write -> 3
Conflict edges join two actions that reach the same exclusive (or
unclassified) world state, at least one writing it (D071). Segments are
maps/rooms; sync points separate them (D072). Each state carries its reach
(personal / map:<map> / global); display-layer data (D073 visibility) is
kept apart and never affects class or conflicts.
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
LAYERS = ("", "display")
NODE_KINDS = ("action", "state", "sync")
EDGE_KINDS = ("read", "write", "barrier", "conflict", "fence")
EDGE_ENDS = {
    "read": ("state", "action"),
    "write": ("action", "state"),
    "barrier": ("sync", "action"),
    "conflict": ("action", "action"),
    "fence": ("action", "action"),
}
PART_LABEL = {"personal": "本席个人", "world": "世界", "derived": "派生", "unknown": "未分类"}
MERGE_LABEL = {
    "sum": "相加（sum）", "union": "集合并（union）", "max": "取最大（max）",
    "once": "一次性标记（once）", "exclusive": "互斥（exclusive）",
}
PENDING_SERIAL = "待补：缺少可串行化理由（D071）"
# D076 serialcheck: runtime violations found on an execution trace
VIOLATION_KINDS = {
    "cycle": "冲突图成环（不可串行化）",
    "out_of_bounds_write": "越界写（写了 R/W 集或可达范围之外的键）",
    "missing_barrier": "漏屏障（该经同步点的行为没经过）",
    "uncommitted_visible": "未提交可见（读到了未提交的写入）",
    "other": "其他",
}


class GraphError(ValueError):
    pass


def reach_ok(r: str) -> bool:
    return r in ("personal", "global") or (r.startswith("map:") and len(r) > 4)


def reach_label(r: str) -> str:
    if r == "personal":
        return "本席个人"
    if r == "global":
        return "全局世界"
    return f"图内（{r[4:]}）"


# ---------------------------------------------------------------- inputs

def load_partition(path: Path) -> dict[tuple[str, str], dict]:
    """Rows keyed by (table, key); key '*' is the table default.
    Optional columns: reach (personal|map:<map>|global), layer (display), kind (state|effect)."""
    rows: dict[tuple[str, str], dict] = {}
    with open(path, encoding="utf-8", newline="") as f:
        for i, row in enumerate(csv.DictReader(f, delimiter="\t"), start=2):
            def get(k):
                return (row.get(k) or "").strip()
            table, key = normalize(get("table"), get("key") or "*")
            part, merge, reach, layer = get("part"), get("merge"), get("reach"), get("layer")
            if part == "display" or reach == "display":  # perseat's spelling of D073 display data
                layer = "display"
                part = "personal" if part == "display" else part  # only the seat itself writes its display data
                reach = "personal" if reach == "display" else reach
            if not table:
                continue
            if part not in PARTS:
                raise GraphError(f"{path}:{i}: part {part!r} not in {PARTS}")
            if part == "world" and merge not in MERGES:
                raise GraphError(f"{path}:{i}: world key {table}.{key} needs merge in {MERGES}")
            if part != "world" and merge:
                raise GraphError(f"{path}:{i}: {part} key {table}.{key} must not have a merge")
            if reach and not reach_ok(reach):
                raise GraphError(f"{path}:{i}: reach {reach!r}")
            if layer not in LAYERS:
                raise GraphError(f"{path}:{i}: layer {layer!r}")
            rows[(table, key)] = {
                "part": part, "merge": merge or None, "of": get("of"), "where": get("where"),
                "why": get("why"), "reach": reach, "layer": layer, "kind": get("kind"),
            }
    return rows


def normalize(table: str, key: str) -> tuple[str, str]:
    """A top-level scalar is written GameState.X / * (perseat's convention)."""
    if table and "." not in table and key != "*":
        return f"{table}.{key}", "*"
    return table, key


def resolve(partition: dict, table: str, key: str) -> dict | None:
    """table+key, then table+*, then each parent table's *."""
    row = partition.get((table, key))
    t = table
    while row is None and t:
        row = partition.get((t, "*"))
        t = t.rpartition(".")[0]
    return row


def state_id(table: str, key: str) -> str:
    return f"state:{table}.{key}"


def class_of(parts_merges: list[tuple[str, str | None]]) -> int:
    """D070: class from the write set's (part, merge) pairs (correctness layer only)."""
    world = [(p, m) for p, m in parts_merges if p in ("world", "unknown")]
    if not world:
        return 1
    if any(p == "unknown" or m == "exclusive" for p, m in world):
        return 3
    return 2


def is_exclusive(node: dict) -> bool:
    if node.get("layer") == "display":
        return False
    return node.get("partition") == "unknown" or (
        node.get("partition") == "world" and node.get("merge") == "exclusive")


# ---------------------------------------------------------------- build

def build(partition: dict, traces: list[dict], sample: bool = False) -> dict:
    nodes: dict[str, dict] = {}
    edges: list[dict] = []
    sources = []
    segments: dict[str, dict] = {}

    def segment(name, label="", desc="", src="", tsample=False):
        if not name:
            return
        seg = segments.setdefault(name, {"id": name, "label": name, "desc": "", "source": src, "sample": tsample})
        if label and seg["label"] == name:  # the first trace that names a segment keeps its label
            seg["label"] = label
        if desc and not seg["desc"]:
            seg["desc"] = desc

    def state_node(table, key, item, tsample):
        sid = state_id(table, key)
        row = resolve(partition, table, key) or {}
        item = dict(item)
        if item.get("part") == "display" or item.get("reach") == "display":
            item["layer"] = "display"
            item["part"] = "personal" if item.get("part") in ("display", None) else item["part"]
            item["reach"] = "personal" if item.get("reach") in ("display", None) else item["reach"]
        part = item.get("part") or row.get("part") or "unknown"
        merge = item.get("merge") or row.get("merge")
        if part == "world" and not merge:
            merge = "exclusive"  # a world key without a declared merge is not commutative
        if part != "world":
            merge = None
        reach = item.get("reach") or row.get("reach") or ("personal" if part in ("personal", "derived") else "global")
        layer = item.get("layer") or row.get("layer") or ""
        skind = item.get("kind") or row.get("kind") or "state"
        node = nodes.get(sid)
        if node is None:
            if row:
                desc = row["why"] or f"{PART_LABEL[part]}键"
            else:
                desc = "分区表里没有这个键（未分类）：按最保守的互斥世界键处理，需 perseat 补充分区。"
            node = nodes[sid] = {
                "id": sid, "kind": "state",
                "label": key if key != "*" else table.split(".")[-1],
                "table": table, "key": key, "desc": desc,
                "partition": part, "merge": merge, "reach": reach, "layer": layer, "state_kind": skind,
                "where": row.get("where", ""), "of": row.get("of", ""),
                "source": "分区表" if row else "未分类", "sample": tsample,
            }
        else:
            old = (node["partition"], node["merge"], node["reach"], node["layer"])
            if old != (part, merge, reach, layer):
                raise GraphError(f"{sid}: conflicting partition/merge/reach/layer {old} vs {(part, merge, reach, layer)}")
        return node

    for trace in traces:
        src = trace.get("source") or "未注明来源"
        tsample = sample or bool(trace.get("sample"))
        sources.append({"source": src, "sample": tsample,
                        "actions": len(trace.get("actions", [])),
                        "barriers": len(trace.get("barriers", [])),
                        "fences": len(trace.get("fences", []))})
        for s in trace.get("segments", []):
            segment(s["name"], s.get("label", ""), s.get("desc", ""), src, tsample)
        for a in trace.get("actions", []):
            name = a["name"]
            aid = f"action:{name}"
            if aid in nodes:
                raise GraphError(f"duplicate action {name}")
            seg = a.get("segment", "")
            segment(seg, src=src, tsample=tsample)
            wpm = []
            node = nodes[aid] = {
                "id": aid, "kind": "action", "name": name,
                "label": a.get("label") or name, "desc": a.get("desc", ""), "where": a.get("where", ""),
                "area": a.get("area") or "unknown", "segment": seg, "group": a.get("group", ""),
                "why": a.get("why", ""),
                "serial": a.get("serial") or PENDING_SERIAL, "serial_pending": not a.get("serial"),
                "source": src, "sample": tsample,
            }
            if "mem_fence" in a:
                node["mem_fence"] = bool(a["mem_fence"])
                node["mem_fence_role"] = a.get("mem_fence_role") or ("writer" if node["mem_fence"] else "none")
                if a.get("mem_fence_keys"):
                    node["mem_fence_keys"] = list(a["mem_fence_keys"])
            for kind in ("read", "write"):
                for it in a.get(kind + "s", []):
                    table, key = normalize(it["table"], it.get("key") or "*")
                    st = state_node(table, key, it, tsample)
                    if kind == "write" and st["layer"] != "display":
                        wpm.append((st["partition"], st["merge"]))
                    edges.append({
                        "id": f"{kind}:{name}:{table}.{key}", "kind": kind,
                        "from": st["id"] if kind == "read" else aid,
                        "to": aid if kind == "read" else st["id"],
                        "desc": edge_desc(kind, it, st),
                        "merge": st["merge"], "layer": st["layer"], "sample": tsample,
                    })
            cls = class_of(wpm)
            declared = a.get("class")
            if declared is not None and int(declared) != cls:
                raise GraphError(f"action {name}: declared class {declared} but write set gives {cls}")
            node["class"] = cls
            node["class_reason"] = class_reason(cls, wpm)
        for b in trace.get("barriers", []):
            sid = f"sync:{b['name']}"
            segs = list(b.get("segments", []))
            for s in segs:
                segment(s, src=src, tsample=tsample)
            node = nodes.setdefault(sid, {
                "id": sid, "kind": "sync", "name": b["name"],
                "label": b.get("label") or b["name"], "desc": b.get("desc", ""),
                "where": b.get("where", ""), "segments": segs, "source": src, "sample": tsample,
            })
            for an in b.get("actions", []):
                edges.append({"id": f"barrier:{b['name']}:{an}", "kind": "barrier",
                              "from": sid, "to": f"action:{an}",
                              "desc": f"“{node['label']}”屏障：此行为在同步点内由权威执行（或其结果在此被归约），屏障前后的所有行为按屏障排序。",
                              "merge": None, "layer": "", "sample": tsample})
        for fz in trace.get("fences", []):
            table, key = normalize(fz["table"], fz.get("key") or "*")
            fe = {
                "id": f"fence:{fz['from']}:{fz['to']}:{table}.{key}", "kind": "fence",
                "from": f"action:{fz['from']}", "to": f"action:{fz['to']}",
                "desc": fz.get("note") or (f"写后读依赖（屏障点）：{fz['from']} 写下 {table}.{key}，{fz['to']} 随后读它且结果受其影响，"
                                           "二者必须按此先后执行（D071 补充）。"),
                "merge": None, "layer": "", "table": table, "key": key, "sample": tsample,
            }
            if fz.get("mem_fence"):
                fe["mem_fence"] = True
            edges.append(fe)

    edges.extend(conflict_edges(nodes, edges))
    seg_list = order_segments(list(segments.values()), [n for n in nodes.values() if n["kind"] == "sync"])
    for s in seg_list:
        s["actions"] = sum(1 for n in nodes.values() if n["kind"] == "action" and n["segment"] == s["id"])
    graph = {
        "version": 2,
        "meta": {
            "title": "同步计算图（D070–D073）",
            "generated": _dt.datetime.now().astimezone().isoformat(timespec="seconds"),
            "sample": any(s["sample"] for s in sources),
            "sources": sources,
            "segments": seg_list,
            "counts": {k: sum(1 for n in nodes.values() if n["kind"] == k) for k in NODE_KINDS}
            | {"edges": len(edges)},
        },
        "nodes": list(nodes.values()),
        "edges": edges,
    }
    graph["violations"] = []
    for trace in traces:
        for v in trace.get("violations", []):
            add_violation(graph, v, trace.get("source") or "未注明来源", sample or bool(trace.get("sample")))
    graph["meta"]["counts"]["violations"] = len(graph["violations"])
    errors = validate(graph)
    if errors:
        raise GraphError("\n".join(errors))
    return graph


def add_violation(graph: dict, v: dict, src: str, sample: bool = False) -> None:
    """Append one D076 violation; nodes may be action names or node ids, edges are edge ids."""
    graph["violations"].append({
        "id": v.get("id") or f"violation:{len(graph['violations']) + 1}",
        "kind": v.get("kind", "other"),
        "nodes": [n if ":" in n else f"action:{n}" for n in v.get("nodes", [])],
        "edges": list(v.get("edges", [])),
        "desc": v.get("desc", ""), "trace": list(v.get("trace", [])),
        "source": v.get("source") or src, "sample": bool(v.get("sample", sample)),
    })


def order_segments(segs: list, syncs: list) -> list:
    """D072: a sync point listing [A, B] puts B right after A; otherwise input order."""
    after: dict[str, list] = {}
    for n in syncs:
        ss = n.get("segments", [])
        for a, b in zip(ss, ss[1:]):
            after.setdefault(a, []).append(b)
    has_pred = {b for v in after.values() for b in v}
    by_id = {s["id"]: s for s in segs}
    out, seen = [], set()

    def walk(sid):
        while sid in by_id and sid not in seen:
            seen.add(sid)
            out.append(by_id[sid])
            nxt = [b for b in after.get(sid, []) if b not in seen]
            for b in nxt[1:]:
                walk(b)
            sid = nxt[0] if nxt else None

    for s in segs:  # chain heads first, in input order
        if s["id"] not in has_pred:
            walk(s["id"])
    for s in segs:  # then anything left (cycles)
        walk(s["id"])
    return out


def edge_desc(kind: str, item: dict, st: dict) -> str:
    what = item.get("note") or ("读" if kind == "read" else "写") + f" {st['table']}.{st['key']}"
    part = st["partition"]
    if st["layer"] == "display":
        return f"{what}。显示数据（D073 可见性）：只影响别人看到什么，可最终一致，不参与分类与冲突判定。"
    if kind == "read":
        if is_exclusive(st):
            tail = "读的是互斥世界键：与能到达此键的他席写构成读-写冲突，提交时需校验读版本（或持租约）。"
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
    return f"{what}。{tail}可达范围：{reach_label(st['reach'])}。"


def class_reason(cls: int, wpm: list) -> str:
    if cls == 1:
        return "写集全部落在本席个人/派生分区 → 1 类：本地立即执行。"
    merges = sorted({m or "未分类" for p, m in wpm if p in ("world", "unknown")})
    if cls == 2:
        return f"写集含世界键，合并算子均可交换（{', '.join(merges)}）→ 2 类：本地执行，增量由权威按合并算子归约。"
    return f"写集含互斥或未分类世界键（{', '.join(merges)}）→ 3 类：乐观提交校验读版本，或先取租约。"


def conflict_edges(nodes: dict, edges: list) -> list:
    """D071/D073: action pairs reaching the same exclusive world state, one writing it."""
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
    for act, m in touch.items():  # the same action on two seats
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
        keys = "；".join(f"{nodes[s]['table']}.{nodes[s]['key']}（{t}，{reach_label(nodes[s]['reach'])}）" for s, t in items)
        out.append({
            "id": f"conflict:{a[7:]}:{b[7:]}", "kind": "conflict", "from": a, "to": b,
            "desc": f"两个行为能到达同一互斥世界键并冲突：{keys}。可串行化要求它们按读版本校验/租约排出先后，不能各自本地直接生效。",
            "merge": "exclusive", "layer": "", "states": [s for s, _ in items],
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
    segs = {s.get("id") for s in graph.get("meta", {}).get("segments", [])}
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
            if n.get("segment") and n["segment"] not in segs:
                errs.append(f"{nid}: segment {n['segment']!r} not in meta.segments")
        elif kind == "state":
            p, m = n.get("partition"), n.get("merge")
            if p not in PARTS:
                errs.append(f"{nid}: partition {p!r}")
            if p == "world" and m not in MERGES:
                errs.append(f"{nid}: world state needs merge, got {m!r}")
            if p != "world" and m is not None:
                errs.append(f"{nid}: {p} state must not have merge")
            if not reach_ok(n.get("reach", "")):
                errs.append(f"{nid}: reach {n.get('reach')!r}")
            if n.get("layer", "") not in LAYERS:
                errs.append(f"{nid}: layer {n.get('layer')!r}")
        elif kind == "sync":
            for s in n.get("segments", []):
                if s not in segs:
                    errs.append(f"{nid}: segment {s!r} not in meta.segments")
    writes: dict[str, list] = {n["id"]: [] for n in nodes if n.get("kind") == "action"}
    # D076: an edge a serialcheck out_of_bounds_write violation names is the
    # reported finding itself, not a malformed graph
    oob = {e for v in graph.get("violations", []) if v.get("kind") == "out_of_bounds_write" for e in v.get("edges", [])}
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
            continue
        if not isinstance(e.get("desc"), str) or not e["desc"]:
            errs.append(f"{eid}: desc missing")
        if kind in ("read", "write"):
            act, st = (b, a) if kind == "read" else (a, b)
            r = st.get("reach", "")
            if r.startswith("map:") and act.get("segment") != r[4:] and eid not in oob:
                errs.append(f"{eid}: {st['id']} is reachable only in {r[4:]}, "
                            f"but {act['id']} is in segment {act.get('segment')!r} (D073)")
            if e.get("merge") != st.get("merge"):
                errs.append(f"{eid}: merge {e.get('merge')!r} != state merge {st.get('merge')!r}")
            if kind == "write" and st.get("layer") != "display":
                writes[act["id"]].append((st.get("partition"), st.get("merge")))
    for aid, wpm in writes.items():
        want = class_of(wpm)
        if by_id[aid].get("class") != want:
            errs.append(f"{aid}: class {by_id[aid].get('class')} but write set gives {want}")
    vids = set()
    for v in graph.get("violations", []):
        vid = v.get("id")
        if not vid or vid in vids:
            errs.append(f"violation id missing or duplicate: {vid!r}")
        vids.add(vid)
        if v.get("kind") not in VIOLATION_KINDS:
            errs.append(f"{vid}: kind {v.get('kind')!r} not in {tuple(VIOLATION_KINDS)}")
        for n in v.get("nodes", []):
            if n not in by_id:
                errs.append(f"{vid}: node {n} not in graph")
        for e in v.get("edges", []):
            if e not in eids:
                errs.append(f"{vid}: edge {e} not in graph")
        if not v.get("desc"):
            errs.append(f"{vid}: desc missing")
        if not isinstance(v.get("trace"), list):
            errs.append(f"{vid}: trace must be a list")
    return errs


# ---------------------------------------------------------------- main

def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--partition", type=Path)
    ap.add_argument("--trace", type=Path, action="append", default=[])
    ap.add_argument("--violations", type=Path, action="append", default=[],
                    help="serialcheck output {source, violations: [...]} (D076)")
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
    try:
        partition = load_partition(args.partition or SAMPLE_PARTITION)
        traces = [json.loads(p.read_text(encoding="utf-8")) for p in (args.trace or [SAMPLE_TRACE])]
        extra = [json.loads(p.read_text(encoding="utf-8")) for p in args.violations]
        extra = [{"source": v.get("source", ""), "sample": v.get("sample", False), "violations": v.get("violations", [])} for v in extra]
        graph = build(partition, traces + extra, sample=not args.trace)
        graph["meta"]["partition"] = {
            "path": args.partition.as_posix() if args.partition else "tools/research/sync_graph/sample_partition.tsv",
            "rows": len(partition), "sample": not args.partition}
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
