//! Live end-to-end smoke test for the real `v0.1.5` two-stage lobby lifecycle on a machine
//! with retail Hades II installed.
//!
//! Run manually with:
//!   cargo test -p h2t-core --test live_lobby_smoke -- --ignored --nocapture
//!
//! Verifies:
//! 1. Isolated staging (`d3d12.dll`, `steam_appid.txt`, `Content/` junction, `config.lua`).
//! 2. Stage 1 headless authority boots with `/DirectLoad=Hub_PreRun`, answers `GET /api/status`
//!    within 30s, survives deferred `SW_HIDE` (or off-screen fallback), and reports Steam status.
//! 3. Stage 2 foreground client appends cleanly (`append_specs`) alongside authority with zero
//!    single-instance mutex refusal (`H2T_INSTANCE_ID` H6 isolation).
//! 4. Clean `stop_all()` leaves zero running child processes.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use h2t_core::room::{
    assemble_launch_plan, check_launch_readiness, plan_host, plan_lobby_client_processes,
    poll_authority_lobby_status, spawn_launch_plan, ConnectionMode, HostOptions, LaunchPlan,
    RunningSession,
};

struct SessionGuard(Option<RunningSession>);

impl Drop for SessionGuard {
    fn drop(&mut self) {
        if let Some(mut s) = self.0.take() {
            let _ = s.stop_all();
        }
    }
}

fn copy_dir_all(src: &Path, dst: &Path) {
    fs::create_dir_all(dst).expect("mkdir dst");
    for entry in fs::read_dir(src).expect("read_dir src") {
        let entry = entry.expect("dir entry");
        let path = entry.path();
        let target = dst.join(entry.file_name());
        if path.is_dir() {
            copy_dir_all(&path, &target);
        } else if path.is_file() {
            fs::copy(&path, &target).expect("copy file");
        }
    }
}

#[test]
#[ignore = "spawns real Hades2.exe processes; run manually with --ignored --nocapture"]
fn live_v015_two_stage_lobby_and_client_smoke() {
    let ship_dir = PathBuf::from(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship");
    assert!(ship_dir.join("Hades2.exe").is_file(), "retail Hades2.exe not found");

    let repo_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf();
    let dll_src = PathBuf::from(r"C:\Users\81946\Projects\GenesisSimEngine\h2t-v010-loader\build\d3d12_.dll");
    let rom_src = PathBuf::from(r"C:\Users\81946\Hades2Together\trio-shared\package\server\Ship\ReturnOfModding");
    assert!(dll_src.is_file(), "unified d3d12_.dll missing");
    assert!(rom_src.is_dir(), "ReturnOfModding base missing");

    let tmp = tempfile::tempdir().expect("tempdir");
    let mod_bundle = tmp.path().join("mod");
    let mod_ship = mod_bundle.join("Ship");
    let rom_dst = mod_ship.join("ReturnOfModding");
    let plugins_dst = rom_dst.join("plugins");
    fs::create_dir_all(&plugins_dst).unwrap();
    fs::copy(&dll_src, mod_ship.join("d3d12.dll")).unwrap();
    copy_dir_all(&rom_src.join("plugins").join("Hell2Modding-GLOBAL"), &plugins_dst.join("Hell2Modding-GLOBAL"));
    copy_dir_all(&rom_src.join("plugins").join("LuaENVY-ENVY"), &plugins_dst.join("LuaENVY-ENVY"));
    copy_dir_all(&rom_src.join("config"), &rom_dst.join("config"));
    copy_dir_all(&repo_dir.join("src"), &plugins_dst.join("MuGdxy-Hades2Together"));

    let work_dir = tmp.path().join("runtime");
    let logs_dir = work_dir.join("logs");
    let search_dirs = vec![mod_bundle];
    let readiness = check_launch_readiness(&ship_dir, &work_dir, &search_dirs).expect("readiness");
    assert!(readiness.ready, "not ready: {:?}", readiness.issues);

    // Use isolated ports so we never collide with any other run
    let player_port = 27880;
    let web_port = 27881;
    let base_url = format!("http://127.0.0.1:{web_port}");

    let opts = HostOptions {
        mode: ConnectionMode::Steam,
        ship_dir: ship_dir.clone(),
        work_dir: work_dir.clone(),
        player_port,
        web_bind: "127.0.0.1".to_string(),
        web_port,
        max_players: 4,
        with_client: false,
        with_ai_client: false,
        ai_preset_id: "guide-newcomer".to_string(),
        ai_high_graphics: false,
        ai_audio: false,
        lobby_id: None,
        host_steam_id: None,
        join_code: None,
        cloud_gateway_url: "https://cloud.hades2together.dev".to_string(),
        lan_host: "127.0.0.1".to_string(),
        save_id: None,
        save_name: None,
        h2t_save_dir: None,
        boot_map: None,
        language: None,
        dry_run: false,
    };

    let stage1_plan = plan_host(&opts).expect("plan_host");
    let (assembled1, prepared1) = assemble_launch_plan(
        &stage1_plan,
        &readiness,
        "LiveSmokeHost",
        player_port,
        "127.0.0.1",
        "127.0.0.1",
        "127.0.0.1",
        web_port,
        4,
        None,
    )
    .expect("assemble stage1");

    let t0 = Instant::now();
    let session = spawn_launch_plan(&assembled1, &logs_dir).expect("spawn stage1");
    let mut guard = SessionGuard(Some(session));

    // Poll until reachable (max 25s; print progress every 2s and dump logs on failure)
    let mut reached_at = None;
    let mut last_status = None;
    let rom_log = prepared1[0].ship_dir.join("ReturnOfModding").join("LogOutput.log");
    let deadline = Instant::now() + Duration::from_secs(25);
    let mut attempt = 0u32;
    while Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(500));
        attempt += 1;
        let auth_alive = guard.0.as_mut().unwrap().has_alive_role("authority");
        if !auth_alive {
            if let Ok(txt) = fs::read_to_string(&rom_log) {
                eprintln!("[LIVE SMOKE] Authority exited! LogOutput.log tail:");
                for l in txt.lines().rev().take(30).collect::<Vec<_>>().into_iter().rev() {
                    eprintln!("  {l}");
                }
            }
            panic!("authority exited prematurely during startup!");
        }
        let st = poll_authority_lobby_status(
            &base_url,
            ConnectionMode::Steam,
            "127.0.0.1",
            player_port,
            4,
            auth_alive,
            false,
        );
        if attempt % 2 == 0 || st.reachable {
            eprintln!(
                "[LIVE SMOKE] t={:.1}s poll #{attempt}: reachable={} err={:?}",
                t0.elapsed().as_secs_f64(),
                st.reachable,
                st.error
            );
        }
        if st.reachable {
            reached_at = Some(t0.elapsed());
            last_status = Some(st);
            break;
        }
    }
    if reached_at.is_none() {
        eprintln!("[LIVE SMOKE] TIMEOUT! Dumping authority LogOutput.log + Hades II.log:");
        if let Ok(txt) = fs::read_to_string(&rom_log) {
            for l in txt.lines().filter(|l| {
                l.contains("Hades2Together")
                    || l.contains("steam")
                    || l.contains("Steam")
                    || l.contains("Hub_Main")
                    || l.contains("MainMenu")
                    || l.contains("made it")
                    || l.contains("ERR")
                    || l.contains("WARN")
                    || l.contains("Window")
                    || l.contains("ReturnOfModding")
                    || l.contains("DirectLoad")
            }) {
                eprintln!("  [ROM] {l}");
            }
            eprintln!("  --- ROM TAIL (15 lines) ---");
            let lines: Vec<&str> = txt.lines().collect();
            for l in lines.iter().skip(lines.len().saturating_sub(15)) {
                eprintln!("  [ROM] {l}");
            }
        } else {
            eprintln!("  [ROM] LogOutput.log NOT FOUND at {}", rom_log.display());
        }
        let game_log = prepared1[0].ship_dir.join("Hades II.log");
        if let Ok(txt) = fs::read_to_string(&game_log) {
            eprintln!("  --- Hades II.log TAIL (20 lines) ---");
            let lines: Vec<&str> = txt.lines().collect();
            for l in lines.iter().skip(lines.len().saturating_sub(20)) {
                eprintln!("  [GAME] {l}");
            }
        }
        panic!("authority /api/status did not become reachable within 25s!");
    }
    let reached = reached_at.unwrap();
    eprintln!(
        "[LIVE SMOKE] Stage 1 reachable in {:.2}s: {:?}",
        reached.as_secs_f64(),
        last_status.as_ref().unwrap()
    );

    // Wait 5 seconds so deferred SW_HIDE + post-hide health probe + Steam auto-lobby complete,
    // then verify /api/status STILL responds 200 OK!
    let mut post_hide_status = None;
    for i in 0..6 {
        std::thread::sleep(Duration::from_secs(1));
        let auth_alive = guard.0.as_mut().unwrap().has_alive_role("authority");
        assert!(auth_alive, "authority exited after SW_HIDE!");
        let st = poll_authority_lobby_status(
            &base_url,
            ConnectionMode::Steam,
            "127.0.0.1",
            player_port,
            4,
            auth_alive,
            false,
        );
        println!(
            "[LIVE SMOKE] t+{}s post-reach: reachable={} steam_avail={} state={} lobby_id={:?} invite={:?} err={:?}",
            i + 1,
            st.reachable,
            st.steam_available,
            st.steam_state,
            st.lobby_id,
            st.invite_uri,
            st.error
        );
        if i >= 3 {
            assert!(st.reachable, "authority /api/status stalled after SW_HIDE!");
        }
        if i == 5 {
            if let Ok(resp) = ureq::get(&format!("{base_url}/api/status")).call() {
                if let Ok(body) = resp.into_string() {
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(&body) {
                        println!("[LIVE SMOKE] raw /api/status.steam at t+6s: {}", val["steam"]);
                    }
                }
            }
        }
        post_hide_status = Some(st);
    }

    // Print key lines from authority ReturnOfModding\LogOutput.log and assert ZERO Lua script errors!
    if let Ok(txt) = fs::read_to_string(&rom_log) {
        assert!(
            !txt.contains("Script error:") && !txt.contains("Condition = Script Error"),
            "Authority hit a fatal Lua Script error! Check LogOutput.log!"
        );
        println!("[LIVE SMOKE] Authority LogOutput.log key lines:");
        for line in txt.lines() {
            if line.contains("Hades2Together")
                || line.contains("steam")
                || line.contains("Steam")
                || line.contains("Hub_PreRun")
                || line.contains("F_Opening01")
                || line.contains("F_Reprieve01")
                || line.contains("made it")
                || line.contains("Window Inactive")
            {
                println!("  {line}");
            }
        }
    }

    // Stage 2: append foreground client alongside running authority (verifies H6 mutex isolation)
    let mut opts2 = opts.clone();
    opts2.with_client = true;
    let live_lid = post_hide_status.as_ref().and_then(|s| s.lobby_id.as_deref());
    let client_specs = plan_lobby_client_processes(&opts2, live_lid).expect("plan stage2");
    let client_plan = LaunchPlan {
        action: "host".to_string(),
        mode: ConnectionMode::Steam,
        dry_run: false,
        with_client: true,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: client_specs,
    };
    let (assembled2, _prepared2) = assemble_launch_plan(
        &client_plan,
        &readiness,
        "LiveSmokeHost",
        player_port,
        "127.0.0.1",
        "127.0.0.1",
        "127.0.0.1",
        web_port,
        4,
        None,
    )
    .expect("assemble stage2");

    let appended = guard
        .0
        .as_mut()
        .unwrap()
        .append_specs(&assembled2.processes)
        .expect("append stage2 client");
    assert_eq!(appended.len(), 1);
    println!("[LIVE SMOKE] Stage 2 client spawned pid={}", appended[0].pid);

    // Wait 8 seconds and verify BOTH authority and client remain alive (no mutex refusal exit!)
    std::thread::sleep(Duration::from_secs(8));
    let report = guard.0.as_mut().unwrap().poll_status();
    println!(
        "[LIVE SMOKE] 8s after Stage 2: active={} running_count={} procs={:?}",
        report.active, report.running_count, report.processes
    );
    assert!(
        guard.0.as_mut().unwrap().has_alive_role("authority"),
        "authority died after Stage 2 client launch"
    );
    assert!(
        guard.0.as_mut().unwrap().has_alive_role("client"),
        "Stage 2 client died (check H6 mutex isolation!)"
    );

    // Final clean stop
    let stopped = guard.0.as_mut().unwrap().stop_all();
    assert!(!stopped.active);
    assert_eq!(stopped.running_count, 0);
    println!("[LIVE SMOKE] ALL CHECKS PASSED & ALL PROCESSES STOPPED CLEANLY");
}
