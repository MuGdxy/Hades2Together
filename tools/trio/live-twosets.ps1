# Live readback for two trio sets used at the same time (multitrio, D082): one
# owner's short script, run inside `trio run` on whichever set the pool gave it.
#   h2t.ps1 trio run --owner <o> --expect 15m --cmd "& .\tools\trio\live-twosets.ps1 -Out <dir> -Label <label>"
# Pre-state: the run's reset safe (F_Reprieve01, both guests seated). Actions,
# each with a readback: trio enter F_Combat01 (room sync barrier, both guests
# follow); trio env clear (the stock kill of every wave). Recorded on this set's
# own OBS instance; readbacks.json holds the set number and the times, so two
# owners' runs can be shown to overlap.
# -Peer <other owner's -Out>: after its recording started, each run waits (polling, 300 s
# timeout) until the other's recording started too, so both record at the same time.
param([Parameter(Mandatory)][string]$Out, [Parameter(Mandatory)][string]$Label, [string]$Peer = '')
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$rows = New-Object Collections.Generic.List[object]
function Trio([string[]]$Words) {
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Words 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $json = $null
    $i = $text.IndexOf('{')
    if ($i -ge 0) { try { $json = $text.Substring($i) | ConvertFrom-Json } catch { } }
    return [pscustomobject]@{ code = $code; text = $text; json = $json }
}
function Row([string]$Test, [string]$Pre, [string]$Action, [string]$Post, [bool]$Ok) {
    $rows.Add([ordered]@{ test = $Test; pre = $Pre; action = $Action; post = $Post; ok = $Ok; at = [DateTime]::UtcNow.ToString('o') })
    Write-Output "$(if ($Ok) { 'ok  ' } else { 'FAIL' }) $Test :: $Post"
}
$began = [DateTime]::UtcNow
$set = if ($env:H2T_TRIO_ROOT -cmatch '-(\d)\z') { [int]$Matches[1] } else { 1 }
$rec = Trio @('record', 'start', $Label)
Row 'record' "set $set" "trio record start $Label" "code=$($rec.code) titles=$(@($rec.json.items | ForEach-Object { $_.title }) -join ', ')" ($rec.code -eq 0)
try {
    if ($Peer) {
        [IO.File]::WriteAllText("$Out\recording.txt", [DateTime]::UtcNow.ToString('o'))
        $until = [DateTime]::UtcNow.AddSeconds(300)
        while (!(Test-Path -LiteralPath "$Peer\recording.txt") -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 200 }
        $peerAt = if (Test-Path -LiteralPath "$Peer\recording.txt") { [IO.File]::ReadAllText("$Peer\recording.txt") } else { $null }
        Row 'peer recording' "own recording since $([IO.File]::ReadAllText("$Out\recording.txt"))" 'wait for the other owner''s recording' "peer recording since $peerAt" ([bool]$peerAt)
    }
    $status = Trio @('status')
    $s = $status.json
    Row 'set' "store $env:H2T_TRIO_ROOT" 'trio status' "trio=$($s.trio) endpoint=$($s.endpoint) seats guest1=$($s.instances.guest1.guest.seat) guest2=$($s.instances.guest2.guest.seat) seatsOk=$($s.seatsOk) windows=$(@('server', 'guest1', 'guest2' | ForEach-Object { $s.instances.$_.gameWindow }) -join '|')" ($s.seatsOk -eq $true -and $s.trio -eq $set)

    $enter = Trio @('enter', 'F_Combat01')
    $wait = Trio @('wait', 'barrier=running', '--timeout', '60')
    $sync = $enter.json.roomSync
    Row 'enter' 'F_Reprieve01, both seated' 'trio enter F_Combat01' "code=$($enter.code) roomSync=$($sync | ConvertTo-Json -Compress -Depth 3); barrier wait=$($wait.code) $($wait.json.value)" ($enter.code -eq 0 -and $wait.code -eq 0)
    $guests = Trio @('wait', 'guests=F_Combat01', '--timeout', '60')
    Row 'guests follow' 'server in F_Combat01' 'trio wait guests=F_Combat01' "code=$($guests.code) $($guests.json.value) ms=$($guests.json.ms)" ($guests.code -eq 0)

    $clear = Trio @('env', 'clear')
    Row 'env clear' 'F_Combat01 encounter running' 'trio env clear' "cleared=$($clear.json.cleared) killAll=$($clear.json.killAll) ms=$($clear.json.ms) room=$($clear.json.room)" ($clear.json.cleared -eq $true)
    $iso = Trio @('isolation')
    $bad = @('guest1', 'guest2' | ForEach-Object { $d = $iso.json.$_.sinceReset; if ($d -and ($d.gatePersist -or $d.gatePlatform)) { $_ } })
    Row 'isolation' 'after the actions' 'trio isolation' "guest1=$($iso.json.guest1.sinceReset | ConvertTo-Json -Compress) guest2=$($iso.json.guest2.sinceReset | ConvertTo-Json -Compress) foreign=$($iso.json.guest1.viewLocalForeign)/$($iso.json.guest2.viewLocalForeign)" (!$bad.Count)
} finally {
    $stop = Trio @('record', 'stop')
    $stop.text | Set-Content "$Out\record-stop.json" -Encoding utf8
    Row 'record stop' '-' 'trio record stop' "file=$($stop.json.file) duration=$($stop.json.duration) notBlack=$($stop.json.notBlack)" ([bool]$stop.json.file)
    [ordered]@{ set = $set; label = $Label; began = $began.ToString('o'); ended = [DateTime]::UtcNow.ToString('o'); video = $stop.json.file; rows = $rows } |
        ConvertTo-Json -Depth 5 | Set-Content "$Out\readbacks.json" -Encoding utf8
}
if (@($rows | Where-Object { !$_.ok }).Count) { exit 1 }
