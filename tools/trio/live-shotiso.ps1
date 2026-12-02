# Test-only live readback of the D040 screenshot guard (shotiso, docs/trio.md,
# real Saved Games guard). Run it inside the lock:
#   h2t.ps1 trio run --owner shotiso --expect 15m --cmd "& .\tools\trio\live-shotiso.ps1 -Out <dir>"
# Per instance (server, then guest1): pre-state = guard armed, no refusal yet,
# real Saved Games\Hades II snapshot; action = trio fault <x> scripterror (one
# stock script error through the engine's own thread resume, the path that
# used to leave screenshots); post-state = polled `trio shots` until the
# engine logged the bug report: refused +1, written 0, and the real folder
# unchanged. Both instances stop afterwards (loader fatal error box); trio
# run's end health check restarts them and compares the real folder again.
# The whole run is recorded (D042).
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Label = 'shotiso', [string[]]$Targets = @('server', '1'))
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$isolation = (Resolve-Path "$PSScriptRoot\..\trace\isolation.py").Path
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.jsonl"
$script:LastText = $null
function Step([string]$Name, [string[]]$Arguments) {
    $began = [DateTime]::UtcNow
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $row = [ordered]@{ step = $Name; args = ($Arguments -join ' '); code = $code; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; at = $began.ToString('o') }
    [IO.File]::AppendAllText($log, (($row | ConvertTo-Json -Compress) + "`n"))
    [IO.File]::WriteAllText("$Out\$Name.json", $text)
    $script:LastText = $text
    Write-Output ("{0,-24} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
}
function Json { return $script:LastText | ConvertFrom-Json }
$checks = [System.Collections.Generic.List[object]]::new()
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    $checks.Add([ordered]@{ check = $Name; ok = $Ok; detail = $Detail })
    Write-Output ("CHECK {0,-44} {1} {2}" -f $Name, $(if ($Ok) { 'ok' } else { 'FAIL' }), $Detail)
}
function Snapshot([string]$Name) {
    $ErrorActionPreference = 'Continue'
    $text = (& python -I $isolation snapshot "$Out\saved-$Name.json" $Name 2>&1 | ForEach-Object { "$_" }) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "snapshot $Name failed: $text" }
    return "$Out\saved-$Name.json"
}
function CompareSaved([string]$A, [string]$B, [string]$Name) {
    $ErrorActionPreference = 'Continue'
    $text = (& python -I $isolation compare $A $B 2>&1 | ForEach-Object { "$_" }) -join "`n"
    [IO.File]::WriteAllText("$Out\compare-$Name.json", $text)
    return ($text | ConvertFrom-Json).roots.savedGames
}

$recording = $false
try {
    Step 'status-before' @('status')
    Step 'record-start' @('record', 'start', $Label); $recording = $true
    Step 'shots-pre' @('shots')
    $pre = Json
    foreach ($name in 'server', 'guest1', 'guest2') {
        $row = $pre.$name
        Check "pre: $name guard armed" ("$($row.shotGuard)" -ceq 'armed:patched') "shotGuard=$($row.shotGuard)"
        Check "pre: $name nothing refused or written yet" ($row.refused -eq 0 -and $row.written -eq 0) "refused=$($row.refused) written=$($row.written) scriptErrors=$($row.scriptErrors)"
    }
    $first = Snapshot 'pre'
    foreach ($target in $Targets) {
        $name = if ($target -ceq 'server') { 'server' } else { "guest$target" }
        $before = Snapshot "$name-before"
        Step "$name-fault" @('fault', $target, 'scripterror')
        Check "$name fault scheduled" ("$((Json).fault)" -cmatch 'ok|OK') "$((Json).fault)"
        # Polled post-state: the engine's bug report line (refused or written) appears.
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        $i = 0
        do {
            $i++
            Step "$name-shots$i" @('shots')
            $row = (Json).$name
            if ($row.refused -ge 1 -or $row.written -ge 1) { break }
            Start-Sleep -Milliseconds 500
        } while ([DateTime]::UtcNow -lt $deadline)
        Check "$name script error reached the engine" ($row.scriptErrors -ge 1) "scriptErrors=$($row.scriptErrors) polls=$i"
        Check "$name screenshot refused and counted" ($row.refused -eq 1 -and $row.written -eq 0) "refused=$($row.refused) written=$($row.written) paths=$($row.writtenPaths -join ';')"
        $after = Snapshot "$name-after"
        $cmp = CompareSaved $before $after $name
        Check "$name real Saved Games unchanged" ([bool]$cmp.equal) "files=$($cmp.files) added=$(@($cmp.added | ForEach-Object { $_.file }) -join ',') changed=$(@($cmp.changed | ForEach-Object { $_.file }) -join ',') dirsAdded=$($cmp.dirsAdded -join ',')"
    }
    Step 'shots-post' @('shots')
    $post = Json
    foreach ($name in 'server', 'guest1', 'guest2') {
        $row = $post.$name
        Check "post: $name no screenshot written" ($row.written -eq 0) "shotGuard=$($row.shotGuard) refused=$($row.refused) written=$($row.written) scriptErrors=$($row.scriptErrors)"
    }
    $cmp = CompareSaved $first (Snapshot 'post') 'whole'
    Check 'whole run: real Saved Games unchanged' ([bool]$cmp.equal) "path=$($cmp.path) files=$($cmp.files) screenshots=$($cmp.screenshots -join ',')"
} finally {
    if ($recording) { try { Step 'record-stop' @('record', 'stop') } catch { Write-Output "record stop failed: $_" } }
    [IO.File]::WriteAllText("$Out\checks.json", ($checks | ConvertTo-Json -Depth 4))
}
$failed = @($checks | Where-Object { !$_.ok })
Write-Output "checks: $($checks.Count - $failed.Count)/$($checks.Count) ok"
if ($failed.Count) { exit 1 }
