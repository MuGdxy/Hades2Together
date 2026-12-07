use std::path::PathBuf;
use std::process::{Command, Stdio};

fn sanitize_commit(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(16)
        .collect();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned)
    }
}

fn sanitize_branch(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control() && !c.is_whitespace())
        .take(128)
        .collect();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned)
    }
}

fn run_git(args: &[&str]) -> Option<String> {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").ok()?);
    let output = Command::new("git")
        .args(args)
        .current_dir(&manifest_dir)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&output.stdout).into_owned())
}

fn detect_git_short_head() -> Option<String> {
    if let Ok(env_val) = std::env::var("H2T_BUILD_GIT_COMMIT") {
        if let Some(clean) = sanitize_commit(&env_val) {
            return Some(clean);
        }
    }
    let out = run_git(&["rev-parse", "--short", "HEAD"])?;
    sanitize_commit(&out)
}

fn detect_git_branch() -> Option<String> {
    if let Ok(env_val) = std::env::var("H2T_BUILD_GIT_BRANCH") {
        if let Some(clean) = sanitize_branch(&env_val) {
            return Some(clean);
        }
    }
    let out = run_git(&["rev-parse", "--abbrev-ref", "HEAD"])?;
    sanitize_branch(&out)
}

fn detect_git_dirty() -> Option<bool> {
    if let Ok(env_val) = std::env::var("H2T_BUILD_GIT_DIRTY") {
        match env_val.trim().to_ascii_lowercase().as_str() {
            "1" | "true" | "yes" => return Some(true),
            "0" | "false" | "no" => return Some(false),
            _ => {}
        }
    }
    let out = run_git(&["status", "--porcelain"])?;
    Some(!out.trim().is_empty())
}

fn emit_git_rerun_hints() {
    println!("cargo:rerun-if-env-changed=H2T_BUILD_GIT_COMMIT");
    println!("cargo:rerun-if-env-changed=H2T_BUILD_GIT_BRANCH");
    println!("cargo:rerun-if-env-changed=H2T_BUILD_GIT_DIRTY");
    let Ok(manifest) = std::env::var("CARGO_MANIFEST_DIR") else {
        return;
    };
    let manifest_path = PathBuf::from(manifest);
    // Repo root is `<repo>/launcher/crates/h2t-core` -> 3 ancestors up.
    let Some(repo_root) = manifest_path
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| p.parent())
    else {
        return;
    };
    let dot_git = repo_root.join(".git");
    if dot_git.is_dir() {
        let head = dot_git.join("HEAD");
        if head.is_file() {
            println!("cargo:rerun-if-changed={}", head.display());
        }
    } else if dot_git.is_file() {
        // Git worktree `.git` file points to `gitdir: <path>`.
        println!("cargo:rerun-if-changed={}", dot_git.display());
        if let Ok(text) = std::fs::read_to_string(&dot_git) {
            if let Some(rest) = text.trim().strip_prefix("gitdir:") {
                let gitdir_raw = PathBuf::from(rest.trim());
                let gitdir = if gitdir_raw.is_absolute() {
                    gitdir_raw
                } else {
                    repo_root.join(gitdir_raw)
                };
                let head = gitdir.join("HEAD");
                if head.is_file() {
                    println!("cargo:rerun-if-changed={}", head.display());
                }
            }
        }
    }
}

fn main() {
    emit_git_rerun_hints();
    let commit = detect_git_short_head().unwrap_or_else(|| "nogit".to_string());
    let branch = detect_git_branch().unwrap_or_default();
    let dirty = match detect_git_dirty() {
        Some(true) => "true",
        Some(false) => "false",
        None => "",
    };
    println!("cargo:rustc-env=H2T_BUILD_GIT_COMMIT={commit}");
    println!("cargo:rustc-env=H2T_BUILD_GIT_BRANCH={branch}");
    println!("cargo:rustc-env=H2T_BUILD_GIT_DIRTY={dirty}");
}
