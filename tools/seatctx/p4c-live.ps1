# Lead 1B live readbacks on the resident trio (docs/seat-context.md §11.14): the reward
# kind of a PerfectClear encounter decided per seat (hack/reward_kinds.lua).
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner p4 --expect 15m --cmd "& .\tools\seatctx\p4c-live.ps1 -Out <dir>"
#
# Every test is "pre-state (CLI) -> one action -> post-state readback" (docs/testing.md).
#   P   pre: F_Combat03 with enemies alive, both seats full HP, god lock; the running encounter
#       ends with retail SpawnPerfectClearRoomReward (trio env perfectclear); seat 2 hurt
#       (god 2 off, trio hurt 2 5): Encounter.PlayerTookDamage 1:nil 2:true
#       action: trio env clear (the encounter completes and runs its events)
#       post: the normal reward spawns (seat 1 earned it); its share record has seat 2's
#       kind RoomRewardConsolationPrize, seat 1's the object's
#   P2  action: trio reward take 2 <id>
#       post: seat 2 healed by the retail consolation prize in its context, holds no new
#       trait; the object stays for seat 1
#   P1  action: seat 1 takes the object (a boon: take + choose)
#       post: seat 1 got the normal reward; the object leaves after both shares
#   A   pre: F_Combat02, both seats hurt, env perfectclear
#       action: trio env clear
#       post: every seat earned the consolation: retail as is (the consolation object)
#   A2  action: trio reward take 1 / take 2
#       post: each seat healed once by its own consolation (D062 one per seat)
param([string]$Out = "$env:TEMP\h2t-p4c-live", [string]$Label = 'p4c')
. "$PSScriptRoot\p4-common.ps1"

$consolation = 'RoomRewardConsolationPrize'
function HeroRow($H, [int]$Seat) { if ($Seat -eq 1) { return $H.primary } else { return $H.seat2 } }
function Traits([int]$Seat) { return [string](Field (HeroRow (Heroes "traits$Seat") $Seat) 'traits') }
# Every status row starting with $Head.
function AllLines([string]$Head) {
    return @((ReadShared "$trioRoot\server\profile\Hades2Together\status.txt") -split "`n" | Where-Object { $_ -cmatch "\A$Head " })
}
# Polls the newest rewardKinds row of SpawnPerfectClearRoomReward that matches $Pattern.
function WaitKinds([string]$Pattern, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $row = @(AllLines 'rewardKinds' | Where-Object { $_ -cmatch 'decision=SpawnPerfectClearRoomReward' -and $_ -cmatch $Pattern })[-1]
        if ($row) { return $row }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    return $null
}
function ShareRow([string]$Id) { return @(AllLines 'share' | Where-Object { $_ -cmatch "object=$Id " })[-1] }
function WaitShare([string]$Id, [string]$Pattern, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { $row = ShareRow $Id; if ($row -cmatch $Pattern) { return $row }; Start-Sleep -Milliseconds 250 } while ((Get-Date) -lt $deadline)
    return $row
}
function WaitHpAbove([int]$Seat, $Before, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { $hp = Hp $Seat; if ($hp -gt $Before) { return $hp }; Start-Sleep -Milliseconds 250 } while ((Get-Date) -lt $deadline)
    return $hp
}
# One seat hurt by an enemy hit while the other stays locked (god <seat> off around trio hurt).
function HurtSeat([int]$Seat) {
    $null = Trio @('god', "$Seat", 'off')
    $r = Trio @('hurt', "$Seat", '5')
    $null = Trio @('god', "$Seat", 'lock')
    return $r.result
}
function PerfectClearRoom([string]$Map, [int[]]$Hurt, [string]$Tag) {
    $null = Trio @('enter', $Map)
    $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', 'max')
    $pc = Trio @('env', 'perfectclear')
    Note "$Tag pre: $($pc.perfectclear)"
    foreach ($seat in $Hurt) { Note "$Tag pre: hurt $seat -> $(HurtSeat $seat)" }
    $f = SeatField 'Encounter.PlayerTookDamage'
    Note "$Tag pre: took damage 1:$($f[1]) 2:$($f[2]); hp $(Hp 1)/$(Hp 2)"
    foreach ($seat in 1, 2) {
        $want = $Hurt -contains $seat
        if (($f[$seat] -ceq 'true') -ne $want) { Fail "$Tag pre: seat $seat took damage = $($f[$seat]), expected $want" }
    }
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('godkeep', 'off')
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }

    # ---- P: seat 2 took damage, seat 1 did not ------------------------------------------
    Note "`n## P PerfectClear reward, seat 2 hurt`npre: F_Combat03, env perfectclear, trio hurt 2 5; action: env clear"
    PerfectClearRoom 'F_Combat03' @(2) 'P'
    $traits2 = Traits 2
    $null = Trio @('env', 'clear')
    $kinds = WaitKinds "kinds=1:\w+,2:$consolation spawned=\w+ object=\d+" 30
    Note "P result: $kinds"
    if (!$kinds -or $kinds -cnotmatch "kinds=1:(\w+),2:$consolation spawned=(\w+) object=(\d+)") { throw "P: no per-seat decision with a normal object ($kinds)" }
    $normal, $spawned, $id = $Matches[1], $Matches[2], $Matches[3]
    if ($normal -ceq $consolation -or $spawned -cne $normal) { Fail "P: the object is $spawned, seat 1's kind $normal (expected the normal reward)" }
    $waited = (Trio @('wait', 'reward', '--timeout', '30')).value
    Note "P: room reward id=$waited (decision object=$id)"
    if ("$waited" -cne $id) { Fail "P: trio wait reward reads $waited, the decision spawned $id" }
    $list2 = Rows (Trio @('reward', 'list', '2'))
    $list1 = Rows (Trio @('reward', 'list', '1'))
    $row2 = @($list2 | Where-Object { $_ -cmatch "\Areward id=$id " })[0]
    $row1 = @($list1 | Where-Object { $_ -cmatch "\Areward id=$id " })[0]
    Note "P list 2: $row2"
    Note "P list 1: $row1"
    if ($row2 -cnotmatch "seatKind=$consolation object=$spawned") { Fail "P: seat 2's row is not its consolation share ($row2)" }
    if (!$row1 -or $row1 -cmatch 'seatKind=') { Fail "P: seat 1's row is not the normal reward ($row1)" }
    CheckGuests 'P post' $null

    # ---- P2: seat 2 takes its share: the consolation prize in its context ---------------
    Note "`n## P2 seat 2 takes its share`naction: trio reward take 2 $id"
    $hp2 = Hp 2
    $hp1 = Hp 1
    $take = Trio @('reward', 'take', '2', $id)
    Note "P2 action: $(@(Rows $take) -join ' | ') $($take.header)"
    $after2 = WaitHpAbove 2 $hp2 10
    Note "P2 result: seat 2 hp $hp2 -> $after2; seat 1 hp $hp1 -> $(Hp 1)"
    if (!($after2 -gt $hp2)) { Fail "P2: seat 2 not healed by the consolation prize ($hp2 -> $after2)" }
    if ((Hp 1) -ne $hp1) { Fail "P2: seat 1's HP changed ($hp1 -> $(Hp 1))" }
    if ((Traits 2) -cne $traits2) { Fail "P2: seat 2 holds new traits ($traits2 -> $(Traits 2))" }
    $share = WaitShare $id "got=2:$consolation" 5
    Note "P2 share: $share"
    if ($share -cnotmatch "kinds=1:$spawned,2:$consolation" -or $share -cnotmatch "got=2:$consolation" -or $share -cnotmatch 'stands=true') {
        Fail "P2: share record ($share)"
    }
    CheckGuests 'P2 post' @{ 1 = (Hp 1); 2 = (Hp 2) }

    # ---- P1: seat 1 takes the normal reward ------------------------------------------------
    Note "`n## P1 seat 1 takes the normal reward"
    if ($row1 -cmatch 'type=boon') {
        $god = Field $row1 'name'
        if ($god) { $null = Trio @('met', $god) }
        $pick = Claim 1 @() @()
        Note "P1 action: seat 1 took $spawned -> $pick"
        $got = "1:$pick"
    } else {
        $take = Trio @('reward', 'take', '1', $id)
        Note "P1 action: $($take.header)"
        $got = "1:$spawned"
    }
    $share = WaitShare $id 'stands=false' 10
    Note "P1 result: $share"
    if ($share -cnotmatch [regex]::Escape("got=2:$consolation,$got")) { Fail "P1: seat 1 did not get $got ($share)" }
    if ($share -cnotmatch 'stands=false') { Fail "P1: the object stands after both shares ($share)" }
    CheckGuests 'P1 post' @{ 1 = (Hp 1); 2 = (Hp 2) }

    # ---- A: both seats took damage: retail as is -------------------------------------------
    Note "`n## A PerfectClear reward, both seats hurt`npre: F_Combat02, env perfectclear, trio hurt 1 5, trio hurt 2 5; action: env clear"
    PerfectClearRoom 'F_Combat02' @(1, 2) 'A'
    $null = Trio @('env', 'clear')
    $kinds = WaitKinds "kinds=1:$consolation,2:$consolation spawned=retail" 30
    Note "A result: $kinds"
    if (!$kinds) { throw 'A: no all-consolation decision' }
    $aid = (Trio @('wait', 'reward', '--timeout', '30')).value
    $arow = @(Rows (Trio @('reward', 'list', '1')) | Where-Object { $_ -cmatch "\Areward id=$aid " })[0]
    Note "A list 1: $arow"
    if ($arow -cnotmatch "type=consumable name=$consolation ") { Fail "A: the room reward is not retail's consolation object ($arow)" }
    foreach ($seat in 1, 2) {
        $before = Hp $seat
        $take = Trio @('reward', 'take', "$seat", "$aid")
        $after = WaitHpAbove $seat $before 10
        Note "A$seat`: $($take.header); seat $seat hp $before -> $after"
        if (!($after -gt $before)) { Fail "A$seat`: seat $seat not healed by its consolation ($before -> $after)" }
    }
    $share = WaitShare "$aid" 'stands=false' 10
    Note "A share: $share"
    if ($share -cnotmatch "got=(1:$consolation,2:$consolation|2:$consolation,1:$consolation)" -or $share -cnotmatch 'stands=false') { Fail "A: share record ($share)" }
    CheckGuests 'A post' @{ 1 = (Hp 1); 2 = (Hp 2) }

    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    $hooks = Line 'hooks'
    Note "hooks: $hooks"
    foreach ($name in 'SpawnPerfectClearRoomReward', 'HandleChallengeLoot') {
        if ($hooks -cnotmatch "(\s|\A)$name=rewardKind") { Fail "$name is not hooked by rewardKind" }
    }
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall checks passed"
