# D047 P2 live: a guest seat going down in its own context, and D026 (down in
# the room it left -> back with 1 HP next room). docs/testing.md:
#   .\tools\h2t.ps1 trio run --owner p2 --expect 10m --wait 900 --cmd "& .\tools\seatctx\p2-down.ps1 -Out <dir>"
#
#   D1 pre:  room cleared by CLI (no enemy), god off and not kept, seat 2 holds
#            a Zeus boon at 1 HP (CLI hp), the primary at full HP
#      action: trio hurt 2 5 (stock Damage, no attacker: the room has no enemy)
#      post (polled): seat 2 down; the night goes on (same room, no
#            HandlingDeath, no hub, primary not down); primary HP unchanged;
#            both guests still in the room
#   D2 pre:  seat 2 down (D1 post)
#      action: trio enter F_Combat04 (CLI room change)
#      post (polled): seat 2 back with 1 HP, same max HP, its boon kept
# Readbacks go to <Out>\live.md.
param([string]$Out = "$env:TEMP\h2t-p2-down", [string]$Label = 'p2-down')
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\p2-common.ps1"

# Poll a readback until $Test holds or $Seconds pass (D053); returns the last readback.
function Poll([string]$Tag, [double]$Seconds, [scriptblock]$Test) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $h = Heroes $Tag
        if (& $Test $h) { Note "$Tag`: condition met"; return $h }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)
    Fail "$Tag`: condition not met within $Seconds s"
    return $h
}
function GuestRooms {
    $fp = Trio @('fingerprint')
    return "guest1=$($fp.guest1.localRoom)/$($fp.guest1.viewRoom) guest2=$($fp.guest2.localRoom)/$($fp.guest2.viewRoom)"
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    # ---- pre-state creation (CLI only) -------------------------------------------
    $null = Trio @('seatctx', 'on')
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'off')
    $null = Trio @('loot', 'ZeusUpgrade')
    $null = Trio @('enter', 'F_Combat03')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $null = Trio @('met', 'ZeusUpgrade')
    $null = Trio @('env', 'clear')
    $zeus = Claim 2 @('ZeusWeaponBoon', 'ZeusSpecialBoon') @()
    # The primary takes a Zeus boon too, so the room's exits open for D2's room change.
    $null = Claim 1 @('ZeusManaBoon', 'ZeusSprintBoon', 'ZeusCastBoon') @('ZeusWeaponBoon', 'ZeusSpecialBoon')
    $null = Trio @('hp', '1', 'max')
    $null = Trio @('hp', '2', '1')

    # ---- D1: seat 2 goes down -------------------------------------------------------
    Note "`n## D1 seat 2 takes lethal damage`npre: no enemy (env clear), god off, seat 2 holds $zeus at 1 HP, primary at full HP"
    $pre = Heroes 'D1 pre'
    $roomsPre = GuestRooms
    Note "D1 pre guests: $roomsPre"
    if ((Field $pre.seat2 'hp') -cnotmatch '\A1/' -or $pre.seat2 -cnotmatch $zeus) { Fail "D1 pre: seat 2 not at 1 HP with $zeus ($($pre.seat2))" }
    $hurt = Trio @('hurt', '2', '5')
    Note "D1 action: $($hurt.result)"
    $post = Poll 'D1 post' 10 { param($h) $h.seat2 -cmatch 'dead=true' -or (Field $h.seat2 'hp') -cmatch '\A0/' -or $h.seat2 -cmatch 'unbound' }
    $roomsPost = GuestRooms
    Note "D1 post guests: $roomsPost"
    if ($post.run -cnotmatch 'handlingDeath=false' -or $post.run -cnotmatch 'hub=none' -or $post.run -cnotmatch 'primaryDown=false' -or
        (Field $post.run 'room') -cne (Field $pre.run 'room')) { Fail "D1: the night did not go on ($($post.run))" }
    if ((Field $post.primary 'hp') -cne (Field $pre.primary 'hp')) { Fail "D1: primary HP changed ($(Field $pre.primary 'hp') -> $(Field $post.primary 'hp'))" }
    if ($roomsPost -cne $roomsPre) { Fail "D1: a guest left the room ($roomsPre -> $roomsPost)" }
    $status = Status 'D1 post'

    # ---- D2: room change brings seat 2 back with 1 HP -------------------------------
    Note "`n## D2 seat 2 down -> CLI room change`npre: seat 2 down (D1 post)"
    $maxPre = (Field $pre.seat2 'hp') -replace '\A[^/]*/', ''
    $null = Trio @('enter', 'F_Combat04')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $d2 = Poll 'D2 post' 30 { param($h) $h.seat2 -cmatch '\Aseat2 id=' -and (Field $h.seat2 'hp') -cmatch '\A1/' }
    if ((Field $d2.seat2 'hp') -cne "1/$maxPre") { Fail "D2: seat 2 HP $(Field $d2.seat2 'hp'), expected 1/$maxPre" }
    if ($d2.seat2 -cnotmatch 'dead=false') { Fail "D2: seat 2 still dead ($($d2.seat2))" }
    if ($d2.seat2 -cnotmatch $zeus) { Fail "D2: seat 2 lost $zeus ($($d2.seat2))" }
    Note "D2 post guests: $(GuestRooms)"
    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} finally {
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall checks passed"
