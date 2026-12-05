"""Regression tests for Hades2Together Launcher UI text assetization & bilingual parity."""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UI_DIR = ROOT / "launcher" / "ui"
LOCALES_DIR = UI_DIR / "locales"


class TestLauncherUiLocalization(unittest.TestCase):
    def test_locale_files_utf8_no_bom_and_symmetric(self) -> None:
        zh_path = LOCALES_DIR / "zh-CN.json"
        en_path = LOCALES_DIR / "en.json"
        self.assertTrue(zh_path.is_file(), "zh-CN.json must exist")
        self.assertTrue(en_path.is_file(), "en.json must exist")

        loaded = {}
        for name, path in (("zh-CN.json", zh_path), ("en.json", en_path)):
            raw = path.read_bytes()
            self.assertFalse(raw.startswith(b"\xef\xbb\xbf"), f"{name} must not have UTF-8 BOM")
            data = json.loads(raw.decode("utf-8"))
            self.assertIsInstance(data, dict)
            self.assertGreaterEqual(len(data), 90)
            for k, v in data.items():
                self.assertIsInstance(v, str, f"{name}[{k}] must be a string")
                self.assertTrue(v.strip(), f"{name}[{k}] must be non-empty")
            loaded[name] = data

        zh_keys = set(loaded["zh-CN.json"].keys())
        en_keys = set(loaded["en.json"].keys())
        self.assertEqual(zh_keys - en_keys, set(), "Keys missing in en.json")
        self.assertEqual(en_keys - zh_keys, set(), "Keys missing in zh-CN.json")

        # Every template placeholder {name} must match across zh-CN and en
        for key in sorted(zh_keys):
            zh_vars = set(re.findall(r"\{([A-Za-z0-9_]+)\}", loaded["zh-CN.json"][key]))
            en_vars = set(re.findall(r"\{([A-Za-z0-9_]+)\}", loaded["en.json"][key]))
            self.assertEqual(zh_vars, en_vars, f"Placeholder mismatch for key {key!r}")

    def test_html_and_js_references_all_exist_and_no_hardcoded_cjk(self) -> None:
        zh = json.loads((LOCALES_DIR / "zh-CN.json").read_text(encoding="utf-8"))
        en = json.loads((LOCALES_DIR / "en.json").read_text(encoding="utf-8"))

        html = (UI_DIR / "index.html").read_text(encoding="utf-8")
        app_js = (UI_DIR / "app.js").read_text(encoding="utf-8")

        html_keys = set(re.findall(r'data-i18n(?:-(?:placeholder|aria))?="([^"]+)"', html))
        self.assertGreaterEqual(len(html_keys), 45)
        for k in sorted(html_keys):
            self.assertIn(k, zh, f"index.html key missing in zh-CN.json: {k}")
            self.assertIn(k, en, f"index.html key missing in en.json: {k}")

        # Static t("...") calls in app.js must also resolve in both locales
        js_keys = set(re.findall(r'\bt\("([A-Za-z0-9_.-]+)"', app_js))
        for k in sorted(js_keys):
            self.assertIn(k, zh, f"app.js key missing in zh-CN.json: {k}")
            self.assertIn(k, en, f"app.js key missing in en.json: {k}")

        # Enforce text assetization: zero hardcoded CJK copy outside the single "中文" language button
        stripped_html = html.replace(">中文</button>", ">ZH</button>")
        cjk_hits = re.findall(r"[\u4e00-\u9fff]+", stripped_html)
        self.assertEqual(cjk_hits, [], f"Hardcoded CJK text found in launcher/ui/index.html: {cjk_hits}")
        cjk_js = re.findall(r"[\u4e00-\u9fff]+", app_js)
        self.assertEqual(cjk_js, [], f"Hardcoded CJK text found in launcher/ui/app.js: {cjk_js}")

    def test_builtin_preset_character_names_present_and_natural(self) -> None:
        zh = json.loads((LOCALES_DIR / "zh-CN.json").read_text(encoding="utf-8"))
        en = json.loads((LOCALES_DIR / "en.json").read_text(encoding="utf-8"))
        expected = {
            "guide-newcomer": ("墨渊", "Moyuan"),
            "guide-veteran": ("青岚", "Qinglan"),
            "rookie": ("星光", "Starlight"),
        }
        for preset_id, (zh_char, en_char) in expected.items():
            key = f"preset.{preset_id}.charName"
            self.assertEqual(zh.get(key), zh_char)
            self.assertEqual(en.get(key), en_char)


if __name__ == "__main__":
    unittest.main()
