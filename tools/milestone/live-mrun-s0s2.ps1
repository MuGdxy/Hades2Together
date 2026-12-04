# M0 Milestone 前半段实机验收：S0 (0.1-0.5 + 0.5b)、S1 (1.1-1.4)、S2 (2.1-2.16) (D059)
# 严格正交（D035/D053/D079）：每条边 = CLI 前态/检查点 + 1 个原版 CLI 动作 + 带超时轮询读回；
# 三端读回（D038/D040/规则 9）：服务器 + Guest 1 + Guest 2（木偶数、viewGuard 增量 0、gatePersist/gatePlatform 增量 0、真实 Saved Games 零改动）。
# 用法（须在 trio 锁内运行）：
#   .\tools\h2t.ps1 trio run --owner mrun-a --expect 45m --wait 3600 --cmd "& .\tools\milestone\live-mrun-s0s2.ps1 -Out <dir> [-Only s0,s1,s2] [-Publish]"
param(
    [string]$Out = "$env:TEMP\h2t-mrun-s0s2",
    [string[]]$Only = @('s0', 's1', 's2'),
    [switch]$Publish,
    [switch]$NoRecord
)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"
. "$PSScriptRoot\boss-common.ps1"

if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }
$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$package = Join-Path $store 'package'
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$script:videos = New-Object Collections.Generic.List[object]

function Read-Shared([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return '' }
    $until = [DateTime]::UtcNow.AddSeconds(3)
    while ($true) {
        try {
            $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return ((New-Object IO.StreamReader($stream)).ReadToEnd()).Trim() } finally { $stream.Dispose() }
        } catch {
            if ([DateTime]::UtcNow -ge $until) { return '' }
            Start-Sleep -Milliseconds 50
        }
    }
}
function ProfileFile([string]$Instance, [string]$Name) {
    return Read-Shared "$package\$Instance\profile\Hades2Together\$Name"
}
function StatusLine([string]$Instance, [string]$File, [string]$Prefix, [int]$Seconds = 5) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $line = @((ProfileFile $Instance $File) -split "`r?`n" | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0]
        if ($line) { return $line.Trim() }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $until)
    return ''
}
function ServerLine([string]$Word) { return StatusLine 'server' 'status.txt' "$Word " }
function GuestLine([int]$Seat, [string]$Prefix) { return StatusLine "guest$Seat" 'view-status.txt' $Prefix }
function Field([string]$Line, [string]$Name) { if ($Line -and $Line -cmatch "(?:\A| )$Name=(\S+)") { return $Matches[1] }; return $null }
function Num([object]$v) { if ("$v" -match '\A-?[0-9.]+\z') { return [double]"$v" }; return 0 }
function Rows($Reply) { return @($Reply.rows) + @($Reply.reply) | Where-Object { $_ } }
function Until([scriptblock]$Probe, [double]$Seconds = 30) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    return [bool](& $Probe)
}

function GuestViewInfo([int]$Seat) {
    $text = ProfileFile "guest$Seat" 'view-status.txt'
    $lines = @($text -split "`r?`n")
    function Pick([string]$Prefix) { return @($lines | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0] }
    $p = Pick 'puppets count='
    $vg = Pick 'viewGuard '
    $hl = Pick 'hubLocal '
    $hp = Pick 'hubPeers '
    $gp = Pick 'gatePersist '
    $gpl = Pick 'gatePlatform '
    return [ordered]@{
        puppets = [int](Num (Field $p 'count'))
        errors = [int](Num (Field $vg 'errors'))
        hubMode = Field $hl 'mode'
        localHub = Field $hl 'localHub'
        hubDrawn = [int](Num (Field $hp 'drawn'))
        persist = [int](Num (Field $gp 'total'))
        platform = [int](Num (Field $gpl 'total'))
    }
}
function Baseline {
    $iso = Trio @('isolation') -Soft
    $g1, $g2 = (GuestViewInfo 1), (GuestViewInfo 2)
    return @{
        vg1 = $g1.errors; vg2 = $g2.errors
        p1 = if ($iso) { [int]$iso.guest1.sinceReset.gatePersist } else { $g1.persist }
        p2 = if ($iso) { [int]$iso.guest2.sinceReset.gatePersist } else { $g2.persist }
        pl1 = if ($iso) { [int]$iso.guest1.sinceReset.gatePlatform } else { $g1.platform }
        pl2 = if ($iso) { [int]$iso.guest2.sinceReset.gatePlatform } else { $g2.platform }
    }
}
# 规则 9 三端视图校验：木偶模式检查 puppets > 0 与 persist/platform 增量 0；Hub 本地模式检查 hubMode=local、hubDrawn > 0 与 viewGuard 增量 0。
function CheckRule9([hashtable]$Base, [string]$Tag, [switch]$HubMode) {
    $g1, $g2 = (GuestViewInfo 1), (GuestViewInfo 2)
    $d1 = $g1.errors - $Base.vg1
    $d2 = $g2.errors - $Base.vg2
    if ($HubMode) {
        $ok = @((Check ($g1.hubMode -ceq 'local' -and $g2.hubMode -ceq 'local') "$Tag G1/G2 local Hub ($($g1.hubMode)/$($g1.localHub), $($g2.hubMode)/$($g2.localHub))"),
            (Check ($d1 -le 0 -and $d2 -le 0) "$Tag viewGuard +$d1/+$d2")) -notcontains $false
        return @($ok, "G1=$($g1.hubMode):$($g1.localHub):peers=$($g1.hubDrawn) G2=$($g2.hubMode):$($g2.localHub):peers=$($g2.hubDrawn) vg+$d1/+$d2")
    }
    $null = Until { (GuestViewInfo 1).puppets -gt 0 -and (GuestViewInfo 2).puppets -gt 0 } 20
    $g1, $g2 = (GuestViewInfo 1), (GuestViewInfo 2)
    $d1 = $g1.errors - $Base.vg1; $d2 = $g2.errors - $Base.vg2
    $iso = Trio @('isolation') -Soft
    $rp1 = if ($iso) { [int]$iso.guest1.sinceReset.gatePersist } else { 0 }
    $rp2 = if ($iso) { [int]$iso.guest2.sinceReset.gatePersist } else { 0 }
    $rpl1 = if ($iso) { [int]$iso.guest1.sinceReset.gatePlatform } else { 0 }
    $rpl2 = if ($iso) { [int]$iso.guest2.sinceReset.gatePlatform } else { 0 }
    $dp1 = if ($rp1 -ge $Base.p1) { $rp1 - $Base.p1 } else { $rp1 }
    $dp2 = if ($rp2 -ge $Base.p2) { $rp2 - $Base.p2 } else { $rp2 }
    $dpl1 = if ($rpl1 -ge $Base.pl1) { $rpl1 - $Base.pl1 } else { $rpl1 }
    $dpl2 = if ($rpl2 -ge $Base.pl2) { $rpl2 - $Base.pl2 } else { $rpl2 }
    $ok = @((Check ($g1.puppets -gt 0 -and $g2.puppets -gt 0) "$Tag puppets=$($g1.puppets)/$($g2.puppets)"),
        (Check ($d1 -le 0 -and $d2 -le 0) "$Tag viewGuard +$d1/+$d2"),
        (Check ($dp1 -eq 0 -and $dp2 -eq 0 -and $dpl1 -eq 0 -and $dpl2 -eq 0) "$Tag isolation persist+$dp1/+$dp2 platform+$dpl1/+$dpl2")) -notcontains $false
    return @($ok, "木偶 $($g1.puppets)/$($g2.puppets), vg+$d1/+$d2, iso=$dp1/$dp2/$dpl1/$dpl2")
}

function Wallets {
    $r = Trio @('wallet')
    $out = @{}
    foreach ($row in @($r.rows)) {
        if ($row -cmatch '\Aseat(\d+) id=(\S+) owner=\S+ digest=(\S+) walletDigest=(\S+) (.*)\z') {
            $seat = [int]$Matches[1]
            $w = @{ id = $Matches[2]; text = $Matches[5] }
            foreach ($pair in ($Matches[5] -split ',')) { if ($pair -cmatch '\A(\w+)=([0-9.]+)\z') { $w[$Matches[1]] = [double]$Matches[2] } }
            $out[$seat] = $w
        } elseif ($row -cmatch '\Ainventory (.*)\z') {
            $inv = @{}
            foreach ($pair in ($Matches[1] -split ',')) { if ($pair -cmatch '\A(\w+)=([0-9.]+)\z') { $inv[$Matches[1]] = [double]$Matches[2] } }
            $out.inventory = $inv
            $out.inventoryText = $Matches[1]
        }
    }
    return $out
}
function WalletAmt($w, [int]$Seat, [string]$Res) { if ($w[$Seat] -and $w[$Seat].ContainsKey($Res)) { return [double]$w[$Seat][$Res] }; return 0 }

function HeroRow([int]$Seat) {
    $rows = Rows (Trio @('seatctx', 'integrity'))
    if ($Seat -eq 1) { return @($rows | Where-Object { $_ -cmatch '\Astock seat1 ' })[0] }
    return @($rows | Where-Object { $_ -cmatch "\Aseat$Seat " })[0]
}
function TraitText([int]$Seat) { return Field (HeroRow $Seat) 'traits' }
function HpText([int]$Seat) { return Field (HeroRow $Seat) 'hp' }

# 推进当前任何正在播放的共享对话直到条件满足（D053：按状态轮询，不盲睡）
# 同时自动放行 cue=none 的 D093 首领入场/阶段转场屏障（不触碰 D095 cue!=none 大过场）
function Advance-Until([scriptblock]$Done, [int]$Seconds = 90) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        if (& $Done) { return $true }
        $cb = ServerLine 'cutsceneBarrier'
        if ($cb -and $cb -cmatch 'active=true id=(\d+) .* watching=([0-9,]+) .* cue=none\b') {
            $cid = $Matches[1]
            foreach ($seat in ($Matches[2] -split ',')) {
                if ($seat -cmatch '\A[1-9]\d*\z') { $null = Trio @('cutscene', 'done', $seat, $cid) -Soft }
            }
            continue
        }
        $t = Trio @('talk', 'status') -Soft
        $line = if ($t) { @($t.rows | Where-Object { $_ -cmatch '\AtalkLine ' })[0] } else { $null }
        if ($line -and $line -cmatch 'seat=(\d+) .*wait=advance') {
            $null = Trio @('talk', $Matches[1], 'advance') -Soft
            continue
        }
        $cur = if ($t) { @($t.rows | Where-Object { $_ -cmatch '\AtalkCurrent ' })[0] } else { $null }
        if ($cur -and $cur -cmatch 'seat=(\d+)') {
            $null = Trio @('talk', $Matches[1], 'advance') -Soft
        }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    return [bool](& $Done)
}

function Advance-HubMainline([int]$Initiator, [string]$Lines, [int]$Seconds = 90) {
    $seen1 = $false; $seen2 = $false; $adv = 0
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $tl = ServerLine 'hubTalk'
        $v1, $v2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
        if ((Field $v1 'shown') -ceq 'true' -and (Field $v1 'name') -ceq $Lines) { $seen1 = $true }
        if ((Field $v2 'shown') -ceq 'true' -and (Field $v2 'name') -ceq $Lines) { $seen2 = $true }
        if ($tl -cmatch "lines=$Lines " -and $tl -cmatch 'state=(done|failed)') { break }
        $null = Trio @('talk', "$Initiator", 'advance') -Soft
        $adv++
        Start-Sleep -Milliseconds 350
    } while ([DateTime]::UtcNow -lt $until)
    $null = Until { (Field (GuestLine 1 'hubMerge ') 'open') -ceq 'none' -and (Field (GuestLine 2 'hubMerge ') 'open') -ceq 'none' } 20
    return [ordered]@{ tl = (ServerLine 'hubTalk'); seen1 = $seen1; seen2 = $seen2; adv = $adv }
}

function Exit-Vote([string]$From) {
    $went = $null
    for ($try = 1; $try -le 6 -and !$went; $try++) {
        $start = Trio @('exit', '1', 'start') -Soft
        if (!$start) { Start-Sleep -Milliseconds 300; continue }
        $null = Trio @('exit', '2', 'confirm') -Soft
        $at = if ([string]$start.reply -cmatch ' at=([0-9.]+)') { $Matches[1] } else { $null }
        if ($at) { $went = Trio @('wait', 'exit=go', '--after', $at, '--timeout', '12') -Soft }
    }
    if (!$went) { throw "Exit-Vote from $From did not go in 6 tries" }
    $null = Trio @('wait', 'field', 'CurrentRun.CurrentRoom.Name', '!=', $From, '--timeout', '60')
    $map = (Read-State @('map')).map
    $null = Trio @('wait', "guests=$map", '--timeout', '60')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30') -Soft
    return $map
}

function Unlock-PostBossRoom {
    if (Trio @('wait', 'door=unlocked', '--timeout', '4') -Soft) { return }
    # PostBoss 房原版 HealthFountain 带 BlockExitUntilUsed=true（ObstacleData.lua:1331），饮泉清除 RoomRequiredObjects 解锁出口
    $useRows = Rows (Trio @('use', 'list', '1') -Soft)
    $fountain = @($useRows | Where-Object { $_ -cmatch 'handler=UseHealthFountain\b' })[0]
    if ($fountain) {
        $fid = Field $fountain 'id'
        if ($fid) {
            $null = Trio @('use', '1', "$fid") -Soft
            if (Trio @('wait', 'door=unlocked', '--timeout', '12') -Soft) { return }
        }
    }
    # F_PostBoss01 若刷出 NPC_Chronos_01（Story_Chronos_01）挡门，双席对话（D073）
    $npcList = (Rows (Trio @('npc', 'list') -Soft)) -join ' '
    if ($npcList -cmatch 'NPC_Chronos_01') {
        $null = Trio @('teleport', '1', 'near', 'NPC_Chronos_01', '150') -Soft
        $null = Trio @('teleport', '2', 'near', 'NPC_Chronos_01', '150') -Soft
        foreach ($s in @(1, 2)) {
            $null = Trio @('use', "$s", 'NPC_Chronos_01') -Soft
            $null = Advance-Until {
                $tl = Trio @('wait', 'talklocal', "$s", 'done', '--timeout', '1') -Soft
                $ts = Trio @('talk', 'status') -Soft
                $tIdle = $ts -and ("$($ts.rows -join ' ')" -cmatch 'phase=idle') -and ("$($ts.rows -join ' ')" -cnotmatch "talkLocal id=\d+ seat=$s state=open")
                if ($tl -or $tIdle) { $true } else { $null = Trio @('talk', "$s", 'advance') -Soft; $false }
            } 45
        }
    }
    $null = Trio @('wait', 'door=unlocked', '--timeout', '30') -Soft
}

function Claim-RoomRewards {
    $taken = @()
    $null = Trio @('wait', 'reward', '--timeout', '40') -Soft
    for ($i = 0; $i -lt 8; $i++) {
        $rows = Rows (Trio @('reward', 'list', '1'))
        $row = @($rows | Where-Object { $_ -cmatch '\Areward id=\d+ ' -and (($_ -cmatch ' share=seat1 ' -and $_ -cmatch ' state=available') -or ($_ -cmatch ' useable=true' -and $_ -cmatch ' required=true')) })[0]
        if (!$row) { break }
        $id = if ($row -cmatch '\Areward id=(\d+) ') { $Matches[1] }
        $type = if ($row -cmatch ' type=(\w+)') { $Matches[1] }
        $name = if ($row -cmatch ' name=(\w+)') { $Matches[1] }
        if ($type -ceq 'boon' -and $name) { $null = Trio @('met', $name) -Soft }
        $took = $null
        for ($try = 1; $try -le 8 -and !$took; $try++) {
            $took = Trio @('reward', 'take', '1', "$id") -Soft
            if (!$took) { Start-Sleep -Milliseconds 500 }
        }
        if (!$took) { throw "reward take 1 $id refused" }
        if ($type -ceq 'boon') {
            $null = Trio @('wait', 'menu', '1', '--timeout', '12')
            $offered = @((Rows (Trio @('reward', 'list', '1'))) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })
            $null = Trio @('reward', 'choose', '1', $offered[0])
            $taken += $offered[0]
        } else {
            $taken += $name
            $null = Until {
                $r2 = Rows (Trio @('reward', 'list', '1'))
                @($r2 | Where-Object { $_ -cmatch "\Areward id=$id " -and (($_ -cmatch ' share=seat1 ' -and $_ -cmatch ' state=available') -or ($_ -cmatch ' useable=true' -and $_ -cmatch ' required=true')) }).Count -eq 0
            } 10
        }
    }
    $null = Trio @('wait', 'door=unlocked', '--timeout', '30') -Soft
    return ($taken -join '+')
}

function Start-BossFight([string]$Boss) {
    $null = Advance-Until {
        $u = Main-Unit (Trio @('boss', 'status', '--unit', $Boss) -Soft) $Boss
        $t = Trio @('talk', 'status') -Soft
        $phase = if ($t) { @($t.rows | Where-Object { $_ -cmatch '\Atalk phase=' })[0] } else { '' }
        $u -and $u.stage -cmatch '\A\d+\z' -and [int]$u.stage -ge 1 -and $phase -cmatch 'phase=idle'
    } 90
}

function Push-LastStageWithTalk($g) {
    for ($i = 0; $i -lt 20; $i++) {
        $rb = Trio @('boss', 'status', '--unit', $g.boss)
        $u = Main-Unit $rb $g.boss
        $end = [string]$u.end
        $last = $end -ceq 'health:0' -and !($u.phases -cmatch '\A\d+\z' -and [int]$u.phase -lt [int]$u.phases)
        if ($last -and $u.invulnerable -ceq 'none') { Note "last stage reached: $(Unit-Text $u)"; return $u }
        if ($u.invulnerable -cmatch 'PlayTextLines') {
            $null = Advance-Until {
                $s = Main-Unit (Trio @('boss', 'status', '--unit', $g.boss) -Soft) $g.boss
                $s -and $s.invulnerable -cnotmatch 'PlayTextLines'
            } 60
            continue
        }
        if ($last) {
            $null = Advance-Until {
                $s = Main-Unit (Trio @('boss', 'status', '--unit', $g.boss) -Soft) $g.boss
                $s -and $s.invulnerable -ceq 'none'
            } 40
            continue
        }
        if ($end -cmatch '\Aspawned:' -and $u.reachedEnd -cne 'true') {
            $null = Trio @('boss', 'spawns', '--unit', $g.boss, '--timeout', '40')
            $null = Trio @('wait', 'boss', 'stage', '>', "$($u.stage)", '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        $stage = [int]$u.stage
        if ($end -cmatch '\Arequirements:') {
            $all = Trio @('boss', 'status', '--unit', 'all')
            foreach ($other in @($all.server.units | Where-Object { $_.name -cne $g.boss -and $_.dead -cne 'true' })) { $null = Trio @('boss', 'kill', '--unit', $other.id) -Soft }
            $null = Trio @('wait', 'boss', 'stage', '>', "$stage", '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        if ($u.invulnerable -cne 'none' -or $u.reachedEnd -ceq 'true') {
            $null = Advance-Until {
                $s = Main-Unit (Trio @('boss', 'status', '--unit', $g.boss) -Soft) $g.boss
                $s -and ($s.invulnerable -ceq 'none' -or ($s.stage -cmatch '\A\d+\z' -and [int]$s.stage -gt $stage -and $s.invulnerable -cnotmatch 'PlayTextLines'))
            } 40
            continue
        }
        if ($end -cmatch '\Ahealth:') {
            $phaseArgs = @('boss', 'phase', "$($stage + 1)", '--timeout', '30')
            if ($g.line -and $stage -eq 1) { $phaseArgs += @('--unit', $g.line) } else { $phaseArgs += @('--unit', $g.boss) }
            $null = Trio $phaseArgs
        } elseif ($end -cmatch '\Aspawned:') {
            $null = Trio @('boss', 'spawns', '--unit', $g.boss, '--timeout', '40')
        } else {
            $null = Trio @('wait', 'boss', 'stage', '>', "$stage", '--unit', $g.boss, '--timeout', '30') -Soft
        }
    }
    throw "Push-LastStageWithTalk: $($g.boss) not at its last stage after 20 steps"
}

function Run-BossDropBoth([string]$DropName, [string]$Resource) {
    $w0 = Wallets
    $r1_0, $r2_0 = (WalletAmt $w0 1 $Resource), (WalletAmt $w0 2 $Resource)
    $list = Trio @('reward', 'list', '1')
    $rows = Rows $list
    $id = if (($rows -join '; ') -cmatch "reward id=(\d+)[^;]*$DropName") { $Matches[1] } elseif (($rows -join '; ') -cmatch 'reward id=(\d+)') { $Matches[1] } else { $null }
    if (!$id) { throw "no $DropName on floor: $($rows -join '; ')" }
    $null = Trio @('reward', 'take', '1', "$id")
    $null = Until { (WalletAmt (Wallets) 1 $Resource) -gt $r1_0 } 15
    # 席 2 领取同一份掉落（p5use D058-3 份额）
    $list2 = Trio @('reward', 'list', '2') -Soft
    $rows2 = if ($list2) { Rows $list2 } else { @() }
    $id2 = if (($rows2 -join '; ') -cmatch "reward id=(\d+)[^;]*$DropName") { $Matches[1] } else { $id }
    $null = Trio @('reward', 'take', '2', "$id2") -Soft
    $null = Until { (WalletAmt (Wallets) 2 $Resource) -gt $r2_0 } 15
    $w1 = Wallets
    return [ordered]@{
        r1_0 = $r1_0; r1_1 = (WalletAmt $w1 1 $Resource)
        r2_0 = $r2_0; r2_1 = (WalletAmt $w1 2 $Resource)
        ok = ((WalletAmt $w1 1 $Resource) -eq ($r1_0 + 1)) -and ((WalletAmt $w1 2 $Resource) -eq ($r2_0 + 1))
    }
}

$script:sectionStartIdx = 0
$zhSection = @{
    s0 = @{ title = 'M0 S0 新档开场（0.1-0.5 与 0.5b 赫卡忒首夜抽样）'; desc = '覆盖 S0 全部 6 条边：新档冷启动 F_Opening01、原版门投票进 F_Combat01、CLI 清场、阿波罗首次拾取共享对白与每席祝福、双席倒地回营锁釜、首夜击杀赫卡忒回营触发 HecateFirstMeeting_B。每条边严格正交（D035/D053），三端读回（D038/D040）。' }
    s1 = @{ title = 'M0 S1 十字路口（1.1-1.4：赫卡忒对白、本地换房、冥界出发、二夜解釜）'; desc = '覆盖 S1 全部 4 条边：首次回营赫卡忒对白 HecateFirstMeeting、Hub_Main 到 Hub_PreRun 本地自由换图与汇合同步点（确认 1.1 不阻塞出口）、冥界门 420947 集合出发进第二夜 FCastTutorialFight、二夜回营釜 558175 解锁。' }
    s2 = @{ title = 'M0 S2 冥界一夜（2.1-2.16：四区战斗、奖励笼、发条目标、四守卫、首胜回营与出口锁）'; desc = '覆盖 S2 全部 16 条边：F/G/H/I 战斗房模板、F 小首领、H 奖励笼与路线强制房（H_Bridge01/H_PreBoss01）、I 发条目标递减与归零进 I_PreBoss01、赫卡忒/斯库拉/刻耳柏洛斯/克洛诺斯四守卫阶段击杀结算与双席掉落、I_PostBoss01 床→镜→扎格列欧斯回营、首胜后出口锁与赫卡忒解封、倒地换房 1 HP 复活。' }
}

function Run-Section([string]$Sec, [scriptblock]$Body) {
    if ($Only -notcontains $Sec -and $Only -notcontains 'all') { return }
    Note "`n==================== SECTION $Sec ===================="
    $script:sectionStartIdx = $script:rows.Count
    $failBefore = $script:failures.Count
    $recStarted = $false
    if (!$NoRecord) {
        $r = Trio @('record', 'start', "mrun-$Sec") -Soft
        if ($r) { $recStarted = $true }
    }
    try {
        & $Body
    } catch {
        Note "**ERROR** [$Sec]: $($_.Exception.Message)`n$($_.ScriptStackTrace)"
        $script:failures += "$Sec error: $($_.Exception.Message)"
        Row "$Sec-error" '异常中断' $Sec "$($_.Exception.Message)" $false
    } finally {
        Save-Rows
        $secRows = @()
        for ($i = $script:sectionStartIdx; $i -lt $script:rows.Count; $i++) { $secRows += $script:rows[$i] }
        $rbPath = Join-Path $Out "readbacks-$Sec.json"
        [IO.File]::WriteAllText($rbPath, $(if ($secRows.Count) { ConvertTo-Json -InputObject @($secRows) -Depth 5 } else { '[]' }), $utf8)
        $vidFile = $null
        if ($recStarted) {
            $stop = Trio @('record', 'stop') -Soft
            if ($stop -and $stop.file) { $vidFile = $stop.file }
        }
        $secOk = ($script:failures.Count -eq $failBefore) -and (@($secRows | Where-Object { !$_.ok }).Count -eq 0)
        $script:videos.Add([ordered]@{ section = $Sec; key = "mrun/$Sec"; ok = $secOk; file = $vidFile; rows = $secRows.Count })
        [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $script:videos.ToArray() -Depth 5), $utf8)
        if ($Publish -and $vidFile -and (Test-Path -LiteralPath $vidFile)) {
            $sha = (& git -C $Repo rev-parse --short HEAD)
            $bad = @($secRows | Where-Object { !$_.ok }).Count
            $status = if ($bad -or !$secOk) { "失败 $bad/$($secRows.Count) 条" } else { "通过 $($secRows.Count) 条" }
            $meta = $zhSection[$Sec]
            $env:PYTHONIOENCODING = 'utf-8'
            & python $PublishPy --video $vidFile --title "$($meta.title)（$status）" --desc "$($meta.desc) 脚本：tools/milestone/live-mrun-s0s2.ps1。" --task mrun --key "mrun/$Sec" --readbacks $rbPath --commit $sha 2>&1 | ForEach-Object { Note "publish $Sec`: $_" }
        }
    }
}

# 真实 Saved Games 前快照（D040）
& python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null

try {
    # =========================================================================
    # SECTION S0 (0.1 - 0.5 + 0.5b)
    # =========================================================================
    Run-Section 's0' {
        # ---- 0.1 新档开场 F_Opening01 ----
        Note "`n## 0.1 F_Opening01 cold boot"
        $null = Trio @('godkeep', 'off') -Soft
        $r = Trio @('reset', 'new', 'F_Opening01')
        $null = Trio @('wait', 'map=F_Opening01', '--timeout', '30')
        $null = Trio @('wait', 'guests=F_Opening01', '--timeout', '60')
        $null = Trio @('wait', 'barrier=running', '--timeout', '30') -Soft
        $b = Baseline
        $v = Read-State @('map', 'CurrentRun.CurrentRoom.Encounter.Name', 'GameState.RunHistory', 'GameState.CompletedRunsCache', 'GameState.IllegalConversationModification')
        $g = Guests
        $r9 = CheckRule9 $b '0.1'
        $ok = @((Check ($v.map -ceq 'F_Opening01') "0.1 map=$($v.map)"),
            (Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq 'OpeningEmpty') "0.1 encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name'])"),
            (Check ($v['GameState.RunHistory'] -ceq '{}' -and $v['GameState.CompletedRunsCache'] -ceq '0') '0.1 RunHistory={}, CompletedRunsCache=0'),
            (Check ($v['GameState.IllegalConversationModification'] -ceq 'nil') '0.1 GameStart saving allowed'),
            (Check ($g.guest1 -cmatch 'room=F_Opening01/F_Opening01' -and $g.guest2 -cmatch 'room=F_Opening01/F_Opening01') '0.1 both guests on F_Opening01'),
            $r9[0]) -notcontains $false
        Row '0.1' 'GameState=nil（冷启动）' 'trio reset new F_Opening01（原版 StartNewGame）' "map=$($v.map) enc=$($v['CurrentRun.CurrentRoom.Encounter.Name']) RunHistory=$($v['GameState.RunHistory']) Completed=$($v['GameState.CompletedRunsCache']); $($r9[1])" $ok

        # ---- 0.2 F_Opening01 -> F_Combat01 ----
        Note "`n## 0.2 F_Opening01 -> F_Combat01"
        $null = Trio @('wait', 'cleared', '--timeout', '30')
        $null = Trio @('wait', 'door=unlocked', '--timeout', '60')
        $b = Baseline
        $nextMap = Exit-Vote 'F_Opening01'
        $v = Read-State @('map', 'CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.CurrentRoom.ForceLootName', 'CurrentRun.RoomHistory[1].Name')
        $r9 = CheckRule9 $b '0.2'
        $ok = @((Check ($nextMap -ceq 'F_Combat01') "0.2 map=$nextMap"),
            (Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq 'FIntroFight') "0.2 encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name'])"),
            (Check ($v['CurrentRun.CurrentRoom.ForceLootName'] -ceq 'ApolloUpgrade') "0.2 ForceLootName=$($v['CurrentRun.CurrentRoom.ForceLootName'])"),
            (Check ($v['CurrentRun.RoomHistory[1].Name'] -ceq 'F_Opening01') "0.2 history[1]=$($v['CurrentRun.RoomHistory[1].Name'])"),
            $r9[0]) -notcontains $false
        Row '0.2' '0.1 后态（OpeningEmpty 完成，出口解锁）' 'trio exit 1 start; trio exit 2 confirm（D039 投票走原版门）' "map=$nextMap enc=$($v['CurrentRun.CurrentRoom.Encounter.Name']) loot=$($v['CurrentRun.CurrentRoom.ForceLootName']) h1=$($v['CurrentRun.RoomHistory[1].Name']); $($r9[1])" $ok
        $null = Trio @('checkpoint', 'save', 'mrunFCombat01')

        # ---- 0.3 F_Combat01 env clear ----
        Note "`n## 0.3 F_Combat01 env clear"
        $null = Trio @('reset', 'mrunFCombat01')
        $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        $b = Baseline
        $null = Trio @('env', 'clear')
        $null = Trio @('wait', 'cleared', '--timeout', '60')
        $rew = Trio @('wait', 'reward', '--timeout', '30')
        $list = Trio @('reward', 'list', '1')
        $rowsText = (Rows $list) -join '; '
        $v = Read-State @('CurrentRun.CurrentRoom.Encounter.Completed', 'GameState.EncountersCompletedCache.FIntroFight')
        $r9 = CheckRule9 $b '0.3'
        $ok = @((Check ($v['CurrentRun.CurrentRoom.Encounter.Completed'] -ceq 'true' -and $v['GameState.EncountersCompletedCache.FIntroFight'] -ceq '1') "0.3 FIntroFight completed"),
            (Check ($rowsText -cmatch 'ApolloUpgrade') "0.3 ApolloUpgrade spawned ($rowsText)"),
            $r9[0]) -notcontains $false
        Row '0.3' '检查点 mrunFCombat01，god all lock' 'trio env clear（原版逐波 Kill）' "completed=$($v['CurrentRun.CurrentRoom.Encounter.Completed']) FIntroFight=$($v['GameState.EncountersCompletedCache.FIntroFight']) reward=$($rew.value); $($r9[1])" $ok

        # ---- 0.4 ApolloFirstPickUp + 每席祝福 ----
        Note "`n## 0.4 ApolloFirstPickUp + per-seat boon"
        $b = Baseline
        $apId = $rew.value
        $null = Trio @('reward', 'take', '1', "$apId")
        # 首次拾取触发 ApolloFirstPickUp（主线共享对白），推进直到席 1 祝福菜单就绪
        $script:seenTalk1 = $false; $script:seenTalk2 = $false
        $menuReady = Advance-Until {
            $tv1, $tv2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
            if ((Field $tv1 'shown') -ceq 'true' -and (Field $tv1 'name') -ceq 'ApolloFirstPickUp') { $script:seenTalk1 = $true }
            if ((Field $tv2 'shown') -ceq 'true' -and (Field $tv2 'name') -ceq 'ApolloFirstPickUp') { $script:seenTalk2 = $true }
            $m = Trio @('wait', 'menu', '1', '--timeout', '1') -Soft
            [bool]$m
        } 60
        $opt1 = @((Rows (Trio @('reward', 'list', '1'))) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })[0]
        if ($opt1) { $null = Trio @('reward', 'choose', '1', $opt1) }
        # 席 2 领取其份额并选祝福
        $list2 = Rows (Trio @('reward', 'list', '2'))
        $row2 = @($list2 | Where-Object { $_ -cmatch '\Areward id=\d+ ' -and ($_ -cmatch ' share=seat2 ' -or $_ -cmatch 'ApolloUpgrade') })[0]
        $apId2 = if ($row2 -cmatch '\Areward id=(\d+) ') { $Matches[1] } else { $apId }
        $null = Trio @('reward', 'take', '2', "$apId2") -Soft
        $menu2 = Advance-Until { [bool](Trio @('wait', 'menu', '2', '--timeout', '1') -Soft) } 30
        $opt2 = @((Rows (Trio @('reward', 'list', '2'))) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })[0]
        if ($opt2) { $null = Trio @('reward', 'choose', '2', $opt2) }
        $v = Read-State @('GameState.TextLinesRecord.ApolloFirstPickUp', 'GameState.UseRecord.ApolloUpgrade')
        $t1 = TraitText 1; $t2 = TraitText 2
        $r9 = CheckRule9 $b '0.4'
        $ok = @((Check ($v['GameState.TextLinesRecord.ApolloFirstPickUp'] -ceq 'true') "0.4 ApolloFirstPickUp=$($v['GameState.TextLinesRecord.ApolloFirstPickUp'])"),
            (Check ([int](Num $v['GameState.UseRecord.ApolloUpgrade']) -ge 1) "0.4 UseRecord.ApolloUpgrade=$($v['GameState.UseRecord.ApolloUpgrade'])"),
            (Check ($t1 -cmatch 'Apollo' -and $t2 -cmatch 'Apollo') "0.4 both seats hold Apollo boon (1:$t1, 2:$t2)"),
            (Check ($script:seenTalk1 -and $script:seenTalk2) "0.4 both guests displayed ApolloFirstPickUp ($($script:seenTalk1)/$($script:seenTalk2))"),
            $r9[0]) -notcontains $false
        Row '0.4' '0.3 后态（未写 ApolloFirstPickUp）' 'reward take 1 → 推进 ApolloFirstPickUp → 两席各选祝福' "ApolloFirstPickUp=$($v['GameState.TextLinesRecord.ApolloFirstPickUp']) UseRecord=$($v['GameState.UseRecord.ApolloUpgrade']) seen=$($script:seenTalk1)/$($script:seenTalk2) 席1=$opt1 席2=$opt2; $($r9[1])" $ok

        # ---- 0.5 双席倒地回营 Hub_Main（CompletedRunsCache=0，釜锁着） ----
        Note "`n## 0.5 wipe -> Hub_Main (first hub, cauldron locked)"
        $null = Trio @('reset', 'new', 'F_Combat01', '--preset', 'P1-pre')
        $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '60')
        $null = Trio @('god', 'all', 'lock'); $null = Trio @('env', 'clear'); $null = Claim-RoomRewards; $null = Trio @('god', 'all', 'off')
        $null = Trio @('hp', '1', '1')
        $null = Until { if ((ServerLine 'down') -cmatch '1:down') { $true } else { $null = Trio @('hurt', '1', '5') -Soft; (ServerLine 'down') -cmatch '1:down' } } 15
        $null = Trio @('hp', '2', '1')
        $b = Baseline
        $null = Trio @('hurt', '2', '5')
        $null = Until { (ServerLine 'hubLocal') -cmatch 'mode=local' -and (ServerLine 'hubLocal') -cmatch 'map=Hub_Main' } 60
        $null = Until { (GuestViewInfo 1).hubMode -ceq 'local' -and (GuestViewInfo 2).hubMode -ceq 'local' -and (GuestViewInfo 1).localHub -ceq 'Hub_Main' -and (GuestViewInfo 2).localHub -ceq 'Hub_Main' } 60
        $v = Read-State @('map', 'GameState.CompletedRunsCache')
        $cauldron = Trio @('hub', 'use', '1', '558175') -Soft
        $r9 = CheckRule9 $b '0.5' -HubMode
        $ok = @((Check ($v.map -ceq 'Hub_Main') "0.5 map=$($v.map)"),
            (Check ($v['GameState.CompletedRunsCache'] -ceq '0') "0.5 CompletedRunsCache=$($v['GameState.CompletedRunsCache'])"),
            (Check ($cauldron -and "$($cauldron.reply)" -cmatch 'UseLockedSystemObjectPresentation') "0.5 cauldron 558175 locked ($($cauldron.reply))"),
            $r9[0]) -notcontains $false
        Row '0.5' 'F_Combat01（P1-pre，已清场，席1 倒地，席2 1 HP）' 'trio hurt 2 5（全员倒地触发 KillHero 回营）' "map=$($v.map) Completed=$($v['GameState.CompletedRunsCache']) cauldron=$($cauldron.reply); $($r9[1])" $ok

        # ---- 0.5b 首夜击杀赫卡忒后回营 -> HecateFirstMeeting_B ----
        Note "`n## 0.5b first night Hecate kill -> Hub_Main -> HecateFirstMeeting_B"
        $null = Trio @('reset', 'new', 'F_Boss01', '--preset', 'P0', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
        $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        Start-BossFight 'Hecate'
        $null = Push-LastStageWithTalk @{ boss = 'Hecate'; line = '' }
        $b = Baseline
        $null = Trio @('boss', 'kill', '--unit', 'Hecate', '--timeout', '20')
        $null = Advance-Until { [bool](Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'Hecate', '--timeout', '2') -Soft) } 90
        $killRec = (Read-State @('CurrentRun.EnemyKills.Hecate'))['CurrentRun.EnemyKills.Hecate']
        # 回营：双席倒地进 Hub_Main（不触发 Flashback01 因为 CompletedRunsCache=0）
        $null = Trio @('god', 'all', 'off')
        $null = Trio @('hp', '1', '1')
        $null = Until { if ((ServerLine 'down') -cmatch '1:down') { $true } else { $null = Trio @('hurt', '1', '5') -Soft; (ServerLine 'down') -cmatch '1:down' } } 15
        $null = Trio @('hp', '2', '1'); $null = Trio @('hurt', '2', '5')
        $null = Until { (ServerLine 'hubLocal') -cmatch 'mode=local' -and (ServerLine 'hubLocal') -cmatch 'map=Hub_Main' } 60
        $null = Until { (GuestViewInfo 1).hubMode -ceq 'local' -and (GuestViewInfo 2).hubMode -ceq 'local' -and (GuestViewInfo 1).localHub -ceq 'Hub_Main' -and (GuestViewInfo 2).localHub -ceq 'Hub_Main' } 60
        $null = Until { [bool](Trio @('hub', 'near', '1', 'NPC_Hecate_01') -Soft) } 30
        $null = Trio @('hub', 'near', '2', 'NPC_Hecate_01') -Soft
        $tk = Trio @('hub', 'talk', '1', 'NPC_Hecate_01', 'HecateFirstMeeting_B') -Soft
        $adv = Advance-HubMainline 1 'HecateFirstMeeting_B'
        $rec = (Read-State @('GameState.TextLinesRecord.HecateFirstMeeting_B'))['GameState.TextLinesRecord.HecateFirstMeeting_B']
        $r9 = CheckRule9 $b '0.5b' -HubMode
        $ok = @((Check ($killRec -ceq '1') "0.5b CurrentRun.EnemyKills.Hecate=$killRec"),
            (Check ($rec -ceq 'true') "0.5b HecateFirstMeeting_B=$rec (tl=$($adv.tl))"),
            $r9[0]) -notcontains $false
        Row '0.5b' 'F_Boss01（P0 首夜，赫卡忒推至末阶段）' 'boss kill → 双席回营 → HecateFirstMeeting_B' "EnemyKills.Hecate=$killRec HecateFirstMeeting_B=$rec tl=$($adv.tl); $($r9[1])" $ok
    }

    # =========================================================================
    # SECTION S1 (1.1 - 1.4)
    # =========================================================================
    Run-Section 's1' {
        # ---- 1.1 首次 Hub 赫卡忒对白 HecateFirstMeeting ----
        Note "`n## 1.1 Hub_Main HecateFirstMeeting"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        $null = Until { [bool](Trio @('hub', 'near', '1', 'NPC_Hecate_01') -Soft) -and [bool](Trio @('hub', 'near', '2', 'NPC_Hecate_01') -Soft) } 30
        $b = Baseline
        $tk = Trio @('hub', 'talk', '1', 'NPC_Hecate_01', 'HecateFirstMeeting')
        $adv = Advance-HubMainline 1 'HecateFirstMeeting'
        $srv = (Read-State @('GameState.TextLinesRecord.HecateFirstMeeting'))['GameState.TextLinesRecord.HecateFirstMeeting']
        $g1r = (Trio @('hub', 'get', '1', 'TextLinesRecord.HecateFirstMeeting')).reply
        $g2r = (Trio @('hub', 'get', '2', 'TextLinesRecord.HecateFirstMeeting')).reply
        $r9 = CheckRule9 $b '1.1' -HubMode
        $ok = @((Check ($srv -ceq 'true') "1.1 server HecateFirstMeeting=$srv"),
            (Check ("$g1r" -cmatch 'value=true' -and "$g2r" -cmatch 'value=true') "1.1 guests record ($g1r; $g2r)"),
            (Check ($adv.seen1 -and $adv.seen2) "1.1 both guests saw HecateFirstMeeting ($($adv.seen1)/$($adv.seen2))"),
            $r9[0]) -notcontains $false
        Row '1.1' 'Hub_Main（P1-pre，CompletedRunsCache=0，两席在赫卡忒旁）' 'trio hub talk 1 NPC_Hecate_01 HecateFirstMeeting + 推进' "server=$srv G1=$g1r G2=$g2r seen=$($adv.seen1)/$($adv.seen2); $($r9[1])" $ok

        # ---- 1.2 Hub_Main -> Hub_PreRun（不播 HecateFirstMeeting，确认 §8 不阻塞出口） ----
        Note "`n## 1.2 Hub_Main -> Hub_PreRun (before HecateFirstMeeting, §8 confirm)"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        # --night F_Combat05 会顺带走过一次 F_Opening01 并完成 FCastTutorialFight；恢复 P1-pre 严格前态以便 1.3 验证第二夜 FCastTutorialFight
        $null = Trio @('state', 'set', 'GameState.RoomCountCache.F_Opening01=1', 'CurrentRun.EncountersCompletedCache.FCastTutorialFight=nil', 'GameState.EncountersCompletedCache.FCastTutorialFight=nil')
        $b = Baseline
        $sw1 = Trio @('hub', 'switch', '1', 'Hub_PreRun')
        $sw2 = Trio @('hub', 'switch', '2', 'Hub_PreRun')
        $null = Until { (GuestViewInfo 1).localHub -ceq 'Hub_PreRun' -and (GuestViewInfo 2).localHub -ceq 'Hub_PreRun' } 30
        $null = Until { (ServerLine 'hubPositions') -cmatch '1:Hub_PreRun:' -and (ServerLine 'hubPositions') -cmatch '2:Hub_PreRun:' } 20
        $pos = ServerLine 'hubPositions'
        $r9 = CheckRule9 $b '1.2' -HubMode
        $ok = @((Check ((GuestViewInfo 1).localHub -ceq 'Hub_PreRun' -and (GuestViewInfo 2).localHub -ceq 'Hub_PreRun') "1.2 both in Hub_PreRun"),
            (Check ($pos -cmatch '1:Hub_PreRun:' -and $pos -cmatch '2:Hub_PreRun:') "1.2 server $pos"),
            $r9[0]) -notcontains $false
        Row '1.2' 'Hub_Main（P1-pre，未说 HecateFirstMeeting，验证 §8 不锁门）' 'trio hub switch 1/2 Hub_PreRun（D068 本地自由换图）' "$pos; $($r9[1])" $ok

        # ---- 1.3 Hub_PreRun -> F_Opening01（420947 冥界门出发，第二夜 FCastTutorialFight） ----
        Note "`n## 1.3 Hub_PreRun -> F_Opening01 (Underworld door 420947)"
        $b = Baseline
        $null = Trio @('hub', 'use', '1', '420947')
        $null = Trio @('hub', 'use', '2', '420947')
        $null = Until { (ServerLine 'hubDepart') -cmatch 'state=(done|failed|cancelled)' } 60
        $dl = ServerLine 'hubDepart'
        $room = Field $dl 'room'
        $null = Trio @('wait', "guests=$room", '--timeout', '60')
        $v = Read-State @('map', 'CurrentRun.CurrentRoom.Encounter.Name', 'GameState.CompletedRunsCache', 'GameState.RunHistory')
        $r9 = CheckRule9 $b '1.3'
        $ok = @((Check ($dl -cmatch 'state=done') "1.3 hubDepart $dl"),
            (Check ($v.map -cmatch '\AF_Opening') "1.3 map=$($v.map)"),
            (Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq 'FCastTutorialFight') "1.3 encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name'])"),
            (Check ($v['GameState.CompletedRunsCache'] -ceq '1') "1.3 CompletedRunsCache=$($v['GameState.CompletedRunsCache'])"),
            $r9[0]) -notcontains $false
        Row '1.3' '1.2 后态（P1-pre 在 Hub_PreRun）' 'trio hub use 1/2 420947（冥界出发门同步点）' "depart=$dl map=$($v.map) enc=$($v['CurrentRun.CurrentRoom.Encounter.Name']) Completed=$($v['GameState.CompletedRunsCache']); $($r9[1])" $ok

        # ---- 1.4 Hub_Main 釜 558175 解锁（P1, CompletedRunsCache=1） ----
        Note "`n## 1.4 Hub_Main cauldron unlocked (P1)"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1', '--night', 'F_Combat05')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        $b = Baseline
        $v = Read-State @('map', 'GameState.CompletedRunsCache')
        $cauldron = Trio @('hub', 'use', '1', '558175') -Soft
        $r9 = CheckRule9 $b '1.4' -HubMode
        $ok = @((Check ($v['GameState.CompletedRunsCache'] -ceq '1') "1.4 CompletedRunsCache=$($v['GameState.CompletedRunsCache'])"),
            (Check ($cauldron -and "$($cauldron.reply)" -cmatch 'fn=UseGhostAdmin\b') "1.4 cauldron unlocked ($($cauldron.reply))"),
            $r9[0]) -notcontains $false
        Row '1.4' 'Hub_Main（P1，RunHistory=1）' 'trio hub use 1 558175（读回釜 558175 可用状态）' "Completed=$($v['GameState.CompletedRunsCache']) cauldron=$($cauldron.reply); $($r9[1])" $ok
    }

    # =========================================================================
    # SECTION S2 (2.1 - 2.16)
    # =========================================================================
    Run-Section 's2' {
        $null = Trio @('godkeep', 'on')
        $null = Trio @('god', 'all', 'lock')

        # ---- 2.1 冥界四区战斗房模板抽样（F/G/H/I 各一房） ----
        foreach ($room in @('F_Combat05', 'G_Combat03', 'H_Combat04', 'I_Combat01')) {
            Note "`n## 2.1-$room combat template"
            $null = Trio @('reset', 'new', $room, '--preset', 'P2')
            $null = Trio @('wait', "guests=$room", '--timeout', '60')
            $b = Baseline
            if ($room -cnotmatch '\A[HI]_') {
                $null = Trio @('state', 'set', 'CurrentRun.CurrentRoom.ChosenRewardType=Boon', 'CurrentRun.CurrentRoom.ForceLootName=ApolloUpgrade')
                $null = Trio @('met', 'ApolloUpgrade')
            }
            $null = Trio @('env', 'clear')
            $pick = Claim-RoomRewards
            $next = Exit-Vote $room
            $v = Read-State @('map', 'CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.EnteredBiomes')
            $r9 = CheckRule9 $b "2.1-$room"
            $ok = @((Check ($next -cne $room) "2.1-$room exited to $next"),
                (Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -cne 'nil') "2.1-$room next encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name'])"),
                $r9[0]) -notcontains $false
            Row "2.1-$room" "reset new $room --preset P2，env clear，领取 $pick" 'trio exit 1 start; trio exit 2 confirm' "next=$next enc=$($v['CurrentRun.CurrentRoom.Encounter.Name']) biomes=$($v['CurrentRun.EnteredBiomes']); $($r9[1])" $ok
        }

        # ---- 2.2 F_MiniBoss01 ----
        Note "`n## 2.2 F_MiniBoss01"
        $null = Trio @('reset', 'new', 'F_MiniBoss01', '--preset', 'P2')
        $null = Trio @('wait', 'guests=F_MiniBoss01', '--timeout', '60')
        $b = Baseline
        $null = Trio @('env', 'clear')
        $null = Trio @('wait', 'cleared', '--timeout', '60')
        $rew = Trio @('wait', 'reward', '--timeout', '30') -Soft
        $v = Read-State @('CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.CurrentRoom.Encounter.Completed')
        $r9 = CheckRule9 $b '2.2'
        $ok = @((Check ($v['CurrentRun.CurrentRoom.Encounter.Completed'] -ceq 'true') "2.2 encounter completed"),
            (Check ([bool]$rew) "2.2 reward spawned"),
            $r9[0]) -notcontains $false
        Row '2.2' 'reset new F_MiniBoss01 --preset P2，god all lock' 'trio env clear' "enc=$($v['CurrentRun.CurrentRoom.Encounter.Name']) completed=$($v['CurrentRun.CurrentRoom.Encounter.Completed']) reward=$($rew.value); $($r9[1])" $ok

        # ---- 2.3 H_Combat04 奖励笼（先开笼确认出口锁，全领后解锁） ----
        Note "`n## 2.3 H_Combat04 FieldsRewardCage"
        $null = Trio @('reset', 'new', 'H_Combat04', '--preset', 'P2')
        $null = Trio @('wait', 'guests=H_Combat04', '--timeout', '60')
        $b = Baseline
        $useList = Rows (Trio @('use', 'list', '2'))
        $cageRow = @($useList | Where-Object { $_ -cmatch 'handler=StartFieldsEncounter' })[0]
        $cageId = Field $cageRow 'id'
        $null = Trio @('use', '2', "$cageId")
        $null = Until { [int](Num (Field (ProfileFile 'server' 'dual-fingerprint.txt') 'enemies')) -gt 0 } 20
        $lockedBefore = (Read-State @('CurrentRun.CurrentRoom.ExitsUnlocked'))['CurrentRun.CurrentRoom.ExitsUnlocked']
        $clear = Trio @('env', 'clear')
        $pick = Claim-RoomRewards
        $unlockedAfter = (Read-State @('CurrentRun.CurrentRoom.ExitsUnlocked'))['CurrentRun.CurrentRoom.ExitsUnlocked']
        $r9 = CheckRule9 $b '2.3'
        $ok = @((Check ([bool]$cageId) "2.3 cageId=$cageId"),
            (Check ($lockedBefore -cne 'true') "2.3 exits locked before cage rewards ($lockedBefore)"),
            (Check ($unlockedAfter -ceq 'true') "2.3 exits unlocked after cage rewards ($unlockedAfter)"),
            $r9[0]) -notcontains $false
        Row '2.3' "reset new H_Combat04 --preset P2（cage=$cageId）" 'trio use 2 <cage> → env clear → 领取全部笼中奖励' "领前 exitsUnlocked=$lockedBefore，cages=$($clear.cages)，领取=$pick，领后 exitsUnlocked=$unlockedAfter; $($r9[1])" $ok

        # ---- 2.4 H 路线强制房（2 战后 H_Bridge01，4 战后 H_PreBoss01） ----
        Note "`n## 2.4 H route forced rooms (H_Bridge01 & H_PreBoss01)"
        # 使用单门房 H_Combat01（1 扇 FieldsExitDoor），记录 H_MiniBoss01 避免 H_MiniBoss01/02 在 depth 2..4 与 H_Bridge01/H_PreBoss01 竞争单门
        $null = Trio @('reset', 'new', 'H_Combat01', '--preset', 'P2')
        $null = Trio @('wait', 'guests=H_Combat01', '--timeout', '60')
        $null = Trio @('state', 'set', 'GameState.RoomsEntered.H_MiniBoss01=1', 'GameState.RoomCountCache.H_MiniBoss01=1', 'CurrentRun.RoomsEntered.H_MiniBoss01=1', 'CurrentRun.RoomCountCache.H_MiniBoss01=1', 'CurrentRun.RoomCreations.H_MiniBoss01=1')
        $b = Baseline
        $null = Trio @('env', 'clear')
        $null = Claim-RoomRewards
        $bridgeNext = Exit-Vote 'H_Combat01'
        # 再测 4 战后强制 H_PreBoss01
        $null = Trio @('reset', 'new', 'H_Combat01', '--preset', 'P2')
        $null = Trio @('wait', 'guests=H_Combat01', '--timeout', '60')
        $null = Trio @('state', 'set', 'GameState.RoomsEntered.H_Combat02=1', 'GameState.RoomsEntered.H_MiniBoss01=1', 'GameState.RoomCountCache.H_MiniBoss01=1', 'GameState.RoomsEntered.H_Bridge01=1', 'CurrentRun.RoomsEntered.H_Combat02=1', 'CurrentRun.RoomsEntered.H_MiniBoss01=1', 'CurrentRun.RoomCountCache.H_MiniBoss01=1', 'CurrentRun.RoomCreations.H_MiniBoss01=1', 'CurrentRun.RoomsEntered.H_Bridge01=1')
        $null = Trio @('env', 'clear')
        $null = Claim-RoomRewards
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        $preBossNext = Exit-Vote 'H_Combat01'
        $r9 = CheckRule9 $b '2.4'
        $ok = @((Check ($bridgeNext -ceq 'H_Bridge01') "2.4 after 2 H fights -> $bridgeNext"),
            (Check ($preBossNext -ceq 'H_PreBoss01') "2.4 after 4 H rooms -> $preBossNext"),
            $r9[0]) -notcontains $false
        Row '2.4' 'H_Combat01（单门，累计 2 H 战）与 H_Combat01（累计 4 H 房）' '原版出口投票（D039）' "2 战后=$bridgeNext，4 房后=$preBossNext; $($r9[1])" $ok

        # ---- 2.5 I_Intro -> I_Combat01 ClockworkGoal 递减 ----
        Note "`n## 2.5 I_Intro -> I_Combat01 ClockworkGoal"
        $null = Trio @('reset', 'new', 'I_Intro', '--preset', 'P2')
        $null = Trio @('wait', 'guests=I_Intro', '--timeout', '60')
        $b = Baseline
        $rem0 = (Read-State @('CurrentRun.RemainingClockworkGoals'))['CurrentRun.RemainingClockworkGoals']
        $null = Trio @('enter', 'I_Combat01')
        $null = Trio @('wait', 'guests=I_Combat01', '--timeout', '60')
        $null = Trio @('env', 'clear')
        $null = Claim-RoomRewards
        $rem1 = (Read-State @('CurrentRun.RemainingClockworkGoals'))['CurrentRun.RemainingClockworkGoals']
        $r9 = CheckRule9 $b '2.5'
        $ok = @((Check ($rem0 -ceq '5') "2.5 I_Intro RemainingClockworkGoals=$rem0"),
            (Check ([int](Num $rem1) -eq ([int](Num $rem0) - 1)) "2.5 after ClockworkGoal: $rem0 -> $rem1"),
            $r9[0]) -notcontains $false
        Row '2.5' "reset new I_Intro --preset P2（RemainingClockworkGoals=$rem0）→ enter I_Combat01" 'env clear → 领取 ClockworkGoal 奖励' "RemainingClockworkGoals $rem0 -> $rem1（世界级 D061-5）; $($r9[1])" $ok

        # ---- 2.6 I_Combat01 RemainingClockworkGoals=0 -> I_PreBoss01 ----
        Note "`n## 2.6 RemainingClockworkGoals=0 -> I_PreBoss01"
        $null = Trio @('reset', 'new', 'I_Combat01', '--preset', 'P2', '--set', 'CurrentRun.RemainingClockworkGoals=1')
        $null = Trio @('wait', 'guests=I_Combat01', '--timeout', '60')
        $b = Baseline
        $null = Trio @('env', 'clear')
        $null = Claim-RoomRewards
        $remAfter = (Read-State @('CurrentRun.RemainingClockworkGoals'))['CurrentRun.RemainingClockworkGoals']
        $iNext = Exit-Vote 'I_Combat01'
        $r9 = CheckRule9 $b '2.6'
        $ok = @((Check ($remAfter -ceq '0') "2.6 RemainingClockworkGoals=$remAfter"),
            (Check ($iNext -ceq 'I_PreBoss01') "2.6 next=$iNext"),
            $r9[0]) -notcontains $false
        Row '2.6' 'I_Combat01（RemainingClockworkGoals=1 → 领后归 0）' 'trio exit 1 start; trio exit 2 confirm' "RemainingClockworkGoals=$remAfter next=$iNext; $($r9[1])" $ok

        # ---- 2.7 & 2.8 赫卡忒 F_Boss01 + F_PostBoss01 -> G_Intro ----
        Note "`n## 2.7 & 2.8 Hecate F_Boss01 -> F_PostBoss01 -> G_Intro"
        # 设 PrevRun.SpawnRecord.NPC_Chronos_01=1 避免 F_PostBoss01 刷出 Chronos 嘲讽 NPC 锁门（本边测跨区传送）
        $null = Trio @('reset', 'new', 'F_PreBoss01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true', '--set', 'GameState.RunHistory[2].SpawnRecord.NPC_Chronos_01=1')
        $null = Trio @('wait', 'guests=F_PreBoss01', '--timeout', '60')
        $null = Trio @('enter', 'F_Boss01')
        $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '60')
        Start-BossFight 'Hecate'
        $b = Baseline
        $p2 = Trio @('boss', 'phase', '2', '--unit', 'Hecate', '--timeout', '30')
        $null = Push-LastStageWithTalk @{ boss = 'Hecate'; line = '' }
        $null = Trio @('boss', 'kill', '--unit', 'Hecate', '--timeout', '20')
        $null = Advance-Until { [bool](Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'Hecate', '--timeout', '2') -Soft) } 90
        $null = Trio @('wait', 'reward', '--timeout', '30')
        $drop = Run-BossDropBoth 'MixerFBossDrop' 'MixerFBoss'
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        $r9 = CheckRule9 $b '2.7'
        $ok27 = @((Check ([int](Main-Unit $p2.after 'Hecate').stage -ge 2) '2.7 Hecate phase 2'),
            (Check $drop.ok "2.7 both seats MixerFBoss +1 (1:$($drop.r1_0)->$($drop.r1_1), 2:$($drop.r2_0)->$($drop.r2_1))"),
            $r9[0]) -notcontains $false
        Row '2.7' 'F_PreBoss01 → enter F_Boss01（P2）' 'boss phase 2 → Push-LastStage → boss kill → 双席领 MixerFBossDrop' "phase2 ok, 席1 MixerFBoss $($drop.r1_0)->$($drop.r1_1) 席2 $($drop.r2_0)->$($drop.r2_1); $($r9[1])" $ok27
        # 2.8 F_Boss01 -> F_PostBoss01 -> G_Intro
        $b = Baseline
        $postF = Exit-Vote 'F_Boss01'
        Unlock-PostBossRoom
        $gIntro = Exit-Vote $postF
        $v = Read-State @('map', 'CurrentRun.EnteredBiomes', 'CurrentRun.BiomeDepthCache')
        $r9 = CheckRule9 $b '2.8'
        $ok28 = @((Check ($postF -ceq 'F_PostBoss01' -and $gIntro -ceq 'G_Intro') "2.8 $postF -> $gIntro"),
            (Check ($v['CurrentRun.EnteredBiomes'] -ceq '2') "2.8 EnteredBiomes=$($v['CurrentRun.EnteredBiomes'])"),
            $r9[0]) -notcontains $false
        Row '2.8' '2.7 后态（F_Boss01 出口解锁）' '出门投票进 F_PostBoss01 再出门投票进 G_Intro' "$postF -> $gIntro, EnteredBiomes=$($v['CurrentRun.EnteredBiomes']) BiomeDepth=$($v['CurrentRun.BiomeDepthCache']); $($r9[1])" $ok28

        # ---- 2.9 斯库拉 G_Boss01 -> G_PostBoss01 -> H_Intro ----
        Note "`n## 2.9 Scylla G_Boss01 -> H_Intro"
        $null = Trio @('reset', 'new', 'G_PreBoss01', '--preset', 'P2')
        $null = Trio @('wait', 'guests=G_PreBoss01', '--timeout', '60')
        $null = Trio @('enter', 'G_Boss01')
        $null = Trio @('wait', 'guests=G_Boss01', '--timeout', '60')
        Start-BossFight 'Scylla'
        $b = Baseline
        $p2 = Trio @('boss', 'phase', '2', '--unit', 'all', '--timeout', '30')
        $null = Push-LastStageWithTalk @{ boss = 'Scylla'; line = 'all' }
        $null = Trio @('boss', 'kill', '--unit', 'Scylla', '--timeout', '20')
        $null = Advance-Until { [bool](Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'Scylla', '--timeout', '2') -Soft) } 90
        $null = Trio @('wait', 'reward', '--timeout', '30')
        $drop = Run-BossDropBoth 'MixerGBossDrop' 'MixerGBoss'
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        $postG = Exit-Vote 'G_Boss01'
        Unlock-PostBossRoom
        $hIntro = Exit-Vote $postG
        $r9 = CheckRule9 $b '2.9'
        $ok = @((Check $drop.ok "2.9 both seats MixerGBoss +1 (1:$($drop.r1_0)->$($drop.r1_1), 2:$($drop.r2_0)->$($drop.r2_1))"),
            (Check ($postG -ceq 'G_PostBoss01' -and $hIntro -ceq 'H_Intro') "2.9 $postG -> $hIntro"),
            $r9[0]) -notcontains $false
        Row '2.9' 'G_PreBoss01 → enter G_Boss01（P2）' 'boss phase 2 --unit all → boss kill → 双席领珠 → 出门到 H_Intro' "席1 MixerGBoss $($drop.r1_0)->$($drop.r1_1) 席2 $($drop.r2_0)->$($drop.r2_1), $postG -> $hIntro（§8 确认无 BossOutroTextLineSets）; $($r9[1])" $ok

        # ---- 2.10 刻耳柏洛斯 H_Boss01 -> H_PostBoss01 -> I_Intro ----
        Note "`n## 2.10 Cerberus H_Boss01 -> I_Intro"
        $null = Trio @('reset', 'new', 'H_PreBoss01', '--preset', 'P2')
        $null = Trio @('wait', 'guests=H_PreBoss01', '--timeout', '60')
        $null = Trio @('enter', 'H_Boss01')
        $null = Trio @('wait', 'guests=H_Boss01', '--timeout', '60')
        Start-BossFight 'InfestedCerberus'
        $b = Baseline
        $p2 = Trio @('boss', 'phase', '2', '--unit', 'InfestedCerberus', '--timeout', '30')
        $null = Push-LastStageWithTalk @{ boss = 'InfestedCerberus'; line = '' }
        $null = Trio @('boss', 'kill', '--unit', 'InfestedCerberus', '--timeout', '20')
        $null = Advance-Until { [bool](Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'InfestedCerberus', '--timeout', '2') -Soft) } 90
        $null = Trio @('wait', 'reward', '--timeout', '30')
        $drop = Run-BossDropBoth 'MixerHBossDrop' 'MixerHBoss'
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        $postH = Exit-Vote 'H_Boss01'
        Unlock-PostBossRoom
        $iIntro = Exit-Vote $postH
        $r9 = CheckRule9 $b '2.10'
        $ok = @((Check $drop.ok "2.10 both seats MixerHBoss +1 (1:$($drop.r1_0)->$($drop.r1_1), 2:$($drop.r2_0)->$($drop.r2_1))"),
            (Check ($postH -ceq 'H_PostBoss01' -and $iIntro -ceq 'I_Intro') "2.10 $postH -> $iIntro"),
            $r9[0]) -notcontains $false
        Row '2.10' 'H_PreBoss01 → enter H_Boss01（P2）' 'boss phase 2 → Push-LastStage → boss kill → 双席领料 → 出门到 I_Intro' "席1 MixerHBoss $($drop.r1_0)->$($drop.r1_1) 席2 $($drop.r2_0)->$($drop.r2_1), $postH -> $iIntro; $($r9[1])" $ok

        # ---- 2.11 & 2.12 克洛诺斯 I_Boss01 两相、击杀、结算画面与双席黄道沙 ----
        Note "`n## 2.11 & 2.12 Chronos I_Boss01"
        $null = Trio @('reset', 'new', 'I_PreBoss01', '--preset', 'P2')
        $null = Trio @('wait', 'guests=I_PreBoss01', '--timeout', '60')
        $null = Trio @('enter', 'I_Boss01')
        $null = Trio @('wait', 'guests=I_Boss01', '--timeout', '60')
        Start-BossFight 'Chronos'
        $b = Baseline
        $p2 = Trio @('boss', 'phase', '2', '--unit', 'Chronos', '--timeout', '30')
        $uLast = Push-LastStageWithTalk @{ boss = 'Chronos'; line = '' }
        $r9 = CheckRule9 $b '2.11'
        $ok211 = @((Check ([int](Main-Unit $p2.after 'Chronos').stage -ge 2) '2.11 Chronos stage >= 2'),
            (Check ($uLast.phase -ceq '2' -and $uLast.stage -ceq '6') "2.11 Chronos reached phase 2 stage 6 ($(Unit-Text $uLast))"),
            $r9[0]) -notcontains $false
        Row '2.11' 'I_PreBoss01 → enter I_Boss01（P2）' 'boss phase 2 → Push-LastStage 到第 2 相第 6 段' "$(Unit-Text $uLast); $($r9[1])" $ok211

        $b = Baseline
        $cl0 = (Read-State @('GameState.ClearedRunsCache'))['GameState.ClearedRunsCache']
        $null = Trio @('boss', 'kill', '--unit', 'Chronos', '--timeout', '20')
        $rcOpen = Advance-Until {
            $rcs = Trio @('runclear', 'status') -Soft
            $rcs -and ((Rows $rcs) -join ' ') -cmatch 'phase=open|runClearOpen|active=true|open=true'
        } 90
        $null = Until {
            $null = Trio @('runclear', 'close', '1') -Soft
            $null = Trio @('runclear', 'close', '2') -Soft
            $rcs = Trio @('runclear', 'status') -Soft
            $rcs -and ((Rows $rcs) -join ' ') -cmatch 'phase=idle'
        } 30
        $null = Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'Chronos', '--timeout', '60')
        $null = Trio @('wait', 'reward', '--timeout', '30')
        $drop = Run-BossDropBoth 'MixerIBossDrop' 'MixerIBoss'
        $v = Read-State @('CurrentRun.Cleared', 'GameState.ClearedRunsCache', 'GameState.ClearedUnderworldRunsCache')
        $r9 = CheckRule9 $b '2.12'
        $ok212 = @((Check ($v['CurrentRun.Cleared'] -ceq 'true') "2.12 Cleared=true"),
            (Check ([int](Num $v['GameState.ClearedRunsCache']) -eq ([int](Num $cl0) + 1)) "2.12 ClearedRunsCache $cl0 -> $($v['GameState.ClearedRunsCache'])"),
            (Check $drop.ok "2.12 both seats MixerIBoss +1 (1:$($drop.r1_0)->$($drop.r1_1), 2:$($drop.r2_0)->$($drop.r2_1))"),
            $r9[0]) -notcontains $false
        Row '2.12' '2.11 后态（克洛诺斯第 2 相第 6 段）' 'boss kill → runclear close 1/2 → 双席领黄道沙' "Cleared=$($v['CurrentRun.Cleared']) ClearedRuns $cl0->$($v['GameState.ClearedRunsCache']) 席1 MixerIBoss $($drop.r1_0)->$($drop.r1_1) 席2 $($drop.r2_0)->$($drop.r2_1); $($r9[1])" $ok212

        # ---- 2.13 I_PostBoss01 床 -> 镜 -> ZagreusPastFirstMeeting -> KillHero -> Hub_Main ----
        Note "`n## 2.13 I_PostBoss01 bed -> mirror -> ZagreusPastFirstMeeting -> Hub_Main"
        $null = Trio @('reset', 'new', 'I_PostBoss01', '--preset', 'P1', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
        $null = Trio @('wait', 'guests=I_PostBoss01', '--timeout', '60')
        $b = Baseline
        $null = Trio @('use', '1', 'DreamBed01')
        $null = Until { [int](Num (Read-State @('GameState.UseRecord.DreamBed01'))['GameState.UseRecord.DreamBed01']) -ge 1 } 20
        $null = Until { (Field (ServerLine 'use') 'frozen') -cne 'true' } 30
        $null = Trio @('use', '1', 'NightMirror01')
        $null = Until { [int](Num (Read-State @('GameState.UseRecord.NightMirror01'))['GameState.UseRecord.NightMirror01']) -ge 1 } 20
        $null = Until { (Field (ServerLine 'use') 'frozen') -cne 'true' } 30
        $null = Trio @('teleport', '1', 'near', 'NPC_Zagreus_Past_01', '150')
        $null = Trio @('teleport', '2', 'near', 'NPC_Zagreus_Past_01', '150')
        $null = Trio @('use', '1', 'NPC_Zagreus_Past_01')
        $backHub = Advance-Until { (ServerLine 'hubLocal') -cmatch 'mode=local' -and (ServerLine 'hubLocal') -cmatch 'map=Hub_Main' } 120
        $null = Until { (GuestViewInfo 1).hubMode -ceq 'local' -and (GuestViewInfo 2).hubMode -ceq 'local' -and (GuestViewInfo 1).localHub -ceq 'Hub_Main' -and (GuestViewInfo 2).localHub -ceq 'Hub_Main' } 120
        $v = Read-State @('map', 'GameState.UseRecord.DreamBed01', 'GameState.UseRecord.NightMirror01', 'GameState.TextLinesRecord.ZagreusPastFirstMeeting')
        $r9 = CheckRule9 $b '2.13' -HubMode
        $ok = @((Check ([int](Num $v['GameState.UseRecord.DreamBed01']) -ge 1) "2.13 DreamBed01 used"),
            (Check ([int](Num $v['GameState.UseRecord.NightMirror01']) -ge 1) "2.13 NightMirror01 used"),
            (Check ($v['GameState.TextLinesRecord.ZagreusPastFirstMeeting'] -ceq 'true') "2.13 ZagreusPastFirstMeeting=true"),
            (Check ($backHub -and $v.map -ceq 'Hub_Main') "2.13 KillHero -> Hub_Main"),
            $r9[0]) -notcontains $false
        Row '2.13' 'reset new I_PostBoss01 --preset P1（未见过扎格列欧斯）' 'use 1 DreamBed01 → use 1 NightMirror01 → use 1 NPC_Zagreus_Past_01 并推进到底' "Bed=$($v['GameState.UseRecord.DreamBed01']) Mirror=$($v['GameState.UseRecord.NightMirror01']) Zag=$($v['GameState.TextLinesRecord.ZagreusPastFirstMeeting']) map=$($v.map); $($r9[1])" $ok

        # ---- 2.14 & 2.15 Hub_Main 首胜克洛诺斯后出口锁 & HecateAboutChronosBossW01 解锁 ----
        Note "`n## 2.14 & 2.15 Hub_Main exit lock before/after HecateAboutChronosBossW01"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P2a', '--night', 'I_Boss01', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true', '--set', 'CurrentRun.EnemyKills.Chronos=1')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        $b = Baseline
        $swBlocked = Trio @('hub', 'switch', '1', 'Hub_PreRun') -Soft
        $stillMain = (GuestViewInfo 1).localHub
        $r9 = CheckRule9 $b '2.14' -HubMode
        $ok214 = @((Check ($null -eq $swBlocked -and $stillMain -ceq 'Hub_Main') "2.14 Hub_PreRun exit blocked before HecateAboutChronosBossW01 (still=$stillMain)"),
            $r9[0]) -notcontains $false
        Row '2.14' 'Hub_Main（P2a + CurrentRun.EnemyKills.Chronos=1，未说 HecateAboutChronosBossW01）' 'trio hub switch 1 Hub_PreRun（验证出口被 BlockHubExitForNarrative 锁住）' "switch 被拒=$(!$swBlocked)，G1 留在 $stillMain; $($r9[1])" $ok214

        $b = Baseline
        $null = Until { [bool](Trio @('hub', 'near', '1', 'NPC_Hecate_01') -Soft) -and [bool](Trio @('hub', 'near', '2', 'NPC_Hecate_01') -Soft) } 30
        $null = Trio @('hub', 'talk', '1', 'NPC_Hecate_01', 'HecateAboutChronosBossW01')
        $adv = Advance-HubMainline 1 'HecateAboutChronosBossW01'
        $rec = (Read-State @('GameState.TextLinesRecord.HecateAboutChronosBossW01'))['GameState.TextLinesRecord.HecateAboutChronosBossW01']
        $swOk = $null
        $null = Until { $script:swOk = Trio @('hub', 'switch', '1', 'Hub_PreRun') -Soft; [bool]$script:swOk } 20
        $null = Until { (GuestViewInfo 1).localHub -ceq 'Hub_PreRun' } 20
        $r9 = CheckRule9 $b '2.15' -HubMode
        $ok215 = @((Check ($rec -ceq 'true') "2.15 HecateAboutChronosBossW01=$rec"),
            (Check ((GuestViewInfo 1).localHub -ceq 'Hub_PreRun') "2.15 G1 entered Hub_PreRun"),
            $r9[0]) -notcontains $false
        Row '2.15' '2.14 后态（出口被锁）' 'hub talk 1 NPC_Hecate_01 HecateAboutChronosBossW01 推进 → hub switch 1 Hub_PreRun' "HecateAboutChronosBossW01=$rec; $($r9[1])" $ok215

        # ---- 2.16 一席倒地换房 1 HP 复活（X1 抽样） ----
        Note "`n## 2.16 down seat room transition -> 1 HP revive"
        $null = Trio @('godkeep', 'off')
        $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P2')
        $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
        $null = Trio @('god', 'all', 'lock'); $null = Trio @('env', 'clear'); $null = Claim-RoomRewards; $null = Trio @('god', 'all', 'off')
        $null = Trio @('hp', '2', '1'); $null = Trio @('hurt', '2', '5')
        $null = Until { (ServerLine 'down') -cmatch '2:down' } 15
        $hpDown = HpText 2
        $b = Baseline
        $null = Trio @('god', 'all', 'on')
        $null = Trio @('enter', 'F_Combat03')
        $null = Trio @('wait', 'guests=F_Combat03', '--timeout', '60')
        $null = Until { (HpText 2) -cmatch '\A1(\.0)?/' } 20
        $hpRev = HpText 2
        $r9 = CheckRule9 $b '2.16'
        $ok = @((Check ($hpDown -cmatch '\A0(\.0)?/') "2.16 pre down hp=$hpDown"),
            (Check ($hpRev -cmatch '\A1(\.0)?/') "2.16 post revive hp=$hpRev"),
            $r9[0]) -notcontains $false
        Row '2.16' "F_Combat02 已清场，席2 倒地（hp=$hpDown）" 'trio enter F_Combat03（换房复活）' "席2 新房 hp=$hpRev（D026 1 HP 复活）; $($r9[1])" $ok
    }
} finally {
    $null = Trio @('godkeep', 'off') -Soft
    $null = Trio @('god', 'all', 'off') -Soft
    & python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    & python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    $isoCode = $LASTEXITCODE
    Note "saved games compare exit=$isoCode"
    if ($isoCode -ne 0) { $script:failures += "Saved Games changed (exit=$isoCode)" }
    Save-Rows
}

Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { Note ($script:failures -join "`n"); exit 1 }
Note 'all S0-S2 checks passed'
