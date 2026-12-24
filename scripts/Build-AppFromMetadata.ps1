<#
.SYNOPSIS
    Updates a target app's Invoke-AppDeployToolkit.ps1 from app.json and builds its .intunewin package.
.DESCRIPTION
    App Name:                  Pipeline Metadata-to-Package Builder
    Pipeline Phase:            Stage 3 - PSADT v4 Packaging & Wrapping
    PSADT Version:             4.1.8 (Tier B - verified template in C:\Intune-PSADT4-Pipeline\templates\PSADT4-Base)
    Install Behavior:          Read from app.json deployment.installBehavior (Tier B)
    Allow Available Uninstall: Read from app.json deployment.allowAvailableUninstall (Tier B)
    Device Restart Behavior:   Read from app.json deployment.deviceRestartBehavior (Tier B)
    Last Verified:             2026-12-09
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$AppFolderName,
    [Parameter()][string]$RootPath = 'C:\Intune-PSADT4-Pipeline',
    [Parameter()][string]$SetupFile = 'Invoke-AppDeployToolkit.exe',
    [Parameter()][switch]$AllowUnverifiedPlaceholders
)
$ErrorActionPreference = 'Stop'

$AppDir   = Join-Path -Path (Join-Path -Path $RootPath -ChildPath 'apps') -ChildPath $AppFolderName
$JsonPath = Join-Path -Path $AppDir -ChildPath 'app.json'
$Ps1Path  = Join-Path -Path $AppDir -ChildPath 'Invoke-AppDeployToolkit.ps1'
$OutDir   = Join-Path -Path $RootPath -ChildPath 'build'
$ToolExe  = Join-Path -Path $RootPath -ChildPath 'tools\IntuneWinAppUtil.exe'
$LogPath  = Join-Path -Path $RootPath -ChildPath "logs\build-$AppFolderName.log"

if (-not (Test-Path -LiteralPath $AppDir))   { throw "App folder not found: $AppDir" }
if (-not (Test-Path -LiteralPath $JsonPath)) { throw "app.json not found: $JsonPath" }
if (-not (Test-Path -LiteralPath $Ps1Path))  { throw "Invoke-AppDeployToolkit.ps1 not found: $Ps1Path" }
if (-not (Test-Path -LiteralPath $ToolExe))  { throw "IntuneWinAppUtil.exe not found: $ToolExe" }

$Meta = Get-Content -LiteralPath $JsonPath -Raw | ConvertFrom-Json

$Vendor       = [string]$Meta.vendor
$AppName      = [string]$Meta.name
$Version      = [string]$Meta.version
$InstallCmd   = [string]$Meta.packaging.installCommand
$UninstallCmd = [string]$Meta.packaging.uninstallCommand
$CmdSource    = if ($Meta.packaging.commandSource) { [string]$Meta.packaging.commandSource } else { [string]$Meta.packaging.source }
$InstallBehav = [string]$Meta.deployment.installBehavior
$AllowUninst  = [bool]$Meta.deployment.allowAvailableUninstall
$RestartBehav = [string]$Meta.deployment.deviceRestartBehavior
$RegPath      = [string]$Meta.detection.registryPath
$RegSource    = if ($Meta.detection.registrySource) { [string]$Meta.detection.registrySource } else { [string]$Meta.detection.source }
$CloseApps    = @()
if ($Meta.packaging.closeApps) { $CloseApps = @($Meta.packaging.closeApps) }

if (-not $AllowUnverifiedPlaceholders) {
    $CheckValues = @($InstallCmd, $UninstallCmd, $CmdSource, $RegPath, $RegSource)
    if ($CheckValues -match 'PENDING') {
        throw "app.json for '$AppFolderName' still contains PENDING placeholders. Populate verified Tier B values or pass -AllowUnverifiedPlaceholders for a dry-run build."
    }
}

function Split-CommandLine {
    param([Parameter(Mandatory)][string]$CommandLine)
    $Trimmed = $CommandLine.Trim()
    if ($Trimmed -match '^"([^"]+)"\s*(.*)$') {
        return [PSCustomObject]@{ FilePath = $Matches[1]; Arguments = $Matches[2].Trim() }
    }
    if ($Trimmed -match '^(\S+)\s*(.*)$') {
        return [PSCustomObject]@{ FilePath = $Matches[1]; Arguments = $Matches[2].Trim() }
    }
    throw "Unable to parse command line: $CommandLine"
}

function ConvertTo-PsSingleQuoted {
    param([string]$Text)
    if ($null -eq $Text) { return '''' }
    return "'{0}'" -f ($Text -replace "'", "''")
}

$InstParsed   = Split-CommandLine -CommandLine $InstallCmd
$UninstParsed = Split-CommandLine -CommandLine $UninstallCmd
$Today        = Get-Date -Format 'yyyy-MM-dd'
$Owner        = if ($Meta.governance -and $Meta.governance.owner) { [string]$Meta.governance.owner } else { 'Endpoint-Engineering' }

$ScriptText = Get-Content -LiteralPath $Ps1Path -Raw

$SessionUpdates = @{
    'AppVendor'       = ConvertTo-PsSingleQuoted $Vendor
    'AppName'         = ConvertTo-PsSingleQuoted $AppName
    'AppVersion'      = ConvertTo-PsSingleQuoted $Version
    'AppScriptDate'   = ConvertTo-PsSingleQuoted $Today
    'AppScriptAuthor' = ConvertTo-PsSingleQuoted $Owner
}
foreach ($Key in $SessionUpdates.Keys) {
    $Pattern = "(?m)^(\s*$Key\s*=\s*).*$"
    if ($ScriptText -match $Pattern) {
        $ScriptText = [regex]::Replace($ScriptText, $Pattern, "`$1$($SessionUpdates[$Key])")
    }
}

if ($CloseApps.Count -gt 0) {
    $CloseLiteral = "@($(( $CloseApps | ForEach-Object { ConvertTo-PsSingleQuoted $_ } ) -join ', '))"
} else {
    $CloseLiteral = '@()'
}
if ($ScriptText -match '(?m)^(\s*AppProcessesToClose\s*=\s*).*$') {
    $ScriptText = [regex]::Replace($ScriptText, '(?m)^(\s*AppProcessesToClose\s*=\s*).*$', "`$1$CloseLiteral")
}

$InstExeLiteral  = ConvertTo-PsSingleQuoted $InstParsed.FilePath
$InstArgsLiteral = ConvertTo-PsSingleQuoted $InstParsed.Arguments
$UninstExeLiteral  = ConvertTo-PsSingleQuoted $UninstParsed.FilePath
$UninstArgsLiteral = ConvertTo-PsSingleQuoted $UninstParsed.Arguments
$CmdSrcLiteral   = ConvertTo-PsSingleQuoted $CmdSource

if ($InstParsed.FilePath -like 'PENDING*') {
    $InstallBody = "    Write-ADTLogEntry -Message `"Dry-run placeholder install target ($InstExeLiteral); skipping Start-ADTProcess.`" -Source `$adtSession.InstallName"
} else {
    $InstallBody = @"
    `$InstallTarget = $InstExeLiteral
    if (-not [System.IO.Path]::IsPathRooted(`$InstallTarget) -and (Test-Path -LiteralPath (Join-Path -Path `$adtSession.DirFiles -ChildPath `$InstallTarget))) {
        `$InstallTarget = Join-Path -Path `$adtSession.DirFiles -ChildPath `$InstallTarget
    }
    `$InstallArgs = $InstArgsLiteral
    if ([string]::IsNullOrWhiteSpace(`$InstallArgs)) {
        `$InstallResult = Start-ADTProcess -FilePath `$InstallTarget -PassThru
    } else {
        `$InstallResult = Start-ADTProcess -FilePath `$InstallTarget -ArgumentList `$InstallArgs -PassThru
    }
    Write-ADTLogEntry -Message "Installer completed with exit code: `$(`$InstallResult.ExitCode)" -Source `$adtSession.InstallName
"@
}

if ($UninstParsed.FilePath -like 'PENDING*') {
    $UninstallBody = "    Write-ADTLogEntry -Message `"Dry-run placeholder uninstall target ($UninstExeLiteral); skipping Start-ADTProcess.`" -Source `$adtSession.InstallName"
} else {
    $UninstallBody = @"
    `$UninstallTarget = $UninstExeLiteral
    if (-not [System.IO.Path]::IsPathRooted(`$UninstallTarget) -and (Test-Path -LiteralPath (Join-Path -Path `$adtSession.DirFiles -ChildPath `$UninstallTarget))) {
        `$UninstallTarget = Join-Path -Path `$adtSession.DirFiles -ChildPath `$UninstallTarget
    }
    `$UninstallArgs = $UninstArgsLiteral
    if ([string]::IsNullOrWhiteSpace(`$UninstallArgs)) {
        `$UninstallResult = Start-ADTProcess -FilePath `$UninstallTarget -PassThru
    } else {
        `$UninstallResult = Start-ADTProcess -FilePath `$UninstallTarget -ArgumentList `$UninstallArgs -PassThru
    }
    Write-ADTLogEntry -Message "Uninstaller completed with exit code: `$(`$UninstallResult.ExitCode)" -Source `$adtSession.InstallName
"@
}

$InstallBlock = @"
    # BEGIN PIPELINE-MANAGED INSTALL (Synced from app.json on $Today) [VERIFY-PSADT4]
    # Intune Settings -> InstallBehavior: $InstallBehav | AllowAvailableUninstall: $AllowUninst | DeviceRestartBehavior: $RestartBehav
    # Command Source: $CmdSource | Detection Registry: $RegPath (Source: $RegSource)
    Write-ADTLogEntry -Message "Executing pipeline install command (Source: $CmdSrcLiteral)" -Source `$adtSession.InstallName

    # END PIPELINE-MANAGED INSTALL
"@

$UninstallBlock = @"
    # BEGIN PIPELINE-MANAGED UNINSTALL (Synced from app.json on $Today) [VERIFY-PSADT4]
    # Command Source: $CmdSource | Expected Registry Removal: $RegPath (Source: $RegSource)
    Write-ADTLogEntry -Message "Executing pipeline uninstall command (Source: $CmdSrcLiteral)" -Source `$adtSession.InstallName

    # END PIPELINE-MANAGED UNINSTALL
"@

function Set-ManagedRegion {
    param(
        [string]$SourceText,
        [string]$RegionName,
        [string]$FunctionMarker,
        [string]$NewBlock
    )
    $RegionPattern = "(?s)# BEGIN PIPELINE-MANAGED $RegionName.*?# END PIPELINE-MANAGED $RegionName"
    if ($SourceText -match $RegionPattern) {
        return [regex]::Replace($SourceText, $RegionPattern, $NewBlock.Trim())
    }
    $AnchorPattern = "(?m)(^\s*## <Perform $FunctionMarker tasks here>\s*$)"
    if ($SourceText -match $AnchorPattern) {
        return [regex]::Replace($SourceText, $AnchorPattern, "`$1`r`n$NewBlock")
    }
    throw "Could not find PSADT v4 anchor '## <Perform $FunctionMarker tasks here>' in Invoke-AppDeployToolkit.ps1."
}

$ScriptText = Set-ManagedRegion -SourceText $ScriptText -RegionName 'INSTALL'   -FunctionMarker 'Installation'   -NewBlock $InstallBlock
$ScriptText = Set-ManagedRegion -SourceText $ScriptText -RegionName 'UNINSTALL' -FunctionMarker 'Uninstallation' -NewBlock $UninstallBlock

$BackupPath = "$Ps1Path.bak"
if (-not (Test-Path -LiteralPath $BackupPath)) {
    Copy-Item -LiteralPath $Ps1Path -Destination $BackupPath -Force
}
Set-Content -LiteralPath $Ps1Path -Value $ScriptText -Encoding UTF8

$ParseErrors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($Ps1Path, [ref]$null, [ref]$ParseErrors)
if ($ParseErrors -and $ParseErrors.Count -gt 0) {
    $ErrMsgs = ($ParseErrors | ForEach-Object { $_.Message }) -join '; '
    throw "Syntax error in updated Invoke-AppDeployToolkit.ps1: $ErrMsgs"
}
Write-Output "[OK] Updated and syntax-verified: $Ps1Path"

$AppBuildDir = Join-Path -Path $OutDir -ChildPath $AppFolderName
New-Item -Path $AppBuildDir -ItemType Directory -Force | Out-Null
Get-ChildItem -LiteralPath $AppBuildDir -Filter '*.intunewin' -ErrorAction SilentlyContinue | Remove-Item -Force

$WrapArgs = @('-c', "`"$AppDir`"", '-s', "`"$SetupFile`"", '-o', "`"$AppBuildDir`"", '-q')
$Proc = Start-Process -FilePath $ToolExe -ArgumentList $WrapArgs -Wait -PassThru -NoNewWindow

$BuiltPkg = Get-ChildItem -LiteralPath $AppBuildDir -Filter '*.intunewin' | Select-Object -First 1
$Summary = "ExitCode=$($Proc.ExitCode) | App=$AppFolderName | InstallBehavior=$InstallBehav | AllowAvailableUninstall=$AllowUninst | RestartBehavior=$RestartBehav | Output=$($BuiltPkg.FullName) | Time=$(Get-Date -Format o)"
Set-Content -LiteralPath $LogPath -Value $Summary -Encoding UTF8

if ($Proc.ExitCode -ne 0 -or -not $BuiltPkg) {
    throw "IntuneWinAppUtil failed (ExitCode=$($Proc.ExitCode)). Check $LogPath"
}
Write-Output "[OK] Built package: $($BuiltPkg.FullName) ($($BuiltPkg.Length) bytes)"
