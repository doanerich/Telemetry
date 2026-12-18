<#
.SYNOPSIS
    Collects custom workstation data and sends it to a Log Analytics custom table
    through the Azure Monitor Logs Ingestion API.

.DESCRIPTION
    Runs as SYSTEM (Intune Remediation detection script or scheduled task).
    Authenticates to Entra ID as an app registration with a certificate in
    Cert:\LocalMachine\My, then posts one JSON record to a data collection rule.

    Exit codes (Intune Remediations): 0 = sent, 1 = failed (shows as "With issues").

.NOTES
    Edit the Configuration block and the $custom hashtable in Get-WorkstationData.
    Requires Windows PowerShell 5.1, 64-bit (for Get-BitLockerVolume).
#>
[CmdletBinding()]
param(
    [switch]$NoJitter   # skip the random start delay when testing by hand
)

# ===================== Configuration =====================
$TenantId         = '00000000-0000-0000-0000-000000000000'
$ClientId         = '00000000-0000-0000-0000-000000000000'
$CertThumbprint   = 'REPLACE_WITH_THUMBPRINT'
$DceEndpoint      = 'https://dce-endpoint-telemetry-xxxx.eastus-1.ingest.monitor.azure.com'
$DcrImmutableId   = 'dcr-00000000000000000000000000000000'
$StreamName       = 'Custom-WorkstationInventory'

# Azure commercial (default). For an Azure Government subscription use:
#   $Authority = 'https://login.microsoftonline.us'
#   $Scope     = 'https://monitor.azure.us//.default'
$Authority        = 'https://login.microsoftonline.com'
$Scope            = 'https://monitor.azure.com//.default'

$CollectorVersion = '1.0.0'
$LogPath          = Join-Path $env:ProgramData 'WorkstationTelemetry\collector.log'
$MaxJitterSeconds = 300
# =========================================================

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Log {
    param([string]$Message)
    $dir = Split-Path $LogPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # Keep the log small: start over past 1 MB
    if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 1MB) { Remove-Item $LogPath -Force }
    "$(Get-Date -Format o) $Message" | Add-Content -Path $LogPath
}

function ConvertTo-Base64Url {
    param([byte[]]$Bytes)
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Get-AccessToken {
    $cert = Get-Item -Path "Cert:\LocalMachine\My\$CertThumbprint" -ErrorAction SilentlyContinue
    if (-not $cert) { throw "Certificate $CertThumbprint not found in LocalMachine\My." }

    $tokenEndpoint = "$Authority/$TenantId/oauth2/v2.0/token"
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

    # Client assertion JWT (RFC 7523), signed with the certificate's private key
    $header  = @{ alg = 'RS256'; typ = 'JWT'; x5t = (ConvertTo-Base64Url $cert.GetCertHash()) } |
        ConvertTo-Json -Compress
    $payload = @{
        aud = $tokenEndpoint; iss = $ClientId; sub = $ClientId
        jti = [guid]::NewGuid().ToString(); nbf = $now; exp = $now + 600
    } | ConvertTo-Json -Compress

    $unsigned = (ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes($header))) + '.' +
                (ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes($payload)))

    $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
    if (-not $rsa) { throw 'Cannot open the certificate private key (check SYSTEM has access).' }
    $sig = $rsa.SignData([Text.Encoding]::UTF8.GetBytes($unsigned),
        [Security.Cryptography.HashAlgorithmName]::SHA256,
        [Security.Cryptography.RSASignaturePadding]::Pkcs1)

    $body = @{
        client_id             = $ClientId
        scope                 = $Scope
        grant_type            = 'client_credentials'
        client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        client_assertion      = "$unsigned." + (ConvertTo-Base64Url $sig)
    }
    (Invoke-RestMethod -Method Post -Uri $tokenEndpoint -Body $body `
        -ContentType 'application/x-www-form-urlencoded').access_token
}

function Get-WorkstationData {
    $os   = Get-CimInstance -ClassName Win32_OperatingSystem
    $bios = Get-CimInstance -ClassName Win32_BIOS
    $cs   = Get-CimInstance -ClassName Win32_ComputerSystem
    $ubr  = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').UBR

    $bitLocker = try { (Get-BitLockerVolume -MountPoint $env:SystemDrive).ProtectionStatus.ToString() }
                 catch { 'Unknown' }

    $localAdmins = try {
        @(Get-LocalGroupMember -SID 'S-1-5-32-544' | Select-Object -ExpandProperty Name)
    } catch {
        # Get-LocalGroupMember fails on orphaned SIDs; fall back to ADSI
        @(([ADSI]"WinNT://./Administrators,group").psbase.Invoke('Members') |
            ForEach-Object { $_.GetType().InvokeMember('Name', 'GetProperty', $null, $_, $null) })
    }

    # ---------- Add your own data here ----------
    # Anything in this hashtable lands in the CustomData (dynamic) column.
    # Keep the whole record well under 1 MB.
    $custom = [ordered]@{
        LocalAdmins   = $localAdmins
        TpmReady      = try { (Get-Tpm).TpmReady } catch { $null }
        SecureBoot    = try { Confirm-SecureBootUEFI } catch { $null }
        # Example registry value:
        # AgencySetting = (Get-ItemProperty 'HKLM:\SOFTWARE\YourAgency' -Name 'Setting' -ErrorAction SilentlyContinue).Setting
    }
    # --------------------------------------------

    [ordered]@{
        TimeGenerated    = (Get-Date).ToUniversalTime().ToString('o')
        Computer         = $env:COMPUTERNAME
        SerialNumber     = $bios.SerialNumber
        OSVersion        = $os.Caption
        OSBuild          = "$($os.Version).$ubr"
        LastBootTime     = $os.LastBootUpTime.ToUniversalTime().ToString('o')
        BitLockerStatus  = $bitLocker
        LoggedOnUser     = $cs.UserName
        CollectorVersion = $CollectorVersion
        CustomData       = $custom
    }
}

function Send-Records {
    param([Parameter(Mandatory)]$Records, [Parameter(Mandatory)][string]$Token)
    $uri  = "$DceEndpoint/dataCollectionRules/$DcrImmutableId/streams/${StreamName}?api-version=2023-01-01"
    $json = ConvertTo-Json -InputObject @($Records) -Depth 10 -Compress   # body must be a JSON array
    Invoke-RestMethod -Method Post -Uri $uri -Headers @{ Authorization = "Bearer $Token" } `
        -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType 'application/json' | Out-Null
}

# ===================== Main =====================
try {
    if (-not $NoJitter) { Start-Sleep -Seconds (Get-Random -Minimum 0 -Maximum $MaxJitterSeconds) }

    $record = Get-WorkstationData
    $token  = Get-AccessToken
    Send-Records -Records $record -Token $token

    Write-Log "Sent record for $($record.Computer)."
    Write-Output "OK $($record.Computer) $($record.TimeGenerated)"
    exit 0
}
catch {
    $msg = $_.Exception.Message
    if ($_.ErrorDetails.Message) { $msg = "$msg | $($_.ErrorDetails.Message)" }
    Write-Log "ERROR: $msg"
    Write-Output "FAILED: $msg"
    exit 1
}
