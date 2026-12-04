# M0 Milestone 前半段实机验收：S3 (3.1-3.8)、S4 (4.1-4.9)、S5 (5.1-5.11) (D059)
# 严格正交（D035/D053/D079）：每条边 = CLI 前态/检查点 + 1 个原版 CLI 动作 + 带超时轮询读回；
# 三端读回（D038/D040/规则 9）：服务器 + Guest 1 + Guest 2（木偶数、viewGuard 增量 0、gatePersist/gatePlatform 增量 0、真实 Saved Games 零改动）。
# 用法（须在 trio 锁内运行）：
#   .\tools\h2t.ps1 trio run --owner mrun-a --expect 60m --wait 3600 --cmd "& .\tools\milestone\live-mrun-s3s5.ps1 -Out <dir> [-Only s3,s4,s5] [-Publish]"
param(
    [string]$Out = "$env:TEMP\h2t-mrun-s3s5",
    [string[]]$Only = @('s3', 's4', 's5'),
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
function ProfileFile([string]$Instance, [string]$Name) { return Read-Shared "$package\$Instance\profile\Hades2Together\$Name" }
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
    $p = Pick 'puppets count='; $vg = Pick 'viewGuard '; $hl = Pick 'hubLocal '; $hp = Pick 'hubPeers '
    $gp = Pick 'gatePersist '; $gpl = Pick 'gatePlatform '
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
function CheckRule9([hashtable]$Base, [string]$Tag, [switch]$HubMode) {
    $g1, $g2 = (GuestViewInfo 1), (GuestViewInfo 2)
    $d1 = $g1.errors - $Base.vg1; $d2 = $g2.errors - $Base.vg2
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
function InvAmt($w, [string]$Res) { if ($w.inventory -and $w.inventory.ContainsKey($Res)) { return [double]$w.inventory[$Res] }; return 0 }

function HeroRow([int]$Seat) {
    $rows = Rows (Trio @('seatctx', 'integrity'))
    if ($Seat -eq 1) { return @($rows | Where-Object { $_ -cmatch '\Astock seat1 ' })[0] }
    return @($rows | Where-Object { $_ -cmatch "\Aseat$Seat " })[0]
}
function TraitText([int]$Seat) { return Field (HeroRow $Seat) 'traits' }
function HpNum([int]$Seat) {
    $hp = Field (HeroRow $Seat) 'hp'
    if ($hp -cmatch '\A([0-9.]+)/') { return [double]$Matches[1] }
    return -1
}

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
        if ($line -and $line -cmatch 'seat=(\d+) .*wait=advance') { $null = Trio @('talk', $Matches[1], 'advance') -Soft; continue }
        $cur = if ($t) { @($t.rows | Where-Object { $_ -cmatch '\AtalkCurrent ' })[0] } else { $null }
        if ($cur -and $cur -cmatch 'seat=(\d+)') { $null = Trio @('talk', $Matches[1], 'advance') -Soft; Start-Sleep -Milliseconds 300; continue }
        $loc = if ($t) { @($t.rows | Where-Object { $_ -cmatch '\AtalkLocal .* seat=(\d+) .* state=open\b' })[0] } else { $null }
        if ($loc -and $loc -cmatch 'seat=(\d+)') { $null = Trio @('talk', $Matches[1], 'advance') -Soft }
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

# Hub 本地模式下写两席钱包并等待两访客 hubCheck 同步到位（避免上行覆盖）
function Set-HubWallets([hashtable]$PerSeat, [hashtable]$WorldInv = @{}) {
    foreach ($res in $PerSeat.Keys) {
        $val = $PerSeat[$res]
        $null = Trio @('wallet', 'set', '1', $res, "$val")
        $null = Trio @('wallet', 'set', '2', $res, "$val")
    }
    foreach ($res in $WorldInv.Keys) {
        $val = $WorldInv[$res]
        $null = Trio @('wallet', 'set', '1', $res, "$val")
    }
    foreach ($res in $PerSeat.Keys) {
        $val = $PerSeat[$res]
        $null = Until {
            $g1 = "$((Trio @('hub', 'get', '1', "Resources.$res") -Soft).reply)"
            $g2 = "$((Trio @('hub', 'get', '2', "Resources.$res") -Soft).reply)"
            $g1 -cmatch "value=$val\b" -and $g2 -cmatch "value=$val\b"
        } 45
    }
    foreach ($res in $WorldInv.Keys) {
        $val = $WorldInv[$res]
        $null = Until {
            $g1 = "$((Trio @('hub', 'get', '1', "Resources.$res") -Soft).reply)"
            $g2 = "$((Trio @('hub', 'get', '2', "Resources.$res") -Soft).reply)"
            $g1 -cmatch "value=$val\b" -and $g2 -cmatch "value=$val\b"
        } 45
    }
}

# Hub 本地模式购买釜配方（席 1 本地发起 + 席 2 确认），等 hubBuy 完成与两访客解锁
function Buy-InHub([string]$Item) {
    $before = ServerLine 'hubBuy'
    $done0 = [int](Num (Field $before 'done'))
    $null = Trio @('hub', 'buy', '1', $Item)
    $null = Until { [bool](Trio @('buy', 'confirm', '2') -Soft) } 15
    $null = Until { [int](Num (Field (ServerLine 'hubBuy') 'done')) -gt $done0 } 45
    $null = Until { (Field (GuestLine 1 'hubMerge ') 'open') -ceq 'none' -and (Field (GuestLine 2 'hubMerge ') 'open') -ceq 'none' } 30
    return [ordered]@{ hb = (ServerLine 'hubBuy'); bs = "$((Trio @('buy', 'status') -Soft).rows -join ' ')" }
}

function Exit-Vote([string]$From, [string]$DoorId = '') {
    $went = $null
    for ($try = 1; $try -le 6 -and !$went; $try++) {
        $args1 = if ($DoorId) { @('exit', '1', 'start', $DoorId) } else { @('exit', '1', 'start') }
        $start = Trio $args1 -Soft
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
            $null = Trio @('teleport', '1', 'near', "$fid", '120') -Soft
            $null = Trio @('use', '1', "$fid") -Soft
            if (Trio @('wait', 'door=unlocked', '--timeout', '12') -Soft) { return }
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
        if ($type -in @('boon', 'loot') -and $name) { $null = Trio @('met', $name) -Soft }
        $took = $null
        for ($try = 1; $try -le 8 -and !$took; $try++) {
            $took = Trio @('reward', 'take', '1', "$id") -Soft
            if (!$took) { Start-Sleep -Milliseconds 500 }
        }
        if (!$took) { throw "reward take 1 $id refused" }
        if ($type -in @('boon', 'loot') -or "$($took.header)" -cmatch 'opened name=') {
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
    $rows = Rows (Trio @('reward', 'list', '1'))
    $id = if (($rows -join '; ') -cmatch "reward id=(\d+)[^;]*$DropName") { $Matches[1] } elseif (($rows -join '; ') -cmatch 'reward id=(\d+)') { $Matches[1] } else { $null }
    if (!$id) { throw "no $DropName on floor: $($rows -join '; ')" }
    $null = Trio @('reward', 'take', '1', "$id")
    $null = Until { (WalletAmt (Wallets) 1 $Resource) -gt $r1_0 } 15
    $rows2 = Rows (Trio @('reward', 'list', '2') -Soft)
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

# 全员倒地回营并推进死亡对白（莫洛斯 D085 共享房间事件）
function Wipe-WithMoros([string]$ExpectedLine) {
    $null = Trio @('wait', 'cleared', '--timeout', '30') -Soft
    $null = Trio @('god', 'all', 'off')
    $null = Trio @('hp', '1', '1')
    $null = Until { if ((ServerLine 'down') -cmatch '1:down') { $true } else { $null = Trio @('hurt', '1', '5') -Soft; (ServerLine 'down') -cmatch '1:down' } } 15
    $null = Trio @('hp', '2', '1'); $null = Trio @('hurt', '2', '5')
    $seen1 = $false; $seen2 = $false; $adv = 0
    $until = [DateTime]::UtcNow.AddSeconds(120)
    do {
        $hl = ServerLine 'hubLocal'
        if ($hl -cmatch 'mode=local' -and $hl -cmatch 'map=Hub_Main') { break }
        $v1, $v2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
        if ((Field $v1 'shown') -ceq 'true' -and (Field $v1 'name') -ceq $ExpectedLine) { $seen1 = $true }
        if ((Field $v2 'shown') -ceq 'true' -and (Field $v2 'name') -ceq $ExpectedLine) { $seen2 = $true }
        if ((Field $v2 'shown') -ceq 'true') { $null = Trio @('talk', '2', 'advance') -Soft; $adv++ }
        Start-Sleep -Milliseconds 350
    } while ([DateTime]::UtcNow -lt $until)
    $null = Until { (GuestViewInfo 1).hubMode -ceq 'local' -and (GuestViewInfo 2).hubMode -ceq 'local' -and (GuestViewInfo 1).localHub -ceq 'Hub_Main' -and (GuestViewInfo 2).localHub -ceq 'Hub_Main' } 120
    return [ordered]@{ seen1 = $seen1; seen2 = $seen2; adv = $adv; down = (ServerLine 'down') }
}

$script:sectionStartIdx = 0
$zhSection = @{
    s3 = @{ title = 'M0 S3 地表开门（3.1-3.8：赫尔墨斯、炼金、暗影烹饪、地表门与地表诅咒）'; desc = '覆盖 S3 全部 9 条边（含 3.5b）：赫尔墨斯首次现身与双席祝福、赫卡忒炼金解锁、暗影配方每席付费与 12 房烹饪/领取、换房递减烹饪倒计时、地表门咒语购买与 555784 激活、地表出发加每席 SurfacePenalty 与累计扣血。' }
    s4 = @{ title = 'M0 S4 莫洛斯与解咒（4.1-4.9：命运之书、莫洛斯入驻、带咒死亡、花园与解咒）'; desc = '覆盖 S4 全部 9 条边：买命运之书、死亡对白 MorosGrantsQuestLog、确认 §8 同夜不可看与次夜查看 QuestUnlockMoros、买莫洛斯入驻、死亡对白 MorosSecondAppearance、带 SurfacePenalty 死亡触发 MorosGrantsSurfacePenaltyCure01、花园采集抽样、买解咒咒语、解咒后进 N_Opening01 无诅咒。' }
    s5 = @{ title = 'M0 S5 地表一夜（5.1-5.11：埃费拉灵魂塔、四守卫、船舵投票、奥林匹斯宫殿回营）'; desc = '覆盖 S5 全部 11 条边：N 开场到枢纽、灵魂塔摧毁计数、6 塔开守卫门进 N_PreBoss01、波吕斐摩斯/厄里斯/普罗米修斯/提丰四守卫阶段击杀结算与双席掉落、O 区船舵投票、Q_PostBoss01→Q_Story01 清祝福、宙斯宫殿对白与 EndRunBoon 回营。' }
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
            & python $PublishPy --video $vidFile --title "$($meta.title)（$status）" --desc "$($meta.desc) 脚本：tools/milestone/live-mrun-s3s5.ps1。" --task mrun --key "mrun/$Sec" --readbacks $rbPath --commit $sha 2>&1 | ForEach-Object { Note "publish $Sec`: $_" }
        }
    }
}

& python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null

try {
    # =========================================================================
    # SECTION S3 (3.1 - 3.8)
    # =========================================================================
    Run-Section 's3' {
        $null = Trio @('godkeep', 'on'); $null = Trio @('god', 'all', 'lock')

        # ---- 3.1 & 3.2 F_Opening01 赫尔墨斯现身与 HermesFirstPickUp + 双席祝福 ----
        Note "`n## 3.1 & 3.2 F_Opening01 SpawnHermesInPerson + HermesFirstPickUp"
        # RoomDataF.lua:478-612 ForcedRewards 按顺序取第一条满足条件的神祇，需先记已见过排在赫尔墨斯前面的神祇
        $null = Trio @('reset', 'new', 'F_Opening01', '--preset', 'P2', '--set', 'GameState.RoomsEntered.G_Intro=2', '--set', 'GameState.RoomCountCache.G_Intro=2', '--set', 'GameState.UseRecord.ZeusUpgrade=1', '--set', 'GameState.UseRecord.DemeterUpgrade=1', '--set', 'GameState.UseRecord.PoseidonUpgrade=1', '--set', 'GameState.UseRecord.HestiaUpgrade=1', '--set', 'GameState.UseRecord.AphroditeUpgrade=1', '--set', 'GameState.UseRecord.HephaestusUpgrade=1', '--set', 'GameState.UseRecord.WeaponUpgrade=1')
        $null = Trio @('wait', 'guests=F_Opening01', '--timeout', '60')
        $b = Baseline
        # F_Opening01 的 OpeningGeneratedF 先 SpawnRoomReward(WaitUntilPickup=true)，赫尔墨斯在入房时即现身
        $hasHermes = Until {
            $n = (Rows (Trio @('npc', 'list') -Soft)) -join '; '
            $r = (Rows (Trio @('reward', 'list', '1') -Soft)) -join '; '
            ($n -cmatch 'NPC_Hermes_01') -or ($r -cmatch 'HermesUpgrade')
        } 30
        $listText = (Rows (Trio @('reward', 'list', '1'))) -join '; '
        $npcText = (Rows (Trio @('npc', 'list'))) -join '; '
        $r9 = CheckRule9 $b '3.1'
        $ok31 = @((Check $hasHermes "3.1 Hermes present (rewards=[$listText], npcs=[$npcText])"), $r9[0]) -notcontains $false
        Row '3.1' 'F_Opening01（P2 + G_Intro=2 + ZeusUpgrade，无 HermesUpgrade）' 'reset new F_Opening01 → env clear' "Hermes 在场=$hasHermes rewards=[$listText] npcs=[$npcText]; $($r9[1])" $ok31

        # 3.2 与 NPC_Hermes_01 对话触发 HermesFirstPickUp（主线共享），待赫尔墨斯离场并掉落 HermesUpgrade 后两席各选祝福
        $b = Baseline
        if ($npcText -cmatch 'NPC_Hermes_01') {
            $null = Trio @('teleport', '1', 'near', 'NPC_Hermes_01', '150') -Soft
            $null = Trio @('teleport', '2', 'near', 'NPC_Hermes_01', '150') -Soft
            $null = Until { (Rows (Trio @('use', 'list', '1') -Soft)) -join ' ' -cmatch 'NPC_Hermes_01' } 15
            $null = Trio @('use', '1', 'NPC_Hermes_01')
            $null = Advance-Until { (Read-State @('GameState.TextLinesRecord.HermesFirstPickUp'))['GameState.TextLinesRecord.HermesFirstPickUp'] -ceq 'true' -and (ServerLine 'talk') -cmatch 'phase=idle' } 90
        }
        $rew = Trio @('wait', 'reward', '--timeout', '40') -Soft
        $list1Rows = Rows (Trio @('reward', 'list', '1'))
        $row1 = @($list1Rows | Where-Object { $_ -cmatch '\Areward id=\d+ ' -and ($_ -cmatch 'HermesUpgrade' -or $_ -cmatch ' share=seat1 ') })[0]
        $hId = if ($row1 -and $row1 -cmatch '\Areward id=(\d+) ') { $Matches[1] } elseif ($rew) { $rew.value } else { '' }
        if ($hId) {
            $null = Trio @('reward', 'take', '1', "$hId")
            $null = Advance-Until { [bool](Trio @('wait', 'menu', '1', '--timeout', '1') -Soft) } 40
        }
        $opt1 = @((Rows (Trio @('reward', 'list', '1'))) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })[0]
        if ($opt1) { $null = Trio @('reward', 'choose', '1', $opt1) }
        $list2 = Rows (Trio @('reward', 'list', '2'))
        $row2 = @($list2 | Where-Object { $_ -cmatch '\Areward id=\d+ ' -and ($_ -cmatch ' share=seat2 ' -or $_ -cmatch 'HermesUpgrade') })[0]
        if ($row2 -and $row2 -cmatch '\Areward id=(\d+) ') {
            $null = Trio @('reward', 'take', '2', $Matches[1]) -Soft
            $null = Advance-Until { [bool](Trio @('wait', 'menu', '2', '--timeout', '1') -Soft) } 30
            $opt2 = @((Rows (Trio @('reward', 'list', '2'))) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })[0]
            if ($opt2) { $null = Trio @('reward', 'choose', '2', $opt2) }
        }
        $v = Read-State @('GameState.UseRecord.HermesUpgrade', 'GameState.TextLinesRecord.HermesFirstPickUp')
        $r9 = CheckRule9 $b '3.2'
        $ok32 = @((Check ([int](Num $v['GameState.UseRecord.HermesUpgrade']) -ge 1) "3.2 UseRecord.HermesUpgrade=$($v['GameState.UseRecord.HermesUpgrade'])"),
            (Check ($v['GameState.TextLinesRecord.HermesFirstPickUp'] -ceq 'true') "3.2 HermesFirstPickUp=$($v['GameState.TextLinesRecord.HermesFirstPickUp'])"),
            (Check ([bool]$opt1 -and [bool]$opt2) "3.2 both seats chose Hermes boon ($opt1 / $opt2)"),
            $r9[0]) -notcontains $false
        Row '3.2' '3.1 后态（赫尔墨斯在场）' '与 NPC_Hermes_01 对话推进 HermesFirstPickUp → 双席领 HermesUpgrade 并各选祝福' "UseRecord.HermesUpgrade=$($v['GameState.UseRecord.HermesUpgrade']) HermesFirstPickUp=$($v['GameState.TextLinesRecord.HermesFirstPickUp']) 席1=$opt1 席2=$opt2; $($r9[1])" $ok32

        # ---- 3.3 Hub_Main HecateAboutHermes01 -> AlchemyUnlocked ----
        Note "`n## 3.3 Hub_Main HecateAboutHermes01"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P2', '--night', 'F_Combat05', '--set', 'GameState.UseRecord.HermesUpgrade=1', '--set', 'GameState.TextLinesRecord.HermesFirstPickUp=true')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        $null = Until { [bool](Trio @('hub', 'near', '1', 'NPC_Hecate_01') -Soft) -and [bool](Trio @('hub', 'near', '2', 'NPC_Hecate_01') -Soft) } 30
        $b = Baseline
        $null = Trio @('hub', 'talk', '1', 'NPC_Hecate_01', 'HecateAboutHermes01')
        $adv = Advance-HubMainline 1 'HecateAboutHermes01'
        $srv = (Read-State @('GameState.TextLinesRecord.HecateAboutHermes01'))['GameState.TextLinesRecord.HecateAboutHermes01']
        $g1r = (Trio @('hub', 'get', '1', 'TextLinesRecord.HecateAboutHermes01')).reply
        $g2r = (Trio @('hub', 'get', '2', 'TextLinesRecord.HecateAboutHermes01')).reply
        $r9 = CheckRule9 $b '3.3' -HubMode
        $ok = @((Check ($srv -ceq 'true' -and "$g1r" -cmatch 'value=true' -and "$g2r" -cmatch 'value=true') "3.3 HecateAboutHermes01=$srv ($g1r; $g2r)"), $r9[0]) -notcontains $false
        Row '3.3' 'Hub_Main（P2 + UseRecord.HermesUpgrade=1）' 'hub talk 1 NPC_Hecate_01 HecateAboutHermes01 + 推进' "server=$srv G1=$g1r G2=$g2r; $($r9[1])" $ok

        # ---- 3.4 Hub_Main 釜购暗影 WorldUpgradeMixerShadow (CookTime=12) ----
        Note "`n## 3.4 Hub_Main WorldUpgradeMixerShadow (CookTime=12)"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P3a', '--night', 'F_Combat05')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        Set-HubWallets @{ MetaFabric = 3; MetaCardPointsCommon = 30; MemPointsCommon = 30 }
        $b = Baseline
        $buy = Buy-InHub 'WorldUpgradeMixerShadow'
        $cook = Read-State @('GameState.CookStatus[558175].ItemName', 'GameState.CookStatus[558175].TimeRemaining')
        $w1 = Wallets
        $r9 = CheckRule9 $b '3.4' -HubMode
        $ok = @((Check ($cook['GameState.CookStatus[558175].ItemName'] -ceq 'WorldUpgradeMixerShadow' -and $cook['GameState.CookStatus[558175].TimeRemaining'] -ceq '12') "3.4 CookStatus=$($cook['GameState.CookStatus[558175].ItemName'])/$($cook['GameState.CookStatus[558175].TimeRemaining'])"),
            (Check ((WalletAmt $w1 1 'MetaFabric') -eq 0 -and (WalletAmt $w1 2 'MetaFabric') -eq 0) "3.4 both seats paid MetaFabric (1:$(WalletAmt $w1 1 'MetaFabric'), 2:$(WalletAmt $w1 2 'MetaFabric'))"),
            $r9[0]) -notcontains $false
        Row '3.4' 'Hub_Main（P3a，每席 命运布 3、灰 30、灵魂 30）' 'hub buy 1 WorldUpgradeMixerShadow + buy confirm 2' "$($buy.hb); CookStatus=$($cook['GameState.CookStatus[558175].ItemName']):$($cook['GameState.CookStatus[558175].TimeRemaining']); 席1/2 命运布 $(WalletAmt $w1 1 'MetaFabric')/$(WalletAmt $w1 2 'MetaFabric'); $($r9[1])" $ok

        # ---- 3.5 Hub_Main 领取烹饪完成的暗影 (TimeRemaining=0 -> MixerShadow +1 世界库存) ----
        Note "`n## 3.5 Hub_Main collect cooked MixerShadow"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P3a', '--night', 'F_Combat05', '--set', 'GameState.CookStatus[558175].ItemName=WorldUpgradeMixerShadow', '--set', 'GameState.CookStatus[558175].TimeRemaining=0')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        $w0 = Wallets; $sh0 = InvAmt $w0 'MixerShadow'
        $b = Baseline
        $uCook = Trio @('hub', 'use', '1', '558175') -Soft
        $null = Until { (Read-State @('GameState.CookStatus[558175]'))['GameState.CookStatus[558175]'] -ceq 'nil' } 20
        $cookAfter = (Read-State @('GameState.CookStatus[558175]'))['GameState.CookStatus[558175]']
        $w1 = Wallets; $sh1 = InvAmt $w1 'MixerShadow'
        $r9 = CheckRule9 $b '3.5' -HubMode
        $ok = @((Check ($cookAfter -ceq 'nil') "3.5 CookStatus cleared ($cookAfter, use=$($uCook.reply))"),
            (Check ($sh1 -eq ($sh0 + 1)) "3.5 world inventory MixerShadow $sh0 -> $sh1"),
            $r9[0]) -notcontains $false
        Row '3.5' "Hub_Main（P3a + CookStatus[558175]=WorldUpgradeMixerShadow, TimeRemaining=0, MixerShadow=$sh0）" 'trio hub use 1 558175（UseCauldronCookComplete）' "use=$($uCook.reply) CookStatus=$cookAfter 世界库存 MixerShadow $sh0->$sh1; $($r9[1])" $ok

        # ---- 3.5b 局内进新房 CookStatus 倒计时减 1 ----
        Note "`n## 3.5b CookStatus TimeRemaining 1 -> 0 on room transition"
        $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P3a', '--set', 'GameState.CookStatus[558175].ItemName=WorldUpgradeMixerShadow', '--set', 'GameState.CookStatus[558175].TimeRemaining=1')
        $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
        $null = Trio @('state', 'set', 'CurrentRun.CurrentRoom.ChosenRewardType=Boon', 'CurrentRun.CurrentRoom.ForceLootName=ApolloUpgrade')
        $null = Trio @('met', 'ApolloUpgrade')
        $null = Trio @('env', 'clear')
        $null = Claim-RoomRewards
        $b = Baseline
        $next35 = Exit-Vote 'F_Combat02'
        $rem35 = (Read-State @('GameState.CookStatus[558175].TimeRemaining'))['GameState.CookStatus[558175].TimeRemaining']
        $r9 = CheckRule9 $b '3.5b'
        $ok = @((Check ($rem35 -ceq '0') "3.5b CookStatus TimeRemaining 1 -> $rem35 (next=$next35)"), $r9[0]) -notcontains $false
        Row '3.5b' 'F_Combat02（P3a + CookStatus TimeRemaining=1，出口解锁）' '出门投票进新房（GamePhaseTick → CookTimeTick）' "next=$next35 TimeRemaining=$rem35; $($r9[1])" $ok

        # ---- 3.6 Hub_Main 买地表门 WorldUpgradeAltRunDoor -> Hub_PreRun 555784 可用 ----
        Note "`n## 3.6 Hub_Main buy WorldUpgradeAltRunDoor"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P3a', '--night', 'F_Combat05')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        Set-HubWallets @{ PlantFMoly = 3; MixerFBoss = 1 } @{ MixerShadow = 2 }
        $b = Baseline
        $buy = Buy-InHub 'WorldUpgradeAltRunDoor'
        $wu = (Read-State @('GameState.WorldUpgrades.WorldUpgradeAltRunDoor'))['GameState.WorldUpgrades.WorldUpgradeAltRunDoor']
        $w1 = Wallets
        $shAfter = InvAmt $w1 'MixerShadow'
        # 切到 Hub_PreRun 验证 555784 出现、558268 消失
        $null = Trio @('hub', 'switch', '1', 'Hub_PreRun')
        $null = Until { (GuestViewInfo 1).localHub -ceq 'Hub_PreRun' } 25
        $lockedGone = $null -eq (Trio @('hub', 'use', '1', '558268') -Soft)
        $r9 = CheckRule9 $b '3.6' -HubMode
        $ok = @((Check ($wu -ceq 'true') "3.6 WorldUpgradeAltRunDoor=$wu ($($buy.hb))"),
            (Check ((WalletAmt $w1 1 'PlantFMoly') -eq 0 -and (WalletAmt $w1 2 'PlantFMoly') -eq 0 -and (WalletAmt $w1 1 'MixerFBoss') -eq 0 -and (WalletAmt $w1 2 'MixerFBoss') -eq 0) "3.6 both seats paid PlantFMoly & MixerFBoss"),
            (Check ($shAfter -eq 1) "3.6 world inventory MixerShadow 2 -> $shAfter (spent once, D058-1/D061-6)"),
            (Check $lockedGone "3.6 Hub_PreRun locked door 558268 gone"),
            $r9[0]) -notcontains $false
        Row '3.6' 'Hub_Main（P3a，每席 摩利 3/余烬 1，世界库存暗影 2）' 'hub buy 1 WorldUpgradeAltRunDoor + buy confirm 2 → 切 Hub_PreRun' "AltRunDoor=$wu 暗影 2->$shAfter 558268消失=$lockedGone; $($r9[1])" $ok

        # ---- 3.7 & 3.8 Hub_PreRun 地表门 555784 -> N_Opening01（每席加 SurfacePenalty 并每 5s 扣血） ----
        Note "`n## 3.7 & 3.8 Hub_PreRun surface door 555784 -> N_Opening01 + SurfacePenalty"
        $null = Trio @('reset', 'new', 'Hub_PreRun', '--preset', 'P3', '--night', 'F_Combat05')
        $null = Trio @('wait', 'guests=Hub_PreRun', '--timeout', '60')
        $b = Baseline
        $null = Trio @('hub', 'use', '1', '555784')
        $null = Trio @('hub', 'use', '2', '555784')
        $null = Until { (ServerLine 'hubDepart') -cmatch 'state=(done|failed|cancelled)' } 60
        $dl = ServerLine 'hubDepart'
        $room = Field $dl 'room'
        $null = Trio @('wait', "guests=$room", '--timeout', '60')
        # EncounterData_Opening.lua:28-52 OpeningGeneratedN 领开场祝福并清首波后调用 AddTraitToHeroSource(SurfacePenalty)
        $null = Claim-RoomRewards
        $enc37 = (Read-State @('CurrentRun.CurrentRoom.Encounter.Completed'))['CurrentRun.CurrentRoom.Encounter.Completed']
        if ($enc37 -cne 'true') { $null = Trio @('env', 'clear') }
        $null = Until { (TraitText 1) -cmatch 'SurfacePenalty' -and (TraitText 2) -cmatch 'SurfacePenalty' } 15
        $t1 = TraitText 1; $t2 = TraitText 2
        $r9 = CheckRule9 $b '3.7'
        $ok37 = @((Check ($room -ceq 'N_Opening01') "3.7 arrived at $room ($dl)"),
            (Check ($t1 -cmatch 'SurfacePenalty' -and $t2 -cmatch 'SurfacePenalty') "3.7 both seats have SurfacePenalty (1:$t1, 2:$t2)"),
            $r9[0]) -notcontains $false
        Row '3.7' 'Hub_PreRun（P3 地表已开未解咒）' 'trio hub use 1/2 555784（地表出发门）→ N_Opening01 领开场祝福并清首波' "depart=$dl map=$room 席1咒=$($t1 -cmatch 'SurfacePenalty') 席2咒=$($t2 -cmatch 'SurfacePenalty'); $($r9[1])" $ok37

        # 3.8 诅咒扣血与每席累计值（D061-4；N_Opening01 领开场祝福前无怪，可直接关无敌观测每 5 s 诅咒扣血）
        Note "`n## 3.8 SurfacePenalty cumulative damage per seat"
        $null = Trio @('godkeep', 'off'); $null = Trio @('god', 'all', 'off')
        $null = Trio @('hp', '1', 'max'); $null = Trio @('hp', '2', 'max')
        $hp1_0 = HpNum 1; $hp2_0 = HpNum 2
        $b = Baseline
        $ticked = Until { (HpNum 1) -lt $hp1_0 -and (HpNum 2) -lt $hp2_0 } 25
        $hp1_1 = HpNum 1; $hp2_1 = HpNum 2
        $f1 = (Trio @('seatctx', 'fields', '1', 'SurfacePenaltyCumulativeDamage') -Soft).rows -join ' '
        $f2 = (Trio @('seatctx', 'fields', '2', 'SurfacePenaltyCumulativeDamage') -Soft).rows -join ' '
        $r9 = CheckRule9 $b '3.8'
        $ok38 = @((Check $ticked "3.8 both seats took SurfacePenalty damage (1:$hp1_0->$hp1_1, 2:$hp2_0->$hp2_1)"), $r9[0]) -notcontains $false
        Row '3.8' "N_Opening01（3.7 后态，清场关无敌，满血 $hp1_0/$hp2_0）" '轮询地表诅咒每 5 s 扣血与每席累计字段（D061-4）' "席1 HP $hp1_0->$hp1_1 ($f1)，席2 HP $hp2_0->$hp2_1 ($f2); $($r9[1])" $ok38
    }

    # =========================================================================
    # SECTION S4 (4.1 - 4.9)
    # =========================================================================
    Run-Section 's4' {
        $null = Trio @('godkeep', 'off')

        # ---- 4.1 釜购命运之书 WorldUpgradeQuestLog ----
        Note "`n## 4.1 Hub_Main buy WorldUpgradeQuestLog"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P3', '--night', 'F_Combat05', '--set', 'GameState.WorldUpgradesRevealed.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeQuestLog=true')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        Set-HubWallets @{ PlantFMoly = 2; MetaCardPointsCommon = 2; OreFSilver = 1 }
        $b = Baseline
        $buy = Buy-InHub 'WorldUpgradeQuestLog'
        $wu = (Read-State @('GameState.WorldUpgrades.WorldUpgradeQuestLog'))['GameState.WorldUpgrades.WorldUpgradeQuestLog']
        $w1 = Wallets
        $r9 = CheckRule9 $b '4.1' -HubMode
        $ok = @((Check ($wu -ceq 'true') "4.1 WorldUpgradeQuestLog=$wu"),
            (Check ((WalletAmt $w1 1 'OreFSilver') -eq 0 -and (WalletAmt $w1 2 'OreFSilver') -eq 0) '4.1 both seats paid'),
            $r9[0]) -notcontains $false
        Row '4.1' 'Hub_Main（P3，每席 摩利 2/灰 2/银 1）' 'hub buy 1 WorldUpgradeQuestLog + buy confirm 2' "$($buy.hb) WorldUpgradeQuestLog=$wu; $($r9[1])" $ok

        # ---- 4.2 死亡对白 MorosGrantsQuestLog（D085 共享） ----
        Note "`n## 4.2 wipe -> DeathPresentation MorosGrantsQuestLog"
        $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P3', '--set', 'GameState.WorldUpgradesRevealed.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesAdded.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgrades.WorldUpgradeQuestLog=true', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true')
        $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
        $null = Trio @('god', 'all', 'lock'); $null = Trio @('env', 'clear')
        $b = Baseline
        $w = Wipe-WithMoros 'MorosGrantsQuestLog'
        $rec = (Read-State @('GameState.TextLinesRecord.MorosGrantsQuestLog', 'CurrentRun.TextLinesRecord.MorosGrantsQuestLog'))
        $r9 = CheckRule9 $b '4.2' -HubMode
        $ok = @((Check ($rec['GameState.TextLinesRecord.MorosGrantsQuestLog'] -ceq 'true') "4.2 MorosGrantsQuestLog=$($rec['GameState.TextLinesRecord.MorosGrantsQuestLog'])"),
            (Check ($w.seen1 -and $w.seen2) "4.2 both guests saw MorosGrantsQuestLog ($($w.seen1)/$($w.seen2))"),
            $r9[0]) -notcontains $false
        Row '4.2' 'F_Combat02（P3 + WorldUpgradeQuestLog，清场）' '席1 倒地 + 席2 致死 → 推进死亡对白 MorosGrantsQuestLog' "GameState=$($rec['GameState.TextLinesRecord.MorosGrantsQuestLog']) CurrentRun=$($rec['CurrentRun.TextLinesRecord.MorosGrantsQuestLog']) seen=$($w.seen1)/$($w.seen2); $($r9[1])" $ok

        # ---- 4.3 确认 §8 同夜不可看 QuestUnlockMoros + 次夜查看成功 ----
        Note "`n## 4.3 QuestUnlockMoros (§8 same-night refused, next-hub view succeeds)"
        $sameNight = Trio @('questlog', '1', 'view', 'QuestUnlockMoros') -Soft
        $sameRefused = ($null -eq $sameNight) -or ("$($sameNight.rows)" -cmatch 'refused')
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P3', '--night', 'F_Combat05', '--set', 'GameState.WorldUpgradesRevealed.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesAdded.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgrades.WorldUpgradeQuestLog=true', '--set', 'GameState.TextLinesRecord.MorosGrantsQuestLog=true')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        $b = Baseline
        $qv = Trio @('questlog', '1', 'view', 'QuestUnlockMoros')
        $srv = (Read-State @('GameState.QuestsViewed.QuestUnlockMoros'))['GameState.QuestsViewed.QuestUnlockMoros']
        $null = Until { "$((Trio @('hub', 'get', '1', 'QuestsViewed.QuestUnlockMoros') -Soft).reply)" -cmatch 'value=true' -and "$((Trio @('hub', 'get', '2', 'QuestsViewed.QuestUnlockMoros') -Soft).reply)" -cmatch 'value=true' } 30
        $r9 = CheckRule9 $b '4.3' -HubMode
        $ok = @((Check $sameRefused "4.3 §8 same-night QuestUnlockMoros refused=$sameRefused"),
            (Check ($srv -ceq 'true') "4.3 next-hub QuestsViewed.QuestUnlockMoros=$srv"),
            $r9[0]) -notcontains $false
        Row '4.3' '4.2 同夜（验证 §8 不可看）+ 次夜 Hub_Main（CurrentRun 无 MorosGrantsQuestLog）' 'trio questlog 1 view QuestUnlockMoros' "同夜被拒=$sameRefused（§8 证实），次夜 QuestsViewed=$srv; $($r9[1])" $ok

        # ---- 4.4 釜购莫洛斯入驻 WorldUpgradeMorosUnlock ----
        Note "`n## 4.4 Hub_Main buy WorldUpgradeMorosUnlock"
        Set-HubWallets @{ MetaFabric = 3; PlantFNightshade = 1 }
        $b = Baseline
        $buy = Buy-InHub 'WorldUpgradeMorosUnlock'
        $wu = (Read-State @('GameState.WorldUpgrades.WorldUpgradeMorosUnlock'))['GameState.WorldUpgrades.WorldUpgradeMorosUnlock']
        $w1 = Wallets
        $r9 = CheckRule9 $b '4.4' -HubMode
        $ok = @((Check ($wu -ceq 'true') "4.4 WorldUpgradeMorosUnlock=$wu"),
            (Check ((WalletAmt $w1 1 'PlantFNightshade') -eq 0 -and (WalletAmt $w1 2 'PlantFNightshade') -eq 0) '4.4 both seats paid'),
            $r9[0]) -notcontains $false
        Row '4.4' '4.3 后态（QuestsViewed.QuestUnlockMoros=true，每席 命运布 3/颠茄 1）' 'hub buy 1 WorldUpgradeMorosUnlock + buy confirm 2' "$($buy.hb) MorosUnlock=$wu; $($r9[1])" $ok

        # ---- 4.5 死亡对白 MorosSecondAppearance ----
        Note "`n## 4.5 wipe -> DeathPresentation MorosSecondAppearance"
        $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P3', '--set', 'GameState.WorldUpgradesRevealed.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesAdded.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgrades.WorldUpgradeQuestLog=true', '--set', 'GameState.TextLinesRecord.MorosGrantsQuestLog=true', '--set', 'GameState.QuestsViewed.QuestUnlockMoros=true', '--set', 'GameState.WorldUpgradesRevealed.WorldUpgradeMorosUnlock=true', '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeMorosUnlock=true', '--set', 'GameState.WorldUpgradesAdded.WorldUpgradeMorosUnlock=true', '--set', 'GameState.WorldUpgrades.WorldUpgradeMorosUnlock=true', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true')
        $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
        $null = Trio @('god', 'all', 'lock'); $null = Trio @('env', 'clear')
        $b = Baseline
        $w = Wipe-WithMoros 'MorosSecondAppearance'
        $rec = (Read-State @('GameState.TextLinesRecord.MorosSecondAppearance'))['GameState.TextLinesRecord.MorosSecondAppearance']
        $r9 = CheckRule9 $b '4.5' -HubMode
        $ok = @((Check ($rec -ceq 'true') "4.5 MorosSecondAppearance=$rec"),
            (Check ($w.seen1 -and $w.seen2) "4.5 both guests saw MorosSecondAppearance ($($w.seen1)/$($w.seen2))"),
            $r9[0]) -notcontains $false
        Row '4.5' 'F_Combat02（P3 + MorosUnlock，未播 MorosSecondAppearance）' '双席致死 → 推进死亡对白 MorosSecondAppearance' "MorosSecondAppearance=$rec seen=$($w.seen1)/$($w.seen2); $($r9[1])" $ok

        # ---- 4.6 带地表诅咒死亡 -> MorosGrantsSurfacePenaltyCure01 ----
        Note "`n## 4.6 Hub_PreRun (P4a) -> surface door 555784 -> N_Opening01 (cursed) wipe -> MorosGrantsSurfacePenaltyCure01"
        $null = Trio @('reset', 'new', 'Hub_PreRun', '--preset', 'P4a', '--night', 'F_Combat05', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true')
        $null = Trio @('wait', 'guests=Hub_PreRun', '--timeout', '60')
        $null = Trio @('hub', 'use', '1', '555784')
        $null = Trio @('hub', 'use', '2', '555784')
        $null = Until { (ServerLine 'hubDepart') -cmatch 'state=(done|failed|cancelled)' } 60
        $room46 = Field (ServerLine 'hubDepart') 'room'
        $null = Trio @('wait', "guests=$room46", '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        $null = Claim-RoomRewards
        $enc46 = (Read-State @('CurrentRun.CurrentRoom.Encounter.Completed'))['CurrentRun.CurrentRoom.Encounter.Completed']
        if ($enc46 -cne 'true') { $null = Trio @('env', 'clear') }
        $null = Until { (TraitText 1) -cmatch 'SurfacePenalty' -and (TraitText 2) -cmatch 'SurfacePenalty' } 15
        $c1 = (TraitText 1) -cmatch 'SurfacePenalty'; $c2 = (TraitText 2) -cmatch 'SurfacePenalty'
        $b = Baseline
        $w = Wipe-WithMoros 'MorosGrantsSurfacePenaltyCure01'
        $rec = (Read-State @('GameState.TextLinesRecord.MorosGrantsSurfacePenaltyCure01'))['GameState.TextLinesRecord.MorosGrantsSurfacePenaltyCure01']
        $r9 = CheckRule9 $b '4.6' -HubMode
        $ok = @((Check ($c1 -and $c2) "4.6 pre cursed 1=$c1 2=$c2"),
            (Check ($rec -ceq 'true') "4.6 MorosGrantsSurfacePenaltyCure01=$rec"),
            (Check ($w.seen1 -and $w.seen2) "4.6 both guests saw MorosGrantsSurfacePenaltyCure01 ($($w.seen1)/$($w.seen2))"),
            $r9[0]) -notcontains $false
        Row '4.6' "N_Opening01（P4a，两席均带 SurfacePenalty=$c1/$c2）" '双席致死 → 推进 MorosGrantsSurfacePenaltyCure01' "MorosGrantsSurfacePenaltyCure01=$rec seen=$($w.seen1)/$($w.seen2); $($r9[1])" $ok

        # ---- 4.7 T7 采集/花园抽样（地块 558335 收获进收获席钱包） ----
        Note "`n## 4.7 T7 garden harvest sample (plot 558335)"
        $plot = 558335
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P4a', '--night', 'F_Combat05', '--set', 'GameState.WorldUpgradesRevealed.WorldUpgradeGarden=true', '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeGarden=true', '--set', 'GameState.WorldUpgradesAdded.WorldUpgradeGarden=true', '--set', 'GameState.WorldUpgrades.WorldUpgradeGarden=true', '--set', "GameState.GardenPlots[$plot]={}", '--set', "GameState.GardenPlots[$plot].SeedName=SeedMystery", '--set', "GameState.GardenPlots[$plot].OutcomeKey=1", '--set', "GameState.GardenPlots[$plot].ReadyForHarvest=true", '--set', "GameState.GardenPlots[$plot].GrowTimeRemaining=0")
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        $null = Until { "$((Trio @('hub', 'get', '1', "GardenPlots.$plot.ReadyForHarvest") -Soft).reply)" -cmatch 'value=true' } 30
        $w0 = Wallets; $n1_0 = WalletAmt $w0 1 'PlantFNightshade'; $n2_0 = WalletAmt $w0 2 'PlantFNightshade'
        $b = Baseline
        $null = Trio @('hub', 'use', '1', "$plot")
        $null = Until { (WalletAmt (Wallets) 1 'PlantFNightshade') -eq ($n1_0 + 1) } 30
        $w1 = Wallets
        $r9 = CheckRule9 $b '4.7' -HubMode
        $ok = @((Check ((WalletAmt $w1 1 'PlantFNightshade') -eq ($n1_0 + 1) -and (WalletAmt $w1 2 'PlantFNightshade') -eq $n2_0) "4.7 Nightshade 1:$n1_0->$(WalletAmt $w1 1 'PlantFNightshade'), 2:$n2_0->$(WalletAmt $w1 2 'PlantFNightshade')"),
            $r9[0]) -notcontains $false
        Row '4.7' "Hub_Main（P4a + 花园地块 $plot 成熟）" "trio hub use 1 $plot（收获申请进席1 钱包）" "席1 颠茄 $n1_0->$(WalletAmt $w1 1 'PlantFNightshade')，席2 不变 $n2_0; $($r9[1])" $ok

        # ---- 4.8 釜购解咒 WorldUpgradeSurfacePenaltyCure ----
        Note "`n## 4.8 Hub_Main buy WorldUpgradeSurfacePenaltyCure"
        $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P4a', '--night', 'F_Combat05', '--set', 'GameState.TextLinesRecord.MorosGrantsSurfacePenaltyCure01=true', '--set', 'GameState.WorldUpgradesRevealed.WorldUpgradeSurfacePenaltyCure=true', '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeSurfacePenaltyCure=true')
        $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
        Set-HubWallets @{ PlantGLotus = 2; PlantFNightshade = 2; PlantNMoss = 2; PlantChaosThalamus = 2 }
        $b = Baseline
        $buy = Buy-InHub 'WorldUpgradeSurfacePenaltyCure'
        $wu = (Read-State @('GameState.WorldUpgrades.WorldUpgradeSurfacePenaltyCure'))['GameState.WorldUpgrades.WorldUpgradeSurfacePenaltyCure']
        $w1 = Wallets
        $r9 = CheckRule9 $b '4.8' -HubMode
        $ok = @((Check ($wu -ceq 'true') "4.8 WorldUpgradeSurfacePenaltyCure=$wu"),
            (Check ((WalletAmt $w1 1 'PlantChaosThalamus') -eq 0 -and (WalletAmt $w1 2 'PlantChaosThalamus') -eq 0) '4.8 both seats paid'),
            $r9[0]) -notcontains $false
        Row '4.8' 'Hub_Main（P4a + MorosGrantsSurfacePenaltyCure01，每席四材各 2）' 'hub buy 1 WorldUpgradeSurfacePenaltyCure + buy confirm 2' "$($buy.hb) Cure=$wu; $($r9[1])" $ok

        # ---- 4.9 解咒后地表出发无 SurfacePenalty ----
        Note "`n## 4.9 Hub_PreRun (after 4.8 WorldUpgradeSurfacePenaltyCure) -> N_Opening01 no SurfacePenalty"
        $null = Trio @('hub', 'switch', '1', 'Hub_PreRun')
        $null = Trio @('hub', 'switch', '2', 'Hub_PreRun')
        $null = Until { (GuestViewInfo 1).localHub -ceq 'Hub_PreRun' -and (GuestViewInfo 2).localHub -ceq 'Hub_PreRun' } 30
        $b = Baseline
        $null = Trio @('hub', 'use', '1', '555784')
        $null = Trio @('hub', 'use', '2', '555784')
        $null = Until { (ServerLine 'hubDepart') -cmatch 'state=(done|failed|cancelled)' } 60
        $dl = ServerLine 'hubDepart'
        $room = Field $dl 'room'
        $null = Trio @('wait', "guests=$room", '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        $null = Claim-RoomRewards
        $enc49 = (Read-State @('CurrentRun.CurrentRoom.Encounter.Completed'))['CurrentRun.CurrentRoom.Encounter.Completed']
        if ($enc49 -cne 'true') { $null = Trio @('env', 'clear') }
        Start-Sleep -Seconds 3
        $t1 = TraitText 1; $t2 = TraitText 2
        $r9 = CheckRule9 $b '4.9'
        $ok = @((Check ($room -ceq 'N_Opening01') "4.9 map=$room"),
            (Check ($t1 -cnotmatch 'SurfacePenalty' -and $t2 -cnotmatch 'SurfacePenalty') "4.9 no SurfacePenalty on either seat (1:$t1, 2:$t2)"),
            $r9[0]) -notcontains $false
        Row '4.9' '4.8 后态（刚购解咒咒语，双席切至 Hub_PreRun）' 'trio hub use 1/2 555784（地表门）→ N_Opening01 领开场祝福并清首波' "map=$room 席1咒=$($t1 -cmatch 'SurfacePenalty') 席2咒=$($t2 -cmatch 'SurfacePenalty'); $($r9[1])" $ok
    }

    # =========================================================================
    # SECTION S5 (5.1 - 5.11)
    # =========================================================================
    Run-Section 's5' {
        $null = Trio @('godkeep', 'on'); $null = Trio @('god', 'all', 'lock')

        # ---- 5.1 N_Opening01 -> N_PreHub01 -> N_Hub ----
        Note "`n## 5.1 N_Opening01 -> N_PreHub01 -> N_Hub"
        $null = Trio @('reset', 'new', 'N_Opening01', '--preset', 'P4')
        $null = Trio @('wait', 'guests=N_Opening01', '--timeout', '60')
        $b = Baseline
        # N_Opening01 的 OpeningGeneratedN 先 SpawnRoomReward(WaitUntilPickup=true) 领完祝福才刷怪
        $null = Claim-RoomRewards
        $enc51 = (Read-State @('CurrentRun.CurrentRoom.Encounter.Completed'))['CurrentRun.CurrentRoom.Encounter.Completed']
        if ($enc51 -cne 'true') { $null = Trio @('env', 'clear') }
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30') -Soft
        $preHub = Exit-Vote 'N_Opening01'
        # N_PreHub01 的 PreHubGeneratedN 为 1 波战斗房，需清场领奖后出口才解锁
        $null = Trio @('env', 'clear')
        $null = Claim-RoomRewards
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30') -Soft
        $nHub = Exit-Vote $preHub
        $r9 = CheckRule9 $b '5.1'
        $ok = @((Check ($preHub -ceq 'N_PreHub01' -and $nHub -ceq 'N_Hub') "5.1 $preHub -> $nHub"), $r9[0]) -notcontains $false
        Row '5.1' 'reset new N_Opening01 --preset P4，清场领奖' '出门投票两次（N_Opening01 → N_PreHub01 → N_Hub）' "$preHub -> $nHub; $($r9[1])" $ok

        # ---- 5.2 N 侧房灵魂塔 SoulPylon ----
        Note "`n## 5.2 N_Combat01 SoulPylon destroy"
        $null = Trio @('reset', 'new', 'N_Combat01', '--preset', 'P4')
        $null = Trio @('wait', 'guests=N_Combat01', '--timeout', '60')
        $b = Baseline
        $null = Trio @('env', 'clear')
        $null = Claim-RoomRewards
        $v = Read-State @('CurrentRun.SpawnRecord.SoulPylon', 'CurrentRun.CurrentRoom.ExitsUnlocked')
        $r9 = CheckRule9 $b '5.2'
        $ok = @((Check ([int](Num $v['CurrentRun.SpawnRecord.SoulPylon']) -ge 1) "5.2 SpawnRecord.SoulPylon=$($v['CurrentRun.SpawnRecord.SoulPylon'])"),
            (Check ($v['CurrentRun.CurrentRoom.ExitsUnlocked'] -ceq 'true') "5.2 exitsUnlocked=$($v['CurrentRun.CurrentRoom.ExitsUnlocked'])"),
            $r9[0]) -notcontains $false
        Row '5.2' 'reset new N_Combat01 --preset P4' 'trio env clear（含摧毁 SoulPylon）→ 领奖解锁出口' "SpawnRecord.SoulPylon=$($v['CurrentRun.SpawnRecord.SoulPylon']) exitsUnlocked=$($v['CurrentRun.CurrentRoom.ExitsUnlocked']); $($r9[1])" $ok

        # ---- 5.3 N_Hub 6 座灵魂塔 -> EphyraExitBossDoor -> N_PreBoss01 ----
        Note "`n## 5.3 N_Hub SpawnRecord.SoulPylon=6 -> EphyraExitBossDoor -> N_PreBoss01"
        $null = Trio @('reset', 'new', 'N_Hub', '--preset', 'P4', '--set', 'CurrentRun.SpawnRecord.SoulPylon=6')
        $null = Trio @('wait', 'guests=N_Hub', '--timeout', '60')
        # SoulPylon>=6 时原版 HealthFountainN (664734) 运行 HealthFountainNExitCheck 置 BlockExitUntilUsed=true（EventLogic.lua:1832）
        $null = Advance-Until { (ServerLine 'talk') -cmatch 'phase=idle' } 30
        if ((Read-State @('CurrentRun.CurrentRoom.ExitsUnlocked'))['CurrentRun.CurrentRoom.ExitsUnlocked'] -cne 'true') {
            $fRow = @(Rows (Trio @('use', 'list', '1') -Soft) | Where-Object { $_ -cmatch 'handler=UseHealthFountain\b' })[0]
            if ($fRow) {
                $fid = Field $fRow 'id'
                if ($fid) {
                    $null = Trio @('teleport', '1', 'near', "$fid", '120') -Soft
                    $null = Trio @('use', '1', "$fid") -Soft
                }
            }
        }
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        # DoUnlockRoomExits 逐门 wait(0.02) 分配完房间后才置 EphyraExitBossDoor.ReadyToUse=true，需等它出现在 use list
        $null = Until {
            @(Rows (Trio @('use', 'list', '1') -Soft) | Where-Object { $_ -cmatch 'EphyraExitBossDoor|N_PreBoss01' }).Count -gt 0
        } 15
        $b = Baseline
        $useList = Rows (Trio @('use', 'list', '1'))
        $bossDoorRow = @($useList | Where-Object { $_ -cmatch 'EphyraExitBossDoor|N_PreBoss01' })[0]
        $bossDoorId = if ($bossDoorRow) { Field $bossDoorRow 'id' } else { '' }
        $nPreBoss = Exit-Vote 'N_Hub' $bossDoorId
        $r9 = CheckRule9 $b '5.3'
        $ok = @((Check ($nPreBoss -ceq 'N_PreBoss01') "5.3 door=$bossDoorId -> $nPreBoss"), $r9[0]) -notcontains $false
        Row '5.3' "reset new N_Hub --preset P4 --set CurrentRun.SpawnRecord.SoulPylon=6（饮泉解锁后 door=$bossDoorId）" "trio exit 1 start $bossDoorId; trio exit 2 confirm" "map=$nPreBoss; $($r9[1])" $ok

        # ---- 5.4 N_Boss01 波吕斐摩斯 -> N_PostBoss01 -> O_Intro ----
        Note "`n## 5.4 N_Boss01 Polyphemus -> O_Intro"
        $null = Trio @('reset', 'new', 'N_PreBoss01', '--preset', 'P4')
        $null = Trio @('wait', 'guests=N_PreBoss01', '--timeout', '60')
        $null = Trio @('enter', 'N_Boss01')
        $null = Trio @('wait', 'guests=N_Boss01', '--timeout', '60')
        Start-BossFight 'Polyphemus'
        $b = Baseline
        $p2 = Trio @('boss', 'phase', '2', '--unit', 'Polyphemus', '--timeout', '30')
        $null = Push-LastStageWithTalk @{ boss = 'Polyphemus'; line = '' }
        $null = Trio @('boss', 'kill', '--unit', 'Polyphemus', '--timeout', '20')
        $null = Advance-Until { [bool](Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'Polyphemus', '--timeout', '2') -Soft) } 90
        $null = Trio @('wait', 'reward', '--timeout', '30')
        $drop = Run-BossDropBoth 'MixerNBossDrop' 'MixerNBoss'
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        $postN = Exit-Vote 'N_Boss01'
        Unlock-PostBossRoom
        $oIntro = Exit-Vote $postN
        $r9 = CheckRule9 $b '5.4'
        $ok = @((Check $drop.ok "5.4 both seats MixerNBoss +1 (1:$($drop.r1_0)->$($drop.r1_1), 2:$($drop.r2_0)->$($drop.r2_1))"),
            (Check ($postN -ceq 'N_PostBoss01' -and $oIntro -ceq 'O_Intro') "5.4 $postN -> $oIntro"),
            $r9[0]) -notcontains $false
        Row '5.4' 'N_PreBoss01 → enter N_Boss01（P4）' 'boss phase 2 → Push-LastStage → boss kill → 双席领料 → 出门进 O_Intro' "席1 MixerNBoss $($drop.r1_0)->$($drop.r1_1) 席2 $($drop.r2_0)->$($drop.r2_1), $postN -> $oIntro; $($r9[1])" $ok

        # ---- 5.5 O_Combat01 船舵投票 ShipsSteeringWheel (D061-1) ----
        Note "`n## 5.5 O_Combat01 ShipsSteeringWheel vote"
        $null = Trio @('reset', 'new', 'O_Combat01', '--preset', 'P4')
        $null = Trio @('wait', 'guests=O_Combat01', '--timeout', '60')
        # 逐波 env kill-all 至 ShipsSteeringWheel 就绪（勿用 env clear，它会替我们直接点船舵）
        $null = Until {
            $fp = ProfileFile 'server' 'dual-fingerprint.txt'
            if ((Field $fp 'wheel') -cmatch '\A\d+\z') { $true } else { $null = Trio @('env', 'kill-all') -Soft; $false }
        } 45
        $wheelRow = @(Rows (Trio @('use', 'list', '1')) | Where-Object { $_ -cmatch 'kind=vote' })[0]
        $wheelId = if ($wheelRow) { Field $wheelRow 'id' } else { Field (ProfileFile 'server' 'dual-fingerprint.txt') 'wheel' }
        $prevExitId = Field (ServerLine 'exitLast') 'id'
        $b = Baseline
        $null = Trio @('teleport', '1', 'near', "$wheelId", '120') -Soft
        $null = Trio @('use', '1', "$wheelId")
        $null = Trio @('exit', '2', 'confirm')
        $decided = Until { (Field (ServerLine 'exitLast') 'id') -cne $prevExitId } 15
        $spawned = Until { [int](Num (Field (ProfileFile 'server' 'dual-fingerprint.txt') 'enemies')) -gt 0 } 25
        $last = ServerLine 'exitLast'
        $r9 = CheckRule9 $b '5.5'
        $ok = @((Check ($decided -and $last -cmatch 'result=(go|timeout)') "5.5 wheel vote decided ($last)"),
            (Check $spawned "5.5 next encounter stage spawned"),
            $r9[0]) -notcontains $false
        Row '5.5' "O_Combat01（首波清完，船舵 $wheelId 就绪）" "trio use 1 $wheelId; trio exit 2 confirm（D061-1 船舵投票）" "$last; 下一波生成=$spawned; $($r9[1])" $ok

        # ---- 5.6 O_Boss01 厄里斯 -> O_PostBoss01 -> P_Intro ----
        Note "`n## 5.6 O_Boss01 Eris -> P_Intro"
        $null = Trio @('reset', 'new', 'O_PreBoss01', '--preset', 'P4')
        $null = Trio @('wait', 'guests=O_PreBoss01', '--timeout', '60')
        $null = Trio @('enter', 'O_Boss01')
        $null = Trio @('wait', 'guests=O_Boss01', '--timeout', '60')
        Start-BossFight 'Eris'
        $b = Baseline
        $p2 = Trio @('boss', 'phase', '2', '--unit', 'Eris', '--timeout', '30')
        $null = Push-LastStageWithTalk @{ boss = 'Eris'; line = '' }
        $null = Trio @('boss', 'kill', '--unit', 'Eris', '--timeout', '20')
        $null = Advance-Until { [bool](Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'Eris', '--timeout', '2') -Soft) } 90
        $null = Trio @('wait', 'reward', '--timeout', '30')
        $drop = Run-BossDropBoth 'MixerOBossDrop' 'MixerOBoss'
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        $postO = Exit-Vote 'O_Boss01'
        Unlock-PostBossRoom
        $pIntro = Exit-Vote $postO
        $r9 = CheckRule9 $b '5.6'
        $ok = @((Check $drop.ok "5.6 both seats MixerOBoss +1 (1:$($drop.r1_0)->$($drop.r1_1), 2:$($drop.r2_0)->$($drop.r2_1))"),
            (Check ($postO -ceq 'O_PostBoss01' -and $pIntro -ceq 'P_Intro') "5.6 $postO -> $pIntro"),
            $r9[0]) -notcontains $false
        Row '5.6' 'O_PreBoss01 → enter O_Boss01（P4）' 'boss phase 2 → Push-LastStage → boss kill → 双席领料 → 出门进 P_Intro' "席1 MixerOBoss $($drop.r1_0)->$($drop.r1_1) 席2 $($drop.r2_0)->$($drop.r2_1), $postO -> $pIntro; $($r9[1])" $ok

        # ---- 5.7 P_Boss01 普罗米修斯 -> P_PostBoss01 -> Q_Intro ----
        Note "`n## 5.7 P_Boss01 Prometheus -> Q_Intro"
        $null = Trio @('reset', 'new', 'P_PreBoss01', '--preset', 'P4')
        $null = Trio @('wait', 'guests=P_PreBoss01', '--timeout', '60')
        $null = Trio @('enter', 'P_Boss01')
        $null = Trio @('wait', 'guests=P_Boss01', '--timeout', '60')
        Start-BossFight 'Prometheus'
        $b = Baseline
        $p2 = Trio @('boss', 'phase', '2', '--unit', 'Prometheus', '--timeout', '30')
        $null = Push-LastStageWithTalk @{ boss = 'Prometheus'; line = '' }
        $null = Trio @('boss', 'kill', '--unit', 'Prometheus', '--timeout', '20')
        $null = Advance-Until { [bool](Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'Prometheus', '--timeout', '2') -Soft) } 90
        $null = Trio @('wait', 'reward', '--timeout', '30')
        $drop = Run-BossDropBoth 'MixerPBossDrop' 'MixerPBoss'
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        $postP = Exit-Vote 'P_Boss01'
        Unlock-PostBossRoom
        $qIntro = Exit-Vote $postP
        $r9 = CheckRule9 $b '5.7'
        $ok = @((Check $drop.ok "5.7 both seats MixerPBoss +1 (1:$($drop.r1_0)->$($drop.r1_1), 2:$($drop.r2_0)->$($drop.r2_1))"),
            (Check ($postP -ceq 'P_PostBoss01' -and $qIntro -ceq 'Q_Intro') "5.7 $postP -> $qIntro"),
            $r9[0]) -notcontains $false
        Row '5.7' 'P_PreBoss01 → enter P_Boss01（P4）' 'boss phase 2 → Push-LastStage → boss kill → 双席领料 → 出门进 Q_Intro' "席1 MixerPBoss $($drop.r1_0)->$($drop.r1_1) 席2 $($drop.r2_0)->$($drop.r2_1), $postP -> $qIntro; $($r9[1])" $ok

        # ---- 5.8 Q_Boss01 提丰（阶段 + 击杀 + D061-2 双席结算关闭 + 双席虚空镜） ----
        Note "`n## 5.8 Q_Boss01 TyphonHead"
        $null = Trio @('reset', 'new', 'Q_PreBoss01', '--preset', 'P4')
        $null = Trio @('wait', 'guests=Q_PreBoss01', '--timeout', '60')
        $null = Trio @('enter', 'Q_Boss01')
        $null = Trio @('wait', 'guests=Q_Boss01', '--timeout', '60')
        Start-BossFight 'TyphonHead'
        $b = Baseline
        $p2 = Trio @('boss', 'phase', '2', '--unit', 'TyphonHead', '--timeout', '30')
        $null = Push-LastStageWithTalk @{ boss = 'TyphonHead'; line = '' }
        $null = Trio @('boss', 'kill', '--unit', 'TyphonHead', '--timeout', '20')
        # D061-2: OpenRunClearScreen 走 runclear 状态机，双席各自关闭
        $rcOpen = Advance-Until {
            $rc = Trio @('runclear', 'status') -Soft
            $rc -and ((Rows $rc) -join ' ') -cmatch 'phase=open|runClearOpen|active=true|open=true'
        } 90
        $null = Until {
            $null = Trio @('runclear', 'close', '1') -Soft
            $null = Trio @('runclear', 'close', '2') -Soft
            $rc = Trio @('runclear', 'status') -Soft
            $rc -and ("$($rc.rows -join ' ')" -cmatch 'phase=idle')
        } 30
        $null = Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', 'TyphonHead', '--timeout', '60')
        $null = Trio @('wait', 'reward', '--timeout', '30')
        $drop = Run-BossDropBoth 'MixerQBossDrop' 'MixerQBoss'
        $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
        $v = Read-State @('CurrentRun.Cleared', 'GameState.EncountersCompletedCache.BossTyphonHead01', 'GameState.EnemyKills.TyphonHead')
        $r9 = CheckRule9 $b '5.8'
        $ok58 = @((Check ($v['CurrentRun.Cleared'] -ceq 'true') "5.8 Cleared=true"),
            (Check ([int](Num $v['GameState.EncountersCompletedCache.BossTyphonHead01']) -ge 1) "5.8 BossTyphonHead01=$($v['GameState.EncountersCompletedCache.BossTyphonHead01'])"),
            (Check ([int](Num $v['GameState.EnemyKills.TyphonHead']) -ge 1) "5.8 EnemyKills.TyphonHead=$($v['GameState.EnemyKills.TyphonHead'])"),
            (Check $drop.ok "5.8 both seats MixerQBoss +1 (1:$($drop.r1_0)->$($drop.r1_1), 2:$($drop.r2_0)->$($drop.r2_1))"),
            $r9[0]) -notcontains $false
        Row '5.8' 'Q_PreBoss01 → enter Q_Boss01（P4）' 'boss phase 2 → Push-LastStage → boss kill → runclear close 1/2 → 双席领虚空镜' "Cleared=$($v['CurrentRun.Cleared']) TyphonKills=$($v['GameState.EnemyKills.TyphonHead']) 席1 MixerQBoss $($drop.r1_0)->$($drop.r1_1) 席2 $($drop.r2_0)->$($drop.r2_1); $($r9[1])" $ok58

        # ---- 5.9 Q_Boss01 -> Q_PostBoss01 -> Q_Story01 (SetupHeroForEnding) ----
        Note "`n## 5.9 Q_Boss01 -> Q_PostBoss01 -> Q_Story01"
        $null = Trio @('trait', '1', 'add', 'ApolloWeaponBoon', 'Rare') -Soft
        $null = Trio @('trait', '2', 'add', 'ZeusWeaponBoon', 'Rare') -Soft
        $b = Baseline
        $postQ = Exit-Vote 'Q_Boss01'
        Unlock-PostBossRoom
        $qStory = Exit-Vote $postQ
        $t1 = TraitText 1; $t2 = TraitText 2
        $r9 = CheckRule9 $b '5.9'
        $ok59 = @((Check ($postQ -ceq 'Q_PostBoss01' -and $qStory -ceq 'Q_Story01') "5.9 $postQ -> $qStory"),
            (Check ($t1 -cnotmatch 'ApolloWeaponBoon' -and $t2 -cnotmatch 'ZeusWeaponBoon') "5.9 SetupHeroForEnding cleared boons (1:$t1, 2:$t2)"),
            $r9[0]) -notcontains $false
        Row '5.9' '5.8 后态（两席各加祝福）' '出门投票进 Q_PostBoss01 再进 Q_Story01' "$postQ -> $qStory，两席祝福已清（1:$t1, 2:$t2）; $($r9[1])" $ok59

        # ---- 5.10 & 5.11 Q_Story01 宙斯宫殿对白 + EndRunBoon (792347) 回营 ----
        Note "`n## 5.10 & 5.11 Q_Story01 ZeusPalaceFirstMeeting + EndRunBoon -> Hub_Main"
        $null = Trio @('reset', 'new', 'Q_Story01', '--preset', 'P4', '--set', 'GameState.UseRecord.HeraUpgrade=1', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true', '--set', 'CurrentRun.Cleared=true', '--set', 'CurrentRun.RunResult=3')
        $null = Trio @('wait', 'guests=Q_Story01', '--timeout', '60')
        $b = Baseline
        $null = Trio @('teleport', '1', 'near', 'NPC_Zeus_Story_01', '150')
        $null = Trio @('teleport', '2', 'near', 'NPC_Zeus_Story_01', '150')
        $null = Trio @('use', '1', 'NPC_Zeus_Story_01')
        $null = Advance-Until { (Read-State @('GameState.TextLinesRecord.ZeusPalaceFirstMeeting'))['GameState.TextLinesRecord.ZeusPalaceFirstMeeting'] -ceq 'true' -and (ServerLine 'talk') -cmatch 'phase=idle' } 90
        $v = Read-State @('GameState.TextLinesRecord.ZeusPalaceFirstMeeting', 'GameState.UseRecord.NPC_Zeus_Story_01')
        $r9 = CheckRule9 $b '5.10'
        $ok510 = @((Check ($v['GameState.TextLinesRecord.ZeusPalaceFirstMeeting'] -ceq 'true') "5.10 ZeusPalaceFirstMeeting=$($v['GameState.TextLinesRecord.ZeusPalaceFirstMeeting'])"),
            (Check ([int](Num $v['GameState.UseRecord.NPC_Zeus_Story_01']) -ge 1) "5.10 UseRecord.NPC_Zeus_Story_01=$($v['GameState.UseRecord.NPC_Zeus_Story_01'])"),
            $r9[0]) -notcontains $false
        Row '5.10' 'reset new Q_Story01 --preset P4（HeraUpgrade=1，两席传至宙斯旁）' 'use 1 NPC_Zeus_Story_01 + 推进 ZeusPalaceFirstMeeting' "ZeusPalaceFirstMeeting=$($v['GameState.TextLinesRecord.ZeusPalaceFirstMeeting']) UseRecord=$($v['GameState.UseRecord.NPC_Zeus_Story_01']); $($r9[1])" $ok510

        # 5.11 EndRunBoon (792347) -> PalaceBoonExit01 -> KillHero -> Hub_Main
        # 原版与宙斯对话后，须与阿波罗对话触发 ActivatePalaceExitPoint（NPCData.lua:10501）才会 UseableOn(792347)
        $npcs = (Rows (Trio @('npc', 'list'))) -join ' '
        if ($npcs -cmatch 'NPC_Demeter_Story_01') {
            $null = Trio @('teleport', '1', 'near', 'NPC_Demeter_Story_01', '150') -Soft
            $null = Trio @('teleport', '2', 'near', 'NPC_Demeter_Story_01', '150') -Soft
            $null = Trio @('use', '1', 'NPC_Demeter_Story_01') -Soft
            $null = Advance-Until { [int](Num (Read-State @('CurrentRun.CurrentRoom.UseRecord.NPC_Demeter_Story_01'))['CurrentRun.CurrentRoom.UseRecord.NPC_Demeter_Story_01']) -ge 1 -and (ServerLine 'talk') -cmatch 'phase=idle' } 60
        }
        if ($npcs -cmatch 'NPC_Apollo_Story_01') {
            $null = Trio @('teleport', '1', 'near', 'NPC_Apollo_Story_01', '150') -Soft
            $null = Trio @('teleport', '2', 'near', 'NPC_Apollo_Story_01', '150') -Soft
            $null = Trio @('use', '1', 'NPC_Apollo_Story_01') -Soft
            $null = Advance-Until {
                $u792 = @(Rows (Trio @('use', 'list', '1') -Soft) | Where-Object { $_ -cmatch '\bid=792347\b' })
                $u792.Count -gt 0 -and (ServerLine 'talk') -cmatch 'phase=idle'
            } 90
        }
        $b = Baseline
        $null = Trio @('teleport', '1', 'near', '792347', '120') -Soft
        $null = Trio @('use', '1', '792347')
        $backHub = Advance-Until { (ServerLine 'hubLocal') -cmatch 'mode=local' -and (ServerLine 'hubLocal') -cmatch 'map=Hub_Main' } 120
        $null = Until { (GuestViewInfo 1).hubMode -ceq 'local' -and (GuestViewInfo 2).hubMode -ceq 'local' -and (GuestViewInfo 1).localHub -ceq 'Hub_Main' -and (GuestViewInfo 2).localHub -ceq 'Hub_Main' } 120
        $v = Read-State @('map', 'GameState.TextLinesRecord.PalaceBoonExit01', 'GameState.ClearedSurfaceRunsCache')
        $r9 = CheckRule9 $b '5.11' -HubMode
        $ok511 = @((Check ($v['GameState.TextLinesRecord.PalaceBoonExit01'] -ceq 'true') "5.11 PalaceBoonExit01=$($v['GameState.TextLinesRecord.PalaceBoonExit01'])"),
            (Check ($backHub -and $v.map -ceq 'Hub_Main') "5.11 returned to Hub_Main"),
            $r9[0]) -notcontains $false
        Row '5.11' '5.10 后态（ZeusPalaceFirstMeeting 已播，EndRunBoon 792347 可用）' 'trio use 1 792347 → 推进 PalaceBoonExit01 → KillHero 回营' "PalaceBoonExit01=$($v['GameState.TextLinesRecord.PalaceBoonExit01']) map=$($v.map) ClearedSurface=$($v['GameState.ClearedSurfaceRunsCache']); $($r9[1])" $ok511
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
Note 'all S3-S5 checks passed'
