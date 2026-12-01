# Offline test of the resident trio lock (tools/trio/lock.ps1, D051) and the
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
    $a = Start-Trio @('reload', '--owner', 'taskA') 'a'
    $b = Start-Trio @('reload', '--owner', 'taskB') 'b'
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
    $r = Invoke-Trio @('reload', '--owner', 'taskC')
    Check ($r.code -eq 0) "reload reclaims the stale lock ($($r.text))"
    Check ((Get-Content -Raw "$store\lock-events.txt") -match 'reclaimed stale owner=ghost') 'reclaim recorded in lock-events.txt'
    $null = Invoke-Trio @('release', '--owner', 'taskC')

    # 3. trio run releases on a failing or throwing command.
    foreach ($case in @(@('exit 3', 3), @("throw 'boom'", 1))) {
        $r = Invoke-Trio @('run', '--owner', 'taskD', '--cmd', $case[0])
        $json = ($r.text -split "`n" | Where-Object { $_ -notmatch '^\s*boom|At line|CategoryInfo|FullyQualified|^\s*\+' }) -join "`n"
        Check (!(Test-Path "$store\lock.json")) "run '$($case[0])': lock released"
        Check ($r.code -eq $case[1] -and $r.text -match "`"exitCode`":\s+$($case[1])") "run '$($case[0])': exit code $($case[1]) reported"
    }
    # Two concurrent runs: one runs, the other is refused at once (--wait 0).
    $long = Start-Trio @('run', '--owner', 'taskE', '--cmd', 'Start-Sleep -Seconds 4') 'e'
    $held = Wait-Lock 'taskE'
    Check ([bool]$held) 'run takes the lock'
    $r = Invoke-Trio @('run', '--owner', 'taskF', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -match 'held by taskE') "a second run is refused while the first holds ($($r.code) $($r.text))"
    $long.WaitForExit()
    Check (!(Test-Path "$store\lock.json")) 'the first run released at its end'
    # --wait: the second run waits for the first.
    $long = Start-Trio @('run', '--owner', 'taskG', '--cmd', 'Start-Sleep -Seconds 2') 'g'
    $null = Wait-Lock 'taskG'
    $r = Invoke-Trio @('run', '--owner', 'taskH', '--wait', '30', '--cmd', 'exit 0')
    Check ($r.code -eq 0) 'run --wait takes the lock after the holder releases'
    $long.WaitForExit()
    # A killed run leaves a stale lock that the next taker reclaims.
    $killed = Start-Trio @('run', '--owner', 'taskK', '--cmd', 'Start-Sleep -Seconds 60') 'k'
    $lock = Wait-Lock 'taskK'
    Check ([int]$lock.pid -eq $killed.Id) 'the run process is the recorded holder'
    & taskkill.exe /PID $killed.Id /T /F | Out-Null
    $null = $killed.WaitForExit(10000)
    $r = Invoke-Trio @('reload', '--owner', 'taskL')
    Check ($r.code -eq 0 -and (Get-Content -Raw "$store\lock-events.txt") -match 'reclaimed stale owner=taskK') 'a killed run is reclaimed by the next reload'
    $null = Invoke-Trio @('release', '--owner', 'taskL')

    # 4. Package roles (D048): server serve, guests play + guest view, one relay port each.
    . "$repo/tools/dual/plugin.ps1"
    $configs = @{}
    foreach ($name in 'server', 'guest1', 'guest2', 'authority', 'guest') {
        $files = Get-DualPluginFiles $repo $name 27780 $true 'test'
        $configs[$name] = [Text.Encoding]::UTF8.GetString($files['config.lua'])
        if ($name -cin 'server', 'authority') { Check ($files.Contains('dual_god.lua') -and $files.Contains('dual_reset.lua')) "$name gets the authority helpers" }
        else { Check (!$files.Contains('dual_god.lua')) "$name has no authority helpers" }
    }
    Check ($configs.server -match 'config.exitVoteSeconds = 1\n' -and $configs.guest1 -notmatch 'config.exitVoteSeconds = ') 'server: test exit vote 1 s'
    $over = [Text.Encoding]::UTF8.GetString((Get-DualPluginFiles $repo 'server' 27780 $true 'test' ([ordered]@{ exitVoteSeconds = 2.5; roomSyncTimeout = 7 }))['config.lua'])
    Check ($over -match 'config.exitVoteSeconds = 2.5\n' -and $over -match 'config.roomSyncTimeout = 7\n') 'server: config overrides (trio config set)'
    Check ($configs.server -match 'config.role = "serve"\n' -and $configs.server -match 'allowWatch = true' -and $configs.server -match 'playerPort = 27780') 'server: serve, allowWatch, 27780'
    Check ($configs.guest1 -match 'role = "play"' -and $configs.guest1 -match 'playerName = "Guest1"' -and $configs.guest1 -match 'playerPort = 27781' -and $configs.guest1 -match 'guestView = true') 'guest1: play, Guest1, relay 27781, guest view'
    Check ($configs.guest2 -match 'playerName = "Guest2"' -and $configs.guest2 -match 'playerPort = 27782' -and $configs.guest2 -match 'guestView = true') 'guest2: Guest2, relay 27782, guest view'
    Check ($configs.authority -match 'role = "serve\+play"' -and $configs.guest -match 'playerPort = 27781') 'dual roles unchanged'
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
    Remove-Item -LiteralPath $store -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "FAILED $($failures.Count)"; exit 1 }
Write-Output 'PASS trio_lock'
