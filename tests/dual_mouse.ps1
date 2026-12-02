# tools/dual mouse passthrough (window.ps1): style bits, constant alpha and the
# system hit test on a throwaway top-level window. The window is shown without
# activation for about a second in the middle of the primary work area (the
# top-left corner can hold an invisible immersive CoreWindow); no input is sent.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../tools/dual/window.ps1"
Add-Type -AssemblyName System.Windows.Forms
if (-not ('H2TDualMouseProbe' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System.Windows.Forms;
public class H2TDualMouseProbe : Form {
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { var p = base.CreateParams; p.ExStyle |= 0x00000080; return p; } // WS_EX_TOOLWINDOW: no taskbar button
    }
}
'@
}
function Assert-True($Condition, [string]$Label) { if (!$Condition) { throw "FAIL: $Label" } }
if (-not ('H2TDualMouseDesk' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class H2TDualMouseDesk {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
'@
}
# The desktop the probe appears on (lead, multitrio: "never became foreground" failed all day):
# with no foreground window, or a locked session (LogonUI runs), Windows hands the foreground to
# the next top-level window that appears, so that assertion says nothing about the passthrough
# bits. It is then reported as SKIP with the reason; every other assertion still runs.
$foregroundBefore = [H2TDualMouseDesk]::GetForegroundWindow().ToInt64()
$locked = [bool](Get-Process LogonUI -ErrorAction SilentlyContinue)
$foregroundSkip = if ($locked) { 'session locked (LogonUI runs)' } elseif ($foregroundBefore -eq 0) { 'no foreground window before the probe appeared' } else { $null }

$form = New-Object H2TDualMouseProbe
$form.FormBorderStyle = 'None'
$form.StartPosition = 'Manual'
$area = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Location = New-Object System.Drawing.Point(($area.X + [int]($area.Width / 2) - 80), ($area.Y + [int]($area.Height / 2) - 60))
$form.Size = New-Object System.Drawing.Size(160, 120)
$form.TopMost = $true
$form.BackColor = [System.Drawing.Color]::DarkRed
try {
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()
    $handle = $form.Handle.ToInt64()

    $start = Get-DualMouseState $handle
    Assert-True (!$start.transparent -and !$start.layered -and !$start.noActivate) "plain window has no passthrough bits ($($start | ConvertTo-Json -Compress))"
    # The hit test is only meaningful when nothing covers the probe (a locked session does).
    $hitCheck = $start.hitTest -eq 'self'
    if (!$hitCheck) { Write-Output "hit test not checked: the probe centre is covered by $($start.hitTest)" }

    $on = Set-DualMousePassthrough $handle $true
    [System.Windows.Forms.Application]::DoEvents()
    $a = $on.after
    Assert-True ($a.transparent -and $a.layered -and $a.noActivate -and $a.passthrough) "passthrough on sets all three bits ($($a | ConvertTo-Json -Compress))"
    Assert-True ($a.alpha -eq '255') "layered window keeps alpha 255 ($($a.alpha))"
    Assert-True (!$hitCheck -or $a.hitTest -ne 'self') "system hit test falls through ($($a | ConvertTo-Json -Compress))"
    if ($foregroundSkip) { Write-Output "SKIP the probe window never became foreground: $foregroundSkip (foreground now: $($a.foreground))" }
    else { Assert-True (!$a.foreground) "the probe window never became foreground (foreground before: $foregroundBefore)" }

    $again = Set-DualMousePassthrough $handle $true
    Assert-True ($again.after.exStyle -eq $a.exStyle) "on is idempotent ($($again.after.exStyle) vs $($a.exStyle))"

    $off = Set-DualMousePassthrough $handle $false
    [System.Windows.Forms.Application]::DoEvents()
    $b = $off.after
    Assert-True (!$b.transparent -and !$b.layered -and !$b.noActivate -and !$b.passthrough) "passthrough off clears the bits ($($b | ConvertTo-Json -Compress))"
    Assert-True ($b.exStyle -eq $start.exStyle) "off restores the original style ($($b.exStyle) vs $($start.exStyle))"
    Assert-True (!$hitCheck -or $b.hitTest -eq 'self') 'hit test lands on the window again'
} finally {
    $form.Close()
    $form.Dispose()
}
Write-Output 'PASS dual mouse passthrough'
