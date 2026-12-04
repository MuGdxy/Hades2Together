# Test-only guardian phases and the run-clear screen of `trio` (docs/milestone.md section 7, M0 G8/G9):
#   trio boss status [--unit <sel>]
#   trio boss hp <n|p%> [--unit <sel>] [--seat <1|2>]
#   trio boss phase <k> [--unit <sel>] [--seat <1|2>] [--timeout s]   cross the line that ends stage k-1, poll stage >= k
#   trio boss kill [--unit <sel>] [--seat <1|2>] [--timeout s]        lethal retail Damage, poll until dead
#   trio boss spawns [--unit <sel>] [--timeout s]                     retail Kill of the stage's spawned encounter until it completes
#   trio screen status | screen close runclear [--timeout s]
# Selector: (none) the main guardian, all, a unit name, an object id.
# The server runs them with tools/milestone/boss.lua (staged as dual_boss.lua) over the
# milestone state channel; every health change is a retail Damage call and every stage or
# phase change is the retail scripts' own (nothing writes a stage field). Each readback has
# the server rows and each guest's view of the guardians (view-boss.txt, tools/trace/view-probe.lua).
# Dot-sourced by trio.ps1.

# "<kind> k=v k=v" rows -> units, damage, spawns (lists of field maps), room, screen.
function ConvertFrom-TrioBossRows($Rows) {
    $out = [ordered]@{ units = @(); damage = @(); spawns = @(); room = $null; screen = $null }
    foreach ($row in $Rows) {
        if ($row -cnotmatch '\A(\w+) (.*)\z') { continue }
        $fields = Read-DualFields $Matches[2]
        switch -CaseSensitive ($Matches[1]) {
            'unit' { $out.units += $fields }
            'damage' { $out.damage += $fields }
            'spawns' { $out.spawns += $fields }
            'room' { $out.room = $fields }
            'screen' { $out.screen = $fields }
        }
    }
    return $out
}

# One guest's guardians: view-boss.txt (viewBoss header, one boss row per guardian entity).
function Read-TrioGuestBoss($Info, [string]$Guest) {
    $text = Read-DualText "$(Get-TrioProfile $Info $Guest)\view-boss.txt"
    $out = [ordered]@{ header = $null; units = @() }
    foreach ($line in ($text -split "\r?\n")) {
        if ($line -cmatch '\AviewBoss (.*)\z') { $out.header = Read-DualFields $Matches[1] }
        elseif ($line -cmatch '\Aboss (.*)\z') { $out.units += Read-DualFields $Matches[1] }
    }
    return $out
}

function Invoke-TrioBossLine($Info, [string]$Line, [int]$TimeoutMs = 30000) {
    $r = Invoke-TrioState $Info $Line $TimeoutMs
    $parsed = ConvertFrom-TrioBossRows $r.rows
    $parsed.ok = $r.ok; $parsed.reply = $r.header
    return $parsed
}

# A guest agrees with the server on a guardian: same authority id, hp within 1, and a dead
# guardian is gone from the guest's snapshot or shown not alive.
function Test-TrioGuestBossMatch($ServerUnit, $GuestUnits) {
    $g = @($GuestUnits | Where-Object { $_.id -ceq $ServerUnit.id }) | Select-Object -First 1
    $dead = $ServerUnit.dead -ceq 'true'
    if (!$g) { return $dead }
    if ($dead) { return $g.al -ceq 'false' -or [double]$g.hp -le 0 }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    return [Math]::Abs([double]::Parse($g.hp, $inv) - [double]::Parse($ServerUnit.hp, $inv)) -le 1 -and $g.al -ceq 'true'
}

# Server status plus both guests, polled until each guest shows the server's guardians
# (D053: polled with a timeout; the last readback is returned either way).
function Get-TrioBossReadback($Info, [string]$Unit, [double]$TimeoutSeconds = 5) {
    $line = 'boss status' + $(if ($Unit) { " --unit $Unit" } else { '' })
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $begin = [DateTime]::UtcNow
    do {
        $server = Invoke-TrioBossLine $Info $line
        $guests = [ordered]@{}
        $match = $server.ok -and $server.units.Count -gt 0
        foreach ($guest in $script:TrioGuests) {
            $view = Read-TrioGuestBoss $Info $guest
            $ok = $true
            foreach ($u in $server.units) { if (!(Test-TrioGuestBossMatch $u $view.units)) { $ok = $false } }
            $guests[$guest] = [ordered]@{ match = $ok; tick = $view.header.tick; room = $view.header.room; puppets = $view.header.puppets
                errors = $view.header.errors; held = $view.header.held; units = $view.units }
            $match = $match -and $ok
        }
        if ($match) { break }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    return [ordered]@{ server = $server; guests = $guests; guestsMatch = [bool]$match; ms = [int]([DateTime]::UtcNow - $begin).TotalMilliseconds }
}

# --unit/--seat/--timeout after the verb; the rest are the verb's words.
function Get-TrioBossOptions([string[]]$Words, [int]$From) {
    $o = @{ unit = $null; seat = $null; timeout = $null; rest = @() }
    for ($i = $From; $i -lt $Words.Count; $i++) {
        $w = $Words[$i]
        if ($w -ceq '--unit' -and $i + 1 -lt $Words.Count -and $Words[$i + 1] -cmatch '\A[A-Za-z0-9_]{1,64}\z') { $o.unit = $Words[++$i] }
        elseif ($w -ceq '--seat' -and $i + 1 -lt $Words.Count -and $Words[$i + 1] -cin '1', '2') { $o.seat = $Words[++$i] }
        elseif ($w -ceq '--timeout' -and $i + 1 -lt $Words.Count -and $Words[$i + 1] -cmatch '\A\d{1,3}(\.\d+)?\z') {
            $o.timeout = [double]::Parse($Words[++$i], [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($w.StartsWith('--')) { throw "Unknown or bad option $w." }
        else { $o.rest += $w }
    }
    return $o
}

function Get-TrioBossSuffix($Opts) {
    $s = ''
    if ($Opts.unit) { $s += " --unit $($Opts.unit)" }
    if ($Opts.seat) { $s += " --seat $($Opts.seat)" }
    return $s
}

# D093 boss intro / phase transition barriers have cue=none and hold StagedAI until all online seats
# confirm done/skip (or 60s timeout). Release cue=none barriers during automated boss progression while
# leaving D095 major cutscenes (cue!=none) untouched.
function Clear-TrioCueNoneCutsceneBarrier($Info) {
    $status = Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt"
    if ($status -cmatch '(?m)^cutsceneBarrier active=true id=(\d+) kind=(\S+) watching=([0-9,]+) .* cue=none\b') {
        $cid = $Matches[1]
        foreach ($seat in ($Matches[3] -split ',')) {
            if ($seat -cmatch '\A[1-9]\d*\z') {
                try { $null = Invoke-TrioControl $Info "cutscene done $seat $cid" 5000 } catch { }
            }
        }
        return $true
    }
    return $false
}

function Invoke-TrioBossAction([string[]]$Words) {
    $usage = 'Use trio boss status [--unit <sel>] | hp <n|p%> [--unit <sel>] [--seat 1|2] | phase <k> [--unit <sel>] [--seat 1|2] [--timeout s] | kill [--unit <sel>] [--seat 1|2] [--timeout s] | spawns [--unit <sel>] [--timeout s] | weapon <WeaponName> [--unit <sel>].'
    if ($Words.Count -lt 2) { throw $usage }
    $o = Get-TrioBossOptions $Words 2
    $suffix = Get-TrioBossSuffix $o
    switch -CaseSensitive ($Words[1]) {
        'status' {
            if ($o.rest.Count -or $o.seat) { throw $usage }
            return Get-TrioBossReadback (Get-TrioInfo) $o.unit $(if ($o.timeout) { $o.timeout } else { 2 })
        }
        'hp' {
            if ($o.rest.Count -ne 1 -or $o.rest[0] -cnotmatch '\A\d{1,7}(\.\d+)?%?\z') { throw $usage }
            $info = Get-TrioInfo
            $before = Invoke-TrioBossLine $info ('boss status' + $(if ($o.unit) { " --unit $($o.unit)" } else { '' }))
            $r = Invoke-TrioBossLine $info "boss hp $($o.rest[0])$suffix"
            if (!$r.ok) { throw "trio boss hp: $($r.reply)" }
            return [ordered]@{ action = "boss hp $($o.rest[0])$suffix"; before = $before.units; damage = $r.damage
                after = (Get-TrioBossReadback $info $o.unit $(if ($o.timeout) { $o.timeout } else { 5 })) }
        }
        'phase' {
            if ($o.rest.Count -ne 1 -or $o.rest[0] -cnotmatch '\A\d{1,2}\z') { throw $usage }
            $k = [int]$o.rest[0]
            $info = Get-TrioInfo
            $before = Invoke-TrioBossLine $info ('boss status' + $(if ($o.unit) { " --unit $($o.unit)" } else { '' }))
            $r = Invoke-TrioBossLine $info "boss phase $k$suffix"
            if (!$r.ok) { throw "trio boss phase $k refused: $($r.reply) | $(($r.units | ForEach-Object { "id=$($_.id) stage=$($_.stage) end=$($_.end)" }) -join '; ')" }
            # The retail StagedAI thread runs the transition after the line: poll each damaged unit's stage (D053).
            $timeout = if ($o.timeout) { $o.timeout } else { 15 }
            $ids = @($r.damage | ForEach-Object { $_.id })
            $begin = [DateTime]::UtcNow
            $deadline = $begin.AddSeconds($timeout)
            $stagePolls = 0
            do {
                $stagePolls++
                $now = @($ids | ForEach-Object { (Invoke-TrioBossLine $info "boss status --unit $_").units | Select-Object -First 1 })
                $done = @($now | Where-Object { $_ -and $_.stage -cmatch '\A\d+\z' -and [int]$_.stage -ge $k }).Count -eq $ids.Count
                if (!$done) {
                    $null = Clear-TrioCueNoneCutsceneBarrier $info
                    Start-Sleep -Milliseconds 100
                }
            } while (!$done -and [DateTime]::UtcNow -lt $deadline)
            $stageMs = [int]([DateTime]::UtcNow - $begin).TotalMilliseconds
            $after = Get-TrioBossReadback $info $o.unit 5
            if (!$done) { throw "trio boss phase ${k}: stage did not reach $k within $timeout s: $(($now | ForEach-Object { "id=$($_.id) stage=$($_.stage) hp=$($_.hp) end=$($_.end) invulnerable=$($_.invulnerable)" }) -join '; ')" }
            return [ordered]@{ action = "boss phase $k$suffix"; before = $before.units; damage = $r.damage; stageMs = $stageMs; stagePolls = $stagePolls; after = $after }
        }
        'kill' {
            if ($o.rest.Count) { throw $usage }
            $info = Get-TrioInfo
            $before = Invoke-TrioBossLine $info ('boss status' + $(if ($o.unit) { " --unit $($o.unit)" } else { '' }))
            $r = Invoke-TrioBossLine $info "boss kill$suffix"
            if (!$r.ok) { throw "trio boss kill refused: $($r.reply)" }
            $timeout = if ($o.timeout) { $o.timeout } else { 10 }
            $deadline = [DateTime]::UtcNow.AddSeconds($timeout)
            do {
                $now = Invoke-TrioBossLine $info ('boss status' + $(if ($o.unit) { " --unit $($o.unit)" } else { '' }))
                $dead = $now.units.Count -gt 0 -and @($now.units | Where-Object { $_.dead -cne 'true' }).Count -eq 0
                if (!$dead) {
                    $null = Clear-TrioCueNoneCutsceneBarrier $info
                    Start-Sleep -Milliseconds 100
                }
            } while (!$dead -and [DateTime]::UtcNow -lt $deadline)
            $after = Get-TrioBossReadback $info $o.unit 5
            if (!$dead) { throw "trio boss kill: not dead within $timeout s: $(($now.units | ForEach-Object { "id=$($_.id) hp=$($_.hp) stage=$($_.stage) phase=$($_.phase) end=$($_.end)" }) -join '; ') damage: $(($r.damage | ForEach-Object { "stop=$($_.stop) after=$($_.after)" }) -join '; ')" }
            return [ordered]@{ action = "boss kill$suffix"; before = $before.units; damage = $r.damage; after = $after }
        }
        'weapon' {
            # bossmp (combat-risk §5.1): the unit's next attack is that retail weapon (enemy.ForcedNextWeapon).
            if ($o.rest.Count -ne 1 -or $o.seat -or $o.rest[0] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw $usage }
            $r = Invoke-TrioBossLine (Get-TrioInfo) "boss weapon $($o.rest[0])$suffix"
            if (!$r.ok) { throw "trio boss weapon: $($r.reply)" }
            return [ordered]@{ action = "boss weapon $($o.rest[0])$suffix"; reply = $r.reply; units = $r.units }
        }
        'spawns' {
            if ($o.rest.Count -or $o.seat) { throw $usage }
            # Pre-state (D035: the CLI clears enemies): retail Kill of the stage's spawned units, again for every new
            # wave, until its spawned encounter completes or the guardian's stage moves on.
            $info = Get-TrioInfo
            $timeout = if ($o.timeout) { $o.timeout } else { 30 }
            $begin = [DateTime]::UtcNow
            $deadline = $begin.AddSeconds($timeout)
            $first = Invoke-TrioBossLine $info ('boss status' + $(if ($o.unit) { " --unit $($o.unit)" } else { '' }))
            $stage = @($first.units | ForEach-Object { $_.stage })
            $killed = 0; $rounds = 0
            do {
                $r = Invoke-TrioBossLine $info "boss spawns$suffix"
                if (!$r.ok) { throw "trio boss spawns: $($r.reply)" }
                $rounds++
                foreach ($s in $r.spawns) { $killed += [int]$s.killed }
                $u = $r.units | Select-Object -First 1
                $done = $u -and ($u.spawnedDone -ceq 'true' -or $u.stage -cne $stage[0])
                if (!$done) {
                    $null = Clear-TrioCueNoneCutsceneBarrier $info
                    Start-Sleep -Milliseconds 250
                }
            } while (!$done -and [DateTime]::UtcNow -lt $deadline)
            if (!$done) { throw "trio boss spawns: spawned encounter not done within $timeout s ($killed killed in $rounds rounds): $($u | ConvertTo-Json -Compress)" }
            return [ordered]@{ action = "boss spawns$suffix"; killed = $killed; rounds = $rounds; ms = [int]([DateTime]::UtcNow - $begin).TotalMilliseconds
                after = (Get-TrioBossReadback $info $o.unit 2) }
        }
    }
    throw $usage
}

# trio screen status | close runclear: the server's retail run-clear screen (D061-2: until per-seat
# screens exist the test closes the one server screen; the guests' own screens are reported).
function Invoke-TrioScreenAction([string[]]$Words) {
    $usage = 'Use trio screen status | trio screen close runclear [--timeout s].'
    $o = Get-TrioBossOptions $Words 1
    $info = Get-TrioInfo
    if ($o.rest.Count -eq 1 -and $o.rest[0] -ceq 'status') {
        $r = Invoke-TrioBossLine $info 'screen status'
        return [ordered]@{ server = $r.screen; guests = (Get-TrioGuestScreens $info) }
    }
    if ($o.rest.Count -eq 2 -and $o.rest[0] -ceq 'close' -and $o.rest[1] -ceq 'runclear') {
        $before = Invoke-TrioBossLine $info 'screen status'
        $timeout = if ($o.timeout) { $o.timeout } else { 10 }
        $begin = [DateTime]::UtcNow
        $deadline = $begin.AddSeconds($timeout)
        # The screen opens with a presentation: it takes input once retail HandleScreenInput set KeepOpen
        # and waits on ScreenInputRunClear. Until then the server refuses; ask again (D053).
        $tries = 0
        do {
            $tries++
            $r = Invoke-TrioBossLine $info 'screen close runclear'
            $notReady = !$r.ok -and $r.reply -cmatch 'not taking input yet|waiter yet'
            if ($notReady) { Start-Sleep -Milliseconds 100 }
        } while ($notReady -and [DateTime]::UtcNow -lt $deadline)
        if (!$r.ok) { throw "trio screen close runclear refused after $tries tries: $($r.reply) | $($r.screen | ConvertTo-Json -Compress)" }
        do {
            $now = Invoke-TrioBossLine $info 'screen status'
            $closed = $now.screen.runClear -ceq 'false'
            if (!$closed) { Start-Sleep -Milliseconds 100 }
        } while (!$closed -and [DateTime]::UtcNow -lt $deadline)
        if (!$closed) { throw "trio screen close runclear: still open after $timeout s: $($now.screen | ConvertTo-Json -Compress)" }
        return [ordered]@{ action = 'screen close runclear'; reply = $r.reply; tries = $tries; before = $before.screen; after = $now.screen
            ms = [int]([DateTime]::UtcNow - $begin).TotalMilliseconds; guests = (Get-TrioGuestScreens $info) }
    }
    throw $usage
}

# The guests' own retail screens (viewBoss screens=, tools/trace/view-probe.lua): until D061-2
# gives every seat its own run-clear screen, a guest shows none.
function Get-TrioGuestScreens($Info) {
    $rows = [ordered]@{}
    foreach ($guest in $script:TrioGuests) { $rows[$guest] = [ordered]@{ screens = (Read-TrioGuestBoss $Info $guest).header.screens } }
    return $rows
}

# trio wait boss <field> <op> <value> [--unit <sel>]: a field of the guardian's unit row
# (stage, hp, pct, dead, phase, invulnerable, spawnedDone, ...), else of the room row
# (completed, exitsUnlocked, cleared, encounter, ...), else of the screen row (runClear).
function Test-TrioBossCondition($Info, $Arg) {
    $r = Invoke-TrioBossLine $Info ('boss status' + $(if ($Arg[3]) { " --unit $($Arg[3])" } else { '' }))
    $u = $r.units | Select-Object -First 1
    $value = $null
    foreach ($row in @($u, $r.room, $r.screen)) { if ($row -and $row.Contains($Arg[0])) { $value = $row[$Arg[0]]; break } }
    if ($null -eq $value) { $value = 'nil' }
    return @((Test-TrioCompare $value $Arg[1] $Arg[2]), "$($Arg[0])=$value")
}
