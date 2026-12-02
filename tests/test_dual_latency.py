"""tools/dual/latency.py: injected round trip, jitter bounds and kept order."""

from __future__ import annotations

import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROXY = ROOT / "tools" / "dual" / "latency.py"


# Waits are polls on the proxy's state file (D079 for tests): the timeouts only
# guard a proxy that died, so they are long enough for a loaded machine.
GUARD_S = 60


def fields(text: str) -> dict[str, str]:
    return dict(w.split("=", 1) for w in text.split() if "=" in w)


class Echo(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen()
        self.port = self.sock.getsockname()[1]

    def run(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(conn,), daemon=True).start()

    @staticmethod
    def serve(conn):
        with conn:
            while True:
                data = conn.recv(65536)
                if not data:
                    return
                conn.sendall(data)


class LatencyProxyTest(unittest.TestCase):
    """The setting is checked on the delays the proxy schedules (its state file:
    deterministic for a seed) and on measured round trips only from below
    (load can only add time). Upper bounds on measured round trips were timing
    assertions that failed under a loaded machine."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.config = self.tmp / "latency.txt"
        self.state = self.tmp / "state.txt"
        self.echo = Echo()
        self.echo.start()
        # Port 0: the proxy binds a free port itself and reports it (no gap in which another process takes it).
        self.proc = subprocess.Popen([sys.executable, str(PROXY), "--listen", "0",
                                     "--target", f"127.0.0.1:{self.echo.port}", "--config", str(self.config),
                                     "--state", str(self.state), "--seed", "7"])
        state = self.wait_state(lambda f: int(f.get("listen", "0")) > 0, "proxy started")
        self.port = int(state["listen"])

    def tearDown(self):
        self.proc.kill()
        self.proc.wait(GUARD_S)
        self.echo.sock.close()

    def read_state(self) -> dict[str, str]:
        try:
            return fields(self.state.read_text(encoding="ascii"))
        except OSError:
            return {}

    def wait_state(self, done, what: str) -> dict[str, str]:
        deadline = time.monotonic() + GUARD_S
        state = self.read_state()
        while not done(state):
            self.assertIsNone(self.proc.poll(), f"proxy exited ({self.proc.returncode}) before: {what}")
            self.assertLess(time.monotonic(), deadline, f"no {what} in {GUARD_S} s; state: {state}")
            time.sleep(0.05)
            state = self.read_state()
        return state

    def set(self, text: str):
        rtt, jitter = (text.split() + ["0"])[:2]
        self.config.write_text(text, encoding="ascii")
        self.wait_state(lambda f: f.get("rttMs") == rtt and f.get("jitterMs") == jitter, f"setting {text}")

    def round_trips(self, n: int, gap: float = 0.05) -> list[float]:
        out = []
        with socket.create_connection(("127.0.0.1", self.port)) as conn:
            conn.settimeout(GUARD_S)
            for i in range(n):
                msg = f"{i:06d}".encode()
                t0 = time.perf_counter()
                conn.sendall(msg)
                got = b""
                while len(got) < len(msg):
                    got += conn.recv(64)
                out.append((time.perf_counter() - t0) * 1000)
                self.assertEqual(got, msg)
                time.sleep(gap)
        return out

    def delays(self, chunks: int) -> dict[str, str]:
        """The proxy's counters once it has relayed `chunks` chunks each way."""
        return self.wait_state(lambda f: int(f.get("upChunks", "0")) >= chunks and int(f.get("downChunks", "0")) >= chunks,
                               f"{chunks} chunks each way")

    def test_round_trip_follows_the_setting(self):
        self.set("0 0")
        base = self.round_trips(10)
        state = self.delays(10)
        self.assertEqual((state["upDueMaxMs"], state["downDueMaxMs"]), ("0.00", "0.00"), f"0 ms adds nothing ({state}, measured {base})")
        self.set("100 0")
        rtts = sorted(self.round_trips(10))
        state = self.delays(20)
        self.assertGreaterEqual(rtts[0], 99, rtts)
        # Each way exactly rtt/2 (sequential round trips never bunch).
        self.assertEqual((state["upDueMaxMs"], state["downDueMaxMs"]), ("50.00", "50.00"), state)
        self.assertIn("rttMs=100 jitterMs=0", self.state.read_text(encoding="ascii"))

    def test_jitter_bounds_and_order(self):
        self.set("100 60")
        rtts = self.round_trips(20, gap=0.02)
        state = self.delays(20)
        # each way 50 +- 30 ms: the round trip stays within 100 +- 60 ms
        self.assertGreaterEqual(min(rtts), 40 - 1, rtts)
        for way in ("up", "down"):
            self.assertLessEqual(float(state[f"{way}DueMaxMs"]), 80.0, state)
            self.assertGreaterEqual(float(state[f"{way}DueMeanMs"]), 20.0, state)
        self.assertGreater(max(rtts) - min(rtts), 5, "jitter visible")
        # A burst is delivered complete and in order despite jitter.
        with socket.create_connection(("127.0.0.1", self.port)) as conn:
            conn.settimeout(GUARD_S)
            sent = b"".join(f"{i:05d};".encode() for i in range(300))
            for i in range(0, len(sent), 60):
                conn.sendall(sent[i:i + 60])
                time.sleep(0.001)
            got = b""
            while len(got) < len(sent):
                got += conn.recv(65536)
            self.assertEqual(got, sent)


if __name__ == "__main__":
    unittest.main()
