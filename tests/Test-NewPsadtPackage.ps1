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

function New-TestApp {
    param([string]$Id, [string]$Folder, [string]$InstallerName)
    $InstallerPath = Join-Path $DownloadsDir $InstallerName
    [System.IO.File]::WriteAllText($InstallerPath, "mock installer $Id")
    $Hash = (Get-FileHash -LiteralPath $InstallerPath -Algorithm SHA256).Hash
    $ProductCode = '{00000000-0000-4000-8000-000000000002}'
    $ManifestUrl = "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/t/$($Id.Replace('.', '/'))/1.0/$Id.installer.yaml"
    $Confidence = @{
        evidenceStatus = 'candidate'
        confidence = 0.95
        confidenceRationale = 'The exact-version fixture source or installer metadata supports this candidate; runtime behavior remains untested.'
    }
    $ProductCodeEvidence = [PSCustomObject]@{
        sourceType = 'installer-metadata'
        source = 'MSI fixture Property table'
        field = 'Property.ProductCode'
        value = $ProductCode
        installerSha256 = $Hash
        staticVerified = $true
        evidenceStatus = 'candidate'
        confidence = 0.99
        confidenceRationale = 'ProductCode was read directly from the MSI fixture Property table; runtime registration and uninstall remain untested.'
    }
    return [PSCustomObject]@{
        wingetId = $Id
        folderName = $Folder
        name = "Mock $Id"
        vendor = 'Mock Vendor'
        version = '1.0'
        architecture = 'x64'
        installBehavior = 'system'
        discovery = [PSCustomObject]@{
            installerType = 'msi'
            status = 'Current'
            latestVersion = '1.0'
            proposedFolderName = $Folder
            manifestMetadata = [PSCustomObject]@{
                packageIdentifier = $Id
                packageVersion = '1.0'
                source = $ManifestUrl
            }
            selectedInstaller = [PSCustomObject]@{
                architecture = 'x64'
                scope = 'machine'
                installerSha256 = $Hash
            }
        }
        downloadedArtifact = [PSCustomObject]@{
            version = '1.0'
            fileName = $InstallerName
            filePath = $InstallerPath
            sha256 = $Hash
            manifestUrl = $ManifestUrl
            manifestSha256 = $Hash
            architecture = 'x64'
            scope = 'machine'
            productCode = $ProductCode
            productCodeEvidence = $ProductCodeEvidence
        }
        installCommand = [PSCustomObject]@{
            commandLine = "msiexec.exe /i `"$InstallerName`" /qn /norestart"
            evidence = [PSCustomObject]@{
                sourceType = 'windows-installer'
                source = 'Windows Installer command-line reference'
                field = 'msiexec /i with /qn /norestart'
                value = 'MSI /i /qn /norestart'
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.95
                confidenceRationale = 'Microsoft documents these Windows Installer options and the fixture is MSI; runtime install remains untested.'
            }
        }
        uninstallCommand = [PSCustomObject]@{
            commandLine = "msiexec.exe /x $ProductCode /qn /norestart"
            evidence = $ProductCodeEvidence
        }
        detection = [PSCustomObject]@{
            method = 'registry'
            registryPath = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$ProductCode"
            valueName = 'DisplayVersion'
            expectedVersion = '1.0'
            evidence = [PSCustomObject]@{
                sourceType = 'installer-metadata'
                source = 'MSI fixture Property table'
                field = 'ProductCode and x64 uninstall registration'
                value = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$ProductCode"
                installerSha256 = $Hash
                staticVerified = $true
                evidenceStatus = $Confidence.evidenceStatus
                confidence = $Confidence.confidence
                confidenceRationale = $Confidence.confidenceRationale
            }
            versionEvidence = [PSCustomObject]@{
                sourceType = 'installer-metadata'
                source = 'MSI fixture Property table'
                field = 'Property.ProductVersion'
                value = '1.0'
                installerSha256 = $Hash
                staticVerified = $true
                evidenceStatus = $Confidence.evidenceStatus
                confidence = $Confidence.confidence
                confidenceRationale = $Confidence.confidenceRationale
            }
        }
        psadt = [PSCustomObject]@{ closeProcesses = @() }
        vmVerified = $true
        vmName = 'Old-Approval'
        intuneWinPackage = [PSCustomObject]@{ filePath = 'old-build.intunewin' }
    }
}

$TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('PsadtPackageTests-' + [guid]::NewGuid().ToString('N'))
$ScriptsDir = Join-Path $TestRoot 'scripts'
$ConfigDir = Join-Path $TestRoot 'config'
$DownloadsDir = Join-Path $TestRoot 'winget-downloads'
$TemplateDir = Join-Path $TestRoot 'templates\PSAppDeployToolkit_Template_v4'
$PackagesDir = Join-Path $TestRoot 'psadt-packages'
$LogsDir = Join-Path $TestRoot 'logs'
$QueuePath = Join-Path $ConfigDir 'apps-queue.json'
$ScriptPath = Join-Path $ScriptsDir 'New-PsadtPackage.ps1'
New-Item -ItemType Directory -Path $ScriptsDir, $ConfigDir, $DownloadsDir, $TemplateDir, $PackagesDir, $LogsDir -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\New-PsadtPackage.ps1') -Destination $ScriptPath
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\OnboardingCompatibility.ps1') -Destination $ScriptsDir
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\QueueContract.ps1') -Destination $ScriptsDir
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\PackageContentHash.ps1') -Destination $ScriptsDir
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\WrapperFreshness.ps1') -Destination $ScriptsDir
. (Join-Path $ScriptsDir 'PackageContentHash.ps1')
. (Join-Path $ScriptsDir 'WrapperFreshness.ps1')
Unblock-File -LiteralPath $ScriptPath

$TemplateScript = @'
$AppVendor = 'Vendor'
$AppName = 'Application'
$AppVersion = '1.0'
$AppScriptDate = '2020-01-01'
$AppScriptAuthor = 'Template'
## <Perform Pre-Installation tasks here>
## <Perform Pre-Uninstallation tasks here>
## <Perform Installation tasks here>
## <Perform Uninstallation tasks here>
'@
[System.IO.File]::WriteAllText((Join-Path $TemplateDir 'Invoke-AppDeployToolkit.ps1'), $TemplateScript, [System.Text.UTF8Encoding]::new($false))
[System.IO.File]::WriteAllText((Join-Path $TemplateDir 'template-data.txt'), 'template fixture')
foreach ($Folder in @('lib\cs', 'lib\cs-CZ')) {
    $Directory = Join-Path $TemplateDir $Folder
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $Directory 'fixture.dll'), $Folder)
}

try {
    $App = New-TestApp -Id 'Test.Package' -Folder 'Test-App-1.0' -InstallerName 'test.msi'
    $Queue = [PSCustomObject]@{ apps = @($App); updatedAt = 'before' }
    $ScopeMismatch = $App | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $ScopeMismatch.discovery.selectedInstaller.scope = 'user'
    $ScopeMismatch.downloadedArtifact.scope = 'user'
    $ScopeMismatch.downloadedArtifact | Add-Member -NotePropertyName scopeReviewRequired -NotePropertyValue $true
    Write-TestQueue ([PSCustomObject]@{ apps = @($ScopeMismatch); updatedAt = 'before' }) $QueuePath
    Assert-Throws { & $ScriptPath -WingetId 'Test.Package' *> $null } 'a prepared user installer cannot be wrapped as a system deployment'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $PackagesDir 'Test-App-1.0'))) 'scope review does not create a wrapper'
    Write-TestQueue $Queue $QueuePath

    $InitialOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String
    $Queue = Read-TestQueue $QueuePath
    $App = $Queue.apps[0]
    $PackagePath = Join-Path $PackagesDir 'Test-App-1.0'
    $ManifestPath = Join-Path $PackagePath 'psadt-package.json'
    Assert-True ($InitialOutput -match 'Built') 'initial run reports a new package build'
    Assert-True ($InitialOutput -match '\[Phase 3\]\[1/1\].*checking installer and package inputs') 'build progress identifies the app and current stage'
    Assert-True ($InitialOutput -match 'wrapper built; Phase 4 VM validation is still required') 'build progress does not imply VM verification'
    if ($InitialOutput -notmatch 'static source evidence was checked' -or $InitialOutput -notmatch 'runtime verification') {
        Write-Output $InitialOutput
    }
    Assert-True ($InitialOutput -match 'static source evidence was checked' -and $InitialOutput -match 'runtime verification') 'final report distinguishes static evidence from Phase 4 runtime verification'
    Assert-True (Test-Path -LiteralPath $ManifestPath -PathType Leaf) 'new package has a freshness manifest'
    $GeneratedManifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    Assert-True ($GeneratedManifest.installCommandEvidence.sourceType -eq 'windows-installer') 'package freshness manifest records static install provenance'
    Assert-True ($GeneratedManifest.uninstallCommandEvidence.field -eq 'Property.ProductCode') 'package freshness manifest records uninstall ProductCode provenance'
    Assert-True ($GeneratedManifest.detectionCandidate.expectedVersion -eq '1.0') 'package freshness manifest records the detection candidate without claiming runtime verification'
    Assert-True (-not $App.vmVerified) 'new package invalidates previous VM approval'
    Assert-True ($GeneratedManifest.packageContentHashAlgorithm -eq 'sha256-ordinal-path-v1') 'new wrapper records its deterministic hash algorithm'
    $AlternateTemplateHash = Get-AlternateLegacyPackageContentHash -Directory $TemplateDir
    if ($AlternateTemplateHash) {
        $BuildAst = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
        foreach ($Name in @('Get-StringSha256', 'Get-BuildFingerprint')) {
            $Definition = $BuildAst.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name }, $true)
            . ([scriptblock]::Create($Definition.Extent.Text))
        }
        $D = $GeneratedManifest.detectionCandidate
        $EvidenceFingerprint = ConvertTo-Json -InputObject ([PSCustomObject]@{
            install = $GeneratedManifest.installCommandEvidence
            uninstall = $GeneratedManifest.uninstallCommandEvidence
            queueInputs = $GeneratedManifest.validationInputs
            detection = [PSCustomObject]@{
                path = $D.registryPath; valueName = $D.valueName; expectedVersion = $D.expectedVersion
                evidence = $D.evidence; versionEvidence = $D.versionEvidence; versionMapping = $null
            }
        }) -Depth 10 -Compress
        $Source = Get-Content -LiteralPath (Join-Path $PackagePath 'Invoke-AppDeployToolkit.ps1') -Raw -Encoding UTF8
        $LegacyFingerprint = Get-BuildFingerprint $AlternateTemplateHash $App.folderName $GeneratedManifest.installerName $GeneratedManifest.installerSha256 $Source $EvidenceFingerprint
        $GeneratedManifest.buildFingerprint = $LegacyFingerprint
        $GeneratedManifest.packageContentSha256 = Get-AlternateLegacyPackageContentHash -Directory $PackagePath
        $GeneratedManifest.PSObject.Properties.Remove('packageContentHashAlgorithm')
        Write-TestQueue $GeneratedManifest $ManifestPath
        $Queue.apps[0].psadtPackage.buildFingerprint = $LegacyFingerprint
        $Queue.apps[0].vmVerified = $true
        Write-TestQueue $Queue $QueuePath
        $LegacyOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String
        $Queue = Read-TestQueue $QueuePath
        Assert-True ($LegacyOutput -match 'Skipped/Current') 'a wrapper built with the alternate PowerShell legacy ordering remains current'
        Assert-True ($Queue.apps[0].vmVerified -and $Queue.apps[0].psadtPackage.buildFingerprint -eq $LegacyFingerprint) 'legacy skip preserves VM verification and the existing fingerprint'
        $Queue.apps[0].vmVerified = $false
        Write-TestQueue $Queue $QueuePath
    }
    $UnreadableIssues = & {
        param($Script, $Fixture)
        . (Join-Path (Split-Path -Parent $Script) 'OnboardingCompatibility.ps1')
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
        foreach ($Name in @('Prop', 'Get-EvidenceConfidence', 'Test-StaticCommandEvidence', 'Test-VersionEquivalent', 'Get-Phase3ReadinessIssues')) {
            $Definition = $Ast.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name }, $true)
            . ([scriptblock]::Create($Definition.Extent.Text))
        }
        function Get-FileHash { throw 'fixture access denied' }
        Get-Phase3ReadinessIssues $Fixture
    } $ScriptPath $App
    Assert-True (($UnreadableIssues -join ' ') -match 'cannot read downloaded installer.*fixture access denied') 'unreadable installers are reported as actionable readiness issues'

    $ExampleRuntimeInstallerName = 'ExampleRuntime-5.4.3-amd64.exe'
    $ExampleRuntimeInstallerPath = Join-Path $DownloadsDir $ExampleRuntimeInstallerName
    [System.IO.File]::WriteAllText($ExampleRuntimeInstallerPath, 'mock ExampleRuntime installer')
    $ExampleRuntimeInstallerHash = (Get-FileHash -LiteralPath $ExampleRuntimeInstallerPath -Algorithm SHA256).Hash
    $ExampleRuntimeInstallCommand = "`"$ExampleRuntimeInstallerName`" /quiet /norestart InstallAllUsers=1 PrependPath=1"
    $ExampleRuntimeUninstallCommand = "`"$ExampleRuntimeInstallerName`" /uninstall /quiet"
    $ExampleRuntimeSource = 'https://docs.ExampleRuntime.org/3.13/using/windows.html'
    $ExampleRuntimeManifestSource = 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/t/Test/ExeBackedUninstall/5.4.3/Test.ExeBackedUninstall.installer.yaml'
    $ExampleRuntimeApp = [PSCustomObject]@{
        wingetId = 'Test.ExeBackedUninstall'
        folderName = 'ExampleRuntime-5.4.3'
        name = 'Mock ExampleRuntime'
        version = '5.4.3'
        installerType = 'exe'
        installBehavior = 'system'
        discovery = [PSCustomObject]@{
            installerType = 'exe'
            status = 'Current'
            latestVersion = '5.4.3'
            proposedFolderName = 'ExampleRuntime-5.4.3'
            manifestMetadata = [PSCustomObject]@{
                packageIdentifier = 'Test.ExeBackedUninstall'
                packageVersion = '5.4.3'
                source = $ExampleRuntimeManifestSource
            }
            selectedInstaller = [PSCustomObject]@{
                architecture = 'x64'
                scope = 'machine'
                installerSha256 = $ExampleRuntimeInstallerHash
            }
        }
        downloadedArtifact = [PSCustomObject]@{
            version = '5.4.3'
            fileName = $ExampleRuntimeInstallerName
            filePath = $ExampleRuntimeInstallerPath
            sha256 = $ExampleRuntimeInstallerHash
            manifestUrl = $ExampleRuntimeManifestSource
            manifestSha256 = $ExampleRuntimeInstallerHash
            architecture = 'x64'
            scope = 'machine'
        }
        installCommand = [PSCustomObject]@{
            commandLine = $ExampleRuntimeInstallCommand
            evidence = [PSCustomObject]@{
                sourceType = 'winget-manifest'
                source = $ExampleRuntimeManifestSource
                field = 'InstallerSwitches.Silent and machine-scope Custom'
                value = '/quiet /norestart InstallAllUsers=1 PrependPath=1'
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.95
                confidenceRationale = 'The exact-version fixture manifest and vendor installer documentation support these options; runtime installation remains untested.'
            }
        }
        uninstallCommand = [PSCustomObject]@{
            commandLine = $ExampleRuntimeUninstallCommand
            evidence = [PSCustomObject]@{
                sourceType = 'vendor-documentation'
                source = $ExampleRuntimeSource
                field = 'Uninstalling ExampleRuntime using the installer: /uninstall /quiet'
                value = $ExampleRuntimeUninstallCommand
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.95
                confidenceRationale = 'The fixture vendor source documents installer self-uninstall with these arguments; runtime removal remains untested.'
            }
        }
        detection = [PSCustomObject]@{
            method = 'registry'
            registryPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{00000000-0000-4000-8000-000000000001}'
            valueName = 'DisplayVersion'
            expectedVersion = '5.4.3000.0'
            evidence = [PSCustomObject]@{
                sourceType = 'installer-metadata'
                source = 'fixture Executables MSI metadata and observed machine registration'
                field = 'ProductCode and 64-bit machine registry view'
                value = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{00000000-0000-4000-8000-000000000001}'
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.95
                confidenceRationale = 'Fixture component metadata and registry observation are bound to the fixture installer; Phase 4 is required.'
                installerSha256 = $ExampleRuntimeInstallerHash
            }
            versionEvidence = [PSCustomObject]@{
                sourceType = 'installer-metadata'
                source = 'fixture Executables MSI metadata and observed machine registration'
                field = 'ProductVersion and DisplayVersion'
                value = '5.4.3000.0'
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.95
                confidenceRationale = 'Fixture component metadata and registry observation agree on the version; Phase 4 is required.'
                installerSha256 = $ExampleRuntimeInstallerHash
            }
            versionMapping = [PSCustomObject]@{
                approvedVersion = '5.4.3'
                registryVersion = '5.4.3000.0'
                source = $ExampleRuntimeManifestSource
                sourceType = 'winget-manifest'
                installerSha256 = $ExampleRuntimeInstallerHash
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.90
                confidenceRationale = 'The fixture manifest explicitly associates this display version with the approved package version; VM install will test the registration.'
            }
        }
        psadt = [PSCustomObject]@{ closeProcesses = @() }
    }
    $PackageAst = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
    foreach ($FunctionName in @('Prop', 'SQ', 'Get-EvidenceConfidence', 'Test-StaticCommandEvidence', 'MakeSnippets')) {
        $Definition = $PackageAst.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $FunctionName }, $true)
        . ([scriptblock]::Create($Definition.Extent.Text))
    }
    Assert-True (Test-StaticCommandEvidence -Evidence $ExampleRuntimeApp.detection.evidence -ExpectedValue $ExampleRuntimeApp.detection.registryPath -InstallerHash $ExampleRuntimeInstallerHash -AllowedSourceTypes @('installer-metadata')) 'ExampleRuntime component evidence is accepted only for the bound installer'
    Assert-True (-not (Test-StaticCommandEvidence -Evidence $ExampleRuntimeApp.detection.evidence -ExpectedValue $ExampleRuntimeApp.detection.registryPath -InstallerHash ('A' * 64) -AllowedSourceTypes @('installer-metadata'))) 'ExampleRuntime component evidence rejects another installer hash'
    $ConflictApp = $ExampleRuntimeApp | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $ConflictApp.psadt | Add-Member -NotePropertyName uninstallExe -NotePropertyValue $ExampleRuntimeInstallerName
    $ConflictApp.psadt | Add-Member -NotePropertyName uninstallArgs -NotePropertyValue '/uninstall /quiet'
    $ConflictApp.uninstallCommand.commandLine = 'msiexec.exe /x {00000000-0000-4000-8000-000000000008} /qn /norestart'
    $ConflictApp.uninstallCommand.evidence.value = $ConflictApp.uninstallCommand.commandLine
    Assert-True ((Get-UninstallCommandConflict $ConflictApp) -match 'conflict') 'a stale installer uninstaller conflicts with an evidenced MSI uninstall command'
    Assert-Throws { MakeSnippets $ConflictApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash } 'conflicting legacy uninstall values cannot generate a wrapper'
    $ConflictApp.psadt.uninstallExe = ''
    $ConflictApp.psadt.uninstallArgs = ''
    $MsiUninstall = MakeSnippets $ConflictApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash
    Assert-True ($MsiUninstall.Uninstall.Contains('System32\msiexec.exe') -and $MsiUninstall.Uninstall.Contains('/x {00000000-0000-4000-8000-000000000008} /qn /norestart')) 'the evidenced MSI uninstall is generated after removing stale overrides'
    $UserApp = $ExampleRuntimeApp | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $UserApp.installBehavior = 'user'
    $UserApp.downloadedArtifact.scope = 'user'
    $UserUninstall = '"%LOCALAPPDATA%\Programs\Example\Uninstall Example.exe" /S'
    $UserApp.uninstallCommand.commandLine = $UserUninstall
    $UserApp.uninstallCommand.evidence.value = $UserUninstall
    $UserSnippet = MakeSnippets $UserApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash
    Assert-True ($UserSnippet.Uninstall.Contains("(Join-Path -Path `$env:LOCALAPPDATA -ChildPath 'Programs\Example\Uninstall Example.exe')")) 'user uninstall path resolves in the target user context'
    $UserApp.installBehavior = 'system'
    Assert-Throws { MakeSnippets $UserApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash } 'per-user uninstaller cannot be used for system deployment'
    $UserApp.installBehavior = 'user'
    $UserApp.downloadedArtifact | Add-Member -NotePropertyName scopeReviewRequired -NotePropertyValue $true
    Assert-Throws { MakeSnippets $UserApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash } 'per-user uninstaller requires resolved scope review'
    $UserApp.downloadedArtifact.scopeReviewRequired = $false
    $UserApp.uninstallCommand.commandLine = '"%LOCALAPPDATA%\..\Example.exe" /S'
    $UserApp.uninstallCommand.evidence.value = $UserApp.uninstallCommand.commandLine
    Assert-Throws { MakeSnippets $UserApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash } 'per-user uninstaller cannot traverse outside LocalAppData'
    $SystemApp = $ExampleRuntimeApp | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $SystemApp.installBehavior = 'system'
    $SystemApp.downloadedArtifact.scope = 'machine'
    $SystemApp.uninstallCommand.commandLine = '"%ProgramFiles(x86)%\ExampleClient\unins000.exe" /VERYSILENT /NORESTART'
    $SystemApp.uninstallCommand.evidence.value = $SystemApp.uninstallCommand.commandLine
    $SystemSnippet = MakeSnippets $SystemApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash
    Assert-True ($SystemSnippet.Uninstall.Contains("(Join-Path -Path `${env:ProgramFiles(x86)} -ChildPath 'ExampleClient\unins000.exe')")) 'system x86 Program Files path resolves at runtime'
    $SystemApp.uninstallCommand.commandLine = '"%ProgramFiles(x86)%\..\outside.exe" /S'
    $SystemApp.uninstallCommand.evidence.value = $SystemApp.uninstallCommand.commandLine
    Assert-Throws { MakeSnippets $SystemApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash } 'system uninstaller cannot traverse outside Program Files'
    $SystemApp.uninstallCommand.commandLine = '"%ProgramFiles(x86)%\ExampleClient\unins000.exe" /S'
    $SystemApp.uninstallCommand.evidence.value = $SystemApp.uninstallCommand.commandLine
    $SystemApp.installBehavior = 'user'
    Assert-Throws { MakeSnippets $SystemApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash } 'Program Files x86 mode requires system deployment'
    $RegisteredApp = $ExampleRuntimeApp | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $RegisteredApp.uninstallCommand | Add-Member -NotePropertyName mode -NotePropertyValue 'registeredInstallLocation'
    $RegisteredApp.uninstallCommand.commandLine = '"unins000.exe" /VERYSILENT /NORESTART'
    $RegisteredApp.uninstallCommand.evidence.value = $RegisteredApp.uninstallCommand.commandLine
    $RegisteredSnippet = MakeSnippets $RegisteredApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash
    $CustomInstallDir = Join-Path $TestRoot 'Program Files (x86)\ExampleClient'
    New-Item -ItemType Directory -Path $CustomInstallDir -Force | Out-Null
    $CustomUninstaller = Join-Path $CustomInstallDir 'unins000.exe'
    [System.IO.File]::WriteAllText($CustomUninstaller, 'mock uninstaller')
    $Invocation = & {
        param($Text, $Location, $WorkingDirectory)
        function Get-ItemProperty { param($LiteralPath, $Name, $ErrorAction) [PSCustomObject]@{ InstallLocation = $Location } }
        function Start-ADTProcess { param($FilePath, $WorkingDirectory, $ArgumentList) [PSCustomObject]@{ FilePath = $FilePath; WorkingDirectory = $WorkingDirectory; Arguments = $ArgumentList } }
        $adtSession = [PSCustomObject]@{ DirFiles = $WorkingDirectory }
        & ([scriptblock]::Create($Text))
    } $RegisteredSnippet.Uninstall $CustomInstallDir $DownloadsDir
    Assert-True ($Invocation.FilePath -eq $CustomUninstaller -and $Invocation.Arguments -eq '/VERYSILENT /NORESTART') 'registered install location resolves the actual uninstaller and retains arguments'
    Assert-True ($Invocation.WorkingDirectory -eq $DownloadsDir) 'uninstaller runs from the stable package files directory'
    Assert-Throws {
        & {
            param($Text)
            function Get-ItemProperty { param($LiteralPath, $Name, $ErrorAction) [PSCustomObject]@{ InstallLocation = 'relative\path' } }
            & ([scriptblock]::Create($Text))
        } $RegisteredSnippet.Uninstall
    } 'a relative registered install location is rejected'
    $RegisteredApp.uninstallCommand.commandLine = '"..\unins000.exe" /S'
    $RegisteredApp.uninstallCommand.evidence.value = $RegisteredApp.uninstallCommand.commandLine
    Assert-Throws { MakeSnippets $RegisteredApp (Get-Item -LiteralPath $ExampleRuntimeInstallerPath) $ExampleRuntimeInstallerHash } 'registered uninstaller filename cannot traverse directories'
    $Queue = Read-TestQueue $QueuePath
    $Queue.apps += $ExampleRuntimeApp
    Write-TestQueue $Queue $QueuePath
    $ExampleRuntimeOutput = & $ScriptPath -WingetId 'Test.ExeBackedUninstall' *>&1 | Out-String
    Assert-True ($ExampleRuntimeOutput -match 'Built') 'vendor-documented packaged installer can be used as its uninstaller'
    $ExampleRuntimePackagePath = Join-Path $PackagesDir 'ExampleRuntime-5.4.3'
    $ExampleRuntimeDeploymentScript = Get-Content -LiteralPath (Join-Path $ExampleRuntimePackagePath 'Invoke-AppDeployToolkit.ps1') -Raw
    Assert-True ($ExampleRuntimeDeploymentScript.Contains("Join-Path -Path `$adtSession.DirFiles -ChildPath '$ExampleRuntimeInstallerName'")) 'self-uninstall command resolves to the exact packaged installer'
    $ExampleRuntimeQueue = Read-TestQueue $QueuePath
    $BuiltExampleRuntime = @($ExampleRuntimeQueue.apps | Where-Object wingetId -eq 'Test.ExeBackedUninstall')[0]
    Assert-CurrentWrapper -App $BuiltExampleRuntime -PackageDir $ExampleRuntimePackagePath
    $StaleConflict = $BuiltExampleRuntime | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $StaleConflict.psadt | Add-Member -NotePropertyName uninstallExe -NotePropertyValue 'different.exe'
    $StaleConflict.psadt | Add-Member -NotePropertyName uninstallArgs -NotePropertyValue '/uninstall /quiet'
    $ConflictError = ''
    try { Assert-CurrentWrapper -App $StaleConflict -PackageDir $ExampleRuntimePackagePath } catch { $ConflictError = $_.Exception.Message }
    Assert-True ($ConflictError -match 'psadt.uninstallExe/uninstallArgs conflict') 'freshness rejects conflicting legacy inputs before trusting a wrapper'
    Assert-CurrentWrapper -App $ExampleRuntimeQueue.apps[0] -PackageDir $PackagePath

    $RegisteredApp.wingetId = 'Test.RegisteredUninstall'
    $RegisteredApp.folderName = 'Registered-5.4.3'
    $RegisteredApp.discovery.proposedFolderName = $RegisteredApp.folderName
    $RegisteredApp.discovery.manifestMetadata.packageIdentifier = $RegisteredApp.wingetId
    $RegisteredApp.uninstallCommand.commandLine = '"unins000.exe" /VERYSILENT /NORESTART'
    $RegisteredApp.uninstallCommand.evidence.value = $RegisteredApp.uninstallCommand.commandLine
    $Queue = Read-TestQueue $QueuePath
    $Queue.apps += $RegisteredApp
    Write-TestQueue $Queue $QueuePath
    $RegisteredOutput = & $ScriptPath -WingetId 'Test.RegisteredUninstall' *>&1 | Out-String
    Assert-True ($RegisteredOutput -match 'Built') 'registered-location uninstall creates a wrapper'
    $RegisteredPackagePath = Join-Path $PackagesDir 'Registered-5.4.3'
    $RegisteredQueue = Read-TestQueue $QueuePath
    $BuiltRegistered = @($RegisteredQueue.apps | Where-Object wingetId -eq 'Test.RegisteredUninstall')[0]
    Assert-CurrentWrapper -App $BuiltRegistered -PackageDir $RegisteredPackagePath
    $RegisteredDeploymentScript = Get-Content -LiteralPath (Join-Path $RegisteredPackagePath 'Invoke-AppDeployToolkit.ps1') -Raw
    Assert-True ($RegisteredDeploymentScript.Contains('Get-ItemProperty -LiteralPath')) 'wrapper reads the app registry location at runtime'

    $UnsafeExeApp = $ExampleRuntimeApp | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $UnsafeExeApp.wingetId = 'Test.ExeUninstallOutsidePackage'
    $UnsafeExeApp.folderName = 'ExampleRuntime-Unsafe-Uninstall'
    $UnsafeExeApp.discovery.proposedFolderName = $UnsafeExeApp.folderName
    $UnsafeExeApp.discovery.manifestMetadata.packageIdentifier = $UnsafeExeApp.wingetId
    $UnsafeExeApp.discovery.manifestMetadata.source = 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/t/Test/ExeUninstallOutsidePackage/5.4.3/Test.ExeUninstallOutsidePackage.installer.yaml'
    $UnsafeExeApp.downloadedArtifact.manifestUrl = $UnsafeExeApp.discovery.manifestMetadata.source
    $UnsafeExeApp.uninstallCommand.commandLine = '"outside.exe" /uninstall /quiet'
    $UnsafeExeApp.uninstallCommand.evidence.value = $UnsafeExeApp.uninstallCommand.commandLine
    $Queue = Read-TestQueue $QueuePath
    $Queue.apps += $UnsafeExeApp
    Write-TestQueue $Queue $QueuePath
    Assert-Throws { & $ScriptPath -WingetId 'Test.ExeUninstallOutsidePackage' *>&1 | Out-Null } 'relative uninstaller other than the exact packaged installer is rejected'

    $Queue = Read-TestQueue $QueuePath
    $App = $Queue.apps[0]
    $App.vmVerified = $true
    $App | Add-Member -NotePropertyName vmName -NotePropertyValue 'Retain-On-Skip' -Force
    $Queue.updatedAt = 'stable-on-skip'
    Write-TestQueue $Queue $QueuePath
    $PackageTime = (Get-Item -LiteralPath (Join-Path $PackagePath 'Invoke-AppDeployToolkit.ps1')).LastWriteTimeUtc
    $SkipOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String
    $Queue = Read-TestQueue $QueuePath
    Assert-True ($SkipOutput -match 'Skipped/Current') 'unchanged package is reported as current'
    Assert-True ($SkipOutput -match 'wrapper is current; skipping rebuild') 'current wrapper skip is visible during processing'
    Assert-True ((Get-Item -LiteralPath (Join-Path $PackagePath 'Invoke-AppDeployToolkit.ps1')).LastWriteTimeUtc -eq $PackageTime) 'current package is not rewritten'
    Assert-True ($Queue.updatedAt -eq 'stable-on-skip') 'current package does not cause a queue rewrite'
    Assert-True ($Queue.apps[0].vmVerified -and $Queue.apps[0].vmName -eq 'Retain-On-Skip') 'current package retains VM approval'

    $Queue.apps[0].discovery.status = 'ApprovedManifestUnavailable'
    Write-TestQueue $Queue $QueuePath
    Assert-Throws { & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-Null } 'unavailable approved source blocks a previously current wrapper'
    $Queue.apps[0].discovery.status = 'Current'
    $Queue.apps[0].discovery.status = 'UpdateAvailable'
    $Queue.apps[0].discovery.latestVersion = '2.0'
    $Queue.apps[0].discovery.proposedFolderName = 'Test-App-2.0'
    Write-TestQueue $Queue $QueuePath
    $PinnedOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String
    $Queue = Read-TestQueue $QueuePath
    Assert-True ($PinnedOutput -match 'Skipped/Current' -and $Queue.apps[0].version -eq '1.0' -and $Queue.apps[0].folderName -eq 'Test-App-1.0') 'newer discovery does not prevent or relocate an approved pinned wrapper'
    $Queue.apps[0].discovery.status = 'Current'
    $Queue.apps[0].discovery.latestVersion = '1.0'
    $Queue.apps[0].discovery.proposedFolderName = 'Test-App-1.0'
    $Queue.apps[0].discovery.selectedInstaller.architecture = 'x86'
    $Queue.apps[0].downloadedArtifact.architecture = 'x86'
    Write-TestQueue $Queue $QueuePath
    $FallbackOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String
    Assert-True ($FallbackOutput -match 'Skipped/Current') 'Phase 3 accepts a manifest-bound x86 installer on an x64 target'
    $Queue = Read-TestQueue $QueuePath
    $Queue.apps[0].discovery.selectedInstaller.architecture = 'x64'
    $Queue.apps[0].downloadedArtifact.architecture = 'x64'
    $Queue.apps[0].psadt.closeProcesses = @('mockprocess')
    $Queue.apps[0].vmVerified = $true
    $Queue.apps[0] | Add-Member -NotePropertyName vmName -NotePropertyValue 'Invalidate-On-Rebuild' -Force
    Write-TestQueue $Queue $QueuePath
    $ChangedOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String
    $Queue = Read-TestQueue $QueuePath
    Assert-True ($ChangedOutput -match 'Built') 'changed package inputs trigger a rebuild'
    Assert-True (-not $Queue.apps[0].vmVerified) 'input change invalidates VM approval'
    Assert-True ($null -eq $Queue.apps[0].PSObject.Properties['vmName']) 'input change removes old VM evidence'

    $ForcedOutput = & $ScriptPath -WingetId 'Test.Package' -Force *>&1 | Out-String
    Assert-True ($ForcedOutput -match 'Built') 'Force rebuilds a current package'

    $OldFolder = 'Archive-App-0.9'
    $NewFolder = 'Archive-App-1.0'
    $OldPackagePath = Join-Path $PackagesDir $OldFolder
    New-Item -ItemType Directory -Path $OldPackagePath -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $OldPackagePath 'Invoke-AppDeployToolkit.ps1'), 'prior wrapper')
    [System.IO.File]::WriteAllText((Join-Path $OldPackagePath 'psadt-package.json'), '{"schemaVersion":1,"version":"0.9"}')
    $ArchiveApp = New-TestApp -Id 'Test.Archive' -Folder $OldFolder -InstallerName 'archive.msi'
    $NewDownloadDir = Join-Path $DownloadsDir $NewFolder
    New-Item -ItemType Directory -Path $NewDownloadDir -Force | Out-Null
    $NewInstallerPath = Join-Path $NewDownloadDir 'archive.msi'
    Move-Item -LiteralPath $ArchiveApp.downloadedArtifact.filePath -Destination $NewInstallerPath
    $NewInstallerHash = (Get-FileHash -LiteralPath $NewInstallerPath -Algorithm SHA256).Hash
    $ArchiveApp.version = '1.0'
    $ArchiveApp.discovery.latestVersion = '1.0'
    $ArchiveApp.discovery.proposedFolderName = $NewFolder
    $ArchiveApp.downloadedArtifact.version = '1.0'
    $ArchiveApp.downloadedArtifact.filePath = $NewInstallerPath
    $ArchiveApp.downloadedArtifact.sha256 = $NewInstallerHash
    $ArchiveApp.downloadedArtifact.manifestSha256 = $NewInstallerHash
    $ArchiveApp.discovery.selectedInstaller.installerSha256 = $NewInstallerHash
    $ArchiveApp.downloadedArtifact.productCodeEvidence.installerSha256 = $NewInstallerHash
    $ArchiveApp.uninstallCommand.evidence.installerSha256 = $NewInstallerHash
    $ArchiveApp.detection.registryPath = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$($ArchiveApp.downloadedArtifact.productCode)"
    $ArchiveApp.detection.evidence.value = $ArchiveApp.detection.registryPath
    $ArchiveApp.detection.evidence.installerSha256 = $NewInstallerHash
    $ArchiveApp.detection.versionEvidence.installerSha256 = $NewInstallerHash
    $ArchiveApp | Add-Member -NotePropertyName psadtPackage -NotePropertyValue ([PSCustomObject]@{ packageDir = $OldPackagePath }) -Force
    $ArchiveApp.vmVerified = $true
    $ArchiveApp.vmName = 'Old-Approval'
    $ArchiveApp.intuneWinPackage = [PSCustomObject]@{ filePath = 'old-build.intunewin' }
    $Queue.apps += $ArchiveApp
    Write-TestQueue $Queue $QueuePath

    $MigrationOutput = & $ScriptPath -WingetId 'Test.Archive' *>&1 | Out-String
    $Queue = Read-TestQueue $QueuePath
    $MigratedApp = @($Queue.apps | Where-Object wingetId -eq 'Test.Archive')[0]
    Assert-True ($MigrationOutput -match 'wrapper built; Phase 4 VM validation is still required') 'new versioned folder builds after onboarding evidence passes'
    Assert-True ($MigratedApp.folderName -eq $NewFolder) 'legacy folderName migrates to current discovery.proposedFolderName'
    Assert-True (-not $MigratedApp.vmVerified) 'version-folder migration invalidates old VM approval'
    Assert-True ($null -eq $MigratedApp.PSObject.Properties['intuneWinPackage']) 'version-folder migration invalidates old Intune release metadata'
    Assert-True (Test-Path -LiteralPath (Join-Path $OldPackagePath 'psadt-package.json') -PathType Leaf) 'old wrapper and freshness manifest remain at the source'
    $ArchiveRoot = Join-Path $TestRoot 'archive\psadt-packages\Test.Archive'
    $ArchivedPackages = @(Get-ChildItem -LiteralPath $ArchiveRoot -Filter 'psadt-package.json' -Recurse -File)
    Assert-True ($ArchivedPackages.Count -eq 1) 'old wrapper freshness manifest is copied into a timestamped archive'
    Assert-True ((Get-Content -LiteralPath $ArchivedPackages[0].FullName -Raw) -eq '{"schemaVersion":1,"version":"0.9"}') 'archived freshness manifest content is preserved exactly'
    Assert-True (Test-Path -LiteralPath (Join-Path $ArchivedPackages[0].DirectoryName 'Invoke-AppDeployToolkit.ps1') -PathType Leaf) 'archived wrapper content is retained'
    Assert-True (Test-Path -LiteralPath (Join-Path $ArchivedPackages[0].DirectoryName '..\archive-manifest.json') -PathType Leaf) 'archive records package provenance and verification hash'

    $ArchiveCountBeforeSkip = @(Get-ChildItem -LiteralPath $ArchiveRoot -Directory).Count
    $MigratedApp.vmVerified = $true
    $MigratedApp | Add-Member -NotePropertyName vmName -NotePropertyValue 'Retain-On-Skip' -Force
    Write-TestQueue $Queue $QueuePath
    $MigrationSkipOutput = & $ScriptPath -WingetId 'Test.Archive' *>&1 | Out-String
    $Queue = Read-TestQueue $QueuePath
    $MigratedApp = @($Queue.apps | Where-Object wingetId -eq 'Test.Archive')[0]
    Assert-True ($MigrationSkipOutput -match 'Skipped/Current') 'unchanged migrated wrapper is skipped'
    Assert-True (@(Get-ChildItem -LiteralPath $ArchiveRoot -Directory).Count -eq $ArchiveCountBeforeSkip) 'no-op skip does not archive a current wrapper again'
    Assert-True ($MigratedApp.vmVerified -and $MigratedApp.vmName -eq 'Retain-On-Skip') 'no-op skip preserves runtime approval'

    $FailureApp = New-TestApp -Id 'Test.ArchiveFailure' -Folder 'Failure-App-1.0' -InstallerName 'archive-failure.msi'
    $FailureTargetPath = Join-Path $PackagesDir 'Failure-App-1.0'
    New-Item -ItemType Directory -Path $FailureTargetPath -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $FailureTargetPath 'keep.txt'), 'do not replace if archive fails')
    $OutsidePriorPackage = Join-Path $TestRoot 'outside-prior-package'
    New-Item -ItemType Directory -Path $OutsidePriorPackage -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $OutsidePriorPackage 'prior.txt'), 'outside allowed package root')
    $FailureApp | Add-Member -NotePropertyName supersededPsadtPackage -NotePropertyValue ([PSCustomObject]@{
        folderName = 'Failure-App-0.9'
        version = '0.9'
        packageDir = $OutsidePriorPackage
        packageDirRecorded = $true
    })
    $Queue.apps += $FailureApp
    Write-TestQueue $Queue $QueuePath
    Assert-Throws { & $ScriptPath -WingetId 'Test.ArchiveFailure' *>&1 | Out-Null } 'unsafe archive path blocks replacement'
    Assert-True ((Get-Content -LiteralPath (Join-Path $FailureTargetPath 'keep.txt') -Raw) -eq 'do not replace if archive fails') 'archive failure leaves existing target package untouched'
    Assert-True ((Get-Content -LiteralPath (Join-Path $OutsidePriorPackage 'prior.txt') -Raw) -eq 'outside allowed package root') 'archive failure leaves prior source untouched'

    $BadInstallApp = New-TestApp -Id 'Test.BadInstall' -Folder 'Bad-Install-App-1.0' -InstallerName 'bad-install.exe'
    $BadInstallApp.discovery.installerType = 'inno'
    $BadInstallApp.PSObject.Properties.Remove('installCommand')
    $BadUninstallApp = New-TestApp -Id 'Test.BadUninstall' -Folder 'Bad-Uninstall-App-1.0' -InstallerName 'bad-uninstall.exe'
    $BadUninstallApp.discovery.installerType = 'inno'
    $BadUninstallApp.uninstallCommand = $null
    $VendorInstallEvidence = [PSCustomObject]@{
        sourceType = 'vendor-documentation'
        source = 'https://vendor.invalid/install'
        field = 'Silent install arguments'
        value = '/S'
        staticVerified = $true
        evidenceStatus = 'candidate'
        confidence = 0.75
        confidenceRationale = 'The vendor source describes this option; runtime behavior remains untested.'
    }
    $BadUninstallApp | Add-Member -NotePropertyName installCommand -NotePropertyValue ([PSCustomObject]@{
        commandLine = 'bad-uninstall.exe /S'
        evidence = $VendorInstallEvidence
    }) -Force
    $BadUninstallApp.psadt | Add-Member -NotePropertyName installArgs -NotePropertyValue '/S' -Force
    $BadUninstallApp.psadt | Add-Member -NotePropertyName installArgsEvidence -NotePropertyValue $VendorInstallEvidence -Force
    $BadDetectionApp = New-TestApp -Id 'Test.BadDetection' -Folder 'Bad-Detection-App-1.0' -InstallerName 'bad-detection.msi'
    $BadDetectionApp.PSObject.Properties.Remove('detection')
    $VersionlessApp = New-TestApp -Id 'Test.Versionless' -Folder 'Versionless-App-1.0' -InstallerName 'versionless.msi'
    $VersionlessApp.detection.valueName = 'DisplayName'
    $VersionlessApp.detection.expectedVersion = 'Example Application (64-bit)'
    $VersionlessApp.detection.versionEvidence.value = 'Example Application (64-bit)'
    $SecondApp = New-TestApp -Id 'Test.Second' -Folder 'Second-App-1.0' -InstallerName 'second.msi'
    $Queue = [PSCustomObject]@{ apps = @($BadInstallApp, $BadUninstallApp, $BadDetectionApp, $VersionlessApp, $SecondApp); updatedAt = 'bulk-before' }
    Write-TestQueue $Queue $QueuePath
    $BulkFailed = $false
    $BulkOutputPath = Join-Path $LogsDir 'phase3-bulk-output.txt'
    try { & $ScriptPath *> $BulkOutputPath }
    catch {
        $BulkFailed = $true
        $BulkError = $_.Exception.Message
    }
    $BulkOutput = Get-Content -LiteralPath $BulkOutputPath -Raw
    Assert-True $BulkFailed 'bulk run reports app failures after processing remaining apps'
    Assert-True ($BulkError -match 'readiness gate blocked 4 of 5 target app') 'bulk run rejects the full target set before packaging'
    Assert-True ($BulkOutput -match 'ALL-TARGET READINESS GATE') 'readiness gate identifies that no wrapper or archive was changed'
    Assert-True ($BulkOutput -match 'static install-argument evidence') 'installer technology alone does not supply install arguments'
    Assert-True ($BulkOutput -match 'verified uninstall') 'missing uninstall metadata is explicitly blocked'
    Assert-True ($BulkOutput -match 'detection') 'missing detection metadata is explicitly blocked'
    Assert-True ($BulkOutput -match 'DisplayName detection does not contain the approved version') 'versionless display names do not satisfy version-specific detection'
    Assert-True ($BulkOutput -notmatch 'wrapper built') 'no eligible later app is wrapped after a target blocker'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $PackagesDir 'Second-App-1.0\psadt-package.json') -PathType Leaf)) 'all-target failure prevents later eligible package creation'
    $Queue = Read-TestQueue $QueuePath
    $SecondQueuedApp = @($Queue.apps | Where-Object wingetId -eq 'Test.Second')[0]
    Assert-True ($Queue.updatedAt -eq 'bulk-before' -and $SecondQueuedApp.vmVerified) 'readiness failure leaves queue state unchanged'

    $ContinueFailed = $false
    try { & $ScriptPath -ContinueOnError *> $BulkOutputPath } catch { $ContinueFailed = $true; $ContinueError = $_.Exception.Message }
    $ContinueOutput = Get-Content -LiteralPath $BulkOutputPath -Raw
    Assert-True ($ContinueFailed -and $ContinueError -match '4 package\(s\) failed') 'continue mode reports incomplete bulk work as failure'
    Assert-True ($ContinueOutput -match 'CONTINUE MODE' -and $ContinueOutput -match 'Test.BadDetection') 'continue mode explicitly identifies skipped applications'
    Assert-True (Test-Path -LiteralPath (Join-Path $PackagesDir 'Second-App-1.0\psadt-package.json') -PathType Leaf) 'continue mode wraps the independently ready app'
    $Queue = Read-TestQueue $QueuePath
    $SecondQueuedApp = @($Queue.apps | Where-Object wingetId -eq 'Test.Second')[0]
    Assert-True (-not $SecondQueuedApp.vmVerified) 'a newly built wrapper still requires VM verification'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $PackagesDir 'Bad-Detection-App-1.0\psadt-package.json'))) 'continue mode does not wrap blocked apps'

    $VersionlessApp.detection.expectedVersion = 'Example Application 1.0'
    $VersionlessApp.detection.versionEvidence.value = 'Example Application 1.0'
    Write-TestQueue ([PSCustomObject]@{ apps = @($VersionlessApp); updatedAt = 'before' }) $QueuePath
    $DisplayOutput = & $ScriptPath -WingetId 'Test.Versionless' *>&1 | Out-String
    Assert-True ($DisplayOutput -match 'Built') 'a source-backed exact version in DisplayName needs no redundant mapping'
    $VersionlessApp.detection.expectedVersion = 'Example Application 1.01'
    $VersionlessApp.detection.versionEvidence.value = 'Example Application 1.01'
    Write-TestQueue ([PSCustomObject]@{ apps = @($VersionlessApp); updatedAt = 'before' }) $QueuePath
    Assert-Throws { & $ScriptPath -WingetId 'Test.Versionless' *>&1 | Out-Null } 'a longer version containing the approved version prefix is rejected'
    $VersionlessApp.detection.expectedVersion = 'Example Application 1.0'
    $VersionlessApp.detection.versionEvidence.value = 'Example Application 1.0'
    $VersionlessApp.detection.versionEvidence.sourceType = 'secondary-source'
    $VersionlessApp.detection.versionEvidence.installerSha256 = 'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF'
    Write-TestQueue ([PSCustomObject]@{ apps = @($VersionlessApp); updatedAt = 'before' }) $QueuePath
    Assert-Throws { & $ScriptPath -WingetId 'Test.Versionless' *>&1 | Out-Null } 'hash-bound third-party evidence cannot validate a different installer'

    Write-Output 'PASS: confidence-qualified static evidence, versioned wrapper archival, and all-target fail-closed readiness gate.'
} finally {
    Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}
