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

function ProfileFile([string]$Instance, [string]$Name) {
    $path = "$package\$Instance\profile\Hades2Together\$Name"
    if (Test-Path -LiteralPath $path) { return ([IO.File]::ReadAllText($path)).Trim() } else { return '' }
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

Save-Rows
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
