#!/usr/bin/env python3
"""Build the Windows NSIS installer, portable ZIP archive, and SHA-256 checksums.

1. Compiles Release ``h2t.exe`` (CLI) and stages it as a Tauri resource so it is
   installed directly alongside ``h2t-launcher.exe``.
2. Invokes Tauri 2 CLI (``npx --yes @tauri-apps/cli@2 build --bundles nsis``) with
   a temporary config override (leaving ``src-tauri/tauri.conf.json`` clean for
   standard ``cargo check`` / ``cargo test``).
3. Copies the NSIS installer to ``<out-dir>/Hades2Together-Setup.exe``.
4. Packages ``<out-dir>/Hades2Together-Launcher-v<ver>-win64.zip`` containing
   ``h2t-launcher.exe`` and ``h2t.exe`` for atomic in-app updates and D127 rollback.
5. Writes ``.sha256`` sidecars and ``SHA256SUMS.txt``.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

_LEGACY_FLAGS = {
    "-outdir": "--out-dir",
    "-version": "--version",
    "-modbundledir": "--mod-bundle-dir",
}


def _normalize_argv(argv: list[str]) -> list[str]:
    """Accept both standard ``--kebab-case`` and legacy ``-PascalCase`` flags."""
    out: list[str] = []
    for arg in argv:
        mapped = _LEGACY_FLAGS.get(arg.lower())
        out.append(mapped if mapped is not None else arg)
    return out


def _read_workspace_version(cargo_toml: Path) -> str:
    text = cargo_toml.read_text(encoding="utf-8")
    match = re.search(r'(?m)^\s*version\s*=\s*"([^"]+)"', text)
    if not match:
        raise RuntimeError(f"Could not determine workspace version from {cargo_toml}")
    return match.group(1)


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest().lower()


def _copy_dir_contents(src_dir: Path, dst_dir: Path, *, ignore_pyc: bool = False) -> None:
    if dst_dir.exists():
        shutil.rmtree(dst_dir)
    ignore_fn = shutil.ignore_patterns("__pycache__", "*.pyc", "*.pyo") if ignore_pyc else None
    shutil.copytree(src_dir, dst_dir, ignore=ignore_fn)


def _write_zip_from_dir(src_dir: Path, zip_path: Path) -> None:
    if zip_path.exists():
        zip_path.unlink()
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for item in sorted(src_dir.rglob("*")):
            if item.is_file():
                zf.write(item, arcname=item.relative_to(src_dir).as_posix())


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Build Hades2Together Windows NSIS installer, portable ZIP, and SHA-256 sums."
    )
    parser.add_argument(
        "--out-dir",
        default="",
        help="Destination directory for built release artifacts (defaults to launcher/dist).",
    )
    parser.add_argument(
        "--version",
        default="",
        help="Optional version override (defaults to [workspace.package].version in launcher/Cargo.toml).",
    )
    parser.add_argument(
        "--mod-bundle-dir",
        default="",
        help="Optional directory of mod runtime files to bundle under mod/.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    args = build_parser().parse_args(_normalize_argv(raw_argv))

    script_dir = Path(__file__).resolve().parent
    launcher_dir = script_dir.parent
    tauri_dir = launcher_dir / "src-tauri"
    cargo_toml_path = launcher_dir / "Cargo.toml"

    version = args.version.strip() or _read_workspace_version(cargo_toml_path)
    out_dir_full = Path(args.out_dir).resolve() if args.out_dir.strip() else (launcher_dir / "dist").resolve()

    if "saved games/hades ii" in out_dir_full.as_posix().lower():
        raise RuntimeError(
            f"Refusing to output build artifacts inside Saved Games\\Hades II: {out_dir_full}"
        )

    out_dir_full.mkdir(parents=True, exist_ok=True)
    stage_dir = out_dir_full / "_tauri_stage"
    if stage_dir.exists():
        shutil.rmtree(stage_dir)
    stage_dir.mkdir(parents=True, exist_ok=True)

    print(f"[D129] Building Hades2Together v{version} Windows NSIS installer + portable ZIP...")
    print(f"[D129] Launcher dir: {launcher_dir}")
    print(f"[D129] Output dir:   {out_dir_full}")

    # 1. Build Release h2t CLI binary
    print("[D129] Step 1/4: Building Release h2t.exe (h2t-cli)...")
    cargo_bin = shutil.which("cargo") or "cargo"
    subprocess.run([cargo_bin, "build", "--release", "-p", "h2t-cli"], cwd=str(launcher_dir), check=True)

    h2t_cli_exe = launcher_dir / "target" / "release" / "h2t.exe"
    if not h2t_cli_exe.is_file():
        raise FileNotFoundError(f"Expected CLI binary not found at {h2t_cli_exe}")

    # 2. Write temporary Tauri config override to bundle h2t.exe ( plus mod runtime & agent-tools/player)
    repo_root = launcher_dir.parent
    override_config_path = stage_dir / "tauri.bundle.override.json"
    resources_map: dict[str, str] = {"../target/release/h2t.exe": "h2t.exe"}
    resolved_mod_dir: Path | None = None
    if args.mod_bundle_dir.strip():
        candidate_mod = Path(args.mod_bundle_dir).resolve()
        if candidate_mod.is_dir():
            resolved_mod_dir = candidate_mod
            mod_stage = launcher_dir / "target" / "release" / "_mod_resource_stage"
            _copy_dir_contents(resolved_mod_dir, mod_stage, ignore_pyc=True)
            for mf in sorted(mod_stage.rglob("*")):
                if mf.is_file():
                    rel = mf.relative_to(mod_stage).as_posix()
                    resources_map[f"../target/release/_mod_resource_stage/{rel}"] = f"mod/{rel}"

    player_tools_src = repo_root / "tools" / "player"
    agent_tools_stage: Path | None = None
    if player_tools_src.is_dir():
        agent_tools_stage = launcher_dir / "target" / "release" / "_agent_tools_stage"
        _copy_dir_contents(player_tools_src, agent_tools_stage / "player", ignore_pyc=True)
        for af in sorted(agent_tools_stage.rglob("*")):
            if af.is_file():
                rel = af.relative_to(agent_tools_stage).as_posix()
                resources_map[f"../target/release/_agent_tools_stage/{rel}"] = f"agent-tools/{rel}"

    override_obj = {"bundle": {"resources": resources_map}}
    override_config_path.write_text(json.dumps(override_obj, indent=2) + "\n", encoding="utf-8")

    # 3. Build Release h2t-launcher.exe + NSIS installer via Tauri 2 CLI
    print("[D129] Step 2/4: Building Tauri 2 Release + NSIS installer...")
    npx_bin = shutil.which("npx") or "npx"
    subprocess.run(
        [npx_bin, "--yes", "@tauri-apps/cli@2", "build", "--bundles", "nsis", "--config", str(override_config_path)],
        cwd=str(tauri_dir),
        check=True,
    )

    launcher_exe = launcher_dir / "target" / "release" / "h2t-launcher.exe"
    if not launcher_exe.is_file():
        raise FileNotFoundError(f"Expected launcher binary not found at {launcher_exe}")

    nsis_bundle_dir = launcher_dir / "target" / "release" / "bundle" / "nsis"
    setup_candidates = sorted(
        (p for p in nsis_bundle_dir.glob("*-setup.exe") if p.is_file()),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    if not setup_candidates:
        raise FileNotFoundError(f"No *-setup.exe found in {nsis_bundle_dir}")
    built_setup = setup_candidates[0]

    final_setup_path = out_dir_full / "Hades2Together-Setup.exe"
    shutil.copy2(built_setup, final_setup_path)
    print(f"[D129] Copied NSIS installer -> {final_setup_path} ({built_setup.stat().st_size} bytes)")

    # 4. Build portable / auto-updater ZIP (and standalone Mod ZIP when --mod-bundle-dir is provided)
    print("[D129] Step 3/4: Packaging portable/auto-update ZIP and Mod ZIP...")
    zip_name = f"Hades2Together-Launcher-v{version}-win64.zip"
    final_zip_path = out_dir_full / zip_name
    zip_stage_dir = stage_dir / "portable"
    zip_stage_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(launcher_exe, zip_stage_dir / "h2t-launcher.exe")
    shutil.copy2(h2t_cli_exe, zip_stage_dir / "h2t.exe")
    if resolved_mod_dir is not None:
        _copy_dir_contents(resolved_mod_dir, zip_stage_dir / "mod", ignore_pyc=True)
    if agent_tools_stage is not None and agent_tools_stage.is_dir():
        _copy_dir_contents(agent_tools_stage, zip_stage_dir / "agent-tools", ignore_pyc=True)
    _write_zip_from_dir(zip_stage_dir, final_zip_path)

    artifacts = [final_setup_path, final_zip_path]
    if resolved_mod_dir is not None:
        mod_zip_path = out_dir_full / f"Hades2Together-Mod-{version}.zip"
        mod_zip_stage = stage_dir / "mod_pkg"
        _copy_dir_contents(resolved_mod_dir, mod_zip_stage, ignore_pyc=True)
        for doc_name in ("CHANGELOG.md", "LICENSE", "LICENSE-EXCEPTION.md", "README.md"):
            doc_src = repo_root / doc_name
            if doc_src.is_file():
                shutil.copy2(doc_src, mod_zip_stage / doc_name)
        _write_zip_from_dir(mod_zip_stage, mod_zip_path)
        artifacts.append(mod_zip_path)

    # 5. Compute SHA-256 checksums
    print("[D129] Step 4/4: Writing SHA-256 checksums...")
    sum_lines: list[str] = []
    summary_rows: list[tuple[str, int, str, Path]] = []
    for art in artifacts:
        digest = _sha256_file(art)
        line = f"{digest}  {art.name}"
        sum_lines.append(line)
        Path(f"{art}.sha256").write_text(line + "\n", encoding="utf-8")
        summary_rows.append((art.name, art.stat().st_size, digest, art))

    (out_dir_full / "SHA256SUMS.txt").write_text("\n".join(sum_lines) + "\n", encoding="utf-8")
    shutil.rmtree(stage_dir, ignore_errors=True)

    print("[D129] Build completed successfully:")
    for name, size, digest, path in summary_rows:
        print(f"  {name}  {size} bytes  sha256={digest}  ({path})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
