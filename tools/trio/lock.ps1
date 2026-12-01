# Test-only: the one lock of the shared resident trio (D051, docs/trio.md).
# A file lock: <store>\lock.json, created with CreateNew (atomic on NTFS).
# It records owner, branch, commit, checkout, the holder PID with its start
# time and the start of the hold. `trio run` holds it for its child command,
# which gets the token in H2T_TRIO_LOCK; trio reload compares that token with
# the lock file (only a hot reload needs the lock, D051). A lock whose
# holder process is gone (or a different process under the same PID) is
# stale and the next acquirer reclaims it; lock-events.txt records it.
# Dot-source this file.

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

function Get-TrioLockState([string]$Store) {
    $lock = Read-TrioLockFile (Get-TrioLockPath $Store)
    $last = Read-TrioLockFile (Join-Path $Store 'last-holder.json')
    if (!$lock) { return [ordered]@{ held = $false; lastHolder = $last } }
    $alive = Test-TrioHolderAlive $lock
    $held = [int]([DateTime]::UtcNow - [DateTime]::Parse($lock.startedAt).ToUniversalTime()).TotalSeconds
    return [ordered]@{ held = $alive; stale = !$alive; owner = $lock.owner; branch = $lock.branch; commit = $lock.commit
        repo = $lock.repo; pid = $lock.pid; startedAt = $lock.startedAt; heldSeconds = $held; lastHolder = $last }
}

function Get-TrioGitFacts([string]$Repo) {
    $branch = (& git -C $Repo rev-parse --abbrev-ref HEAD 2>$null)
    $commit = (& git -C $Repo rev-parse --short HEAD 2>$null)
    $dirty = (& git -C $Repo status --porcelain -- src tools 2>$null)
    return [ordered]@{ branch = if ($branch) { "$branch" } else { 'unknown' }; commit = if ($commit) { "$commit$(if ($dirty) { '+dirty' })" } else { 'unknown' } }
}

# Takes the lock for process $HolderPid (default: this process). Waits up to
# $WaitSeconds (0: fail at once). Returns the lock record (with its token).
function Enter-TrioLock([string]$Store, [string]$Owner, [int]$WaitSeconds = 0, [int]$HolderPid = $PID, [string]$Repo) {
    if ($Owner -cnotmatch '\A[A-Za-z0-9_.:-]{1,64}\z') { throw 'owner: 1-64 letters, digits, _ . : -' }
    $null = [IO.Directory]::CreateDirectory($Store)
    $path = Get-TrioLockPath $Store
    $holder = Get-Process -Id $HolderPid
    $git = if ($Repo) { Get-TrioGitFacts $Repo } else { [ordered]@{ branch = 'unknown'; commit = 'unknown' } }
    $deadline = [DateTime]::UtcNow.AddSeconds($WaitSeconds)
    while ($true) {
        $record = [ordered]@{ token = [guid]::NewGuid().ToString('N'); owner = $Owner; branch = $git.branch; commit = $git.commit
            repo = $Repo; pid = $HolderPid; pidStart = $holder.StartTime.ToUniversalTime().Ticks; startedAt = [DateTime]::UtcNow.ToString('o') }
        $bytes = [Text.Encoding]::UTF8.GetBytes(($record | ConvertTo-Json -Compress))
        try {
            $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
            try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
            Write-TrioLockEvent $Store "acquired owner=$Owner branch=$($git.branch) commit=$($git.commit) pid=$HolderPid"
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
            if ([DateTime]::UtcNow -ge $deadline) {
                throw "trio is held by $($current.owner) (branch $($current.branch) $($current.commit), pid $($current.pid), since $($current.startedAt))."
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
    Write-TrioLockEvent $Store "released owner=$($current.owner)"
    return $true
}

# A hot reload runs only under the lock (D051): inside `trio run` (token in H2T_TRIO_LOCK).
function Assert-TrioLock([string]$Store) {
    $lock = Read-TrioLockFile (Get-TrioLockPath $Store)
    if ($lock -and $env:H2T_TRIO_LOCK -and $lock.token -ceq $env:H2T_TRIO_LOCK -and (Test-TrioHolderAlive $lock)) { return $lock }
    if ($lock -and (Test-TrioHolderAlive $lock)) {
        throw "trio is held by $($lock.owner) (branch $($lock.branch) $($lock.commit), since $($lock.startedAt)); wait for it or use trio run --wait."
    }
    throw 'trio reload needs the lock: trio reload --owner <task>, or inside trio run --owner <task> --cmd "...".'
}

# True when $Token is the token of the current lock and its holder runs.
function Test-TrioLockToken([string]$Store, [string]$Token) {
    if (!$Token) { return $false }
    $lock = Read-TrioLockFile (Get-TrioLockPath $Store)
    return [bool]($lock -and $lock.token -ceq $Token -and (Test-TrioHolderAlive $lock))
}
