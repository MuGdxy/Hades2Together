# Down seats and the end of a night on the resident trio (hack/down.lua; D026,
# D061-3, D080; docs/seat-context.md §14). Deaths are CLI damage (trio hp +
# trio hurt: a retail Damage without an attacker in a cleared room), never
# enemies (docs/testing.md rule 1). Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner down --expect 30m --wait 1800 --cmd "& .\tools\trio\live-down.ps1 -Out <dir> -Publish"
#
# Every phase is "pre-state (CLI) -> one action -> polled readback" on the
# server and both guests (rule 9), recorded on its own (D042) and published
# as down/<phase>:
#   stock    pre: F_Combat01 cleared, god off, seat 1 (the retail player unit) at 1 HP, seat 2 full
#            action: hurt 1 5 -> seat 1 down (Health 0, hero table kept, unit inert), the night goes on,
#            representative 2, seat 2 untouched; then: input 2 -> seat 2 moves
#   revive   pre: seat 1 down (stock); action: enter F_Combat02 (retail LeaveRoom) -> seat 1 back with 1 HP,
#            same max HP and boons; then guest down: hp 2 1 + hurt 2 5 -> seat 2 down, its unit stays
#            (same id), representative 1; then enter F_Combat03 -> seat 2 back with 1 HP
#   offline  pre: F_Combat02 cleared, seat 1 claimed (exits open), both at full HP;
#            action: net 2 leave -> seat 2 offline, not down, unit inert in place, HP unchanged;
#            then seat 1 alone: exit 1 start -> go at once, next room: seat 2's unit inert there, not revived;
#            then net 2 rejoin -> restored in place
#   offline-hold  pre: F_Combat02 cleared, seat 1 down; action: crash 2 freeze -> seat 2 offline, the night
#            is held (no KillHero, D084); then crash 2 resume -> seat 2 back, the night goes on, seat 2 moves
#   wipe     (last: the night ends) pre: seat 1 down (hp 1 1 + hurt 1 5), seat 2 at 1 HP; action: hurt 2 5 ->
#            retail KillHero once, as seat 2 (the last down seat), the authority goes to the hub; the guests'
#            return to the hub is the hub task's (boundary, read back only)
param([string]$Out = "$env:TEMP\h2t-down-live", [string]$Label = 'down', [string[]]$Only = @(), [switch]$Publish)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$Repo\tools\seatctx\p2-common.ps1"

$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$trioRoot = ([IO.File]::ReadAllText("$store\package\trio.json") | ConvertFrom-Json).Root
function SharedRead([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    throw "$Path stayed busy for 1 s"
}
function ServerStatus { SharedRead "$trioRoot\server\profile\Hades2Together\status.txt" }
# status.txt is rewritten several times a second: a missing row is read again for up to 2 s.
function Line([string]$Head) {
    $deadline = (Get-Date).AddSeconds(2)
    do {
        $row = @((ServerStatus) -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
        if ($row) { return $row.Trim() }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
}
function Body([int]$Seat) {
    $line = Line 'bodies'
    if ($line -cmatch "(?:\A|\s)$Seat`:(\S+):(\S+) id=(\d+):x=(-?\d+):y=(-?\d+)") {
        return [ordered]@{ id = $Matches[3]; x = [int]$Matches[4]; y = [int]$Matches[5]; line = $line }
    }
    return [ordered]@{ line = $line }
}
function GuestText([int]$Seat) { SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" }
function GuestLines([int]$Seat, [string]$Head) { return @((GuestText $Seat) -split "`n" | Where-Object { $_ -cmatch "\A$Head " }) }
function GuestView([int]$Seat) {
    $text = GuestText $Seat
    $p = @($text -split "`n" | Where-Object { $_ -cmatch '\Apuppets ' })[0]
    $v = @($text -split "`n" | Where-Object { $_ -cmatch '\AviewGuard ' })[0]
    $o = @($text -split "`n" | Where-Object { $_ -cmatch '\AownSeat ' })[0]
    return [ordered]@{ puppets = [int](Field $p 'count'); errors = [int](Field $v 'errors'); own = $o }
}
# The puppet a guest draws for another seat's unit (authority id), or $null.
function PuppetOf([int]$Guest, [string]$AuthorityId) {
    return @(GuestLines $Guest 'puppet' | Where-Object { (Field $_ 'authorityId') -ceq $AuthorityId })[0]
}
# Rule 9 on both guests: puppets drawn, no new viewGuard error, own-seat error within its threshold.
function CheckGuests([string]$Phase, [string]$Tag, [int[]]$Seats = @(1, 2)) {
    foreach ($seat in $Seats) {
        $v = GuestView $seat
        $delta = $v.errors - $script:guestErrors0[$seat]
        $err = Field $v.own 'errNow'; $thr = Field $v.own 'threshold'
        $ownOk = !($err -cmatch '\A[\d.]+\z' -and $thr -cmatch '\A[\d.]+\z') -or [double]$err -le [double]$thr
        Check $Phase "$Tag`: guest $seat draws puppets ($($v.puppets))" ($v.puppets -gt 0) ''
        Check $Phase "$Tag`: guest $seat viewGuard errors +$delta" ($delta -eq 0) ''
        Check $Phase "$Tag`: guest $seat own-seat error $err within threshold $thr" $ownOk $v.own
    }
}
function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 200 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}
function DownLine { return Line 'down' }
function SeatWord([string]$Down, [int]$Seat) { if ((Field $Down 'seats') -cmatch "(?:\A|,)$Seat`:([\w+]+)") { return $Matches[1] } }
function InertWord([string]$Down, [int]$Seat) { if ((Field $Down 'inert') -cmatch "(?:\A|,)$Seat`:(\w+)") { return $Matches[1] } }
function Rep { return Field (Line 'seatContext') 'repSeat' }
function HeroRow([int]$Seat) {
    $rows = Rows (Trio @('seatctx', 'integrity'))
    if ($Seat -eq 1) { return @($rows | Where-Object { $_ -cmatch '\Astock seat1 ' })[0] }
    return @($rows | Where-Object { $_ -cmatch "\Aseat$Seat " })[0]
}
function RunRow { return @(Rows (Trio @('seatctx', 'integrity')) | Where-Object { $_ -cmatch '\Arun ' })[0] }
function Hp([string]$Row) { return Field $Row 'hp' }
function TraitCount([string]$Row) { $t = Field $Row 'traits'; if (!$t -or $t -ceq 'none') { return 0 } else { return @($t -split ',').Count } }
function EnterRoom([string]$Map) {
    $null = Trio @('enter', $Map)
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
}
function Want([string]$Phase) { return $Only.Count -eq 0 -or $Only -ccontains $Phase }

# Readback rows per phase (published with the phase's video) and the videos.
$script:rows = @()
function Check([string]$Phase, [string]$What, [bool]$Ok, [string]$Detail) {
    $script:rows += [ordered]@{ phase = $Phase; check = $What; ok = $Ok; detail = $Detail }
    if ($Ok) { Note "ok   [$Phase] $What" } else { Fail "[$Phase] $What $Detail" }
}
$script:videos = @()
# OBS relaunched right after the previous phase's stop can answer 207 "not
# ready" (run 2): that one answer is retried until it is ready, up to 20 s.
function StartRecord([string]$Phase) {
    $deadline = (Get-Date).AddSeconds(20)
    while ($true) {
        try { $null = Trio @('record', 'start', "$Label-$Phase"); $script:recording = $Phase; return }
        catch {
            if ("$_" -cmatch 'not ready to perform' -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 1; continue }
            Check $Phase 'recording started (D042)' $false "$_"; return
        }
    }
}
function StopRecord {
    if (!$script:recording) { return }
    $phase = $script:recording; $script:recording = $null
    $file = $null
    try { $r = Trio @('record', 'stop'); $file = $r.file } catch { Note "record stop: $_" }
    $script:videos += [ordered]@{ phase = $phase; file = $file }
}

# The common pre-state: a CLI-cleared room, no god, no enemy (no enemy damage
# anywhere in these tests), every seat at full HP.
function ClearedRoom([string]$Map) {
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('godkeep', 'off')
    EnterRoom $Map
    $null = Trio @('env', 'clear')
    # Both seats' units bound in this room before their HP is written (run 5: seat 2's
    # guest unit spawned after the barrier, `hp 2` found no unit).
    if (!(Until { (Body 1).id -and (Body 2).id } 30)) { throw "ClearedRoom $Map`: seat units not bound in 30 s ($((Body 2).line))" }
    $null = Trio @('god', 'all', 'off')
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', 'max')
}
# CLI lethal: the seat at 1 HP, then one retail Damage of 5 (rule 1).
function Lethal([int]$Seat) {
    $null = Trio @('hp', "$Seat", '1')
    return Trio @('hurt', "$Seat", '5')
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }
    Note "start: $(Line 'seatContextSeats') | $(DownLine)"

    if ((Want 'stock') -or (Want 'revive')) {
        # ---- stock: the retail player unit's seat goes down ----------------------------
        $P = 'stock'
        StartRecord $P
        Note "`n## stock: seat 1 (retail player unit) takes lethal damage`npre: F_Combat01 cleared by CLI, god off, seat 1 at 1 HP, seat 2 full"
        ClearedRoom 'F_Combat01'
        $null = Trio @('hp', '1', '1')
        $pre1 = HeroRow 1; $pre2 = HeroRow 2; $runPre = RunRow
        $id1 = (Body 1).id
        Note "pre: $pre1 | $pre2 | $runPre | $(DownLine)"
        Check $P 'pre: seat 1 is the stock seat at 1 HP' ((Hp $pre1) -cmatch '\A1(\.0)?/') $pre1
        $hurt = Trio @('hurt', '1', '5')
        Note "action: $($hurt.result)"
        $ok = Until { (SeatWord (DownLine) 1) -ceq 'down' } 10
        $d = DownLine; $post1 = HeroRow 1; $post2 = HeroRow 2; $run = RunRow
        Note "post: $d | $post1 | $post2 | $run | $(Line 'seatContext')"
        Check $P 'seat 1 down' $ok $d
        Check $P 'seat 1 unit inert (invulnerable, untargetable, not blocking)' ((InertWord $d 1) -ceq 'down') $d
        Check $P 'seat 1 hero table kept: Health 0, not dead, boons kept' ((Hp $post1) -cmatch '\A0(\.0)?/' -and $post1 -cmatch 'dead=false' -and (TraitCount $post1) -eq (TraitCount $pre1)) $post1
        Check $P 'the night goes on: same room, no death handling, no hub, retail KillHero not run' ((Field $run 'room') -ceq (Field $runPre 'room') -and $run -cmatch 'handlingDeath=false' -and $run -cmatch 'hub=none' -and $d -cmatch 'killHero=0 ') "$run | $d"
        Check $P 'seat 2 untouched and standing' ((Hp $post2) -ceq (Hp $pre2) -and (SeatWord $d 2) -ceq 'standing') "$post2 | $d"
        Check $P 'representative moved to seat 2 (hostdown=transfer)' (Until { (Rep) -ceq '2' } 5) (Line 'seatContext')
        Check $P 'status bodies: seat 1 down, its input channel not ready' ((Body 1).line -cmatch ' down stock' -and (Body 1).line -cnotmatch '(?:\A|\s)1:\S+:ready ') (Body 1).line
        # Rule 9: guest 2 draws seat 1 down (the snapshot's al=false -> the retail death clip).
        $pup = $null
        $seen = Until { $script:pup = PuppetOf 2 $id1; $script:pup -and (Field $script:pup 'cause') -ceq 'down' } 6
        Check $P "guest 2 hides seat 1's down unit (puppet cause=down)" $seen "$script:pup"
        CheckGuests $P 'seat 1 down'
        # Seat 2 can still move (one more action).
        $before = Body 2
        $null = Trio @('input', '2', '1', '0', '0.6')
        $moved = Until { $a = Body 2; $a.x -ge $before.x + 60 } 6
        $after = Body 2
        Check $P "seat 2 moves while seat 1 is down (dx=$($after.x - $before.x))" $moved $after.line
        StopRecord

        # ---- revive: room change brings the down seat back, both seats ------------------
        $P = 'revive'
        StartRecord $P
        Note "`n## revive: seat 1 down -> CLI room change (retail LeaveRoom)`npre: seat 1 down (stock)"
        $maxPre = (Hp $pre1) -replace '\A[^/]*/', ''
        # Rule 1: no enemy may hit a seat. The next room has enemies: god on (invulnerable,
        # HP held) through the room change, env clear, then god off for the next CLI death.
        $null = Trio @('god', 'all', 'on')
        EnterRoom 'F_Combat02'
        $ok = Until { $r = HeroRow 1; (Hp $r) -cmatch '\A1(\.0)?/' } 30
        $r1 = HeroRow 1; $d = DownLine
        Note "post: $r1 | $d"
        Check $P 'seat 1 back with 1 HP, same max HP' ($ok -and (Hp $r1) -cmatch "\A1(\.0)?/$([regex]::Escape($maxPre))\z") $r1
        Check $P 'seat 1 boons kept, not dead' ((TraitCount $r1) -eq (TraitCount $pre1) -and $r1 -cmatch 'dead=false') $r1
        Check $P 'no down seat, revived recorded' ((Field $d 'seats') -cnotmatch 'down' -and $d -cmatch 'lastRevived=1' -and (InertWord $d 1) -eq $null) $d
        Check $P 'representative back to seat 1' (Until { (Rep) -ceq '1' } 10) (Line 'seatContext')
        CheckGuests $P 'seat 1 revived'
        # The guest seat goes down the same way: its unit stays (lead A-Q7).
        $null = Trio @('env', 'clear')
        $null = Trio @('god', 'all', 'off')
        $preG = HeroRow 2; $id2 = (Body 2).id
        $null = Trio @('hp', '2', '1')
        Note "guest pre: $preG id=$id2"
        $hurt = Trio @('hurt', '2', '5')
        Note "action: $($hurt.result)"
        $ok = Until { (SeatWord (DownLine) 2) -ceq 'down' } 10
        $d = DownLine; $g2 = HeroRow 2
        Note "post: $d | $g2 | $(Line 'seatContext') | $((Body 2).line)"
        Check $P 'seat 2 down, unit kept (same id), not dead' ($ok -and (Body 2).id -ceq $id2 -and (Hp $g2) -cmatch '\A0(\.0)?/' -and $g2 -cmatch 'dead=false') "$g2 | $((Body 2).line)"
        Check $P 'seat 2 unit inert, the night goes on' ((InertWord $d 2) -ceq 'down' -and $d -cmatch 'killHero=0 ' -and (RunRow) -cmatch 'handlingDeath=false') $d
        Check $P 'representative seat 1' (Until { (Rep) -ceq '1' } 5) (Line 'seatContext')
        $seen = Until { $script:pup = PuppetOf 1 $id2; $script:pup -and (Field $script:pup 'cause') -ceq 'down' } 6
        Check $P "guest 1 hides seat 2's down unit (puppet cause=down)" $seen "$script:pup"
        CheckGuests $P 'seat 2 down'
        $maxG = (Hp $preG) -replace '\A[^/]*/', ''
        $null = Trio @('god', 'all', 'on')
        EnterRoom 'F_Combat03'
        $ok = Until { $r = HeroRow 2; (Hp $r) -cmatch '\A1(\.0)?/' } 30
        $g2 = HeroRow 2; $d = DownLine
        Note "post: $g2 | $d"
        Check $P 'seat 2 back with 1 HP in the next room, same max HP and boons' ($ok -and (Hp $g2) -cmatch "\A1(\.0)?/$([regex]::Escape($maxG))\z" -and (TraitCount $g2) -eq (TraitCount $preG)) $g2
        Check $P 'seat 2 takes input again (input channel ready)' (Until { (Body 2).line -cmatch '2:\S+:ready' } 15) (Body 2).line
        CheckGuests $P 'seat 2 revived'
        $null = Trio @('env', 'clear')
        StopRecord
    }

    if (Want 'offline') {
        # ---- offline: a disconnected seat is neither down nor alive ----------------------
        $P = 'offline'
        StartRecord $P
        Note "`n## offline: seat 2 disconnects`npre: F_Combat02, seat 1 claimed the Apollo boon (exits open), both full HP"
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('loot', 'ApolloUpgrade')
        EnterRoom 'F_Combat02'
        $null = Trio @('met', 'ApolloUpgrade')
        $null = Trio @('env', 'clear')
        $null = Trio @('god', 'all', 'off')
        $null = Claim 1 @('ApolloWeaponBoon', 'ApolloSpecialBoon') @()
        $null = Trio @('wait', 'door=unlocked', '--timeout', '15')
        $null = Trio @('hp', '1', 'max'); $null = Trio @('hp', '2', 'max')
        $pre2 = HeroRow 2; $b2 = Body 2
        Note "pre: $pre2 | $($b2.line) | $(DownLine)"
        $left = Trio @('net', '2', 'leave')
        Note "action: net 2 leave -> $($left | ConvertTo-Json -Compress)"
        $null = Trio @('wait', 'presence', '2', 'offline', '--timeout', '15')
        $ok = Until { (InertWord (DownLine) 2) -ceq 'offline' } 10
        $d = DownLine; $post2 = HeroRow 2; $a2 = Body 2
        Note "post: $d | $post2 | $($a2.line) | $(Line 'seatContext')"
        Check $P 'seat 2 offline: not down, unit inert in place' ($ok -and (SeatWord $d 2) -ceq 'offline') $d
        Check $P 'seat 2 unit stays where it was, HP unchanged' ($a2.id -ceq $b2.id -and [Math]::Abs($a2.x - $b2.x) -le 5 -and [Math]::Abs($a2.y - $b2.y) -le 5 -and (Hp $post2) -ceq (Hp $pre2)) "$($b2.line) -> $($a2.line) | $post2"
        Check $P 'representative seat 1, the night goes on' ((Rep) -ceq '1' -and $d -cmatch 'killHero=0 ' -and (RunRow) -cmatch 'handlingDeath=false') "$(Line 'seatContext') | $d"
        $hurt = Trio @('hurt', '2', '5')
        $h2 = HeroRow 2
        Check $P 'an offline seat takes no damage' ((Hp $h2) -ceq (Hp $pre2)) "$($hurt.result) | $h2"
        CheckGuests $P 'seat 2 offline' @(1)
        # Seat 1 alone opens the exit vote: the offline seat does not hold it (D080).
        # The next room has enemies (rule 1): god on through the room change.
        $null = Trio @('god', 'all', 'on')
        $revived0 = Field (DownLine) 'revived'
        $null = Trio @('door', 'F_Combat03')
        $prev = Field (Line 'exitLast') 'id'
        $null = Trio @('exit', '1', 'start')
        $voted = Until { $l = Line 'exitLast'; (Field $l 'id') -cne $prev } 25
        $last = Line 'exitLast'
        Check $P 'exit vote by seat 1 alone goes at once' ($voted -and (Field $last 'result') -ceq 'go') $last
        $arrived = Until { (Field (Line 'exitLast') 'arrived') -cne 'none' } 60
        $null = Trio @('wait', 'barrier=running', '--timeout', '60')
        Check $P 'the team arrived in the next room' $arrived (Line 'exitLast')
        $ok = Until { (InertWord (DownLine) 2) -ceq 'offline' } 30
        $d = DownLine; $n2 = HeroRow 2
        Note "next room: $d | $n2 | $((Body 2).line)"
        Check $P "seat 2's unit in the next room is inert again, not revived (HP unchanged)" ($ok -and (Hp $n2) -ceq (Hp $pre2) -and (Field $d 'revived') -ceq $revived0) "$d | $n2"
        $rejoin = Trio @('net', '2', 'rejoin')
        Note "net 2 rejoin -> $($rejoin | ConvertTo-Json -Compress)"
        $ok = Until { $x = DownLine; (InertWord $x 2) -eq $null -and (SeatWord $x 2) -ceq 'standing' } 20
        $d = DownLine; $r2 = HeroRow 2
        Note "rejoined: $d | $r2 | $((Body 2).line)"
        Check $P 'back online: restored in place (not inert, standing, HP unchanged)' ($ok -and (Hp $r2) -ceq (Hp $pre2)) "$d | $r2"
        Check $P 'seat 2 takes input again' (Until { (Body 2).line -cmatch '2:\S+:ready' } 20) (Body 2).line
        CheckGuests $P 'seat 2 rejoined'
        StopRecord
    }

    if (Want 'offline-hold') {
        # ---- offline-hold: a disconnect never ends the night (D084) ----------------------
        $P = 'offline-hold'
        StartRecord $P
        Note "`n## offline-hold: seat 1 down, seat 2's game hangs (crash freeze)`npre: F_Combat02 cleared, seat 1 down (CLI), seat 2 full"
        ClearedRoom 'F_Combat02'
        $null = Lethal 1
        $null = Until { (SeatWord (DownLine) 1) -ceq 'down' } 10
        $d0 = DownLine
        $kh0 = Field $d0 'killHero'
        Note "pre: $d0 | $(RunRow)"
        Check $P 'pre: seat 1 down, seat 2 standing' ((SeatWord $d0 1) -ceq 'down' -and (SeatWord $d0 2) -ceq 'standing') $d0
        $script:frozen = $true
        $null = Trio @('crash', '2', 'freeze')
        $null = Trio @('wait', 'presence', '2', 'offline', '--timeout', '30')
        $ok = Until { (SeatWord (DownLine) 2) -ceq 'offline' } 10
        # The night must stay: the end would come within a step; watch it 3 s more (timeout bound, D053).
        $ended = Until { (Field (DownLine) 'killHero') -cne $kh0 -or (RunRow) -cmatch 'handlingDeath=true' } 3
        $d = DownLine; $run = RunRow
        Note "held: $d | $run | $(Line 'seatContext')"
        Check $P 'seat 2 offline, not down, its unit inert' ($ok -and (InertWord $d 2) -ceq 'offline') $d
        Check $P 'the night is held: seat 1 still down, retail KillHero not run, no death handling, no hub' (!$ended -and (SeatWord $d 1) -ceq 'down' -and (Field $d 'killHero') -ceq $kh0 -and $run -cmatch 'handlingDeath=false' -and $run -cmatch 'hub=none') "$d | $run"
        CheckGuests $P 'seat 2 frozen' @(1)
        $null = Trio @('crash', '2', 'resume')
        $script:frozen = $false
        $null = Trio @('wait', 'presence', '2', 'online', '--timeout', '60')
        $ok = Until { $x = DownLine; (SeatWord $x 2) -ceq 'standing' -and (InertWord $x 2) -eq $null } 30
        $d = DownLine; $run = RunRow
        Note "resumed: $d | $run | $((Body 2).line)"
        Check $P 'seat 2 back: standing, not inert; the night goes on (seat 1 still down, KillHero not run)' ($ok -and (SeatWord $d 1) -ceq 'down' -and (Field $d 'killHero') -ceq $kh0 -and $run -cmatch 'handlingDeath=false') "$d | $run"
        Check $P 'seat 2 takes input again' (Until { (Body 2).line -cmatch '2:\S+:ready' } 30) (Body 2).line
        $before = Body 2
        $null = Trio @('input', '2', '1', '0', '0.6')
        $moved = Until { $a = Body 2; $a.x -ge $before.x + 60 } 6
        Check $P "seat 2 moves after the resume (dx=$((Body 2).x - $before.x))" $moved (Body 2).line
        CheckGuests $P 'seat 2 resumed'
        StopRecord
    }

    if (Want 'wipe') {
        # ---- wipe: every seat down, the last one is the night's hero ---------------------
        $P = 'wipe'
        StartRecord $P
        Note "`n## wipe: seat 1 down, then seat 2 takes lethal damage`npre: F_Combat02 cleared, seat 1 down (CLI), seat 2 at 1 HP"
        ClearedRoom 'F_Combat02'
        $null = Lethal 1
        $null = Until { (SeatWord (DownLine) 1) -ceq 'down' } 10
        $null = Trio @('hp', '2', '1')
        $d0 = DownLine
        Note "pre: $d0 | $(RunRow)"
        Check $P 'pre: seat 1 down, seat 2 standing' ((SeatWord $d0 1) -ceq 'down' -and (SeatWord $d0 2) -ceq 'standing') $d0
        $hurt = Trio @('hurt', '2', '5')
        Note "action: $($hurt.result)"
        $ok = Until { (DownLine) -cmatch 'killHero=1 ' } 10
        $d = DownLine
        Note "post: $d | $(RunRow)"
        Check $P 'retail KillHero ran once' $ok $d
        Check $P 'the night ended because every online seat is down, the last one (seat 2) is its hero' ((Field $d 'ended') -ceq '2:all-down' -and (Field $d 'killHeroAs') -ceq '2') $d
        $hub = Until { (RunRow) -cnotmatch 'hub=none' } 60
        $run = RunRow
        Note "hub: $run"
        Check $P 'the authority returned to the hub (retail death loop)' $hub $run
        # Boundary (hub task): puppet-mode guests do not follow the authority into
        # the hub map (Gate.follow refuses hub maps, PatchLogic.lua:738); the return
        # to the hub in each window is the hub task's local mode. Read back, not judged.
        Start-Sleep -Seconds 5
        $fp = Trio @('fingerprint')
        Note "boundary (hub task): guests after the night end: guest1=$($fp.guest1.connection)/$($fp.guest1.localRoom)/$($fp.guest1.viewRoom) guest2=$($fp.guest2.connection)/$($fp.guest2.localRoom)/$($fp.guest2.viewRoom)"
        foreach ($seat in 1, 2) {
            $v = GuestView $seat
            Check $P "guest $seat still connected, viewGuard errors +$($v.errors - $script:guestErrors0[$seat]) after the night end" ("$($fp."guest$seat".connection)" -ceq 'joined' -and $v.errors -eq $script:guestErrors0[$seat]) "$($v.own)"
        }
        StopRecord
    }

    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    Note "hooks: $(Line 'hooks')"
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    StopRecord
    if ($script:frozen) { try { $null = Trio @('crash', '2', 'resume') } catch { Note "resume (cleanup): $_" } }
    try { $null = Trio @('net', '2', 'rejoin') } catch { Note "rejoin (cleanup): $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
    $json = $script:rows | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText("$Out\readbacks.json", $(if ($json) { $json } else { '[]' }), $utf8)
    [IO.File]::WriteAllText("$Out\videos.json", ($script:videos | ConvertTo-Json -Depth 3), $utf8)
    if ($Publish) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $zh = @{
            stock = '席 1（原版单位那一席）致死：倒下、本夜继续、代表席转给席 2、席 2 可动'
            revive = '倒下的席在换房后以 1 点生命复活（席 1 与席 2 各一次），访客席倒下时单位保留'
            wipe = '全员倒地：最后倒下的席 2 作为主角跑原版死亡，一夜结束、回营'
            offline = '席 2 掉线：不倒地、单位原地冻结、不挡出门、换房不复活，重连后原地恢复'
            'offline-hold' = '席 1 倒地后席 2 卡死掉线：本夜不结束、等待重连，恢复后继续（D084）' }
        foreach ($v in $script:videos) {
            if (!$v.file -or !(Test-Path -LiteralPath $v.file)) { Note "no video for $($v.phase)"; continue }
            $phaseRows = @($script:rows | Where-Object { $_.phase -ceq $v.phase })
            $rb = "$Out\readbacks-$($v.phase).json"
            [IO.File]::WriteAllText($rb, $(if ($phaseRows.Count) { ConvertTo-Json @($phaseRows) -Depth 4 } else { '[]' }), $utf8)
            $bad = @($phaseRows | Where-Object { !$_.ok }).Count
            $status = if ($bad) { "失败 $bad/$($phaseRows.Count) 项" } else { "通过 $($phaseRows.Count) 项" }
            & python "C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py" --video $v.file `
                --title "倒地 $($v.phase)：$($zh[$v.phase])，$status" `
                --desc "席位无关的倒地与一夜结束（D026、D061-3、D080），trio 实机，阶段 $($v.phase)（tools/trio/live-down.ps1）。致死只用 CLI（trio hp 设 1 点生命 + trio hurt 一次原版伤害，房间已由 CLI 清场），一个动作，读回服务器与两个访客窗口。" `
                --task down --key "down/$($v.phase)" --readbacks $rb --commit $sha 2>&1 | ForEach-Object { Note "publish: $_" }
        }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall down checks passed"
