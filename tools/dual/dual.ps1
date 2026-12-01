# Test-only backend for `h2t.ps1 dual`: two Hades II on one machine, an
# authority (serve+play, seat 1 = its own hero) and a guest (play) that joins
# over loopback TCP. Dot-source this file; Invoke-DualAction returns objects.
. "$PSScriptRoot/mutex.ps1"
. "$PSScriptRoot/window.ps1"
. "$PSScriptRoot/fastloop.ps1"

$script:DualNames = 'authority', 'guest'
$script:DualSafeRooms = @('F_Reprieve01')

function Get-DualStore {
    $path = if ($env:H2T_DUAL_ROOT) { $env:H2T_DUAL_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\dual' }
    if ($path -notmatch '\A[A-Za-z]:[\\/]') { throw 'H2T_DUAL_ROOT must be an absolute local directory.' }
    return $path
}

function Get-DualCurrent {
    $pointer = Join-Path (Get-DualStore) 'current.txt'
    if (!(Test-Path -LiteralPath $pointer)) { throw 'No dual package. Run h2t.ps1 dual prepare first.' }
    $root = [IO.File]::ReadAllText($pointer).Trim()
    $info = [IO.File]::ReadAllText("$root\dual.json") | ConvertFrom-Json
    return $info
}

function Read-DualText([string]$Path) {
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        try { if (Test-Path -LiteralPath $Path) { return [IO.File]::ReadAllText($Path).Trim() } else { return $null } }
        catch [IO.IOException] { Start-Sleep -Milliseconds 20 }
    }
    return $null
}

function Read-DualFields([string]$Line) {
    $fields = [ordered]@{}
    if ($Line) { foreach ($m in [regex]::Matches($Line, '(\w+)=(\S+)')) { $fields[$m.Groups[1].Value] = $m.Groups[2].Value } }
    return $fields
}

# The recorded PID only counts while the same executable and start time run.
function Get-DualProcess($Info, [string]$Name) {
    $state = Read-DualText "$($Info.Root)\$Name.pid"
    if (!$state) { return $null }
    $id, $ticks = $state -split ' '
    $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    if (!$process) { return $null }
    $exe = "$($Info.Root)\$Name\Ship\Hades2.exe"
    if ($process.Path -ne $exe -or $process.StartTime.ToUniversalTime().Ticks -ne [long]$ticks) { return $null }
    return $process
}

function Start-DualInstance($Info, [string]$Name, $Tile) {
    $instance = "$($Info.Root)\$Name"
    $ship = "$instance\Ship"
    $profilePath = "$instance\profile"
    $saved = @{}
    foreach ($key in 'USERPROFILE', 'SteamAppId', 'H2T_SAMPLER_SCRATCH_SHIP', 'rom_enabled', 'rom_modding_root_folder') {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    }
    try {
        $env:USERPROFILE = $profilePath
        $env:SteamAppId = '1145350'
        $env:H2T_SAMPLER_SCRATCH_SHIP = $ship
        # The v0.0.2 loader runs only when explicitly enabled; the root holds ReturnOfModding.
        $env:rom_enabled = 'true'
        $env:rom_modding_root_folder = $ship
        $options = @('/AllowSaveLoad=false', '/UseDevSaves=true', ('/DevSavePathStr="' + $profilePath + '"'),
            "/DirectLoad=$($Info.Map)", '/DirectLoadShell=false', '/AutoAdvanceNarration=true', '/RequireFocusToUpdate=false',
            '/AllowControlHotSwap=false', '/Windowed=true',
            # Write Hades II.log next to this copy instead of the shared real Saved Games folder.
            '/alternateloglocation=true')
        $process = Start-Process -FilePath "$ship\Hades2.exe" -WorkingDirectory $ship -ArgumentList $options -PassThru
    } finally {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
    }
    [IO.File]::WriteAllText("$($Info.Root)\$Name.pid", "$($process.Id) $($process.StartTime.ToUniversalTime().Ticks)")
    # InitWindow creates the mutex first thing; close it as soon as it exists.
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    $closed = @()
    while ([DateTime]::UtcNow -lt $deadline -and !$process.HasExited) {
        $closed = @(Close-DualMutex $process.Id)
        if ($closed.Count) { break }
        Start-Sleep -Milliseconds 100
    }
    if ($process.HasExited) { throw "$Name Hades II exited during startup with code $($process.ExitCode)." }
    if (!$closed.Count) { throw "$Name Hades II did not create its instance mutex within 90 s." }
    $log = "$($Info.Root)\dual-events.txt"
    [IO.File]::AppendAllText($log, ("{0} start {1} pid={2} mutex={3}`r`n" -f [DateTime]::UtcNow.ToString('o'), $Name, $process.Id, ($closed -join ';')))
    # Fit the game window into its tile once it exists. The game maximizes a
    # /Windowed=true window over the whole work area, so both would overlap.
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    $placed = $null
    while ([DateTime]::UtcNow -lt $deadline -and !$process.HasExited) {
        $window = @(Get-DualWindows $process.Id | Where-Object { $_.Title -eq 'Hades II' })
        if ($window.Count -eq 1) {
            $before = Get-DualWindowState $window[0].Handle
            [H2TDualWindow]::Fit([IntPtr]$window[0].Handle, $Tile.X, $Tile.Y, $Tile.Width, $Tile.Height)
            Start-Sleep -Milliseconds 500
            $placed = [ordered]@{ tile = $Tile; before = $before; after = (Get-DualWindowState $window[0].Handle) }
            # The user's mouse falls through to the window below and never activates the game (D044).
            $placed.mouse = Set-DualMousePassthrough $window[0].Handle $true
            [IO.File]::AppendAllText($log, ("{0} placed {1} {2}`r`n" -f [DateTime]::UtcNow.ToString('o'), $Name, ($placed | ConvertTo-Json -Compress -Depth 4)))
            break
        }
        Start-Sleep -Milliseconds 250
    }
    return [ordered]@{ name = $Name; pid = $process.Id; mutex = $closed; window = $placed }
}

function Get-DualInstanceStatus($Info, [string]$Name) {
    $process = Get-DualProcess $Info $Name
    $profile = "$($Info.Root)\$Name\profile\Hades2Together"
    $beat = Read-DualFields (Read-DualText "$profile\dual-heartbeat.txt")
    $row = [ordered]@{ name = $Name; pid = $null; running = $false }
    if ($process) {
        $row.pid = $process.Id
        $row.running = $true
        $windows = @(Get-DualWindows $process.Id)
        $row.windows = @($windows | ForEach-Object { $_.Title })
        $game = @($windows | Where-Object { $_.Title -eq 'Hades II' })
        if ($game.Count -eq 1) {
            $row.gameWindow = Get-DualWindowState $game[0].Handle
            $row.mouse = Get-DualMouseState $game[0].Handle
        }
        # Any other titled window (a dialog such as "Hades II Already Running") is reported.
        $row.otherWindows = @($windows | Where-Object { $_.Title -notin 'Hades II', 'Hell2Modding' } | ForEach-Object { $_.Title })
        $row.mutexHeld = @(Get-DualMutex $process.Id)
    }
    # In-game error overlays are not windows; the game log records them.
    $gameLog = "$($Info.Root)\$Name\Ship\Hades II.log"
    $row.gameLog = if (Test-Path -LiteralPath $gameLog) { $gameLog } else { $null }
    $row.logErrors = @(if ($row.gameLog) {
        Select-String -LiteralPath $gameLog -Pattern 'Failed to create log file|SteamAPI failed|ERR\|' | Select-Object -Last 5 | ForEach-Object { $_.Line.Trim() } })
    $row.room = $beat.room
    $row.frames = $beat.frames
    $row.worldTime = $beat.worldTime
    $row.heartbeatAgeSeconds = if ($beat.utc) { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$beat.utc } else { $null }
    return $row
}

function Get-DualRttReport($Info) {
    $guestLog = "$($Info.Root)\guest\profile\Hades2Together\dual-probe.tsv"
    $authorityLog = "$($Info.Root)\authority\profile\Hades2Together\dual-authority.tsv"
    if (!(Test-Path -LiteralPath $guestLog)) { throw 'No RTT samples yet. Run h2t.ps1 dual rtt <count>.' }
    $lines = @([IO.File]::ReadAllLines($guestLog) | ForEach-Object { , ($_ -split "`t") })
    $runs = @($lines | Where-Object { $_[0] -eq 'command' -and $_[2] -eq 'rtt' })
    if (!$runs.Count) { throw 'No RTT run recorded.' }
    $id = $runs[-1][1]
    $samples = @($lines | Where-Object { $_[0] -eq 'sample' -and $_[1] -eq $id })
    $timeouts = @($lines | Where-Object { $_[0] -eq 'timeout' -and $_[1] -eq $id }).Count
    $recv = @{}; $moved = @{}
    if (Test-Path -LiteralPath $authorityLog) {
        foreach ($line in [IO.File]::ReadAllLines($authorityLog)) {
            $f = $line -split "`t"
            if ($f[0] -eq 'recv') { $recv["$($f[1]):$($f[2])"] = [double]$f[5] }
            elseif ($f[0] -eq 'moved') { $moved["$($f[1]):$($f[2])"] = @([double]$f[4], [int]$f[3]) }
        }
    }
    $total = New-Object Collections.Generic.List[double]
    $up = New-Object Collections.Generic.List[double]
    $authority = New-Object Collections.Generic.List[double]
    $down = New-Object Collections.Generic.List[double]
    foreach ($s in $samples) {
        $t0 = [double]$s[4]; $t1 = [double]$s[5]; $key = "$($s[3]):$($s[7])"
        $total.Add([double]$s[6])
        if ($recv.ContainsKey($key) -and $moved.ContainsKey($key)) {
            $up.Add(($recv[$key] - $t0) * 1000)
            $authority.Add(($moved[$key][0] - $recv[$key]) * 1000)
            $down.Add(($t1 - $moved[$key][0]) * 1000)
        }
    }
    function Stat($values) {
        if (!$values.Count) { return $null }
        $sorted = @($values | Sort-Object)
        $n = $sorted.Count
        $median = if ($n % 2) { $sorted[($n - 1) / 2] } else { ($sorted[$n / 2 - 1] + $sorted[$n / 2]) / 2 }
        $p95 = $sorted[[Math]::Max(0, [Math]::Ceiling(0.95 * $n) - 1)]
        return [ordered]@{ n = $n; medianMs = [Math]::Round($median, 1); p95Ms = [Math]::Round($p95, 1)
            minMs = [Math]::Round($sorted[0], 1); maxMs = [Math]::Round($sorted[-1], 1) }
    }
    return [ordered]@{
        command = $id; samples = $samples.Count; timeouts = $timeouts
        roundTrip = Stat $total
        guestReadToAuthorityReceive = Stat $up
        authorityReceiveToMovedSnapshotSent = Stat $authority
        movedSnapshotSentToGuestPoll = Stat $down
    }
}

function Write-DualCommand($Info, [string]$Line, [string]$Guest = 'guest') {
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $path = "$($Info.Root)\$Guest\profile\Hades2Together\dual-input.txt"
    $temp = "$path.$id.tmp"
    [IO.File]::WriteAllText($temp, "$id $Line`n")
    if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temp, $path, [System.Management.Automation.Language.NullString]::Value) } else { [IO.File]::Move($temp, $path) }
    return $id
}

# Latency relay between the guest and the authority (tools/dual/latency.py).
# Packages prepared before the relay (no ProxyPort) connect directly.
function Stop-DualProxy($Info) {
    $pidFile = "$($Info.Root)\latency.pid"
    $text = Read-DualText $pidFile
    if (!$text) { return $null }
    $id, $ticks = $text -split ' '
    $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    $stopped = $null
    if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq [long]$ticks) {
        $process.Kill(); $null = $process.WaitForExit(5000); $stopped = [int]$id
    }
    Remove-Item -LiteralPath $pidFile
    return $stopped
}

function Start-DualProxy($Info) {
    if (!$Info.ProxyPort) { return $null }
    $null = Stop-DualProxy $Info
    $python = (Get-Command python.exe -ErrorAction Stop).Source
    $target = $Info.Endpoint
    $arguments = @("`"$PSScriptRoot\latency.py`"", '--listen', $Info.ProxyPort, '--target', $target,
        '--config', "`"$($Info.Root)\latency.txt`"", '--state', "`"$($Info.Root)\latency-state.txt`"")
    $process = Start-Process -FilePath $python -ArgumentList $arguments -WindowStyle Hidden -PassThru
    [IO.File]::WriteAllText("$($Info.Root)\latency.pid", "$($process.Id) $($process.StartTime.ToUniversalTime().Ticks)")
    [IO.File]::AppendAllText("$($Info.Root)\dual-events.txt", ("{0} latency relay pid={1} listen={2} target={3}`r`n" -f [DateTime]::UtcNow.ToString('o'), $process.Id, $Info.ProxyPort, $target))
    return $process.Id
}

function Get-DualLatency($Info) {
    if (!$Info.ProxyPort) { return $null }
    return [ordered]@{ setting = Read-DualText "$($Info.Root)\latency.txt"; relay = Read-DualFields (Read-DualText "$($Info.Root)\latency-state.txt") }
}

# The own seat's CLI script (src/client/own_seat.lua): first line the id, then
# `moveX moveY buttons seconds` per segment. Only guest view packages read it.
function Write-DualOwnInput($Info, [string[]]$Segments, [string]$Guest = 'guest') {
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $path = "$($Info.Root)\$Guest\profile\Hades2Together\own-input.txt"
    $temp = "$path.$id.tmp"
    [IO.File]::WriteAllText($temp, ((@("$id") + $Segments | ForEach-Object { "$_`n" }) -join ''))
    if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temp, $path, [System.Management.Automation.Language.NullString]::Value) } else { [IO.File]::Move($temp, $path) }
    return $id
}

# Test-only control lines for the authority probe (god, hold, enter, release).
function Write-DualControl($Info, [string[]]$Lines, [string]$Authority = 'authority') {
    $path = "$($Info.Root)\$Authority\profile\Hades2Together\dual-control.txt"
    $stream = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try {
        $bytes = [Text.Encoding]::ASCII.GetBytes((($Lines | ForEach-Object { $_ + "`n" }) -join ''))
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
}

function Get-DualAuthorityFacts($Info, [string]$Authority = 'authority') {
    $profile = "$($Info.Root)\$Authority\profile\Hades2Together"
    $status = Read-DualText "$profile\status.txt"
    $roster = if ($status -match '(?m)^OK role=\S+ players=(\d+) roster=([^\r\n]*)') { @{ players = [int]$Matches[1]; roster = $Matches[2] } } else { @{ players = 0; roster = '' } }
    # Room-entry barrier (D036): the roomSync line of the authority status.
    $sync = if ($status -match '(?m)^roomSync ([^\r\n]*)') { Read-DualFields $Matches[1] } else { $null }
    return [ordered]@{
        players = $roster.players; roster = $roster.roster
        enter = Read-DualText "$profile\dual-enter-status.txt"
        god = Read-DualText "$profile\dual-god-status.txt"
        roomSync = $sync
    }
}

# Every expected seat joined (roster up) and the guest's frame counter advancing.
function Wait-DualJoined($Info, [int]$Seats, [int]$TimeoutSeconds) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $lastFrames = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        $facts = Get-DualAuthorityFacts $Info
        $up = @([regex]::Matches($facts.roster, '\d+:[^:]+:up')).Count
        $guest = Get-DualInstanceStatus $Info 'guest'
        $advancing = $lastFrames -and $guest.frames -and [long]$guest.frames -gt [long]$lastFrames
        if ($up -ge $Seats -and $advancing) { return $facts }
        $lastFrames = $guest.frames
        Start-Sleep -Milliseconds 700
    }
    throw "Timed out after $TimeoutSeconds s waiting for $Seats joined seats and an advancing guest (roster=$((Get-DualAuthorityFacts $Info).roster))."
}

function Invoke-DualAction([string[]]$Words) {
    $op = if ($Words.Count) { $Words[0] } else { 'help' }
    switch -CaseSensitive ($op) {
        'prepare' {
            # Optional word after the Setup.exe: guestview (docs/guest-view.md).
            $guestView = $Words -ccontains 'guestview'
            $rest = @($Words | Select-Object -Skip 1 | Where-Object { $_ -cne 'guestview' })
            if ($rest.Count -gt 1) { throw 'Use dual prepare [Setup.exe] [guestview].' }
            $setup = if ($rest.Count -eq 1) { $rest[0] } else { $env:H2T_DUAL_SETUP }
            if (!$setup) { throw 'Use dual prepare <Hades2Together-Setup.exe> or set H2T_DUAL_SETUP.' }
            $store = [IO.Directory]::CreateDirectory((Get-DualStore)).FullName
            $pointer = "$store\current.txt"
            if (Test-Path -LiteralPath $pointer) {
                $old = Get-DualCurrent
                foreach ($name in $script:DualNames) { if (Get-DualProcess $old $name) { throw 'Stop the running dual pair first.' } }
            }
            $arguments = @{ Out = "$store\dual-$([DateTime]::Now.ToString('yyyyMMdd-HHmmss'))"; SetupExe = $setup }
            if ($env:H2T_STAGE_GAME_ROOT) { $arguments.GameRoot = $env:H2T_STAGE_GAME_ROOT }
            if ($guestView) { $arguments.GuestView = $true }
            $result = & "$PSScriptRoot/prepare.ps1" @arguments
            [IO.File]::WriteAllText($pointer, $result.Root)
            return $result
        }
        'start' {
            # dual start guest: only the guest instance (single-instance guest view replay).
            if ($Words.Count -gt 2 -or ($Words.Count -eq 2 -and $Words[1] -cne 'guest')) { throw 'Use dual start [guest].' }
            $only = $Words.Count -eq 2
            $info = Get-DualCurrent
            # D035: start in a safe room; combat rooms load later with dual enter <map>.
            if ($info.Map -cnotin $script:DualSafeRooms) { throw "This package starts in $($info.Map). dual start loads a safe room ($($script:DualSafeRooms -join ', ')); prepare again and use dual enter <map>." }
            foreach ($name in $script:DualNames) { if (Get-DualProcess $info $name) { throw "The $name instance is already running." } }
            $foreign = @(Get-Process Hades2 -ErrorAction SilentlyContinue)
            if ($foreign.Count) { throw "Another Hades II is running (PID $($foreign.Id -join ', ')). Close it first." }
            # Without a running Steam client Hades2.exe exits with code 53 and asks
            # steam.exe to relaunch the installed game (no loader, real profile).
            if (!(Get-Process steam -ErrorAction SilentlyContinue)) { throw 'Start the Steam client first: without it Hades II relaunches itself through Steam from the install directory.' }
            $relay = Start-DualProxy $info
            if ($only) {
                $guest = Start-DualInstance $info 'guest' @(Get-DualLayout 1)[0]
                return [ordered]@{ state = 'starting'; root = $info.Root; map = $info.Map; endpoint = $info.Endpoint; instances = @($guest) }
            }
            $tiles = @(Get-DualLayout 2)
            $authority = Start-DualInstance $info 'authority' $tiles[0]
            # The authority opens TCP 27780 after its plugin loads; play retries every second.
            $guest = Start-DualInstance $info 'guest' $tiles[1]
            return [ordered]@{ state = 'starting'; root = $info.Root; map = $info.Map; endpoint = $info.Endpoint; latencyRelay = $relay; instances = @($authority, $guest) }
        }
        'status' {
            $info = Get-DualCurrent
            $first = @(foreach ($name in $script:DualNames) { Get-DualInstanceStatus $info $name })
            Start-Sleep -Milliseconds 1200
            $rows = @(foreach ($name in $script:DualNames) { Get-DualInstanceStatus $info $name })
            for ($i = 0; $i -lt $rows.Count; $i++) {
                $rows[$i].advancing = [bool]($rows[$i].frames -and $first[$i].frames -and [long]$rows[$i].frames -gt [long]$first[$i].frames -and
                    $rows[$i].heartbeatAgeSeconds -le 30)
            }
            $probe = Read-DualFields (Read-DualText "$($info.Root)\guest\profile\Hades2Together\dual-probe-state.txt")
            return [ordered]@{
                root = $info.Root; map = $info.Map; endpoint = $info.Endpoint
                instances = $rows
                guestConnection = $probe.connection; guestSeat = $probe.seat; guestSentSeq = $probe.sentSeq
                guestSeatX = $probe.x; guestSeatY = $probe.y
                lastRoundTripMs = $probe.lastRttMs
                guestRoomReady = Read-DualFields (Read-DualText "$($info.Root)\guest\profile\Hades2Together\dual-ready-state.txt")
                guestReadyMode = Read-DualText "$($info.Root)\guest\profile\Hades2Together\dual-ready-mode.txt"
                lockNameExists = Test-DualMutexName
                lockClosed = !(Test-DualMutexName) -and !($rows | Where-Object { $_.mutexHeld })
                authority = Get-DualAuthorityFacts $info
                latency = Get-DualLatency $info
            }
        }
        'stop' {
            $info = Get-DualCurrent
            $stopped = @()
            foreach ($name in $script:DualNames) {
                $process = Get-DualProcess $info $name
                if ($process) {
                    $process.Kill()
                    if (!$process.WaitForExit(10000)) { throw "Cannot confirm exit of $name PID $($process.Id)." }
                    $stopped += "$name=$($process.Id)"
                }
            }
            $relay = Stop-DualProxy $info
            if ($relay) { $stopped += "latency=$relay" }
            [IO.File]::AppendAllText("$($info.Root)\dual-events.txt", ("{0} stop {1}`r`n" -f [DateTime]::UtcNow.ToString('o'), ($stopped -join ' ')))
            return [ordered]@{ state = 'stopped'; stopped = $stopped; remaining = @(Get-Process Hades2 -ErrorAction SilentlyContinue | ForEach-Object Id) }
        }
        'input' {
            if ($Words.Count -notin 3, 4, 5) { throw 'Use dual input <moveX> <moveY> [seconds] [Attack1|Attack2].' }
            if ($Words.Count -eq 5 -and $Words[4] -cnotin 'Attack1', 'Attack2') { throw 'The optional button is Attack1 or Attack2.' }
            $x = 0.0; $y = 0.0; $seconds = 0.6
            if (![double]::TryParse($Words[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$x) -or
                ![double]::TryParse($Words[2], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$y) -or
                [Math]::Abs($x) -gt 1 -or [Math]::Abs($y) -gt 1) { throw 'moveX and moveY must be numbers in [-1, 1].' }
            if ($Words.Count -ge 4 -and (![double]::TryParse($Words[3], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds) -or $seconds -le 0 -or $seconds -gt 5)) {
                throw 'seconds must be in (0, 5].'
            }
            $info = Get-DualCurrent
            $line = 'input {0} {1} {2}' -f $x.ToString([Globalization.CultureInfo]::InvariantCulture), $y.ToString([Globalization.CultureInfo]::InvariantCulture), $seconds.ToString([Globalization.CultureInfo]::InvariantCulture)
            if ($Words.Count -eq 5) { $line += " $($Words[4])" }
            if ($info.GuestView) {
                # Guest view: the own seat's script drives the local stock pad and the authority.
                $buttons = if ($Words.Count -eq 5) { @{ Attack1 = 1; Attack2 = 2 }[$Words[4]] } else { 0 }
                $segment = '{0} {1} {2} {3}' -f $x.ToString([Globalization.CultureInfo]::InvariantCulture), $y.ToString([Globalization.CultureInfo]::InvariantCulture), $buttons, $seconds.ToString([Globalization.CultureInfo]::InvariantCulture)
                return [ordered]@{ queued = $segment; ownScript = (Write-DualOwnInput $info @($segment)) }
            }
            $id = Write-DualCommand $info $line
            return [ordered]@{ queued = $line; command = $id }
        }
        'enter' {
            if ($Words.Count -notin 2, 3 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use dual enter <map> [timeoutSeconds].' }
            $timeout = 90
            if ($Words.Count -eq 3 -and (![int]::TryParse($Words[2], [ref]$timeout) -or $timeout -lt 5 -or $timeout -gt 600)) { throw 'timeoutSeconds must be 5-600.' }
            $info = Get-DualCurrent
            foreach ($name in $script:DualNames) { if (!(Get-DualProcess $info $name)) { throw "The $name instance is not running." } }
            $statusPath = "$($info.Root)\authority\profile\Hades2Together\dual-enter-status.txt"
            Remove-Item -LiteralPath $statusPath -ErrorAction SilentlyContinue
            # D036: the authority's room-entry barrier holds the new room until the
            # guest reports roomReady (or the timeout); no temporary god.
            $joined = Wait-DualJoined $info 2 $timeout
            Write-DualControl $info @("enter $($Words[1])")
            $deadline = [DateTime]::UtcNow.AddSeconds($timeout)
            while ([DateTime]::UtcNow -lt $deadline) {
                $line = Read-DualText $statusPath
                if ($line -cmatch '\A(loaded|failed) ') {
                    $facts = Get-DualAuthorityFacts $info
                    $result = [ordered]@{ enter = $line; joinedRoster = $joined.roster; god = $facts.god; roomSync = $facts.roomSync }
                    if ($line -cmatch '\Afailed ') { throw "dual enter failed: $line" }
                    return $result
                }
                Start-Sleep -Milliseconds 300
            }
            throw "Timed out after $timeout s waiting for $($Words[1]) to load (last: $(Read-DualText $statusPath))."
        }
        'door' {
            # D039 test preparation: the room behind every offered exit door (as enter prepares it).
            if ($Words.Count -ne 2 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use dual door <map>.' }
            $info = Get-DualCurrent
            if (!(Get-DualProcess $info 'authority')) { throw 'The authority instance is not running.' }
            $path = "$($info.Root)\authority\profile\Hades2Together\dual-door-status.txt"
            Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
            Write-DualControl $info @("door $($Words[1])")
            for ($i = 0; $i -lt 30 -and !(Test-Path -LiteralPath $path); $i++) { Start-Sleep -Milliseconds 100 }
            return [ordered]@{ door = Read-DualText $path }
        }
        'god' {
            if ($Words.Count -ne 3 -or $Words[1] -cnotmatch '\A(all|[1-9][0-9]?)\z' -or $Words[2] -cnotin 'on', 'off', 'lock') { throw 'Use dual god <seat|all> on|off|lock.' }
            $info = Get-DualCurrent
            if (!(Get-DualProcess $info 'authority')) { throw 'The authority instance is not running.' }
            Write-DualControl $info @("god $($Words[1]) $($Words[2])")
            Start-Sleep -Milliseconds 1200
            return [ordered]@{ queued = "god $($Words[1]) $($Words[2])"; god = (Get-DualAuthorityFacts $info).god }
        }
        'hurt' {
            # Test-only: the stock Damage on a seat's hero from the nearest enemy (docs/guest-view.md damage numbers).
            if ($Words.Count -ne 3 -or $Words[1] -cnotmatch '\A[1-9][0-9]?\z' -or $Words[2] -cnotmatch '\A[1-9][0-9]{0,2}\z') { throw 'Use dual hurt <seat> <amount 1-999>.' }
            $info = Get-DualCurrent
            if (!(Get-DualProcess $info 'authority')) { throw 'The authority instance is not running.' }
            Write-DualControl $info @("hurt $($Words[1]) $($Words[2])")
            Start-Sleep -Milliseconds 800
            return [ordered]@{ queued = "hurt $($Words[1]) $($Words[2])"; result = Read-DualText "$($info.Authority)\profile\Hades2Together\dual-hurt-status.txt" }
        }
        'latency' {
            # Test tool: round trip and jitter (ms) the relay adds between guest and authority.
            $rtt = 0.0; $jitter = 0.0
            $inv = [Globalization.CultureInfo]::InvariantCulture
            if ($Words.Count -notin 2, 3 -or ![double]::TryParse($Words[1], [Globalization.NumberStyles]::Float, $inv, [ref]$rtt) -or
                ($Words.Count -eq 3 -and ![double]::TryParse($Words[2], [Globalization.NumberStyles]::Float, $inv, [ref]$jitter)) -or
                $rtt -lt 0 -or $rtt -gt 2000 -or $jitter -lt 0 -or $jitter -gt $rtt) { throw 'Use dual latency <rttMs 0-2000> [jitterMs <= rtt].' }
            $info = Get-DualCurrent
            if (!$info.ProxyPort) { throw 'This package connects the guest directly; prepare again for the latency relay.' }
            $line = '{0} {1}' -f $rtt.ToString($inv), $jitter.ToString($inv)
            [IO.File]::WriteAllText("$($info.Root)\latency.txt", "$line`n")
            $deadline = [DateTime]::UtcNow.AddSeconds(3)
            do { Start-Sleep -Milliseconds 250; $state = Read-DualFields (Read-DualText "$($info.Root)\latency-state.txt") }
            while ([DateTime]::UtcNow -lt $deadline -and ($state.rttMs -ne $rtt.ToString($inv) -or $state.jitterMs -ne $jitter.ToString($inv)))
            return [ordered]@{ latency = $line; relay = $state; applied = ($state.rttMs -eq $rtt.ToString($inv) -and $state.jitterMs -eq $jitter.ToString($inv)) }
        }
        'ready' {
            # Test switch for the guest's roomReady (tools/dual/guest-probe.lua).
            if (!($Words.Count -eq 2 -and $Words[1] -cin 'normal', 'drop') -and
                !($Words.Count -eq 3 -and $Words[1] -ceq 'delay' -and $Words[2] -cmatch '\A\d{1,3}(\.\d+)?\z')) {
                throw 'Use dual ready normal|drop|delay <seconds>.'
            }
            $info = Get-DualCurrent
            $line = ($Words | Select-Object -Skip 1) -join ' '
            [IO.File]::WriteAllText("$($info.Root)\guest\profile\Hades2Together\dual-ready-mode.txt", "$line`n")
            return [ordered]@{ readyMode = $line }
        }
        'rtt' {
            $info = Get-DualCurrent
            if ($Words.Count -eq 1) { return Get-DualRttReport $info }
            $count = 0
            if ($Words.Count -ne 2 -or ![int]::TryParse($Words[1], [ref]$count) -or $count -lt 1 -or $count -gt 1000) { throw 'Use dual rtt [count 1..1000].' }
            $id = Write-DualCommand $info "rtt $count"
            return [ordered]@{ queued = "rtt $count"; command = $id; note = 'Each sample takes about one second. Run dual rtt for the report.' }
        }
        'mouse' {
            # Test tool: window-level mouse passthrough of both game windows (style bits only).
            if (!($Words.Count -eq 1 -or ($Words.Count -eq 3 -and $Words[1] -ceq 'passthrough' -and $Words[2] -cin 'on', 'off'))) {
                throw 'Use dual mouse [passthrough on|off].'
            }
            $info = Get-DualCurrent
            $rows = [ordered]@{}
            foreach ($name in $script:DualNames) {
                $process = Get-DualProcess $info $name
                if (!$process) { continue }
                $game = @(Get-DualWindows $process.Id | Where-Object { $_.Title -eq 'Hades II' })
                if ($game.Count -ne 1) { $rows[$name] = "game windows=$($game.Count)"; continue }
                $rows[$name] = if ($Words.Count -eq 3) { Set-DualMousePassthrough $game[0].Handle ($Words[2] -ceq 'on') } else { Get-DualMouseState $game[0].Handle }
            }
            if (!$rows.Count) { throw 'No dual instance is running.' }
            if ($Words.Count -eq 3) {
                [IO.File]::AppendAllText("$($info.Root)\dual-events.txt", ("{0} mouse passthrough {1}`r`n" -f [DateTime]::UtcNow.ToString('o'), $Words[2]))
            }
            return $rows
        }
        'reload' {
            # Hot reload of the package's plugin from this checkout (src/ and the probes); no restart.
            if ($Words.Count -ne 1) { throw 'Use dual reload.' }
            return Invoke-DualReload (Get-DualCurrent)
        }
        'reset' {
            # Both instances back to the state of a fresh dual start (safe) or of a checkpoint; no restart.
            if ($Words.Count -gt 2 -or ($Words.Count -eq 2 -and $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,40}\z')) { throw 'Use dual reset [safe|<checkpoint>].' }
            $target = if ($Words.Count -eq 2) { $Words[1] } else { 'safe' }
            return Invoke-DualReset (Get-DualCurrent) $target
        }
        'checkpoint' {
            return Invoke-DualCheckpoint (Get-DualCurrent) @($Words | Select-Object -Skip 1)
        }
        'fingerprint' {
            return Invoke-DualFingerprint (Get-DualCurrent) @($Words | Select-Object -Skip 1)
        }
        default {
            return [ordered]@{ usage = 'dual prepare [Setup.exe] [guestview] | start [guest] | status | enter <map> [timeout] | god <seat|all> on|off|lock | ready normal|drop|delay <s> | latency <rttMs> [jitterMs] | stop | input <x> <y> [seconds] [Attack1|Attack2] | rtt [count] | mouse [passthrough on|off] | reload | reset [safe|<checkpoint>] | checkpoint save <name>|list | fingerprint [save <name>|compare <name> [combat]]' }
        }
    }
}
