use std::fs;
use std::io::{Cursor, Write};
use std::process::{Command, Output};

use tempfile::tempdir;
use zip::write::SimpleFileOptions;

fn h2t_bin() -> &'static str {
    env!("CARGO_BIN_EXE_h2t")
}

fn run_h2t(args: &[&str]) -> Output {
    Command::new(h2t_bin())
        .args(args)
        .output()
        .expect("failed to execute h2t binary")
}

#[test]
fn every_command_and_subcommand_provides_complete_help() {
    let help_invocations: &[&[&str]] = &[
        &["--help"],
        &["env", "--help"],
        &["env", "detect", "--help"],
        &["config", "--help"],
        &["config", "show", "--help"],
        &["config", "set", "--help"],
        &["config", "path", "--help"],
        &["room", "--help"],
        &["room", "host", "--help"],
        &["room", "join", "--help"],
        &["room", "invite", "--help"],
        &["room", "parse-uri", "--help"],
        &["agent", "--help"],
        &["agent", "presets", "--help"],
        &["agent", "presets", "list", "--help"],
        &["agent", "presets", "show", "--help"],
        &["agent", "presets", "export", "--help"],
        &["agent", "presets", "import", "--help"],
        &["agent", "runtime", "--help"],
        &["agent", "runtime", "check", "--help"],
        &["agent", "runtime", "install", "--help"],
        &["agent", "launch-plan", "--help"],
        &["appearance", "--help"],
        &["appearance", "list", "--help"],
        &["appearance", "set", "--help"],
        &["voice", "--help"],
        &["voice", "list", "--help"],
        &["voice", "validate", "--help"],
        &["voice", "import", "--help"],
        &["voice", "fetch", "--help"],
        &["voice", "equip", "--help"],
        &["memory", "--help"],
        &["memory", "status", "--help"],
        &["memory", "export", "--help"],
        &["memory", "import", "--help"],
        &["memory", "push-pr", "--help"],
        &["debug", "--help"],
        &["debug", "report", "--help"],
    ];

    for args in help_invocations {
        let out = run_h2t(args);
        assert!(
            out.status.success(),
            "help failed for {:?}: stderr={}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(
            stdout.contains("Usage:") && stdout.contains("EXAMPLES:"),
            "help output for {:?} should include Usage and EXAMPLES:\n{}",
            args,
            stdout
        );
    }
}

#[test]
fn cli_end_to_end_json_workflows_and_exit_codes() {
    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let cfg_str = cfg_dir.to_string_lossy().to_string();

    // 1. Env detect against a fake Hades II install
    let fake_game = tmp.path().join("Hades II");
    fs::create_dir_all(fake_game.join("Ship")).unwrap();
    fs::write(fake_game.join("Ship").join("Hades2.exe"), b"MZ").unwrap();
    let det_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "env",
        "detect",
        "--game-dir",
        &fake_game.to_string_lossy(),
    ]);
    assert_eq!(det_out.status.code(), Some(0));
    let det_json: serde_json::Value = serde_json::from_slice(&det_out.stdout).unwrap();
    assert_eq!(det_json["found"], true);

    // 2. Config set + show
    let set_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "config",
        "set",
        "player.name",
        "ZagreusFriend",
    ]);
    assert_eq!(set_out.status.code(), Some(0));
    let show_out = run_h2t(&["--config-dir", &cfg_str, "--json", "config", "show"]);
    assert_eq!(show_out.status.code(), Some(0));
    let show_json: serde_json::Value = serde_json::from_slice(&show_out.stdout).unwrap();
    assert_eq!(show_json["playerName"], "ZagreusFriend");

    // 3. Room host (default AI low-VRAM muted vs streamer high-graphics + audio)
    let host_default = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "room",
        "host",
        "--mode",
        "steam",
        "--with-client",
        "--with-ai",
        "--lobby-id",
        "109775241000000001",
        "--dry-run",
    ]);
    assert_eq!(host_default.status.code(), Some(0));
    let host_json: serde_json::Value = serde_json::from_slice(&host_default.stdout).unwrap();
    assert_eq!(host_json["processes"].as_array().unwrap().len(), 3);
    assert_eq!(host_json["aiHighGraphics"], false);
    assert_eq!(host_json["aiAudio"], false);
    assert!(host_json["processes"][2]["commandLinePreview"]
        .as_str()
        .unwrap()
        .contains("/DisableAudio=true"));

    let host_streamer = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "room",
        "host",
        "--mode",
        "lan",
        "--with-ai",
        "--ai-high-graphics",
        "--ai-audio",
        "--dry-run",
    ]);
    assert_eq!(host_streamer.status.code(), Some(0));
    let streamer_json: serde_json::Value = serde_json::from_slice(&host_streamer.stdout).unwrap();
    assert_eq!(streamer_json["aiHighGraphics"], true);
    assert_eq!(streamer_json["aiAudio"], true);
    assert!(streamer_json["processes"][1]["commandLinePreview"]
        .as_str()
        .unwrap()
        .contains("/DisableAudio=false"));

    // 4. Room parse-uri & join
    let parse_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "room",
        "parse-uri",
        "steam://joinlobby/1145350/109775241000000001/76561198000000001",
    ]);
    assert_eq!(parse_out.status.code(), Some(0));
    let parsed_json: serde_json::Value = serde_json::from_slice(&parse_out.stdout).unwrap();
    assert_eq!(parsed_json["mode"], "steam");
    assert_eq!(parsed_json["lobbyId"], "109775241000000001");

    // 5. Agent presets list & show & export & import & launch-plan
    let presets_out = run_h2t(&["--config-dir", &cfg_str, "--json", "agent", "presets", "list"]);
    assert_eq!(presets_out.status.code(), Some(0));
    let presets_json: serde_json::Value = serde_json::from_slice(&presets_out.stdout).unwrap();
    assert_eq!(presets_json.as_array().unwrap().len(), 3);

    let export_path = tmp.path().join("rookie.md");
    let exp_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "agent",
        "presets",
        "export",
        "rookie",
        "--out",
        &export_path.to_string_lossy(),
        "--format",
        "md",
    ]);
    assert_eq!(exp_out.status.code(), Some(0));

    let imp_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "agent",
        "presets",
        "import",
        &export_path.to_string_lossy(),
        "--id",
        "my-custom-rookie",
    ]);
    assert_eq!(imp_out.status.code(), Some(0));

    let lp_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "agent",
        "launch-plan",
        "--preset",
        "my-custom-rookie",
    ]);
    assert_eq!(lp_out.status.code(), Some(0));

    // 5b. Agent runtime check + consent-gated install (exit 5 without --yes, exit 0 with --yes --dry-run)
    let rt_check = run_h2t(&["--config-dir", &cfg_str, "--json", "agent", "runtime", "check"]);
    assert_eq!(rt_check.status.code(), Some(0));
    let rt_json: serde_json::Value = serde_json::from_slice(&rt_check.stdout).unwrap();
    assert_eq!(rt_json["recommendedRuntime"], "antigravity");

    let rt_no_yes = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "agent",
        "runtime",
        "install",
        "--runtime",
        "antigravity",
    ]);
    assert_eq!(rt_no_yes.status.code(), Some(5));
    let rt_no_yes_json: serde_json::Value = serde_json::from_slice(&rt_no_yes.stdout).unwrap();
    assert_eq!(rt_no_yes_json["status"], "awaiting_confirmation");
    assert_eq!(rt_no_yes_json["downloaded"], false);

    let rt_dry_yes = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "agent",
        "runtime",
        "install",
        "--runtime",
        "antigravity",
        "--yes",
        "--dry-run",
    ]);
    assert_eq!(rt_dry_yes.status.code(), Some(0));
    let rt_dry_json: serde_json::Value = serde_json::from_slice(&rt_dry_yes.stdout).unwrap();
    assert_eq!(rt_dry_json["status"], "planned");
    assert_eq!(rt_dry_json["confirmed"], true);

    // 6. Appearance list & set
    let app_list = run_h2t(&["--config-dir", &cfg_str, "--json", "appearance", "list"]);
    assert_eq!(app_list.status.code(), Some(0));
    let app_json: serde_json::Value = serde_json::from_slice(&app_list.stdout).unwrap();
    assert_eq!(app_json["catalog"]["costumes"].as_array().unwrap().len(), 9);

    let app_set = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "appearance",
        "set",
        "--costume",
        "arachne_e",
        "--tint",
        "orange",
        "--seat-ring",
        "false",
    ]);
    assert_eq!(app_set.status.code(), Some(0));

    // 7. Voice list, validate, zip-slip refusal (exit 4), fetch dry-run, equip
    let voice_list = run_h2t(&["--config-dir", &cfg_str, "--json", "voice", "list"]);
    assert_eq!(voice_list.status.code(), Some(0));
    let voice_json: serde_json::Value = serde_json::from_slice(&voice_list.stdout).unwrap();
    assert_eq!(voice_json["packs"].as_array().unwrap().len(), 4);

    // Bad voice json -> exit 3
    let bad_voice_path = tmp.path().join("bad.voice.json");
    fs::write(&bad_voice_path, r#"{"schemaVersion":"wrong"}"#).unwrap();
    let bad_val = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "voice",
        "validate",
        &bad_voice_path.to_string_lossy(),
    ]);
    assert_eq!(bad_val.status.code(), Some(3));

    // Zip-Slip archive -> exit 4
    let slip_zip_path = tmp.path().join("slip.zip");
    {
        let mut buf = Cursor::new(Vec::new());
        let mut zw = zip::ZipWriter::new(&mut buf);
        zw.start_file("../evil.voice.json", SimpleFileOptions::default())
            .unwrap();
        zw.write_all(b"{}").unwrap();
        zw.finish().unwrap();
        fs::write(&slip_zip_path, buf.into_inner()).unwrap();
    }
    let slip_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "voice",
        "import",
        &slip_zip_path.to_string_lossy(),
        "--dry-run",
    ]);
    assert_eq!(slip_out.status.code(), Some(4));

    let equip_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "voice",
        "equip",
        "starlight_catgirl",
        "--playback-mode",
        "everyone",
    ]);
    assert_eq!(equip_out.status.code(), Some(0));

    // 8. Memory & Debug dry-run bridges
    let mem_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "memory",
        "status",
        "--dry-run",
    ]);
    assert_eq!(mem_out.status.code(), Some(0));

    let dbg_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "debug",
        "report",
        "--profile",
        "player",
        "--report",
        "Desync after boss phase 2",
        "--dry-run",
    ]);
    assert_eq!(dbg_out.status.code(), Some(0));
    let dbg_json: serde_json::Value = serde_json::from_slice(&dbg_out.stdout).unwrap();
    assert_eq!(dbg_json["tool"], "debug_agent");
    assert_eq!(dbg_json["dryRun"], true);

    // 9. Saved Games config-dir refusal -> exit 4
    let saved_games_dir = tmp.path().join("Saved Games").join("Hades II");
    let guard_out = run_h2t(&[
        "--config-dir",
        &saved_games_dir.to_string_lossy(),
        "--json",
        "config",
        "show",
    ]);
    assert_eq!(guard_out.status.code(), Some(4));

    // 10. Self-update check & consent-gated apply via deterministic local feed file
    let upd_help = run_h2t(&["update", "--help"]);
    assert_eq!(upd_help.status.code(), Some(0));

    let feed_path = tmp.path().join("releases-feed.json");
    let feed_json = r#"[
      {
        "tag_name": "v0.2.0",
        "name": "Hades2Together v0.2.0",
        "draft": false,
        "prerelease": false,
        "html_url": "https://github.com/MuGdxy/Hades2Together/releases/tag/v0.2.0",
        "published_at": "2026-12-10T00:00:00Z",
        "body": "Test release notes",
        "assets": [
          {
            "name": "Hades2Together-Launcher-v0.2.0-win64.zip",
            "state": "uploaded",
            "size": 1024,
            "browser_download_url": "https://github.com/MuGdxy/Hades2Together/releases/download/v0.2.0/Hades2Together-Launcher-v0.2.0-win64.zip"
          }
        ]
      }
    ]"#;
    fs::write(&feed_path, feed_json).unwrap();
    let feed_str = feed_path.to_string_lossy().to_string();

    let upd_check = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "check",
        "--current-version",
        "0.1.0",
        "--feed-file",
        &feed_str,
    ]);
    assert_eq!(upd_check.status.code(), Some(0));
    let upd_check_json: serde_json::Value = serde_json::from_slice(&upd_check.stdout).unwrap();
    assert_eq!(upd_check_json["updateAvailable"], true);
    assert_eq!(upd_check_json["latestVersion"], "0.2.0");

    // Missing --yes -> exit 5
    let upd_no_yes = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "apply",
        "--current-version",
        "0.1.0",
        "--feed-file",
        &feed_str,
    ]);
    assert_eq!(upd_no_yes.status.code(), Some(5));
    let upd_no_yes_json: serde_json::Value = serde_json::from_slice(&upd_no_yes.stdout).unwrap();
    assert_eq!(upd_no_yes_json["status"], "awaiting_confirmation");

    // With --yes --dry-run -> exit 0 (planned)
    let upd_plan = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "apply",
        "--yes",
        "--dry-run",
        "--current-version",
        "0.1.0",
        "--feed-file",
        &feed_str,
    ]);
    assert_eq!(upd_plan.status.code(), Some(0));
    let upd_plan_json: serde_json::Value = serde_json::from_slice(&upd_plan.stdout).unwrap();
    assert_eq!(upd_plan_json["status"], "planned");
    assert_eq!(upd_plan_json["confirmed"], true);

    // Saved Games staging dir -> exit 4
    let upd_sg = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "apply",
        "--yes",
        "--dry-run",
        "--staging-dir",
        &saved_games_dir.to_string_lossy(),
        "--feed-file",
        &feed_str,
    ]);
    assert_eq!(upd_sg.status.code(), Some(4));

    // Config toggle update.auto_check
    let upd_cfg = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "config",
        "set",
        "update.auto_check",
        "false",
    ]);
    assert_eq!(upd_cfg.status.code(), Some(0));
}
