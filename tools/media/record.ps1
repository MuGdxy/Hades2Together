# Test-only backend for `h2t.ps1 record` (docs/media.md): OBS recording of the
# Hades II windows of the current dual package through obs-websocket v5
# (tools/media/obs.py). Dot-source this file; Invoke-RecordAction returns objects.
. "$PSScriptRoot/../dual/dual.ps1"

function Get-RecordStore {
    $path = if ($env:H2T_MEDIA_ROOT) { $env:H2T_MEDIA_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\media' }
    if ($path -notmatch '\A[A-Za-z]:[\\/]') { throw 'H2T_MEDIA_ROOT must be an absolute local directory.' }
    return [IO.Directory]::CreateDirectory($path).FullName
}

function Invoke-RecordPython([string[]]$ArgList) {
    $python = (Get-Command python.exe -ErrorAction Stop).Source
    $out = & $python "$PSScriptRoot/obs.py" @ArgList
    $result = ($out -join "`n") | ConvertFrom-Json
    if ($result.error) { throw $result.error }
    return $result
}

function Invoke-RecordAction([string[]]$Words) {
    $op = if ($Words.Count) { $Words[0] } else { 'help' }
    $state = Join-Path (Get-RecordStore) 'record-state.json'
    switch -CaseSensitive ($op) {
        'start' {
            $label = $null; $layout = 'dual'; $out = Join-Path (Get-RecordStore) 'recordings'
            for ($i = 1; $i -lt $Words.Count; $i++) {
                if ($Words[$i] -ceq '--layout' -and $i + 1 -lt $Words.Count) { $layout = $Words[++$i] }
                elseif ($Words[$i] -ceq '--dir' -and $i + 1 -lt $Words.Count) { $out = $Words[++$i] }
                elseif (!$label -and $Words[$i] -cnotmatch '\A--') { $label = $Words[$i] }
                else { throw "Unexpected argument: $($Words[$i])" }
            }
            if (!$label -or $label -cnotmatch '\A[A-Za-z0-9_-]{1,40}\z') { throw 'Use record start <label> [--layout dual|guest|authority] [--dir <dir>]; label is letters, digits, - or _.' }
            if ($layout -cnotin 'dual', 'guest', 'authority') { throw 'layout is dual, guest or authority.' }
            $info = Get-DualCurrent
            $argList = @('start', '--state', $state, '--label', $label, '--layout', $layout, '--out', $out)
            foreach ($name in $script:DualNames) {
                $process = Get-DualProcess $info $name
                if ($process) { $argList += @("--$name-pid", "$($process.Id)") }
            }
            return Invoke-RecordPython $argList
        }
        'stop' { return Invoke-RecordPython @('stop', '--state', $state) }
        'status' { return Invoke-RecordPython @('status', '--state', $state) }
        'probe' {
            if ($Words.Count -ne 2) { throw 'Use record probe <video>.' }
            return Invoke-RecordPython @('probe', (Resolve-Path -LiteralPath $Words[1]).Path)
        }
        default {
            return [ordered]@{ usage = 'record start <label> [--layout dual|guest|authority] [--dir <dir>] | stop | status | probe <video>' }
        }
    }
}
