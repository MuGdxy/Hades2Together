# Test-only backend for `h2t.ps1 trio` (docs/trio.md, D048/D051): the shared
# resident test environment of three Hades II on this machine -- a dedicated
# server (role serve, seats nobody) and two equal guests (play, guest view)
# that take seat 1 and seat 2 over loopback TCP, each through its own latency
# relay. The instances stay running between tasks; a task takes them with
# `trio run --owner <task> --expect <duration> --cmd "..."` (lock.ps1): reload of its checkout's
# src + reset, the command, reset safe, release.
# Dot-source this file; Invoke-TrioAction returns objects.
. "$PSScriptRoot/../dual/dual.ps1"
. "$PSScriptRoot/lock.ps1"
. "$PSScriptRoot/pool.ps1"
. "$PSScriptRoot/../media/record.ps1"   # recording life (Stop-TrioRecording) needs it at script scope
. "$PSScriptRoot/page.ps1"
. "$PSScriptRoot/wait.ps1"
. "$PSScriptRoot/state.ps1"
. "$PSScriptRoot/boss.ps1"
. "$PSScriptRoot/scale.ps1"
. "$PSScriptRoot/lang.ps1"
. "$PSScriptRoot/presence.ps1"

$script:TrioNames = 'server', 'guest1', 'guest2'
$script:TrioGuests = 'guest1', 'guest2'
$script:TrioSeat = @{ guest1 = 1; guest2 = 2 }
$script:TrioPlayer = @{ guest1 = 'Guest1'; guest2 = 'Guest2' }

# The store of this command: H2T_TRIO_ROOT (set by trio run for its command, or
# by a test), else the extra set whose lock the calling shell holds (a
# multi-step trio reload --owner the pool placed on set N), else the main set
# (pool.ps1 Get-TrioPoolBase: the fixed trio-shared as before).
function Get-TrioStore {
    if ($env:H2T_TRIO_ROOT) {
        $path = $env:H2T_TRIO_ROOT
        if ($path -notmatch '\A[A-Za-z]:[\\/]') { throw 'H2T_TRIO_ROOT must be an absolute local directory.' }
        return $path
    }
    if (!$script:TrioStoreResolved) { $script:TrioStoreResolved = Get-TrioHeldStore }
    return $script:TrioStoreResolved
}

function Get-TrioHeldStore {
    $base = Get-TrioPoolBase
    $held = @()
    for ($i = 2; $i -le (Get-TrioPoolMax); $i++) {
        $lock = Read-TrioLockFile (Get-TrioLockPath (Get-TrioPoolStore $i))
        if ($lock) { $held += , @($i, $lock) }
    }
    if (!$held.Count) { return $base }
    $parent = [int](Get-CimInstance Win32_Process -Filter "ProcessId = $PID").ParentProcessId
    foreach ($h in $held) { if ([int]$h[1].pid -eq $parent -and (Test-TrioHolderAlive $h[1])) { return Get-TrioPoolStore $h[0] } }
    return $base
}

# The checkout whose src a reload syncs: this one, or H2T_TRIO_REPO (the page
# reloads the checkout of the last sync; its tools snapshot has no src).
function Get-TrioRepo {
    if ($env:H2T_TRIO_REPO) { return (Get-Item -LiteralPath $env:H2T_TRIO_REPO).FullName }
    return (Get-Item "$PSScriptRoot/../..").FullName
}

function Get-TrioInfo {
    $root = Join-Path (Get-TrioStore) 'package'
    if (!(Test-Path -LiteralPath "$root\trio.json")) { throw 'No trio package. Run trio run --owner <task> --expect 30m --cmd "h2t.ps1 trio prepare <Setup.exe>" first.' }
    return [IO.File]::ReadAllText("$root\trio.json") | ConvertFrom-Json
}

function Get-TrioProfile($Info, [string]$Name) { return "$($Info.Root)\$Name\profile\Hades2Together" }

function Write-TrioEvent($Info, [string]$Text) {
    [IO.File]::AppendAllText("$($Info.Root)\dual-events.txt", ('{0} {1}' -f [DateTime]::UtcNow.ToString('o'), $Text) + "`r`n")
}

# Guests side by side across the top of the primary work area (16:9 each),
# the server below them, centred and as large as the rest allows.
function Get-TrioLayout {
    $x, $y, $w, $h = [H2TDualWindow]::WorkArea() -split ' ' | ForEach-Object { [int]$_ }
    $caption = 40
    $gw = [Math]::Floor($w / 2); $gh = [Math]::Floor($gw * 9 / 16) + $caption
    $maxGuest = [Math]::Floor($h * 0.62)
    if ($gh -gt $maxGuest) { $gh = $maxGuest; $gw = [Math]::Floor(($gh - $caption) * 16 / 9) }
    $sh = $h - $gh; $sw = [Math]::Floor(($sh - $caption) * 16 / 9)
    if ($sw -gt $w) { $sw = $w; $sh = [Math]::Floor($sw * 9 / 16) + $caption }
    $left = $x + [Math]::Floor(($w - 2 * $gw) / 2)
    return [ordered]@{
        guest1 = [pscustomobject]@{ X = $left; Y = $y; Width = $gw; Height = $gh }
        guest2 = [pscustomobject]@{ X = $left + $gw; Y = $y; Width = $gw; Height = $gh }
        server = [pscustomobject]@{ X = $x + [Math]::Floor(($w - $sw) / 2); Y = $y + $gh; Width = $sw; Height = $sh }
    }
}

function Get-TrioGameWindow($Info, [string]$Name) {
    $process = Get-DualProcess $Info $Name
    if (!$process) { return $null }
    $game = @(Get-DualWindows $process.Id | Where-Object { Test-DualGameTitle $_.Title })
    if ($game.Count -ne 1) { return $null }
    return $game[0]
}

# The unique title of an instance's window: "Hades II [<set>-<name>]" (set 1 outside the pool).
function Get-TrioWindowTitle([string]$Name) {
    $set = Get-TrioPoolIndex (Get-TrioStore)
    return "Hades II [$(if ($set) { $set } else { 1 })-$Name]"
}

function Set-TrioTiles($Info) {
    $tiles = Get-TrioLayout
    $placed = [ordered]@{}
    foreach ($name in $script:TrioNames) {
        $window = Get-TrioGameWindow $Info $name
        if (!$window) { $placed[$name] = 'no game window'; continue }
        $t = $tiles[$name]
        [H2TDualWindow]::Fit([IntPtr]$window.Handle, $t.X, $t.Y, $t.Width, $t.Height)
        # Its own window only (an instance started before the unique titles gets it here).
        if ($window.Title -cne (Get-TrioWindowTitle $name)) { $null = [H2TDualTitle]::Set([IntPtr]$window.Handle, (Get-TrioWindowTitle $name)) }
        $null = Set-DualMousePassthrough $window.Handle $true
        $placed[$name] = [ordered]@{ tile = $t; window = Get-DualWindowState $window.Handle; mouse = (Get-DualMouseState $window.Handle).passthrough }
    }
    return $placed
}

# ---------------------------------------------------------------- relays ----

function Stop-TrioProxy($Info, [string]$Guest) {
    $pidFile = "$($Info.Root)\latency-$Guest.pid"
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

function Test-TrioProxy($Info, [string]$Guest) {
    $text = Read-DualText "$($Info.Root)\latency-$Guest.pid"
    if (!$text) { return $false }
    $id, $ticks = $text -split ' '
    $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    return [bool]($process -and $process.StartTime.ToUniversalTime().Ticks -eq [long]$ticks)
}

function Start-TrioProxy($Info, [string]$Guest) {
    if (Test-TrioProxy $Info $Guest) { return $null }
    $null = Stop-TrioProxy $Info $Guest
    $python = (Get-Command python.exe -ErrorAction Stop).Source
    $config = "$($Info.Root)\latency-$Guest.txt"
    if (!(Test-Path -LiteralPath $config)) { [IO.File]::WriteAllText($config, "0 0`n") }
    $arguments = @("`"$PSScriptRoot\..\dual\latency.py`"", '--listen', $Info.ProxyPorts.$Guest, '--target', $Info.Endpoint,
        '--config', "`"$config`"", '--state', "`"$($Info.Root)\latency-$Guest-state.txt`"")
    $process = Start-Process -FilePath $python -ArgumentList $arguments -WindowStyle Hidden -PassThru
    [IO.File]::WriteAllText("$($Info.Root)\latency-$Guest.pid", "$($process.Id) $($process.StartTime.ToUniversalTime().Ticks)")
    Write-TrioEvent $Info "latency relay $Guest pid=$($process.Id) listen=$($Info.ProxyPorts.$Guest) target=$($Info.Endpoint)"
    return $process.Id
}

function Get-TrioLatency($Info, [string]$Guest) {
    return [ordered]@{ setting = Read-DualText "$($Info.Root)\latency-$Guest.txt"
        relay = Read-DualFields (Read-DualText "$($Info.Root)\latency-$Guest-state.txt"); running = Test-TrioProxy $Info $Guest }
}

# -------------------------------------------------------------- readback ----

function Get-TrioRoster($Info) {
    $facts = Get-DualAuthorityFacts $Info 'server'
    $seats = [ordered]@{}
    foreach ($m in [regex]::Matches([string]$facts.roster, '(\d+):([^:,\s]+):(up|down)')) { $seats[$m.Groups[1].Value] = "$($m.Groups[2].Value):$($m.Groups[3].Value)" }
    return [ordered]@{ facts = $facts; seats = $seats }
}

function Test-TrioSeatUp($Info, [string]$Guest) {
    $roster = Get-TrioRoster $Info
    return $roster.seats["$($script:TrioSeat[$Guest])"] -ceq "$($script:TrioPlayer[$Guest]):up"
}

function Wait-TrioSeat($Info, [string]$Guest, [int]$TimeoutSeconds = 150) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-TrioSeatUp $Info $Guest) { return $true }
        if (!(Get-DualProcess $Info $Guest)) { throw "$Guest exited while joining." }
        Start-Sleep -Milliseconds 700
    }
    throw "Timed out after $TimeoutSeconds s waiting for $Guest at seat $($script:TrioSeat[$Guest]) (roster=$((Get-TrioRoster $Info).facts.roster))."
}

function Get-TrioBuild($Info, [string]$Name) {
    $text = Read-DualText "$(Get-DualPluginPath $Info $Name)\dual_build.lua"
    $fields = [ordered]@{}
    if ($text) { foreach ($m in [regex]::Matches($text, '(\w+) = "([^"]*)"')) { $fields[$m.Groups[1].Value] = $m.Groups[2].Value } }
    return $fields
}

function Get-TrioRole($Info, [string]$Name) {
    $text = Read-DualText "$(Get-DualPluginPath $Info $Name)\config.lua"
    if ($text -cmatch 'config\.role = "([^"]+)"') { return $Matches[1] }
}

function Get-TrioGuestFacts($Info, [string]$Guest) {
    $profile = Get-TrioProfile $Info $Guest
    $probe = Read-DualFields (Read-DualText "$profile\dual-probe-state.txt")
    $view = Get-DualViewStatus $Info $Guest
    $row = [ordered]@{ connection = $probe.connection; seat = $probe.seat; reload = $probe.reload; build = $probe.build; reset = $probe.reset
        readyState = Read-DualFields (Read-DualText "$profile\dual-ready-state.txt") }
    if ($view) {
        $row.localRoom = $view.localRoom.value; $row.viewRoom = $view.view.room; $row.viewInst = $view.view.inst; $row.alignedInst = $view.seatAlign.inst
        $row.ownSteady = $view.ownSeat.steady; $row.ownErrNow = $view.ownSeat.errNow
        $row.counters = Get-DualGuestCounters $view
        $row.viewLocalForeign = $view.viewLocal.foreign; $row.viewLocalSubset = $view.viewLocal.subset; $row.viewSendRefused = $view.viewSend.refused
        # The Crossroads local mode (D068): the guest runs its own hub map (client/hub_local.lua).
        $row.hubMode = $view.hubLocal.mode; $row.hubInstalled = $view.hubLocal.installed; $row.hubLocalMap = $view.hubLocal.localHub
    }
    return $row
}

function Get-TrioStatus($Info, [switch]$Quick) {
    $first = @{}
    if (!$Quick) {
        foreach ($name in $script:TrioNames) { $first[$name] = Get-DualInstanceStatus $Info $name }
        # D053: poll until every running instance's heartbeat frame counter moved (5 s timeout).
        $deadline = [DateTime]::UtcNow.AddSeconds(5)
        do {
            $pending = @($script:TrioNames | Where-Object { $first[$_].running -and $first[$_].frames -and
                [long](Read-DualFields (Read-DualText "$($Info.Root)\$_\profile\Hades2Together\dual-heartbeat.txt")).frames -le [long]$first[$_].frames })
            if ($pending.Count) { Start-Sleep -Milliseconds 100 }
        } while ($pending.Count -and [DateTime]::UtcNow -lt $deadline)
    }
    $instances = [ordered]@{}
    foreach ($name in $script:TrioNames) {
        $row = Get-DualInstanceStatus $Info $name
        if (!$Quick) {
            $row.advancing = [bool]($row.frames -and $first[$name].frames -and [long]$row.frames -gt [long]$first[$name].frames -and $row.heartbeatAgeSeconds -le 30)
        }
        $row.role = Get-TrioRole $Info $name
        $row.language = Get-TrioLanguageState $Info $name
        $row.build = Get-TrioBuild $Info $name
        if ($name -cne 'server') {
            $row.expectedSeat = $script:TrioSeat[$name]
            $row.guest = Get-TrioGuestFacts $Info $name
            $row.latency = Get-TrioLatency $Info $name
        }
        $instances[$name] = $row
    }
    $roster = Get-TrioRoster $Info
    $sync = Read-DualText "$(Join-Path (Get-TrioStore) 'build.json')"
    return [ordered]@{
        trio = Get-TrioPoolIndex (Get-TrioStore); root = $Info.Root; map = $Info.Map; endpoint = $Info.Endpoint
        lock = Get-TrioLockState (Get-TrioStore)
        build = if ($sync) { $sync | ConvertFrom-Json } else { $null }
        instances = $instances
        roster = $roster.facts.roster; players = $roster.facts.players; roomSync = $roster.facts.roomSync
        enter = $roster.facts.enter; god = $roster.facts.god
        seatsOk = [bool]((Test-TrioSeatUp $Info 'guest1') -and (Test-TrioSeatUp $Info 'guest2') -and
            $instances.guest1.guest.seat -ceq '1' -and $instances.guest2.guest.seat -ceq '2')
        lockNameExists = Test-DualMutexName
        web = Get-TrioWeb
    }
}

# ------------------------------------------------------------- lifecycle ----

# Starts what is missing and tiles all three. The server first; guest1 joins
# before guest2 so seat numbers follow join order (Session.join). A seat is
# reserved by name, so a restarted guest takes its old seat back; after a
# server restart both guests rejoin from scratch (in order).
function Start-Trio($Info) {
    if ($Info.Map -cnotin $script:DualSafeRooms) { throw "The trio package starts in $($Info.Map); prepare again (safe room: $($script:DualSafeRooms -join ', '))." }
    $ours = @($script:TrioNames | ForEach-Object { Get-DualProcess $Info $_ } | Where-Object { $_ } | ForEach-Object { $_.Id })
    # The games of the other trio sets of the pool (pool.ps1) are not foreign.
    $pool = Get-TrioProjectProcesses
    $foreign = @(Get-Process Hades2 -ErrorAction SilentlyContinue | Where-Object { $ours -notcontains $_.Id -and !($pool.ContainsKey($_.Id) -and $pool[$_.Id].set -gt 0) })
    if ($foreign.Count) { throw "Another Hades II is running (PID $($foreign.Id -join ', ')): close it (dual stop) first." }
    # Two sets starting at once race on the stock single-instance mutex (a new
    # game exits while another one's "sg_Hades II" is not closed yet): starts are serialized.
    $startMutex = New-Object Threading.Mutex($false, 'Local\H2T-TrioStart')
    $ownsStart = $false
    try { $ownsStart = $startMutex.WaitOne(600000) } catch [Threading.AbandonedMutexException] { $ownsStart = $true }
    if (!$ownsStart) { throw 'Another trio set has been starting for 10 minutes (mutex H2T-TrioStart).' }
    try { return Start-TrioLocked $Info }
    finally { $startMutex.ReleaseMutex(); $startMutex.Dispose() }
}

function Start-TrioLocked($Info) {
    if (!(Get-Process steam -ErrorAction SilentlyContinue)) { throw 'Start the Steam client first: without it Hades II relaunches itself through Steam from the install directory.' }
    $os = Get-CimInstance Win32_OperatingSystem
    $memory = [ordered]@{ freeMB = [int]($os.FreePhysicalMemory / 1024); totalMB = [int]($os.TotalVisibleMemorySize / 1024) }
    $started = @()
    $tiles = Get-TrioLayout
    # Each window's language (D065): language.txt, default zh-CN, passed as /lang=<id>.
    Initialize-TrioLanguage $Info
    # A process whose game thread stopped (a stock script error dialog, a hang) keeps running
    # but its heartbeat (H2T-DualProbe, every frame batch) goes stale: restart it like a crash.
    foreach ($name in $script:TrioNames) {
        $process = Get-DualProcess $Info $name
        if (!$process) { continue }
        $age = (Get-DualInstanceStatus $Info $name).heartbeatAgeSeconds
        if ($null -ne $age -and $age -gt 20) {
            $process.Kill(); $null = $process.WaitForExit(10000)
            $started += "killed-stale:$name=$($process.Id) heartbeatAge=$age"
        }
    }
    $serverUp = [bool](Get-DualProcess $Info 'server')
    if (!$serverUp) {
        # Guests of an old server hold seats it no longer knows: restart them in order.
        foreach ($guest in $script:TrioGuests) {
            $process = Get-DualProcess $Info $guest
            if ($process) { $process.Kill(); $null = $process.WaitForExit(10000); $started += "stopped:$guest=$($process.Id)" }
        }
        $started += (Start-TrioInstance $Info 'server' $tiles.server)
    }
    foreach ($guest in $script:TrioGuests) {
        $null = Start-TrioProxy $Info $guest
        if (!(Get-DualProcess $Info $guest)) {
            $started += (Start-TrioInstance $Info $guest $tiles[$guest])
            $null = Wait-TrioSeat $Info $guest
        }
    }
    # One control page for the pool, run by the main set (it shows every set).
    $web = if ((Get-TrioPoolIndex (Get-TrioStore)) -gt 1) { [ordered]@{ state = 'main set hosts the page'; web = Get-TrioWeb } } else { Start-TrioWeb $Info }
    $watch = Start-TrioLockWatch (Get-TrioStore)
    Write-TrioEvent $Info "start freeMB=$($memory.freeMB) started=$(@($started | ForEach-Object { if ($_ -is [string]) { $_ } else { "$($_.name)=$($_.pid)" } }) -join ',')"
    $tiles = Set-TrioTiles $Info
    $result = [ordered]@{ state = 'running'; memoryBefore = $memory; started = $started; web = $web; lockWatch = $watch; tiles = $tiles }
    # A recording of this set follows the restarted windows by itself (obs.py follow, started by record start).
    return $result
}

# Sync the unified v0.1.0 loader DLL (host-input + headless H1-H6 + steam-bridge) onto the
# stopped server instance when H2T_TRIO_HEADLESS=1. Returns its 8-char SHA-256 prefix (or '').
function Sync-TrioHeadlessLoader($Info) {
    $src = Get-TrioHeadlessLoaderPath
    if (!$src) { throw 'H2T_TRIO_HEADLESS=1 requires unified d3d12_.dll (set H2T_HEADLESS_LOADER_DLL or build h2t-v010-loader/build/d3d12_.dll).' }
    $dst = "$($Info.Root)\server\Ship\d3d12.dll"
    $srcHash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
    $dstHash = if (Test-Path -LiteralPath $dst -PathType Leaf) { (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash } else { '' }
    if ($dstHash -cne $srcHash) {
        if (Get-DualProcess $Info 'server') { throw 'Cannot replace server Ship/d3d12.dll while server is running.' }
        Copy-Item -LiteralPath $src -Destination $dst -Force
        Write-TrioEvent $Info "headless-loader synced server d3d12.dll sha256=$($srcHash.Substring(0, 12)) from=$src"
    }
    return $srcHash.Substring(0, 8)
}

function Get-TrioLaunchSignature([string]$Name) {
    $options = @(Get-TrioRenderOptions $Name)
    $sig = $options -join ' '
    if ($Name -ceq 'server' -and (Test-TrioServerHeadless)) {
        $src = Get-TrioHeadlessLoaderPath
        $tag = if ($src) { (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.Substring(0, 8) } else { 'missing' }
        $sig = ($sig + " [headless=1 loader=$tag]").Trim()
    }
    return $sig
}

# One instance with the pool's render settings (pool.ps1 Get-TrioRenderOptions) and its
# unique window title; launch.txt records the options (and headless marker) it started with.
function Start-TrioInstance($Info, [string]$Name, $Tile) {
    $options = @(Get-TrioRenderOptions $Name)
    $headless = ($Name -ceq 'server') -and (Test-TrioServerHeadless)
    if ($headless) {
        $null = Sync-TrioHeadlessLoader $Info
    }
    $row = Start-DualInstance $Info $Name $Tile $options (Get-TrioWindowTitle $Name) -Headless:$headless
    $sig = Get-TrioLaunchSignature $Name
    [IO.File]::WriteAllText("$($Info.Root)\$Name\launch.txt", $sig)
    $row.options = $sig
    return $row
}

# Instances that run with other render/headless options than configured (launch.txt): name -> "had -> wants".
function Get-TrioRenderDrift($Info) {
    $drift = [ordered]@{}
    foreach ($name in $script:TrioNames) {
        if (!(Get-DualProcess $Info $name)) { continue }
        $had = Read-DualText "$($Info.Root)\$name\launch.txt"
        if ($null -eq $had) { $had = '' }
        $wants = Get-TrioLaunchSignature $name
        if ($had -cne $wants) { $drift[$name] = "'$had' -> '$wants'" }
    }
    return $drift
}

function Stop-Trio($Info) {
    $stopped = @()
    foreach ($name in @('guest2', 'guest1', 'server')) {
        $process = Get-DualProcess $Info $name
        if ($process) {
            $process.Kill()
            if (!$process.WaitForExit(10000)) { throw "Cannot confirm exit of $name PID $($process.Id)." }
            $stopped += "$name=$($process.Id)"
        }
    }
    foreach ($guest in $script:TrioGuests) { $relay = Stop-TrioProxy $Info $guest; if ($relay) { $stopped += "latency-$guest=$relay" } }
    Write-TrioEvent $Info "stop $($stopped -join ' ')"
    return [ordered]@{ state = 'stopped'; stopped = $stopped; remaining = @(Get-Process Hades2 -ErrorAction SilentlyContinue | ForEach-Object Id) }
}

# All three run and update (heartbeat at most 20 s old; a stock script error dialog
# leaves the process alive with its game thread stopped).
function Test-TrioRunning($Info) {
    foreach ($name in $script:TrioNames) {
        if (!(Get-DualProcess $Info $name)) { return $false }
        $age = (Get-DualInstanceStatus $Info $name).heartbeatAgeSeconds
        if ($null -ne $age -and $age -gt 20) { return $false }
    }
    return $true
}

# Hot reload of the three plugins from this checkout (src/ and the probes).
function Invoke-TrioReload($Info) {
    $repo = Get-TrioRepo
    $build = Get-DualBuild $repo
    $git = Get-TrioGitFacts $repo
    $port = [int]($Info.Endpoint -split ':')[1]
    $before = [ordered]@{
        server = (Read-DualFields ((Read-DualText "$(Get-TrioProfile $Info 'server')\dual-fingerprint.txt") -replace '\Afp ', ''))
    }
    foreach ($guest in $script:TrioGuests) { $before[$guest] = Read-DualFields (Read-DualText "$(Get-TrioProfile $Info $guest)\dual-probe-state.txt") }
    $offsets = @{}
    $started = [DateTime]::UtcNow
    $written = [ordered]@{}
    foreach ($name in $script:TrioNames) {
        $files = Get-DualPluginFiles $repo $name $port $true $build (Get-TrioConfig)
        # The reload is judged from the log after the sync of this instance completed: its
        # offset is taken when sync.hold goes away, just before the dual_build.lua write that
        # triggers the one reload of the complete package (reruns during the sync are deferred).
        $offsets[$name] = Get-DualLogLength $Info $name
        $mark = { param($Step) if ($Step -ceq 'unhold') { $offsets[$name] = Get-DualLogLength $Info $name } }  # runs in this scope (dynamic scoping: $offsets, $name, $Info)
        $written[$name] = @(Write-DualPluginFiles (Get-DualPluginPath $Info $name) $files $mark)
    }
    [IO.File]::WriteAllText((Join-Path (Get-TrioStore) 'build.json'), ([ordered]@{ branch = $git.branch; commit = $build; repo = $repo
        syncedAt = [DateTime]::UtcNow.ToString('o'); by = $env:H2T_TRIO_OWNER } | ConvertTo-Json -Compress))
    $result = [ordered]@{ build = $build; branch = $git.branch; written = $written }
    if (!(Test-TrioRunning $Info)) { $result.state = 'synced'; $result.note = 'Not all three run; the files take effect at the next start.'; return $result }
    # Another branch layout changed the coordinator (src/reload.lua), which a hot
    # reload cannot replace: start the instances again on the synced files.
    if (Test-DualCoordinatorChanged $written) {
        $result.stop = Stop-Trio $Info
        $result.start = Start-Trio (Get-TrioInfo)
        $result.state = 'restarted'
        $result.note = 'src/reload.lua changed: the three instances were started again on the synced files.'
        $result.ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
        Write-TrioEvent $Info "reload restarted build=$build branch=$($git.branch) ms=$($result.ms)"
        return $result
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        Start-Sleep -Milliseconds 300
        $after = [ordered]@{ server = (Read-DualFields ((Read-DualText "$(Get-TrioProfile $Info 'server')\dual-fingerprint.txt") -replace '\Afp ', '')) }
        foreach ($guest in $script:TrioGuests) { $after[$guest] = Read-DualFields (Read-DualText "$(Get-TrioProfile $Info $guest)\dual-probe-state.txt") }
        $done = [ordered]@{
            server = $after.server.reload -cmatch '\A\d+\z' -and $after.server.reload -ne $before.server.reload -and $after.server.build -ceq $build
            guest1 = $after.guest1.reload -cmatch '\A\d+\z' -and $after.guest1.reload -ne $before.guest1.reload
            guest2 = $after.guest2.reload -cmatch '\A\d+\z' -and $after.guest2.reload -ne $before.guest2.reload
        }
        # The running copy refused the files: the resident state schema changed (src/reload.lua).
        $refused = @($script:TrioNames | Where-Object { (ConvertTo-TrioCount $after[$_].refused) -gt (ConvertTo-TrioCount $before[$_].refused) })
    } while ([DateTime]::UtcNow -lt $deadline -and !($done.server -and $done.guest1 -and $done.guest2) -and !$refused.Count)
    if ($refused.Count) {
        $result.refused = [ordered]@{}
        foreach ($name in $refused) { $result.refused[$name] = "schema $($after[$name].schema) refused=$($after[$name].refused)" }
        $result.stop = Stop-Trio $Info
        $result.start = Start-Trio (Get-TrioInfo)
        $result.state = 'restarted'
        $result.note = 'resident state schema changed (src/reload.lua STATE_SCHEMA): the running copies refused the hot reload; the three instances were started again on the synced files.'
        $result.ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
        Write-TrioEvent $Info "reload restarted (schema) build=$build branch=$($git.branch) refused=$($refused -join ',') ms=$($result.ms)"
        return $result
    }
    $result.ms = [int]([DateTime]::UtcNow - $started).TotalMilliseconds
    $result.reload = [ordered]@{}
    foreach ($name in $script:TrioNames) { $result.reload[$name] = "$($before[$name].reload)->$($after[$name].reload)" }
    $result.log = [ordered]@{}
    foreach ($name in $script:TrioNames) { $result.log[$name] = @(Get-DualLogTail $Info $name $offsets[$name] | Select-Object -Last 6) }
    $failed = @($result.log.Values | ForEach-Object { $_ } | Where-Object { $_ -match 'Lua load failed|rebind failed' })
    $result.state = if (!($done.server -and $done.guest1 -and $done.guest2)) { 'timeout' } elseif ($failed.Count) { 'failed' } else { 'reloaded' }
    Write-TrioEvent $Info "reload $($result.state) build=$build branch=$($git.branch) ms=$($result.ms)"
    return $result
}

# Server back to the safe room, a checkpoint, or a cold boot into -Map (Target
# new, -Options preset=<name> / set=<path=value>, docs/milestone.md); both
# guests follow and align.
function Invoke-TrioReset($Info, [string]$Target, [int]$TimeoutSeconds = 150, [string]$Map = '', [string[]]$Options = @()) {
    foreach ($name in $script:TrioNames) { if (!(Get-DualProcess $Info $name)) { throw "The $name instance is not running." } }
    $started = [DateTime]::UtcNow
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $before = @{}
    foreach ($guest in $script:TrioGuests) { $before[$guest] = Get-TrioGuestFacts $Info $guest; $null = Write-DualOwnInput $Info @() $guest }
    $statusPath = "$(Get-TrioProfile $Info 'server')\dual-reset-status.txt"
    # A named checkpoint may be read from its file (M0 G3): make sure the directory exists.
    if ($Target -cne 'safe') { $null = Initialize-TrioMilestoneDir $Info }
    $line = if ($Target -ceq 'new') { (@("reset new $Map $id") + $Options) -join ' ' } else { "reset $Target $id" }
    Write-DualControl $Info @($line) 'server'
    $deadline = $started.AddSeconds($TimeoutSeconds)
    $status = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 200
        $status = Read-DualText $statusPath
        if ($status -cmatch "\A(ready|failed) id=$id ") { break }
    }
    if ($status -cnotmatch "\Aready id=$id ") { throw "trio reset $Target did not get ready: $status" }
    $serverReady = [DateTime]::UtcNow
    $fields = Read-DualFields $status
    $aligned = [ordered]@{}
    foreach ($guest in $script:TrioGuests) {
        while ([DateTime]::UtcNow -lt $deadline) {
            $g = Get-TrioGuestFacts $Info $guest
            $followed = $g.localRoom -ceq $fields.map -and $g.viewRoom -ceq $fields.map -and
                $g.viewInst -and $g.viewInst -cne $before[$guest].viewInst -and $g.alignedInst -ceq $g.viewInst
            # A hub in local mode (D068): the guest installed a new state and its own hub load reached the map.
            $local = $g.hubMode -ceq 'local' -and $g.hubLocalMap -ceq $fields.map -and $g.hubInstalled -and $g.hubInstalled -cne $before[$guest].hubInstalled
            if ($g.connection -ceq 'joined' -and ($followed -or $local)) { $aligned[$guest] = [int]([DateTime]::UtcNow - $started).TotalMilliseconds; break }
            Start-Sleep -Milliseconds 200
        }
        if (!$aligned.Contains($guest)) { throw "$guest did not follow into $($fields.map) (last: $((Get-TrioGuestFacts $Info $guest) | ConvertTo-Json -Compress -Depth 4))." }
    }
    foreach ($guest in $script:TrioGuests) {
        $command = Write-DualCommand $Info 'reset' $guest
        $until = [DateTime]::UtcNow.AddSeconds(10)
        while ([DateTime]::UtcNow -lt $until -and (Read-DualFields (Read-DualText "$(Get-TrioProfile $Info $guest)\dual-probe-state.txt")).reset -cne "$command") { Start-Sleep -Milliseconds 150 }
        # The next view-status write after the counter reset is the baseline (written every 0.25 s).
        $statusPath = "$(Get-TrioProfile $Info $guest)\view-status.txt"
        $stamp = (Get-Item -LiteralPath $statusPath).LastWriteTimeUtc
        $until = [DateTime]::UtcNow.AddSeconds(5)
        while ([DateTime]::UtcNow -lt $until -and (Get-Item -LiteralPath $statusPath).LastWriteTimeUtc -le $stamp) { Start-Sleep -Milliseconds 50 }
        [IO.File]::WriteAllText("$($Info.Root)\$guest-baseline.json", ((Get-DualGuestCounters (Get-DualViewStatus $Info $guest)) | ConvertTo-Json -Compress))
    }
    $done = [DateTime]::UtcNow
    Write-TrioEvent $Info "reset $Target id=$id ms=$([int]($done - $started).TotalMilliseconds)"
    return [ordered]@{ state = 'ready'; target = $Target; id = $id; map = $fields.map
        ms = [ordered]@{ server = [int]($serverReady - $started).TotalMilliseconds; guest1 = $aligned.guest1; guest2 = $aligned.guest2; total = [int]($done - $started).TotalMilliseconds }
        serverStatus = $status }
}

# Isolation and gate counters of both guests, deltas since the last reset (D040).
function Get-TrioIsolation($Info) {
    $rows = [ordered]@{}
    foreach ($guest in $script:TrioGuests) {
        $view = Get-DualViewStatus $Info $guest
        if (!$view) { $rows[$guest] = $null; continue }
        $counters = Get-DualGuestCounters $view
        $row = [ordered]@{ counters = $counters; viewLocalForeign = $view.viewLocal.foreign; viewLocalSubset = $view.viewLocal.subset
            viewSendRefused = $view.viewSend.refused }
        $baseline = "$($Info.Root)\$guest-baseline.json"
        if (Test-Path -LiteralPath $baseline) {
            $b = [IO.File]::ReadAllText($baseline) | ConvertFrom-Json
            $delta = [ordered]@{}
            foreach ($key in @($counters.Keys)) { $delta[$key] = $counters[$key] - [int]$b.$key }
            $row.sinceReset = $delta
        }
        $rows[$guest] = $row
    }
    return $rows
}

# D040 screenshot guard readback (shotiso, `trio shots`), per instance since it
# started: shotGuard = armed:<why>|off:<why> (src/hack/shot_guard.lua via the
# probes), refused = the engine's own count of refused screenshots
# (App.cpp:721 "CheckBugReporter: screenshot was requested, but no screenshot
# was captured."), written = screenshots the engine still saved ("Screenshot
# marked ready: <path>" / "Saved Screenshot to <path>", with the paths),
# scriptErrors = stock script errors ("Script error:", LuaExt.cpp). Read from
# the instance's own engine log Ship\Hades II.log (/alternateloglocation) and
# the loader's copy (ReturnOfModding\LogOutput.log*), the larger count each.
function Get-TrioShots($Info) {
    $rows = [ordered]@{}
    foreach ($name in $script:TrioNames) {
        $guard = if ($name -ceq 'server') {
            (Read-DualFields ((Read-DualText "$(Get-TrioProfile $Info 'server')\dual-fingerprint.txt") -replace '\Afp ', '')).shotGuard
        } else { (Read-DualFields (Read-DualText "$(Get-TrioProfile $Info $name)\dual-probe-state.txt")).shotGuard }
        $redirect = if ($name -ceq 'server') {
            $svStatus = Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt"
            if ($svStatus -cmatch '(?m)^savedGamesRedirect ([^\r\n]*)') { Read-DualFields $Matches[1] } else { $null }
        } else {
            $gv = Get-DualViewStatus $Info $name
            if ($gv) { $gv.savedGamesRedirect } else { $null }
        }
        $row = [ordered]@{ shotGuard = $guard; savedGamesRedirect = $redirect; refused = 0; written = 0; writtenPaths = @(); scriptErrors = 0; logs = @() }
        # The engine log and the loader's copy of it (the larger count each: the engine may buffer).
        $ship = "$($Info.Root)\$name\Ship"
        $logs = @("$ship\Hades II.log") + @(Get-ChildItem -LiteralPath "$ship\ReturnOfModding" -Filter 'LogOutput.log*' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        foreach ($log in $logs) {
            if (!(Test-Path -LiteralPath $log)) { continue }
            $text = ''
            try {
                $stream = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite, Delete')
                try { $text = (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
            } catch { $row.logError = $_.Exception.Message; continue }
            $row.logs += Split-Path $log -Leaf
            $refused = [regex]::Matches($text, 'screenshot was requested, but no screenshot was captured').Count
            $written = @([regex]::Matches($text, '(?:Screenshot marked ready|Saved Screenshot to):? (\S[^\r\n]*)') | ForEach-Object { $_.Groups[1].Value.Trim() })
            $errors = [regex]::Matches($text, 'Script error:').Count
            if ($refused -gt $row.refused) { $row.refused = $refused }
            if ($written.Count -gt $row.written) { $row.written = $written.Count; $row.writtenPaths = $written }
            if ($errors -gt $row.scriptErrors) { $row.scriptErrors = $errors }
        }
        if (!$row.logs.Count) { $row.logError = 'no engine log' }
        $rows[$name] = $row
    }
    return $rows
}

# Network readback of one seat (audit B #3/#4, `trio net`): the server's
# `net seat=<n>` and `netClosed` lines, roomSync, the room, and the guest's
# net-test-state.txt (tools/dual/guest-probe.lua).
function Read-TrioNet($Info, [int]$Seat) {
    $text = Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt"
    $server = $null; $closed = $null; $sync = $null
    foreach ($line in ($text -split "\r?\n")) {
        if ($line -cmatch "\Anet seat=$Seat ") { $server = Read-DualFields $line }
        elseif ($line -cmatch '\AnetClosed ') { $closed = $line.Substring(10) }
        elseif ($line -cmatch '\AroomSync ') { $sync = Read-DualFields $line }
    }
    $fp = Read-DualFields ((Read-DualText "$(Get-TrioProfile $Info 'server')\dual-fingerprint.txt") -replace '\Afp ', '')
    $guest = Read-DualFields (Read-DualText "$(Get-TrioProfile $Info "guest$Seat")\net-test-state.txt")
    # The server-side stall of `trio net pause` (tools/dual/authority-probe.lua).
    $stall = Read-DualFields (Read-DualText "$(Get-TrioProfile $Info 'server')\net-stall-state.txt")
    return [ordered]@{ seat = $Seat; at = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0; room = $fp.room
        roomSync = $sync; server = $server; netClosed = $closed; guest = $guest; stall = $stall }
}

# A readback number; a field the live objects lack (made before a reload) counts 0.
function ConvertTo-TrioCount($Value) { if ("$Value" -cmatch '\A\d+\z') { return [long]"$Value" } else { return 0 } }

function Send-TrioNet($Info, [int]$Seat, [string]$Command) {
    $profile = Get-TrioProfile $Info "guest$Seat"
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    [IO.File]::WriteAllText("$profile\net-test.txt", "$id $Command`n")
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ([DateTime]::UtcNow -lt $deadline) {
        $reply = Read-DualText "$profile\net-test-reply.txt"
        if ($reply -and $reply.StartsWith("$id ")) {
            if ($reply -cmatch "\A$id err ") { throw "trio net: $reply" }
            return $reply
        }
        Start-Sleep -Milliseconds 50
    }
    throw "trio net: no reply from guest$Seat within 5 s (is the test probe staged?)."
}

function Get-TrioFingerprint($Info) {
    $result = [ordered]@{ server = Read-DualFields ((Read-DualText "$(Get-TrioProfile $Info 'server')\dual-fingerprint.txt") -replace '\Afp ', '') }
    foreach ($guest in $script:TrioGuests) { $result[$guest] = Get-TrioGuestFacts $Info $guest }
    return $result
}

# ---------------------------------------------------------------- config ----
# Configurable durations of the server (D039/D036): <store>\config.json holds
# the test overrides on top of the package defaults (exitVoteSeconds = 1);
# trio config set writes it and reloads (src/main.lua rereads these keys).
$script:TrioConfigKeys = @('exitVoteSeconds', 'roomSyncTimeout', 'roomSyncIdleSeconds', 'cutsceneTimeout', 'presenceSuspectSeconds', 'presenceOfflineSeconds')

function Get-TrioConfig {
    $path = Join-Path (Get-TrioStore) 'config.json'
    $settings = [ordered]@{}
    $text = Read-DualText $path
    if ($text) { ($text | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $settings[$_.Name] = [double]$_.Value } }
    return $settings
}

function Get-TrioConfigView($Info) {
    $fp = Read-DualFields ((Read-DualText "$(Get-TrioProfile $Info 'server')\dual-fingerprint.txt") -replace '\Afp ', '')
    $staged = Read-DualText "$(Get-DualPluginPath $Info 'server')\config.lua"
    $overrides = Get-TrioConfig
    $rows = [ordered]@{}
    foreach ($key in $script:TrioConfigKeys) {
        $file = if ($staged -cmatch "(?m)^config\.$key = (\S+)") { $Matches[1] } else { 'default (src/config.lua)' }
        $rows[$key] = [ordered]@{ effective = $fp[$key]; packageFile = $file; override = $overrides[$key] }
    }
    return $rows
}

# ----------------------------------------------------------------- health ----
# trio run and trio reload --owner check the resident three right after taking
# the lock, and trio run leaves them clean at its end, also after a failing or
# throwing command (lead, after doorfid live run 1: a direct load stopped the
# server's game thread in a stock script error, the run ended with "instances
# not all running (no reset)" and the next holder's reset safe timed out).
# Healthy: every instance runs and updates (heartbeat at most 20 s old, as
# Test-TrioRunning) and both guests hold their seats. An unhealthy trio is
# stopped and started again (Start-Trio joins the guests to their seats); a
# reset that fails (timeout, stopped game) recovers the same way and is tried
# once more. Every recovery is in the readback: recovered = [ "<when>: <reason>" ].
# Offline tests (H2T_TRIO_FAKE_GAME=1, tests/trio_health.ps1) script the game
# with files in the store: fake-health.txt = the reason the trio is unhealthy
# (a recovery deletes it), fake-reset-fail.txt = how many resets still fail;
# every step is appended to fake-steps.txt.
function Test-TrioFake { return $env:H2T_TRIO_FAKE_GAME -ceq '1' }
function Add-TrioFakeStep([string]$Step) { [IO.File]::AppendAllText((Join-Path (Get-TrioStore) 'fake-steps.txt'), "$Step`r`n") }
function Add-TrioRecovered($Result, [string]$Reason) {
    $Result.recovered = @(@($Result.recovered | Where-Object { $_ }) + $Reason)
}

# $null when healthy, else why not.
function Get-TrioUnhealthy($Info) {
    if (Test-TrioFake) {
        $path = Join-Path (Get-TrioStore) 'fake-health.txt'
        $reason = if (Test-Path -LiteralPath $path) { ([IO.File]::ReadAllText($path)).Trim() } else { '' }
        # A stopped pool set (tests/trio_pool.ps1): the recovery starts it.
        if (!$reason -and (Test-Path -LiteralPath (Join-Path (Get-TrioStore) 'fake-stopped.txt'))) { $reason = 'server not running (stopped set)' }
        Add-TrioFakeStep "health $(if ($reason) { $reason } else { 'ok' })"
        if ($reason) { return $reason }
        return $null
    }
    foreach ($name in $script:TrioNames) {
        if (!(Get-DualProcess $Info $name)) { return "$name not running" }
        $age = (Get-DualInstanceStatus $Info $name).heartbeatAgeSeconds
        if ($null -ne $age -and $age -gt 20) { return "$name heartbeat $age s old (game thread stopped)" }
    }
    # The render settings changed (trio config render): the next take restarts on them.
    $drift = Get-TrioRenderDrift $Info
    if ($drift.Count) { return "render settings changed ($(@($drift.Keys | ForEach-Object { "$_ $($drift[$_])" }) -join '; '))" }
    foreach ($guest in $script:TrioGuests) {
        if (!(Test-TrioSeatUp $Info $guest)) { return "$guest not at seat $($script:TrioSeat[$guest]) (roster=$((Get-TrioRoster $Info).facts.roster))" }
    }
    return $null
}

# Stop and start the three; returns the fresh info.
function Repair-Trio($Info, [string]$Reason) {
    if (Test-TrioFake) {
        Add-TrioFakeStep "recover $Reason"
        Remove-Item -LiteralPath (Join-Path (Get-TrioStore) 'fake-health.txt'), (Join-Path (Get-TrioStore) 'fake-stopped.txt') -ErrorAction SilentlyContinue
        return $null
    }
    Write-TrioEvent $Info "recover reason=$($Reason -replace '\s+', '_')"
    $null = Stop-Trio $Info
    $info = Get-TrioInfo
    # Sync the current checkout's plugin files while stopped so freshly started instances
    # (including headless authority with H3 App::Update pump + heartbeat) boot on this repo's src/.
    $null = Invoke-TrioReload $info
    $null = Start-Trio $info
    return $info
}

function Invoke-TrioResetStep($Info, [string]$Target) {
    if (Test-TrioFake) {
        Add-TrioFakeStep "reset $Target"
        $path = Join-Path (Get-TrioStore) 'fake-reset-fail.txt'
        $left = if (Test-Path -LiteralPath $path) { [int]([IO.File]::ReadAllText($path).Trim()) } else { 0 }
        if ($left -gt 0) {
            [IO.File]::WriteAllText($path, "$($left - 1)")
            throw "trio reset $Target did not get ready: loading (fake)"
        }
        return [ordered]@{ ms = [ordered]@{ total = 0 } }
    }
    return Invoke-TrioReset $Info $Target
}

# A reset that recovers once: a failed reset restarts the trio and resets again
# (a second failure throws). Returns @(reset result, info).
function Invoke-TrioResetRecovering($Info, [string]$Target, $Result, [string]$When) {
    try { return @((Invoke-TrioResetStep $Info $Target), $Info) }
    catch {
        $reason = "$When`: reset $Target failed: $(($_.Exception.Message -replace '\s+', ' '))"
        if ($reason.Length -gt 300) { $reason = $reason.Substring(0, 300) }
        Add-TrioRecovered $Result $reason
        $Info = Repair-Trio $Info $reason
        return @((Invoke-TrioResetStep $Info $Target), $Info)
    }
}

# After taking the lock: an unhealthy trio is restarted before anything else.
# ------------------------------------------------------- recording life ----
# A recording belongs to the hold that started it (lead, multitrio: a run ended
# without record stop and left set 2 "recording", so the next holder's record
# start failed with "already recording"). trio record start writes the set's
# current lock token into the recording state; trio run stops a recording of
# its own token at its end (success, failure, error alike); every take stops a
# recording whose token is not the new holder's (record-stale, in recovered).
# Per set: media\record-state.json (set 1) or record-state-<n>.json.
function Get-TrioRecordState {
    $instance = Get-TrioPoolIndex (Get-TrioStore)
    if (!$instance) { $instance = 1 }
    return [ordered]@{ instance = $instance; path = Join-Path (Get-RecordStore) $(if ($instance -gt 1) { "record-state-$instance.json" } else { 'record-state.json' }) }
}

# $Mode stale: stop a recording whose lockToken is not $Token; own: stop one whose lockToken is $Token.
function Stop-TrioRecording($Result, [string]$When, [string]$Token, [string]$Mode) {
    # Offline tests touch a recording state only in their own media store.
    if ((Test-TrioFake) -and !$env:H2T_MEDIA_ROOT) { return }
    $rec = Get-TrioRecordState
    $state = Read-TrioLockFile $rec.path
    if (!$state -or !$state.recording) { return }
    $mine = $state.lockToken -and $state.lockToken -ceq $Token
    if (($Mode -ceq 'own' -and !$mine) -or ($Mode -ceq 'stale' -and $mine)) { return }
    $what = "label=$($state.label) since=$($state.startedAt) token=$(if ($state.lockToken) { $state.lockToken.Substring(0, [Math]::Min(8, $state.lockToken.Length)) } else { 'none' })"
    try {
        if (Test-TrioFake) {
            $state.recording = $false
            Write-TrioJsonFile $rec.path $state
            Add-TrioFakeStep "record stop $($state.label) ($Mode)"
            $stopped = [ordered]@{ file = 'fake' }
        } else { $stopped = Invoke-RecordPython @('stop', '--state', $rec.path, '--instance', "$($rec.instance)") }
        $outcome = "stopped file=$($stopped.file)"
    } catch { $outcome = "stop failed: $($_.Exception.Message)" }
    if ($Mode -ceq 'stale') { Add-TrioRecovered $Result "$When`: record-stale: $what $outcome" }
    else { $Result.recordStopped = "$what $outcome" }
}

function Invoke-TrioHealthCheck($Info, $Result, [string]$When) {
    $reason = Get-TrioUnhealthy $Info
    if (!$reason) { return $Info }
    Add-TrioRecovered $Result "$When`: $reason"
    return Repair-Trio $Info $reason
}

# ------------------------------------------------------ real Saved Games ----
# D040 guard (shotiso): no trio instance writes into the user's real Saved
# Games\Hades II (the game resolves it with the known folder Saved Games, not
# USERPROFILE; stock script errors used to leave screenshots there). Taking
# the lock (trio run, trio reload --owner) hashes every file and lists every
# folder there (tools/trace/isolation.py snapshot); the end of the run, or
# trio release, compares. Any added, removed or changed file or folder fails
# the run (exit 3 unless the command already failed) and the readback lists it
# (savedGames.added/changed/removed/dirsAdded, savedGames.screenshots); both
# snapshots stay in <store>\savedgames\violation-<utc>-*.json. A guard that
# cannot run fails the same way. H2T_SAVED_GAMES_DIR points it elsewhere
# (offline tests, tests/trio_savedgames.ps1).
function Get-TrioSavedGamesPath([string]$Store, [string]$Token, [string]$Which) {
    $dir = Join-Path $Store 'savedgames'
    $null = New-Item -ItemType Directory -Path $dir -Force
    return Join-Path $dir "$($Token -replace '[^\w-]', '_')-$Which.json"
}

function Invoke-TrioIsolationPy([string[]]$Arguments) {
    $python = (Get-Command python.exe -ErrorAction Stop).Source
    $script = (Resolve-Path "$PSScriptRoot/../trace/isolation.py").Path
    $ErrorActionPreference = 'Continue'
    $out = & $python -I $script @Arguments 2>&1 | ForEach-Object { "$_" }
    return [pscustomobject]@{ code = $LASTEXITCODE; text = ($out -join "`n") }
}

# At lock take: the baseline. Returns the readback row (files counted) or an error row.
function Save-TrioSavedGamesBaseline([string]$Store, [string]$Token) {
    try {
        $r = Invoke-TrioIsolationPy @('snapshot', (Get-TrioSavedGamesPath $Store $Token 'take'), "take $Token")
        if ($r.code -ne 0) { throw "isolation.py snapshot exit $($r.code): $($r.text)" }
        $row = $r.text | ConvertFrom-Json
        return [ordered]@{ baseline = $row.savedGames }
    } catch { return [ordered]@{ error = "baseline: $($_.Exception.Message)" } }
}

# At release: compare with the baseline of this lock token; the readback row.
function Test-TrioSavedGames([string]$Store, [string]$Token) {
    $take = Get-TrioSavedGamesPath $Store $Token 'take'
    if (!(Test-Path -LiteralPath $take)) { return [ordered]@{ equal = $false; error = 'no baseline snapshot for this lock' } }
    try {
        $end = Get-TrioSavedGamesPath $Store $Token 'end'
        $r = Invoke-TrioIsolationPy @('snapshot', $end, "release $Token")
        if ($r.code -ne 0) { throw "isolation.py snapshot exit $($r.code): $($r.text)" }
        $c = Invoke-TrioIsolationPy @('compare', $take, $end)
        if ($c.code -notin 0, 1) { throw "isolation.py compare exit $($c.code): $($c.text)" }
        $root = ($c.text | ConvertFrom-Json).roots.savedGames
        $row = [ordered]@{ path = $root.path; files = $root.files; equal = [bool]$root.equal }
        if ($root.equal) {
            Remove-Item -LiteralPath $take, $end -ErrorAction SilentlyContinue
        } else {
            foreach ($key in 'added', 'changed', 'removed', 'dirsAdded', 'dirsRemoved', 'screenshots') { $row[$key] = @($root.$key) }
            $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')
            $kept = @()
            foreach ($p in $take, $end) {
                $to = Join-Path (Split-Path $p) "violation-$stamp-$(Split-Path $p -Leaf)"
                Move-Item -LiteralPath $p -Destination $to
                $kept += $to
            }
            $row.snapshots = $kept
        }
        return $row
    } catch { return [ordered]@{ equal = $false; error = "compare: $($_.Exception.Message)" } }
}

# The release readback: savedGames, and savedGamesError when the guard failed.
function Add-TrioSavedGamesCheck($Result, [string]$Store, [string]$Token) {
    $row = Test-TrioSavedGames $Store $Token
    $Result.savedGames = $row
    if ($row.equal) { return $true }
    $what = if ($row.error) { $row.error } else {
        $names = @(@($row.added | ForEach-Object { $_.file }) + @($row.changed | ForEach-Object { $_.file }) + @($row.removed) +
            @($row.dirsAdded | ForEach-Object { "$_\" }) + @($row.dirsRemoved | ForEach-Object { "-$_\" }))
        "changed in $($row.path): $($names -join ', ')"
    }
    $Result.savedGamesError = "D040: real Saved Games $what"
    return $false
}

# ------------------------------------------------------------------- pool ----
# Several resident trios (pool.ps1, D082). A take without --trio and without
# H2T_TRIO_ROOT is placed by Enter-TrioPoolLock: the first idle set that runs
# (the main set counts as running: the health check after the take restarts
# it), else a stopped extra set or a new one when the resource guard allows,
# else it waits (--wait) for whichever set frees first.

# The Setup.exe new sets are prepared from: pool.json (trio pool add --setup), else H2T_DUAL_SETUP.
function Get-TrioPoolSetup {
    $cfg = Read-TrioLockFile (Join-Path (Get-TrioPoolBase) 'pool.json')
    if ($cfg -and $cfg.setup) { return $cfg.setup }
    return $env:H2T_DUAL_SETUP
}

# Prepares set N (its lock is held by the caller): the package with the set's ports.
function Initialize-TrioPoolSet([int]$Index) {
    $store = [IO.Directory]::CreateDirectory((Get-TrioPoolStore $Index)).FullName
    if (Test-Path -LiteralPath "$store\package\trio.json") { return $null }
    if (Test-TrioFake) {
        $null = [IO.Directory]::CreateDirectory("$store\package")
        [IO.File]::WriteAllText("$store\package\trio.json", '{"Root":"fake"}')
        [IO.File]::AppendAllText("$store\fake-steps.txt", "prepare $Index`r`n")
        return 'fake'
    }
    $setup = Get-TrioPoolSetup
    if (!$setup) { throw "trio $Index is not prepared and no Setup.exe is known: trio pool add --setup <Hades2Together-Setup.exe>." }
    $arguments = @{ Out = "$store\package"; SetupExe = $setup; Topology = 'trio'; PlayerPort = Get-TrioPoolPort $Index }
    if ($env:H2T_STAGE_GAME_ROOT) { $arguments.GameRoot = $env:H2T_STAGE_GAME_ROOT }
    $null = & "$PSScriptRoot/../dual/prepare.ps1" @arguments
    Write-TrioPoolEvent "prepared set=$Index port=$($arguments.PlayerPort)"
    return 'prepared'
}

# The guard for one more set, measured at most every 30 s while waiting.
function Get-TrioPoolGuardNow { return Test-TrioPoolGuard (Get-TrioResourceSample) 1 }

function Format-TrioGuardRefusal($Guard) { return "resource guard refuses one more trio set (limit $($Guard.limitPercent)% of capacity): $($Guard.reasons -join '; ')" }

# Takes a set's lock for $Owner. Returns @{ lock; store; trio; placed; guard }.
# $Want > 0: that set (--trio N); a stopped or new extra set must pass the guard.
function Enter-TrioPoolLock([string]$Owner, [int]$WaitSeconds, [int]$HolderPid, [string]$Repo, [int]$ExpectSeconds, [string]$Command, [int]$Want = 0) {
    $take = { param($Store, $Wait) Enter-TrioLock $Store $Owner $Wait $HolderPid $Repo -ExpectSeconds $ExpectSeconds -Command $Command }
    if (!$Want -and $env:H2T_TRIO_ROOT) {
        # Pinned (inside a trio run, or a test's own store): that store, as before the pool.
        $store = Get-TrioStore
        return [ordered]@{ lock = (& $take $store $WaitSeconds); store = $store; trio = Get-TrioPoolIndex $store; placed = 'pinned' }
    }
    if ($Want) {
        $store = Get-TrioPoolStore $Want
        $state = Get-TrioPoolRunState $Want
        $guard = $null
        if ($Want -gt 1 -and $state -cin 'unprepared', 'stopped') {
            $guard = Get-TrioPoolGuardNow
            if (!$guard.allowed) { Write-TrioPoolEvent "refused set=$Want owner=$Owner $($guard.reasons -join '; ')"; throw (Format-TrioGuardRefusal $guard) }
        }
        $lock = & $take $store $WaitSeconds
        try { $null = Initialize-TrioPoolSet $Want } catch { $null = Exit-TrioLock $store $lock.token; throw }
        return [ordered]@{ lock = $lock; store = $store; trio = $Want; placed = "--trio $Want ($state)"; guard = $guard }
    }
    $max = Get-TrioPoolMax
    $deadline = [DateTime]::UtcNow.AddSeconds($WaitSeconds)
    $guard = $null; $guardAt = [DateTime]::MinValue; $announced = $null
    while ($true) {
        # 1. An idle set that runs; the main set first.
        for ($i = 1; $i -le $max; $i++) {
            if (!(Test-TrioPoolIdle $i)) { continue }
            $state = Get-TrioPoolRunState $i
            if ($i -gt 1 -and $state -cnotin 'running', 'partial') { continue }
            try { $lock = & $take (Get-TrioPoolStore $i) 0 } catch { continue }
            return [ordered]@{ lock = $lock; store = Get-TrioPoolStore $i; trio = $i; placed = "idle set $i ($state)" }
        }
        # 2. Grow: an idle stopped extra set, else the next unprepared one (a Setup.exe is known).
        $grow = $null
        for ($i = 2; $i -le $max -and !$grow; $i++) { if ((Get-TrioPoolRunState $i) -ceq 'stopped' -and (Test-TrioPoolIdle $i)) { $grow = $i } }
        if (!$grow -and ((Get-TrioPoolSetup) -or (Test-TrioFake))) {
            for ($i = 2; $i -le $max -and !$grow; $i++) { if (!(Test-TrioPoolPrepared $i) -and (Test-TrioPoolIdle $i)) { $grow = $i } }
        }
        if ($grow) {
            if (([DateTime]::UtcNow - $guardAt).TotalSeconds -ge 30) {
                $guard = Get-TrioPoolGuardNow; $guardAt = [DateTime]::UtcNow
                if (!$guard.allowed) {
                    Write-TrioPoolEvent "refused set=$grow owner=$Owner $($guard.reasons -join '; ')"
                    [Console]::Error.WriteLine("trio pool: $(Format-TrioGuardRefusal $guard)")
                }
            }
            if ($guard.allowed) {
                $store = Get-TrioPoolStore $grow
                $lock = $null
                try { $lock = & $take $store 0 } catch { }
                if ($lock) {
                    $what = if (Test-TrioPoolPrepared $grow) { 'start' } else { 'prepare' }
                    try { $null = Initialize-TrioPoolSet $grow } catch { $null = Exit-TrioLock $store $lock.token; throw }
                    Write-TrioPoolEvent "grow set=$grow ($what) owner=$Owner"
                    return [ordered]@{ lock = $lock; store = $store; trio = $grow; placed = "new set $grow ($what; guard allowed)"; guard = $guard }
                }
            }
        }
        # 3. Wait for any set (or fail at once without --wait).
        $holders = @()
        for ($i = 1; $i -le $max; $i++) {
            $l = Read-TrioLockFile (Get-TrioLockPath (Get-TrioPoolStore $i))
            if ($l -and (Test-TrioHolderAlive $l)) { $holders += "$(if ($i -gt 1) { "trio $i " })$(Format-TrioLockHolder $l)" }
        }
        $text = "trio is held by $($holders -join '; ')"
        if ($guard -and !$guard.allowed) { $text += "; $(Format-TrioGuardRefusal $guard)" }
        if ([DateTime]::UtcNow -ge $deadline) { throw "$text." }
        $key = $holders -join '|'
        if ($announced -cne $key) {
            $announced = $key
            [Console]::Error.WriteLine("trio lock: waiting up to $(Format-TrioDuration ($deadline - [DateTime]::UtcNow).TotalSeconds) for any trio set: $text")
        }
        Start-Sleep -Milliseconds 500
    }
}

# Parses --trio <n> out of $Words; returns @(n or 0, remaining words).
function Split-TrioPoolOption([string[]]$Words) {
    $want = 0; $rest = @()
    for ($i = 0; $i -lt $Words.Count; $i++) {
        if ($Words[$i] -ceq '--trio' -and $i + 1 -lt $Words.Count) {
            if ($Words[$i + 1] -cnotmatch '\A[1-8]\z' -or [int]$Words[$i + 1] -gt (Get-TrioPoolMax)) { throw "--trio: 1..$(Get-TrioPoolMax)." }
            $want = [int]$Words[++$i]
        } elseif ($Words[$i] -ceq '--cmd' -and $i + 1 -lt $Words.Count) { $rest += $Words[$i], $Words[++$i] }
        else { $rest += $Words[$i] }
    }
    return @($want, $rest)
}

# trio pool status | guard | reap | add [--setup <exe>] | start <n> | stop <n>
function Invoke-TrioPoolAction([string[]]$Words) {
    $sub = if ($Words.Count -ge 2) { $Words[1] } else { 'status' }
    switch -CaseSensitive ($sub) {
        'status' { return Get-TrioPoolStatus }
        'guard' { return Get-TrioPoolGuardNow }
        'reap' { return Invoke-TrioPoolTick }
        'add' {
            # Records the Setup.exe and starts the next set when the guard allows (prepare if needed).
            if ($Words.Count -eq 4 -and $Words[2] -ceq '--setup') {
                $setup = (Resolve-Path -LiteralPath $Words[3]).Path
                $null = [IO.Directory]::CreateDirectory((Get-TrioPoolBase))
                Write-TrioJsonFile (Join-Path (Get-TrioPoolBase) 'pool.json') ([ordered]@{ setup = $setup })
            } elseif ($Words.Count -ne 2) { throw 'Use trio pool add [--setup <Hades2Together-Setup.exe>].' }
            $next = $null
            for ($i = 2; $i -le (Get-TrioPoolMax) -and !$next; $i++) { if ((Get-TrioPoolRunState $i) -cin 'unprepared', 'stopped' -and (Test-TrioPoolIdle $i)) { $next = $i } }
            if (!$next) { throw "trio pool add: all $(Get-TrioPoolMax) sets run (H2T_TRIO_POOL_MAX)." }
            return Start-TrioPoolSet $next
        }
        'start' {
            if ($Words.Count -ne 3 -or $Words[2] -cnotmatch '\A[2-8]\z') { throw 'Use trio pool start <n> (n >= 2; the main set: trio start).' }
            return Start-TrioPoolSet ([int]$Words[2])
        }
        'stop' {
            if ($Words.Count -ne 3 -or $Words[2] -cnotmatch '\A[2-8]\z') { throw 'Use trio pool stop <n> (n >= 2; the main set is resident).' }
            $n = [int]$Words[2]
            $store = Get-TrioPoolStore $n
            $lock = Enter-TrioLock $store 'pool-stop' 0 $PID $null -ExpectSeconds 120 -Command "trio pool stop $n" -HolderChat ''
            try { $stopped = Stop-TrioPoolSet $n; Write-TrioPoolEvent "stop set=$n stopped=$($stopped -join ',')"; return [ordered]@{ trio = $n; stopped = $stopped } }
            finally { $null = Exit-TrioLock $store $lock.token }
        }
    }
    throw 'Use trio pool status | guard | reap | add [--setup <exe>] | start <n> | stop <n>.'
}

# Starts extra set N under its lock after the guard (prepares it first when new).
function Start-TrioPoolSet([int]$Index) {
    if ($Index -lt 2) { throw 'The main set starts with trio start.' }
    $state = Get-TrioPoolRunState $Index
    $guard = $null
    if ($state -cin 'unprepared', 'stopped') {
        $guard = Get-TrioPoolGuardNow
        if (!$guard.allowed) { Write-TrioPoolEvent "refused set=$Index (pool start) $($guard.reasons -join '; ')"; return [ordered]@{ trio = $Index; started = $false; refused = Format-TrioGuardRefusal $guard; guard = $guard } }
    }
    $store = Get-TrioPoolStore $Index
    $lock = Enter-TrioLock $store 'pool-start' 0 $PID $null -ExpectSeconds 900 -Command "trio pool start $Index" -HolderChat ''
    $saved = $env:H2T_TRIO_ROOT
    try {
        $prepared = Initialize-TrioPoolSet $Index
        $env:H2T_TRIO_ROOT = $store
        if (Test-TrioFake) { Remove-Item -LiteralPath (Join-Path $store 'fake-stopped.txt') -ErrorAction SilentlyContinue; $start = 'fake' }
        else { $start = Start-Trio (Get-TrioInfo); $null = Invoke-TrioReset (Get-TrioInfo) 'safe' }
        Write-TrioPoolEvent "start set=$Index prepared=$prepared"
        return [ordered]@{ trio = $Index; started = $true; prepared = $prepared; start = $start; guard = $guard }
    } finally { $env:H2T_TRIO_ROOT = $saved; $null = Exit-TrioLock $store $lock.token }
}

# -------------------------------------------------------------------- run ----

function Invoke-TrioRun([string[]]$Words) {
    $owner = $null; $wait = 0; $command = $null; $target = 'safe'; $rest = @(); $expect = $null; $want = 0
    for ($i = 1; $i -lt $Words.Count; $i++) {
        if ($Words[$i] -ceq '--owner' -and $i + 1 -lt $Words.Count) { $owner = $Words[++$i] }
        elseif ($Words[$i] -ceq '--trio' -and $i + 1 -lt $Words.Count) { $want = [int]((Split-TrioPoolOption @('--trio', $Words[++$i]))[0]) }
        elseif ($Words[$i] -ceq '--expect' -and $i + 1 -lt $Words.Count) { $expect = $Words[++$i] }
        elseif ($Words[$i] -ceq '--wait' -and $i + 1 -lt $Words.Count) { $wait = [int]$Words[++$i] }
        elseif ($Words[$i] -ceq '--cmd' -and $i + 1 -lt $Words.Count) { $command = $Words[++$i] }
        elseif ($Words[$i] -ceq '--reset' -and $i + 1 -lt $Words.Count) { $target = $Words[++$i] }
        elseif ($Words[$i] -ceq '--') { $rest = @($Words | Select-Object -Skip ($i + 1)); break }
        else { $rest = @($Words | Select-Object -Skip $i); break }
    }
    if (!$command -and $rest.Count) { $command = $rest -join ' ' }
    if (!$owner -or !$command -or !$expect) { throw "Use trio run --owner <task> --expect <duration> [--trio <n>] [--wait <seconds>] [--reset safe|<checkpoint>] --cmd `"<command line>`"; $($script:TrioLockUsage)." }
    if ($wait -lt 0 -or $wait -gt 7200) { throw '--wait is 0-7200 seconds.' }
    $expectSeconds = ConvertFrom-TrioDuration $expect
    $repo = Get-TrioRepo
    # The pool places the run on an idle set (or --trio n); its command and every
    # trio command under it work on that set through H2T_TRIO_ROOT.
    $placed = Enter-TrioPoolLock $owner $wait $PID $repo $expectSeconds "trio run: $command" $want
    $lock = $placed.lock; $store = $placed.store
    $fake = Test-TrioFake  # offline tests: scripted game steps (tests/trio_lock.ps1, tests/trio_health.ps1)
    $result = [ordered]@{ owner = $owner; trio = $placed.trio; placed = $placed.placed; store = $store; branch = $lock.branch; commit = $lock.commit; startedAt = $lock.startedAt; expectSeconds = $expectSeconds; deadline = $lock.deadline }
    $savedLock = $env:H2T_TRIO_LOCK; $savedOwner = $env:H2T_TRIO_OWNER; $savedRoot = $env:H2T_TRIO_ROOT
    # D040: the real Saved Games before anything runs (compared at the end).
    $result.savedGamesTake = Save-TrioSavedGamesBaseline $store $lock.token
    try {
        $env:H2T_TRIO_LOCK = $lock.token; $env:H2T_TRIO_OWNER = $owner; $env:H2T_TRIO_ROOT = $store
        $info = $null
        if ($fake) { Add-TrioFakeStep "take $owner" } else { $info = Get-TrioInfo }
        $info = Invoke-TrioHealthCheck $info $result 'start'
        Stop-TrioRecording $result 'start' $lock.token 'stale'
        if (!$fake) {
            $result.reload = Invoke-TrioReload $info
            if ($result.reload.state -cnotin 'reloaded', 'restarted') { throw "trio reload $($result.reload.state): $($result.reload.log | ConvertTo-Json -Compress)" }
            $info = Get-TrioInfo
        }
        $r, $info = Invoke-TrioResetRecovering $info $target $result 'start'
        $result.reset = [ordered]@{ target = $target; ms = $r.ms }
        $begin = [DateTime]::UtcNow
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $command | Out-Host
        $result.exitCode = $LASTEXITCODE
        $result.commandSeconds = [Math]::Round(([DateTime]::UtcNow - $begin).TotalSeconds, 1)
    } finally {
        # A recording this run started and did not stop ends with the run.
        try { Stop-TrioRecording $result 'end' $lock.token 'own' } catch { $result.recordStopError = $_.Exception.Message }
        # Always leave a clean trio: healthy (else restarted) and in the safe room.
        try {
            $info = if ($fake) { $null } else { Get-TrioInfo }
            $info = Invoke-TrioHealthCheck $info $result 'end'
            $null = Invoke-TrioResetRecovering $info 'safe' $result 'end'
            $result.released = 'reset safe'
            if ($fake) { Add-TrioFakeStep "release $owner" }
        } catch { $result.releaseError = $_.Exception.Message; if ($fake) { Add-TrioFakeStep "release $owner (error)" } }
        $env:H2T_TRIO_LOCK = $savedLock; $env:H2T_TRIO_OWNER = $savedOwner; $env:H2T_TRIO_ROOT = $savedRoot
        # D040: after the instances are clean, compare the real Saved Games (a change fails the run).
        if (!(Add-TrioSavedGamesCheck $result $store $lock.token) -and !$result.exitCode) { $result.exitCode = 3 }
        $null = Exit-TrioLock $store $lock.token
    }
    return $result
}

# ----------------------------------------------------------------- action ----

function ConvertTo-TrioNumber([string]$Text, [double]$Min, [double]$Max, [string]$What) {
    $value = 0.0
    if (![double]::TryParse($Text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value) -or $value -lt $Min -or $value -gt $Max) {
        throw "$What must be a number in [$Min, $Max]."
    }
    return $value
}

function Invoke-TrioAction([string[]]$Words) {
    $op = if ($Words.Count) { $Words[0] } else { 'help' }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    switch -CaseSensitive ($op) {
        'run' { return Invoke-TrioRun $Words }
        'pool' { return Invoke-TrioPoolAction $Words }
        'lang' { return Invoke-TrioLang (Get-TrioInfo) $Words }
        'wait' { return Invoke-TrioWait $Words }
        'env' {
            # trio env kill-all: the server's stock kill of the room's enemies (CLI pre-state, D035).
            if ($Words.Count -eq 2 -and $Words[1] -ceq 'clear') {
                # Pre-state "cleared" (D035): the stock kill of every wave until the encounter completes.
                $info = Get-TrioInfo
                $begin = [DateTime]::UtcNow
                $deadline = $begin.AddSeconds(60)
                $kills = 0
                # Fields rooms (fingerprint cages=<total>/<started>/<done>): the room's rewards wait in
                # cages, each opened by its stock use (env cage) and cleared by killing its encounter's
                # waves; the passive main encounter does not hold the exits (ExitsDontRequireCompleted).
                $opened = 0
                # O ship rooms (fingerprint wheel=<id>): a later stage waits for the ship's wheel; its
                # retail use (env wheel, as the representative seat) starts the stage, then its waves are killed.
                $wheels = 0
                while ([DateTime]::UtcNow -lt $deadline) {
                    $fp = Read-DualFields ((Read-DualText "$(Get-TrioProfile $info 'server')\dual-fingerprint.txt") -replace '\Afp ', '')
                    $cages = if ($fp.cages -and $fp.cages -cmatch '\A(\d+)/(\d+)/(\d+)\z') { @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) } else { $null }
                    if ($cages -and $cages[0] -gt 0) {
                        if ($cages[2] -ge $cages[0]) { return [ordered]@{ cleared = $true; killAll = $kills; cagesOpened = $opened; cages = $fp.cages; ms = [int]([DateTime]::UtcNow - $begin).TotalMilliseconds; room = $fp.room } }
                    } elseif ((!$fp.requiredKill -or $fp.requiredKill -ceq '0') -and
                        (!$fp.requiredUnits -or $fp.requiredUnits -cin '0', 'none') -and (!$fp.wheel -or $fp.wheel -ceq 'none') -and
                        ([int]$fp.rewards -gt 0 -or ($fp.encounterDone -ceq 'true' -and $fp.exitsUnlocked -ceq 'true'))) {
                        # No required kill or room-required unit left (Ephyra's soul pylon, a room spawn), no
                        # stage waiting for the ship's wheel, and the room's reward is up (or, without one, the
                        # encounter is done and the exits unlocked). An O ship room's first stage completes with
                        # neither; its wheel stage is marked complete only once its reward is taken (live run 7).
                        return [ordered]@{ cleared = $true; killAll = $kills; wheels = $wheels; ms = [int]([DateTime]::UtcNow - $begin).TotalMilliseconds; room = $fp.room }
                    }
                    $line = "env kill-all"
                    if ($fp.wheel -and $fp.wheel -cne 'none') { $line = "env wheel"; $wheels++ }
                    elseif ($cages -and $cages[1] -le $cages[2]) { $line = "env cage"; $opened++ } else { $kills++ }
                    $path = "$(Get-TrioProfile $info 'server')\commands.txt"
                    $stream = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
                    try { $bytes = [Text.Encoding]::ASCII.GetBytes("$line`n"); $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
                    # Next wave or completion: poll the fingerprint (written every 0.5 s) for up to 2 s.
                    $until = [DateTime]::UtcNow.AddSeconds(2)
                    $enemies = $fp.enemies
                    do {
                        Start-Sleep -Milliseconds 100
                        $now = Read-DualFields ((Read-DualText "$(Get-TrioProfile $info 'server')\dual-fingerprint.txt") -replace '\Afp ', '')
                    } while ([DateTime]::UtcNow -lt $until -and $now.encounterDone -cne 'true' -and $now.enemies -eq $enemies -and $now.cages -ceq $fp.cages -and $now.wheel -ceq $fp.wheel)
                }
                throw "trio env clear: encounter not completed after 60 s and $kills kill-all, $opened cages opened, $wheels wheel uses (room=$($fp.room) enemies=$($fp.enemies) cages=$($fp.cages))."
            }
            if ($Words.Count -eq 2 -and $Words[1] -ceq 'keep-one') {
                # Pre-state "one enemy" (D047 P5 aggro): the stock kill of every enemy but the one with the most health.
                $info = Get-TrioInfo
                $reply = Invoke-TrioControl $info 'env keep-one' 30000
                if (!$reply.ok) { throw "trio env keep-one: $($reply.header)" }
                $deadline = [DateTime]::UtcNow.AddSeconds(10)
                do {
                    Start-Sleep -Milliseconds 100
                    $status = Read-DualText "$(Get-TrioProfile $info 'server')\status.txt"
                    $receipt = ($status -split "\r?\n" | Where-Object { $_ -cmatch '\A(OK|ERR) env kill-all request=' } | Select-Object -Last 1)
                } while ([DateTime]::UtcNow -lt $deadline -and ($receipt -cnotmatch 'state=(completed|failed|empty)'))
                # empty: the kept enemy was the only one (nothing else to kill).
                if ($receipt -cnotmatch 'state=(completed|empty)' -or $receipt -cnotmatch 'kept=(\d+):(\w+)') { throw "trio env keep-one: $receipt" }
                return [ordered]@{ kept = [long]$Matches[1]; name = $Matches[2]; receipt = $receipt }
            }
            if ($Words.Count -ne 2 -or $Words[1] -cne 'kill-all') { throw 'Use trio env kill-all | trio env clear | trio env keep-one.' }
            # The console takes no request token on this line: queue it; trio wait cleared reads the result.
            $path = "$(Get-TrioProfile (Get-TrioInfo) 'server')\commands.txt"
            $stream = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            try { $bytes = [Text.Encoding]::ASCII.GetBytes("env kill-all`n"); $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
            return [ordered]@{ queued = 'env kill-all'; next = 'trio wait cleared' }
        }
        'door' {
            # trio door <map>: D039 test preparation, the room behind every offered exit door of the
            # current room (as enter prepares it); a vote's go or timeout then moves through a real door.
            if ($Words.Count -ne 2 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use trio door <map>.' }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-door-status.txt"
            Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
            Write-DualControl $info @("door $($Words[1])") 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline -and !(Test-Path -LiteralPath $path)) { Start-Sleep -Milliseconds 50 }
            $line = Read-DualText $path
            if ($line -cnotmatch 'doors=\d') { throw "trio door: $line" }
            return [ordered]@{ door = $line }
        }
        'reward' {
            # trio reward list|take|choose <seat> [rewardId|option]: the server's reward commands (docs/room-rewards.md).
            if ($Words.Count -notin 3, 4 -or $Words[1] -cnotin 'list', 'take', 'choose' -or $Words[2] -cnotin '1', '2' -or
                ($Words[1] -cne 'list' -and ($Words.Count -ne 4 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_]{1,128}\z'))) { throw 'Use trio reward list <1|2> | take <1|2> <rewardId> | choose <1|2> <option>.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio reward: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'moves' {
            # trio moves <1|2|all> [count]: latency probe, the same script on each seat's own-seat path:
            # count moves from rest (0.4 s, alternating right/left) with 1.2 s rests, so client/own_seat.lua
            # measures input -> local picture / ack / authority movement for every move.
            if ($Words.Count -notin 2, 3 -or $Words[1] -cnotin '1', '2', 'all' -or ($Words.Count -eq 3 -and $Words[2] -cnotmatch '\A([1-9]|[1-3][0-9]|40)\z')) { throw 'Use trio moves <1|2|all> [count 1-40].' }
            $count = if ($Words.Count -eq 3) { [int]$Words[2] } else { 10 }
            $segments = @()
            for ($i = 0; $i -lt $count; $i++) { $segments += "$(if ($i % 2) { -1 } else { 1 }) 0 0 0.4"; $segments += '0 0 0 1.2' }
            $info = Get-TrioInfo
            $guests = if ($Words[1] -ceq 'all') { $script:TrioGuests } else { @("guest$($Words[1])") }
            $ids = [ordered]@{}
            foreach ($guest in $guests) { $ids[$guest] = Write-DualOwnInput $info $segments $guest }
            # Return once each guest runs the new script (so a following wait idle sees it end, D053).
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            foreach ($guest in $guests) {
                while ([DateTime]::UtcNow -lt $deadline -and (Get-DualViewStatus $info $guest).ownInput.run -cne "$($ids[$guest])") { Start-Sleep -Milliseconds 50 }
                if ((Get-DualViewStatus $info $guest).ownInput.run -cne "$($ids[$guest])") { throw "$guest did not pick up the move script within 5 s." }
            }
            return [ordered]@{ moves = $count; seconds = [Math]::Round($count * 1.6, 1); ownScripts = $ids; next = "trio wait idle <seat>" }
        }
        'exit' {
            # trio exit <1|2> start|confirm|cancel [door]: that seat's guest Client:exitVote (guest-probe.lua), both seats alike.
            if ($Words.Count -notin 3, 4 -or $Words[1] -cnotin '1', '2' -or $Words[2] -cnotin 'start', 'confirm', 'cancel' -or
                ($Words.Count -eq 4 -and $Words[3] -cnotmatch '\A\d{1,12}\z')) { throw 'Use trio exit <1|2> start|confirm|cancel [door].' }
            $profile = Get-TrioProfile (Get-TrioInfo) "guest$($Words[1])"
            $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $line = "$id $($Words[2])" + $(if ($Words.Count -eq 4) { " $($Words[3])" } else { '' })
            [IO.File]::WriteAllText("$profile\exit-vote.txt", "$line`n")
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline) {
                $reply = Read-DualText "$profile\exit-vote-reply.txt"
                if ($reply -and $reply.StartsWith("$id ")) {
                    if ($reply -cmatch "\A$id err ") { throw "trio exit: $reply" }
                    return [ordered]@{ seat = [int]$Words[1]; reply = $reply }
                }
                Start-Sleep -Milliseconds 50
            }
            throw "trio exit: no reply from guest$($Words[1]) within 5 s."
        }
        'runclear' {
            # trio runclear status | open [underworld|surface|dream] | close <1|2>
            $usage = 'Use trio runclear status | open [underworld|surface|dream] | close <1|2>.'
            if ($Words.Count -lt 2) { throw $usage }
            if ($Words[1] -ceq 'status' -and $Words.Count -eq 2) {
                $reply = Invoke-TrioControl (Get-TrioInfo) 'runclear status' 30000
                if (!$reply.ok) { throw "trio runclear: $($reply.header)" }
                return $reply
            }
            if ($Words[1] -ceq 'open' -and $Words.Count -in 2, 3) {
                $cmd = if ($Words.Count -eq 3) { "runclear open $($Words[2])" } else { 'runclear open' }
                $reply = Invoke-TrioControl (Get-TrioInfo) $cmd 30000
                if (!$reply.ok) { throw "trio runclear: $($reply.header)" }
                return $reply
            }
            if ($Words[1] -ceq 'close' -and $Words.Count -eq 3 -and $Words[2] -cin '1', '2') {
                $profile = Get-TrioProfile (Get-TrioInfo) "guest$($Words[2])"
                $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                [IO.File]::WriteAllText("$profile\guestui-cmd.txt", "$id runclear close`n")
                $deadline = [DateTime]::UtcNow.AddSeconds(5)
                while ([DateTime]::UtcNow -lt $deadline) {
                    $reply = Read-DualText "$profile\guestui-reply.txt"
                    if ($reply -and $reply.StartsWith("$id ")) {
                        if ($reply -cmatch "\A$id err ") { throw "trio runclear close: $reply" }
                        return [ordered]@{ seat = [int]$Words[2]; reply = $reply }
                    }
                    Start-Sleep -Milliseconds 50
                }
                throw "trio runclear close: no reply from guest$($Words[2]) within 5 s."
            }
            throw $usage
        }
        'cutscene' {
            # trio cutscene status | start [kind] [timeout] | skip <1|2> [id] | done <1|2> [id]
            $usage = 'Use trio cutscene status | start [kind] [timeout] | skip <1|2> [id] | done <1|2> [id].'
            if ($Words.Count -lt 2) { throw $usage }
            if ($Words[1] -ceq 'status' -and $Words.Count -eq 2) {
                $reply = Invoke-TrioControl (Get-TrioInfo) 'cutscene status' 30000
                if (!$reply.ok) { throw "trio cutscene: $($reply.header)" }
                return $reply
            }
            if ($Words[1] -ceq 'start' -and $Words.Count -in 2, 3, 4) {
                $cmd = ($Words[0..($Words.Count - 1)] -join ' ')
                $reply = Invoke-TrioControl (Get-TrioInfo) $cmd 30000
                if (!$reply.ok) { throw "trio cutscene: $($reply.header)" }
                return $reply
            }
            if ($Words[1] -cin 'skip', 'done' -and $Words.Count -in 3, 4 -and $Words[2] -cin '1', '2') {
                $profile = Get-TrioProfile (Get-TrioInfo) "guest$($Words[2])"
                $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                $tail = if ($Words.Count -eq 4) { " $($Words[3])" } else { '' }
                [IO.File]::WriteAllText("$profile\guestui-cmd.txt", "$id cutscene $($Words[1])$tail`n")
                $deadline = [DateTime]::UtcNow.AddSeconds(5)
                while ([DateTime]::UtcNow -lt $deadline) {
                    $reply = Read-DualText "$profile\guestui-reply.txt"
                    if ($reply -and $reply.StartsWith("$id ")) {
                        if ($reply -cmatch "\A$id err ") { throw "trio cutscene $($Words[1]): $reply" }
                        return [ordered]@{ seat = [int]$Words[2]; reply = $reply }
                    }
                    Start-Sleep -Milliseconds 50
                }
                throw "trio cutscene $($Words[1]): no reply from guest$($Words[2]) within 5 s."
            }
            throw $usage
        }
        'guestui' {
            # trio guestui <1|2> boon <choice> [op] | runclear close | click exit|talk|boon|runclear ...
            $usage = 'Use trio guestui <1|2> boon <choice> [op] | runclear close | click <target> [...].'
            if ($Words.Count -lt 3 -or $Words[1] -cnotin '1', '2') { throw $usage }
            $profile = Get-TrioProfile (Get-TrioInfo) "guest$($Words[1])"
            $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $rest = ($Words[2..($Words.Count - 1)] -join ' ')
            [IO.File]::WriteAllText("$profile\guestui-cmd.txt", "$id $rest`n")
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline) {
                $reply = Read-DualText "$profile\guestui-reply.txt"
                if ($reply -and $reply.StartsWith("$id ")) {
                    if ($reply -cmatch "\A$id err ") { throw "trio guestui: $reply" }
                    return [ordered]@{ seat = [int]$Words[1]; reply = $reply }
                }
                Start-Sleep -Milliseconds 50
            }
            throw "trio guestui: no reply from guest$($Words[1]) within 5 s."
        }
        'hub' {
            # Crossroads local mode test commands on a guest (test package, guest-probe.lua hub-test.txt):
            #   trio hub corrupt <1|2> <GameState path> <value>  the guest changes its local GameState in memory
            #                                                   (the sync check must find and repair it, D069-3)
            #   trio hub get <1|2> <GameState path>             reads the guest's local GameState value
            #   trio hub goto <1|2> escape                      the guest's local hero to the departure door
            #   trio hub use <1|2> <objectId>                   the guest's local use of that map object (a claim, H5)
            #   trio hub plant <1|2> <plotId> <seed>            the seed chosen on the planting screen (a plant claim, H5)
            #   trio hub mainline <1|2> <TextLines> on|off|clear the guest treats the lines as main story (H7 test mark)
            #   trio hub near <1|2> <UnitName>                  the guest's local hero next to that unit
            #   trio hub buy <1|2> <WorldUpgrade>               the guest's local cauldron purchase (a world purchase start, H7)
            #   trio hub quest <1|2> open|close|view <Quest>|cashout <Quest>  the guest's own Fated List through
            #                                                   retail's screen functions (view/cash out: quest claims, M0 G11)
            #   trio hub gift <1|2> <Npc> <Resource> <TextLines> the guest's local gift (a main story tier: a team gift, H7)
            #   trio hub shrine <1|2> up|down <Vow> | reset | close  the open vow altar screen's buttons (the lease's actions, H5)
            #   trio hub tick <1|2> <Garden|Cook|Mailbox>TimeTick <n>  a local hub event's time passage (the world clock)
            #   trio hub talk <1|2> <NpcName> <TextLines>       that NPC's lines played by the guest's local retail (H7)
            #   trio hub next <1|2>                             advance a local retail dialogue line on that guest (D037)
            #   trio hub depart <1|2>                           ... and its local use of the door (a departure request, H6)
            #   trio hub teleport <1|2> <x> <y>                 the guest's local hero (its position is local, D068)
            #   trio hub walk <1|2> <dx> <dy>                   smoothly walk the guest's local hero by (dx, dy) (D100)
            #   trio hub switch <1|2> <map>                     the guest's local retail hub door to <map>
            $usage = 'Use trio hub corrupt <1|2> <GameState path> <number|true|false|nil> | hub get <1|2> <GameState path> | hub goto <1|2> escape | hub depart <1|2> | hub use <1|2> <objectId> | hub plant <1|2> <plotId> <seed> | hub mainline <1|2> <TextLines> on|off|clear | hub near <1|2> <UnitName> | hub buy <1|2> <WorldUpgrade> | hub quest <1|2> open|close|view <Quest>|cashout <Quest> | hub gift <1|2> <Npc> <Resource> <TextLines> | hub shrine <1|2> up|down <Vow> | reset | close | hub tick <1|2> <Garden|Cook|Mailbox>TimeTick <n> | hub talk <1|2> <NpcName> <TextLines> | hub next <1|2> | hub teleport <1|2> <x> <y> | hub switch <1|2> <map>.'
            if ($Words.Count -lt 3 -or $Words[2] -cnotin '1', '2') { throw $usage }
            switch -CaseSensitive ($Words[1]) {
                'corrupt' { if ($Words.Count -ne 5 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_.]{1,120}\z' -or $Words[4] -cnotmatch '\A(-?[0-9.]+|true|false|nil)\z') { throw $usage } }
                'goto' { if ($Words.Count -ne 4 -or $Words[3] -cne 'escape') { throw $usage } }
                'depart' { if ($Words.Count -ne 3) { throw $usage } }
                'gift' { if ($Words.Count -ne 6 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z' -or $Words[4] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z' -or $Words[5] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw $usage } }
                'tick' { if ($Words.Count -ne 5 -or $Words[3] -cnotin 'GardenTimeTick', 'CookTimeTick', 'MailboxTimeTick' -or $Words[4] -cnotmatch '\A[0-9]{1,2}\z') { throw $usage } }
                'shrine' { if (-not (($Words.Count -eq 5 -and $Words[3] -cin 'up', 'down' -and $Words[4] -cmatch '\A[A-Za-z0-9_]{1,64}\z') -or ($Words.Count -eq 4 -and $Words[3] -cin 'reset', 'close'))) { throw $usage } }
                'buy' { if ($Words.Count -ne 4 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw $usage } }
                'quest' { if (!(($Words.Count -eq 4 -and $Words[3] -cin 'open', 'close') -or ($Words.Count -eq 5 -and $Words[3] -cin 'view', 'cashout' -and $Words[4] -cmatch '\A[A-Za-z0-9_]{1,64}\z'))) { throw $usage } }
                'near' { if ($Words.Count -ne 4 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw $usage } }
                'talk' { if ($Words.Count -ne 5 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z' -or $Words[4] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw $usage } }
                'next' { if ($Words.Count -ne 3) { throw $usage } }
                'mainline' { if ($Words.Count -ne 5 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z' -or $Words[4] -cnotin 'on', 'off', 'clear') { throw $usage } }
                'plant' { if ($Words.Count -ne 5 -or $Words[3] -cnotmatch '\A[0-9]{1,12}\z' -or $Words[4] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw $usage } }
                'use' { if ($Words.Count -ne 4 -or $Words[3] -cnotmatch '\A[0-9]{1,12}\z') { throw $usage } }
                'get' { if ($Words.Count -ne 4 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_.]{1,120}\z') { throw $usage } }
                'teleport' { if ($Words.Count -ne 5 -or $Words[3] -cnotmatch '\A-?[0-9.]+\z' -or $Words[4] -cnotmatch '\A-?[0-9.]+\z') { throw $usage } }
                'walk' { if ($Words.Count -ne 5 -or $Words[3] -cnotmatch '\A-?[0-9.]+\z' -or $Words[4] -cnotmatch '\A-?[0-9.]+\z') { throw $usage } }
                'switch' { if ($Words.Count -ne 4 -or $Words[3] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw $usage } }
                default { throw $usage }
            }
            $profile = Get-TrioProfile (Get-TrioInfo) "guest$($Words[2])"
            $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            [IO.File]::WriteAllText("$profile\hub-test.txt", ("$id $($Words[1]) $(($Words | Select-Object -Skip 3) -join ' ')").TrimEnd() + "`n")
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline) {
                $reply = Read-DualText "$profile\hub-test-reply.txt"
                if ($reply -and $reply.StartsWith("$id ")) {
                    if ($reply -cmatch "\A$id err ") { throw "trio hub $($Words[1]): $reply" }
                    return [ordered]@{ seat = [int]$Words[2]; reply = $reply }
                }
                Start-Sleep -Milliseconds 50
            }
            throw "trio hub $($Words[1]): no reply from guest$($Words[2]) within 5 s."
        }
        'config' {
            if ($Words.Count -eq 1) { return Get-TrioConfigView (Get-TrioInfo) }
            # trio config language <lang> [server|guest1|guest2|all] (D065, lang.ps1).
            # trio config render [server|guest|all <WxH|native>] (pool.ps1): the render settings of
            # every set; instances running with others restart at their set's next take.
            if ($Words[1] -ceq 'render') {
                if ($Words.Count -eq 2) { return [ordered]@{ render = Get-TrioRender; key = Get-TrioRenderKey; options = [ordered]@{ server = (Get-TrioRenderOptions 'server') -join ' '; guest = (Get-TrioRenderOptions 'guest1') -join ' ' }; drift = Get-TrioRenderDrift (Get-TrioInfo) } }
                if ($Words.Count -ne 4 -or $Words[2] -cnotin 'server', 'guest', 'all' -or !(Test-TrioRenderValue $Words[3])) { throw 'Use trio config render [server|guest|all <WxH|native>] (e.g. 960x540).' }
                $render = Get-TrioRender
                foreach ($k in @($(if ($Words[2] -ceq 'all') { 'server', 'guest' } else { $Words[2] }))) { $render[$k] = $Words[3] }
                $null = [IO.Directory]::CreateDirectory((Get-TrioPoolBase))
                Write-TrioJsonFile (Join-Path (Get-TrioPoolBase) 'render.json') $render
                Write-TrioPoolEvent "render $($render.server)/$($render.guest)"
                return [ordered]@{ render = $render; note = 'Running instances with other settings restart at their set''s next take (health check: render settings changed).' }
            }
            if ($Words[1] -ceq 'language') {
                if ($Words.Count -notin 3, 4) { throw 'Use trio config language <lang> [server|guest1|guest2|all].' }
                return Set-TrioLanguage (Get-TrioInfo) $Words[2] $(if ($Words.Count -eq 4) { $Words[3] } else { 'all' })
            }
            if ($Words.Count -lt 4 -or $Words[1] -cne 'set' -or $Words[2] -cnotin $script:TrioConfigKeys) { throw "Use trio config | trio config set <$($script:TrioConfigKeys -join '|')> <seconds> [--owner <task>]." }
            $value = ConvertTo-TrioNumber $Words[3] 0.1 600 $Words[2]
            $store = Get-TrioStore
            $path = Join-Path $store 'config.json'
            $before = Read-DualText $path
            $settings = Get-TrioConfig
            $settings[$Words[2]] = $value
            [IO.File]::WriteAllText($path, ($settings | ConvertTo-Json -Compress))
            # Same backend as reload (and its lock): the staged config.lua changes, main.lua rereads it.
            try { $reload = Invoke-TrioAction (@('reload') + @($Words | Select-Object -Skip 4)) }
            catch { if ($before) { [IO.File]::WriteAllText($path, $before) } else { Remove-Item -LiteralPath $path }; throw }
            return [ordered]@{ set = "$($Words[2])=$value"; reload = $reload.state; config = Get-TrioConfigView (Get-TrioInfo) }
        }
        'lock' {
            if ($Words.Count -eq 1) { return Get-TrioLockState (Get-TrioStore) }
            # trio lock extend --owner <task> --by <duration>: the holder moves its deadline (lock.ps1).
            $owner = $null; $by = $null
            for ($i = 2; $i -lt $Words.Count; $i++) {
                if ($Words[$i] -ceq '--owner' -and $i + 1 -lt $Words.Count) { $owner = $Words[++$i] }
                elseif ($Words[$i] -ceq '--by' -and $i + 1 -lt $Words.Count) { $by = $Words[++$i] }
                else { $owner = $null; break }
            }
            if ($Words[1] -cne 'extend' -or !$owner -or !$by) { throw 'Use trio lock | trio lock extend --owner <task> --by <duration, e.g. 15m>.' }
            return Add-TrioLockTime (Get-TrioStore) $owner (ConvertFrom-TrioDuration $by 10 43200 '--by')
        }
        'prepare' {
            if ($Words.Count -gt 2) { throw 'Use trio prepare [Setup.exe].' }
            $setup = if ($Words.Count -eq 2) { $Words[1] } else { $env:H2T_DUAL_SETUP }
            if (!$setup) { throw 'Use trio prepare <Hades2Together-Setup.exe> or set H2T_DUAL_SETUP.' }
            $store = [IO.Directory]::CreateDirectory((Get-TrioStore)).FullName
            $root = "$store\package"
            if (Test-Path -LiteralPath "$root\trio.json") {
                $old = Get-TrioInfo
                foreach ($name in $script:TrioNames) { if (Get-DualProcess $old $name) { throw 'Stop the running trio first (trio stop).' } }
            }
            # The package junctions Content into the install: never delete it recursively, retire it by rename.
            if (Test-Path -LiteralPath $root) { Rename-Item -LiteralPath $root -NewName "retired-$([DateTime]::Now.ToString('yyyyMMdd-HHmmss'))" }
            $arguments = @{ Out = $root; SetupExe = $setup; Topology = 'trio' }
            # Set N of the pool listens on its own ports (pool.ps1 Get-TrioPoolPort).
            $index = Get-TrioPoolIndex $store
            if ($index) { $arguments.PlayerPort = Get-TrioPoolPort $index }
            if ($env:H2T_STAGE_GAME_ROOT) { $arguments.GameRoot = $env:H2T_STAGE_GAME_ROOT }
            return & "$PSScriptRoot/../dual/prepare.ps1" @arguments
        }
        { $_ -cin 'start', 'recover' } {
            if ($Words.Count -ne 1) { throw "Use trio $op." }
            return Start-Trio (Get-TrioInfo)
        }
        'stop' { return Stop-Trio (Get-TrioInfo) }
        { $_ -cin 'status', 'attach' } {
            # attach: the same readback; the resident instances are found by their recorded PIDs.
            $info = Get-TrioInfo
            $status = Get-TrioStatus $info
            if ($op -ceq 'attach') { $status.tiles = (Get-TrioLayout) }
            return $status
        }
        'tile' {
            # Window placement and passthrough of the running three (after a manual move).
            return Set-TrioTiles (Get-TrioInfo)
        }
        'reload' {
            # D051: a hot reload needs the lock. Inside trio run it holds it; otherwise
            # --owner takes it for the calling shell (the parent of this process) until
            # trio release or until that shell ends (stale, reclaimed by the next taker).
            $owner = $null; $wait = 0; $expect = $null; $want = 0
            $usage = "Use trio reload [--owner <task> --expect <duration> [--trio <n>] [--wait <seconds>]] (inside trio run: no options); $($script:TrioLockUsage)."
            for ($i = 1; $i -lt $Words.Count; $i++) {
                if ($Words[$i] -ceq '--owner' -and $i + 1 -lt $Words.Count) { $owner = $Words[++$i] }
                elseif ($Words[$i] -ceq '--trio' -and $i + 1 -lt $Words.Count) { $want = [int]((Split-TrioPoolOption @('--trio', $Words[++$i]))[0]) }
                elseif ($Words[$i] -ceq '--wait' -and $i + 1 -lt $Words.Count) { $wait = [int]$Words[++$i] }
                elseif ($Words[$i] -ceq '--expect' -and $i + 1 -lt $Words.Count) { $expect = $Words[++$i] }
                else { throw $usage }
            }
            if ($owner -and !$expect) { throw $usage }
            $store = Get-TrioStore
            $taken = $null
            if (!(Test-TrioLockToken $store $env:H2T_TRIO_LOCK)) {
                if (!$owner) { $null = Assert-TrioLock $store }
                $parent = [int](Get-CimInstance Win32_Process -Filter "ProcessId = $PID").ParentProcessId
                $current = Read-TrioLockFile (Get-TrioLockPath $store)
                # The same owner reloading again from the same shell keeps its hold.
                if ($current -and $current.owner -ceq $owner -and [int]$current.pid -eq $parent -and (Test-TrioHolderAlive $current)) { $taken = $current }
                else {
                    # The pool places the hold (pool.ps1); later commands of the holder shell find
                    # the set by its lock (Get-TrioStore), or set H2T_TRIO_ROOT = result.store.
                    $placed = Enter-TrioPoolLock $owner $wait $parent (Get-TrioRepo) (ConvertFrom-TrioDuration $expect) 'trio reload --owner: multi-step hold (reload, then commands of the holder shell)' $want
                    $taken = $placed.lock; $store = $placed.store; $env:H2T_TRIO_ROOT = $store
                }
            }
            # D040: a fresh hold takes the real Saved Games baseline before anything runs; trio release compares.
            $savedGamesTake = $null
            if ($taken -and !(Test-Path -LiteralPath (Get-TrioSavedGamesPath $store $taken.token 'take'))) {
                $savedGamesTake = Save-TrioSavedGamesBaseline $store $taken.token
            }
            # Taking the lock checks the trio first (an unhealthy one is restarted, then reset safe after the reload).
            $health = [ordered]@{}
            $info = if (Test-TrioFake) { $null } else { Get-TrioInfo }
            if ($taken) { $info = Invoke-TrioHealthCheck $info $health 'take'; Stop-TrioRecording $health 'take' $taken.token 'stale' }
            if (Test-TrioFake) {
                # Offline tests (tests/trio_lock.ps1): no game. The reload lasts until the test's
                # go file exists (H2T_TRIO_FAKE_RELOAD_GO, an explicit signal; 120 s only guards a
                # test that died), else H2T_TRIO_FAKE_RELOAD_MS.
                [IO.File]::AppendAllText("$store\fake-steps.txt", "reload $owner $PID`r`n")
                if ($env:H2T_TRIO_FAKE_RELOAD_GO) {
                    $goUntil = [DateTime]::UtcNow.AddSeconds(120)
                    while (!(Test-Path -LiteralPath $env:H2T_TRIO_FAKE_RELOAD_GO) -and [DateTime]::UtcNow -lt $goUntil) { Start-Sleep -Milliseconds 50 }
                } else { Start-Sleep -Milliseconds ([int]$env:H2T_TRIO_FAKE_RELOAD_MS) }
                $result = [ordered]@{ state = 'fake' }
            } else { $result = Invoke-TrioReload $info }
            if ($health.recovered) {
                $result.recovered = $health.recovered
                $null = Invoke-TrioResetRecovering $(if (Test-TrioFake) { $null } else { Get-TrioInfo }) 'safe' $result 'take'
            }
            if ($savedGamesTake) { $result.savedGamesTake = $savedGamesTake }
            if ($taken) { $result.trio = Get-TrioPoolIndex $store; $result.store = $store; if ($placed) { $result.placed = $placed.placed }
                $result.lock = [ordered]@{ owner = $taken.owner; holderPid = $taken.pid; deadline = $taken.deadline; holderChat = $taken.holderChat
                extend = "trio lock extend --owner $($taken.owner) --by <duration>"; release = "trio release --owner $($taken.owner)" } }
            return $result
        }
        'release' {
            # Ends a hold taken by trio reload --owner (trio run releases by itself).
            if ($Words.Count -ne 3 -or $Words[1] -cne '--owner') { throw 'Use trio release --owner <task>.' }
            $store = Get-TrioStore
            $lock = Read-TrioLockFile (Get-TrioLockPath $store)
            if (!$lock) { return [ordered]@{ released = $false; reason = 'not held' } }
            if ($lock.owner -cne $Words[2]) { throw "trio is held by $($lock.owner), not $($Words[2])." }
            $result = [ordered]@{ owner = $lock.owner }
            # D040: compare the real Saved Games with the baseline of this hold (a change fails, exit 3).
            if (!(Add-TrioSavedGamesCheck $result $store $lock.token)) { $result.exitCode = 3 }
            $result.released = Exit-TrioLock $store $lock.token
            return $result
        }
        'state' { return Invoke-TrioStateAction $Words }
        'boss' { return Invoke-TrioBossAction $Words }
        'screen' { return Invoke-TrioScreenAction $Words }
        'reset' {
            if ($Words.Count -ge 2 -and $Words[1] -ceq 'new') { return Invoke-TrioResetNew $Words }
            if ($Words.Count -gt 2 -or ($Words.Count -eq 2 -and $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,40}\z')) { throw 'Use trio reset [safe|<checkpoint>] | reset new <map> [--preset <name>] [--set <path=value>]...' }
            return Invoke-TrioReset (Get-TrioInfo) $(if ($Words.Count -eq 2) { $Words[1] } else { 'safe' })
        }
        'checkpoint' {
            if ($Words.Count -ge 2 -and $Words[1] -cin 'list', 'forget', 'delete') { return Invoke-TrioCheckpointFiles $Words }
            if ($Words.Count -ne 3 -or $Words[1] -cne 'save' -or $Words[2] -cnotmatch '\A[A-Za-z0-9_]{1,40}\z' -or $Words[2] -cin 'safe', 'new') { throw 'Use trio checkpoint save <name> | list | forget <name> | delete <name>.' }
            $info = Get-TrioInfo
            # Saved checkpoints are also written to the server's milestone\checkpoints (M0 G3).
            $null = Initialize-TrioMilestoneDir $info
            $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $path = "$(Get-TrioProfile $info 'server')\dual-checkpoint-status.txt"
            Write-DualControl $info @("checkpoint save $($Words[2]) $id") 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            while ([DateTime]::UtcNow -lt $deadline) {
                Start-Sleep -Milliseconds 200
                $line = Read-DualText $path
                if ($line -cmatch "\A(saved|failed) id=$id ") { return [ordered]@{ checkpoint = $line } }
            }
            throw 'The server did not answer the checkpoint request within 10 s.'
        }
        'enter' {
            if ($Words.Count -notin 2, 3 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use trio enter <map> [timeoutSeconds].' }
            $timeout = 90
            if ($Words.Count -eq 3 -and (![int]::TryParse($Words[2], [ref]$timeout) -or $timeout -lt 5 -or $timeout -gt 600)) { throw 'timeoutSeconds must be 5-600.' }
            $info = Get-TrioInfo
            foreach ($name in $script:TrioNames) { if (!(Get-DualProcess $info $name)) { throw "The $name instance is not running." } }
            # A guest left by `trio net <seat> leave` is offline by the test's own pre-state (it does not
            # hold the room barrier either, D036/D080): enter waits only for the connected guests.
            $present = @($script:TrioGuests | Where-Object { (Read-DualFields (Read-DualText "$(Get-TrioProfile $info $_)\net-test-state.txt")).connection -cne 'left' })
            foreach ($guest in $present) { $null = Wait-TrioSeat $info $guest $timeout }
            $statusPath = "$(Get-TrioProfile $info 'server')\dual-enter-status.txt"
            Remove-Item -LiteralPath $statusPath -ErrorAction SilentlyContinue
            $requested = [DateTime]::UtcNow
            Write-DualControl $info @("enter $($Words[1])") 'server'
            $deadline = $requested.AddSeconds($timeout)
            $line = $null
            while ([DateTime]::UtcNow -lt $deadline) {
                $line = Read-DualText $statusPath
                if ($line -cmatch '\A(loaded|failed) ') { break }
                Start-Sleep -Milliseconds 300
            }
            if ($line -cnotmatch '\Aloaded ') { throw "trio enter failed: $line" }
            # Both guests follow on their own (Gate.follow) and report roomReady to the barrier.
            $follow = [ordered]@{}
            foreach ($guest in $present) {
                while ([DateTime]::UtcNow -lt $deadline) {
                    $g = Get-TrioGuestFacts $info $guest
                    if ($g.localRoom -ceq $Words[1] -and $g.viewRoom -ceq $Words[1] -and $g.alignedInst -and $g.alignedInst -ceq $g.viewInst) { break }
                    Start-Sleep -Milliseconds 250
                }
                $follow[$guest] = [ordered]@{ localRoom = $g.localRoom; viewRoom = $g.viewRoom; alignedInst = $g.alignedInst; ready = $g.readyState
                    followedMs = [int]([DateTime]::UtcNow - $requested).TotalMilliseconds }
            }
            $facts = Get-DualAuthorityFacts $info 'server'
            return [ordered]@{ enter = $line; roomSync = $facts.roomSync; follow = $follow; roster = $facts.roster }
        }
        'input' {
            # trio input <seat> <x> <y> [seconds] [<Action>...] [aim <degrees>]: one segment of that seat's
            # guest own-seat script. Actions: Attack1 Attack2 Attack3 Rush Use Shout (protocol/actions.lua).
            # trio input <seat> script <x>,<y>,<Action+Action|0>,<seconds>[,<aim>] ...: several segments in order;
            # a segment may be shorter than the 20 Hz sample period (its presses go out as taps).
            $bits = @{ Attack1 = 1; Attack2 = 2; Attack3 = 4; Rush = 8; Use = 16; Shout = 32 }
            function ConvertTo-TrioButtons([string[]]$Names) {
                $mask = 0
                foreach ($name in $Names) {
                    if ($name -ceq '0' -or $name -ceq '') { continue }
                    if (!$bits.ContainsKey($name) -or $name -cnotmatch '\A[A-Z][A-Za-z0-9]+\z') { throw "Unknown action $name (Attack1 Attack2 Attack3 Rush Use Shout)." }
                    $mask = $mask -bor $bits[$name]
                }
                return $mask
            }
            if ($Words.Count -ge 4 -and $Words[2] -ceq 'script') {
                if ($Words[1] -cnotin '1', '2') { throw 'Use trio input <seat 1|2> script <x>,<y>,<Actions|0>,<seconds>[,<aim>] ...' }
                $segments = @()
                foreach ($spec in ($Words | Select-Object -Skip 3)) {
                    $f = $spec -split ','
                    if ($f.Count -notin 4, 5) { throw "Bad segment $spec; use <x>,<y>,<Action+Action|0>,<seconds>[,<aim>]." }
                    $x = ConvertTo-TrioNumber $f[0] -1 1 'moveX'; $y = ConvertTo-TrioNumber $f[1] -1 1 'moveY'
                    $mask = ConvertTo-TrioButtons ($f[2] -split '\+')
                    $sec = ConvertTo-TrioNumber $f[3] 0.001 30 'seconds'
                    $aimText = if ($f.Count -eq 5) { ' ' + (ConvertTo-TrioNumber $f[4] -360 360 'aim').ToString($inv) } else { '' }
                    $segments += ('{0} {1} {2} {3}{4}' -f $x.ToString($inv), $y.ToString($inv), $mask, $sec.ToString($inv), $aimText)
                }
                $guest = "guest$($Words[1])"
                return [ordered]@{ seat = [int]$Words[1]; guest = $guest; queued = $segments; ownScript = (Write-DualOwnInput (Get-TrioInfo) $segments $guest) }
            }
            $aim = ''
            if ($Words.Count -ge 6 -and $Words[$Words.Count - 2] -ceq 'aim') {
                $aim = ' ' + (ConvertTo-TrioNumber $Words[$Words.Count - 1] -360 360 'aim').ToString($inv)
                $Words = @($Words | Select-Object -First ($Words.Count - 2))
            }
            if ($Words.Count -lt 4 -or $Words[1] -cnotin '1', '2') { throw 'Use trio input <seat 1|2> <x> <y> [seconds] [<Action>...] [aim <degrees>] or trio input <seat> script ...' }
            $x = ConvertTo-TrioNumber $Words[2] -1 1 'moveX'; $y = ConvertTo-TrioNumber $Words[3] -1 1 'moveY'
            $rest = @($Words | Select-Object -Skip 4)
            $seconds = 0.6
            if ($rest.Count -and $rest[0] -cmatch '\A[0-9.]+\z') { $seconds = ConvertTo-TrioNumber $rest[0] 0.001 5 'seconds'; $rest = @($rest | Select-Object -Skip 1) }
            $buttons = ConvertTo-TrioButtons $rest
            $guest = "guest$($Words[1])"
            $segment = '{0} {1} {2} {3}{4}' -f $x.ToString($inv), $y.ToString($inv), $buttons, $seconds.ToString($inv), $aim
            return [ordered]@{ seat = [int]$Words[1]; guest = $guest; queued = $segment; ownScript = (Write-DualOwnInput (Get-TrioInfo) @($segment) $guest) }
        }
        'weapon' {
            # trio weapon <seat> <WeaponName>: stock EquipPlayerWeapon on seat 1 or native guest weapon equip on guest seats.
            if ($Words.Count -ne 3 -or $Words[1] -cnotin '1', '2' -or $Words[2] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use trio weapon <1|2> <WeaponName>.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio weapon: $($reply.header)" }
            return [ordered]@{ weapon = $reply.header }
        }
        'trait' {
            # trio trait <seat> add <TraitName> [Rarity] | remove <TraitName>: stock grant/removal in the seat's context.
            $ok = $Words.Count -in 4, 5 -and $Words[1] -cin '1', '2' -and $Words[2] -cin 'add', 'remove' -and
                $Words[3] -cmatch '\A[A-Za-z0-9_]{1,64}\z' -and ($Words.Count -eq 4 -or ($Words[2] -ceq 'add' -and $Words[4] -cmatch '\A[A-Za-z]{1,16}\z'))
            if (!$ok) { throw 'Use trio trait <1|2> add <TraitName> [Rarity] | remove <TraitName>.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio trait: $($reply.header)" }
            return [ordered]@{ trait = $reply.header }
        }
        'burn' {
            # trio burn <seat> <stacks> [<seat> <stacks> ...] | burn read: retail ApplyBurn on the n-th
            # required-kill enemy in that seat's context, all in one step; read: their BurnEffect stacks (P4).
            $ok = ($Words.Count -eq 2 -and $Words[1] -ceq 'read') -or ($Words.Count -ge 3 -and $Words.Count % 2 -eq 1)
            for ($i = 1; $ok -and $Words[1] -cne 'read' -and $i -lt $Words.Count; $i += 2) {
                $ok = $Words[$i] -cin '1', '2' -and $Words[$i + 1] -cmatch '\A[1-9][0-9]{0,2}\z'
            }
            if (!$ok) { throw 'Use trio burn <1|2> <stacks> [<1|2> <stacks> ...] | trio burn read.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio burn: $($reply.header)" }
            return [ordered]@{ burn = $reply.header }
        }
        'rerolls' {
            # trio rerolls <seat> <amount> [<seat> <amount> ...] | rerolls read: retail AddRerolls per seat in its
            # context, one step (a negative amount spends); read: each seat's NumRerolls and its own hero's total (P4).
            $ok = ($Words.Count -eq 2 -and $Words[1] -ceq 'read') -or ($Words.Count -ge 3 -and $Words.Count % 2 -eq 1)
            for ($i = 1; $ok -and $Words[1] -cne 'read' -and $i -lt $Words.Count; $i += 2) {
                $ok = $Words[$i] -cin '1', '2' -and $Words[$i + 1] -cmatch '\A-?[0-9]{1,2}\z'
            }
            if (!$ok) { throw 'Use trio rerolls <1|2> <amount> [<1|2> <amount> ...] | trio rerolls read.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio rerolls: $($reply.header)" }
            return [ordered]@{ rerolls = $reply.header }
        }
        'mana' {
            # trio mana <seat> <delta> [<seat> <delta> ...]: retail ManaDelta per seat in its context, one step (P4).
            $ok = $Words.Count -ge 3 -and $Words.Count % 2 -eq 1
            for ($i = 1; $ok -and $i -lt $Words.Count; $i += 2) {
                $ok = $Words[$i] -cin '1', '2' -and $Words[$i + 1] -cmatch '\A-?[0-9]{1,3}\z'
            }
            if (!$ok) { throw 'Use trio mana <1|2> <delta> [<1|2> <delta> ...].' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio mana: $($reply.header)" }
            return [ordered]@{ mana = $reply.header }
        }
        'seatblock' {
            # trio seatblock status | <seat>|all add|remove <Name> | engine add|remove input|move|control <Name> | clear [seat]:
            # per-seat retail input blocks (test package, P7; tools/testpkg/seat_block.lua).
            $ok = ($Words.Count -eq 1) -or ($Words.Count -eq 2 -and $Words[1] -cin 'status', 'clear') -or
                ($Words.Count -eq 3 -and $Words[1] -ceq 'clear' -and $Words[2] -cin '1', '2') -or
                ($Words.Count -eq 4 -and $Words[1] -cin '1', '2', 'all' -and $Words[2] -cin 'add', 'remove' -and $Words[3] -cmatch '\A[A-Za-z0-9_]{1,64}\z') -or
                ($Words.Count -eq 5 -and $Words[1] -ceq 'engine' -and $Words[2] -cin 'add', 'remove' -and $Words[3] -cin 'input', 'move', 'control' -and
                    $Words[4] -cmatch '\A[A-Za-z0-9_]{1,64}\z')
            if (!$ok) { throw 'Use trio seatblock status | <1|2|all> add|remove <Name> | engine add|remove input|move|control <Name> | clear [1|2].' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio seatblock: $($reply.header)" }
            return [ordered]@{ seatblock = $reply.header }
        }
        'effect' {
            # trio effect <seat> <EffectName> --from <unit>: retail ApplyEffect with the retail data (test package, bossmp).
            if ($Words.Count -ne 5 -or $Words[1] -cnotmatch '\A[1-4]\z' -or $Words[2] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z' -or
                $Words[3] -cne '--from' -or $Words[4] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use trio effect <seat> <EffectName> --from <unit name|id>.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio effect: $($reply.header)" }
            return [ordered]@{ effect = $reply.header }
        }
        'bossmp' {
            # trio bossmp status | heroteam <multiplier> | notify within|outside <distance> <timeout>: world events on every
            # seat (D081; test package tools/testpkg/bossmp.lua): per-seat rows, native probes.
            $ok = ($Words.Count -eq 1) -or ($Words.Count -eq 2 -and $Words[1] -ceq 'status') -or
                ($Words.Count -eq 5 -and $Words[1] -ceq 'damage' -and $Words[2] -cmatch '\A[A-Za-z0-9_]{1,64}\z' -and $Words[3] -cmatch '\A([1-4]|none)\z' -and $Words[4] -cmatch '\A[0-9]{1,6}\z') -or
                ($Words.Count -eq 3 -and $Words[1] -ceq 'where' -and $Words[2] -cmatch '\A[A-Za-z0-9_:]{1,64}\z') -or
                ($Words.Count -eq 3 -and $Words[1] -ceq 'heroteam' -and $Words[2] -cmatch '\A[0-9](\.[0-9]{1,3})?\z') -or
                ($Words.Count -eq 5 -and $Words[1] -ceq 'notify' -and $Words[2] -cin 'within', 'outside' -and $Words[3] -cmatch '\A[0-9]{1,5}\z' -and
                    $Words[4] -cmatch '\A[0-9]{1,3}(\.[0-9]{1,3})?\z')
            if (!$ok) { throw 'Use trio bossmp status | where <object> | damage <unit> <seat|none> <amount> | heroteam <multiplier> | notify within|outside <distance> <timeout>.' }
            $line = if ($Words.Count -eq 1) { 'bossmp status' } else { $Words -join ' ' }
            $reply = Invoke-TrioControl (Get-TrioInfo) $line 30000
            if (!$reply.ok) { throw "trio bossmp: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'serialtrace' {
            # trio serialtrace on [run=<label>] [cap=<n>] [include=<pattern>] [exclude=<pattern>] | pause | resume | off | status |
            # fault personal on|off | dump <dir>: the runtime execution trace for tools/research/serialcheck.py
            # (D076; test package tools/testpkg/serialtrace.lua). dump writes the server's trace and copies it
            # to <dir>\serialtrace-authority.json.
            $info = Get-TrioInfo
            # trio serialtrace guest <1|2> <verb ...>: the same verbs on that guest (its probe,
            # serialtrace-test.txt; faults there: commit | claims).
            function Send-TrioSerialTrace([int]$Seat, [string]$Line) {
                $profile = Get-TrioProfile $info "guest$Seat"
                $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                [IO.File]::WriteAllText("$profile\serialtrace-test.txt", "$id $Line`n")
                $deadline = [DateTime]::UtcNow.AddSeconds(10)
                while ([DateTime]::UtcNow -lt $deadline) {
                    $reply = Read-DualText "$profile\serialtrace-reply.txt"
                    if ($reply -and $reply.StartsWith("$id ")) { return $reply.Substring("$id ".Length).Trim() }
                    Start-Sleep -Milliseconds 100
                }
                throw "trio serialtrace: no reply from guest$Seat within 10 s (is the test probe staged?)."
            }
            if ($Words.Count -ge 4 -and $Words[1] -ceq 'guest' -and $Words[2] -cin '1', '2') {
                $line = ($Words | Select-Object -Skip 3) -join ' '
                if ($line -cnotmatch '\A(on( [A-Za-z]+=[A-Za-z0-9_.%^$*+?:\-]{1,64})*|off|pause|resume|status|dump|fault (commit|claims) (on|off))\z') {
                    throw 'Use trio serialtrace guest <1|2> on [k=v ...] | off | pause | resume | status | fault commit|claims on|off.'
                }
                $reply = Send-TrioSerialTrace ([int]$Words[2]) $line
                if ($reply -cnotmatch '\AOK') { throw "trio serialtrace guest$($Words[2]): $reply" }
                return [ordered]@{ serialtrace = $reply; guest = [int]$Words[2] }
            }
            if ($Words.Count -eq 3 -and $Words[1] -ceq 'dump') {
                $dir = [IO.Path]::GetFullPath($Words[2])
                New-Item -ItemType Directory -Force -Path $dir | Out-Null
                $src = "$(Get-TrioProfile $info 'server')\serialtrace-authority.json"
                if ($src -cmatch '\s') { throw "trio serialtrace dump: the server profile path has a space ($src)" }
                $reply = Invoke-TrioControl $info "serialtrace dump $src" 30000
                if (!$reply.ok) { throw "trio serialtrace: $($reply.header)" }
                $dst = Join-Path $dir 'serialtrace-authority.json'
                Copy-Item -LiteralPath $src -Destination $dst -Force
                $out = [ordered]@{ serialtrace = $reply.header; file = $dst }
                # Each guest whose trace is this run's (the same run= as the server's; a guest keeps
                # its last trace after off - the final run copied an older run's): its dump next to the server's.
                $run = if ($reply.header -cmatch ' run=(\S*)') { $Matches[1] } else { '' }
                foreach ($seat in 1, 2) {
                    try { $g = Send-TrioSerialTrace $seat 'dump' } catch { $out["guest$seat"] = "$_"; continue }
                    $grun = if ($g -cmatch ' run=(\S*)') { $Matches[1] } else { $null }
                    if ($grun -cne $run) { $out["guest$seat"] = "skipped: run=$grun is not this run ($run)"; continue }
                    if ($g -cmatch '\AOK serialtrace dump path=(\S+)') {
                        $gdst = Join-Path $dir "serialtrace-guest$seat.json"
                        Copy-Item -LiteralPath $Matches[1] -Destination $gdst -Force
                        $out["guest$seat"] = $g; $out["file$seat"] = $gdst
                    } else { $out["guest$seat"] = $g }
                }
                return $out
            }
            $ok = ($Words.Count -eq 2 -and $Words[1] -cin 'off', 'status', 'pause', 'resume') -or
                ($Words.Count -eq 4 -and $Words[1] -ceq 'fault' -and $Words[2] -ceq 'personal' -and $Words[3] -cin 'on', 'off') -or
                ($Words.Count -ge 2 -and $Words[1] -ceq 'on' -and @($Words | Select-Object -Skip 2 | Where-Object { $_ -cnotmatch '\A(run|cap|slices|tasks|include|exclude)=[A-Za-z0-9_.%^$*+?:\-]{1,64}\z' }).Count -eq 0)
            if (!$ok) { throw 'Use trio serialtrace on [run=<label>] [cap=<n>] [include=<pattern>] [exclude=<pattern>] | pause | resume | off | status | fault personal on|off | dump <dir>.' }
            $reply = Invoke-TrioControl $info ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio serialtrace: $($reply.header)" }
            return [ordered]@{ serialtrace = $reply.header }
        }
        'seatfield' {
            # trio seatfield <seat> <key> <true|false|nil|number>: test pre-state, a per-seat world field (P4).
            if ($Words.Count -ne 4 -or $Words[1] -cnotin '1', '2' -or $Words[2] -cnotmatch '\A[A-Za-z0-9_.]{1,80}\z' -or
                $Words[3] -cnotmatch '\A(true|false|nil|-?[0-9]{1,6}(\.[0-9]+)?)\z') { throw 'Use trio seatfield <1|2> <key> <true|false|nil|number>.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio seatfield: $($reply.header)" }
            return [ordered]@{ seatfield = $reply.header }
        }
        'god' {
            if ($Words.Count -ne 3 -or $Words[1] -cnotmatch '\A(all|[12])\z' -or $Words[2] -cnotin 'on', 'off', 'lock') { throw 'Use trio god <1|2|all> on|off|lock.' }
            $info = Get-TrioInfo
            Write-DualControl $info @("god $($Words[1]) $($Words[2])") 'server'
            # D053: poll the god status line until every addressed seat shows the mode.
            $seats = if ($Words[1] -ceq 'all') { @(1, 2) } else { @([int]$Words[1]) }
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            do {
                $god = (Get-DualAuthorityFacts $info 'server').god
                $done = @($seats | Where-Object { [string]$god -cnotmatch "seat$($_)=$($Words[2]):" }).Count -eq 0
                if (!$done) { Start-Sleep -Milliseconds 100 }
            } while (!$done -and [DateTime]::UtcNow -lt $deadline)
            if (!$done) { throw "trio god: the server did not report $($Words[2]) for seats $($seats -join ',') within 5 s (god=$god)." }
            return [ordered]@{ queued = "god $($Words[1]) $($Words[2])"; god = $god }
        }
        'use' {
            # trio use <1|2> [objectId|name] | trio use list <1|2>: a seat's use of any room object (D047 P5,
            # Game:SeatUse; without a target: what the seat's Use press uses). Read back with trio use status.
            if ($Words.Count -eq 3 -and $Words[1] -ceq 'list' -and $Words[2] -cmatch '\A[1-4]\z') {
                $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
                if (!$reply.ok) { throw "trio use list: $($reply.header)" }
                return $reply
            }
            if ($Words.Count -eq 2 -and $Words[1] -ceq 'status') {
                $status = Read-DualText "$(Get-TrioProfile (Get-TrioInfo) 'server')\status.txt"
                return @($status -split "\r?\n" | Where-Object { $_ -cmatch '\A(use|useTask|useRequest|share) ' })
            }
            if ($Words.Count -notin 2, 3 -or $Words[1] -cnotmatch '\A[1-4]\z' -or ($Words.Count -eq 3 -and $Words[2] -cnotmatch '\A[A-Za-z0-9_]{1,128}\z')) {
                throw 'Use trio use <seat> [objectId|name] | trio use list <seat> | trio use status.'
            }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio use: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'aggro' {
            # trio aggro status|clear|seed <n>: enemy target choice among seats (D047 P5, hack/aggro.lua);
            # trio aggro force <enemy name|id> <seat> | force off: test package pre-state (bossmp, tools/testpkg/bossmp.lua).
            $ok = ($Words.Count -eq 2 -and $Words[1] -cin 'status', 'clear') -or ($Words.Count -eq 3 -and $Words[1] -ceq 'seed' -and $Words[2] -cmatch '\A\d{1,9}\z') -or
                ($Words.Count -eq 3 -and $Words[1] -ceq 'force' -and $Words[2] -ceq 'off') -or
                ($Words.Count -eq 4 -and $Words[1] -ceq 'force' -and $Words[2] -cmatch '\A[A-Za-z0-9_]{1,64}\z' -and $Words[3] -cmatch '\A[1-4]\z')
            if (!$ok) { throw 'Use trio aggro status|clear|seed <n> | force <enemy> <seat> | force off.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio aggro: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'player' {
            # trio player add|remove <name>: the server console's roster join / offline (src/dev/console.lua),
            # a seat with no game client: the D058-7 mid-join check (a new identity copies an online player).
            if ($Words.Count -ne 3 -or $Words[1] -cnotin 'add', 'remove' -or $Words[2] -cnotmatch '\A[A-Za-z0-9_]{1,32}\z') { throw 'Use trio player add|remove <name>.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 5000
            if (!$reply.ok) { throw "trio player: $($reply.header)" }
            return $reply
        }
        'leave' {
            # trio leave <1|2>: the guest leaves the session the product way (Play:leave, D088): the authority
            # sends that seat's personal closure, the window writes its H2T closure file, the connection ends and
            # the window stays away until `trio net <seat> rejoin`. Polls (D053) until the guest is left, the
            # server has no connection for the seat and the guest's closureFile line reports the write.
            if ($Words.Count -ne 2 -or $Words[1] -cnotin '1', '2') { throw 'Use trio leave <1|2>.' }
            $seat = [int]$Words[1]
            $info = Get-TrioInfo
            $reply = Send-TrioNet $info $seat 'depart'
            $deadline = [DateTime]::UtcNow.AddSeconds(20)
            do {
                Start-Sleep -Milliseconds 100
                $net = Read-TrioNet $info $seat
                $view = Get-DualViewStatus $info "guest$seat"
                $file = if ($view) { $view.closureFile } else { $null }
                $met = $net.guest.connection -ceq 'left' -and !$net.server -and $file -and $file.state -cin 'written', 'write-failed'
            } while (!$met -and [DateTime]::UtcNow -lt $deadline)
            if (!$met) { throw "trio leave: seat $seat not left with its closure written within 20 s: $(@{ net = $net; closureFile = $file } | ConvertTo-Json -Depth 4 -Compress)" }
            return [ordered]@{ reply = $reply; closureFile = $file; guest = $net.guest; netClosed = $net.netClosed }
        }
        'clone' {
            # trio clone <name> <seat|identity|random>: whom a brand-new identity clones (D088-4, Game:CloneCommand).
            if ($Words.Count -ne 3 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,32}\z' -or $Words[2] -cnotmatch '\A[A-Za-z0-9_]{1,32}\z') { throw 'Use trio clone <name> <seat|identity|random>.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 5000
            if (!$reply.ok) { throw "trio clone: $($reply.header)" }
            return $reply
        }
        'scale' {
            # trio scale status [--timeout s]: enemy health by the online count (D058-7, tools/trio/scale.ps1).
            return Invoke-TrioScaleAction $Words
        }
        'camera' {
            # trio camera: each seat window's frame-all camera row (D047 P5, view-status.txt); the server window runs no camera (D078).
            if ($Words.Count -ne 1) { throw 'Use trio camera.' }
            $info = Get-TrioInfo
            $out = [ordered]@{}
            foreach ($guest in $script:TrioGuests) {
                $view = Get-DualViewStatus $info $guest
                $out[$guest] = if ($view -and $view.camera) { 'camera ' + (($view.camera.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ') } else { $null }
            }
            return $out
        }
        'seatctx' {
            # trio seatctx on|off|status|clear|integrity [seat]|fields [seat] [key ...]: the server's seat context (D047, docs/seat-context.md).
            $ok = ($Words.Count -eq 2 -and $Words[1] -cin 'on', 'off', 'status', 'clear', 'integrity', 'fields') -or
                ($Words.Count -eq 3 -and $Words[1] -ceq 'integrity' -and $Words[2] -cmatch '\A[1-4]\z') -or
                ($Words.Count -ge 3 -and $Words[1] -ceq 'fields' -and @($Words | Select-Object -Skip 2 | Where-Object { $_ -cnotmatch '\A[A-Za-z0-9_.]{1,64}\z' }).Count -eq 0)
            if (!$ok) { throw 'Use trio seatctx on|off|status|clear|integrity [seat]|fields [seat] [key ...].' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio seatctx: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'wallet' {
            # trio wallet [seat] [Resource ...] | wallet set <seat> <Resource> <n>: each seat's wallet and the
            # world inventory (perseat, hack/seat_personal.lua); set is the test package's pre-state writer.
            $names = @($Words | Select-Object -Skip 1 | Where-Object { $_ -cnotmatch '\A(set|[1-4]|[0-9]+)\z' })
            $ok = @($names | Where-Object { $_ -cnotmatch '\A[A-Za-z0-9_]{1,64}\z' }).Count -eq 0 -and
                (($Words.Count -ge 2 -and $Words[1] -ceq 'set') -eq ($Words.Count -eq 5 -and $Words[1] -ceq 'set' -and $Words[2] -cmatch '\A[1-4]\z' -and $Words[4] -cmatch '\A[0-9]{1,9}\z'))
            if (!$ok) { throw 'Use trio wallet [seat] [Resource ...] | wallet set <seat> <Resource> <n>.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio wallet: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'h2tsave' {
            # trio h2tsave status | digests | now [map]: the authority's own save (D083, hack/h2t_save.lua).
            $ok = ($Words.Count -eq 2 -and $Words[1] -cin 'status', 'digests', 'now') -or ($Words.Count -eq 3 -and $Words[1] -ceq 'now' -and $Words[2] -cmatch '\A[A-Za-z0-9_]{1,64}\z')
            if (!$ok) { throw 'Use trio h2tsave status | digests | now [map].' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio h2tsave: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'perseat' {
            # trio perseat savewithseats on|off | save | load (test package; phase 3 item 4: a live
            # save -> load of the host world while seats are online, hack/seat_personal.lua Personal.saveWith).
            $ok = ($Words.Count -eq 3 -and $Words[1] -ceq 'savewithseats' -and $Words[2] -cin 'on', 'off') -or ($Words.Count -eq 2 -and $Words[1] -cin 'save', 'load')
            if (!$ok) { throw 'Use trio perseat savewithseats on|off | save | load.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio perseat: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'gift' {
            # trio gift <seat> <npc> <resource> [amount] | gift status: a gift; a main story tier is a team event
            # (every online seat pays, records for every seat; perseat phase 2, hack/team_gift.lua; D064/D066).
            $ok = ($Words.Count -eq 2 -and $Words[1] -ceq 'status') -or ($Words.Count -in 4, 5 -and $Words[1] -cmatch '\A[1-4]\z' -and
                $Words[2] -cmatch '\A[A-Za-z0-9_]{1,64}\z' -and $Words[3] -cmatch '\A[A-Za-z0-9_]{1,64}\z' -and ($Words.Count -eq 4 -or $Words[4] -cmatch '\A[0-9]{1,4}\z'))
            if (!$ok) { throw 'Use trio gift <seat> <npc> <resource> [amount] | gift status.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio gift: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'questlog' {
            # trio questlog <seat> view|cashout <quest> | questlog status [quest]: the Fated List (M0 G11,
            # hack/quest_log.lua): world writes in the seat's context, a cash out's reward for every seat (D060-2).
            $ok = ($Words.Count -in 2, 3 -and $Words[1] -ceq 'status' -and ($Words.Count -eq 2 -or $Words[2] -cmatch '\A[A-Za-z0-9_]{1,64}\z')) -or
                ($Words.Count -eq 4 -and $Words[1] -cmatch '\A[1-4]\z' -and $Words[2] -cin 'view', 'cashout' -and $Words[3] -cmatch '\A[A-Za-z0-9_]{1,64}\z')
            if (!$ok) { throw 'Use trio questlog <seat> view|cashout <quest> | questlog status [quest].' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 5000
            if (!$reply.ok) { throw "trio questlog: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'story' {
            # trio story status | story initiator <seat>|none: the remembrance and end credits rows (M0 G12/G13,
            # hack/flashback.lua, hack/credits.lua); initiator is the test package's pre-state (the seat a
            # CLI-entered remembrance takes as the one whose dialogue built the room).
            $ok = ($Words.Count -eq 2 -and $Words[1] -ceq 'status') -or ($Words.Count -eq 3 -and $Words[1] -ceq 'initiator' -and $Words[2] -cmatch '\A([1-4]|none)\z')
            if (!$ok) { throw 'Use trio story status | story initiator <seat>|none.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 5000
            if (!$reply.ok) { throw "trio story: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'authlean' {
            # trio authlean on|off|status|reset: toggle config.authorityPresentation and read authlean counters (D078/D079).
            $ok = ($Words.Count -eq 2 -and $Words[1] -cin 'on', 'off', 'status', 'reset')
            if (!$ok) { throw 'Use trio authlean on|off|status|reset.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 15000
            if (!$reply.ok) { throw "trio authlean: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'buy' {
            # trio buy start <seat> <WorldUpgrade> | buy confirm|cancel <seat> | buy status: a world purchase paid
            # by every online seat (perseat phase 2, hack/world_purchase.lua; D058-2/D061-6/D061-7).
            $ok = ($Words.Count -eq 2 -and $Words[1] -ceq 'status') -or
                ($Words.Count -eq 3 -and $Words[1] -cin 'confirm', 'cancel' -and $Words[2] -cmatch '\A[1-4]\z') -or
                ($Words.Count -eq 4 -and $Words[1] -ceq 'start' -and $Words[2] -cmatch '\A[1-4]\z' -and $Words[3] -cmatch '\A[A-Za-z0-9_]{1,64}\z')
            if (!$ok) { throw 'Use trio buy start <seat> <WorldUpgrade> | buy confirm|cancel <seat> | buy status.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio buy: $($reply.header) $($reply.rows -join '; ')" }
            return $reply
        }
        'loot' {
            # trio loot <LootName>|none: the next enter/door room rewards that god's boon (D035 pre-state).
            if ($Words.Count -ne 2 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use trio loot <LootName>|none.' }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-loot-status.txt"
            Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
            Write-DualControl $info @("loot $($Words[1])") 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline -and !(Test-Path -LiteralPath $path)) { Start-Sleep -Milliseconds 50 }
            $line = Read-DualText $path
            if ($line -cnotmatch '\Aloot next=') { throw "trio loot: $line" }
            return [ordered]@{ loot = $line }
        }
        'challenge' {
            # trio challenge perfectclear|none: the next enter room forces a PerfectClear challenge switch
            # (retail room flag ForcePerfectClearSwitch; lead 1B pre-state). The retail spawn rule still applies.
            if ($Words.Count -ne 2 -or $Words[1] -cnotin 'perfectclear', 'none') { throw 'Use trio challenge perfectclear|none.' }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-challenge-status.txt"
            Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
            Write-DualControl $info @("challenge $($Words[1])") 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline -and !(Test-Path -LiteralPath $path)) { Start-Sleep -Milliseconds 50 }
            $line = Read-DualText $path
            if ($line -cnotmatch '\Achallenge next=') { throw "trio challenge: $line" }
            return [ordered]@{ challenge = $line }
        }
        'hp' {
            # trio hp <1|2> <n|max>: write a seat hero's HP (D035 pre-state).
            if ($Words.Count -ne 3 -or $Words[1] -cnotin '1', '2' -or $Words[2] -cnotmatch '\A([1-9][0-9]{0,3}|max)\z') { throw 'Use trio hp <1|2> <n|max>.' }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-hp-status.txt"
            Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
            Write-DualControl $info @("hp $($Words[1]) $($Words[2])") 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline -and !(Test-Path -LiteralPath $path)) { Start-Sleep -Milliseconds 50 }
            $line = Read-DualText $path
            if ($line -cnotmatch '\Ahp seat=') { throw "trio hp: $line" }
            return [ordered]@{ hp = $line }
        }
        'rename' {
            # trio rename <1|2> <name>: live-update a seat's display name (UTF-8 supported, e.g. showcase personas).
            if ($Words.Count -ne 3 -or $Words[1] -cnotin '1', '2' -or [string]::IsNullOrWhiteSpace($Words[2]) -or $Words[2] -match '[\r\n]') {
                throw 'Use trio rename <1|2> <name>.'
            }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-rename-status.txt"
            Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
            Write-DualControl $info @("rename $($Words[1]) $($Words[2])") 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline -and !(Test-Path -LiteralPath $path)) { Start-Sleep -Milliseconds 50 }
            $line = Read-DualText $path
            if ($line -cnotmatch '\Arename seat=') { throw "trio rename: $line" }
            return [ordered]@{ rename = $line }
        }
        'godkeep' {
            # trio godkeep on|off: a reset keeps the god state (pre-state protection through a checkpoint restore).
            if ($Words.Count -ne 2 -or $Words[1] -cnotin 'on', 'off') { throw 'Use trio godkeep on|off.' }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-godkeep-status.txt"
            Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
            Write-DualControl $info @("godkeep $($Words[1])") 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            do { $line = Read-DualText $path; if ($line -cmatch "\Agodkeep=$($Words[1]) ") { break }; Start-Sleep -Milliseconds 50 } while ([DateTime]::UtcNow -lt $deadline)
            if ($line -cnotmatch "\Agodkeep=$($Words[1]) ") { throw "trio godkeep: no readback ($line)" }
            return [ordered]@{ godkeep = $line }
        }
        'talk' {
            # trio talk <seat> use [npc]: the seat's Use on an NPC (Game:SeatUse, the stock OnUsed/UseNPC in the
            # seat's context) through the server's control queue. trio talk <seat> advance|choose <k>|vote <k>:
            # that seat's guest Client:talk (guest-probe.lua talk.txt): its private dialogue's stock line on the
            # guest (D075, reply to=local), else the shared dialogue on the authority (its answer: talkRequest).
            # trio talk status: the server's dialogue lines (D056/D057, docs/dialogue.md).
            # trio talk mainline <TextLines> on|off | trio talk mainline clear: test pre-state (D063), a choice
            # treated as main story (voted) or not, over gameplay/mainline_choices.lua (test package).
            if ($Words.Count -ge 2 -and $Words[1] -ceq 'mainline') {
                $ok = ($Words.Count -eq 3 -and $Words[2] -ceq 'clear') -or
                    ($Words.Count -eq 4 -and $Words[2] -cmatch '\A[A-Za-z0-9_]{1,64}\z' -and $Words[3] -cin 'on', 'off')
                if (!$ok) { throw 'Use trio talk mainline <TextLines> on|off | trio talk mainline clear.' }
                $reply = Invoke-TrioControl (Get-TrioInfo) ((@('mainline') + @($Words | Select-Object -Skip 2)) -join ' ') 30000
                if (!$reply.ok) { throw "trio talk mainline: $($reply.header)" }
                return $reply
            }
            if ($Words.Count -eq 2 -and $Words[1] -ceq 'status') {
                $reply = Invoke-TrioControl (Get-TrioInfo) 'talk status' 30000
                if (!$reply.ok) { throw "trio talk: $($reply.header)" }
                return $reply
            }
            $ok = $Words.Count -ge 3 -and $Words[1] -cin '1', '2' -and (
                ($Words[2] -ceq 'use' -and ($Words.Count -eq 3 -or ($Words.Count -eq 4 -and $Words[3] -cmatch '\A[A-Za-z0-9_]{1,64}\z'))) -or
                ($Words[2] -cin 'advance', 'cancel' -and $Words.Count -eq 3) -or
                ($Words[2] -cin 'choose', 'vote' -and $Words.Count -eq 4 -and $Words[3] -cmatch '\A[1-8]\z'))
            if (!$ok) { throw 'Use trio talk <1|2> use [npc] | trio talk <1|2> advance | trio talk <1|2> cancel | trio talk <1|2> choose|vote <k> | trio talk status.' }
            $info = Get-TrioInfo
            if ($Words[2] -ceq 'use') {
                $line = "talk use $($Words[1])" + $(if ($Words.Count -eq 4) { " $($Words[3])" } else { '' })
                $reply = Invoke-TrioControl $info $line 30000
                if (!$reply.ok) { throw "trio talk: $($reply.header) $($reply.rows -join '; ')" }
                return $reply
            }
            $seat = [int]$Words[1]
            $before = Get-TrioTalkRequest $info $seat
            $profile = Get-TrioProfile $info "guest$seat"
            $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $op = if ($Words[2] -ceq 'choose') { 'vote' } else { $Words[2] }
            $line = "$id $op" + $(if ($Words.Count -eq 4) { " $($Words[3])" } else { '' })
            [IO.File]::WriteAllText("$profile\talk.txt", "$line`n")
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            $reply = $null
            while ([DateTime]::UtcNow -lt $deadline) {
                $text = Read-DualText "$profile\talk-reply.txt"
                if ($text -and $text.StartsWith("$id ")) { $reply = $text.Trim(); break }
                Start-Sleep -Milliseconds 50
            }
            if (!$reply) { throw "trio talk: no reply from guest$seat within 5 s." }
            if ($reply -cmatch "\A$id err ") { throw "trio talk: $reply" }
            # D075: the input went to this seat's private dialogue on its own guest; the authority has no part in it.
            if ($reply -cmatch ' to=local ') {
                return [ordered]@{ seat = $seat; op = $op; k = $(if ($Words.Count -eq 4) { [int]$Words[3] } else { $null }); guest = $reply; to = 'local' }
            }
            # The authority's answer: this seat's talkRequest count goes up (D053: poll with a timeout).
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            do {
                $after = Get-TrioTalkRequest $info $seat
                if ($after -and (!$before -or [int]$after.n -gt [int]$before.n)) { break }
                Start-Sleep -Milliseconds 100
            } while ([DateTime]::UtcNow -lt $deadline)
            if (!$after -or ($before -and [int]$after.n -le [int]$before.n)) { throw "trio talk: the server did not answer seat $seat within 5 s (guest reply: $reply)." }
            $result = [ordered]@{ seat = $seat; op = $op; k = $(if ($Words.Count -eq 4) { [int]$Words[3] } else { $null }); guest = $reply
                status = $after.status; why = $after.why; request = $after }
            if ($after.status -ceq 'rejected') { throw "trio talk: seat $seat $op refused by the server: $($after.why)" }
            return $result
        }
        'npc' {
            # trio npc queue <NPC> <TextLines> [seat] | spawn <NPC> [seat] [variant] | play <NPC> <TextLines> (a room
            # event's dialogue, D075 shared route) | bring <seat> <NPC> | list: dialogue pre-states and actions
            # (test package, tools/testpkg/npc.lua; D035: the stock IsTextLineEligible decides a queue).
            $name = '\A[A-Za-z0-9_]{1,64}\z'
            $ok = ($Words.Count -eq 2 -and $Words[1] -ceq 'list') -or
                ($Words.Count -in 4, 5 -and $Words[1] -ceq 'queue' -and $Words[2] -cmatch $name -and $Words[3] -cmatch $name -and ($Words.Count -eq 4 -or $Words[4] -cin '1', '2')) -or
                ($Words.Count -in 3, 4, 5 -and $Words[1] -ceq 'spawn' -and $Words[2] -cmatch $name -and ($Words.Count -eq 3 -or $Words[3] -cin '1', '2') -and ($Words.Count -lt 5 -or $Words[4] -cmatch $name)) -or
                ($Words.Count -eq 4 -and $Words[1] -ceq 'play' -and $Words[2] -cmatch $name -and $Words[3] -cmatch $name) -or
                ($Words.Count -eq 4 -and $Words[1] -ceq 'bring' -and $Words[2] -cin '1', '2' -and $Words[3] -cmatch $name)
            if (!$ok) { throw 'Use trio npc queue <NPC> <TextLines> [seat] | spawn <NPC> [seat] [variant] | play <NPC> <TextLines> | bring <1|2> <NPC> | list.' }
            $reply = Invoke-TrioControl (Get-TrioInfo) ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio npc: $($reply.header)" }
            return $reply
        }
        'met' {
            # trio met <LootName>: pre-state "this god was met in this run" (no pickup dialogue, D035).
            if ($Words.Count -ne 2 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use trio met <LootName>.' }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-met-status.txt"
            Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
            Write-DualControl $info @("met $($Words[1])") 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline -and !(Test-Path -LiteralPath $path)) { Start-Sleep -Milliseconds 50 }
            $line = Read-DualText $path
            if ($line -cnotmatch '\Amet loot=') { throw "trio met: $line" }
            return [ordered]@{ met = $line }
        }
        'teleport' {
            # trio teleport <seat> <x>,<y> | trio teleport <seat> near <object|id|seat:n> [dist]: the seat's hero
            # placed by the stock Teleport on the server (testing.md rule 8, test package test/teleport.lua).
            # Readback: the server's position, distance and SeatInUseReach; the seat's guest takes the jump as
            # one own-seat correction (ownSeat snap count, local position at the authority's).
            $ok = $Words.Count -ge 3 -and $Words[1] -cin '1', '2' -and (
                ($Words.Count -eq 3 -and $Words[2] -cmatch '\A-?\d+(\.\d+)?,-?\d+(\.\d+)?\z') -or
                ($Words.Count -in 4, 5 -and $Words[2] -ceq 'near' -and $Words[3] -cmatch '\A[A-Za-z0-9_:]{1,64}\z' -and
                    ($Words.Count -eq 4 -or $Words[4] -cmatch '\A\d+(\.\d+)?\z')))
            if (!$ok) { throw 'Use trio teleport <1|2> <x>,<y> | trio teleport <1|2> near <object|id|seat:n> [dist].' }
            $info = Get-TrioInfo
            $guest = "guest$($Words[1])"
            $before = Get-DualViewStatus $info $guest
            $snap0 = if ($before -and $before.ownSeat) { [int]$before.ownSeat.snap } else { $null }
            $reply = Invoke-TrioControl $info ($Words -join ' ') 30000
            if (!$reply.ok) { throw "trio teleport: $($reply.header)" }
            $fields = Read-DualFields ($reply.header -replace '\AOK teleport ', '')
            $inv = [Globalization.CultureInfo]::InvariantCulture
            $tx = [double]::Parse($fields.x, $inv); $ty = [double]::Parse($fields.y, $inv)
            # D053: poll the guest until its own seat stands at the new authority position (or 5 s).
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            $own = $null; $arrived = $false
            do {
                Start-Sleep -Milliseconds 100
                $view = Get-DualViewStatus $info $guest
                $own = if ($view) { $view.ownSeat } else { $null }
                if ($own -and $own.local -and $own.authority) {
                    $l = $own.local -split ','; $a = $own.authority -split ','
                    $near = [Math]::Abs([double]::Parse($a[0], $inv) - $tx) -lt 5 -and [Math]::Abs([double]::Parse($a[1], $inv) - $ty) -lt 5
                    $local = [Math]::Abs([double]::Parse($l[0], $inv) - $tx) -lt 5 -and [Math]::Abs([double]::Parse($l[1], $inv) - $ty) -lt 5
                    $arrived = $near -and $local
                }
            } while (!$arrived -and [DateTime]::UtcNow -lt $deadline)
            return [ordered]@{ teleport = $reply.header; guest = [ordered]@{ seat = [int]$Words[1]; arrived = $arrived
                    local = $own.local; authority = $own.authority; snapBefore = $snap0; snapAfter = $(if ($own) { [int]$own.snap } else { $null })
                    errNow = $own.errNow; pausedBy = $own.pausedBy } }
        }
        'strike' {
            # trio strike <1|2> <amount> [special]: one stock Damage from that seat's hero on the nearest
            # required-kill enemy; the damage dealt and the effects/projectiles the seat's unit applied.
            if ($Words.Count -notin 3, 4 -or $Words[1] -cnotin '1', '2' -or $Words[2] -cnotmatch '\A[1-9][0-9]{0,2}\z' -or
                ($Words.Count -eq 4 -and $Words[3] -cne 'special')) { throw 'Use trio strike <1|2> <amount 1-999> [special].' }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-strike-status.txt"
            $before = if (Test-Path -LiteralPath $path) { (Get-Item -LiteralPath $path).LastWriteTimeUtc } else { [DateTime]::MinValue }
            Write-DualControl $info @(($Words -join ' ')) 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline -and !((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path).LastWriteTimeUtc -gt $before)) { Start-Sleep -Milliseconds 50 }
            $line = Read-DualText $path
            if ($line -cmatch '\Afailed ' -or !$line) { throw "trio strike: $line" }
            return [ordered]@{ queued = ($Words -join ' '); result = $line }
        }
        'hurt' {
            # trio hurt <1|2> <n> [<1|2> <n> ...]: stock Damage on each seat in order, all in one server step (P4).
            $pairs = @($Words | Select-Object -Skip 1)
            $ok = $pairs.Count -ge 2 -and $pairs.Count % 2 -eq 0 -and $pairs.Count -le 8
            for ($i = 0; $ok -and $i -lt $pairs.Count; $i += 2) {
                $ok = $pairs[$i] -cin '1', '2' -and $pairs[$i + 1] -cmatch '\A[1-9][0-9]{0,2}\z'
            }
            if (!$ok) { throw 'Use trio hurt <1|2> <amount 1-999> [<1|2> <amount> ...] (up to 4 hits in one step).' }
            $info = Get-TrioInfo
            $path = "$(Get-TrioProfile $info 'server')\dual-hurt-status.txt"
            $before = if (Test-Path -LiteralPath $path) { (Get-Item -LiteralPath $path).LastWriteTimeUtc } else { [DateTime]::MinValue }
            $line = "hurt $($pairs -join ' ')"
            Write-DualControl $info @($line) 'server'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while ([DateTime]::UtcNow -lt $deadline -and !((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path).LastWriteTimeUtc -gt $before)) { Start-Sleep -Milliseconds 50 }
            return [ordered]@{ queued = $line; result = Read-DualText $path }
        }
        'latency' {
            # trio latency <1|2|all> <rttMs> [jitterMs]: each guest has its own relay.
            if ($Words.Count -notin 3, 4 -or $Words[1] -cnotin '1', '2', 'all') { throw 'Use trio latency <1|2|all> <rttMs 0-2000> [jitterMs <= rtt].' }
            $rtt = ConvertTo-TrioNumber $Words[2] 0 2000 'rttMs'
            $jitter = if ($Words.Count -eq 4) { ConvertTo-TrioNumber $Words[3] 0 $rtt 'jitterMs' } else { 0.0 }
            $info = Get-TrioInfo
            $line = '{0} {1}' -f $rtt.ToString($inv), $jitter.ToString($inv)
            $guests = if ($Words[1] -ceq 'all') { $script:TrioGuests } else { @("guest$($Words[1])") }
            foreach ($guest in $guests) { [IO.File]::WriteAllText("$($info.Root)\latency-$guest.txt", "$line`n") }
            $rows = [ordered]@{}
            foreach ($guest in $guests) {
                # D053: poll the relay state until it reports the new setting (5 s timeout).
                $deadline = [DateTime]::UtcNow.AddSeconds(5)
                do {
                    $state = Read-DualFields (Read-DualText "$($info.Root)\latency-$guest-state.txt")
                    $ok = $state.rttMs -eq $rtt.ToString($inv) -and $state.jitterMs -eq $jitter.ToString($inv)
                    if (!$ok) { Start-Sleep -Milliseconds 100 }
                } while (!$ok -and [DateTime]::UtcNow -lt $deadline)
                $rows[$guest] = [ordered]@{ relay = $state; applied = ($state.rttMs -eq $rtt.ToString($inv) -and $state.jitterMs -eq $jitter.ToString($inv)) }
            }
            return [ordered]@{ latency = $line; guests = $rows }
        }
        'ready' {
            if ($Words.Count -lt 3 -or $Words[1] -cnotin '1', '2') { throw 'Use trio ready <1|2> normal|drop|delay <seconds>.' }
            $mode = ($Words | Select-Object -Skip 2) -join ' '
            if ($mode -cnotmatch '\A(normal|drop|delay \d{1,3}(\.\d+)?)\z') { throw 'Use trio ready <1|2> normal|drop|delay <seconds>.' }
            [IO.File]::WriteAllText("$(Get-TrioProfile (Get-TrioInfo) "guest$($Words[1])")\dual-ready-mode.txt", "$mode`n")
            return [ordered]@{ seat = [int]$Words[1]; readyMode = $mode }
        }
        'net' {
            # trio net <1|2> [drop | pause <seconds>] (test-only, audit B #3/#4). Polls the readback (D053):
            # drop  -> the guest joined again on a new connection whose input the server's ack reports;
            # pause -> the guest read nothing and the server wrote nothing to it for <seconds>, then it caught up.
            $usage = 'Use trio net <1|2> [drop | leave | rejoin | pause <seconds>].'
            if ($Words.Count -lt 2 -or $Words[1] -cnotin '1', '2') { throw $usage }
            $seat = [int]$Words[1]
            $info = Get-TrioInfo
            if ($Words.Count -eq 2) { return Read-TrioNet $info $seat }
            $before = Read-TrioNet $info $seat
            $began = [DateTime]::UtcNow
            if ($Words.Count -eq 3 -and $Words[2] -ceq 'drop') {
                $reply = Send-TrioNet $info $seat 'drop'
                $deadline = $began.AddSeconds(20)
                do {
                    Start-Sleep -Milliseconds 100
                    $now = Read-TrioNet $info $seat
                    $g = $now.guest; $sv = $now.server
                    $met = $g.connection -ceq 'joined' -and (ConvertTo-TrioCount $g.connects) -gt (ConvertTo-TrioCount $before.guest.connects) -and $sv -and
                        $sv.conn -ne $before.server.conn -and $sv.ackConn -eq $sv.conn
                } while (!$met -and [DateTime]::UtcNow -lt $deadline)
                if (!$met) { throw "trio net drop: seat $seat not rejoined with a new-connection ack within 20 s: $($now | ConvertTo-Json -Depth 4 -Compress)" }
                return [ordered]@{ action = 'drop'; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; reply = $reply; before = $before; after = $now }
            }
            if ($Words.Count -eq 3 -and $Words[2] -cin 'leave', 'rejoin') {
                # leave: the guest closes its connection and does not reconnect (its seat stays in the
                # roster, offline) until rejoin; polls until the server has no connection for the seat
                # (leave) or the guest joined again with a new-connection ack (rejoin), 20 s.
                $verb = $Words[2]
                $reply = Send-TrioNet $info $seat $verb
                $deadline = $began.AddSeconds(20)
                do {
                    Start-Sleep -Milliseconds 100
                    $now = Read-TrioNet $info $seat
                    $g = $now.guest; $sv = $now.server
                    $met = if ($verb -ceq 'leave') { $g.connection -cne 'joined' -and !$sv }
                        else { $g.connection -ceq 'joined' -and $sv -and $sv.ackConn -eq $sv.conn }
                } while (!$met -and [DateTime]::UtcNow -lt $deadline)
                if (!$met) { throw "trio net $verb`: seat $seat not settled within 20 s: $($now | ConvertTo-Json -Depth 4 -Compress)" }
                return [ordered]@{ action = $verb; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; reply = $reply; before = $before; after = $now }
            }
            if ($Words.Count -eq 4 -and $Words[2] -ceq 'pause' -and $Words[3] -cmatch '\A\d{1,2}(\.\d+)?\z') {
                $seconds = [double]::Parse($Words[3], [Globalization.CultureInfo]::InvariantCulture)
                $reply = Send-TrioNet $info $seat "pause $($Words[3])"
                # The latency relay in front of each guest buffers without limit, so the guest's pause alone never
                # backs up the server: the server also stops flushing to this seat for the same time (authority-probe.lua).
                $stallId = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                [IO.File]::WriteAllText("$(Get-TrioProfile $info 'server')\net-stall.txt", "$stallId $seat $($Words[3])`n")
                $deadline = $began.AddSeconds($seconds + 15)
                $during = $null
                do {
                    Start-Sleep -Milliseconds 100
                    $now = Read-TrioNet $info $seat
                    $g = $now.guest; $st = $now.stall
                    if ($g.paused -ceq 'true' -or ($st.id -ceq "$stallId" -and $st.active -ceq 'true')) { $during = $now }
                    $met = $g.paused -ceq 'false' -and $g.resumedAt -cne 'none' -and (ConvertTo-TrioCount $g.pauses) -gt (ConvertTo-TrioCount $before.guest.pauses) -and
                        $st.id -ceq "$stallId" -and $st.active -ceq 'false' -and $st.endedAt -cne 'none' -and
                        $now.server -and (ConvertTo-TrioCount $g.highTick) -ge (ConvertTo-TrioCount $now.server.tick) - 5
                } while (!$met -and [DateTime]::UtcNow -lt $deadline)
                if (!$met) { throw "trio net pause: seat $seat did not catch up within $($seconds + 15) s: $($now | ConvertTo-Json -Depth 4 -Compress)" }
                return [ordered]@{ action = 'pause'; seconds = $seconds; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; reply = $reply
                    stallId = "$stallId"; before = $before; lastPaused = $during; after = $now }
            }
            throw $usage
        }
        'presence' {
            # trio presence [<seat>] (D080): the server's presence rows, read-only.
            if ($Words.Count -gt 2 -or ($Words.Count -eq 2 -and $Words[1] -cnotmatch '\A[1-4]\z')) { throw 'Use trio presence [<seat>].' }
            return Get-TrioPresenceView (Get-TrioInfo) $(if ($Words.Count -eq 2) { [int]$Words[1] } else { 0 })
        }
        'crash' {
            # trio crash <1|2> freeze|resume|kill (D080, test-only, presence.ps1).
            if ($Words.Count -ne 3 -or $Words[1] -cnotin '1', '2' -or $Words[2] -cnotin 'freeze', 'resume', 'kill') { throw 'Use trio crash <1|2> freeze|resume|kill.' }
            return Invoke-TrioCrash (Get-TrioInfo) ([int]$Words[1]) $Words[2]
        }
        'mouse' {
            if (!($Words.Count -eq 1 -or ($Words.Count -eq 3 -and $Words[1] -ceq 'passthrough' -and $Words[2] -cin 'on', 'off'))) { throw 'Use trio mouse [passthrough on|off].' }
            $info = Get-TrioInfo
            $rows = [ordered]@{}
            foreach ($name in $script:TrioNames) {
                $window = Get-TrioGameWindow $info $name
                if (!$window) { $rows[$name] = 'no game window'; continue }
                $rows[$name] = if ($Words.Count -eq 3) { Set-DualMousePassthrough $window.Handle ($Words[2] -ceq 'on') } else { Get-DualMouseState $window.Handle }
            }
            return $rows
        }
        'fingerprint' { return Get-TrioFingerprint (Get-TrioInfo) }
        'isolation' { return Get-TrioIsolation (Get-TrioInfo) }
        'shots' { return Get-TrioShots (Get-TrioInfo) }
        'fault' {
            # trio fault server|1|2 scripterror: one stock script error on that instance (test package,
            # tools/testpkg/fault.lua; shotiso pre-state). The instance's game thread stops afterwards
            # (loader fatal error box): trio run's end health check restarts it.
            # trio fault server stall <seconds> (flaky, D079): the server's game thread blocked that long
            # (a stalled authority); the reply comes after the stall.
            if ($Words.Count -eq 4 -and $Words[1] -ceq 'server' -and $Words[2] -ceq 'stall' -and $Words[3] -cmatch '\A\d{1,2}\z') {
                $reply = Invoke-TrioControl (Get-TrioInfo) "fault stall $($Words[3])" 60000
                if (!$reply.ok) { throw "trio fault: $($reply.header)" }
                return [ordered]@{ instance = 'server'; fault = $reply.header }
            }
            if ($Words.Count -ne 3 -or $Words[1] -cnotin 'server', '1', '2' -or $Words[2] -cne 'scripterror') { throw 'Use trio fault server|1|2 scripterror | trio fault server stall <seconds>.' }
            $info = Get-TrioInfo
            if ($Words[1] -ceq 'server') {
                $reply = Invoke-TrioControl $info 'fault scripterror' 30000
                if (!$reply.ok) { throw "trio fault: $($reply.header)" }
                return [ordered]@{ instance = 'server'; fault = $reply.header }
            }
            return [ordered]@{ instance = "guest$($Words[1])"; fault = (Send-TrioNet $info ([int]$Words[1]) 'scripterror') }
        }
        'bots' {
            . "$PSScriptRoot/../bots/bots.ps1"
            return Invoke-BotsAction @($Words | Select-Object -Skip 1)
        }
        'parity' {
            # Read-only: the per-seat comparison table (tools/trio/parity.py).
            $info = Get-TrioInfo
            $python = (Get-Command python.exe -ErrorAction Stop).Source
            $argList = @("$PSScriptRoot/parity.py", '--root', $info.Root)
            if ($Words.Count -ge 2) { $argList += @('--out', $Words[1]) }
            $out = & $python @argList
            if ($LASTEXITCODE -ne 0) { throw ($out -join "`n") }
            return (($out -join "`n") | ConvertFrom-Json)
        }
        'record' {
            . "$PSScriptRoot/../media/record.ps1"
            $info = Get-TrioInfo
            # Set N > 1 of the pool records with its own OBS instance (obs.py --instance N, state record-state-N.json).
            $instance = Get-TrioPoolIndex (Get-TrioStore)
            if (!$instance) { $instance = 1 }
            $state = Join-Path (Get-RecordStore) $(if ($instance -gt 1) { "record-state-$instance.json" } else { 'record-state.json' })
            if ($Words.Count -ge 2 -and $Words[1] -ceq 'start') {
                $allowedLayouts = @('trio', 'guests', 'guests-stack')
                $layout = if ($env:H2T_RECORD_LAYOUT -and $env:H2T_RECORD_LAYOUT -cin $allowedLayouts) { $env:H2T_RECORD_LAYOUT } else { 'trio' }
                $validStart = ($Words.Count -eq 3) -or ($Words.Count -eq 5 -and $Words[3] -ceq '--layout' -and $Words[4] -cin $allowedLayouts)
                if (!$validStart -or $Words[2] -cnotmatch '\A[A-Za-z0-9_-]{1,40}\z') { throw 'Use trio record start <label> [--layout trio|guests|guests-stack] | trio record stop.' }
                if ($Words.Count -eq 5) { $layout = $Words[4] }
                $argList = @('start', '--state', $state, '--label', $Words[2], '--layout', $layout, '--out', (Join-Path (Get-RecordStore) 'recordings'), '--instance', "$instance")
                foreach ($pair in @(@('authority', 'server'), @('guest', 'guest1'), @('guest2', 'guest2'))) {
                    $process = Get-DualProcess $info $pair[1]
                    if ($process) { $argList += @("--$($pair[0])-pid", "$($process.Id)") }
                }
                $started = Invoke-RecordPython $argList
                # The hold this recording belongs to (see Stop-TrioRecording).
                $lock = Read-TrioLockFile (Get-TrioLockPath (Get-TrioStore))
                $saved = Read-TrioLockFile $state
                if ($saved) {
                    $copy = [ordered]@{}
                    foreach ($p in $saved.PSObject.Properties) { $copy[$p.Name] = $p.Value }
                    $copy.lockToken = if ($lock) { $lock.token } else { $null }
                    $copy.lockOwner = if ($lock) { $lock.owner } else { $null }
                    Write-TrioJsonFile $state $copy
                }
                return $started
            }
            if ($Words.Count -eq 2 -and $Words[1] -ceq 'stop') { return Invoke-RecordPython @('stop', '--state', $state, '--instance', "$instance") }
            throw 'Use trio record start <label> [--layout trio|guests|guests-stack] | trio record stop.'
        }
        default {
            return [ordered]@{ usage = 'trio run --owner <task> --expect <duration> [--wait s] [--reset safe|<cp>] --cmd "<command>" | status | attach | lock | lock extend --owner <task> --by <duration> | release --owner <task> | fingerprint | isolation | shots | parity [out.md] | tile ' +
                '| (inside run:) prepare [Setup.exe] | start | recover | stop | reload | fault server|1|2 scripterror | reset [safe|<cp>] | reset new <map> [--preset <p>] [--set <path=value>]... | checkpoint save|forget|delete <name> | checkpoint list | state get|set|apply|dump ... | boss status|hp|phase|kill|spawns ... | screen status|close runclear | enter <map> [timeout] | input <1|2> <x> <y> [s] [Attack1|Attack2|Attack3|Rush|Use|Shout...] [aim <deg>] | input <1|2> script <x>,<y>,<A+B|0>,<s>[,<aim>]... | weapon <1|2> <Weapon> | trait <1|2> add <Trait> [Rarity] | trait <1|2> remove <Trait> ' +
                '| god <1|2|all> on|off|lock | hurt <1|2> <n> [<1|2> <n> ...] | strike <1|2> <n> [special] | loot <LootName>|none | met <LootName> | talk <1|2> use [npc]|advance|cancel|choose <k>|vote <k> | talk status | talk mainline <TextLines> on|off|clear | npc queue <NPC> <TextLines> [seat]|spawn <NPC> [seat] [variant]|bring <1|2> <NPC>|list | godkeep on|off | hp <1|2> <n|max> | rename <1|2> <name> | seatctx on|off|status|clear|integrity [seat]|fields [seat] [key ...] | wallet [seat] [Resource ...] | wallet set <seat> <Resource> <n> | buy start <seat> <WorldUpgrade> | buy confirm|cancel <seat> | buy status | gift <seat> <npc> <resource> [amount] | gift status | questlog <seat> view|cashout <quest> | questlog status [quest] | story status | story initiator <seat>|none | latency <1|2|all> <rtt> [jitter] | ready <1|2> <mode> | net <1|2> [drop|pause <s>] | mouse [passthrough on|off] | bots start|status|stop ... | record start <label> [--layout trio|guests]|stop' }
        }
    }
}
