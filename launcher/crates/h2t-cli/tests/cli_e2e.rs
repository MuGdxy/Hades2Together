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
        &["room", "readiness", "--help"],
        &["room", "host", "--help"],
        &["room", "join", "--help"],
        &["room", "invite", "--help"],
        &["room", "parse-uri", "--help"],
        &["save", "--help"],
        &["save", "list", "--help"],
        &["save", "create", "--help"],
        &["save", "show", "--help"],
        &["save", "rename", "--help"],
        &["save", "clone", "--help"],
        &["save", "export", "--help"],
        &["save", "import", "--help"],
        &["save", "delete", "--help"],
        &["save", "status", "--help"],
        &["save", "now", "--help"],
        &["save", "digests", "--help"],
        &["logs", "--help"],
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
        &["update", "--help"],
        &["update", "check", "--help"],
        &["update", "list", "--help"],
        &["update", "apply", "--help"],
        &["update", "rollback", "--help"],
        &["update", "pin", "--help"],
        &["update", "unpin", "--help"],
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

    // 5c. Room saves CLI create -> list -> room host --save-id -> delete
    let save_create_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "create",
        "CLI Co-op Save",
    ]);
    assert_eq!(save_create_out.status.code(), Some(0));
    let created_save: serde_json::Value = serde_json::from_slice(&save_create_out.stdout).unwrap();
    let created_id = created_save["id"].as_str().unwrap().to_string();
    assert_eq!(created_save["name"], "CLI Co-op Save");

    let save_list_out = run_h2t(&["--config-dir", &cfg_str, "--json", "save", "list"]);
    assert_eq!(save_list_out.status.code(), Some(0));
    let listed_saves: serde_json::Value = serde_json::from_slice(&save_list_out.stdout).unwrap();
    assert_eq!(listed_saves.as_array().unwrap().len(), 1);
    assert_eq!(listed_saves[0]["id"], created_id);

    let host_with_save = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "room",
        "host",
        "--mode",
        "lan",
        "--save-id",
        &created_id,
        "--dry-run",
    ]);
    assert_eq!(host_with_save.status.code(), Some(0));
    let host_save_json: serde_json::Value = serde_json::from_slice(&host_with_save.stdout).unwrap();
    assert_eq!(
        host_save_json["processes"][0]["env"]["H2T_SAVE_ID"],
        created_id
    );
    assert!(host_save_json["processes"][0]["env"]["H2T_SAVE_DIR"]
        .as_str()
        .unwrap()
        .contains(&created_id));

    let save_del_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "delete",
        &created_id,
    ]);
    assert_eq!(save_del_out.status.code(), Some(0));

    let logs_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "logs",
        "--tail",
        "5",
    ]);
    assert_eq!(logs_out.status.code(), Some(0));
    let logs_json: serde_json::Value = serde_json::from_slice(&logs_out.stdout).unwrap();
    let logs_arr = logs_json.as_array().unwrap();
    assert_eq!(logs_arr.len(), 2);
    assert_eq!(logs_arr[0]["source"], "cli");
    assert_eq!(logs_arr[0]["action"], "create_room_save");
    assert_eq!(logs_arr[1]["action"], "delete_room_save");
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

#[test]
fn cli_d127_version_list_offline_rollback_switch_and_pin_e2e() {
    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let cfg_str = cfg_dir.to_string_lossy().to_string();
    let versions_dir = tmp.path().join("versions");
    let versions_str = versions_dir.to_string_lossy().to_string();
    let install_dir = tmp.path().join("install");
    let install_str = install_dir.to_string_lossy().to_string();
    let stage_dir = tmp.path().join("updates");
    let stage_str = stage_dir.to_string_lossy().to_string();

    // Seed fake install (v0.1.2) and local cached snapshot (v0.1.1 + v0.1.0)
    fs::create_dir_all(&install_dir).unwrap();
    fs::write(install_dir.join("h2t-launcher.exe"), b"launcher-v012").unwrap();
    fs::create_dir_all(versions_dir.join("v0.1.1")).unwrap();
    fs::write(versions_dir.join("v0.1.1").join("h2t-launcher.exe"), b"launcher-v011").unwrap();
    fs::create_dir_all(versions_dir.join("v0.1.0")).unwrap();
    fs::write(versions_dir.join("v0.1.0").join("h2t-launcher.exe"), b"launcher-v010").unwrap();

    // Seed deterministic local feed with Mod asset
    let feed_path = tmp.path().join("releases-d127.json");
    let feed_json = r#"[
      {
        "tag_name": "v0.2.0",
        "name": "Hades2Together v0.2.0",
        "draft": false,
        "prerelease": false,
        "html_url": "https://github.com/MuGdxy/Hades2Together/releases/tag/v0.2.0",
        "published_at": "2026-12-10T00:00:00Z",
        "body": "v0.2.0 notes",
        "assets": [
          {
            "name": "Hades2Together-Launcher-v0.2.0-win64.zip",
            "state": "uploaded",
            "size": 2048,
            "browser_download_url": "https://github.com/MuGdxy/Hades2Together/releases/download/v0.2.0/Hades2Together-Launcher-v0.2.0-win64.zip"
          },
          {
            "name": "Hades2Together-Mod-v0.2.0.zip",
            "state": "uploaded",
            "size": 1024,
            "browser_download_url": "https://github.com/MuGdxy/Hades2Together/releases/download/v0.2.0/Hades2Together-Mod-v0.2.0.zip"
          },
          {
            "name": "SHA256SUMS.txt",
            "state": "uploaded",
            "size": 128,
            "browser_download_url": "https://github.com/MuGdxy/Hades2Together/releases/download/v0.2.0/SHA256SUMS.txt"
          }
        ]
      },
      {
        "tag_name": "v0.1.2",
        "name": "Hades2Together v0.1.2",
        "draft": false,
        "prerelease": false,
        "html_url": "https://github.com/MuGdxy/Hades2Together/releases/tag/v0.1.2",
        "published_at": "2026-12-04T00:00:00Z",
        "body": "v0.1.2 notes",
        "assets": [
          {
            "name": "Hades2Together-Launcher-v0.1.2-win64.zip",
            "state": "uploaded",
            "size": 1900,
            "browser_download_url": "https://github.com/MuGdxy/Hades2Together/releases/download/v0.1.2/Hades2Together-Launcher-v0.1.2-win64.zip"
          }
        ]
      }
    ]"#;
    fs::write(&feed_path, feed_json).unwrap();
    let feed_str = feed_path.to_string_lossy().to_string();
    let missing_feed = tmp.path().join("does-not-exist.json");
    let missing_feed_str = missing_feed.to_string_lossy().to_string();

    // 1. config set update.max_cached_versions valid + out-of-range
    let max_ok = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "config",
        "set",
        "update.max_cached_versions",
        "8",
    ]);
    assert_eq!(max_ok.status.code(), Some(0));
    let max_bad = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "config",
        "set",
        "update.max_cached_versions",
        "99",
    ]);
    assert_eq!(max_bad.status.code(), Some(3));

    // 2. pin + check reports suppressedByPin + modAsset + cachedVersions; then unpin
    let pin_out = run_h2t(&["--config-dir", &cfg_str, "--json", "update", "pin", "v0.1.2"]);
    assert_eq!(pin_out.status.code(), Some(0));
    let pin_json: serde_json::Value = serde_json::from_slice(&pin_out.stdout).unwrap();
    assert_eq!(pin_json["pinnedVersion"], "0.1.2");

    let chk_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "check",
        "--current-version",
        "0.1.2",
        "--versions-dir",
        &versions_str,
        "--feed-file",
        &feed_str,
    ]);
    assert_eq!(chk_out.status.code(), Some(0));
    let chk_json: serde_json::Value = serde_json::from_slice(&chk_out.stdout).unwrap();
    assert_eq!(chk_json["updateAvailable"], true);
    assert_eq!(chk_json["suppressedByPin"], true);
    assert_eq!(chk_json["pinnedVersion"], "0.1.2");
    assert_eq!(chk_json["modAsset"]["name"], "Hades2Together-Mod-v0.2.0.zip");
    assert_eq!(chk_json["cachedVersions"].as_array().unwrap().len(), 2);

    let unpin_out = run_h2t(&["--config-dir", &cfg_str, "--json", "update", "unpin"]);
    assert_eq!(unpin_out.status.code(), Some(0));
    let unpin_json: serde_json::Value = serde_json::from_slice(&unpin_out.stdout).unwrap();
    assert!(unpin_json["pinnedVersion"].is_null());

    // 3. update list merges remote + local snapshots
    let list_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "list",
        "--current-version",
        "0.1.2",
        "--versions-dir",
        &versions_str,
        "--feed-file",
        &feed_str,
    ]);
    assert_eq!(list_out.status.code(), Some(0));
    let list_json: serde_json::Value = serde_json::from_slice(&list_out.stdout).unwrap();
    assert_eq!(list_json["offlineFallback"], false);
    let entries = list_json["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 4);
    assert_eq!(entries[0]["version"], "0.2.0");
    assert_eq!(entries[0]["isLatest"], true);
    assert_eq!(entries[1]["version"], "0.1.2");
    assert_eq!(entries[1]["isCurrent"], true);
    assert_eq!(entries[2]["version"], "0.1.1");
    assert_eq!(entries[2]["cachedLocally"], true);

    // 4. update list offline fallback when feed fails but local cache has snapshots
    let offline_list = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "list",
        "--current-version",
        "0.1.2",
        "--versions-dir",
        &versions_str,
        "--feed-file",
        &missing_feed_str,
    ]);
    assert_eq!(offline_list.status.code(), Some(0));
    let offline_json: serde_json::Value = serde_json::from_slice(&offline_list.stdout).unwrap();
    assert_eq!(offline_json["offlineFallback"], true);
    assert_eq!(offline_json["entries"].as_array().unwrap().len(), 2);

    // 5. rollback without --yes -> exit 5 (awaiting_confirmation)
    let rb_no_yes = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "rollback",
        "--current-version",
        "0.1.2",
        "--versions-dir",
        &versions_str,
        "--feed-file",
        &missing_feed_str,
    ]);
    assert_eq!(rb_no_yes.status.code(), Some(5));
    let rb_no_yes_json: serde_json::Value = serde_json::from_slice(&rb_no_yes.stdout).unwrap();
    assert_eq!(rb_no_yes_json["status"], "awaiting_confirmation");
    assert_eq!(rb_no_yes_json["source"], "local_cache");

    // 6. rollback --yes --dry-run -> planned, does NOT pin config
    let rb_dry = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "rollback",
        "--yes",
        "--dry-run",
        "--current-version",
        "0.1.2",
        "--versions-dir",
        &versions_str,
        "--staging-dir",
        &stage_str,
        "--install-dir",
        &install_str,
        "--feed-file",
        &missing_feed_str,
    ]);
    assert_eq!(rb_dry.status.code(), Some(0));
    let rb_dry_json: serde_json::Value = serde_json::from_slice(&rb_dry.stdout).unwrap();
    assert_eq!(rb_dry_json["status"], "planned");
    let cfg_after_dry = run_h2t(&["--config-dir", &cfg_str, "--json", "config", "show"]);
    let cfg_after_dry_json: serde_json::Value = serde_json::from_slice(&cfg_after_dry.stdout).unwrap();
    assert!(cfg_after_dry_json["update"].get("pinnedVersion").is_none());

    // 7. rollback --yes (offline!) -> stages v0.1.1, backs up v0.1.2, auto-pins v0.1.1
    let rb_real = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "rollback",
        "--yes",
        "--current-version",
        "0.1.2",
        "--versions-dir",
        &versions_str,
        "--staging-dir",
        &stage_str,
        "--install-dir",
        &install_str,
        "--feed-file",
        &missing_feed_str,
    ]);
    assert_eq!(rb_real.status.code(), Some(0));
    let rb_real_json: serde_json::Value = serde_json::from_slice(&rb_real.stdout).unwrap();
    assert_eq!(rb_real_json["status"], "staged");
    assert_eq!(rb_real_json["direction"], "downgrade");
    assert_eq!(rb_real_json["source"], "local_cache");
    assert_eq!(rb_real_json["targetVersion"], "0.1.1");
    assert!(versions_dir.join("v0.1.2").join("manifest.json").is_file());

    let cfg_after_rb = run_h2t(&["--config-dir", &cfg_str, "--json", "config", "show"]);
    let cfg_after_rb_json: serde_json::Value = serde_json::from_slice(&cfg_after_rb.stdout).unwrap();
    assert_eq!(cfg_after_rb_json["update"]["pinnedVersion"], "0.1.1");

    // 8. upgrade back to v0.1.2 from newly backed-up local snapshot -> auto-clears pinnedVersion
    let up_back = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "apply",
        "--version",
        "0.1.2",
        "--yes",
        "--current-version",
        "0.1.1",
        "--versions-dir",
        &versions_str,
        "--staging-dir",
        &stage_str,
        "--install-dir",
        &install_str,
        "--feed-file",
        &missing_feed_str,
    ]);
    assert_eq!(up_back.status.code(), Some(0));
    let up_back_json: serde_json::Value = serde_json::from_slice(&up_back.stdout).unwrap();
    assert_eq!(up_back_json["status"], "staged");
    assert_eq!(up_back_json["direction"], "upgrade");
    assert_eq!(up_back_json["source"], "local_cache");

    let cfg_after_up = run_h2t(&["--config-dir", &cfg_str, "--json", "config", "show"]);
    let cfg_after_up_json: serde_json::Value = serde_json::from_slice(&cfg_after_up.stdout).unwrap();
    assert!(cfg_after_up_json["update"].get("pinnedVersion").is_none());

    // 9. rollback with --no-pin does not pin
    let rb_nopin = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "rollback",
        "--yes",
        "--no-pin",
        "--current-version",
        "0.1.2",
        "--versions-dir",
        &versions_str,
        "--staging-dir",
        &stage_str,
        "--install-dir",
        &install_str,
        "--feed-file",
        &missing_feed_str,
    ]);
    assert_eq!(rb_nopin.status.code(), Some(0));
    let cfg_after_nopin = run_h2t(&["--config-dir", &cfg_str, "--json", "config", "show"]);
    let cfg_after_nopin_json: serde_json::Value = serde_json::from_slice(&cfg_after_nopin.stdout).unwrap();
    assert!(cfg_after_nopin_json["update"].get("pinnedVersion").is_none());

    // 10. no_rollback_target -> exit 3; Saved Games versions-dir -> exit 4
    let empty_vers = tmp.path().join("empty_v");
    let no_rb = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "rollback",
        "--current-version",
        "0.1.0",
        "--versions-dir",
        &empty_vers.to_string_lossy(),
        "--feed-file",
        &feed_str,
    ]);
    assert_eq!(no_rb.status.code(), Some(3));
    let no_rb_json: serde_json::Value = serde_json::from_slice(&no_rb.stdout).unwrap();
    assert_eq!(no_rb_json["code"], "no_rollback_target");

    let saved_games_vers = tmp.path().join("Saved Games").join("Hades II").join("versions");
    let sg_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "update",
        "list",
        "--versions-dir",
        &saved_games_vers.to_string_lossy(),
        "--feed-file",
        &feed_str,
    ]);
    assert_eq!(sg_out.status.code(), Some(4));
}

#[test]
fn cli_d129_room_readiness_and_launch_guards_e2e() {
    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let cfg_str = cfg_dir.to_string_lossy().to_string();
    let game_dir = tmp.path().join("Hades II");
    let ship_dir = game_dir.join("Ship");
    let work_dir = tmp.path().join("runtime");

    fs::create_dir_all(&ship_dir).unwrap();
    fs::create_dir_all(game_dir.join("Content")).unwrap();
    fs::write(ship_dir.join("Hades2.exe"), b"MZ").unwrap();

    // 1. Readiness without d3d12.dll & without mod -> ready=false (exit 0 with JSON report)
    let r1 = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--repo-dir",
        &tmp.path().join("empty-repo").to_string_lossy(),
        "--json",
        "room",
        "readiness",
        "--ship-dir",
        &ship_dir.to_string_lossy(),
        "--work-dir",
        &work_dir.to_string_lossy(),
    ]);
    assert_eq!(r1.status.code(), Some(0));
    let r1_json: serde_json::Value = serde_json::from_slice(&r1.stdout).unwrap();
    assert_eq!(r1_json["ready"], false);
    assert_eq!(r1_json["gameExeFound"], true);
    assert_eq!(r1_json["gameContentFound"], true);
    assert_eq!(r1_json["loaderDllFound"], false);

    // 2. Stage d3d12.dll + mod in `<config_dir>/mod-cache/v0.1.2/` -> ready=true
    let mod_dir = cfg_dir
        .join("mod-cache")
        .join("v0.1.2")
        .join("Ship")
        .join("ReturnOfModding")
        .join("plugins")
        .join("MuGdxy-Hades2Together");
    fs::create_dir_all(&mod_dir).unwrap();
    fs::write(cfg_dir.join("mod-cache").join("v0.1.2").join("Ship").join("d3d12.dll"), b"MZ").unwrap();
    fs::write(mod_dir.join("main.lua"), b"-- main\n").unwrap();
    fs::write(mod_dir.join("config.lua"), b"return {}\n").unwrap();

    let r2 = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--repo-dir",
        &tmp.path().join("empty-repo").to_string_lossy(),
        "--json",
        "room",
        "readiness",
        "--ship-dir",
        &ship_dir.to_string_lossy(),
        "--work-dir",
        &work_dir.to_string_lossy(),
    ]);
    assert_eq!(r2.status.code(), Some(0));
    let r2_json: serde_json::Value = serde_json::from_slice(&r2.stdout).unwrap();
    assert_eq!(r2_json["ready"], true);
    assert_eq!(r2_json["loaderDllFound"], true);

    // 3. Conflicting --launch and --dry-run -> exit 3
    let conflict = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "room",
        "host",
        "--mode",
        "lan",
        "--dry-run",
        "--launch",
    ]);
    assert_eq!(conflict.status.code(), Some(3));
    let conflict_json: serde_json::Value = serde_json::from_slice(&conflict.stdout).unwrap();
    assert_eq!(conflict_json["code"], "conflicting_flags");

    // 4. Saved Games work-dir -> exit 4
    let sg_work = tmp.path().join("Saved Games").join("Hades II").join("runtime");
    let sg = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "room",
        "readiness",
        "--ship-dir",
        &ship_dir.to_string_lossy(),
        "--work-dir",
        &sg_work.to_string_lossy(),
    ]);
    assert_eq!(sg.status.code(), Some(4));
}

#[test]
fn cli_d135_room_language_propagation_e2e() {
    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let cfg_str = cfg_dir.to_string_lossy().to_string();

    let set_en = run_h2t(&["--config-dir", &cfg_str, "--json", "config", "set", "language", "en"]);
    assert_eq!(set_en.status.code(), Some(0));

    let host_en = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "room",
        "host",
        "--mode",
        "lan",
        "--with-client",
        "--with-ai",
        "--dry-run",
    ]);
    assert_eq!(host_en.status.code(), Some(0));
    let host_en_json: serde_json::Value = serde_json::from_slice(&host_en.stdout).unwrap();
    for proc_val in host_en_json["processes"].as_array().unwrap() {
        let args = proc_val["args"].as_array().unwrap();
        assert!(args.iter().any(|a| a.as_str() == Some("/lang=en")));
    }

    let join_zh = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "room",
        "join",
        "--mode",
        "lan",
        "--host",
        "127.0.0.1",
        "--lang",
        "zh_cn",
        "--dry-run",
    ]);
    assert_eq!(join_zh.status.code(), Some(0));
    let join_zh_json: serde_json::Value = serde_json::from_slice(&join_zh.stdout).unwrap();
    let join_args = join_zh_json["processes"][0]["args"].as_array().unwrap();
    assert!(join_args.iter().any(|a| a.as_str() == Some("/lang=zh-CN")));
}

#[test]
fn cli_d135_voice_models_status_and_dry_run_download_e2e() {
    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let cfg_str = cfg_dir.to_string_lossy().to_string();

    let st = run_h2t(&["--config-dir", &cfg_str, "--json", "voice", "models", "status"]);
    assert_eq!(st.status.code(), Some(0));
    let st_json: serde_json::Value = serde_json::from_slice(&st.stdout).unwrap();
    assert_eq!(st_json["tts"]["id"], "tts");
    assert_eq!(st_json["asr"]["id"], "asr");

    let asr_plan = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "voice",
        "models",
        "download",
        "asr",
        "--dry-run",
    ]);
    assert_eq!(asr_plan.status.code(), Some(0));
    let asr_json: serde_json::Value = serde_json::from_slice(&asr_plan.stdout).unwrap();
    assert_eq!(asr_json["id"], "asr");
    assert_eq!(asr_json["dryRun"], true);
    assert_eq!(asr_json["files"].as_array().unwrap().len(), 2);

    let tts_plan = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "voice",
        "models",
        "download",
        "tts",
        "--dry-run",
    ]);
    assert_eq!(tts_plan.status.code(), Some(0));
    let tts_json: serde_json::Value = serde_json::from_slice(&tts_plan.stdout).unwrap();
    assert_eq!(tts_json["id"], "tts");
    assert_eq!(tts_json["repoId"], "Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign");

    let bad = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "voice",
        "models",
        "download",
        "unknown-kind",
        "--dry-run",
    ]);
    assert_eq!(bad.status.code(), Some(3));
}

#[test]
fn cli_d137_per_session_logs_list_tail_and_config_e2e() {
    use h2t_core::session_log::{create_session_dir, SessionCreateOptions};

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let cfg_str = cfg_dir.to_string_lossy().to_string();

    // 1. Default maxSessionLogs is 20; config set supports updating & clamping 0 -> 1
    let show_def = run_h2t(&["--config-dir", &cfg_str, "--json", "config", "show"]);
    assert_eq!(show_def.status.code(), Some(0));
    let show_def_json: serde_json::Value = serde_json::from_slice(&show_def.stdout).unwrap();
    assert_eq!(show_def_json["maxSessionLogs"], 20);

    let set_zero = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "config",
        "set",
        "max_session_logs",
        "0",
    ]);
    assert_eq!(set_zero.status.code(), Some(0));
    let set_zero_json: serde_json::Value = serde_json::from_slice(&set_zero.stdout).unwrap();
    assert_eq!(set_zero_json["config"]["maxSessionLogs"], 1);

    let set_20 = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "config",
        "set",
        "max_session_logs",
        "20",
    ]);
    assert_eq!(set_20.status.code(), Some(0));

    // 2. Empty `h2t logs --sessions --json` returns []
    let empty_sessions = run_h2t(&["--config-dir", &cfg_str, "--json", "logs", "--sessions"]);
    assert_eq!(empty_sessions.status.code(), Some(0));
    let empty_json: serde_json::Value = serde_json::from_slice(&empty_sessions.stdout).unwrap();
    assert_eq!(empty_json.as_array().unwrap().len(), 0);

    // 3. Seed two per-session log directories with distinct role logs
    let s1 = create_session_dir(
        &cfg_dir,
        20,
        &SessionCreateOptions {
            mode: "steam",
            roles: &["authority".into(), "client".into()],
            git_commit_override: Some("931d8fe"),
            started_at_ms_override: Some(1_796_565_900_000),
            ..Default::default()
        },
    )
    .unwrap();
    fs::write(s1.log_dir.join("authority.log"), "s1-line-1\ns1-line-2\ns1-line-3\n").unwrap();
    fs::write(s1.log_dir.join("client.log"), "s1-client-ok\n").unwrap();

    let s2 = create_session_dir(
        &cfg_dir,
        20,
        &SessionCreateOptions {
            mode: "lan",
            roles: &["authority".into(), "ai_client".into()],
            git_commit_override: Some("931d8fe"),
            started_at_ms_override: Some(1_796_565_905_000),
            ..Default::default()
        },
    )
    .unwrap();
    fs::write(
        s2.log_dir.join("authority.log"),
        "s2-auth-1\ns2-auth-2\ns2-auth-3\ns2-auth-4\n",
    )
    .unwrap();
    fs::write(s2.log_dir.join("ai_client.log"), "s2-ai-ready\n").unwrap();

    // 4. `h2t logs --sessions --json` lists newest first with commit, timestamp & logFiles
    let list_out = run_h2t(&["--config-dir", &cfg_str, "--json", "logs", "--sessions"]);
    assert_eq!(
        list_out.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&list_out.stderr)
    );
    let list_json: serde_json::Value = serde_json::from_slice(&list_out.stdout).unwrap();
    let arr = list_json.as_array().unwrap();
    assert_eq!(arr.len(), 2);
    assert_eq!(arr[0]["sessionId"], s2.session_id);
    assert_eq!(arr[0]["gitCommit"], "931d8fe");
    assert_eq!(arr[0]["mode"], "lan");
    assert_eq!(
        arr[0]["logFiles"],
        serde_json::json!(["ai_client.log", "authority.log"])
    );
    assert_eq!(arr[1]["sessionId"], s1.session_id);
    assert_eq!(
        arr[1]["logFiles"],
        serde_json::json!(["authority.log", "client.log"])
    );

    // 5. `h2t logs --session latest --role authority --tail 2 --json`
    let latest_tail = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "logs",
        "--session",
        "latest",
        "--role",
        "authority",
        "--tail",
        "2",
    ]);
    assert_eq!(latest_tail.status.code(), Some(0));
    let tail_json: serde_json::Value = serde_json::from_slice(&latest_tail.stdout).unwrap();
    assert_eq!(tail_json["sessionId"], s2.session_id);
    assert_eq!(tail_json["gitCommit"], "931d8fe");
    assert_eq!(tail_json["role"], "authority");
    assert_eq!(tail_json["totalLines"], 4);
    assert_eq!(
        tail_json["lines"],
        serde_json::json!(["s2-auth-3", "s2-auth-4"])
    );

    // 6. Specific older session id remains intact and readable
    let old_tail = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "logs",
        "--session",
        &s1.session_id,
        "--role",
        "client",
    ]);
    assert_eq!(old_tail.status.code(), Some(0));
    let old_json: serde_json::Value = serde_json::from_slice(&old_tail.stdout).unwrap();
    assert_eq!(old_json["sessionId"], s1.session_id);
    assert_eq!(old_json["lines"], serde_json::json!(["s1-client-ok"]));

    // 7. Validation, NotFound, and SecurityRefusal exit codes
    let missing_role = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "logs",
        "--session",
        "latest",
    ]);
    assert_eq!(missing_role.status.code(), Some(3));

    let missing_log = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "logs",
        "--session",
        "latest",
        "--role",
        "nonexistent_role",
    ]);
    assert_eq!(missing_log.status.code(), Some(6));

    let traversal = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "logs",
        "--session",
        "../outside",
        "--role",
        "authority",
    ]);
    assert_eq!(traversal.status.code(), Some(4));

    // 8. Legacy `h2t logs --tail 5 --json` still reads launcher-ring.jsonl cleanly
    let ring_out = run_h2t(&["--config-dir", &cfg_str, "--json", "logs", "--tail", "5"]);
    assert_eq!(ring_out.status.code(), Some(0));
    let ring_json: serde_json::Value = serde_json::from_slice(&ring_out.stdout).unwrap();
    assert!(ring_json.is_array());

    // 9. Pure-offline diagnostic analyzer: `h2t logs --analyze latest --json` and `--path <dir>`
    use h2t_core::session_log::{
        finalize_session_metadata, record_session_process_exit, record_session_process_spawn,
        SessionOutcome, SessionProcessEntry, SESSION_ARTIFACTS_SUBDIR,
    };
    record_session_process_spawn(
        &s2.log_dir,
        SessionProcessEntry {
            role: "authority".into(),
            label: Some("Authority".into()),
            pid: 4242,
            log_file: "authority.log".into(),
            started_at_ms: Some(1_796_565_905_050),
            exited_at_ms: None,
            exit_code: None,
        },
    )
    .unwrap();
    record_session_process_exit(&s2.log_dir, "authority", 4242, Some(1), true).unwrap();
    finalize_session_metadata(
        &s2.log_dir,
        SessionOutcome::ProcessCrashed,
        &["status.txt".into()],
        None,
    )
    .unwrap();
    fs::write(
        s2.log_dir.join("authority.log"),
        "boot ok\nattempt to call a nil value\nstack traceback:\n\tsrc/authority/server.lua:42: in main\nWARN stale_tp_epoch seat=2\nERROR heartbeat-timeout peer=2\n",
    )
    .unwrap();
    let art_dir = s2.log_dir.join(SESSION_ARTIFACTS_SUBDIR);
    fs::create_dir_all(&art_dir).unwrap();
    fs::write(
        art_dir.join("status.txt"),
        "adjudicate accept=50 reject=4 netClosed=1\n",
    )
    .unwrap();

    let analyze_latest = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "logs",
        "--analyze",
        "latest",
    ]);
    assert_eq!(
        analyze_latest.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&analyze_latest.stderr)
    );
    let az: serde_json::Value = serde_json::from_slice(&analyze_latest.stdout).unwrap();
    assert_eq!(az["sessionId"], s2.session_id);
    assert_eq!(az["gitCommit"], "931d8fe");
    assert_eq!(az["outcome"], "process_crashed");
    let findings = az["findings"].as_array().unwrap();
    let fps: Vec<&str> = findings
        .iter()
        .filter_map(|f| f["fingerprint"].as_str())
        .collect();
    for expected in [
        "nonzero_exit",
        "process_crash",
        "lua_attempt_error",
        "lua_stack_traceback",
        "stale_tp_epoch",
        "heartbeat_timeout",
        "adjudicate_stat",
        "net_closed",
    ] {
        assert!(
            fps.contains(&expected),
            "CLI --analyze latest missing {expected:?} in {fps:?}"
        );
    }

    // 10. Exported standalone folder analyzed via `--analyze --path <dir> --json` (no config_dir lookup)
    let analyze_path = run_h2t(&[
        "--config-dir",
        &tmp.path().join("unrelated_empty_cfg").to_string_lossy(),
        "--json",
        "logs",
        "--analyze",
        "--path",
        &s2.log_dir.to_string_lossy(),
    ]);
    assert_eq!(analyze_path.status.code(), Some(0));
    let az_path: serde_json::Value = serde_json::from_slice(&analyze_path.stdout).unwrap();
    assert_eq!(az_path["sessionId"], s2.session_id);
    assert_eq!(az_path["findings"].as_array().unwrap().len(), findings.len());

    // 11. Saved Games refusal on --path returns exit code 4
    let sg_path = tmp.path().join("Saved Games").join("Hades II").join("bad");
    let az_sg = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "logs",
        "--analyze",
        "--path",
        &sg_path.to_string_lossy(),
    ]);
    assert_eq!(az_sg.status.code(), Some(4));
}

#[test]
fn cli_save_full_lifecycle_and_live_auth_web_e2e() {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let cfg_str = cfg_dir.to_string_lossy().to_string();

    // 1. Create save and seed h2tsave.cur / h2tsave.prev
    let create_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "create",
        "Underworld Run 1",
    ]);
    assert_eq!(create_out.status.code(), Some(0));
    let created: serde_json::Value = serde_json::from_slice(&create_out.stdout).unwrap();
    let orig_id = created["id"].as_str().unwrap().to_string();
    let orig_dir = std::path::PathBuf::from(created["dir"].as_str().unwrap());

    fs::write(
        orig_dir.join("h2tsave.cur"),
        "h2t-graph 2\n1\n1 s:kind s:h2tsave\n1 s:version n:1\n1 s:seq n:12\n1 s:map s:F_Combat04\n1 s:savedAt n:1800001000\n1 s:digests t:2\n2\n2 s:world s:abcdef123456\n",
    )
    .unwrap();
    fs::write(
        orig_dir.join("h2tsave.prev"),
        "h2t-graph 2\n1\n1 s:kind s:h2tsave\n1 s:version n:1\n1 s:seq n:11\n1 s:map s:F_Combat03\n1 s:savedAt n:1800000500\n1 s:digests t:2\n2\n2 s:world s:998877665544\n",
    )
    .unwrap();

    // 2. Show rich details
    let show_out = run_h2t(&["--config-dir", &cfg_str, "--json", "save", "show", &orig_id]);
    assert_eq!(show_out.status.code(), Some(0));
    let show_json: serde_json::Value = serde_json::from_slice(&show_out.stdout).unwrap();
    assert_eq!(show_json["id"], orig_id);
    assert_eq!(show_json["bootMap"], "F_Combat04");
    assert_eq!(show_json["cur"]["seq"], 12);
    assert_eq!(show_json["cur"]["worldDigest"], "abcdef123456");
    assert_eq!(show_json["prev"]["seq"], 11);
    assert_eq!(show_json["prev"]["worldDigest"], "998877665544");

    // 3. Rename
    let rename_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "rename",
        &orig_id,
        "Renamed Underworld",
    ]);
    assert_eq!(rename_out.status.code(), Some(0));
    let rename_json: serde_json::Value = serde_json::from_slice(&rename_out.stdout).unwrap();
    assert_eq!(rename_json["name"], "Renamed Underworld");

    // 4. Clone
    let clone_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "clone",
        &orig_id,
        "Cloned Before Boss",
    ]);
    assert_eq!(clone_out.status.code(), Some(0));
    let clone_json: serde_json::Value = serde_json::from_slice(&clone_out.stdout).unwrap();
    let cloned_id = clone_json["id"].as_str().unwrap().to_string();
    assert_ne!(cloned_id, orig_id);
    assert_eq!(clone_json["name"], "Cloned Before Boss");
    assert_eq!(clone_json["hasH2tSave"], true);

    // 5. Export -> Import
    let zip_path = tmp.path().join("exports").join("save-backup.zip");
    let zip_str = zip_path.to_string_lossy().to_string();
    let export_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "export",
        &cloned_id,
        &zip_str,
    ]);
    assert_eq!(export_out.status.code(), Some(0));
    let export_json: serde_json::Value = serde_json::from_slice(&export_out.stdout).unwrap();
    assert_eq!(export_json["ok"], true);
    assert_eq!(export_json["saveId"], cloned_id);
    assert_eq!(
        export_json["files"],
        serde_json::json!(["save.json", "h2tsave.cur", "h2tsave.prev"])
    );
    assert!(zip_path.is_file());

    let import_out = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "import",
        &zip_str,
        "--name",
        "E2E Imported World",
    ]);
    assert_eq!(import_out.status.code(), Some(0));
    let import_json: serde_json::Value = serde_json::from_slice(&import_out.stdout).unwrap();
    let imported_id = import_json["id"].as_str().unwrap().to_string();
    assert_ne!(imported_id, cloned_id);
    assert_eq!(import_json["name"], "E2E Imported World");
    assert_eq!(import_json["hasH2tSave"], true);
    assert_eq!(import_json["lastMap"], "F_Combat04");

    // 6. List (both JSON and human-readable with boot_map) & Delete
    let list_json_out = run_h2t(&["--config-dir", &cfg_str, "--json", "save", "list"]);
    assert_eq!(list_json_out.status.code(), Some(0));
    let listed: serde_json::Value = serde_json::from_slice(&list_json_out.stdout).unwrap();
    assert_eq!(listed.as_array().unwrap().len(), 3);

    let list_human_out = run_h2t(&["--config-dir", &cfg_str, "save", "list"]);
    assert_eq!(list_human_out.status.code(), Some(0));
    let list_human_text = String::from_utf8_lossy(&list_human_out.stdout);
    assert!(list_human_text.contains("boot_map=F_Combat04"));

    let del_out = run_h2t(&["--config-dir", &cfg_str, "--json", "save", "delete", &cloned_id]);
    assert_eq!(del_out.status.code(), Some(0));

    // 7. D040 Saved Games refusal on export & import
    let sg_zip = tmp.path().join("Saved Games").join("Hades II").join("bad.zip");
    let sg_zip_str = sg_zip.to_string_lossy().to_string();
    let sg_export = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "export",
        &orig_id,
        &sg_zip_str,
    ]);
    assert_eq!(sg_export.status.code(), Some(4));

    let sg_import = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "import",
        &sg_zip_str,
    ]);
    assert_eq!(sg_import.status.code(), Some(4));

    // 8. Live authority authWeb status / now / digests against mock TCP HTTP server
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let port_str = addr.port().to_string();

    let srv = thread::spawn(move || {
        for _ in 0..3 {
            let Ok((mut stream, _)) = listener.accept() else {
                break;
            };
            let mut raw = Vec::new();
            let mut buf = [0u8; 4096];
            let mut header_end = None;
            let mut content_len = 0usize;
            loop {
                let n = stream.read(&mut buf).unwrap_or(0);
                if n == 0 {
                    break;
                }
                raw.extend_from_slice(&buf[..n]);
                if header_end.is_none() {
                    if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        header_end = Some(pos + 4);
                        let hdr = String::from_utf8_lossy(&raw[..pos]);
                        for line in hdr.lines().skip(1) {
                            if let Some((k, v)) = line.split_once(':') {
                                if k.trim().eq_ignore_ascii_case("content-length") {
                                    content_len = v.trim().parse::<usize>().unwrap_or(0);
                                }
                            }
                        }
                    }
                }
                if let Some(hend) = header_end {
                    if raw.len() >= hend + content_len {
                        break;
                    }
                }
            }
            let hend = header_end.unwrap_or(raw.len());
            let hdr_text = String::from_utf8_lossy(&raw[..hend]).to_string();
            let req_line = hdr_text.lines().next().unwrap_or("").to_string();
            let body_text = String::from_utf8_lossy(
                &raw[hend..(hend + content_len).min(raw.len())],
            )
            .to_string();

            let (status_line, resp_body) = if req_line.starts_with("GET /api/status ") {
                (
                    "HTTP/1.1 200 OK",
                    serde_json::json!({
                        "onlineCount": 2,
                        "room": { "name": "F_Combat04", "id": "room-9" },
                        "h2tSave": {
                            "dir": "C:\\h2t\\saves\\save-1",
                            "saves": 8,
                            "lastMap": "F_Combat04",
                            "players": ["Alice", "Host"],
                            "last": { "seq": 8, "bytes": 4096, "map": "F_Combat04", "world": "aabbccdd", "players": 2 },
                            "line": "h2tSave saves=8 seq=8"
                        }
                    })
                    .to_string(),
                )
            } else if req_line.starts_with("POST /api/cmd ") {
                let req_json: serde_json::Value = serde_json::from_str(&body_text).unwrap();
                let cmd = req_json["cmd"].as_str().unwrap();
                if cmd == "h2tsave now F_Boss02" {
                    (
                        "HTTP/1.1 200 OK",
                        serde_json::json!({
                            "ok": true,
                            "lines": ["OK h2tsave now seq=9"],
                            "status": {
                                "h2tSave": {
                                    "last": { "seq": 9, "bytes": 4321, "map": "F_Boss02", "world": "1234abcd", "players": 2 },
                                    "line": "h2tSave saves=9 seq=9"
                                }
                            }
                        })
                        .to_string(),
                    )
                } else if cmd == "h2tsave digests" {
                    (
                        "HTTP/1.1 200 OK",
                        serde_json::json!({
                            "ok": true,
                            "lines": [
                                "OK h2tsave digests",
                                "  world=1234abcd",
                                "  player Alice=dead1111",
                                "  player Host=beef2222"
                            ]
                        })
                        .to_string(),
                    )
                } else {
                    ("HTTP/1.1 400 Bad Request", r#"{"ok":false}"#.to_string())
                }
            } else {
                ("HTTP/1.1 404 Not Found", r#"{"ok":false}"#.to_string())
            };

            let resp = format!(
                "{status_line}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                resp_body.len(),
                resp_body
            );
            let _ = stream.write_all(resp.as_bytes());
            let _ = stream.flush();
        }
    });

    let live_status = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "status",
        "--web-port",
        &port_str,
    ]);
    assert_eq!(live_status.status.code(), Some(0));
    let st_json: serde_json::Value = serde_json::from_slice(&live_status.stdout).unwrap();
    assert_eq!(st_json["ok"], true);
    assert_eq!(st_json["webUrl"], base_url);
    assert_eq!(st_json["saves"], 8);
    assert_eq!(st_json["roomName"], "F_Combat04");
    assert_eq!(st_json["onlineCount"], 2);

    let live_now = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "now",
        "--map",
        "F_Boss02",
        "--web-url",
        &base_url,
    ]);
    assert_eq!(live_now.status.code(), Some(0));
    let now_json: serde_json::Value = serde_json::from_slice(&live_now.stdout).unwrap();
    assert_eq!(now_json["ok"], true);
    assert_eq!(now_json["seq"], 9);
    assert_eq!(now_json["map"], "F_Boss02");
    assert_eq!(now_json["world"], "1234abcd");

    let live_digests = run_h2t(&[
        "--config-dir",
        &cfg_str,
        "--json",
        "save",
        "digests",
        "--web-url",
        &base_url,
    ]);
    assert_eq!(live_digests.status.code(), Some(0));
    let dig_json: serde_json::Value = serde_json::from_slice(&live_digests.stdout).unwrap();
    assert_eq!(dig_json["ok"], true);
    assert_eq!(dig_json["world"], "1234abcd");
    assert_eq!(dig_json["players"]["Alice"], "dead1111");
    assert_eq!(dig_json["players"]["Host"], "beef2222");

    srv.join().unwrap();
}
