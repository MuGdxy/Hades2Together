# Crossroads (hub) live readbacks on the resident trio (M0 G4, docs/milestone.md §8).
# Every section is pre-state (reset new Hub_* / checkpoint, CLI only) -> one
# action -> post-state read back on the server and both guests (D035/D038/D053,
# docs/testing.md rule 9: puppets drawn, viewGuard errors +0).
#   .\tools\h2t.ps1 trio run --owner hub --expect 20m --cmd "& .\tools\milestone\live-hub.ps1 -Out <dir> [-Only explore,...]"
# Output: <Out>\live.md, <Out>\readbacks.json, <Out>\videos.json, <Out>\files\ (status files at each step).
# -SerialTrace <dir>: the sections that call TraceStart after their pre-state (h5, h35) are traced
# for tools/research/serialcheck.py (D076) on the server and both guests, dumped to <dir>\<section>.
param([string]$Out = "$env:TEMP\h2t-hub", [string[]]$Only = @('explore'), [switch]$NoRecord, [switch]$Restart,
    [string]$SerialTrace = '')
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Out 'files') | Out-Null
. "$PSScriptRoot\live-common.ps1"
$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
$videos = New-Object Collections.Generic.List[object]
if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }
# -Restart: stop and start the three instances first, so no live state of another
# branch's code (hot reload keeps live objects, e.g. session slots) is left.
if ($Restart) {
    $null = Trio @('stop')
    $null = Trio @('start')
    $null = Trio @('reset', 'safe')
    Note "restarted the trio before the sections"
}

# A status file the game may be writing right now: shared read, retried for up to 2 s.
function ProfileFile([string]$Instance, [string]$Name) {
    $path = "$package\$Instance\profile\Hades2Together\$Name"
    if (!(Test-Path -LiteralPath $path)) { return '' }
    $until = [DateTime]::UtcNow.AddSeconds(2)
    while ($true) {
        try {
            $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
            try { return ((New-Object IO.StreamReader($stream)).ReadToEnd()).Trim() } finally { $stream.Dispose() }
        } catch { if ([DateTime]::UtcNow -ge $until) { throw } ; Start-Sleep -Milliseconds 50 }
    }
}
# Keeps the status files of this step for the report.
function Snap([string]$Tag) {
    foreach ($pair in @(@('server', 'status.txt'), @('server', 'dual-reset-status.txt'), @('server', 'dual-fingerprint.txt'),
            @('guest1', 'view-status.txt'), @('guest2', 'view-status.txt'), @('guest1', 'status.txt'), @('guest2', 'status.txt'))) {
        $text = ProfileFile $pair[0] $pair[1]
        [IO.File]::WriteAllText((Join-Path $Out "files\$Tag-$($pair[0])-$($pair[1])"), $text, $utf8)
    }
}
# A guest's view as it draws it (view-status.txt; docs/testing.md rule 9).
function GuestView([string]$Guest) {
    $lines = @((ProfileFile $Guest 'view-status.txt') -split "`r?`n")
    function Num([string]$Prefix, [string]$Name) {
        $line = @($lines | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0]
        if ($line -and $line -cmatch "(?:\A| )$Name=(-?[0-9.]+)") { return [double]$Matches[1] }
        return $null
    }
    return [ordered]@{ puppets = Num 'puppets count=' 'count'; errors = Num 'viewGuard ' 'errors'
        errNow = Num 'ownSeat ' 'errNow'; threshold = Num 'ownSeat ' 'threshold'
        room = (@($lines | Where-Object { $_ -cmatch '\Aview ' })[0]) }
}

function TraceStart([string]$Run) {
    if (!$SerialTrace) { return }
    $null = Trio @('serialtrace', 'on', "run=$Run")
    foreach ($s in 1, 2) { $null = Trio @('serialtrace', 'guest', "$s", 'on', "run=$Run") }
    $script:tracing = $Run
}
function TraceStop([string]$Label) {
    if (!$script:tracing) { return }
    $null = Trio @('serialtrace', 'dump', (Join-Path $SerialTrace $Label)) -Soft
    $null = Trio @('serialtrace', 'off') -Soft
    foreach ($s in 1, 2) { $null = Trio @('serialtrace', 'guest', "$s", 'off') -Soft }
    $script:tracing = $null
}

function Section([string]$Label, [scriptblock]$Body) {
    if ($Only -notcontains $Label -and $Only -notcontains 'all') { return }
    Note "`n# section $Label"
    $before = $script:failures.Count
    if (!$NoRecord) { $null = Trio @('record', 'start', "hub-$Label") -Soft }
    try { & $Body } catch { Note "**ERROR** $Label`: $($_.Exception.Message)"; $script:failures += "$Label error" }
    finally {
        TraceStop $Label
        if (!$NoRecord) {
            $stop = Trio @('record', 'stop') -Soft
            $videos.Add([ordered]@{ label = "hub-$Label"; ok = ($script:failures.Count -eq $before); stop = $stop })
            [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $videos.ToArray() -Depth 6), $utf8)
        }
    }
}

# ---- explore: what a reset into the hub gives on the three instances ---------------
Section 'explore' {
    Note "pre: cold boot; action: trio reset new Hub_Main --preset P1-pre --night F_Combat05"
    $r = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05') -Soft
    Snap 'explore-reset'
    Note "reset status: $(ProfileFile 'server' 'dual-reset-status.txt')"
    $null = Trio @('wait', 'map=Hub_Main', '--timeout', '30') -Soft
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60') -Soft
    $v = Read-State @('map', 'CurrentRun.Hero.IsDead', 'GameState.BiomeVisits.Hub', 'GameState.CompletedRunsCache',
        'CurrentRun.RoomHistory[1].Name', 'CurrentRun.RunDepthCache', 'CurrentRun.EndingRoomName', 'GameState.Resources.Money')
    foreach ($k in $v.Keys) { Note "  $k = $($v[$k])" }
    $g = Guests
    foreach ($k in $g.Keys) { Note "  $k $($g[$k])" }
    foreach ($guest in 'guest1', 'guest2') { Note "  $guest view $((GuestView $guest) | ConvertTo-Json -Compress)" }
    $saved = Trio @('checkpoint', 'save', 'hubMainP1pre') -Soft
    Note "checkpoint: $($saved.checkpoint)"
    # Can the seats move in the hub (StartDeathLoop waits for player input to hand back control)?
    $null = Trio @('input', '1', '1', '0', '0.8') -Soft
    $null = Trio @('input', '2', '-1', '0', '0.8') -Soft
    Snap 'explore-moved'
    foreach ($guest in 'guest1', 'guest2') { Note "  $guest view after input $((GuestView $guest) | ConvertTo-Json -Compress)" }
    $null = Trio @('reset', 'hubMainP1pre') -Soft
    Snap 'explore-restored'
    Note "restore status: $(ProfileFile 'server' 'dual-reset-status.txt')"
    $null = Trio @('reset', 'new', 'Hub_PreRun', '--preset', 'P1-pre', '--night', 'F_Combat05') -Soft
    Snap 'explore-prerun'
    Note "prerun status: $(ProfileFile 'server' 'dual-reset-status.txt')"
    $g = Guests
    foreach ($k in $g.Keys) { Note "  $k $($g[$k])" }
}

# The first status line with this prefix; polls (D053) while the file is being
# rewritten (a read can land on a partial file: live run 9 read no seat 1 line).
function StatusLine([string]$Profile, [string]$File, [string]$Prefix, [int]$Seconds = 5) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $line = @((ProfileFile $Profile $File) -split "`r?`n" | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0]
        if ($line) { return $line }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $until)
    return $null
}

# Server status lines (status.txt) by their first word.
function ServerLine([string]$Word) {
    return StatusLine 'server' 'status.txt' "$Word "
}
function Field([string]$Line, [string]$Name) { if ($Line -cmatch "(?:\A| )$Name=(\S+)") { return $Matches[1] }; return $null }
# A guest's local-mode and gate readback (view-status.txt).
function GuestLocal([string]$Guest) {
    $lines = @((ProfileFile $Guest 'view-status.txt') -split "`r?`n")
    $hub = @($lines | Where-Object { $_.StartsWith('hubLocal ', [StringComparison]::Ordinal) })[0]
    $mode = @($lines | Where-Object { $_.StartsWith('gateMode ', [StringComparison]::Ordinal) })[0]
    $platform = @($lines | Where-Object { $_.StartsWith('gatePlatform ', [StringComparison]::Ordinal) })[0]
    $persist = @($lines | Where-Object { $_.StartsWith('gatePersist ', [StringComparison]::Ordinal) })[0]
    $enemies = @($lines | Where-Object { $_.StartsWith('registry ActiveEnemies ', [StringComparison]::Ordinal) })[0]
    return [ordered]@{ mode = Field $hub 'mode'; installed = Field $hub 'installed'; localHub = Field $hub 'localHub'; kind = Field $hub 'kind'
        entries = Field $hub 'entries'; lastEntry = Field $hub 'lastEntry'; flashback = Field $hub 'flashback'
        installs = Field $hub 'installs'; leaves = Field $hub 'leaves'; errors = Field $hub 'errors'; error = Field $hub 'error'
        gateMode = Field $mode 'mode'; localPassed = Field $mode 'localPassed'; platform = Field $platform 'total'; persist = Field $persist 'total'
        localUnits = Field $enemies 'count'; view = GuestView $Guest }
}
function LocalText($l) { return "mode=$($l.mode) map=$($l.localHub) kind=$($l.kind) installs=$($l.installs) entries=$($l.entries)/$($l.lastEntry) flashback=$($l.flashback) leaves=$($l.leaves) gate=$($l.gateMode) passed=$($l.localPassed) localUnits=$($l.localUnits) platform=$($l.platform) persist=$($l.persist) err=$($l.errors)/$($l.error)" }

# ---- H2: puppet mode <-> local mode (docs/research/hub-local.md §2, §6 H2) ------------
Section 'h2' {
    Note "## H2a enter local mode`npre: a night room in puppet mode (reset new F_Combat05 --preset P1-pre); action: the server enters the hub (reset new Hub_Main --night F_Combat05: the retail death load); post: both guests install the hub state and run their own Hub_Main"
    $null = Trio @('reset', 'new', 'F_Combat05', '--preset', 'P1-pre')
    $null = Trio @('wait', 'guests=F_Combat05', '--timeout', '60')
    $pre = [ordered]@{ guest1 = GuestLocal 'guest1'; guest2 = GuestLocal 'guest2' }
    $r = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05') -Soft
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60') -Soft
    Snap 'h2-local'
    $server = ServerLine 'hubLocal'
    $post = [ordered]@{ guest1 = GuestLocal 'guest1'; guest2 = GuestLocal 'guest2' }
    $ok = @((Check ((Field $server 'mode') -ceq 'local' -and (Field $server 'map') -ceq 'Hub_Main') "H2a server hubLocal ($server)"))
    # D074: each seat's commit latency (sync point -> guest made the version visible) and peak bandwidth.
    $streams = @()
    foreach ($seat in 1, 2) {
        $line = StatusLine 'server' 'status.txt' "hubStream seat=$seat "
        $streams += "席$seat 提交延迟=$(Field $line 'lastCommitMs')ms 峰值=$(Field $line 'peak')B/s 预算=$(Field $line 'budget')B/s 已发=$(Field $line 'sent')B nack=$(Field $line 'nacks')"
        $ok += Check ($line -and (Field $line 'committed') -match '^\d+$' -and [int](Field $line 'peak') -le [int](Field $line 'budget') + 9000) "H2a seat $seat stream ($line)"
    }
    foreach ($guest in 'guest1', 'guest2') {
        $l = $post[$guest]
        $ok += Check ($l.mode -ceq 'local' -and $l.localHub -ceq 'Hub_Main' -and $l.kind -ceq 'entry' -and $l.gateMode -ceq 'local') "H2a $guest local Hub_Main ($(LocalText $l))"
        # gatePlatform/gatePersist count the refusals: every platform and save call the local Crossroads made was stopped at the gate (D040 1-2).
        Note "info H2a $guest platform calls refused $($pre[$guest].platform)->$($l.platform), saves refused $($pre[$guest].persist)->$($l.persist)"
        $ok += Check ([int]$l.errors -eq 0) "H2a $guest no local-mode error ($($l.error))"
    }
    Row 'H2a 进本地' "夜房间 F_Combat05（木偶模式），两访客跟随" 'trio reset new Hub_Main --preset P1-pre --night F_Combat05（权威按原版死亡载入 Hub）' ("服务器 $server；$($streams -join '；')；G1 $(LocalText $post.guest1)；G2 $(LocalText $post.guest2)") (@($ok) -notcontains $false)

    Note "## H2b back to puppet mode`npre: H2a post-state; action: the server leaves the hub (reset new F_Combat01); post: both guests leave local mode and follow"
    $r = Trio @('reset', 'new', 'F_Combat01', '--preset', 'P1-pre') -Soft
    $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '60') -Soft
    Snap 'h2-view'
    $back = [ordered]@{ guest1 = GuestLocal 'guest1'; guest2 = GuestLocal 'guest2' }
    $g = Guests
    $ok = @()
    foreach ($guest in 'guest1', 'guest2') {
        $l = $back[$guest]
        $ok += Check ($l.mode -ceq 'view' -and $l.gateMode -ceq 'view' -and [int]$l.leaves -ge 1) "H2b $guest back in puppet mode ($(LocalText $l))"
        $ok += Check ($l.view.puppets -gt 0) "H2b $guest draws puppets again ($($l.view.puppets))"
    }
    $ok += Check ($g.guest1 -cmatch 'room=F_Combat01/F_Combat01' -and $g.guest2 -cmatch 'room=F_Combat01/F_Combat01') "H2b both guests followed ($($g.guest1); $($g.guest2))"
    Row 'H2b 回木偶' 'H2a 的后态（两访客本地 Hub_Main）' 'trio reset new F_Combat01（权威离开 Hub）' ("G1 $(LocalText $back.guest1) puppets=$($back.guest1.view.puppets)；G2 $(LocalText $back.guest2) puppets=$($back.guest2.view.puppets)；$($g.guest1)；$($g.guest2)") (@($ok) -notcontains $false)
}

# A guest's hubCheck counters (view-status.txt) and the server's line for its seat.
function CheckState([int]$Seat) {
    $guest = "guest$Seat"
    # Polled reads (a file being rewritten can miss a line; live run 15: "seat 1 world untouched ()" passed on an empty line).
    $line = StatusLine $guest 'view-status.txt' 'hubCheck '
    $server = StatusLine 'server' 'status.txt' "hubCheck seat=$Seat "
    return [ordered]@{ checks = [int](Field $line 'checks'); reinstalls = [int](Field $line 'reinstalls')
        mismatches = [int](Field $server 'mismatches'); personal = [int](Field $server 'personal'); world = [int](Field $server 'world')
        serverLine = $server; guestLine = $line }
}
# Polls (D053, no fixed sleep) until $Condition on CheckState of $Seat holds; returns the last state.
function WaitCheck([int]$Seat, [scriptblock]$Condition, [int]$Seconds = 30) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    # A read with either line missing (a status file being rewritten) is not a state: read again.
    do { $c = CheckState $Seat; if ($c.serverLine -and $c.guestLine -and (& $Condition $c)) { return $c }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    return $c
}

# ---- H2.5: fixed-frame sync check (D069-3, docs/research/hub-local.md §3.1, §6 H2.5) ----
Section 'h25' {
    Note "## H2.5 pre-state: both guests local in Hub_Main (reset new Hub_Main --preset P1-pre --night F_Combat05)"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    # The authority decides the hub load's random world values before the entry commit
    # (NextBiomeStateName, hack/hub_mode.lua ENTRY_DECISIONS), so the world part must be
    # consistent from the first check: no world repair at all. Personal differences are
    # this seat's own local play (voice lines, its next start point): it goes up before each check (H4).
    $c1 = WaitCheck 1 { param($c) $c.checks -ge 4 } 60
    $c2 = WaitCheck 2 { param($c) $c.checks -ge 4 } 60
    $w1, $w2 = $c1.world, $c2.world
    $c1b = WaitCheck 1 { param($c) $c.checks -ge $c1.checks + 2 } 30
    $c2b = WaitCheck 2 { param($c) $c.checks -ge $c2.checks + 2 } 30
    $decided = Field (StatusLine 'server' 'status.txt' 'hubLocal ') 'lastDecided'
    $ok = @((Check ($w1 -eq 0 -and $w2 -eq 0) "H2.5a no world repair after the install (seat 1 world=$w1, seat 2 world=$w2; authority decided=$decided)"),
        (Check ($c1b.world -eq 0 -and $c2b.world -eq 0) "H2.5a the world part stays consistent ($($c1b.serverLine); $($c2b.serverLine))"),
        (Check ($c1b.personal -eq 0 -and $c2b.personal -eq 0) "H2.5a the personal part is consistent: local play went up first (H4)"))
    Row 'H2.5a 检验一致（世界）' '两访客本地 Hub_Main（刚装入）' '固定帧检验（每 100 tick 与装入后各一次）' ("席1 检验 $($c1b.checks) 次、世界修复 $($c1b.world) 次；席2 检验 $($c2b.checks) 次、世界修复 $($c2b.world) 次（权威装入前决定的随机世界值 $decided）；个人分区差异（本席本地游玩，H4 上传后修复）：席1 $(Field $c1b.serverLine 'diffSeen')；席2 $(Field $c2b.serverLine 'diffSeen')") (@($ok) -notcontains $false)

    Note "## H2.5b the authority's copy of seat 1's partition diverges: detected, named, repaired from the authority"
    # The seat's own writes go up before its check (H4), so a divergence is made on the
    # authority's side: perseat's partition-aware state set writes seat 1's partition only.
    $b1, $b2 = (CheckState 1), (CheckState 2)
    $r = Trio @('state', 'set', '--seat', '1', 'GameState.Resources.MetaCurrency=1')
    $c1 = WaitCheck 1 { param($c) $c.personal -gt $b1.personal -and $c.reinstalls -gt $b1.reinstalls } 30
    $after = WaitCheck 1 { param($c) $c.checks -ge $c1.checks + 1 } 30
    $c2 = CheckState 2
    $g1 = Trio @('hub', 'get', '1', 'Resources.MetaCurrency')
    $ok = @((Check ((Field $c1.serverLine 'diff') -cmatch 'P\.GameState\.Resources' -and $c1.personal -eq $b1.personal + 1) "H2.5b seat 1 check names P.GameState.Resources once ($($c1.serverLine))"),
        (Check ($c1.reinstalls -eq $b1.reinstalls + 1) "H2.5b seat 1 personal part reinstalled ($($c1.guestLine))"),
        (Check ("$($g1.reply)" -cmatch 'value=1\b') "H2.5b guest 1 holds the authority's value ($($g1.reply))"),
        (Check ($after.personal -eq $c1.personal) "H2.5b seat 1 consistent at the next check ($($after.serverLine))"),
        (Check ($c2.personal -eq $b2.personal -and $c2.reinstalls -eq $b2.reinstalls) "H2.5b seat 2 untouched ($($c2.serverLine))"))
    Row 'H2.5b 权威端个人分区不一致' "两访客本地 Hub_Main；trio state set --seat 1 GameState.Resources.MetaCurrency=1（只改权威保存的席1 分区）" '下一次固定帧检验' ("席1 差异键 $(Field $c1.serverLine 'diff')、个人修复 $($b1.reinstalls)->$($c1.reinstalls)、访客读回 $($g1.reply)、下一次检验一致；席2 不受影响") (@($ok) -notcontains $false)

    Note "## H2.5c world corruption on seat 2"
    $b1, $b2 = (CheckState 1), (CheckState 2)
    $r = Trio @('hub', 'corrupt', '2', 'ShrineUpgrades.EnemyDamageShrineUpgrade', '3')
    $c2 = WaitCheck 2 { param($c) $c.reinstalls -gt $b2.reinstalls -and $c.checks -gt $b2.checks + 1 }
    $c1 = CheckState 1
    $ok = @((Check ($c2.world -eq $b2.world + 1 -and $c2.reinstalls -eq $b2.reinstalls + 1) "H2.5c seat 2 world mismatch found and reinstalled ($($c2.serverLine); $($c2.guestLine))"),
        (Check ($c1.serverLine -and $c1.world -eq $b1.world) "H2.5c seat 1 world untouched ($($c1.serverLine))"))
    $after = WaitCheck 2 { param($c) $c.checks -ge $c2.checks + 1 }
    $ok += Check ($after.world -eq $c2.world) "H2.5c seat 2 world consistent at the next check ($($after.serverLine))"
    Row 'H2.5c 世界分区注入' "两访客本地 Hub_Main；trio hub corrupt 2 ShrineUpgrades.EnemyDamageShrineUpgrade 3（誓约，不可交换世界键）（$($r.reply)）" '下一次固定帧检验' ("席2 世界不一致 $($b2.world)->$($c2.world)、重装 $($b2.reinstalls)->$($c2.reinstalls)（只换世界分区）、下一次检验世界一致；席1 世界不一致 $($c1.world) 不变") (@($ok) -notcontains $false)
}

# A guest's hubPeers line (view-status.txt): the peers it was sent and the puppets it draws.
function PeerState([string]$Guest) {
    $line = @((ProfileFile $Guest 'view-status.txt') -split "`r?`n" | Where-Object { $_.StartsWith('hubPeers ', [StringComparison]::Ordinal) })[0]
    $hub = @((ProfileFile $Guest 'view-status.txt') -split "`r?`n" | Where-Object { $_.StartsWith('hubLocal ', [StringComparison]::Ordinal) })[0]
    return [ordered]@{ line = $line; drawn = [int](Field $line 'drawn'); puppets = Field $line 'puppets'; localHub = Field $hub 'localHub' }
}
function WaitPeer([string]$Guest, [scriptblock]$Condition, [int]$Seconds = 20) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do { $s = PeerState $Guest; if (& $Condition $s) { return $s }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    return $s
}
# Seat 1's position as the server last got it (hubPositions line).
function ServerPos([int]$Seat) {
    $line = ServerLine 'hubPositions'
    if ($line -cmatch "(?:\A| )$Seat`:(\w+):(-?\d+),(-?\d+)") { return [ordered]@{ map = $Matches[1]; x = [int]$Matches[2]; y = [int]$Matches[3]; line = $line } }
    return [ordered]@{ map = $null; line = $line }
}

# ---- H4: personal changes go up (the seat uplink; docs/research/hub-local.md §3, §6 H4) ----
function UplinkLine([int]$Seat) { return StatusLine 'server' 'status.txt' "seatUplink seat=$Seat " }
function SeatValue([int]$Seat, [string]$Path) {
    $r = Trio @('state', 'get', '--seat', "$Seat", $Path)
    return "$($r.values.$Path)"
}
Section 'h4' {
    Note "## H4 pre-state: both guests local in Hub_Main (reset new Hub_Main --preset P1-pre --night F_Combat05)"
    # The authority's check counters last across sections (live run 13): H4 reads its own increments.
    $p1, $p2 = (CheckState 1).personal, (CheckState 2).personal
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $c1 = WaitCheck 1 { param($c) $c.checks -ge 3 } 60
    $c2 = WaitCheck 2 { param($c) $c.checks -ge 3 } 60

    Note "## H4a the stock hub load's own personal writes (voice lines, start point) went up"
    $u1, $u2 = (UplinkLine 1), (UplinkLine 2)
    $ok = @((Check ([int](Field $u1 'commits') -ge 1 -and [int](Field $u1 'rejected') -eq 0) "H4a seat 1 uploaded ($u1)"),
        (Check ([int](Field $u2 'commits') -ge 1 -and [int](Field $u2 'rejected') -eq 0) "H4a seat 2 uploaded ($u2)"),
        (Check ($c1.personal -eq $p1 -and $c2.personal -eq $p2) "H4a no new personal mismatch in any check since the reset (seat 1 $p1 -> $($c1.personal), seat 2 $p2 -> $($c2.personal); $($c1.serverLine); $($c2.serverLine))"))
    Row 'H4a 本地载入的个人写入上传' '两访客刚装入本地 Hub_Main' '原版 Hub 载入（回营演出的语音记录、出生点）在各自进程里写个人分区' ("席1 $(Field $u1 'commits') 个版本、写入 $(Field $u1 'applied') 项、拒收 $(Field $u1 'rejected')；席2 $(Field $u2 'commits') 个版本、写入 $(Field $u2 'applied') 项；两席检验个人不一致新增 $($c1.personal - $p1)/$($c2.personal - $p2)（第 10 轮未上传时每席 5 次）") (@($ok) -notcontains $false)

    Note "## H4b a local personal write on seat 1 reaches only seat 1's partition on the authority"
    $before1, $before2 = (SeatValue 1 'GameState.Resources.MetaCurrency'), (SeatValue 2 'GameState.Resources.MetaCurrency')
    $b1 = CheckState 1
    $commits = [int](Field (UplinkLine 1) 'commits')
    $r = Trio @('hub', 'corrupt', '1', 'Resources.MetaCurrency', '77')
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $u1 = UplinkLine 1; if ([int](Field $u1 'commits') -gt $commits) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $after1, $after2 = (SeatValue 1 'GameState.Resources.MetaCurrency'), (SeatValue 2 'GameState.Resources.MetaCurrency')
    $c1 = WaitCheck 1 { param($c) $c.checks -ge $b1.checks + 1 } 30
    $ok = @((Check ([int](Field $u1 'commits') -eq $commits + 1) "H4b seat 1 one more version ($u1)"),
        (Check ($after1 -ceq '77') "H4b authority: seat 1's MetaCurrency $before1 -> $after1"),
        (Check ($after2 -ceq $before2) "H4b authority: seat 2's MetaCurrency unchanged ($before2 -> $after2)"),
        (Check ($c1.personal -eq $b1.personal) "H4b seat 1's next check: no personal mismatch ($($c1.serverLine))"))
    Row 'H4b 本地个人写入上传' "两访客本地 Hub_Main；席1 本地写 Resources.MetaCurrency=77（trio hub corrupt，代替一次本地购买）（$($r.reply)）" '下一个检验时隙先上传增量、等回执再检验' ("权威席1 MetaCurrency $before1 -> $after1、席2 $before2 -> $after2；$u1；席1 下一次检验个人一致") (@($ok) -notcontains $false)
}

# ---- H3.5: the merge sync point (D072; docs/research/hub-local.md §4.1, §6 H3.5) ----
function GuestLine([int]$Seat, [string]$Prefix) { return StatusLine "guest$Seat" 'view-status.txt' $Prefix }
function NumOrZero($v) { if ("$v" -match '\A-?[0-9.]+\z') { return [double]"$v" }; return 0 }
Section 'h35' {
    Note "## H3.5 pre-state: both guests local in Hub_Main; seat 1 goes to Hub_PreRun; apart, both add to a commutative world key"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = WaitCheck 1 { param($c) $c.checks -ge 2 } 60
    $null = WaitCheck 2 { param($c) $c.checks -ge 2 } 60
    $sw = Trio @('hub', 'switch', '1', 'Hub_PreRun')
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $pos = ServerLine 'hubPositions'; if ($pos -cmatch '(\A| )1:Hub_PreRun:') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    # ... and guest 1's own Hub_PreRun is loaded (its doors set up): the way back needs its door
    # (serialcheck final run: the switch back found no door to Hub_Main yet)
    $null = WaitPeer 'guest1' { param($s) $s.localHub -ceq 'Hub_PreRun' } 30
    $w0 = NumOrZero ((Trio @('state', 'get', 'GameState.Resources.MixerShadow')).values.'GameState.Resources.MixerShadow')
    $m1, $m2 = (Field (GuestLine 1 'hubMerge ') 'merges'), (Field (GuestLine 2 'hubMerge ') 'merges')
    # Each guest adds to the value it holds now: seat 1's +2 can already have been reduced and
    # streamed to guest 2 before guest 2 writes (serialcheck hub run 3: guest 2 held 2, an
    # absolute write of 3 was an increment of +1, total 3).
    $l1 = NumOrZero ((Trio @('hub', 'get', '1', 'Resources.MixerShadow')).reply -replace '.*value=', '')
    $r1 = Trio @('hub', 'corrupt', '1', 'Resources.MixerShadow', "$($l1 + 2)")
    $l2 = NumOrZero ((Trio @('hub', 'get', '2', 'Resources.MixerShadow')).reply -replace '.*value=', '')
    $r2 = Trio @('hub', 'corrupt', '2', 'Resources.MixerShadow', "$($l2 + 3)")
    $before = @((ProfileFile 'server' 'status.txt') -split "`r?`n" | Where-Object { $_.StartsWith('hubMerge ', [StringComparison]::Ordinal) }).Count
    TraceStart 'h35'

    Note "## H3.5a seat 1 enters Hub_Main where seat 2 is: the merge sync point"
    # The door's map object is set up a little after the map reports loaded: the use is retried
    # while guest 1 answers 'no hub door' (serialcheck final runs), polled, not timed (D053).
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $sw2 = Trio @('hub', 'switch', '1', 'Hub_Main') -Soft; if ($sw2) { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    if (!$sw2) { throw 'trio hub switch 1 Hub_Main: guest 1 has no door to Hub_Main' }
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $merge = @((ProfileFile 'server' 'status.txt') -split "`r?`n" | Where-Object { $_.StartsWith('hubMerge ', [StringComparison]::Ordinal) -and $_ -cmatch 'state=done' })[-1]
        $g1, $g2 = (GuestLine 1 'hubMerge '), (GuestLine 2 'hubMerge ')
        if ($merge -and $merge -cmatch 'seats=1,2 ' -and [int](Field $g1 'merges') -gt [int]$m1 -and [int](Field $g2 'merges') -gt [int]$m2) { break }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $until)
    $w = NumOrZero ((Trio @('state', 'get', 'GameState.Resources.MixerShadow')).values.'GameState.Resources.MixerShadow')
    $v1, $v2 = (Trio @('hub', 'get', '1', 'Resources.MixerShadow')).reply, (Trio @('hub', 'get', '2', 'Resources.MixerShadow')).reply
    $c1 = WaitCheck 1 { param($c) $c.checks -ge 1 } 5
    $after1 = WaitCheck 1 { param($c) $c.checks -ge $c1.checks + 1 } 30
    $peers1, $peers2 = (GuestLine 1 'hubPeers '), (GuestLine 2 'hubPeers ')
    $u1, $u2 = (StatusLine 'server' 'status.txt' 'seatUplink seat=1 '), (StatusLine 'server' 'status.txt' 'seatUplink seat=2 ')
    $ok = @((Check ($merge -cmatch 'seats=1,2 ' -and $merge -cmatch 'dropped=none') "H3.5a the authority ran the merge of seats 1 and 2 ($merge)"),
        (Check ($w -eq $w0 + 5) "H3.5a the authority reduced both increments: MixerShadow $w0 + 2 + 3 = $w"),
        (Check ("$v1" -cmatch "value=$($w0 + 5)\b" -and "$v2" -cmatch "value=$($w0 + 5)\b") "H3.5a both guests hold the reduced world ($v1; $v2)"),
        (Check ([int](Field $g1 'merges') -gt [int]$m1 -and [int](Field $g2 'merges') -gt [int]$m2 -and (Field $g1 'open') -ceq 'none' -and (Field $g2 'open') -ceq 'none') "H3.5a both guests released their input hold ($g1; $g2)"),
        (Check ([int](Field $peers1 'drawn') -ge 1 -and [int](Field $peers2 'drawn') -ge 1) "H3.5a the two seats see each other on Hub_Main ($peers1; $peers2)"),
        (Check ($after1.world -eq $c1.world) "H3.5a seat 1's next check: world consistent ($($after1.serverLine))"))
    Row 'H3.5a 汇合同步点' "两访客本地；席1 在 Hub_PreRun、席2 在 Hub_Main；分开时各自本地加世界可交换键 Resources.MixerShadow（世界库存，sum）：席1 +2、席2 +3（$($r1.reply)；$($r2.reply)）" 'trio hub switch 1 Hub_Main（席1 本地走进席2 所在的图）' ("权威 $merge；权威 MixerShadow $w0 -> $w；访客读回 $v1 / $v2；访客 $g1 / $g2；上行 $u1 / $u2；互相可见 drawn=$(Field $peers1 'drawn')/$(Field $peers2 'drawn')；席1 下一次检验世界一致") (@($ok) -notcontains $false)
}

# ---- H6: the departure sync point (docs/research/hub-local.md §4, §6 H6) ----
function DepartLine() { return StatusLine 'server' 'status.txt' 'hubDepart ' }
Section 'h6' {
    Note "## H6 pre-state: both guests local in Hub_Main"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = WaitCheck 1 { param($c) $c.checks -ge 2 } 60
    $null = WaitCheck 2 { param($c) $c.checks -ge 2 } 60

    Note "## H6a seat 1 goes to Hub_PreRun and uses the departure door; seat 2 is still in Hub_Main"
    $null = Trio @('hub', 'switch', '1', 'Hub_PreRun')
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $pos = ServerLine 'hubPositions'; if ($pos -cmatch '(\A| )1:Hub_PreRun:') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $d1 = Trio @('hub', 'depart', '1')
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $dl = DepartLine; if ($dl -cmatch 'state=gathering' -and $dl -cmatch 'missing=2:map') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $l1, $l2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
    $ok = @((Check ($dl -cmatch 'state=gathering' -and $dl -cmatch 'initiator=1 ' -and $dl -cmatch 'ok=1 ' -and $dl -cmatch 'missing=2:map') "H6a gathering: seat 1 at the door, seat 2 on another map ($dl)"),
        (Check ($l1.mode -ceq 'local' -and $l2.mode -ceq 'local') "H6a both guests still in local mode (G1 $($l1.mode), G2 $($l2.mode))"))
    Row 'H6a 出发：集合' "两访客本地 Hub_Main；席1 换到 Hub_PreRun（trio hub switch 1 Hub_PreRun）" "席1 本地用出发门（trio hub depart 1：原版 UseEscapeDoor 被本地门禁转为出发请求）（$($d1.reply)）" ("权威 $dl；两访客仍是本地模式") (@($ok) -notcontains $false)

    Note "## H6b seat 2 comes to the door: gathered -> increments up -> the authority departs -> the new night"
    $null = Trio @('hub', 'switch', '2', 'Hub_PreRun')
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $pos = ServerLine 'hubPositions'; if ($pos -cmatch '(\A| )2:Hub_PreRun:') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $g2 = Trio @('hub', 'goto', '2', 'escape')
    $until = [DateTime]::UtcNow.AddSeconds(60)
    do { $dl = DepartLine; if ($dl -cmatch 'state=(done|failed|cancelled)') { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $until)
    $room = Field $dl 'room'
    $w = Trio @('wait', "guests=$room", '--timeout', '60') -Soft
    $l1, $l2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
    $mergeLine = @((ProfileFile 'server' 'status.txt') -split "`r?`n" | Where-Object { $_.StartsWith('hubMerge ', [StringComparison]::Ordinal) })[-1]
    # Why a seat's unit would not appear in the new room (live run 17: seat 2 never appeared).
    $blocks, $sync, $ctxLine = (ServerLine 'seatInputBlock'), (ServerLine 'roomSync'), (ServerLine 'seatContext')
    Note "server after the departure: $blocks | $sync | $ctxLine"
    # Seat 2's unit in the new night's room (live runs 17-20: it never appeared).
    $heroLines = @((ProfileFile 'server' 'status.txt') -split "`r?`n" | Where-Object { $_ -cmatch '\A(hero |unbound |seatHero|guestUnit|seatScope )' })
    $g2Lines = @((ProfileFile 'guest2' 'view-status.txt') -split "`r?`n" | Where-Object { $_ -cmatch '\A(own|gateFollow|viewGuard|follow|roomReady|joined|connection)' })
    Note ("server seat units: " + ($heroLines -join ' | '))
    Note ("guest2: " + ($g2Lines -join ' | '))
    $ok = @((Check ($dl -cmatch 'state=done' -and $dl -cmatch 'used=true' -and $room -and $room -cne 'none' -and $room -cnotmatch '\AHub_') "H6b the authority used the departure door and is in the new night's room ($dl)"),
        (Check ($mergeLine -cmatch 'seats=1,2 ' -and $mergeLine -cmatch 'state=done') "H6b both seats' increments went up first ($mergeLine)"),
        (Check ($l1.mode -ceq 'view' -and $l2.mode -ceq 'view' -and $l1.gateMode -ceq 'view' -and $l2.gateMode -ceq 'view') "H6b both guests back in puppet mode, gate default deny (G1 $(LocalText $l1); G2 $(LocalText $l2))"),
        (Check ($w -and $w.met) "H6b both guests follow the new night's room $room ($($w.value))"))
    Row 'H6b 出发：执行' 'H6a 的后态（集合中，席2 在 Hub_Main）' "席2 本地换到 Hub_PreRun 并到门旁（trio hub switch 2 Hub_PreRun；trio hub goto 2 escape）（$($g2.reply)）" ("权威 $dl；$mergeLine；访客跟随 $($w.value)；G1 $(LocalText $l1)；G2 $(LocalText $l2)") (@($ok) -notcontains $false)
}

# ---- H5: world write requests (docs/research/hub-local.md §1.3 (a), §6 H5) ----
$Plot = 558335 # a garden plot WorldUpgradeGarden activates in Hub_Main (WorldUpgradeData.lua ActivateRoomObstacleIds)
# A world upgrade is Added only after it was Viewed (the preset check: retail AddWorldUpgrade asserts it, GhostAdminLogic.lua:550; live run 16).
$RipePlot = @('--set', 'GameState.WorldUpgradesViewed.WorldUpgradeGarden=true', '--set', 'GameState.WorldUpgrades.WorldUpgradeGarden=true',
    '--set', 'GameState.WorldUpgradesAdded.WorldUpgradeGarden=true',
    '--set', "GameState.GardenPlots[$Plot]={}", '--set', "GameState.GardenPlots[$Plot].SeedName=SeedMystery",
    '--set', "GameState.GardenPlots[$Plot].OutcomeKey=1", '--set', "GameState.GardenPlots[$Plot].ReadyForHarvest=true",
    '--set', "GameState.GardenPlots[$Plot].GrowTimeRemaining=0")
function ClaimLine() { return StatusLine 'server' 'status.txt' 'hubClaim ' }
function Wallet([int]$Seat, [string]$Name) { return NumOrZero ((Trio @('state', 'get', '--seat', "$Seat", "GameState.Resources.$Name")).values."GameState.Resources.$Name") }
Section 'h5' {
    Note "## H5 pre-state: both guests local in Hub_Main with the garden and one ripe plot (${Plot}: SeedMystery, outcome 1 = PlantFNightshade)"
    $null = Trio (@('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05') + $RipePlot)
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = WaitCheck 1 { param($c) $c.checks -ge 2 } 60
    $null = WaitCheck 2 { param($c) $c.checks -ge 2 } 60
    $p1, $p2 = (Trio @('hub', 'get', '1', "GardenPlots.$Plot.ReadyForHarvest")).reply, (Trio @('hub', 'get', '2', "GardenPlots.$Plot.ReadyForHarvest")).reply
    TraceStart 'h5'

    Note "## H5a seat 1 harvests the plot: claim -> retail on the authority in seat 1's context -> world to both, harvest in seat 1's wallet"
    $n1, $n2 = (Wallet 1 'PlantFNightshade'), (Wallet 2 'PlantFNightshade')
    $before = ClaimLine
    $u = Trio @('hub', 'use', '1', "$Plot")
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $cl = ClaimLine; if ([int](Field $cl 'served') -gt [int](Field $before 'served')) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    # The answer comes before its commit (a full state at the budget, live run 27): wait for
    # guest 1 to hold the answer's version and for the harvested plot on both guests.
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $g1 = GuestLine 1 'hubClaim '; $g2 = GuestLine 2 'hubClaim '
        $h1 = (Trio @('hub', 'get', '1', "GardenPlots.$Plot.SeedName")).reply; $h2 = (Trio @('hub', 'get', '2', "GardenPlots.$Plot.SeedName")).reply
        if ([int](Field $g1 'ok') -ge 1 -and (Field $g1 'installed') -ceq 'true' -and "$h1" -cmatch 'value=nil' -and "$h2" -cmatch 'value=nil') { break }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    $a1, $a2 = (Wallet 1 'PlantFNightshade'), (Wallet 2 'PlantFNightshade')
    $s1, $s2 = (Trio @('hub', 'get', '1', "GardenPlots.$Plot.SeedName")).reply, (Trio @('hub', 'get', '2', "GardenPlots.$Plot.SeedName")).reply
    $w1 = (Trio @('hub', 'get', '1', 'Resources.PlantFNightshade')).reply
    $ok = @((Check ("$p1" -cmatch 'value=true' -and "$p2" -cmatch 'value=true') "H5a pre: both guests see the plot ripe ($p1; $p2)"),
        (Check ([int](Field $cl 'served') -eq [int](Field $before 'served') + 1 -and $cl -cmatch 'last=1:harvest:') "H5a the authority served seat 1's harvest claim ($cl)"),
        (Check ($a1 -eq $n1 + 1 -and $a2 -eq $n2) "H5a the harvest went to seat 1's wallet only (seat 1 $n1 -> $a1, seat 2 $n2 -> $a2)"),
        (Check ("$s1" -cmatch 'value=nil' -and "$s2" -cmatch 'value=nil') "H5a both guests hold the harvested plot ($s1; $s2)"),
        (Check ("$w1" -cmatch "value=$($n1 + 1)\b") "H5a guest 1's own wallet shows the harvest ($w1)"))
    Row 'H5a 世界申请：批准' "两访客本地 Hub_Main，花园地块 $Plot 成熟（$p1）" "席1 本地用地块（trio hub use 1 $Plot：本地门禁把原版 UseGardenPlot 收获转为申请）（$($u.reply)）" ("权威 $cl；权威席1 PlantFNightshade $n1->$a1、席2 $n2->$a2；访客地块 $s1 / $s2；访客1 钱包 $w1；$g1；$g2") (@($ok) -notcontains $false)

    Note "## H5b both seats claim the same ripe plot at once: one is served, the other denied by retail's own condition"
    $null = Trio (@('state', 'set') + @($RipePlot | Where-Object { $_ -ne '--set' } | Select-Object -Skip 3))
    $until = [DateTime]::UtcNow.AddSeconds(40)
    do {
        $r1 = (Trio @('hub', 'get', '1', "GardenPlots.$Plot.ReadyForHarvest")).reply; $r2 = (Trio @('hub', 'get', '2', "GardenPlots.$Plot.ReadyForHarvest")).reply
        if ("$r1" -cmatch 'value=true' -and "$r2" -cmatch 'value=true') { break }; Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    $n1, $n2 = (Wallet 1 'PlantFNightshade'), (Wallet 2 'PlantFNightshade')
    $before = ClaimLine
    $u1 = Trio @('hub', 'use', '1', "$Plot")
    $u2 = Trio @('hub', 'use', '2', "$Plot")
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $cl = ClaimLine; if ([int](Field $cl 'served') + [int](Field $cl 'denied') -ge [int](Field $before 'served') + [int](Field $before 'denied') + 2) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $a1, $a2 = (Wallet 1 'PlantFNightshade'), (Wallet 2 'PlantFNightshade')
    # The second seat is refused either by the authority (its claim arrived before the first
    # answer) or by its own retail on the refreshed plot (it arrived after: no claim, retail's
    # planting screen) - both are §1.3 (a) step 4.
    $gc2 = GuestLine 2 'hubClaim '
    $ok = @((Check ("$r1" -cmatch 'value=true' -and "$r2" -cmatch 'value=true') "H5b pre: the plot is ripe again on both guests (the world repair brought it; $r1; $r2)"),
        (Check ([int](Field $cl 'served') -eq [int](Field $before 'served') + 1) "H5b one claim served ($cl; guest 2: $gc2)"),
        (Check (($a1 - $n1) + ($a2 - $n2) -eq 1) "H5b one harvest in total (seat 1 $n1 -> $a1, seat 2 $n2 -> $a2)"))
    Row 'H5b 世界申请：并发拒绝' "地块重新成熟（trio state set 权威世界，检验修复到两访客）（$r1 / $r2）" "两席几乎同时用同一地块（trio hub use 1 / 2 $Plot）" ("权威 $cl；访客2 $gc2；收获总数 $(($a1 - $n1) + ($a2 - $n2))（席1 $n1->$a1、席2 $n2->$a2）；被拒的一席收到当前世界，原版再判时地块已收获") (@($ok) -notcontains $false)

    Note "## H5c seat 1 plants an empty plot: the seed chosen on its local screen -> claim -> retail's planting data steps on the authority"
    $Empty = 558337
    $null = Trio @('state', 'set', '--seat', '1', 'GameState.Resources.SeedMystery=2')
    $null = Trio @('state', 'set', "GameState.GardenPlots[$Empty]={}", "GameState.GardenPlots[$Empty].TimesUsed=0")
    $until = [DateTime]::UtcNow.AddSeconds(40)
    do { $e1 = (Trio @('hub', 'get', '1', "GardenPlots.$Empty.TimesUsed")).reply; if ("$e1" -cmatch 'value=0') { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $seeds0 = Wallet 1 'SeedMystery'
    $before = ClaimLine
    $pl = Trio @('hub', 'plant', '1', "$Empty", 'SeedMystery')
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $cl = ClaimLine; if ([int](Field $cl 'served') -gt [int](Field $before 'served')) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $authSeed = (Trio @('state', 'get', "GameState.GardenPlots[$Empty].SeedName")).values."GameState.GardenPlots[$Empty].SeedName"
    $seeds1 = Wallet 1 'SeedMystery'
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $q1 = (Trio @('hub', 'get', '1', "GardenPlots.$Empty.SeedName")).reply; $q2 = (Trio @('hub', 'get', '2', "GardenPlots.$Empty.SeedName")).reply
        if ("$q1" -cmatch 'value=SeedMystery' -and "$q2" -cmatch 'value=SeedMystery') { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $ok = @((Check ([int](Field $cl 'served') -eq [int](Field $before 'served') + 1 -and $cl -cmatch ':plant:') "H5c the authority served seat 1's plant claim ($cl)"),
        (Check ("$authSeed" -ceq 'SeedMystery') "H5c the authority's plot $Empty is planted ($authSeed)"),
        (Check ($seeds1 -eq $seeds0 - 1) "H5c seat 1 spent one seed ($seeds0 -> $seeds1)"),
        (Check ("$q1" -cmatch 'value=SeedMystery' -and "$q2" -cmatch 'value=SeedMystery') "H5c both guests hold the planted plot ($q1; $q2)"))
    Row 'H5c 世界申请：种植' "空地块 $Empty（trio state set），席1 有 2 粒 SeedMystery（state set --seat 1）" "席1 在本地种植界面选种子（trio hub plant 1 $Empty SeedMystery：原版 GardenPlantSeed 被本地门禁转为种植申请）（$($pl.reply)）" ("权威 $cl；权威地块 SeedName=$authSeed；席1 种子 $seeds0->$seeds1；访客地块 $q1 / $q2") (@($ok) -notcontains $false)
}

# ---- H8: a seat leaves and rejoins in local mode (docs/research/hub-local.md §6 H8) ----
Section 'h8' {
    Note "## H8 pre-state: both guests local in Hub_Main, each drawing the other"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = WaitCheck 1 { param($c) $c.checks -ge 2 } 60
    $null = WaitCheck 2 { param($c) $c.checks -ge 2 } 60
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $pe1 = GuestLine 1 'hubPeers '; if ([int](Field $pe1 'drawn') -ge 1) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)

    Note "## H8a seat 2 leaves (its connection closes, no reconnect)"
    $l = Trio @('net', '2', 'leave')
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $pa = GuestLine 1 'hubPeers '; if ([int](Field $pa 'drawn') -eq 0) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $netLine = StatusLine 'server' 'status.txt' 'presence seat=2 '
    $ok = @((Check ([int](Field $pe1 'drawn') -ge 1) "H8a pre: seat 1 draws seat 2 ($pe1)"),
        (Check ([int](Field $pa 'drawn') -eq 0 -and $pa -cnotmatch 'peers=2:') "H8a seat 1 no longer gets or draws seat 2 ($pa)"),
        (Check ($netLine -cmatch 'state=offline') "H8a the server holds seat 2 offline ($netLine)"))
    Row 'H8a 断线' "两访客本地 Hub_Main，互相可见（$pe1）" 'trio net 2 leave（席2 关闭连接、不重连）' ("服务器 $netLine；席1 $pa") (@($ok) -notcontains $false)

    Note "## H8b seat 2 rejoins: its new connection gets the current state and it runs its own Crossroads again"
    $b2 = GuestLocal 'guest2'
    # The authority's check counters last across runs (hot reloads): the baseline is read here, with both lines present.
    $c2 = WaitCheck 2 { param($c) $true } 10
    # trio net rejoin settles on input acks of the new connection; a local guest
    # sends none (only its stream frames), so H8b reads its own readbacks.
    $r = Trio @('net', '2', 'rejoin') -Soft
    $until = [DateTime]::UtcNow.AddSeconds(60)
    do { $a2 = GuestLocal 'guest2'; if ([int]$a2.installs -gt [int]$b2.installs -and $a2.mode -ceq 'local') { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $until)
    # The uplink and check state right after the resume install (live run 24: two
    # personal SpeechRecord mismatches after the rejoin, then consistent).
    Note ("guest2 at install: " + (@((ProfileFile 'guest2' 'view-status.txt') -split "`r?`n" | Where-Object { $_ -cmatch '\A(hubUplink|seatUplink|hubCheck|hubStream) ' }) -join ' | '))
    Note ("server at install: " + (StatusLine 'server' 'status.txt' 'hubCheck seat=2 ') + ' | ' + (StatusLine 'server' 'status.txt' 'seatUplink seat=2 '))
    $after = WaitCheck 2 { param($c) $c.checks -ge 2 } 60
    $more = WaitCheck 2 { param($c) $c.checks -ge $after.checks + 1 } 30
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $pb1 = GuestLine 1 'hubPeers '; $pb2 = GuestLine 2 'hubPeers '; if ([int](Field $pb1 'drawn') -ge 1 -and [int](Field $pb2 'drawn') -ge 1) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $up2 = StatusLine 'server' 'status.txt' 'seatUplink seat=2 '
    Note ("guest2 at the end: " + (@((ProfileFile 'guest2' 'view-status.txt') -split "`r?`n" | Where-Object { $_ -cmatch '\A(hubUplink|seatUplink|hubCheck) ' }) -join ' | '))
    $ok = @((Check ([int]$a2.installs -gt [int]$b2.installs -and $a2.mode -ceq 'local' -and $a2.kind -ceq 'resume') "H8b guest 2 installed a resume commit and runs local again ($(LocalText $a2))"),
        (Check ($more.world -eq $c2.world -and $more.personal -eq $c2.personal) "H8b seat 2's checks after the rejoin: no new mismatch ($($more.serverLine))"),
        (Check ([int](Field $pb1 'drawn') -ge 1 -and [int](Field $pb2 'drawn') -ge 1) "H8b the two seats see each other again ($pb1; $pb2)"))
    Row 'H8b 重连' 'H8a 的后态（席2 离线）' "trio net 2 rejoin（$($r | ConvertTo-Json -Compress -Depth 3)）" ("访客2 $(LocalText $a2)；检验 $($more.serverLine)；上行 $up2；互相可见 $(Field $pb1 'drawn')/$(Field $pb2 'drawn')") (@($ok) -notcontains $false)
}

# ---- H7: a main story dialogue as a sync point in local mode (docs/research/hub-local.md §4) ----
function TalkSyncLine() { return StatusLine 'server' 'status.txt' 'hubTalk ' }
function WaitOnMap([int]$Seat, [string]$Map) {
    # A local map switch takes its load: wait for the relayed position on the new map.
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $pos = ServerLine 'hubPositions'; if ($pos -cmatch "(\A| )${Seat}:${Map}:") { return $pos }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    return $pos
}
Section 'h7' {
    Note "## H7 pre-state: both guests local in Hub_Main; Hecate's next lines (retail's choice on the authority) marked main story everywhere"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = WaitCheck 1 { param($c) $c.checks -ge 2 } 60
    $null = WaitCheck 2 { param($c) $c.checks -ge 2 } 60
    $list = Trio @('npc', 'list')
    $row = @($list.rows | Where-Object { "$_" -cmatch 'npc name=NPC_Hecate_01 ' })[0]
    $lines = Field $row 'next'
    Note "Hecate on the authority: $row"
    if (!$lines -or $lines -ceq 'nil' -or $lines -ceq 'none') { throw "H7 pre-state: Hecate has no next lines on the authority ($row)" }
    $null = Trio @('talk', 'mainline', $lines, 'on')
    $null = Trio @('hub', 'mainline', '1', $lines, 'on')
    $null = Trio @('hub', 'mainline', '2', $lines, 'on')

    Note "## H7a seat 1 plays Hecate's main story lines in its Crossroads while seat 2 is on another map: a gathering, nothing played"
    $null = Trio @('hub', 'switch', '2', 'Hub_PreRun')
    $null = WaitOnMap 2 'Hub_PreRun'
    $null = Trio @('hub', 'near', '1', 'NPC_Hecate_01')
    $t1 = Trio @('hub', 'talk', '1', 'NPC_Hecate_01', $lines)
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $tl = TalkSyncLine; if ($tl -cmatch 'state=gathering' -and $tl -cmatch 'missing=2:') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $v1 = GuestLine 1 'talkView '
    $ok = @((Check ($tl -cmatch "lines=$lines " -and $tl -cmatch 'initiator=1 ' -and $tl -cmatch 'state=gathering' -and $tl -cmatch 'missing=2:map') "H7a gathering at Hecate, seat 2 on another map ($tl)"),
        (Check ((Field $v1 'shown') -ceq 'false') "H7a nothing shown yet on guest 1 ($v1)"))
    Row 'H7a 主线对话：集合' "两访客本地；席1 在 Hub_Main 的赫卡忒旁，席2 在 Hub_PreRun；$lines 标为主线（权威与两访客）" "席1 本地播放赫卡忒的 $lines（trio hub talk 1：原版 PlayTextLines 被本地门禁转为同步请求）（$($t1.reply)）" ("权威 $tl；访客1 $v1") (@($ok) -notcontains $false)

    Note "## H7b seat 2 comes to Hecate: gathered -> holds and flush -> the authority runs the shared dialogue -> both guests present it in their own Crossroads"
    $null = Trio @('hub', 'switch', '2', 'Hub_Main')
    $null = WaitOnMap 2 'Hub_Main'
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $nr = Trio @('hub', 'near', '2', 'NPC_Hecate_01') -Soft; if ($nr) { break }; Start-Sleep -Milliseconds 500 } while ([DateTime]::UtcNow -lt $until)
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $tl = TalkSyncLine; $s1 = GuestLine 1 'talkView '; $s2 = GuestLine 2 'talkView '
        if ($tl -cmatch 'state=playing' -and (Field $s1 'shown') -ceq 'true' -and (Field $s2 'shown') -ceq 'true') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $m1, $m2 = (GuestLine 1 'hubMerge '), (GuestLine 2 'hubMerge ')
    $ok = @((Check ($tl -cmatch 'state=playing' -and $tl -cmatch 'missing=none') "H7b the shared dialogue plays on the authority ($tl)"),
        (Check ((Field $s1 'shown') -ceq 'true' -and (Field $s2 'shown') -ceq 'true') "H7b both guests present it in their own Crossroads ($s1; $s2)"),
        (Check ((Field $m1 'open') -cmatch ':ready' -and (Field $m2 'open') -cmatch ':ready') "H7b both guests hold their input ($m1; $m2)"))
    Row 'H7b 主线对话：执行与呈现' 'H7a 的后态（集合中）' '席2 本地回 Hub_Main 并到赫卡忒旁（trio hub switch 2 Hub_Main；trio hub near 2 NPC_Hecate_01）' ("权威 $tl；访客 $s1 / $s2；保持 $m1 / $m2") (@($ok) -notcontains $false)

    Note "## H7c the initiator advances to the end: records to every seat, holds end, both local again"
    $adv = 0
    $until = [DateTime]::UtcNow.AddSeconds(60)
    do {
        $tl = TalkSyncLine
        if ($tl -cmatch 'state=(done|failed)') { break }
        $null = Trio @('talk', '1', 'advance') -Soft
        $adv++
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::UtcNow -lt $until)
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $m1, $m2 = (GuestLine 1 'hubMerge '), (GuestLine 2 'hubMerge '); if ((Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none') { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $until)
    $r1 = (Trio @('hub', 'get', '1', "TextLinesRecord.$lines")).reply
    $r2 = (Trio @('hub', 'get', '2', "TextLinesRecord.$lines")).reply
    $ev = StatusLine 'server' 'status.txt' 'talkMainline '
    $l1, $l2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
    $ok = @((Check ($tl -cmatch 'state=done') "H7c the dialogue ended ($tl; $adv advances)"),
        (Check ((Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none') "H7c both holds ended ($m1; $m2)"),
        (Check ("$r1" -cmatch 'value=true' -and "$r2" -cmatch 'value=true') "H7c both guests hold the dialogue's record ($r1; $r2)"),
        (Check ($l1.mode -ceq 'local' -and $l2.mode -ceq 'local') "H7c both guests still in local mode (G1 $($l1.mode), G2 $($l2.mode))"))
    Row 'H7c 主线对话：结束' 'H7b 的后态（对话中）' "发起者推进到结束（trio talk 1 advance × $adv）" ("权威 $tl；$ev；访客记录 $r1 / $r2；保持 $m1 / $m2；两访客仍是本地模式") (@($ok) -notcontains $false)
}

# ---- H7 (world purchase): perseat's world purchase in local mode (docs/research/hub-local.md §4) ----
Section 'h7buy' {
    $item = 'WorldUpgradeToolsShop'; $res = 'PlantFMoly'
    Note "## H7d pre-state: both guests local in Hub_Main; $item not bought; seat 1 has 1 $res, seat 2 has 2"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = Trio @('state', 'set', "GameState.WorldUpgrades.$item=nil", "GameState.WorldUpgradesAdded.$item=nil")
    $null = Trio @('wallet', 'set', '1', $res, '1'); $null = Trio @('wallet', 'set', '2', $res, '2')
    # The guests' copies take the new wallets through the sync check's repair.
    $c1 = WaitCheck 1 { param($c) $c.checks -ge 3 } 60
    $c2 = WaitCheck 2 { param($c) $c.checks -ge 3 } 60
    $before = StatusLine 'server' 'status.txt' 'hubBuy '
    # Seat 2's money path (live run 33: seat 2 was not charged on the authority).
    Note ("before: " + (StatusLine 'server' 'status.txt' 'seatUplink seat=2 ') + ' | ' + (GuestLine 2 'hubUplink ') + ' | ' + (GuestLine 2 'hubCheck ') + " | seat 2 $res=$(Wallet 2 $res)")

    Note "## H7d seat 1 buys $item on its local cauldron screen, seat 2 confirms"
    $b = Trio @('hub', 'buy', '1', $item)
    # Seat 2 confirms once the start reached the authority (perseat's buy confirm refuses before).
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do { $cf = Trio @('buy', 'confirm', '2') -Soft; if ($cf) { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $until = [DateTime]::UtcNow.AddSeconds(40)
    do { $hb = StatusLine 'server' 'status.txt' 'hubBuy '; if ([int](Field $hb 'done') -gt [int](Field $before 'done')) { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $until)
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $m1, $m2 = (GuestLine 1 'hubMerge '), (GuestLine 2 'hubMerge ')
        $u1 = (Trio @('hub', 'get', '1', "WorldUpgrades.$item")).reply; $u2 = (Trio @('hub', 'get', '2', "WorldUpgrades.$item")).reply
        if ((Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none' -and "$u1" -cmatch 'value=true' -and "$u2" -cmatch 'value=true') { break }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    $a1, $a2 = (Wallet 1 $res), (Wallet 2 $res)
    $bs = Trio @('buy', 'status') -Soft
    Note ("after: " + "$($bs.rows -join ' ')" + ' | ' + (StatusLine 'server' 'status.txt' 'seatUplink seat=2 ') + ' | ' + (GuestLine 2 'hubUplink ') + ' | ' + (GuestLine 2 'hubCheck ') + ' | ' + (StatusLine 'server' 'status.txt' 'hubCheck seat=2 '))
    $o1, $o2 = (Trio @('hub', 'get', '1', "Resources.$res")).reply, (Trio @('hub', 'get', '2', "Resources.$res")).reply
    $world = (Trio @('state', 'get', "GameState.WorldUpgrades.$item")).values."GameState.WorldUpgrades.$item"
    $l1, $l2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
    $ok = @((Check ($hb -cmatch 'state=done' -and $hb -cmatch 'result=done') "H7d the purchase ran after every seat's flush ($hb)"),
        (Check ("$world" -ceq 'true') "H7d the authority's world has $item ($world)"),
        (Check ($a1 -eq 0 -and $a2 -eq 1) "H7d each seat paid the price once (seat 1 1 -> $a1, seat 2 2 -> $a2)"),
        (Check ("$u1" -cmatch 'value=true' -and "$u2" -cmatch 'value=true') "H7d both guests hold the upgrade ($u1; $u2)"),
        (Check ("$o1" -cmatch 'value=0\b' -and "$o2" -cmatch 'value=1\b') "H7d each guest holds its own wallet ($o1; $o2)"),
        (Check ((Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none' -and $l1.mode -ceq 'local' -and $l2.mode -ceq 'local') "H7d holds ended, both still local ($m1; $m2)"))
    Row 'H7d 世界购买（本地模式）' "两访客本地 Hub_Main；$item 未买；席1 $res=1、席2 $res=2（trio wallet set）" "席1 在本地釜界面买 $item（trio hub buy 1：原版 HandleGhostAdminPurchase 被本地门禁转为世界购买发起）（$($b.reply)）；席2 确认（trio buy confirm 2）" ("权威 $hb；权威世界 $item=$world；席1 $res 1->$a1、席2 2->$a2；访客升级 $u1 / $u2；访客钱包 $o1 / $o2；保持 $m1 / $m2") (@($ok) -notcontains $false)
}

# ---- the night's end: all seats down -> the hub in local mode (down task, D061-3/D084-3; lead 2026-12-02) ----
# ---- The world clock (serialcheck 2026-12-02): time passes once, on the authority ----
Section 'clock' {
    $plot = $Plot; $grow = 8; $ticks = 3
    Note "## clock pre-state: both guests local in Hub_Main; plot $plot planted, $grow ticks to grow"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05',
        '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeGarden=true', '--set', 'GameState.WorldUpgrades.WorldUpgradeGarden=true',
        '--set', 'GameState.WorldUpgradesAdded.WorldUpgradeGarden=true', '--set', "GameState.GardenPlots[$plot]={}",
        '--set', "GameState.GardenPlots[$plot].SeedName=SeedMystery", '--set', "GameState.GardenPlots[$plot].OutcomeKey=1",
        '--set', "GameState.GardenPlots[$plot].GrowTimeRemaining=$grow", '--set', "GameState.GardenPlots[$plot].ReadyForHarvest=false")
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = WaitCheck 1 { param($c) $c.checks -ge 2 } 60
    $null = WaitCheck 2 { param($c) $c.checks -ge 2 } 60
    function PlotLeft([int]$Seat) { $r = (Trio @('hub', 'get', "$Seat", "GardenPlots.$plot.GrowTimeRemaining")).reply; if ("$r" -cmatch 'value=(\S+)') { return $Matches[1] }; return "$r" }
    $a0 = Read-State @("GameState.GardenPlots[$plot].GrowTimeRemaining")
    $p1, $p2 = (PlotLeft 1), (PlotLeft 2)

    Note "## clock a: both seats stay in their local Crossroads (retail single player: no time passes by staying)"
    Start-Sleep -Seconds 15
    $a1 = Read-State @("GameState.GardenPlots[$plot].GrowTimeRemaining")
    $q1, $q2 = (PlotLeft 1), (PlotLeft 2)
    $w1 = ServerLine 'worldClock'
    $ok = @((Check ("$($a0["GameState.GardenPlots[$plot].GrowTimeRemaining"])" -ceq "$grow" -and $p1 -ceq "$grow" -and $p2 -ceq "$grow") "clock pre: the plot has $grow ticks to grow everywhere (authority $($a0["GameState.GardenPlots[$plot].GrowTimeRemaining"]), G1 $p1, G2 $p2)"),
        (Check ("$($a1["GameState.GardenPlots[$plot].GrowTimeRemaining"])" -ceq "$grow" -and $q1 -ceq "$grow" -and $q2 -ceq "$grow" -and $w1 -cmatch 'calls=0 ') "clock a: 15 s later still $grow everywhere, no clock call ($w1; G1 $q1, G2 $q2)"))
    Row 'clock-a 世界时钟：停留不走时' "两访客本地 Hub_Main；地块 $plot 剩 $grow" '两席各自停留 15 s' ("权威 $($a1["GameState.GardenPlots[$plot].GrowTimeRemaining"])；G1 $q1；G2 $q2；$w1") (@($ok) -notcontains $false)

    Note "## clock b: seat 1's local hub event passes $ticks ticks (the call its line function makes): once, on the authority"
    $t = Trio @('hub', 'tick', '1', 'GardenTimeTick', "$ticks")
    $want = $grow - $ticks
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $r1, $r2 = (PlotLeft 1), (PlotLeft 2); if ($r1 -ceq "$want" -and $r2 -ceq "$want") { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    Start-Sleep -Seconds 3
    $r1, $r2 = (PlotLeft 1), (PlotLeft 2)
    $a2 = Read-State @("GameState.GardenPlots[$plot].GrowTimeRemaining")
    $w2 = ServerLine 'worldClock'
    $k1, $k2 = (GuestLine 1 'gateClock '), (GuestLine 2 'gateClock ')
    $ok = @((Check ("$($a2["GameState.GardenPlots[$plot].GrowTimeRemaining"])" -ceq "$want") "clock b: the authority's plot $grow -> $want (retail's single-player tick of $ticks)"),
        (Check ($r1 -ceq "$want" -and $r2 -ceq "$want") "clock b: both guests read $want (G1 $r1, G2 $r2)"),
        (Check ($w2 -cmatch 'calls=1 ' -and $w2 -cmatch "GardenTimeTick=$ticks ") "clock b: one clock call of $ticks ticks ($w2)"),
        (Check ((Field $k1 'asked') -ceq '1' -and (Field $k2 'asked') -ceq '0') "clock b: asked by seat 1 only, no local tick ($k1; $k2)"))
    Row 'clock-b 世界时钟：一次走时' "地块 $plot 剩 $grow" "席1 本地事件走时 $ticks（trio hub tick 1 GardenTimeTick $ticks：本地门禁转为时间申请）（$($t.reply)）" ("权威 $($a2["GameState.GardenPlots[$plot].GrowTimeRemaining"])；G1 $r1；G2 $r2；$w2；G1 $k1；G2 $k2") (@($ok) -notcontains $false)
}

# ---- H5 (vow altar lease): one writer of the vows; the close's actions run on the authority (§1.3 (b)) ----
Section 'h5shrine' {
    $vow = 'EnemyDamageShrineUpgrade'; $altar = '589694'
    Note "## H5s pre-state: preset P2 (the altar unlocked by retail ShrineUnlocked); both guests local in Hub_PreRun at the altar; $vow 0"
    # Preset P2 (one underworld clear in RunHistory, Chronos killed, I_Boss01 entered): retail's ShrineUnlocked holds.
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P2', '--night', 'F_Combat05', '--set', 'GameState.ScreensViewed.Shrine=true',
        '--set', "GameState.ShrineUpgrades.$vow=0")
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    foreach ($seat in 1, 2) {
        $null = Trio @('hub', 'switch', "$seat", 'Hub_PreRun')
        $until = [DateTime]::UtcNow.AddSeconds(30)
        do { $pos = ServerLine 'hubPositions'; if ($pos -cmatch "(\A| )${seat}:Hub_PreRun:") { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    }
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $m1, $m2 = (GuestLine 1 'hubMerge '), (GuestLine 2 'hubMerge '); if ((Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none') { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $until)
    $pre = Read-State @("GameState.ShrineUpgrades.$vow")

    Note "## H5s-a seat 1 uses the altar: the lease is its; seat 2's use is refused while it holds it"
    $u1 = Trio @('hub', 'use', '1', $altar)
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do { $g1 = GuestLine 1 'gateShrine '; if ((Field $g1 'open') -ceq 'true') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $u2 = Trio @('hub', 'use', '2', $altar)
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do { $g2 = GuestLine 2 'gateShrine '; if ([int](Field $g2 'denied') -ge 1) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $c0 = ServerLine 'hubClaim'
    $ok = @((Check ((Field $g1 'granted') -ceq '1' -and (Field $g1 'open') -ceq 'true') "H5s-a seat 1 holds the lease, its retail screen open ($g1)"),
        (Check ((Field $g2 'denied') -ceq '1' -and (Field $g2 'open') -ceq 'false' -and "$(Field $g2 'last')" -cmatch 'held_by_seat_1') "H5s-a seat 2 refused, nothing opened ($g2)"),
        (Check ((Field $c0 'shrine') -ceq '1') "H5s-a the authority: seat 1 holds it ($c0)"))
    Row 'H5s-a 誓约台：租约' "预设 P2（原版 ShrineUnlocked 成立），两访客本地 Hub_PreRun；$vow=$($pre["GameState.ShrineUpgrades.$vow"])" "席1 本地用誓约台（$($u1.reply)），随后席2 也用（$($u2.reply)）" ("G1 $g1；G2 $g2；权威 $c0") (@($ok) -notcontains $false)

    Note "## H5s-b seat 1 raises $vow twice on its screen and closes it: the actions run on the authority, every seat sees the vow"
    $r1 = Trio @('hub', 'shrine', '1', 'up', $vow); $r2 = Trio @('hub', 'shrine', '1', 'up', $vow)
    $mid = Read-State @("GameState.ShrineUpgrades.$vow")
    $l1 = (Trio @('hub', 'get', '1', "ShrineUpgrades.$vow")).reply
    $cl = Trio @('hub', 'shrine', '1', 'close')
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do { $c1 = ServerLine 'hubClaim'; if ($c1 -cmatch 'leaseLast=1:closed:') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do {
        $h1, $h2 = (GuestLine 1 'hubClaim '), (GuestLine 2 'hubClaim ')
        $v1, $v2 = (Trio @('hub', 'get', '1', "ShrineUpgrades.$vow")).reply, (Trio @('hub', 'get', '2', "ShrineUpgrades.$vow")).reply
        if ((Field $h1 'installed') -ceq 'true' -and "$v1" -cmatch 'value=2\b' -and "$v2" -cmatch 'value=2\b') { break }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $until)
    $post = Read-State @("GameState.ShrineUpgrades.$vow", 'GameState.SpentShrinePointsCache')
    $ok = @((Check ("$l1" -cmatch 'value=2\b' -and "$($mid["GameState.ShrineUpgrades.$vow"])" -cmatch '\A0?\z') "H5s-b during the lease the vow is seat 1's screen only (guest 1 $l1; authority $($mid["GameState.ShrineUpgrades.$vow"]))"),
        (Check ($c1 -cmatch 'shrine=none' -and $c1 -cmatch 'leaseLast=1:closed:2/2') "H5s-b the close ran both actions and ended the lease ($c1)"),
        (Check ("$($post["GameState.ShrineUpgrades.$vow"])" -ceq '2') "H5s-b the authority's vow $vow=2 (spent $($post['GameState.SpentShrinePointsCache']))"),
        (Check ("$v1" -cmatch 'value=2\b' -and "$v2" -cmatch 'value=2\b') "H5s-b both guests hold the vow ($v1; $v2)"),
        (Check ((Field $h1 'lease') -ceq 'none') "H5s-b guest 1's lease ended ($h1)"))
    Row 'H5s-b 誓约台：关闭提交' "席1 持租约、界面打开" "席1 在界面上把 $vow 提两级（$($r1.reply)；$($r2.reply)）后关闭（$($cl.reply)）" ("期间 G1 $l1、权威 $($mid["GameState.ShrineUpgrades.$vow"])；权威 $c1；权威 $vow=$($post["GameState.ShrineUpgrades.$vow"])；G1 $v1；G2 $v2") (@($ok) -notcontains $false)

    Note "## H5s-c the lease is free again: seat 2 opens the altar"
    $u3 = Trio @('hub', 'use', '2', $altar)
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do { $g2b = GuestLine 2 'gateShrine '; if ((Field $g2b 'open') -ceq 'true') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $c2 = ServerLine 'hubClaim'
    $null = Trio @('hub', 'shrine', '2', 'close') -Soft
    $ok = @((Check ((Field $g2b 'granted') -ceq '1' -and (Field $g2b 'open') -ceq 'true' -and (Field $c2 'shrine') -ceq '2') "H5s-c seat 2 holds it now ($g2b; $c2)"))
    Row 'H5s-c 誓约台：释放后他席可用' '席1 已关闭' "席2 本地用誓约台（$($u3.reply)）" ("G2 $g2b；权威 $c2") (@($ok) -notcontains $false)
}

# ---- D085: the night's end plays Moros's main story lines (DeathPresentation's
# DoomAppearancePresentation, RoomPresentation.lua:1631, 1676-1711) as a shared
# dialogue whose initiator is the night's hero (killHeroAs), gathering no one ----
function ServerLines([string]$Word) {
    return @((ProfileFile 'server' 'status.txt') -split "`r?`n" | Where-Object { $_.StartsWith("$Word ", [StringComparison]::Ordinal) })
}
Section 'nightquest' {
    $lines = 'MorosGrantsQuestLog'
    Note "## nightquest pre-state: F_Combat02 cleared (puppet mode); the world has the quest log (WorldUpgradeQuestLog), $lines not heard"
    $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P1-pre')
    $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
    $null = Trio @('god', 'all', 'lock'); $null = Trio @('godkeep', 'off')
    $null = Trio @('env', 'clear'); $null = Trio @('god', 'all', 'off')
    $null = Trio @('hp', '1', 'max'); $null = Trio @('hp', '2', 'max')
    $null = Trio @('state', 'set', 'GameState.WorldUpgradesViewed.WorldUpgradeQuestLog=true', 'GameState.WorldUpgrades.WorldUpgradeQuestLog=true', 'GameState.WorldUpgradesAdded.WorldUpgradeQuestLog=true', "GameState.TextLinesRecord.$lines=nil")
    $pre = Read-State @('GameState.WorldUpgradesAdded.WorldUpgradeQuestLog', "GameState.TextLinesRecord.$lines")
    $e1, $e2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')

    Note "## nightquest: seat 1 down, then seat 2 takes lethal damage: the night ends as seat 2; its death presentation reaches Moros"
    $null = Trio @('hp', '1', '1'); $null = Trio @('hurt', '1', '5')
    $until = [DateTime]::UtcNow.AddSeconds(10)
    do { $d = ServerLine 'down'; if ((Field $d 'seats') -cmatch '(\A|,)1:down') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $null = Trio @('hp', '2', '1')
    $h = Trio @('hurt', '2', '5')
    # The shared line on both puppet windows; only seat 2 (the initiator) advances it.
    $s1 = $null; $s2 = $null; $adv = 0; $gat = $null; $refused = $null
    $until = [DateTime]::UtcNow.AddSeconds(120)
    do {
        $hl = ServerLine 'hubLocal'; if ($hl -cmatch 'mode=local') { break }
        $v1, $v2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
        $gl = ServerLine 'talkGather'; if ($gl -cmatch 'active=true') { $gat = $gl }
        if ((Field $v2 'shown') -ceq 'true' -and (Field $v2 'name') -ceq $lines) {
            if (-not $s1) { $s1, $s2 = $v1, $v2; $refused = (Trio @('talk', '1', 'advance') -Soft) }
            $null = Trio @('talk', '2', 'advance') -Soft; $adv++
        }
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::UtcNow -lt $until)
    $d = ServerLine 'down'
    $until = [DateTime]::UtcNow.AddSeconds(60)
    do { $a1, $a2 = (GuestLocal 'guest1'), (GuestLocal 'guest2'); if ($a1.mode -ceq 'local' -and $a2.mode -ceq 'local') { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $ev = @(ServerLines 'talkMainline' | Where-Object { $_ -cmatch "name=$lines " })[0]
    $r1, $r2 = (Trio @('hub', 'get', '1', "TextLinesRecord.$lines")).reply, (Trio @('hub', 'get', '2', "TextLinesRecord.$lines")).reply
    $ok = @((Check ($e1.mode -ceq 'view' -and $e2.mode -ceq 'view' -and $pre['GameState.WorldUpgradesAdded.WorldUpgradeQuestLog'] -ieq 'true' -and $pre["GameState.TextLinesRecord.$lines"] -inotmatch 'true') "nightquest pre: both guests follow the combat room; quest log added, $lines not heard (G1 $($e1.mode), G2 $($e2.mode); $($pre['GameState.WorldUpgradesAdded.WorldUpgradeQuestLog']) / $($pre["GameState.TextLinesRecord.$lines"]))"),
        (Check ((Field $d 'ended') -ceq '2:all-down' -and (Field $d 'killHeroAs') -ceq '2') "nightquest: the night ended as seat 2 ($d)"),
        (Check ((Field $s1 'shown') -ceq 'true' -and (Field $s1 'name') -ceq $lines -and (Field $s1 'by') -ceq '2' -and (Field $s2 'by') -ceq '2') "nightquest: both windows drew $lines, initiator seat 2 ($s1; $s2)"),
        (Check (-not $gat) "nightquest: nobody was gathered ($gat)"),
        (Check ($ev -cmatch 'talker=2 ' -and $ev -cmatch 'present=1,2 ') "nightquest: the main story event: talker 2, heard by seats 1 and 2 ($ev)"),
        (Check ($a1.mode -ceq 'local' -and $a2.mode -ceq 'local' -and $a1.localHub -ceq 'Hub_Main' -and $a2.localHub -ceq 'Hub_Main') "nightquest: then both guests in their own Crossroads (G1 $(LocalText $a1); G2 $(LocalText $a2))"),
        (Check ("$r1" -cmatch 'value=true' -and "$r2" -cmatch 'value=true') "nightquest: both guests hold the record ($r1; $r2)"))
    Note "seat 1's advance while seat 2 initiates: $($refused.result) $($refused.reply)"
    Row '回营主线句（D085）' "F_Combat02（木偶模式），世界已有 WorldUpgradeQuestLog，$lines 未播" "席1 倒地、席2 受致死（$($h.result)）→ 原版死亡演出到 Moros；席2 推进 $adv 次" ("$d；G1 $s1；G2 $s2；集合 $(if ($gat) { $gat } else { '无' })；$ev；之后 G1 $(LocalText $a1)、G2 $(LocalText $a2)；记录 $r1 / $r2") (@($ok) -notcontains $false)
}

# ---- The night's end into the first-death Crossroads (lead, scale report): retail's death load
# picks Flashback_Hub_Main (DeathLoopLogic.lua:178 OnDeathLoadRequirements, Flashback01Unlocked:
# two completed runs, F_Boss01 reached this night, HecateHideAndSeekIntro01 not heard) ----
function ViewGuard([int]$Seat) {
    $l = GuestLine $Seat 'viewGuard '
    return [ordered]@{ line = $l; errors = [int](Field $l 'errors'); held = [int](Field $l 'heldOnError'); drops = "$(Field $l 'drops')" }
}
Section 'flashback' {
    Note "## flashback pre-state: preset P2 (two completed runs), this night reached F_Boss01; F_Combat02 cleared, puppet mode"
    $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P2', '--set', 'CurrentRun.RoomCountCache.F_Boss01=1',
        '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=nil')
    $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
    $null = Trio @('god', 'all', 'lock'); $null = Trio @('godkeep', 'off')
    $null = Trio @('env', 'clear'); $null = Trio @('god', 'all', 'off')
    $null = Trio @('hp', '1', 'max'); $null = Trio @('hp', '2', 'max')
    $e1, $e2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
    $vg1, $vg2 = (ViewGuard 1), (ViewGuard 2)

    Note "## flashback: seat 1 down, seat 2 lethal: the night ends; retail's death load picks Flashback_Hub_Main"
    $null = Trio @('hp', '1', '1'); $null = Trio @('hurt', '1', '5')
    $until = [DateTime]::UtcNow.AddSeconds(10)
    do { $d = ServerLine 'down'; if ((Field $d 'seats') -cmatch '(\A|,)1:down') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $null = Trio @('hp', '2', '1')
    $h = Trio @('hurt', '2', '5')
    $until = [DateTime]::UtcNow.AddSeconds(90)
    do { $hl = ServerLine 'hubLocal'; if ($hl -cmatch 'mode=local') { break }; $null = Trio @('talk', '2', 'advance') -Soft; Start-Sleep -Milliseconds 400 } while ([DateTime]::UtcNow -lt $until)
    $d = ServerLine 'down'
    $until = [DateTime]::UtcNow.AddSeconds(60)
    do {
        $a1, $a2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
        $p1, $p2 = (GuestLine 1 'hubPeers '), (GuestLine 2 'hubPeers ')
        if ($a1.mode -ceq 'local' -and $a2.mode -ceq 'local' -and [int](Field $p1 'drawn') -gt 0 -and [int](Field $p2 'drawn') -gt 0) { break }
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::UtcNow -lt $until)
    $wv1, $wv2 = (ViewGuard 1), (ViewGuard 2)
    $hs = ServerLine 'hubStream'
    Note "server: $hl | $hs"
    Note "guest 1: $(LocalText $a1) | $(GuestLine 1 'hubStream ') | $($wv1.line)"
    Note "guest 2: $(LocalText $a2) | $(GuestLine 2 'hubStream ') | $($wv2.line)"
    $ok = @((Check ($e1.mode -ceq 'view' -and $e2.mode -ceq 'view') "flashback pre: both guests follow the combat room (G1 $($e1.mode), G2 $($e2.mode))"),
        (Check ((Field $d 'ended') -cmatch '\A2:') "flashback: the night ended as seat 2 ($d)"),
        (Check ($hl -cmatch 'mode=local' -and $hl -cmatch 'map=Flashback_Hub_Main' -and $hl -cmatch 'entryMap=Flashback_Hub_Main') "flashback: the authority is in Flashback_Hub_Main, local mode, entered there ($hl)"),
        (Check ([int]$a1.entries -eq [int]$e1.entries + 1 -and [int]$a2.entries -eq [int]$e2.entries + 1 -and $a1.lastEntry -ceq 'Flashback_Hub_Main' -and $a2.lastEntry -ceq 'Flashback_Hub_Main') "flashback: each guest installed one entry commit of Flashback_Hub_Main (G1 $($e1.entries)->$($a1.entries)/$($a1.lastEntry), G2 $($e2.entries)->$($a2.entries)/$($a2.lastEntry); live run 45: resume only)"),
        (Check ($a1.mode -ceq 'local' -and $a2.mode -ceq 'local' -and $a1.localHub -ceq 'Flashback_Hub_Main' -and $a2.localHub -ceq 'Flashback_Hub_Main') "flashback: both guests in local mode in their own Flashback_Hub_Main (G1 $(LocalText $a1); G2 $(LocalText $a2))"),
        (Check ([int](Field $p1 'drawn') -gt 0 -and [int](Field $p2 'drawn') -gt 0) "flashback: each guest draws the other seat ($p1; $p2)"),
        (Check ($wv1.errors -eq $vg1.errors -and $wv1.held -eq $vg1.held -and $wv2.errors -eq $vg2.errors -and $wv2.held -eq $vg2.held -and $wv1.drops -ceq $vg1.drops -and $wv2.drops -ceq $vg2.drops) "flashback: viewGuard unchanged (G1 $($vg1.line) -> $($wv1.line); G2 $($vg2.line) -> $($wv2.line))"))
    Row '一夜结束 → 首次死亡的十字路口（Flashback_Hub_Main）' 'F_Combat02（木偶模式），预设 P2，本夜到过 F_Boss01' "席1 倒地、席2 受致死（$($h.result)）" ("$d；权威 $hl；G1 $(LocalText $a1)；G2 $(LocalText $a2)；木偶 $p1 / $p2；viewGuard $($wv1.line) / $($wv2.line)") (@($ok) -notcontains $false)
}

# ---- D089: concluding Flashback_Hub_Main is a main story sync point (gather ->
# flush -> shared dialogue HecateHideAndSeek03 -> authority runs ConcludeFlashback
# data steps once in the initiator's context -> Hub_Main entry commit -> every
# guest enters Hub_Main locally with SessionState.InFlashback=false) ----
Section 'flashback_end' {
    $npc = 'NPC_Hecate_Story_01'; $lines = 'HecateHideAndSeek03'
    Note "## flashback_end pre-state: CLI reset directly into Flashback_Hub_Main (P2, F_Boss01 visited, intro cleared)"
    $null = Trio @('reset', 'new', 'Flashback_Hub_Main', '--preset', 'P2', '--set', 'CurrentRun.RoomCountCache.F_Boss01=1',
        '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=nil')
    # Wait for authority and both guests in Flashback_Hub_Main local mode with InFlashback=true,
    # and advance the stock SetupFlashback01 intro narration on authority and both guests (polled, D053).
    $until = [DateTime]::UtcNow.AddSeconds(90)
    do {
        $hl0 = ServerLine 'hubLocal'
        $e1, $e2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
        $null = Trio @('talk', '1', 'advance') -Soft
        if ($hl0 -cmatch 'mode=local' -and $hl0 -cmatch 'map=Flashback_Hub_Main' -and $hl0 -cmatch 'flashback=true' -and
            $e1.mode -ceq 'local' -and $e1.localHub -ceq 'Flashback_Hub_Main' -and $e1.flashback -ceq 'true' -and
            $e2.mode -ceq 'local' -and $e2.localHub -ceq 'Flashback_Hub_Main' -and $e2.flashback -ceq 'true') { break }
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::UtcNow -lt $until)
    # Wait until SetupFlashback01 finished its intro narration (HecateHideAndSeekIntro01) on authority
    # and both guests, and Hecate is active everywhere (polled, D053).
    $until = [DateTime]::UtcNow.AddSeconds(60)
    $nr2 = $null
    do {
        $null = Trio @('talk', '1', 'advance') -Soft
        $n1 = Trio @('hub', 'next', '1') -Soft
        $n2 = Trio @('hub', 'next', '2') -Soft
        $tv1 = GuestLine 1 'talkView '
        $nr2 = Trio @('hub', 'near', '2', $npc) -Soft
        $authHec = ((Trio @('npc', 'list') -Soft).rows | Where-Object { "$_" -cmatch "name=$npc " })[0]
        $introAuth = (Read-State @('GameState.TextLinesRecord.HecateHideAndSeekIntro01'))['GameState.TextLinesRecord.HecateHideAndSeekIntro01']
        $introG1 = (Trio @('hub', 'get', '1', 'TextLinesRecord.HecateHideAndSeekIntro01') -Soft).reply
        $introG2 = (Trio @('hub', 'get', '2', 'TextLinesRecord.HecateHideAndSeekIntro01') -Soft).reply
        if ($nr2 -and $authHec -and "$introAuth" -ieq 'true' -and "$introG1" -cmatch 'value=true' -and "$introG2" -cmatch 'value=true' -and
            (Field $tv1 'shown') -ceq 'false' -and
            "$($n1.reply)" -cmatch 'playing=false' -and "$($n2.reply)" -cmatch 'playing=false') { break }
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::UtcNow -lt $until)
    # Move seat 1 far away from seat 2 (Hecate) so D089 gathering is observed before seat 1 arrives.
    $p2Pos = ServerPos 2
    $null = Trio @('hub', 'teleport', '1', "$($p2Pos.x + 800)", "$($p2Pos.y)")
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do {
        $p1Pos = ServerPos 1
        if ($p1Pos -and [Math]::Abs($p1Pos.x - $p2Pos.x) -ge 400) { break }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $until)
    $e1, $e2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
    $vg1, $vg2 = (ViewGuard 1), (ViewGuard 2)
    $hlBefore = ServerLine 'hubLocal'
    $concludesBefore = [int](Field $hlBefore 'concludes')
    $id0 = Field (TalkSyncLine) 'id'

    Note "## D089a seat 2 triggers $lines at $npc while seat 1 is far: gathering with D065/D066 prompt"
    $tk = Trio @('hub', 'talk', '2', $npc, $lines)
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do {
        $tl = TalkSyncLine
        $gv1, $gv2 = (GuestLine 1 'talkGatherView '), (GuestLine 2 'talkGatherView ')
        if ((Field $tl 'id') -cne $id0 -and $tl -cmatch 'state=gathering' -and $tl -cmatch 'missing=1:far' -and
            (Field $gv1 'shown') -ceq 'true' -and (Field $gv2 'shown') -ceq 'true') { break }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $until)
    $ok = @((Check ($hlBefore -cmatch 'map=Flashback_Hub_Main' -and $hlBefore -cmatch 'flashback=true' -and $e1.flashback -ceq 'true' -and $e2.flashback -ceq 'true') "D089 pre: authority and both guests in Flashback_Hub_Main with InFlashback=true ($hlBefore; G1 $(LocalText $e1); G2 $(LocalText $e2))"),
        (Check ($tl -cmatch "lines=$lines " -and $tl -cmatch 'initiator=2 ' -and $tl -cmatch 'state=gathering' -and $tl -cmatch 'missing=1:far') "D089a gathering as initiator seat 2, missing seat 1 far ($tl)"),
        (Check ((Field $gv1 'shown') -ceq 'true' -and (Field $gv2 'shown') -ceq 'true' -and (Field $gv2 'by') -ceq '2' -and (Field $gv2 'name') -ceq $lines) "D089a D065/D066 gather prompt shown on both guests (G1 $gv1; G2 $gv2)"))
    Row 'D089a 闪回结束：集合与提示' "CLI 前态进入 Flashback_Hub_Main（InFlashback=true），席2 在 $npc 旁，席1 远离（+800）" "席2 本地触发 $lines（trio hub talk 2 $npc $lines：$($tk.reply)）" ("权威 $tl；G1 $gv1；G2 $gv2") (@($ok) -notcontains $false)

    Note "## D089b seat 1 gathers -> flush -> shared $lines (initiator seat 2) -> ConcludeFlashback -> Hub_Main local mode"
    $nr1 = Trio @('hub', 'near', '1', $npc)
    $until = [DateTime]::UtcNow.AddSeconds(30)
    $s1 = $null; $s2 = $null
    do {
        $tlPlay = TalkSyncLine
        if ($tlPlay -cmatch 'state=failed') { break }
        $v1, $v2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
        if ((Field $v1 'shown') -ceq 'true' -and (Field $v1 'name') -ceq $lines) { $s1 = $v1 }
        if ((Field $v2 'shown') -ceq 'true' -and (Field $v2 'name') -ceq $lines) { $s2 = $v2 }
        if ($tlPlay -cmatch 'state=playing' -and $s1 -and $s2) { break }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $until)
    # Initiator (seat 2) advances all lines of HecateHideAndSeek03 until authority enters Hub_Main.
    $adv = 0
    $until = [DateTime]::UtcNow.AddSeconds(90)
    do {
        $hl = ServerLine 'hubLocal'
        $tlDone = TalkSyncLine
        if ($tlDone -cmatch 'state=failed') { break }
        if ($hl -cmatch 'mode=local' -and $hl -cmatch 'map=Hub_Main' -and $hl -cmatch 'flashback=false' -and $tlDone -cmatch 'state=done') { break }
        $v1, $v2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
        if ((Field $v1 'shown') -ceq 'true' -and (Field $v1 'name') -ceq $lines -and -not $s1) { $s1 = $v1 }
        if ((Field $v2 'shown') -ceq 'true' -and (Field $v2 'name') -ceq $lines -and -not $s2) { $s2 = $v2 }
        $null = Trio @('talk', '2', 'advance') -Soft
        $adv++
        Start-Sleep -Milliseconds 350
    } while ([DateTime]::UtcNow -lt $until)
    # Wait for both guests to install Hub_Main locally with InFlashback=false, puppets drawn > 0, hold released.
    $until = [DateTime]::UtcNow.AddSeconds(60)
    do {
        $a1, $a2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')
        $p1, $p2 = (GuestLine 1 'hubPeers '), (GuestLine 2 'hubPeers ')
        $m1, $m2 = (GuestLine 1 'hubMerge '), (GuestLine 2 'hubMerge ')
        if ($a1.mode -ceq 'local' -and $a2.mode -ceq 'local' -and $a1.localHub -ceq 'Hub_Main' -and $a2.localHub -ceq 'Hub_Main' -and
            $a1.flashback -ceq 'false' -and $a2.flashback -ceq 'false' -and
            [int](Field $p1 'drawn') -gt 0 -and [int](Field $p2 'drawn') -gt 0 -and
            (Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none') { break }
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::UtcNow -lt $until)
    $wv1, $wv2 = (ViewGuard 1), (ViewGuard 2)
    $authRec = (Read-State @("GameState.TextLinesRecord.$lines"))["GameState.TextLinesRecord.$lines"]
    $r1 = (Trio @('hub', 'get', '1', "TextLinesRecord.$lines")).reply
    $r2 = (Trio @('hub', 'get', '2', "TextLinesRecord.$lines")).reply
    $hl = ServerLine 'hubLocal'
    $tlDone = TalkSyncLine
    Note "server: $hl | $tlDone | authRec=$authRec"
    Note "guest 1: $(LocalText $a1) | $p1 | $m1 | $r1 | $($wv1.line)"
    Note "guest 2: $(LocalText $a2) | $p2 | $m2 | $r2 | $($wv2.line)"
    $ok = @((Check ($s1 -and $s2 -and (Field $s1 'by') -ceq '2' -and (Field $s2 'by') -ceq '2') "D089b both guests presented $lines with initiator=2 (G1 $s1; G2 $s2)"),
        (Check ($tlDone -cmatch 'state=done' -and $hl -cmatch 'mode=local' -and $hl -cmatch 'map=Hub_Main' -and $hl -cmatch 'flashback=false' -and [int](Field $hl 'concludes') -eq ($concludesBefore + 1)) "D089b authority concluded once and loaded Hub_Main ($hl; $tlDone; $adv advances)"),
        (Check ($a1.mode -ceq 'local' -and $a2.mode -ceq 'local' -and $a1.localHub -ceq 'Hub_Main' -and $a2.localHub -ceq 'Hub_Main' -and $a1.flashback -ceq 'false' -and $a2.flashback -ceq 'false' -and [int]$a1.entries -eq ([int]$e1.entries + 1) -and [int]$a2.entries -eq ([int]$e2.entries + 1) -and $a1.lastEntry -ceq 'Hub_Main' -and $a2.lastEntry -ceq 'Hub_Main') "D089b both guests entered Hub_Main locally with InFlashback=false (G1 $(LocalText $a1); G2 $(LocalText $a2))"),
        (Check ([int](Field $p1 'drawn') -gt 0 -and [int](Field $p2 'drawn') -gt 0 -and (Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none') "D089b puppets drawn > 0 and merge holds released (G1 $p1 $m1; G2 $p2 $m2)"),
        (Check ("$authRec" -ieq 'true' -and "$r1" -cmatch 'value=true' -and "$r2" -cmatch 'value=true') "D089b world TextLinesRecord.$lines=true on authority and both guests (auth=$authRec; G1 $r1; G2 $r2)"),
        (Check ($wv1.errors -eq $vg1.errors -and $wv1.held -eq $vg1.held -and $wv2.errors -eq $vg2.errors -and $wv2.held -eq $vg2.held -and $wv1.drops -ceq $vg1.drops -and $wv2.drops -ceq $vg2.drops) "D089b viewGuard unchanged (G1 $($vg1.line) -> $($wv1.line); G2 $($vg2.line) -> $($wv2.line))"))
    Row 'D089b 闪回结束：执行与全队进入 Hub_Main' 'D089a 后态（集合中）' "席1 到 $npc 旁（$($nr1.reply)）；席2 推进对话（trio talk 2 advance × $adv）" ("权威 $hl；$tlDone；G1 $(LocalText $a1)；G2 $(LocalText $a2)；木偶 $p1 / $p2；记录 auth=$authRec / $r1 / $r2；viewGuard $($wv1.line) / $($wv2.line)") (@($ok) -notcontains $false)
}

Section 'night' {
    Note "## night pre-state: F_Combat02 cleared (puppet mode), both seats standing at full health"
    $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P1-pre')
    $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
    $null = Trio @('god', 'all', 'lock'); $null = Trio @('godkeep', 'off')
    $null = Trio @('env', 'clear'); $null = Trio @('god', 'all', 'off')
    $null = Trio @('hp', '1', 'max'); $null = Trio @('hp', '2', 'max')
    $e1, $e2 = (GuestLocal 'guest1'), (GuestLocal 'guest2')

    Note "## night: seat 1 down, then seat 2 takes lethal damage (the last seat down is the night's hero)"
    $null = Trio @('hp', '1', '1'); $null = Trio @('hurt', '1', '5')
    $until = [DateTime]::UtcNow.AddSeconds(10)
    do { $d = ServerLine 'down'; if ((Field $d 'seats') -cmatch '(\A|,)1:down') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $null = Trio @('hp', '2', '1')
    $h = Trio @('hurt', '2', '5')
    $until = [DateTime]::UtcNow.AddSeconds(60)
    do { $hl = ServerLine 'hubLocal'; if ($hl -cmatch 'mode=local') { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $d = ServerLine 'down'
    $until = [DateTime]::UtcNow.AddSeconds(60)
    do { $a1, $a2 = (GuestLocal 'guest1'), (GuestLocal 'guest2'); if ($a1.mode -ceq 'local' -and $a2.mode -ceq 'local') { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    # The night the guests run on is the authority's (retail KillHero writes KilledByName,
    # DeathLoopLogic.lua:38; trio hurt has no attacker, so the night's depth is compared).
    $auth = Read-State @('CurrentRun.RunDepthCache', 'CurrentRun.KilledByName', 'GameState.LastKilledByName')
    $c1, $c2 = (Trio @('hub', 'get', '1', 'CurrentRun.RunDepthCache')).reply, (Trio @('hub', 'get', '2', 'CurrentRun.RunDepthCache')).reply
    $hp1, $hp2 = (Trio @('hub', 'get', '1', 'CurrentRun.Hero.Health')).reply, (Trio @('hub', 'get', '2', 'CurrentRun.Hero.Health')).reply
    $ok = @((Check ($e1.mode -ceq 'view' -and $e2.mode -ceq 'view') "night pre: both guests follow the combat room (G1 $($e1.mode), G2 $($e2.mode))"),
        (Check ((Field $d 'ended') -ceq '2:all-down' -and (Field $d 'killHeroAs') -ceq '2') "night: the night ended because every seat is down, the last one (seat 2) is its hero ($d)"),
        (Check ($hl -cmatch 'mode=local' -and $hl -cmatch 'map=Hub_Main') "night: the authority is back in the Crossroads, local mode ($hl)"),
        (Check ($a1.mode -ceq 'local' -and $a2.mode -ceq 'local' -and [int]$a1.installs -gt [int]$e1.installs -and [int]$a2.installs -gt [int]$e2.installs -and $a1.localHub -ceq 'Hub_Main' -and $a2.localHub -ceq 'Hub_Main') "night: both guests installed the hub state and run their own Crossroads (G1 $(LocalText $a1); G2 $(LocalText $a2))"),
        (Check ($auth['CurrentRun.RunDepthCache'] -and "$c1" -cmatch "value=$($auth['CurrentRun.RunDepthCache'])\b" -and "$c2" -cmatch "value=$($auth['CurrentRun.RunDepthCache'])\b") "night: both guests run on the authority's night (depth $($auth['CurrentRun.RunDepthCache']); $c1; $c2; killed by $($auth['CurrentRun.KilledByName'])/$($auth['GameState.LastKilledByName']))"))
    Note "the heroes in the hub: $hp1 | $hp2"
    Row '一夜结束 → 本地十字路口' 'F_Combat02（木偶模式），两席满血' "席1 倒地（hp 1 1；hurt 1 5），席2 受致死（hp 2 1；hurt 2 5）（$($h.result)）" ("$d；权威 $hl；G1 $(LocalText $a1)；G2 $(LocalText $a2)；本夜深度 $($auth['CurrentRun.RunDepthCache'])（访客 $c1 / $c2），凶手 $($auth['CurrentRun.KilledByName'])；英雄生命 $hp1 / $hp2") (@($ok) -notcontains $false)
}

# ---- H7 (main story gift): perseat's team gift in local mode (docs/research/hub-local.md §4) ----
Section 'h7gift' {
    $lines = 'HecateGift01'; $res = 'GiftPoints'
    Note "## H7e pre-state: both guests local in Hub_Main next to Hecate; each seat holds 1 $res"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $null = Trio @('wallet', 'set', '1', $res, '1'); $null = Trio @('wallet', 'set', '2', $res, '1')
    $null = WaitCheck 1 { param($c) $c.checks -ge 3 } 60
    $null = WaitCheck 2 { param($c) $c.checks -ge 3 } 60
    $null = Trio @('hub', 'near', '1', 'NPC_Hecate_01'); $null = Trio @('hub', 'near', '2', 'NPC_Hecate_01')
    $w1, $w2 = (Wallet 1 $res), (Wallet 2 $res)

    Note "## H7e seat 1 gives Hecate $lines (a main story tier) in its Crossroads: the team's gift, its dialogue shared"
    $id0 = Field (TalkSyncLine) 'id'
    $gv = Trio @('hub', 'gift', '1', 'NPC_Hecate_01', $res, $lines)
    # This request's own sync point (a new id; live run 40 read the previous one's state).
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $tl = TalkSyncLine; if ((Field $tl 'id') -cne $id0 -and $tl -cmatch 'state=(playing|done|failed)') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $s1, $s2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
    $adv = 0
    $until = [DateTime]::UtcNow.AddSeconds(60)
    # The initiator advances; a choice line takes every seat's vote (D057).
    $statusMid = $null
    do {
        $tl = TalkSyncLine
        if ($tl -cmatch 'state=(done|failed)') { break }
        # Each window's line while shown (live run 41 sampled once, before the first line).
        $v1, $v2 = (GuestLine 1 'talkView '), (GuestLine 2 'talkView ')
        if ((Field $v1 'shown') -ceq 'true' -and (Field $s1 'shown') -cne 'true') { $s1 = $v1 }
        if ((Field $v2 'shown') -ceq 'true' -and (Field $s2 'shown') -cne 'true') { $s2 = $v2 }
        $null = Trio @('talk', '1', 'advance') -Soft
        $null = Trio @('talk', '1', 'vote', '1') -Soft; $null = Trio @('talk', '2', 'vote', '1') -Soft
        $adv++
        if ($adv -eq 10) { $statusMid = Trio @('talk', 'status') -Soft }
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::UtcNow -lt $until)
    if ($statusMid) { Note ("dialog on the authority mid-way: " + "$($statusMid.header) | $($statusMid.rows -join ' | ')") }
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $m1, $m2 = (GuestLine 1 'hubMerge '), (GuestLine 2 'hubMerge '); if ((Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none') { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $until)
    $gs = Trio @('gift', 'status') -Soft
    $ts = Trio @('talk', 'status') -Soft
    Note ("dialog on the authority at the end: " + "$($ts.header) | $($ts.rows -join ' | ')")
    $a1, $a2 = (Wallet 1 $res), (Wallet 2 $res)
    $r1, $r2 = (Trio @('hub', 'get', '1', "TextLinesRecord.$lines")).reply, (Trio @('hub', 'get', '2', "TextLinesRecord.$lines")).reply
    $ok = @((Check ($tl -cmatch 'state=done' -and $tl -cmatch "lines=$lines ") "H7e the team gift ran as a sync point ($tl; $adv advances)"),
        (Check ((Field $s1 'shown') -ceq 'true' -and (Field $s2 'shown') -ceq 'true') "H7e both guests presented its dialogue ($s1; $s2)"),
        (Check ($a1 -eq $w1 - 1 -and $a2 -eq $w2 - 1) "H7e each seat paid its share (seat 1 $w1 -> $a1, seat 2 $w2 -> $a2)"),
        (Check ("$r1" -cmatch 'value=true' -and "$r2" -cmatch 'value=true') "H7e both guests hold the gift's dialogue record ($r1; $r2)"),
        (Check ((Field $m1 'open') -ceq 'none' -and (Field $m2 'open') -ceq 'none') "H7e holds ended ($m1; $m2)"))
    Row 'H7e 主线送礼（本地模式）' "两访客本地 Hub_Main 在赫卡忒旁；各有 1 $res" "席1 本地送 $lines（主线档，trio hub gift 1：原版 GiveGift 被本地门禁转为团队送礼请求）（$($gv.reply)）；席1 推进对话" ("权威 $tl；$($gs.rows -join ' ')；席1 $res $w1->$a1、席2 $w2->$a2；访客记录 $r1 / $r2；保持 $m1 / $m2") (@($ok) -notcontains $false)
}

# ---- H3: presence relay (docs/research/hub-local.md §3, §6 H3; D073 display data) ----
Section 'h3' {
    Note "## H3 pre-state: both guests local in Hub_Main"
    $null = Trio @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '60')
    $p2 = WaitPeer 'guest2' { param($s) $s.drawn -ge 1 }
    $p1 = WaitPeer 'guest1' { param($s) $s.drawn -ge 1 }
    $ok = @((Check ($p1.drawn -eq 1 -and $p2.drawn -eq 1) "H3 pre: each guest draws the other seat ($($p1.line); $($p2.line))"))

    Note "## H3a seat 1 moves locally (trio hub teleport)"
    $start = ServerPos 1
    $tx, $ty = ($start.x + 300), $start.y
    $r = Trio @('hub', 'teleport', '1', "$tx", "$ty")
    $p2 = WaitPeer 'guest2' { param($s) $s.puppets -cmatch "peer:1:\d+:(-?\d+),(-?\d+)" -and [Math]::Abs([int]$Matches[1] - $tx) -le 2 -and [Math]::Abs([int]$Matches[2] - $ty) -le 2 }
    $server = ServerPos 1
    $ok += Check ($p2.puppets -cmatch "peer:1:\d+:(-?\d+),(-?\d+)" -and [Math]::Abs([int]$Matches[1] - $tx) -le 2 -and [Math]::Abs([int]$Matches[2] - $ty) -le 2) "H3a guest 2 draws seat 1 at ($tx,$ty) ($($p2.line))"
    $ok += Check ($server.map -ceq 'Hub_Main' -and [Math]::Abs($server.x - $tx) -le 2) "H3a server has seat 1's new position ($($server.line))"
    Row 'H3a 位置中转' "两访客本地 Hub_Main，互相可见；席 1 在 ($($start.x),$($start.y))" "trio hub teleport 1 $tx $ty（席 1 本地英雄）" ("服务器 $($server.line)；G2 $($p2.line)") (@($ok) -notcontains $false)

    Note "## H3b seat 1 changes map locally (trio hub switch 1 Hub_PreRun)"
    $r = Trio @('hub', 'switch', '1', 'Hub_PreRun')
    $p1 = WaitPeer 'guest1' { param($s) $s.localHub -ceq 'Hub_PreRun' } 30
    $p2 = WaitPeer 'guest2' { param($s) $s.drawn -eq 0 }
    $server = ServerPos 1
    $ok = @((Check ($p1.localHub -ceq 'Hub_PreRun') "H3b guest 1 is in its own Hub_PreRun ($($p1.line))"),
        (Check ($p2.drawn -eq 0) "H3b guest 2 no longer draws seat 1 ($($p2.line))"),
        (Check ($server.map -ceq 'Hub_PreRun') "H3b server: seat 1 on Hub_PreRun ($($server.line))"))
    Row 'H3b 换图不可见' 'H3a 的后态（两席同在 Hub_Main）' "trio hub switch 1 Hub_PreRun（席 1 本地原版 Hub 内门）（$($r.reply)）" ("G1 本地图 $($p1.localHub)；G2 $($p2.line)；服务器 $($server.line)") (@($ok) -notcontains $false)
}

Save-Rows
Note "`nfailures: $($script:failures.Count)"
# Dot-sourced (tools/trio/live-serialcheck-hub.ps1 runs more sections after these): no exit.
if ($script:failures.Count -and $MyInvocation.InvocationName -ne '.') { exit 1 }
