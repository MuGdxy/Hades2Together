# Offline test: the plugin sync is atomic for the loader (tools/dual/plugin.ps1
# Write-DualPluginFiles, src/main.lua; scale: three "reload failed" because the
# loader reran main.lua on a half-synced package). The test plays the loader
# after every file operation of a sync between two branch layouts: while
# sync.hold exists a rerun is deferred; any rerun without it must see the
# complete new package. It also shows that a loader ignoring the hold would have
# seen half-synced packages (so the hold is what makes it atomic). The loader reruns the
# main.lua on disk, so a sync from or to a branch whose main.lua predates the hold (C) must
# order main.lua so that no rerun ever loads a half-synced package (deletions included).
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
. "$repo/tools/dual/plugin.ps1"
$failures = New-Object Collections.Generic.List[string]
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else { Write-Output "FAIL $What"; $failures.Add($What) }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("h2t-dual-sync-" + [guid]::NewGuid().ToString('N'))
$plugin = "$tmp\MuGdxy-Hades2Together"
$null = New-Item -ItemType Directory -Path $plugin -Force

# The package's Lua files on disk now: relative path -> bytes.
function Read-Package {
    $root = (Get-Item -LiteralPath $plugin).FullName
    $rows = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.lua')) {
        $rows[$f.FullName.Substring($root.Length + 1).Replace([char]92, [char]47)] = [IO.File]::ReadAllBytes($f.FullName)
    }
    return $rows
}
# Complete: every Lua file of $Target (but the build stamp) is there with its bytes, and nothing else.
function Test-Complete($Disk, $Target) {
    foreach ($key in @($Target.Keys)) {
        if ($key -ceq 'dual_build.lua' -or $key -notlike '*.lua') { continue }
        if (!$Disk.ContainsKey($key) -or !([Linq.Enumerable]::SequenceEqual([byte[]]$Disk[$key], [byte[]]$Target[$key]))) { return $false }
    }
    foreach ($key in @($Disk.Keys)) { if ($key -cne 'dual_build.lua' -and !$Target.Contains($key)) { return $false } }
    return $true
}

try {
    # Two branch layouts as in tests/dual_fastloop.ps1: A has the test package, B an older layout.
    $layoutA = Get-DualPluginFiles $repo 'server' 27780 $true 'layout-a'
    $layoutB = [ordered]@{}
    foreach ($key in @($layoutA.Keys)) { if ($key -cnotlike 'test/*') { $layoutB[$key] = $layoutA[$key] } }
    $layoutB['hack/game.lua'] = [Text.Encoding]::UTF8.GetBytes('-- B imports a module only B has' + "`n" + 'return import("hack/b_only.lua")')
    $layoutB['hack/b_only.lua'] = [Text.Encoding]::UTF8.GetBytes('return {}')
    $layoutB.Remove('dual_build.lua'); $layoutB['dual_build.lua'] = [Text.Encoding]::UTF8.GetBytes('return { commit = "b" }')
    $null = Write-DualPluginFiles $plugin $layoutA

    # C: a branch layout from before the hold (its main.lua does not know sync.hold) with a module
    # the new package no longer has (scale run 3: hack/seat_world.lua deleted during the sync).
    $layoutC = [ordered]@{}
    foreach ($key in @($layoutB.Keys)) { $layoutC[$key] = $layoutB[$key] }
    $layoutC['main.lua'] = [Text.Encoding]::UTF8.GetBytes('-- a main.lua from before the hold' + "`n" + 'return nil')
    $layoutC['hack/seat_world.lua'] = [Text.Encoding]::UTF8.GetBytes('return {}')

    foreach ($case in @(@('A -> B', $layoutA, $layoutB), @('B -> A', $layoutB, $layoutA), @('A -> C', $layoutA, $layoutC), @('C -> A', $layoutC, $layoutA))) {
        $name, $from, $to = $case
        $null = Write-DualPluginFiles $plugin $from
        $script:steps = @(); $script:deferred = 0; $script:loads = 0; $script:partial = @(); $script:partialIgnoringHold = 0; $script:deletesLoaded = @()
        $loader = {
            param($Step)
            $script:steps += $Step
            $disk = Read-Package
            $complete = Test-Complete $disk $to
            # The loader reruns the main.lua on disk: only one that knows the hold waits (src/main.lua).
            $aware = [IO.File]::ReadAllText("$plugin\main.lua").Contains('sync.hold')
            if ((Test-Path -LiteralPath "$plugin\sync.hold") -and $aware) {
                $script:deferred++
                if (!$complete -and !(Test-Complete $disk $from)) { $script:partialIgnoringHold++ }
            } else {
                $script:loads++
                # The old package itself (nothing changed yet) is not a half-synced state.
                if (!$complete -and !(Test-Complete $disk $from)) { $script:partial += $Step }
                if ($Step -like '-*') { $script:deletesLoaded += $Step }
            }
        }
        $written = @(Write-DualPluginFiles $plugin $to $loader)
        Check ($script:partial.Count -eq 0) "$name`: every loader rerun that loaded saw the complete old or new package (partial at: $($script:partial -join ','))"
        $deletes = @($script:steps | Where-Object { $_ -like '-*' })
        Check ($script:deletesLoaded.Count -eq 0) "$name`: no rerun after a deletion step loaded ($($deletes.Count) deletions: $($deletes -join ','); loaded at: $($script:deletesLoaded -join ','))"
        $mainChanged = !([Linq.Enumerable]::SequenceEqual([byte[]]$from['main.lua'], [byte[]]$to['main.lua']))
        if ($mainChanged) {
            $knows = [Text.Encoding]::UTF8.GetString([byte[]]$to['main.lua']).Contains('sync.hold')
            $at = [array]::IndexOf([object[]]$script:steps, 'main.lua')
            $want = if ($knows) { 1 } else { [array]::IndexOf([object[]]$script:steps, 'unhold') - 1 }
            Check ($at -eq $want) "$name`: main.lua written $(if ($knows) { 'right after the hold (it knows the hold)' } else { 'last before the unhold (it does not know the hold)' }) (step $at, expected $want)"
        }
        Check ($script:deferred -gt 0 -and $script:partialIgnoringHold -gt 0) "$name`: reruns during the sync are deferred ($($script:deferred)); a loader ignoring the hold would have loaded $($script:partialIgnoringHold) half-synced states"
        Check ($script:steps[0] -ceq 'hold' -and $script:steps[-2] -ceq 'unhold' -and $script:steps[-1] -ceq 'dual_build.lua') "$name`: hold first, then the files, then unhold, then the build stamp that triggers the one reload ($($script:steps[0]) ... $($script:steps[-2]), $($script:steps[-1]))"
        Check ($written[-1] -ceq 'dual_build.lua' -and !(Test-Path -LiteralPath "$plugin\sync.hold")) "$name`: build stamp written last, hold gone"
        Check (Test-Complete (Read-Package) $to) "$name`: the plugin holds exactly the new package"
    }

    # A sync that throws still removes the hold (a stale hold would only be ignored after 2 minutes).
    $bad = [ordered]@{ 'config.lua' = [Text.Encoding]::UTF8.GetBytes('return {}'); 'x.lua' = $null }
    try { $null = Write-DualPluginFiles $plugin $bad } catch { }
    Check (!(Test-Path -LiteralPath "$plugin\sync.hold")) 'a failing sync removes the hold'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "$($failures.Count) failure(s)"; exit 1 }
Write-Output 'dual sync ok'
