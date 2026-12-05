use std::path::{Path, PathBuf};
use std::process::Command;

use serde::{Deserialize, Serialize};

use crate::config::ensure_not_saved_games;
use crate::error::{H2tError, H2tResult};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BridgeCommandPlan {
    pub tool: String,
    pub action: String,
    pub script_path: PathBuf,
    pub script_exists: bool,
    pub program: String,
    pub args: Vec<String>,
    pub command_line_preview: String,
    pub dry_run: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stdout: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stderr: Option<String>,
}

fn format_preview(program: &str, args: &[String]) -> String {
    let mut parts = Vec::with_capacity(args.len() + 1);
    parts.push(program.to_string());
    for a in args {
        if a.contains(' ') {
            parts.push(format!("\"{a}\""));
        } else {
            parts.push(a.clone());
        }
    }
    parts.join(" ")
}

fn python_program() -> String {
    std::env::var("H2T_PYTHON")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "python".to_string())
}

fn execute_plan(mut plan: BridgeCommandPlan) -> H2tResult<BridgeCommandPlan> {
    if plan.dry_run {
        return Ok(plan);
    }
    if !plan.script_exists {
        return Err(H2tError::not_found(
            "bridge_script_missing",
            format!(
                "bridge script not found at {} (merge the sibling module branch or pass --dry-run)",
                plan.script_path.display()
            ),
        ));
    }
    let mut cmd = Command::new(&plan.program);
    cmd.args(&plan.args);
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    let output = cmd
        .output()
        .map_err(|e| H2tError::Bridge(format!("failed to spawn {}: {e}", plan.program)))?;

    let code = output.status.code().unwrap_or(1);
    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();
    plan.exit_code = Some(code);
    plan.stdout = Some(stdout);
    plan.stderr = Some(stderr);
    if !output.status.success() {
        return Err(H2tError::Bridge(format!(
            "{} {} exited with code {code}: {}",
            plan.tool,
            plan.action,
            plan.stderr.as_deref().unwrap_or("").trim()
        )));
    }
    Ok(plan)
}

/// Resolves the repository root containing `tools/`.
pub fn resolve_repo_root(override_repo: Option<&Path>, configured_repo: Option<&Path>) -> PathBuf {
    if let Some(r) = override_repo {
        return r.to_path_buf();
    }
    if let Some(r) = configured_repo {
        return r.to_path_buf();
    }
    if let Ok(cwd) = std::env::current_dir() {
        for ancestor in cwd.ancestors() {
            if ancestor.join("tools").is_dir() && ancestor.join("src").is_dir() {
                return ancestor.to_path_buf();
            }
        }
        return cwd;
    }
    PathBuf::from(".")
}

pub fn memory_status(repo_root: &Path, workspace_dir: &Path, dry_run: bool) -> H2tResult<BridgeCommandPlan> {
    ensure_not_saved_games(workspace_dir)?;
    let script = repo_root
        .join("tools")
        .join("player")
        .join("memory_workspace.py");
    let program = python_program();
    let args = vec![
        script.to_string_lossy().to_string(),
        "list".into(),
        "--dir".into(),
        workspace_dir.to_string_lossy().to_string(),
        "--json".into(),
    ];
    let plan = BridgeCommandPlan {
        tool: "memory_workspace".into(),
        action: "status".into(),
        script_exists: script.is_file(),
        script_path: script,
        command_line_preview: format_preview(&program, &args),
        program,
        args,
        dry_run,
        exit_code: None,
        stdout: None,
        stderr: None,
    };
    execute_plan(plan)
}

pub fn memory_export(
    repo_root: &Path,
    workspace_dir: &Path,
    zip_out: &Path,
    include_archive: bool,
    dry_run: bool,
) -> H2tResult<BridgeCommandPlan> {
    ensure_not_saved_games(workspace_dir)?;
    ensure_not_saved_games(zip_out)?;
    let script = repo_root
        .join("tools")
        .join("player")
        .join("memory_workspace.py");
    let program = python_program();
    let mut args = vec![
        script.to_string_lossy().to_string(),
        "export".into(),
        "--dir".into(),
        workspace_dir.to_string_lossy().to_string(),
        "--zip-out".into(),
        zip_out.to_string_lossy().to_string(),
    ];
    if include_archive {
        args.push("--include-archive".into());
    }
    let plan = BridgeCommandPlan {
        tool: "memory_workspace".into(),
        action: "export".into(),
        script_exists: script.is_file(),
        script_path: script,
        command_line_preview: format_preview(&program, &args),
        program,
        args,
        dry_run,
        exit_code: None,
        stdout: None,
        stderr: None,
    };
    execute_plan(plan)
}

pub fn memory_import(
    repo_root: &Path,
    workspace_dir: &Path,
    zip_in: &Path,
    mode: &str,
    dry_run: bool,
) -> H2tResult<BridgeCommandPlan> {
    ensure_not_saved_games(workspace_dir)?;
    if mode != "merge" && mode != "replace" {
        return Err(H2tError::validation_field(
            "invalid_import_mode",
            "mode",
            format!("memory import --mode must be 'merge' or 'replace', got {mode:?}"),
        ));
    }
    let script = repo_root
        .join("tools")
        .join("player")
        .join("memory_workspace.py");
    let program = python_program();
    let args = vec![
        script.to_string_lossy().to_string(),
        "import".into(),
        "--dir".into(),
        workspace_dir.to_string_lossy().to_string(),
        "--zip-in".into(),
        zip_in.to_string_lossy().to_string(),
        "--mode".into(),
        mode.to_string(),
    ];
    let plan = BridgeCommandPlan {
        tool: "memory_workspace".into(),
        action: "import".into(),
        script_exists: script.is_file(),
        script_path: script,
        command_line_preview: format_preview(&program, &args),
        program,
        args,
        dry_run,
        exit_code: None,
        stdout: None,
        stderr: None,
    };
    execute_plan(plan)
}

#[allow(clippy::too_many_arguments)]
pub fn memory_push_pr(
    repo_root: &Path,
    workspace_dir: &Path,
    branch: Option<&str>,
    base_branch: &str,
    title: Option<&str>,
    no_pr: bool,
    dry_run: bool,
) -> H2tResult<BridgeCommandPlan> {
    ensure_not_saved_games(workspace_dir)?;
    let script = repo_root
        .join("tools")
        .join("player")
        .join("memory_workspace.py");
    let program = python_program();
    let mut args = vec![
        script.to_string_lossy().to_string(),
        "git-push-pr".into(),
        "--dir".into(),
        workspace_dir.to_string_lossy().to_string(),
        "--base-branch".into(),
        base_branch.to_string(),
    ];
    if let Some(b) = branch {
        args.push("--branch".into());
        args.push(b.to_string());
    }
    if let Some(t) = title {
        args.push("--title".into());
        args.push(t.to_string());
    }
    if no_pr {
        args.push("--no-pr".into());
    }
    let plan = BridgeCommandPlan {
        tool: "memory_workspace".into(),
        action: "push-pr".into(),
        script_exists: script.is_file(),
        script_path: script,
        command_line_preview: format_preview(&program, &args),
        program,
        args,
        dry_run,
        exit_code: None,
        stdout: None,
        stderr: None,
    };
    execute_plan(plan)
}

pub fn memory_manager_api_plan(
    repo_root: &Path,
    workspace_dir: &Path,
    port: u16,
) -> H2tResult<BridgeCommandPlan> {
    ensure_not_saved_games(workspace_dir)?;
    let script = repo_root
        .join("tools")
        .join("player")
        .join("memory_manager_api.py");
    let program = python_program();
    let args = vec![
        script.to_string_lossy().to_string(),
        "--dir".into(),
        workspace_dir.to_string_lossy().to_string(),
        "--port".into(),
        port.to_string(),
    ];
    Ok(BridgeCommandPlan {
        tool: "memory_manager_api".into(),
        action: "serve".into(),
        script_exists: script.is_file(),
        script_path: script,
        command_line_preview: format_preview(&program, &args),
        program,
        args,
        dry_run: true,
        exit_code: None,
        stdout: None,
        stderr: None,
    })
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DebugReportOptions {
    pub profile: String,
    pub report_text: Option<String>,
    pub mode: Option<String>,
    pub upload: Option<String>,
    pub upstream_repo: String,
    pub fork_owner: Option<String>,
    pub dry_run: bool,
}

/// Builds (and optionally executes) a D121 Debug-to-PR Agent `triage` bridge invocation.
pub fn debug_report(repo_root: &Path, opts: &DebugReportOptions) -> H2tResult<BridgeCommandPlan> {
    if opts.profile != "player" && opts.profile != "developer" {
        return Err(H2tError::validation_field(
            "invalid_profile",
            "profile",
            format!(
                "debug --profile must be 'player' or 'developer', got {:?}",
                opts.profile
            ),
        ));
    }
    if let Some(m) = opts.mode.as_deref() {
        if !matches!(m, "ask" | "issue-only" | "autofix-pr") {
            return Err(H2tError::validation_field(
                "invalid_mode",
                "mode",
                format!("debug --mode must be ask | issue-only | autofix-pr, got {m:?}"),
            ));
        }
    }
    if let Some(u) = opts.upload.as_deref() {
        if !matches!(u, "ask" | "yes" | "no") {
            return Err(H2tError::validation_field(
                "invalid_upload",
                "upload",
                format!("debug --upload must be ask | yes | no, got {u:?}"),
            ));
        }
    }

    let script = repo_root
        .join("tools")
        .join("debug_agent")
        .join("cli.py");
    let program = python_program();
    let mut args = vec![
        script.to_string_lossy().to_string(),
        "triage".into(),
        "--profile".into(),
        opts.profile.clone(),
        "--repo".into(),
        repo_root.to_string_lossy().to_string(),
        "--upstream".into(),
        opts.upstream_repo.clone(),
        "--json".into(),
    ];
    if let Some(report) = opts.report_text.as_deref().filter(|s| !s.trim().is_empty()) {
        args.push("--report".into());
        args.push(report.to_string());
    }
    if let Some(m) = opts.mode.as_deref() {
        args.push("--mode".into());
        args.push(m.to_string());
    }
    if let Some(u) = opts.upload.as_deref() {
        args.push("--upload".into());
        args.push(u.to_string());
    }
    if let Some(fork) = opts.fork_owner.as_deref().filter(|s| !s.trim().is_empty()) {
        args.push("--fork-owner".into());
        args.push(fork.to_string());
    }
    if opts.dry_run {
        args.push("--dry-run".into());
    }

    let plan = BridgeCommandPlan {
        tool: "debug_agent".into(),
        action: "report".into(),
        script_exists: script.is_file(),
        script_path: script,
        command_line_preview: format_preview(&program, &args),
        program,
        args,
        dry_run: opts.dry_run,
        exit_code: None,
        stdout: None,
        stderr: None,
    };
    execute_plan(plan)
}
