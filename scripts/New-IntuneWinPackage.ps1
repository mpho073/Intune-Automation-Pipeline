[CmdletBinding()]
param(
[string[]]$WingetId,
[string[]]$AppFolderName,
[switch]$ContinueOnError,
[switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PackageContentHash.ps1')
. (Join-Path $PSScriptRoot 'WrapperFreshness.ps1')
. (Join-Path $PSScriptRoot 'QueueContract.ps1')
. (Join-Path $PSScriptRoot 'SystemValidationEvidence.ps1')

function Get-IntuneRegistryDetection {
    param([Parameter(Mandatory)]$Detection)
    if ([string](Get-SafeProp -Target $Detection -Name 'method' -DefaultValue '') -ne 'registry') {
        throw 'Intune release guidance requires a registry detection rule.'
    }
    $Path = [string](Get-SafeProp -Target $Detection -Name 'registryPath' -DefaultValue '')
    $ValueName = [string](Get-SafeProp -Target $Detection -Name 'valueName' -DefaultValue '')
    $Expected = [string](Get-SafeProp -Target $Detection -Name 'expectedVersion' -DefaultValue '')
    if ($Path -notmatch '^(?i:HKLM|HKCU):\\' -or
        [string]::IsNullOrWhiteSpace($ValueName) -or [string]::IsNullOrWhiteSpace($Expected)) {
        throw 'Intune release guidance requires a complete HKLM or HKCU registry rule.'
    }
    $Is32 = $Path -match '^(?i:HKLM):\\SOFTWARE\\WOW6432Node\\'
    $Flag = $Detection.PSObject.Properties['check32BitOn64System']
    if ($null -ne $Flag -and ($Flag.Value -isnot [bool] -or $Flag.Value -ne $Is32)) {
        throw 'Detection registry path and check32BitOn64System conflict. Correct the rule and rerun Phase 3 and Phase 4.'
    }
    if ($Is32) { $Path = $Path -replace '^(?i:HKLM):\\SOFTWARE\\WOW6432Node\\', 'HKEY_LOCAL_MACHINE\SOFTWARE\' }
    elseif ($Path -match '^(?i:HKLM):\\') { $Path = $Path -replace '^(?i:HKLM):\\', 'HKEY_LOCAL_MACHINE\' }
    else { $Path = $Path -replace '^(?i:HKCU):\\', 'HKEY_CURRENT_USER\' }
    $Type = if ($ValueName -eq 'DisplayVersion') { 'Version comparison' }
        elseif ($ValueName -eq 'DisplayName') { 'String comparison' }
        else { 'Review value type in Intune' }
    return [PSCustomObject]@{
        KeyPath = $Path
        ValueName = $ValueName
        DetectionMethod = $Type
        Operator = 'Equals'
        ExpectedValue = $Expected
        Check32BitOn64System = $Is32
    }
}

$PipelineRoot = Split-Path -Path $PSScriptRoot -Parent
Set-Location -LiteralPath $PipelineRoot

$QueuePath   = Join-Path $PipelineRoot 'config\apps-queue.json'
$PackagesDir = Join-Path $PipelineRoot 'psadt-packages'
$BuildRoot   = Join-Path $PipelineRoot 'build'
New-Item -ItemType Directory -Path $BuildRoot -Force | Out-Null

if (-not (Test-Path -LiteralPath $QueuePath -PathType Leaf)) {
throw "Queue file not found at '$QueuePath'."
}

$ToolPath = Get-ChildItem -LiteralPath (Join-Path $PipelineRoot 'tools') -Filter 'IntuneWinAppUtil.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $ToolPath) {
throw "IntuneWinAppUtil.exe not found under '$PipelineRoot\tools'."
}

$Queue = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json
$Targets = @($Queue.apps)
if ($WingetId)      { $Targets = @($Targets | Where-Object { $_.wingetId -in $WingetId }) }
if ($AppFolderName) { $Targets = @($Targets | Where-Object { $_.folderName -in $AppFolderName }) }

if ($Targets.Count -eq 0) {
throw "No matching apps found in config\apps-queue.json for the specified filter."
}

$Summary = @()
$Failures = New-Object System.Collections.Generic.List[object]
$QueueDirty = $false
foreach ($App in $Targets) {
try {
Assert-AppVersionConsistency -App $App -Phase 'Phase 5'
$Folder = $App.folderName
if ([string]::IsNullOrWhiteSpace($Folder)) {
    throw "Application '$($App.wingetId)' is missing folderName. Run Check-WingetApp.ps1 first."
}
if ([string](Get-QueueContractProperty $App 'deploymentContext' 'system') -ne 'system') {
    throw "Gate blocked '$Folder': user-context validation is not supported. A real user-session test is required before packaging; SYSTEM evidence cannot replace it."
}
if (-not $App.vmVerified) {
    throw "Gate blocked '$Folder': vmVerified is not true. Complete Phase 4 VM validation first."
}

$PkgDir   = Join-Path $PackagesDir $Folder
Assert-CurrentWrapper -App $App -PackageDir $PkgDir
Assert-SystemValidationEvidence -App $App -PackageDir $PkgDir
$DetectionRule = Get-IntuneRegistryDetection -Detection $App.detection
$WrapperManifest = Get-Content -LiteralPath (Join-Path $PkgDir 'psadt-package.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$WrapperHash = [string]$WrapperManifest.packageContentSha256
$SetupExe = Join-Path $PkgDir 'Invoke-AppDeployToolkit.exe'
if (-not (Test-Path -LiteralPath $SetupExe)) {
    throw "PSADT setup executable not found at '$SetupExe'. Run New-PsadtPackage.ps1 first."
}

$OutDir = Join-Path $BuildRoot $Folder
$ExpectedBuiltFilePath = Join-Path $OutDir "$Folder.intunewin"
$BuiltFile = Get-ChildItem -LiteralPath $OutDir -Filter '*.intunewin' -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
$PackageScript = Join-Path $PkgDir 'Invoke-AppDeployToolkit.ps1'
$PackageTime = if (Test-Path -LiteralPath $PackageScript -PathType Leaf) { (Get-Item -LiteralPath $PackageScript).LastWriteTime } else { [datetime]::MinValue }
$IntuneMeta = Get-SafeProp -Target $App -Name 'intuneWinPackage'
$RecordedWrapperHash = if ($null -ne $IntuneMeta) { [string](Get-SafeProp -Target $IntuneMeta -Name 'wrapperContentSha256' -DefaultValue '') } else { '' }
$RecordedPackageHash = if ($null -ne $IntuneMeta) { [string](Get-SafeProp -Target $IntuneMeta -Name 'sha256' -DefaultValue '') } else { '' }
$BuiltHash = if ($BuiltFile) { (Get-FileHash -LiteralPath $BuiltFile.FullName -Algorithm SHA256).Hash } else { '' }
if (-not $Force -and $BuiltFile -and $BuiltFile.LastWriteTime -ge $PackageTime -and
    $RecordedWrapperHash -eq $WrapperHash -and -not [string]::IsNullOrWhiteSpace($RecordedPackageHash) -and $RecordedPackageHash -eq $BuiltHash) {
    if ($BuiltFile.FullName -ne $ExpectedBuiltFilePath) {
        Move-Item -LiteralPath $BuiltFile.FullName -Destination $ExpectedBuiltFilePath -Force
        $BuiltFile = Get-Item -LiteralPath $ExpectedBuiltFilePath
    }
    $Summary += [PSCustomObject]@{
        FolderName           = $Folder
        AppName              = $App.name
        Version              = $App.version
        DeploymentContext    = [string](Get-QueueContractProperty $App 'deploymentContext' $App.installBehavior)
        InstallBehavior      = $App.installBehavior
        AllowAvailableUninst = $App.allowAvailableUninstall
        RestartBehavior      = $App.deviceRestartBehavior
        IntuneWinPath        = $BuiltFile.FullName
        DetectionRule        = $DetectionRule
    }
    $IntuneMeta = if ($null -ne $App.PSObject.Properties['intuneWinPackage']) { $App.intuneWinPackage } else { $null }
    if ($null -eq $IntuneMeta) {
        $IntuneMeta = [PSCustomObject]@{}
        $App | Add-Member -NotePropertyName 'intuneWinPackage' -NotePropertyValue $IntuneMeta
    }
    $IntuneMeta | Add-Member -NotePropertyName 'fileName' -NotePropertyValue $BuiltFile.Name -Force
    $IntuneMeta | Add-Member -NotePropertyName 'filePath' -NotePropertyValue $BuiltFile.FullName -Force
    $IntuneMeta | Add-Member -NotePropertyName 'sha256' -NotePropertyValue ((Get-FileHash -LiteralPath $BuiltFile.FullName -Algorithm SHA256).Hash) -Force
    $IntuneMeta | Add-Member -NotePropertyName 'wrapperContentSha256' -NotePropertyValue $WrapperHash -Force
    $IntuneMeta | Add-Member -NotePropertyName 'recordedAt' -NotePropertyValue (Get-Date -Format o) -Force
    $QueueDirty = $true
    continue
}
if ($Force -and (Test-Path -LiteralPath $OutDir)) {
    Remove-Item -LiteralPath $OutDir -Recurse -Force
}
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
Get-ChildItem -LiteralPath $OutDir -Filter '*.intunewin' -File -ErrorAction SilentlyContinue | Remove-Item -Force

& $ToolPath.FullName -c $PkgDir -s 'Invoke-AppDeployToolkit.exe' -o $OutDir -q | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "IntuneWinAppUtil.exe failed for '$Folder' with exit code $LASTEXITCODE."
}

$BuiltFile = Get-ChildItem -LiteralPath $OutDir -Filter '*.intunewin' -File | Select-Object -First 1
if (-not $BuiltFile) {
    throw "No .intunewin file produced in '$OutDir'."
}
if ($BuiltFile.FullName -ne $ExpectedBuiltFilePath) {
    Move-Item -LiteralPath $BuiltFile.FullName -Destination $ExpectedBuiltFilePath -Force
    $BuiltFile = Get-Item -LiteralPath $ExpectedBuiltFilePath
}

$IntuneMeta = if ($null -ne $App.PSObject.Properties['intuneWinPackage']) { $App.intuneWinPackage } else { $null }
if ($null -eq $IntuneMeta) {
    $IntuneMeta = [PSCustomObject]@{}
    $App | Add-Member -NotePropertyName 'intuneWinPackage' -NotePropertyValue $IntuneMeta
}
$IntuneMeta | Add-Member -NotePropertyName 'fileName' -NotePropertyValue $BuiltFile.Name -Force
$IntuneMeta | Add-Member -NotePropertyName 'filePath' -NotePropertyValue $BuiltFile.FullName -Force
$IntuneMeta | Add-Member -NotePropertyName 'sha256' -NotePropertyValue ((Get-FileHash -LiteralPath $BuiltFile.FullName -Algorithm SHA256).Hash) -Force
$IntuneMeta | Add-Member -NotePropertyName 'wrapperContentSha256' -NotePropertyValue $WrapperHash -Force
$IntuneMeta | Add-Member -NotePropertyName 'recordedAt' -NotePropertyValue (Get-Date -Format o) -Force
$QueueDirty = $true

$Summary += [PSCustomObject]@{
    FolderName           = $Folder
    AppName              = $App.name
    Version              = $App.version
    DeploymentContext    = [string](Get-QueueContractProperty $App 'deploymentContext' $App.installBehavior)
    InstallBehavior      = $App.installBehavior
    AllowAvailableUninst = $App.allowAvailableUninstall
    RestartBehavior      = $App.deviceRestartBehavior
    IntuneWinPath        = $BuiltFile.FullName
    DetectionRule        = $DetectionRule
}
} catch {
    $FailureMessage = "Phase 5 blocked or failed for '$($App.wingetId)': $($_.Exception.Message)"
    if (-not $ContinueOnError) { throw $FailureMessage }
    Write-Warning $FailureMessage
    $Failures.Add([PSCustomObject]@{ WingetId = $App.wingetId; Reason = $_.Exception.Message })
}
}

if ($QueueDirty) {
    $LogsDir = Join-Path $PipelineRoot 'logs'
    [void](New-Item -ItemType Directory -Path $LogsDir -Force)
    $Queue.updatedAt = Get-Date -Format o
    $Backup = Join-Path $LogsDir ("apps-queue-pre-p5-" + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.json.bak')
    Copy-Item -LiteralPath $QueuePath -Destination $Backup -Force
    $Queue | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
}

Write-Output "`n=== Intune Win32 Release Summary ==="
$Summary | Format-Table -Property FolderName,AppName,Version,DeploymentContext,InstallBehavior,AllowAvailableUninst,RestartBehavior,IntuneWinPath -AutoSize
foreach ($Item in $Summary) {
    Write-Output "`nManual Intune registry detection for $($Item.FolderName) (not uploaded):"
    $Item.DetectionRule | Format-List KeyPath,ValueName,DetectionMethod,Operator,ExpectedValue,Check32BitOn64System
}
if ($Failures.Count -gt 0) {
    Write-Output "`n=== Phase 5: Applications needing attention ==="
    $Failures | Format-Table -Wrap -AutoSize
    throw "Phase 5 incomplete: $($Failures.Count) app(s) were blocked or failed. Successful packages are listed above."
}
