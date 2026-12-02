# Test-only: dual reload / reset / checkpoint / fingerprint (docs/dual-instance.md,
# "Fast loop"). Dot-sourced by dual.ps1 after its helpers; returns objects.
. "$PSScriptRoot/plugin.ps1"

function Get-DualPluginPath($Info, [string]$Name) {
    return "$($Info.Root)\$Name\Ship\ReturnOfModding\plugins\MuGdxy-Hades2Together"
}

# The view-status.txt lines of the guest as key -> fields (first word = key).
function Get-DualViewStatus($Info, [string]$Guest = 'guest') {
    $text = Read-DualText "$($Info.Root)\$Guest\profile\Hades2Together\view-status.txt"
    $lines = @{}
    if (!$text -or $text -notmatch '(?m)^viewStatus=complete') { return $null }
    foreach ($line in $text -split "\r?\n") {
        if ($line -cmatch '\A(\w+)(?:=(\S+))?(?: (.*))?\z') {
            # "view=2 utc=..." (first line) and "view rate=..." share a key: a
            # "<key> <fields>" line wins over a "<key>=<value>" line.
            $key = $Matches[1]
            $valueForm = [bool]$Matches[2]
            $fields = Read-DualFields $line
            if ($valueForm) { $fields['value'] = $Matches[2] }
            if ($lines.ContainsKey($key) -and ($valueForm -or !$lines[$key].Contains('value'))) { continue }
            $lines[$key] = $fields
        }
    }
    return $lines
}

function Get-DualSum($Fields) {
    $sum = 0
    foreach ($key in @($Fields.Keys)) { if ($key -cne 'total' -and $Fields[$key] -cmatch '\A\d+\z') { $sum += [int]$Fields[$key] } }
    return $sum
}

# Guest counters that a reset compares as deltas against the baseline taken
# at the end of the reset (the gate keeps its counters, see guest-probe.lua).
function Get-DualGuestCounters($View) {
    if (!$View) { return $null }
    return [ordered]@{
        gateRejected = Get-DualSum $View.gateRejected
        gatePersist = [int]$View.gatePersist.total
        gatePlatform = [int]$View.gatePlatform.total
        gateStartFailed = [int]$View.gateStart.failed
        gateFollows = [int]$View.gateFollow.follows
    }
}

# A readback count; a field an older probe does not write counts 0.
function ConvertTo-DualCount($Value) { if ("$Value" -cmatch '\A\d+\z') { return [long]"$Value" } else { return 0 } }

function Get-DualFingerprint($Info) {
    $authority = Read-DualFields ((Read-DualText "$($Info.Root)\authority\profile\Hades2Together\dual-fingerprint.txt") -replace '\Afp ', '')
    $probe = Read-DualFields (Read-DualText "$($Info.Root)\guest\profile\Hades2Together\dual-probe-state.txt")
    $view = Get-DualViewStatus $Info
    $guest = [ordered]@{
        connection = $probe.connection; seat = $probe.seat; probe = $probe.probe; build = $probe.build
        reload = $probe.reload; rebound = $probe.rebound; reset = $probe.reset; gateTop = $probe.gateTop
        schema = $probe.schema; refused = $probe.refused
    }
    if ($view) {
        $guest.localRoom = $view.localRoom.value
        $guest.viewRoom = $view.view.room
        $guest.viewInst = $view.view.inst
        $guest.alignedInst = $view.seatAlign.inst
        $guest.viewReceived = $view.view.received
        $guest.puppets = $view.puppets.count
        $guest.ownSamples = $view.ownSeat.samples
        $guest.gateInstalled = $view.gate.installed
        $guest.viewLocalForeign = $view.viewLocal.foreign
        $guest.viewLocalSubset = $view.viewLocal.subset
        $guest.viewSendRefused = $view.viewSend.refused
        $counters = Get-DualGuestCounters $view
        $guest.counters = $counters
        $baselinePath = "$($Info.Root)\dual-guest-baseline.json"
        if (Test-Path -LiteralPath $baselinePath) {
            $baseline = [IO.File]::ReadAllText($baselinePath) | ConvertFrom-Json
            $delta = [ordered]@{}
            foreach ($key in @($counters.Keys)) { $delta[$key] = $counters[$key] - [int]$baseline.$key }
            $guest.sinceReset = $delta
        }
    }
    return [ordered]@{ authority = $authority; guest = $guest }
}

function Get-DualLogTail($Info, [string]$Name, [long]$Offset) {
    $log = "$($Info.Root)\$Name\Ship\ReturnOfModding\LogOutput.log"
    if (!(Test-Path -LiteralPath $log)) { return @() }
    $stream = [IO.File]::Open($log, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        if ($Offset -gt $stream.Length) { $Offset = 0 }
        $null = $stream.Seek($Offset, [IO.SeekOrigin]::Begin)
        $reader = New-Object IO.StreamReader($stream)
        return @($reader.ReadToEnd() -split "\r?\n" | Where-Object { $_ -match 'Lua reloaded|Lua load failed|rebind failed|guest gate failed' })
    } finally { $stream.Dispose() }
}

function Get-DualLogLength($Info, [string]$Name) {
    $log = "$($Info.Root)\$Name\Ship\ReturnOfModding\LogOutput.log"
    if (Test-Path -LiteralPath $log) { return (Get-Item -LiteralPath $log).Length }
    return 0
}

function Invoke-DualReload($Info) {
    $repo = (Get-Item "$PSScriptRoot/../..").FullName
    $build = Get-DualBuild $repo
    $running = @{}
    foreach ($name in $script:DualNames) { $running[$name] = Get-DualProcess $Info $name }
    $before = Get-DualFingerprint $Info
    $offsets = @{}
    foreach ($name in $script:DualNames) { $offsets[$name] = Get-DualLogLength $Info $name }
    $started = [DateTime]::UtcNow
    $written = [ordered]@{}
    foreach ($name in $script:DualNames) {
        $files = Get-DualPluginFiles $repo $name ([int]($Info.Endpoint -split ':')[1]) ([bool]$Info.GuestView) $build
        $written[$name] = @(Write-DualPluginFiles (Get-DualPluginPath $Info $name) $files)
    }
    $result = [ordered]@{ build = $build; written = $written; pids = [ordered]@{} }
    foreach ($name in $script:DualNames) { $result.pids[$name] = if ($running[$name]) { $running[$name].Id } else { $null } }
    if (!$running.authority -or !$running.guest) {
        $result.state = 'synced'
        $result.note = 'Not both instances are running; the files take effect at the next dual start.'
        return $result
    }
    # Another branch layout changed the coordinator (src/reload.lua), which a hot
    # reload cannot replace: the synced files take effect after dual stop / dual start.
    if (Test-DualCoordinatorChanged $written) {
        $result.state = 'restart-required'
        $result.note = 'src/reload.lua changed: run dual stop, then dual start, to load the synced files.'
        return $result
    }
    # Both loaders rerun main.lua on the changed files; wait for a newer
    # generation on each side and the authority probe's new build stamp.
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    $synced = $null
    do {
        Start-Sleep -Milliseconds 300
        $after = Get-DualFingerprint $Info
        $authorityDone = $after.authority.reload -cmatch '\A\d+\z' -and $before.authority.reload -ne $after.authority.reload -and
            $after.authority.build -ceq $build -and $after.authority.synced -cne $before.authority.synced
        $guestDone = $after.guest.reload -cmatch '\A\d+\z' -and $before.guest.reload -ne $after.guest.reload
        # The running copy refused the files: the resident state schema changed (src/reload.lua).
        $refused = @('authority', 'guest' | Where-Object { (ConvertTo-DualCount $after[$_].refused) -gt (ConvertTo-DualCount $before[$_].refused) })
    } while ([DateTime]::UtcNow -lt $deadline -and !($authorityDone -and $guestDone) -and !$refused.Count)
    if ($refused.Count) {
        $result.state = 'restart-required'
        $result.refused = $refused
        $result.note = 'resident state schema changed (src/reload.lua STATE_SCHEMA): the running copies refused the hot reload; run dual stop, then dual start, to load the synced files.'
        return $result
    }
    $result.ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
    $result.before = [ordered]@{ authority = $before.authority.reload; guest = $before.guest.reload }
    $result.after = [ordered]@{ authority = $after.authority.reload; guest = $after.guest.reload }
    $result.authority = [ordered]@{ build = $after.authority.build; synced = $after.authority.synced; probe = $after.authority.probe
        rebound = $after.authority.rebound; worldView = $after.authority.worldView; hitsTop = $after.authority.hitsTop; seatScope = $after.authority.seatScope }
    $result.guest = [ordered]@{ build = $after.guest.build; probe = $after.guest.probe; rebound = $after.guest.rebound; gateTop = $after.guest.gateTop
        connection = $after.guest.connection; seat = $after.guest.seat }
    $result.log = [ordered]@{}
    foreach ($name in $script:DualNames) { $result.log[$name] = @(Get-DualLogTail $Info $name $offsets[$name] | Select-Object -Last 6) }
    $result.samePids = [bool]((Get-DualProcess $Info 'authority').Id -eq $result.pids.authority -and (Get-DualProcess $Info 'guest').Id -eq $result.pids.guest)
    $failed = @($result.log.Values | ForEach-Object { $_ } | Where-Object { $_ -match 'Lua load failed|rebind failed' })
    $result.state = if (!($authorityDone -and $guestDone)) { 'timeout' } elseif ($failed.Count) { 'failed' } else { 'reloaded' }
    return $result
}

function Invoke-DualReset($Info, [string]$Target, [int]$TimeoutSeconds = 150) {
    foreach ($name in $script:DualNames) { if (!(Get-DualProcess $Info $name)) { throw "The $name instance is not running." } }
    $started = [DateTime]::UtcNow
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $before = Get-DualFingerprint $Info
    # Stop any own-seat script (an id alone releases the stock pad).
    if ($Info.GuestView) { $null = Write-DualOwnInput $Info @() }
    $statusPath = "$($Info.Root)\authority\profile\Hades2Together\dual-reset-status.txt"
    Write-DualControl $Info @("reset $Target $id")
    $deadline = $started.AddSeconds($TimeoutSeconds)
    $status = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 200
        $status = Read-DualText $statusPath
        if ($status -cmatch "\A(ready|failed) id=$id ") { break }
    }
    if ($status -cnotmatch "\Aready id=$id ") { throw "dual reset $Target did not get ready: $status" }
    $authorityReady = [DateTime]::UtcNow
    $fields = Read-DualFields $status
    # The guest follows the authority (Gate.follow) into the same room and aligns its seat.
    $guestAligned = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        $now = Get-DualFingerprint $Info
        $g = $now.guest
        if ($g.connection -ceq 'joined' -and $g.localRoom -ceq $fields.map -and $g.viewRoom -ceq $fields.map -and
            $g.viewInst -and $g.viewInst -cne $before.guest.viewInst -and $g.alignedInst -ceq $g.viewInst) { $guestAligned = [DateTime]::UtcNow; break }
        Start-Sleep -Milliseconds 200
    }
    if (!$guestAligned) { throw "The guest did not follow into $($fields.map) (last: $((Get-DualFingerprint $Info).guest | ConvertTo-Json -Compress))." }
    $command = Write-DualCommand $Info 'reset'
    $cleared = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 150
        if ((Read-DualFields (Read-DualText "$($Info.Root)\guest\profile\Hades2Together\dual-probe-state.txt")).reset -ceq "$command") { $cleared = $true; break }
    }
    if (!$cleared) { throw 'The guest probe did not confirm the counter reset.' }
    Start-Sleep -Milliseconds 300
    $view = Get-DualViewStatus $Info
    [IO.File]::WriteAllText("$($Info.Root)\dual-guest-baseline.json", ((Get-DualGuestCounters $view) | ConvertTo-Json -Compress))
    $done = [DateTime]::UtcNow
    [IO.File]::AppendAllText("$($Info.Root)\dual-events.txt", ("{0} reset {1} id={2} ms={3}`r`n" -f $done.ToString('o'), $Target, $id, [int]($done - $started).TotalMilliseconds))
    return [ordered]@{
        state = 'ready'; target = $Target; id = $id; map = $fields.map; phase = $fields.phase; from = $fields.from; kills = $fields.kills
        ms = [ordered]@{ authority = [int]($authorityReady - $started).TotalMilliseconds; guestAligned = [int]($guestAligned - $started).TotalMilliseconds
            total = [int]($done - $started).TotalMilliseconds }
        authorityStatus = $status
        fingerprint = Get-DualFingerprint $Info
    }
}

function Invoke-DualCheckpoint($Info, [string[]]$Words) {
    if (!(Get-DualProcess $Info 'authority')) { throw 'The authority instance is not running.' }
    if ($Words.Count -eq 1 -and $Words[0] -ceq 'list') {
        $status = Read-DualFields (Read-DualText "$($Info.Root)\authority\profile\Hades2Together\dual-reset-status.txt")
        return [ordered]@{ checkpoints = $status.checkpoints; entry = $status.entry; captures = $status.captures }
    }
    if ($Words.Count -ne 2 -or $Words[0] -cne 'save' -or $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,40}\z' -or $Words[1] -ceq 'safe') {
        throw 'Use dual checkpoint save <name> | dual checkpoint list (name: letters, digits, _; not safe).'
    }
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $path = "$($Info.Root)\authority\profile\Hades2Together\dual-checkpoint-status.txt"
    Write-DualControl $Info @("checkpoint save $($Words[1]) $id")
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 200
        $line = Read-DualText $path
        if ($line -cmatch "\A(saved|failed) id=$id ") {
            if ($line -cmatch '\Afailed ') { throw "dual checkpoint save failed: $line" }
            return [ordered]@{ checkpoint = $line; fingerprint = Get-DualFingerprint $Info }
        }
    }
    throw 'The authority did not answer the checkpoint request within 10 s.'
}

# Fingerprint fields that differ between two otherwise equal states, and why
# (docs/dual-instance.md, "Fingerprint"):
#   reload*, rebound, build, synced, probe   which code is loaded, not game state
#   roomId, viewInst, alignedInst            room instance serials only grow
#   mapLoads, syncHolds, resets              per-process counters of loads
#   reset                                    id of the last guest counter reset
#   viewReceived, ownSamples, counters       cumulative since the process start
#                                            (sinceReset carries the deltas)
$script:DualFingerprintAllowed = @{
    # depth/history: reset safe walks a random stock night to F_Reprieve01 (tools/dual/night.lua), a fresh start does not.
    authority = @('reload', 'reloadAt', 'rebound', 'build', 'synced', 'probe', 'roomId', 'mapLoads', 'syncHolds', 'resets', 'depth', 'history')
    guest = @('reload', 'rebound', 'build', 'probe', 'reset', 'viewInst', 'alignedInst', 'viewReceived', 'ownSamples', 'counters')
}
# After a fight the per-fight counts differ from round to round.
$script:DualFingerprintCombat = @{ authority = @('hits', 'hurts'); guest = @() }

function ConvertTo-DualFlat($Value, [string]$Prefix) {
    $flat = [ordered]@{}
    if ($null -eq $Value) { return $flat }
    $pairs = if ($Value -is [Collections.IDictionary]) { $Value.GetEnumerator() | ForEach-Object { , @($_.Key, $_.Value) } }
        else { $Value.PSObject.Properties | ForEach-Object { , @($_.Name, $_.Value) } }
    foreach ($pair in $pairs) {
        $key = if ($Prefix) { "$Prefix.$($pair[0])" } else { [string]$pair[0] }
        if ($pair[1] -is [Collections.IDictionary] -or $pair[1] -is [Management.Automation.PSCustomObject]) {
            foreach ($inner in (ConvertTo-DualFlat $pair[1] $key).GetEnumerator()) { $flat[$inner.Key] = $inner.Value }
        } else { $flat[$key] = if ($null -eq $pair[1]) { $null } else { [string]$pair[1] } }
    }
    return $flat
}

$script:DualAmbientEnemies = @('ShadeMerc')
function Test-DualAmbientOnly([string]$Names) {
    if (!$Names -or $Names -ceq 'none') { return $true }
    foreach ($entry in $Names -split ',') { if ($script:DualAmbientEnemies -cnotcontains ($entry -split ':')[0]) { return $false } }
    return $true
}

# Differences between two fingerprints (Get-DualFingerprint objects or their
# JSON round trip) outside the allowed fields. Combat: also allow the per-fight counts.
function Compare-DualFingerprint($Reference, $Current, [switch]$Combat) {
    $differences = @()
    $allowedCount = 0
    foreach ($side in 'authority', 'guest') {
        $allowed = @($script:DualFingerprintAllowed[$side])
        if ($Combat) { $allowed += $script:DualFingerprintCombat[$side] }
        $ref = ConvertTo-DualFlat $Reference.$side ''
        $cur = ConvertTo-DualFlat $Current.$side ''
        $keys = @($ref.Keys) + @($cur.Keys) | Select-Object -Unique
        foreach ($key in $keys) {
            if ($ref[$key] -ceq $cur[$key]) { continue }
            # F_Reprieve01 places a random number of ambient ShadeMerc on every
            # StartRoom (also at boot); compared only when other enemies are present.
            if ($side -eq 'authority' -and $key -in 'enemies', 'enemyNames' -and
                (Test-DualAmbientOnly $ref['enemyNames']) -and (Test-DualAmbientOnly $cur['enemyNames'])) { $allowedCount++; continue }
            # Deltas since a reset exist only after one (a fresh start has none).
            if ($key -like 'sinceReset.*' -and ($null -eq $ref[$key] -or $null -eq $cur[$key])) { $allowedCount++; continue }
            if ($allowed -ccontains ($key -split '\.')[0]) { $allowedCount++; continue }
            $differences += [ordered]@{ field = "$side.$key"; reference = $ref[$key]; current = $cur[$key] }
        }
    }
    return [ordered]@{ equal = ($differences.Count -eq 0); differences = $differences; allowedDifferences = $allowedCount }
}

function Invoke-DualFingerprint($Info, [string[]]$Words) {
    $store = "$($Info.Root)\fingerprints"
    if ($Words.Count -eq 0) { return Get-DualFingerprint $Info }
    if ($Words[0] -ceq 'save' -and $Words.Count -eq 2 -and $Words[1] -cmatch '\A[A-Za-z0-9_]{1,40}\z') {
        $null = New-Item -ItemType Directory -Path $store -Force
        $fingerprint = Get-DualFingerprint $Info
        [IO.File]::WriteAllText("$store\$($Words[1]).json", ($fingerprint | ConvertTo-Json -Depth 6))
        return [ordered]@{ saved = $Words[1]; fingerprint = $fingerprint }
    }
    if ($Words[0] -ceq 'compare' -and $Words.Count -in 2, 3 -and $Words[1] -cmatch '\A[A-Za-z0-9_]{1,40}\z' -and ($Words.Count -eq 2 -or $Words[2] -ceq 'combat')) {
        $path = "$store\$($Words[1]).json"
        if (!(Test-Path -LiteralPath $path)) { throw "No saved fingerprint $($Words[1])." }
        $reference = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        $current = Get-DualFingerprint $Info
        $result = Compare-DualFingerprint $reference $current -Combat:($Words.Count -eq 3)
        $result.reference = $Words[1]
        $result.current = $current
        return $result
    }
    throw 'Use dual fingerprint [save <name> | compare <name> [combat]].'
}
