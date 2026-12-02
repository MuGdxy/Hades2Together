# Test-only: the one lock of the shared resident trio (D051, docs/trio.md).
# A file lock: <store>\lock.json, created with CreateNew (atomic on NTFS).
# It records owner, branch, commit, checkout, the holder PID with its start
# time and the start of the hold. `trio run` holds it for its child command,
# which gets the token in H2T_TRIO_LOCK; trio reload compares that token with
# the lock file (only a hot reload needs the lock, D051). A lock whose
# holder process is gone (or a different process under the same PID) is
# stale and the next acquirer reclaims it; lock-events.txt records it.
#
# Time limit: every take states its expected duration (--expect, expectSeconds)
# and gets a deadline; the holder may extend it (trio lock extend). A lock past
# its deadline is NOT released (the holder may still be working): the lock
# watcher (lock-watch.ps1, one per store) reminds the holder's agent-server
# chat (holderChat = AGENT_SERVER_SESSION of the taker) at the deadline and
# then every remindEverySeconds (H2T_TRIO_REMIND_EVERY, default 10m);
# lock-remind.json keeps what was sent for which token, lock-events.txt each
# reminder.
# Dot-source this file.

$script:TrioLockSource = $PSScriptRoot  # where Start-TrioLockWatch copies the watcher from

function Get-TrioLockPath([string]$Store) { return Join-Path $Store 'lock.json' }

function Write-TrioLockEvent([string]$Store, [string]$Text) {
    $line = '{0} {1}' -f [DateTime]::UtcNow.ToString('o'), $Text
    for ($i = 0; $i -lt 20; $i++) {
        try { [IO.File]::AppendAllText((Join-Path $Store 'lock-events.txt'), "$line`r`n"); return }
        catch [IO.IOException] { Start-Sleep -Milliseconds 25 }
    }
}

function Read-TrioLockFile([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            if (!(Test-Path -LiteralPath $Path)) { return $null }
            $text = [IO.File]::ReadAllText($Path)
            if (!$text.Trim()) { Start-Sleep -Milliseconds 25; continue }  # being written
            return $text | ConvertFrom-Json
        } catch [IO.IOException] { Start-Sleep -Milliseconds 25 }
        catch [ArgumentException] { Start-Sleep -Milliseconds 25 }
    }
    return $null
}

# Alive: the PID runs and started at the recorded time (a reused PID is not the holder).
function Test-TrioHolderAlive($Lock) {
    if (!$Lock -or !$Lock.pid) { return $false }
    $process = Get-Process -Id ([int]$Lock.pid) -ErrorAction SilentlyContinue
    if (!$process) { return $false }
    try { return $process.StartTime.ToUniversalTime().Ticks -eq [long]$Lock.pidStart } catch { return $true }
}

$script:TrioLockUsage = 'state the expected hold: --expect <duration> (e.g. 20s, 15m, 1h30m; 10 s to 12 h), extend it with trio lock extend --owner <task> --by <duration>'

# "90", "20s", "15m", "1h30m", "1h5m10s" -> seconds. $Min/$Max bound the result.
function ConvertFrom-TrioDuration([string]$Text, [int]$Min = 10, [int]$Max = 43200, [string]$What = '--expect') {
    if ($Text -cnotmatch '\A(?:(\d{1,3})h)?(?:(\d{1,4})m)?(?:(\d{1,6})s?)?\z' -or !$Text) { throw "${What}: '$Text' is not a duration (e.g. 20s, 15m, 1h30m)." }
    $seconds = 3600 * [int]('0' + $Matches[1]) + 60 * [int]('0' + $Matches[2]) + [int]('0' + $Matches[3])
    if ($seconds -lt $Min -or $seconds -gt $Max) { throw "${What}: $Text is outside $Min s to $Max s." }
    return $seconds
}

function Format-TrioDuration([double]$Seconds) {
    $s = [int][Math]::Max(0, [Math]::Round($Seconds))
    if ($s -ge 3600) { return '{0}h{1:00}m' -f [Math]::Floor($s / 3600), [Math]::Floor(($s % 3600) / 60) }
    if ($s -ge 60) { return '{0}m{1:00}s' -f [Math]::Floor($s / 60), ($s % 60) }
    return "${s}s"
}

function ConvertTo-TrioUtc([string]$Text) { return [DateTime]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }

# The reminder interval: H2T_TRIO_REMIND_EVERY (a duration, 1 min to 12 h), default 10 min.
function Get-TrioRemindEvery {
    if ($env:H2T_TRIO_REMIND_EVERY) { return ConvertFrom-TrioDuration $env:H2T_TRIO_REMIND_EVERY 60 43200 'H2T_TRIO_REMIND_EVERY' }
    return 600
}

# Deadline facts of a lock record at $Now (a lock taken before the time limit has none).
function Get-TrioLockTiming($Lock, [DateTime]$Now) {
    $held = ($Now - (ConvertTo-TrioUtc $Lock.startedAt)).TotalSeconds
    if (!$Lock.deadline) { return [ordered]@{ heldSeconds = [int]$held; deadline = $null; overdue = $false; overdueSeconds = 0; overdueMinutes = 0 } }
    $over = ($Now - (ConvertTo-TrioUtc $Lock.deadline)).TotalSeconds
    return [ordered]@{ heldSeconds = [int]$held; deadline = $Lock.deadline; overdue = $over -gt 0
        overdueSeconds = [int][Math]::Max(0, $over); overdueMinutes = [int][Math]::Floor([Math]::Max(0, $over) / 60) }
}

# One line naming the holder for refusals and --wait: owner, code, pid, start, deadline, overdue.
function Format-TrioLockHolder($Lock, [DateTime]$Now = [DateTime]::UtcNow) {
    $t = Get-TrioLockTiming $Lock $Now
    $due = if (!$t.deadline) { 'no deadline' }
        elseif ($t.overdue) { "deadline $($t.deadline), OVERDUE by $(Format-TrioDuration $t.overdueSeconds)" }
        else { "deadline $($t.deadline), $(Format-TrioDuration (-(($Now - (ConvertTo-TrioUtc $t.deadline)).TotalSeconds))) left" }
    return "$($Lock.owner) (branch $($Lock.branch) $($Lock.commit), pid $($Lock.pid), since $($Lock.startedAt), $due)"
}

function Get-TrioLockState([string]$Store, [DateTime]$Now = [DateTime]::UtcNow) {
    $lock = Read-TrioLockFile (Get-TrioLockPath $Store)
    $last = Read-TrioLockFile (Join-Path $Store 'last-holder.json')
    if (!$lock) { return [ordered]@{ held = $false; lastHolder = $last } }
    $alive = Test-TrioHolderAlive $lock
    $t = Get-TrioLockTiming $lock $Now
    $remind = Read-TrioLockFile (Join-Path $Store 'lock-remind.json')
    $reminders = if ($remind -and $remind.token -ceq $lock.token) { [ordered]@{ count = $remind.count; lastAt = $remind.lastAt } } else { [ordered]@{ count = 0; lastAt = $null } }
    return [ordered]@{ held = $alive; stale = !$alive; owner = $lock.owner; branch = $lock.branch; commit = $lock.commit
        repo = $lock.repo; pid = $lock.pid; startedAt = $lock.startedAt; heldSeconds = $t.heldSeconds
        expectSeconds = $lock.expectSeconds; deadline = $t.deadline; overdue = $t.overdue; overdueSeconds = $t.overdueSeconds
        overdueMinutes = $t.overdueMinutes
        due = if (!$t.deadline) { 'no deadline (lock taken before time limits)' } elseif ($t.overdue) { "OVERDUE by $($t.overdueMinutes) min ($(Format-TrioDuration $t.overdueSeconds)), not released automatically" }
            else { "$(Format-TrioDuration (((ConvertTo-TrioUtc $t.deadline) - $Now).TotalSeconds)) left" }
        holderChat = $lock.holderChat; command = $lock.command
        extensions = @($lock.extensions | Where-Object { $_ }); remindEverySeconds = $lock.remindEverySeconds; reminders = $reminders
        watch = Get-TrioLockWatch $Store; lastHolder = $last }
}

function Get-TrioGitFacts([string]$Repo) {
    $branch = (& git -C $Repo rev-parse --abbrev-ref HEAD 2>$null)
    $commit = (& git -C $Repo rev-parse --short HEAD 2>$null)
    $dirty = (& git -C $Repo status --porcelain -- src tools 2>$null)
    return [ordered]@{ branch = if ($branch) { "$branch" } else { 'unknown' }; commit = if ($commit) { "$commit$(if ($dirty) { '+dirty' })" } else { 'unknown' } }
}

# Takes the lock for process $HolderPid (default: this process). Waits up to
# $WaitSeconds (0: fail at once). $ExpectSeconds (required) sets the deadline;
# $Command is what the hold runs (shown in reminders); $HolderChat is the chat
# reminded past the deadline. Returns the lock record (with its token).
function Enter-TrioLock([string]$Store, [string]$Owner, [int]$WaitSeconds = 0, [int]$HolderPid = $PID, [string]$Repo,
    [int]$ExpectSeconds = 0, [string]$Command = '', [string]$HolderChat = $env:AGENT_SERVER_SESSION) {
    if ($Owner -cnotmatch '\A[A-Za-z0-9_.:-]{1,64}\z') { throw 'owner: 1-64 letters, digits, _ . : -' }
    if ($ExpectSeconds -le 0) { throw "trio lock: $($script:TrioLockUsage)." }
    $null = [IO.Directory]::CreateDirectory($Store)
    $path = Get-TrioLockPath $Store
    $holder = Get-Process -Id $HolderPid
    $git = if ($Repo) { Get-TrioGitFacts $Repo } else { [ordered]@{ branch = 'unknown'; commit = 'unknown' } }
    $remindEvery = Get-TrioRemindEvery
    if ($Command.Length -gt 400) { $Command = $Command.Substring(0, 400) + '...' }
    $waitUntil = [DateTime]::UtcNow.AddSeconds($WaitSeconds)
    $announced = $null
    while ($true) {
        $now = [DateTime]::UtcNow
        $record = [ordered]@{ token = [guid]::NewGuid().ToString('N'); owner = $Owner; branch = $git.branch; commit = $git.commit
            repo = $Repo; pid = $HolderPid; pidStart = $holder.StartTime.ToUniversalTime().Ticks; startedAt = $now.ToString('o')
            expectSeconds = $ExpectSeconds; deadline = $now.AddSeconds($ExpectSeconds).ToString('o'); holderChat = $HolderChat
            command = $Command; remindEverySeconds = $remindEvery; extensions = @() }
        $bytes = [Text.Encoding]::UTF8.GetBytes(($record | ConvertTo-Json -Compress))
        try {
            $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
            try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
            Write-TrioLockEvent $Store "acquired owner=$Owner branch=$($git.branch) commit=$($git.commit) pid=$HolderPid expect=${ExpectSeconds}s deadline=$($record.deadline) chat=$HolderChat"
            try { $null = Start-TrioLockWatch $Store } catch { Write-TrioLockEvent $Store "watch start failed: $($_.Exception.Message)" }
            return $record
        } catch [IO.IOException] {
            $current = Read-TrioLockFile $path
            if ($current -and !(Test-TrioHolderAlive $current)) {
                # Stale: move it aside, then check that what moved is the lock we judged.
                $aside = "$path.stale-$($record.token)"
                try { [IO.File]::Move($path, $aside) } catch [IO.IOException] { continue }
                $moved = Read-TrioLockFile $aside
                if ($moved.token -cne $current.token) {
                    try { [IO.File]::Move($aside, $path) } catch { Remove-Item -LiteralPath $aside -ErrorAction SilentlyContinue }
                    continue
                }
                Remove-Item -LiteralPath $aside -ErrorAction SilentlyContinue
                Write-TrioLockEvent $Store "reclaimed stale owner=$($current.owner) pid=$($current.pid) since=$($current.startedAt) by=$Owner"
                continue
            }
            if (!$current) { Start-Sleep -Milliseconds 50; continue }
            if ([DateTime]::UtcNow -ge $waitUntil) { throw "trio is held by $(Format-TrioLockHolder $current)." }
            # --wait: say once per holder (and when its deadline moves) whom we wait for, on stderr (stdout is the JSON result).
            if ($announced -cne "$($current.token) $($current.deadline)") {
                $announced = "$($current.token) $($current.deadline)"
                [Console]::Error.WriteLine("trio lock: waiting up to $(Format-TrioDuration ($waitUntil - [DateTime]::UtcNow).TotalSeconds) for $(Format-TrioLockHolder $current)")
            }
            Start-Sleep -Milliseconds 500
        }
    }
}

function Exit-TrioLock([string]$Store, [string]$Token) {
    $path = Get-TrioLockPath $Store
    $current = Read-TrioLockFile $path
    if (!$current -or $current.token -cne $Token) { return $false }
    $last = [ordered]@{ owner = $current.owner; branch = $current.branch; commit = $current.commit; repo = $current.repo
        startedAt = $current.startedAt; releasedAt = [DateTime]::UtcNow.ToString('o') }
    [IO.File]::WriteAllText((Join-Path $Store 'last-holder.json'), ($last | ConvertTo-Json -Compress))
    Remove-Item -LiteralPath $path -Force
    Remove-Item -LiteralPath (Join-Path $Store 'lock-remind.json') -ErrorAction SilentlyContinue
    Write-TrioLockEvent $Store "released owner=$($current.owner) held=$(Format-TrioDuration ([DateTime]::UtcNow - (ConvertTo-TrioUtc $current.startedAt)).TotalSeconds)"
    return $true
}

# A hot reload runs only under the lock (D051): inside `trio run` (token in H2T_TRIO_LOCK).
function Assert-TrioLock([string]$Store) {
    $lock = Read-TrioLockFile (Get-TrioLockPath $Store)
    if ($lock -and $env:H2T_TRIO_LOCK -and $lock.token -ceq $env:H2T_TRIO_LOCK -and (Test-TrioHolderAlive $lock)) { return $lock }
    if ($lock -and (Test-TrioHolderAlive $lock)) {
        throw "trio is held by $(Format-TrioLockHolder $lock); wait for it or use trio run --wait."
    }
    throw 'trio reload needs the lock: trio reload --owner <task> --expect <duration>, or inside trio run --owner <task> --expect <duration> --cmd "...".'
}

# True when $Token is the token of the current lock and its holder runs.
function Test-TrioLockToken([string]$Store, [string]$Token) {
    if (!$Token) { return $false }
    $lock = Read-TrioLockFile (Get-TrioLockPath $Store)
    return [bool]($lock -and $lock.token -ceq $Token -and (Test-TrioHolderAlive $lock))
}

# Atomic rewrite of a small JSON file (readers never see it half written).
function Write-TrioJsonFile([string]$Path, $Value) {
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Compress -Depth 5))
    if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temp, $Path, [NullString]::Value) } else { [IO.File]::Move($temp, $Path) }
}

# trio lock extend --owner <task> --by <duration>: only the holder (same owner,
# holder process alive) moves its deadline; the record and lock-events.txt keep each extension.
function Add-TrioLockTime([string]$Store, [string]$Owner, [int]$BySeconds, [DateTime]$Now = [DateTime]::UtcNow) {
    $path = Get-TrioLockPath $Store
    $lock = Read-TrioLockFile $path
    if (!$lock) { throw 'trio lock extend: the lock is free (nothing to extend).' }
    if ($lock.owner -cne $Owner) { throw "trio lock extend: trio is held by $(Format-TrioLockHolder $lock $Now), not $Owner; only the holder extends." }
    if (!(Test-TrioHolderAlive $lock)) { throw "trio lock extend: the holder process of $Owner (pid $($lock.pid)) is gone; the lock is stale." }
    $base = if ($lock.deadline) { ConvertTo-TrioUtc $lock.deadline } else { $Now }
    # Extending an overdue lock counts from now: --by is the time still needed.
    if ($base -lt $Now) { $base = $Now }
    $record = [ordered]@{}
    foreach ($p in $lock.PSObject.Properties) { $record[$p.Name] = $p.Value }
    $record.deadline = $base.AddSeconds($BySeconds).ToString('o')
    $record.extensions = @(@($lock.extensions | Where-Object { $_ }) + @([ordered]@{ at = $Now.ToString('o'); bySeconds = $BySeconds; deadline = $record.deadline }))
    $current = Read-TrioLockFile $path
    if (!$current -or $current.token -cne $lock.token) { throw 'trio lock extend: the lock changed hands meanwhile; nothing extended.' }
    Write-TrioJsonFile $path $record
    Write-TrioLockEvent $Store "extended owner=$Owner by=${BySeconds}s deadline=$($record.deadline) count=$($record.extensions.Count)"
    return [ordered]@{ owner = $Owner; extendedBySeconds = $BySeconds; deadline = $record.deadline; extensions = $record.extensions.Count }
}

# ------------------------------------------------------------- reminders ----

# The reminder text: held, expected, the command, how to extend or release.
function Format-TrioLockReminder($Lock, [DateTime]$Now, [int]$Count) {
    $t = Get-TrioLockTiming $Lock $Now
    $what = if ($Lock.command) { $Lock.command } else { '(not recorded)' }
    $ext = @($Lock.extensions | Where-Object { $_ }).Count
    return @(
        "[trio lock] Your hold of the shared trio as '$($Lock.owner)' is past its deadline (reminder $Count; the lock is NOT released automatically)."
        "- held: $(Format-TrioDuration $t.heldSeconds), expected $(Format-TrioDuration $Lock.expectSeconds)$(if ($ext) { " (+$ext extension(s))" }); overdue by $(Format-TrioDuration $t.overdueSeconds) (deadline $($Lock.deadline))"
        "- running: $what"
        "- branch $($Lock.branch) $($Lock.commit), holder pid $($Lock.pid), since $($Lock.startedAt)"
        "- still working: .\tools\h2t.ps1 trio lock extend --owner $($Lock.owner) --by <duration, e.g. 15m>"
        "- done or stuck: let the trio run end (it releases), or .\tools\h2t.ps1 trio release --owner $($Lock.owner)"
        "Next reminder in $(Format-TrioDuration $Lock.remindEverySeconds) unless extended or released."
    ) -join "`n"
}

# Due: past the deadline and nothing sent for this token yet, or the last
# reminder is older than the current deadline (extended since) or than the interval.
function Test-TrioLockReminderDue($Lock, $State, [DateTime]$Now) {
    if (!$Lock -or !$Lock.deadline) { return $false }
    $deadline = ConvertTo-TrioUtc $Lock.deadline
    if ($Now -lt $deadline) { return $false }
    if (!$State -or $State.token -cne $Lock.token -or !$State.lastAt) { return $true }
    $last = ConvertTo-TrioUtc $State.lastAt
    $every = if ($Lock.remindEverySeconds) { [int]$Lock.remindEverySeconds } else { 600 }
    return ($last -lt $deadline) -or (($Now - $last).TotalSeconds -ge $every)
}

# One check: at most one reminder for the current lock. $Send is { param($Chat, $Text) }
# (default Send-TrioLockReminder); $Now is injectable for tests. The state is written
# before sending: a failed send is retried at the next interval, never repeated at once.
function Invoke-TrioLockReminder([string]$Store, [DateTime]$Now = [DateTime]::UtcNow, [scriptblock]$Send = { param($Chat, $Text) Send-TrioLockReminder $Chat $Text }) {
    $lock = Read-TrioLockFile (Get-TrioLockPath $Store)
    if (!$lock -or !(Test-TrioHolderAlive $lock)) { return $null }  # free, or stale (the next taker reclaims it)
    $statePath = Join-Path $Store 'lock-remind.json'
    $state = Read-TrioLockFile $statePath
    if (!(Test-TrioLockReminderDue $lock $state $Now)) { return $null }
    $count = if ($state -and $state.token -ceq $lock.token) { [int]$state.count + 1 } else { 1 }
    Write-TrioJsonFile $statePath ([ordered]@{ token = $lock.token; owner = $lock.owner; count = $count; lastAt = $Now.ToString('o'); deadline = $lock.deadline })
    $t = Get-TrioLockTiming $lock $Now
    $text = Format-TrioLockReminder $lock $Now $count
    $outcome = 'no chat (holderChat empty)'
    if ($lock.holderChat) {
        try { $null = & $Send $lock.holderChat $text; $outcome = 'ok' } catch { $outcome = "error: $($_.Exception.Message)" }
    }
    Write-TrioLockEvent $Store "remind owner=$($lock.owner) chat=$($lock.holderChat) count=$count held=$($t.heldSeconds)s expect=$($lock.expectSeconds)s overdue=$($t.overdueSeconds)s sent=$outcome"
    return [ordered]@{ owner = $lock.owner; chat = $lock.holderChat; count = $count; overdueSeconds = $t.overdueSeconds; sent = $outcome; text = $text }
}

# Writes the reminder into the holder's agent-server chat (a card for its agent,
# steered into a running turn, starting one when idle), through the messages API:
# agent_chat send and agent_coop post refuse to write to the chat they run in, and
# the watcher runs with the environment of the taker, i.e. as the holder chat itself.
function Send-TrioLockReminder([string]$Chat, [string]$Text) {
    if (!$env:AGENT_SERVER_URL) { throw 'AGENT_SERVER_URL is not set (the watcher was not started from an agent-server chat)' }
    if ($Chat -cnotmatch '\A([A-Za-z0-9_-]{1,64})(?:@([A-Za-z0-9_.-]{1,64}))?\z') { throw "bad chat id $Chat" }
    $id = $Matches[1]
    $prefix = if ($Matches[2]) { "/n/$([Uri]::EscapeDataString($Matches[2]))" } else { '' }
    $body = [ordered]@{ text = $Text; notice = [ordered]@{ kind = 'relay'; who = 'trio lock watcher (tools/trio/lock-watch.ps1)' }; delivery = 'steer' } | ConvertTo-Json -Compress
    $headers = @{}
    if ($env:AGENT_SERVER_TOKEN) { $headers.Authorization = "Bearer $($env:AGENT_SERVER_TOKEN)" }
    $null = Invoke-RestMethod -Method Post -Uri "$($env:AGENT_SERVER_URL.TrimEnd('/'))$prefix/api/sessions/$id/messages" -Headers $headers `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 15
}

# The watcher process of this store (watch.pid: "<pid> <start ticks>").
function Get-TrioLockWatch([string]$Store) {
    $text = $null
    try { $text = [IO.File]::ReadAllText((Join-Path $Store 'watch.pid')) } catch { }
    if (!$text) { return [ordered]@{ running = $false; pid = $null } }
    $id, $ticks = $text.Trim() -split ' '
    $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    $alive = [bool]($process -and $process.StartTime.ToUniversalTime().Ticks -eq [long]$ticks)
    return [ordered]@{ running = $alive; pid = [int]$id }
}

# Starts the lock watcher unless it runs (trio start/recover and every take call
# this). It runs from a snapshot under <store>\watch (a worktree may be removed)
# and inherits this process' environment (AGENT_SERVER_URL/TOKEN for sending).
# One per store: lock-watch.ps1 holds a named mutex. H2T_TRIO_NO_WATCH=1 starts none.
function Start-TrioLockWatch([string]$Store) {
    if ($env:H2T_TRIO_NO_WATCH -ceq '1') { return [ordered]@{ running = $false; state = 'disabled (H2T_TRIO_NO_WATCH)' } }
    $watch = Get-TrioLockWatch $Store
    $dir = Join-Path $Store 'watch'
    $source = if ($script:TrioLockSource) { $script:TrioLockSource } else { $PSScriptRoot }
    $files = @('lock.ps1', 'lock-watch.ps1', 'pool.ps1') | Where-Object { Test-Path -LiteralPath (Join-Path $source $_) }
    if ($watch.running) {
        # A watcher from an older snapshot (e.g. without pool.ps1) is replaced by this one.
        $outdated = @($files | Where-Object { !(Test-Path -LiteralPath (Join-Path $dir $_)) -or
            (Get-FileHash -LiteralPath (Join-Path $dir $_)).Hash -ne (Get-FileHash -LiteralPath (Join-Path $source $_)).Hash })
        if (!$outdated.Count) { $watch.state = 'reused'; return $watch }
        Stop-Process -Id $watch.pid -Force -ErrorAction SilentlyContinue
        Wait-Process -Id $watch.pid -Timeout 10 -ErrorAction SilentlyContinue
        Write-TrioLockEvent $Store "watch pid=$($watch.pid) replaced (outdated: $($outdated -join ','))"
    }
    $dir = [IO.Directory]::CreateDirectory($dir).FullName
    foreach ($file in $files) {
        try { Copy-Item -LiteralPath (Join-Path $source $file) -Destination $dir -Force } catch { }  # a running watcher's copy is in use: keep it
    }
    $process = Start-Process -FilePath powershell.exe -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$dir\lock-watch.ps1`"", '-Store', "`"$Store`"")
    return [ordered]@{ running = $true; pid = $process.Id; state = 'started' }
}
