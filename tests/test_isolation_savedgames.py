"""tools/trace/isolation.py (D040, shotiso): the real Saved Games snapshot sees
files in subfolders such as Screenshots\, new folders, and changed content;
compare lists them and exits 1."""

import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools" / "trace"))
import isolation  # noqa: E402


def run(*argv):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        code = isolation.main(list(argv))
    return code, out.getvalue()


class SavedGamesGuard(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.saved = self.root / "Hades II"
        (self.saved / "Screenshots").mkdir(parents=True)
        (self.saved / "Profile1.sav").write_bytes(b"save")
        (self.saved / "Screenshots" / "Hades II_0.png").write_bytes(b"user")
        self._env = os.environ.get("H2T_SAVED_GAMES_DIR")
        os.environ["H2T_SAVED_GAMES_DIR"] = str(self.saved)

    def tearDown(self):
        if self._env is None:
            os.environ.pop("H2T_SAVED_GAMES_DIR", None)
        else:
            os.environ["H2T_SAVED_GAMES_DIR"] = self._env
        self.tmp.cleanup()

    def snap(self, name):
        path = str(self.root / f"{name}.json")
        code, _ = run("snapshot", path, name)
        self.assertEqual(code, 0)
        return path

    def compare(self, a, b):
        code, text = run("compare", a, b)
        return code, json.loads(text)["roots"]["savedGames"]

    def test_unchanged_is_equal(self):
        a, b = self.snap("a"), self.snap("b")
        code, root = self.compare(a, b)
        self.assertEqual(code, 0)
        self.assertTrue(root["equal"])
        self.assertEqual(root["files"], 2)

    def test_new_screenshot_fails_and_is_listed(self):
        a = self.snap("a")
        (self.saved / "Screenshots" / "Hades II_1.png").write_bytes(b"x" * 36970)
        code, root = self.compare(a, self.snap("b"))
        self.assertEqual(code, 1)
        self.assertEqual([e["file"] for e in root["added"]], ["Screenshots/Hades II_1.png"])
        self.assertEqual(root["added"][0]["size"], 36970)
        self.assertTrue(root["added"][0]["mtime"])
        self.assertEqual(root["screenshots"], ["Screenshots/Hades II_1.png"])

    def test_new_empty_folder_and_changed_file_fail(self):
        a = self.snap("a")
        (self.saved / "Data Dumps").mkdir()
        (self.saved / "Profile1.sav").write_bytes(b"save2")
        code, root = self.compare(a, self.snap("b"))
        self.assertEqual(code, 1)
        self.assertEqual(root["dirsAdded"], ["Data Dumps"])
        self.assertEqual([e["file"] for e in root["changed"]], ["Profile1.sav"])

    def test_touch_without_content_change_is_equal(self):
        a = self.snap("a")
        os.utime(self.saved / "Profile1.sav", (1, 1))
        code, root = self.compare(a, self.snap("b"))
        self.assertEqual(code, 0, root)


if __name__ == "__main__":
    unittest.main()
