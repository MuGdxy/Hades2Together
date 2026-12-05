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
from typing import Any, Mapping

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


def _read_pid_file(path: Path) -> int | None:
    if not path.is_file():
        return None
    try:
        pid_text = path.read_text(encoding="utf-8", errors="ignore").strip()
        if not pid_text:
            return None
        pid = int(pid_text.split()[0])
        return pid if pid > 0 else None
    except (ValueError, OSError):
        return None


def _find_window_for_pid(pid: int) -> tuple[int, str] | None:
    for hwnd, title in _list_windows_for_pid(pid):
        if "Hades II" in title and "server" not in title.lower():
            return hwnd, title
    return None


def find_guest_window(
    package_root: Path | None,
    seat: int,
    *,
    own_pid: int | None = None,
    bridge_dir: Path | None = None,
    env: Mapping[str, str] | None = None,
) -> tuple[int | None, str | None]:
    """Locate ONLY the game window belonging to this AI guest seat.

    Priority:
      1. Explicit `own_pid`
      2. `H2T_OWN_GAME_PID` environment variable
      3. `<bridge_dir>/ai-guest.pid`
      4. `<package_root>/guest<seat>.pid`
      5. Fallback by unique trio window title suffix (`-guest<seat>]`)
    """
    if os.name != "nt":
        return None, None
    env_map = os.environ if env is None else env
    pid_candidates: list[int] = []

    if own_pid is not None:
        try:
            pid_val = int(own_pid)
            if pid_val > 0:
                pid_candidates.append(pid_val)
        except (TypeError, ValueError):
            pass

    raw_env_pid = str(env_map.get("H2T_OWN_GAME_PID") or "").strip()
    if raw_env_pid:
        try:
            pid_val = int(raw_env_pid.split()[0])
            if pid_val > 0 and pid_val not in pid_candidates:
                pid_candidates.append(pid_val)
        except ValueError:
            pass

    if bridge_dir is not None:
        bpid = _read_pid_file(Path(bridge_dir) / "ai-guest.pid")
        if bpid is not None and bpid not in pid_candidates:
            pid_candidates.append(bpid)

    guest_name = f"guest{seat}"
    if package_root is not None:
        gpid = _read_pid_file(Path(package_root) / f"{guest_name}.pid")
        if gpid is not None and gpid not in pid_candidates:
            pid_candidates.append(gpid)

    for pid in pid_candidates:
        hit = _find_window_for_pid(pid)
        if hit is not None:
            return hit[0], hit[1]

    if package_root is not None or (not pid_candidates and seat > 0):
        hit = _find_window_by_title_suffix(f"-{guest_name}]")
        if hit:
            return hit[0], hit[1]
    return None, None


def stitch_side_by_side_rgb(
    left_rgb: bytes,
    right_rgb: bytes,
    width: int,
    height: int,
    divider_px: int = 4,
    divider_color: tuple[int, int, int] = (245, 200, 48),
) -> tuple[int, int, bytes]:
    """Stitch two equal-sized top-down 24-bit RGB frames [t-prev | now] horizontally."""
    row_bytes = width * 3
    expected = row_bytes * height
    if len(left_rgb) != expected or len(right_rgb) != expected:
        raise ValueError(f"expected {expected} RGB bytes per frame, got {len(left_rgb)} and {len(right_rgb)}")
    div = bytes(divider_color) * max(0, int(divider_px))
    out_w = width * 2 + max(0, int(divider_px))
    out = bytearray(out_w * height * 3)
    out_stride = out_w * 3
    for y in range(height):
        src0 = y * row_bytes
        src1 = src0 + row_bytes
        dst0 = y * out_stride
        out[dst0 : dst0 + row_bytes] = left_rgb[src0:src1]
        mid = dst0 + row_bytes
        if div:
            out[mid : mid + len(div)] = div
        r0 = mid + len(div)
        out[r0 : r0 + row_bytes] = right_rgb[src0:src1]
    return out_w, height, bytes(out)


def write_comparison_png(
    left_rgb: bytes,
    right_rgb: bytes,
    width: int,
    height: int,
    out_path: Path,
    divider_px: int = 4,
) -> dict[str, Any]:
    """Encode a side-by-side [t-prev | now] comparison PNG for Fast Brain visual anomaly checks."""
    out_w, out_h, stitched = stitch_side_by_side_rgb(left_rgb, right_rgb, width, height, divider_px=divider_px)
    png_bytes = encode_png_rgb(out_w, out_h, stitched)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(png_bytes)
    return {
        "ok": True,
        "path": str(out_path.resolve()),
        "width": out_w,
        "height": out_h,
        "frameWidth": width,
        "frameHeight": height,
        "bytes": len(png_bytes),
    }


def capture_window_rgb(hwnd: int, max_width: int = 640) -> dict[str, Any]:
    """Capture a window's client area to raw top-down 24-bit RGB bytes with luminance metrics."""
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

    return {
        "ok": True,
        "rgb": bytes(rgb),
        "width": dst_w,
        "height": dst_h,
        "sourceWidth": src_w,
        "sourceHeight": src_h,
        "meanLuma": round(luma_sum / max(1, sample_count), 1),
        "litShare": round(lit_count / max(1, sample_count), 3),
    }


def capture_window_png(hwnd: int, out_path: Path, max_width: int = 640) -> dict[str, Any]:
    """Capture a window's client area to a compact PNG and report luminance metrics."""
    cap = capture_window_rgb(hwnd, max_width=max_width)
    if not cap.get("ok"):
        return cap
    png_bytes = encode_png_rgb(int(cap["width"]), int(cap["height"]), cap["rgb"])
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(png_bytes)

    return {
        "ok": True,
        "path": str(out_path.resolve()),
        "width": cap["width"],
        "height": cap["height"],
        "sourceWidth": cap["sourceWidth"],
        "sourceHeight": cap["sourceHeight"],
        "bytes": len(png_bytes),
        "meanLuma": cap["meanLuma"],
        "litShare": cap["litShare"],
    }
