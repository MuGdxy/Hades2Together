# Offline test of the D040 real Saved Games guard of trio (shotiso;
# tools/trio/trio.ps1 Save-TrioSavedGamesBaseline / Add-TrioSavedGamesCheck,
# tools/trace/isolation.py): taking the lock snapshots the real
# Saved Games\Hades II, the end of trio run (or trio release after reload
# --owner) compares; a new screenshot, folder or changed file fails with exit 3
# (a failing command keeps its own code) and the readback lists it. No game
# (H2T_TRIO_FAKE_GAME=1); H2T_SAVED_GAMES_DIR points the guard at a stand-in.
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
$h2t = "$repo\tools\h2t.ps1"
$failures = New-Object Collections.Generic.List[string]
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else { Write-Output "FAIL $What"; $failures.Add($What) }
}

$store = Join-Path ([IO.Path]::GetTempPath()) ("h2t-trio-saved-" + [guid]::NewGuid().ToString('N'))
$saved = Join-Path $store 'Saved Games\Hades II'
$null = New-Item -ItemType Directory -Path "$saved\Screenshots" -Force
[IO.File]::WriteAllText("$saved\Profile1.sav", 'save')
[IO.File]::WriteAllText("$saved\Screenshots\Hades II_0.png", 'user')
$env:H2T_TRIO_ROOT = $store
$env:H2T_TRIO_FAKE_GAME = '1'
$env:H2T_TRIO_FAKE_RELOAD_MS = '0'
$env:H2T_TRIO_NO_WATCH = '1'
$env:H2T_SAVED_GAMES_DIR = $saved

function Invoke-Trio([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }
    $text = $output -join "`n"
    $json = $null
    $start = $text.IndexOf('{')
    if ($start -ge 0) { try { $json = $text.Substring($start) | ConvertFrom-Json } catch { } }
    return [pscustomobject]@{ code = $LASTEXITCODE; text = $text; json = $json }
}
function Kept { return @(Get-ChildItem -LiteralPath "$store\savedgames" -Filter 'violation-*' -ErrorAction SilentlyContinue) }

try {
    # 1. A run that writes nothing outside the package: equal, exit 0, no snapshot left.
    $r = Invoke-Trio @('run', '--owner', 's1', '--expect', '10m', '--cmd', 'exit 0')
    Check ($r.code -eq 0 -and $r.json.savedGames.equal -eq $true -and !$r.json.savedGamesError) "clean run: equal, exit 0 ($($r.code); $($r.json.savedGames | ConvertTo-Json -Compress))"
    Check ($r.json.savedGamesTake.baseline -eq 2) "clean run: the baseline counted the 2 files ($($r.json.savedGamesTake | ConvertTo-Json -Compress))"
    Check (@(Get-ChildItem -LiteralPath "$store\savedgames" -File).Count -eq 0) 'clean run: no snapshot left behind'

    # 2. The command leaves a screenshot in the real folder (what a stock script error did): exit 3, listed.
    $write = "Set-Content -LiteralPath '$saved\Screenshots\Hades II_1.png' -Value 'shot'; exit 0"
    $r = Invoke-Trio @('run', '--owner', 's2', '--expect', '10m', '--cmd', $write)
    Check ($r.code -eq 3) "new screenshot: the run fails with exit 3 ($($r.code))"
    Check ($r.json.savedGames.equal -eq $false -and @($r.json.savedGames.screenshots) -ccontains 'Screenshots/Hades II_1.png') "new screenshot: listed under savedGames.screenshots ($($r.json.savedGames | ConvertTo-Json -Compress))"
    Check (@($r.json.savedGames.added | ForEach-Object { $_.file }) -ccontains 'Screenshots/Hades II_1.png' -and @($r.json.savedGames.added)[0].size -gt 0) 'new screenshot: added with size and time'
    Check ($r.json.savedGamesError -cmatch 'D040: real Saved Games changed in .*Screenshots/Hades II_1\.png') "new screenshot: savedGamesError names it ($($r.json.savedGamesError))"
    Check ((Kept).Count -eq 2 -and @($r.json.savedGames.snapshots).Count -eq 2) "new screenshot: both snapshots kept as evidence ($((Kept).Name -join ', '))"
    Check (!(Test-Path "$store\lock.json")) 'new screenshot: the lock is still released'
    Remove-Item -LiteralPath "$saved\Screenshots\Hades II_1.png"

    # 3. A failing command that also writes: its own exit code stays, the error is still reported.
    $both = "New-Item -ItemType Directory -Path '$saved\Data Dumps' | Out-Null; exit 5"
    $r = Invoke-Trio @('run', '--owner', 's3', '--expect', '10m', '--cmd', $both)
    Check ($r.code -eq 5 -and @($r.json.savedGames.dirsAdded) -ccontains 'Data Dumps' -and $r.json.savedGamesError) "failing command + new folder: exit 5 kept, folder listed ($($r.code); $($r.json.savedGamesError))"
    Remove-Item -LiteralPath "$saved\Data Dumps"

    # 4. Changed content of an existing file (a save written) fails too.
    $r = Invoke-Trio @('run', '--owner', 's4', '--expect', '10m', '--cmd', "Set-Content -LiteralPath '$saved\Profile1.sav' -Value 'other'; exit 0")
    Check ($r.code -eq 3 -and @($r.json.savedGames.changed | ForEach-Object { $_.file }) -ccontains 'Profile1.sav') "changed save: exit 3, listed under changed ($($r.code))"
    [IO.File]::WriteAllText("$saved\Profile1.sav", 'save')

    # 5. reload --owner takes the baseline, trio release compares.
    $r = Invoke-Trio @('reload', '--owner', 's5', '--expect', '10m')
    Check ($r.code -eq 0 -and $r.json.savedGamesTake.baseline -eq 2) "reload --owner: baseline taken ($($r.json.savedGamesTake | ConvertTo-Json -Compress))"
    [IO.File]::WriteAllText("$saved\Screenshots\Hades II_2.png", 'shot')
    $r = Invoke-Trio @('release', '--owner', 's5')
    Check ($r.code -eq 3 -and $r.json.released -eq $true -and @($r.json.savedGames.screenshots) -ccontains 'Screenshots/Hades II_2.png') "release: exit 3, released, screenshot listed ($($r.code); $($r.text -replace '\s+', ' '))"
    Remove-Item -LiteralPath "$saved\Screenshots\Hades II_2.png"
    $r = Invoke-Trio @('reload', '--owner', 's6', '--expect', '10m')
    $r = Invoke-Trio @('release', '--owner', 's6')
    Check ($r.code -eq 0 -and $r.json.savedGames.equal -eq $true) "release without writes: equal, exit 0 ($($r.code))"

    # 6. The guard itself cannot run (no folder to snapshot is fine, a broken baseline is not): reported, exit 3.
    $r = Invoke-Trio @('run', '--owner', 's7', '--expect', '10m', '--cmd', "Remove-Item -LiteralPath '$store\savedgames' -Recurse -Force; exit 0")
    Check ($r.code -eq 3 -and $r.json.savedGamesError -cmatch 'no baseline') "lost baseline: the run fails loudly ($($r.code); $($r.json.savedGamesError))"
} finally {
    Remove-Item -LiteralPath $store -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "$($failures.Count) failed"; exit 1 }
Write-Output 'all passed'
