$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
. (Join-Path $PSScriptRoot 'Assert-FileReplacementBlocked.ps1')
$root = Split-Path $PSScriptRoot -Parent
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root 'eflowremotedeploy\eflowRemoteDeploy.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0] }
$function = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-ErdVerifiedDeployment' }, $false)
. ([scriptblock]::Create($function.Extent.Text))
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
function Invoke-WebRequest($Uri, $OutFile) {
    Assert-True ($Uri -eq 'https://raw.githubusercontent.com/Azure/iotedge-eflow/78cb714c7545e0e8faf16da7546145a3efc1c07f/eflowautodeploy/eflowAutoDeploy.ps1') 'Download must use the reviewed immutable revision.'
    $script:currentDownload = $OutFile
    [IO.File]::WriteAllText($OutFile, '$script:executed = $true; $script:fixtureRoot = $PSScriptRoot; $script:fixturePath = $PSCommandPath; function Start-EadWorkflow($config) { $script:workflowCalls++; Assert-FileReplacementBlocked -LiteralPath $script:fixturePath; if ($script:workflowFails) { throw ''Mock workflow failure.'' }; return $config -eq ''test.json'' }')
    if ($script:downloadFails) { throw 'Mock interrupted download.' }
}
function Get-FileHash($LiteralPath, $Algorithm) {
    Assert-True (Test-Path -LiteralPath $LiteralPath) 'Digest must inspect the downloaded script.'
    Assert-True ($Algorithm -eq 'SHA256') 'Unexpected hash algorithm.'
    return [pscustomobject]@{ Hash = $script:verifiedHash }
}
function Set-ExecutionPolicy {
    Assert-FileReplacementBlocked -LiteralPath $script:currentDownload
    $script:policyCalls++
}
$path = Join-Path $PSScriptRoot ('.remote-script-' + [guid]::NewGuid() + '.ps1')
try {
    $ProgressPreference = 'SilentlyContinue'
    Assert-True (Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json') 'Verified script must execute its workflow.'
    Assert-True ($script:executed -and $script:workflowCalls -eq 1) 'Expected the verified fixture to be dot-sourced and invoked.'
    Assert-True ($script:fixtureRoot -ceq $PSScriptRoot -and $script:fixturePath -ceq $path) 'File-backed PSScriptRoot/PSCommandPath semantics must be preserved.'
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
    Assert-True (-not (Test-Path -LiteralPath $path)) 'Workflow failure must release the lock and remove the script.'
    $script:executed = $false
    Remove-Item Function:\Get-FileHash
    $script:downloadFails = $false
    Assert-Throws { Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json' }
    Assert-True (-not $script:executed -and $script:workflowCalls -eq 2) 'Real SHA256 of modified script bytes must prevent execution.'
    Write-Host 'PASS: immutable script digest, cross-process replacement denial before dot-source and throughout workflow, file-backed script semantics and cleanup (mocked network/hash/policy; real file locks and fixture execution).'
} finally {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}
