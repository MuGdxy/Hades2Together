# Test-only: the control page of the resident trio (D052, docs/trio.md).
# The server instance comes with the control page (tools/h2t.ps1 on 27779)
# pointed at the server's profile. It runs from a snapshot of tools/ under
# <store>\web (a task's worktree may be removed while the page runs).
# Dot-sourced by trio.ps1.

# The h2t.ps1 default port (D052); H2T_TRIO_WEB_PORT overrides it.
$script:TrioWebPort = if ($env:H2T_TRIO_WEB_PORT) { [int]$env:H2T_TRIO_WEB_PORT } else { 27779 }

function Get-TrioWeb {
    $store = Get-TrioStore
    # The main set runs the one page of the pool (pool.ps1).
    if ((Get-TrioPoolIndex $store) -gt 1) { $store = Get-TrioPoolBase }
    $text = Read-DualText "$store\web.pid"
    $alive = $false; $id = $null
    if ($text) {
        $id, $ticks = $text -split ' '
        $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
        $alive = [bool]($process -and $process.StartTime.ToUniversalTime().Ticks -eq [long]$ticks)
    }
    $url = "http://127.0.0.1:$($script:TrioWebPort)/"
    $online = $false; $busy = $false
    # The page itself answers this readback: it must not request itself (one listener thread).
    if ($env:H2T_TRIO_PAGE -ceq '1') { return [ordered]@{ url = $url; pid = $PID; process = $true; online = $true; portBusy = $false } }
    try {
        # Our page answers /api/trio with JSON (an error JSON counts: the page is up).
        $request = [Net.WebRequest]::Create("$($url)api/trio")
        $request.Timeout = 8000
        $response = $request.GetResponse(); $response.Close(); $online = $true
    } catch [Net.WebException] {
        $r = $_.Exception.Response
        $online = [bool]($r -and $r.ContentType -like 'application/json*')
        $busy = [bool]$r -and !$online
    }
    return [ordered]@{ url = $url; pid = if ($id) { [int]$id } else { $null }; process = $alive; online = $online; portBusy = [bool]$busy }
}

function Start-TrioWeb($Info) {
    $web = Get-TrioWeb
    if ($web.process -and $web.online) { $web.state = 'reused'; return $web }
    if ($web.process -and !$web.online -and $web.pid) {
        # Our page process answers elsewhere (an old port) or hangs: replace it.
        Stop-Process -Id $web.pid -Force -ErrorAction SilentlyContinue
        $web = Get-TrioWeb
    }
    if ($web.online -or $web.portBusy) { $web.state = "port $($script:TrioWebPort) answered by another server"; return $web }
    $store = Get-TrioStore
    $snapshot = "$store\web\tools"
    if (Test-Path -LiteralPath $snapshot) { Remove-Item -LiteralPath $snapshot -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $snapshot -Force
    Copy-Item -Path "$PSScriptRoot\..\*" -Destination $snapshot -Recurse -Force
    $saved = @{}
    foreach ($key in 'USERPROFILE', 'H2T_TRIO_ROOT', 'H2T_TRIO_PAGE') { $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process') }
    try {
        $env:H2T_TRIO_ROOT = $store
        $env:H2T_TRIO_PAGE = '1'
        $env:USERPROFILE = "$($Info.Root)\server\profile"
        $process = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$snapshot\h2t.ps1`"", '-Port', "$($script:TrioWebPort)")
    } finally {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
    }
    [IO.File]::WriteAllText("$store\web.pid", "$($process.Id) $($process.StartTime.ToUniversalTime().Ticks)")
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    do { Start-Sleep -Milliseconds 400; $web = Get-TrioWeb } while ([DateTime]::UtcNow -lt $deadline -and !$web.online)
    $web.state = if ($web.online) { 'started' } else { 'not answering' }
    Write-TrioEvent $Info "web $($web.state) pid=$($process.Id) url=$($web.url)"
    return $web
}

# One page readback: instances, seats, latency, barrier, exit vote, seat
# context, isolation, build, lock (no lock needed).
function Get-TrioPanel {
    $info = Get-TrioInfo
    $status = Get-TrioStatus $info -Quick
    $serverProfile = Get-TrioProfile $info 'server'
    $fp = Read-DualFields ((Read-DualText "$serverProfile\dual-fingerprint.txt") -replace '\Afp ', '')
    $hits = Read-DualFields (Read-DualText "$serverProfile\dual-hits-state.txt")
    $seats = [ordered]@{}
    foreach ($guest in $script:TrioGuests) {
        $view = Get-DualViewStatus $info $guest
        $row = $status.instances[$guest]
        $seats[$guest] = [ordered]@{ seat = $row.guest.seat; expected = $row.expectedSeat; connection = $row.guest.connection
            localRoom = $row.guest.localRoom; authLatencyMs = $view.ownInput.authLatencyMs; localLatencyMs = $view.ownInput.localLatencyMs
            ackLatencyMs = $view.ownInput.ackLatencyMs; errMedian = $view.ownSeat.errMedian; angleMedian = $view.ownFacing.angleMedian
            relay = $row.latency.relay; exitState = $view.exitState; ready = $row.guest.readyState }
    }
    return [ordered]@{
        # Every set of the pool and the resource guard (the lock watcher's last sample, pool.ps1).
        pool = Get-TrioPoolStatus -Cached
        lock = $status.lock; build = $status.build; web = $status.web
        instances = @($script:TrioNames | ForEach-Object { $r = $status.instances[$_]; [ordered]@{ name = $_; pid = $r.pid; running = $r.running; role = $r.role
            expectedSeat = $r.expectedSeat; seat = $r.guest.seat; room = $r.room; heartbeatAgeSeconds = $r.heartbeatAgeSeconds; build = $r.build.commit
            mouse = $r.mouse.passthrough; logErrors = $r.logErrors } })
        roster = $status.roster; seatsOk = $status.seatsOk; seats = $seats
        room = $fp.room; roomId = $fp.roomId; enemies = $fp.enemies; roomSync = $status.roomSync; exitVote = $fp.exitVote; god = $status.god
        seatScope = [ordered]@{ installed = $fp.seatScope; counters = $hits }
        # Seat context switch and counters (D047 P1): shown once the server probe reports them.
        # null until the server probe reports it; the page shows its "not provided" text (keep this file ASCII: Windows PowerShell reads it as ANSI).
        seatContext = if ($fp.Contains('seatCtx')) { $fp.seatCtx } else { $null }
        isolation = Get-TrioIsolation $info
        config = Get-TrioConfigView $info
    }
}

function Get-TrioPageWords($Query) {
    switch -CaseSensitive ($Query.op) {
        'reset' { if ($Query.Count -le 2 -and (!$Query.target -or $Query.target -cmatch '\A[A-Za-z0-9_]{1,40}\z')) { return @('reset', $(if ($Query.target) { $Query.target } else { 'safe' })) } }
        'enter' { if ($Query.Count -eq 2 -and $Query.map -cmatch '\A[A-Za-z0-9_]{1,64}\z') { return @('enter', $Query.map) } }
        'latency' { if ($Query.Count -eq 4 -and $Query.seat -cin '1', '2', 'all') { return @('latency', $Query.seat, $Query.rtt, $Query.jitter) } }
        'mouse' { if ($Query.Count -eq 2 -and $Query.on -cin 'on', 'off') { return @('mouse', 'passthrough', $Query.on) } }
        'reload' { if ($Query.Count -eq 1) { return @('reload') } }
        'recover' { if ($Query.Count -eq 1) { return @('recover') } }
        'config' { if ($Query.Count -eq 3 -and $Query.key -cin 'exitVoteSeconds', 'roomSyncTimeout') { return @('config', 'set', $Query.key, $Query.value) } }
    }
    throw 'Use op=reset[&target=safe] | enter&map=<map> | latency&seat=1|2|all&rtt=<ms>&jitter=<ms> | mouse&on=on|off | reload | recover | config&key=<exitVoteSeconds|roomSyncTimeout>&value=<s>.'
}

# A page button: the same backend as the CLI. Only reload needs the lock
# (D051): the page takes it for that one action and fails at once when a task holds it.
function Invoke-TrioPageAction([string[]]$Words) {
    if ($Words[0] -cnotin 'reload', 'config') { return [ordered]@{ action = $Words -join ' '; result = Invoke-TrioAction $Words } }
    $store = Get-TrioStore
    # A page reload or config set takes a few seconds: 5 min expected, no chat to remind (the page is nobody's chat).
    $lock = Enter-TrioLock $store 'page' 0 $PID $null -ExpectSeconds 300 -Command "page $($Words -join ' ')" -HolderChat ''
    $saved = $env:H2T_TRIO_LOCK; $savedRepo = $env:H2T_TRIO_REPO
    try {
        $env:H2T_TRIO_LOCK = $lock.token
        # The page has no checkout of its own: reload the checkout of the last sync.
        $build = Read-DualText "$store\build.json"
        if (!$build) { throw 'No checkout has synced yet: run trio run --owner <task> from a checkout first.' }
        $env:H2T_TRIO_REPO = ($build | ConvertFrom-Json).repo
        return [ordered]@{ action = $Words -join ' '; result = Invoke-TrioAction $Words }
    } finally {
        $env:H2T_TRIO_LOCK = $saved; $env:H2T_TRIO_REPO = $savedRepo
        $null = Exit-TrioLock $store $lock.token
    }
}
