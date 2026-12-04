# D123 / D125 Live Demo & Verification on Trio (Headless Authority + 2 Real Guest Windows):
# Demonstrates and verifies end-to-end (strictly A-class human-legible actions on camera):
#   Scene 1 (F_Opening01 — ON CAMERA):
#     Pre-record staging (B-class, before OBS start): reset new F_Opening01 -> god -> seatnav spawnoverlap (0px).
#     On-camera showcase (A-class only):
#       1) Original spawn point overlap (0 px) [v2_01_spawn_overlap.jpg]
#       2) SeatNavResolveOverlap (unified seatInputBlock=seatNav + H2TSeatNav temporary phasing
#          + A* real physical velocity on BOTH authority & guests via engine Move/Stop, zero slide)
#          + conflicting joystick pulse neutralized (neutralInputs increases) [v2_02_mid_scatter_locked.jpg]
#       3) Arrival + smooth facing restore to original room-facing angle BEFORE unlock -> Proper Scatter
#          [v2_03_proper_scatter_unlocked.jpg]
#       4) Unlocked free movement along the wide-open SE walkway of F_Opening01 (zero wall grinding!)
#          [v2_04_free_move_clean.jpg]
#   Scene 2 (F_Combat01 — OFF CAMERA telemetry verification after OBS stop):
#     Pillars + exit door -> stage-gather -> GatherAtDoor (locked A* walk + face door + neutralInputs + inputControl).
#   Hard Guard: SHA-256 snapshot of real Saved Games\Hades II before & after (DiffCount == 0).
#
# Run inside the trio lock:
#   $env:H2T_TRIO_HEADLESS = '1'; $env:H2T_RECORD_LAYOUT = 'guests-stack'
#   .\tools\h2t.ps1 trio run --trio 1 --owner scatter-demo-v2 --expect 6m --wait 300 --cmd "& .\tools\trio\live-seatnav-scatter.ps1 -Label d123-scatter-lock-demo-v2 -Prefix v2_"
param(
    [string]$Out = "$env:USERPROFILE\Hades2Together\d123-scatter-demo",
    [string]$Label = 'd123-scatter-lock-demo-v2',
    [string]$Prefix = 'v2_',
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
        } catch [IO.IOException] { Start-Sleep -Milliseconds 40 }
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
        Start-Sleep -Milliseconds 40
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

function NeutralInputsCount {
    $line = ServerLine 'seatInputBlock'
    if ($line -cmatch 'neutralInputs=(\d+)') { return [int]$Matches[1] }
    return 0
}

function GuestObserve([int]$Seat) {
    $p = "$trioRoot\guest$Seat\profile\Hades2Together\player-observe.json"
    if (!(Test-Path -LiteralPath $p)) { return $null }
    try { return (SharedRead $p | ConvertFrom-Json) } catch { return $null }
}

function GuestRiActive([int]$Seat) {
    $txt = SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt"
    $row = @($txt -split "`r?`n" | Where-Object { $_ -cmatch '\AroomIntro ' })[0]
    if (!$row) { return 'false' }
    return (Field $row 'active')
}

function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 100 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}

$script:recording = $false
$script:rawVideo = $null
$script:recStart = $null
$script:marks = [ordered]@{}

function Mark([string]$Name) {
    if ($script:recStart) {
        $t = [math]::Round(((Get-Date) - $script:recStart).TotalSeconds, 2)
        $script:marks[$Name] = $t
        Write-Host "[MARK] $Name @ ${t}s"
    }
}

$sgBefore = Get-SavedGamesHashes
Write-Host "[SavedGames] pre-snapshot files=$($sgBefore.Count)"

$telemetry = [ordered]@{
    scene1 = [ordered]@{}
    scene2 = [ordered]@{}
    guestInputControlSamples = @()
    sawSeatNavLock = $false
    sawSeatNavLineLock = $false
    neutralInputsBefore = 0
    neutralInputsAfter = 0
    finalSeatNavLine = ''
}

try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'off')

    # =========================================================================
    # Scene 1: F_Opening01 — Exact Original Spawn Overlap -> Locked A* Scatter -> Proper Scatter -> Free Move
    # =========================================================================
    Write-Host "`n=== Scene 1: F_Opening01 (Spawn Overlap -> Locked A* Scatter -> Proper Scatter) ==="
    $null = Trio @('reset', 'new', 'F_Opening01', '--preset', 'P1')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $null = Until {
        (GuestRiActive 1) -ceq 'false' -and (GuestRiActive 2) -ceq 'false' -and (ServerHeroPositions).Count -ge 2
    } 15
    Start-Sleep -Milliseconds 800

    # Place both seats at exact original spawn point (0px overlap)
    $ov1 = ServerCmd 'seatnav spawnoverlap'
    Write-Host "  spawnoverlap: $ov1"
    Start-Sleep -Milliseconds 500
    $p1Before = ServerHeroPositions
    $d1Before = PairDist $p1Before
    $telemetry.scene1.beforePos = $p1Before
    $telemetry.scene1.beforePairDist = $d1Before
    $telemetry.neutralInputsBefore = NeutralInputsCount
    Write-Host "  before scatter: seat1=($($p1Before['1'].x),$($p1Before['1'].y)) seat2=($($p1Before['2'].x),$($p1Before['2'].y)) pairDist=${d1Before}px"

    # Start OBS recording (guests-stack 960x1080) — ONLY A-class human-legible actions on camera!
    $null = Trio @('record', 'start', $Label, '--layout', $Layout)
    $script:recording = $true
    $script:recStart = Get-Date
    Start-Sleep -Milliseconds 850
    Mark '01_spawn_overlap'
    Start-Sleep -Milliseconds 750

    # Trigger SeatNavResolveOverlap (minSep=280 so locked A* run + real physical MelinoeRun
    # strides on BOTH local heroes & remote puppets + facing restore are unmistakably visible!)
    $resOv = ServerCmd 'seatnav overlap 280 4.5'
    Write-Host "  seatnav overlap: $resOv"
    # Immediately fire a conflicting joystick pulse while locked to prove seatInputBlock blocks player input!
    $null = Trio @('input', '1', 'script', '0,1,0,0.45')
    $null = Trio @('input', '2', 'script', '0,-1,0,0.45')

    $markedMid1 = $false
    $s1LockSamples = @()
    $tEnd1 = (Get-Date).AddSeconds(4.0)
    $tStart1 = Get-Date
    while ((Get-Date) -lt $tEnd1) {
        $elapsed = ((Get-Date) - $tStart1).TotalSeconds
        if (-not $markedMid1 -and $elapsed -ge 0.50) {
            Mark '02_mid_scatter_locked'
            $markedMid1 = $true
        }
        $blk = ServerLine 'seatInputBlock'
        $nav = ServerLine 'seatNav'
        if ($blk -match 'seatNav') {
            $telemetry.sawSeatNavLock = $true
            $s1LockSamples += "$blk | $nav"
        }
        if ($nav -match 'locks=[^n]') {
            $telemetry.sawSeatNavLineLock = $true
        }
        $obs1 = GuestObserve 1
        if ($obs1 -and $obs1.inputControl -and $obs1.inputControl.locked -eq $true) {
            $telemetry.guestInputControlSamples += [ordered]@{
                scene = 1
                seat = 1
                locked = $obs1.inputControl.locked
                reasons = @($obs1.inputControl.reasons)
                situation = $obs1.inputControl.situation
            }
        }
        if ($elapsed -ge 0.75 -and $blk -match 'seatInputBlock none' -and $nav -match 'locks=none\(0\)') { break }
        Start-Sleep -Milliseconds 50
    }

    Start-Sleep -Milliseconds 850
    Mark '03_proper_scatter_unlocked'
    $p1After = ServerHeroPositions
    $d1After = PairDist $p1After
    $telemetry.scene1.afterPos = $p1After
    $telemetry.scene1.afterPairDist = $d1After
    $telemetry.scene1.lockSamples = $s1LockSamples
    $telemetry.scene1.statusAfter = (ServerLine 'seatInputBlock') + ' | ' + (ServerLine 'seatNav')
    $telemetry.scene1.guest1OwnSeat = @((SharedRead "$trioRoot\guest1\profile\Hades2Together\view-status.txt") -split "`r?`n" | Where-Object { $_ -cmatch '\AownSeat ' })[0]
    $telemetry.scene1.guest2OwnSeat = @((SharedRead "$trioRoot\guest2\profile\Hades2Together\view-status.txt") -split "`r?`n" | Where-Object { $_ -cmatch '\AownSeat ' })[0]
    Write-Host "  after scatter: seat1=($($p1After['1'].x),$($p1After['1'].y)) seat2=($($p1After['2'].x),$($p1After['2'].y)) pairDist=${d1After}px"
    Write-Host "  statusAfter: $($telemetry.scene1.statusAfter)"
    Write-Host "  guest1 ownSeat: $($telemetry.scene1.guest1OwnSeat)"
    Write-Host "  guest2 ownSeat: $($telemetry.scene1.guest2OwnSeat)"
    Start-Sleep -Milliseconds 700

    # Demonstrate restored free movement along the wide-open SE walkway of F_Opening01
    # (zero archway/wall contact; both seats run smoothly in parallel across open floor).
    Write-Host "  -> free movement check (scene 1, open SE path)"
    $null = Trio @('input', '1', 'script', '0.78,0.62,0,0.65', '0.92,0.38,0,0.55')
    $null = Trio @('input', '2', 'script', '0.68,0.73,0,0.65', '0.88,0.47,0,0.55')
    Start-Sleep -Milliseconds 1150
    Mark '04_free_move_clean'
    Start-Sleep -Milliseconds 550
    $p1Free = ServerHeroPositions
    $telemetry.scene1.afterFreeMovePos = $p1Free
    Write-Host "  after free move: seat1=($($p1Free['1'].x),$($p1Free['1'].y)) seat2=($($p1Free['2'].x),$($p1Free['2'].y))"
    Start-Sleep -Milliseconds 450

    # Stop OBS BEFORE Scene 2 B-class staging (reset / kill-all / stage-gather) so zero
    # staging commands or loading screens appear in the human-facing showcase video!
    $script:recording = $false
    $stopRes = Trio @('record', 'stop')
    $script:rawVideo = $stopRes.file
    Write-Host "[OBS] raw recording stopped (end of A-class showcase): $($script:rawVideo)"

    # =========================================================================
    # Scene 2 (Off-Camera Telemetry Verification): F_Combat01 Pillars + Exit Door Gather
    # =========================================================================
    Write-Host "`n=== Scene 2 (Off-Camera Telemetry): F_Combat01 (Pillars + Exit Door A* Gather & Scatter) ==="
    $null = Trio @('reset', 'new', 'F_Combat01', '--preset', 'P1')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $null = Until {
        (GuestRiActive 1) -ceq 'false' -and (GuestRiActive 2) -ceq 'false' -and (ServerHeroPositions).Count -ge 2
    } 15
    $null = Trio @('env', 'kill-all')
    Start-Sleep -Milliseconds 1500

    # Use explicit B-class staging command `seatnav stage-gather 420` before A-class `seatnav gather 5.5`
    $st2 = ServerCmd 'seatnav stage-gather 420'
    Write-Host "  scene 2 stage-gather: $st2"
    Start-Sleep -Milliseconds 800
    $p2Before = ServerHeroPositions
    $d2Before = PairDist $p2Before
    $telemetry.scene2.beforePos = $p2Before
    $telemetry.scene2.beforePairDist = $d2Before

    # Trigger pure A-class GatherAtDoor (locked A* scatter + face door!)
    $resGather = ServerCmd 'seatnav gather 5.5'
    Write-Host "  seatnav gather: $resGather"
    # Immediately send opposing stick inputs during the ~1.5-2.5s locked A* walk!
    $null = Trio @('input', '1', 'script', '0,1,0,0.85')
    $null = Trio @('input', '2', 'script', '0,-1,0,0.85')

    $markedMid2 = $false
    $s2LockSamples = @()
    $tEnd2 = (Get-Date).AddSeconds(4.5)
    $tStart2 = Get-Date
    while ((Get-Date) -lt $tEnd2) {
        $elapsed = ((Get-Date) - $tStart2).TotalSeconds
        if (-not $markedMid2 -and $elapsed -ge 0.45) {
            Mark '06_scene2_gather_locked'
            $markedMid2 = $true
        }
        $blk = ServerLine 'seatInputBlock'
        $nav = ServerLine 'seatNav'
        if ($blk -match 'seatNav') {
            $telemetry.sawSeatNavLock = $true
            $s2LockSamples += "$blk | $nav"
        }
        if ($nav -match 'locks=[^n]') {
            $telemetry.sawSeatNavLineLock = $true
        }
        $obs1 = GuestObserve 1
        if ($obs1 -and $obs1.inputControl -and $obs1.inputControl.locked -eq $true) {
            $telemetry.guestInputControlSamples += [ordered]@{
                scene = 2
                seat = 1
                locked = $obs1.inputControl.locked
                reasons = @($obs1.inputControl.reasons)
                situation = $obs1.inputControl.situation
            }
        }
        if ($elapsed -ge 1.5 -and $blk -match 'seatInputBlock none') { break }
        Start-Sleep -Milliseconds 80
    }

    Start-Sleep -Milliseconds 900
    Mark '07_scene2_proper_scatter'
    $p2After = ServerHeroPositions
    $d2After = PairDist $p2After
    $telemetry.scene2.afterPos = $p2After
    $telemetry.scene2.afterPairDist = $d2After
    $telemetry.scene2.lockSamples = $s2LockSamples
    $telemetry.scene2.statusAfter = (ServerLine 'seatInputBlock') + ' | ' + (ServerLine 'seatNav')
    Write-Host "  scene 2 after gather: seat1=($($p2After['1'].x),$($p2After['1'].y)) seat2=($($p2After['2'].x),$($p2After['2'].y)) pairDist=${d2After}px"

    # Short free movement in scene 2
    $null = Trio @('input', '1', 'script', '-1,0,0,0.6')
    $null = Trio @('input', '2', 'script', '1,0,0,0.6')
    Start-Sleep -Milliseconds 1200

    $telemetry.neutralInputsAfter = NeutralInputsCount
    $telemetry.neutralInputsDelta = $telemetry.neutralInputsAfter - $telemetry.neutralInputsBefore
    $telemetry.finalSeatNavLine = ServerLine 'seatNav'
    $telemetry.finalBlockLine = ServerLine 'seatInputBlock'
} finally {
    if ($script:recording) {
        $script:recording = $false
        $stopRes = Trio @('record', 'stop')
        $script:rawVideo = $stopRes.file
        Write-Host "[OBS] raw recording stopped: $($script:rawVideo)"
    }
}

# Compress MP4 & extract 3 keyframes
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

$inv = [Globalization.CultureInfo]::InvariantCulture
$kfSpec = @(
    @{ file = "${Prefix}01_spawn_overlap.jpg"; mark = '01_spawn_overlap'; fallback = 0.85 },
    @{ file = "${Prefix}02_mid_scatter_locked.jpg"; mark = '02_mid_scatter_locked'; fallback = 1.95 },
    @{ file = "${Prefix}03_proper_scatter_unlocked.jpg"; mark = '03_proper_scatter_unlocked'; fallback = 3.50 },
    @{ file = "${Prefix}04_free_move_clean.jpg"; mark = '04_free_move_clean'; fallback = 5.10 }
)
$keyframes = [ordered]@{}
foreach ($kf in $kfSpec) {
    $ts = if ($script:marks.Contains($kf.mark)) { [double]$script:marks[$kf.mark] } else { [double]$kf.fallback }
    $ts = [math]::Min([math]::Max(0.2, $ts), [math]::Max(0.2, $durationSec - 0.3))
    $kfPath = Join-Path $Out $kf.file
    $tsStr = $ts.ToString('F2', $inv)
    & $ffmpeg -v error -y -ss $tsStr -i $finalMp4 -frames:v 1 -q:v 2 $kfPath
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $kfPath)) {
        throw "ffmpeg keyframe extraction failed for $($kf.file)"
    }
    $keyframes[$kf.file] = [ordered]@{ path = $kfPath; ts = $ts; bytes = (Get-Item -LiteralPath $kfPath).Length }
}

$sgAfter = Get-SavedGamesHashes
$sgVerify = Compare-SavedGamesHashes $sgBefore $sgAfter
Write-Host "[SavedGames] post-verify files=$($sgVerify.fileCount) diffCount=$($sgVerify.diffCount) equal=$($sgVerify.equal)"

$report = [ordered]@{
    video = [ordered]@{
        path = $finalMp4
        rawPath = $script:rawVideo
        width = [int]$vStream.width
        height = [int]$vStream.height
        codec = $vStream.codec_name
        pixFmt = $vStream.pix_fmt
        durationSec = $durationSec
        sizeBytes = $sizeBytes
        sizeMB = [math]::Round($sizeBytes / 1MB, 2)
    }
    marks = $script:marks
    keyframes = $keyframes
    telemetry = $telemetry
    savedGames = $sgVerify
}
$reportPath = Join-Path $Out "${Label}-report.json"
$report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $reportPath -Encoding UTF8
Write-Host "`n[DONE] Report written to $reportPath"
$report | ConvertTo-Json -Depth 6
if (-not $sgVerify.equal) { throw "Saved Games modified! DiffCount=$($sgVerify.diffCount)" }
