import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
VCVARS = Path(r"C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat")


class NativeInputTests(unittest.TestCase):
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
