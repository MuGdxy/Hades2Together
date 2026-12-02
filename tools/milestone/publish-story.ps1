# Publishes the videos of a live-story.ps1 run (docs/story.md §6): one video per section
# (task story, key story/<section>, Chinese title, D042/D038), with that section's readback
# rows (readbacks.json rows whose edge starts with the section's letter: Q, F, C).
#   .\tools\milestone\publish-story.ps1 -Out <dir of the run> [-DryRun]
param([Parameter(Mandatory)][string]$Out, [switch]$DryRun)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$utf8 = New-Object Text.UTF8Encoding $false
$letter = @{ quest = 'Q'; flashback = 'F'; credits = 'C' }
$zh = @{ quest = '命运之书：查看与领奖是世界写入，奖励每在线席一份（M0 4.3/G11）'
    flashback = '回忆房：发起者扮演克洛诺斯，其余席隐藏冻结，结束后恢复（M0 9.4/G12）'
    credits = '片尾：滚动状态进快照，访客按状态播放，真结局后回十字路口（M0 10.1-10.2/G13）' }
$rows = @(Get-Content -Raw -Encoding UTF8 (Join-Path $Out 'readbacks.json') | ConvertFrom-Json)
$videos = @(Get-Content -Raw -Encoding UTF8 (Join-Path $Out 'videos.json') | ConvertFrom-Json)
$sha = (& git -C $Repo rev-parse --short HEAD)
foreach ($v in $videos) {
    $section = $v.label -replace '\Astory-', ''
    $file = $v.stop.file
    if (!$file -or !(Test-Path -LiteralPath $file)) { "no video file for $section ($file)"; continue }
    $mine = @($rows | Where-Object { "$($_.edge)".StartsWith($letter[$section]) })
    $rb = Join-Path $Out "readbacks-$section.json"
    [IO.File]::WriteAllText($rb, $(if ($mine.Count) { ConvertTo-Json -InputObject $mine -Depth 4 } else { '[]' }), $utf8)
    $bad = @($mine | Where-Object { !$_.ok }).Count
    $status = if ($bad) { "失败 $bad/$($mine.Count) 条" } else { "通过 $($mine.Count) 条" }
    $title = "story $section：$($zh[$section])，$status"
    $desc = "trio 实机（tools/milestone/live-story.ps1，运行目录 $(Split-Path $Out -Leaf)）。每条跳转：前态全用 CLI（reset new、--set、wallet set、story initiator、npc queue、teleport），一个动作，读回权威与两个访客窗口（木偶数、viewGuard 增量）。"
    if ($DryRun) { "would publish $section $file | $title | rows=$($mine.Count)"; continue }
    $env:PYTHONIOENCODING = 'utf-8'
    & python $PublishPy --video $file --title $title --desc $desc --task story --key "story/$section" --readbacks $rb --commit $sha 2>&1 | ForEach-Object { "$section`: $_" }
}
