# Lead 1B live readbacks on the resident trio (docs/seat-context.md §11.14): the reward of an
# opened PerfectClear challenge switch decided per seat, its products as per-seat shares
# (hack/reward_kinds.lua). Real content: retail spawns the switch (HandleSecretSpawns), runs
# the challenge encounter and opens it (UseChallengeSwitch -> HandleChallengeLoot).
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner p4 --expect 20m --cmd "& .\tools\seatctx\p4c-live.ps1 -Out <dir>"
#
# Every test is "pre-state (CLI) -> one action -> post-state readback" (docs/testing.md).
#   pre   the challenge-switch incantation unlocked (trio state set WorldUpgradeChallengeSwitchesExtra1),
#         rooms walked with trio enter until BiomeDepth >= 5 (the retail spawn rule), then
#         trio challenge perfectclear + trio loot MaxHealthDrop + trio enter F_Combat03: retail
#         spawns a PerfectClear switch (Pom 3/4, MaxHealth 1/4); seat 1 holds a boon (trio trait
#         1 add ApolloWeaponBoon: a pom levels a held boon); room cleared, seat 1 takes the room's
#         reward (the exits open); seat 1 starts the challenge
#         (trio use 1 <switch>); seat 2 hurt during it (god 2 off, trio hurt 2 5):
#         ChallengeEncounter.PlayerTookDamage 1:nil 2:true; challenge cleared (env clear)
#   O     action: trio use 2 <switch> (seat 2 opens it: retail HandleChallengeLoot in its context)
#         post: retail runs as seat 1 (took no damage): the normal reward spawns; its share has
#         seat 2's kind RoomRewardConsolationPrize, seat 1's the reward's; a LootDrops object (5 %)
#         has no share for seat 2
#   C2    action: trio reward take 2 <reward>
#         post: seat 2 healed by its consolation prize in its context, no new trait; the reward stays
#   C1    action: seat 1 takes the reward (a pom: take + choose)
#         post: seat 1 got it; the object leaves after both shares
param([string]$Out = "$env:TEMP\h2t-p4c-live", [string]$Label = 'p4c')
. "$PSScriptRoot\p4-common.ps1"

$consolation = 'RoomRewardConsolationPrize'
$unlock = 'WorldUpgradeChallengeSwitchesExtra1'
function HeroRow($H, [int]$Seat) { if ($Seat -eq 1) { return $H.primary } else { return $H.seat2 } }
function Traits([int]$Seat) { return [string](Field (HeroRow (Heroes "traits$Seat") $Seat) 'traits') }
# trio state get: the reply is the JSON object of trio.ps1 (a property per path).
function StateValue([string]$Path) {
    $r = Trio @('state', 'get', $Path)
    $v = $r.values.$Path
    if ($null -eq $v) { Note "state get $Path`: $($r | ConvertTo-Json -Compress -Depth 6)" }
    return [string]$v
}
function AllLines([string]$Head) {
    return @((ReadShared "$trioRoot\server\profile\Hades2Together\status.txt") -split "`n" | Where-Object { $_ -cmatch "\A$Head " })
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
function WaitState([string]$Path, [string]$Want, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { $v = StateValue $Path; if ($v -ceq $Want) { return $v }; Start-Sleep -Milliseconds 250 } while ((Get-Date) -lt $deadline)
    return $v
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'lock')
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }

    # ---- pre-state: a PerfectClear challenge switch spawned by retail ---------------------
    Note "`n## pre: a room with a PerfectClear challenge switch (retail HandleSecretSpawns)"
    $null = Trio @('state', 'set', "GameState.WorldUpgradesViewed.$unlock=true", "GameState.WorldUpgradesAdded.$unlock=true", "GameState.WorldUpgrades.$unlock=true")
    $walk = @('F_Combat02', 'F_Combat04', 'F_Combat05', 'F_Combat06', 'F_Combat07', 'F_Combat08')
    $depth = 0
    foreach ($map in $walk) {
        $depth = [int](StateValue 'CurrentRun.BiomeDepthCache')
        if ($depth -ge 5) { break }
        $null = Trio @('enter', $map)
        $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    }
    $depth = [int](StateValue 'CurrentRun.BiomeDepthCache')
    Note "pre: BiomeDepthCache=$depth before the challenge room"
    $null = Trio @('challenge', 'perfectclear')
    $null = Trio @('loot', 'MaxHealthDrop')
    $null = Trio @('enter', 'F_Combat03')
    $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    $switch = StateValue 'CurrentRun.CurrentRoom.ChallengeSwitch.ObjectId'
    $switchName = StateValue 'CurrentRun.CurrentRoom.ChallengeSwitch.Name'
    $rewardType = StateValue 'CurrentRun.CurrentRoom.ChallengeSwitch.RewardType'
    $challengeName = StateValue 'CurrentRun.CurrentRoom.ChallengeEncounter.Name'
    Note "pre: room $(StateValue 'CurrentRun.CurrentRoom.Name') depth $(StateValue 'CurrentRun.BiomeDepthCache') switch=$switch $switchName reward=$rewardType encounter=$challengeName"
    if ($switch -cnotmatch '\A\d+\z' -or $switchName -cnotmatch 'PerfectClear') { throw "pre: no PerfectClear challenge switch in the room (switch=$switch $switchName)" }
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', 'max')
    $null = Trio @('env', 'clear')
    $null = Trio @('trait', '1', 'add', 'ApolloWeaponBoon')
    $roomReward = (Trio @('wait', 'reward', '--timeout', '30')).value
    $taken = Trio @('reward', 'take', '1', "$roomReward")
    Note "pre: seat 1 holds ApolloWeaponBoon; took the room's reward $roomReward ($($taken.header))"
    # Retail DoUnlockRoomExits (RoomLogic.lua:4036-4046) readies the switch after the unlock presentation.
    $armed = WaitState 'CurrentRun.CurrentRoom.ChallengeSwitch.ReadyToUse' 'true' 30
    Note "pre: exits unlocked=$(StateValue 'CurrentRun.CurrentRoom.ExitsUnlocked'), switch ReadyToUse=$armed"
    if ($armed -cne 'true') { throw "pre: the switch is not ready to start (ReadyToUse=$armed)" }
    $use = Trio @('use', '1', $switch)
    Note "pre: seat 1 starts the challenge: $($use.header)"
    $inProgress = WaitState 'CurrentRun.CurrentRoom.ChallengeEncounter.InProgress' 'true' 15
    if ($inProgress -cne 'true') { throw "pre: the challenge did not start (InProgress=$inProgress)" }
    $null = Trio @('god', '2', 'off')
    $hurt = Trio @('hurt', '2', '5')
    $null = Trio @('god', '2', 'lock')
    Note "pre: hurt 2 -> $($hurt.result)"
    $took = SeatField 'ChallengeEncounter.PlayerTookDamage'
    Note "pre: challenge took damage 1:$($took[1]) 2:$($took[2])"
    if ($took[2] -cne 'true') { throw "pre: seat 2's ChallengeEncounter.PlayerTookDamage = $($took[2])" }
    if ($took[1] -ceq 'true') { throw 'pre: seat 1 took damage too' }
    # The challenge's waves spawn over time: clear until retail marks the encounter completed
    # (EndChallengeEncounter then readies the switch). The deadline is only a guard.
    $deadline = (Get-Date).AddSeconds(90)
    do {
        $null = Trio @('env', 'clear')
        $completed = StateValue 'CurrentRun.CurrentRoom.ChallengeEncounter.Completed'
    } while ($completed -cne 'true' -and (Get-Date) -lt $deadline)
    Note "pre: challenge encounter Completed=$completed"
    $ready = WaitState 'CurrentRun.CurrentRoom.ChallengeSwitch.ReadyToUse' 'true' 30
    Note "pre: challenge cleared, switch ReadyToUse=$ready; hp $(Hp 1)/$(Hp 2)"
    if ($ready -cne 'true') { throw "pre: the switch is not ready after the challenge (ReadyToUse=$ready)" }
    CheckGuests 'pre' $null
    $traits2 = Traits 2

    # ---- O: seat 2 (took damage) opens the switch ------------------------------------------
    Note "`n## O seat 2 opens the switch`naction: trio use 2 $switch"
    $open = Trio @('use', '2', $switch)
    Note "O action: $($open.header)"
    $deadline = (Get-Date).AddSeconds(15)
    do { $kinds = @(AllLines 'rewardKinds' | Where-Object { $_ -cmatch "decision=HandleChallengeLoot switch=$switch " })[-1]
        if (!$kinds) { Start-Sleep -Milliseconds 250 } } while (!$kinds -and (Get-Date) -lt $deadline)
    Note "O result: $kinds"
    if ($kinds -cnotmatch "kinds=1:(\w+),2:$consolation drops=1:yes,2:none opener=2 runsAs=1 spawned=(\S+)") { throw "O: no per-seat decision run as seat 1 ($kinds)" }
    $normal, $spawned = $Matches[1], $Matches[2]
    if ($normal -cne $(if ($rewardType -ceq 'MetaCurrency') { 'MetaCurrencyDrop' } else { $rewardType })) { Fail "O: seat 1's kind $normal, the switch's reward $rewardType" }
    if ($spawned -cnotmatch "(\A|,)$normal`:(\d+):(loot|pickup)") { throw "O: the reward $normal is not a share ($spawned)" }
    $id, $shareKind = $Matches[2], $Matches[3]
    Note "O: reward $normal id=$id share=$shareKind; spawned $spawned"
    $share = WaitShare $id "kinds=1:$normal,2:$consolation" 5
    Note "O share: $share"
    if ($share -cnotmatch "kinds=1:$normal,2:$consolation") { Fail "O: share kinds ($share)" }
    foreach ($m in [regex]::Matches($spawned, '(\w+):(\d+):(loot|pickup)')) {
        if ($m.Groups[1].Value -cne $normal) {
            $drop = ShareRow $m.Groups[2].Value
            Note "O drop share: $drop"
            if ($drop -cnotmatch 'kinds=1:\w+,2:none') { Fail "O: drop $($m.Groups[1].Value) has a share for seat 2 ($drop)" }
        }
    }
    $row2 = @(Rows (Trio @('reward', 'list', '2')) | Where-Object { $_ -cmatch "\Areward id=$id " })[0]
    Note "O list 2: $row2"
    if ($row2 -cnotmatch "seatKind=$consolation object=$normal") { Fail "O: seat 2's row is not its consolation share ($row2)" }
    CheckGuests 'O post' $null

    # ---- C2: seat 2 takes its share --------------------------------------------------------
    Note "`n## C2 seat 2 takes its share`naction: trio reward take 2 $id"
    $hp2, $hp1 = (Hp 2), (Hp 1)
    $take = Trio @('reward', 'take', '2', $id)
    Note "C2 action: $($take.header)"
    $after2 = WaitHpAbove 2 $hp2 10
    Note "C2 result: seat 2 hp $hp2 -> $after2; seat 1 hp $hp1 -> $(Hp 1)"
    if (!($after2 -gt $hp2)) { Fail "C2: seat 2 not healed by the consolation prize ($hp2 -> $after2)" }
    if ((Traits 2) -cne $traits2) { Fail "C2: seat 2 holds new traits ($traits2 -> $(Traits 2))" }
    $share = WaitShare $id "got=2:$consolation" 5
    Note "C2 share: $share"
    if ($share -cnotmatch "got=2:$consolation" -or $share -cnotmatch 'stands=true') { Fail "C2: share record ($share)" }
    CheckGuests 'C2 post' @{ 1 = (Hp 1); 2 = (Hp 2) }

    # ---- C1: seat 1 takes the reward -------------------------------------------------------
    Note "`n## C1 seat 1 takes the $normal"
    if ($shareKind -ceq 'loot') {
        $opened = Trio @('reward', 'take', '1', $id)
        Note "C1 action: $($opened.header)"
        $list = Trio @('reward', 'list', '1')
        $pick = @((Rows $list) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })[0]
        if (!$pick) { throw "C1: seat 1 has no $normal option ($(@(Rows $list) -join ' | '))" }
        $chose = Trio @('reward', 'choose', '1', $pick)
        Note "C1 action: $($chose.header)"
        $got = "1:$pick"
    } else {
        $take = Trio @('reward', 'take', '1', $id)
        Note "C1 action: $($take.header)"
        $got = "1:$normal"
    }
    $share = WaitShare $id 'stands=false' 10
    Note "C1 result: $share"
    if ($share -cnotmatch [regex]::Escape("got=2:$consolation,$got")) { Fail "C1: seat 1 did not get $got ($share)" }
    if ($share -cnotmatch 'stands=false') { Fail "C1: the reward stands after both shares ($share)" }
    CheckGuests 'C1 post' @{ 1 = (Hp 1); 2 = (Hp 2) }

    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    $hooks = Line 'hooks'
    foreach ($name in 'HandleChallengeLoot', 'SpawnPerfectClearRoomReward') {
        if ($hooks -cnotmatch "(\s|\A)$name=rewardKind") { Fail "$name is not hooked by rewardKind" }
    }
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    try { $null = Trio @('state', 'set', "GameState.WorldUpgrades.$unlock=nil", "GameState.WorldUpgradesAdded.$unlock=nil", "GameState.WorldUpgradesViewed.$unlock=nil") } catch { Note "unlock clear: $_" }
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall checks passed"
