# D047 P3 live readbacks on the resident trio: no host seat (docs/seat-context.md §10).
# Run inside the lock (reload of this checkout, reset safe first):
#   .\tools\h2t.ps1 trio run --owner p3 --expect 25m --wait 900 --cmd "& .\tools\seatctx\p3-live.ps1 -Out <dir>"
#
# Every test is "pre-state (CLI or checkpoint) -> one action -> post-state
# readback" (D035); waits poll state with a timeout (D053). Symmetry: the same
# action on seat 1 and on seat 2 from the same kind of pre-state, results
# compared side by side.
#   R1/R2  claim       pre: Apollo room, Apollo met, env clear (reward up); action: that seat takes and chooses
#   H1/H2  hurt        pre: room with enemies, god lock; action: trio hurt <seat> 20
#   X1/X2  exit start  pre: exits unlocked; action: trio exit <seat> start (then cancel)
#   M1/M2  move        pre: both seats standing; action: trio input <seat> 1 0 0.6
#   L      seat 1 leaves (no reconnect)  pre: both seats in a cleared combat room with a reward up
#          action: trio net 1 leave; readback: server ticks on, representative 2,
#          seat 2 still moves, claims and leaves the room (exit vote alone), seat 1 rejoins after.
param([string]$Out = "$env:TEMP\h2t-p3-live", [string]$Label = 'p3')
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\p2-common.ps1"

$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$trioRoot = ([IO.File]::ReadAllText("$store\package\trio.json") | ConvertFrom-Json).Root
# The game rewrites status.txt several times a second: open it shared and retry a busy read.
function ServerStatus {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open("$trioRoot\server\profile\Hades2Together\status.txt", 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    throw 'server status.txt stayed busy for 1 s'
}
# The bodies line (dev/status.lua): one field per seat, the same for every seat.
function Body([int]$Seat) {
    $line = @((ServerStatus) -split "`n" | Where-Object { $_ -cmatch '\Abodies ' })[0]
    if ($line -cmatch "(?:\A|\s)$Seat`:(\S+):(\S+) id=(\d+):x=(-?\d+):y=(-?\d+)") {
        return [ordered]@{ name = $Matches[1]; input = $Matches[2]; id = $Matches[3]; x = [int]$Matches[4]; y = [int]$Matches[5]; line = $line }
    }
    return [ordered]@{ line = $line }
}
# Guest-side presentation (docs/testing.md rule 9): each guest's view-status.txt
# (config.diagnostics): puppets drawn and viewGuard errors.
function GuestView([int]$Seat) {
    $path = "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt"
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete')
            try { $text = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
            break
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    $p = @($text -split "`n" | Where-Object { $_ -cmatch '\Apuppets ' })[0]
    $v = @($text -split "`n" | Where-Object { $_ -cmatch '\AviewGuard ' })[0]
    return [ordered]@{ puppets = [int](Field $p 'count'); errors = [int](Field $v 'errors') }
}
function CheckGuests([string]$Tag) {
    foreach ($seat in 1, 2) {
        $v = GuestView $seat
        $delta = $v.errors - $script:guestErrors0[$seat]
        Note "guest $seat view $Tag`: puppets=$($v.puppets) viewGuardErrors+$delta"
        if ($v.puppets -le 0) { Fail "$Tag`: guest $seat draws no puppet" }
        if ($delta -ne 0) { Fail "$Tag`: guest $seat viewGuard errors +$delta" }
    }
}
function Line([string]$Head) { return @((ServerStatus) -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0] }
function SeatRow($H, [int]$Seat) { if ($Seat -eq 1) { return $H.primary } else { return $H.seat2 } }
function Count([string]$Row) { $t = Field $Row 'traits'; if (!$t -or $t -ceq 'none') { return 0 } else { return @($t -split ',').Count } }
$mirror = [ordered]@{}
# Starts an exit vote from a seat's own client and polls the server's own
# readback (exitLast with a new id) for its result; a refused start (the
# doors' ReadyToUse comes after the retail unlock presentation, later than
# the room's ExitsUnlocked) is logged with its reason and sent again.
function StartVote([int]$Seat) {
    $prev = Field (Line 'exitLast') 'id'
    $deadline = (Get-Date).AddSeconds(25)
    do {
        $null = Trio @('exit', "$Seat", 'start')
        $until = (Get-Date).AddSeconds(4)
        do { Start-Sleep -Milliseconds 200; $last = Line 'exitLast' } while ((Get-Date) -lt $until -and (Field $last 'id') -ceq $prev)
        Note "exit start seat $Seat`: $(Line "exitRequest seat=$Seat") | $(Line 'exitVote')"
    } while ((Field $last 'id') -ceq $prev -and (Get-Date) -lt $deadline)
    if ((Field $last 'id') -ceq $prev) { Fail "seat $Seat could not start an exit vote within 25 s" }
    return $last
}
# After a vote went through the door: poll until its destination room arrived
# (exitLast arrived=<room>#<inst>), then until that room's barrier runs. A
# test `enter` during the door's LeaveRoom would race the retail transition.
function WaitArrived {
    $deadline = (Get-Date).AddSeconds(60)
    do { Start-Sleep -Milliseconds 200; $last = Line 'exitLast' } while ((Get-Date) -lt $deadline -and (Field $last 'arrived') -ceq 'none')
    if ((Field $last 'arrived') -ceq 'none') { Fail "the vote's destination room did not arrive within 60 s ($last)" }
    $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    return Field $last 'arrived'
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('godkeep', 'on')
    Note "stockSeat/representative at start: $(Line 'seatContextSeats') | $(Line 'seatContext')"
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }

    # ---- R1/R2: the same claim on seat 1 and on seat 2 ------------------------------
    $rooms = @{ 1 = 'F_Combat02'; 2 = 'F_Combat03' }
    foreach ($seat in 1, 2) {
        $other = 3 - $seat
        Note "`n## R$seat seat $seat claims an Apollo boon first`npre: loot ApolloUpgrade + enter $($rooms[$seat]), Apollo met, env clear (reward on the floor)"
        $null = Trio @('loot', 'ApolloUpgrade')
        $null = Trio @('enter', $rooms[$seat])
        $null = Trio @('wait', 'barrier=running', '--timeout', '30')
        $met = Trio @('met', 'ApolloUpgrade')
        if ($met.met -cnotmatch 'eligible=0 ') { Fail "R$seat pre: Apollo pickup dialogue still eligible ($($met.met))" }
        $null = Trio @('env', 'clear')
        $pre = Heroes "R$seat pre"
        $pick = Claim $seat @('ApolloWeaponBoon', 'ApolloSpecialBoon') @()
        $door = Trio @('wait', 'door=unlocked', '--timeout', '15')
        $post = Heroes "R$seat post"
        $otherList = Trio @('reward', 'list', "$other")
        $otherShare = @((Rows $otherList) | Where-Object { $_ -cmatch "share=seat$other .*state=available" }).Count -gt 0
        $grew = (Count (SeatRow $post $seat)) - (Count (SeatRow $pre $seat))
        $otherGrew = (Count (SeatRow $post $other)) - (Count (SeatRow $pre $other))
        $mirror["R$seat"] = "claimer+$grew other+$otherGrew doorUnlocked=$([bool]$door) otherShareAvailable=$otherShare"
        Note "R$seat result: $($mirror["R$seat"]) (chose $pick)"
        if ($grew -ne 1 -or $otherGrew -ne 0) { Fail "R$seat`: claimer +$grew, other +$otherGrew (expected +1/+0)" }
        if (!$otherShare) { Fail "R$seat`: seat $other's share is not available after seat $seat claimed first" }
        if ((SeatRow $post $seat) -cnotmatch $pick) { Fail "R$seat`: seat $seat does not hold $pick" }
        CheckGuests "R$seat post"

        # ---- X: exit vote started by this seat; the other seat stays silent ------------
        # (trio's test config exitVoteSeconds=1: the vote times out, D039 rule 5 gathers
        # every online hero at the door and the stock door use runs).
        Note "`n## X$seat seat $seat starts the exit vote, seat $other silent`npre: exits unlocked (R$seat post), every offered door leads to F_Combat01 (trio door: retail rolls a random destination, which in a CLI-built run can have no eligible encounter)"
        $null = Trio @('door', 'F_Combat01')
        $last = StartVote $seat
        Note "X$seat exitLast: $last"
        $initiator = Field $last 'initiator'
        Note "X$seat arrived: $(WaitArrived)"
        $mirror["X$seat"] = "initiator=$initiator result=$(Field $last 'result') teleported=$((Field $last 'teleport') -cmatch '1:.*2:')"
        if ($initiator -cne "$seat") { Fail "X$seat`: initiator $initiator, expected $seat" }
    }

    # ---- H1/H2: the same hit on each seat (room with enemies) -----------------------
    $null = Trio @('loot', 'none')
    $null = Trio @('enter', 'F_Combat04')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    foreach ($seat in 1, 2) {
        Note "`n## H$seat seat $seat is hurt`npre: F_Combat04 with enemies, god lock"
        $null = Trio @('god', 'all', 'lock')
        $r = Trio @('hurt', "$seat", '20')
        $mirror["H$seat"] = "before=$(Field $r.result 'before') after=$(Field $r.result 'after') frame=$(Field $r.result 'frame')"
        Note "H$seat result: $($r.result)"
        if ($r.result -cnotmatch 'frame=true') { Fail "H$seat`: no invulnerability frame ($($r.result))" }
    }

    # ---- M1/M2: the same move on each seat -------------------------------------------
    foreach ($seat in 1, 2) {
        Note "`n## M$seat seat $seat moves right`npre: standing in F_Combat04"
        $before = Body $seat
        $null = Trio @('input', "$seat", '1', '0', '0.6')
        $deadline = (Get-Date).AddSeconds(6)
        do { Start-Sleep -Milliseconds 200; $after = Body $seat } while ((Get-Date) -lt $deadline -and !($after.x -ge $before.x + 60))
        $dx = $after.x - $before.x
        $mirror["M$seat"] = "moved=$([bool]($dx -ge 60))"
        Note "M$seat dx=$dx (x $($before.x) -> $($after.x)); input=$($after.input)"
        if ($dx -lt 60) { Fail "M$seat`: seat $seat did not move right (dx=$dx)" }
    }

    Note "`n## symmetry table"
    foreach ($pair in @('R', 'X', 'H', 'M')) {
        $a = $mirror["${pair}1"] -replace 'claimer\+1 other\+0', 'claim-ok'; $b = $mirror["${pair}2"] -replace 'claimer\+1 other\+0', 'claim-ok'
        $a = $a -replace 'initiator=1', 'initiator=self'; $b = $b -replace 'initiator=2', 'initiator=self'
        Note "| $pair | seat 1: $($mirror["${pair}1"]) | seat 2: $($mirror["${pair}2"]) | mirrored=$($a -ceq $b) |"
        if ($a -cne $b) { Fail "$pair not mirrored: $a vs $b" }
    }

    # ---- L: seat 1 leaves and stays away ---------------------------------------------
    Note "`n## L seat 1 disconnects (no reconnect)`npre: both seats in F_Combat05, Apollo reward on the floor (loot + enter + met + env clear)"
    $null = Trio @('loot', 'ApolloUpgrade')
    $null = Trio @('enter', 'F_Combat05')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $null = Trio @('env', 'clear')
    $null = Trio @('wait', 'reward', '--timeout', '30')
    $tick0 = Field (Line 'net seat=2') 'tick'
    $left = Trio @('net', '1', 'leave')
    Note "L action: $($left.reply)"
    $ctx = Line 'seatContext'
    $seats = Line 'seatContextSeats'
    Note "L readback: $ctx | $seats | $((Body 2).line)"
    if ((Field $ctx 'repSeat') -cne '2') { Fail "L: representative is $(Field $ctx 'repSeat'), expected 2" }
    if ($seats -cnotmatch 'online=2 ') { Fail "L: online seats not just 2 ($seats)" }
    $deadline = (Get-Date).AddSeconds(5)
    do { Start-Sleep -Milliseconds 200; $tick1 = Field (Line 'net seat=2') 'tick' } while ((Get-Date) -lt $deadline -and [int]$tick1 -le [int]$tick0 + 10)
    Note "L server ticks: $tick0 -> $tick1"
    if ([int]$tick1 -le [int]$tick0 + 10) { Fail "L: server tick did not advance ($tick0 -> $tick1)" }
    # Seat 2 moves.
    $before = Body 2
    $null = Trio @('input', '2', '-1', '0', '0.6')
    $deadline = (Get-Date).AddSeconds(6)
    do { Start-Sleep -Milliseconds 200; $after = Body 2 } while ((Get-Date) -lt $deadline -and !($after.x -le $before.x - 60))
    Note "L seat 2 move dx=$($after.x - $before.x)"
    if ($after.x -gt $before.x - 60) { Fail "L: seat 2 did not move while seat 1 is away" }
    # Seat 2 claims (and its claim unlocks the exits).
    $preL = Heroes 'L claim pre'
    $pick = Claim 2 @('ApolloWeaponBoon', 'ApolloSpecialBoon') @()
    $null = Trio @('wait', 'door=unlocked', '--timeout', '15')
    $postL = Heroes 'L claim post'
    if ((Count $postL.seat2) -ne (Count $preL.seat2) + 1) { Fail "L: seat 2 claim did not grant ($($postL.seat2))" }
    # Seat 2 alone starts the exit vote: it is the only online seat, so it goes at once.
    # The trio's safe state sets GameState.IllegalConversationModification, which makes
    # retail RequestSave return before SaveCheckpoint (RunLogic.lua:2717-2723): cleared
    # here, so this room change's retail save (LeaveRoom -> RequestSave, RoomLogic.lua:4403)
    # reaches the save guard while seat 2 is online.
    $null = Trio @('state', 'set', 'GameState.IllegalConversationModification=false')
    $save0 = [int](Field (Body 2).line 'refused')
    $null = Trio @('door', 'F_Combat01')
    $go = StartVote 2
    Note "L exitLast: $go"
    if ((Field $go 'result') -cne 'go') { Fail "L: seat 2 alone did not go at once ($go)" }
    $arrived = WaitArrived
    $room = (Trio @('net', '2')).room
    Note "L arrived: $arrived"
    Note "L seat 2 left the room alone: exit=go, now in $room"
    if ($room -ceq 'F_Combat05') { Fail 'L: the room did not change after seat 2 exit vote' }
    $saveLine = (Body 2).line -replace '.*(saveGuard .*)', '$1'
    Note "L save guard after the room change: $saveLine"
    if ([int](Field $saveLine 'refused') -le $save0 -or $saveLine -cnotmatch 'reason=seats-online_seats=2') {
        Fail "L: the retail room-change save did not reach the save guard ($saveLine)"
    }
    # Seat 2's unit is bound again in the new room (it spawns next to the
    # retail unit, whose seat is offline): poll for it, then the representative.
    $deadline = (Get-Date).AddSeconds(20)
    do {
        Start-Sleep -Milliseconds 250
        $ctx2 = Line 'seatContext'; $seats2 = Line 'seatContextSeats'
    } while ((Get-Date) -lt $deadline -and ((Field $ctx2 'repSeat') -cne '2' -or $seats2 -cnotmatch 'seats=\S*2:'))
    Note "L after room change: $ctx2 | $seats2 | $(Line 'seatContextSetup') | $((Body 2).line)"
    if ((Field $ctx2 'repSeat') -cne '2') { Fail "L: representative after the room change is $(Field $ctx2 'repSeat')" }
    $before = Body 2
    $null = Trio @('input', '2', '1', '0', '0.6')
    $deadline = (Get-Date).AddSeconds(6)
    do { Start-Sleep -Milliseconds 200; $after = Body 2 } while ((Get-Date) -lt $deadline -and !($after.x -ge $before.x + 60))
    Note "L seat 2 moves in the new room: dx=$($after.x - $before.x)"
    if ($after.x -lt $before.x + 60) { Fail 'L: seat 2 did not move in the new room while seat 1 is away' }
    $rejoin = Trio @('net', '1', 'rejoin')
    $ctx3 = Line 'seatContext'
    Note "L rejoin: $($rejoin.reply) | $ctx3"

    CheckGuests 'end'
    $null = Trio @('godkeep', 'off')
    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    Note "hooks: $(Line 'hooks')"
    Note "save guard: $((Body 2).line -replace '.*(saveGuard \S+ \S+ \S+).*', '$1')"
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    try { $null = Trio @('net', '1', 'rejoin') } catch { Note "rejoin (cleanup): $_" }
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall checks passed"
