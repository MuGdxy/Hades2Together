# Shared named Crossroads dispatcher for the local CLI and HTTP page.
$privateUtf8 = [Text.UTF8Encoding]::new($false, $true)
$privatePins = @{
    'Ship/Hades2.exe' = 'A6BE16E91683E6FE3E566C5D68C1DCF8992BAB9126B856606D57B7115E9C30DC'
    'Ship/Hades2.pdb' = 'DFEBC6219DEAAAA1D96DC03FE2866D14CA621E1836F685FF40E989C81D577EA7'
    'Ship/SDL2.dll' = '7457CC5C885505B7EBF9C05AD57881468C3DBBA551B3DF8E18CE5D31A09F6A2C'
    'Ship/d3d12.dll' = '0DCDA10241F337ADA6B41E9EE5E9AD1D30D4F03795386B388A8EBB24D8A6A6FB'
    'Content/Scripts/Main.lua' = 'CC64A8D7838CF60198D20E8D3C33D7B7792430BC4D86E700CA54925D122D236C'
    'Content/Scripts/RoomLogic.lua' = 'AFFB8EE3DC2806E1B9A1A5F8F8C3616F9D2010F267E58F175095F5C16E072D5B'
    'Content/Scripts/RunLogic.lua' = '6598C86DB8E1B3C7DA74215665F0A0D4CF67D4A531323B489F6A3CE575D8C06A'
    'Content/Scripts/DeathLoopLogic.lua' = 'FA778F056D53890439555846B1C8632E1CE4EEB3B489E118BC2B94BD8F8B4838'
}
$privatePlugins = @{
    'Hell2Modding-GLOBAL/main.lua' = 'FFA625F9E301BDED2619003E6A2160E2ABD0EC6502579786BC872845FE2610FC'
    'Hell2Modding-GLOBAL/manifest.json' = 'C683A02DC06342CEB96693CFAA478C48852475002CBC11142996BE6EA977664B'
    'LuaENVY-ENVY/main.lua' = 'D4196999A1DD2F5280C2534F4DF5628092C3EA51138A30014768F81307E45349'
    'LuaENVY-ENVY/manifest.json' = '7337C14D6BAA5E1194C591120C2188F432373EE0760D00060B0444220B4152F2'
    'LuaENVY-ENVY/def.lua' = '74F931597A7935C25D98A945E8BA20D7EEBC46A6F6532FBE538F1FF581F1FF75'
    'LuaENVY-ENVY/def_auto.lua' = '6829B7D2B97FCD6CEADDCFF0CE7268AECDE699FF7A26EC56EB86F2AA0AD7164E'
    'LuaENVY-ENVY/LICENSE' = '4D1135DED5C9894EDD02A5BD640D5431C371B256CF2477021013D4A471579592'
}

function Get-PrivateItem([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Private Crossroads requires a physical path: $Path"
    }
    return $item
}

function Get-PrivatePath([string]$Path) {
    if ($Path -notmatch '\A[A-Za-z]:[\\/]') { throw 'Expected an absolute path on a local drive.' }
    $full = [IO.Path]::GetFullPath($Path)
    for ($dir = [IO.DirectoryInfo]::new($full); $dir; $dir = $dir.Parent) {
        $item = Get-PrivateItem $dir.FullName
        if ($item -and !$item.PSIsContainer) { throw "Expected a directory: $($dir.FullName)" }
    }
    return $full
}

function Get-PrivatePin([string]$Path, [string]$Hash) {
    $folder = Get-PrivatePath (Split-Path -Parent $Path)
    $file = Get-PrivateItem (Join-Path $folder (Split-Path -Leaf $Path))
    if (!$file -or $file.PSIsContainer -or (Get-FileHash -LiteralPath $file.FullName).Hash -cne $Hash) {
        throw "Private Crossroads requires the matching preview runtime file: $Path"
    }
    return $file.FullName
}

function Read-PrivateText([string]$Path, [long]$Limit = 65536) {
    $item = Get-PrivateItem $Path
    if (!$item) { return }
    if ($item.PSIsContainer -or $item.Length -gt $Limit) { throw "Invalid private profile file: $Path" }
    return [IO.File]::ReadAllText($item.FullName, $privateUtf8)
}

function Read-PrivateJson([string]$Path, [long]$Limit = 8192) {
    $text = Read-PrivateText $Path $Limit
    if ($text) { return ($text | ConvertFrom-Json -ErrorAction Stop) }
}

function Write-PrivateText([string]$Path, [string]$Text) {
    $null = Get-PrivateItem $Path
    $temporary = $Path + '.' + [Guid]::NewGuid().ToString('N')
    try {
        $output = [IO.File]::Open($temporary, 'CreateNew', 'Write', 'None')
        try {
            $bytes = $privateUtf8.GetBytes($Text)
            $output.Write($bytes, 0, $bytes.Length)
            $output.Flush($true)
        } finally { $output.Dispose() }
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporary, $Path, [Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } finally { [IO.File]::Delete($temporary) }
}

function Test-PrivateRoster([string[]]$Names) {
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($Names.Count -ne 4) { throw 'Supply all four reserved player names.' }
    foreach ($name in $Names) {
        if ($name -notmatch '[^\x09-\x0D\x20]' -or $name -match '[\x00-\x1F\x7F]' -or
            $privateUtf8.GetByteCount($name) -gt 64 -or !$seen.Add($name)) {
            throw 'Use four distinct protocol names, each with 1 to 64 UTF-8 bytes and no control characters.'
        }
    }
}

function Get-PrivateMetadata([string]$Root, [string]$Name) {
    if (!(Get-PrivateItem $Root)) { return }
    $marker = Read-PrivateText "$Root/profile.id" 48
    if ($marker -cne $Name) { throw 'Profile directory exists without a matching private profile marker.' }
    $names = (Read-PrivateText "$Root/roster.txt" 260).TrimEnd([char]10).Split([char]10)
    Test-PrivateRoster $names
    $imported = $null
    $runtime = $Root
    if (Get-PrivateItem "$Root/import.json") {
        $imported = Read-PrivateJson "$Root/import.json" (256KB)
        if ($imported.format -cne 'H2T.CrossroadsImport/1' -or $imported.profile -cne $Name -or
            [string]$imported.generation -cnotmatch '\A[1-9][0-9]{0,15}\z' -or
            $imported.generation -gt 9007199254740991 -or
            $imported.sourceHash -cnotmatch '\A[0-9A-F]{64}\z' -or
            $imported.checkpointHash -cnotmatch '\A[0-9A-F]{64}\z' -or
            (Get-FileHash -LiteralPath "$Root/roster.txt").Hash -cne $imported.rosterHash) {
            throw 'Invalid private checkpoint import record.'
        }
        $runToken = Read-PrivateText "$Root/active.run" 32
        if ($runToken -and $runToken -cnotmatch '\A[0-9a-f]{32}\z') {
            throw 'Invalid private profile run token.'
        }
        if (!$runToken) {
            $checkpoint = Get-PrivateItem "$Root/checkpoint.$([long]$imported.generation % 2)"
            if (!$checkpoint -or $checkpoint.PSIsContainer -or $checkpoint.Length -gt (4MB + 128) -or
                (Read-PrivateText "$Root/initialized" 1) -cne '1' -or
                (Get-FileHash -LiteralPath $checkpoint.FullName).Hash -cne $imported.checkpointHash) {
                throw 'The imported private checkpoint no longer matches its import record.'
            }
            if (Get-PrivateItem "$Root/checkpoint.$(1 - ([long]$imported.generation % 2))") {
                throw 'An unexpected checkpoint slot exists before the imported profile has run.'
            }
        }
        $runtime = Get-PrivatePath "$Root/runtime"
        if (!(Get-PrivateItem $runtime)) {
            if ($runToken) { throw 'The imported profile runtime is missing.' }
            return @{ names = $names; imported = $imported; runtime = $runtime }
        }
    }
    $metadata = Read-PrivateJson "$runtime/authority.json"
    if (!$metadata.game -or !$metadata.bind) { throw 'Private profile authority metadata is missing.' }
    return @{ names = $names; game = $metadata.game; bind = $metadata.bind; imported = $imported; runtime = $runtime }
}

function Get-PrivateRuntime([string]$Game) {
    foreach ($pin in $privatePins.GetEnumerator()) { $null = Get-PrivatePin "$Game/$($pin.Key)" $pin.Value }
    $reason = Read-PrivateText "$Game/Ship/ReturnOfModdingFirstEnabledReason.txt" 32
    if (!$reason -or $reason.Trim() -cnotin @('2', '4')) {
        throw 'The installed preview loader must already have its explicit-enable marker.'
    }
    return Join-Path $Game 'Ship\Hades2.exe'
}

function Get-PrivateLocalRoot {
    if ($env:H2T_PROFILE_TEST_ROOT) { return Get-PrivatePath $env:H2T_PROFILE_TEST_ROOT }
    return [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
}

function Find-PrivatePreview {
    $local = Get-PrivateLocalRoot
    $preview = Get-PrivatePath (Join-Path $local 'Hades2Together\Preview')
    $state = Read-PrivateJson "$preview/state.json" (4MB)
    if (!$state -or $state.Format -cne 'Hades2Together.Preview/2' -or
        $state.Active -cnotmatch '\A[0-9a-f]{32}\z' -or $state.Removing -or !$state.Manifests) {
        throw 'Install the supported Hades2Together preview before creating a private Crossroads profile.'
    }
    $stage = Get-PrivatePath "$preview/version-$($state.Active)"
    $pin = $state.Manifests.PSObject.Properties[$state.Active].Value
    if ($pin -cnotmatch '\A[0-9A-F]{64}\z') { throw 'The installed preview has no active ownership-manifest pin.' }
    $path = Get-PrivatePin "$stage/ownership.json" $pin
    $manifest = Read-PrivateJson $path (4MB)
    if ($manifest.Loader.Name -cne 'Ship/d3d12.dll' -or $manifest.Loader.Hash -cne $privatePins['Ship/d3d12.dll']) {
        throw 'The installed preview runtime is incompatible with this private Crossroads build.'
    }
    return @{ game = (Get-PrivatePath $manifest.Source)
        plugins = (Get-PrivatePath "$stage/ReturnOfModding/plugins") }
}

function Install-PrivateRuntime([string]$Target) {
    $preview = Find-PrivatePreview
    $game = $preview.game
    $dependencies = $preview.plugins
    $null = Get-PrivateRuntime $game
    $bind = [Net.IPAddress]::Loopback
    if ($env:H2T_PROFILE_BIND_ADDRESS -and (![Net.IPAddress]::TryParse($env:H2T_PROFILE_BIND_ADDRESS, [ref]$bind) -or
        $bind.AddressFamily -ne 'InterNetwork' -or $bind.Equals([Net.IPAddress]::Any))) {
        throw 'Use a specific local IPv4 address for H2T_PROFILE_BIND_ADDRESS.'
    }
    $sources = @{}
    foreach ($pin in $privatePlugins.GetEnumerator()) {
        $sources[$pin.Key] = Get-PrivatePin "$dependencies/$($pin.Key)" $pin.Value
    }
    $loaderRoot = "$Target/mod/ReturnOfModding"
    $plugins = "$loaderRoot/plugins"
    $null = [IO.Directory]::CreateDirectory("$loaderRoot/config")
    Write-PrivateText "$loaderRoot/config/Hell2Modding-Hell2Modding-GUI.cfg" "is_open_at_startup = false`nonboarded = true`n"
    foreach ($entry in $sources.GetEnumerator()) {
        $pluginFile = Join-Path $plugins $entry.Key
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $pluginFile))
        [IO.File]::Copy($entry.Value, $pluginFile)
    }
    $repo = Split-Path -Parent $PSScriptRoot
    $plugin = "$plugins/MuGdxy-Hades2Together"
    Copy-Item -LiteralPath "$repo/src" -Destination $plugin -Recurse -ErrorAction Stop
    $defaults = [IO.File]::ReadAllText("$plugin/config.lua", $privateUtf8)
    Write-PrivateText "$plugin/config.lua" @"
local config = (function()
$defaults
end)()
config.role = "serve"
config.privateCrossroads = true
config.bindAddress = "$bind"
return config
"@
    Write-PrivateText "$Target/authority.json" (@{ game = $game; bind = "$bind" } | ConvertTo-Json -Compress)
}

function Initialize-PrivateProfile([string]$Root, [string]$Name, [string[]]$Names) {
    if (Get-PrivateItem $Root) { throw 'This private profile already exists. Open it with its reserved roster.' }
    Test-PrivateRoster $Names
    # Publish only after the complete profile has been prepared.
    $temporary = Join-Path (Split-Path -Parent $Root) ('.prepare-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $temporary -ErrorAction Stop
    Install-PrivateRuntime $temporary
    $null = [IO.Directory]::CreateDirectory("$temporary/sandbox/Hades2Together")
    Write-PrivateText "$temporary/roster.txt" (($Names -join "`n") + "`n")
    Write-PrivateText "$temporary/profile.id" $Name
    [IO.Directory]::Move($temporary, $Root)
}

function Import-PrivateCheckpoint([string]$Root, [string]$Name, [string]$Path) {
    if (Get-PrivateItem $Root) { throw 'This private profile already exists. Choose a new name.' }
    $absolute = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $folder = Get-PrivatePath (Split-Path -Parent $absolute)
    $leaf = Split-Path -Leaf $absolute
    if ($leaf -cnotmatch '\Acheckpoint\.([01])\z') { throw 'Select an explicit checkpoint.0 or checkpoint.1 file.' }
    $slot = [int]$Matches[1]
    $source = Get-PrivateItem (Join-Path $folder $leaf)
    if (!$source -or $source.PSIsContainer) { throw 'The selected checkpoint file is missing.' }
    $lua = Get-Command texlua.exe -CommandType Application -ErrorAction Stop
    $helper = Join-Path $PSScriptRoot 'import-crossroads-checkpoint.lua'
    $parent = Split-Path -Parent $Root
    $temporary = Join-Path $parent ('.import-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $temporary -ErrorAction Stop
    try {
        $null = [IO.Directory]::CreateDirectory("$temporary/source")
        $snapshot = "$temporary/source/$leaf"
        $inputStream = [IO.File]::Open($source.FullName, 'Open', 'Read', 'Read')
        try {
            if ($inputStream.Length -gt (4MB + 128)) { throw 'The selected checkpoint exceeds the frame size limit.' }
            $outputStream = [IO.File]::Open($snapshot, 'CreateNew', 'Write', 'None')
            try { $inputStream.CopyTo($outputStream) } finally { $outputStream.Dispose() }
        } finally { $inputStream.Dispose() }
        Push-Location -LiteralPath $temporary
        try {
            $detail = & $lua.Source $helper $slot $Name
            if ($LASTEXITCODE -ne 0) { throw "Private checkpoint import failed. $($detail -join ' ')" }
        } finally { Pop-Location }

        $names = (Read-PrivateText "$temporary/roster.txt" 260).TrimEnd([char]10).Split([char]10)
        Test-PrivateRoster $names
        $origin = Read-PrivateText "$temporary/import-source.txt" 80
        if ($origin -cnotmatch '\A([a-z0-9][a-z0-9_-]{0,47})\n([1-9][0-9]{0,15})\n\z') {
            throw 'Invalid checkpoint origin.'
        }
        $sourceName = $Matches[1]
        $generation = [long]$Matches[2]
        if ($sourceName -ceq $Name) { throw 'Choose a private profile name different from the source.' }
        $progress = Read-PrivateText "$temporary/import-summary.txt" (128KB)
        Write-PrivateText "$temporary/import.json" (@{
            format = 'H2T.CrossroadsImport/1'; profile = $Name; sourceProfile = $sourceName
            generation = $generation; sourceHash = (Get-FileHash -LiteralPath $snapshot).Hash
            checkpointHash = (Get-FileHash -LiteralPath "$temporary/$leaf").Hash
            rosterHash = (Get-FileHash -LiteralPath "$temporary/roster.txt").Hash
            progress = @($progress -split "`n" | Where-Object { $_ })
        } | ConvertTo-Json -Depth 4 -Compress)
        [IO.File]::Delete($snapshot)
        [IO.Directory]::Delete("$temporary/source")
        [IO.File]::Delete("$temporary/import-source.txt")
        [IO.File]::Delete("$temporary/import-summary.txt")
        $null = [IO.Directory]::CreateDirectory("$temporary/sandbox/Hades2Together")
        Write-PrivateText "$temporary/profile.id" $Name
        Write-PrivateText "$temporary/initialized" '1'
        [IO.Directory]::Move($temporary, $Root)
    } finally {
        if ((Get-PrivateItem $temporary) -and (Split-Path -Parent (Get-PrivatePath $temporary)) -eq $parent) {
            [IO.Directory]::Delete($temporary, $true)
        }
    }
}

function Get-PrivateProcess([string]$Root, [string]$Exe) {
    $record = Read-PrivateJson "$Root/process.json"
    if (!$record -or $record.pid -le 0 -or $record.token -cne (Read-PrivateText "$Root/active.run" 32)) { return }
    $process = Get-Process -Id $record.pid -ErrorAction SilentlyContinue
    if (!$process) { return }
    try {
        if ($process.Path -ne $Exe -or $process.StartTime.ToUniversalTime().Ticks -ne [long]$record.started) { return }
        $null = $process.Handle
        if (!$process.HasExited) { return $process }
    } catch [InvalidOperationException] {
        # It exited between the PID lookup and the ownership check.
    }
}

function Start-PrivateAuthority([string]$Root, [string]$Exe, [string]$Runtime, [string]$LaunchStore) {
    $sandbox = Get-PrivatePath "$Root/sandbox"
    $null = Get-PrivatePath "$sandbox/Hades2Together"
    $mod = Get-PrivatePath "$Runtime/mod"
    # The loader is given a physical, per-profile mod root. Validate its tree
    # before a child process can traverse any entry.
    foreach ($folder in @($mod, $sandbox)) {
        $pending = [Collections.Generic.Stack[string]]::new()
        $pending.Push($folder)
        while ($pending.Count) {
            foreach ($entry in Get-ChildItem -LiteralPath $pending.Pop() -Force) {
                $physical = Get-PrivateItem $entry.FullName
                if ($physical.PSIsContainer) { $pending.Push($physical.FullName) }
            }
        }
    }
    foreach ($file in @('checkpoint.0','checkpoint.1','checkpoint.0.tmp','checkpoint.1.tmp','initialized','initialized.tmp')) {
        $null = Get-PrivateItem "$Root/$file"
    }
    $token = [Guid]::NewGuid().ToString('N')
    $sequencePath = Join-Path $LaunchStore 'launch-sequence.txt'
    $sequence = Read-PrivateText $sequencePath 16
    if ($sequence -and $sequence -cnotmatch '\A[1-9][0-9]{0,9}\z') { throw 'Invalid private launch sequence.' }
    $epoch = [long]$sequence + 1
    if ($epoch -gt 4000000000) { throw 'The private launch sequence is exhausted.' }
    Write-PrivateText $sequencePath ([string]$epoch)
    Write-PrivateText "$Root/active.run" $token
    $start = [Diagnostics.ProcessStartInfo]::new($Exe)
    $start.WorkingDirectory = Split-Path -Parent $Exe
    $start.UseShellExecute = $false
    $start.Arguments = '/Windowed=true /RequireFocusToUpdate=false /AllowSaveLoad=false /UseDevSaves=true ' +
        '/DevSavePathStr="' + $sandbox + '" /AllowControlHotSwap=false /DirectLoad=Hub_Main /DirectLoadShell=false'
    $start.EnvironmentVariables['USERPROFILE'] = $sandbox
    $start.EnvironmentVariables['SteamAppId'] = '1145350'
    $start.EnvironmentVariables['H2T_SAMPLER_SCRATCH_SHIP'] = $start.WorkingDirectory
    $start.EnvironmentVariables['rom_enabled'] = 'true'
    $start.EnvironmentVariables['rom_modding_root_folder'] = $mod
    $start.EnvironmentVariables['H2T_PRIVATE_ROOT'] = $Root
    $start.EnvironmentVariables['H2T_PRIVATE_RUN'] = $token
    $start.EnvironmentVariables['H2T_PRIVATE_EPOCH'] = [string]$epoch
    $process = [Diagnostics.Process]::Start($start)
    try {
        Write-PrivateText "$Root/process.json" (@{
            pid = $process.Id; started = [string]$process.StartTime.ToUniversalTime().Ticks; token = $token
        } | ConvertTo-Json -Compress)
    } catch {
        if (!$process.HasExited) { $process.Kill() }
        throw
    }
}

function Get-PrivateStatus([string]$Root, [string]$Name, $Metadata) {
    if (!$Metadata) { return @{ privateProfile = $Name; authority = 'missing'; checkpointState = 'none' } }
    $process = if ($Metadata.game) { Get-PrivateProcess $Root (Join-Path $Metadata.game 'Ship\Hades2.exe') }
    $token = Read-PrivateText "$Root/active.run" 32
    $hasRun = $token -cmatch '\A[0-9a-f]{32}\z'
    $result = @{
        privateProfile = $Name; authority = 'stopped'; primary = 1
        endpoint = if ($Metadata.bind) { "$($Metadata.bind):27780" } else { $null }
        checkpoint = if ($hasRun) { $null } else { 0 }
        checkpointState = if ($hasRun) { 'unavailable' } else { 'none' }
        roster = @(); progress = @(); current = @()
    }
    if ($Metadata.imported) {
        $result.importedFrom = @{
            profile = $Metadata.imported.sourceProfile; generation = $Metadata.imported.generation
            sha256 = $Metadata.imported.sourceHash
        }
        if (!$hasRun) {
            $result.checkpoint = $Metadata.imported.generation
            $result.checkpointState = 'imported'
            $result.progress = @($Metadata.imported.progress)
        }
    }
    if ($process) { $result.authority = 'status-unavailable'; $result.pid = $process.Id }
    $status = $null
    $closed = if ($hasRun -and !$process) { Read-PrivateJson "$Root/closed.json" }
    $confirmedStop = $closed -and $closed.token -ceq $token -and
        [string]$closed.generation -cmatch '\A[1-9][0-9]{0,15}\z'
    if ($confirmedStop -and $closed.request) {
        # This receipt was flushed before termination and is independent of
        # the periodically rewritten status file.
        $saved = Read-PrivateJson "$Root/$token.stop-progress.json" (128KB)
        $result.checkpoint = [long]$closed.generation
        if ($saved -and $saved.profile -ceq $Name -and $saved.token -ceq $token -and
            $saved.request -ceq $closed.request -and $saved.generation -eq $result.checkpoint -and $saved.progress) {
            $result.progress = @($saved.progress)
            $result.checkpointState = 'stopped-after-checkpoint'
        } else {
            $result.checkpointState = 'stopped-summary-unavailable'
            $result.reason = 'The stopped checkpoint has no matching committed progress receipt.'
        }
    } elseif ($hasRun) {
        $statusPath = "$(Get-PrivatePath "$Root/sandbox/Hades2Together")/status.txt"
        $attempts = if ($process) { 4 } else { 1 }
        for ($i = 1; $i -le $attempts; $i++) {
            try { $candidate = Read-PrivateText $statusPath } catch [IO.IOException] { $candidate = $null }
            if ($candidate -cmatch '(?:\A|\n)privateStatus=complete\r?\n\z' -and
                $candidate -cmatch "(?m)^privateProfile=$Name run=$token checkpoint=([0-9]{1,16}) checkpointState=(starting|pending|committed|failed|closing)\r?$") {
                $status = $candidate
                $result.checkpoint = [long]$Matches[1]
                $result.checkpointState = $Matches[2]
                break
            }
            if ($i -lt $attempts) { Start-Sleep -Milliseconds 20 }
        }
        if ($status) {
            if ($process) {
                $result.authority = if ($result.checkpointState -ceq 'starting') { 'starting' } else { 'running' }
                if ($status -cmatch '(?m)^privateListener=([^\r\n]+)') { $result.listener = $Matches[1] }
                $result.current = @($status -split '\r?\n' | Where-Object {
                    $_ -cmatch '^(hubQuest|hubQuestCredit|hubWallet|hubSpend|hubGift|gardenPlot|gardenOutcome|gardenCredit)='
                })
            } else {
                $result.checkpointState = 'last-observed-' + $result.checkpointState
            }
            if ($status -cmatch '(?m)^checkpointReason=([^\r\n]+)') { $result.reason = $Matches[1] }
            if ($status -cmatch '(?m)^checkpointWarning=([^\r\n]+)') { $result.warning = $Matches[1] }
            $result.progress = @($status -split '\r?\n' | Where-Object { $_ -cmatch '^committed' })
        }
        if ($confirmedStop) {
            # An older launcher only recorded the generation. A complete
            # status receipt of that exact generation is its only summary.
            $hasMatchingProgress = $result.checkpoint -eq [long]$closed.generation -and $result.progress.Count -gt 0
            $result.checkpoint = [long]$closed.generation
            $result.Remove('reason')
            $result.Remove('warning')
            if ($hasMatchingProgress) {
                $result.checkpointState = 'stopped-after-checkpoint'
            } else {
                $result.checkpointState = 'stopped-summary-unavailable'
                $result.progress = @()
                $result.reason = 'The older stop receipt recorded only the checkpoint number. Reopen to read its progress.'
            }
        }
    }
    if ($result.authority -ceq 'status-unavailable') {
        $result.reason = 'Waiting for a complete status receipt from the current authority.'
        if ([DateTime]::UtcNow -gt $process.StartTime.ToUniversalTime().AddSeconds(15)) {
            $result.reason = 'No complete status receipt from the current authority. Check the mod log in this profile.'
        }
    }
    for ($i = 1; $i -le 4; $i++) {
        $connected = if (!$process) { $false } elseif ($status -cmatch "(?m)^profileSeat=$i connected=(true|false)\r?$") {
            $Matches[1] -ceq 'true'
        }
        $result.roster += @{ seat = $i; name = $Metadata.names[$i - 1]; primary = $i -eq 1
            connected = $connected }
    }
    return $result
}

function Sync-PrivateCheckpoint([string]$Root, [long]$Generation) {
    $path = "$Root/checkpoint.$($Generation % 2)"
    $file = Get-PrivateItem $path
    if (!$file -or $file.PSIsContainer) { throw 'The acknowledged checkpoint file is unavailable.' }
    $stream = [IO.File]::Open($file.FullName, 'Open', 'ReadWrite', 'Read')
    try {
        $header = [Collections.Generic.List[byte]]::new()
        for ($i = 0; $i -lt 128; $i++) {
            $byte = $stream.ReadByte()
            if ($byte -lt 0 -or $byte -eq 10) { break }
            $header.Add([byte]$byte)
        }
        $frame = [Text.Encoding]::ASCII.GetString($header.ToArray())
        if ($byte -ne 10 -or $frame -cnotmatch "\AH2TCP1 $Generation ([1-9]\d*) [0-9a-f]{8}\z" -or
            [long]$Matches[1] -ne $stream.Length - $stream.Position) {
            throw 'The acknowledged checkpoint file is incomplete.'
        }
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function Stop-PrivateAuthority([string]$Root, [string]$Name, $Metadata) {
    $process = Get-PrivateProcess $Root (Join-Path $Metadata.game 'Ship\Hades2.exe')
    if (!$process) { return }
    $token = Read-PrivateText "$Root/active.run" 32
    if ($token -cnotmatch '\A[0-9a-f]{32}\z') { throw 'The owned authority has no confirmed run token.' }
    $request = [Guid]::NewGuid().ToString('N')
    $stopPath = "$Root/$token.stop"
    Write-PrivateText $stopPath $request
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(3)
        do {
            try { $ack = Read-PrivateText "$Root/$token.ack" } catch [IO.IOException] { $ack = $null }
            $progress = @()
            if ($ack -cmatch "\AprivateStopProfile=$Name run=$token request=$request checkpoint=([1-9][0-9]{0,15})\n((?:committed[^\r\n]*\n)+)privateStop=complete\n\z") {
                $generation = [long]$Matches[1]
                $progress = @($Matches[2].TrimEnd([char]10) -split '\n')
            } elseif ($ack -cmatch "\A$request ([1-9][0-9]{0,15})\z") {
                # Already-created profiles can still run the older mod copy.
                # It freezes on ACK and keeps publishing status until stopped.
                $generation = [long]$Matches[1]
                $live = Get-PrivateStatus $Root $Name $Metadata
                if ($live.pid -eq $process.Id -and $live.checkpoint -eq $generation -and $live.checkpointState -ceq 'closing') {
                    $progress = @($live.progress)
                }
            }
            if ($progress.Count) {
                Sync-PrivateCheckpoint $Root $generation
                Write-PrivateText "$Root/$token.stop-progress.json" (@{
                    profile = $Name; token = $token; request = $request; generation = $generation; progress = $progress
                } | ConvertTo-Json -Depth 4 -Compress)
                if (!$process.HasExited) {
                    $process.Kill()
                    if (!$process.WaitForExit(3000)) { throw 'The checkpoint committed, but authority exit could not be confirmed.' }
                }
                Write-PrivateText "$Root/closed.json" (@{
                    token = $token; request = $request; generation = $generation
                } | ConvertTo-Json -Compress)
                return
            }
            if ($process.HasExited) { throw 'The authority exited before acknowledging the checkpoint.' }
            Start-Sleep -Milliseconds 80
        } while ([DateTime]::UtcNow -lt $deadline)
        $status = Get-PrivateStatus $Root $Name $Metadata
        $reason = if ($status.reason) { $status.reason } else { 'no confirmed quiet Crossroads checkpoint' }
        throw "Authority kept running. Stop can be retried after the checkpoint succeeds ($reason)."
    } finally { [IO.File]::Delete($stopPath) }
}

function Lock-PrivateStore([string]$Store) {
    $null = [IO.Directory]::CreateDirectory($Store)
    $lockPath = Join-Path $Store 'authority.lock'
    $null = Get-PrivateItem $lockPath
    try { return [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] { throw 'Another private profile operation is running. Check status and retry.' }
}

function Invoke-PrivateProfile([string[]]$Words) {
    $action = $Words[0]
    $name = $Words[1]
    $argumentCount = switch -CaseSensitive ($action) {
        'create' { @(2, 6) }
        'import' { @(3) }
        default { @(2) }
    }
    if ($argumentCount -notcontains $Words.Count -or $action -cnotin @('create','import','open','status','stop') -or
        $name -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,47}\z' -or $name -match '\A(con|prn|aux|nul|com[0-9]|lpt[0-9])\z') {
        throw 'Use profile create <name> [<seat1> <seat2> <seat3> <seat4>] | import <new-name> <checkpoint.0|checkpoint.1> | open <name> | status <name> | stop <name>.'
    }
    $local = Get-PrivateLocalRoot
    $launchStore = Get-PrivatePath (Join-Path $local 'Hades2Together\CrossroadsProfiles')
    $store = if ($env:H2T_PROFILE_STORE) { Get-PrivatePath $env:H2T_PROFILE_STORE } else { $launchStore }
    $root = Get-PrivatePath (Join-Path $store $name)
    if ($action -ceq 'status') { return Get-PrivateStatus $root $name (Get-PrivateMetadata $root $name) }
    $lock = Lock-PrivateStore $(if ($action -ceq 'import') { $store } else { $launchStore })
    $storeLock = $null
    try {
        if ($action -cne 'import' -and $store -ne $launchStore) { $storeLock = Lock-PrivateStore $store }
        if ($action -ceq 'import') {
            Import-PrivateCheckpoint $root $name $Words[2]
            return Get-PrivateStatus $root $name (Get-PrivateMetadata $root $name)
        }
        if ($action -cin @('create','open') -and (Get-Process Hades2 -ErrorAction SilentlyContinue)) {
            throw 'Close the existing Hades II application before launching a private authority.'
        }
        if ($action -ceq 'create') {
            $names = if ($Words.Count -eq 6) { $Words[2..5] } else { 'PlayerA','PlayerB','PlayerC','PlayerD' }
            Initialize-PrivateProfile $root $name $names
        }
        $metadata = Get-PrivateMetadata $root $name
        if (!$metadata) { throw 'The private profile does not exist. Create it first.' }
        if ($action -ceq 'stop') {
            if ($metadata.game) { Stop-PrivateAuthority $root $name $metadata }
        } else {
            if (!$metadata.game -and $metadata.imported) {
                $temporary = Join-Path $root ('.runtime-' + [Guid]::NewGuid().ToString('N'))
                Install-PrivateRuntime $temporary
                [IO.Directory]::Move($temporary, $metadata.runtime)
                $metadata = Get-PrivateMetadata $root $name
            }
            Start-PrivateAuthority $root (Get-PrivateRuntime $metadata.game) $metadata.runtime $launchStore
        }
        return Get-PrivateStatus $root $name $metadata
    } finally {
        if ($storeLock) { $storeLock.Dispose() }
        $lock.Dispose()
    }
}

function Send-PrivateProfileResponse($Context, [string]$Address) {
    $request = $Context.Request
    $method = if ($request.Url.AbsolutePath -ceq '/api/profile/action') { 'POST' } else { 'GET' }
    if ($request.HttpMethod -cne $method) {
        $Context.Response.Headers['Allow'] = $method
        Write-Response $Context 405 'text/plain' "ERR $method required"
        return
    }
    if (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $Address) -or
        $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
        Write-Response $Context 403 'text/plain' 'ERR local page required'
        return
    }
    try {
        $query = Get-WebQuery $request.Url
        if ($null -eq $query -or !$query.ContainsKey('name') -or $request.HasEntityBody) { throw 'Expected a profile name.' }
        if ($method -ceq 'GET' -and $query.Count -eq 1) {
            $words = @('status', $query.name)
        } elseif ($method -ceq 'POST' -and $query.action -cin @('create','open','stop')) {
            $words = @($query.action, $query.name)
            if ($query.Count -eq 6 -and $query.action -ceq 'create') {
                $words += @($query.seat1, $query.seat2, $query.seat3, $query.seat4)
            } elseif ($query.Count -ne 2) { throw 'Invalid profile action fields.' }
        } else { throw 'Invalid profile action.' }
        Write-Response $Context 200 'application/json' (Invoke-PrivateProfile $words | ConvertTo-Json -Depth 6 -Compress)
    } catch {
        Write-Response $Context 400 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
    }
}
