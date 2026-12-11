# EFLOW Remote Deploy

eflowRemoteDeploy enables you to deploy the Azure IoT Edge for Linux on Windows (EFLOW) using eflowAutoDeploy through Intune, Arc for Server channels.

## Deployment script integrity

The wrapper downloads Auto Deploy from an immutable commit, verifies its SHA256
against the digest embedded in the wrapper, and only then dot-sources it. A failed
download or mismatched digest terminates deployment without running the script.
The wrapper reads the downloaded bytes once, hashes that byte array, then parses
and executes only those same bytes. Replacing the staged file after verification
cannot change what executes. A named PowerShell AST preserves `$PSScriptRoot`
and `$PSCommandPath` in the script and its functions for Auto Deploy's relative-
path behavior, without reopening the file for execution. The verified source is
decoded using UTF-8 with BOM detection.
The downloaded script is removed after success or failure. Distribute this wrapper
and its JSON configuration through your trusted administrative deployment channel,
and restrict write access to their directory to trusted administrators.

The pin deliberately does not follow `main`: to adopt a newer Auto Deploy, review
that exact commit and update both the commit URL and SHA256 in
`Invoke-ErdVerifiedDeployment`. Hash the raw repository bytes, preserving line
endings, rather than a checkout that might have converted them. Do not fetch a
checksum dynamically from the same download origin. Review the pinned Auto Deploy
alongside the wrapper when approving a deployment update. Custom MSI URLs in the
JSON also require an independently obtained `eflowProductSha256`; see the
[Auto Deploy trust contract](../eflowautodeploy/README.md#installer-download-trust).

This pin includes the download-integrity and file-locking changes only. It does
not silently adopt other unmerged changes. Before rolling out a later combined
release, maintainers must review that merged source and update the immutable URL
and raw-byte digest together; this remains a post-merge release gate.

Run the local controlled-mock tests (no host or VM deployment):
`powershell -NoProfile -File .\tests\RemoteDownloadIntegrity.Tests.ps1`.


## Via Intune

1. Update the `eflowRemoteDeploy.ps1` script with the required parameters in the `$jsonContent` Here string.
2. Deploy this script with the following the instructions available at [Use PowerShell scripts on Windows 10/11 devices in Intune](https://docs.microsoft.com/mem/intune/apps/intune-management-extension?msclkid=ed33bab9d07311eca7ecb4b9f790a046).

## Via Arc Enabled Servers - Custom Script Extenstion

1. Update the `eflowRemoteDeploy.ps1` script with the required parameters in the `$jsonContent` Here string.
2. Deploy this script with the following the instructions available at [Custom Script Extension for Windows](https://docs.microsoft.com/azure/virtual-machines/extensions/custom-script-windows).
