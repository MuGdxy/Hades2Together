"""The real-data compute graph of the showcase page (D076): perseat's traced
wallet actions plus serialcheck's runtime runs, with their violations.

Usage:
    python tools/research/serialcheck_page.py (--site <page dir> | --out <graph.json>) [--work <dir>]

Each run in RUNS is checked again from its committed runtime trace
(tools/research/serialcheck_runs/<run>/serialtrace-*.json, recorded live by
tools/trio/live-serialcheck.ps1) with its expected violation kinds; the
graph is then built by sync_graph.py from the partition, the perseat trace
and every run's graph trace and violations. Exit 1 when a run's violations
differ from its expectation or the graph does not validate.
"""
from __future__ import annotations

import argparse
import json
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import serialcheck as sc  # noqa: E402
import sync_graph as sg  # noqa: E402

RUNS_DIR = HERE / "serialcheck_runs"
# run, Chinese label, expected violation kinds (live run 6, 2026-12-02, docs/research/serialcheck.md §6)
RUNS = [
    ("p2", "两席领不同神：席 1 阿波罗，换房后席 2 宙斯、席 1 另一个宙斯", []),
    ("L2", "波吕斐摩斯抓取席 2：只封席 2，席 1 照常移动", []),
    ("fault", "故意违例：关掉个人分区切换后席 2 领宙斯", ["out_of_bounds_write"]),
]


def build(work: Path) -> tuple[dict, list[str]]:
    partition = sg.load_partition(HERE / "seat_state.tsv")
    traces = [json.loads((HERE / "seat_trace.json").read_text(encoding="utf-8"))]
    errors = []
    for run, label, expect in RUNS:
        paths = sorted((RUNS_DIR / run).glob("serialtrace-*.json"))
        _, checker, tdoc, vdoc = sc.run_check(paths, run, partition, label=label)
        found = sorted({v["kind"] for v in checker.violations})
        if found != sorted(expect):
            errors.append(f"{run}: violations {found}, expected {sorted(expect)}")
        (work / f"{run}-report.md").write_text(sc.report_md(run, sc.load_traces(paths), checker, label), encoding="utf-8")
        traces += [tdoc, vdoc]
    graph = sg.build(partition, traces)
    graph["meta"]["title"] = "同步计算图（D070–D076）：perseat 追踪 + serialcheck 运行时轨迹"
    graph["meta"]["partition"] = {"path": "tools/research/seat_state.tsv", "rows": len(partition), "sample": False}
    return graph, errors


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--site", type=Path)
    ap.add_argument("--out", type=Path)
    ap.add_argument("--work", type=Path, help="where the run reports go (default: a temporary directory)")
    args = ap.parse_args(argv)
    if not args.site and not args.out:
        ap.error("--site or --out")
    with tempfile.TemporaryDirectory() as tmp:
        work = args.work or Path(tmp)
        work.mkdir(parents=True, exist_ok=True)
        try:
            graph, errors = build(work)
        except (sc.TraceError, sg.GraphError) as e:
            print(f"ERROR {e}", file=sys.stderr)
            return 1
    out = args.out
    if args.site:
        args.site.mkdir(parents=True, exist_ok=True)
        (args.site / "graph.html").write_bytes(sg.PAGE.read_bytes())
        out = args.site / "graph.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(graph, ensure_ascii=False, indent=1), encoding="utf-8")
    c = graph["meta"]["counts"]
    print(f"wrote {out}: {c['action']} actions, {c['state']} states, {c['sync']} sync, {c['edges']} edges, "
          f"{c['violations']} violations; sample={graph['meta']['sample']}")
    for e in errors:
        print("ERROR", e)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
