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
    ensure_not_saved_games, get_config_key, load_config, normalize_game_language, save_config,
    set_config_key, validate_game_language, LauncherConfig, DEFAULT_MAX_CACHED_VERSIONS,
    MAX_CACHED_VERSIONS, MIN_CACHED_VERSIONS,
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
        save_id: None,
        save_name: None,
        h2t_save_dir: None,
        boot_map: None,
        language: None,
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
        language: None,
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
    assert_eq!(newcomer.character_name_zh, "墨渊");
    assert_eq!(newcomer.character_name_en, "Moyuan");
    assert_eq!(newcomer.default_character_name(Some("zh-CN")), "墨渊");
    assert_eq!(newcomer.default_character_name(Some("en")), "Moyuan");
    assert!(newcomer.system_prompt.contains("你是「墨渊」"));
    assert!(newcomer.system_prompt.contains("语音频道"));
    assert!(newcomer.inject_world_lore);
    assert!(newcomer.combat_style.use_cast);
    assert!(newcomer.combat_style.use_special);

    let veteran = find_preset("guide-veteran", &BTreeMap::new()).unwrap();
    assert_eq!(veteran.character_name_zh, "青岚");
    assert_eq!(veteran.character_name_en, "Qinglan");
    assert!(veteran.system_prompt.contains("你是「青岚」"));
    assert!(veteran.system_prompt.contains("跨图"));
    assert!(veteran.system_prompt.contains("80%"));
    assert!(veteran.system_prompt.contains("源起"));
    assert!(veteran.system_prompt.contains("1 血"));

    let rookie = find_preset("rookie", &BTreeMap::new()).unwrap();
    assert_eq!(rookie.character_name_zh, "星光");
    assert_eq!(rookie.character_name_en, "Starlight");
    assert!(rookie.system_prompt.contains("你是「星光」"));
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
        ("calm_tactician", "bdb1e5a492d8"),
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
            ..UpdateCheckOptions::default()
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
            ..UpdateCheckOptions::default()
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
            ..UpdateApplyOptions::default()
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
            ..UpdateApplyOptions::default()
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
            ..UpdateApplyOptions::default()
        },
        &feed,
        &dl_ok,
    )
    .unwrap();
    assert!(staged.ok);
    assert_eq!(staged.status, "staged");
    assert_eq!(staged.direction, "upgrade");
    assert_eq!(staged.source, "remote_release");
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
            expected_sha256: Some("f".repeat(64)),
            ..UpdateApplyOptions::default()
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
            ..UpdateApplyOptions::default()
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
            ..UpdateApplyOptions::default()
        },
        &feed,
        &dl_fail,
    )
    .unwrap();
    assert!(!fallback.ok);
    assert!(fallback.degraded);
    assert_eq!(fallback.status, "fallback_manual_url");
}

#[test]
fn d127_config_update_pin_max_cached_and_legacy_compat() {
    assert_eq!(DEFAULT_MAX_CACHED_VERSIONS, 5);
    assert_eq!(MIN_CACHED_VERSIONS, 1);
    assert_eq!(MAX_CACHED_VERSIONS, 20);

    // Legacy launcher-config.json without pinnedVersion / maxCachedVersions must deserialize cleanly
    let dir = tempdir().unwrap();
    let legacy_json = serde_json::json!({
        "schemaVersion": 1,
        "playerName": "LegacyPlayer",
        "room": LauncherConfig::default().room,
        "appearance": LauncherConfig::default().appearance,
        "voice": LauncherConfig::default().voice,
        "agent": LauncherConfig::default().agent,
        "memory": LauncherConfig::default().memory,
        "debug": LauncherConfig::default().debug,
        "update": {
            "autoCheck": false,
            "includePrerelease": true
        }
    });
    fs::write(
        dir.path().join("launcher-config.json"),
        serde_json::to_string_pretty(&legacy_json).unwrap(),
    )
    .unwrap();

    let mut cfg = load_config(dir.path()).unwrap();
    assert!(!cfg.update.auto_check);
    assert!(cfg.update.include_prerelease);
    assert_eq!(cfg.update.pinned_version, None);
    assert_eq!(cfg.update.max_cached_versions, DEFAULT_MAX_CACHED_VERSIONS);

    // set_config_key & get_config_key for pinned_version
    set_config_key(&mut cfg, "update.pinned_version", "v0.1.1").unwrap();
    assert_eq!(cfg.update.pinned_version.as_deref(), Some("0.1.1"));
    assert_eq!(
        get_config_key(&cfg, "update.pinned_version").unwrap().as_deref(),
        Some("0.1.1")
    );
    assert!(set_config_key(&mut cfg, "update.pinned_version", "not-semver").is_err());

    for clear_val in ["", "none", "null", "NONE"] {
        set_config_key(&mut cfg, "update.pinned_version", "0.1.2").unwrap();
        set_config_key(&mut cfg, "update.pinned_version", clear_val).unwrap();
        assert_eq!(cfg.update.pinned_version, None);
        assert_eq!(get_config_key(&cfg, "update.pinned_version").unwrap(), None);
    }

    // set_config_key & get_config_key for max_cached_versions range [1, 20]
    set_config_key(&mut cfg, "update.max_cached_versions", "1").unwrap();
    assert_eq!(get_config_key(&cfg, "update.max_cached_versions").unwrap().as_deref(), Some("1"));
    set_config_key(&mut cfg, "update.max_cached_versions", "20").unwrap();
    assert_eq!(get_config_key(&cfg, "update.max_cached_versions").unwrap().as_deref(), Some("20"));
    assert_eq!(
        set_config_key(&mut cfg, "update.max_cached_versions", "0").unwrap_err().exit_code(),
        ExitCode::ValidationError
    );
    assert_eq!(
        set_config_key(&mut cfg, "update.max_cached_versions", "21").unwrap_err().exit_code(),
        ExitCode::ValidationError
    );
    assert_eq!(
        set_config_key(&mut cfg, "update.max_cached_versions", "abc").unwrap_err().exit_code(),
        ExitCode::ValidationError
    );

    save_config(dir.path(), &cfg).unwrap();
    let reloaded = load_config(dir.path()).unwrap();
    assert_eq!(reloaded, cfg);
}

#[test]
fn d127_catalog_mod_asset_offline_fallback_and_pin_suppression() {
    use h2t_core::update::{
        check_for_update, list_releases, select_mod_asset, ReleaseFeedAsset, ReleaseFeedEntry,
        ReleaseFeedFetcher, ReleaseListOptions, UpdateCheckOptions,
    };

    struct StaticFeed(Result<Vec<ReleaseFeedEntry>, String>);
    impl ReleaseFeedFetcher for StaticFeed {
        fn fetch_releases(&self, _api_url: &str) -> Result<Vec<ReleaseFeedEntry>, String> {
            self.0.clone()
        }
    }

    let make_release = |ver: &str, pre: bool, date: &str| ReleaseFeedEntry {
        tag_name: format!("v{ver}"),
        name: Some(format!("Hades2Together v{ver}")),
        draft: false,
        prerelease: pre,
        html_url: Some(format!("https://github.com/MuGdxy/Hades2Together/releases/tag/v{ver}")),
        published_at: Some(date.into()),
        body: Some(format!("Notes for v{ver}")),
        assets: vec![
            ReleaseFeedAsset {
                name: format!("Hades2Together-Launcher-v{ver}-win64.zip"),
                state: "uploaded".into(),
                size: 4096,
                browser_download_url: format!(
                    "https://github.com/MuGdxy/Hades2Together/releases/download/v{ver}/Hades2Together-Launcher-v{ver}-win64.zip"
                ),
            },
            ReleaseFeedAsset {
                name: format!("Hades2Together-Mod-v{ver}.zip"),
                state: "uploaded".into(),
                size: 2048,
                browser_download_url: format!(
                    "https://github.com/MuGdxy/Hades2Together/releases/download/v{ver}/Hades2Together-Mod-v{ver}.zip"
                ),
            },
            ReleaseFeedAsset {
                name: "SHA256SUMS.txt".into(),
                state: "uploaded".into(),
                size: 256,
                browser_download_url: format!(
                    "https://github.com/MuGdxy/Hades2Together/releases/download/v{ver}/SHA256SUMS.txt"
                ),
            },
        ],
    };

    // 1. select_mod_asset identifies official Mod zip + SHA256SUMS.txt and ignores untrusted URLs
    let rel_012 = make_release("0.1.2", false, "2026-12-04T00:00:00Z");
    let mod_a = select_mod_asset(&rel_012.assets).unwrap();
    assert_eq!(mod_a.name, "Hades2Together-Mod-v0.1.2.zip");
    assert!(mod_a.sha256_url.as_deref().unwrap().ends_with("/SHA256SUMS.txt"));

    let untrusted = vec![ReleaseFeedAsset {
        name: "Hades2Together-Mod-v0.1.2.zip".into(),
        state: "uploaded".into(),
        size: 100,
        browser_download_url: "https://evil.example.com/Hades2Together-Mod-v0.1.2.zip".into(),
    }];
    assert!(select_mod_asset(&untrusted).is_none());

    // 2. Local cached snapshot for v0.1.0 + v0.1.1 merged with remote releases
    let tmp = tempdir().unwrap();
    let versions_dir = tmp.path().join("versions");
    fs::create_dir_all(versions_dir.join("v0.1.0")).unwrap();
    fs::write(versions_dir.join("v0.1.0").join("h2t-launcher.exe"), b"bin-010").unwrap();
    fs::create_dir_all(versions_dir.join("v0.1.1")).unwrap();
    fs::write(versions_dir.join("v0.1.1").join("h2t-launcher.exe"), b"bin-011").unwrap();

    let online_feed = StaticFeed(Ok(vec![
        make_release("0.2.0-rc.1", true, "2026-12-05T00:00:00Z"),
        make_release("0.1.2", false, "2026-12-04T00:00:00Z"),
        make_release("0.1.1", false, "2026-12-02T00:00:00Z"),
    ]));

    let catalog = list_releases(
        &ReleaseListOptions {
            current_version: "0.1.1".into(),
            platform: "windows".into(),
            include_prerelease: false,
            pinned_version: Some("0.1.1".into()),
            versions_dir: Some(versions_dir.clone()),
            api_url_override: None,
        },
        &online_feed,
    )
    .unwrap();
    assert!(catalog.ok);
    assert!(!catalog.offline_fallback);
    assert_eq!(catalog.latest_version.as_deref(), Some("0.1.2"));
    assert_eq!(catalog.pinned_version.as_deref(), Some("0.1.1"));
    let vers: Vec<&str> = catalog.entries.iter().map(|e| e.version.as_str()).collect();
    assert_eq!(vers, vec!["0.1.2", "0.1.1", "0.1.0"]);
    assert!(catalog.entries[0].is_latest);
    assert!(!catalog.entries[0].cached_locally);
    assert!(catalog.entries[0].mod_asset.is_some());
    assert!(catalog.entries[1].is_current);
    assert!(catalog.entries[1].is_pinned);
    assert!(catalog.entries[1].cached_locally);
    assert!(catalog.entries[2].cached_locally);
    assert!(catalog.entries[2].asset.is_none());

    // 3. check_for_update reports suppressed_by_pin + cached_versions + mod_asset
    let chk = check_for_update(
        &UpdateCheckOptions {
            current_version: "0.1.1".into(),
            platform: "windows".into(),
            include_prerelease: false,
            pinned_version: Some("v0.1.1".into()),
            versions_dir: Some(versions_dir.clone()),
            api_url_override: None,
        },
        &online_feed,
    )
    .unwrap();
    assert!(chk.update_available);
    assert_eq!(chk.latest_version.as_deref(), Some("0.1.2"));
    assert_eq!(chk.pinned_version.as_deref(), Some("0.1.1"));
    assert!(chk.suppressed_by_pin);
    assert_eq!(chk.cached_versions, vec!["0.1.1", "0.1.0"]);
    assert_eq!(chk.mod_asset.as_ref().unwrap().name, "Hades2Together-Mod-v0.1.2.zip");

    // 4. Offline fallback when network fails but local versions_dir has cached snapshots
    let offline_feed = StaticFeed(Err("DNS lookup failed".into()));
    let offline_cat = list_releases(
        &ReleaseListOptions {
            current_version: "0.1.2".into(),
            platform: "windows".into(),
            include_prerelease: false,
            pinned_version: None,
            versions_dir: Some(versions_dir),
            api_url_override: None,
        },
        &offline_feed,
    )
    .unwrap();
    assert!(offline_cat.ok);
    assert!(offline_cat.offline_fallback);
    assert!(offline_cat.warning.as_deref().unwrap().contains("DNS"));
    let off_vers: Vec<&str> = offline_cat.entries.iter().map(|e| e.version.as_str()).collect();
    assert_eq!(off_vers, vec!["0.1.1", "0.1.0"]);

    // 5. Network failure with empty local cache still returns Network error
    let empty_versions = tmp.path().join("empty_versions");
    let net_err = list_releases(
        &ReleaseListOptions {
            current_version: "0.1.2".into(),
            platform: "windows".into(),
            include_prerelease: false,
            pinned_version: None,
            versions_dir: Some(empty_versions),
            api_url_override: None,
        },
        &offline_feed,
    )
    .unwrap_err();
    assert_eq!(net_err.exit_code(), ExitCode::BridgeError);
}

#[test]
fn d127_backup_prune_protection_and_arbitrary_switch_offline_rollback() {
    use h2t_core::update::{
        apply_update, backup_current_install_with_target, resolve_rollback_target,
        scan_cached_versions, ReleaseFeedAsset, ReleaseFeedEntry, ReleaseFeedFetcher,
        ReleaseListOptions, UpdateApplyOptions, VersionBackupManifest, VERSION_MANIFEST_FILE,
    };
    use sha2::{Digest, Sha256};
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Feed(Result<Vec<ReleaseFeedEntry>, String>);
    impl ReleaseFeedFetcher for Feed {
        fn fetch_releases(&self, _api_url: &str) -> Result<Vec<ReleaseFeedEntry>, String> {
            self.0.clone()
        }
    }

    struct MockDl {
        calls: AtomicUsize,
        result: Result<DownloadOutcome, String>,
    }
    impl RuntimeDownloader for MockDl {
        fn download(&self, _url: &str) -> Result<DownloadOutcome, String> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.result.clone()
        }
    }

    let tmp = tempdir().unwrap();
    let versions_dir = tmp.path().join("versions");
    let install_dir = tmp.path().join("install");
    let stage_dir = tmp.path().join("updates");

    // 1. Seed install_dir with files + hidden temp backup dir (which must be skipped)
    fs::create_dir_all(install_dir.join(".h2t-update-backup")).unwrap();
    fs::write(install_dir.join(".h2t-update-backup").join("stale.bin"), b"skip-me").unwrap();
    fs::write(install_dir.join("h2t-launcher.exe"), b"launcher-v010").unwrap();
    fs::write(install_dir.join("h2t.exe"), b"cli-v010").unwrap();

    let bak_010 = backup_current_install_with_target(
        &install_dir,
        &versions_dir,
        "0.1.0",
        5,
        None,
        None,
    )
    .unwrap()
    .unwrap();
    assert!(bak_010.join("h2t-launcher.exe").is_file());
    assert!(!bak_010.join(".h2t-update-backup").exists());
    let manifest_raw = fs::read_to_string(bak_010.join(VERSION_MANIFEST_FILE)).unwrap();
    let manifest: VersionBackupManifest = serde_json::from_str(&manifest_raw).unwrap();
    assert_eq!(manifest.version, "0.1.0");
    assert_eq!(manifest.files.len(), 2);

    // 2. Prune protection: max_cached=2 must NEVER delete current, target, or pinned
    for (ver, content) in [("0.1.1", b"v011" as &[u8]), ("0.1.2", b"v012"), ("0.1.3", b"v013")] {
        fs::write(install_dir.join("h2t-launcher.exe"), content).unwrap();
        backup_current_install_with_target(&install_dir, &versions_dir, ver, 10, None, None)
            .unwrap();
    }
    fs::write(install_dir.join("h2t-launcher.exe"), b"v014").unwrap();
    backup_current_install_with_target(
        &install_dir,
        &versions_dir,
        "0.1.4",
        2,
        Some("0.1.0"), // pinned
        Some("0.1.1"), // target
    )
    .unwrap();
    let kept: Vec<String> = scan_cached_versions(&versions_dir)
        .unwrap()
        .into_iter()
        .map(|e| e.version)
        .collect();
    assert!(kept.contains(&"0.1.4".to_string()), "current must be kept: {kept:?}");
    assert!(kept.contains(&"0.1.0".to_string()), "pinned must be kept: {kept:?}");
    assert!(kept.contains(&"0.1.1".to_string()), "target must be kept: {kept:?}");
    assert_eq!(kept.len(), 3, "unprotected v0.1.2 and v0.1.3 should be pruned: {kept:?}");

    // 3. Offline rollback from v0.1.4 -> resolves v0.1.1 (strictly older newest cached) with broken network
    let broken_feed = Feed(Err("offline".into()));
    let broken_dl = MockDl {
        calls: AtomicUsize::new(0),
        result: Err("offline".into()),
    };
    let rb_target = resolve_rollback_target(
        &ReleaseListOptions {
            current_version: "0.1.4".into(),
            platform: "windows".into(),
            include_prerelease: false,
            pinned_version: Some("0.1.0".into()),
            versions_dir: Some(versions_dir.clone()),
            api_url_override: None,
        },
        &broken_feed,
    )
    .unwrap();
    assert_eq!(rb_target.version, "0.1.1");
    assert_eq!(rb_target.source, "local_cache");
    assert!(rb_target.cached_locally);

    // Without --yes -> exit 5, zero writes
    let rb_unconfirmed = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.4".into(),
            platform: "windows".into(),
            yes: false,
            dry_run: false,
            staging_dir: stage_dir.clone(),
            install_dir: install_dir.clone(),
            target_version: Some(rb_target.version.clone()),
            versions_dir: Some(versions_dir.clone()),
            ..UpdateApplyOptions::default()
        },
        &broken_feed,
        &broken_dl,
    )
    .unwrap();
    assert_eq!(rb_unconfirmed.status, "awaiting_confirmation");
    assert_eq!(rb_unconfirmed.exit_code, ExitCode::AwaitingConfirmation.as_i32());
    assert_eq!(rb_unconfirmed.direction, "downgrade");
    assert_eq!(rb_unconfirmed.source, "local_cache");
    assert_eq!(broken_dl.calls.load(Ordering::SeqCst), 0);

    // With --yes (offline!) -> restores v0.1.1 from local_cache, backs up v0.1.4, stages handoff
    let rb_staged = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.4".into(),
            platform: "windows".into(),
            yes: true,
            dry_run: false,
            staging_dir: stage_dir.clone(),
            install_dir: install_dir.clone(),
            target_version: Some("0.1.1".into()),
            versions_dir: Some(versions_dir.clone()),
            pinned_version: Some("0.1.0".into()),
            ..UpdateApplyOptions::default()
        },
        &broken_feed,
        &broken_dl,
    )
    .unwrap();
    assert!(rb_staged.ok);
    assert_eq!(rb_staged.status, "staged");
    assert_eq!(rb_staged.direction, "downgrade");
    assert_eq!(rb_staged.source, "local_cache");
    assert!(!rb_staged.downloaded);
    assert_eq!(broken_dl.calls.load(Ordering::SeqCst), 0);
    assert!(rb_staged.backup_dir.is_some());
    let ext = rb_staged.extracted_dir.as_ref().unwrap();
    assert_eq!(fs::read(ext.join("h2t-launcher.exe")).unwrap(), b"v011");
    assert!(!ext.join(VERSION_MANIFEST_FILE).exists(), "manifest.json must not leak into install payload");
    assert!(rb_staged.handoff_script.as_ref().unwrap().is_file());

    // 4. Tampered local cache file -> SecurityRefusal (cached_sha256_mismatch)
    fs::write(versions_dir.join("v0.1.0").join("h2t-launcher.exe"), b"TAMPERED").unwrap();
    let tamper_err = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.4".into(),
            platform: "windows".into(),
            yes: true,
            dry_run: false,
            staging_dir: stage_dir.clone(),
            install_dir: install_dir.clone(),
            target_version: Some("0.1.0".into()),
            versions_dir: Some(versions_dir.clone()),
            ..UpdateApplyOptions::default()
        },
        &broken_feed,
        &broken_dl,
    )
    .unwrap_err();
    assert_eq!(tamper_err.exit_code(), ExitCode::SecurityRefusal);
    assert_eq!(tamper_err.code_str(), "cached_sha256_mismatch");

    // 5. Same version without force -> noop; explicit prerelease target -> matches even if include_prerelease=false
    let noop = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.4".into(),
            platform: "windows".into(),
            yes: true,
            dry_run: false,
            force: false,
            staging_dir: stage_dir.clone(),
            install_dir: install_dir.clone(),
            target_version: Some("0.1.4".into()),
            versions_dir: Some(versions_dir.clone()),
            ..UpdateApplyOptions::default()
        },
        &broken_feed,
        &broken_dl,
    )
    .unwrap();
    assert_eq!(noop.status, "up_to_date");
    assert_eq!(noop.direction, "noop");

    let mut pre_zip = Cursor::new(Vec::new());
    {
        let mut zw = zip::ZipWriter::new(&mut pre_zip);
        zw.start_file("h2t-launcher.exe", SimpleFileOptions::default()).unwrap();
        zw.write_all(b"launcher-rc1").unwrap();
        zw.finish().unwrap();
    }
    let pre_bytes = pre_zip.into_inner();
    let pre_sha = hex::encode(Sha256::digest(&pre_bytes));
    let pre_feed = Feed(Ok(vec![ReleaseFeedEntry {
        tag_name: "v0.3.0-rc.1".into(),
        name: Some("v0.3.0-rc.1".into()),
        draft: false,
        prerelease: true,
        html_url: Some("https://github.com/MuGdxy/Hades2Together/releases/tag/v0.3.0-rc.1".into()),
        published_at: Some("2026-12-06T00:00:00Z".into()),
        body: Some("RC".into()),
        assets: vec![ReleaseFeedAsset {
            name: "Hades2Together-Launcher-v0.3.0-rc.1-win64.zip".into(),
            state: "uploaded".into(),
            size: pre_bytes.len() as u64,
            browser_download_url: "https://github.com/MuGdxy/Hades2Together/releases/download/v0.3.0-rc.1/Hades2Together-Launcher-v0.3.0-rc.1-win64.zip".into(),
        }],
    }]));
    let pre_dl = MockDl {
        calls: AtomicUsize::new(0),
        result: Ok(DownloadOutcome {
            status_code: 200,
            content_type: "application/zip".into(),
            bytes: pre_bytes,
        }),
    };
    let pre_staged = apply_update(
        &UpdateApplyOptions {
            current_version: "0.1.4".into(),
            platform: "windows".into(),
            include_prerelease: false,
            yes: true,
            dry_run: false,
            staging_dir: stage_dir.clone(),
            install_dir: install_dir.clone(),
            target_version: Some("v0.3.0-rc.1".into()),
            versions_dir: Some(versions_dir.clone()),
            expected_sha256: Some(pre_sha),
            ..UpdateApplyOptions::default()
        },
        &pre_feed,
        &pre_dl,
    )
    .unwrap();
    assert!(pre_staged.ok);
    assert_eq!(pre_staged.direction, "upgrade");
    assert_eq!(pre_staged.source, "remote_release");
    assert_eq!(pre_staged.target_version.as_deref(), Some("0.3.0-rc.1"));

    // 6. no_rollback_target when no older version exists
    let empty_vers = tmp.path().join("no_older");
    let no_rb = resolve_rollback_target(
        &ReleaseListOptions {
            current_version: "0.1.0".into(),
            platform: "windows".into(),
            include_prerelease: false,
            pinned_version: None,
            versions_dir: Some(empty_vers),
            api_url_override: None,
        },
        &pre_feed,
    )
    .unwrap_err();
    assert_eq!(no_rb.exit_code(), ExitCode::ValidationError);
    assert_eq!(no_rb.code_str(), "no_rollback_target");

    // 7. Saved Games guard on versions_dir
    let sg_vers = tmp.path().join("Saved Games").join("Hades II").join("versions");
    assert_eq!(
        scan_cached_versions(&sg_vers).unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );
}

#[test]
fn d129_readiness_check_isolated_assembly_lua_overrides_and_saved_games_guard() {
    use h2t_core::room::{
        assemble_launch_plan, check_launch_readiness, default_mod_search_dirs, escape_lua_string,
        prepare_isolated_instance, render_instance_config_lua, InstanceConfigOverrides,
    };

    let tmp = tempdir().unwrap();
    let game_root = tmp.path().join("FakeSteam").join("Hades II");
    let ship_dir = game_root.join("Ship");
    let content_dir = game_root.join("Content");
    let config_dir = tmp.path().join("launcher_cfg");
    let work_dir = config_dir.join("runtime");

    fs::create_dir_all(content_dir.join("Maps")).unwrap();
    fs::write(content_dir.join("Maps").join("F_Opening01.map_text"), b"map-data").unwrap();
    fs::create_dir_all(
        ship_dir
            .join("ReturnOfModding")
            .join("plugins")
            .join("LuaENVY-ENVY"),
    )
    .unwrap();
    fs::write(ship_dir.join("Hades2.exe"), b"MZ-FAKE-HADES2").unwrap();
    fs::write(ship_dir.join("steam_api64.dll"), b"MZ-STEAM").unwrap();
    fs::write(
        ship_dir
            .join("ReturnOfModding")
            .join("plugins")
            .join("LuaENVY-ENVY")
            .join("main.lua"),
        b"return {}",
    )
    .unwrap();

    // 1. Missing d3d12.dll and Mod -> readiness false with actionable issues
    let search_dirs = default_mod_search_dirs(None, &config_dir, None, &ship_dir);
    let not_ready = check_launch_readiness(&ship_dir, &work_dir, &search_dirs).unwrap();
    assert!(!not_ready.ready);
    assert!(not_ready.game_exe_found);
    assert!(not_ready.game_content_found);
    assert!(!not_ready.loader_dll_found);
    assert!(not_ready.mod_source.is_none());
    let codes: Vec<&str> = not_ready.issues.iter().map(|i| i.code.as_str()).collect();
    assert!(codes.contains(&"loader_dll_missing"));
    assert!(codes.contains(&"mod_source_missing"));

    // 2. Stage Mod + d3d12.dll in `<config_dir>/mod-cache/v0.1.2/` (without touching retail Ship!)
    let cached_mod_root = config_dir.join("mod-cache").join("v0.1.2");
    let cached_plugin = cached_mod_root
        .join("Ship")
        .join("ReturnOfModding")
        .join("plugins")
        .join("MuGdxy-Hades2Together");
    fs::create_dir_all(cached_plugin.join("authority")).unwrap();
    fs::write(cached_mod_root.join("Ship").join("d3d12.dll"), b"MZ-LOADER-DLL").unwrap();
    fs::write(cached_plugin.join("main.lua"), b"-- main\n").unwrap();
    fs::write(
        cached_plugin.join("config.lua"),
        "local cfg = { role = \"play\", playerPort = 27780 }\nreturn setmetatable(cfg, { __index = { KEYS = { reload = {} } } })\n",
    )
    .unwrap();
    fs::write(cached_plugin.join("authority").join("server.lua"), b"return {}\n").unwrap();

    let ready = check_launch_readiness(&ship_dir, &work_dir, &search_dirs).unwrap();
    assert!(ready.ready, "expected ready, got issues: {:?}", ready.issues);
    assert!(ready.loader_dll_found);
    assert_eq!(ready.mod_source.as_deref(), Some(cached_plugin.as_path()));
    assert!(!ship_dir.join("d3d12.dll").exists(), "retail Ship must stay untouched");

    // 3. Lua string escaping & config rendering preserves metatable wrapper (and strips UTF-8 BOM)
    assert_eq!(escape_lua_string("A\"B\\C\nD"), "A\\\"B\\\\C\\nD");
    let rendered = render_instance_config_lua(
        "\u{feff}local cfg = { role = \"play\" }\nreturn cfg\n",
        &InstanceConfigOverrides {
            role: "serve".into(),
            player_name: "Host \"One\"\\Test".into(),
            player_port: 27790,
            bind_address: "0.0.0.0".into(),
            server_address: "127.0.0.1".into(),
            transport: "tcp".into(),
            steam_enabled: false,
            steam_host_id: None,
            steam_auto_lobby: false,
            web_enabled: true,
            web_bind: "127.0.0.1".into(),
            web_port: 27791,
            max_players: 4,
            h2t_save_dir: Some(PathBuf::from(r"C:\Temp\H2T\Save")),
            headless_audio_stub: true,
            ai_companion: false,
            ai_preset: None,
            ai_preferred_range: None,
            ai_primary_skill: None,
            agent_bridge_dir: None,
        },
    );
    assert!(rendered.starts_with("local config = (function()\n"));
    assert!(
        !rendered.contains('\u{feff}'),
        "rendered config.lua must strip leading UTF-8 BOM before wrapping in IIFE"
    );
    assert!(rendered.contains("config.role = \"serve\"\n"));
    assert!(rendered.contains("config.playerName = \"Host \\\"One\\\"\\\\Test\"\n"));
    assert!(rendered.contains("config.playerPort = 27790\n"));
    assert!(rendered.contains("config.webPort = 27791\n"));
    assert!(rendered.contains("config.h2tSaveDir = \"C:\\\\Temp\\\\H2T\\\\Save\"\n"));
    assert!(rendered.ends_with("return config\n"));

    // 4. Assemble full host plan (authority + client-host) into isolated directories
    let host_opts = HostOptions {
        mode: ConnectionMode::Lan,
        ship_dir: ship_dir.clone(),
        work_dir: work_dir.clone(),
        player_port: 27790,
        web_bind: "127.0.0.1".into(),
        web_port: 27791,
        max_players: 4,
        with_client: true,
        with_ai_client: false,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".into(),
        lan_host: "127.0.0.1".into(),
        save_id: None,
        save_name: None,
        h2t_save_dir: None,
        boot_map: None,
        language: None,
        dry_run: false,
    };
    let raw_plan = plan_host(&host_opts).unwrap();
    let (assembled, prepared) = assemble_launch_plan(
        &raw_plan,
        &ready,
        "Melinoe\"Coop",
        27790,
        "0.0.0.0",
        "127.0.0.1",
        "127.0.0.1",
        27791,
        4,
        None,
    )
    .unwrap();

    assert!(!assembled.dry_run);
    assert_eq!(prepared.len(), 2);
    assert_eq!(prepared[0].role_dir_name, "authority");
    assert_eq!(prepared[1].role_dir_name, "client-host");
    assert!(prepared[0].content_linked);
    assert!(prepared[1].content_linked);
    assert_eq!(
        fs::read(prepared[0].content_dir.join("Maps").join("F_Opening01.map_text")).unwrap(),
        b"map-data"
    );
    assert!(prepared[0].ship_dir.join("d3d12.dll").is_file());
    assert_eq!(
        fs::read_to_string(prepared[0].ship_dir.join("steam_appid.txt")).unwrap().trim(),
        "1145350"
    );
    assert!(assembled.processes[0].args.iter().any(|a| a == "/DirectLoad=F_Opening01"));
    assert!(assembled.processes[0].args.iter().any(|a| a == "/DirectLoadShell=false"));
    assert!(assembled.processes[0].args.iter().any(|a| a == "/AutoAdvanceNarration=true"));
    assert!(prepared[0].plugin_dir.join("authority").join("server.lua").is_file());
    assert!(prepared[0]
        .ship_dir
        .join("ReturnOfModding")
        .join("plugins")
        .join("LuaENVY-ENVY")
        .join("main.lua")
        .is_file());

    let auth_cfg = fs::read_to_string(&prepared[0].config_lua_path).unwrap();
    assert!(auth_cfg.contains("config.role = \"serve\""));

    // Verify H6 mutex isolation, ReturnOfModding loader env, and H1+H2 (H3/H4/H5=0) headless contract
    let auth_env = &assembled.processes[0].env;
    let client_env = &assembled.processes[1].env;
    assert_eq!(auth_env.get("H2T_INSTANCE_ID").map(String::as_str), Some("authority"));
    assert_eq!(client_env.get("H2T_INSTANCE_ID").map(String::as_str), Some("client-host"));
    assert_eq!(auth_env.get("rom_enabled").map(String::as_str), Some("true"));
    assert_eq!(client_env.get("rom_enabled").map(String::as_str), Some("true"));
    assert_eq!(
        auth_env.get("rom_modding_root_folder").map(String::as_str),
        Some(prepared[0].ship_dir.to_string_lossy().as_ref())
    );
    assert_eq!(
        client_env.get("rom_modding_root_folder").map(String::as_str),
        Some(prepared[1].ship_dir.to_string_lossy().as_ref())
    );
    assert_eq!(auth_env.get("H2T_HEADLESS_NULL_RENDER").map(String::as_str), Some("0"));
    assert_eq!(auth_env.get("H2T_HEADLESS_NULL_TEXTURE").map(String::as_str), Some("0"));
    assert_eq!(auth_env.get("H2T_HEADLESS_APP_UPDATE_PUMP").map(String::as_str), Some("0"));
    assert_eq!(client_env.get("H2T_HEADLESS").map(String::as_str), Some("0"));
    assert!(auth_cfg.contains("config.webEnabled = true"));
    let client_cfg = fs::read_to_string(&prepared[1].config_lua_path).unwrap();
    assert!(client_cfg.contains("config.role = \"play\""));
    assert!(client_cfg.contains("config.playerName = \"Melinoe\\\"Coop\""));
    assert!(client_cfg.contains("config.webEnabled = false"));

    assert_eq!(assembled.processes[0].executable, prepared[0].executable);
    assert_eq!(assembled.processes[1].executable, prepared[1].executable);
    assert!(prepared[0].saved_games_dir.is_dir());
    assert!(prepared[0].saved_games_dir.ends_with("SavedGames"));
    assert!(prepared[0].saved_games_dir.join("Hades II").is_dir());

    // Re-running prepare_isolated_instance reuses existing Content junction cleanly
    let re_prepared = prepare_isolated_instance(
        &ship_dir,
        &work_dir,
        "authority",
        &cached_plugin,
        ready.loader_dll_source.as_deref(),
        &InstanceConfigOverrides {
            role: "serve".into(),
            player_name: "Server".into(),
            player_port: 27790,
            bind_address: "127.0.0.1".into(),
            server_address: "127.0.0.1".into(),
            transport: "tcp".into(),
            steam_enabled: false,
            steam_host_id: None,
            steam_auto_lobby: false,
            web_enabled: true,
            web_bind: "127.0.0.1".into(),
            web_port: 27791,
            max_players: 4,
            h2t_save_dir: None,
            headless_audio_stub: true,
            ai_companion: false,
            ai_preset: None,
            ai_preferred_range: None,
            ai_primary_skill: None,
            agent_bridge_dir: None,
        },
    )
    .unwrap();
    assert!(re_prepared.content_linked);

    // 5. Hard guards: refuse Saved Games\Hades II and unsafe role names
    let sg_work = tmp.path().join("Saved Games").join("Hades II").join("runtime");
    assert_eq!(
        check_launch_readiness(&ship_dir, &sg_work, &search_dirs)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    let bad_role = prepare_isolated_instance(
        &ship_dir,
        &work_dir,
        "../escape",
        &cached_plugin,
        None,
        &InstanceConfigOverrides {
            role: "play".into(),
            player_name: "X".into(),
            player_port: 27780,
            bind_address: "127.0.0.1".into(),
            server_address: "127.0.0.1".into(),
            transport: "tcp".into(),
            steam_enabled: false,
            steam_host_id: None,
            steam_auto_lobby: false,
            web_enabled: false,
            web_bind: "127.0.0.1".into(),
            web_port: 27781,
            max_players: 4,
            h2t_save_dir: None,
            headless_audio_stub: false,
            ai_companion: false,
            ai_preset: None,
            ai_preferred_range: None,
            ai_primary_skill: None,
            agent_bridge_dir: None,
        },
    )
    .unwrap_err();
    assert_eq!(bad_role.exit_code(), ExitCode::ValidationError);
}

#[test]
fn d129_real_process_spawn_poll_and_stop_lifecycle() {
    use std::time::Duration;
    use h2t_core::room::{
        spawn_launch_plan_with_delay, LaunchPlan, ProcessLaunchSpec,
    };

    let tmp = tempdir().unwrap();
    let logs_dir = tmp.path().join("logs");

    // 1. Refuse dry_run=true
    let dry_plan = LaunchPlan {
        action: "host".into(),
        mode: ConnectionMode::Lan,
        dry_run: true,
        with_client: false,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![],
    };
    assert_eq!(
        spawn_launch_plan_with_delay(&dry_plan, &logs_dir, Duration::ZERO)
            .unwrap_err()
            .code_str(),
        "dry_run_cannot_spawn"
    );

    // 2. Refuse Saved Games logs_dir
    let sg_logs = tmp.path().join("Saved Games").join("Hades II").join("logs");
    let missing_plan = LaunchPlan {
        action: "host".into(),
        mode: ConnectionMode::Lan,
        dry_run: false,
        with_client: false,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![ProcessLaunchSpec {
            role: "authority".into(),
            label: "Missing".into(),
            executable: tmp.path().join("does-not-exist.exe"),
            args: vec![],
            env: BTreeMap::new(),
            command_line_preview: "missing".into(),
        }],
    };
    assert_eq!(
        spawn_launch_plan_with_delay(&missing_plan, &sg_logs, Duration::ZERO)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        spawn_launch_plan_with_delay(&missing_plan, &logs_dir, Duration::ZERO)
            .unwrap_err()
            .exit_code(),
        ExitCode::NotFound
    );

    // 3. Spawn a real lightweight child process, poll status, then stop_all cleanly
    #[cfg(target_os = "windows")]
    let (exe, args) = (
        PathBuf::from(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"),
        vec![
            "-NoProfile".to_string(),
            "-Command".to_string(),
            "Write-Output 'h2t-spawn-ok'; Start-Sleep -Seconds 30".to_string(),
        ],
    );
    #[cfg(not(target_os = "windows"))]
    let (exe, args) = (
        PathBuf::from("/bin/sh"),
        vec![
            "-c".to_string(),
            "echo h2t-spawn-ok; sleep 30".to_string(),
        ],
    );

    let live_plan = LaunchPlan {
        action: "host".into(),
        mode: ConnectionMode::Lan,
        dry_run: false,
        with_client: false,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![ProcessLaunchSpec {
            role: "authority".into(),
            label: "Test Sleeper".into(),
            executable: exe,
            args,
            env: BTreeMap::new(),
            command_line_preview: "sleeper".into(),
        }],
    };

    let mut session =
        spawn_launch_plan_with_delay(&live_plan, &logs_dir, Duration::ZERO).unwrap();
    let active_report = session.poll_status();
    assert!(active_report.active);
    assert_eq!(active_report.running_count, 1);
    assert_eq!(active_report.processes.len(), 1);
    assert!(active_report.processes[0].pid > 0);
    assert!(active_report.processes[0].alive);
    assert!(active_report.processes[0].log_path.is_file());

    let stopped_report = session.stop_all();
    assert!(!stopped_report.active);
    assert_eq!(stopped_report.running_count, 0);
    assert!(!stopped_report.processes[0].alive);
}

#[test]
fn d129_update_setup_exe_matching_handoff_registry_sync_and_mod_install() {
    use sha2::{Digest, Sha256};
    use h2t_core::room::check_launch_readiness;
    use h2t_core::update::{
        install_mod_from_release, select_launcher_asset, write_handoff_script_with_version,
        ModInstallOptions, ReleaseFeedAsset, ReleaseFeedEntry, ReleaseFeedFetcher,
    };

    // 1. select_launcher_asset on Windows: zip (100) beats setup.exe (80), setup.exe patterns match
    let assets_both = vec![
        ReleaseFeedAsset {
            name: "Hades2Together-Setup-v0.1.3.exe".into(),
            state: "uploaded".into(),
            size: 12_000_000,
            browser_download_url: "https://github.com/MuGdxy/Hades2Together/releases/download/v0.1.3/Hades2Together-Setup-v0.1.3.exe".into(),
        },
        ReleaseFeedAsset {
            name: "Hades2Together-Launcher-v0.1.3-win64.zip".into(),
            state: "uploaded".into(),
            size: 9_000_000,
            browser_download_url: "https://github.com/MuGdxy/Hades2Together/releases/download/v0.1.3/Hades2Together-Launcher-v0.1.3-win64.zip".into(),
        },
    ];
    let picked = select_launcher_asset(&assets_both, "windows").unwrap();
    assert_eq!(picked.name, "Hades2Together-Launcher-v0.1.3-win64.zip");

    let assets_setup_only = vec![ReleaseFeedAsset {
        name: "Hades2Together_0.1.3_x64-setup.exe".into(),
        state: "uploaded".into(),
        size: 12_000_000,
        browser_download_url: "https://github.com/MuGdxy/Hades2Together/releases/download/v0.1.3/Hades2Together_0.1.3_x64-setup.exe".into(),
    }];
    let picked_setup = select_launcher_asset(&assets_setup_only, "windows").unwrap();
    assert_eq!(picked_setup.name, "Hades2Together_0.1.3_x64-setup.exe");

    // 2. write_handoff_script_with_version syncs HKCU NSIS Uninstall DisplayVersion silently
    let tmp = tempdir().unwrap();
    let script_path = write_handoff_script_with_version(
        &tmp.path().join("stage"),
        "windows",
        &tmp.path().join("payload"),
        &tmp.path().join("install"),
        Some(1234),
        true,
        Some("0.1.3"),
    )
    .unwrap();
    let script = fs::read_to_string(&script_path).unwrap();
    assert!(script.contains("$TargetVersion = '0.1.3'"));
    assert!(script.contains(r"HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Hades2Together"));
    assert!(script.contains("DisplayVersion"));

    // 3. install_mod_from_release downloads, checks SHA-256, extracts to mod-cache/v<ver>/
    let mut mod_zip = Cursor::new(Vec::new());
    {
        let mut zw = zip::ZipWriter::new(&mut mod_zip);
        zw.start_file("Ship/d3d12.dll", SimpleFileOptions::default()).unwrap();
        zw.write_all(b"MZ-MOD-LOADER").unwrap();
        zw.start_file(
            "Ship/ReturnOfModding/plugins/MuGdxy-Hades2Together/main.lua",
            SimpleFileOptions::default(),
        )
        .unwrap();
        zw.write_all(b"-- main\n").unwrap();
        zw.start_file(
            "Ship/ReturnOfModding/plugins/MuGdxy-Hades2Together/config.lua",
            SimpleFileOptions::default(),
        )
        .unwrap();
        zw.write_all(b"return { role = 'play' }\n").unwrap();
        zw.finish().unwrap();
    }
    let mod_zip_bytes = mod_zip.into_inner();
    let mod_sha = hex::encode(Sha256::digest(&mod_zip_bytes));

    struct StaticFeed(Vec<ReleaseFeedEntry>);
    impl ReleaseFeedFetcher for StaticFeed {
        fn fetch_releases(&self, _api_url: &str) -> Result<Vec<ReleaseFeedEntry>, String> {
            Ok(self.0.clone())
        }
    }
    struct MapDl(BTreeMap<String, Vec<u8>>);
    impl RuntimeDownloader for MapDl {
        fn download(&self, url: &str) -> Result<DownloadOutcome, String> {
            self.0
                .get(url)
                .map(|b| DownloadOutcome {
                    status_code: 200,
                    content_type: "application/octet-stream".into(),
                    bytes: b.clone(),
                })
                .ok_or_else(|| format!("404 {url}"))
        }
    }

    let mod_url = "https://github.com/MuGdxy/Hades2Together/releases/download/v0.1.2/Hades2Together-Mod-v0.1.2.zip";
    let sha_url = "https://github.com/MuGdxy/Hades2Together/releases/download/v0.1.2/Hades2Together-Mod-v0.1.2.zip.sha256";
    let feed = StaticFeed(vec![ReleaseFeedEntry {
        tag_name: "v0.1.2".into(),
        name: Some("v0.1.2".into()),
        draft: false,
        prerelease: false,
        html_url: Some("https://github.com/MuGdxy/Hades2Together/releases/tag/v0.1.2".into()),
        published_at: Some("2026-12-04T00:00:00Z".into()),
        body: Some("Mod".into()),
        assets: vec![
            ReleaseFeedAsset {
                name: "Hades2Together-Mod-v0.1.2.zip".into(),
                state: "uploaded".into(),
                size: mod_zip_bytes.len() as u64,
                browser_download_url: mod_url.into(),
            },
            ReleaseFeedAsset {
                name: "Hades2Together-Mod-v0.1.2.zip.sha256".into(),
                state: "uploaded".into(),
                size: 128,
                browser_download_url: sha_url.into(),
            },
        ],
    }]);
    let mut dl_map = BTreeMap::new();
    dl_map.insert(mod_url.to_string(), mod_zip_bytes);
    dl_map.insert(
        sha_url.to_string(),
        format!("{mod_sha}  Hades2Together-Mod-v0.1.2.zip\n").into_bytes(),
    );
    let dl = MapDl(dl_map);

    let mod_cache = tmp.path().join("mod-cache");
    // Missing yes -> awaiting_confirmation (exit 5)
    let awaiting = install_mod_from_release(
        &ModInstallOptions {
            target_version: Some("0.1.2".into()),
            include_prerelease: false,
            yes: false,
            mod_cache_dir: mod_cache.clone(),
            expected_sha256: None,
            api_url_override: None,
        },
        &feed,
        &dl,
    )
    .unwrap();
    assert_eq!(awaiting.status, "awaiting_confirmation");
    assert_eq!(awaiting.exit_code, ExitCode::AwaitingConfirmation.as_i32());

    // Wrong SHA-256 -> SecurityRefusal
    let bad_sha = install_mod_from_release(
        &ModInstallOptions {
            target_version: Some("0.1.2".into()),
            include_prerelease: false,
            yes: true,
            mod_cache_dir: mod_cache.clone(),
            expected_sha256: Some("0".repeat(64)),
            api_url_override: None,
        },
        &feed,
        &dl,
    )
    .unwrap_err();
    assert_eq!(bad_sha.exit_code(), ExitCode::SecurityRefusal);

    // Valid download & extraction
    let installed = install_mod_from_release(
        &ModInstallOptions {
            target_version: Some("0.1.2".into()),
            include_prerelease: false,
            yes: true,
            mod_cache_dir: mod_cache.clone(),
            expected_sha256: None,
            api_url_override: None,
        },
        &feed,
        &dl,
    )
    .unwrap();
    assert!(installed.ok);
    assert_eq!(installed.status, "installed");
    assert_eq!(installed.sha256.as_deref(), Some(mod_sha.as_str()));
    assert!(mod_cache.join("v0.1.2").is_dir());

    // Readiness check now discovers the newly installed Mod + d3d12.dll automatically!
    let fake_game = tmp.path().join("Hades II");
    fs::create_dir_all(fake_game.join("Ship")).unwrap();
    fs::create_dir_all(fake_game.join("Content")).unwrap();
    fs::write(fake_game.join("Ship").join("Hades2.exe"), b"MZ").unwrap();
    let ready = check_launch_readiness(
        &fake_game.join("Ship"),
        &tmp.path().join("runtime"),
        &[mod_cache],
    )
    .unwrap();
    assert!(ready.ready, "expected ready after mod install, got {:?}", ready.issues);
}

#[test]
fn d130_mock_auth_web_lobby_status_steam_actions_and_fallback() {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};
    use std::thread;
    use h2t_core::room::{poll_authority_lobby_status, send_authority_steam_action};

    #[derive(Clone)]
    struct MockState {
        status_json: String,
        steam_resp_json: String,
        recorded_requests: Vec<(String, String, String, String)>, // (req_line, origin, content_type, body)
    }

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");

    let status_with_steam = serde_json::json!({
        "role": "serve",
        "onlineCount": 2,
        "maxPlayers": 4,
        "steam": {
            "available": true,
            "state": "hosting",
            "lobbyId": "109775241000012345",
            "hostSteamId64": "76561198000012345",
            "user": {
                "name": "HostMelinoe",
                "steamId64": "76561198000012345"
            },
            "members": [
                { "name": "HostMelinoe", "steamId64": "76561198000012345", "owner": true },
                { "name": "FriendZagreus", "steamId64": "76561198000099999", "owner": false }
            ],
            "steamPeers": 1
        },
        "seats": [
            { "seat": 1, "name": "HostMelinoe", "online": true },
            { "seat": 2, "name": "FriendZagreus", "online": true },
            { "seat": 3, "name": "Melinoe-AI", "online": true },
            { "seat": 4, "name": "OfflineGhost", "online": false }
        ]
    })
    .to_string();

    let state = Arc::new(Mutex::new(MockState {
        status_json: status_with_steam,
        steam_resp_json: serde_json::json!({ "ok": true, "steam": { "state": "hosting" } })
            .to_string(),
        recorded_requests: Vec::new(),
    }));

    let server_state = Arc::clone(&state);
    let server_handle = thread::spawn(move || {
        // Serve 3 expected HTTP requests cleanly then exit.
        for _ in 0..3 {
            let (mut stream, _) = listener.accept().unwrap();
            let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(2)));
            let mut buf = Vec::new();
            let mut chunk = [0u8; 4096];
            let mut header_end = None;
            let mut content_len = 0usize;
            loop {
                let n = stream.read(&mut chunk).unwrap_or(0);
                if n == 0 {
                    break;
                }
                buf.extend_from_slice(&chunk[..n]);
                if header_end.is_none() {
                    if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        header_end = Some(pos + 4);
                        let hdr_str = String::from_utf8_lossy(&buf[..pos]);
                        for line in hdr_str.lines().skip(1) {
                            if let Some((k, v)) = line.split_once(':') {
                                if k.trim().eq_ignore_ascii_case("content-length") {
                                    content_len = v.trim().parse().unwrap_or(0);
                                }
                            }
                        }
                    }
                }
                if let Some(hend) = header_end {
                    if buf.len() >= hend + content_len {
                        break;
                    }
                }
            }

            let hend = header_end.unwrap_or(buf.len());
            let hdr_text = String::from_utf8_lossy(&buf[..hend]).to_string();
            let body_text = String::from_utf8_lossy(&buf[hend..]).to_string();
            let req_line = hdr_text.lines().next().unwrap_or("").to_string();
            let mut origin = String::new();
            let mut ct = String::new();
            for line in hdr_text.lines().skip(1) {
                if let Some((k, v)) = line.split_once(':') {
                    if k.trim().eq_ignore_ascii_case("origin") {
                        origin = v.trim().to_string();
                    } else if k.trim().eq_ignore_ascii_case("content-type") {
                        ct = v.trim().to_string();
                    }
                }
            }

            let (status_line, resp_body) = {
                let mut guard = server_state.lock().unwrap();
                guard
                    .recorded_requests
                    .push((req_line.clone(), origin.clone(), ct.clone(), body_text.clone()));
                if req_line.starts_with("GET /api/status ") {
                    ("HTTP/1.1 200 OK", guard.status_json.clone())
                } else if req_line.starts_with("POST /api/steam ") {
                    // Enforce same-origin Origin header matching src/authority/web.lua originAllowed!
                    let expected_origin = format!("http://{addr}");
                    if !origin.eq_ignore_ascii_case(&expected_origin) {
                        (
                            "HTTP/1.1 403 Forbidden",
                            r#"{"ok":false,"error":"cross-origin request forbidden"}"#.to_string(),
                        )
                    } else if !ct.to_ascii_lowercase().starts_with("application/json") {
                        (
                            "HTTP/1.1 415 Unsupported Media Type",
                            r#"{"ok":false,"error":"Content-Type must be application/json"}"#
                                .to_string(),
                        )
                    } else {
                        ("HTTP/1.1 200 OK", guard.steam_resp_json.clone())
                    }
                } else {
                    ("HTTP/1.1 404 Not Found", r#"{"ok":false}"#.to_string())
                }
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

    // 1. Poll live Steam lobby status -> parses Steam members + deduplicates seats + builds steam:// URI
    let live = poll_authority_lobby_status(
        &base_url,
        ConnectionMode::Steam,
        "192.168.1.50",
        27780,
        4,
        true,
        false,
    );
    assert!(live.reachable);
    assert!(live.authority_running);
    assert!(!live.game_client_running);
    assert!(live.steam_available);
    assert_eq!(live.steam_state, "hosting");
    assert_eq!(live.lobby_id.as_deref(), Some("109775241000012345"));
    assert_eq!(live.host_steam_id64.as_deref(), Some("76561198000012345"));
    assert_eq!(live.host_name.as_deref(), Some("HostMelinoe"));
    assert_eq!(
        live.invite_uri.as_deref(),
        Some("steam://joinlobby/1145350/109775241000012345/76561198000012345")
    );
    assert_eq!(
        live.h2t_uri.as_deref(),
        Some("h2t://join?mode=steam&lobby=109775241000012345&host=76561198000012345&vport=27780")
    );
    assert_eq!(live.max_players, 4);
    // Deduplicated: HostMelinoe (steam+seat1), FriendZagreus (steam+seat2), Melinoe-AI (seat3); OfflineGhost skipped!
    assert_eq!(live.member_count, 3);
    assert_eq!(live.members.len(), 3);
    assert_eq!(live.members[0].name, "HostMelinoe");
    assert!(live.members[0].is_owner);
    assert_eq!(live.members[0].kind, "host");
    assert_eq!(live.members[0].seat, Some(1));
    assert_eq!(live.members[1].name, "FriendZagreus");
    assert!(!live.members[1].is_owner);
    assert_eq!(live.members[1].kind, "friend");
    assert_eq!(live.members[1].seat, Some(2));
    assert_eq!(live.members[2].name, "Melinoe-AI");
    assert_eq!(live.members[2].kind, "ai");
    assert_eq!(live.members[2].seat, Some(3));

    // 2. POST /api/steam enforces action whitelist & sends same-origin Origin header
    let bad_action = send_authority_steam_action(&base_url, "drop_tables", None, None).unwrap_err();
    assert_eq!(bad_action.code_str(), "invalid_steam_action");
    assert_eq!(bad_action.exit_code(), ExitCode::ValidationError);

    let act_res =
        send_authority_steam_action(&base_url, "invite", Some(4), Some("friends_only")).unwrap();
    assert_eq!(act_res.get("ok").and_then(|v| v.as_bool()), Some(true));

    // 3. Steam unavailable graceful degradation -> falls back to h2t://join?mode=lan...
    {
        let mut guard = state.lock().unwrap();
        guard.status_json = serde_json::json!({
            "role": "serve",
            "onlineCount": 1,
            "maxPlayers": 3,
            "steam": {
                "available": false,
                "state": "unavailable",
                "members": []
            },
            "seats": [
                { "seat": 1, "name": "LanHost", "online": true }
            ]
        })
        .to_string();
    }
    let degraded = poll_authority_lobby_status(
        &base_url,
        ConnectionMode::Steam,
        "192.168.1.50",
        27780,
        3,
        true,
        true,
    );
    assert!(degraded.reachable);
    assert!(!degraded.steam_available);
    assert_eq!(degraded.steam_state, "unavailable");
    assert!(degraded.lobby_id.is_none());
    assert_eq!(
        degraded.invite_uri.as_deref(),
        Some("h2t://join?mode=lan&host=192.168.1.50&port=27780")
    );
    assert_eq!(
        degraded.h2t_uri.as_deref(),
        Some("h2t://join?mode=lan&host=192.168.1.50&port=27780")
    );
    assert_eq!(degraded.member_count, 1);
    assert_eq!(degraded.members[0].name, "LanHost");
    assert_eq!(degraded.members[0].kind, "player");
    assert!(degraded.game_client_running);

    server_handle.join().unwrap();

    // Verify Origin & JSON payload recorded on the POST /api/steam request
    let recorded = state.lock().unwrap().recorded_requests.clone();
    assert_eq!(recorded.len(), 3);
    assert!(recorded[1].0.starts_with("POST /api/steam "));
    assert_eq!(recorded[1].1, base_url);
    assert!(recorded[1].2.starts_with("application/json"));
    let parsed_body: serde_json::Value = serde_json::from_str(&recorded[1].3).unwrap();
    assert_eq!(parsed_body["action"], "invite");
    assert_eq!(parsed_body["maxPlayers"], 4);
    assert_eq!(parsed_body["lobbyType"], "friends_only");

    // 4. Unreachable authority -> graceful reachable=false without panic
    let closed_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let unused_port = closed_listener.local_addr().unwrap().port();
    drop(closed_listener);
    let booting = poll_authority_lobby_status(
        &format!("http://127.0.0.1:{unused_port}"),
        ConnectionMode::Steam,
        "127.0.0.1",
        27780,
        4,
        true,
        false,
    );
    assert!(!booting.reachable);
    assert!(booting.authority_running);
    assert!(booting.error.is_some());
    assert!(booting.invite_uri.is_none());
}

#[test]
fn d130_two_stage_lobby_plan_append_specs_and_stop_all() {
    use std::time::Duration;
    use h2t_core::room::{
        plan_lobby_client_processes, spawn_launch_plan_with_delay, LaunchPlan, ProcessLaunchSpec,
    };

    let tmp = tempdir().unwrap();
    let ship_dir = tmp.path().join("Hades II").join("Ship");
    let work_dir = tmp.path().join("runtime");
    let logs_dir = tmp.path().join("logs");

    // 1. plan_lobby_client_processes builds ONLY foreground client (+ optional AI) with live lobby ID
    let opts = HostOptions {
        mode: ConnectionMode::Steam,
        ship_dir: ship_dir.clone(),
        work_dir: work_dir.clone(),
        player_port: 27780,
        web_bind: "127.0.0.1".into(),
        web_port: 27781,
        max_players: 4,
        with_client: true,
        with_ai_client: true,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".into(),
        lan_host: "127.0.0.1".into(),
        save_id: None,
        save_name: None,
        h2t_save_dir: None,
        boot_map: None,
        language: None,
        dry_run: false,
    };
    let client_specs = plan_lobby_client_processes(&opts, Some("109775241000055555")).unwrap();
    assert_eq!(client_specs.len(), 2);
    assert_eq!(client_specs[0].role, "client");
    assert_eq!(client_specs[1].role, "ai_client");
    assert!(
        client_specs.iter().all(|s| s.role != "authority"),
        "stage 2 must never re-create authority"
    );
    assert!(client_specs[0]
        .args
        .windows(2)
        .any(|w| w[0] == "+connect_lobby" && w[1] == "109775241000055555"));
    assert_eq!(
        client_specs[0].env.get("H2T_STEAM_LOBBY_ID").map(String::as_str),
        Some("109775241000055555")
    );

    // Saved Games guard still enforced on plan_lobby_client_processes
    let mut bad_opts = opts.clone();
    bad_opts.work_dir = tmp.path().join("Saved Games").join("Hades II").join("runtime");
    assert_eq!(
        plan_lobby_client_processes(&bad_opts, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );

    // 2. Two-stage process lifecycle: Stage 1 authority -> Stage 2 append client -> stop_all kills both
    #[cfg(target_os = "windows")]
    let (exe, args) = (
        PathBuf::from(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"),
        vec![
            "-NoProfile".to_string(),
            "-Command".to_string(),
            "Start-Sleep -Seconds 30".to_string(),
        ],
    );
    #[cfg(not(target_os = "windows"))]
    let (exe, args) = (
        PathBuf::from("/bin/sh"),
        vec!["-c".to_string(), "sleep 30".to_string()],
    );

    let stage1_plan = LaunchPlan {
        action: "host".into(),
        mode: ConnectionMode::Steam,
        dry_run: false,
        with_client: false,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![ProcessLaunchSpec {
            role: "authority".into(),
            label: "Stage 1 Silent Authority".into(),
            executable: exe.clone(),
            args: args.clone(),
            env: BTreeMap::new(),
            command_line_preview: "authority".into(),
        }],
    };

    let mut session =
        spawn_launch_plan_with_delay(&stage1_plan, &logs_dir, Duration::ZERO).unwrap();
    assert!(session.has_alive_role("authority"));
    assert!(!session.has_alive_role("client"));
    let auth_pid = session.records()[0].pid;

    // Appending empty specs is rejected without disturbing authority
    assert_eq!(
        session.append_specs(&[]).unwrap_err().code_str(),
        "empty_launch_plan"
    );
    assert!(session.has_alive_role("authority"));

    // Stage 2: append foreground client without restarting authority
    let appended = session
        .append_specs(&[ProcessLaunchSpec {
            role: "client".into(),
            label: "Stage 2 Foreground Client".into(),
            executable: exe,
            args,
            env: BTreeMap::new(),
            command_line_preview: "client".into(),
        }])
        .unwrap();
    assert_eq!(appended.len(), 1);
    assert_eq!(appended[0].role, "client");
    assert!(appended[0].alive);
    assert_ne!(appended[0].pid, auth_pid);

    assert!(session.has_alive_role("authority"));
    assert!(session.has_alive_role("client"));
    let mid_status = session.poll_status();
    assert!(mid_status.active);
    assert_eq!(mid_status.running_count, 2);
    assert_eq!(mid_status.processes.len(), 2);
    assert_eq!(mid_status.processes[0].pid, auth_pid);
    assert!(mid_status.processes[0].alive);
    assert!(mid_status.processes[1].alive);

    // Stop all cleanly terminates both Stage 1 & Stage 2 processes
    let stopped = session.stop_all();
    assert!(!stopped.active);
    assert_eq!(stopped.running_count, 0);
    assert!(!session.has_alive_role("authority"));
    assert!(!session.has_alive_role("client"));
    assert!(stopped.processes.iter().all(|p| !p.alive));
}

#[test]
fn d131_room_uri_parse_and_validation() {
    use h2t_core::lobby::{build_room_uri, parse_room_uri};
    use h2t_core::room::parse_join_uri;

    let uri = build_room_uri("192.168.1.42", 27782, "H2T-ABC123");
    assert_eq!(uri, "h2t://room?host=192.168.1.42&port=27782&room=H2T-ABC123");

    let parsed = parse_room_uri(&uri).unwrap();
    assert_eq!(parsed.host, "192.168.1.42");
    assert_eq!(parsed.port, 27782);
    assert_eq!(parsed.room_id, "H2T-ABC123");
    assert_eq!(parsed.base_url, "http://192.168.1.42:27782");

    // Integrated into room::parse_join_uri for live UI preview
    let joined = parse_join_uri(&uri).unwrap();
    assert_eq!(joined.scheme, "h2t-room");
    assert_eq!(joined.host.as_deref(), Some("192.168.1.42"));
    assert_eq!(joined.port, Some(27782));
    assert_eq!(joined.join_code.as_deref(), Some("H2T-ABC123"));

    // Reject malformed room URIs
    assert!(parse_room_uri("h2t://room?host=127.0.0.1&port=0&room=H2T-ABC").is_err());
    assert!(parse_room_uri("h2t://room?host=&port=27782&room=H2T-ABC").is_err());
    assert!(parse_room_uri("h2t://room?host=127.0.0.1&port=27782&room=x").is_err());
    assert!(parse_room_uri("http://127.0.0.1:27782").is_err());
}

#[test]
fn d131_launcher_native_room_multi_peer_including_no_game_guest() {
    use std::time::Duration;
    use h2t_core::lobby::{
        build_room_uri, GameJoinTarget, LobbyRoomClient, LobbyRoomServer, RoomCreateOptions,
    };
    use h2t_core::room::ConnectionMode;

    // 1. Host starts launcher-native room on an ephemeral loopback port (zero Hades2.exe, zero Steam)
    let mut server = LobbyRoomServer::start(RoomCreateOptions {
        host_name: "MelinoeHost".to_string(),
        room_name: Some("Underworld Squad".to_string()),
        mode: ConnectionMode::Lan,
        max_players: 4,
        bind_ip: "127.0.0.1".to_string(),
        advertised_host: Some("127.0.0.1".to_string()),
        port: 0,
        host_has_game: true,
        ai_member_name: Some("Guide-AI".to_string()),
        save_id: None,
        save_name: None,
        stale_member_ms: 15_000,
    })
    .unwrap();

    let snap0 = server.snapshot();
    assert_eq!(snap0.phase, "waiting");
    assert_eq!(snap0.max_players, 4);
    assert_eq!(snap0.member_count, 2); // host + AI slot
    assert_eq!(snap0.members[0].name, "MelinoeHost");
    assert!(snap0.members[0].is_owner);
    assert!(snap0.members[0].has_game);
    assert_eq!(snap0.members[1].kind, "ai");

    // Wrong room ID is rejected with room_forbidden
    let bad_uri = build_room_uri("127.0.0.1", server.port(), "WRONG-ID");
    assert_eq!(
        LobbyRoomClient::join(&bad_uri, "Intruder", false)
            .unwrap_err()
            .code_str(),
        "room_forbidden"
    );

    // 2. Guest 1 (has Hades II installed) joins the room
    let (mut g1, snap1) =
        LobbyRoomClient::join(server.invite_uri(), "NemesisFriend", true).unwrap();
    assert_eq!(snap1.member_count, 3);
    assert!(snap1
        .members
        .iter()
        .any(|m| m.name == "NemesisFriend" && m.has_game && !m.ready));

    // 3. Guest 2 (does NOT have Hades II installed: has_game=false) joins seamlessly!
    let (mut g2, snap2) =
        LobbyRoomClient::join(server.invite_uri(), "SpectatorNoGame", false).unwrap();
    assert_eq!(snap2.member_count, 4);
    assert!(snap2
        .members
        .iter()
        .any(|m| m.name == "SpectatorNoGame" && !m.has_game && !m.ready));

    // 4. Room is now full (4/4): Guest 3 is cleanly rejected with room_conflict
    assert_eq!(
        LobbyRoomClient::join(server.invite_uri(), "LatePlayer", true)
            .unwrap_err()
            .code_str(),
        "room_conflict"
    );

    // 5. Guest 1 and Guest 2 toggle ready + exchange room chat
    let snap_r1 = g1.poll_heartbeat(Some(true), None).unwrap();
    assert!(snap_r1
        .members
        .iter()
        .any(|m| m.member_id == g1.member_id() && m.ready));
    let snap_chat = g2.send_chat("Ready to watch!").unwrap();
    assert!(snap_chat
        .events
        .iter()
        .any(|e| e.kind == "chat" && e.actor == "SpectatorNoGame" && e.text == "Ready to watch!"));
    let snap_host_chat = server.post_host_chat("Launching now!").unwrap();
    assert!(snap_host_chat
        .events
        .iter()
        .any(|e| e.kind == "chat" && e.actor == "MelinoeHost" && e.text == "Launching now!"));

    // 6. Host clicks Start Game -> publishes GameJoinTarget to all room members
    server.publish_game_launch(GameJoinTarget {
        mode: ConnectionMode::Lan,
        connect_uri: "h2t://join?mode=lan&host=127.0.0.1&port=27780".to_string(),
        host: Some("127.0.0.1".to_string()),
        player_port: 27780,
        lobby_id: None,
        host_steam_id64: None,
        join_code: None,
        launched_at_ms: 1_796_410_000_000,
    });

    // Both Guest 1 (has game) and Guest 2 (no game) receive phase="in_game" + connect_uri cleanly
    let g1_live = g1.poll_heartbeat(None, None).unwrap();
    assert_eq!(g1_live.phase, "in_game");
    assert_eq!(
        g1_live
            .game_join
            .as_ref()
            .map(|j| j.connect_uri.as_str()),
        Some("h2t://join?mode=lan&host=127.0.0.1&port=27780")
    );
    let g2_live = g2.poll_heartbeat(None, None).unwrap();
    assert_eq!(g2_live.phase, "in_game");
    assert!(!g2.has_game());

    // 7. Guest 1 leaves cleanly; Host kicks Guest 2; room drops to 2 (host + AI)
    g1.leave().unwrap();
    assert_eq!(server.snapshot().member_count, 3);
    let after_kick = server.kick_member(g2.member_id()).unwrap();
    assert_eq!(after_kick.member_count, 2);
    assert!(server.kick_member("host").is_err());

    server.stop();

    // 8. Verify stale heartbeat reaping on a short-TTL room
    let mut short_server = LobbyRoomServer::start(RoomCreateOptions {
        host_name: "ShortTTLHost".to_string(),
        room_name: None,
        mode: ConnectionMode::Lan,
        max_players: 4,
        bind_ip: "127.0.0.1".to_string(),
        advertised_host: Some("127.0.0.1".to_string()),
        port: 0,
        host_has_game: false, // Even a host without Hades II can create a waiting room!
        ai_member_name: None,
        save_id: None,
        save_name: None,
        stale_member_ms: 120,
    })
    .unwrap();
    let (stale_guest, s_join) =
        LobbyRoomClient::join(short_server.invite_uri(), "GhostPeer", false).unwrap();
    assert_eq!(s_join.member_count, 2);
    // Keep stale_guest alive without sending heartbeats past 120ms
    std::thread::sleep(Duration::from_millis(240));
    let s_reaped = short_server.snapshot();
    assert_eq!(s_reaped.member_count, 1);
    assert!(s_reaped.events.iter().any(|e| e.kind == "leave" && e.actor == "GhostPeer"));
    drop(stale_guest);
    short_server.stop();
}

#[test]
fn d132_launcher_steam_session_lobby_friends_sorting_and_invite() {
    use h2t_core::steam::{
        find_steam_api_dll, persona_state_label, LauncherSteamSession, LobbyCreatePoll,
        SteamBackend, SteamFriendInfo, SteamLobbyMember,
    };
    use std::sync::{Arc, Mutex};

    #[derive(Default)]
    struct MockSteamState {
        logged_on: bool,
        local_id: u64,
        local_name: String,
        create_polls_remaining: usize,
        created_lobby_id: u64,
        lobby_data: Vec<(u64, String, String)>,
        invited: Vec<(u64, u64)>,
        left_lobbies: Vec<u64>,
        overlay_opened: Vec<u64>,
        shutdown_calls: usize,
        friends: Vec<SteamFriendInfo>,
        members: Vec<SteamLobbyMember>,
    }

    struct MockSteamBackend {
        st: Arc<Mutex<MockSteamState>>,
    }

    impl SteamBackend for MockSteamBackend {
        fn run_callbacks(&mut self) {}
        fn is_logged_on(&self) -> bool {
            self.st.lock().unwrap().logged_on
        }
        fn local_steam_id64(&self) -> u64 {
            self.st.lock().unwrap().local_id
        }
        fn local_persona_name(&self) -> String {
            self.st.lock().unwrap().local_name.clone()
        }
        fn create_lobby(&mut self, _lobby_type: i32, _max_members: i32) -> h2t_core::error::H2tResult<u64> {
            Ok(4242)
        }
        fn poll_create_lobby(&mut self, _api_call: u64) -> LobbyCreatePoll {
            let mut g = self.st.lock().unwrap();
            if g.create_polls_remaining > 0 {
                g.create_polls_remaining -= 1;
                LobbyCreatePoll::Pending
            } else {
                LobbyCreatePoll::Created(g.created_lobby_id)
            }
        }
        fn join_lobby(&mut self, _lobby_id: u64) -> h2t_core::error::H2tResult<u64> {
            Ok(5252)
        }
        fn poll_join_lobby(&mut self, _api_call: u64) -> h2t_core::steam::LobbyJoinPoll {
            h2t_core::steam::LobbyJoinPoll::Joined(self.st.lock().unwrap().created_lobby_id)
        }
        fn leave_lobby(&mut self, lobby_id: u64) {
            self.st.lock().unwrap().left_lobbies.push(lobby_id);
        }
        fn set_lobby_data(&mut self, lobby_id: u64, key: &str, value: &str) -> bool {
            self.st
                .lock()
                .unwrap()
                .lobby_data
                .push((lobby_id, key.to_string(), value.to_string()));
            true
        }
        fn get_lobby_data(&self, lobby_id: u64, key: &str) -> Option<String> {
            self.st
                .lock()
                .unwrap()
                .lobby_data
                .iter()
                .rev()
                .find(|(lid, k, _)| *lid == lobby_id && k == key)
                .map(|(_, _, v)| v.clone())
        }
        fn set_lobby_member_data(&mut self, _lobby_id: u64, _key: &str, _value: &str) {}
        fn get_lobby_member_data(
            &self,
            _lobby_id: u64,
            _member_id: u64,
            _key: &str,
        ) -> Option<String> {
            None
        }
        fn get_lobby_member_limit(&self, _lobby_id: u64) -> Option<u8> {
            Some(4)
        }
        fn get_lobby_owner(&self, _lobby_id: u64) -> u64 {
            self.st.lock().unwrap().local_id
        }
        fn lobby_members(&self, _lobby_id: u64) -> Vec<SteamLobbyMember> {
            self.st.lock().unwrap().members.clone()
        }
        fn list_friends(&self) -> Vec<SteamFriendInfo> {
            self.st.lock().unwrap().friends.clone()
        }
        fn invite_user_to_lobby(&mut self, lobby_id: u64, friend_steam_id64: u64) -> bool {
            self.st
                .lock()
                .unwrap()
                .invited
                .push((lobby_id, friend_steam_id64));
            true
        }
        fn open_invite_dialog(&mut self, lobby_id: u64) -> bool {
            self.st.lock().unwrap().overlay_opened.push(lobby_id);
            true
        }
        fn drain_join_requests(&mut self) -> Vec<(u64, u64)> {
            Vec::new()
        }
        fn shutdown(&mut self) {
            self.st.lock().unwrap().shutdown_calls += 1;
        }
    }

    // 1. Offline / logged-out Steam client fails cleanly and invokes shutdown()
    let logged_out_state = Arc::new(Mutex::new(MockSteamState {
        logged_on: false,
        ..MockSteamState::default()
    }));
    let err = LauncherSteamSession::from_backend(Box::new(MockSteamBackend {
        st: logged_out_state.clone(),
    }))
    .unwrap_err();
    assert!(err.to_string().contains("not logged in"));
    assert_eq!(logged_out_state.lock().unwrap().shutdown_calls, 1);

    // 2. Logged-in session: create_lobby pending -> hosting + metadata flush + Steam URI
    let mk_friend = |id: &str, name: &str, state: i32| {
        let (lbl, online) = persona_state_label(state);
        SteamFriendInfo {
            steam_id64: id.to_string(),
            name: name.to_string(),
            persona_state: state,
            state_label: lbl.to_string(),
            online,
        }
    };
    let shared = Arc::new(Mutex::new(MockSteamState {
        logged_on: true,
        local_id: 76561198000000101,
        local_name: "HostMelinoe".to_string(),
        create_polls_remaining: 1,
        created_lobby_id: 109775241000123456,
        friends: vec![
            mk_friend("76561198000000201", "ZagreusOff", 0),
            mk_friend("76561198000000202", "NemesisAway", 3),
            mk_friend("76561198000000203", "CharonOnline", 1),
            mk_friend("76561198000000204", "ArtemisOnline", 1),
            mk_friend("76561198000000205", "HecateBusy", 2),
        ],
        members: vec![
            SteamLobbyMember {
                steam_id64: "76561198000000101".to_string(),
                name: "HostMelinoe".to_string(),
                is_owner: true,
                ready: Some(true),
                has_game: Some(true),
            },
            SteamLobbyMember {
                steam_id64: "76561198000000204".to_string(),
                name: "ArtemisOnline".to_string(),
                is_owner: false,
                ready: Some(false),
                has_game: Some(true),
            },
        ],
        ..MockSteamState::default()
    }));

    let mut session = LauncherSteamSession::from_backend(Box::new(MockSteamBackend {
        st: shared.clone(),
    }))
    .unwrap();
    session.set_metadata("h2t_room_uri", "h2t://room?host=192.168.1.9&port=27782&room=H2T-STEAM1");
    session.create_lobby(4, "friends_only").unwrap();

    // Inviting before lobby finishes creation must return validation error
    assert_eq!(
        session.invite_friend("76561198000000204").unwrap_err().code_str(),
        "steam_lobby_not_ready"
    );

    let p1 = session.poll();
    assert!(p1.available);
    assert_eq!(p1.state, "creating");
    assert_eq!(p1.lobby_id, None);

    let p2 = session.poll();
    assert!(p2.available);
    assert_eq!(p2.state, "hosting");
    assert_eq!(p2.lobby_id.as_deref(), Some("109775241000123456"));
    assert_eq!(
        p2.steam_invite_uri.as_deref(),
        Some("steam://joinlobby/1145350/109775241000123456/76561198000000101")
    );
    assert_eq!(p2.members.len(), 2);

    // Queued metadata must have been published onto the new Steam lobby
    {
        let g = shared.lock().unwrap();
        assert!(g.lobby_data.iter().any(|(lid, k, v)| {
            *lid == 109775241000123456
                && k == "h2t_room_uri"
                && v == "h2t://room?host=192.168.1.9&port=27782&room=H2T-STEAM1"
        }));
        assert!(g
            .lobby_data
            .iter()
            .any(|(lid, k, _)| *lid == 109775241000123456 && k == "h2t_ver"));
    }

    // 3. Friends list sorting: Online (alpha) -> Busy -> Away -> Offline
    let all_friends = session.list_friends(None);
    let ordered_names: Vec<&str> = all_friends.iter().map(|f| f.name.as_str()).collect();
    assert_eq!(
        ordered_names,
        vec![
            "ArtemisOnline",
            "CharonOnline",
            "HecateBusy",
            "NemesisAway",
            "ZagreusOff"
        ]
    );

    // Search filter (case-insensitive name & numeric SteamID64)
    let filtered = session.list_friends(Some("artemis"));
    assert_eq!(filtered.len(), 1);
    assert_eq!(filtered[0].steam_id64, "76561198000000204");
    let by_id = session.list_friends(Some("0000205"));
    assert_eq!(by_id.len(), 1);
    assert_eq!(by_id[0].name, "HecateBusy");

    // 4. Direct invite dispatch + input validation
    assert!(session.invite_friend("76561198000000204").unwrap());
    assert_eq!(
        session.invite_friend("not-a-number").unwrap_err().code_str(),
        "invalid_steam_id"
    );
    assert_eq!(
        session.invite_friend("0").unwrap_err().code_str(),
        "invalid_steam_id"
    );
    assert!(session.open_invite_dialog().unwrap());

    // 5. Idempotent shutdown leaves lobby and shuts down backend exactly once
    session.shutdown();
    session.shutdown();
    drop(session);
    {
        let g = shared.lock().unwrap();
        assert_eq!(g.invited, vec![(109775241000123456, 76561198000000204)]);
        assert_eq!(g.overlay_opened, vec![109775241000123456]);
        assert_eq!(g.left_lobbies, vec![109775241000123456]);
        assert_eq!(g.shutdown_calls, 1);
    }

    // 6. find_steam_api_dll checks direct Ship/ dir and parent game dir cleanly
    let tmp = tempdir().unwrap();
    assert_eq!(find_steam_api_dll(tmp.path()), None);
    let ship = tmp.path().join("Ship");
    fs::create_dir_all(&ship).unwrap();
    let dll = ship.join("steam_api64.dll");
    fs::write(&dll, b"stub").unwrap();
    assert_eq!(find_steam_api_dll(&ship).as_deref(), Some(dll.as_path()));
    assert_eq!(find_steam_api_dll(tmp.path()).as_deref(), Some(dll.as_path()));
}

#[test]
fn d133_steam_guest_join_lobby_ready_broadcast_and_invite_callback() {
    use h2t_core::steam::{
        parse_bool_meta, LauncherSteamSession, LobbyCreatePoll, LobbyJoinPoll, SteamBackend,
        SteamFriendInfo, SteamLobbyMember, LOBBY_KEY_MAX_PLAYERS, LOBBY_KEY_PHASE,
        LOBBY_KEY_ROOM_ID, LOBBY_KEY_ROOM_URI, MEMBER_KEY_HAS_GAME, MEMBER_KEY_READY,
    };
    use std::collections::BTreeMap;
    use std::sync::{Arc, Mutex};

    // Shared in-memory Steam lobby backend simulating two launchers (Host + Guest) over the Internet.
    #[derive(Default)]
    struct SharedSteamCloud {
        lobby_id: u64,
        owner_id: u64,
        max_members: u8,
        lobby_data: BTreeMap<String, String>,
        members: BTreeMap<u64, String>,
        member_data: BTreeMap<(u64, String), String>,
        invites_for: BTreeMap<u64, Vec<(u64, u64)>>,
        shutdown_counts: BTreeMap<u64, usize>,
    }

    struct PeerBackend {
        cloud: Arc<Mutex<SharedSteamCloud>>,
        local_id: u64,
        local_name: String,
    }

    impl SteamBackend for PeerBackend {
        fn run_callbacks(&mut self) {}
        fn is_logged_on(&self) -> bool {
            true
        }
        fn local_steam_id64(&self) -> u64 {
            self.local_id
        }
        fn local_persona_name(&self) -> String {
            self.local_name.clone()
        }
        fn create_lobby(
            &mut self,
            _lobby_type: i32,
            max_members: i32,
        ) -> h2t_core::error::H2tResult<u64> {
            let mut c = self.cloud.lock().unwrap();
            c.lobby_id = 109775241999888777;
            c.owner_id = self.local_id;
            c.max_members = max_members.clamp(1, 16) as u8;
            c.members.insert(self.local_id, self.local_name.clone());
            Ok(1001)
        }
        fn poll_create_lobby(&mut self, _api_call: u64) -> LobbyCreatePoll {
            LobbyCreatePoll::Created(self.cloud.lock().unwrap().lobby_id)
        }
        fn join_lobby(&mut self, lobby_id: u64) -> h2t_core::error::H2tResult<u64> {
            let mut c = self.cloud.lock().unwrap();
            if c.lobby_id != lobby_id {
                return Err(h2t_core::error::H2tError::not_found(
                    "lobby_missing",
                    "unknown lobby",
                ));
            }
            c.members.insert(self.local_id, self.local_name.clone());
            Ok(2002)
        }
        fn poll_join_lobby(&mut self, _api_call: u64) -> LobbyJoinPoll {
            LobbyJoinPoll::Joined(self.cloud.lock().unwrap().lobby_id)
        }
        fn leave_lobby(&mut self, _lobby_id: u64) {
            let mut c = self.cloud.lock().unwrap();
            c.members.remove(&self.local_id);
        }
        fn set_lobby_data(&mut self, _lobby_id: u64, key: &str, value: &str) -> bool {
            self.cloud
                .lock()
                .unwrap()
                .lobby_data
                .insert(key.to_string(), value.to_string());
            true
        }
        fn get_lobby_data(&self, _lobby_id: u64, key: &str) -> Option<String> {
            self.cloud.lock().unwrap().lobby_data.get(key).cloned()
        }
        fn set_lobby_member_data(&mut self, _lobby_id: u64, key: &str, value: &str) {
            self.cloud
                .lock()
                .unwrap()
                .member_data
                .insert((self.local_id, key.to_string()), value.to_string());
        }
        fn get_lobby_member_data(
            &self,
            _lobby_id: u64,
            member_id: u64,
            key: &str,
        ) -> Option<String> {
            self.cloud
                .lock()
                .unwrap()
                .member_data
                .get(&(member_id, key.to_string()))
                .cloned()
        }
        fn get_lobby_member_limit(&self, _lobby_id: u64) -> Option<u8> {
            Some(self.cloud.lock().unwrap().max_members)
        }
        fn get_lobby_owner(&self, _lobby_id: u64) -> u64 {
            self.cloud.lock().unwrap().owner_id
        }
        fn lobby_members(&self, _lobby_id: u64) -> Vec<SteamLobbyMember> {
            let c = self.cloud.lock().unwrap();
            c.members
                .iter()
                .map(|(sid, name)| SteamLobbyMember {
                    steam_id64: sid.to_string(),
                    name: name.clone(),
                    is_owner: *sid == c.owner_id,
                    ready: parse_bool_meta(
                        c.member_data
                            .get(&(*sid, MEMBER_KEY_READY.to_string()))
                            .cloned(),
                    ),
                    has_game: parse_bool_meta(
                        c.member_data
                            .get(&(*sid, MEMBER_KEY_HAS_GAME.to_string()))
                            .cloned(),
                    ),
                })
                .collect()
        }
        fn list_friends(&self) -> Vec<SteamFriendInfo> {
            Vec::new()
        }
        fn invite_user_to_lobby(&mut self, lobby_id: u64, friend_steam_id64: u64) -> bool {
            self.cloud
                .lock()
                .unwrap()
                .invites_for
                .entry(friend_steam_id64)
                .or_default()
                .push((lobby_id, self.local_id));
            true
        }
        fn open_invite_dialog(&mut self, _lobby_id: u64) -> bool {
            true
        }
        fn drain_join_requests(&mut self) -> Vec<(u64, u64)> {
            self.cloud
                .lock()
                .unwrap()
                .invites_for
                .remove(&self.local_id)
                .unwrap_or_default()
        }
        fn shutdown(&mut self) {
            *self
                .cloud
                .lock()
                .unwrap()
                .shutdown_counts
                .entry(self.local_id)
                .or_insert(0) += 1;
        }
    }

    let cloud = Arc::new(Mutex::new(SharedSteamCloud::default()));
    let host_id = 76561198000001001;
    let guest_id = 76561198000001002;

    let mut host = LauncherSteamSession::from_backend(Box::new(PeerBackend {
        cloud: cloud.clone(),
        local_id: host_id,
        local_name: "HostLaptop".to_string(),
    }))
    .unwrap();
    let mut guest = LauncherSteamSession::from_backend(Box::new(PeerBackend {
        cloud: cloud.clone(),
        local_id: guest_id,
        local_name: "FriendDesktop".to_string(),
    }))
    .unwrap();

    // 1. Host opens room, publishes pre-game metadata & invites Guest
    host.set_metadata(LOBBY_KEY_ROOM_ID, "H2T-D133OK");
    host.set_metadata(LOBBY_KEY_MAX_PLAYERS, "4");
    host.set_metadata(LOBBY_KEY_PHASE, "waiting");
    host.set_metadata(
        LOBBY_KEY_ROOM_URI,
        "h2t://room?host=192.168.1.20&port=27782&room=H2T-D133OK",
    );
    host.set_member_ready(true);
    host.set_member_has_game(true);
    host.create_lobby(4, "friends_only").unwrap();
    let h_snap = host.poll();
    assert_eq!(h_snap.state, "hosting");
    assert!(h_snap.is_host);
    assert_eq!(h_snap.lobby_id.as_deref(), Some("109775241999888777"));

    assert!(host.invite_friend(&guest_id.to_string()).unwrap());

    // 2. Guest receives GameLobbyJoinRequested_t while idle and auto-joins Steam lobby!
    let g_idle = guest.poll();
    assert_eq!(g_idle.state, "idle");
    let req = guest
        .take_pending_join_request()
        .expect("guest must receive GameLobbyJoinRequested_t");
    assert_eq!(req.lobby_id, "109775241999888777");
    assert_eq!(req.friend_steam_id64, host_id.to_string());
    assert!(guest.take_pending_join_request().is_none());

    guest.set_member_has_game(true);
    guest.set_member_ready(false);
    guest.join_lobby(&req.lobby_id).unwrap();
    let g_joined = guest.poll();
    assert_eq!(g_joined.state, "joined");
    assert!(!g_joined.is_host);
    assert_eq!(g_joined.room_id.as_deref(), Some("H2T-D133OK"));
    assert_eq!(g_joined.room_phase.as_deref(), Some("waiting"));
    assert_eq!(g_joined.max_players, Some(4));
    assert_eq!(g_joined.members.len(), 2);
    assert_eq!(g_joined.my_ready, Some(false));

    // 3. Guest toggles Ready -> Host sees Guest ready immediately!
    guest.set_member_ready(true);
    let h_see_ready = host.poll();
    let guest_row = h_see_ready
        .members
        .iter()
        .find(|m| m.steam_id64 == guest_id.to_string())
        .expect("host must see joined Steam guest");
    assert_eq!(guest_row.name, "FriendDesktop");
    assert_eq!(guest_row.ready, Some(true));
    assert_eq!(guest_row.has_game, Some(true));

    // 4. Host starts game -> broadcasts h2t_phase="in_game" + game_join_uri across Steam!
    let join_uri = format!("steam://joinlobby/1145350/109775241999888777/{host_id}");
    host.publish_game_join(&join_uri);
    let g_live = guest.poll();
    assert_eq!(g_live.room_phase.as_deref(), Some("in_game"));
    assert_eq!(g_live.game_join_uri.as_deref(), Some(join_uri.as_str()));
    assert_eq!(g_live.host_steam_id64.as_deref(), Some(host_id.to_string().as_str()));

    // 5. Guest leaves lobby without shutting down Steam listener, then shuts down cleanly
    guest.leave_current_lobby();
    assert!(!guest.is_in_lobby());
    let g_after_leave = guest.poll();
    assert!(g_after_leave.available);
    assert_eq!(g_after_leave.state, "idle");
    assert_eq!(
        cloud.lock().unwrap().shutdown_counts.get(&guest_id).copied().unwrap_or(0),
        0
    );
    assert_eq!(host.poll().members.len(), 1);

    guest.shutdown();
    host.shutdown();
    assert_eq!(cloud.lock().unwrap().shutdown_counts.get(&guest_id), Some(&1));
    assert_eq!(cloud.lock().unwrap().shutdown_counts.get(&host_id), Some(&1));
}

#[test]
fn d133_steam_name_and_ai_own_display_name_resolution() {
    use h2t_core::agent::{
        builtin_presets, export_preset, resolve_preset_character_name, resolve_preset_display_name,
        ExportFormat,
    };
    use h2t_core::lobby::{LobbyRoomServer, RoomCreateOptions};
    use h2t_core::room::ConnectionMode;
    use std::collections::BTreeMap;

    let empty = BTreeMap::new();
    // 1. Built-in AI uses its natural character name (never menu label or "<host>-AI")
    let builtin_name = resolve_preset_display_name("guide-newcomer", &empty, None);
    assert_eq!(builtin_name, "墨渊");
    assert_eq!(
        resolve_preset_character_name("guide-newcomer", &empty, None, Some("en")),
        "Moyuan"
    );
    assert_eq!(
        resolve_preset_character_name("guide-veteran", &empty, None, Some("zh-CN")),
        "青岚"
    );
    assert_eq!(
        resolve_preset_character_name("rookie", &empty, None, Some("zh-CN")),
        "星光"
    );

    // 2. UI-localized / explicit preferred name takes priority when provided
    let ui_name = resolve_preset_display_name("guide-newcomer", &empty, Some("墨渊"));
    assert_eq!(ui_name, "墨渊");

    // 3. User-configured custom AI preset without explicit characterName falls back to configured name
    let tmp = tempdir().unwrap();
    let mut custom = builtin_presets().remove(0);
    custom.id = "my-custom-mage".to_string();
    custom.character_name_zh.clear();
    custom.character_name_en.clear();
    custom.name_zh = "星月法师搭档".to_string();
    custom.name_en = "Lunar Mage Partner".to_string();
    custom.builtin = false;
    let custom_path = tmp.path().join("my-custom-mage.json");
    export_preset(&custom, &custom_path, ExportFormat::Json).unwrap();
    let mut custom_map = BTreeMap::new();
    custom_map.insert(custom.id.clone(), custom_path);
    let custom_name = resolve_preset_display_name("my-custom-mage", &custom_map, None);
    assert_eq!(custom_name, "星月法师搭档");

    // 4. LobbyRoomServer updates host name to Steam persona name while keeping AI's own name intact
    let mut srv = LobbyRoomServer::start(RoomCreateOptions {
        host_name: "Melinoe".to_string(),
        room_name: None,
        mode: ConnectionMode::Steam,
        max_players: 4,
        bind_ip: "127.0.0.1".to_string(),
        advertised_host: Some("127.0.0.1".to_string()),
        port: 0,
        host_has_game: true,
        ai_member_name: Some(custom_name.clone()),
        save_id: None,
        save_name: None,
        stale_member_ms: 5000,
    })
    .unwrap();

    let updated = srv.set_host_name("SteamPlayerMuGdxy");
    assert_eq!(updated.room_name, "SteamPlayerMuGdxy's Room");
    assert!(updated
        .members
        .iter()
        .any(|m| m.is_owner && m.name == "SteamPlayerMuGdxy"));
    assert!(updated
        .members
        .iter()
        .any(|m| m.kind == "ai" && m.name == "星月法师搭档"));
    srv.stop();
}

#[test]
fn d134_ai_client_directload_local_tcp_and_companion_config() {
    use h2t_core::room::{
        assemble_launch_plan, build_ai_client_args, check_launch_readiness, plan_host, plan_join,
        ConnectionMode, HostOptions, JoinOptions,
    };

    // 1. AI client CLI switches MUST skip the main title/login screen automatically
    let ai_args = build_ai_client_args(false, false, &["+h2t_connect=127.0.0.1:27780".into()]);
    assert!(ai_args.iter().any(|a| a == "/DirectLoad=F_Opening01"));
    assert!(ai_args.iter().any(|a| a == "/DirectLoadShell=false"));
    assert!(ai_args.iter().any(|a| a == "/AutoAdvanceNarration=true"));
    assert!(ai_args.iter().any(|a| a == "/RequireFocusToUpdate=false"));

    // 2. Steam host launch: authority keeps Steam SDR, while local client + ai_client use loopback TCP
    let tmp = tempdir().unwrap();
    let ship = tmp.path().join("Game").join("Ship");
    let content = tmp.path().join("Game").join("Content");
    let mod_dir = tmp.path().join("Mod");
    let work_dir = tmp.path().join("Runtime");
    fs::create_dir_all(&ship).unwrap();
    fs::create_dir_all(&content).unwrap();
    fs::create_dir_all(&mod_dir).unwrap();
    fs::write(ship.join("Hades2.exe"), b"stub").unwrap();
    fs::write(ship.join("d3d12.dll"), b"stub").unwrap();
    fs::write(mod_dir.join("main.lua"), b"-- mod").unwrap();
    fs::write(mod_dir.join("config.lua"), b"return { role = \"play\" }\n").unwrap();

    let readiness = check_launch_readiness(&ship, &work_dir, &[mod_dir]).unwrap();
    assert!(readiness.ready);

    let mut host_plan = plan_host(&HostOptions {
        mode: ConnectionMode::Steam,
        ship_dir: ship.clone(),
        work_dir: work_dir.clone(),
        player_port: 27780,
        web_bind: "127.0.0.1".into(),
        web_port: 27781,
        max_players: 4,
        with_client: true,
        with_ai_client: true,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: Some("109775241999888777".into()),
        host_steam_id: Some("76561198000001001".into()),
        join_code: None,
        cloud_gateway_url: "https://relay.example.invalid".into(),
        lan_host: "127.0.0.1".into(),
        save_id: None,
        save_name: None,
        h2t_save_dir: None,
        boot_map: None,
        language: None,
        dry_run: false,
    })
    .unwrap();
    for p in &mut host_plan.processes {
        if p.role == "ai_client" {
            p.env.insert("H2T_AI_NAME".into(), "零基础新手向导".into());
            p.env.insert("H2T_AI_PREFERRED_RANGE".into(), "330".into());
            p.env.insert("H2T_AI_PRIMARY_SKILL".into(), "special".into());
        }
    }

    let (_assembled, prepared) = assemble_launch_plan(
        &host_plan,
        &readiness,
        "SteamHostMuGdxy",
        27780,
        "0.0.0.0",
        "127.0.0.1",
        "127.0.0.1",
        27781,
        4,
        Some("76561198000001001"),
    )
    .unwrap();
    assert_eq!(prepared.len(), 3);

    let auth_cfg = fs::read_to_string(&prepared[0].config_lua_path).unwrap();
    assert!(auth_cfg.contains("config.transport = \"steam\""));
    assert!(auth_cfg.contains("config.steamEnabled = true"));

    let host_client_cfg = fs::read_to_string(&prepared[1].config_lua_path).unwrap();
    assert!(host_client_cfg.contains("config.playerName = \"SteamHostMuGdxy\""));
    assert!(host_client_cfg.contains("config.transport = \"tcp\""));
    assert!(host_client_cfg.contains("config.steamEnabled = false"));
    assert!(host_client_cfg.contains("config.serverAddress = \"127.0.0.1\""));

    let ai_cfg = fs::read_to_string(&prepared[2].config_lua_path).unwrap();
    assert!(ai_cfg.contains("config.playerName = \"零基础新手向导\""));
    assert!(ai_cfg.contains("config.transport = \"tcp\""));
    assert!(ai_cfg.contains("config.steamEnabled = false"));
    assert!(ai_cfg.contains("config.serverAddress = \"127.0.0.1\""));
    assert!(ai_cfg.contains("config.agentBridgeDir = "));
    assert!(!ai_cfg.contains("config.aiCompanion"));

    // 3. Remote Steam guest join MUST still use Steam SDR transport + host SteamID64
    let join_plan = plan_join(&JoinOptions {
        mode: ConnectionMode::Steam,
        ship_dir: ship,
        work_dir,
        lobby_id: Some("109775241999888777".into()),
        host_steam_id: Some("76561198000001001".into()),
        join_code: None,
        gateway_url: None,
        host: None,
        port: 27780,
        language: None,
        dry_run: false,
    })
    .unwrap();
    let (_j_asm, j_prep) = assemble_launch_plan(
        &join_plan,
        &readiness,
        "RemoteSteamFriend",
        27780,
        "127.0.0.1",
        "127.0.0.1",
        "127.0.0.1",
        27781,
        4,
        Some("76561198000001001"),
    )
    .unwrap();
    let join_cfg = fs::read_to_string(&j_prep[0].config_lua_path).unwrap();
    assert!(join_cfg.contains("config.playerName = \"RemoteSteamFriend\""));
    assert!(join_cfg.contains("config.transport = \"steam\""));
    assert!(join_cfg.contains("config.steamEnabled = true"));
    assert!(join_cfg.contains("config.steamHostId = \"76561198000001001\""));
    assert!(!join_cfg.contains("config.agentBridgeDir"));
}

#[test]
fn d135_boot_args_sdl_isolation_saved_games_root_and_room_save_dir() {
    use h2t_core::agent::find_preset;
    use h2t_core::room::{
        assemble_launch_plan, build_agent_launch_plan, build_ai_client_args,
        build_ai_client_args_with_map, build_headless_authority_args,
        build_headless_authority_args_with_map, build_human_client_args,
        build_human_client_args_with_map, check_launch_readiness, plan_host, plan_join,
        plan_lobby_client_processes, ConnectionMode, HostOptions, JoinOptions, DEFAULT_BOOT_MAP,
        SDL_DISABLE_PHYSICAL_GAMEPADS_ENV,
    };
    use h2t_core::save::create_room_save;
    use std::collections::BTreeMap;

    assert_eq!(DEFAULT_BOOT_MAP, "F_Opening01");

    // 1. D137: NONE of authority, human client, or ai_client may inject /AllowControlHotSwap=false
    //    (virtual gamepads are purged; players freely hot-swap KB+M / controller and native
    //    multi-seat creation runs pad-less).
    //    All three process roles MUST include /AllowSaveLoad=false + /DirectLoad=F_Opening01 +
    //    /DirectLoadShell=false + /EnableCloudSaves=false.
    let auth_args = build_headless_authority_args(60, 2);
    let human_args = build_human_client_args(&["+h2t_connect=127.0.0.1:27780".into()]);
    let ai_args = build_ai_client_args(false, false, &["+h2t_connect=127.0.0.1:27780".into()]);

    for (role, args) in [
        ("authority", &auth_args),
        ("client", &human_args),
        ("ai_client", &ai_args),
    ] {
        assert!(
            !args.iter().any(|a| a == "/AllowControlHotSwap=false"),
            "{role} must not force /AllowControlHotSwap=false (D137 pad-less architecture): {args:?}"
        );
    }

    for (role, args) in [
        ("authority", &auth_args),
        ("client", &human_args),
        ("ai_client", &ai_args),
    ] {
        for required in [
            "/AllowSaveLoad=false",
            "/DirectLoad=F_Opening01",
            "/DirectLoadShell=false",
            "/EnableCloudSaves=false",
        ] {
            assert!(
                args.iter().any(|a| a == required),
                "{role} args missing {required}: {args:?}"
            );
        }
    }

    // Human client keeps full narrative & audio (never auto-skipped or muted)
    assert!(!human_args.iter().any(|a| a == "/AutoAdvanceNarration=true"));
    assert!(!human_args.iter().any(|a| a == "/DisableAudio=true"));
    assert!(human_args.iter().any(|a| a == "/UseAnalytics=false"));
    assert!(human_args.iter().any(|a| a == "/CheckForCrashReports=false"));
    assert!(human_args.iter().any(|a| a == "/AssetErrorAsserts=false"));
    assert!(human_args.iter().any(|a| a == "/ShowSaveErrors=false"));
    assert!(human_args.iter().any(|a| a == "/ShowLogFileError=false"));

    // Custom boot_map variants work across all three builders
    assert!(build_headless_authority_args_with_map(60, 2, "Hub_Main")
        .iter()
        .any(|a| a == "/DirectLoad=Hub_Main"));
    assert!(build_human_client_args_with_map(&[], "Hub_Main")
        .iter()
        .any(|a| a == "/DirectLoad=Hub_Main"));
    assert!(build_ai_client_args_with_map(false, false, &[], "Hub_Main")
        .iter()
        .any(|a| a == "/DirectLoad=Hub_Main"));

    // 2. SDL physical gamepad isolation env vars on authority + ai_client, NEVER on human client
    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("launcher_cfg");
    let ship = tmp.path().join("Game").join("Ship");
    let content = tmp.path().join("Game").join("Content");
    let mod_dir = tmp.path().join("Mod");
    let work_dir = cfg_dir.join("runtime");
    fs::create_dir_all(&ship).unwrap();
    fs::create_dir_all(&content).unwrap();
    fs::create_dir_all(&mod_dir).unwrap();
    fs::write(ship.join("Hades2.exe"), b"stub").unwrap();
    fs::write(ship.join("d3d12.dll"), b"stub").unwrap();
    fs::write(mod_dir.join("main.lua"), b"-- mod").unwrap();
    fs::write(mod_dir.join("config.lua"), b"return { role = \"play\" }\n").unwrap();

    let room_save = create_room_save(&cfg_dir, "Night One").unwrap();
    assert_eq!(room_save.dir, cfg_dir.join("saves").join(&room_save.id));

    let host_opts = HostOptions {
        mode: ConnectionMode::Lan,
        ship_dir: ship.clone(),
        work_dir: work_dir.clone(),
        player_port: 27780,
        web_bind: "127.0.0.1".into(),
        web_port: 27781,
        max_players: 4,
        with_client: true,
        with_ai_client: true,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".into(),
        lan_host: "127.0.0.1".into(),
        save_id: Some(room_save.id.clone()),
        save_name: Some(room_save.name.clone()),
        h2t_save_dir: Some(room_save.dir.clone()),
        boot_map: None,
        language: None,
        dry_run: false,
    };

    let host_plan = plan_host(&host_opts).unwrap();
    assert_eq!(host_plan.processes.len(), 3);
    for (k, v) in SDL_DISABLE_PHYSICAL_GAMEPADS_ENV {
        assert_eq!(
            host_plan.processes[0].env.get(*k).map(String::as_str),
            Some(*v),
            "authority missing SDL isolation {k}"
        );
        assert!(
            !host_plan.processes[1].env.contains_key(*k),
            "human client must NOT have SDL isolation {k}"
        );
        assert_eq!(
            host_plan.processes[2].env.get(*k).map(String::as_str),
            Some(*v),
            "ai_client in plan_host missing SDL isolation {k}"
        );
    }

    let stage2_specs = plan_lobby_client_processes(&host_opts, None).unwrap();
    assert_eq!(stage2_specs.len(), 2);
    for (k, v) in SDL_DISABLE_PHYSICAL_GAMEPADS_ENV {
        assert!(!stage2_specs[0].env.contains_key(*k));
        assert_eq!(stage2_specs[1].env.get(*k).map(String::as_str), Some(*v));
    }

    let join_plan = plan_join(&JoinOptions {
        mode: ConnectionMode::Lan,
        ship_dir: ship.clone(),
        work_dir: work_dir.clone(),
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        gateway_url: None,
        host: Some("127.0.0.1".into()),
        port: 27780,
        language: None,
        dry_run: false,
    })
    .unwrap();
    for (k, _) in SDL_DISABLE_PHYSICAL_GAMEPADS_ENV {
        assert!(!join_plan.processes[0].env.contains_key(*k));
    }

    let preset = find_preset("guide-newcomer", &BTreeMap::new()).unwrap();
    let agent_plan = build_agent_launch_plan(
        &preset,
        &ship,
        &tmp.path().to_path_buf(),
        &work_dir,
        "moyuan_guide",
        "default",
        "gold",
        None,
        "127.0.0.1",
        27780,
        false,
        false,
    )
    .unwrap();
    for (k, v) in SDL_DISABLE_PHYSICAL_GAMEPADS_ENV {
        assert_eq!(
            agent_plan.game_client.env.get(*k).map(String::as_str),
            Some(*v)
        );
    }

    // 3. assemble_launch_plan: H2T_SAVED_GAMES_DIR points to <instance>/SavedGames (no trailing
    //    `Hades II`) AND authority config.lua sets config.h2tSaveDir to `<config_dir>/saves/<id>`.
    let readiness = check_launch_readiness(&ship, &work_dir, &[mod_dir]).unwrap();
    let (assembled, prepared) = assemble_launch_plan(
        &host_plan,
        &readiness,
        "HostPlayer",
        27780,
        "0.0.0.0",
        "127.0.0.1",
        "127.0.0.1",
        27781,
        4,
        None,
    )
    .unwrap();

    for (idx, spec) in assembled.processes.iter().enumerate() {
        let sg_env = PathBuf::from(spec.env.get("H2T_SAVED_GAMES_DIR").unwrap());
        assert_eq!(sg_env, prepared[idx].saved_games_dir);
        assert!(sg_env.ends_with("SavedGames"));
        assert!(!sg_env.ends_with("Hades II"));
        assert!(sg_env.join("Hades II").is_dir());
    }

    assert_eq!(prepared[0].h2t_save_dir, room_save.dir);
    let auth_cfg = fs::read_to_string(&prepared[0].config_lua_path).unwrap();
    let expected_lua_line = format!(
        "config.h2tSaveDir = \"{}\"\n",
        h2t_core::room::escape_lua_string(&room_save.dir.to_string_lossy())
    );
    assert!(
        auth_cfg.contains(&expected_lua_line),
        "expected {expected_lua_line:?} in authority config.lua:\n{auth_cfg}"
    );
}

#[test]
fn d135_room_save_crud_validation_and_saved_games_guard() {
    use h2t_core::save::{
        create_room_save, delete_room_save, list_room_saves, resolve_room_save,
        touch_room_save_metadata, validate_save_id, DEFAULT_NEW_SAVE_NAME,
    };

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");

    // 1. Validation & traversal rejection
    assert_eq!(validate_save_id("save_01-AB").unwrap(), "save_01-AB");
    for bad in ["", "  ", "../etc", "a/b", "a\\b", "bad.id", &"x".repeat(49)] {
        assert_eq!(
            validate_save_id(bad).unwrap_err().exit_code(),
            ExitCode::ValidationError,
            "expected validation failure for {bad:?}"
        );
    }

    // 2. Retail Saved Games guard on all save operations
    let forbidden = tmp.path().join("Saved Games").join("Hades II");
    assert_eq!(
        list_room_saves(&forbidden).unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        create_room_save(&forbidden, "Forbidden").unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        resolve_room_save(&forbidden, None, Some("Forbidden"))
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        delete_room_save(&forbidden, "save-1").unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );

    // 3. Resolve on empty dir creates default save
    let auto_first = resolve_room_save(&cfg_dir, None, None).unwrap();
    assert_eq!(auto_first.name, DEFAULT_NEW_SAVE_NAME);
    assert!(!auto_first.has_h2t_save);
    assert!(auto_first.dir.is_dir());

    // 4. Create second save, write mock h2tsave.cur, touch metadata, verify listing order & header parse
    let second = create_room_save(&cfg_dir, "Erebus Duo").unwrap();
    fs::write(
        second.dir.join("h2tsave.cur"),
        "h2t-graph 2\n1\n1 s:map s:F_Combat02\n1 s:savedAt n:1800000000\n2\n",
    )
    .unwrap();
    let touched = touch_room_save_metadata(
        &cfg_dir,
        &second.id,
        Some("F_Combat03"),
        Some(&["Host".into(), "Nemesis".into(), "host".into()]),
    )
    .unwrap();
    assert!(touched.has_h2t_save);
    assert_eq!(touched.players, vec!["Host".to_string(), "Nemesis".to_string()]);

    let listed = list_room_saves(&cfg_dir).unwrap();
    assert_eq!(listed.len(), 2);
    assert_eq!(listed[0].id, second.id);
    assert_eq!(listed[0].last_map.as_deref(), Some("F_Combat02"));
    assert!(listed[0].has_h2t_save);

    // 5. Resolve by explicit ID, by new name, and missing ID error
    let by_id = resolve_room_save(&cfg_dir, Some(&auto_first.id), None).unwrap();
    assert_eq!(by_id.id, auto_first.id);
    let by_new = resolve_room_save(&cfg_dir, None, Some("Surface Run")).unwrap();
    assert_eq!(by_new.name, "Surface Run");
    assert_eq!(
        resolve_room_save(&cfg_dir, Some("nonexistent-save"), None)
            .unwrap_err()
            .exit_code(),
        ExitCode::NotFound
    );

    // 6. Delete save removes only that directory
    delete_room_save(&cfg_dir, &auto_first.id).unwrap();
    assert!(!auto_first.dir.exists());
    assert_eq!(list_room_saves(&cfg_dir).unwrap().len(), 2);
}

#[test]
fn d135_lobby_room_and_steam_snapshot_carry_save_metadata() {
    use h2t_core::lobby::{LobbyRoomClient, LobbyRoomServer, RoomCreateOptions};
    use h2t_core::room::ConnectionMode;
    use h2t_core::steam::{
        LauncherSteamSession, LobbyCreatePoll, LobbyJoinPoll, SteamBackend, SteamFriendInfo,
        SteamLobbyMember, LOBBY_KEY_SAVE_ID, LOBBY_KEY_SAVE_NAME,
    };
    use std::collections::BTreeMap;
    use std::sync::{Arc, Mutex};

    let mut srv = LobbyRoomServer::start(RoomCreateOptions {
        host_name: "HostPlayer".into(),
        room_name: None,
        mode: ConnectionMode::Lan,
        max_players: 4,
        bind_ip: "127.0.0.1".into(),
        advertised_host: Some("127.0.0.1".into()),
        port: 0,
        host_has_game: true,
        ai_member_name: None,
        save_id: Some("save-123-1".into()),
        save_name: Some("Tartarus Run".into()),
        stale_member_ms: 15_000,
    })
    .unwrap();

    let host_snap = srv.snapshot();
    assert_eq!(host_snap.save_id.as_deref(), Some("save-123-1"));
    assert_eq!(host_snap.save_name.as_deref(), Some("Tartarus Run"));

    let (mut guest, guest_snap) =
        LobbyRoomClient::join(srv.invite_uri(), "GuestFriend", true).unwrap();
    assert_eq!(guest_snap.save_id.as_deref(), Some("save-123-1"));
    assert_eq!(guest_snap.save_name.as_deref(), Some("Tartarus Run"));
    let hb_snap = guest.poll_heartbeat(Some(true), None).unwrap();
    assert_eq!(hb_snap.save_id.as_deref(), Some("save-123-1"));
    assert_eq!(hb_snap.save_name.as_deref(), Some("Tartarus Run"));
    guest.leave().unwrap();
    srv.stop();

    // Steam lobby metadata sync carries save_id & save_name
    #[derive(Default)]
    struct SaveMockSteam {
        lobby_data: Arc<Mutex<BTreeMap<String, String>>>,
        is_host: bool,
    }
    impl SteamBackend for SaveMockSteam {
        fn run_callbacks(&mut self) {}
        fn is_logged_on(&self) -> bool { true }
        fn local_steam_id64(&self) -> u64 {
            if self.is_host { 76561198000000001 } else { 76561198000000002 }
        }
        fn local_persona_name(&self) -> String { "Player".into() }
        fn create_lobby(&mut self, _t: i32, _m: i32) -> h2t_core::H2tResult<u64> { Ok(1) }
        fn poll_create_lobby(&mut self, _c: u64) -> LobbyCreatePoll {
            LobbyCreatePoll::Created(109775241000000999)
        }
        fn join_lobby(&mut self, _l: u64) -> h2t_core::H2tResult<u64> { Ok(2) }
        fn poll_join_lobby(&mut self, _c: u64) -> LobbyJoinPoll {
            LobbyJoinPoll::Joined(109775241000000999)
        }
        fn leave_lobby(&mut self, _l: u64) {}
        fn set_lobby_data(&mut self, _l: u64, key: &str, value: &str) -> bool {
            self.lobby_data.lock().unwrap().insert(key.into(), value.into());
            true
        }
        fn get_lobby_data(&self, _l: u64, key: &str) -> Option<String> {
            self.lobby_data.lock().unwrap().get(key).cloned()
        }
        fn set_lobby_member_data(&mut self, _l: u64, _k: &str, _v: &str) {}
        fn get_lobby_member_data(&self, _l: u64, _m: u64, _k: &str) -> Option<String> { None }
        fn get_lobby_member_limit(&self, _l: u64) -> Option<u8> { Some(4) }
        fn get_lobby_owner(&self, _l: u64) -> u64 { 76561198000000001 }
        fn lobby_members(&self, _l: u64) -> Vec<SteamLobbyMember> { Vec::new() }
        fn list_friends(&self) -> Vec<SteamFriendInfo> { Vec::new() }
        fn invite_user_to_lobby(&mut self, _l: u64, _f: u64) -> bool { true }
        fn open_invite_dialog(&mut self, _l: u64) -> bool { true }
        fn drain_join_requests(&mut self) -> Vec<(u64, u64)> { Vec::new() }
        fn shutdown(&mut self) {}
    }

    let shared_data = Arc::new(Mutex::new(BTreeMap::new()));
    let mut host_ss = LauncherSteamSession::from_backend(Box::new(SaveMockSteam {
        lobby_data: shared_data.clone(),
        is_host: true,
    }))
    .unwrap();
    host_ss.set_metadata(LOBBY_KEY_SAVE_ID, "save-123-1");
    host_ss.set_metadata(LOBBY_KEY_SAVE_NAME, "Tartarus Run");
    host_ss.create_lobby(4, "friends_only").unwrap();
    let host_ss_snap = host_ss.poll();
    assert_eq!(host_ss_snap.save_id.as_deref(), Some("save-123-1"));
    assert_eq!(host_ss_snap.save_name.as_deref(), Some("Tartarus Run"));

    let mut guest_ss = LauncherSteamSession::from_backend(Box::new(SaveMockSteam {
        lobby_data: shared_data,
        is_host: false,
    }))
    .unwrap();
    guest_ss.join_lobby("109775241000000999").unwrap();
    let guest_ss_snap = guest_ss.poll();
    assert_eq!(guest_ss_snap.save_id.as_deref(), Some("save-123-1"));
    assert_eq!(guest_ss_snap.save_name.as_deref(), Some("Tartarus Run"));
}

#[test]
fn d135_agent_bridge_dir_and_room_agent_runner_agy_wiring() {
    use h2t_core::agent::find_preset;
    use h2t_core::room::{
        assemble_launch_plan, build_agent_launch_plan, check_launch_readiness, escape_lua_string,
        maybe_build_room_agent_runner_spec_with_probe, plan_host, ConnectionMode, HostOptions,
    };
    use h2t_core::runtime::{check_runtimes, official_install_plan_for, DetectedRuntime, RuntimeCheckReport};
    use std::collections::BTreeMap;

    let tmp = tempdir().unwrap();
    let ship = tmp.path().join("Game").join("Ship");
    let content = tmp.path().join("Game").join("Content");
    let mod_dir = tmp.path().join("Mod");
    let work_dir = tmp.path().join("Runtime");
    let repo_dir = tmp.path().join("Repo");
    let agy_dir = tmp.path().join("AgyBin");
    let py_dir = tmp.path().join("PyBin");

    fs::create_dir_all(&ship).unwrap();
    fs::create_dir_all(&content).unwrap();
    fs::create_dir_all(&mod_dir).unwrap();
    fs::create_dir_all(repo_dir.join("tools").join("player")).unwrap();
    fs::create_dir_all(&agy_dir).unwrap();
    fs::create_dir_all(&py_dir).unwrap();

    fs::write(ship.join("Hades2.exe"), b"stub").unwrap();
    fs::write(ship.join("d3d12.dll"), b"stub").unwrap();
    fs::write(mod_dir.join("main.lua"), b"-- mod").unwrap();
    fs::write(mod_dir.join("config.lua"), b"return { role = \"play\" }\n").unwrap();
    let runner_script = repo_dir.join("tools").join("player").join("run_dual_brain.py");
    fs::write(&runner_script, b"# dual brain\n").unwrap();

    #[cfg(target_os = "windows")]
    let (agy_bin, py_bin) = (agy_dir.join("agy.cmd"), py_dir.join("python.exe"));
    #[cfg(not(target_os = "windows"))]
    let (agy_bin, py_bin) = (agy_dir.join("agy"), py_dir.join("python3"));
    fs::write(&agy_bin, b"stub").unwrap();
    fs::write(&py_bin, b"stub").unwrap();

    // 1. assemble_launch_plan configures config.agentBridgeDir + H2T_AGENT_BRIDGE_DIR ONLY on ai_client
    let readiness = check_launch_readiness(&ship, &work_dir, &[mod_dir]).unwrap();
    let mut host_plan = plan_host(&HostOptions {
        mode: ConnectionMode::Lan,
        ship_dir: ship.clone(),
        work_dir: work_dir.clone(),
        player_port: 27780,
        web_bind: "127.0.0.1".into(),
        web_port: 27781,
        max_players: 4,
        with_client: true,
        with_ai_client: true,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".into(),
        lan_host: "127.0.0.1".into(),
        save_id: None,
        save_name: None,
        h2t_save_dir: None,
        boot_map: None,
        language: None,
        dry_run: false,
    })
    .unwrap();
    for p in &mut host_plan.processes {
        if p.role == "ai_client" {
            p.env.insert("H2T_AI_NAME".into(), "墨渊向导".into());
        }
    }

    let (assembled, prepared) = assemble_launch_plan(
        &host_plan,
        &readiness,
        "HostPlayer",
        27780,
        "0.0.0.0",
        "127.0.0.1",
        "127.0.0.1",
        27781,
        4,
        None,
    )
    .unwrap();

    assert_eq!(prepared.len(), 3);
    assert!(prepared[0].agent_bridge_dir.is_none());
    assert!(prepared[1].agent_bridge_dir.is_none());
    let expected_bridge = work_dir.join("instances").join("ai-guest").join("AgentBridge");
    assert_eq!(prepared[2].agent_bridge_dir.as_ref(), Some(&expected_bridge));
    assert!(expected_bridge.is_dir());
    assert_eq!(
        assembled.processes[2].env.get("H2T_AGENT_BRIDGE_DIR").map(String::as_str),
        Some(expected_bridge.to_string_lossy().as_ref())
    );
    let ai_cfg = fs::read_to_string(&prepared[2].config_lua_path).unwrap();
    let expected_lua_bridge = format!(
        "config.agentBridgeDir = \"{}\"\n",
        escape_lua_string(&expected_bridge.to_string_lossy())
    );
    assert!(ai_cfg.contains(&expected_lua_bridge));
    let auth_cfg = fs::read_to_string(&prepared[0].config_lua_path).unwrap();
    assert!(!auth_cfg.contains("config.agentBridgeDir"));

    // 2. build_agent_launch_plan emits all aligned run_dual_brain.py flags
    let preset = find_preset("guide-newcomer", &BTreeMap::new()).unwrap();
    let agent_plan = build_agent_launch_plan(
        &preset,
        &ship,
        &repo_dir,
        &work_dir,
        "moyuan_guide",
        "default",
        "gold",
        None,
        "127.0.0.1",
        27780,
        false,
        false,
    )
    .unwrap();
    for pair in [
        ["--profile-dir", &expected_bridge.to_string_lossy()],
        ["--seat", "0"],
        ["--goal", "duration"],
        ["--max-seconds", "0"],
        ["--wait-observe-sec", "90"],
        ["--preset", "guide-newcomer"],
        ["--ai-name", "墨渊"],
        ["--preferred-range", &preset.combat_style.preferred_range_px.to_string()],
        ["--primary-skill", &preset.combat_style.primary_skill],
        ["--voice-pack", "moyuan_guide"],
        ["--party-voice-url", "http://127.0.0.1:27781"],
    ] {
        assert!(
            agent_plan.agent_runner.args.windows(2).any(|w| w[0] == pair[0] && w[1] == pair[1]),
            "build_agent_launch_plan missing {:?} in {:?}",
            pair,
            agent_plan.agent_runner.args
        );
    }
    assert_eq!(
        agent_plan.agent_runner.env.get("PYTHONUNBUFFERED").map(String::as_str),
        Some("1")
    );
    assert_eq!(
        agent_plan.agent_runner.env.get("H2T_AGENT_BRIDGE_DIR").map(String::as_str),
        Some(expected_bridge.to_string_lossy().as_ref())
    );

    // 3. maybe_build_room_agent_runner_spec_with_probe: connected when agy + python + script present
    let rt_ready = check_runtimes(Some(&[agy_dir]));
    assert!(rt_ready.antigravity_ready);
    let (runner_opt, status) = maybe_build_room_agent_runner_spec_with_probe(
        true,
        &preset,
        "墨渊向导",
        "moyuan_guide",
        &expected_bridge,
        Some(&repo_dir),
        None,
        Some("0.0.0.0"),
        Some(27781),
        None,
        &rt_ready,
        Some(&py_bin),
    )
    .unwrap();
    assert_eq!(status, "agy_connected");
    let runner = runner_opt.expect("expected agent_runner spec");
    assert_eq!(runner.role, "agent_runner");
    assert_eq!(runner.executable, py_bin);
    assert_eq!(
        runner.env.get("PYTHONUNBUFFERED").map(String::as_str),
        Some("1")
    );
    assert_eq!(
        runner.env.get("H2T_AGY_BIN").map(String::as_str),
        Some(agy_bin.to_string_lossy().as_ref())
    );
    for pair in [
        ["--profile-dir", &expected_bridge.to_string_lossy()],
        ["--seat", "0"],
        ["--goal", "duration"],
        ["--max-seconds", "0"],
        ["--wait-observe-sec", "90"],
        ["--preset", "guide-newcomer"],
        ["--ai-name", "墨渊向导"],
        ["--preferred-range", &preset.combat_style.preferred_range_px.to_string()],
        ["--primary-skill", &preset.combat_style.primary_skill],
        ["--voice-pack", "moyuan_guide"],
        ["--party-voice-url", "http://127.0.0.1:27781"],
    ] {
        assert!(
            runner.args.windows(2).any(|w| w[0] == pair[0] && w[1] == pair[1]),
            "room agent_runner missing {:?} in {:?}",
            pair,
            runner.args
        );
    }

    // 4. Missing agy or missing script degrades gracefully to builtin Lua without error
    let rt_missing = RuntimeCheckReport {
        platform: "windows".into(),
        antigravity_ready: false,
        any_agent_ready: false,
        recommended_runtime: "antigravity".into(),
        needs_install_prompt: true,
        prompt_message_zh: String::new(),
        runtimes: vec![DetectedRuntime {
            id: "antigravity".into(),
            display_name: "Antigravity".into(),
            primary: true,
            installed: false,
            executable_path: None,
            candidates_checked: vec![],
            official_download_url: String::new(),
        }],
        official_install_plan: official_install_plan_for("antigravity", "windows").unwrap(),
    };
    let (none_agy, why_agy) = maybe_build_room_agent_runner_spec_with_probe(
        true,
        &preset,
        "墨渊向导",
        "moyuan_guide",
        &expected_bridge,
        Some(&repo_dir),
        None,
        Some("127.0.0.1"),
        Some(27781),
        None,
        &rt_missing,
        Some(&py_bin),
    )
    .unwrap();
    assert!(none_agy.is_none());
    assert!(why_agy.starts_with("fallback_builtin_lua:"));

    let (none_script, why_script) = maybe_build_room_agent_runner_spec_with_probe(
        true,
        &preset,
        "墨渊向导",
        "moyuan_guide",
        &expected_bridge,
        Some(&tmp.path().join("MissingRepo")),
        None,
        Some("127.0.0.1"),
        Some(27781),
        None,
        &rt_ready,
        Some(&py_bin),
    )
    .unwrap();
    assert!(none_script.is_none());
    assert!(why_script.starts_with("fallback_builtin_lua:"));
}

#[test]
fn voice_companion_spec_for_human_room_and_graceful_skip() {
    use h2t_core::room::{
        maybe_build_room_voice_companion_spec_with_probe, plan_host, ConnectionMode, HostOptions,
    };
    use h2t_core::voice::PlaybackMode;

    let tmp = tempdir().unwrap();
    let ship = tmp.path().join("Game").join("Ship");
    let work_dir = tmp.path().join("Runtime");
    let repo_dir = tmp.path().join("Repo");
    let exe_dir = tmp.path().join("Bin");
    let py_dir = tmp.path().join("PyBin");

    fs::create_dir_all(repo_dir.join("tools").join("player")).unwrap();
    fs::create_dir_all(exe_dir.join("agent-tools").join("player")).unwrap();
    fs::create_dir_all(&py_dir).unwrap();

    let repo_bus = repo_dir.join("tools").join("player").join("party_voice_bus.py");
    let pkg_bus = exe_dir.join("agent-tools").join("player").join("party_voice_bus.py");
    fs::write(&repo_bus, b"# party voice bus\n").unwrap();
    fs::write(&pkg_bus, b"# packaged party voice bus\n").unwrap();

    #[cfg(target_os = "windows")]
    let py_bin = py_dir.join("python.exe");
    #[cfg(not(target_os = "windows"))]
    let py_bin = py_dir.join("python3");
    fs::write(&py_bin, b"stub").unwrap();

    // 1. Human room (with_client=true, with_ai=false) resolves repo party_voice_bus.py
    let (vc_opt, status) = maybe_build_room_voice_companion_spec_with_probe(
        true,
        false,
        "HostPlayer",
        "moyuan_guide",
        PlaybackMode::AgentsOnly,
        Some(&repo_dir),
        Some(&exe_dir),
        Some("0.0.0.0"),
        Some(27781),
        Some(&py_bin),
    )
    .unwrap();
    assert_eq!(status, "voice_companion_ready");
    let vc = vc_opt.expect("expected voice_companion spec");
    assert_eq!(vc.role, "voice_companion");
    assert_eq!(vc.executable, py_bin);
    assert_eq!(vc.args[0], repo_bus.to_string_lossy().as_ref());
    assert_eq!(vc.args[1], "run");
    for pair in [
        ["--transport", "authweb"],
        ["--auth-url", "http://127.0.0.1:27781"],
        ["--seat", "1"],
        ["--name", "HostPlayer"],
        ["--kind", "human"],
        ["--voice-pack", "moyuan_guide"],
        ["--playback", "agents_only"],
        ["--trigger", "ptt"],
        ["--ptt-key", "V"],
        ["--ptt-gamepad", "DPAD_DOWN"],
    ] {
        assert!(
            vc.args.windows(2).any(|w| w[0] == pair[0] && w[1] == pair[1]),
            "voice_companion missing {:?} in {:?}",
            pair,
            vc.args
        );
    }
    assert_eq!(vc.env.get("PYTHONUNBUFFERED").map(String::as_str), Some("1"));
    assert_eq!(vc.env.get("H2T_VOICE_PACK").map(String::as_str), Some("moyuan_guide"));

    // 2. Packaged agent-tools fallback when repo_dir is absent
    let (pkg_opt, pkg_status) = maybe_build_room_voice_companion_spec_with_probe(
        true,
        false,
        "HostPlayer",
        "bright_companion",
        PlaybackMode::Everyone,
        None,
        Some(&exe_dir),
        None,
        Some(27800),
        Some(&py_bin),
    )
    .unwrap();
    assert_eq!(pkg_status, "voice_companion_ready");
    let pkg_vc = pkg_opt.expect("expected packaged voice_companion spec");
    assert_eq!(pkg_vc.args[0], pkg_bus.to_string_lossy().as_ref());
    assert!(pkg_vc
        .args
        .windows(2)
        .any(|w| w[0] == "--auth-url" && w[1] == "http://127.0.0.1:27800"));
    assert!(pkg_vc
        .args
        .windows(2)
        .any(|w| w[0] == "--playback" && w[1] == "everyone"));

    // 3. AI room or headless authority-only room skips voice_companion cleanly
    let (ai_opt, ai_status) = maybe_build_room_voice_companion_spec_with_probe(
        true,
        true,
        "HostPlayer",
        "moyuan_guide",
        PlaybackMode::AgentsOnly,
        Some(&repo_dir),
        None,
        None,
        Some(27781),
        Some(&py_bin),
    )
    .unwrap();
    assert!(ai_opt.is_none());
    assert_eq!(ai_status, "handled_by_agent_runner");

    let (no_client_opt, no_client_status) = maybe_build_room_voice_companion_spec_with_probe(
        false,
        false,
        "HostPlayer",
        "moyuan_guide",
        PlaybackMode::AgentsOnly,
        Some(&repo_dir),
        None,
        None,
        Some(27781),
        Some(&py_bin),
    )
    .unwrap();
    assert!(no_client_opt.is_none());
    assert_eq!(no_client_status, "no_local_client");

    // 4. Missing python or missing party_voice_bus.py degrades gracefully without error
    let (no_py_opt, no_py_status) = maybe_build_room_voice_companion_spec_with_probe(
        true,
        false,
        "HostPlayer",
        "moyuan_guide",
        PlaybackMode::AgentsOnly,
        Some(&repo_dir),
        None,
        None,
        Some(27781),
        None,
    )
    .unwrap();
    assert!(no_py_opt.is_none());
    assert!(no_py_status.starts_with("skipped:"));

    let (no_script_opt, no_script_status) = maybe_build_room_voice_companion_spec_with_probe(
        true,
        false,
        "HostPlayer",
        "moyuan_guide",
        PlaybackMode::AgentsOnly,
        Some(&tmp.path().join("MissingRepo")),
        None,
        None,
        Some(27781),
        Some(&py_bin),
    )
    .unwrap();
    assert!(no_script_opt.is_none());
    assert!(no_script_status.starts_with("skipped:"));

    // 5. plan_host(dry_run=true) remains deterministic (only authority + client)
    let dry_plan = plan_host(&HostOptions {
        mode: ConnectionMode::Lan,
        ship_dir: ship,
        work_dir,
        player_port: 27780,
        web_bind: "127.0.0.1".into(),
        web_port: 27781,
        max_players: 4,
        with_client: true,
        with_ai_client: false,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".into(),
        lan_host: "127.0.0.1".into(),
        save_id: None,
        save_name: None,
        h2t_save_dir: None,
        boot_map: None,
        language: None,
        dry_run: true,
    })
    .unwrap();
    let roles: Vec<&str> = dry_plan.processes.iter().map(|p| p.role.as_str()).collect();
    assert_eq!(roles, vec!["authority", "client"]);
}

#[test]
fn d135_ring_log_wrap_around_monotonic_seq_and_saved_games_guard() {
    use h2t_core::ring_log::{
        append_launcher_log, append_launcher_log_with_capacity, read_launcher_logs,
        ring_log_path, LauncherLogInput, DEFAULT_RING_CAPACITY,
    };

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let forbidden = tmp.path().join("Saved Games").join("Hades II");

    assert_eq!(DEFAULT_RING_CAPACITY, 256);

    // 1. Saved Games guard
    assert_eq!(
        ring_log_path(&forbidden).unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        append_launcher_log(
            &forbidden,
            LauncherLogInput {
                source: "gui".into(),
                action: "test".into(),
                cli_equiv: "h2t test".into(),
                ok: true,
                summary: "nope".into(),
                error: None,
            },
        )
        .unwrap_err()
        .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        read_launcher_logs(&forbidden, None).unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );

    // 2. Empty read returns empty Vec
    assert!(read_launcher_logs(&cfg_dir, None).unwrap().is_empty());

    // 3. Write 300 entries into capacity 256 -> wraps cleanly, retains 45..=300
    for i in 1..=300u64 {
        let entry = append_launcher_log_with_capacity(
            &cfg_dir,
            LauncherLogInput {
                source: if i % 2 == 0 { "gui" } else { "cli" }.into(),
                action: format!("act_{i}"),
                cli_equiv: format!("h2t act {i}"),
                ok: i % 10 != 0,
                summary: format!("step {i}"),
                error: if i % 10 == 0 { Some(format!("err {i}")) } else { None },
            },
            DEFAULT_RING_CAPACITY,
        )
        .unwrap();
        assert_eq!(entry.seq, i);
    }

    let all = read_launcher_logs(&cfg_dir, None).unwrap();
    assert_eq!(all.len(), 256);
    assert_eq!(all.first().unwrap().seq, 45);
    assert_eq!(all.last().unwrap().seq, 300);
    for pair in all.windows(2) {
        assert_eq!(pair[1].seq, pair[0].seq + 1);
    }

    let last5 = read_launcher_logs(&cfg_dir, Some(5)).unwrap();
    assert_eq!(last5.len(), 5);
    assert_eq!(last5[0].seq, 296);
    assert_eq!(last5[4].seq, 300);
    assert!(!last5[4].ok);
    assert_eq!(last5[4].error.as_deref(), Some("err 300"));
    assert!(read_launcher_logs(&cfg_dir, Some(0)).unwrap().is_empty());
}

#[test]
fn d135_game_language_validation_normalization_and_launch_args() {
    // 1. Validation & canonicalization
    assert_eq!(validate_game_language("zh").unwrap(), "zh-CN");
    assert_eq!(validate_game_language("zh_cn").unwrap(), "zh-CN");
    assert_eq!(validate_game_language("ZH-HANS").unwrap(), "zh-CN");
    assert_eq!(validate_game_language("zh-TW").unwrap(), "zh-TW");
    assert_eq!(validate_game_language("en-US").unwrap(), "en");
    assert_eq!(validate_game_language("pt_br").unwrap(), "pt-BR");
    assert_eq!(validate_game_language("ja").unwrap(), "ja");
    assert_eq!(normalize_game_language(None), "zh-CN");
    assert_eq!(normalize_game_language(Some("invalid lang!")), "zh-CN");
    assert!(validate_game_language("zh-CN /Hack=1").is_err());
    assert!(validate_game_language("a").is_err());
    assert!(validate_game_language("").is_err());

    // 2. LauncherConfig persistence via set_config_key / get_config_key + TOML roundtrip
    let dir = tempdir().unwrap();
    let cfg_dir = dir.path().join("cfg");
    let mut cfg = LauncherConfig::default();
    assert_eq!(get_config_key(&cfg, "language").unwrap(), None);
    set_config_key(&mut cfg, "language", "en").unwrap();
    assert_eq!(cfg.language.as_deref(), Some("en"));
    assert_eq!(get_config_key(&cfg, "app.language").unwrap().as_deref(), Some("en"));
    assert!(set_config_key(&mut cfg, "language", "en;rm").is_err());
    save_config(&cfg_dir, &cfg).unwrap();
    let loaded = load_config(&cfg_dir).unwrap();
    assert_eq!(loaded.language.as_deref(), Some("en"));

    // 3. plan_host, plan_lobby_client_processes, and plan_join propagate `/lang=<id>` to every process
    let ship = dir.path().join("Ship");
    let work = dir.path().join("work");
    let host_opts_zh = HostOptions {
        mode: ConnectionMode::Lan,
        ship_dir: ship.clone(),
        work_dir: work.clone(),
        player_port: 27780,
        web_bind: "127.0.0.1".into(),
        web_port: 27781,
        max_players: 4,
        with_client: true,
        with_ai_client: true,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".into(),
        lan_host: "127.0.0.1".into(),
        save_id: None,
        save_name: None,
        h2t_save_dir: None,
        boot_map: None,
        language: Some("zh_cn".into()),
        dry_run: true,
    };
    let host_plan_zh = plan_host(&host_opts_zh).unwrap();
    assert_eq!(host_plan_zh.processes.len(), 3);
    for proc_spec in &host_plan_zh.processes {
        assert!(
            proc_spec.args.contains(&"/lang=zh-CN".to_string()),
            "role {} missing /lang=zh-CN: {:?}",
            proc_spec.role,
            proc_spec.args
        );
    }

    let mut host_opts_en = host_opts_zh.clone();
    host_opts_en.language = Some("en".into());
    let host_plan_en = plan_host(&host_opts_en).unwrap();
    for proc_spec in &host_plan_en.processes {
        assert!(proc_spec.args.contains(&"/lang=en".to_string()));
        assert!(!proc_spec.args.contains(&"/lang=zh-CN".to_string()));
    }

    let stage2_en =
        h2t_core::room::plan_lobby_client_processes(&host_opts_en, None).unwrap();
    assert_eq!(stage2_en.len(), 2);
    for proc_spec in &stage2_en {
        assert!(proc_spec.args.contains(&"/lang=en".to_string()));
    }

    let join_plan_zh = plan_join(&JoinOptions {
        mode: ConnectionMode::Lan,
        ship_dir: ship,
        work_dir: work,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        gateway_url: None,
        host: Some("127.0.0.1".into()),
        port: 27780,
        language: Some("zh-CN".into()),
        dry_run: true,
    })
    .unwrap();
    assert!(join_plan_zh.processes[0].args.contains(&"/lang=zh-CN".to_string()));
}

#[test]
fn d135_voice_models_probe_saved_games_guard_hf_endpoint_and_dry_run_plan() {
    use h2t_core::voice_models::{
        build_hf_resolve_url, build_voice_model_download_plan_with_env,
        download_asr_model_with_env, probe_voice_models_with_env, TTS_CACHE_DIR_NAME,
        VoiceModelKind, VoiceModelProbeEnv,
    };
    use std::io::{Read as _, Write as _};
    use std::net::TcpListener;

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let hf_cache = tmp.path().join("hf_cache");
    fs::create_dir_all(&cfg_dir).unwrap();
    fs::create_dir_all(&hf_cache).unwrap();

    let probe = VoiceModelProbeEnv {
        hf_hub_cache: Some(hf_cache.clone()),
        hf_home: None,
        home_dir: Some(tmp.path().to_path_buf()),
        local_app_data: None,
        hf_endpoint: Some("https://hf-mirror.com/".to_string()),
    };

    // 1. Empty dir -> ready = false
    let empty_report = probe_voice_models_with_env(&cfg_dir, &probe).unwrap();
    assert!(!empty_report.tts.ready);
    assert!(!empty_report.asr.ready);

    // 2. Saved Games path is refused by security guard
    let forbidden = tmp.path().join("Saved Games").join("Hades II").join("launcher");
    let sg_err = probe_voice_models_with_env(&forbidden, &probe).unwrap_err();
    assert_eq!(sg_err.exit_code(), ExitCode::SecurityRefusal);
    let sg_plan_err =
        build_voice_model_download_plan_with_env(VoiceModelKind::Asr, &forbidden, &probe, true)
            .unwrap_err();
    assert_eq!(sg_plan_err.exit_code(), ExitCode::SecurityRefusal);

    // 3. Partial / .incomplete files -> ready = false
    let sense_dir = cfg_dir.join("models").join("sensevoice");
    fs::create_dir_all(&sense_dir).unwrap();
    fs::write(sense_dir.join("model.int8.onnx.tmp"), vec![1u8; 4096]).unwrap();

    let tts_repo_dir = hf_cache.join(TTS_CACHE_DIR_NAME);
    let tts_snap = tts_repo_dir.join("snapshots").join("rev1");
    let tts_blobs = tts_repo_dir.join("blobs");
    fs::create_dir_all(&tts_snap).unwrap();
    fs::create_dir_all(&tts_blobs).unwrap();
    fs::write(tts_snap.join("model.safetensors.incomplete"), vec![1u8; 2048]).unwrap();
    fs::write(tts_blobs.join("abc.incomplete"), vec![2u8; 4096]).unwrap();

    let partial_report = probe_voice_models_with_env(&cfg_dir, &probe).unwrap();
    assert!(!partial_report.asr.ready);
    assert!(!partial_report.tts.ready);

    // 4. Complete safetensors while blobs/*.incomplete still exists -> still ready = false
    fs::write(tts_snap.join("model.safetensors"), vec![3u8; 8192]).unwrap();
    let mid_tts = probe_voice_models_with_env(&cfg_dir, &probe).unwrap();
    assert!(!mid_tts.tts.ready);

    // 5. Removing .incomplete and adding non-empty ASR files -> ready = true
    fs::remove_file(tts_snap.join("model.safetensors.incomplete")).unwrap();
    fs::remove_file(tts_blobs.join("abc.incomplete")).unwrap();
    fs::write(sense_dir.join("tokens.txt"), b"0 a\n1 b\n").unwrap();
    fs::write(sense_dir.join("model.int8.onnx"), vec![4u8; 256 * 1024]).unwrap();

    let ready_report = probe_voice_models_with_env(&cfg_dir, &probe).unwrap();
    assert!(ready_report.tts.ready);
    assert!(ready_report.asr.ready);
    assert!(ready_report.asr.downloaded_mb >= 0.2);

    // 6. HF_ENDPOINT URL joining & dry-run plan
    let url = build_hf_resolve_url(
        Some("https://hf-mirror.com/"),
        VoiceModelKind::Asr.repo_id(),
        "tokens.txt",
    )
    .unwrap();
    assert_eq!(
        url,
        "https://hf-mirror.com/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/tokens.txt"
    );
    assert!(build_hf_resolve_url(Some("https://bad host/"), "a/b", "f").is_err());

    let plan = build_voice_model_download_plan_with_env(
        VoiceModelKind::Asr,
        &cfg_dir,
        &probe,
        true,
    )
    .unwrap();
    assert!(plan.dry_run);
    assert_eq!(plan.hf_endpoint, "https://hf-mirror.com");
    assert_eq!(plan.files.len(), 2);
    assert_eq!(plan.files[0].filename, "tokens.txt");
    assert_eq!(plan.files[1].filename, "model.int8.onnx");
    assert!(plan.files[0].url.starts_with("https://hf-mirror.com/"));

    // 7. Streaming ASR download from mock local HTTP server + atomic rename + progress callbacks
    let cfg_dl = tmp.path().join("cfg_dl");
    fs::create_dir_all(&cfg_dl).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = std::thread::spawn(move || {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut req_buf = [0u8; 2048];
            let n = stream.read(&mut req_buf).unwrap_or(0);
            let req = String::from_utf8_lossy(&req_buf[..n]);
            let body: Vec<u8> = if req.contains("tokens.txt") {
                b"0 <blank>\n1 hello\n".to_vec()
            } else {
                vec![7u8; 200 * 1024]
            };
            let header = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            stream.write_all(header.as_bytes()).unwrap();
            stream.write_all(&body).unwrap();
        }
    });

    let dl_probe = VoiceModelProbeEnv {
        hf_endpoint: Some(format!("http://127.0.0.1:{port}")),
        ..Default::default()
    };
    let mut progress_events = Vec::new();
    let dl_status = download_asr_model_with_env(&cfg_dl, &dl_probe, |done, total| {
        progress_events.push((done, total));
    })
    .unwrap();
    server.join().unwrap();

    assert!(dl_status.ready);
    assert!(!progress_events.is_empty());
    assert!(dl_status.install_dir.join("tokens.txt").is_file());
    assert!(dl_status.install_dir.join("model.int8.onnx").is_file());
    assert!(!dl_status.install_dir.join("model.int8.onnx.tmp").exists());
}

#[test]
fn obs_recording_config_defaults_backward_compat_and_set_key() {
    use h2t_core::config::{get_config_key, load_config, set_config_key, LauncherConfig, RecordingConfig};

    let def = RecordingConfig::default();
    assert!(!def.auto_record);
    assert!(def.obs_path.is_none());
    assert!(def.minimize_to_tray);
    assert!(def.auto_stop_on_exit);

    // Backward compatibility: legacy launcher-config.json without `recording` field
    let tmp = tempdir().unwrap();
    let mut legacy_json = serde_json::to_value(LauncherConfig::default()).unwrap();
    legacy_json.as_object_mut().unwrap().remove("recording");
    fs::write(
        tmp.path().join("launcher-config.json"),
        serde_json::to_string_pretty(&legacy_json).unwrap(),
    )
    .unwrap();
    let loaded = load_config(tmp.path()).unwrap();
    assert_eq!(loaded.recording, RecordingConfig::default());

    let mut cfg = LauncherConfig::default();
    set_config_key(&mut cfg, "recording.autoRecord", "true").unwrap();
    assert!(cfg.recording.auto_record);
    assert_eq!(
        get_config_key(&cfg, "recording.autoRecord").unwrap().as_deref(),
        Some("true")
    );

    set_config_key(&mut cfg, "recording.minimizeToTray", "false").unwrap();
    assert!(!cfg.recording.minimize_to_tray);

    set_config_key(&mut cfg, "recording.autoStopOnExit", "false").unwrap();
    assert!(!cfg.recording.auto_stop_on_exit);

    let custom_obs = tmp.path().join("obs-studio").join("bin").join("64bit").join("obs64.exe");
    set_config_key(&mut cfg, "recording.obsPath", &custom_obs.to_string_lossy()).unwrap();
    assert_eq!(cfg.recording.obs_path.as_deref(), Some(custom_obs.as_path()));

    // Reject retail Saved Games path
    let bad_path = tmp.path().join("Saved Games").join("Hades II").join("obs64.exe");
    assert_eq!(
        set_config_key(&mut cfg, "recording.obsPath", &bad_path.to_string_lossy())
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );

    set_config_key(&mut cfg, "recording.obsPath", "").unwrap();
    assert!(cfg.recording.obs_path.is_none());
}

#[test]
fn obs_detect_with_env_priority_and_not_found() {
    use h2t_core::config::RecordingConfig;
    use h2t_core::obs::{detect_obs_with_env, ObsProbeEnv};

    let tmp = tempdir().unwrap();

    // Create fake obs64.exe files in isolated temp folders
    let cfg_exe = tmp.path().join("cfg-obs").join("bin").join("64bit").join("obs64.exe");
    let env_exe = tmp.path().join("env-obs").join("bin").join("64bit").join("obs64.exe");
    let cand_exe = tmp.path().join("cand-obs").join("bin").join("64bit").join("obs64.exe");
    let reg_exe = tmp.path().join("reg-obs").join("bin").join("64bit").join("obs64.exe");
    let path_dir = tmp.path().join("path-obs");
    let path_exe = path_dir.join("obs64.exe");

    for p in [&cfg_exe, &env_exe, &cand_exe, &reg_exe, &path_exe] {
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, b"stub").unwrap();
    }

    // 1. Not found when nothing configured or present
    let empty_probe = ObsProbeEnv {
        winget_available: Some(false),
        ..Default::default()
    };
    let none_det = detect_obs_with_env(&RecordingConfig::default(), &empty_probe);
    assert!(!none_det.installed);
    assert!(none_det.obs_exe.is_none());
    assert!(none_det.install_dir.is_none());
    assert!(!none_det.winget_available);

    // 2. PATH fallback
    let path_probe = ObsProbeEnv {
        path_dirs: vec![path_dir.clone()],
        winget_available: Some(true),
        ..Default::default()
    };
    let path_det = detect_obs_with_env(&RecordingConfig::default(), &path_probe);
    assert!(path_det.installed);
    assert_eq!(path_det.obs_exe.as_deref(), Some(path_exe.as_path()));
    assert!(path_det.winget_available);

    // 3. Registry beats PATH; candidate beats registry; env beats candidate; cfg beats env
    let full_probe = ObsProbeEnv {
        env_obs_exe: Some(env_exe.clone()),
        candidate_exes: vec![cand_exe.clone()],
        registry_exes: vec![reg_exe.clone()],
        path_dirs: vec![path_dir],
        winget_available: Some(true),
    };
    let env_det = detect_obs_with_env(&RecordingConfig::default(), &full_probe);
    assert_eq!(env_det.obs_exe.as_deref(), Some(env_exe.as_path()));
    assert_eq!(
        env_det.install_dir.as_deref(),
        Some(tmp.path().join("env-obs").as_path())
    );

    let cfg = RecordingConfig {
        obs_path: Some(cfg_exe.clone()),
        ..Default::default()
    };
    let cfg_det = detect_obs_with_env(&cfg, &full_probe);
    assert_eq!(cfg_det.obs_exe.as_deref(), Some(cfg_exe.as_path()));
    assert_eq!(
        cfg_det.install_dir.as_deref(),
        Some(tmp.path().join("cfg-obs").as_path())
    );
}

#[test]
fn obs_build_launch_spec_sets_parent_current_dir_and_flags() {
    use h2t_core::config::RecordingConfig;
    use h2t_core::obs::build_obs_launch_spec;

    let obs_exe = PathBuf::from(r"C:\Program Files\obs-studio\bin\64bit\obs64.exe");
    let cfg_tray = RecordingConfig {
        minimize_to_tray: true,
        ..Default::default()
    };
    let spec = build_obs_launch_spec(&obs_exe, &cfg_tray).unwrap();
    assert_eq!(spec.program, obs_exe);
    assert_eq!(spec.current_dir, obs_exe.parent().unwrap());
    assert!(spec.args.contains(&"--collection".to_string()));
    assert!(spec.args.contains(&"--profile".to_string()));
    assert!(spec.args.contains(&"--scene".to_string()));
    assert!(spec.args.contains(&"H2T-Launcher".to_string()));
    assert!(spec.args.contains(&"--startrecording".to_string()));
    assert!(spec.args.contains(&"--disable-updater".to_string()));
    assert!(spec.args.contains(&"--disable-shutdown-check".to_string()));
    assert!(spec.args.contains(&"--multi".to_string()));
    assert!(spec.args.contains(&"--minimize-to-tray".to_string()));

    let cfg_no_tray = RecordingConfig {
        minimize_to_tray: false,
        ..Default::default()
    };
    let spec_no_tray = build_obs_launch_spec(&obs_exe, &cfg_no_tray).unwrap();
    assert!(!spec_no_tray.args.contains(&"--minimize-to-tray".to_string()));

    assert!(build_obs_launch_spec(std::path::Path::new(""), &cfg_tray).is_err());
}

#[test]
fn obs_pick_windows_installer_asset_matches_x64_release() {
    use h2t_core::obs::pick_windows_installer_asset;

    let release = serde_json::json!({
        "tag_name": "31.0.1",
        "assets": [
            {
                "name": "OBS-Studio-31.0.1-Windows-x64.zip",
                "browser_download_url": "https://github.com/obsproject/obs-studio/releases/download/31.0.1/OBS-Studio-31.0.1-Windows-x64.zip"
            },
            {
                "name": "OBS-Studio-31.0.1-Windows-x64-pdbs.zip",
                "browser_download_url": "https://github.com/obsproject/obs-studio/releases/download/31.0.1/OBS-Studio-31.0.1-Windows-x64-pdbs.zip"
            },
            {
                "name": "OBS-Studio-31.0.1-macOS-Apple.dmg",
                "browser_download_url": "https://github.com/obsproject/obs-studio/releases/download/31.0.1/OBS-Studio-31.0.1-macOS-Apple.dmg"
            },
            {
                "name": "OBS-Studio-31.0.1-Windows-x64-Installer.exe",
                "browser_download_url": "https://github.com/obsproject/obs-studio/releases/download/31.0.1/OBS-Studio-31.0.1-Windows-x64-Installer.exe"
            }
        ]
    });

    let picked = pick_windows_installer_asset(&release).unwrap();
    assert_eq!(picked.0, "OBS-Studio-31.0.1-Windows-x64-Installer.exe");
    assert_eq!(
        picked.1,
        "https://github.com/obsproject/obs-studio/releases/download/31.0.1/OBS-Studio-31.0.1-Windows-x64-Installer.exe"
    );

    let legacy_release = serde_json::json!({
        "assets": [
            {
                "name": "OBS-Studio-29.1.3-Full-Installer-x64.exe",
                "browser_download_url": "https://github.com/obsproject/obs-studio/releases/download/29.1.3/OBS-Studio-29.1.3-Full-Installer-x64.exe"
            }
        ]
    });
    let picked_legacy = pick_windows_installer_asset(&legacy_release).unwrap();
    assert_eq!(picked_legacy.0, "OBS-Studio-29.1.3-Full-Installer-x64.exe");

    let no_win = serde_json::json!({
        "assets": [
            {
                "name": "OBS-Studio-31.0.1-macOS-Apple.dmg",
                "browser_download_url": "https://github.com/obsproject/obs-studio/releases/download/31.0.1/OBS-Studio-31.0.1-macOS-Apple.dmg"
            }
        ]
    });
    assert!(pick_windows_installer_asset(&no_win).is_none());
}

#[test]
fn d135_ai_client_writes_pid_file_and_injects_own_game_pid_into_agent_runner() {
    use h2t_core::room::{
        spawn_launch_plan_with_delay, ConnectionMode, LaunchPlan, ProcessLaunchSpec,
    };
    use std::collections::BTreeMap;
    use std::time::Duration;

    let tmp = tempdir().unwrap();
    let logs_dir = tmp.path().join("logs");
    let bridge_dir = tmp.path().join("instances").join("ai-guest").join("AgentBridge");

    let out1 = tmp.path().join("runner1.txt");
    let out2 = tmp.path().join("runner2.txt");

    #[cfg(target_os = "windows")]
    let (exe, sleep_args, runner_args_1, runner_args_2) = (
        PathBuf::from(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"),
        vec![
            "-NoProfile".to_string(),
            "-Command".to_string(),
            "Start-Sleep -Seconds 30".to_string(),
        ],
        vec![
            "-NoProfile".to_string(),
            "-Command".to_string(),
            format!(
                "[System.IO.File]::WriteAllText('{}', $env:H2T_OWN_GAME_PID); Start-Sleep -Seconds 30",
                out1.to_string_lossy().replace('\'', "''")
            ),
        ],
        vec![
            "-NoProfile".to_string(),
            "-Command".to_string(),
            format!(
                "[System.IO.File]::WriteAllText('{}', $env:H2T_OWN_GAME_PID); Start-Sleep -Seconds 30",
                out2.to_string_lossy().replace('\'', "''")
            ),
        ],
    );
    #[cfg(not(target_os = "windows"))]
    let (exe, sleep_args, runner_args_1, runner_args_2) = (
        PathBuf::from("/bin/sh"),
        vec!["-c".to_string(), "sleep 30".to_string()],
        vec![
            "-c".to_string(),
            format!("printf '%s' \"$H2T_OWN_GAME_PID\" > '{}'; sleep 30", out1.display()),
        ],
        vec![
            "-c".to_string(),
            format!("printf '%s' \"$H2T_OWN_GAME_PID\" > '{}'; sleep 30", out2.display()),
        ],
    );

    // 1. spawn_launch_plan_with_delay writes ai-guest.pid and injects H2T_OWN_GAME_PID into agent_runner
    let mut ai_env = BTreeMap::new();
    ai_env.insert(
        "H2T_AGENT_BRIDGE_DIR".to_string(),
        bridge_dir.to_string_lossy().to_string(),
    );
    let mut runner_env = BTreeMap::new();
    runner_env.insert(
        "H2T_AGENT_BRIDGE_DIR".to_string(),
        bridge_dir.to_string_lossy().to_string(),
    );

    let plan = LaunchPlan {
        action: "host".into(),
        mode: ConnectionMode::Lan,
        dry_run: false,
        with_client: false,
        with_ai_client: true,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![
            ProcessLaunchSpec {
                role: "ai_client".into(),
                label: "Test AI Client".into(),
                executable: exe.clone(),
                args: sleep_args.clone(),
                env: ai_env,
                command_line_preview: "ai_client".into(),
            },
            ProcessLaunchSpec {
                role: "agent_runner".into(),
                label: "Test Agent Runner".into(),
                executable: exe.clone(),
                args: runner_args_1,
                env: runner_env.clone(),
                command_line_preview: "agent_runner".into(),
            },
        ],
    };

    let mut session = spawn_launch_plan_with_delay(&plan, &logs_dir, Duration::ZERO).unwrap();
    let records = session.records();
    assert_eq!(records.len(), 2);
    let ai_pid = records[0].pid;
    assert_eq!(records[0].role, "ai_client");
    assert_eq!(records[1].role, "agent_runner");

    let pid_file = bridge_dir.join("ai-guest.pid");
    assert!(pid_file.is_file(), "expected ai-guest.pid at {}", pid_file.display());
    assert_eq!(fs::read_to_string(&pid_file).unwrap().trim(), ai_pid.to_string());

    let expected_pid = ai_pid.to_string();
    let mut log_ok = false;
    for _ in 0..80 {
        if let Ok(txt) = fs::read_to_string(&out1) {
            if txt.trim() == expected_pid {
                log_ok = true;
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(
        log_ok,
        "expected H2T_OWN_GAME_PID={expected_pid} in {}",
        out1.display()
    );

    // 2. RunningSession::append_specs reuses existing alive ai_client PID when appending another agent_runner
    let appended = session
        .append_specs(&[ProcessLaunchSpec {
            role: "agent_runner".into(),
            label: "Appended Agent Runner".into(),
            executable: exe,
            args: runner_args_2,
            env: runner_env,
            command_line_preview: "agent_runner_2".into(),
        }])
        .unwrap();
    assert_eq!(appended.len(), 1);
    let mut appended_ok = false;
    for _ in 0..80 {
        if let Ok(txt) = fs::read_to_string(&out2) {
            if txt.trim() == expected_pid {
                appended_ok = true;
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(
        appended_ok,
        "expected H2T_OWN_GAME_PID={expected_pid} in {}",
        out2.display()
    );

    session.stop_all();
}

#[test]
fn d137_session_log_naming_metadata_ring_pruning_and_saved_games_guard() {
    use h2t_core::config::{
        get_config_key, load_config, save_config, set_config_key, LauncherConfig,
        DEFAULT_MAX_SESSION_LOGS,
    };
    use h2t_core::ring_log::{
        append_launcher_log_with_session, read_launcher_logs, ring_log_path, LauncherLogInput,
    };
    use h2t_core::session_log::{
        create_session_dir, detect_git_commit, format_utc_compact_stamp, format_utc_iso,
        latest_session_file_path, list_session_logs, read_latest_session_pointer,
        read_session_log_tail, sessions_root_dir, validate_role_name, validate_session_id,
        LatestSessionPointer, SessionCreateOptions, SessionLogMetadata, SESSION_META_FILE_NAME,
    };
    use h2t_core::LAUNCHER_VERSION;

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let forbidden = tmp.path().join("Saved Games").join("Hades II");

    // 1. UTC calendar formatting sanity (epoch, leap day 2024-02-29, 2026-12-06)
    assert_eq!(format_utc_compact_stamp(0), "19700101-000000");
    assert_eq!(format_utc_iso(0), "1970-01-01T00:00:00.000Z");
    // 2024-02-29T12:34:56.789Z = 19782 days * 86400 + 12*3600 + 34*60 + 56 = 1709210096s
    let leap_ms: u64 = 1_709_210_096_789;
    assert_eq!(format_utc_compact_stamp(leap_ms), "20240229-123456");
    assert_eq!(format_utc_iso(leap_ms), "2024-02-29T12:34:56.789Z");

    // 2. LauncherConfig max_session_logs default=20, legacy JSON compat, clamping 0 -> 1
    assert_eq!(DEFAULT_MAX_SESSION_LOGS, 20);
    let mut cfg = LauncherConfig::default();
    assert_eq!(cfg.max_session_logs, 20);
    assert_eq!(get_config_key(&cfg, "max_session_logs").unwrap().as_deref(), Some("20"));
    set_config_key(&mut cfg, "max_session_logs", "0").unwrap();
    assert_eq!(cfg.max_session_logs, 1);
    set_config_key(&mut cfg, "logs.maxSessionLogs", "15").unwrap();
    assert_eq!(cfg.max_session_logs, 15);
    assert_eq!(
        set_config_key(&mut cfg, "max_session_logs", "not-a-num")
            .unwrap_err()
            .exit_code(),
        ExitCode::ValidationError
    );
    // Hand-edited 0 in launcher-config.json is clamped to 1 on load_config
    let cfg_path = save_config(&cfg_dir, &cfg).unwrap();
    let mut raw_json: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(&cfg_path).unwrap()).unwrap();
    raw_json["maxSessionLogs"] = serde_json::json!(0);
    fs::write(&cfg_path, serde_json::to_string_pretty(&raw_json).unwrap()).unwrap();
    assert_eq!(load_config(&cfg_dir).unwrap().max_session_logs, 1);
    // Legacy config without maxSessionLogs defaults to 20
    raw_json.as_object_mut().unwrap().remove("maxSessionLogs");
    fs::write(&cfg_path, serde_json::to_string_pretty(&raw_json).unwrap()).unwrap();
    assert_eq!(load_config(&cfg_dir).unwrap().max_session_logs, 20);

    // 3. Saved Games guard & path traversal refusal
    assert_eq!(
        create_session_dir(
            &forbidden,
            20,
            &SessionCreateOptions {
                mode: "steam",
                roles: &["authority".into()],
                git_commit_override: Some("931d8fe"),
                started_at_ms_override: Some(leap_ms),
                ..Default::default()
            },
        )
        .unwrap_err()
        .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        list_session_logs(&forbidden).unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        read_session_log_tail(&forbidden, "latest", "authority", Some(10))
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        read_latest_session_pointer(&forbidden).unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        validate_session_id("../evil").unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        validate_role_name("..\\secret").unwrap_err().exit_code(),
        ExitCode::SecurityRefusal
    );

    // 4. Same-second collision naming + session.json & latest_session.json verification
    let same_sec_ms: u64 = 1_796_565_909_123; // 2026-12-06T14:05:09.123Z
    let roles = vec!["authority".to_string(), "client".to_string(), "ai_client".to_string()];
    let s1 = create_session_dir(
        &cfg_dir,
        20,
        &SessionCreateOptions {
            mode: "steam",
            roles: &roles,
            git_commit_override: Some("931d8fe"),
            started_at_ms_override: Some(same_sec_ms),
            ..Default::default()
        },
    )
    .unwrap();
    let s2 = create_session_dir(
        &cfg_dir,
        20,
        &SessionCreateOptions {
            mode: "steam",
            roles: &roles,
            git_commit_override: Some("931d8fe"),
            started_at_ms_override: Some(same_sec_ms),
            ..Default::default()
        },
    )
    .unwrap();
    let s3 = create_session_dir(
        &cfg_dir,
        20,
        &SessionCreateOptions {
            mode: "lan",
            roles: &roles,
            git_commit_override: Some("931d8fe"),
            started_at_ms_override: Some(same_sec_ms),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(s1.session_id, "20261206-140509_931d8fe");
    assert_eq!(s2.session_id, "20261206-140509_931d8fe_01");
    assert_eq!(s3.session_id, "20261206-140509_931d8fe_02");
    assert_eq!(s1.git_commit, "931d8fe");
    assert_eq!(s1.launcher_version, LAUNCHER_VERSION);
    assert_eq!(s1.started_at_ms, same_sec_ms);
    assert_eq!(s1.started_at_iso, "2026-12-06T14:05:09.123Z");
    assert_eq!(s1.roles, roles);

    let parsed_meta: SessionLogMetadata = serde_json::from_str(
        &fs::read_to_string(s3.log_dir.join(SESSION_META_FILE_NAME)).unwrap(),
    )
    .unwrap();
    assert_eq!(parsed_meta, s3);

    let latest_raw: LatestSessionPointer = serde_json::from_str(
        &fs::read_to_string(latest_session_file_path(&cfg_dir).unwrap()).unwrap(),
    )
    .unwrap();
    assert_eq!(latest_raw.session_id, s3.session_id);
    assert_eq!(latest_raw.log_dir, s3.log_dir);
    assert_eq!(latest_raw.git_commit, "931d8fe");

    // 5. Continuous creation of 25 sessions under max_session_logs = 20 -> retains exact 20 newest,
    // deletes exact 5 oldest, never overwrites previous session logs, and preserves unrelated entries.
    let cfg_ring = tmp.path().join("cfg_ring");
    let sessions_root = sessions_root_dir(&cfg_ring).unwrap();
    fs::create_dir_all(&sessions_root).unwrap();
    let unrelated_dir = sessions_root.join("notes_do_not_delete");
    fs::create_dir_all(&unrelated_dir).unwrap();
    fs::write(unrelated_dir.join("keep.txt"), "keep").unwrap();

    let mut created_ids = Vec::new();
    let mut created_dirs = Vec::new();
    for i in 0..25u64 {
        // Mix same-second bursts and advancing seconds to stress both collision and timestamp ordering.
        let ts_ms = same_sec_ms + (i / 3) * 1000;
        let meta = create_session_dir(
            &cfg_ring,
            20,
            &SessionCreateOptions {
                mode: "steam",
                roles: &["authority".to_string()],
                git_commit_override: Some("abc1234"),
                started_at_ms_override: Some(ts_ms),
                ..Default::default()
            },
        )
        .unwrap();
        let auth_log = meta.log_dir.join("authority.log");
        fs::write(&auth_log, format!("line1-session-{i}\nline2-session-{i}\nline3-session-{i}\n"))
            .unwrap();
        created_ids.push(meta.session_id);
        created_dirs.push(meta.log_dir);
    }

    // Oldest 5 removed, newest 20 retained with untouched log contents
    for old_dir in &created_dirs[..5] {
        assert!(!old_dir.exists(), "oldest session {} should be pruned", old_dir.display());
    }
    for (offset, kept_dir) in created_dirs[5..].iter().enumerate() {
        let idx = offset + 5;
        assert!(kept_dir.is_dir(), "retained session {} should exist", kept_dir.display());
        let body = fs::read_to_string(kept_dir.join("authority.log")).unwrap();
        assert!(
            body.contains(&format!("line2-session-{idx}")),
            "retained session {idx} log was overwritten or corrupted: {body}"
        );
    }
    assert!(unrelated_dir.join("keep.txt").is_file(), "non-session dir must never be deleted");

    let listed = list_session_logs(&cfg_ring).unwrap();
    assert_eq!(listed.len(), 20);
    // Newest first
    assert_eq!(listed[0].session_id, created_ids[24]);
    assert_eq!(listed[19].session_id, created_ids[5]);
    assert_eq!(listed[0].log_files, vec!["authority.log".to_string()]);

    let tail_latest = read_session_log_tail(&cfg_ring, "latest", "authority", Some(2)).unwrap();
    assert_eq!(tail_latest.session_id, created_ids[24]);
    assert_eq!(tail_latest.total_lines, 3);
    assert_eq!(tail_latest.lines, vec!["line2-session-24", "line3-session-24"]);

    let tail_specific =
        read_session_log_tail(&cfg_ring, &created_ids[5], "authority", Some(1)).unwrap();
    assert_eq!(tail_specific.session_id, created_ids[5]);
    assert_eq!(tail_specific.lines, vec!["line3-session-5"]);

    // 6. Real git commit detection succeeds in this workspace and produces safe ASCII alnum tag
    let detected = detect_git_commit(None);
    assert!(!detected.is_empty());
    assert!(detected.bytes().all(|b| b.is_ascii_alphanumeric()));

    // 7. Ring log optional sessionId / gitCommit & legacy JSONL backward compatibility
    let ring_file = ring_log_path(&cfg_ring).unwrap();
    fs::create_dir_all(ring_file.parent().unwrap()).unwrap();
    // Write a legacy line without sessionId / gitCommit
    fs::write(
        &ring_file,
        "{\"seq\":1,\"tsMs\":1000,\"source\":\"cli\",\"action\":\"legacy\",\"cliEquiv\":\"h2t save list\",\"ok\":true,\"summary\":\"old\"}\n",
    )
    .unwrap();
    let tagged = append_launcher_log_with_session(
        &cfg_ring,
        LauncherLogInput {
            source: "cli".into(),
            action: "room_host".into(),
            cli_equiv: "h2t room host --launch".into(),
            ok: true,
            summary: "launched".into(),
            error: None,
        },
        Some(created_ids[24].clone()),
        Some("abc1234".into()),
    )
    .unwrap();
    assert_eq!(tagged.seq, 2);
    assert_eq!(tagged.session_id.as_deref(), Some(created_ids[24].as_str()));
    assert_eq!(tagged.git_commit.as_deref(), Some("abc1234"));
    let all_ring = read_launcher_logs(&cfg_ring, None).unwrap();
    assert_eq!(all_ring.len(), 2);
    assert!(all_ring[0].session_id.is_none());
    assert!(all_ring[0].git_commit.is_none());
    assert_eq!(all_ring[1].session_id.as_deref(), Some(created_ids[24].as_str()));
    assert_eq!(all_ring[1].git_commit.as_deref(), Some("abc1234"));
}

#[test]
fn d137_room_spawn_creates_isolated_per_session_logs_without_overwriting() {
    use std::time::Duration;
    use h2t_core::room::{
        spawn_launch_plan_with_options, LaunchPlan, ProcessLaunchSpec, SpawnSessionOptions,
    };
    use h2t_core::session_log::{list_session_logs, read_session_log_tail};

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let logs_root = cfg_dir.join("runtime").join("logs");

    #[cfg(target_os = "windows")]
    let make_spec = |role: &str, msg: &str| ProcessLaunchSpec {
        role: role.into(),
        label: role.into(),
        executable: PathBuf::from(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"),
        args: vec![
            "-NoProfile".into(),
            "-Command".into(),
            format!("Write-Output '{msg}'; Start-Sleep -Seconds 30"),
        ],
        env: BTreeMap::new(),
        command_line_preview: role.into(),
    };
    #[cfg(not(target_os = "windows"))]
    let make_spec = |role: &str, msg: &str| ProcessLaunchSpec {
        role: role.into(),
        label: role.into(),
        executable: PathBuf::from("/bin/sh"),
        args: vec!["-c".into(), format!("echo '{msg}'; sleep 30")],
        env: BTreeMap::new(),
        command_line_preview: role.into(),
    };

    let plan1 = LaunchPlan {
        action: "host".into(),
        mode: ConnectionMode::Lan,
        dry_run: false,
        with_client: false,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![make_spec("authority", "session-one-marker")],
    };
    let plan2 = LaunchPlan {
        action: "host".into(),
        mode: ConnectionMode::Lan,
        dry_run: false,
        with_client: false,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![make_spec("authority", "session-two-marker")],
    };

    let opts = SpawnSessionOptions {
        authority_stagger: Duration::ZERO,
        max_session_logs: Some(20),
        repo_dir: None,
        git_commit_override: Some("931d8fe"),
    };

    let mut s1 = spawn_launch_plan_with_options(&plan1, &logs_root, &opts).unwrap();
    let st1 = s1.poll_status();
    let sid1 = st1.session_id.clone().unwrap();
    let dir1 = st1.session_log_dir.clone().unwrap();
    assert!(dir1.ends_with(&sid1));
    assert_eq!(st1.git_commit.as_deref(), Some("931d8fe"));
    assert_eq!(st1.processes[0].log_path, dir1.join("authority.log"));

    let mut s2 = spawn_launch_plan_with_options(&plan2, &logs_root, &opts).unwrap();
    let st2 = s2.poll_status();
    let sid2 = st2.session_id.clone().unwrap();
    let dir2 = st2.session_log_dir.clone().unwrap();
    assert_ne!(sid1, sid2, "consecutive launches must use distinct session directories");
    assert_ne!(dir1, dir2);
    assert_eq!(st2.processes[0].log_path, dir2.join("authority.log"));

    // Wait briefly for both child processes to flush their distinct markers
    for (path, marker) in [
        (&st1.processes[0].log_path, "session-one-marker"),
        (&st2.processes[0].log_path, "session-two-marker"),
    ] {
        let mut seen = false;
        for _ in 0..80 {
            if let Ok(txt) = fs::read_to_string(path) {
                if txt.contains(marker) {
                    seen = true;
                    break;
                }
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        assert!(seen, "expected {marker} in {}", path.display());
    }

    s1.stop_all();
    s2.stop_all();

    let listed = list_session_logs(&cfg_dir).unwrap();
    assert_eq!(listed.len(), 2);
    assert_eq!(listed[0].session_id, sid2);
    assert_eq!(listed[1].session_id, sid1);

    let tail1 = read_session_log_tail(&cfg_dir, &sid1, "authority", Some(5)).unwrap();
    assert!(tail1.lines.iter().any(|l| l.contains("session-one-marker")));
    let tail_latest = read_session_log_tail(&cfg_dir, "latest", "authority", Some(5)).unwrap();
    assert_eq!(tail_latest.session_id, sid2);
    assert!(tail_latest.lines.iter().any(|l| l.contains("session-two-marker")));
}

#[test]
fn d137_session_offline_archive_events_artifacts_freeze_and_crash_detection() {
    use std::time::Duration;
    use h2t_core::room::{
        spawn_launch_plan_with_options, LaunchPlan, ProcessLaunchSpec, SpawnSessionOptions,
    };
    use h2t_core::session_log::{
        analyze_session, analyze_session_dir, freeze_session_artifacts, read_session_events,
        SessionLogMetadata, SessionOutcome, SESSION_ARTIFACTS_SUBDIR, SESSION_META_FILE_NAME,
    };

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let runtime_dir = cfg_dir.join("runtime");
    let logs_root = runtime_dir.join("logs");
    let ctrl_dir = runtime_dir.join("instances").join("authority");
    fs::create_dir_all(&ctrl_dir).unwrap();
    fs::write(
        runtime_dir.join("status.txt"),
        "tick=420 room=F_Opening01 adjudicate accept=120 reject=3 stale_tp_epoch=2 netClosed=1\n",
    )
    .unwrap();
    fs::write(
        ctrl_dir.join("status.txt"),
        "authority-live-snapshot: seat_blocked=1 unknown_proj=1\n",
    )
    .unwrap();

    // Verify Saved Games guard on freeze_session_artifacts
    let forbidden = tmp.path().join("Saved Games").join("Hades II");
    assert_eq!(
        freeze_session_artifacts(&forbidden, &[("runtime".into(), runtime_dir.clone())])
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );

    // Spawn a child process that writes a Lua error + exits with code 7 (crash!)
    #[cfg(target_os = "windows")]
    let crash_spec = {
        let mut env = BTreeMap::new();
        env.insert(
            "H2T_INSTANCE_DIR".into(),
            ctrl_dir.to_string_lossy().into_owned(),
        );
        env.insert("H2T_PLAYER_PORT".into(), "27780".into());
        env.insert("H2T_WEB_BIND".into(), "127.0.0.1".into());
        env.insert("H2T_WEB_PORT".into(), "27781".into());
        env.insert("H2T_MAX_PLAYERS".into(), "4".into());
        ProcessLaunchSpec {
            role: "authority".into(),
            label: "Crashing Authority".into(),
            executable: PathBuf::from(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"),
            args: vec![
                "-NoProfile".into(),
                "-Command".into(),
                "Write-Output 'ERROR: attempt to index a nil value (local hero)'; exit 7".into(),
            ],
            env,
            command_line_preview: "crash".into(),
        }
    };
    #[cfg(not(target_os = "windows"))]
    let crash_spec = {
        let mut env = BTreeMap::new();
        env.insert(
            "H2T_INSTANCE_DIR".into(),
            ctrl_dir.to_string_lossy().into_owned(),
        );
        env.insert("H2T_PLAYER_PORT".into(), "27780".into());
        env.insert("H2T_WEB_BIND".into(), "127.0.0.1".into());
        env.insert("H2T_WEB_PORT".into(), "27781".into());
        env.insert("H2T_MAX_PLAYERS".into(), "4".into());
        ProcessLaunchSpec {
            role: "authority".into(),
            label: "Crashing Authority".into(),
            executable: PathBuf::from("/bin/sh"),
            args: vec![
                "-c".into(),
                "echo 'ERROR: attempt to index a nil value (local hero)'; exit 7".into(),
            ],
            env,
            command_line_preview: "crash".into(),
        }
    };

    let plan = LaunchPlan {
        action: "host".into(),
        mode: ConnectionMode::Lan,
        dry_run: false,
        with_client: true,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![crash_spec],
    };

    let mut session = spawn_launch_plan_with_options(
        &plan,
        &logs_root,
        &SpawnSessionOptions {
            authority_stagger: Duration::ZERO,
            max_session_logs: Some(20),
            repo_dir: None,
            git_commit_override: Some("931d8fe"),
        },
    )
    .unwrap();

    // Poll until the crashing process exits naturally
    let mut exited = false;
    for _ in 0..80 {
        let st = session.poll_status();
        if !st.active {
            exited = true;
            assert_eq!(st.processes[0].exit_code, Some(7));
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(exited, "expected crashing test child to exit with code 7");

    let sdir = session.session_log_dir().to_path_buf();
    // Overwrite live status.txt AFTER crash to prove frozen artifacts preserved the crash-time snapshot!
    fs::write(runtime_dir.join("status.txt"), "overwritten-by-next-session\n").unwrap();

    let stopped = session.stop_all();
    assert!(!stopped.active);

    // Check session.json fields
    let meta: SessionLogMetadata =
        serde_json::from_str(&fs::read_to_string(sdir.join(SESSION_META_FILE_NAME)).unwrap())
            .unwrap();
    assert_eq!(meta.outcome, SessionOutcome::ProcessCrashed);
    assert!(meta.ended_at_ms.is_some());
    assert!(meta.ended_at_iso.is_some());
    assert_eq!(meta.transport, "tcp");
    assert_eq!(
        meta.config_snapshot.as_ref().and_then(|c| c.player_port),
        Some(27780)
    );
    assert_eq!(meta.processes.len(), 1);
    assert_eq!(meta.processes[0].exit_code, Some(7));

    // Check events.jsonl timeline contains session_start, process_spawn, process_crash, session_stop
    let events = read_session_events(&sdir).unwrap();
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    assert!(kinds.contains(&"session_start"), "kinds={kinds:?}");
    assert!(kinds.contains(&"process_spawn"), "kinds={kinds:?}");
    assert!(kinds.contains(&"process_crash"), "kinds={kinds:?}");
    assert!(kinds.contains(&"session_stop"), "kinds={kinds:?}");

    // Check frozen artifacts captured authority__status.txt
    assert!(sdir
        .join(SESSION_ARTIFACTS_SUBDIR)
        .join("authority__status.txt")
        .is_file());

    // Offline analyzer extracts nonzero_exit, process_crash, lua_attempt_error, and artifact fingerprints
    let report = analyze_session(&cfg_dir, "latest").unwrap();
    assert_eq!(report.outcome, "process_crashed");
    assert!(report.duration_ms.is_some());
    let fps: Vec<&str> = report
        .findings
        .iter()
        .map(|f| f.fingerprint.as_str())
        .collect();
    assert!(fps.contains(&"nonzero_exit"), "fps={fps:?}");
    assert!(fps.contains(&"process_crash"), "fps={fps:?}");
    assert!(fps.contains(&"lua_attempt_error"), "fps={fps:?}");
    assert!(fps.contains(&"seat_blocked"), "fps={fps:?}");
    assert!(fps.contains(&"unknown_proj"), "fps={fps:?}");

    // Standalone analyze_session_dir works identically without config_dir
    let direct = analyze_session_dir(&sdir).unwrap();
    assert_eq!(direct.session_id, report.session_id);
    assert_eq!(direct.findings.len(), report.findings.len());
}

#[test]
fn d137_offline_analyzer_extracts_all_live_failure_fingerprints() {
    use h2t_core::session_log::{
        analyze_session, create_session_dir, finalize_session_metadata,
        record_session_process_exit, record_session_process_spawn, SessionConfigSnapshot,
        SessionCreateOptions, SessionOutcome, SessionProcessEntry, SESSION_ARTIFACTS_SUBDIR,
    };

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let meta = create_session_dir(
        &cfg_dir,
        20,
        &SessionCreateOptions {
            mode: "steam",
            transport: Some("steam"),
            roles: &["authority".into(), "client".into(), "ai_client".into()],
            config_snapshot: Some(SessionConfigSnapshot {
                action: Some("host".into()),
                mode: Some("steam".into()),
                transport: Some("steam".into()),
                max_players: Some(4),
                ..Default::default()
            }),
            git_commit_override: Some("931d8fe"),
            git_branch_override: Some("h2t-d137-w5-session-logs"),
            git_dirty_override: Some(false),
            started_at_ms_override: Some(1_796_566_000_000),
            ..Default::default()
        },
    )
    .unwrap();

    record_session_process_spawn(
        &meta.log_dir,
        SessionProcessEntry {
            role: "authority".into(),
            label: Some("Headless Authority".into()),
            pid: 1001,
            log_file: "authority.log".into(),
            started_at_ms: Some(1_796_566_000_100),
            exited_at_ms: None,
            exit_code: None,
        },
    )
    .unwrap();
    record_session_process_spawn(
        &meta.log_dir,
        SessionProcessEntry {
            role: "client".into(),
            label: Some("Human Client".into()),
            pid: 1002,
            log_file: "client.log".into(),
            started_at_ms: Some(1_796_566_000_600),
            exited_at_ms: None,
            exit_code: None,
        },
    )
    .unwrap();
    record_session_process_exit(&meta.log_dir, "client", 1002, Some(139), true).unwrap();
    finalize_session_metadata(
        &meta.log_dir,
        SessionOutcome::ProcessCrashed,
        &["status.txt".into()],
        Some("Simulated live failure"),
    )
    .unwrap();

    // Simulated authority.log with Lua traceback, sol2 Optional error, D137 adjudicate & network faults
    fs::write(
        meta.log_dir.join("authority.log"),
        "\
[00:01] server started room=F_Opening01
[00:02] WARN adjudicate reject seat=2 reason=stale_room_inst
[00:03] WARN adjudicate reject seat=2 reason=stale_tp_epoch
[00:04] WARN adjudicate reject seat=2 reason=stale_seat_gen
[00:05] WARN adjudicate rebound seat=2 reason=displacement_exceeded
[00:06] WARN adjudicate hurt seat=2 reason=unknown_proj
[00:07] WARN adjudicate pose seat=2 reason=seat_blocked
[00:08] ERROR src/hack/input_route.lua:273: attempt to index a nil value (field 'Hero')
stack traceback:
\tsrc/hack/input_route.lua:273: in function 'ApplyAdjudicatedHeroDamage'
\tsrc/authority/server.lua:1077: in function 'dispatch'
[00:09] ERROR C++ binding exception: Optional has no value
",
    )
    .unwrap();

    // Simulated client.log with network timeouts, bad wire message, Lane 1 drop, resync, panic
    fs::write(
        meta.log_dir.join("client.log"),
        "\
[00:10] WARN net lane1 delta stale drop -> sending snap_resync_req
[00:11] ERROR net invalid encoded message header
[00:12] ERROR peer disconnect reason=heartbeat-timeout
[00:13] WARN steam transport connection closed by remote
[00:14] thread 'main' panicked at 'unexpected EOF'
",
    )
    .unwrap();

    // Simulated frozen artifacts/status.txt
    let art_dir = meta.log_dir.join(SESSION_ARTIFACTS_SUBDIR);
    fs::create_dir_all(&art_dir).unwrap();
    fs::write(
        art_dir.join("status.txt"),
        "tick=901 adjudicate accept=400 reject=12 rebound=5\nnetClosed=2 lastErr=heartbeat-timeout\n",
    )
    .unwrap();

    let report = analyze_session(&cfg_dir, "latest").unwrap();
    assert_eq!(report.git_commit, "931d8fe");
    assert_eq!(report.git_branch.as_deref(), Some("h2t-d137-w5-session-logs"));
    assert_eq!(report.git_dirty, Some(false));
    assert_eq!(report.outcome, "process_crashed");
    assert_eq!(report.artifact_files, vec!["status.txt".to_string()]);
    assert!(report.event_count >= 5);

    let fingerprints: Vec<&str> = report
        .findings
        .iter()
        .map(|f| f.fingerprint.as_str())
        .collect();
    for expected in [
        "nonzero_exit",
        "process_crash",
        "lua_attempt_error",
        "lua_stack_traceback",
        "optional_has_no_value",
        "process_panic",
        "heartbeat_timeout",
        "invalid_encoded_message",
        "snap_resync_req",
        "lane1_anomaly",
        "connection_closed",
        "net_closed",
        "stale_room_inst",
        "stale_tp_epoch",
        "stale_seat_gen",
        "displacement_exceeded",
        "unknown_proj",
        "seat_blocked",
        "adjudicate_stat",
    ] {
        assert!(
            fingerprints.contains(&expected),
            "missing expected fingerprint {expected:?} in {fingerprints:?}"
        );
    }

    // Verify traceback finding includes stack frame lines in excerpt
    let tb = report
        .findings
        .iter()
        .find(|f| f.fingerprint == "lua_stack_traceback")
        .unwrap();
    assert_eq!(tb.role, "authority");
    assert_eq!(tb.file, "authority.log");
    assert_eq!(tb.line, 9);
    assert!(tb.excerpt.contains("ApplyAdjudicatedHeroDamage"));

    // Verify artifact finding points to artifacts/status.txt
    let net_closed = report
        .findings
        .iter()
        .find(|f| f.fingerprint == "net_closed")
        .unwrap();
    assert_eq!(net_closed.file, "artifacts/status.txt");
    assert_eq!(net_closed.severity, "error");
}

#[test]
fn d135_boot_map_resolves_from_h2t_save_or_defaults_to_night_one() {
    use h2t_core::room::{
        plan_host, plan_lobby_client_processes, ConnectionMode, HostOptions, DEFAULT_BOOT_MAP,
    };
    use h2t_core::save::{create_room_save, inspect_save_boot_map, list_room_saves};

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");
    let ship_dir = tmp.path().join("Ship");
    let work_dir = cfg_dir.join("runtime");

    let make_opts = |save_dir: std::path::PathBuf, save_id: String, boot_map: Option<String>| HostOptions {
        mode: ConnectionMode::Lan,
        ship_dir: ship_dir.clone(),
        work_dir: work_dir.clone(),
        player_port: 27780,
        web_bind: "127.0.0.1".into(),
        web_port: 27781,
        max_players: 4,
        with_client: true,
        with_ai_client: true,
        ai_preset_id: "guide-newcomer".into(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".into(),
        lan_host: "127.0.0.1".into(),
        save_id: Some(save_id),
        save_name: Some("Vanilla Boot Save".into()),
        h2t_save_dir: Some(save_dir),
        boot_map,
        language: None,
        dry_run: true,
    };

    // 1. Brand-new save dir (no h2tsave.cur) -> F_Opening01 + H2T_BOOT_MAP=F_Opening01
    let fresh_save = create_room_save(&cfg_dir, "Fresh Night 1").unwrap();
    assert_eq!(inspect_save_boot_map(&fresh_save.dir), None);
    let fresh_opts = make_opts(fresh_save.dir.clone(), fresh_save.id.clone(), None);
    let fresh_plan = plan_host(&fresh_opts).unwrap();
    assert_eq!(fresh_plan.processes.len(), 3);
    assert_eq!(
        fresh_plan.processes[0].env.get("H2T_BOOT_MAP").map(String::as_str),
        Some(DEFAULT_BOOT_MAP)
    );
    for proc_spec in &fresh_plan.processes {
        assert!(
            proc_spec.args.iter().any(|a| a == "/DirectLoad=F_Opening01"),
            "{} missing /DirectLoad=F_Opening01: {:?}",
            proc_spec.role,
            proc_spec.args
        );
    }

    // 2. Existing save dir with h2tsave.cur on Hub_PreRun -> all processes boot directly with /DirectLoad=Hub_PreRun
    fs::write(
        fresh_save.dir.join("h2tsave.cur"),
        "h2t-graph 2\n1\n1 s:kind s:h2tsave\n1 s:map s:Hub_PreRun\n1 s:savedAt n:1700000100\n",
    )
    .unwrap();
    assert_eq!(
        inspect_save_boot_map(&fresh_save.dir).as_deref(),
        Some("Hub_PreRun")
    );
    let listed = list_room_saves(&cfg_dir).unwrap();
    assert_eq!(listed[0].last_map.as_deref(), Some("Hub_PreRun"));

    let hub_opts = make_opts(fresh_save.dir.clone(), fresh_save.id.clone(), None);
    let hub_plan = plan_host(&hub_opts).unwrap();
    assert_eq!(
        hub_plan.processes[0].env.get("H2T_BOOT_MAP").map(String::as_str),
        Some("Hub_PreRun")
    );
    for proc_spec in &hub_plan.processes {
        assert!(
            proc_spec.args.iter().any(|a| a == "/DirectLoad=Hub_PreRun"),
            "{} missing /DirectLoad=Hub_PreRun: {:?}",
            proc_spec.role,
            proc_spec.args
        );
    }
    let stage2_hub = plan_lobby_client_processes(&hub_opts, None).unwrap();
    assert_eq!(stage2_hub.len(), 2);
    for proc_spec in &stage2_hub {
        assert!(
            proc_spec.args.iter().any(|a| a == "/DirectLoad=Hub_PreRun"),
            "stage2 {} missing /DirectLoad=Hub_PreRun: {:?}",
            proc_spec.role,
            proc_spec.args
        );
    }

    // 3. Existing save dir with h2tsave.cur on F_Combat03 -> all processes boot directly with /DirectLoad=F_Combat03
    fs::write(
        fresh_save.dir.join("h2tsave.cur"),
        "h2t-graph 2\n1\n1 s:kind s:h2tsave\n1 s:map s:F_Combat03\n1 s:savedAt n:1700000200\n",
    )
    .unwrap();
    let combat_opts = make_opts(fresh_save.dir.clone(), fresh_save.id.clone(), None);
    let combat_plan = plan_host(&combat_opts).unwrap();
    assert_eq!(
        combat_plan.processes[0].env.get("H2T_BOOT_MAP").map(String::as_str),
        Some("F_Combat03")
    );
    for proc_spec in &combat_plan.processes {
        assert!(
            proc_spec.args.iter().any(|a| a == "/DirectLoad=F_Combat03"),
            "{} missing /DirectLoad=F_Combat03: {:?}",
            proc_spec.role,
            proc_spec.args
        );
    }
    let stage2_combat = plan_lobby_client_processes(&combat_opts, None).unwrap();
    for proc_spec in &stage2_combat {
        assert!(
            proc_spec.args.iter().any(|a| a == "/DirectLoad=F_Combat03"),
            "stage2 {} missing /DirectLoad=F_Combat03: {:?}",
            proc_spec.role,
            proc_spec.args
        );
    }

    // 4. Fallback to h2tsave.prev when h2tsave.cur is removed
    fs::remove_file(fresh_save.dir.join("h2tsave.cur")).unwrap();
    fs::write(
        fresh_save.dir.join("h2tsave.prev"),
        "h2t-graph 2\n1\n1 s:kind s:h2tsave\n1 s:map s:Hub_Main\n1 s:savedAt n:1700000300\n",
    )
    .unwrap();
    assert_eq!(
        inspect_save_boot_map(&fresh_save.dir).as_deref(),
        Some("Hub_Main")
    );
    let prev_plan = plan_host(&make_opts(fresh_save.dir, fresh_save.id, None)).unwrap();
    assert_eq!(
        prev_plan.processes[0].env.get("H2T_BOOT_MAP").map(String::as_str),
        Some("Hub_Main")
    );
    assert!(prev_plan.processes[0]
        .args
        .iter()
        .any(|a| a == "/DirectLoad=Hub_Main"));
}

#[test]
fn save_show_rename_clone_export_import_and_security_guards() {
    use h2t_core::save::{
        clone_room_save, create_room_save, export_room_save, get_room_save_details,
        import_room_save, list_room_saves, rename_room_save, touch_room_save_metadata,
    };
    use std::io::Write;
    use zip::write::SimpleFileOptions;

    let tmp = tempdir().unwrap();
    let cfg_dir = tmp.path().join("cfg");

    let created = create_room_save(&cfg_dir, "Erebus Co-op").unwrap();
    fs::write(
        created.dir.join("h2tsave.cur"),
        "h2t-graph 2\n1\n1 s:kind s:h2tsave\n1 s:version n:1\n1 s:seq n:7\n1 s:map s:F_Combat03\n1 s:savedAt n:1800000000\n1 s:digests t:3\n2\n2 s:placeholder n:1\n3\n3 s:world s:cafe1234deadbeef\n",
    )
    .unwrap();
    fs::write(
        created.dir.join("h2tsave.prev"),
        "h2t-graph 2\n1\n1 s:kind s:h2tsave\n1 s:version n:1\n1 s:seq n:6\n1 s:map s:F_Combat02\n1 s:savedAt n:1799999000\n1 s:digests t:2\n2\n2 s:world s:11112222\n",
    )
    .unwrap();
    touch_room_save_metadata(
        &cfg_dir,
        &created.id,
        Some("F_Combat03"),
        Some(&["Melinoe".into(), "Guide".into()]),
    )
    .unwrap();

    // 1. Rich header inspection & get_room_save_details
    let details = get_room_save_details(&cfg_dir, &created.id).unwrap();
    assert_eq!(details.info.id, created.id);
    assert_eq!(details.boot_map, "F_Combat03");
    assert!(details.cur.exists);
    assert_eq!(details.cur.format.as_deref(), Some("h2t-graph 2"));
    assert_eq!(details.cur.kind.as_deref(), Some("h2tsave"));
    assert_eq!(details.cur.version, Some(1));
    assert_eq!(details.cur.seq, Some(7));
    assert_eq!(details.cur.map.as_deref(), Some("F_Combat03"));
    assert_eq!(details.cur.saved_at_ms, Some(1_800_000_000_000));
    assert_eq!(details.cur.world_digest.as_deref(), Some("cafe1234deadbeef"));
    assert!(details.prev.exists);
    assert_eq!(details.prev.seq, Some(6));
    assert_eq!(details.prev.world_digest.as_deref(), Some("11112222"));

    // 2. Rename
    let renamed = rename_room_save(&cfg_dir, &created.id, "Tartarus Boss Run").unwrap();
    assert_eq!(renamed.id, created.id);
    assert_eq!(renamed.name, "Tartarus Boss Run");

    // 3. Clone
    let cloned = clone_room_save(&cfg_dir, &created.id, "Before Chronos").unwrap();
    assert_ne!(cloned.id, created.id);
    assert_eq!(cloned.name, "Before Chronos");
    assert!(cloned.has_h2t_save);
    assert!(cloned.dir.join("h2tsave.cur").is_file());
    assert!(cloned.dir.join("h2tsave.prev").is_file());
    let cloned_details = get_room_save_details(&cfg_dir, &cloned.id).unwrap();
    assert_eq!(
        cloned_details.cur.world_digest.as_deref(),
        Some("cafe1234deadbeef")
    );

    // 4. Export & Import round-trip
    let export_zip = tmp.path().join("exports").join("world-backup.zip");
    let exported = export_room_save(&cfg_dir, &cloned.id, &export_zip).unwrap();
    assert!(exported.ok);
    assert_eq!(exported.save_id, cloned.id);
    assert_eq!(
        exported.files,
        vec!["save.json", "h2tsave.cur", "h2tsave.prev"]
    );
    assert!(exported.size_bytes > 0);
    assert!(export_zip.is_file());

    let imported = import_room_save(&cfg_dir, &export_zip, Some("Imported World")).unwrap();
    assert_ne!(imported.id, cloned.id);
    assert_eq!(imported.name, "Imported World");
    assert!(imported.has_h2t_save);
    assert_eq!(imported.last_map.as_deref(), Some("F_Combat03"));
    assert_eq!(imported.players, vec!["Melinoe", "Guide"]);
    let imported_details = get_room_save_details(&cfg_dir, &imported.id).unwrap();
    assert_eq!(
        imported_details.cur.world_digest.as_deref(),
        Some("cafe1234deadbeef")
    );
    assert_eq!(
        imported_details.prev.world_digest.as_deref(),
        Some("11112222")
    );

    let imported_default_name = import_room_save(&cfg_dir, &export_zip, None).unwrap();
    assert_eq!(imported_default_name.name, "Before Chronos");
    assert_eq!(list_room_saves(&cfg_dir).unwrap().len(), 4);

    // 5. Zip-Slip, symlink, foreign file, bad header, and empty zip rejection
    let slip_zip = tmp.path().join("slip.zip");
    {
        let mut zw = zip::ZipWriter::new(fs::File::create(&slip_zip).unwrap());
        zw.start_file("../evil.txt", SimpleFileOptions::default())
            .unwrap();
        zw.write_all(b"evil").unwrap();
        zw.finish().unwrap();
    }
    assert_eq!(
        import_room_save(&cfg_dir, &slip_zip, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );

    let abs_zip = tmp.path().join("abs.zip");
    {
        let mut zw = zip::ZipWriter::new(fs::File::create(&abs_zip).unwrap());
        zw.start_file("/save.json", SimpleFileOptions::default())
            .unwrap();
        zw.write_all(b"{}").unwrap();
        zw.finish().unwrap();
    }
    assert_eq!(
        import_room_save(&cfg_dir, &abs_zip, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );

    let symlink_zip = tmp.path().join("symlink.zip");
    {
        let mut zw = zip::ZipWriter::new(fs::File::create(&symlink_zip).unwrap());
        zw.add_symlink("save.json", "/etc/passwd", SimpleFileOptions::default())
            .unwrap();
        zw.finish().unwrap();
    }
    assert_eq!(
        import_room_save(&cfg_dir, &symlink_zip, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );

    let foreign_zip = tmp.path().join("foreign.zip");
    {
        let mut zw = zip::ZipWriter::new(fs::File::create(&foreign_zip).unwrap());
        zw.start_file("payload.exe", SimpleFileOptions::default())
            .unwrap();
        zw.write_all(b"MZ").unwrap();
        zw.finish().unwrap();
    }
    assert_eq!(
        import_room_save(&cfg_dir, &foreign_zip, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );

    let bad_header_zip = tmp.path().join("bad-header.zip");
    {
        let mut zw = zip::ZipWriter::new(fs::File::create(&bad_header_zip).unwrap());
        zw.start_file("h2tsave.cur", SimpleFileOptions::default())
            .unwrap();
        zw.write_all(b"not-a-graph-file").unwrap();
        zw.finish().unwrap();
    }
    assert_eq!(
        import_room_save(&cfg_dir, &bad_header_zip, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::ValidationError
    );

    let empty_zip = tmp.path().join("empty.zip");
    {
        let zw = zip::ZipWriter::new(fs::File::create(&empty_zip).unwrap());
        zw.finish().unwrap();
    }
    assert_eq!(
        import_room_save(&cfg_dir, &empty_zip, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::ValidationError
    );

    // 6. D040 Saved Games guard on all new operations
    let forbidden_dir = tmp.path().join("Saved Games").join("Hades II");
    let forbidden_zip = forbidden_dir.join("Profile1.zip");
    assert_eq!(
        get_room_save_details(&forbidden_dir, &created.id)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        rename_room_save(&forbidden_dir, &created.id, "X")
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        clone_room_save(&forbidden_dir, &created.id, "X")
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        export_room_save(&cfg_dir, &created.id, &forbidden_zip)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        import_room_save(&cfg_dir, &forbidden_zip, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
    assert_eq!(
        import_room_save(&forbidden_dir, &export_zip, None)
            .unwrap_err()
            .exit_code(),
        ExitCode::SecurityRefusal
    );
}

#[test]
fn save_live_auth_web_status_now_and_digests_against_mock_server() {
    use h2t_core::save::{
        fetch_live_save_digests, fetch_live_save_status, trigger_live_save_now,
    };
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};
    use std::thread;

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let recorded_cmds: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let recorded_cmds_srv = Arc::clone(&recorded_cmds);

    let handle = thread::spawn(move || {
        // Handle up to 4 requests (1 status + 2 now + 1 digests)
        for _ in 0..4 {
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
            let mut origin = String::new();
            for line in hdr_text.lines().skip(1) {
                if let Some((k, v)) = line.split_once(':') {
                    if k.trim().eq_ignore_ascii_case("origin") {
                        origin = v.trim().to_string();
                    }
                }
            }

            let (status_line, resp_body) = if req_line.starts_with("GET /api/status ") {
                (
                    "HTTP/1.1 200 OK",
                    serde_json::json!({
                        "onlineCount": 2,
                        "room": { "name": "F_Combat03", "id": "room-42" },
                        "h2tSave": {
                            "dir": "C:\\h2t\\saves\\save-1",
                            "saves": 4,
                            "lastMap": "F_Combat03",
                            "players": ["Alice", "Host"],
                            "last": {
                                "seq": 4,
                                "bytes": 2048,
                                "map": "F_Combat03",
                                "world": "deadbeef01",
                                "players": 2,
                                "at": 1800000100
                            },
                            "restore": {
                                "result": "ok",
                                "from": "cur",
                                "seq": 3,
                                "map": "F_Combat02",
                                "world": "abcd0001"
                            },
                            "line": "h2tSave saves=4 seq=4"
                        }
                    })
                    .to_string(),
                )
            } else if req_line.starts_with("POST /api/cmd ") {
                let expected_origin = format!("http://{addr}");
                if !origin.eq_ignore_ascii_case(&expected_origin) {
                    (
                        "HTTP/1.1 403 Forbidden",
                        r#"{"ok":false,"error":"cross-origin request forbidden"}"#.to_string(),
                    )
                } else {
                    let req_json: serde_json::Value = serde_json::from_str(&body_text).unwrap();
                    let cmd = req_json["cmd"].as_str().unwrap().to_string();
                    recorded_cmds_srv.lock().unwrap().push(cmd.clone());
                    if cmd == "h2tsave digests" {
                        (
                            "HTTP/1.1 200 OK",
                            serde_json::json!({
                                "ok": true,
                                "lines": [
                                    "OK h2tsave digests",
                                    "  world=feedbeef05",
                                    "  player Alice=aa11bb22",
                                    "  player Host=cc33dd44"
                                ]
                            })
                            .to_string(),
                        )
                    } else if let Some(rest) = cmd.strip_prefix("h2tsave now") {
                        let map_name = rest.trim();
                        let effective_map = if map_name.is_empty() {
                            "F_Combat03"
                        } else {
                            map_name
                        };
                        (
                            "HTTP/1.1 200 OK",
                            serde_json::json!({
                                "ok": true,
                                "lines": [
                                    "OK h2tsave now seq=5",
                                    "  h2tSave saves=5 seq=5"
                                ],
                                "status": {
                                    "h2tSave": {
                                        "last": {
                                            "seq": 5,
                                            "bytes": 3072,
                                            "map": effective_map,
                                            "world": "feedbeef05",
                                            "players": 2
                                        },
                                        "line": "h2tSave saves=5 seq=5"
                                    }
                                }
                            })
                            .to_string(),
                        )
                    } else {
                        ("HTTP/1.1 400 Bad Request", r#"{"ok":false}"#.to_string())
                    }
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

    let st = fetch_live_save_status(&base_url).unwrap();
    assert!(st.ok);
    assert_eq!(st.web_url, base_url);
    assert_eq!(st.room_name.as_deref(), Some("F_Combat03"));
    assert_eq!(st.room_id.as_deref(), Some("room-42"));
    assert_eq!(st.online_count, 2);
    assert_eq!(st.saves, 4);
    assert_eq!(st.last_map.as_deref(), Some("F_Combat03"));
    assert_eq!(st.players, vec!["Alice", "Host"]);
    assert_eq!(st.last.as_ref().and_then(|l| l.seq), Some(4));
    assert_eq!(
        st.restore.as_ref().and_then(|r| r.result.as_deref()),
        Some("ok")
    );

    let now_default = trigger_live_save_now(&base_url, None).unwrap();
    assert!(now_default.ok);
    assert_eq!(now_default.seq, Some(5));
    assert_eq!(now_default.map.as_deref(), Some("F_Combat03"));

    let now_map = trigger_live_save_now(&base_url, Some("F_Boss01")).unwrap();
    assert!(now_map.ok);
    assert_eq!(now_map.bytes, Some(3072));
    assert_eq!(now_map.map.as_deref(), Some("F_Boss01"));
    assert_eq!(now_map.world.as_deref(), Some("feedbeef05"));
    assert_eq!(now_map.players, Some(2));

    assert_eq!(
        trigger_live_save_now(&base_url, Some("bad map"))
            .unwrap_err()
            .exit_code(),
        ExitCode::ValidationError
    );

    let digests = fetch_live_save_digests(&base_url).unwrap();
    assert!(digests.ok);
    assert_eq!(digests.world.as_deref(), Some("feedbeef05"));
    assert_eq!(digests.players.get("Alice").map(String::as_str), Some("aa11bb22"));
    assert_eq!(digests.players.get("Host").map(String::as_str), Some("cc33dd44"));

    handle.join().unwrap();
    assert_eq!(
        *recorded_cmds.lock().unwrap(),
        vec![
            "h2tsave now".to_string(),
            "h2tsave now F_Boss01".to_string(),
            "h2tsave digests".to_string()
        ]
    );
}
