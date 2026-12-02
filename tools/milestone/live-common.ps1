# Shared helpers of the milestone live scripts (live-s0.ps1, equivalence.ps1):
# a transcript of every trio call with its JSON reply, and readback rows in
# the "pre-state -> action -> post-state" form (D035) for the video page
# (publish.py --readbacks). Dot-source after setting $Repo and $Out.
$script:log = Join-Path $Out 'live.md'
$script:rows = New-Object Collections.Generic.List[object]
$script:failures = @()
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText($script:log, "# $(Split-Path $Out -Leaf) $(Get-Date -Format s)`n", $utf8)

function Note([string]$Text) { [IO.File]::AppendAllText($script:log, "$Text`n", $utf8); Write-Host $Text }

function Trio([string[]]$Words, [switch]$Soft) {
    $ErrorActionPreference = 'Continue'
    $text = (& "$Repo\tools\h2t.ps1" trio @Words 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if (!$code -and $text -cmatch 'WriteErrorException') { $code = 1 }
    Note ("``trio $($Words -join ' ')``  exit=$code`n``````json`n$($text.Trim())`n``````")
    if ($code -and !$Soft) { throw "trio $($Words -join ' ') failed: $text" }
    if ($code) { return $null }
    try { return $text | ConvertFrom-Json } catch { return $text }
}

# Server state values (trio state get) as a hashtable path -> text.
function Read-State([string[]]$Paths) {
    $r = Trio (@('state', 'get') + $Paths)
    $out = [ordered]@{}
    foreach ($p in $r.values.PSObject.Properties) { $out[$p.Name] = [string]$p.Value }
    return $out
}

# Both guests: seat, room, view instance, alignment, isolation counters since the last reset (D040).
function Guests {
    $fp = Trio @('fingerprint')
    $iso = Trio @('isolation')
    $out = [ordered]@{}
    foreach ($g in 'guest1', 'guest2') {
        $f = $fp.$g
        $d = $iso.$g.sinceReset
        $out[$g] = "seat=$($f.seat) room=$($f.localRoom)/$($f.viewRoom) inst=$($f.viewInst)/$($f.alignedInst) " +
            "persist+$($d.gatePersist) platform+$($d.gatePlatform) foreign=$($iso.$g.viewLocalForeign)"
    }
    $out.server = "room=$($fp.server.room) encounter=$($fp.server.encounter) done=$($fp.server.encounterDone) rewards=$($fp.server.rewards) " +
        "exitsUnlocked=$($fp.server.exitsUnlocked) seats=$($fp.server.seats) depth=$($fp.server.depth) history=$($fp.server.history)"
    return $out
}

function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Note "ok   $What" } else { Note "**FAIL** $What"; $script:failures += $What }
    return $Condition
}

# One readback row for the page: edge, pre-state, action, post-state, verdict.
function Row([string]$Edge, [string]$Pre, [string]$Action, [string]$Post, [bool]$Ok) {
    $script:rows.Add([ordered]@{ edge = $Edge; pre = $Pre; action = $Action; post = $Post; ok = $Ok })
    Note "row $Edge ok=$Ok | pre: $Pre | action: $Action | post: $Post"
}

function Save-Rows {
    [IO.File]::WriteAllText((Join-Path $Out 'readbacks.json'), (ConvertTo-Json -InputObject $script:rows.ToArray() -Depth 5), $utf8)
}
