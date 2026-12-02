# Test-only: the trio lock watcher (lock.ps1, docs/trio.md). One per store
# (a named mutex; a second copy exits at once). Every PollSeconds it checks
# the lock and sends at most one due reminder to the holder chat
# (Invoke-TrioLockReminder: at the deadline, then every remindEverySeconds;
# lock-remind.json makes a restarted watcher continue without repeating).
# It never releases a lock. Started by trio start/recover and by every take
# (Start-TrioLockWatch), from a snapshot under <store>\watch.
param([Parameter(Mandatory = $true)][string]$Store, [int]$PollSeconds = 10)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lock.ps1"
# The pool (pool.ps1, D082): the main store's watcher also samples the resources
# every 30 s and stops idle extra sets while a resource stays over 60 %.
$poolLoaded = $false
if (Test-Path -LiteralPath "$PSScriptRoot/pool.ps1") { . "$PSScriptRoot/pool.ps1"; $poolLoaded = $true }
$isMain = $poolLoaded -and [string]::Equals($Store.TrimEnd('\', '/'), (Get-TrioPoolBase), [StringComparison]::OrdinalIgnoreCase)
$nextPool = [DateTime]::MinValue

$name = 'Local\H2T-TrioLockWatch-' + ($Store.ToLowerInvariant().TrimEnd('\', '/') -replace '[\\/:]', '_')
$mutex = New-Object Threading.Mutex($false, $name)
$owned = $false
try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
if (!$owned) { exit 0 }
$me = Get-Process -Id $PID
[IO.File]::WriteAllText((Join-Path $Store 'watch.pid'), "$PID $($me.StartTime.ToUniversalTime().Ticks)")
Write-TrioLockEvent $Store "watch started pid=$PID poll=${PollSeconds}s"
$lastError = $null
while ($true) {
    try {
        $null = Invoke-TrioLockReminder $Store
        if ($isMain -and [DateTime]::UtcNow -ge $nextPool) { $nextPool = [DateTime]::UtcNow.AddSeconds(30); $null = Invoke-TrioPoolTick }
        $lastError = $null
    }
    catch {
        # The same error every poll is written once.
        if ($_.Exception.Message -cne $lastError) { Write-TrioLockEvent $Store "watch error: $($_.Exception.Message)" }
        $lastError = $_.Exception.Message
    }
    Start-Sleep -Seconds $PollSeconds
}
