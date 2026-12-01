[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)][ValidateSet('start', 'status', 'stop', 'reload-campaign')][string]$Action,
    [string]$CampaignAdapter,
    [string]$CampaignAuthority
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$stage = [IO.File]::ReadAllText("$root/stage-name.txt")
$morosState = [IO.File]::ReadAllText("$root/moros-state.txt")
$combatState = [IO.File]::ReadAllText("$root/combat-state.txt")
$gardenFile = "$root/garden-state.txt"
$gardenState = if (Test-Path -LiteralPath $gardenFile) { [IO.File]::ReadAllText($gardenFile) } else { 'none' }
$map = if ($stage -in 'RoomBoundary', 'NightBoundary') {
    $value = [IO.File]::ReadAllText("$root/stage-map.txt")
    if ($value -cnotin 'F_Combat01', 'F_Combat02', 'F_Opening01', 'Hub_PreRun', 'Hub_Main') {
        throw 'Invalid boundary stage map.'
    }
    $value
} elseif ($stage -eq 'Campaign') {
    'F_Opening01'
} elseif ($stage -eq 'EndingCredits') {
    'I_DeathAreaRestored'
} elseif ($stage -eq 'HadesSpear') {
    'I_PostBoss01'
} elseif ($stage -eq 'Guardian') {
    $value = [IO.File]::ReadAllText("$root/stage-map.txt")
    if ($value -cnotmatch '\A[FGHINOPQ]_Boss01\z') { throw 'Invalid Guardian stage map.' }
    $value
} elseif ($stage -eq 'F_Combat01') { 'F_Combat01' } else { 'Hub_Main' }
$profilePath = "$root\profile"
$ship = "$root\Ship"
$exe = "$ship\Hades2.exe"
$pidFile = "$root\authority.pid"
$startFile = "$root\authority-start.txt"
$statusFile = "$profilePath\Hades2Together\status.txt"
$endpoint = '127.0.0.1:27780'
if ($Action -eq 'reload-campaign') {
    $cauldron = $stage -ceq 'Hub_Main' -and [IO.File]::Exists("$root/hub-state.txt") -and [IO.File]::ReadAllText("$root/hub-state.txt") -ceq 'Cauldron'
    if (($stage -cnotin 'Campaign', 'Guardian', 'EndingCredits', 'HadesSpear' -and !$cauldron) -or !($CampaignAdapter -or $CampaignAuthority)) {
        throw 'Use reload-campaign -CampaignAdapter <path> and/or -CampaignAuthority <path> with a running Campaign, Guardian, Cauldron, EndingCredits or HadesSpear package.'
    }
} elseif ($CampaignAdapter -or $CampaignAuthority) {
    throw '-CampaignAdapter and -CampaignAuthority apply to reload-campaign.'
}

if ($Action -eq 'start') {
    if (Get-Process Hades2 -ErrorAction SilentlyContinue) { throw 'Close the existing Hades II process first.' }
    if (Test-Path -LiteralPath $pidFile) { throw 'This stage was already started. Prepare a fresh stage to reset it.' }
    $null = New-Item -ItemType File -Path $pidFile
    $originalProfile = $env:USERPROFILE
    $originalShip = $env:H2T_SAMPLER_SCRATCH_SHIP
    $originalApp = $env:SteamAppId
    $authority = $null
    try {
        $env:USERPROFILE = $profilePath
        $env:H2T_SAMPLER_SCRATCH_SHIP = $ship
        $env:SteamAppId = '1145350'
        $options = @('/AllowSaveLoad=false', '/UseDevSaves=true', ('/DevSavePathStr="' + $profilePath + '"'),
            "/DirectLoad=$map", '/DirectLoadShell=false', '/RequireFocusToUpdate=false',
            '/AllowControlHotSwap=false', '/Windowed=true')
        $authority = Start-Process -FilePath $exe -WorkingDirectory $ship -ArgumentList $options -PassThru
        [IO.File]::WriteAllText($pidFile, $authority.Id.ToString())
        if (!$authority.HasExited) {
            [IO.File]::WriteAllText($startFile, $authority.StartTime.ToUniversalTime().Ticks.ToString())
        }
    } catch {
        if (!$authority) { Remove-Item -LiteralPath $pidFile }
        throw
    } finally {
        $env:USERPROFILE = $originalProfile
        $env:H2T_SAMPLER_SCRATCH_SHIP = $originalShip
        $env:SteamAppId = $originalApp
    }
    "stage=$stage state=starting pid=$($authority.Id) endpoint=$endpoint"
    return
}

if (!(Test-Path -LiteralPath $pidFile)) {
    if ($Action -eq 'reload-campaign') { throw 'Start the stage first.' }
    $state = if ($Action -eq 'stop') { 'already-stopped' } else { 'staged' }
    "stage=$stage state=$state endpoint=$endpoint morosState=$morosState combatState=$combatState gardenState=$gardenState"
    return
}
$authorityId = 0
if (![int]::TryParse([IO.File]::ReadAllText($pidFile), [ref]$authorityId)) {
    if ($Action -eq 'reload-campaign') { throw 'Cannot reload: stage launch has no confirmed PID yet.' }
    if ($Action -eq 'stop') { throw 'Cannot stop: stage launch has no confirmed PID yet.' }
    "stage=$stage state=unconfirmed endpoint=$endpoint morosState=$morosState combatState=$combatState gardenState=$gardenState"
    return
}
$authority = Get-Process -Id $authorityId -ErrorAction SilentlyContinue
if (!$authority) {
    if ($Action -eq 'reload-campaign') { throw 'Cannot reload: the stage authority has stopped.' }
    $state = if ($Action -eq 'stop') { 'already-stopped' } else { 'stopped' }
    "stage=$stage state=$state pid=$authorityId endpoint=$endpoint morosState=$morosState combatState=$combatState gardenState=$gardenState"
    return
}
if ($Action -eq 'stop' -and $authority.Path -eq $exe) {
    # Retain a handle to this process through the identity check and stop.
    $null = $authority.Handle
}
$startTicks = 0L
$owned = $authority.Path -eq $exe -and (Test-Path -LiteralPath $startFile) -and
    [long]::TryParse([IO.File]::ReadAllText($startFile), [ref]$startTicks) -and
    $authority.StartTime.ToUniversalTime().Ticks -eq $startTicks
if (!$owned) {
    if ($Action -eq 'reload-campaign') { throw "Cannot reload: PID $authorityId does not match this stage." }
    if ($Action -eq 'stop') { throw "Cannot stop: PID $authorityId does not match this stage's executable and start time." }
    "stage=$stage state=unconfirmed pid=$authorityId endpoint=$endpoint morosState=$morosState combatState=$combatState gardenState=$gardenState"
    return
}
if ($Action -eq 'stop') {
    $authority.Kill()
    if (!$authority.WaitForExit(5000)) { throw "Cannot confirm exit of stage PID $authorityId." }
    "stage=$stage state=stopped pid=$authorityId endpoint=$endpoint"
    return
}
if ($Action -eq 'reload-campaign') {
    $plugin = "$ship/ReturnOfModding/plugins/MuGdxy-Hades2Together"
    # The authority module is reloaded together with hack/game.lua, which imports it.
    $replacements = @()
    if ($CampaignAuthority) { $replacements += , @($CampaignAuthority, 'campaign_authority.lua') }
    if ($CampaignAdapter) { $replacements += , @($CampaignAdapter, 'campaign_actions.lua') }
    foreach ($replacement in $replacements) {
        $target = Get-Item -LiteralPath "$plugin/hack/$($replacement[1])"
        if ($target.PSIsContainer -or ($target.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "The staged $($replacement[1]) must be a physical file."
        }
        for ($directory = $target.Directory; $directory; $directory = $directory.Parent) {
            if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Campaign module must have a physical parent: $($directory.FullName)"
            }
        }
        $source = Get-Item -LiteralPath $replacement[0]
        $temporary = Join-Path $root ([Guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [IO.File]::Copy($source.FullName, $temporary)
            [IO.File]::Replace($temporary, $target.FullName, [System.Management.Automation.Language.NullString]::Value)
            # ROM watches last-write changes, while File.Replace publishes a rename.
            [IO.File]::SetLastWriteTimeUtc($target.FullName, [DateTime]::UtcNow)
        } finally {
            [IO.File]::Delete($temporary)
        }
    }
    "stage=$stage state=reload-requested pid=$authorityId module=$(($replacements | ForEach-Object { $_[1] }) -join ',')"
    return
}
"pid=$authorityId endpoint=$endpoint"
# The authority rewrites this file in place on every frame. ReadAllText holds a
# read-only share while it reads. If a publisher already has the file open,
# give it a short window to finish and read the completed report again.
for ($attempt = 0; $attempt -lt 6; $attempt++) {
    try {
        $status = Get-Item -LiteralPath $statusFile
        if ($status.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddSeconds(-5)) { break }
        $snapshot = [IO.File]::ReadAllText($status.FullName)
        if ($snapshot -cmatch "(?m)^stage=$stage state=(?:ready|running) scene=[^\r\n]+\r?\n\z") {
            $snapshot.TrimEnd()
            return
        }
    } catch [System.Management.Automation.ItemNotFoundException] {
        # The authority has not published yet.
        break
    } catch [System.IO.IOException] {
        # A publisher owns the file for this frame.
    }
    if ($attempt -lt 5) { Start-Sleep -Milliseconds 20 }
}
"stage=$stage state=unconfirmed scene=unconfirmed map=unconfirmed instance=none morosState=$morosState mapGeneration=none combatState=$combatState gardenState=$gardenState"
