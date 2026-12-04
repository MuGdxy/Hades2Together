# D111 / M5.1 + M5.2：本地无头/极简权威端一键启动器（支持 -WithClient 单机开房与 -DryRun）
#
# 功能：
#   1. 组合 docs/research/headless-authority.md §1.4 验证过的全部引擎低开销 CLI 开关；
#   2. 自动注入 H2T_SAVED_GAMES_DIR（隔离临时目录，绝不修改真实 Saved Games\Hades II）、
#      H2T_INSTANCE_ID、H2T_HEADLESS=1 等环境变量；
#   3. 探活权威内置 HTTP /api/status 并采集启动耗时、RAM、VRAM、CPU 与引擎日志指标；
#   4. 支持 -WithClient 一键本地开房模式：后台拉起低显存隐藏无头权威端，等待 /api/status
#      就绪后，紧接着拉起玩家正常前台客机本体自动连上 127.0.0.1:27780（客户端强制
#      H2T_HEADLESS=0 保持原版全画质/全音效）。
#
# 安全红线：绝不修改原版 Hades2.exe，绝不触碰 SteamStub .bind，绝不写入真实 Saved Games\Hades II。

[CmdletBinding()]
param(
    [string]$ShipDir = 'C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship',
    [string]$ClientShipDir = '',
    [string]$WorkDir = '',
    [string]$InstanceId = '',
    [ValidateSet('headless', 'baseline')][string]$ProfilePreset = 'headless',
    [int]$PlayerPort = 27780,
    [string]$WebBind = '127.0.0.1',
    [int]$WebPort = 27781,
    [int]$TargetFps = 60,
    [int]$MaxWorkerThreads = 2,
    [bool]$DisableAudio = $true,
    [bool]$DisableBinks = $true,
    [bool]$UseLowResAssets = $true,
    [bool]$AllowWarp = $true,
    [bool]$NoMinimizePause = $true,
    [bool]$AppUpdatePump = $true,
    [bool]$NullRender = $true,
    [bool]$NullTexture = $true,
    [bool]$HideAuthorityWindow = $true,
    [string]$DirectLoadMap = '',
    [string]$RenderResolution = '',
    [switch]$RecordAssets,
    [switch]$WithClient,
    [switch]$WaitForClientExit,
    [int]$ReadyTimeoutSeconds = 90,
    [int]$SettleSeconds = 8,
    [int]$SampleCount = 5,
    [int]$SampleIntervalSeconds = 2,
    [switch]$CloseRetailMutex,
    [switch]$StopAfterSample,
    [string]$OutJson = '',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

function Get-RealSavedGamesDir {
    $realProfile = [Environment]::GetFolderPath('UserProfile')
    if (-not $realProfile) { $realProfile = $env:USERPROFILE }
    return Join-Path $realProfile 'Saved Games\Hades II'
}

function Get-SavedGamesSnapshot([string]$Dir) {
    $rows = [ordered]@{}
    if (Test-Path -LiteralPath $Dir -PathType Container) {
        $files = Get-ChildItem -LiteralPath $Dir -Recurse -File | Sort-Object FullName
        foreach ($f in $files) {
            $rel = $f.FullName.Substring($Dir.Length).TrimStart('\', '/')
            $rows[$rel] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
        }
    }
    return [ordered]@{
        directory = $Dir
        fileCount = $rows.Count
        hashes = $rows
    }
}

function Compare-SavedGamesSnapshots($Before, $After) {
    if ($Before.fileCount -ne $After.fileCount) {
        return [ordered]@{ equal = $false; beforeCount = $Before.fileCount; afterCount = $After.fileCount; reason = 'fileCount changed' }
    }
    foreach ($k in $Before.hashes.Keys) {
        if (-not $After.hashes.Contains($k) -or $After.hashes[$k] -cne $Before.hashes[$k]) {
            return [ordered]@{ equal = $false; beforeCount = $Before.fileCount; afterCount = $After.fileCount; changedFile = $k }
        }
    }
    return [ordered]@{ equal = $true; beforeCount = $Before.fileCount; afterCount = $After.fileCount }
}

function Build-AuthorityCliArgs {
    $argsList = New-Object System.Collections.Generic.List[string]
    if ($ProfilePreset -eq 'baseline') {
        $argsList.Add('/windowed')
        $argsList.Add('/NoBorder=true')
        $argsList.Add('/RequireFocusToUpdate=false')
        $argsList.Add('/AllowSaveLoad=false')
        $argsList.Add('/EnableCloudSaves=false')
        $argsList.Add('/UseAnalytics=false')
        $argsList.Add('/CheckForCrashReports=false')
        $argsList.Add('/AssetErrorAsserts=false')
        $argsList.Add('/ShowSaveErrors=false')
        $argsList.Add('/ShowLogFileError=false')
        $argsList.Add('/alternateloglocation=true')
    } else {
        $argsList.Add('/windowed')
        $argsList.Add('/NoBorder=true')
        $argsList.Add('/VSync=false')
        $argsList.Add("/FpsLimit=$TargetFps")
        $argsList.Add('/RequireFocusToUpdate=false')
        $argsList.Add(('/DisableAudio=' + ($(if ($DisableAudio) { 'true' } else { 'false' }))))
        $argsList.Add(('/DisableBinks=' + ($(if ($DisableBinks) { 'true' } else { 'false' }))))
        $argsList.Add(('/UseLowResAssets=' + ($(if ($UseLowResAssets) { 'true' } else { 'false' }))))
        $argsList.Add('/AutoDetectLowResAssets=false')
        $argsList.Add('/MSAA=false')
        $argsList.Add('/DrawBloom=false')
        $argsList.Add('/DrawBlur=false')
        $argsList.Add('/DrawLights=false')
        $argsList.Add('/DrawGround=false')
        $argsList.Add('/DrawColorGrading=false')
        $argsList.Add('/DrawHealthFX=false')
        $argsList.Add('/LightAndShadowEffect=false')
        $argsList.Add('/EnableVfx=false')
        $argsList.Add('/ShowUIAnimations=false')
        $argsList.Add('/VfxFrameCap=0')
        $argsList.Add('/PermanentVfxCap=0')
        $argsList.Add('/SecondaryEffectsFrameCap=0')
        $argsList.Add('/SfxFrameCap=0')
        $argsList.Add('/Max3DShadows=0')
        $argsList.Add('/AllowSaveLoad=false')
        $argsList.Add('/EnableCloudSaves=false')
        $argsList.Add('/UseAnalytics=false')
        $argsList.Add('/CheckForCrashReports=false')
        $argsList.Add('/AssetErrorAsserts=false')
        $argsList.Add('/ShowSaveErrors=false')
        $argsList.Add('/ShowLogFileError=false')
        $argsList.Add("/MaxWorkerThreads=$MaxWorkerThreads")
        $argsList.Add('/skipzpass')
        $argsList.Add('/alternateloglocation=true')
    }

    if ($DirectLoadMap) {
        $argsList.Add("/DirectLoad=$DirectLoadMap")
        $argsList.Add('/DirectLoadShell=false')
    }
    if ($RenderResolution -and $RenderResolution -match '\A(\d+)x(\d+)\z') {
        $rw = $Matches[1]; $rh = $Matches[2]
        $argsList.Add("/X=$rw")
        $argsList.Add("/Y=$rh")
        $argsList.Add("/WindowX=$rw")
        $argsList.Add("/WindowY=$rh")
    }
    if ($RecordAssets) {
        $argsList.Add('/recordassets')
    }
    return @($argsList.ToArray())
}

function Build-ClientCliArgs {
    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add('/windowed')
    $argsList.Add('/RequireFocusToUpdate=false')
    $argsList.Add('/alternateloglocation=true')
    return @($argsList.ToArray())
}

function Resolve-EffectiveWorkDir([string]$Requested, [string]$Id) {
    if ($Requested) {
        return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Requested)
    }
    $base = if ($env:AGENT_SERVER_TMP) { $env:AGENT_SERVER_TMP } else { [IO.Path]::GetTempPath() }
    return Join-Path $base ("h2t-headless-" + $Id)
}

function Get-ProcessFootprint([int]$TargetPid, [int]$LogicalCores) {
    $gpuMB = 0.0
    try {
        foreach ($c in (Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples) {
            if ($c.InstanceName -cmatch "\Apid_${TargetPid}_") {
                $gpuMB += ($c.CookedValue / 1MB)
            }
        }
    } catch {}
    $wsMB = 0.0; $commitMB = 0.0; $cpuPct = 0.0
    try {
        $perf = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Filter "IDProcess = $TargetPid" -ErrorAction SilentlyContinue
        if ($perf) {
            $wsMB = [double]$perf.WorkingSet / 1MB
            $commitMB = [double]$perf.PrivateBytes / 1MB
            $cpuPct = [double]$perf.PercentProcessorTime / [Math]::Max(1, $LogicalCores)
        }
    } catch {}
    if ($wsMB -le 0) {
        $proc = Get-Process -Id $TargetPid -ErrorAction SilentlyContinue
        if ($proc) {
            $wsMB = [double]$proc.WorkingSet64 / 1MB
            $commitMB = [double]$proc.PrivateMemorySize64 / 1MB
        }
    }
    return [ordered]@{
        gpuDedicatedMB = [Math]::Round($gpuMB, 1)
        workingSetMB = [Math]::Round($wsMB, 1)
        privateCommitMB = [Math]::Round($commitMB, 1)
        cpuPercent = [Math]::Round($cpuPct, 2)
    }
}

function Probe-AuthWebStatus([string]$Url) {
    try {
        $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
        if ($resp.StatusCode -eq 200) {
            $parsed = $null
            try { $parsed = $resp.Content | ConvertFrom-Json } catch {}
            return [ordered]@{ ok = $true; statusCode = 200; data = $parsed }
        }
        return [ordered]@{ ok = $false; statusCode = [int]$resp.StatusCode }
    } catch {
        return [ordered]@{ ok = $false; error = $_.Exception.Message }
    }
}

# ---- Assemble deterministic launch plan --------------------------------------

$effectiveId = if ($InstanceId) { $InstanceId } else { 'auth-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') }
if ($effectiveId -cnotmatch '\A[A-Za-z0-9._-]{1,64}\z') {
    throw "Invalid -InstanceId '$effectiveId': expected 1..64 ASCII [A-Za-z0-9._-]."
}

$workRoot = Resolve-EffectiveWorkDir $WorkDir $effectiveId
$authSavedGames = Join-Path $workRoot 'authority\SavedGames'
$authProfile = Join-Path $workRoot 'authority\profile'
$authExe = Join-Path $ShipDir 'Hades2.exe'
$statusUrl = "http://${WebBind}:${WebPort}/api/status"
$connectTarget = "127.0.0.1:${PlayerPort}"
$authCliArgs = Build-AuthorityCliArgs

$authEnv = [ordered]@{
    SteamAppId                     = '1145350'
    USERPROFILE                    = $authProfile
    H2T_SAVED_GAMES_DIR            = $authSavedGames
    H2T_INSTANCE_ID                = $effectiveId
    H2T_HEADLESS                   = $(if ($ProfilePreset -eq 'headless') { '1' } else { '0' })
    H2T_HEADLESS_ALLOW_WARP        = $(if ($ProfilePreset -eq 'headless' -and $AllowWarp) { '1' } else { '0' })
    H2T_HEADLESS_NO_MINIMIZE_PAUSE = $(if ($ProfilePreset -eq 'headless' -and $NoMinimizePause) { '1' } else { '0' })
    H2T_HEADLESS_APP_UPDATE_PUMP   = $(if ($ProfilePreset -eq 'headless' -and $AppUpdatePump) { '1' } else { '0' })
    H2T_HEADLESS_NULL_RENDER       = $(if ($ProfilePreset -eq 'headless' -and $NullRender) { '1' } else { '0' })
    H2T_HEADLESS_NULL_TEXTURE      = $(if ($ProfilePreset -eq 'headless' -and $NullTexture) { '1' } else { '0' })
    H2T_HEADLESS_TARGET_FPS        = "$TargetFps"
    H2T_SAMPLER_SCRATCH_SHIP       = $ShipDir
    rom_enabled                    = 'true'
    rom_modding_root_folder        = $ShipDir
}

$clientPlan = $null
if ($WithClient) {
    $effectiveClientShip = if ($ClientShipDir) { $ClientShipDir } else { $ShipDir }
    $clientSavedGames = Join-Path $workRoot 'client\SavedGames'
    $clientProfile = Join-Path $workRoot 'client\profile'
    $clientPlan = [ordered]@{
        enabled                    = $true
        exe                        = Join-Path $effectiveClientShip 'Hades2.exe'
        workingDir                 = $effectiveClientShip
        args                       = Build-ClientCliArgs
        connectTarget              = $connectTarget
        waitAuthorityStatusUrl     = $statusUrl
        autoStopAuthorityOnExit    = [bool]$WaitForClientExit
        windowStyle                = 'Normal'
        savedGamesDir              = $clientSavedGames
        env                        = [ordered]@{
            SteamAppId              = '1145350'
            USERPROFILE             = $clientProfile
            H2T_SAVED_GAMES_DIR     = $clientSavedGames
            H2T_INSTANCE_ID         = "${effectiveId}_client"
            H2T_HEADLESS            = '0'
            H2T_SERVER_ADDRESS      = '127.0.0.1'
            H2T_PLAYER_PORT         = "$PlayerPort"
            H2T_SAMPLER_SCRATCH_SHIP = $effectiveClientShip
            rom_enabled             = 'true'
            rom_modding_root_folder = $effectiveClientShip
        }
    }
}

$plan = [ordered]@{
    mode           = $(if ($DryRun) { 'dry-run' } else { 'live' })
    preset         = $ProfilePreset
    instanceId     = $effectiveId
    workDir        = $workRoot
    realSavedGames = Get-RealSavedGamesDir
    authority      = [ordered]@{
        exe             = $authExe
        workingDir      = $ShipDir
        args            = $authCliArgs
        env             = $authEnv
        statusUrl       = $statusUrl
        playerEndpoint  = $connectTarget
        savedGamesDir   = $authSavedGames
        windowStyle     = $(if ($HideAuthorityWindow -and $ProfilePreset -eq 'headless') { 'Hidden' } else { 'Normal' })
    }
    client         = $clientPlan
}

if ($DryRun) {
    $json = $plan | ConvertTo-Json -Depth 6
    if ($OutJson) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $outDir = Split-Path -Parent $OutJson
        if ($outDir) { $null = New-Item -ItemType Directory -Path $outDir -Force }
        [IO.File]::WriteAllText($OutJson, $json + "`n", $utf8NoBom)
    }
    Write-Output $json
    exit 0
}

# ---- Live launch with Saved Games integrity guard ----------------------------

if (-not (Test-Path -LiteralPath $authExe -PathType Leaf)) {
    throw "Authority executable not found: $authExe"
}
if ($WithClient -and -not (Test-Path -LiteralPath $clientPlan.exe -PathType Leaf)) {
    throw "Client executable not found: $($clientPlan.exe)"
}

$realSavedDir = Get-RealSavedGamesDir
$savedBefore = Get-SavedGamesSnapshot $realSavedDir

$null = New-Item -ItemType Directory -Path (Join-Path $authSavedGames 'Hades II') -Force
$null = New-Item -ItemType Directory -Path (Join-Path $authProfile 'Hades2Together') -Force
if ($WithClient) {
    $null = New-Item -ItemType Directory -Path (Join-Path $clientPlan.savedGamesDir 'Hades II') -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $clientPlan.env.USERPROFILE 'Hades2Together') -Force
}

$dualMutexScript = Join-Path $PSScriptRoot '..\dual\mutex.ps1'
if ($CloseRetailMutex -and (Test-Path -LiteralPath $dualMutexScript -PathType Leaf)) {
    . $dualMutexScript
}

function Start-ProcessWithEnv([string]$ExePath, [string]$WorkingDir, [string[]]$ArgList, $EnvMap, [string]$WindowStyle) {
    $savedProcEnv = @{}
    foreach ($k in $EnvMap.Keys) {
        $savedProcEnv[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
        [Environment]::SetEnvironmentVariable($k, [string]$EnvMap[$k], 'Process')
    }
    try {
        return Start-Process -FilePath $ExePath -WorkingDirectory $WorkingDir -ArgumentList $ArgList -WindowStyle $WindowStyle -PassThru
    } finally {
        foreach ($k in $savedProcEnv.Keys) {
            [Environment]::SetEnvironmentVariable($k, $savedProcEnv[$k], 'Process')
        }
    }
}

$logicalCores = [int](Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
$startedAt = [DateTime]::UtcNow
$authProc = $null
$clientProc = $null
$result = [ordered]@{
    preset          = $ProfilePreset
    instanceId      = $effectiveId
    statusUrl       = $statusUrl
    playerEndpoint  = $connectTarget
    pid             = $null
    readySeconds    = $null
    authWebReady    = $false
    authWebSummary  = $null
    samples         = @()
    averages        = $null
    logFacts        = $null
    client          = $null
    savedGamesCheck = $null
    error           = $null
}

try {
    $authWindowStyle = if ($HideAuthorityWindow -and $ProfilePreset -eq 'headless' -and $NoMinimizePause) { 'Hidden' } else { 'Normal' }
    $authProc = Start-ProcessWithEnv $authExe $ShipDir $authCliArgs $authEnv $authWindowStyle
    $result.pid = $authProc.Id

    if ($CloseRetailMutex -and (Get-Command Close-DualMutex -ErrorAction SilentlyContinue)) {
        $mutexDeadline = [DateTime]::UtcNow.AddSeconds(45)
        while ([DateTime]::UtcNow -lt $mutexDeadline -and -not $authProc.HasExited) {
            $closed = @(Close-DualMutex $authProc.Id)
            if ($closed.Count -gt 0) { break }
            Start-Sleep -Milliseconds 150
        }
    }

    # Wait for /api/status HTTP 200 readiness
    $deadline = [DateTime]::UtcNow.AddSeconds($ReadyTimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline -and -not $authProc.HasExited) {
        $probe = Probe-AuthWebStatus $statusUrl
        if ($probe.ok) {
            $result.authWebReady = $true
            $result.readySeconds = [Math]::Round(([DateTime]::UtcNow - $startedAt).TotalSeconds, 2)
            $result.authWebSummary = $probe.data
            break
        }
        Start-Sleep -Milliseconds 500
    }

    if ($authProc.HasExited) {
        $result.error = "Authority exited early with code $($authProc.ExitCode)"
    } elseif (-not $result.authWebReady) {
        $result.error = "Authority /api/status not ready within ${ReadyTimeoutSeconds}s"
    }

    # Optional -WithClient: once authority /api/status is ready, launch player's normal foreground client
    if ($WithClient -and $result.authWebReady -and -not $authProc.HasExited) {
        $clientProc = Start-ProcessWithEnv $clientPlan.exe $clientPlan.workingDir $clientPlan.args $clientPlan.env 'Normal'
        $result.client = [ordered]@{
            launched      = $true
            pid           = $clientProc.Id
            connectTarget = $connectTarget
        }
    }

    # Collect resource footprint samples
    if (-not $authProc.HasExited) {
        if ($SettleSeconds -gt 0) { Start-Sleep -Seconds $SettleSeconds }
        $sampleList = @()
        for ($i = 0; $i -lt $SampleCount; $i++) {
            if ($authProc.HasExited) { break }
            $fp = Get-ProcessFootprint $authProc.Id $logicalCores
            $fp['atUtc'] = [DateTime]::UtcNow.ToString('o')
            $sampleList += [pscustomobject]$fp
            if ($i + 1 -lt $SampleCount) { Start-Sleep -Seconds $SampleIntervalSeconds }
        }
        $result.samples = $sampleList
        if ($sampleList.Count -gt 0) {
            $result.averages = [ordered]@{
                gpuDedicatedMB  = [Math]::Round((($sampleList | Measure-Object -Property gpuDedicatedMB -Average).Average), 1)
                workingSetMB    = [Math]::Round((($sampleList | Measure-Object -Property workingSetMB -Average).Average), 1)
                privateCommitMB = [Math]::Round((($sampleList | Measure-Object -Property privateCommitMB -Average).Average), 1)
                cpuPercent      = [Math]::Round((($sampleList | Measure-Object -Property cpuPercent -Average).Average), 2)
            }
        }
    }

    # Inspect Hades II.log in ShipDir or isolated SavedGames dir
    $logPath = Join-Path $ShipDir 'Hades II.log'
    if (-not (Test-Path -LiteralPath $logPath -PathType Leaf)) {
        $altLog = Join-Path $authSavedGames 'Hades II\Hades II.log'
        if (Test-Path -LiteralPath $altLog -PathType Leaf) { $logPath = $altLog }
    }
    if (Test-Path -LiteralPath $logPath -PathType Leaf) {
        try {
            $fs = [IO.File]::Open($logPath, 'Open', 'Read', 'ReadWrite')
            try { $logText = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
            $presetM = [regex]::Matches($logText, 'Set GraphicsQualityPreset: (\S+)') | Select-Object -Last 1
            $vpM = [regex]::Matches($logText, 'VIEWPORT: X: \d+\s+Y: \d+ W: (\d+) H: (\d+)') | Select-Object -Last 1
            $pkgM = [regex]::Matches($logText, 'Using 720p packages because [^\r\n]*') | Select-Object -Last 1
            $loadedMB = (([regex]::Matches($logText, 'Package Loaded: \S+ (\d+)Mb') | ForEach-Object { [int]$_.Groups[1].Value }) | Measure-Object -Sum).Sum
            $result.logFacts = [ordered]@{
                preset        = $(if ($presetM) { $presetM.Groups[1].Value } else { $null })
                viewport      = $(if ($vpM) { "$($vpM.Groups[1].Value)x$($vpM.Groups[2].Value)" } else { $null })
                packagesNote  = $(if ($pkgM) { $pkgM.Value } else { $null })
                loadedPkgMB   = $loadedMB
                audioDisabled = ($logText -match 'DisableAudio|disabling audio')
                binksDisabled = ($logText -match 'DisableBinks')
            }
        } catch {}
    }

    if ($WithClient -and $WaitForClientExit -and $clientProc -and -not $clientProc.HasExited) {
        $clientProc.WaitForExit()
    }
} finally {
    if ($StopAfterSample -or ($WithClient -and $WaitForClientExit)) {
        if ($authProc -and -not $authProc.HasExited) {
            try { $authProc.Kill(); $null = $authProc.WaitForExit(10000) } catch {}
        }
    }
    $savedAfter = Get-SavedGamesSnapshot $realSavedDir
    $result.savedGamesCheck = Compare-SavedGamesSnapshots $savedBefore $savedAfter
}

$outText = $result | ConvertTo-Json -Depth 6
if ($OutJson) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $outDir = Split-Path -Parent $OutJson
    if ($outDir) { $null = New-Item -ItemType Directory -Path $outDir -Force }
    [IO.File]::WriteAllText($OutJson, $outText + "`n", $utf8NoBom)
}
Write-Output $outText
if ($result.savedGamesCheck -and -not $result.savedGamesCheck.equal) {
    throw "CRITICAL: Real Saved Games\Hades II was modified!"
}
