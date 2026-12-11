function Assert-FileReplacementBlocked {
    param ([Parameter(Mandatory = $true)][string] $LiteralPath)
    $attack = @'
$ErrorActionPreference = 'Stop'
$path = $env:EFLOW_LOCK_TEST_PATH
$replacement = $path + '.replacement'
$renamed = $path + '.renamed'
$backup = $path + '.backup'
try {
    foreach ($operation in @('write', 'replace', 'rename', 'delete')) {
        $blocked = $false
        try {
            switch ($operation) {
                'write' { [IO.File]::WriteAllText($path, 'unverified replacement') }
                'replace' {
                    [IO.File]::WriteAllText($replacement, 'unverified replacement')
                    [IO.File]::Replace($replacement, $path, $backup)
                }
                'rename' { [IO.File]::Move($path, $renamed) }
                'delete' { [IO.File]::Delete($path) }
            }
        } catch [IO.IOException] {
            $code = $_.Exception.HResult -band 0xffff
            if ($code -notin @(32, 33)) { throw }
            $blocked = $true
        }
        if (-not $blocked) { throw "Concurrent $operation was not blocked by a sharing lock." }
    }
} finally {
    foreach ($file in @($replacement, $renamed, $backup)) {
        if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
    }
}
'@
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($attack))
    $start.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + $encoded
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.EnvironmentVariables['EFLOW_LOCK_TEST_PATH'] = $LiteralPath
    $process = [Diagnostics.Process]::Start($start)
    try {
        $output = $process.StandardOutput.ReadToEnd()
        $errorOutput = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "Replacement adversary failed: $output $errorOutput" }
    } finally { $process.Dispose() }
}
