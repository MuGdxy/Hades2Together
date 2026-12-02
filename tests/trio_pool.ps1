# Offline test of the trio pool (tools/trio/pool.ps1, D082): placement of
# trio run / trio reload --owner on an idle set, --trio n, waiting for any set,
# locks of different sets not interfering, the 60 % resource guard on injected
# readings (capacity = total - other processes), growth into a stopped or new
# set only when the guard allows, the reaper (sustained over -> stop an idle
# extra set, never the main one or a busy one). No game: H2T_TRIO_FAKE_GAME=1,
# H2T_TRIO_FAKE_RESOURCES = the sample; a set is stopped while its store has fake-stopped.txt.
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
$h2t = "$repo\tools\h2t.ps1"
$failures = New-Object Collections.Generic.List[string]
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else { Write-Output "FAIL $What"; $failures.Add($What) }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("h2t-trio-pool-" + [guid]::NewGuid().ToString('N'))
$base = "$tmp\trio-shared"
$null = New-Item -ItemType Directory -Path "$base\package", "$base-2\package" -Force
'{"Root":"fake"}' | Set-Content "$base\package\trio.json"
'{"Root":"fake"}' | Set-Content "$base-2\package\trio.json"
Remove-Item Env:\H2T_TRIO_ROOT -ErrorAction SilentlyContinue
$env:H2T_TRIO_POOL = $base
$env:H2T_TRIO_POOL_MAX = '3'
$env:H2T_TRIO_FAKE_GAME = '1'
$env:H2T_TRIO_FAKE_RELOAD_MS = '0'
$env:H2T_TRIO_NO_WATCH = '1'
$env:H2T_DUAL_SETUP = ''
$resources = "$tmp\resources.json"
$env:H2T_TRIO_FAKE_RESOURCES = $resources

# One sample: 64 GB RAM, 95 GB commit limit, 32 GB GPU; set 1 runs (its share in "sets").
function Set-Resources([double]$OtherCommitMB = 20000, [double]$OtherGpuMB = 2000, [double]$GpuTotalMB = 32000, [int[]]$Active = @(1)) {
    $set = [ordered]@{ residentMB = 6000; commitMB = 22000; gpuMB = 15000; cpuPercent = 7; games = 3 }
    $sample = [ordered]@{ at = [DateTime]::UtcNow.ToString('o'); totalMB = 65000; availableMB = 65000 - 30000 - 6000
        committedMB = $OtherCommitMB + 22000; commitLimitMB = 95000; gpuTotalMB = $GpuTotalMB; gpuUsedMB = $OtherGpuMB + 15000; cpuPercent = 20; cores = 24
        project = [ordered]@{ residentMB = 6000; commitMB = 22000; gpuMB = 15000; cpuPercent = 7 }; sets = [ordered]@{ '1' = $set }; active = $Active; processes = @() }
    [IO.File]::WriteAllText($resources, ($sample | ConvertTo-Json -Depth 5))
}
Set-Resources

function Invoke-Trio([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }
    $text = $output -join "`n"
    $json = $null
    $start = $text.IndexOf('{')
    if ($start -ge 0) { try { $json = $text.Substring($start) | ConvertFrom-Json } catch { } }
    return [pscustomobject]@{ code = $LASTEXITCODE; text = ($text -replace '\s+', ' '); json = $json }
}
function Start-TrioJob([string[]]$Arguments, [string]$Tag) {
    $out = "$tmp\$Tag.out"
    $p = Start-Process -FilePath powershell.exe -PassThru -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError "$out.err" `
        -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$h2t`"", 'trio') + @($Arguments | ForEach-Object { if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }))
    $null = $p.Handle
    return $p
}
function Read-Job([string]$Tag) {
    $text = Get-Content -Raw "$tmp\$Tag.out" -ErrorAction SilentlyContinue
    $start = if ($text) { $text.IndexOf('{') } else { -1 }
    if ($start -ge 0) { try { return $text.Substring($start) | ConvertFrom-Json } catch { } }
    return $null
}
# What a running job has written so far to a redirected stream ('' before anything); the
# writer keeps the file open, so it is read with ReadWrite sharing.
function Read-LiveText([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try { return [string](New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    } catch [IO.IOException] { return '' }
}
function Steps([string]$Store) { if (Test-Path "$Store\fake-steps.txt") { return @(Get-Content "$Store\fake-steps.txt") } else { return @() } }
function Clear-Steps { Remove-Item "$base\fake-steps.txt", "$base-2\fake-steps.txt", "$base-3\fake-steps.txt" -ErrorAction SilentlyContinue }
# A holder's own signal: its command, run under the lock it took, creates $Path. The wait ends
# on that file or on the holder's exit; the timeout only guards a hung process (a PowerShell
# start plus placement and the lock under full-suite load took longer than the old 30 s).
function Wait-File([string]$Path, $Process, [string]$Tag, [int]$Seconds = 180) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    while ([DateTime]::UtcNow -lt $deadline -and !(Test-Path $Path) -and !($Process -and $Process.HasExited)) { Start-Sleep -Milliseconds 100 }
    if (Test-Path $Path) { return $true }
    $state = if (!$Process) { 'no process' } elseif ($Process.HasExited) { "exited $($Process.ExitCode)" } else { "running after $Seconds s" }
    [Console]::Out.WriteLine("  holder $Tag $state; stdout: $(((Read-LiveText "$tmp\$Tag.out") -replace '\s+', ' ').Trim()) stderr: $(((Read-LiveText "$tmp\$Tag.out.err") -replace '\s+', ' ').Trim())")
    return $false
}

. "$repo/tools/trio/lock.ps1"
. "$repo/tools/trio/pool.ps1"

try {
    # ---- guard on injected readings (in process) ----
    $sample = Get-Content -Raw $resources | ConvertFrom-Json
    $g = Test-TrioPoolGuard $sample 1
    $c = $g.resources.commit
    Check ($c.otherUse -eq 20000 -and $c.capacity -eq 75000 -and $c.predicted -eq 44000 -and $c.predictedPercent -eq 58.7 -and $c.ok) "commit: capacity = limit - other (75000), predicted 44000 = 58.7% ok ($($c | ConvertTo-Json -Compress))"
    $gpu = $g.resources.gpu
    Check ($gpu.capacity -eq 30000 -and $gpu.predicted -eq 30000 -and $gpu.predictedPercent -eq 100 -and !$gpu.ok) "gpu: capacity 30000, predicted 30000 = 100% refused ($($gpu | ConvertTo-Json -Compress))"
    $r = $g.resources.resident
    Check ($r.otherUse -eq 30000 -and $r.capacity -eq 35000 -and $r.predictedPercent -eq 34.3) "resident: other use = used - project (30000), capacity 35000 ($($r | ConvertTo-Json -Compress))"
    Check (!$g.allowed -and $g.reasons.Count -eq 1 -and $g.reasons[0] -cmatch '\Agpu: predicted 30000MB of capacity 30000MB = 100\.0% > 60%') "refusal names the resource and the numbers ($($g.reasons))"
    Check ($g.cost.source -cmatch 'running gpuMB' -and $g.cost.gpuMB -eq 15000 -and $g.cost.commitMB -eq 22000) "a running set above the floor sets the cost ($($g.cost.source))"
    $none = [pscustomobject]@{ sets = [pscustomobject]@{} }
    Check ((Get-TrioPoolSetCost $none).source -ceq 'floor 960x540/960x540' -and (Get-TrioPoolSetCost $none).commitMB -eq 11300) 'no running set: the floor of the render setting (commit 11.3 GB at 960x540)'
    $sample.gpuUsedMB = 15000; $sample.gpuTotalMB = 64000  # no foreign use on a larger card: 30000 of 64000 = 47 %
    Check ((Test-TrioPoolGuard $sample 1).allowed) 'with less foreign GPU use one more set is allowed'
    Check (!(Test-TrioPoolGuard $sample 2).allowed) 'two more sets are not'
    # A set being started (active, nothing loaded yet) counts as a full set: set 2 active, no use measured.
    $sample.active = @(1, 2)
    $pad = Test-TrioPoolGuard $sample 1
    Check ($pad.paddedSets -contains 2 -and $pad.resources.gpu.predicted -eq 45000 -and !$pad.allowed) "a starting set counts at the full cost (gpu predicted 45000 of 64000, padded $($pad.paddedSets -join ','))"
    $sample.active = @(1)
    Check ((Get-TrioPoolPort 1) -eq 27780 -and (Get-TrioPoolPort 2) -eq 27790 -and (Get-TrioPoolStore 2) -ceq "$base-2" -and (Get-TrioPoolIndex "$base-2\") -eq 2 -and !(Get-TrioPoolIndex "$tmp\other")) 'set ports and stores'

    # ---- render settings (pool-wide render.json) and the floor per setting ----
    Check ((Get-TrioRenderKey) -ceq '960x540/960x540') 'default render: 960x540'
    '{"server":"native","guest":"native"}' | Set-Content "$base\render.json"
    Check ((Get-TrioRenderKey) -ceq 'native/native' -and !(Get-TrioRenderOptions 'server').Count) 'render native: no launch options'
    '{"server":"960x540","guest":"960x540"}' | Set-Content "$base\render.json"
    Check (((Get-TrioRenderOptions 'guest2') -join ' ') -ceq '/X=960 /Y=540 /WindowX=960 /WindowY=540' -and (Get-TrioRenderKey) -ceq '960x540/960x540') "render 960x540: /X /Y /WindowX /WindowY ($((Get-TrioRenderOptions 'guest2') -join ' '))"
    $c540 = Get-TrioPoolSetCost $none
    Check ($c540.gpuMB -eq 4400 -and $c540.commitMB -eq 11300 -and $c540.source -ceq 'floor 960x540/960x540') "960x540 floor: gpu 4400, commit 11300 ($($c540.source))"
    '{"server":"1111x555","guest":"native"}' | Set-Content "$base\render.json"
    Check ((Get-TrioPoolSetCost $none).gpuMB -eq 14600) 'a setting without a measured floor uses the native floor'
    Check ((Test-TrioRenderValue '960x540') -and (Test-TrioRenderValue 'native') -and !(Test-TrioRenderValue '96x54') -and !(Test-TrioRenderValue 'big')) 'render values: WxH or native'
    Remove-Item "$base\render.json"

    # ---- sustained over and the reaper (injected clock) ----
    $t0 = [DateTime]::UtcNow
    $over = @(0, 20, 40, 60) | ForEach-Object { [pscustomobject]@{ at = $t0.AddSeconds($_).ToString('o'); over = @('gpu') } }
    Check ((Get-TrioPoolSustainedOver $over $t0.AddSeconds(60)) -ceq 'gpu') 'over the limit in every sample for 60 s: sustained'
    $gap = @($over[0], $over[1], [pscustomobject]@{ at = $t0.AddSeconds(40).ToString('o'); over = @() }, $over[3])
    Check (!(Get-TrioPoolSustainedOver $gap $t0.AddSeconds(60)).Count) 'one sample under the limit: not sustained'
    Check (!(Get-TrioPoolSustainedOver @($over[2], $over[3]) $t0.AddSeconds(60)).Count) 'too few samples: not sustained'
    $busy = Enter-TrioLock "$base-2" 'busy' 0 $PID $null -ExpectSeconds 60
    $reap = Invoke-TrioPoolReap $over $t0.AddSeconds(60)
    Check ($null -eq $reap.set -and !(Test-Path "$base-2\fake-stopped.txt")) 'a busy extra set is not reaped'
    $null = Exit-TrioLock "$base-2" $busy.token
    $reap = Invoke-TrioPoolReap $over $t0.AddSeconds(60)
    Check ($reap.set -eq 2 -and (Test-Path "$base-2\fake-stopped.txt") -and !(Test-Path "$base\fake-stopped.txt")) "an idle extra set is reaped, the main set is not ($($reap | ConvertTo-Json -Compress))"
    Check (!(Test-Path "$base-2\lock.json") -and ((Get-Content "$base\pool-events.txt") -join ' ') -cmatch 'reap set=2 over=gpu') 'the reaper releases the set and logs it'
    $reap = Invoke-TrioPoolReap $over $t0.AddSeconds(60)
    Check ($null -eq $reap.set) 'nothing left to reap: the main set stays'
    Remove-Item "$base-2\fake-stopped.txt"

    # ---- placement (processes) ----
    # 1. Main free: a run goes to the main set.
    Clear-Steps
    $r = Invoke-Trio @('run', '--owner', 'p1', '--expect', '5m', '--cmd', "Set-Content -LiteralPath '$tmp\root1.txt' -Value `$env:H2T_TRIO_ROOT")
    Check ($r.code -eq 0 -and $r.json.trio -eq 1 -and (Get-Content "$tmp\root1.txt") -ceq $base) "main idle: placed on trio 1, the command sees its store ($($r.json.placed))"
    Check ((Steps $base)[0] -ceq 'take p1' -and !(Steps "$base-2").Count) 'only set 1 ran steps'

    # 2. Main held (a multi-step hold of this shell): the next run goes to set 2, same command line.
    $hold = Start-TrioJob @('run', '--owner', 'holder', '--expect', '5m', '--cmd', "New-Item -ItemType File '$tmp\holding.txt' | Out-Null; while (!(Test-Path '$tmp\go.txt')) { Start-Sleep -Milliseconds 100 }") 'hold'
    Check (Wait-File "$tmp\holding.txt" $hold 'hold') 'holder runs on a set'
    $held = Read-TrioLockFile (Get-TrioLockPath $base)
    Check ($held.owner -ceq 'holder') "holder holds set 1 ($($held.owner))"
    Clear-Steps
    $r = Invoke-Trio @('run', '--owner', 'p2', '--expect', '5m', '--cmd', "Set-Content -LiteralPath '$tmp\root2.txt' -Value `$env:H2T_TRIO_ROOT")
    Check ($r.code -eq 0 -and $r.json.trio -eq 2 -and (Get-Content "$tmp\root2.txt") -ceq "$base-2") "set 1 held: placed on trio 2 ($($r.json.placed))"
    Check ((Steps "$base-2") -join ' | ' -cmatch '\Atake p2 \| health ok \| reset safe .*release p2\z' -and !(Steps $base).Count) "set 2 ran the steps, set 1 untouched ($((Steps "$base-2") -join ' | '))"
    Check ((Read-TrioLockFile (Get-TrioLockPath $base)).owner -ceq 'holder' -and !(Test-Path "$base-2\lock.json")) 'set 2 released; set 1 still held by the holder (locks independent)'

    # 3. --trio 1 while held: refused at once, naming the holder.
    $r = Invoke-Trio @('run', '--owner', 'p3', '--expect', '5m', '--trio', '1', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -cmatch 'trio is held by holder') "--trio 1 while held: refused ($($r.text.Substring(0, [Math]::Min(160, $r.text.Length))))"

    # 4. Both held: refused at once, naming both holders; --wait takes whichever frees first.
    $hold2 = Start-TrioJob @('run', '--owner', 'holder2', '--expect', '5m', '--cmd', "New-Item -ItemType File '$tmp\holding2.txt' | Out-Null; while (!(Test-Path '$tmp\go2.txt')) { Start-Sleep -Milliseconds 100 }") 'hold2'
    Check (Wait-File "$tmp\holding2.txt" $hold2 'hold2') 'second holder runs'
    Check ((Read-TrioLockFile (Get-TrioLockPath "$base-2")).owner -ceq 'holder2') 'second holder placed on set 2'
    $r = Invoke-Trio @('run', '--owner', 'p4', '--expect', '5m', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -cmatch 'trio is held by holder .*trio 2 holder2') "both held, no --wait: refused naming both ($($r.text.Substring(0, [Math]::Min(200, $r.text.Length))))"
    $waiter = Start-TrioJob @('run', '--owner', 'p5', '--expect', '5m', '--wait', '300', '--cmd', 'exit 0') 'waiter'
    # Explicit signal, no timing: set 2 is released only once the waiter says it waits (its stderr
    # line). A fixed pause let a slow-starting waiter (full-suite load) arrive after the release and
    # take set 2 without waiting, so the line never came (P4/perseat full runs).
    $said = ''
    $until = [DateTime]::UtcNow.AddSeconds(180)
    while ([DateTime]::UtcNow -lt $until -and !$waiter.HasExited -and $said -cnotmatch 'waiting up to .* for any trio set') {
        $said = (Read-LiveText "$tmp\waiter.out.err") -replace '\s+', ' '
        Start-Sleep -Milliseconds 100
    }
    Check (!$waiter.HasExited -and $said -cmatch 'waiting up to .* for any trio set') "the waiter waits while both are held and says for whom ($($said.Substring(0, [Math]::Min(160, $said.Length))))"
    New-Item -ItemType File "$tmp\go2.txt" | Out-Null
    $null = $hold2.WaitForExit(180000); $null = $waiter.WaitForExit(180000)
    $w = Read-Job 'waiter'
    Check ($waiter.ExitCode -eq 0 -and $w.trio -eq 2) "the waiter took set 2 when it freed (code $($waiter.ExitCode), trio $($w.trio))"

    # 5. Growth: set 2 stopped and the guard refuses -> no start, the refusal is read back.
    New-Item -ItemType File "$base-2\fake-stopped.txt" | Out-Null
    Set-Resources -OtherGpuMB 2000   # one more set: gpu 100 %
    Clear-Steps
    $r = Invoke-Trio @('run', '--owner', 'p6', '--expect', '5m', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -cmatch 'resource guard refuses one more trio set .*gpu: predicted 30000MB of capacity 30000MB = 100\.0% > 60%') "guard refuses the stopped set ($($r.text.Substring(0, [Math]::Min(260, $r.text.Length))))"
    Check (!(Steps "$base-2").Count -and (Test-Path "$base-2\fake-stopped.txt")) 'nothing started'
    Check (((Get-Content "$base\pool-events.txt") -join ' ') -cmatch 'refused set=2 owner=p6 gpu: predicted') 'the refusal is in pool-events.txt'
    $r = Invoke-Trio @('run', '--owner', 'p7', '--expect', '5m', '--trio', '2', '--cmd', 'exit 0')
    Check ($r.code -ne 0 -and $r.text -cmatch 'resource guard refuses') '--trio 2 (stopped) is refused by the guard too'
    # The guard allows: the run starts set 2 (the health check restarts the stopped set) and runs there.
    Set-Resources -OtherGpuMB 0 -GpuTotalMB 64000 -Active @(1)   # gpu 30000 of 64000
    Clear-Steps
    $r = Invoke-Trio @('run', '--owner', 'p8', '--expect', '5m', '--cmd', 'exit 0')
    Check ($r.code -eq 0 -and $r.json.trio -eq 2 -and $r.json.placed -cmatch 'new set 2 \(start; guard allowed\)') "guard allows: the stopped set 2 is taken and started ($($r.json.placed))"
    # 6. Both held again and the guard allows: a new set 3 is prepared (fake) and used.
    $hold2 = Start-TrioJob @('run', '--owner', 'holder3', '--expect', '5m', '--trio', '2', '--cmd', "New-Item -ItemType File '$tmp\holding3.txt' | Out-Null; while (!(Test-Path '$tmp\go3.txt')) { Start-Sleep -Milliseconds 100 }") 'hold3'
    Check (Wait-File "$tmp\holding3.txt" $hold2 'hold3') 'set 2 held again (--trio 2)'
    Clear-Steps
    $r = Invoke-Trio @('run', '--owner', 'p9', '--expect', '5m', '--cmd', 'exit 0')
    Check ($r.code -eq 0 -and $r.json.trio -eq 3 -and (Steps "$base-3")[0] -ceq 'prepare 3') "a new set 3 is prepared and used ($($r.json.placed); $((Steps "$base-3") -join ' | '))"

    # 7. Pinned (H2T_TRIO_ROOT set, as inside a run or a test of its own store): no placement.
    $env:H2T_TRIO_ROOT = "$base-3"
    $r = Invoke-Trio @('run', '--owner', 'p10', '--expect', '5m', '--cmd', 'exit 0')
    Check ($r.code -eq 0 -and $r.json.placed -ceq 'pinned' -and $r.json.trio -eq 3) "H2T_TRIO_ROOT pins the store ($($r.json.placed))"
    Remove-Item Env:\H2T_TRIO_ROOT

    # 8. A multi-step hold placed on an extra set: later commands of the same shell find it.
    New-Item -ItemType File "$tmp\go3.txt" | Out-Null
    $null = $hold2.WaitForExit(180000)
    $r = Invoke-Trio @('reload', '--owner', 'multi', '--expect', '5m')
    Check ($r.code -eq 0 -and $r.json.trio -eq 2 -and $r.json.lock.owner -ceq 'multi') "reload --owner placed on trio 2 while set 1 is held ($($r.json.trio))"
    $r = Invoke-Trio @('lock')
    Check ($r.json.owner -ceq 'multi') "trio lock from the same shell reads set 2's hold ($($r.json.owner))"
    $r = Invoke-Trio @('release', '--owner', 'multi')
    Check ($r.json.released -eq $true -and !(Test-Path "$base-2\lock.json")) 'release from the same shell frees set 2'

    # 9. Pool status lists the sets and the guard.
    $r = Invoke-Trio @('pool', 'status')
    Check ($r.code -eq 0 -and @($r.json.sets).Count -eq 3 -and $r.json.sets[0].lock.owner -ceq 'holder' -and $r.json.sets[1].idle -and $null -ne $r.json.guard.allowed) "pool status: three sets, holders, guard ($(@($r.json.sets).Count))"
    New-Item -ItemType File "$tmp\go.txt" | Out-Null
    $null = $hold.WaitForExit(180000)
    Check ($hold.ExitCode -eq 0 -and (Read-Job 'hold').trio -eq 1) 'the first holder ended on set 1'
} finally {
    foreach ($f in 'go.txt', 'go2.txt', 'go3.txt') { New-Item -ItemType File "$tmp\$f" -ErrorAction SilentlyContinue | Out-Null }
    # The holders end on their go files: wait for them (bounded) before removing their directory.
    foreach ($p in $hold, $hold2, $waiter) { if ($p) { $null = $p.WaitForExit(60000) } }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "$($failures.Count) failure(s)"; exit 1 }
Write-Output 'all trio pool checks passed'
