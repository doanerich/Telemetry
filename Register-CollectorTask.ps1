<#
.SYNOPSIS
    Alternative to Intune Remediations (no Windows Enterprise E3/E5 needed).
    Copies the collector to Program Files and registers a daily SYSTEM scheduled task.
    Package with Send-WorkstationData.ps1 as an Intune Win32 app.

.EXAMPLE
    Install command:   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Register-CollectorTask.ps1
    Uninstall command: powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Register-CollectorTask.ps1 -Uninstall
    Detection rule:    File exists  C:\Program Files\WorkstationTelemetry\Send-WorkstationData.ps1
#>
param([switch]$Uninstall)
$ErrorActionPreference = 'Stop'
$TaskName = 'WorkstationTelemetry'
$Dest     = Join-Path $env:ProgramFiles 'WorkstationTelemetry'

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item $Dest -Recurse -Force -ErrorAction SilentlyContinue
    exit 0
}

New-Item -ItemType Directory -Path $Dest -Force | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'Send-WorkstationData.ps1') $Dest -Force

# Only SYSTEM and Administrators can change the script (inherited Program Files ACL)
$script   = Join-Path $Dest 'Send-WorkstationData.ps1'
$action   = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
              -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
$triggers = @(
    New-ScheduledTaskTrigger -Daily -At '10:00' -RandomDelay (New-TimeSpan -Hours 2)
    New-ScheduledTaskTrigger -AtStartup
)
$triggers[1].Delay = 'PT15M'   # 15 minutes after boot
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30) `
              -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings `
    -User 'NT AUTHORITY\SYSTEM' -RunLevel Highest -Force | Out-Null
exit 0
