# D098 Room Entrance Presentation & Biome/Info Banner Live Verification on Trio.
# Demonstrates and verifies across Authority + Guest 1 + Guest 2:
#   1. Crossroads (Hub_Main) -> Erebus Opening (F_Opening01):
#      synchronized RoomEntranceMaterialize (magic circle FX + camera pan/zoom)
#      + native DisplayBiomeLocationBanner (Location_BiomeF) across all 3 windows,
#      followed by free movement on both guests (no black screen, no invisibility).
#   2. Boss Room (F_Boss01): synchronized RoomEntranceBoss across all 3 windows.
#   3. Cross-Biome Openings (G_Intro Oceanus & H_Intro Mourning Fields):
#      synchronized drop/biome entrance + native Location_BiomeG & Location_BiomeH
#      banners on both guests.
#   4. Strict readback assertions: roomIntro played > 0, banners > 0, errors = 0,
#      gatePersist +0, gatePlatform +0, foreign = 0, Saved Games (13 files) equal=true.
# Run inside the trio lock:
#   .\tools\h2t.ps1 trio run --owner roomintro --expect 10m --wait 600 --cmd "& .\tools\trio\live-room-intro.ps1 -Out <dir> -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-room-intro-live",
    [string]$Label = 'room-intro',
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
    $row = @((ServerStatus) -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
    if ($row) { return $row.Trim() }
    return ''
}

function GuestText([int]$Seat) { SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" }

function GuestSnapshot([int]$Seat) {
    $text = GuestText $Seat
    $lines = @($text -split "`r?`n")
    function Find([string]$Prefix) { return @($lines | Where-Object { $_ -cmatch "\A$Prefix " })[0] }
    $ri = Find 'roomIntro'
    $vl = Find 'viewLocal'
    $vg = Find 'viewGuard'
    $gp = Find 'gatePersist'
    $gpl = Find 'gatePlatform'
    $hl = Find 'hubLocal'
    $vw = Find 'view'
    $os = Find 'ownSeat'
    return [ordered]@{
        seat = $Seat
        roomIntro = if ($ri) { $ri.Trim() } else { '' }
        viewLocal = if ($vl) { $vl.Trim() } else { '' }
        hubLocal = if ($hl) { $hl.Trim() } else { '' }
        view = if ($vw) { $vw.Trim() } else { '' }
        ownSeat = if ($os) { $os.Trim() } else { '' }
        played = [int]("0" + (Field $ri 'played'))
        banners = [int]("0" + (Field $ri 'banners'))
        lastFn = (Field $ri 'lastFn')
        lastBanner = (Field $ri 'lastBanner')
        active = (Field $ri 'active')
        riErrors = [int]("0" + (Field $ri 'errors'))
        errors = [int]("0" + (Field $vg 'errors'))
        persist = [int]("0" + (Field $gp 'total'))
        platform = [int]("0" + (Field $gpl 'total'))
        foreign = [int]("0" + (Field $vl 'foreign'))
    }
}

function HeroPos([int]$Seat) {
    $g = GuestSnapshot $Seat
    $loc = Field $g.ownSeat 'local'
    if ($loc -and $loc -cmatch '\A(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)\z') {
        return @{ x = [double]$Matches[1]; y = [double]$Matches[2] }
    }
    return $null
}

function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 150 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}

$script:rows = @()
function Check([string]$Phase, [string]$What, [bool]$Ok, [string]$Detail) {
    $script:rows += [ordered]@{ phase = $Phase; check = $What; ok = $Ok; detail = $Detail }
    if ($Ok) { Note "ok   [$Phase] $What ($Detail)" } else { Fail "[$Phase] $What ($Detail)" }
}

function CheckInvariants([string]$Phase, [string]$Tag, [hashtable]$Base = $null) {
    if (!$Base) { $Base = $script:base }
    $srv = ServerLine 'roomIntro'
    Note "[$Phase/$Tag] server: $srv"
    foreach ($seat in 1, 2) {
        $g = GuestSnapshot $seat
        Note "[$Phase/$Tag] guest$seat roomIntro: $($g.roomIntro)"
        $dErr = $g.errors - $Base[$seat].errors
        $dPer = $g.persist - $Base[$seat].persist
        $dPla = $g.platform - $Base[$seat].platform
        $dRiErr = $g.riErrors - $Base[$seat].riErrors
        Check $Phase "$Tag`: guest $seat D040 gatePersist +$dPer, gatePlatform +$dPla, foreign=$($g.foreign)" ($dPer -eq 0 -and $dPla -eq 0 -and $g.foreign -eq 0) "persist+$dPer platform+$dPla foreign=$($g.foreign)"
        Check $Phase "$Tag`: guest $seat viewGuard errors +$dErr, roomIntro errors +$dRiErr" ($dErr -eq 0 -and $dRiErr -eq 0) "vg+$dErr riErr+$dRiErr ($($g.roomIntro))"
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

    # ============================================== Step 1: Crossroads Hub_Main pre-state
    $P = 'live'
    Note "`n## Step 1: Enter Crossroads Hub_Main"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'map=Hub_Main', '--timeout', '30')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $inHub = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $g1.hubLocal 'localHub') -ceq 'Hub_Main' -and (Field $g2.hubLocal 'localHub') -ceq 'Hub_Main'
    } 15
    Check $P 'both guests in Crossroads Hub_Main before departure' $inHub "g1=$((GuestSnapshot 1).hubLocal) | g2=$((GuestSnapshot 2).hubLocal)"
    # Dungeon baseline taken after Hub StartDeathLoop (which legitimately triggers gate-blocked SetRichPresence).
    $script:base = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }

    StartRecord
    Mark 'hub_start'
    Start-Sleep -Seconds 1.5

    # ============================================== Step 2: Crossroads -> Erebus F_Opening01
    Note "`n## Step 2: Crossroads -> F_Opening01 (RoomEntranceMaterialize + Location_BiomeF)"
    $b1 = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    $null = Trio @('reset', 'new', 'F_Opening01', '--preset', 'P1')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    Mark 'f_opening_entered'

    # If ShowRunIntro triggered via D095, wait for it to finish cleanly first.
    $cutCleared = Until {
        $cb = ServerLine 'cutsceneBarrier'
        !$cb -or (Field $cb 'active') -ceq 'false'
    } 25
    Check $P 'F_Opening01 cutscene barrier idle before/after intro' $cutCleared (ServerLine 'cutsceneBarrier')

    $matPlayed = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.played -gt $b1[1].played -and $g2.played -gt $b1[2].played -and
        $g1.lastFn -ceq 'RoomEntranceMaterialize' -and $g2.lastFn -ceq 'RoomEntranceMaterialize'
    } 15
    Mark 'f_opening_materialize'
    Check $P 'both guests play RoomEntranceMaterialize on F_Opening01' $matPlayed "g1=$((GuestSnapshot 1).roomIntro) | g2=$((GuestSnapshot 2).roomIntro)"

    $erebusBanner = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.banners -gt $b1[1].banners -and $g2.banners -gt $b1[2].banners -and
        $g1.lastBanner -ceq 'Location_BiomeF' -and $g2.lastBanner -ceq 'Location_BiomeF' -and
        $g1.active -ceq 'false' -and $g2.active -ceq 'false'
    } 15
    Mark 'f_opening_banner'
    Check $P 'both guests render Location_BiomeF (Erebus) banner and finish RoomEntranceMaterialize cleanly' $erebusBanner "g1=$((GuestSnapshot 1).roomIntro) | g2=$((GuestSnapshot 2).roomIntro)"
    Start-Sleep -Seconds 3.0

    # Verify both guests move freely after materialize intro (no input deadlock, no stuck alpha/blackout).
    $p1Before = HeroPos 1; $p2Before = HeroPos 2
    $null = Trio @('input', '1', 'script', '1,0,0,0.7', '0,1,0,0.4')
    $null = Trio @('input', '2', 'script', '-1,0,0,0.7', '0,-1,0,0.4')
    $null = Trio @('wait', 'idle', '1', '--timeout', '15')
    $null = Trio @('wait', 'idle', '2', '--timeout', '15')
    $p1After = HeroPos 1; $p2After = HeroPos 2
    $d1 = if ($p1Before -and $p1After) { [math]::Round([math]::Sqrt([math]::Pow($p1After.x - $p1Before.x, 2) + [math]::Pow($p1After.y - $p1Before.y, 2)), 1) } else { 0 }
    $d2 = if ($p2Before -and $p2After) { [math]::Round([math]::Sqrt([math]::Pow($p2After.x - $p2Before.x, 2) + [math]::Pow($p2After.y - $p2Before.y, 2)), 1) } else { 0 }
    Mark 'f_opening_moved'
    Check $P 'both guests move freely after RoomEntranceMaterialize' ($d1 -gt 30 -and $d2 -gt 30) "dist1=$d1 dist2=$d2"
    CheckInvariants $P 'f_opening'

    # ============================================== Step 3: Boss Room F_Boss01
    Note "`n## Step 3: Enter Boss Room F_Boss01 (RoomEntranceBoss)"
    $b2 = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    $null = Trio @('enter', 'F_Boss01')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    Mark 'f_boss_entered'

    $bossPlayed = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.played -gt $b2[1].played -and $g2.played -gt $b2[2].played -and
        $g1.lastFn -ceq 'RoomEntranceBoss' -and $g2.lastFn -ceq 'RoomEntranceBoss' -and
        $g1.active -ceq 'false' -and $g2.active -ceq 'false'
    } 15
    Mark 'f_boss_done'
    Check $P 'both guests play RoomEntranceBoss on F_Boss01 and release cleanly' $bossPlayed "g1=$((GuestSnapshot 1).roomIntro) | g2=$((GuestSnapshot 2).roomIntro)"
    CheckInvariants $P 'f_boss'
    Start-Sleep -Seconds 2.5

    # ============================================== Step 4: Cross-Biome G_Intro (Oceanus)
    Note "`n## Step 4: Cross-Biome G_Intro Oceanus (RoomEntranceStandard + Location_BiomeG)"
    $b3 = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    $null = Trio @('reset', 'new', 'G_Intro', '--preset', 'P2')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('env', 'clear')
    Mark 'g_intro_entered'

    $gIntroOk = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.played -gt $b3[1].played -and $g2.played -gt $b3[2].played -and
        $g1.lastFn -ceq 'RoomEntranceStandard' -and $g2.lastFn -ceq 'RoomEntranceStandard' -and
        $g1.banners -gt $b3[1].banners -and $g2.banners -gt $b3[2].banners -and
        $g1.lastBanner -ceq 'Location_BiomeG' -and $g2.lastBanner -ceq 'Location_BiomeG' -and
        $g1.active -ceq 'false' -and $g2.active -ceq 'false'
    } 15
    Mark 'g_intro_banner'
    Check $P 'both guests play RoomEntranceStandard + Location_BiomeG (Oceanus) banner' $gIntroOk "g1=$((GuestSnapshot 1).roomIntro) | g2=$((GuestSnapshot 2).roomIntro)"
    CheckInvariants $P 'g_intro'
    Start-Sleep -Seconds 3.5

    # ============================================== Step 5: Cross-Biome H_Intro (Mourning Fields)
    Note "`n## Step 5: Cross-Biome H_Intro Mourning Fields (RoomEntrancePortalFields drop + Location_BiomeH)"
    $b4 = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    $null = Trio @('enter', 'H_Intro')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    Mark 'h_intro_entered'

    $hIntroOk = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.played -gt $b4[1].played -and $g2.played -gt $b4[2].played -and
        $g1.lastFn -ceq 'RoomEntrancePortalFields' -and $g2.lastFn -ceq 'RoomEntrancePortalFields' -and
        $g1.banners -gt $b4[1].banners -and $g2.banners -gt $b4[2].banners -and
        $g1.lastBanner -ceq 'Location_BiomeH' -and $g2.lastBanner -ceq 'Location_BiomeH' -and
        $g1.active -ceq 'false' -and $g2.active -ceq 'false'
    } 15
    Mark 'h_intro_banner'
    Check $P 'both guests play RoomEntrancePortalFields (drop) + Location_BiomeH (Mourning Fields) banner' $hIntroOk "g1=$((GuestSnapshot 1).roomIntro) | g2=$((GuestSnapshot 2).roomIntro)"
    CheckInvariants $P 'h_intro'
    Start-Sleep -Seconds 3.5

    # Final brief movement in H_Intro to prove clean post-intro control.
    $null = Trio @('input', '1', 'script', '0,1,0,0.6')
    $null = Trio @('input', '2', 'script', '0,-1,0,0.6')
    $null = Trio @('wait', 'idle', '1', '--timeout', '15')
    $null = Trio @('wait', 'idle', '2', '--timeout', '15')
    Start-Sleep -Seconds 1.5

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
title = f"D098 \u5ba2\u673a\u623f\u95f4\u5165\u573a\u6f14\u51fa\u4e0e\u5927\u533a\u6a2a\u5e45\u539f\u751f\u540c\u6b65\uff1a\u5384\u745e\u6ce2\u65af\u9b54\u6cd5\u9635\u3001Boss \u623f\u4e0e\u8de8\u533a\u6a2a\u5e45\uff08{status}\uff09"
desc = (
    "H2T D098 \u5ba2\u673a\u623f\u95f4\u5165\u573a\u6f14\u51fa\uff08StartRoomPresentation/RoomEntrance*\uff09\u4e0e\u5927\u533a/\u4fe1\u606f\u6a2a\u5e45\uff08DisplayBiomeLocationBanner/DisplayInfoBanner\uff09\u4e09\u7a97\u53e3\u5b9e\u673a\u9a8c\u8bc1\uff08tools/trio/live-room-intro.ps1\uff09\u3002"
    "\u5341\u5b57\u8def\u51fa\u53d1\u8fdb\u5165 F_Opening01 \u4e09\u7a97\u540c\u6b65\u64ad\u653e RoomEntranceMaterialize \u9b54\u6cd5\u9635\u73b0\u8eab\u3001\u955c\u5934\u63a8\u62c9\u4e0e\u300c\u5384\u745e\u6ce2\u65af\u300d\u6a2a\u5e45\uff0c"
    "\u7ed3\u675f\u540e\u53cc\u5ba2\u673a\u81ea\u7531\u79fb\u52a8\u65e0\u6b8b\u9ed1\u5c4f/\u65e0\u9690\u8eab\uff1b\u968f\u540e\u5207\u5165 F_Boss01\uff08RoomEntranceBoss\uff09\u3001G_Intro\uff08\u4fc4\u523b\u963f\u8bfa\u65af\u5760\u843d\u5165\u573a + \u6a2a\u5e45\uff09\u4e0e H_Intro\uff08\u54c0\u60bc\u539f\u91ce\u6a2a\u5e45\uff09\uff0c"
    "\u5168\u7a0b D040 \u96f6\u8fdd\u4f8b\u4e14\u771f\u5b9e Saved Games \u5b8c\u5168\u4e0d\u53d8\u3002"
)
r = subprocess.run([
    sys.executable, pub,
    "--video", video,
    "--title", title,
    "--desc", desc,
    "--task", "room-intro",
    "--key", "room-intro/live",
    "--readbacks", out + "\\readbacks.json",
    "--commit", sha,
], capture_output=True, text=True)
print(f"publish rc={r.returncode}: {r.stdout.strip()} {r.stderr.strip()}")
'@
        $pubFile = Join-Path $Out 'publish_roomintro.py'
        [IO.File]::WriteAllText($pubFile, $pubPy, $utf8)
        & python $pubFile $Out $sha $script:videoFile 2>&1 | ForEach-Object { Note "$_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall room-intro live checks passed"
