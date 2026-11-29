$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../tools/stage-control.ps1"

if (!(Test-InputAxis '-1') -or !(Test-InputAxis '0.5') -or
    (Test-InputAxis '1.1') -or (Test-InputAxis 'NaN')) { throw 'Stage input axis validation changed' }

$world = Get-StageFields 'guardianWorld=1 wave=none reason=no_live_target night=1 generation=1 map=F_Boss01'
if ($world.reason -cne 'no_live_target' -or $world.generation -cne '1' -or $world.map -cne 'F_Boss01') {
    throw ('Guardian world lost structured fields: ' + ($world | ConvertTo-Json -Compress))
}
$ack = Get-StageFields 'guardianAck=opening-01 kind=advance reason=stock_dialogue_advanced state=completed token=c1'
if ($ack.reason -cne 'stock_dialogue_advanced' -or $ack.state -cne 'completed' -or $ack.token -cne 'c1') {
    throw ('Guardian receipt lost structured fields: ' + ($ack | ConvertTo-Json -Compress))
}
$seat = Get-StageFields 'stageSeat=2 actor=none reason=waiting for a clear room spawn point'
if ($seat.reason -cne 'waiting for a clear room spawn point') { throw 'Free-form seat reason changed' }
Write-Output 'Guardian world and receipt fields and the free-form seat reason survived parsing.'
