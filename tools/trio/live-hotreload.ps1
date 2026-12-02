# Test-only live readback: a hot reload of the guest frame pipeline (audit B #8,
# src/client/guest.lua) takes effect without a restart (docs/trio.md, docs/guest-view.md).
# Run it while holding the trio lock (trio reload --owner <owner> from the same
# shell, as tools/trio/live-purge.ps1 does):
#   pre-state: both guests joined, their view-status.txt (config.diagnostics)
#              reports guestPipeline generation=G; the instances' PIDs;
#   action:    src/client/guest.lua edited (one more field on its status line)
#              -> trio reload --owner <owner> (only the changed file is written);
#   post-state (polled, D053): both guests report the new field and
#              generation > G, the same PIDs (no restart), both seats still
#              connected and joined; seat 2 still moves (trio input + wait idle).
# The source edit is reverted afterwards. The whole step is recorded (D042).
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [Parameter(Mandatory)][string]$Owner, [string]$Expect = '60m',
    [string]$Label = 'hotreload')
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
function Trio([string[]]$Words) {
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Words 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    Note ("``trio $($Words -join ' ')``  exit=$code`n``````json`n$($text.Trim())`n``````")
    if ($code) { throw "trio $($Words -join ' ') failed: $text" }
    try { return $text | ConvertFrom-Json } catch { return $text }
}
$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
function Pipeline([string]$Guest) {
    $path = "$package\$Guest\profile\Hades2Together\view-status.txt"
    $text = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) } else { '' }
    $line = @($text -split "`r?`n" | Where-Object { $_ -cmatch '\AguestPipeline ' })[0]
    $connection = @($text -split "`r?`n" | Where-Object { $_ -cmatch '\Aconnection=' })[0]
    return [ordered]@{ line = $line; connection = $connection
        generation = if ($line -cmatch 'generation=(\d+)') { [int]$Matches[1] } else { -1 } }
}
function Pids($Status) { return [ordered]@{ server = $Status.instances.server.pid; guest1 = $Status.instances.guest1.pid; guest2 = $Status.instances.guest2.pid } }

$source = "$Repo\src\client\guest.lua"
$original = [IO.File]::ReadAllText($source)
$marker = 'rev=hotreload-live'
$null = Trio @('record', 'start', $Label)
try {
    Note "`n## pre-state"
    $s0 = Trio @('status')
    $pid0 = Pids $s0
    $pre = [ordered]@{ guest1 = Pipeline 'guest1'; guest2 = Pipeline 'guest2' }
    Note "pids: $($pid0 | ConvertTo-Json -Compress)"
    foreach ($g in 'guest1', 'guest2') {
        Note "$g`: $($pre[$g].line) | $($pre[$g].connection)"
        if ($pre[$g].generation -lt 0) { Fail "pre: $g has no guestPipeline line (diagnostics off or old code)" }
        if ($pre[$g].line -cmatch [regex]::Escape($marker)) { Fail "pre: $g already reports $marker" }
    }

    Note "`n## action: edit src/client/guest.lua, trio reload (no restart)"
    $edited = $original.Replace('("guestPipeline generation=%s migrations=%d")', ('("guestPipeline generation=%s migrations=%d ' + $marker + '")'))
    if ($edited -ceq $original) { throw 'the guest pipeline status format was not found in src/client/guest.lua' }
    [IO.File]::WriteAllText($source, $edited, $utf8)
    $reload = Trio @('reload', '--owner', $Owner, '--expect', $Expect)
    Note "reload state=$($reload.state) written.guest1=$($reload.written.guest1 -join ',') written.server=$($reload.written.server -join ',')"

    Note "`n## post-state (polled)"
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        Start-Sleep -Milliseconds 250
        $post = [ordered]@{ guest1 = Pipeline 'guest1'; guest2 = Pipeline 'guest2' }
        $seen = ($post.guest1.line -cmatch [regex]::Escape($marker)) -and ($post.guest2.line -cmatch [regex]::Escape($marker))
    } while (!$seen -and [DateTime]::UtcNow -lt $deadline)
    foreach ($g in 'guest1', 'guest2') {
        Note "$g`: $($post[$g].line) | $($post[$g].connection)"
        if ($post[$g].line -cnotmatch [regex]::Escape($marker)) { Fail "post: $g does not run the edited guest pipeline" }
        if ($post[$g].generation -le $pre[$g].generation) { Fail "post: $g generation did not advance ($($pre[$g].generation) -> $($post[$g].generation))" }
        if ($post[$g].connection -cnotmatch 'connection=joined') { Fail "post: $g is not joined ($($post[$g].connection))" }
    }
    $s1 = Trio @('status')
    $pid1 = Pids $s1
    Note "pids after: $($pid1 | ConvertTo-Json -Compress)"
    foreach ($k in 'server', 'guest1', 'guest2') { if ($pid1[$k] -ne $pid0[$k]) { Fail "post: $k restarted ($($pid0[$k]) -> $($pid1[$k]))" } }
    # The edited pipeline still drives the seat: one move, then idle (D053 wait).
    $null = Trio @('input', '2', '1', '0', '1')
    $null = Trio @('wait', 'idle', '2', '--timeout', '30')
} finally {
    [IO.File]::WriteAllText($source, $original, $utf8)
    try { $null = Trio @('record', 'stop') } catch { Note "record stop failed: $_" }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall hot reload checks passed"
