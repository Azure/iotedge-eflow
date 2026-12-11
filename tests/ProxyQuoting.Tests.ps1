param ([string] $BashPath = "$env:ProgramFiles\Git\bin\bash.exe")
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $BashPath)) { throw 'Set -BashPath to an existing Git Bash executable for isolated shell round-trip tests.' }
$root = Split-Path $PSScriptRoot -Parent
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root 'eflowautodeploy\eflowAutoDeploy.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0] }
foreach ($function in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}
function Assert-True($condition, $message) { if (-not $condition) { throw $message } }
function Assert-Throws([scriptblock]$action) {
    $threw = $false
    try { & $action | Out-Null } catch { $threw = $true }
    Assert-True $threw 'Expected control characters to be rejected.'
}
$script:commands = New-Object 'System.Collections.Generic.List[string]'
function Invoke-EflowVmCommand([string]$command) { $script:commands.Add($command) }
function Get-ItemProperty { return [pscustomobject]@{ ProxyEnable = $script:hostEnabled; ProxyServer = $script:hostProxy } }
function Test-EadEflowVmRun { return $true }
function hcsdiag { throw 'Native host inspection is not allowed in these tests.' }
function Get-VM { throw 'Native VM inspection is not allowed in these tests.' }

# Only these mocked sudo operations can run; every file write stays in this test's owned directory.
$prefix = @'
set -eu
CAPTURE_ROOT=$(cygpath -u "$CAPTURE_ROOT")
sudo() {
    case "$1" in
        mkdir|touch|sed|iotedge|docker|systemctl) return 0 ;;
        tee)
            shift
            append=no
            if [ "$1" = '-a' ]; then append=yes; shift; fi
            case "$1" in
                /etc/bash.bashrc) file=bashrc ;;
                /etc/systemd/system/aziot-edged.service.d/override.conf) file=edged ;;
                /etc/systemd/system/aziot-identityd.service.d/override.conf) file=identity ;;
                /etc/systemd/system/docker.service.d/http-proxy.conf) file=docker ;;
                /etc/aziot/config.toml) file=config.toml ;;
                *) printf 'Unexpected write destination\n' >&2; return 2 ;;
            esac
            if [ "$append" = yes ]; then cat >> "$CAPTURE_ROOT/$file"; else cat > "$CAPTURE_ROOT/$file"; fi
            ;;
        *) printf 'Unexpected sudo operation\n' >&2; return 2 ;;
    esac
}
'@
$suffix = @'
printf '%s' "$http_proxy" > "$CAPTURE_ROOT/http-live"
printf '%s' "$https_proxy" > "$CAPTURE_ROOT/https-live"
printf '%s' "$ftp_proxy" > "$CAPTURE_ROOT/ftp-live"
unset http_proxy https_proxy ftp_proxy
. "$CAPTURE_ROOT/bashrc"
printf '%s' "$http_proxy" > "$CAPTURE_ROOT/http-persisted"
printf '%s' "$https_proxy" > "$CAPTURE_ROOT/https-persisted"
printf '%s' "$ftp_proxy" > "$CAPTURE_ROOT/ftp-persisted"
'@
$work = Join-Path $PSScriptRoot ('.proxy-tests-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
$previousCaptureRoot = $env:CAPTURE_ROOT
$env:CAPTURE_ROOT = $work
try {
    $cases = @('proxy.example:8080', 'user:pa''ss@proxy.example/?q="&x;$(printf UNEXPECTED)', 'proxy.example/%25/%n?q=$HOME', 'DOMAIN\user:pa"ss\`printf UNEXPECTED`')
    foreach ($value in $cases) {
        $script:commands.Clear()
        $http = 'http://' + $value
        $https = 'https://' + $value
        $ftp = 'ftp://' + $value
        Set-EflowVmProxyServers -httpProxy $http -httpsProxy $https -ftpProxy $ftp
        $start = New-Object System.Diagnostics.ProcessStartInfo
        $start.FileName = $BashPath
        $start.Arguments = '--noprofile --norc -s'
        $start.UseShellExecute = $false
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($start)
        $process.StandardInput.NewLine = "`n"
        $process.StandardInput.WriteLine(($prefix + "`n" + ($script:commands -join "`n") + "`n" + $suffix).Replace("`r`n", "`n"))
        $process.StandardInput.Close()
        $output = $process.StandardOutput.ReadToEnd()
        $errorOutput = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        Assert-True ($process.ExitCode -eq 0) "Isolated shell failed: $errorOutput"
        Assert-True ([string]::IsNullOrEmpty($output)) 'Proxy text executed as shell code.'
        $process.Dispose()
        foreach ($entry in @(@('http',$http), @('https',$https), @('ftp',$ftp))) {
            foreach ($kind in @('live', 'persisted')) {
                Assert-True ([IO.File]::ReadAllText((Join-Path $work ($entry[0] + '-' + $kind))) -ceq $entry[1]) 'Shell export changed a proxy value or evaluated its contents.'
            }
        }
        $toml = [IO.File]::ReadAllText((Join-Path $work 'config.toml'))
        foreach ($entry in @(@('http_proxy',$http), @('https_proxy',$https))) {
            $line = @($toml -split "`n" | Where-Object { $_.StartsWith('"' + $entry[0] + '" = ') })[-1]
            # The emitted TOML basic-string subset shares JSON's quote/backslash escapes.
            $decoded = $line.Substring($line.IndexOf(' = ') + 3) | ConvertFrom-Json
            Assert-True ($decoded -ceq $entry[1]) 'TOML string escaping changed a value.'
        }
        foreach ($file in @('edged', 'identity', 'docker')) {
            $lines = @(Get-Content -LiteralPath (Join-Path $work $file) | Where-Object { $_.StartsWith('Environment=') })
            Assert-True ($lines.Count -eq 2) 'Expected exactly two systemd environment assignments.'
            foreach ($line in $lines) {
                Assert-True ($line.StartsWith('Environment="') -and $line.EndsWith('"')) 'Systemd environment assignment must be one quoted item.'
                Assert-True ($line -notmatch '(?<!%)%(?!%)') 'Systemd percent specifiers must be escaped.'
                $decoded = ($line.Substring(12) -replace '%%','%') | ConvertFrom-Json
                Assert-True ($decoded -ceq "http_proxy=$http" -or $decoded -ceq "https_proxy=$https") 'Systemd quoted-string escaping changed a value.'
            }
        }
        Get-ChildItem -LiteralPath $work -File | Remove-Item -Force
    }
    foreach ($control in @("`n", "`r", "`0", "`t", [string][char]0x85, [string][char]0x2028)) {
        $script:commands.Clear()
        Assert-Throws { Set-EflowVmProxyServers -httpProxy 'http://valid.example' -ftpProxy ("ftp://proxy/$control") }
        Assert-True ($script:commands.Count -eq 0) 'All values must be validated before any VM command.'
    }
    $script:commands.Clear()
    Set-EflowVmProxyServers -ftpProxy 'ftp://proxy.example:21'
    Assert-True ($script:commands.Count -eq 1 -and $script:commands[0].Contains('export ftp_proxy=')) 'FTP-only behavior must not configure or restart IoT Edge.'
    $script:commands.Clear()
    Set-EflowVmProxyServers
    Assert-True ($script:commands.Count -eq 0) 'Empty proxy configuration must not send commands.'
    $eadSession = @{ UserConfig = [pscustomobject]@{ network = [pscustomobject]@{ useHostProxy = $true } } }
    $script:hostEnabled = 1
    $script:hostProxy = 'proxy.example/%25/$(printf UNEXPECTED)'
    $script:commands.Clear()
    Invoke-EadEflowProxyConfiguration | Out-Null
    Assert-True ($script:commands.Count -eq 16) 'Host proxy must flow through both HTTP/HTTPS serializers and apply/restart commands.'
    Assert-True ($script:commands[-1] -eq 'sudo systemctl daemon-reload && sudo iotedge system restart') 'Service restart behavior changed.'
    $script:hostProxy = "proxy.example`nEnvironment=extra"
    $script:commands.Clear()
    Assert-Throws { Invoke-EadEflowProxyConfiguration }
    Assert-True ($script:commands.Count -eq 0) 'Invalid host proxy must also fail before any VM command.'
    $script:hostEnabled = 0
    $script:commands.Clear()
    Invoke-EadEflowProxyConfiguration | Out-Null
    Assert-True ($script:commands.Count -eq 0) 'Disabled host proxy must not change the VM.'
    Write-Host 'PASS: production VM commands with controlled mocks, real isolated Git Bash export round-trips, config-string escaping, all-before-mutation validation, host and FTP paths (no real VM/services).'
} finally {
    $env:CAPTURE_ROOT = $previousCaptureRoot
    Remove-Item -LiteralPath $work -Recurse -Force
}
