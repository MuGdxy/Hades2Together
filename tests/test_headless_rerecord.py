"""Offline tests for headless authority trio wiring and reusable release video recorder."""

import json
import os
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class HeadlessRerecordTests(unittest.TestCase):
    def test_record_release_suite_dry_run_all_15_chapters(self):
        script = ROOT / "tools" / "milestone" / "record-release-suite.ps1"
        cmd = [
            "powershell.exe",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(script),
            "-Version",
            "v0.1.0",
            "-Layout",
            "guests-stack",
            "-Headless",
            "-DryRun",
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", check=True)
        plan = json.loads(res.stdout)
        self.assertEqual(plan["version"], "v0.1.0")
        self.assertEqual(plan["layout"], "guests-stack")
        self.assertEqual(plan["canvas"], "960x1080")
        self.assertTrue(plan["headlessAuthority"])
        self.assertEqual(plan["env"]["H2T_RECORD_LAYOUT"], "guests-stack")
        self.assertEqual(plan["env"]["H2T_TRIO_HEADLESS"], "1")
        self.assertEqual([s["suite"] for s in plan["suites"]], [
            "s0s2", "s3s5", "s6s8", "s9s11", "x", "speechsync", "cutscenebarrier"
        ])
        chapters = [c for s in plan["suites"] for c in s["chapters"]]
        self.assertEqual(chapters, [
            "s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11",
            "x1-x5", "speechsync", "cutscenebarrier",
        ])

    def test_record_release_suite_chapter_filter(self):
        script = ROOT / "tools" / "milestone" / "record-release-suite.ps1"
        cmd = [
            "powershell.exe",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(script),
            "-Version",
            "v0.1.0",
            "-Suites",
            "s0s2,speechsync",
            "-Chapters",
            "s2,speechsync",
            "-Headless",
            "-DryRun",
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", check=True)
        plan = json.loads(res.stdout)
        self.assertEqual([s["suite"] for s in plan["suites"]], ["s0s2", "speechsync"])
        self.assertEqual(plan["suites"][0]["chapters"], ["s2"])
        self.assertIn("-Only s2", plan["suites"][0]["command"])
        self.assertEqual(plan["suites"][1]["chapters"], ["speechsync"])

    def test_trio_render_options_headless_only_affects_server(self):
        ps = (
            f". '{ROOT / 'tools' / 'trio' / 'lock.ps1'}'; "
            f". '{ROOT / 'tools' / 'trio' / 'pool.ps1'}'; "
            "$env:H2T_TRIO_HEADLESS = '1'; "
            "$out = [ordered]@{ "
            "  server = @(Get-TrioRenderOptions 'server'); "
            "  guest1 = @(Get-TrioRenderOptions 'guest1'); "
            "  guest2 = @(Get-TrioRenderOptions 'guest2'); "
            "}; "
            "$out | ConvertTo-Json -Depth 4"
        )
        res = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=True,
        )
        data = json.loads(res.stdout)
        self.assertIn("/DisableAudio=true", data["server"])
        self.assertIn("/MSAA=false", data["server"])
        self.assertIn("/X=320", data["server"])
        self.assertNotIn("/ShowUIAnimations=false", data["server"])
        self.assertNotIn("/skipzpass", data["server"])
        self.assertNotIn("/DisableAudio=true", data["guest1"])
        self.assertNotIn("/DisableAudio=true", data["guest2"])
        self.assertIn("/X=960", data["guest1"])
        self.assertIn("/X=960", data["guest2"])

    def test_dual_and_prepare_and_authority_probe_contracts(self):
        dual = (ROOT / "tools" / "dual" / "dual.ps1").read_text(encoding="utf-8")
        self.assertIn("[switch]$Headless", dual)
        self.assertIn("$env:H2T_HEADLESS = '1'", dual)
        self.assertIn("$env:H2T_HEADLESS = '0'", dual)

        prepare = (ROOT / "tools" / "dual" / "prepare.ps1").read_text(encoding="utf-8")
        self.assertIn("F45454B81534DC2025053532C5A6DBBDC0F4462BD5277C1BC1C42BF8D1EB67BD", prepare)

        probe = (ROOT / "tools" / "dual" / "authority-probe.lua").read_text(encoding="utf-8")
        self.assertIn("dual-heartbeat.txt", probe)
        self.assertIn("h2t_headless_status", probe)


if __name__ == "__main__":
    unittest.main()
