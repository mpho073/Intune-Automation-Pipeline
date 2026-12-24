[CmdletBinding()]
param(
    [string[]]$WingetId,
    [string[]]$AppFolderName,
    [switch]$ContinueOnError,
    [switch]$Force
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'OnboardingCompatibility.ps1')
. (Join-Path $PSScriptRoot 'QueueContract.ps1')
. (Join-Path $PSScriptRoot 'PackageContentHash.ps1')
$QueuePath = Join-Path $Root 'config\apps-queue.json'
$PackagesDir = Join-Path $Root 'psadt-packages'
$DownloadsDir = Join-Path $Root 'winget-downloads'
$LogsDir = Join-Path $Root 'logs'
foreach ($dir in @($PackagesDir, $LogsDir)) {
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}
if (-not (Test-Path -LiteralPath $QueuePath -PathType Leaf)) { throw "Missing queue: $QueuePath" }

function Prop($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    return $p.Value
}
function SetProp($Object, [string]$Name, $Value) {
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
    else { $p.Value = $Value }
}
function SQ([string]$Value) { return $Value.Replace("'", "''") }
function Inject([string]$Text, [string]$Marker, [string]$Snippet) {
    $escaped = [regex]::Escape($Marker)
    if ([regex]::Matches($Text, $escaped).Count -ne 1) { throw "Expected exactly one marker: $Marker" }
    return [regex]::Replace($Text, $escaped, [System.Text.RegularExpressions.MatchEvaluator]{
        param($m) $m.Value + "`r`n" + $Snippet
    }, 1)
}
function FindTemplate {
    $candidates = @(
        'template\PSAppDeployToolkit_Template_v4', 'templates\PSAppDeployToolkit_Template_v4',
        'template\PSAppDeployToolkit_v4', 'templates\PSAppDeployToolkit_v4',
        'PSAppDeployToolkit_Template_v4'
    )
    foreach ($candidate in $candidates) {
        $path = Join-Path $Root $candidate
        if (Test-Path -LiteralPath (Join-Path $path 'Invoke-AppDeployToolkit.ps1') -PathType Leaf) { return $path }
    }
    $found = Get-ChildItem -LiteralPath $Root -Filter 'Invoke-AppDeployToolkit.ps1' -Recurse -File |
        Where-Object { $_.FullName -notmatch '[\\/](psadt-packages|build)[\\/]' } |
        Select-Object -First 1
    if ($null -eq $found) { throw 'PSADT template not found.' }
    return $found.DirectoryName
}
function Get-StringSha256([string]$Value) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($sha.ComputeHash([System.Text.UTF8Encoding]::new($false).GetBytes($Value))).Replace('-', '')
    } finally { $sha.Dispose() }
}
function Get-DirectoryContentHash([string]$Path, [switch]$IncludeManifest) {
    return Get-PackageContentHash -Directory $Path -IncludeManifest:$IncludeManifest
}
function Get-BuildFingerprint([string]$TemplateHash, [string]$Folder, [string]$InstallerName, [string]$InstallerHash, [string]$GeneratedScript, [string]$EvidenceFingerprint) {
    $stableScript = [regex]::Replace($GeneratedScript, '(?m)(\bAppScriptDate\s*=\s*)''[^'']*''', [System.Text.RegularExpressions.MatchEvaluator]{
        param($m) $m.Groups[1].Value + "'<date>'"
    })
    return Get-StringSha256 ("psadt-package-v2`n$TemplateHash`n$Folder`n$InstallerName`n$InstallerHash`n$EvidenceFingerprint`n$stableScript")
}
function Test-PathWithinDirectory([string]$Path, [string]$Directory) {
    $FullPath = [System.IO.Path]::GetFullPath($Path)
    $FullDirectory = [System.IO.Path]::GetFullPath($Directory).TrimEnd('\') + '\'
    return $FullPath.StartsWith($FullDirectory, [System.StringComparison]::OrdinalIgnoreCase)
}
function Get-EvidenceConfidence($Evidence) {
    $Text = [string](Prop $Evidence 'confidence' '')
    $Value = 0.0
    if (-not [double]::TryParse(
        $Text,
        [System.Globalization.NumberStyles]::Float,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [ref]$Value
    ) -or [double]::IsNaN($Value) -or [double]::IsInfinity($Value) -or $Value -lt 0 -or $Value -gt 1) { return 0.0 }
    return $Value
}
function Test-StaticCommandEvidence($Evidence, [string]$ExpectedValue, [string]$InstallerHash, [string[]]$AllowedSourceTypes) {
    if ($null -eq $Evidence) { return $false }
    $SourceType = [string](Prop $Evidence 'sourceType' '')
    $Source = [string](Prop $Evidence 'source' '')
    $Field = [string](Prop $Evidence 'field' '')
    $Value = [string](Prop $Evidence 'value' '')
    $Confidence = Get-EvidenceConfidence $Evidence
    $ConfidenceRationale = [string](Prop $Evidence 'confidenceRationale' '')
    if ($SourceType -notin $AllowedSourceTypes -or
        [string]::IsNullOrWhiteSpace($Source) -or
        [string]::IsNullOrWhiteSpace($Field) -or
        $Value -cne $ExpectedValue -or
        (Prop $Evidence 'staticVerified' $false) -ne $true -or
        [string](Prop $Evidence 'evidenceStatus' '') -ne 'candidate' -or
        $Confidence -lt 0.70 -or
        [string]::IsNullOrWhiteSpace($ConfidenceRationale)) {
        return $false
    }
    $EvidenceHash = [string](Prop $Evidence 'installerSha256' '')
    if (($SourceType -eq 'installer-metadata' -or -not [string]::IsNullOrWhiteSpace($EvidenceHash)) -and
        ($EvidenceHash -notmatch '^[A-Fa-f0-9]{64}$' -or $EvidenceHash -ine $InstallerHash)) {
        return $false
    }
    return $true
}
function Test-VersionEquivalent([string]$Left, [string]$Right) {
    if ($Left -eq $Right) { return $true }
    if ($Left -notmatch '^\d+(?:\.\d+)*$' -or $Right -notmatch '^\d+(?:\.\d+)*$') { return $false }
    $Normalize = {
        param([string]$Version)
        $Parts = @($Version.Split('.') | ForEach-Object {
            $Part = $_.TrimStart('0')
            if ([string]::IsNullOrEmpty($Part)) { '0' } else { $Part }
        })
        while ($Parts.Count -gt 1 -and $Parts[-1] -eq '0') {
            $Parts = @($Parts | Select-Object -First ($Parts.Count - 1))
        }
        return $Parts -join '.'
    }
    return (& $Normalize $Left) -eq (& $Normalize $Right)
}
function New-SupersededPackageArchive($App, [string]$CurrentFolder) {
    $Superseded = Prop $App 'supersededPsadtPackage'
    if ($null -eq $Superseded) { return $null }
    $OldFolder = [string](Prop $Superseded 'folderName' '')
    if ([string]::IsNullOrWhiteSpace($OldFolder) -or
        [string]::Equals($OldFolder, $CurrentFolder, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    if ($OldFolder -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        throw "Cannot archive superseded PSADT package: unsafe prior folderName '$OldFolder'."
    }
    $SourcePath = [string](Prop $Superseded 'packageDir' '')
    if ([string]::IsNullOrWhiteSpace($SourcePath)) { $SourcePath = Join-Path $PackagesDir $OldFolder }
    if (-not (Test-PathWithinDirectory -Path $SourcePath -Directory $PackagesDir)) {
        throw "Cannot archive superseded PSADT package: prior path '$SourcePath' is outside '$PackagesDir'."
    }
    if (-not (Test-Path -LiteralPath $SourcePath -PathType Container)) {
        if ((Prop $Superseded 'packageDirRecorded' $true) -eq $true) {
            throw "Cannot archive superseded PSADT package: recorded prior package is missing at '$SourcePath'."
        }
        return $null
    }

    $SourceHash = Get-DirectoryContentHash -Path $SourcePath -IncludeManifest
    $SafeId = [string](Prop $App 'wingetId' 'application') -replace '[^A-Za-z0-9._-]', '-'
    $ArchiveParent = Join-Path (Join-Path $Root 'archive\psadt-packages') $SafeId
    New-Item -ItemType Directory -Path $ArchiveParent -Force | Out-Null
    $ArchiveDir = Join-Path $ArchiveParent ((Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + [guid]::NewGuid().ToString('N'))
    if (Test-Path -LiteralPath $ArchiveDir) {
        throw "Cannot archive superseded PSADT package: archive destination already exists '$ArchiveDir'."
    }
    New-Item -ItemType Directory -Path $ArchiveDir | Out-Null
    $ArchivedPackage = Join-Path $ArchiveDir $OldFolder
    Copy-Item -LiteralPath $SourcePath -Destination $ArchivedPackage -Recurse
    $ArchivedHash = Get-DirectoryContentHash -Path $ArchivedPackage -IncludeManifest
    if ($ArchivedHash -ne $SourceHash) {
        throw "Archived PSADT package verification failed; original remains intact at '$SourcePath' and copy is at '$ArchivedPackage'."
    }
    $ArchiveManifest = [PSCustomObject]@{
        wingetId = [string](Prop $App 'wingetId' '')
        version = [string](Prop $Superseded 'version' '')
        folderName = $OldFolder
        originalPath = $SourcePath
        packagePath = $ArchivedPackage
        packageContentSha256 = $ArchivedHash
        archivedAt = Get-Date -Format o
    }
    [System.IO.File]::WriteAllText(
        (Join-Path $ArchiveDir 'archive-manifest.json'),
        (ConvertTo-Json -InputObject $ArchiveManifest -Depth 10),
        [System.Text.UTF8Encoding]::new($false)
    )
    return [PSCustomObject]@{ Path=$ArchiveDir; ArchivedAt=$ArchiveManifest.archivedAt }
}
function MakeSnippets($App, [System.IO.FileInfo]$Installer, [string]$InstallerHash) {
    $UninstallConflict = Get-UninstallCommandConflict -App $App
    if ($UninstallConflict) { throw $UninstallConflict }
    $psadt = Prop $App 'psadt'
    $install = Prop $App 'installCommand'
    $uninstall = Prop $App 'uninstallCommand'
    $artifact = Prop $App 'downloadedArtifact'
    $discovery = Prop $App 'discovery'
    $engine = [string](Prop $install 'installerType' (Prop $discovery 'installerType' (Prop $App 'installerType' '')))
    if ($Installer.Extension -ieq '.msi') { $engine = 'msi' }
    elseif ($engine -notin @('inno', 'nsis', 'burn', 'wix')) {
        if ($Installer.Name -match '(?i)_(inno|nsis|burn|wix)_') { $engine = $Matches[1].ToLowerInvariant() }
    }
    $name = SQ $Installer.Name

    if ($engine -eq 'msi') {
        $InstallEvidence = Prop $install 'evidence'
        if (-not (Test-StaticCommandEvidence -Evidence $InstallEvidence -ExpectedValue 'MSI /i /qn /norestart' `
            -InstallerHash $InstallerHash -AllowedSourceTypes @('windows-installer'))) {
            throw 'Missing supported static MSI install evidence. Rerun Phase 2 to record the Windows Installer command source.'
        }
        $code = [string](Prop $artifact 'productCode' '')
        if ($code -notmatch '^\{[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}$') {
            throw 'No verified MSI ProductCode was extracted. Rerun Phase 2; do not guess a ProductCode.'
        }
        $CodeEvidence = Prop $artifact 'productCodeEvidence'
        if (-not (Test-StaticCommandEvidence -Evidence $CodeEvidence -ExpectedValue $code `
            -InstallerHash $InstallerHash -AllowedSourceTypes @('installer-metadata'))) {
            throw 'MSI ProductCode evidence is missing, stale, or not bound to this installer SHA-256. Rerun Phase 2.'
        }
        $UninstallEvidence = Prop $uninstall 'evidence'
        if (-not (Test-StaticCommandEvidence -Evidence $UninstallEvidence -ExpectedValue $code `
            -InstallerHash $InstallerHash -AllowedSourceTypes @('installer-metadata'))) {
            throw 'MSI uninstall evidence is missing or does not match the extracted ProductCode. Rerun Phase 2.'
        }
        $installSnippet = "Start-ADTMsiProcess -Action Install -FilePath '$name'"
        $uninstallSnippet = "Start-ADTMsiProcess -Action Uninstall -ProductCode '$code'"
        return [pscustomobject]@{
            Install = $installSnippet
            Uninstall = $uninstallSnippet
            Engine = $engine
            InstallEvidence = $InstallEvidence
            UninstallEvidence = $UninstallEvidence
        }
    } else {
        $args = [string](Prop $psadt 'installArgs' '')
        $installEvidence = Prop $install 'evidence'
        if ($null -eq $installEvidence) { $installEvidence = Prop $psadt 'installArgsEvidence' }
        if ($null -eq $installEvidence) { $installEvidence = Prop $discovery 'silentSwitchEvidence' }
        if ([string]::IsNullOrWhiteSpace($args)) {
            $cmd = [string](Prop $install 'commandLine' (Prop $install 'command' ''))
            if ($cmd -match '^"[^"]+"\s+(.+)$' -or $cmd -match '^\S+\.exe\s+(.+)$') { $args = $Matches[1] }
        }
        if ([string]::IsNullOrWhiteSpace($args)) {
            $args = [string](Prop $discovery 'silentSwitch' '')
        }
        if ([string]::IsNullOrWhiteSpace($args) -or
            -not (Test-StaticCommandEvidence -Evidence $installEvidence -ExpectedValue $args `
                -InstallerHash $InstallerHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer'))) {
            throw "No supported static install-argument evidence for $($App.name). Record the exact arguments and their manifest/vendor/installer source before Phase 3."
        }
        $installSnippet = "Start-ADTProcess -FilePath (Join-Path -Path `$adtSession.DirFiles -ChildPath '$name') -ArgumentList '$(SQ $args)'"
        $mode = [string](Prop $uninstall 'mode' '')
        $codes = @((Prop $uninstall 'productCodes' @()) | Where-Object {
            $_ -is [string] -and $_ -match '^\{[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}$'
        } | Select-Object -Unique)
        if ($mode -eq 'msiSuite') {
            if ($codes.Count -eq 0) { throw 'msiSuite requires valid productCodes metadata.' }
            $ExpectedUninstallEvidence = "msiSuite ($($codes.Count) ProductCodes)"
            $uninstallEvidence = Prop $uninstall 'evidence'
            if (-not (Test-StaticCommandEvidence -Evidence $uninstallEvidence -ExpectedValue $ExpectedUninstallEvidence `
                -InstallerHash $InstallerHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer'))) {
                throw 'No supported static uninstall evidence for the MSI suite. Document the source and exact ProductCodes before Phase 3.'
            }
            $literals = ($codes | ForEach-Object { "'$_'" }) -join ', '
            $uninstallSnippet = @"
`$SuiteCodes = @($literals)
foreach (`$Code in `$SuiteCodes) {
    `$Reg64 = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\`$Code"
    `$Reg32 = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\`$Code"
    if ((Test-Path -LiteralPath `$Reg64) -or (Test-Path -LiteralPath `$Reg32)) {
        Start-ADTProcess -FilePath "`$env:SystemRoot\System32\msiexec.exe" -ArgumentList "/x `$Code /qn /norestart" -SuccessExitCodes 0,1605,1614,3010
    }
}
"@
        } elseif ($mode -eq 'registeredInstallLocation') {
            $cmd = [string](Prop $uninstall 'commandLine' '')
            if ($cmd -notmatch '^"([^\\/:*?"<>|]+\.exe)"(?:\s+(.*))?$') {
                throw 'A registered-install-location uninstall command must contain a quoted executable filename and arguments.'
            }
            $exe = $Matches[1]
            $uargs = if ($Matches.Count -gt 2) { $Matches[2] } else { '' }
            $uninstallEvidence = Prop $uninstall 'evidence'
            if (-not (Test-StaticCommandEvidence -Evidence $uninstallEvidence -ExpectedValue $cmd.Trim() `
                -InstallerHash $InstallerHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer'))) {
                throw 'Registered-install-location uninstall command lacks supported static source evidence.'
            }
            $detection = Prop $App 'detection'
            $registryPath = [string](Prop $detection 'registryPath' '')
            if ([string](Prop $detection 'method' '') -ne 'registry' -or
                $registryPath -notmatch '^(?i:HKLM|HKCU):\\SOFTWARE\\(?:WOW6432Node\\)?Microsoft\\Windows\\CurrentVersion\\Uninstall\\[^\\]+$' -or
                -not (Test-StaticCommandEvidence -Evidence (Prop $detection 'evidence') -ExpectedValue $registryPath `
                    -InstallerHash $InstallerHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer'))) {
                throw 'Registered-install-location uninstall requires a source-backed application uninstall registry key.'
            }
            $uninstallSnippet = @"
`$RegisteredInstall = Get-ItemProperty -LiteralPath '$(SQ $registryPath)' -Name 'InstallLocation' -ErrorAction Stop
`$RegisteredLocation = [string]`$RegisteredInstall.InstallLocation
if ([string]::IsNullOrWhiteSpace(`$RegisteredLocation) -or `$RegisteredLocation -notmatch '^[A-Za-z]:\\') {
    throw 'The application uninstall registry key does not contain an absolute InstallLocation.'
}
`$RegisteredUninstaller = Join-Path -Path `$RegisteredLocation -ChildPath '$(SQ $exe)'
if (-not (Test-Path -LiteralPath `$RegisteredUninstaller -PathType Leaf)) {
    throw "Registered application uninstaller not found: `$RegisteredUninstaller"
}
Start-ADTProcess -FilePath `$RegisteredUninstaller -WorkingDirectory `$adtSession.DirFiles$(if ($uargs) { " -ArgumentList '$(SQ $uargs)'" })
"@
        } else {
            $exe = [string](Prop $psadt 'uninstallExe' '')
            $uargs = [string](Prop $psadt 'uninstallArgs' '')
            $cmd = [string](Prop $uninstall 'commandLine' (Prop $uninstall 'command' ''))
            if ([string]::IsNullOrWhiteSpace($exe) -and -not [string]::IsNullOrWhiteSpace($cmd)) {
                if ($cmd -match '^\s*Start-ADT' -or $cmd -match '[<>]') { throw "Invalid uninstall commandLine: $cmd" }
                if ($cmd -match '^"([^"]+\.exe)"\s*(.*)$' -or $cmd -match '^(\S+\.exe)\s*(.*)$') {
                    $exe = $Matches[1]
                    $uargs = $Matches[2]
                } else { throw "Cannot parse executable uninstall command: $cmd" }
            }
            if ([string]::IsNullOrWhiteSpace($exe)) { throw 'No verified uninstall metadata. Refusing to generate an unsafe package.' }
            $uninstallEvidence = Prop $uninstall 'evidence'
            if ($null -eq $uninstallEvidence) { $uninstallEvidence = Prop $psadt 'uninstallEvidence' }
            $ExpectedUninstallEvidence = if (-not [string]::IsNullOrWhiteSpace($cmd)) {
                $cmd.Trim()
            } else {
                ("$exe $uargs").Trim()
            }
            if (-not (Test-StaticCommandEvidence -Evidence $uninstallEvidence -ExpectedValue $ExpectedUninstallEvidence `
                -InstallerHash $InstallerHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer'))) {
                throw "No supported static uninstall evidence for $($App.name). Record the exact uninstall command and its manifest/vendor/installer source before Phase 3."
            }
            if ($exe -match '^msiexec(\.exe)?$') {
                $expr = '"$env:SystemRoot\System32\msiexec.exe"'
            } elseif ([System.IO.Path]::IsPathRooted($exe)) {
                $expr = "'$(SQ $exe)'"
            } elseif ($exe -match '(?i)^%ProgramFiles%\\([^\\/:*?"<>|%]+(?:\\[^\\/:*?"<>|%]+)*\.exe)$' -and
                $Matches[1] -notmatch '(^|\\)\.{1,2}(\\|$)' -and
                [string](Prop $App 'installBehavior' '') -ieq 'system' -and
                [string](Prop (Prop $App 'downloadedArtifact') 'scope' '') -ieq 'machine' -and
                (Prop (Prop $App 'downloadedArtifact') 'scopeReviewRequired' $false) -ne $true) {
                $expr = "(Join-Path -Path `$env:ProgramFiles -ChildPath '$(SQ $Matches[1])')"
            } elseif ($exe -match '(?i)^%ProgramFiles\(x86\)%\\([^\\/:*?"<>|%]+(?:\\[^\\/:*?"<>|%]+)*\.exe)$' -and
                $Matches[1] -notmatch '(^|\\)\.{1,2}(\\|$)' -and
                [string](Prop $App 'installBehavior' '') -ieq 'system' -and
                [string](Prop (Prop $App 'downloadedArtifact') 'scope' '') -ieq 'machine' -and
                (Prop (Prop $App 'downloadedArtifact') 'scopeReviewRequired' $false) -ne $true) {
                $expr = "(Join-Path -Path `${env:ProgramFiles(x86)} -ChildPath '$(SQ $Matches[1])')"
            } elseif ($exe -match '(?i)^%LOCALAPPDATA%\\([^\\/:*?"<>|%]+(?:\\[^\\/:*?"<>|%]+)*\.exe)$' -and
                $Matches[1] -notmatch '(^|\\)\.{1,2}(\\|$)' -and
                [string](Prop $App 'installBehavior' '') -ieq 'user' -and
                [string](Prop (Prop $App 'downloadedArtifact') 'scope' '') -ieq 'user' -and
                (Prop (Prop $App 'downloadedArtifact') 'scopeReviewRequired' $false) -ne $true) {
                $expr = "(Join-Path -Path `$env:LOCALAPPDATA -ChildPath '$(SQ $Matches[1])')"
            } elseif ($exe -ieq $Installer.Name -and $exe -match '^[^\\/:*?"<>|]+\.exe$') {
                $expr = "(Join-Path -Path `$adtSession.DirFiles -ChildPath '$(SQ $exe)')"
            } elseif ($exe -match '^(?i:%LOCALAPPDATA%)\\') {
                throw 'A LocalAppData uninstaller requires a safe relative path and a reviewed user-scope deployment.'
            } else {
                throw "Uninstall executable path is not absolute or the verified packaged installer executable: $exe"
            }
            $uninstallSnippet = "Start-ADTProcess -FilePath $expr"
            if (-not [string]::IsNullOrWhiteSpace($uargs)) { $uninstallSnippet += " -ArgumentList '$(SQ $uargs)'" }
        }
    }
    return [pscustomobject]@{
        Install = $installSnippet
        Uninstall = $uninstallSnippet
        Engine = $engine
        InstallEvidence = $installEvidence
        UninstallEvidence = $uninstallEvidence
    }
}

function Get-Phase3ReadinessIssues($App) {
    $Issues = New-Object System.Collections.Generic.List[string]
    $Id = [string](Prop $App 'wingetId' '')
    $ApprovedVersion = [string](Prop $App 'version' '')
    $Discovery = Prop $App 'discovery'
    $Artifact = Prop $App 'downloadedArtifact'
    $Manifest = Prop $Discovery 'manifestMetadata'
    $Selected = Prop $Discovery 'selectedInstaller'
    $Status = [string](Prop $Discovery 'status' '')
    $Latest = [string](Prop $Discovery 'latestVersion' '')
    $Folder = [string](Prop $App 'folderName' '')
    if ([string]::IsNullOrWhiteSpace($ApprovedVersion) -or
        ($Status -ne 'Current' -and $Status -ne 'UpdateAvailable') -or
        ($Status -eq 'Current' -and $Latest -ne $ApprovedVersion) -or
        ($Status -eq 'UpdateAvailable' -and ([string]::IsNullOrWhiteSpace($Latest) -or $Latest -eq $ApprovedVersion -or
            -not $Folder.EndsWith("-$ApprovedVersion", [System.StringComparison]::OrdinalIgnoreCase)))) {
        $Issues.Add('approved version or its existing pinned folder is inconsistent with Phase 1')
    }
    if ([string](Prop $Manifest 'packageIdentifier' '') -cne $Id -or
        [string](Prop $Manifest 'packageVersion' '') -cne $ApprovedVersion -or
        [string](Prop $Manifest 'source' '') -notmatch '^https://raw\.githubusercontent\.com/microsoft/winget-pkgs/') {
        $Issues.Add('exact-version official WinGet installer-manifest provenance is missing')
    }
    $ExpectedArchitecture = [string](Prop $App 'architecture' '')
    $ExpectedScope = switch -Regex ([string](Prop $App 'installBehavior' '')) {
        '^(?i:system)$' { 'machine'; break }
        '^(?i:user)$' { 'user'; break }
        default { '' }
    }
    $SelectedArchitecture = [string](Prop $Selected 'architecture' '')
    $SelectedScope = [string](Prop $Selected 'scope' '')
    $ManifestHash = [string](Prop $Selected 'installerSha256' '')
    if (-not $ExpectedScope -or (Prop $Artifact 'scopeReviewRequired' $false) -eq $true) {
        $Issues.Add('deployment scope needs review; set the intended behavior and rerun Phase 2')
    }
    if ($null -eq $Selected -or
        -not (Test-CompatibleInstallerArchitecture -TargetArchitecture $ExpectedArchitecture -InstallerArchitecture $SelectedArchitecture) -or
        ($ExpectedScope -and $SelectedScope -ne $ExpectedScope) -or
        $ManifestHash -notmatch '^[A-Fa-f0-9]{64}$') {
        $Issues.Add("no compatible manifest installer matching target architecture '$ExpectedArchitecture' and scope '$ExpectedScope'")
    }
    if ([string](Prop $Artifact 'version' '') -ne $ApprovedVersion) {
        $Issues.Add('downloaded installer version does not match approval')
    }
    if ([string](Prop $Artifact 'manifestUrl' '') -cne [string](Prop $Manifest 'source' '') -or
        [string](Prop $Artifact 'manifestSha256' '') -ine $ManifestHash -or
        [string](Prop $Artifact 'architecture' '') -ne $SelectedArchitecture -or
        [string](Prop $Artifact 'scope' '') -ne $SelectedScope) {
        $Issues.Add('Phase 2 artifact is not bound to the selected manifest URL, hash, architecture, and scope')
    }
    $InstallerPath = [string](Prop $Artifact 'filePath' '')
    $ExpectedHash = [string](Prop $Artifact 'sha256' '')
    if (-not $InstallerPath -or -not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
        $Issues.Add('downloaded installer file is missing')
    } else {
        try {
            $ActualHash = (Get-FileHash -LiteralPath $InstallerPath -Algorithm SHA256 -ErrorAction Stop).Hash
        } catch {
            $ActualHash = $null
            $Issues.Add("cannot read downloaded installer for SHA-256 verification: $($_.Exception.Message)")
        }
        if ($null -ne $ActualHash) {
            if ($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$' -or
                $ActualHash -ne $ExpectedHash -or $ExpectedHash -ine $ManifestHash) {
                $Issues.Add('downloaded installer SHA-256 does not match its exact manifest entry')
            } else {
                try {
                    $Installer = Get-Item -LiteralPath $InstallerPath -ErrorAction Stop
                    [void](MakeSnippets $App $Installer $ExpectedHash)
                } catch {
                    $Issues.Add($_.Exception.Message)
                }
            }
        }
    }
    $Detection = Prop $App 'detection'
    $DetectionPath = [string](Prop $Detection 'registryPath' '')
    $DetectionValueName = [string](Prop $Detection 'valueName' '')
    $DetectionVersion = [string](Prop $Detection 'expectedVersion' '')
    if ([string](Prop $Detection 'method' '') -ne 'registry' -or
        [string]::IsNullOrWhiteSpace($DetectionPath) -or
        [string]::IsNullOrWhiteSpace($DetectionValueName) -or
        [string]::IsNullOrWhiteSpace($DetectionVersion)) {
        $Issues.Add('registry detection path, value name, or expected version is missing')
    } elseif ($DetectionValueName -eq 'DisplayName' -and
        -not (Test-VersionedDisplayName $DetectionVersion $ApprovedVersion)) {
        $Issues.Add('DisplayName detection does not contain the approved version')
    } elseif (-not (Test-StaticCommandEvidence -Evidence (Prop $Detection 'evidence') -ExpectedValue $DetectionPath `
            -InstallerHash $ExpectedHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer')) -or
        -not (Test-StaticCommandEvidence -Evidence (Prop $Detection 'versionEvidence') -ExpectedValue $DetectionVersion `
            -InstallerHash $ExpectedHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer'))) {
        $Issues.Add('detection path/value/version provenance is missing or below 0.70 confidence')
    } elseif (-not (Test-VersionEquivalent -Left $DetectionVersion -Right $ApprovedVersion) -and
        -not ($DetectionValueName -eq 'DisplayName' -and (Test-VersionedDisplayName $DetectionVersion $ApprovedVersion))) {
        $Mapping = Prop $Detection 'versionMapping'
        if ($null -eq $Mapping -or
            [string](Prop $Mapping 'approvedVersion' '') -ne $ApprovedVersion -or
            [string](Prop $Mapping 'registryVersion' '') -ne $DetectionVersion -or
            [string]::IsNullOrWhiteSpace([string](Prop $Mapping 'source' '')) -or
            [string](Prop $Mapping 'sourceType' '') -notin @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer') -or
            (Prop $Mapping 'staticVerified' $false) -ne $true -or
            [string](Prop $Mapping 'evidenceStatus' '') -ne 'candidate' -or
            (Get-EvidenceConfidence $Mapping) -lt 0.70 -or
            [string]::IsNullOrWhiteSpace([string](Prop $Mapping 'confidenceRationale' ''))) {
            $Issues.Add('detection version differs from approval without a source-backed mapping at confidence >= 0.70')
        }
    }
    return @($Issues.ToArray())
}

$TemplateDir = FindTemplate
$TemplateHash = Get-DirectoryContentHash $TemplateDir
$Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
$AllApps = @(Prop $Queue 'apps' @())
if ($AllApps.Count -eq 0) { throw 'Queue contains no applications.' }
$Targets = @($AllApps | Where-Object {
    (($null -eq $WingetId -or $WingetId.Count -eq 0) -or $_.wingetId -in $WingetId) -and
    (($null -eq $AppFolderName -or $AppFolderName.Count -eq 0) -or $_.folderName -in $AppFolderName)
})
if ($Targets.Count -eq 0) { throw 'No matching applications.' }
$ReadinessFailures = New-Object System.Collections.Generic.List[object]
$ReadyTargets = New-Object System.Collections.Generic.List[object]
foreach ($CandidateApp in $Targets) {
    $Issues = @((Get-AppVersionConsistencyIssues -App $CandidateApp -RequireArtifact)) + @(Get-Phase3ReadinessIssues $CandidateApp)
    if ($Issues.Count -gt 0) {
        $ReadinessFailures.Add([pscustomobject]@{
            WingetId = [string](Prop $CandidateApp 'wingetId' '')
            Version = [string](Prop $CandidateApp 'version' '')
            MissingEvidence = $Issues -join '; '
        })
    } else {
        $ReadyTargets.Add($CandidateApp)
    }
}
$Summary = @()
if ($ReadinessFailures.Count -gt 0) {
    if (-not $ContinueOnError) {
        Write-Host '[Phase 3] ALL-TARGET READINESS GATE: no wrappers or archives were changed. Resolve every blocker, rerun Phase 1/2, then retry.' -ForegroundColor Red
    } else {
        Write-Host '[Phase 3] CONTINUE MODE: the listed apps will be skipped; ready apps will be processed. This phase will report failure if any app is blocked.' -ForegroundColor Yellow
    }
    $ReadinessFailures | Format-Table -Wrap -AutoSize
    if (-not $ContinueOnError) {
        throw "Phase 3 readiness gate blocked $($ReadinessFailures.Count) of $($Targets.Count) target app(s); no target was wrapped."
    }
    foreach ($Failure in $ReadinessFailures) {
        $Summary += [pscustomobject]@{
            FolderName = $Failure.WingetId
            Action = 'Failed'
            Engine = ''
            Installer = ''
            InstallEvidence = ''
            UninstallEvidence = ''
            Reason = $Failure.MissingEvidence
        }
    }
    $Targets = @($ReadyTargets.ToArray())
}
$QueueChanged = $false
$TargetIndex = 0
foreach ($App in $Targets) {
    $TargetIndex++
    $folder = [string](Prop $App 'folderName' '')
    $promoteFolder = $false
    $discovery = Prop $App 'discovery'
    $proposedFolder = [string](Prop $discovery 'proposedFolderName' '')
    $approvedVersion = [string](Prop $App 'version' '')
    if ($proposedFolder -match '^[A-Za-z0-9][A-Za-z0-9._-]*$' -and
        [string](Prop $discovery 'status' '') -eq 'Current' -and
        [string](Prop $discovery 'latestVersion' '') -eq $approvedVersion -and
        -not [string]::Equals($proposedFolder, $folder, [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($null -eq (Prop $App 'supersededPsadtPackage')) {
            $oldPackage = Prop $App 'psadtPackage'
            $oldPath = [string](Prop $oldPackage 'packageDir' '')
            $hasRecordedPath = -not [string]::IsNullOrWhiteSpace($oldPath)
            if (-not $hasRecordedPath -and $folder -match '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
                $oldPath = Join-Path $PackagesDir $folder
            }
            if (-not [string]::IsNullOrWhiteSpace($folder)) {
                SetProp $App 'supersededPsadtPackage' ([PSCustomObject]@{
                    folderName = $folder
                    version = [string](Prop (Prop $App 'downloadedArtifact') 'version' '')
                    packageDir = $oldPath
                    packageDirRecorded = $hasRecordedPath
                    archivedAt = $null
                    archivePath = $null
                })
            }
        }
        $folder = $proposedFolder
        $promoteFolder = $true
    }
    $appLabel = [string](Prop $App 'name' (Prop $App 'wingetId' $folder))
    Write-Host "[Phase 3][$TargetIndex/$($Targets.Count)] $appLabel ($folder): checking installer and package inputs."
    try {
    if ($folder -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]*$') { throw "Unsafe folderName: $folder" }
    $artifact = Prop $App 'downloadedArtifact'
    if ([string](Prop $artifact 'version' '') -ne $approvedVersion) {
        throw "Phase 3 blocked for '$($App.wingetId)': installer artifact version does not match the approved version. Run Phase 2."
    }
    $installerPath = [string](Prop $artifact 'filePath' '')
    if ($promoteFolder) {
        $artifactVersion = [string](Prop $artifact 'version' '')
        if ($artifactVersion -ne $approvedVersion) {
            throw "Version-folder migration blocked for '$($App.wingetId)': downloadedArtifact.version '$artifactVersion' does not match approved version '$approvedVersion'. Run Phase 2."
        }
        $expectedDownloadDir = Join-Path $DownloadsDir $folder
        if (-not $installerPath -or -not (Test-PathWithinDirectory -Path $installerPath -Directory $expectedDownloadDir)) {
            throw "Version-folder migration blocked for '$($App.wingetId)': installer is not in the proposed version folder '$expectedDownloadDir'. Run Phase 2."
        }
    }
    if (-not (Test-Path -LiteralPath $installerPath -PathType Leaf)) {
        $fallback = Join-Path $DownloadsDir $folder
        if (-not (Test-Path -LiteralPath $fallback -PathType Container)) { throw "Installer directory missing for $folder" }
        $filesFound = @(Get-ChildItem -LiteralPath $fallback -File | Where-Object Extension -in '.exe', '.msi')
        if ($filesFound.Count -ne 1) { throw "Expected exactly one installer for $folder; found $($filesFound.Count)." }
        $installerPath = $filesFound[0].FullName
    }
    $installer = Get-Item -LiteralPath $installerPath
    $expectedHash = [string](Prop $artifact 'sha256' '')
    if ($expectedHash -notmatch '^[A-Fa-f0-9]{64}$') {
        throw "Missing or invalid SHA-256 metadata for $folder. Run Get-WingetAppInstaller.ps1 first."
    }
    $actualHash = (Get-FileHash -LiteralPath $installer.FullName -Algorithm SHA256).Hash
    if ($actualHash -ne $expectedHash) {
        throw "Installer SHA-256 mismatch for $folder. Run Get-WingetAppInstaller.ps1 before packaging."
    }
    Write-Host "[Phase 3][$TargetIndex/$($Targets.Count)] $appLabel ($folder): installer SHA-256 matches queue metadata; checking install/uninstall command evidence."
    $snippets = MakeSnippets $App $installer $actualHash
    $detection = Prop $App 'detection'
    $detectionPath = [string](Prop $detection 'registryPath' '')
    $detectionValueName = [string](Prop $detection 'valueName' '')
    $detectionVersion = [string](Prop $detection 'expectedVersion' '')
    if ([string](Prop $detection 'method' '') -ne 'registry' -or
        [string]::IsNullOrWhiteSpace($detectionPath) -or
        [string]::IsNullOrWhiteSpace($detectionValueName) -or
        [string]::IsNullOrWhiteSpace($detectionVersion)) {
        throw "No static detection candidate for $($App.name). Record a source-backed registry path, value name, and expected version during onboarding before Phase 3."
    }
    if (-not (Test-StaticCommandEvidence -Evidence (Prop $detection 'evidence') -ExpectedValue $detectionPath `
        -InstallerHash $actualHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer')) -or
        -not (Test-StaticCommandEvidence -Evidence (Prop $detection 'versionEvidence') -ExpectedValue $detectionVersion `
        -InstallerHash $actualHash -AllowedSourceTypes @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer'))) {
        throw "Detection candidate for $($App.name) lacks supported static source evidence. Record the manifest/vendor/installer source before Phase 3."
    }
    $versionMapping = Prop $detection 'versionMapping'
    if (-not (Test-VersionEquivalent -Left $detectionVersion -Right $approvedVersion) -and
        -not ($detectionValueName -eq 'DisplayName' -and (Test-VersionedDisplayName $detectionVersion $approvedVersion))) {
        if ($null -eq $versionMapping -or
            [string](Prop $versionMapping 'approvedVersion' '') -ne $approvedVersion -or
            [string](Prop $versionMapping 'registryVersion' '') -ne $detectionVersion -or
            [string]::IsNullOrWhiteSpace([string](Prop $versionMapping 'source' '')) -or
            [string](Prop $versionMapping 'sourceType' '') -notin @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer') -or
            ([string](Prop $versionMapping 'sourceType' '') -eq 'installer-metadata' -and
                [string](Prop $versionMapping 'installerSha256' '') -ne $actualHash) -or
            (Prop $versionMapping 'staticVerified' $false) -ne $true -or
            [string](Prop $versionMapping 'evidenceStatus' '') -ne 'candidate' -or
            (Get-EvidenceConfidence $versionMapping) -lt 0.70 -or
            [string]::IsNullOrWhiteSpace([string](Prop $versionMapping 'confidenceRationale' ''))) {
            throw "Detection version '$detectionVersion' does not match approved '$approvedVersion' and has no static source-backed version mapping."
        }
    }
    $source = Get-Content -LiteralPath (Join-Path $TemplateDir 'Invoke-AppDeployToolkit.ps1') -Raw -Encoding UTF8
    foreach ($item in @(@('AppVendor','vendor'), @('AppName','name'), @('AppVersion','version'))) {
        $key = $item[0]
        $value = SQ ([string](Prop $App $item[1] ''))
        $pattern = '(?m)(\b' + $key + '\s*=\s*)''[^'']*'''
        $source = [regex]::Replace($source, $pattern, [System.Text.RegularExpressions.MatchEvaluator]{
            param($m) $m.Groups[1].Value + "'$value'"
        })
    }
    $date = Get-Date -Format 'yyyy-MM-dd'
    $source = [regex]::Replace($source, '(?m)(\bAppScriptDate\s*=\s*)''[^'']*''', [System.Text.RegularExpressions.MatchEvaluator]{
        param($m) $m.Groups[1].Value + "'$date'"
    })
    $source = [regex]::Replace($source, '(?m)(\bAppScriptAuthor\s*=\s*)''[^'']*''', [System.Text.RegularExpressions.MatchEvaluator]{
        param($m) $m.Groups[1].Value + "'Intune-PSADT4-Pipeline'"
    })
    $processes = @((Prop (Prop $App 'psadt') 'closeProcesses' @()) | Where-Object {
        -not [string]::IsNullOrWhiteSpace([string]$_)
    })
    if ($processes.Count -gt 0) {
        $literals = ($processes | ForEach-Object { "'$(SQ ([string]$_))'" }) -join ', '
        $close = "Show-ADTInstallationWelcome -CloseProcesses @($literals) -CloseProcessesCountdown 60"
        $source = Inject $source '## <Perform Pre-Installation tasks here>' $close
        $source = Inject $source '## <Perform Pre-Uninstallation tasks here>' $close
    }
    $source = Inject $source '## <Perform Installation tasks here>' $snippets.Install
    $source = Inject $source '## <Perform Uninstallation tasks here>' $snippets.Uninstall
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
    if (@($errors).Count -gt 0) { throw "Generated script invalid for ${folder}: $($errors[0].Message)" }
    $target = Join-Path $PackagesDir $folder
    $manifestPath = Join-Path $target 'psadt-package.json'
    $queueInputs = [PSCustomObject]@{
        installCommandLine = (Prop (Prop $App 'installCommand') 'commandLine')
        uninstallCommandLine = (Prop (Prop $App 'uninstallCommand') 'commandLine')
        uninstallMode = (Prop (Prop $App 'uninstallCommand') 'mode')
        productCodes = @(Prop (Prop $App 'uninstallCommand') 'productCodes' @())
        psadt = (Prop $App 'psadt')
        productCode = (Prop (Prop $App 'downloadedArtifact') 'productCode')
        versionMapping = $versionMapping
    }
    $EvidenceFingerprint = ConvertTo-Json -InputObject ([PSCustomObject]@{
        install = $snippets.InstallEvidence
        uninstall = $snippets.UninstallEvidence
        queueInputs = $queueInputs
        detection = [PSCustomObject]@{
            path = $detectionPath
            valueName = $detectionValueName
            expectedVersion = $detectionVersion
            evidence = (Prop $detection 'evidence')
            versionEvidence = (Prop $detection 'versionEvidence')
            versionMapping = $versionMapping
        }
    }) -Depth 10 -Compress
    $buildFingerprint = Get-BuildFingerprint $TemplateHash $folder $installer.Name $actualHash $source $EvidenceFingerprint
    $packageCurrent = $false
    $rebuildReason = if ($Force) { 'Force requested' } else { 'Package does not exist' }
    if (Test-Path -LiteralPath $target -PathType Container) {
        $rebuildReason = if ($Force) { 'Force requested' } else { 'Package inputs or contents changed' }
        if (-not $Force -and (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
            try {
                $existingManifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            } catch {
                $existingManifest = $null
                $rebuildReason = 'Package manifest is invalid; rebuilding'
            }
            if ($null -ne $existingManifest) {
                $scriptPath = Join-Path $target 'Invoke-AppDeployToolkit.ps1'
                $hashAlgorithm = [string](Prop $existingManifest 'packageContentHashAlgorithm' '')
                $existingFingerprint = [string](Prop $existingManifest 'buildFingerprint' '')
                $fingerprintMatches = $existingFingerprint -eq $buildFingerprint
                if (-not $fingerprintMatches -and [string]::IsNullOrWhiteSpace($hashAlgorithm)) {
                    $legacyTemplateHash = Get-PackageContentHash -Directory $TemplateDir -LegacyOrder
                    $fingerprintMatches = $existingFingerprint -eq (Get-BuildFingerprint $legacyTemplateHash $folder $installer.Name $actualHash $source $EvidenceFingerprint)
                    if (-not $fingerprintMatches) {
                        $legacyTemplateHash = Get-AlternateLegacyPackageContentHash -Directory $TemplateDir
                        if ($legacyTemplateHash) {
                            $fingerprintMatches = $existingFingerprint -eq (Get-BuildFingerprint $legacyTemplateHash $folder $installer.Name $actualHash $source $EvidenceFingerprint)
                        }
                    }
                }
                $packageCurrent = (Prop $existingManifest 'schemaVersion' 0) -eq 1 -and
                    (Prop $existingManifest 'folderName' '') -eq $folder -and
                    (Prop $existingManifest 'version' '') -eq [string](Prop $App 'version' '') -and
                    (Prop $existingManifest 'installerName' '') -eq $installer.Name -and
                    (Prop $existingManifest 'installerSha256' '') -eq $actualHash -and
                    $null -ne (Prop $existingManifest 'validationInputs') -and
                    $fingerprintMatches -and
                    (Test-PackageContentHash -Directory $target -ExpectedHash ([string](Prop $existingManifest 'packageContentSha256' '')) -Algorithm $hashAlgorithm) -and
                    (Test-Path -LiteralPath $scriptPath -PathType Leaf) -and
                    (Prop $existingManifest 'scriptSha256' '') -eq (Get-FileHash -LiteralPath $scriptPath -Algorithm SHA256).Hash
                if (-not $packageCurrent) { $rebuildReason = 'Package inputs or contents changed' }
            }
        } elseif (-not $Force) {
            $rebuildReason = 'Existing package has no freshness manifest; rebuilding'
        }
    }
    if ($packageCurrent) {
        $buildFingerprint = [string](Prop $existingManifest 'buildFingerprint' '')
        $entry = [string]$existingManifest.entryPoint
        $meta = Prop $App 'psadtPackage'
        if ($null -eq $meta) {
            $meta = [pscustomobject]@{}
            SetProp $App 'psadtPackage' $meta
            $QueueChanged = $true
        }
        $metadataValues = [ordered]@{
            packageDir = $target
            entryPoint = $entry
            scriptPath = (Join-Path $target 'Invoke-AppDeployToolkit.ps1')
            wrappedAt = [string]$existingManifest.builtAt
            buildFingerprint = $buildFingerprint
            manifestPath = $manifestPath
        }
        foreach ($metadataName in $metadataValues.Keys) {
            if ([string](Prop $meta $metadataName '') -cne [string]$metadataValues[$metadataName]) {
                SetProp $meta $metadataName $metadataValues[$metadataName]
                $QueueChanged = $true
            }
        }
        if ($promoteFolder) {
            SetProp $App 'folderName' $folder
            $QueueChanged = $true
        }
        $Summary += [pscustomobject]@{
            FolderName = $folder
            Action = 'Skipped/Current'
            Engine = $snippets.Engine
            Installer = $installer.Name
            InstallEvidence = [string](Prop $snippets.InstallEvidence 'source' '')
            UninstallEvidence = [string](Prop $snippets.UninstallEvidence 'source' '')
            Reason = 'Inputs and package contents match'
        }
        Write-Host "[Phase 3][$TargetIndex/$($Targets.Count)] $appLabel ($folder): wrapper is current; skipping rebuild."
        continue
    }
    Write-Host "[Phase 3][$TargetIndex/$($Targets.Count)] $appLabel ($folder): building wrapper ($rebuildReason)."
    $staging = Join-Path $PackagesDir ('.staging-' + [guid]::NewGuid().ToString('N'))
    $old = Join-Path $PackagesDir ('.previous-' + [guid]::NewGuid().ToString('N'))
    $cleanupWarning = ''
    try {
        Copy-Item -LiteralPath $TemplateDir -Destination $staging -Recurse -Force
        $files = Join-Path $staging 'Files'
        if (-not (Test-Path -LiteralPath $files -PathType Container)) {
            New-Item -ItemType Directory -Path $files -Force | Out-Null
        }
        Copy-Item -LiteralPath $installer.FullName -Destination (Join-Path $files $installer.Name) -Force
        [System.IO.File]::WriteAllText((Join-Path $staging 'Invoke-AppDeployToolkit.ps1'), $source, [System.Text.UTF8Encoding]::new($false))
        $stagedInstaller = Join-Path $files $installer.Name
        $stagedHash = (Get-FileHash -LiteralPath $stagedInstaller -Algorithm SHA256).Hash
        if ($stagedHash -ne $actualHash) { throw "Installer hash changed while staging package for $folder." }
        $entry = if (Test-Path -LiteralPath (Join-Path $staging 'Invoke-AppDeployToolkit.exe')) {
            'Invoke-AppDeployToolkit.exe'
        } else { 'Invoke-AppDeployToolkit.ps1' }
        $builtAt = Get-Date -Format o
        $scriptHash = (Get-FileHash -LiteralPath (Join-Path $staging 'Invoke-AppDeployToolkit.ps1') -Algorithm SHA256).Hash
        $packageContentHash = Get-DirectoryContentHash $staging
        $manifest = [pscustomobject]@{
            schemaVersion = 1
            folderName = $folder
            version = [string](Prop $App 'version' '')
            installerName = $installer.Name
            installerSha256 = $actualHash
            buildFingerprint = $buildFingerprint
            scriptSha256 = $scriptHash
            packageContentSha256 = $packageContentHash
            packageContentHashAlgorithm = 'sha256-ordinal-path-v1'
            installCommandEvidence = $snippets.InstallEvidence
            uninstallCommandEvidence = $snippets.UninstallEvidence
            validationInputs = $queueInputs
            detectionCandidate = [PSCustomObject]@{
                method = 'registry'
                registryPath = $detectionPath
                valueName = $detectionValueName
                expectedVersion = $detectionVersion
                evidence = (Prop $detection 'evidence')
                versionEvidence = (Prop $detection 'versionEvidence')
            }
            entryPoint = $entry
            builtAt = $builtAt
        }
        [System.IO.File]::WriteAllText(
            (Join-Path $staging 'psadt-package.json'),
            (ConvertTo-Json -InputObject $manifest -Depth 10),
            [System.Text.UTF8Encoding]::new($false)
        )
        $archiveInfo = New-SupersededPackageArchive -App $App -CurrentFolder $folder
        if ($null -ne $archiveInfo) {
            $supersededMeta = Prop $App 'supersededPsadtPackage'
            SetProp $supersededMeta 'archivePath' $archiveInfo.Path
            SetProp $supersededMeta 'archivedAt' $archiveInfo.ArchivedAt
        }
        if (Test-Path -LiteralPath $target) { Move-Item -LiteralPath $target -Destination $old }
        try { Move-Item -LiteralPath $staging -Destination $target }
        catch {
            if (Test-Path -LiteralPath $old) { Move-Item -LiteralPath $old -Destination $target }
            throw
        }
        if (Test-Path -LiteralPath $old) {
            try { Remove-Item -LiteralPath $old -Recurse -Force }
            catch { $cleanupWarning = " Previous package retained at '$old' because cleanup failed: $($_.Exception.Message)" }
        }
    } finally {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    }
    $meta = Prop $App 'psadtPackage'
    if ($null -eq $meta) { $meta = [pscustomobject]@{}; SetProp $App 'psadtPackage' $meta }
    $entry = if (Test-Path -LiteralPath (Join-Path $target 'Invoke-AppDeployToolkit.exe')) {
        'Invoke-AppDeployToolkit.exe'
    } else { 'Invoke-AppDeployToolkit.ps1' }
    SetProp $meta 'packageDir' $target
    SetProp $meta 'entryPoint' $entry
    SetProp $meta 'scriptPath' (Join-Path $target 'Invoke-AppDeployToolkit.ps1')
    SetProp $meta 'wrappedAt' $builtAt
    SetProp $meta 'buildFingerprint' $buildFingerprint
    SetProp $meta 'manifestPath' (Join-Path $target 'psadt-package.json')
    if ($promoteFolder) { SetProp $App 'folderName' $folder }
    SetProp $App 'vmVerified' $false
    foreach ($evidenceName in @('vmName', 'verifiedInstallExitCode', 'verifiedUninstallExitCode', 'verifiedInstallLocation', 'intuneWinPackage')) {
        if ($null -ne $App.PSObject.Properties[$evidenceName]) { $App.PSObject.Properties.Remove($evidenceName) }
    }
    $QueueChanged = $true
    $Summary += [pscustomobject]@{
        FolderName = $folder
        Action = 'Built'
        Engine = $snippets.Engine
        Installer = $installer.Name
        InstallEvidence = [string](Prop $snippets.InstallEvidence 'source' '')
        UninstallEvidence = [string](Prop $snippets.UninstallEvidence 'source' '')
        Reason = $rebuildReason + $cleanupWarning
    }
    Write-Host "[Phase 3][$TargetIndex/$($Targets.Count)] $appLabel ($folder): wrapper built; Phase 4 VM validation is still required."
    } catch {
        Write-Host "[Phase 3][$TargetIndex/$($Targets.Count)] $appLabel ($folder): BLOCKED/FAILED: $($_.Exception.Message)" -ForegroundColor Red
        $Summary += [pscustomobject]@{
            FolderName = $folder
            Action = 'Failed'
            Engine = ''
            Installer = ''
            Reason = $_.Exception.Message
        }
    }
}
if ($QueueChanged) {
    SetProp $Queue 'updatedAt' (Get-Date -Format o)
    $queueBackup = Join-Path $LogsDir ('apps-queue-pre-p3-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.json.bak')
    Copy-Item -LiteralPath $QueuePath -Destination $queueBackup
    $Queue | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
}
$Summary | Format-Table -Wrap -AutoSize
$FailedCount = @($Summary | Where-Object { $_.Action -eq 'Failed' }).Count
Write-Host "[Phase 3] Wrapper generation finished for $($Summary.Count) app(s). Built/skipped status means static source evidence was checked, not runtime verification; Phase 4 tests the prepared install, uninstall, and detection behavior."
if ($FailedCount -gt 0) { throw "$FailedCount package(s) failed; resolve missing or unsupported onboarding source evidence before retrying. Phase 4 will not discover or populate those inputs. Successful wrappers still require Phase 4 runtime validation." }
