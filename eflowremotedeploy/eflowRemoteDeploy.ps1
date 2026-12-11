<#
  Sample script to deploy eflow via Intune
#>
# Here string for the json content
function Invoke-ErdVerifiedDeployment {
    param (
        [Parameter(Mandatory = $true)][string] $ScriptFile,
        [Parameter(Mandatory = $true)][string] $JsonFile
    )
    # Update the immutable revision and independently reviewed digest together.
    $url = 'https://raw.githubusercontent.com/Azure/iotedge-eflow/c7b2891ca3221f480945630ac94fac854546d8e3/eflowautodeploy/eflowAutoDeploy.ps1'
    $expectedSha256 = 'D378B5210892FF25DDCACEBF707C5CD2754F3053CAB5A37771E5981C1ABAE62E'
    $previousProgressPreference = $ProgressPreference
    try {
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest $url -OutFile $ScriptFile -ErrorAction Stop
        if ((Get-FileHash -LiteralPath $ScriptFile -Algorithm SHA256 -ErrorAction Stop).Hash -ne $expectedSha256) {
            throw 'The downloaded deployment script does not match the reviewed SHA256 digest.'
        }
        Set-ExecutionPolicy Bypass -Scope Process -Force
        . $ScriptFile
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