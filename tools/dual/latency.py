#!/usr/bin/env python3
"""Test-only TCP relay with injected latency between the dual guest and the
authority (docs/dual-instance.md "延迟注入").

    python tools/dual/latency.py --listen 27781 --target 127.0.0.1:27780 \
        --config <latency.txt> [--state <latency-state.txt>]

<latency.txt> holds one line ``<rttMs> [jitterMs]`` and is re-read every 0.2 s
(missing: 0 0).  Every chunk read from one side is written to the other side
``rtt/2 + u`` ms later, u uniform in [-jitter/2, jitter/2] (never below 0), and
never before the previous chunk of the same direction: TCP order is kept, so
jitter can bunch chunks but never reorders them.  So the round trip stays
within rtt +- jitter.  The state file gets the
current setting and, per direction, the count and the mean/max of the delay
actually applied (scheduled due time minus read time, and the measured write
time minus read time).
"""

from __future__ import annotations

import argparse
import asyncio
import random
import sys
import time
from pathlib import Path


clock = time.perf_counter


def fine_timer():
    """1 ms timer resolution on Windows so sleeps end close to their due time."""
    if sys.platform == "win32":
        try:
            import ctypes
            ctypes.windll.winmm.timeBeginPeriod(1)
        except Exception:
            pass


class Setting:
    def __init__(self, path: Path | None):
        self.path, self.rtt, self.jitter, self.mtime = path, 0.0, 0.0, None

    def refresh(self):
        if not self.path:
            return
        try:
            mtime = self.path.stat().st_mtime
        except OSError:
            self.rtt, self.jitter, self.mtime = 0.0, 0.0, None
            return
        if mtime == self.mtime:
            return
        self.mtime = mtime
        words = self.path.read_text(encoding="ascii", errors="replace").split()
        try:
            self.rtt = max(0.0, float(words[0])) if words else 0.0
            self.jitter = max(0.0, float(words[1])) if len(words) > 1 else 0.0
        except ValueError:
            pass

    def one_way(self, rng: random.Random) -> float:
        u = rng.uniform(-self.jitter / 2, self.jitter / 2) if self.jitter else 0.0
        return max(0.0, self.rtt / 2 + u) / 1000.0


class Direction:
    def __init__(self, name: str):
        self.name, self.count, self.bytes = name, 0, 0
        self.sum_due = self.max_due = self.sum_real = self.max_real = 0.0

    def note(self, due: float, real: float, size: int):
        self.count += 1
        self.bytes += size
        self.sum_due += due
        self.max_due = max(self.max_due, due)
        self.sum_real += real
        self.max_real = max(self.max_real, real)

    def line(self) -> str:
        n = max(1, self.count)
        return (f"{self.name}Chunks={self.count} {self.name}Bytes={self.bytes} "
                f"{self.name}DueMeanMs={self.sum_due / n * 1000:.2f} {self.name}DueMaxMs={self.max_due * 1000:.2f} "
                f"{self.name}RealMeanMs={self.sum_real / n * 1000:.2f} {self.name}RealMaxMs={self.max_real * 1000:.2f}")


async def pump(reader, writer, setting: Setting, stats: Direction, rng: random.Random):
    queue: asyncio.Queue = asyncio.Queue()

    async def deliver():
        while True:
            item = await queue.get()
            if item is None:
                break
            data, read_at, due = item
            # loop.time() ticks in ~15.6 ms steps on Windows: wait on perf_counter.
            while (wait := due - clock()) > 0:
                await asyncio.sleep(wait if wait > 0.002 else 0)
            writer.write(data)
            await writer.drain()
            stats.note(due - read_at, clock() - read_at, len(data))
        try:
            writer.close()
        except Exception:
            pass

    task = asyncio.create_task(deliver())
    last_due = 0.0
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            now = clock()
            due = max(last_due, now + setting.one_way(rng))
            last_due = due
            await queue.put((data, now, due))
    except (ConnectionError, OSError):
        pass
    await queue.put(None)
    try:
        await task
    except (ConnectionError, OSError):
        pass


async def main_async(args) -> None:
    setting = Setting(Path(args.config) if args.config else None)
    setting.refresh()
    host, port = args.target.rsplit(":", 1)
    up, down = Direction("up"), Direction("down")
    rng = random.Random(args.seed)
    connections = {"total": 0, "open": 0}

    async def handle(client_reader, client_writer):
        connections["total"] += 1
        connections["open"] += 1
        try:
            server_reader, server_writer = await asyncio.open_connection(host, int(port))
        except OSError:
            client_writer.close()
            connections["open"] -= 1
            return
        await asyncio.gather(pump(client_reader, server_writer, setting, up, rng),
                             pump(server_reader, client_writer, setting, down, rng))
        connections["open"] -= 1

    server = await asyncio.start_server(handle, "127.0.0.1", args.listen)
    listen_port = server.sockets[0].getsockname()[1]
    state = Path(args.state) if args.state else None
    async with server:
        while True:
            setting.refresh()
            if state:
                text = (f"listen={listen_port} target={args.target} rttMs={setting.rtt:g} jitterMs={setting.jitter:g} "
                        f"connections={connections['total']} open={connections['open']} {up.line()} {down.line()} "
                        f"utc={time.time():.3f}\n")
                # Whole file or nothing for a reader (tests poll it): write aside, then rename.
                try:
                    part = state.with_name(state.name + ".part")
                    part.write_text(text, encoding="ascii")
                    part.replace(state)
                except OSError:
                    pass
            await asyncio.sleep(0.2)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--listen", type=int, required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--config")
    parser.add_argument("--state")
    parser.add_argument("--seed", type=int, default=None)
    args = parser.parse_args(argv)
    fine_timer()
    try:
        asyncio.run(main_async(args))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
