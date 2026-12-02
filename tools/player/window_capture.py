"""Pure-player guest window screenshot capture (Windows Win32, zero external deps).

Captures ONLY the target guest seat's own client area via PrintWindow
(PW_CLIENTONLY | PW_RENDERFULLCONTENT), downscales to a compact size for fast
multimodal LLM consumption, and encodes a valid PNG using stdlib zlib/struct.
Never captures the authority server window or another seat's window.
"""

from __future__ import annotations

import ctypes
import ctypes.wintypes as wt
import os
import struct
import zlib
from pathlib import Path
from typing import Any

PW_CLIENTONLY = 0x00000001
PW_RENDERFULLCONTENT = 0x00000002
BI_RGB = 0
DIB_RGB_COLORS = 0
SRCCOPY = 0x00CC0020
HALFTONE = 4


class _RECT(ctypes.Structure):
    _fields_ = [("left", wt.LONG), ("top", wt.LONG), ("right", wt.LONG), ("bottom", wt.LONG)]


class _BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [
        ("biSize", wt.DWORD),
        ("biWidth", wt.LONG),
        ("biHeight", wt.LONG),
        ("biPlanes", wt.WORD),
        ("biBitCount", wt.WORD),
        ("biCompression", wt.DWORD),
        ("biSizeImage", wt.DWORD),
        ("biXPelsPerMeter", wt.LONG),
        ("biYPelsPerMeter", wt.LONG),
        ("biClrUsed", wt.DWORD),
        ("biClrImportant", wt.DWORD),
    ]


class _BITMAPINFO(ctypes.Structure):
    _fields_ = [("bmiHeader", _BITMAPINFOHEADER), ("bmiColors", wt.DWORD * 3)]


def encode_png_rgb(width: int, height: int, rgb_bytes: bytes) -> bytes:
    """Encode raw top-down 24-bit RGB bytes into a compact PNG file."""
    stride = width * 3
    if len(rgb_bytes) != stride * height:
        raise ValueError(f"expected {stride * height} RGB bytes, got {len(rgb_bytes)}")
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter type 0 (None)
        start = y * stride
        raw.extend(rgb_bytes[start : start + stride])

    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(raw), level=6)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def _list_windows_for_pid(pid: int) -> list[tuple[int, str]]:
    user32 = ctypes.windll.user32
    found: list[tuple[int, str]] = []
    WNDENUMPROC = ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)

    def cb(hwnd: int, _lparam: int) -> bool:
        owner = wt.DWORD(0)
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        if owner.value == pid and user32.IsWindowVisible(hwnd):
            buf = ctypes.create_unicode_buffer(256)
            if user32.GetWindowTextW(hwnd, buf, 256) > 0:
                found.append((int(hwnd), buf.value))
        return True

    user32.EnumWindows(WNDENUMPROC(cb), 0)
    return found


def _find_window_by_title_suffix(suffix: str) -> tuple[int, str] | None:
    user32 = ctypes.windll.user32
    match: list[tuple[int, str]] = []
    WNDENUMPROC = ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)

    def cb(hwnd: int, _lparam: int) -> bool:
        if user32.IsWindowVisible(hwnd):
            buf = ctypes.create_unicode_buffer(256)
            if user32.GetWindowTextW(hwnd, buf, 256) > 0:
                title = buf.value
                if title.startswith("Hades II") and suffix in title:
                    match.append((int(hwnd), title))
                    return False
        return True

    user32.EnumWindows(WNDENUMPROC(cb), 0)
    return match[0] if match else None


def find_guest_window(package_root: Path | None, seat: int) -> tuple[int | None, str | None]:
    """Locate ONLY the game window belonging to guest<seat>."""
    if os.name != "nt":
        return None, None
    guest_name = f"guest{seat}"
    if package_root is not None:
        pid_file = package_root / f"{guest_name}.pid"
        if pid_file.exists():
            try:
                pid_text = pid_file.read_text(encoding="utf-8", errors="ignore").strip()
                pid = int(pid_text.split()[0])
                for hwnd, title in _list_windows_for_pid(pid):
                    if "Hades II" in title and "server" not in title.lower():
                        return hwnd, title
            except (ValueError, OSError):
                pass
    # Fallback by unique trio window title: "Hades II [<set>-guest<seat>]"
    hit = _find_window_by_title_suffix(f"-{guest_name}]")
    if hit:
        return hit[0], hit[1]
    return None, None


def capture_window_png(hwnd: int, out_path: Path, max_width: int = 640) -> dict[str, Any]:
    """Capture a window's client area to a compact PNG and report luminance metrics."""
    if os.name != "nt":
        return {"ok": False, "error": "windows_only"}
    user32 = ctypes.windll.user32
    gdi32 = ctypes.windll.gdi32

    rect = _RECT()
    if not user32.GetClientRect(hwnd, ctypes.byref(rect)) or rect.right <= 0 or rect.bottom <= 0:
        return {"ok": False, "error": "no_client_area"}

    src_w, src_h = int(rect.right), int(rect.bottom)
    if max_width > 0 and src_w > max_width:
        dst_w = max_width
        dst_h = max(1, int(round(src_h * (max_width / src_w))))
    else:
        dst_w, dst_h = src_w, src_h

    screen_dc = user32.GetDC(0)
    src_dc = gdi32.CreateCompatibleDC(screen_dc)
    src_bmp = gdi32.CreateCompatibleBitmap(screen_dc, src_w, src_h)
    dst_dc = gdi32.CreateCompatibleDC(screen_dc)

    bmi = _BITMAPINFO()
    bmi.bmiHeader.biSize = ctypes.sizeof(_BITMAPINFOHEADER)
    bmi.bmiHeader.biWidth = dst_w
    bmi.bmiHeader.biHeight = -dst_h  # top-down
    bmi.bmiHeader.biPlanes = 1
    bmi.bmiHeader.biBitCount = 32
    bmi.bmiHeader.biCompression = BI_RGB

    bits_ptr = ctypes.c_void_p()
    dst_bmp = gdi32.CreateDIBSection(dst_dc, ctypes.byref(bmi), DIB_RGB_COLORS, ctypes.byref(bits_ptr), None, 0)

    old_src = gdi32.SelectObject(src_dc, src_bmp)
    old_dst = gdi32.SelectObject(dst_dc, dst_bmp)
    try:
        ok = bool(user32.PrintWindow(hwnd, src_dc, PW_CLIENTONLY | PW_RENDERFULLCONTENT))
        if not ok:
            return {"ok": False, "error": "PrintWindow_failed"}
        gdi32.SetStretchBltMode(dst_dc, HALFTONE)
        gdi32.SetBrushOrgEx(dst_dc, 0, 0, None)
        gdi32.StretchBlt(dst_dc, 0, 0, dst_w, dst_h, src_dc, 0, 0, src_w, src_h, SRCCOPY)

        buf_size = dst_w * dst_h * 4
        bgra = ctypes.string_at(bits_ptr.value, buf_size)
    finally:
        gdi32.SelectObject(src_dc, old_src)
        gdi32.SelectObject(dst_dc, old_dst)
        gdi32.DeleteObject(src_bmp)
        gdi32.DeleteObject(dst_bmp)
        gdi32.DeleteDC(src_dc)
        gdi32.DeleteDC(dst_dc)
        user32.ReleaseDC(0, screen_dc)

    # Convert BGRA -> RGB and sample luminance on every 4th pixel
    rgb = bytearray(dst_w * dst_h * 3)
    luma_sum = 0.0
    lit_count = 0
    sample_count = 0
    idx3 = 0
    for i in range(0, len(bgra), 4):
        b = bgra[i]
        g = bgra[i + 1]
        r = bgra[i + 2]
        rgb[idx3] = r
        rgb[idx3 + 1] = g
        rgb[idx3 + 2] = b
        idx3 += 3
        if ((i >> 2) & 15) == 0:
            luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            luma_sum += luma
            sample_count += 1
            if luma > 16.0:
                lit_count += 1

    png_bytes = encode_png_rgb(dst_w, dst_h, bytes(rgb))
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(png_bytes)

    return {
        "ok": True,
        "path": str(out_path.resolve()),
        "width": dst_w,
        "height": dst_h,
        "sourceWidth": src_w,
        "sourceHeight": src_h,
        "bytes": len(png_bytes),
        "meanLuma": round(luma_sum / max(1, sample_count), 1),
        "litShare": round(lit_count / max(1, sample_count), 3),
    }
