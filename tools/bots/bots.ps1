# Test-only backend for `h2t.ps1 bots` and the control page bots panel
# (docs/bots.md). Dot-source this file; Invoke-BotsAction returns the parsed
# JSON of tools/bots/bots.py (start | status | stop).

function Invoke-BotsAction([string[]]$Words) {
    $python = (Get-Command python.exe -ErrorAction Stop).Source
    $op = if ($Words.Count -ge 1) { $Words[0] } else { '' }
    $arguments = @()
    if ($op -ceq 'start') {
        $seats = '1,2'; $seconds = '120'; $aim = 'off'; $skew = '0'; $gate = $true
        for ($i = 1; $i -lt $Words.Count; $i++) {
            if ($Words[$i] -ceq '--seats' -and $i + 1 -lt $Words.Count) { $seats = ($Words[++$i] -replace '[\s,]+', ',').Trim(',') }  # PowerShell passes an unquoted 1,2 as the array "1 2"
            elseif ($Words[$i] -ceq '--seconds' -and $i + 1 -lt $Words.Count) { $seconds = $Words[++$i] }
            elseif ($Words[$i] -ceq '--mouse' -and $i + 1 -lt $Words.Count -and $Words[$i + 1] -cin 'off', 'keep') { $i++ }  # ignored (D044)
            elseif ($Words[$i] -ceq '--aim' -and $i + 1 -lt $Words.Count -and $Words[$i + 1] -cin 'off', 'target') { $aim = $Words[++$i] }
            elseif ($Words[$i] -ceq '--skew' -and $i + 1 -lt $Words.Count -and $Words[$i + 1] -cmatch '\A-?[0-9]{1,3}(\.[0-9]+)?\z') { $skew = $Words[++$i] }
            elseif ($Words[$i] -ceq '--no-aim-gate') { $gate = $false }
            else { throw 'usage: h2t.ps1 bots start [--seats 1,2] [--seconds N] [--aim off|target] [--skew D] [--no-aim-gate]' }
        }
        if ($seats -cnotmatch '\A[12](,[12])?\z') { throw 'seats must be 1, 2 or 1,2.' }
        if ($seconds -cnotmatch '\A[1-9][0-9]{0,3}\z' -or [int]$seconds -gt 1200) { throw 'seconds must be 1-1200.' }
        $arguments = @('start', '--seats', $seats, '--seconds', $seconds, '--aim', $aim, '--skew', $skew)
        if (!$gate) { $arguments += '--no-aim-gate' }
    } elseif ($op -cin 'status', 'stop' -and $Words.Count -eq 1) {
        $arguments = @($op)
    } else {
        throw 'usage: h2t.ps1 bots start [--seats 1,2] [--seconds N] [--aim off|target] [--skew D] [--no-aim-gate] | status | stop'
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = & $python "$PSScriptRoot/bots.py" @arguments 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    $text = ($lines | Out-String).Trim()
    if ($code -ne 0) { throw $text }
    return ($text | ConvertFrom-Json)
}
