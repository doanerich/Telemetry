# Collect custom workstation data into Log Analytics (GCC)

Last updated: December 17, 2026

## Overview

A PowerShell collector runs on each workstation once a day as SYSTEM. It gathers the data you define, gets a token from Entra ID with a certificate, and posts JSON to the Azure Monitor Logs Ingestion API. A data collection rule (DCR) checks the records and writes them to a custom Log Analytics table, `WorkstationInventory_CL`, which you query with KQL.

Why this design:

- **Write-only credential.** The app identity has one role, Monitoring Metrics Publisher, on one DCR. If the certificate leaks, the most someone can do is write rows into that one table.
- **Outbound only.** Devices push over HTTPS 443, so this works for remote and VPN-split devices with no inbound rules.
- **Supported API.** Microsoft retired the old shared-key HTTP Data Collector API on September 14, 2026. Many blog posts still show it. This guide uses only the Logs Ingestion API.

The example collects OS build, serial number, BitLocker status, last boot time, the signed-in user, and a flexible `CustomData` column that holds whatever else you add.

```mermaid
flowchart LR
    Intune["Microsoft Intune<br/>Win32 app + Remediation"] -- deploys --> WS["Workstation<br/>Collector runs as SYSTEM"]
    WS <-- "1. token" --> Entra["Entra ID<br/>App reg + certificate"]
    WS -- "2. POST JSON over HTTPS 443" --> DCE["DCE<br/>Receives HTTPS posts"]
    DCE --> DCR["DCR<br/>Schema + transform"]
    DCR --> LAW["Log Analytics<br/>Custom table (_CL)"]
    LAW --> Q["Queries<br/>KQL, alerts, Power BI"]
```

Intune puts the certificate and script on each device. The device swaps its certificate for a token, then posts through the DCE and DCR into the table.

## Prerequisites

Your Microsoft 365 GCC tenant signs in through commercial Entra ID. Intune in GCC also runs on the commercial service. Which Azure endpoints you use depends on where your Azure subscription lives. Use the column that matches the subscription that will hold the workspace:

| Setting | Azure commercial | Azure Government |
| --- | --- | --- |
| Portal | portal.azure.com | portal.azure.us |
| `Connect-AzAccount` | (default) | `-Environment AzureUSGovernment` |
| Token authority | `https://login.microsoftonline.com` | `https://login.microsoftonline.us` |
| Token scope | `https://monitor.azure.com//.default` | `https://monitor.azure.us//.default` |
| DCE host suffix | `.ingest.monitor.azure.com` | `.ingest.monitor.azure.us` |
| Example region | `eastus` | `usgovvirginia` |

The app registration has to be in the Entra tenant that owns the subscription. An Azure Government subscription has its own Entra tenant, separate from your GCC tenant.

You need:

- **Azure:** an Owner role on a resource group, or Contributor plus User Access Administrator. You need both to create the resources and to assign the role on the DCR.
- **Entra ID:** Application Administrator or higher, to create the app registration. As a Global Admin you have this.
- **Intune:** Intune Administrator, to deploy the certificate and script.
- **Licensing:** Intune Remediations need Windows Enterprise E3/E5, which is included in Microsoft 365 G3/G5. Without it, use the scheduled-task option in Step 7.
- **Workstations:** Windows 10/11 with Windows PowerShell 5.1 and TLS 1.2. Outbound 443 must reach the token authority and the DCE host. Allow both on your proxy for the SYSTEM account, which doesn’t use user proxy settings.
- **Admin workstation:** the Az PowerShell module (`Install-Module Az -Scope CurrentUser`).

## Steps 1–3: Build the Azure side

Run these on your admin workstation in one PowerShell session. They build the resources by REST, so you can reproduce them later. Change the names and region to match your standards. The variables carry from step to step.

### Step 1: Resource group and Log Analytics workspace

```powershell
Connect-AzAccount            # add -Environment AzureUSGovernment for an Azure Gov subscription
$sub = (Get-AzContext).Subscription.Id
$rg  = 'rg-endpoint-telemetry'
$loc = 'eastus'              # Azure Gov: 'usgovvirginia'
$ws  = 'law-endpoint-telemetry'

New-AzResourceGroup -Name $rg -Location $loc
New-AzOperationalInsightsWorkspace -ResourceGroupName $rg -Name $ws -Location $loc `
    -Sku PerGB2018 -RetentionInDays 90
$wsId = (Get-AzOperationalInsightsWorkspace -ResourceGroupName $rg -Name $ws).ResourceId
```

If you already have a workspace (for example, one that receives Intune or Defender logs), reuse it. Then you can join this data to those tables.

### Step 2: Data collection endpoint (DCE)

```powershell
$dceName = 'dce-endpoint-telemetry'
$dceId   = "/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.Insights/dataCollectionEndpoints/$dceName"
$dceBody = @{ location = $loc; properties = @{ networkAcls = @{ publicNetworkAccess = 'Enabled' } } } |
    ConvertTo-Json -Depth 5
Invoke-AzRestMethod -Method PUT -Path "${dceId}?api-version=2022-06-01" -Payload $dceBody

$dceEndpoint = ((Invoke-AzRestMethod -Method GET -Path "${dceId}?api-version=2022-06-01").Content |
    ConvertFrom-Json).properties.logsIngestion.endpoint
$dceEndpoint   # record this: it goes into the collector script
```

### Step 3a: Custom table

Every custom table needs a `TimeGenerated` column, and its name must end in `_CL`. The fixed columns are easy to filter. `CustomData` is a `dynamic` (JSON) column, so you can add new fields later without changing the table or the DCR.

```powershell
$tableName = 'WorkstationInventory_CL'
$columns = @(
    @{ name = 'TimeGenerated';    type = 'datetime' }
    @{ name = 'Computer';         type = 'string'   }
    @{ name = 'SerialNumber';     type = 'string'   }
    @{ name = 'OSVersion';        type = 'string'   }
    @{ name = 'OSBuild';          type = 'string'   }
    @{ name = 'LastBootTime';     type = 'datetime' }
    @{ name = 'BitLockerStatus';  type = 'string'   }
    @{ name = 'LoggedOnUser';     type = 'string'   }
    @{ name = 'CollectorVersion'; type = 'string'   }
    @{ name = 'CustomData';       type = 'dynamic'  }
)
$tableBody = @{ properties = @{
    schema = @{ name = $tableName; columns = $columns }
    retentionInDays = 90; totalRetentionInDays = 365 } } | ConvertTo-Json -Depth 10
Invoke-AzRestMethod -Method PUT -Payload $tableBody `
    -Path "$wsId/tables/${tableName}?api-version=2022-10-01"
```

### Step 3b: Data collection rule (DCR)

The DCR declares the incoming stream (`Custom-WorkstationInventory`), links it to the DCE, and routes it to the table. `transformKql = 'source'` passes records through unchanged. Step 8 covers using it to drop or scrub fields.

```powershell
$dcrName = 'dcr-workstation-inventory'
$dcrId   = "/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.Insights/dataCollectionRules/$dcrName"
$stream  = 'Custom-WorkstationInventory'
$dcrBody = @{
    location   = $loc
    properties = @{
        dataCollectionEndpointId = $dceId
        streamDeclarations = @{ $stream = @{ columns = $columns } }
        destinations = @{ logAnalytics = @( @{ workspaceResourceId = $wsId; name = 'lawDest' } ) }
        dataFlows = @( @{
            streams      = @($stream)
            destinations = @('lawDest')
            transformKql = 'source'
            outputStream = "Custom-$tableName"
        } )
    }
} | ConvertTo-Json -Depth 10
Invoke-AzRestMethod -Method PUT -Path "${dcrId}?api-version=2022-06-01" -Payload $dcrBody

$dcrImmutableId = ((Invoke-AzRestMethod -Method GET -Path "${dcrId}?api-version=2022-06-01").Content |
    ConvertFrom-Json).properties.immutableId
$dcrImmutableId   # record this too (starts with dcr-)
```

Check each `Invoke-AzRestMethod` result for a `StatusCode` of 200 or 201. If you see 400, the `Content` property gives the reason.

**Portal alternative:** go to the workspace, then **Tables › Create › New custom log (DCR-based)**. The wizard creates the table and DCR together from a sample JSON file. Use the REST method if you want the setup in source control, for example in your ConfigurationAsCode repo.

## Steps 4–5: Identity and permissions

### Step 4a: Create the ingestion certificate

Use a certificate instead of a client secret. The private key can’t be read as plain text from the script or Intune logs, and you can mark it non-exportable on devices. If you have an internal CA, issuing a certificate with the Client Authentication EKU from it works the same way. This example uses a self-signed certificate:

```powershell
$cert = New-SelfSignedCertificate -Subject 'CN=WorkstationTelemetryIngest' `
    -CertStoreLocation Cert:\CurrentUser\My -KeyExportPolicy Exportable `
    -KeySpec Signature -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 `
    -Provider 'Microsoft Software Key Storage Provider' -NotAfter (Get-Date).AddYears(1)

Export-Certificate -Cert $cert -FilePath .\WorkstationTelemetryIngest.cer
$pfxPwd = Read-Host -AsSecureString 'PFX password'
Export-PfxCertificate -Cert $cert -FilePath .\WorkstationTelemetryIngest.pfx -Password $pfxPwd
$cert.Thumbprint   # record this: it goes into the collector script
```

Keep the `.pfx` file and its password in your secrets vault. Delete the copy in `CurrentUser\My` once you’ve packaged it.

### Step 4b: App registration

1. In the Entra admin center, go to **App registrations › New registration**. Name it `Workstation Telemetry Ingest`, choose **Single tenant**, and leave the redirect URI blank.
2. On the **Overview** page, record the **Application (client) ID** and the **Directory (tenant) ID**.
3. Go to **Certificates & secrets › Certificates › Upload certificate** and upload `WorkstationTelemetryIngest.cer`.
4. Don’t add any API permissions. The app needs no Graph access. Its only right is the Azure role in Step 5.

Or with PowerShell:

```powershell
$app = New-AzADApplication -DisplayName 'Workstation Telemetry Ingest' -SignInAudience AzureADMyOrg
$cer = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new((Resolve-Path .\WorkstationTelemetryIngest.cer))
New-AzADAppCredential -ApplicationId $app.AppId -CertValue ([Convert]::ToBase64String($cer.RawData)) `
    -StartDate $cer.NotBefore -EndDate $cer.NotAfter
$sp = New-AzADServicePrincipal -ApplicationId $app.AppId
$app.AppId; (Get-AzContext).Tenant.Id   # client ID and tenant ID for the script
```

### Step 5: Grant write access to the DCR only

```powershell
New-AzRoleAssignment -ObjectId $sp.Id -RoleDefinitionName 'Monitoring Metrics Publisher' -Scope $dcrId
```

Assign the role on the DCR, not on the resource group or subscription. That role on that scope lets the app send data to this one rule and nothing else. It can’t read the workspace or change any resource. The assignment can take up to 30 minutes to take effect, and until then the API returns 403.

You should now have six values for the script: tenant ID, client ID, certificate thumbprint, DCE endpoint, DCR immutable ID, and stream name (`Custom-WorkstationInventory`).

## Step 6: The collector script

Save this as `Send-WorkstationData.ps1` (it’s also attached separately). Fill in the six values in the Configuration block. Add your own fields to the `$custom` hashtable. You don’t need to change the table or DCR when you do, because everything in it lands in the dynamic `CustomData` column. If you’d rather have a field as its own column, add it to `$columns` in Step 3 and re-run 3a and 3b, then add it at the top level of the record.

How it works: it collects the data, signs a JWT client assertion with the certificate’s private key, swaps that for a token, and posts the record as a JSON array to `{DCE}/dataCollectionRules/{immutableId}/streams/{stream}`. A successful post returns HTTP 204. Before collecting, it waits a random 0–5 minutes so thousands of devices don’t post at the same second. Use `-NoJitter` when you test by hand.

```powershell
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
```

Test it by hand on a pilot machine from an elevated prompt after installing the certificate (Step 7a): `.\Send-WorkstationData.ps1 -NoJitter`. If it fails, check `C:\ProgramData\WorkstationTelemetry\collector.log` for the full error.

## Step 7: Deploy with Intune

Deploy in two parts: the certificate as a Win32 app, then the collector as a Remediation that depends on it in practice. Pilot both to a small device group first.

### Step 7a: Certificate (Win32 app)

1. Put `WorkstationTelemetryIngest.pfx` and `Install-IngestionCert.ps1` (attached) in one folder. Package it with the Microsoft Win32 Content Prep Tool: `IntuneWinAppUtil.exe -c <folder> -s Install-IngestionCert.ps1 -o <output>`.
2. In Intune, go to **Apps › Windows › Add › Windows app (Win32)** and upload the `.intunewin` file.
3. Install command: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-IngestionCert.ps1 -PfxPassword "<password>"`
4. Uninstall command: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-IngestionCert.ps1 -Uninstall -Thumbprint "<thumbprint>"`
5. Set **Install behavior** to **System**.
6. Detection rule: **Use a custom detection script**, with `Detect-IngestionCert.ps1` (attached) and your thumbprint filled in.
7. Assign as **Required** to the pilot device group.

The certificate’s private key is imported as non-exportable into `LocalMachine\My`, where SYSTEM can use it.

### Step 7b: Collector (Remediation)

1. Go to **Devices › Scripts and remediations › Remediations › Create**.
2. Name it `Workstation Telemetry Collector`.
3. **Detection script file:** `Send-WorkstationData.ps1`. Leave the remediation script empty.
4. **Run this script using the logged-on credentials:** No (so it runs as SYSTEM).
5. **Enforce script signature check:** Yes, if you sign it with your code-signing certificate (recommended). Otherwise No.
6. **Run script in 64-bit PowerShell:** Yes. `Get-BitLockerVolume` needs 64-bit.
7. Assign it to the same device group, with the schedule set to **Daily**. Pick a time and let the script’s built-in jitter spread the posts.

In the Remediation report, devices that sent data show as **Without issues** and devices that failed show as **With issues**. Add the **Pre-remediation detection output** column to see the `OK` or `FAILED:` line from each device. That gives you a health view of the collector itself.

### Option without Remediations licensing: scheduled task

If you don’t have Windows Enterprise E3/E5, package `Send-WorkstationData.ps1` with `Register-CollectorTask.ps1` (attached) as a second Win32 app:

- Install: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Register-CollectorTask.ps1`
- Uninstall: the same command with `-Uninstall`
- Detection: file exists, `C:\Program Files\WorkstationTelemetry\Send-WorkstationData.ps1`
- Install behavior: System

The task runs as SYSTEM daily at 10:00, plus a random delay of up to 2 hours, and 15 minutes after each boot. Program Files permissions mean only administrators can change the script. Set the app’s dependency to the certificate app so they install in order.

You can do the same through ConfigMgr if you prefer: deploy the certificate and the task as packages, just as you push LocalPass today.

## Step 8: Verify and query

The first records in a new table can take 10–15 minutes to show up. After that, expect a delay of a few minutes. Run these in the workspace under **Logs**.

Check that data is arriving:

```kusto
WorkstationInventory_CL
| where TimeGenerated > ago(1h)
| take 10
```

Latest record per device:

```kusto
WorkstationInventory_CL
| summarize arg_max(TimeGenerated, *) by Computer
| project Computer, SerialNumber, OSBuild, BitLockerStatus, LoggedOnUser, LastBootTime, LastSeen = TimeGenerated
| order by Computer asc
```

Devices that haven’t reported in 3 days:

```kusto
WorkstationInventory_CL
| summarize LastSeen = max(TimeGenerated) by Computer
| where LastSeen < ago(3d)
| order by LastSeen asc
```

Reading the `CustomData` column (here, local admins across the fleet):

```kusto
WorkstationInventory_CL
| summarize arg_max(TimeGenerated, *) by Computer
| mv-expand Admin = CustomData.LocalAdmins to typeof(string)
| summarize Devices = dcount(Computer), Sample = make_set(Computer, 5) by Admin
| order by Devices desc
```

Pull any custom field out as a column with `tostring(CustomData.FieldName)` or `tobool(CustomData.SecureBoot)`.

From here you can:

- Pin queries to an Azure Workbook or a dashboard.
- Create a log search alert, for example on the 3-day query.
- Connect Power BI to the workspace.
- Pull results into scripts with `Invoke-AzOperationalInsightsQuery`.

If you also send Intune diagnostic logs to this workspace, you can join on device name.

## Security hardening

The main risk is that every device holds the same certificate. A local admin who extracts it could write fake rows into this one table. They can’t read data or reach anything else. For most inventory data that’s acceptable. If it isn’t, onboard devices to Azure Arc and use each device’s own managed identity, at the cost of an extra agent.

- **Scope:** keep Monitoring Metrics Publisher on the DCR only. Review the app’s role assignments periodically.
- **Rotation:** the certificate expires in 1 year. Upload the new `.cer` to the app registration first (two can coexist). Deploy the new PFX and the updated thumbprint in the script, confirm data still flows, then remove the old certificate from the app and from devices.
- **Script integrity:** sign the collector and turn on the signature check in the Remediation. For the scheduled-task option, the Program Files ACL keeps non-admins from editing the script.
- **Data minimization:** `LoggedOnUser` is PII. Drop it if you don’t need it, or strip it in the DCR with `transformKql = 'source | project-away LoggedOnUser'`.
- **Validation:** use the DCR transform to reject junk, for example `source | where isnotempty(Computer) and strlen(Computer) < 16`.
- **Network:** if policy requires private connectivity, put the DCE and workspace behind an Azure Monitor Private Link Scope (AMPLS).
- **Access to the data:** grant readers workspace or table-level RBAC (Log Analytics Reader), not Contributor.

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `AADSTS700027` (invalid signature) | Certificate on the app doesn’t match the device certificate | Re-upload the `.cer` and check the thumbprint in the script |
| `AADSTS700016` / `AADSTS90002` | Wrong client ID or tenant ID, or wrong cloud authority | Check the IDs, and use `.us` endpoints only for an Azure Gov subscription |
| `Certificate ... not found` | PFX not installed, or wrong thumbprint | Check the Win32 app status and `Cert:\LocalMachine\My` |
| `Cannot open the certificate private key` | Key stored with a legacy CSP, or SYSTEM has no access | Re-create the certificate with the Software Key Storage Provider (Step 4a) |
| HTTP 403 from the DCE | Role not assigned, or not yet in effect | Check the role on the DCR, then wait up to 30 minutes |
| HTTP 404 | Wrong DCR immutable ID or stream name, or the DCR isn’t linked to this DCE | Re-run the GET in Step 3b and compare values |
| HTTP 400 | Record doesn’t match the stream schema (for example a bad datetime) | Read `ErrorDetails` in the log, and keep datetimes in ISO 8601 (`'o'`) |
| HTTP 413 | Payload over 1 MB per call | Trim `CustomData`, or send in batches |
| 204 returned but no rows | First-time delay, or a DCR transform filtering rows out | Wait 15 minutes, then check `transformKql` and `outputStream` |
| Times out on the device | Proxy blocks SYSTEM | Set a WinHTTP proxy (`netsh winhttp set proxy`) or allow the two hosts |

## Cost

Log Analytics charges by the GB ingested and for retention beyond the included period. Check current Azure Monitor pricing for your cloud. This volume is small. At about 2 KB per record, 5,000 devices reporting once a day add up to roughly 10 MB a day, or about 0.3 GB a month. Turn on a daily cap on the workspace as a safety net while you pilot.
