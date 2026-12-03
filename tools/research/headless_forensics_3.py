#!/usr/bin/env python3
"""Final surgical binary forensics for D109:
1. AddDeviceFast (0x1f500) & AddDevice (0x20100): exact WARP software adapter rejection RVA
2. Caller of IrisMainApp::Update / WindowsMain: exact minimized freeze check
3. CmdRecord_EndFrame (0x1f9eb0) & queuePresent: exact D3D12 ExecuteCommandLists + Present chain
4. LoadPackage (0x1a34e0) & Bink::OpenMovie (0x196dc0) & strictpackagechecks: asset slimming safety
5. Exact logic->render coupling (GetScreenCenter, NotifyOnAnimationTimeRemaining, Granny/Bink)
"""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import struct
import subprocess

from headless_forensics import (
    DUMPBIN,
    GAME_EXE,
    annotate_disasm,
    disasm_range,
    load_all_pdb_symbols,
    parse_sections,
    read_cstr,
    rva_to_off,
)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", type=Path, required=True)
    args = ap.parse_args()
    out_dir: Path = args.out_dir
    out_dir.mkdir(parents=True, exist_ok=True)

    buf = GAME_EXE.read_bytes()
    image_base, secs = parse_sections(buf)
    syms = load_all_pdb_symbols()
    rva_to_sym: dict[int, str] = {}
    for s in syms:
        rva_to_sym.setdefault(s["rva"], s["name"])

    # Find WindowsMain / main / minimized / queuePresent / LoadPackage / RenderThread symbols
    pat = re.compile(
        r"(^main$|WindowsMain|AddDevice|queuePresent|acquireNextImage|Present|"
        r"RenderCommands::|RenderThread|ProcessRenderCommands|RunRenderThread|"
        r"strictpackage|LoadPackage|OpenMovie|Read2DTexture|ReadTexture2D|"
        r"NotifyOnAnimation|GetScreenCenter|AudioManager::Play2D|AudioManager::Play3D|"
        r"ScriptAction::PlaySpeech|AudioManager::VOCallback)",
        re.I,
    )
    found_syms = [
        s
        for s in sorted(syms, key=lambda x: x["rva"])
        if pat.search(s["name"]) and "dtor$" not in s["name"] and "eastl::" not in s["name"]
    ]
    (out_dir / "20_extra_symbols.txt").write_text(
        "\n".join(f"RVA={hex(s['rva']):>10s} sz={s['size']:<6d} {s['name']}" for s in found_syms),
        encoding="utf-8",
    )

    def dump_group(fname: str, names: list[str], cap_default: int = 0x1000) -> None:
        lines = [f"# {fname}\n"]
        for nm in names:
            ms = [s for s in syms if s["name"] == nm and s["size"] > 0]
            if not ms:
                ms = [s for s in syms if nm in s["name"] and s["size"] > 0 and "dtor$" not in s["name"]][:2]
            for s in ms:
                cap = min(s["size"], cap_default)
                lines.append(f"\n{'='*78}")
                lines.append(f"FUNC: {s['name']}  RVA={hex(s['rva'])}  size={s['size']} (disasm {cap} B)")
                lines.append(f"{'='*78}")
                raw = disasm_range(image_base, s["rva"], cap)
                lines.extend(annotate_disasm(raw, buf, image_base, secs, rva_to_sym))
        (out_dir / fname).write_text("\n".join(lines), encoding="utf-8")

    dump_group("21_adddevice_warp.txt", ["AddDeviceFast", "AddDevice"], cap_default=0x1400)
    dump_group(
        "22_present_and_mainloop.txt",
        [
            "WindowsMain",
            "main",
            "sgg::ForgeRenderer::CmdRecord_EndFrame",
            "queuePresent",
            "sgg::RenderCommands::RunRenderThread",
            "sgg::RenderCommands::ProcessRenderCommands",
            "sgg::RenderCommands::Run",
        ],
        cap_default=0x1000,
    )
    dump_group(
        "23_packages_bink_speech.txt",
        [
            "sgg::GameAssetManager::LoadPackage",
            "sgg::Bink::OpenMovie",
            "sgg::Bink::Movie::Load",
            "sgg::AudioManager::Play2D",
            "sgg::ScriptAction::PlaySpeech",
        ],
        cap_default=0x1000,
    )

    # Check if strictpackagechecks is referenced in StartApp or GameAssetManager
    # Also inspect all ConfigOptions bool/int/float/string defaults by parsing registerField calls in 0x1F80..0x9200
    reg_lines = ["# Selected ConfigOptions Defaults (parsed from dynamic initializers)\n"]
    wanted = {
        "DisableAudio",
        "AllowPlaySpeech",
        "LoadAllAudio",
        "LoadAllVoice",
        "MonoSound",
        "BackgroundAudioThread",
        "DisableBinks",
        "DisableRenderThread",
        "EnableVfx",
        "DrawBloom",
        "DrawBlur",
        "DrawLights",
        "DrawGround",
        "DrawColorGrading",
        "DrawHealthFX",
        "LightAndShadowEffect",
        "MSAA",
        "Max3DShadows",
        "ShowUIAnimations",
        "UseLowResAssets",
        "AutoDetectLowResAssets",
        "UseHalfResolutionOverlays",
        "VSync",
        "FpsLimit",
        "GraphicsAdapter",
        "GraphicsQualityPreset",
        "Resolution",
        "FullScreen",
        "NoBorder",
        "RequireFocusToUpdate",
        "FixedStep",
        "MaxWorkerThreads",
        "AllowSaveLoad",
        "UseDevSaves",
        "EnableCloudSaves",
        "FastDeviceCreation",
        "UseSwapchainBlit",
        "AllowSwapchainTearing",
        "LoadWithGraphicsQueue",
        "LoadingSkipRenderFrames",
        "UseOcclusion",
        "VfxFrameCap",
        "PermanentVfxCap",
        "SfxFrameCap",
        "SecondaryEffectsFrameCap",
        "UseAnalytics",
        "CheckForCrashReports",
        "ShowLogFileError",
        "ShowSaveErrors",
        "SkipCollisionCheck",
        "AssetErrorAsserts",
        "MissingVOAsserts",
        "StreamlineSDL",
        "EnableSDLRawInputDriver",
        "UseMouse",
        "Rumble",
        "DirectLoad",
        "DirectLoadSave",
        "DirectLoadShell",
        "AudioMemoryPoolSize",
        "AudioMemoryPoolVoiceSize",
        "ShowFPS",
        "DebugLog",
    }
    for s in sorted(syms, key=lambda x: x["rva"]):
        m = re.match(r"`dynamic initializer for 'sgg::ConfigOptions::([A-Za-z0-9_]+)''$", s["name"])
        if not m or m.group(1) not in wanted:
            continue
        opt_name = m.group(1)
        raw = disasm_range(image_base, s["rva"], s["size"])
        # Extract registerField type + r9 default (MSVC mangled: ??$registerField@<T>@sgg@@...)
        txt = "\n".join(raw)
        tm = re.search(r"\?\?\$registerField@([^@]+)@sgg@@", txt)
        if not tm:
            tm = re.search(r"\?\?\$registerField@(.+?)@sgg@@", txt)
        ftype = tm.group(1) if tm else "?"
        if ftype == "_N":
            ftype = "bool"
        elif ftype == "H":
            ftype = "int"
        elif ftype == "I":
            ftype = "uint"
        elif ftype == "M":
            ftype = "float"
        elif "basic_string" in ftype:
            ftype = "string"
        elif "Resolution" in ftype:
            ftype = "Resolution"
        # Look for default value passed in r9d / r9b / xmm3 / string literal
        default = "?"
        if ftype == "bool":
            if re.search(r"xor\s+r9d,r9d", txt):
                default = "false"
            elif re.search(r"mov\s+r9b,1", txt) or re.search(r"mov\s+r9d,1\b", txt):
                default = "true"
        elif ftype in ("int", "uint"):
            dm = re.search(r"mov\s+r9d,([0-9A-Fa-f]+h?)", txt)
            if re.search(r"xor\s+r9d,r9d", txt):
                default = "0"
            elif dm:
                v = dm.group(1)
                val = int(v[:-1], 16) if v.endswith("h") else int(v)
                if ftype == "int" and val >= 0x80000000:
                    val -= 0x100000000
                default = str(val)
        elif ftype == "float":
            dm = re.search(r"movss\s+xmm3,dword ptr \[__real@([0-9A-Fa-f]{8})\]", txt)
            if re.search(r"xorps\s+xmm3,xmm3", txt):
                default = "0.0"
            elif dm:
                fval = struct.unpack(">f", bytes.fromhex(dm.group(1)))[0]
                default = f"{fval:g}"
        elif ftype == "string":
            sm = re.findall(r"lea\s+r8,\[\?\?_C@_[^@]+@([^@\]]+)@\]", txt)
            if sm:
                default = f'"{sm[0]}"'
            elif "mov         byte ptr [rsp+40h],0" in txt:
                default = '""'
        reg_lines.append(f"  /{opt_name:32s} type={ftype:10s} default={default:18s} initRVA={hex(s['rva'])}")
    (out_dir / "24_config_defaults_table.txt").write_text("\n".join(reg_lines), encoding="utf-8")

    print(f"Wrote surgical forensics to {out_dir}")
    for p in sorted(out_dir.iterdir()):
        print(f"  {p.name:36s} {p.stat().st_size:9d} B")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
