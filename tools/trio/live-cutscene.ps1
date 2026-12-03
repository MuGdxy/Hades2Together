# D093 locking cutscene / presentation global synchronization barrier live verification
# on the resident trio (cutscenebarrier):
#   Scenario 1 (bossintro): enter F_Boss01 -> BossIntro triggers CutsceneBarrier
#     automatically -> enemies frozen + all seat inputs locked -> verify combat input
#     neutralized -> Seat 1 clicks Skip (UI button callback -> Client:cutscene, NOT
#     swallowed by SeatInputBlock) -> barrier stays locked, Guest 1 shows localized
#     "正在等待 <席2> 结束过场动画（1/2）" -> Seat 2 reports done -> immediate all_done
#     release, UI cleared, combat & movement resume.
#   Scenario 2 (offline): enter F_Combat01 -> cutscene start StoryCutscene -> Seat 1
#     skips while Seat 2 watches -> Seat 2 disconnects (D080) -> barrier releases
#     immediately without blocking Seat 1 -> Seat 2 rejoins.
# Checks three-process readbacks, puppets > 0, viewGuard errors +0, D040 gatePersist/
# gatePlatform +0, ImGui closed (imgui=0), and real Saved Games unchanged.
# Run inside the pool lock:
#   .\tools\h2t.ps1 trio run --owner cutscenebarrier --expect 15m --wait 3600 --cmd "& .\tools\trio\live-cutscene.ps1 -Out <dir> -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-cutscene-live",
    [string]$Label = 'cutscene',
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
function GuestLines([int]$Seat, [string]$Head) {
    return @((GuestText $Seat) -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " } | ForEach-Object { $_.Trim() })
}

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
    $cutStatus = @($lines | Where-Object { $_ -cmatch '\AcutsceneText key=status ' })[0]
    $hud = Find 'seatHud'
    return [ordered]@{
        seat = $Seat
        puppets = [int]("0" + (Field $p 'count'))
        errors = [int]("0" + (Field $v 'errors'))
        persist = SumGateLine $gp
        platform = SumGateLine $gpl
        guestUi = if ($gu) { $gu.Trim() } else { '' }
        cutscene = if ($cut) { $cut.Trim() } else { '' }
        cutStatus = if ($cutStatus) { $cutStatus.Trim() } else { '' }
        seatHud = if ($hud) { $hud.Trim() } else { '' }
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
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 200 } while ((Get-Date) -lt $deadline)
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

function CheckInvariants([string]$Phase, [string]$Tag, [int[]]$Seats = @(1, 2)) {
    $cb = ServerLine 'cutsceneBarrier'
    Note "[$Phase/$Tag] server: $cb"
    foreach ($seat in $Seats) {
        $g = GuestSnapshot $seat
        Note "[$Phase/$Tag] guest$seat`: $($g.cutscene)"
        $dErr = $g.errors - $script:base[$seat].errors
        $dPer = $g.persist - $script:base[$seat].persist
        $dPla = $g.platform - $script:base[$seat].platform
        $imgui = Field $g.guestUi 'imgui'
        Check $Phase "$Tag`: guest $seat puppets > 0 ($($g.puppets))" ($g.puppets -gt 0) "$($g.cutscene)"
        Check $Phase "$Tag`: guest $seat viewGuard errors +$dErr" ($dErr -eq 0) "base=$($script:base[$seat].errors) now=$($g.errors)"
        Check $Phase "$Tag`: guest $seat D040 gatePersist +$dPer, gatePlatform +$dPla" ($dPer -eq 0 -and $dPla -eq 0) "persist+$dPer platform+$dPla"
        Check $Phase "$Tag`: guest $seat ImGui closed (imgui=$imgui)" ($imgui -ceq '0') "$($g.guestUi)"
    }
}

$script:videoFile = $null
$script:recording = $false
function StartRecord {
    try { $null = Trio @('record', 'start', "$Label-live"); $script:recording = $true }
    catch { Check 'record' 'recording started (D042)' $false "$_" }
}
function StopRecord {
    if (!$script:recording) { return }
    $script:recording = $false
    try { $r = Trio @('record', 'stop'); $script:videoFile = $r.file } catch { Note "record stop: $_" }
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = TrioSoft @('lang')
    $script:base = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    Note "start server: $(ServerLine 'cutsceneBarrier')"
    Note "start guest1: $($script:base[1].cutscene)"
    Note "start guest2: $($script:base[2].cutscene)"

    # ========================================================== Scenario 1: BossIntro barrier + skip + waiting + done
    $P = 'bossintro'
    Note "`n## Scenario 1: F_Boss01 BossIntro global cutscene barrier, skip/waiting prompt, combat lock, and done release"
    $null = Trio @('godkeep', 'on')
    $null = Trio @('reset', 'new', 'F_PreBoss01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
    $null = Trio @('wait', 'guests=F_PreBoss01', '--timeout', '60')
    $null = Trio @('god', 'all', 'lock')
    StartRecord
    $null = Trio @('enter', 'F_Boss01')
    $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '60')

    # Advance any BossIntro dialogue lines until CutsceneBarrier engages automatically.
    $barrierEngaged = $false
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        $cb = ServerLine 'cutsceneBarrier'
        if ((Field $cb 'active') -ceq 'true') { $barrierEngaged = $true; break }
        $talk = ServerLine 'talk'
        if ($talk -and $talk -cmatch 'phase=playing') {
            foreach ($seat in 1, 2) { $null = TrioSoft @('talk', "$seat", 'advance') }
        }
        Start-Sleep -Milliseconds 300
    }
    $cbStart = ServerLine 'cutsceneBarrier'
    $blkStart = ServerLine 'seatInputBlock'
    Check $P 'BossIntro automatically engaged CutsceneBarrier (active=true kind=BossIntro watching=1,2 locked=true)' ($barrierEngaged -and (Field $cbStart 'kind') -ceq 'BossIntro' -and (Field $cbStart 'watching') -ceq '1,2' -and (Field $cbStart 'locked') -ceq 'true') "$cbStart | $blkStart"
    Check $P 'Both seats input-blocked with reason cutsceneBarrier' ($blkStart -cmatch '1:[^,\s]*cutsceneBarrier' -and $blkStart -cmatch '2:[^,\s]*cutsceneBarrier') $blkStart

    $bothWatching = Until {
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $g1.cutscene 'own') -ceq 'watching' -and (Field $g1.cutscene 'skipBtn') -ceq 'true' -and
        (Field $g2.cutscene 'own') -ceq 'watching' -and (Field $g2.cutscene 'skipBtn') -ceq 'true'
    } 10
    Check $P 'Both guests show cutscene prompt with Skip button (own=watching skipBtn=true)' $bothWatching "g1=$((GuestSnapshot 1).cutscene) | g2=$((GuestSnapshot 2).cutscene)"
    CheckInvariants $P 'watching'
    Start-Sleep -Milliseconds 1500

    # Verify combat/movement input is neutralized while barrier holds.
    $posBefore = HeroPos 1
    $neutralBefore = [int]("0" + (Field (ServerLine 'seatInputBlock') 'neutralInputs'))
    $null = Trio @('input', '1', '1', '0', '0.5', 'Attack1')
    Start-Sleep -Milliseconds 800
    $posAfter = HeroPos 1
    $neutralAfter = [int]("0" + (Field (ServerLine 'seatInputBlock') 'neutralInputs'))
    $movedDist = if ($posBefore -and $posAfter) { [math]::Sqrt([math]::Pow($posAfter.x - $posBefore.x, 2) + [math]::Pow($posAfter.y - $posBefore.y, 2)) } else { 999 }
    $posDetail = if ($posBefore -and $posAfter) { "($([math]::Round($posBefore.x,1)),$([math]::Round($posBefore.y,1)))->($([math]::Round($posAfter.x,1)),$([math]::Round($posAfter.y,1)))" } else { 'pos=null' }
    Check $P 'Combat/movement input neutralized during cutscene barrier (neutralInputs increased, hero stationary)' ($neutralAfter -gt $neutralBefore -and $movedDist -lt 5) "neutral $neutralBefore->$neutralAfter $posDetail dist=$([math]::Round($movedDist,2))"

    # Seat 1 clicks Skip button (same Client:cutscene path as button & CLI, must NOT be swallowed by SeatInputBlock).
    $skipRes = Trio @('guestui', '1', 'click', 'cutscene', 'skip')
    Note "seat 1 skip: $($skipRes | ConvertTo-Json -Compress)"
    $halfState = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1
        (Field $cb 'active') -ceq 'true' -and (Field $cb 'watching') -ceq '2' -and (Field $cb 'skipped') -ceq '1' -and
        (Field $g1.cutscene 'own') -ceq 'skipped' -and (Field $g1.cutscene 'phase') -ceq 'waiting' -and (Field $g1.cutscene 'skipBtn') -ceq 'false'
    } 10
    $cbHalf = ServerLine 'cutsceneBarrier'
    $g1Half = GuestSnapshot 1
    $g2Half = GuestSnapshot 2
    Check $P 'Seat 1 skipped: barrier stays locked (active=true watching=2 skipped=1) and Guest 1 switches to waiting prompt' $halfState "srv=$cbHalf | g1=$($g1Half.cutscene) | g2=$($g2Half.cutscene)"
    Check $P 'Guest 1 waiting text explicitly names teammate and progress (正在等待 ... 1/2)' ($g1Half.cutStatus -cmatch '正在等待' -and $g1Half.cutStatus -cmatch '1/2') $g1Half.cutStatus
    CheckInvariants $P 'half-skipped'
    Start-Sleep -Milliseconds 2000

    # Seat 2 reports done -> barrier immediately releases (all_done), UI clears, boss combat resumes!
    $doneRes = Trio @('cutscene', 'done', '2')
    Note "seat 2 done: $($doneRes | ConvertTo-Json -Compress)"
    $released = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1; $g2 = GuestSnapshot 2
        (Field $cb 'active') -ceq 'false' -and (Field $cb 'reason') -ceq 'all_done' -and (Field $cb 'locked') -ceq 'false' -and
        (Field $g1.cutscene 'shown') -ceq 'false' -and (Field $g1.cutscene 'alive') -ceq '0' -and
        (Field $g2.cutscene 'shown') -ceq 'false' -and (Field $g2.cutscene 'alive') -ceq '0'
    } 10
    Check $P 'Seat 2 done: barrier immediately released (reason=all_done locked=false) and both guests cleared UI (alive=0)' $released "srv=$(ServerLine 'cutsceneBarrier') | g1=$((GuestSnapshot 1).cutscene) | g2=$((GuestSnapshot 2).cutscene)"
    $blkAfter = ServerLine 'seatInputBlock'
    Check $P 'SeatInputBlock cutsceneBarrier cleared after release' ($blkAfter -cnotmatch 'cutsceneBarrier') $blkAfter
    # Verify normal movement resumes for Seat 1 after release.
    $posFree0 = HeroPos 1
    $null = Trio @('input', '1', '1', '0', '0.6')
    Start-Sleep -Milliseconds 900
    $posFree1 = HeroPos 1
    $freeDist = if ($posFree0 -and $posFree1) { [math]::Sqrt([math]::Pow($posFree1.x - $posFree0.x, 2) + [math]::Pow($posFree1.y - $posFree0.y, 2)) } else { 0 }
    $freeDetail = if ($posFree0 -and $posFree1) { "($([math]::Round($posFree0.x,1)),$([math]::Round($posFree0.y,1)))->($([math]::Round($posFree1.x,1)),$([math]::Round($posFree1.y,1)))" } else { 'pos=null' }
    Check $P 'Seat 1 regains normal movement after cutscene barrier release' ($freeDist -gt 20) "$freeDetail dist=$([math]::Round($freeDist,1))"
    CheckInvariants $P 'released'

    # ========================================================== Scenario 2: D080 offline exemption
    $P = 'offline'
    Note "`n## Scenario 2: D080 offline exemption while Seat 2 is watching releases barrier without blocking Seat 1"
    $null = Trio @('enter', 'F_Combat01')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $null = Trio @('cutscene', 'start', 'StoryCutscene')
    $s2Open = Until {
        $cb = ServerLine 'cutsceneBarrier'
        (Field $cb 'active') -ceq 'true' -and (Field $cb 'watching') -ceq '1,2' -and
        (Field (GuestSnapshot 1).cutscene 'own') -ceq 'watching'
    } 10
    Check $P 'StoryCutscene barrier started for both seats (watching=1,2)' $s2Open "srv=$(ServerLine 'cutsceneBarrier') | g1=$((GuestSnapshot 1).cutscene)"
    $null = Trio @('guestui', '1', 'click', 'cutscene', 'skip')
    $s2Half = Until {
        $cb = ServerLine 'cutsceneBarrier'
        (Field $cb 'active') -ceq 'true' -and (Field $cb 'watching') -ceq '2' -and (Field $cb 'skipped') -ceq '1' -and
        (Field (GuestSnapshot 1).cutscene 'phase') -ceq 'waiting'
    } 10
    Check $P 'Seat 1 skipped StoryCutscene and waits for Seat 2' $s2Half "srv=$(ServerLine 'cutsceneBarrier') | g1=$((GuestSnapshot 1).cutStatus)"
    Start-Sleep -Milliseconds 1500

    # Seat 2 disconnects while watching -> D080 immediately releases barrier for Seat 1!
    $null = Trio @('net', '2', 'leave')
    $s2Released = Until {
        $cb = ServerLine 'cutsceneBarrier'
        $g1 = GuestSnapshot 1
        (Field $cb 'active') -ceq 'false' -and (Field $cb 'reason') -ceq 'all_done' -and (Field $cb 'locked') -ceq 'false' -and
        (Field $g1.cutscene 'shown') -ceq 'false' -and (Field $g1.cutscene 'alive') -ceq '0'
    } 15
    Check $P 'Seat 2 disconnected in watching: barrier immediately released (reason=all_done) and Guest 1 unblocked' $s2Released "srv=$(ServerLine 'cutsceneBarrier') | g1=$((GuestSnapshot 1).cutscene)"
    CheckInvariants $P 'offline-released' @(1)
    Start-Sleep -Milliseconds 1000

    # Rejoin Seat 2 cleanly so the resident trio pool remains healthy.
    $null = Trio @('net', '2', 'rejoin')
    $rejoined = Until {
        $online = Field (ServerLine 'presenceConfig') 'online'
        $online -ceq '1,2'
    } 30
    Check $P 'Seat 2 rejoined cleanly (online=1,2)' $rejoined "$(ServerLine 'presenceConfig')"
    CheckInvariants $P 'rejoined' @(1, 2)
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    StopRecord
    try { if ((Field (ServerLine 'presenceConfig') 'online') -cne '1,2') { $null = TrioSoft @('net', '2', 'rejoin') } } catch { }
    try { $null = TrioSoft @('godkeep', 'off') } catch { }
    try { $null = TrioSoft @('god', 'all', 'off') } catch { }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
    if ($LASTEXITCODE -ne 0) { Fail "Saved Games changed (D040 violation)" }
    $json = $script:rows | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText("$Out\readbacks.json", $(if ($json) { $json } else { '[]' }), $utf8)
    if ($Publish -and $script:videoFile) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $pubPy = @'
import json, subprocess, sys
pub = r"C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py"
out, sha, video = sys.argv[1], sys.argv[2], sys.argv[3]
rows = json.load(open(out + "\\readbacks.json", encoding="utf-8"))
bad = sum(1 for r in rows if not r.get("ok"))
status = f"\u5931\u8d25 {bad}/{len(rows)} \u9879" if bad else f"\u901a\u8fc7 {len(rows)} \u9879"
title = f"D093 \u9501\u64cd\u4f5c\u8fc7\u573a/\u64ad\u7247\u5168\u5c40\u540c\u6b65\u5c4f\u969c\u4e0e\u9010\u5e2d\u72b6\u6001\uff08{status}\uff09"
desc = (
    "H2T D093 + D093 \u8865\u5145 trio \u4e09\u5b9e\u4f8b\u5b9e\u673a\u9a8c\u8bc1\uff08tools/trio/live-cutscene.ps1\uff09\uff1a"
    "1) F_Boss01 BossIntro \u81ea\u52a8\u8fdb\u5165\u5168\u5c40\u5c4f\u969c\uff0c\u9501\u602a+\u9501\u6218\u6597\u79fb\u52a8\u8f93\u5165\uff0c\u5e2d 1 \u70b9\u51fb\u201c\u8df3\u8fc7\u8fc7\u573a\u201d\uff08\u4e0d\u88ab SeatInputBlock \u541e\u6389\uff09\u540e\u663e\u793a\u201c\u6b63\u5728\u7b49\u5f85 <\u5e2d 2> \u7ed3\u675f\u8fc7\u573a\u52a8\u753b\uff081/2\uff09\u201d\u4e14\u5168\u5458\u4ecd\u9501\u5b9a\uff0c\u5e2d 2 \u4e0a\u62a5 done \u540e\u7acb\u5373 all_done \u653e\u5f00\uff1b"
    "2) D080 \u6389\u7ebf\u8c41\u514d\uff1a\u5e2d 1 \u8df3\u8fc7\u540e\u5e2d 2 \u5728 watching \u4e2d\u65ad\u7ebf\uff0c\u5c4f\u969c\u7acb\u5373\u91ca\u653e\u4e0d\u5361\u6b7b\u5e2d 1\u3002"
)
rb = out + "\\readbacks.json"
r = subprocess.run([sys.executable, pub, "--video", video, "--title", title, "--desc", desc, "--task", "cutscenebarrier", "--key", "cutscene/live", "--readbacks", rb, "--commit", sha], capture_output=True, text=True)
print(f"publish[cutscene/live] rc={r.returncode}: {r.stdout.strip()} {r.stderr.strip()}")
'@
        $pubFile = Join-Path $Out 'publish_cutscene.py'
        [IO.File]::WriteAllText($pubFile, $pubPy, $utf8)
        & python $pubFile $Out $sha $script:videoFile 2>&1 | ForEach-Object { Note "$_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall cutscene barrier live checks passed"
