# D099 Unified Presentation Primitive Mirror & Crossroads Spawn Alignment Live Verification on Trio.
# Demonstrates and verifies across Authority + Guest 1 + Guest 2:
#   1. Crossroads Hub_Main water pool spawn alignment: both seats spawn within <= 350 px
#      of each other beside the respawn pool (no far right/bottom-right SpawnPoint drift).
#   2. Cross-biome H_Intro (RoomEntrancePortalFields): seat 2 aligns near seat 1 at
#      HeroEndPoint (dist <= 350 px) instead of staying behind at HeroStartPoint.
#   3. Boss Room F_Boss01 (Hecate) + all D099 presentation domains:
#      - Dynamic BGM sync (snap2 room.bgm)
#      - Overhead text (PopOverheadText), In-combat text (InCombatTextArgs),
#        Emote bubbles (PlayEmoteSimple), Info toast (DisplayInfoToast)
#      - Entity advanced visual FX (AddOutline, Flash, Shake, AdjustZLocation)
#      - Fullscreen post-processing & shake (ShakeScreen, AdjustColorGrading,
#        AdjustFullscreenBloom, AdjustRadialBlurStrength/Distance) + clean restore
#      - Global SFX (PlaySound) & per-seat sidebar boon UI (TraitUIActivateTrait,
#        UpdateTraitNumber)
#   4. Strict readback assertions: overhead/combatText/emote/toast/entityFx/screenFx/
#      sound/bgm/traitUi > 0, errors = 0, gatePersist +0, gatePlatform +0, foreign = 0,
#      Saved Games (13 files) equal=true.
# Run inside the trio lock:
#   .\tools\h2t.ps1 trio run --trio 1 --owner presmirror --expect 10m --wait 600 --cmd "& .\tools\trio\live-pres-mirror.ps1 -Out <dir> -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-pres-mirror-live",
    [string]$Label = 'pres-mirror',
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

function ServerSeatDistance {
    $pos = ServerHeroPositions
    if ($pos.ContainsKey(1) -and $pos.ContainsKey(2)) {
        $dx = $pos[1].x - $pos[2].x
        $dy = $pos[1].y - $pos[2].y
        return [ordered]@{
            ok = $true
            dist = [math]::Round([math]::Sqrt($dx * $dx + $dy * $dy), 1)
            p1 = "$([math]::Round($pos[1].x,1)),$([math]::Round($pos[1].y,1))"
            p2 = "$([math]::Round($pos[2].x,1)),$([math]::Round($pos[2].y,1))"
        }
    }
    return [ordered]@{ ok = $false; dist = -1; p1 = 'missing'; p2 = 'missing' }
}

function ServerCmd([string]$Cmd) {
    $reply = Invoke-TrioControl (Get-TrioInfo) $Cmd 15000
    if (!$reply.ok) { throw "server cmd '$Cmd' failed: $($reply.header)" }
    return $reply.header
}

function GuestText([int]$Seat) { SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" }

function GuestSnapshot([int]$Seat) {
    $text = GuestText $Seat
    $lines = @($text -split "`r?`n")
    function Find([string]$Prefix) { return @($lines | Where-Object { $_ -cmatch "\A$Prefix " })[0] }
    $pm = Find 'presMirror'
    $ri = Find 'roomIntro'
    $vl = Find 'viewLocal'
    $vg = Find 'viewGuard'
    $gp = Find 'gatePersist'
    $gpl = Find 'gatePlatform'
    $hl = Find 'hubLocal'
    $os = Find 'ownSeat'
    return [ordered]@{
        seat = $Seat
        presMirror = if ($pm) { $pm.Trim() } else { '' }
        roomIntro = if ($ri) { $ri.Trim() } else { '' }
        viewLocal = if ($vl) { $vl.Trim() } else { '' }
        hubLocal = if ($hl) { $hl.Trim() } else { '' }
        ownSeat = if ($os) { $os.Trim() } else { '' }
        overhead = [int]("0" + (Field $pm 'overhead'))
        combatText = [int]("0" + (Field $pm 'combatText'))
        emote = [int]("0" + (Field $pm 'emote'))
        toast = [int]("0" + (Field $pm 'toast'))
        entityFx = [int]("0" + (Field $pm 'entityFx'))
        screenFx = [int]("0" + (Field $pm 'screenFx'))
        sound = [int]("0" + (Field $pm 'sound'))
        bgm = [int]("0" + (Field $pm 'bgm'))
        traitUi = [int]("0" + (Field $pm 'traitUi'))
        pmErrors = [int]("0" + (Field $pm 'errors'))
        track = (Field $pm 'track')
        sec = (Field $pm 'sec')
        riActive = (Field $ri 'active')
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
        if (TrioSoft @('wait', 'boss', 'stage', '>=', '1', '--unit', $Unit, '--timeout', '2')) {
            $null = TrioSoft @('wait', 'dialogue=idle', '--timeout', '10')
            $null = TrioSoft @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $Unit, '--timeout', '10')
            return $true
        }
        $talk = TrioSoft @('wait', 'talk=playing', '--timeout', '1')
        $stock = TrioSoft @('wait', 'dialogue=playing', '--timeout', '1')
        if ($talk -or $stock) {
            foreach ($seat in 1, 2) { $null = TrioSoft @('talk', "$seat", 'advance') }
        }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    return $false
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
    $srv = ServerLine 'presMirror'
    Note "[$Phase/$Tag] server: $srv"
    foreach ($seat in 1, 2) {
        $g = GuestSnapshot $seat
        Note "[$Phase/$Tag] guest$seat presMirror: $($g.presMirror)"
        $dErr = $g.errors - $Base[$seat].errors
        $dPer = $g.persist - $Base[$seat].persist
        $dPla = $g.platform - $Base[$seat].platform
        $dPmErr = $g.pmErrors - $Base[$seat].pmErrors
        Check $Phase "$Tag`: guest $seat D040 gatePersist +$dPer, gatePlatform +$dPla, foreign=$($g.foreign)" ($dPer -eq 0 -and $dPla -eq 0 -and $g.foreign -eq 0) "persist+$dPer platform+$dPla foreign=$($g.foreign)"
        Check $Phase "$Tag`: guest $seat viewGuard errors +$dErr, presMirror errors +$dPmErr" ($dErr -eq 0 -and $dPmErr -eq 0) "vg+$dErr pmErr+$dPmErr ($($g.presMirror))"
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
    # ============================================== Step 1: Crossroads Hub_Main spawn alignment
    Note "`n## Step 1: Crossroads Hub_Main water pool spawn alignment"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'map=Hub_Main', '--timeout', '30')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $bothBound = Until { (ServerSeatDistance).ok } 15
    $hubDist = ServerSeatDistance
    Check $P 'Hub_Main both seats spawned beside respawn pool (dist <= 350 px)' ($bothBound -and $hubDist.ok -and $hubDist.dist -le 350) "dist=$($hubDist.dist) p1=$($hubDist.p1) p2=$($hubDist.p2)"

    # Take D040 baseline after Hub entry (StartDeathLoop legitimately triggers gate-blocked SetRichPresence).
    $script:base = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }

    StartRecord
    Mark 'hub_pool_spawn'
    Start-Sleep -Seconds 3.0

    # ============================================== Step 2: H_Intro HeroEndPoint alignment
    Note "`n## Step 2: H_Intro RoomEntrancePortalFields HeroEndPoint alignment"
    $null = Trio @('reset', 'new', 'H_Intro', '--preset', 'P2')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $hSettled = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.riActive -ceq 'false' -and $g2.riActive -ceq 'false' -and (ServerSeatDistance).ok
    } 15
    Start-Sleep -Seconds 1.0
    $hDist = ServerSeatDistance
    Mark 'h_intro_aligned'
    Check $P 'H_Intro both seats aligned near HeroEndPoint (dist <= 350 px)' ($hSettled -and $hDist.ok -and $hDist.dist -le 350) "dist=$($hDist.dist) p1=$($hDist.p1) p2=$($hDist.p2)"
    CheckInvariants $P 'h_intro'
    Start-Sleep -Seconds 2.0

    # ============================================== Step 3: Boss Room F_Boss01 + All D099 Domains
    Note "`n## Step 3: F_Boss01 Boss BGM + Overhead / CombatText / Emote / EntityFX / ScreenFX / SFX / TraitUI / Toast"
    $null = Trio @('reset', 'new', 'F_Boss01', '--preset', 'P1')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    # Ensure both seats have a visible sidebar boon for Module 5 verification.
    $null = ServerCmd 'trait 1 add ZeusWeaponBoon Epic'
    $null = ServerCmd 'trait 2 add ZeusWeaponBoon Epic'
    $null = Until {
        $cb = ServerLine 'cutsceneBarrier'
        !$cb -or (Field $cb 'active') -ceq 'false'
    } 20
    $null = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.riActive -ceq 'false' -and $g2.riActive -ceq 'false'
    } 15
    # Advance Hecate's BossIntro dialogue so the arena is completely unobstructed,
    # Hecate becomes active, and real Boss BGM (StartBossRoomMusic) begins.
    $bossReady = Advance-BossIntro 'Hecate' 40
    Note "Hecate BossIntro cleared: ready=$bossReady"
    Start-Sleep -Seconds 1.2
    Mark 'boss_room_bgm'

    $b = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    # Verify Boss room BGM synced to both guests.
    $bgmOk = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $g1.bgm -gt 0 -and $g2.bgm -gt 0 -and $g1.track -and $g1.track -cne 'none' -and $g2.track -and $g2.track -cne 'none'
    } 10
    Check $P 'both guests sync dynamic BGM in F_Boss01' $bgmOk "g1=$((GuestSnapshot 1).track)/sec=$((GuestSnapshot 1).sec)/n=$((GuestSnapshot 1).bgm) | g2=$((GuestSnapshot 2).track)/sec=$((GuestSnapshot 2).sec)/n=$((GuestSnapshot 2).bgm)"

    # Beat 1: Overhead text (healing & gold pickup icon+text)
    Note "-> presdemo overhead"
    $null = ServerCmd 'presdemo overhead'
    Mark 'overhead'
    $ohOk = Until { (GuestSnapshot 1).overhead -gt $b[1].overhead -and (GuestSnapshot 2).overhead -gt $b[2].overhead } 8
    Check $P 'both guests render PopOverheadText (overhead > 0)' $ohOk "g1=$((GuestSnapshot 1).overhead) g2=$((GuestSnapshot 2).overhead)"
    Start-Sleep -Seconds 2.5

    # Beat 2: In-combat floating text (Combat_Dodge / Hint_ArmorBroken)
    Note "-> presdemo combat"
    $null = ServerCmd 'presdemo combat'
    Mark 'combat_text'
    $ctOk = Until { (GuestSnapshot 1).combatText -gt $b[1].combatText -and (GuestSnapshot 2).combatText -gt $b[2].combatText } 8
    Check $P 'both guests render InCombatTextArgs (combatText > 0)' $ctOk "g1=$((GuestSnapshot 1).combatText) g2=$((GuestSnapshot 2).combatText)"
    Start-Sleep -Seconds 2.5

    # Beat 3: Emote bubbles (StatusIconSmile / StatusIconOhBoy)
    Note "-> presdemo emote"
    $null = ServerCmd 'presdemo emote'
    Mark 'emote'
    $emOk = Until { (GuestSnapshot 1).emote -gt $b[1].emote -and (GuestSnapshot 2).emote -gt $b[2].emote } 8
    Check $P 'both guests render PlayEmoteSimple bubbles (emote > 0)' $emOk "g1=$((GuestSnapshot 1).emote) g2=$((GuestSnapshot 2).emote)"
    Start-Sleep -Seconds 2.8

    # Beat 4: Entity advanced FX (AddOutline/Flash/Shake/AdjustZLocation) + Sidebar TraitUI flash & number
    Note "-> presdemo entityfx + traitui"
    $null = ServerCmd 'presdemo entityfx'
    $null = ServerCmd 'presdemo traitui'
    Mark 'entityfx_traitui'
    $efxOk = Until {
        (GuestSnapshot 1).entityFx -gt $b[1].entityFx -and (GuestSnapshot 2).entityFx -gt $b[2].entityFx -and
        (GuestSnapshot 1).traitUi -gt $b[1].traitUi -and (GuestSnapshot 2).traitUi -gt $b[2].traitUi
    } 8
    Check $P 'both guests render entity_fx (outline/flash/shake/Z) and sidebar trait_ui flash' $efxOk "g1=efx:$((GuestSnapshot 1).entityFx)/tui:$((GuestSnapshot 1).traitUi) g2=efx:$((GuestSnapshot 2).entityFx)/tui:$((GuestSnapshot 2).traitUi)"
    Start-Sleep -Seconds 2.8

    # Beat 5: Fullscreen post-processing & screen shake + global SFX
    Note "-> presdemo screenfx + sound"
    $null = ServerCmd 'presdemo screenfx'
    $null = ServerCmd 'presdemo sound'
    Mark 'screenfx_sound'
    $sfxOk = Until {
        (GuestSnapshot 1).screenFx -gt $b[1].screenFx -and (GuestSnapshot 2).screenFx -gt $b[2].screenFx -and
        (GuestSnapshot 1).sound -gt $b[1].sound -and (GuestSnapshot 2).sound -gt $b[2].sound
    } 8
    Check $P 'both guests render screen_fx (shake/grading/bloom/blur) and global SFX' $sfxOk "g1=sfx:$((GuestSnapshot 1).screenFx)/snd:$((GuestSnapshot 1).sound) g2=sfx:$((GuestSnapshot 2).screenFx)/snd:$((GuestSnapshot 2).sound)"
    Start-Sleep -Seconds 3.0

    # Beat 6: DisplayInfoToast unlock banner (WaitTime=0 + Duration=1.6 + 1.5 fade = ~3.1s total)
    Note "-> presdemo toast"
    $null = ServerCmd 'presdemo toast'
    Mark 'toast'
    $toastOk = Until { (GuestSnapshot 1).toast -gt $b[1].toast -and (GuestSnapshot 2).toast -gt $b[2].toast } 8
    Check $P 'both guests render DisplayInfoToast (toast > 0)' $toastOk "g1=$((GuestSnapshot 1).toast) g2=$((GuestSnapshot 2).toast)"
    Start-Sleep -Seconds 4.2

    # Brief post-showcase movement on both guests to prove zero stuck filters/blocks.
    $p1Before = HeroPos 1; $p2Before = HeroPos 2
    $null = Trio @('input', '1', 'script', '1,0,0,0.6')
    $null = Trio @('input', '2', 'script', '-1,0,0,0.6')
    $null = Trio @('wait', 'idle', '1', '--timeout', '15')
    $null = Trio @('wait', 'idle', '2', '--timeout', '15')
    $p1After = HeroPos 1; $p2After = HeroPos 2
    $d1 = if ($p1Before -and $p1After) { [math]::Round([math]::Sqrt([math]::Pow($p1After.x - $p1Before.x, 2) + [math]::Pow($p1After.y - $p1Before.y, 2)), 1) } else { 0 }
    $d2 = if ($p2Before -and $p2After) { [math]::Round([math]::Sqrt([math]::Pow($p2After.x - $p2Before.x, 2) + [math]::Pow($p2After.y - $p2Before.y, 2)), 1) } else { 0 }
    Mark 'post_move'
    Check $P 'both guests move freely after all presentation effects (no stuck filter/block)' ($d1 -gt 20 -and $d2 -gt 20) "dist1=$d1 dist2=$d2"

    CheckInvariants $P 'final'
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
title = f"D099 \u7edf\u4e00\u8868\u73b0\u539f\u8bed\u8f6c\u53d1\u5c42\u4e0e\u5341\u5b57\u8def\u51fa\u751f\u70b9\u5bf9\u9f50\uff1a\u98d8\u5b57/\u6c14\u6ce1/Toast/\u7279\u6548/\u9707\u5c4f/BGM/\u4fa7\u8fb9\u680f\uff08{status}\uff09"
desc = (
    "H2T D099 \u7edf\u4e00\u8868\u73b0\u539f\u8bed\u8f6c\u53d1\u5c42\uff08src/hack/pres_mirror.lua + src/client/pres_mirror.lua\uff09\u4e0e\u5341\u5b57\u8def\u6c34\u6c60\u51fa\u751f\u70b9\u5bf9\u9f50\u4e09\u7a97\u53e3\u5b9e\u673a\u9a8c\u8bc1\uff08tools/trio/live-pres-mirror.ps1\uff09\u3002"
    "\u5c55\u793a\u5341\u5b57\u8def Hub_Main \u6c34\u6c60\u53cc\u4eba\u5e76\u80a9\u51fa\u751f\u3001H_Intro \u5165\u573a HeroEndPoint \u53cc\u5e2d\u5bf9\u9f50\uff0c\u4ee5\u53ca F_Boss01 \u4e09\u7a97\u540c\u6b65\u52a8\u6001 BGM\u3001"
    "\u5934\u9876\u98d8\u5b57\uff08PopOverheadText\uff09\u3001\u6218\u6597\u98d8\u5b57\uff08InCombatTextArgs\uff09\u3001\u60c5\u7eea\u6c14\u6ce1\uff08PlayEmoteSimple\uff09\u3001\u5b9e\u4f53\u63cf\u8fb9/\u95ea\u5149/\u6296\u52a8/Z\u8f74\u3001"
    "\u4fa7\u8fb9\u680f\u795d\u798f\u95ea\u70c1\u4e0e\u5c42\u6570\u66f4\u65b0\u3001\u5168\u5c4f\u6ee4\u955c/\u6cdb\u5149/\u5f84\u5411\u6a21\u7cca/\u9707\u5c4f/\u5168\u5c40\u97f3\u6548\u4e0e\u89e3\u9501 Toast\uff0c"
    "\u5168\u7a0b D040 \u96f6\u8fdd\u4f8b\u4e14\u771f\u5b9e Saved Games \u5b8c\u5168\u4e0d\u53d8\u3002"
)
r = subprocess.run([
    sys.executable, pub,
    "--video", video,
    "--title", title,
    "--desc", desc,
    "--task", "pres-mirror",
    "--key", "pres-mirror/live",
    "--readbacks", out + "\\readbacks.json",
    "--commit", sha,
], capture_output=True, text=True)
print(f"publish rc={r.returncode}: {r.stdout.strip()} {r.stderr.strip()}")
'@
        $pubFile = Join-Path $Out 'publish_presmirror.py'
        [IO.File]::WriteAllText($pubFile, $pubPy, $utf8)
        & python $pubFile $Out $sha $script:videoFile 2>&1 | ForEach-Object { Note "$_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall pres-mirror live checks passed"
