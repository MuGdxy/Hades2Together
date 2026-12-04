# M0 Milestone S9-S11 orthogonal live acceptance on the resident trio (D059/D035/D038/D053):
#   s9   9.1 Final Chronos Phase 3 InfiniteDeathDefiance, 9.2 Chronos kill -> I_PostBoss01,
#        9.3 ZagreusPastMeeting06 (seat 2 initiator) -> I_ChronosFlashback01 (D061-8),
#        9.4 I_ChronosFlashback01 (HadesHideAndSeek01, MelinoeHideAndSeek01, 420896 -> I_DeathAreaRestored),
#        9.5 TrueEnding01, 9.6 UseFamilyRescue -> TrueEnding02, 9.7 family talks & hallway blocks,
#        9.8 SeleneTrueEnding01 -> EndCredits01
#   s10  10.1 EndCredits01 TrueEndingFinale01 -> scroll, 10.2 credits=done -> ReachedTrueEnding -> Hub_Main,
#        10.3 Hub_PreRun surface door 555784 unlocked
#   s11  11.1 NeoChronosAboutTartarus01, 11.2 NeoChronosAboutOlympus01, 11.3 MorosPostTrueEnding02,
#        11.4 buy Taverna / BathHouse / ToolFishingRod / FishingPoint, 11.5 mainline gift sampling
#        (HecateGift08, MorosGift09, HeraclesGift03), 11.6 epilogue dialogue chain (8 lines),
#        11.7 MorosAboutEpilogueProgress01, 11.8 G-biome 3-room BlockDeathKeepsake -> FatesEpilogue01,
#        11.9 QuestRescueFatesTrue cashout (per-seat WeaponPointsRare +3)
# Run inside trio lock:
#   .\tools\h2t.ps1 trio run --owner mrun-b --expect 50m --wait 3600 --cmd "& .\tools\milestone\live-mrun-s9s11.ps1 -Out <dir> -Only s9,s10,s11 -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-mrun-s9s11",
    [string[]]$Only = @('s9', 's10', 's11'),
    [switch]$NoRecord,
    [switch]$Publish
)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
New-Item -ItemType Directory -Force -Path $Out | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Out 'files') | Out-Null
. "$PSScriptRoot\live-common.ps1"
. "$PSScriptRoot\boss-common.ps1"

$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
$videos = New-Object Collections.Generic.List[object]
if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }

function ProfileFile([string]$Instance, [string]$Name) {
    $path = "$package\$Instance\profile\Hades2Together\$Name"
    if (!(Test-Path -LiteralPath $path)) { return '' }
    $until = [DateTime]::UtcNow.AddSeconds(2)
    while ($true) {
        try {
            $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
            try { return ((New-Object IO.StreamReader($stream)).ReadToEnd()).Trim() } finally { $stream.Dispose() }
        } catch { if ([DateTime]::UtcNow -ge $until) { throw }; Start-Sleep -Milliseconds 50 }
    }
}
function Snap([string]$Tag) {
    foreach ($pair in @(@('server', 'status.txt'), @('server', 'dual-reset-status.txt'), @('guest1', 'view-status.txt'), @('guest2', 'view-status.txt'))) {
        [IO.File]::WriteAllText((Join-Path $Out "files\$Tag-$($pair[0])-$($pair[1])"), (ProfileFile $pair[0] $pair[1]), $utf8)
    }
}
function StatusLine([string]$Instance, [string]$File, [string]$Prefix, [int]$Seconds = 5) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $line = @((ProfileFile $Instance $File) -split "`r?`n" | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0]
        if ($line) { return $line }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $until)
    return $null
}
function ServerLine([string]$Prefix) { return StatusLine 'server' 'status.txt' $Prefix }
function GuestLine([int]$Seat, [string]$Prefix) { return StatusLine "guest$Seat" 'view-status.txt' $Prefix }
function Field([string]$Line, [string]$Name) { if ($Line -cmatch "(?:\A|[ ,])$Name=([^,\s]+)") { return $Matches[1] }; return $null }
function Num($v) { if ("$v" -match '\A-?[0-9.]+\z') { return [double]"$v" }; return 0 }

function SavedGamesSig {
    $dir = Join-Path $env:USERPROFILE 'Saved Games\Hades II'
    if (!(Test-Path -LiteralPath $dir)) { return 'missing' }
    return ((Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue | Sort-Object FullName | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" }) -join "`n")
}
$script:savedGamesBase = SavedGamesSig

function Guard([int]$Seat) { return Num (Field (GuestLine $Seat 'viewGuard ') 'errors') }
function Puppets([int]$Seat) { return Num (Field (GuestLine $Seat 'puppets count=') 'count') }
function HubPeers([int]$Seat) { return Num (Field (GuestLine $Seat 'hubPeers ') 'drawn') }
function HubLocalErrors([int]$Seat) { return Num (Field (GuestLine $Seat 'hubLocal ') 'errors') }
function Baseline {
    $iso = Trio @('isolation')
    return @{
        g1 = (Guard 1); g2 = (Guard 2)
        p1 = [int]($iso.guest1.sinceReset.gatePersist); pl1 = [int]($iso.guest1.sinceReset.gatePlatform)
        p2 = [int]($iso.guest2.sinceReset.gatePersist); pl2 = [int]($iso.guest2.sinceReset.gatePlatform)
    }
}
function Rule9([hashtable]$Base, [string]$Tag, [switch]$HubMode) {
    $d1, $d2 = ((Guard 1) - $Base.g1), ((Guard 2) - $Base.g2)
    $iso = Trio @('isolation')
    $dp1 = [int]$iso.guest1.sinceReset.gatePersist - $Base.p1
    $dpl1 = [int]$iso.guest1.sinceReset.gatePlatform - $Base.pl1
    $dp2 = [int]$iso.guest2.sinceReset.gatePersist - $Base.p2
    $dpl2 = [int]$iso.guest2.sinceReset.gatePlatform - $Base.pl2
    $sgOk = ((SavedGamesSig) -ceq $script:savedGamesBase)
    if ($HubMode) {
        $h1, $h2 = (HubPeers 1), (HubPeers 2)
        $pp1, $pp2 = (Puppets 1), (Puppets 2)
        $he1, $he2 = (HubLocalErrors 1), (HubLocalErrors 2)
        $drawnOk = ($h1 -gt 0 -or $pp1 -gt 0) -and ($h2 -gt 0 -or $pp2 -gt 0)
        # D040 in Hub local mode: gatePersist/gatePlatform count refusals blocked at the gate (live-hub.ps1:177).
        $ok = @((Check $drawnOk "$Tag rule 9 (hub): both guests draw (hubPeers $h1/$h2, puppets $pp1/$pp2)"),
            (Check ($d1 -le 0 -and $d2 -le 0) "$Tag rule 9: viewGuard +$d1/+$d2"),
            (Check ($he1 -eq 0 -and $he2 -eq 0) "$Tag hubLocal errors=$he1/$he2"),
            (Check $sgOk "$Tag D040 Saved Games unchanged (gate refused persist +$dp1/+$dp2 platform +$dpl1/+$dpl2)")) -notcontains $false
        return @($ok, "hubPeers $h1/$h2 puppets $pp1/$pp2，viewGuard +$d1/+$d2，hubErr $he1/$he2，门禁拦下 persist+$dp1/+$dp2 platform+$dpl1/+$dpl2，真存档未变=$sgOk")
    } else {
        $pp1, $pp2 = (Puppets 1), (Puppets 2)
        $isoOk = ($dp1 -eq 0) -and ($dpl1 -eq 0) -and ($dp2 -eq 0) -and ($dpl2 -eq 0)
        $ok = @((Check ($pp1 -gt 0 -and $pp2 -gt 0) "$Tag rule 9: both windows draw puppets ($pp1, $pp2)"),
            (Check ($d1 -le 0 -and $d2 -le 0) "$Tag rule 9: viewGuard +$d1/+$d2"),
            (Check ($isoOk -and $sgOk) "$Tag D040 view isolation persist+$dp1/+$dp2 platform+$dpl1/+$dpl2 savedOk=$sgOk")) -notcontains $false
        return @($ok, "木偶 $pp1/$pp2，viewGuard +$d1/+$d2，隔离 persist+$dp1/+$dp2 platform+$dpl1/+$dpl2，真存档未变=$sgOk")
    }
}

function Wallet([int]$Seat, [string]$Res) {
    $r = Trio @('wallet', "$Seat", $Res)
    $line = @($r.rows | Where-Object { $_ -cmatch "^seat$Seat\b" })[0]
    $v = Field $line $Res
    if ($null -eq $v -or $v -ceq 'nil') { return 0 }
    return [int]$v
}
function HubGet([int]$Seat, [string]$Path) { return "$((Trio @('hub', 'get', "$Seat", $Path) -Soft).reply)" }
function WaitHubGet([int]$Seat, [string]$Path, [string]$Pattern, [int]$Seconds = 120) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do { $v = HubGet $Seat $Path; if ($v -cmatch $Pattern) { return $v }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    return $v
}
function WaitBuyDone([string]$Item, [int]$Seconds = 45) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $bs = Trio @('buy', 'status') -Soft
        $line = if ($bs) { "$($bs.rows -join ' ')" } else { '' }
        if ($line -cmatch "pending=none\b" -and $line -cmatch "item=$Item\b") { return $line }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $until)
    return $line
}
function WaitChecks([int]$MinChecks = 2, [int]$Seconds = 40) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $c1 = Num (Field (GuestLine 1 'hubCheck ') 'checks')
        $c2 = Num (Field (GuestLine 2 'hubCheck ') 'checks')
        if ($c1 -ge $MinChecks -and $c2 -ge $MinChecks) { return }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $until)
}
function WaitNoSeatBlock([int]$Seat, [string]$Reason, [int]$Seconds = 35) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $line = ServerLine 'seatInputBlock '
        if (!$line -or $line -cnotmatch "${Seat}:[^ ]*${Reason}") { return $true }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $until)
    return $false
}
function StoryRows { return "$((Trio @('story', 'status')).rows -join ' | ')" }

function Advance-TalkUntil([scriptblock]$StopCond, [int[]]$Seats = @(1, 2), [int]$Seconds = 150) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    $adv = 0
    $seen1 = $null; $seen2 = $null
    do {
        $v1, $v2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
        if ((Field $v1 'shown') -ceq 'true' -and -not $seen1) { $seen1 = $v1 }
        if ((Field $v2 'shown') -ceq 'true' -and -not $seen2) { $seen2 = $v2 }
        if (& $StopCond) { return @{ ok = $true; adv = $adv; g1 = $seen1; g2 = $seen2 } }
        $cb = ServerLine 'cutsceneBarrier '
        if ($cb -and $cb -cmatch 'active=true id=(\d+) .* watching=([0-9,]+) .* cue=none\b') {
            $cid = $Matches[1]
            foreach ($seat in ($Matches[2] -split ',')) {
                if ($seat -cmatch '\A[1-9]\d*\z') { $null = Trio @('cutscene', 'done', $seat, $cid) -Soft }
            }
            continue
        }
        foreach ($s in $Seats) {
            $null = Trio @('talk', "$s", 'advance') -Soft
        }
        $adv++
        Start-Sleep -Milliseconds 350
    } while ([DateTime]::UtcNow -lt $until)
    return @{ ok = $false; adv = $adv; g1 = $seen1; g2 = $seen2 }
}

function Close-RunClear([int]$Seconds = 120) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $rc = Trio @('runclear', 'status') -Soft
        $rcText = if ($rc) { "$($rc.header) $($rc.rows -join ' ')" } else { '' }
        if ($rcText -cmatch 'active=true|phase=open|phase=closing') {
            $null = Trio @('runclear', 'close', '1') -Soft
            $null = Trio @('runclear', 'close', '2') -Soft
            $until2 = [DateTime]::UtcNow.AddSeconds(30)
            do {
                $rc2 = Trio @('runclear', 'status') -Soft
                $t2 = if ($rc2) { "$($rc2.header) $($rc2.rows -join ' ')" } else { '' }
                if ($t2 -cmatch 'active=false|phase=idle|phase=none') { return "runclear:$t2" }
                $null = Trio @('runclear', 'close', '1') -Soft
                $null = Trio @('runclear', 'close', '2') -Soft
                Start-Sleep -Milliseconds 300
            } while ([DateTime]::UtcNow -lt $until2)
            return "runclear-timeout:$t2"
        }
        $bs = Trio @('screen', 'status') -Soft
        if ($bs -and $bs.server.screen.runClear -ceq 'true') {
            $null = Trio @('screen', 'close', 'runclear', '--timeout', '30') -Soft
            return 'screen:closed'
        }
        $null = Trio @('talk', '1', 'advance') -Soft
        $null = Trio @('talk', '2', 'advance') -Soft
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    return 'timeout'
}

function Vote-Exit([int]$Initiator, [int]$Confirmer, [string]$TargetMap, [string]$DoorId = '', [int]$Timeout = 45) {
    $until = [DateTime]::UtcNow.AddSeconds($Timeout)
    do {
        $m = (Read-State @('map')).map
        if ($m -ceq $TargetMap) { return 'arrived' }
        $ev = ServerLine 'exitVote '
        if ($ev -cmatch 'phase=voting') {
            $null = Trio @('exit', "$Confirmer", 'confirm') -Soft
            Start-Sleep -Milliseconds 300
            continue
        }
        $startArgs = if ($DoorId) { @('exit', "$Initiator", 'start', $DoorId) } else { @('exit', "$Initiator", 'start') }
        $null = Trio $startArgs -Soft
        Start-Sleep -Milliseconds 300
        $ev2 = ServerLine 'exitVote '
        if ($ev2 -cmatch 'phase=voting') {
            $null = Trio @('exit', "$Confirmer", 'confirm') -Soft
        }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $until)
    $evEnd = ServerLine 'exitVote '
    $erEnd = ServerLine "exitRequest seat=$Initiator "
    Note "Vote-Exit timeout target=$TargetMap door=$DoorId | $evEnd | $erEnd"
    return "timeout:$evEnd|$erEnd"
}

$sectionZh = @{
    s9  = 'M0 S9 终局与回忆（9.1 最终克洛诺斯无限抗拒、9.2 击杀进卧室、9.3 06→回忆房、9.4 回忆→恢复之家、9.5-9.8 家人对白与塞勒涅进片尾）'
    s10 = 'M0 S10 片尾（10.1 终局对白与全端滚动、10.2 片尾自然完成写真结局回营、10.3 地表门解锁）'
    s11 = 'M0 S11 尾声（11.1-11.3 尾声解锁、11.4 设施与钓竿、11.5 主线送礼抽样、11.6 尾声对白链、11.7 进度句、11.8 G区三房莫洛斯信物与命运三女神、11.9 领奖）'
}

function Publish-Section([string]$Sec, [string]$VideoFile, [object[]]$SecRows) {
    if (!$Publish -or !$VideoFile -or !(Test-Path -LiteralPath $VideoFile)) { return }
    $rbPath = Join-Path $Out "readbacks-$Sec.json"
    [IO.File]::WriteAllText($rbPath, $(if ($SecRows.Count) { ConvertTo-Json -InputObject $SecRows -Depth 4 } else { '[]' }), $utf8)
    $bad = @($SecRows | Where-Object { !$_.ok }).Count
    $verdict = if ($bad) { "失败 $bad/$($SecRows.Count) 条" } else { "通过 $($SecRows.Count) 条" }
    $title = "$($sectionZh[$Sec])，$verdict"
    $desc = "M0 后半段实机正交验收（tools/milestone/live-mrun-s9s11.ps1，段 $Sec，目录 $(Split-Path $Out -Leaf)）。每条边均为 CLI 预设/前态 + 单个原版动作 + 带超时状态轮询，读回权威与两访客窗口（木偶/同伴绘制、viewGuard 增量 0、隔离增量 0）。"
    $sha = (& git -C $Repo rev-parse --short HEAD)
    $env:PYTHONIOENCODING = 'utf-8'
    $pubOut = (& python $PublishPy --video $VideoFile --title $title --desc $desc --task mrun --key "mrun/$Sec" --readbacks $rbPath --commit $sha 2>&1 | Out-String)
    Note "publish mrun/$Sec`: $($pubOut.Trim())"
}

function Section([string]$Label, [scriptblock]$Body) {
    if ($Only -notcontains $Label -and $Only -notcontains 'all') { return }
    Note "`n# section $Label"
    $beforeFail = $script:failures.Count
    $rowStart = $script:rows.Count
    if (!$NoRecord) { $null = Trio @('record', 'start', "mrun-$Label") -Soft }
    try { & $Body } catch { Note "**ERROR** $Label`: $($_.Exception.Message)"; $script:failures += "$Label error: $($_.Exception.Message)" }
    finally {
        $stop = $null
        if (!$NoRecord) {
            $stop = Trio @('record', 'stop') -Soft
            $videos.Add([ordered]@{ label = "mrun-$Label"; ok = ($script:failures.Count -eq $beforeFail); stop = $stop })
            [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $videos.ToArray() -Depth 6), $utf8)
        }
        Save-Rows
        $secRows = @()
        for ($i = $rowStart; $i -lt $script:rows.Count; $i++) { $secRows += $script:rows[$i] }
        if ($stop -and $stop.file) { Publish-Section $Label $stop.file $secRows }
    }
}

# ================================================================================================
# S9: Finale & Remembrance (9.1 - 9.8)
# ================================================================================================
Section 's9' {
    # ---- 9.1 Final Chronos Phase 3 + InfiniteDeathDefiance ----
    Note "## 9.1 Final Chronos (P9, Phases=3) -> Phase 3 -> InfiniteDeathDefiance on seat 2"
    $null = Trio @('godkeep', 'on')
    $null = Trio @('reset', 'new', 'I_Boss01', '--preset', 'P9')
    $null = Trio @('wait', 'guests=I_Boss01', '--timeout', '90')
    $null = Trio @('god', 'all', 'lock')
    # Advance boss intro dialogue if any until stage >= 1
    $null = Advance-TalkUntil {
        $rb0 = Trio @('boss', 'status', '--unit', 'Chronos') -Soft
        $u0 = if ($rb0) { Main-Unit $rb0 'Chronos' } else { $null }
        return ($u0 -and (Num $u0.stage) -ge 1 -and $u0.invulnerable -ceq 'none')
    } @(1, 2) 90
    $gCh = @{ boss = 'Chronos'; line = '' }
    # Push to Phase 3 (stage 7, phase 3/3); advance Phase 2->3 transition dialogue when invulnerable=PlayTextLines
    $phase3 = $null
    for ($step = 0; $step -lt 80; $step++) {
        $rb = Trio @('boss', 'status', '--unit', 'Chronos') -Soft
        $u = if ($rb) { Main-Unit $rb 'Chronos' } else { $null }
        if (!$u) { Start-Sleep -Milliseconds 300; continue }
        if ((Num $u.phase) -ge 3 -and $u.invulnerable -ceq 'none') { $phase3 = $u; break }
        if ($u.invulnerable -cmatch 'PlayTextLines') {
            $null = Trio @('talk', '1', 'advance') -Soft
            $null = Trio @('talk', '2', 'advance') -Soft
            Start-Sleep -Milliseconds 350
            continue
        }
        if ($u.invulnerable -cne 'none' -or $u.reachedEnd -ceq 'true') {
            $null = Trio @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', 'Chronos', '--timeout', '15') -Soft
            continue
        }
        if ([string]$u.end -cmatch '\Ahealth:') {
            $nextSt = [int]$u.stage + 1
            $null = Trio @('boss', 'phase', "$nextSt", '--unit', 'Chronos', '--timeout', '30') -Soft
        } else {
            $null = Trio @('wait', 'boss', 'stage', '>', "$($u.stage)", '--unit', 'Chronos', '--timeout', '30') -Soft
        }
    }
    # Release any D093 PhaseTransition cutscene barrier (cue=none, invulnHeroes) before lethal hits.
    $cbUntil = [DateTime]::UtcNow.AddSeconds(15)
    do {
        Clear-BossCutsceneBarrier
        $cb = ServerLine 'cutsceneBarrier '
        if (-not $cb -or $cb -cnotmatch 'active=true') { break }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $cbUntil)
    $b = Baseline
    # Trigger two consecutive lethal hits on seat 2 with god off: must survive via InfiniteDeathDefiance (heals ~90% MaxHealth, increments LastStandsUsed, never goes down)
    $ls0 = [int](Num ((Trio @('state', 'get', '--seat', '2', 'CurrentRun.Hero.LastStandsUsed') -Soft).values.'CurrentRun.Hero.LastStandsUsed'))
    $null = Trio @('god', '2', 'off')
    $hpAfterList = @()
    $downLine = ''
    for ($hit = 1; $hit -le 2; $hit++) {
        $wantLs = $ls0 + $hit
        $until = [DateTime]::UtcNow.AddSeconds(30)
        $hpHit = 0
        $lsCur = $ls0
        $lastHurtAt = [DateTime]::MinValue
        do {
            Clear-BossCutsceneBarrier
            if (([DateTime]::UtcNow - $lastHurtAt).TotalSeconds -ge 2.0 -and $lsCur -lt $wantLs) {
                $null = Trio @('hp', '2', '1')
                $hurtRes = Trio @('hurt', '2', '50')
                $lastHurtAt = [DateTime]::UtcNow
                Start-Sleep -Milliseconds 400
            }
            $lsCur = [int](Num ((Trio @('state', 'get', '--seat', '2', 'CurrentRun.Hero.LastStandsUsed') -Soft).values.'CurrentRun.Hero.LastStandsUsed'))
            $downLine = ServerLine 'down '
            $heroLine = @((ProfileFile 'server' 'status.txt') -split "`r?`n" | Where-Object { $_ -cmatch '\Ahero .* seat=2\b' })[0]
            if ($heroLine -cmatch 'hp=([0-9.]+)/([0-9.]+)') {
                $hpHit = [double]$Matches[1]
            }
            if ($lsCur -ge $wantLs -and $hpHit -ge 20) { break }
            Start-Sleep -Milliseconds 300
        } while ([DateTime]::UtcNow -lt $until)
        $hpAfterList += $hpHit
        if ($hit -eq 1) { Start-Sleep -Milliseconds 4000 }
    }
    $ls1 = [int](Num ((Trio @('state', 'get', '--seat', '2', 'CurrentRun.Hero.LastStandsUsed') -Soft).values.'CurrentRun.Hero.LastStandsUsed'))
    $hpAfter = ($hpAfterList | Measure-Object -Minimum).Minimum
    $null = Trio @('god', 'all', 'lock')
    $r9 = Rule9 $b '9.1'
    $ok91 = @((Check ($phase3 -and (Num $phase3.phase) -eq 3 -and (Num $phase3.phases) -eq 3) "9.1 Chronos reached phase 3/3 ($(Unit-Text $phase3))"),
        (Check ($hpAfter -ge 20 -and $ls1 -ge ($ls0 + 2) -and $downLine -cnotmatch '(\A|,)2:down') "9.1 seat 2 survived 2x lethal hits via InfiniteDeathDefiance (hpAfter=$($hpAfterList -join '/'); LastStandsUsed $ls0->$ls1; $downLine)"),
        $r9[0]) -notcontains $false
    Row '9.1 最终克洛诺斯第3相无限死亡抗拒' 'P9（止时已买+HecateMissing）在 I_Boss01，推进至第3相' "席2 关无敌、连续两次设为1血并 hurt 2 50" "Phase=$($phase3.phase)/$($phase3.phases)，席2 两次触发无限抗拒 LastStandsUsed $ls0->$ls1、回血 hp=$($hpAfterList -join '/')（未倒地）；$($r9[1])" $ok91

    # ---- 9.2 Kill final Chronos -> close runclear -> exit to I_PostBoss01 ----
    Note "## 9.2 Final Chronos kill -> runclear -> I_PostBoss01"
    $null = Push-LastStage $gCh
    $b = Baseline
    $null = Trio @('boss', 'kill', '--unit', 'Chronos', '--timeout', '30')
    $rcRes = Close-RunClear 120
    $null = Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'Chronos', '--timeout', '60') -Soft
    # Take MixerIBossDrop if blocking exit, then exit vote -> I_PostBoss01
    $rw = Trio @('wait', 'reward', '--timeout', '20') -Soft
    if ($rw -and $rw.value) {
        $null = Trio @('reward', 'take', '1', "$($rw.value)") -Soft
        $null = Trio @('reward', 'take', '2', "$($rw.value)") -Soft
    }
    $null = Trio @('wait', 'door=unlocked', '--timeout', '30') -Soft
    $null = Vote-Exit 1 2 'I_PostBoss01' '' 60
    $null = Trio @('wait', 'map=I_PostBoss01', '--timeout', '60') -Soft
    $null = Trio @('wait', 'guests=I_PostBoss01', '--timeout', '60') -Soft
    $st = Read-State @('map', 'CurrentRun.Cleared')
    $r9 = Rule9 $b '9.2'
    $ok92 = @((Check ($st.map -ceq 'I_PostBoss01') "9.2 reached I_PostBoss01 (map=$($st.map))"),
        (Check ($st['CurrentRun.Cleared'] -ceq 'true') "9.2 CurrentRun.Cleared=true"),
        $r9[0]) -notcontains $false
    Row '9.2 击杀最终克洛诺斯进卧室' '9.1 后态推进到最终克洛诺斯末段' "boss kill → 关结算（$rcRes）→ 跨图投票进门" "map=$($st.map) Cleared=$($st['CurrentRun.Cleared'])；$($r9[1])" $ok92

    # ---- 9.3 KEY FOCUS: ZagreusPastMeeting06 (seat 2 initiator) -> I_ChronosFlashback01 ----
    Note "## 9.3 ZagreusPastMeeting06 (seat 2 initiator) -> ChronosSanctumExitPresentation -> I_ChronosFlashback01"
    $null = Trio @('reset', 'new', 'I_PostBoss01', '--preset', 'P9')
    $null = Trio @('wait', 'guests=I_PostBoss01', '--timeout', '90')
    $null = Trio @('god', 'all', 'off')
    # Bed -> Mirror
    $null = Trio @('teleport', '2', 'near', '310036')
    $null = Trio @('use', '2', '310036')
    $null = Trio @('wait', 'field', 'CurrentRun.UseRecord.DreamBed01', '>=', '1', '--timeout', '30')
    $null = Trio @('wait', 'field', 'CurrentRun.CurrentRoom.InDreamState', '==', 'true', '--timeout', '30') -Soft
    $null = WaitNoSeatBlock 2 'MelUsedSystemObject' 30
    $null = Trio @('teleport', '2', 'near', '741588')
    $null = Trio @('use', '2', '741588')
    $null = Trio @('wait', 'field', 'CurrentRun.UseRecord.NightMirror01', '>=', '1', '--timeout', '30')
    $null = WaitNoSeatBlock 2 'MelUsedSystemObject' 45
    # Both seats gather at NPC_Zagreus_Past_01; SEAT 2 initiates ZagreusPastMeeting06!
    $null = Trio @('teleport', '1', 'near', 'NPC_Zagreus_Past_01')
    $null = Trio @('teleport', '2', 'near', 'NPC_Zagreus_Past_01')
    $b = Baseline
    $null = Trio @('talk', '2', 'use', 'NPC_Zagreus_Past_01')
    $res = Advance-TalkUntil {
        $m = (Read-State @('map')).map
        return ($m -ceq 'I_ChronosFlashback01')
    } @(2, 1) 180
    $null = Trio @('wait', 'guests=I_ChronosFlashback01', '--timeout', '90') -Soft
    $wfb = Trio @('wait', 'flashback=on', '--timeout', '60') -Soft
    Snap '9.3-flashback'
    $srows = StoryRows
    $f1, $f2 = (GuestLine 1 'storyFlashback '), (GuestLine 2 'storyFlashback ')
    $st = Read-State @('map', 'GameState.TextLinesRecord.ZagreusPastMeeting06')
    $r9 = Rule9 $b '9.3'
    $ok93 = @((Check ($st.map -ceq 'I_ChronosFlashback01') "9.3 transitioned to I_ChronosFlashback01 (map=$($st.map))"),
        (Check ($st['GameState.TextLinesRecord.ZagreusPastMeeting06'] -ceq 'true') "9.3 ZagreusPastMeeting06 recorded"),
        (Check ([bool]$wfb) "9.3 flashback=on on all 3 ends"),
        (Check ($srows -cmatch 'flashback state=on by=2 why=initiator' -and $srows -cmatch 'hidden=1\b') "9.3 seat 2 plays Chronos as initiator, seat 1 hidden ($srows)"),
        (Check ($f2 -cmatch 'own=form' -and $f1 -cmatch 'own=hidden' -and $f1 -cmatch 'puppets=2:form') "9.3 guest 2 wears Chronos form, guest 1 hidden drawing seat 2 ($f1; $f2)"),
        (Check ($r9[1] -notmatch 'viewGuard \+[1-9]') "9.3 viewGuard +0")) -notcontains $false
    Row '9.3 06 对白直达回忆房（重点）' 'P9 在 I_PostBoss01，席2 用床+镜，两席近 NPC_Zagreus_Past_01' "席2 发起 talk 2 use NPC_Zagreus_Past_01 推进 ZagreusPastMeeting06（$($res.adv) 次）" "map=$($st.map)，$srows；G1 $f1；G2 $f2；$($r9[1])" $ok93

    # ---- 9.4 I_ChronosFlashback01: HadesHideAndSeek01 -> MelinoeHideAndSeek01 -> exit 420896 -> I_DeathAreaRestored ----
    Note "## 9.4 I_ChronosFlashback01 (HadesHideAndSeek01 -> MelinoeHideAndSeek01 -> 420896 -> I_DeathAreaRestored)"
    # Wait for StartRoom / SetupFlashback03 to finish and StartEncounter(Empty) to unlock exit 420896 BEFORE talking to Hades
    # (otherwise UseNPCPostTextLines fires UnlockRoomExits while StartRoom is still inside SetupFlashback03).
    $null = WaitNoSeatBlock 1 'StartRoom' 45
    $null = WaitNoSeatBlock 2 'SetupFlashback03' 45
    $null = Trio @('wait', 'door=unlocked', '--timeout', '30') -Soft
    $b = Baseline
    # 9.4a HadesHideAndSeek01
    $null = Trio @('npc', 'queue', 'NPC_Hades_02', 'HadesHideAndSeek01', '2') -Soft
    $null = Trio @('teleport', '2', 'near', 'NPC_Hades_02')
    $null = Trio @('talk', '2', 'use', 'NPC_Hades_02')
    $resH = Advance-TalkUntil {
        $v = (Read-State @('GameState.TextLinesRecord.HadesHideAndSeek01'))['GameState.TextLinesRecord.HadesHideAndSeek01']
        $ts = ServerLine 'talk '
        return ($v -ceq 'true' -and $ts -cmatch 'phase=idle')
    } @(2) 120
    # 9.4b MelinoeHideAndSeek01 -> flashback=none
    $null = Trio @('npc', 'queue', 'NPC_Melinoe_Story_01', 'MelinoeHideAndSeek01', '2') -Soft
    $null = Trio @('teleport', '2', 'near', 'NPC_Melinoe_Story_01')
    $null = Trio @('talk', '2', 'use', 'NPC_Melinoe_Story_01')
    $resM = Advance-TalkUntil {
        $w = Trio @('wait', 'flashback=none', '--timeout', '2') -Soft
        return [bool]$w
    } @(2) 180
    $srowsEnd = StoryRows
    $f1e, $f2e = (GuestLine 1 'storyFlashback '), (GuestLine 2 'storyFlashback ')
    # 9.4c Exit door 420896 -> I_DeathAreaRestored (wait for MelBackToBedroomPresentation's ~10.5s wakeup & talk idle)
    $untilWake = [DateTime]::UtcNow.AddSeconds(30)
    do {
        if ((ServerLine 'talk ') -cmatch 'phase=idle' -and (WaitNoSeatBlock 2 'MelBackToBedroomPresentation' 1)) { break }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $untilWake)
    $null = Trio @('teleport', '2', 'near', '420896')
    $null = Trio @('teleport', '1', 'near', '420896')
    $null = Vote-Exit 2 1 'I_DeathAreaRestored' '420896' 60
    $null = Trio @('wait', 'map=I_DeathAreaRestored', '--timeout', '90') -Soft
    $null = Trio @('wait', 'guests=I_DeathAreaRestored', '--timeout', '90') -Soft
    $st = Read-State @('map', 'GameState.TextLinesRecord.HadesHideAndSeek01', 'GameState.TextLinesRecord.MelinoeHideAndSeek01')
    $r9 = Rule9 $b '9.4'
    $ok94 = @((Check ($st['GameState.TextLinesRecord.HadesHideAndSeek01'] -ceq 'true') "9.4 HadesHideAndSeek01 recorded"),
        (Check ($st['GameState.TextLinesRecord.MelinoeHideAndSeek01'] -ceq 'true') "9.4 MelinoeHideAndSeek01 recorded"),
        (Check ($srowsEnd -cmatch 'flashbackLast [^|]*by=2 [^|]*ended=back') "9.4 flashback ended by retail back ($srowsEnd)"),
        (Check ($f1e -cmatch 'own=self' -and $f2e -cmatch 'own=self') "9.4 both guests restored to own=self ($f1e; $f2e)"),
        (Check ($st.map -ceq 'I_DeathAreaRestored') "9.4 exited 420896 into I_DeathAreaRestored (map=$($st.map))"),
        $r9[0]) -notcontains $false
    Row '9.4 回忆房全流程→恢复之家' '9.3 后态（I_ChronosFlashback01，席2 扮克洛诺斯）' "HadesHideAndSeek01（$($resH.adv)）→ MelinoeHideAndSeek01（$($resM.adv)）→ 门 420896 跨图投票" "Hades=$($st['GameState.TextLinesRecord.HadesHideAndSeek01']) Mel=$($st['GameState.TextLinesRecord.MelinoeHideAndSeek01'])，回忆恢复 $f1e/$f2e，map=$($st.map)；$($r9[1])" $ok94

    # ---- 9.5 TrueEnding01 (room entrance surprise event in I_DeathAreaRestored) ----
    Note "## 9.5 TrueEnding01 in I_DeathAreaRestored"
    $b = Baseline
    $res95 = Advance-TalkUntil {
        $v = (Read-State @('GameState.TextLinesRecord.TrueEnding01'))['GameState.TextLinesRecord.TrueEnding01']
        $ts = ServerLine 'talk '
        return ($v -ceq 'true' -and $ts -cmatch 'phase=idle')
    } @(1, 2) 150
    $st95 = Read-State @('GameState.TextLinesRecord.TrueEnding01')
    $r9 = Rule9 $b '9.5'
    $ok95 = @((Check ($st95['GameState.TextLinesRecord.TrueEnding01'] -ceq 'true') "9.5 TrueEnding01 recorded"),
        $r9[0]) -notcontains $false
    Row '9.5 恢复之家开场突发 TrueEnding01' '9.4 后态刚进入 I_DeathAreaRestored' "推进突发共享对白 TrueEnding01（$($res95.adv) 次）" "TrueEnding01=$($st95['GameState.TextLinesRecord.TrueEnding01'])；$($r9[1])" $ok95

    # ---- 9.6 UseFamilyRescue (774464) -> TrueEnding02 -> DeathAreaRestorationPresentation ----
    Note "## 9.6 UseFamilyRescue (774464) -> TrueEnding02 -> DeathAreaRestorationPresentation"
    $b = Baseline
    $null = Trio @('teleport', '1', 'near', '774464')
    $null = Trio @('use', '1', '774464')
    $res96 = Advance-TalkUntil {
        $v = (Read-State @('GameState.TextLinesRecord.TrueEnding02'))['GameState.TextLinesRecord.TrueEnding02']
        $nl = Trio @('npc', 'list') -Soft
        $nt = if ($nl) { "$($nl.rows -join ' ')" } else { '' }
        return ($v -ceq 'true' -and $nt -cmatch 'NPC_Selene_01')
    } @(1, 2) 180
    $null = WaitNoSeatBlock 1 'FamilyRescuePresentation' 30
    $st96 = Read-State @('GameState.TextLinesRecord.TrueEnding02')
    $nl96 = Trio @('npc', 'list')
    $nt96 = "$($nl96.rows -join ' ')"
    $r9 = Rule9 $b '9.6'
    $ok96 = @((Check ($st96['GameState.TextLinesRecord.TrueEnding02'] -ceq 'true') "9.6 TrueEnding02 recorded"),
        (Check ($nt96 -cmatch 'NPC_Zagreus_01' -and $nt96 -cmatch 'NPC_Selene_01' -and $nt96 -cmatch 'NPC_Hades_02') "9.6 restored family NPCs spawned ($nt96)"),
        $r9[0]) -notcontains $false
    Row '9.6 解救家人与恢复之家演出' '9.5 后态（TrueEnding01 完成）' "use 1 774464 → 推进 TrueEnding02（$($res96.adv) 次）" "TrueEnding02=$($st96['GameState.TextLinesRecord.TrueEnding02'])，家人与塞勒涅在场；$($r9[1])" $ok96

    # ---- 9.7 Family talks (Zagreus, Achilles, Cerberus, Persephone -> Hades) ----
    Note "## 9.7 Family talks in I_DeathAreaRestored"
    $b = Baseline
    $famDone = @()
    foreach ($pair in @(
        @('NPC_Zagreus_01', 'ZagreusTrueEnding01', 1),
        @('NPC_Achilles_01', 'AchillesTrueEnding01', 2),
        @('NPC_Cerberus_Story_01', 'CerberusTrueEnding01', 1),
        @('NPC_Persephone_01', 'PersephoneTrueEnding01', 2),
        @('NPC_Hades_02', 'HadesTrueEnding01', 1)
    )) {
        $npcName = $pair[0]; $ln = $pair[1]; $seat = $pair[2]
        $null = Trio @('teleport', '1', 'near', $npcName)
        $null = Trio @('teleport', '2', 'near', $npcName)
        $null = Trio @('talk', "$seat", 'use', $npcName) -Soft
        $rT = Advance-TalkUntil {
            $v1 = (Read-State @("GameState.TextLinesRecord.$ln"))["GameState.TextLinesRecord.$ln"]
            $s1 = (Trio @('state', 'get', '--seat', '1', "GameState.TextLinesRecord.$ln") -Soft).values."GameState.TextLinesRecord.$ln"
            $s2 = (Trio @('state', 'get', '--seat', '2', "GameState.TextLinesRecord.$ln") -Soft).values."GameState.TextLinesRecord.$ln"
            $ts = ServerLine 'talk '
            return (($v1 -ceq 'true' -or $s1 -ceq 'true' -or $s2 -ceq 'true') -and $ts -cmatch 'phase=idle')
        } @($seat, 1, 2) 120
        $famDone += "$ln=$($rT.ok)"
    }
    $r9 = Rule9 $b '9.7'
    $ok97 = @((Check (($famDone | Where-Object { $_ -cnotmatch '=True' }).Count -eq 0) "9.7 all 5 family talks completed ($($famDone -join ', '))"),
        $r9[0]) -notcontains $false
    Row '9.7 恢复之家家人对白与走廊解锁' '9.6 后态（恢复之家全员在场）' '席1/席2 交替完成扎格列欧斯/阿基里斯/刻耳柏洛斯/珀耳塞福涅/哈迪斯 5 句对白' "$($famDone -join '，')；$($r9[1])" $ok97

    # ---- 9.8 SeleneTrueEnding01 -> EndCredits01 ----
    Note "## 9.8 SeleneTrueEnding01 -> DeathAreaRestoredToCreditsPresentation -> EndCredits01"
    $b = Baseline
    $null = Trio @('teleport', '1', 'near', 'NPC_Selene_01')
    $null = Trio @('teleport', '2', 'near', 'NPC_Selene_01')
    $null = Trio @('talk', '1', 'use', 'NPC_Selene_01')
    $res98 = Advance-TalkUntil {
        $m = (Read-State @('map')).map
        return ($m -ceq 'EndCredits01')
    } @(1, 2) 150
    $null = Trio @('wait', 'map=EndCredits01', '--timeout', '60') -Soft
    $null = Trio @('wait', 'guests=EndCredits01', '--timeout', '90') -Soft
    $st98 = Read-State @('map', 'GameState.TextLinesRecord.SeleneTrueEnding01')
    $r9 = Rule9 $b '9.8'
    $ok98 = @((Check ($st98.map -ceq 'EndCredits01') "9.8 reached EndCredits01 (map=$($st98.map))"),
        (Check ($st98['GameState.TextLinesRecord.SeleneTrueEnding01'] -ceq 'true') "9.8 SeleneTrueEnding01 recorded"),
        $r9[0]) -notcontains $false
    Row '9.8 塞勒涅对白进片尾' '9.7 后态，两席近 NPC_Selene_01' "talk 1 use NPC_Selene_01 推进到底（$($res98.adv) 次）" "SeleneTrueEnding01=$($st98['GameState.TextLinesRecord.SeleneTrueEnding01'])，map=$($st98.map)；$($r9[1])" $ok98
}

# ================================================================================================
# S10: End Credits (10.1 - 10.3)
# ================================================================================================
Section 's10' {
    # ---- 10.1 EndCredits01: TrueEndingFinale01 -> scroll on all 3 ends ----
    Note "## 10.1 EndCredits01 (P9): TrueEndingFinale01 -> credits=scroll on all 3 ends"
    $null = Trio @('reset', 'new', 'EndCredits01', '--preset', 'P9')
    $null = Trio @('wait', 'guests=EndCredits01', '--timeout', '90')
    $b = Baseline
    $res101 = Advance-TalkUntil {
        $sc = Trio @('wait', 'credits=scroll', '--timeout', '2') -Soft
        return [bool]$sc
    } @(1, 2) 240
    Snap '10.1-scroll'
    $srows = StoryRows
    $c1, $c2 = (GuestLine 1 'storyCredits '), (GuestLine 2 'storyCredits ')
    $inst = Field $c1 'inst'
    $fin = (Read-State @('GameState.TextLinesRecord.TrueEndingFinale01'))['GameState.TextLinesRecord.TrueEndingFinale01']
    $r9 = Rule9 $b '10.1'
    $ok101 = @((Check ($res101.ok) "10.1 credits=scroll on all 3 ends"),
        (Check ($fin -ceq 'true') "10.1 TrueEndingFinale01=$fin"),
        (Check ($srows -cmatch 'credits n=\d+ ph=scroll current=true hidden=1,2') "10.1 server scrolling, both hidden"),
        (Check ($c1 -cmatch 'local=scrolling' -and $c2 -cmatch 'local=scrolling') "10.1 both guests scrolling ($c1; $c2)"),
        (Check ($r9[1] -notmatch 'viewGuard \+[1-9]') "10.1 viewGuard +0")) -notcontains $false
    Row '10.1 片尾开始与三端滚动' 'reset new EndCredits01 --preset P9' "推进 TrueEndingFinale01（$($res101.adv) 次）至 credits=scroll" "$srows；TrueEndingFinale01=$fin；G1 $c1；G2 $c2；$($r9[1])" $ok101

    # ---- 10.2 Full credits scroll -> ReachedTrueEnding -> Hub_Main (D053: poll credits=done, guard 1200s) ----
    Note "## 10.2 Wait for retail CreditsScrollEnded & SongDuration (306s game time, guard 1200s)"
    $b = Baseline
    $done = Trio @('wait', 'credits=done', '--timeout', '1200') -Soft
    $srowsDone = StoryRows
    $hub = Trio @('wait', 'map=Hub_Main', '--timeout', '120') -Soft
    $gh = Trio @('wait', 'guests=Hub_Main', '--timeout', '120') -Soft
    Snap '10.2-done'
    $v = Read-State @('CurrentRun.PlayedTrueEnding', 'GameState.ReachedTrueEnding', 'GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01', 'map')
    function ThisCredits([int]$Seat) {
        foreach ($p in 'storyCredits ', 'storyCreditsLast ') { $l = GuestLine $Seat $p; if ((Field $l 'inst') -ceq $inst) { return $l } }
        return "no record of inst=$inst"
    }
    $l1, $l2 = (ThisCredits 1), (ThisCredits 2)
    $r9 = Rule9 $b '10.2' -HubMode
    $ok102 = @((Check ([bool]$done) "10.2 credits=done on all 3 ends"),
        (Check ($v['CurrentRun.PlayedTrueEnding'] -ceq 'true' -and $v['GameState.ReachedTrueEnding'] -ceq 'true' -and $v['GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01'] -ceq 'true') "10.2 true ending records written"),
        (Check ([bool]$hub -and [bool]$gh) "10.2 authority and both guests back in Hub_Main"),
        (Check ($l1 -cmatch 'local=ended' -and $l2 -cmatch 'local=ended') "10.2 both guests finished credits scroll ($l1; $l2)"),
        $r9[0]) -notcontains $false
    Row '10.2 片尾自然完成写真结局回营' '10.1 后态（滚动中）' '轮询 wait credits=done（保护超时 1200 s，原版歌曲 306 s / 滚动 331.5 s）' "$srowsDone；PlayedTrueEnding=$($v['CurrentRun.PlayedTrueEnding']) ReachedTrueEnding=$($v['GameState.ReachedTrueEnding']) 雕像=$($v['GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01'])；map=$($v.map)；G1 $l1；G2 $l2；$($r9[1])" $ok102

    # ---- 10.3 Hub_PreRun surface door 555784 unlocked (P10) ----
    Note "## 10.3 Hub_PreRun surface door 555784 unlocked after ReachedTrueEnding (P10)"
    $null = Trio @('reset', 'new', 'Hub_PreRun', '--preset', 'P10', '--night', 'I_Boss01', '--cleared')
    $null = Trio @('wait', 'guests=Hub_PreRun', '--timeout', '90')
    $b = Baseline
    $uList = Trio @('use', 'list', '1')
    $uText = "$($uList.header) $($uList.rows -join ' ')"
    $doorOpen = $uText -cmatch '\b555784\b'
    $doorLocked = $uText -cmatch '\b558268\b'
    $r9 = Rule9 $b '10.3' -HubMode
    $ok103 = @((Check ($doorOpen -and -not $doorLocked) "10.3 surface door 555784 active ($doorOpen) and locked 558268 absent ($doorLocked) ($uText)"), $r9[0]) -notcontains $false
    Row '10.3 真结局后地表门解锁' 'P10（ReachedTrueEnding=true）进入 Hub_PreRun' '读回可交互对象列表（use list 1）' "解锁门 555784=$doorOpen，锁定门 558268=$doorLocked；$($r9[1])" $ok103
}

# ================================================================================================
# S11: Epilogue (11.1 - 11.9)
# ================================================================================================
Section 's11' {
    # ---- 11.1 NeoChronosAboutTartarus01 in I_PreBoss01 (P10) ----
    Note "## 11.1 NeoChronosAboutTartarus01 in I_PreBoss01 (P10)"
    $null = Trio @('reset', 'new', 'I_PreBoss01', '--preset', 'P10')
    $null = Trio @('wait', 'guests=I_PreBoss01', '--timeout', '90')
    $b = Baseline
    $nl111 = Trio @('npc', 'list') -Soft
    if ("$($nl111.rows -join ' ')" -cnotmatch 'NPC_Chronos_02') { $null = Trio @('npc', 'spawn', 'NPC_Chronos_02', '1') }
    $null = Trio @('npc', 'queue', 'NPC_Chronos_02', 'NeoChronosAboutTartarus01', '1') -Soft
    $null = Trio @('teleport', '1', 'near', 'NPC_Chronos_02')
    $null = Trio @('teleport', '2', 'near', 'NPC_Chronos_02')
    $null = Trio @('talk', '1', 'use', 'NPC_Chronos_02')
    $res111 = Advance-TalkUntil {
        $v = (Read-State @('GameState.TextLinesRecord.NeoChronosAboutTartarus01'))['GameState.TextLinesRecord.NeoChronosAboutTartarus01']
        return ($v -ceq 'true' -and (ServerLine 'talk ') -cmatch 'phase=idle')
    } @(1, 2) 120
    $st = Read-State @('GameState.TextLinesRecord.NeoChronosAboutTartarus01')
    $r9 = Rule9 $b '11.1'
    $ok111 = @((Check ($st['GameState.TextLinesRecord.NeoChronosAboutTartarus01'] -ceq 'true') "11.1 NeoChronosAboutTartarus01 recorded"), $r9[0]) -notcontains $false
    Row '11.1 新克洛诺斯（塔耳塔罗斯）' 'P10 在 I_PreBoss01，两席近 NPC_Chronos_02' "talk 1 use NPC_Chronos_02（$($res111.adv) 次）" "NeoChronosAboutTartarus01=$($st['GameState.TextLinesRecord.NeoChronosAboutTartarus01'])；$($r9[1])" $ok111

    # ---- 11.2 NeoChronosAboutOlympus01 in P_PostBoss01 (P10) ----
    Note "## 11.2 NeoChronosAboutOlympus01 in P_PostBoss01 (P10)"
    $null = Trio @('reset', 'new', 'P_PostBoss01', '--preset', 'P10')
    $null = Trio @('wait', 'guests=P_PostBoss01', '--timeout', '90')
    $b = Baseline
    $nl112 = Trio @('npc', 'list') -Soft
    if ("$($nl112.rows -join ' ')" -cnotmatch 'NPC_Chronos_02') { $null = Trio @('npc', 'spawn', 'NPC_Chronos_02', '2') }
    $null = Trio @('npc', 'queue', 'NPC_Chronos_02', 'NeoChronosAboutOlympus01', '2') -Soft
    $null = Trio @('teleport', '1', 'near', 'NPC_Chronos_02')
    $null = Trio @('teleport', '2', 'near', 'NPC_Chronos_02')
    $null = Trio @('talk', '2', 'use', 'NPC_Chronos_02')
    $res112 = Advance-TalkUntil {
        $v = (Read-State @('GameState.TextLinesRecord.NeoChronosAboutOlympus01'))['GameState.TextLinesRecord.NeoChronosAboutOlympus01']
        return ($v -ceq 'true' -and (ServerLine 'talk ') -cmatch 'phase=idle')
    } @(2, 1) 120
    $st = Read-State @('GameState.TextLinesRecord.NeoChronosAboutOlympus01')
    $r9 = Rule9 $b '11.2'
    $ok112 = @((Check ($st['GameState.TextLinesRecord.NeoChronosAboutOlympus01'] -ceq 'true') "11.2 NeoChronosAboutOlympus01 recorded"), $r9[0]) -notcontains $false
    Row '11.2 新克洛诺斯（奥林匹斯）' 'P10 在 P_PostBoss01，两席近 NPC_Chronos_02' "talk 2 use NPC_Chronos_02（$($res112.adv) 次）" "NeoChronosAboutOlympus01=$($st['GameState.TextLinesRecord.NeoChronosAboutOlympus01'])；$($r9[1])" $ok112

    # ---- 11.3 MorosPostTrueEnding02 in Hub_Main -> TrueFatesQuestUnlocked ----
    Note "## 11.3 MorosPostTrueEnding02 in Hub_Main (P10 + 11.1 + 11.2)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P10', '--night', 'I_Boss01', '--cleared',
        '--set', 'GameState.TextLinesRecord.NeoChronosAboutTartarus01=true',
        '--set', 'GameState.TextLinesRecord.NeoChronosAboutOlympus01=true')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    WaitChecks 2 40
    $b = Baseline
    $null = Trio @('hub', 'near', '1', 'NPC_Moros_01')
    $null = Trio @('hub', 'near', '2', 'NPC_Moros_01')
    $tk113 = Trio @('hub', 'talk', '1', 'NPC_Moros_01', 'MorosPostTrueEnding02')
    $res113 = Advance-TalkUntil {
        $tl = ServerLine 'hubTalk '
        $v = (Read-State @('GameState.TextLinesRecord.MorosPostTrueEnding02'))['GameState.TextLinesRecord.MorosPostTrueEnding02']
        return ($v -ceq 'true' -and $tl -cmatch 'lines=MorosPostTrueEnding02\b' -and $tl -cmatch 'state=(done|failed)')
    } @(1, 2) 120
    $st = Read-State @('GameState.TextLinesRecord.MorosPostTrueEnding02')
    $g1 = WaitHubGet 1 'TextLinesRecord.MorosPostTrueEnding02' 'value=true' 120
    $g2 = WaitHubGet 2 'TextLinesRecord.MorosPostTrueEnding02' 'value=true' 120
    $r9 = Rule9 $b '11.3' -HubMode
    $ok113 = @((Check ($st['GameState.TextLinesRecord.MorosPostTrueEnding02'] -ceq 'true') "11.3 MorosPostTrueEnding02 recorded"),
        (Check ($g1 -cmatch 'value=true' -and $g2 -cmatch 'value=true') "11.3 both guests hold MorosPostTrueEnding02 ($g1; $g2)"),
        $r9[0]) -notcontains $false
    Row '11.3 莫洛斯真结局后对白解锁尾声' 'P10 + 11.1 + 11.2 在 Hub_Main' "hub talk 1 NPC_Moros_01 MorosPostTrueEnding02（$($tk113.reply)）" "权威=$($st['GameState.TextLinesRecord.MorosPostTrueEnding02'])，访客 $g1 / $g2；$($r9[1])" $ok113

    # ---- 11.4 Three facility purchases + ToolFishingRod (world unlock D058-5) ----
    Note "## 11.4 Buy WorldUpgradeTaverna, WorldUpgradeBathHouse, unlock ToolFishingRod (world), buy WorldUpgradeFishingPoint"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P11a', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    foreach ($s in 1, 2) {
        $null = Trio @('wallet', 'set', "$s", 'GiftPoints', '3')
        $null = Trio @('wallet', 'set', "$s", 'PlantNGarlic', '3')
        $null = Trio @('wallet', 'set', "$s", 'PlantFMoly', '3')
        $null = Trio @('wallet', 'set', "$s", 'PlantGLotus', '3')
        $null = Trio @('wallet', 'set', "$s", 'PlantFNightshade', '3')
        $null = Trio @('wallet', 'set', "$s", 'PlantGCattail', '3')
        $null = Trio @('wallet', 'set', "$s", 'PlantODriftwood', '5')
    }
    WaitChecks 3 40
    $b = Baseline
    function Buy-Facility([string]$Item) {
        $null = Trio @('hub', 'buy', '1', $Item)
        $until = [DateTime]::UtcNow.AddSeconds(20)
        do { $cf = Trio @('buy', 'confirm', '2') -Soft; if ($cf) { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
        $null = WaitBuyDone $Item 45
        $u1 = WaitHubGet 1 "WorldUpgrades.$Item" 'value=true' 120
        $u2 = WaitHubGet 2 "WorldUpgrades.$Item" 'value=true' 120
        $sv = (Read-State @("GameState.WorldUpgrades.$Item"))["GameState.WorldUpgrades.$Item"]
        return ($sv -ceq 'true' -and $u1 -cmatch 'value=true' -and $u2 -cmatch 'value=true')
    }
    $okTav = Buy-Facility 'WorldUpgradeTaverna'
    $okBath = Buy-Facility 'WorldUpgradeBathHouse'
    # ToolFishingRod: world unlock (D058-5, no --seat needed)
    $null = Trio @('state', 'set', 'GameState.WeaponsUnlocked.ToolFishingRod=true')
    $tf1 = WaitHubGet 1 'WeaponsUnlocked.ToolFishingRod' 'value=true' 120
    $tf2 = WaitHubGet 2 'WeaponsUnlocked.ToolFishingRod' 'value=true' 120
    $okFish = Buy-Facility 'WorldUpgradeFishingPoint'
    $r9 = Rule9 $b '11.4' -HubMode
    $ok114 = @((Check $okTav "11.4 WorldUpgradeTaverna bought & synced"),
        (Check $okBath "11.4 WorldUpgradeBathHouse bought & synced"),
        (Check ($tf1 -cmatch 'value=true' -and $tf2 -cmatch 'value=true') "11.4 ToolFishingRod world unlock synced ($tf1; $tf2)"),
        (Check $okFish "11.4 WorldUpgradeFishingPoint bought & synced"),
        $r9[0]) -notcontains $false
    Row '11.4 三设施购买与钓竿世界解锁' 'P11a 在 Hub_Main，两席备足三设施材料' '依次 hub buy + confirm 购酒馆/浴场；世界解锁 ToolFishingRod；购钓点' "酒馆=$okTav 浴场=$okBath 钓竿($tf1/$tf2) 钓点=$okFish；$($r9[1])" $ok114

    # ---- 11.5 Mainline gift sampling (HecateGift08, MorosGift09, HeraclesGift03; D064 补充 1&2) ----
    Note "## 11.5 Mainline gift sampling: HecateGift08, MorosGift09 (Hub) & HeraclesGift03 (field)"
    # 11.5a HecateGift08 + MorosGift09 in Hub_Main
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P11b', '--night', 'F_Combat05',
        '--set', 'GameState.TextLinesRecord.HecateBathHouse02=true',
        '--set', 'GameState.TextLinesRecord.HecateGift08=nil',
        '--set', 'GameState.TextLinesRecord.MorosGift09=nil')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'SuperGiftPoints', '3'); $null = Trio @('wallet', 'set', '2', 'SuperGiftPoints', '3')
    WaitChecks 3 40
    $b = Baseline
    $null = Trio @('hub', 'near', '1', 'NPC_Hecate_01'); $null = Trio @('hub', 'near', '2', 'NPC_Hecate_01')
    $w1a = Wallet 1 'SuperGiftPoints'; $w2a = Wallet 2 'SuperGiftPoints'
    $id0 = Field (ServerLine 'hubTalk ') 'id'
    $null = Trio @('hub', 'gift', '1', 'NPC_Hecate_01', 'SuperGiftPoints', 'HecateGift08')
    $resH8 = Advance-TalkUntil {
        $tl = ServerLine 'hubTalk '
        return ((Field $tl 'id') -cne $id0 -and $tl -cmatch 'state=(done|failed)')
    } @(1, 2) 120
    $h8g1 = WaitHubGet 1 'TextLinesRecord.HecateGift08' 'value=true' 120
    $h8g2 = WaitHubGet 2 'TextLinesRecord.HecateGift08' 'value=true' 120
    $w1b = Wallet 1 'SuperGiftPoints'; $w2b = Wallet 2 'SuperGiftPoints'

    $null = Trio @('hub', 'near', '1', 'NPC_Moros_01'); $null = Trio @('hub', 'near', '2', 'NPC_Moros_01')
    $id1 = Field (ServerLine 'hubTalk ') 'id'
    $null = Trio @('hub', 'gift', '2', 'NPC_Moros_01', 'SuperGiftPoints', 'MorosGift09')
    $resM9 = Advance-TalkUntil {
        $tl = ServerLine 'hubTalk '
        return ((Field $tl 'id') -cne $id1 -and $tl -cmatch 'state=(done|failed)')
    } @(2, 1) 120
    $m9g1 = WaitHubGet 1 'TextLinesRecord.MorosGift09' 'value=true' 120
    $m9g2 = WaitHubGet 2 'TextLinesRecord.MorosGift09' 'value=true' 120
    $w1c = Wallet 1 'SuperGiftPoints'; $w2c = Wallet 2 'SuperGiftPoints'
    $r9HubGift = Rule9 $b '11.5-hub' -HubMode

    # 11.5b HeraclesGift03 in field (N_Combat01, spawn NPC_Heracles_01)
    $null = Trio @('reset', 'new', 'N_Combat01', '--preset', 'P11b', '--set', 'GameState.TextLinesRecord.HeraclesGift03=nil')
    $null = Trio @('wait', 'guests=N_Combat01', '--timeout', '90')
    $null = Trio @('god', 'all', 'lock'); $null = Trio @('env', 'clear')
    $null = Trio @('wallet', 'set', '1', 'GiftPoints', '2'); $null = Trio @('wallet', 'set', '2', 'GiftPoints', '2')
    $null = Trio @('npc', 'spawn', 'NPC_Heracles_01', '1')
    $null = Trio @('teleport', '1', 'near', 'NPC_Heracles_01'); $null = Trio @('teleport', '2', 'near', 'NPC_Heracles_01')
    $bF = Baseline
    $null = Trio @('gift', '1', 'NPC_Heracles_01', 'GiftPoints', '1')
    $resHer3 = Advance-TalkUntil {
        $v1 = (Trio @('state', 'get', '--seat', '1', 'GameState.TextLinesRecord.HeraclesGift03') -Soft).values.'GameState.TextLinesRecord.HeraclesGift03'
        return ($v1 -ceq 'true' -and (ServerLine 'talk ') -cmatch 'phase=idle')
    } @(1, 2) 120
    $her1 = (Trio @('state', 'get', '--seat', '1', 'GameState.TextLinesRecord.HeraclesGift03')).values.'GameState.TextLinesRecord.HeraclesGift03'
    $her2 = (Trio @('state', 'get', '--seat', '2', 'GameState.TextLinesRecord.HeraclesGift03')).values.'GameState.TextLinesRecord.HeraclesGift03'
    $gp1 = Wallet 1 'GiftPoints'; $gp2 = Wallet 2 'GiftPoints'
    $r9FGift = Rule9 $bF '11.5-field'
    $ok115 = @((Check ($w1b -eq $w1a - 1 -and $w2b -eq $w2a - 1 -and $h8g1 -cmatch 'value=true' -and $h8g2 -cmatch 'value=true') "11.5 HecateGift08 team gift ($w1a->$w1b, $w2a->$w2b; $h8g1/$h8g2)"),
        (Check ($w1c -eq $w1b - 1 -and $w2c -eq $w2b - 1 -and $m9g1 -cmatch 'value=true' -and $m9g2 -cmatch 'value=true') "11.5 MorosGift09 team gift ($w1b->$w1c, $w2b->$w2c; $m9g1/$m9g2)"),
        (Check ($her1 -ceq 'true' -and $her2 -ceq 'true' -and $gp1 -eq 1 -and $gp2 -eq 1) "11.5 HeraclesGift03 team gift (gp=$gp1/$gp2; rec=$her1/$her2)"),
        $r9HubGift[0], $r9FGift[0]) -notcontains $false
    Row '11.5 主线送礼抽样（D064 团队事件）' 'P11b 清除目标档位，两席备足 SuperGiftPoints / GiftPoints' '依次送 HecateGift08、MorosGift09（Hub）与 HeraclesGift03（局内）' "Hecate8($w1a->$w1b/$w2a->$w2b $h8g1/$h8g2)，Moros9($w1b->$w1c/$w2b->$w2c $m9g1/$m9g2)，Heracles3(gp $gp1/$gp2 rec $her1/$her2)；$($r9FGift[1])" $ok115

    # ---- 11.6 Epilogue dialogue chain (8 lines on P11b) ----
    Note "## 11.6 Epilogue dialogue chain (8 lines on P11b)"
    $lines116 = @()
    # 11.6a HecateBathHouse02 (Hub)
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P11b', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'GiftPointsRare', '2'); $null = Trio @('wallet', 'set', '2', 'GiftPointsRare', '2')
    WaitChecks 3 40
    $null = Trio @('hub', 'near', '1', 'NPC_Hecate_01'); $null = Trio @('hub', 'near', '2', 'NPC_Hecate_01')
    $id0 = Field (ServerLine 'hubTalk ') 'id'
    $null = Trio @('hub', 'gift', '1', 'NPC_Hecate_01', 'GiftPointsRare', 'HecateBathHouse02')
    $null = Advance-TalkUntil { $tl = ServerLine 'hubTalk '; return ((Field $tl 'id') -cne $id0 -and $tl -cmatch 'state=(done|failed)') } @(1, 2) 120
    $v = (Read-State @('GameState.TextLinesRecord.HecateBathHouse02'))['GameState.TextLinesRecord.HecateBathHouse02']
    $lines116 += "HecateBathHouse02=$v"

    # 11.6b MorosTaverna02 (Hub)
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P11b', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'SuperGiftPoints', '2'); $null = Trio @('wallet', 'set', '2', 'SuperGiftPoints', '2')
    WaitChecks 3 40
    $null = Trio @('hub', 'near', '1', 'NPC_Moros_01'); $null = Trio @('hub', 'near', '2', 'NPC_Moros_01')
    $id0 = Field (ServerLine 'hubTalk ') 'id'
    $null = Trio @('hub', 'gift', '1', 'NPC_Moros_01', 'SuperGiftPoints', 'MorosTaverna02')
    $null = Advance-TalkUntil { $tl = ServerLine 'hubTalk '; return ((Field $tl 'id') -cne $id0 -and $tl -cmatch 'state=(done|failed)') } @(1, 2) 120
    $v = (Read-State @('GameState.TextLinesRecord.MorosTaverna02'))['GameState.TextLinesRecord.MorosTaverna02']
    $lines116 += "MorosTaverna02=$v"

    # 11.6c HecateFishing02 (Hub, requires HecateBathHouse02)
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P11b', '--night', 'F_Combat05', '--set', 'GameState.TextLinesRecord.HecateBathHouse02=true')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'GiftPointsEpic', '2'); $null = Trio @('wallet', 'set', '2', 'GiftPointsEpic', '2')
    WaitChecks 3 40
    $null = Trio @('hub', 'near', '1', 'NPC_Hecate_01'); $null = Trio @('hub', 'near', '2', 'NPC_Hecate_01')
    $id0 = Field (ServerLine 'hubTalk ') 'id'
    $null = Trio @('hub', 'gift', '2', 'NPC_Hecate_01', 'GiftPointsEpic', 'HecateFishing02')
    $null = Advance-TalkUntil { $tl = ServerLine 'hubTalk '; return ((Field $tl 'id') -cne $id0 -and $tl -cmatch 'state=(done|failed)') } @(2, 1) 120
    $v = (Read-State @('GameState.TextLinesRecord.HecateFishing02'))['GameState.TextLinesRecord.HecateFishing02']
    $lines116 += "HecateFishing02=$v"

    # 11.6d HeraclesFieldAboutFates01 (N_Combat01)
    $null = Trio @('reset', 'new', 'N_Combat01', '--preset', 'P11b')
    $null = Trio @('wait', 'guests=N_Combat01', '--timeout', '90')
    $null = Trio @('god', 'all', 'lock'); $null = Trio @('env', 'clear')
    $null = Trio @('npc', 'spawn', 'NPC_Heracles_01', '1')
    $null = Trio @('npc', 'queue', 'NPC_Heracles_01', 'HeraclesFieldAboutFates01', '1')
    $null = Trio @('teleport', '1', 'near', 'NPC_Heracles_01'); $null = Trio @('teleport', '2', 'near', 'NPC_Heracles_01')
    $null = Trio @('talk', '1', 'use', 'NPC_Heracles_01')
    $null = Advance-TalkUntil { return ((Read-State @('GameState.TextLinesRecord.HeraclesFieldAboutFates01'))['GameState.TextLinesRecord.HeraclesFieldAboutFates01'] -ceq 'true' -and (ServerLine 'talk ') -cmatch 'phase=idle') } @(1, 2) 120
    $v = (Read-State @('GameState.TextLinesRecord.HeraclesFieldAboutFates01'))['GameState.TextLinesRecord.HeraclesFieldAboutFates01']
    $lines116 += "HeraclesFieldAboutFates01=$v"

    # 11.6e & 11.6f PrometheusAboutFates02 & PrometheusAboutMortals01 (P_Boss01 retail BossIntro)
    foreach ($pair in @(
        @('PrometheusAboutFates02', @()),
        @('PrometheusAboutMortals01', @('--set', 'GameState.TextLinesRecord.PrometheusAboutFates02=true'))
    )) {
        $pLine = $pair[0]; $extra = $pair[1]
        $argsP = @('reset', 'new', 'P_Boss01', '--preset', 'P11b') + $extra
        $null = Trio $argsP
        $null = Trio @('wait', 'guests=P_Boss01', '--timeout', '90')
        $null = Trio @('god', 'all', 'lock')
        $null = Advance-TalkUntil {
            $val = (Read-State @("GameState.TextLinesRecord.$pLine"))["GameState.TextLinesRecord.$pLine"]
            return ($val -ceq 'true' -and (ServerLine 'talk ') -cmatch 'phase=idle')
        } @(1, 2) 120
        $v = (Read-State @("GameState.TextLinesRecord.$pLine"))["GameState.TextLinesRecord.$pLine"]
        $lines116 += "$pLine=$v"
    }

    # 11.6g ChaosAboutChronosNightmare01_B (Chaos_01)
    $null = Trio @('reset', 'new', 'Chaos_01', '--preset', 'P11b')
    $null = Trio @('wait', 'guests=Chaos_01', '--timeout', '90')
    $rw = Trio @('wait', 'reward', '--timeout', '30') -Soft
    if ($rw -and $rw.value) {
        $null = Trio @('teleport', '1', 'near', "$($rw.value)")
        $null = Trio @('teleport', '2', 'near', "$($rw.value)")
        $null = Trio @('reward', 'take', '1', "$($rw.value)") -Soft
        $null = Advance-TalkUntil {
            $val = (Read-State @('GameState.TextLinesRecord.ChaosAboutChronosNightmare01_B'))['GameState.TextLinesRecord.ChaosAboutChronosNightmare01_B']
            return ($val -ceq 'true' -and (ServerLine 'talk ') -cmatch 'phase=idle')
        } @(1, 2) 120
    }
    $v = (Read-State @('GameState.TextLinesRecord.ChaosAboutChronosNightmare01_B'))['GameState.TextLinesRecord.ChaosAboutChronosNightmare01_B']
    $lines116 += "ChaosAboutChronosNightmare01_B=$v"

    # 11.6h NeoChronosAboutFates01 (F_PostBoss01, with ChaosAboutChronosNightmare01_B=true)
    $null = Trio @('reset', 'new', 'F_PostBoss01', '--preset', 'P11b', '--set', 'GameState.TextLinesRecord.ChaosAboutChronosNightmare01_B=true')
    $null = Trio @('wait', 'guests=F_PostBoss01', '--timeout', '90')
    $b116 = Baseline
    $nl116h = Trio @('npc', 'list') -Soft
    if ("$($nl116h.rows -join ' ')" -cnotmatch 'NPC_Chronos_02') { $null = Trio @('npc', 'spawn', 'NPC_Chronos_02', '1') }
    $null = Trio @('npc', 'queue', 'NPC_Chronos_02', 'NeoChronosAboutFates01', '1') -Soft
    $null = Trio @('teleport', '1', 'near', 'NPC_Chronos_02'); $null = Trio @('teleport', '2', 'near', 'NPC_Chronos_02')
    $null = Trio @('talk', '1', 'use', 'NPC_Chronos_02')
    $null = Advance-TalkUntil { return ((Read-State @('GameState.TextLinesRecord.NeoChronosAboutFates01'))['GameState.TextLinesRecord.NeoChronosAboutFates01'] -ceq 'true' -and (ServerLine 'talk ') -cmatch 'phase=idle') } @(1, 2) 120
    $v = (Read-State @('GameState.TextLinesRecord.NeoChronosAboutFates01'))['GameState.TextLinesRecord.NeoChronosAboutFates01']
    $lines116 += "NeoChronosAboutFates01=$v"
    $r9 = Rule9 $b116 '11.6'
    $ok116 = @((Check (($lines116 | Where-Object { $_ -cnotmatch '=true$' }).Count -eq 0) "11.6 all 8 epilogue lines recorded ($($lines116 -join ', '))"), $r9[0]) -notcontains $false
    Row '11.6 尾声对白链（8 句全覆）' 'P11b，分别在 Hub/N_Combat01/P_Boss01/Chaos_01/F_PostBoss01' '依次触发并推进 8 句尾声前置对白' "$($lines116 -join '，')；$($r9[1])" $ok116

    # ---- 11.7 MorosAboutEpilogueProgress01 (P11c in Hub_Main) ----
    Note "## 11.7 MorosAboutEpilogueProgress01 (P11c in Hub_Main)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P11c', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    WaitChecks 2 40
    $b = Baseline
    $null = Trio @('hub', 'near', '1', 'NPC_Moros_01'); $null = Trio @('hub', 'near', '2', 'NPC_Moros_01')
    $id0 = Field (ServerLine 'hubTalk ') 'id'
    $tk117 = Trio @('hub', 'talk', '1', 'NPC_Moros_01', 'MorosAboutEpilogueProgress01')
    $res117 = Advance-TalkUntil {
        $tl = ServerLine 'hubTalk '
        $v = (Read-State @('GameState.TextLinesRecord.MorosAboutEpilogueProgress01'))['GameState.TextLinesRecord.MorosAboutEpilogueProgress01']
        return ($v -ceq 'true' -and $tl -cmatch 'state=(done|failed)')
    } @(1, 2) 120
    $st = Read-State @('GameState.TextLinesRecord.MorosAboutEpilogueProgress01')
    $g1 = WaitHubGet 1 'TextLinesRecord.MorosAboutEpilogueProgress01' 'value=true' 120
    $g2 = WaitHubGet 2 'TextLinesRecord.MorosAboutEpilogueProgress01' 'value=true' 120
    $r9 = Rule9 $b '11.7' -HubMode
    $ok117 = @((Check ($st['GameState.TextLinesRecord.MorosAboutEpilogueProgress01'] -ceq 'true') "11.7 MorosAboutEpilogueProgress01 recorded"),
        (Check ($g1 -cmatch 'value=true' -and $g2 -cmatch 'value=true') "11.7 both guests hold MorosAboutEpilogueProgress01 ($g1; $g2)"),
        $r9[0]) -notcontains $false
    Row '11.7 莫洛斯尾声进度对白' 'P11c（11.6 全部完成）在 Hub_Main' "hub talk 1 NPC_Moros_01 MorosAboutEpilogueProgress01（$($tk117.reply)）" "权威=$($st['GameState.TextLinesRecord.MorosAboutEpilogueProgress01'])，访客 $g1 / $g2；$($r9[1])" $ok117

    # ---- 11.8 G-biome 3-room BlockDeathKeepsake -> FatesDiscovered -> FatesEpilogue01 (seat 2 last down) ----
    Note "## 11.8 G_Combat03 (P11) + 2 prev rooms UsedBlockDeath + seat 2 BlockDeathKeepsake -> FatesEpilogue01"
    $null = Trio @('godkeep', 'off')
    $null = Trio @('reset', 'new', 'G_Combat03', '--preset', 'P11')
    $null = Trio @('wait', 'guests=G_Combat03', '--timeout', '90')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('env', 'clear')
    $null = Trio @('god', 'all', 'off')
    # Mark previous 2 rooms in CurrentRun.RoomHistory with UsedBlockDeath=true (testing SumPrevRooms=3 includes CurrentRoom!)
    $depth = [int](Num (Read-State @('CurrentRun.RunDepthCache'))['CurrentRun.RunDepthCache'])
    $hLen = $depth - 1
    # Verify exact #CurrentRun.RoomHistory (in case RunDepthCache differs by 1)
    while ((Read-State @("CurrentRun.RoomHistory[$($hLen + 1)].Name"))["CurrentRun.RoomHistory[$($hLen + 1)].Name"] -cne 'nil') {
        $hLen++
    }
    if ($hLen -ge 2) {
        $null = Trio @('state', 'set', "CurrentRun.RoomHistory[$hLen].UsedBlockDeath=true", "CurrentRun.RoomHistory[$($hLen - 1)].UsedBlockDeath=true")
    } else {
        $null = Trio @('state', 'set',
            'CurrentRun.RoomHistory[1].Name=G_Combat01', 'CurrentRun.RoomHistory[1].UsedBlockDeath=true',
            'CurrentRun.RoomHistory[2].Name=G_Combat02', 'CurrentRun.RoomHistory[2].UsedBlockDeath=true')
        $hLen = 2
    }
    # Equip BlockDeathKeepsake on SEAT 2 ONLY!
    $null = Trio @('trait', '2', 'add', 'BlockDeathKeepsake')
    $b = Baseline
    # Down seat 1 first so seat 2 is the last seat down (D061-3 / D085-2)
    $null = Trio @('hp', '1', '1'); $null = Trio @('hurt', '1', '5')
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do { $d = ServerLine 'down '; if ((Field $d 'seats') -cmatch '(\A|,)1:down') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    # First lethal hit on seat 2 -> triggers BlockDeathTimer -> sets CurrentRun.CurrentRoom.UsedBlockDeath=true (3rd room!)
    $null = Trio @('hp', '2', '1'); $null = Trio @('hurt', '2', '5')
    $null = Trio @('wait', 'field', 'CurrentRun.CurrentRoom.UsedBlockDeath', '==', 'true', '--timeout', '15')
    $used3 = (Read-State @('CurrentRun.CurrentRoom.UsedBlockDeath'))['CurrentRun.CurrentRoom.UsedBlockDeath']
    # Wait for BlockDeathTimer to expire and kill seat 2 (or deal lethal again once BlockDeath expires), advancing FatesEpilogue01!
    $res118 = Advance-TalkUntil {
        $hl = ServerLine 'hubLocal '
        return ($hl -cmatch 'mode=local' -and $hl -cmatch 'map=Hub_Main')
    } @(2, 1) 180
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90') -Soft
    $st118 = Read-State @('map', 'GameState.TextLinesRecord.FatesEpilogue01', 'GameState.PlayedQuestInterstitials.QuestRescueFatesTrue')
    $g1 = WaitHubGet 1 'TextLinesRecord.FatesEpilogue01' 'value=true' 120
    $g2 = WaitHubGet 2 'TextLinesRecord.FatesEpilogue01' 'value=true' 120
    $dEnd = ServerLine 'down '
    $r9 = Rule9 $b '11.8' -HubMode
    $ok118 = @((Check ($used3 -ceq 'true') "11.8 BlockDeathKeepsake set CurrentRoom.UsedBlockDeath=true (SumPrevRooms=3 includes CurrentRoom)"),
        (Check ($st118['GameState.TextLinesRecord.FatesEpilogue01'] -ceq 'true') "11.8 FatesEpilogue01 triggered and recorded"),
        (Check ($st118['GameState.PlayedQuestInterstitials.QuestRescueFatesTrue'] -ceq 'true') "11.8 PostEpiloguePresentation wrote PlayedQuestInterstitials.QuestRescueFatesTrue"),
        (Check ($g1 -cmatch 'value=true' -and $g2 -cmatch 'value=true') "11.8 both guests hold FatesEpilogue01 ($g1; $g2)"),
        (Check ((Field $dEnd 'killHeroAs') -ceq '2') "11.8 last down seat 2 was hero of FatesEpilogue01 ($dEnd)"),
        $r9[0]) -notcontains $false
    Row '11.8 G区三房莫洛斯信物触发命运三女神尾声' "P11 在 G_Combat03，RoomHistory[$($hLen-1)..$hLen].UsedBlockDeath=true，仅席2 装 BlockDeathKeepsake" "席1 倒地；席2 致死触发 BlockDeath（第3房）→ 死亡演出 FatesEpilogue01（席2 推进 $($res118.adv) 次）" "UsedBlockDeath=$used3，FatesEpilogue01=$($st118['GameState.TextLinesRecord.FatesEpilogue01'])，Interstitial=$($st118['GameState.PlayedQuestInterstitials.QuestRescueFatesTrue'])，$dEnd，访客 $g1/$g2；$($r9[1])" $ok118

    # ---- 11.9 QuestRescueFatesTrue cashout (world commit, per-seat WeaponPointsRare +3) ----
    Note "## 11.9 QuestRescueFatesTrue cashout (P11 + FatesEpilogue01=true)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P11', '--night', 'G_Combat03',
        '--set', 'GameState.TextLinesRecord.FatesEpilogue01=true')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'WeaponPointsRare', '0')
    $null = Trio @('wallet', 'set', '2', 'WeaponPointsRare', '0')
    WaitChecks 3 40
    $b = Baseline
    $co = Trio @('questlog', '2', 'cashout', 'QuestRescueFatesTrue')
    $st119 = Read-State @('GameState.QuestStatus.QuestRescueFatesTrue')
    $wp1 = Wallet 1 'WeaponPointsRare'; $wp2 = Wallet 2 'WeaponPointsRare'
    $g1w = WaitHubGet 1 'Resources.WeaponPointsRare' 'value=3\b' 120
    $g2w = WaitHubGet 2 'Resources.WeaponPointsRare' 'value=3\b' 120
    $g1s = WaitHubGet 1 'QuestStatus.QuestRescueFatesTrue' 'value=CashedOut' 120
    $g2s = WaitHubGet 2 'QuestStatus.QuestRescueFatesTrue' 'value=CashedOut' 120
    $r9 = Rule9 $b '11.9' -HubMode
    $ok119 = @((Check ($st119['GameState.QuestStatus.QuestRescueFatesTrue'] -ceq 'CashedOut') "11.9 QuestStatus.QuestRescueFatesTrue=CashedOut"),
        (Check ($wp1 -eq 3 -and $wp2 -eq 3) "11.9 both online seats received WeaponPointsRare +3 (s1=$wp1 s2=$wp2)"),
        (Check ($g1w -cmatch 'value=3\b' -and $g2w -cmatch 'value=3\b' -and $g1s -cmatch 'CashedOut' -and $g2s -cmatch 'CashedOut') "11.9 both guests synced ($g1w/$g2w; $g1s/$g2s)"),
        $r9[0]) -notcontains $false
    Row '11.9 命运之书尾声任务领奖（D060-2）' 'P11 + FatesEpilogue01=true 在 Hub_Main，两席 WeaponPointsRare=0' "trio questlog 2 cashout QuestRescueFatesTrue（$($co.rows -join ' ')）" "QuestStatus=$($st119['GameState.QuestStatus.QuestRescueFatesTrue'])，WeaponPointsRare 席1=$wp1 席2=$wp2，访客 $g1w/$g2w；$($r9[1])" $ok119
}

Save-Rows
Note "`nfailures: $($script:failures.Count) $($script:failures -join '; ')"
if ($script:failures.Count) { exit 1 }
