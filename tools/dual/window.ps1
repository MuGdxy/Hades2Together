# Test-only window helpers for the dual-instance probe: list a process's
# titled top-level windows, place a window, and capture its client area with
# PrintWindow(PW_RENDERFULLCONTENT), which also works for covered windows.
Add-Type -AssemblyName System.Drawing
if (-not ('H2TDualWindow' -as [type])) {
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Text;
using System.Runtime.InteropServices;
public static class H2TDualWindow {
    delegate bool Enumerate(IntPtr hwnd, IntPtr unused);
    [StructLayout(LayoutKind.Sequential)] struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] static extern bool EnumWindows(Enumerate callback, IntPtr unused);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hwnd, StringBuilder title, int length);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr hwnd, IntPtr dc, uint flags);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hwnd, int cmdShow);

    public static bool Hide(IntPtr hwnd) {
        return ShowWindow(hwnd, 0); // SW_HIDE
    }

    public static string[] List(uint pid) {
        var rows = new List<string>();
        EnumWindows(delegate(IntPtr hwnd, IntPtr unused) {
            uint owner;
            if (GetWindowThreadProcessId(hwnd, out owner) != 0 && owner == pid && IsWindowVisible(hwnd)) {
                var title = new StringBuilder(256);
                if (GetWindowText(hwnd, title, title.Capacity) > 0) rows.Add(hwnd.ToInt64() + "\t" + title);
            }
            return true;
        }, IntPtr.Zero);
        return rows.ToArray();
    }

    public static void Place(IntPtr hwnd, int x, int y) {
        SetWindowPos(hwnd, IntPtr.Zero, x, y, 0, 0, 0x0001 | 0x0004 | 0x0010); // NOSIZE | NOZORDER | NOACTIVATE
    }

    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] static extern bool SystemParametersInfo(uint action, uint param, out Rect rect, uint winIni);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr hwnd, ref Point point);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr hwnd, int index);
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool AdjustWindowRectExForDpi(ref Rect rect, int style, bool menu, int exStyle, uint dpi);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint flags);
    [StructLayout(LayoutKind.Sequential)] struct MonitorInfo { public int Size; public Rect Monitor, Work; public uint Flags; }
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr monitor, ref MonitorInfo info);
    static void PhysicalPixels() { SetThreadDpiAwarenessContext(new IntPtr(-4)); } // PER_MONITOR_AWARE_V2

    // Primary monitor work area in physical pixels: "x y width height".
    public static string WorkArea() {
        PhysicalPixels();
        Rect r;
        SystemParametersInfo(0x30, 0, out r, 0); // SPI_GETWORKAREA
        return r.Left + " " + r.Top + " " + (r.Right - r.Left) + " " + (r.Bottom - r.Top);
    }

    // Move and size a window so its outer frame fills (x, y, width, height).
    public static void Fit(IntPtr hwnd, int x, int y, int width, int height) {
        PhysicalPixels();
        SetWindowPos(hwnd, IntPtr.Zero, x, y, width, height, 0x0004 | 0x0010); // NOZORDER | NOACTIVATE
    }

    // "windowX windowY windowW windowH clientX clientY clientW clientH windowed dpi"
    // windowed: the window has a caption and does not cover its whole monitor.
    public static string Describe(IntPtr hwnd) {
        PhysicalPixels();
        Rect w, c;
        GetWindowRect(hwnd, out w);
        GetClientRect(hwnd, out c);
        var origin = new Point(0, 0);
        ClientToScreen(hwnd, ref origin);
        var info = new MonitorInfo(); info.Size = Marshal.SizeOf(typeof(MonitorInfo));
        GetMonitorInfo(MonitorFromWindow(hwnd, 2), ref info);
        bool caption = (GetWindowLong(hwnd, -16) & 0x00C00000) == 0x00C00000;
        bool covers = w.Left <= info.Monitor.Left && w.Top <= info.Monitor.Top && w.Right >= info.Monitor.Right && w.Bottom >= info.Monitor.Bottom;
        return string.Join(" ", new object[] { w.Left, w.Top, w.Right - w.Left, w.Bottom - w.Top,
            origin.X, origin.Y, c.Right, c.Bottom, caption && !covers, GetDpiForWindow(hwnd) });
    }

    [DllImport("user32.dll")] static extern int SetWindowLong(IntPtr hwnd, int index, int value);
    [DllImport("user32.dll")] static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint key, byte alpha, uint flags);
    [DllImport("user32.dll")] static extern bool GetLayeredWindowAttributes(IntPtr hwnd, out uint key, out byte alpha, out uint flags);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hwnd, StringBuilder name, int length);
    public const int Passthrough = 0x00000020 | 0x00080000 | 0x08000000; // WS_EX_TRANSPARENT | WS_EX_LAYERED | WS_EX_NOACTIVATE

    // Mouse passthrough: only the extended style bits change (no message, no
    // cursor move). A layered window is drawn with constant alpha 255.
    public static int SetPassthrough(IntPtr hwnd, bool on) {
        int ex = GetWindowLong(hwnd, -20); // GWL_EXSTYLE
        int next = on ? ex | Passthrough : ex & ~Passthrough;
        if (next != ex) SetWindowLong(hwnd, -20, next);
        if (on) SetLayeredWindowAttributes(hwnd, 0, 255, 2); // LWA_ALPHA
        return GetWindowLong(hwnd, -20);
    }

    // "exStyle alpha foreground hit": hit is where the system hit test at the client
    // centre lands (WindowFromPoint, no message to another thread's window): "self" or
    // "other:<root window class>". A locked session puts LockApp's CoreWindow over everything.
    public static string Mouse(IntPtr hwnd) {
        PhysicalPixels();
        int ex = GetWindowLong(hwnd, -20);
        uint key, flags; byte alpha;
        string a = GetLayeredWindowAttributes(hwnd, out key, out alpha, out flags) && (flags & 2) != 0 ? alpha.ToString() : "-";
        Rect c;
        GetClientRect(hwnd, out c);
        var centre = new Point(c.Right / 2, c.Bottom / 2);
        ClientToScreen(hwnd, ref centre);
        IntPtr hit = WindowFromPoint(centre);
        IntPtr root = hit == IntPtr.Zero ? IntPtr.Zero : GetAncestor(hit, 2); // GA_ROOT
        string what = "self";
        if (root != hwnd) {
            var name = new StringBuilder(128);
            GetClassName(root, name, name.Capacity);
            what = "other:" + (name.Length > 0 ? name.ToString().Replace(' ', '_') : "none");
        }
        return string.Join(" ", new object[] { ex, a, GetForegroundWindow() == hwnd, what });
    }

    // Saves a PNG of the client area and returns its mean luminance (0..255)
    // and the share of non-black pixels, so a black frame is visible in the result.
    public static string Capture(IntPtr hwnd, string path) {
        Rect rect;
        if (!GetClientRect(hwnd, out rect) || rect.Right <= 0 || rect.Bottom <= 0) return "error=no-client-area";
        using (var bitmap = new Bitmap(rect.Right, rect.Bottom, PixelFormat.Format32bppArgb)) {
            using (var graphics = Graphics.FromImage(bitmap)) {
                IntPtr dc = graphics.GetHdc();
                bool ok = PrintWindow(hwnd, dc, 3); // PW_CLIENTONLY | PW_RENDERFULLCONTENT
                graphics.ReleaseHdc(dc);
                if (!ok) return "error=PrintWindow";
            }
            bitmap.Save(path, ImageFormat.Png);
            double sum = 0; long lit = 0, count = 0;
            for (int y = 0; y < bitmap.Height; y += 4)
                for (int x = 0; x < bitmap.Width; x += 4) {
                    Color c = bitmap.GetPixel(x, y);
                    double l = 0.2126 * c.R + 0.7152 * c.G + 0.0722 * c.B;
                    sum += l; count++;
                    if (l > 16) lit++;
                }
            return string.Format(System.Globalization.CultureInfo.InvariantCulture,
                "size={0}x{1} meanLuma={2:F1} litShare={3:F3}", bitmap.Width, bitmap.Height, sum / count, (double)lit / count);
        }
    }
}
'@
}

function Get-DualWindows([int]$ProcessId) {
    foreach ($row in [H2TDualWindow]::List([uint32]$ProcessId)) {
        $handle, $title = $row -split "`t", 2
        [pscustomobject]@{ Handle = [long]$handle; Title = $title }
    }
}

# Tile `Count` windows over the primary work area: 2 side by side, up to 4 as
# 2x2. Each cell keeps 16:9 inside its share; returns outer frames in physical pixels.
function Get-DualLayout([int]$Count) {
    $x, $y, $w, $h = [H2TDualWindow]::WorkArea() -split ' ' | ForEach-Object { [int]$_ }
    $columns = if ($Count -le 1) { 1 } else { 2 }
    $rows = [Math]::Ceiling($Count / $columns)
    $cellW = [Math]::Floor($w / $columns)
    $cellH = [Math]::Floor($h / $rows)
    for ($i = 0; $i -lt $Count; $i++) {
        $width = $cellW; $height = [Math]::Floor($width * 9 / 16) + 40   # frame and caption allowance
        if ($height -gt $cellH) { $height = $cellH; $width = [Math]::Floor(($height - 40) * 16 / 9) }
        [pscustomobject]@{ X = $x + ($i % $columns) * $cellW; Y = $y + [Math]::Floor($i / $columns) * $cellH; Width = $width; Height = $height }
    }
}

function Get-DualWindowState([long]$Handle) {
    $f = [H2TDualWindow]::Describe([IntPtr]$Handle) -split ' '
    [ordered]@{ x = [int]$f[0]; y = [int]$f[1]; width = [int]$f[2]; height = [int]$f[3]
        clientX = [int]$f[4]; clientY = [int]$f[5]; clientWidth = [int]$f[6]; clientHeight = [int]$f[7]
        windowed = $f[8] -eq 'True'; dpi = [int]$f[9] }
}

# Mouse passthrough readback (docs/dual-instance.md "鼠标穿透").
function Get-DualMouseState([long]$Handle) {
    $exStyle, $alpha, $foreground, $hit = [H2TDualWindow]::Mouse([IntPtr]$Handle) -split ' '
    $ex = [int]$exStyle
    [ordered]@{ exStyle = ('0x{0:X8}' -f $ex); transparent = [bool]($ex -band 0x20); layered = [bool]($ex -band 0x80000)
        noActivate = [bool]($ex -band 0x08000000); alpha = $alpha; foreground = $foreground -eq 'True'; hitTest = $hit
        passthrough = (($ex -band [H2TDualWindow]::Passthrough) -eq [H2TDualWindow]::Passthrough) }
}

function Set-DualMousePassthrough([long]$Handle, [bool]$On) {
    $before = Get-DualMouseState $Handle
    [void][H2TDualWindow]::SetPassthrough([IntPtr]$Handle, $On)
    [ordered]@{ before = $before; after = (Get-DualMouseState $Handle) }
}
