# Test-only: stage one authority (serve+play) and one guest (play) Hades II
# package for two instances on this machine. Never starts Hades.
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
    [switch]$GuestView
)
$ErrorActionPreference = 'Stop'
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

function Replace-Once([string]$Text, [string]$Pattern, [string]$Replacement, [string]$Label) {
    $anchor = [regex]$Pattern
    if ($anchor.Matches($Text).Count -ne 1) { throw "Unsupported source layout: $Label" }
    return $anchor.Replace($Text, $Replacement, 1)
}
$utf8 = New-Object Text.UTF8Encoding($false)
$defaults = [IO.File]::ReadAllText("$repo/src/config.lua")
$roles = [ordered]@{
    authority = @{ Role = 'serve+play'; Name = 'Host'; Probe = 'authority/server.lua'; Anchor = '(?m)^return Server\s*\z'; Snippet = 'authority-probe.lua' }
    guest = @{ Role = 'play'; Name = 'Guest'; Probe = 'client/play.lua'; Anchor = '(?m)^return Play\s*\z'; Snippet = 'guest-probe.lua' }
}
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
    Copy-Item -LiteralPath "$repo/src" -Destination $plugin -Recurse
    # The guest connects through the latency relay (tools/dual/latency.py, started
    # by dual start on PlayerPort + 1; dual latency sets its delay, 0 by default).
    $port = if ($name -eq 'guest') { $PlayerPort + 1 } else { $PlayerPort }
    $config = "local config = (function()`n$defaults`nend)()`nconfig.role = `"$($spec.Role)`"`nconfig.playerName = `"$($spec.Name)`"`n" +
        "config.playerPort = $port`nconfig.bindAddress = `"127.0.0.1`"`nconfig.serverAddress = `"127.0.0.1`"`nreturn config`n"
    # The authority accepts the seatless trace recorder (tools/trace).
    if ($spec.Role -ceq 'serve+play') { $config = $config.Replace("return config`n", "config.allowWatch = true`nreturn config`n") }
    if ($GuestView -and $name -eq 'guest') { $config = $config.Replace("return config`n", "config.guestView = true`nreturn config`n") }
    [IO.File]::WriteAllText("$plugin/config.lua", $config, $utf8)
    $probeFile = "$plugin/$($spec.Probe)"
    $snippet = [IO.File]::ReadAllText("$PSScriptRoot/$($spec.Snippet)")
    $text = Replace-Once ([IO.File]::ReadAllText($probeFile)) $spec.Anchor ($snippet.Replace('$', '$$') + "`n" + '$0') "$($spec.Probe) return"
    if ($GuestView -and $name -eq 'guest') {
        $viewProbe = [IO.File]::ReadAllText("$repo/tools/trace/view-probe.lua")
        $text = Replace-Once $text $spec.Anchor ($viewProbe.Replace('$', '$$') + "`n" + '$0') 'client/play.lua return (view probe)'
    }
    [IO.File]::WriteAllText($probeFile, $text, $utf8)
    # dual god / dual enter helper for the authority probe (imported as dual_god.lua).
    if ($spec.Role -ceq 'serve+play') { Copy-Item -LiteralPath "$PSScriptRoot/god.lua" -Destination "$plugin/dual_god.lua" }
    # Hit attribution for h2t.ps1 bots (imported as dual_hits.lua, docs/bots.md).
    if ($spec.Role -ceq 'serve+play') { Copy-Item -LiteralPath "$PSScriptRoot/hits.lua" -Destination "$plugin/dual_hits.lua" }
    # Stock UseMouse switch for h2t.ps1 bots, both instances (imported as dual_aim.lua, docs/bots.md).
    Copy-Item -LiteralPath "$PSScriptRoot/aim.lua" -Destination "$plugin/dual_aim.lua"
    $heartbeat = (New-Item -ItemType Directory "$plugins/H2T-DualProbe").FullName
    Copy-Item "$PSScriptRoot/heartbeat/main.lua", "$PSScriptRoot/heartbeat/manifest.json" $heartbeat
    $null = New-Item -ItemType Directory "$instance/profile/Hades2Together" -Force
}
$archive.Dispose()
$prepared = [ordered]@{
    Root = $root; Map = $Map; GuestView = [bool]$GuestView; Endpoint = "127.0.0.1:$PlayerPort"; ProxyPort = $PlayerPort + 1; LoaderSha256 = $LoaderHash
    SetupSha256 = (Get-FileHash -LiteralPath $SetupExe).Hash
    Authority = "$root\authority"; Guest = "$root\guest"
}
[IO.File]::WriteAllText("$root/dual.json", ($prepared | ConvertTo-Json), $utf8)
[pscustomobject]$prepared
