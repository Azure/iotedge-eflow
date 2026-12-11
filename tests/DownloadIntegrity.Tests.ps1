$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
. (Join-Path $PSScriptRoot 'Assert-FileReplacementBlocked.ps1')
$root = Split-Path $PSScriptRoot -Parent
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root 'eflowautodeploy\eflowAutoDeploy.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0] }
# Load production functions without running host discovery or deployment at script scope.
foreach ($function in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}
function Assert-True($condition, $message) { if (-not $condition) { throw $message } }
function Assert-Throws([scriptblock] $action) {
    $threw = $false
    try { & $action | Out-Null } catch { $threw = $true }
    Assert-True $threw 'Expected a terminating integrity error.'
}

$work = Join-Path $PSScriptRoot ('.download-tests-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
$eflowProducts = @{ 'Azure IoT Edge LTS' = 'https://example.invalid/eflow.msi' }
$eadSession = @{ EFLOW = @{ Version = $null }; UserConfig = $null }
$script:launches = 0
$script:downloads = 0
$script:status = 'Valid'
$script:publisher = 'Microsoft Corporation'
$script:missingCertificate = $false
$script:downloadFails = $false
$script:launchFails = $false
$script:verifiedInstaller = $null
function Test-EadUserConfigInstall { return $true }
function Invoke-WebRequest($Uri, $OutFile) {
    $script:downloads++
    [IO.File]::WriteAllText($OutFile, 'mock MSI bytes')
    if ($script:downloadFails) { throw 'Mock interrupted download.' }
}
function Get-AuthenticodeSignature($LiteralPath) {
    Assert-True (Test-Path -LiteralPath $LiteralPath) 'Verification must inspect the downloaded file.'
    $script:verifiedInstaller = $LiteralPath
    Assert-FileReplacementBlocked -LiteralPath $LiteralPath
    $certificate = New-Object PSObject
    $certificate | Add-Member ScriptMethod GetNameInfo { param($type, $issuer) return $script:publisher }
    if ($script:missingCertificate) { $certificate = $null }
    return [pscustomobject]@{ Status = $script:status; SignerCertificate = $certificate }
}
function Start-Process($FilePath, [switch]$Wait, $ArgumentList) {
    Assert-True ($FilePath -eq 'msiexec.exe' -and $Wait) 'Installer must run synchronously.'
    Assert-True ($script:status -eq 'Valid' -and $script:publisher -ceq 'Microsoft Corporation') 'An untrusted MSI reached installation.'
    Assert-True ($ArgumentList.StartsWith('/I "' + $script:verifiedInstaller + '" /qn')) 'The installer must consume the exact verified GUID path.'
    Assert-FileReplacementBlocked -LiteralPath $script:verifiedInstaller
    Assert-True ([IO.File]::ReadAllText($script:verifiedInstaller) -ceq 'mock MSI bytes') 'Verified MSI bytes changed before installation.'
    $script:launches++
    if ($script:launchFails) { throw 'Mock installer launch failure.' }
}
Push-Location $work
try {
    $unlocked = Join-Path $work 'unlocked.msi'
    [IO.File]::WriteAllText($unlocked, 'unlocked fixture')
    Assert-Throws { Assert-FileReplacementBlocked -LiteralPath $unlocked }
    Remove-Item -LiteralPath $unlocked
    $eadSession.UserConfig = [pscustomobject]@{ eflowProduct = 'Azure IoT Edge LTS' }
    $ProgressPreference = 'SilentlyContinue'
    Assert-True (Invoke-EadEflowInstall) 'Valid Microsoft package should install.'
    Assert-True ($script:launches -eq 1) 'Expected exactly one mocked installation.'
    Assert-True ($ProgressPreference -eq 'SilentlyContinue') 'Progress preference was not preserved.'
    foreach ($status in @('NotSigned', 'HashMismatch', 'NotTrusted', 'UnknownError')) {
        $script:status = $status
        Assert-Throws { Invoke-EadEflowInstall }
    }
    $script:status = 'Valid'
    $script:publisher = 'Another trusted publisher'
    Assert-Throws { Invoke-EadEflowInstall }
    $script:publisher = 'Microsoft Corporation'
    $script:missingCertificate = $true
    Assert-Throws { Invoke-EadEflowInstall }
    $script:missingCertificate = $false
    Assert-True ($script:launches -eq 1) 'Untrusted packages must never launch.'

    $eadSession.UserConfig | Add-Member NoteProperty eflowProductUrl 'https://example.invalid/custom.msi'
    $before = $script:downloads
    Assert-Throws { Invoke-EadEflowInstall }
    Assert-True ($script:downloads -eq $before) 'Custom downloads need a digest before network access.'
    $eadSession.UserConfig | Add-Member NoteProperty eflowProductSha256 ('0' * 64)
    Assert-Throws { Invoke-EadEflowInstall }
    Assert-True ($script:launches -eq 1) 'Digest mismatch must prevent installation.'
    $bytes = [Text.Encoding]::UTF8.GetBytes('mock MSI bytes')
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $eadSession.UserConfig.eflowProductSha256 = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '') } finally { $sha.Dispose() }
    Assert-True (Invoke-EadEflowInstall) 'Custom Microsoft package with independently supplied digest should install.'
    $eadSession.UserConfig.eflowProductUrl = 'http://example.invalid/custom.msi'
    $before = $script:downloads
    Assert-Throws { Invoke-EadEflowInstall }
    Assert-True ($script:downloads -eq $before) 'HTTP must fail before downloading.'
    $eadSession.UserConfig.eflowProductUrl = 'https://example.invalid/custom.msi'
    $script:downloadFails = $true
    Assert-Throws { Invoke-EadEflowInstall }
    Assert-True ($script:launches -eq 2) 'Failed downloads must not launch.'
    $script:downloadFails = $false
    $script:launchFails = $true
    Assert-Throws { Invoke-EadEflowInstall }
    Assert-True (@(Get-ChildItem -LiteralPath $work).Count -eq 0) 'Downloaded files must be removed after success and failure.'
    Write-Host 'PASS: installer integrity, verified GUID argument, cross-process replacement denial through synchronous launch, and cleanup (mocked network/signature/installer; real Windows file locks).'
} finally {
    Pop-Location
    Remove-Item -LiteralPath $work -Recurse -Force
}
