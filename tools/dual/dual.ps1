# Test-only helpers shared by the resident trio (tools/trio): instance
# processes, start, status, control and own-input files, authority facts. The
# two-instance dual topology (authority serve+play + one guest) was removed in
# P3 (D060-5: no authority that is also a seat); trio is the only live
# topology. Dot-source this file.
. "$PSScriptRoot/mutex.ps1"
. "$PSScriptRoot/window.ps1"
. "$PSScriptRoot/fastloop.ps1"

$script:DualNames = 'authority', 'guest'
$script:DualSafeRooms = @('F_Reprieve01')

# The game window of an instance (multitrio, class 3): stock "Hades II"; a trio
# instance gives its own window the unique title "Hades II [<set>-<name>]" once at
# its start, so the OBS recorder of each set binds its own windows by title and
# never touches another set's window.
function Test-DualGameTitle([string]$Title) { return $Title -cmatch '\AHades II(?: \[[^\]]+\])?\z' }

if (-not ('H2TDualTitle' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class H2TDualTitle {
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg, IntPtr wParam, string lParam, uint flags, uint timeout, out IntPtr result);
    public static bool Set(IntPtr hwnd, string title) {
        IntPtr result;
        return SendMessageTimeoutW(hwnd, 0x000C, IntPtr.Zero, title, 0x0002, 2000, out result) != IntPtr.Zero;  // WM_SETTEXT, SMTO_ABORTIFHUNG
    }
}
'@
}

# A probe file's text, or $null when it does not exist (no data yet). D079: a
# sharing violation (the probe or a scanner holding the file for a moment) is
# read again until it opens; only one that lasts the whole guard is a failure,
# and that throws (a read failure is not "no data").
function Read-DualText([string]$Path, [double]$GuardSeconds = 10) {
    # One catch that looks at the exception itself: Windows PowerShell 5.1 returned
    # with $null from its typed catch clauses on a later call in the same process (flaky;
    # observed in tests/trio_milestone.ps1, the exact construct not narrowed down).
    $deadline = [DateTime]::UtcNow.AddSeconds($GuardSeconds)
    while ($true) {
        if (!(Test-Path -LiteralPath $Path)) { return $null }
        $text = $null; $failure = $null
        try { $text = [IO.File]::ReadAllText($Path) } catch { $failure = $_.Exception }
        if ($null -eq $failure) { return $text.Trim() }
        while ($failure -is [Management.Automation.MethodInvocationException] -and $failure.InnerException) { $failure = $failure.InnerException }
        if ($failure -is [IO.FileNotFoundException] -or $failure -is [IO.DirectoryNotFoundException]) { return $null }
        if (!($failure -is [IO.IOException] -or $failure -is [UnauthorizedAccessException])) { throw $failure }
        if ([DateTime]::UtcNow -ge $deadline) { throw "Read-DualText $Path`: still unreadable after $GuardSeconds s: $($failure.Message)" }
        Start-Sleep -Milliseconds 20
    }
}

function Read-DualFields([string]$Line) {
    $fields = [ordered]@{}
    if ($Line) { foreach ($m in [regex]::Matches($Line, '(\w+)=(\S+)')) { $fields[$m.Groups[1].Value] = $m.Groups[2].Value } }
    return $fields
}

# The recorded PID only counts while the same executable and start time run.
function Get-DualProcess($Info, [string]$Name) {
    $state = Read-DualText "$($Info.Root)\$Name.pid"
    if (!$state) { return $null }
    $id, $ticks = $state -split ' '
    $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    if (!$process) { return $null }
    $exe = "$($Info.Root)\$Name\Ship\Hades2.exe"
    if ($process.Path -ne $exe -or $process.StartTime.ToUniversalTime().Ticks -ne [long]$ticks) { return $null }
    return $process
}

# The configured window language of one instance directory (language.txt), or $null.
function Get-DualLanguage([string]$Instance) {
    $text = Read-DualText "$Instance\language.txt"
    if ($text -and $text.Trim() -cmatch '\A[A-Za-z]{2,3}(-[A-Za-z]{2,4})?\z') { return $text.Trim() }
    return $null
}

# $ExtraOptions: more stock launch options (engine config fields as /Field=value,
# e.g. the trio render settings, tools/trio/render.ps1).
# $Title: the unique window title this instance gives itself (trio: "Hades II [<set>-<name>]").
# -Headless: run this instance (authority server only) with D111 H2T_HEADLESS=1 and hidden window;
#            non-headless instances explicitly force H2T_HEADLESS=0 so guests always render normally.
function Start-DualInstance($Info, [string]$Name, $Tile, [string[]]$ExtraOptions = @(), [string]$Title = '', [switch]$Headless) {
    $instance = "$($Info.Root)\$Name"
    $ship = "$instance\Ship"
    $profilePath = "$instance\profile"
    $savedGamesPath = [IO.Directory]::CreateDirectory("$instance\SavedGames").FullName
    $null = [IO.Directory]::CreateDirectory("$savedGamesPath\Hades II")
    $saved = @{}
    $envKeys = @(
        'USERPROFILE', 'SteamAppId', 'H2T_SAMPLER_SCRATCH_SHIP', 'H2T_SAVED_GAMES_DIR',
        'rom_enabled', 'rom_modding_root_folder',
        'H2T_HEADLESS', 'H2T_HEADLESS_ALLOW_WARP', 'H2T_HEADLESS_NO_MINIMIZE_PAUSE',
        'H2T_HEADLESS_APP_UPDATE_PUMP', 'H2T_HEADLESS_NULL_RENDER', 'H2T_HEADLESS_NULL_TEXTURE',
        'H2T_HEADLESS_TARGET_FPS', 'H2T_INSTANCE_ID'
    )
    foreach ($key in $envKeys) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    }
    $launchUtc = [DateTime]::UtcNow
    try {
        $env:USERPROFILE = $profilePath
        $env:SteamAppId = '1145350'
        $env:H2T_SAMPLER_SCRATCH_SHIP = $ship
        $env:H2T_SAVED_GAMES_DIR = $savedGamesPath
        # The v0.0.2 loader runs only when explicitly enabled; the root holds ReturnOfModding.
        $env:rom_enabled = 'true'
        $env:rom_modding_root_folder = $ship
        # Keep H2T_INSTANCE_ID unset so trio's Close-DualMutex continues to manage Local\sg_Hades II.
        [Environment]::SetEnvironmentVariable('H2T_INSTANCE_ID', $null, 'Process')
        if ($Headless) {
            # H1 (ALLOW_WARP) + H2 (NO_MINIMIZE_PAUSE) + lean CLI + post-boot SW_HIDE run
            # cleanly at 60 FPS with 0 visible windows on unified d3d12_.dll (F45454B8).
            # H3/H4/H5 can be opted in via H2T_TRIO_HEADLESS_FULL=1 once their C++ loader fixes land.
            $fullHooks = $env:H2T_TRIO_HEADLESS_FULL -cin '1', 'true'
            $env:H2T_HEADLESS = '1'
            $env:H2T_HEADLESS_ALLOW_WARP = '1'
            $env:H2T_HEADLESS_NO_MINIMIZE_PAUSE = '1'
            $env:H2T_HEADLESS_APP_UPDATE_PUMP = if ($fullHooks) { '1' } else { '0' }
            $env:H2T_HEADLESS_NULL_RENDER = if ($fullHooks) { '1' } else { '0' }
            $env:H2T_HEADLESS_NULL_TEXTURE = if ($fullHooks) { '1' } else { '0' }
            $env:H2T_HEADLESS_TARGET_FPS = '60'
        } else {
            $env:H2T_HEADLESS = '0'
            $env:H2T_HEADLESS_ALLOW_WARP = '0'
            $env:H2T_HEADLESS_NO_MINIMIZE_PAUSE = '0'
            $env:H2T_HEADLESS_APP_UPDATE_PUMP = '0'
            $env:H2T_HEADLESS_NULL_RENDER = '0'
            $env:H2T_HEADLESS_NULL_TEXTURE = '0'
            [Environment]::SetEnvironmentVariable('H2T_HEADLESS_TARGET_FPS', $null, 'Process')
        }
        $options = @('/AllowSaveLoad=false', '/UseDevSaves=true', ('/DevSavePathStr="' + $profilePath + '"'),
            "/DirectLoad=$($Info.Map)", '/DirectLoadShell=false', '/AutoAdvanceNarration=true', '/RequireFocusToUpdate=false',
            '/AllowControlHotSwap=false', '/Windowed=true',
            # Write Hades II.log next to this copy instead of the shared real Saved Games folder.
            '/alternateloglocation=true')
        # The window language (D065): the stock launch option /lang=<id> ("Set the game's
        # language", Hades2.exe option set; Localization.cpp logs "SetLang = <id>").
        # Only an instance with a language.txt (trio config language) passes it.
        $language = Get-DualLanguage $instance
        if ($language) { $options += "/lang=$language" }
        $options += @($ExtraOptions | Where-Object { $_ })
        $startArgs = @{
            FilePath = "$ship\Hades2.exe"
            WorkingDirectory = $ship
            ArgumentList = $options
            PassThru = $true
        }
        $process = Start-Process @startArgs
    } finally {
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
    }
    [IO.File]::WriteAllText("$($Info.Root)\$Name.pid", "$($process.Id) $($process.StartTime.ToUniversalTime().Ticks)")
    # InitWindow creates the mutex first thing; close it as soon as it exists.
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    $closed = @()
    while ([DateTime]::UtcNow -lt $deadline -and !$process.HasExited) {
        $closed = @(Close-DualMutex $process.Id)
        if ($closed.Count) { break }
        Start-Sleep -Milliseconds 100
    }
    if ($process.HasExited) { throw "$Name Hades II exited during startup with code $($process.ExitCode)." }
    if (!$closed.Count) { throw "$Name Hades II did not create its instance mutex within 90 s." }
    $log = "$($Info.Root)\dual-events.txt"
    [IO.File]::AppendAllText($log, ("{0} start {1} pid={2} headless={3} mutex={4}`r`n" -f [DateTime]::UtcNow.ToString('o'), $Name, $process.Id, ([bool]$Headless), ($closed -join ';')))
    if ($Headless) {
        # Let D3D12 initialize its device and start ticking, then immediately SW_HIDE the
        # authority window (H2 keeps it updating at full 60 FPS with zero visible window).
        $hbPath = "$profilePath\Hades2Together\dual-heartbeat.txt"
        $deadline = [DateTime]::UtcNow.AddSeconds(90)
        $ready = $false; $hiddenCount = 0
        while ([DateTime]::UtcNow -lt $deadline -and !$process.HasExited) {
            if ((Test-Path -LiteralPath $hbPath) -and (Get-Item -LiteralPath $hbPath).LastWriteTimeUtc -gt $launchUtc) {
                $ready = $true
                foreach ($w in @(Get-DualWindows $process.Id)) {
                    if ($Title -and (Test-DualGameTitle $w.Title) -and $w.Title -cne $Title) {
                        $null = [H2TDualTitle]::Set([IntPtr]$w.Handle, $Title)
                    }
                    $null = [H2TDualWindow]::Hide([IntPtr]$w.Handle)
                    $hiddenCount++
                }
                break
            }
            Start-Sleep -Milliseconds 250
        }
        if ($process.HasExited) { throw "$Name headless Hades II exited during boot with code $($process.ExitCode)." }
        [IO.File]::AppendAllText($log, ("{0} headless-ready {1} pid={2} ready={3} hiddenWindows={4}`r`n" -f [DateTime]::UtcNow.ToString('o'), $Name, $process.Id, $ready, $hiddenCount))
        return [ordered]@{ name = $Name; pid = $process.Id; headless = $true; ready = $ready; hiddenWindows = $hiddenCount; mutex = $closed; window = $null }
    }
    # Fit the game window into its tile once it exists. The game maximizes a
    # /Windowed=true window over the whole work area, so both would overlap.
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    $placed = $null
    while ([DateTime]::UtcNow -lt $deadline -and !$process.HasExited) {
        $window = @(Get-DualWindows $process.Id | Where-Object { Test-DualGameTitle $_.Title })
        if ($window.Count -eq 1) {
            if ($Title -and $window[0].Title -cne $Title) { $null = [H2TDualTitle]::Set([IntPtr]$window[0].Handle, $Title) }
            $before = Get-DualWindowState $window[0].Handle
            [H2TDualWindow]::Fit([IntPtr]$window[0].Handle, $Tile.X, $Tile.Y, $Tile.Width, $Tile.Height)
            Start-Sleep -Milliseconds 500
            $placed = [ordered]@{ tile = $Tile; before = $before; after = (Get-DualWindowState $window[0].Handle) }
            # The user's mouse falls through to the window below and never activates the game (D044).
            $placed.mouse = Set-DualMousePassthrough $window[0].Handle $true
            [IO.File]::AppendAllText($log, ("{0} placed {1} {2}`r`n" -f [DateTime]::UtcNow.ToString('o'), $Name, ($placed | ConvertTo-Json -Compress -Depth 4)))
            break
        }
        Start-Sleep -Milliseconds 250
    }
    return [ordered]@{ name = $Name; pid = $process.Id; headless = $false; mutex = $closed; window = $placed }
}

function Get-DualInstanceStatus($Info, [string]$Name) {
    $process = Get-DualProcess $Info $Name
    $profile = "$($Info.Root)\$Name\profile\Hades2Together"
    $beat = Read-DualFields (Read-DualText "$profile\dual-heartbeat.txt")
    $row = [ordered]@{ name = $Name; pid = $null; running = $false }
    if ($process) {
        $row.pid = $process.Id
        $row.running = $true
        $windows = @(Get-DualWindows $process.Id)
        $row.windows = @($windows | ForEach-Object { $_.Title })
        $game = @($windows | Where-Object { Test-DualGameTitle $_.Title })
        if ($game.Count -eq 1) {
            $row.gameWindow = Get-DualWindowState $game[0].Handle
            $row.mouse = Get-DualMouseState $game[0].Handle
        }
        # Any other titled window (a dialog such as "Hades II Already Running") is reported.
        $row.otherWindows = @($windows | Where-Object { !(Test-DualGameTitle $_.Title) -and $_.Title -cne 'Hell2Modding' } | ForEach-Object { $_.Title })
        $row.mutexHeld = @(Get-DualMutex $process.Id)
    }
    # In-game error overlays are not windows; the game log records them.
    $gameLog = "$($Info.Root)\$Name\Ship\Hades II.log"
    $row.gameLog = if (Test-Path -LiteralPath $gameLog) { $gameLog } else { $null }
    $row.logErrors = @(if ($row.gameLog) {
        Select-String -LiteralPath $gameLog -Pattern 'Failed to create log file|SteamAPI failed|ERR\|' | Select-Object -Last 5 | ForEach-Object { $_.Line.Trim() } })
    $row.room = $beat.room
    $row.frames = $beat.frames
    $row.worldTime = $beat.worldTime
    $row.heartbeatAgeSeconds = if ($beat.utc) { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$beat.utc } else { $null }
    return $row
}


function Write-DualCommand($Info, [string]$Line, [string]$Guest = 'guest') {
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $path = "$($Info.Root)\$Guest\profile\Hades2Together\dual-input.txt"
    $temp = "$path.$id.tmp"
    [IO.File]::WriteAllText($temp, "$id $Line`n")
    if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temp, $path, [System.Management.Automation.Language.NullString]::Value) } else { [IO.File]::Move($temp, $path) }
    return $id
}

# Latency relay between the guest and the authority (tools/dual/latency.py).
# Packages prepared before the relay (no ProxyPort) connect directly.



# The own seat's CLI script (src/client/own_seat.lua): first line the id, then
# `moveX moveY buttons seconds` per segment. Only guest view packages read it.
function Write-DualOwnInput($Info, [string[]]$Segments, [string]$Guest = 'guest') {
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $path = "$($Info.Root)\$Guest\profile\Hades2Together\own-input.txt"
    $temp = "$path.$id.tmp"
    [IO.File]::WriteAllText($temp, ((@("$id") + $Segments | ForEach-Object { "$_`n" }) -join ''))
    if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temp, $path, [System.Management.Automation.Language.NullString]::Value) } else { [IO.File]::Move($temp, $path) }
    return $id
}

# Test-only control lines for the authority probe (god, hold, enter, release).
function Write-DualControl($Info, [string[]]$Lines, [string]$Authority = 'authority') {
    $path = "$($Info.Root)\$Authority\profile\Hades2Together\dual-control.txt"
    $stream = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try {
        $utf8 = New-Object Text.UTF8Encoding $false
        $bytes = $utf8.GetBytes((($Lines | ForEach-Object { $_ + "`n" }) -join ''))
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
}

function Get-DualAuthorityFacts($Info, [string]$Authority = 'authority') {
    $profile = "$($Info.Root)\$Authority\profile\Hades2Together"
    $status = Read-DualText "$profile\status.txt"
    $roster = if ($status -match '(?m)^OK role=\S+ players=(\d+) roster=([^\r\n]*)') { @{ players = [int]$Matches[1]; roster = $Matches[2] } } else { @{ players = 0; roster = '' } }
    # Room-entry barrier (D036): the roomSync line of the authority status.
    $sync = if ($status -match '(?m)^roomSync ([^\r\n]*)') { Read-DualFields $Matches[1] } else { $null }
    return [ordered]@{
        players = $roster.players; roster = $roster.roster
        enter = Read-DualText "$profile\dual-enter-status.txt"
        god = Read-DualText "$profile\dual-god-status.txt"
        roomSync = $sync
    }
}

# Every expected seat joined (roster up) and the guest's frame counter advancing.
