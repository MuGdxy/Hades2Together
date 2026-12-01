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


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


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
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.config = self.tmp / "latency.txt"
        self.state = self.tmp / "state.txt"
        self.echo = Echo()
        self.echo.start()
        self.port = free_port()
        self.proc = subprocess.Popen([sys.executable, str(PROXY), "--listen", str(self.port),
                                     "--target", f"127.0.0.1:{self.echo.port}", "--config", str(self.config),
                                     "--state", str(self.state), "--seed", "7"])
        deadline = time.time() + 10
        while not self.state.exists() and time.time() < deadline:
            time.sleep(0.05)
        self.assertTrue(self.state.exists(), "proxy did not start")

    def tearDown(self):
        self.proc.kill()
        self.proc.wait(5)
        self.echo.sock.close()

    def set(self, text: str):
        self.config.write_text(text, encoding="ascii")
        time.sleep(0.5)  # re-read every 0.2 s (mtime)
        deadline = time.time() + 3
        want = f"rttMs={text.split()[0]} "
        while want not in self.state.read_text(encoding="ascii") and time.time() < deadline:
            time.sleep(0.05)

    def round_trips(self, n: int, gap: float = 0.05) -> list[float]:
        out = []
        with socket.create_connection(("127.0.0.1", self.port)) as conn:
            conn.settimeout(5)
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

    def test_round_trip_follows_the_setting(self):
        self.set("0 0")
        base = sorted(self.round_trips(10))[5]
        self.assertLess(base, 20, "0 ms adds almost nothing")
        self.set("100 0")
        rtts = sorted(self.round_trips(10))
        median = rtts[5]
        self.assertGreaterEqual(rtts[0], 99, rtts)
        self.assertLess(median, 125, rtts)
        state = self.state.read_text(encoding="ascii")
        self.assertIn("rttMs=100 jitterMs=0", state)

    def test_jitter_bounds_and_order(self):
        self.set("100 60")
        rtts = self.round_trips(20, gap=0.02)
        # each way 50 +- 30 ms: the round trip stays within 100 +- 60 ms
        self.assertGreaterEqual(min(rtts), 40 - 1, rtts)
        self.assertLess(max(rtts), 160 + 25, rtts)
        self.assertGreater(max(rtts) - min(rtts), 5, "jitter visible")
        # A burst is delivered complete and in order despite jitter.
        with socket.create_connection(("127.0.0.1", self.port)) as conn:
            conn.settimeout(5)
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
