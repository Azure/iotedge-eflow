$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
$root = Split-Path $PSScriptRoot -Parent
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root 'eflowremotedeploy\eflowRemoteDeploy.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0] }
foreach ($function in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}
$realDigest = ${function:Get-ErdScriptSha256}
function Assert-True($condition, $message) { if (-not $condition) { throw $message } }
function Assert-Throws([scriptblock]$action) {
    $threw = $false
    try { & $action | Out-Null } catch { $threw = $true; $script:lastExpectedError = $_.Exception.Message }
    Assert-True $threw 'Expected download/integrity failure.'
}
$script:verifiedHash = '05F2899A71EC2C916CFAFE084AF939EE39D0D5C1A73267685FE4A2E4713CAC66'
$script:downloadFails = $false
$script:executed = $false
$script:policyCalls = 0
$script:workflowCalls = 0
$script:workflowFails = $false
$script:currentDownload = $null
$script:unverifiedExecuted = $false
function Invoke-WebRequest($Uri, $OutFile) {
    Assert-True ($Uri -eq 'https://raw.githubusercontent.com/Azure/iotedge-eflow/78cb714c7545e0e8faf16da7546145a3efc1c07f/eflowautodeploy/eflowAutoDeploy.ps1') 'Download must use the reviewed immutable revision.'
    $script:currentDownload = $OutFile
    [IO.File]::WriteAllText($OutFile, '$script:executed = $true; $script:fixtureRoot = $PSScriptRoot; $script:fixturePath = $PSCommandPath; function Start-EadWorkflow($config) { $script:workflowCalls++; $script:workflowRoot = $PSScriptRoot; $script:workflowPath = $PSCommandPath; if ($script:workflowFails) { throw ''Mock workflow failure.'' }; return $config -eq ''test.json'' }')
    if ($script:downloadFails) { throw 'Mock interrupted download.' }
}
function Get-ErdScriptSha256([byte[]]$Bytes) {
    Assert-True ([Text.Encoding]::UTF8.GetString($Bytes).StartsWith('$script:executed = $true;')) 'Digest must inspect the original downloaded bytes.'
    return $script:verifiedHash
}
function Set-ExecutionPolicy {
    # Replace the on-disk script in a separate process after digest verification.
    $attack = '[IO.File]::WriteAllText($env:EFLOW_REPLACEMENT_PATH, ''$script:unverifiedExecuted = $true; throw "Unverified script ran."'')'
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $start.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($attack))
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.EnvironmentVariables['EFLOW_REPLACEMENT_PATH'] = $script:currentDownload
    $process = [Diagnostics.Process]::Start($start)
    try {
        $output = $process.StandardOutput.ReadToEnd()
        $errorOutput = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        Assert-True ($process.ExitCode -eq 0) "Replacement adversary failed: $output $errorOutput"
    } finally { $process.Dispose() }
    Assert-True ([IO.File]::ReadAllText($script:currentDownload).StartsWith('$script:unverifiedExecuted')) 'Adversary did not replace the staged file.'
    $script:policyCalls++
}
$path = Join-Path $PSScriptRoot ('.remote-script-' + [guid]::NewGuid() + '.ps1')
try {
    $ProgressPreference = 'SilentlyContinue'
    Assert-True (Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json') 'Verified script must execute its workflow.'
    Assert-True ($script:executed -and $script:workflowCalls -eq 1) 'Expected the verified fixture to be dot-sourced and invoked.'
    Assert-True ($script:fixtureRoot -ceq $PSScriptRoot -and $script:fixturePath -ceq $path) 'File-backed PSScriptRoot/PSCommandPath semantics must be preserved.'
    Assert-True ($script:workflowRoot -ceq $PSScriptRoot -and $script:workflowPath -ceq $path) 'Defined functions must retain their script-relative path semantics.'
    Assert-True (-not $script:unverifiedExecuted) 'Replacement script must not execute.'
    Assert-True (-not (Test-Path -LiteralPath $path)) 'Successful script download was not removed.'
    $script:executed = $false
    $script:verifiedHash = '0' * 64
    Assert-Throws { Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json' }
    Assert-True (-not $script:executed -and $script:workflowCalls -eq 1 -and $script:policyCalls -eq 1) 'Digest mismatch reached execution or policy change.'
    Assert-True (-not (Test-Path -LiteralPath $path)) 'Mismatched script was not removed.'
    $script:downloadFails = $true
    Assert-Throws { Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json' }
    Assert-True (-not $script:executed -and $script:workflowCalls -eq 1) 'A partial download must not execute.'
    Assert-True (-not (Test-Path -LiteralPath $path)) 'Partial script was not removed.'
    Assert-True ($ProgressPreference -eq 'SilentlyContinue') 'Progress preference was not preserved.'
    $script:downloadFails = $false
    $script:verifiedHash = '05F2899A71EC2C916CFAFE084AF939EE39D0D5C1A73267685FE4A2E4713CAC66'
    $script:workflowFails = $true
    Assert-Throws { Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json' }
    Assert-True ($script:lastExpectedError -eq 'Mock workflow failure.') "Expected workflow failure, got: $script:lastExpectedError"
    Assert-True (-not (Test-Path -LiteralPath $path)) 'Workflow failure must remove the staged script.'
    $script:executed = $false
    Set-Item Function:\Get-ErdScriptSha256 -Value $realDigest
    Assert-True ((Get-ErdScriptSha256 -Bytes ([Text.Encoding]::UTF8.GetBytes('abc'))) -ceq 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD') 'Real SHA256 implementation is incorrect.'
    $script:downloadFails = $false
    Assert-Throws { Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json' }
    Assert-True (-not $script:executed -and $script:workflowCalls -eq 2) 'Real SHA256 of modified script bytes must prevent execution.'
    Assert-True (-not $script:unverifiedExecuted) 'No replaced file may execute.'
    Write-Host 'PASS: immutable script digest, verified in-memory bytes survive cross-process staged-file replacement, named script/function path semantics and cleanup (mocked network/digest/policy; real adversary and fixture execution).'
} finally {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}
