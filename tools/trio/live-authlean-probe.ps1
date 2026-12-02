# Authlean stage 1 live feasibility probe on the resident trio (D078/D079).
# Measures authority (server) window states across two scenarios:
#   1) combat: F_Combat01 LoadMap + roomSync barrier, duo bots movement/attack/damage, clear,
#      authority FPS / frame time distribution / tick Hz / worldTime ratio / RTT / ownSeat error.
#   2) credits: EndCredits01 scroll probe (60 s per mode) measuring gameEl / wallEl vs 0.58x baseline.
# Modes tested on the server window (always restored in finally):
#   A_baseline     normal visible tiled window
#   B_minimized    Win32 SW_MINIMIZE
#   C_hidden_muted Win32 SW_HIDE + per-PID CoreAudio mute
#   D_tiny         restored, unmuted, tiny 200x120 window
# Usage:
#   .\tools\h2t.ps1 trio run --owner authlean --expect 20m --cmd "& .\tools\trio\live-authlean-probe.ps1 -Out <dir> [-Only combat,credits] [-Publish]"
param(
    [string]$Out = "$env:TEMP\h2t-authlean-probe",
    [string[]]$Only = @(),
    [int]$CombatSeconds = 12,
    [int]$CreditsSeconds = 60,
    [switch]$Publish,
    [switch]$NoRecord
)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Out 'files') | Out-Null
. "$Repo\tools\milestone\live-common.ps1"
. "$Repo\tools\trio\trio.ps1"

$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$inv = [Globalization.CultureInfo]::InvariantCulture
if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }
function Want([string]$Name) { return $Only.Count -eq 0 -or $Only -ccontains $Name }

if (-not ('H2TAuthLeanWin32' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class H2TAuthLeanWin32 {
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);

    [ComImport, Guid("BCDE0395-E52F-467C-833D-C4579291692E")] class MMDeviceEnumerator {}
    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator {
        int NotImpl1();
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppDevice);
    }
    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice {
        int Activate([MarshalAs(UnmanagedType.LPStruct)] Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
    }
    [Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionManager2 {
        int NotImpl1(); int NotImpl2();
        int GetSessionEnumerator(out IAudioSessionEnumerator SessionEnum);
    }
    [Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionEnumerator {
        int GetCount(out int SessionCount);
        int GetSession(int SessionCount, out IAudioSessionControl Session);
    }
    [Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionControl {}
    [Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionControl2 {
        int NotImpl1(); int NotImpl2(); int NotImpl3(); int NotImpl4(); int NotImpl5(); int NotImpl6(); int NotImpl7(); int NotImpl8(); int NotImpl9();
        int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
        int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
        int GetProcessId(out uint pRetVal);
    }
    [Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface ISimpleAudioVolume {
        int SetMasterVolume(float fLevel, ref Guid EventContext);
        int GetMasterVolume(out float pfLevel);
        int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, ref Guid EventContext);
        int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
    }

    public static string SetProcessMute(uint pid, bool mute) {
        try {
            var en = (IMMDeviceEnumerator)(new MMDeviceEnumerator());
            IMMDevice dev;
            en.GetDefaultAudioEndpoint(0, 1, out dev);
            object obj;
            dev.Activate(new Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), 1, IntPtr.Zero, out obj);
            var mgr = (IAudioSessionManager2)obj;
            IAudioSessionEnumerator sessEnum;
            mgr.GetSessionEnumerator(out sessEnum);
            int count;
            sessEnum.GetCount(out count);
            int touched = 0;
            var ctx = Guid.Empty;
            for (int i = 0; i < count; i++) {
                IAudioSessionControl ctrl;
                sessEnum.GetSession(i, out ctrl);
                var ctrl2 = ctrl as IAudioSessionControl2;
                if (ctrl2 != null) {
                    uint spid;
                    ctrl2.GetProcessId(out spid);
                    if (spid == pid) {
                        var vol = ctrl as ISimpleAudioVolume;
                        if (vol != null) { vol.SetMute(mute, ref ctx); touched++; }
                    }
                }
            }
            return "ok:" + touched;
        } catch (Exception ex) { return "err:" + ex.Message; }
    }
}
'@
}

$info = Get-TrioInfo
$serverProc = Get-DualProcess $info 'server'
if (!$serverProc) { throw 'server process not running' }
$serverHwndObj = Get-TrioGameWindow $info 'server'
if (!$serverHwndObj) { throw 'server game window not found' }
$serverHwnd = [IntPtr]$serverHwndObj.Handle
$serverTile = (Get-TrioLayout).server
$cores = [int](Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors

function Field([string]$Line, [string]$Name) {
    if ($Line -cmatch "(?:\A| )$Name=(\S+)") { return $Matches[1] }
    return $null
}
function Num($v) {
    if ("$v" -cmatch '\A-?[0-9]+(?:\.[0-9]+)?\z') { return [double]::Parse("$v", $inv) }
    return $null
}
function PrefixLine([string]$Text, [string]$Prefix) {
    return @($Text -split "`r?`n" | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0]
}
function ProfileText([string]$Instance, [string]$File) {
    $p = "$(Get-TrioProfile $info $Instance)\$File"
    $t = Read-DualText $p
    return $(if ($null -eq $t) { '' } else { $t })
}
function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null }
}

function Restore-ServerWindow {
    $null = [H2TAuthLeanWin32]::SetProcessMute([uint32]$serverProc.Id, $false)
    $null = [H2TAuthLeanWin32]::ShowWindowAsync($serverHwnd, 9) # SW_RESTORE
    Start-Sleep -Milliseconds 300
    [H2TDualWindow]::Fit($serverHwnd, $serverTile.X, $serverTile.Y, $serverTile.Width, $serverTile.Height)
    $null = Set-DualMousePassthrough ([long]$serverHwnd) $true
    Start-Sleep -Milliseconds 300
}

function Set-ServerMode([string]$Mode) {
    $null = [H2TAuthLeanWin32]::SetProcessMute([uint32]$serverProc.Id, $false)
    switch -CaseSensitive ($Mode) {
        'A_baseline' {
            Restore-ServerWindow
        }
        'B_minimized' {
            Restore-ServerWindow
            $null = [H2TAuthLeanWin32]::ShowWindowAsync($serverHwnd, 6) # SW_MINIMIZE
            $deadline = [DateTime]::UtcNow.AddSeconds(3)
            while ([DateTime]::UtcNow -lt $deadline -and ![H2TAuthLeanWin32]::IsIconic($serverHwnd)) { Start-Sleep -Milliseconds 50 }
        }
        'C_hidden_muted' {
            Restore-ServerWindow
            $muteRes = [H2TAuthLeanWin32]::SetProcessMute([uint32]$serverProc.Id, $true)
            $null = [H2TAuthLeanWin32]::ShowWindowAsync($serverHwnd, 0) # SW_HIDE
            Start-Sleep -Milliseconds 300
            Note "mode $Mode mute=$muteRes visible=$([H2TAuthLeanWin32]::IsWindowVisible($serverHwnd))"
        }
        'D_tiny' {
            Restore-ServerWindow
            $null = [H2TAuthLeanWin32]::SetWindowPos($serverHwnd, [IntPtr]::Zero, 0, 0, 200, 120, 0x0004 -bor 0x0010)
            Start-Sleep -Milliseconds 300
        }
        default { throw "Unknown mode: $Mode" }
    }
    $ws = Get-DualWindowState ([long]$serverHwnd)
    $iconic = [H2TAuthLeanWin32]::IsIconic($serverHwnd)
    $visible = [H2TAuthLeanWin32]::IsWindowVisible($serverHwnd)
    return [ordered]@{ mode = $Mode; iconic = $iconic; visible = $visible; clientW = $ws.clientWidth; clientH = $ws.clientHeight; x = $ws.x; y = $ws.y }
}

function Percentile([double[]]$Arr, [double]$P) {
    if (!$Arr -or $Arr.Count -eq 0) { return $null }
    $sorted = @($Arr | Sort-Object)
    $idx = [int][Math]::Floor(($sorted.Count - 1) * $P)
    return [Math]::Round($sorted[$idx], 2)
}

function Get-ServerGpuMB {
    $gpu = 0.0
    try {
        foreach ($c in (Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples) {
            if ($c.InstanceName -cmatch "\Apid_$($serverProc.Id)_") { $gpu += $c.CookedValue / 1MB }
        }
    } catch {}
    return [Math]::Round($gpu, 1)
}

function Sample-Window([int]$Seconds, [switch]$StopIfStalled) {
    $b0 = Read-DualFields (ProfileText 'server' 'dual-heartbeat.txt')
    $s0 = ProfileText 'server' 'status.txt'
    $n0 = PrefixLine $s0 'net seat=1 '
    $cr0 = PrefixLine $s0 'credits '
    $serverProc.Refresh()
    $cpu0 = $serverProc.TotalProcessorTime.TotalSeconds
    $tStart = [DateTime]::UtcNow

    $prevWall = $tStart
    $prevFrames = [long](Num $b0.frames)
    $frameMsList = New-Object Collections.Generic.List[double]
    $fpsList = New-Object Collections.Generic.List[double]
    $cpuSamples = New-Object Collections.Generic.List[double]
    $gpuSamples = New-Object Collections.Generic.List[double]

    $lastCpuT = $tStart
    $lastCpuVal = $cpu0
    $nextResource = $tStart.AddSeconds(2)
    $stallChecked = $false

    while (([DateTime]::UtcNow - $tStart).TotalSeconds -lt $Seconds) {
        Start-Sleep -Milliseconds 200
        $now = [DateTime]::UtcNow
        $hb = Read-DualFields (ProfileText 'server' 'dual-heartbeat.txt')
        $fr = Num $hb.frames
        if ($null -ne $fr -and $fr -gt $prevFrames) {
            $df = $fr - $prevFrames
            $dw = ($now - $prevWall).TotalSeconds
            if ($dw -gt 0.05) {
                $fpsList.Add($df / $dw)
                $frameMsList.Add(1000.0 * $dw / $df)
                $prevFrames = [long]$fr
                $prevWall = $now
            }
        }
        if ($now -ge $nextResource) {
            $serverProc.Refresh()
            $curCpu = $serverProc.TotalProcessorTime.TotalSeconds
            $dtWall = ($now - $lastCpuT).TotalSeconds
            if ($dtWall -gt 0) {
                $cpuSamples.Add(100.0 * ($curCpu - $lastCpuVal) / ($dtWall * $cores))
            }
            $lastCpuT = $now
            $lastCpuVal = $curCpu
            $gpuSamples.Add((Get-ServerGpuMB))
            $nextResource = $now.AddSeconds(2)
        }
        if ($StopIfStalled -and !$stallChecked -and ($now - $tStart).TotalSeconds -ge 12) {
            $stallChecked = $true
            if ($prevFrames -eq [long](Num $b0.frames)) {
                Note "detected stall after 12s (frames did not advance from $prevFrames)"
                break
            }
        }
    }

    $tEnd = [DateTime]::UtcNow
    $wallSec = [Math]::Max(0.1, ($tEnd - $tStart).TotalSeconds)
    $b1 = Read-DualFields (ProfileText 'server' 'dual-heartbeat.txt')
    $s1 = ProfileText 'server' 'status.txt'
    $n1 = PrefixLine $s1 'net seat=1 '
    $cr1 = PrefixLine $s1 'credits '
    $serverProc.Refresh()
    $cpu1 = $serverProc.TotalProcessorTime.TotalSeconds

    $dFrames = ([long](Num $b1.frames)) - ([long](Num $b0.frames))
    $wt0 = Num $b0.worldTime; $wt1 = Num $b1.worldTime
    $dWorld = if ($null -ne $wt0 -and $null -ne $wt1) { $wt1 - $wt0 } else { $null }
    $tick0 = Num (Field $n0 'tick'); $tick1 = Num (Field $n1 'tick')
    $dTick = if ($null -ne $tick0 -and $null -ne $tick1) { $tick1 - $tick0 } else { $null }

    $g1 = ProfileText 'guest1' 'view-status.txt'
    $g2 = ProfileText 'guest2' 'view-status.txt'
    $own1 = PrefixLine $g1 'ownSeat '; $own2 = PrefixLine $g2 'ownSeat '
    $in1 = PrefixLine $g1 'ownInput '; $in2 = PrefixLine $g2 'ownInput '
    $vg1 = PrefixLine $g1 'viewGuard '; $vg2 = PrefixLine $g2 'viewGuard '
    $pup1 = PrefixLine $g1 'puppets count='; $pup2 = PrefixLine $g2 'puppets count='

    $ge0 = Num (Field $cr0 'gameEl'); $ge1 = Num (Field $cr1 'gameEl')
    $we0 = Num (Field $cr0 'wallEl'); $we1 = Num (Field $cr1 'wallEl')
    $sp0 = Num (Field $cr0 'spawned'); $sp1 = Num (Field $cr1 'spawned')

    return [ordered]@{
        wallSeconds = [Math]::Round($wallSec, 2)
        dFrames = $dFrames
        fps = [Math]::Round($dFrames / $wallSec, 2)
        frameMsMin = Percentile $frameMsList.ToArray() 0.0
        frameMsP50 = Percentile $frameMsList.ToArray() 0.5
        frameMsP95 = Percentile $frameMsList.ToArray() 0.95
        frameMsMax = Percentile $frameMsList.ToArray() 1.0
        dWorldTime = if ($null -ne $dWorld) { [Math]::Round($dWorld, 3) } else { $null }
        worldWallRatio = if ($null -ne $dWorld) { [Math]::Round($dWorld / $wallSec, 3) } else { $null }
        dTick = $dTick
        tickHz = if ($null -ne $dTick) { [Math]::Round($dTick / $wallSec, 2) } else { $null }
        cpuPercent = [Math]::Round(100.0 * ($cpu1 - $cpu0) / ($wallSec * $cores), 2)
        residentMB = [Math]::Round($serverProc.WorkingSet64 / 1MB, 1)
        commitMB = [Math]::Round($serverProc.PrivateMemorySize64 / 1MB, 1)
        gpuMB = if ($gpuSamples.Count) { [Math]::Round((($gpuSamples | Measure-Object -Average).Average), 1) } else { Get-ServerGpuMB }
        credits = [ordered]@{
            ph0 = Field $cr0 'ph'; ph1 = Field $cr1 'ph'
            dGameEl = if ($null -ne $ge0 -and $null -ne $ge1) { [Math]::Round($ge1 - $ge0, 2) } else { $null }
            dWallElLua = if ($null -ne $we0 -and $null -ne $we1) { [Math]::Round($we1 - $we0, 2) } else { $null }
            gameWallRatio = if ($null -ne $ge0 -and $null -ne $ge1) { [Math]::Round(($ge1 - $ge0) / $wallSec, 3) } else { $null }
            dSpawned = if ($null -ne $sp0 -and $null -ne $sp1) { $sp1 - $sp0 } else { $null }
            spawnedEnd = $sp1; dueEnd = Num (Field $cr1 'due')
        }
        guests = [ordered]@{
            g1 = [ordered]@{ errNow = (Field $own1 'errNow'); errP95 = (Field $own1 'errP95'); errMax = (Field $own1 'errMax')
                ackMs = (Field $in1 'ackLatencyMs'); authMs = (Field $in1 'authLatencyMs')
                puppets = (Field $pup1 'count'); vgErrors = (Field $vg1 'errors') }
            g2 = [ordered]@{ errNow = (Field $own2 'errNow'); errP95 = (Field $own2 'errP95'); errMax = (Field $own2 'errMax')
                ackMs = (Field $in2 'ackLatencyMs'); authMs = (Field $in2 'authLatencyMs')
                puppets = (Field $pup2 'count'); vgErrors = (Field $vg2 'errors') }
        }
    }
}

$modes = @('A_baseline', 'B_minimized', 'C_hidden_muted', 'D_tiny')
$results = [ordered]@{ combat = @(); credits = @() }
$videos = New-Object Collections.Generic.List[object]

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    if (!$NoRecord) {
        $rec = TrioSoft @('record', 'start', 'authlean-probe')
        if ($rec) { Note "recording started: $($rec | ConvertTo-Json -Compress)" }
    }

    if (Want 'combat') {
        Note "`n=== Scenario 1: Combat room (F_Combat01) ==="
        foreach ($mode in $modes) {
            Note "`n-- Combat mode: $mode --"
            Restore-ServerWindow
            $null = Trio @('reset', 'safe')
            $null = Trio @('wait', 'guests=F_Reprieve01', '--timeout', '60')
            $win = Set-ServerMode $mode

            # Test LoadMap + roomSync barrier under this window mode
            $enterSw = [Diagnostics.Stopwatch]::StartNew()
            $enterOk = $false; $enterErr = $null; $enterInfo = $null
            $stallSample = $null
            try {
                $enterInfo = Trio @('enter', 'F_Combat01', '25')
                $enterOk = $true
            } catch {
                $enterErr = $_.Exception.Message -replace '\s+', ' '
            }
            $enterSw.Stop()

            # If LoadMap stalled while minimized/hidden, sample stalled state, recover visibly,
            # arm god+bots while visible, then switch into $mode to test mid-combat!
            $enteredVisibly = $false
            if (!$enterOk) {
                Note "LoadMap under $mode did not finish in 25s ($enterErr); sampling stalled state for 8s..."
                $stallSample = Sample-Window 8
                Restore-ServerWindow
                $null = Trio @('reset', 'safe')
                $null = Trio @('enter', 'F_Combat01', '45')
                $enteredVisibly = $true
            }

            if ($enteredVisibly) {
                $null = Trio @('god', 'all', 'lock')
                $null = TrioSoft @('bots', 'start', '--seats', '1,2', '--seconds', "$CombatSeconds", '--aim', 'target')
                Start-Sleep -Milliseconds 600
                $win = Set-ServerMode $mode
            } else {
                $null = Trio @('god', 'all', 'lock')
                $null = TrioSoft @('input', '1', '1', '0', '0.4')
                $null = TrioSoft @('input', '2', '1', '0', '0.4')
                $null = TrioSoft @('wait', 'idle', '1', '--timeout', '15')
                $null = TrioSoft @('wait', 'idle', '2', '--timeout', '15')
                $null = TrioSoft @('bots', 'start', '--seats', '1,2', '--seconds', "$CombatSeconds", '--aim', 'target')
            }

            $sample = Sample-Window $CombatSeconds -StopIfStalled
            $botsStat = TrioSoft @('bots', 'status')
            $null = TrioSoft @('bots', 'stop')

            $clearOk = $false; $clearMs = $null
            if ($sample.dFrames -gt 0) {
                $clearSw = [Diagnostics.Stopwatch]::StartNew()
                try {
                    $null = Trio @('env', 'clear')
                    $clearOk = $true
                } catch { Note "env clear under $mode failed: $($_.Exception.Message)" }
                $clearSw.Stop()
                $clearMs = $clearSw.ElapsedMilliseconds
            }

            Restore-ServerWindow
            if (!$clearOk) { $null = TrioSoft @('env', 'clear') }

            $bState = if ($botsStat -and $botsStat.state) { $botsStat.state } else { $null }
            $hits1 = if ($bState -and $bState.seats -and $bState.seats.'1') { $bState.seats.'1'.hits } else { $null }
            $hits2 = if ($bState -and $bState.seats -and $bState.seats.'2') { $bState.seats.'2'.hits } else { $null }
            $dmg1 = if ($bState -and $bState.seats -and $bState.seats.'1') { $bState.seats.'1'.damage } else { $null }
            $dmg2 = if ($bState -and $bState.seats -and $bState.seats.'2') { $bState.seats.'2'.damage } else { $null }
            $fires1 = if ($bState -and $bState.guests -and $bState.guests.'1') { $bState.guests.'1'.firedLocal } else { $null }
            $fires2 = if ($bState -and $bState.guests -and $bState.guests.'2') { $bState.guests.'2'.firedLocal } else { $null }
            $row = [ordered]@{
                mode = $mode; window = $win; loadMapOk = $enterOk; loadMapMs = $enterSw.ElapsedMilliseconds
                enteredVisiblyFallback = $enteredVisibly; loadMapErr = $enterErr
                stallSample = $stallSample; sample = $sample
                botsHits1 = $hits1; botsHits2 = $hits2; botsDmg1 = $dmg1; botsDmg2 = $dmg2
                botsFires1 = $fires1; botsFires2 = $fires2; clearOk = $clearOk; clearMs = $clearMs
            }
            $results.combat += $row
            $summary = "win=$($win.clientW)x$($win.clientH) iconic=$($win.iconic) vis=$($win.visible) | enterOk=$enterOk ($($enterSw.ElapsedMilliseconds)ms) | fps=$($sample.fps) frameMs(p50/p95/max)=$($sample.frameMsP50)/$($sample.frameMsP95)/$($sample.frameMsMax) | tickHz=$($sample.tickHz) world/wall=$($sample.worldWallRatio) | cpu=$($sample.cpuPercent)% gpu=$($sample.gpuMB)MB | g1_errP95=$($sample.guests.g1.errP95) ack=$($sample.guests.g1.ackMs) auth=$($sample.guests.g1.authMs) | hits=$hits1/$hits2 dmg=$dmg1/$dmg2 fires=$fires1/$fires2 clear=$clearOk"
            Row "C_$mode" "F_Combat01 常规战斗房 ($mode)" "enter + bots ${CombatSeconds}s + clear" $summary ($sample.dFrames -ge 0)
            Note "RESULT C_$mode`: $summary"
        }
    }

    if (Want 'credits') {
        Note "`n=== Scenario 2: EndCredits01 scroll probe ==="
        Restore-ServerWindow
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
        if (!$scrollReady) { throw 'EndCredits01 did not reach credits=scroll within 180 s' }

        foreach ($mode in $modes) {
            Note "`n-- Credits mode: $mode --"
            $win = Set-ServerMode $mode
            Start-Sleep -Seconds 3
            $sample = Sample-Window $CreditsSeconds -StopIfStalled
            $row = [ordered]@{ mode = $mode; window = $win; sample = $sample }
            $results.credits += $row
            $cr = $sample.credits
            $summary = "win=$($win.clientW)x$($win.clientH) iconic=$($win.iconic) vis=$($win.visible) | wall=$($sample.wallSeconds)s dGameEl=$($cr.dGameEl)s game/wall=$($cr.gameWallRatio) world/wall=$($sample.worldWallRatio) | fps=$($sample.fps) frameMs(p50/p95/max)=$($sample.frameMsP50)/$($sample.frameMsP95)/$($sample.frameMsMax) | tickHz=$($sample.tickHz) dSpawned=$($cr.dSpawned) (at $($cr.spawnedEnd)/$($cr.dueEnd)) | cpu=$($sample.cpuPercent)% gpu=$($sample.gpuMB)MB"
            Row "E_$mode" "EndCredits01 片尾滚动 ($mode)" "采样 $($sample.wallSeconds)s" $summary ($sample.dFrames -ge 0)
            Note "RESULT E_$mode`: $summary"
        }
        Restore-ServerWindow
    }
} finally {
    try { $null = TrioSoft @('bots', 'stop') } catch {}
    Restore-ServerWindow
    # Confirm heartbeat advances after restoring window so trio end health check stays happy
    $hb0 = Read-DualFields (ProfileText 'server' 'dual-heartbeat.txt')
    $deadline = [DateTime]::UtcNow.AddSeconds(6)
    while ([DateTime]::UtcNow -lt $deadline) {
        $hb1 = Read-DualFields (ProfileText 'server' 'dual-heartbeat.txt')
        if ((Num $hb1.frames) -gt (Num $hb0.frames)) { break }
        Start-Sleep -Milliseconds 200
    }
    if (!$NoRecord) {
        $stop = TrioSoft @('record', 'stop')
        if ($stop) {
            $videos.Add([ordered]@{ label = 'authlean-probe'; stop = $stop })
            [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $videos.ToArray() -Depth 6), $utf8)
        }
    }
    Save-Rows
    [IO.File]::WriteAllText((Join-Path $Out 'probe.json'), (ConvertTo-Json -InputObject $results -Depth 8), $utf8)
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') | Out-Null

if ($Publish -and $videos.Count -gt 0 -and $videos[0].stop.file -and (Test-Path -LiteralPath $videos[0].stop.file)) {
    $sha = (& git -C $Repo rev-parse --short HEAD)
    $env:PYTHONIOENCODING = 'utf-8'
    $title = "authlean 实机探针：权威窗口基线、最小化、隐藏静音与极小窗口对比（战斗房 + 片尾）"
    $desc = "D078/D079 阶段一实机测量（tools/trio/live-authlean-probe.ps1，运行目录 $(Split-Path $Out -Leaf)）。在 F_Combat01 战斗房与 EndCredits01 片尾滚动两个场景下对比权威窗口在正常可见、Win32 最小化、隐藏静音与极小窗口四种形态下的帧率、帧时间分布、tick 率、游戏时钟/墙钟比、RTT 与访客误差，并确认测后恢复正常平铺。"
    & python $PublishPy --video $videos[0].stop.file --title $title --desc $desc --task authlean --key 'authlean/probe' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha
}
