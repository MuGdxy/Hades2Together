# Shared dispatcher for the CLI and control page. An ID names a physical
# child of the operator's stage store.
$stagePresets = @{
    Hub_Main = @('none', 'Cauldron')
    QuestUnlockMoros = @('Ready', 'Unmet')
    F_Combat01 = @('Combat', 'DoorReady', 'BoonReady')
    DoraGift = @('Affordable', 'Unaffordable', 'Ineligible')
    MysteryGarden = @('Seeded', 'Harvestable')
    RoomBoundary = @('HandoffBefore', 'HandoffAfter', 'HandoffGuestDown', 'HandoffPrimaryDown')
    NightBoundary = @('DepartureReady', 'Departed', 'Returned')
    Campaign = @('none')
    EndingCredits = @('none')
    HadesSpear = @('none')
    Guardian = @('Hecate', 'Scylla', 'Cerberus', 'Chronos', 'Polyphemus', 'Eris', 'Prometheus', 'Typhon')
}
$stageActions = @('Attack1', 'Attack2', 'Attack3', 'Rush', 'Use', 'Shout', 'Select', 'Cancel')

function Test-InputAxis([string]$Axis) {
    $number = 0.0
    return [double]::TryParse($Axis, [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and $number -ge -1 -and $number -le 1
}

function Get-StageItem([string]$Path) {
    $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Stage paths must be physical.'
    }
    return $item
}

function Get-StageStore([switch]$Create) {
    $path = if ($env:H2T_STAGE_ROOT) { $env:H2T_STAGE_ROOT } else { Join-Path $control 'stages' }
    if ($path -notmatch '\A[A-Za-z]:[\\/]') { throw 'H2T_STAGE_ROOT must be an absolute local directory.' }
    $path = [IO.Path]::GetFullPath($path)
    for ($ancestor = [IO.DirectoryInfo]::new($path); $ancestor; $ancestor = $ancestor.Parent) {
        $item = Get-StageItem $ancestor.FullName
        if ($item -and -not $item.PSIsContainer) { throw 'The stage store must be a directory.' }
    }
    if ($Create) { $null = [IO.Directory]::CreateDirectory($path) }
    return $path
}

function Test-StageId([string]$Id) {
    return $Id -cmatch '\A[a-z0-9][a-z0-9_-]{0,47}\z' -and
        $Id -notmatch '\A(con|prn|aux|nul|com[0-9]|lpt[0-9])\z'
}

function Read-StageRecord([string]$Path) {
    $item = Get-StageItem $Path
    if ($item -and -not $item.PSIsContainer) {
        return ([IO.File]::ReadAllText($item.FullName) | ConvertFrom-Json -ErrorAction Stop)
    }
}

function Get-OwnedStageProcess($Record, [string]$Exe) {
    if (-not $Record -or $Record.pid -le 0) { return }
    $process = Get-Process -Id $Record.pid -ErrorAction SilentlyContinue
    try {
        if ($process -and $process.Path -eq $Exe -and -not $process.HasExited -and
            $process.StartTime.ToUniversalTime().Ticks -eq [long]$Record.started) { return $process }
    } catch [InvalidOperationException] {
        # The worker may have just exited.
    }
}

function Save-StageProcess([string]$Path, $Process, [string]$Journal) {
    $null = Get-StageItem $Path
    $record = @{ pid = $Process.Id; started = [string]$Process.StartTime.ToUniversalTime().Ticks; journal = $Journal }
    $temporary = $Path + '.' + [Guid]::NewGuid().ToString('N')
    try {
        [IO.File]::WriteAllText($temporary, ($record | ConvertTo-Json -Compress))
        if ([IO.File]::Exists($Path)) {
            # Windows PowerShell converts an untyped null to an empty backup path.
            [IO.File]::Replace($temporary, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } catch {
        [IO.File]::Delete($temporary)
        throw
    }
}

function Start-StagePreparation([string]$Store, [string]$Root, [string]$Preset, [string]$Variant, [string[]]$Prerequisite) {
    if (-not (Test-Path -LiteralPath "$PSScriptRoot/prepare-stage.ps1" -PathType Leaf)) {
        throw 'The stage launcher is unavailable.'
    }
    if (-not $env:H2T_STAGE_GAME_ROOT -or -not $env:H2T_STAGE_PLAYER_LOADER -or -not $env:H2T_STAGE_LOADER_PLUGINS) {
        throw 'Configure H2T_STAGE_GAME_ROOT, H2T_STAGE_PLAYER_LOADER and H2T_STAGE_LOADER_PLUGINS on the control server.'
    }
    if (Get-StageItem $Root) { throw 'Use a fresh stage ID.' }
    $jobs = Join-Path $Store '.prepare'
    $null = Get-StageItem $jobs
    $null = [IO.Directory]::CreateDirectory($jobs)
    $job = Join-Path $jobs (Split-Path $Root -Leaf)
    if (Get-StageItem $job) { throw 'This stage ID has a preparation request. Use a fresh stage ID.' }
    $null = New-Item -ItemType Directory -Path $job -ErrorAction Stop
    $request = @{ preset = $Preset; variant = $Variant }
    if ($Prerequisite) { $request.prerequisites = $Prerequisite }
    if ($Preset -ceq 'Campaign' -and $env:H2T_CAMPAIGN_DRIVER -cmatch '\A[0-9a-f]{32}\z') {
        $request.campaignOwner = $env:H2T_CAMPAIGN_DRIVER
    }
    [IO.File]::WriteAllText("$job/preset.json", ($request | ConvertTo-Json -Compress))
    try {
        $process = Start-Process powershell.exe -WindowStyle Hidden -PassThru -ErrorAction Stop -ArgumentList @(
            '-NoProfile', '-NonInteractive', '-File', ('"' + $PSScriptRoot + '/stage-prepare-job.ps1"'),
            '-Out', ('"' + $Root + '"'), '-JobDirectory', ('"' + $job + '"'), '-Preset', $Preset, '-Variant', $Variant)
        Save-StageProcess "$job/process.json" $process
    } catch {
        [IO.File]::WriteAllText("$job/error.txt", $_.Exception.Message)
        throw
    }
    return @{ message = "queued preparation for $(Split-Path $Root -Leaf) ($Preset / $Variant)" }
}

function Get-StagePackage([string]$Root) {
    if (-not (Get-StageItem $Root).PSIsContainer) { return }
    $marker = Get-StageItem "$Root/stage-name.txt"
    $launcher = Get-StageItem "$Root/stage.ps1"
    if (-not $marker -or -not $launcher -or $marker.PSIsContainer -or $launcher.PSIsContainer) { return }
    $preset = [IO.File]::ReadAllText($marker.FullName).Trim()
    if ($preset -cnotin $stagePresets.Keys) { return }
    foreach ($name in 'moros-state.txt', 'combat-state.txt') {
        $item = Get-StageItem "$Root/$name"
        if (-not $item -or $item.PSIsContainer) { return }
    }
    $variant = 'none'
    $variantFile = @{ QuestUnlockMoros = 'moros-state.txt'; F_Combat01 = 'combat-state.txt';
        DoraGift = 'dora-state.txt'; MysteryGarden = 'garden-state.txt';
        RoomBoundary = 'boundary-state.txt'; NightBoundary = 'boundary-state.txt'; Guardian = 'guardian-state.txt' }[$preset]
    if ($preset -ceq 'Hub_Main' -and (Get-StageItem "$Root/hub-state.txt")) { $variantFile = 'hub-state.txt' }
    if ($variantFile) {
        $item = Get-StageItem "$Root/$variantFile"
        if (-not $item -or $item.PSIsContainer) { return }
        $variant = [IO.File]::ReadAllText($item.FullName).Trim()
    }
    if ($variant -cnotin $stagePresets[$preset]) { return }
    if ($preset -cin @('RoomBoundary', 'NightBoundary', 'Guardian')) {
        $map = Get-StageItem "$Root/stage-map.txt"
        if (-not $map -or $map.PSIsContainer) { return }
    }
    return @{ preset = $preset; variant = $variant; launcher = $launcher.FullName }
}

function Get-StageClient([string]$Root, [int]$Seat) {
    $folder = "$Root/managed-players"
    if (-not (Get-StageItem $folder).PSIsContainer) { return }
    $record = Read-StageRecord "$folder/$Seat.json"
    if (-not $record -or $record.journal -cnotmatch '\A[0-9a-f]{32}\z') { return }
    $journal = "$folder/$($record.journal)"
    $exe = (Get-Command texlua.exe -ErrorAction SilentlyContinue).Source
    $process = if ($exe) { Get-OwnedStageProcess $record $exe }
    $receipt = Get-StageItem "$journal.joined"
    $assigned = if ($receipt -and -not $receipt.PSIsContainer) { [IO.File]::ReadAllText($receipt.FullName).Trim() }
    $last = $null
    foreach ($extension in '.err', '.log') {
        $file = Get-StageItem "$journal$extension"
        if ($file -and -not $file.PSIsContainer -and $file.Length) {
            $last = (Get-Content -LiteralPath $file.FullName -Tail 4 -ErrorAction SilentlyContinue) -join [char]10
            break
        }
    }
    return @{ process = $process; assigned = $assigned; last = $last; journal = $journal; token = $record.journal;
        closing = [IO.File]::Exists("$journal.closing") }
}

function Get-StageFields([string]$Line) {
    $data = @{}
    if ($Line -cnotmatch '^(campaign|guardian|cauldron)' -and $Line -cmatch ' reason=(.*)\z') {
        $data.reason = $Matches[1]
        $Line = $Line.Substring(0, $Line.IndexOf(' reason=', [StringComparison]::Ordinal))
    }
    foreach ($field in [regex]::Matches($Line, '(\w+)=([^\s]+)')) {
        $data[$field.Groups[1].Value] = $field.Groups[2].Value
    }
    return $data
}

function Get-StageWalletResult($Client, $Summary) {
    if (-not $Client.process -or $Client.closing) { return }
    $item = Get-StageItem "$($Client.journal).wallet"
    if (-not $item -or $item.PSIsContainer) { return }
    $line = Get-Content -LiteralPath $item.FullName -Encoding UTF8 -Tail 1 -ErrorAction SilentlyContinue
    if ($line -cnotmatch '^walletResult=(quote|spend) ') { return }
    $result = Get-StageFields $line
    if ($result.seat -ceq $Client.assigned -and $result.generation -ceq $Summary.mapGeneration) { return $result }
}

function Get-StageQueue([string]$Root) {
    foreach ($folder in "$Root/profile", "$Root/profile/Hades2Together") {
        if (-not (Get-StageItem $folder).PSIsContainer) { throw 'The package profile is missing.' }
    }
    $queue = "$Root/profile/Hades2Together/commands.txt"
    $null = Get-StageItem $queue
    return $queue
}

function Confirm-StageAuthorityFiles([string]$Root) {
    $null = Get-StageQueue $Root
    foreach ($relative in 'authority.pid', 'authority-start.txt', 'profile/Hades2Together/status.txt') {
        $item = Get-StageItem (Join-Path $Root $relative)
        if ($item.PSIsContainer) { throw 'An authority receipt must be a file.' }
    }
}

function Get-CampaignDirectory([string]$Store, [string]$Id) {
    $parent = Join-Path $Store '.campaign'
    $directory = Join-Path $parent $Id
    foreach ($path in $parent, $directory) {
        $item = Get-StageItem $path
        if ($item -and -not $item.PSIsContainer) { throw 'The campaign evidence path must be a directory.' }
    }
    return $directory
}

function Get-CampaignResult([string]$Store, [string]$Id) {
    $directory = Get-CampaignDirectory $Store $Id
    $result = Read-StageRecord "$directory/status.json"
    if ($result) {
        if ($result.status -cin @('preparing', 'starting', 'connecting', 'running') -and $result.driverPid -and
            -not (Get-Process -Id $result.driverPid -ErrorAction SilentlyContinue)) {
            $result.status = 'interrupted'
            $result.message = 'The driver exited. Resume the same live stage with the original target and room limit.'
            $result.summary = "INTERRUPTED · $($result.message)`n$($result.summary)"
        }
        $defeat = Read-StageRecord "$directory/player-defeat.json"
        if ($defeat -and $defeat.runId -ceq $result.runId) {
            $result | Add-Member -NotePropertyName playerDefeat -NotePropertyValue @{
                request = $defeat.request; seat = $defeat.seat; actor = $defeat.actor
                room = $defeat.room; state = $defeat.state; receipt = $defeat.receipt
            }
        }
        return $result
    }
    if (Get-StageItem "$directory/owner.json") { return @{ id = $Id; status = 'starting' } }
    return @{ id = $Id; status = 'none' }
}

function Get-CampaignPython {
    $python = (Get-Command python.exe -ErrorAction Stop).Source
    $runner = Join-Path $PSScriptRoot 'campaign/runner.py'
    if (-not [IO.File]::Exists($runner)) { throw 'The campaign runner is unavailable in this checkout.' }
    return @{ python = $python; runner = $runner }
}

function Start-CampaignWebRun([string]$Id, [string]$Target, [string]$Rooms) {
    if (-not (Test-StageId $Id) -or $Target -cnotin @('main', 'epilogue') -or
        ($Rooms -and $Rooms -cnotmatch '\A(?:[1-9][0-9]{0,2})\z')) {
        throw 'Use a valid campaign ID, main or epilogue, and optionally 1-999 diagnostic rooms.'
    }
    $store = Get-StageStore -Create
    $directory = Get-CampaignDirectory $store $Id
    $owner = Read-StageRecord "$directory/owner.json"
    if ($owner) {
        if ($owner.target -cne $Target -or [string]$owner.rooms -cne $Rooms) {
            throw 'Resume with the recorded target and room limit.'
        }
        $status = (Get-CampaignResult $store $Id).status
        if ($status -cin @('pass', 'diagnostic')) { throw 'This campaign already has a completed report.' }
        if ($status -cin @('preparing', 'starting', 'connecting', 'running')) { throw 'This campaign driver is already running.' }
    } else {
        foreach ($path in (Join-Path $store $Id), (Join-Path $store ".prepare/$Id")) {
            if (Get-StageItem $path) { throw 'Use a fresh ID for an automated campaign.' }
        }
    }
    $app = Get-CampaignPython
    $arguments = @('-B', ('"' + $app.runner + '"'), 'run', $Id, $Target, '--store', ('"' + $store.TrimEnd('\') + '\."'))
    if ($Rooms) { $arguments += @('--rooms', $Rooms) }
    $process = Start-Process -FilePath $app.python -ArgumentList $arguments -WindowStyle Hidden -ErrorAction Stop -PassThru
    # Let the asynchronous driver publish its selectable entry.
    for ($attempt = 0; $attempt -lt 20 -and -not (Get-StageItem "$directory/owner.json"); $attempt++) {
        if ($process.HasExited) { throw 'The campaign driver exited before publishing an owned entry.' }
        Start-Sleep -Milliseconds 50
    }
    return @{ message = "Campaign runner started for $Id. Refresh to read its status." }
}

function Get-StageView([string]$Store, [string]$Id) {
    $root = Join-Path $Store $Id
    $package = Get-StagePackage $root
    $job = Join-Path $Store ".prepare/$Id"
    $driverOwned = $false
    $request = $null
    if ((Get-StageItem (Split-Path $job -Parent)).PSIsContainer -and (Get-StageItem $job).PSIsContainer) {
        $errorFile = Get-StageItem "$job/error.txt"
        $request = Read-StageRecord "$job/preset.json"
        $driverOwned = $request.campaignOwner -and $request.campaignOwner -ceq $env:H2T_CAMPAIGN_DRIVER
        if (-not $package -and -not $errorFile) {
            $worker = Get-OwnedStageProcess (Read-StageRecord "$job/process.json") (Get-Command powershell.exe).Source
            if (-not $worker) {
                # The worker can publish its result between the initial reads and this process check.
                $package = Get-StagePackage $root
                $errorFile = Get-StageItem "$job/error.txt"
            }
        }
        if ($errorFile -or -not $package) {
            $message = if ($errorFile) { [IO.File]::ReadAllText($errorFile.FullName) }
                elseif (-not $worker) { 'The preparation worker exited before publishing the package.' }
            return @{ id = $Id; preset = $request.preset; variant = $request.variant; driverOwned = [bool]$driverOwned;
                state = $(if ($message) { 'error' } else { 'queued' }); error = $message;
                campaignRun = $(if ($request.preset -ceq 'Campaign') { Get-CampaignResult $Store $Id }) }
        }
    }
    if (-not $package) {
        $result = Get-CampaignResult $Store $Id
        if ($result.status -cne 'none') { return @{ id = $Id; preset = 'Campaign'; state = 'preparing'; campaignRun = $result } }
        throw 'Stage ID has no prepared package or preparation request.'
    }
    Confirm-StageAuthorityFiles $root
    # The package verifies PID and receipt freshness before returning native readback.
    $snapshot = (& $package.launcher status) -join [char]10
    $rows = $snapshot -split '\r?\n'
    $summary = Get-StageFields ($rows | Where-Object { $_ -cmatch '^stage=' } | Select-Object -Last 1)
    if ($summary.stage -cne $package.preset) { throw 'The stage status does not match the selected package.' }
    $canAct = ($summary.state -cin @('running', 'ready')) -and $summary.saveDisabled -ceq 'true' -and
        (Test-PollingAuthority $snapshot)
    $roster = [regex]::Match($snapshot, '(?m)^OK role=serve players=\d+ roster=([^\r\n]+)').Groups[1].Value
    $heroes = @($rows | Where-Object { $_ -cmatch '^hero id=' } | ForEach-Object { Get-StageFields $_ })
    $players = foreach ($seat in 1..4) {
        $info = Get-StageFields ($rows | Where-Object { $_ -cmatch "^stageSeat=$seat " })
        $client = Get-StageClient $root $seat
        $info.requestedSeat = $seat
        $info.requestedName = 'Player' + [char](64 + $seat)
        $info.hero = $heroes | Where-Object { $_.seat -ceq [string]$seat -and $_.id -ceq $info.actor } | Select-Object -First 1
        $info.name = [regex]::Match($roster, "(?:^| )$($seat):(.*?):(?:up|down)(?: [1-4]:|$)").Groups[1].Value
        $info.assigned = if ($client.process -and -not $client.closing) { $client.assigned }
        $info.connection = if ($info.assigned) { $client.token }
        $info.managed = if ($client.closing -and $client.process) { 'disconnecting' }
            elseif ($client.process -and $client.assigned) { 'joined' }
            elseif ($client.process) { 'connecting' }
            elseif ($client.closing) { 'disconnected' }
            elseif ($client) { 'exited' }
            else { 'idle' }
        $info.clientReceipt = $client.last
        if ($canAct -and $summary.map -ceq 'Hub_Main' -and $info.connected -ceq 'true') {
            $info.walletResult = Get-StageWalletResult $client $summary
        }
        $info
    }
    $view = @{ id = $Id; preset = $package.preset; variant = $package.variant;
        state = $summary.state; summary = $summary; canAct = $canAct; players = @($players);
        night = Get-StageFields ($rows | Where-Object { $_ -cmatch '^night=' } | Select-Object -Last 1);
        boundary = Get-StageFields ($rows | Where-Object { $_ -cmatch '^boundary=' } | Select-Object -Last 1);
        arrival = Get-StageFields ($rows | Where-Object { $_ -cmatch '^boundaryArrivalHero ' } | Select-Object -Last 1);
        before = @{
            room = Get-StageFields ($rows | Where-Object { $_ -cmatch '^boundaryBefore=' } | Select-Object -Last 1);
            heroes = @($rows | Where-Object { $_ -cmatch '^boundaryBeforeHero ' } | ForEach-Object { Get-StageFields $_ })
        };
        queued = [IO.File]::Exists((Get-StageQueue $root)); snapshot = $snapshot;
        doors = @($rows | Where-Object { $_ -cmatch '^stageDoor=' } | ForEach-Object { Get-StageFields $_ });
        receipts = @($rows | Where-Object { $_ -cmatch '^(OK|ERR) (env|hub) ' });
        claims = @($rows | Where-Object { $_ -cmatch '^claim ' } | ForEach-Object { Get-StageFields $_ });
        quest = @($rows | Where-Object { $_ -cmatch '^quest=' } | ForEach-Object { Get-StageFields $_ });
        hub = @($rows | Where-Object { $_ -cmatch '^(hubQuest|hubQuestCredit|hubWallet|hubSpend|hubGift|gardenPlot|gardenOutcome|gardenCredit|giftFixture|hubProximity)=' } |
            ForEach-Object { Get-StageFields $_ }) }
    $prerequisites = @($rows | Where-Object { $_ -cmatch '^stagePrerequisite=' } |
        ForEach-Object { Get-StageFields $_ })
    if ($prerequisites.Count) { $view.prerequisites = $prerequisites }
    if ($package.preset -cin 'Campaign', 'EndingCredits', 'HadesSpear') {
        $startFile = Get-StageItem "$root/authority-start.txt"
        $view.authorityStart = if ($startFile) { [IO.File]::ReadAllText($startFile.FullName).Trim() }
        $view.driverOwned = [bool]$driverOwned
        $view.campaignRun = Get-CampaignResult $Store $Id
        $view.campaign = @{
            boot = Get-StageFields ($rows | Where-Object { $_ -cmatch '^campaignBoot=' } | Select-Object -Last 1)
            world = Get-StageFields ($rows | Where-Object { $_ -cmatch '^campaignWorld=' } | Select-Object -Last 1)
            offers = @($rows | Where-Object { $_ -cmatch '^campaignOffer=' } | ForEach-Object { Get-StageFields $_ })
            facts = @($rows | Where-Object { $_ -cmatch '^campaignFact=' } | ForEach-Object { Get-StageFields $_ })
            acks = @($rows | Where-Object { $_ -cmatch '^campaignAck=' } | ForEach-Object { Get-StageFields $_ })
        }
    }
    if ($package.preset -ceq 'Guardian' -or $package.variant -ceq 'Cauldron') {
        $scope = if ($package.variant -ceq 'Cauldron') { 'cauldron' } else { 'guardian' }
        $view[$scope] = @{
            world = Get-StageFields ($rows | Where-Object { $_ -clike ($scope+'World=*') } | Select-Object -Last 1)
            offers = @($rows | Where-Object { $_ -clike ($scope+'Offer=*') } | ForEach-Object { Get-StageFields $_ })
            facts = @($rows | Where-Object { $_ -clike ($scope+'Fact=*') } | ForEach-Object { Get-StageFields $_ })
            acks = @($rows | Where-Object { $_ -clike ($scope+'Ack=*') } | ForEach-Object { Get-StageFields $_ })
        }
    }
    $defeatScope = $rows | Where-Object { $_ -cmatch '^stagePlayerDefeatScope=' } | Select-Object -Last 1
    if ($defeatScope) {
        $view.playerDefeat = @{
            room = Get-StageFields $defeatScope
            receipts = @($rows | Where-Object { $_ -cmatch '^stagePlayerDefeat=' } | ForEach-Object { Get-StageFields $_ })
        }
    }
    return $view
}

function Get-StageIndex([string]$Store) {
    $ids = foreach ($folder in $Store, (Join-Path $Store '.prepare'), (Join-Path $Store '.campaign')) {
        if ((Get-StageItem $folder).PSIsContainer) {
            Get-ChildItem -LiteralPath $folder -Directory | Where-Object {
                (Test-StageId $_.Name) -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
            } | ForEach-Object Name
        }
    }
    foreach ($id in ($ids | Sort-Object -Unique)) {
        $package = Get-StagePackage (Join-Path $Store $id)
        $job = Join-Path $Store ".prepare/$id"
        $request = if ((Get-StageItem (Split-Path $job -Parent)).PSIsContainer -and (Get-StageItem $job).PSIsContainer) {
            Read-StageRecord "$job/preset.json"
        }
        if ($package) { @{ id = $id; preset = $package.preset; variant = $package.variant } }
        elseif ($request) { @{ id = $id; preset = $request.preset; variant = $request.variant } }
        elseif (Get-StageItem "$(Get-CampaignDirectory $Store $id)/owner.json") {
            @{ id = $id; preset = 'Campaign'; variant = 'none' }
        }
    }
}

function Confirm-StageListener([string]$Snapshot) {
    $authority = [regex]::Match($Snapshot, '(?m)^pid=([1-9][0-9]*) endpoint=127\.0\.0\.1:27780\r?$')
    $listeners = @(Get-NetTCPConnection -State Listen -LocalAddress 127.0.0.1 -LocalPort 27780 -ErrorAction SilentlyContinue)
    if (-not $authority.Success -or $listeners.Count -ne 1 -or
        $listeners[0].OwningProcess -ne [int]$authority.Groups[1].Value) {
        throw 'The selected package authority does not own the staged loopback listener.'
    }
}

function Start-StageClient([string]$Root, $View, [int]$Seat, [switch]$Rejoin) {
    $client = Get-StageClient $Root $Seat
    $slot = $View.players[$Seat - 1]
    if ($client.process -or $slot.connected -eq 'true') { throw "Seat $Seat already has a live connection or worker." }
    if ($slot.reserved -eq 'true' -and $slot.name -cne $slot.requestedName) { throw "Seat $Seat belongs to another player." }
    if ($Rejoin -and $slot.reserved -ne 'true') { throw "Seat $Seat has no reserved player to rejoin." }
    $player = "$Root/players/" + [char](64 + $Seat)
    foreach ($folder in "$Root/players", $player, "$player/MuGdxy-Hades2Together") {
        if (-not (Get-StageItem $folder).PSIsContainer) { throw 'The staged player package is missing.' }
    }
    $worker = Get-StageItem "$player/player.lua"
    if (-not $worker -or $worker.PSIsContainer) { throw 'The staged TCP worker is missing.' }
    $exe = (Get-Command texlua.exe -ErrorAction Stop).Source
    $folder = "$Root/managed-players"
    $null = Get-StageItem $folder
    $null = [IO.Directory]::CreateDirectory($folder)
    $token = [Guid]::NewGuid().ToString('N')
    $journal = "$folder/$token"
    [IO.File]::WriteAllText($journal, '')
    $options = @{
        WindowStyle = 'Hidden'
        PassThru = $true
        ErrorAction = 'Stop'
        RedirectStandardOutput = "$journal.out"
        RedirectStandardError = "$journal.err"
        ArgumentList = @(('"' + $worker.FullName + '"'), ('"' + $player + '/MuGdxy-Hades2Together"'), ('"' + $journal + '"'))
    }
    $process = Start-Process $exe @options
    try {
        Save-StageProcess "$folder/$Seat.json" $process $token
    } catch {
        if (-not $process.HasExited) { Add-ControlCommand 'quit' $journal }
        throw
    }
    return "connection requested seat=$Seat player=$($slot.requestedName)"
}

function Stop-StageClient($Client) {
    if (-not $Client.process -or $Client.closing) { return }
    $null = Get-StageItem $Client.journal
    Add-ControlCommand 'quit' $Client.journal
    [IO.File]::WriteAllText("$($Client.journal).closing", '')
}

function Invoke-StageLauncher([string]$Op, [string]$Root, $Package) {
    Confirm-StageAuthorityFiles $Root
    if ($Op -ceq 'start') {
        if (-not (Get-StageItem "$Root/Ship").PSIsContainer) { throw 'The package Ship directory is missing.' }
        $exe = Get-StageItem "$Root/Ship/Hades2.exe"
        if (-not $exe -or $exe.PSIsContainer) { throw 'The package authority executable is missing.' }
        # Serialize startup across packages, since all staged authorities use
        # the same loopback listener and the launcher checks for existing games.
        $lock = [Threading.Mutex]::new($false, 'Local\H2TStageAuthority-27780')
        try {
            try { $acquired = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
            if (-not $acquired) { throw 'Another stage launch is in progress.' }
            return ((& $Package.launcher start) -join [char]10)
        } finally {
            if ($acquired) { $lock.ReleaseMutex() }
            $lock.Dispose()
        }
    }
    $message = (& $Package.launcher stop) -join [char]10
    foreach ($seat in 1..4) { Stop-StageClient (Get-StageClient $Root $seat) }
    return $message
}

function Stop-CampaignPrewrite([string]$Cause, [string]$Message) {
    $failure = [InvalidOperationException]::new($Message)
    $failure.Data['H2TCampaignPrewrite'] = $Cause
    throw $failure
}

function Test-StageCampaignArguments([string[]]$Words) {
    return $Words.Count -eq 4 -and $Words[1] -cmatch '\A[A-Za-z0-9_-]{1,64}\z' -and
        (Test-StageHubNumber $Words[2] 2147483647) -and $Words[3] -cmatch '\A[A-Za-z0-9_.-]{1,64}\z'
}

function Get-StageEnvLine([string[]]$Words, $View, [string]$ExpectedGeneration, $Defeat = $null) {
    $verb = $Words[0]
    $generation = $View.summary.mapGeneration
    if ($verb -ceq 'kill-player') {
        if ($Words.Count -notin 2, 3 -or $Words[1] -cnotmatch '\A[1-4]\z') {
            throw 'Use kill-player <seat> [mapGeneration].'
        }
        if ($Words.Count -eq 3) { $ExpectedGeneration = $Words[2] }
        if ($Defeat) {
            $world = $View.campaign.world
            $owned = $View.driverOwned -and $View.preset -ceq 'Campaign' -and
                $View.snapshot -cmatch "(?m)^pid=$([regex]::Escape($Defeat.identity[0])) endpoint=127\.0\.0\.1:27780\r?$" -and
                $View.authorityStart -ceq $Defeat.identity[1] -and $View.campaign.boot.campaignBoot -ceq $Defeat.identity[2] -and
                $world.map -ceq $Defeat.room.map -and $world.night -ceq $Defeat.room.night -and
                $world.instance -ceq $Defeat.room.instance -and $world.generation -ceq $Defeat.room.generation -and
                $world.phase -ceq 'active' -and
                $View.players.Count -eq 4
            foreach ($player in $View.players) {
                if ([string]$player.requestedSeat -cnotmatch '\A[1-4]\z' -or $player.managed -cne 'joined' -or
                    $player.connection -cne $Defeat.members[[int]$player.requestedSeat - 1]) { $owned = $false }
            }
            $target = $View.players[[int]$Words[1] - 1]
            if (!$owned -or $View.playerDefeat.room.ready -cne 'true' -or
                $View.playerDefeat.room.generation -cne $ExpectedGeneration -or $generation -cne $ExpectedGeneration -or
                $target.actor -cne $Defeat.actor -or $target.connected -cne 'true' -or $target.eligible -cne 'true') {
                Stop-CampaignPrewrite 'stale-player-defeat' 'The original campaign room or living seat changed before the command was queued.'
            }
        }
        if ($View.playerDefeat.room.ready -cne 'true' -or $View.playerDefeat.room.generation -cne $generation -or
            -not (Test-StageHubNumber $generation 2147483647) -or $generation -ceq '0') {
            throw 'Wait for a ready combat room in a freshly prepared stage with player defeat enabled.'
        }
        if ($ExpectedGeneration -and $ExpectedGeneration -cne $generation) { throw 'The selected room changed. Refresh and retry.' }
        $seat = $Words[1]
        $target = $View.players[[int]$seat - 1]
        if ($target.connected -cne 'true' -or $target.eligible -cne 'true' -or
            $target.actor -cnotmatch '\A[1-9][0-9]{0,15}\z' -or [long]$target.actor -gt 9007199254740991) {
            throw 'The selected seat has no current living combat actor.'
        }
        Confirm-StageListener $View.snapshot
        $request = if ($Defeat) { $Defeat.request } else { [Guid]::NewGuid().ToString('N') }
        return "env kill-player $request $generation $seat $($target.actor)"
    }
    if ($verb -ceq 'cauldron') {
        if ($View.preset -cne 'Hub_Main' -or $View.variant -cne 'Cauldron' -or $View.cauldron.world.scoped -cne 'true' -or
            !(Test-StageCampaignArguments $Words) -or $View.cauldron.world.generation -cne $Words[2] -or $generation -cne $Words[2] -or
            @($View.cauldron.offers | Where-Object { $_.cauldronOffer -ceq $Words[3] }).Count -ne 1) {
            throw 'Use a current cauldron request, generation and offered token in the prepared Hub_Main.'
        }
        Confirm-StageListener $View.snapshot
        return "env cauldron $($Words[1]) $($Words[2]) $($Words[3])"
    }
    if ($View.variant -ceq 'Cauldron') { throw 'Use an offered cauldron action on this stage.' }
    if ($verb -ceq 'guardian') {
        if ($View.preset -cne 'Guardian' -or $View.guardian.world.scoped -cne 'true' -or
            $View.guardian.world.variant -cne $View.variant) {
            throw 'Wait for the original room and encounter of the selected Guardian stage.'
        }
        if ($Words.Count -ne 4 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_-]{1,64}\z' -or
            -not (Test-StageHubNumber $Words[2] 2147483647) -or
            $Words[3] -cnotmatch '\A[A-Za-z0-9_.-]{1,64}\z') {
            throw 'Use guardian <requestId> <mapGeneration> <offeredToken>.'
        }
        if ($View.guardian.world.generation -cne $Words[2] -or $generation -cne $Words[2] -or
            @($View.guardian.offers | Where-Object { $_.guardianOffer -ceq $Words[3] }).Count -ne 1) {
            throw 'The selected Guardian generation or offer changed. Refresh and retry.'
        }
        Confirm-StageListener $View.snapshot
        return "env guardian $($Words[1]) $($Words[2]) $($Words[3])"
    }
    if ($View.preset -ceq 'Guardian') { throw 'Use an offered Guardian action on this stage.' }
    if ($verb -ceq 'campaign') {
        if (($View.preset -cne 'Campaign' -or $View.campaign.boot.intact -cne 'true') -and
            ($View.preset -cne 'EndingCredits' -or $View.campaign.world.map -cnotin 'I_DeathAreaRestored', 'EndCredits01', 'Hub_Main') -and
            ($View.preset -cne 'HadesSpear' -or $View.campaign.world.map -cne 'I_PostBoss01')) {
            throw 'Campaign actions require the intact stock world of an isolated Campaign stage.'
        }
        if (-not (Test-StageCampaignArguments $Words)) {
            throw 'Use campaign <requestId> <mapGeneration> <offeredToken>.'
        }
        if ($View.campaign.world.generation -cne $Words[2]) {
            Stop-CampaignPrewrite 'stale-generation' 'The selected campaign room changed. Refresh the offers and generation.'
        }
        if (@($View.campaign.offers | Where-Object { $_.campaignOffer -ceq $Words[3] }).Count -ne 1) {
            Stop-CampaignPrewrite 'stale-offer' 'The selected token is no longer a unique live campaign offer. Refresh the stage.'
        }
        Confirm-StageListener $View.snapshot
        return "env campaign $($Words[1]) $($Words[2]) $($Words[3])"
    }
    if ($View.preset -cin 'Campaign', 'EndingCredits', 'HadesSpear') { throw 'Use an offered campaign action on this stage.' }
    if ($verb -cin @('handoff', 'kill-all')) {
        if ($Words.Count -gt 2) { throw "Use $verb [mapGeneration]." }
        if ($Words.Count -eq 2) { $ExpectedGeneration = $Words[1] }
        if ($View.summary.scopedEnv -cne 'true') { throw 'Prepare a fresh stage with generation-scoped environment controls.' }
        if ($generation -cnotmatch '\A[1-9][0-9]{0,9}\z' -or [long]$generation -gt 2147483647) {
            throw 'Wait for the current room generation.'
        }
        if ($ExpectedGeneration -and $generation -cne $ExpectedGeneration) { throw 'The selected room changed. Refresh and retry.' }
        if ($verb -ceq 'handoff' -and ($View.preset -cne 'RoomBoundary' -or
            $View.variant -cnotin @('HandoffBefore', 'HandoffGuestDown', 'HandoffPrimaryDown') -or
            $View.boundary.handoffReady -cne 'true')) { throw 'The selected handoff fixture has no ready stock exit.' }
        return "env $verb @$generation"
    }
    $line = switch -CaseSensitive ($verb) {
        'enemy' {
            if ($Words.Count -eq 4 -and $Words[1] -cin @('Brawler', 'Guard', 'Mage') -and
                $Words[2] -cmatch '\A[1-8]\z' -and $Words[3] -cmatch '\A[1-9][0-9]{0,6}\z' -and
                [int]$Words[3] -le 1000000) { "env enemy $($Words[1]) $($Words[2]) $($Words[3])" }
        }
        'boon' {
            if ($Words.Count -eq 3 -and $Words[1] -cmatch '\A(0|[1-9][0-9]{0,9})\z' -and
                [long]$Words[1] -le 2147483647 -and $Words[2] -cmatch '\A[A-Za-z][A-Za-z0-9_]{0,127}\z') {
                # Any stock GodLoot pool (ApolloUpgrade, PoseidonUpgrade, ...); the game checks LootData.
                "env boon $($Words[1]) $($Words[2])"
            }
        }
        'door' {
            if ($Words.Count -eq 2 -and $Words[1] -cmatch '\A[1-9][0-9]{0,9}\z' -and
                [long]$Words[1] -le 2147483647) { "env door $($Words[1])" }
        }
    }
    if (-not $line) {
        throw 'Use enemy <Brawler|Guard|Mage> <1..8> <1..1000000>, boon <0..2147483647> <GodUpgrade, e.g. ApolloUpgrade>, door <object ID> or kill-all.'
    }
    $variant = @{ enemy = 'Combat'; boon = 'BoonReady'; door = 'DoorReady' }[$verb]
    if ($View.preset -cne 'F_Combat01' -or $View.summary.map -cne 'F_Combat01' -or
        $View.variant -cne $variant -or $View.summary.combatState -cne $variant -or $View.summary.roomReady -cne 'true' -or
        $generation -cnotmatch '\A[1-9][0-9]{0,9}\z' -or [long]$generation -gt 2147483647) {
        throw "Scene setup needs a fresh $variant F_Combat01 room receipt from the selected package."
    }
    if ($ExpectedGeneration -and $generation -cne $ExpectedGeneration) { throw 'The selected room changed. Refresh and retry.' }
    if ($verb -ceq 'door' -and -not ($View.doors | Where-Object { $_.stageDoor -ceq $Words[1] -and $_.eligible -ceq 'true' })) {
        throw 'Choose an eligible door from the selected package status.'
    }
    return "$line @$generation"
}

function Invoke-StagePlayerAction([string[]]$Words, [string]$Root, $View) {
    $op = $Words[0]
    if ($op -cin @('connect', 'rejoin')) { Confirm-StageListener $View.snapshot }
    if ($op -ceq 'connect' -and $Words.Count -eq 3 -and $Words[2] -ceq 'all') {
        $started = 0
        $messages = foreach ($seat in 1..4) {
            try {
                Start-StageClient $Root $View $seat
                $started++
            } catch { "seat $($seat): $($_.Exception.Message)" }
        }
        if ($started -eq 0) { throw ($messages -join [char]10) }
        return ($messages -join [char]10)
    }
    if ($Words[2] -cnotmatch '\A[1-4]\z') { throw 'Choose a requested seat 1-4.' }
    $seat = [int]$Words[2]
    if ($op -cin @('connect', 'rejoin') -and $Words.Count -eq 3) {
        return (Start-StageClient $Root $View $seat -Rejoin:($op -ceq 'rejoin'))
    }
    $client = Get-StageClient $Root $seat
    if (-not $client.process -or $client.closing) { throw "Seat $seat has no active managed player." }
    if ($op -ceq 'disconnect' -and $Words.Count -eq 3) {
        Stop-StageClient $client
        return "disconnect requested seat=$seat"
    }
    $slot = $View.players[$seat - 1]
    if ($client.assigned -cne [string]$seat -or $slot.connected -cne 'true' -or $slot.name -cne $slot.requestedName) {
        throw "The real connection has not been confirmed at seat $seat."
    }
    $line = $null
    if ($op -ceq 'input' -and $Words.Count -ge 5) {
        $actions = if ($Words.Count -gt 5) { $Words[5..($Words.Count - 1)] }
        if ($Words[3] -notmatch '\s' -and $Words[4] -notmatch '\s' -and (Test-InputAxis $Words[3]) -and
            (Test-InputAxis $Words[4]) -and @($actions | Where-Object { $_ -cnotin $stageActions }).Count -eq 0) {
            $line = ("input $($Words[3]) $($Words[4]) " + ($actions -join ' ')).TrimEnd()
        }
    }
    if ($op -ceq 'claim' -and $Words.Count -eq 5 -and (Get-BoonCommand "$seat" $Words[3] $Words[4])) {
        $line = "boon $($Words[3]) $($Words[4])"
    }
    if ($op -ceq 'hub-player' -and $Words.Count -eq 4) {
        if ($client.token -cne $slot.connection) { throw 'The selected player connection changed. Refresh and retry.' }
        $line = $Words[3]
    }
    if (-not $line) { throw 'Invalid stage operation or arguments.' }
    $null = Get-StageItem $client.journal
    Add-ControlCommand $line $client.journal
    return "queued for TCP seat $($seat): $line"
}

function Test-StageHubNumber([string]$Value, [long]$Max = 9007199254740991) {
    return $Value -cmatch '\A[1-9][0-9]{0,15}\z' -and [long]$Value -le $Max
}

function Get-StageQuestView($View, [string]$QuestName) {
    if ($QuestName -cnotmatch '\A[A-Za-z0-9_]{1,128}\z') { throw 'Use an exact retail quest name.' }
    $quest = $View.hub | Where-Object { $_.hubQuest -ceq $QuestName }
    if (-not $quest) { throw 'Choose an exact quest from the fresh Crossroads catalog in stage status.' }
    $wallets = @($View.hub | Where-Object { $_.hubWallet -and $_.resource -ceq $quest.resource })
    $credits = @($View.hub | Where-Object { $_.hubQuestCredit -ceq $QuestName })
    $fixture = $View.quest | Where-Object { $_.quest -ceq $QuestName }
    $result = @{ id = $View.id; quest = $quest; wallets = $wallets; credits = $credits }
    if ($fixture) { $result.fixture = $fixture }
    return $result
}

function Invoke-StageHubAction([string[]]$Words, [string]$Root, $View, [string]$ExpectedGeneration,
    [string]$ExpectedScope, [string]$ExpectedConnection) {
    $group, $verb = $Words[0], $Words[2]
    $generation = $View.summary.mapGeneration
    if ($View.summary.map -cne 'Hub_Main' -or $View.summary.roomReady -cne 'true' -or
        -not (Test-StageHubNumber $generation 2147483647)) {
        throw 'Hub actions require a fresh native Crossroads receipt from the selected package.'
    }
    if ($ExpectedGeneration -and $generation -cne $ExpectedGeneration) { throw 'The selected room changed. Refresh and retry.' }
    if (-not ($View.hub | Where-Object { $_.hubGift -ceq 'gift:dora-first' })) {
        throw 'The selected package has no Crossroads reward receipt. Prepare a fresh package for these controls.'
    }
    $seat = $Words[3]
    $target = $Words[4]
    if ($ExpectedConnection -and ($seat -cnotmatch '\A[1-4]\z' -or
        $View.players[[int]$seat - 1].connection -cne $ExpectedConnection)) {
        throw 'The selected player connection changed. Refresh and retry.'
    }
    if ($group -ceq 'wallet') {
        if ($target -cne 'gift:dora-first' -or $verb -cnotin @('quote', 'spend') -or
            ($verb -ceq 'quote' -and $Words.Count -ne 5) -or
            ($verb -ceq 'spend' -and ($Words.Count -ne 6 -or -not (Test-StageHubNumber $Words[5])))) {
            throw 'Use wallet <id> quote <seat> gift:dora-first or wallet <id> spend <seat> gift:dora-first <quoteId>.'
        }
        $quote = if ($verb -ceq 'spend') { " $($Words[5])" } else { '' }
        return (Invoke-StagePlayerAction @('hub-player', $Words[1], $seat, "wallet $verb $target$quote @$generation") $Root $View)
    }
    if ($group -ceq 'quest' -and $verb -ceq 'claim' -and $Words.Count -eq 5) {
        $null = Get-StageQuestView $View $target
        $instance = $View.summary.instance
        if (-not (Test-StageHubNumber $instance) -or ($ExpectedScope -and $instance -cne $ExpectedScope)) {
            throw 'The selected Crossroads instance changed. Refresh and retry.'
        }
        return (Invoke-StagePlayerAction @('hub-player', $Words[1], $seat, "quest claim $target @$instance") $Root $View)
    }
    $target = $Words[3]
    if ($group -ceq 'quest' -and $verb -ceq 'cash-out' -and $Words.Count -eq 4 -and
        $View.preset -cin @('QuestUnlockMoros', 'Hub_Main')) {
        $null = Get-StageQuestView $View $target
        $line = "hub quest cash-out $target @$generation"
    } elseif ($group -ceq 'garden' -and $verb -cin @('plant', 'harvest') -and $Words.Count -eq 4 -and
        (Test-StageHubNumber $target 2147483647) -and $View.preset -ceq 'MysteryGarden') {
        $plot = $View.hub | Where-Object { $_.gardenPlot -ceq $target }
        if (-not $plot) { throw 'Choose a plot from the current native garden receipt.' }
        $serial = if ($plot.serial) { $plot.serial } else { '0' }
        if ($ExpectedScope -and $serial -cne $ExpectedScope) { throw 'The selected planting changed. Refresh and retry.' }
        $line = "hub garden $verb $target @$generation #$serial"
    } else {
        throw 'Use quest <id> cash-out <quest>, quest <id> claim <seat> <quest> or garden <id> plant|harvest <plot>.'
    }
    Add-ControlCommand $line (Get-StageQueue $Root)
    return "queued $line"
}

function Invoke-StageAction([string[]]$Words, [string]$ExpectedGeneration, [string]$ExpectedScope, [string]$ExpectedConnection,
    [string[]]$Prerequisite) {
    $op = $Words[0]
    if ($op -ceq 'list' -and $Words.Count -eq 1) { return @{ stages = @(Get-StageIndex (Get-StageStore)) } }
    $id = $Words[1]
    if (-not (Test-StageId $id)) { throw 'Use a stage ID with 1-48 lowercase letters, digits, hyphens or underscores.' }
    $store = Get-StageStore
    $root = Join-Path $store $id
    if ($op -ceq 'status' -and $Words.Count -eq 2) { return (Get-StageView $store $id) }
    if ($op -ceq 'quest' -and $Words.Count -eq 4 -and $Words[2] -ceq 'status') {
        return (Get-StageQuestView (Get-StageView $store $id) $Words[3])
    }
    if (Get-ReadOnlyMode (Get-ControlStatus)) { throw 'The current observer or play client is read-only.' }
    $digest = [Security.Cryptography.SHA256]::Create()
    try { $key = [BitConverter]::ToString($digest.ComputeHash([Text.Encoding]::UTF8.GetBytes($root.ToUpperInvariant()))) }
    finally { $digest.Dispose() }
    $lock = [Threading.Mutex]::new($false, "Local\H2TStage-$key")
    try {
        try { $acquired = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
        if (-not $acquired) { throw 'Another operation is running for this stage. Retry after it returns.' }
        $owner = Read-StageRecord "$(Get-CampaignDirectory $store $id)/owner.json"
        if ($owner -and $op -cne 'stop' -and $owner.runId -cne $env:H2T_CAMPAIGN_DRIVER) {
            throw 'This stage belongs to an automated campaign. Use campaign run to resume it, or prepare a separate Campaign stage for manual actions.'
        }
        if ($op -ceq 'prepare') {
            $preset = $Words[2]
            if ($Words.Count -notin 3, 4 -or $preset -cnotin $stagePresets.Keys) {
                throw 'Use prepare <id> <Hub_Main|QuestUnlockMoros|F_Combat01|DoraGift|MysteryGarden|RoomBoundary|NightBoundary|Campaign|Guardian|EndingCredits|HadesSpear> [variant].'
            }
            $variant = if ($Words.Count -eq 4) { $Words[3] } else { $stagePresets[$preset][0] }
            if ($variant -cnotin $stagePresets[$preset]) { throw 'Invalid variant for this stage preset.' }
            $null = Get-StageStore -Create
            return (Start-StagePreparation $store $root $preset $variant $Prerequisite)
        }
        if ($op -cin @('start', 'stop') -and $Words.Count -eq 2) {
            $package = Get-StagePackage $root
            if (-not $package) { throw 'Wait until the selected package is prepared.' }
            return @{ message = (Invoke-StageLauncher $op $root $package) }
        }
        $view = Get-StageView $store $id
        $managedDefeat = $owner -and $op -ceq 'env' -and $Words[2] -ceq 'kill-player'
        $managedCampaign = $owner -and $view.driverOwned -and $view.preset -ceq 'Campaign' -and
            $op -ceq 'env' -and $Words[2] -ceq 'campaign'
        $stalePolling = 'The selected package has no fresh polling-authority receipt.'
        if (!$view.canAct -and !$managedDefeat -and !$managedCampaign) { throw $stalePolling }
        if ($op -cin @('quest', 'garden', 'wallet')) {
            return @{ message = (Invoke-StageHubAction $Words $root $view $ExpectedGeneration $ExpectedScope $ExpectedConnection) }
        }
        if ($op -cnotin @('connect', 'disconnect', 'rejoin', 'input', 'claim', 'env')) {
            throw 'Invalid stage operation.'
        }
        if ($op -ceq 'env' -and $Words.Count -ge 3) {
            try {
                if ($managedDefeat) {
                    $defeat = Read-StageRecord "$(Get-CampaignDirectory $store $id)/player-defeat.json"
                    if ($Words.Count -ne 4 -or $Words[3] -cnotmatch '\A[0-9a-f]{32}\z' -or
                        $defeat.request -cne $Words[3] -or $defeat.runId -cne $owner.runId -or
                        $defeat.state -cne 'submitting' -or $defeat.seat -cnotmatch '\A[1-4]\z') {
                        throw 'Use campaign kill-player to request a managed player defeat.'
                    }
                    if (!$view.canAct) {
                        Stop-CampaignPrewrite 'stale-player-defeat' 'The original combat scope lost its fresh authority receipt.'
                    }
                    $line = Get-StageEnvLine @('kill-player', $defeat.seat, $defeat.room.generation) $view $ExpectedGeneration $defeat
                } elseif (!$view.canAct) {
                    if (!(Test-StageCampaignArguments $Words[2..($Words.Count - 1)])) { throw $stalePolling }
                    Stop-CampaignPrewrite 'stale-polling-authority' $stalePolling
                } else {
                    $line = Get-StageEnvLine $Words[2..($Words.Count - 1)] $view $ExpectedGeneration
                }
            } catch {
                $cause = $_.Exception.Data['H2TCampaignPrewrite']
                if ($managedDefeat -and $cause -ceq 'stale-player-defeat') {
                    return @{ outcome = 'not-enqueued'; origin = 'stage-env-validation'; cause = $cause; request = $Words[3] }
                }
                if ($managedCampaign -and $cause -cin @('stale-generation', 'stale-offer', 'stale-polling-authority')) {
                    return @{ outcome = 'not-enqueued'; origin = 'stage-env-validation'; cause = $cause; id = $id
                        request = $Words[3]; generation = $Words[4]; token = $Words[5]; message = $_.Exception.Message }
                }
                throw
            }
            Add-ControlCommand $line (Get-StageQueue $root)
            return @{ message = "queued $line" }
        }
        return @{ message = (Invoke-StagePlayerAction $Words $root $view) }
    } finally {
        if ($acquired) { $lock.ReleaseMutex() }
        $lock.Dispose()
    }
}

function Get-StageWebWords($Query) {
    $op = [string]$Query.op
    $id = [string]$Query.id
    $keys = switch -CaseSensitive ($op) {
        'prepare' { 'preset'; 'variant' }
        'start' { }
        'stop' { }
        'connect' { 'seat' }
        'disconnect' { 'seat' }
        'rejoin' { 'seat' }
        'input' { 'seat'; 'x'; 'y'; 'actions' }
        'claim' { 'seat'; 'opportunity'; 'option' }
        'enemy' { 'type'; 'count'; 'hp'; 'generation' }
        'boon' { 'seed'; 'pool'; 'generation' }
        'door' { 'door'; 'generation' }
        'kill-all' { 'generation' }
        'handoff' { 'generation' }
        'campaign' { 'request'; 'generation'; 'token' }
        'guardian' { 'request'; 'generation'; 'token' }
        'cauldron' { 'request'; 'generation'; 'token' }
        'quest-cash-out' { 'quest'; 'generation' }
        'quest-claim' { 'seat'; 'quest'; 'generation'; 'scope'; 'connection' }
        'garden-plant' { 'plot'; 'generation'; 'scope' }
        'garden-harvest' { 'plot'; 'generation'; 'scope' }
        'wallet-quote' { 'seat'; 'action'; 'generation'; 'connection' }
        'wallet-spend' { 'seat'; 'action'; 'quote'; 'generation'; 'connection' }
        default { throw 'Unknown stage operation.' }
    }
    $keys = @($keys | Where-Object { $_ })
    if ($Query.Count -ne 2 + $keys.Count -or -not $Query.ContainsKey('id')) {
        throw 'Unexpected stage arguments.'
    }
    $values = foreach ($parameter in $keys) {
        if (-not $Query.ContainsKey($parameter) -or $Query[$parameter] -match '[\x00-\x1f\x7f]') {
            throw 'Invalid stage arguments.'
        }
        if ($parameter -ceq 'generation') {
            if ($Query[$parameter] -cnotmatch '\A[1-9][0-9]{0,9}\z' -or [long]$Query[$parameter] -gt 2147483647) {
                throw 'Refresh the selected room status.'
            }
            if ($op -cin @('campaign', 'guardian', 'cauldron')) { $Query[$parameter] }
        } elseif ($parameter -ceq 'scope') {
            if ($Query[$parameter] -cne '0' -and -not (Test-StageHubNumber $Query[$parameter])) {
                throw 'Refresh the selected Crossroads receipt.'
            }
        } elseif ($parameter -ceq 'connection') {
            if ($Query[$parameter] -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Refresh the selected player connection.' }
        } elseif ($parameter -ceq 'actions') {
            $Query[$parameter].Split(' ', [StringSplitOptions]::RemoveEmptyEntries)
        } else {
            $Query[$parameter]
        }
    }
    if ($op -cin @('enemy', 'boon', 'door', 'kill-all', 'handoff', 'campaign', 'guardian', 'cauldron')) { return @('env', $id, $op) + @($values) }
    if ($op -cmatch '^(quest|garden|wallet)-(.+)$') { return @($Matches[1], $id, $Matches[2]) + @($values) }
    return @($op, $id) + @($values)
}

function Send-StageResponse($Context, [string]$Address) {
    $request = $Context.Request
    $method = if ($request.Url.AbsolutePath -ceq '/api/stage/action') { 'POST' } else { 'GET' }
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
        if ($null -eq $query -or $request.HasEntityBody) { throw 'Invalid stage arguments.' }
        $readOnly = [bool](Get-ReadOnlyMode (Get-ControlStatus))
        if ($method -ceq 'POST') {
            if ($readOnly) {
                Write-Response $Context 409 'text/plain' 'ERR observer or play client is read-only'
                return
            }
            if ($query.op -ceq 'campaign-run' -and $query.Count -eq 4 -and
                $query.ContainsKey('id') -and $query.ContainsKey('target') -and $query.ContainsKey('rooms')) {
                $result = Start-CampaignWebRun $query.id $query.target $query.rooms
            } else {
                $result = Invoke-StageAction @(Get-StageWebWords $query) $query.generation $query.scope $query.connection
            }
        } elseif ($query.Count -eq 0) {
            $result = Invoke-StageAction @('list')
        } elseif ($query.Count -eq 1 -and $query.ContainsKey('id')) {
            $result = Invoke-StageAction @('status', $query.id)
        } else {
            throw 'Expected a single stage ID.'
        }
        $result.readOnly = $readOnly
        Write-Response $Context 200 'application/json' ($result | ConvertTo-Json -Depth 8 -Compress)
    } catch {
        Write-Response $Context 400 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
    }
}
