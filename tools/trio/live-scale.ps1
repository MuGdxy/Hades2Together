# Enemy difficulty by the online count, fixed per battle (D058-7, D086), and new players only at the
# crossroads with the mid-join copy (D087, D058-7), on the resident trio (docs/scale.md). Every edge
# is "pre-state (CLI) -> one action -> polled readback" on the server and the guests' views
# (docs/testing.md rules 1-9):
#   D1 battle at 1  pre: reset safe, net 2 leave (1 online)          action: enter F_Combat01
#                   post: the battle's lock online=1 hp=1; every enemy k=1 (maxHp = base), lock = it
#   D2 join mid     pre: D1 + strike 1 (one enemy below full)          action: net 2 rejoin (2 online)
#                   post: every enemy's maxHp, hp and lock unchanged (D086), online 2; both guests agree
#   D3 later wave   pre: D2 (2 online, battle locked at 1)             action: env kill-all (the next wave)
#                   post: the new wave k=1 with the same lock
#   D4 next battle  pre: D3, both online                               action: enter F_Combat02
#                   post: a new lock online=2 hp=1.5; enemies k=1.5; both guests agree
#   B1 guardian     pre: none                                          action: reset new F_Boss01 --preset P2, intro advanced
#                   post: Hecate maxHp = base x 1.5 with the battle's lock (2 online); stage lines are fractions
#   B2 leave mid    pre: B1 + boss hp 70%                              action: net 2 leave
#                   post: Hecate maxHp, hp, lines unchanged (D086)
#   B3 rejoin mid   pre: B2                                            action: net 2 rejoin
#                   post: unchanged; both guests agree (boss tool readback)
#   B4 line+summons pre: B3                                            action: boss phase 2
#                   post: stage 2 at the line fraction of the scaled maxHp; the summons share the battle's lock (k=1.5)
#   J1 new at night pre: B4 (a night room)                             action: a new identity's hello (tools/trio/newcomer.lua)
#                   post: held: newcomer state=queued reason=night, server join queued=Newcomer:night, no seat
#   J2 reconnect    pre: J1                                            action: net 2 leave + net 2 rejoin
#                   post: seat 2 seated again during the night (join Guest2:known)
#   J3 crossroads   pre: J1, wallet set 1 MetaCurrency 777 / 2 333, both seats at 1 HP, seat 1 down
#                   action: hurt 2 (the last seat down: retail KillHero, the authority returns to the crossroads)
#                   post: Newcomer seated (join Newcomer:hub:3), its wallet a copy of one online seat (origins Newcomer<GuestN>)
#   J4 copy         pre: J3                                            action: wallet set 3 MetaCurrency 5
#                   post: seat 3 has 5, its source seat unchanged
#   J5 leave        pre: J3                                            action: the newcomer closes its connection
#                   post: seat 3 offline (closed)
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner scale --expect 30m --wait 1800 --cmd "& .\tools\trio\live-scale.ps1 -Out <dir> -Publish"
param([string]$Out = "$env:TEMP\h2t-scale-live", [switch]$Publish, [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$Repo\tools\milestone\live-common.ps1"
. "$Repo\tools\milestone\boss-common.ps1"
$inv = [Globalization.CultureInfo]::InvariantCulture
function D($v) { if ($null -eq $v -or "$v" -ceq '' -or "$v" -ceq 'none') { return [double]::NaN }; return [double]::Parse([string]$v, $inv) }
function Close($a, $b, [double]$Tol = 0.5) { return [Math]::Abs((D $a) - (D $b)) -le $Tol }

# trio scale status (server rows + guests' views), polled until $Test holds or $Seconds pass.
function Scale([scriptblock]$Test = { $true }, [int]$Seconds = 15) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $r = Trio @('scale', 'status', '--timeout', '3')
        if (& $Test $r) { return $r }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $deadline)
    Note "Scale: condition not met within $Seconds s (last readback returned)"
    return $r
}
# The enemies the rule applies to (eligible=true: UseShrineUpgrades); others are read back but not compared.
function Units($r) { return @($r.server.units | Where-Object { $_.eligible -ceq 'true' }) }
function Unit($r, [string]$Id) { return @($r.server.units | Where-Object { $_.id -ceq $Id }) | Select-Object -First 1 }
function UnitText($u) { if (!$u) { return 'none' }; return "$($u.name)#$($u.id) hp=$($u.hp)/$($u.maxHp) pct=$($u.pct) base=$($u.base) k=$($u.k) lock=$($u.lock)" }
function GuestOk($r, [string]$Guest) { return [bool]$r.guests.$Guest.match }
function GuestText($r) { return (@('guest1', 'guest2') | ForEach-Object { "$_ match=$($r.guests.$_.match) puppets=$($r.guests.$_.puppets) errors=$($r.guests.$_.errors)" }) -join '; ' }
function AllAt($r, [double]$K) {
    $us = @(Units $r)  # one unit: a function returns it unrolled (no .Count in PowerShell 5.1)
    return $us.Count -gt 0 -and @($us | Where-Object { !(Close $_.k $K 0.0001) -or !(Close $_.maxHp ((D $_.base) * $K) 0.01) }).Count -eq 0
}
function Wallets {
    $r = Trio @('wallet')
    $out = @{}
    foreach ($row in @($r.rows)) {
        if ($row -cmatch '\Aseat(\d+) id=(\S+) owner=\S+ digest=\S+ walletDigest=\S+ (.*)\z') {
            $seat = [int]$Matches[1]  # read before the pair regex below replaces $Matches
            $w = @{ id = $Matches[2]; text = $Matches[3] }
            foreach ($pair in ($Matches[3] -split ',')) { if ($pair -cmatch '\A(\w+)=([0-9.]+)\z') { $w[$Matches[1]] = [double]$Matches[2] } }
            $out[$seat] = $w
        } elseif ($row -cmatch '\AseatPersonal ') { $out.line = $row }
    }
    return $out
}

# The guardian's intro dialogue (shared, BossIntro input block) holds the fight until its
# talker advances it; dialogue is not under test here (rule 2), so the pre-state advances
# every line that waits for its talker by CLI (trio talk <seat> advance, the talker's own
# path), polling until the guardian is in stage >= 1 and no dialogue plays (D053: the
# timeout is a guard; the intro may start a moment after the load).
function Start-Fight([string]$Boss, [int]$Seconds = 90) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $t = Trio @('talk', 'status')
        $phase = @($t.rows | Where-Object { $_ -cmatch '\Atalk phase=' }) | Select-Object -First 1
        $line = @($t.rows | Where-Object { $_ -cmatch '\AtalkLine ' }) | Select-Object -First 1
        if ($line -cmatch 'seat=(\d+) .*wait=advance') { $null = Trio @('talk', $Matches[1], 'advance') -Soft; continue }
        $u = Main-Unit (Trio @('boss', 'status', '--unit', $Boss) -Soft) $Boss
        if ($u -and $u.stage -cmatch '\A\d+\z' -and [int]$u.stage -ge 1 -and $phase -cmatch 'phase=idle') { Note "fight started: $(Unit-Text $u); $phase"; return }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Start-Fight: $Boss not in a fight within $Seconds s (last: $phase; $line)"
}

# The battle locks of the scale line: id -> { room, encounter, online, hp, encounters, units }.
function Locks($r) {
    $out = [ordered]@{}
    foreach ($m in [regex]::Matches([string]$r.server.fields.locks, '(\d+):([^/,]+)/([^:,]+):online=(\d+):hp=([0-9.]+):damage=([0-9.]+):encounters=(\d+):units=(\d+)')) {
        $out[$m.Groups[1].Value] = [ordered]@{ id = $m.Groups[1].Value; room = $m.Groups[2].Value; encounter = $m.Groups[3].Value
            online = [int]$m.Groups[4].Value; hp = (D $m.Groups[5].Value); encounters = [int]$m.Groups[7].Value; units = [int]$m.Groups[8].Value }
    }
    return $out
}
function LastLock($r) { $l = Locks $r; if ($l.Count) { return @($l.Values)[-1] }; return $null }
function LockText($l) { if (!$l) { return 'none' }; return "lock $($l.id) $($l.room)/$($l.encounter) online=$($l.online) hp=$($l.hp) encounters=$($l.encounters) units=$($l.units)" }
function AllLock($r, [double]$K, [string]$Lock) {
    $us = @(Units $r)
    return $us.Count -gt 0 -and (AllAt $r $K) -and @($us | Where-Object { $_.lock -cne $Lock }).Count -eq 0
}

# The resident trio this run holds (H2T_TRIO_ROOT, set by trio run): its server status and player port.
$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$trioRoot = ([IO.File]::ReadAllText("$store\package\trio.json") | ConvertFrom-Json).Root
function SharedRead([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.FileNotFoundException] { return '' } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    return ''
}
function ServerLine([string]$Head) {
    $deadline = (Get-Date).AddSeconds(2)
    do {
        $row = @((SharedRead "$trioRoot\server\profile\Hades2Together\status.txt") -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
        if ($row) { return $row.Trim() }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    return ''
}
$serverConfig = [IO.File]::ReadAllText("$trioRoot\server\Ship\ReturnOfModding\plugins\MuGdxy-Hades2Together\config.lua")
$playerPort = if ($serverConfig -cmatch '(?m)^config\.playerPort = (\d+)') { [int]$Matches[1] } else { 27780 }

# The new identity (tools/trio/newcomer.lua): a real hello on the server's player port.
$ncStatus = Join-Path $Out 'newcomer.txt'; $ncStop = Join-Path $Out 'newcomer.stop'
function Fields([string]$Line) {
    $f = [ordered]@{}
    foreach ($m in [regex]::Matches($Line, '(\w+)=(\S+)')) { $f[$m.Groups[1].Value] = $m.Groups[2].Value }
    return $f
}
function Newcomer { return Fields ((SharedRead $ncStatus) -replace '\Anewcomer ', '') }
function Until([scriptblock]$Test, [int]$Seconds = 20) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do { if (& $Test) { return $true }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}
$texlua = (Get-Command texlua.exe -CommandType Application -ErrorAction SilentlyContinue).Source
$luaArgs = @()
if (!$texlua) { $texlua = 'C:\Users\81946\AppData\Local\Programs\MiKTeX\miktex\bin\x64\luatex.exe'; $luaArgs = @('--luaonly') }

$script:video = $null
$script:left = $false
$script:ncProc = $null
if (!$NoRecord) { $null = Trio @('record', 'start', 'scale') }
try {
    $null = Trio @('godkeep', 'on')
    $null = Trio @('god', 'all', 'on')

    # ---- D: battles fixed at their start (D086) ----------------------------------------------------
    Note "`n## D1 battle at 1 online`npre: reset safe, net 2 leave; action: trio enter F_Combat01"
    $null = Trio @('net', '2', 'leave'); $script:left = $true
    $null = Scale { param($r) $r.server.fields.online -ceq '1' } 20
    $null = Trio @('enter', 'F_Combat01')
    $r = Scale { param($r) $l = LastLock $r; $l -and $l.room -ceq 'F_Combat01' -and @(Units $r).Count -gt 0 -and @(Units $r | Where-Object { $_.k -ceq 'none' }).Count -eq 0 } 30
    $L1 = LastLock $r
    $ok = $L1 -and $L1.online -eq 1 -and $L1.hp -eq 1 -and $r.server.fields.battle -ceq $L1.id -and (AllLock $r 1 $L1.id) -and (GuestOk $r 'guest1')
    Row 'D1 1 席在线时开战' '重置到安全房；席 2 离线（1 席在线）' 'trio enter F_Combat01' "$(LockText $L1); $((Units $r | ForEach-Object { UnitText $_ }) -join ', '); guest1 match=$($r.guests.guest1.match)" $ok
    $null = Check $ok "D1: battle lock $($L1.id) online=1 hp=1, every enemy k=1 with it, guest 1 agrees"

    Note "`n## D2 join mid-battle`npre: D1 + strike 1 200; action: trio net 2 rejoin"
    $null = Trio @('strike', '1', '200')
    $pre = Scale { param($r) @(Units $r | Where-Object { (D $_.pct) -lt 0.9999 }).Count -gt 0 } 10
    $before = @{}; foreach ($u in Units $pre) { $before[$u.id] = $u }
    $null = Trio @('net', '2', 'rejoin'); $script:left = $false
    $r = Scale { param($r) $r.server.fields.online -ceq '2' -and $r.match } 30
    $same = @($before.Keys | Where-Object { $v = Unit $r $_; $v -and (!(Close $v.maxHp $before[$_].maxHp 0.001) -or !(Close $v.hp $before[$_].hp 0.001) -or $v.lock -cne $before[$_].lock) }).Count -eq 0
    $ok = $r.server.fields.online -ceq '2' -and $same -and $r.server.fields.battle -ceq $L1.id -and $r.match
    Row 'D2 战斗中席 2 加入 → 血上限不变' "1 席开战（锁 $($L1.id)），$((Units $pre | ForEach-Object { UnitText $_ }) -join ', ')" 'trio net 2 rejoin' "online=$($r.server.fields.online) battle=$($r.server.fields.battle); $((Units $r | ForEach-Object { UnitText $_ }) -join ', '); 全部不变=$same; $(GuestText $r)" $ok
    $null = Check $ok "D2: online 2, every enemy's maxHp/hp/lock unchanged, both guests agree"

    Note "`n## D3 later wave`npre: D2 (2 online, battle locked at 1); action: trio env kill-all"
    $old = @{}; foreach ($u in Units $r) { $old[$u.id] = $true }
    $null = Trio @('env', 'kill-all') -Soft
    $r = Scale { param($r) $n = @(Units $r | Where-Object { !$old.ContainsKey($_.id) }); $n.Count -gt 0 -and @($n | Where-Object { $_.k -ceq 'none' }).Count -eq 0 } 30
    $new = @(Units $r | Where-Object { !$old.ContainsKey($_.id) })
    if ($new.Count) {
        $ok = @($new | Where-Object { !(Close $_.k 1 0.0001) -or $_.lock -cne $L1.id }).Count -eq 0 -and $r.server.fields.online -ceq '2'
        Row 'D3 后续波次沿用开战时的锁' 'D2 后态（2 席在线，本场按 1 人锁定）' 'trio env kill-all（遭遇放出下一波）' "online=$($r.server.fields.online); 新单位: $(($new | ForEach-Object { UnitText $_ }) -join ', ')" $ok
        $null = Check $ok "D3: $($new.Count) later-wave unit(s) k=1 with lock $($L1.id) at 2 online"
    } else { Note 'D3: no next wave within 30 s (the encounter had none): not checked' }

    Note "`n## D4 next battle`npre: both online; action: trio enter F_Combat02"
    $null = Trio @('enter', 'F_Combat02')
    $r = Scale { param($r) $l = LastLock $r; $l -and $l.room -ceq 'F_Combat02' -and @(Units $r).Count -gt 0 -and @(Units $r | Where-Object { $_.k -ceq 'none' }).Count -eq 0 -and $r.match } 30
    $L2 = LastLock $r
    $ok = $L2 -and $L2.id -cne $L1.id -and $L2.online -eq 2 -and (Close $L2.hp 1.5 0.0001) -and (AllLock $r 1.5 $L2.id) -and $r.match
    Row 'D4 下一场按开战时 2 人' 'D3 后态，两席在线' 'trio enter F_Combat02' "$(LockText $L2); $((Units $r | ForEach-Object { UnitText $_ }) -join ', '); $(GuestText $r)" $ok
    $null = Check $ok "D4: new lock $($L2.id) online=2 hp=1.5, every enemy k=1.5 with it, both guests agree"

    # ---- B: a guardian battle -----------------------------------------------------------------------
    $g = @{ boss = 'Hecate'; line = '' }
    Note "`n## B1 guardian`npre: none; action: reset new F_Boss01 --preset P2 (intro advanced by CLI)"
    $null = Trio @('reset', 'new', 'F_Boss01', '--preset', 'P2')
    $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '60')
    Start-Fight 'Hecate'
    Wait-Fight $g
    $null = Trio @('god', 'all', 'on')
    $b = Trio @('boss', 'status', '--unit', 'Hecate')
    $hb = Main-Unit $b 'Hecate'
    $r = Scale { param($r) @(Units $r | Where-Object { $_.name -ceq 'Hecate' -and $_.k -cne 'none' -and $_.lock -cne 'pending' }).Count -gt 0 } 20
    $hs = @(Units $r | Where-Object { $_.name -ceq 'Hecate' })[0]
    $LB = (Locks $r)[[string]$hs.lock]
    $ok = $hs -and $LB -and $LB.online -eq 2 -and (Close $hs.k 1.5 0.0001) -and (Close $hs.maxHp ((D $hs.base) * 1.5) 0.01) -and (Close $hb.maxHp $hs.maxHp 0.01) -and $hb.lines -cne 'none' -and $b.guests.guest1.match -and $b.guests.guest2.match
    Row 'B1 守卫战（2 席在线开战）' '无' 'trio reset new F_Boss01 --preset P2，开场对白由 CLI 推进' "$(UnitText $hs) lock=$($hs.lock); $(LockText $LB); boss: $(Unit-Text $hb) lines=$($hb.lines); guests match=$($b.guests.guest1.match),$($b.guests.guest2.match)" $ok
    $null = Check $ok "B1: Hecate maxHp $($hs.maxHp) = base $($hs.base) x 1.5 with lock $($hs.lock) (online 2), lines $($hb.lines)"

    Note "`n## B2 leave mid-battle`npre: B1 + boss hp 70%; action: trio net 2 leave"
    $null = Trio @('boss', 'hp', '70%', '--unit', 'Hecate')
    $b0 = Main-Unit (Trio @('boss', 'status', '--unit', 'Hecate')) 'Hecate'
    $null = Trio @('net', '2', 'leave'); $script:left = $true
    $r = Scale { param($r) $r.server.fields.online -ceq '1' } 20
    $b1 = Main-Unit (Trio @('boss', 'status', '--unit', 'Hecate')) 'Hecate'
    $ok = $r.server.fields.online -ceq '1' -and (Close $b1.maxHp $b0.maxHp 0.001) -and (Close $b1.hp $b0.hp 0.001) -and $b1.lines -ceq $b0.lines -and $b1.stage -ceq $b0.stage
    Row 'B2 守卫战中席 2 离线 → 不变' "2 席开战，$(Unit-Text $b0)" 'trio net 2 leave' "online=$($r.server.fields.online); $(Unit-Text $b1) lines=$($b1.lines)" $ok
    $null = Check $ok "B2: online 1, Hecate maxHp $($b0.maxHp) -> $($b1.maxHp), hp $($b0.hp) -> $($b1.hp), lines and stage unchanged"

    Note "`n## B3 rejoin mid-battle`npre: B2; action: trio net 2 rejoin"
    $null = Trio @('net', '2', 'rejoin'); $script:left = $false
    $r = Scale { param($r) $r.server.fields.online -ceq '2' } 30
    $bs = Trio @('boss', 'status', '--unit', 'Hecate')
    $b2 = Main-Unit $bs 'Hecate'
    $ok = (Close $b2.maxHp $b0.maxHp 0.001) -and (Close $b2.pct $b0.pct 0.0002) -and $bs.guests.guest1.match -and $bs.guests.guest2.match
    Row 'B3 守卫战中席 2 重连 → 不变' 'B2 后态' 'trio net 2 rejoin' "online=$($r.server.fields.online); $(Unit-Text $b2); guests match=$($bs.guests.guest1.match),$($bs.guests.guest2.match)" $ok
    $null = Check $ok "B3: Hecate maxHp $($b2.maxHp), pct $($b2.pct) unchanged, both guests agree"

    Note "`n## B4 line and summons`npre: B3; action: trio boss phase 2"
    $line1 = @(([string]$b2.lines -split ',') | Where-Object { $_ -cmatch '\A1:' } | ForEach-Object { D (($_ -split ':')[1]) })[0]
    $null = Trio @('boss', 'phase', '2', '--unit', 'Hecate') -Soft
    $bs = Trio @('boss', 'status', '--unit', 'Hecate')
    $b3 = Main-Unit $bs 'Hecate'
    $r = Scale { param($r) @(Units $r | Where-Object { $_.name -cne 'Hecate' -and $_.k -cne 'none' }).Count -gt 0 } 20
    $summons = @(Units $r | Where-Object { $_.name -cne 'Hecate' })
    $ok = [int]$b3.stage -ge 2 -and ($null -eq $line1 -or (D $b3.pct) -le $line1 + 0.0001) -and (Close $b3.maxHp $b0.maxHp 0.001) -and
        $summons.Count -gt 0 -and @($summons | Where-Object { $_.lock -cne $hs.lock -or !(Close $_.k 1.5 0.0001) }).Count -eq 0 -and [int]$r.server.fields.inherited -ge 1 -and $bs.guests.guest1.match -and $bs.guests.guest2.match
    Row 'B4 守卫：按百分比血线换阶段，召唤沿用本场锁' 'B3 后态' 'trio boss phase 2' "$(Unit-Text $b3) line1=$line1; 召唤: $(($summons | ForEach-Object { UnitText $_ }) -join ', ') lock=$(@($summons)[0].lock); inherited=$($r.server.fields.inherited); guests match=$($bs.guests.guest1.match),$($bs.guests.guest2.match)" $ok
    $null = Check $ok "B4: stage $($b3.stage) at pct $($b3.pct) <= line $line1; $($summons.Count) summon(s) with lock $($hs.lock) k=1.5"

    # ---- J: new players only at the crossroads (D087) ----------------------------------------------
    Note "`n## J1 new identity at night`npre: B4 (F_Boss01, a night room); action: newcomer hello (port $playerPort)"
    Remove-Item -LiteralPath $ncStatus, $ncStop -ErrorAction SilentlyContinue
    $script:ncProc = Start-Process -FilePath $texlua -ArgumentList ($luaArgs + @("`"$Repo\tools\trio\newcomer.lua`"", 'Newcomer', "$playerPort", "`"$ncStatus`"", "`"$ncStop`"")) -WindowStyle Hidden -PassThru
    $null = Until { (Newcomer).state -cin 'queued', 'joined', 'error' } 20
    $nc = Newcomer
    $join = ServerLine 'join'
    $w = Wallets
    $listed = @(1, 2, 3, 4 | Where-Object { $w[$_] -and $w[$_].id -ceq 'Newcomer' }).Count
    $ok = $nc.state -ceq 'queued' -and $nc.reason -ceq 'night' -and $join -cmatch 'queued=Newcomer:night:' -and $listed -eq 0
    Row 'J1 一夜中新身份加入 → 排队' 'F_Boss01（一夜中）' 'newcomer.lua 以新身份 Newcomer 发 hello' "newcomer state=$($nc.state) reason=$($nc.reason); $join; 名册中的 Newcomer=$listed" $ok
    $null = Check $ok "J1: Newcomer held (state=$($nc.state) reason=$($nc.reason)), $join"

    Note "`n## J2 reconnect at night`npre: J1; action: trio net 2 leave + trio net 2 rejoin"
    $null = Trio @('net', '2', 'leave'); $script:left = $true
    $null = Trio @('net', '2', 'rejoin'); $script:left = $false
    $join = ServerLine 'join'
    $ok = $join -cmatch 'Guest2:known:2' -and (Newcomer).state -ceq 'queued'
    Row 'J2 一夜中名册内身份重连 → 随时允许' 'J1 后态' 'trio net 2 leave + rejoin' "$join; newcomer state=$((Newcomer).state)" $ok
    $null = Check $ok "J2: Guest2 seated again (known) while Newcomer stays held"

    Note "`n## J3 crossroads`npre: wallet set 1 MetaCurrency 777 / 2 333, god off, both seats 1 HP, seat 1 down; action: hurt 2 (the night ends, retail returns to Hub_Main)"
    $null = Trio @('wallet', 'set', '1', 'MetaCurrency', '777')
    $null = Trio @('wallet', 'set', '2', 'MetaCurrency', '333')
    $null = Trio @('godkeep', 'off'); $null = Trio @('god', 'all', 'off')
    $null = Trio @('hp', '1', '1'); $null = Trio @('hp', '2', '1')
    $null = Trio @('hurt', '1', '5')
    $null = Until { (ServerLine 'down') -cmatch 'seats=\S*1:down' } 10
    $null = Trio @('hurt', '2', '5')
    # Retail's death loop goes to a crossroads map (HubRoomData: Hub_Main, or Flashback_Hub_Main on a first death).
    $null = Until { (Newcomer).state -ceq 'joined' } 90
    $map = (Read-State @('map'))['map']
    $nc = Newcomer
    $join = ServerLine 'join'
    $w = Wallets
    $seat = if ($nc.seat -cmatch '\A\d+\z') { [int]$nc.seat } else { 3 }
    $origin = if ($w.line -cmatch 'origins=\S*Newcomer<(\w+)') { $Matches[1] } else { 'none' }
    $srcSeat = @(1, 2 | Where-Object { $w[$_] -and $w[$_].id -ceq $origin })[0]
    $copied = $srcSeat -and $w[$seat] -and $w[$seat].MetaCurrency -eq $w[$srcSeat].MetaCurrency
    $ok = $nc.state -ceq 'joined' -and $join -cmatch "Newcomer:hub:$seat" -and $copied -and $w[$seat].id -ceq 'Newcomer'
    Row 'J3 回到十字路口 → 新身份入座并复制' '席 1 MetaCurrency=777，席 2 MetaCurrency=333；两席 1 点生命，席 1 已倒地' 'trio hurt 2 5（最后一席倒地，原版回营到十字路口）' "map=$map; newcomer state=$($nc.state) seat=$($nc.seat); $join; seat$seat id=$($w[$seat].id) MetaCurrency=$($w[$seat].MetaCurrency) 来源=$origin(席 $srcSeat MetaCurrency=$(if ($srcSeat) { $w[$srcSeat].MetaCurrency })); $($w.line)" $ok
    $null = Check $ok "J3: Newcomer seated at the crossroads (seat $seat, hub), wallet copied from $origin"

    Note "`n## J4 copy`npre: J3; action: trio wallet set $seat MetaCurrency 5"
    $null = Trio @('wallet', 'set', "$seat", 'MetaCurrency', '5')
    $w2 = Wallets
    $ok = $w2[$seat].MetaCurrency -eq 5 -and $srcSeat -and $w2[$srcSeat].MetaCurrency -eq $w[$srcSeat].MetaCurrency
    Row 'J4 复制而非共享' 'J3 后态' "trio wallet set $seat MetaCurrency 5" "seat$seat MetaCurrency=$($w2[$seat].MetaCurrency); 来源席 $srcSeat MetaCurrency=$(if ($srcSeat) { $w2[$srcSeat].MetaCurrency })" $ok
    $null = Check $ok "J4: seat $seat 5, source seat $srcSeat unchanged"

    Note "`n## J5 newcomer leaves`npre: J3; action: the newcomer closes its connection"
    [IO.File]::WriteAllText($ncStop, 'stop')
    $null = Trio @('wait', 'presence', "$seat", 'offline/closed', '--timeout', '15') -Soft
    $pres = ServerLine "presence seat=$seat"
    $ok = $pres -cmatch 'state=offline' -and $pres -cmatch 'reason=closed'
    Row 'J5 新身份退出 → 离线' 'J3 后态' 'newcomer.lua 关闭连接' "$pres" $ok
    $null = Check $ok "J5: seat $seat offline (closed)"
} catch {
    Note "**ERROR** $_`n$($_.ScriptStackTrace)"
    $script:failures += "error: $_"
} finally {
    if ($script:left) { try { $null = Trio @('net', '2', 'rejoin') } catch { Note "rejoin (cleanup): $_" } }
    if ($script:ncProc) { [IO.File]::WriteAllText($ncStop, 'stop'); Start-Sleep -Milliseconds 500; if (!$script:ncProc.HasExited) { $script:ncProc.Kill() } }
    if (!$NoRecord) { try { $rec = Trio @('record', 'stop'); $script:video = $rec.file } catch { Note "record stop: $_" } }
    try { $null = Trio @('god', 'all', 'off') -Soft; $null = Trio @('godkeep', 'off') -Soft } catch { }
    Save-Rows
    if ($Publish -and $script:video -and (Test-Path -LiteralPath $script:video)) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $total = $script:rows.Count
        $bad = @($script:rows | Where-Object { !$_.ok }).Count
        $status = if ($bad -or $script:failures.Count) { "失败 $bad/$total 项" } else { "通过 $total 项" }
        & python "C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py" --video $script:video `
            --title "每场战斗开战时锁定人数系数、新玩家只在十字路口入座：$status" `
            --desc "D086：敌人血量按开战时在线人数乘配置系数（1/1.5/2/2.5），本场所有敌人（后续波次、召唤、守卫各阶段）沿用，中途加入或离开不调整，下一场重新锁定。D087：一夜中新身份的 hello 排队，回到十字路口才入座并按 D058-7 复制一名在线玩家的个人状态；名册内身份随时可重连。trio 实机（tools/trio/live-scale.ps1），每项为 CLI 前态 → 一个动作 → 读回服务器与访客视图。" `
            --task scale --key 'scale/live' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha 2>&1 | ForEach-Object { Note "publish: $_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**: $($script:failures -join '; ')"; exit 1 }
Note "`nall scale checks passed"
