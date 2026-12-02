# Guest stock UI live verification on the resident trio (guestui):
#   exit      D039/D060-6 stock exit-vote prompt + clickable Confirm/Cancel -> Client:exitVote (D037)
#   boss      Hecate (F_Boss01) stock boss health bar before & after damage + clean teardown on room exit
#   dialogue  shared dialogue stock Continue button (initiator only) + choice vote buttons -> Client:talk (D037)
#   boon      per-seat own.boon stock menu -> click card 1 -> Client:chooseBoon + local reward FX (D037/D040/D041)
#   down      own-seat downed notice on seat 2 -> auto-cleared on room-change revive
#   runclear  D061-2 per-seat run-clear screen -> seat 1 closes (waiting) while seat 2 stays open -> seat 2 closes
# Every phase checks explicit `guestUi` on server + both guests, puppets > 0, viewGuard errors +0,
# gatePersist +0, gatePlatform +0, imgui=0 (H2M GUI closed), and real Saved Games unchanged (D040).
# Run inside the pool lock:
#   .\tools\h2t.ps1 trio run --owner guestui --expect 30m --wait 1800 --cmd "& .\tools\trio\live-guestui.ps1 -Out <dir> -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-guestui-live",
    [string]$Label = 'guestui',
    [string[]]$Only = @(),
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
function GuestLine([int]$Seat, [string]$Head) {
    $deadline = (Get-Date).AddSeconds(2)
    do {
        $row = @((GuestText $Seat) -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
        if ($row) { return $row.Trim() }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    return ''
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
    return [ordered]@{
        seat = $Seat
        puppets = [int]("0" + (Field $p 'count'))
        errors = [int]("0" + (Field $v 'errors'))
        persist = SumGateLine $gp
        platform = SumGateLine $gpl
        guestUi = if ($gu) { $gu.Trim() } else { '' }
        bossBar = Find 'bossBar'
        boonMenu = Find 'boonMenu'
        runClear = Find 'runClearView'
        downNotice = Find 'downNotice'
        exitPrompt = Find 'exitPrompt'
        talkView = Find 'talkView'
    }
}

function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 200 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}

function Want([string]$Phase) { return $Only.Count -eq 0 -or $Only -ccontains $Phase }

$script:rows = @()
function Check([string]$Phase, [string]$What, [bool]$Ok, [string]$Detail) {
    $script:rows += [ordered]@{ phase = $Phase; check = $What; ok = $Ok; detail = $Detail }
    if ($Ok) { Note "ok   [$Phase] $What ($Detail)" } else { Fail "[$Phase] $What ($Detail)" }
}

function CheckInvariants([string]$Phase, [string]$Tag) {
    $sUi = ServerLine 'guestUi'
    Note "[$Phase/$Tag] server: $sUi"
    foreach ($seat in 1, 2) {
        $g = GuestSnapshot $seat
        Note "[$Phase/$Tag] guest$seat`: $($g.guestUi)"
        $dErr = $g.errors - $script:base[$seat].errors
        $dPer = $g.persist - $script:base[$seat].persist
        $dPla = $g.platform - $script:base[$seat].platform
        $imgui = Field $g.guestUi 'imgui'
        Check $Phase "$Tag`: guest $seat puppets > 0 ($($g.puppets))" ($g.puppets -gt 0) "$($g.guestUi)"
        Check $Phase "$Tag`: guest $seat viewGuard errors +$dErr" ($dErr -eq 0) "base=$($script:base[$seat].errors) now=$($g.errors)"
        Check $Phase "$Tag`: guest $seat D040 gatePersist +$dPer, gatePlatform +$dPla" ($dPer -eq 0 -and $dPla -eq 0) "persist+$dPer platform+$dPla"
        Check $Phase "$Tag`: guest $seat ImGui closed (imgui=$imgui)" ($imgui -ceq '0') "$($g.guestUi)"
    }
}

$script:videos = @()
$script:recording = $null
function StartRecord([string]$Phase) {
    try { $null = Trio @('record', 'start', "$Label-$Phase"); $script:recording = $Phase }
    catch { Check $Phase 'recording started (D042)' $false "$_" }
}
function StopRecord {
    if (!$script:recording) { return }
    $phase = $script:recording; $script:recording = $null
    $file = $null
    try { $r = Trio @('record', 'stop'); $file = $r.file } catch { Note "record stop: $_" }
    $script:videos += [ordered]@{ phase = $phase; file = $file }
}

function EnterRoom([string]$Map) {
    $null = Trio @('enter', $Map)
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
}

function BodyBound([int]$Seat) {
    $line = ServerLine 'bodies'
    return $line -cmatch "(?:\A|\s)$Seat`:\S+:\S+ id=\d+:"
}

function ClearedRoom([string]$Map) {
    $null = Trio @('godkeep', 'off')
    $null = Trio @('god', 'all', 'off')
    $null = Trio @('reset', 'safe')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $null = Trio @('god', 'all', 'lock')
    EnterRoom $Map
    $null = Trio @('env', 'clear')
    if (!(Until { (BodyBound 1) -and (BodyBound 2) } 30)) { throw "ClearedRoom $Map`: bodies not bound in 30 s ($(ServerLine 'bodies'))" }
}

function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null }
}

function AdvanceBossIntro([string]$Unit, [int]$Seconds = 90) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        if (TrioSoft @('wait', 'boss', 'stage', '>=', '1', '--unit', $Unit, '--timeout', '3')) { return $true }
        $talk = TrioSoft @('wait', 'talk=playing', '--timeout', '1')
        $stock = TrioSoft @('wait', 'dialogue=playing', '--timeout', '1')
        if ($talk -or $stock) {
            foreach ($seat in 1, 2) { $null = TrioSoft @('talk', "$seat", 'advance') }
        }
    } while ((Get-Date) -lt $deadline)
    return $false
}

function SpawnNpc([int]$Seat, [string]$Variant = '', [string]$Name = 'NPC_Nemesis_01') {
    $words = @('npc', 'spawn', $Name, "$Seat") + $(if ($Variant) { @($Variant) } else { @() })
    $r = Trio $words
    if ($r.header -cnotmatch ' id=(\d+)') { throw "npc spawn: no id in $($r.header)" }
    return $Matches[1]
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $script:base = @{ 1 = (GuestSnapshot 1); 2 = (GuestSnapshot 2) }
    Note "start server: $(ServerLine 'guestUi')"
    Note "start guest1: $($script:base[1].guestUi)"
    Note "start guest2: $($script:base[2].guestUi)"

    # ========================================================== 1. exit vote UI
    if (Want 'exit') {
        $P = 'exit'
        Note "`n## phase exit: stock exit-vote prompt + clickable Confirm/Cancel (D037/D039/D060-6)"
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('loot', 'ApolloUpgrade')
        EnterRoom 'F_Combat01'
        $null = Trio @('met', 'ApolloUpgrade')
        $null = Trio @('env', 'clear')
        $null = Claim 1 @('ApolloWeaponBoon', 'ApolloSpecialBoon') @()
        $null = Trio @('wait', 'door=unlocked', '--timeout', '15')
        StartRecord $P
        $prevInst = Field (ServerLine 'roomSync') 'inst'
        $null = Trio @('exit', '1', 'start')
        $shown = Until {
            (Field (GuestSnapshot 1).guestUi 'exit') -ceq 'true:2' -and
            (Field (GuestSnapshot 2).guestUi 'exit') -ceq 'true:2'
        } 10
        Check $P 'both guests show stock exit-vote prompt with 2 buttons (exit=true:2)' $shown "g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        Check $P 'server guestUi reports active exit vote' ((Field (ServerLine 'guestUi') 'exit') -cmatch '\A\d+\z') (ServerLine 'guestUi')
        CheckInvariants $P 'open'
        # Seat 2 clicks Confirm button (same Client:exitVote path as CLI, D037).
        $click = Trio @('guestui', '2', 'click', 'exit', 'confirm')
        Note "click exit confirm: $($click | ConvertTo-Json -Compress)"
        $moved = Until { (Field (ServerLine 'roomSync') 'inst') -cne $prevInst } 30
        $null = Trio @('wait', 'barrier=running', '--timeout', '30')
        $cleared = Until {
            (Field (GuestSnapshot 1).guestUi 'exit') -ceq 'false:0' -and
            (Field (GuestSnapshot 2).guestUi 'exit') -ceq 'false:0'
        } 10
        Check $P 'room transitioned after guest 2 clicked stock Confirm button' $moved "inst $prevInst -> $(Field (ServerLine 'roomSync') 'inst')"
        Check $P 'both guests cleared exit-vote prompt cleanly (exit=false:0)' $cleared "g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        CheckInvariants $P 'after'
        StopRecord
    }

    # ========================================================== 2. boss health bar
    if (Want 'boss') {
        $P = 'boss'
        Note "`n## phase boss: Hecate (F_Boss01) stock boss health bar before & after damage + teardown"
        $null = Trio @('godkeep', 'on')
        $null = Trio @('reset', 'new', 'F_PreBoss01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
        $null = Trio @('wait', 'guests=F_PreBoss01', '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        StartRecord $P
        $null = Trio @('enter', 'F_Boss01')
        $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '60')
        if (!(AdvanceBossIntro 'Hecate' 90)) { throw 'Hecate did not reach stage >= 1 within 90 s' }
        $null = TrioSoft @('wait', 'dialogue=idle', '--timeout', '30')
        $null = TrioSoft @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', 'Hecate', '--timeout', '30')
        $bossReady = Until {
            $s = Field (ServerLine 'guestUi') 'boss'
            $g1 = Field (GuestSnapshot 1).guestUi 'boss'
            $g2 = Field (GuestSnapshot 2).guestUi 'boss'
            $s -and $s -cne 'none' -and $g1 -and $g1 -cne 'none' -and $g2 -and $g2 -cne 'none'
        } 30
        $sPre = Field (ServerLine 'guestUi') 'boss'
        $g1Pre = Field (GuestSnapshot 1).guestUi 'boss'
        $g2Pre = Field (GuestSnapshot 2).guestUi 'boss'
        Check $P 'server & both guests show active Hecate boss bar' $bossReady "server=$sPre g1=$g1Pre g2=$g2Pre"
        CheckInvariants $P 'before-dmg'
        # Push Hecate past phase 1 health line via retail Damage.
        $dmg = Trio @('boss', 'phase', '2', '--unit', 'Hecate', '--timeout', '30')
        $hpUpdated = Until {
            $s = Field (ServerLine 'guestUi') 'boss'
            $g1 = Field (GuestSnapshot 1).guestUi 'boss'
            $g2 = Field (GuestSnapshot 2).guestUi 'boss'
            $esc = [regex]::Escape($s)
            $s -and $s -cne 'none' -and $s -cne $sPre -and $g1 -cmatch "\A$esc(:|\z)" -and $g2 -cmatch "\A$esc(:|\z)"
        } 15
        $sPost = Field (ServerLine 'guestUi') 'boss'
        $g1Post = Field (GuestSnapshot 1).guestUi 'boss'
        $g2Post = Field (GuestSnapshot 2).guestUi 'boss'
        Check $P 'boss bar HP drops and matches across server & both guests' $hpUpdated "pre=$sPre post server=$sPost g1=$g1Post g2=$g2Post"
        CheckInvariants $P 'after-dmg'
        # Leave boss room -> boss bar cleanly destroyed.
        EnterRoom 'F_Combat01'
        $gone = Until {
            (Field (GuestSnapshot 1).guestUi 'boss') -ceq 'none' -and
            (Field (GuestSnapshot 2).guestUi 'boss') -ceq 'none'
        } 15
        Check $P 'boss bar cleanly destroyed on room exit (boss=none)' $gone "g1=$((GuestSnapshot 1).bossBar) | g2=$((GuestSnapshot 2).bossBar)"
        CheckInvariants $P 'teardown'
        StopRecord
    }

    # ========================================================== 3. dialogue buttons
    if (Want 'dialogue') {
        $P = 'dialogue'
        Note "`n## phase dialogue: stock Continue button (initiator) + choice vote buttons (D037/D057)"
        $null = Trio @('reset', 'new', 'F_Story01')
        $null = Trio @('wait', 'barrier=running', '--timeout', '30')
        $npc = SpawnNpc 1
        StartRecord $P
        # 3a: shared dialogue Continue button (initiator = seat 1 gets 1 button; watcher = seat 2 gets 0).
        $null = Trio @('npc', 'play', $npc, 'NemesisAboutWaiting01')
        $null = Trio @('wait', 'talkseat', '1', 'advance', '--timeout', '15')
        $advShown = Until {
            (Field (GuestSnapshot 1).guestUi 'dlg') -ceq 'true:1' -and
            (Field (GuestSnapshot 2).guestUi 'dlg') -ceq 'true:0'
        } 10
        Check $P 'shared dialogue: initiator has stock Continue button (true:1), watcher has 0 buttons (true:0)' $advShown "g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        CheckInvariants $P 'advance'
        for ($i = 0; $i -lt 8; $i++) {
            if ((ServerLine 'talk') -cmatch 'phase=idle') { break }
            try { $null = Trio @('guestui', '1', 'click', 'talk', 'advance') } catch { Note "advance step $i`: $_" }
            Start-Sleep -Milliseconds 600
        }
        $advDone = Until {
            (Field (GuestSnapshot 1).guestUi 'dlg') -ceq 'false:0' -and
            (Field (GuestSnapshot 2).guestUi 'dlg') -ceq 'false:0'
        } 15
        Check $P 'shared dialogue finishes via stock Continue click and clears UI (dlg=false:0)' $advDone "g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"

        # 3b: main-story choice vote -> both seats get 2 clickable stock choice buttons.
        $choiceName = 'NemesisBecomingCloserGetFreeItem01'
        $null = Trio @('reset', 'new', 'F_Story01')
        $null = Trio @('wait', 'barrier=running', '--timeout', '30')
        $null = Trio @('state', 'set', '--seat', '2', 'GameState.TextLinesChoiceRecord.NemesisPostCombatBecomingCloser01=Choice_NemesisAccept')
        $npc2 = SpawnNpc 2 'NemesisRandomEvent'
        $null = Trio @('npc', 'queue', $npc2, $choiceName, '2')
        $null = Trio @('talk', 'mainline', $choiceName, 'on')
        $null = Trio @('teleport', '1', 'near', $npc2, '100')
        $null = Trio @('talk', '2', 'use', $npc2)
        for ($i = 0; $i -lt 6; $i++) {
            if (TrioSoft @('wait', 'talkseat', '2', 'choice', '--timeout', '2')) { break }
            $null = TrioSoft @('guestui', '2', 'click', 'talk', 'advance')
            Start-Sleep -Milliseconds 500
        }
        $null = Trio @('wait', 'talkseat', '2', 'choice', '--timeout', '10')
        $choiceShown = Until {
            (Field (GuestSnapshot 1).guestUi 'dlg') -ceq 'true:2' -and
            (Field (GuestSnapshot 2).guestUi 'dlg') -ceq 'true:2'
        } 10
        Check $P 'main-story choice vote: both guests show 2 clickable stock choice buttons (dlg=true:2)' $choiceShown "g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        CheckInvariants $P 'choice'
        $null = Trio @('guestui', '1', 'click', 'talk', 'vote', '2')
        $null = Trio @('guestui', '2', 'click', 'talk', 'vote', '1')
        $null = Trio @('wait', 'talkseat', '2', 'decided', '--timeout', '20')
        for ($i = 0; $i -lt 6; $i++) {
            if ((ServerLine 'talk') -cmatch 'phase=idle') { break }
            try { $null = Trio @('guestui', '2', 'click', 'talk', 'advance') } catch { }
            Start-Sleep -Milliseconds 600
        }
        $choiceDone = Until {
            (Field (GuestSnapshot 1).guestUi 'dlg') -ceq 'false:0' -and
            (Field (GuestSnapshot 2).guestUi 'dlg') -ceq 'false:0'
        } 15
        $null = Trio @('talk', 'mainline', 'clear')
        Check $P 'choice vote finishes cleanly via stock button clicks (dlg=false:0)' $choiceDone "g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        CheckInvariants $P 'after'
        StopRecord
    }

    # ========================================================== 4. boon menu + reward FX
    if (Want 'boon') {
        $P = 'boon'
        Note "`n## phase boon: own.boon stock menu -> click card 1 -> Client:chooseBoon + local grant FX"
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('loot', 'ApolloUpgrade')
        EnterRoom 'F_Combat01'
        $null = Trio @('met', 'ApolloUpgrade')
        $null = Trio @('env', 'clear')
        $rewardId = (Trio @('wait', 'reward', '--timeout', '30')).value
        $fxBefore = [int]("0" + (Field (GuestSnapshot 2).guestUi 'grantFx'))
        StartRecord $P
        $null = Trio @('reward', 'take', '2', "$rewardId")
        $null = Trio @('wait', 'menu', '2', '--timeout', '10')
        $boonOpen = Until {
            $b2 = Field (GuestSnapshot 2).guestUi 'boon'
            $b1 = Field (GuestSnapshot 1).guestUi 'boon'
            $b2 -cmatch '\Atrue:[1-9]\d*:ApolloUpgrade\z' -and $b1 -ceq 'false:0:none'
        } 10
        Check $P 'guest 2 shows stock Apollo boon menu while guest 1 stays clear' $boonOpen "g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        CheckInvariants $P 'open'
        # Click option 1 through BoonMenu.click -> Client:chooseBoon -> StockReward.choose (D037).
        $pick = Trio @('guestui', '2', 'click', 'boon', '1')
        Note "click boon 1: $($pick | ConvertTo-Json -Compress)"
        $boonDone = Until {
            $g2 = GuestSnapshot 2
            $b2 = Field $g2.guestUi 'boon'
            $fx = [int]("0" + (Field $g2.guestUi 'grantFx'))
            $b2 -ceq 'false:0:none' -and $fx -gt $fxBefore
        } 15
        $g2After = GuestSnapshot 2
        Check $P "guest 2 boon menu closes and triggers local reward presentation (grantFx $fxBefore -> $(Field $g2After.guestUi 'grantFx'))" $boonDone "$($g2After.guestUi) | $($g2After.boonMenu)"
        CheckInvariants $P 'after'
        StopRecord
    }

    # ========================================================== 5. downed notice
    if (Want 'down') {
        $P = 'down'
        Note "`n## phase down: own-seat downed notice on seat 2 -> auto-cleared on room-change revive"
        ClearedRoom 'F_Combat01'
        $null = Trio @('god', 'all', 'off')
        $null = Trio @('hp', '1', 'max')
        $null = Trio @('hp', '2', 'max')
        StartRecord $P
        $null = Trio @('hp', '2', '1')
        $null = Trio @('hurt', '2', '5')
        $downShown = Until {
            (Field (GuestSnapshot 2).guestUi 'down') -ceq 'true' -and
            (Field (GuestSnapshot 1).guestUi 'down') -ceq 'false'
        } 10
        Check $P 'guest 2 shows stock downed notice (down=true) while guest 1 stays false' $downShown "g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        CheckInvariants $P 'down'
        $null = Trio @('god', 'all', 'on')
        EnterRoom 'F_Combat02'
        $revived = Until {
            (Field (GuestSnapshot 2).guestUi 'down') -ceq 'false'
        } 20
        Check $P 'guest 2 downed notice clears automatically on room-change revive (down=false)' $revived "$((GuestSnapshot 2).downNotice)"
        CheckInvariants $P 'revived'
        StopRecord
    }

    # ========================================================== 6. per-seat run-clear screen
    if (Want 'runclear') {
        $P = 'runclear'
        Note "`n## phase runclear: D061-2 per-seat run-clear screen independent close + D039 countdown"
        ClearedRoom 'F_Combat01'
        StartRecord $P
        $null = Trio @('runclear', 'open', 'underworld')
        $rcOpen = Until {
            (Field (ServerLine 'guestUi') 'clear') -cmatch '\A\d+:open,open(,|\z)' -and
            (Field (GuestSnapshot 1).guestUi 'clear') -ceq 'open:1' -and
            (Field (GuestSnapshot 2).guestUi 'clear') -ceq 'open:1'
        } 10
        Check $P 'server & both guests show stock run-clear screen (clear=open:1)' $rcOpen "srv=$(ServerLine 'guestUi') | g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        CheckInvariants $P 'open'
        # Seat 1 closes -> switches to waiting banner while seat 2 keeps screen open and countdown runs.
        $null = Trio @('guestui', '1', 'click', 'runclear')
        $rcWait = Until {
            (Field (GuestSnapshot 1).guestUi 'clear') -ceq 'waiting:0' -and
            (Field (GuestSnapshot 2).guestUi 'clear') -ceq 'open:1' -and
            (Field (ServerLine 'guestUi') 'clear') -cmatch '\A\d+:closed,open(,|\z)'
        } 10
        $srvRc = ServerLine 'runClearOpen'
        Check $P 'seat 1 closed independently (waiting:0) while seat 2 stays open (open:1) and countdown started' ($rcWait -and $srvRc -cmatch 'left=[0-9.]+') "srv=$srvRc | g1=$((GuestSnapshot 1).guestUi) | g2=$((GuestSnapshot 2).guestUi)"
        CheckInvariants $P 'half-closed'
        # Seat 2 closes -> finishes cleanly everywhere.
        $null = Trio @('guestui', '2', 'click', 'runclear')
        $rcDone = Until {
            (Field (ServerLine 'guestUi') 'clear') -ceq 'none' -and
            (Field (GuestSnapshot 1).guestUi 'clear') -ceq 'none:0' -and
            (Field (GuestSnapshot 2).guestUi 'clear') -ceq 'none:0'
        } 10
        Check $P 'all seats closed: server idle and both guests cleared (clear=none:0)' $rcDone "srv=$(ServerLine 'runClear') | g1=$((GuestSnapshot 1).runClear) | g2=$((GuestSnapshot 2).runClear)"
        CheckInvariants $P 'closed'
        StopRecord
    }
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    StopRecord
    try { $null = Trio @('talk', 'mainline', 'clear') } catch { }
    try { $null = Trio @('god', 'all', 'off') } catch { }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
    if ($LASTEXITCODE -ne 0) { Fail "Saved Games changed (D040 violation)" }
    $json = $script:rows | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText("$Out\readbacks.json", $(if ($json) { $json } else { '[]' }), $utf8)
    [IO.File]::WriteAllText("$Out\videos.json", $(if ($script:videos.Count) { ConvertTo-Json @($script:videos) -Depth 3 } else { '[]' }), $utf8)
    if ($Publish) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $pubPy = @'
import json, subprocess, sys
pub = r"C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py"
out, sha = sys.argv[1], sys.argv[2]
videos = json.load(open(out + "\\videos.json", encoding="utf-8"))
rows = json.load(open(out + "\\readbacks.json", encoding="utf-8"))
titles = {
    "exit": "\u51fa\u95e8\u6295\u7968\u539f\u7248\u754c\u9762\uff1a\u53cc\u5e2d\u786e\u8ba4/\u53d6\u6d88\u6309\u94ae\u70b9\u51fb\u8fc7\u95e8\uff08D037/D039/D060-6\uff09",
    "boss": "Boss \u8840\u6761\u4e0e\u9636\u6bb5\u5448\u73b0\uff1a\u8d6b\u5361\u5fd2 F_Boss01 \u6263\u8840\u540c\u6b65\u4e0e\u79bb\u623f\u6e05\u7406",
    "dialogue": "\u5171\u4eab\u5bf9\u8bdd\u539f\u7248\u6309\u94ae\uff1a\u53d1\u8d77\u5e2d\u7ee7\u7eed\u6309\u94ae\u4e0e\u4e3b\u7ebf\u9009\u9879\u6295\u7968\u6309\u94ae\uff08D037/D057\uff09",
    "boon": "\u8bbf\u5ba2\u795d\u798f\u9009\u62e9\u83dc\u5355\u4e0e\u672c\u5730\u9886\u5956\u6f14\u51fa\uff1a\u70b9\u9009\u5361\u7247\u5e76\u64ad\u653e\u83b7\u5956\u7279\u6548\uff08D037/D040/D041\uff09",
    "down": "\u672c\u5e2d\u5012\u5730\u63d0\u793a\uff1a\u5e2d 2 \u5012\u5730\u663e\u793a\u63d0\u793a\u5e76\u5728\u6362\u623f\u590d\u6d3b\u540e\u81ea\u52a8\u6e05\u9664",
    "runclear": "\u7ed3\u7b97\u753b\u9762\u6bcf\u5e2d\u72ec\u7acb\u5173\u95ed\uff1a\u5e2d 1 \u5148\u5173\u542f\u52a8\u5012\u8ba1\u65f6\u3001\u5e2d 2 \u7ee7\u7eed\u67e5\u770b\u540e\u5173\u95ed\uff08D061-2/D039\uff09",
}
for v in videos:
    p = v.get("phase")
    f = v.get("file")
    if not p or not f:
        continue
    pr = [r for r in rows if r.get("phase") == p]
    rb = f"{out}\\readbacks-{p}.json"
    json.dump(pr, open(rb, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
    bad = sum(1 for r in pr if not r.get("ok"))
    status = f"\u5931\u8d25 {bad}/{len(pr)} \u9879" if bad else f"\u901a\u8fc7 {len(pr)} \u9879"
    title = f"\u8bbf\u5ba2\u539f\u7248 UI {p}\uff1a{titles.get(p, p)}\uff08{status}\uff09"
    desc = f"H2T \u8bbf\u5ba2\u7a97\u53e3\u539f\u7248\u754c\u9762\uff08guestui\uff09trio \u5b9e\u673a\u9a8c\u8bc1\uff0c\u9636\u6bb5 {p}\uff08tools/trio/live-guestui.ps1\uff09\u3002CLI \u8bbe\u524d\u7f6e\u6001\u3001\u89e6\u53d1\u539f\u7248\u754c\u9762\u4e0e\u6309\u94ae\u70b9\u51fb\uff0c\u8bfb\u56de\u670d\u52a1\u5668\u4e0e\u53cc\u8bbf\u5ba2 guestUi / puppets / viewGuard / D040 \u95e8\u7981\u3002"
    r = subprocess.run([sys.executable, pub, "--video", f, "--title", title, "--desc", desc, "--task", "guestui", "--key", f"guestui/{p}", "--readbacks", rb, "--commit", sha], capture_output=True, text=True)
    print(f"publish[{p}] rc={r.returncode}: {r.stdout.strip()} {r.stderr.strip()}")
'@
        $pubFile = Join-Path $Out 'publish_guestui.py'
        [IO.File]::WriteAllText($pubFile, $pubPy, $utf8)
        & python $pubFile $Out $sha 2>&1 | ForEach-Object { Note "$_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall guestui live checks passed"
