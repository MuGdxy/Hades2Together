# D047 P4 phase 2 live readbacks on the resident trio (docs/seat-context.md §11.8-§11.10).
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner p4 --expect 15m --cmd "& .\tools\seatctx\p4b-live.ps1 -Out <dir>"
#
# Every test is "pre-state (CLI) -> one action -> post-state readback" (docs/testing.md).
#   M   pre: cleared F_Combat02, god lock, both seats hold ManaOverTimeMetaUpgrade (retail
#       ManaRegenSetup, 6 mana/s) and full mana
#       action: trio mana 1 -40 2 -40 (retail ManaDelta per seat, one step: each spend kills that
#       hero's ManaRegenInterval and starts its ManaRegen)
#       post: both seats regenerate (a shared thread name lets only one seat's regen run)
#   T   pre: F_Combat03 with enemies alive (encounter in progress), god off, both full HP
#       action: trio hurt 2 5
#       post: seat 2's Encounter.PlayerTookDamage = true, seat 1's not (lead item 1A)
#   B   pre: the same room, god lock, seat 2's ReverseBurn = true (trio seatfield), seat 1's nil
#       action: trio burn 1 20 2 20 (retail ApplyBurn on two enemies, each in its seat's context)
#       post: seat 1's enemy loses stacks, seat 2's enemy gains (the burn's tick task reads its
#       applier's ReverseBurn; a world value would make both gain) (lead item 4)
#   R1  pre: trio seatfield NumRerolls 1:4 2:1
#       action: trio rerolls 1 -1 2 3 (retail AddRerolls per seat, one step)
#       post: 3 / 4 (a shared count would read 7)
#   R2  after S2's new night: each seat's NumRerolls equals its own hero's
#       GetTotalHeroTraitValue("RerollCount") (RunLogic.lua:489, per seat)
#   S2  pre: a real surface night: reset new N_Opening01 --preset P2 (retail OpeningGeneratedN,
#       whose last event is AddTraitToHeroSource SurfacePenalty), god lock; seat 1 takes the room's
#       boon (the encounter waits for that pickup), neither seat cursed
#       action: env clear (the encounter ends and runs its events)
#       post: both seats hold SurfacePenalty and each seat's curse counts on its own (D061-4)
param([string]$Out = "$env:TEMP\h2t-p4b-live", [string]$Label = 'p4b')
. "$PSScriptRoot\p4-common.ps1"

function Stacks([string]$Line, [int]$Seat) { if ($Line -cmatch "seat$Seat`:enemy=\d+:stacks=([0-9.]+)") { return [double]$Matches[1] } return $null }
function HeroRow($H, [int]$Seat) { if ($Seat -eq 1) { return $H.primary } else { return $H.seat2 } }
function Mana([int]$Seat) { return Num ((Field (HeroRow (Heroes "mana$Seat") $Seat) 'mana') -replace '/.*', '') }
function Holds([int]$Seat, [string]$Trait) { return (Field (HeroRow (Heroes "traits$Seat") $Seat) 'traits') -cmatch "(\A|,)$Trait`:" }

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }

    # ---- M: both seats regenerate mana at once (lead item 2) ----------------------------
    Note "`n## M two seats spend mana in one step`npre: F_Combat02 cleared, god lock, both hold ManaOverTimeMetaUpgrade, mana full"
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('enter', 'F_Combat02')
    $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    $null = Trio @('env', 'clear')
    $null = Trio @('trait', '1', 'add', 'ManaOverTimeMetaUpgrade')
    $null = Trio @('trait', '2', 'add', 'ManaOverTimeMetaUpgrade')
    $deadline = (Get-Date).AddSeconds(20)
    do { Start-Sleep -Milliseconds 500; $m1, $m2 = (Mana 1), (Mana 2) } while ((Get-Date) -lt $deadline -and ($m1 -lt 50 -or $m2 -lt 50))
    Note "M pre: mana $m1/$m2"
    $r = Trio @('mana', '1', '-40', '2', '-40')
    Note "M action: $($r.mana)"
    # Polled (D053/D079): each seat's regen has started once its mana rises above
    # the spend; then until both gained 12 more (timeout only as a guard). The
    # rate is read back from the polled samples, not used to decide when to go on.
    # (two statements: `Num (a), Num (b)` would pass both to the first Num, run p4c-1)
    $s1 = Num ($r.mana -replace '.*seat1:mana=[0-9.]+->([0-9.]+)/.*', '$1')
    $s2 = Num ($r.mana -replace '.*seat2:mana=[0-9.]+->([0-9.]+)/.*', '$1')
    if ($null -eq $s1 -or $null -eq $s2) { Fail "M: cannot read the spend result ($($r.mana))" }
    $deadline = (Get-Date).AddSeconds(10)
    do { $a1, $a2 = (Mana 1), (Mana 2) } while ((Get-Date) -lt $deadline -and ($a1 -le $s1 -or $a2 -le $s2))
    $ta = Get-Date
    Note "M regen started: seat 1 $s1->$a1, seat 2 $s2->$a2"
    if ($a1 -le $s1 -or $a2 -le $s2) { Fail "M: a seat does not regenerate within 10 s (seat 1 $s1->$a1, seat 2 $s2->$a2)" }
    $deadline = (Get-Date).AddSeconds(10)
    do { $b1, $b2 = (Mana 1), (Mana 2) } while ((Get-Date) -lt $deadline -and (($b1 -lt $a1 + 12 -and $b1 -lt 50) -or ($b2 -lt $a2 + 12 -and $b2 -lt 50)))
    $dt = ((Get-Date) - $ta).TotalSeconds
    $rate1, $rate2 = (($b1 - $a1) / $dt), (($b2 - $a2) / $dt)
    Note ("M result: seat 1 {0}->{1}, seat 2 {2}->{3} over {4:N2} s: {5:N1}/s and {6:N1}/s (retail 6/s)" -f $a1, $b1, $a2, $b2, $dt, $rate1, $rate2)
    if ($b1 -lt $a1 + 12 -and $b1 -lt 50) { Fail "M: seat 1 regenerated only $($b1 - $a1) in 10 s" }
    if ($b2 -lt $a2 + 12 -and $b2 -lt 50) { Fail "M: seat 2 regenerated only $($b2 - $a2) in 10 s" }
    CheckGuests 'M post' $null
    $null = Trio @('trait', '1', 'remove', 'ManaOverTimeMetaUpgrade')
    $null = Trio @('trait', '2', 'remove', 'ManaOverTimeMetaUpgrade')

    # ---- T: "took damage this encounter" per seat (lead item 1A) ------------------------
    Note "`n## T seat 2 is hurt during an encounter`npre: F_Combat03, enemies alive, god off, hp max; action: trio hurt 2 5"
    $null = Trio @('enter', 'F_Combat03')
    $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', 'max')
    $pre = SeatField 'Encounter.PlayerTookDamage'
    Note "T pre: took damage 1:$($pre[1]) 2:$($pre[2])"
    $null = Trio @('god', 'all', 'off')
    $r = Trio @('hurt', '2', '5')
    $null = Trio @('god', 'all', 'lock')
    Note "T result: $($r.result)"
    $f = SeatField 'Encounter.PlayerTookDamage'
    Note "T post: took damage 1:$($f[1]) 2:$($f[2])"
    if ($f[2] -cne 'true') { Fail "T: seat 2's Encounter.PlayerTookDamage = $($f[2])" }
    if ($f[1] -ceq 'true' -and $pre[1] -cne 'true') { Fail "T: seat 1 is marked as hurt by seat 2's hit" }
    CheckGuests 'T post' $null

    # ---- B: ReverseBurn per seat (lead item 4) ------------------------------------------
    Note "`n## B burns of two seats`npre: F_Combat03, god lock, seat 2 ReverseBurn=true, seat 1 nil; action: trio burn 1 20 2 20"
    $null = Trio @('seatfield', '2', 'ReverseBurn', 'true')
    $null = Trio @('seatfield', '1', 'ReverseBurn', 'nil')
    $rb = SeatField 'ReverseBurn'
    Note "B pre: ReverseBurn 1:$($rb[1]) 2:$($rb[2])"
    $deadline = (Get-Date).AddSeconds(30)
    $burn = $null
    do {
        try { $burn = Trio @('burn', '1', '20', '2', '20') } catch { Note "B: waiting for two enemies ($($_.Exception.Message))"; Start-Sleep -Seconds 1 }
    } while (!$burn -and (Get-Date) -lt $deadline)
    if (!$burn) { Fail 'B: two live enemies never appeared' } else {
        Note "B action: $($burn.burn)"
        # Polled until both outcomes were seen (D053/D079; the timeout only guards): a
        # growing burn can kill its enemy (run 2), after which it reads 0, so every
        # sample counts.
        $min1, $max2, $samples = 20.0, 0.0, @()
        $deadline = (Get-Date).AddSeconds(10)
        do {
            $read = (Trio @('burn', 'read')).burn
            $s1, $s2 = (Stacks $read 1), (Stacks $read 2)
            $samples += "$s1/$s2"
            if ($null -ne $s1 -and $read -cnotmatch 'seat1:enemy=\d+:stacks=[0-9.]+:dead=true') { $min1 = [math]::Min($min1, $s1) }
            if ($null -ne $s2) { $max2 = [math]::Max($max2, $s2) }
        } while ((Get-Date) -lt $deadline -and !($min1 -lt 20 -and $max2 -gt 20))
        Note "B result: stacks seat 1 / seat 2 per poll: $($samples -join ' ') (both started at 20); last: $read"
        Note "B handlers: $(Line 'seatContextHandlers')"
        if ($min1 -ge 20) { Fail "B: seat 1's burn did not decrease (min $min1)" }
        if ($max2 -le 20) { Fail "B: seat 2's reverse burn did not increase (max $max2)" }
    }
    $null = Trio @('seatfield', '2', 'ReverseBurn', 'nil')
    CheckGuests 'B post' $null

    # ---- R1: reroll counts per seat (perseat handoff, P4 rework) --------------------------
    Note "`n## R1 two seats change their reroll counts in one step`npre: seatfield NumRerolls 1:4 2:1; action: trio rerolls 1 -1 2 3"
    $null = Trio @('seatfield', '1', 'NumRerolls', '4')
    $null = Trio @('seatfield', '2', 'NumRerolls', '1')
    $pre = (Trio @('rerolls', 'read')).rerolls
    Note "R1 pre: $pre"
    $r = (Trio @('rerolls', '1', '-1', '2', '3')).rerolls
    Note "R1 result: $r (a shared count would read 7 for both)"
    if ($r -cnotmatch 'seat1:rerolls=3:' -or $r -cnotmatch 'seat2:rerolls=4:') { Fail "R1: reroll counts are not 3 / 4 ($r)" }

    # ---- S2: the surface opening's curse for every seat (lead, D061-4) --------------------
    Note "`n## S2 surface night: the opening encounter curses every seat`npre: reset new N_Opening01 --preset P2, god lock; action: env clear"
    $null = Trio @('reset', 'new', 'N_Opening01', '--preset', 'P2')
    $null = Trio @('wait', 'barrier=running', '--timeout', '90')
    $null = Trio @('seatctx', 'on')
    $null = Trio @('god', 'all', 'lock')
    $deadline = (Get-Date).AddSeconds(20)
    do { Start-Sleep -Milliseconds 500; $rows = Heroes 'S2 pre' } while ((Get-Date) -lt $deadline -and !$rows.seat2)
    # R2: the new night's reroll count of each seat is its own hero's retail start value
    # (RunLogic.lua:489 for the hero StartNewRun ran as; the seat context for the other seat).
    $read = (Trio @('rerolls', 'read')).rerolls
    Note "R2 new night: $read"
    foreach ($seat in 1, 2) {
        if ($read -cnotmatch "seat$seat`:rerolls=([0-9.]+):total=([0-9.]+)" -or $Matches[1] -ne $Matches[2]) { Fail "R2: seat $seat's reroll count is not its own hero's total ($read)" }
    }
    # The opening encounter's first event is SpawnRoomReward { WaitUntilPickup = true }
    # (EncounterData_Opening.lua:28): it starts once the room's boon is taken.
    $id = (Trio @('wait', 'reward', '--timeout', '30')).value
    $list = Trio @('reward', 'list', '1')
    $god = @((Rows $list) | ForEach-Object { if ($_ -cmatch "\Areward id=$id type=boon name=(\w+)") { $Matches[1] } })[0]
    if ($god) { $null = Trio @('met', $god) }
    $pick = Claim 1 @() @()
    Note "S2 pre: seat 1 took the opening boon ($god -> $pick); the encounter starts"
    $pre1, $pre2 = (Holds 1 'SurfacePenalty'), (Holds 2 'SurfacePenalty')
    Note "S2 pre: cursed 1:$pre1 2:$pre2"
    if ($pre1 -or $pre2) { Fail 'S2 pre: a seat is cursed before the encounter ends' }
    $null = Trio @('env', 'clear')
    $deadline = (Get-Date).AddSeconds(30)
    do { Start-Sleep -Milliseconds 500; $c1, $c2 = (Holds 1 'SurfacePenalty'), (Holds 2 'SurfacePenalty') } while ((Get-Date) -lt $deadline -and !($c1 -and $c2))
    Note "S2 result: cursed 1:$c1 2:$c2 | $(Line 'seatContextCounters')"
    if (!$c1) { Fail 'S2: seat 1 is not cursed (retail grant)' }
    if (!$c2) { Fail 'S2: seat 2 is not cursed (per-seat grant)' }
    $deadline = (Get-Date).AddSeconds(12)
    do { Start-Sleep -Milliseconds 500; $cu = SeatField 'SurfacePenaltyCumulativeDamage' } while ((Get-Date) -lt $deadline -and !((Num $cu[1]) -ge 1 -and (Num $cu[2]) -ge 1))
    Note "S2 curse counts: 1:$($cu[1]) 2:$($cu[2])"
    if (!((Num $cu[1]) -ge 1 -and (Num $cu[2]) -ge 1)) { Fail "S2: a seat's curse does not count ($($cu[1]) / $($cu[2]))" }
    CheckGuests 'S2 post' $null

    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    Note "seatFields: $(Line 'seatFields')"
    $hooks = Line 'hooks'
    Note "hooks: $hooks"
    foreach ($name in 'wait', 'killTaggedThreads', 'SetThreadWait', 'StartEncounterEffects', 'AddTraitToHeroSource') {
        if ($hooks -cnotmatch "(\s|\A)$name=seatContext") { Fail "$name is not hooked by seatContext" }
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
