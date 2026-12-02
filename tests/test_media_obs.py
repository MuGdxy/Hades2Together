"""Offline checks of the test-only OBS recorder client (tools/media/obs.py)."""

import base64
import hashlib
import json
import socket
import struct
import sys
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools" / "media"))
import obs  # noqa: E402


def server_frame(text: str) -> bytes:
    data = text.encode()
    head = bytes([0x81])
    if len(data) < 126:
        head += bytes([len(data)])
    else:
        head += bytes([126]) + struct.pack(">H", len(data))
    return head + data


class FakeObs(threading.Thread):
    """One-connection obs-websocket v5 stand-in: Hello, Identified, then echoes requests."""

    def __init__(self, auth=False):
        super().__init__(daemon=True)
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.port = self.listener.getsockname()[1]
        self.auth = auth
        self.requests = []

    def run(self):
        conn, _ = self.listener.accept()
        self.listener.close()
        data = b""
        while b"\r\n\r\n" not in data:
            data += conn.recv(4096)
        head, buf = data.split(b"\r\n\r\n", 1)
        key = [l.split(b":", 1)[1].strip() for l in head.split(b"\r\n") if l.lower().startswith(b"sec-websocket-key")][0]
        accept = base64.b64encode(hashlib.sha1(key + obs.WS_GUID.encode()).digest())
        conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                     b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n")
        hello = {"op": 0, "d": {"obsWebSocketVersion": "5.6.0", "rpcVersion": 1}}
        if self.auth:
            hello["d"]["authentication"] = {"challenge": "x", "salt": "y"}
        conn.sendall(server_frame(json.dumps(hello)))
        while True:
            frame = obs.decode_frame(buf)
            if frame is None:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                buf += chunk
                continue
            _, opcode, payload, used = frame
            buf = buf[used:]
            if opcode == 0x8:
                break
            msg = json.loads(payload)
            if msg["op"] == 1:
                conn.sendall(server_frame(json.dumps({"op": 2, "d": {"negotiatedRpcVersion": 1}})))
            elif msg["op"] == 6:
                self.requests.append(msg["d"])
                kind = msg["d"]["requestType"]
                ok = kind != "Fail"
                # An unrelated event first: the client must skip it.
                conn.sendall(server_frame(json.dumps({"op": 5, "d": {"eventType": "Noise", "eventData": {}}})))
                conn.sendall(server_frame(json.dumps({"op": 7, "d": {
                    "requestType": kind, "requestId": msg["d"]["requestId"],
                    "requestStatus": {"result": ok, "code": 100 if ok else 600, "comment": None if ok else "nope"},
                    "responseData": {"echo": msg["d"].get("requestData"), "big": "x" * 300}}})))
        conn.close()


class FrameTests(unittest.TestCase):
    def test_masked_roundtrip_all_lengths(self):
        for n in (0, 5, 125, 126, 300, 65535, 65536, 70000):
            payload = bytes(i % 251 for i in range(n))
            frame = obs.encode_frame(0x1, payload, b"\x01\x02\x03\x04")
            fin, opcode, out, used = obs.decode_frame(frame + b"rest")
            self.assertEqual((fin, opcode, out, used), (True, 0x1, payload, len(frame)))
            self.assertIsNone(obs.decode_frame(frame[:-1]))

    def test_window_spec_escapes(self):
        self.assertEqual(obs.window_spec("Hades II", "The Forge", "Hades2.exe"), "Hades II:The Forge:Hades2.exe")
        self.assertEqual(obs.window_spec("a:b#c", "k", "e.exe"), "a#3Ab#22c:k:e.exe")

    def test_fit_letterboxes_into_cell(self):
        t = obs.fit((960, 0, 960, 540), 1280, 800)  # 16:10 window in a 16:9 cell
        self.assertAlmostEqual(t["scaleX"], 540 / 800)
        self.assertAlmostEqual(t["positionY"], 0)
        self.assertAlmostEqual(t["positionX"], 960 + (960 - 1280 * 540 / 800) / 2)
        t = obs.fit((0, 0, 1920, 1080), 1920, 1080)
        self.assertEqual((t["scaleX"], t["positionX"], t["positionY"]), (1.0, 0, 0))

    def test_layouts_cover_canvas(self):
        for name, (canvas, cells) in obs.LAYOUTS.items():
            self.assertEqual(sum(w * h for _, _, w, h in cells.values()), canvas[0] * canvas[1], name)
        self.assertEqual(sorted(obs.LAYOUTS), ["trio"])
        self.assertEqual(sorted(obs.LAYOUTS["trio"][1]), ["authority", "guest", "guest2"])

    def test_config_files_name_h2t(self):
        ini = obs.profile_ini(r"C:\rec", (1920, 540))
        for line in ("Name=H2T", "FilePath=C:\\rec", "RecFormat2=mp4", "BaseCX=1920", "BaseCY=540", "FPSCommon=30"):
            self.assertIn(line, ini.splitlines())
        coll = obs.collection_json("u")
        self.assertEqual((coll["name"], coll["current_scene"], coll["sources"][0]["name"]), ("H2T", "H2T", "H2T"))


class ClientTests(unittest.TestCase):
    def connect(self, server):
        old = obs.OBS_PORT
        obs.OBS_PORT = server.port
        try:
            return obs.Obs(5)
        finally:
            obs.OBS_PORT = old

    def test_requests_and_errors(self):
        server = FakeObs()
        server.start()
        client = self.connect(server)
        reply = client.call("SetRecordDirectory", {"recordDirectory": "C:\\x"})
        self.assertEqual(reply["echo"], {"recordDirectory": "C:\\x"})
        self.assertEqual(len(reply["big"]), 300)
        with self.assertRaisesRegex(obs.ObsError, "Fail failed: 600 nope"):
            client.call("Fail")
        self.assertIn("_error", client.call("Fail", allow_fail=True))
        client.close()
        server.join(5)
        self.assertEqual([r["requestType"] for r in server.requests], ["SetRecordDirectory", "Fail", "Fail"])

    def test_password_required_is_refused(self):
        server = FakeObs(auth=True)
        server.start()
        with self.assertRaisesRegex(obs.ObsError, "requires a password"):
            self.connect(server)


class SentinelTests(unittest.TestCase):
    """Stale <config>/.sentinel/run_* files make OBS stop at "Crash Detected" (doorfid runs 7/8)."""

    def test_clear_stale_sentinels(self):
        import os
        import tempfile
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root) / "obs-studio" / ".sentinel"
            folder.mkdir(parents=True)
            for name in ("run_a", "run_b", "keep.txt"):
                (folder / name).write_text("")
            saved = os.environ.get("APPDATA")
            os.environ["APPDATA"] = root
            try:
                self.assertEqual(obs.clear_stale_sentinels(), ["run_a", "run_b"])
            finally:
                if saved is None:
                    del os.environ["APPDATA"]
                else:
                    os.environ["APPDATA"] = saved
            self.assertEqual(sorted(p.name for p in folder.iterdir()), ["keep.txt"])

    def test_no_sentinel_folder(self):
        import os
        import tempfile
        with tempfile.TemporaryDirectory() as root:
            saved = os.environ.get("APPDATA")
            os.environ["APPDATA"] = root
            try:
                self.assertEqual(obs.clear_stale_sentinels(), [])
            finally:
                os.environ["APPDATA"] = saved


class SentinelLaunchTests(unittest.TestCase):
    """launch_obs clears the stale marks only while no OBS runs; a websocket timeout names
    the OBS windows (e.g. the Crash Detected dialog)."""

    def setUp(self):
        import os
        import tempfile
        self.tmp = tempfile.TemporaryDirectory()
        self.old_appdata = os.environ.get("APPDATA")
        os.environ["APPDATA"] = self.tmp.name
        self.folder = Path(self.tmp.name) / "obs-studio" / ".sentinel"
        self.folder.mkdir(parents=True)
        for name in ("run_01ad81ac", "run_0fbd6988", "keep.txt"):
            (self.folder / name).write_text("")
        self.patched = {}

    def patch(self, name, value):
        self.patched[name] = getattr(obs, name)
        setattr(obs, name, value)

    def tearDown(self):
        import os
        for name, value in self.patched.items():
            setattr(obs, name, value)
        if self.old_appdata is None:
            os.environ.pop("APPDATA", None)
        else:
            os.environ["APPDATA"] = self.old_appdata
        self.tmp.cleanup()

    def left(self):
        return sorted(p.name for p in self.folder.iterdir())

    def launch(self, running):
        launched = []

        class FakeProcess:
            pid = 777

        def fake_popen(args, **kwargs):
            launched.append((args, self.left()))
            return FakeProcess()

        self.patch("obs_processes", lambda: running)
        self.patch("OBS_EXE", Path(sys.executable))
        import subprocess
        old_popen = subprocess.Popen
        subprocess.Popen = fake_popen
        try:
            self.assertEqual(obs.launch_obs(), 777)
        finally:
            subprocess.Popen = old_popen
        return launched[0]

    def test_marks_kept_while_an_obs_runs(self):
        _, left = self.launch([4242])
        self.assertEqual(left, ["keep.txt", "run_01ad81ac", "run_0fbd6988"])

    def test_launch_clears_marks_first(self):
        args, left = self.launch([])
        self.assertEqual(left, ["keep.txt"], "marks gone before OBS starts")
        self.assertIn("--disable-shutdown-check", args)

    def test_wait_timeout_reports_the_obs_windows(self):
        self.patch("try_connect", lambda timeout=2.0: None)
        self.patch("obs_processes", lambda: [93516])
        self.patch("obs_window_titles", lambda pids: [f"{pids[0]}:OBS Studio Crash Detected"])
        with self.assertRaisesRegex(obs.ObsError, "OBS windows: 93516:OBS Studio Crash Detected"):
            obs.wait_obs(0.05)


class TitleRestoreTests(unittest.TestCase):
    """setup_scene retitles every other game window while a source binds (multitrio): the titles
    come back on every path, a window whose game stopped meanwhile is skipped, and windows are
    matched by process whatever binding title was left (perseat live run, 2026-12-02)."""

    def setUp(self):
        self.patched = {}
        self.titles = {}            # hwnd -> title
        self.alive = set()
        self.fail_create = False
        test = self

        class User32:
            def IsWindow(self, hwnd):
                return hwnd in test.alive
        self.patch("user32", User32())

        def set_title(hwnd, title):
            if hwnd not in self.alive:
                raise obs.ObsError(f"cannot set the title of window {hwnd}")
            self.titles[hwnd] = title
        self.patch("set_title", set_title)
        import time as real_time
        self.patch("time", type("T", (), {"sleep": staticmethod(lambda s: None), "time": staticmethod(real_time.time)}))

    def patch(self, name, value):
        self.patched[name] = getattr(obs, name)
        setattr(obs, name, value)

    def tearDown(self):
        for name, value in self.patched.items():
            setattr(obs, name, value)

    def fake_obs(self):
        test = self

        class Fake:
            def call(self, kind, data=None, allow_fail=False):
                if kind == "GetSceneList":
                    return {"scenes": [{"sceneName": obs.NAME}]}
                if kind == "GetInputList":
                    return {"inputs": []}
                if kind == "CreateInput":
                    if test.fail_create:
                        raise obs.ObsError("CreateInput failed")
                    return {"sceneItemId": 1}
                if kind == "GetSceneItemTransform":
                    return {"sceneItemTransform": {"sourceWidth": 960, "sourceHeight": 540}}
                return {}
        return Fake()

    def windows(self):
        rows = {}
        for i, role in enumerate(("guest", "guest2", "authority")):
            hwnd = 100 + i
            self.alive.add(hwnd)
            self.titles[hwnd] = obs.GAME_TITLE
            rows[role] = {"hwnd": hwnd, "pid": 10 + i, "class": "c", "exe": "Hades2.exe"}
        return rows

    def test_other_set_window_gone_is_skipped_and_titles_restored(self):
        wins = self.windows()
        self.alive.add(200)
        self.titles[200] = obs.GAME_TITLE
        others = [{"hwnd": 200, "pid": 50}, {"hwnd": 201, "pid": 51}]  # 201: its game was stopped
        self.patch("other_game_windows", lambda exclude: others)
        items = obs.setup_scene(self.fake_obs(), "trio", wins)
        self.assertEqual(len(items), 3)
        self.assertTrue(all(t == obs.GAME_TITLE for t in self.titles.values()), self.titles)

    def test_error_while_binding_restores_every_title(self):
        wins = self.windows()
        self.alive.add(200)
        self.titles[200] = obs.GAME_TITLE
        self.patch("other_game_windows", lambda exclude: [{"hwnd": 200, "pid": 50}])
        self.fail_create = True
        with self.assertRaisesRegex(obs.ObsError, "CreateInput failed"):
            obs.setup_scene(self.fake_obs(), "trio", wins)
        self.assertTrue(all(t == obs.GAME_TITLE for t in self.titles.values()), self.titles)

    def test_window_dies_during_hold_restores_the_others(self):
        wins = self.windows()
        self.alive.update({200, 202})
        self.titles.update({200: obs.GAME_TITLE, 202: obs.GAME_TITLE})
        self.patch("other_game_windows", lambda exclude: [{"hwnd": 200, "pid": 50}, {"hwnd": 202, "pid": 52}])
        real = obs.set_title

        def dying(hwnd, title):  # window 202 disappears as soon as it was held
            real(hwnd, title)
            if hwnd == 202 and title != obs.GAME_TITLE:
                self.alive.discard(202)
        self.patch("set_title", dying)
        obs.setup_scene(self.fake_obs(), "trio", wins)
        self.assertTrue(all(self.titles[h] == obs.GAME_TITLE for h in self.alive), self.titles)

    def test_titles_and_match_by_process(self):
        self.assertTrue(obs.is_game_title("Hades II") and obs.is_game_title("Hades II H2T-hold"))
        self.assertFalse(obs.is_game_title("Hades II Already Running"))
        self.patch("process_image", lambda pid: "C:/x/Hades2.exe")
        self.patch("list_windows", lambda pid: [{"hwnd": 7, "title": "Hades II H2T-hold", "class": "c", "width": 1, "height": 1},
                                                {"hwnd": 8, "title": "Hell2Modding", "class": "c", "width": 1, "height": 1}])
        self.assertEqual(obs.game_window(46524, "guest")["hwnd"], 7)


if __name__ == "__main__":
    unittest.main()
