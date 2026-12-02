# Test-only: the staged MuGdxy-Hades2Together plugin of one dual instance as
# a map of relative path -> bytes. prepare.ps1 writes all of it; dual reload
# writes only what differs from the running package, so the loader (which
# watches last-write times) reruns main.lua -> src/reload.lua.
# Dot-source this file.

# Three instances (tools/trio, docs/trio.md, D048): a dedicated server that
# seats nobody and two equal guests; each guest has its own latency relay.
$script:TrioPluginRoles = [ordered]@{
    # Test environment durations (D039/D053): an exit vote times out after 1 s.
    server = @{ Role = 'serve'; Name = 'Server'; Probe = 'authority/server.lua'; Anchor = '(?m)^return Server\s*\z'; Snippet = 'authority-probe.lua'
        Config = [ordered]@{ exitVoteSeconds = 1 } }
    guest1 = @{ Role = 'play'; Name = 'Guest1'; Probe = 'client/play.lua'; Anchor = '(?m)^return Play\s*\z'; Snippet = 'guest-probe.lua'; ProxyOffset = 1 }
    guest2 = @{ Role = 'play'; Name = 'Guest2'; Probe = 'client/play.lua'; Anchor = '(?m)^return Play\s*\z'; Snippet = 'guest-probe.lua'; ProxyOffset = 2 }
}

function Get-DualPluginReplace([string]$Text, [string]$Pattern, [string]$Replacement, [string]$Label) {
    $anchor = [regex]$Pattern
    if ($anchor.Matches($Text).Count -ne 1) { throw "Unsupported source layout: $Label" }
    return $anchor.Replace($Text, $Replacement, 1)
}

# The commit of the repository the plugin comes from; "+dirty" when src/ or
# tools/dual/ or the staged milestone modules have uncommitted changes.
function Get-DualBuild([string]$Repo) {
    $commit = (& git -C $Repo rev-parse HEAD 2>$null)
    if (!$commit) { $commit = 'unknown' }
    $dirty = (& git -C $Repo status --porcelain -- src tools/dual tools/testpkg tools/milestone/state.lua tools/milestone/persist.lua tools/milestone/boss.lua tools/milestone/hub.lua tools/trace/view-probe.lua 2>$null)
    if ($dirty) { $commit = "$commit+dirty" }
    return $commit
}

# Name: server | guest1 | guest2 (trio). Returns
# an ordered map relative path -> byte[].
# Overrides: config key -> number, after the role's Config (trio config set).
function Get-DualPluginFiles([string]$Repo, [string]$Name, [int]$PlayerPort, [bool]$GuestView, [string]$Build, $Overrides) {
    $spec = $script:TrioPluginRoles[$Name]
    if (!$spec) { throw "Unknown dual instance $Name." }
    $authority = $spec.Role -ceq 'serve'
    $utf8 = New-Object Text.UTF8Encoding($false)
    $src = (Get-Item -LiteralPath "$Repo/src").FullName
    $files = [ordered]@{}
    foreach ($file in Get-ChildItem -LiteralPath $src -Recurse -File) {
        $files[$file.FullName.Substring($src.Length + 1).Replace('\', '/')] = [IO.File]::ReadAllBytes($file.FullName)
    }
    $defaults = [IO.File]::ReadAllText("$src/config.lua")
    # A guest connects through its latency relay (tools/dual/latency.py, started
    # by dual/trio start on PlayerPort + ProxyOffset; latency sets its delay, 0 by default).
    $port = if ($spec.Role -ceq 'play') { $PlayerPort + $spec.ProxyOffset } else { $PlayerPort }
    $config = "local config = (function()`n$defaults`nend)()`nconfig.role = `"$($spec.Role)`"`nconfig.playerName = `"$($spec.Name)`"`n" +
        "config.playerPort = $port`nconfig.bindAddress = `"127.0.0.1`"`nconfig.serverAddress = `"127.0.0.1`"`nreturn config`n"
    # The authority accepts the seatless trace recorder (tools/trace) and avoids the guest1 relay port (+1) for authWeb (+3).
    if ($authority) { $config = $config.Replace("return config`n", "config.allowWatch = true`nconfig.webPort = $($PlayerPort + 3)`nreturn config`n") }
    # The test package (D029, tools/testpkg -> test/*.lua): env kill-all, enter and
    # the own-input.txt CLI. The release mod (thunderstore.toml copies src/ only) has neither.
    $config = $config.Replace("return config`n", "config.testPackage = true`nreturn config`n")
    # Guest diagnostics (view-status.txt) for the test readbacks; off in the release.
    $config = $config.Replace("return config`n", "config.diagnostics = true`nreturn config`n")
    foreach ($file in Get-ChildItem -LiteralPath "$Repo/tools/testpkg" -Filter '*.lua' -File) {
        $files["test/$($file.Name)"] = [IO.File]::ReadAllBytes($file.FullName)
    }
    $settings = [ordered]@{}
    if ($spec.Config) { foreach ($key in $spec.Config.Keys) { $settings[$key] = $spec.Config[$key] } }
    if ($Overrides -and $authority) { foreach ($key in @($Overrides.Keys)) { $settings[$key] = $Overrides[$key] } }
    foreach ($key in $settings.Keys) {
        if ($key -cnotmatch '\A[A-Za-z]\w{0,40}\z' -or $settings[$key] -isnot [ValueType]) { throw "Bad config override $key." }
        $value = ([double]$settings[$key]).ToString([Globalization.CultureInfo]::InvariantCulture)
        $config = $config.Replace("return config`n", "config.$key = $value`nreturn config`n")
    }
    $files['config.lua'] = $utf8.GetBytes($config)
    $snippet = [IO.File]::ReadAllText("$PSScriptRoot/$($spec.Snippet)")
    $text = Get-DualPluginReplace ([IO.File]::ReadAllText("$src/$($spec.Probe)")) $spec.Anchor ($snippet.Replace('$', '$$') + "`n" + '$0') "$($spec.Probe) return"
    if ($spec.Role -ceq 'play') {
        $viewProbe = [IO.File]::ReadAllText("$Repo/tools/trace/view-probe.lua")
        $text = Get-DualPluginReplace $text $spec.Anchor ($viewProbe.Replace('$', '$$') + "`n" + '$0') 'client/play.lua return (view probe)'
    }
    $files[$spec.Probe] = $utf8.GetBytes($text)
    if ($authority) {
        # dual god / dual enter helper, hit attribution (docs/bots.md) and
        # dual reset / checkpoint (docs/dual-instance.md) for the authority probe.
        $files['dual_god.lua'] = [IO.File]::ReadAllBytes("$PSScriptRoot/god.lua")
        $files['dual_hits.lua'] = [IO.File]::ReadAllBytes("$PSScriptRoot/hits.lua")
        $files['dual_reset.lua'] = [IO.File]::ReadAllBytes("$PSScriptRoot/reset.lua")
        # The night's room records of a CLI-built night (docs/milestone.md section 1, doorfid).
        $files['dual_night.lua'] = [IO.File]::ReadAllBytes("$PSScriptRoot/night.lua")
        $files['dual_night_doors.lua'] = [IO.File]::ReadAllBytes("$PSScriptRoot/night_doors.lua")
        # Milestone pre-states and checkpoint files (docs/milestone.md, M0 G2/G3).
        $files['dual_state.lua'] = [IO.File]::ReadAllBytes("$Repo/tools/milestone/state.lua")
        $files['dual_persist.lua'] = [IO.File]::ReadAllBytes("$Repo/tools/milestone/persist.lua")
        # Guardian phases and the run-clear screen (docs/milestone.md section 7, M0 G8/G9).
        $files['dual_boss.lua'] = [IO.File]::ReadAllBytes("$Repo/tools/milestone/boss.lua")
        # The Crossroads pre-state: a night's end and the hub doors (docs/milestone.md section 8, M0 G4).
        $files['dual_hub.lua'] = [IO.File]::ReadAllBytes("$Repo/tools/milestone/hub.lua")
        # Seat-context research probe (docs/research/seat-context.md).
        $files['dual_seatctx.lua'] = [IO.File]::ReadAllBytes("$PSScriptRoot/seatctx.lua")
    }
    # Stock UseMouse switch (authority) and readback (guest) for h2t.ps1 trio bots (docs/bots.md).
    $files['dual_aim.lua'] = [IO.File]::ReadAllBytes("$PSScriptRoot/aim.lua")
    # Window language switch and readback (D065, docs/trio.md).
    $files['dual_lang.lua'] = [IO.File]::ReadAllBytes("$PSScriptRoot/lang.lua")
    # Last: every sync changes it, so a dual reload always reruns main.lua.
    $synced = [DateTime]::UtcNow.ToString('o')
    $files['dual_build.lua'] = $utf8.GetBytes("return { commit = `"$Build`", synced = `"$synced`" }`n")
    return $files
}

# Mirrors the package into the plugin: writes the files that differ (all when
# the plugin is new) and first deletes every .lua file the package no longer
# has, with the directories that end up empty (a sync from another branch
# layout must not leave, e.g., test/init.lua or ready.lua behind). Files that
# are not Lua (the installed manifest.json) stay. Returns the relative paths
# written, dual_build.lua last; a deleted path is listed as "-<path>" before them.
function Write-DualPluginFiles([string]$Plugin, $Files, [scriptblock]$OnStep = $null) {
    $written = @()
    $null = New-Item -ItemType Directory -Path $Plugin -Force
    $root = (Get-Item -LiteralPath $Plugin).FullName.TrimEnd([char]92, [char]47)
    # The sync is atomic for the loader (scale: three "reload failed" on a half-synced package,
    # e.g. hack/game.lua importing hack/seat_world.lua not written yet): sync.hold (its os.time)
    # makes every loader rerun of main.lua during the sync a no-op ("Lua reload deferred");
    # the hold goes away once every file is in place, and dual_build.lua is written after
    # that, so exactly one rerun loads the complete package. $OnStep { param($Step) } is
    # called after each file operation (tests/dual_sync.ps1 plays the loader there).
    $hold = Join-Path $root 'sync.hold'
    [IO.File]::WriteAllText($hold, "$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())")
    try {
        if ($OnStep) { & $OnStep 'hold' }
        # The loader reruns the main.lua on disk, so which main.lua is there during the sync
        # decides whether a rerun waits. A package whose main.lua knows the hold puts it in right
        # after the hold, before any delete or write: every later rerun waits, even when the
        # package being replaced comes from a branch whose main.lua does not know the hold. A
        # package whose main.lua does not know it (an older branch) puts it in last, just before
        # the hold goes away: the main.lua on disk until then is the old one, and when the new one
        # reruns, every other file is already in place.
        $mainKnowsHold = $Files.Contains('main.lua') -and [Text.Encoding]::UTF8.GetString([byte[]]$Files['main.lua']).Contains('sync.hold')
        if ($mainKnowsHold -and (Write-DualPluginFile $Plugin 'main.lua' $Files['main.lua'])) {
            $written += 'main.lua'
            if ($OnStep) { & $OnStep 'main.lua' }
        }
        $keep = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($relative in @($Files.Keys)) { $null = $keep.Add($relative.Replace([char]92, [char]47)) }
        foreach ($file in @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.lua')) {
            $relative = $file.FullName.Substring($root.Length + 1).Replace([char]92, [char]47)
            if (!$keep.Contains($relative)) {
                Remove-Item -LiteralPath $file.FullName -Force
                $written += "-$relative"
                if ($OnStep) { & $OnStep "-$relative" }
            }
        }
        foreach ($dir in @(Get-ChildItem -LiteralPath $root -Recurse -Directory | Sort-Object { $_.FullName.Length } -Descending)) {
            if (!(Get-ChildItem -LiteralPath $dir.FullName -Force)) { Remove-Item -LiteralPath $dir.FullName -Force }
        }
        # New files first (kept from before the hold: a loader that ignores the hold still
        # finds an imported module that is new). dual_build.lua stays last, after the hold.
        $keys = @($Files.Keys)
        $fresh = @($keys | Where-Object { $_ -cne 'dual_build.lua' -and !(Test-Path -LiteralPath (Join-Path $Plugin $_) -PathType Leaf) })
        $order = @($fresh | Where-Object { $_ -cne 'main.lua' }) + @($keys | Where-Object { $fresh -cnotcontains $_ -and $_ -cne 'dual_build.lua' -and $_ -cne 'main.lua' })
        foreach ($relative in $order) {
            if (Write-DualPluginFile $Plugin $relative $Files[$relative]) {
                $written += $relative
                if ($OnStep) { & $OnStep $relative }
            }
        }
        if ($Files.Contains('main.lua') -and !$mainKnowsHold -and (Write-DualPluginFile $Plugin 'main.lua' $Files['main.lua'])) {
            $written += 'main.lua'
            if ($OnStep) { & $OnStep 'main.lua' }
        }
    } finally {
        Remove-Item -LiteralPath $hold -Force -ErrorAction SilentlyContinue
    }
    if ($OnStep) { & $OnStep 'unhold' }
    if ($Files.Contains('dual_build.lua') -and (Write-DualPluginFile $Plugin 'dual_build.lua' $Files['dual_build.lua'])) {
        $written += 'dual_build.lua'
        if ($OnStep) { & $OnStep 'dual_build.lua' }
    }
    return $written
}

# Writes one file when its bytes differ; $true when written. The loader watches last-write times.
function Write-DualPluginFile([string]$Plugin, [string]$Relative, [byte[]]$Bytes) {
    $target = Join-Path $Plugin $Relative
    if (Test-Path -LiteralPath $target -PathType Leaf) {
        $old = [IO.File]::ReadAllBytes($target)
        if ($old.Length -eq $Bytes.Length -and [Linq.Enumerable]::SequenceEqual([byte[]]$old, [byte[]]$Bytes)) { return $false }
    }
    $null = New-Item -ItemType Directory -Path (Split-Path $target -Parent) -Force
    [IO.File]::WriteAllBytes($target, $Bytes)
    [IO.File]::SetLastWriteTimeUtc($target, [DateTime]::UtcNow)
    return $true
}

# src/reload.lua is the coordinator the loaded plugin keeps across a hot reload
# (src/main.lua caches it): a sync that changes it (another branch layout)
# only takes effect after the instances start again. $Written: name -> paths
# (Write-DualPluginFiles results per instance).
$script:DualCoordinatorFiles = @('reload.lua')
function Test-DualCoordinatorChanged($Written) {
    foreach ($paths in @($Written.Values)) {
        foreach ($path in @($paths)) { if ($script:DualCoordinatorFiles -contains $path) { return $true } }
    }
    return $false
}
