"""Own one Windows PowerShell process for serial campaign stage calls."""

import json
from queue import Empty, Queue
import subprocess
from threading import Thread


class TransportError(OSError):
    """No usable reply. A submitted action must be treated as ambiguous."""


class StageTransport:
    def __init__(self, tools, environment):
        self._requests = Queue()
        self._replies = Queue()
        self._closed = False
        self._process = subprocess.Popen(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-File", str(tools / "campaign" / "stage-worker.ps1")],
            env=environment, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        Thread(target=self._exchange, daemon=True).start()

    def _exchange(self):
        # The caller can time out even if an inherited pipe handle prevents
        # EOF. The I/O thread owns those streams and is never joined.
        try:
            with self._process.stdin as writer, self._process.stdout as reader:
                while True:
                    request = self._requests.get()
                    if request is None:
                        return
                    writer.write(request)
                    writer.flush()
                    line = reader.readline()
                    self._replies.put(line)
                    if not line:
                        return
        except OSError:
            self._replies.put(b"")

    def call(self, words, timeout=20):
        if self._closed:
            raise TransportError("Dispatcher is closed.")
        self._requests.put(json.dumps(words).encode("ascii") + b"\n")
        try:
            reply = json.loads(self._replies.get(timeout=timeout))
            code, stdout, stderr = reply["returncode"], reply["stdout"], reply["stderr"]
            if type(code) is not int or not isinstance(stdout, str) or not isinstance(stderr, str):
                raise ValueError("Invalid dispatcher response")
            return code, stdout, stderr
        except (Empty, ValueError, KeyError, TypeError) as error:
            self.close()
            reason = f"timed out after {timeout:g} seconds" if isinstance(error, Empty) else "lost its reply"
            raise TransportError(f"Dispatcher {reason}. Inspect queue and native receipts before resuming.") from error

    def close(self):
        if not self._closed:
            self._closed = True
            self._requests.put(None)
            self._process.kill()
            self._process.wait(timeout=2)
