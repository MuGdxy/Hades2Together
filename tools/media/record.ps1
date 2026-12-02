# Test-only backend for `h2t.ps1 record` (docs/media.md): OBS recording of the
# Hades II windows through obs-websocket v5 (tools/media/obs.py). Recording
# starts with `trio record start <label>` (tools/trio/trio.ps1, layout trio);
# this file gives stop | status | probe. Dot-source this file;
# Invoke-RecordAction returns objects.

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
        'stop' { return Invoke-RecordPython @('stop', '--state', $state) }
        'status' { return Invoke-RecordPython @('status', '--state', $state) }
        'probe' {
            if ($Words.Count -ne 2) { throw 'Use record probe <video>.' }
            return Invoke-RecordPython @('probe', (Resolve-Path -LiteralPath $Words[1]).Path)
        }
        default {
            return [ordered]@{ usage = 'record stop | status | probe <video> (start: trio record start <label>)' }
        }
    }
}
