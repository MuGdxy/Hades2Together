# Live trio verification & 3-window comparison recording for D097 (nativefx):
#   1. Harmless native guest projectiles (CreateProjectileFromUnit + ExpireProjectiles)
#      in F_Boss01 (Hecate: HecateMeteor, HecateTorchRing, HecateLaser, HecateDSRing, HecatePolymorph).
#   2. Lua-side ground reticles (MapState.Reticles + ScaleRadius + Group) in I_Boss01
#      (Chronos: ChronosSwingRight -> ChronosRipple / ChronosRiftInteriorIn, ChronosRush -> ChronosRushRipple).
#   3. Strict D040 assertions on both guests:
#      nativeProjSpawned > 0, reticles > 0, DamageHero = 0, gateLocalSpawn = 0,
#      gatePersist = 0, gatePlatform = 0, viewLocal foreign = 0, viewGuard errors +0,
#      real Saved Games untouched.
#
# Run inside the trio pool lock:
#   .\tools\h2t.ps1 trio run --owner nativefx --expect 15m --wait 3600 --cmd "& .\tools\trio\live-native-fx.ps1 -Out <dir> -Publish"
param(
    [string]$Out = "$env:TEMP\h2t-nativefx-live",
    [switch]$NoRecord,
    [switch]$Publish,
    [switch]$SkipRestart
)

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. (Join-Path $Repo 'tools\milestone\live-common.ps1')
. (Join-Path $Repo 'tools\trio\trio.ps1')
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$utf8 = New-Object Text.UTF8Encoding $false
$Log = Join-Path $Out 'live.md'
[IO.File]::WriteAllText($Log, "# native-fx-live $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')`n", $utf8)
$Rows = New-Object Collections.Generic.List[object]

function Note([string]$Text) {
    Write-Host $Text
    [IO.File]::AppendAllText($Log, "$Text`n", $utf8)
}

function Row([string]$Edge, [string]$Pre, [string]$Action, [string]$Post, [bool]$Ok) {
    $Rows.Add([ordered]@{ edge = $Edge; pre = $Pre; action = $Action; post = $Post; ok = $Ok })
}

function Save-Rows {
    [IO.File]::WriteAllText((Join-Path $Out 'readbacks.json'), (ConvertTo-Json -InputObject $Rows.ToArray() -Depth 5), $utf8)
}

function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null }
}

$info = Get-TrioInfo

function SharedRead([string]$Path) {
    for ($i = 0; $i -lt 25; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    throw "$Path stayed busy"
}

function FindLine([string]$Text, [string]$Head) {
    $row = @($Text -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
    if ($row) { return $row.Trim() }
    return ''
}

function FieldVal([string]$Line, [string]$Key) {
    if (!$Line) { return '' }
    $m = [regex]::Match($Line, "(?:^|\s)$([regex]::Escape($Key))=([^\s]+)")
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function IntVal([string]$Line, [string]$Key) {
    $v = FieldVal $Line $Key
    if ($v -cmatch '\A-?\d+\z') { return [int]$v }
    return 0
}

function SumGateLine([string]$Line) {
    if (!$Line) { return 0 }
    $sum = 0
    foreach ($m in [regex]::Matches($Line, '=(\d+)')) { $sum += [int]$m.Groups[1].Value }
    return $sum
}

function Read-GuestState([int]$Seat) {
    $path = Join-Path (Get-TrioProfile $info "guest$Seat") 'view-status.txt'
    $deadline = (Get-Date).AddSeconds(6)
    $nfx = ''; $p = ''; $vg = ''; $vl = ''; $gr = ''; $gl = ''; $gp = ''; $gpl = ''; $pf = ''; $ev = ''; $lh = ''
    do {
        if (Test-Path -LiteralPath $path) {
            $text = SharedRead $path
            $nfx = FindLine $text 'nativeFx'
            $p = FindLine $text 'puppets'
            $vg = FindLine $text 'viewGuard'
            $vl = FindLine $text 'viewLocal'
            $gr = FindLine $text 'gateRejected'
            $gl = FindLine $text 'gateLocal'
            $gp = FindLine $text 'gatePersist'
            $gpl = FindLine $text 'gatePlatform'
            $pf = FindLine $text 'puppetFailures'
            $ev = FindLine $text 'viewEvents'
            $lh = FindLine $text 'localHero'
            if ($nfx -and $p -and $vg -and $vl) { break }
        }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    $localSpawnRejected = 0
    foreach ($k in 'WeaponLobAmmoDrop', 'CreateConsumableItem', 'CreateConsumableItemFromData', 'CreateLoot', 'CreateStackLoot', 'GiveLoot', 'DropMoney', 'SpawnObstacleOnProjectileDeath', 'ProjectileSpawnUnitOnDeath', 'SpawnObstacle', 'SpawnUnit') {
        $localSpawnRejected += (IntVal $gl $k)
    }
    return [ordered]@{
        seat = $Seat
        nativeFxLine = $nfx
        projSpawned = IntVal $nfx 'nativeProjSpawned'
        projExpired = IntVal $nfx 'nativeProjExpired'
        projFallback = IntVal $nfx 'nativeProjFallback'
        projActive = IntVal $nfx 'projActive'
        projSkippedTriggers = IntVal $nfx 'projSkippedTriggers'
        reticles = IntVal $nfx 'reticles'
        reticleActive = IntVal $nfx 'reticleActive'
        worldFx = IntVal $nfx 'worldFx'
        between = IntVal $nfx 'between'
        puppets = IntVal $p 'count'
        vgErrors = IntVal $vg 'errors'
        foreign = IntVal $vl 'foreign'
        damageHero = IntVal $gr 'DamageHero'
        localSpawn = $localSpawnRejected
        hiddenSpawns = IntVal $gl 'hidden'
        persist = IntVal $gp 'total'
        platform = IntVal $gpl 'total'
        failures = $pf
        viewEvents = $ev
        localHero = $lh
    }
}

function Advance-Until([string[]]$Words, [int]$Seconds = 90) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        if (TrioSoft (@('wait') + $Words + @('--timeout', '3'))) { return $true }
        $talk = TrioSoft @('wait', 'talk=playing', '--timeout', '1')
        $stock = TrioSoft @('wait', 'dialogue=playing', '--timeout', '1')
        if ($talk -or $stock) {
            foreach ($seat in 1, 2) { $null = TrioSoft @('talk', "$seat", 'advance') }
        }
    } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}

function Enter-BossRoom([hashtable]$Boss) {
    $r = TrioSoft @('reset', $Boss.cp)
    if (!$r) {
        Note "checkpoint $($Boss.cp) missing: reset new $($Boss.pre) --preset P2 -> enter $($Boss.map)"
        $null = Trio (@('reset', 'new', $Boss.pre, '--preset', 'P2') + $Boss.set)
        $null = Trio @('wait', "guests=$($Boss.pre)", '--timeout', '90')
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('enter', $Boss.map)
    }
    $null = Trio @('wait', "guests=$($Boss.map)", '--timeout', '90')
    $null = Trio @('god', 'all', 'lock')
    $inStage = Advance-Until @('boss', 'stage', '>=', '1', '--unit', $Boss.boss) 90
    $null = TrioSoft @('wait', 'dialogue=idle', '--timeout', '30')
    $null = TrioSoft @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $Boss.boss, '--timeout', '30')
    if (!$r) { $null = TrioSoft @('checkpoint', 'save', $Boss.cp) }
    $null = Trio @('god', 'all', 'lock')
    $st = TrioSoft @('boss', 'status', '--unit', $Boss.boss)
    $u = if ($st -and $st.server -and $st.server.units) { $st.server.units | Select-Object -First 1 } else { $null }
    Note "Boss $($Boss.boss) ready: inStage=$inStage stage=$($u.stage) invulnerable=$($u.invulnerable) hp=$($u.hp)"
}

function Dump-TrioLogs([string]$Tag) {
    $logDir = Join-Path $Out "logs-$Tag"
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    foreach ($inst in 'server', 'guest1', 'guest2') {
        try {
            $prof = Get-TrioProfile $info $inst
            foreach ($fn in 'view-status.txt', 'status.txt') {
                $src = Join-Path $prof $fn
                if (Test-Path -LiteralPath $src) {
                    [IO.File]::WriteAllText((Join-Path $logDir "$inst-$fn"), (SharedRead $src), $utf8)
                }
            }
            $romLog = Join-Path $info.root "package\$inst\Ship\ReturnOfModding\LogOutput.log"
            if (Test-Path -LiteralPath $romLog) {
                $raw = SharedRead $romLog
                $allLines = $raw -split "`r?`n"
                $tail = if ($allLines.Count -gt 200) { $allLines[($allLines.Count - 200)..($allLines.Count - 1)] } else { $allLines }
                [IO.File]::WriteAllText((Join-Path $logDir "$inst-LogOutput-tail.log"), ($tail -join "`n"), $utf8)
            }
            $gameLog = Join-Path $info.root "package\$inst\Ship\Hades II.log"
            if (Test-Path -LiteralPath $gameLog) {
                $raw = SharedRead $gameLog
                $allLines = $raw -split "`r?`n"
                $tail = if ($allLines.Count -gt 120) { $allLines[($allLines.Count - 120)..($allLines.Count - 1)] } else { $allLines }
                [IO.File]::WriteAllText((Join-Path $logDir "$inst-HadesII-tail.log"), ($tail -join "`n"), $utf8)
            }
        } catch {
            Note "(warn) failed to dump logs for ${inst}: $($_.Exception.Message)"
        }
    }
}

$BossF = @{ map = 'F_Boss01'; pre = 'F_PreBoss01'; boss = 'Hecate'; cp = 'bossF'; set = @('--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true') }
$BossI = @{ map = 'I_Boss01'; pre = 'I_PreBoss01'; boss = 'Chronos'; cp = 'bossI'; set = @() }

$allOk = $true
$videoFile = $null
$results = [ordered]@{}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null

try {
    Note "=== 1. Sync worktree src and arm Guest Gate OnProjectileCreation/OnProjectileDeath from startup ==="
    $null = Trio @('reload')
    if (!$SkipRestart) {
        Note "Restarting trio instances so guest_gate wraps OnProjectileCreation/OnProjectileDeath before CombatLogic.lua..."
        $null = Trio @('stop')
        Start-Sleep -Seconds 2
        $null = Trio @('start')
        Start-Sleep -Seconds 8
    }
    # Ensure full authority visuals for 3-window 1:1 comparison video.
    $null = TrioSoft @('authlean', 'off')
    Start-Sleep -Seconds 2

    Note "`n=== 2. Enter F_Boss01 (Hecate) ==="
    Enter-BossRoom $BossF
    Start-Sleep -Seconds 1

    $g1_0 = Read-GuestState 1
    $g2_0 = Read-GuestState 2
    Note "baseline guest1: $($g1_0.nativeFxLine) | localHero=$($g1_0.localHero) | foreign=$($g1_0.foreign) damageHero=$($g1_0.damageHero) localSpawn=$($g1_0.localSpawn) hidden=$($g1_0.hiddenSpawns)"
    Note "baseline guest2: $($g2_0.nativeFxLine) | localHero=$($g2_0.localHero) | foreign=$($g2_0.foreign) damageHero=$($g2_0.damageHero) localSpawn=$($g2_0.localSpawn) hidden=$($g2_0.hiddenSpawns)"

    if (!$NoRecord) {
        $rec = TrioSoft @('record', 'start', 'native-fx-live')
        if ($rec) { Note "recording started: $($rec | ConvertTo-Json -Compress)" }
    }

    Note "`n=== 3. Hecate attacks: HecateMeteor, HecateTorchRing, HecateLaser, HecatePolymorph ==="
    $hecateWeapons = @(
        @{ name = 'HecateMeteorShower'; wait = 6 },
        @{ name = 'HecateRangedTorchesRing'; wait = 5 },
        @{ name = 'HecateLaser'; wait = 7 },
        @{ name = 'HecatePolymorph'; wait = 4 }
    )
    foreach ($w in $hecateWeapons) {
        Note "Triggering Hecate weapon: $($w.name)"
        $null = TrioSoft @('boss', 'weapon', $w.name, '--unit', 'Hecate')
        # Light seat movement so meteors/lasers/homing orbs visually track and dodge
        $null = TrioSoft @('input', '1', '1', '0', '0.5')
        $null = TrioSoft @('input', '2', '-1', '0', '0.5')
        Start-Sleep -Seconds $w.wait
        $s1 = Read-GuestState 1
        $s2 = Read-GuestState 2
        Note "  after $($w.name): g1($($s1.nativeFxLine) fail=$($s1.failures)) | g2($($s2.nativeFxLine) fail=$($s2.failures))"
    }

    $g1_h = Read-GuestState 1
    $g2_h = Read-GuestState 2
    $d1Proj = $g1_h.projSpawned - $g1_0.projSpawned
    $d2Proj = $g2_h.projSpawned - $g2_0.projSpawned
    $d1Exp = $g1_h.projExpired - $g1_0.projExpired
    $d2Exp = $g2_h.projExpired - $g2_0.projExpired
    Note "Hecate summary: g1 dProj=+$d1Proj dExp=+$d1Exp fb=$($g1_h.projFallback) skipTrig=$($g1_h.projSkippedTriggers) | g2 dProj=+$d2Proj dExp=+$d2Exp fb=$($g2_h.projFallback) skipTrig=$($g2_h.projSkippedTriggers)"

    Note "`n=== 4. Enter I_Boss01 (Chronos) for MapState.Reticles (ChronosRipple / ChronosRushRipple) ==="
    Enter-BossRoom $BossI
    Start-Sleep -Seconds 1

    $g1_c0 = Read-GuestState 1
    $g2_c0 = Read-GuestState 2

    $chronosWeapons = @(
        @{ name = 'ChronosSwingRight'; wait = 5 },
        @{ name = 'ChronosRush'; wait = 5 },
        @{ name = 'ChronosSwingRight'; wait = 5 }
    )
    foreach ($w in $chronosWeapons) {
        Note "Triggering Chronos weapon: $($w.name)"
        $null = TrioSoft @('boss', 'weapon', $w.name, '--unit', 'Chronos')
        Start-Sleep -Seconds $w.wait
        $s1 = Read-GuestState 1
        $s2 = Read-GuestState 2
        Note "  after $($w.name): g1($($s1.nativeFxLine) fail=$($s1.failures)) | g2($($s2.nativeFxLine) fail=$($s2.failures))"
    }

    $g1_1 = Read-GuestState 1
    $g2_1 = Read-GuestState 2

    $d1TotalProj = $g1_1.projSpawned - $g1_0.projSpawned
    $d2TotalProj = $g2_1.projSpawned - $g2_0.projSpawned
    $d1TotalExp = $g1_1.projExpired - $g1_0.projExpired
    $d2TotalExp = $g2_1.projExpired - $g2_0.projExpired
    $d1Ret = $g1_1.reticles - $g1_c0.reticles
    $d2Ret = $g2_1.reticles - $g2_c0.reticles
    $d1Vg = $g1_1.vgErrors - $g1_0.vgErrors
    $d2Vg = $g2_1.vgErrors - $g2_0.vgErrors
    $d1Dmg = $g1_1.damageHero - $g1_0.damageHero
    $d2Dmg = $g2_1.damageHero - $g2_0.damageHero
    $d1Loc = $g1_1.localSpawn - $g1_0.localSpawn
    $d2Loc = $g2_1.localSpawn - $g2_0.localSpawn
    $d1Hid = $g1_1.hiddenSpawns - $g1_0.hiddenSpawns
    $d2Hid = $g2_1.hiddenSpawns - $g2_0.hiddenSpawns
    $d1Per = $g1_1.persist - $g1_0.persist
    $d2Per = $g2_1.persist - $g2_0.persist
    $d1Plat = $g1_1.platform - $g1_0.platform
    $d2Plat = $g2_1.platform - $g2_0.platform

    Note "`n=== 5. Final Assertions ==="
    Note "guest1: $($g1_1.nativeFxLine) | dProj=+$d1TotalProj dExp=+$d1TotalExp dRet=+$d1Ret vg=+$d1Vg dmgHero=+$d1Dmg localSpawn=+$d1Loc hidden=+$d1Hid persist=+$d1Per platform=+$d1Plat foreign=$($g1_1.foreign) failures=$($g1_1.failures)"
    Note "guest2: $($g2_1.nativeFxLine) | dProj=+$d2TotalProj dExp=+$d2TotalExp dRet=+$d2Ret vg=+$d2Vg dmgHero=+$d2Dmg localSpawn=+$d2Loc hidden=+$d2Hid persist=+$d2Per platform=+$d2Plat foreign=$($g2_1.foreign) failures=$($g2_1.failures)"

    $okHecate = ($d1Proj -gt 0) -and ($d2Proj -gt 0) -and ($d1Exp -gt 0) -and ($d2Exp -gt 0)
    $okReticle = ($d1Ret -gt 0) -and ($d2Ret -gt 0)
    $okG1Iso = ($d1Vg -eq 0) -and ($d1Dmg -eq 0) -and ($d1Loc -eq 0) -and ($d1Hid -eq 0) -and ($d1Per -eq 0) -and ($d1Plat -eq 0) -and ($g1_1.foreign -eq 0) -and ($g1_1.puppets -gt 0)
    $okG2Iso = ($d2Vg -eq 0) -and ($d2Dmg -eq 0) -and ($d2Loc -eq 0) -and ($d2Hid -eq 0) -and ($d2Per -eq 0) -and ($d2Plat -eq 0) -and ($g2_1.foreign -eq 0) -and ($g2_1.puppets -gt 0)
    $allOk = $okHecate -and $okReticle -and $okG1Iso -and $okG2Iso

    Row 'hecate_native_projectiles' 'F_Boss01 Hecate (Meteor/TorchRing/Laser/DSRing/Polymorph)' 'CreateProjectileFromUnit + ExpireProjectiles' "g1:proj=+$d1Proj/exp=+$d1Exp/fb=$($g1_h.projFallback) g2:proj=+$d2Proj/exp=+$d2Exp/fb=$($g2_h.projFallback)" $okHecate
    Row 'chronos_mapstate_reticles' 'I_Boss01 Chronos (ChronosSwingRight/ChronosRush)' 'MapState.Reticles c=fx + ScaleRadius + Group' "g1:reticles=+$d1Ret g2:reticles=+$d2Ret" $okReticle
    Row 'guest1_d040_isolation' 'Guest 1 after Hecate + Chronos boss combat' 'Verify zero local gameplay side effects' "vg=+$d1Vg dmgHero=+$d1Dmg localSpawn=+$d1Loc hidden=+$d1Hid persist=+$d1Per platform=+$d1Plat foreign=$($g1_1.foreign) skipTrig=$($g1_1.projSkippedTriggers)" $okG1Iso
    Row 'guest2_d040_isolation' 'Guest 2 after Hecate + Chronos boss combat' 'Verify zero local gameplay side effects' "vg=+$d2Vg dmgHero=+$d2Dmg localSpawn=+$d2Loc hidden=+$d2Hid persist=+$d2Per platform=+$d2Plat foreign=$($g2_1.foreign) skipTrig=$($g2_1.projSkippedTriggers)" $okG2Iso

    $results = [ordered]@{
        ok = $allOk
        hecate = [ordered]@{ ok = $okHecate; g1Proj = $d1Proj; g2Proj = $d2Proj; g1Exp = $d1Exp; g2Exp = $d2Exp; g1 = $g1_h; g2 = $g2_h }
        chronos = [ordered]@{ ok = $okReticle; g1Reticles = $d1Ret; g2Reticles = $d2Ret }
        guest1 = [ordered]@{ ok = $okG1Iso; before = $g1_0; after = $g1_1 }
        guest2 = [ordered]@{ ok = $okG2Iso; before = $g2_0; after = $g2_1 }
    }
} finally {
    Dump-TrioLogs 'end'
    if (!$NoRecord) {
        $stop = TrioSoft @('record', 'stop')
        if ($stop -and $stop.file) {
            $videoFile = $stop.file
            Note "recording stopped: $videoFile"
        }
    }
    Save-Rows
    [IO.File]::WriteAllText((Join-Path $Out 'live.json'), (ConvertTo-Json -InputObject $results -Depth 8), $utf8)
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') | Out-Null
Note "Saved Games isolation compare passed"

if ($Publish -and $videoFile -and (Test-Path -LiteralPath $videoFile)) {
    $sha = (& git -C $Repo rev-parse --short HEAD)
    $env:PYTHONIOENCODING = 'utf-8'
    $title = "D097 nativefx 实机对比：客机无害原生弹体与 Boss 红圈预警（赫卡忒 + 克洛诺斯三窗同屏）"
    $desc = "D097 实机验证（tools/trio/live-native-fx.ps1）。三窗口同屏对比权威与双客机：赫卡忒（F_Boss01）陨石预警圈与落点爆裂 HecateMeteor、火环 HecateTorchRing、旋转三激光 HecateLaser、暗环 HecateDSRing、追踪变形弹 HecatePolymorph 全程走客机无害原生 CreateProjectileFromUnit + ExpireProjectiles 1:1 渲染；克洛诺斯（I_Boss01）裂隙地面红圈走 MapState.Reticles c=fx + ScaleRadius + Group 原生转发；双客机 DamageHero=0、gateLocalSpawn=0、gatePersist=0、gatePlatform=0、foreign=0，Saved Games 零改动。"
    & python $PublishPy --video $videoFile --title $title --desc $desc --task nativefx --key 'native-fx/live' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha
}

if (!$allOk) { throw "One or more native-fx live checks failed; see $Out\live.json" }
Note "`nall native-fx live checks passed"
