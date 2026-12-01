# tools/dual fast loop: fingerprint comparison and the plugin sync of dual reload.
$ErrorActionPreference = 'Stop'
$script:DualNames = 'authority', 'guest'
. "$PSScriptRoot/../tools/dual/mutex.ps1"
. "$PSScriptRoot/../tools/dual/window.ps1"
. "$PSScriptRoot/../tools/dual/fastloop.ps1"
function Read-DualFields([string]$Line) {
    $fields = [ordered]@{}
    if ($Line) { foreach ($m in [regex]::Matches($Line, '(\w+)=(\S+)')) { $fields[$m.Groups[1].Value] = $m.Groups[2].Value } }
    return $fields
}
function Assert-True($Condition, [string]$Label) { if (!$Condition) { throw "FAIL: $Label" } }

$fresh = [ordered]@{
    authority = Read-DualFields 'probe=1 build=abc reload=0 room=F_Reprieve01 roomId=3 seats=2 seat1=30/30/0 seat2=30/30/0 enemies=0 doors=1 exitsUnlocked=true depth=1 history=0 mapLoads=2 syncHolds=1 hits=0 hurts=0 resets=0'
    guest = [ordered]@{ connection = 'joined'; seat = '2'; reload = '0'; localRoom = 'F_Reprieve01'; viewInst = '3'; alignedInst = '3'; puppets = '4'
        counters = [ordered]@{ gatePersist = 0; gateRejected = 2 }; sinceReset = [ordered]@{ gatePersist = 0; gateRejected = 0 } }
}
# Round trip through JSON as dual fingerprint save/compare does.
$saved = ($fresh | ConvertTo-Json -Depth 6) | ConvertFrom-Json
$reset = [ordered]@{
    authority = Read-DualFields 'probe=2 build=def reload=3 room=F_Reprieve01 roomId=9 seats=2 seat1=30/30/0 seat2=30/30/0 enemies=0 doors=1 exitsUnlocked=true depth=1 history=0 mapLoads=7 syncHolds=4 hits=0 hurts=0 resets=2'
    guest = [ordered]@{ connection = 'joined'; seat = '2'; reload = '3'; localRoom = 'F_Reprieve01'; viewInst = '9'; alignedInst = '9'; puppets = '4'
        counters = [ordered]@{ gatePersist = 0; gateRejected = 9 }; sinceReset = [ordered]@{ gatePersist = 0; gateRejected = 0 } }
}
$same = Compare-DualFingerprint $saved $reset
Assert-True $same.equal "reload, instance and cumulative counters are allowed ($($same.differences | ConvertTo-Json -Compress))"
Assert-True ($same.allowedDifferences -ge 10) "allowed differences counted ($($same.allowedDifferences))"

# Ambient ShadeMerc in the safe room vary per StartRoom; other enemies do not.
$saved.authority | Add-Member -NotePropertyName enemyNames -NotePropertyValue 'ShadeMerc:7' -Force
$reset.authority.enemies = '3'; $reset.authority.enemyNames = 'ShadeMerc:3'
$saved.authority.enemies = '7'
Assert-True (Compare-DualFingerprint $saved $reset).equal 'ambient ShadeMerc count allowed'
$reset.authority.enemyNames = 'ShadeMerc:2,Brawler:1'
Assert-True (!(Compare-DualFingerprint $saved $reset).equal) 'a real enemy is a difference'
$reset.authority.enemyNames = 'ShadeMerc:3'

$reset.authority.seat2 = '18/30/1'
$reset.guest.sinceReset.gatePersist = 1
$diff = Compare-DualFingerprint $saved $reset
Assert-True (!$diff.equal) 'a seat that kept HP and a boon is a difference'
$fields = @($diff.differences | ForEach-Object { $_.field })
Assert-True ($fields -ccontains 'authority.seat2' -and $fields -ccontains 'guest.sinceReset.gatePersist' -and $fields.Count -eq 2) "fields: $($fields -join ',')"

$reset.authority.seat2 = '30/30/0'; $reset.guest.sinceReset.gatePersist = 0
$reset.authority.hits = '48'
Assert-True (!(Compare-DualFingerprint $saved $reset).equal) 'hits differ without combat'
Assert-True (Compare-DualFingerprint $saved $reset -Combat).equal 'hits allowed after a fight'

# view-status.txt: the first line "view=2 utc=..." and the line "view rate=..." share a key.
function Read-DualText([string]$Path) { if (Test-Path -LiteralPath $Path) { return [IO.File]::ReadAllText($Path).Trim() } }
$root = Join-Path ([IO.Path]::GetTempPath()) ("h2t-view-" + [Guid]::NewGuid().ToString('N'))
try {
    $null = New-Item -ItemType Directory "$root\guest\profile\Hades2Together" -Force
    $nl = [char]10
    [IO.File]::WriteAllText("$root\guest\profile\Hades2Together/view-status.txt", (@('view=2 utc=1.000', 'gate installed=true startRoom=1',
        'gatePersist RequestSave=0 Save=0 total=0', 'gateRejected StartEncounter=2 Kill=3', 'localRoom=F_Reprieve01 mapLoads=2',
        'view rate=1.0 received=225 room=F_Reprieve01 inst=4 mismatch=none', 'seatAlign count=1 inst=4 tick=7', 'viewStatus=complete') -join $nl))
    $view = Get-DualViewStatus ([pscustomobject]@{ Root = $root })
    Assert-True ($view.view.room -ceq 'F_Reprieve01' -and $view.view.inst -ceq '4') "view line wins ($($view.view | ConvertTo-Json -Compress))"
    Assert-True ($view.localRoom.value -ceq 'F_Reprieve01') 'value form'
    $c = Get-DualGuestCounters $view
    Assert-True ($c.gateRejected -eq 5 -and $c.gatePersist -eq 0) "counters $($c | ConvertTo-Json -Compress)"
} finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

# dual reload's sync: the staged plugin = src + probes + helpers; a second
# sync only rewrites dual_build.lua, and a changed source file is written.
$repo = (Get-Item "$PSScriptRoot/..").FullName
$plugin = Join-Path ([IO.Path]::GetTempPath()) ("h2t-fastloop-" + [Guid]::NewGuid().ToString('N'))
try {
    $files = Get-DualPluginFiles $repo 'authority' 27780 $true 'test-build'
    Assert-True (@($files.Keys)[-1] -ceq 'dual_build.lua') 'build stamp last'
    foreach ($name in 'dual_god.lua', 'dual_hits.lua', 'dual_reset.lua', 'config.lua', 'authority/server.lua', 'reload.lua') {
        Assert-True $files.Contains($name) "staged $name"
    }
    $server = [Text.Encoding]::UTF8.GetString($files['authority/server.lua'])
    Assert-True ($server.Contains('BEGIN tools/dual/authority-probe.lua') -and $server.TrimEnd().EndsWith('return Server')) 'probe inserted before return'
    $first = @(Write-DualPluginFiles $plugin $files)
    Assert-True ($first.Count -eq $files.Count) 'first sync writes everything'
    Start-Sleep -Milliseconds 20
    $again = @(Write-DualPluginFiles $plugin (Get-DualPluginFiles $repo 'authority' 27780 $true 'test-build'))
    Assert-True ($again.Count -eq 1 -and $again[0] -ceq 'dual_build.lua') "second sync: $($again -join ',')"
    $changed = Get-DualPluginFiles $repo 'authority' 27780 $true 'test-build'
    $changed['hack/world_view.lua'] = [Text.Encoding]::UTF8.GetBytes('-- changed')
    $third = @(Write-DualPluginFiles $plugin $changed)
    Assert-True ($third -ccontains 'hack/world_view.lua' -and $third.Count -eq 2) "changed file: $($third -join ',')"
    $guest = Get-DualPluginFiles $repo 'guest' 27780 $true 'test-build'
    Assert-True (!$guest.Contains('dual_reset.lua')) 'guest has no authority helpers'
    Assert-True ([Text.Encoding]::UTF8.GetString($guest['config.lua']).Contains('config.playerPort = 27781')) 'guest uses the relay port'
} finally {
    Remove-Item -LiteralPath $plugin -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output 'dual fast loop: fingerprint comparison and plugin sync ok'
