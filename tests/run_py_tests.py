#!/usr/bin/env python3
"""Parallel runner for tests/test_*.py unittest modules.

Discovers every ``tests/test_*.py`` file and executes them across a bounded
thread pool of isolated subprocesses (``ThreadPoolExecutor``). Files above
``SHARD_THRESHOLD_BYTES`` are automatically sharded via ``ast`` inspection into
per-class or per-method targets so heavy multi-test files run across cores too,
with Largest-Processing-Time-First (LPT) scheduling to minimize makespan.

Output preserves ``Ran <N> tests in <T>s`` and ``OK`` / failure tracebacks for
full compatibility with ``tests/all.py``, followed by the Top 3 slowest files.
"""

from __future__ import annotations

import argparse
import ast
import concurrent.futures
import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TESTS_DIR = ROOT / "tests"
RAN_RE = re.compile(r"Ran (\d+) tests? in ")
SKIPPED_RE = re.compile(r"\(skipped=(\d+)\)")
SHARD_THRESHOLD_BYTES = 59_800
METHOD_SHARD_MIN_LINES = 500


@dataclass(frozen=True)
class Task:
    file_name: str
    target: str  # None => discover -s tests -p <file>; else dotted unittest target
    is_dotted: bool
    weight: int


def _discover_tasks(path: Path) -> list[Task]:
    size = path.stat().st_size
    if size < SHARD_THRESHOLD_BYTES:
        return [Task(path.name, path.name, False, size)]
    try:
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    except (OSError, SyntaxError):
        return [Task(path.name, path.name, False, size)]

    # Only shard files whose tests are straightforward TestCase classes with test_* methods.
    classes: list[tuple[str, int, list[str]]] = []
    for node in tree.body:
        if isinstance(node, ast.FunctionDef) and node.name.startswith("test_"):
            return [Task(path.name, path.name, False, size)]
        if isinstance(node, ast.ClassDef):
            methods = [
                child.name
                for child in node.body
                if isinstance(child, ast.FunctionDef) and child.name.startswith("test_")
            ]
            if methods:
                span = (node.end_lineno or node.lineno) - node.lineno + 1
                classes.append((node.name, span, methods))

    if not classes:
        return [Task(path.name, path.name, False, size)]

    mod = path.stem
    tasks: list[Task] = []
    for cls_name, span, methods in classes:
        if len(methods) > 1 and span >= METHOD_SHARD_MIN_LINES:
            per_w = max(1000, (span * 40) // len(methods))
            for m in methods:
                tasks.append(Task(path.name, f"{mod}.{cls_name}.{m}", True, per_w))
        else:
            tasks.append(Task(path.name, f"{mod}.{cls_name}", True, span * 40))
    return tasks


def _run_task(task: Task) -> dict[str, object]:
    t0 = time.monotonic()
    env = dict(os.environ)
    env.setdefault("PYTHONIOENCODING", "utf-8")
    if task.is_dotted:
        existing_pp = env.get("PYTHONPATH", "")
        env["PYTHONPATH"] = f"{TESTS_DIR}{os.pathsep}{existing_pp}" if existing_pp else str(TESTS_DIR)
        argv = [sys.executable, "-m", "unittest", task.target]
    else:
        argv = [sys.executable, "-m", "unittest", "discover", "-s", "tests", "-p", task.target]

    proc = subprocess.run(
        argv,
        cwd=str(ROOT),
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    t1 = time.monotonic()
    combined = (proc.stdout or "") + (proc.stderr or "")
    ran_m = RAN_RE.search(combined)
    cases = int(ran_m.group(1)) if ran_m else 0
    skip_m = SKIPPED_RE.search(combined)
    skipped = int(skip_m.group(1)) if skip_m else 0
    return {
        "file": task.file_name,
        "target": task.target,
        "returncode": proc.returncode,
        "t0": t0,
        "t1": t1,
        "elapsed": t1 - t0,
        "cases": cases,
        "skipped": skipped,
        "output": combined,
    }


def main(argv: list[str] | None = None) -> int:
    default_jobs = min(10, os.cpu_count() or 4)
    parser = argparse.ArgumentParser(description="Run tests/test_*.py files in parallel.")
    parser.add_argument("-j", "--jobs", type=int, default=default_jobs, help=f"Worker count (default: {default_jobs})")
    parser.add_argument("-k", dest="pattern", action="append", help="Filter test filenames by substring")
    args = parser.parse_args(argv)

    files = list(TESTS_DIR.glob("test_*.py"))
    if args.pattern:
        files = [f for f in files if any(p in f.name for p in args.pattern)]
    if not files:
        print("Ran 0 tests in 0.000s\n\nOK")
        return 0

    tasks: list[Task] = []
    for path in files:
        tasks.extend(_discover_tasks(path))
    tasks.sort(key=lambda t: t.weight, reverse=True)
    workers = max(1, min(args.jobs, len(tasks)))

    t_start = time.monotonic()
    results: list[dict[str, object]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futures = [pool.submit(_run_task, task) for task in tasks]
        for fut in concurrent.futures.as_completed(futures):
            results.append(fut.result())

    total_elapsed = time.monotonic() - t_start
    total_cases = sum(int(r["cases"]) for r in results)
    total_skipped = sum(int(r["skipped"]) for r in results)
    failed = [r for r in results if int(r["returncode"]) != 0]

    for r in sorted(failed, key=lambda x: str(x["target"])):
        print(f"==== FAIL {r['target']} ({float(r['elapsed']):.2f}s, exit {r['returncode']}) ====", file=sys.stderr)
        print(str(r["output"]).rstrip(), file=sys.stderr)

    # Aggregate per-file wall span (min start to max finish across shards) and CPU sum
    by_file: dict[str, list[dict[str, object]]] = {}
    for r in results:
        by_file.setdefault(str(r["file"]), []).append(r)
    file_stats = []
    for fname, items in by_file.items():
        wall_span = max(float(x["t1"]) for x in items) - min(float(x["t0"]) for x in items)
        file_stats.append((wall_span, len(items), fname))
    file_stats.sort(reverse=True)
    top3_str = ", ".join(
        f"{fname} ({span:.2f}s" + (f", {n} shards)" if n > 1 else ")")
        for span, n, fname in file_stats[:3]
    )

    print(f"Parallel python/unittest: {len(files)} files ({len(tasks)} tasks), {workers} workers; slowest top 3: {top3_str}")
    print("-" * 70)
    print(f"Ran {total_cases} tests in {total_elapsed:.3f}s")
    print()
    if failed:
        print(f"FAILED (tasks={len(failed)})")
        return 1
    if total_skipped:
        print(f"OK (skipped={total_skipped})")
    else:
        print("OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
