# Shared helpers of the live scripts (p2-live.ps1, trio/live-down.ps1, ...): the
# transcript, trio calls with their JSON replies, readbacks and the claim.
# Dot-source after setting $Repo, $Out and $Label.
$log = Join-Path $Out 'live.md'
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText($log, "# $Label $(Get-Date -Format s)`n", $utf8)
function Note([string]$Text) { [IO.File]::AppendAllText($log, "$Text`n", $utf8); Write-Host $Text }

function Trio([string[]]$Words) {
    # A failing trio command writes its error (Write-Error): keep it in the log.
    $ErrorActionPreference = 'Continue'
    $text = (& "$Repo\tools\h2t.ps1" trio @Words 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if (!$code -and $text -cmatch 'WriteErrorException') { $code = 1 }
    Note ("``trio $($Words -join ' ')``  exit=$code`n``````json`n$($text.Trim())`n``````")
    if ($code) { throw "trio $($Words -join ' ') failed: $text" }
    try { return $text | ConvertFrom-Json } catch { return $text }
}
function Rows($Reply) { return @($Reply.rows) + @($Reply.reply) | Where-Object { $_ } }
function Field([string]$Line, [string]$Key) { if ($Line -cmatch "(?:\A|\s)$Key=(\S+)") { return $Matches[1] } }
function Fail([string]$Why) { Note "**FAIL** $Why"; $script:failures += $Why }
$script:failures = @()

# Integrity and the two heroes' HP, mana, traits and weapons (seatctx integrity).
function Heroes([string]$Tag) {
    $r = Trio @('seatctx', 'integrity')
    $rows = Rows $r
    $run = @($rows | Where-Object { $_ -cmatch '\Arun ' })[0]
    # Seat 1 holds the retail player unit (the stock seat; no host seat since P3).
    $primary = @($rows | Where-Object { $_ -cmatch '\Astock seat1 ' })[0]
    $seat2 = @($rows | Where-Object { $_ -cmatch '\Aseat2 ' })[0]
    $keys = @($rows | Where-Object { $_ -cmatch '\Akeys ' })[0]
    Note "readback $Tag`: $run | primary: $primary | seat2: $seat2 | $keys"
    return [ordered]@{ run = $run; primary = $primary; seat2 = $seat2; keys = $keys; rows = $rows }
}
function Status([string]$Tag) {
    $r = Trio @('seatctx', 'status')
    Note "status $Tag`: $((Rows $r) -join ' | ')"
    return (Rows $r) -join "`n"
}
# The reward on the floor, take it for a seat, wait for its menu, choose by preference.
function Claim([int]$Seat, [string[]]$Prefer, [string[]]$Avoid) {
    $id = (Trio @('wait', 'reward', '--timeout', '30')).value
    $null = Trio @('reward', 'take', "$Seat", "$id")
    # Pre-state "this god was met in this run" (trio met): no pickup dialogue, the menu opens at once.
    $null = Trio @('wait', 'menu', "$Seat", '--timeout', '5')
    $list = Trio @('reward', 'list', "$Seat")
    $offered = @((Rows $list) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })
    $pick = @($Prefer | Where-Object { $offered -ccontains $_ })[0]
    if (!$pick) { $pick = @($offered | Where-Object { $Avoid -cnotcontains $_ })[0] }
    if (!$pick) { $pick = $offered[0] }
    Note "seat $Seat offered: $($offered -join ',') -> choose $pick"
    $null = Trio @('reward', 'choose', "$Seat", $pick)
    return $pick
}

