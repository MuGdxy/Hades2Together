"""Serializability checker over runtime execution traces (D071, D073, D074, D076).

Usage:
    python tools/research/serialcheck.py <serialtrace.json> ... --run <label>
        [--partition tools/research/seat_state.tsv]
        [--trace-out <graph trace.json>] [--violations-out <violations.json>]
        [--report <report.md>] [--expect <kind>[,<kind>...]] [--coarse N]

Input: one runtime trace per process of one run (the authority's and each
guest's), written by the test package's recorder (tools/testpkg/serialtrace.lua;
format: docs/research/serialcheck.md). Each traced action carries its seat,
segment (map), the keys it read with the version it saw, the keys it wrote
with the version it overwrote and the old/new values, and on the authority its
commit position (the serial order the authority executed in).

The checker builds the multi-version conflict (precedence) graph over the
actions and reports the four D076 violation kinds:
  cycle                the precedence graph has a cycle: not serializable (D071)
  out_of_bounds_write  a write outside the action's reach (D073: a key of one
                       map written from another map, another seat's personal
                       key), a class-1 action writing a world key, a class-2
                       action writing an exclusive key or a commutative key in a
                       non-commutative way (D070), or a non-authority action
                       writing an exclusive world key without a version check
  missing_barrier      a seat read an effect key (unit state) another seat had
                       written and committed earlier without seeing that write,
                       and its own commit was not version-checked (D071 supplement)
  uncommitted_visible  a read of data that was streamed but not committed
                       (D074), or display data read by an action that writes
                       correctness state (D073)

Outputs (graphview formats, docs/research/sync-graph.md): a trace document
(one action node per run/action/seat with its runtime read/write sets, real
fences, the run's barriers) for sync_graph.py --trace, and a violations
document for --violations. Both are validated by building the graph with
sync_graph.build before they are written. Exit status: 0 when the violation
kinds found are exactly the --expect kinds (default: none), else 1.
"""
from __future__ import annotations

import argparse
import json
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sync_graph as sg  # noqa: E402

FORMAT = "h2t-serialtrace"
COMMUTATIVE = ("sum", "union", "max", "once")
AUTHORITY = "authority"
INIT = "init"
KIND_LABEL = sg.VIOLATION_KINDS
PARTIAL_LABEL = {
    "args": "经参数或早先取得的引用访问了追踪不到的表",
    "unit": "读写了其他单位（非本席英雄）的 ActiveEffects 以外字段",
    "iterRoot": "遍历了 GameState/CurrentRun 顶层",
    "scan": "参数扫描出错",
    "long": "长时间运行的任务（AI、跟随循环），超过片段上限后不再记录",
}


class TraceError(ValueError):
    pass


# ---------------------------------------------------------------- loading

def load_traces(paths: list[Path]) -> list[dict]:
    docs = []
    for p in paths:
        d = json.loads(Path(p).read_text(encoding="utf-8"))
        if d.get("format") != FORMAT:
            raise TraceError(f"{p}: format {d.get('format')!r}, want {FORMAT!r}")
        d.setdefault("host", AUTHORITY)
        d.setdefault("actions", [])
        d.setdefault("events", [])
        d["_path"] = str(p)
        docs.append(d)
    hosts = [d["host"] for d in docs]
    if len(set(hosts)) != len(hosts):
        raise TraceError(f"two traces of the same host: {hosts}")
    return docs


class Item:
    """One read or write of an action at the partition's table+key grain."""
    __slots__ = ("op", "table", "key", "part", "merge", "reach", "layer", "kind", "owner", "ref",
                 "old", "new", "uncommitted", "action", "sid", "pos")


class Action:
    __slots__ = ("gid", "host", "id", "seq", "name", "label", "seat", "segment", "room", "declared", "where",
                 "pos", "commit_pos", "checked", "barrier", "reads", "writes", "result", "node", "partial")


def item_info(partition: dict, it: dict) -> dict:
    """Partition data of a traced item: the recorder's (SeatState.classify in game), else the table."""
    out = {k: it.get(k) for k in ("part", "merge", "reach", "layer", "kind")}
    if not out["part"]:
        row = sg.resolve(partition, it["table"], it.get("key") or "*") or {}
        out["part"] = row.get("part") or "unknown"
        out["merge"] = out["merge"] or row.get("merge")
        out["reach"] = out["reach"] or row.get("reach")
        out["layer"] = out["layer"] or row.get("layer")
        out["kind"] = out["kind"] or row.get("kind")
    if out["part"] == "world" and not out["merge"]:
        out["merge"] = "exclusive"
    if out["part"] != "world":
        out["merge"] = None
    if not out["reach"]:
        out["reach"] = "personal" if out["part"] in ("personal", "derived") else "global"
    out["layer"] = out["layer"] or ""
    out["kind"] = out["kind"] or "state"
    return out


def state_key(it: Item) -> str:
    """Identity of a state version chain: personal keys are one per seat."""
    base = f"{it.table}.{it.key}"
    if it.part in ("personal", "derived") or (it.kind == "effect" and it.table.split(".")[0] == "Hero"):
        return f"{base}@{it.owner}"
    return base


def load_actions(docs: list[dict], partition: dict) -> tuple[list[Action], dict]:
    actions: list[Action] = []
    by_gid: dict[str, Action] = {}
    events = {"publish": {}, "uplink": {}, "barrier": [], "install": []}
    for d in docs:
        host = d["host"]
        for raw in d["actions"]:
            a = Action()
            a.host, a.id = host, str(raw["id"])
            a.gid = f"{host}#{a.id}"
            a.seq = raw.get("seq", 0)
            a.name = raw["name"]
            a.label = raw.get("label") or a.name
            a.seat = raw.get("seat")
            a.segment = raw.get("segment") or ""
            a.room = raw.get("room") or ""
            a.declared = raw.get("class")
            a.where = raw.get("where") or ""
            a.pos = raw.get("pos")
            a.commit_pos = raw.get("pos") if host == AUTHORITY else None
            a.checked = bool(raw.get("checked"))
            a.barrier = raw.get("barrier")
            a.result = raw.get("result") or "ok"
            a.partial = sorted(raw.get("partial") or [])
            commit = raw.get("commit")
            if host != AUTHORITY and commit is not None:
                a.commit_pos = commit  # resolved below (a position, or "ver:<seat>:<v>")
            a.reads, a.writes = [], []
            for op in ("read", "write"):
                for r in raw.get(op + "s", []):
                    it = Item()
                    it.op, it.table, it.key = op, r["table"], str(r.get("key") or "*")
                    info = item_info(partition, r)
                    it.part, it.merge, it.reach, it.layer, it.kind = (info[k] for k in ("part", "merge", "reach", "layer", "kind"))
                    it.owner = r.get("owner", a.seat)
                    it.ref = r.get("saw" if op == "read" else "base", INIT)
                    it.old, it.new = r.get("old"), r.get("new")
                    it.uncommitted = bool(r.get("uncommitted"))
                    it.pos = r.get("pos")
                    it.action = a
                    it.sid = state_key(it)
                    (a.reads if op == "read" else a.writes).append(it)
            if a.gid in by_gid:
                raise TraceError(f"duplicate action id {a.gid}")
            by_gid[a.gid] = a
            actions.append(a)
        for e in d["events"]:
            ev = e.get("ev")
            if ev == "publish" and host == AUTHORITY and e.get("seat") is not None:
                events["publish"][(e["seat"], e["v"])] = e["pos"]
            elif ev == "uplink" and host == AUTHORITY:
                events["uplink"][(e["seat"], e["v"])] = e["pos"]
            elif ev == "barrier":
                events["barrier"].append(dict(e, host=host))
            elif ev == "install":
                events["install"].append(dict(e, host=host))
    return actions, {"by_gid": by_gid, **events}


# ---------------------------------------------------------------- versions

class Versions:
    """The version chains of every state key. A version is the write that made
    it (an Item) or INIT (the value before the trace). Refs in the trace:
      "init"            the value before tracing
      "<host>#<id>"     the write of that action
      "pos:<P>"         the authority's state at commit position P
      "ver:<seat>:<v>"  version v the authority streamed to that seat (its
                        publish event names the position)
      "ext:<n>"         a value no traced action wrote (untraced code changed
                        it): a version without a writer
      "upl:<seat>:<v>"  (a guest action's commit) the position at which the
                        authority reduced that seat's uplink version v
    A ver: ref the authority's trace has no publish event for (a version
    streamed before the trace began) is a version without a writer, counted
    in `unresolved`.
    A whole-table read (key "*") of a table traced key by key reads every
    key of it at the position it names."""

    def __init__(self, actions: list[Action], ctx: dict):
        self.ctx = ctx
        self.unresolved = 0
        self.writes_of: dict[tuple[str, str], Item] = {}   # (gid, sid) -> write
        self.chain: dict[str, list[tuple[int, Item]]] = defaultdict(list)  # authority writes by pos
        self.sids_of_table: dict[str, set] = defaultdict(set)
        for a in actions:
            for w in a.writes:
                self.writes_of[(a.gid, w.sid)] = w
                self.sids_of_table[w.table].add(w.sid)
                p = w.pos if w.pos is not None else a.pos
                if a.host == AUTHORITY and p is not None:
                    self.chain[w.sid].append((p, w))
        for lst in self.chain.values():
            lst.sort(key=lambda pw: pw[0])
        for a in actions:  # commit positions of guest actions
            if a.host != AUTHORITY and a.commit_pos is not None:
                a.commit_pos = self.position(a.commit_pos)
        # A guest's uplink batch (Uplink.send) and the authority's reduction of it
        # (Uplink.apply at the batch's commit position) carry the same ops: the
        # authority's write of a key is that batch's write committed, a child of it.
        sends = {(a.seat, a.commit_pos): a for a in actions
                 if a.host != AUTHORITY and a.name == "Uplink.send" and a.commit_pos is not None}
        for a in actions:
            if a.host == AUTHORITY and a.name == "Uplink.apply" and a.pos is not None:
                g = sends.get((a.seat, a.pos))
                for w in a.writes if g else ():
                    if (g.gid, w.sid) in self.writes_of:
                        w.ref = g.gid
        self.children: dict[object, list[Item]] = defaultdict(list)
        for a in actions:
            for w in a.writes:
                self.children[self.version(w.ref, w.sid, w)].append(w)

    def position(self, ref) -> int | None:
        if isinstance(ref, int):
            return ref
        s = str(ref)
        if s.startswith("pos:"):
            return int(s[4:])
        if s.startswith(("ver:", "upl:")):
            kind, seat, v = s.split(":")
            return self.ctx["publish" if kind == "ver" else "uplink"].get((int(seat), int(v)))
        if "#" in s:
            a = self.ctx["by_gid"].get(s)
            return a.commit_pos if a else None
        return None

    def version(self, ref, sid: str, me: Item | None = None):
        """The version (a write Item or (INIT, sid)) a ref names for key sid."""
        s = str(ref) if ref is not None else INIT
        if s == INIT:
            return (INIT, sid)
        if s.startswith("ext:"):
            return ("ext", sid, s)
        if "#" in s and not s.startswith(("pos:", "ver:")):
            w = self.writes_of.get((s, sid))
            if w is None:
                raise TraceError(f"ref {s} for {sid}: that action did not write it")
            return w
        pos = self.position(s)
        if pos is None:
            self.unresolved += 1
            return ("ext", sid, s)
        last = (INIT, sid)
        for p, w in self.chain.get(sid, []):
            if p > pos:
                break
            if me is not None and w is me:
                break
            last = w
        return last

    def descendants(self, v) -> list[Item]:
        out, stack, seen = [], list(self.children.get(v, [])), set()
        while stack:
            w = stack.pop()
            if id(w) in seen:
                continue
            seen.add(id(w))
            out.append(w)
            stack.extend(self.children.get(w, []))
        return out


def writer(v) -> Action | None:
    return v.action if isinstance(v, Item) else None


def read_versions(V: Versions, r: Item) -> list[tuple[str, object]]:
    """(sid, version) pairs a read saw: one, or for a whole-table read at a
    position every key of the table written by anyone."""
    out = [(r.sid, V.version(r.ref, r.sid))]
    if r.key == "*" and str(r.ref).startswith(("pos:", "ver:")):
        for sid in sorted(V.sids_of_table.get(r.table, ())):
            if sid != r.sid and (r.part not in ("personal", "derived") or sid.endswith(f"@{r.owner}")):
                out.append((sid, V.version(r.ref, sid)))
    return out


# ---------------------------------------------------------------- checks

def precedence(actions: list[Action], V: Versions) -> dict[tuple[str, str], list[dict]]:
    """Edges u -> v (u must come before v in any equivalent serial order)."""
    edges: dict[tuple[str, str], list[dict]] = defaultdict(list)

    def add(u: Action, v: Action, typ: str, it: Item, why: str):
        if u is v:
            return
        edges[(u.gid, v.gid)].append({"type": typ, "sid": it.sid, "table": it.table, "key": it.key, "why": why})

    for a in actions:
        blind = {w.sid for w in a.writes if w.merge in COMMUTATIVE}
        for r in a.reads:
            if r.layer == "display" or r.sid in blind:
                continue  # display data is not correctness; a commutative increment reads its own key
            for _, seen in read_versions(V, r):
                w0 = writer(seen)
                if w0 is not None:
                    add(w0, a, "wr", r, f"{a.name} 读到 {w0.name} 写的版本")
                for w in V.descendants(seen):
                    add(a, w.action, "rw", r, f"{a.name} 读的是 {w.action.name} 写之前的版本")
        for w in a.writes:
            if w.layer == "display":
                continue
            prev = V.version(w.ref, w.sid, w)
            p = writer(prev)
            if p is None:
                continue
            pw = V.writes_of.get((p.gid, w.sid))
            if w.merge in COMMUTATIVE and pw is not None and pw.merge in COMMUTATIVE:
                continue  # commutative merges commute (D070-2)
            add(p, a, "ww", w, f"{a.name} 覆盖 {p.name} 的写")
    return edges


def sccs(nodes: list[str], adj: dict[str, set]) -> list[list[str]]:
    index, low, on, stack, out, counter = {}, {}, set(), [], [], [0]
    sys.setrecursionlimit(max(10000, 4 * len(nodes) + 100))

    def strong(v):
        index[v] = low[v] = counter[0]
        counter[0] += 1
        stack.append(v)
        on.add(v)
        for w in sorted(adj.get(v, ())):
            if w not in index:
                strong(w)
                low[v] = min(low[v], low[w])
            elif w in on:
                low[v] = min(low[v], index[w])
        if low[v] == index[v]:
            comp = []
            while True:
                w = stack.pop()
                on.discard(w)
                comp.append(w)
                if w == v:
                    break
            out.append(sorted(comp))

    for v in sorted(nodes):
        if v not in index:
            strong(v)
    return [c for c in out if len(c) > 1]


def cycle_in(comp: list[str], adj: dict[str, set]) -> list[str]:
    """One simple cycle through the component's first node."""
    members, start = set(comp), comp[0]
    prev, queue = {start: None}, [start]
    while queue:
        u = queue.pop(0)
        for w in sorted(adj.get(u, ())):
            if w not in members:
                continue
            if w == start:
                path = [u]
                while prev[path[-1]] is not None:
                    path.append(prev[path[-1]])
                return list(reversed(path))
            if w not in prev:
                prev[w] = u
                queue.append(w)
    return comp


def short(v):
    s = json.dumps(v, ensure_ascii=False) if not isinstance(v, str) else v
    return s if len(s) <= 80 else s[:77] + "..."


def non_commutative(w: Item) -> str | None:
    """Why a write to a commutative key is not of its operator's form (D070-2)."""
    o, n = w.old, w.new
    keys = lambda x: set((x or {}).get("keys", [])) if isinstance(x, dict) else set()  # noqa: E731
    if w.merge == "sum":
        if not (o is None or isinstance(o, (int, float))) or not (n is None or isinstance(n, (int, float))):
            return f"sum 键写成非数值（{short(o)} → {short(n)}）"
    elif w.merge == "max":
        if isinstance(o, (int, float)) and isinstance(n, (int, float)) and n < o:
            return f"max 键变小（{o} → {n}）"
        if isinstance(o, (int, float)) and n is None:
            return f"max 键被清除（{o} → nil）"
    elif w.merge == "union":
        if isinstance(o, dict) and "keys" in o:
            lost = keys(o) - keys(n)
            if lost:
                return f"union 集合删去了成员（{', '.join(sorted(map(str, lost))[:5])}）"
        elif o not in (None, False) and n in (None, False):
            return f"union 标记被撤销（{short(o)} → {short(n)}）"
    elif w.merge == "once":
        if o is not None and n != o:
            return f"once 标记被改写（{short(o)} → {short(n)}）"
    return None


class Checker:
    def __init__(self, actions: list[Action], ctx: dict, run: str):
        self.actions, self.ctx, self.run = actions, ctx, run
        self.V = Versions(actions, ctx)
        self.violations: list[dict] = []

    def step(self, a: Action, op: str, it: Item | None = None, note: str = "", version=None) -> dict:
        s = {"seq": a.seq, "host": a.host, "seat": a.seat, "action": a.node, "op": op}
        if a.pos is not None:
            s["pos"] = a.pos
        if it is not None:
            s["table"], s["key"] = it.table, it.key
            s["version"] = version if version is not None else str(it.ref)
            if op == "write" and (it.old is not None or it.new is not None):
                s["value"] = f"{short(it.old)} → {short(it.new)}"
        if note:
            s["note"] = note
        return s

    def add(self, kind: str, acts: list[Action], items: list[Item], desc: str, trace: list):
        self.violations.append({"kind": kind, "acts": acts, "items": items, "desc": desc, "trace": trace})

    def check(self):
        self.check_cycles()
        self.check_bounds()
        self.check_barriers()
        self.check_visibility()
        return self.violations

    def check_cycles(self):
        edges = precedence(self.actions, self.V)
        self.edges = edges
        adj: dict[str, set] = defaultdict(set)
        for (u, v) in edges:
            adj[u].add(v)
        by = self.ctx["by_gid"]
        for comp in sccs([a.gid for a in self.actions], adj):
            cyc = cycle_in(comp, adj)
            acts = [by[g] for g in comp]
            trace, items = [], []
            for u, v in zip(cyc, cyc[1:] + cyc[:1]):
                for e in edges[(u, v)][:2]:
                    a, b = by[u], by[v]
                    ua, vb = {"wr": ("writes", "reads"), "rw": ("reads", "writes"), "ww": ("writes", "writes")}[e["type"]]
                    it = next((x for x in getattr(a, ua) if x.sid == e["sid"]), None)
                    jt = next((x for x in getattr(b, vb) if x.sid == e["sid"]), None)
                    if it is not None:
                        trace.append(self.step(a, it.op, it, f"{e['type']}：{e['why']}"))
                        items.append(it)
                    if jt is not None:
                        trace.append(self.step(b, jt.op, jt))
                        items.append(jt)
            names = " → ".join(f"{by[g].name}（席{by[g].seat}）" for g in cyc + cyc[:1])
            self.add("cycle", acts, items,
                     f"冲突（优先）图成环：{names}。每条边是写后读、读后写（读到的是对方写之前的版本）或写后写；"
                     "环表示没有任何串行顺序与这次执行等价（D071）。", trace)

    def check_bounds(self):
        for a in self.actions:
            for r in a.reads:  # D073: the read set lies within reach too
                if r.layer != "display" and r.reach.startswith("map:") and a.segment and r.reach[4:] != a.segment:
                    why = f"读了 {r.table}.{r.key}，它只在 {r.reach[4:]} 可达，行为却在 {a.segment}（D073）"
                    self.add("out_of_bounds_write", [a], [r], f"越界访问：{why}。", [self.step(a, "read", r, why)])
            for w in a.writes:
                if w.layer == "display":
                    continue
                why = None
                if w.reach.startswith("map:") and a.segment and w.reach[4:] != a.segment:
                    why = f"{w.table}.{w.key} 只在 {w.reach[4:]} 可达，行为却在 {a.segment}（D073）"
                elif w.part in ("personal", "derived") and w.owner is not None and a.seat is not None and w.owner != a.seat:
                    why = f"写了席 {w.owner} 的个人键 {w.table}.{w.key}，行为属于席 {a.seat}（个人分区只有本席写）"
                elif a.declared == 1 and w.part in ("world", "unknown"):
                    why = f"声明为 1 类（只写本席个人），实际写了世界键 {w.table}.{w.key}（{w.merge or '未分类'}）"
                elif a.declared == 2 and (w.part == "unknown" or w.merge == "exclusive"):
                    why = f"声明为 2 类（可交换），实际写了互斥/未分类世界键 {w.table}.{w.key}"
                elif w.part == "world" and w.merge in COMMUTATIVE and non_commutative(w):
                    why = f"{w.table}.{w.key}：{non_commutative(w)}，不是可交换写法（D070-2）"
                elif a.host != AUTHORITY and (w.part == "unknown" or w.merge == "exclusive") and not a.checked:
                    why = (f"在 {a.host} 本地执行时写了互斥/未分类世界键 {w.table}.{w.key}，"
                           "没有经过权威申请或读版本校验（D070-3）")
                if why:
                    self.add("out_of_bounds_write", [a], [w], f"越界写：{why}。",
                             [self.step(a, "write", w, why)])

    def check_barriers(self):
        """D071 supplement: an effect key written by one seat and read later by
        another must be read after that write (barrier or version check)."""
        for a in self.actions:
            if a.checked or a.commit_pos is None:
                continue
            for r in a.reads:
                if r.kind != "effect" or r.layer == "display":
                    continue
                for w in (x for _, seen in read_versions(self.V, r) for x in self.V.descendants(seen)):
                    b = w.action
                    if b is a or b.seat == a.seat or b.commit_pos is None or b.commit_pos >= a.commit_pos:
                        continue
                    self.add("missing_barrier", [b, a], [w, r],
                             f"漏屏障：席 {b.seat} 的 {b.name} 写下效果键 {w.table}.{w.key} 并在位置 {b.commit_pos} 提交，"
                             f"席 {a.seat} 的 {a.name} 在其后（提交位置 {a.commit_pos}）读这个键却读到写之前的版本，"
                             "中间没有屏障，提交也没校验读版本（D071 补充）。",
                             [self.step(b, "write", w), self.step(a, "read", r, "读到旧版本")])

    def check_visibility(self):
        for a in self.actions:
            judged = [w for w in a.writes if w.layer != "display"]
            for r in a.reads:
                if r.uncommitted:
                    self.add("uncommitted_visible", [a], [r],
                             f"未提交可见：{a.host} 上的 {a.name} 读 {r.table}.{r.key} 时，该值来自已串流但未收到提交标记的版本"
                             "（D074：提交前不可见、不参与计算）。",
                             [self.step(a, "read", r, "未提交的版本")])
                elif r.layer == "display" and judged:
                    self.add("uncommitted_visible", [a], [r],
                             f"显示数据进入判定：{a.name} 读了显示数据 {r.table}.{r.key}，又写了正确性状态"
                             f"（{', '.join(f'{w.table}.{w.key}' for w in judged[:3])}）（D073）。",
                             [self.step(a, "read", r, "显示数据")])


# ---------------------------------------------------------------- graph output

def node_names(actions: list[Action], run: str):
    groups: dict[tuple, list[Action]] = defaultdict(list)
    for a in actions:
        groups[(a.name, a.seat, a.segment)].append(a)
    segs_of: dict[tuple, set] = defaultdict(set)
    for (name, seat, seg) in groups:
        segs_of[(name, seat)].add(seg)
    for (name, seat, seg), acts in groups.items():
        n = f"{run}/{name}@{'s' + str(seat) if seat is not None else 'w'}"
        if len(segs_of[(name, seat)]) > 1:
            n += f"/{seg or '-'}"
        for a in acts:
            a.node = n
    return groups


def graph_items(acts: list[Action], op: str, coarse: int) -> tuple[list[dict], dict]:
    """Unique table+key items of a node; a table touched at more than `coarse`
    keys becomes table+* (the page stays readable). Returns items and the map
    (table, key) -> emitted key."""
    by_table: dict[str, dict[str, Item]] = defaultdict(dict)
    for a in acts:
        for it in (a.reads if op == "read" else a.writes):
            by_table[it.table].setdefault(it.key, it)
    out, keymap = [], {}
    for table, keys in by_table.items():
        if len(keys) > coarse:
            rep = next(iter(keys.values()))
            emitted = {"table": table, "key": "*", "note": f"{'读' if op == 'read' else '写'} {table} 的 {len(keys)} 个键：{', '.join(sorted(keys)[:8])}…"}
            if rep.kind == "effect":
                emitted.update(effect_info(rep))
            out.append(emitted)
            for k in keys:
                keymap[(table, k)] = "*"
            continue
        for k, it in keys.items():
            e = {"table": table, "key": k}
            if it.kind == "effect":
                e.update(effect_info(it))
            if it.layer == "display":
                e["layer"] = "display"
            out.append(e)
            keymap[(table, k)] = k
    return out, keymap


def effect_info(it: Item) -> dict:
    """The same rule as tests/lib/rw_trace.lua classifyItem: the acting seat's
    hero is personal, any other unit is a world exclusive (map-reachable)."""
    if it.table == "Hero" or it.table.startswith("Hero."):
        return {"part": "personal", "reach": "personal", "kind": "effect"}
    return {"part": "world", "merge": "exclusive", "reach": it.reach or "global", "kind": "effect"}


def graph_trace(checker: Checker, run: str, source: str, coarse: int, label: str = "") -> tuple[dict, dict]:
    actions = checker.actions
    groups = node_names(actions, run)
    doc = {"source": source, "sample": False, "segments": [], "actions": [], "barriers": [], "fences": []}
    keymaps: dict[str, dict] = {}
    segs = []
    for (name, seat, seg), acts in sorted(groups.items(), key=lambda kv: min(a.seq for a in kv[1])):
        a0 = acts[0]
        if seg and seg not in segs:
            segs.append(seg)
        reads, rmap = graph_items(acts, "read", coarse)
        writes, wmap = graph_items(acts, "write", coarse)
        keymaps[a0.node] = {"read": rmap, "write": wmap}
        hosts = sorted({a.host for a in acts})
        positions = [a.pos for a in acts if a.pos is not None]
        nviol = sum(1 for v in checker.violations if any(x.node == a0.node for x in v["acts"]))
        partial = sorted({p for a in acts for p in a.partial})
        npartial = sum(1 for a in acts if a.partial)
        desc = (f"运行时轨迹（{run}{'：' + label if label else ''}）：席 {seat if seat is not None else '—'} 在 "
                f"{', '.join(hosts)} 上执行 {len(acts)} 次"
                + (f"，权威提交位置 {min(positions)}–{max(positions)}" if positions else "，未在权威提交")
                + (f"，声明 {a0.declared} 类" if a0.declared else "") + "。"
                + (f"读集不完整（{npartial} 次：{', '.join(PARTIAL_LABEL.get(p, p) for p in partial)}），"
                   "盲区内的读不在冲突图里，无违例不代表这些读无冲突。" if partial else ""))
        serial = ("运行时检查（serialcheck，D076）：多版本冲突图中这些执行不在任何环上，"
                  + ("（读集不完整，见说明）" if partial else "")
                  + ("且未发现越界写、漏屏障或未提交可见。" if not nviol else f"但涉及 {nviol} 条违例，见违例图层。")
                  + ("权威按提交位置串行执行，等价于该串行顺序。" if a0.host == AUTHORITY else
                     "本地执行，按读到的版本与提交位置排入串行顺序。"))
        doc["actions"].append({"name": a0.node, "label": f"{a0.label} · 席{seat}" if seat is not None else a0.label,
                               "desc": desc, "area": "runtime", "segment": seg, "where": a0.where,
                               "group": run, "serial": serial, "reads": reads, "writes": writes})
    doc["segments"] = [{"name": s, "label": s} for s in segs]
    # real fences: a cross-seat read of an effect key that saw the other seat's write
    seen = set()
    for a in actions:
        for r in a.reads:
            if r.kind != "effect":
                continue
            w = writer(checker.V.version(r.ref, r.sid))
            if w is None or w.seat == a.seat or w.node == a.node:
                continue
            k = (w.node, a.node, r.table, r.key)
            if k in seen:
                continue
            seen.add(k)
            doc["fences"].append({"from": w.node, "to": a.node, "table": r.table,
                                  "key": keymaps[a.node]["read"].get((r.table, r.key), r.key),
                                  "note": f"运行时写后读依赖：席 {w.seat} 的 {w.name} 写下 {r.table}.{r.key}，席 {a.seat} 的 {a.name} 随后读到它（D071 补充）。"})
    barriers: dict[str, dict] = {}
    for e in checker.ctx["barrier"]:
        name = f"{run}/{e.get('name', 'barrier')}"
        b = barriers.setdefault(name, {"name": name, "label": e.get("label") or e.get("name", "同步点"),
                                        "desc": e.get("desc") or f"运行时同步点（{run}），权威位置 {e.get('pos')}",
                                        "where": e.get("where", ""), "segments": [], "actions": []})
        for s in e.get("segments", [e.get("segment")] if e.get("segment") else []):
            if s and s not in b["segments"]:
                b["segments"].append(s)
                if s not in segs:
                    segs.append(s)
                    doc["segments"].append({"name": s, "label": s})
    for a in actions:
        if a.barrier:
            name = f"{run}/{a.barrier}"
            if name in barriers and a.node not in barriers[name]["actions"]:
                barriers[name]["actions"].append(a.node)
    doc["barriers"] = list(barriers.values())
    return doc, keymaps


def violation_doc(checker: Checker, run: str, source: str, keymaps: dict, graph: dict | None) -> dict:
    """graph None: only the read/write edges (they exist by construction);
    with the built graph also the conflict edges between the nodes."""
    eids = {e["id"] for e in graph["edges"]} if graph else None
    out = []
    for i, v in enumerate(checker.violations, start=1):
        nodes = []
        for a in v["acts"]:
            if a.node not in nodes:
                nodes.append(a.node)
        edges = []
        for x, y in zip(nodes, nodes[1:] + nodes[:1]):
            if x == y:
                continue
            for cid in (f"conflict:{x}:{y}", f"conflict:{y}:{x}"):
                if eids is not None and cid in eids and cid not in edges:
                    edges.append(cid)
        for it in v["items"]:
            node = it.action.node
            t, k = sg.normalize(it.table, keymaps[node][it.op].get((it.table, it.key), it.key))
            eid = f"{it.op}:{node}:{t}.{k}"
            if (eids is None or eid in eids) and eid not in edges:
                edges.append(eid)
        out.append({"id": f"violation:{run}:{i}", "kind": v["kind"], "nodes": [f"action:{n}" for n in nodes],
                    "edges": edges, "desc": v["desc"], "trace": v["trace"]})
    return {"source": source, "sample": False, "violations": out}


# ---------------------------------------------------------------- report

def report_md(run: str, docs: list[dict], checker: Checker, label: str = "") -> str:
    acts = checker.actions
    lines = [f"# serialcheck：{run}{' — ' + label if label else ''}", ""]
    lines.append("| 进程 | 行为 | 读 | 写 | 截断 |")
    lines.append("| --- | --- | --- | --- | --- |")
    for d in docs:
        mine = [a for a in acts if a.host == d["host"]]
        lines.append(f"| {d['host']} | {len(mine)} | {sum(len(a.reads) for a in mine)} | "
                     f"{sum(len(a.writes) for a in mine)} | {json.dumps(d.get('truncated') or {}, ensure_ascii=False)} |")
    lines.append("")
    n_edges = sum(len(v) for v in checker.edges.values())
    lines.append(f"优先图：{len(acts)} 个行为执行，{len(checker.edges)} 对有边（{n_edges} 条依据）。"
                 + (f"未能解析到权威位置的版本引用 {checker.V.unresolved} 次（追踪开始前串流的版本，按无写者版本处理）。"
                    if checker.V.unresolved else ""))
    counts = defaultdict(int)
    for v in checker.violations:
        counts[v["kind"]] += 1
    lines.append("")
    lines.append("| 违例 | 数量 |")
    lines.append("| --- | --- |")
    for k in ("cycle", "out_of_bounds_write", "missing_barrier", "uncommitted_visible"):
        lines.append(f"| {KIND_LABEL[k]} | {counts.get(k, 0)} |")
    partial = [a for a in acts if a.partial]
    lines.append("")
    lines.append(f"读集不完整的行为（D076 盲区，不能据此断言无违例）：{len(partial)} / {len(acts)}")
    by = defaultdict(int)
    for a in partial:
        by[(a.name, a.seat, ",".join(a.partial))] += 1
    for (name, seat, why), n in sorted(by.items()):
        lines.append(f"- {name}（席 {seat}）×{n}：{why}")
    for v in checker.violations:
        lines.append("")
        lines.append(f"- **{KIND_LABEL[v['kind']]}**：{v['desc']}")
        for s in v["trace"][:8]:
            lines.append(f"  - {json.dumps(s, ensure_ascii=False)}")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- main

def run_check(paths: list[Path], run: str, partition: dict, coarse: int = 12, label: str = ""):
    docs = load_traces(paths)
    actions, ctx = load_actions(docs, partition)
    actions.sort(key=lambda a: (a.pos if a.pos is not None else float("inf"), a.host, a.seq))
    node_names(actions, run)
    checker = Checker(actions, ctx, run)
    checker.check()
    source = f"serialcheck 运行时轨迹：{run}" + (f"（{label}）" if label else "") + "，" + ", ".join(
        f"{d['host']}: {d.get('source', '')}".rstrip(": ") for d in docs)
    trace_doc, keymaps = graph_trace(checker, run, source, coarse, label)
    graph = sg.build(partition, [trace_doc, violation_doc(checker, run, source, keymaps, None)])
    vdoc = violation_doc(checker, run, source, keymaps, graph)
    sg.build(partition, [trace_doc, vdoc])  # every node/edge a violation names exists
    return docs, checker, trace_doc, vdoc


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("traces", type=Path, nargs="+")
    ap.add_argument("--run", required=True, help="run label (prefix of the graph's action names)")
    ap.add_argument("--label", default="", help="Chinese description of the run")
    ap.add_argument("--partition", type=Path, default=HERE / "seat_state.tsv")
    ap.add_argument("--trace-out", type=Path)
    ap.add_argument("--violations-out", type=Path)
    ap.add_argument("--report", type=Path)
    ap.add_argument("--expect", default="", help="comma-separated violation kinds that must be found (and no other)")
    ap.add_argument("--coarse", type=int, default=12)
    ap.add_argument("--dir", type=Path, help="the trace paths are relative to this directory")
    args = ap.parse_args(argv)
    if args.dir:
        args.traces = [args.dir / t for t in args.traces]
    try:
        partition = sg.load_partition(args.partition)
        docs, checker, trace_doc, vdoc = run_check(args.traces, args.run, partition, args.coarse, args.label)
    except (TraceError, sg.GraphError, KeyError) as e:
        print(f"ERROR {e}", file=sys.stderr)
        return 2
    if args.trace_out:
        args.trace_out.parent.mkdir(parents=True, exist_ok=True)
        args.trace_out.write_text(json.dumps(trace_doc, ensure_ascii=False, indent=1), encoding="utf-8")
    if args.violations_out:
        args.violations_out.parent.mkdir(parents=True, exist_ok=True)
        args.violations_out.write_text(json.dumps(vdoc, ensure_ascii=False, indent=1), encoding="utf-8")
    md = report_md(args.run, docs, checker, args.label)
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(md, encoding="utf-8")
    found = sorted({v["kind"] for v in checker.violations})
    want = sorted(k for k in args.expect.split(",") if k)
    counts = {k: sum(1 for v in checker.violations if v["kind"] == k) for k in found}
    print(f"serialcheck {args.run}: {len(checker.actions)} actions, violations {counts or 0}; expect {want or 'none'}")
    return 0 if found == want else 1


if __name__ == "__main__":
    sys.exit(main())
