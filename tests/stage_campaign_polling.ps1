param([Parameter(Mandatory)][string]$Scratch)

$ErrorActionPreference = 'Stop'
$entry = Join-Path $PSScriptRoot '../tools/h2t.ps1'
$root = Join-Path $Scratch ('stage-polling-' + [Guid]::NewGuid().ToString('N'))
$store = Join-Path $root 'stages'
$id = 'polling-proof'
$package = Join-Path $store $id
$preparation = Join-Path $store ".prepare/$id"
$campaign = Join-Path $store ".campaign/$id"
$previousProfile = $env:USERPROFILE
$previousStore = $env:H2T_STAGE_ROOT
$previousDriver = $env:H2T_CAMPAIGN_DRIVER
$driver = 'ff5b2ea554494c11b6ff6daddc6dc88f'
$request = 'r40157a2f38414b05a94a81f5df2100b1'
$token = 'c7278'
$generation = '206'
$command = @('stage', 'env', $id, 'campaign', $request, $generation, $token)
$staleMessage = 'The selected package has no fresh polling-authority receipt.'

function Invoke-TestCli([string[]]$Words) {
    # Preserve the same nested invocation and error stream as stage-worker.ps1.
    $ErrorActionPreference = 'Continue'
    $output = @(& $entry -Command $Words 2>&1)
    $code = $LASTEXITCODE
    return @{ code = $code; output = ($output -join [Environment]::NewLine) }
}

function Assert-Failure([string[]]$Words, [string]$Message) {
    $reply = Invoke-TestCli $Words
    if ($reply.code -ne 2 -or !$reply.output.Contains($Message) -or $reply.output.Contains('"not-enqueued"')) {
        throw "Expected unstructured refusal '$Message', got $($reply.code): $($reply.output)"
    }
}

try {
    $env:USERPROFILE = Join-Path $root 'local-profile'
    $env:H2T_STAGE_ROOT = $store
    $env:H2T_CAMPAIGN_DRIVER = $driver
    foreach ($folder in "$package/profile/Hades2Together", $preparation, $campaign) {
        $null = [IO.Directory]::CreateDirectory($folder)
    }
    [IO.File]::WriteAllText("$package/stage-name.txt", 'Campaign')
    [IO.File]::WriteAllText("$package/moros-state.txt", 'none')
    [IO.File]::WriteAllText("$package/combat-state.txt", 'none')
    Copy-Item -LiteralPath "$PSScriptRoot/../tools/stages/stage.ps1" -Destination $package
    [IO.File]::WriteAllText("$campaign/owner.json", (@{ runId = $driver } | ConvertTo-Json -Compress))
    $ownedPreparation = @{ preset = 'Campaign'; variant = 'none'; campaignOwner = $driver } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText("$preparation/preset.json", $ownedPreparation)

    # A prepared package has its campaign binding even when the launcher cannot
    # supply a polling receipt or an intact-boot row.
    $status = (Invoke-TestCli @('stage', 'status', $id)).output | ConvertFrom-Json
    if ($status.canAct -ne $false -or $status.driverOwned -ne $true -or $status.state -cne 'staged') {
        throw 'The test requires canAct=false and driverOwned=true.'
    }
    $queue = "$package/profile/Hades2Together/commands.txt"
    $reply = Invoke-TestCli $command
    if ($reply.code -ne 0) { throw "Expected typed prequeue refusal, got $($reply.code): $($reply.output)" }
    $denial = $reply.output | ConvertFrom-Json
    if ($denial.outcome -cne 'not-enqueued' -or $denial.origin -cne 'stage-env-validation' -or
        $denial.cause -cne 'stale-polling-authority' -or $denial.id -cne $id -or
        $denial.request -cne $request -or $denial.generation -cne $generation -or
        $denial.token -cne $token -or $denial.message -cne $staleMessage -or [IO.File]::Exists($queue)) {
        throw "Unexpected reply or queue creation: $($reply.output)"
    }

    [IO.File]::WriteAllText($queue, "existing-line" + [char]10)
    $hash = (Get-FileHash -LiteralPath $queue).Hash
    $timestamp = [IO.File]::GetLastWriteTimeUtc($queue)
    $denial = (Invoke-TestCli $command).output | ConvertFrom-Json
    if ($denial.cause -cne 'stale-polling-authority') { throw 'Existing queue changed the refusal.' }
    Assert-Failure @('stage', 'env', $id, 'campaign', $request, '0', $token) $staleMessage
    Assert-Failure @('stage', 'env', $id, 'campaign', $request, $generation, 'bad/token') $staleMessage
    Assert-Failure @('stage', 'env', $id, 'campaign', $request, $generation) $staleMessage
    Assert-Failure @('stage', 'env', $id, 'kill-all', $generation) $staleMessage

    $env:H2T_CAMPAIGN_DRIVER = '11111111111111111111111111111111'
    Assert-Failure $command 'This stage belongs to an automated campaign.'
    $env:H2T_CAMPAIGN_DRIVER = $driver
    [IO.File]::WriteAllText("$preparation/preset.json", '{"preset":"Campaign","variant":"none"}')
    $unowned = (Invoke-TestCli @('stage', 'status', $id)).output | ConvertFrom-Json
    if ($unowned.driverOwned -ne $false -or $unowned.canAct -ne $false) { throw 'The manual view still attests ownership.' }
    Assert-Failure $command $staleMessage
    [IO.File]::WriteAllText("$preparation/preset.json", $ownedPreparation)
    [IO.File]::Delete("$campaign/owner.json")
    Assert-Failure $command $staleMessage

    if ((Get-FileHash -LiteralPath $queue).Hash -cne $hash -or [IO.File]::GetLastWriteTimeUtc($queue) -ne $timestamp) {
        throw 'The existing queue was changed by a refusal.'
    }
    if ([IO.File]::Exists("$env:USERPROFILE/Hades2Together/commands.txt")) {
        throw 'A refusal wrote to the default control queue.'
    }
    Write-Output 'Owned polling refusal preserved request scope and made zero queue writes; invalid and manual calls remained errors.'
} finally {
    $env:USERPROFILE = $previousProfile
    $env:H2T_STAGE_ROOT = $previousStore
    $env:H2T_CAMPAIGN_DRIVER = $previousDriver
}
