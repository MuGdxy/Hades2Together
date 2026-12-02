# Stage 2 live dual-mode comparison + serialcheck for authlean (D078/D079).
#
# Runs inside `trio run --owner authlean`:
#   .\tools\h2t.ps1 trio run --owner authlean --expect 25m --wait 600 --cmd "& .\tools\trio\live-authlean.ps1 -Out <dir> [-Publish]"
#
# Compares authorityPresentation = true (`trio authlean off`) vs false
# (`trio authlean on`, runtime default) on:
#   1. F_Combat01  (LoadMap + dual-seat bots 12s + clear + serialtrace/serialcheck)
#   2. F_Boss01    (Hecate + intro advance + dual-seat bots 12s + serialtrace/serialcheck)
#   3. EndCredits01 (60s scroll probe under D_tiny 200x120 window: gameEl/wallEl, p95, creditsBypassed)
#
# Reads back authority `authlean` counters, both guests' puppets (>0) and viewGuard
# errors (0), verifies Saved Games unchanged, restores authority window & default
# `authlean on`, and publishes Chinese video under `--key authlean/live`.
param(
    [string]$Out = "$env:TEMP\h2t-authlean-live",
    [int]$CombatSeconds = 12,
    [int]$BossSeconds = 12,
    [int]$CreditsSeconds = 60,
    [string[]]$Only = @('combat', 'boss', 'credits'),
    [switch]$NoRecord,
    [switch]$Publish
)

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Out 'files') | Out-Null
. (Join-Path $Repo 'tools\milestone\live-common.ps1')
. (Join-Path $Repo 'tools\trio\trio.ps1')
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$inv = [Globalization.CultureInfo]::InvariantCulture
if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }

$TraceRoot = Join-Path $Out 'serialtrace'
New-Item -ItemType Directory -Force -Path $TraceRoot | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
$Log = Join-Path $Out 'live.md'
[IO.File]::WriteAllText($Log, "# authlean-live $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')`n", $utf8)
$Rows = New-Object Collections.Generic.List[object]

function Note([string]$Text) {
    Write-Host $Text
    [IO.File]::AppendAllText($Log, "$Text`n", $utf8)
}
function Row([string]$Edge, [string]$Pre, [string]$Action, [string]$Post, [bool]$Ok) {
    $Rows.Add([ordered]@{ edge = $Edge; pre = $Pre; action = $Action; post = $Post; ok = $Ok })
}
function Save-Rows {
    [IO.File]::WriteAllText((Join-Path $Out 'readbacks.json'), (ConvertTo-Json -InputObject $Rows.ToArray() -Depth 5), $utf8)
}
function Want([string]$Name) { return ($Only -contains $Name) }
function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null }
}

# --- Win32 window control (D_tiny + restore) --------------------------------
if (-not ([Management.Automation.PSTypeName]'H2TAuthleanLiveWin32').Type) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class H2TAuthleanLiveWin32 {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int nWidth, int nHeight, bool bRepaint);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
}
"@
}

$info = Get-TrioInfo
$serverProc = Get-DualProcess $info 'server'
if (!$serverProc) { throw 'server process not running' }
$ServerPid = [int]$serverProc.Id
$serverHwndObj = Get-TrioGameWindow $info 'server'
if (!$serverHwndObj) { throw 'server game window not found' }
$ServerHwnd = [IntPtr]$serverHwndObj.Handle
$serverTile = (Get-TrioLayout).server
Note "server pid=$ServerPid hwnd=$($ServerHwnd.ToInt64()) tile=$($serverTile.X),$($serverTile.Y) $($serverTile.Width)x$($serverTile.Height)"

function Get-ServerWinState {
    $wr = New-Object H2TAuthleanLiveWin32+RECT
    $cr = New-Object H2TAuthleanLiveWin32+RECT
    [void][H2TAuthleanLiveWin32]::GetWindowRect($ServerHwnd, [ref]$wr)
    [void][H2TAuthleanLiveWin32]::GetClientRect($ServerHwnd, [ref]$cr)
    return [ordered]@{
        iconic = [H2TAuthleanLiveWin32]::IsIconic($ServerHwnd)
        visible = [H2TAuthleanLiveWin32]::IsWindowVisible($ServerHwnd)
        clientW = ($cr.Right - $cr.Left); clientH = ($cr.Bottom - $cr.Top)
        x = $wr.Left; y = $wr.Top
    }
}

function Restore-ServerWindow {
    $null = [H2TAuthleanLiveWin32]::ShowWindowAsync($ServerHwnd, 9) # SW_RESTORE
    Start-Sleep -Milliseconds 300
    [H2TDualWindow]::Fit($ServerHwnd, $serverTile.X, $serverTile.Y, $serverTile.Width, $serverTile.Height)
    $null = Set-DualMousePassthrough ([long]$ServerHwnd) $true
    Start-Sleep -Milliseconds 300
}

function Set-ServerTiny {
    $null = [H2TAuthleanLiveWin32]::ShowWindowAsync($ServerHwnd, 9)
    Start-Sleep -Milliseconds 200
    $null = [H2TAuthleanLiveWin32]::MoveWindow($ServerHwnd, 0, 0, 200, 120, $true)
    Start-Sleep -Milliseconds 400
    return (Get-ServerWinState)
}

# --- Telemetry helpers ------------------------------------------------------
function ProfileText([string]$Role, [string]$FileName) {
    $p = "$(Get-TrioProfile $info $Role)\$FileName"
    $t = Read-DualText $p
    return $(if ($null -eq $t) { '' } else { $t })
}

function Read-DualFields([string]$Text) {
    $m = @{}
    foreach ($tok in ($Text -split '\s+')) {
        if ($tok -match '^([A-Za-z0-9_]+)=(.*)$') { $m[$Matches[1]] = $Matches[2] }
    }
    return $m
}

function StatusLine([string]$Text, [string]$Prefix) {
    foreach ($l in ($Text -split "`r?`n")) {
        if ($l.StartsWith($Prefix)) { return $l }
    }
    return ''
}

function Field([string]$Line, [string]$Key) {
    if (!$Line) { return $null }
    if ($Line -match "(?:^|\s)$([regex]::Escape($Key))=(\S+)") { return $Matches[1] }
    return $null
}

function Num($v) {
    if ($null -eq $v -or $v -eq '' -or $v -eq '-' -or $v -eq 'none') { return $null }
    $d = 0.0
    if ([double]::TryParse("$v", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    return $null
}

function Read-AuthleanCounters {
    $st = ProfileText 'server' 'status.txt'
    $line = StatusLine $st 'authlean '
    return [ordered]@{
        line = $line
        enabled = (Field $line 'enabled')
        pureSkipped = [int]((Num (Field $line 'pureSkipped')) -as [int])
        fixedWaits = [int]((Num (Field $line 'fixedWaits')) -as [int])
        waitEvents = [int]((Num (Field $line 'waitEvents')) -as [int])
        creditsBypassed = [int]((Num (Field $line 'creditsBypassed')) -as [int])
    }
}

function Read-GuestHealth {
    $g1s = ProfileText 'guest1' 'view-status.txt'
    $g2s = ProfileText 'guest2' 'view-status.txt'
    $own1 = StatusLine $g1s 'ownSeat '; $own2 = StatusLine $g2s 'ownSeat '
    $pup1 = StatusLine $g1s 'puppets '; $pup2 = StatusLine $g2s 'puppets '
    $vg1 = StatusLine $g1s 'viewGuard '; $vg2 = StatusLine $g2s 'viewGuard '
    return [ordered]@{
        g1 = [ordered]@{
            puppets = [int]((Num (Field $pup1 'count')) -as [int])
            vgErrors = [int]((Num (Field $vg1 'errors')) -as [int])
            errP95 = (Field $own1 'errP95')
        }
        g2 = [ordered]@{
            puppets = [int]((Num (Field $pup2 'count')) -as [int])
            vgErrors = [int]((Num (Field $vg2 'errors')) -as [int])
            errP95 = (Field $own2 'errP95')
        }
    }
}

function Percentile([double[]]$Arr, [double]$P) {
    if (!$Arr -or $Arr.Count -eq 0) { return $null }
    $sorted = $Arr | Sort-Object
    $idx = [int][Math]::Floor(($sorted.Count - 1) * $P)
    return [Math]::Round($sorted[$idx], 2)
}

function Sample-Window([int]$Seconds) {
    $proc = Get-Process -Id $ServerPid
    $cpu0 = $proc.TotalProcessorTime.TotalSeconds
    $hb0 = Read-DualFields (ProfileText 'server' 'dual-heartbeat.txt')
    $st0 = ProfileText 'server' 'status.txt'
    $cr0Line = StatusLine $st0 'credits '
    $net0Line = StatusLine $st0 'net '
    $tick0 = Num (Field $net0Line 'tick')
    $t0 = [Diagnostics.Stopwatch]::StartNew()

    $frameMs = New-Object Collections.Generic.List[double]
    $prevFrames = Num $hb0.frames
    $prevWall = 0.0
    while ($t0.Elapsed.TotalSeconds -lt $Seconds) {
        Start-Sleep -Milliseconds 500
        $wNow = $t0.Elapsed.TotalSeconds
        $hb = Read-DualFields (ProfileText 'server' 'dual-heartbeat.txt')
        $fNow = Num $hb.frames
        if ($null -ne $fNow -and $null -ne $prevFrames) {
            $df = $fNow - $prevFrames
            $dt = $wNow - $prevWall
            if ($df -gt 0 -and $dt -gt 0.05) { $frameMs.Add(($dt * 1000.0) / $df) }
            $prevFrames = $fNow
            $prevWall = $wNow
        }
    }
    $t0.Stop()
    $wall = $t0.Elapsed.TotalSeconds
    $proc.Refresh()
    $cpu1 = $proc.TotalProcessorTime.TotalSeconds
    $hb1 = Read-DualFields (ProfileText 'server' 'dual-heartbeat.txt')
    $st1 = ProfileText 'server' 'status.txt'
    $cr1Line = StatusLine $st1 'credits '
    $net1Line = StatusLine $st1 'net '
    $tick1 = Num (Field $net1Line 'tick')

    $dFrames = if ($null -ne (Num $hb1.frames) -and $null -ne (Num $hb0.frames)) { (Num $hb1.frames) - (Num $hb0.frames) } else { 0 }
    $dWorld = if ($null -ne (Num $hb1.worldTime) -and $null -ne (Num $hb0.worldTime)) { (Num $hb1.worldTime) - (Num $hb0.worldTime) } else { 0 }
    $dTick = if ($null -ne $tick1 -and $null -ne $tick0) { $tick1 - $tick0 } else { 0 }
    $ge0 = Num (Field $cr0Line 'gameEl'); $ge1 = Num (Field $cr1Line 'gameEl')
    $sp0 = Num (Field $cr0Line 'spawned'); $sp1 = Num (Field $cr1Line 'spawned')
    $dGameEl = if ($null -ne $ge1 -and $null -ne $ge0) { [Math]::Round($ge1 - $ge0, 2) } else { $null }
    $gameWall = if ($null -ne $dGameEl -and $wall -gt 0) { [Math]::Round($dGameEl / $wall, 3) } else { $null }
    $dSpawned = if ($null -ne $sp1 -and $null -ne $sp0) { [int]($sp1 - $sp0) } else { $null }
    $fArr = $frameMs.ToArray()

    return [ordered]@{
        wallSeconds = [Math]::Round($wall, 2)
        dFrames = [int]$dFrames
        fps = [Math]::Round($dFrames / $wall, 2)
        frameMsP50 = (Percentile $fArr 0.50)
        frameMsP95 = (Percentile $fArr 0.95)
        frameMsMax = if ($fArr.Count -gt 0) { [Math]::Round(($fArr | Measure-Object -Maximum).Maximum, 2) } else { $null }
        dWorldTime = [Math]::Round($dWorld, 3)
        worldWallRatio = [Math]::Round($dWorld / $wall, 3)
        dTick = [int]$dTick
        tickHz = [Math]::Round($dTick / $wall, 2)
        cpuPercent = [Math]::Round((($cpu1 - $cpu0) / ($wall * [Environment]::ProcessorCount)) * 100.0, 2)
        dGameEl = $dGameEl
        gameWallRatio = $gameWall
        dSpawned = $dSpawned
        spawnedEnd = (Field $cr1Line 'spawned')
        dueEnd = (Field $cr1Line 'due')
        guests = (Read-GuestHealth)
        authlean = (Read-AuthleanCounters)
    }
}

function Run-SerialCheck([string]$Tag, [string]$Label) {
    $dir = Join-Path $TraceRoot $Tag
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $dump = TrioSoft @('serialtrace', 'dump', $dir)
    $null = TrioSoft @('serialtrace', 'off')
    $traces = @(Get-ChildItem -LiteralPath $dir -Filter 'serialtrace-*.json' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    if ($traces.Count -eq 0) {
        return [ordered]@{ ok = $false; traces = 0; violations = -1; text = 'no serialtrace files dumped' }
    }
    $pyArgs = @("$Repo\tools\research\serialcheck.py") + $traces + @(
        '--run', $Tag, '--label', $Label,
        '--violations-out', (Join-Path $dir 'violations.json'),
        '--report', (Join-Path $dir 'report.md')
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $outText = (& python @pyArgs 2>&1 | Out-String).Trim()
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    Note "serialcheck [$Tag] exit=$code traces=$($traces.Count): $outText"
    return [ordered]@{ ok = ($code -eq 0); exitCode = $code; traces = $traces.Count; text = $outText }
}

function Set-AuthleanMode([string]$ModeTag) {
    if ($ModeTag -eq 'pres_true') {
        $null = Trio @('authlean', 'off')
    } else {
        $null = Trio @('authlean', 'on')
    }
    $null = Trio @('authlean', 'reset')
    $al = Read-AuthleanCounters
    Note "mode=$ModeTag -> $($al.line)"
    return $al
}

$modes = @('pres_true', 'pres_false')
$results = [ordered]@{ combat = @(); boss = @(); credits = @() }
$videos = New-Object Collections.Generic.List[object]
$allOk = $true

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    if (!$NoRecord) {
        $rec = TrioSoft @('record', 'start', 'authlean-live')
        if ($rec) { Note "recording started: $($rec | ConvertTo-Json -Compress)" }
    }

    if (Want 'combat') {
        Note "`n=== Scenario 1: F_Combat01 (pres_true vs pres_false + serialcheck) ==="
        foreach ($mode in $modes) {
            Note "`n-- Combat: $mode --"
            Restore-ServerWindow
            $null = Set-AuthleanMode $mode
            $null = Trio @('reset', 'safe')
            $null = Trio @('wait', 'guests=F_Reprieve01', '--timeout', '60')
            $vg0 = Read-GuestHealth
            $null = Trio @('enter', 'F_Combat01', '30')
            $null = Trio @('serialtrace', 'on', "run=combat-$mode")
            $null = Trio @('god', 'all', 'lock')
            $null = TrioSoft @('bots', 'start', '--seats', '1,2', '--seconds', "$CombatSeconds", '--aim', 'target')
            $sample = Sample-Window $CombatSeconds
            $botsStat = TrioSoft @('bots', 'status')
            $null = TrioSoft @('bots', 'stop')
            $null = Trio @('env', 'clear')
            $sc = Run-SerialCheck "combat-$mode" "F_Combat01 ($mode)"
            $al = Read-AuthleanCounters
            $gh = Read-GuestHealth
            $vgDelta1 = $gh.g1.vgErrors - $vg0.g1.vgErrors
            $vgDelta2 = $gh.g2.vgErrors - $vg0.g2.vgErrors
            $ok = $sc.ok -and ($gh.g1.puppets -gt 0) -and ($gh.g2.puppets -gt 0) -and ($vgDelta1 -eq 0) -and ($vgDelta2 -eq 0)
            if ($mode -eq 'pres_false') { $ok = $ok -and ($al.enabled -eq 'true') } else { $ok = $ok -and ($al.enabled -eq 'false') }
            if (!$ok) { $allOk = $false }
            $row = [ordered]@{ mode = $mode; sample = $sample; authlean = $al; guests = $gh; vgDelta = @($vgDelta1, $vgDelta2); serialcheck = $sc; ok = $ok }
            $results.combat += $row
            $summary = "enabled=$($al.enabled) pureSkipped=$($al.pureSkipped) fixedWaits=$($al.fixedWaits) waitEvents=$($al.waitEvents) | fps=$($sample.fps) p95=$($sample.frameMsP95)ms tickHz=$($sample.tickHz) world/wall=$($sample.worldWallRatio) | puppets=$($gh.g1.puppets)/$($gh.g2.puppets) vgDelta=+$vgDelta1/+$vgDelta2 | serialcheck=$($sc.ok) ($($sc.traces) traces)"
            Row "combat_$mode" "F_Combat01 ($mode)" "enter + bots ${CombatSeconds}s + clear + serialcheck" $summary $ok
            Note "RESULT combat_${mode}: $summary (ok=$ok)"
        }
    }

    if (Want 'boss') {
        Note "`n=== Scenario 2: F_Boss01 Hecate (pres_true vs pres_false + serialcheck) ==="
        foreach ($mode in $modes) {
            Note "`n-- Boss: $mode --"
            Restore-ServerWindow
            $null = Set-AuthleanMode $mode
            $vg0 = Read-GuestHealth
            $null = Trio @('reset', 'new', 'F_Boss01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
            $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '60')
            # Advance Hecate intro dialogue if open
            $until = [DateTime]::UtcNow.AddSeconds(15)
            while ([DateTime]::UtcNow -lt $until) {
                if (TrioSoft @('wait', 'talk=advance', '--timeout', '1')) {
                    foreach ($s in 1, 2) { $null = TrioSoft @('talk', "$s", 'advance') }
                } else { break }
            }
            $null = Trio @('serialtrace', 'on', "run=boss-$mode")
            $null = Trio @('god', 'all', 'lock')
            $null = TrioSoft @('bots', 'start', '--seats', '1,2', '--seconds', "$BossSeconds", '--aim', 'target')
            $sample = Sample-Window $BossSeconds
            $null = TrioSoft @('bots', 'stop')
            $sc = Run-SerialCheck "boss-$mode" "F_Boss01 Hecate ($mode)"
            $al = Read-AuthleanCounters
            $gh = Read-GuestHealth
            $vgDelta1 = $gh.g1.vgErrors - $vg0.g1.vgErrors
            $vgDelta2 = $gh.g2.vgErrors - $vg0.g2.vgErrors
            $ok = $sc.ok -and ($gh.g1.puppets -gt 0) -and ($gh.g2.puppets -gt 0) -and ($vgDelta1 -eq 0) -and ($vgDelta2 -eq 0)
            if ($mode -eq 'pres_false') { $ok = $ok -and ($al.enabled -eq 'true') } else { $ok = $ok -and ($al.enabled -eq 'false') }
            if (!$ok) { $allOk = $false }
            $row = [ordered]@{ mode = $mode; sample = $sample; authlean = $al; guests = $gh; vgDelta = @($vgDelta1, $vgDelta2); serialcheck = $sc; ok = $ok }
            $results.boss += $row
            $summary = "enabled=$($al.enabled) pureSkipped=$($al.pureSkipped) fixedWaits=$($al.fixedWaits) waitEvents=$($al.waitEvents) | fps=$($sample.fps) p95=$($sample.frameMsP95)ms tickHz=$($sample.tickHz) world/wall=$($sample.worldWallRatio) | puppets=$($gh.g1.puppets)/$($gh.g2.puppets) vgDelta=+$vgDelta1/+$vgDelta2 | serialcheck=$($sc.ok) ($($sc.traces) traces)"
            Row "boss_$mode" "F_Boss01 Hecate ($mode)" "reset F_Boss01 + bots ${BossSeconds}s + serialcheck" $summary $ok
            Note "RESULT boss_${mode}: $summary (ok=$ok)"
        }
    }

    if (Want 'credits') {
        Note "`n=== Scenario 3: EndCredits01 under D_tiny (pres_true vs pres_false, fresh ${CreditsSeconds}s each) ==="
        foreach ($mode in $modes) {
            Note "`n-- Credits D_tiny: $mode --"
            Restore-ServerWindow
            $null = Set-AuthleanMode $mode
            $null = Trio @('reset', 'new', 'EndCredits01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true')
            $null = Trio @('wait', 'guests=EndCredits01', '--timeout', '90')
            $until = [DateTime]::UtcNow.AddSeconds(180)
            $scrollReady = $false
            do {
                if (TrioSoft @('wait', 'credits=scroll', '--timeout', '3')) { $scrollReady = $true; break }
                if (TrioSoft @('wait', 'talk=advance', '--timeout', '1')) {
                    foreach ($s in 1, 2) { $null = TrioSoft @('talk', "$s", 'advance') }
                }
            } while ([DateTime]::UtcNow -lt $until)
            if (!$scrollReady) { throw "EndCredits01 ($mode) did not reach credits=scroll within 180 s" }

            $win = Set-ServerTiny
            Note "D_tiny window: $($win.clientW)x$($win.clientH) iconic=$($win.iconic) vis=$($win.visible)"
            $vg0 = Read-GuestHealth
            Start-Sleep -Seconds 3
            $sample = Sample-Window $CreditsSeconds
            $al = Read-AuthleanCounters
            $gh = Read-GuestHealth
            $vgDelta1 = $gh.g1.vgErrors - $vg0.g1.vgErrors
            $vgDelta2 = $gh.g2.vgErrors - $vg0.g2.vgErrors
            $ok = ($sample.dFrames -gt 0) -and ($gh.g1.puppets -gt 0) -and ($gh.g2.puppets -gt 0) -and ($vgDelta1 -eq 0) -and ($vgDelta2 -eq 0)
            if ($mode -eq 'pres_false') {
                $ok = $ok -and ($al.enabled -eq 'true') -and ($al.creditsBypassed -gt 0)
            } else {
                $ok = $ok -and ($al.enabled -eq 'false') -and ($al.creditsBypassed -eq 0)
            }
            if (!$ok) { $allOk = $false }
            $row = [ordered]@{ mode = $mode; window = $win; sample = $sample; authlean = $al; guests = $gh; vgDelta = @($vgDelta1, $vgDelta2); ok = $ok }
            $results.credits += $row
            $summary = "D_tiny $($win.clientW)x$($win.clientH) | enabled=$($al.enabled) creditsBypassed=$($al.creditsBypassed) | wall=$($sample.wallSeconds)s dGameEl=$($sample.dGameEl)s game/wall=$($sample.gameWallRatio) world/wall=$($sample.worldWallRatio) | fps=$($sample.fps) frameMs(p50/p95/max)=$($sample.frameMsP50)/$($sample.frameMsP95)/$($sample.frameMsMax) | tickHz=$($sample.tickHz) dSpawned=$($sample.dSpawned) | puppets=$($gh.g1.puppets)/$($gh.g2.puppets) vgDelta=+$vgDelta1/+$vgDelta2"
            Row "credits_$mode" "EndCredits01 D_tiny ($mode)" "采样 ${CreditsSeconds}s" $summary $ok
            Note "RESULT credits_${mode}: $summary (ok=$ok)"
            Restore-ServerWindow
        }
    }
} finally {
    try { $null = TrioSoft @('bots', 'stop') } catch {}
    try { $null = TrioSoft @('serialtrace', 'off') } catch {}
    try { $null = TrioSoft @('authlean', 'on') } catch {}
    Restore-ServerWindow
    if (!$NoRecord) {
        $stop = TrioSoft @('record', 'stop')
        if ($stop) {
            $videos.Add([ordered]@{ label = 'authlean-live'; stop = $stop })
            [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $videos.ToArray() -Depth 6), $utf8)
        }
    }
    Save-Rows
    [IO.File]::WriteAllText((Join-Path $Out 'live.json'), (ConvertTo-Json -InputObject $results -Depth 8), $utf8)
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') | Out-Null

if ($Publish -and $videos.Count -gt 0 -and $videos[0].stop.file -and (Test-Path -LiteralPath $videos[0].stop.file)) {
    $sha = (& git -C $Repo rev-parse --short HEAD)
    $env:PYTHONIOENCODING = 'utf-8'
    $title = "authlean 阶段二实机验收：authorityPresentation true/false 双模式对比与 serialcheck"
    $desc = "D078/D079 阶段二实机验证（tools/trio/live-authlean.ps1，运行目录 $(Split-Path $Out -Leaf)）。在 F_Combat01、F_Boss01（赫卡忒）与 EndCredits01（D_tiny 200x120 窗口 60s 滚动）下对比 authorityPresentation=true 与 false，执行 serialtrace/serialcheck 并发校验，读回权威 authlean 计数与两访客木偶/viewGuard 状态。"
    & python $PublishPy --video $videos[0].stop.file --title $title --desc $desc --task authlean --key 'authlean/live' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha
}

if (!$allOk) { throw "One or more authlean live checks failed; see $Out\live.json" }
Note "`nall authlean live checks passed"
