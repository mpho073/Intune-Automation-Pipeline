$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Message)
    $DidThrow = $false
    try { & $Action } catch { $DidThrow = $true }
    Assert-True $DidThrow $Message
}

function Write-TestQueue {
    param($Value, [string]$Path)
    $Json = ConvertTo-Json -InputObject $Value -Depth 20
    [System.IO.File]::WriteAllText($Path, $Json, [System.Text.UTF8Encoding]::new($false))
}

function Read-TestQueue {
    param([string]$Path)
    return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Set-TestManifestEvidence {
    param($Application, [string]$Version)
    $MockPayload = [System.Text.Encoding]::UTF8.GetBytes("mock installer $Version")
    $Hasher = [System.Security.Cryptography.SHA256]::Create()
    try {
        $Sha256 = [System.BitConverter]::ToString($Hasher.ComputeHash($MockPayload)).Replace('-', '')
    } finally {
        $Hasher.Dispose()
    }
    $ManifestUrl = "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/t/Test/Package/$Version/Test.Package.installer.yaml"
    $SelectedInstaller = [PSCustomObject]@{
        architecture = 'x64'
        scope = 'machine'
        installerSha256 = $Sha256
    }
    $Application.discovery | Add-Member -NotePropertyName manifestMetadata -NotePropertyValue ([PSCustomObject]@{
        packageIdentifier = 'Test.Package'
        packageVersion = $Version
        parserVersion = 3
        source = $ManifestUrl
        installerCandidates = @($SelectedInstaller)
    }) -Force
    $Application.discovery | Add-Member -NotePropertyName selectedInstaller -NotePropertyValue $SelectedInstaller -Force
}

$TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('WingetInstallerTests-' + [guid]::NewGuid().ToString('N'))
$ScriptsDir = Join-Path $TestRoot 'scripts'
$ConfigDir = Join-Path $TestRoot 'config'
$DownloadsDir = Join-Path $TestRoot 'winget-downloads'
$PackagesDir = Join-Path $TestRoot 'psadt-packages'
$LogsDir = Join-Path $TestRoot 'logs'
$QueuePath = Join-Path $ConfigDir 'apps-queue.json'
$ScriptPath = Join-Path $ScriptsDir 'Get-WingetAppInstaller.ps1'
New-Item -ItemType Directory -Path $ScriptsDir, $ConfigDir, $DownloadsDir, $PackagesDir, $LogsDir -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\Get-WingetAppInstaller.ps1') -Destination $ScriptPath
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\OnboardingCompatibility.ps1') -Destination $ScriptsDir
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\QueueContract.ps1') -Destination $ScriptsDir

$OldPackagePath = Join-Path $PackagesDir 'Test-App-1.0'
New-Item -ItemType Directory -Path $OldPackagePath -Force | Out-Null
[System.IO.File]::WriteAllText((Join-Path $OldPackagePath 'psadt-package.json'), '{"schemaVersion":1,"version":"1.0"}')

$global:MockWingetCalls = 0
$global:MockWingetFailure = $false
$global:MockWrongPayload = $false
$global:MockFailedIds = @()
$global:MockWrongPayloadIds = @()
$global:MockSpacedIds = @()
function global:winget.exe {
    $global:MockWingetCalls++
    $Arguments = @($args)
    $global:MockLastWingetArgs = $Arguments
    $Id = [string]$Arguments[[Array]::IndexOf($Arguments, '--id') + 1]
    if ($global:MockWingetFailure -or $Id -in $global:MockFailedIds) {
        $global:LASTEXITCODE = 23
        return
    }
    $DirectoryIndex = [Array]::IndexOf($Arguments, '--download-directory')
    $VersionIndex = [Array]::IndexOf($Arguments, '--version')
    $ScopeIndex = [Array]::IndexOf($Arguments, '--scope')
    if ($DirectoryIndex -lt 0 -or $VersionIndex -lt 0 -or $ScopeIndex -lt 0 -or
        [string]$Arguments[$ScopeIndex + 1] -notin @('machine', 'user')) {
        throw 'Mock received a malformed WinGet command.'
    }
    $Directory = [string]$Arguments[$DirectoryIndex + 1]
    $Version = [string]$Arguments[$VersionIndex + 1]
    $Prefix = if ($Id -in $global:MockSpacedIds) { 'Mock Installer-' } else { 'MockInstaller-' }
    $Name = $Prefix + ($Version -replace '[^A-Za-z0-9._-]', '_') + '.exe'
    $Payload = if ($global:MockWrongPayload -or $Id -in $global:MockWrongPayloadIds) { "tampered installer $Version" } else { "mock installer $Version" }
    [System.IO.File]::WriteAllText((Join-Path $Directory $Name), $Payload)
    Write-Output 'MOCK WINGET DOWNLOAD OUTPUT'
    $global:LASTEXITCODE = 0
}

function Invoke-Phase2 {
    param([switch]$Force)
    return (& $ScriptPath -WingetId 'Test.Package' -Force:$Force *>&1 | Out-String)
}

try {
    & {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
        foreach ($Name in @('Get-PropertyValue', 'Test-ArtifactBoundDiagnosticDetection')) {
            $Definition = $Ast.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name }, $true)
            if ($null -eq $Definition) { throw "Missing $Name" }
            . ([scriptblock]::Create($Definition.Extent.Text))
        }
        $Hash = 'A' * 64
        $Code = '{01234567-89AB-CDEF-0123-456789ABCDEF}'
        $Path = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$Code"
        $Detection = [pscustomobject]@{
            method='registry'; registryPath=$Path; valueName='DisplayVersion'; expectedVersion='1.0'; check32BitOn64System=$true
            evidence=[pscustomobject]@{ installerSha256=$Hash; value=$Path }
            versionEvidence=[pscustomobject]@{ installerSha256=$Hash; value='1.0' }
            diagnosticObservation=[pscustomobject]@{
                registryView='32-bit'; valueName='DisplayVersion'; observedValue='1.0'; sid='S-1-5-18'
                installerSha256=$Hash; fullPhase4Pass=$false
            }
        }
        Assert-True (Test-ArtifactBoundDiagnosticDetection $Detection $Hash $Code '1.0') 'same-artifact SYSTEM diagnostic detection is retained'
        Assert-True (-not (Test-ArtifactBoundDiagnosticDetection $Detection ('B' * 64) $Code '1.0')) 'changed artifact does not retain prior diagnostic detection'
        Assert-True (-not (Test-ArtifactBoundDiagnosticDetection $Detection $Hash $Code '2.0')) 'changed MSI version does not retain prior diagnostic detection'
        $Detection.check32BitOn64System = $false
        Assert-True (-not (Test-ArtifactBoundDiagnosticDetection $Detection $Hash $Code '1.0')) 'conflicting view does not retain prior diagnostic detection'
        $Detection.check32BitOn64System = $true
        $Detection.diagnosticObservation.sid = 'S-1-5-21'
        Assert-True (-not (Test-ArtifactBoundDiagnosticDetection $Detection $Hash $Code '1.0')) 'non-SYSTEM observation does not retain diagnostic detection'
        $Definition = $Ast.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'Write-Phase2Summary' }, $true)
        . ([scriptblock]::Create($Definition.Extent.Text))
        $Rows = @(1..19 | ForEach-Object {
            [pscustomobject]@{ App="Test.App$_"; Version='1.0'; Architecture='x64'; Status='Blocked'; Issues=@('Review the exact source and approved installer before retrying.') }
        })
        Assert-True ($Rows.Count -eq 19) 'summary fixture includes all test apps'
        foreach ($Width in @(80,120)) {
            $Lines = @(Write-Phase2Summary -Rows $Rows -Width $Width 6>&1 | ForEach-Object { "$_" })
            Assert-True (@($Lines | Where-Object Length -gt $Width).Count -eq 0) "Phase 2 table fits $Width columns"
            foreach ($Row in $Rows) {
                Assert-True (@($Lines | Where-Object { $_ -match ('^' + [regex]::Escape($Row.App) + '\s') }).Count -eq 1) "$($Row.App) appears in the summary table at $Width columns"
            }
        }
    }
    $App = [PSCustomObject]@{
        wingetId = 'Test.Package'
        version = '1.0'
        folderName = 'Test-App-1.0'
        architecture = 'x64'
        discovery = [PSCustomObject]@{
            latestVersion = '1.0'
            proposedFolderName = 'Test-App-1.0'
            status = 'Current'
        }
        installBehavior = 'system'
        vmVerified = $true
        vmName = 'Old-VM-Approval'
        psadtPackage = [PSCustomObject]@{ packageDir = $OldPackagePath }
        intuneWinPackage = [PSCustomObject]@{ filePath = 'old-build.intunewin' }
    }
    Set-TestManifestEvidence $App '1.0'
    Write-TestQueue ([PSCustomObject]@{ apps = @($App); updatedAt = 'before' }) $QueuePath
    foreach ($Status in @('ApprovedManifestUnavailable', 'DiscoveryFailed')) {
        $App.discovery.status = $Status
        Write-TestQueue ([PSCustomObject]@{ apps = @($App); updatedAt = 'before' }) $QueuePath
        $Before = $global:MockWingetCalls
        Assert-Throws { Invoke-Phase2 } "$Status blocks even a stale selected installer"
        Assert-True ($global:MockWingetCalls -eq $Before) "$Status never invokes a download"
    }
    $App.discovery.status = 'Current'

    $App.discovery.manifestMetadata.packageVersion = 'wrong-version'
    Write-TestQueue ([PSCustomObject]@{ apps = @($App); updatedAt = 'before' }) $QueuePath
    $CallCountBeforeManifestCheck = $global:MockWingetCalls
    Assert-Throws { Invoke-Phase2 } 'incorrect manifest version fails closed'
    Assert-True ($global:MockWingetCalls -eq $CallCountBeforeManifestCheck) 'manifest version mismatch never invokes WinGet'
    $App.discovery.manifestMetadata.packageVersion = '1.0'
    Write-TestQueue ([PSCustomObject]@{ apps = @($App); updatedAt = 'before' }) $QueuePath

    $InitialOutput = Invoke-Phase2
    $Queue = Read-TestQueue $QueuePath
    $App = $Queue.apps[0]
    $FirstArtifact = $App.downloadedArtifact
    $FirstPath = [string]$FirstArtifact.filePath
    $FirstHash = [string]$FirstArtifact.sha256
    Assert-True ($FirstArtifact.version -eq '1.0') 'initial download records approved artifact version'
    Assert-True ($FirstArtifact.manifestUrl -match '/1\.0/Test\.Package\.installer\.yaml$') 'artifact records the exact-version source manifest'
    Assert-True ($FirstArtifact.manifestSha256 -eq $App.discovery.selectedInstaller.installerSha256) 'artifact records the manifest-expected hash'
    Assert-True ($FirstArtifact.scope -eq 'machine' -and $FirstArtifact.architecture -eq 'x64') 'artifact records the selected manifest scope and architecture'
    Assert-True (Test-Path -LiteralPath $FirstPath -PathType Leaf) 'initial download creates the installer'
    Assert-True ($FirstHash -eq (Get-FileHash -LiteralPath $FirstPath -Algorithm SHA256).Hash) 'initial download records its exact SHA-256'
    Assert-True ($global:MockWingetCalls -eq 1) 'initial download invokes mocked WinGet once'
    Assert-True ($InitialOutput -match 'Downloaded') 'initial report identifies a downloaded installer'
    Assert-True ($InitialOutput -match '\[Phase 2\]\[1/1\].*checking approved version') 'download progress identifies the app and current stage'
    Assert-True ($InitialOutput -match 'downloading approved version 1\.0') 'download progress is visible before WinGet runs'
    Assert-True ($InitialOutput -match 'MOCK WINGET DOWNLOAD OUTPUT') 'WinGet download output is not suppressed'
    Assert-True ($InitialOutput -match 'SHA-256 verified and queue metadata saved') 'completion status distinguishes the hash stage'

    $Queue = Read-TestQueue $QueuePath
    $App = $Queue.apps[0]
    $App.discovery.selectedInstaller.installerSha256 = 'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF'
    $QueueBeforeHashMismatch = ConvertTo-Json -InputObject $Queue -Depth 20
    Write-TestQueue $Queue $QueuePath
    $QueueBeforeHashMismatch = [System.IO.File]::ReadAllText($QueuePath)
    $HashMismatchArchiveCount = @(Get-ChildItem -LiteralPath (Join-Path $TestRoot 'archive\winget-downloads') -File -Recurse -ErrorAction SilentlyContinue).Count
    $global:MockWrongPayload = $true
    Assert-Throws { Invoke-Phase2 -Force } 'download hash mismatch is rejected'
    $global:MockWrongPayload = $false
    Assert-True ([System.IO.File]::ReadAllText($QueuePath) -ceq $QueueBeforeHashMismatch) 'manifest hash mismatch leaves queue bytes unchanged'
    Assert-True ((Get-FileHash -LiteralPath $FirstPath -Algorithm SHA256).Hash -eq $FirstHash) 'manifest hash mismatch preserves the prior installer'
    Assert-True (@(Get-ChildItem -LiteralPath (Join-Path $TestRoot 'archive\winget-downloads') -File -Recurse -ErrorAction SilentlyContinue).Count -eq $HashMismatchArchiveCount) 'manifest hash mismatch does not archive the prior installer'
    $Queue = Read-TestQueue $QueuePath
    $Queue.apps[0].discovery.selectedInstaller.installerSha256 = $FirstArtifact.manifestSha256
    $Queue.apps[0] | Add-Member -NotePropertyName detection -NotePropertyValue ([PSCustomObject]@{
        method = 'registry'
        registryPath = 'HKLM:\Software\Curated'
        valueName = 'DisplayVersion'
        expectedVersion = '1.0.1'
        versionMapping = [PSCustomObject]@{ approvedVersion = '1.0'; registryVersion = '1.0.1' }
    }) -Force
    $Queue.apps[0].discovery | Add-Member -NotePropertyName detectionCandidate -NotePropertyValue ([PSCustomObject]@{
        method = 'registry'
        registryPath = 'HKLM:\Software\OlderManifestCandidate'
        valueName = 'DisplayVersion'
        expectedVersion = '1.0.1'
        versionMapping = [PSCustomObject]@{ approvedVersion = '1.0'; registryVersion = '1.0.1' }
    }) -Force
    Write-TestQueue $Queue $QueuePath

    $ReuseOutput = Invoke-Phase2
    Assert-True ($global:MockWingetCalls -eq 2) 'same-version run reuses a matching cached artifact after the rejected hash attempt'
    Assert-True ($ReuseOutput -match 'Reused') 'same-version report identifies a reused installer'
    Assert-True ($ReuseOutput -match 'reusing hash-verified installer') 'cache reuse progress is visible'
    $Queue = Read-TestQueue $QueuePath
    Assert-True ($Queue.apps[0].detection.registryPath -eq 'HKLM:\Software\Curated') 'reusing the same artifact preserves researched detection'
    Assert-True ($Queue.apps[0].detection.versionMapping.registryVersion -eq '1.0.1') 'reusing the same artifact preserves a detection version mapping'
    $Queue.apps[0].detection.PSObject.Properties.Remove('versionMapping')
    $Queue.apps[0].discovery.detectionCandidate.registryPath = 'HKLM:\Software\Curated'
    Write-TestQueue $Queue $QueuePath
    [void](Invoke-Phase2)
    $Queue = Read-TestQueue $QueuePath
    Assert-True ($Queue.apps[0].detection.versionMapping.registryVersion -eq '1.0.1') 'matching discovery mapping fills a missing mapping without replacing researched detection'
    $Queue.apps[0].PSObject.Properties.Remove('detection')
    $Queue.apps[0].discovery.PSObject.Properties.Remove('detectionCandidate')
    Write-TestQueue $Queue $QueuePath

    $Queue = Read-TestQueue $QueuePath
    $App = $Queue.apps[0]
    $App.discovery.status = 'UpdateAvailable'
    $App.discovery.latestVersion = '2.0'
    $App.discovery.proposedFolderName = 'Test-App-2.0'
    Write-TestQueue $Queue $QueuePath
    $PinnedOutput = Invoke-Phase2
    $Queue = Read-TestQueue $QueuePath
    $App = $Queue.apps[0]
    Assert-True ($PinnedOutput -match 'Reused' -and $App.version -eq '1.0' -and $App.folderName -eq 'Test-App-1.0') 'an approved older version reuses its own folder without promoting the newer version'
    Assert-True ($global:MockWingetCalls -eq 2) 'a pinned cached version does not download the newer release'
    $App.discovery.status = 'Current'
    $App.discovery.latestVersion = '1.0'
    $App.discovery.proposedFolderName = 'Test-App-1.0'
    New-Item -ItemType Directory -Path $OldPackagePath -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $OldPackagePath 'psadt-package.json'), '{"schemaVersion":1,"version":"1.0"}')
    $App | Add-Member -NotePropertyName psadtPackage -NotePropertyValue ([PSCustomObject]@{ packageDir = $OldPackagePath }) -Force
    Write-TestQueue $Queue $QueuePath

    $HistoricalBuild = Join-Path $TestRoot 'build\Test-App-1.0\historical.intunewin'
    $StaleTargetBuild = Join-Path $TestRoot 'build\Test-App-2.0\stale.intunewin'
    New-Item -ItemType Directory -Path (Split-Path -Parent $HistoricalBuild), (Split-Path -Parent $StaleTargetBuild) -Force | Out-Null
    [System.IO.File]::WriteAllText($HistoricalBuild, 'old-version build')
    [System.IO.File]::WriteAllText($StaleTargetBuild, 'stale target build')

    $App.version = '2.0'
    $App.discovery.latestVersion = '2.0'
    $App.discovery.proposedFolderName = 'Test-App-2.0'
    $App.discovery.status = 'Current'
    Set-TestManifestEvidence $App '2.0'
    Write-TestQueue $Queue $QueuePath
    Invoke-Phase2

    $Queue = Read-TestQueue $QueuePath
    $App = $Queue.apps[0]
    $NewArtifact = $App.downloadedArtifact
    Assert-True ($App.folderName -eq 'Test-App-2.0') 'version approval switches to the Phase 1 proposed folder'
    Assert-True ($NewArtifact.version -eq '2.0') 'upgrade records the new approved version'
    Assert-True ($global:MockWingetCalls -eq 3) 'version change downloads the newly approved version'
    Assert-True (-not (Test-Path -LiteralPath $FirstPath)) 'old source is removed only after the new queue is saved'
    Assert-True (-not $App.vmVerified) 'version change invalidates VM approval'
    Assert-True ($null -eq $App.PSObject.Properties['psadtPackage']) 'version change clears stale PSADT metadata'
    Assert-True ($null -eq $App.PSObject.Properties['intuneWinPackage']) 'version change clears stale Intune build metadata'
    Assert-True ($App.supersededPsadtPackage.folderName -eq 'Test-App-1.0') 'version transition preserves the old package folder identity'
    Assert-True ($App.supersededPsadtPackage.packageDir -eq $OldPackagePath) 'version transition preserves the old PSADT package path'
    Assert-True ($App.supersededPsadtPackage.packageDirRecorded) 'version transition records that the prior package path came from queue metadata'
    Assert-True (Test-Path -LiteralPath $HistoricalBuild) 'previous-version build output is retained'
    Assert-True (-not (Test-Path -LiteralPath $StaleTargetBuild)) 'stale build output in the new target folder is moved out of the active build path'
    Assert-True (@(Get-ChildItem -LiteralPath (Join-Path $TestRoot 'archive\stale-builds') -Filter 'stale.intunewin' -Recurse -File).Count -eq 1) 'stale target build output is retained in the archive'

    $ArchiveFiles = @(Get-ChildItem -LiteralPath (Join-Path $TestRoot 'archive\winget-downloads') -Filter 'MockInstaller-1.0.exe' -Recurse -File)
    Assert-True ($ArchiveFiles.Count -eq 1) 'upgrade archives the old installer'
    Assert-True ((Get-FileHash -LiteralPath $ArchiveFiles[0].FullName -Algorithm SHA256).Hash -eq $FirstHash) 'archive preserves the old exact hash'
    $Manifest = Get-Content -LiteralPath (Join-Path $ArchiveFiles[0].DirectoryName 'manifest.json') -Raw | ConvertFrom-Json
    Assert-True ($Manifest.version -eq '1.0' -and $Manifest.sha256 -eq $FirstHash) 'archive manifest records old version and hash'

    $VersionTwoPath = [string]$NewArtifact.filePath
    $VersionTwoHash = [string]$NewArtifact.sha256
    $ForcedOutput = Invoke-Phase2 -Force
    $Queue = Read-TestQueue $QueuePath
    $App = $Queue.apps[0]
    $ForcedArtifact = $Queue.apps[0].downloadedArtifact
    Assert-True ($global:MockWingetCalls -eq 4) '-Force deliberately requests a fresh download'
    Assert-True ($ForcedOutput -match 'Downloaded \(forced\)') 'forced report identifies the fresh download'
    Assert-True ((Get-FileHash -LiteralPath $VersionTwoPath -Algorithm SHA256).Hash -eq $VersionTwoHash) '-Force leaves the active installer intact when the hash is unchanged'
    $ForcedArchive = @(Get-ChildItem -LiteralPath (Join-Path $TestRoot 'archive\winget-downloads') -Filter 'MockInstaller-2.0.exe' -Recurse -File)
    Assert-True ($ForcedArchive.Count -eq 1) '-Force archives the prior installer before replacing it'
    Assert-True ((Get-FileHash -LiteralPath $ForcedArchive[0].FullName -Algorithm SHA256).Hash -eq $VersionTwoHash) '-Force preserves the old source hash in the archive'

    $QueueBeforeFailure = [System.IO.File]::ReadAllText($QueuePath)
    $ActiveFile = [string]$App.downloadedArtifact.filePath
    $ActiveHash = [string]$App.downloadedArtifact.sha256
    $App.version = '3.0'
    $App.discovery.latestVersion = '3.0'
    $App.discovery.proposedFolderName = 'Test-App-3.0'
    Set-TestManifestEvidence $App '3.0'
    Write-TestQueue $Queue $QueuePath
    $QueueBeforeFailure = [System.IO.File]::ReadAllText($QueuePath)
    $global:MockWingetFailure = $true
    Assert-Throws { Invoke-Phase2 } 'failed WinGet download is surfaced'
    $global:MockWingetFailure = $false
    Assert-True ([System.IO.File]::ReadAllText($QueuePath) -ceq $QueueBeforeFailure) 'download failure leaves queue bytes unchanged'
    Assert-True ((Get-FileHash -LiteralPath $ActiveFile -Algorithm SHA256).Hash -eq $ActiveHash) 'download failure leaves current source hash intact'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $DownloadsDir 'Test-App-3.0'))) 'failed download does not create the final target folder'

    $Queue.apps[0].version = ''
    $Queue.apps[0].discovery.status = 'ApprovalRequired'
    Write-TestQueue $Queue $QueuePath
    $CallCountBeforeApprovalCheck = $global:MockWingetCalls
    Assert-Throws { Invoke-Phase2 } 'missing approved version fails closed'
    Assert-True ($global:MockWingetCalls -eq $CallCountBeforeApprovalCheck) 'missing approval never invokes WinGet'

    $Queue.apps[0].version = '4.0'
    $Queue.apps[0].discovery.latestVersion = '4.0'
    $Queue.apps[0].discovery.proposedFolderName = 'Test-App-4.0'
    $Queue.apps[0].discovery.status = 'Current'
    Set-TestManifestEvidence $Queue.apps[0] '4.0'
    $Queue.apps += [PSCustomObject]@{
        wingetId = 'Other.Package'
        folderName = 'Test-App-4.0'
        discovery = [PSCustomObject]@{ proposedFolderName = 'Other-App-1.0' }
    }
    Write-TestQueue $Queue $QueuePath
    $CallCountBeforeFolderCollision = $global:MockWingetCalls
    Assert-Throws { Invoke-Phase2 } 'folder collision fails closed'
    Assert-True ($global:MockWingetCalls -eq $CallCountBeforeFolderCollision) 'folder collision never invokes WinGet'

    $Queue.apps = @($Queue.apps[0])
    $Queue.apps[0].discovery.selectedInstaller.architecture = 'x86'
    $Queue.apps[0].discovery.selectedInstaller | Add-Member -NotePropertyName installerType -NotePropertyValue 'inno' -Force
    Write-TestQueue $Queue $QueuePath
    [void](Invoke-Phase2)
    $Queue = Read-TestQueue $QueuePath
    $ArchIndex = [Array]::IndexOf($global:MockLastWingetArgs, '--architecture')
    $TypeIndex = [Array]::IndexOf($global:MockLastWingetArgs, '--installer-type')
    Assert-True ($ArchIndex -ge 0 -and $global:MockLastWingetArgs[$ArchIndex + 1] -eq 'x86') 'download requests the selected x86 installer instead of target x64'
    Assert-True ($TypeIndex -ge 0 -and $global:MockLastWingetArgs[$TypeIndex + 1] -eq 'inno') 'download requests the selected installer technology'
    Assert-True ($Queue.apps[0].architecture -eq 'x64' -and $Queue.apps[0].downloadedArtifact.architecture -eq 'x86') 'target and actual installer architectures remain distinct'

    $Queue.apps[0].discovery.manifestMetadata.installerCandidates[0].architecture = 'x86'
    $Queue.apps[0].discovery.manifestMetadata.installerCandidates[0] | Add-Member -NotePropertyName installerType -NotePropertyValue 'inno' -Force
    $Queue.apps[0].discovery.selectedInstaller = $null
    Write-TestQueue $Queue $QueuePath
    $RefreshFixture = @'
param([string]$WingetId)
$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'config\apps-queue.json'
$queue = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
$app = @($queue.apps | Where-Object wingetId -eq $WingetId)[0]
if ($WingetId -eq 'Test.RefreshFailure') { throw 'Mock discovery failure' }
if ($app.discovery.manifestMetadata.installerCandidates.Count -gt 0) {
    $app.discovery.selectedInstaller = $app.discovery.manifestMetadata.installerCandidates[0]
}
$app.discovery.manifestMetadata | Add-Member -Force NoteProperty parserVersion 3
$queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $path -Encoding UTF8
'@
    [System.IO.File]::WriteAllText((Join-Path $ScriptsDir 'Check-WingetApp.ps1'), $RefreshFixture)
    $RefreshOutput = Invoke-Phase2
    $Queue = Read-TestQueue $QueuePath
    Assert-True ($RefreshOutput -match 'refreshing Phase 1 installer selection' -and $RefreshOutput -match 'Reused') 'Phase 2 refreshes missing selection before reusing a matching installer'
    Assert-True ($Queue.apps[0].downloadedArtifact.architecture -eq 'x86') 'refreshed x86 installer remains bound to the artifact'

    $BlockedApp = [PSCustomObject]@{
        wingetId = 'Test.UserOnly'; version = '1.0'; folderName = 'User-Only-1.0'; installBehavior = 'system'
        discovery = [PSCustomObject]@{
            latestVersion = '1.0'; status = 'Current'; proposedFolderName = 'User-Only-1.0'; selectedInstaller = $null
            manifestMetadata = [PSCustomObject]@{
                packageIdentifier = 'Test.UserOnly'; packageVersion = '1.0'
                source = 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/t/Test/UserOnly/1.0/Test.UserOnly.installer.yaml'
                installerCandidates = @([PSCustomObject]@{ architecture = 'x64'; scope = 'user' })
            }
        }
    }
    Set-TestManifestEvidence $BlockedApp '1.0'
    $BlockedApp.discovery.manifestMetadata.packageIdentifier = 'Test.UserOnly'
    $BlockedApp.discovery.manifestMetadata.installerCandidates[0].scope = 'user'
    $BlockedApp.discovery.selectedInstaller = $null
    $RefreshFailure = $BlockedApp | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $RefreshFailure.wingetId = 'Test.RefreshFailure'
    $RefreshFailure.folderName = 'Refresh-Failure-1.0'
    $RefreshFailure.discovery.proposedFolderName = 'Refresh-Failure-1.0'
    $Queue.apps = @($BlockedApp, $RefreshFailure, $Queue.apps[0])
    Write-TestQueue $Queue $QueuePath
    $BulkPath = Join-Path $LogsDir 'bulk-selection-test.txt'
    $BulkFailed = $false
    try { & $ScriptPath *> $BulkPath } catch { $BulkFailed = $true; $BulkError = $_.Exception.Message }
    $BulkText = Get-Content -Raw -LiteralPath $BulkPath
    $Queue = Read-TestQueue $QueuePath
    Assert-True ($BulkFailed -and $BulkError -match 'Phase 2 incomplete: 2 app') 'discovery and scope failures keep the phase unsuccessful'
    Assert-True ($BulkText -match 'user-scope but requested scope is machine') 'the scope mismatch is reported precisely'
    Assert-True ($BulkText -match 'BLOCKED Test.RefreshFailure' -and $BulkText -match 'Mock discovery failure') 'individual discovery failures are reported'
    Assert-True ($BulkText -match '\[Phase 2\]\[3/3\] Test.Package: Reused complete') 'other apps proceed after independent selection failures'
    Assert-True ($Queue.apps[0].installBehavior -eq 'system' -and $null -eq $Queue.apps[0].PSObject.Properties['downloadedArtifact']) 'a mismatched user-only installer is not downloaded for a system deployment'
    $Queue.apps[0].installBehavior = 'user'
    Write-TestQueue $Queue $QueuePath
    & $ScriptPath -WingetId 'Test.UserOnly' *> $BulkPath
    $Queue = Read-TestQueue $QueuePath
    Assert-True (-not $Queue.apps[0].downloadedArtifact.scopeReviewRequired -and -not $Queue.apps[0].vmVerified) 'explicitly matching deployment scope clears review without inventing runtime verification'
    & $ScriptPath -WingetId @('Test.UserOnly', 'Test.Package') *> $BulkPath
    $FilteredText = Get-Content -Raw -LiteralPath $BulkPath
    Assert-True ($FilteredText -match '\[Phase 2\]\[1/2\]' -and $FilteredText -match '\[Phase 2\]\[2/2\]' -and $FilteredText -notmatch 'Test.RefreshFailure') 'Phase 2 accepts multiple selected app IDs without processing other targets'

    $Queue.apps = @($Queue.apps | Where-Object wingetId -eq 'Test.Package')
    $App = $Queue.apps[0]
    $App.version = '5.0'; $App.discovery.latestVersion = '5.0'; $App.discovery.status = 'Current'
    $App.discovery.proposedFolderName = 'Test-App-5.0'
    Set-TestManifestEvidence $App '5.0'
    $App.discovery.selectedInstaller | Add-Member NoteProperty installerUrl 'https://example.test/Original-5.0.exe/download'
    $App.discovery.manifestMetadata.installerCandidates[0] | Add-Member -Force NoteProperty installerUrl 'https://example.test/Original-5.0.exe/download'
    $App | Add-Member -Force NoteProperty userReportedTest ([PSCustomObject]@{
        status = 'user-approved-manual-baseline'; version = '5.0'
        baselineVersion = '5.0'; versionBinding = 'confirmed'; installerFilename = 'Original-5.0.exe'
        installCommand = '"C:\Test\Original-5.0.exe" /S'; uninstallCommand = '"%ProgramFiles(x86)%\Test\unins.exe" /S'
        detectionMethod = 'registry'; registryPath = 'HKLM:\Software\Test'; valueName = 'DisplayVersion'; displayVersion = '5.0'; detectionValue = '5.0'
    })
    $App | Add-Member -Force NoteProperty installCommand ([PSCustomObject]@{
        commandLine = $App.userReportedTest.installCommand
        evidence = [PSCustomObject]@{ evidenceStatus = 'user-approved-manual-baseline'; value = '/S'; staticVerified = $false }
    })
    $App | Add-Member -Force NoteProperty uninstallCommand ([PSCustomObject]@{
        commandLine = $App.userReportedTest.uninstallCommand
        evidence = [PSCustomObject]@{ evidenceStatus = 'user-approved-manual-baseline'; staticVerified = $false }
    })
    $App | Add-Member -Force NoteProperty detection ([PSCustomObject]@{
        method = 'registry'; registryPath = $App.userReportedTest.registryPath; valueName = 'DisplayVersion'; expectedVersion = '5.0'
        vmVerified = $true; verificationStatus = 'verified'
        evidence = [PSCustomObject]@{ evidenceStatus = 'user-approved-manual-baseline'; value = 'HKLM:\Software\Test'; staticVerified = $false }
    })
    $App.discovery | Add-Member -Force NoteProperty detectionCandidate ([PSCustomObject]@{ registryPath = 'HKLM:\Other' })
    $App.discovery | Add-Member -Force NoteProperty uninstallCandidate ([PSCustomObject]@{ commandLine = 'other.exe /S' })
    Write-TestQueue $Queue $QueuePath
    $ManualWarnings = Invoke-Phase2
    $Queue = Read-TestQueue $QueuePath; $App = $Queue.apps[0]
    Assert-True ($App.installCommand.commandLine -ceq '"MockInstaller-5.0.exe" /S') 'verified renamed artifact uses the approved manual switches'
    Assert-True ($App.userReportedTest.installCommand -ceq '"C:\Test\Original-5.0.exe" /S') 'the original user-tested command is retained separately'
    Assert-True ($App.uninstallCommand.commandLine -ceq $App.userReportedTest.uninstallCommand) 'user-approved uninstall is not overwritten by a manifest candidate'
    Assert-True ($App.detection.registryPath -ceq 'HKLM:\Software\Test' -and -not $App.detection.vmVerified) 'user-approved detection is preserved without reusing VM verification'
    Assert-True (-not $App.installCommand.evidence.staticVerified -and -not $App.vmVerified) 'manual baseline does not invent static or VM verification'
    Assert-True ($ManualWarnings -match 'user-supplied uninstall command is recorded' -and
        $ManualWarnings -match 'user-supplied registry detection location' -and
        $ManualWarnings -match 'Phase 3 remains blocked') 'supplied inputs are not mislabeled absent or falsely qualified'
    $RegistryBaseline = $App | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $App.userReportedTest.versionBinding = 'commands-only-current-queue-version'
    $App.userReportedTest.installerFilename = ''
    $App.userReportedTest.detectionMethod = 'file'
    $App.userReportedTest | Add-Member -Force NoteProperty detectionType 'file'
    $App.userReportedTest | Add-Member -Force NoteProperty filePath 'C:\Program Files\Test\app.exe'
    $App.detection = [PSCustomObject]@{
        method = 'file'; filePath = 'C:\Program Files\Test\app.exe'; vmVerified = $true; verificationStatus = 'verified'
        evidence = [PSCustomObject]@{ evidenceStatus = 'user-approved-manual-baseline'; value = 'C:\Program Files\Test\app.exe'; staticVerified = $false }
    }
    Write-TestQueue $Queue $QueuePath
    [void](Invoke-Phase2)
    $Queue = Read-TestQueue $QueuePath; $App = $Queue.apps[0]
    Assert-True ($App.detection.method -eq 'file' -and $App.detection.filePath -ceq $App.userReportedTest.filePath -and -not $App.detection.vmVerified) 'current-version file detection remains manual evidence and prior VM flags are cleared'
    $App = $RegistryBaseline
    $Queue.apps[0] = $App
    Write-TestQueue $Queue $QueuePath
    $RetainedInstall = $App.installCommand; $RetainedUninstall = $App.uninstallCommand; $RetainedDetection = $App.detection
    $App.userReportedTest | Add-Member -Force NoteProperty baselineVersion '4.0'
    $App.discovery.PSObject.Properties.Remove('detectionCandidate')
    $App.discovery.PSObject.Properties.Remove('uninstallCandidate')
    Write-TestQueue $Queue $QueuePath
    [void](Invoke-Phase2)
    $Queue = Read-TestQueue $QueuePath; $App = $Queue.apps[0]
    Assert-True ($null -eq $App.PSObject.Properties['installCommand'] -and $null -eq $App.PSObject.Properties['uninstallCommand'] -and $null -eq $App.PSObject.Properties['detection']) 'a mismatched baselineVersion cannot preserve active manual inputs'
    $App.userReportedTest.baselineVersion='5.0'
    $App | Add-Member -Force NoteProperty installCommand $RetainedInstall
    $App | Add-Member -Force NoteProperty uninstallCommand $RetainedUninstall
    $App | Add-Member -Force NoteProperty detection $RetainedDetection
    $App.discovery.selectedInstaller.installerUrl = 'https://example.test/Other-5.0.exe/download'
    $App.discovery.manifestMetadata.installerCandidates[0].installerUrl = 'https://example.test/Other-5.0.exe/download'
    $App.discovery.PSObject.Properties.Remove('detectionCandidate')
    $App.discovery.PSObject.Properties.Remove('uninstallCandidate')
    Write-TestQueue $Queue $QueuePath
    [void](Invoke-Phase2)
    $Queue = Read-TestQueue $QueuePath; $App = $Queue.apps[0]
    Assert-True ($null -eq $App.PSObject.Properties['installCommand'] -and $null -eq $App.PSObject.Properties['uninstallCommand'] -and $null -eq $App.PSObject.Properties['detection']) 'a different manifest filename cannot reuse active manual inputs even when bytes are unchanged'
    Assert-True ($App.userReportedTest.installCommand -ceq '"C:\Test\Original-5.0.exe" /S') 'mismatched selection retains the historical manual report'
    $App.version = '6.0'; $App.discovery.latestVersion = '6.0'; $App.discovery.proposedFolderName = 'Test-App-6.0'
    Set-TestManifestEvidence $App '6.0'
    $App.discovery.PSObject.Properties.Remove('detectionCandidate')
    $App.discovery.PSObject.Properties.Remove('uninstallCandidate')
    Write-TestQueue $Queue $QueuePath
    [void](Invoke-Phase2)
    $App = (Read-TestQueue $QueuePath).apps[0]
    Assert-True ($null -eq $App.PSObject.Properties['installCommand'] -and $null -eq $App.PSObject.Properties['uninstallCommand'] -and $null -eq $App.PSObject.Properties['detection']) 'a different approved version cannot reuse the prior manual baseline'

    $BulkApps = @(1..19 | ForEach-Object {
        $Number = $_
        $Item = [PSCustomObject]@{
            wingetId = "Test.Bulk$Number"; version='1.0'; folderName="Bulk-$Number-1.0"
            architecture='x64'; installBehavior='system'; vmVerified=$false
            discovery=[PSCustomObject]@{ latestVersion='1.0'; status='Current'; proposedFolderName="Bulk-$Number-1.0" }
        }
        Set-TestManifestEvidence $Item '1.0'
        $Item.discovery.manifestMetadata.packageIdentifier = $Item.wingetId
        if ($Number -eq 5) { $Item.discovery.selectedInstaller = $null; $Item.discovery.manifestMetadata.installerCandidates = @() }
        $Item
    })
    Write-TestQueue ([PSCustomObject]@{ apps=$BulkApps; updatedAt='before' }) $QueuePath
    $BeforeBulk = Read-TestQueue $QueuePath
    $global:MockFailedIds = @('Test.Bulk1')
    $global:MockWrongPayloadIds = @('Test.Bulk10')
    $BulkFailed = $false
    try { & $ScriptPath *> $BulkPath } catch { $BulkFailed = $true; $BulkError = $_.Exception.Message }
    $BulkText = Get-Content -Raw -LiteralPath $BulkPath
    $AfterBulk = Read-TestQueue $QueuePath
    Assert-True ($BulkFailed -and $BulkError -match 'Phase 2 incomplete: 3 app') 'first and middle failures and a skip leave the overall phase unsuccessful'
    Assert-True ($BulkText -match 'BLOCKED Test.Bulk1:.*exit 23' -and
        $BulkText -match 'BLOCKED Test.Bulk5:' -and $BulkText -match 'BLOCKED Test.Bulk10:.*SHA-256' -and
        $BulkText -match '\[Phase 2\]\[19/19\] Test.Bulk19: Downloaded complete') 'all 19 apps continue and every failure is listed with context'
    foreach ($Number in @(1,5,10)) {
        $BeforeItem = @($BeforeBulk.apps | Where-Object wingetId -eq "Test.Bulk$Number")[0]
        $AfterItem = @($AfterBulk.apps | Where-Object wingetId -eq "Test.Bulk$Number")[0]
        $BeforeItem.PSObject.Properties.Remove('discovery')
        $AfterItem.PSObject.Properties.Remove('discovery')
        Assert-True (($BeforeItem | ConvertTo-Json -Depth 20 -Compress) -ceq ($AfterItem | ConvertTo-Json -Depth 20 -Compress)) "failed or skipped app $Number keeps non-discovery fields unchanged"
    }
    Assert-True (@($AfterBulk.apps | Where-Object { $null -ne $_.PSObject.Properties['downloadedArtifact'] }).Count -eq 16) 'all unaffected apps are saved independently'
    $global:MockFailedIds = @(); $global:MockWrongPayloadIds = @()
    $AfterBulk = Read-TestQueue $QueuePath
    $Stale = @($AfterBulk.apps | Where-Object wingetId -eq 'Test.Bulk19')[0]
    $Stale.discovery.manifestMetadata.parserVersion = 1
    $Stale.discovery.manifestMetadata.installerCandidates[0] | Add-Member -Force NoteProperty installerType 'exe'
    $Stale.discovery.manifestMetadata.installerCandidates[0] | Add-Member -Force NoteProperty productCode '{F0D2C441-5D79-468A-AAA3-C9A3B629560D}'
    $Stale.discovery.selectedInstaller | Add-Member -Force NoteProperty installerType 'wix'
    $Stale | Add-Member -Force NoteProperty userApprovedTemplate ([pscustomobject]@{
        approvalStatus='user-approved'; uninstallCommand='msiexec.exe /x {2B368BAD-1383-4272-B8C9-D1A1AAA86A20} /qn'
    })
    $Stale.discovery | Add-Member -Force NoteProperty silentSwitch '/quiet'
    $Stale.discovery | Add-Member -Force NoteProperty silentSwitchEvidence ([pscustomobject]@{ value='/quiet'; source='manifest'; staticVerified=$true; evidenceStatus='candidate' })
    $global:MockSpacedIds = @('Test.Bulk19')
    Write-TestQueue $AfterBulk $QueuePath
    & $ScriptPath -WingetId 'Test.Bulk19' -Force *> $BulkPath
    $Refreshed = @((Read-TestQueue $QueuePath).apps | Where-Object wingetId -eq 'Test.Bulk19')[0]
    $TypeIndex = [Array]::IndexOf($global:MockLastWingetArgs, '--installer-type')
    Assert-True ($Refreshed.discovery.manifestMetadata.parserVersion -eq 3 -and $TypeIndex -ge 0 -and
        $global:MockLastWingetArgs[$TypeIndex + 1] -eq 'exe') 'legacy parsed selection is refreshed before passing its installer type to WinGet'
    Assert-True ($Refreshed.installCommand.commandLine -ceq '"Mock Installer-1.0.exe" /quiet') 'manifest-derived commands quote installer filenames containing spaces'
    Assert-True (((Get-Content -Raw -LiteralPath $BulkPath) -replace '\s+', ' ') -match 'User-supplied uninstall command ProductCode .* differs from selected manifest ProductCode' -and
        $Refreshed.userApprovedTemplate.uninstallCommand -match '2B368BAD') 'different user and manifest product codes are surfaced without substitution'
    $global:MockSpacedIds = @()
    $BadFilter = $false
    try { & $ScriptPath -WingetId @('Test.Bulk19','Test.Unknown') *> $BulkPath } catch { $BadFilter = $true }
    Assert-True ($BadFilter -and (Get-Content -Raw -LiteralPath $BulkPath) -match 'BLOCKED Test.Unknown: Requested WinGet ID is not in the queue') 'unknown IDs are reported even when another requested app succeeds'

    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
    $MsiFunction = $Ast.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'Get-MsiProperties' }, $true)
    $Source = Get-Content -LiteralPath $ScriptPath -Raw
    $Source = $Source.Replace($MsiFunction.Extent.Text, "function Get-MsiProperties { param([string]`$MsiPath) [pscustomobject]@{ ProductCode='{01234567-89AB-CDEF-0123-456789ABCDEF}'; ProductVersion='1.0' } }")
    [System.IO.File]::WriteAllText($ScriptPath, $Source, [System.Text.UTF8Encoding]::new($false))
    $FixtureApp = $Refreshed | ConvertTo-Json -Depth 30 | ConvertFrom-Json
    $MsiPath = Join-Path (Split-Path -Parent $FixtureApp.downloadedArtifact.filePath) 'DiagnosticFixture.msi'
    Copy-Item -LiteralPath $FixtureApp.downloadedArtifact.filePath -Destination $MsiPath
    $FixtureApp.downloadedArtifact.filePath = $MsiPath
    $FixtureApp.downloadedArtifact.fileName = 'DiagnosticFixture.msi'
    $FixtureApp.discovery.selectedInstaller.installerType = 'msi'
    $Hash = $FixtureApp.downloadedArtifact.sha256
    $Code = '{01234567-89AB-CDEF-0123-456789ABCDEF}'
    $Path = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$Code"
    $FixtureApp | Add-Member -Force NoteProperty detection ([pscustomobject]@{
        method='registry'; registryPath=$Path; valueName='DisplayVersion'; expectedVersion='1.0'; check32BitOn64System=$true
        evidence=[pscustomobject]@{ installerSha256=$Hash; value=$Path }
        versionEvidence=[pscustomobject]@{ installerSha256=$Hash; value='1.0' }
        diagnosticObservation=[pscustomobject]@{
            registryView='32-bit'; valueName='DisplayVersion'; observedValue='1.0'; sid='S-1-5-18'
            installerSha256=$Hash; fullPhase4Pass=$false
        }
    })
    Write-TestQueue ([pscustomobject]@{ apps=@($FixtureApp); updatedAt='before' }) $QueuePath
    try { & $ScriptPath -WingetId 'Test.Bulk19' *> $BulkPath } catch {
        throw "Diagnostic reuse fixture failed: $(Get-Content -LiteralPath $BulkPath -Raw)"
    }
    $AfterDiagnosticReuse = (Read-TestQueue $QueuePath).apps[0]
    Assert-True ($AfterDiagnosticReuse.detection.registryPath -ceq $Path -and
        $AfterDiagnosticReuse.detection.check32BitOn64System -eq $true -and
        $AfterDiagnosticReuse.detection.diagnosticObservation.fullPhase4Pass -eq $false) 'Phase 2 reuse preserves the artifact-bound 32-bit diagnostic instead of replacing it with the x64 manifest view'
    Write-Output 'PASS: initial download, cache reuse, upgrade/archive, Force retention, failure/approval gates, and 19-app failure isolation.'
} finally {
    Remove-Item Function:\winget.exe -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable MockWingetCalls, MockWingetFailure, MockWrongPayload, MockLastWingetArgs, MockFailedIds, MockWrongPayloadIds, MockSpacedIds -Scope Global -ErrorAction SilentlyContinue
}
