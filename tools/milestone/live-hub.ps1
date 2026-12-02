# Crossroads (hub) live readbacks on the resident trio (M0 G4, docs/milestone.md §8).
# Every section is pre-state (reset new Hub_* / checkpoint, CLI only) -> one
# action -> post-state read back on the server and both guests (D035/D038/D053,
# docs/testing.md rule 9: puppets drawn, viewGuard errors +0).
#   .\tools\h2t.ps1 trio run --owner hub --expect 20m --cmd "& .\tools\milestone\live-hub.ps1 -Out <dir> [-Only explore,...]"
# Output: <Out>\live.md, <Out>\readbacks.json, <Out>\videos.json, <Out>\files\ (status files at each step).
param([string]$Out = "$env:TEMP\h2t-hub", [string[]]$Only = @('explore'), [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Out 'files') | Out-Null
. "$PSScriptRoot\live-common.ps1"
$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
$videos = New-Object Collections.Generic.List[object]
if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }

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

function Section([string]$Label, [scriptblock]$Body) {
    if ($Only -notcontains $Label -and $Only -notcontains 'all') { return }
    Note "`n# section $Label"
    $before = $script:failures.Count
    if (!$NoRecord) { $null = Trio @('record', 'start', "hub-$Label") -Soft }
    try { & $Body } catch { Note "**ERROR** $Label`: $($_.Exception.Message)"; $script:failures += "$Label error" }
    finally {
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

# Server status lines (status.txt) by their first word.
function ServerLine([string]$Word) {
    return @((ProfileFile 'server' 'status.txt') -split "`r?`n" | Where-Object { $_.StartsWith("$Word ", [StringComparison]::Ordinal) })[0]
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
        installs = Field $hub 'installs'; leaves = Field $hub 'leaves'; errors = Field $hub 'errors'; error = Field $hub 'error'
        gateMode = Field $mode 'mode'; localPassed = Field $mode 'localPassed'; platform = Field $platform 'total'; persist = Field $persist 'total'
        localUnits = Field $enemies 'count'; view = GuestView $Guest }
}
function LocalText($l) { return "mode=$($l.mode) map=$($l.localHub) kind=$($l.kind) installs=$($l.installs) leaves=$($l.leaves) gate=$($l.gateMode) passed=$($l.localPassed) localUnits=$($l.localUnits) platform=$($l.platform) persist=$($l.persist) err=$($l.errors)/$($l.error)" }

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
        $line = @((ProfileFile 'server' 'status.txt') -split "`r?`n" | Where-Object { $_.StartsWith("hubStream seat=$seat ", [StringComparison]::Ordinal) })[0]
        $streams += "席$seat 提交延迟=$(Field $line 'lastCommitMs')ms 峰值=$(Field $line 'peak')B/s 预算=$(Field $line 'budget')B/s 已发=$(Field $line 'sent')B nack=$(Field $line 'nacks')"
        $ok += Check ((Field $line 'committed') -cne 'none' -and [int](Field $line 'peak') -le [int](Field $line 'budget') + 9000) "H2a seat $seat stream ($line)"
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

Save-Rows
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
