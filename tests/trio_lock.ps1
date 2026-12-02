# Offline test of the resident trio lock (tools/trio/lock.ps1, D051; time limit,
# extend and reminders with an injected clock and sender) and the
# trio package roles (tools/dual/plugin.ps1, D048). No game: H2T_TRIO_FAKE_GAME=1
# turns the reload into a timed no-op and trio run into take/command/release.
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
$h2t = "$repo\tools\h2t.ps1"
$failures = New-Object Collections.Generic.List[string]
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else { Write-Output "FAIL $What"; $failures.Add($What) }
}

$store = Join-Path ([IO.Path]::GetTempPath()) ("h2t-trio-lock-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $store
$env:H2T_TRIO_ROOT = $store
$env:H2T_TRIO_FAKE_GAME = '1'
$env:H2T_TRIO_FAKE_RELOAD_MS = '2500'
$env:H2T_TRIO_NO_WATCH = '1'  # no watcher process (its reminders are tested in-process below)
$env:H2T_TRIO_REMIND_EVERY = ''
$savedSession = $env:AGENT_SERVER_SESSION
. "$repo/tools/trio/lock.ps1"

function Start-Trio([string[]]$Arguments, [string]$Tag) {
    $out = "$store\$Tag.out"
    $process = Start-Process -FilePath powershell.exe -PassThru -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError "$out.err" `
        -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$h2t`"", 'trio') + @($Arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }))
    $null = $process.Handle  # keeps the exit code readable after the exit (Process.ExitCode)
    return $process
}
function Invoke-Trio([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'  # the refusals arrive on stderr
    $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }
    # Error records wrap at the console width: compare on collapsed whitespace.
    return [pscustomobject]@{ code = $LASTEXITCODE; text = (($output -join ' ') -replace '\s+', ' ') }
}
function Wait-Lock([string]$Owner, [int]$Seconds = 20) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $lock = Read-TrioLockFile (Get-TrioLockPath $store)
        if ($lock -and $lock.owner -ceq $Owner) { return $lock }
        Start-Sleep -Milliseconds 100
    }
}

try {
    # 1. Two concurrent reloads: exactly one takes the lock.
    $a = Start-Trio @('reload', '--owner', 'taskA', '--expect', '10m') 'a'
    $b = Start-Trio @('reload', '--owner', 'taskB', '--expect', '10m') 'b'
    $a.WaitForExit(); $b.WaitForExit()
    $codes = @($a.ExitCode, $b.ExitCode) | Sort-Object
    Check ($codes[0] -eq 0 -and $codes[1] -ne 0) "concurrent reloads: one wins, one is refused (codes $($a.ExitCode), $($b.ExitCode))"
    $loser = if ($a.ExitCode -ne 0) { 'a' } else { 'b' }
    Check (((Get-Content -Raw "$store\$loser.out.err") -replace '\s+', ' ') -match 'trio is held by task') 'the refused reload names the holder'
    $reloads = @(Get-Content "$store\fake-steps.txt" | Where-Object { $_ -like 'reload *' }).Count
    Check ($reloads -eq 1) "only one reload ran ($reloads)"
    $winner = if ($a.ExitCode -eq 0) { 'taskA' } else { 'taskB' }
    $state = Get-TrioLockState $store
    Check ($state.held -and $state.owner -ceq $winner) "status shows the holder $winner (held=$($state.held) owner=$($state.owner))"
    $r = Invoke-Trio @('reload')
    Check ($r.code -ne 0 -and $r.text -match 'needs the lock|held by') 'a reload without --owner is refused'
    $r = Invoke-Trio @('release', '--owner', 'nobody')
    Check ($r.code -ne 0) 'release by another owner is refused'
    $r = Invoke-Trio @('release', '--owner', $winner)
    Check ($r.code -eq 0 -and !(Test-Path "$store\lock.json")) 'release by the holder frees the lock'
    Check ((Get-TrioLockState $store).lastHolder.owner -ceq $winner) 'last holder recorded'

    # 2. A stale lock (holder process gone) is reclaimed and recorded.
    $dead = Start-Process -FilePath powershell.exe -ArgumentList '-NoProfile', '-Command', 'exit 0' -PassThru -WindowStyle Hidden
    $dead.WaitForExit()
    $stale = [ordered]@{ token = 'stale'; owner = 'ghost'; branch = 'x'; commit = 'y'; repo = $null; pid = $dead.Id
        pidStart = $dead.StartTime.ToUniversalTime().Ticks; startedAt = [DateTime]::UtcNow.AddMinutes(-5).ToString('o') }
    [IO.File]::WriteAllText("$store\lock.json", ($stale | ConvertTo-Json -Compress))
    Check ((Get-TrioLockState $store).stale) 'status reports the dead holder as stale'
    $env:H2T_TRIO_FAKE_RELOAD_MS = '0'
    $r = Invoke-Trio @('reload', '--owner', 'taskC', '--expect', '10m')
    Check ($r.code -eq 0) "reload reclaims the stale lock ($($r.text))"
    Check ((Get-Content -Raw "$store\lock-events.txt") -match 'reclaimed stale owner=ghost') 'reclaim recorded in lock-events.txt'
    $null = Invoke-Trio @('release', '--owner', 'taskC')

    # 3. trio run releases on a failing or throwing command.
    foreach ($case in @(@('exit 3', 3), @("throw 'boom'", 1))) {
        $r = Invoke-Trio @('run', '--owner', 'taskD', '--expect', '10m', '--cmd', $case[0])
        $json = ($r.text -split "`n" | Where-Object { $_ -notmatch '^\s*boom|At line|CategoryInfo|FullyQualified|^\s*\+' }) -join "`n"
        Check (!(Test-Path "$store\lock.json")) "run '$($case[0])': lock released"
        Check ($r.code -eq $case[1] -and $r.text -match "`"exitCode`":\s+$($case[1])") "run '$($case[0])': exit code $($case[1]) reported"
    }
    # Two concurrent runs: one runs, the other is refused at once (--wait 0).
    $long = Start-Trio @('run', '--owner', 'taskE', '--expect', '10m', '--cmd', 'Start-Sleep -Seconds 4') 'e'
    $held = Wait-Lock 'taskE'
    Check ([bool]$held) 'run takes the lock'
    $r = Invoke-Trio @('run', '--owner', 'taskF', '--expect', '10m', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -match 'held by taskE') "a second run is refused while the first holds ($($r.code) $($r.text))"
    $long.WaitForExit()
    Check (!(Test-Path "$store\lock.json")) 'the first run released at its end'
    # --wait: the second run waits for the first.
    $long = Start-Trio @('run', '--owner', 'taskG', '--expect', '10m', '--cmd', 'Start-Sleep -Seconds 2') 'g'
    $null = Wait-Lock 'taskG'
    $r = Invoke-Trio @('run', '--owner', 'taskH', '--expect', '10m', '--wait', '30', '--cmd', 'exit 0')
    Check ($r.code -eq 0) 'run --wait takes the lock after the holder releases'
    $long.WaitForExit()
    # A killed run leaves a stale lock that the next taker reclaims.
    $killed = Start-Trio @('run', '--owner', 'taskK', '--expect', '10m', '--cmd', 'Start-Sleep -Seconds 60') 'k'
    $lock = Wait-Lock 'taskK'
    Check ([int]$lock.pid -eq $killed.Id) 'the run process is the recorded holder'
    & taskkill.exe /PID $killed.Id /T /F | Out-Null
    $null = $killed.WaitForExit(10000)
    $r = Invoke-Trio @('reload', '--owner', 'taskL', '--expect', '10m')
    Check ($r.code -eq 0 -and (Get-Content -Raw "$store\lock-events.txt") -match 'reclaimed stale owner=taskK') 'a killed run is reclaimed by the next reload'
    $null = Invoke-Trio @('release', '--owner', 'taskL')

    # 5. Time limit: --expect, deadline, extend, reminders (injected clock and sender, no waiting).
    $r = Invoke-Trio @('run', '--owner', 'taskN', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -match '--expect <duration>' -and !(Test-Path "$store\lock.json")) "run without --expect is refused with the usage ($($r.text))"
    $r = Invoke-Trio @('reload', '--owner', 'taskN')
    Check ($r.code -ne 0 -and $r.text -match '--expect' -and !(Test-Path "$store\lock.json")) 'reload --owner without --expect is refused'
    $r = Invoke-Trio @('run', '--owner', 'taskN', '--expect', '5s', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -match 'outside 10 s') 'an --expect under 10 s is refused'
    $parsed = @('20s', '15m', '1h30m', '90', '1h5m10s') | ForEach-Object { ConvertFrom-TrioDuration $_ }
    Check (($parsed -join ',') -ceq '20,900,5400,90,3910') "durations parse ($($parsed -join ','))"
    $bad = 0; foreach ($t in 'abc', '', '15x', '13h') { try { $null = ConvertFrom-TrioDuration $t } catch { $bad++ } }
    Check ($bad -eq 4) "bad durations refused ($bad/4)"

    $env:AGENT_SERVER_SESSION = 'chatT'
    $r = Invoke-Trio @('reload', '--owner', 'taskT', '--expect', '15m')
    $lock = Read-TrioLockFile "$store\lock.json"
    $span = ((ConvertTo-TrioUtc $lock.deadline) - (ConvertTo-TrioUtc $lock.startedAt)).TotalSeconds
    Check ($r.code -eq 0 -and $lock.expectSeconds -eq 900 -and $span -eq 900 -and $lock.holderChat -ceq 'chatT' -and $lock.remindEverySeconds -eq 600 -and $lock.command -match 'trio reload --owner') `
        "deadline = start + expect (expect=$($lock.expectSeconds) span=$span chat=$($lock.holderChat) every=$($lock.remindEverySeconds))"
    Check ([int]$lock.pid -eq $PID) 'the reload --owner holder is the calling process (this test)'
    $deadline = ConvertTo-TrioUtc $lock.deadline

    # Extend: only the holder.
    $r = Invoke-Trio @('lock', 'extend', '--owner', 'intruder', '--by', '5m')
    Check ($r.code -ne 0 -and $r.text -match 'only the holder extends' -and (Read-TrioLockFile "$store\lock.json").deadline -ceq $lock.deadline) 'extend by another owner is refused, deadline unchanged'
    $r = Invoke-Trio @('lock', 'extend', '--owner', 'taskT')
    Check ($r.code -ne 0 -and $r.text -match 'Use trio lock') 'extend without --by is refused'
    $r = Invoke-Trio @('lock', 'extend', '--owner', 'taskT', '--by', '5m')
    $after = Read-TrioLockFile "$store\lock.json"
    $moved = ((ConvertTo-TrioUtc $after.deadline) - $deadline).TotalSeconds
    Check ($r.code -eq 0 -and $moved -eq 300 -and @($after.extensions).Count -eq 1 -and $after.token -ceq $lock.token) "extend by the holder moves the deadline +300 s (moved=$moved extensions=$(@($after.extensions).Count))"
    Check ((Get-Content -Raw "$store\lock-events.txt") -match 'extended owner=taskT by=300s') 'extension recorded in lock-events.txt'
    $deadline = ConvertTo-TrioUtc $after.deadline

    # Reminders: none before the deadline, exactly one at it, the next after the interval.
    $outbox = New-Object Collections.Generic.List[object]
    $send = { param($Chat, $Text) $outbox.Add([pscustomobject]@{ chat = $Chat; text = $Text }) }
    $null = Invoke-TrioLockReminder $store $deadline.AddSeconds(-1) $send
    Check ($outbox.Count -eq 0) 'no reminder before the deadline'
    $first = Invoke-TrioLockReminder $store $deadline.AddSeconds(1) $send
    Check ($outbox.Count -eq 1 -and $outbox[0].chat -ceq 'chatT' -and $first.count -eq 1 -and $first.sent -ceq 'ok') "one reminder at the deadline to the holder chat ($($outbox.Count) $($first.sent))"
    $text = $outbox[0].text
    Check ($text -match "as 'taskT'" -and $text -match 'held: ' -and $text -match 'expected 15m00s' -and $text -match 'running: trio reload --owner' -and
        $text -match 'trio lock extend --owner taskT' -and $text -match 'trio release --owner taskT' -and $text -match 'NOT released') "reminder names hold, expectation, command, extend and release"
    foreach ($s in 2, 30, 300, 599) { $null = Invoke-TrioLockReminder $store $deadline.AddSeconds(1 + $s) $send }
    Check ($outbox.Count -eq 1) "no repeat within the interval ($($outbox.Count))"
    $state = Get-TrioLockState $store $deadline.AddSeconds(150)
    Check ($state.held -and $state.overdue -and $state.overdueMinutes -eq 2 -and $state.due -match 'OVERDUE by 2 min' -and $state.reminders.count -eq 1 -and (Test-Path "$store\lock.json")) `
        "status: overdue 2 min, reminded once, lock kept ($($state.due))"
    $second = Invoke-TrioLockReminder $store $deadline.AddSeconds(601) $send
    Check ($outbox.Count -eq 2 -and $second.count -eq 2) "the next reminder after the interval ($($outbox.Count))"
    $null = Invoke-TrioLockReminder $store $deadline.AddSeconds(700) $send
    Check ($outbox.Count -eq 2) 'none again right after'
    # Extending an overdue lock counts from now; the reminder comes again at the new deadline.
    $ext = Add-TrioLockTime $store 'taskT' 1800 $deadline.AddSeconds(700)
    $newDeadline = ConvertTo-TrioUtc $ext.deadline
    Check (($newDeadline - $deadline).TotalSeconds -eq 2500) 'an overdue extend counts from now'
    $null = Invoke-TrioLockReminder $store $deadline.AddSeconds(800) $send
    Check ($outbox.Count -eq 2 -and !(Get-TrioLockState $store $deadline.AddSeconds(800)).overdue) 'no reminder (and not overdue) after the extension'
    $third = Invoke-TrioLockReminder $store $newDeadline.AddSeconds(1) $send
    Check ($outbox.Count -eq 3 -and $third.count -eq 3 -and $outbox[2].text -match '\+2 extension') 'reminded at the extended deadline'
    # A failed send is recorded and not retried at once.
    $failed = Invoke-TrioLockReminder $store $newDeadline.AddSeconds(700) { param($Chat, $Text) throw 'server down' }
    $again = Invoke-TrioLockReminder $store $newDeadline.AddSeconds(710) $send
    Check ($failed.sent -match 'error: server down' -and !$again -and $outbox.Count -eq 3) 'a failed send is logged, not repeated at once'
    $events = @(Get-Content "$store\lock-events.txt" | Where-Object { $_ -match 'remind owner=taskT chat=chatT' })
    Check ($events.Count -eq 4) "each reminder recorded in lock-events.txt ($($events.Count))"
    # Release: no more reminders.
    $r = Invoke-Trio @('release', '--owner', 'taskT')
    $null = Invoke-TrioLockReminder $store $newDeadline.AddSeconds(5000) $send
    Check ($r.code -eq 0 -and $outbox.Count -eq 3 -and !(Test-Path "$store\lock-remind.json")) 'no reminder after release'

    # No holder chat: nothing sent, the event says so.
    $env:AGENT_SERVER_SESSION = ''
    $r = Invoke-Trio @('reload', '--owner', 'taskU', '--expect', '10s')
    $lock = Read-TrioLockFile "$store\lock.json"
    $none = Invoke-TrioLockReminder $store (ConvertTo-TrioUtc $lock.deadline).AddSeconds(1) $send
    Check (!$lock.holderChat -and $none.sent -match 'no chat' -and $outbox.Count -eq 3) 'no holder chat: no send, recorded'
    # --wait names the holder, its deadline and whether it is overdue; the refusal too.
    $r = Invoke-Trio @('run', '--owner', 'taskV', '--expect', '1m', '--wait', '2', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -match 'waiting up to' -and $r.text -match 'held by taskU' -and $r.text -match 'deadline \S+' -and $r.text -match '(OVERDUE|left)') "--wait shows holder, deadline, overdue ($($r.text))"
    $null = Invoke-Trio @('release', '--owner', 'taskU')
    $env:AGENT_SERVER_SESSION = $savedSession

    # A stale lock past its deadline is not reminded, and is reclaimed as before.
    $dead = Start-Process -FilePath powershell.exe -ArgumentList '-NoProfile', '-Command', 'exit 0' -PassThru -WindowStyle Hidden
    $dead.WaitForExit()
    $stale = [ordered]@{ token = 'stale2'; owner = 'ghost2'; branch = 'x'; commit = 'y'; repo = $null; pid = $dead.Id; pidStart = $dead.StartTime.ToUniversalTime().Ticks
        startedAt = [DateTime]::UtcNow.AddHours(-1).ToString('o'); expectSeconds = 60; deadline = [DateTime]::UtcNow.AddMinutes(-59).ToString('o'); holderChat = 'chatG'; remindEverySeconds = 600 }
    [IO.File]::WriteAllText("$store\lock.json", ($stale | ConvertTo-Json -Compress))
    Check (!(Invoke-TrioLockReminder $store ([DateTime]::UtcNow) $send) -and $outbox.Count -eq 3) 'a stale lock is not reminded'
    $r = Invoke-Trio @('reload', '--owner', 'taskW', '--expect', '1m')
    Check ($r.code -eq 0 -and (Get-Content -Raw "$store\lock-events.txt") -match 'reclaimed stale owner=ghost2') 'the stale overdue lock is reclaimed'
    $null = Invoke-Trio @('release', '--owner', 'taskW')

    # The watcher: one per store (the second exits), it never releases a lock.
    $env:H2T_TRIO_NO_WATCH = ''
    $w1 = Start-TrioLockWatch $store
    $deadlineW = [DateTime]::UtcNow.AddSeconds(15)
    while ([DateTime]::UtcNow -lt $deadlineW -and !(Get-TrioLockWatch $store).running) { Start-Sleep -Milliseconds 100 }
    Remove-Item -LiteralPath "$store\watch.pid" -ErrorAction SilentlyContinue
    $w2 = Start-TrioLockWatch $store
    $p2 = Get-Process -Id $w2.pid -ErrorAction SilentlyContinue
    if ($p2) { $null = $p2.WaitForExit(15000) }
    $alive1 = [bool](Get-Process -Id $w1.pid -ErrorAction SilentlyContinue)
    Check ($w1.state -ceq 'started' -and $alive1 -and (!$p2 -or $p2.HasExited)) "a second watcher of the same store exits (first $($w1.pid) alive=$alive1)"
    Stop-Process -Id $w1.pid -Force -ErrorAction SilentlyContinue
    $env:H2T_TRIO_NO_WATCH = '1'

    # 4. Package roles (D048): server serve, guests play (always a guest view), one relay port each.
    . "$repo/tools/dual/plugin.ps1"
    $configs = @{}
    foreach ($name in 'server', 'guest1', 'guest2') {
        $files = Get-DualPluginFiles $repo $name 27780 $true 'test'
        $configs[$name] = [Text.Encoding]::UTF8.GetString($files['config.lua'])
        if ($name -ceq 'server') { Check ($files.Contains('dual_god.lua') -and $files.Contains('dual_reset.lua') -and $files.Contains('dual_state.lua') -and $files.Contains('dual_persist.lua')) "$name gets the authority helpers" }
        else { Check (!$files.Contains('dual_god.lua') -and !$files.Contains('dual_state.lua') -and !$files.Contains('dual_persist.lua')) "$name has no authority helpers" }
    }
    Check ($configs.server -match 'config.exitVoteSeconds = 1\n' -and $configs.guest1 -notmatch 'config.exitVoteSeconds = ') 'server: test exit vote 1 s'
    $over = [Text.Encoding]::UTF8.GetString((Get-DualPluginFiles $repo 'server' 27780 $true 'test' ([ordered]@{ exitVoteSeconds = 2.5; roomSyncTimeout = 7 }))['config.lua'])
    Check ($over -match 'config.exitVoteSeconds = 2.5\n' -and $over -match 'config.roomSyncTimeout = 7\n') 'server: config overrides (trio config set)'
    Check ($configs.server -match 'config.role = "serve"\n' -and $configs.server -match 'allowWatch = true' -and $configs.server -match 'playerPort = 27780') 'server: serve, allowWatch, 27780'
    Check ($configs.guest1 -match 'role = "play"' -and $configs.guest1 -match 'playerName = "Guest1"' -and $configs.guest1 -match 'playerPort = 27781' -and $configs.guest1 -notmatch 'guestView') 'guest1: play, Guest1, relay 27781 (every play client is a guest view)'
    Check ($configs.guest2 -match 'playerName = "Guest2"' -and $configs.guest2 -match 'playerPort = 27782' -and $configs.guest2 -notmatch 'guestView') 'guest2: Guest2, relay 27782'
    Check ($configs.server -match 'config.testPackage = true' -and $configs.guest1 -match 'config.testPackage = true' -and $configs.guest1 -match 'config.diagnostics = true') 'test package and diagnostics on (D029; the release has neither)'
    # No authority that is also a seat (D060-5, P3): the dual roles are gone.
    $gone = $false
    try { $null = Get-DualPluginFiles $repo 'authority' 27780 $true 'test' } catch { $gone = $true }
    Check $gone 'no serve+play authority role (dual topology removed)'
    . "$repo/tools/trio/trio.ps1"
    $tiles = Get-TrioLayout
    $x, $y, $w, $h = [H2TDualWindow]::WorkArea() -split ' ' | ForEach-Object { [int]$_ }
    $inside = $true
    foreach ($t in $tiles.Values) { if ($t.X -lt $x -or $t.Y -lt $y -or $t.X + $t.Width -gt $x + $w -or $t.Y + $t.Height -gt $y + $h) { $inside = $false } }
    $g1 = $tiles.guest1; $g2 = $tiles.guest2; $sv = $tiles.server
    $overlap = ($g1.X + $g1.Width -gt $g2.X) -or ($sv.Y -lt $g1.Y + $g1.Height)
    Check ($inside -and !$overlap) "three tiles inside the work area without overlap ($($tiles | ConvertTo-Json -Compress))"
} finally {
    Get-Process powershell -ErrorAction SilentlyContinue | Where-Object { $_.Id -in @($a.Id, $b.Id, $long.Id, $killed.Id) } | Stop-Process -Force -ErrorAction SilentlyContinue
    $env:AGENT_SERVER_SESSION = $savedSession
    $w = Get-TrioLockWatch $store
    if ($w.pid -and $w.running) { Stop-Process -Id $w.pid -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $store -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "FAILED $($failures.Count)"; exit 1 }
Write-Output 'PASS trio_lock'
