import ctypes
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
VCVARS = Path(r"C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat")
VS_CMAKE = Path(r"C:\Program Files\Microsoft Visual Studio\2022\Community\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe")
VS_NINJA = Path(r"C:\Program Files\Microsoft Visual Studio\2022\Community\Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja\ninja.exe")
LOADER_DIR = ROOT.parent / "h2t-v010-loader"

EXPECTED_DLL_EXPORTS = [
    "h2t_live_pause_abi_version",
    "h2t_live_pause_get_metrics",
    "h2t_live_pause_hook1_pause_ctor",
    "h2t_live_pause_hook2_player_handle_input",
    "h2t_live_pause_hook3_world_update",
    "h2t_live_pause_is_enabled",
    "h2t_live_pause_reset",
    "h2t_live_pause_set_enabled",
]


class H2TLivePauseMetrics(ctypes.Structure):
    _fields_ = [
        ("hook1_calls", ctypes.c_uint64),
        ("hook1_passthrough", ctypes.c_uint64),
        ("hook1_world_restored", ctypes.c_uint64),
        ("hook2_calls", ctypes.c_uint64),
        ("hook2_passthrough", ctypes.c_uint64),
        ("hook2_scripts_masked", ctypes.c_uint64),
        ("hook3_calls", ctypes.c_uint64),
        ("hook3_passthrough", ctypes.c_uint64),
        ("hook3_reentrant_guarded", ctypes.c_uint64),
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


class NativeLivePauseHooksTests(unittest.TestCase):
    def test_cmake_build_dll_exports_cpp_suite_and_ctypes_contract(self):
        src_dir = ROOT / "native" / "live-pause"
        self.assertTrue((src_dir / "CMakeLists.txt").is_file())
        self.assertTrue((src_dir / "live_pause_hooks.hpp").is_file())
        self.assertTrue((src_dir / "live_pause_loader_bind.hpp").is_file())
        self.assertTrue((src_dir / "loader.patch").is_file())
        self.assertTrue((src_dir / "README.md").is_file())

        # Verify no UTF-8 BOM on any native/live-pause source file.
        for path in src_dir.iterdir():
            if path.is_file():
                self.assertFalse(
                    path.read_bytes().startswith(b"\xef\xbb\xbf"),
                    f"UTF-8 BOM forbidden in {path.name}",
                )

        if os.name != "nt" or not VCVARS.is_file() or not VS_CMAKE.is_file():
            self.skipTest("Windows MSVC/CMake toolchain unavailable")

        with tempfile.TemporaryDirectory(prefix="h2t-live-pause-build-") as tmp:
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
                f'"{build_dir}\\native_live_pause_hooks_test.exe" || exit /b 1\r\n',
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
            self.assertIn("OK native_live_pause_hooks", done.stdout)

            dll_path = build_dir / "h2t_live_pause_hooks.dll"
            self.assertTrue(dll_path.is_file(), "h2t_live_pause_hooks.dll was not produced")
            exports = read_pe_exports(dll_path)
            for sym in EXPECTED_DLL_EXPORTS:
                self.assertIn(sym, exports, f"missing DLL export: {sym}")

            dll = ctypes.CDLL(str(dll_path))
            try:
                dll.h2t_live_pause_abi_version.restype = ctypes.c_int
                dll.h2t_live_pause_reset.restype = None
                dll.h2t_live_pause_set_enabled.argtypes = [ctypes.c_int]
                dll.h2t_live_pause_set_enabled.restype = None
                dll.h2t_live_pause_is_enabled.restype = ctypes.c_int
                dll.h2t_live_pause_hook1_pause_ctor.argtypes = [ctypes.POINTER(ctypes.c_uint8), ctypes.c_int]
                dll.h2t_live_pause_hook1_pause_ctor.restype = ctypes.c_int
                dll.h2t_live_pause_hook2_player_handle_input.argtypes = [
                    ctypes.POINTER(ctypes.c_uint8),
                    ctypes.c_int,
                    ctypes.POINTER(ctypes.c_uint8),
                ]
                dll.h2t_live_pause_hook2_player_handle_input.restype = ctypes.c_int
                dll.h2t_live_pause_hook3_world_update.argtypes = [
                    ctypes.POINTER(ctypes.c_uint8),
                    ctypes.c_int,
                    ctypes.c_int,
                    ctypes.POINTER(ctypes.c_uint8),
                ]
                dll.h2t_live_pause_hook3_world_update.restype = ctypes.c_int
                dll.h2t_live_pause_get_metrics.argtypes = [ctypes.POINTER(H2TLivePauseMetrics)]
                dll.h2t_live_pause_get_metrics.restype = ctypes.c_int

                dll.h2t_live_pause_reset()
                self.assertEqual(dll.h2t_live_pause_abi_version(), 1)
                self.assertEqual(dll.h2t_live_pause_is_enabled(), 0)

                # 1. Default disabled (singleplayer): 100% passthrough.
                world_active = ctypes.c_uint8(1)
                self.assertEqual(dll.h2t_live_pause_hook1_pause_ctor(ctypes.byref(world_active), 1), 1)
                self.assertEqual(world_active.value, 0)

                world_active.value = 1
                seen_world = ctypes.c_uint8(99)
                self.assertEqual(
                    dll.h2t_live_pause_hook2_player_handle_input(
                        ctypes.byref(world_active), 1, ctypes.byref(seen_world)
                    ),
                    1,
                )
                self.assertEqual(seen_world.value, 1)

                use_mouse = ctypes.c_uint8(0)
                seen_use_mouse = ctypes.c_uint8(99)
                self.assertEqual(
                    dll.h2t_live_pause_hook3_world_update(
                        ctypes.byref(use_mouse), 1, 1, ctypes.byref(seen_use_mouse)
                    ),
                    1,
                )
                self.assertEqual(seen_use_mouse.value, 0)

                # 2. Enabled (online play client): world[0] restored, script controls masked while PauseScreen open,
                #    duplicate PauseScreen skipped when UseMouse == 0.
                dll.h2t_live_pause_set_enabled(1)
                self.assertEqual(dll.h2t_live_pause_is_enabled(), 1)

                world_active.value = 1
                self.assertEqual(dll.h2t_live_pause_hook1_pause_ctor(ctypes.byref(world_active), 1), 1)
                self.assertEqual(world_active.value, 1)

                # While PauseScreen is on stack: script dispatch suppressed (0), world[0] restored to 1.
                self.assertEqual(
                    dll.h2t_live_pause_hook2_player_handle_input(
                        ctypes.byref(world_active), 1, ctypes.byref(seen_world)
                    ),
                    0,
                )
                self.assertEqual(seen_world.value, 0)
                self.assertEqual(world_active.value, 1)

                # Closing PauseScreen restores script dispatch (1).
                self.assertEqual(
                    dll.h2t_live_pause_hook2_player_handle_input(
                        ctypes.byref(world_active), 0, ctypes.byref(seen_world)
                    ),
                    1,
                )
                self.assertEqual(seen_world.value, 1)

                # World::Update duplicate PauseScreen guard when UseMouse == 0 & PauseScreen open.
                use_mouse.value = 0
                self.assertEqual(
                    dll.h2t_live_pause_hook3_world_update(
                        ctypes.byref(use_mouse), 1, 1, ctypes.byref(seen_use_mouse)
                    ),
                    0,
                )
                self.assertEqual(seen_use_mouse.value, 1)
                self.assertEqual(use_mouse.value, 0)

                metrics = H2TLivePauseMetrics()
                self.assertEqual(dll.h2t_live_pause_get_metrics(ctypes.byref(metrics)), 1)
                self.assertEqual(metrics.hook1_calls, 2)
                self.assertEqual(metrics.hook1_passthrough, 1)
                self.assertEqual(metrics.hook1_world_restored, 1)
                self.assertEqual(metrics.hook2_calls, 3)
                self.assertEqual(metrics.hook2_passthrough, 2)
                self.assertEqual(metrics.hook2_scripts_masked, 1)
                self.assertEqual(metrics.hook3_calls, 2)
                self.assertEqual(metrics.hook3_passthrough, 1)
                self.assertEqual(metrics.hook3_reentrant_guarded, 1)

                dll.h2t_live_pause_set_enabled(0)
                self.assertEqual(dll.h2t_live_pause_is_enabled(), 0)
            finally:
                handle = dll._handle
                del dll
                ctypes.windll.kernel32.FreeLibrary(ctypes.c_void_p(handle))

    def test_loader_patch_applies_cleanly_to_temp_copy_when_loader_present(self):
        patch_chain = [
            ROOT / "native" / "host-input" / "loader.patch",
            ROOT / "native" / "headless" / "loader.patch",
            ROOT / "native" / "live-pause" / "loader.patch",
        ]
        for p in patch_chain:
            self.assertTrue(p.is_file(), f"missing patch: {p}")
        if not LOADER_DIR.is_dir():
            self.skipTest("Sibling h2t-v010-loader checkout unavailable")

        with tempfile.TemporaryDirectory(prefix="h2t-live-pause-patch-") as tmp:
            tmp_loader = Path(tmp) / "loader"
            # Collect every target file referenced across the full 3-stage patch chain.
            rel_files_set = {
                "src/lua_extensions/bindings/hades/data.cpp",
                "src/main.cpp",
            }
            for patch_path in patch_chain:
                for line in patch_path.read_text(encoding="utf-8", errors="replace").splitlines():
                    if line.startswith("--- a/"):
                        rel_files_set.add(line[6:].strip())
            use_git_head = (LOADER_DIR / ".git").exists()
            for rel in sorted(rel_files_set):
                dst = tmp_loader / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                if use_git_head:
                    show = subprocess.run(
                        ["git", "-C", str(LOADER_DIR), "show", f"HEAD:{rel}"],
                        capture_output=True,
                    )
                    self.assertEqual(show.returncode, 0, show.stderr.decode("utf-8", errors="replace"))
                    dst.write_bytes(show.stdout)
                else:
                    shutil.copy2(LOADER_DIR / rel, dst)

            init = subprocess.run(["git", "-C", str(tmp_loader), "init", "-q"], capture_output=True, text=True)
            self.assertEqual(init.returncode, 0, init.stderr)
            add = subprocess.run(["git", "-C", str(tmp_loader), "add", "."], capture_output=True, text=True)
            self.assertEqual(add.returncode, 0, add.stderr)

            # Verify full 3-stage D137 patch chain: host-input -> headless -> live-pause.
            for patch_path in patch_chain:
                chk = subprocess.run(
                    ["git", "-C", str(tmp_loader), "apply", "--check", str(patch_path)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(chk.returncode, 0, f"{patch_path.parent.name}: {chk.stdout}{chk.stderr}")
                app = subprocess.run(
                    ["git", "-C", str(tmp_loader), "apply", str(patch_path)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(app.returncode, 0, f"{patch_path.parent.name}: {app.stdout}{app.stderr}")

            data_cpp = (tmp_loader / "src" / "lua_extensions" / "bindings" / "hades" / "data.cpp").read_text(
                encoding="utf-8"
            )
            main_cpp = (tmp_loader / "src" / "main.cpp").read_text(encoding="utf-8")
            self.assertNotIn("h2t_observe_runtime", data_cpp)
            self.assertIn("h2t_players::bind_slots_lua(ns);", data_cpp)
            self.assertIn("live_pause_loader_bind.hpp", data_cpp)
            self.assertIn("h2t_live_pause_loader::bind_lua(ns);", data_cpp)
            self.assertIn("h2t_install_live_pause_symbol_hooks();", main_cpp)


if __name__ == "__main__":
    unittest.main()
