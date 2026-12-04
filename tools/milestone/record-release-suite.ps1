# Reusable per-version full-story & co-op video recorder (Headless Authority + 2-Window Layout).
# Runs all 7 live story/co-op suites sequentially inside the trio lock, records pure 2-guest
# top-and-bottom (guests-stack, 960x1080) or side-by-side (guests, 1920x540) MP4s, extracts
# 2 clear keyframes per chapter, probes dimensions/codec/duration with ffprobe, samples headless
# authority VRAM/RAM footprint, verifies real Saved Games zero-touch, and writes a per-version
# release manifest so every release can archive and upload its own fresh gameplay video set.
#
# Usage:
#   # 1. Offline plan preview (zero side effects):
#   .\tools\milestone\record-release-suite.ps1 -Version v0.1.0 -Headless -DryRun
#
#   # 2. Full live 2-window vertical-stack recording pass for a release:
#   .\tools\milestone\record-release-suite.ps1 -Version v0.1.0 -Layout guests-stack -Headless `
#       -MirrorDir 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\videos'
#
#   # 3. Re-record only specific suites (or chapters) and merge into the version manifest:
#   .\tools\milestone\record-release-suite.ps1 -Version v0.1.0 -Headless -Suites speechsync,cutscenebarrier
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('\Av?[0-9A-Za-z._-]{1,32}\z')]
    [string]$Version,
    [ValidateSet('guests-stack', 'guests', 'trio')]
    [string]$Layout = 'guests-stack',
    [string[]]$Suites = @('s0s2', 's3s5', 's6s8', 's9s11', 'x', 'speechsync', 'cutscenebarrier'),
    [string[]]$Chapters = @(),
    [string]$OutDir = '',
    [string]$MirrorDir = '',
    [int]$Trio = 0,
    [switch]$Headless,
    [switch]$Publish,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
if ($Suites.Count -eq 1 -and $Suites[0] -match ',') { $Suites = @($Suites[0] -split ',' | Where-Object { $_ }) }
if ($Chapters.Count -eq 1 -and $Chapters[0] -match ',') { $Chapters = @($Chapters[0] -split ',' | Where-Object { $_ }) }
if (-not $OutDir) {
    $OutDir = Join-Path $env:USERPROFILE "Hades2Together\release-videos\$Version"
}

$expectedDims = switch ($Layout) {
    'guests-stack' { @{ w = 960;  h = 1080; text = '960x1080' } }
    'guests'       { @{ w = 1920; h = 540;  text = '1920x540' } }
    'trio'         { @{ w = 1920; h = 1080; text = '1920x1080' } }
}

$canonicalChapters = @('s0', 's1', 's2', 's3', 's4', 's5', 's6', 's7', 's8', 's9', 's10', 's11', 'x1-x5', 'speechsync', 'cutscenebarrier')

$suiteDefs = [ordered]@{
    's0s2' = [ordered]@{
        script = 'tools\milestone\live-mrun-s0s2.ps1'
        expect = '35m'
        chapters = @('s0', 's1', 's2')
        supportsOnly = $true
    }
    's3s5' = [ordered]@{
        script = 'tools\milestone\live-mrun-s3s5.ps1'
        expect = '35m'
        chapters = @('s3', 's4', 's5')
        supportsOnly = $true
    }
    's6s8' = [ordered]@{
        script = 'tools\milestone\live-mrun-s6s8.ps1'
        expect = '30m'
        chapters = @('s6', 's7', 's8')
        supportsOnly = $true
    }
    's9s11' = [ordered]@{
        script = 'tools\milestone\live-mrun-s9s11.ps1'
        expect = '30m'
        chapters = @('s9', 's10', 's11')
        supportsOnly = $true
    }
    'x' = [ordered]@{
        script = 'tools\milestone\live-mrun-x.ps1'
        expect = '20m'
        chapters = @('x1-x5')
        supportsOnly = $false
    }
    'speechsync' = [ordered]@{
        script = 'tools\trio\live-speechsync.ps1'
        expect = '15m'
        chapters = @('speechsync')
        supportsOnly = $false
    }
    'cutscenebarrier' = [ordered]@{
        script = 'tools\trio\live-cutscene-major.ps1'
        expect = '15m'
        chapters = @('cutscenebarrier')
        supportsOnly = $false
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
    $targetChapters = @($def.chapters)
    $onlyFlag = ''
    if ($Chapters.Count -gt 0) {
        $matched = @($def.chapters | Where-Object { $Chapters -contains $_ })
        if ($matched.Count -eq 0) { continue }
        $targetChapters = $matched
        if ($def.supportsOnly) {
            $onlyFlag = " -Only $($matched -join ',')"
        }
    }
    $subOut = Join-Path $OutDir "runs\$s"
    $pubFlag = if ($Publish) { ' -Publish' } else { '' }
    $cmdStr = "& '$scriptPath' -Out '$subOut'$onlyFlag$pubFlag"
    $planSteps += [ordered]@{
        suite = $s
        script = $def.script
        chapters = $targetChapters
        expect = $def.expect
        outDir = $subOut
        command = $cmdStr
    }
}

$plan = [ordered]@{
    version = $Version
    layout = $Layout
    canvas = $expectedDims.text
    headlessAuthority = [bool]$Headless
    trio = $Trio
    outDir = $OutDir
    mirrorDir = if ($MirrorDir) { $MirrorDir } else { $null }
    dryRun = [bool]$DryRun
    env = [ordered]@{
        H2T_RECORD_LAYOUT = $Layout
        H2T_TRIO_HEADLESS = if ($Headless) { '1' } else { '0' }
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

function Invoke-VideoProbe([string]$VideoPath) {
    $ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
    $jsonText = & $ffprobe -v error -select_streams v:0 -show_entries stream=width,height,codec_name -show_entries format=duration -of json $VideoPath
    if ($LASTEXITCODE -ne 0 -or -not $jsonText) {
        throw "ffprobe failed on $VideoPath"
    }
    $parsed = ($jsonText -join "`n") | ConvertFrom-Json
    $stream = @($parsed.streams)[0]
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $dur = if ($parsed.format.duration) { [math]::Round([double]::Parse("$($parsed.format.duration)", $inv), 2) } else { 0.0 }
    return [ordered]@{
        width = if ($stream) { [int]$stream.width } else { 0 }
        height = if ($stream) { [int]$stream.height } else { 0 }
        codec = if ($stream) { [string]$stream.codec_name } else { '' }
        durationSec = $dur
    }
}

function Get-FrameMeanLuma([string]$VideoPath, [double]$TimestampSec) {
    $ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $ts = $TimestampSec.ToString('F2', $inv)
    $tmpRaw = [IO.Path]::GetTempFileName()
    try {
        & $ffmpeg -v error -y -ss $ts -i $VideoPath -frames:v 1 -vf 'scale=64:72,format=gray' -f rawvideo $tmpRaw 2>$null
        if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $tmpRaw)) { return 0.0 }
        $bytes = [IO.File]::ReadAllBytes($tmpRaw)
        if ($bytes.Length -eq 0) { return 0.0 }
        $sum = 0L
        for ($i = 0; $i -lt $bytes.Length; $i++) { $sum += $bytes[$i] }
        return [math]::Round($sum / [double]$bytes.Length, 2)
    } finally {
        Remove-Item -LiteralPath $tmpRaw -Force -ErrorAction SilentlyContinue
    }
}

function Export-ChapterThumbs([string]$VideoPath, [double]$DurationSec, [string]$Chapter, [string]$ThumbsDir) {
    $ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
    $inv = [Globalization.CultureInfo]::InvariantCulture
    New-Item -ItemType Directory -Force -Path $ThumbsDir | Out-Null
    $slots = @(
        @{ suffix = '01'; candidates = @(0.30, 0.25, 0.35, 0.42, 0.18, 0.50) },
        @{ suffix = '02'; candidates = @(0.70, 0.75, 0.62, 0.82, 0.55, 0.88) }
    )
    $outList = @()
    foreach ($slot in $slots) {
        $bestTs = [math]::Max(0.5, $DurationSec * $slot.candidates[0])
        $bestLuma = -1.0
        foreach ($frac in $slot.candidates) {
            $ts = [math]::Min([math]::Max(0.2, $DurationSec * $frac), [math]::Max(0.2, $DurationSec - 0.5))
            $luma = Get-FrameMeanLuma $VideoPath $ts
            if ($luma -gt $bestLuma) {
                $bestLuma = $luma
                $bestTs = $ts
            }
            if ($luma -ge 12.0) { break }
        }
        $rel = "thumbs/$Chapter-$($slot.suffix).jpg"
        $abs = Join-Path $ThumbsDir "$Chapter-$($slot.suffix).jpg"
        $tsText = $bestTs.ToString('F2', $inv)
        & $ffmpeg -v error -y -ss $tsText -i $VideoPath -frames:v 1 -q:v 2 $abs
        if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $abs)) {
            throw "ffmpeg keyframe extraction failed for $Chapter ($rel at ${tsText}s)"
        }
        $outList += $rel
    }
    return $outList
}

function Get-SuiteRecordedVideos([string]$SubOut, [string[]]$ExpectedChapters) {
    $found = [ordered]@{}
    $vjson = Join-Path $SubOut 'videos.json'
    if (Test-Path -LiteralPath $vjson -PathType Leaf) {
        $raw = [IO.File]::ReadAllText($vjson) | ConvertFrom-Json
        foreach ($entry in @($raw)) {
            if (-not $entry) { continue }
            $chap = $null
            if ($entry.PSObject.Properties['section'] -and $entry.section) { $chap = [string]$entry.section }
            elseif ($entry.PSObject.Properties['label'] -and $entry.label) { $chap = ([string]$entry.label) -replace '\Amrun-', '' }
            $file = $null
            if ($entry.PSObject.Properties['file'] -and $entry.file) { $file = [string]$entry.file }
            elseif ($entry.PSObject.Properties['stop'] -and $entry.stop -and $entry.stop.PSObject.Properties['file']) { $file = [string]$entry.stop.file }
            if ($chap -and $file -and (Test-Path -LiteralPath $file -PathType Leaf)) {
                $found[$chap] = [ordered]@{ file = $file; ok = [bool]$entry.ok }
            }
        }
    }
    if ($found.Count -eq 0 -and $ExpectedChapters.Count -eq 1) {
        $vtxt = Join-Path $SubOut 'video.txt'
        if (Test-Path -LiteralPath $vtxt -PathType Leaf) {
            $p = ([IO.File]::ReadAllText($vtxt)).Trim()
            if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) {
                $found[$ExpectedChapters[0]] = [ordered]@{ file = $p; ok = $true }
            }
        }
    }
    return $found
}

function Sample-AuthorityFootprint([int]$SetIndex) {
    try {
        . "$Repo\tools\trio\lock.ps1"
        . "$Repo\tools\trio\pool.ps1"
        $sample = Get-TrioResourceSample
        $procs = @($sample.processes | Where-Object { $_.what -ceq 'server' -and ($SetIndex -le 0 -or $_.set -eq $SetIndex) })
        if ($procs.Count -gt 0) {
            $p = $procs[0]
            return [ordered]@{
                set = $p.set
                pid = $p.pid
                gpuDedicatedMB = $p.gpuMB
                workingSetMB = $p.residentMB
                privateCommitMB = $p.commitMB
                cpuPercent = $p.cpuPercent
                sampledAt = $sample.at
            }
        }
    } catch { }
    return $null
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$ThumbsDir = Join-Path $OutDir 'thumbs'
New-Item -ItemType Directory -Force -Path $ThumbsDir | Out-Null
if ($MirrorDir) { New-Item -ItemType Directory -Force -Path $MirrorDir | Out-Null }

$sgBefore = Get-SavedGamesSnapshot

$manifestPath = Join-Path $OutDir "release-videos-$Version.json"
$existingChapters = [ordered]@{}
$existingSuites = [ordered]@{}
$footprints = @()
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    try {
        $prev = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
        foreach ($c in @($prev.chapters)) {
            if ($c -and $c.id) { $existingChapters[[string]$c.id] = $c }
        }
        foreach ($su in @($prev.suites)) {
            if ($su -and $su.suite) { $existingSuites[[string]$su.suite] = $su }
        }
        if ($prev.headlessAuthorityFootprint -and $prev.headlessAuthorityFootprint.samples) {
            $footprints = @($prev.headlessAuthorityFootprint.samples)
        }
    } catch { }
}

function Write-ReleaseManifest([bool]$SavedGamesEqual) {
    $orderedChapters = @()
    foreach ($cid in $canonicalChapters) {
        if ($existingChapters.Contains($cid)) { $orderedChapters += $existingChapters[$cid] }
    }
    foreach ($cid in $existingChapters.Keys) {
        if ($canonicalChapters -notcontains $cid) { $orderedChapters += $existingChapters[$cid] }
    }
    $orderedSuites = @()
    foreach ($sname in $suiteDefs.Keys) {
        if ($existingSuites.Contains($sname)) { $orderedSuites += $existingSuites[$sname] }
    }
    $footprintSummary = if ($footprints.Count -gt 0) {
        [ordered]@{
            samples = $footprints
            avgGpuDedicatedMB = [math]::Round((($footprints | ForEach-Object { [double]$_.gpuDedicatedMB }) | Measure-Object -Average).Average, 1)
            avgWorkingSetMB = [math]::Round((($footprints | ForEach-Object { [double]$_.workingSetMB }) | Measure-Object -Average).Average, 1)
            avgPrivateCommitMB = [math]::Round((($footprints | ForEach-Object { [double]$_.privateCommitMB }) | Measure-Object -Average).Average, 1)
        }
    } else { $null }
    $manifest = [ordered]@{
        version = $Version
        layout = $Layout
        canvas = $expectedDims.text
        headlessAuthority = [bool]$Headless
        recordedAt = (Get-Date -Format 'o')
        savedGamesFiles = $sgBefore.Count
        savedGamesEqual = $SavedGamesEqual
        headlessAuthorityFootprint = $footprintSummary
        chapterCount = $orderedChapters.Count
        chapters = $orderedChapters
        suites = $orderedSuites
    }
    $utf8 = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 8) + "`n", $utf8)
    return $manifest
}

$prevLayout = $env:H2T_RECORD_LAYOUT
$prevHeadless = $env:H2T_TRIO_HEADLESS
$env:H2T_RECORD_LAYOUT = $Layout
$env:H2T_TRIO_HEADLESS = if ($Headless) { '1' } else { '0' }

try {
    foreach ($step in $planSteps) {
        Write-Host "=== [$Version | $Layout | headless=$([bool]$Headless)] Running suite: $($step.suite) (chapters: $($step.chapters -join ','), expect $($step.expect)) ==="
        New-Item -ItemType Directory -Force -Path $step.outDir | Out-Null
        $started = Get-Date
        $owner = "rec-$Version-$($step.suite)"
        $trioArgs = @('trio', 'run', '--owner', $owner, '--expect', $step.expect, '--wait', '3600')
        if ($Trio -gt 0) { $trioArgs += @('--trio', "$Trio") }
        $trioArgs += @('--cmd', $step.command)
        & "$Repo\tools\h2t.ps1" @trioArgs
        $code = $LASTEXITCODE
        $elapsed = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)

        $fp = Sample-AuthorityFootprint $Trio
        if ($fp) {
            $fp['afterSuite'] = $step.suite
            $footprints += $fp
            Write-Host "  [footprint] server pid=$($fp.pid) VRAM=$($fp.gpuDedicatedMB)MB RAM=$($fp.workingSetMB)MB commit=$($fp.privateCommitMB)MB"
        }

        $recorded = Get-SuiteRecordedVideos $step.outDir $step.chapters
        $suiteVideos = @()
        foreach ($chap in $step.chapters) {
            if (-not $recorded.Contains($chap)) {
                if ($code -ne 0) { continue }
                throw "Suite '$($step.suite)' produced no recorded MP4 for chapter '$chap' (checked $($step.outDir)\videos.json)."
            }
            $srcFile = $recorded[$chap].file
            $targetName = "$Version-$chap.mp4"
            $dest = Join-Path $OutDir $targetName
            Copy-Item -LiteralPath $srcFile -Destination $dest -Force

            $mirrorPath = $null
            if ($MirrorDir) {
                $mirrorPath = Join-Path $MirrorDir $targetName
                Copy-Item -LiteralPath $dest -Destination $mirrorPath -Force
            }

            $probe = Invoke-VideoProbe $dest
            if ($probe.width -ne $expectedDims.w -or $probe.height -ne $expectedDims.h) {
                throw "Video $targetName dimensions $($probe.width)x$($probe.height) do not match layout '$Layout' ($($expectedDims.text))."
            }
            if ($probe.codec -cne 'h264') {
                throw "Video $targetName codec '$($probe.codec)' is not h264."
            }
            if ($probe.durationSec -le 0) {
                throw "Video $targetName has invalid duration $($probe.durationSec)s."
            }

            $thumbs = Export-ChapterThumbs $dest $probe.durationSec $chap $ThumbsDir
            $item = Get-Item -LiteralPath $dest
            $sha = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash

            $chapObj = [ordered]@{
                id = $chap
                suite = $step.suite
                file = $targetName
                path = $dest
                mirrorPath = $mirrorPath
                sourceFile = $srcFile
                width = $probe.width
                height = $probe.height
                codec = $probe.codec
                durationSec = $probe.durationSec
                sizeBytes = [long]$item.Length
                sha256 = $sha
                thumbs = $thumbs
                ok = [bool]$recorded[$chap].ok
            }
            $existingChapters[$chap] = $chapObj
            $suiteVideos += $chapObj
            Write-Host "  [archived] $targetName ($($probe.width)x$($probe.height) $($probe.codec) $($probe.durationSec)s $([math]::Round($item.Length / 1MB, 2))MB) thumbs=$($thumbs -join ',')"
        }

        $existingSuites[$step.suite] = [ordered]@{
            suite = $step.suite
            chapters = $step.chapters
            exitCode = $code
            elapsedSec = $elapsed
            videos = @($suiteVideos | ForEach-Object { $_.file })
        }

        $null = Write-ReleaseManifest $true
        if ($code -ne 0) {
            throw "Suite '$($step.suite)' failed with exit code $code"
        }
    }
} finally {
    if ($null -eq $prevLayout) { Remove-Item Env:H2T_RECORD_LAYOUT -ErrorAction SilentlyContinue }
    else { $env:H2T_RECORD_LAYOUT = $prevLayout }
    if ($null -eq $prevHeadless) { Remove-Item Env:H2T_TRIO_HEADLESS -ErrorAction SilentlyContinue }
    else { $env:H2T_TRIO_HEADLESS = $prevHeadless }
}

$sgAfter = Get-SavedGamesSnapshot
$sgEqual = ($sgBefore.Count -eq $sgAfter.Count)
if ($sgEqual) {
    foreach ($k in $sgBefore.Keys) {
        if (-not $sgAfter.Contains($k) -or $sgAfter[$k] -ne $sgBefore[$k]) { $sgEqual = $false; break }
    }
}

$finalManifest = Write-ReleaseManifest $sgEqual
Write-Host "=== Release video manifest written: $manifestPath (chapters=$($finalManifest.chapterCount), SavedGames equal=$sgEqual) ==="
if (-not $sgEqual) { throw 'REAL SAVED GAMES CHANGED DURING RECORDING!' }
