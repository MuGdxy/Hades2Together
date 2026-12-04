# M0 Milestone S6-S8 orthogonal live acceptance on the resident trio (D059/D035/D038/D053):
#   s6  6.1 I_Story01 force, 6.2 ZagreusPastMeeting 02..04_3 chain, 6.3b mirror blocked by spear,
#       6.3 HadesSpear01 -> world inventory HadesSpearPoints -> mirror -> 05 -> Hub, 6.4 ZeusPalaceMeeting02
#   s7  7.1 HecateAboutTyphonFight03 (D061-7 team holding view) + 7.1b 03_B, 7.2 HecateAboutStormStop01,
#       7.3 buy WorldUpgradeStormStop (D058-1/2), 7.4/7.5 StormStop Typhon -> MixerMythic world inventory,
#       7.6 Hub_PreRun surface door locked, 7.7 negative no second MixerMythicDrop
#   s8  8.1 ChronosBossWonAgainstHim01, 8.2 Hub_PreRun exit locked while TimeStop affordable,
#       8.3 buy WorldUpgradeTimeStop -> exit unlocked
# Run inside trio lock:
#   .\tools\h2t.ps1 trio run --owner mrun-b --expect 40m --wait 3600 --cmd "& .\tools\milestone\live-mrun-s6s8.ps1 -Out <dir> -Only s6,s7,s8 -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-mrun-s6s8",
    [string[]]$Only = @('s6', 's7', 's8'),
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
function WorldInv([string]$Res) {
    $r = Trio @('wallet', '1', $Res)
    $line = @($r.rows | Where-Object { $_ -cmatch '^inventory ' })[0]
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
function WaitNoSeatBlock([int]$Seat, [string]$Reason, [int]$Seconds = 30) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $line = ServerLine 'seatInputBlock '
        if (!$line -or $line -cnotmatch "${Seat}:[^ ]*${Reason}") { return $true }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $until)
    return $false
}
function Advance-TalkUntil([scriptblock]$StopCond, [int[]]$Seats = @(1, 2), [int]$Seconds = 120) {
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
function Close-RunClear([int]$Seconds = 90) {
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
        # Fallback if authority stock RunClear screen is open
        $bs = Trio @('screen', 'status') -Soft
        if ($bs -and $bs.server.screen.runClear -ceq 'true') {
            $null = Trio @('screen', 'close', 'runclear', '--timeout', '30') -Soft
            return 'screen:closed'
        }
        # Advance boss outro dialogue if any
        $null = Trio @('talk', '1', 'advance') -Soft
        $null = Trio @('talk', '2', 'advance') -Soft
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    return 'timeout'
}

$sectionZh = @{
    s6 = 'M0 S6 扎格列欧斯链与矛（6.1 I_Story01、6.2 会面链 02..04_3、6.3/6.3b 矛世界库存与镜子锁、6.4 宙斯二次会面）'
    s7 = 'M0 S7 止风（7.1/7.1b 提丰对白、7.2 止风对白、7.3 买止风、7.4/7.5 止风提丰与神话世界库存、7.6 地表门锁、7.7 负向）'
    s8 = 'M0 S8 止时（8.1 胜后克洛诺斯开场句、8.2 可买未买出口锁、8.3 买止时各付原价并解锁出口）'
}

function Publish-Section([string]$Sec, [string]$VideoFile, [object[]]$SecRows) {
    if (!$Publish -or !$VideoFile -or !(Test-Path -LiteralPath $VideoFile)) { return }
    $rbPath = Join-Path $Out "readbacks-$Sec.json"
    [IO.File]::WriteAllText($rbPath, $(if ($SecRows.Count) { ConvertTo-Json -InputObject $SecRows -Depth 4 } else { '[]' }), $utf8)
    $bad = @($SecRows | Where-Object { !$_.ok }).Count
    $verdict = if ($bad) { "失败 $bad/$($SecRows.Count) 条" } else { "通过 $($SecRows.Count) 条" }
    $title = "$($sectionZh[$Sec])，$verdict"
    $desc = "M0 后半段实机正交验收（tools/milestone/live-mrun-s6s8.ps1，段 $Sec，目录 $(Split-Path $Out -Leaf)）。每条边均为 CLI 预设/前态 + 单个原版动作 + 带超时状态轮询，读回权威与两访客窗口（木偶/同伴绘制、viewGuard 增量 0、隔离增量 0）。"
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
# S6: Zagreus chain (6.1, 6.2 x6, 6.3b, 6.3, 6.4)
# ================================================================================================
Section 's6' {
    # ---- 6.1 I_Story01 forced on single offered exit door ----
    # Retail I_Story01 requires GameState.RoomsEntered.I_Intro > 1 and CurrentRun.BiomeDepthCache >= 2 (ForceAtBiomeDepthMin = 2).
    Note "## 6.1 I_Story01 forced from 1-door I_Combat02 (P6_02, RoomsEntered.I_Intro=2, BiomeDepthCache=2)"
    $null = Trio @('reset', 'new', 'I_Combat02', '--preset', 'P6_02',
        '--set', 'GameState.RoomsEntered.I_Intro=2', '--set', 'GameState.RoomCountCache.I_Intro=2')
    $null = Trio @('wait', 'guests=I_Combat02', '--timeout', '90')
    $null = Trio @('state', 'set', 'CurrentRun.BiomeDepthCache=2')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('env', 'clear')
    $rw = Trio @('wait', 'reward', '--timeout', '30') -Soft
    if ($rw -and $rw.value) {
        $null = Trio @('reward', 'take', '1', "$($rw.value)") -Soft
        $null = Trio @('reward', 'take', '2', "$($rw.value)") -Soft
    }
    $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
    $b = Baseline
    $null = Trio @('exit', '1', 'start')
    $null = Trio @('exit', '2', 'confirm')
    $null = Trio @('wait', 'map=I_Story01', '--timeout', '60') -Soft
    $null = Trio @('wait', 'guests=I_Story01', '--timeout', '60') -Soft
    $st = Read-State @('map', 'GameState.RoomsEntered.I_Story01', 'CurrentRun.CurrentRoom.Encounter.Name')
    $r9 = Rule9 $b '6.1'
    $ok = @((Check ($st.map -ceq 'I_Story01') "6.1 entered I_Story01 (map=$($st.map))"),
        (Check ((Num $st['GameState.RoomsEntered.I_Story01']) -ge 1) "6.1 RoomsEntered.I_Story01=$($st['GameState.RoomsEntered.I_Story01'])"),
        $r9[0]) -notcontains $false
    Row '6.1 强制进 I_Story01' 'P6_02，I_Combat02（单出口门）清场并领 ClockworkGoal，未进过 I_Story01' 'exit 1 start + exit 2 confirm（走原版单扇门）' "map=$($st.map) 遭遇=$($st['CurrentRun.CurrentRoom.Encounter.Name']) RoomsEntered.I_Story01=$($st['GameState.RoomsEntered.I_Story01'])；$($r9[1])" $ok

    # ---- Helper for I_PostBoss01 meeting (DreamBed -> [Spear] -> NightMirror -> Zagreus -> Hub_Main) ----
    function Run-ZagreusMeeting([string]$Tag, [string]$Preset, [string]$LineName, [switch]$TestSpear) {
        Note "## $Tag $LineName ($Preset)"
        $null = Trio @('reset', 'new', 'I_PostBoss01', '--preset', $Preset)
        $null = Trio @('wait', 'guests=I_PostBoss01', '--timeout', '90')
        $null = Trio @('god', 'all', 'off')
        # Step 1: DreamBed01 (310036)
        $null = Trio @('teleport', '1', 'near', '310036')
        $null = Trio @('use', '1', '310036')
        $null = Trio @('wait', 'field', 'CurrentRun.UseRecord.DreamBed01', '>=', '1', '--timeout', '30')
        $null = Trio @('wait', 'field', 'CurrentRun.CurrentRoom.InDreamState', '==', 'true', '--timeout', '30') -Soft
        $null = WaitNoSeatBlock 1 'MelUsedSystemObject' 30

        if ($TestSpear) {
            # 6.3b Negative: NightMirror01 (741588) OnUsedGameStateRequirements must refuse TimeMirrorPresentation while HadesSpear01 (800279) is unused
            # (Retail InteractLogic.lua:315 records UseRecord before checking OnUsedGameStateRequirements, and RoomDataI.lua:3505 pre-places
            # NPC_Zagreus_Past_01 at load; refusal skips TimeMirrorPresentation, so 741588 stays useable in `use list` and seat 1 stays in
            # the bedroom >2000 units away from NPC_Zagreus_Past_01 instead of warping to Time Hall 772205.)
            $bNeg = Baseline
            $null = Trio @('teleport', '1', 'near', '741588')
            $null = Trio @('use', '1', '741588') -Soft
            $null = WaitNoSeatBlock 1 'MelUsedSystemObject' 10
            $ulNeg = Trio @('use', 'list', '1')
            $mirrorStillUseable = ("$($ulNeg.rows -join ' ')" -cmatch '\bid=741588\b')
            $nlNeg = Trio @('npc', 'list') -Soft
            $zagLine = @($nlNeg.rows | Where-Object { $_ -cmatch 'NPC_Zagreus_Past_01' })[0]
            $zagDist1 = if ($zagLine -cmatch 'distance=1:(\d+)') { [int]$Matches[1] } else { -1 }
            $spearStillUnused = (Read-State @('CurrentRun.UseRecord.HadesSpear01', 'GameState.TextLinesRecord.ZagreusPastMeeting05'))
            $r9Neg = Rule9 $bNeg '6.3b'
            $okNeg = @((Check ($mirrorStillUseable -and $zagDist1 -gt 2000 -and $spearStillUnused['CurrentRun.UseRecord.HadesSpear01'] -ceq 'nil' -and $spearStillUnused['GameState.TextLinesRecord.ZagreusPastMeeting05'] -ceq 'nil') "6.3b NightMirror01 refused TimeMirrorPresentation while HadesSpear01 unused (mirrorUseable=$mirrorStillUseable, zagDist1=$zagDist1)"),
                $r9Neg[0]) -notcontains $false
            Row '6.3b 负向：矛未用镜子不可用' 'P6_05 在 I_PostBoss01，已用床（DreamBed01），HadesSpear01（800279）在场未用' 'trio use 1 741588（NightMirror01）' "OnUsedGameStateRequirements 拒绝 TimeMirrorPresentation（镜子仍可交互=$mirrorStillUseable，席1距扎格列欧斯=$zagDist1，05=$($spearStillUnused['GameState.TextLinesRecord.ZagreusPastMeeting05'])）；$($r9Neg[1])" $okNeg

            # 6.3 Spear: use HadesSpear01 (800279) -> HadesSpearPoints=1 in world inventory (D058-1)
            $bSp = Baseline
            $inv0 = WorldInv 'HadesSpearPoints'
            $null = Trio @('teleport', '1', 'near', '800279')
            $null = Trio @('use', '1', '800279')
            $null = Trio @('wait', 'field', 'CurrentRun.UseRecord.HadesSpear01', '>=', '1', '--timeout', '30')
            $null = Trio @('wait', 'field', 'GameState.Resources.HadesSpearPoints', '>=', '1', '--timeout', '30')
            $null = WaitNoSeatBlock 1 'UseHadesSpearPresentation' 30
            $inv1 = WorldInv 'HadesSpearPoints'
            $w1 = Wallet 1 'HadesSpearPoints'; $w2 = Wallet 2 'HadesSpearPoints'
            $r9Sp = Rule9 $bSp '6.3-spear'
            $okSp = @((Check ($inv0 -eq 0 -and $inv1 -eq 1 -and $w1 -eq 1 -and $w2 -eq 1) "6.3 HadesSpearPoints in world inventory $inv0->$inv1 (seat1=$w1 seat2=$w2)"),
                $r9Sp[0]) -notcontains $false
            Row '6.3a 拾取矛进世界库存' '6.3b 后态，世界库存 HadesSpearPoints=0' 'trio use 1 800279（HadesSpear01）' "世界库存 HadesSpearPoints $inv0->$inv1（席1=$w1 席2=$w2，D058-1）；$($r9Sp[1])" $okSp
        }

        # Step 2: NightMirror01 (741588)
        $b = Baseline
        $null = Trio @('teleport', '1', 'near', '741588')
        $null = Trio @('use', '1', '741588')
        $null = Trio @('wait', 'field', 'CurrentRun.UseRecord.NightMirror01', '>=', '1', '--timeout', '30')
        $null = WaitNoSeatBlock 1 'MelUsedSystemObject' 45

        # Step 3: Talk to NPC_Zagreus_Past_01 -> advance -> KillHero -> Hub_Main
        $null = Trio @('teleport', '1', 'near', 'NPC_Zagreus_Past_01')
        $null = Trio @('teleport', '2', 'near', 'NPC_Zagreus_Past_01')
        $null = Trio @('talk', '1', 'use', 'NPC_Zagreus_Past_01')
        $res = Advance-TalkUntil {
            $m = (Read-State @('map')).map
            return ($m -ceq 'Hub_Main')
        } @(1, 2) 150
        $null = Trio @('wait', 'map=Hub_Main', '--timeout', '60') -Soft
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90') -Soft
        $st = Read-State @('map', "GameState.TextLinesRecord.$LineName")
        $g1r = WaitHubGet 1 "TextLinesRecord.$LineName" 'value=true' 20
        $g2r = WaitHubGet 2 "TextLinesRecord.$LineName" 'value=true' 20
        $r9 = Rule9 $b $Tag -HubMode
        $ok = @((Check ($st.map -ceq 'Hub_Main') "$Tag returned to Hub_Main ($($st.map))"),
            (Check ($st["GameState.TextLinesRecord.$LineName"] -ceq 'true') "$Tag server $LineName=$($st["GameState.TextLinesRecord.$LineName"])"),
            (Check ($g1r -cmatch 'value=true' -and $g2r -cmatch 'value=true') "$Tag both guests record $LineName ($g1r; $g2r)"),
            $r9[0]) -notcontains $false
        Row "$Tag 扎格列欧斯 $LineName" "I_PostBoss01（预设 $Preset），用床$(if ($TestSpear) { '+矛' })" "用镜（741588）→ 对话 $LineName 推进到底（$($res.adv) 次）→ KillHero 回营" "map=$($st.map)，权威 $LineName=$($st["GameState.TextLinesRecord.$LineName"])，访客 $g1r / $g2r；$($r9[1])" $ok
    }

    foreach ($pair in @(
        @('6.2a', 'P6_02', 'ZagreusPastMeeting02'),
        @('6.2b', 'P6_02_2', 'ZagreusPastMeeting02_2'),
        @('6.2c', 'P6_03', 'ZagreusPastMeeting03'),
        @('6.2d', 'P6_04', 'ZagreusPastMeeting04'),
        @('6.2e', 'P6_04_2', 'ZagreusPastMeeting04_2'),
        @('6.2f', 'P6_04_3', 'ZagreusPastMeeting04_3')
    )) {
        Run-ZagreusMeeting $pair[0] $pair[1] $pair[2]
    }
    Run-ZagreusMeeting '6.3' 'P6_05' 'ZagreusPastMeeting05' -TestSpear

    # ---- 6.4 ZeusPalaceMeeting02 in Q_Story01 ----
    Note "## 6.4 ZeusPalaceMeeting02 in Q_Story01 (P6_02)"
    $null = Trio @('reset', 'new', 'Q_Story01', '--preset', 'P6_02')
    $null = Trio @('wait', 'guests=Q_Story01', '--timeout', '90')
    $b = Baseline
    $null = Trio @('npc', 'queue', 'NPC_Zeus_Story_01', 'ZeusPalaceMeeting02', '1')
    $null = Trio @('teleport', '1', 'near', 'NPC_Zeus_Story_01')
    $null = Trio @('teleport', '2', 'near', 'NPC_Zeus_Story_01')
    $null = Trio @('talk', '1', 'use', 'NPC_Zeus_Story_01')
    $res = Advance-TalkUntil {
        $v = (Read-State @('GameState.TextLinesRecord.ZeusPalaceMeeting02'))['GameState.TextLinesRecord.ZeusPalaceMeeting02']
        $ts = ServerLine 'talk '
        return ($v -ceq 'true' -and $ts -cmatch 'phase=idle')
    } @(1, 2) 120
    $st = Read-State @('GameState.TextLinesRecord.ZeusPalaceMeeting02')
    $r9 = Rule9 $b '6.4'
    $ok = @((Check ($st['GameState.TextLinesRecord.ZeusPalaceMeeting02'] -ceq 'true') "6.4 ZeusPalaceMeeting02 recorded"),
        (Check ($res.g1 -and $res.g2) "6.4 both guests presented ZeusPalaceMeeting02"),
        $r9[0]) -notcontains $false
    Row '6.4 宫殿宙斯二次会面' 'P6_02 在 Q_Story01，两席近 NPC_Zeus_Story_01，npc queue ZeusPalaceMeeting02' "talk 1 use NPC_Zeus_Story_01 推进到底（$($res.adv) 次）" "ZeusPalaceMeeting02=$($st['GameState.TextLinesRecord.ZeusPalaceMeeting02'])；G1 $($res.g1)；G2 $($res.g2)；$($r9[1])" $ok
}

# ================================================================================================
# S7: StormStop (7.1, 7.1b, 7.2, 7.3, 7.4, 7.5, 7.6, 7.7)
# ================================================================================================
Section 's7' {
    # ---- 7.1 HecateAboutTyphonFight03 (Hub local mode + D061-7 team holding view: only seat 2 holds MixerQBoss=1) ----
    Note "## 7.1 HecateAboutTyphonFight03 (P7a, Q_Boss01 cleared, only seat 2 holds MixerQBoss=1)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P7a', '--night', 'Q_Boss01', '--cleared')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'MixerQBoss', '0')
    $null = Trio @('wallet', 'set', '2', 'MixerQBoss', '1')
    WaitChecks 3 40
    $b = Baseline
    $null = Trio @('hub', 'near', '1', 'NPC_Hecate_01')
    $null = Trio @('hub', 'near', '2', 'NPC_Hecate_01')
    $tk = Trio @('hub', 'talk', '1', 'NPC_Hecate_01', 'HecateAboutTyphonFight03')
    $res = Advance-TalkUntil {
        $tl = ServerLine 'hubTalk '
        $v = (Read-State @('GameState.TextLinesRecord.HecateAboutTyphonFight03'))['GameState.TextLinesRecord.HecateAboutTyphonFight03']
        return ($v -ceq 'true' -and $tl -cmatch 'lines=HecateAboutTyphonFight03\b' -and $tl -cmatch 'state=(done|failed)')
    } @(1, 2) 90
    $st = Read-State @('GameState.TextLinesRecord.HecateAboutTyphonFight03')
    $g1r = WaitHubGet 1 'TextLinesRecord.HecateAboutTyphonFight03' 'value=true' 120
    $g2r = WaitHubGet 2 'TextLinesRecord.HecateAboutTyphonFight03' 'value=true' 120
    $r9 = Rule9 $b '7.1' -HubMode
    $ok = @((Check ($st['GameState.TextLinesRecord.HecateAboutTyphonFight03'] -ceq 'true') "7.1 HecateAboutTyphonFight03 recorded (D061-7 team holding view: seat1=0 seat2=1)"),
        (Check ($g1r -cmatch 'value=true' -and $g2r -cmatch 'value=true') "7.1 both guests hold HecateAboutTyphonFight03 ($g1r; $g2r)"),
        $r9[0]) -notcontains $false
    Row '7.1 赫卡忒提丰对白（D061-7 持有团队视图）' 'P7a + Q_Boss01 通关回营，仅席2 持有 MixerQBoss=1（席1=0）' "hub talk 1 NPC_Hecate_01 HecateAboutTyphonFight03（$($tk.reply)），推进 $($res.adv) 次" "权威=$($st['GameState.TextLinesRecord.HecateAboutTyphonFight03'])，访客 $g1r / $g2r；$($r9[1])" $ok

    # ---- 7.1b HecateAboutTyphonFight03_B (§8 confirmation: TyphonHead kills=1, Q_Boss01 entered > 1) ----
    Note "## 7.1b HecateAboutTyphonFight03_B (§8 check: 1 Typhon kill, RoomsEntered.Q_Boss01=2)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P6_base', '--night', 'Q_Boss01', '--cleared',
        '--set', 'GameState.RoomsEntered.Q_Boss01=2', '--set', 'GameState.RoomCountCache.Q_Boss01=2')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'MixerQBoss', '1')
    WaitChecks 3 40
    $b = Baseline
    $null = Trio @('hub', 'near', '1', 'NPC_Hecate_01')
    $null = Trio @('hub', 'near', '2', 'NPC_Hecate_01')
    $tkb = Trio @('hub', 'talk', '1', 'NPC_Hecate_01', 'HecateAboutTyphonFight03_B')
    $resb = Advance-TalkUntil {
        $tl = ServerLine 'hubTalk '
        $v = (Read-State @('GameState.TextLinesRecord.HecateAboutTyphonFight03_B'))['GameState.TextLinesRecord.HecateAboutTyphonFight03_B']
        return ($v -ceq 'true' -and $tl -cmatch 'lines=HecateAboutTyphonFight03_B\b' -and $tl -cmatch 'state=(done|failed)')
    } @(1, 2) 90
    $stb = Read-State @('GameState.TextLinesRecord.HecateAboutTyphonFight03_B')
    $g1b = WaitHubGet 1 'TextLinesRecord.HecateAboutTyphonFight03_B' 'value=true' 120
    $g2b = WaitHubGet 2 'TextLinesRecord.HecateAboutTyphonFight03_B' 'value=true' 120
    $r9b = Rule9 $b '7.1b' -HubMode
    $okb = @((Check ($stb['GameState.TextLinesRecord.HecateAboutTyphonFight03_B'] -ceq 'true') "7.1b HecateAboutTyphonFight03_B triggered on kills=1 & Q_Boss01>1"),
        (Check ($g1b -cmatch 'value=true' -and $g2b -cmatch 'value=true') "7.1b both guests hold 03_B ($g1b; $g2b)"),
        $r9b[0]) -notcontains $false
    Row '7.1b §8 确认：HecateAboutTyphonFight03_B' 'P6_base（TyphonHead 击杀=1）+ RoomsEntered.Q_Boss01=2 + 本夜 Q_Boss01 通关' "hub talk 1 NPC_Hecate_01 HecateAboutTyphonFight03_B（$($tkb.reply)）" "权威=$($stb['GameState.TextLinesRecord.HecateAboutTyphonFight03_B'])，访客 $g1b / $g2b；$($r9b[1])" $okb

    # ---- 7.2 HecateAboutStormStop01 ----
    Note "## 7.2 HecateAboutStormStop01 (P7a + 03, Q_Boss01 cleared)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P7a', '--night', 'Q_Boss01', '--cleared',
        '--set', 'GameState.TextLinesRecord.HecateAboutTyphonFight03=true')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    WaitChecks 2 40
    $b = Baseline
    $null = Trio @('hub', 'near', '1', 'NPC_Hecate_01')
    $null = Trio @('hub', 'near', '2', 'NPC_Hecate_01')
    $tk2 = Trio @('hub', 'talk', '2', 'NPC_Hecate_01', 'HecateAboutStormStop01')
    $res2 = Advance-TalkUntil {
        $tl = ServerLine 'hubTalk '
        $v = (Read-State @('GameState.TextLinesRecord.HecateAboutStormStop01'))['GameState.TextLinesRecord.HecateAboutStormStop01']
        return ($v -ceq 'true' -and $tl -cmatch 'lines=HecateAboutStormStop01\b' -and $tl -cmatch 'state=(done|failed)')
    } @(1, 2) 90
    $st2 = Read-State @('GameState.TextLinesRecord.HecateAboutStormStop01')
    $g1r2 = WaitHubGet 1 'TextLinesRecord.HecateAboutStormStop01' 'value=true' 120
    $g2r2 = WaitHubGet 2 'TextLinesRecord.HecateAboutStormStop01' 'value=true' 120
    $r92 = Rule9 $b '7.2' -HubMode
    $ok2 = @((Check ($st2['GameState.TextLinesRecord.HecateAboutStormStop01'] -ceq 'true') "7.2 HecateAboutStormStop01 recorded on authority"),
        (Check ($g1r2 -cmatch 'value=true' -and $g2r2 -cmatch 'value=true') "7.2 both guests hold HecateAboutStormStop01 ($g1r2; $g2r2)"),
        $r92[0]) -notcontains $false
    Row '7.2 赫卡忒止风对白' 'P7a + HecateAboutTyphonFight03，Q_Boss01 通关回营' "hub talk 2 NPC_Hecate_01 HecateAboutStormStop01（$($tk2.reply)），推进 $($res2.adv) 次" "权威=$($st2['GameState.TextLinesRecord.HecateAboutStormStop01'])，访客 $g1r2 / $g2r2；$($r92[1])" $ok2

    # ---- 7.3 Buy WorldUpgradeStormStop (D058-1 world key HadesSpearPoints, D058-2 each seat pays MixerIBoss=1, MixerQBoss=4) ----
    Note "## 7.3 Buy WorldUpgradeStormStop (P7b, world HadesSpearPoints=1, seat1 1/4, seat2 2/5)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P7b', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'HadesSpearPoints', '1')
    $null = Trio @('wallet', 'set', '1', 'MixerIBoss', '1'); $null = Trio @('wallet', 'set', '1', 'MixerQBoss', '4')
    $null = Trio @('wallet', 'set', '2', 'MixerIBoss', '2'); $null = Trio @('wallet', 'set', '2', 'MixerQBoss', '5')
    WaitChecks 3 40
    $b = Baseline
    $hbReq = Trio @('hub', 'buy', '1', 'WorldUpgradeStormStop')
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $cf = Trio @('buy', 'confirm', '2') -Soft; if ($cf) { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $buyLine = WaitBuyDone 'WorldUpgradeStormStop' 45
    $u1 = WaitHubGet 1 'WorldUpgrades.WorldUpgradeStormStop' 'value=true' 120
    $u2 = WaitHubGet 2 'WorldUpgrades.WorldUpgradeStormStop' 'value=true' 120
    $st = Read-State @('GameState.WorldUpgrades.WorldUpgradeStormStop', 'GameState.WorldUpgradesAdded.WorldUpgradeStormStop')
    $sp = WorldInv 'HadesSpearPoints'
    $i1 = Wallet 1 'MixerIBoss'; $q1 = Wallet 1 'MixerQBoss'
    $i2 = Wallet 2 'MixerIBoss'; $q2 = Wallet 2 'MixerQBoss'
    $r9 = Rule9 $b '7.3' -HubMode
    $ok = @((Check ($st['GameState.WorldUpgrades.WorldUpgradeStormStop'] -ceq 'true' -and $st['GameState.WorldUpgradesAdded.WorldUpgradeStormStop'] -ceq 'true') "7.3 WorldUpgradeStormStop written"),
        (Check ($sp -eq 0) "7.3 world inventory HadesSpearPoints 1->0 (got $sp)"),
        (Check ($i1 -eq 0 -and $q1 -eq 0 -and $i2 -eq 1 -and $q2 -eq 1) "7.3 each seat paid full cost (s1=$i1/$q1 s2=$i2/$q2)"),
        (Check ($u1 -cmatch 'value=true' -and $u2 -cmatch 'value=true') "7.3 both guests hold StormStop ($u1; $u2)"),
        $r9[0]) -notcontains $false
    Row '7.3 釜购买止风（D058-1/2）' 'P7b，世界库存 HadesSpearPoints=1；席1 沙1/镜4，席2 沙2/镜5' "hub buy 1 WorldUpgradeStormStop + buy confirm 2（$($hbReq.reply)）" "StormStop=$($st['GameState.WorldUpgrades.WorldUpgradeStormStop'])，世界矛=$sp，席1 沙$i1/镜$q1，席2 沙$i2/镜$q2；访客 $u1 / $u2；$($r9[1])" $ok

    # ---- 7.4 & 7.5 StormStop Typhon kill -> MixerMythicDrop -> world inventory MixerMythic=1 ----
    Note "## 7.4 & 7.5 StormStop Typhon kill (Q_Boss01, P7) -> MixerMythicDrop -> world inventory MixerMythic=1"
    $null = Trio @('godkeep', 'on')
    $null = Trio @('reset', 'new', 'Q_Boss01', '--preset', 'P7')
    $null = Trio @('wait', 'guests=Q_Boss01', '--timeout', '90')
    $null = Trio @('god', 'all', 'lock')
    $gTy = @{ boss = 'TyphonHead'; line = '' }
    Wait-Fight $gTy
    $null = Push-LastStage $gTy
    $b = Baseline
    $null = Trio @('boss', 'kill', '--unit', 'TyphonHead', '--timeout', '30')
    $rcRes = Close-RunClear 120
    $null = Trio @('wait', 'field', 'GameState.TyphonDefeatedWithStormStop', '==', 'true', '--timeout', '60') -Soft
    # Find MixerMythicDrop in pickups / rewards
    $mythicId = $null
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $rl = Trio @('reward', 'list', '1') -Soft
        $ml = @($rl.rows | Where-Object { $_ -cmatch 'MixerMythicDrop' })[0]
        if ($ml -cmatch 'id=(\d+)') { $mythicId = $Matches[1]; break }
        $nl = Trio @('npc', 'list') -Soft
        $pk = @($nl.rows | Where-Object { $_ -cmatch 'MixerMythicDrop:(\d+)' })[0]
        if ($pk -cmatch 'MixerMythicDrop:(\d+)') { $mythicId = $Matches[1]; break }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    $st = Read-State @('GameState.TyphonDefeatedWithStormStop', 'CurrentRun.Cleared')
    $r9 = Rule9 $b '7.4'
    $ok74 = @((Check ($st['GameState.TyphonDefeatedWithStormStop'] -ceq 'true') "7.4 TyphonDefeatedWithStormStop=$($st['GameState.TyphonDefeatedWithStormStop'])"),
        (Check ([bool]$mythicId) "7.4 MixerMythicDrop spawned (id=$mythicId, runclear=$rcRes)"),
        $r9[0]) -notcontains $false
    Row '7.4 止风击杀提丰掉落神话材料' 'P7 在 Q_Boss01，CLI 推进 TyphonHead 到末段' "boss kill + 关结算（$rcRes）" "TyphonDefeatedWithStormStop=$($st['GameState.TyphonDefeatedWithStormStop'])，MixerMythicDrop id=$mythicId；$($r9[1])" $ok74

    # 7.5 Seat 2 picks up MixerMythicDrop -> world inventory MixerMythic=1
    $b75 = Baseline
    $m0 = WorldInv 'MixerMythic'
    if ($mythicId) {
        $null = Trio @('teleport', '2', 'near', $mythicId)
        $null = Trio @('use', '2', $mythicId)
        $null = Trio @('wait', 'field', 'GameState.Resources.MixerMythic', '>=', '1', '--timeout', '30') -Soft
    }
    $m1 = WorldInv 'MixerMythic'
    $mw1 = Wallet 1 'MixerMythic'; $mw2 = Wallet 2 'MixerMythic'
    $r975 = Rule9 $b75 '7.5'
    $ok75 = @((Check ($m0 -eq 0 -and $m1 -eq 1 -and $mw1 -eq 1 -and $mw2 -eq 1) "7.5 MixerMythic in world inventory $m0->$m1 (seat1=$mw1 seat2=$mw2)"),
        $r975[0]) -notcontains $false
    Row '7.5 拾取神话材料进世界库存（D058-1）' "7.4 后态，MixerMythicDrop id=$mythicId，世界库存 MixerMythic=$m0" "席2 拾取（use 2 $mythicId）" "世界库存 MixerMythic $m0->$m1（席1=$mw1 席2=$mw2）；$($r975[1])" $ok75

    # ---- 7.6 Hub_PreRun surface door locked (SurfaceRouteLockedByTyphonKill) ----
    Note "## 7.6 Hub_PreRun surface door 555784 locked (P7 + TyphonDefeatedWithStormStop=true)"
    $null = Trio @('reset', 'new', 'Hub_PreRun', '--preset', 'P7', '--night', 'Q_Boss01', '--cleared',
        '--set', 'GameState.TyphonDefeatedWithStormStop=true')
    $null = Trio @('wait', 'guests=Hub_PreRun', '--timeout', '90')
    $b = Baseline
    $uList = Trio @('use', 'list', '1')
    $uText = "$($uList.header) $($uList.rows -join ' ')"
    $doorOpen = $uText -cmatch '\b555784\b'
    $doorLocked = $uText -cmatch '\b558268\b'
    $st = Read-State @('GameState.TyphonDefeatedWithStormStop', 'GameState.ReachedTrueEnding')
    $r9 = Rule9 $b '7.6' -HubMode
    $ok = @((Check (-not $doorOpen -and $doorLocked) "7.6 surface door 555784 absent ($doorOpen) and locked door 558268 active ($doorLocked) while SurfaceRouteLockedByTyphonKill holds ($uText)"),
        (Check ($st['GameState.TyphonDefeatedWithStormStop'] -ceq 'true' -and $st['GameState.ReachedTrueEnding'] -cne 'true') "7.6 lock condition active"),
        $r9[0]) -notcontains $false
    Row '7.6 止风后地表门锁定' 'P7 + TyphonDefeatedWithStormStop=true 进入 Hub_PreRun' '读回可交互对象列表（use list 1）' "解锁门 555784=$doorOpen，锁定门 558268=$doorLocked，TyphonDefeatedWithStormStop=$($st['GameState.TyphonDefeatedWithStormStop'])；$($r9[1])" $ok

    # ---- 7.7 Negative: second StormStop Typhon kill does NOT spawn MixerMythicDrop ----
    Note "## 7.7 Negative: Typhon kill with TyphonDefeatedWithStormStop=true drops NO MixerMythicDrop"
    $null = Trio @('reset', 'new', 'Q_Boss01', '--preset', 'P7', '--set', 'GameState.TyphonDefeatedWithStormStop=true')
    $null = Trio @('wait', 'guests=Q_Boss01', '--timeout', '90')
    $null = Trio @('god', 'all', 'lock')
    Wait-Fight $gTy
    $null = Push-LastStage $gTy
    $b = Baseline
    $null = Trio @('boss', 'kill', '--unit', 'TyphonHead', '--timeout', '30')
    $rcRes2 = Close-RunClear 120
    $null = Trio @('wait', 'reward', '--timeout', '40') -Soft
    # Wait for encounter completion and room exits unlocked / MixerQBossDrop settled
    $null = Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'TyphonHead', '--timeout', '30') -Soft
    $rl = Trio @('reward', 'list', '1') -Soft
    $nl = Trio @('npc', 'list') -Soft
    $allDrops = "$($rl.rows -join ' ') | $($nl.rows -join ' ')"
    $hasMythic = $allDrops -cmatch 'MixerMythicDrop'
    $hasQBoss = $allDrops -cmatch 'MixerQBossDrop'
    $r9 = Rule9 $b '7.7'
    $ok = @((Check ($hasQBoss -and -not $hasMythic) "7.7 MixerQBossDrop=$hasQBoss and NO MixerMythicDrop=$hasMythic ($allDrops)"),
        $r9[0]) -notcontains $false
    Row '7.7 负向：二次击杀不再掉神话材料' 'P7 + TyphonDefeatedWithStormStop=true 在 Q_Boss01，推进到末段' "boss kill + 关结算（$rcRes2）" "MixerQBossDrop=$hasQBoss，MixerMythicDrop=$hasMythic；$($r9[1])" $ok
}

# ================================================================================================
# S8: TimeStop (8.1, 8.2, 8.3)
# ================================================================================================
Section 's8' {
    # ---- 8.1 ChronosBossWonAgainstHim01 in I_Boss01 ----
    Note "## 8.1 ChronosBossWonAgainstHim01 in I_Boss01 (P6_base, LastBossHealthBarRecord.Chronos=0)"
    $null = Trio @('godkeep', 'on')
    $null = Trio @('reset', 'new', 'I_Boss01', '--preset', 'P6_base')
    $null = Trio @('wait', 'guests=I_Boss01', '--timeout', '90')
    $null = Trio @('god', 'all', 'lock')
    $b = Baseline
    $res = Advance-TalkUntil {
        $v = (Read-State @('GameState.TextLinesRecord.ChronosBossWonAgainstHim01'))['GameState.TextLinesRecord.ChronosBossWonAgainstHim01']
        $rb = Trio @('boss', 'status', '--unit', 'Chronos') -Soft
        $u = if ($rb) { Main-Unit $rb 'Chronos' } else { $null }
        return ($v -ceq 'true' -and $u -and (Num $u.stage) -ge 1)
    } @(1, 2) 120
    $st = Read-State @('GameState.TextLinesRecord.ChronosBossWonAgainstHim01')
    $rb = Trio @('boss', 'status', '--unit', 'Chronos')
    $u = Main-Unit $rb 'Chronos'
    $r9 = Rule9 $b '8.1'
    $ok = @((Check ($st['GameState.TextLinesRecord.ChronosBossWonAgainstHim01'] -ceq 'true') "8.1 ChronosBossWonAgainstHim01 recorded"),
        (Check ($u -and (Num $u.stage) -ge 1) "8.1 fight started ($(Unit-Text $u))"),
        $r9[0]) -notcontains $false
    Row '8.1 胜后克洛诺斯开场句' 'P6_base（LastBossHealthBarRecord.Chronos=0）进 I_Boss01' "推进开场共享对白（$($res.adv) 次）" "ChronosBossWonAgainstHim01=$($st['GameState.TextLinesRecord.ChronosBossWonAgainstHim01'])，$(Unit-Text $u)；$($r9[1])" $ok

    # ---- 8.2 Hub_PreRun exit locked while WorldUpgradeTimeStop affordable (D061-7: all seats afford) ----
    Note "## 8.2 Hub_PreRun exit locked while TimeStop affordable (P8a, MixerMythic=1, both seats MixerIBoss=7)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P8a', '--night', 'I_Boss01', '--cleared',
        '--set', 'GameState.Resources.MixerMythic=1', '--set', 'GameState.Resources.MixerIBoss=7')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    WaitChecks 3 40
    $b = Baseline
    $swBlocked = Trio @('hub', 'switch', '1', 'Hub_PreRun') -Soft
    # Check whether guest 1 stayed on Hub_Main (blocked by BlockedByNarrative on 391697)
    $pos1 = ServerLine 'hubPositions '
    $loc1 = GuestLine 1 'hubLocal '
    $r9 = Rule9 $b '8.2' -HubMode
    $blocked = ($loc1 -cmatch 'localHub=Hub_Main') -and ($pos1 -cnotmatch '(\A| )1:Hub_PreRun:')
    $ok = @((Check $blocked "8.2 Hub_PreRun exit blocked while TimeStop affordable (reply=$($swBlocked.reply); $loc1; $pos1)"),
        $r9[0]) -notcontains $false
    Row '8.2 止时可买未买时出口被锁' 'P8a 在 Hub_Main，世界库存 MixerMythic=1，两席各 MixerIBoss=7' "席1 尝试进 Hub_PreRun（hub switch 1 Hub_PreRun：$($swBlocked.reply)）" "仍停在 Hub_Main（$loc1；$pos1）；$($r9[1])" $ok

    # ---- 8.3 Buy WorldUpgradeTimeStop -> unlocks Hub_PreRun exit ----
    Note "## 8.3 Buy WorldUpgradeTimeStop (seat1 7->0, seat2 8->1, world MixerMythic 1->0) -> exit unlocks"
    $null = Trio @('wallet', 'set', '1', 'MixerMythic', '1')
    $null = Trio @('wallet', 'set', '1', 'MixerIBoss', '7')
    $null = Trio @('wallet', 'set', '2', 'MixerIBoss', '8')
    WaitChecks 4 40
    $b = Baseline
    $hbReq = Trio @('hub', 'buy', '1', 'WorldUpgradeTimeStop')
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $cf = Trio @('buy', 'confirm', '2') -Soft; if ($cf) { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $buyLine = WaitBuyDone 'WorldUpgradeTimeStop' 45
    $u1 = WaitHubGet 1 'WorldUpgrades.WorldUpgradeTimeStop' 'value=true' 120
    $u2 = WaitHubGet 2 'WorldUpgrades.WorldUpgradeTimeStop' 'value=true' 120
    $st = Read-State @('GameState.WorldUpgrades.WorldUpgradeTimeStop', 'GameState.WorldUpgradesAdded.WorldUpgradeTimeStop')
    $mm = WorldInv 'MixerMythic'
    $i1 = Wallet 1 'MixerIBoss'; $i2 = Wallet 2 'MixerIBoss'
    # Now switch seat 1 to Hub_PreRun: must succeed!
    $swOk = Trio @('hub', 'switch', '1', 'Hub_PreRun') -Soft
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $pos = ServerLine 'hubPositions '; if ($pos -cmatch '(\A| )1:Hub_PreRun:') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $r9 = Rule9 $b '8.3' -HubMode
    $ok = @((Check ($st['GameState.WorldUpgrades.WorldUpgradeTimeStop'] -ceq 'true' -and $st['GameState.WorldUpgradesAdded.WorldUpgradeTimeStop'] -ceq 'true') "8.3 WorldUpgradeTimeStop written"),
        (Check ($mm -eq 0) "8.3 world inventory MixerMythic 1->0 (got $mm)"),
        (Check ($i1 -eq 0 -and $i2 -eq 1) "8.3 each seat paid 7 MixerIBoss (s1=$i1 s2=$i2)"),
        (Check ($u1 -cmatch 'value=true' -and $u2 -cmatch 'value=true') "8.3 both guests hold TimeStop ($u1; $u2)"),
        (Check ($pos -cmatch '(\A| )1:Hub_PreRun:') "8.3 Hub_PreRun exit unlocked and seat 1 entered Hub_PreRun ($pos; $($swOk.reply))"),
        $r9[0]) -notcontains $false
    Row '8.3 釜购买止时并解锁出口' '8.2 后态，席2 调整为 MixerIBoss=8' "hub buy 1 WorldUpgradeTimeStop + buy confirm 2 → hub switch 1 Hub_PreRun" "TimeStop=$($st['GameState.WorldUpgrades.WorldUpgradeTimeStop'])，世界神话=$mm，席1 沙$i1、席2 沙$i2，席1 进 Hub_PreRun（$pos）；$($r9[1])" $ok
}

Save-Rows
Note "`nfailures: $($script:failures.Count) $($script:failures -join '; ')"
if ($script:failures.Count) { exit 1 }
