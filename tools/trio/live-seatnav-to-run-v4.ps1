# D126-v4 Canonical Action Basis Composition Live Verification & Recording on Trio:
#   {I} a_1 (SeatNavResolveOverlap) o a_2 (Free Input Run) {I}
#
# Demonstrates the complete smooth handoff from system takeover + scatter back to
# normal player free movement, gated by DUAL assertInvariant(I) checkpoints!
#
# Timeline (960x1080 guests-stack, H.264 +faststart, ~8.5-9.5s):
#   Off-camera staging:
#     - reset new F_Opening01 --preset P1 -> god all lock -> wait roomIntro done
#     - seatnav spawnoverlap (both seats at original spawn (5468, 8499), 0.0 px, facing 315 deg)
#     - wait 0.85s motionless
#   On-camera (STRICTLY Class A canonical basis actions only — zero staging teleports,
#              zero conflicting joystick pulses, zero wall grinding):
#     1. t = 0.0..0.8s  : original spawn overlap motionless (0.0 px, 315 deg)
#     2. t = 0.8..~2.1s : single `seatnav overlap 240 4.5` (seatNav lock + 160 deg forward
#                         cone + monotonic A* scatter + 60Hz localPad guest sync)
#     3. ~0.85s rest    : motionless after unlock -> CHECKPOINT 1 assertInvariant(I)
#     4. ~3.6s free run : both seats run freely via `trio input` along open SE walkway of
#                         F_Opening01, curving cleanly around the central clearing toward
#                         the deeper room/exit (smooth turns, real locomotion, dual sync)
#     5. ~0.85s rest    : motionless after stop   -> CHECKPOINT 2 assertInvariant(I)
#   Post-record:
#     - Compress to H.264 +faststart MP4
#     - Build full-duration 4 fps contact sheet (v4_contact_sheet.jpg)
#     - Save 10 Hz sync telemetry + dual invariantReports JSON
#     - Hard Guard: SHA-256 snapshot of real Saved Games\Hades II before & after (DiffCount == 0)
#
# Run inside the trio lock:
#   $env:H2T_TRIO_HEADLESS = '1'; $env:H2T_RECORD_LAYOUT = 'guests-stack'
#   .\tools\h2t.ps1 trio run --trio 1 --owner d126-v4 --expect 4m --wait 180 --cmd "& .\tools\trio\live-seatnav-to-run-v4.ps1"
param(
    [string]$Out = "$env:USERPROFILE\Hades2Together\d123-scatter-demo",
    [string]$Label = 'd123-scatter-to-run-v4',
    [string]$ContactSheet = 'v4_contact_sheet.jpg',
    [int]$MinSep = 240,
    [ValidateSet('guests-stack', 'guests', 'trio')]
    [string]$Layout = 'guests-stack'
)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$Repo\tools\seatctx\p2-common.ps1"
. "$Repo\tools\trio\trio.ps1"

$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$trioRoot = ([IO.File]::ReadAllText("$store\package\trio.json") | ConvertFrom-Json).Root

function SharedRead([string]$Path) {
    for ($i = 0; $i -lt 25; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 25 }
    }
    return ''
}

function Get-SavedGamesHashes {
    $sg = Join-Path $env:USERPROFILE 'Saved Games\Hades II'
    $map = [ordered]@{}
    if (Test-Path -LiteralPath $sg) {
        Get-ChildItem -LiteralPath $sg -Recurse -File | Sort-Object FullName | ForEach-Object {
            $rel = $_.FullName.Substring($sg.Length).TrimStart('\')
            $map[$rel] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }
    }
    return $map
}

function Compare-SavedGamesHashes($Before, $After) {
    $diffs = @()
    $allKeys = @($Before.Keys) + @($After.Keys) | Select-Object -Unique | Sort-Object
    foreach ($k in $allKeys) {
        $b = if ($Before.Contains($k)) { $Before[$k] } else { '<missing>' }
        $a = if ($After.Contains($k)) { $After[$k] } else { '<missing>' }
        if ($b -cne $a) { $diffs += "$k ($b -> $a)" }
    }
    return [ordered]@{
        fileCount = $Before.Count
        diffCount = $diffs.Count
        equal = ($diffs.Count -eq 0)
        diffs = $diffs
    }
}

function ServerStatus {
    $path = "$trioRoot\server\profile\Hades2Together\status.txt"
    for ($i = 0; $i -lt 15; $i++) {
        $text = SharedRead $path
        if ($text -and $text.Contains('control=')) { return $text }
        Start-Sleep -Milliseconds 25
    }
    return (SharedRead $path)
}

function ServerLine([string]$Head) {
    $row = @((ServerStatus) -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
    if ($row) { return $row.Trim() }
    return ''
}

function ServerCmd([string]$Line) {
    $reply = Invoke-TrioControl (Get-TrioInfo) $Line 30000
    if (!$reply.ok) { throw "ServerCmd '$Line' failed: $($reply.header)" }
    return $reply.header
}

function ServerHeroPositions {
    $pos = [ordered]@{}
    foreach ($line in ((ServerStatus) -split "`r?`n")) {
        if ($line -cmatch '\Ahero\s+') {
            $s = Field $line 'seat'
            $x = Field $line 'x'
            $y = Field $line 'y'
            if ($s -cmatch '\A\d+\z' -and $x -cmatch '\A-?\d+(?:\.\d+)?\z' -and $y -cmatch '\A-?\d+(?:\.\d+)?\z') {
                $pos["$s"] = [ordered]@{ x = [double]$x; y = [double]$y }
            }
        }
    }
    return $pos
}

function PairDist($Pos) {
    if ($Pos.Contains('1') -and $Pos.Contains('2')) {
        $dx = $Pos['1'].x - $Pos['2'].x
        $dy = $Pos['1'].y - $Pos['2'].y
        return [math]::Round([math]::Sqrt($dx * $dx + $dy * $dy), 1)
    }
    return -1.0
}

function GuestObserve([int]$Seat) {
    $p = "$trioRoot\guest$Seat\profile\Hades2Together\player-observe.json"
    if (!(Test-Path -LiteralPath $p)) { return $null }
    try { return (SharedRead $p | ConvertFrom-Json) } catch { return $null }
}

function GuestViewLine([int]$Seat, [string]$Head) {
    $txt = SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt"
    $row = @($txt -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
    if ($row) { return $row.Trim() }
    return ''
}

function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 100 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}

function Dist2D([double]$ax, [double]$ay, [double]$bx, [double]$by) {
    return [math]::Round([math]::Sqrt([math]::Pow($ax - $bx, 2) + [math]::Pow($ay - $by, 2)), 2)
}

function AngleDiffDeg([double]$a, [double]$b) {
    $d = [math]::Abs((($a - $b) % 360.0 + 360.0) % 360.0)
    if ($d -gt 180.0) { $d = 360.0 - $d }
    return [math]::Round($d, 2)
}

function Parse-OwnField([string]$Line, [string]$Key) {
    if (-not $Line) { return $null }
    if ($Line -match "(?:^|\s)$([regex]::Escape($Key))=([^\s]+)") { return $Matches[1] }
    return $null
}

function Invoke-CanonicalInvariantCheck {
    param(
        [string]$CheckpointName,
        [hashtable]$BeforePos,
        [hashtable]$AfterPos,
        [double]$RestIntervalSec = 0.8,
        [hashtable]$SavedGames = $null,
        [double]$PosEps = 12.0,
        [double]$AngleEps = 15.0,
        [double]$DriftEps = 2.0
    )
    $passed = @()
    $violations = @()

    $authInvReply = ''
    try { $authInvReply = ServerCmd 'seatnav invariant' } catch { $authInvReply = "ERR $_" }
    $blkLine = ServerLine 'seatInputBlock'
    $navLine = ServerLine 'seatNav'
    $o1 = GuestObserve 1
    $o2 = GuestObserve 2
    $own1 = GuestViewLine 1 'ownSeat'
    $own2 = GuestViewLine 2 'ownSeat'
    $fac1 = GuestViewLine 1 'ownFacing'
    $fac2 = GuestViewLine 2 'ownFacing'

    # 1. locks_clean
    $locksOk = $true
    if (-not ($blkLine -match '^seatInputBlock\s+none(\s|$)')) {
        $locksOk = $false
        $violations += [ordered]@{ rule = 'locks_clean'; detail = "authority seatInputBlock not clean: $blkLine" }
    }
    if ($navLine -match 'locks=([^\s]+)' -and $Matches[1] -cne 'none(0)') {
        $locksOk = $false
        $violations += [ordered]@{ rule = 'locks_clean'; detail = "authority seatNav locks=$($Matches[1])" }
    }
    foreach ($pair in @(@(1, $o1), @(2, $o2))) {
        $seat = $pair[0]; $obs = $pair[1]
        if ($obs -and $obs.inputControl -and $obs.inputControl.locked -eq $true) {
            $locksOk = $false
            $violations += [ordered]@{ rule = 'locks_clean'; detail = "guest seat $seat inputControl.locked=true" }
        }
        if ($obs -and $obs.inputControl -and $null -ne $obs.inputControl.isInputAllowed -and $obs.inputControl.isInputAllowed -eq $false) {
            $locksOk = $false
            $violations += [ordered]@{ rule = 'locks_clean'; detail = "guest seat $seat IsInputAllowed=false" }
        }
    }
    if ($locksOk) { $passed += 'locks_clean' }

    # 2. phasing_clean
    $phasingOk = $true
    if ($authInvReply -match 'phasing_clean:') {
        $phasingOk = $false
        $violations += [ordered]@{ rule = 'phasing_clean'; detail = "authority reported phasing violation: $authInvReply" }
    }
    if ($phasingOk) { $passed += 'phasing_clean' }

    # 3. sync_bounded
    $syncOk = $true
    $maxPosErr = 0.0
    $maxAngErr = 0.0
    $seatPosErrs = [ordered]@{}
    $seatAngErrs = [ordered]@{}
    foreach ($pair in @(@(1, $o1, $fac1), @(2, $o2, $fac2))) {
        $seat = "$($pair[0])"; $obs = $pair[1]; $facLine = $pair[2]
        if ($AfterPos -and $AfterPos.Contains($seat) -and $obs -and $obs.hero -and $null -ne $obs.hero.localX) {
            $pe = Dist2D $AfterPos[$seat].x $AfterPos[$seat].y ([double]$obs.hero.localX) ([double]$obs.hero.localY)
            $seatPosErrs[$seat] = $pe
            if ($pe -gt $maxPosErr) { $maxPosErr = $pe }
            if ($pe -gt $PosEps) {
                $syncOk = $false
                $violations += [ordered]@{ rule = 'sync_bounded'; detail = "guest seat $seat posErr=${pe}px > ${PosEps}px" }
            }
        }
        $la = Parse-OwnField $facLine 'local'
        $aa = Parse-OwnField $facLine 'authority'
        if ($la -cmatch '^-?\d+(?:\.\d+)?$' -and $aa -cmatch '^-?\d+(?:\.\d+)?$') {
            $ae = AngleDiffDeg ([double]$la) ([double]$aa)
            $seatAngErrs[$seat] = $ae
            if ($ae -gt $maxAngErr) { $maxAngErr = $ae }
            if ($ae -gt $AngleEps) {
                $syncOk = $false
                $violations += [ordered]@{ rule = 'sync_bounded'; detail = "guest seat $seat angleErr=${ae}deg > ${AngleEps}deg" }
            }
        }
    }
    if ($syncOk) { $passed += 'sync_bounded' }

    # 4. rest_stable
    $restOk = $true
    $maxDrift = 0.0
    $seatDrifts = [ordered]@{}
    foreach ($pair in @(@(1, $own1), @(2, $own2))) {
        if ($pair[1] -and $pair[1].Contains('pauseMoving=true')) {
            $restOk = $false
            $violations += [ordered]@{ rule = 'rest_stable'; detail = "guest seat $($pair[0]) pauseMoving=true at rest" }
        }
    }
    if ($BeforePos -and $AfterPos) {
        foreach ($seat in @('1', '2')) {
            if ($BeforePos.Contains($seat) -and $AfterPos.Contains($seat)) {
                $dr = Dist2D $BeforePos[$seat].x $BeforePos[$seat].y $AfterPos[$seat].x $AfterPos[$seat].y
                $seatDrifts[$seat] = $dr
                if ($dr -gt $maxDrift) { $maxDrift = $dr }
                if ($dr -gt $DriftEps) {
                    $restOk = $false
                    $violations += [ordered]@{ rule = 'rest_stable'; detail = "seat $seat postStillDrift=${dr}px > ${DriftEps}px" }
                }
            }
        }
    }
    if ($restOk) { $passed += 'rest_stable' }

    # 5. context_clean
    $ctxOk = $true
    $leakVal = 0; $fwVal = 0
    if ($authInvReply -match 'leak=(\d+)') { $leakVal = [int]$Matches[1] }
    if ($authInvReply -match 'foreignWrite=(\d+)') { $fwVal = [int]$Matches[1] }
    if ($leakVal -ne 0 -or $fwVal -ne 0 -or $authInvReply -match 'context_clean:') {
        $ctxOk = $false
        $violations += [ordered]@{ rule = 'context_clean'; detail = "seatContext leak=$leakVal foreignWrite=$fwVal" }
    }
    if ($ctxOk) { $passed += 'context_clean' }

    # 6. save_isolated
    $saveOk = $true
    if ($null -ne $SavedGames) {
        if (-not $SavedGames.equal -or $SavedGames.diffCount -ne 0) {
            $saveOk = $false
            $violations += [ordered]@{ rule = 'save_isolated'; detail = "savedGames equal=$($SavedGames.equal) diffCount=$($SavedGames.diffCount)" }
        }
    }
    if ($saveOk) { $passed += 'save_isolated' }

    $allOk = ($violations.Count -eq 0)
    $summary = if ($allOk) {
        "PASS $($passed.Count)/6 ($($passed -join ','))"
    } else {
        $vStr = ($violations | ForEach-Object { "$($_.rule):$($_.detail)" }) -join '; '
        "FAIL $($violations.Count)/6 [$vStr]"
    }
    return [ordered]@{
        checkpoint = $CheckpointName
        ok = $allOk
        passed = $passed
        violations = $violations
        summary = $summary
        authorityReply = $authInvReply
        seatInputBlock = $blkLine
        seatNavLine = $navLine
        ownSeat1 = $own1
        ownSeat2 = $own2
        ownFacing1 = $fac1
        ownFacing2 = $fac2
        metrics = [ordered]@{
            maxPosErr = $maxPosErr
            maxAngleErr = $maxAngErr
            maxDrift = $maxDrift
            seatPosErrs = $seatPosErrs
            seatAngErrs = $seatAngErrs
            seatDrifts = $seatDrifts
            restIntervalSec = $RestIntervalSec
            posEps = $PosEps
            angleEps = $AngleEps
            driftEps = $DriftEps
        }
    }
}

$script:recording = $false
$script:rawVideo = $null
$script:recStart = $null
$script:marks = [ordered]@{}
$script:samples10Hz = @()
$script:checkpoint1 = $null
$script:checkpoint2 = $null

function SampleOnce([string]$Phase) {
    $t = if ($script:recStart) { [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 3) } else { 0.0 }
    $sh = ServerHeroPositions
    $o1 = GuestObserve 1
    $o2 = GuestObserve 2
    if (-not ($sh.Contains('1') -and $sh.Contains('2'))) { return $null }
    $a1x = [math]::Round($sh['1'].x, 2); $a1y = [math]::Round($sh['1'].y, 2)
    $a2x = [math]::Round($sh['2'].x, 2); $a2y = [math]::Round($sh['2'].y, 2)
    $g1x = if ($o1 -and $o1.hero -and $null -ne $o1.hero.localX) { [math]::Round([double]$o1.hero.localX, 2) } else { $null }
    $g1y = if ($o1 -and $o1.hero -and $null -ne $o1.hero.localY) { [math]::Round([double]$o1.hero.localY, 2) } else { $null }
    $g2x = if ($o2 -and $o2.hero -and $null -ne $o2.hero.localX) { [math]::Round([double]$o2.hero.localX, 2) } else { $null }
    $g2y = if ($o2 -and $o2.hero -and $null -ne $o2.hero.localY) { [math]::Round([double]$o2.hero.localY, 2) } else { $null }
    $s1x = if ($o1 -and $o1.hero -and $null -ne $o1.hero.x) { [math]::Round([double]$o1.hero.x, 2) } else { $null }
    $s1y = if ($o1 -and $o1.hero -and $null -ne $o1.hero.y) { [math]::Round([double]$o1.hero.y, 2) } else { $null }
    $s2x = if ($o2 -and $o2.hero -and $null -ne $o2.hero.x) { [math]::Round([double]$o2.hero.x, 2) } else { $null }
    $s2y = if ($o2 -and $o2.hero -and $null -ne $o2.hero.y) { [math]::Round([double]$o2.hero.y, 2) } else { $null }
    $f1 = if ($o1 -and $o1.hero -and $null -ne $o1.hero.facing) { [math]::Round([double]$o1.hero.facing, 1) } else { $null }
    $f2 = if ($o2 -and $o2.hero -and $null -ne $o2.hero.facing) { [math]::Round([double]$o2.hero.facing, 1) } else { $null }
    $lk1 = [bool]($o1 -and $o1.inputControl -and $o1.inputControl.locked -eq $true)
    $lk2 = [bool]($o2 -and $o2.inputControl -and $o2.inputControl.locked -eq $true)
    $errLive1 = if ($null -ne $g1x) { Dist2D $a1x $a1y $g1x $g1y } else { $null }
    $errLive2 = if ($null -ne $g2x) { Dist2D $a2x $a2y $g2x $g2y } else { $null }
    $errSnap1 = if ($null -ne $g1x -and $null -ne $s1x) { Dist2D $s1x $s1y $g1x $g1y } else { $null }
    $errSnap2 = if ($null -ne $g2x -and $null -ne $s2x) { Dist2D $s2x $s2y $g2x $g2y } else { $null }
    $pd = Dist2D $a1x $a1y $a2x $a2y
    $rec = [ordered]@{
        t = $t
        phase = $Phase
        pairDist = $pd
        auth1 = [ordered]@{ x = $a1x; y = $a1y; facing = $f1 }
        guest1_local = [ordered]@{ x = $g1x; y = $g1y }
        guest1_snap = [ordered]@{ x = $s1x; y = $s1y }
        err1_vs_snap = $errSnap1
        err1_vs_live = $errLive1
        locked1 = $lk1
        auth2 = [ordered]@{ x = $a2x; y = $a2y; facing = $f2 }
        guest2_local = [ordered]@{ x = $g2x; y = $g2y }
        guest2_snap = [ordered]@{ x = $s2x; y = $s2y }
        err2_vs_snap = $errSnap2
        err2_vs_live = $errLive2
        locked2 = $lk2
    }
    $script:samples10Hz += $rec
    return $rec
}

$sgBefore = Get-SavedGamesHashes
Write-Host "[SavedGames] pre-snapshot files=$($sgBefore.Count)"

$telemetry = [ordered]@{}

try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'off')

    # =========================================================================
    # Off-camera staging: F_Opening01 original spawn overlap (0.0 px, facing 315 deg)
    # =========================================================================
    Write-Host "`n=== Off-Camera Staging: F_Opening01 Original Spawn Overlap ==="
    $null = Trio @('reset', 'new', 'F_Opening01', '--preset', 'P1')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $null = Until {
        ((GuestViewLine 1 'roomIntro') -match 'active=false') -and
        ((GuestViewLine 2 'roomIntro') -match 'active=false') -and
        (ServerHeroPositions).Count -ge 2
    } 15
    Start-Sleep -Milliseconds 600

    $ovStage = ServerCmd 'seatnav spawnoverlap'
    Write-Host "  spawnoverlap: $ovStage"
    Start-Sleep -Milliseconds 850
    $pBefore = ServerHeroPositions
    $dBefore = PairDist $pBefore
    $telemetry.spawnOverlapReply = $ovStage
    $telemetry.beforePos = $pBefore
    $telemetry.beforePairDist = $dBefore
    Write-Host "  pre-record: pairDist=${dBefore}px | seat1=($($pBefore['1'].x),$($pBefore['1'].y)) seat2=($($pBefore['2'].x),$($pBefore['2'].y))"

    # =========================================================================
    # ON CAMERA: {I} a_1 (SeatNavResolveOverlap) o a_2 (Free SE Run) {I}
    # =========================================================================
    $null = Trio @('record', 'start', $Label, '--layout', $Layout)
    $script:recording = $true
    $script:recStart = Get-Date
    $script:marks['rec_start'] = 0.0

    # Phase 1: t = 0.0 .. 0.8s — motionless overlapped at original spawn
    while (((Get-Date) - $script:recStart).TotalSeconds -lt 0.8) {
        $null = SampleOnce 'overlap_still'
        Start-Sleep -Milliseconds 100
    }

    # Phase 2: t = 0.8s — Action a_1: single SeatNavResolveOverlap (locked scatter)
    $script:marks['a1_scatter_trigger'] = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 3)
    $ovReply = ServerCmd "seatnav overlap $MinSep 4.5"
    $telemetry.overlapReply = $ovReply
    Write-Host "  [t=$($script:marks['a1_scatter_trigger'])s] a_1 overlap: $ovReply"

    $sawLock = $false
    $unlockedAt = $null
    $tTrigger = Get-Date
    while (((Get-Date) - $tTrigger).TotalSeconds -lt 4.0) {
        $blk = ServerLine 'seatInputBlock'
        $nav = ServerLine 'seatNav'
        $isLocked = ($blk -match 'seatNav') -or ($nav -match 'locks=[^n]')
        if ($isLocked) { $sawLock = $true }
        $s = SampleOnce $(if ($isLocked) { 'a1_scatter_locked' } else { 'a1_scatter_settling' })
        if (((Get-Date) - $tTrigger).TotalSeconds -ge 0.45 -and -not $isLocked -and $s -and -not $s.locked1 -and -not $s.locked2) {
            $unlockedAt = Get-Date
            $script:marks['a1_scatter_unlocked'] = [math]::Round(($unlockedAt - $script:recStart).TotalSeconds, 3)
            break
        }
        Start-Sleep -Milliseconds 100
    }
    if (-not $unlockedAt) {
        $unlockedAt = Get-Date
        $script:marks['a1_scatter_unlocked'] = [math]::Round(($unlockedAt - $script:recStart).TotalSeconds, 3)
    }

    # Phase 3: ~0.85s motionless hold -> CHECKPOINT 1 assertInvariant(I)
    # Give 0.15s for final brake frame before capturing stillness anchor
    Start-Sleep -Milliseconds 150
    $cp1Anchor = ServerHeroPositions
    $cp1RestStart = Get-Date
    while (((Get-Date) - $cp1RestStart).TotalSeconds -lt 0.75) {
        $null = SampleOnce 'cp1_post_scatter_still'
        Start-Sleep -Milliseconds 100
    }
    $cp1EndPos = ServerHeroPositions
    $sgCp1 = Compare-SavedGamesHashes $sgBefore (Get-SavedGamesHashes)
    $script:checkpoint1 = Invoke-CanonicalInvariantCheck -CheckpointName 'CP1_after_scatter' -BeforePos $cp1Anchor -AfterPos $cp1EndPos -RestIntervalSec 0.75 -SavedGames $sgCp1
    $script:marks['cp1_checked'] = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 3)
    $telemetry.afterScatterPos = $cp1EndPos
    $telemetry.afterScatterPairDist = PairDist $cp1EndPos
    $telemetry.sawSeatNavLock = $sawLock
    Write-Host "  [t=$($script:marks['cp1_checked'])s] CP1 assertInvariant(I): $($script:checkpoint1.summary) | pairDist=$($telemetry.afterScatterPairDist)px"

    # Phase 4: Action a_2 — Free movement along F_Opening01 wide-open SE walkway
    # -> clean parallel weave around central boon orb -> continue into deep open
    # clearing strictly between the northern brambles and southern brazier (0 obstacle contact).
    $script:marks['a2_free_run_start'] = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 3)
    Write-Host "  [t=$($script:marks['a2_free_run_start'])s] a_2 free run starting..."
    $null = Trio @('input', '1', 'script', '0.76,0.65,0,1.10', '0.84,0.54,0,1.05', '0.80,0.60,0,1.10')
    $null = Trio @('input', '2', 'script', '0.78,0.62,0,1.10', '0.88,0.47,0,1.05', '0.86,0.51,0,1.00')

    $runStart = Get-Date
    while (((Get-Date) - $runStart).TotalSeconds -lt 3.55) {
        $null = SampleOnce 'a2_free_run'
        Start-Sleep -Milliseconds 100
    }
    $script:marks['a2_free_run_end'] = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 3)

    # Phase 5: ~0.85s motionless hold after free run -> CHECKPOINT 2 assertInvariant(I)
    Start-Sleep -Milliseconds 150
    $cp2Anchor = ServerHeroPositions
    $cp2RestStart = Get-Date
    while (((Get-Date) - $cp2RestStart).TotalSeconds -lt 0.75) {
        $null = SampleOnce 'cp2_post_run_still'
        Start-Sleep -Milliseconds 100
    }
    $cp2EndPos = ServerHeroPositions
    $sgCp2 = Compare-SavedGamesHashes $sgBefore (Get-SavedGamesHashes)
    $script:checkpoint2 = Invoke-CanonicalInvariantCheck -CheckpointName 'CP2_after_free_run' -BeforePos $cp2Anchor -AfterPos $cp2EndPos -RestIntervalSec 0.75 -SavedGames $sgCp2
    $script:marks['cp2_checked'] = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 3)
    $telemetry.afterFreeRunPos = $cp2EndPos
    $telemetry.afterFreeRunPairDist = PairDist $cp2EndPos
    $telemetry.freeRunDisp1 = Dist2D $cp1EndPos['1'].x $cp1EndPos['1'].y $cp2EndPos['1'].x $cp2EndPos['1'].y
    $telemetry.freeRunDisp2 = Dist2D $cp1EndPos['2'].x $cp1EndPos['2'].y $cp2EndPos['2'].x $cp2EndPos['2'].y
    Write-Host "  [t=$($script:marks['cp2_checked'])s] CP2 assertInvariant(I): $($script:checkpoint2.summary) | disp=($($telemetry.freeRunDisp1), $($telemetry.freeRunDisp2))px"

    $script:marks['rec_end'] = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 3)

    # Stop OBS cleanly
    $script:recording = $false
    $stopRes = Trio @('record', 'stop')
    $script:rawVideo = $stopRes.file
    Write-Host "[OBS] raw recording stopped at t=$($script:marks['rec_end'])s: $($script:rawVideo)"
} finally {
    if ($script:recording) {
        $script:recording = $false
        $stopRes = Trio @('record', 'stop')
        $script:rawVideo = $stopRes.file
        Write-Host "[OBS] raw recording stopped (finally): $($script:rawVideo)"
    }
}

# Compute 10 Hz sync statistics
$maxSnap1 = 0.0; $maxSnap2 = 0.0; $maxLive1 = 0.0; $maxLive2 = 0.0
foreach ($s in $script:samples10Hz) {
    if ($null -ne $s.err1_vs_snap -and $s.err1_vs_snap -gt $maxSnap1) { $maxSnap1 = $s.err1_vs_snap }
    if ($null -ne $s.err2_vs_snap -and $s.err2_vs_snap -gt $maxSnap2) { $maxSnap2 = $s.err2_vs_snap }
    if ($null -ne $s.err1_vs_live -and $s.err1_vs_live -gt $maxLive1) { $maxLive1 = $s.err1_vs_live }
    if ($null -ne $s.err2_vs_live -and $s.err2_vs_live -gt $maxLive2) { $maxLive2 = $s.err2_vs_live }
}
$lastSample = if ($script:samples10Hz.Count -gt 0) { $script:samples10Hz[$script:samples10Hz.Count - 1] } else { $null }
$telemetry.syncSummary = [ordered]@{
    sampleCount = $script:samples10Hz.Count
    maxErr1VsSnap = $maxSnap1
    maxErr2VsSnap = $maxSnap2
    maxErr1VsLive = $maxLive1
    maxErr2VsLive = $maxLive2
    finalErr1 = if ($lastSample) { $lastSample.err1_vs_live } else { $null }
    finalErr2 = if ($lastSample) { $lastSample.err2_vs_live } else { $null }
}

# Compress MP4 & generate full-duration 4 fps contact sheet
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$finalMp4 = Join-Path $Out "$Label.mp4"
Write-Host "[ffmpeg] compressing $($script:rawVideo) -> $finalMp4"
& $ffmpeg -v error -y -i $script:rawVideo `
    -c:v libx264 -crf 22 -preset medium -profile:v high -level:v 4.1 -pix_fmt yuv420p -g 60 -movflags +faststart `
    -c:a aac -b:a 128k $finalMp4
if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $finalMp4)) {
    throw "ffmpeg compression failed"
}

$probeJson = (& $ffprobe -v error -print_format json -show_format -show_streams $finalMp4) -join "`n" | ConvertFrom-Json
$vStream = @($probeJson.streams | Where-Object { $_.codec_type -eq 'video' })[0]
$durationSec = [math]::Round([double]$probeJson.format.duration, 2)
$sizeBytes = (Get-Item -LiteralPath $finalMp4).Length

# Compute 4 fps grid covering 100% of video duration (6 columns x N rows)
$totalFrames4fps = [math]::Max(20, [int][math]::Ceiling($durationSec * 4.0))
$cols = 6
$rows = [int][math]::Ceiling($totalFrames4fps / [double]$cols)
$sheetPath = Join-Path $Out $ContactSheet
Write-Host "[ffmpeg] building 4fps ${cols}x${rows} contact sheet (${durationSec}s) -> $sheetPath"
& $ffmpeg -v error -y -i $finalMp4 -vf "fps=4,scale=360:-1,tile=${cols}x${rows}" -frames:v 1 -q:v 2 $sheetPath
if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $sheetPath)) {
    throw "ffmpeg contact sheet generation failed"
}

$sgAfter = Get-SavedGamesHashes
$sgVerify = Compare-SavedGamesHashes $sgBefore $sgAfter
Write-Host "[SavedGames] post-verify files=$($sgVerify.fileCount) diffCount=$($sgVerify.diffCount) equal=$($sgVerify.equal)"

$bothOk = [bool]($script:checkpoint1 -and $script:checkpoint1.ok -and $script:checkpoint2 -and $script:checkpoint2.ok -and $sgVerify.equal)

$report = [ordered]@{
    video = [ordered]@{
        path = $finalMp4
        rawPath = $script:rawVideo
        contactSheet = $sheetPath
        contactSheetGrid = "${cols}x${rows}"
        width = [int]$vStream.width
        height = [int]$vStream.height
        codec = $vStream.codec_name
        pixFmt = $vStream.pix_fmt
        durationSec = $durationSec
        sizeBytes = $sizeBytes
        sizeMB = [math]::Round($sizeBytes / 1MB, 2)
    }
    marks = $script:marks
    telemetry = $telemetry
    invariantCheckpoints = [ordered]@{
        allPassed = $bothOk
        cp1_after_scatter = $script:checkpoint1
        cp2_after_free_run = $script:checkpoint2
    }
    samples10Hz = $script:samples10Hz
    savedGames = $sgVerify
}
$reportPath = Join-Path $Out "${Label}-report.json"
$report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $reportPath -Encoding UTF8
Write-Host "`n[DONE] Report written to $reportPath"
Write-Host "  video: $finalMp4 (${durationSec}s, $($report.video.width)x$($report.video.height), $($report.video.sizeMB) MB)"
Write-Host "  sheet: $sheetPath (${cols}x${rows} @ 4fps)"
Write-Host "  pairDist: $($telemetry.beforePairDist)px -> $($telemetry.afterScatterPairDist)px -> $($telemetry.afterFreeRunPairDist)px"
Write-Host "  freeRunDisp: seat1=$($telemetry.freeRunDisp1)px, seat2=$($telemetry.freeRunDisp2)px"
Write-Host "  CP1: $($script:checkpoint1.summary)"
Write-Host "  CP2: $($script:checkpoint2.summary)"
Write-Host "  SavedGames: files=$($sgVerify.fileCount) diffCount=$($sgVerify.diffCount) equal=$($sgVerify.equal)"
if (-not $sgVerify.equal) { throw "Saved Games modified! DiffCount=$($sgVerify.diffCount)" }
if (-not $bothOk) { throw "Dual assertInvariant(I) failed! CP1=$($script:checkpoint1.summary) | CP2=$($script:checkpoint2.summary)" }
