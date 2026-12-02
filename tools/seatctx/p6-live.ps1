# D047 P6 live readbacks on the resident trio (docs/seat-context.md, docs/trio.md).
# Verifies after deleting guest_splash.lua and seat_scope.lua:
#   1. hooks registry has no seatScope/guestSplash and has CheckCooldown family on seatContext
#   2. both seats claim Poseidon boons and carry them across a room transition
#   3. both seats deal normal x1 damage (no seat_scope), trigger per-seat cooldowns (cooldownSeat > 0),
#      and take symmetric invulnerability frames on hurt
#   4. authority invariants (leak/foreignWrite/caught/error/openAtRefresh/detectMismatch = 0),
#      both guests draw puppets > 0 with viewGuard errors +0, and real Saved Games is unchanged.
param([string]$Out = "$env:TEMP\h2t-p6-live", [string]$Label = 'p6')
. "$PSScriptRoot\p4-common.ps1"

$script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }
Note "guest viewGuard baseline: g1=$($script:guestErrors0[1]) g2=$($script:guestErrors0[2])"

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    # ---- T0: hooks check (no seatScope / guestSplash, CheckCooldown family installed) ---
    Note "`n## T0 hooks registry check"
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $hooks = Line 'hooks'
    Note "hooks: $hooks"
    if (!$hooks) { Fail 'T0: no hooks line in status.txt' }
    if ($hooks -cmatch 'seatScope|guestSplash|CalculateDamageMultipliers|CheckOnDamagedPowers') {
        Fail "T0: deleted patch still present in hooks ($hooks)"
    }
    foreach ($fn in 'CheckCooldown', 'CheckCooldownNoTrigger', 'TriggerCooldown', 'ResetCooldown', 'CheckCountInWindow') {
        if ($hooks -cnotmatch "\b$fn=seatContext\b") { Fail "T0: $fn not hooked by seatContext ($hooks)" }
    }

    # ---- T1: both seats claim Poseidon boons and carry them across a room change --------
    Note "`n## T1 Poseidon boon claim (both seats) and room transition"
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('loot', 'PoseidonUpgrade')
    $null = Trio @('enter', 'F_Combat02')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $s1 = Status 'F_Combat02 entered'
    if ($s1 -cnotmatch 'seat2=load:\d+,setups:1,setup:ok') { Fail 'T1: seat 2 retail setup not ok in F_Combat02' }
    $met = Trio @('met', 'PoseidonUpgrade')
    if ($met.met -cnotmatch 'eligible=0 ') { Fail "T1 pre: Poseidon pickup dialogue still eligible ($($met.met))" }
    $null = Trio @('env', 'clear')
    $boon1 = Claim 1 @('PoseidonWeaponBoon', 'PoseidonSpecialBoon') @()
    $boon2 = Claim 2 @('PoseidonWeaponBoon', 'PoseidonSpecialBoon') @()
    $t1 = Heroes 'T1 post claim'
    if ($t1.primary -cnotmatch "$boon1") { Fail "T1: seat 1 does not hold $boon1" }
    if ($t1.seat2 -cnotmatch "$boon2") { Fail "T1: seat 2 does not hold $boon2" }

    $null = Trio @('enter', 'F_Combat01')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $deadline = (Get-Date).AddSeconds(10)
    do {
        $t1b = Heroes 'T1 post room transition'
        if ($t1b.seat2) { break }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $deadline)
    if (!$t1b.seat2) { Fail 'T1: seat 2 did not rebind in F_Combat01 within 10s' }
    foreach ($key in 'traits', 'hp', 'mana', 'weapons') {
        $a1 = Field $t1.primary $key; $b1 = Field $t1b.primary $key
        $a2 = Field $t1.seat2 $key; $b2 = Field $t1b.seat2 $key
        if ($a1 -cne $b1) { Fail "T1: seat 1 $key changed across room ($a1 -> $b1)" }
        if ($a2 -cne $b2) { Fail "T1: seat 2 $key changed across room ($a2 -> $b2)" }
    }
    $s2 = Status 'F_Combat01 entered'
    if ($s2 -cnotmatch 'seat2=load:\d+,setups:1,setup:ok') { Fail 'T1: seat 2 retail setup not ok in F_Combat01' }
    CheckGuests 'T1-room-transition' $null

    # ---- T2: dual-seat hits without seat_scope/guest_splash + per-seat cooldowns --------
    Note "`n## T2 dual-seat hits, per-seat cooldowns, symmetric hurts"
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('godkeep', 'on')
    $cdBefore = 0
    if ($s2 -cmatch '\bcooldownSeat=(\d+)') { $cdBefore = [int]$Matches[1] }

    $args1 = @('strike', '1', '20') + @(if ($boon1 -ceq 'PoseidonSpecialBoon') { 'special' })
    $args2 = @('strike', '2', '20') + @(if ($boon2 -ceq 'PoseidonSpecialBoon') { 'special' })
    $r1 = Trio $args1
    $r2 = Trio $args2
    Note "strike 1: $($r1.result) | strike 2: $($r2.result)"
    $d1 = [double](Field $r1.result 'dealt')
    $d2 = [double](Field $r2.result 'dealt')
    if ($d1 -ne 20) { Fail "T2: seat 1 strike expected dealt=20, got $d1 ($($r1.result))" }
    if ($d2 -ne 20) { Fail "T2: seat 2 strike expected dealt=20, got $d2 ($($r2.result))" }
    if ($r1.result -cnotmatch 'projectiles=\S*PoseidonSplashSplinter') { Fail "T2: seat 1 did not fire PoseidonSplashSplinter ($($r1.result))" }
    if ($r2.result -cnotmatch 'projectiles=\S*PoseidonSplashSplinter') { Fail "T2: seat 2 did not fire PoseidonSplashSplinter ($($r2.result))" }

    $s3 = Status 'after strikes'
    $cdAfter = 0
    if ($s3 -cmatch '\bcooldownSeat=(\d+)') { $cdAfter = [int]$Matches[1] }
    Note "cooldownSeat: $cdBefore -> $cdAfter"
    if ($cdAfter -le $cdBefore) { Fail "T2: cooldownSeat did not increment after dual-seat strikes ($cdBefore -> $cdAfter)" }

    $h1 = Trio @('hurt', '1', '20')
    $h2 = Trio @('hurt', '2', '20')
    Note "hurt 1: $($h1.result) | hurt 2: $($h2.result)"
    if ($h1.result -cnotmatch 'frame=true') { Fail "T2: seat 1 hurt had no invulnerability frame ($($h1.result))" }
    if ($h2.result -cnotmatch 'frame=true') { Fail "T2: seat 2 hurt had no invulnerability frame ($($h2.result))" }

    $null = Trio @('godkeep', 'off')
    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    CheckGuests 'T2-end' $null
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} finally {
    try { $null = Trio @('godkeep', 'off') } catch {}
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    if ($LASTEXITCODE -ne 0) { Fail 'real Saved Games changed' }
    if ($script:failures.Count -gt 0) {
        Note "`nRESULT: FAIL ($($script:failures.Count)): $($script:failures -join '; ')"
        exit 1
    }
    Note "`nRESULT: PASS"
}
