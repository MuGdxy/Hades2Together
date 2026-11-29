# Private, single-client transport over inherited standard streams.
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$entry = Join-Path (Split-Path $PSScriptRoot -Parent) 'h2t.ps1'

while ($null -ne ($line = [Console]::ReadLine())) {
    try {
        [string[]]$words = ConvertFrom-Json -InputObject $line -ErrorAction Stop
        if ($words[0] -cne 'stage' -or -not (
            ($words.Count -eq 3 -and $words[1] -ceq 'status') -or
            ($words.Count -eq 7 -and $words[1] -ceq 'env' -and $words[3] -cin @('campaign', 'guardian')) -or
            ($words.Count -eq 5 -and $words[1] -ceq 'env' -and $words[3] -ceq 'kill-player' -and
                $words[4] -cmatch '\A[0-9a-f]{32}\z')
        )) { throw 'The campaign dispatcher accepts only its stage status and scoped env calls.' }

        # Use the ordinary CLI, including its stage/owner checks and JSON
        # serialization. Its exit returns from the nested script invocation.
        $output = @(& $entry -Command $words 2>&1)
        $code = $LASTEXITCODE
        $errors = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        $reply = @{
            returncode = $code
            stdout = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join [Environment]::NewLine
            stderr = $errors | Out-String
        }
    } catch {
        $reply = @{ returncode = 2; stdout = ''; stderr = $_.Exception.Message }
    }
    [Console]::WriteLine((ConvertTo-Json -InputObject $reply -Compress))
}
