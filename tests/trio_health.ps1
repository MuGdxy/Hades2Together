# Offline test of the trio health check (tools/trio/trio.ps1 Get-TrioUnhealthy,
# Repair-Trio, Invoke-TrioResetRecovering; lead after doorfid live run 1): trio
# run and trio reload --owner check the three after taking the lock and restart
# an unhealthy trio; a failed reset restarts and resets again; trio run always
# ends in reset safe, also after a failing command. No game: H2T_TRIO_FAKE_GAME=1
# with the stand-in files fake-health.txt (why the trio is unhealthy) and
# fake-reset-fail.txt (how many resets still fail); steps in fake-steps.txt.
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
$h2t = "$repo\tools\h2t.ps1"
$failures = New-Object Collections.Generic.List[string]
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else { Write-Output "FAIL $What"; $failures.Add($What) }
}

$store = Join-Path ([IO.Path]::GetTempPath()) ("h2t-trio-health-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $store
$env:H2T_TRIO_ROOT = $store
$env:H2T_TRIO_FAKE_GAME = '1'
$env:H2T_TRIO_FAKE_RELOAD_MS = '0'
$env:H2T_TRIO_NO_WATCH = '1'
$media = "$store\media"   # recording states of this test only (Stop-TrioRecording)
$env:H2T_MEDIA_ROOT = $media

function Invoke-Trio([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }
    $text = $output -join "`n"
    $json = $null
    $start = $text.IndexOf('{')
    if ($start -ge 0) { try { $json = $text.Substring($start) | ConvertFrom-Json } catch { } }
    return [pscustomobject]@{ code = $LASTEXITCODE; text = $text; json = $json }
}
function Steps { if (Test-Path "$store\fake-steps.txt") { return @(Get-Content "$store\fake-steps.txt") } else { return @() } }
function Reset-Steps { Remove-Item "$store\fake-steps.txt", "$store\fake-health.txt", "$store\fake-reset-fail.txt" -ErrorAction SilentlyContinue }
function Set-Fake([string]$Health, [int]$ResetFails) {
    if ($Health) { [IO.File]::WriteAllText("$store\fake-health.txt", $Health) }
    [IO.File]::WriteAllText("$store\fake-reset-fail.txt", "$ResetFails")
}

try {
    # 1. Healthy trio: no recovery, the run ends in reset safe.
    Reset-Steps; Set-Fake '' 0
    $r = Invoke-Trio @('run', '--owner', 'h1', '--expect', '10m', '--cmd', 'exit 0')
    $steps = (Steps) -join ' | '
    Check ($r.code -eq 0 -and !$r.json.recovered) "healthy: no recovery ($steps)"
    Check ($steps -ceq 'take h1 | health ok | reset safe | health ok | reset safe | release h1') "healthy: take, check, reset, command, check, reset safe, release ($steps)"
    Check ($r.json.released -ceq 'reset safe') "healthy: released after reset safe ($($r.json.released))"

    # 2. Unhealthy at take (the server's game thread stopped): stop/start before anything else.
    Reset-Steps; Set-Fake 'server heartbeat 95 s old (game thread stopped)' 0
    $r = Invoke-Trio @('run', '--owner', 'h2', '--expect', '10m', '--cmd', 'exit 0')
    $steps = Steps
    Check ($r.code -eq 0) "unhealthy at take: the run goes on ($($r.code))"
    Check ($steps[1] -cmatch '\Ahealth server heartbeat' -and $steps[2] -cmatch '\Arecover server heartbeat' -and $steps[3] -ceq 'reset safe') "unhealthy at take: recover, then reset ($($steps -join ' | '))"
    Check (@($r.json.recovered)[0] -cmatch '\Astart: server heartbeat 95 s old') "readback recovered=start: <reason> ($($r.json.recovered))"

    # 3. The reset after taking times out (a reset left loading): recover and reset again.
    Reset-Steps; Set-Fake '' 1
    $r = Invoke-Trio @('run', '--owner', 'h3', '--expect', '10m', '--cmd', 'exit 0')
    $steps = (Steps) -join ' | '
    Check ($r.code -eq 0 -and $steps -cmatch 'reset safe \| recover start: reset safe failed: .*did not get ready.* \| reset safe') "a failed reset recovers and resets again ($steps)"
    Check (@($r.json.recovered)[0] -cmatch '\Astart: reset safe failed') "readback names the failed reset ($($r.json.recovered))"

    # 4. The command leaves the trio broken (e.g. a stock script error): the end restarts and resets safe.
    Reset-Steps; Set-Fake '' 0
    $broken = "Set-Content -LiteralPath '$store\fake-health.txt' -Value 'server not running'; exit 4"
    $r = Invoke-Trio @('run', '--owner', 'h4', '--expect', '10m', '--cmd', $broken)
    $steps = (Steps) -join ' | '
    Check ($r.code -eq 4) "broken by the command: its exit code is kept ($($r.code))"
    Check ($steps -cmatch 'health server not running \| recover server not running \| reset safe \| release h4\z') "broken by the command: recover, reset safe, release ($steps)"
    Check (@($r.json.recovered) -cmatch '\Aend: server not running' -and $r.json.released -ceq 'reset safe') "readback recovered=end: <reason>, released=reset safe ($($r.json.recovered); $($r.json.released))"
    Check (!(Test-Path "$store\lock.json")) 'broken by the command: lock released'

    # 5. A throwing command, then the end reset fails once: still reset safe and released.
    Reset-Steps; Set-Fake '' 0
    $r = Invoke-Trio @('run', '--owner', 'h5', '--expect', '10m', '--cmd', "Set-Content -LiteralPath '$store\fake-reset-fail.txt' -Value 1; throw 'boom'")
    $steps = (Steps) -join ' | '
    Check ($r.code -ne 0 -and $steps -cmatch 'reset safe \| recover end: reset safe failed: .* \| reset safe \| release h5\z') "throwing command + failing end reset: recover, reset safe, release ($steps)"
    Check (!(Test-Path "$store\lock.json")) 'throwing command: lock released'

    # 6. Two failing resets in a row: the run reports it and still releases the lock.
    Reset-Steps; Set-Fake '' 0
    $r = Invoke-Trio @('run', '--owner', 'h6', '--expect', '10m', '--cmd', "Set-Content -LiteralPath '$store\fake-reset-fail.txt' -Value 2; exit 0")
    Check ($r.text -cmatch 'releaseError' -and !(Test-Path "$store\lock.json")) "end reset fails twice: releaseError reported, lock released ($(((Steps) -join ' | ')))"

    # 7. trio reload --owner: an unhealthy trio is restarted at take, reset safe after the reload.
    Reset-Steps; Set-Fake 'guest2 not at seat 2' 0
    $r = Invoke-Trio @('reload', '--owner', 'h7', '--expect', '10m')
    $steps = (Steps) -join ' | '
    Check ($r.code -eq 0 -and $steps -cmatch '\Ahealth guest2 not at seat 2 \| recover guest2 not at seat 2 \| reload h7 \d+ \| reset safe\z') "reload --owner: check, recover, reload, reset safe ($steps)"
    Check (@($r.json.recovered)[0] -cmatch '\Atake: guest2 not at seat 2') "reload readback recovered=take: <reason> ($($r.json.recovered))"
    $null = Invoke-Trio @('release', '--owner', 'h7')
    # Healthy reload: no reset added.
    Reset-Steps; Set-Fake '' 0
    $r = Invoke-Trio @('reload', '--owner', 'h8', '--expect', '10m')
    $steps = (Steps) -join ' | '
    Check ($r.code -eq 0 -and $steps -cmatch '\Ahealth ok \| reload h8 \d+\z') "healthy reload: check and reload only ($steps)"
    $null = Invoke-Trio @('release', '--owner', 'h8')

    # 8. Recording life (lead, multitrio): a recording left by an earlier hold is stale at the take.
    $null = New-Item -ItemType Directory -Path $media -Force
    $rec = "$media\record-state.json"
    Reset-Steps; Set-Fake '' 0
    [IO.File]::WriteAllText($rec, '{"recording":true,"label":"dialog-effect","startedAt":"2026-12-02T11:49:50+01:00","lockToken":"0ld0ld"}')
    $r = Invoke-Trio @('run', '--owner', 'h9', '--expect', '10m', '--cmd', 'exit 0')
    $steps = (Steps) -join ' | '
    Check ($r.code -eq 0 -and $steps -cmatch '\Atake h9 \| health ok \| record stop dialog-effect \(stale\) \| reset safe') "stale recording stopped right after the take ($steps)"
    Check ([bool](@($r.json.recovered) -cmatch '\Astart: record-stale: label=dialog-effect .*token=0ld0ld stopped')) "readback recovered=record-stale ($($r.json.recovered))"
    Check (!((Get-Content -Raw $rec) | ConvertFrom-Json).recording) 'the state is no longer recording'
    # A recording this run started (its lock token) and did not stop ends with the run, also when the command fails.
    Reset-Steps; Set-Fake '' 0
    # The command starts a recording under this run's lock (as trio record start writes lockToken), then fails.
    Set-Content -LiteralPath "$store\mkrec.ps1" -Value @'
param($Store, $Rec)
$l = Get-Content -Raw "$Store\lock.json" | ConvertFrom-Json
[IO.File]::WriteAllText($Rec, (@{ recording = $true; label = 'mine'; lockToken = $l.token } | ConvertTo-Json -Compress))
exit 5
'@
    $startRec = "& '$store\mkrec.ps1' -Store '$store' -Rec '$rec'"
    $r = Invoke-Trio @('run', '--owner', 'h10', '--expect', '10m', '--cmd', $startRec)
    $steps = (Steps) -join ' | '
    Check ($r.code -ne 0 -and $steps -cmatch 'record stop mine \(own\) \| health ok \| reset safe \| release h10\z') "own recording stopped at the end of a failing run (code $($r.code): $steps)"
    Check ($r.json.recordStopped -cmatch '\Alabel=mine' -and !$r.json.recovered) "readback recordStopped, no recovery ($($r.json.recordStopped))"
    # Not recording: nothing to stop.
    Reset-Steps; Set-Fake '' 0
    $r = Invoke-Trio @('run', '--owner', 'h11', '--expect', '10m', '--cmd', 'exit 0')
    Check (((Steps) -join ' | ') -cnotmatch 'record stop') 'no recording: no stop'
    # reload --owner takes check too.
    [IO.File]::WriteAllText($rec, '{"recording":true,"label":"left","lockToken":null}')
    Reset-Steps; Set-Fake '' 0
    $r = Invoke-Trio @('reload', '--owner', 'h12', '--expect', '10m')
    Check ((((Steps) -join ' | ') -cmatch 'record stop left \(stale\)') -and [bool](@($r.json.recovered) -cmatch '\Atake: record-stale: label=left')) "reload --owner take stops a stale recording ($(((Steps) -join ' | ')))"
    $null = Invoke-Trio @('release', '--owner', 'h12')
    # The real stop path (not the fake one) needs the recorder at trio.ps1's script scope (live reclife run 1: "Invoke-RecordPython is not recognized").
    $loaded = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ". '$repo\tools\trio\trio.ps1'; function Probe { [bool](Get-Command Invoke-RecordPython -ErrorAction SilentlyContinue) }; Probe"
    Check ("$loaded" -ceq 'True') "Invoke-RecordPython is visible to Stop-TrioRecording ($loaded)"
} finally {
    Remove-Item -LiteralPath $store -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "$($failures.Count) failure(s)"; exit 1 }
Write-Output 'trio_health ok'
