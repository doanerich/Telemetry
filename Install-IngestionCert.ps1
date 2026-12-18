<#
.SYNOPSIS
    Installs the telemetry ingestion certificate into Cert:\LocalMachine\My (non-exportable).
    Package with WorkstationTelemetryIngest.pfx as an Intune Win32 app. Runs as SYSTEM.

.EXAMPLE
    Install command:   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-IngestionCert.ps1 -PfxPassword "<password>"
    Uninstall command: powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-IngestionCert.ps1 -Uninstall -Thumbprint "<thumbprint>"

.NOTES
    The install command line (including the PFX password) is recorded in the Intune
    Management Extension logs on the device. Local admins can read those logs, and they can
    also extract a "non-exportable" key with enough effort. The app identity can only write
    to one DCR, so that is the extent of the exposure. See "Security hardening" in the guide.
#>
[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
    [Parameter(ParameterSetName = 'Install', Mandatory)][string]$PfxPassword,
    [Parameter(ParameterSetName = 'Install')][string]$PfxFile = 'WorkstationTelemetryIngest.pfx',
    [Parameter(ParameterSetName = 'Uninstall', Mandatory)][switch]$Uninstall,
    [Parameter(ParameterSetName = 'Uninstall', Mandatory)][string]$Thumbprint
)
$ErrorActionPreference = 'Stop'

if ($Uninstall) {
    Get-ChildItem Cert:\LocalMachine\My | Where-Object Thumbprint -eq $Thumbprint | Remove-Item -Force
    exit 0
}

$path = Join-Path $PSScriptRoot $PfxFile
$securePwd = ConvertTo-SecureString -String $PfxPassword -AsPlainText -Force
# Omitting -Exportable imports the private key as non-exportable
$cert = Import-PfxCertificate -FilePath $path -CertStoreLocation Cert:\LocalMachine\My -Password $securePwd
Write-Output "Installed $($cert.Thumbprint)"
exit 0
