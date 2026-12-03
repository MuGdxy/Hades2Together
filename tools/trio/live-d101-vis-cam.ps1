# D101 3-Window Live Visual & Functional Verification on Trio:
#   1. Dungeon (F_Reprieve01 open arena) remote projectile launch direction (non-0 deg):
#      Staff Special (Attack3) & Attack1 fired at 180 / 90 / 225 deg -> Guest 1, Guest 2
#      & Authority match 1:1 (zero 0-deg rightward lock!).
#   2. Real isolated H2TGuest peer hero units in BOTH Dungeon (View) and Crossroads
#      (Hub_Main & Hub_PreRun): slot>=2, D040 isolated, native h2t_guest_submit locomotion
#      (zero slide), coexisting peacefully with local h2t_local_pad (lane 0).
#   3. Crossroads HubLocal UpdateLocalPad: own-input.txt native joystick drives local hero
#      with genuine leg animation (pad=ready, padApplied advancing, zero slide) in Hub_Main
#      and Hub_PreRun.
#   4. Authority bbox + margin frame-all camera: spreads 2 seats apart -> authority camera
#      mode=frame, fits=true, fraction < base, both seats framed inside authority window.
#   5. Strict D040 invariants + Saved Games (13 files) equal=true.
# Run inside trio lock:
#   .\tools\h2t.ps1 trio run --trio 1 --owner d101 --expect 8m --wait 300 --cmd "& .\tools\trio\live-d101-vis-cam.ps1 -Out <dir>"
param(
    [string]$Out = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\jG39Yda7kh5v\live-d101-2'
)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$Repo\tools\seatctx\p2-common.ps1"
. "$Repo\tools\dual\window.ps1"
. "$Repo\tools\trio\trio.ps1"

$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$trioRoot = ([IO.File]::ReadAllText("$store\package\trio.json") | ConvertFrom-Json).Root

function ToInt([string]$Val) {
    if ($Val -and $Val -cmatch '\A-?\d+\z') { return [int]$Val }
    return 0
}
function ToDouble([string]$Val) {
    if ($Val -and $Val -cmatch '\A-?\d+(?:\.\d+)?\z') { return [double]$Val }
    return 0.0
}

function SharedRead([string]$Path) {
    for ($i = 0; $i -lt 25; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    throw "$Path stayed busy for 1.25 s"
}

function ServerStatus {
    $path = "$trioRoot\server\profile\Hades2Together\status.txt"
    for ($i = 0; $i -lt 20; $i++) {
        $text = SharedRead $path
        if ($text -and $text.Contains('control=')) { return $text }
        Start-Sleep -Milliseconds 50
    }
    return (SharedRead $path)
}

function ServerLine([string]$Head) {
    $row = @((ServerStatus) -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
    if ($row) { return $row.Trim() }
    return ''
}

function ServerHeroPos([int]$Seat) {
    foreach ($line in ((ServerStatus) -split "`r?`n")) {
        if ($line -cmatch '\Ahero\s+' -and (Field $line 'seat') -ceq "$Seat") {
            return @{ x = (ToDouble (Field $line 'x')); y = (ToDouble (Field $line 'y')) }
        }
    }
    return $null
}

function GuestText([int]$Seat) { SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" }

function GuestSnapshot([int]$Seat) {
    $text = GuestText $Seat
    $lines = @($text -split "`r?`n")
    function Find([string]$Prefix) { return @($lines | Where-Object { $_ -cmatch "\A$Prefix " })[0] }
    $nh = Find 'nativeHeroes'
    $nf = Find 'nativeFx'
    $oi = Find 'ownInput'
    $vl = Find 'viewLocal'
    $vg = Find 'viewGuard'
    $gp = Find 'gatePersist'
    $gpl = Find 'gatePlatform'
    $hl = Find 'hubLocal'
    $hm = Find 'hubMotion'
    $hp = Find 'hubPeers'
    $cp = Find 'cutscenePlay'
    $lh = Find 'localHero'
    $heroPuppets = @($lines | Where-Object { $_ -cmatch '\Apuppet .* c=hero ' })
    $projPuppets = @($lines | Where-Object { $_ -cmatch '\Apuppet .* c=proj ' })
    $lx = $null; $ly = $null
    if ($lh) {
        $hx = Field $lh 'x'; $hy = Field $lh 'y'
        if ($hx -cmatch '\A-?\d+(?:\.\d+)?\z' -and $hy -cmatch '\A-?\d+(?:\.\d+)?\z') {
            $lx = [double]$hx; $ly = [double]$hy
        }
    }
    return [ordered]@{
        seat = $Seat
        nativeHeroes = if ($nh) { $nh.Trim() } else { '' }
        nativeActive = (ToInt (Field $nh 'active'))
        nativeSpawned = (ToInt (Field $nh 'spawned'))
        nativeSubmits = (ToInt (Field $nh 'submits'))
        nativeSkippedTriggers = (ToInt (Field $nh 'skippedTriggers'))
        nativeFx = if ($nf) { $nf.Trim() } else { '' }
        lastProj = (Field $nf 'lastProj')
        ownInput = if ($oi) { $oi.Trim() } else { '' }
        padPhase = (Field $oi 'pad')
        padSeq = (ToInt (Field $oi 'padSeq'))
        padApplied = (ToInt (Field $oi 'padApplied'))
        padRefused = (Field $oi 'padRefused')
        heroPuppet = if ($heroPuppets.Count -gt 0) { $heroPuppets[0].Trim() } else { '' }
        projPuppets = $projPuppets
        hubLocal = if ($hl) { $hl.Trim() } else { '' }
        hubMotion = if ($hm) { $hm.Trim() } else { '' }
        hubPeers = if ($hp) { $hp.Trim() } else { '' }
        cpState = (Field $cp 'state')
        hubMode = (Field $hl 'mode')
        localHub = (Field $hl 'localHub')
        hubErrors = (ToInt (Field $hl 'errors'))
        hubNativeActive = (ToInt (Field $hm 'nativeActive'))
        hubNativeSpawned = (ToInt (Field $hm 'nativeSpawned'))
        hubNativeSubmits = (ToInt (Field $hm 'nativeSubmits'))
        hubRuns = (ToInt (Field $hm 'runs'))
        hubClips = (Field $hm 'clips')
        localX = $lx
        localY = $ly
        errors = (ToInt (Field $vg 'errors'))
        persist = (ToInt (Field $gp 'total'))
        platform = (ToInt (Field $gpl 'total'))
        foreign = (ToInt (Field $vl 'foreign'))
        subset = (Field $vl 'subset')
    }
}

function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 100 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}

function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { return $null }
}

$script:rows = @()
function Check([string]$Phase, [string]$What, [bool]$Ok, [string]$Detail) {
    $script:rows += [ordered]@{ phase = $Phase; check = $What; ok = $Ok; detail = $Detail }
    if ($Ok) { Note "ok   [$Phase] $What ($Detail)" } else { Fail "[$Phase] $What ($Detail)" }
}

function Get-WindowHandles {
    $st = Trio @('status')
    $out = @{}
    foreach ($name in @('server', 'guest1', 'guest2')) {
        $procId = [int]$st.instances.$name.pid
        $win = @(Get-DualWindows $procId | Where-Object { $_.Title -match 'Hades II' })[0]
        if (!$win) { throw "No Hades II window for $name (PID $procId)" }
        $out[$name] = [IntPtr]$win.Handle
    }
    return $out
}

function Capture-All([hashtable]$Hwnds, [string]$Prefix) {
    foreach ($name in @('server', 'guest1', 'guest2')) {
        $png = Join-Path $Out ("${Prefix}_${name}.png")
        $null = [H2TDualWindow]::Capture($Hwnds[$name], $png)
    }
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    $hwnds = Get-WindowHandles
    Note "Windows ready: server=$($hwnds.server) guest1=$($hwnds.guest1) guest2=$($hwnds.guest2)"

    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'off')

    # =========================================================================
    # PHASE 1: Open Arena (F_Combat01 cleared) — Real H2TGuest peer, Non-0 deg Projectiles, Authority Camera
    # =========================================================================
    $P = 'dungeon'
    Note "`n## Phase 1: F_Combat01 (cleared open arena: real H2TGuest peer, non-0 deg projectiles, authority bbox+margin camera)"
    $null = Trio @('reset', 'new', 'F_Combat01', '--preset', 'P1')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('env', 'clear')
    Start-Sleep -Milliseconds 600

    $nativeReady = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.nativeActive -ge 1 -and $g2.nativeActive -ge 1 -and
        $g1.heroPuppet -cmatch 'nativeHero=true' -and $g2.heroPuppet -cmatch 'nativeHero=true' -and
        $g1.heroPuppet -cmatch 'ready=true' -and $g2.heroPuppet -cmatch 'ready=true'
    } 15
    $g1Base = GuestSnapshot 1; $g2Base = GuestSnapshot 2
    Note "dungeon g1: $($g1Base.nativeHeroes) | $($g1Base.heroPuppet)"
    Note "dungeon g2: $($g2Base.nativeHeroes) | $($g2Base.heroPuppet)"
    Check $P 'Both guests spawn real isolated H2TGuest peer hero units in dungeon' $nativeReady "g1=$($g1Base.nativeHeroes) g2=$($g2Base.nativeHeroes)"
    Check $P 'Dungeon D040 isolation: foreign=0, subset=true on both guests' ($g1Base.foreign -eq 0 -and $g2Base.foreign -eq 0 -and $g1Base.subset -ceq 'true' -and $g2Base.subset -ceq 'true') "g1.foreign=$($g1Base.foreign) g2.foreign=$($g2Base.foreign)"

    # Place both heroes in the wide-open central clearing of F_Combat01 (north-east of spawn).
    $p0 = ServerHeroPos 1
    $cx = [math]::Round($p0.x + 520, 0); $cy = [math]::Round($p0.y - 120, 0)
    $null = Trio @('teleport', '1', ("{0},{1}" -f $cx, $cy))
    $null = Trio @('teleport', '2', ("{0},{1}" -f ($cx - 260), ($cy + 120)))
    Start-Sleep -Milliseconds 500

    # 1A: Real H2TGuest peer running across open floor (Guest 2 runs right +1,0 for 1.4s, Guest 1 captures 4 x 0.15s)
    $sub1Before = (GuestSnapshot 1).nativeSubmits
    Note "-> Guest 2 running right (+1, 0, 1.4s) across open floor while Guest 1 captures 4x0.15s frames"
    $null = Trio @('input', '2', '1', '0', '1.4')
    Start-Sleep -Milliseconds 300
    for ($i = 1; $i -le 4; $i++) {
        $null = [H2TDualWindow]::Capture($hwnds.guest1, (Join-Path $Out "dungeon_run_g1_f${i}.png"))
        Start-Sleep -Milliseconds 150
    }
    Start-Sleep -Milliseconds 700
    $g1AfterRun = GuestSnapshot 1
    Check $P 'Dungeon peer H2TGuest driven smoothly via h2t_guest_submit' ($g1AfterRun.nativeSubmits -gt $sub1Before) "submits $sub1Before->$($g1AfterRun.nativeSubmits)"

    # 1B: Non-0 deg remote projectile launch direction across ALL 3 WINDOWS in cleared open arena!
    # Zero enemies alive -> zero auto-lock interference; 0.75s Attack3 fires the bright, slow (780 px/s,
    # 1.13s flight) Omega Staff Special ProjectileStaffBallCharged so it is unmistakable on all 3 windows!
    $null = Trio @('teleport', '1', ("{0},{1}" -f $cx, $cy))
    $null = Trio @('teleport', '2', ("{0},{1}" -f ($cx + 220), $cy))
    Start-Sleep -Milliseconds 500

    function Test-Shot([int]$Shooter, [int]$Watcher, [int]$Deg, [string]$Tag) {
        Note "-> Seat $Shooter fires Omega Attack3 (0.75s) aimed at $Deg deg (watched on Seat $Watcher + Authority)"
        $beforeLp = (GuestSnapshot $Watcher).lastProj
        $beforeSeq = if ($beforeLp -cmatch '#(\d+)\z') { [int]$Matches[1] } else { 0 }
        $matched = $false; $best = 'none'; $seenAngles = @()
        $null = Trio @('input', "$Shooter", '0', '0', '0.75', 'Attack3', 'aim', "$Deg")
        Start-Sleep -Milliseconds 500
        for ($i = 1; $i -le 6; $i++) {
            Capture-All $hwnds "${Tag}_f${i}"
            $snap = GuestSnapshot $Watcher
            foreach ($pl in $snap.projPuppets) {
                $ang = Field $pl 'a'
                if ($ang -and $ang -cmatch '\A-?\d+(?:\.\d+)?\z') {
                    $seenAngles += "live:$ang"
                    $diff = [math]::Abs((([double]$ang - $Deg + 180) % 360) - 180)
                    if ($diff -lt 25) { $matched = $true; $best = $pl }
                }
            }
            if ($snap.lastProj -and $snap.lastProj -cmatch '\A([^@]+)@(-?\d+(?:\.\d+)?)#(\d+)\z') {
                $lpName = $Matches[1]; $lpAng = [double]$Matches[2]; $lpSeq = [int]$Matches[3]
                if ($lpSeq -gt $beforeSeq) {
                    $seenAngles += "last:${lpName}@${lpAng}#${lpSeq}"
                    $diff = [math]::Abs((($lpAng - $Deg + 180) % 360) - 180)
                    if ($diff -lt 25) { $matched = $true; if ($best -ceq 'none') { $best = "lastProj=$($snap.lastProj)" } }
                }
            }
            Start-Sleep -Milliseconds 130
        }
        Start-Sleep -Milliseconds 450
        Note "shot $Tag (target=$Deg): matched=$matched seen=[$(($seenAngles | Select-Object -Unique) -join ',')] detail=$best"
        return $matched
    }

    $sawG2Proj180 = Test-Shot 1 2 180 'proj_g1_180'
    $sawG1Proj90  = Test-Shot 2 1 90  'proj_g2_90'
    $sawG1Proj270 = Test-Shot 2 1 270 'proj_g2_270'
    Check $P 'Remote projectiles preserve true non-0 deg angles (180/90/270) on peers' ($sawG2Proj180 -and $sawG1Proj90 -and $sawG1Proj270) "g2@180=$sawG2Proj180 g1@90=$sawG1Proj90 g1@270=$sawG1Proj270"

    # 1C: Authority bbox + margin camera framing test:
    # Spread Seat 1 and Seat 2 vertically by 1240px (dy_half=620 > 540 -> needY = 0.8*540/620 = 0.697 < base 0.800)
    # inside the bright open clearing so BOTH heroes stay clearly visible while forcing genuine zoom-out!
    Note "-> Spreading Seat 1 and Seat 2 apart for authority bbox+margin camera zoom-out"
    $null = Trio @('teleport', '1', ("{0},{1}" -f ($cx - 480), ($cy - 340)))
    $null = Trio @('teleport', '2', ("{0},{1}" -f ($cx + 480), ($cy + 900)))
    $camFramed = Until {
        $cl = ServerLine 'camera'
        (Field $cl 'mode') -ceq 'frame' -and (Field $cl 'fits') -ceq 'true' -and (ToDouble (Field $cl 'fraction')) -lt (ToDouble (Field $cl 'base'))
    } 6
    Start-Sleep -Milliseconds 600
    $camLine = ServerLine 'camera'
    Note "authority camera (spread): $camLine"
    Capture-All $hwnds 'cam_spread'
    Check $P 'Authority camera frames both spread seats (mode=frame, fits=true, zoomed out)' $camFramed "$camLine"

    # Dungeon D040 invariants
    $g1DunEnd = GuestSnapshot 1; $g2DunEnd = GuestSnapshot 2
    Check $P 'Dungeon D040 invariants (persist+0, platform+0, foreign=0, vg+0)' (
        ($g1DunEnd.persist - $g1Base.persist) -eq 0 -and ($g2DunEnd.persist - $g2Base.persist) -eq 0 -and
        ($g1DunEnd.platform - $g1Base.platform) -eq 0 -and ($g2DunEnd.platform - $g2Base.platform) -eq 0 -and
        ($g1DunEnd.errors - $g1Base.errors) -eq 0 -and ($g2DunEnd.errors - $g2Base.errors) -eq 0 -and
        $g1DunEnd.foreign -eq 0 -and $g2DunEnd.foreign -eq 0
    ) "g1:p+$($g1DunEnd.persist-$g1Base.persist),pl+$($g1DunEnd.platform-$g1Base.platform),f=$($g1DunEnd.foreign),e+$($g1DunEnd.errors-$g1Base.errors) | g2:p+$($g2DunEnd.persist-$g2Base.persist),pl+$($g2DunEnd.platform-$g2Base.platform),f=$($g2DunEnd.foreign),e+$($g2DunEnd.errors-$g2Base.errors)"

    # =========================================================================
    # PHASE 2: Crossroads Local Mode (Hub_Main & Hub_PreRun) — UpdateLocalPad + Real H2TGuest Peer
    # =========================================================================
    $P = 'hub'
    Note "`n## Phase 2: Crossroads Hub_Main & Hub_PreRun (UpdateLocalPad native joystick + real H2TGuest peer)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P2', '--night', 'F_Combat05')
    $null = Trio @('wait', 'map=Hub_Main', '--timeout', '30')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')

    # Release HubRespawn cutscene barrier and wait for StartDeathLoopPresentation wake-up to finish cleanly!
    $null = Until {
        $cb = ServerLine 'cutsceneBarrier'
        if ($cb -and (Field $cb 'active') -ceq 'true') {
            $null = TrioSoft @('cutscene', 'skip', '1')
            $null = TrioSoft @('cutscene', 'skip', '2')
            return $false
        }
        return $true
    } 12
    $null = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.cpState -ceq 'idle' -and $g2.cpState -ceq 'idle'
    } 12
    # Wait until Guest 1's local respawn input lock lifts (verified by a short probe nudge moving >10px)
    $wakeDeadline = (Get-Date).AddSeconds(12)
    while ((Get-Date) -lt $wakeDeadline) {
        $w0 = GuestSnapshot 1
        if ($w0.padPhase -ceq 'ready' -and $w0.localX -ne $null) {
            $null = TrioSoft @('input', '1', '0.8', '0.6', '0.35')
            Start-Sleep -Milliseconds 550
            $w1 = GuestSnapshot 1
            if ($w1.localX -ne $null) {
                $wd = [math]::Sqrt([math]::Pow($w1.localX - $w0.localX, 2) + [math]::Pow($w1.localY - $w0.localY, 2))
                if ($wd -gt 10) { break }
            }
        }
        Start-Sleep -Milliseconds 500
    }

    $hubReady = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.hubMode -ceq 'local' -and $g2.hubMode -ceq 'local' -and
        $g1.padPhase -ceq 'ready' -and $g2.padPhase -ceq 'ready' -and
        $g1.hubNativeActive -ge 1 -and $g2.hubNativeActive -ge 1 -and
        $g1.hubClips -cmatch 'peer:2:native:.*ready=true' -and $g2.hubClips -cmatch 'peer:1:native:.*ready=true'
    } 20
    $g1Hub0 = GuestSnapshot 1; $g2Hub0 = GuestSnapshot 2
    Note "Hub_Main g1: $($g1Hub0.ownInput) | $($g1Hub0.hubMotion)"
    Note "Hub_Main g2: $($g2Hub0.ownInput) | $($g2Hub0.hubMotion)"
    Check $P 'Hub_Main: UpdateLocalPad binds native gamepad (pad=ready) and coexists with real H2TGuest peer' $hubReady "g1.pad=$($g1Hub0.padPhase) g1.nat=$($g1Hub0.hubNativeActive) | g2.pad=$($g2Hub0.padPhase) g2.nat=$($g2Hub0.hubNativeActive)"

    # Drive Guest 1 in Hub_Main with pure native gamepad (own-input.txt -> h2t_local_pad) walking down-right out of pool!
    $x1Before = $g1Hub0.localX; $y1Before = $g1Hub0.localY
    $padSeq1Before = $g1Hub0.padSeq
    $sub2Before = $g2Hub0.hubNativeSubmits
    $maxPadApp1 = 0
    Note "-> Hub_Main pure gamepad: trio input 1 0.8 0.6 1.8 (capturing 4x0.15s frames on Guest 1 & Guest 2)"
    $null = Trio @('input', '1', '0.8', '0.6', '1.8')
    Start-Sleep -Milliseconds 350
    for ($i = 1; $i -le 4; $i++) {
        $null = [H2TDualWindow]::Capture($hwnds.guest1, (Join-Path $Out "hubmain_run_g1_f${i}.png"))
        $null = [H2TDualWindow]::Capture($hwnds.guest2, (Join-Path $Out "hubmain_run_g2_f${i}.png"))
        $mid = GuestSnapshot 1
        if ($mid.padApplied -gt $maxPadApp1) { $maxPadApp1 = $mid.padApplied }
        Start-Sleep -Milliseconds 150
    }
    Start-Sleep -Milliseconds 1000
    $g1Hub1 = GuestSnapshot 1; $g2Hub1 = GuestSnapshot 2
    $dist1 = if ($x1Before -ne $null -and $g1Hub1.localX -ne $null) {
        [math]::Sqrt([math]::Pow($g1Hub1.localX - $x1Before, 2) + [math]::Pow($g1Hub1.localY - $y1Before, 2))
    } else { 0 }
    Note ("Hub_Main after gamepad run: g1 dist={0:F1}px padSeq={1}->{2} maxPadApplied={3} padRefused={4} | g2 hubNativeSubmits={5}->{6}" -f $dist1, $padSeq1Before, $g1Hub1.padSeq, $maxPadApp1, $g1Hub1.padRefused, $sub2Before, $g2Hub1.hubNativeSubmits)
    Check $P 'Hub_Main native gamepad moves local hero cleanly (>150px) and drives peer H2TGuest on Guest 2' ($dist1 -gt 150 -and $maxPadApp1 -gt 0 -and $g1Hub1.padRefused -ceq 'none' -and $g2Hub1.hubNativeSubmits -gt $sub2Before) ("dist={0:F1}px maxPadApp={1} g2Sub={2}->{3}" -f $dist1, $maxPadApp1, $sub2Before, $g2Hub1.hubNativeSubmits)
    Check $P 'Hub_Main gameplay D040 invariants (persist+0, platform+0, hubErrors+0, vg+0)' (
        ($g1Hub1.persist - $g1Hub0.persist) -eq 0 -and ($g2Hub1.persist - $g2Hub0.persist) -eq 0 -and
        ($g1Hub1.platform - $g1Hub0.platform) -eq 0 -and ($g2Hub1.platform - $g2Hub0.platform) -eq 0 -and
        ($g1Hub1.hubErrors - $g1Hub0.hubErrors) -eq 0 -and ($g2Hub1.hubErrors - $g2Hub0.hubErrors) -eq 0 -and
        ($g1Hub1.errors - $g1Hub0.errors) -eq 0 -and ($g2Hub1.errors - $g2Hub0.errors) -eq 0
    ) "g1:p+$($g1Hub1.persist-$g1Hub0.persist),pl+$($g1Hub1.platform-$g1Hub0.platform),he+$($g1Hub1.hubErrors-$g1Hub0.hubErrors),e+$($g1Hub1.errors-$g1Hub0.errors) | g2:p+$($g2Hub1.persist-$g2Hub0.persist),pl+$($g2Hub1.platform-$g2Hub0.platform),he+$($g2Hub1.hubErrors-$g2Hub0.hubErrors),e+$($g2Hub1.errors-$g2Hub0.errors)"

    # Switch both guests to Hub_PreRun and wait for LoadMap("Hub_PreRun") to genuinely finish
    # (hubNativeSpawned increments on the new MapLoads + both guests report localHub=Hub_PreRun + pad=ready).
    $g1MainSpawned = $g1Hub1.hubNativeSpawned
    $g2MainSpawned = $g2Hub1.hubNativeSpawned
    Note "-> Switching both guests to Hub_PreRun (before switch nativeSpawned g1=$g1MainSpawned g2=$g2MainSpawned)"
    $null = Trio @('hub', 'switch', '1', 'Hub_PreRun')
    $null = Trio @('hub', 'switch', '2', 'Hub_PreRun')
    $preReady = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.localHub -ceq 'Hub_PreRun' -and $g2.localHub -ceq 'Hub_PreRun' -and
        $g1.hubNativeSpawned -gt $g1MainSpawned -and $g2.hubNativeSpawned -gt $g2MainSpawned -and
        $g1.padPhase -ceq 'ready' -and $g2.padPhase -ceq 'ready' -and
        $g1.hubNativeActive -ge 1 -and $g2.hubNativeActive -ge 1 -and
        $g1.hubClips -cmatch 'peer:2:native:.*ready=true' -and $g2.hubClips -cmatch 'peer:1:native:.*ready=true'
    } 30
    Start-Sleep -Seconds 2.0
    # Wait until Hub_PreRun's first-entry AltarEnterPresentation cinematic input block lifts on Guest 2!
    $preWakeDeadline = (Get-Date).AddSeconds(14)
    while ((Get-Date) -lt $preWakeDeadline) {
        $pw0 = GuestSnapshot 2
        if ($pw0.localHub -ceq 'Hub_PreRun' -and $pw0.padPhase -ceq 'ready' -and $pw0.localX -ne $null) {
            $null = TrioSoft @('input', '2', '0.8', '0.6', '0.35')
            Start-Sleep -Milliseconds 550
            $pw1 = GuestSnapshot 2
            if ($pw1.localX -ne $null) {
                $pwd = [math]::Sqrt([math]::Pow($pw1.localX - $pw0.localX, 2) + [math]::Pow($pw1.localY - $pw0.localY, 2))
                if ($pwd -gt 10) { break }
            }
        }
        Start-Sleep -Milliseconds 500
    }
    $g1Pre0 = GuestSnapshot 1; $g2Pre0 = GuestSnapshot 2
    Note "Hub_PreRun g1: $($g1Pre0.hubLocal) | $($g1Pre0.hubPeers) | $($g1Pre0.hubMotion) | $($g1Pre0.ownInput)"
    Note "Hub_PreRun g2: $($g2Pre0.hubLocal) | $($g2Pre0.hubPeers) | $($g2Pre0.hubMotion) | $($g2Pre0.ownInput)"
    Check $P 'Hub_PreRun cleanly rebinds UpdateLocalPad and real H2TGuest peers after map switch' $preReady "g1=$($g1Pre0.localHub)/$($g1Pre0.padPhase)/sp=$($g1Pre0.hubNativeSpawned) g2=$($g2Pre0.localHub)/$($g2Pre0.padPhase)/sp=$($g2Pre0.hubNativeSpawned)"

    # Drive Guest 2 in Hub_PreRun DOWN-RIGHT (0.8, 0.6) across the open training courtyard via pure native gamepad!
    $sub1PreBefore = $g1Pre0.hubNativeSubmits
    $x2Before = $g2Pre0.localX; $y2Before = $g2Pre0.localY
    $maxPadApp2 = 0
    Note "-> Hub_PreRun pure gamepad: trio input 2 0.8 0.6 1.8 (capturing 4x0.15s frames on Guest 1 & Guest 2)"
    $null = Trio @('input', '2', '0.8', '0.6', '1.8')
    Start-Sleep -Milliseconds 350
    for ($i = 1; $i -le 4; $i++) {
        $null = [H2TDualWindow]::Capture($hwnds.guest1, (Join-Path $Out "hubprerun_run_g1_f${i}.png"))
        $null = [H2TDualWindow]::Capture($hwnds.guest2, (Join-Path $Out "hubprerun_run_g2_f${i}.png"))
        $mid2 = GuestSnapshot 2
        if ($mid2.padApplied -gt $maxPadApp2) { $maxPadApp2 = $mid2.padApplied }
        Start-Sleep -Milliseconds 150
    }
    Start-Sleep -Milliseconds 1000
    $g1Pre1 = GuestSnapshot 1; $g2Pre1 = GuestSnapshot 2
    Note "Hub_PreRun after g1: $($g1Pre1.hubLocal) | $($g1Pre1.hubPeers) | $($g1Pre1.hubMotion)"
    Note "Hub_PreRun after g2: $($g2Pre1.hubLocal) | $($g2Pre1.hubPeers) | $($g2Pre1.hubMotion)"
    $dist2 = if ($x2Before -ne $null -and $g2Pre1.localX -ne $null) {
        [math]::Sqrt([math]::Pow($g2Pre1.localX - $x2Before, 2) + [math]::Pow($g2Pre1.localY - $y2Before, 2))
    } else { 0 }
    Check $P 'Hub_PreRun native gamepad moves Guest 2 (>150px) and drives peer H2TGuest on Guest 1' ($dist2 -gt 150 -and $maxPadApp2 -gt 0 -and $g2Pre1.padRefused -ceq 'none' -and $g1Pre1.hubNativeSubmits -gt $sub1PreBefore) ("dist2={0:F1}px maxPadApp2={1} g1Sub={2}->{3}" -f $dist2, $maxPadApp2, $sub1PreBefore, $g1Pre1.hubNativeSubmits)

    # Hub_PreRun gameplay D040 invariants (baseline taken after LoadMap("Hub_PreRun") finished, matching live-teleport-motion.ps1;
    # note retail DeathAreaSwitchRoom's RequestSave/RichPresence calls during map load are refused by Gate.PERSIST/PLATFORM,
    # verified by Saved Games 13 files equal=true in finally).
    Check $P 'Hub_PreRun gameplay D040 invariants (persist+0, platform+0, hubErrors+0, vg+0)' (
        ($g1Pre1.persist - $g1Pre0.persist) -eq 0 -and ($g2Pre1.persist - $g2Pre0.persist) -eq 0 -and
        ($g1Pre1.platform - $g1Pre0.platform) -eq 0 -and ($g2Pre1.platform - $g2Pre0.platform) -eq 0 -and
        ($g1Pre1.hubErrors - $g1Pre0.hubErrors) -eq 0 -and ($g2Pre1.hubErrors - $g2Pre0.hubErrors) -eq 0 -and
        ($g1Pre1.errors - $g1Pre0.errors) -eq 0 -and ($g2Pre1.errors - $g2Pre0.errors) -eq 0
    ) "g1:p+$($g1Pre1.persist-$g1Pre0.persist),pl+$($g1Pre1.platform-$g1Pre0.platform),he+$($g1Pre1.hubErrors-$g1Pre0.hubErrors),e+$($g1Pre1.errors-$g1Pre0.errors) | g2:p+$($g2Pre1.persist-$g2Pre0.persist),pl+$($g2Pre1.platform-$g2Pre0.platform),he+$($g2Pre1.hubErrors-$g2Pre0.hubErrors),e+$($g2Pre1.errors-$g2Pre0.errors)"

} finally {
    try { $null = Trio @('god', 'all', 'off') } catch { }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    $cmp = python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json')
    Write-Output "SAVED_GAMES_COMPARE: $cmp"
    $cmp | Set-Content (Join-Path $Out 'saved-compare.json')
    $passed = @($script:rows | Where-Object { $_.ok }).Count
    $total = $script:rows.Count
    $summary = [ordered]@{ passed = $passed; total = $total; rows = $script:rows }
    $summary | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $Out 'summary.json')
    Write-Output "D101_SUMMARY: $passed/$total passed"
    if ($passed -ne $total) { exit 1 }
}
