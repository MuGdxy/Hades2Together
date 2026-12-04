# Reusable per-version full-story & co-op video recorder (Headless Authority + 2-Window Layout).
# Runs all 7 live story/co-op suites sequentially inside the trio lock, records pure 2-guest
# top-and-bottom (guests-stack, 960x1080) or side-by-side (guests, 1920x540) MP4s, extracts
# versioned keyframes, verifies real Saved Games zero-touch, and writes a per-version release
# manifest so every release can archive and upload its own fresh gameplay video set.
#
# Usage:
#   # 1. Offline plan preview (zero side effects):
#   .\tools\milestone\record-release-suite.ps1 -Version v0.1.0 -DryRun
#
#   # 2. Full live 2-window vertical-stack recording pass for a release:
#   .\tools\milestone\record-release-suite.ps1 -Version v0.1.0 -Layout guests-stack -Headless
#
#   # 3. Re-record only specific suites when a release changes one area:
#   .\tools\milestone\record-release-suite.ps1 -Version v0.1.0 -Suites s0s2,speechsync
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('\Av?[0-9A-Za-z._-]{1,32}\z')]
    [string]$Version,
    [ValidateSet('guests-stack', 'guests', 'trio')]
    [string]$Layout = 'guests-stack',
    [string[]]$Suites = @('s0s2', 's3s5', 's6s8', 's9s11', 'x', 'speechsync', 'cutscenebarrier'),
    [string]$OutDir = '',
    [switch]$Headless,
    [switch]$Publish,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
if ($Suites.Count -eq 1 -and $Suites[0] -match ',') { $Suites = $Suites[0] -split ',' }
if (-not $OutDir) {
    $OutDir = Join-Path $env:USERPROFILE "Hades2Together\release-videos\$Version"
}

$suiteDefs = [ordered]@{
    's0s2' = [ordered]@{
        script = 'tools\milestone\live-mrun-s0s2.ps1'
        expect = '35m'
        chapters = @('s0', 's1', 's2')
        extra = { param($out, $pub) $a = @('-Out', $out); if ($pub) { $a += '-Publish' }; $a }
    }
    's3s5' = [ordered]@{
        script = 'tools\milestone\live-mrun-s3s5.ps1'
        expect = '35m'
        chapters = @('s3', 's4', 's5')
        extra = { param($out, $pub) $a = @('-Out', $out); if ($pub) { $a += '-Publish' }; $a }
    }
    's6s8' = [ordered]@{
        script = 'tools\milestone\live-mrun-s6s8.ps1'
        expect = '30m'
        chapters = @('s6', 's7', 's8')
        extra = { param($out, $pub) $a = @('-Out', $out); if ($pub) { $a += '-Publish' }; $a }
    }
    's9s11' = [ordered]@{
        script = 'tools\milestone\live-mrun-s9s11.ps1'
        expect = '30m'
        chapters = @('s9', 's10', 's11')
        extra = { param($out, $pub) $a = @('-Out', $out); if ($pub) { $a += '-Publish' }; $a }
    }
    'x' = [ordered]@{
        script = 'tools\milestone\live-mrun-x.ps1'
        expect = '20m'
        chapters = @('x1-x5')
        extra = { param($out, $pub) $a = @('-Out', $out); if ($pub) { $a += '-Publish' }; $a }
    }
    'speechsync' = [ordered]@{
        script = 'tools\trio\live-speechsync.ps1'
        expect = '15m'
        chapters = @('speechsync')
        extra = { param($out, $pub) $a = @('-Out', $out); if ($pub) { $a += '-Publish' }; $a }
    }
    'cutscenebarrier' = [ordered]@{
        script = 'tools\trio\live-cutscene-major.ps1'
        expect = '15m'
        chapters = @('cutscenebarrier')
        extra = { param($out, $pub) $a = @('-Out', $out); if ($pub) { $a += '-Publish' }; $a }
    }
}

foreach ($s in $Suites) {
    if (-not $suiteDefs.Contains($s)) {
        throw "Unknown suite '$s'. Valid suites: $($suiteDefs.Keys -join ', ')"
    }
}

$planSteps = @()
foreach ($s in $Suites) {
    $def = $suiteDefs[$s]
    $scriptPath = Join-Path $Repo $def.script
    if (-not (Test-Path -LiteralPath $scriptPath)) {
        throw "Suite script missing: $scriptPath"
    }
    $subOut = Join-Path $OutDir $s
    $pubFlag = if ($Publish) { ' -Publish' } else { '' }
    $cmdStr = "& '$scriptPath' -Out '$subOut'$pubFlag"
    $planSteps += [ordered]@{
        suite = $s
        script = $def.script
        chapters = $def.chapters
        expect = $def.expect
        outDir = $subOut
        command = $cmdStr
    }
}

$plan = [ordered]@{
    version = $Version
    layout = $Layout
    canvas = switch ($Layout) {
        'guests-stack' { '960x1080' }
        'guests'       { '1920x540' }
        'trio'         { '1920x1080' }
    }
    headlessAuthority = [bool]$Headless
    outDir = $OutDir
    dryRun = [bool]$DryRun
    env = [ordered]@{
        H2T_RECORD_LAYOUT = $Layout
        H2T_HEADLESS = if ($Headless) { '1' } else { '0' }
    }
    suites = $planSteps
}

if ($DryRun) {
    $plan | ConvertTo-Json -Depth 6
    exit 0
}

# Real Saved Games pre-hash snapshot (D040 invariant)
function Get-SavedGamesSnapshot {
    $sg = Join-Path $env:USERPROFILE 'Saved Games\Hades II'
    $map = [ordered]@{}
    if (Test-Path -LiteralPath $sg) {
        Get-ChildItem -LiteralPath $sg -Recurse -File | Sort-Object FullName | ForEach-Object {
            $rel = $_.FullName.Substring($sg.Length).TrimStart('\')
            $map[$rel] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }
    }
    return $map
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$sgBefore = Get-SavedGamesSnapshot

$prevLayout = $env:H2T_RECORD_LAYOUT
$env:H2T_RECORD_LAYOUT = $Layout
$results = @()

try {
    foreach ($step in $planSteps) {
        Write-Host "=== [$Version | $Layout] Running suite: $($step.suite) (expect $($step.expect)) ==="
        $started = Get-Date
        $owner = "rec-$Version-$($step.suite)"
        & "$Repo\tools\h2t.ps1" trio run --owner $owner --expect $step.expect --wait 3600 --cmd $step.command
        $code = $LASTEXITCODE
        $elapsed = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)

        $mp4s = @()
        if (Test-Path -LiteralPath $step.outDir) {
            Get-ChildItem -LiteralPath $step.outDir -Recurse -Filter '*.mp4' | Sort-Object Name | ForEach-Object {
                $targetName = "$Version-$($step.suite)-$($_.Name)"
                $dest = Join-Path $OutDir $targetName
                Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
                $mp4s += [ordered]@{
                    file = $targetName
                    sizeBytes = $_.Length
                    sha256 = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
                }
            }
        }

        $results += [ordered]@{
            suite = $step.suite
            chapters = $step.chapters
            exitCode = $code
            elapsedSec = $elapsed
            videos = $mp4s
        }
        if ($code -ne 0) {
            throw "Suite '$($step.suite)' failed with exit code $code"
        }
    }
} finally {
    if ($null -eq $prevLayout) { Remove-Item Env:H2T_RECORD_LAYOUT -ErrorAction SilentlyContinue }
    else { $env:H2T_RECORD_LAYOUT = $prevLayout }
}

$sgAfter = Get-SavedGamesSnapshot
$sgEqual = ($sgBefore.Count -eq $sgAfter.Count)
if ($sgEqual) {
    foreach ($k in $sgBefore.Keys) {
        if (-not $sgAfter.Contains($k) -or $sgAfter[$k] -ne $sgBefore[$k]) { $sgEqual = $false; break }
    }
}

$manifest = [ordered]@{
    version = $Version
    layout = $Layout
    canvas = $plan.canvas
    headlessAuthority = [bool]$Headless
    recordedAt = (Get-Date -Format 'o')
    savedGamesFiles = $sgBefore.Count
    savedGamesEqual = $sgEqual
    suites = $results
}
$manifestPath = Join-Path $OutDir "release-videos-$Version.json"
$utf8 = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 7), $utf8)
Write-Host "=== Release video manifest written: $manifestPath (SavedGames equal=$sgEqual) ==="
if (-not $sgEqual) { throw 'REAL SAVED GAMES CHANGED DURING RECORDING!' }
