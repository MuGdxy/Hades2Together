# bossmp live readbacks on a trio set: world events on every seat (D081;
# combat-risk §5.1 L1-L6, docs/seat-context.md §15). Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner bossmp --expect 40m --wait 1800 --cmd "& .\tools\trio\live-bossmp.ps1 -Out <dir> [-Only L1,L5] [-Publish]"
#
# Every item is "pre-state (CLI: boss checkpoint, boss phase/hp, teleport, aggro force,
# boss weapon, effect) -> one action -> post-state readback" (docs/testing.md); waits poll
# state with a timeout; every item reads back the authority and both guests (rule 9:
# puppets > 0, viewGuard errors +0, own-seat error). Each item is its own video
# (task bossmp, key bossmp/<item>, Chinese title).
#   L1 Chronos 1->2   pre: bossI, stages 2-4 by boss phase, seats on both sides, aggro force Chronos 2
#                     action: boss phase 5 --seat 1 (retail Damage over the phase-1 zero line)
#                     post: during: both seats invulnerable + blocked; after: both on the new arena
#                     (beside each other), released; both guests frame both seats
#   L2 Polyphemus     pre: bossN, seat 2 beside him, seat 1 away, aggro force Polyphemus 2,
#      grab seat 2    boss weapon PolyphemusPlayerGrab; action: his own AI fires it
#                     post: only seat 2 blocked (grab), seat 1's move probe moves, seat 2 thrown
#                     and free again, guest 2's own seat back within its threshold
#   L3 Hecate         pre: bossF; action: effect 2 HecatePolymorphStun --from Hecate
#      polymorph 2    post: seat 2 HostilePolymorph, its weapons; seat 1 untouched; probes of seat 2
#   L4 fog emitter    pre: F_MiniBoss02 (MiniBossFogEmitter), env keep-one, both seats outside the fog
#                     (emitter invulnerable); action: teleport 2 into the fog;
#                     post: emitter vulnerable, boss hp 90% --seat 2 lands; seat 2 out again: invulnerable
#   L5 Chronos slow   pre: bossI pushed to stage 5 (ChronosUltimate equipped); native probe: HeroTeam 0.3
#                     on the engine and both seats' move probes; action: boss weapon ChronosUltimate
#                     (his AI fires it); post: room.tm 0.3, both seats' units slowed (probe ratio),
#                     both guests' local heroes at 0.3, guest own-seat error within threshold
#   L6 Typhon fake    pre: bossQ pushed to stage 4's zero line, aggro force TyphonHead 2;
#      death          action: boss phase 5; post: both seats polymorphed (D081-1), capture point
#                     progress with only seat 2 in the circle
# -SerialTrace <dir>: each item's action is also traced for tools/research/serialcheck.py (D076):
# `trio serialtrace on run=<item>` with the recording (after the pre-state), dumped to <dir>\<item>.
param([string]$Out = "$env:TEMP\h2t-bossmp-live", [string]$Label = 'bossmp', [string[]]$Only = @(), [switch]$Publish,
    [string]$SerialTrace = '')
. "$PSScriptRoot\..\seatctx\p4-common.ps1"

$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$Guardians = @{
    I = @{ map = 'I_Boss01'; pre = 'I_PreBoss01'; boss = 'Chronos'; cp = 'bossI'; set = @() }
    N = @{ map = 'N_Boss01'; pre = 'N_PreBoss01'; boss = 'Polyphemus'; cp = 'bossN'; set = @() }
    F = @{ map = 'F_Boss01'; pre = 'F_PreBoss01'; boss = 'Hecate'; cp = 'bossF'; set = @('--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true') }
    # Typhon's fake death (stage 5) exists only with the Vow of Rivals: retail SetupEvents gives the head
    # Phases = 2 under NamedRequirements BossDifficultyActive (IsBossDifficultyShrineUpgradeActive,
    # ShrineLogic.lua:939: BossDifficultyShrineUpgrade >= EnteredBiomes); the pre-state writes the vow. With it the
    # retail door leads to Q_Boss02 (Q_Boss01 has NamedRequirementsFalse BossDifficultyActive, RoomDataQ.lua:1994),
    # where Chronos (793226) stands for TyphonChronosStageTransition (run 8: Q_Boss01 + vow has no Chronos).
    Q = @{ map = 'Q_Boss02'; pre = 'Q_PreBoss01'; boss = 'TyphonHead'; cp = 'bossQ2vow'; set = @('--set', 'GameState.ShrineUpgrades.BossDifficultyShrineUpgrade=4') }
}
$script:rows = New-Object Collections.Generic.List[object]
$script:videos = @()
$script:recording = $null

function Want([string]$Item) { return $Only.Count -eq 0 -or $Only -ccontains $Item }
function TrioSoft([string[]]$Words) { try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null } }
function Until([scriptblock]$Probe, [double]$Seconds, [int]$Ms = 200) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds $Ms } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}
function Check([string]$Item, [string]$What, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Note "ok   $Item $What | $Detail" } else { Fail "$Item $What | $Detail" }
    $script:rows.Add([ordered]@{ phase = $Item; edge = "$Item $What"; post = $Detail; ok = $Ok })
}
function StatusText { ReadShared "$trioRoot\server\profile\Hades2Together\status.txt" }
# Per seat: the test package's bossmpSeat rows (position, flags, weapons, blocks, polymorph).
function Seats {
    $r = Trio @('bossmp', 'status')
    $out = @{}
    foreach ($row in (Rows $r)) {
        if ($row -cmatch '\AbossmpSeat seat=(\d+) ') { $out[[int]$Matches[1]] = $row }
        if ($row -cmatch '\A(seatWorld|seatTimeScale) ') { $out[$Matches[1]] = $row }
        if ($row -cmatch '\AseatBlock') { $out['seatBlock'] = "$($out['seatBlock']) | $row" }
    }
    return $out
}
function SeatsQuiet {
    # The same without the transcript (polling).
    $ErrorActionPreference = 'Continue'
    $text = (& "$Repo\tools\h2t.ps1" trio bossmp status 2>&1 | Out-String)
    $ErrorActionPreference = 'Stop'
    $out = @{}
    try { $r = $text | ConvertFrom-Json } catch { return $out }
    foreach ($row in (Rows $r)) { if ($row -cmatch '\AbossmpSeat seat=(\d+) ') { $out[[int]$Matches[1]] = $row } }
    return $out
}
function Pos([string]$Row) { return @([double](Field $Row 'x'), [double](Field $Row 'y')) }
function Dist($a, $b) { return [Math]::Sqrt([Math]::Pow($a[0] - $b[0], 2) + [Math]::Pow($a[1] - $b[1], 2)) }
function ViewLine([int]$Seat, [string]$Head) {
    $text = ReadShared "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt"
    return @($text -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
}
# Guest presentation (rule 9) for an item: puppets, viewGuard delta, own-seat error now against its threshold.
function GuestRule9([string]$Item, [switch]$OwnSettled) {
    foreach ($seat in 1, 2) {
        $v = GuestView $seat
        $delta = $v.errors - $script:guestErrors0[$seat]
        $own = ViewLine $seat 'ownSeat'
        $settled = $true
        if ($OwnSettled) {
            $settled = Until { $o = ViewLine $seat 'ownSeat'; $e = Num (Field $o 'errNow'); $t = Num (Field $o 'threshold'); $e -ne $null -and $t -ne $null -and $e -le $t } 8
            $own = ViewLine $seat 'ownSeat'
        }
        Check $Item "guest $seat presents (puppets>0, viewGuard+0$(if ($OwnSettled) { ', own error within threshold' }))" ($v.puppets -gt 0 -and $delta -eq 0 -and $settled) "puppets=$($v.puppets) viewGuard+$delta errNow=$(Field $own 'errNow') errP95=$(Field $own 'errP95') threshold=$(Field $own 'threshold') snap=$(Field $own 'snap') pausedBy=$(Field $own 'pausedBy')"
    }
}
# Server body of a seat (dev/status.lua bodies line).
function Body([int]$Seat) {
    $line = Line 'bodies'
    if ($line -cmatch "(?:\A|\s)$Seat`:(\S+):(\S+) id=(\d+):x=(-?\d+):y=(-?\d+)(?: appliedSeq=(\d+))?") {
        return [ordered]@{ input = $Matches[2]; x = [int]$Matches[4]; y = [int]$Matches[5]; applied = [int]$Matches[6] }
    }
    return [ordered]@{ x = 0; y = 0; applied = 0; line = $line }
}
$script:dir = @{ 1 = 1; 2 = 1 }
# Move probe (P7): trio input <seat> <dir> 0 <seconds>; read back once the guest's script ended and the
# server applied every frame it sent. Returns the signed displacement along the probe's direction.
function MoveProbe([int]$Seat, [double]$Seconds = 0.6) {
    $d = $script:dir[$Seat]
    $before = Body $Seat
    $run0 = Field (ViewLine $Seat 'ownInput') 'run'
    $null = Trio @('input', "$Seat", "$d", '0', "$Seconds")
    $deadline = (Get-Date).AddSeconds(10)
    do { $g = ViewLine $Seat 'ownInput' } while ((Get-Date) -lt $deadline -and ((Field $g 'run') -ceq $run0 -or (Field $g 'active') -cne 'false'))
    $sent = [int](Field $g 'sentSeq')
    $deadline = (Get-Date).AddSeconds(5)
    do { $after = Body $Seat } while ((Get-Date) -lt $deadline -and $after.applied -lt $sent)
    $dx = ($after.x - $before.x) * $d
    Note "probe seat $Seat dir=$d`: x $($before.x) -> $($after.x) (dx=$dx) sentSeq=$sent appliedSeq=$($after.applied)"
    if ($dx -ge 60) { $script:dir[$Seat] = -$d }
    return $dx
}
# Both seats' probes started together (same input, same moment): { seat -> dx }.
function MoveBoth([double]$Seconds = 0.6) {
    $before = @{ 1 = Body 1; 2 = Body 2 }
    $runs = @{ 1 = Field (ViewLine 1 'ownInput') 'run'; 2 = Field (ViewLine 2 'ownInput') 'run' }
    foreach ($seat in 1, 2) { $null = Trio @('input', "$seat", "$($script:dir[$seat])", '0', "$Seconds") }
    $out = @{}
    foreach ($seat in 1, 2) {
        $deadline = (Get-Date).AddSeconds(10)
        do { $g = ViewLine $seat 'ownInput' } while ((Get-Date) -lt $deadline -and ((Field $g 'run') -ceq $runs[$seat] -or (Field $g 'active') -cne 'false'))
        $sent = [int](Field $g 'sentSeq')
        $deadline = (Get-Date).AddSeconds(5)
        do { $after = Body $seat } while ((Get-Date) -lt $deadline -and $after.applied -lt $sent)
        $out[$seat] = ($after.x - $before[$seat].x) * $script:dir[$seat]
        $own = ViewLine $seat 'ownSeat'
        Note "  seat $seat dir=$($script:dir[$seat]): server x $($before[$seat].x) -> $($after.x) sentSeq=$sent appliedSeq=$($after.applied) input=$($after.input) | guest local=$(Field $own 'local') authority=$(Field $own 'authority') pausedBy=$(Field $own 'pausedBy')"
        if ($out[$seat] -ge 30) { $script:dir[$seat] = -$script:dir[$seat] }
    }
    Note "probe both ($Seconds s): seat1 dx=$($out[1]) seat2 dx=$($out[2])"
    return $out
}
function FreeDirections {
    foreach ($seat in 1, 2) {
        $dx = MoveProbe $seat
        if ($dx -lt 60) { $script:dir[$seat] = -$script:dir[$seat]; $dx = MoveProbe $seat }
        if ($dx -lt 60) { Note "pre: seat $seat moves in neither direction" }
    }
}
# A playing dialogue (the boss's intro or outro) is advanced by CLI until $Words (a trio wait) holds.
function Advance-Until([string[]]$Words, [int]$Seconds = 90) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        if (TrioSoft (@('wait') + $Words + @('--timeout', '3'))) { return $true }
        $talk = TrioSoft @('wait', 'talk=playing', '--timeout', '1')
        $stock = TrioSoft @('wait', 'dialogue=playing', '--timeout', '1')
        if ($talk -or $stock) { foreach ($seat in 1, 2) { $null = TrioSoft @('talk', "$seat", 'advance') } }
    } while ((Get-Date) -lt $deadline)
    return $false
}
function Enter-Boss($g) {
    $r = TrioSoft @('reset', $g.cp)
    if (!$r) {
        Note "checkpoint $($g.cp) missing: reset new $($g.pre) --preset P2, enter $($g.map), save it"
        $null = Trio (@('reset', 'new', $g.pre, '--preset', 'P2') + $g.set)
        $null = Trio @('wait', "guests=$($g.pre)", '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('enter', $g.map)
    }
    $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
    $null = Advance-Until @('boss', 'stage', '>=', '1', '--unit', $g.boss)
    $null = TrioSoft @('wait', 'dialogue=idle', '--timeout', '30')
    $null = TrioSoft @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $g.boss, '--timeout', '30')
    if (!$r) { $null = TrioSoft @('checkpoint', 'save', $g.cp) }
    $null = Trio @('god', 'all', 'lock')
}
function BossUnit([string]$Unit) { return (Trio @('boss', 'status', '--unit', $Unit)).server.units | Select-Object -First 1 }
function Stage($g) { return BossUnit $g.boss }
# CLI pre-state: retail Damage over each line until the boss's stage is $Stage.
function Push-Stage($g, [int]$Stage) {
    for ($i = 0; $i -lt 10; $i++) {
        $u = Stage $g
        if ([int]$u.stage -ge $Stage) { return $u }
        # A stage transition can keep the guardian invulnerable for long (the vow Typhon's summon
        # presentation, run 9): wait for it, and a crossing blocked by it is tried again.
        $null = Advance-Until @('boss', 'invulnerable', '==', 'none', '--unit', $g.boss) 150
        $null = TrioSoft @('boss', 'phase', "$([int]$u.stage + 1)", '--unit', $g.boss, '--timeout', '30')
    }
    return Stage $g
}
function StartRecord([string]$Item) {
    $r = TrioSoft @('record', 'start', "$Label-$Item")
    if (!$r) { Check $Item 'recording started (D042)' $false 'record start failed' } else { $script:recording = $Item }
    if ($SerialTrace) { $null = Trio @('serialtrace', 'on', "run=$Item") }
}
function StopRecord {
    if (!$script:recording) { return }
    $item = $script:recording; $script:recording = $null
    if ($SerialTrace) {
        $null = TrioSoft @('serialtrace', 'dump', (Join-Path $SerialTrace $item))
        $null = TrioSoft @('serialtrace', 'off')
    }
    $r = TrioSoft @('record', 'stop')
    $script:videos += [ordered]@{ item = $item; file = $(if ($r) { $r.file } else { $null }) }
}
function Advance-Talk { if (TrioSoft @('wait', 'talk=playing', '--timeout', '0.3')) { foreach ($seat in 1, 2) { $null = TrioSoft @('talk', "$seat", 'advance') } } }
function NotifyRow { return @((Rows (Trio @('bossmp', 'status'))) | Where-Object { $_ -cmatch '\AbossmpNotify ' })[0] }
function Where50059 { return (Trio @('bossmp', 'where', '50059')).header }
function StateValue([string]$Path) { return (Trio @('state', 'get', $Path)).values.$Path }
function Seats-Note([string]$Tag) { $s = Seats; Note "seats $Tag`: 1: $($s[1]) | 2: $($s[2]) | $($s.seatWorld) | $($s.seatTimeScale) | blocks: $($s.seatBlock)"; return $s }

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('godkeep', 'on')
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }

    if (Want 'L1') {
        # ---- L1: Chronos phase 1 -> 2 moves every seat to the new arena (D081-4, R1/R7) ----------
        $g = $Guardians.I
        Note "`n## L1 克洛诺斯 1->2 换阶段"
        Enter-Boss $g
        $u = Push-Stage $g 4
        Note "L1 pre: stage $($u.stage) hp=$($u.hp) phase=$($u.phase)"
        $t1 = Trio @('teleport', '1', 'near', 'Chronos', '350')
        $s0 = Seats
        $p1 = Pos $s0[1]
        $null = Trio @('teleport', '2', "$([int]($p1[0] + 700)),$([int]$p1[1])")
        $null = Trio @('aggro', 'force', 'Chronos', '2')
        $picked = Until { (Line 'aggroEnemy') -cmatch 'why=forced' -and (Line 'aggroEnemy') -cmatch 'lastPick=2' } 30
        $pre = Seats-Note 'L1 pre'
        Check 'L1' 'pre: Chronos aims at seat 2 (aggro force, a decision made after it)' $picked "$(Line 'aggroEnemy')"
        StartRecord 'L1'
        $null = Trio @('boss', 'phase', '5', '--unit', 'Chronos', '--seat', '1', '--timeout', '30')
        # During the transition: both seats invulnerable and blocked (D081-3).
        $both = Until { $s = SeatsQuiet; "$($s[1])" -cmatch 'inv=\S*ChronosPhaseTransition' -and "$($s[2])" -cmatch 'inv=\S*ChronosPhaseTransition' } 10
        $during = Seats-Note 'L1 during'
        Check 'L1' 'during: both seats invulnerable (ChronosPhaseTransition)' $both "1: $(Field $during[1] 'inv') 2: $(Field $during[2] 'inv')"
        Check 'L1' 'during: both seats blocked (stock:ChronosPhaseTransition)' ("$(Field $during[1] 'blk')" -cmatch 'ChronosPhaseTransition' -and "$(Field $during[2] 'blk')" -cmatch 'ChronosPhaseTransition') "1: $(Field $during[1] 'blk') 2: $(Field $during[2] 'blk')"
        # The transition plays Chronos' phase-change lines (PlayTextLines, a shared dialogue that waits for
        # its initiator's Continue, D079): advanced by CLI, as every boss dialogue in the pre-states.
        $done = Until {
            $s = SeatsQuiet
            if ("$($s[1])$($s[2])" -cmatch 'talk|PlayTextLines') { foreach ($seat in 1, 2) { $null = TrioSoft @('talk', "$seat", 'advance') } }
            (Field $s[1] 'inv') -ceq 'none' -and (Field $s[2] 'inv') -ceq 'none' -and (Field $s[1] 'blk') -ceq 'none' -and (Field $s[2] 'blk') -ceq 'none' } 60 500
        $post = Seats-Note 'L1 post'
        $u = Stage $g
        $q1 = Pos $post[1]; $q2 = Pos $post[2]
        Check 'L1' 'post: phase 2 stage 5' ([int]$u.stage -ge 5 -and "$($u.phase)" -ceq '2') "stage=$($u.stage) phase=$($u.phase) hp=$($u.hp)"
        Check 'L1' 'post: both released (invulnerable none, no block)' $done "1: inv=$(Field $post[1] 'inv') blk=$(Field $post[1] 'blk') 2: inv=$(Field $post[2] 'inv') blk=$(Field $post[2] 'blk')"
        Check 'L1' 'post: both seats moved to the new arena (>500 from where they stood)' ((Dist $q1 $p1) -gt 500 -and (Dist $q2 (Pos $pre[2])) -gt 500) "seat1 $($p1 -join ',') -> $($q1 -join ','); seat2 $((Pos $pre[2]) -join ',') -> $($q2 -join ',')"
        Check 'L1' 'post: the seats stand together at the landing point (ring 150)' ((Dist $q1 $q2) -lt 400) "distance $([int](Dist $q1 $q2))"
        Note "L1 seatWorld: $($post.seatWorld)"
        $cam = Trio @('camera')
        Check 'L1' 'post: both guest cameras frame both seats' ("$($cam.guest1)" -cmatch 'seats=(1,2|2,1) ' -and "$($cam.guest2)" -cmatch 'seats=(1,2|2,1) ') "guest1: $($cam.guest1) | guest2: $($cam.guest2)"
        GuestRule9 'L1' -OwnSettled
        $null = Trio @('aggro', 'force', 'off')
        StopRecord
    }

    if (Want 'L2') {
        # ---- L2: Polyphemus grabs seat 2: only seat 2 is held, seat 1 moves (M1/R2/R3) -------------
        $g = $Guardians.N
        Note "`n## L2 波吕斐摩斯抓取席 2"
        Enter-Boss $g
        $null = Trio @('teleport', '1', 'near', 'Polyphemus', '900')
        $null = Trio @('teleport', '2', 'near', 'Polyphemus', '200')
        FreeDirections
        $null = Trio @('teleport', '2', 'near', 'Polyphemus', '200')
        $null = Trio @('aggro', 'force', 'Polyphemus', '2')
        $pre = Seats-Note 'L2 pre'
        StartRecord 'L2'
        $grabbed = $false
        for ($try = 0; $try -lt 3 -and !$grabbed; $try++) {
            $null = Trio @('boss', 'weapon', 'PolyphemusPlayerGrab', '--unit', 'Polyphemus')
            $grabbed = Until { "$(Field (SeatsQuiet)[2] 'blk')" -cmatch 'PolyphemusPlayerGrab' } 15 100
            if (!$grabbed) { $null = Trio @('teleport', '2', 'near', 'Polyphemus', '200') }
        }
        $during = Seats-Note 'L2 during'
        Check 'L2' 'action: Polyphemus grabbed seat 2 (its own AI, forced weapon)' $grabbed "2: blk=$(Field $during[2] 'blk')"
        Check 'L2' 'during: seat 1 not blocked' ((Field $during[1] 'blk') -ceq 'none') "1: blk=$(Field $during[1] 'blk')"
        if ($grabbed) {
            $seen = Until { "$(Field (ViewLine 2 'seatHud') 'blk')" -cmatch 'PolyphemusPlayerGrab' } 3 100
            $hud = ViewLine 2 'seatHud'; $own = ViewLine 2 'ownSeat'; $hud1 = ViewLine 1 'seatHud'
            Check 'L2' 'during: guest 2 sees its block and pauses, guest 1 none' ($seen -and "$(Field $hud1 'blk')" -ceq 'none') "guest2 seatHud blk=$(Field $hud 'blk') pausedBy=$(Field $own 'pausedBy') | guest1 blk=$(Field $hud1 'blk')"
            $dx = MoveProbe 1 0.5
            Check 'L2' 'during: seat 1 moves (>= 60)' ($dx -ge 60) "dx=$dx"
        }
        $free = Until { (Field (SeatsQuiet)[2] 'blk') -ceq 'none' } 20 250
        $post = Seats-Note 'L2 post'
        Check 'L2' 'post: seat 2 released' $free "2: blk=$(Field $post[2] 'blk')"
        Check 'L2' 'post: seat 2 thrown (moved > 100 from the grab start)' ((Dist (Pos $post[2]) (Pos $pre[2])) -gt 100) "$((Pos $pre[2]) -join ',') -> $((Pos $post[2]) -join ',')"
        $null = Trio @('aggro', 'force', 'off')
        # Beside seat 1 (900 from the boss, it moved freely in the during probe): 'near Polyphemus'
        # put seat 2 wherever the boss stood then - against a wall in 3 of 4 traced runs (serialcheck).
        $null = TrioSoft @('teleport', '2', 'near', 'seat:1', '150')
        $dx2 = MoveProbe 2 0.5
        if ($dx2 -lt 60) { $script:dir[2] = -$script:dir[2]; $dx2 = MoveProbe 2 0.5 }
        Check 'L2' 'post: seat 2 moves again' ($dx2 -ge 60) "dx=$dx2"
        GuestRule9 'L2' -OwnSettled
        StopRecord
    }

    if (Want 'L3') {
        # ---- L3: Hecate's polymorph on seat 2 (R6; the native guest unit's weapons) ----------------
        $g = $Guardians.F
        Note "`n## L3 赫卡忒变形席 2"
        Enter-Boss $g
        $null = Trio @('teleport', '1', 'near', 'Hecate', '600')
        $null = Trio @('teleport', '2', 'near', 'seat:1', '300')
        FreeDirections
        $pre = Seats-Note 'L3 pre'
        StartRecord 'L3'
        $null = Trio @('effect', '2', 'HecatePolymorphStun', '--from', 'Hecate')
        $on = Until { "$((SeatsQuiet)[2])" -cmatch 'HostilePolymorph=true' } 5
        $during = Seats-Note 'L3 during'
        Check 'L3' 'post: seat 2 polymorphed (its HostilePolymorph, P4 per seat)' $on "2: $($during[2])"
        Check 'L3' 'post: seat 1 untouched' ("$($during[1])" -cnotmatch 'HostilePolymorph=true') "1: $($during[1])"
        Note "L3 seat 2 weapons (retail table): $(Field $during[2] 'weapons') | seat 1: $(Field $during[1] 'weapons')"
        $dx = MoveProbe 2 0.6
        Check 'L3' 'during: polymorphed seat 2 still moves' ($dx -ge 20) "dx=$dx"
        $dx1 = MoveProbe 1 0.6
        Check 'L3' 'during: seat 1 moves normally' ($dx1 -ge 60) "dx=$dx1"
        $off = Until { "$((SeatsQuiet)[2])" -cnotmatch 'HostilePolymorph=true' } 20 500
        $post = Seats-Note 'L3 post'
        Check 'L3' 'post: the polymorph ends (12 s retail duration)' $off "2: $($post[2])"
        GuestRule9 'L3' -OwnSettled
        StopRecord
    }

    if (Want 'L4') {
        # ---- L4: the fog emitter is hittable while any seat is in its fog (D081-2, M3/R4) ------------
        Note "`n## L4 雾发射器：任一席在雾内即可被打"
        $null = Trio @('reset', 'new', 'F_MiniBoss02', '--preset', 'P2')
        $null = Trio @('wait', 'guests=F_MiniBoss02', '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('wait', 'boss', 'hp', '>', '0', '--unit', 'FogEmitter_Elite', '--timeout', '30')
        $null = TrioSoft @('env', 'keep-one')
        $null = Trio @('teleport', '1', 'near', 'FogEmitter_Elite', '1600')
        $s = Seats; $p1 = Pos $s[1]
        $null = Trio @('teleport', '2', "$([int]($p1[0] + 3200)),$([int]$p1[1])")
        $outside = Until { (BossUnit 'FogEmitter_Elite').invulnerable -cne 'none' } 10 500
        $u0 = (BossUnit 'FogEmitter_Elite')
        $null = Seats-Note 'L4 pre'
        Check 'L4' 'pre: both seats outside the fog: emitter invulnerable' $outside "invulnerable=$($u0.invulnerable) hp=$($u0.hp)"
        StartRecord 'L4'
        $null = Trio @('teleport', '2', 'near', 'FogEmitter_Elite', '150')
        $in = Until { (BossUnit 'FogEmitter_Elite').invulnerable -ceq 'none' } 10 300
        $u1 = (BossUnit 'FogEmitter_Elite')
        $mid = Seats-Note 'L4 seat 2 in fog'
        Check 'L4' 'action: seat 2 alone enters the fog: emitter vulnerable (notifyAny)' $in "invulnerable=$($u1.invulnerable) $($mid.seatWorld)"
        $hit = Trio @('boss', 'hp', "$([int][double]$u1.hp - 50)", '--unit', 'FogEmitter_Elite', '--seat', '2')
        $u2 = (BossUnit 'FogEmitter_Elite')
        $d = @($hit.damage)[0]
        Check 'L4' 'post: seat 2''s hit lands (hp or armor dropped)' (([double]$u2.hp + [double]$u2.armor) -lt ([double]$u1.hp + [double]$u1.armor)) "hp $($u1.hp) -> $($u2.hp), armor $($u1.armor) -> $($u2.armor), damage stop=$($d.stop) armorDealt=$($d.armorDealt)"
        $null = Trio @('teleport', '2', "$([int]($p1[0] + 3200)),$([int]$p1[1])")
        $back = Until { (BossUnit 'FogEmitter_Elite').invulnerable -cne 'none' } 10 300
        $u3 = (BossUnit 'FogEmitter_Elite')
        Check 'L4' 'post: every seat out again: invulnerable (notifyAll)' $back "invulnerable=$($u3.invulnerable)"
        GuestRule9 'L4' -OwnSettled
        StopRecord
    }

    if (Want 'L5') {
        # ---- L5: Chronos' time slow reaches both seats and the guests' predictions (M4/R8) ---------
        $g = $Guardians.I
        Note "`n## L5 克洛诺斯减速"
        Enter-Boss $g
        $u = Push-Stage $g 5
        $null = Advance-Until @('boss', 'invulnerable', '==', 'none', '--unit', $g.boss) 60
        Note "L5 pre: stage $($u.stage) phase=$($u.phase)"
        $null = Trio @('teleport', '1', 'near', 'Chronos', '500')
        $null = Trio @('teleport', '2', 'near', 'seat:1', '300')
        FreeDirections
        $base = MoveBoth 1.5
        StartRecord 'L5'
        # Native layer: HeroTeam's engine multiplier alone (past every hook and the Lua state).
        $null = Trio @('bossmp', 'heroteam', '0.3')
        $native = MoveBoth 1.5
        $null = Trio @('bossmp', 'heroteam', '1')
        $r1 = if ($base[1]) { $native[1] / $base[1] } else { 0 }; $r2 = if ($base[2]) { $native[2] / $base[2] } else { 0 }
        Note ("L5 native HeroTeam 0.3: seat1 ratio {0:N2} seat2 ratio {1:N2} (base {2}/{3}, slowed {4}/{5})" -f $r1, $r2, $base[1], $base[2], $native[1], $native[2])
        Check 'L5' 'native: HeroTeam multiplier slows the retail unit (seat 1)' ($r1 -lt 0.6) ("ratio {0:N2}" -f $r1)
        Note ("L5 native: the guest unit is {0} by HeroTeam (ratio {1:N2})" -f $(if ($r2 -lt 0.6) { 'slowed' } else { 'NOT slowed' }), $r2)
        $null = Trio @('aggro', 'force', 'Chronos', '1')
        $slow = $false
        for ($try = 0; $try -lt 3 -and !$slow; $try++) {
            $null = Trio @('boss', 'weapon', 'ChronosUltimate', '--unit', 'Chronos')
            $slow = Until { (Line 'seatTimeScale') -cmatch 'tm=0\.3' } 25 200
        }
        $s = Seats-Note 'L5 slowed'
        Check 'L5' 'action: Chronos fired his time slow (seatTimeScale tm=0.3)' $slow "$($s.seatTimeScale)"
        Check 'L5' 'post: the guest seat''s unit got the multiplier' ("$($s.seatTimeScale)" -cmatch 'applied=seat2:0\.3') "$($s.seatTimeScale)"
        foreach ($seat in 1, 2) {
            $ok = Until { (Field (ViewLine $seat 'ownTimeScale') 'value') -ceq '0.3' } 5
            Check 'L5' "post: guest $seat's local hero runs at 0.3 (snap2 room.tm)" $ok "$(ViewLine $seat 'ownTimeScale')"
        }
        $slowed = MoveBoth 1.5
        $q1 = if ($base[1]) { $slowed[1] / $base[1] } else { 0 }; $q2 = if ($base[2]) { $slowed[2] / $base[2] } else { 0 }
        Check 'L5' 'post: both seats move at about 0.3 (same input, ratio < 0.6)' ($q1 -lt 0.6 -and $q2 -lt 0.6 -and $q1 -gt 0 -and $q2 -gt 0) ("seat1 {0:N2} seat2 {1:N2}" -f $q1, $q2)
        GuestRule9 'L5' -OwnSettled
        $end = Until { (Line 'seatTimeScale') -cmatch 'tm=1 ' } 20 500
        Check 'L5' 'post: the slow ends, back to 1 everywhere' ($end -and (Until { (Field (ViewLine 2 'ownTimeScale') 'value') -ceq '1' } 5)) "$(Line 'seatTimeScale') | guest2 $(ViewLine 2 'ownTimeScale')"
        $null = Trio @('aggro', 'force', 'off')
        StopRecord
    }

    if (Want 'L6') {
        # ---- L6: Typhon's fake death: every seat polymorphed and walked to the circle, any seat advances it ----
        $g = $Guardians.Q
        Note "`n## L6 提丰假死"
        Enter-Boss $g
        $vow = Trio @('state', 'get', 'GameState.ShrineUpgrades.BossDifficultyShrineUpgrade', 'CurrentRun.EnteredBiomes')
        $u = Stage $g
        Check 'L6' 'pre: the vow makes the head two-phase (Phases=2)' ("$($u.phases)" -ceq '2') "phases=$($u.phases) $($vow.values | ConvertTo-Json -Compress)"
        # Native: NotifyOutsideDistanceAll with a Timeout (the capture tick) and NotifyWithinDistanceAny (DestinationIds = the seats).
        # After a checkpoint restore seat 2's unit binds a moment later (run 12): the probe needs both seats.
        $ready = Until { [bool](TrioSoft @('bossmp', 'notify', 'outside', '5000', '0.5')) } 30 1000
        if (!$ready) { throw 'L6 pre: the native probe never saw two live seats' }
        $fired = Until { "$(NotifyRow)" -cmatch 'fired=true' } 5 300
        $row = NotifyRow
        Check 'L6' 'native: NotifyOutsideDistanceAll keeps its Timeout (fires as a timeout while every seat is inside)' ($fired -and $row -cmatch 'timeout=true') "$row"
        $null = Trio @('bossmp', 'notify', 'within', '100', '5')
        $fired = Until { "$(NotifyRow)" -cmatch 'kind=within fired=true' } 5 300
        $row = NotifyRow
        Check 'L6' 'native: NotifyWithinDistanceAny over the seats fires when one is within (not by timeout)' ($fired -and $row -cmatch 'timeout=false') "$row"
        $u = Push-Stage $g 4
        Note "L6 pre: stage $($u.stage) phase=$($u.phase)/$($u.phases)"
        $null = Trio @('teleport', '1', 'near', 'TyphonHead', '700')
        $null = Trio @('teleport', '2', 'near', 'seat:1', '300')
        $null = Trio @('aggro', 'force', 'TyphonHead', '2')
        $null = Until { (Line 'aggroEnemy') -cmatch 'why=forced' } 20
        $null = Seats-Note 'L6 pre'
        $null = Advance-Until @('boss', 'invulnerable', '==', 'none', '--unit', $g.boss) 150
        StartRecord 'L6'
        # One action: retail Damage over stage 4's zero line (a phase line with the vow). A hit that the
        # stage's own transition still blocks is tried again (run 10).
        # Each crossing takes ~5000 hp off the vow head (run 13: 24999 -> 20169 -> 14879 -> 9819):
        # tried until the stage moves.
        for ($try = 0; $try -lt 10; $try++) {
            # No attacker (as Push-Stage): a seat's hits on the vow head at this stage barely land (run 11:
            # 24999 -> 24309 over three crossings); the transition's seat is the AI's target (aggro force 2).
            if (TrioSoft @('boss', 'phase', '5', '--unit', 'TyphonHead', '--timeout', '10')) { break }
            $null = Advance-Until @('boss', 'invulnerable', '==', 'none', '--unit', $g.boss) 60
        }
        # The fake death plays shared lines (PlayTextLines, waits for Continue): advanced by CLI while waiting.
        $both = Until { Advance-Talk; $s = SeatsQuiet; "$($s[1])" -cmatch 'HostilePolymorph=true' -and "$($s[2])" -cmatch 'HostilePolymorph=true' } 60 500
        $s = Seats-Note 'L6 polymorph'
        Check 'L6' 'post: both seats polymorphed (D081-1, ApplyEffect fanned out)' $both "1: HostilePolymorph=$(Field $s[1] 'HostilePolymorph') 2: HostilePolymorph=$(Field $s[2] 'HostilePolymorph') | $($s.seatWorld)"
        # MoveHeroToRoomPosition (50059) per seat: the retail mover and the native guest unit's own mover.
        $walked = Until { Advance-Talk; $w = Where50059; [double](Field $w 'seat1') -lt 450 -and [double](Field $w 'seat2') -lt 450 } 30 500
        $w = Where50059
        Check 'L6' 'post: every seat walked to the circle (MoveHeroToRoomPosition per seat, guest unit included)' $walked "$w | $(Line 'seatWorld')"
        $null = Advance-Until @('dialogue=idle') 40
        $cp = 'CurrentRun.CurrentRoom.Encounter.CapturePointProgress'
        $started = Until { Advance-Talk; "$(StateValue $cp)" -cmatch '\A\d' } 60 500
        Check 'L6' 'post: the capture challenge started' $started "progress=$(StateValue $cp)"
        $id = StateValue 'CurrentRun.CurrentRoom.Encounter.CapturePointId'
        $null = Trio @('teleport', '1', 'near', 'TyphonHead', '1800')
        # The capture point is a spawned obstacle teleport's lookup does not track (run 14): its position.
        $where = (Trio @('bossmp', 'where', "$id")).header
        $null = Trio @('teleport', '2', "$([int](Field $where 'x')),$([int](Field $where 'y'))")
        $where = (Trio @('bossmp', 'where', "$id")).header
        $v0 = [double](StateValue $cp)
        $grew = Until { [double](StateValue $cp) -ge $v0 + 3 } 15 1000
        Check 'L6' 'post: seat 2 alone in the circle advances the capture point (Any/All with the Timeout tick)' $grew "progress $v0 -> $(StateValue $cp) | $where | $(Line 'seatWorld')"
        $null = Trio @('teleport', '2', 'near', 'TyphonHead', '1800')
        # Retail TrackChronosPolymorphChallengeProgressReal (EncounterLogic.lua:2660-2710) only waits outside the
        # circle (no decrement, unlike the anomaly's TrackCapturePointChallengeProgressReal): with every seat
        # out the progress holds (run 15 read 23 -> 23 over 10 s).
        $v2 = [double](StateValue $cp)
        $moved = Until { [double](StateValue $cp) -ne $v2 } 6 1000
        Check 'L6' 'post: every seat out: the progress holds (retail: no tick outside)' (!$moved) "progress $v2 -> $(StateValue $cp)"
        GuestRule9 'L6'
        $null = Trio @('aggro', 'force', 'off')
        StopRecord
    }

    if (Want 'D6') {
        # ---- D6 (diagnosis, lead): how much a seat's hit takes off the vow Typhon head, stage 1 and stage 4 ----
        # attacker seat 1 (the retail unit's seat = retail single-player's hero), seat 2 (a guest), none;
        # retail CalculateDamageMultipliers in the attacker's context and one retail Damage of 1000 each.
        $g = $Guardians.Q
        Note "`n## D6 誓约提丰头的伤害（诊断）"
        Enter-Boss $g
        StartRecord 'D6'
        foreach ($stage in 1, 2) {
            $u = Push-Stage $g $stage
            $null = Advance-Until @('boss', 'invulnerable', '==', 'none', '--unit', $g.boss) 150
            # stage 2: sampled over time (run 17: a 1000 hit took 0 with multipliers 1, invulnerable none)
            $samples = if ($stage -eq 2) { @('1', '2', 'none', '1', '2', 'none', '1', '1', '1', '1') } else { @('1', '2', 'none') }
            foreach ($who in $samples) {
                Start-Sleep -Milliseconds 500
                $r = TrioSoft @('bossmp', 'damage', 'TyphonHead', $who, '1000')
                $row = if ($r) { $r.header } else { 'no reply' }
                Note "D6 stage $stage attacker=$who`: $row"
                Check 'D6' "stage $stage attacker $who readback" ([bool]$r) "$row"
            }
        }
        StopRecord
    }

    $null = Trio @('godkeep', 'off')
    $end = (Rows (Trio @('seatctx', 'status'))) -join "`n"
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    Note "end: $end"
    Note "seatWorld: $(Line 'seatWorld') | $(Line 'seatTimeScale')"
    Note "hooks: $(Line 'hooks')"
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    StopRecord
    # The instances' logs and status files before trio run's end check restarts a stopped one (run 7: lost).
    try {
        $logs = Join-Path $Out 'logs'
        $null = New-Item -ItemType Directory -Force -Path $logs
        foreach ($inst in 'server', 'guest1', 'guest2') {
            foreach ($rel in @('Ship\Hades II.log', 'profile\Hades2Together\status.txt', 'profile\Hades2Together\view-status.txt')) {
                $src = "$trioRoot\$inst\$rel"
                if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination "$logs\$inst-$(Split-Path $rel -Leaf)" -Force }
            }
        }
    } catch { Note "log copy failed: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
    # Readbacks and publishing are rebuilt from live.md (tools/trio/publish-bossmp.ps1), so a run
    # that stopped early can be published the same way afterwards.
    if ($Publish) {
        try { & "$PSScriptRoot\publish-bossmp.ps1" -Out $Out | ForEach-Object { Note "publish: $_" } } catch { Note "publish failed: $_" }
    }
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall bossmp checks passed"
