# Test-only: the pool of resident trios (D082, docs/trio.md "Several trios").
# Set 1 is the main trio (store trio-shared, resident, never reaped); set N > 1
# is an extra trio in the sibling store trio-shared-N with its own package,
# ports (27780 + 10 (N - 1), relays +1/+2), lock, lock watcher, events and
# recording state. A task's `trio run` / `trio reload --owner` without --trio
# takes any idle set (Select-TrioPoolSet); with --trio N that one.
#
# Resource guard: starting a set is refused when the project's predicted share
# of any resource would pass 60 % of its capacity. Capacity = total minus what
# processes outside this project use (system, Docker, Slack, ...); the project
# = the pool's Hades II (by executable path), OBS, and our relays / page /
# watchers (by pid file). Four resources: resident memory (working sets vs
# physical memory), commit (private bytes vs commit limit), GPU memory
# (dedicated usage per process vs the card) and CPU. A set adds what a running
# set uses now (mean over the running sets), defaults before any set ran.
# The main store's lock watcher samples every 30 s (pool-samples.json); while
# any resource stays over 60 % for a minute it stops idle extra sets, highest
# first (the main set stays).
#
# Offline tests: H2T_TRIO_FAKE_RESOURCES = a JSON file with a sample (same
# fields as Get-TrioResourceSample), H2T_TRIO_FAKE_GAME = 1 (sets are "running"
# unless their store holds fake-stopped.txt). Dot-source after lock.ps1; this
# file must not need dual.ps1 (the lock watcher loads it from its snapshot).

$script:TrioPoolLimitPercent = 60
# The floor of one set's cost (the largest stable set measured on this machine,
# 2026-12-02: three Hades II with relays, page and watcher). The guard uses the
# highest of this floor, the ceiling seen since (pool-cost.json) and the running
# sets now, so a set that is starting (or restarting) cannot make the prediction
# low: each active set is counted at least at this cost (lead, multitrio: set 3
# was let in while the main set restarted).
$script:TrioPoolDefaultSet = [ordered]@{ residentMB = 5600; commitMB = 21200; gpuMB = 14600; cpuPercent = 6.5 }
# Floors per render setting (render.json, below): measured with tools/trio/measure.ps1
# (one instance x 3 plus the relays, page and watcher of a set). An unknown setting
# uses the native floor (the most conservative).
$script:TrioPoolFloors = @{
    'native/native' = $script:TrioPoolDefaultSet
    # 960x540 (2026-12-02, measure.ps1): one instance 1419 MB GPU, 3494 MB commit, 1567-1640 MB
    # resident (720p packages, 1181 MB loaded instead of 2562); x3 plus the set's relays/page/watcher.
    '960x540/960x540' = [ordered]@{ residentMB = 5600; commitMB = 11300; gpuMB = 4400; cpuPercent = 6.5 }
}

# --------------------------------------------------------------- render ----
# Render settings of the trio instances (multitrio stage 2): the stock engine
# config fields X/Y (render resolution) and WindowX/WindowY (window size), given
# as launch options /X=<w> /Y=<h> /WindowX=<w> /WindowY=<h> (the stock option
# parser takes any config field as /<Field>=<value>, OptionSet.cpp logs
# "argument: ..."; GlobalSettingsWin.sjson stores the same fields). At a low
# resolution the engine itself loads the 720p packages ("Using 720p packages
# because IsLowResolution() is true 960x540", Hades II.log), which is where most
# of the GPU memory and commit goes. Rendering only: the game logic and its
# coordinates do not depend on the window resolution. One setting for every set
# of the pool: <pool base>\render.json { server, guest } = "<w>x<h>" | "native".
# Chosen 2026-12-02 (multitrio stage 2): p7-live reads back the same at native and 960x540.
$script:TrioRenderDefault = [ordered]@{ server = '960x540'; guest = '960x540' }

function Get-TrioRender {
    $render = [ordered]@{}
    foreach ($k in $script:TrioRenderDefault.Keys) { $render[$k] = $script:TrioRenderDefault[$k] }
    $saved = Read-TrioLockFile (Join-Path (Get-TrioPoolBase) 'render.json')
    if ($saved) { foreach ($k in @($render.Keys)) { if ($saved.$k) { $render[$k] = "$($saved.$k)" } } }
    return $render
}

function Get-TrioRenderKey { $r = Get-TrioRender; return "$($r.server)/$($r.guest)" }

function Test-TrioRenderValue([string]$Value) { return $Value -ceq 'native' -or ($Value -cmatch '\A(\d{3,4})x(\d{3,4})\z' -and [int]$Matches[1] -ge 320 -and [int]$Matches[2] -ge 180) }

# D111 headless authority mode for the trio server instance only (guests always render full foreground).
function Test-TrioServerHeadless {
    return $env:H2T_TRIO_HEADLESS -cin '1', 'true'
}

# Unified v0.1.0 loader DLL (host-input + headless H1-H6 + steam-bridge) used by the headless server.
function Get-TrioHeadlessLoaderPath {
    if ($env:H2T_HEADLESS_LOADER_DLL -and (Test-Path -LiteralPath $env:H2T_HEADLESS_LOADER_DLL -PathType Leaf)) {
        return (Resolve-Path -LiteralPath $env:H2T_HEADLESS_LOADER_DLL).Path
    }
    $repo = (Get-Item "$PSScriptRoot\..\..").FullName
    $candidate = Join-Path (Split-Path $repo -Parent) 'h2t-v010-loader\build\d3d12_.dll'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return (Resolve-Path -LiteralPath $candidate).Path
    }
    return $null
}

# The launch options of one instance (server | guest1 | guest2).
function Get-TrioRenderOptions([string]$Name) {
    $opts = @()
    $value = (Get-TrioRender)[$(if ($Name -ceq 'server') { 'server' } else { 'guest' })]
    if ($Name -ceq 'server' -and (Test-TrioServerHeadless)) {
        $opts += @(
            '/NoBorder=true', '/VSync=false', '/FpsLimit=60',
            '/DisableAudio=true', '/MSAA=false',
            '/X=320', '/Y=180', '/WindowX=320', '/WindowY=180'
        )
        return $opts
    }
    if ($value -ceq 'native' -or $value -cnotmatch '\A(\d+)x(\d+)\z') { return @() }
    $w = $Matches[1]; $h = $Matches[2]
    return @("/X=$w", "/Y=$h", "/WindowX=$w", "/WindowY=$h")
}
$script:TrioPoolNames = 'server', 'guest1', 'guest2'

# The pool base: the main set's store (H2T_TRIO_POOL, default %USERPROFILE%\Hades2Together\trio-shared).
function Get-TrioPoolBase {
    $path = if ($env:H2T_TRIO_POOL) { $env:H2T_TRIO_POOL } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
    if ($path -notmatch '\A[A-Za-z]:[\\/]') { throw 'H2T_TRIO_POOL must be an absolute local directory.' }
    return $path.TrimEnd('\', '/')
}

function Get-TrioPoolMax {
    if ($env:H2T_TRIO_POOL_MAX -and $env:H2T_TRIO_POOL_MAX -cmatch '\A[1-8]\z') { return [int]$env:H2T_TRIO_POOL_MAX }
    return 4
}

function Get-TrioPoolStore([int]$Index) {
    if ($Index -lt 1 -or $Index -gt (Get-TrioPoolMax)) { throw "--trio: set $Index is outside 1..$(Get-TrioPoolMax)." }
    $base = Get-TrioPoolBase
    if ($Index -eq 1) { return $base }
    return "$base-$Index"
}

# The set number of a store path ($null: not a pool store, e.g. a test's own H2T_TRIO_ROOT).
function Get-TrioPoolIndex([string]$Store) {
    $s = $Store.TrimEnd('\', '/')
    for ($i = 1; $i -le (Get-TrioPoolMax); $i++) {
        if ([string]::Equals($s, (Get-TrioPoolStore $i), [StringComparison]::OrdinalIgnoreCase)) { return $i }
    }
    return $null
}

# Ports of set N: server 27780 + 10 (N - 1); its relays listen on +1 and +2.
function Get-TrioPoolPort([int]$Index) { return 27780 + 10 * ($Index - 1) }

function Test-TrioPoolPrepared([int]$Index) { return Test-Path -LiteralPath (Join-Path (Get-TrioPoolStore $Index) 'package\trio.json') }

function Read-TrioPoolText([string]$Path) {
    for ($i = 0; $i -lt 5; $i++) {
        try { if (Test-Path -LiteralPath $Path) { return [IO.File]::ReadAllText($Path).Trim() } else { return $null } }
        catch [IO.IOException] { Start-Sleep -Milliseconds 20 }
    }
    return $null
}

# A process recorded as "<pid> <start ticks>" that still runs (same start time).
function Get-TrioPoolPidProcess([string]$Path, [string]$Exe = '') {
    $text = Read-TrioPoolText $Path
    if (!$text) { return $null }
    $id, $ticks = $text -split ' '
    $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    if (!$process) { return $null }
    try { if ($process.StartTime.ToUniversalTime().Ticks -ne [long]$ticks) { return $null } } catch { return $null }
    if ($Exe -and $process.Path -ne $Exe) { return $null }
    return $process
}

# The three game processes of a set (name -> process or $null).
function Get-TrioPoolInstances([int]$Index) {
    $root = Join-Path (Get-TrioPoolStore $Index) 'package'
    $rows = [ordered]@{}
    foreach ($name in $script:TrioPoolNames) { $rows[$name] = Get-TrioPoolPidProcess "$root\$name.pid" "$root\$name\Ship\Hades2.exe" }
    return $rows
}

function Test-TrioPoolFake { return $env:H2T_TRIO_FAKE_GAME -ceq '1' }

# running: all three run; stopped: none; partial: some.
function Get-TrioPoolRunState([int]$Index) {
    if (!(Test-TrioPoolPrepared $Index)) { return 'unprepared' }
    if (Test-TrioPoolFake) { if (Test-Path -LiteralPath (Join-Path (Get-TrioPoolStore $Index) 'fake-stopped.txt')) { return 'stopped' } else { return 'running' } }
    $n = @((Get-TrioPoolInstances $Index).Values | Where-Object { $_ }).Count
    if ($n -eq 3) { return 'running' } elseif ($n -eq 0) { return 'stopped' } else { return 'partial' }
}

# Idle: no lock, or a stale one (its holder is gone; the next taker reclaims it).
function Test-TrioPoolIdle([int]$Index) {
    $lock = Read-TrioLockFile (Get-TrioLockPath (Get-TrioPoolStore $Index))
    return !$lock -or !(Test-TrioHolderAlive $lock)
}

# --------------------------------------------------------------- resources ----

# The project's processes: pid -> set number (0 = not a set: OBS, a relay or
# watcher of no set) and what it is.
function Get-TrioProjectProcesses {
    $rows = @{}
    $base = Get-TrioPoolBase
    foreach ($p in @(Get-Process Hades2 -ErrorAction SilentlyContinue)) {
        $path = $null; try { $path = $p.Path } catch { }
        if (!$path) { continue }
        for ($i = 1; $i -le (Get-TrioPoolMax); $i++) {
            $prefix = (Get-TrioPoolStore $i) + '\package\'
            if ($path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $rows[$p.Id] = [ordered]@{ set = $i; what = ($path.Substring($prefix.Length) -split '\\')[0] }; break }
        }
    }
    foreach ($p in @(Get-Process obs64 -ErrorAction SilentlyContinue)) { $rows[$p.Id] = [ordered]@{ set = 0; what = 'obs' } }
    for ($i = 1; $i -le (Get-TrioPoolMax); $i++) {
        $store = Get-TrioPoolStore $i
        if (!(Test-Path -LiteralPath $store)) { continue }
        foreach ($file in @("$store\web.pid", "$store\watch.pid", "$store\package\latency-guest1.pid", "$store\package\latency-guest2.pid")) {
            $p = Get-TrioPoolPidProcess $file
            if ($p -and !$rows.ContainsKey($p.Id)) { $rows[$p.Id] = [ordered]@{ set = $i; what = [IO.Path]::GetFileNameWithoutExtension($file) } }
        }
    }
    return $rows
}

# One reading of the machine and of the project's share. MB and percent.
function Get-TrioResourceSample {
    if ($env:H2T_TRIO_FAKE_RESOURCES) { return [IO.File]::ReadAllText($env:H2T_TRIO_FAKE_RESOURCES) | ConvertFrom-Json }
    $mem = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory
    $cs = Get-CimInstance Win32_ComputerSystem
    $cpu = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'"
    $cores = [int]$cs.NumberOfLogicalProcessors
    $project = Get-TrioProjectProcesses
    $perf = @{}
    if ($project.Count) { foreach ($row in @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process)) { if ($project.ContainsKey([int]$row.IDProcess)) { $perf[[int]$row.IDProcess] = $row } } }
    $gpu = @{}
    $gpuTotal = $null; $gpuUsed = $null
    try {
        $smi = & nvidia-smi --query-gpu=memory.total,memory.used --format=csv,noheader,nounits 2>$null
        if ($LASTEXITCODE -eq 0 -and $smi) {
            foreach ($line in @($smi)) { $a, $b = "$line" -split ','; $gpuTotal += [double]$a; $gpuUsed += [double]$b }
        }
    } catch { }
    if ($project.Count) {
        try {
            foreach ($c in (Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples) {
                if ($c.InstanceName -cmatch '\Apid_(\d+)_' -and $project.ContainsKey([int]$Matches[1])) { $gpu[[int]$Matches[1]] += $c.CookedValue / 1MB }
            }
        } catch { }
    }
    $sets = [ordered]@{}
    $total = [ordered]@{ residentMB = 0.0; commitMB = 0.0; gpuMB = 0.0; cpuPercent = 0.0 }
    $processes = @()
    foreach ($id in @($project.Keys | Sort-Object)) {
        $row = $project[$id]; $p = $perf[$id]
        if (!$p) { continue }
        $r = [ordered]@{ pid = $id; set = $row.set; what = $row.what; residentMB = [Math]::Round($p.WorkingSet / 1MB, 1); commitMB = [Math]::Round($p.PrivateBytes / 1MB, 1)
            gpuMB = [Math]::Round([double]$gpu[$id], 1); cpuPercent = [Math]::Round([double]$p.PercentProcessorTime / [Math]::Max(1, $cores), 2) }
        $processes += $r
        $key = "$($row.set)"
        if (!$sets.Contains($key)) { $sets[$key] = [ordered]@{ residentMB = 0.0; commitMB = 0.0; gpuMB = 0.0; cpuPercent = 0.0; games = 0 } }
        foreach ($k in 'residentMB', 'commitMB', 'gpuMB', 'cpuPercent') { $sets[$key][$k] += $r[$k]; $total[$k] += $r[$k] }
        if ($row.what -cin $script:TrioPoolNames) { $sets[$key].games++ }
    }
    # Active sets: any game of the set runs, or its lock is held (a set being started).
    $active = @()
    for ($i = 1; $i -le (Get-TrioPoolMax); $i++) {
        if (!(Test-Path -LiteralPath (Get-TrioPoolStore $i))) { continue }
        $games = @($project.Values | Where-Object { $_.set -eq $i -and $_.what -cin $script:TrioPoolNames }).Count
        if ($games -or !(Test-TrioPoolIdle $i)) { $active += $i }
    }
    return [pscustomobject][ordered]@{
        at = [DateTime]::UtcNow.ToString('o'); active = $active
        totalMB = [Math]::Round($cs.TotalPhysicalMemory / 1MB); availableMB = [double]$mem.AvailableMBytes
        committedMB = [Math]::Round($mem.CommittedBytes / 1MB); commitLimitMB = [Math]::Round($mem.CommitLimit / 1MB)
        gpuTotalMB = $gpuTotal; gpuUsedMB = $gpuUsed; cpuPercent = [double]$cpu.PercentProcessorTime; cores = $cores
        project = [pscustomobject]$total; sets = [pscustomobject]$sets; processes = $processes
    }
}

function Get-TrioPoolCostPath { return Join-Path (Get-TrioPoolBase) 'pool-cost.json' }

# The highest stable cost of a full set seen so far (resident, commit, GPU), kept across runs.
# Kept per render setting: a set at another resolution costs differently.
function Update-TrioPoolCeiling($Sample) {
    $path = Get-TrioPoolCostPath
    $key = Get-TrioRenderKey
    $all = Read-TrioLockFile $path
    $table = [ordered]@{}
    if ($all -and $all.byRender) { foreach ($p in $all.byRender.PSObject.Properties) { $table[$p.Name] = $p.Value } }
    $old = $table[$key]
    $ceiling = [ordered]@{ residentMB = 0.0; commitMB = 0.0; gpuMB = 0.0 }
    if ($old) { foreach ($k in @($ceiling.Keys)) { $ceiling[$k] = [double]$old.$k } }
    $changed = $false
    foreach ($p in @($Sample.sets.PSObject.Properties)) {
        if ($p.Name -ceq '0' -or [int]$p.Value.games -ne 3) { continue }
        foreach ($k in @($ceiling.Keys)) { if ([double]$p.Value.$k -gt $ceiling[$k]) { $ceiling[$k] = [Math]::Round([double]$p.Value.$k, 1); $changed = $true } }
    }
    if ($changed) { $ceiling.at = $Sample.at; $table[$key] = $ceiling; Write-TrioJsonFile $path ([ordered]@{ byRender = $table }) }
    return $ceiling
}

# What one set costs: per resource the highest of the floor (TrioPoolDefaultSet), the
# ceiling seen (pool-cost.json) and the mean of the full sets running now.
function Get-TrioPoolSetCost($Sample) {
    $cost = [ordered]@{}
    $key = Get-TrioRenderKey
    $floor = if ($script:TrioPoolFloors.ContainsKey($key)) { $script:TrioPoolFloors[$key] } else { $script:TrioPoolFloors['native/native'] }
    foreach ($k in $script:TrioPoolDefaultSet.Keys) { $cost[$k] = [double]$floor[$k] }
    $sources = @("floor $key")
    $all = Read-TrioLockFile (Get-TrioPoolCostPath)
    $seen = if ($all -and $all.byRender) { $all.byRender.$key } else { $null }
    if ($seen) {
        foreach ($k in 'residentMB', 'commitMB', 'gpuMB') { if ([double]$seen.$k -gt $cost[$k]) { $cost[$k] = [double]$seen.$k; $sources += "ceiling $k" } }
    }
    $full = @()
    foreach ($p in @($Sample.sets.PSObject.Properties)) { if ($p.Name -cne '0' -and [int]$p.Value.games -eq 3) { $full += $p.Value } }
    foreach ($k in @($cost.Keys)) {
        if (!$full.Count) { break }
        $mean = [Math]::Round((($full | ForEach-Object { [double]$_.$k }) | Measure-Object -Average).Average, 1)
        if ($mean -gt $cost[$k]) { $cost[$k] = $mean; $sources += "running $k" }
    }
    $cost.source = $sources -join ', '
    $cost.render = $key
    return $cost
}

# Capacity, project share now, predicted with $AddSets more sets, verdict per resource.
function Test-TrioPoolGuard($Sample, [int]$AddSets = 1, $Cost = $null) {
    if (!$Cost) { $Cost = Get-TrioPoolSetCost $Sample }
    $limit = $script:TrioPoolLimitPercent
    # Every active set counts at least one full set (a set being started has not loaded yet).
    $p = [ordered]@{}
    foreach ($k in 'residentMB', 'commitMB', 'gpuMB', 'cpuPercent') { $p[$k] = [double]$Sample.project.$k }
    $padded = @()
    foreach ($s in @($Sample.active)) {
        $row = $Sample.sets."$s"
        foreach ($k in 'residentMB', 'commitMB', 'gpuMB', 'cpuPercent') {
            $have = if ($row) { [double]$row.$k } else { 0.0 }
            if ($have -lt [double]$Cost.$k) { $p[$k] += [double]$Cost.$k - $have; if ($padded -notcontains $s) { $padded += $s } }
        }
    }
    $p = [pscustomobject]$p
    $usedMem = [double]$Sample.totalMB - [double]$Sample.availableMB
    $defs = @(
        @('resident', [double]$Sample.totalMB, $usedMem, [double]$p.residentMB, [double]$Cost.residentMB, 'MB'),
        @('commit', [double]$Sample.commitLimitMB, [double]$Sample.committedMB, [double]$p.commitMB, [double]$Cost.commitMB, 'MB'),
        @('gpu', [double]$Sample.gpuTotalMB, [double]$Sample.gpuUsedMB, [double]$p.gpuMB, [double]$Cost.gpuMB, 'MB'),
        @('cpu', 100.0, [double]$Sample.cpuPercent, [double]$p.cpuPercent, [double]$Cost.cpuPercent, '%'))
    $rows = [ordered]@{}
    $refused = @()
    foreach ($d in $defs) {
        $name, $total, $used, $project, $per, $unit = $d
        if ($total -le 0) { $rows[$name] = [ordered]@{ measured = $false }; continue }
        # Other processes: measured use minus the project's measured (not padded) share.
        $other = [Math]::Max(0.0, $used - [double]$Sample.project.$(@{ resident = 'residentMB'; commit = 'commitMB'; gpu = 'gpuMB'; cpu = 'cpuPercent' }[$name]))
        $capacity = $total - $other
        $predicted = $project + $AddSets * $per
        $nowPct = if ($capacity -gt 0) { 100.0 * $project / $capacity } else { 100.0 }
        $pct = if ($capacity -gt 0) { 100.0 * $predicted / $capacity } else { 100.0 }
        $ok = $pct -le $limit
        $rows[$name] = [ordered]@{ total = [Math]::Round($total, 1); otherUse = [Math]::Round($other, 1); capacity = [Math]::Round($capacity, 1)
            project = [Math]::Round($project, 1); perSet = $per; predicted = [Math]::Round($predicted, 1)
            projectPercent = [Math]::Round($nowPct, 1); predictedPercent = [Math]::Round($pct, 1); unit = $unit; ok = $ok }
        if (!$ok) { $refused += ('{0}: predicted {1}{4} of capacity {2}{4} = {3:0.0}% > {5}% (other processes {6}{4}, project now {7}{4}, one set {8}{4})' -f $name, [Math]::Round($predicted), [Math]::Round($capacity), $pct, $unit, $limit, [Math]::Round($other), [Math]::Round($project), $per) }
    }
    return [ordered]@{ allowed = !$refused.Count; addSets = $AddSets; limitPercent = $limit; reasons = $refused; cost = $Cost; resources = $rows; at = $Sample.at
        activeSets = @($Sample.active); paddedSets = $padded }
}

# --------------------------------------------------------- samples, reaping ----

function Get-TrioPoolSamplesPath { return Join-Path (Get-TrioPoolBase) 'pool-samples.json' }

# Keeps 10 minutes of samples: { at, over = [resource names over the limit now], percent = {...} }.
function Add-TrioPoolSample($Sample, [DateTime]$Now = [DateTime]::UtcNow) {
    $null = Update-TrioPoolCeiling $Sample
    $guard = Test-TrioPoolGuard $Sample 0
    $percent = [ordered]@{}
    $over = @()
    foreach ($k in $guard.resources.Keys) {
        $r = $guard.resources[$k]
        if ($r.Contains('projectPercent')) { $percent[$k] = $r.projectPercent; if ($r.projectPercent -gt $script:TrioPoolLimitPercent) { $over += $k } }
    }
    $path = Get-TrioPoolSamplesPath
    $old = Read-TrioLockFile $path
    $list = @(@($old.samples | Where-Object { $_ -and ($Now - (ConvertTo-TrioUtc $_.at)).TotalSeconds -le 600 }))
    $list += [ordered]@{ at = $Now.ToString('o'); over = $over; percent = $percent }
    $null = [IO.Directory]::CreateDirectory((Get-TrioPoolBase))
    Write-TrioJsonFile $path ([ordered]@{ samples = $list; last = $Sample })
    return $list
}

# Over the limit for a minute: every sample of the last 60 s has the resource
# over, at least three samples spanning 40 s or more. Returns the resources.
function Get-TrioPoolSustainedOver($Samples, [DateTime]$Now = [DateTime]::UtcNow, [int]$WindowSeconds = 60) {
    $recent = @($Samples | Where-Object { $_ -and ($Now - (ConvertTo-TrioUtc $_.at)).TotalSeconds -le $WindowSeconds })
    if ($recent.Count -lt 3) { return @() }
    $span = ((ConvertTo-TrioUtc $recent[-1].at) - (ConvertTo-TrioUtc $recent[0].at)).TotalSeconds
    if ($span -lt 40) { return @() }
    $names = @($recent[0].over)
    foreach ($s in $recent) { $names = @($names | Where-Object { @($s.over) -contains $_ }) }
    return @($names | Where-Object { $_ })
}

function Write-TrioPoolEvent([string]$Text) {
    $base = Get-TrioPoolBase
    $null = [IO.Directory]::CreateDirectory($base)
    $line = '{0} {1}' -f [DateTime]::UtcNow.ToString('o'), $Text
    for ($i = 0; $i -lt 20; $i++) { try { [IO.File]::AppendAllText((Join-Path $base 'pool-events.txt'), "$line`r`n"); return } catch [IO.IOException] { Start-Sleep -Milliseconds 25 } }
}

# Stops one extra set (its three games and relays) without dual.ps1. The caller holds its lock.
function Stop-TrioPoolSet([int]$Index) {
    if ($Index -le 1) { throw 'The main set is resident: the pool never stops it.' }
    $store = Get-TrioPoolStore $Index
    $stopped = @()
    if (Test-TrioPoolFake) { [IO.File]::WriteAllText((Join-Path $store 'fake-stopped.txt'), 'reaped'); return @('fake') }
    $instances = Get-TrioPoolInstances $Index
    foreach ($name in @('guest2', 'guest1', 'server')) {
        $p = $instances[$name]
        if ($p) { $p.Kill(); $null = $p.WaitForExit(10000); $stopped += "$name=$($p.Id)" }
    }
    foreach ($guest in 'guest1', 'guest2') {
        $file = "$store\package\latency-$guest.pid"
        $p = Get-TrioPoolPidProcess $file
        if ($p) { $p.Kill(); $null = $p.WaitForExit(5000); $stopped += "latency-$guest=$($p.Id)" }
        Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
    }
    return $stopped
}

# One reaper step: when a resource stayed over the limit, stop the highest idle
# running extra set (taking its lock so nobody starts using it meanwhile).
function Invoke-TrioPoolReap($Samples, [DateTime]$Now = [DateTime]::UtcNow) {
    $over = @(Get-TrioPoolSustainedOver $Samples $Now)
    if (!$over.Count) { return $null }
    for ($i = (Get-TrioPoolMax); $i -ge 2; $i--) {
        if ((Get-TrioPoolRunState $i) -cin 'unprepared', 'stopped') { continue }
        if (!(Test-TrioPoolIdle $i)) { continue }
        $store = Get-TrioPoolStore $i
        $lock = $null
        try { $lock = Enter-TrioLock $store 'pool-reaper' 0 $PID $null -ExpectSeconds 120 -Command 'pool reaper: stop an idle extra set' -HolderChat '' } catch { continue }
        try {
            $stopped = Stop-TrioPoolSet $i
            Write-TrioPoolEvent "reap set=$i over=$($over -join ',') stopped=$($stopped -join ',')"
            Write-TrioLockEvent $store "reaped by the pool (over $($over -join ',') for 60 s): $($stopped -join ',')"
            return [ordered]@{ set = $i; over = $over; stopped = $stopped }
        } finally { $null = Exit-TrioLock $store $lock.token }
    }
    Write-TrioPoolEvent "over=$($over -join ',') sustained; no idle extra set to stop"
    return [ordered]@{ set = $null; over = $over; stopped = @() }
}

# Sample, record, reap (the main store's lock watcher, every 30 s; trio pool reap).
function Invoke-TrioPoolTick([DateTime]$Now = [DateTime]::UtcNow) {
    $sample = Get-TrioResourceSample
    $samples = Add-TrioPoolSample $sample $Now
    return [ordered]@{ samples = @($samples).Count; reap = Invoke-TrioPoolReap $samples $Now }
}

# ---------------------------------------------------------------- status ----

function Get-TrioPoolSetRow([int]$Index) {
    $store = Get-TrioPoolStore $Index
    $port = Get-TrioPoolPort $Index
    $row = [ordered]@{ trio = $Index; main = $Index -eq 1; store = $store; ports = [ordered]@{ server = $port; guest1 = $port + 1; guest2 = $port + 2 }
        state = Get-TrioPoolRunState $Index }
    if ($row.state -cne 'unprepared' -and !(Test-TrioPoolFake)) {
        $row.pids = [ordered]@{}
        foreach ($kv in (Get-TrioPoolInstances $Index).GetEnumerator()) { $row.pids[$kv.Key] = if ($kv.Value) { $kv.Value.Id } else { $null } }
    }
    $lock = Read-TrioLockFile (Get-TrioLockPath $store)
    if ($lock -and (Test-TrioHolderAlive $lock)) {
        $t = Get-TrioLockTiming $lock ([DateTime]::UtcNow)
        $row.lock = [ordered]@{ held = $true; owner = $lock.owner; branch = $lock.branch; commit = $lock.commit; heldSeconds = $t.heldSeconds; deadline = $t.deadline; overdue = $t.overdue }
    } else { $row.lock = [ordered]@{ held = $false; stale = [bool]$lock } }
    $row.idle = !$row.lock.held
    $build = Read-TrioPoolText (Join-Path $store 'build.json')
    if ($build) { try { $b = $build | ConvertFrom-Json; $row.build = "$($b.branch) $($b.commit)" } catch { } }
    return $row
}

# trio pool status: every set, the resources and the guard for one more set. -Cached
# reads the watcher's last sample instead of measuring (the page, every 3 s).
function Get-TrioPoolStatus([switch]$Cached) {
    $sets = @()
    for ($i = 1; $i -le (Get-TrioPoolMax); $i++) { if ($i -eq 1 -or (Test-TrioPoolPrepared $i) -or (Test-Path -LiteralPath (Get-TrioPoolStore $i))) { $sets += Get-TrioPoolSetRow $i } }
    $sample = $null
    if ($Cached) { $saved = Read-TrioLockFile (Get-TrioPoolSamplesPath); if ($saved) { $sample = $saved.last } }
    else { $sample = Get-TrioResourceSample; $null = Add-TrioPoolSample $sample }
    $result = [ordered]@{ base = Get-TrioPoolBase; max = Get-TrioPoolMax; limitPercent = $script:TrioPoolLimitPercent; sets = $sets }
    if ($sample) {
        $result.sampledAt = $sample.at
        $result.guard = Test-TrioPoolGuard $sample 1
        $result.now = (Test-TrioPoolGuard $sample 0).resources
        $result.projectBySet = $sample.sets
        $samples = Read-TrioLockFile (Get-TrioPoolSamplesPath)
        $result.sustainedOver = @(Get-TrioPoolSustainedOver @($samples.samples))
    }
    $cfg = Read-TrioLockFile (Join-Path (Get-TrioPoolBase) 'pool.json')
    $result.setup = if ($cfg) { $cfg.setup } else { $null }
    return $result
}
