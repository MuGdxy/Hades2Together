# serialcheck live runs (D076, docs/research/serialcheck.md): the runtime execution trace on the
# authority (test package tools/testpkg/serialtrace.lua) around existing live transitions, then
# tools/research/serialcheck.py on it. Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner serialcheck --expect 30m --wait 1800 --cmd "& .\tools\trio\live-serialcheck.ps1 -Out <dir> [-Only S1,S2,S3] [-Publish]"
#
# Every item: pre-state by CLI (as the transition's own live script) -> `serialtrace on` -> the
# transition's action(s) -> `serialtrace dump` -> post-state readback + serialcheck (expected
# violation kinds). Each item is its own video (task serialcheck, key serialcheck/<item>).
#   S1 p2: two seats claim different gods (D047 P2, tools/seatctx/p2-live.ps1 T1/T2)
#      pre: seatctx on, god lock, Apollo room entered, Apollo met, env clear; trace on;
#      action: seat 1 claims an Apollo boon; (paused: CLI room change to a Zeus room, Zeus met,
#      env clear; resumed) seat 2 claims a Zeus boon, seat 1 another Zeus boon.
#      post: each seat holds its own boon; serialcheck: no violation.
#   S2 bossmp L2: Polyphemus grabs seat 2 (tools/trio/live-bossmp.ps1 -Only L2 -SerialTrace):
#      its own pre-state, action and readbacks; serialcheck: no violation.
#   S3 deliberate violation: S1's Zeus room (checkpoint), `serialtrace fault personal on` (the seat
#      context no longer swaps the personal partition); action: seat 2 claims its Zeus boon.
#      serialcheck must report out_of_bounds_write (seat 2's action wrote seat 1's personal keys).
param([string]$Out = "$env:TEMP\h2t-serialcheck-live", [string]$Label = 'serialcheck', [string[]]$Only = @(), [switch]$Publish)
. "$PSScriptRoot\..\seatctx\p4-common.ps1"

$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$Check = "$Repo\tools\research\serialcheck.py"
$script:rows = New-Object Collections.Generic.List[object]
$script:videos = [ordered]@{}
$zh = @{ S1 = '两席领不同神（p2）的运行时轨迹：冲突图无违例'; S2 = '波吕斐摩斯抓取席 2（bossmp L2）的运行时轨迹：冲突图无违例'
    S3 = '故意违例：关掉个人分区切换，检查器报越界写' }

function Want([string]$Item) { return $Only.Count -eq 0 -or $Only -ccontains $Item }
function TrioSoft([string[]]$Words) { try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null } }
function Check([string]$Item, [string]$What, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Note "ok   $Item $What | $Detail" } else { Fail "$Item $What | $Detail" }
    $script:rows.Add([ordered]@{ phase = $Item; edge = "$Item $What"; post = $Detail; ok = $Ok })
}
function StartRecord([string]$Item) {
    $r = TrioSoft @('record', 'start', "$Label-$Item")
    Check $Item 'recording started (D042)' ([bool]$r) "$(if ($r) { $r.file })"
}
function StopRecord([string]$Item) {
    $r = TrioSoft @('record', 'stop')
    if ($r -and $r.file) { $script:videos[$Item] = $r.file }
}
# serialcheck on one dumped trace dir: report, graph trace, violations; Check against the expected kinds.
function SerialCheck([string]$Item, [string]$Dir, [string]$Run, [string]$Text, [string]$Expect = '') {
    $traces = @(Get-ChildItem -LiteralPath $Dir -Filter 'serialtrace-*.json' | ForEach-Object { $_.FullName })
    $pyArgs = @($Check) + $traces + @('--run', $Run, '--label', $Text, '--trace-out', (Join-Path $Dir 'graph-trace.json'),
        '--violations-out', (Join-Path $Dir 'violations.json'), '--report', (Join-Path $Dir 'report.md'))
    if ($Expect) { $pyArgs += @('--expect', $Expect) }
    $ErrorActionPreference = 'Continue'
    $outText = (& python @pyArgs 2>&1 | Out-String).Trim()
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    Note "serialcheck $Run`: exit=$code $outText"
    if (Test-Path (Join-Path $Dir 'report.md')) { Note ([IO.File]::ReadAllText((Join-Path $Dir 'report.md'), $utf8)) }
    Check $Item "serialcheck: violation kinds = [$Expect]" ($code -eq 0) $outText
}
function TraceStatus([string]$Item) {
    $r = Trio @('serialtrace', 'status')
    Note "trace $Item`: $($r.serialtrace)"
    return $r.serialtrace
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }
try {
    if ((Want 'S1') -or (Want 'S3')) {
        # ---- S1: two seats claim different gods -------------------------------------------
        Note "`n## S1 两席领不同神（p2 T1/T2）"
        $null = Trio @('seatctx', 'on')
        $null = Trio @('seatctx', 'clear')
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('loot', 'ApolloUpgrade')
        $null = Trio @('enter', 'F_Combat02')
        $null = Trio @('wait', 'barrier=running', '--timeout', '30')
        $met = Trio @('met', 'ApolloUpgrade')
        Check 'S1' 'pre: Apollo met (no pickup dialogue)' ($met.met -cmatch 'eligible=0 ') "$($met.met)"
        $null = Trio @('env', 'clear')
        $dir = Join-Path $Out 'S1'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        if (Want 'S1') {
            StartRecord 'S1'
            $null = Trio @('serialtrace', 'on', 'run=S1')
            $apollo = Claim 1 @('ApolloWeaponBoon', 'ApolloSpecialBoon') @()
            $null = Trio @('serialtrace', 'pause')
        }
        $null = Trio @('loot', 'ZeusUpgrade')
        $null = Trio @('enter', 'F_Combat03')
        $null = Trio @('wait', 'barrier=running', '--timeout', '30')
        $met = Trio @('met', 'ZeusUpgrade')
        Check 'S1' 'pre: Zeus met' ($met.met -cmatch 'eligible=0 ') "$($met.met)"
        $null = Trio @('env', 'clear')
        $null = Trio @('checkpoint', 'save', 'sczeus')
        $h0 = Heroes 'S1 pre (trace paused)'
        Note "S1 pre: seat 2 binding before the traced claims: $($h0.seat2)"
        if (Want 'S1') {
            $null = Trio @('serialtrace', 'resume')
            $zeus = Claim 2 @('ZeusWeaponBoon', 'ZeusSpecialBoon') @()
            $null = Claim 1 @('ZeusManaBoon', 'ZeusSprintBoon', 'ZeusCastBoon') @('ZeusWeaponBoon', 'ZeusSpecialBoon')
            $st = TraceStatus 'S1'
            $null = Trio @('serialtrace', 'dump', $dir)
            $null = Trio @('serialtrace', 'off')
            $h = Heroes 'S1 post'
            Check 'S1' "post: seat 1 holds $apollo" ($h.primary -cmatch "$apollo") "$($h.primary)"
            Check 'S1' "post: seat 2 holds $zeus, not seat 1's Apollo" ($h.seat2 -cmatch "$zeus" -and $h.seat2 -cnotmatch "$apollo") "$($h.seat2)"
            $s = Status 'S1 post'
            foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh') {
                $n = if ($s -cmatch "$inv=(\d+)") { [int]$Matches[1] } else { 0 }
                Check 'S1' "post: seat context invariant $inv=0 with the trace on" ($n -eq 0) "$inv=$n"
            }
            Check 'S1' 'trace: actions recorded, no slice left open' ($st -cmatch 'actions=[1-9]' -and $st -cmatch 'open=false') "$st"
            foreach ($seat in 1, 2) {
                $v = GuestView $seat; $delta = $v.errors - $script:guestErrors0[$seat]
                Check 'S1' "guest $seat presents (puppets>0, viewGuard+0)" ($v.puppets -gt 0 -and $delta -eq 0) "puppets=$($v.puppets) viewGuard+$delta"
            }
            StopRecord 'S1'
            SerialCheck 'S1' $dir 'p2' '两席领不同神：席 1 阿波罗，换房后席 2 宙斯、席 1 另一个宙斯' ''
        }
    }

    if (Want 'S3') {
        # ---- S3: deliberate violation: personal swap off --------------------------------------
        Note "`n## S3 故意违例：关掉个人分区切换"
        $dir = Join-Path $Out 'S3'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $null = Trio @('reset', 'sczeus')
        $null = Trio @('god', 'all', 'lock')
        StartRecord 'S3'
        $null = Trio @('serialtrace', 'on', 'run=S3')
        $null = Trio @('serialtrace', 'fault', 'personal', 'on')
        $zeus3 = Claim 2 @('ZeusWeaponBoon', 'ZeusSpecialBoon') @()
        $null = Trio @('serialtrace', 'fault', 'personal', 'off')
        $null = TraceStatus 'S3'
        $null = Trio @('serialtrace', 'dump', $dir)
        $null = Trio @('serialtrace', 'off')
        StopRecord 'S3'
        SerialCheck 'S3' $dir 'fault' '故意违例：席 2 领宙斯时个人分区未切换' 'out_of_bounds_write'
    }

    if (Want 'S2') {
        # ---- S2: bossmp L2 with the trace ---------------------------------------------------------
        Note "`n## S2 波吕斐摩斯抓取席 2（bossmp L2）"
        $dir = Join-Path $Out 'S2'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $sub = Join-Path $Out 'L2'
        $ErrorActionPreference = 'Continue'
        $l2 = (& "$PSScriptRoot\live-bossmp.ps1" -Out $sub -Only L2 -Label 'serialcheck-S2' -SerialTrace $Out 2>&1 | Out-String)
        $ErrorActionPreference = 'Stop'
        $l2md = [IO.File]::ReadAllText((Join-Path $sub 'live.md'), $utf8)
        foreach ($line in ($l2md -split "`n")) {
            if ($line -cmatch '\A(ok   |\*\*FAIL\*\* )L2 (.*)\z') {
                $what, $detail = $Matches[2] -split ' \| ', 2
                Check 'S2' "L2 $what" ($Matches[1].StartsWith('ok')) "$detail"
            }
            if ($line -cmatch '"file":\s+"([^"]*serialcheck-S2-L2[^"]*\.mp4)"') { $script:videos['S2'] = $Matches[1] }
        }
        # live-bossmp dumped into <Out>\L2 (its item name): the trace of S2
        $l2dir = Join-Path $Out 'L2'
        Get-ChildItem -LiteralPath $l2dir -Filter 'serialtrace-*.json' | Copy-Item -Destination $dir -Force
        SerialCheck 'S2' $dir 'L2' '波吕斐摩斯抓取席 2：只封席 2，席 1 照常移动' ''
    }
} catch {
    Fail "script: $($_.Exception.Message) $($_.ScriptStackTrace)"
} finally {
    $null = TrioSoft @('serialtrace', 'off')
    $null = TrioSoft @('record', 'stop')
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
}
$rowsPath = Join-Path $Out 'readbacks.json'
[IO.File]::WriteAllText($rowsPath, (ConvertTo-Json -InputObject $script:rows.ToArray() -Depth 4), $utf8)
if ($Publish) {
    $sha = (& git -C $Repo rev-parse --short HEAD)
    foreach ($item in $script:videos.Keys) {
        $file = $script:videos[$item]
        if (!$file -or !(Test-Path -LiteralPath $file)) { Note "no video for $item ($file)"; continue }
        $itemRows = @($script:rows | Where-Object { $_.phase -ceq $item })
        $rb = Join-Path $Out "readbacks-$item.json"
        [IO.File]::WriteAllText($rb, $(if ($itemRows.Count) { ConvertTo-Json -InputObject $itemRows -Depth 4 } else { '[]' }), $utf8)
        $bad = @($itemRows | Where-Object { !$_.ok }).Count
        $status = if ($bad) { "失败 $bad/$($itemRows.Count) 项" } else { "通过 $($itemRows.Count) 项" }
        $title = "serialcheck $item：$($zh[$item])，$status"
        $desc = "D076 运行时执行轨迹 + 可串行化检查器（tools/trio/live-serialcheck.ps1，运行目录 $(Split-Path $Out -Leaf)）。前态全用 CLI，权威端测试包记录每个席位上下文行为的读写与版本，检查器构建多版本冲突图并报告四类违例；读回服务器、两个访客与检查器报告。"
        $env:PYTHONIOENCODING = 'utf-8'
        & python $PublishPy --video $file --title $title --desc $desc --task serialcheck --key "serialcheck/$item" --readbacks $rb --commit $sha 2>&1 | ForEach-Object { Note "publish $item`: $_" }
    }
}
Note "`n$($script:failures.Count) failures"
if ($script:failures.Count) { exit 1 }
exit 0
