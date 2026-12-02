# Enemy difficulty by the online count (D058-7, docs/scale.md) and the mid-join copy of
# personal state on the resident trio. Every edge is "pre-state (CLI) -> one action ->
# polled readback" on the server and the guests' views (docs/testing.md rules 1-9):
#   A1 enter      pre: reset safe, 2 online                 action: enter F_Combat01
#                 post: every enemy maxHp = retail MaxHealth (base) x 1.5, hp = maxHp; both guests hold the same mhp
#   A2 drop       pre: A1 + strike 1 (one enemy below full)  action: net 2 leave
#                 post: online 1, the same enemies maxHp = base x 1.0, health percentage unchanged; guest 1 agrees
#   A3 join       pre: A2                                     action: net 2 rejoin
#                 post: online 2, maxHp = base x 1.5 again, percentage unchanged; both guests agree
#   A4 spawn at 1 pre: net 2 leave (online 1)                 action: env kill-all (the encounter's next wave)
#                 post: the units set up now carry k=1 (maxHp = base); then rejoin -> 1.5 (A5)
#   B1 guardian   pre: none                                   action: reset new F_Boss01 --preset P2, intro dialogue advanced by CLI, fight started
#                 post: Hecate maxHp = base x 1.5 (2 online); stage lines are fractions; guests agree
#   B2 drop       pre: B1 + boss hp 70%                       action: net 2 leave
#                 post: maxHp = base, pct and lines and stage unchanged
#   B3 join       pre: B2                                     action: net 2 rejoin
#                 post: maxHp = base x 1.5, pct unchanged; guests agree (boss tool readback)
#   B4 line       pre: B3                                     action: boss phase 2 (retail Damage over the first line)
#                 post: stage 2, hp at or under the line fraction of the scaled maxHp; guests agree
#   C1 mid-join   pre: B4, wallet set 1 MetaCurrency 777, set 2 MetaCurrency 333   action: player add Newcomer (seat 3, no client)
#                 post: seat 3 identity Newcomer copied one online player (origins Newcomer<GuestN>, the same wallet);
#                       online 3 -> the guardian maxHp = base x 2.0, pct unchanged
#   C2 copy       pre: C1                                     action: wallet set 3 MetaCurrency 5
#                 post: seat 3 has 5, the source seat unchanged (a copy, not shared)
#   C3 offline    pre: C1 (3 online)                          action: player remove Newcomer (offline message, D080)
#                 post: seat 3 offline, online 2 -> maxHp = base x 1.5, pct unchanged
#                 (a console seat has no stream, so the heartbeat timeout never applies to it: gap=none)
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
function UnitText($u) { if (!$u) { return 'none' }; return "$($u.name)#$($u.id) hp=$($u.hp)/$($u.maxHp) pct=$($u.pct) base=$($u.base) k=$($u.k)" }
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

$script:video = $null
$script:seat3 = $false
$script:left = $false
if (!$NoRecord) { $null = Trio @('record', 'start', 'scale') }
try {
    $null = Trio @('godkeep', 'on')
    $null = Trio @('god', 'all', 'on')

    # ---- A: enemies of a combat room -------------------------------------------------------------
    Note "`n## A1 enter`npre: reset safe, both seats online; action: trio enter F_Combat01"
    $null = Trio @('enter', 'F_Combat01')
    $r = Scale { param($r) @(Units $r).Count -gt 0 -and $r.server.fields.online -ceq '2' -and $r.match } 30
    $ok = $r.server.fields.online -ceq '2' -and (AllAt $r 1.5) -and @(Units $r | Where-Object { !(Close $_.hp $_.maxHp) }).Count -eq 0 -and $r.match
    Row 'A1 进战斗房（2 席在线）' '重置到安全房，两席在线' 'trio enter F_Combat01' "$($r.server.line); $((Units $r | ForEach-Object { UnitText $_ }) -join ', '); $(GuestText $r)" $ok
    $null = Check $ok 'A1: every enemy maxHp = base x 1.5 at full health, both guests hold the same mhp'

    Note "`n## A2 drop`npre: A1 + strike 1 200 (one enemy below full health); action: trio net 2 leave"
    $null = Trio @('strike', '1', '200')
    $pre = Scale { param($r) @(Units $r | Where-Object { (D $_.pct) -lt 0.9999 }).Count -gt 0 } 10
    $x = @(Units $pre | Where-Object { (D $_.pct) -lt 0.9999 }) | Select-Object -First 1
    if (!$x) { $x = @(Units $pre)[0] }
    $before = @{}
    foreach ($u in Units $pre) { $before[$u.id] = $u }
    $null = Trio @('net', '2', 'leave'); $script:left = $true
    $r = Scale { param($r) $r.server.fields.online -ceq '1' -and (AllAt $r 1.0) -and (GuestOk $r 'guest1') } 20
    $u = Unit $r $x.id
    $pctSame = @($before.Keys | Where-Object { $v = Unit $r $_; $v -and !(Close $v.pct $before[$_].pct 0.0002) }).Count -eq 0
    $ok = $r.server.fields.online -ceq '1' -and (AllAt $r 1.0) -and $u -and (Close $u.maxHp ((D $x.maxHp) / 1.5) 0.01) -and $pctSame -and (GuestOk $r 'guest1')
    Row 'A2 席 2 离线 → 在场敌人按比例缩回' "2 席在线，$(UnitText $x)" 'trio net 2 leave' "$($r.server.line); $(UnitText $u); 全部百分比不变=$pctSame; guest1 match=$($r.guests.guest1.match)" $ok
    $null = Check $ok "A2: online 1, $($x.name)#$($x.id) maxHp $($x.maxHp) -> $($u.maxHp) (= base), percentages unchanged, guest 1 agrees"

    Note "`n## A3 join`npre: A2; action: trio net 2 rejoin"
    $mid = $r
    $null = Trio @('net', '2', 'rejoin'); $script:left = $false
    $r = Scale { param($r) $r.server.fields.online -ceq '2' -and (AllAt $r 1.5) -and $r.match } 30
    $u = Unit $r $x.id
    $pctSame = @(Units $mid | Where-Object { $v = Unit $r $_.id; $v -and !(Close $v.pct $_.pct 0.0002) }).Count -eq 0
    $ok = $r.server.fields.online -ceq '2' -and (AllAt $r 1.5) -and $u -and (Close $u.maxHp $x.maxHp 0.01) -and $pctSame -and $r.match
    Row 'A3 席 2 重连 → 在场敌人按比例放大' '1 席在线（A2 后态）' 'trio net 2 rejoin' "$($r.server.line); $(UnitText $u); 百分比不变=$pctSame; $(GuestText $r)" $ok
    $null = Check $ok "A3: online 2, $($x.name)#$($x.id) maxHp back to $($u.maxHp), percentages unchanged, both guests agree"

    Note "`n## A4 spawn at 1 online`npre: net 2 leave (online 1); action: trio env kill-all (the encounter's next wave is set up at 1 online)"
    $null = Trio @('net', '2', 'leave'); $script:left = $true
    $null = Scale { param($r) $r.server.fields.online -ceq '1' } 20
    $old = @{}
    foreach ($u in Units (Scale)) { $old[$u.id] = $true }
    $null = Trio @('env', 'kill-all') -Soft
    # A unit still in retail SetupUnit (spawn presentation) has no factor yet: poll until every new unit has one.
    $r = Scale { param($r) $n = @(Units $r | Where-Object { !$old.ContainsKey($_.id) }); $n.Count -gt 0 -and @($n | Where-Object { $_.k -ceq 'none' }).Count -eq 0 } 30
    $new = @(Units $r | Where-Object { !$old.ContainsKey($_.id) })
    if ($new.Count) {
        $ok = @($new | Where-Object { !(Close $_.k 1 0.0001) -or !(Close $_.maxHp $_.base 0.01) }).Count -eq 0
        Row 'A4 1 席在线时生成的敌人' '席 2 离线，第一波仍在' 'trio env kill-all（遭遇放出下一波）' "$($r.server.line); 新单位: $(($new | ForEach-Object { UnitText $_ }) -join ', ')" $ok
        $null = Check $ok "A4: $($new.Count) unit(s) set up at 1 online carry k=1, maxHp = base"
        $null = Trio @('net', '2', 'rejoin'); $script:left = $false
        $r = Scale { param($r) $r.server.fields.online -ceq '2' -and (AllAt $r 1.5) -and $r.match } 30
        $ok = (AllAt $r 1.5) -and $r.match
        Row 'A5 席 2 重连 → 新一波放大' 'A4 后态' 'trio net 2 rejoin' "$($r.server.line); $((Units $r | ForEach-Object { UnitText $_ }) -join ', '); $(GuestText $r)" $ok
        $null = Check $ok 'A5: units set up at 1 online go to k=1.5 on the rejoin, both guests agree'
    } else {
        Note "A4: no next wave after kill-all within 30 s (the encounter had none): not checked"
        $null = Trio @('net', '2', 'rejoin'); $script:left = $false
    }

    # ---- B: a guardian -----------------------------------------------------------------------------
    $g = @{ boss = 'Hecate'; line = '' }
    Note "`n## B1 guardian`npre: none; action: reset new F_Boss01 --preset P2 (the fight starts)"
    $null = Trio @('reset', 'new', 'F_Boss01', '--preset', 'P2')
    $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '60')
    Start-Fight 'Hecate'
    Wait-Fight $g
    $null = Trio @('god', 'all', 'on')
    $b = Trio @('boss', 'status', '--unit', 'Hecate')
    $hb = Main-Unit $b 'Hecate'
    $r = Scale { param($r) @(Units $r | Where-Object { $_.name -ceq 'Hecate' }).Count -gt 0 } 20
    $hs = @(Units $r | Where-Object { $_.name -ceq 'Hecate' })[0]
    $lines0 = $hb.lines
    $ok = $r.server.fields.online -ceq '2' -and $hs -and (Close $hs.k 1.5 0.0001) -and (Close $hs.maxHp ((D $hs.base) * 1.5) 0.01) -and (Close $hb.maxHp $hs.maxHp 0.01) -and $hb.lines -cne 'none' -and $b.guests.guest1.match -and $b.guests.guest2.match
    Row 'B1 守卫房（2 席在线）' '无' 'trio reset new F_Boss01 --preset P2，战斗开始' "$(UnitText $hs); boss: $(Unit-Text $hb) lines=$lines0; guests match=$($b.guests.guest1.match),$($b.guests.guest2.match)" $ok
    $null = Check $ok "B1: Hecate maxHp $($hs.maxHp) = base $($hs.base) x 1.5, lines $lines0, both guests agree"

    Note "`n## B2 drop`npre: B1 + boss hp 70%; action: trio net 2 leave"
    $null = Trio @('boss', 'hp', '70%', '--unit', 'Hecate')
    $b0 = Main-Unit (Trio @('boss', 'status', '--unit', 'Hecate')) 'Hecate'
    $null = Trio @('net', '2', 'leave'); $script:left = $true
    $r = Scale { param($r) $r.server.fields.online -ceq '1' -and (AllAt $r 1.0) } 20
    $b1 = Main-Unit (Trio @('boss', 'status', '--unit', 'Hecate')) 'Hecate'
    $ok = (Close $b1.maxHp ((D $b0.maxHp) / 1.5) 0.01) -and (Close $b1.pct $b0.pct 0.0002) -and $b1.lines -ceq $b0.lines -and $b1.stage -ceq $b0.stage
    Row 'B2 守卫：席 2 离线' "2 席在线，$(Unit-Text $b0)" 'trio net 2 leave' "$($r.server.line); $(Unit-Text $b1) lines=$($b1.lines)" $ok
    $null = Check $ok "B2: Hecate maxHp $($b0.maxHp) -> $($b1.maxHp), pct $($b0.pct) -> $($b1.pct), lines and stage unchanged"

    Note "`n## B3 join`npre: B2; action: trio net 2 rejoin"
    $null = Trio @('net', '2', 'rejoin'); $script:left = $false
    $r = Scale { param($r) $r.server.fields.online -ceq '2' -and (AllAt $r 1.5) } 30
    $bs = Trio @('boss', 'status', '--unit', 'Hecate')
    $b2 = Main-Unit $bs 'Hecate'
    $ok = (Close $b2.maxHp $b0.maxHp 0.01) -and (Close $b2.pct $b0.pct 0.0002) -and $b2.lines -ceq $b0.lines -and $bs.guests.guest1.match -and $bs.guests.guest2.match
    Row 'B3 守卫：席 2 重连' 'B2 后态' 'trio net 2 rejoin' "$($r.server.line); $(Unit-Text $b2); guests match=$($bs.guests.guest1.match),$($bs.guests.guest2.match)" $ok
    $null = Check $ok "B3: Hecate maxHp back to $($b2.maxHp), pct $($b2.pct), both guests agree"

    Note "`n## B4 line`npre: B3 (2 online, scaled); action: trio boss phase 2"
    $line1 = @(([string]$b2.lines -split ',') | Where-Object { $_ -cmatch '\A1:' } | ForEach-Object { D (($_ -split ':')[1]) })[0]
    $null = Trio @('boss', 'phase', '2', '--unit', 'Hecate') -Soft
    $bs = Trio @('boss', 'status', '--unit', 'Hecate')
    $b3 = Main-Unit $bs 'Hecate'
    $ok = [int]$b3.stage -ge 2 -and ($null -eq $line1 -or (D $b3.pct) -le $line1 + 0.0001) -and (Close $b3.maxHp $b0.maxHp 0.01) -and $bs.guests.guest1.match -and $bs.guests.guest2.match
    Row 'B4 守卫：按百分比血线换阶段' 'B3 后态（血量已放大）' 'trio boss phase 2' "$(Unit-Text $b3) line1=$line1; guests match=$($bs.guests.guest1.match),$($bs.guests.guest2.match)" $ok
    $null = Check $ok "B4: stage $($b3.stage), pct $($b3.pct) <= line $line1 of the scaled maxHp $($b3.maxHp)"

    # ---- C: mid-join copy (D058-7) -----------------------------------------------------------------
    Note "`n## C1 mid-join`npre: wallet set 1 MetaCurrency 777, wallet set 2 MetaCurrency 333; action: trio player add Newcomer"
    $null = Trio @('wallet', 'set', '1', 'MetaCurrency', '777')
    $null = Trio @('wallet', 'set', '2', 'MetaCurrency', '333')
    $w0 = Wallets
    $hb0 = Main-Unit (Trio @('boss', 'status', '--unit', 'Hecate')) 'Hecate'
    $join = Trio @('player', 'add', 'Newcomer'); $script:seat3 = $true
    $seat = if ([string]$join.header -cmatch '\AOK \w+ (\d+) Newcomer') { [int]$Matches[1] } else { 3 }
    $w1 = Wallets
    $r = Scale { param($r) $r.server.fields.online -ceq '3' } 5
    $hb1 = Main-Unit (Trio @('boss', 'status', '--unit', 'Hecate')) 'Hecate'
    $origin = if ($w1.line -cmatch 'origins=\S*Newcomer<(\w+)') { $Matches[1] } else { 'none' }
    $srcSeat = @(1, 2 | Where-Object { $w1[$_] -and $w1[$_].id -ceq $origin })[0]
    $copied = $srcSeat -and $w1[$seat] -and $w1[$seat].MetaCurrency -eq $w0[$srcSeat].MetaCurrency
    $scaled = $r.server.fields.online -ceq '3' -and (Close $hb1.maxHp ((D $hb0.maxHp) / 1.5 * 2.0) 0.01) -and (Close $hb1.pct $hb0.pct 0.0002)
    $ok = $copied -and $w1[$seat].id -ceq 'Newcomer' -and $scaled
    Row 'C1 中途加入：新身份复制一名在线玩家' "席 1 MetaCurrency=777，席 2 MetaCurrency=333；$(Unit-Text $hb0)" 'trio player add Newcomer（席 3，无客户端）' "$($join.header); seat$seat id=$($w1[$seat].id) MetaCurrency=$($w1[$seat].MetaCurrency) 来源=$origin(席 $srcSeat); $($w1.line); $($r.server.line); $(Unit-Text $hb1)" $ok
    $null = Check $ok "C1: Newcomer (seat $seat) copied $origin (seat $srcSeat, MetaCurrency $($w1[$seat].MetaCurrency)); online 3 -> Hecate maxHp $($hb0.maxHp) -> $($hb1.maxHp), pct kept"

    Note "`n## C2 copy`npre: C1; action: trio wallet set $seat MetaCurrency 5"
    $null = Trio @('wallet', 'set', "$seat", 'MetaCurrency', '5')
    $w2 = Wallets
    $ok = $w2[$seat].MetaCurrency -eq 5 -and $srcSeat -and $w2[$srcSeat].MetaCurrency -eq $w0[$srcSeat].MetaCurrency
    Row 'C2 复制而非共享' 'C1 后态' "trio wallet set $seat MetaCurrency 5" "seat$seat MetaCurrency=$($w2[$seat].MetaCurrency); 来源席 $srcSeat MetaCurrency=$(if ($srcSeat) { $w2[$srcSeat].MetaCurrency })" $ok
    $null = Check $ok "C2: seat $seat 5, source seat $srcSeat unchanged"

    Note "`n## C3 offline`npre: C1 (3 online); action: trio player remove Newcomer (offline message, D080: offline at once)"
    $null = Trio @('player', 'remove', 'Newcomer'); $script:seat3 = $false
    $null = Trio @('wait', 'presence', "$seat", 'offline/offline-msg', '--timeout', '10') -Soft
    $r = Scale { param($r) $r.server.fields.online -ceq '2' } 20
    $hb2 = Main-Unit (Trio @('boss', 'status', '--unit', 'Hecate')) 'Hecate'
    $ok = $r.server.fields.online -ceq '2' -and (Close $hb2.maxHp $hb0.maxHp 0.01) -and (Close $hb2.pct $hb1.pct 0.0002)
    Row 'C3 席 3 离线 → 回到 2 席系数' "C1 后态，3 席在线，$(Unit-Text $hb1)" 'trio player remove Newcomer（离线消息，D080）' "$($r.server.line); $(Unit-Text $hb2)" $ok
    $null = Check $ok "C3: online 2, Hecate maxHp $($hb1.maxHp) -> $($hb2.maxHp), pct kept"
} catch {
    Note "**ERROR** $_`n$($_.ScriptStackTrace)"
    $script:failures += "error: $_"
} finally {
    if ($script:left) { try { $null = Trio @('net', '2', 'rejoin') } catch { Note "rejoin (cleanup): $_" } }
    if ($script:seat3) { try { $null = Trio @('player', 'remove', 'Newcomer') -Soft } catch { Note "player remove (cleanup): $_" } }
    if (!$NoRecord) { try { $rec = Trio @('record', 'stop'); $script:video = $rec.file } catch { Note "record stop: $_" } }
    try { $null = Trio @('god', 'all', 'off') -Soft; $null = Trio @('godkeep', 'off') -Soft } catch { }
    Save-Rows
    if ($Publish -and $script:video -and (Test-Path -LiteralPath $script:video)) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $total = $script:rows.Count
        $bad = @($script:rows | Where-Object { !$_.ok }).Count
        $status = if ($bad -or $script:failures.Count) { "失败 $bad/$total 项" } else { "通过 $total 项" }
        & python "C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py" --video $script:video `
            --title "按人数缩放敌人血量与中途加入复制：$status" `
            --desc "D058-7：敌人与守卫的血量按在线人数乘配置系数（1/1.5/2/2.5），在原版 SetupUnit 算完后乘；人数变化时在场敌人按比例调整、血量百分比不变，守卫阶段血线是百分比。中途加入的新身份复制一名在线玩家的个人状态。trio 实机（tools/trio/live-scale.ps1），每项为 CLI 前态 → 一个动作 → 读回服务器与访客视图。" `
            --task scale --key 'scale/live' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha 2>&1 | ForEach-Object { Note "publish: $_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**: $($script:failures -join '; ')"; exit 1 }
Note "`nall scale checks passed"
