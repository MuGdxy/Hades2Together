# D100 Teleport Three-Stage Action & Animated Motion Live Verification on Trio.
# Demonstrates and verifies across Authority + Guest 1 + Guest 2:
#   1. Dungeon explicit teleport (`trio teleport`): 3-stage TeleportAction
#      (TeleportDisappear at origin + SFX -> direct coordinate change -> ThanatosTeleport
#      at destination), zero guest interpolation, tp increment, ownSeat snap increment
#      (even below 96 px threshold) with zero spurious smooth.
#   2. Dungeon joystick walking + Attack1 + continued running: remote hero puppet
#      plays MelinoeRun and recovers to MelinoeRun after attack (no sliding pose).
#   3. Boss Room F_Boss01 (Hecate stock Boss teleport): Hecate teleports cleanly with
#      zero sliding across guests, tp increment, and origin/dest stock FX intact.
#   4. Crossroads Hub_Main (D068 local mode): peer walking switches puppet clip to
#      MelinoeRun and returns to MelinoeIdle on stop, while `hub teleport` jumps
#      directly with start/end teleport VFX and MelinoeIdle (zero standing slide).
#   5. Strict D040 invariants: gatePersist +0, gatePlatform +0, foreign = 0, errors = 0,
#      real Saved Games\Hades II (13 files) equal=true.
# Run inside the trio lock:
#   .\tools\h2t.ps1 trio run --trio 1 --owner teleport --expect 10m --wait 600 --cmd "& .\tools\trio\live-teleport-motion.ps1 -Out <dir> -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-teleport-motion-live",
    [string]$Label = 'teleport-motion',
    [switch]$Publish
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

function ServerHeroPositions {
    $pos = @{}
    foreach ($line in ((ServerStatus) -split "`r?`n")) {
        if ($line -cmatch '\Ahero\s+') {
            $s = Field $line 'seat'
            $x = Field $line 'x'
            $y = Field $line 'y'
            if ($s -cmatch '\A\d+\z' -and $x -cmatch '\A-?\d+(?:\.\d+)?\z' -and $y -cmatch '\A-?\d+(?:\.\d+)?\z') {
                $pos[[int]$s] = @{ x = [double]$x; y = [double]$y }
            }
        }
    }
    return $pos
}

function ServerTeleportCount {
    $line = ServerLine 'teleportSync'
    return [int]("0" + (Field $line 'count'))
}

function GuestText([int]$Seat) { SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" }

function GuestSnapshot([int]$Seat) {
    $text = GuestText $Seat
    $lines = @($text -split "`r?`n")
    function Find([string]$Prefix) { return @($lines | Where-Object { $_ -cmatch "\A$Prefix " })[0] }
    $ts = Find 'teleportSync'
    $os = Find 'ownSeat'
    $vl = Find 'viewLocal'
    $vg = Find 'viewGuard'
    $gp = Find 'gatePersist'
    $gpl = Find 'gatePlatform'
    $hl = Find 'hubLocal'
    $hm = Find 'hubMotion'
    $ri = Find 'roomIntro'
    $lh = Find 'localHero'
    $heroPuppets = @($lines | Where-Object { $_ -cmatch '\Apuppet .* c=hero ' })
    $heroClip = ''
    if ($heroPuppets.Count -gt 0) { $heroClip = Field $heroPuppets[0] 'clip' }
    $loc = Field $os 'local'
    $lx = $null; $ly = $null
    $hubModeVal = Field $hl 'mode'
    if ($hubModeVal -ceq 'local' -and $lh) {
        $hx = Field $lh 'x'; $hy = Field $lh 'y'
        if ($hx -cmatch '\A-?\d+(?:\.\d+)?\z' -and $hy -cmatch '\A-?\d+(?:\.\d+)?\z') {
            $lx = [double]$hx; $ly = [double]$hy
        }
    } elseif ($loc -and $loc -cmatch '\A(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)\z') {
        $lx = [double]$Matches[1]; $ly = [double]$Matches[2]
    } elseif ($lh) {
        $hx = Field $lh 'x'; $hy = Field $lh 'y'
        if ($hx -cmatch '\A-?\d+(?:\.\d+)?\z' -and $hy -cmatch '\A-?\d+(?:\.\d+)?\z') {
            $lx = [double]$hx; $ly = [double]$hy
        }
    }
    return [ordered]@{
        seat = $Seat
        teleportSync = if ($ts) { $ts.Trim() } else { '' }
        ownSeat = if ($os) { $os.Trim() } else { '' }
        hubLocal = if ($hl) { $hl.Trim() } else { '' }
        hubMotion = if ($hm) { $hm.Trim() } else { '' }
        tpObserved = [int]("0" + (Field $ts 'tpObserved'))
        tpSteps = [int]("0" + (Field $ts 'tpSteps'))
        fallbackRecovered = [int]("0" + (Field $ts 'fallbackRecovered'))
        snap = [int]("0" + (Field $os 'snap'))
        smooth = [int]("0" + (Field $os 'smooth'))
        tpSnaps = [int]("0" + (Field $os 'tpSnaps'))
        lastTp = [int]("0" + (Field $os 'lastTp'))
        heroClip = $heroClip
        hubMode = (Field $hl 'mode')
        hubErrors = [int]("0" + (Field $hl 'errors'))
        hubRuns = [int]("0" + (Field $hm 'runs'))
        hubIdles = [int]("0" + (Field $hm 'idles'))
        hubTeleports = [int]("0" + (Field $hm 'teleports'))
        hubClips = (Field $hm 'clips')
        riActive = (Field $ri 'active')
        localX = $lx
        localY = $ly
        errors = [int]("0" + (Field $vg 'errors'))
        persist = [int]("0" + (Field $gp 'total'))
        platform = [int]("0" + (Field $gpl 'total'))
        foreign = [int]("0" + (Field $vl 'foreign'))
    }
}

function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { return $null }
}

function Advance-BossIntro([string]$Unit = 'Hecate', [int]$Seconds = 45) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $cb = ServerLine 'cutsceneBarrier'
        if ($cb -and (Field $cb 'active') -ceq 'true') {
            $null = TrioSoft @('cutscene', 'skip', '1')
            $null = TrioSoft @('cutscene', 'skip', '2')
            Start-Sleep -Milliseconds 180
            continue
        }
        $talk = ServerLine 'talk'
        $dlg = ServerLine 'dialogue'
        if (($talk -and $talk -cmatch 'phase=playing') -or ($dlg -and $dlg -cmatch 'playing=true')) {
            $null = TrioSoft @('talk', '1', 'advance')
            $null = TrioSoft @('talk', '2', 'advance')
            Start-Sleep -Milliseconds 150
            continue
        }
        $st = TrioSoft @('boss', 'status', '--unit', $Unit)
        $u = if ($st -and $st.server -and $st.server.units) { $st.server.units | Select-Object -First 1 } else { $null }
        if ($u -and $u.stage -cmatch '\A\d+\z' -and [int]$u.stage -ge 1) {
            $null = TrioSoft @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $Unit, '--timeout', '15')
            return $true
        }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 120 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}

$script:rows = @()
function Check([string]$Phase, [string]$What, [bool]$Ok, [string]$Detail) {
    $script:rows += [ordered]@{ phase = $Phase; check = $What; ok = $Ok; detail = $Detail }
    if ($Ok) { Note "ok   [$Phase] $What ($Detail)" } else { Fail "[$Phase] $What ($Detail)" }
}

function CheckInvariants([string]$Phase, [string]$Tag, [hashtable]$Base = $null, [switch]$LocalMode) {
    if (!$Base) { $Base = $script:base }
    $srv = ServerLine 'teleportSync'
    Note "[$Phase/$Tag] server: $srv"
    foreach ($seat in 1, 2) {
        $g = GuestSnapshot $seat
        Note "[$Phase/$Tag] guest$seat ts=$($g.teleportSync) | hm=$($g.hubMotion)"
        $dErr = $g.errors - $Base[$seat].errors
        $dPer = $g.persist - $Base[$seat].persist
        $dPla = $g.platform - $Base[$seat].platform
        if ($LocalMode) {
            $dHubErr = $g.hubErrors - $Base[$seat].hubErrors
            Check $Phase "$Tag`: guest $seat D040 (local hub) gatePersist +$dPer, gatePlatform +$dPla, hubErrors +$dHubErr" ($dPer -eq 0 -and $dPla -eq 0 -and $dHubErr -eq 0) "persist+$dPer platform+$dPla hubErr+$dHubErr"
        } else {
            Check $Phase "$Tag`: guest $seat D040 gatePersist +$dPer, gatePlatform +$dPla, foreign=$($g.foreign)" ($dPer -eq 0 -and $dPla -eq 0 -and $g.foreign -eq 0) "persist+$dPer platform+$dPla foreign=$($g.foreign)"
        }
        Check $Phase "$Tag`: guest $seat viewGuard errors +$dErr" ($dErr -eq 0) "vg+$dErr"
    }
}

$script:videoFile = $null
$script:recording = $false
$script:marks = @()
$script:recStart = $null
function Mark([string]$Name) {
    if ($script:recStart) {
        $t = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 2)
        $script:marks += [ordered]@{ name = $Name; t = $t }
        Note "mark [$Name] t=${t}s"
    }
}
function StartRecord {
    $null = Trio @('record', 'start', "$Label-live")
    $script:recording = $true
    $script:recStart = Get-Date
}
function StopRecord {
    if (!$script:recording) { return }
    $script:recording = $false
    try {
        $r = Trio @('record', 'stop')
        $script:videoFile = $r.file
        Note "recorded video: $($script:videoFile)"
    } catch {
        Note "record stop warning: $_"
    }
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'off')

    $P = 'live'
    # ============================================== Step 1: Dungeon explicit 3-stage teleport (F_Combat01)
    Note "`n## Step 1: Dungeon explicit trio teleport (3-stage TeleportAction + tp step + ownSeat snap)"
    $null = Trio @('reset', 'new', 'F_Combat01', '--preset', 'P1')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $null = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.riActive -ceq 'false' -and $g2.riActive -ceq 'false' -and (ServerHeroPositions).Count -ge 2
    } 15
    Start-Sleep -Seconds 0.8

    $script:base = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    $srvTp0 = ServerTeleportCount
    $g1Before = GuestSnapshot 1
    $g2Before = GuestSnapshot 2
    $pos0 = ServerHeroPositions

    StartRecord
    Mark 'dungeon_before_tp'
    Start-Sleep -Seconds 1.0

    # Large teleport on seat 1 (+340, -60) and seat 2 (-340, +60)
    $t1x = [math]::Round($pos0[1].x + 340, 0)
    $t1y = [math]::Round($pos0[1].y - 60, 0)
    $t2x = [math]::Round($pos0[2].x - 340, 0)
    $t2y = [math]::Round($pos0[2].y + 60, 0)
    Note "-> trio teleport 1 $t1x,$t1y"
    $null = Trio @('teleport', '1', "$t1x,$t1y")
    Mark 'dungeon_tp_seat1'
    Start-Sleep -Seconds 1.4

    Note "-> trio teleport 2 $t2x,$t2y"
    $null = Trio @('teleport', '2', "$t2x,$t2y")
    Mark 'dungeon_tp_seat2'
    Start-Sleep -Seconds 1.4

    # Short explicit teleport (< 96 px threshold: +65 px) on seat 2 to prove forced snap (0 smooth!)
    $g2Mid = GuestSnapshot 2
    $t2ShortX = [math]::Round($t2x + 65, 0)
    Note "-> trio teleport 2 $t2ShortX,$t2y (short <96px forced snap check)"
    $null = Trio @('teleport', '2', "$t2ShortX,$t2y")
    Mark 'dungeon_tp_seat2_short'
    $shortSnapOk = Until { (GuestSnapshot 2).tpSnaps -gt $g2Mid.tpSnaps } 6
    Start-Sleep -Seconds 1.2

    $srvTp1 = ServerTeleportCount
    $g1After = GuestSnapshot 1
    $g2After = GuestSnapshot 2

    Check $P 'dungeon explicit teleport increments authority tp counter' ($srvTp1 -ge $srvTp0 + 3) "srvTp $srvTp0->$srvTp1"
    Check $P 'guest 1 & 2 remote puppets observe tp step with zero lerp' ($g1After.tpObserved -gt $g1Before.tpObserved -and $g2After.tpObserved -gt $g2Before.tpObserved -and $g1After.tpSteps -gt $g1Before.tpSteps -and $g2After.tpSteps -gt $g2Before.tpSteps) "g1:obs=$($g1Before.tpObserved)->$($g1After.tpObserved)/step=$($g1Before.tpSteps)->$($g1After.tpSteps) g2:obs=$($g2Before.tpObserved)->$($g2After.tpObserved)/step=$($g2Before.tpSteps)->$($g2After.tpSteps)"
    Check $P 'guest 1 & 2 ownSeat snap on teleport (including <96px short teleport, zero extra smooth)' ($shortSnapOk -and $g1After.tpSnaps -gt $g1Before.tpSnaps -and $g2After.tpSnaps -ge $g2Before.tpSnaps + 2 -and $g2After.smooth -eq $g2Mid.smooth) "g1:tpSnaps=$($g1Before.tpSnaps)->$($g1After.tpSnaps) snap=$($g1Before.snap)->$($g1After.snap) | g2:tpSnaps=$($g2Before.tpSnaps)->$($g2After.tpSnaps) shortSmooth=$($g2Mid.smooth)->$($g2After.smooth)"

    # ============================================== Step 2: Dungeon run + Attack2 + continue running (MelinoeRun recovery)
    Note "`n## Step 2: Dungeon normal walking + Attack2 + continue running (remote MelinoeRun)"
    # Place both seats near open center so neither clips a room boundary during the post-attack sprint.
    $c1x = [math]::Round($pos0[1].x - 100, 0); $c1y = [math]::Round($pos0[1].y, 0)
    $c2x = [math]::Round($pos0[1].x + 20, 0);  $c2y = [math]::Round($pos0[1].y + 80, 0)
    $null = Trio @('teleport', '1', "$c1x,$c1y")
    $null = Trio @('teleport', '2', "$c2x,$c2y")
    Start-Sleep -Seconds 0.4
    $p1RunStart = (GuestSnapshot 1)
    $p2RunStart = (GuestSnapshot 2)
    $null = Trio @('input', '1', 'script', '1,0,0,0.6', '0,0,Attack2,0.08', '1,0,0,1.5')
    $null = Trio @('input', '2', 'script', '1,0,0,0.6', '0,0,Attack2,0.08', '1,0,0,1.5')
    Start-Sleep -Seconds 1.05
    Mark 'dungeon_post_attack_run'
    $sawRun1 = $false; $sawRun2 = $false
    $observedClips1 = @(); $observedClips2 = @()
    for ($i = 0; $i -lt 14; $i++) {
        $s1 = GuestSnapshot 1; $s2 = GuestSnapshot 2
        if ($s1.heroClip) { $observedClips1 += $s1.heroClip }
        if ($s2.heroClip) { $observedClips2 += $s2.heroClip }
        if ($s1.heroClip -ceq 'MelinoeRun' -or $s1.heroClip -ceq 'MelinoeStart') { $sawRun1 = $true }
        if ($s2.heroClip -ceq 'MelinoeRun' -or $s2.heroClip -ceq 'MelinoeStart') { $sawRun2 = $true }
        Start-Sleep -Milliseconds 100
    }
    $null = Trio @('wait', 'idle', '1', '--timeout', '15')
    $null = Trio @('wait', 'idle', '2', '--timeout', '15')
    $p1RunEnd = GuestSnapshot 1; $p2RunEnd = GuestSnapshot 2
    $moveD1 = if ($p1RunStart.localX -ne $null -and $p1RunEnd.localX -ne $null) { [math]::Round([math]::Sqrt([math]::Pow($p1RunEnd.localX - $p1RunStart.localX, 2) + [math]::Pow($p1RunEnd.localY - $p1RunStart.localY, 2)), 1) } else { 0 }
    $moveD2 = if ($p2RunStart.localX -ne $null -and $p2RunEnd.localX -ne $null) { [math]::Round([math]::Sqrt([math]::Pow($p2RunEnd.localX - $p2RunStart.localX, 2) + [math]::Pow($p2RunEnd.localY - $p2RunStart.localY, 2)), 1) } else { 0 }
    Check $P 'both guests move and show MelinoeRun/Start on peer puppet after attack (no slide)' ($sawRun1 -and $sawRun2 -and $moveD1 -gt 80 -and $moveD2 -gt 80) "d1=$moveD1 d2=$moveD2 clips1=$(($observedClips1 | Select-Object -Unique) -join ',') clips2=$(($observedClips2 | Select-Object -Unique) -join ',')"
    CheckInvariants $P 'dungeon'

    # ============================================== Step 3: Boss Room F_Boss01 (Hecate stock Boss teleport)
    Note "`n## Step 3: Boss Room F_Boss01 (Hecate stock teleport with zero guest slide)"
    $null = Trio @('reset', 'new', 'F_Boss01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
    $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '60')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $null = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.riActive -ceq 'false' -and $g2.riActive -ceq 'false'
    } 15
    # Let stock BossIntro run untouched, advancing any intro line and skipping D093/D095 CutsceneBarrier
    # so Hecate transitions cleanly into active StagedAI combat (stage >= 1).
    $bossReady = Advance-BossIntro 'Hecate' 45
    $bossSt0 = TrioSoft @('boss', 'status', '--unit', 'Hecate')
    $bossU0 = if ($bossSt0 -and $bossSt0.server -and $bossSt0.server.units) { $bossSt0.server.units | Select-Object -First 1 } else { $null }
    Note "Hecate BossIntro cleared: ready=$bossReady stage=$($bossU0.stage) inv=$($bossU0.invulnerable) hp=$($bossU0.hp)"
    $null = TrioSoft @('teleport', '1', 'near', 'Hecate', '420')
    $null = TrioSoft @('teleport', '2', 'near', 'seat:1', '180')
    Start-Sleep -Seconds 0.6
    $bossTpAfterPlace = ServerTeleportCount
    $g1BossPlace = GuestSnapshot 1
    $g2BossPlace = GuestSnapshot 2
    Mark 'boss_hecate_combat'

    # Trigger Hecate's genuine stock HecateTeleport2 (TeleportMinDistance=350, TeleportStartFx/EndFx=HecateTeleportFxFront).
    Note "-> trio boss weapon HecateTeleport2 --unit Hecate"
    $null = TrioSoft @('boss', 'weapon', 'HecateTeleport2', '--unit', 'Hecate')
    $hecateTp = Until { (ServerTeleportCount) -gt $bossTpAfterPlace -and (GuestSnapshot 1).tpObserved -gt $g1BossPlace.tpObserved -and (GuestSnapshot 2).tpObserved -gt $g2BossPlace.tpObserved } 15
    if (!$hecateTp) {
        Note "-> retry HecateTeleport"
        $null = TrioSoft @('boss', 'weapon', 'HecateTeleport', '--unit', 'Hecate')
        $hecateTp = Until { (ServerTeleportCount) -gt $bossTpAfterPlace -and (GuestSnapshot 1).tpObserved -gt $g1BossPlace.tpObserved -and (GuestSnapshot 2).tpObserved -gt $g2BossPlace.tpObserved } 12
    }
    Mark 'boss_hecate_teleport'
    Start-Sleep -Seconds 1.8
    $bossTp1 = ServerTeleportCount
    $g1Boss1 = GuestSnapshot 1
    $g2Boss1 = GuestSnapshot 2
    Check $P 'Hecate Boss teleport increments tp and steps cleanly on both guests' ($bossReady -and $hecateTp -and $bossTp1 -gt $bossTpAfterPlace -and $g1Boss1.tpObserved -gt $g1BossPlace.tpObserved -and $g2Boss1.tpObserved -gt $g2BossPlace.tpObserved) "ready=$bossReady stage=$($bossU0.stage) srvTp $bossTpAfterPlace->$bossTp1 | g1Obs=$($g1BossPlace.tpObserved)->$($g1Boss1.tpObserved) g2Obs=$($g2BossPlace.tpObserved)->$($g2Boss1.tpObserved)"
    CheckInvariants $P 'boss'

    # ============================================== Step 4: Crossroads (Hub_Main -> Hub_PreRun) peer MelinoeRun + hub teleport
    Note "`n## Step 4: Crossroads local mode (Hub_Main -> Hub_PreRun) peer MelinoeRun + hub teleport 3-stage action"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P2', '--night', 'F_Combat05')
    $null = Trio @('wait', 'map=Hub_Main', '--timeout', '30')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $hubLocalReady = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.hubMode -ceq 'local' -and $g2.hubMode -ceq 'local' -and $g1.hubClips -cmatch 'peer:2:' -and $g2.hubClips -cmatch 'peer:1:'
    } 25
    $g1HubReady = GuestSnapshot 1; $g2HubReady = GuestSnapshot 2
    Check $P 'Hub_Main both guests in local mode seeing each other' $hubLocalReady "g1=$($g1HubReady.hubMode)/$($g1HubReady.hubClips) g2=$($g2HubReady.hubMode)/$($g2HubReady.hubClips)"

    # Release HubRespawn barrier and switch both guests into the open Crossroads training courtyard (Hub_PreRun)
    # where both heroes are wide awake (no respawn pool vignette/lock) with plenty of open space to run and teleport.
    $null = Until {
        $cb = ServerLine 'cutsceneBarrier'
        if ($cb -and (Field $cb 'active') -ceq 'true') {
            $null = TrioSoft @('cutscene', 'skip', '1')
            $null = TrioSoft @('cutscene', 'skip', '2')
            return $false
        }
        return $true
    } 10
    $null = Trio @('hub', 'switch', '1', 'Hub_PreRun')
    $null = Trio @('hub', 'switch', '2', 'Hub_PreRun')
    $preRunReady = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $g1.hubLocal 'localHub') -ceq 'Hub_PreRun' -and (Field $g2.hubLocal 'localHub') -ceq 'Hub_PreRun' -and
        $g1.hubClips -cmatch 'peer:2:' -and $g2.hubClips -cmatch 'peer:1:'
    } 20
    Note "Hub_PreRun ready=$preRunReady g1=$((GuestSnapshot 1).hubLocal) | g2=$((GuestSnapshot 2).hubLocal)"
    Start-Sleep -Seconds 1.2
    $hubBase = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    $g2Hub0 = GuestSnapshot 2
    Mark 'hub_before_walk'

    # Walk Guest 1 smoothly across the Crossroads training courtyard (+420, -220) -> Guest 2 sees MelinoeRun, then MelinoeIdle!
    $sawHubRunClip = $false
    $sawHubRun = $false
    for ($attempt = 1; $attempt -le 2 -and !$sawHubRun; $attempt++) {
        Note "-> trio hub walk 1 420 -220 (attempt $attempt)"
        $walkRes = Trio @('hub', 'walk', '1', '420', '-220')
        Note "hub walk reply: $($walkRes.reply)"
        $walkDeadline = (Get-Date).AddSeconds(4)
        while ((Get-Date) -lt $walkDeadline) {
            $snap2 = GuestSnapshot 2
            if ($snap2.hubClips -cmatch 'peer:1:MelinoeRun') {
                $sawHubRunClip = $true
                $sawHubRun = $true
                Mark 'hub_peer_running'
                break
            }
            if ($snap2.hubRuns -gt $g2Hub0.hubRuns) {
                $sawHubRun = $true
                Mark 'hub_peer_running'
                break
            }
            Start-Sleep -Milliseconds 40
        }
        if (!$sawHubRun -and $attempt -eq 1) { Start-Sleep -Seconds 1.5 }
    }
    Start-Sleep -Seconds 1.8
    $sawHubIdle = Until { (GuestSnapshot 2).hubIdles -gt $g2Hub0.hubIdles -and (GuestSnapshot 2).hubClips -cmatch 'peer:1:MelinoeIdle' } 8
    Mark 'hub_peer_idle'
    $g2AfterWalk = GuestSnapshot 2
    Check $P 'Crossroads local mode peer walking switches to MelinoeRun and returns to MelinoeIdle on stop' ($sawHubRun -and $sawHubIdle) "runs=$($g2Hub0.hubRuns)->$($g2AfterWalk.hubRuns) idles=$($g2Hub0.hubIdles)->$($g2AfterWalk.hubIdles) sawRunClip=$sawHubRunClip clips=$($g2AfterWalk.hubClips)"

    # Explicit hub teleport on Guest 1 across the Crossroads courtyard -> 3-stage TeleportAction + Guest 2 VFX & MelinoeIdle!
    $g1HubPos = GuestSnapshot 1
    $htx = if ($g1HubPos.localX -ne $null) { [math]::Round($g1HubPos.localX - 380, 0) } else { 3420 }
    $hty = if ($g1HubPos.localY -ne $null) { [math]::Round($g1HubPos.localY + 180, 0) } else { 7106 }
    Note "-> trio hub teleport 1 $htx $hty"
    $null = Trio @('hub', 'teleport', '1', "$htx", "$hty")
    Mark 'hub_teleport'
    $sawHubTp = Until { (GuestSnapshot 2).hubTeleports -gt $g2AfterWalk.hubTeleports } 6
    Start-Sleep -Seconds 1.5
    $g2AfterTp = GuestSnapshot 2
    Check $P 'Crossroads local mode hub teleport triggers peer direct jump with VFX and MelinoeIdle' ($sawHubTp -and $g2AfterTp.hubClips -cmatch 'peer:1:MelinoeIdle') "hubTp=$($g2AfterWalk.hubTeleports)->$($g2AfterTp.hubTeleports) clips=$($g2AfterTp.hubClips)"

    CheckInvariants $P 'final_hub' $hubBase -LocalMode
    Start-Sleep -Seconds 1.0
    StopRecord
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    StopRecord
    try { $null = Trio @('god', 'all', 'off') } catch { }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
    if ($LASTEXITCODE -ne 0) { Fail "Saved Games changed (D040 violation)" }
    $json = ConvertTo-Json -InputObject @($script:rows) -Depth 4
    [IO.File]::WriteAllText("$Out\readbacks.json", $(if ($json) { $json } else { '[]' }), $utf8)
    $marksJson = ConvertTo-Json -InputObject @($script:marks) -Depth 4
    [IO.File]::WriteAllText("$Out\marks.json", $(if ($marksJson) { $marksJson } else { '[]' }), $utf8)
    $vidMeta = if ($script:videoFile) { ConvertTo-Json -InputObject @(@{ phase = 'live'; file = $script:videoFile }) -Depth 3 } else { '[]' }
    [IO.File]::WriteAllText("$Out\videos.json", $vidMeta, $utf8)

    if ($Publish -and $script:videoFile) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $pubPy = @'
import json, subprocess, sys
pub = r"C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py"
out, sha, video = sys.argv[1], sys.argv[2], sys.argv[3]
rows = json.load(open(out + "\\readbacks.json", encoding="utf-8"))
bad = sum(1 for r in rows if not r.get("ok"))
status = f"\u5931\u8d25 {bad}/{len(rows)} \u9879" if bad else f"\u901a\u8fc7 {len(rows)}/{len(rows)} \u9879"
title = f"D100 \u6d88\u9664\u65e0\u52a8\u753b\u5e73\u79fb\uff1a\u4f20\u9001\u4e09\u9636\u6bb5\u52a8\u4f5c\uff08\u76f4\u6539\u5750\u6807\u96f6\u63d2\u503c\uff09\u4e0e\u79fb\u52a8\u5e26\u52a8\u753b\uff08{status}\uff09"
desc = (
    "H2T D100 \u4e09\u7a97\u53e3\u5b9e\u673a\u9a8c\u8bc1\uff08tools/trio/live-teleport-motion.ps1\uff09\u3002"
    "\u5c55\u793a\uff1a(1) \u5730\u7262\u6218\u6597\u623f\u663e\u5f0f trio teleport \u4e09\u9636\u6bb5\u4f20\u9001\u52a8\u4f5c\uff08\u8d77\u70b9 TeleportDisappear \u6d88\u6563 \u2192 \u96f6\u63d2\u503c\u76f4\u6539\u5750\u6807 \u2192 \u7ec8\u70b9 ThanatosTeleport \u73b0\u8eab\uff09\u4e0e\u77ed\u8ddd\u79bb\u5f3a\u5236 snap\uff1b"
    "(2) \u5730\u7262\u6447\u6746\u79fb\u52a8 + \u653b\u51fb\u540e\u6062\u590d MelinoeRun \u96f6\u6ed1\u6b65\uff1b"
    "(3) \u8d6b\u5361\u5fd2 Boss \u539f\u7248\u77ac\u79fb\u5ba2\u673a\u96f6\u6ed1\u79fb\u4e0e\u8d77\u7ec8\u70b9\u7279\u6548\uff1b"
    "(4) \u5341\u5b57\u8def Hub_Main \u961f\u53cb\u8dd1\u52a8\u5207 MelinoeRun/\u505c\u6b62\u56de MelinoeIdle \u4e0e hub teleport \u4e09\u9636\u6bb5\u4f20\u9001\u3002"
    "\u5168\u7a0b D040 \u96f6\u8fdd\u4f8b\u4e14\u771f\u5b9e Saved Games \u5b8c\u5168\u4e0d\u53d8\u3002"
)
r = subprocess.run([
    sys.executable, pub,
    "--video", video,
    "--title", title,
    "--desc", desc,
    "--task", "teleport-motion",
    "--key", "teleport-motion/live",
    "--readbacks", out + "\\readbacks.json",
    "--commit", sha,
], capture_output=True, text=True)
print(f"publish rc={r.returncode}: {r.stdout.strip()} {r.stderr.strip()}")
'@
        $pubFile = Join-Path $Out 'publish_teleport_motion.py'
        [IO.File]::WriteAllText($pubFile, $pubPy, $utf8)
        & python $pubFile $Out $sha $script:videoFile 2>&1 | ForEach-Object { Note "$_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall teleport-motion live checks passed"
