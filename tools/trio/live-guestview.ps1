# Test-only live readback: the guest view pipeline draws on both guests after a
# cold start and across a hot reload (purge-1 fix: every guest view frame
# raised "Optional has no value", no puppet drawn; docs/guest-view.md).
# Takes the lock with a multi-step hold (trio reload --owner, held by this
# script's process), then, each phase recorded (D042):
#   coldstart  trio stop + trio recover on the synced code, seats rejoin;
#   hotreload  src/client/guest.lua edited (marker on its status line) ->
#              trio reload: same PIDs, guestPipeline generation advances;
#              the edit is reverted and reloaded at the end.
# Per phase, read back from both guests' view-status.txt (config.diagnostics),
# after both seats move and come to rest (trio input + wait idle):
#   puppets count > 0, view played > 0 and advancing (presentation events), viewGuard errors delta 0
#   (cold start: from 0, fresh processes; hot reload: from before the reload),
#   no viewError line, ownSeat errNow below its snap threshold, and no new
#   "guest view" warning in the guest log.
#   powershell -File tools\trio\live-guestview.ps1 -Out <dir> [-Owner purge1-fix]
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Owner = 'purge1-fix', [string]$Expect = '40m', [int]$Wait = 3600,
    [string]$Label = 'guestview')
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$h2t = "$Repo\tools\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\live.md"
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText($log, "# $Label $(Get-Date -Format s)`n", $utf8)
function Note([string]$Text) { [IO.File]::AppendAllText($log, "$Text`n", $utf8); Write-Host $Text }
$script:failures = @()
function Fail([string]$Why) { Note "**FAIL** $Why"; $script:failures += $Why }
# A child process: the lock taken by trio reload --owner is held by this script.
function Trio([string[]]$Words) {
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Words 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $shown = if ($text.Length -gt 3000) { $text.Substring(0, 3000) + ' ...' } else { $text }
    Note ("``trio $($Words -join ' ')``  exit=$code`n``````json`n$($shown.Trim())`n``````")
    if ($code) { throw "trio $($Words -join ' ') failed: $shown" }
    try { return $text | ConvertFrom-Json } catch { return $text }
}
$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
$guests = @('guest1', 'guest2')
function StatusPath([string]$Guest) { return "$package\$Guest\profile\Hades2Together\view-status.txt" }

function Sample([string]$Guest) {
    $path = StatusPath $Guest
    $text = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) } else { '' }
    $lines = @($text -split "`r?`n")
    function Line([string]$Prefix) { return @($lines | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0] }
    function Num([string]$Text, [string]$Name) {
        if ($Text -and $Text -cmatch "(?:\A| )$Name=(-?[0-9.]+)") { return [double]$Matches[1] }
        return $null
    }
    $view, $guard, $puppets, $own = (Line 'view rate='), (Line 'viewGuard '), (Line 'puppets count='), (Line 'ownSeat ')
    return [ordered]@{
        guest = $Guest
        written = if (Test-Path -LiteralPath $path) { (Get-Item -LiteralPath $path).LastWriteTimeUtc } else { $null }
        connection = Line 'connection='
        pipeline = Line 'guestPipeline '
        generation = Num (Line 'guestPipeline ') 'generation'
        played = Num $view 'played'
        errors = Num $guard 'errors'
        puppets = Num $puppets 'count'
        errNow = Num $own 'errNow'
        errMedian = Num $own 'errMedian'
        errP95 = Num $own 'errP95'
        threshold = Num $own 'threshold'
        viewError = Line 'viewError='
        viewLine = $view; guardLine = $guard; puppetLine = $puppets
        ownLine = if ($own -and $own.Length -gt 260) { $own.Substring(0, 260) } else { $own }
    }
}
function Show($S) {
    Note "- $($S.guest): $($S.connection) | $($S.pipeline)"
    Note "  - played=$($S.played) viewGuard.errors=$($S.errors) puppets=$($S.puppets) errNow=$($S.errNow) errMedian=$($S.errMedian) errP95=$($S.errP95) threshold=$($S.threshold)"
    Note "  - ``$($S.viewLine)``"
    Note "  - ``$($S.guardLine)``"
    Note "  - ``$($S.puppetLine)``"
    Note "  - ``$($S.ownLine)``"
    if ($S.viewError) { Note "  - ``$($S.viewError)``" }
}
# "guest view" warnings in the newest guest log (Hell2Modding LogOutput.log*).
function ViewWarnings([string]$Guest) {
    $file = Get-ChildItem -LiteralPath "$package\$Guest\Ship\ReturnOfModding" -Filter 'LogOutput.log*' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if (!$file) { return [ordered]@{ file = $null; count = 0; optional = 0 } }
    # The running game holds the log open for writing: read it shared.
    $stream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $text = (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
    return [ordered]@{ file = $file.FullName
        count = ([regex]::Matches($text, '\[Hades2Together\] guest view')).Count
        optional = ([regex]::Matches($text, 'Optional has no value')).Count }
}
# Waits until both guests write a fresh, joined status with puppets drawn
# (view played counts presentation events: an idle room may have none yet).
function WaitDrawing([DateTime]$Since, [int]$Seconds) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        Start-Sleep -Milliseconds 500
        $all = @($guests | ForEach-Object { Sample $_ })
        $ready = @($all | Where-Object { $_.written -and $_.written -gt $Since -and $_.connection -cmatch 'connection=joined' -and $_.puppets -gt 0 }).Count -eq $guests.Count
    } while (!$ready -and [DateTime]::UtcNow -lt $deadline)
    return $all
}
function Pids($Status) { return [ordered]@{ server = $Status.instances.server.pid; guest1 = $Status.instances.guest1.pid; guest2 = $Status.instances.guest2.pid } }

# One phase's checks: both seats move and rest, then the status is read again.
function CheckView([string]$Phase, $Before, $Logs, [bool]$FromZero) {
    Note "`n### $Phase`: before the moves"
    foreach ($s in $Before) { Show $s }
    # Moves and an attack: hero clips and effects the peers' views play.
    $null = Trio @('input', '1', '1', '0', '1.5', 'Attack1')
    $null = Trio @('input', '2', '-1', '0', '1.5', 'Attack1')
    $null = Trio @('wait', 'idle', '1', '--timeout', '30')
    $null = Trio @('wait', 'idle', '2', '--timeout', '30')
    Start-Sleep -Seconds 2
    Note "`n### $Phase`: after the moves (at rest)"
    $after = @($guests | ForEach-Object { Sample $_ })
    foreach ($s in $after) { Show $s }
    for ($i = 0; $i -lt $guests.Count; $i++) {
        $g, $a, $b = $guests[$i], $after[$i], $Before[$i]
        if ($a.connection -cnotmatch 'connection=joined') { Fail "$Phase`: $g is not joined ($($a.connection))" }
        if (!($a.puppets -gt 0)) { Fail "$Phase`: $g puppets count=$($a.puppets)" }
        if (!($a.played -gt 0)) { Fail "$Phase`: $g view played=$($a.played)" }
        if (!($a.played -gt $b.played)) { Fail "$Phase`: $g view played did not advance ($($b.played) -> $($a.played))" }
        if ($null -eq $a.errors -or $null -eq $b.errors) { Fail "$Phase`: $g has no viewGuard errors field" }
        elseif ($a.errors -ne $b.errors) { Fail "$Phase`: $g viewGuard errors $($b.errors) -> $($a.errors)" }
        if ($FromZero -and $a.errors -ne 0) { Fail "$Phase`: $g viewGuard errors=$($a.errors) since the cold start" }
        if ($a.viewError) { Fail "$Phase`: $g $($a.viewError)" }
        if ($null -eq $a.errNow -or $null -eq $a.threshold) { Fail "$Phase`: $g has no ownSeat errNow/threshold" }
        elseif ($a.errNow -ge $a.threshold) { Fail "$Phase`: $g ownSeat errNow=$($a.errNow) >= threshold $($a.threshold)" }
        $w = ViewWarnings $g
        Note "- $g log $($w.file): guest view warnings $($Logs[$g].count) -> $($w.count), 'Optional has no value' $($Logs[$g].optional) -> $($w.optional)"
        if ($w.file -ceq $Logs[$g].file -and ($w.count -ne $Logs[$g].count -or $w.optional -ne $Logs[$g].optional)) { Fail "$Phase`: $g logged new guest view warnings" }
        if ($w.file -cne $Logs[$g].file -and ($w.count -or $w.optional)) { Fail "$Phase`: $g new log has guest view warnings" }
    }
    return $after
}

$source = "$Repo\src\client\guest.lua"
$original = [IO.File]::ReadAllText($source)
$marker = 'rev=guestview-live'
$recording = $false
$null = Trio @('reload', '--owner', $Owner, '--expect', $Expect, '--wait', "$Wait")
try {
    $null = Trio @('status')

    Note "`n## coldstart: trio stop + trio recover"
    $null = Trio @('stop')
    foreach ($g in $guests) { Remove-Item -LiteralPath (StatusPath $g) -Force -ErrorAction SilentlyContinue }
    $logs0 = @{}; foreach ($g in $guests) { $logs0[$g] = ViewWarnings $g }
    $since = [DateTime]::UtcNow
    $null = Trio @('recover')
    $null = Trio @('record', 'start', "$Label-coldstart"); $recording = $true
    $first = WaitDrawing $since 90
    $logs1 = @{}; foreach ($g in $guests) { $logs1[$g] = ViewWarnings $g }
    # The fresh processes write new logs: any guest view warning there counts.
    foreach ($g in $guests) { if ($logs1[$g].file -cne $logs0[$g].file) { $logs1[$g] = [ordered]@{ file = $logs1[$g].file; count = 0; optional = 0 } } }
    foreach ($g in $guests) { $logs0[$g] = $logs1[$g] }
    $null = CheckView 'coldstart' $first $logs0 $true
    $null = Trio @('record', 'stop'); $recording = $false

    Note "`n## hotreload: edit src/client/guest.lua, trio reload (no restart)"
    $null = Trio @('record', 'start', "$Label-hotreload"); $recording = $true
    $pid0 = Pids (Trio @('status'))
    $pre = @($guests | ForEach-Object { Sample $_ })
    $logs2 = @{}; foreach ($g in $guests) { $logs2[$g] = ViewWarnings $g }
    $edited = $original.Replace('("guestPipeline generation=%s migrations=%d")', ('("guestPipeline generation=%s migrations=%d ' + $marker + '")'))
    if ($edited -ceq $original) { throw 'the guest pipeline status format was not found in src/client/guest.lua' }
    [IO.File]::WriteAllText($source, $edited, $utf8)
    $reload = Trio @('reload', '--owner', $Owner, '--expect', $Expect)
    Note "reload state=$($reload.state) written.guest1=$($reload.written.guest1 -join ',')"
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        Start-Sleep -Milliseconds 250
        $post = @($guests | ForEach-Object { Sample $_ })
        $seen = @($post | Where-Object { $_.pipeline -cmatch [regex]::Escape($marker) }).Count -eq $guests.Count
    } while (!$seen -and [DateTime]::UtcNow -lt $deadline)
    for ($i = 0; $i -lt $guests.Count; $i++) {
        if ($post[$i].pipeline -cnotmatch [regex]::Escape($marker)) { Fail "hotreload: $($guests[$i]) does not run the edited guest pipeline" }
        if (!($post[$i].generation -gt $pre[$i].generation)) { Fail "hotreload: $($guests[$i]) generation $($pre[$i].generation) -> $($post[$i].generation)" }
    }
    $pid1 = Pids (Trio @('status'))
    Note "pids $($pid0 | ConvertTo-Json -Compress) -> $($pid1 | ConvertTo-Json -Compress)"
    foreach ($k in 'server', 'guest1', 'guest2') { if ($pid1[$k] -ne $pid0[$k]) { Fail "hotreload: $k restarted ($($pid0[$k]) -> $($pid1[$k]))" } }
    # viewGuard errors and log warnings count from before the reload.
    $null = CheckView 'hotreload' $pre $logs2 $false
    $null = Trio @('record', 'stop'); $recording = $false
} finally {
    [IO.File]::WriteAllText($source, $original, $utf8)
    if ($recording) { try { $null = Trio @('record', 'stop') } catch { Note "record stop failed: $_" } }
    # The running code returns to the checkout (the marker removed).
    try { $null = Trio @('reload', '--owner', $Owner, '--expect', $Expect) } catch { Note "final reload failed: $_" }
    try { $null = Trio @('reset', 'safe') } catch { Note "final reset failed: $_" }
    try { $null = Trio @('release', '--owner', $Owner) } catch { Note "release failed: $_" }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall guest view checks passed"
