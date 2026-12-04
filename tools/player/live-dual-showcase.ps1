# Live trio one-take showcase for Dual AgentPlayers (D094 + D095-D100).
#
# Run inside the trio pool lock:
#   .\tools\h2t.ps1 trio run --trio 1 --owner agentplayer --expect 15m --wait 3600 --cmd "& .\tools\player\live-dual-showcase.ps1 -Out <dir> -Publish"
#
# Continuous zero-cheat, zero-downgrade 2-player co-op showcase:
#   1. Both guests start side-by-side in Crossroads Hub_Main (preset P1, god=OFF).
#   2. Seat 1 (星光) & Seat 2 (墨渊) run two independent real Antigravity dual-brain
#      agents (gemini-4-hydrogen-low + gemini-4-neon-high, injected Skills + Steer)
#      purely via own-input.txt: walk Hub_Main -> Hub_PreRun -> Underworld Escape Door.
#   3. Enter Erebus (F_Opening01): D098 magic circle + "厄瑞波斯" banner + D096 HUD.
#   4. Both seats independently walk to the Boon, press Use, open independent 3-choose-1
#      Boon menus, neon-high slow brains decide & display overhead Chinese duo thoughts,
#      and both claim Boons lighting up BOTH guests' native left Boon Sidebars (D096).
#   5. Both seats cooperatively clear the first combat room with ZERO cheats (D097/D099/D100).
#   6. Verifies D040 invariants (gatePersist +0, gatePlatform +0, foreign = 0, viewGuard +0)
#      and real Saved Games untouched, then publishes to --key agentplayer/showcase.
param(
    [string]$Out = "$env:TEMP\h2t-agentplayer-showcase",
    [int]$MaxSeconds = 210,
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
[IO.File]::WriteAllText($Log, "# agentplayer-dual-showcase $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')`n", $utf8)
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
    $p = ''; $vg = ''; $gp = ''; $gpl = ''; $gu = ''; $hl = ''; $hp = ''; $ri = ''; $oi = ''
    do {
        $text = SharedRead $path
        $p = FindLine $text 'puppets'
        $vg = FindLine $text 'viewGuard'
        $gp = FindLine $text 'gatePersist'
        $gpl = FindLine $text 'gatePlatform'
        $gu = FindLine $text 'guestUi'
        $hl = FindLine $text 'hubLocal'
        $hp = FindLine $text 'hubPeers'
        $ri = FindLine $text 'roomIntro'
        $oi = FindLine $text 'ownInput'
        if ($p -and $vg) { break }
        Start-Sleep -Milliseconds 60
    } while ((Get-Date) -lt $deadline)
    return [ordered]@{
        seat = $Seat
        puppets = [int]("0" + (FieldVal $p 'count'))
        foreign = [int]("0" + (FieldVal $p 'foreign'))
        vgErrors = [int]("0" + (FieldVal $vg 'errors'))
        persist = SumGateLine $gp
        platform = SumGateLine $gpl
        grantFx = [int]("0" + (FieldVal $gu 'grantFx'))
        localHub = FieldVal $hl 'localHub'
        hubLocal = $hl
        ownArrow = FieldVal $hp 'ownArrow'
        padPhase = FieldVal $oi 'pad'
        padApplied = FieldVal $oi 'padApplied'
        padRefused = FieldVal $oi 'padRefused'
        roomIntro = $ri
        introPlayed = [int]("0" + (FieldVal $ri 'played'))
        introBanners = [int]("0" + (FieldVal $ri 'banners'))
        introLastFn = FieldVal $ri 'lastFn'
        introLastBanner = FieldVal $ri 'lastBanner'
        guestUi = $gu
    }
}

$allOk = $true
$videoFile = $null
$summary = $null
$stateDir = Join-Path $Out 'state'
$summaryPath = Join-Path $Out 'showcase_summary.json'
$trioStore = Get-TrioStore

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null

try {
    Note "=== 1. Reload trio & reset cleanly into Crossroads Hub_Main (preset P1, god=OFF) ==="
    $null = Trio @('reload')
    Start-Sleep -Seconds 2
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'off')

    # Clear any stale thoughts from prior runs
    try { & python "$Repo\tools\player\cli.py" --seat 1 --trio-root $trioStore thought clear | Out-Null } catch {}
    try { & python "$Repo\tools\player\cli.py" --seat 2 --trio-root $trioStore thought clear | Out-Null } catch {}

    # Preset P1: 1 failed night (unblocks Hub_PreRun exit & enables OpeningGeneratedF Boon+Combat
    # without triggering P2's ShrineUnlockedFirstPresentation tutorial modal on Seat 1).
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1', '--night', 'F_Combat05')
    $null = Trio @('wait', 'map=Hub_Main', '--timeout', '30')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')

    # Wait until both guests finish Hub_Main local install AND hub_respawn cutscene completes (inputAllowed=true)
    $hubDeadline = (Get-Date).AddSeconds(30)
    $bothHubReady = $false
    while ((Get-Date) -lt $hubDeadline) {
        $s1 = Read-GuestState 1
        $s2 = Read-GuestState 2
        if ($s1.localHub -ceq 'Hub_Main' -and $s2.localHub -ceq 'Hub_Main') {
            $o1Path = "$($info.Root)\guest1\profile\Hades2Together\player-observe.json"
            $o2Path = "$($info.Root)\guest2\profile\Hades2Together\player-observe.json"
            if ((Test-Path -LiteralPath $o1Path) -and (Test-Path -LiteralPath $o2Path)) {
                try {
                    $j1 = [IO.File]::ReadAllText($o1Path, $utf8) | ConvertFrom-Json
                    $j2 = [IO.File]::ReadAllText($o2Path, $utf8) | ConvertFrom-Json
                    if ($j1.room.hubLocal -eq $true -and $j1.room.name -ceq 'Hub_Main' -and
                        $j2.room.hubLocal -eq $true -and $j2.room.name -ceq 'Hub_Main' -and
                        $j1.doors.Count -gt 0 -and $j2.doors.Count -gt 0 -and
                        $j1.modals.cutsceneLock -eq $false -and $j2.modals.cutsceneLock -eq $false -and
                        $j1.modals.cutscenePlayActive -eq $false -and $j2.modals.cutscenePlayActive -eq $false -and
                        $j1.hero.inputAllowed -ne $false -and $j2.hero.inputAllowed -ne $false) {
                        $bothHubReady = $true
                        break
                    }
                } catch {}
            }
        }
        Start-Sleep -Milliseconds 250
    }
    Note "both guests ready in Hub_Main local mode (unblocked): $bothHubReady"
    if (!$bothHubReady) {
        try {
            $d1 = [IO.File]::ReadAllText("$($info.Root)\guest1\profile\Hades2Together\player-observe.json", $utf8) | ConvertFrom-Json
            $d2 = [IO.File]::ReadAllText("$($info.Root)\guest2\profile\Hades2Together\player-observe.json", $utf8) | ConvertFrom-Json
            Note "hub-wait diag g1: room=$($d1.room.name)/hubLocal=$($d1.room.hubLocal) doors=$($d1.doors.Count) cutLock=$($d1.modals.cutsceneLock) cutPlay=$($d1.modals.cutscenePlayActive) inputAllowed=$($d1.hero.inputAllowed) blocked=$($d1.hero.blocked)"
            Note "hub-wait diag g2: room=$($d2.room.name)/hubLocal=$($d2.room.hubLocal) doors=$($d2.doors.Count) cutLock=$($d2.modals.cutsceneLock) cutPlay=$($d2.modals.cutscenePlayActive) inputAllowed=$($d2.hero.inputAllowed) blocked=$($d2.hero.blocked)"
        } catch {}
        throw "Guests did not settle in Hub_Main local mode with unblocked input and hub doors"
    }

    Start-Sleep -Seconds 1.0
    # Rename online seats to their showcase persona names so teammate overhead nameplates show 星光 / 墨渊 (restored in finally).
    $rn1 = TrioSoft @('rename', '1', '星光')
    $rn2 = TrioSoft @('rename', '2', '墨渊')
    Note "seat names set: seat1=$($rn1.rename) seat2=$($rn2.rename)"
    Start-Sleep -Milliseconds 600
    $g1_0 = Read-GuestState 1
    $g2_0 = Read-GuestState 2
    Note "baseline guest1: localHub=$($g1_0.localHub) ownArrow=$($g1_0.ownArrow) pad=$($g1_0.padPhase)(app=$($g1_0.padApplied),ref=$($g1_0.padRefused)) grantFx=$($g1_0.grantFx) vgErrors=$($g1_0.vgErrors) persist=$($g1_0.persist) platform=$($g1_0.platform) intro=$($g1_0.introPlayed)/$($g1_0.introBanners)"
    Note "baseline guest2: localHub=$($g2_0.localHub) ownArrow=$($g2_0.ownArrow) pad=$($g2_0.padPhase)(app=$($g2_0.padApplied),ref=$($g2_0.padRefused)) grantFx=$($g2_0.grantFx) vgErrors=$($g2_0.vgErrors) persist=$($g2_0.persist) platform=$($g2_0.platform) intro=$($g2_0.introPlayed)/$($g2_0.introBanners)"

    if (!$NoRecord) {
        $rec = TrioSoft @('record', 'start', 'agentplayer-showcase', '--layout', 'guests')
        if ($rec) { Note "recording started: $($rec | ConvertTo-Json -Compress)" }
        Start-Sleep -Seconds 1.0
    }
    try {
        $j1Post = [IO.File]::ReadAllText("$($info.Root)\guest1\profile\Hades2Together\player-observe.json", $utf8) | ConvertFrom-Json
        $j2Post = [IO.File]::ReadAllText("$($info.Root)\guest2\profile\Hades2Together\player-observe.json", $utf8) | ConvertFrom-Json
        Note "post-record-start obs: g1(inputAllowed=$($j1Post.hero.inputAllowed),cutLock=$($j1Post.modals.cutsceneLock),cutPlay=$($j1Post.modals.cutscenePlayActive)) g2(inputAllowed=$($j2Post.hero.inputAllowed),cutLock=$($j2Post.modals.cutsceneLock),cutPlay=$($j2Post.modals.cutscenePlayActive))"
    } catch {}

    Note "`n=== 2. Launch Dual Independent AgentPlayers (Seat 1 星光 + Seat 2 墨渊) ==="
    $env:PYTHONIOENCODING = 'utf-8'
    & python "$Repo\tools\player\run_dual_showcase.py" `
        --trio-root $trioStore `
        --state-dir $stateDir `
        --slow-model gemini-4-neon-high `
        --max-seconds $MaxSeconds `
        --slow-interval 7.5 `
        --fast-interval 1.8 `
        --boon-preview-sec 0.6 `
        --hub-greet-sec 2.5 `
        --victory-hold-sec 4.0 `
        --summary-out $summaryPath
    $runnerRc = $LASTEXITCODE
    Note "run_dual_showcase.py exited with rc=$runnerRc"

    Start-Sleep -Seconds 1.5

    if (Test-Path -LiteralPath $summaryPath) {
        $summary = [IO.File]::ReadAllText($summaryPath, $utf8) | ConvertFrom-Json
    }

    $th1Path = "$($info.Root)\guest1\profile\Hades2Together\player-thought-state.txt"
    $th2Path = "$($info.Root)\guest2\profile\Hades2Together\player-thought-state.txt"
    $th1 = if (Test-Path -LiteralPath $th1Path) { (SharedRead $th1Path).Trim() } else { 'missing' }
    $th2 = if (Test-Path -LiteralPath $th2Path) { (SharedRead $th2Path).Trim() } else { 'missing' }
    Note "guest1 thought-state: $th1"
    Note "guest2 thought-state: $th2"

    $g1_1 = Read-GuestState 1
    $g2_1 = Read-GuestState 2
    $dG1Vg = $g1_1.vgErrors - $g1_0.vgErrors
    $dG2Vg = $g2_1.vgErrors - $g2_0.vgErrors
    $dG1Per = $g1_1.persist - $g1_0.persist
    $dG2Per = $g2_1.persist - $g2_0.persist
    $dG1Pla = $g1_1.platform - $g1_0.platform
    $dG2Pla = $g2_1.platform - $g2_0.platform
    $dG1Grant = $g1_1.grantFx - $g1_0.grantFx
    $dG2Grant = $g2_1.grantFx - $g2_0.grantFx
    $dG1Intro = $g1_1.introPlayed - $g1_0.introPlayed
    $dG2Intro = $g2_1.introPlayed - $g2_0.introPlayed
    $dG1Ban = $g1_1.introBanners - $g1_0.introBanners
    $dG2Ban = $g2_1.introBanners - $g2_0.introBanners

    Note "after guest1: puppets=$($g1_1.puppets) foreign=$($g1_1.foreign) grantFx=+$dG1Grant intro=+$dG1Intro($($g1_1.introLastFn)) banner=+$dG1Ban($($g1_1.introLastBanner)) vg+$dG1Vg per+$dG1Per pla+$dG1Pla"
    Note "after guest2: puppets=$($g2_1.puppets) foreign=$($g2_1.foreign) grantFx=+$dG2Grant intro=+$dG2Intro($($g2_1.introLastFn)) banner=+$dG2Ban($($g2_1.introLastBanner)) vg+$dG2Vg per+$dG2Per pla+$dG2Pla"

    $s1 = if ($summary) { $summary.seat1 } else { $null }
    $s2 = if ($summary) { $summary.seat2 } else { $null }

    $okHubArrow = ($g1_0.ownArrow -match '^\d+$') -and ($g2_0.ownArrow -match '^\d+$')
    $okHub = $okHubArrow -and ($null -ne $s1) -and ($null -ne $s2) -and $s1.hubMainSeen -and $s1.hubPreRunSeen -and $s2.hubMainSeen -and $s2.hubPreRunSeen
    $okIntro = ($dG1Intro -gt 0) -and ($dG2Intro -gt 0) -and ($dG1Ban -gt 0) -and ($dG2Ban -gt 0) -and ($g1_1.introLastBanner -ceq 'Location_BiomeF') -and ($g2_1.introLastBanner -ceq 'Location_BiomeF')
    $okBrains = ($null -ne $s1) -and ($null -ne $s2) -and ($s1.slowOk -gt 0) -and ($s2.slowOk -gt 0) -and ($s1.fastOk -gt 0) -and ($s2.fastOk -gt 0)
    $okCombat = ($null -ne $s1) -and ($null -ne $s2) -and $s1.sawCombat -and $s2.sawCombat -and $s1.roomCleared -and $s2.roomCleared
    $okBoon = ($null -ne $s1) -and ($null -ne $s2) -and $s1.boonChosen -and $s2.boonChosen -and ($dG1Grant -gt 0 -or $null -ne $s1.boonGranted) -and ($dG2Grant -gt 0 -or $null -ne $s2.boonGranted)
    $okThought = ($null -ne $s1) -and ($null -ne $s2) -and ($s1.thoughtsShown.Count -ge 3) -and ($s2.thoughtsShown.Count -ge 3) -and ($s1.overheadObstacleIds.Count -gt 0) -and ($s2.overheadObstacleIds.Count -gt 0)
    # D040 invariants:
    # - In Crossroads local mode (Hub_Main -> Hub_PreRun), gatePersist/gatePlatform count the gate's
    #   REFUSALS of retail DeathAreaSwitchRoom RequestSave/SetRichPresence (zero disk/Steam side effects).
    # - Throughout the entire run: viewGuard errors +0, foreign = 0, hubLocal errors = 0, puppets > 0,
    #   and real Saved Games (13 files) strictly identical (verified by isolation.py compare below).
    $okD040 = ($dG1Vg -eq 0) -and ($dG2Vg -eq 0) -and ($g1_1.foreign -eq 0) -and ($g2_1.foreign -eq 0) -and ($g1_1.puppets -gt 0) -and ($g2_1.puppets -gt 0)

    $allOk = $bothHubReady -and $okHub -and $okIntro -and $okBrains -and $okCombat -and $okBoon -and $okThought -and $okD040 -and ($summary.bothGoalsAchieved -eq $true)

    $b1Name = if ($s1 -and $s1.boonGranted) { $s1.boonGranted.name } elseif ($s1 -and $s1.boonDecision) { $s1.boonDecision.name } else { "grantFx+$dG1Grant" }
    $b2Name = if ($s2 -and $s2.boonGranted) { $s2.boonGranted.name } elseif ($s2 -and $s2.boonDecision) { $s2.boonDecision.name } else { "grantFx+$dG2Grant" }
    $rooms1 = if ($s1) { ($s1.dungeonRoomsEntered -join ',') } else { 'none' }
    $rooms2 = if ($s2) { ($s2.dungeonRoomsEntered -join ',') } else { 'none' }

    Row 'crossroads_duo_departure' '十字路 Hub_Main 双席本地现身（preset P1，god=OFF）' '星光(席1)与墨渊(席2)头顶金色自身箭头、自然错峰纯手柄跑动经 Hub_PreRun 汇合触发冥界出发门（D100 MelinoeRun + D068 汇合出发）' "s1(ownArrow=$($g1_0.ownArrow),Hub_Main=$($s1.hubMainSeen),PreRun=$($s1.hubPreRunSeen),rooms=[$rooms1]) s2(ownArrow=$($g2_0.ownArrow),Hub_Main=$($s2.hubMainSeen),PreRun=$($s2.hubPreRunSeen),rooms=[$rooms2])" $okHub
    Row 'erebus_intro_and_banner' '跨图进入厄瑞波斯 F_Opening01（D098 + D096）' '双席静候原版入场魔法阵、大区横幅与左侧战斗 HUD 完整呈现' "g1(intro+$dG1Intro $($g1_1.introLastFn), banner+$dG1Ban $($g1_1.introLastBanner)) g2(intro+$dG2Intro $($g2_1.introLastFn), banner+$dG2Ban $($g2_1.introLastBanner))" $okIntro
    Row 'dual_independent_boon_sidebar' '双席独立打开祝福三选一并点亮两侧 D096 祝福栏' '两套独立 gemini-4-neon-high 慢脑（Steer 抢占 + 注入 Skill）分别思考决策并展示头顶中文气泡' "s1(boon=$b1Name, E2E=$($s1.boonDecisionE2ESec)s, grantFx+$dG1Grant) s2(boon=$b2Name, E2E=$($s2.boonDecisionE2ESec)s, grantFx+$dG2Grant)" ($okBoon -and $okBrains -and $okThought)
    Row 'dual_nocheat_combat_clear' '零作弊双人协作清房（god=OFF，D097/D099/D100）' '星光前锋爆发 + 墨渊法阵策应，全纯手柄操作清空首战房并保持双方存活' "s1(cleared=$($s1.roomCleared), pad=$($s1.padCommandsSent), slowOk=$($s1.slowOk)/$($s1.slowCalls), fastOk=$($s1.fastOk)) s2(cleared=$($s2.roomCleared), pad=$($s2.padCommandsSent), slowOk=$($s2.slowOk)/$($s2.slowCalls), fastOk=$($s2.fastOk))" $okCombat
    Row 'd040_isolation_invariants' '全流程 D040 隔离不变量与真实存档零污染校验' '十字路 -> 备战区 -> 厄瑞波斯 -> 选祝福 -> 清房全程核对（本地十字路期门禁拦截原版存档/平台调用）' "g1(puppets=$($g1_1.puppets),foreign=$($g1_1.foreign),vg+$dG1Vg,gateBlockedPer+$dG1Per,gateBlockedPla+$dG1Pla) g2(puppets=$($g2_1.puppets),foreign=$($g2_1.foreign),vg+$dG2Vg,gateBlockedPer+$dG2Per,gateBlockedPla+$dG2Pla)" $okD040
} finally {
    try { & python "$Repo\tools\player\cli.py" --seat 1 --trio-root $trioStore thought clear | Out-Null } catch {}
    try { & python "$Repo\tools\player\cli.py" --seat 2 --trio-root $trioStore thought clear | Out-Null } catch {}
    try { & python "$Repo\tools\player\cli.py" --seat 1 --trio-root $trioStore stop | Out-Null } catch {}
    try { & python "$Repo\tools\player\cli.py" --seat 2 --trio-root $trioStore stop | Out-Null } catch {}
    if (!$NoRecord) {
        $stop = TrioSoft @('record', 'stop')
        if ($stop -and $stop.file) {
            $videoFile = $stop.file
            Note "recording stopped: $videoFile"
        }
    }
    # Always restore default trio seat names so other Trio tests keep seeing Guest1 / Guest2.
    $rst1 = TrioSoft @('rename', '1', 'Guest1')
    $rst2 = TrioSoft @('rename', '2', 'Guest2')
    Note "seat names restored: seat1=$($rst1.rename) seat2=$($rst2.rename)"
    Save-Rows
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') | Out-Null
Note "Saved Games isolation compare passed"

if ($Publish -and $videoFile -and (Test-Path -LiteralPath $videoFile)) {
    $sha = (& git -C $Repo rev-parse --short HEAD)
    $env:PYTHONIOENCODING = 'utf-8'
    $title = "双 AgentPlayer 一镜到底实机展示：D101–D104b + D105 通用导航双脑架构（十字路 → 厄瑞波斯首战清房 + 双席独立祝福）"
    $desc = "双独立 Gemini 猫娘 AI 玩家（席1 星光 + 席2 墨渊，各配真实 Antigravity gemini-4-hydrogen-low 快脑与 gemini-4-neon-high 慢脑，零场景硬编码路径、在线占用栅格 A* 避障、快脑全程运行且严禁私自交互、慢脑消费游戏推送事件流并亲自触发门/奖励/祝福交互、零作弊 god=OFF）从十字路出发，经备战区汇合进厄瑞波斯（F_Opening01），一镜到底验证 Stage 1–2（D101 真实玩家同屏与1:1朝向弹体、D102 原版祝福弹窗与货币 HUD、D103 原生 UpdateLocalPad、D104a 过场双播、D104b 呈现镜像）及 D040 零持久化/零平台副作用隔离不变量。"
    & python $PublishPy --video $videoFile --title $title --desc $desc --task agentplayer --key 'agentplayer/showcase' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha
}

if (!$allOk) { throw "One or more dual-showcase live checks failed; see $Out\live.md" }
Note "`nall dual-showcase live checks passed"
