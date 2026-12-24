[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Vendor,
    [Parameter(Mandatory)][string]$AppName,
    [Parameter(Mandatory)][string]$Version,
    [string]$PsadtVersion = '4.0.6',
    [string]$RootPath = 'C:\Intune-PSADT4-Pipeline'
)
$ErrorActionPreference = 'Stop'
$FolderName = ("{0}-{1}-{2}" -f $Vendor, $AppName, $Version) -replace '[^\w.-]', ''
$AppDir = Join-Path -Path (Join-Path -Path $RootPath -ChildPath 'apps') -ChildPath $FolderName
$JsonPath = Join-Path -Path $AppDir -ChildPath 'app.json'
New-Item -Path (Join-Path -Path $AppDir -ChildPath 'Files') -ItemType Directory -Force | Out-Null
New-Item -Path (Join-Path -Path $AppDir -ChildPath 'SupportFiles') -ItemType Directory -Force | Out-Null
$Obj = [ordered]@{
    schemaVersion = '1.0.0'
    appId = $FolderName
    vendor = $Vendor
    name = $AppName
    version = $Version
    psadtVersion = $PsadtVersion
    packaging = [ordered]@{ installCommand = 'PENDING'; uninstallCommand = 'PENDING'; source = 'PENDING'; verified = $false }
    deployment = [ordered]@{ installBehavior = 'system'; allowAvailableUninstall = $true; deviceRestartBehavior = 'basedOnReturnCode' }
    detection = [ordered]@{ method = 'registry'; registryPath = 'PENDING'; source = 'PENDING'; verified = $false }
}
$Obj | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $JsonPath -Encoding UTF8
Write-Output "[OK] Created: $JsonPath"
