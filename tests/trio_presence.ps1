# Offline test of the trio presence readback (D080, tools/trio/presence.ps1 and
# the `presence` condition of tools/trio/wait.ps1). No game: the server's
# status.txt is written by the test; the live side is tools/trio/live-presence.ps1.
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
$failures = New-Object Collections.Generic.List[string]
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else { Write-Output "FAIL $What"; $failures.Add($What) }
}
function Fails([scriptblock]$Block, [string]$Pattern) {
    try { & $Block; return $false } catch { return $_.Exception.Message -match $Pattern }
}

$store = Join-Path ([IO.Path]::GetTempPath()) ("h2t-trio-presence-" + [guid]::NewGuid().ToString('N'))
$package = "$store\package"
$profile = "$package\server\profile\Hades2Together"
$null = New-Item -ItemType Directory -Force $profile
[IO.File]::WriteAllText("$package\trio.json", (@{ Root = $package } | ConvertTo-Json))
$env:H2T_TRIO_ROOT = $store
$env:H2T_TRIO_REPO = $repo
. "$repo/tools/trio/trio.ps1"

function Write-Status([string]$Seat2State, [string]$Seat2Reason) {
    [IO.File]::WriteAllText("$profile\status.txt", @(
        'OK role=serve players=2 roster=1:Guest1:up 2:Guest2:up',
        'bodies map=F_Combat01 1:Guest1:ready 2:Guest2:ready representative=1 saveGuard refused=0',
        'presence seat=1 state=online reason=joined since=100.000 last=130.000 gap=0.050 maxGap=0.400 frames=600 transitions=1 trail=online:joined longGaps=none',
        "presence seat=2 state=$Seat2State reason=$Seat2Reason since=120.000 last=118.000 gap=12.000 maxGap=12.000 frames=400 transitions=3 trail=online:joined,suspect:heartbeat-timeout,$Seat2State`:$Seat2Reason longGaps=101.000:0.700",
        'presenceConfig suspect=3 offline=10 online=1'
    ) -join "`n")
}

try {
    Write-Status 'offline' 'heartbeat-timeout'
    $view = Invoke-TrioAction @('presence')
    Check ($view.seats.seat1.state -ceq 'online' -and $view.seats.seat2.state -ceq 'offline') 'trio presence reads every seat'
    Check ($view.seats.seat2.reason -ceq 'heartbeat-timeout' -and $view.seats.seat2.trail -cmatch 'suspect:heartbeat-timeout') 'reason and trail'
    Check ($view.config.suspect -ceq '3' -and $view.config.online -ceq '1' -and $view.representative -ceq '1') 'presenceConfig and the representative'
    $one = Invoke-TrioAction @('presence', '2')
    Check (@($one.seats.Keys).Count -eq 1 -and $one.seats.seat2.longGaps -ceq '101.000:0.700') 'trio presence <seat> reads that seat'
    Check (Fails { Invoke-TrioAction @('presence', '9') } 'Use trio presence') 'a bad seat is refused'

    $w = Invoke-TrioAction @('wait', 'presence', '2', 'offline/heartbeat-timeout', '--timeout', '2')
    Check ($w.met -and $w.value -cmatch 'state=offline reason=heartbeat-timeout') 'wait presence with a reason'
    $w = Invoke-TrioAction @('wait', 'presence', '1', 'online', '--timeout', '2')
    Check ($w.met) 'wait presence without a reason'
    Check (Fails { Invoke-TrioAction @('wait', 'presence', '2', 'offline/closed', '--timeout', '0.3') } 'presence seat=2 state=offline reason=heartbeat-timeout') 'another reason times out with the readback'
    Check (Fails { Invoke-TrioAction @('wait', 'presence', '2', 'gone', '--timeout', '1') } 'Use trio wait') 'unknown states are refused'

    Check (Fails { Invoke-TrioAction @('crash', '2', 'explode') } 'Use trio crash') 'crash modes are checked'
    Check (Fails { Invoke-TrioAction @('crash', '2', 'freeze') } 'not running') 'crash needs the running guest'
    Check ($script:TrioConfigKeys -contains 'presenceSuspectSeconds' -and $script:TrioConfigKeys -contains 'presenceOfflineSeconds') 'trio config set knows the presence timeouts'

    # trio reload and the resident state schema (src/reload.lua STATE_SCHEMA): a running copy that
    # refuses the synced files (its refused count rises) makes the reload restart the three instances
    # at once instead of timing out (the presence live runs 2-3: other builds hot reloaded onto
    # slots they could not read). The game side is scripted with the probe files.
    $info = [pscustomobject]@{ Root = $package; Endpoint = '127.0.0.1:27780' }
    foreach ($name in 'guest1', 'guest2') { $null = New-Item -ItemType Directory -Force "$package\$name\profile\Hades2Together" }
    function Write-Probes([int]$Refused, [int]$Reload, [string]$Build = 'old') {
        [IO.File]::WriteAllText("$profile\dual-fingerprint.txt", "fp probe=2 build=$Build reload=$Reload schema=aaaaaaaa refused=$Refused`n")
        foreach ($name in 'guest1', 'guest2') {
            [IO.File]::WriteAllText("$package\$name\profile\Hades2Together\dual-probe-state.txt", "connection=joined seat=1 reload=$Reload schema=aaaaaaaa refused=$Refused`n")
        }
    }
    $script:steps = @()
    function Get-TrioRepo { return $repo }
    function Get-DualBuild($Repo) { return 'new' }
    function Get-TrioGitFacts($Repo) { return @{ branch = 'test' } }
    function Get-DualLogLength($Info, $Name) { return 0 }
    function Get-DualLogTail($Info, $Name, $Offset) { return @() }
    function Get-DualPluginFiles { return @() }
    function Get-DualPluginPath($Info, $Name) { return "$store\plugin-$Name" }
    function Test-TrioRunning($Info) { return $true }
    function Test-DualCoordinatorChanged($Written) { return $false }
    function Stop-Trio($Info) { $script:steps += 'stop'; return 'stopped' }
    function Start-Trio($Info) { $script:steps += 'start'; return 'started' }
    function Get-TrioInfo { return $info }
    function Write-DualPluginFiles($Path, $Files) { if ($script:refuse) { Write-Probes 1 3 } else { Write-Probes 0 4 'new' }; return @('authority/server.lua') }

    Write-Probes 0 3; $script:refuse = $true
    # "At once" = the first readback ends the wait (counted, not timed: the reload's poll
    # pauses go through this stand-in, so a loaded machine cannot fail it).
    $script:pauses = 0
    function Start-Sleep { $script:pauses++ }
    try { $r = Invoke-TrioReload $info } finally { Remove-Item Function:\Start-Sleep }
    Check ($r.state -ceq 'restarted' -and ($script:steps -join ',') -ceq 'stop,start') "a refused hot reload restarts the instances ($($r.state), $($script:steps -join ','))"
    Check ($script:pauses -eq 1 -and $r.note -cmatch 'resident state schema') "at once (after $($script:pauses) readback pause), with the reason"
    Check ($r.refused.server -cmatch 'refused=1' -and $r.refused.guest1 -and $r.refused.guest2) 'the refusing instances are named'
    Write-Probes 0 3; $script:refuse = $false; $script:steps = @()
    $r = Invoke-TrioReload $info
    Check ($script:steps.Count -eq 0 -and $r.state -ceq 'reloaded') "an accepted hot reload does not restart ($($r.state))"
} finally {
    Remove-Item -LiteralPath $store -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "$($failures.Count) failure(s)"; exit 1 }
Write-Output 'trio_presence ok'
