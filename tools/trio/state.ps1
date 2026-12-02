# Test-only milestone primitives of `trio` (docs/milestone.md, M0 G1-G3):
#   trio reset new <map> [--preset <name>] [--set <path=value>]...
#   trio state get <path|map|credits>...
#   trio state set <path=value>...
#   trio state apply <preset> [--set <path=value>]...
#   trio state dump <name> [--base <preset>] [--run] [--path <path>]... [--out <file>] [--force]
#   trio checkpoint list | forget <name> | delete <name>
# The server probe (tools/dual/authority-probe.lua) runs them on the stock game
# state with tools/milestone/state.lua; presets are copied from
# tools/milestone/presets into the server profile first. Everything stays on
# the server: guests never read or write presets or checkpoints (D040).
# Dot-sourced by trio.ps1.

# This checkout's presets (resolved on use: the page's tools snapshot may lack them).
function Get-TrioPresetDir {
    $dir = Join-Path (Get-TrioRepo) 'tools\milestone\presets'
    if (!(Test-Path -LiteralPath $dir)) { throw "No preset directory $dir." }
    return (Get-Item -LiteralPath $dir).FullName
}

function Get-TrioMilestoneDir($Info) { return "$(Get-TrioProfile $Info 'server')\milestone" }

# The server's milestone directories (presets, dumps, checkpoint files).
function Initialize-TrioMilestoneDir($Info) {
    $dir = Get-TrioMilestoneDir $Info
    foreach ($sub in 'presets', 'dumps', 'checkpoints') { $null = New-Item -ItemType Directory -Force "$dir\$sub" }
    return $dir
}

# The directories, and this checkout's presets copied in (replacing the old copies).
function Sync-TrioPresets($Info) {
    $dir = Initialize-TrioMilestoneDir $Info
    foreach ($old in Get-ChildItem -LiteralPath "$dir\presets" -Filter '*.lua' -File) { Remove-Item -LiteralPath $old.FullName }
    $names = @()
    foreach ($file in Get-ChildItem -LiteralPath (Get-TrioPresetDir) -Filter '*.lua' -File) {
        Copy-Item -LiteralPath $file.FullName -Destination "$dir\presets\$($file.Name)"
        $names += $file.BaseName
    }
    return $names
}

# One state command through the server's dual-state-control.txt; the reply is
# dual-state-reply-<id>.txt (first line ok|failed, then rows). The reply is the
# completion signal; the timeout only guards a probe that is gone (D079), so it
# is long enough for a loaded machine or a server reading a map.
function Invoke-TrioState($Info, [string]$Line, [int]$TimeoutMs = 30000) {
    $profile = Get-TrioProfile $Info 'server'
    $id = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $reply = "$profile\dual-state-reply-$id.txt"
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    # Another process may hold either file for a moment (the probe or a stand-in renaming it, a
    # virus scanner or the indexer opening a new file): a sharing violation means "not yet",
    # tried again until the deadline, never a failure of its own (seen under load).
    $sent = $false
    while (!$sent) {
        try {
            $stream = [IO.File]::Open("$profile\dual-state-control.txt", [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            try { $bytes = [Text.Encoding]::UTF8.GetBytes("$id $Line`n"); $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
            $sent = $true
        } catch [IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) { return [ordered]@{ ok = $false; header = "could not write the state control file in $TimeoutMs ms: $($_.Exception.Message)"; rows = @() } }
            Start-Sleep -Milliseconds 20
        }
    }
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $reply) {
            $lines = $null
            try { $lines = @([IO.File]::ReadAllLines($reply)) } catch [IO.IOException] { }
            if ($null -ne $lines) {
                Remove-Item -LiteralPath $reply -ErrorAction SilentlyContinue
                $rows = @($lines | Select-Object -Skip 1 | ForEach-Object { $_.Trim() })
                return [ordered]@{ ok = $lines[0] -cmatch '\Aok '; header = $lines[0]; rows = $rows }
            }
        }
        Start-Sleep -Milliseconds 20
    }
    $probeError = Read-DualText "$profile\dual-state-error.txt"
    return [ordered]@{ ok = $false; header = "no reply in $TimeoutMs ms (is the server probe reloaded with dual_state.lua?) $probeError"; rows = @() }
}

# path=value rows of a get reply -> ordered map path -> value text.
function ConvertFrom-TrioStateRows($Rows) {
    $values = [ordered]@{}
    foreach ($row in $Rows) { if ($row -cmatch '\A([^=]+)=(.*)\z') { $values[$Matches[1]] = $Matches[2] } }
    return $values
}

$script:TrioAssignment = '\A(GameState|CurrentRun)[A-Za-z0-9_.\[\]"-]*=[^\s]+\z'

function Get-TrioStateOptions([string[]]$Words, [int]$From, [string[]]$Flags, [string[]]$Switches) {
    $opts = @{ sets = @(); paths = @(); rest = @() }
    for ($i = $From; $i -lt $Words.Count; $i++) {
        $w = $Words[$i]
        if ($w -ceq '--set' -and $i + 1 -lt $Words.Count) {
            if ($Words[$i + 1] -cnotmatch $script:TrioAssignment) { throw "Bad --set $($Words[$i + 1]) (GameState.<path>=<value> or CurrentRun.<path>=<value>)." }
            $opts.sets += $Words[++$i]
        } elseif ($w -ceq '--path' -and $i + 1 -lt $Words.Count) { $opts.paths += $Words[++$i] }
        elseif ($w.StartsWith('--') -and $Flags -ccontains $w.Substring(2) -and $i + 1 -lt $Words.Count) { $opts[$w.Substring(2)] = $Words[++$i] }
        elseif ($w.StartsWith('--') -and $Switches -ccontains $w.Substring(2)) { $opts[$w.Substring(2)] = $true }
        elseif ($w.StartsWith('--')) { throw "Unknown option $w." }
        else { $opts.rest += $w }
    }
    return $opts
}

function Invoke-TrioStateAction([string[]]$Words) {
    $usage = 'Use trio state get [--seat <n>] <path|map|credits>... | set [--seat <n>] <path=value>... | apply <preset> [--seat <n>] [--set <path=value>]... | dump <name> [--seat <n>] [--base <preset>] [--run] [--path <path>]... [--out <file>] [--force]. A personal path (perseat partition) needs --seat.'
    if ($Words.Count -lt 2) { throw $usage }
    $info = Get-TrioInfo
    # perseat: --seat <n> names the seat a personal path belongs to (the server reads and
    # writes that seat's partition through Game:SeatPersonalApply); passed on as seat=<n>.
    $seatToken = @()
    $kept = @()
    for ($i = 0; $i -lt $Words.Count; $i++) {
        if ($Words[$i] -ceq '--seat' -and $i + 1 -lt $Words.Count) {
            if ($Words[$i + 1] -cnotmatch '\A[1-4]\z') { throw "Bad --seat $($Words[$i + 1])." }
            $seatToken = @("seat=$($Words[++$i])")
        } else { $kept += $Words[$i] }
    }
    $Words = $kept
    switch -CaseSensitive ($Words[1]) {
        'get' {
            if ($Words.Count -lt 3) { throw $usage }
            $r = Invoke-TrioState $info ('get ' + ((@($seatToken) + @($Words | Select-Object -Skip 2)) -join ' '))
            if (!$r.ok) { throw "trio state get: $($r.header) $($r.rows -join '; ')" }
            return [ordered]@{ values = (ConvertFrom-TrioStateRows $r.rows); reply = $r.header }
        }
        'set' {
            $sets = @($Words | Select-Object -Skip 2)
            if (!$sets.Count) { throw $usage }
            foreach ($s in $sets) { if ($s -cnotmatch $script:TrioAssignment) { throw "Bad assignment $s." } }
            $r = Invoke-TrioState $info ('set ' + ((@($seatToken) + $sets) -join ' '))
            if (!$r.ok) { throw "trio state set rejected: $($r.header) | $($r.rows -join ' | ')" }
            return [ordered]@{ state = $r.header; writes = $sets }
        }
        'apply' {
            $opts = Get-TrioStateOptions $Words 2 @() @()
            if ($opts.rest.Count -ne 1 -or $opts.rest[0] -cnotmatch '\A[A-Za-z0-9_-]{1,40}\z') { throw $usage }
            $presets = Sync-TrioPresets $info
            $r = Invoke-TrioState $info ((@('apply', $opts.rest[0]) + @($seatToken) + $opts.sets) -join ' ')
            if (!$r.ok) { throw "trio state apply $($opts.rest[0]) rejected: $($r.header) | $($r.rows -join ' | ')" }
            return [ordered]@{ state = $r.header; presets = $presets }
        }
        'dump' {
            $opts = Get-TrioStateOptions $Words 2 @('base', 'out') @('run', 'force')
            if ($opts.rest.Count -ne 1 -or $opts.rest[0] -cnotmatch '\A[A-Za-z0-9_-]{1,40}\z') { throw $usage }
            $name = $opts.rest[0]
            $out = if ($opts.out) { [IO.Path]::GetFullPath($opts.out) } else { Join-Path (Get-TrioPresetDir) "$name.lua" }
            if ((Test-Path -LiteralPath $out) -and !$opts.force) { throw "$out exists (use --force or --out)." }
            $null = Sync-TrioPresets $info
            $line = @('dump', $name) + @($seatToken)
            if ($opts.base) { $line += "base=$($opts.base)" }
            if ($opts.run) { $line += 'run' }
            foreach ($p in $opts.paths) { $line += "path=$p" }
            $r = Invoke-TrioState $info ($line -join ' ') 15000
            if (!$r.ok) { throw "trio state dump: $($r.header) $($r.rows -join '; ')" }
            $dumped = "$(Get-TrioMilestoneDir $info)\dumps\$name.lua"
            Copy-Item -LiteralPath $dumped -Destination $out -Force
            return [ordered]@{ state = $r.header; file = $out; dropped = $r.rows }
        }
    }
    throw $usage
}

# trio reset new <map> [--preset <name>] [--set <path=value>]...
function Invoke-TrioResetNew([string[]]$Words) {
    $opts = Get-TrioStateOptions $Words 2 @('preset', 'night') @('cleared')
    if ($opts.rest.Count -ne 1 -or $opts.rest[0] -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw 'Use trio reset new <map> [--preset <name>] [--set <path=value>]... [--night <room>] [--cleared] (the last two: Hub_Main|Hub_PreRun).' }
    $info = Get-TrioInfo
    $extra = @()
    if ($opts.preset) {
        if ($opts.preset -cnotmatch '\A[A-Za-z0-9_-]{1,40}\z') { throw "Bad preset name $($opts.preset)." }
        $null = Sync-TrioPresets $info
        $extra += "preset=$($opts.preset)"
    }
    foreach ($s in $opts.sets) { $extra += "set=$s" }
    # Hub targets (docs/milestone.md section 8): the night that ended there, and whether it was won.
    if ($opts.night) {
        if ($opts.night -cnotmatch '\A[A-Za-z0-9_]{1,64}\z') { throw "Bad night room $($opts.night)." }
        $extra += "night=$($opts.night)"
    }
    if ($opts.cleared) { $extra += 'cleared' }
    return Invoke-TrioReset $info 'new' -Map $opts.rest[0] -Options $extra
}

# trio checkpoint list | forget <name> | delete <name>: the server's checkpoint
# files and the ones in its memory (dual-reset-status.txt checkpoints=...);
# forget drops only the memory copy (the file is read again, as after a restart).
function Invoke-TrioCheckpointFiles([string[]]$Words) {
    $info = Get-TrioInfo
    $dir = "$(Get-TrioMilestoneDir $info)\checkpoints"
    if ($Words[1] -ceq 'list' -and $Words.Count -eq 2) {
        $files = @()
        if (Test-Path -LiteralPath $dir) {
            $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.h2tcp' -File | Sort-Object Name | ForEach-Object {
                [ordered]@{ name = $_.BaseName; bytes = $_.Length; savedAt = $_.LastWriteTimeUtc.ToString('o') } })
        }
        $memory = (Read-DualFields (Read-DualText "$(Get-TrioProfile $info 'server')\dual-reset-status.txt")).checkpoints
        return [ordered]@{ files = $files; memory = $memory; dir = $dir }
    }
    if ($Words[1] -ceq 'forget' -and $Words.Count -eq 3 -and $Words[2] -cmatch '\A[A-Za-z0-9_]{1,40}\z') {
        # Only the server's memory copy: the next reset of that name reads the file, as after a restart.
        $r = Invoke-TrioState $info "forget $($Words[2])"
        return [ordered]@{ forgot = $Words[2]; file = (Test-Path -LiteralPath "$dir\$($Words[2]).h2tcp"); server = $r.header }
    }
    if ($Words[1] -ceq 'delete' -and $Words.Count -eq 3 -and $Words[2] -cmatch '\A[A-Za-z0-9_]{1,40}\z') {
        $path = "$dir\$($Words[2]).h2tcp"
        $had = Test-Path -LiteralPath $path
        if ($had) { Remove-Item -LiteralPath $path }
        $r = Invoke-TrioState $info "forget $($Words[2])"
        return [ordered]@{ deleted = $Words[2]; file = $had; server = $r.header }
    }
    throw 'Use trio checkpoint save <name> | list | forget <name> | delete <name>.'
}
