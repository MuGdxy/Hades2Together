# Test-only live verification of nativeinput:
#   1. Loader SHGetKnownFolderPath(FOLDERID_SavedGames) redirect on server, guest1, guest2
#      (active=true, hooked=true, hits>=1, isolated <instance>\SavedGames) + prepare.ps1 smoke check.
#   2. Full combat button sampling on Seat 1 and Seat 2: Rush (real dash displacement),
#      Attack1 (WeaponCast), Attack2 (primary), Attack3 (special), Shout (WeaponSpellLaser via
#      retail SpellLaserTrait + ManaDelta charge), and 0.01 s short taps (unsupported=none,
#      padUnsupported=none).
#   3. Arbitrary guest primary weapons on Seat 2 (D058-4): switch Seat 2 from WeaponStaffSwing
#      to WeaponDagger and WeaponAxe via `trio weapon 2 <Weapon>`, verify per-seat
#      MapState.EquippedWeapons isolation, ownConfig convergence, and real weapon/special fires.
#   4. D088 closure + new-run PrimaryWeaponName persistence: `trio leave 2` -> `trio net 2 rejoin`
#      -> `trio reset new F_Combat01` -> Seat 2's fresh hero spawns holding WeaponAxe without
#      re-running `trio weapon 2`.
#   5. Whole run recorded via OBS (`trio record start/stop`) and real Saved Games verified unchanged.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Out,
    [string]$Map = 'F_Combat01',
    [string]$Label = 'nativeinput'
)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$h2t = "$Repo\tools\h2t.ps1"
$isolation = (Resolve-Path "$Repo\tools\trace\isolation.py").Path
$ExpectedLoaderHash = 'F8290228E5EB8E8A19DECEC1BD2C5524F17FD55C85C6BBA8D418E4A1365AAE53'
$SetupDir = 'C:\Users\81946\Hades2Together\setup'
$CompanionDll = "$SetupDir\d3d12-$ExpectedLoaderHash.dll"
$SetupExe = "$SetupDir\Hades2Together-Setup.exe"

$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$package = "$store\package"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.jsonl"
$script:LastText = $null

function Step([string]$Name, [string[]]$Arguments) {
    $began = [DateTime]::UtcNow
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $row = [ordered]@{ step = $Name; args = ($Arguments -join ' '); code = $code; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; at = $began.ToString('o') }
    [IO.File]::AppendAllText($log, (($row | ConvertTo-Json -Compress) + "`n"))
    [IO.File]::WriteAllText("$Out\$Name.json", $text)
    $script:LastText = $text
    Write-Output ("{0,-28} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
    return $text
}

function Json {
    $text = $script:LastText
    $idx = $text.IndexOf('{')
    if ($idx -lt 0) { return $null }
    return $text.Substring($idx) | ConvertFrom-Json
}

$checks = [System.Collections.Generic.List[object]]::new()
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    $checks.Add([ordered]@{ check = $Name; ok = $Ok; detail = $Detail })
    Write-Output ("CHECK {0,-52} {1} {2}" -f $Name, $(if ($Ok) { 'ok' } else { 'FAIL' }), $Detail)
}

function Read-Shared([string]$Path) {
    for ($i = 0; $i -lt 30; $i++) {
        try {
            if (!(Test-Path -LiteralPath $Path)) { return '' }
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            try { $content = (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
            $complete = if ($Path.EndsWith('view-status.txt', [StringComparison]::OrdinalIgnoreCase)) {
                $content -cmatch '(?m)^viewStatus=complete\b'
            } elseif ($Path.EndsWith('status.txt', [StringComparison]::OrdinalIgnoreCase)) {
                $content -cmatch '(?m)^OK role=' -and $content -cmatch '(?m)^inputEdges '
            } else {
                $content.Length -gt 0
            }
            if ($complete -or $i -eq 29) { return $content }
            Start-Sleep -Milliseconds 30
        } catch [IO.IOException] { Start-Sleep -Milliseconds 25 }
    }
    throw "cannot read $Path"
}

function Read-Lines([string]$Path, [string[]]$Keys) {
    $out = [ordered]@{}
    $text = Read-Shared $Path
    foreach ($line in ($text -split "\r?\n")) {
        foreach ($key in $Keys) {
            if ($line.StartsWith("$key ")) {
                $fields = [ordered]@{}
                foreach ($m in [regex]::Matches($line, '(\w+)=(\S*)')) { $fields[$m.Groups[1].Value] = $m.Groups[2].Value }
                $id = if ($fields.Contains('seat')) { "$key$($fields.seat)" } else { $key }
                $out[$id] = $fields
            }
        }
    }
    return $out
}

function Snapshot([string]$Name) {
    $ErrorActionPreference = 'Continue'
    $text = (& python -I $isolation snapshot "$Out\saved-$Name.json" $Name 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($code -ne 0) { throw "snapshot $Name failed: $text" }
    return "$Out\saved-$Name.json"
}

function CompareSaved([string]$A, [string]$B, [string]$Name) {
    $ErrorActionPreference = 'Continue'
    $text = (& python -I $isolation compare $A $B 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $ErrorActionPreference = 'Stop'
    [IO.File]::WriteAllText("$Out\compare-$Name.json", $text)
    return ($text | ConvertFrom-Json).roots.savedGames
}

function Parse-Pos([string]$Coord) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    if (!$Coord -or $Coord -ceq 'none') { return $null }
    $parts = $Coord -split ','
    if ($parts.Count -ne 2) { return $null }
    return @([double]::Parse($parts[0], $inv), [double]::Parse($parts[1], $inv))
}

function Remove-PreparedPackage([string]$PkgDir) {
    if (!(Test-Path -LiteralPath $PkgDir)) { return }
    # Safely delete directory junctions inside Content before removing the folder!
    foreach ($inst in 'server', 'guest1', 'guest2') {
        $contentDir = Join-Path $PkgDir "$inst\Content"
        if (Test-Path -LiteralPath $contentDir) {
            foreach ($item in Get-ChildItem -LiteralPath $contentDir -Force) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    [IO.Directory]::Delete($item.FullName)
                }
            }
        }
    }
    Remove-Item -LiteralPath $PkgDir -Recurse -Force
}

$results = [ordered]@{}
function Capture-Readback([string]$Phase, [int]$Seat) {
    $guest = Read-Lines "$package\guest$Seat\profile\Hades2Together\view-status.txt" @('ownSeat', 'ownActions', 'ownConfig', 'ownInput', 'savedGamesRedirect')
    $server = Read-Lines "$package\server\profile\Hades2Together\status.txt" @('inputEdges', 'savedGamesRedirect')
    $row = [ordered]@{
        seat = $Seat
        authorityPos = $guest.ownSeat.authority
        localPos = $guest.ownSeat.local
        errP95 = $guest.ownSeat.errP95
        localFires = $guest.ownActions.local
        authorityFires = $guest.ownActions.authority
        actionPresence = $guest.ownActions.presence
        padTaps = $guest.ownActions.padTaps
        padExpanded = $guest.ownActions.padExpanded
        padUnsupported = $guest.ownActions.padUnsupported
        configMatch = $guest.ownConfig.match
        weapon = $guest.ownConfig.weapon
        localWeapon = $guest.ownConfig.localWeapon
        inputEdges = $server["inputEdges$Seat"]
    }
    $results[$Phase] = $row
    [IO.File]::WriteAllText("$Out\readback-$Phase.json", ($row | ConvertTo-Json -Depth 4))
    Write-Output ("  READBACK {0}: seat={1} pos={2} weapon={3}/{4}({5}) localFires={6} authFires={7} unsupported={8}/{9}" -f
        $Phase, $Seat, $row.authorityPos, $row.weapon, $row.localWeapon, $row.configMatch,
        $row.localFires, $row.authorityFires, $row.inputEdges.unsupported, $row.padUnsupported)
    return $row
}

$savedPre = Snapshot 'pre'

# 0. Smoke-check tools/dual/prepare.ps1 with pinned LoaderHash & SavedGames directory creation.
$prepDir = Join-Path $Out 'prepare-smoke'
Remove-PreparedPackage $prepDir
try {
    $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$Repo\tools\dual\prepare.ps1" -Out $prepDir -SetupExe $SetupExe -PlayerPort 27890
    $prepInfo = [IO.File]::ReadAllText("$prepDir\trio.json") | ConvertFrom-Json
    $prepHashOk = ($prepInfo.LoaderSha256 -ceq $ExpectedLoaderHash)
    $prepSavedOk = (Test-Path -LiteralPath "$prepDir\server\SavedGames\Hades II") -and (Test-Path -LiteralPath "$prepDir\guest1\SavedGames\Hades II") -and (Test-Path -LiteralPath "$prepDir\guest2\SavedGames\Hades II")
    $dllHash = (Get-FileHash -LiteralPath "$prepDir\server\Ship\d3d12.dll" -Algorithm SHA256).Hash.ToUpperInvariant()
    Check 'prepare.ps1 pins new LoaderHash and creates SavedGames' ($prepHashOk -and $prepSavedOk -and $dllHash -ceq $ExpectedLoaderHash) "LoaderSha256=$($prepInfo.LoaderSha256) dll=$dllHash savedGames=$prepSavedOk"
} finally {
    Remove-PreparedPackage $prepDir
}

# 1. Ensure the leased trio set runs our rebuilt d3d12.dll with H2T_SAVED_GAMES_DIR active.
$needUpgrade = $false
foreach ($inst in 'server', 'guest1', 'guest2') {
    $dllPath = "$package\$inst\Ship\d3d12.dll"
    if (!(Test-Path -LiteralPath $dllPath) -or (Get-FileHash -LiteralPath $dllPath -Algorithm SHA256).Hash.ToUpperInvariant() -cne $ExpectedLoaderHash) {
        $needUpgrade = $true
    }
}
if (!$needUpgrade) {
    $null = Step 'shots-probe' @('shots')
    $shotsProbe = Json
    foreach ($inst in 'server', 'guest1', 'guest2') {
        $redir = $shotsProbe.$inst.savedGamesRedirect
        if (!$redir -or $redir.active -cne 'true' -or [int]$redir.hits -lt 1) { $needUpgrade = $true }
    }
}
if ($needUpgrade) {
    $null = Step 'loader-stop' @('stop')
    foreach ($inst in 'server', 'guest1', 'guest2') {
        Remove-Item -LiteralPath "$package\$inst\SavedGames" -Recurse -Force -ErrorAction SilentlyContinue
        Copy-Item -LiteralPath $CompanionDll -Destination "$package\$inst\Ship\d3d12.dll" -Force
        $copiedHash = (Get-FileHash -LiteralPath "$package\$inst\Ship\d3d12.dll" -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($copiedHash -cne $ExpectedLoaderHash) { throw "Copied d3d12.dll hash mismatch on $inst`: $copiedHash" }
    }
    $trioJsonPath = "$package\trio.json"
    $trioObj = [IO.File]::ReadAllText($trioJsonPath) | ConvertFrom-Json
    $trioObj.LoaderSha256 = $ExpectedLoaderHash
    $utf8NoBom = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($trioJsonPath, ($trioObj | ConvertTo-Json), $utf8NoBom)
    $null = Step 'loader-start' @('start')
    $null = Step 'loader-reload' @('reload')
    $null = Step 'loader-reset' @('reset', 'safe')
}

$recording = $false
try {
    $null = Step 'status-before' @('status')
    $null = Step 'shots-pre' @('shots')
    $shots = Json
    foreach ($inst in 'server', 'guest1', 'guest2') {
        $row = $shots.$inst
        $redir = $row.savedGamesRedirect
        $hits = if ($redir -and $redir.hits) { [int]$redir.hits } else { 0 }
        $expectedSuffix = "\$inst\SavedGames"
        $pathOk = $redir -and "$($redir.path)".EndsWith($expectedSuffix, [StringComparison]::OrdinalIgnoreCase)
        Check "savedGamesRedirect active on $inst" ($redir -and $redir.active -ceq 'true' -and $redir.hooked -ceq 'true' -and $hits -ge 1 -and $pathOk) "active=$($redir.active) hooked=$($redir.hooked) hits=$hits passthrough=$($redir.passthrough) path=$($redir.path)"
    }

    # Start OBS video recording for the entire gameplay sequence.
    $null = Step 'record-start' @('record', 'start', $Label)
    $recording = $true
    $recStart = Json
    $videoPath = if ($recStart -and $recStart.output) { $recStart.output } else { $null }
    $results['videoPath'] = $videoPath

    # Enter combat room with 1 live enemy kept so real attacks, casts, specials, and Lunar Ray hit a target.
    $null = Step 'enter-combat' @('enter', $Map)
    $null = Step 'barrier-1' @('wait', 'barrier=running', '--timeout', '30')
    $null = Step 'god-1' @('god', 'all', 'lock')
    $null = Step 'keep-one' @('env', 'keep-one')
    $null = Step 'isolation-before' @('isolation')
    $null = Step 'config-init-1' @('wait', 'config', '1', 'WeaponStaffSwing', '--timeout', '20')
    $null = Step 'config-init-2' @('wait', 'config', '2', 'WeaponStaffSwing', '--timeout', '20')

    # Grant Selene's Lunar Ray (SpellLaserTrait) to both seats and charge SpellCharge via retail ManaDelta!
    $null = Step 'spell-seat1' @('trait', '1', 'add', 'SpellLaserTrait')
    $null = Step 'spell-seat2' @('trait', '2', 'add', 'SpellLaserTrait')
    $null = Step 'mana-spend-a' @('mana', '1', '-50', '2', '-50')
    $null = Step 'mana-refill-a' @('mana', '1', '50', '2', '50')
    $null = Step 'mana-spend-b' @('mana', '1', '-50', '2', '-50')
    $null = Step 'mana-refill-b' @('mana', '1', '50', '2', '50')

    # Phase A1: Stationary Rush dash displacement check on Seat 1 and Seat 2.
    foreach ($seat in 1, 2) {
        $null = Step "rush-idle-pre-$seat" @('wait', 'idle', "$seat", '--timeout', '20')
        $preRb = Capture-Readback "rush-pre-seat$seat" $seat
        $p0 = Parse-Pos $preRb.authorityPos
        $null = Step "rush-input-$seat" @('input', "$seat", 'script', '1,0,Rush,0.25', '0,0,0,0.4')
        $null = Step "rush-idle-post-$seat" @('wait', 'idle', "$seat", '--timeout', '25')
        $postRb = Capture-Readback "rush-post-seat$seat" $seat
        $p1 = Parse-Pos $postRb.authorityPos
        $dist = if ($p0 -and $p1) { [Math]::Round([Math]::Sqrt([Math]::Pow($p1[0] - $p0[0], 2) + [Math]::Pow($p1[1] - $p0[1], 2)), 1) } else { 0.0 }
        Check "Seat $seat Rush dash moves hero on authority" ($dist -ge 60.0 -and $postRb.inputEdges.unsupported -ceq 'none' -and $postRb.padUnsupported -ceq 'none') "dist=$dist from=$($preRb.authorityPos) to=$($postRb.authorityPos) fires=$($postRb.authorityFires)"
    }

    # Phase A2: Full combat buttons (Attack1 Cast+Omega, Attack2 Swing, Attack3 Ball, Shout Lunar Ray) + 0.01s short taps!
    $combatSegs = @(
        '0,0,Attack1,0.95,0',
        '0,0,0,0.4',
        '0,0,Attack2,0.3,45',
        '0,0,0,0.35',
        '0,0,Attack3,0.35,90',
        '0,0,0,0.45',
        '0,0,Shout,0.55,0',
        '0,0,0,0.45',
        '0,0,Rush,0.01',
        '0,0,0,0.45',
        '0,0,Attack3,0.01',
        '0,0,0,0.5'
    )
    foreach ($seat in 1, 2) {
        $null = Step "combat-all-seat$seat" (@('input', "$seat", 'script') + $combatSegs)
        $null = Step "combat-idle-seat$seat" @('wait', 'idle', "$seat", '--timeout', '35')
        $castFields = Step "cast-fields-seat$seat" @('seatctx', 'fields', "$seat", 'LastCastProjectileId', 'ExCastCount')
        $rb = Capture-Readback "combat-all-seat$seat" $seat
        $authFires = [string]$rb.authorityFires
        $locFires = [string]$rb.localFires
        $hasCast = ($locFires -cmatch 'WeaponCast:') -and ($castFields -cmatch 'LastCastProjectileId=\d+')
        $hasSwing = $authFires -cmatch 'WeaponStaffSwing' -and $locFires -cmatch 'WeaponStaffSwing'
        $hasSpecial = $authFires -cmatch 'WeaponStaffBall:' -and $locFires -cmatch 'WeaponStaffBall:'
        $hasSpell = $authFires -cmatch 'WeaponSpellLaser:'
        $hasBlinkTap = $authFires -cmatch 'WeaponBlink:' -and $locFires -cmatch 'WeaponBlink:'
        $noUnsupported = ($rb.inputEdges.unsupported -ceq 'none') -and ($rb.padUnsupported -ceq 'none')
        $expandedOk = ([int]$rb.inputEdges.expanded -ge 2) -and ([int]$rb.padExpanded -ge 2)
        Check "Seat $seat fires Cast(Attack1), Attack2, Special(Attack3), Shout & short taps" ($hasCast -and $hasSwing -and $hasSpecial -and $hasSpell -and $hasBlinkTap -and $noUnsupported -and $expandedOk) "authFires=$authFires localFires=$locFires castFields=$(($castFields -replace '\s+', ' ').Trim()) expanded=$($rb.inputEdges.expanded)/$($rb.padExpanded) unsupported=$($rb.inputEdges.unsupported)/$($rb.padUnsupported)"
    }

    # Phase B1: Switch Guest Seat 2 to Sister Blades (WeaponDagger) and verify per-seat EquippedWeapons + fires!
    $null = Step 'weapon2-dagger' @('weapon', '2', 'WeaponDagger')
    $null = Step 'wait-config2-dagger' @('wait', 'config', '2', 'WeaponDagger', '--timeout', '20')
    $fields1 = Step 'fields-seat1-dagger' @('seatctx', 'fields', '1', 'EquippedWeapons')
    $fields2 = Step 'fields-seat2-dagger' @('seatctx', 'fields', '2', 'EquippedWeapons')
    Check 'Per-seat MapState.EquippedWeapons isolates Seat 1 Staff vs Seat 2 Dagger' ($fields1 -cnotmatch 'WeaponDagger=true' -and $fields2 -cmatch 'WeaponDagger=true') "seat1=$(($fields1 -replace '\s+', ' ').Trim()) | seat2=$(($fields2 -replace '\s+', ' ').Trim())"

    $daggerSegs = @('0,0,Attack2,0.3,0', '0,0,0,0.35', '0,0,Attack3,0.35,180', '0,0,0,0.45', '-1,0,Rush,0.22', '0,0,0,0.4')
    $null = Step 'dagger-input-seat2' (@('input', '2', 'script') + $daggerSegs)
    $null = Step 'dagger-idle-seat2' @('wait', 'idle', '2', '--timeout', '30')
    $rbDagger = Capture-Readback 'weapon2-dagger' 2
    Check 'Seat 2 WeaponDagger fires primary & WeaponDaggerThrow on authority and local' ($rbDagger.configMatch -ceq 'match' -and $rbDagger.localWeapon -ceq 'WeaponDagger' -and "$($rbDagger.authorityFires)" -cmatch 'WeaponDagger:' -and "$($rbDagger.authorityFires)" -cmatch 'WeaponDaggerThrow:' -and "$($rbDagger.localFires)" -cmatch 'WeaponDagger:' -and "$($rbDagger.localFires)" -cmatch 'WeaponDaggerThrow:') "authFires=$($rbDagger.authorityFires) localFires=$($rbDagger.localFires)"

    # Phase B2: Switch Guest Seat 2 to Moonstone Axe (WeaponAxe) and verify primary & special fires!
    $null = Step 'weapon2-axe' @('weapon', '2', 'WeaponAxe')
    $null = Step 'wait-config2-axe' @('wait', 'config', '2', 'WeaponAxe', '--timeout', '20')
    $axeSegs = @('0,0,Attack2,0.45,0', '0,0,0,0.45', '0,0,Attack3,0.45,90', '0,0,0,0.5')
    $null = Step 'axe-input-seat2' (@('input', '2', 'script') + $axeSegs)
    $null = Step 'axe-idle-seat2' @('wait', 'idle', '2', '--timeout', '30')
    $rbAxe = Capture-Readback 'weapon2-axe' 2
    Check 'Seat 2 WeaponAxe fires primary & special on authority and local' ($rbAxe.configMatch -ceq 'match' -and $rbAxe.localWeapon -ceq 'WeaponAxe' -and "$($rbAxe.authorityFires)" -cmatch 'WeaponAxe' -and "$($rbAxe.authorityFires)" -cmatch 'WeaponAxeSpecial' -and "$($rbAxe.localFires)" -cmatch 'WeaponAxe') "authFires=$($rbAxe.authorityFires) localFires=$($rbAxe.localFires)"

    $fields1Axe = Step 'fields-seat1-axe' @('seatctx', 'fields', '1', 'EquippedWeapons')
    $fields2Axe = Step 'fields-seat2-axe' @('seatctx', 'fields', '2', 'EquippedWeapons')
    Check 'Per-seat MapState.EquippedWeapons updates Seat 2 to WeaponAxe without touching Seat 1' ($fields1Axe -cnotmatch 'WeaponAxe=true' -and $fields2Axe -cmatch 'WeaponAxe=true' -and $fields2Axe -cnotmatch 'WeaponDagger=true') "seat1=$(($fields1Axe -replace '\s+', ' ').Trim()) | seat2=$(($fields2Axe -replace '\s+', ' ').Trim())"

    # Phase C: D088 Closure leave -> server reset to Staff -> rejoin adopts WeaponAxe -> room transition preserves WeaponAxe!
    $null = Step 'closure-leave-2' @('leave', '2')
    $leaveJson = Json
    $closurePath = [string]$leaveJson.closureFile.path
    $closureText = if ($closurePath -and (Test-Path -LiteralPath $closurePath)) { [IO.File]::ReadAllText($closurePath) } else { '' }
    Check 'Seat 2 closure written on leave with PrimaryWeaponName=WeaponAxe' ($leaveJson.closureFile.state -ceq 'written' -and $closureText -cmatch 'PrimaryWeaponName' -and $closureText -cmatch 'WeaponAxe') "closureFile=$($leaveJson.closureFile | ConvertTo-Json -Compress)"

    # Overwrite Seat 2 on the server with WeaponStaffSwing while Guest2 is offline, so rejoin proves closure adoption!
    $null = Step 'server-overwrite-staff' @('weapon', '2', 'WeaponStaffSwing')
    $null = Step 'closure-rejoin-2' @('net', '2', 'rejoin')
    $adoptDeadline = [DateTime]::UtcNow.AddSeconds(15)
    $adoptedState = ''
    do {
        $cLines = Read-Lines "$package\guest2\profile\Hades2Together\view-status.txt" @('closureFile')
        $adoptedState = if ($cLines.closureFile) { [string]$cLines.closureFile.state } else { '' }
        if ($adoptedState -ceq 'adopted') { break }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $adoptDeadline)
    $null = Step 'wait-adopted-axe' @('wait', 'config', '2', 'WeaponAxe', '--timeout', '20')
    Check 'Seat 2 closure adopted on rejoin and restored WeaponAxe over WeaponStaffSwing' ($adoptedState -ceq 'adopted') "state=$adoptedState"

    # Transition to a brand-new room F_Combat02 WITHOUT calling `trio weapon 2`: Seat 2 must spawn with WeaponAxe!
    $null = Step 'enter-combat-2' @('enter', 'F_Combat02')
    $null = Step 'barrier-2' @('wait', 'barrier=running', '--timeout', '30')
    $null = Step 'god-2' @('god', 'all', 'lock')
    $null = Step 'keep-one-2' @('env', 'keep-one')
    $null = Step 'wait-room2-axe' @('wait', 'config', '2', 'WeaponAxe', '--timeout', '25')
    $null = Step 'room2-axe-input' @('input', '2', 'script', '0,0,Attack2,0.45,0', '0,0,0,0.45')
    $null = Step 'room2-axe-idle' @('wait', 'idle', '2', '--timeout', '25')
    $rbRoom2 = Capture-Readback 'room2-closure-axe' 2
    Check 'Next room spawns Seat 2 hero with personal PrimaryWeaponName=WeaponAxe and fires' ($rbRoom2.configMatch -ceq 'match' -and $rbRoom2.weapon -ceq 'WeaponAxe' -and $rbRoom2.localWeapon -ceq 'WeaponAxe' -and "$($rbRoom2.authorityFires)" -cmatch 'WeaponAxe') "weapon=$($rbRoom2.weapon) localWeapon=$($rbRoom2.localWeapon) authFires=$($rbRoom2.authorityFires)"

    # Isolation & D040 gate checks
    $null = Step 'isolation-after' @('isolation')
    $iso = Json
    foreach ($gname in 'guest1', 'guest2') {
        $d = $iso.$gname.sinceReset
        Check "D040 guest isolation clean on $gname" ($d.gatePersist -eq 0 -and $d.gatePlatform -eq 0 -and $d.gateStartFailed -eq 0 -and [int]$iso.$gname.viewLocalForeign -eq 0) "sinceReset=$($d | ConvertTo-Json -Compress) foreign=$($iso.$gname.viewLocalForeign)"
    }
    $null = Step 'shots-post' @('shots')
    $shotsPost = Json
    foreach ($inst in 'server', 'guest1', 'guest2') {
        $deltaErrors = [int]$shotsPost.$inst.scriptErrors - [int]$shots.$inst.scriptErrors
        Check "Post-run $inst wrote 0 screenshots and 0 new script errors" ($shotsPost.$inst.written -eq 0 -and $deltaErrors -eq 0) "written=$($shotsPost.$inst.written) scriptErrorsDelta=$deltaErrors totalHistorical=$($shotsPost.$inst.scriptErrors) hits=$($shotsPost.$inst.savedGamesRedirect.hits)"
    }
    $null = Step 'status-after' @('status')
} finally {
    if ($recording) {
        try {
            $null = Step 'record-stop' @('record', 'stop')
            $recStop = Json
            $recFile = if ($recStop -and $recStop.file) { $recStop.file } elseif ($recStop -and $recStop.output) { $recStop.output } else { $null }
            if ($recFile) { $results['videoPath'] = $recFile }
            $results['recordStop'] = $recStop
        } catch {
            Write-Output "record stop failed: $_"
        }
    }
    $cmp = CompareSaved $savedPre (Snapshot 'post') 'whole'
    $results['savedGamesCompare'] = $cmp
    Check 'Real Saved Games folder completely untouched across whole run' ([bool]$cmp.equal) "equal=$($cmp.equal) files=$($cmp.files) added=$($cmp.added.Count) changed=$($cmp.changed.Count)"
    [IO.File]::WriteAllText("$Out\checks.json", ($checks | ConvertTo-Json -Depth 5))
    [IO.File]::WriteAllText("$Out\results.json", ($results | ConvertTo-Json -Depth 6))
}

$failed = @($checks | Where-Object { !$_.ok })
Write-Output "SUMMARY: $($checks.Count - $failed.Count)/$($checks.Count) checks passed"
if ($failed.Count) { exit 1 }
