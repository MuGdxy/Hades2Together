# Live readback of the trio pool (D082, docs/trio.md "several trios"), run inside
#   h2t.ps1 trio run --owner multitrio --expect 10m --wait 1800 --trio 1 --cmd "& .\tools\trio\live-pool.ps1 -Out <dir> -Setup <exe>"
# Pre-state: the main set held by this run (so a second owner needs another set).
# Actions, one each, with readbacks: trio pool status; trio pool add (the guard
# decides: refused -> nothing starts, the numbers are read back; allowed -> set 2
# is prepared and started); a second owner's trio run without --trio (placed by
# the pool: refused naming the holder and the guard, or placed on set 2).
param([Parameter(Mandatory)][string]$Out, [Parameter(Mandatory)][string]$Setup)
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$rows = New-Object Collections.Generic.List[object]
function Trio([string[]]$Words, [switch]$Unpinned) {
    $saved = $env:H2T_TRIO_ROOT
    if ($Unpinned) { $env:H2T_TRIO_ROOT = '' }
    try {
        $ErrorActionPreference = 'Continue'
        $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Words 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $code = $LASTEXITCODE
    } finally { $env:H2T_TRIO_ROOT = $saved }
    $json = $null
    $i = $text.IndexOf('{')
    if ($i -ge 0) { try { $json = $text.Substring($i) | ConvertFrom-Json } catch { } }
    return [pscustomobject]@{ code = $code; text = $text; json = $json }
}
function Row([string]$Test, [string]$Pre, [string]$Action, [string]$Post, [bool]$Ok) {
    $rows.Add([ordered]@{ test = $Test; pre = $Pre; action = $Action; post = $Post; ok = $Ok })
    Write-Output "$(if ($Ok) { 'ok  ' } else { 'FAIL' }) $Test :: $Post"
}
function Games { return @(Get-Process Hades2 -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Id)" }) }
function Format-Guard($g) {
    return (@($g.resources.PSObject.Properties | Where-Object { $_.Value.capacity } | ForEach-Object {
        $v = $_.Value; "$($_.Name) capacity=$($v.capacity)$($v.unit) other=$($v.otherUse) project=$($v.project) perSet=$($v.perSet) predicted=$($v.predicted) ($($v.predictedPercent)%) ok=$($v.ok)" }) -join '; ')
}

$rec = Trio @('record', 'start', 'multitrio-pool')
Write-Output "record start: $($rec.code)"
try {
    $status = Trio @('pool', 'status')
    $status.text | Set-Content "$Out\pool-status.json" -Encoding utf8
    $sets = @($status.json.sets)
    Row 'pool status' 'main set held by this run' 'trio pool status' "sets=$($sets.Count) trio1=$($sets[0].state) holder=$($sets[0].lock.owner); guard allowed=$($status.json.guard.allowed); $(Format-Guard $status.json.guard)" ($status.code -eq 0 -and $sets[0].lock.owner -ceq 'multitrio')

    $before = Games
    $prepared = Test-Path "$($status.json.base)-2\package\trio.json"
    $add = Trio @('pool', 'add', '--setup', $Setup)
    $add.text | Set-Content "$Out\pool-add.json" -Encoding utf8
    $after = Games
    if ($add.json.started -eq $false) {
        Row 'guard refuses set 2' "Hades II running: $($before.Count); set 2 prepared=$prepared" 'trio pool add --setup <Setup.exe>' "started=false; $($add.json.refused); games after=$($after.Count); set 2 prepared=$(Test-Path "$($status.json.base)-2\package\trio.json")" ($after.Count -eq $before.Count -and !$add.json.guard.allowed)
    } else {
        Row 'guard allows set 2' "Hades II running: $($before.Count)" 'trio pool add --setup <Setup.exe>' "started=$($add.json.started) trio=$($add.json.trio) games after=$($after.Count); $(Format-Guard $add.json.guard)" ($add.code -eq 0 -and $after.Count -eq $before.Count + 3)
    }

    $second = Trio @('run', '--owner', 'multitrio-b', '--expect', '5m', '--cmd', '.\tools\h2t.ps1 trio pool status | Out-Null') -Unpinned
    $second.text | Set-Content "$Out\second-run.txt" -Encoding utf8
    $flat = $second.text -replace '\s+', ' '
    if ($second.code -eq 0) {
        Row 'second owner placed' 'set 1 held by multitrio' 'trio run --owner multitrio-b (no --trio)' "trio=$($second.json.trio) placed=$($second.json.placed) released=$($second.json.released)" ($second.json.trio -ne 1)
    } else {
        $m = [regex]::Match($flat, 'trio is held by .*')
        Row 'second owner refused' 'set 1 held by multitrio; set 2 not running' 'trio run --owner multitrio-b (no --trio)' $m.Value.Substring(0, [Math]::Min(600, $m.Value.Length)) ($flat -cmatch 'trio is held by multitrio' -and ($flat -cmatch 'resource guard refuses' -or $add.json.started))
    }
    $events = Get-Content "$($status.json.base)\pool-events.txt" -Tail 5 -ErrorAction SilentlyContinue
    Row 'pool-events.txt' '-' 'read' (($events | Select-Object -Last 3) -join ' | ') ([bool]$events)
} finally {
    $stop = Trio @('record', 'stop')
    $stop.text | Set-Content "$Out\record-stop.json" -Encoding utf8
    Write-Output "record: $($stop.json.file) duration=$($stop.json.duration)"
    $rows | ConvertTo-Json -Depth 4 | Set-Content "$Out\readbacks.json" -Encoding utf8
}
if (@($rows | Where-Object { !$_.ok }).Count) { exit 1 }
