use std::collections::BTreeMap;
use std::fs;
use std::io::{Cursor, Write};
use std::path::PathBuf;

use tempfile::tempdir;
use zip::write::SimpleFileOptions;

use h2t_core::agent::{
    builtin_presets, export_preset, find_preset, import_custom_preset_to_dir,
    load_custom_prompt_file, ExportFormat,
};
use h2t_core::appearance::{
    costume_catalog, parse_color, resolve_seat_appearance, tint_catalog, AppearanceConfig,
    SeatAppearanceOverride,
};
use h2t_core::bridge::{
    debug_report, memory_export, memory_import, memory_manager_api_plan, memory_push_pr,
    memory_status, DebugReportOptions,
};
use h2t_core::config::{
    ensure_not_saved_games, load_config, save_config, set_config_key, LauncherConfig,
};
use h2t_core::env::{detect_game_installation, parse_library_folders_vdf};
use h2t_core::error::ExitCode;
use h2t_core::room::{
    build_agent_launch_plan, build_invite_bundle, build_steam_join_uri, parse_join_uri, plan_host,
    plan_join, ConnectionMode, HostOptions, JoinOptions,
};
use h2t_core::runtime::{
    check_runtimes, install_runtime, DownloadOutcome, RuntimeDownloader, RuntimeInstallOptions,
    ANTIGRAVITY_OFFICIAL_DOWNLOAD_URL,
};
use h2t_core::voice::{
    builtin_voice_packs, compute_voice_hash, fetch_voice_pack, import_voice_zip_bytes,
    normalize_github_url, parse_and_validate_pack_bytes, PlaybackMode, VoiceFallback,
};

#[test]
fn config_round_trip_and_saved_games_guard() {
    let dir = tempdir().unwrap();
    let mut cfg = LauncherConfig::default();
    set_config_key(&mut cfg, "player.name", "MelinoeTester").unwrap();
    set_config_key(&mut cfg, "room.mode", "cloud").unwrap();
    set_config_key(&mut cfg, "room.port", "28880").unwrap();
    set_config_key(&mut cfg, "appearance.costume", "arachne_c").unwrap();
    set_config_key(&mut cfg, "appearance.tint", "#FFCD34").unwrap();
    set_config_key(&mut cfg, "appearance.seat_ring", "false").unwrap();
    set_config_key(&mut cfg, "voice.pack", "starlight_catgirl").unwrap();
    set_config_key(&mut cfg, "voice.playback_mode", "everyone").unwrap();
    set_config_key(&mut cfg, "agent.ai_high_graphics", "true").unwrap();
    set_config_key(&mut cfg, "agent.ai_audio", "true").unwrap();
    set_config_key(&mut cfg, "debug.profile", "developer").unwrap();

    save_config(dir.path(), &cfg).unwrap();
    let loaded = load_config(dir.path()).unwrap();
    assert_eq!(loaded, cfg);

    // Retail Saved Games\Hades II must ALWAYS be refused with SecurityRefusal (exit 4)
    let forbidden = PathBuf::from(r"C:\Users\Player\Saved Games\Hades II\Profile1");
    let err = ensure_not_saved_games(&forbidden).unwrap_err();
    assert_eq!(err.exit_code(), ExitCode::SecurityRefusal);

    let err_key = set_config_key(&mut cfg, "memory.dir", r"C:\Users\X\Saved Games\Hades II").unwrap_err();
    assert_eq!(err_key.exit_code(), ExitCode::SecurityRefusal);
}

#[test]
fn vdf_parser_and_game_directory_detection() {
    let vdf = r#"
    "libraryfolders"
    {
        "0"
        {
            "path"      "C:\\Program Files (x86)\\Steam"
            "label"     ""
        }
        "1"
        {
            "path"      "D:\\SteamLibrary"
        }
        "2"             "/home/deck/.local/share/Steam"
    }
    "#;
    let libs = parse_library_folders_vdf(vdf);
    assert_eq!(libs.len(), 3);
    assert_eq!(libs[0], PathBuf::from(r"C:\Program Files (x86)\Steam"));
    assert_eq!(libs[1], PathBuf::from(r"D:\SteamLibrary"));
    assert_eq!(libs[2], PathBuf::from("/home/deck/.local/share/Steam"));

    let fake = tempdir().unwrap();
    let ship = fake.path().join("Ship");
    fs::create_dir_all(
        ship.join("ReturnOfModding")
            .join("plugins")
            .join("MuGdxy-Hades2Together"),
    )
    .unwrap();
    fs::write(ship.join("Hades2.exe"), b"MZ").unwrap();
    fs::write(ship.join("steam_api64.dll"), b"MZ").unwrap();
    fs::write(ship.join("d3d12.dll"), b"MZ").unwrap();

    let det = detect_game_installation(Some(fake.path()), None).unwrap();
    assert!(det.found);
    assert_eq!(det.source, "cli-override");
    assert!(det.has_steam_api);
    assert!(det.has_mod_loader);
    assert!(det.has_h2t_plugin);
    assert_eq!(det.steam_app_id, 1145350);
}

#[test]
fn steam_and_h2t_uri_generation_and_parsing() {
    let steam_uri =
        build_steam_join_uri("109775241000000001", Some("76561198000000001")).unwrap();
    assert_eq!(
        steam_uri,
        "steam://joinlobby/1145350/109775241000000001/76561198000000001"
    );

    let parsed_steam = parse_join_uri(&steam_uri).unwrap();
    assert_eq!(parsed_steam.mode, ConnectionMode::Steam);
    assert_eq!(parsed_steam.steam_app_id, Some(1145350));
    assert_eq!(parsed_steam.lobby_id.as_deref(), Some("109775241000000001"));
    assert_eq!(
        parsed_steam.host_steam_id.as_deref(),
        Some("76561198000000001")
    );
    assert_eq!(
        parsed_steam.connect_args,
        vec!["+connect_lobby", "109775241000000001"]
    );

    // Reject wrong Steam AppID
    let wrong_app = parse_join_uri("steam://joinlobby/570/109775241000000001").unwrap_err();
    assert_eq!(wrong_app.exit_code(), ExitCode::ValidationError);

    // Cloud invite round-trip
    let cloud_inv = build_invite_bundle(
        ConnectionMode::Cloud,
        None,
        None,
        Some("H2T-CLOUD-99"),
        Some("https://cloud.hades2together.dev"),
        "127.0.0.1",
        27780,
        "127.0.0.1",
        27781,
    )
    .unwrap();
    assert!(cloud_inv.steam_uri.is_none());
    assert_eq!(cloud_inv.auth_web.cmd_url, "http://127.0.0.1:27781/api/cmd");
    let parsed_cloud = parse_join_uri(&cloud_inv.h2t_uri).unwrap();
    assert_eq!(parsed_cloud.mode, ConnectionMode::Cloud);
    assert_eq!(parsed_cloud.join_code.as_deref(), Some("H2T-CLOUD-99"));
    assert_eq!(
        parsed_cloud.gateway_url.as_deref(),
        Some("https://cloud.hades2together.dev")
    );

    // LAN invite round-trip
    let lan_inv = build_invite_bundle(
        ConnectionMode::Lan,
        None,
        None,
        None,
        None,
        "192.168.1.42",
        27790,
        "127.0.0.1",
        27781,
    )
    .unwrap();
    let parsed_lan = parse_join_uri(&lan_inv.h2t_uri).unwrap();
    assert_eq!(parsed_lan.mode, ConnectionMode::Lan);
    assert_eq!(parsed_lan.host.as_deref(), Some("192.168.1.42"));
    assert_eq!(parsed_lan.port, Some(27790));
}

#[test]
fn host_plan_ai_low_vram_muted_default_vs_streamer_overrides() {
    let dir = tempdir().unwrap();
    let base_opts = HostOptions {
        mode: ConnectionMode::Steam,
        ship_dir: dir.path().join("Ship"),
        work_dir: dir.path().join("work"),
        player_port: 27780,
        web_bind: "127.0.0.1".into(),
        web_port: 27781,
        max_players: 4,
        with_client: true,
        with_ai_client: true,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: Some("109775241000000001".into()),
        host_steam_id: Some("76561198000000001".into()),
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".into(),
        lan_host: "127.0.0.1".into(),
        dry_run: true,
    };

    // 1. Default AI client: low VRAM + muted
    let default_plan = plan_host(&base_opts).unwrap();
    assert_eq!(default_plan.processes.len(), 3);
    assert_eq!(default_plan.processes[0].role, "authority");
    assert_eq!(default_plan.processes[0].env.get("H2T_HEADLESS").map(String::as_str), Some("1"));
    assert_eq!(default_plan.processes[1].role, "client");
    assert_eq!(default_plan.processes[1].env.get("H2T_HEADLESS").map(String::as_str), Some("0"));
    let ai_default = &default_plan.processes[2];
    assert_eq!(ai_default.role, "ai_client");
    assert!(ai_default.args.contains(&"/UseLowResAssets=true".to_string()));
    assert!(ai_default.args.contains(&"/MSAA=false".to_string()));
    assert!(ai_default.args.contains(&"/FpsLimit=30".to_string()));
    assert!(ai_default.args.contains(&"/DisableAudio=true".to_string()));
    assert!(!ai_default.args.contains(&"/DisableAudio=false".to_string()));

    // 2. Streamer override: --ai-high-graphics + --ai-audio
    let mut streamer_opts = base_opts.clone();
    streamer_opts.ai_high_graphics = true;
    streamer_opts.ai_audio = true;
    let streamer_plan = plan_host(&streamer_opts).unwrap();
    let ai_streamer = &streamer_plan.processes[2];
    assert!(ai_streamer.args.contains(&"/UseLowResAssets=false".to_string()));
    assert!(ai_streamer.args.contains(&"/MSAA=true".to_string()));
    assert!(ai_streamer.args.contains(&"/FpsLimit=60".to_string()));
    assert!(ai_streamer.args.contains(&"/DisableAudio=false".to_string()));
    assert!(!ai_streamer.args.contains(&"/DisableAudio=true".to_string()));

    // 3. Join plan for Steam lobby
    let join = plan_join(&JoinOptions {
        mode: ConnectionMode::Steam,
        ship_dir: dir.path().join("Ship"),
        work_dir: dir.path().join("work"),
        lobby_id: Some("109775241000000001".into()),
        host_steam_id: Some("76561198000000001".into()),
        join_code: None,
        gateway_url: None,
        host: None,
        port: 27780,
        dry_run: true,
    })
    .unwrap();
    assert_eq!(join.processes.len(), 1);
    assert!(join.processes[0].args.contains(&"+connect_lobby".to_string()));
    assert!(join.processes[0].args.contains(&"109775241000000001".to_string()));
}

#[test]
fn three_builtin_agent_presets_have_no_glyph_restrictions_and_round_trip() {
    let presets = builtin_presets();
    assert_eq!(presets.len(), 3);
    let ids: Vec<&str> = presets.iter().map(|p| p.id.as_str()).collect();
    assert_eq!(ids, vec!["guide-newcomer", "guide-veteran", "rookie"]);

    // Verify hard requirement: NO Chinese font/rare-character restriction language!
    let forbidden_terms = ["字库", "生僻字", "常用字", "zh_cn_glyphs", "glyph"];
    for p in &presets {
        assert!(!p.system_prompt.trim().is_empty());
        for term in forbidden_terms {
            assert!(
                !p.system_prompt.to_lowercase().contains(term),
                "preset {} must not contain forbidden glyph restriction term {term:?}",
                p.id
            );
        }
    }

    let newcomer = find_preset("guide-newcomer", &BTreeMap::new()).unwrap();
    assert!(newcomer.inject_world_lore);
    assert!(newcomer.combat_style.use_cast);
    assert!(newcomer.combat_style.use_special);

    let veteran = find_preset("guide-veteran", &BTreeMap::new()).unwrap();
    assert!(veteran.system_prompt.contains("跨图"));
    assert!(veteran.system_prompt.contains("80%"));
    assert!(veteran.system_prompt.contains("源起"));
    assert!(veteran.system_prompt.contains("1 血"));

    let rookie = find_preset("rookie", &BTreeMap::new()).unwrap();
    assert!(!rookie.inject_world_lore);
    assert_eq!(rookie.combat_style.primary_skill, "attack");
    assert!(!rookie.combat_style.use_cast);

    // Export JSON & Markdown and import back
    let dir = tempdir().unwrap();
    let json_path = dir.path().join("veteran.json");
    let md_path = dir.path().join("rookie.md");
    export_preset(&veteran, &json_path, ExportFormat::Json).unwrap();
    export_preset(&rookie, &md_path, ExportFormat::Markdown).unwrap();

    let loaded_json = load_custom_prompt_file(&json_path, Some("custom-vet"), None).unwrap();
    assert_eq!(loaded_json.id, "custom-vet");
    assert_eq!(loaded_json.system_prompt, veteran.system_prompt);

    let (imported_md, stored_path) =
        import_custom_preset_to_dir(&md_path, &dir.path().join("stored"), Some("my-rookie"), Some("小萌新"))
            .unwrap();
    assert_eq!(imported_md.id, "my-rookie");
    assert_eq!(imported_md.name_zh, "小萌新");
    assert!(!imported_md.inject_world_lore);
    assert!(stored_path.is_file());

    // Agent launch plan combines preset + audio/graphics flags
    let plan = build_agent_launch_plan(
        &rookie,
        &dir.path().join("Ship"),
        &dir.path().to_path_buf(),
        &dir.path().join("work"),
        "starlight_catgirl",
        "default",
        "emerald",
        None,
        "127.0.0.1",
        27780,
        false,
        false,
    )
    .unwrap();
    assert!(plan.agent_runner.args.contains(&"--no-world-lore".to_string()));
    assert!(plan.game_client.args.contains(&"/DisableAudio=true".to_string()));
}

#[test]
fn d120_appearance_nine_costumes_tints_and_seat_resolution() {
    let costumes = costume_catalog();
    assert_eq!(costumes.len(), 9);
    assert_eq!(costumes[0].id, "default");
    assert_eq!(costumes[0].texture_path, "");
    assert_eq!(costumes[1].id, "arachne_a");
    assert_eq!(costumes[1].texture_path, "Models/Melinoe/Melinoe_ArachneArmorA");
    assert_eq!(costumes[8].id, "arachne_h");
    assert_eq!(costumes[8].texture_path, "Models/Melinoe/Melinoe_ArachneArmorH");

    let tints = tint_catalog();
    assert_eq!(tints.len(), 8);
    assert_eq!(parse_color("emerald").unwrap(), [0, 255, 175, 255]);
    assert_eq!(parse_color("#78C8FF").unwrap(), [120, 200, 255, 255]);
    assert!(parse_color("not-a-color").is_err());

    let mut cfg = AppearanceConfig::default();
    cfg.seat_overrides.insert(
        2,
        SeatAppearanceOverride {
            costume: Some("arachne_h".into()),
            tint: Some("#FF69C8".into()),
        },
    );
    let s2 = resolve_seat_appearance(2, &cfg).unwrap();
    assert_eq!(s2.costume, "arachne_h");
    assert_eq!(s2.rgba, [255, 105, 200, 255]);
    assert!(s2.seat_ring);

    // Seat 9 wraps modulo 8 back to seat 1 default
    let s9 = resolve_seat_appearance(9, &AppearanceConfig::default()).unwrap();
    assert_eq!(s9.costume, "default");
    assert_eq!(s9.tint, "emerald");
}

#[test]
fn d114_voice_pack_exact_hashes_and_security_validation() {
    let packs = builtin_voice_packs();
    assert_eq!(packs.len(), 4);

    // Exact hashes verified against D114 tools/player/voice_packs/*.voice.json
    let expected: BTreeMap<&str, &str> = [
        ("bright_companion", "a299f6227df7"),
        ("calm_tactician", "5b7631bcecc4"),
        ("moyuan_guide", "a98b32108514"),
        ("starlight_catgirl", "172b78907684"),
    ]
    .into_iter()
    .collect();

    for p in &packs {
        let exp = expected.get(p.id.as_str()).expect("official pack id");
        assert_eq!(
            p.voice_hash.as_str(),
            *exp,
            "voiceHash mismatch for {} — must match Python D114 voice_pack.py byte-for-byte",
            p.id
        );
    }

    // Valid custom pack without precomputed hash computes deterministically
    let valid_json = serde_json::json!({
        "schemaVersion": "h2t-voice-prompt-v1",
        "id": "custom_hero",
        "name": "测试声线",
        "author": "Tester",
        "language": "zh-CN",
        "description": "测试用声线包",
        "voicePrompt": "温柔清澈的少女声线，语速适中。",
        "fallback": {
            "kokoro": "zf_001",
            "edge": "zh-CN-XiaoyiNeural"
        },
        "tags": ["test"]
    })
    .to_string();
    let parsed = parse_and_validate_pack_bytes(valid_json.as_bytes(), "test").unwrap();
    assert_eq!(
        parsed.voice_hash,
        compute_voice_hash(
            "zh-CN",
            "温柔清澈的少女声线，语速适中。",
            &VoiceFallback {
                kokoro: Some("zf_001".into()),
                edge: Some("zh-CN-XiaoyiNeural".into()),
            }
        )
    );

    // Reject voicePrompt > 240 chars
    let too_long = "甜".repeat(241);
    let bad_len = serde_json::json!({
        "schemaVersion": "h2t-voice-prompt-v1",
        "id": "too_long",
        "name": "Long",
        "author": "A",
        "language": "zh-CN",
        "description": "",
        "voicePrompt": too_long,
        "fallback": { "kokoro": "zf_001" }
    })
    .to_string();
    assert_eq!(
        parse_and_validate_pack_bytes(bad_len.as_bytes(), "len")
            .unwrap_err()
            .code_str(),
        "too_long"
    );

    // Reject control / bidi override chars
    let bad_bidi = serde_json::json!({
        "schemaVersion": "h2t-voice-prompt-v1",
        "id": "bidi_test",
        "name": "Bidi",
        "author": "A",
        "language": "zh-CN",
        "description": "",
        "voicePrompt": "正常声音\u{202E}反转",
        "fallback": { "kokoro": "zf_001" }
    })
    .to_string();
    assert_eq!(
        parse_and_validate_pack_bytes(bad_bidi.as_bytes(), "bidi")
            .unwrap_err()
            .code_str(),
        "control_char"
    );

    // Reject duplicate JSON keys
    let dup_json = r#"{"schemaVersion":"h2t-voice-prompt-v1","id":"a1","id":"a2","name":"n","author":"a","language":"zh-CN","description":"","voicePrompt":"hi","fallback":{"kokoro":"zf_001"}}"#;
    assert_eq!(
        parse_and_validate_pack_bytes(dup_json.as_bytes(), "dup")
            .unwrap_err()
            .code_str(),
        "bad_json"
    );

    // Reject Windows reserved device id
    let reserved_json = serde_json::json!({
        "schemaVersion": "h2t-voice-prompt-v1",
        "id": "con",
        "name": "N",
        "author": "A",
        "language": "zh-CN",
        "description": "",
        "voicePrompt": "hello",
        "fallback": { "kokoro": "zf_001" }
    })
    .to_string();
    assert_eq!(
        parse_and_validate_pack_bytes(reserved_json.as_bytes(), "con")
            .unwrap_err()
            .code_str(),
        "reserved_name"
    );

    // Reject Zip-Slip & foreign executable in zip
    let make_zip = |entries: &[(&str, &[u8])]| -> Vec<u8> {
        let mut buf = Cursor::new(Vec::new());
        {
            let mut zw = zip::ZipWriter::new(&mut buf);
            for (name, data) in entries {
                zw.start_file(*name, SimpleFileOptions::default()).unwrap();
                zw.write_all(data).unwrap();
            }
            zw.finish().unwrap();
        }
        buf.into_inner()
    };

    let slip_zip = make_zip(&[("../escape.voice.json", valid_json.as_bytes())]);
    let slip_err = import_voice_zip_bytes(&slip_zip, "slip.zip", None, false, true).unwrap_err();
    assert_eq!(slip_err.exit_code(), ExitCode::SecurityRefusal);
    assert_eq!(slip_err.code_str(), "zip_slip");

    let exe_zip = make_zip(&[
        ("custom_hero.voice.json", valid_json.as_bytes()),
        ("payload.exe", b"MZ"),
    ]);
    let exe_err = import_voice_zip_bytes(&exe_zip, "exe.zip", None, false, true).unwrap_err();
    assert_eq!(exe_err.exit_code(), ExitCode::SecurityRefusal);
    assert_eq!(exe_err.code_str(), "foreign_file_in_zip");

    // Valid zip with README.md ignored installs cleanly
    let ok_zip = make_zip(&[
        ("custom_hero.voice.json", valid_json.as_bytes()),
        ("README.md", b"# Community pack"),
    ]);
    let dest = tempdir().unwrap();
    let rep = import_voice_zip_bytes(&ok_zip, "ok.zip", Some(dest.path()), false, false).unwrap();
    assert_eq!(rep.installed.len(), 1);
    assert_eq!(rep.ignored_entries, vec!["README.md"]);
    assert!(dest.path().join("custom_hero.voice.json").is_file());

    // GitHub blob -> raw rewrite & PlaybackMode
    assert_eq!(
        normalize_github_url("https://github.com/MuGdxy/Hades2Together/blob/main/tools/player/voice_packs/moyuan_guide.voice.json").unwrap(),
        "https://raw.githubusercontent.com/MuGdxy/Hades2Together/main/tools/player/voice_packs/moyuan_guide.voice.json"
    );
    let dry_fetch = fetch_voice_pack(
        "https://github.com/MuGdxy/Hades2Together/blob/main/my.voice.json",
        None,
        Some("a98b32108514"),
        false,
        true,
    )
    .unwrap();
    assert!(dry_fetch.dry_run);
    assert!(dry_fetch
        .resolved_url
        .starts_with("https://raw.githubusercontent.com/"));
    assert_eq!(PlaybackMode::parse_str("agents_only").unwrap(), PlaybackMode::AgentsOnly);
    assert_eq!(PlaybackMode::parse_str("everyone").unwrap(), PlaybackMode::Everyone);
    assert_eq!(PlaybackMode::parse_str("off").unwrap(), PlaybackMode::Off);
}

#[test]
fn memory_and_debug_bridges_dry_run_contracts() {
    let dir = tempdir().unwrap();
    let repo = dir.path();
    let mem_dir = dir.path().join("mem_ws");
    let zip_out = dir.path().join("mem.zip");

    let st = memory_status(repo, &mem_dir, true).unwrap();
    assert!(st.dry_run);
    assert!(st.args.contains(&"list".to_string()));
    assert!(st.args.contains(&"--json".to_string()));

    let exp = memory_export(repo, &mem_dir, &zip_out, true, true).unwrap();
    assert!(exp.args.contains(&"export".to_string()));
    assert!(exp.args.contains(&"--include-archive".to_string()));

    let imp = memory_import(repo, &mem_dir, &zip_out, "merge", true).unwrap();
    assert!(imp.args.contains(&"import".to_string()));
    assert!(memory_import(repo, &mem_dir, &zip_out, "badmode", true).is_err());

    let pr = memory_push_pr(repo, &mem_dir, Some("memory/save-1"), "main", Some("Save"), true, true).unwrap();
    assert!(pr.args.contains(&"git-push-pr".to_string()));
    assert!(pr.args.contains(&"--no-pr".to_string()));

    let api = memory_manager_api_plan(repo, &mem_dir, 8795).unwrap();
    assert!(api.command_line_preview.contains("memory_manager_api.py"));

    let dbg_player = debug_report(
        repo,
        &DebugReportOptions {
            profile: "player".into(),
            report_text: Some("Exit vote stuck".into()),
            mode: None,
            upload: None,
            upstream_repo: "MuGdxy/Hades2Together".into(),
            fork_owner: None,
            dry_run: true,
        },
    )
    .unwrap();
    assert!(dbg_player.args.contains(&"triage".to_string()));
    assert!(dbg_player.args.contains(&"player".to_string()));
    assert!(dbg_player.args.contains(&"--dry-run".to_string()));

    let dbg_dev = debug_report(
        repo,
        &DebugReportOptions {
            profile: "developer".into(),
            report_text: None,
            mode: Some("autofix-pr".into()),
            upload: Some("yes".into()),
            upstream_repo: "MuGdxy/Hades2Together".into(),
            fork_owner: Some("tester".into()),
            dry_run: true,
        },
    )
    .unwrap();
    assert!(dbg_dev.args.contains(&"developer".to_string()));
    assert!(dbg_dev.args.contains(&"autofix-pr".to_string()));

    let bad_prof = debug_report(
        repo,
        &DebugReportOptions {
            profile: "root".into(),
            report_text: None,
            mode: None,
            upload: None,
            upstream_repo: "MuGdxy/Hades2Together".into(),
            fork_owner: None,
            dry_run: true,
        },
    )
    .unwrap_err();
    assert_eq!(bad_prof.exit_code(), ExitCode::ValidationError);
}

#[test]
fn antigravity_runtime_check_and_consent_gated_mock_install() {
    use sha2::{Digest, Sha256};
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct MockDownloader {
        calls: AtomicUsize,
        result: Result<DownloadOutcome, String>,
    }

    impl RuntimeDownloader for MockDownloader {
        fn download(&self, _url: &str) -> Result<DownloadOutcome, String> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.result.clone()
        }
    }

    // 1. Empty search dirs -> none installed, needs_install_prompt = true
    let empty_dir = tempdir().unwrap();
    let missing = check_runtimes(Some(&[empty_dir.path().to_path_buf()]));
    assert!(!missing.antigravity_ready);
    assert!(!missing.any_agent_ready);
    assert!(missing.needs_install_prompt);
    assert!(missing.prompt_message_zh.contains("香港"));
    assert_eq!(
        missing.official_install_plan.official_download_url,
        ANTIGRAVITY_OFFICIAL_DOWNLOAD_URL
    );

    // 2. Installed `agy` binary -> antigravity_ready = true, needs_install_prompt = false
    let bin_dir = tempdir().unwrap();
    let agy_name = if cfg!(target_os = "windows") { "agy.exe" } else { "agy" };
    fs::write(bin_dir.path().join(agy_name), b"fake-agy").unwrap();
    let ready = check_runtimes(Some(&[bin_dir.path().to_path_buf()]));
    assert!(ready.antigravity_ready);
    assert!(ready.any_agent_ready);
    assert!(!ready.needs_install_prompt);

    // 3. Alternative CLI (`claude`) installed -> any_agent_ready = true, no mandatory Antigravity prompt
    let alt_dir = tempdir().unwrap();
    let claude_name = if cfg!(target_os = "windows") { "claude.exe" } else { "claude" };
    fs::write(alt_dir.path().join(claude_name), b"fake-claude").unwrap();
    let alt = check_runtimes(Some(&[alt_dir.path().to_path_buf()]));
    assert!(!alt.antigravity_ready);
    assert!(alt.any_agent_ready);
    assert!(!alt.needs_install_prompt);

    // 4. Consent gate: omitting --yes MUST return awaiting_confirmation (exit 5) with ZERO downloads
    let dl_dir = tempdir().unwrap();
    let payload = b"official-antigravity-installer-binary".to_vec();
    let expected_sha = hex::encode(Sha256::digest(&payload));

    let mock_ok = MockDownloader {
        calls: AtomicUsize::new(0),
        result: Ok(DownloadOutcome {
            status_code: 200,
            content_type: "application/octet-stream".into(),
            bytes: payload.clone(),
        }),
    };

    let unconfirmed = install_runtime(
        &RuntimeInstallOptions {
            runtime: "antigravity".into(),
            yes: false,
            dry_run: false,
            dest_dir: dl_dir.path().to_path_buf(),
            expected_sha256: None,
            download_url_override: None,
        },
        &mock_ok,
    )
    .unwrap();
    assert_eq!(unconfirmed.status, "awaiting_confirmation");
    assert_eq!(unconfirmed.exit_code, ExitCode::AwaitingConfirmation.as_i32());
    assert!(!unconfirmed.confirmed);
    assert!(!unconfirmed.downloaded);
    assert_eq!(mock_ok.calls.load(Ordering::SeqCst), 0);

    // 5. Confirmed --yes + --dry-run -> planned with ZERO network calls
    let planned = install_runtime(
        &RuntimeInstallOptions {
            runtime: "antigravity".into(),
            yes: true,
            dry_run: true,
            dest_dir: dl_dir.path().to_path_buf(),
            expected_sha256: Some(expected_sha.clone()),
            download_url_override: None,
        },
        &mock_ok,
    )
    .unwrap();
    assert!(planned.ok);
    assert_eq!(planned.status, "planned");
    assert_eq!(mock_ok.calls.load(Ordering::SeqCst), 0);

    // 6. Confirmed --yes with matching SHA-256 -> downloads, verifies SHA, writes file, emits progress
    let downloaded = install_runtime(
        &RuntimeInstallOptions {
            runtime: "antigravity".into(),
            yes: true,
            dry_run: false,
            dest_dir: dl_dir.path().to_path_buf(),
            expected_sha256: Some(expected_sha.clone()),
            download_url_override: None,
        },
        &mock_ok,
    )
    .unwrap();
    assert!(downloaded.ok);
    assert_eq!(downloaded.status, "downloaded");
    assert!(downloaded.downloaded);
    assert_eq!(downloaded.sha256.as_deref(), Some(expected_sha.as_str()));
    assert!(downloaded.downloaded_file.as_ref().unwrap().is_file());
    assert!(downloaded.progress_events.len() >= 3);
    assert_eq!(mock_ok.calls.load(Ordering::SeqCst), 1);

    // 7. SHA-256 mismatch -> SecurityRefusal (exit 4)
    let bad_sha = install_runtime(
        &RuntimeInstallOptions {
            runtime: "antigravity".into(),
            yes: true,
            dry_run: false,
            dest_dir: dl_dir.path().to_path_buf(),
            expected_sha256: Some("0".repeat(64)),
            download_url_override: None,
        },
        &mock_ok,
    )
    .unwrap_err();
    assert_eq!(bad_sha.exit_code(), ExitCode::SecurityRefusal);

    // 8. Network restricted -> graceful degradation to fallback_manual_url (never hangs/crashes)
    let mock_fail = MockDownloader {
        calls: AtomicUsize::new(0),
        result: Err("connection timed out".into()),
    };
    let degraded = install_runtime(
        &RuntimeInstallOptions {
            runtime: "antigravity".into(),
            yes: true,
            dry_run: false,
            dest_dir: dl_dir.path().to_path_buf(),
            expected_sha256: None,
            download_url_override: None,
        },
        &mock_fail,
    )
    .unwrap();
    assert!(!degraded.ok);
    assert!(degraded.degraded);
    assert_eq!(degraded.status, "fallback_manual_url");
    assert_eq!(degraded.official_download_url, ANTIGRAVITY_OFFICIAL_DOWNLOAD_URL);
}

#[test]
fn launcher_self_update_semver_security_staging_and_handoff() {
    use h2t_core::update::{
        apply_update, check_for_update, extract_zip_safely, is_newer_version,
        validate_release_asset_url, ReleaseFeedAsset, ReleaseFeedEntry, ReleaseFeedFetcher,
        SemVer, UpdateApplyOptions, UpdateCheckOptions,
    };
    use sha2::{Digest, Sha256};
    use std::io::Cursor;
    use std::io::Write;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use zip::write::SimpleFileOptions;

    // 1. SemVer comparison & prerelease ordering
    assert!(is_newer_version("0.1.0", "v0.2.0").unwrap());
    assert!(is_newer_version("v0.1.0-beta.1", "v0.1.0").unwrap());
    assert!(is_newer_version("v0.1.0-beta.2", "v0.1.0-beta.10").unwrap());
    assert!(!is_newer_version("0.2.0", "v0.1.9").unwrap());
    assert!(!is_newer_version("0.1.0", "v0.1.0").unwrap());
    assert!(SemVer::parse("not-a-ver").is_err());

    // 2. Release URL origin & path traversal security guard
    assert!(validate_release_asset_url(
        "https://github.com/MuGdxy/Hades2Together/releases/download/v0.2.0/Hades2Together-Launcher-v0.2.0-win64.zip",
        "Hades2Together-Launcher-v0.2.0-win64.zip"
    )
    .is_ok());
    assert_eq!(
        validate_release_asset_url(
            "https://evil.example.com/MuGdxy/Hades2Together/releases/download/v0.2.0/Hades2Together-Launcher-v0.2.0-win64.zip",
            "Hades2Together-Launcher-v0.2.0-win64.zip"
        )
        .unwrap_err()
        .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        validate_release_asset_url(
            "https://github.com/MuGdxy/Hades2Together/releases/download/../v0.2.0/Hades2Together-Launcher-v0.2.0-win64.zip",
            "Hades2Together-Launcher-v0.2.0-win64.zip"
        )
        .unwrap_err()
        .exit_code(),
        ExitCode::SecurityRefusal
    );

    struct MockFeed(Vec<ReleaseFeedEntry>);
    impl ReleaseFeedFetcher for MockFeed {
        fn fetch_releases(&self, _api_url: &str) -> Result<Vec<ReleaseFeedEntry>, String> {
            Ok(self.0.clone())
        }
    }

    struct MockUpdateDl {
        calls: AtomicUsize,
        result: Result<DownloadOutcome, String>,
    }
    impl RuntimeDownloader for MockUpdateDl {
        fn download(&self, _url: &str) -> Result<DownloadOutcome, String> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.result.clone()
        }
    }

    let feed = MockFeed(vec![
        ReleaseFeedEntry {
            tag_name: "v0.3.0-rc.1".into(),
            name: Some("v0.3.0-rc.1".into()),
            draft: false,
            prerelease: true,
            html_url: Some("https://github.com/MuGdxy/Hades2Together/releases/tag/v0.3.0-rc.1".into()),
            published_at: Some("2026-12-10T00:00:00Z".into()),
            body: Some("Pre-release notes".into()),
            assets: vec![ReleaseFeedAsset {
                name: "Hades2Together-Launcher-v0.3.0-rc.1-win64.zip".into(),
                state: "uploaded".into(),
                size: 1234,
                browser_download_url: "https://github.com/MuGdxy/Hades2Together/releases/download/v0.3.0-rc.1/Hades2Together-Launcher-v0.3.0-rc.1-win64.zip".into(),
            }],
        },
        ReleaseFeedEntry {
            tag_name: "v0.2.0".into(),
            name: Some("v0.2.0 Stable".into()),
            draft: false,
            prerelease: false,
            html_url: Some("https://github.com/MuGdxy/Hades2Together/releases/tag/v0.2.0".into()),
            published_at: Some("2026-12-08T00:00:00Z".into()),
            body: Some("Stable release notes".into()),
            assets: vec![ReleaseFeedAsset {
                name: "Hades2Together-Launcher-v0.2.0-win64.zip".into(),
                state: "uploaded".into(),
                size: 2048,
                browser_download_url: "https://github.com/MuGdxy/Hades2Together/releases/download/v0.2.0/Hades2Together-Launcher-v0.2.0-win64.zip".into(),
            }],
        },
    ]);

    // 3. Stable check skips prerelease; prerelease flag picks v0.3.0-rc.1
    let stable_rep = check_for_update(
        &UpdateCheckOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: false,
            api_url_override: None,
        },
        &feed,
    )
    .unwrap();
    assert!(stable_rep.update_available);
    assert_eq!(stable_rep.latest_version.as_deref(), Some("0.2.0"));
    assert_eq!(
        stable_rep.asset.as_ref().unwrap().name,
        "Hades2Together-Launcher-v0.2.0-win64.zip"
    );

    let pre_rep = check_for_update(
        &UpdateCheckOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: true,
            api_url_override: None,
        },
        &feed,
    )
    .unwrap();
    assert_eq!(pre_rep.latest_version.as_deref(), Some("0.3.0-rc.1"));

    // Build a valid fake launcher zip payload
    let mut zip_buf = Cursor::new(Vec::new());
    {
        let mut zw = zip::ZipWriter::new(&mut zip_buf);
        zw.start_file("h2t.exe", SimpleFileOptions::default()).unwrap();
        zw.write_all(b"fake-h2t-v020").unwrap();
        zw.start_file("h2t-launcher.exe", SimpleFileOptions::default()).unwrap();
        zw.write_all(b"fake-launcher-v020").unwrap();
        zw.finish().unwrap();
    }
    let zip_bytes = zip_buf.into_inner();
    let zip_sha = hex::encode(Sha256::digest(&zip_bytes));

    let dl_ok = MockUpdateDl {
        calls: AtomicUsize::new(0),
        result: Ok(DownloadOutcome {
            status_code: 200,
            content_type: "application/zip".into(),
            bytes: zip_bytes.clone(),
        }),
    };

    let tmp = tempdir().unwrap();
    let stage = tmp.path().join("updates");
    let install = tmp.path().join("install");

    // 4. Without --yes -> awaiting_confirmation (exit 5), ZERO download calls
    let no_yes = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: false,
            yes: false,
            dry_run: false,
            force: false,
            staging_dir: stage.clone(),
            install_dir: install.clone(),
            launch_handoff: false,
            relaunch: true,
            wait_pid: None,
            expected_sha256: None,
            api_url_override: None,
        },
        &feed,
        &dl_ok,
    )
    .unwrap();
    assert_eq!(no_yes.status, "awaiting_confirmation");
    assert_eq!(no_yes.exit_code, ExitCode::AwaitingConfirmation.as_i32());
    assert_eq!(dl_ok.calls.load(Ordering::SeqCst), 0);

    // 5. Dry-run -> planned (exit 0), ZERO download calls
    let planned = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: false,
            yes: true,
            dry_run: true,
            force: false,
            staging_dir: stage.clone(),
            install_dir: install.clone(),
            launch_handoff: false,
            relaunch: true,
            wait_pid: None,
            expected_sha256: None,
            api_url_override: None,
        },
        &feed,
        &dl_ok,
    )
    .unwrap();
    assert_eq!(planned.status, "planned");
    assert_eq!(dl_ok.calls.load(Ordering::SeqCst), 0);

    // 6. Full staged download + SHA-256 verification + extraction + handoff script
    let staged = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: false,
            yes: true,
            dry_run: false,
            force: false,
            staging_dir: stage.clone(),
            install_dir: install.clone(),
            launch_handoff: false,
            relaunch: true,
            wait_pid: Some(99999),
            expected_sha256: Some(zip_sha.clone()),
            api_url_override: None,
        },
        &feed,
        &dl_ok,
    )
    .unwrap();
    assert!(staged.ok);
    assert_eq!(staged.status, "staged");
    assert_eq!(staged.sha256.as_deref(), Some(zip_sha.as_str()));
    assert_eq!(dl_ok.calls.load(Ordering::SeqCst), 1);
    assert!(staged.extracted_dir.as_ref().unwrap().join("h2t-launcher.exe").is_file());
    let script_path = staged.handoff_script.as_ref().unwrap();
    assert!(script_path.is_file());
    let script_body = fs::read_to_string(script_path).unwrap();
    assert!(script_body.contains("h2t-launcher.exe"));
    assert!(script_body.contains("99999"));

    // 7. SHA-256 mismatch -> SecurityRefusal (exit 4)
    let bad_sha = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: false,
            yes: true,
            dry_run: false,
            force: false,
            staging_dir: stage.clone(),
            install_dir: install.clone(),
            launch_handoff: false,
            relaunch: true,
            wait_pid: None,
            expected_sha256: Some("f".repeat(64)),
            api_url_override: None,
        },
        &feed,
        &dl_ok,
    )
    .unwrap_err();
    assert_eq!(bad_sha.exit_code(), ExitCode::SecurityRefusal);

    // 8. Zip-Slip archive -> SecurityRefusal (exit 4)
    let mut slip_buf = Cursor::new(Vec::new());
    {
        let mut zw = zip::ZipWriter::new(&mut slip_buf);
        zw.start_file("../escape.exe", SimpleFileOptions::default()).unwrap();
        zw.write_all(b"bad").unwrap();
        zw.finish().unwrap();
    }
    let slip_err = extract_zip_safely(&slip_buf.into_inner(), &tmp.path().join("slip_out")).unwrap_err();
    assert_eq!(slip_err.exit_code(), ExitCode::SecurityRefusal);

    // 9. Saved Games guard on staging_dir / install_dir -> SecurityRefusal (exit 4)
    let saved_games = tmp.path().join("Saved Games").join("Hades II");
    let sg_err = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: false,
            yes: true,
            dry_run: true,
            force: false,
            staging_dir: saved_games,
            install_dir: install.clone(),
            launch_handoff: false,
            relaunch: true,
            wait_pid: None,
            expected_sha256: None,
            api_url_override: None,
        },
        &feed,
        &dl_ok,
    )
    .unwrap_err();
    assert_eq!(sg_err.exit_code(), ExitCode::SecurityRefusal);

    // 10. Download failure -> graceful fallback_manual_url
    let dl_fail = MockUpdateDl {
        calls: AtomicUsize::new(0),
        result: Err("connection refused".into()),
    };
    let fallback = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: false,
            yes: true,
            dry_run: false,
            force: false,
            staging_dir: stage,
            install_dir: install,
            launch_handoff: false,
            relaunch: true,
            wait_pid: None,
            expected_sha256: None,
            api_url_override: None,
        },
        &feed,
        &dl_fail,
    )
    .unwrap();
    assert!(!fallback.ok);
    assert!(fallback.degraded);
    assert_eq!(fallback.status, "fallback_manual_url");
}
