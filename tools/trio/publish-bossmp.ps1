# Publishes the videos of a live-bossmp.ps1 run (docs/seat-context.md §15.7) from its live.md:
# one video per item (task bossmp, key bossmp/<item>, Chinese title, D042/D038), each with the
# item's readback rows ("ok   L1 ..." / "**FAIL** L1 ...") as its readbacks file.
#   .\tools\trio\publish-bossmp.ps1 -Out <dir of the run> [-DryRun]
param([Parameter(Mandatory)][string]$Out, [switch]$DryRun)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$utf8 = New-Object Text.UTF8Encoding $false
$lines = [IO.File]::ReadAllLines((Join-Path $Out 'live.md'), $utf8)
$zh = @{ L1 = '克洛诺斯 1→2 换阶段：全员传送到新场地、全员无敌与冻结'; L2 = '波吕斐摩斯抓取席 2：只封席 2，席 1 照常移动'
    L3 = '赫卡忒变形席 2：变形只作用于席 2'; L4 = '雾发射器：任一席在雾内即可被打，全员离开才恢复无敌'
    L5 = '克洛诺斯减速：两席都减速，访客本席预测按倍率推进'; L6 = '提丰假死：全员变形，任一席在圈内推进占点'
    D6 = '诊断：誓约提丰头的伤害——席 1、席 2、无攻击者倍率都是 1，命中护盾（克洛诺斯战旗）吃掉整次攻击' }
$rows = @{}; $videos = [ordered]@{}
foreach ($line in $lines) {
    if ($line -cmatch '\A(ok   |\*\*FAIL\*\* )([LD]\d) (.*)\z') {
        $item = $Matches[2]; $ok = $Matches[1].StartsWith('ok'); $rest = $Matches[3]
        $what, $detail = $rest -split ' \| ', 2
        if (!$rows[$item]) { $rows[$item] = New-Object Collections.ArrayList }
        [void]$rows[$item].Add([ordered]@{ phase = $item; edge = "$item $what"; post = "$detail"; ok = $ok })
    }
    if ($line -cmatch '"file":\s+"([^"]*/bossmp-([LD]\d)-[^"]*\.mp4)"') { $videos[$Matches[2]] = $Matches[1] }
}
$sha = (& git -C $Repo rev-parse --short HEAD)
foreach ($item in $videos.Keys) {
    $file = $videos[$item]
    if (!(Test-Path -LiteralPath $file)) { "no video file for $item ($file)"; continue }
    $itemRows = if ($rows[$item]) { $rows[$item].ToArray() } else { @() }
    $rb = Join-Path $Out "readbacks-$item.json"
    [IO.File]::WriteAllText($rb, $(if ($itemRows.Count) { ConvertTo-Json -InputObject $itemRows -Depth 4 } else { '[]' }), $utf8)
    $bad = @($itemRows | Where-Object { !$_.ok }).Count
    $status = if ($bad) { "失败 $bad/$($itemRows.Count) 项" } else { "通过 $($itemRows.Count) 项" }
    $title = "bossmp $item：$($zh[$item])，$status"
    $desc = "D081 战斗世界事件作用于全员（combat-risk M3/M4/M5/M6），trio 实机 $item（tools/trio/live-bossmp.ps1，运行目录 $(Split-Path $Out -Leaf)）。前态全用 CLI（守卫检查点、boss phase、teleport、aggro force、boss weapon、effect），一个动作，读回服务器与两个访客窗口。"
    if ($DryRun) { "would publish $item $file | $title | rows=$($itemRows.Count)"; continue }
    $env:PYTHONIOENCODING = 'utf-8'
    & python $PublishPy --video $file --title $title --desc $desc --task bossmp --key "bossmp/$item" --readbacks $rb --commit $sha 2>&1 | ForEach-Object { "$item`: $_" }
}
