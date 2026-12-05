"""Offline tests for D114: h2t-voice-prompt-v1 voice packs and the party voice bus.

Covers strict pack validation (overlong prompt, control chars, non-UTF-8, path
traversal ids, malicious extensions, Zip-Slip), the four built-in packs and their
voiceHash, safe zip import and mock-HTTP fetch (GitHub raw rewrite, community
index), the three-party text stream (2 humans + 1 Agent: throttled interims never
enter history, finals notify the Agent by name and trigger its reply), voicePrompt
sync with GPU/CPU fallback and voiceHash cache, playback policies and per-seat mute,
JSONL/loopback transports, D106 StreamingVoiceInput glue and both CLIs.
"""

from __future__ import annotations

import contextlib
import io
import json
import math
import os
import stat
import struct
import subprocess
import sys
import tempfile
import unicodedata
import unittest
import urllib.request
import zipfile
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
PLAYER_DIR = ROOT / "tools" / "player"
if str(PLAYER_DIR) not in sys.path:
    sys.path.insert(0, str(PLAYER_DIR))

import blackboard  # noqa: E402
import party_voice_bus as pvb  # noqa: E402
import voice_io  # noqa: E402
import voice_pack as vp  # noqa: E402

BUILTIN_IDS = {"starlight_catgirl", "moyuan_guide", "calm_tactician", "bright_companion"}
PINNED_HASHES = {
    "starlight_catgirl": "172b78907684",
    "moyuan_guide": "a98b32108514",
    "calm_tactician": "bdb1e5a492d8",
    "bright_companion": "a299f6227df7",
}


def _pack_dict(**over: Any) -> dict[str, Any]:
    d: dict[str, Any] = {
        "schemaVersion": "h2t-voice-prompt-v1",
        "id": "test_voice",
        "name": "测试声线",
        "author": "tester",
        "language": "zh-CN",
        "description": "用于单元测试的声线。",
        "voicePrompt": "温柔清亮的中文少女声线，语速适中。",
        "fallback": {"kokoro": "zf_001", "edge": "zh-CN-XiaoyiNeural"},
        "tags": ["test"],
    }
    d.update(over)
    return d


def _pack_bytes(**over: Any) -> bytes:
    return json.dumps(_pack_dict(**over), ensure_ascii=False).encode("utf-8")


def _zip_bytes(
    entries: list[tuple[str, bytes]], symlink_names: tuple[str, ...] = (), compression: int = zipfile.ZIP_DEFLATED
) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=compression) as zf:
        for name, data in entries:
            info = zipfile.ZipInfo(name)
            info.compress_type = compression
            if name in symlink_names:
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
            zf.writestr(info, data)
    return buf.getvalue()


def _make_pcm(freq_hz: float, duration_ms: int, amp: int, sample_rate: int = 16000) -> bytes:
    n = int(sample_rate * duration_ms / 1000)
    samples = [int(amp * math.sin(2.0 * math.pi * freq_hz * i / sample_rate)) for i in range(n)]
    return struct.pack(f"<{n}h", *samples)


class _FakeClock:
    def __init__(self) -> None:
        self.ms = 0

    def __call__(self) -> float:
        return self.ms / 1000.0


class _MockHttp:
    def __init__(self, routes: dict[str, bytes]) -> None:
        self.routes = routes
        self.calls: list[str] = []

    def __call__(self, url: str, max_bytes: int) -> bytes:
        self.calls.append(url)
        if url not in self.routes:
            raise OSError(f"404 {url}")
        return self.routes[url]


class _RecordingTTS(voice_io.MockTTSBackend):
    def __init__(self, tier: str) -> None:
        super().__init__(duration_sec=0.02)
        self.tier = tier
        self.profiles: list[Any] = []

    def synthesize(self, text: str, profile: voice_io.VoiceProfile) -> voice_io.SynthesizedAudio:
        self.profiles.append(profile)
        return super().synthesize(text, profile)


def _builtin(pack_id: str) -> vp.VoicePack:
    return vp.VoicePackRegistry.default().require(pack_id)


# ----------------------------------------------------------- voice packs ---


class TestBuiltinVoicePacks(unittest.TestCase):
    def test_four_official_packs_load_with_pinned_hashes(self) -> None:
        packs = {p.id: p for p in vp.load_builtin_packs()}
        self.assertEqual(set(packs), BUILTIN_IDS)
        for pid, pack in packs.items():
            self.assertEqual(pack.voice_hash, PINNED_HASHES[pid], pid)
            self.assertEqual(pack.voice_hash, vp.compute_voice_hash(pack.language, pack.voice_prompt, pack.fallback_map))
            self.assertLessEqual(len(pack.voice_prompt), vp.MAX_PROMPT_CHARS)
            self.assertEqual(pack.language, "zh-CN")
            self.assertEqual(pack.qwen3_language, "Chinese")
            self.assertTrue(pack.edge_voice and pack.edge_voice.endswith("Neural"))
            self.assertIsNotNone(pack.kokoro_sid)
            raw = (vp.BUILTIN_DIR / f"{pid}.voice.json").read_bytes()
            self.assertFalse(raw.startswith(b"\xef\xbb\xbf"), f"{pid} has a BOM")
            self.assertEqual(json.loads(raw.decode("utf-8"))["voiceHash"], PINNED_HASHES[pid])
        self.assertEqual(len({p.voice_hash for p in packs.values()}), 4)
        self.assertEqual(packs["starlight_catgirl"].kokoro_sid, 3)
        self.assertEqual(packs["moyuan_guide"].kokoro_sid, 4)
        self.assertEqual(packs["calm_tactician"].kokoro_sid, 58)

    def test_schema_file_matches_code(self) -> None:
        on_disk = json.loads(vp.SCHEMA_FILE.read_text(encoding="utf-8"))
        self.assertEqual(on_disk, vp.VOICE_PACK_JSON_SCHEMA)
        self.assertEqual(on_disk["properties"]["voicePrompt"]["maxLength"], 240)
        self.assertFalse(on_disk["additionalProperties"])

    def test_registry_lookup_by_id_and_hash(self) -> None:
        reg = vp.VoicePackRegistry.default()
        self.assertEqual(len(reg), 4)
        self.assertIn("moyuan_guide", reg)
        self.assertEqual(reg.by_hash(PINNED_HASHES["calm_tactician"]).id, "calm_tactician")
        with self.assertRaises(KeyError):
            reg.require("nope")
        clash = vp.validate_pack_dict(_pack_dict(id="moyuan_guide"))
        with self.assertRaises(vp.VoicePackError) as cm:
            reg.add(clash)
        self.assertEqual(cm.exception.code, "duplicate_id")


class TestVoicePackValidation(unittest.TestCase):
    def assertCode(self, code: str, fn: Any, *args: Any, **kw: Any) -> vp.VoicePackError:
        with self.assertRaises(vp.VoicePackError) as cm:
            fn(*args, **kw)
        self.assertEqual(cm.exception.code, code, str(cm.exception))
        return cm.exception

    def test_valid_pack_normalizes(self) -> None:
        p = vp.parse_pack_bytes(_pack_bytes(tags=["a", "a", "b"], name="  名字  "))
        self.assertEqual(p.tags, ("a", "b"))
        self.assertEqual(p.name, "名字")
        self.assertEqual(len(p.voice_hash), 12)
        self.assertEqual(p.kokoro_sid, 3)

    def test_prompt_length_limit(self) -> None:
        vp.validate_pack_dict(_pack_dict(voicePrompt="声" * 240))
        err = self.assertCode("too_long", vp.validate_pack_dict, _pack_dict(voicePrompt="声" * 241))
        self.assertEqual(err.field, "voicePrompt")
        self.assertCode("empty", vp.validate_pack_dict, _pack_dict(voicePrompt="   "))

    def test_hash_depends_only_on_sound_fields(self) -> None:
        base = vp.validate_pack_dict(_pack_dict()).voice_hash
        same = vp.validate_pack_dict(_pack_dict(name="别名", author="x", tags=[], description="", id="other")).voice_hash
        self.assertEqual(base, same)
        self.assertNotEqual(base, vp.validate_pack_dict(_pack_dict(voicePrompt="低沉的男声")).voice_hash)
        self.assertNotEqual(base, vp.validate_pack_dict(_pack_dict(fallback={"edge": "zh-CN-XiaoyiNeural"})).voice_hash)
        self.assertNotEqual(base, vp.validate_pack_dict(_pack_dict(language="zh-TW")).voice_hash)
        nfd = unicodedata.normalize("NFD", "café voice")
        nfc = unicodedata.normalize("NFC", "café voice")
        self.assertNotEqual(nfd, nfc)
        self.assertEqual(
            vp.validate_pack_dict(_pack_dict(voicePrompt=nfd)).voice_hash,
            vp.validate_pack_dict(_pack_dict(voicePrompt=nfc)).voice_hash,
        )

    def test_declared_hash_verified(self) -> None:
        good = vp.validate_pack_dict(_pack_dict()).voice_hash
        vp.validate_pack_dict(_pack_dict(voiceHash=good))
        self.assertCode("hash_mismatch", vp.validate_pack_dict, _pack_dict(voiceHash="000000000000"))
        self.assertCode("bad_format", vp.validate_pack_dict, _pack_dict(voiceHash="XYZ"))

    def test_control_and_bidi_characters_rejected(self) -> None:
        self.assertCode("control_char", vp.validate_pack_dict, _pack_dict(voicePrompt="甜美\x07声线"))
        self.assertCode("control_char", vp.validate_pack_dict, _pack_dict(voicePrompt="第一行\n第二行"))
        self.assertCode("control_char", vp.validate_pack_dict, _pack_dict(name="evil\u202egnp.exe"))
        self.assertCode("control_char", vp.validate_pack_dict, _pack_dict(author="a\u200bb"))
        self.assertCode("control_char", vp.validate_pack_dict, _pack_dict(tags=["ok", "bad\x1b[31m"]))
        self.assertCode("control_char", vp.validate_pack_dict, _pack_dict(name="a\ud800b"))
        p = vp.validate_pack_dict(_pack_dict(description="第一行\n第二行"))
        self.assertIn("\n", p.description)

    def test_non_utf8_and_bad_json_rejected(self) -> None:
        self.assertCode("not_utf8", vp.parse_pack_bytes, b"\xff\xfe" + "{}".encode("utf-16-le"))
        self.assertCode("not_utf8", vp.parse_pack_bytes, _pack_bytes().decode("utf-8").encode("gbk"))
        self.assertCode("bad_json", vp.parse_pack_bytes, b"{not json")
        self.assertCode("bad_json", vp.parse_pack_bytes, b'{"id": "a", "id": "b"}')
        self.assertCode("bad_json", vp.parse_pack_bytes, b'{"x": NaN}')
        self.assertCode("not_object", vp.parse_pack_bytes, b"[1, 2]")
        self.assertCode("too_large", vp.parse_pack_bytes, b" " * (vp.MAX_PACK_BYTES + 1))
        # UTF-8 with BOM (Windows Notepad) is accepted.
        self.assertEqual(vp.parse_pack_bytes(b"\xef\xbb\xbf" + _pack_bytes()).id, "test_voice")

    def test_structure_rules(self) -> None:
        self.assertCode("unknown_field", vp.validate_pack_dict, _pack_dict(script="os.system('x')"))
        d = _pack_dict()
        del d["voicePrompt"]
        self.assertCode("missing_field", vp.validate_pack_dict, d)
        self.assertCode("bad_schema_version", vp.validate_pack_dict, _pack_dict(schemaVersion="h2t-voice-prompt-v2"))
        self.assertCode("bad_type", vp.validate_pack_dict, _pack_dict(name=5))
        self.assertCode("bad_format", vp.validate_pack_dict, _pack_dict(language="Chinese!"))
        self.assertCode("too_long", vp.validate_pack_dict, _pack_dict(tags=[f"t{i}" for i in range(13)]))

    def test_path_traversal_and_reserved_ids_rejected(self) -> None:
        for bad in ("../evil", "..", "a/b", "a\\b", "C:evil", "Upper", ".hidden", "a.b", "", "x" * 65, "evil_"):
            self.assertCode("bad_format", vp.validate_pack_dict, _pack_dict(id=bad))
        self.assertCode("reserved_name", vp.validate_pack_dict, _pack_dict(id="con"))
        self.assertCode("reserved_name", vp.validate_pack_dict, _pack_dict(id="lpt1"))

    def test_fallback_rules(self) -> None:
        self.assertCode("unknown_field", vp.validate_pack_dict, _pack_dict(fallback={"kokoro": "zf_001", "cmd": "rm"}))
        self.assertCode("missing_field", vp.validate_pack_dict, _pack_dict(fallback={}))
        self.assertCode("bad_format", vp.validate_pack_dict, _pack_dict(fallback={"edge": "../../voice"}))
        self.assertCode("bad_format", vp.validate_pack_dict, _pack_dict(fallback={"kokoro": "sid:abc"}))
        p = vp.validate_pack_dict(_pack_dict(fallback={"kokoro": "sid:58"}))
        self.assertEqual((p.kokoro_sid, p.edge_voice), (58, None))
        self.assertIsNone(vp.resolve_kokoro_sid("zf_999"))

    def test_sample_url_https_only(self) -> None:
        vp.validate_pack_dict(_pack_dict(sampleUrl="https://example.com/a.mp3"))
        for bad in ("http://example.com/a.mp3", "javascript:alert(1)", "file:///C:/x.wav", "https://u:p@example.com/a"):
            self.assertCode("bad_url", vp.validate_pack_dict, _pack_dict(sampleUrl=bad))

    def test_file_extension_rules_and_scan(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            (d / "good.voice.json").write_bytes(_pack_bytes(id="good_one"))
            (d / "dup.voice.json").write_bytes(_pack_bytes(id="good_one", name="另一个"))
            (d / "broken.voice.json").write_bytes(_pack_bytes(voicePrompt="长" * 300))
            (d / "payload.exe").write_bytes(b"MZ\x90\x00")
            (d / "plain.json").write_bytes(_pack_bytes(id="plain"))
            for name in ("payload.exe", "plain.json", "x.voice.json.exe", "x.voice.json.lua"):
                (d / name).write_bytes(_pack_bytes())
                self.assertCode("bad_extension", vp.load_pack_file, d / name)
            res = vp.scan_dir(d)
            self.assertEqual([p.id for p in res.packs], ["good_one"])
            self.assertEqual(sorted(e.code for e in res.errors), ["duplicate_id", "too_long"])

    def test_install_pack_conflicts_and_idempotence(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pack = vp.validate_pack_dict(_pack_dict())
            path = vp.install_pack(pack, td)
            self.assertEqual(path.name, "test_voice.voice.json")
            self.assertEqual(vp.load_pack_file(path), pack)
            self.assertEqual(vp.install_pack(pack, td), path)  # identical: no-op
            other = vp.validate_pack_dict(_pack_dict(voicePrompt="另一种声线"))
            self.assertCode("exists", vp.install_pack, other, td)
            vp.install_pack(other, td, overwrite=True)
            self.assertEqual(vp.load_pack_file(path).voice_prompt, "另一种声线")
            self.assertEqual(sorted(os.listdir(td)), ["test_voice.voice.json"])


class TestVoicePackZip(unittest.TestCase):
    def test_valid_zip_installs_all_packs(self) -> None:
        data = _zip_bytes(
            [
                ("pack/README.md", b"# demo"),
                ("pack/LICENSE", b"MIT"),
                ("pack/a.voice.json", _pack_bytes(id="zip_a")),
                ("pack/nested/b.voice.json", _pack_bytes(id="zip_b", voicePrompt="低沉男声")),
            ]
        )
        with tempfile.TemporaryDirectory() as td:
            packs = vp.import_zip(data, td)
            self.assertEqual(sorted(p.id for p in packs), ["zip_a", "zip_b"])
            self.assertEqual(sorted(os.listdir(td)), ["zip_a.voice.json", "zip_b.voice.json"])

    def _assert_rejected(self, entries: list[tuple[str, bytes]], code: str, symlinks: tuple[str, ...] = ()) -> None:
        with tempfile.TemporaryDirectory() as td:
            outer = Path(td)
            dest = outer / "dest"
            with self.assertRaises(vp.VoicePackError) as cm:
                vp.import_zip(_zip_bytes(entries, symlinks), dest)
            self.assertEqual(cm.exception.code, code, str(cm.exception))
            self.assertFalse(dest.exists() and any(dest.iterdir()), "nothing may be installed")
            self.assertEqual([p.name for p in outer.iterdir() if p.name != "dest"], [])

    def test_zip_slip_entries_reject_whole_archive(self) -> None:
        good = ("ok.voice.json", _pack_bytes(id="ok_pack"))
        for evil in (
            "../evil.voice.json",
            "pack/../../evil.voice.json",
            "/abs/evil.voice.json",
            "\\abs\\evil.voice.json",
            "C:/Windows/evil.voice.json",
            "..\\evil.voice.json",
        ):
            self._assert_rejected([good, (evil, _pack_bytes(id="evil"))], "zip_slip")

    def test_symlink_entry_rejected(self) -> None:
        self._assert_rejected(
            [("ok.voice.json", _pack_bytes(id="ok_pack")), ("link.voice.json", b"../../etc/passwd")],
            "zip_slip",
            symlinks=("link.voice.json",),
        )

    def test_malicious_extensions_reject_whole_archive(self) -> None:
        good = ("ok.voice.json", _pack_bytes(id="ok_pack"))
        for evil in ("payload.exe", "run.bat", "hook.py", "mod.lua", "x.dll", "x.voice.json.exe", "x.ps1"):
            self._assert_rejected([good, (evil, b"MZ")], "bad_extension")

    def test_invalid_pack_or_duplicate_aborts_all(self) -> None:
        good = ("ok.voice.json", _pack_bytes(id="ok_pack"))
        self._assert_rejected([good, ("bad.voice.json", _pack_bytes(id="bad_one", voicePrompt="x" * 241))], "too_long")
        self._assert_rejected([good, ("again.voice.json", _pack_bytes(id="ok_pack"))], "duplicate_id")
        self._assert_rejected([("README.md", b"no packs")], "empty")

    def test_zip_bomb_limits(self) -> None:
        many = [(f"f{i}.txt", b"x") for i in range(vp.MAX_ZIP_ENTRIES + 1)]
        self._assert_rejected(many, "zip_bomb")
        big = [("ok.voice.json", _pack_bytes(id="ok_pack")), ("big.txt", b"0" * (vp.MAX_ZIP_UNCOMPRESSED_BYTES + 1))]
        self.assertLess(len(_zip_bytes(big)), vp.MAX_ZIP_BYTES, "compressed bomb is small on the wire")
        self._assert_rejected(big, "zip_bomb")
        with self.assertRaises(vp.VoicePackError) as cm:
            vp.import_zip(_zip_bytes(big, compression=zipfile.ZIP_STORED))
        self.assertEqual(cm.exception.code, "too_large")
        with self.assertRaises(vp.VoicePackError) as cm:
            vp.import_zip(b"not a zip at all")
        self.assertEqual(cm.exception.code, "bad_zip")


class TestVoicePackRemote(unittest.TestCase):
    def test_github_blob_link_rewritten_to_raw(self) -> None:
        self.assertEqual(
            vp.normalize_remote_url("https://github.com/h2t/voices/blob/main/packs/neko.voice.json"),
            "https://raw.githubusercontent.com/h2t/voices/main/packs/neko.voice.json",
        )
        rel = "https://github.com/h2t/voices/releases/download/v1/pack.zip"
        self.assertEqual(vp.normalize_remote_url(rel), rel)
        for bad in ("http://github.com/x.voice.json", "ftp://x/y.zip", "https://user:pw@github.com/x.zip", "file:///C:/x.zip"):
            with self.assertRaises(vp.VoicePackError) as cm:
                vp.normalize_remote_url(bad)
            self.assertEqual(cm.exception.code, "bad_url")

    def test_fetch_single_pack_and_expected_hash(self) -> None:
        url = "https://raw.githubusercontent.com/h2t/voices/main/neko.voice.json"
        body = _pack_bytes(id="neko")
        http = _MockHttp({url: body})
        good_hash = vp.parse_pack_bytes(body).voice_hash
        with tempfile.TemporaryDirectory() as td:
            packs = vp.fetch_voice_pack(
                "https://github.com/h2t/voices/blob/main/neko.voice.json", td, http_get=http, expected_hash=good_hash
            )
            self.assertEqual([p.id for p in packs], ["neko"])
            self.assertEqual(http.calls, [url])
            self.assertTrue((Path(td) / "neko.voice.json").is_file())
        with tempfile.TemporaryDirectory() as td:
            with self.assertRaises(vp.VoicePackError) as cm:
                vp.fetch_voice_pack(url, td, http_get=http, expected_hash="0" * 12)
            self.assertEqual(cm.exception.code, "hash_mismatch")
            self.assertEqual(os.listdir(td), [])

    def test_fetch_release_zip(self) -> None:
        url = "https://github.com/h2t/voices/releases/download/v1/community.zip"
        http = _MockHttp({url: _zip_bytes([("a.voice.json", _pack_bytes(id="rel_a")), ("README.md", b"hi")])})
        with tempfile.TemporaryDirectory() as td:
            packs = vp.fetch_voice_pack(url, td, http_get=http)
            self.assertEqual([p.id for p in packs], ["rel_a"])
            self.assertEqual(os.listdir(td), ["rel_a.voice.json"])
        evil = _MockHttp({url: _zip_bytes([("../../x.voice.json", _pack_bytes(id="x_pack"))])})
        with self.assertRaises(vp.VoicePackError) as cm:
            vp.fetch_voice_pack(url, None, http_get=evil)
        self.assertEqual(cm.exception.code, "zip_slip")

    def test_community_index_verifies_each_hash(self) -> None:
        base = "https://raw.githubusercontent.com/h2t/voices/main/"
        a, b = _pack_bytes(id="idx_a"), _pack_bytes(id="idx_b", voicePrompt="沙哑的大叔声线")
        ha, hb = vp.parse_pack_bytes(a).voice_hash, vp.parse_pack_bytes(b).voice_hash
        index = {
            "schemaVersion": "h2t-voice-index-v1",
            "packs": [
                {"id": "idx_a", "url": "packs/idx_a.voice.json", "voiceHash": ha},
                {"id": "idx_b", "url": base + "packs/idx_b.voice.json", "voiceHash": hb},
            ],
        }
        routes = {
            base + "index.json": json.dumps(index).encode(),
            base + "packs/idx_a.voice.json": a,
            base + "packs/idx_b.voice.json": b,
        }
        with tempfile.TemporaryDirectory() as td:
            packs = vp.fetch_voice_pack(base + "index.json", td, http_get=_MockHttp(routes))
            self.assertEqual(sorted(p.id for p in packs), ["idx_a", "idx_b"])
            self.assertEqual(sorted(os.listdir(td)), ["idx_a.voice.json", "idx_b.voice.json"])
        index["packs"][1]["voiceHash"] = ha  # tampered pack content vs index
        routes[base + "index.json"] = json.dumps(index).encode()
        with tempfile.TemporaryDirectory() as td:
            with self.assertRaises(vp.VoicePackError) as cm:
                vp.fetch_voice_pack(base + "index.json", td, http_get=_MockHttp(routes))
            self.assertEqual(cm.exception.code, "hash_mismatch")
            self.assertEqual(os.listdir(td), [], "index install is all-or-nothing")

    def test_index_with_insecure_url_rejected(self) -> None:
        base = "https://example.org/voices/index.json"
        bad = {"schemaVersion": "h2t-voice-index-v1", "packs": [{"id": "x_pack", "url": "http://evil/x.voice.json", "voiceHash": "0" * 12}]}
        with self.assertRaises(vp.VoicePackError) as cm:
            vp.parse_index_bytes(json.dumps(bad).encode(), base_url=base)
        self.assertEqual(cm.exception.code, "bad_url")

    def test_transport_errors_and_limits(self) -> None:
        url = "https://example.org/x.voice.json"
        with self.assertRaises(vp.VoicePackError) as cm:
            vp.fetch_voice_pack(url, None, http_get=_MockHttp({}))
        self.assertEqual(cm.exception.code, "http_error")
        with self.assertRaises(vp.VoicePackError) as cm:
            vp.fetch_voice_pack(url, None, http_get=lambda u, n: b" " * (n + 1))
        self.assertEqual(cm.exception.code, "too_large")
        with self.assertRaises(vp.VoicePackError) as cm:
            vp.fetch_voice_pack("https://example.org/tool.exe", None, http_get=_MockHttp({}))
        self.assertEqual(cm.exception.code, "bad_extension")

    def test_default_fetcher_refuses_https_to_http_redirect(self) -> None:
        handler = vp._HttpsOnlyRedirect()
        req = urllib.request.Request("https://github.com/x.zip")
        with self.assertRaises(vp.VoicePackError) as cm:
            handler.redirect_request(req, None, 302, "Found", {}, "http://evil.example/x.zip")
        self.assertEqual(cm.exception.code, "bad_url")
        ok = handler.redirect_request(req, None, 302, "Found", {}, "https://objects.githubusercontent.com/x.zip")
        self.assertEqual(ok.full_url, "https://objects.githubusercontent.com/x.zip")


class TestVoicePackCLI(unittest.TestCase):
    def _run(self, argv: list[str], **kw: Any) -> tuple[int, str]:
        out = io.StringIO()
        code = vp.main(argv, stdout=out, **kw)
        return code, out.getvalue()

    def test_list_show_hash_schema_json(self) -> None:
        code, out = self._run(["list", "--json"])
        self.assertEqual(code, 0)
        data = json.loads(out)
        self.assertEqual({p["id"]: p["voiceHash"] for p in data["packs"]}, PINNED_HASHES)
        code, out = self._run(["show", "calm_tactician", "--json"])
        self.assertEqual((code, json.loads(out)["pack"]["fallback"]["kokoro"]), (0, "sid:58"))
        code, out = self._run(["show", "missing", "--json"])
        self.assertEqual((code, json.loads(out)["error"]["code"]), (1, "not_found"))
        code, out = self._run(["hash", str(vp.BUILTIN_DIR / "moyuan_guide.voice.json")])
        self.assertEqual((code, out.strip()), (0, PINNED_HASHES["moyuan_guide"]))
        code, out = self._run(["schema"])
        self.assertEqual(json.loads(out), vp.VOICE_PACK_JSON_SCHEMA)

    def test_validate_import_fetch(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            (d / "bad.voice.json").write_bytes(_pack_bytes(voicePrompt="长" * 241))
            good = str(vp.BUILTIN_DIR / "starlight_catgirl.voice.json")
            code, out = self._run(["validate", good, str(d / "bad.voice.json"), "--json"])
            res = json.loads(out)
            self.assertEqual(code, 1)
            self.assertEqual([r["ok"] for r in res["results"]], [True, False])
            self.assertEqual(res["results"][1]["error"]["code"], "too_long")
            zpath = d / "bundle.zip"
            zpath.write_bytes(_zip_bytes([("a.voice.json", _pack_bytes(id="cli_a"))]))
            code, out = self._run(["import", str(zpath), "--dry-run", "--json"])
            self.assertEqual((code, json.loads(out)["installed"]), (0, False))
            self.assertFalse((d / "inst").exists())
            code, out = self._run(["import", str(zpath), "--dest", str(d / "inst"), "--json"])
            self.assertEqual(code, 0)
            self.assertTrue((d / "inst" / "cli_a.voice.json").is_file())
            url = "https://example.org/v/cli_b.voice.json"
            code, out = self._run(
                ["fetch", url, "--dest", str(d / "inst"), "--json"], http_get=_MockHttp({url: _pack_bytes(id="cli_b")})
            )
            self.assertEqual((code, json.loads(out)["packs"][0]["id"]), (0, "cli_b"))
            code, out = self._run(["list", "--dir", str(d / "inst"), "--json"])
            self.assertEqual(len(json.loads(out)["packs"]), 6)

    def test_usage_errors_and_help(self) -> None:
        with contextlib.redirect_stdout(io.StringIO()) as buf:
            self.assertEqual(vp.main(["--help"]), 0)
        self.assertIn("h2t-voice-prompt-v1", buf.getvalue())
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(vp.main(["import", "x.zip"]), 2)  # --dest or --dry-run required
            self.assertEqual(vp.main([]), 2)

    def test_script_entry_prints_utf8_json(self) -> None:
        env = dict(os.environ)
        env.pop("PYTHONIOENCODING", None)
        env["PYTHONUTF8"] = "0"
        proc = subprocess.run(
            [sys.executable, str(PLAYER_DIR / "voice_pack.py"), "list", "--json"],
            capture_output=True,
            env=env,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", "replace"))
        data = json.loads(proc.stdout.decode("utf-8"))
        self.assertIn("星光 · 元气猫娘", [p["name"] for p in data["packs"]])


# ------------------------------------------------------------- wire codec ---


class TestPartyWire(unittest.TestCase):
    def _final(self, **over: Any) -> dict[str, Any]:
        ev = {
            "type": "final",
            "utteranceId": "s1-abc",
            "seat": 1,
            "senderName": "Alice",
            "voiceHash": PINNED_HASHES["starlight_catgirl"],
            "text": "左边有精英怪",
            "source": "voice",
        }
        ev.update(over)
        return ev

    def test_events_are_tiny_text_and_never_audio(self) -> None:
        data = pvb.encode_event(self._final(origin="client-a", ts=1.5))
        self.assertLess(len(data), 260)
        self.assertEqual(pvb.decode_event(data)["text"], "左边有精英怪")
        for key in ("audio", "pcm", "wav", "opus", "audioB64"):
            with self.assertRaises(pvb.PartyEventError) as cm:
                pvb.encode_event(self._final(**{key: "AAAA"}))
            self.assertEqual(cm.exception.code, "audio_forbidden")

    def test_descriptor_hash_must_match_content(self) -> None:
        pack = _builtin("starlight_catgirl")
        ev = pvb.SeatVoice.from_pack(1, "Alice", pack).to_event()
        self.assertEqual(pvb.validate_event(ev)["voiceHash"], pack.voice_hash)
        spoof = dict(ev, voicePrompt="完全不同的声线")
        with self.assertRaises(pvb.PartyEventError) as cm:
            pvb.validate_event(spoof)
        self.assertEqual(cm.exception.code, "hash_mismatch")
        long_prompt = dict(ev, voicePrompt="声" * 241)
        with self.assertRaises(pvb.PartyEventError) as cm:
            pvb.validate_event(long_prompt)
        self.assertEqual(cm.exception.code, "bad_descriptor")

    def test_malformed_events_rejected_unknown_keys_dropped(self) -> None:
        bad = [
            self._final(seat=0),
            self._final(seat=True),
            self._final(seat=99),
            self._final(type="voice_raw"),
            self._final(source="bot"),
            self._final(text=""),
            self._final(text="x" * 501),
            self._final(text="bell\x07"),
            self._final(utteranceId="../x"),
            self._final(voiceHash="nothex"),
            self._final(v=2),
            self._final(origin="has space"),
        ]
        for ev in bad:
            with self.assertRaises(pvb.PartyEventError, msg=str(ev)):
                pvb.validate_event(ev)
        norm = pvb.validate_event(self._final(extra="ignored", depth=1, replyTo="s3-x"))
        self.assertNotIn("extra", norm)
        self.assertEqual((norm["depth"], norm["replyTo"]), (1, "s3-x"))
        with self.assertRaises(pvb.PartyEventError):
            pvb.decode_event(b"\xff\xfe")
        with self.assertRaises(pvb.PartyEventError):
            pvb.decode_event(b"{" + b" " * pvb.MAX_EVENT_BYTES + b"}")

    def test_find_mentions_precise(self) -> None:
        names = {3: ["星光"], 4: ["星光二号"], 5: ["Ann"], 6: ["Annabel"]}
        self.assertEqual(pvb.find_mentions("星光二号快回来", names), (4,))
        self.assertEqual(pvb.find_mentions("星光和星光二号都过来", names), (3, 4))
        self.assertEqual(pvb.find_mentions("annabel, cover me", names), (6,))
        self.assertEqual(pvb.find_mentions("ANN help", names), (5,))
        self.assertEqual(pvb.find_mentions("Annex is a room", names), ())
        self.assertEqual(pvb.find_mentions("@all 集合", names, all_seats=[3, 4]), (3, 4))
        self.assertEqual(pvb.find_mentions("没人被点名", names), ())


# -------------------------------------------------------------------- bus ---


class _Party:
    """Two human clients (Alice seat 1, Bob seat 2) + an Agent client (星光 seat 3)."""

    def __init__(self, *, agent_reply: bool = True, clock: _FakeClock | None = None, **bus_kw: Any) -> None:
        self.hub = pvb.InMemoryPartyHub()
        self.clock = clock or _FakeClock()
        self.captions: dict[str, list[Any]] = {"a": [], "b": [], "c": []}
        self.notices: list[pvb.AgentNotice] = []

        def mk(eid: str, key: str, **kw: Any) -> pvb.PartyVoiceBus:
            return pvb.PartyVoiceBus(
                self.hub.connect(eid),
                clock=self.clock,
                on_caption=lambda cap, seat, k=key: self.captions[k].append((seat, cap)),
                **{**bus_kw, **kw},
            )

        self.a = mk("client-a", "a")
        self.b = mk("client-b", "b")
        self.c = mk("client-c", "c")
        self.a.add_participant(1, "Alice", _builtin("bright_companion"))
        self.b.add_participant(2, "Bob", _builtin("calm_tactician"))

        def agent_cb(notice: pvb.AgentNotice) -> str | None:
            self.notices.append(notice)
            if agent_reply and notice.addressed:
                return f"收到，{notice.message.sender_name}！我去盯住。"
            return None

        self.c.add_participant(3, "星光", _builtin("starlight_catgirl"), kind="agent", aliases=["猫猫"], on_message=agent_cb)
        for bus in (self.a, self.b, self.c):
            bus.join()


class TestPartyVoiceBus(unittest.TestCase):
    def test_join_syncs_descriptors_including_late_joiner(self) -> None:
        p = _Party()
        for bus in (p.a, p.b, p.c):
            self.assertEqual(sorted(bus.roster), [1, 2, 3])
            self.assertEqual(bus.roster[3].voice_hash, PINNED_HASHES["starlight_catgirl"])
            self.assertEqual(bus.roster[3].kind, "agent")
            self.assertEqual(bus.roster[2].voice_prompt, _builtin("calm_tactician").voice_prompt)
        late = pvb.PartyVoiceBus(p.hub.connect("client-d"))
        late.add_participant(4, "Dora", _builtin("moyuan_guide"))
        late.join()
        self.assertEqual(sorted(late.roster), [1, 2, 3, 4])
        self.assertEqual(p.a.roster[4].sender_name, "Dora")
        self.assertEqual(p.a.roster[4].fallback_map, {"kokoro": "zf_002", "edge": "zh-CN-XiaoxiaoNeural"})

    def test_interim_throttled_never_floods_history(self) -> None:
        p = _Party()
        uid = "s1-utt1"
        sent = []
        phrase = "先别急着冲等我买祝福"
        for i in range(11):
            p.clock.ms = i * 50
            sent.append(p.a.publish_interim(1, uid, phrase[: i % len(phrase) + 1]))
        self.assertEqual(sent, [True, False, False, False, False, True, False, False, False, False, True])
        self.assertEqual(p.a.stats["interim_sent"], 3)
        self.assertEqual(p.a.stats["interim_suppressed"], 8)
        self.assertEqual(p.b.stats["interim_received"], 3)
        for bus in (p.a, p.b, p.c):
            self.assertEqual(bus.history, [], "interims never enter chat history")
            self.assertEqual(bus.captions[1].text, phrase[: 10 % len(phrase) + 1])
        # Identical text is suppressed even after the interval.
        p.clock.ms = 2000
        self.assertFalse(p.a.publish_interim(1, uid, phrase[: 10 % len(phrase) + 1]))
        # A trailing throttled interim can be flushed by a UI tick.
        p.clock.ms = 2005
        self.assertTrue(p.a.publish_interim(1, uid, phrase[:5]))
        p.clock.ms = 2010
        self.assertFalse(p.a.publish_interim(1, uid, phrase))
        self.assertEqual(p.a.flush_interims(), 0, "interval not elapsed yet")
        self.assertEqual(p.b.captions[1].text, phrase[:5])
        p.clock.ms = 2300
        self.assertEqual(p.a.flush_interims(), 1)
        self.assertEqual(p.b.captions[1].text, phrase)
        msg = p.a.publish_final(1, uid, phrase)
        self.assertIsNotNone(msg)
        for bus in (p.a, p.b, p.c):
            self.assertEqual([m.text for m in bus.history], [phrase])
            self.assertNotIn(1, bus.captions)
        self.assertEqual(p.captions["b"][-1], (1, None))
        # A stale interim arriving after the final is ignored everywhere.
        p.clock.ms = 5000
        self.assertFalse(p.a.publish_interim(1, uid, "迟到的字幕"))
        p.b.handle_event({"type": "interim", "utteranceId": uid, "seat": 1, "senderName": "Alice", "text": "迟到", "origin": "client-a"})
        self.assertNotIn(1, p.b.captions)

    def test_three_party_final_notifies_agent_by_name_and_agent_replies(self) -> None:
        p = _Party()
        m1 = p.a.publish_final(1, "s1-u1", "星光，帮我盯住左边的精英怪")
        self.assertEqual(len(p.notices), 1)
        n = p.notices[0]
        self.assertTrue(n.addressed)
        self.assertEqual(n.mentions, (3,))
        self.assertEqual((n.message.sender_name, n.message.seat, n.message.source), ("Alice", 1, "voice"))
        self.assertEqual(n.message.voice_hash, PINNED_HASHES["bright_companion"])
        for bus in (p.a, p.b, p.c):
            lines = [(m.seat, m.sender_name, m.source, m.text) for m in bus.history]
            self.assertEqual(
                lines,
                [(1, "Alice", "voice", "星光，帮我盯住左边的精英怪"), (3, "星光", "agent", "收到，Alice！我去盯住。")],
            )
            reply = bus.history[1]
            self.assertEqual((reply.reply_to, reply.depth), (m1.utterance_id, 1))
            self.assertEqual(reply.voice_hash, PINNED_HASHES["starlight_catgirl"])
        # Not addressed: Agent is still notified, but does not reply.
        p.b.send_text(2, "大家注意血量，Boss 要转阶段了")
        self.assertEqual(len(p.notices), 2)
        self.assertFalse(p.notices[1].addressed)
        self.assertEqual(p.notices[1].message.source, "text")
        self.assertEqual(len(p.a.history), 3)
        # Alias also addresses the Agent; the Agent never sees its own lines.
        p.b.publish_final(2, "s2-u2", "猫猫快来奶我")
        self.assertTrue(p.notices[2].addressed)
        self.assertEqual(len(p.notices), 3)
        self.assertEqual(p.c.history[-1].text, "收到，Bob！我去盯住。")
        self.assertEqual(p.a.transcript()[-1]["senderName"], "星光")
        self.assertEqual(p.c.stats["agent_replies"], 2)

    def test_agent_chain_guard_and_addressed_only_subscription(self) -> None:
        hub = pvb.InMemoryPartyHub()
        a = pvb.PartyVoiceBus(hub.connect("human"), max_agent_chain=2)
        g = pvb.PartyVoiceBus(hub.connect("agents"), max_agent_chain=2)
        a.add_participant(1, "Alice", _builtin("bright_companion"))
        seen: dict[int, list[pvb.AgentNotice]] = {3: [], 4: []}

        def chatty(seat: int, other: str):
            def cb(notice: pvb.AgentNotice) -> str:
                seen[seat].append(notice)
                return f"{other}，你怎么看？"
            return cb

        g.add_participant(3, "星光", _builtin("starlight_catgirl"), kind="agent", on_message=chatty(3, "墨渊"))
        g.add_participant(4, "墨渊", _builtin("moyuan_guide"), kind="agent", on_message=chatty(4, "星光"), notify="addressed")
        a.join()
        g.join()
        a.publish_final(1, "s1-x", "星光你好")
        # depth0 human -> 星光 replies (depth1, names 墨渊) -> 墨渊 replies (depth2) -> 星光 notified, cannot reply.
        self.assertEqual([m.depth for m in a.history], [0, 1, 2])
        self.assertEqual([m.sender_name for m in a.history], ["Alice", "星光", "墨渊"])
        self.assertEqual(len(seen[4]), 1, "墨渊 subscribes to addressed lines only")
        self.assertTrue(all(n.addressed for n in seen[4]))
        self.assertFalse(seen[3][-1].can_reply)
        with self.assertRaises(ValueError):
            a.agent_say(1, "humans cannot use agent_say")

    def test_playback_policies_and_per_seat_mute(self) -> None:
        p = _Party(agent_reply=True)
        p.a.publish_final(1, "s1-p1", "星光过来")  # Alice + agent reply
        p.b.publish_final(2, "s2-p1", "我在右边")
        spoken = lambda bus: [(e["seat"], e["source"]) for e in bus.spoken]
        # Default agents_only: every client voices only the Agent.
        self.assertEqual(p.a.playback.mode, "agents_only")
        self.assertEqual(spoken(p.a), [(3, "agent")])
        self.assertEqual(spoken(p.b), [(3, "agent")])
        for bus in (p.a, p.b, p.c):
            bus.spoken.clear()
        p.a.set_playback_mode("everyone")
        p.b.set_playback_mode("off")
        p.c.set_playback_mode("everyone")
        p.c.mute(2)
        p.a.publish_final(1, "s1-p2", "星光再来")
        p.b.publish_final(2, "s2-p2", "收到")
        self.assertEqual(spoken(p.a), [(3, "agent"), (2, "voice")], "skip_self: Alice never hears herself")
        self.assertEqual(spoken(p.b), [])
        self.assertEqual(spoken(p.c), [(1, "voice"), (3, "agent")], "Bob muted on client C; agent's own line voiced locally")
        p.a.playback.skip_self = False
        p.a.publish_final(1, "s1-p3", "自言自语")
        self.assertEqual(p.a.spoken[-1]["seat"], 1)
        p.c.unmute(2)
        p.b.send_text(2, "打字也能播")
        self.assertEqual(p.c.spoken[-1]["seat"], 2)
        with self.assertRaises(ValueError):
            p.a.set_playback_mode("loud")
        with self.assertRaises(ValueError):
            pvb.PlaybackPolicy(mode="all")

    def test_voice_prompt_sync_gpu_and_cpu_fallback_through_voice_output(self) -> None:
        hub = pvb.InMemoryPartyHub()
        agent_bus = pvb.PartyVoiceBus(hub.connect("agent"))
        agent_bus.add_participant(3, "星光", _builtin("starlight_catgirl"), kind="agent")
        recs: dict[str, dict[str, _RecordingTTS]] = {}
        clients: dict[str, tuple[pvb.PartyVoiceBus, voice_io.VoiceOutput]] = {}
        tier_sets = {"gpu": ("qwen3", "kokoro", "edge"), "cpu": ("kokoro", "edge"), "edge": ("edge",)}
        for name, tiers in tier_sets.items():
            recs[name] = {t: _RecordingTTS(t) for t in tiers}
            out = voice_io.VoiceOutput(
                backend=pvb.TieredTTSBackend(recs[name]), player=voice_io.NullAudioPlayer(), max_pending=4
            )
            bus = pvb.PartyVoiceBus(hub.connect(f"c-{name}"), voice_output=out, router=pvb.TTSTierRouter(tiers))
            bus.add_participant({"gpu": 1, "cpu": 2, "edge": 4}[name], name, _builtin("bright_companion"))
            clients[name] = (bus, out)
        try:
            for bus, _ in clients.values():
                bus.join()
            agent_bus.join()
            agent_bus.agent_say(3, "Boss 要放大招了，快躲开！")
            for _, out in clients.values():
                self.assertTrue(out.wait_idle(5.0))
            star = _builtin("starlight_catgirl")
            gpu_prof = recs["gpu"]["qwen3"].profiles[-1]
            self.assertEqual(gpu_prof.qwen3_voice_instruct, star.voice_prompt)
            self.assertEqual(gpu_prof.qwen3_language, "Chinese")
            self.assertEqual((gpu_prof.tts_tier, gpu_prof.voice_hash, gpu_prof.name), ("qwen3", star.voice_hash, "星光"))
            self.assertEqual(recs["gpu"]["kokoro"].profiles, [])
            cpu_prof = recs["cpu"]["kokoro"].profiles[-1]
            self.assertEqual((cpu_prof.tts_tier, cpu_prof.kokoro_sid), ("kokoro", 3))
            self.assertEqual(recs["cpu"]["edge"].profiles, [])
            edge_prof = recs["edge"]["edge"].profiles[-1]
            self.assertEqual((edge_prof.tts_tier, edge_prof.edge_voice), ("edge", "zh-CN-XiaoyiNeural"))
            self.assertEqual(clients["gpu"][0].spoken[-1]["tier"], "qwen3")
            self.assertEqual(clients["gpu"][1].history[-1]["completed"], True)
        finally:
            for _, out in clients.values():
                out.close()

    def test_tier_router_fallback_rules(self) -> None:
        def sv(fallback: dict[str, str]) -> pvb.SeatVoice:
            pack = vp.validate_pack_dict(_pack_dict(fallback=fallback))
            return pvb.SeatVoice.from_pack(2, "X", pack)

        unknown_kokoro = sv({"kokoro": "zf_999", "edge": "zh-CN-XiaoxiaoNeural"})
        self.assertEqual(pvb.TTSTierRouter(("kokoro", "edge")).choose_tier(unknown_kokoro), "edge")
        prof = pvb.TTSTierRouter(("kokoro",)).profile_for(unknown_kokoro)
        self.assertEqual((prof.tts_tier, prof.kokoro_sid), ("kokoro", pvb.DEFAULT_KOKORO_SID))
        edge_less = sv({"kokoro": "sid:7"})
        prof = pvb.TTSTierRouter(("edge",)).profile_for(edge_less)
        self.assertEqual((prof.tts_tier, prof.edge_voice), ("edge", pvb.DEFAULT_EDGE_VOICE))
        self.assertEqual(pvb.TTSTierRouter(("edge", "qwen3")).available_tiers, ("qwen3", "edge"))
        self.assertIsNone(pvb.TTSTierRouter(()).profile_for(edge_less))
        with self.assertRaises(ValueError):
            pvb.TTSTierRouter(("cosyvoice",))

        class _Avail(voice_io.MockTTSBackend):
            def __init__(self, ok: bool) -> None:
                super().__init__()
                self.ok = ok

            def is_available(self) -> bool:
                return self.ok

        r = pvb.TTSTierRouter.from_backends({"qwen3": _Avail(False), "kokoro": _Avail(True), "edge": _Avail(True)})
        self.assertEqual(r.available_tiers, ("kokoro", "edge"))

    def test_voice_change_resync_and_design_cache_by_hash(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            designed: list[str] = []

            def designer(voice: pvb.SeatVoice) -> bytes:
                designed.append(voice.voice_hash)
                return voice_io.pcm16_to_wav_bytes(b"\x00\x00" * 160, sample_rate=16000)

            cache = pvb.VoiceDesignCache(td, designer=designer)
            hub = pvb.InMemoryPartyHub()
            gpu = pvb.PartyVoiceBus(hub.connect("gpu"), router=pvb.TTSTierRouter(("qwen3",), design_cache=cache))
            gpu.add_participant(1, "GPU玩家", _builtin("bright_companion"))
            other = pvb.PartyVoiceBus(hub.connect("other"))
            other.add_participant(2, "Bob", _builtin("starlight_catgirl"))
            agents = pvb.PartyVoiceBus(hub.connect("agents"))
            agents.add_participant(3, "星光", _builtin("starlight_catgirl"), kind="agent")
            for bus in (gpu, other, agents):
                bus.join()
            star_hash = PINNED_HASHES["starlight_catgirl"]
            self.assertEqual(designed.count(star_hash), 1, "same voiceHash on seats 2 and 3 designs once")
            ref = gpu.router.profile_for(gpu.roster[2]).reference_wav
            self.assertEqual(Path(ref).name, f"{star_hash}.wav")
            self.assertEqual(gpu.router.profile_for(gpu.roster[3]).reference_wav, ref)
            other.set_voice(2, _builtin("moyuan_guide"))
            self.assertEqual(gpu.roster[2].voice_hash, PINNED_HASHES["moyuan_guide"])
            self.assertEqual(gpu.roster[2].voice_preset, "moyuan_guide")
            self.assertIn(PINNED_HASHES["moyuan_guide"], designed)
            msg = other.publish_final(2, "s2-v", "换了个声线")
            self.assertEqual(gpu.history[-1].voice_hash, PINNED_HASHES["moyuan_guide"])
            self.assertEqual(msg.voice_hash, PINNED_HASHES["moyuan_guide"])
            # A new session with the same cache folder reuses the designed clips from disk.
            fresh = pvb.VoiceDesignCache(td, designer=designer)
            before = len(designed)
            self.assertEqual(fresh.get_or_design(gpu.roster[3]).reference_wav, ref)
            self.assertEqual(len(designed), before)
            with self.assertRaises(KeyError):
                gpu.set_voice(2, _builtin("calm_tactician"))

    def test_seat_conflict_spoof_and_duplicates(self) -> None:
        p = _Party()
        rogue = pvb.PartyVoiceBus(p.hub.connect("rogue"))
        rogue.add_participant(1, "FakeAlice", _builtin("moyuan_guide"))
        rogue.join()
        self.assertEqual(p.a.stats["seat_conflicts"], 1, "Alice's own seat cannot be claimed remotely")
        self.assertEqual(p.a.roster[1].sender_name, "Alice")
        ev = pvb.SeatVoice.from_pack(5, "Eve", _builtin("starlight_catgirl")).to_event()
        ev["voicePrompt"] = "恶意替换的声线"
        rejected_before = p.b.transport.rejected
        p.hub.broadcast("rogue", json.dumps(dict(ev, origin="rogue", v=1), ensure_ascii=False).encode())
        self.assertEqual(p.b.transport.rejected, rejected_before + 1)
        self.assertNotIn(5, p.b.roster)
        p.b.handle_event(dict(ev, origin="rogue"))
        self.assertGreaterEqual(p.b.stats["rejected"], 1)
        p.a.publish_final(1, "s1-dup", "只算一次")
        self.assertIsNone(p.a.publish_final(1, "s1-dup", "只算一次"))
        p.b.handle_event({**p.a.history[-1].to_event(), "origin": "client-a"})
        self.assertEqual([m.text for m in p.b.history].count("只算一次"), 1)
        self.assertGreaterEqual(p.b.stats["duplicates"], 1)
        self.assertIsNone(p.a.publish_final(1, "s1-empty", "   "))
        with self.assertRaises(ValueError):
            p.a.add_participant(6, "SecondHuman", _builtin("calm_tactician"))
        with self.assertRaises(KeyError):
            p.a.publish_final(2, None, "not my seat")

    def test_zero_audio_bandwidth_wire_log(self) -> None:
        p = _Party()
        for i in range(5):
            p.clock.ms = i * 300
            p.a.publish_interim(1, "s1-w", "左边" * (i + 1))
        p.a.publish_final(1, "s1-w", "星光左边有精英怪")
        total = sum(len(x) for x in p.hub.wire_log)
        self.assertLess(total, 8000)
        for raw in p.hub.wire_log:
            ev = json.loads(raw)
            self.assertFalse(pvb.FORBIDDEN_PAYLOAD_KEYS & set(ev))
            self.assertIn(ev["type"], pvb.EVENT_TYPES)
        self.assertFalse(p.a.raw_audio_enabled)

    def test_cancelled_utterance_clears_remote_caption(self) -> None:
        p = _Party()
        p.a.publish_interim(1, "s1-n", "嗯")
        self.assertIn(1, p.b.captions)
        self.assertIsNone(p.a.publish_final(1, "s1-n", ""))
        self.assertNotIn(1, p.b.captions)
        self.assertEqual(p.b.history, [])


class TestPartyTransports(unittest.TestCase):
    def test_jsonl_file_transport_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            log = Path(td) / "party.jsonl"
            a = pvb.PartyVoiceBus(pvb.JsonlFileTransport(log, "file-a"))
            b = pvb.PartyVoiceBus(pvb.JsonlFileTransport(log, "file-b"))
            a.add_participant(1, "Alice", _builtin("bright_companion"))
            b.add_participant(2, "Bob", _builtin("calm_tactician"))
            a.join()
            a.publish_final(1, "s1-f", "文件通道也能聊")
            self.assertEqual(b.poll(), 2)
            self.assertEqual([m.text for m in b.history], ["文件通道也能聊"])
            self.assertEqual(b.roster[1].sender_name, "Alice")
            self.assertEqual(a.poll(), 1, "own lines skipped; only Bob's hello answer is new")
            self.assertEqual(sorted(a.roster), [1, 2])
            with log.open("ab") as fh:
                fh.write(b"garbage line\n")
                fh.write(b'{"type":"final","audio":"AAAA"}\n')
                fh.write(b'{"type":"final"')  # incomplete line: not consumed yet
            self.assertEqual(b.poll(), 0)
            self.assertEqual(b.transport.rejected, 2)
            with log.open("ab") as fh:
                fh.write(b',"utteranceId":"s1-g","seat":1,"senderName":"Alice","voiceHash":"%s","text":"\xe8\xa1\xa5\xe5\x85\xa8","source":"text","origin":"file-a"}\n'
                         % PINNED_HASHES["bright_companion"].encode())
            self.assertEqual(b.poll(), 1)
            self.assertEqual(b.history[-1].text, "补全")

    def test_loopback_pair(self) -> None:
        ta, tb = pvb.LoopbackTransport.pair()
        a, b = pvb.PartyVoiceBus(ta), pvb.PartyVoiceBus(tb)
        a.add_participant(1, "Alice", _builtin("bright_companion"))
        b.add_participant(2, "Bob", _builtin("calm_tactician"))
        a.join()
        self.assertEqual(sorted(a.roster), [1, 2])
        b.send_text(2, "回环通了")
        self.assertEqual(a.history[-1].text, "回环通了")
        self.assertGreater(ta.bytes_sent, 0)


class TestPartyIntegrations(unittest.TestCase):
    def test_streaming_voice_input_feeds_party_bus(self) -> None:
        hub = pvb.InMemoryPartyHub()
        a = pvb.PartyVoiceBus(hub.connect("asr-a"), interim_interval_sec=0.0)
        b = pvb.PartyVoiceBus(hub.connect("asr-b"))
        a.add_participant(1, "Alice", _builtin("bright_companion"))
        b.add_participant(2, "Bob", _builtin("calm_tactician"))
        a.join()
        voice_chunk = _make_pcm(440.0, 50, amp=12000)
        silent_chunk = _make_pcm(300.0, 50, amp=5)
        vad = voice_io.EnergySileroVAD(voice_io.VADConfig(threshold_db=-35.0), vad_fn=lambda pcm, _sr: pcm == voice_chunk)
        asr = voice_io.MockASRBackend(scripts=[([(0.1, "小心"), (0.2, "小心弹幕")], "小心弹幕")])
        cfg = voice_io.VoiceInputConfig(chunk_ms=50, partial_interval_ms=50, trigger_mode="vad", hangover_ms=350)
        previous: list[str] = []
        vin = voice_io.StreamingVoiceInput(config=cfg, asr_backend=asr, vad=vad, on_final=lambda t, m: previous.append(t))
        a.attach_voice_input(vin, seat=1)
        caption_texts: list[str] = []
        b.on_caption = lambda cap, seat: caption_texts.append(cap.text if cap else "<clear>")
        ts = 2.0
        for _ in range(6):
            vin.process_chunk(voice_chunk, ts=ts, ptt_pressed=False)
            ts += 0.05
        for _ in range(8):
            vin.process_chunk(silent_chunk, ts=ts, ptt_pressed=False)
            ts += 0.05
        self.assertEqual(previous, ["小心弹幕"], "existing on_final callback still runs")
        self.assertEqual([(m.seat, m.source, m.text) for m in b.history], [(1, "voice", "小心弹幕")])
        self.assertTrue(b.history[0].utterance_id.startswith("s1-utt_"))
        self.assertIn("小心", caption_texts)
        self.assertEqual(caption_texts[-1], "<clear>")
        self.assertEqual(len(a.history), 1)

    def test_blackboard_sink_pushes_party_chat(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bb = blackboard.Blackboard(state_dir=Path(td) / "bb")
            hub = pvb.InMemoryPartyHub()
            a = pvb.PartyVoiceBus(hub.connect("bb-a"))
            g = pvb.PartyVoiceBus(hub.connect("bb-g"))
            a.add_participant(1, "Alice", _builtin("bright_companion"))
            g.add_participant(
                3, "星光", _builtin("starlight_catgirl"), kind="agent",
                on_message=pvb.blackboard_agent_sink(bb, reply=lambda n: "好的" if n.addressed else None),
            )
            a.join()
            g.join()
            a.publish_final(1, "s1-bb1", "今天天气不错")
            a.publish_final(1, "s1-bb2", "星光帮我拿祝福")
            events = [json.loads(line) for line in bb.events_path.read_text(encoding="utf-8").splitlines() if line.strip()]
            chat = [e for e in events if e["kind"] == "party_chat"]
            self.assertEqual([e["priority"] for e in chat], ["normal", "urgent"])
            self.assertEqual(chat[1]["data"]["senderName"], "Alice")
            self.assertEqual(chat[1]["data"]["mentions"], [3])
            self.assertEqual(a.history[-1].text, "好的")

    def test_party_cli_say_and_tail(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            log = str(Path(td) / "party.jsonl")
            out = io.StringIO()
            self.assertEqual(pvb.main(["say", "--log", log, "--seat", "1", "--name", "Alice", "--voice", "bright_companion", "开打！", "--json"], stdout=out), 0)
            self.assertEqual(json.loads(out.getvalue())["message"]["text"], "开打！")
            self.assertEqual(pvb.main(["say", "--log", log, "--seat", "1", "--name", "Alice", "--voice", "bright_companion", "第二句"], stdout=io.StringIO()), 0)
            lines = Path(log).read_bytes().splitlines()
            self.assertEqual([json.loads(x)["type"] for x in lines], ["voice_descriptor", "final", "final"], "descriptor synced once")
            out = io.StringIO()
            self.assertEqual(pvb.main(["tail", "--log", log, "--json"], stdout=out), 0)
            self.assertEqual([m["text"] for m in json.loads(out.getvalue())["messages"]], ["开打！", "第二句"])
            out = io.StringIO()
            self.assertEqual(pvb.main(["say", "--log", log, "--seat", "1", "--name", "A", "--voice", "nope", "x", "--json"], stdout=out), 1)
            self.assertFalse(json.loads(out.getvalue())["ok"])


if __name__ == "__main__":
    unittest.main()
