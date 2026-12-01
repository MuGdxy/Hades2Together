# Test-only: stage one authority (serve+play) and one guest (play) Hades II
# package for two instances on this machine, or with -Topology trio a
# dedicated server (serve) and two guests (play, guest view; tools/trio,
# docs/trio.md). Never starts Hades.
# The loader and loader plugins come from the v0.0.2 Setup.exe payload.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Out,
    [Parameter(Mandatory)][string]$SetupExe,
    [string]$GameRoot = 'C:\Program Files (x86)\Steam\steamapps\common\Hades II',
    [ValidatePattern('\A[A-Za-z0-9_]+\z')][string]$Map = 'F_Reprieve01',
    [int]$PlayerPort = 27780,
    # Guest view v2 (docs/guest-view.md): the guest config sets guestView = true
    # and its play.lua also gets tools/trace/view-probe.lua.
    [switch]$GuestView,
    [ValidateSet('dual', 'trio')][string]$Topology = 'dual'
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/plugin.ps1"
$LoaderHash = '0DCDA10241F337ADA6B41E9EE5E9AD1D30D4F03795386B388A8EBB24D8A6A6FB'  # v0.0.2 Ship/d3d12.dll
$repo = (Get-Item "$PSScriptRoot/../..").FullName
$game = (Resolve-Path -LiteralPath $GameRoot).Path.TrimEnd('\')
$outPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)
if (Test-Path -LiteralPath $outPath) { throw 'Use a fresh output directory.' }
if ($outPath.StartsWith("$game\", [StringComparison]::OrdinalIgnoreCase)) { throw 'Place the packages outside the game directory.' }
$parent = Get-Item -LiteralPath (Split-Path $outPath -Parent)
for ($directory = $parent; $directory; $directory = $directory.Parent) {
    if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Output must have a physical parent: $($directory.FullName)" }
}
foreach ($path in "$game/Ship/Hades2.exe", "$game/Content/Maps/$Map.map_text", "$game/Content/Maps/bin/$Map.thing_bin") {
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing retail file: $path" }
}

# Read the payload zip appended to Setup.exe without running the installer.
Add-Type -AssemblyName System.IO.Compression
$bytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $SetupExe).Path)
$eocd = -1
for ($i = $bytes.Length - 22; $i -ge [Math]::Max(0, $bytes.Length - 65557); $i--) {
    if ($bytes[$i] -eq 0x50 -and $bytes[$i + 1] -eq 0x4B -and $bytes[$i + 2] -eq 5 -and $bytes[$i + 3] -eq 6) { $eocd = $i; break }
}
if ($eocd -lt 0) { throw 'Setup.exe has no appended payload archive.' }
$start = $eocd - [BitConverter]::ToUInt32($bytes, $eocd + 12) - [BitConverter]::ToUInt32($bytes, $eocd + 16)
$stream = [IO.MemoryStream]::new($bytes, [int]$start, [int]($bytes.Length - $start))
$archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read)
function Get-PayloadBytes([string]$Name) {
    $entry = $archive.GetEntry($Name)
    if (!$entry) { throw "Setup payload lacks $Name" }
    $reader = $entry.Open(); $copy = New-Object IO.MemoryStream
    try { $reader.CopyTo($copy) } finally { $reader.Dispose() }
    return ,$copy.ToArray()
}
$loader = Get-PayloadBytes 'Ship/d3d12.dll'
$sha = [Security.Cryptography.SHA256]::Create()
if (([BitConverter]::ToString($sha.ComputeHash($loader)) -replace '-') -ne $LoaderHash) { throw 'Setup.exe does not carry the v0.0.2 loader.' }
$dependencies = @($archive.Entries | Where-Object {
    $_.FullName -match '\AReturnOfModding/(plugins/(Hell2Modding-GLOBAL|LuaENVY-ENVY)/|config/)' -and $_.Name })

$utf8 = New-Object Text.UTF8Encoding($false)
$build = Get-DualBuild $repo
$roles = if ($Topology -ceq 'trio') { $script:TrioPluginRoles } else { $script:DualPluginRoles }
if ($Topology -ceq 'trio') { $GuestView = [switch]$true }
$root = (New-Item -ItemType Directory -Path $outPath).FullName
foreach ($name in $roles.Keys) {
    $spec = $roles[$name]
    $instance = (New-Item -ItemType Directory "$root/$name").FullName
    $ship = (New-Item -ItemType Directory "$instance/Ship").FullName
    $content = (New-Item -ItemType Directory "$instance/Content").FullName
    Get-ChildItem -LiteralPath "$game/Ship" -File | Copy-Item -Destination $ship
    [IO.File]::WriteAllBytes("$ship/d3d12.dll", $loader)
    foreach ($entry in $dependencies) {
        $target = Join-Path $ship $entry.FullName
        $null = New-Item -ItemType Directory (Split-Path $target -Parent) -Force
        [IO.File]::WriteAllBytes($target, (Get-PayloadBytes $entry.FullName))
    }
    foreach ($item in Get-ChildItem -LiteralPath "$game/Content") {
        if ($item.Name -eq 'Scripts') {
            $scripts = (New-Item -ItemType Directory "$content/Scripts").FullName
            Get-ChildItem -LiteralPath $item.FullName -File | Copy-Item -Destination $scripts
        } elseif ($item.PSIsContainer) {
            $null = New-Item -ItemType Junction -Path "$content/$($item.Name)" -Target $item.FullName
        } else { Copy-Item -LiteralPath $item.FullName -Destination $content }
    }
    # Hide the loader's log console so only the game windows share the screen.
    # The loader fills in the remaining settings with their defaults.
    [IO.File]::WriteAllText("$ship/ReturnOfModding/config/Hell2Modding-Hell2Modding-General.cfg",
        "[Logging]`r`n`r`nConsole Enabled = false`r`n", $utf8)
    $plugins = "$ship/ReturnOfModding/plugins"
    $plugin = "$plugins/MuGdxy-Hades2Together"
    # src/, config.lua, the probes and the dual_*.lua helpers (tools/dual/plugin.ps1,
    # shared with dual reload).
    $files = Get-DualPluginFiles $repo $name $PlayerPort ([bool]$GuestView) $build
    $null = Write-DualPluginFiles $plugin $files
    $heartbeat = (New-Item -ItemType Directory "$plugins/H2T-DualProbe").FullName
    Copy-Item "$PSScriptRoot/heartbeat/main.lua", "$PSScriptRoot/heartbeat/manifest.json" $heartbeat
    $null = New-Item -ItemType Directory "$instance/profile/Hades2Together" -Force
}
$archive.Dispose()
if ($Topology -ceq 'trio') {
    $prepared = [ordered]@{
        Root = $root; Topology = 'trio'; Map = $Map; GuestView = $true; Endpoint = "127.0.0.1:$PlayerPort"
        ProxyPorts = [ordered]@{ guest1 = $PlayerPort + 1; guest2 = $PlayerPort + 2 }; LoaderSha256 = $LoaderHash
        SetupSha256 = (Get-FileHash -LiteralPath $SetupExe).Hash
        Server = "$root\server"; Guest1 = "$root\guest1"; Guest2 = "$root\guest2"
    }
    [IO.File]::WriteAllText("$root/trio.json", ($prepared | ConvertTo-Json), $utf8)
} else {
    $prepared = [ordered]@{
        Root = $root; Map = $Map; GuestView = [bool]$GuestView; Endpoint = "127.0.0.1:$PlayerPort"; ProxyPort = $PlayerPort + 1; LoaderSha256 = $LoaderHash
        SetupSha256 = (Get-FileHash -LiteralPath $SetupExe).Hash
        Authority = "$root\authority"; Guest = "$root\guest"
    }
    [IO.File]::WriteAllText("$root/dual.json", ($prepared | ConvertTo-Json), $utf8)
}
[pscustomobject]$prepared
