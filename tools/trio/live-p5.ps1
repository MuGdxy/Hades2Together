# D047 P5 live readbacks on the resident trio: enemy targets, per-seat use,
# presentation freeze, frame-all camera (docs/seat-context.md §11).
# Run inside the lock (reload of this checkout, reset safe first):
#   .\tools\h2t.ps1 trio run --owner p5use --expect 25m --wait 1800 --cmd "& .\tools\trio\live-p5.ps1 -Out <dir>"
#
# Every test is "pre-state (CLI) -> one action -> post-state readback" (D035);
# waits poll state with a timeout (D053); guest presentation is read back on
# both guests (docs/testing.md rule 9).
#   A  aggro    pre: F_Combat01, env keep-one, god lock; strike <seat> 1;
#               action: the enemy's own AI decides N times; post: share of
#               decisions that targeted the striker (80/20), then the other seat strikes: flips
#   C  camera   pre: seat 2 teleported 200 from seat 1; action: seat 2 teleported 2000 away (trio teleport);
#               post: both seat windows' cameras hold both seats (ids, fits, zoom); the server window has none (D078)
#   P  D062     pre: loot MaxHealthDrop|WeaponUpgrade + enter + env clear; action: use <seat> <id> (+ reward choose for the
#               hammer share, D078: no retail menu on the server); post: the seat's own grant, the object stays until
#               the other seat took its own
#   O  ship room: reset new O_Combat01 -> env clear (wheel stages) -> claim -> exit vote -> next room, guests follow
#   X  NPC, Fields cage, ship's wheel (vote): reset new I_PostBoss01 / H_Combat01 / O_Combat01; use <seat> <object>
#   W  world    pre: reset new I_PostBoss01; action: use <seat> <object>; post: retail use
#               record, ran as that seat, the other seat frozen during the presentation
param([string]$Out = "$env:TEMP\h2t-p5-live", [string]$Label = 'p5use', [string[]]$Only = @())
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
# The game rewrites status.txt several times a second and a read can catch it
# half written: a row that should be there is read again for up to 2 s.
function Lines([string]$Head) {
    $deadline = (Get-Date).AddSeconds(2)
    do {
        $rows = @((ServerStatus) -split "`n" | Where-Object { $_ -cmatch "\A$Head " })
        if ($rows.Count) { return $rows }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    return @()
}
function Line([string]$Head) { return @(Lines $Head)[0] }
function Fingerprint { $t = SharedRead "$trioRoot\server\profile\Hades2Together\dual-fingerprint.txt"; return [ordered]@{ enemies = Field $t 'enemies'; room = Field $t 'room'; wheel = Field $t 'wheel'; encounter = Field $t 'encounter' } }
function UseCount([string]$Object) {
    $path = "GameState.UseRecord.$Object"
    $v = (Trio @('state', 'get', $path)).values.$path
    if ("$v" -cmatch '\A\d+\z') { return [int]$v } else { return 0 }
}
function GuestText([int]$Seat) { SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" }
function GuestLine([int]$Seat, [string]$Head) { return @((GuestText $Seat) -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0] }
function GuestView([int]$Seat) {
    $p = GuestLine $Seat 'puppets'
    $v = GuestLine $Seat 'viewGuard'
    return [ordered]@{ puppets = [int](Field $p 'count'); errors = [int](Field $v 'errors') }
}
function CheckGuests([string]$Tag) {
    foreach ($seat in 1, 2) {
        $v = GuestView $seat
        $delta = $v.errors - $script:guestErrors0[$seat]
        Note "guest $seat view $Tag`: puppets=$($v.puppets) viewGuardErrors+$delta"
        if ($v.puppets -le 0) { Fail "$Tag`: guest $seat draws no puppet" }
        if ($delta -ne 0) { Fail "$Tag`: guest $seat viewGuard errors +$delta" }
    }
}
function Want([string]$Section) { return $Only.Count -eq 0 -or $Only -ccontains $Section }
# Polls $Probe (a scriptblock returning $true when done) every 200 ms up to $Seconds; returns whether it held.
function Until([scriptblock]$Probe, [double]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 200 } while ((Get-Date) -lt $deadline)
    return [bool](& $Probe)
}
function HeroRow([int]$Seat) {
    $rows = Rows (Trio @('seatctx', 'integrity'))
    if ($Seat -eq 1) { return @($rows | Where-Object { $_ -cmatch '\Astock seat1 ' })[0] }
    return @($rows | Where-Object { $_ -cmatch "\Aseat$Seat " })[0]
}
function MaxHp([string]$Row) { if ($Row -cmatch 'hp=\S+/(\d+)') { return [int]$Matches[1] } }
function TraitCount([string]$Row) { $t = Field $Row 'traits'; if (!$t -or $t -ceq 'none') { return 0 } else { return @($t -split ',').Count } }
function EnterRoom([string]$Map) {
    $null = Trio @('enter', $Map)
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('godkeep', 'on')
    $script:guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }

    if ((Want 'A') -or (Want 'C')) {
        # ---- A: enemy target choice (80/20) -----------------------------------------
        Note "`n## A enemy targets`npre: enter F_Combat01, god lock, env keep-one (one enemy)"
        EnterRoom 'F_Combat01'
        if (!(Until { [int]((Fingerprint).enemies) -gt 0 } 20)) { Fail 'A pre: no enemy spawned in 20 s' }
        $kept = Trio @('env', 'keep-one')
        $enemy = "$($kept.kept)"
        Note "A pre: kept enemy $enemy ($($kept.name)); fingerprint enemies=$((Fingerprint).enemies)"
        # N = 50: with p = 0.80 a share below 0.60 has probability < 0.001 (N = 20 gave ~1% per
        # phase: run 19 read 11/20 = 0.55 from the rule itself, attacker=11 other=9).
        $N = 50
        foreach ($phase in @(@{ striker = 2; other = 1 }, @{ striker = 1; other = 2 })) {
            $s = $phase.striker
            $hit = Trio @('strike', "$s", '1')
            Note "A seat $s strikes: $($hit.result)"
            $null = Trio @('aggro', 'clear')
            $done = Until { $row = Line "aggroEnemy id=$enemy"; [int](Field $row 'decisions') -ge $N } 300
            $row = Line "aggroEnemy id=$enemy"
            Note "A after seat $s struck: $row"
            if (!$done) { Fail "A seat $s`: the enemy made fewer than $N decisions in 300 s ($row)" }
            $targeted = Field $row 'targeted'
            $mine = if ($targeted -cmatch "(?:\A|,)$s`:(\d+)") { [int]$Matches[1] } else { 0 }
            $all = 0; foreach ($m in [regex]::Matches($targeted, ':(\d+)')) { $all += [int]$m.Groups[1].Value }
            $share = if ($all) { $mine / $all } else { 0 }
            Note ("A seat {0} share of the enemy's targets after seat {0} struck last: {1}/{2} = {3:N2} (rule p=0.80; accept >= 0.60) last={4}" -f $s, $mine, $all, $share, (Field $row 'last'))
            if ((Field $row 'last') -cne "$s") { Fail "A: last attacker reads $(Field $row 'last'), expected $s" }
            if ($share -lt 0.6) { Fail "A seat $s`: share $share below 0.60" }
        }
        Note "A rule line: $(Line 'aggro')"
        CheckGuests 'A'

        # ---- C: frame-all camera ---------------------------------------------------
        Note "`n## C frame-all camera`npre: seat 2 teleported 200 from seat 1 (trio teleport, testing.md rule 8); action: seat 2 teleported 2000 from seat 1"
        $null = Trio @('teleport', '2', 'near', 'seat:1', '200')
        $near = $null
        $null = Until { $script:near = Trio @('camera'); [int](((Field $script:near.guest1 'spread') -split ',')[0]) -le 150 } 8
        Note "C pre: $($script:near | ConvertTo-Json -Compress)"
        $tp = Trio @('teleport', '2', 'near', 'seat:1', '2000')
        Note "C action: $($tp | ConvertTo-Json -Compress)"
        # Every seat window: both seats' units, spread ~1000 each side of the centre, zoomed out from the room's zoom, both inside
        # (the server window runs no camera, D078).
        $windowsOk = {
            $c = Trio @('camera')
            $script:after = $c
            $all = $true
            foreach ($window in 'guest1', 'guest2') {
                $row = $c.$window
                $spread = [int](((Field $row 'spread') -split ',')[0])
                if ((Field $row 'mode') -cne 'frame' -or @((Field $row 'ids') -split ',').Count -ne 2 -or (Field $row 'fits') -cne 'true' -or
                    $spread -lt 900 -or [double](Field $row 'fraction') -ge [double](Field $row 'base')) { $all = $false }
            }
            $all
        }
        $ok = Until $windowsOk 10
        Note "C after: $($script:after | ConvertTo-Json -Compress)"
        if (!$ok) { Fail "C: not every window frames both seats zoomed out after the 2000 separation" }
        CheckGuests 'C'
    }

    if (Want 'P') {
        # ---- P: D062 non-boon room rewards, one per seat ----------------------------------
        foreach ($case in @(@{ reward = 'MaxHealthDrop'; map = 'F_Combat02' }, @{ reward = 'WeaponUpgrade'; map = 'F_Combat03' })) {
            $name = $case.reward
            Note "`n## P $name one per seat`npre: loot $name + enter $($case.map), env clear (reward on the floor)"
            $null = Trio @('loot', $name)
            EnterRoom $case.map
            $null = Trio @('env', 'clear')
            $id = (Trio @('wait', 'reward', '--timeout', '30')).value
            $pre1, $pre2 = (HeroRow 1), (HeroRow 2)
            foreach ($seat in 1, 2) {
                $obj = if ($seat -eq 1) { $id } else {
                    # The object the next seat takes: the same one (consumable) or retail's copy (loot).
                    $share = @(Lines 'share' | Where-Object { $_ -cmatch "kind=$name " })[0]
                    Field $share 'object'
                }
                $r = Trio @('use', "$seat", "$obj")
                Note "P $name seat $seat use: $($r.header)"
                if ($name -ceq 'WeaponUpgrade') {
                    $null = Trio @('wait', 'menu', "$seat", '--timeout', '10')
                    $list = Trio @('reward', 'list', "$seat")
                    $opt = @((Rows $list) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })[0]
                    $null = Trio @('reward', 'choose', "$seat", $opt)
                    $done = Until { (TraitCount (HeroRow $seat)) -gt (TraitCount $(if ($seat -eq 1) { $pre1 } else { $pre2 })) } 10
                } else {
                    $done = Until { (MaxHp (HeroRow $seat)) -gt (MaxHp $(if ($seat -eq 1) { $pre1 } else { $pre2 })) } 10
                }
                $share = @(Lines 'share' | Where-Object { $_ -cmatch "kind=$name " })[0]
                $h1, $h2 = (HeroRow 1), (HeroRow 2)
                Note "P $name after seat $seat`: $share | seat1 $h1 | seat2 $h2"
                if (!$done) { Fail "P $name`: seat $seat got nothing" }
                if ($seat -eq 1) {
                    if ($name -ceq 'MaxHealthDrop' -and (MaxHp $h2) -ne (MaxHp $pre2)) { Fail "P $name`: seat 2 changed with seat 1's take" }
                    if ((Field $share 'stands') -cne 'true') { Fail "P $name`: nothing left for seat 2 after seat 1 ($share)" }
                    $door = Trio @('wait', 'door=unlocked', '--timeout', '15')
                    Note "P $name first take unlocks the exits: $($door | ConvertTo-Json -Compress)"
                    CheckGuests "P $name seat 1"
                } else {
                    if ((Field $share 'taken') -cne '1,2') { Fail "P $name`: taken reads $(Field $share 'taken')" }
                    $gone = Until { (Field (@(Lines 'share' | Where-Object { $_ -cmatch "kind=$name " })[0]) 'stands') -ceq 'false' } 10
                    if (!$gone) { Fail "P $name`: the object stayed after the last seat took its own" }
                    $again = $null
                    try { $again = Trio @('use', '2', "$obj") } catch { $again = "$_" }
                    Note "P $name seat 2 again: $again"
                }
            }
            CheckGuests "P $name"
        }
    }

    if (Want 'W') {
        # ---- W: retail world objects in the user's context ---------------------------------
        Note "`n## W world objects`npre: reset new I_PostBoss01 (bed, mirror, Zagreus)"
        # Pre-state excludes the room-start story line (testing.md rule 2): Hecate's first appearance
        # (HecateBossFirstAppearance) would play as the representative's dialogue and block seat 1 (D063).
        $null = Trio @('reset', 'new', 'I_PostBoss01', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
        $talk = Line 'talkCurrent'
        if ($talk) { Fail "pre-state: a dialogue plays at room start ($talk)" }
        $null = Trio @('god', 'all', 'lock')
        $list = Trio @('use', 'list', '2')
        Note "W objects: $((Rows $list) -join ' | ')"
        foreach ($case in @(@{ seat = 2; object = 'DreamBed01' }, @{ seat = 1; object = 'NightMirror01' })) {
            $seat, $object = $case.seat, $case.object
            $use0 = UseCount $object
            $r = Trio @('use', "$seat", $object)
            Note "W $object seat $seat`: $($r.header)"
            $frozen = Until { (Field (Line 'use') 'frozen') -ceq 'true' } 5
            $useRow = "$(Line 'use') | $(Line 'seatInputBlock')"
            # Every seat's window stops its local hero on the block (snap2 blk -> ownSeat pausedBy).
            $paused = Until { (Field (GuestLine 1 'ownSeat') 'pausedBy') -ceq 'blocked' -and (Field (GuestLine 2 'ownSeat') 'pausedBy') -ceq 'blocked' } 5
            $g1, $g2 = (GuestLine 1 'ownSeat'), (GuestLine 2 'ownSeat')
            if ($frozen -and !$paused) { Fail "W $object`: the guests did not pause on the block (guest1 $(Field $g1 'pausedBy'), guest2 $(Field $g2 'pausedBy'))" }
            Note "W $object during: $useRow | guest1 pausedBy=$(Field $g1 'pausedBy') | guest2 pausedBy=$(Field $g2 'pausedBy')"
            $task = @(Lines 'useTask' | Where-Object { $_ -cmatch "seat=$seat kind=object name=$object " } | Select-Object -Last 1)[0]
            $use1 = UseCount $object
            Note "W $object task: $task; UseRecord $use0 -> $use1"
            if ($use1 -ne $use0 + 1) { Fail "W $object`: retail RecordUse did not run" }
            if ($task -cmatch 'ok=false') { Fail "W $object`: the retail use failed ($task)" }
            if ($frozen -and (Field $useRow 'by') -cnotmatch "\A$seat`:") { Fail "W $object`: frozen by another seat ($useRow)" }
            $null = Until { (Field (Line 'use') 'frozen') -ceq 'false' } 30
        }
        CheckGuests 'W'
    }

    if (Want 'X') {
        # ---- X: NPC, Fields cage, ship's wheel (D061-1 vote) ----------------------------
        function UseRow([int]$Seat, [string]$Pattern) {
            return @((Rows (Trio @('use', 'list', "$Seat"))) | Where-Object { $_ -cmatch $Pattern })[0]
        }
        function TaskDone([int]$Seat, [string]$Kind, [string]$Name) {
            $row = $null
            $null = Until { $script:taskRow = @(Lines 'useTask' | Where-Object { $_ -cmatch "seat=$Seat kind=$Kind name=$Name " } | Select-Object -Last 1)[0]; [bool]$script:taskRow } 10
            return $script:taskRow
        }

        Note "`n## X1 NPC`npre: reset new I_PostBoss01, both seats teleported to the NPC (D066 gathers for a main story line); action: use 1 NPC_Zagreus_Past_01"
        # Pre-state excludes the room-start story line (testing.md rule 2): Hecate's first appearance
        # (HecateBossFirstAppearance) would play as the representative's dialogue and block seat 1 (D063).
        $null = Trio @('reset', 'new', 'I_PostBoss01', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
        $talk = Line 'talkCurrent'
        if ($talk) { Fail "pre-state: a dialogue plays at room start ($talk)" }
        $null = Trio @('god', 'all', 'lock')
        # ZagreusPastFirstMeeting is a main story line: D066 gathers the team at the NPC first;
        # the pre-state puts both seats there (trio teleport, testing.md rule 8).
        $null = Trio @('teleport', '1', 'near', 'NPC_Zagreus_Past_01', '150')
        $null = Trio @('teleport', '2', 'near', 'NPC_Zagreus_Past_01', '150')
        $r = Trio @('use', '1', 'NPC_Zagreus_Past_01')
        Note "X1 use: $($r.header)"
        # Dialog phase 2 (D075/D078): the seat's line is a shared dialogue (talkCurrent, main
        # story), its local call (talkLocal state=open) or the D066 gathering (talkGather active).
        $script:talkRow = $null
        $started = Until { $script:talkRow = @((Lines 'talkCurrent') + @(Lines 'talkLocal' | Where-Object { $_ -cmatch ' seat=1 .*state=open' }) + @(Lines 'talkGather' | Where-Object { $_ -cmatch 'active=true' }) | Where-Object { $_ })[0]; [bool]$script:talkRow } 10
        $task = TaskDone 1 'npc' 'NPC_Zagreus_Past_01'
        Note "X1 dialogue: $($script:talkRow) | task: $task"
        if (!$started) { Fail "X1: no dialogue started after seat 1 used the NPC" }
        if ($task -cmatch 'ok=false') { Fail "X1: the retail UseNPC failed ($task)" }
        CheckGuests 'X1'

        Note "`n## X2 Fields cage`npre: reset new H_Combat01 (cage rewards, built as through its door); action: use 2 <cage>"
        $null = Trio @('reset', 'new', 'H_Combat01')
        $null = Trio @('god', 'all', 'lock')
        $cage = UseRow 2 'handler=StartFieldsEncounter'
        Note "X2 cage: $cage"
        if (!$cage) { Fail 'X2: no useable cage (StartFieldsEncounter) in H_Combat01' } else {
            $cageId = Field $cage 'id'
            $enemies0 = [int]((Fingerprint).enemies)
            $r = Trio @('use', '2', "$cageId")
            Note "X2 use: $($r.header)"
            $started = Until { [int]((Fingerprint).enemies) -gt $enemies0 } 20
            $task = TaskDone 2 'object' '\S+'
            Note "X2 after: enemies $enemies0 -> $((Fingerprint).enemies) | task: $task"
            if (!$started) { Fail "X2: the cage's encounter did not start (enemies stayed $enemies0)" }
            if ($task -cmatch 'ok=false') { Fail "X2: the retail StartFieldsEncounter failed ($task)" }
        }
        CheckGuests 'X2'

        Note "`n## X3 ship's wheel (D061-1)`npre: reset new O_Combat01, its first stage killed (env kill-all) until the next stage waits for the wheel; action: use 1 <wheel> (starts the cross-room vote), seat 2 confirms"
        $null = Trio @('reset', 'new', 'O_Combat01')
        $null = Trio @('god', 'all', 'lock')
        $waits = Until { if ((Fingerprint).wheel -cmatch '\A\d+\z') { $true } else { $null = Trio @('env', 'kill-all'); $false } } 40
        $wheel = UseRow 1 'kind=vote'
        Note "X3 pre: fingerprint wheel=$((Fingerprint).wheel) encounter=$((Fingerprint).encounter) | $wheel"
        if (!$waits -or !$wheel) { Fail 'X3: no stage of O_Combat01 waited for the ship wheel' } else {
            $wheelId = Field $wheel 'id'
            $prev = Field (Line 'exitLast') 'id'
            $enemies0 = [int]((Fingerprint).enemies)
            $r = Trio @('use', '1', "$wheelId")
            Note "X3 use: $($r.header)"
            if ($r.header -cnotmatch 'vote (started|joined)') { Fail "X3: the wheel did not start a vote ($($r.header))" }
            $null = Trio @('exit', '2', 'confirm')
            $decided = Until { (Field (Line 'exitLast') 'id') -cne $prev } 10
            $last = Line 'exitLast'
            $task = TaskDone 1 'vote' 'ShipsSteeringWheel\w*'
            $spawned = Until { [int]((Fingerprint).enemies) -gt $enemies0 } 20
            Note "X3 after: $last | task: $task | enemies $enemies0 -> $((Fingerprint).enemies) wheel=$((Fingerprint).wheel)"
            if (!$decided -or (Field $last 'initiator') -cne '1' -or (Field $last 'result') -cnotmatch '\A(go|timeout)\z') { Fail "X3: no go/timeout decision by seat 1's vote ($last)" }
            if (!$task -or $task -cmatch 'ok=false') { Fail "X3: the retail wheel use did not run as seat 1 ($task)" }
            if (!$spawned) { Fail 'X3: the wheel did not start the next stage (no new enemies)' }
        }
        CheckGuests 'X3'
    }

    if (Want 'O') {
        # ---- O: a ship room cleared through env clear (wheel stages), then left through its door --------
        Note "`n## O ship room`npre: reset new O_Combat01, env clear (kills, the ship wheel's stages through env wheel); seat 1 claims the reward (met); action: exit 1 start, exit 2 confirm"
        $null = Trio @('reset', 'new', 'O_Combat01')
        $null = Trio @('god', 'all', 'lock')
        $clear = Trio @('env', 'clear')
        Note "O env clear: $($clear | ConvertTo-Json -Compress)"
        if ([int]$clear.wheels -lt 1) { Fail "O: env clear used no ship wheel ($($clear | ConvertTo-Json -Compress))" }
        $id = (Trio @('wait', 'reward', '--timeout', '30')).value
        $row = @((Rows (Trio @('reward', 'list', '1'))) | Where-Object { $_ -cmatch "reward id=$id " })[0]
        $god = Field $row 'name'
        if ($row -cmatch 'type=boon') { $null = Trio @('met', $god) }
        Note "O reward: $row"
        if ($row -cmatch 'type=boon') { $null = Claim 1 @() @() } else { $null = Trio @('use', '1', "$id") }
        $null = Trio @('wait', 'door=unlocked', '--timeout', '20')
        $prev = Field (Line 'exitLast') 'id'
        $null = Trio @('exit', '1', 'start')
        $null = Trio @('exit', '2', 'confirm')
        $decided = Until { (Field (Line 'exitLast') 'id') -cne $prev } 10
        $arrived = Until { (Field (Line 'exitLast') 'arrived') -cnotin $null, '', 'none' } 60
        $last = Line 'exitLast'
        Note "O exit: $last"
        if (!$decided -or (Field $last 'result') -cnotmatch '\A(go|timeout)\z' -or !$arrived) { Fail "O: the exit vote did not take the seats out of the ship room ($last)" }
        $null = Trio @('wait', 'barrier=running', '--timeout', '60')
        $room = (Fingerprint).room
        $follow = Until { $g1 = GuestLine 1 'view'; $g2 = GuestLine 2 'view'; (Field $g1 'room') -ceq $room -and (Field $g2 'room') -ceq $room } 30
        Note "O arrived: server room=$room | guest1 $(GuestLine 1 'view') | guest2 $(GuestLine 2 'view')"
        if ($room -ceq 'O_Combat01' -or !$follow) { Fail "O: the guests did not follow into the next room ($room)" }
        CheckGuests 'O'
    }

    $null = Trio @('godkeep', 'off')
    $end = (Rows (Trio @('seatctx', 'status'))) -join "`n"
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    Note "end: $end"
    Note "hooks: $(Line 'hooks')"
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} catch {
    Fail "script error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall checks passed"
