import ctypes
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

EXPECTED_DLL_EXPORTS = [
    "h2t_steam_accept_connection",
    "h2t_steam_available",
    "h2t_steam_close_connection",
    "h2t_steam_close_listen_socket",
    "h2t_steam_configure_lanes",
    "h2t_steam_connect_p2p",
    "h2t_steam_connection_info",
    "h2t_steam_create_lobby",
    "h2t_steam_get_lobby_data",
    "h2t_steam_init_relay",
    "h2t_steam_join_lobby",
    "h2t_steam_leave_lobby",
    "h2t_steam_listen_p2p",
    "h2t_steam_lobby_members",
    "h2t_steam_local_user",
    "h2t_steam_open_invite_dialog",
    "h2t_steam_pending_reliable",
    "h2t_steam_poll_connections",
    "h2t_steam_poll_events",
    "h2t_steam_recv_message",
    "h2t_steam_relay_status",
    "h2t_steam_send_lane",
    "h2t_steam_send_reliable",
    "h2t_steam_set_lobby_data",
    "h2t_steam_shutdown",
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


class NativeSteamBridgeTests(unittest.TestCase):
    def test_cmake_build_dll_exports_and_cpp_suite(self):
        src_dir = ROOT / "native" / "steam-bridge"
        self.assertTrue((src_dir / "CMakeLists.txt").is_file())
        if os.name != "nt" or not VCVARS.is_file() or not VS_CMAKE.is_file():
            self.skipTest("Windows MSVC/CMake toolchain unavailable")

        with tempfile.TemporaryDirectory(prefix="h2t-steam-build-") as tmp:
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
                f'"{build_dir}\\native_steam_bridge_test.exe" || exit /b 1\r\n'
                f'"{build_dir}\\steam_bridge_lanes_test.exe" || exit /b 1\r\n',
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
            self.assertIn("OK native_steam_bridge", done.stdout)
            self.assertIn("OK steam_bridge_lanes_test", done.stdout)

            dll_path = build_dir / "h2t_steam_bridge.dll"
            self.assertTrue(dll_path.is_file(), "h2t_steam_bridge.dll was not produced")
            exports = read_pe_exports(dll_path)
            for sym in EXPECTED_DLL_EXPORTS:
                self.assertIn(sym, exports, f"missing DLL export: {sym}")

            # Load DLL in-process without steam_api64.dll and verify safe zero-Steam degradation.
            dll = ctypes.CDLL(str(dll_path))
            try:
                dll.h2t_steam_available.restype = ctypes.c_int
                self.assertEqual(dll.h2t_steam_available(), 0)
                dll.h2t_steam_init_relay.restype = ctypes.c_int
                self.assertEqual(dll.h2t_steam_init_relay(), 0)
                dll.h2t_steam_listen_p2p.argtypes = [ctypes.c_int]
                dll.h2t_steam_listen_p2p.restype = ctypes.c_uint32
                self.assertEqual(dll.h2t_steam_listen_p2p(0), 0)
                dll.h2t_steam_shutdown()
            finally:
                handle = dll._handle
                del dll
                ctypes.windll.kernel32.FreeLibrary(ctypes.c_void_p(handle))


if __name__ == "__main__":
    unittest.main()
