<#
.SYNOPSIS
Backs up config\apps-queue.json and updates vmVerified status for a queued app.
#>
[CmdletBinding()]
param(
[Parameter(Mandatory)][string]$FolderName,
[Parameter(Mandatory)][bool]$VmVerified,
[string]$VMName = 'Win11-IntuneTest',
[int]$InstallExitCode = 0,
[int]$UninstallExitCode = 0,
[string]$InstallLocation = '',
[string]$RootPath = 'C:\Intune-PSADT4-Pipeline'
)
$ErrorActionPreference = 'Stop'

$QueuePath  = Join-Path -Path $RootPath -ChildPath 'config\apps-queue.json'
$BackupDir  = Join-Path -Path $RootPath -ChildPath 'logs'
if (-not (Test-Path -LiteralPath $QueuePath)) {
throw "Queue JSON not found at: $QueuePath"
}

$BackupPath = Join-Path -Path $BackupDir -ChildPath ("apps-queue-backup-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
Copy-Item -LiteralPath $QueuePath -Destination $BackupPath -Force

$Queue = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json
$Matched = $false

foreach ($App in @($Queue.apps)) {
if ($App.folderName -eq $FolderName) {
    $App | Add-Member -NotePropertyName 'vmVerified' -NotePropertyValue $VmVerified -Force
    $App | Add-Member -NotePropertyName 'vmName' -NotePropertyValue $VMName -Force
    $App | Add-Member -NotePropertyName 'verifiedInstallExitCode' -NotePropertyValue $InstallExitCode -Force
    $App | Add-Member -NotePropertyName 'verifiedUninstallExitCode' -NotePropertyValue $UninstallExitCode -Force
    if (-not [string]::IsNullOrWhiteSpace($InstallLocation)) {
        $App | Add-Member -NotePropertyName 'verifiedInstallLocation' -NotePropertyValue $InstallLocation -Force
    }
    $Matched = $true
}
}

if (-not $Matched) {
throw "FolderName '$FolderName' was not found in $QueuePath."
}

$Queue.updatedAt = (Get-Date -Format 'yyyy-MM-dd')
$Queue | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $QueuePath -Encoding UTF8

[PSCustomObject]@{
UpdatedQueuePath = $QueuePath
BackupPath       = $BackupPath
FolderName       = $FolderName
VmVerified       = $VmVerified
}
