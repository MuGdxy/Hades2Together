# D096 Guest Stock Combat HUD & Sidebar live verification on the resident trio.
# Demonstrates and verifies:
#   1. Real Crossroads (Hub_Main) -> Dungeon (F_Opening01) transition clears
#      CurrentHubRoom = nil and Hero.IsDead = false on both guests so vanilla
#      HUDLogic.lua lights up the 5 core boon slots and combat HUD.
#   2. Distinct per-seat boons across Attack / Special / Cast / Dash / Mana /
#      Keepsake (incl. TimedBuffKeepsake) / Spell (incl. SpellPotionTrait) +
#      per-seat Gold (Money) appear live on each guest's native sidebar.
#   3. Cross-room transition (F_Opening01 -> F_Combat01) preserves all sanitized
#      traits and repopulates the new room's HUDScreen cleanly with zero D040
#      violations (gatePersist +0, gatePlatform +0, foreign=0, Saved Games intact).
# Run inside the trio lock:
#   .\tools\h2t.ps1 trio run --owner guesthud --expect 10m --wait 600 --cmd "& .\tools\trio\live-guest-hud.ps1 -Out <dir> -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-guest-hud-live",
    [string]$Label = 'guesthud',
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

function GuestText([int]$Seat) { SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" }

function GuestSnapshot([int]$Seat) {
    $text = GuestText $Seat
    $lines = @($text -split "`r?`n")
    function Find([string]$Prefix) { return @($lines | Where-Object { $_ -cmatch "\A$Prefix " })[0] }
    $gh = Find 'guestHud'
    $oc = Find 'ownConfig'
    $vl = Find 'viewLocal'
    $vg = Find 'viewGuard'
    $gp = Find 'gatePersist'
    $gpl = Find 'gatePlatform'
    $hl = Find 'hubLocal'
    $wh = Find 'walletHud'
    return [ordered]@{
        seat = $Seat
        guestHud = if ($gh) { $gh.Trim() } else { '' }
        ownConfig = if ($oc) { $oc.Trim() } else { '' }
        viewLocal = if ($vl) { $vl.Trim() } else { '' }
        hubLocal = if ($hl) { $hl.Trim() } else { '' }
        walletHud = if ($wh) { $wh.Trim() } else { '' }
        errors = [int]("0" + (Field $vg 'errors'))
        persist = [int]("0" + (Field $gp 'total'))
        platform = [int]("0" + (Field $gpl 'total'))
        foreign = [int]("0" + (Field $vl 'foreign'))
    }
}

function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 200 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}

function HasAllTokens([string]$Text, [string[]]$Need) {
    foreach ($n in $Need) {
        if ($Text -cnotmatch "(?:\A|[:,])$([regex]::Escape($n))(?:,|\s|\z)") { return $false }
    }
    return $true
}

$script:rows = @()
function Check([string]$Phase, [string]$What, [bool]$Ok, [string]$Detail) {
    $script:rows += [ordered]@{ phase = $Phase; check = $What; ok = $Ok; detail = $Detail }
    if ($Ok) { Note "ok   [$Phase] $What ($Detail)" } else { Fail "[$Phase] $What ($Detail)" }
}

function CheckInvariants([string]$Phase, [string]$Tag, [hashtable]$Base = $null) {
    if (!$Base) { $Base = $script:base }
    foreach ($seat in 1, 2) {
        $g = GuestSnapshot $seat
        Note "[$Phase/$Tag] guest$seat guestHud: $($g.guestHud)"
        Note "[$Phase/$Tag] guest$seat ownConfig: $($g.ownConfig)"
        $dErr = $g.errors - $Base[$seat].errors
        $dPer = $g.persist - $Base[$seat].persist
        $dPla = $g.platform - $Base[$seat].platform
        $refErr = [int]("0" + (Field $g.guestHud 'refreshErrors'))
        Check $Phase "$Tag`: guest $seat D040 gatePersist +$dPer, gatePlatform +$dPla, foreign=$($g.foreign)" ($dPer -eq 0 -and $dPla -eq 0 -and $g.foreign -eq 0) "persist+$dPer platform+$dPla foreign=$($g.foreign)"
        Check $Phase "$Tag`: guest $seat viewGuard errors +$dErr, hudRefreshErrors=$refErr" ($dErr -eq 0 -and $refErr -eq 0) "vg+$dErr refErr=$refErr"
    }
}

$script:videoFile = $null
$script:recording = $false
function StartRecord {
    $null = Trio @('record', 'start', "$Label-live")
    $script:recording = $true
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
    $script:base = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }

    # ============================================== 1. Crossroads Hub_Main pre-state
    $P = 'live'
    Note "`n## Step 1: Enter Crossroads Hub_Main (verify localHub=Hub_Main)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'map=Hub_Main', '--timeout', '30')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $inHub = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $g1.hubLocal 'localHub') -ceq 'Hub_Main' -and (Field $g2.hubLocal 'localHub') -ceq 'Hub_Main'
    } 15
    Check $P 'both guests entered Crossroads Hub_Main with CurrentHubRoom=Hub_Main' $inHub "g1=$((GuestSnapshot 1).hubLocal) | g2=$((GuestSnapshot 2).hubLocal)"
    # Take dungeon baseline after Hub StartDeathLoop (which legitimately calls SetRichPresence twice, refused by gate).
    $script:base = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }

    # Start 3-window OBS recording right before departing Crossroads -> Dungeon.
    StartRecord
    Start-Sleep -Seconds 2

    # ============================================== 2. Crossroads -> Dungeon F_Opening01
    Note "`n## Step 2: Transition Crossroads -> Dungeon F_Opening01"
    $null = Trio @('reset', 'new', 'F_Opening01', '--preset', 'P1')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('env', 'clear')

    $clearedHub = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $g1.guestHud 'hub') -ceq 'none' -and (Field $g2.guestHud 'hub') -ceq 'none' -and
        (Field $g1.guestHud 'dead') -ceq 'false' -and (Field $g2.guestHud 'dead') -ceq 'false' -and
        (Field $g1.guestHud 'showing') -ceq 'true' -and (Field $g2.guestHud 'showing') -ceq 'true' -and
        (Field $g1.guestHud 'hudScreen') -ceq 'true' -and (Field $g2.guestHud 'hudScreen') -ceq 'true'
    } 15
    Check $P 'entering F_Opening01 from Hub clears CurrentHubRoom=none, dead=false, showing=true on both guests' $clearedHub "g1=$((GuestSnapshot 1).guestHud) | g2=$((GuestSnapshot 2).guestHud)"
    CheckInvariants $P 'opening'
    Start-Sleep -Seconds 2

    # ============================================== 3. Grant distinct multi-slot boons per seat
    Note "`n## Step 3: Grant distinct Attack/Special/Cast/Dash/Mana/Keepsake/Spell boons + Money per seat"
    # Seat 1: Apollo Attack, Zeus Special, Poseidon Dash, Zeus Mana, Moros Keepsake, Selene Lunar Ray + 180 Gold
    $null = Trio @('trait', '1', 'add', 'ApolloWeaponBoon', 'Epic')
    $null = Trio @('trait', '1', 'add', 'ZeusSpecialBoon', 'Rare')
    $null = Trio @('trait', '1', 'add', 'PoseidonSprintBoon', 'Common')
    Start-Sleep -Seconds 2
    $null = Trio @('trait', '1', 'add', 'ZeusManaBoon', 'Rare')
    $null = Trio @('trait', '1', 'add', 'BlockDeathKeepsake', 'Common')
    $null = Trio @('trait', '1', 'add', 'SpellLaserTrait')
    $null = Trio @('wallet', 'set', '1', 'Money', '180')

    # Seat 2: Poseidon Attack, Apollo Special, Aphrodite Cast, Apollo Mana, Hermes Timed Keepsake, Selene Moon Water + 320 Gold
    $null = Trio @('trait', '2', 'add', 'PoseidonWeaponBoon', 'Heroic')
    $null = Trio @('trait', '2', 'add', 'ApolloSpecialBoon', 'Epic')
    $null = Trio @('trait', '2', 'add', 'AphroditeCastBoon', 'Rare')
    Start-Sleep -Seconds 2
    $null = Trio @('trait', '2', 'add', 'ApolloManaBoon', 'Epic')
    $null = Trio @('trait', '2', 'add', 'TimedBuffKeepsake', 'Rare')
    $null = Trio @('trait', '2', 'add', 'SpellPotionTrait')
    $null = Trio @('wallet', 'set', '2', 'Money', '320')

    $s1Slotted = @('ApolloWeaponBoon', 'ZeusSpecialBoon', 'PoseidonSprintBoon', 'ZeusManaBoon')
    $s1Active  = @('BlockDeathKeepsake', 'SpellLaserTrait')
    $s2Slotted = @('PoseidonWeaponBoon', 'ApolloSpecialBoon', 'AphroditeCastBoon', 'ApolloManaBoon')
    $s2Active  = @('TimedBuffKeepsake', 'SpellPotionTrait')

    $hudSynced = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $sl1 = Field $g1.guestHud 'slotted'; $ac1 = Field $g1.guestHud 'active'
        $sl2 = Field $g2.guestHud 'slotted'; $ac2 = Field $g2.guestHud 'active'
        (HasAllTokens $sl1 $s1Slotted) -and (HasAllTokens $ac1 $s1Active) -and
        (HasAllTokens $sl2 $s2Slotted) -and (HasAllTokens $ac2 $s2Active) -and
        (Field $g1.ownConfig 'match') -ceq 'match' -and (Field $g2.ownConfig 'match') -ceq 'match'
    } 20
    Check $P 'guest 1 & 2 display distinct native slotted (incl. Mana) & active (Keepsake/Spell) HUD components' $hudSynced "g1=$((GuestSnapshot 1).guestHud) | g2=$((GuestSnapshot 2).guestHud)"
    CheckInvariants $P 'boons-granted'

    # Brief live movement/attack so both guest HUDs stay active on screen in the video.
    $null = Trio @('input', '1', 'script', '1,0,0,0.6', '0,0,Attack1,0.3', '-1,0,0,0.6', '0,0,Attack2,0.3')
    $null = Trio @('input', '2', 'script', '-1,0,0,0.6', '0,0,Attack1,0.3', '1,0,0,0.6', '0,0,Attack2,0.3')
    $null = Trio @('wait', 'idle', '1', '--timeout', '15')
    $null = Trio @('wait', 'idle', '2', '--timeout', '15')
    Start-Sleep -Seconds 2

    # ============================================== 4. Room transition F_Opening01 -> F_Combat01
    Note "`n## Step 4: Room transition F_Opening01 -> F_Combat01 (verify sidebar persists across LoadMap)"
    $null = Trio @('enter', 'F_Combat01')
    $null = Trio @('wait', 'barrier=running', '--timeout', '45')
    $null = Trio @('env', 'clear')

    $persisted = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        $sl1 = Field $g1.guestHud 'slotted'; $ac1 = Field $g1.guestHud 'active'
        $sl2 = Field $g2.guestHud 'slotted'; $ac2 = Field $g2.guestHud 'active'
        (Field $g1.guestHud 'hub') -ceq 'none' -and (Field $g2.guestHud 'hub') -ceq 'none' -and
        (Field $g1.guestHud 'showing') -ceq 'true' -and (Field $g2.guestHud 'showing') -ceq 'true' -and
        (HasAllTokens $sl1 $s1Slotted) -and (HasAllTokens $ac1 $s1Active) -and
        (HasAllTokens $sl2 $s2Slotted) -and (HasAllTokens $ac2 $s2Active)
    } 20
    Check $P 'both guests preserve all slotted & active HUD icons across room transition F_Opening01 -> F_Combat01' $persisted "g1=$((GuestSnapshot 1).guestHud) | g2=$((GuestSnapshot 2).guestHud)"
    CheckInvariants $P 'next-room'

    # Short showcase hold in F_Combat01 before stopping recording.
    $null = Trio @('input', '1', 'script', '0,1,0,0.5', '0,0,Attack1,0.3')
    $null = Trio @('input', '2', 'script', '0,-1,0,0.5', '0,0,Attack1,0.3')
    $null = Trio @('wait', 'idle', '1', '--timeout', '15')
    $null = Trio @('wait', 'idle', '2', '--timeout', '15')
    Start-Sleep -Seconds 3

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
    $json = $script:rows | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText("$Out\readbacks.json", $(if ($json) { $json } else { '[]' }), $utf8)
    $vidMeta = if ($script:videoFile) { ConvertTo-Json @(@{ phase = 'live'; file = $script:videoFile }) -Depth 3 } else { '[]' }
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
title = f"D096 \u5ba2\u673a\u539f\u7248\u4fa7\u8fb9\u680f\u4e0e\u6218\u6597 HUD\uff1a\u5341\u5b57\u8def\u8fdb\u5c40\u3001\u53cc\u5e2d\u5dee\u5f02\u795d\u798f/\u56de\u9b54/\u4fe1\u7269/\u964d\u6708\u4e0e\u8de8\u623f\u4fdd\u7559\uff08{status}\uff09"
desc = (
    "H2T D096 \u5ba2\u673a\u4fa7\u8fb9\u680f\u4e0e\u5168\u91cf\u6218\u6597 HUD \u56de\u5f52\u539f\u7248\u72b6\u6001\u9a71\u52a8\u4e09\u7a97\u53e3\u5b9e\u673a\u9a8c\u8bc1\uff08tools/trio/live-guest-hud.ps1\uff09\u3002"
    "\u53cc\u5ba2\u673a\u7ecf\u5386\u771f\u5b9e\u5341\u5b57\u8def Hub_Main -> F_Opening01 \u6e05 CurrentHubRoom/IsDead\uff0c"
    "\u5e2d 1 \u4e0e\u5e2d 2 \u5206\u522b\u83b7\u5f97\u4e0d\u540c\u7684\u653b/\u7279/\u9635/\u51b2/\u56de\u9b54/\u4fe1\u7269/\u964d\u6708\u4e0e\u91d1\u5e01\uff0c"
    "\u5e76\u5207\u623f\u8fdb\u5165 F_Combat01 \u9a8c\u8bc1\u539f\u7248 HUDScreen \u4fa7\u8fb9\u680f\u8de8\u623f\u6301\u4e45\u4e0e D040 \u96f6\u8fdd\u4f8b\u3002"
)
r = subprocess.run([
    sys.executable, pub,
    "--video", video,
    "--title", title,
    "--desc", desc,
    "--task", "guest-hud",
    "--key", "guest-hud/live",
    "--readbacks", out + "\\readbacks.json",
    "--commit", sha,
], capture_output=True, text=True)
print(f"publish rc={r.returncode}: {r.stdout.strip()} {r.stderr.strip()}")
'@
        $pubFile = Join-Path $Out 'publish_guesthud.py'
        [IO.File]::WriteAllText($pubFile, $pubPy, $utf8)
        & python $pubFile $Out $sha $script:videoFile 2>&1 | ForEach-Object { Note "$_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall guest-hud live checks passed"
