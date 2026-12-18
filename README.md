# Telemetry

Collect custom data from Windows workstations into an Azure Monitor Log Analytics table, using the Logs Ingestion API, certificate-based app authentication, and Intune for deployment. Written for a Microsoft 365 GCC tenant.

See **[GUIDE.md](GUIDE.md)** for step-by-step setup.

| File | Purpose |
| --- | --- |
| `Send-WorkstationData.ps1` | Collector. Gathers data and posts it to the DCR. Use as the Remediation detection script, or run from the scheduled task. |
| `Install-IngestionCert.ps1` | Win32 app install script. Imports the ingestion certificate into `LocalMachine\My` as non-exportable. |
| `Detect-IngestionCert.ps1` | Win32 app custom detection script for the certificate. |
| `Register-CollectorTask.ps1` | Alternative to Remediations. Installs the collector and a daily SYSTEM scheduled task. |

Never commit the `.pfx` file or its password to this repository.
