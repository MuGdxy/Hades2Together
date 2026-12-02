# Test-only backend for `h2t.ps1 view` (docs/guest-view.md): the guest view
# tools that need no running package. Dot-source this file; Invoke-ViewAction
# returns objects.
#
#   view synth <out> [options]                      a synthetic §9 trace (trace.py synth)
#   view check <trace> <view-status.txt>            a guest's puppets against a trace
#   view check own <view-status.txt>                own-seat assertions only
#
# The commands that drove the guest of the two-instance dual package (replay,
# stop, status, capture, input, script, anim) went with that topology (P3,
# D060-5; D062-2). On the resident trio use `trio input`, the guests'
# view-status.txt files under the trio root, and `view check ... <file>`.

function Get-ViewPython { return (Get-Command python.exe -ErrorAction Stop).Source }

function Invoke-ViewAction([string[]]$Words) {
    $op = if ($Words.Count) { $Words[0] } else { 'help' }
    $python = { param([string[]]$ArgList) & (Get-ViewPython) "$PSScriptRoot/trace.py" @ArgList }
    switch -CaseSensitive ($op) {
        'synth' {
            if ($Words.Count -lt 2) { throw 'Use view synth <out> [--scenario main|static|clips] [--origin X,Y] [--door-id N] ...' }
            $out = & $python @($Words)  # trace.py synth <out> [options]
            if ($LASTEXITCODE) { throw "synth failed: $out" }
            return ($out | ConvertFrom-Json)
        }
        'check' {
            if ($Words.Count -ne 3) { throw 'Use view check <trace>|own <view-status.txt>.' }
            $status = (Resolve-Path -LiteralPath $Words[2]).Path
            if ($Words[1] -ceq 'own') {
                # Own seat only (no trace): steady-state position and HUD (client/own_seat.lua).
                $out = & $python @('own', $status)
            } else {
                $out = & $python @('check', $Words[1], $status)
            }
            return ($out -join "`n" | ConvertFrom-Json)
        }
        default {
            return [ordered]@{ usage = 'view synth <out> [options] | check <trace>|own <view-status.txt>' }
        }
    }
}
