"""Offline unit tests for H2T D113 AgentPlayer Long-Term Memory Workspace."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from tools.player import memory_workspace as mw  # noqa: E402
from tools.player import skills as player_skills  # noqa: E402

UTF8_BOM = b"\xef\xbb\xbf"


def _assert_no_bom(tc: unittest.TestCase, path: Path) -> None:
    raw = path.read_bytes()
    tc.assertFalse(raw.startswith(UTF8_BOM), f"UTF-8 BOM detected in {path}")


class TestMemoryWorkspaceInitAndScan(unittest.TestCase):
    def test_empty_workspace_auto_init_and_zero_error_degradation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ws_dir = Path(td) / "xingguang_mem"
            self.assertFalse(ws_dir.exists())

            ws = mw.MemoryWorkspace(ws_dir)
            self.assertTrue(ws_dir.is_dir())
            self.assertTrue((ws_dir / "runs").is_dir())
            for name in ("MEMORY.md", "preferences.md", "boss_lessons.md", "banter_memories.md"):
                p = ws_dir / name
                self.assertTrue(p.is_file(), f"Missing starter file {name}")
                _assert_no_bom(self, p)
            _assert_no_bom(self, ws_dir / "runs" / "index.json")

            scan = ws.scan_for_startup(persona="gemini_catgirl", seat_name="星光", partner_name="墨渊")
            self.assertTrue(scan["ok"])
            self.assertIn("<long_term_memory ", scan["promptBlock"])
            self.assertIn('seat="星光"', scan["promptBlock"])
            self.assertIn('partner="墨渊"', scan["promptBlock"])
            self.assertLessEqual(len(scan["promptBlock"]), ws.max_startup_chars)
            self.assertEqual(scan["manifest"]["filesScanned"], 4)
            self.assertEqual(scan["manifest"]["filesWithContent"], 0)
            self.assertEqual(scan["manifest"]["filesIncluded"], [])

            # Missing directory with auto_init=False degrades cleanly with zero error
            missing_ws = mw.MemoryWorkspace(Path(td) / "does_not_exist", auto_init=False)
            missing_scan = missing_ws.scan_for_startup()
            self.assertTrue(missing_scan["ok"])
            self.assertEqual(missing_scan["manifest"]["filesScanned"], 0)

    def test_user_handwritten_chinese_top_level_notes_scanned_highest_priority(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ws = mw.MemoryWorkspace(Path(td) / "mem")
            (ws.root / "MEMORY.md").write_text(
                "# 置顶长期记忆\n主人最爱和我一起打冰雷双重流。\n",
                encoding="utf-8",
            )
            (ws.root / "给星光的叮嘱.md").write_text(
                "卡戎商店的回血食物优先留给主人，千万别顺手抢啦！\n",
                encoding="utf-8",
            )
            (ws.root / "notes.txt").write_text("武器手感备注：法杖特技远程拉扯很稳。\n", encoding="utf-8")
            (ws.root / "preferences.md").write_text(
                "# 偏好\n- 偏好德墨忒尔冰冻法阵。\n",
                encoding="utf-8",
            )
            (ws.root / "boss_lessons.md").write_text(
                "# Boss 教训\n- 赫卡忒变羊弹要横向冲刺躲开。\n",
                encoding="utf-8",
            )
            (ws.root / "banter_memories.md").write_text(
                "# 双人高光\n- 上局双冰法阵 71 冰爆直接满血收官。\n",
                encoding="utf-8",
            )
            ws.record_run_summary(
                {
                    "runId": "run_top_prio",
                    "timestamp": "2026-12-03T22:00:00",
                    "outcome": "victory",
                    "biome": "Erebus",
                    "roomsCleared": 8,
                    "highlights": ["双猫满血无伤通关厄瑞波斯"],
                }
            )

            scan = ws.scan_for_startup(max_chars=4000)
            inc = scan["manifest"]["filesIncluded"]
            self.assertEqual(inc[0], "MEMORY.md")
            self.assertIn("给星光的叮嘱.md", inc[1:3])
            self.assertIn("notes.txt", inc[1:3])
            self.assertLess(inc.index("给星光的叮嘱.md"), inc.index("preferences.md"))
            self.assertLess(inc.index("preferences.md"), inc.index("boss_lessons.md"))
            self.assertLess(inc.index("boss_lessons.md"), inc.index("banter_memories.md"))
            self.assertLess(inc.index("banter_memories.md"), inc.index(inc[-1]))
            self.assertTrue(inc[-1].startswith("runs/"))
            self.assertIn("主人最爱和我一起打冰雷双重流", scan["promptBlock"])
            self.assertIn("卡戎商店的回血食物优先留给主人", scan["promptBlock"])

    def test_priority_budget_truncation_manifest_and_targeted_read_note(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ws = mw.MemoryWorkspace(Path(td) / "mem", max_startup_chars=380, max_recent_runs=2)
            (ws.root / "MEMORY.md").write_text(
                "# 置顶\n" + "冰雷双重流必选核心要点。" * 10 + "\n",
                encoding="utf-8",
            )
            (ws.root / "preferences.md").write_text(
                "# 偏好\n" + "喜欢法杖远程压制与法阵控场。" * 18 + "\n",
                encoding="utf-8",
            )
            (ws.root / "boss_lessons.md").write_text(
                "# Boss 教训\n" + "赫卡忒二阶段优先辨认真身并横向躲变羊弹。" * 25 + "\n",
                encoding="utf-8",
            )
            (ws.root / "banter_memories.md").write_text(
                "# 趣事\n上次差点叼走主人的石榴，绒毛茸茸地炸毛了喵。\n",
                encoding="utf-8",
            )

            scan = ws.scan_for_startup()
            self.assertLessEqual(len(scan["promptBlock"]), 380)
            self.assertEqual(scan["chars"], len(scan["promptBlock"]))
            self.assertEqual(scan["maxChars"], 380)
            manifest = scan["manifest"]
            self.assertEqual(manifest["filesScanned"], 4)
            self.assertGreater(manifest["totalBytes"], 200)
            self.assertTrue(
                bool(manifest["truncatedFiles"]) or bool(manifest["omittedFiles"]),
                "Expected truncation or omission under tight max_startup_chars budget",
            )
            self.assertIn("MEMORY.md", manifest["filesIncluded"])

            # Targeted read_note retrieves full or capped content cleanly
            note = ws.read_note("boss_lessons.md", max_chars=80)
            self.assertTrue(note["ok"])
            self.assertTrue(note["truncated"])
            self.assertLessEqual(len(note["content"]), 80)
            self.assertIn("赫卡忒", note["content"])

            # Raw markdown keeps original rare chars; zh_safe=True filters them for game UI
            raw_banter = ws.read_note("banter_memories.md", zh_safe=False)
            self.assertIn("叼", raw_banter["content"])
            self.assertIn("茸", raw_banter["content"])
            safe_banter = ws.read_note("banter_memories.md", zh_safe=True)
            self.assertNotIn("叼", safe_banter["content"])
            self.assertNotIn("茸", safe_banter["content"])
            self.assertIn("喵", safe_banter["content"])


class TestMemoryWorkspaceSecurity(unittest.TestCase):
    def test_path_traversal_absolute_and_special_paths_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            outside = base / "outside.txt"
            outside.write_text("TOP SECRET OUTSIDE DATA\n", encoding="utf-8")
            ws = mw.MemoryWorkspace(base / "workspace")

            attack_paths = [
                "../outside.txt",
                "..\\outside.txt",
                "runs/../../outside.txt",
                str(outside),
                "/etc/passwd",
                "C:\\Windows\\win.ini",
                "C:outside.txt",
                "MEMORY.md:stream",
                "MEMORY.md\x00.txt",
                "",
                ".",
                "..",
            ]
            for bad in attack_paths:
                with self.subTest(bad_path=bad):
                    with self.assertRaises(mw.MemorySecurityError):
                        ws.read_note(bad)

    def test_escaping_symlink_and_hidden_binary_oversized_files_blocked(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            outside_file = base / "outside_secret.md"
            outside_file.write_text("SECRET_SHOULD_NEVER_APPEAR\n", encoding="utf-8")
            outside_dir = base / "outside_dir"
            outside_dir.mkdir()
            (outside_dir / "leak.md").write_text("DIR_LEAK_NEVER_APPEAR\n", encoding="utf-8")

            ws = mw.MemoryWorkspace(base / "workspace", max_file_bytes=4096)
            # Hidden file, binary file, non-text file, oversized file
            (ws.root / ".hidden_note.md").write_text("HIDDEN_SECRET\n", encoding="utf-8")
            (ws.root / "binary_fake.md").write_bytes(b"hello\x00world\x00binary")
            (ws.root / "image.png").write_bytes(b"\x89PNG\r\n\x1a\nfake")
            (ws.root / "huge.md").write_text("x" * 8192, encoding="utf-8")

            # Attempt real symlink creation (works on Linux/macOS & Windows Dev Mode)
            file_link = ws.root / "escape_link.md"
            dir_link = ws.root / "escape_dir"
            created_real_file_link = False
            created_real_dir_link = False
            try:
                os.symlink(outside_file, file_link)
                created_real_file_link = True
            except OSError:
                pass
            try:
                os.symlink(outside_dir, dir_link, target_is_directory=True)
                created_real_dir_link = True
            except OSError:
                pass

            # On Windows without symlink privilege, also test NTFS junction for dir escape
            if not created_real_dir_link and os.name == "nt":
                try:
                    proc = subprocess.run(
                        ["cmd", "/c", "mklink", "/J", str(dir_link), str(outside_dir)],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    if proc.returncode == 0 and dir_link.exists():
                        created_real_dir_link = True
                except OSError:
                    pass

            scan = ws.scan_for_startup()
            self.assertNotIn("SECRET_SHOULD_NEVER_APPEAR", scan["promptBlock"])
            self.assertNotIn("DIR_LEAK_NEVER_APPEAR", scan["promptBlock"])
            self.assertNotIn("HIDDEN_SECRET", scan["promptBlock"])
            self.assertGreaterEqual(scan["manifest"]["skippedBinary"], 1)
            self.assertGreaterEqual(scan["manifest"]["skippedTooLarge"], 1)
            self.assertGreaterEqual(scan["manifest"]["skippedNonText"], 1)

            if created_real_file_link:
                self.assertGreaterEqual(scan["manifest"]["skippedUnsafe"], 1)
                with self.assertRaises(mw.MemorySecurityError):
                    ws.read_note("escape_link.md")

            if created_real_dir_link:
                self.assertGreaterEqual(scan["manifest"]["skippedUnsafe"], 1)
                with self.assertRaises(mw.MemorySecurityError):
                    ws.read_note("escape_dir/leak.md")

            # Deterministic mocked symlink escape test (always runs even without OS symlink privileges)
            fake_link = ws.root / "mocked_escape.md"
            fake_link.write_text("placeholder", encoding="utf-8")
            orig_is_symlink = Path.is_symlink
            orig_resolve = Path.resolve

            def _mock_is_symlink(p: Path) -> bool:
                if p.name == "mocked_escape.md":
                    return True
                return orig_is_symlink(p)

            def _mock_resolve(p: Path, strict: bool = False) -> Path:
                if p.name == "mocked_escape.md":
                    return outside_file.resolve(strict=False)
                return orig_resolve(p, strict=strict)

            with mock.patch.object(Path, "is_symlink", _mock_is_symlink), mock.patch.object(
                Path, "resolve", _mock_resolve
            ):
                with self.assertRaises(mw.MemorySecurityError):
                    ws.read_note("mocked_escape.md")
                scan_mocked = ws.scan_for_startup()
                self.assertGreaterEqual(scan_mocked["manifest"]["skippedUnsafe"], 1)
                self.assertNotIn("mocked_escape.md", scan_mocked["manifest"]["filesIncluded"])


class TestSlowPlanMemoryAndRuns(unittest.TestCase):
    def test_handle_slow_plan_memory_idempotent_dedupe_and_atomic_no_bom(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ws = mw.MemoryWorkspace(Path(td) / "mem")

            # Single dict memoryWrite
            plan_v2 = {
                "version": 2,
                "updatedAt": 1700000001.5,
                "source": "slow-brain",
                "memoryWrite": {
                    "category": "boss",
                    "title": "赫卡忒真假分身辨识",
                    "content": "真身出手前脚下光环更亮，优先集火真身并横向闪避变羊弹。",
                    "dedupeKey": "hecate_clone_tell",
                },
            }
            r1 = mw.handle_slow_plan_memory(plan_v2, ws)
            self.assertTrue(r1["ok"])
            self.assertFalse(r1["planSkipped"])
            self.assertEqual(r1["writtenCount"], 1)
            self.assertEqual(r1["duplicateCount"], 0)

            boss_path = ws.root / "boss_lessons.md"
            _assert_no_bom(self, boss_path)
            boss_text_after_r1 = boss_path.read_text(encoding="utf-8")
            self.assertEqual(boss_text_after_r1.count("赫卡忒真假分身辨识"), 1)

            # Repeating exact same plan version -> skipped at plan-version gate
            r2 = mw.handle_slow_plan_memory(plan_v2, ws)
            self.assertTrue(r2["planSkipped"])
            self.assertEqual(r2["writtenCount"], 0)
            self.assertEqual(boss_path.read_text(encoding="utf-8"), boss_text_after_r1)

            # Newer plan version with list containing same dedupeKey + a new build item
            plan_v3 = {
                "version": 3,
                "updatedAt": 1700000010.0,
                "source": "slow-brain",
                "memoryWrite": [
                    {
                        "category": "boss",
                        "title": "赫卡忒分身补充",
                        "content": "重复的 dedupeKey 不应该再次写入。",
                        "dedupeKey": "HECATE_CLONE_TELL",
                    },
                    {
                        "category": "build",
                        "title": "冰雷法阵连携",
                        "content": "德墨忒尔冰雪之环配合宙斯雷击在厄瑞波斯清房极稳。",
                        "dedupeKey": "duo_frost_bolt_cast",
                    },
                ],
            }
            r3 = mw.handle_slow_plan_memory(plan_v3, ws)
            self.assertFalse(r3["planSkipped"])
            self.assertEqual(r3["writtenCount"], 1)
            self.assertEqual(r3["duplicateCount"], 1)
            self.assertEqual(boss_path.read_text(encoding="utf-8"), boss_text_after_r1)

            pref_path = ws.root / "preferences.md"
            _assert_no_bom(self, pref_path)
            pref_text = pref_path.read_text(encoding="utf-8")
            self.assertIn("[构筑] 冰雷法阵连携", pref_text)

            # Even if .memory_state.json is removed, inline dedupe marker still prevents duplicates
            ws.state_path.unlink(missing_ok=True)
            ws_reloaded = mw.MemoryWorkspace(ws.root)
            plan_v4 = {
                "version": 4,
                "updatedAt": 1700000020.0,
                "memoryWrite": {
                    "category": "boss",
                    "title": "赫卡忒真假分身辨识",
                    "content": "再次尝试写入相同 dedupeKey。",
                    "dedupeKey": "hecate_clone_tell",
                },
            }
            r4 = mw.handle_slow_plan_memory(plan_v4, ws_reloaded)
            self.assertEqual(r4["writtenCount"], 0)
            self.assertEqual(r4["duplicateCount"], 1)

            # Verify no leftover .tmp files exist anywhere in workspace
            tmp_files = list(ws.root.rglob("*.tmp"))
            self.assertEqual(tmp_files, [])
            _assert_no_bom(self, ws.state_path)

    def test_record_run_summary_and_prune_old_runs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ws = mw.MemoryWorkspace(Path(td) / "mem", max_recent_runs=2)

            created_paths: list[str] = []
            for idx in range(1, 6):
                res = ws.record_run_summary(
                    {
                        "runId": f"run0{idx}",
                        "timestamp": f"2026-12-03T20:0{idx}:00",
                        "outcome": "victory" if idx % 2 == 1 else "defeat",
                        "biome": "Erebus",
                        "roomsCleared": idx + 3,
                        "durationSec": 82.2 + idx,
                        "seatName": "星光",
                        "partnerName": "墨渊",
                        "weapon": "女巫法杖",
                        "boons": ["冰雪之环", "冰霜绝技"],
                        "bossesDefeated": ["赫卡忒"] if idx % 2 == 1 else [],
                        "highlights": [f"第{idx}局亮点：并肩冰爆清房"],
                    }
                )
                self.assertTrue(res["ok"])
                created_paths.append(res["relPath"])
                p = Path(res["path"])
                self.assertTrue(p.is_file())
                _assert_no_bom(self, p)
                text = p.read_text(encoding="utf-8")
                # Validate JSON frontmatter parses cleanly
                parts = text.split("---", 2)
                self.assertGreaterEqual(len(parts), 3)
                meta = json.loads(parts[1].strip())
                self.assertEqual(meta["runId"], f"run0{idx}")

            # Before pruning: 5 total runs, startup scan includes only max_recent_runs=2 newest
            scan_before = ws.scan_for_startup(max_chars=5000)
            self.assertEqual(scan_before["manifest"]["totalRuns"], 5)
            self.assertEqual(scan_before["manifest"]["includedRuns"], 2)
            self.assertIn("run05", scan_before["promptBlock"])
            self.assertIn("run04", scan_before["promptBlock"])
            self.assertNotIn("run01", scan_before["promptBlock"])

            # Prune keeping newest 3 runs -> 2 older runs archived to runs/archive/
            pruned = ws.prune_old_runs(keep_last=3, archive=True)
            self.assertTrue(pruned["ok"])
            self.assertEqual(pruned["kept"], 3)
            self.assertEqual(pruned["pruned"], 2)
            self.assertTrue(pruned["archived"])

            active_md = sorted(p.name for p in (ws.root / "runs").glob("*.md"))
            archived_md = sorted(p.name for p in (ws.root / "runs" / "archive").glob("*.md"))
            self.assertEqual(len(active_md), 3)
            self.assertEqual(len(archived_md), 2)
            self.assertTrue(any("run05" in n for n in active_md))
            self.assertTrue(any("run01" in n for n in archived_md))

            index = json.loads((ws.root / "runs" / "index.json").read_text(encoding="utf-8"))
            self.assertEqual(len(index["runs"]), 3)
            self.assertEqual(index["archivedCount"], 2)

            # Archived runs are NOT re-scanned by scan_for_startup
            scan_after = ws.scan_for_startup(max_chars=5000)
            self.assertEqual(scan_after["manifest"]["totalRuns"], 3)
            self.assertNotIn("run01", scan_after["promptBlock"])


class TestCLIAndSkill(unittest.TestCase):
    def test_cli_add_scan_list_end_to_end(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ws_dir = Path(td) / "cli_mem"
            env = dict(os.environ)
            env["PYTHONIOENCODING"] = "utf-8"

            # 1. CLI add
            p_add = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "tools.player.memory_workspace",
                    "add",
                    "--dir",
                    str(ws_dir),
                    "--category",
                    "boss",
                    "--title",
                    "塞壬优先集火",
                    "--content",
                    "二阶段先打断主唱或鼓手，减少全屏弹幕压力。",
                    "--dedupe-key",
                    "sirens_priority",
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p_add.returncode, 0, f"add failed: {p_add.stderr}")
            add_data = json.loads(p_add.stdout)
            self.assertTrue(add_data["written"])
            self.assertEqual(add_data["relPath"], "boss_lessons.md")

            # 2. CLI scan
            p_scan = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "tools.player.memory_workspace",
                    "scan",
                    "--dir",
                    str(ws_dir),
                    "--seat-name",
                    "星光",
                    "--partner-name",
                    "墨渊",
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p_scan.returncode, 0, f"scan failed: {p_scan.stderr}")
            self.assertIn("<long_term_memory ", p_scan.stdout)
            self.assertIn("塞壬优先集火", p_scan.stdout)
            self.assertIn("--- MANIFEST ---", p_scan.stdout)

            # 3. CLI list
            p_list = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "tools.player.memory_workspace",
                    "list",
                    "--dir",
                    str(ws_dir),
                    "--json",
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p_list.returncode, 0, f"list failed: {p_list.stderr}")
            list_data = json.loads(p_list.stdout)
            self.assertTrue(list_data["ok"])
            self.assertGreaterEqual(list_data["count"], 4)
            boss_items = [f for f in list_data["files"] if f["relPath"] == "boss_lessons.md"]
            self.assertEqual(len(boss_items), 1)
            self.assertTrue(boss_items[0]["hasContent"])

    def test_long_term_memory_skill_exists_no_bom_and_slow_only(self) -> None:
        skill_path = ROOT / "tools" / "player" / "skills" / "long-term-memory" / "SKILL.md"
        self.assertTrue(skill_path.is_file(), "Missing tools/player/skills/long-term-memory/SKILL.md")
        _assert_no_bom(self, skill_path)

        slow_skills = player_skills.load_skills(role="slow")
        fast_skills = player_skills.load_skills(role="fast")
        slow_names = player_skills.skill_names(slow_skills)
        fast_names = player_skills.skill_names(fast_skills)

        self.assertIn("long-term-memory", slow_names)
        self.assertNotIn("long-term-memory", fast_names)

        doc = next(sk for sk in slow_skills if sk.name == "long-term-memory")
        self.assertEqual(doc.applies_to, ("slow",))
        self.assertIn("<long_term_memory>", doc.body)
        self.assertIn("memoryWrite", doc.body)


if __name__ == "__main__":
    unittest.main()
