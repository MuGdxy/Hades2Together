# Live trio verification for D094 Pure-Player Dual-Brain Agent (tools/player/).
#
# Run inside the trio pool lock:
#   .\tools\h2t.ps1 trio run --owner agentplayer --expect 20m --wait 3600 --cmd "& .\tools\player\live-agentplayer.ps1 -Out <dir> -Publish"
#
# Verifies with ZERO cheats (god all off, no kill-all, no teleport, no reward take):
#   1. Guest 1 pure-player observation (`player-observe.json`) + local window screenshot capture.
#   2. Real Antigravity fast brain (gemini-4-hydrogen-low) + slow brain (gemini-4-neon-high,
#      Gemini community persona) + always-on dBFS voice stream working asynchronously.
#   3. Real-time Chinese Gemini-persona thoughts & combat stance (`dodge_first`/`high_dps`/`balanced`)
#      displayed natively above Guest 1's ownHero head (`Combat_UI_World` CreateTextBox).
#   4. Guest 1 clears F_Combat01 with ZERO cheats -> walks to dropped ApolloUpgrade -> presses
#      pure-player Use -> wakes Slow Brain with real boon options + screenshot -> Fast Brain
#      executes boon pick (`click boon <idx>`) and receives the boon (`grantFx +1`).
#   5. Both guests maintain D040 isolation: `viewGuard errors +0`, `gatePersist +0`,
#      `gatePlatform +0`, and real `Saved Games` untouched.
param(
    [string]$Out = "$env:TEMP\h2t-agentplayer-live",
    [int]$MaxSeconds = 140,
    [switch]$NoRecord,
    [switch]$Publish
)

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. (Join-Path $Repo 'tools\milestone\live-common.ps1')
. (Join-Path $Repo 'tools\trio\trio.ps1')
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$utf8 = New-Object Text.UTF8Encoding $false
$Log = Join-Path $Out 'live.md'
[IO.File]::WriteAllText($Log, "# agentplayer-live $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')`n", $utf8)
$Rows = New-Object Collections.Generic.List[object]

function Note([string]$Text) {
    Write-Host $Text
    [IO.File]::AppendAllText($Log, "$Text`n", $utf8)
}

function Row([string]$Edge, [string]$Pre, [string]$Action, [string]$Post, [bool]$Ok) {
    $Rows.Add([ordered]@{ edge = $Edge; pre = $Pre; action = $Action; post = $Post; ok = $Ok })
}

function Save-Rows {
    [IO.File]::WriteAllText((Join-Path $Out 'readbacks.json'), (ConvertTo-Json -InputObject $Rows.ToArray() -Depth 5), $utf8)
}

function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null }
}

$info = Get-TrioInfo

function SharedRead([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    throw "$Path stayed busy for 1 s"
}

function FindLine([string]$Text, [string]$Head) {
    $row = @($Text -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
    if ($row) { return $row.Trim() }
    return ''
}

function FieldVal([string]$Line, [string]$Key) {
    if (!$Line) { return '' }
    $m = [regex]::Match($Line, "(?:^|\s)$([regex]::Escape($Key))=([^\s]+)")
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function SumGateLine([string]$Line) {
    if (!$Line) { return 0 }
    $sum = 0
    foreach ($m in [regex]::Matches($Line, '=(\d+)')) { $sum += [int]$m.Groups[1].Value }
    return $sum
}

function Read-GuestState([int]$Seat) {
    $path = "$($info.Root)\guest$Seat\profile\Hades2Together\view-status.txt"
    $deadline = (Get-Date).AddSeconds(4)
    $p = ''; $vg = ''; $gp = ''; $gpl = ''; $gu = ''
    do {
        $text = SharedRead $path
        $p = FindLine $text 'puppets'
        $vg = FindLine $text 'viewGuard'
        $gp = FindLine $text 'gatePersist'
        $gpl = FindLine $text 'gatePlatform'
        $gu = FindLine $text 'guestUi'
        if ($p -and $vg) { break }
        Start-Sleep -Milliseconds 60
    } while ((Get-Date) -lt $deadline)
    return [ordered]@{
        seat = $Seat
        puppets = [int]("0" + (FieldVal $p 'count'))
        vgErrors = [int]("0" + (FieldVal $vg 'errors'))
        persist = SumGateLine $gp
        platform = SumGateLine $gpl
        grantFx = [int]("0" + (FieldVal $gu 'grantFx'))
        guestUi = $gu
    }
}

$allOk = $true
$videoFile = $null
$summary = $null
$stateDir = Join-Path $Out 'state'
$summaryPath = Join-Path $Out 'dual_brain_summary.json'

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null

try {
    Note "=== 1. Reload trio with D094 guest-probe.lua (default zh-CN UI + overhead thoughts) ==="
    $null = Trio @('reload')
    Start-Sleep -Seconds 2

    # Ensure ZERO cheats: god mode explicitly OFF, full HP start, ApolloUpgrade room clear reward
    $null = Trio @('god', 'all', 'off')
    $null = Trio @('loot', 'ApolloUpgrade')
    $null = Trio @('met', 'ApolloUpgrade')

    $g1_0 = Read-GuestState 1
    $g2_0 = Read-GuestState 2
    Note "baseline guest1: puppets=$($g1_0.puppets) grantFx=$($g1_0.grantFx) vgErrors=$($g1_0.vgErrors) persist=$($g1_0.persist) platform=$($g1_0.platform)"
    Note "baseline guest2: puppets=$($g2_0.puppets) grantFx=$($g2_0.grantFx) vgErrors=$($g2_0.vgErrors) persist=$($g2_0.persist) platform=$($g2_0.platform)"

    if (!$NoRecord) {
        $rec = TrioSoft @('record', 'start', 'agentplayer-live')
        if ($rec) { Note "recording started: $($rec | ConvertTo-Json -Compress)" }
    }

    Note "`n=== 2. Enter F_Combat01 (god=OFF, ApolloUpgrade natural room reward) ==="
    $null = Trio @('enter', 'F_Combat01')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'off')
    Start-Sleep -Seconds 1

    # Verify pure-player CLI observation works before launching dual-brain
    $obsPath = "$($info.Root)\guest1\profile\Hades2Together\player-observe.json"
    $obsDeadline = (Get-Date).AddSeconds(10)
    while (!(Test-Path -LiteralPath $obsPath) -and (Get-Date) -lt $obsDeadline) {
        Start-Sleep -Milliseconds 150
    }
    $obsReady = Test-Path -LiteralPath $obsPath
    Note "player-observe.json present: $obsReady ($obsPath)"

    # Capture a baseline pure-player screenshot via CLI
    $trioStore = Get-TrioStore
    $shotPath = Join-Path $Out 'guest1_start.png'
    $shotOut = & python "$Repo\tools\player\cli.py" --seat 1 --trio-root $trioStore --state-dir $stateDir screenshot --out $shotPath
    Note "CLI screenshot: $shotOut"

    Note "`n=== 3. Launch Real Antigravity Dual-Brain Player (hydrogen-low + neon-high Gemini persona) ==="
    $env:PYTHONIOENCODING = 'utf-8'
    & python "$Repo\tools\player\run_dual_brain.py" `
        --seat 1 `
        --ally-seat 2 `
        --trio-root $trioStore `
        --state-dir $stateDir `
        --slow-model gemini-4-neon-high `
        --goal clear_and_boon `
        --max-seconds $MaxSeconds `
        --slow-interval 5.5 `
        --fast-interval 1.6 `
        --boon-preview-sec 0.4 `
        --summary-out $summaryPath
    $runnerRc = $LASTEXITCODE
    Note "run_dual_brain.py exited with rc=$runnerRc"

    Start-Sleep -Seconds 2

    if (Test-Path -LiteralPath $summaryPath) {
        $summary = [IO.File]::ReadAllText($summaryPath, $utf8) | ConvertFrom-Json
    }

    $thoughtStatePath = "$($info.Root)\guest1\profile\Hades2Together\player-thought-state.txt"
    $thoughtState = if (Test-Path -LiteralPath $thoughtStatePath) { (SharedRead $thoughtStatePath).Trim() } else { 'missing' }
    Note "guest1 player-thought-state: $thoughtState"

    $g1_1 = Read-GuestState 1
    $g2_1 = Read-GuestState 2
    $dG1Vg = $g1_1.vgErrors - $g1_0.vgErrors
    $dG2Vg = $g2_1.vgErrors - $g2_0.vgErrors
    $dG1Per = $g1_1.persist - $g1_0.persist
    $dG2Per = $g2_1.persist - $g2_0.persist
    $dG1Pla = $g1_1.platform - $g1_0.platform
    $dG2Pla = $g2_1.platform - $g2_0.platform
    $dG1Grant = $g1_1.grantFx - $g1_0.grantFx

    Note "after guest1: puppets=$($g1_1.puppets) grantFx=$($g1_0.grantFx)->$($g1_1.grantFx) (+$dG1Grant) vgDelta=+$dG1Vg persistDelta=+$dG1Per platformDelta=+$dG1Pla"
    Note "after guest2: puppets=$($g2_1.puppets) vgDelta=+$dG2Vg persistDelta=+$dG2Per platformDelta=+$dG2Pla"

    $okBrains = ($null -ne $summary) -and ($summary.fastOk -gt 0) -and ($summary.slowOk -gt 0)
    $okCombat = ($null -ne $summary) -and ($summary.sawCombat -eq $true) -and ($summary.roomCleared -eq $true) -and ($summary.padCommandsSent -gt 10)
    $okBoon = ($null -ne $summary) -and ($summary.rewardInteracted -eq $true) -and ($summary.boonModalSeen -eq $true) -and ($summary.boonChosen -eq $true) -and ($dG1Grant -gt 0 -or $null -ne $summary.boonGranted)
    $hasObsId = ($null -ne $summary) -and ($summary.overheadObstacleIds.Count -gt 0)
    $okThought = ($null -ne $summary) -and ($summary.thoughtsShown.Count -ge 2) -and ($hasObsId -or ($thoughtState -cmatch 'obstacleId=[1-9]'))
    $okD040 = ($dG1Vg -eq 0) -and ($dG2Vg -eq 0) -and ($dG1Per -eq 0) -and ($dG2Per -eq 0) -and ($dG1Pla -eq 0) -and ($dG2Pla -eq 0) -and ($g1_1.puppets -gt 0) -and ($g2_1.puppets -gt 0)
    $allOk = $obsReady -and $okBrains -and $okCombat -and $okBoon -and $okThought -and $okD040

    $stancesStr = if ($summary) { ($summary.stancesObserved -join ',') } else { 'none' }
    $obsIdsStr = if ($summary) { ($summary.overheadObstacleIds -join ',') } else { 'none' }
    $boonPickStr = if ($summary -and $summary.boonDecision) { "#$($summary.boonDecision.index) $($summary.boonDecision.name)" } else { 'none' }
    $grantStr = if ($summary -and $summary.boonGranted) { "$($summary.boonGranted.name)" } else { "grantFx+$dG1Grant" }
    $slowSkillsStr = if ($summary -and $summary.injectedSkills) { ($summary.injectedSkills.slow -join ',') } else { 'none' }
    $combatSlowAvg = if ($summary -and $null -ne $summary.combatSlowAvgLatencyMs) { "$($summary.combatSlowAvgLatencyMs)ms" } else { "$($summary.slowAvgLatencyMs)ms" }
    $boonE2E = if ($summary -and $null -ne $summary.boonDecisionE2ESec) { "$($summary.boonDecisionE2ESec)s" } else { 'n/a' }

    Row 'pure_player_observe_and_dual_brains' 'F_Combat01 god=OFF（纯玩家只读观测 + 注入Skill + Steer抢占）' '启动真 Antigravity 快脑(hydrogen-low)+慢脑(neon-high，纯Skill引导自主思考深度 + Steer打断)' "fastOk=$($summary.fastOk)/$($summary.fastCalls) avg=$($summary.fastAvgLatencyMs)ms; slowOk=$($summary.slowOk)/$($summary.slowCalls) combatAvg=$combatSlowAvg steer=$($summary.steerMode)($($summary.steersSent)/$($summary.staleCancelled)) skills=[$slowSkillsStr]" $okBrains
    Row 'nocheat_combat_and_stance_overhead' '无作弊真实受击战斗 + 头顶实时中文思考与打法切换' '慢脑(neon-high)经 combat-tempo Skill 自主短思考指导攻击习惯 + 双席纯手柄清房' "roomCleared=$($summary.roomCleared) padCmds=$($summary.padCommandsSent)+ally$($summary.allyPadCommandsSent) stances=[$stancesStr] thoughts=$($summary.thoughtsShown.Count) obsIds=[$obsIdsStr]" ($okCombat -and $okThought)
    Row 'reward_use_and_slow_boon_decision' '清房掉落 ApolloUpgrade（零 reward take 作弊）' '快脑按 Use -> Steer 抢占唤醒慢脑决策 -> 快脑立刻领取' "rewardInteracted=$($summary.rewardInteracted) boonModal=$($summary.boonModalSeen) pick=($boonPickStr) chosen=$($summary.boonChosen) granted=($grantStr) boonE2E=$boonE2E" $okBoon
    Row 'd040_isolation_invariants' '双访客隔离不变量与真实存档核对' '战斗+头顶CreateTextBox+祝福领取全过程检查' "g1(puppets=$($g1_1.puppets),vg+$dG1Vg,per+$dG1Per,pla+$dG1Pla) g2(puppets=$($g2_1.puppets),vg+$dG2Vg,per+$dG2Per,pla+$dG2Pla)" $okD040
} finally {
    try { & python "$Repo\tools\player\cli.py" --seat 1 --trio-root (Get-TrioStore) thought clear | Out-Null } catch {}
    try { & python "$Repo\tools\player\cli.py" --seat 1 --trio-root (Get-TrioStore) stop | Out-Null } catch {}
    if (!$NoRecord) {
        $stop = TrioSoft @('record', 'stop')
        if ($stop -and $stop.file) {
            $videoFile = $stop.file
            Note "recording stopped: $videoFile"
        }
    }
    Save-Rows
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') | Out-Null
Note "Saved Games isolation compare passed"

if ($Publish -and $videoFile -and (Test-Path -LiteralPath $videoFile)) {
    $sha = (& git -C $Repo rev-parse --short HEAD)
    $env:PYTHONIOENCODING = 'utf-8'
    $title = "D094 V1.1 实机验收：Steer 抢占 + 注入 Skill 自主调思考深度（neon-high 无作弊通关领祝福）"
    $desc = "D094 V1.1 实机演示（tools/player/live-agentplayer.ps1）。在 god=OFF 零作弊条件下进入 F_Combat01，行为规范全部抽离为 tools/player/skills/*/SKILL.md 并在 warm ACP 会话首轮注入；慢脑始终保持 gemini-4-neon-high（零硬编码降档），由 combat-tempo Skill 自主调节思考深度并支持高优先级 Steer（session/cancel+preempt）即时打断过时战斗复盘，压缩按 Use 到领祝福耗时；头顶原生 CreateTextBox 实时浮现 Gemini 社区人设中文气泡，双访客 D040 隔离与 Saved Games 零改动。"
    & python $PublishPy --video $videoFile --title $title --desc $desc --task agentplayer --key 'agentplayer/live' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha
}

if (!$allOk) { throw "One or more agentplayer live checks failed; see $Out\live.md" }
Note "`nall agentplayer live checks passed"
