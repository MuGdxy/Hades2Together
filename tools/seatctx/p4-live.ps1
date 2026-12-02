# D047 P4 live readbacks on the resident trio: per-seat world fields
# (docs/seat-context.md §11). Run inside the lock (reload of this checkout first):
#   .\tools\h2t.ps1 trio run --owner p4 --expect 15m --wait 900 --cmd "& .\tools\seatctx\p4-live.ps1 -Out <dir>"
#
# Every test is "pre-state (CLI) -> one action -> post-state readback"
# (docs/testing.md); waits poll state with a timeout.
#   F1  pre: cleared F_Combat02, god off, both seats 30/30, both sums 0
#       action: trio hurt 1 10 2 10 (both stock Damage calls in one server step)
#       post: neither seat has a frame (each 10 < retail threshold max(30*0.25,15)=15;
#             a shared sum would be 20 and give seat 2 a frame), sums 1:10 2:10,
#             both fall back to 0 after retail's 0.6 s window; guests show their own HP.
#   F2  pre: F1 post with HP written back to 30/30 (sums 0)
#       action: trio hurt 1 10 2 10 1 10
#       post: seat 1's own 10+10 crosses 15 -> frame on its second hit; seat 2 none.
#   S   pre: god lock; both seats hold SurfacePenalty (trio trait add: stock AddTraitToHero
#       runs the trait setup in the seat's context, its SurfaceHealthPenalty starts and
#       ticks once), both cumulative equal (k), HP 30/30
#       action: god all off
#       post: two more ticks: both seats' cumulative equal and stepping by 1, each seat's
#             HP loss = sum of (1 + cumulative) over its ticks after the action (shared:
#             the value would step by 2 per round and the seats would lose different HP).
param([string]$Out = "$env:TEMP\h2t-p4-live", [string]$Label = 'p4')
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\p2-common.ps1"

$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$trioRoot = ([IO.File]::ReadAllText("$store\package\trio.json") | ConvertFrom-Json).Root
function ReadShared([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    throw "$Path stayed busy for 1 s"
}
# The game rewrites status.txt several times a second: a read can catch it
# half written (run 4 read no hooks line); retry for 2 s.
function Line([string]$Head) {
    for ($i = 0; $i -lt 20; $i++) {
        $row = @((ReadShared "$trioRoot\server\profile\Hades2Together\status.txt") -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
        if ($row) { return $row }
        Start-Sleep -Milliseconds 100
    }
    return $null
}
# Guest presentation (docs/testing.md rule 9): puppets, viewGuard errors, own HUD HP.
function GuestView([int]$Seat) {
    $text = ReadShared "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt"
    $p = @($text -split "`n" | Where-Object { $_ -cmatch '\Apuppets ' })[0]
    $v = @($text -split "`n" | Where-Object { $_ -cmatch '\AviewGuard ' })[0]
    $o = @($text -split "`n" | Where-Object { $_ -cmatch '\AownSeat ' })[0]
    return [ordered]@{ puppets = [int](Field $p 'count'); errors = [int](Field $v 'errors')
        localHp = Field $o 'hudLocalHp'; authHp = Field $o 'hudAuthHp' }
}
function Num([string]$Text) { if ($Text -cmatch '\A-?[0-9.]+\z') { return [double]$Text } return $null }
# Each guest draws puppets, no new viewGuard error, and its own HUD shows the
# server's HP for its seat (polled: the next snapshots carry it).
function CheckGuests([string]$Tag, $Hp) {
    foreach ($seat in 1, 2) {
        $deadline = (Get-Date).AddSeconds(6)
        do { $v = GuestView $seat; $okHp = !$Hp -or ((Num $v.localHp) -eq $Hp[$seat] -and (Num $v.authHp) -eq $Hp[$seat])
            if (!$okHp) { Start-Sleep -Milliseconds 200 } } while (!$okHp -and (Get-Date) -lt $deadline)
        $delta = $v.errors - $script:guestErrors0[$seat]
        Note "guest $seat view $Tag`: puppets=$($v.puppets) viewGuardErrors+$delta hudLocalHp=$($v.localHp) hudAuthHp=$($v.authHp)"
        if ($v.puppets -le 0) { Fail "$Tag`: guest $seat draws no puppet" }
        if ($delta -ne 0) { Fail "$Tag`: guest $seat viewGuard errors +$delta" }
        if (!$okHp) { Fail "$Tag`: guest $seat HUD HP $($v.localHp)/$($v.authHp), server $($Hp[$seat])" }
    }
}
# seatctx fields <key>: { seat -> value }.
function SeatField([string]$Key) {
    $r = Trio @('seatctx', 'fields', $Key)
    $out = @{}
    foreach ($row in (Rows $r)) { if ($row -cmatch "\Aseat(\d+) $Key=(\S+)") { $out[[int]$Matches[1]] = $Matches[2] } }
    return $out
}
function WaitField([string]$Key, [scriptblock]$Done, [int]$Seconds, [string]$What) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { $v = SeatField $Key; if (& $Done $v) { return $v }; Start-Sleep -Milliseconds 250 } while ((Get-Date) -lt $deadline)
    Fail "$What`: $Key stayed $(($v.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name):$($_.Value)" }) -join ',') for $Seconds s"
    return $v
}
function Hp([int]$Seat) {
    $h = Heroes "hp$Seat"
    $row = if ($Seat -eq 1) { $h.primary } else { $h.seat2 }
    return Num ((Field $row 'hp') -replace '/.*', '')
}
# One hurt part per hit: { seat; before; after; frame }.
function HurtParts([string]$Result) {
    $parts = @()
    foreach ($m in [regex]::Matches($Result, 'seat=(\d+) unit=\S+ attacker=\S+ before=(\S+) after=(\S+) frame=(\S+)')) {
        $parts += [ordered]@{ seat = [int]$m.Groups[1].Value; before = $m.Groups[2].Value; after = $m.Groups[3].Value; frame = $m.Groups[4].Value }
    }
    return $parts
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }
    Note "start: $(Line 'seatContext') | $(Line 'seatContextSeats') | $(Line 'seatFields')"

    # ---- pre-state of F1: a cleared combat room, god off, full HP, sums 0 -------------
    Note "`n## F1 two seats hurt in one server step`npre: enter F_Combat02 (god lock), env clear, god off, hp max both"
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('enter', 'F_Combat02')
    $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    $null = Trio @('env', 'clear')
    $null = Trio @('god', 'all', 'off')
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', 'max')
    $pre = WaitField 'recentHeroDamage' { param($v) $v[1] -eq '0' -and $v[2] -eq '0' } 5 'F1 pre'
    $hp1, $hp2 = (Hp 1), (Hp 2)
    Note "F1 pre: hp $hp1/$hp2 recent 1:$($pre[1]) 2:$($pre[2])"
    if ($hp1 -ne 30 -or $hp2 -ne 30) { Fail "F1 pre: hp $hp1/$hp2, expected 30/30" }

    $r = Trio @('hurt', '1', '10', '2', '10')
    Note "F1 result: $($r.result)"
    $parts = HurtParts $r.result
    if ($parts.Count -ne 2) { Fail "F1: $($parts.Count) hurt parts" }
    foreach ($p in $parts) {
        if ($p.frame -cne 'false') { Fail "F1: seat $($p.seat) got a frame from its own 10 (shared sum?)" }
        if ((Num $p.after) -ne 20) { Fail "F1: seat $($p.seat) after=$($p.after)" }
    }
    if ($r.result -cnotmatch 'recent=1:10,2:10 ') { Fail "F1: per-seat sums are not 1:10,2:10 ($($r.result))" }
    CheckGuests 'F1 post' @{ 1 = 20; 2 = 20 }
    $back = WaitField 'recentHeroDamage' { param($v) $v[1] -eq '0' -and $v[2] -eq '0' } 5 'F1 window'
    Note "F1 after retail's window: recent 1:$($back[1]) 2:$($back[2])"

    # ---- F2: seat 1 crosses its own threshold, seat 2 does not ------------------------
    Note "`n## F2 seat 1 twice, seat 2 once, one step`npre: F1 post, hp max both (sums 0)"
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', 'max')
    $r = Trio @('hurt', '1', '10', '2', '10', '1', '10')
    Note "F2 result: $($r.result)"
    $parts = HurtParts $r.result
    if ($parts.Count -ne 3) { Fail "F2: $($parts.Count) hurt parts" }
    elseif ($parts[0].frame -cne 'false' -or $parts[1].frame -cne 'false' -or $parts[2].frame -cne 'true') {
        Fail "F2: frames $($parts[0].frame)/$($parts[1].frame)/$($parts[2].frame), expected false/false/true"
    }
    if ($r.result -cnotmatch 'recent=1:0,2:10 ') { Fail "F2: sums are not 1:0,2:10 ($($r.result))" }
    CheckGuests 'F2 post' @{ 1 = 10; 2 = 20 }
    $null = WaitField 'recentHeroDamage' { param($v) $v[2] -eq '0' } 5 'F2 window'

    # ---- S: the surface curse per seat (D061-4) ---------------------------------------
    # stock AddTraitToHero runs the trait's setup in the seat's context, so each
    # seat's SurfaceHealthPenalty starts at its trait add (first tick at once).
    Note "`n## S surface curse`npre: god lock, both seats add SurfacePenalty (each seat's curse starts), hp max; action: god all off"
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('trait', '1', 'add', 'SurfacePenalty')
    $null = Trio @('trait', '2', 'add', 'SurfacePenalty')
    $c0 = WaitField 'SurfacePenaltyCumulativeDamage' { param($v) (Num $v[1]) -ge 1 -and (Num $v[2]) -ge 1 } 10 'S pre'
    Note "S pre: cumulative 1:$($c0[1]) 2:$($c0[2]) (a shared value would read 1 and 2 after the two first ticks)"
    if ($c0[1] -cne $c0[2]) { Fail "S pre: the seats' cumulative differ ($($c0[1])/$($c0[2]))" }
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', 'max')
    $before = SeatField 'SurfacePenaltyCumulativeDamage'
    $null = Trio @('god', 'all', 'off')
    $after = SeatField 'SurfacePenaltyCumulativeDamage'
    $kb, $ka = (Num $before[1]), (Num $after[1])
    Note "S action (god off): cumulative before 1:$($before[1]) 2:$($before[2]), after 1:$($after[1]) 2:$($after[2])"
    if ($before[1] -cne $before[2] -or $after[1] -cne $after[2]) { Fail "S: the seats' cumulative differ around the action" }
    # Two more ticks after the action, every 5 s (TraitData.lua:1226): each +1, damage 1 + cumulative.
    $target = $ka + 2
    $null = WaitField 'SurfacePenaltyCumulativeDamage' { param($v) (Num $v[1]) -ge $target -and (Num $v[2]) -ge $target } 20 'S'
    # HP with the cumulative read on both sides of it (a tick between the reads: read again).
    for ($try = 0; $try -lt 5; $try++) {
        Start-Sleep -Milliseconds 300
        $x = SeatField 'SurfacePenaltyCumulativeDamage'; $hp1, $hp2 = (Hp 1), (Hp 2); $y = SeatField 'SurfacePenaltyCumulativeDamage'
        if ($x[1] -ceq $y[1] -and $x[2] -ceq $y[2]) { break }
    }
    $cf = Num $x[1]
    # Damage taken after the action: ticks k+1..cf; a tick between the two action reads
    # (before/after differ) may or may not have hit: either loss is accepted.
    function Loss([double]$From, [double]$To) { $sum = 0; for ($c = $From + 1; $c -le $To; $c++) { $sum += 1 + $c }; return $sum }
    $expect = @((30 - (Loss $ka $cf)), (30 - (Loss $kb $cf))) | Select-Object -Unique
    Note "S result: cumulative 1:$($x[1]) 2:$($x[2]) hp $hp1/$hp2 (expected hp $($expect -join ' or '); a shared value would step by 2 and differ between the seats)"
    if ($x[1] -cne $x[2]) { Fail "S: cumulative 1:$($x[1]) 2:$($x[2]) differ" }
    if ($cf -lt $target) { Fail "S: cumulative $cf, expected at least $target" }
    if ($expect -notcontains $hp1 -or $expect -notcontains $hp2) { Fail "S: hp $hp1/$hp2, expected $($expect -join ' or ') each" }
    CheckGuests 'S post' @{ 1 = $hp1; 2 = $hp2 }
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('trait', '1', 'remove', 'SurfacePenalty')
    $null = Trio @('trait', '2', 'remove', 'SurfacePenalty')

    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    Note "seatFields: $(Line 'seatFields')"
    $hooks = Line 'hooks'
    Note "hooks: $hooks"
    if ($hooks -cnotmatch 'CheckInvulnerabilityFrameTrigger=seatContext(\s|$)') { Fail 'the retail iframe function is not hooked once by seatContext' }
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    try { $null = Trio @('reset', 'safe') } catch { Note "reset safe (cleanup): $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall checks passed"
