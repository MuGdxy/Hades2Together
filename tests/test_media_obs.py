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
        self.assertEqual(sorted(obs.LAYOUTS), ["guest-single", "guests", "guests-stack", "trio"])
        self.assertEqual(obs.LAYOUTS["guest-single"][0], (1920, 1080))
        self.assertEqual(sorted(obs.LAYOUTS["guest-single"][1]), ["guest"])
        self.assertEqual(sorted(obs.LAYOUTS["trio"][1]), ["authority", "guest", "guest2"])
        self.assertEqual(obs.LAYOUTS["guests"][0], (1920, 540))
        self.assertEqual(sorted(obs.LAYOUTS["guests"][1]), ["guest", "guest2"])
        self.assertEqual(obs.LAYOUTS["guests"][1]["guest"], (0, 0, 960, 540))
        self.assertEqual(obs.LAYOUTS["guests"][1]["guest2"], (960, 0, 960, 540))
        self.assertEqual(obs.LAYOUTS["guests-stack"][0], (960, 1080))
        self.assertEqual(sorted(obs.LAYOUTS["guests-stack"][1]), ["guest", "guest2"])
        self.assertEqual(obs.LAYOUTS["guests-stack"][1]["guest"], (0, 0, 960, 540))
        self.assertEqual(obs.LAYOUTS["guests-stack"][1]["guest2"], (0, 540, 960, 540))

    def test_ensure_h2t_files_updates_existing_profile_canvas(self):
        import os
        import tempfile
        with tempfile.TemporaryDirectory() as root:
            saved = os.environ.get("APPDATA")
            os.environ["APPDATA"] = root
            try:
                created1 = obs.ensure_h2t_files(r"C:\rec", (1920, 1080))
                self.assertEqual(len(created1), 2)
                prof = Path(root) / "obs-studio" / "basic" / "profiles" / obs.NAME / "basic.ini"
                self.assertIn("BaseCY=1080", prof.read_text(encoding="utf-8"))
                created2 = obs.ensure_h2t_files(r"C:\rec", (1920, 540))
                self.assertEqual(created2, [])
                updated = prof.read_text(encoding="utf-8")
                for line in ("BaseCX=1920", "BaseCY=540", "OutputCX=1920", "OutputCY=540"):
                    self.assertIn(line, updated.splitlines())
            finally:
                if saved is None:
                    del os.environ["APPDATA"]
                else:
                    os.environ["APPDATA"] = saved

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


class UniqueTitleTests(unittest.TestCase):
    """Each role binds its own window by its unique title "Hades II [<set>-<name>]"; no window of
    another set is ever renamed (multitrio: perseat, shotiso and p5use recordings were blocked by
    cross-set retitling, 2026-12-02)."""

    def setUp(self):
        self.patched = {}
        self.renamed = []
        self.patch("set_title", lambda hwnd, title: self.renamed.append((hwnd, title)))
        self.patch("process_image", lambda pid: "C:/x/Hades2.exe")
        import time as real_time
        self.patch("time", type("T", (), {"sleep": staticmethod(lambda s: None), "time": staticmethod(real_time.time)}))
        self.old_instance = (obs.INSTANCE, obs.NAME, obs.OBS_PORT)

    def patch(self, name, value):
        self.patched[name] = getattr(obs, name)
        setattr(obs, name, value)

    def tearDown(self):
        for name, value in self.patched.items():
            setattr(obs, name, value)
        obs.INSTANCE, obs.NAME, obs.OBS_PORT = self.old_instance

    def test_titles(self):
        self.assertTrue(obs.is_game_title("Hades II"))
        self.assertTrue(obs.is_game_title("Hades II [2-guest1]"))
        self.assertFalse(obs.is_game_title("Hades II H2T-hold"))
        self.assertFalse(obs.is_game_title("Hades II Already Running"))
        obs.configure(2)
        self.assertEqual((obs.unique_title("authority"), obs.unique_title("guest"), obs.unique_title("guest2")),
                         ("Hades II [2-server]", "Hades II [2-guest1]", "Hades II [2-guest2]"))
        self.assertEqual((obs.NAME, obs.OBS_PORT), ("H2T-2", 4456))

    def test_own_window_already_unique_is_not_renamed(self):
        self.patch("list_windows", lambda pid: [{"hwnd": 7, "title": "Hades II [1-guest1]", "class": "c", "width": 1, "height": 1},
                                                {"hwnd": 8, "title": "Hell2Modding", "class": "c", "width": 1, "height": 1}])
        w = obs.game_window(46524, "guest")
        self.assertEqual((w["hwnd"], w["title"], self.renamed), (7, "Hades II [1-guest1]", []))

    def test_own_window_with_the_stock_title_gets_its_unique_title(self):
        self.patch("list_windows", lambda pid: [{"hwnd": 9, "title": "Hades II", "class": "c", "width": 1, "height": 1}])
        w = obs.game_window(46524, "guest2")
        self.assertEqual((w["title"], self.renamed), ("Hades II [1-guest2]", [(9, "Hades II [1-guest2]")]))

    def test_setup_binds_each_role_by_its_title_and_renames_nothing(self):
        created = []

        class Fake:
            def call(self, kind, data=None, allow_fail=False):
                if kind == "GetSceneList":
                    return {"scenes": [{"sceneName": obs.NAME}]}
                if kind == "GetInputList":
                    return {"inputs": []}
                if kind == "CreateInput":
                    created.append(data["inputSettings"]["window"])
                    return {"sceneItemId": len(created)}
                if kind == "GetSceneItemTransform":
                    return {"sceneItemTransform": {"sourceWidth": 960, "sourceHeight": 540}}
                return {}
        windows = {role: {"hwnd": 100 + i, "pid": 10 + i, "class": "c", "exe": "Hades2.exe", "title": obs.unique_title(role)}
                   for i, role in enumerate(("guest", "guest2", "authority"))}
        items = obs.setup_scene(Fake(), "trio", windows)
        self.assertEqual(len(items), 3)
        self.assertEqual(sorted(c.split(":")[0] for c in created),
                         ["Hades II [1-guest1]", "Hades II [1-guest2]", "Hades II [1-server]"])
        self.assertEqual(self.renamed, [])

    def test_setup_guests_layout_binds_only_two_guests_at_1920x540(self):
        created = []
        video_settings = []

        class Fake:
            def call(self, kind, data=None, allow_fail=False):
                if kind == "SetVideoSettings":
                    video_settings.append(data)
                if kind == "GetSceneList":
                    return {"scenes": [{"sceneName": obs.NAME}]}
                if kind == "GetInputList":
                    return {"inputs": [{"inputName": obs.INPUTS["authority"]}]}
                if kind == "CreateInput":
                    created.append(data["inputSettings"]["window"])
                    return {"sceneItemId": len(created)}
                if kind == "GetSceneItemTransform":
                    return {"sceneItemTransform": {"sourceWidth": 960, "sourceHeight": 540}}
                return {}
        windows = {role: {"hwnd": 100 + i, "pid": 10 + i, "class": "c", "exe": "Hades2.exe", "title": obs.unique_title(role)}
                   for i, role in enumerate(("guest", "guest2"))}
        items = obs.setup_scene(Fake(), "guests", windows)
        self.assertEqual(len(items), 2)
        self.assertEqual(sorted(c.split(":")[0] for c in created),
                         ["Hades II [1-guest1]", "Hades II [1-guest2]"])
        self.assertEqual(video_settings[0]["baseWidth"], 1920)
        self.assertEqual(video_settings[0]["baseHeight"], 540)
        self.assertEqual(video_settings[0]["outputWidth"], 1920)
        self.assertEqual(video_settings[0]["outputHeight"], 540)

    def test_setup_guests_stack_ignores_headless_authority_and_binds_960x1080(self):
        created = []
        transforms = []
        video_settings = []

        class Fake:
            def call(self, kind, data=None, allow_fail=False):
                if kind == "SetVideoSettings":
                    video_settings.append(data)
                if kind == "GetSceneList":
                    return {"scenes": [{"sceneName": obs.NAME}]}
                if kind == "GetInputList":
                    return {"inputs": [{"inputName": obs.INPUTS["authority"]}]}
                if kind == "CreateInput":
                    created.append((data["inputName"], data["inputSettings"]["window"]))
                    return {"sceneItemId": len(created)}
                if kind == "GetSceneItemTransform":
                    return {"sceneItemTransform": {"sourceWidth": 960, "sourceHeight": 540}}
                if kind == "SetSceneItemTransform":
                    transforms.append((data["sceneItemId"], data["sceneItemTransform"]))
                return {}

        windows = {
            role: {"hwnd": 200 + i, "pid": 20 + i, "class": "c", "exe": "Hades2.exe", "title": obs.unique_title(role)}
            for i, role in enumerate(("guest", "guest2"))
        }
        items = obs.setup_scene(Fake(), "guests-stack", windows)
        self.assertEqual(len(items), 2)
        self.assertEqual([name for name, _ in created], ["H2T guest", "H2T guest2"])
        self.assertEqual(video_settings[0]["baseWidth"], 960)
        self.assertEqual(video_settings[0]["baseHeight"], 1080)
        self.assertEqual(video_settings[0]["outputWidth"], 960)
        self.assertEqual(video_settings[0]["outputHeight"], 1080)
        self.assertEqual((transforms[0][1]["positionX"], transforms[0][1]["positionY"]), (0.0, 0.0))
        self.assertEqual((transforms[1][1]["positionX"], transforms[1][1]["positionY"]), (0.0, 540.0))


class RebindTests(unittest.TestCase):
    """Instances restarted while their set records (perseat h2tsave: trio stop + recover went black):
    the restarted roles get a new capture bound to their new window, the others keep theirs."""

    def setUp(self):
        import tempfile
        self.tmp = tempfile.TemporaryDirectory()
        self.patched = {}
        self.calls = []
        test = self

        class Fake:
            def call(self, kind, data=None, allow_fail=False):
                test.calls.append((kind, (data or {}).get("inputName")))
                if kind == "CreateInput":
                    return {"sceneItemId": 99}
                if kind == "GetSceneItemTransform":
                    return {"sceneItemTransform": {"sourceWidth": 960, "sourceHeight": 540}}
                return {}

            def close(self):
                pass
        self.patch("try_connect", lambda timeout=3.0: Fake())
        self.patch("physical_pixels", lambda: None)
        self.patch("process_image", lambda pid: "C:/x/Hades2.exe")
        self.patch("set_title", lambda hwnd, title: None)
        windows = {10: 100, 11: 101, 12: 102, 22: 222}   # pid -> hwnd; guest2 restarted as pid 22
        self.patch("list_windows", lambda pid: [{"hwnd": windows[pid], "title": "Hades II", "class": "c", "width": 1, "height": 1}])
        import time as real_time
        self.patch("time", type("T", (), {"sleep": staticmethod(lambda s: None), "time": staticmethod(real_time.time)}))

    def patch(self, name, value):
        self.patched[name] = getattr(obs, name)
        setattr(obs, name, value)

    def tearDown(self):
        for name, value in self.patched.items():
            setattr(obs, name, value)
        self.tmp.cleanup()

    def test_only_restarted_roles_are_rebound(self):
        state = Path(self.tmp.name) / "record-state.json"
        items = [{"role": r, "input": obs.INPUTS[r], "pid": p, "hwnd": h} for r, p, h in
                 (("guest", 10, 100), ("guest2", 11, 101), ("authority", 12, 102))]
        state.write_text(json.dumps({"recording": True, "label": "x", "layout": "trio", "items": items}), encoding="utf-8")
        args = type("A", (), {"state": str(state), "authority_pid": 12, "guest_pid": 10, "guest2_pid": 22})()
        out = obs.cmd_rebind(args)
        self.assertEqual((out["rebound"], sorted(out["kept"])), (["guest2"], ["authority", "guest"]))
        self.assertIn(("RemoveInput", obs.INPUTS["guest2"]), self.calls)
        self.assertIn(("CreateInput", obs.INPUTS["guest2"]), self.calls)
        saved = json.loads(state.read_text(encoding="utf-8"))
        self.assertEqual(({i["role"]: i["pid"] for i in saved["items"]}, saved["rebinds"]), ({"guest": 10, "guest2": 22, "authority": 12}, 1))

    def test_not_recording_does_nothing(self):
        state = Path(self.tmp.name) / "record-state.json"
        state.write_text(json.dumps({"recording": False}), encoding="utf-8")
        args = type("A", (), {"state": str(state), "authority_pid": 1, "guest_pid": 2, "guest2_pid": 3})()
        self.assertEqual(obs.cmd_rebind(args), {"state": "not recording"})
        self.assertEqual(self.calls, [])



class BlackSpanTests(unittest.TestCase):
    """Per-second readback of a recording: an empty canvas (gray mean ~0) is black; the dark game is not."""

    def test_restart_gap_then_content(self):
        self.assertEqual(obs.black_spans([5.1, 0.0, 0.0, 0.0, 4.8, 3.3]), [[1, 4]])

    def test_dark_game_is_content(self):
        self.assertEqual(obs.black_spans([3.3, 4.9, 7.5, 10.9]), [])

    def test_black_to_the_end(self):
        self.assertEqual(obs.black_spans([6.0, 0.0, 0.0]), [[1, 3]])


class ReadyTests(unittest.TestCase):
    """record start waits while OBS answers 207 NotReady (just launched), with a timeout."""

    def setUp(self):
        self.old_time = obs.time
        import time as real_time
        obs.time = type("T", (), {"sleep": staticmethod(lambda s: None), "time": staticmethod(real_time.time)})

    def tearDown(self):
        obs.time = self.old_time

    def fake(self, replies):
        class Fake:
            def call(self, kind, data=None, allow_fail=False):
                return replies.pop(0) if replies else {"outputActive": False}
        return Fake()

    def test_not_ready_then_ready(self):
        replies = [{"_error": {"code": 207}}, {"_error": {"code": 207}}, {"outputActive": False}]
        obs.wait_ready(self.fake(replies), 5)
        self.assertEqual(replies, [])

    def test_other_error_is_raised(self):
        with self.assertRaisesRegex(obs.ObsError, "not ready .*: 600"):
            obs.wait_ready(self.fake([{"_error": {"code": 600, "comment": "x"}}]), 5)

    def test_timeout(self):
        replies = [{"_error": {"code": 207}}] * 1000
        with self.assertRaisesRegex(obs.ObsError, "not ready after 0 s: 207"):
            obs.wait_ready(self.fake(list(replies)), 0)

class FollowTests(unittest.TestCase):
    """The follower beside a recording rebinds a role as soon as its window is recreated (a restart
    by any path, perseat h2tsave), and leaves alive windows and still-restarting roles alone."""

    def setUp(self):
        import tempfile
        self.tmp = tempfile.TemporaryDirectory()
        self.patched = {}
        self.calls = []
        self.alive = {100, 102}           # guest2's window 101 is gone (its instance restarted)
        self.new_windows = {}             # title -> pid once the new window exists
        test = self

        class User32:
            def IsWindow(self, hwnd):
                return hwnd in test.alive
        self.patch("user32", User32())
        self.patch("find_titled_window", lambda title: {"pid": self.new_windows[title]} if title in self.new_windows else None)
        self.patch("game_window", lambda pid, role: {"hwnd": 222, "pid": pid, "class": "c", "exe": "Hades2.exe", "title": obs.unique_title(role)})
        import time as real_time
        self.patch("time", type("T", (), {"sleep": staticmethod(lambda s: None), "time": staticmethod(real_time.time)}))

        class Fake:
            def call(self, kind, data=None, allow_fail=False):
                test.calls.append((kind, (data or {}).get("inputName")))
                if kind == "CreateInput":
                    return {"sceneItemId": 7}
                if kind == "GetSceneItemTransform":
                    return {"sceneItemTransform": {"sourceWidth": 960, "sourceHeight": 540}}
                return {}
        self.obs = Fake()
        self.state = Path(self.tmp.name) / "record-state.json"
        items = [{"role": r, "input": obs.INPUTS[r], "pid": p, "hwnd": h, "title": obs.unique_title(r)} for r, p, h in
                 (("guest", 10, 100), ("guest2", 11, 101), ("authority", 12, 102))]
        self.state.write_text(json.dumps({"recording": True, "layout": "trio", "items": items}), encoding="utf-8")

    def patch(self, name, value):
        self.patched[name] = getattr(obs, name)
        setattr(obs, name, value)

    def tearDown(self):
        for name, value in self.patched.items():
            setattr(obs, name, value)
        self.tmp.cleanup()

    def test_waits_while_restarting_then_rebinds(self):
        self.assertEqual(obs.follow_step(self.obs, self.state), [])        # new window not there yet
        self.assertEqual(self.calls, [])
        self.new_windows[obs.unique_title("guest2")] = 33
        self.assertEqual(obs.follow_step(self.obs, self.state), ["guest2"])
        self.assertIn(("CreateInput", obs.INPUTS["guest2"]), self.calls)
        saved = json.loads(self.state.read_text(encoding="utf-8"))
        self.assertEqual(({i["role"]: i["pid"] for i in saved["items"]}, saved["rebinds"]), ({"guest": 10, "guest2": 33, "authority": 12}, 1))
        self.alive.add(222)
        self.calls.clear()
        self.assertEqual(obs.follow_step(self.obs, self.state), [])        # bound again: nothing to do
        self.assertEqual(self.calls, [])

    def test_stopped_recording_is_left_alone(self):
        self.state.write_text(json.dumps({"recording": False}), encoding="utf-8")
        self.assertEqual(obs.follow_step(self.obs, self.state), [])


if __name__ == "__main__":
    unittest.main()
