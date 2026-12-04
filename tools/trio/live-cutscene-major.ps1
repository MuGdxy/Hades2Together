# D095 guest local major-cutscene synchronized replay + D093 barrier live verification
# on the resident trio (cutsceneplay):
#   Scenario 1a (runintro-full): fresh `reset new F_Opening01` triggers retail ShowRunIntro
#     -> RunInterstitialPresentation(RunIntroData[1]) across all 3 windows -> both guests
#     replay locally (`cutscenePlay op=interstitial state=playing`, then auto-done ->
#     `played>=1 completed>=1 errors=0`) -> barrier releases (`reason=all_done`), movement resumes.
#   Scenario 1b (runintro-skip): fresh `reset new F_Opening01` again -> Seat 1 clicks Skip
#     (`guestui 1 click cutscene skip`) -> Guest 1 immediately cancels local cutscene
#     (`cancelled>=1`), shows localized waiting banner ("正在等待 ... 结束过场动画（1/2）")
#     while Guest 2 keeps playing -> Guest 2 finishes & auto-reports `done` -> all_done release.
#   Scenario 2 (death-to-hub): `reset new F_Combat01 --preset P1`, clear enemies, god off,
#     kill Seat 1 + Seat 2 -> retail KillHero -> DeathPresentation plays across all 3 windows
#     (`cutscenePlay op=death`) -> auto-done -> authority loads Hub_Main -> both guests enter
#     local Hub_Main and play StartDeathLoopPresentation (`cutscenePlay op=hub_respawn`) ->
#     clean exit with normal Hub movement, and local Hub_Main <-> Hub_PreRun roaming does NOT
#     re-trigger hub_respawn!
#   Scenario 3 (biome-map): `reset new G_PostBoss01 --preset P2`, wait door=unlocked,
#     exit vote to H_Intro -> retail LeaveRoom runs BiomeMapPresentation(BiomeG -> BiomeH)
#     across all 3 windows (`cutscenePlay op=biome_map`) -> natural completion auto-done
#     -> all 3 windows enter H_Intro.
# Checks three-process readbacks, viewGuard errors +0, D040 gatePersist/gatePlatform +0
# during every puppet-mode cutscene (and D040 gate blocking stock persist/platform in Hub
# local mode), ImGui closed (imgui=0), and real Saved Games unchanged (13 files equal=true).
# Run inside the pool lock:
#   .\tools\h2t.ps1 trio run --owner cutsceneplay --expect 15m --wait 3600 --cmd "& .\tools\trio\live-cutscene-major.ps1 -Out <dir> -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-cutscene-major-live",
    [string]$Label = 'cutscene-major',
    [switch]$Publish
)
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
function ServerLine([string]$Head) {
    $deadline = (Get-Date).AddSeconds(2)
    do {
        $row = @((ServerStatus) -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
        if ($row) { return $row.Trim() }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    return ''
}

function GuestText([int]$Seat) { SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" }

function SumGateLine([string]$Line) {
    if (!$Line) { return 0 }
    $sum = 0
    foreach ($m in [regex]::Matches($Line, '=(\d+)')) { $sum += [int]$m.Groups[1].Value }
    return $sum
}

function GuestSnapshot([int]$Seat) {
    $text = GuestText $Seat
    $lines = @($text -split "`r?`n")
    function Find([string]$Prefix) { return @($lines | Where-Object { $_ -cmatch "\A$Prefix " })[0] }
    $p = Find 'puppets'
    $v = Find 'viewGuard'
    $gu = Find 'guestUi'
    $gp = Find 'gatePersist'
    $gpl = Find 'gatePlatform'
    $cut = Find 'cutscene'
    $cp = Find 'cutscenePlay'
    $cutStatus = @($lines | Where-Object { $_ -cmatch '\AcutsceneText key=status ' })[0]
    $hl = Find 'hubLocal'
    $vw = Find 'view'
    return [ordered]@{
        seat = $Seat
        puppets = [int]("0" + (Field $p 'count'))
        errors = [int]("0" + (Field $v 'errors'))
        persist = SumGateLine $gp
        platform = SumGateLine $gpl
        guestUi = if ($gu) { $gu.Trim() } else { '' }
        cutscene = if ($cut) { $cut.Trim() } else { '' }
        cutscenePlay = if ($cp) { $cp.Trim() } else { '' }
        cutStatus = if ($cutStatus) { $cutStatus.Trim() } else { '' }
        hubLocal = if ($hl) { $hl.Trim() } else { '' }
        view = if ($vw) { $vw.Trim() } else { '' }
        cpPlayed = [int]("0" + (Field $cp 'played'))
        cpCompleted = [int]("0" + (Field $cp 'completed'))
        cpCancelled = [int]("0" + (Field $cp 'cancelled'))
        cpErrors = [int]("0" + (Field $cp 'errors'))
        cpState = (Field $cp 'state')
        cpOp = (Field $cp 'op')
        cpLastOp = (Field $cp 'lastOp')
    }
}

function HeroPos([int]$Seat) {
    $line = ServerLine 'bodies'
    if ($line -and $line -cmatch "(?:\s|^)$Seat`:[^\s]+\s+id=\d+:x=(-?\d+(?:\.\d+)?):y=(-?\d+(?:\.\d+)?)") {
        return @{ x = [double]$Matches[1]; y = [double]$Matches[2]; src = 'bodies' }
    }
    $own = @((GuestText $Seat) -split "`r?`n" | Where-Object { $_ -cmatch '\AownSeat ' })[0]
    $auth = Field $own 'authority'
    if ($auth -and $auth -cmatch '\A(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)\z') {
        return @{ x = [double]$Matches[1]; y = [double]$Matches[2]; src = 'ownSeat' }
    }
    return $null
}

function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 150 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}

function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null }
}

$script:rows = @()
function Check([string]$Phase, [string]$What, [bool]$Ok, [string]$Detail) {
    $script:rows += [ordered]@{ phase = $Phase; check = $What; ok = $Ok; detail = $Detail }
    if ($Ok) { Note "ok   [$Phase] $What ($Detail)" } else { Fail "[$Phase] $What ($Detail)" }
}

function CheckInvariants([string]$Phase, [string]$Tag, [bool]$RequirePuppets = $true, [hashtable]$Since = $null, [bool]$LocalHub = $false) {
    $cb = ServerLine 'cutsceneBarrier'
    Note "[$Phase/$Tag] server: $cb"
    $ref = if ($Since) { $Since } else { $script:base }
    foreach ($seat in 1, 2) {
        $g = GuestSnapshot $seat
        Note "[$Phase/$Tag] guest$seat`: $($g.cutscene) | $($g.cutscenePlay)"
        $dErr = $g.errors - $script:base[$seat].errors
        $dPer = $g.persist - $ref[$seat].persist
        $dPla = $g.platform - $ref[$seat].platform
        $dCpErr = $g.cpErrors - $script:base[$seat].cpErrors
        $imgui = Field $g.guestUi 'imgui'
        if ($RequirePuppets) {
            Check $Phase "$Tag`: guest $seat puppets > 0 ($($g.puppets))" ($g.puppets -gt 0) "$($g.view)"
        }
        Check $Phase "$Tag`: guest $seat viewGuard errors +$dErr, cutscenePlay errors +$dCpErr" ($dErr -eq 0 -and $dCpErr -eq 0) "vg+$dErr cp+$dCpErr ($($g.cutscenePlay))"
        if ($LocalHub) {
            # In D068 Crossroads local mode, stock DeathLoopLogic / DeathAreaSwitchRoom calls
            # SetRichPresence / RequestSave and GuestGate refuses them (real Saved Games stays equal=true).
            Note "[$Phase/$Tag] guest$seat local-hub D040 gate refusals: persist+$dPer platform+$dPla"
        } else {
            Check $Phase "$Tag`: guest $seat D040 gatePersist +$dPer, gatePlatform +$dPla" ($dPer -eq 0 -and $dPla -eq 0) "persist+$dPer platform+$dPla"
        }
        Check $Phase "$Tag`: guest $seat ImGui closed (imgui=$imgui)" ($imgui -ceq '0') "$($g.guestUi)"
    }
}

$script:videoFile = $null
$script:recording = $false
$script:recStart = $null
$script:marks = [ordered]@{}
function Mark([string]$Name) {
    if ($script:recStart) {
        $sec = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 2)
        $script:marks[$Name] = $sec
        Note "[mark] $Name at t=${sec}s"
    }
}
function StartRecord {
    try {
        $null = Trio @('record', 'start', "$Label-live")
        $script:recording = $true
        $script:recStart = Get-Date
    } catch { Check 'record' 'recording started (D042)' $false "$_" }
}
function StopRecord {
    if (!$script:recording) { return }
    $script:recording = $false
    try { $r = Trio @('record', 'stop'); $script:videoFile = $r.file } catch { Note "record stop: $_" }
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    Note "=== 0. Reload trio with h2t-cutsceneplay worktree ==="
    $reloadRes = Trio @('reload')
    Note "reload: $($reloadRes | ConvertTo-Json -Compress -Depth 4)"
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = TrioSoft @('lang')
    $script:base = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    Note "start server: $(ServerLine 'cutsceneBarrier')"
    Note "start guest1: $($script:base[1].cutscenePlay)"
    Note "start guest2: $($script:base[2].cutscenePlay)"

    StartRecord

    # ========================================================== Scenario 1a: ShowRunIntro full natural playback
    $P = 'runintro-full'
    Note "`n## Scenario 1a: Fresh ShowRunIntro (RunInterstitialPresentation) synced across all 3 windows + auto done"
    $g1Pre = GuestSnapshot 1; $g2Pre = GuestSnapshot 2
    $null = Trio @('reset', 'new', 'F_Opening01')

    $introPlaying = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'true' -and (Field $cb 'cue') -cmatch '^interstitial' -and
        $g1.cpOp -ceq 'interstitial' -and $g1.cpState -ceq 'playing' -and
        $g2.cpOp -ceq 'interstitial' -and $g2.cpState -ceq 'playing'
    } 25
    $cb1a = ServerLine 'cutsceneBarrier'
    $g1Play = GuestSnapshot 1; $g2Play = GuestSnapshot 2
    Check $P 'ShowRunIntro engaged barrier with interstitial cue and BOTH guests entered local playback (state=playing)' $introPlaying "srv=$cb1a | g1=$($g1Play.cutscenePlay) | g2=$($g2Play.cutscenePlay)"
    Start-Sleep -Seconds 3
    Mark 'runintro_playing'
    CheckInvariants $P 'playing' $false

    # Wait for natural completion (~18-22s total) -> both guests auto-report done -> barrier releases.
    $introDone = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'false' -and (Field $cb 'reason') -ceq 'all_done' -and
        $g1.cpCompleted -gt $g1Pre.cpCompleted -and $g2.cpCompleted -gt $g2Pre.cpCompleted
    } 45
    $cb1aEnd = ServerLine 'cutsceneBarrier'
    $g1End = GuestSnapshot 1; $g2End = GuestSnapshot 2
    Check $P 'ShowRunIntro completed naturally on both guests (completed +1/+1, auto done -> reason=all_done)' $introDone "srv=$cb1aEnd | g1=$($g1End.cutscenePlay) | g2=$($g2End.cutscenePlay)"
    # Wait for F_Opening01 RoomEntranceMaterialize (~2s) to finish before checking movement.
    $null = Until { (ServerLine 'seatInputBlock') -notmatch '1:' } 6
    Start-Sleep -Milliseconds 1200
    Mark 'runintro_done'

    # Verify Seat 1 regains normal movement after ShowRunIntro finishes.
    $pos0 = HeroPos 1
    $null = Trio @('input', '1', '1', '1', '0.7')
    Start-Sleep -Milliseconds 1100
    $pos1 = HeroPos 1
    $dist1 = if ($pos0 -and $pos1) { [math]::Sqrt([math]::Pow($pos1.x - $pos0.x, 2) + [math]::Pow($pos1.y - $pos0.y, 2)) } else { 0 }
    Check $P 'Seat 1 moves freely after ShowRunIntro natural completion' ($dist1 -gt 20) "dist=$([math]::Round($dist1,1))"
    CheckInvariants $P 'after-full' $true @{ 1 = $g1Pre; 2 = $g2Pre }

    # ========================================================== Scenario 1b: ShowRunIntro skip flow (Seat 1 skips, waits for Seat 2)
    $P = 'runintro-skip'
    Note "`n## Scenario 1b: ShowRunIntro skip flow (Seat 1 skips -> cancels locally & waits for Seat 2 -> Seat 2 finishes -> release)"
    $g1Pre = GuestSnapshot 1; $g2Pre = GuestSnapshot 2
    $null = Trio @('reset', 'new', 'F_Opening01')

    $introPlaying2 = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'true' -and (Field $cb 'cue') -cmatch '^interstitial' -and
        $g1.cpState -ceq 'playing' -and $g2.cpState -ceq 'playing'
    } 25
    Check $P 'Second ShowRunIntro playing on both guests' $introPlaying2 "srv=$(ServerLine 'cutsceneBarrier') | g1=$((GuestSnapshot 1).cutscenePlay) | g2=$((GuestSnapshot 2).cutscenePlay)"
    Start-Sleep -Seconds 3

    # Seat 1 clicks Skip -> immediately cancels local playback & switches to waiting prompt!
    $skipRes = Trio @('guestui', '1', 'click', 'cutscene', 'skip')
    Note "seat 1 skip: $($skipRes | ConvertTo-Json -Compress)"
    $halfSkip = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'true' -and (Field $cb 'watching') -ceq '2' -and (Field $cb 'skipped') -ceq '1' -and
        $g1.cpCancelled -gt $g1Pre.cpCancelled -and (Field $g1.cutscene 'phase') -ceq 'waiting' -and
        $g2.cpState -ceq 'playing'
    } 10
    $g1Half = GuestSnapshot 1; $g2Half = GuestSnapshot 2
    Mark 'runintro_half_skip'
    Check $P 'Seat 1 skipped: local playback cancelled immediately, waiting banner shown, Seat 2 keeps playing' $halfSkip "srv=$(ServerLine 'cutsceneBarrier') | g1=$($g1Half.cutscenePlay) | g1Status=$($g1Half.cutStatus) | g2=$($g2Half.cutscenePlay)"
    Check $P 'Guest 1 waiting banner shows localized teammate wait (正在等待 ... 1/2)' ($g1Half.cutStatus -cmatch '正在等待' -and $g1Half.cutStatus -cmatch '1/2') $g1Half.cutStatus

    # Wait for Seat 2 to finish ShowRunIntro naturally -> barrier releases!
    $skipDone = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'false' -and (Field $cb 'reason') -ceq 'all_done' -and
        $g2.cpCompleted -gt $g2Pre.cpCompleted
    } 45
    Check $P 'Seat 2 finished naturally -> barrier released (reason=all_done) and UI cleared' $skipDone "srv=$(ServerLine 'cutsceneBarrier') | g1=$((GuestSnapshot 1).cutscene) | g2=$((GuestSnapshot 2).cutscenePlay)"
    CheckInvariants $P 'after-skip' $true

    # ========================================================== Scenario 2: DeathPresentation -> Hub_Main StartDeathLoopPresentation
    $P = 'death-to-hub'
    Note "`n## Scenario 2: All-down DeathPresentation -> Hub_Main StartDeathLoopPresentation + local Hub movement & no roaming replay"
    $null = Trio @('godkeep', 'off')
    $null = Trio @('reset', 'new', 'F_Combat01', '--preset', 'P1')
    $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '60')
    $null = Trio @('env', 'clear')
    $null = Trio @('wait', 'cleared', '--timeout', '30') -Soft
    $null = Trio @('wait', 'reward', '--timeout', '15') -Soft
    $null = Trio @('god', 'all', 'off')

    $g1Pre = GuestSnapshot 1; $g2Pre = GuestSnapshot 2
    $null = Trio @('hp', '1', '1')
    $s1Down = Until {
        if ((ServerLine 'down') -cmatch '1:down') { return $true }
        $null = TrioSoft @('hurt', '1', '5')
        return ((ServerLine 'down') -cmatch '1:down')
    } 15
    Check $P 'Seat 1 downed first' $s1Down (ServerLine 'down')
    $null = Trio @('hp', '2', '1')
    $null = Trio @('hurt', '2', '5')

    # Verify DeathPresentation plays synchronously across all 3 windows!
    $deathPlaying = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'true' -and (Field $cb 'cue') -ceq 'death' -and
        $g1.cpOp -ceq 'death' -and $g1.cpState -ceq 'playing' -and
        $g2.cpOp -ceq 'death' -and $g2.cpState -ceq 'playing'
    } 15
    $cbDeath = ServerLine 'cutsceneBarrier'
    $g1Death = GuestSnapshot 1; $g2Death = GuestSnapshot 2
    Check $P 'DeathPresentation engaged barrier (cue=death) and BOTH guests entered local death replay' $deathPlaying "srv=$cbDeath | g1=$($g1Death.cutscenePlay) | g2=$($g2Death.cutscenePlay)"
    Start-Sleep -Seconds 2
    Mark 'death_playing'
    CheckInvariants $P 'death-playing' $false @{ 1 = $g1Pre; 2 = $g2Pre } $false

    # Wait for Hub_Main to enter hub_respawn playback so we can mark it on video!
    $hubRespawnSeen = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        ($g1.cpOp -ceq 'hub_respawn' -and $g1.cpState -ceq 'playing') -or
        ($g2.cpOp -ceq 'hub_respawn' -and $g2.cpState -ceq 'playing')
    } 30
    if ($hubRespawnSeen) {
        Start-Sleep -Milliseconds 1200
        Mark 'hub_respawn_playing'
    }

    # Wait for DeathPresentation to finish on both guests -> authority transitions to Hub_Main -> both guests play hub_respawn!
    $deathAndHubDone = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $hlSrv = ServerLine 'hubLocal'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $hlSrv 'mode') -ceq 'local' -and (Field $hlSrv 'map') -ceq 'Hub_Main' -and
        (Field $g1.hubLocal 'mode') -ceq 'local' -and (Field $g1.hubLocal 'localHub') -ceq 'Hub_Main' -and
        (Field $g2.hubLocal 'mode') -ceq 'local' -and (Field $g2.hubLocal 'localHub') -ceq 'Hub_Main' -and
        $g1.cpLastOp -ceq 'hub_respawn' -and $g2.cpLastOp -ceq 'hub_respawn' -and
        $g1.cpCompleted -ge ($g1Pre.cpCompleted + 2) -and $g2.cpCompleted -ge ($g2Pre.cpCompleted + 2) -and
        (Field $cb 'active') -ceq 'false'
    } 60
    # Grab a mark during hub_respawn if still early, or right after hub_respawn!
    Mark 'hub_respawn_done'
    $g1Hub = GuestSnapshot 1; $g2Hub = GuestSnapshot 2
    Check $P 'Both guests completed DeathPresentation AND Hub_Main StartDeathLoopPresentation (+2 completed each, errors=0)' $deathAndHubDone "srv=$(ServerLine 'cutsceneBarrier') | g1=$($g1Hub.cutscenePlay) / $($g1Hub.hubLocal) | g2=$($g2Hub.cutscenePlay) / $($g2Hub.hubLocal)"
    CheckInvariants $P 'hub-after-respawn' $false @{ 1 = $g1Pre; 2 = $g2Pre } $true

    # Verify both guests move cleanly in Hub_Main and local Hub_PreRun <-> Hub_Main roaming does NOT re-trigger hub_respawn!
    $hubPlayed1 = $g1Hub.cpPlayed; $hubPlayed2 = $g2Hub.cpPlayed
    $null = Trio @('hub', 'teleport', '1', '80', '0')
    $null = Trio @('hub', 'switch', '1', 'Hub_PreRun')
    $inPreRun = Until { (Field (GuestSnapshot 1).hubLocal 'localHub') -ceq 'Hub_PreRun' } 20
    $null = Trio @('hub', 'switch', '1', 'Hub_Main')
    $backMain = Until { (Field (GuestSnapshot 1).hubLocal 'localHub') -ceq 'Hub_Main' } 20
    Start-Sleep -Seconds 2
    $g1Roam = GuestSnapshot 1; $g2Roam = GuestSnapshot 2
    Check $P 'Hub_Main <-> Hub_PreRun local roaming works freely and does NOT re-trigger StartDeathLoopPresentation' ($inPreRun -and $backMain -and $g1Roam.cpPlayed -eq $hubPlayed1 -and $g2Roam.cpPlayed -eq $hubPlayed2) "inPre=$inPreRun backMain=$backMain g1Played=$($g1Roam.cpPlayed)==$hubPlayed1 g2Played=$($g2Roam.cpPlayed)==$hubPlayed2"
    CheckInvariants $P 'hub-after-roam' $false @{ 1 = $g1Hub; 2 = $g2Hub } $true

    # ========================================================== Scenario 3: BiomeMapPresentation (G_PostBoss01 -> H_Intro)
    $P = 'biome-map'
    Note "`n## Scenario 3: G_PostBoss01 -> H_Intro BiomeMapPresentation synced across all 3 windows"
    $null = Trio @('reset', 'new', 'G_PostBoss01', '--preset', 'P2')
    $null = Trio @('wait', 'guests=G_PostBoss01', '--timeout', '60')
    $g1Pre = GuestSnapshot 1; $g2Pre = GuestSnapshot 2

    # Trigger retail LeaveRoom(G_PostBoss01 -> H_Intro) asynchronously via authority dual-control.txt
    # (same entry as `trio enter H_Intro`) so we can observe BiomeMapPresentation live across all 3 windows.
    $enterStatusPath = "$trioRoot\server\profile\Hades2Together\dual-enter-status.txt"
    Remove-Item -LiteralPath $enterStatusPath -ErrorAction SilentlyContinue
    $ctrlPath = "$trioRoot\server\profile\Hades2Together\dual-control.txt"
    $ctrlStream = [IO.File]::Open($ctrlPath, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try {
        $bytes = [Text.Encoding]::ASCII.GetBytes("enter H_Intro`n")
        $ctrlStream.Write($bytes, 0, $bytes.Length)
    } finally { $ctrlStream.Dispose() }
    Note "queued authority dual-control: enter H_Intro"

    $mapPlaying = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'true' -and (Field $cb 'cue') -cmatch '^biome_map' -and
        $g1.cpOp -ceq 'biome_map' -and $g1.cpState -ceq 'playing' -and
        $g2.cpOp -ceq 'biome_map' -and $g2.cpState -ceq 'playing'
    } 25
    $cbMap = ServerLine 'cutsceneBarrier'
    $g1Map = GuestSnapshot 1; $g2Map = GuestSnapshot 2
    Check $P 'BiomeMapPresentation engaged barrier (cue=biome_map) and BOTH guests entered local map replay' $mapPlaying "srv=$cbMap | g1=$($g1Map.cutscenePlay) | g2=$($g2Map.cutscenePlay)"
    Start-Sleep -Seconds 3
    Mark 'biome_map_playing'
    CheckInvariants $P 'biomemap-playing' $false @{ 1 = $g1Pre; 2 = $g2Pre } $false

    $mapDone = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'false' -and
        $g1.cpCompleted -gt $g1Pre.cpCompleted -and $g2.cpCompleted -gt $g2Pre.cpCompleted -and
        (Field $g1.view 'room') -ceq 'H_Intro' -and (Field $g2.view 'room') -ceq 'H_Intro'
    } 45
    $g1MapEnd = GuestSnapshot 1; $g2MapEnd = GuestSnapshot 2
    $enterReply = if (Test-Path -LiteralPath $enterStatusPath) { (SharedRead $enterStatusPath).Trim() } else { 'none' }
    Note "enter H_Intro status: $enterReply"
    Mark 'biome_map_done'
    Check $P 'BiomeMapPresentation finished cleanly on both guests (completed +1/+1) and all 3 windows entered H_Intro' $mapDone "srv=$(ServerLine 'cutsceneBarrier') | enter=$enterReply | g1=$($g1MapEnd.cutscenePlay) / $($g1MapEnd.view) | g2=$($g2MapEnd.cutscenePlay) / $($g2MapEnd.view)"
    CheckInvariants $P 'after-biomemap' $true @{ 1 = $g1Pre; 2 = $g2Pre } $false
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    StopRecord
    try { $null = TrioSoft @('godkeep', 'off') } catch { }
    try { $null = TrioSoft @('god', 'all', 'off') } catch { }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
    if ($LASTEXITCODE -ne 0) { Fail "Saved Games changed (D040 violation)" }
    $json = $script:rows | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText("$Out\readbacks.json", $(if ($json) { $json } else { '[]' }), $utf8)
    [IO.File]::WriteAllText("$Out\marks.json", ($script:marks | ConvertTo-Json -Depth 3), $utf8)
    if ($script:videoFile) {
        [IO.File]::WriteAllText("$Out\video.txt", "$($script:videoFile)`n", $utf8)
        Note "video: $($script:videoFile)"
    }
    $cbVideos = @([ordered]@{ section = 'cutscenebarrier'; key = 'cutscene/major'; ok = ($script:failures.Count -eq 0); file = $script:videoFile; rows = $script:rows.Count })
    [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $cbVideos -Depth 5), $utf8)
    if ($Publish -and $script:videoFile) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $pubPy = @'
import json, subprocess, sys
pub = r"C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py"
out, sha, video = sys.argv[1], sys.argv[2], sys.argv[3]
rows = json.load(open(out + "\\readbacks.json", encoding="utf-8"))
bad = sum(1 for r in rows if not r.get("ok"))
status = f"\u5931\u8d25 {bad}/{len(rows)} \u9879" if bad else f"\u901a\u8fc7 {len(rows)} \u9879"
title = f"D095 \u5ba2\u673a\u5927\u578b\u8fc7\u573a\u52a8\u753b\u672c\u5730\u540c\u6b65\u91cd\u653e\u4e0e D093 \u5c4f\u969c\u534f\u540c\uff08{status}\uff09"
desc = (
    "H2T D095 trio \u4e09\u7a97\u5b9e\u673a\u9a8c\u6536\uff08tools/trio/live-cutscene-major.ps1\uff09\uff1a"
    "1) \u5f00\u573a\u54c8\u8fea\u65af\u5e8f\u8a00 ShowRunIntro/RunInterstitialPresentation \u4e09\u7a97\u540c\u6b65\u64ad\u653e\u4e0e\u81ea\u52a8\u4e0a\u62a5 done\uff0c\u5e76\u9a8c\u8bc1\u5e2d 1 \u70b9\u51fb\u8df3\u8fc7\u7acb\u5373\u4e2d\u6b62\u672c\u5730\u64ad\u7247\u5e76\u663e\u793a\u201c\u6b63\u5728\u7b49\u5f85\u201d\u3001\u5e2d 2 \u64ad\u5b8c\u540e\u7edf\u4e00\u653e\u5f00\uff1b"
    "2) \u5168\u5458\u6b7b\u4ea1 DeathPresentation\uff08\u91cd\u8fd4\u6697\u5f71\uff09\u4e09\u7a97\u540c\u6b65\u6f14\u51fa\u2192\u56de\u8425 Hub_Main \u53cc\u8bbf\u5ba2\u540c\u6b65\u64ad\u653e StartDeathLoopPresentation \u6c34\u6c60\u590d\u6d3b\u4e0e\u955c\u5934\u63a8\u62c9\uff0c\u64ad\u5b8c\u81ea\u7531\u884c\u52a8\u4e14 Hub \u672c\u5730\u4e32\u95e8\u4e0d\u91cd\u590d\u89e6\u53d1\uff1b"
    "3) G_PostBoss01 \u2192 H_Intro \u8de8\u533a\u5927\u5730\u56fe BiomeMapPresentation \u4e09\u7a97\u540c\u6b65\u64ad\u653e\u4e0e\u5e72\u51c0\u8fdb\u56fe\uff1b\u5168\u7a0b viewGuard/cutscenePlay errors +0\uff0c\u6728\u5076\u6a21\u5f0f gatePersist/gatePlatform +0\uff0cimgui=0\uff0cSaved Games \u96f6\u6539\u52a8\u3002"
)
rb = out + "\\readbacks.json"
r = subprocess.run([sys.executable, pub, "--video", video, "--title", title, "--desc", desc, "--task", "cutsceneplay", "--key", "cutscene/major", "--readbacks", rb, "--commit", sha], capture_output=True, text=True)
print(f"publish[cutscene/major] rc={r.returncode}: {r.stdout.strip()} {r.stderr.strip()}")
'@
        $pubFile = Join-Path $Out 'publish_cutscene_major.py'
        [IO.File]::WriteAllText($pubFile, $pubPy, $utf8)
        & python $pubFile $Out $sha $script:videoFile 2>&1 | ForEach-Object { Note "$_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall D095 major cutscene live checks passed"
