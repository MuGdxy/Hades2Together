# P7 live readbacks on the resident trio: per-seat retail input blocks
# (combat-risk M1/R2, docs/seat-context.md §12). Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner p7 --expect 15m --cmd "& .\tools\seatctx\p7-live.ps1 -Out <dir>"
#
# Every test is "pre-state (CLI) -> one action -> post-state readback" (docs/testing.md).
# Common pre-state: F_Combat01 entered, env clear, god lock, seat 2 placed 300 left of seat 1
# (trio teleport; nobody walks there), both seats free (seatblock status: no holding).
# A "move probe" is trio input <seat> <dir> 0 0.6 read back by state: the guest's script has
# ended (ownInput active=false) and the server applied every frame it sent (appliedSeq >=
# sentSeq); then the server position is compared (|dx| >= 60 = moved).
#   N1-N3  native layer: does an engine-wide block reach the native guest sampler?
#          action: seatblock engine add input|move|control (AddInputBlock / ToggleMove /
#          ToggleControl Move, past every H2T hook); readback: move probes of seat 2 and seat 1
#          (H2T's route records nothing, so both samples reach the native samplers as sent)
#   A2     pre: free; action: seatblock 2 add ZeusManaPickup (retail AddInputBlock +
#          FreezePlayerUnit in seat 2's context: the opening of retail ZeusManaPickup)
#          post: seat 2 blocked (reasons, engine untouched, seat 2's probe neutral, guest 2 hud
#          blk + pausedBy=blocked), seat 1's probe moves
#   R2     action: seatblock 2 remove ZeusManaPickup; post: seat 2 free, its probe moves
#   A1/R1  the same on seat 1 (the retail unit's seat: the engine mirrors it), seat 2 moves
#   C      action: seatblock all add BossTest (inside a class C all-seats entry); post: both
#          blocked, neither probe moves; seatblock all remove BossTest: both move
param([string]$Out = "$env:TEMP\h2t-p7-live", [string]$Label = 'p7')
. "$PSScriptRoot\p4-common.ps1"

function ViewLine([int]$Seat, [string]$Head) {
    $text = ReadShared "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt"
    return @($text -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
}
# The bodies line (dev/status.lua): <seat>:<name>:<input> id=<id>:x=..:y=.. [appliedSeq=..]
function Body([int]$Seat) {
    $line = Line 'bodies'
    if ($line -cmatch "(?:\A|\s)$Seat`:(\S+):(\S+) id=(\d+):x=(-?\d+):y=(-?\d+)(?: appliedSeq=(\d+))?") {
        return [ordered]@{ input = $Matches[2]; x = [int]$Matches[4]; y = [int]$Matches[5]; applied = [int]$Matches[6] }
    }
    return [ordered]@{ line = $line }
}
function Neutral() { return [int](Field (Line 'seatInputBlock') 'neutralInputs') }
$script:dir = @{ 1 = 1; 2 = 1 }
# Move probe: returns dx (signed by the probe's direction).
function MoveProbe([int]$Seat) {
    $d = $script:dir[$Seat]
    $before = Body $Seat
    $run0 = Field (ViewLine $Seat 'ownInput') 'run'
    $n0 = Neutral
    $null = Trio @('input', "$Seat", "$d", '0', '0.6')
    $deadline = (Get-Date).AddSeconds(10)
    do { $g = ViewLine $Seat 'ownInput' } while ((Get-Date) -lt $deadline -and ((Field $g 'run') -ceq $run0 -or (Field $g 'active') -cne 'false'))
    $sent = [int](Field $g 'sentSeq')
    $deadline = (Get-Date).AddSeconds(5)
    do { $after = Body $Seat } while ((Get-Date) -lt $deadline -and $after.applied -lt $sent)
    $dx = ($after.x - $before.x) * $d
    $neutral = (Neutral) - $n0
    Note "probe seat $Seat dir=$d`: x $($before.x) -> $($after.x) (dx=$dx) sentSeq=$sent appliedSeq=$($after.applied) neutralInputs+$neutral input=$($after.input)"
    if ($dx -ge 60) { $script:dir[$Seat] = -$d }
    return [ordered]@{ dx = $dx; neutral = $neutral; moved = ($dx -ge 60) }
}
function Blocks([string]$Tag) {
    $r = Trio @('seatblock', 'status')
    Note "seatblock $Tag`: $($r.seatblock)"
    Note "seatInputBlock $Tag`: $(Line 'seatInputBlock')"
    return $r.seatblock
}
# Guest presentation of a seat (docs/testing.md rule 9): blk/bmv in the seat's own hud, pausedBy, puppets, errors, own error.
function GuestBlock([int]$Seat, [string]$WantBlk) {
    $deadline = (Get-Date).AddSeconds(5)
    do { $hud = ViewLine $Seat 'seatHud'; $blk = Field $hud 'blk' } while ((Get-Date) -lt $deadline -and $blk -cne $WantBlk)
    $own = ViewLine $Seat 'ownSeat'
    $v = GuestView $Seat
    $delta = $v.errors - $script:guestErrors0[$Seat]
    Note "guest $Seat`: blk=$blk bmv=$(Field $hud 'bmv') pausedBy=$(Field $own 'pausedBy') errNow=$(Field $own 'errNow') errMedian=$(Field $own 'errMedian') threshold=$(Field $own 'threshold') puppets=$($v.puppets) viewGuardErrors+$delta"
    if ($blk -cne $WantBlk) { Fail "guest $Seat hud blk=$blk, want $WantBlk" }
    if ($v.puppets -le 0) { Fail "guest $Seat draws no puppet" }
    if ($delta -ne 0) { Fail "guest $Seat viewGuard errors +$delta" }
    return [ordered]@{ blk = $blk; pausedBy = (Field $own 'pausedBy'); errNow = (Num (Field $own 'errNow')); threshold = (Num (Field $own 'threshold')) }
}
$results = [ordered]@{}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    $null = Trio @('seatctx', 'on')
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }
    Note "`n## pre-state`nF_Combat01, env clear, god lock, seat 2 placed left of seat 1"
    $null = Trio @('godkeep', 'off')
    $null = Trio @('enter', 'F_Combat01')
    $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    $null = Trio @('env', 'clear')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('teleport', '2', 'near', 'seat:1', '300')
    $null = Trio @('seatblock', 'clear')
    # Each seat's free direction (run 1: seat 2 stood at a wall and never moved): a free seat
    # must move in one of the two directions; the probes then go back and forth between
    # two points it reached.
    foreach ($seat in 1, 2) {
        $p = MoveProbe $seat
        if (!$p.moved) { $script:dir[$seat] = -$script:dir[$seat]; $p = MoveProbe $seat }
        if (!$p.moved) { Fail "pre: free seat $seat moves in neither direction"; throw 'pre-state: a free seat cannot move' }
    }
    $s = Blocks 'pre'
    if ($s -cmatch 'seatBlockHold') { Fail 'pre: a seat holds a block' }
    if ($s -cnotmatch 'engineInputAllowed=true') { Fail 'pre: the engine player is blocked' }

    # ---- N: the native layer ------------------------------------------------------------
    foreach ($kind in @(@('N1', 'input', 'H2TProbe'), @('N2', 'move', 'H2TProbe'), @('N3', 'control', 'Move'))) {
        $tag, $what, $name = $kind
        Note "`n## $tag engine-wide $what block`npre: both free; action: seatblock engine add $what $name"
        $r = Trio @('seatblock', 'engine', 'add', $what, $name)
        Note "$tag action: $($r.seatblock)"
        $p2 = MoveProbe 2
        $p1 = MoveProbe 1
        $results[$tag] = "seat2 moved=$($p2.moved) (dx=$($p2.dx)); seat1 moved=$($p1.moved) (dx=$($p1.dx))"
        Note "$tag result: $($results[$tag])"
        $r = Trio @('seatblock', 'engine', 'remove', $what, $name)
        Note "$tag release: $($r.seatblock)"
        $q2 = MoveProbe 2
        $q1 = MoveProbe 1
        if (!$q2.moved -or !$q1.moved) { Fail "$tag`: a seat does not move after the engine block is removed" }
        # Findings, not checks: what an engine-wide block does to each native sampler.
        Note "$tag finding: stock sampler stopped=$(!$p1.moved), native guest sampler stopped=$(!$p2.moved)"
    }

    # ---- A2/R2: a retail block of seat 2 -------------------------------------------------
    foreach ($seat in 2, 1) {
        $other = 3 - $seat
        Note "`n## A$seat retail pickup block of seat $seat`npre: both free; action: seatblock $seat add ZeusManaPickup (retail AddInputBlock + FreezePlayerUnit in seat $seat's context)"
        $r = Trio @('seatblock', "$seat", 'add', 'ZeusManaPickup')
        Note "A$seat action: $($r.seatblock)"
        $s = Blocks "A$seat"
        if ((Line 'seatInputBlock') -cnotmatch "(\s|,)$seat`:stock:ZeusManaPickup") { Fail "A$seat`: seat $seat has no stock:ZeusManaPickup" }
        if ((Line 'seatInputBlock') -cmatch "(\s|,)$other`:") { Fail "A$seat`: seat $other is blocked too" }
        $engineWant = if ($seat -eq 1) { 'false' } else { 'true' }
        if ($s -cnotmatch "engineInputAllowed=$engineWant") { Fail "A$seat`: engineInputAllowed should be $engineWant (the engine mirrors only the retail unit's seat)" }
        $g = GuestBlock $seat 'stock:ZeusManaPickup'
        if ($g.pausedBy -cne 'blocked') { Fail "A$seat`: guest $seat local hero not paused (pausedBy=$($g.pausedBy))" }
        $null = GuestBlock $other 'none'
        $pb = MoveProbe $seat
        $po = MoveProbe $other
        $results["A$seat"] = "seat$seat moved=$($pb.moved) neutral+$($pb.neutral); seat$other moved=$($po.moved) (dx=$($po.dx))"
        Note "A$seat result: $($results["A$seat"])"
        if ($pb.moved) { Fail "A$seat`: blocked seat $seat moved" }
        if ($pb.neutral -le 0) { Fail "A$seat`: seat $seat's input was not made neutral" }
        if (!$po.moved) { Fail "A$seat`: seat $other did not move while seat $seat was blocked" }

        Note "`n## R$seat release`naction: seatblock $seat remove ZeusManaPickup (retail RemoveInputBlock + UnfreezePlayerUnit)"
        $r = Trio @('seatblock', "$seat", 'remove', 'ZeusManaPickup')
        Note "R$seat action: $($r.seatblock)"
        $s = Blocks "R$seat"
        if ($s -cmatch 'seatBlockHold') { Fail "R$seat`: a holding is left" }
        if ($s -cnotmatch 'engineInputAllowed=true') { Fail "R$seat`: the engine player stays blocked" }
        $null = GuestBlock $seat 'none'
        $pb = MoveProbe $seat
        $results["R$seat"] = "seat$seat moved=$($pb.moved) (dx=$($pb.dx))"
        Note "R$seat result: $($results["R$seat"])"
        if (!$pb.moved) { Fail "R$seat`: seat $seat does not move after the release" }
        $g = GuestBlock $seat 'none'
        if ($null -ne $g.errNow -and $null -ne $g.threshold -and $g.errNow -gt $g.threshold) { Fail "R$seat`: guest $seat own error $($g.errNow) above $($g.threshold)" }
    }

    # ---- C: a class C all-seats entry ----------------------------------------------------
    Note "`n## C all-seats entry`npre: both free; action: seatblock all add BossTest (retail pair inside an all-seats entry)"
    $r = Trio @('seatblock', 'all', 'add', 'BossTest')
    Note "C action: $($r.seatblock)"
    $null = Blocks 'C'
    $null = GuestBlock 1 'stock:BossTest'
    $null = GuestBlock 2 'stock:BossTest'
    $p1 = MoveProbe 1
    $p2 = MoveProbe 2
    $results['C'] = "seat1 moved=$($p1.moved); seat2 moved=$($p2.moved)"
    Note "C result: $($results['C'])"
    if ($p1.moved -or $p2.moved) { Fail 'C: a seat moved inside the all-seats block' }
    $r = Trio @('seatblock', 'all', 'remove', 'BossTest')
    Note "C release: $($r.seatblock)"
    $null = GuestBlock 1 'none'
    $null = GuestBlock 2 'none'
    $p1 = MoveProbe 1
    $p2 = MoveProbe 2
    $results['C release'] = "seat1 moved=$($p1.moved); seat2 moved=$($p2.moved)"
    if (!$p1.moved -or !$p2.moved) { Fail 'C: a seat does not move after the all-seats release' }

    Note "`n## summary"
    foreach ($k in $results.Keys) { Note "- $k`: $($results[$k])" }
    Note "seatBlock: $(Line 'seatBlock')"
    $hooks = Line 'hooks'
    Note "hooks: $hooks"
    foreach ($name in 'AddInputBlock', 'RemoveInputBlock', 'TogglePlayerMove', 'ToggleCombatControl', 'IsInputAllowed', 'thread', 'LoadMap') {
        if ($hooks -cnotmatch "(\s|\A)$name=[^\s]*seatBlock") { Fail "$name is not hooked by seatBlock" }
    }
    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    try { $null = Trio @('seatblock', 'clear') } catch { Note "seatblock clear: $_" }
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall checks passed"
