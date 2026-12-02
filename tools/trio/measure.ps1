# Test-only measurement of one Hades II instance's footprint under stock launch
# options (multitrio stage 2, docs/trio.md "Render settings"). Launches the
# server instance of a prepared pool set N (default 2; its lock is taken for
# the whole measurement, the trio of that set is not started), once per variant,
# waits for the safe room (heartbeat room + frames advancing), lets it settle,
# then samples dedicated GPU memory, private bytes (commit), working set and CPU
# five times and stops it. The game log of each launch gives the preset, the
# viewport and the package folder the engine chose.
#   .\tools\trio\measure.ps1 -Variants 'base=', 'low=/GraphicsQualityPreset=GraphicsQualityPreset_Low' -Out <dir>
param([Parameter(Mandatory)][string[]]$Variants, [Parameter(Mandatory)][string]$Out, [int]$Set = 2, [int]$SettleSeconds = 20,
    [string]$Instance = 'server', [string]$Map = '')
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/trio.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$store = Get-TrioPoolStore $Set
$lock = Enter-TrioLock $store 'multitrio-measure' 0 $PID (Get-TrioRepo) -ExpectSeconds 1800 -Command 'measure one instance per render variant' -HolderChat ''
$rows = @()
try {
    $null = Initialize-TrioPoolSet $Set
    $env:H2T_TRIO_ROOT = $store
    $info = Get-TrioInfo
    if ($Map) { $info.Map = $Map }
    foreach ($names in $script:TrioNames) { if (Get-DualProcess $info $names) { throw "trio $Set has running instances; stop it first (trio pool stop $Set)." } }
    $cores = [int](Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
    foreach ($variant in $Variants) {
        $name, $optText = $variant -split '=', 2
        $options = @($optText -split ' ' | Where-Object { $_ })
        $log = "$($info.Root)\$Instance\Ship\Hades II.log"
        $mutex = New-Object Threading.Mutex($false, 'Local\H2T-TrioStart')
        $null = $mutex.WaitOne(600000)
        try { $start = Start-DualInstance $info $Instance ([pscustomobject]@{ X = 0; Y = 0; Width = 960; Height = 580 }) $options }
        finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
        $process = Get-Process -Id $start.pid
        # A heartbeat left by the previous launch must not count as this one's.
        Remove-Item -LiteralPath "$($info.Root)\$Instance\profile\Hades2Together\dual-heartbeat.txt" -ErrorAction SilentlyContinue
        $began = [DateTime]::UtcNow
        $beat = "$($info.Root)\$Instance\profile\Hades2Together\dual-heartbeat.txt"
        $ready = $null
        while (([DateTime]::UtcNow - $began).TotalSeconds -lt 150 -and !$process.HasExited) {
            $f = Read-DualFields (Read-DualText $beat)
            if ($f.room -ceq $info.Map -and $f.utc -and ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$f.utc) -le 3) { $ready = [int]([DateTime]::UtcNow - $began).TotalSeconds; break }
            Start-Sleep -Milliseconds 500
        }
        $row = [ordered]@{ variant = $name; options = $options -join ' '; readySeconds = $ready }
        if ($ready -ne $null) {
            Start-Sleep -Seconds $SettleSeconds
            $samples = @()
            for ($i = 0; $i -lt 5; $i++) {
                $gpu = 0.0
                foreach ($c in (Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples) { if ($c.InstanceName -cmatch "\Apid_$($process.Id)_") { $gpu += $c.CookedValue / 1MB } }
                $perf = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Filter "IDProcess = $($process.Id)"
                $f = Read-DualFields (Read-DualText $beat)
                $samples += [pscustomobject]@{ gpuMB = $gpu; commitMB = $perf.PrivateBytes / 1MB; residentMB = $perf.WorkingSet / 1MB; cpu = $perf.PercentProcessorTime / $cores; frames = [long]$f.frames; at = [DateTime]::UtcNow }
                Start-Sleep -Seconds 2
            }
            foreach ($k in 'gpuMB', 'commitMB', 'residentMB', 'cpu') { $row[$k] = [Math]::Round((($samples | ForEach-Object { $_.$k }) | Measure-Object -Average).Average, 1) }
            $span = ($samples[-1].at - $samples[0].at).TotalSeconds
            $row.fps = [Math]::Round(($samples[-1].frames - $samples[0].frames) / [Math]::Max(0.1, $span), 1)
            $row.room = (Read-DualFields (Read-DualText $beat)).room
        } else { $row.error = if ($process.HasExited) { "exited with $($process.ExitCode)" } else { 'not in the safe room within 150 s' } }
        $text = ''
        if (Test-Path -LiteralPath $log) { $fs = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite'); try { $text = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() } }
        $m = [regex]::Matches($text, 'Set GraphicsQualityPreset: (\S+)') | Select-Object -Last 1
        $row.preset = if ($m) { $m.Groups[1].Value } else { $null }
        $row.viewport = ([regex]::Matches($text, 'VIEWPORT: X: \d+\s+Y: \d+ W: (\d+) H: (\d+)') | Select-Object -Last 1 | ForEach-Object { "$($_.Groups[1].Value)x$($_.Groups[2].Value)" })
        $row.packages = ([regex]::Matches($text, 'Using 720p packages because [^\r\n]*') | Select-Object -Last 1).Value
        $row.loadedMB = (([regex]::Matches($text, 'Package Loaded: \S+ (\d+)Mb') | ForEach-Object { [int]$_.Groups[1].Value }) | Measure-Object -Sum).Sum
        if (!$process.HasExited) { $process.Kill(); $null = $process.WaitForExit(10000) }
        Remove-Item -LiteralPath "$($info.Root)\$Instance.pid" -ErrorAction SilentlyContinue
        [IO.File]::WriteAllText("$Out\$name.log", $text)
        $rows += [pscustomobject]$row
        Write-Output ($row | ConvertTo-Json -Compress)
    }
} finally {
    # Never leave a measured instance running.
    if ($info) { foreach ($n in $script:TrioNames) { $p = Get-DualProcess $info $n; if ($p) { $p.Kill(); $null = $p.WaitForExit(10000) } } }
    $null = Exit-TrioLock $store $lock.token
    $rows | ConvertTo-Json -Depth 3 | Set-Content "$Out\measure.json" -Encoding utf8
}
