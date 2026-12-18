<#
.SYNOPSIS
    Intune Win32 app custom detection script for the ingestion certificate.
    Intune treats "exit 0 with output on STDOUT" as installed.
#>
$Thumbprint = 'REPLACE_WITH_THUMBPRINT'
$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Thumbprint -eq $Thumbprint -and $_.HasPrivateKey }
if ($cert) { Write-Output 'Installed'; exit 0 }
exit 1
