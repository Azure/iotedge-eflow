$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
$root = Split-Path $PSScriptRoot -Parent
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root 'eflowautodeploy\eflowAutoDeploy.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0] }
# Do not execute script-scope host discovery or workflow.
foreach ($function in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}
function Assert-True($condition, $message) { if (-not $condition) { throw $message } }
function Assert-Throws([scriptblock]$action) {
    $threw = $false
    try { & $action | Out-Null } catch { $threw = $true }
    Assert-True $threw 'Expected invalid installation options to throw.'
}
$eflowProducts = @{ 'Azure IoT Edge LTS' = 'https://example.invalid/eflow.msi' }
$eadSession = @{ EFLOW = @{ Version = $null; Product = $null }; UserConfig = $null }
$script:downloads = 0
$script:launches = 0
$script:lastArguments = $null
$script:downloadPath = $null
$script:verifiedInstaller = $null
function Invoke-WebRequest($Uri, $OutFile) {
    $script:downloads++
    $script:downloadPath = $OutFile
    [IO.File]::WriteAllText($OutFile, 'argument-test MSI')
}
function Get-AuthenticodeSignature($LiteralPath) {
    $script:verifiedInstaller = $LiteralPath
    $certificate = New-Object PSObject
    $certificate | Add-Member ScriptMethod GetNameInfo { param($type, $issuer) return 'Microsoft Corporation' }
    return [pscustomobject]@{ Status = 'Valid'; SignerCertificate = $certificate }
}
function Start-Process($FilePath, [switch]$Wait, $ArgumentList) {
    Assert-True ($FilePath -eq 'msiexec.exe' -and $Wait) 'Unexpected process launch.'
    Assert-True ($ArgumentList.StartsWith('/I "' + $script:downloadPath + '" /qn')) 'MSI arguments must use the actual downloaded file.'
    if ($script:verifiedInstaller) {
        Assert-True ($script:verifiedInstaller -ceq $script:downloadPath) 'Download and verification paths differ.'
    }
    $script:lastArguments = $ArgumentList
    $script:launches++
}

$work = Join-Path $PSScriptRoot ('.argument-tests-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
Push-Location $work
try {
$packagePath = Join-Path $work ('AzureIoTEdge-' + [guid]::NewGuid() + '.msi')
$eadSession.UserConfig = '{"eflowProduct":"Azure IoT Edge LTS","installOptions":{"installPath":"C:\\Program Files\\EFLOW","vhdxPath":"D:\\EFLOW Data\\"}}' | ConvertFrom-Json
Assert-True (Test-EadUserConfigInstall) 'Real JSON object configuration must validate.'
Assert-True (Invoke-EadEflowInstall) 'Valid custom installation directories must install.'
Assert-True ($script:lastArguments -ceq ('/I "{0}" /qn INSTALLDIR="C:\Program Files\EFLOW" VHDXDIR="D:\EFLOW Data\."' -f $script:downloadPath)) 'Directory values must remain separate quoted MSI properties.'
foreach ($path in @('C:\', 'C:\Data & apps; USER=literal', 'C:\folder\..\EFLOW', 'D:\Data\')) {
    $argument = ConvertTo-EadMsiDirectoryArgument -Name INSTALLDIR -Path $path
    Assert-True ($argument.StartsWith('INSTALLDIR="') -and $argument.EndsWith('"') -and -not $argument.EndsWith('\"')) 'A trailing slash must not touch the closing quote.'
    $value = $argument.Substring(12, $argument.Length - 13)
    Assert-True ([IO.Path]::GetFullPath($value).TrimEnd('\') -eq [IO.Path]::GetFullPath($path).TrimEnd('\')) 'Directory normalization changed its target.'
}
Assert-True ((Get-EadMsiInstallArguments -InstallerPath $packagePath) -ceq ('/I "{0}" /qn' -f $packagePath)) 'The helper must preserve the actual GUID filename and default properties.'
Assert-True ((Get-EadMsiInstallArguments -InstallerPath $packagePath -InstallOptions @{installPath='';vhdxPath=$null}) -ceq ('/I "{0}" /qn' -f $packagePath)) 'Empty optional values must preserve defaults.'
foreach ($invalidPackage in @('AzureIoTEdge.msi', 'C:\package" /qn.msi', 'C:\package.msi /qn', 'C:\payload.exe', "C:\bad`n.msi", '\\server\share\package.msi', @('C:\a.msi','C:\b.msi'))) {
    Assert-Throws { Get-EadMsiInstallArguments -InstallerPath $invalidPackage }
}

$invalidPaths = @('C:\EFLOW" TRANSFORMS="payload.mst', "C:\EFLOW`nREBOOT=Force", "C:\EFLOW`0", "C:\EFLOW`t", 'relative\path', '\\server\share', 'C:relative', 'C:\bad|path', 'C:\bad:path', 'C:\*', 12, $false, @('C:\one', 'C:\two'), @('', 'C:\one'))
foreach ($field in @('installPath', 'vhdxPath')) {
    foreach ($path in $invalidPaths) {
        $options = @{ $field = $path }
        Assert-Throws { Get-EadMsiInstallArguments -InstallerPath $packagePath -InstallOptions $options }
        $eadSession.UserConfig.installOptions = [pscustomobject]$options
        Assert-True (-not (Test-EadUserConfigInstall)) 'Invalid JSON directory passed validation.'
        $before = $script:downloads
        Assert-True (-not (Invoke-EadEflowInstall)) 'Direct installation must reject invalid configuration.'
        Assert-True ($script:downloads -eq $before -and $script:launches -eq 1) 'Invalid configuration reached network or process launch.'
    }
}
foreach ($options in @('INSTALLDIR=C:\EFLOW', @('C:\one'), @{arguments='/quiet'}, @{installPath='C:\ok';transforms='payload.mst'})) {
    Assert-Throws { Get-EadMsiInstallArguments -InstallerPath $packagePath -InstallOptions $options }
}
Assert-True (@(Get-ChildItem -LiteralPath $work).Count -eq 0) 'MSI fixture must be cleaned after installation.'
Write-Host 'PASS: actual downloaded MSI path/GUID helper path, real JSON/direct-install boundaries, quoted directories, defaults and rejected package/property injection (mocked network/signatures/process; no installer executed).'
} finally {
    Pop-Location
    Remove-Item -LiteralPath $work -Recurse -Force
}
