# p1 live run (test-only): seat context off, then on (switched with seatctx +
# dual reset), each a recorded F_Combat01 fight with bots + dual hurt.
#   powershell -File tools/seatctx/live.ps1 -Repo <checkout> -Out <dir> -Setup <Hades2Together-Setup.exe>
# Uses its own dual package root (%USERPROFILE%\Hades2Together\dual-p1) and
# stops it at the end. Runs 1-4 of P1 used the earlier fixed-wait copy; this
# copy advances on state (D053: Wait-For polls with timeouts) and has not been
# run yet. Once trio is delivered, live readbacks go through `trio run`.
param([string]$Repo, [string]$Out, [string]$Setup, [int]$Bots = 30)
$ErrorActionPreference = 'Stop'
$env:H2T_DUAL_ROOT = "$env:USERPROFILE\Hades2Together\dual-p1"
New-Item -ItemType Directory -Force $Out | Out-Null
$h2t = "$Repo\tools\h2t.ps1"
$phases = "$Out\phases.txt"
function Log([string]$t) { $line = "{0:HH:mm:ss.fff} {1}" -f (Get-Date), $t; Write-Output $line; [IO.File]::AppendAllText($phases, "$line`n") }
function H2T([string[]]$a) {
  Log ("h2t " + ($a -join ' '))
  $saved = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $r = & powershell -NoProfile -ExecutionPolicy Bypass -File $h2t @a 2>&1 | Out-String } finally { $ErrorActionPreference = $saved }
  Log ("exit=$LASTEXITCODE " + $r.Trim()); return $r
}
function Record([string]$label) {
  for ($i = 0; $i -lt 4; $i++) {
    H2T @('record', 'start', $label, '--layout', 'dual') | Out-Null
    $st = H2T @('record', 'status')
    if ($st -match '"recording":\s+true') { return }
    $null = Wait-For 'obs ready' { (H2T @('record', 'status')) -match '"obsRunning":\s+true' } 15
  }
  throw "record start $label failed"
}
# D053: advance on state, never on a fixed wait. Polls $Check every 200 ms up to $Timeout s.
function Wait-For([string]$what, [scriptblock]$Check, [double]$Timeout = 20) {
  $t0 = Get-Date
  while (((Get-Date) - $t0).TotalSeconds -lt $Timeout) {
    if (& $Check) { Log ("ok {0} after {1:N1} s" -f $what, ((Get-Date) - $t0).TotalSeconds); return $true }
    Start-Sleep -Milliseconds 200
  }
  Log "TIMEOUT $what after $Timeout s"; return $false
}
function Fp { $p = Prof; $f = [ordered]@{}; $l = (Get-Content "$p\dual-fingerprint.txt" -ErrorAction SilentlyContinue) -join ' '
  foreach ($m in [regex]::Matches($l, '(\w+)=(\S+)')) { $f[$m.Groups[1].Value] = $m.Groups[2].Value }; return $f }
function Text([string]$name) { $p = Prof; return ((Get-Content "$p\$name" -ErrorAction SilentlyContinue) -join ' ') }
function Prof { $root = [IO.File]::ReadAllText("$env:H2T_DUAL_ROOT\current.txt").Trim(); return "$root\authority\profile\Hades2Together" }
function Probe([string]$line) {
  $p = Prof
  Log "probe> $line"
  $before = @(Get-Content "$p\dual-seatctx-status.txt" -ErrorAction SilentlyContinue).Count
  [IO.File]::AppendAllText("$p\dual-seatctx.txt", "$line`n")
  $null = Wait-For "probe $line" { @(Get-Content "$p\dual-seatctx-status.txt" -ErrorAction SilentlyContinue).Count -gt $before } 10
  if (Test-Path "$p\dual-seatctx-status.txt") { Log ("  " + ((Get-Content "$p\dual-seatctx-status.txt" -Tail 1) -join '')) }
}
function Beat([string]$label) {
  $p = Prof
  Log ("[$label] heartbeat " + ((Get-Content "$p\dual-heartbeat.txt" -ErrorAction SilentlyContinue) -join ' ') + " clockUtcMs=" + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
}
function State([string]$label) {
  $p = Prof
  foreach ($f in 'dual-seatctx-state.txt', 'dual-hits-state.txt', 'dual-hurt-status.txt', 'dual-fingerprint.txt') {
    if (Test-Path "$p\$f") { Log ("[$label] $f " + ((Get-Content "$p\$f") -join ' ')) }
  }
  H2T @('seatctx', 'status') | Out-Null
}
function Collect([string]$phase) {
  $p = Prof
  $dir = "$Out\$phase"; New-Item -ItemType Directory -Force $dir | Out-Null
  foreach ($f in 'dual-seatctx.tsv', 'dual-seatctx-state.txt', 'dual-seatctx-status.txt', 'dual-hits.tsv', 'dual-hits-state.txt', 'dual-hurt-status.txt', 'dual-fingerprint.txt', 'status.txt') {
    if (Test-Path "$p\$f") { Copy-Item "$p\$f" $dir -Force }
  }
  foreach ($f in 'dual-seatctx.tsv', 'dual-hits.tsv') { if (Test-Path "$p\$f") { Remove-Item "$p\$f" -Force } }
  H2T @('dual', 'fingerprint') | Set-Content -Encoding utf8 "$dir\fingerprint.json"
}
function Fight([string]$phase, [bool]$on) {
  Record "p1-$phase"
  try {
    H2T @('seatctx', 'clear') | Out-Null
    Probe 'clear'
    State "$phase-ready"
    State "$phase-start"
    foreach ($seat in 2, 1) {
      $prev = Text 'dual-hurt-status.txt'
      H2T @('dual', 'hurt', "$seat", '20') | Out-Null
      $null = Wait-For "hurt $seat" { (Text 'dual-hurt-status.txt') -ne $prev } 5
      # the invulnerability frame (1.3 s) ends: wait for the probe's iframe off of this seat
      $null = Wait-For "iframe $seat off" { (Text 'dual-seatctx-state.txt') -match "iframe:${seat}:off=" -or (Text 'dual-seatctx-state.txt') -notmatch "iframe:${seat}:on=" } 4
    }
    State "$phase-hurt"
    Probe 'grant 2 ZeusWeaponBoon Common'
    State "$phase-grant"
    Beat "$phase-bots-begin"
    H2T @('bots', 'start', '--seats', '1,2', '--seconds', "$Bots") | Out-Null
    # bots stop on their own when the room is cleared (reason=cleared) or at $Bots s.
    $null = Wait-For 'bots finished' { (H2T @('bots', 'status')) -match '"running":\s+false' } ($Bots + 15)
    Beat "$phase-bots-end"
    H2T @('bots', 'status') | Out-Null
    State "$phase-end"
  } finally {
    H2T @('record', 'stop') | Out-Null
  }
  Collect $phase
}

python "$Repo\tools\trace\isolation.py" snapshot "$Out\saved-before.json" before | Out-Null
Log "snapshot before done"
try {
  H2T @('dual', 'prepare', $Setup, 'guestview') | Out-Null
  H2T @('dual', 'start') | Out-Null
  H2T @('dual', 'reload') | Out-Null
  H2T @('dual', 'enter', 'F_Combat01') | Out-Null
  H2T @('dual', 'god', 'all', 'lock') | Out-Null
  $null = Wait-For 'combat room with enemies and seat 2' { $f = Fp; $f.room -eq 'F_Combat01' -and [int]$f.requiredKill -gt 0 -and $f.seats -eq '2' } 20
  H2T @('seatctx', 'off') | Out-Null
  Fight 'off' $false

  # Switch with the CLI and dual reset (no restart).
  H2T @('seatctx', 'on') | Out-Null
  H2T @('dual', 'reset') | Out-Null
  H2T @('dual', 'enter', 'F_Combat01') | Out-Null
  H2T @('dual', 'god', 'all', 'lock') | Out-Null
  $null = Wait-For 'combat room with enemies and seat 2' { $f = Fp; $f.room -eq 'F_Combat01' -and [int]$f.requiredKill -gt 0 -and $f.seats -eq '2' } 20
  $null = Wait-For 'seat 2 ready' { (Text 'status.txt') -match 'seatContextSeats host=1 seats=1:\d+,2:\d+ notReady=none' } 10
  Fight 'on' $true

  H2T @('seatctx', 'off') | Out-Null
  H2T @('dual', 'reset') | Out-Null
  H2T @('dual', 'status') | Out-Null
} finally {
  try {
    $root = [IO.File]::ReadAllText("$env:H2T_DUAL_ROOT\current.txt").Trim()
    Get-ChildItem -Recurse -Filter 'LogOutput.log' "$root\authority" -ErrorAction SilentlyContinue | Select-Object -First 1 | ForEach-Object { Copy-Item $_.FullName "$Out\authority-LogOutput.log" -Force }
    Get-ChildItem -Recurse -Filter 'LogOutput.log' "$root\guest" -ErrorAction SilentlyContinue | Select-Object -First 1 | ForEach-Object { Copy-Item $_.FullName "$Out\guest-LogOutput.log" -Force }
  } catch { Log "copy failed: $_" }
  try { H2T @('dual', 'stop') | Out-Null } catch { Log "dual stop failed: $_" }
  python "$Repo\tools\trace\isolation.py" snapshot "$Out\saved-after.json" after | Out-Null
  python "$Repo\tools\trace\isolation.py" compare "$Out\saved-before.json" "$Out\saved-after.json" > "$Out\saved-compare.json"
  Log "saved compare exit=$LASTEXITCODE"
}
