$ErrorActionPreference = 'Stop'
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
    try { & $action | Out-Null } catch { $threw = $true }
    Assert-True $threw 'Expected download/integrity failure.'
}
$script:verifiedHash = 'D378B5210892FF25DDCACEBF707C5CD2754F3053CAB5A37771E5981C1ABAE62E'
$script:downloadFails = $false
$script:executed = $false
$script:policyCalls = 0
$script:workflowCalls = 0
function Invoke-WebRequest($Uri, $OutFile) {
    Assert-True ($Uri -eq 'https://raw.githubusercontent.com/Azure/iotedge-eflow/c7b2891ca3221f480945630ac94fac854546d8e3/eflowautodeploy/eflowAutoDeploy.ps1') 'Download must use the reviewed immutable revision.'
    [IO.File]::WriteAllText($OutFile, '$script:executed = $true; function Start-EadWorkflow($config) { $script:workflowCalls++; return $config -eq ''test.json'' }')
    if ($script:downloadFails) { throw 'Mock interrupted download.' }
}
function Get-FileHash($LiteralPath, $Algorithm) {
    Assert-True (Test-Path -LiteralPath $LiteralPath) 'Digest must inspect the downloaded script.'
    Assert-True ($Algorithm -eq 'SHA256') 'Unexpected hash algorithm.'
    return [pscustomobject]@{ Hash = $script:verifiedHash }
}
function Set-ExecutionPolicy { $script:policyCalls++ }
$path = Join-Path $PSScriptRoot ('.remote-script-' + [guid]::NewGuid() + '.ps1')
try {
    $ProgressPreference = 'SilentlyContinue'
    Assert-True (Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json') 'Verified script must execute its workflow.'
    Assert-True ($script:executed -and $script:workflowCalls -eq 1) 'Expected the verified fixture to be dot-sourced and invoked.'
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
    Remove-Item Function:\Get-FileHash
    $script:downloadFails = $false
    Assert-Throws { Invoke-ErdVerifiedDeployment -ScriptFile $path -JsonFile 'test.json' }
    Assert-True (-not $script:executed -and $script:workflowCalls -eq 1) 'Real SHA256 of modified script bytes must prevent execution.'
    Write-Host 'PASS: immutable script URL, verified-only dot-source/workflow, cleanup and failure gating (mocked network/hash/policy; real fixture execution).'
} finally {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}
