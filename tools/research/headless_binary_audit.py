#!/usr/bin/env python3
"""Offline binary, PE, PDB, CLI switch, and Content/Package audit for Hades2.exe (D109).

Reads the installed Hades II binaries and Content tree strictly read-only.
Outputs a structured JSON artifact and prints a concise summary for
docs/research/headless-authority.md.
"""

from __future__ import annotations

import argparse
import ctypes
from ctypes import wintypes
import hashlib
import json
import math
import os
from pathlib import Path
import re
import struct
import sys
from typing import Any


DEFAULT_GAME_ROOT = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest().upper()


def shannon_entropy(data: bytes) -> float:
    if not data:
        return 0.0
    counts = [0] * 256
    for b in data:
        counts[b] += 1
    n = len(data)
    ent = 0.0
    for c in counts:
        if c:
            p = c / n
            ent -= p * math.log2(p)
    return round(ent, 3)


def read_cstr(buf: bytes, off: int, max_len: int = 512) -> str:
    if off < 0 or off >= len(buf):
        return ""
    end = buf.find(b"\x00", off, min(len(buf), off + max_len))
    if end == -1:
        end = min(len(buf), off + max_len)
    return buf[off:end].decode("ascii", errors="replace")


class PEImage:
    """Minimal read-only PE32+/PE32 parser (imports, delay-imports, exports, sections, debug, TLS)."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self.data = path.read_bytes()
        self.info: dict[str, Any] = {
            "path": str(path),
            "name": path.name,
            "size": len(self.data),
        }
        self.sections: list[dict[str, Any]] = []
        self._parse()

    def rva_to_off(self, rva: int) -> int:
        if rva == 0:
            return -1
        for s in self.sections:
            va = s["va"]
            span = max(s["vsize"], s["raw_size"])
            if va <= rva < va + span:
                off = s["raw_ptr"] + (rva - va)
                return off if off < len(self.data) else -1
        return -1

    def _parse(self) -> None:
        d = self.data
        if len(d) < 0x100 or d[:2] != b"MZ":
            self.info["error"] = "not MZ"
            return
        pe_off = struct.unpack_from("<I", d, 0x3C)[0]
        if d[pe_off : pe_off + 4] != b"PE\x00\x00":
            self.info["error"] = "not PE"
            return

        machine, num_sec, timestamp, _, _, opt_size, chars = struct.unpack_from(
            "<HHIIIHH", d, pe_off + 4
        )
        opt_off = pe_off + 24
        magic = struct.unpack_from("<H", d, opt_off)[0]
        is_pe64 = magic == 0x20B

        if is_pe64:
            entry_rva = struct.unpack_from("<I", d, opt_off + 16)[0]
            image_base = struct.unpack_from("<Q", d, opt_off + 24)[0]
            size_of_image = struct.unpack_from("<I", d, opt_off + 56)[0]
            subsystem, dll_chars = struct.unpack_from("<HH", d, opt_off + 68)
            num_rva = struct.unpack_from("<I", d, opt_off + 108)[0]
            dd_off = opt_off + 112
        else:
            entry_rva = struct.unpack_from("<I", d, opt_off + 16)[0]
            image_base = struct.unpack_from("<I", d, opt_off + 28)[0]
            size_of_image = struct.unpack_from("<I", d, opt_off + 56)[0]
            subsystem, dll_chars = struct.unpack_from("<HH", d, opt_off + 68)
            num_rva = struct.unpack_from("<I", d, opt_off + 92)[0]
            dd_off = opt_off + 96

        data_dirs = []
        for i in range(min(num_rva, 16)):
            rva, sz = struct.unpack_from("<II", d, dd_off + i * 8)
            data_dirs.append((rva, sz))

        sec_off = opt_off + opt_size
        for i in range(num_sec):
            raw_name, vsize, va, raw_size, raw_ptr, _, _, _, _, schars = struct.unpack_from(
                "<8sIIIIIIHHI", d, sec_off + i * 40
            )
            name = raw_name.split(b"\x00", 1)[0].decode("ascii", errors="replace")
            chunk = d[raw_ptr : raw_ptr + raw_size] if raw_size else b""
            self.sections.append(
                {
                    "name": name,
                    "va": va,
                    "vsize": vsize,
                    "raw_ptr": raw_ptr,
                    "raw_size": raw_size,
                    "characteristics": hex(schars),
                    "entropy": shannon_entropy(chunk),
                }
            )

        self.info.update(
            {
                "machine": hex(machine),
                "is_pe64": is_pe64,
                "timestamp": timestamp,
                "entry_rva": hex(entry_rva),
                "image_base": hex(image_base),
                "size_of_image": size_of_image,
                "subsystem": subsystem,
                "dll_characteristics": hex(dll_chars),
                "sections": self.sections,
                "imports": self._parse_imports(data_dirs[1] if len(data_dirs) > 1 else (0, 0), is_pe64),
                "delay_imports": self._parse_delay_imports(
                    data_dirs[13] if len(data_dirs) > 13 else (0, 0), is_pe64, image_base
                ),
                "exports": self._parse_exports(data_dirs[0] if len(data_dirs) > 0 else (0, 0)),
                "tls": self._parse_tls(data_dirs[9] if len(data_dirs) > 9 else (0, 0), is_pe64, image_base),
                "debug": self._parse_debug(data_dirs[6] if len(data_dirs) > 6 else (0, 0)),
                "security_dir_size": data_dirs[4][1] if len(data_dirs) > 4 else 0,
            }
        )

    def _parse_thunk_list(self, rva: int, is_pe64: bool) -> list[str]:
        off = self.rva_to_off(rva)
        if off < 0:
            return []
        out: list[str] = []
        step = 8 if is_pe64 else 4
        ord_flag = (1 << 63) if is_pe64 else (1 << 31)
        fmt = "<Q" if is_pe64 else "<I"
        while off + step <= len(self.data):
            val = struct.unpack_from(fmt, self.data, off)[0]
            off += step
            if val == 0:
                break
            if val & ord_flag:
                out.append(f"ORDINAL#{val & 0xFFFF}")
            else:
                name_off = self.rva_to_off(val & 0x7FFFFFFF)
                if name_off >= 0:
                    out.append(read_cstr(self.data, name_off + 2))
                else:
                    out.append(f"RVA#{hex(val)}")
        return out

    def _parse_imports(self, dd: tuple[int, int], is_pe64: bool) -> dict[str, list[str]]:
        rva, _ = dd
        off = self.rva_to_off(rva)
        if off < 0:
            return {}
        imports: dict[str, list[str]] = {}
        while off + 20 <= len(self.data):
            ilt_rva, _, _, name_rva, iat_rva = struct.unpack_from("<IIIII", self.data, off)
            off += 20
            if ilt_rva == 0 and name_rva == 0 and iat_rva == 0:
                break
            name_off = self.rva_to_off(name_rva)
            dll = read_cstr(self.data, name_off) if name_off >= 0 else f"RVA#{hex(name_rva)}"
            funcs = self._parse_thunk_list(ilt_rva or iat_rva, is_pe64)
            imports[dll] = funcs
        return imports

    def _parse_delay_imports(
        self, dd: tuple[int, int], is_pe64: bool, image_base: int
    ) -> dict[str, list[str]]:
        rva, _ = dd
        off = self.rva_to_off(rva)
        if off < 0:
            return {}
        imports: dict[str, list[str]] = {}
        while off + 32 <= len(self.data):
            attrs, name_v, _, _, int_v, _, _, _ = struct.unpack_from("<IIIIIIII", self.data, off)
            off += 32
            if name_v == 0 and int_v == 0:
                break
            # attrs bit 0 == 1 means RVA; 0 means VA (legacy)
            name_rva = name_v if (attrs & 1) else (name_v - image_base)
            int_rva = int_v if (attrs & 1) else (int_v - image_base)
            name_off = self.rva_to_off(name_rva)
            dll = read_cstr(self.data, name_off) if name_off >= 0 else f"RVA#{hex(name_rva)}"
            funcs = self._parse_thunk_list(int_rva, is_pe64)
            imports[dll] = funcs
        return imports

    def _parse_exports(self, dd: tuple[int, int]) -> list[str]:
        rva, _ = dd
        off = self.rva_to_off(rva)
        if off < 0 or off + 40 > len(self.data):
            return []
        _, _, _, _, _, _, _, num_names, _, names_rva, _ = struct.unpack_from(
            "<IIHHIIIIIII", self.data, off
        )
        names_off = self.rva_to_off(names_rva)
        if names_off < 0:
            return []
        out: list[str] = []
        for i in range(min(num_names, 20000)):
            nrva = struct.unpack_from("<I", self.data, names_off + i * 4)[0]
            noff = self.rva_to_off(nrva)
            if noff >= 0:
                out.append(read_cstr(self.data, noff))
        return out

    def _parse_tls(self, dd: tuple[int, int], is_pe64: bool, image_base: int) -> dict[str, Any]:
        rva, sz = dd
        if rva == 0:
            return {"present": False, "callbacks": []}
        off = self.rva_to_off(rva)
        if off < 0:
            return {"present": True, "callbacks": []}
        if is_pe64:
            _, _, _, cb_va, _, _ = struct.unpack_from("<QQQQII", self.data, off)
            step, fmt = 8, "<Q"
        else:
            _, _, _, cb_va, _, _ = struct.unpack_from("<IIIIII", self.data, off)
            step, fmt = 4, "<I"
        callbacks: list[str] = []
        if cb_va > image_base:
            cb_off = self.rva_to_off(cb_va - image_base)
            while cb_off >= 0 and cb_off + step <= len(self.data):
                fn_va = struct.unpack_from(fmt, self.data, cb_off)[0]
                cb_off += step
                if fn_va == 0:
                    break
                callbacks.append(hex(fn_va - image_base))
        return {"present": True, "size": sz, "callbacks": callbacks}

    def _parse_debug(self, dd: tuple[int, int]) -> list[dict[str, Any]]:
        rva, sz = dd
        if rva == 0 or sz == 0:
            return []
        off = self.rva_to_off(rva)
        if off < 0:
            return []
        entries = []
        for i in range(sz // 28):
            _, ts, _, _, dtype, dsz, _, dptr = struct.unpack_from("<IIHHIIII", self.data, off + i * 28)
            entry: dict[str, Any] = {"type": dtype, "size": dsz}
            if dtype == 2 and dptr > 0 and dptr + 24 < len(self.data):
                sig = self.data[dptr : dptr + 4]
                if sig == b"RSDS":
                    guid = self.data[dptr + 4 : dptr + 20].hex()
                    age = struct.unpack_from("<I", self.data, dptr + 20)[0]
                    pdb = read_cstr(self.data, dptr + 24)
                    entry.update({"sig": "RSDS", "guid": guid, "age": age, "pdb": pdb})
            entries.append(entry)
        return entries


def enumerate_pdb_symbols(exe_path: Path, sym_dir: Path) -> list[dict[str, Any]]:
    """Enumerate all symbols in Hades2.pdb using Ship/dbghelp.dll via ctypes."""
    dbghelp_path = sym_dir / "dbghelp.dll"
    dbghelp = ctypes.WinDLL(str(dbghelp_path) if dbghelp_path.exists() else "dbghelp.dll")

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

    SYM_ENUM_CB = ctypes.WINFUNCTYPE(
        wintypes.BOOL, ctypes.POINTER(SYMBOL_INFOW), wintypes.ULONG, ctypes.c_void_p
    )

    dbghelp.SymSetOptions.argtypes = [wintypes.DWORD]
    dbghelp.SymSetOptions.restype = wintypes.DWORD
    dbghelp.SymInitializeW.argtypes = [wintypes.HANDLE, wintypes.LPCWSTR, wintypes.BOOL]
    dbghelp.SymInitializeW.restype = wintypes.BOOL
    dbghelp.SymLoadModuleExW.argtypes = [
        wintypes.HANDLE,
        wintypes.HANDLE,
        wintypes.LPCWSTR,
        wintypes.LPCWSTR,
        ctypes.c_uint64,
        wintypes.DWORD,
        ctypes.c_void_p,
        wintypes.DWORD,
    ]
    dbghelp.SymLoadModuleExW.restype = ctypes.c_uint64
    dbghelp.SymEnumSymbolsW.argtypes = [
        wintypes.HANDLE,
        ctypes.c_uint64,
        wintypes.LPCWSTR,
        SYM_ENUM_CB,
        ctypes.c_void_p,
    ]
    dbghelp.SymEnumSymbolsW.restype = wintypes.BOOL
    dbghelp.SymCleanup.argtypes = [wintypes.HANDLE]
    dbghelp.SymCleanup.restype = wintypes.BOOL

    SYMOPT_UNDNAME = 0x00000002
    SYMOPT_DEFERRED_LOADS = 0x00000004
    dbghelp.SymSetOptions(SYMOPT_UNDNAME | SYMOPT_DEFERRED_LOADS)

    hproc = wintypes.HANDLE(0x1337)
    if not dbghelp.SymInitializeW(hproc, str(sym_dir), False):
        raise RuntimeError(f"SymInitializeW failed: {ctypes.get_last_error()}")

    base_addr = 0x140000000
    symbols: list[dict[str, Any]] = []
    try:
        mod_base = dbghelp.SymLoadModuleExW(
            hproc, None, str(exe_path), None, base_addr, 0, None, 0
        )
        if not mod_base:
            raise RuntimeError(f"SymLoadModuleExW failed: {ctypes.get_last_error()}")

        @SYM_ENUM_CB
        def cb(sym_ptr: Any, sym_size: int, _ctx: Any) -> bool:
            s = sym_ptr.contents
            rva = int(s.Address - s.ModBase) if s.Address >= s.ModBase else 0
            symbols.append(
                {
                    "name": s.Name,
                    "rva": rva,
                    "size": int(sym_size),
                    "tag": int(s.Tag),
                }
            )
            return True

        if not dbghelp.SymEnumSymbolsW(hproc, mod_base, "*", cb, None):
            raise RuntimeError(f"SymEnumSymbolsW failed: {ctypes.get_last_error()}")
    finally:
        dbghelp.SymCleanup(hproc)

    return symbols


def extract_ascii_strings(data: bytes, min_len: int = 4) -> list[tuple[int, str]]:
    pat = re.compile(rb"[\x20-\x7e]{%d,}" % min_len)
    return [(m.start(), m.group().decode("ascii")) for m in pat.finditer(data)]


def extract_utf16_strings(data: bytes, min_len: int = 4) -> list[tuple[int, str]]:
    pat = re.compile(rb"(?:[\x20-\x7e]\x00){%d,}" % min_len)
    return [(m.start(), m.group().decode("utf-16le")) for m in pat.finditer(data)]


def inspect_content_tree(game_root: Path) -> dict[str, Any]:
    """Summarize disk footprint across Content/*, Ship, and Release."""
    result: dict[str, Any] = {"top_dirs": {}, "content_subdirs": {}, "packages_detail": {}, "audio_detail": {}}

    for top in ("Content", "Ship", "Release"):
        p = game_root / top
        if not p.exists():
            continue
        files = [f for f in p.rglob("*") if f.is_file()]
        result["top_dirs"][top] = {
            "files": len(files),
            "bytes": sum(f.stat().st_size for f in files),
        }

    content = game_root / "Content"
    for sub in sorted(content.iterdir()):
        if not sub.is_dir():
            continue
        files = [f for f in sub.rglob("*") if f.is_file()]
        by_ext: dict[str, dict[str, int]] = {}
        for f in files:
            ext = f.suffix.lower() or "(noext)"
            rec = by_ext.setdefault(ext, {"files": 0, "bytes": 0})
            rec["files"] += 1
            rec["bytes"] += f.stat().st_size
        result["content_subdirs"][sub.name] = {
            "files": len(files),
            "bytes": sum(f.stat().st_size for f in files),
            "by_ext": by_ext,
        }

    # Package detail: classify by extension & list top 30 largest packages + magic headers
    pkg_dir = content / "Packages"
    if pkg_dir.exists():
        pkgs = sorted(
            [f for f in pkg_dir.rglob("*") if f.is_file()],
            key=lambda x: x.stat().st_size,
            reverse=True,
        )
        sample_headers = {}
        for ext_check in (".pkg", ".pkg_manifest", ".pkg_manifest_atlas"):
            match = next((f for f in pkgs if f.suffix.lower() == ext_check), None)
            if match:
                with match.open("rb") as fh:
                    head = fh.read(32)
                sample_headers[ext_check] = {
                    "sample_file": match.name,
                    "size": match.stat().st_size,
                    "magic_hex": head[:16].hex(),
                    "magic_ascii": "".join(chr(b) if 32 <= b < 127 else "." for b in head[:32]),
                }
        result["packages_detail"] = {
            "total_files": len(pkgs),
            "total_bytes": sum(f.stat().st_size for f in pkgs),
            "top_30": [
                {"name": str(f.relative_to(pkg_dir)), "bytes": f.stat().st_size}
                for f in pkgs[:30]
            ],
            "sample_headers": sample_headers,
        }

    # Audio detail: classify voice vs sfx vs music banks
    audio_dir = content / "Audio"
    if audio_dir.exists():
        afiles = [f for f in audio_dir.rglob("*") if f.is_file()]
        groups: dict[str, dict[str, int]] = {}
        for f in afiles:
            rel = f.relative_to(audio_dir)
            key = str(rel.parent) if str(rel.parent) != "." else "(root)"
            rec = groups.setdefault(key, {"files": 0, "bytes": 0})
            rec["files"] += 1
            rec["bytes"] += f.stat().st_size
        top_audio = sorted(afiles, key=lambda x: x.stat().st_size, reverse=True)[:20]
        result["audio_detail"] = {
            "by_folder": groups,
            "top_20": [{"name": str(f.relative_to(audio_dir)), "bytes": f.stat().st_size} for f in top_audio],
        }

    # Release dir contents (what is in Release/?)
    rel_dir = game_root / "Release"
    if rel_dir.exists():
        result["release_files"] = [
            {"name": f.name, "bytes": f.stat().st_size}
            for f in sorted(rel_dir.iterdir())
            if f.is_file()
        ]

    return result


def categorize_symbols(symbols: list[dict[str, Any]]) -> dict[str, Any]:
    """Filter PDB symbols into D109-relevant buckets."""
    buckets: dict[str, list[dict[str, Any]]] = {
        "config_options": [],
        "cli_and_app_boot": [],
        "renderer_and_graphics": [],
        "window_and_focus": [],
        "audio_and_fmod": [],
        "steam_and_platform": [],
        "packages_and_assets": [],
        "loop_clock_animation": [],
        "camera_and_screen": [],
        "imgui_and_debug": [],
    }

    re_cli = re.compile(
        r"(StartApp|InitApp|ParseCommand|CommandLine|OptionSet|AddOption|ConfigOption|"
        r"sgg::App::|Program\.cpp|CheckLogFile|alternatelog)",
        re.I,
    )
    re_rend = re.compile(
        r"(initRenderer|exitRenderer|addSwapChain|acquireNextImage|queueSubmit|queuePresent|"
        r"d3d12|vulkan|vk_|WARP|DXGI|DirectX|Renderer|RenderManager|RenderPass|Shader|"
        r"SwapChain|Graphics|CreateDevice|Adapter|Pipeline|Texture|DrawFrame|Present)",
        re.I,
    )
    re_win = re.compile(
        r"(InitWindow|UpdateWindow|WindowProc|WndProc|Minimize|Minimized|Iconic|Focus|"
        r"RequireFocus|SDL_|GamePad|InputHandler|Mutex|AlreadyRunning|PlatformWindow|"
        r"SetWindow|ShowWindow|PumpEvents|HandleEvents)",
        re.I,
    )
    re_aud = re.compile(
        r"(AudioManager|SoundManager|FMOD|NoSound|Mute|VoiceBank|LoadBank|PlaySound|"
        r"AudioMemory|StudioSystem|setOutput|AudioSystem|SoundEngine)",
        re.I,
    )
    re_steam = re.compile(
        r"(Steam|Epic|EOS|GOG|DRM|PlatformManager|CloudSave|SaveGame|KnownFolder|"
        r"Entitlement|Auth|Lobby|Networking|Achievement|RichPresence|Discord)",
        re.I,
    )
    re_pkg = re.compile(
        r"(PackageManager|LoadPackage|UnloadPackage|Bink|Movie|VideoPlayer|Granny|"
        r"FontManager|LoadMap|MapManager|ResourceDir|FileSystem|fsSetPath|fsGetResource)",
        re.I,
    )
    re_loop = re.compile(
        r"(MainLoop|GameLoop|RunLoop|App::Update|App::Draw|World::Update|UpdateGame|"
        r"FixedUpdate|DeltaTime|FrameTime|TimeStep|WaitForGpu|VSync|FrameRate|MaxFps|"
        r"NotifyOnAnimation|ScriptManager::Update|LuaManager|Coroutine)",
        re.I,
    )
    re_cam = re.compile(
        r"(GetScreenCenter|ScreenToWorld|WorldToScreen|Camera::|Viewport|Resolution|"
        r"DisplayWidth|DisplayHeight|AspectRatio)",
        re.I,
    )

    for s in symbols:
        name = s["name"]
        if "ConfigOptions::" in name:
            buckets["config_options"].append(s)
        if re_cli.search(name):
            buckets["cli_and_app_boot"].append(s)
        if re_rend.search(name):
            buckets["renderer_and_graphics"].append(s)
        if re_win.search(name):
            buckets["window_and_focus"].append(s)
        if re_aud.search(name):
            buckets["audio_and_fmod"].append(s)
        if re_steam.search(name):
            buckets["steam_and_platform"].append(s)
        if re_pkg.search(name):
            buckets["packages_and_assets"].append(s)
        if re_loop.search(name):
            buckets["loop_clock_animation"].append(s)
        if re_cam.search(name):
            buckets["camera_and_screen"].append(s)
        if "ImGui" in name or "imgui" in name:
            buckets["imgui_and_debug"].append(s)

    return {
        "total_symbols": len(symbols),
        "counts": {k: len(v) for k, v in buckets.items()},
        "buckets": buckets,
    }


def extract_cli_and_key_strings(exe_bytes: bytes, steam_dll_bytes: bytes) -> dict[str, Any]:
    """Extract CLI switches, DLL load strings, renderer/audio/DRM strings."""
    ascii_strs = extract_ascii_strings(exe_bytes, min_len=4)
    utf16_strs = extract_utf16_strings(exe_bytes, min_len=4)

    # Known Hades II CLI switches use /Name or -Name or OptionSet registrations
    slash_flags = sorted(
        {
            s
            for _, s in ascii_strs
            if re.match(r"^/[A-Za-z][A-Za-z0-9_=-]{2,60}$", s)
            and not s.startswith(("/Content", "/Win", "/Audio", "/Fonts", "/Scripts", "/Maps"))
        }
    )
    dash_flags = sorted(
        {
            s
            for _, s in ascii_strs
            if re.match(r"^--?[A-Za-z][A-Za-z0-9_=-]{2,60}$", s)
        }
    )

    dll_refs = sorted(
        {
            s
            for _, s in ascii_strs + utf16_strs
            if re.search(r"\.dll$", s, re.I) and len(s) <= 80
        }
    )

    # Targeted keyword hits in Hades2.exe strings
    kw_patterns = {
        "graphics_api": re.compile(
            r"(vulkan|d3d12|d3d11|dxgi|warp|directx|direct3d|software\s*render|headless|"
            r"null\s*render|llvmpipe|lavapipe|microsoft basic render|UseVulkan|UseDirectX|"
            r"RenderAPI|GraphicsAPI|Adapter|GPU|SwapChain|NoRender|DisableRender)",
            re.I,
        ),
        "audio_fmod": re.compile(
            r"(fmod|nosound|noaudio|disableaudio|mute|audio\s*output|xaudio|wasapi|"
            r"FMOD_OUTPUTTYPE|SoundDevice|AudioDriver|NoVoice|NoMusic|AudioMemoryPool)",
            re.I,
        ),
        "steam_drm": re.compile(
            r"(steam://|SteamAPI|SteamAppId|RestartApp|NoSteam|DisableSteam|Offline|"
            r"Epic|EOS_|GOG|Galaxy|DRM|License|Dedicated|ServerMode|Headless)",
            re.I,
        ),
        "window_display": re.compile(
            r"(Windowed|Fullscreen|Borderless|DisplayWidth|DisplayHeight|WindowX|WindowY|"
            r"RequireFocus|AllowControlHotSwap|Minimize|VSync|MaxFps|TargetFps|FrameCap|"
            r"Resolution|DirectLoad|alternatelog|LogFile|ShowLogFile|Saved Games)",
            re.I,
        ),
    }

    keyword_hits: dict[str, list[str]] = {}
    for k, pat in kw_patterns.items():
        hits = sorted({s for _, s in ascii_strs + utf16_strs if pat.search(s) and len(s) <= 220})
        keyword_hits[k] = hits

    # Steam DLL specific strings
    steam_ascii = extract_ascii_strings(steam_dll_bytes, min_len=4)
    steam_utf16 = extract_utf16_strings(steam_dll_bytes, min_len=4)
    steam_re = re.compile(
        r"(steam://|RestartApp|SteamAppId|steam_appid|ExitProcess|ShellExecute|"
        r"GameServer|NetworkingSockets|Matchmaking|Lobby|Relay|SDR|IPC|steamclient)",
        re.I,
    )
    steam_hits = sorted(
        {s for _, s in steam_ascii + steam_utf16 if steam_re.search(s) and len(s) <= 220}
    )

    return {
        "slash_flags": slash_flags,
        "dash_flags": dash_flags,
        "dll_refs": dll_refs,
        "keyword_hits": keyword_hits,
        "steam_dll_hits": steam_hits,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="D109 Hades2.exe static binary, PDB, and package audit")
    ap.add_argument("--game-root", type=Path, default=DEFAULT_GAME_ROOT)
    ap.add_argument("--out", type=Path, required=True, help="Path to write full JSON report")
    args = ap.parse_args()

    game_root: Path = args.game_root
    ship_dir = game_root / "Ship"
    exe_path = ship_dir / "Hades2.exe"
    pdb_path = ship_dir / "Hades2.pdb"

    if not exe_path.exists():
        print(f"ERROR: {exe_path} not found", file=sys.stderr)
        return 1

    print(f"[1/5] Parsing PE headers for Ship/Hades2.exe and Ship/*.dll ...")
    exe_pe = PEImage(exe_path)
    exe_pe.info["sha256"] = sha256_file(exe_path)
    if pdb_path.exists():
        pdb_meta = {"path": str(pdb_path), "size": pdb_path.stat().st_size, "sha256": sha256_file(pdb_path)}
    else:
        pdb_meta = {"present": False}

    dll_reports = {}
    for dll in sorted(ship_dir.glob("*.dll")):
        pe = PEImage(dll)
        pe.info["sha256"] = sha256_file(dll)
        # Keep export count + filtered exports for huge DLLs
        exps = pe.info.get("exports", [])
        pe.info["export_count"] = len(exps)
        if len(exps) > 300:
            pe.info["exports_sample"] = exps[:100]
            pe.info["exports_filtered"] = [
                e
                for e in exps
                if re.search(
                    r"(Output|NoSound|Init|Window|Render|Vulkan|D3D|Steam|Lobby|Socket|Relay|"
                    r"GameServer|Restart|Create|Present|Device|Audio|Bank)",
                    e,
                    re.I,
                )
            ][:300]
            del pe.info["exports"]
        dll_reports[dll.name] = pe.info

    print(f"[2/5] Enumerating PDB symbols via dbghelp.dll ...")
    symbols = enumerate_pdb_symbols(exe_path, ship_dir)
    sym_summary = categorize_symbols(symbols)
    print(f"      Total PDB symbols: {sym_summary['total_symbols']}")
    for k, v in sym_summary["counts"].items():
        print(f"      - {k}: {v}")

    print(f"[3/5] Extracting strings and CLI switches ...")
    steam_dll = ship_dir / "steam_api64.dll"
    strings_info = extract_cli_and_key_strings(
        exe_pe.data, steam_dll.read_bytes() if steam_dll.exists() else b""
    )

    print(f"[4/5] Scanning Content/Packages/Audio/Movies/Maps disk footprint ...")
    content_info = inspect_content_tree(game_root)

    # Also inspect Release/Hades2.exe if present!
    release_exe = game_root / "Release" / "Hades2.exe"
    release_pe_summary = None
    if release_exe.exists():
        rpe = PEImage(release_exe)
        release_pe_summary = {
            "size": rpe.info["size"],
            "sha256": sha256_file(release_exe),
            "imports_dlls": sorted(rpe.info.get("imports", {}).keys()),
            "delay_imports_dlls": sorted(rpe.info.get("delay_imports", {}).keys()),
            "sections": rpe.info.get("sections", []),
        }

    report = {
        "game_root": str(game_root),
        "hades2_exe": exe_pe.info,
        "hades2_pdb": pdb_meta,
        "ship_dlls": dll_reports,
        "pdb_symbols": sym_summary,
        "strings": strings_info,
        "content": content_info,
        "release_exe": release_pe_summary,
    }

    print(f"[5/5] Writing JSON report to {args.out} ...")
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")

    # Print executive console digest
    print("\n=== Hades2.exe Direct Imports ===")
    for dll, funcs in sorted(exe_pe.info["imports"].items()):
        print(f"  {dll}: {len(funcs)} functions")
    print("\n=== Hades2.exe Delay-Load Imports ===")
    for dll, funcs in sorted(exe_pe.info["delay_imports"].items()):
        print(f"  {dll}: {len(funcs)} functions -> {funcs[:12]}")
    print("\n=== Hades2.exe Sections ===")
    for sec in exe_pe.info["sections"]:
        print(
            f"  {sec['name']:10s} VA={hex(sec['va']):>10s} VSize={sec['vsize']:>10d} "
            f"Raw={sec['raw_size']:>10d} Ent={sec['entropy']}"
        )
    print(f"\n=== ConfigOptions count: {sym_summary['counts']['config_options']} ===")
    print(f"=== Slash flags found: {len(strings_info['slash_flags'])} ===")
    print(f"=== DLL string refs: {strings_info['dll_refs']} ===")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
