# serialcheck on the Crossroads (D076 second part; docs/research/serialcheck.md §7): the runtime
# trace on the server and both guests around hub H5 (world requests) and H3.5 (the merge sync
# point), and two deliberate violations. Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner serialcheck --expect 30m --wait 1800 --cmd "& .\tools\trio\live-serialcheck-hub.ps1 -Out <dir> [-Only h5,h35,fcommit,fclaims] [-Publish]"
#
# h5, h35: tools/milestone/live-hub.ps1's own sections (pre-state, action, readbacks), traced from
#   the end of their pre-state (-SerialTrace); serialcheck expects no violation.
# fcommit: pre: both guests local in Hub_Main, plot ripe; trace on; guest 1 `fault commit on` (it
#   installs a streamed version without waiting for its commit mark, D074). action: the authority
#   writes the plot unripe (trio state set), then guest 1 uses the plot locally.
#   serialcheck expects uncommitted_visible (guest 1 read the plot from an uncommitted version).
# fclaims: pre: as fcommit; both guests `fault claims on` (a harvest is no claim: each guest runs
#   retail UseGardenPlot itself). action: both guests use the same ripe plot.
#   serialcheck expects out_of_bounds_write (an exclusive world key written locally without a
#   request) and cycle (both harvested from the same version: a lost update).
param([string]$Out = "$env:TEMP\h2t-serialcheck-hub", [string[]]$Only = @('h5', 'h35', 'fcommit', 'fclaims'), [switch]$Publish)
$ErrorActionPreference = 'Stop'
if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }
$traceDir = Join-Path $Out 'traces'
New-Item -ItemType Directory -Force -Path $traceDir | Out-Null
# live-hub's helpers and its h5/h35 sections (traced); its other sections are not in -Only.
. "$PSScriptRoot\..\milestone\live-hub.ps1" -Out $Out -Only $Only -SerialTrace $traceDir

function FaultPre([string]$Label) {
    $null = Trio (@('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05') + $RipePlot)
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = WaitCheck 1 { param($c) $c.checks -ge 2 } 60
    $null = WaitCheck 2 { param($c) $c.checks -ge 2 } 60
    # the reset's world reaches both guests by their first install (polled, D053)
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $p1, $p2 = (Trio @('hub', 'get', '1', "GardenPlots.$Plot.ReadyForHarvest")).reply, (Trio @('hub', 'get', '2', "GardenPlots.$Plot.ReadyForHarvest")).reply
        if ("$p1" -cmatch 'value=true' -and "$p2" -cmatch 'value=true') { break }; Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    $ok = Check ("$p1" -cmatch 'value=true' -and "$p2" -cmatch 'value=true') "$Label pre: both guests see the plot ripe ($p1; $p2)"
    TraceStart $Label
    return @($ok, $p1, $p2)
}

Section 'fcommit' {
    Note "## fcommit: guest 1 installs streamed versions without their commit mark, then reads the plot"
    $pre = FaultPre 'fcommit'
    $f = Trio @('serialtrace', 'guest', '1', 'fault', 'commit', 'on')
    # The authority's world changes; its stream carries it (D074) before any commit.
    $null = Trio @('state', 'set', "GameState.GardenPlots[$Plot].ReadyForHarvest=false")
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $r1 = (Trio @('hub', 'get', '1', "GardenPlots.$Plot.ReadyForHarvest")).reply; if ("$r1" -cmatch 'value=false') { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $u = Trio @('hub', 'use', '1', "$Plot")
    $st = (Trio @('serialtrace', 'guest', '1', 'status')).serialtrace
    $null = Trio @('serialtrace', 'guest', '1', 'fault', 'commit', 'off')
    $ok = @($pre[0], (Check ("$r1" -cmatch 'value=false') "fcommit guest 1 holds the authority's unripe plot before any commit of it ($r1)"),
        (Check ($st -cmatch 'actions=[1-9]') "fcommit guest 1 traced its local use ($st)"))
    Row 'fcommit 故意违例：关提交标记校验' "两访客本地 Hub_Main，地块 $Plot 成熟（$($pre[1])）；访客 1 serialtrace fault commit on（$($f.serialtrace)）" "权威 trio state set 地块未成熟 → 访客 1 未等提交标记就装入串流版本（$r1）→ 访客 1 本地用地块（$($u.reply)）" "访客 1 轨迹 $st；检查器应报 uncommitted_visible" (@($ok) -notcontains $false)
}

Section 'fclaims' {
    Note "## fclaims: both guests harvest the same ripe plot locally (no claim)"
    $pre = FaultPre 'fclaims'
    $n1, $n2 = (Wallet 1 'PlantFNightshade'), (Wallet 2 'PlantFNightshade')
    $f1 = Trio @('serialtrace', 'guest', '1', 'fault', 'claims', 'on')
    $f2 = Trio @('serialtrace', 'guest', '2', 'fault', 'claims', 'on')
    $u1 = Trio @('hub', 'use', '1', "$Plot")
    $u2 = Trio @('hub', 'use', '2', "$Plot")
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $h1 = (Trio @('hub', 'get', '1', "GardenPlots.$Plot.SeedName")).reply; $h2 = (Trio @('hub', 'get', '2', "GardenPlots.$Plot.SeedName")).reply
        if ("$h1" -cmatch 'value=nil' -and "$h2" -cmatch 'value=nil') { break }; Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    $w1, $w2 = (Trio @('hub', 'get', '1', 'Resources.PlantFNightshade')).reply, (Trio @('hub', 'get', '2', 'Resources.PlantFNightshade')).reply
    $auth = (Trio @('state', 'get', "GameState.GardenPlots[$Plot].SeedName")).values
    $null = Trio @('serialtrace', 'guest', '1', 'fault', 'claims', 'off')
    $null = Trio @('serialtrace', 'guest', '2', 'fault', 'claims', 'off')
    $ok = @($pre[0], (Check ("$h1" -cmatch 'value=nil' -and "$h2" -cmatch 'value=nil') "fclaims both guests harvested the plot locally ($h1; $h2)"))
    Row 'fclaims 故意违例：关掉申请' "两访客本地 Hub_Main，地块 $Plot 成熟；两访客 serialtrace fault claims on（收获不再转为申请）" "两访客同时本地用同一地块（trio hub use 1/2 $Plot）" "访客地块 $h1 / $h2；访客钱包 $w1 / $w2（之前 $n1 / $n2）；权威地块 $($auth | ConvertTo-Json -Compress)；检查器应报 out_of_bounds_write 与 cycle" (@($ok) -notcontains $false)
}

# serialcheck on every traced section, with its expectation
# h35: GameState.GardenPlots is read on every map load (PatchLogic.lua:52) but the partition marks it
# reachable on Hub_Main only - a real violation kept until hub widens its reach (lead, 2026-12-02);
# then this expectation becomes ''.
$expect = @{ h5 = ''; h35 = 'out_of_bounds_write'; fcommit = 'uncommitted_visible'; fclaims = 'cycle,out_of_bounds_write' }
$labels = @{ h5 = 'hub H5 世界申请：批准与并发拒绝'; h35 = 'hub H3.5 汇合同步点'; fcommit = '故意违例：访客关掉提交标记校验'; fclaims = '故意违例：两访客关掉申请本地收获' }
foreach ($label in 'h5', 'h35', 'fcommit', 'fclaims') {
    $dir = Join-Path $traceDir $label
    if (!(Test-Path -LiteralPath $dir) -or $Only -notcontains $label) { continue }
    $traces = @(Get-ChildItem -LiteralPath $dir -Filter 'serialtrace-*.json' | ForEach-Object { $_.FullName })
    $pyArgs = @("$Repo\tools\research\serialcheck.py") + $traces + @('--run', "hub-$label", '--label', $labels[$label],
        '--trace-out', (Join-Path $dir 'graph-trace.json'), '--violations-out', (Join-Path $dir 'violations.json'), '--report', (Join-Path $dir 'report.md'))
    if ($expect[$label]) { $pyArgs += @('--expect', $expect[$label]) }
    $ErrorActionPreference = 'Continue'
    $text = (& python @pyArgs 2>&1 | Out-String).Trim()
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    Note "serialcheck $label`: exit=$code $text"
    if (Test-Path (Join-Path $dir 'report.md')) { Note ([IO.File]::ReadAllText((Join-Path $dir 'report.md'), $utf8)) }
    $ok = Check ($code -eq 0) "serialcheck $label`: violation kinds = [$($expect[$label])] ($text)"
    Row "serialcheck $label" "轨迹：服务器 + 两访客（$($traces.Count) 份）" "tools/research/serialcheck.py --expect [$($expect[$label])]" $text $ok
}
Save-Rows
if ($Publish) {
    $PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
    $sha = (& git -C $Repo rev-parse --short HEAD)
    foreach ($v in $videos) {
        $file = $v.stop.file
        $label = $v.label -replace '\Ahub-', ''
        if (!$file -or !(Test-Path -LiteralPath $file)) { Note "no video for $($v.label)"; continue }
        $prefix = @{ h5 = 'H5'; h35 = 'H3.5'; fcommit = 'fcommit'; fclaims = 'fclaims' }[$label]
        $itemRows = @($script:rows | Where-Object { $_.edge.StartsWith($prefix) -or $_.edge -ceq "serialcheck $label" })
        $rb = Join-Path $Out "readbacks-$label.json"
        [IO.File]::WriteAllText($rb, $(if ($itemRows.Count) { ConvertTo-Json -InputObject $itemRows -Depth 4 } else { '[]' }), $utf8)
        $bad = @($itemRows | Where-Object { !$_.ok }).Count
        $title = "serialcheck $label：$($labels[$label])，$(if ($bad) { "失败 $bad/$($itemRows.Count) 项" } else { "通过 $($itemRows.Count) 项" })"
        $desc = "D076 第二段：服务器与两个访客都记录运行时轨迹（访客：本地任务、版本装入、上行批次），检查器构建多版本冲突图（tools/trio/live-serialcheck-hub.ps1，运行目录 $(Split-Path $Out -Leaf)）。前态全用 CLI，读回服务器、两访客与检查器报告。"
        $env:PYTHONIOENCODING = 'utf-8'
        & python $PublishPy --video $file --title $title --desc $desc --task serialcheck --key "serialcheck/hub-$label" --readbacks $rb --commit $sha 2>&1 | ForEach-Object { Note "publish $label`: $_" }
    }
}
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
exit 0
