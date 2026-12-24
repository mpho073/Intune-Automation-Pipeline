<#
.SYNOPSIS
    Creates or updates a DPAPI-encrypted PSCredential file for local VM validation.
.DESCRIPTION
    Provisions the guest credential consumed by Phase 4 (Invoke-LocalVMValidation.ps1)
    at config\vm-credential.xml using interactive Get-Credential input only.
    Plain-text password parameters are intentionally prohibited.
#>
[CmdletBinding()]
param(
    [Parameter()][string]$UserName = 'Win11-IntuneTest\IntuneAd',
    [Parameter()][string]$CredPath = (Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'config\vm-credential.xml'),
    [Parameter()][switch]$Update
)
$ErrorActionPreference = 'Stop'
$CredDir = Split-Path -Path $CredPath -Parent
if (-not (Test-Path -LiteralPath $CredDir)) {
    New-Item -Path $CredDir -ItemType Directory -Force | Out-Null
}
if ((Test-Path -LiteralPath $CredPath) -and (-not $Update)) {
    Write-Output "[EXISTS] Credential file already present at: $CredPath (use -Update to change password)"
    return
}
$Credential = Get-Credential -UserName $UserName -Message "Enter credentials for $UserName (local VM PowerShell Direct validation)"
if ($null -eq $Credential) {
    throw 'Credential prompt cancelled. No file was written.'
}
$Credential | Export-Clixml -LiteralPath $CredPath -Force
Write-Output "[OK] Saved DPAPI-encrypted credential for $($Credential.UserName) to: $CredPath"
