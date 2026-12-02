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
#   S   pre: both seats hold SurfacePenalty (trio trait add, stock AddTraitToHero in the
#       seat's context), god off, 30/30, cumulative unset
#       action: enter F_Reprieve01 (retail per-room trait setup starts each seat's
#       SurfaceHealthPenalty in its own context)
#       post: after two ticks each seat's CurrentRun.SurfacePenaltyCumulativeDamage = 2 and
#             HP 30-2-3 = 25 (shared: the seats would read 1,3 / 2,4 and lose 6 / 8).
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
function Line([string]$Head) {
    return @((ReadShared "$trioRoot\server\profile\Hades2Together\status.txt") -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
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
    Note "`n## S surface curse`npre: god lock, both seats add SurfacePenalty, hp max, god off; action: enter F_Reprieve01"
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('trait', '1', 'add', 'SurfacePenalty')
    $null = Trio @('trait', '2', 'add', 'SurfacePenalty')
    $c0 = SeatField 'SurfacePenaltyCumulativeDamage'
    Note "S pre: cumulative 1:$($c0[1]) 2:$($c0[2])"
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', 'max')
    $null = Trio @('god', 'all', 'off')
    $null = Trio @('enter', 'F_Reprieve01')
    $null = Trio @('wait', 'barrier=running', '--timeout', '60')
    # Retail ticks every 5 s (TraitData.lua:1226): two ticks within 15 s.
    $c = WaitField 'SurfacePenaltyCumulativeDamage' { param($v) (Num $v[1]) -ge 2 -and (Num $v[2]) -ge 2 } 20 'S'
    $hp1, $hp2 = (Hp 1), (Hp 2)
    Note "S result: cumulative 1:$($c[1]) 2:$($c[2]) hp $hp1/$hp2"
    if ((Num $c[1]) -ne 2 -or (Num $c[2]) -ne 2) { Fail "S: cumulative 1:$($c[1]) 2:$($c[2]), expected 2 each" }
    if ($hp1 -ne 25 -or $hp2 -ne 25) { Fail "S: hp $hp1/$hp2, expected 25/25 (2 + 3 each)" }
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
