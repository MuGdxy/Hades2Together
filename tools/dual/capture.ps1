# Test-only: capture the game window of both running dual instances to PNG.
#   .\tools\dual\capture.ps1 -Label t000 [-OutDir <dir>]
# Prints one line per window with the image path, its mean luminance and the
# share of non-black pixels, plus the heartbeat line of each instance.
param([Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9_-]+\z')][string]$Label, [string]$OutDir)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/dual.ps1"
$info = Get-DualCurrent
if (!$OutDir) { $OutDir = "$($info.Root)\captures" }
$null = New-Item -ItemType Directory $OutDir -Force
foreach ($name in 'authority', 'guest') {
    $process = Get-DualProcess $info $name
    if (!$process) { "$name not-running"; continue }
    $window = @(Get-DualWindows $process.Id | Where-Object { $_.Title -eq 'Hades II' })
    if ($window.Count -ne 1) { "$name pid=$($process.Id) windows=$($window.Count)"; continue }
    $path = Join-Path $OutDir "$Label-$name.png"
    $result = [H2TDualWindow]::Capture([IntPtr]$window[0].Handle, $path)
    $beat = Read-DualText "$($info.Root)\$name\profile\Hades2Together\dual-heartbeat.txt"
    "$name pid=$($process.Id) utc=$([DateTime]::UtcNow.ToString('o')) png=$path $result heartbeat=[$beat]"
}
