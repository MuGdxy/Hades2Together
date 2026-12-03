import json
import os
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parent.parent
LAUNCHER = ROOT / "tools" / "headless" / "launch_authority.ps1"

EXPECTED_HEADLESS_CLI_FLAGS = [
    "/windowed",
    "/NoBorder=true",
    "/VSync=false",
    "/FpsLimit=60",
    "/RequireFocusToUpdate=false",
    "/DisableAudio=true",
    "/DisableBinks=true",
    "/UseLowResAssets=true",
    "/AutoDetectLowResAssets=false",
    "/MSAA=false",
    "/DrawBloom=false",
    "/DrawBlur=false",
    "/DrawLights=false",
    "/DrawGround=false",
    "/DrawColorGrading=false",
    "/DrawHealthFX=false",
    "/LightAndShadowEffect=false",
    "/EnableVfx=false",
    "/ShowUIAnimations=false",
    "/VfxFrameCap=0",
    "/PermanentVfxCap=0",
    "/SecondaryEffectsFrameCap=0",
    "/SfxFrameCap=0",
    "/Max3DShadows=0",
    "/AllowSaveLoad=false",
    "/EnableCloudSaves=false",
    "/UseAnalytics=false",
    "/CheckForCrashReports=false",
    "/AssetErrorAsserts=false",
    "/ShowSaveErrors=false",
    "/ShowLogFileError=false",
    "/MaxWorkerThreads=2",
    "/skipzpass",
    "/alternateloglocation=true",
]


class HeadlessLauncherTests(unittest.TestCase):
    def test_utf8_bom_and_dry_run_authority_only(self):
        self.assertTrue(LAUNCHER.is_file(), "launch_authority.ps1 missing")
        raw = LAUNCHER.read_bytes()
        self.assertTrue(raw.startswith(b"\xef\xbb\xbf"), "PowerShell .ps1 must have UTF-8 BOM")
        if os.name != "nt":
            self.skipTest("PowerShell tests require Windows")

        done = subprocess.run(
            [
                "powershell",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(LAUNCHER),
                "-DryRun",
                "-InstanceId",
                "dry_auth_1",
                "-WorkDir",
                r"C:\Temp\h2t-dry-test",
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        plan = json.loads(done.stdout)
        self.assertEqual(plan["mode"], "dry-run")
        self.assertEqual(plan["preset"], "headless")
        self.assertEqual(plan["instanceId"], "dry_auth_1")
        self.assertIsNone(plan["client"])

        auth = plan["authority"]
        for flag in EXPECTED_HEADLESS_CLI_FLAGS:
            self.assertIn(flag, auth["args"], f"missing CLI flag: {flag}")
        self.assertEqual(auth["statusUrl"], "http://127.0.0.1:27781/api/status")
        self.assertEqual(auth["playerEndpoint"], "127.0.0.1:27780")
        self.assertEqual(auth["env"]["H2T_HEADLESS"], "1")
        self.assertEqual(auth["env"]["H2T_INSTANCE_ID"], "dry_auth_1")
        self.assertEqual(auth["env"]["H2T_HEADLESS_TARGET_FPS"], "60")
        self.assertNotEqual(
            auth["savedGamesDir"].lower(),
            plan["realSavedGames"].lower(),
            "H2T_SAVED_GAMES_DIR must never point to real Saved Games",
        )
        self.assertEqual(auth["env"]["H2T_SAVED_GAMES_DIR"], auth["savedGamesDir"])

    def test_dry_run_with_client_local_host_mode(self):
        if os.name != "nt":
            self.skipTest("PowerShell tests require Windows")

        done = subprocess.run(
            [
                "powershell",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(LAUNCHER),
                "-DryRun",
                "-WithClient",
                "-WaitForClientExit",
                "-InstanceId",
                "local_host_1",
                "-WorkDir",
                r"C:\Temp\h2t-dry-withclient",
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        plan = json.loads(done.stdout)
        self.assertEqual(plan["mode"], "dry-run")

        auth = plan["authority"]
        client = plan["client"]
        self.assertIsNotNone(client)
        self.assertTrue(client["enabled"])
        self.assertEqual(auth["windowStyle"], "Hidden")
        self.assertEqual(auth["env"]["H2T_HEADLESS"], "1")
        self.assertEqual(client["windowStyle"], "Normal")
        self.assertEqual(client["connectTarget"], "127.0.0.1:27780")
        self.assertEqual(client["waitAuthorityStatusUrl"], "http://127.0.0.1:27781/api/status")
        self.assertTrue(client["autoStopAuthorityOnExit"])
        # Foreground player client must explicitly disable headless hooks!
        self.assertEqual(client["env"]["H2T_HEADLESS"], "0")
        self.assertEqual(client["env"]["H2T_SERVER_ADDRESS"], "127.0.0.1")
        self.assertEqual(client["env"]["H2T_PLAYER_PORT"], "27780")
        self.assertEqual(client["env"]["H2T_INSTANCE_ID"], "local_host_1_client")
        self.assertNotEqual(client["savedGamesDir"].lower(), auth["savedGamesDir"].lower())


if __name__ == "__main__":
    unittest.main()
