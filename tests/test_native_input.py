import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
VCVARS = Path(r"C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat")


class NativeInputTests(unittest.TestCase):
    def test_prepare_pins_loader_sha256_and_savedgames_isolation(self):
        prepare = (ROOT / "tools" / "dual" / "prepare.ps1").read_text(encoding="utf-8")
        m = re.search(r"\$LoaderHash\s*=\s*'([0-9A-F]{64})'", prepare)
        self.assertIsNotNone(m, "prepare.ps1 must pin a 64-hex uppercase SHA-256 LoaderHash")
        self.assertEqual(
            m.group(1),
            "F8290228E5EB8E8A19DECEC1BD2C5524F17FD55C85C6BBA8D418E4A1365AAE53",
        )
        self.assertIn("$instance/SavedGames", prepare)

        dual = (ROOT / "tools" / "dual" / "dual.ps1").read_text(encoding="utf-8")
        self.assertIn("H2T_SAVED_GAMES_DIR", dual)

    def test_native_cpp_core_suite(self):
        src = ROOT / "tests" / "native_input_core.cpp"
        self.assertTrue(src.is_file())
        if os.name == "nt" and VCVARS.is_file():
            with tempfile.TemporaryDirectory(prefix="h2t-native-cpp-") as tmp:
                tmp_path = Path(tmp)
                exe = tmp_path / "native_input_core.exe"
                obj = tmp_path / "native_input_core.obj"
                bat = tmp_path / "build_run.cmd"
                bat.write_text(
                    f'@echo off\r\ncall "{VCVARS}" >nul || exit /b 1\r\n'
                    f'cl.exe /nologo /std:c++20 /EHsc /W4 /WX /utf-8 "{src}" /Fo"{obj}" /Fe"{exe}" ole32.lib || exit /b 1\r\n'
                    f'"{exe}"\r\n',
                    encoding="utf-8",
                )
                done = subprocess.run(
                    ["cmd.exe", "/c", str(bat)],
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=120,
                )
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                self.assertIn("OK native_input_core", done.stdout)


if __name__ == "__main__":
    unittest.main()
