#!/usr/bin/env python3
"""Deep query & report extractor over headless_binary_audit.json + Hades2.exe strings/disasm (D109)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Any


DUMPBIN = Path(
    r"C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\VC\Tools\MSVC\14.50.35717\bin\Hostx64\x64\dumpbin.exe"
)
GAME_EXE = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship\Hades2.exe")


def dump_imports(data: dict[str, Any], out_dir: Path) -> None:
    lines: list[str] = ["# Hades2.exe Imports & Ship DLL Dependencies\n"]
    exe = data["hades2_exe"]
    lines.append("## Direct Imports (IAT)\n")
    for dll, funcs in sorted(exe["imports"].items()):
        lines.append(f"### {dll} ({len(funcs)})")
        lines.append(", ".join(funcs))
        lines.append("")
    lines.append("## Delay-Load Imports\n")
    for dll, funcs in sorted(exe["delay_imports"].items()):
        lines.append(f"### {dll} ({len(funcs)})")
        lines.append(", ".join(funcs))
        lines.append("")
    lines.append("## Ship/*.dll Dependency Matrix\n")
    for name, info in sorted(data["ship_dlls"].items()):
        imps = sorted(info.get("imports", {}).keys())
        dimps = sorted(info.get("delay_imports", {}).keys())
        lines.append(
            f"- **{name}** ({info['size']:,} B, exports={info.get('export_count', len(info.get('exports', [])))}): "
            f"imports={imps}" + (f" delay={dimps}" if dimps else "")
        )
    # Key DLL exports: fmod, fmodstudio, steam_api64, SDL2
    for key_dll in ("fmod.dll", "fmodstudio.dll", "steam_api64.dll", "SDL2.dll", "bink2w64.dll"):
        info = data["ship_dlls"].get(key_dll)
        if not info:
            continue
        exps = info.get("exports_filtered") or info.get("exports") or []
        lines.append(f"\n### Key Exports of {key_dll} (showing {len(exps)} of {info.get('export_count', len(exps))})")
        lines.append("\n".join(exps[:150]))
    (out_dir / "01_imports_dlls.txt").write_text("\n".join(lines), encoding="utf-8")


def dump_config_options(data: dict[str, Any], out_dir: Path) -> None:
    opts = data["pdb_symbols"]["buckets"]["config_options"]
    # Deduplicate by clean option name
    clean = []
    seen = set()
    for s in sorted(opts, key=lambda x: x["name"]):
        name = s["name"]
        m = re.search(r"ConfigOptions::([A-Za-z0-9_]+)", name)
        short = m.group(1) if m else name
        if short in seen:
            continue
        seen.add(short)
        clean.append((short, hex(s["rva"]), s["size"], name))

    categories = {
        "graphics_render": re.compile(
            r"(Render|D3D|DirectX|Vulkan|Warp|Gpu|GPU|Adapter|Shader|Texture|VSync|Fps|FPS|Frame|"
            r"Refresh|Resolution|Window|Display|Monitor|Fullscreen|Borderless|Screen|Aspect|"
            r"Mip|Lighting|Bloom|Shadow|Particle|Vfx|VFX|Draw|Present|SwapChain|BackBuffer|"
            r"AntiAlias|MSAA|FXAA|HDR|Graphics|Quality|LowSpec|Headless|Null|Skip|Movie|Bink|Video|"
            r"Camera|Zoom|Parallax|Gamma|Color|Aftermath|Pix|DebugDraw|ImGui|Portrait|Anim|3D|Granny)",
            re.I,
        ),
        "audio_sound": re.compile(
            r"(Audio|Sound|Fmod|FMOD|Voice|Music|Sfx|SFX|Volume|Mute|Bank|Speech|Subtit|Master|Ambient|Mix|Bus)",
            re.I,
        ),
        "steam_platform_save": re.compile(
            r"(Steam|Epic|Eos|EOS|Gog|GOG|Cloud|Save|Profile|Log|AlternateLog|Discord|Platform|"
            r"Offline|Online|Net|Socket|Server|Client|Host|Auth|Drm|DRM|Achieve|RichPresence|"
            r"Telemetry|Crash|Analytics|DevSave|DirectLoad|Lang|Locale)",
            re.I,
        ),
        "loop_input_focus": re.compile(
            r"(Focus|Minimize|Pause|Tick|Step|Time|Clock|Delta|Sleep|Yield|Idle|Thread|Worker|"
            r"Job|Pool|Memory|Heap|GC|Lua|Script|Control|Input|Mouse|Keyboard|GamePad|Rumble|Haptic|HotSwap)",
            re.I,
        ),
    }

    lines = [f"# sgg::ConfigOptions ({len(clean)} unique symbols)\n"]
    categorized: dict[str, list[tuple[str, str, int, str]]] = {k: [] for k in categories}
    other = []
    for item in clean:
        matched = False
        for k, pat in categories.items():
            if pat.search(item[0]):
                categorized[k].append(item)
                matched = True
        if not matched:
            other.append(item)

    for k, items in categorized.items():
        lines.append(f"\n## Category: {k} ({len(items)})")
        for short, rva, sz, full in items:
            lines.append(f"  {short:48s} RVA={rva:>10s} sz={sz:<4d}  ({full})")

    lines.append(f"\n## Other ConfigOptions ({len(other)})")
    for short, rva, sz, _ in other:
        lines.append(f"  {short:48s} RVA={rva:>10s} sz={sz:<4d}")

    (out_dir / "02_config_options.txt").write_text("\n".join(lines), encoding="utf-8")


def dump_pdb_buckets(data: dict[str, Any], out_dir: Path) -> None:
    buckets = data["pdb_symbols"]["buckets"]
    for bname in (
        "cli_and_app_boot",
        "renderer_and_graphics",
        "window_and_focus",
        "audio_and_fmod",
        "steam_and_platform",
        "packages_and_assets",
        "loop_clock_animation",
        "camera_and_screen",
        "imgui_and_debug",
    ):
        syms = sorted(buckets[bname], key=lambda x: x["rva"])
        # Filter out pure ConfigOptions duplicates in cli_and_app_boot
        if bname == "cli_and_app_boot":
            syms = [s for s in syms if "ConfigOptions::" not in s["name"]]
        lines = [f"# Bucket: {bname} ({len(syms)} symbols)\n"]
        for s in syms:
            lines.append(f"  RVA={hex(s['rva']):>10s} sz={s['size']:<6d} tag={s['tag']:<3d} {s['name']}")
        (out_dir / f"03_pdb_{bname}.txt").write_text("\n".join(lines), encoding="utf-8")


def dump_strings_and_content(data: dict[str, Any], out_dir: Path) -> None:
    st = data["strings"]
    lines = ["# Strings & CLI Flags\n"]
    lines.append(f"## Slash Flags ({len(st['slash_flags'])})")
    lines.extend("  " + x for x in st["slash_flags"])
    lines.append(f"\n## Dash Flags ({len(st['dash_flags'])})")
    lines.extend("  " + x for x in st["dash_flags"][:200])
    for k, hits in st["keyword_hits"].items():
        lines.append(f"\n## Keyword: {k} ({len(hits)})")
        lines.extend("  " + x for x in hits[:250])
    lines.append(f"\n## steam_api64.dll Strings ({len(st['steam_dll_hits'])})")
    lines.extend("  " + x for x in st["steam_dll_hits"][:250])
    (out_dir / "04_strings_cli.txt").write_text("\n".join(lines), encoding="utf-8")

    c = data["content"]
    clines = ["# Content & Disk Footprint\n"]
    clines.append("## Top Directories")
    for k, v in c["top_dirs"].items():
        clines.append(f"  {k:12s} {v['files']:6d} files  {v['bytes'] / (1024*1024):10.2f} MB")
    clines.append("\n## Content Subdirectories (by ext)")
    for sub, info in c["content_subdirs"].items():
        clines.append(f"  {sub:12s} {info['files']:6d} files  {info['bytes'] / (1024*1024):10.2f} MB")
        for ext, einfo in sorted(info["by_ext"].items(), key=lambda x: -x[1]["bytes"]):
            clines.append(f"    {ext:22s} {einfo['files']:5d} files  {einfo['bytes'] / (1024*1024):10.2f} MB")
    clines.append("\n## Packages Top 30")
    for p in c["packages_detail"].get("top_30", []):
        clines.append(f"  {p['name']:50s} {p['bytes'] / (1024*1024):8.2f} MB")
    clines.append("\n## Package Sample Headers")
    for ext, hdr in c["packages_detail"].get("sample_headers", {}).items():
        clines.append(f"  {ext}: {hdr}")
    clines.append("\n## Audio Subfolders & Top 20")
    for fld, finfo in sorted(c["audio_detail"].get("by_folder", {}).items()):
        clines.append(f"  {fld:35s} {finfo['files']:4d} files  {finfo['bytes'] / (1024*1024):8.2f} MB")
    for a in c["audio_detail"].get("top_20", []):
        clines.append(f"  {a['name']:50s} {a['bytes'] / (1024*1024):8.2f} MB")
    clines.append("\n## Release/ Files")
    for rf in c.get("release_files", []):
        clines.append(f"  {rf['name']:40s} {rf['bytes'] / (1024*1024):8.2f} MB")
    (out_dir / "05_content_footprint.txt").write_text("\n".join(clines), encoding="utf-8")


def disasm_functions(data: dict[str, Any], out_dir: Path) -> None:
    """Use dumpbin /DISASM /RANGE on critical functions found in PDB."""
    if not DUMPBIN.exists() or not GAME_EXE.exists():
        return
    image_base = int(data["hades2_exe"]["image_base"], 16)
    all_syms: dict[str, dict[str, Any]] = {}
    for b in data["pdb_symbols"]["buckets"].values():
        for s in b:
            all_syms[s["name"]] = s

    # Pick exact interesting functions by substring match
    targets = [
        "sgg::App::Initialize",
        "sgg::App::Update",
        "sgg::App::Draw",
        "sgg::StartApp",
        "sgg::SteamWrapper::Initialize",
        "sgg::AudioManager::Initialize",
        "sgg::AudioManager::Load",
        "initRenderer",
        "d3d12_initRenderer",
        "addSwapChain",
        "d3d12_addSwapChain",
        "InitWindow",
        "sgg::Platform",
        "sgg::ConfigOptions",
        "sgg::OptionSet",
    ]
    matched: list[dict[str, Any]] = []
    seen_rva = set()
    for name, s in all_syms.items():
        if s["size"] == 0 or s["rva"] in seen_rva:
            continue
        if any(t in name for t in targets) and len(matched) < 40:
            # Prefer exact/core functions (avoid huge template noise)
            if "std::" in name or "eastl::" in name:
                continue
            seen_rva.add(s["rva"])
            matched.append(s)

    disasm_lines = [f"# Key Function Disassembly Targets ({len(matched)})\n"]
    for s in sorted(matched, key=lambda x: x["rva"]):
        va_start = image_base + s["rva"]
        va_end = va_start + min(s["size"], 0x800)
        disasm_lines.append(
            f"## {s['name']}  RVA={hex(s['rva'])} size={s['size']} VA={hex(va_start)}..{hex(va_end)}"
        )
        cmd = [str(DUMPBIN), "/NOLOGO", "/DISASM:NOBYTES", f"/RANGE:{hex(va_start)},{hex(va_end)}", str(GAME_EXE)]
        res = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=15)
        body = [ln for ln in res.stdout.splitlines() if ln.strip().startswith("000000014") or ":" in ln]
        disasm_lines.extend(body[:120])
        disasm_lines.append("")
    (out_dir / "06_key_disasm.txt").write_text("\n".join(disasm_lines), encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--audit-json", type=Path, required=True)
    ap.add_argument("--out-dir", type=Path, required=True)
    args = ap.parse_args()

    data = json.loads(args.audit_json.read_text(encoding="utf-8"))
    args.out_dir.mkdir(parents=True, exist_ok=True)
    dump_imports(data, args.out_dir)
    dump_config_options(data, args.out_dir)
    dump_pdb_buckets(data, args.out_dir)
    dump_strings_and_content(data, args.out_dir)
    disasm_functions(data, args.out_dir)
    print(f"Wrote deep inspection reports to {args.out_dir}")
    for p in sorted(args.out_dir.iterdir()):
        print(f"  {p.name:36s} {p.stat().st_size:9d} B")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
