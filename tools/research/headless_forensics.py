#!/usr/bin/env python3
"""Targeted binary forensics for Hades2.exe (D109):
- Exact CLI OptionSet registrations in StartApp
- Exact Resolution::MIN_WIDTH / MIN_HEIGHT & ConfigOptions defaults
- Disassembly of WARP check, AudioManager DisableAudio/NOSOUND, SteamWrapper,
  WinMain/WndProc/App::Update/Draw/ForgeRenderer, and Package/Bink loading.
"""

from __future__ import annotations

import argparse
import ctypes
from ctypes import wintypes
import json
from pathlib import Path
import re
import struct
import subprocess
import sys
from typing import Any


DUMPBIN = Path(
    r"C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\VC\Tools\MSVC\14.50.35717\bin\Hostx64\x64\dumpbin.exe"
)
GAME_ROOT = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II")
GAME_EXE = GAME_ROOT / "Ship" / "Hades2.exe"
SHIP_DIR = GAME_ROOT / "Ship"


def parse_sections(buf: bytes) -> tuple[int, list[dict[str, int]]]:
    pe_off = struct.unpack_from("<I", buf, 0x3C)[0]
    _, num_sec, _, _, _, opt_size, _ = struct.unpack_from("<HHIIIHH", buf, pe_off + 4)
    opt_off = pe_off + 24
    image_base = struct.unpack_from("<Q", buf, opt_off + 24)[0]
    sec_off = opt_off + opt_size
    secs = []
    for i in range(num_sec):
        raw_name, vsize, va, raw_size, raw_ptr, _, _, _, _, _ = struct.unpack_from(
            "<8sIIIIIIHHI", buf, sec_off + i * 40
        )
        secs.append(
            {
                "name": raw_name.split(b"\x00", 1)[0].decode("ascii", errors="replace"),
                "va": va,
                "vsize": vsize,
                "raw_ptr": raw_ptr,
                "raw_size": raw_size,
            }
        )
    return image_base, secs


def rva_to_off(secs: list[dict[str, int]], rva: int) -> int:
    for s in secs:
        if s["va"] <= rva < s["va"] + max(s["vsize"], s["raw_size"]):
            off = s["raw_ptr"] + (rva - s["va"])
            return off if rva - s["va"] < s["raw_size"] else -1
    return -1


def read_cstr(buf: bytes, off: int, max_len: int = 256) -> str:
    if off < 0 or off >= len(buf):
        return ""
    end = buf.find(b"\x00", off, min(len(buf), off + max_len))
    if end == -1:
        end = min(len(buf), off + max_len)
    raw = buf[off:end]
    if not raw or not all(32 <= b < 127 or b in (9, 10, 13) for b in raw):
        return ""
    return raw.decode("ascii", errors="replace")


def disasm_range(image_base: int, rva: int, size: int) -> list[str]:
    va_start = image_base + rva
    va_end = va_start + size
    cmd = [
        str(DUMPBIN),
        "/NOLOGO",
        "/DISASM:NOBYTES",
        f"/RANGE:{hex(va_start)},{hex(va_end)}",
        str(GAME_EXE),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=30)
    return res.stdout.splitlines()


def annotate_disasm(
    lines: list[str],
    buf: bytes,
    image_base: int,
    secs: list[dict[str, int]],
    rva_to_sym: dict[int, str],
) -> list[str]:
    """Annotate RIP-relative calls and data/string references in dumpbin output."""
    out = []
    # Matches patterns like: call 000000014001F270  or  [00000001403AB123h] or 00000001404BC123h
    addr_re = re.compile(r"(000000014[0-9A-Fa-f]{7})h?")
    for ln in lines:
        s = ln.rstrip()
        if not s or s.startswith(("Dump of file", "File Type:", "  Summary", "    ")):
            if not re.match(r"^\s*000000014", s):
                continue
        notes = []
        # Skip the instruction's own address at the start of the line
        colon = s.find(":")
        rhs = s[colon + 1 :] if colon != -1 else s
        for m in addr_re.finditer(rhs):
            va = int(m.group(1), 16)
            rva = va - image_base
            if rva in rva_to_sym:
                notes.append(f"SYM={rva_to_sym[rva]}")
            else:
                off = rva_to_off(secs, rva)
                if off >= 0:
                    cstr = read_cstr(buf, off, 140)
                    if len(cstr) >= 3:
                        notes.append(f'STR="{cstr}"')
        if notes:
            out.append(f"{s}    ; {' | '.join(notes)}")
        else:
            out.append(s)
    return out


def load_all_pdb_symbols() -> list[dict[str, Any]]:
    dbghelp = ctypes.WinDLL(str(SHIP_DIR / "dbghelp.dll"))
    MAX_SYM_NAME = 2000

    class SYMBOL_INFOW(ctypes.Structure):
        _fields_ = [
            ("SizeOfStruct", wintypes.ULONG),
            ("TypeIndex", wintypes.ULONG),
            ("Reserved", ctypes.c_uint64 * 2),
            ("Index", wintypes.ULONG),
            ("Size", wintypes.ULONG),
            ("ModBase", ctypes.c_uint64),
            ("Flags", wintypes.ULONG),
            ("Value", ctypes.c_uint64),
            ("Address", ctypes.c_uint64),
            ("Register", wintypes.ULONG),
            ("Scope", wintypes.ULONG),
            ("Tag", wintypes.ULONG),
            ("NameLen", wintypes.ULONG),
            ("MaxNameLen", wintypes.ULONG),
            ("Name", ctypes.c_wchar * MAX_SYM_NAME),
        ]

    CB = ctypes.WINFUNCTYPE(wintypes.BOOL, ctypes.POINTER(SYMBOL_INFOW), wintypes.ULONG, ctypes.c_void_p)
    dbghelp.SymSetOptions.argtypes = [wintypes.DWORD]
    dbghelp.SymInitializeW.argtypes = [wintypes.HANDLE, wintypes.LPCWSTR, wintypes.BOOL]
    dbghelp.SymLoadModuleExW.argtypes = [
        wintypes.HANDLE, wintypes.HANDLE, wintypes.LPCWSTR, wintypes.LPCWSTR,
        ctypes.c_uint64, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD,
    ]
    dbghelp.SymLoadModuleExW.restype = ctypes.c_uint64
    dbghelp.SymEnumSymbolsW.argtypes = [
        wintypes.HANDLE, ctypes.c_uint64, wintypes.LPCWSTR, CB, ctypes.c_void_p,
    ]
    dbghelp.SymCleanup.argtypes = [wintypes.HANDLE]

    dbghelp.SymSetOptions(0x2 | 0x4)
    hp = wintypes.HANDLE(0x2468)
    dbghelp.SymInitializeW(hp, str(SHIP_DIR), False)
    syms: list[dict[str, Any]] = []
    try:
        mb = dbghelp.SymLoadModuleExW(hp, None, str(GAME_EXE), None, 0x140000000, 0, None, 0)

        @CB
        def cb(ptr: Any, sz: int, _ctx: Any) -> bool:
            c = ptr.contents
            syms.append({"name": c.Name, "rva": int(c.Address - c.ModBase), "size": int(sz), "tag": int(c.Tag)})
            return True

        dbghelp.SymEnumSymbolsW(hp, mb, "*", cb, None)
    finally:
        dbghelp.SymCleanup(hp)
    return syms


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
    name_to_sym: dict[str, dict[str, Any]] = {}
    for s in syms:
        rva_to_sym.setdefault(s["rva"], s["name"])
        name_to_sym[s["name"]] = s

    # 1. Inspect key static constants & WinMain/WndProc/Update/Present/Minimize symbols
    const_lines = ["# Key Static Constants & Entry/Window/Loop Symbols\n"]
    for cname, fmt in (
        ("sgg::Resolution::MIN_WIDTH", "<i"),
        ("sgg::Resolution::MIN_HEIGHT", "<i"),
        ("sgg::ConfigOptions::NumFpsLimitPresets", "<Q"),
        ("sgg::ConfigOptions::NumGraphicsQualityPresets", "<Q"),
    ):
        s = name_to_sym.get(cname)
        if s:
            off = rva_to_off(secs, s["rva"])
            val = struct.unpack_from(fmt, buf, off)[0] if off >= 0 else None
            const_lines.append(f"  {cname:45s} RVA={hex(s['rva']):>10s} val={val}")

    # Read FpsLimitPresets pointer array (7 entries)
    fps_sym = name_to_sym.get("sgg::ConfigOptions::FpsLimitPresets")
    if fps_sym:
        off = rva_to_off(secs, fps_sym["rva"])
        vals = []
        for i in range(fps_sym["size"] // 8):
            ptr = struct.unpack_from("<Q", buf, off + i * 8)[0]
            soff = rva_to_off(secs, ptr - image_base)
            vals.append(read_cstr(buf, soff, 64) if soff >= 0 else hex(ptr))
        const_lines.append(f"  FpsLimitPresets: {vals}")

    gq_sym = name_to_sym.get("sgg::ConfigOptions::GraphicsQualityPresets")
    if gq_sym:
        off = rva_to_off(secs, gq_sym["rva"])
        vals = []
        for i in range(gq_sym["size"] // 8):
            ptr = struct.unpack_from("<Q", buf, off + i * 8)[0]
            soff = rva_to_off(secs, ptr - image_base)
            vals.append(read_cstr(buf, soff, 64) if soff >= 0 else hex(ptr))
        const_lines.append(f"  GraphicsQualityPresets: {vals}")

    # Search for WinMain, WndProc, MainLoop, Iconic, Minimized, Present, acquireNextImage, OEP
    extra_re = re.compile(
        r"(WinMain|mainCRTStartup|WndProc|WinProc|WindowProc|RunMainLoop|HandleMessage|"
        r"IsMinimized|IsIconic|acquireNextImage|queuePresent|waitQueueIdle|waitForFences|"
        r"SetGraphicsQualityPresetLow|ParseCommandLine|ParseConfigOptions|AddAltOption|"
        r"sgg::App::Update|sgg::App::Draw|sgg::App::UpdateAndDraw|sgg::IrisMainApp|"
        r"sgg::World::Update|sgg::ScriptManager::Update|sgg::PackageManager|"
        r"sgg::GameAssetManager::LoadPackage|sgg::Bink::|Granny)",
        re.I,
    )
    const_lines.append("\n## Matching Engine Symbols")
    for s in sorted(syms, key=lambda x: x["rva"]):
        if extra_re.search(s["name"]) and "dtor$" not in s["name"] and "eastl::" not in s["name"]:
            const_lines.append(f"  RVA={hex(s['rva']):>10s} sz={s['size']:<6d} {s['name']}")
    (out_dir / "10_constants_and_symbols.txt").write_text("\n".join(const_lines), encoding="utf-8")

    # 2. Disassemble critical functions with full string & symbol annotations!
    targets = [
        ("11_warp_renderer.txt", [
            "IsAdapterCompatible",
            "getAvailableAdapters",
            "initRenderer",
            "addSwapChain",
            "queuePresent",
            "acquireNextImage",
        ]),
        ("12_audio_fmod.txt", [
            "sgg::AudioManager::Initialize",
            "sgg::AudioManager::FModStartup",
            "sgg::AudioManager::LoadBank",
            "sgg::AudioManager::LoadVoiceBank",
            "sgg::AudioManager::Update",
        ]),
        ("13_loop_window_minimize.txt", [
            "WinMain",
            "WinProc",
            "WndProc",
            "InitWindow",
            "sgg::IrisMainApp::Update",
            "sgg::App::UpdateAndDraw",
            "sgg::App::Update",
            "sgg::App::Draw",
            "sgg::ForgeRenderer::CmdRecord_BeginFrame",
            "sgg::ForgeRenderer::CmdRecord_EndFrame",
        ]),
        ("14_cli_startapp_steam.txt", [
            "StartApp",
            "sgg::OptionSet::ParseConfigOptions",
            "sgg::OptionSet::Parse",
            "sgg::SteamWrapper::Initialize",
            "sgg::ConfigOptions::SetGraphicsQualityPresetLow",
            "sgg::Resolution::Resize",
        ]),
    ]

    for fname, sym_names in targets:
        out_lines = [f"# Annotated Disassembly: {fname}\n"]
        for sn in sym_names:
            # Find exact match or best prefix match
            matches = [s for s in syms if s["name"] == sn and s["size"] > 0]
            if not matches:
                matches = [s for s in syms if sn in s["name"] and s["size"] > 0 and "dtor$" not in s["name"]][:2]
            for s in matches:
                cap = min(s["size"], 0x2600 if sn == "StartApp" else 0xC00)
                out_lines.append(f"\n{'='*78}")
                out_lines.append(f"FUNC: {s['name']}  RVA={hex(s['rva'])}  size={s['size']} (disasm {cap} B)")
                out_lines.append(f"{'='*78}")
                raw_dis = disasm_range(image_base, s["rva"], cap)
                ann = annotate_disasm(raw_dis, buf, image_base, secs, rva_to_sym)
                out_lines.extend(ann)
        (out_dir / fname).write_text("\n".join(out_lines), encoding="utf-8")

    # 3. Extract ALL OptionSet::AddOption / AddAltOption calls inside StartApp!
    startapp_txt = (out_dir / "14_cli_startapp_steam.txt").read_text(encoding="utf-8")
    cli_hits = []
    for ln in startapp_txt.splitlines():
        if 'STR="' in ln or "OptionSet::" in ln or "ConfigOptions::" in ln or "SteamWrapper" in ln or "InitWindow" in ln:
            cli_hits.append(ln)
    (out_dir / "15_startapp_cli_digest.txt").write_text("\n".join(cli_hits), encoding="utf-8")

    # 4. Extract default values of key ConfigOptions from their dynamic initializers!
    init_lines = ["# Key ConfigOptions Dynamic Initializers (Defaults & Names)\n"]
    key_opt_re = re.compile(
        r"dynamic initializer for 'sgg::ConfigOptions::("
        r"DisableAudio|AllowPlaySpeech|LoadAllAudio|LoadAllVoice|MonoSound|AudioMemoryPool.*|"
        r"DisableBinks|DisableRenderThread|EnableVfx|DrawBloom|DrawBlur|DrawLights|DrawGround|"
        r"DrawColorGrading|DrawHealthFX|LightAndShadowEffect|MSAA|Max3DShadows|ShowUIAnimations|"
        r"UseLowResAssets|AutoDetectLowResAssets|UseHalfResolutionOverlays|VSync|FpsLimit|"
        r"GraphicsAdapter|GraphicsQualityPreset|Resolution|FullScreen|NoBorder|WindowX|WindowY|"
        r"RequireFocusToUpdate|FixedStep|MaxWorkerThreads|AllowSaveLoad|UseDevSaves|"
        r"EnableCloudSaves|PlayerOptInToCloudSaves|AskAboutCloudSaves|ShowLogFileError|"
        r"AllowSwapchainTearing|UseSwapchainBlit|LoadWithGraphicsQueue|LoadingSkipRenderFrames|"
        r"FastDeviceCreation|UseOcclusion|VfxFrameCap|PermanentVfxCap|SfxFrameCap|"
        r"SecondaryEffectsFrameCap|SkipCollisionCheck|BackgroundAudioThread|UseAnalytics|"
        r"CheckForCrashReports|DirectLoad.*)'$"
    )
    for s in sorted(syms, key=lambda x: x["name"]):
        if key_opt_re.search(s["name"]) and s["size"] > 0:
            raw_dis = disasm_range(image_base, s["rva"], s["size"])
            ann = annotate_disasm(raw_dis, buf, image_base, secs, rva_to_sym)
            init_lines.append(f"## {s['name']}  RVA={hex(s['rva'])} sz={s['size']}")
            init_lines.extend(ann)
            init_lines.append("")
    (out_dir / "16_config_defaults_disasm.txt").write_text("\n".join(init_lines), encoding="utf-8")

    # 5. Inspect .bind SteamStub entry point first 80 instructions + strings in .bind
    bind_sec = next((s for s in secs if s["name"] == ".bind"), None)
    if bind_sec:
        bind_lines = [
            f"# SteamStub .bind Section Forensics",
            f"VA={hex(bind_sec['va'])} VSize={bind_sec['vsize']} RawPtr={hex(bind_sec['raw_ptr'])} RawSize={bind_sec['raw_size']}",
        ]
        # EntryRVA from PE header
        pe_off = struct.unpack_from("<I", buf, 0x3C)[0]
        entry_rva = struct.unpack_from("<I", buf, pe_off + 24 + 16)[0]
        bind_lines.append(f"PE AddressOfEntryPoint = {hex(entry_rva)} (offset +{hex(entry_rva - bind_sec['va'])} inside .bind)")
        # Look for WinMainCRTStartup symbol in PDB for OEP comparison
        for s in syms:
            if "CRTStartup" in s["name"] or s["name"] == "WinMain":
                bind_lines.append(f"PDB OEP candidate: {s['name']} RVA={hex(s['rva'])}")
        # Check SteamStub header signature bytes around entry_rva
        eoff = rva_to_off(secs, entry_rva)
        if eoff >= 0:
            bind_lines.append(f"Bytes at EntryPoint: {buf[eoff:eoff+32].hex()}")
            # SteamStub v3.1 stores its 0xF0-byte XOR-encrypted header immediately before EntryPoint
            hdr_off = max(bind_sec["raw_ptr"], eoff - 0x100)
            bind_lines.append(f"Bytes -0x100..0 before EntryPoint (hex): {buf[hdr_off:eoff].hex()[:256]}")
        raw_dis = disasm_range(image_base, entry_rva, 0x120)
        bind_lines.append("\n## EntryPoint Disassembly (first 0x120 B)")
        bind_lines.extend(raw_dis[:90])
        (out_dir / "17_steamstub_bind.txt").write_text("\n".join(bind_lines), encoding="utf-8")

    print(f"Wrote forensic outputs to {out_dir}")
    for p in sorted(out_dir.iterdir()):
        print(f"  {p.name:36s} {p.stat().st_size:9d} B")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
