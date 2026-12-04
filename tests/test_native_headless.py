import ctypes
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
VCVARS = Path(r"C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat")
VS_CMAKE = Path(r"C:\Program Files\Microsoft Visual Studio\2022\Community\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe")
VS_NINJA = Path(r"C:\Program Files\Microsoft Visual Studio\2022\Community\Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja\ninja.exe")

HEADLESS_ENV_KEYS = (
    "H2T_HEADLESS",
    "H2T_HEADLESS_ALLOW_WARP",
    "H2T_HEADLESS_NO_MINIMIZE_PAUSE",
    "H2T_HEADLESS_APP_UPDATE_PUMP",
    "H2T_HEADLESS_NULL_RENDER",
    "H2T_HEADLESS_NULL_TEXTURE",
    "H2T_INSTANCE_ID",
    "H2T_HEADLESS_TARGET_FPS",
)

EXPECTED_DLL_EXPORTS = [
    "h2t_headless_abi_version",
    "h2t_headless_flags",
    "h2t_headless_get_metrics",
    "h2t_headless_h1_filter_adapter_flags",
    "h2t_headless_h2_should_pause_minimized",
    "h2t_headless_h3_tick_update",
    "h2t_headless_h4_run_render_commands",
    "h2t_headless_h5_read_texture_2d",
    "h2t_headless_h6_rewrite_mutex_name",
    "h2t_headless_instance_id",
    "h2t_headless_is_enabled",
    "h2t_headless_reload_env",
    "h2t_headless_reset",
    "h2t_headless_status_json",
    "h2t_headless_target_fps",
]


class H2THeadlessMetrics(ctypes.Structure):
    _fields_ = [
        ("h1_software_flags_cleared", ctypes.c_uint64),
        ("h1_passthrough", ctypes.c_uint64),
        ("h2_minimized_suppressed", ctypes.c_uint64),
        ("h2_passthrough", ctypes.c_uint64),
        ("h3_app_updates", ctypes.c_uint64),
        ("h3_pump_invocations", ctypes.c_uint64),
        ("h3_passthrough", ctypes.c_uint64),
        ("h3_reentrant_skipped", ctypes.c_uint64),
        ("h3_callback_errors", ctypes.c_uint64),
        ("h4_frames_skipped", ctypes.c_uint64),
        ("h4_commands_drained", ctypes.c_uint64),
        ("h4_deferred_releases", ctypes.c_uint64),
        ("h4_presents_skipped", ctypes.c_uint64),
        ("h4_passthrough", ctypes.c_uint64),
        ("h4_sleep_microseconds", ctypes.c_uint64),
        ("h5_manifests_preserved", ctypes.c_uint64),
        ("h5_textures_stubbed", ctypes.c_uint64),
        ("h5_bytes_saved", ctypes.c_uint64),
        ("h5_passthrough", ctypes.c_uint64),
        ("h6_mutex_rewritten", ctypes.c_uint64),
        ("h6_passthrough", ctypes.c_uint64),
    ]


def read_pe_exports(path: Path) -> list[str]:
    data = path.read_bytes()
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    coff_off = pe_off + 4
    _, num_sections, _, _, _, opt_size, _ = struct.unpack_from("<HHIIIHH", data, coff_off)
    opt_off = coff_off + 20
    exp_rva, _ = struct.unpack_from("<II", data, opt_off + 112)
    sec_off = opt_off + opt_size
    sections = []
    for i in range(num_sections):
        s = sec_off + i * 40
        vsize, vrva, rsize, roff = struct.unpack_from("<IIII", data, s + 8)
        sections.append((vrva, max(vsize, rsize), roff))

    def rva_to_off(rva: int) -> int:
        for vrva, span, roff in sections:
            if vrva <= rva < vrva + span:
                return roff + (rva - vrva)
        raise ValueError(f"RVA 0x{rva:x} not mapped")

    off = rva_to_off(exp_rva)
    _, _, _, _, _, _, num_names, _, addr_names, _ = struct.unpack_from("<IIIIIIIIII", data, off)
    names_off = rva_to_off(addr_names)
    out = []
    for i in range(num_names):
        nrva = struct.unpack_from("<I", data, names_off + i * 4)[0]
        noff = rva_to_off(nrva)
        end = data.find(b"\0", noff)
        out.append(data[noff:end].decode("ascii"))
    return sorted(out)


class NativeHeadlessHooksTests(unittest.TestCase):
    def test_cmake_build_dll_exports_cpp_suite_and_ctypes_contract(self):
        src_dir = ROOT / "native" / "headless"
        self.assertTrue((src_dir / "CMakeLists.txt").is_file())
        self.assertTrue((src_dir / "loader.patch").is_file())
        self.assertTrue((src_dir / "headless_loader_bind.hpp").is_file())
        if os.name != "nt" or not VCVARS.is_file() or not VS_CMAKE.is_file():
            self.skipTest("Windows MSVC/CMake toolchain unavailable")

        # Verify no UTF-8 BOM on any native/headless source file.
        for path in src_dir.iterdir():
            if path.is_file():
                self.assertFalse(
                    path.read_bytes().startswith(b"\xef\xbb\xbf"),
                    f"UTF-8 BOM forbidden in {path.name}",
                )

        with tempfile.TemporaryDirectory(prefix="h2t-headless-build-") as tmp:
            build_dir = Path(tmp) / "build"
            bat = Path(tmp) / "build_and_test.cmd"
            ninja_dir = str(VS_NINJA.parent)
            cmake_dir = str(VS_CMAKE.parent)
            bat.write_text(
                f'@echo off\r\n'
                f'call "{VCVARS}" >nul || exit /b 1\r\n'
                f'set "PATH={cmake_dir};{ninja_dir};%PATH%"\r\n'
                f'cmake -S "{src_dir}" -B "{build_dir}" -G Ninja -DCMAKE_BUILD_TYPE=Release || exit /b 1\r\n'
                f'cmake --build "{build_dir}" || exit /b 1\r\n'
                f'"{build_dir}\\native_headless_hooks_test.exe" || exit /b 1\r\n',
                encoding="utf-8",
            )
            done = subprocess.run(
                ["cmd.exe", "/c", str(bat)],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=180,
            )
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("OK native_headless_hooks", done.stdout)

            dll_path = build_dir / "h2t_headless_hooks.dll"
            self.assertTrue(dll_path.is_file(), "h2t_headless_hooks.dll was not produced")
            exports = read_pe_exports(dll_path)
            for sym in EXPECTED_DLL_EXPORTS:
                self.assertIn(sym, exports, f"missing DLL export: {sym}")

            saved_env = {k: os.environ.get(k) for k in HEADLESS_ENV_KEYS}
            dll = ctypes.CDLL(str(dll_path))
            try:
                dll.h2t_headless_abi_version.restype = ctypes.c_int
                dll.h2t_headless_reload_env.restype = ctypes.c_int
                dll.h2t_headless_is_enabled.restype = ctypes.c_int
                dll.h2t_headless_flags.restype = ctypes.c_uint32
                dll.h2t_headless_target_fps.restype = ctypes.c_uint32
                dll.h2t_headless_h1_filter_adapter_flags.argtypes = [ctypes.c_uint32]
                dll.h2t_headless_h1_filter_adapter_flags.restype = ctypes.c_uint32
                dll.h2t_headless_h2_should_pause_minimized.argtypes = [ctypes.c_int]
                dll.h2t_headless_h2_should_pause_minimized.restype = ctypes.c_int
                dll.h2t_headless_h3_tick_update.argtypes = [ctypes.c_double]
                dll.h2t_headless_h3_tick_update.restype = ctypes.c_int
                dll.h2t_headless_h4_run_render_commands.argtypes = [
                    ctypes.POINTER(ctypes.c_uint64),
                    ctypes.c_uint64,
                ]
                dll.h2t_headless_h4_run_render_commands.restype = ctypes.c_int
                dll.h2t_headless_h5_read_texture_2d.argtypes = [
                    ctypes.c_uint32,
                    ctypes.c_uint32,
                    ctypes.c_uint64,
                ]
                dll.h2t_headless_h5_read_texture_2d.restype = ctypes.c_uint64
                dll.h2t_headless_h6_rewrite_mutex_name.argtypes = [
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                    ctypes.c_int,
                ]
                dll.h2t_headless_h6_rewrite_mutex_name.restype = ctypes.c_int
                dll.h2t_headless_get_metrics.argtypes = [ctypes.POINTER(H2THeadlessMetrics)]
                dll.h2t_headless_get_metrics.restype = ctypes.c_int
                dll.h2t_headless_status_json.argtypes = [ctypes.c_char_p, ctypes.c_int]
                dll.h2t_headless_status_json.restype = ctypes.c_int

                # 1. Default unset environment -> 100% disabled & passthrough.
                for k in HEADLESS_ENV_KEYS:
                    os.environ.pop(k, None)
                self.assertEqual(dll.h2t_headless_abi_version(), 1)
                self.assertEqual(dll.h2t_headless_reload_env(), 0)
                self.assertEqual(dll.h2t_headless_is_enabled(), 0)
                self.assertEqual(dll.h2t_headless_flags(), 0)
                self.assertEqual(dll.h2t_headless_target_fps(), 60)
                self.assertEqual(dll.h2t_headless_h1_filter_adapter_flags(0x3), 0x3)
                self.assertEqual(dll.h2t_headless_h2_should_pause_minimized(1), 1)
                read_cur = ctypes.c_uint64(5)
                self.assertEqual(dll.h2t_headless_h4_run_render_commands(ctypes.byref(read_cur), 12), 0)
                self.assertEqual(read_cur.value, 5)
                self.assertEqual(dll.h2t_headless_h5_read_texture_2d(1024, 1024, 4194304), 0)
                out_buf = ctypes.create_string_buffer(256)
                self.assertEqual(
                    dll.h2t_headless_h6_rewrite_mutex_name(b"Local\\sg_Hades II", out_buf, len(out_buf)),
                    0,
                )
                self.assertEqual(out_buf.value, b"Local\\sg_Hades II")

                # 2. Full H2T_HEADLESS=1 + H2T_INSTANCE_ID + H2T_HEADLESS_TARGET_FPS=90 -> all H1-H6 active.
                os.environ["H2T_HEADLESS"] = "1"
                os.environ["H2T_INSTANCE_ID"] = "room42"
                os.environ["H2T_HEADLESS_TARGET_FPS"] = "90"
                self.assertEqual(dll.h2t_headless_reload_env(), 1)
                self.assertEqual(dll.h2t_headless_is_enabled(), 1)
                self.assertEqual(dll.h2t_headless_flags(), 0x3F)
                self.assertEqual(dll.h2t_headless_target_fps(), 90)

                # H1 strips software bit 0x2, preserves 0x1
                self.assertEqual(dll.h2t_headless_h1_filter_adapter_flags(0x3), 0x1)
                # H2 suppresses minimized pause
                self.assertEqual(dll.h2t_headless_h2_should_pause_minimized(1), 0)
                # H4 drains ring cursor
                read_cur = ctypes.c_uint64(10)
                self.assertEqual(dll.h2t_headless_h4_run_render_commands(ctypes.byref(read_cur), 28), 1)
                self.assertEqual(read_cur.value, 28)
                # H5 binds shared 1x1 placeholder texture and tracks saved VRAM
                h_a = dll.h2t_headless_h5_read_texture_2d(2048, 2048, 16 * 1024 * 1024)
                h_b = dll.h2t_headless_h5_read_texture_2d(4096, 4096, 64 * 1024 * 1024)
                self.assertNotEqual(h_a, 0)
                self.assertEqual(h_a, h_b)
                # H6 rewrites retail mutex only
                self.assertEqual(
                    dll.h2t_headless_h6_rewrite_mutex_name(b"Local\\sg_Hades II", out_buf, len(out_buf)),
                    1,
                )
                self.assertEqual(out_buf.value, b"Local\\sg_Hades II_room42")
                self.assertEqual(
                    dll.h2t_headless_h6_rewrite_mutex_name(b"Local\\Other", out_buf, len(out_buf)),
                    0,
                )
                self.assertEqual(out_buf.value, b"Local\\Other")

                # Verify metrics & JSON status
                metrics = H2THeadlessMetrics()
                self.assertEqual(dll.h2t_headless_get_metrics(ctypes.byref(metrics)), 1)
                self.assertEqual(metrics.h1_software_flags_cleared, 1)
                self.assertEqual(metrics.h2_minimized_suppressed, 1)
                self.assertEqual(metrics.h4_frames_skipped, 1)
                self.assertEqual(metrics.h4_commands_drained, 18)
                self.assertEqual(metrics.h5_textures_stubbed, 2)
                self.assertEqual(metrics.h5_bytes_saved, 80 * 1024 * 1024)
                self.assertEqual(metrics.h6_mutex_rewritten, 1)
                self.assertEqual(metrics.h6_passthrough, 1)

                json_buf = ctypes.create_string_buffer(1024)
                n = dll.h2t_headless_status_json(json_buf, len(json_buf))
                self.assertGreater(n, 0)
                status = json.loads(json_buf.value.decode("utf-8"))
                self.assertTrue(status["enabled"])
                self.assertEqual(status["flags"], 0x3F)
                self.assertEqual(status["instanceId"], "room42")
                self.assertEqual(status["targetFps"], 90)
                self.assertEqual(status["h5BytesSaved"], 80 * 1024 * 1024)

                dll.h2t_headless_reset()
                self.assertEqual(dll.h2t_headless_is_enabled(), 0)
            finally:
                for k, v in saved_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v
                handle = dll._handle
                del dll
                ctypes.windll.kernel32.FreeLibrary(ctypes.c_void_p(handle))


if __name__ == "__main__":
    unittest.main()
