<#
.SYNOPSIS
    Builds the Windows NSIS installer (Hades2Together-Setup.exe), portable/auto-update
    ZIP archive (Hades2Together-Launcher-v<ver>-win64.zip), and SHA-256 checksums.

.DESCRIPTION
    1. Compiles Release `h2t.exe` (CLI) and stages it as a Tauri resource so it is
       installed directly alongside `h2t-launcher.exe`.
    2. Invokes Tauri 2 CLI (`npx --yes @tauri-apps/cli@2 build --bundles nsis`) with
       a temporary config override (leaving `src-tauri/tauri.conf.json` clean for
       standard `cargo check` / `cargo test`).
    3. Copies the signed-layout NSIS installer to `<OutDir>\Hades2Together-Setup.exe`.
    4. Packages `<OutDir>\Hades2Together-Launcher-v<ver>-win64.zip` containing both
       `h2t-launcher.exe` and `h2t.exe` for atomic in-app updates and D127 rollback.
    5. Writes `.sha256` sidecars and `SHA256SUMS.txt`.

.PARAMETER OutDir
    Destination directory for built release artifacts (defaults to `launcher\dist`).
    Never commit produced `.exe` / `.zip` binaries into git.

.PARAMETER Version
    Optional version override (defaults to `[workspace.package].version` in `launcher\Cargo.toml`).

.EXAMPLE
    .\launcher\scripts\build-windows-installer.ps1 -OutDir "$env:AGENT_SERVER_TMP\h2t-installer"
#>
[CmdletBinding()]
param(
    [string]$OutDir = "",
    [string]$Version = "",
    [string]$ModBundleDir = ""
)

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LauncherDir = (Resolve-Path (Join-Path $ScriptDir '..')).Path
$TauriDir = Join-Path $LauncherDir 'src-tauri'
$CargoTomlPath = Join-Path $LauncherDir 'Cargo.toml'

if (-not $Version) {
    $tomlText = Get-Content -LiteralPath $CargoTomlPath -Raw
    if ($tomlText -match '(?m)^\s*version\s*=\s*"([^"]+)"') {
        $Version = $Matches[1]
    } else {
        throw "Could not determine workspace version from $CargoTomlPath"
    }
}

if (-not $OutDir) {
    $OutDir = Join-Path $LauncherDir 'dist'
}
$OutDirFull = [System.IO.Path]::GetFullPath($OutDir)

# Guard against accidentally writing inside retail Saved Games\Hades II
if ($OutDirFull.Replace('\', '/').ToLowerInvariant() -match 'saved games/hades ii') {
    throw "Refusing to output build artifacts inside Saved Games\Hades II: $OutDirFull"
}

New-Item -ItemType Directory -Force -Path $OutDirFull | Out-Null

$StageDir = Join-Path $OutDirFull '_tauri_stage'
if (Test-Path -LiteralPath $StageDir) {
    Remove-Item -Recurse -Force -LiteralPath $StageDir
}
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

Write-Host "[D129] Building Hades2Together v$Version Windows NSIS installer + portable ZIP..."
Write-Host "[D129] Launcher dir: $LauncherDir"
Write-Host "[D129] Output dir:   $OutDirFull"

Push-Location $LauncherDir
try {
    # 1. Build Release h2t CLI binary
    Write-Host "[D129] Step 1/4: Building Release h2t.exe (h2t-cli)..."
    & cargo build --release -p h2t-cli
    if ($LASTEXITCODE -ne 0) {
        throw "cargo build --release -p h2t-cli failed with exit code $LASTEXITCODE"
    }

    $H2tCliExe = Join-Path $LauncherDir 'target\release\h2t.exe'
    if (-not (Test-Path -LiteralPath $H2tCliExe -PathType Leaf)) {
        throw "Expected CLI binary not found at $H2tCliExe"
    }

    # 2. Write temporary Tauri config override to bundle h2t.exe (and optional mod runtime) right next to h2t-launcher.exe
    $OverrideConfigPath = Join-Path $StageDir 'tauri.bundle.override.json'
    $ResourcesMap = [ordered]@{}
    $ResourcesMap['../target/release/h2t.exe'] = 'h2t.exe'
    $ResolvedModDir = ""
    if ($ModBundleDir -and (Test-Path -LiteralPath $ModBundleDir -PathType Container)) {
        $ResolvedModDir = (Resolve-Path -LiteralPath $ModBundleDir).Path
        $ModStageForTauri = Join-Path $LauncherDir 'target\release\_mod_resource_stage'
        if (Test-Path -LiteralPath $ModStageForTauri) { Remove-Item -Recurse -Force -LiteralPath $ModStageForTauri }
        New-Item -ItemType Directory -Force -Path $ModStageForTauri | Out-Null
        Copy-Item -Path (Join-Path $ResolvedModDir '*') -Destination $ModStageForTauri -Recurse -Force
        foreach ($mf in (Get-ChildItem -LiteralPath $ModStageForTauri -Recurse -File)) {
            $rel = $mf.FullName.Substring($ModStageForTauri.Length).TrimStart('\', '/').Replace('\', '/')
            $ResourcesMap["../target/release/_mod_resource_stage/$rel"] = "mod/$rel"
        }
    }
    $OverrideObj = [ordered]@{
        bundle = [ordered]@{
            resources = $ResourcesMap
        }
    }
    $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText(
        $OverrideConfigPath,
        ($OverrideObj | ConvertTo-Json -Depth 6),
        $Utf8NoBom
    )

    # 3. Build Release h2t-launcher.exe + NSIS installer via Tauri 2 CLI
    Write-Host "[D129] Step 2/4: Building Tauri 2 Release + NSIS installer..."
    Push-Location $TauriDir
    try {
        & npx --yes @tauri-apps/cli@2 build --bundles nsis --config $OverrideConfigPath
        if ($LASTEXITCODE -ne 0) {
            throw "Tauri NSIS build failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }

    $LauncherExe = Join-Path $LauncherDir 'target\release\h2t-launcher.exe'
    if (-not (Test-Path -LiteralPath $LauncherExe -PathType Leaf)) {
        throw "Expected launcher binary not found at $LauncherExe"
    }

    $NsisBundleDir = Join-Path $LauncherDir 'target\release\bundle\nsis'
    $BuiltSetup = Get-ChildItem -LiteralPath $NsisBundleDir -Filter '*-setup.exe' -File -ErrorAction Stop |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 1
    if (-not $BuiltSetup) {
        throw "No *-setup.exe found in $NsisBundleDir"
    }

    $FinalSetupPath = Join-Path $OutDirFull 'Hades2Together-Setup.exe'
    Copy-Item -Force -LiteralPath $BuiltSetup.FullName -Destination $FinalSetupPath
    Write-Host "[D129] Copied NSIS installer -> $FinalSetupPath ($($BuiltSetup.Length) bytes)"

    # 4. Build portable / auto-updater ZIP (contains h2t-launcher.exe + h2t.exe at archive root)
    Write-Host "[D129] Step 3/4: Packaging portable/auto-update ZIP..."
    $ZipName = "Hades2Together-Launcher-v$Version-win64.zip"
    $FinalZipPath = Join-Path $OutDirFull $ZipName
    if (Test-Path -LiteralPath $FinalZipPath) {
        Remove-Item -Force -LiteralPath $FinalZipPath
    }

    $ZipStageDir = Join-Path $StageDir 'portable'
    New-Item -ItemType Directory -Force -Path $ZipStageDir | Out-Null
    Copy-Item -Force -LiteralPath $LauncherExe -Destination (Join-Path $ZipStageDir 'h2t-launcher.exe')
    Copy-Item -Force -LiteralPath $H2tCliExe -Destination (Join-Path $ZipStageDir 'h2t.exe')
    if ($ResolvedModDir) {
        $ZipModDir = Join-Path $ZipStageDir 'mod'
        New-Item -ItemType Directory -Force -Path $ZipModDir | Out-Null
        Copy-Item -Path (Join-Path $ResolvedModDir '*') -Destination $ZipModDir -Recurse -Force
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::CreateFromDirectory(
        $ZipStageDir,
        $FinalZipPath,
        [System.IO.Compression.CompressionLevel]::Optimal,
        $false
    )

    # 5. Compute SHA-256 checksums
    Write-Host "[D129] Step 4/4: Writing SHA-256 checksums..."
    $Artifacts = @(
        (Get-Item -LiteralPath $FinalSetupPath),
        (Get-Item -LiteralPath $FinalZipPath)
    )
    $SumLines = New-Object System.Collections.Generic.List[string]
    $Summary = @()
    foreach ($art in $Artifacts) {
        $hash = (Get-FileHash -LiteralPath $art.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $line = "$hash  $($art.Name)"
        $SumLines.Add($line)
        [System.IO.File]::WriteAllText("$($art.FullName).sha256", "$line`n", $Utf8NoBom)
        $Summary += [pscustomobject]@{
            Name      = $art.Name
            Bytes     = $art.Length
            Sha256    = $hash
            Path      = $art.FullName
        }
    }
    [System.IO.File]::WriteAllText(
        (Join-Path $OutDirFull 'SHA256SUMS.txt'),
        (($SumLines -join "`n") + "`n"),
        $Utf8NoBom
    )

    # Clean up temporary staging dir
    Remove-Item -Recurse -Force -LiteralPath $StageDir -ErrorAction SilentlyContinue

    Write-Host "[D129] Build completed successfully:"
    $Summary | Format-Table -AutoSize
} finally {
    Pop-Location
}
