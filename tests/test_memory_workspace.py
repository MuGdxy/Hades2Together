"""Offline unit tests for H2T D113 AgentPlayer Long-Term Memory Workspace."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from tools.player import blackboard as player_blackboard  # noqa: E402
from tools.player import memory_manager_api as mapi  # noqa: E402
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
        self.assertIn("memory_sync_failed", doc.body)
        self.assertIn("memory_sync_ok", doc.body)
        self.assertIn("localSaved", doc.body)


class TestMemoryPackZip(unittest.TestCase):
    def test_export_zip_excludes_git_and_state_and_merges_without_overwrite(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src = mw.MemoryWorkspace(base / "src_ws")
            src.add_memory("note", "冰雷流约定", "主人喜欢冰雷双重流，优先拿冰雪之环。", dedupe_key="frost_bolt")
            src.add_memory("boss", "赫卡忒分身", "真身光环更亮，优先集火真身。", dedupe_key="hecate_tell")
            src.save_note("给星光的嘱托.md", "卡戎商店的回血优先留给主人。\n")
            src.record_run_summary(
                {
                    "runId": "pack_run1",
                    "timestamp": "2026-12-03T23:10:00",
                    "outcome": "victory",
                    "biome": "Erebus",
                    "highlights": ["满血双冰清房"],
                }
            )
            # Simulate .git dir and stray temp file that MUST be excluded from export
            (src.root / ".git").mkdir(exist_ok=True)
            (src.root / ".git" / "config").write_text("[core]\n", encoding="utf-8")
            (src.root / "scratch.tmp").write_text("temp", encoding="utf-8")

            pack_zip = base / "xingguang_pack.zip"
            exp = src.export_zip(pack_zip)
            self.assertTrue(exp["ok"])
            self.assertTrue(pack_zip.is_file())
            self.assertGreaterEqual(exp["fileCount"], 5)

            with zipfile.ZipFile(pack_zip, "r") as zf:
                names = set(zf.namelist())
                self.assertIn(mw.PACK_MANIFEST_FILENAME, names)
                self.assertIn("MEMORY.md", names)
                self.assertIn("给星光的嘱托.md", names)
                self.assertTrue(any(n.startswith("runs/") and n.endswith(".md") for n in names))
                self.assertFalse(any(n.startswith(".git") for n in names))
                self.assertNotIn(".memory_state.json", names)
                self.assertNotIn("scratch.tmp", names)

            # Target workspace already has user notes -> merge MUST preserve both sides
            dst = mw.MemoryWorkspace(base / "dst_ws")
            dst.save_note("MEMORY.md", "# 置顶长期记忆 (MEMORY)\n本地已有嘱托：别抢我的石榴！\n")
            dst.save_note("给星光的嘱托.md", "本地已有规则：遇到喷泉先让残血喝。\n")

            imp = dst.import_zip(pack_zip, mode="merge")
            self.assertTrue(imp["ok"])
            self.assertEqual(imp["mode"], "merge")
            self.assertTrue(imp["manifestVerified"])
            self.assertIn("MEMORY.md", imp["mergedFiles"])
            self.assertIn("给星光的嘱托.md", imp["mergedFiles"])

            merged_mem = (dst.root / "MEMORY.md").read_text(encoding="utf-8")
            self.assertIn("本地已有嘱托：别抢我的石榴！", merged_mem)
            self.assertIn("主人喜欢冰雷双重流", merged_mem)
            _assert_no_bom(self, dst.root / "MEMORY.md")

            merged_custom = (dst.root / "给星光的嘱托.md").read_text(encoding="utf-8")
            self.assertIn("本地已有规则：遇到喷泉先让残血喝。", merged_custom)
            self.assertIn("卡戎商店的回血优先留给主人。", merged_custom)

            # Re-importing the exact same zip in merge mode is idempotent (no duplicate appends)
            imp2 = dst.import_zip(pack_zip, mode="merge")
            self.assertEqual(imp2["mergedFiles"], [])
            self.assertEqual((dst.root / "MEMORY.md").read_text(encoding="utf-8"), merged_mem)

            # Replace mode backs up current workspace first, then replaces cleanly
            rep = dst.import_zip(pack_zip, mode="replace")
            self.assertTrue(rep["ok"])
            self.assertEqual(rep["mode"], "replace")
            self.assertIsNotNone(rep["backupPath"])
            backup_zip = Path(rep["backupPath"])
            self.assertTrue(backup_zip.is_file())
            with zipfile.ZipFile(backup_zip, "r") as bzf:
                backed_mem = bzf.read("MEMORY.md").decode("utf-8")
                self.assertIn("本地已有嘱托：别抢我的石榴！", backed_mem)
            replaced_mem = (dst.root / "MEMORY.md").read_text(encoding="utf-8")
            self.assertNotIn("本地已有嘱托：别抢我的石榴！", replaced_mem)
            self.assertIn("主人喜欢冰雷双重流", replaced_mem)

    def test_import_zip_blocks_zip_slip_symlinks_bad_extensions_and_bad_checksum(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            ws = mw.MemoryWorkspace(base / "ws")

            # 1. Zip-Slip traversal
            slip_zip = base / "slip.zip"
            with zipfile.ZipFile(slip_zip, "w") as zf:
                zf.writestr("../escaped.md", "pwned")
            with self.assertRaises(mw.MemorySecurityError):
                ws.import_zip(slip_zip, mode="merge")
            self.assertFalse((base / "escaped.md").exists())

            # 2. Hidden / .git entry
            hidden_zip = base / "hidden.zip"
            with zipfile.ZipFile(hidden_zip, "w") as zf:
                zf.writestr(".git/config", "[core]\n")
            with self.assertRaises(mw.MemorySecurityError):
                ws.import_zip(hidden_zip, mode="merge")

            # 3. Illegal extension (.exe / .ps1)
            ext_zip = base / "bad_ext.zip"
            with zipfile.ZipFile(ext_zip, "w") as zf:
                zf.writestr("evil.ps1", "Write-Host hacked")
            with self.assertRaises(mw.MemorySecurityError):
                ws.import_zip(ext_zip, mode="merge")

            # 4. POSIX symlink stored inside zip
            symlink_zip = base / "symlink.zip"
            with zipfile.ZipFile(symlink_zip, "w") as zf:
                zi = zipfile.ZipInfo("link_note.md")
                zi.create_system = 3  # Unix
                zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                zf.writestr(zi, "../outside.txt")
            with self.assertRaises(mw.MemorySecurityError):
                ws.import_zip(symlink_zip, mode="merge")

            # 5. Tampered manifest checksum rejected
            good_zip = base / "good.zip"
            ws.save_note("note.md", "原始合法内容\n")
            ws.export_zip(good_zip)
            tampered_zip = base / "tampered.zip"
            with zipfile.ZipFile(good_zip, "r") as zin, zipfile.ZipFile(tampered_zip, "w") as zout:
                for info in zin.infolist():
                    data = zin.read(info)
                    if info.filename == "note.md":
                        data = b"TAMPERED CONTENT\n"
                    zout.writestr(info, data)
            with self.assertRaises(ValueError):
                ws.import_zip(tampered_zip, mode="merge")

    def test_cli_export_and_import_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            src_dir = base / "src"
            dst_dir = base / "dst"
            pack = base / "pack.zip"
            env = dict(os.environ)
            env["PYTHONIOENCODING"] = "utf-8"

            mw.MemoryWorkspace(src_dir).add_memory("banter", "猫耳警报", "双猫同时触发冰爆笑翻了喵！", dedupe_key="cat_ear")

            p_exp = subprocess.run(
                [sys.executable, "-m", "tools.player.memory_workspace", "export", "--dir", str(src_dir), "--out", str(pack)],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p_exp.returncode, 0, p_exp.stderr)
            self.assertTrue(json.loads(p_exp.stdout)["ok"])

            p_imp = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "tools.player.memory_workspace",
                    "import",
                    "--dir",
                    str(dst_dir),
                    "--in",
                    str(pack),
                    "--mode",
                    "merge",
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p_imp.returncode, 0, p_imp.stderr)
            imp_res = json.loads(p_imp.stdout)
            self.assertTrue(imp_res["ok"])
            self.assertIn("猫耳警报", (dst_dir / "banter_memories.md").read_text(encoding="utf-8"))


class TestGitSelfHostedSync(unittest.TestCase):
    def _init_bare_repo(self, path: Path) -> None:
        path.mkdir(parents=True, exist_ok=True)
        p = subprocess.run(
            ["git", "init", "--bare", str(path)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(p.returncode, 0, p.stderr)

    def test_git_init_push_pull_and_lossless_conflict_preservation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            bare_remote = base / "remote.git"
            self._init_bare_repo(bare_remote)

            ws_a = mw.MemoryWorkspace(base / "machine_a")
            st0 = ws_a.git_status()
            self.assertTrue(st0["ok"])
            self.assertFalse(st0["initialized"])

            init_a = ws_a.git_init(remote_url=str(bare_remote), branch="main")
            self.assertTrue(init_a["ok"])
            self.assertTrue(init_a["initialized"])
            self.assertEqual(init_a["branch"], "main")
            self.assertTrue(init_a["hasRemote"])
            self.assertTrue((ws_a.root / ".gitignore").is_file())
            self.assertIn(".memory_state.json", (ws_a.root / ".gitignore").read_text(encoding="utf-8"))

            ws_a.add_memory("note", "机台A偏好", "主机A习惯优先德墨忒尔冰冻法阵。", dedupe_key="machine_a_pref")
            ws_a.record_run_summary({"runId": "git_r1", "outcome": "victory", "biome": "Erebus"})
            st_dirty = ws_a.git_status()
            self.assertGreater(st_dirty["dirtyCount"], 0)
            self.assertNotIn(".memory_state.json", st_dirty["changedFiles"])

            sync_a = ws_a.git_sync(auto_commit=True, pull=True, push=True, commit_message="feat: initial memory sync")
            self.assertTrue(sync_a["ok"], sync_a)
            self.assertTrue(sync_a["committed"])
            self.assertTrue(sync_a["pushed"])
            self.assertTrue(sync_a["remoteBranchEmpty"])
            self.assertEqual(ws_a.git_status()["dirtyCount"], 0)

            # Machine B initializes against the same bare remote and pulls cleanly
            ws_b = mw.MemoryWorkspace(base / "machine_b")
            init_b = ws_b.git_init(remote_url=str(bare_remote), branch="main")
            self.assertTrue(init_b["ok"])
            sync_b = ws_b.git_sync(auto_commit=False, pull=True, push=False)
            self.assertTrue(sync_b["ok"], sync_b)
            self.assertTrue(sync_b["pulled"])
            self.assertIn("主机A习惯优先德墨忒尔冰冻法阵", (ws_b.root / "MEMORY.md").read_text(encoding="utf-8"))

            # Now create a true same-line edit conflict on MEMORY.md between A and B!
            ws_a.save_note("MEMORY.md", "# 置顶长期记忆 (MEMORY)\n来自机器A的新约定：卡戎商店先买石榴。\n")
            sync_a2 = ws_a.git_sync(auto_commit=True, pull=True, push=True)
            self.assertTrue(sync_a2["ok"], sync_a2)
            self.assertTrue(sync_a2["pushed"])

            ws_b.save_note("MEMORY.md", "# 置顶长期记忆 (MEMORY)\n来自机器B的新约定：残血优先走泉水房。\n")
            sync_b2 = ws_b.git_sync(auto_commit=True, pull=True, push=True)
            self.assertTrue(sync_b2["ok"], sync_b2)
            self.assertTrue(sync_b2["conflictPreserved"])
            self.assertEqual(sync_b2["status"], "merged_with_conflict_preservation")
            self.assertIn("MEMORY.md", sync_b2["conflictedFiles"])
            self.assertTrue(sync_b2["pushed"])

            final_mem = (ws_b.root / "MEMORY.md").read_text(encoding="utf-8")
            self.assertIn("来自机器A的新约定：卡戎商店先买石榴。", final_mem)
            self.assertIn("来自机器B的新约定：残血优先走泉水房。", final_mem)
            self.assertNotIn("<<<<<<<", final_mem)
            self.assertNotIn("=======", final_mem)
            self.assertNotIn(">>>>>>>", final_mem)

            # Machine A pulls B's conflict-preserved merge cleanly
            sync_a3 = ws_a.git_sync(auto_commit=False, pull=True, push=False)
            self.assertTrue(sync_a3["ok"], sync_a3)
            self.assertIn("来自机器B的新约定：残血优先走泉水房。", (ws_a.root / "MEMORY.md").read_text(encoding="utf-8"))

    def test_cli_git_init_status_sync_smoke(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            bare_remote = base / "cli_remote.git"
            self._init_bare_repo(bare_remote)
            ws_dir = base / "cli_git_ws"
            env = dict(os.environ)
            env["PYTHONIOENCODING"] = "utf-8"

            p1 = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "tools.player.memory_workspace",
                    "git-init",
                    "--dir",
                    str(ws_dir),
                    "--remote",
                    str(bare_remote),
                    "--branch",
                    "main",
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p1.returncode, 0, p1.stderr)
            self.assertTrue(json.loads(p1.stdout)["initialized"])

            p2 = subprocess.run(
                [sys.executable, "-m", "tools.player.memory_workspace", "git-status", "--dir", str(ws_dir)],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p2.returncode, 0, p2.stderr)
            self.assertTrue(json.loads(p2.stdout)["hasRemote"])

            p3 = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "tools.player.memory_workspace",
                    "git-sync",
                    "--dir",
                    str(ws_dir),
                    "--push",
                    "--message",
                    "cli sync test",
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p3.returncode, 0, p3.stderr)
            res3 = json.loads(p3.stdout)
            self.assertTrue(res3["ok"])
            self.assertTrue(res3["pushed"])

            # Add new memory and run CLI git-push-pr (never touches main!)
            ws = mw.MemoryWorkspace(ws_dir)
            main_before = subprocess.run(
                ["git", "rev-parse", "refs/heads/main"],
                cwd=str(bare_remote),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            ws.add_memory("boss", "CLI PR 教训", "通过 git-push-pr 提案更新记忆。", dedupe_key="cli_pr_lesson")

            p4 = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "tools.player.memory_workspace",
                    "git-push-pr",
                    "--dir",
                    str(ws_dir),
                    "--branch",
                    "memory/proposed",
                    "--base-branch",
                    "main",
                    "--title",
                    "CLI PR memory proposal",
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(p4.returncode, 0, p4.stderr)
            res4 = json.loads(p4.stdout)
            self.assertTrue(res4["ok"])
            self.assertTrue(res4["pushed"])
            self.assertEqual(res4["prBranch"], "memory/proposed")
            main_after = subprocess.run(
                ["git", "rev-parse", "refs/heads/main"],
                cwd=str(bare_remote),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            self.assertEqual(main_after, main_before)

    def test_git_push_pr_never_overwrites_main_and_mocks_gh_create_and_edit(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            bare_remote = base / "pr_remote.git"
            self._init_bare_repo(bare_remote)

            ws = mw.MemoryWorkspace(base / "pr_ws")
            ws.git_init(remote_url=str(bare_remote), branch="main")
            ws.save_note("MEMORY.md", "# 置顶长期记忆 (MEMORY)\n初始主干记忆。\n")
            init_sync = ws.git_sync(auto_commit=True, pull=True, push=True, commit_message="init main")
            self.assertTrue(init_sync["ok"], init_sync)

            local_main_before = subprocess.run(
                ["git", "rev-parse", "refs/heads/main"],
                cwd=str(ws.root),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            remote_main_before = subprocess.run(
                ["git", "rev-parse", "refs/heads/main"],
                cwd=str(bare_remote),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            self.assertEqual(local_main_before, remote_main_before)

            # Hard guard: refusing to use base_branch as PR branch
            with self.assertRaises(ValueError):
                ws.git_push_pr(branch="main", base_branch="main")

            # Add new memory and push via git_push_pr with mocked `gh` CLI
            ws.add_memory("boss", "赫卡忒三阶段", "召唤分身时先看脚下光环识别真身。", dedupe_key="hecate_p3")
            gh_calls: list[list[str]] = []

            def _fake_run_gh(gh_exe: str, args: list[str], *, timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
                gh_calls.append([gh_exe, *args])
                if args[:2] == ["pr", "list"]:
                    return subprocess.CompletedProcess([gh_exe, *args], 0, stdout="[]\n", stderr="")
                if args[:2] == ["pr", "create"]:
                    return subprocess.CompletedProcess(
                        [gh_exe, *args],
                        0,
                        stdout="https://github.com/user/h2t-memory/pull/42\n",
                        stderr="",
                    )
                raise AssertionError(f"Unexpected gh args: {args}")

            with mock.patch.object(ws, "_run_gh", side_effect=_fake_run_gh):
                res1 = ws.git_push_pr(
                    branch="memory/proposed",
                    base_branch="main",
                    title="局末记忆提案：赫卡忒三阶段",
                    body="请玩家审阅后决定是否合并到 main。",
                    create_pr=True,
                    github_remote=True,
                    gh_bin="gh",
                )

            self.assertTrue(res1["ok"], res1)
            self.assertEqual(res1["status"], "pr_created")
            self.assertEqual(res1["prBranch"], "memory/proposed")
            self.assertEqual(res1["baseBranch"], "main")
            self.assertTrue(res1["committed"])
            self.assertTrue(res1["pushed"])
            self.assertTrue(res1["prCreated"])
            self.assertFalse(res1["prUpdated"])
            self.assertEqual(res1["prUrl"], "https://github.com/user/h2t-memory/pull/42")

            # Verify `gh pr list` + `gh pr create` exact arguments
            self.assertEqual(len(gh_calls), 2)
            self.assertEqual(
                gh_calls[0],
                ["gh", "pr", "list", "--head", "memory/proposed", "--base", "main", "--state", "open", "--json", "number,url"],
            )
            self.assertEqual(
                gh_calls[1],
                [
                    "gh",
                    "pr",
                    "create",
                    "--base",
                    "main",
                    "--head",
                    "memory/proposed",
                    "--title",
                    "局末记忆提案：赫卡忒三阶段",
                    "--body",
                    "请玩家审阅后决定是否合并到 main。",
                ],
            )

            # Verify `main` is 100% untouched both locally AND on bare remote, while PR branch is pushed
            local_main_after = subprocess.run(
                ["git", "rev-parse", "refs/heads/main"],
                cwd=str(ws.root),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            remote_main_after = subprocess.run(
                ["git", "rev-parse", "refs/heads/main"],
                cwd=str(bare_remote),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            remote_pr_sha = subprocess.run(
                ["git", "rev-parse", "refs/heads/memory/proposed"],
                cwd=str(bare_remote),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            self.assertEqual(local_main_after, local_main_before)
            self.assertEqual(remote_main_after, remote_main_before)
            self.assertNotEqual(remote_pr_sha, remote_main_before)

            # Second update on the same draft branch -> updates existing PR via `gh pr edit` (no duplicate PR)
            ws.add_memory("banter", "双猫满血梗", "两只猫满血拿下厄瑞波斯，尾巴翘上天啦喵！", dedupe_key="duo_full_hp")
            gh_calls_2: list[list[str]] = []

            def _fake_run_gh_existing(gh_exe: str, args: list[str], *, timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
                gh_calls_2.append([gh_exe, *args])
                if args[:2] == ["pr", "list"]:
                    return subprocess.CompletedProcess(
                        [gh_exe, *args],
                        0,
                        stdout=json.dumps([{"number": 42, "url": "https://github.com/user/h2t-memory/pull/42"}]),
                        stderr="",
                    )
                if args[:2] == ["pr", "edit"]:
                    return subprocess.CompletedProcess([gh_exe, *args], 0, stdout="", stderr="")
                raise AssertionError(f"Unexpected gh args: {args}")

            with mock.patch.object(ws, "_run_gh", side_effect=_fake_run_gh_existing):
                res2 = ws.git_push_pr(
                    branch="memory/proposed",
                    base_branch="main",
                    title="局末记忆提案：更新双猫满血梗",
                    body="追加最新局末回忆。",
                    create_pr=True,
                    github_remote=True,
                    gh_bin="gh",
                )

            self.assertTrue(res2["ok"], res2)
            self.assertEqual(res2["status"], "pr_updated")
            self.assertFalse(res2["prCreated"])
            self.assertTrue(res2["prUpdated"])
            self.assertEqual(res2["prNumber"], 42)
            self.assertEqual(res2["prUrl"], "https://github.com/user/h2t-memory/pull/42")
            self.assertEqual(
                gh_calls_2[1],
                ["gh", "pr", "edit", "42", "--title", "局末记忆提案：更新双猫满血梗", "--body", "追加最新局末回忆。"],
            )

            # Non-GitHub self-hosted bare remote with auto-generated `memory/save-<ts>` branch degrades cleanly
            ws.add_memory("preference", "武器偏好", "双刀手感也很灵活。", dedupe_key="twin_blades")
            res3 = ws.git_push_pr(branch=None, base_branch="main", create_pr=True)
            self.assertTrue(res3["ok"], res3)
            self.assertEqual(res3["status"], "pr_branch_pushed")
            self.assertTrue(res3["prBranch"].startswith("memory/save-"))
            self.assertTrue(res3["pushed"])
            self.assertFalse(res3["prCreated"])
            self.assertEqual(res3["prSkippedReason"], "non_github_remote")
            self.assertIn(res3["prBranch"], res3["compareHint"])

            # Verify GitHub remote URL parser helper
            self.assertEqual(mw._parse_github_repo("https://github.com/MuGdxy/h2t-mem.git"), ("MuGdxy", "h2t-mem"))
            self.assertEqual(mw._parse_github_repo("git@github.com:MuGdxy/h2t-mem.git"), ("MuGdxy", "h2t-mem"))
            self.assertFalse(mw._is_github_remote(str(bare_remote)))

    def test_sync_event_emitter_emits_memory_sync_failed_and_ok_without_crashing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            unreachable_remote = base / "missing_remote_repo.git"  # intentionally never created
            ws = mw.MemoryWorkspace(base / "evt_ws")
            ws.git_init(remote_url=str(unreachable_remote), branch="main")
            ws.add_memory("note", "断网保底测试", "即使远端不可达，本地记忆也要安全保存。", dedupe_key="offline_safe")

            captured: list[dict] = []
            bb = player_blackboard.Blackboard(base / "bb_state")
            bb_emit = mw.make_blackboard_emitter(bb)

            def _combined_emit(ev: dict) -> None:
                captured.append(ev)
                bb_emit(ev)

            # 1. Push to unreachable remote -> MUST NOT raise; emits memory_sync_failed with localSaved=True
            fail_res = ws.git_push_pr(
                branch="memory/proposed",
                base_branch="main",
                title="Offline PR test",
                create_pr=True,
                on_event=_combined_emit,
            )
            self.assertFalse(fail_res["ok"])
            self.assertEqual(fail_res["status"], "push_failed")
            self.assertTrue(fail_res["localSaved"])
            self.assertTrue(fail_res["committed"])
            self.assertEqual(len(captured), 1)
            ev_fail = captured[0]
            self.assertEqual(ev_fail["kind"], "memory_sync_failed")
            self.assertEqual(ev_fail["action"], "git_push_pr")
            self.assertEqual(ev_fail["branch"], "memory/proposed")
            self.assertTrue(ev_fail["localSaved"])
            self.assertTrue(bool(ev_fail["error"]))

            # 2. Now point to a real bare remote, but mock `gh pr create` failure -> emits memory_sync_failed
            bare_remote = base / "real_remote.git"
            self._init_bare_repo(bare_remote)
            ws.git_init(remote_url=str(bare_remote), branch="main")
            ws.add_memory("boss", "PR 失败测试", "验证 gh pr create 失败时事件与本地保存。", dedupe_key="gh_fail_test")

            def _fake_gh_fail(gh_exe: str, args: list[str], *, timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
                if args[:2] == ["pr", "list"]:
                    return subprocess.CompletedProcess([gh_exe, *args], 0, stdout="[]\n", stderr="")
                return subprocess.CompletedProcess([gh_exe, *args], 1, stdout="", stderr="gh auth expired")

            with mock.patch.object(ws, "_run_gh", side_effect=_fake_gh_fail):
                pr_fail_res = ws.git_push_pr(
                    branch="memory/proposed",
                    base_branch="main",
                    title="GH fail test",
                    create_pr=True,
                    github_remote=True,
                    gh_bin="gh",
                    on_event=_combined_emit,
                )
            self.assertFalse(pr_fail_res["ok"])
            self.assertEqual(pr_fail_res["status"], "pr_create_failed")
            self.assertTrue(pr_fail_res["pushed"])
            self.assertTrue(pr_fail_res["localSaved"])
            self.assertEqual(captured[-1]["kind"], "memory_sync_failed")
            self.assertIn("gh auth expired", captured[-1]["error"])

            # 3. Successful PR push -> emits memory_sync_ok with prUrl
            ws.add_memory("banter", "同步恢复", "网络恢复后顺利提了 PR 喵~", dedupe_key="sync_recovered")

            def _fake_gh_ok(gh_exe: str, args: list[str], *, timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
                if args[:2] == ["pr", "list"]:
                    return subprocess.CompletedProcess([gh_exe, *args], 0, stdout="[]\n", stderr="")
                return subprocess.CompletedProcess(
                    [gh_exe, *args],
                    0,
                    stdout="https://github.com/user/h2t-memory/pull/99\n",
                    stderr="",
                )

            with mock.patch.object(ws, "_run_gh", side_effect=_fake_gh_ok):
                ok_res = ws.git_push_pr(
                    branch="memory/proposed",
                    base_branch="main",
                    title="GH ok test",
                    create_pr=True,
                    github_remote=True,
                    gh_bin="gh",
                    on_event=_combined_emit,
                )
            self.assertTrue(ok_res["ok"], ok_res)
            self.assertEqual(captured[-1]["kind"], "memory_sync_ok")
            self.assertEqual(captured[-1]["action"], "git_push_pr")
            self.assertEqual(captured[-1]["branch"], "memory/proposed")
            self.assertEqual(captured[-1]["prUrl"], "https://github.com/user/h2t-memory/pull/99")

            # Verify Blackboard received all 3 events cleanly via make_blackboard_emitter
            bb_events = bb.read_events(consumer="slow", advance=True)
            self.assertEqual(
                [e["kind"] for e in bb_events],
                ["memory_sync_failed", "memory_sync_failed", "memory_sync_ok"],
            )
            self.assertEqual(bb_events[0]["priority"], "high")
            self.assertEqual(bb_events[2]["data"]["prUrl"], "https://github.com/user/h2t-memory/pull/99")

    def test_git_push_pr_recovers_cleanly_after_squash_merge_and_branch_delete(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            bare_remote = base / "squash_remote.git"
            self._init_bare_repo(bare_remote)

            ws = mw.MemoryWorkspace(base / "player_ws")
            ws.git_init(remote_url=str(bare_remote), branch="main")
            ws.save_note("MEMORY.md", "# 置顶长期记忆 (MEMORY)\n初始主干规则。\n")
            init_res = ws.git_sync(auto_commit=True, pull=True, push=True, commit_message="init main")
            self.assertTrue(init_res["ok"], init_res)

            # Run 1: push `memory/proposed` PR branch with 2 commits
            ws.add_memory("boss", "赫卡忒一阶段", "开局保持中距离绕圈输出。", dedupe_key="hecate_p1")
            r1 = ws.git_push_pr(branch="memory/proposed", base_branch="main", create_pr=False)
            self.assertTrue(r1["ok"], r1)
            self.assertTrue(r1["pushed"])

            ws.add_memory("boss", "赫卡忒二阶段", "召唤分身时辨认真身脚下光环。", dedupe_key="hecate_p2")
            r1b = ws.git_push_pr(branch="memory/proposed", base_branch="main", create_pr=False)
            self.assertTrue(r1b["ok"], r1b)
            self.assertTrue(r1b["pushed"])

            # Simulate user clicking "Squash and merge" + "Delete branch" on GitHub via a separate maintainer clone
            maintainer_dir = base / "maintainer_clone"
            subprocess.run(["git", "clone", str(bare_remote), str(maintainer_dir)], capture_output=True, check=True)
            subprocess.run(
                ["git", "checkout", "main"],
                cwd=str(maintainer_dir),
                capture_output=True,
                check=True,
            )
            subprocess.run(
                ["git", "merge", "--squash", "origin/memory/proposed"],
                cwd=str(maintainer_dir),
                capture_output=True,
                check=True,
            )
            # Also simulate user editing MEMORY.md on main right inside the squash merge!
            mem_on_main = maintainer_dir / "MEMORY.md"
            mem_on_main.write_text(
                mem_on_main.read_text(encoding="utf-8").rstrip() + "\n用户在 GitHub main 上补充：优先拿冰冻法阵。\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "add", "-A"], cwd=str(maintainer_dir), capture_output=True, check=True)
            subprocess.run(
                [
                    "git",
                    "-c",
                    "user.name=Maintainer",
                    "-c",
                    "user.email=maintainer@local",
                    "commit",
                    "-m",
                    "squash: merge memory/proposed (#1)",
                ],
                cwd=str(maintainer_dir),
                capture_output=True,
                check=True,
            )
            subprocess.run(["git", "push", "origin", "main"], cwd=str(maintainer_dir), capture_output=True, check=True)
            # Delete remote PR branch (`memory/proposed`) to slim down the repo!
            subprocess.run(
                ["git", "push", "origin", "--delete", "memory/proposed"],
                cwd=str(maintainer_dir),
                capture_output=True,
                check=True,
            )
            squash_main_sha = subprocess.run(
                ["git", "rev-parse", "refs/heads/main"],
                cwd=str(bare_remote),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()

            # Run 2: player's local workspace (still sitting on old pre-squash `memory/proposed`!) adds new memory
            ws.add_memory("boss", "塞壬二阶段", "优先集火鼓手，减少全屏弹幕。", dedupe_key="sirens_p2")
            ws.record_run_summary({"runId": "run_after_squash", "outcome": "victory", "biome": "Oceanus"})

            r2 = ws.git_push_pr(branch="memory/proposed", base_branch="main", create_pr=False)
            self.assertTrue(r2["ok"], r2)
            self.assertTrue(r2["pushed"])
            self.assertTrue(r2["rebasedOnLatestBase"])
            self.assertEqual(r2["prBranch"], "memory/proposed")

            # Verify:
            # 1) Remote `main` is STILL untouched at `squash_main_sha`
            remote_main_after = subprocess.run(
                ["git", "rev-parse", "refs/heads/main"],
                cwd=str(bare_remote),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            self.assertEqual(remote_main_after, squash_main_sha)

            # 2) New remote `memory/proposed` is a clean 1-commit child DIRECTLY on top of `squash_main_sha`!
            parent_of_pr = subprocess.run(
                ["git", "rev-parse", "refs/heads/memory/proposed^"],
                cwd=str(bare_remote),
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            self.assertEqual(parent_of_pr, squash_main_sha)

            # 3) User's GitHub edit in MEMORY.md was respected AND Run 1 + Run 2 boss lessons are all intact!
            self.assertIn("用户在 GitHub main 上补充：优先拿冰冻法阵。", (ws.root / "MEMORY.md").read_text(encoding="utf-8"))
            boss_text = (ws.root / "boss_lessons.md").read_text(encoding="utf-8")
            self.assertIn("赫卡忒一阶段", boss_text)
            self.assertIn("赫卡忒二阶段", boss_text)
            self.assertIn("塞壬二阶段", boss_text)


class TestMemoryManagerAPI(unittest.TestCase):
    def _http_json(
        self,
        url: str,
        *,
        method: str = "GET",
        payload: dict | None = None,
        headers: dict[str, str] | None = None,
    ) -> tuple[int, dict]:
        req_headers = dict(headers or {})
        data: bytes | None = None
        if payload is not None:
            data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            req_headers["Content-Type"] = "application/json; charset=utf-8"
        req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as err:
            try:
                return err.code, json.loads(err.read().decode("utf-8"))
            finally:
                err.close()

    def test_http_crud_scan_preview_zip_and_git_bridge(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            bare_remote = base / "api_remote.git"
            subprocess.run(["git", "init", "--bare", str(bare_remote)], capture_output=True, check=True)

            token = "test-launcher-secret"
            server, _ = mapi.create_memory_manager_server(
                base / "ws_ui",
                host="127.0.0.1",
                port=0,
                auth_token=token,
                quiet=True,
            )
            port = server.server_address[1]
            base_url = f"http://127.0.0.1:{port}"
            th = threading.Thread(target=server.serve_forever, daemon=True)
            th.start()
            auth = {"X-H2T-Token": token}

            try:
                # Unauthorized rejected with 401
                code_unauth, _ = self._http_json(f"{base_url}/api/memory/health")
                self.assertEqual(code_unauth, 401)

                # Health & list notes
                code, health = self._http_json(f"{base_url}/api/memory/health", headers=auth)
                self.assertEqual(code, 200)
                self.assertTrue(health["ok"])

                # PUT create & edit custom Chinese note
                code, saved = self._http_json(
                    f"{base_url}/api/memory/note",
                    method="PUT",
                    payload={"path": "启动器叮嘱.md", "content": "优先冰雷构筑，多和墨渊打连携！\n"},
                    headers=auth,
                )
                self.assertEqual(code, 200)
                self.assertEqual(saved["relPath"], "启动器叮嘱.md")

                # GET read note back
                q_path = urllib.parse.quote("启动器叮嘱.md")
                code, note = self._http_json(f"{base_url}/api/memory/note?path={q_path}", headers=auth)
                self.assertEqual(code, 200)
                self.assertIn("优先冰雷构筑", note["content"])

                # Path traversal rejected with 403
                code_bad, bad_res = self._http_json(
                    f"{base_url}/api/memory/note?path=../outside.txt",
                    headers=auth,
                )
                self.assertEqual(code_bad, 403)
                self.assertFalse(bad_res["ok"])

                # POST add structured memory
                code, added = self._http_json(
                    f"{base_url}/api/memory/add",
                    method="POST",
                    payload={
                        "category": "boss",
                        "title": "塞壬转阶段",
                        "content": "优先清鼓手减少弹幕干扰。",
                        "dedupeKey": "sirens_drum",
                    },
                    headers=auth,
                )
                self.assertEqual(code, 200)
                self.assertTrue(added["written"])

                # GET startup scan preview with usageRatio / usagePct
                seat_q = urllib.parse.quote("星光")
                code, preview = self._http_json(
                    f"{base_url}/api/memory/scan?max_chars=2400&seat_name={seat_q}",
                    headers=auth,
                )
                self.assertEqual(code, 200)
                self.assertIn("<long_term_memory ", preview["promptBlock"])
                self.assertIn("优先冰雷构筑", preview["promptBlock"])
                self.assertGreater(preview["usageRatio"], 0.0)
                self.assertLessEqual(preview["usageRatio"], 1.0)
                self.assertEqual(preview["usagePct"], preview["manifest"]["usagePct"])

                # POST export zip bytes over HTTP
                req_exp = urllib.request.Request(f"{base_url}/api/memory/export", data=b"", headers=auth, method="POST")
                with urllib.request.urlopen(req_exp, timeout=10) as resp:
                    self.assertEqual(resp.status, 200)
                    zip_bytes = resp.read()
                self.assertTrue(zip_bytes.startswith(b"PK"))

                # POST import zip bytes into a second server
                server2, _ = mapi.create_memory_manager_server(base / "ws_ui_2", host="127.0.0.1", port=0, quiet=True)
                port2 = server2.server_address[1]
                th2 = threading.Thread(target=server2.serve_forever, daemon=True)
                th2.start()
                try:
                    req_imp = urllib.request.Request(
                        f"http://127.0.0.1:{port2}/api/memory/import?mode=merge",
                        data=zip_bytes,
                        headers={"Content-Type": "application/zip"},
                        method="POST",
                    )
                    with urllib.request.urlopen(req_imp, timeout=10) as resp2:
                        imp_data = json.loads(resp2.read().decode("utf-8"))
                    self.assertTrue(imp_data["ok"])
                    self.assertTrue((base / "ws_ui_2" / "启动器叮嘱.md").is_file())
                finally:
                    server2.shutdown()
                    server2.server_close()

                # DELETE custom note and verify 404 afterwards
                code, deleted = self._http_json(
                    f"{base_url}/api/memory/note?path={q_path}",
                    method="DELETE",
                    headers=auth,
                )
                self.assertEqual(code, 200)
                self.assertTrue(deleted["deleted"])
                code_404, _ = self._http_json(f"{base_url}/api/memory/note?path={q_path}", headers=auth)
                self.assertEqual(code_404, 404)

                # Git init -> status -> sync over HTTP
                code, gi = self._http_json(
                    f"{base_url}/api/memory/git/init",
                    method="POST",
                    payload={"remoteUrl": str(bare_remote), "branch": "main"},
                    headers=auth,
                )
                self.assertEqual(code, 200)
                self.assertTrue(gi["initialized"])

                code, gs = self._http_json(f"{base_url}/api/memory/git/status", headers=auth)
                self.assertEqual(code, 200)
                self.assertTrue(gs["hasRemote"])

                code, gsync = self._http_json(
                    f"{base_url}/api/memory/git/sync",
                    method="POST",
                    payload={"autoCommit": True, "pull": True, "push": True, "commitMessage": "ui sync"},
                    headers=auth,
                )
                self.assertEqual(code, 200)
                self.assertTrue(gsync["ok"])
                self.assertTrue(gsync["pushed"])

                # Edit note then POST /api/memory/git/push-pr (main stays untouched, PR branch pushed)
                code, _ = self._http_json(
                    f"{base_url}/api/memory/note",
                    method="PUT",
                    payload={"path": "新提案.md", "content": "通过启动器发起 PR 提案记忆！\n"},
                    headers=auth,
                )
                self.assertEqual(code, 200)

                code, gpr = self._http_json(
                    f"{base_url}/api/memory/git/push-pr",
                    method="POST",
                    payload={
                        "branch": "memory/ui-proposed",
                        "baseBranch": "main",
                        "title": "Launcher UI memory PR",
                        "createPr": True,
                    },
                    headers=auth,
                )
                self.assertEqual(code, 200)
                self.assertTrue(gpr["ok"])
                self.assertTrue(gpr["pushed"])
                self.assertEqual(gpr["prBranch"], "memory/ui-proposed")
                self.assertTrue(gpr["baseUntouched"])
            finally:
                server.shutdown()
                server.server_close()


if __name__ == "__main__":
    unittest.main()
