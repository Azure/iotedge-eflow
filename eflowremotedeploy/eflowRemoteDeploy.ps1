<#
  Sample script to deploy eflow via Intune
#>
# Here string for the json content
function Get-ErdScriptSha256 {
    param ([byte[]] $Bytes)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Invoke-ErdVerifiedDeployment {
    param (
        [Parameter(Mandatory = $true)][string] $ScriptFile,
        [Parameter(Mandatory = $true)][string] $JsonFile
    )
    # Update the immutable revision and independently reviewed digest together.
    $url = 'https://raw.githubusercontent.com/Azure/iotedge-eflow/78cb714c7545e0e8faf16da7546145a3efc1c07f/eflowautodeploy/eflowAutoDeploy.ps1'
    $expectedSha256 = '05F2899A71EC2C916CFAFE084AF939EE39D0D5C1A73267685FE4A2E4713CAC66'
    $previousProgressPreference = $ProgressPreference
    try {
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest $url -OutFile $ScriptFile -ErrorAction Stop
        $scriptBytes = [IO.File]::ReadAllBytes($ScriptFile)
        $actualSha256 = Get-ErdScriptSha256 -Bytes $scriptBytes
        if ($actualSha256 -ne $expectedSha256) {
            throw 'The downloaded deployment script does not match the reviewed SHA256 digest.'
        }
        $memory = [IO.MemoryStream]::new($scriptBytes, $false)
        $reader = [IO.StreamReader]::new($memory, [Text.Encoding]::UTF8, $true)
        try { $scriptText = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $tokens = $null
        $parseErrors = $null
        # A named AST preserves script-relative paths without reopening the file.
        $scriptAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $scriptText, [IO.Path]::GetFullPath($ScriptFile), [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'The verified deployment script could not be parsed.' }
        Set-ExecutionPolicy Bypass -Scope Process -Force
        . ($scriptAst.GetScriptBlock())
        Start-EadWorkflow $JsonFile
    } finally {
        $ProgressPreference = $previousProgressPreference
        if (Test-Path -LiteralPath $ScriptFile) {
            Remove-Item -LiteralPath $ScriptFile -Force -ErrorAction Stop
        }
    }
}

$jsonContent = @'
{
    "schemaVersion":"1.0",
    "version":"1.0",
    "eflowProduct" : "Azure IoT Edge LTS",
    "enduser":{
        "acceptEula" : "Yes",
        "acceptOptionalTelemetry" : "Yes"
    },
    "eflowProvisioning":{
        "provisioningType" : "ManualConnectionString",
        "devConnString" : ""
    }
}
'@
$exitCode = 0
#Download the AutoDeploy script
$deploytime = Get-Date -Format "yyMMdd-HHmm"
$transcriptFile = "$PSScriptRoot\eadlog-$deploytime.txt"
Start-Transcript -Path $transcriptFile

$scriptFile = "$PSScriptRoot\AutoDeploy.ps1"
$jsonFile = "$PSScriptRoot\userconfig.json"
Out-File -FilePath $jsonFile -InputObject $jsonContent -Force
try {
    $retval = Invoke-ErdVerifiedDeployment -ScriptFile $scriptFile -JsonFile $jsonFile
    # report error via Write-Error for Intune to show proper status
    if ($retval) {
        Write-Host "Deployment Successful"
    } else {
        Write-Error -Message "Deployment failed" -Category OperationStopped
        $exitCode = -1
    }
} finally {
    Stop-Transcript | Out-Null
}
exit $exitCode