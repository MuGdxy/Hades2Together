# doorfid live readback (docs/milestone.md section 1, the legal RoomHistory stub): CLI-built
# nights leave through the stock exit door (D039 exit vote) without the
# RunLogic.lua:1079 assert. Each edge: CLI pre-state -> one action (exit vote:
# seat 1 start, seat 2 confirm; the stock LeaveRoom chooses the next room's
# encounter) -> post-state read back on the server and both guests.
#   D1  the p3 run3/run4 night: reset safe, loot ApolloUpgrade + enter F_Combat02
#       (Night.forEnter walks the night in front), Apollo met, env clear, seat 1
#       claims the Apollo boon (UseRecord.ApolloUpgrade: OpeningEmpty no longer
#       eligible), exits unlocked.
#   F/G/H/N/O  reset new <combat room> --preset P2 (Night.forNew), the room
#       reward written as an Apollo boon (CLI pre-state), env clear, seat 1
#       claims. H_Combat04 is a Fields room: env clear opens every reward cage
#       (env cage, stock StartFieldsEncounter) and seat 1 takes every cage reward.
#       N_Combat01 leaves through Ephyra's return door back to the hub. O uses
#       O_MiniBoss01: O_Combat rooms are ship rooms whose encounters go on through
#       the ship wheel's stock use (env clear does not build that pre-state yet).
# Run inside the lock (it reloads this checkout first):
#   .\tools\h2t.ps1 trio run --owner doorfid --expect 30m --cmd "& .\tools\milestone\live-doorfid.ps1 -Out <dir>"
# Output: <Out>\live.md, <Out>\readbacks.json, <Out>\videos.json (one recording per edge).
param([string]$Out = "$env:TEMP\h2t-doorfid", [string[]]$Only = @(), [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"
$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
$videos = New-Object Collections.Generic.List[object]

function Rows($Reply) { return @($Reply.rows) + @($Reply.reply) | Where-Object { $_ } }
function ServerFile([string]$Name) {
    $path = "$package\server\profile\Hades2Together\$Name"
    if (Test-Path -LiteralPath $path) { return ([IO.File]::ReadAllText($path)).Trim() } else { return '' }
}
# A guest's view as it draws it (view-status.txt, config.diagnostics; docs/testing.md rule 9):
# puppets drawn, viewGuard errors (cumulative), own-seat error now and its threshold.
function GuestView([string]$Guest) {
    $path = "$package\$Guest\profile\Hades2Together\view-status.txt"
    $text = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) } else { '' }
    $lines = @($text -split "`r?`n")
    function Num([string]$Prefix, [string]$Name) {
        $line = @($lines | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0]
        if ($line -and $line -cmatch "(?:\A| )$Name=(-?[0-9.]+)") { return [double]$Matches[1] }
        return $null
    }
    return [ordered]@{ puppets = Num 'puppets count=' 'count'; errors = Num 'viewGuard ' 'errors'
        errNow = Num 'ownSeat ' 'errNow'; threshold = Num 'ownSeat ' 'threshold' }
}
function Puppets([string]$Guest) { $p = (GuestView $Guest).puppets; if ($null -eq $p) { return -1 }; return [int]$p }

# Every required reward on the floor taken by seat 1 (a Fields room has one per
# cage), each boon's god met first (no pickup dialogue) and its first offered
# boon chosen; then the exits unlock.
function ClaimAll {
    $taken = @()
    $null = Trio @('wait', 'reward', '--timeout', '60')
    for ($i = 0; $i -lt 8; $i++) {
        $rows = Rows (Trio @('reward', 'list', '1'))
        # Two row forms: a shared reward per seat ("share=seat1 round=1 state=available"),
        # else the room's object ("useable=true required=true").
        $row = @($rows | Where-Object { $_ -cmatch '\Areward id=\d+ ' -and (($_ -cmatch ' share=seat1 ' -and $_ -cmatch ' state=available') -or
            ($_ -cmatch ' useable=true' -and $_ -cmatch ' required=true')) })[0]
        if (!$row) { break }
        $id = if ($row -cmatch '\Areward id=(\d+) ') { $Matches[1] }
        $type = if ($row -cmatch ' type=(\w+)') { $Matches[1] }
        $name = if ($row -cmatch ' name=(\w+)') { $Matches[1] }
        if ($type -ceq 'boon' -and $name) { $null = Trio @('met', $name) }
        # The boon menu closes a moment after the choice: a take refused while a stock screen is open is sent again.
        $took = $null
        for ($try = 1; $try -le 8 -and !$took; $try++) {
            $took = Trio @('reward', 'take', '1', "$id") -Soft
            if (!$took) { Start-Sleep -Milliseconds 700 }
        }
        if (!$took) { throw "reward take 1 $id refused 8 times" }
        if ($type -ceq 'boon') {
            $null = Trio @('wait', 'menu', '1', '--timeout', '10')
            $offered = @((Rows (Trio @('reward', 'list', '1'))) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })
            Note "seat 1 offered: $($offered -join ',') -> choose $($offered[0])"
            $null = Trio @('reward', 'choose', '1', $offered[0])
            $taken += $offered[0]
        } else {
            Start-Sleep -Milliseconds 800
            $taken += "$name"
        }
    }
    $null = Trio @('wait', 'door=unlocked', '--timeout', '30')
    return ($taken -join '+')
}

# The action: D039 exit vote through the stock door; then the post-state readback.
function ExitAndRead([string]$Edge, [string]$From, [string]$PreText) {
    $view0 = @{ guest1 = GuestView 'guest1'; guest2 = GuestView 'guest2' }
    # The doors take use (ReadyToUse) after the stock unlock presentation, later than
    # ExitsUnlocked: a vote started before that does not go (door=none). Start again
    # until it goes (the same retry as tools/seatctx/p3-live.ps1).
    $went = $null
    for ($try = 1; $try -le 5 -and !$went; $try++) {
        $start = Trio @('exit', '1', 'start')
        $null = Trio @('exit', '2', 'confirm')
        $at = if ([string]$start.reply -cmatch ' at=([0-9.]+)') { $Matches[1] } else { throw "no at= in $($start.reply)" }
        $went = Trio @('wait', 'exit=go', '--after', $at, '--timeout', '10') -Soft
    }
    if (!$went) { throw 'the exit vote did not go in 5 tries' }
    # The stock LeaveRoom chooses the encounter (the assert of the bug) and loads the next map.
    $moved = Trio @('wait', 'field', 'CurrentRun.CurrentRoom.Name', '!=', $From, '--timeout', '60') -Soft
    $v = Read-State @('map', 'CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.CurrentRoom.Starting', 'CurrentRun.RoomHistory[1].Name',
        'CurrentRun.RunDepthCache', 'CurrentRun.BiomeDepthCache', 'CurrentRun.EnteredBiomes', 'GameState.UseRecord.ApolloUpgrade')
    $map = $v.map
    $null = Trio @('wait', "guests=$map", '--timeout', '60') -Soft
    $null = Trio @('wait', 'barrier=running', '--timeout', '30') -Soft
    # Both seats at rest (own-seat error is measured at rest), then the view draws the new room.
    $null = Trio @('wait', 'idle', '1', '--timeout', '30') -Soft
    $null = Trio @('wait', 'idle', '2', '--timeout', '30') -Soft
    Start-Sleep -Seconds 3   # the guests' view draws the new room's puppets (status every 0.2 s)
    $g = Guests
    $p1, $p2 = (Puppets 'guest1'), (Puppets 'guest2')
    $view = @{}; $viewText = @()
    foreach ($guest in 'guest1', 'guest2') {
        $v1 = GuestView $guest
        $view[$guest] = [ordered]@{ errorsDelta = $v1.errors - $view0[$guest].errors; errNow = $v1.errNow; threshold = $v1.threshold }
        $viewText += "$guest viewGuard+$($view[$guest].errorsDelta) ownErr=$($v1.errNow)/$($v1.threshold)"
    }
    $overThreshold = @('guest1', 'guest2' | Where-Object { $null -eq $view[$_].errNow -or $null -eq $view[$_].threshold -or $view[$_].errNow -gt $view[$_].threshold })
    $ok = @((Check ($null -ne $moved -and $map -cne $From) "$Edge server left $From for $map (no stock assert on the way)"),
        (Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -cne 'nil' -and $v['CurrentRun.CurrentRoom.Encounter.Name']) "$Edge encounter chosen by the stock LeaveRoom ($($v['CurrentRun.CurrentRoom.Encounter.Name']))"),
        (Check ($map -cnotmatch '\A(F|N)_Opening0[0-9]\z') "$Edge the door did not lead back to the night's opening ($map)"),
        (Check ($v['CurrentRun.RoomHistory[1].Name'] -cmatch '\A(F|N)_Opening0[0-9]\z') "$Edge the night starts at the route's opening ($($v['CurrentRun.RoomHistory[1].Name']))"),
        (Check ($g.guest1 -cmatch "room=$map/$map" -and $g.guest2 -cmatch "room=$map/$map") "$Edge both guests followed into $map"),
        (Check ($p1 -gt 0 -and $p2 -gt 0) "$Edge puppets drawn (guest1=$p1 guest2=$p2)"),
        (Check ($view.guest1.errorsDelta -eq 0 -and $view.guest2.errorsDelta -eq 0) "$Edge guest views: no new viewGuard errors ($($viewText -join '; '))"),
        (Check ($overThreshold.Count -eq 0) "$Edge own-seat error within threshold ($($viewText -join '; '))")) -notcontains $false
    Row $Edge $PreText 'trio exit 1 start; trio exit 2 confirm (D039 vote, stock door)' ("server map=$map encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name']) " +
        "history[1]=$($v['CurrentRun.RoomHistory[1].Name']) depth=$($v['CurrentRun.RunDepthCache'])/$($v['CurrentRun.BiomeDepthCache']) EnteredBiomes=$($v['CurrentRun.EnteredBiomes']); " +
        "G1 $($g.guest1) puppets=$p1 $($viewText[0]); G2 $($g.guest2) puppets=$p2 $($viewText[1])") $ok
}

function Record([string]$Label, [scriptblock]$Body) {
    if (!$NoRecord) { $null = Trio @('record', 'start', $Label) }
    $edgeFailures = $script:failures.Count
    try { & $Body } catch { Note "**FAIL** $Label threw: $($_.Exception.Message)"; $script:failures += "$Label threw" }
    finally {
        if (!$NoRecord) {
            $stop = Trio @('record', 'stop') -Soft
            $videos.Add([ordered]@{ label = $Label; ok = ($script:failures.Count -eq $edgeFailures); stop = $stop })
            [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $videos.ToArray() -Depth 6), $utf8)
        }
    }
}

try {
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('godkeep', 'on')

    # ---- D1: the p3 night ----------------------------------------------------------
    if (!$Only.Count -or $Only -ccontains 'D1') {
        Record 'doorfid-D1' {
            Note "`n## D1 reset safe + enter F_Combat02 + Apollo used -> stock door`npre: the CLI night of p3 run3/run4 (reset safe now walks its night)"
            $null = Trio @('reset', 'safe')
            $safe = ServerFile 'dual-reset-status.txt'
            $null = Check ($safe -cmatch 'derived=walked') "D1 pre: reset safe walked its night ($((($safe -split ' ') | Where-Object { $_ -cmatch '\Aderived=' }) -join ''))"
            $null = Trio @('loot', 'ApolloUpgrade')
            $null = Trio @('enter', 'F_Combat02')
            $null = Trio @('wait', 'barrier=running', '--timeout', '30')
            $enter = ServerFile 'dual-enter-status.txt'
            $null = Trio @('met', 'ApolloUpgrade')
            $null = Trio @('env', 'clear')
            $pick = ClaimAll
            $v = Read-State @('CurrentRun.RoomHistory[1].Name', 'CurrentRun.RunDepthCache', 'GameState.UseRecord.ApolloUpgrade', 'CurrentRun.CurrentRoom.ExitsUnlocked')
            $null = Check ($enter -cmatch 'night=(kept|jump|walked)') "D1 pre: enter on a started night ($enter)"
            $null = Check ($v['GameState.UseRecord.ApolloUpgrade'] -cne 'nil') "D1 pre: Apollo used (UseRecord.ApolloUpgrade=$($v['GameState.UseRecord.ApolloUpgrade']))"
            $pre = "reset safe; loot ApolloUpgrade + enter F_Combat02 ($(($enter -split ' ' | Where-Object { $_ -cmatch '\Anight=' }) -join '')); " +
                "met Apollo; env clear; seat 1 took $pick (UseRecord.ApolloUpgrade=$($v['GameState.UseRecord.ApolloUpgrade'])); exits unlocked=$($v['CurrentRun.CurrentRoom.ExitsUnlocked']); " +
                "history[1]=$($v['CurrentRun.RoomHistory[1].Name']) depth=$($v['CurrentRun.RunDepthCache'])"
            ExitAndRead 'D1' 'F_Combat02' $pre
        }
    }

    # ---- F/G/H: direct-loaded combat rooms -----------------------------------------
    # H_Combat04 is a Fields room: no room reward (its rewards wait in cages; env clear opens them).
    foreach ($case in @(@('F', 'F_Combat05'), @('G', 'G_Combat03'), @('H', 'H_Combat04'), @('N', 'N_Combat01'), @('O', 'O_MiniBoss01'))) {
        $edge, $room = $case[0], $case[1]
        if ($Only.Count -and $Only -cnotcontains $edge) { continue }
        Record "doorfid-$edge" {
            Note "`n## $edge reset new $room --preset P2 -> stock door"
            $r = Trio @('reset', 'new', $room, '--preset', 'P2')
            $null = Trio @('wait', "guests=$room", '--timeout', '60')
            $reset = ServerFile 'dual-reset-status.txt'
            # CLI pre-state: the room's reward is an Apollo boon (D035: the CLI names the reward and clears the room).
            $fields = $room -cmatch '\AH_Combat'
            if (!$fields) {
                $null = Trio @('state', 'set', 'CurrentRun.CurrentRoom.ChosenRewardType=Boon', 'CurrentRun.CurrentRoom.ForceLootName=ApolloUpgrade')
                $null = Trio @('met', 'ApolloUpgrade')
            }
            $clear = Trio @('env', 'clear')
            if ($fields) { $null = Check ([string]$clear.cages -cmatch '\A(\d+)/\1/\1\z') "$edge pre: every reward cage opened and cleared (cages=$($clear.cages) opened=$($clear.cagesOpened))" }
            $pick = ClaimAll
            $v = Read-State @('CurrentRun.RoomHistory[1].Name', 'CurrentRun.RunDepthCache', 'CurrentRun.BiomeDepthCache', 'CurrentRun.EnteredBiomes', 'CurrentRun.CurrentRoom.Encounter.Name')
            $derived = (($reset -split ' ') | Where-Object { $_ -cmatch '\Aderived=' }) -join ''
            $null = Check ($derived -cmatch 'derived=walked') "$edge pre: reset new walked the night ($derived)"
            $granted = (($reset -split ' ') | Where-Object { $_ -cmatch '\Agranted=' }) -join ''
            if ($room -cmatch '\A[NOPQ]_') {
                $curse = Read-State @('CurrentRun.Hero.TraitDictionary.SurfacePenalty')
                $null = Check (($derived -cnotmatch 'traits=SurfacePenalty') -or ($curse['CurrentRun.Hero.TraitDictionary.SurfacePenalty'] -cne 'nil')) "$edge pre: the surface curse the night's opening gave is on the hero ($derived $granted)"
            }
            $pre = "reset new $room --preset P2 ($derived, encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name']) history[1]=$($v['CurrentRun.RoomHistory[1].Name']) " +
                "depth=$($v['CurrentRun.RunDepthCache'])/$($v['CurrentRun.BiomeDepthCache']) EnteredBiomes=$($v['CurrentRun.EnteredBiomes']) $granted); $(if ($fields) { "cages $($clear.cages) opened by env clear" } else { 'reward written Apollo boon; env clear' }); seat 1 took $pick; exits unlocked"
            ExitAndRead $edge $room $pre
        }
    }
} finally {
    Save-Rows
}
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
