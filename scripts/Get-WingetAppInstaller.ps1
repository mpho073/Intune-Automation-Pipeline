[CmdletBinding()]
param(
    [string[]]$WingetId,
    [string[]]$AppFolderName,
    [switch]$Force,
    [switch]$RefreshMissing
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PipelineRoot = Split-Path -Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'OnboardingCompatibility.ps1')
. (Join-Path $PSScriptRoot 'QueueContract.ps1')
Set-Location -LiteralPath $PipelineRoot

$QueuePath = Join-Path $PipelineRoot 'config\apps-queue.json'
$DownloadsDir = Join-Path $PipelineRoot 'winget-downloads'
$PackagesDir = Join-Path $PipelineRoot 'psadt-packages'
$LogsDir = Join-Path $PipelineRoot 'logs'
New-Item -ItemType Directory -Path $DownloadsDir -Force | Out-Null
New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null

if (-not (Test-Path -LiteralPath $QueuePath -PathType Leaf)) {
    throw "Queue file not found at '$QueuePath'."
}
if ($null -eq (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
    throw 'winget.exe not found in PATH.'
}

$Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
$Targets = @($Queue.apps)
if ($WingetId) { $Targets = @($Targets | Where-Object { $_.wingetId -in $WingetId }) }
if ($AppFolderName) { $Targets = @($Targets | Where-Object { $_.folderName -in $AppFolderName }) }
if ($Targets.Count -eq 0) {
    throw 'No matching apps found in config\apps-queue.json for the specified filter.'
}

function Get-PropertyValue {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $Property = $Object.PSObject.Properties[$Name]
    if ($null -eq $Property -or $null -eq $Property.Value) { return $Default }
    return $Property.Value
}
function Test-ArtifactBoundDiagnosticDetection {
    param($Detection, [string]$InstallerHash, [string]$ProductCode, [string]$ProductVersion)
    $Observation = Get-PropertyValue $Detection 'diagnosticObservation'
    $Evidence = Get-PropertyValue $Detection 'evidence'
    $VersionEvidence = Get-PropertyValue $Detection 'versionEvidence'
    $Path = [string](Get-PropertyValue $Detection 'registryPath' '')
    $View = [string](Get-PropertyValue $Observation 'registryView' '')
    $Root = switch ($View) {
        '32-bit' { 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; break }
        '64-bit' { 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; break }
        default { return $false }
    }
    return $InstallerHash -match '^[A-Fa-f0-9]{64}$' -and
        $ProductCode -match '^\{[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}$' -and
        [string](Get-PropertyValue $Detection 'method' '') -eq 'registry' -and
        $Path -ieq "$Root\$ProductCode" -and
        (Get-PropertyValue $Detection 'check32BitOn64System') -is [bool] -and
        (Get-PropertyValue $Detection 'check32BitOn64System') -eq ($View -eq '32-bit') -and
        [string](Get-PropertyValue $Detection 'valueName' '') -ceq 'DisplayVersion' -and
        [string](Get-PropertyValue $Detection 'expectedVersion' '') -ceq $ProductVersion -and
        [string](Get-PropertyValue $Observation 'valueName' '') -ceq 'DisplayVersion' -and
        [string](Get-PropertyValue $Observation 'observedValue' '') -ceq $ProductVersion -and
        [string](Get-PropertyValue $Observation 'sid' '') -ceq 'S-1-5-18' -and
        [string](Get-PropertyValue $Observation 'installerSha256' '') -ieq $InstallerHash -and
        (Get-PropertyValue $Observation 'fullPhase4Pass') -ceq $false -and
        [string](Get-PropertyValue $Evidence 'installerSha256' '') -ieq $InstallerHash -and
        [string](Get-PropertyValue $Evidence 'value' '') -ieq $Path -and
        [string](Get-PropertyValue $VersionEvidence 'installerSha256' '') -ieq $InstallerHash -and
        [string](Get-PropertyValue $VersionEvidence 'value' '') -ceq $ProductVersion
}
function Write-Phase2Summary {
    param([object[]]$Rows, [int]$Width = 100)
    $Width = [Math]::Max(80, [Math]::Min(120, $Width))
    Write-Host ''
    Write-Host ('+' + ('-' * ($Width - 2)) + '+')
    Write-Host ('| ' + 'PHASE 2 - INSTALLER DOWNLOAD AND INTEGRITY'.PadRight($Width - 4) + ' |')
    Write-Host ('+' + ('-' * ($Width - 2)) + '+')
    Write-Host ('{0} {1} {2} {3}' -f 'App ID'.PadRight(32), 'Version'.PadRight(15), 'Installer'.PadRight(9), 'Status')
    Write-Host ('-' * $Width)
    foreach ($Row in $Rows) {
        $Id = [string]$Row.App
        $Version = [string]$Row.Version
        if ($Id.Length -gt 32 -or $Version.Length -gt 15) {
            Write-Host $Id
            Write-Host ("  Version: $Version")
            $Id = ''; $Version = ''
        }
        Write-Host ('{0} {1} {2} {3}' -f $Id.PadRight(32), $Version.PadRight(15), ([string]$Row.Architecture).PadRight(9), $Row.Status)
    }
    Write-Host ''
    Write-Host 'ISSUES AND NEXT ACTIONS (separate from download and hash results)'
    $HasIssues = $false
    foreach ($Row in $Rows) {
        foreach ($Issue in @($Row.Issues | Where-Object { $_ })) {
            $HasIssues = $true
            Write-Host ("  $($Row.App):")
            $Line = ''
            foreach ($Word in ($Issue -split '\s+')) {
                if (-not $Word) { continue }
                if ($Line -and ($Line.Length + $Word.Length + 1) -gt ($Width - 4)) {
                    Write-Host ("    $Line")
                    $Line = $Word
                } elseif ($Line) { $Line += " $Word" } else { $Line = $Word }
                while ($Line.Length -gt ($Width - 4)) {
                    Write-Host ('    ' + $Line.Substring(0, $Width - 4))
                    $Line = $Line.Substring($Width - 4)
                }
            }
            if ($Line) { Write-Host ("    $Line") }
        }
    }
    if (-not $HasIssues) { Write-Host '  None recorded.' }
}
function Test-PathWithinDirectory {
    param([string]$Path, [string]$Directory)
    $FullPath = [System.IO.Path]::GetFullPath($Path)
    $FullDirectory = [System.IO.Path]::GetFullPath($Directory).TrimEnd('\') + '\'
    return $FullPath.StartsWith($FullDirectory, [System.StringComparison]::OrdinalIgnoreCase)
}

function Save-QueueSafely {
    param($QueueObject, [string]$Path, [string]$BackupDir)
    $Json = ConvertTo-Json -InputObject $QueueObject -Depth 30
    $null = ConvertFrom-Json -InputObject $Json -ErrorAction Stop
    $Parent = Split-Path -Parent $Path
    $Temp = Join-Path $Parent ('.apps-queue-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $Backup = Join-Path $BackupDir ('apps-queue-pre-p2-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.json.bak')
    try {
        [System.IO.File]::WriteAllText($Temp, $Json, (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::Replace($Temp, $Path, $Backup)
    } finally {
        if (Test-Path -LiteralPath $Temp) { Remove-Item -LiteralPath $Temp -Force }
    }
}

function Get-InstallerFile {
    param([string]$Directory)
    return Get-ChildItem -LiteralPath $Directory -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in @('.exe', '.msi') -and $_.Length -gt 0 } |
        Sort-Object @{ Expression = 'LastWriteTime'; Descending = $true }, @{ Expression = 'Length'; Descending = $true } |
        Select-Object -First 1
}

function New-ArtifactArchive {
    param(
        [Parameter(Mandatory)]$Application,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$SourceHash,
        [Parameter(Mandatory)][string]$SourceVersion,
        [Parameter(Mandatory)][string]$SourceVersionBasis,
        [Parameter(Mandatory)][string]$SourceFolder
    )
    $ArchiveRoot = Join-Path $PipelineRoot 'archive\winget-downloads'
    $SafeId = [string]$Application.wingetId -replace '[^A-Za-z0-9._-]', '-'
    $ArchiveDir = Join-Path $ArchiveRoot (Join-Path $SafeId ((Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + [guid]::NewGuid().ToString('N')))
    New-Item -ItemType Directory -Path $ArchiveDir -Force | Out-Null
    $ArchivedFile = Join-Path $ArchiveDir ([System.IO.Path]::GetFileName($SourcePath))
    Copy-Item -LiteralPath $SourcePath -Destination $ArchivedFile
    $ArchivedHash = (Get-FileHash -LiteralPath $ArchivedFile -Algorithm SHA256).Hash
    if ($ArchivedHash -ne $SourceHash) {
        throw "Archived installer hash verification failed for '$($Application.wingetId)'. Original source was preserved at '$SourcePath'."
    }
    $Manifest = [PSCustomObject]@{
        wingetId = [string]$Application.wingetId
        version = $SourceVersion
        versionBasis = $SourceVersionBasis
        folderName = $SourceFolder
        originalPath = $SourcePath
        fileName = [System.IO.Path]::GetFileName($SourcePath)
        sizeBytes = (Get-Item -LiteralPath $ArchivedFile).Length
        sha256 = $ArchivedHash
        archivedAt = Get-Date -Format o
    }
    $Manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $ArchiveDir 'manifest.json') -Encoding UTF8
    return [PSCustomObject]@{
        Directory = $ArchiveDir
        FilePath = $ArchivedFile
        ManifestPath = (Join-Path $ArchiveDir 'manifest.json')
    }
}

function Move-StaleBuildToArchive {
    param([string]$FolderName, [string]$WingetPackageId)
    $BuildPath = Join-Path $PipelineRoot "build\$FolderName"
    if (-not (Test-Path -LiteralPath $BuildPath -PathType Container)) { return $null }
    $SafeId = $WingetPackageId -replace '[^A-Za-z0-9._-]', '-'
    $ArchiveParent = Join-Path (Join-Path $PipelineRoot 'archive\stale-builds') $SafeId
    New-Item -ItemType Directory -Path $ArchiveParent -Force | Out-Null
    $ArchivePath = Join-Path $ArchiveParent ((Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + [guid]::NewGuid().ToString('N'))
    Move-Item -LiteralPath $BuildPath -Destination $ArchivePath | Out-Null
    return $ArchivePath
}

function Get-MsiProperties {
    param([string]$MsiPath)
    $Installer = $null
    $Db = $null
    try {
        $Installer = New-Object -ComObject WindowsInstaller.Installer
        $Db = $Installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $Installer, @($MsiPath, 0))
        $Props = @{}
        foreach ($PropName in @('ProductCode', 'ProductVersion', 'ProductName', 'Manufacturer')) {
            $View = $null
            $Rec = $null
            try {
                $View = $Db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $Db, @("SELECT `Value` FROM `Property` WHERE `Property`='$PropName'"))
                $View.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $View, $null) | Out-Null
                $Rec = $View.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $View, $null)
                if ($Rec) {
                    $Props[$PropName] = $Rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $Rec, 1)
                }
            } finally {
                if ($Rec) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($Rec) }
                if ($View) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($View) }
            }
        }
        return [PSCustomObject]$Props
    } catch {
        return $null
    } finally {
        if ($Db) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($Db) }
        if ($Installer) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($Installer) }
    }
}

$RefreshIds = @($Targets | Where-Object {
    $Discovery = Get-PropertyValue $_ 'discovery'
    $Status = [string](Get-PropertyValue $Discovery 'status' '')
    $Approved = [string](Get-PropertyValue $_ 'version' '')
    $Latest = [string](Get-PropertyValue $Discovery 'latestVersion' '')
    -not [string]::IsNullOrWhiteSpace($Approved) -and (
        $null -eq (Get-PropertyValue $Discovery 'selectedInstaller') -or
        (Get-PropertyValue (Get-PropertyValue $Discovery 'manifestMetadata') 'parserVersion' 0) -ne 3 -or
        ($Status -eq 'Current' -and $Latest -ne $Approved) -or
        ($Status -eq 'UpdateAvailable' -and ($Latest -eq $Approved -or [string]::IsNullOrWhiteSpace($Latest))) -or
        (-not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $_ 'approvedInstallerFilename' '')) -and
            [string](Get-PropertyValue (Get-PropertyValue (Get-PropertyValue $_ 'discovery') 'selectedInstaller') 'installerUrl' '') -notmatch (
                [regex]::Escape([string](Get-PropertyValue $_ 'approvedInstallerFilename' '')) + '($|/download)'
            ))
    )
} | ForEach-Object { [string]$_.wingetId })
$RefreshErrors = @{}
foreach ($Id in $RefreshIds) {
    Write-Host "[Phase 2] ${Id}: refreshing Phase 1 installer selection for the approved version."
    try {
        & (Join-Path $PSScriptRoot 'Check-WingetApp.ps1') -WingetId $Id
    } catch {
        $RefreshErrors[$Id] = $_.Exception.Message
    }
}
if ($RefreshIds.Count -gt 0) {
    $Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $Targets = @($Queue.apps)
    if ($WingetId) { $Targets = @($Targets | Where-Object { $_.wingetId -in $WingetId }) }
    if ($AppFolderName) { $Targets = @($Targets | Where-Object { $_.folderName -in $AppFolderName }) }
    if ($Targets.Count -eq 0) { throw 'No matching apps remain after refreshing discovery.' }
}

$Results = @()
$SelectionFailures = New-Object System.Collections.Generic.List[object]
$SummaryRows = New-Object System.Collections.Generic.List[object]
foreach ($RequestedId in @($WingetId)) {
    if ($RequestedId -and @($Queue.apps | Where-Object { $_.wingetId -eq $RequestedId }).Count -eq 0) {
        $SelectionFailures.Add([PSCustomObject]@{ App = $RequestedId; Reason = 'Requested WinGet ID is not in the queue.' })
        $SummaryRows.Add([PSCustomObject]@{ App=$RequestedId; Version=''; Architecture=''; Status='Blocked'; Issues=@('Requested WinGet ID is not in the queue.') })
    }
}
foreach ($RequestedFolder in @($AppFolderName)) {
    if ($RequestedFolder -and @($Queue.apps | Where-Object { $_.folderName -eq $RequestedFolder }).Count -eq 0) {
        $SelectionFailures.Add([PSCustomObject]@{ App = $RequestedFolder; Reason = 'Requested app folder is not in the queue.' })
        $SummaryRows.Add([PSCustomObject]@{ App=$RequestedFolder; Version=''; Architecture=''; Status='Blocked'; Issues=@('Requested app folder is not in the queue.') })
    }
}
$AppIndex = 0
$TargetIds = @($Targets | ForEach-Object { [string]$_.wingetId })
foreach ($AppLabel in $TargetIds) {
    $AppIndex++
    $ApprovedVersion = ''
    $ManifestArchitecture = ''
    $Issues = New-Object System.Collections.Generic.List[string]
    Write-Host "[Phase 2][$AppIndex/$($Targets.Count)] ${AppLabel}: checking approved version and cached installer."
    try {
    $Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $MatchedApps = @($Queue.apps | Where-Object { $_.wingetId -ceq $AppLabel })
    if ($MatchedApps.Count -ne 1) { throw "Expected one queue entry for '$AppLabel'; found $($MatchedApps.Count)." }
    $App = $MatchedApps[0]
    if ($RefreshErrors.ContainsKey($AppLabel)) {
        throw "Phase 1 refresh failed: $($RefreshErrors[$AppLabel])"
    }
    $Discovery = Get-PropertyValue $App 'discovery'
    $DiscoveryStatus = [string](Get-PropertyValue $Discovery 'status' '')
    $DiscoveredVersion = [string](Get-PropertyValue $Discovery 'latestVersion' '')
    $ApprovedVersion = [string](Get-PropertyValue $App 'version' '')
    if ([string]::IsNullOrWhiteSpace($ApprovedVersion) -or
        ($DiscoveryStatus -ne 'Current' -and $DiscoveryStatus -ne 'UpdateAvailable') -or
        ($DiscoveryStatus -eq 'Current' -and $DiscoveredVersion -ne $ApprovedVersion) -or
        ($DiscoveryStatus -eq 'UpdateAvailable' -and ($DiscoveredVersion -eq $ApprovedVersion -or [string]::IsNullOrWhiteSpace($DiscoveredVersion)))) {
        throw "Download blocked for '$($App.wingetId)': rerun Phase 1 for the approved version (status='$DiscoveryStatus', approved='$ApprovedVersion', discovered='$DiscoveredVersion')."
    }
    $ManifestMetadata = Get-PropertyValue $Discovery 'manifestMetadata'
    $SelectedInstaller = Get-PropertyValue $Discovery 'selectedInstaller'
    $ManifestUrl = [string](Get-PropertyValue $ManifestMetadata 'source' '')
    if ([string](Get-PropertyValue $ManifestMetadata 'packageIdentifier' '') -cne [string]$App.wingetId -or
        [string](Get-PropertyValue $ManifestMetadata 'packageVersion' '') -cne $ApprovedVersion -or
        $ManifestUrl -notmatch '^https://raw\.githubusercontent\.com/microsoft/winget-pkgs/') {
        throw "Download blocked for '$($App.wingetId)': Phase 1 has no exact-version official installer-manifest evidence. Rerun Check-WingetApp.ps1."
    }
    if ($null -eq $SelectedInstaller) {
        $CandidateSummary = @((Get-PropertyValue $ManifestMetadata 'installerCandidates' @()) | ForEach-Object {
            "$($_.architecture)/$($_.scope)"
        }) -join ', '
        $Reason = "No unambiguous compatible installer matches target architecture '$([string](Get-PropertyValue $App 'architecture' ''))' and install behavior '$([string](Get-PropertyValue $App 'installBehavior' ''))'. Manifest candidates: $CandidateSummary. Review scope and recorded installer hash; deployment scope was not changed."
        throw $Reason
    }
    $ExpectedArchitecture = [string](Get-PropertyValue $App 'architecture' '')
    $ExpectedScope = switch -Regex ([string](Get-PropertyValue $App 'installBehavior' '')) {
        '^(?i:system)$' { 'machine'; break }
        '^(?i:user)$' { 'user'; break }
        default { '' }
    }
    $ManifestArchitecture = [string](Get-PropertyValue $SelectedInstaller 'architecture' '')
    $ManifestScope = [string](Get-PropertyValue $SelectedInstaller 'scope' '')
    $ManifestHash = [string](Get-PropertyValue $SelectedInstaller 'installerSha256' '')
    if (-not (Test-CompatibleInstallerArchitecture -TargetArchitecture $ExpectedArchitecture -InstallerArchitecture $ManifestArchitecture) -or
        $ManifestScope -notin @('machine', 'user') -or
        $ManifestHash -notmatch '^[A-Fa-f0-9]{64}$') {
        throw "Download blocked for '$($App.wingetId)': selected installer architecture, scope, or SHA-256 does not match the approved app settings."
    }
    $ScopeReviewNeeded = [string]::IsNullOrWhiteSpace($ExpectedScope) -or $ManifestScope -ne $ExpectedScope
    if ($ScopeReviewNeeded) {
        $RequestedScopeLabel = if ($ExpectedScope) { $ExpectedScope } else { 'unspecified' }
        throw "Selected installer is $ManifestScope-scope but requested scope is $RequestedScopeLabel. Provide a compatible $RequestedScopeLabel-scope installer and source; deployment scope was not changed."
    }
    $TemplateInput = Get-PropertyValue $App 'userApprovedTemplate'
    $ManifestProductCode = [string](Get-PropertyValue $SelectedInstaller 'productCode' '')
    $GuidPattern = '\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}'
    if ($ManifestProductCode -match "^$GuidPattern$" -and $null -ne $TemplateInput) {
        foreach ($Identity in @(
            @('uninstall command', [string](Get-PropertyValue $TemplateInput 'uninstallCommand' '')),
            @('detection key', [string](Get-PropertyValue $TemplateInput 'registryPath' ''))
        )) {
            $UserGuid = [regex]::Match($Identity[1], $GuidPattern)
            if ($UserGuid.Success -and $UserGuid.Value -ine $ManifestProductCode) {
                $Issues.Add("User-supplied $($Identity[0]) ProductCode $($UserGuid.Value) differs from selected manifest ProductCode $ManifestProductCode. Verify component and artifact identity; neither code was substituted.")
            }
        }
    }

    $NewFolderName = if ($DiscoveryStatus -eq 'UpdateAvailable') {
        $PinnedFolder = [string](Get-PropertyValue $App 'folderName' '')
        if (-not $PinnedFolder.EndsWith("-$ApprovedVersion", [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Download blocked for '$($App.wingetId)': the existing folder does not identify approved version '$ApprovedVersion'; resolve the folder before continuing."
        }
        $PinnedFolder
    } else { [string](Get-PropertyValue $Discovery 'proposedFolderName' '') }
    if ($NewFolderName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        throw "Download blocked for '$($App.wingetId)': Phase 1 has no safe proposedFolderName. Rerun Check-WingetApp.ps1."
    }
    foreach ($OtherApp in @($Queue.apps | Where-Object { $_.wingetId -ne $App.wingetId })) {
        $OtherDiscovery = Get-PropertyValue $OtherApp 'discovery'
        foreach ($OtherFolder in @(
            [string](Get-PropertyValue $OtherApp 'folderName' ''),
            [string](Get-PropertyValue $OtherDiscovery 'proposedFolderName' '')
        )) {
            if ($OtherFolder -and [string]::Equals($OtherFolder, $NewFolderName, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Download blocked for '$($App.wingetId)': proposed folder '$NewFolderName' is already used or proposed by '$($OtherApp.wingetId)'."
            }
        }
    }
    $OldFolderName = [string](Get-PropertyValue $App 'folderName' '')
    $OldPackage = Get-PropertyValue $App 'psadtPackage'
    $FolderChanged = -not [string]::IsNullOrWhiteSpace($OldFolderName) -and
        -not [string]::Equals($OldFolderName, $NewFolderName, [System.StringComparison]::OrdinalIgnoreCase)
    $DestDir = Join-Path $DownloadsDir $NewFolderName
    $Artifact = Get-PropertyValue $App 'downloadedArtifact'
    $RecordedHash = [string](Get-PropertyValue $Artifact 'sha256' '')
    $RecordedFile = [string](Get-PropertyValue $Artifact 'fileName' '')
    $RecordedPath = [string](Get-PropertyValue $Artifact 'filePath' '')
    $RecordedVersion = [string](Get-PropertyValue $Artifact 'version' '')
    $RecordedVersionBasis = 'downloadedArtifact.version'
    if ([string]::IsNullOrWhiteSpace($RecordedVersion)) {
        if ($OldFolderName -match '-(?<Version>[0-9][A-Za-z0-9.+_-]*)$') {
            $RecordedVersion = $Matches.Version
            $RecordedVersionBasis = 'inferred from prior folderName suffix'
        } else {
            $RecordedVersion = 'unknown (legacy metadata)'
            $RecordedVersionBasis = 'unavailable in legacy metadata'
        }
    }
    $PreviousFile = $null
    $PreviousHash = ''

    Write-Host "[Phase 2][$AppIndex/$($Targets.Count)] ${AppLabel}: validating prior installer metadata and SHA-256."
    if ($null -ne $Artifact) {
        if ($RecordedHash -notmatch '^[0-9A-Fa-f]{64}$' -or [string]::IsNullOrWhiteSpace($RecordedPath)) {
            throw "Download blocked for '$($App.wingetId)': prior artifact metadata is incomplete; refusing to replace an unverified source."
        }
        if (-not (Test-PathWithinDirectory -Path $RecordedPath -Directory $DownloadsDir)) {
            throw "Download blocked for '$($App.wingetId)': prior artifact path is outside winget-downloads; refusing to archive or remove it."
        }
        if (-not (Test-Path -LiteralPath $RecordedPath -PathType Leaf)) {
            if ($RefreshMissing) {
                $BackupDir = Join-Path $PipelineRoot 'config\backups'
                New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
                $BackupFile = Join-Path $BackupDir ("apps-queue-pre-refresh-missing-" + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.json.bak')
                Copy-Item -LiteralPath $QueuePath -Destination $BackupFile -Force
                Write-Warning "[Phase 2] RefreshMissing enabled: clearing stale downloadedArtifact for '$($App.wingetId)' (missing at '$RecordedPath'); backup saved to '$BackupFile'."
                $App.PSObject.Properties.Remove('downloadedArtifact')
                return
            }
            throw "Download blocked for '$($App.wingetId)': recorded prior installer is missing at '$RecordedPath'. Re-run with -RefreshMissing to back up the queue and re-download."
        }
        $PreviousFile = Get-Item -LiteralPath $RecordedPath
        $PreviousHash = (Get-FileHash -LiteralPath $RecordedPath -Algorithm SHA256).Hash
        if ($PreviousHash -ne $RecordedHash) {
            throw "Download blocked for '$($App.wingetId)': prior installer SHA-256 does not match the queue; source was preserved."
        }
        if ($RecordedFile -and $PreviousFile.Name -ne $RecordedFile) {
            throw "Download blocked for '$($App.wingetId)': prior installer filename does not match the queue; source was preserved."
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($OldFolderName)) {
        $UnrecordedDir = Join-Path $DownloadsDir $OldFolderName
        $UnrecordedFiles = @(Get-ChildItem -LiteralPath $UnrecordedDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @('.exe', '.msi') -and $_.Length -gt 0 })
        if ($UnrecordedFiles.Count -gt 0) {
            throw "Download blocked for '$($App.wingetId)': an installer exists in '$UnrecordedDir' but has no verified queue hash."
        }
    }

    $ExistingMatchesQueue = $false
    $ExistingFile = $null
    $ArchiveInfo = $null
    if (-not $Force -and $RecordedVersion -eq $ApprovedVersion -and $RecordedHash -eq $ManifestHash -and $RecordedPath -and
        (Test-Path -LiteralPath $RecordedPath -PathType Leaf) -and
        (Test-PathWithinDirectory -Path $RecordedPath -Directory $DestDir)) {
        $ExistingFile = Get-Item -LiteralPath $RecordedPath
        $ExistingHash = (Get-FileHash -LiteralPath $RecordedPath -Algorithm SHA256).Hash
        $ExistingMatchesQueue = $ExistingHash -eq $RecordedHash -and
            $ExistingFile.Name -eq $RecordedFile -and
            [System.IO.Path]::GetFullPath($ExistingFile.DirectoryName) -eq [System.IO.Path]::GetFullPath($DestDir)
    }

    if ($ExistingMatchesQueue) {
        $Action = 'Reused'
        $Hash = $RecordedHash
        $MsiMeta = if ($ExistingFile.Extension -ieq '.msi') { Get-MsiProperties -MsiPath $ExistingFile.FullName } else { $null }
        $ArtifactChanged = $false
        $VersionChanged = $false
        $ContentChanged = $false
        Write-Host "[Phase 2][$AppIndex/$($Targets.Count)] ${AppLabel}: reusing hash-verified installer '$($ExistingFile.Name)'."
    } else {
        Write-Host "[Phase 2][$AppIndex/$($Targets.Count)] ${AppLabel}: checking target for unverified files before download."
        $TargetFiles = @(Get-ChildItem -LiteralPath $DestDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @('.exe', '.msi') -and $_.Length -gt 0 })
        foreach ($TargetFile in $TargetFiles) {
            if ($null -eq $PreviousFile -or $TargetFile.FullName -ne $PreviousFile.FullName) {
                throw "Download blocked for '$($App.wingetId)': unverified installer already exists at '$($TargetFile.FullName)'; it was not overwritten."
            }
        }

        $StagingDir = Join-Path $DownloadsDir ('.staging-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $StagingDir -Force | Out-Null
        try {
            $DownloadArgs = @(
                'download', '--id', $App.wingetId, '--exact', '--source', 'winget',
                '--version', $ApprovedVersion, '--scope', $ManifestScope
            )
            $Architecture = $ManifestArchitecture
            if (-not [string]::IsNullOrWhiteSpace($Architecture)) {
                $DownloadArgs += @('--architecture', $Architecture)
            }
            $InstallerType = [string](Get-PropertyValue $SelectedInstaller 'installerType' '')
            if (-not [string]::IsNullOrWhiteSpace($InstallerType)) {
                $DownloadArgs += @('--installer-type', $InstallerType)
            }
            $DownloadArgs += @(
                '--download-directory', $StagingDir,
                '--accept-package-agreements', '--accept-source-agreements'
            )
            Write-Host "[Phase 2][$AppIndex/$($Targets.Count)] ${AppLabel}: downloading approved version $ApprovedVersion; WinGet output follows."
            & winget.exe @DownloadArgs
            if ($LASTEXITCODE -ne 0) {
                throw "winget download failed for '$($App.wingetId)' version '$ApprovedVersion' (exit $LASTEXITCODE; architecture '$ManifestArchitecture'; scope '$ManifestScope'; installer type '$InstallerType'; source 'winget')."
            }
            Write-Host "[Phase 2][$AppIndex/$($Targets.Count)] ${AppLabel}: download finished; locating installer and verifying SHA-256."
            $StagedFile = Get-InstallerFile -Directory $StagingDir
            if (-not $StagedFile) {
                throw "No installer (.exe or .msi) was downloaded for '$($App.wingetId)' version '$ApprovedVersion'."
            }
            $StagedHash = (Get-FileHash -LiteralPath $StagedFile.FullName -Algorithm SHA256).Hash
            if ($StagedHash -ne $ManifestHash) {
                throw "WinGet installer SHA-256 does not match the exact $ManifestScope/$ManifestArchitecture manifest entry for '$($App.wingetId)' version '$ApprovedVersion'."
            }
            if ($null -ne $PreviousFile) {
                $ArchiveInfo = New-ArtifactArchive -Application $App -SourcePath $PreviousFile.FullName `
                    -SourceHash $PreviousHash -SourceVersion $RecordedVersion -SourceVersionBasis $RecordedVersionBasis `
                    -SourceFolder $OldFolderName
            }

            New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
            $FinalPath = Join-Path $DestDir $StagedFile.Name
            Move-Item -LiteralPath $StagedFile.FullName -Destination $FinalPath -Force | Out-Null
            $ExistingFile = Get-Item -LiteralPath $FinalPath
            $Hash = (Get-FileHash -LiteralPath $FinalPath -Algorithm SHA256).Hash
            if ($Hash -ne $StagedHash) {
                throw "Downloaded installer hash changed while moving into '$DestDir'; queue was not updated."
            }
            $MsiMeta = if ($ExistingFile.Extension -ieq '.msi') { Get-MsiProperties -MsiPath $ExistingFile.FullName } else { $null }
            $VersionChanged = $RecordedVersion -ne $ApprovedVersion
            $ContentChanged = [string]::IsNullOrWhiteSpace($RecordedHash) -or $RecordedHash -ne $Hash
            $ArtifactChanged = $VersionChanged -or $ContentChanged
            $Action = if ($Force) { 'Downloaded (forced)' } else { 'Downloaded' }
        } finally {
            if (Test-Path -LiteralPath $StagingDir) { Remove-Item -LiteralPath $StagingDir -Recurse -Force }
        }
    }

    $App | Add-Member -NotePropertyName 'folderName' -NotePropertyValue $NewFolderName -Force
    $App | Add-Member -NotePropertyName 'installerType' -NotePropertyValue $ExistingFile.Extension.TrimStart('.').ToLowerInvariant() -Force
    $ProductCode = if ($MsiMeta) { [string]$MsiMeta.ProductCode } else { '' }
    $ValidProductCode = $ProductCode -match '^\{[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}$'
    $ProductCodeEvidence = if ($ValidProductCode) {
        [PSCustomObject]@{
            sourceType = 'installer-metadata'
            source = 'Windows Installer Property table in the downloaded MSI'
            field = 'Property.ProductCode'
            value = $ProductCode
            installerSha256 = $Hash
            staticVerified = $true
            evidenceStatus = 'candidate'
            confidence = 0.99
            confidenceRationale = 'ProductCode was read directly from the downloaded MSI Property table whose SHA-256 is recorded; registration and uninstall behavior remain untested.'
        }
    } else { $null }
    $App | Add-Member -NotePropertyName 'downloadedArtifact' -NotePropertyValue ([PSCustomObject]@{
        version = $ApprovedVersion
        fileName = $ExistingFile.Name
        filePath = $ExistingFile.FullName
        extension = $ExistingFile.Extension.ToLowerInvariant()
        sizeBytes = $ExistingFile.Length
        sha256 = $Hash
        productCode = if ($ValidProductCode) { $ProductCode } else { $null }
        productCodeEvidence = $ProductCodeEvidence
        msiVersion = if ($MsiMeta) { $MsiMeta.ProductVersion } else { $null }
        source = "WinGet Repository ($($App.wingetId)) + SHA-256"
        manifestUrl = $ManifestUrl
        manifestSha256 = $ManifestHash
        architecture = $ManifestArchitecture
        scope = $ManifestScope
        requestedScope = $ExpectedScope
        scopeReviewRequired = $ScopeReviewNeeded
        downloadedAt = Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK'
    }) -Force

    $PackageChanged = $ArtifactChanged -or $FolderChanged
    $Manual = Get-PropertyValue $App 'userReportedTest'
    $ManualInstall = [string](Get-PropertyValue $Manual 'installCommand' '')
    $ManualName = [string](Get-PropertyValue $Manual 'installerFilename' '')
    $ManualParsedName = ''
    $ManualArgs = ''
    if ($ManualInstall -match '(?i)^"?msiexec(?:\.exe)?"?\s+/i\s+"?(?:[A-Z]:\\[^"]*\\)?([^\\/:*?"<>|]+\.msi)"?(?:\s+(.+))?$') {
        $ManualParsedName = $Matches[1]
        if (-not $ManualName) { $ManualName = $Matches[1] }
        $ManualArgs = [string]$Matches[2]
    } elseif ($ManualInstall -match '(?i)^"?(?:[A-Z]:\\[^"]*\\)?([^\\/:*?"<>|]+\.exe)"?\s+(.+)$') {
        $ManualParsedName = $Matches[1]
        if (-not $ManualName) { $ManualName = $Matches[1] }
        $ManualArgs = $Matches[2]
    }
    $ManualUrl = $null
    $ManualSelected = $false
    if ([string](Get-PropertyValue $Manual 'status' '') -eq 'user-approved-manual-baseline' -and
        [string](Get-PropertyValue $Manual 'version' '') -ceq $ApprovedVersion -and $ManualName -and
        $ManualParsedName -and $ManualParsedName -ceq $ManualName -and
        [string](Get-PropertyValue $Manual 'baselineVersion' (Get-PropertyValue $Manual 'version' '')) -ceq $ApprovedVersion -and
        [string](Get-PropertyValue $Manual 'versionBinding' 'confirmed') -eq 'confirmed' -and
        (-not [string](Get-PropertyValue $Manual 'installerFilename' '') -or
            [string](Get-PropertyValue $Manual 'installerFilename' '') -ceq $ManualName) -and
        $ExistingFile.Extension -ieq [System.IO.Path]::GetExtension($ManualName) -and $Hash -ieq $ManifestHash -and -not $ScopeReviewNeeded -and
        [uri]::TryCreate([string](Get-PropertyValue $SelectedInstaller 'installerUrl' ''), [UriKind]::Absolute, [ref]$ManualUrl) -and
        $ManualUrl.Scheme -eq 'https') {
        $Segments = @([uri]::UnescapeDataString($ManualUrl.AbsolutePath).TrimEnd('/') -split '/')
        $UrlName = $Segments[-1]
        if ($UrlName -ieq 'download' -and $Segments.Count -ge 2) { $UrlName = $Segments[-2] }
        $ManualSelected = $UrlName -ieq $ManualName
    }
    $ManualInstallSection = Get-PropertyValue $App 'installCommand'
    $ManualUninstallSection = Get-PropertyValue $App 'uninstallCommand'
    $ManualDetection = Get-PropertyValue $App 'detection'
    $ManualDetectionMethod = [string](Get-PropertyValue $Manual 'detectionMethod' '')
    $ManualDetectionMatches = $false
    if ($ManualDetectionMethod -eq 'registry') {
        $ManualDetectionMatches = [string](Get-PropertyValue $ManualDetection 'method' '') -eq 'registry' -and
            [string](Get-PropertyValue $ManualDetection 'registryPath' '') -ceq [string](Get-PropertyValue $Manual 'registryPath' '') -and
            [string](Get-PropertyValue $ManualDetection 'valueName' '') -ceq [string](Get-PropertyValue $Manual 'valueName' '') -and
            [string](Get-PropertyValue $ManualDetection 'expectedVersion' '') -ceq [string](Get-PropertyValue $Manual 'detectionValue' '')
    } elseif ($ManualDetectionMethod -eq 'file') {
        $ManualDetectionMatches = [string](Get-PropertyValue $ManualDetection 'method' '') -eq 'file' -and
            [string](Get-PropertyValue $ManualDetection 'filePath' '') -ceq [string](Get-PropertyValue $Manual 'filePath' '')
    } elseif ($ManualDetectionMethod -eq 'registry-search') {
        $ManualDetectionMatches = [string](Get-PropertyValue $ManualDetection 'method' '') -eq 'registry-search' -and
            [string](Get-PropertyValue $ManualDetection 'searchRoot' '') -ceq [string](Get-PropertyValue $Manual 'searchRoot' '') -and
            [string](Get-PropertyValue $ManualDetection 'searchPattern' '') -ceq [string](Get-PropertyValue $Manual 'searchPattern' '') -and
            [string](Get-PropertyValue $ManualDetection 'searchCommand' '') -ceq [string](Get-PropertyValue $Manual 'searchCommand' '')
    }
    $KeepManualInstall = $ManualSelected -and
        [string](Get-PropertyValue (Get-PropertyValue $ManualInstallSection 'evidence') 'evidenceStatus' '') -eq 'user-approved-manual-baseline' -and
        (([string](Get-PropertyValue (Get-PropertyValue $ManualInstallSection 'evidence') 'value' '') -ceq $ManualArgs) -or
            [string](Get-PropertyValue $ManualInstallSection 'commandLine' '') -ceq $ManualInstall)
    $KeepManualUninstall = $ManualSelected -and
        [string](Get-PropertyValue (Get-PropertyValue $ManualUninstallSection 'evidence') 'evidenceStatus' '') -eq 'user-approved-manual-baseline' -and
        [string](Get-PropertyValue $ManualUninstallSection 'commandLine' '') -ceq [string](Get-PropertyValue $Manual 'uninstallCommand' '')
    $ManualFileDetectionVersionMatches = $ManualDetectionMethod -eq 'file' -and
        [string](Get-PropertyValue $Manual 'status' '') -eq 'user-approved-manual-baseline' -and
        [string](Get-PropertyValue $Manual 'version' '') -ceq $ApprovedVersion -and
        [string](Get-PropertyValue $Manual 'baselineVersion' (Get-PropertyValue $Manual 'version' '')) -ceq $ApprovedVersion -and
        [string](Get-PropertyValue $Manual 'versionBinding' 'confirmed') -in @('confirmed','commands-only-current-queue-version')
    $KeepManualDetection = ($ManualSelected -or $ManualFileDetectionVersionMatches) -and $ManualDetectionMatches -and
        [string](Get-PropertyValue (Get-PropertyValue $ManualDetection 'evidence') 'evidenceStatus' '') -eq 'user-approved-manual-baseline' -and
        [string](Get-PropertyValue (Get-PropertyValue $ManualDetection 'evidence') 'value' '') -ceq
            $(if ($ManualDetectionMethod -eq 'file') { [string](Get-PropertyValue $Manual 'filePath' '') } else { [string](Get-PropertyValue $Manual 'registryPath' '') })
    $ManualSelectionChanged = [string](Get-PropertyValue $Manual 'status' '') -eq 'user-approved-manual-baseline' -and
        -not $ManualSelected -and @($ManualInstallSection, $ManualUninstallSection, $ManualDetection | Where-Object {
            [string](Get-PropertyValue (Get-PropertyValue $_ 'evidence') 'evidenceStatus' '') -eq 'user-approved-manual-baseline'
        }).Count -gt 0
    if ($ManualSelectionChanged) { $PackageChanged = $true }
    if ($FolderChanged) {
        $OldPackageDir = [string](Get-PropertyValue $OldPackage 'packageDir' '')
        $OldPackageDirRecorded = -not [string]::IsNullOrWhiteSpace($OldPackageDir)
        if ([string]::IsNullOrWhiteSpace($OldPackageDir)) {
            if ($OldFolderName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
                throw "Download blocked for '$($App.wingetId)': prior folderName '$OldFolderName' cannot be safely preserved."
            }
            $OldPackageDir = Join-Path $PackagesDir $OldFolderName
        }
        $App | Add-Member -NotePropertyName 'supersededPsadtPackage' -NotePropertyValue ([PSCustomObject]@{
            folderName = $OldFolderName
            version = $RecordedVersion
            packageDir = $OldPackageDir
            packageDirRecorded = $OldPackageDirRecorded
            archivedAt = $null
            archivePath = $null
        }) -Force
    }

    if ($PackageChanged -or $ScopeReviewNeeded) {
        $App | Add-Member -NotePropertyName 'vmVerified' -NotePropertyValue $false -Force
        $InvalidatedEvidence = @('vmName', 'verifiedInstallExitCode', 'verifiedUninstallExitCode', 'verifiedInstallLocation', 'intuneWinPackage')
        if ($PackageChanged) { $InvalidatedEvidence += 'psadtPackage' }
        foreach ($EvidenceName in $InvalidatedEvidence) {
            if ($null -ne $App.PSObject.Properties[$EvidenceName]) {
                $App.PSObject.Properties.Remove($EvidenceName)
            }
        }
        if ($ArtifactChanged -or $ManualSelectionChanged) {
            foreach ($CommandName in @('installCommand', 'uninstallCommand', 'detection')) {
                $Section = Get-PropertyValue $App $CommandName
                if (($CommandName -eq 'installCommand' -and $KeepManualInstall) -or
                    ($CommandName -eq 'uninstallCommand' -and $KeepManualUninstall) -or
                    ($CommandName -eq 'detection' -and $KeepManualDetection)) {
                    if ($null -ne $Section.PSObject.Properties['vmVerified']) { $Section.vmVerified = $false }
                    if ($null -ne $Section.PSObject.Properties['verificationStatus']) { $Section.verificationStatus = 'pending-vm' }
                    continue
                }
                if ($null -ne $App.PSObject.Properties[$CommandName]) {
                    $App.PSObject.Properties.Remove($CommandName)
                }
            }
        }
    }

    if ($ExistingFile.Extension -ieq '.msi') {
        $MsiInstallCommand = if ($KeepManualInstall) {
            "msiexec.exe /i `"$($ExistingFile.Name)`" $ManualArgs".TrimEnd()
        } else { "msiexec.exe /i `"$($ExistingFile.Name)`" /qn /norestart" }
        $MsiInstallEvidence = if ($KeepManualInstall) { Get-PropertyValue $ManualInstallSection 'evidence' } else {
            [PSCustomObject]@{
                sourceType = 'windows-installer'
                source = 'https://learn.microsoft.com/windows/win32/msi/command-line-options'
                field = 'msiexec /i with /qn /norestart'
                value = 'MSI /i /qn /norestart'
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.95
                confidenceRationale = 'Microsoft documents these Windows Installer command-line options and Phase 2 identified the payload as MSI; runtime install behavior remains untested.'
            }
        }
        $App | Add-Member -NotePropertyName 'installCommand' -NotePropertyValue ([PSCustomObject]@{
            commandLine = $MsiInstallCommand
            source = if ($KeepManualInstall) { 'User-provided approved manual-test baseline; installer filename replaced after Phase 2 hash verification.' } else { 'Windows Installer standard /i, /qn, and /norestart options' }
            evidence = $MsiInstallEvidence
        }) -Force
        if ($ValidProductCode -and -not $KeepManualUninstall) {
            $App | Add-Member -NotePropertyName 'uninstallCommand' -NotePropertyValue ([PSCustomObject]@{
                commandLine = "msiexec.exe /x $ProductCode /qn /norestart"
                source = 'Windows Installer ProductCode extracted from the downloaded MSI'
                evidence = [PSCustomObject]@{
                    sourceType = 'installer-metadata'
                    source = 'Windows Installer Property table in the downloaded MSI'
                    field = 'Property.ProductCode'
                    value = $ProductCode
                    installerSha256 = $Hash
                    staticVerified = $true
                    method = 'Windows Installer standard /x, /qn, and /norestart options'
                    evidenceStatus = 'candidate'
                    confidence = 0.95
                    confidenceRationale = 'The ProductCode is extracted from this MSI and Microsoft documents /x, /qn, and /norestart; runtime removal remains untested.'
                }
            }) -Force
        } elseif (-not $KeepManualUninstall -and $null -ne $App.PSObject.Properties['uninstallCommand']) {
            $App.PSObject.Properties.Remove('uninstallCommand')
        }
        $ProductVersion = [string](Get-PropertyValue $MsiMeta 'ProductVersion' '')
        $Architecture = $ManifestArchitecture
        $UninstallRoot = switch -Regex ($Architecture) {
            '^(?i:x86)$' { 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; break }
            '^(?i:x64|arm64)$' { 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; break }
            default { '' }
        }
        if ($ValidProductCode -and -not [string]::IsNullOrWhiteSpace($ProductVersion) -and $UninstallRoot) {
            $DetectionPath = Join-Path $UninstallRoot $ProductCode
            $Detection = [PSCustomObject]@{
                method = 'registry'
                registryPath = $DetectionPath
                valueName = 'DisplayVersion'
                expectedVersion = $ProductVersion
                check32BitOn64System = $Architecture -eq 'x86'
                source = 'Windows Installer ProductCode and ProductVersion extracted from the downloaded MSI'
                evidence = [PSCustomObject]@{
                    sourceType = 'installer-metadata'
                    source = 'Windows Installer Property table in the downloaded MSI'
                    field = 'Property.ProductCode and installer architecture'
                    value = $DetectionPath
                    installerSha256 = $Hash
                    staticVerified = $true
                    evidenceStatus = 'candidate'
                    confidence = 0.98
                    confidenceRationale = 'The exact MSI Property table supplies ProductCode and the selected installer architecture determines the registry view; runtime registration remains untested.'
                }
                versionEvidence = [PSCustomObject]@{
                    sourceType = 'installer-metadata'
                    source = 'Windows Installer Property table in the downloaded MSI'
                    field = 'Property.ProductVersion'
                    value = $ProductVersion
                    installerSha256 = $Hash
                    staticVerified = $true
                    evidenceStatus = 'candidate'
                    confidence = 0.98
                    confidenceRationale = 'ProductVersion was read directly from the downloaded MSI Property table whose SHA-256 is recorded; runtime registration remains untested.'
                }
            }
            if ($ProductVersion -cne $ApprovedVersion) {
                $Detection | Add-Member -NotePropertyName versionMapping -NotePropertyValue ([PSCustomObject]@{
                    approvedVersion = $ApprovedVersion
                    registryVersion = $ProductVersion
                    source = 'Windows Installer Property.ProductVersion in the downloaded MSI'
                    sourceType = 'installer-metadata'
                    installerSha256 = $Hash
                    staticVerified = $true
                    evidenceStatus = 'candidate'
                    confidence = 0.95
                    confidenceRationale = 'The detected registry version is the exact ProductVersion in this MSI; the mapping to the approved package version is explicit but runtime registration remains untested.'
                })
            }
            $KeepDiagnosticDetection = -not $ArtifactChanged -and -not $ScopeReviewNeeded -and
                (Test-ArtifactBoundDiagnosticDetection -Detection (Get-PropertyValue $App 'detection') -InstallerHash $Hash -ProductCode $ProductCode -ProductVersion $ProductVersion)
            if (-not $KeepManualDetection -and -not $KeepDiagnosticDetection) {
                $App | Add-Member -NotePropertyName 'detection' -NotePropertyValue $Detection -Force
            }
        } elseif (-not $KeepManualDetection -and $null -ne $App.PSObject.Properties['detection']) {
            $App.PSObject.Properties.Remove('detection')
        }
    } else {
        $Silent = [string](Get-PropertyValue $Discovery 'silentSwitch' '')
        $SilentEvidence = Get-PropertyValue $Discovery 'silentSwitchEvidence'
        $ExistingInstall = Get-PropertyValue $App 'installCommand'
        if ($KeepManualInstall) {
            $ExistingInstall.commandLine = "`"$($ExistingFile.Name)`" $ManualArgs"
        } elseif (-not [string]::IsNullOrWhiteSpace($Silent) -and $null -ne $SilentEvidence -and
            [string](Get-PropertyValue $SilentEvidence 'value' '') -ceq $Silent) {
            $App | Add-Member -NotePropertyName 'installCommand' -NotePropertyValue ([PSCustomObject]@{
                commandLine = "`"$($ExistingFile.Name)`" $Silent"
                source = [string](Get-PropertyValue $SilentEvidence 'source' '')
                evidence = $SilentEvidence
            }) -Force
        }
        $DetectionCandidate = Get-PropertyValue $Discovery 'detectionCandidate'
        $ExistingDetection = Get-PropertyValue $App 'detection'
        $SameDetectionArtifact = -not $ArtifactChanged -and
            [string](Get-PropertyValue $Artifact 'scope' '') -eq $ManifestScope -and
            [string](Get-PropertyValue $Artifact 'architecture' '') -eq $ManifestArchitecture -and
            [string](Get-PropertyValue $Artifact 'manifestUrl' '') -ceq $ManifestUrl
        if ($null -ne $DetectionCandidate -and -not $KeepManualDetection -and ($null -eq $ExistingDetection -or -not $SameDetectionArtifact)) {
            $App | Add-Member -NotePropertyName 'detection' -NotePropertyValue $DetectionCandidate -Force
        } elseif ($null -ne $DetectionCandidate -and $SameDetectionArtifact -and
            $null -eq (Get-PropertyValue $ExistingDetection 'versionMapping') -and
            $null -ne (Get-PropertyValue $DetectionCandidate 'versionMapping') -and
            [string](Get-PropertyValue $ExistingDetection 'method' '') -eq 'registry' -and
            [string](Get-PropertyValue $DetectionCandidate 'method' '') -eq 'registry' -and
            -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $ExistingDetection 'registryPath' '')) -and
            -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $ExistingDetection 'valueName' '')) -and
            -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $ExistingDetection 'expectedVersion' '')) -and
            [string](Get-PropertyValue $ExistingDetection 'registryPath' '') -ceq [string](Get-PropertyValue $DetectionCandidate 'registryPath' '') -and
            [string](Get-PropertyValue $ExistingDetection 'valueName' '') -ceq [string](Get-PropertyValue $DetectionCandidate 'valueName' '') -and
            [string](Get-PropertyValue $ExistingDetection 'expectedVersion' '') -ceq [string](Get-PropertyValue $DetectionCandidate 'expectedVersion' '')) {
            $ExistingDetection | Add-Member -NotePropertyName 'versionMapping' -NotePropertyValue (Get-PropertyValue $DetectionCandidate 'versionMapping') -Force
        }
        $UninstallCandidate = Get-PropertyValue $Discovery 'uninstallCandidate'
        if ($null -ne $UninstallCandidate -and -not $KeepManualUninstall) {
            $App | Add-Member -NotePropertyName 'uninstallCommand' -NotePropertyValue $UninstallCandidate -Force
        }
    }
    $InstallMetadata = Get-PropertyValue $App 'installCommand'
    $InstallEvidence = Get-PropertyValue $InstallMetadata 'evidence'
    if ($null -eq $InstallEvidence) {
        $InstallEvidence = Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgsEvidence'
    }
    if ($null -eq $InstallEvidence) {
        $InstallEvidence = Get-PropertyValue $Discovery 'silentSwitchEvidence'
    }
    if ($null -eq $InstallEvidence) {
        $Issues.Add('No supported static silent install arguments are recorded; Phase 3 needs qualified evidence.')
    }
    $UninstallMetadata = Get-PropertyValue $App 'uninstallCommand'
    $Template = Get-PropertyValue $App 'userApprovedTemplate'
    $UninstallEvidence = Get-PropertyValue $UninstallMetadata 'evidence'
    if ($null -eq $UninstallEvidence -or (Get-PropertyValue $UninstallEvidence 'staticVerified' $false) -ne $true) {
        $ManualUninstallInput = [string](Get-PropertyValue $Template 'uninstallCommand' (Get-PropertyValue $Manual 'uninstallCommand' ''))
        if ($ManualUninstallInput) {
            $Issues.Add('A user-supplied uninstall command is recorded, but source-qualified evidence for this artifact is incomplete; Phase 3 remains blocked until qualified.')
        } else {
            $Issues.Add('No supported static uninstall method is recorded; obtain vendor, manifest or safely extracted evidence before Phase 3.')
        }
    }
    $DetectionMetadata = Get-PropertyValue $App 'detection'
    $DetectionEvidence = Get-PropertyValue $DetectionMetadata 'evidence'
    $DetectionVersionEvidence = Get-PropertyValue $DetectionMetadata 'versionEvidence'
    if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $DetectionMetadata 'registryPath' '')) -or
        $null -eq $DetectionEvidence -or (Get-PropertyValue $DetectionEvidence 'staticVerified' $false) -ne $true -or
        $null -eq $DetectionVersionEvidence -or (Get-PropertyValue $DetectionVersionEvidence 'staticVerified' $false) -ne $true) {
        $ManualMethod = [string](Get-PropertyValue $Template 'detectionMethod' (Get-PropertyValue $Manual 'detectionMethod' ''))
        $ManualLocation = switch ($ManualMethod) {
            'registry' { [string](Get-PropertyValue $Template 'registryPath' (Get-PropertyValue $Manual 'registryPath' '')) }
            'registry-search' { [string](Get-PropertyValue $Template 'searchRoot' (Get-PropertyValue $Manual 'searchRoot' '')) }
            'file' { [string](Get-PropertyValue $Template 'filePath' (Get-PropertyValue $Manual 'filePath' '')) }
            'directory' { [string](Get-PropertyValue $Template 'directoryPath' (Get-PropertyValue $Manual 'directoryPath' '')) }
            default { '' }
        }
        if ($ManualLocation) {
            $Issues.Add("User-supplied $ManualMethod detection location '$ManualLocation' is recorded, but a source-qualified registry version rule is incomplete; Phase 3 remains blocked until qualified.")
        } else {
            $Issues.Add('No source-backed detection candidate is recorded; obtain a qualified version rule before Phase 3.')
        }
    }

    $StaleBuildArchive = $null
    if ($PackageChanged) {
        $StaleBuildArchive = Move-StaleBuildToArchive -FolderName $NewFolderName -WingetPackageId ([string]$App.wingetId)
    }

    $Queue.updatedAt = Get-Date -Format o
    try {
        Save-QueueSafely -QueueObject $Queue -Path $QueuePath -BackupDir $LogsDir
    } catch {
        $StaleBuildDir = Join-Path $PipelineRoot "build\$NewFolderName"
        if ($StaleBuildArchive -and (Test-Path -LiteralPath $StaleBuildArchive) -and -not (Test-Path -LiteralPath $StaleBuildDir)) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $StaleBuildDir) -Force | Out-Null
            Move-Item -LiteralPath $StaleBuildArchive -Destination $StaleBuildDir
        }
        if ($ExistingFile -and (Test-Path -LiteralPath $ExistingFile.FullName -PathType Leaf)) {
            if ($null -ne $PreviousFile -and $PreviousFile.FullName -eq $ExistingFile.FullName -and $ArchiveInfo) {
                Copy-Item -LiteralPath $ArchiveInfo.FilePath -Destination $PreviousFile.FullName -Force
            } elseif ($null -eq $PreviousFile -or $PreviousFile.FullName -ne $ExistingFile.FullName) {
                Remove-Item -LiteralPath $ExistingFile.FullName -Force -ErrorAction SilentlyContinue
            }
        }
        throw
    }

    if ($null -ne $PreviousFile -and $PreviousFile.FullName -ne $ExistingFile.FullName -and
        (Test-Path -LiteralPath $PreviousFile.FullName -PathType Leaf)) {
        $CurrentPreviousHash = (Get-FileHash -LiteralPath $PreviousFile.FullName -Algorithm SHA256).Hash
        if ($CurrentPreviousHash -eq $PreviousHash) {
            Remove-Item -LiteralPath $PreviousFile.FullName -Force
            $PreviousDir = Split-Path -Parent $PreviousFile.FullName
            if (@(Get-ChildItem -LiteralPath $PreviousDir -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                Remove-Item -LiteralPath $PreviousDir -Force
            }
        } else {
            Write-Warning "Prior installer changed after it was archived; leaving it at '$($PreviousFile.FullName)'."
        }
    }

    Write-Host "[Phase 2][$AppIndex/$($Targets.Count)] ${AppLabel}: $Action complete; SHA-256 verified and queue metadata saved."
    $Results += [PSCustomObject]@{
        Action = $Action
        FolderName = $NewFolderName
        FileName = $ExistingFile.Name
        Version = $ApprovedVersion
        ScopeReview = if ($ScopeReviewNeeded) { "$ManifestScope installer / $ExpectedScope requested" } else { '' }
        InstallerPath = $ExistingFile.FullName
        Sha256Short = $Hash.Substring(0, 12) + '...'
        SizeMB = [math]::Round($ExistingFile.Length / 1MB, 2)
    }
    $SummaryRows.Add([PSCustomObject]@{ App=$AppLabel; Version=$ApprovedVersion; Architecture=$ManifestArchitecture; Status=$Action; Issues=@($Issues.ToArray()) })
    } catch {
        $Reason = $_.Exception.Message
        $SelectionFailures.Add([PSCustomObject]@{ App = $AppLabel; Reason = $Reason })
        $SummaryRows.Add([PSCustomObject]@{ App=$AppLabel; Version=$ApprovedVersion; Architecture=$ManifestArchitecture; Status='Blocked'; Issues=@($Reason) })
    }
}
Write-Host "[Phase 2] Download/hash pass finished for $($Results.Count) app(s); $($SelectionFailures.Count) app(s) blocked."
$ConsoleWidth = 100
try { $ConsoleWidth = $Host.UI.RawUI.WindowSize.Width } catch { }
Write-Phase2Summary -Rows @($SummaryRows.ToArray()) -Width $ConsoleWidth
if ($SelectionFailures.Count -gt 0) {
    foreach ($Failure in $SelectionFailures) {
        Write-Host "[Phase 2] BLOCKED $($Failure.App): $($Failure.Reason)"
    }
    throw "Phase 2 incomplete: $($SelectionFailures.Count) app(s) failed or were blocked. Resolve the listed issues before continuing to Phase 3."
}
