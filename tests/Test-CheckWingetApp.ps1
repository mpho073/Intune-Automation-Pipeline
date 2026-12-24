$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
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

$TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('CheckWingetAppTests-' + [guid]::NewGuid().ToString('N'))
$ScriptsDir = Join-Path $TestRoot 'scripts'
$ConfigDir = Join-Path $TestRoot 'config'
$LogsDir = Join-Path $TestRoot 'logs'
$QueuePath = Join-Path $ConfigDir 'apps-queue.json'
$ScriptPath = Join-Path $ScriptsDir 'Check-WingetApp.ps1'
New-Item -ItemType Directory -Path $ScriptsDir, $ConfigDir, $LogsDir -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\Check-WingetApp.ps1') -Destination $ScriptPath
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\OnboardingCompatibility.ps1') -Destination $ScriptsDir
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\QueueContract.ps1') -Destination $ScriptsDir

$global:MockWingetCalls = 0
$global:MockWingetFailure = $false
Add-Type -TypeDefinition @'
public class DiscoveryTestResponse { public int StatusCode { get; set; } }
public class DiscoveryTestHttpException : System.Exception {
    public DiscoveryTestResponse Response { get; set; }
    public DiscoveryTestHttpException() : base("mock HTTP 404") { Response = new DiscoveryTestResponse { StatusCode = 404 }; }
}
'@
function global:winget.exe {
    $global:MockWingetCalls++
    if ($global:MockWingetFailure) { $global:LASTEXITCODE = 1; return 'mock winget failure' }
    $Arguments = @($args)
    if ([Array]::IndexOf($Arguments, '--architecture') -lt 0 -or
        $Arguments[[Array]::IndexOf($Arguments, '--architecture') + 1] -ne 'x64') {
        throw 'Phase 1 did not apply the configured architecture to WinGet discovery.'
    }
    $IdIndex = [Array]::IndexOf($Arguments, '--id')
    $Id = [string]$Arguments[$IdIndex + 1]
    if ($Id -eq 'Test.Missing') {
        @'
Found Mock Missing [Test.Missing]
Version: 2.0
Publisher: Mock Vendor
Installer Type: exe
Installer Switches:
  Silent With Progress: /quiet
Apps and Features Entries:
  Display Name: Mock Missing
  Display Version: 2.0
  Product Code: {00000000-0000-4000-8000-000000000002}
  Display Name: Mock Missing Helper
  Display Version: 2.0
  Product Code: {00000000-0000-4000-8000-000000000003}
'@
    } else {
        @'
Found Mock Application [Test.Package]
Version: 1.0
Publisher: Mock Vendor
Installer Type: wix
Installer Switches:
  Silent: /quiet
Apps and Features Entries:
  Display Name: Mock Application
  Display Version: 1.0
  Product Code: {00000000-0000-4000-8000-000000000002}
'@
    }
    $global:LASTEXITCODE = 0
}
function global:Invoke-WebRequest {
    param([string]$Uri, [switch]$UseBasicParsing, [int]$TimeoutSec, [string]$ErrorAction)
    if ($Uri -match '/Test/Package/9\.0/Test\.Package\.installer\.yaml$') {
        throw [DiscoveryTestHttpException]::new()
    } elseif ($Uri -match '/Test/Package/(1\.0|0\.9)/Test\.Package\.installer\.yaml$') {
        $Manifest = @'
PackageIdentifier: Test.Package
PackageVersion: 1.0
InstallerType: wix
Installers:
- Architecture: x64
  Scope: machine
  InstallerUrl: https://mock.invalid/test-1.0.exe
  InstallerSha256: 0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF
  InstallerSwitches:
    Silent: /quiet
  ProductCode: '{00000000-0000-4000-8000-000000000002}'
  AppsAndFeaturesEntries:
  - DisplayName: Mock Application
    DisplayVersion: 1.0
    ProductCode: '{00000000-0000-4000-8000-000000000002}'
'@
        if ($Uri -match '/0\.9/') { $Manifest = $Manifest.Replace('1.0', '0.9') }
    } elseif ($Uri -match '/Test/Missing/2\.0/Test\.Missing\.installer\.yaml$') {
        $Manifest = @'
PackageIdentifier: Test.Missing
PackageVersion: 2.0
InstallerType: exe
Installers:
- Architecture: x64
  Scope: machine
  InstallerUrl: https://mock.invalid/missing-2.0.exe
  InstallerSha256: 1123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF
  InstallerSwitches:
    SilentWithProgress: /quiet
  AppsAndFeaturesEntries:
  - DisplayName: Mock Missing
    DisplayVersion: 2.0
    ProductCode: '{00000000-0000-4000-8000-000000000002}'
  - DisplayName: Mock Missing Helper
    DisplayVersion: 2.0
    ProductCode: '{00000000-0000-4000-8000-000000000003}'
'@
    } elseif ($Uri -match '/Test/Versionless/1\.0/Test\.Versionless\.installer\.yaml$') {
        $Manifest = @'
PackageIdentifier: Test.Versionless
PackageVersion: 1.0
InstallerType: exe
Scope: machine
ProductCode: '{00000000-0000-4000-8000-000000000002}'
AppsAndFeaturesEntries:
- DisplayName: Example Application (64-bit)
  ProductCode: '{00000000-0000-4000-8000-000000000002}'
Installers:
- Architecture: x64
  InstallerUrl: https://mock.invalid/versionless.exe
  InstallerSha256: 0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF
'@
    } else {
        throw "Unexpected manifest URL: $Uri"
    }
    return [pscustomobject]@{ Content = $Manifest }
}

try {
    $Queue = [PSCustomObject]@{
        apps = @(
            [PSCustomObject]@{ wingetId = 'Test.Package'; version = ''; architecture = 'x64' },
            [PSCustomObject]@{
                wingetId = 'Test.Missing'; version = ''; architecture = 'x64'
                detection = [pscustomobject]@{
                    method = 'registry'; registryPath = ''; valueName = 'DisplayVersion'; expectedVersion = ''
                    evidence = [pscustomobject]@{ source='source'; field='path'; value='HKLM:\Old'; staticVerified=$true; evidenceStatus='candidate'; confidence=0.95; confidenceRationale='source' }
                    versionEvidence = [pscustomobject]@{ source='source'; field='version'; value='2.0'; staticVerified=$true; evidenceStatus='candidate'; confidence=0.95; confidenceRationale='source' }
                }
            },
            [PSCustomObject]@{ wingetId = 'Test.Versionless'; version = ''; architecture = 'x64' }
        )
        updatedAt = 'before'
    }
    Write-TestQueue $Queue $QueuePath

    $Output = ''
    try { $Output = & $ScriptPath *>&1 | Out-String } catch { $Output = $_.Exception.Message }
    $Queue = Read-TestQueue $QueuePath
    $Supported = @($Queue.apps | Where-Object wingetId -eq 'Test.Package')[0]
    $Unsupported = @($Queue.apps | Where-Object wingetId -eq 'Test.Missing')[0]
    $Versionless = @($Queue.apps | Where-Object wingetId -eq 'Test.Versionless')[0]
    if ($null -eq $Supported.PSObject.Properties['discovery'] -or $Supported.discovery.status -eq 'DiscoveryFailed') {
        $Report = Get-ChildItem -LiteralPath (Join-Path $LogsDir 'discovery') -Filter 'discovery-*.csv' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($null -ne $Report) { Write-Output (Get-Content -LiteralPath $Report.FullName -Raw) }
        Write-Output $Output
    }
    Assert-True ($global:MockWingetCalls -eq 3) 'Phase 1 queries each targeted manifest'
    Assert-True ($Supported.discovery.status -eq 'ApprovalRequired') 'discovery does not approve the version'
    Assert-True ([string]::IsNullOrWhiteSpace($Supported.version)) 'the approved version remains unchanged'
    Assert-True ($Supported.discovery.silentSwitch -eq '/quiet') 'the exact Silent manifest field is recorded'
    Assert-True ($Supported.discovery.silentSwitchEvidence.sourceType -eq 'winget-manifest') 'silent arguments retain manifest provenance'
    Assert-True ($Supported.discovery.silentSwitchEvidence.field -eq 'InstallerSwitches.Silent') 'silent evidence identifies the authoritative manifest field'
    Assert-True ($Supported.discovery.silentSwitchEvidence.value -eq '/quiet') 'silent evidence is bound to the exact candidate value'
    Assert-True ($Supported.discovery.silentSwitchEvidence.evidenceStatus -eq 'candidate') 'source evidence is not mislabeled as runtime-verified'
    Assert-True ($Supported.discovery.silentSwitchEvidence.confidence -ge 0.70) 'manifest candidate confidence meets the user threshold'
    Assert-True (-not [string]::IsNullOrWhiteSpace($Supported.discovery.silentSwitchEvidence.confidenceRationale)) 'candidate confidence includes a source-grounded rationale'
    Assert-True ($Supported.discovery.manifestMetadata.packageVersion -eq '1.0') 'Phase 1 records the exact installer-manifest version'
    Assert-True ($Supported.discovery.selectedInstaller.scope -eq 'machine') 'manifest installer scope is selected from system install behavior'
    Assert-True ($Supported.discovery.selectedInstaller.installerSha256 -eq '0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF') 'the selected installer hash is recorded from the exact manifest'
    Assert-True ($Supported.discovery.manifestMetadata.source -match 'raw.githubusercontent.com/microsoft/winget-pkgs') 'manifest provenance is a direct official source URL'
    Assert-True ($Supported.discovery.detectionCandidate.registryPath -eq 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{00000000-0000-4000-8000-000000000002}') 'one unambiguous product code yields a detection candidate'
    Assert-True ($Supported.discovery.detectionCandidate.versionEvidence.value -eq '1.0') 'detection version keeps manifest provenance'
    Assert-True ($Supported.discovery.sourceResearch.status -eq 'EvidenceNeeded') 'Phase 1 reports incomplete static onboarding evidence'
    Assert-True (@($Supported.discovery.sourceResearch.missingFields) -contains 'uninstall method/command') 'Phase 1 gives an actionable per-field research gap'
    Assert-True (@($Supported.discovery.sourceResearch.sourcesChecked | Where-Object { $_ -match 'raw.githubusercontent.com/microsoft/winget-pkgs' }).Count -eq 1) 'Phase 1 reports the exact manifest source checked'
    Assert-True ($Supported.discovery.sourceResearch.runtimeVerified -eq $false) 'source research never claims runtime verification'
    Assert-True ($null -eq $Unsupported.discovery.silentSwitchEvidence) 'Silent With Progress is not substituted for the exact Silent field'
    Assert-True ($null -eq $Unsupported.discovery.detectionCandidate) 'ambiguous product codes do not yield a guessed detection rule'
    Assert-True (@($Unsupported.discovery.sourceResearch.missingFields) -contains 'pipeline-qualified detection location and evidence') 'unbound stored detection evidence does not make research ready'
    Assert-True ($null -eq $Versionless.discovery.detectionCandidate) 'a versionless display name cannot establish a version-specific detection candidate'
    Assert-True (@($Versionless.discovery.sourceResearch.missingFields) -contains 'pipeline-qualified detection location and evidence') 'versionless display name is reported as missing detection evidence'
    if ($Output -notmatch 'No approved version: 3') { Write-Output $Output }
    Assert-True ($Output -match 'No approved version: 3') 'Phase 1 clearly reports first-time approval remains required'
    Assert-True ($Output -match 'NO APPROVED VERSION: APPROVAL REQUIRED BEFORE PROCESSING') 'first-time approval is separated from optional updates'
    Assert-True ($Output -match 'DETECTION AND VALIDATION' -and $Output -match 'PREPARATION' -and $Output -match 'PACKAGING') 'grouped tables are shown'
    Assert-True ($Output -match 'OPERATOR CHECKLIST - EXACT PROPERTIES' -and $Output -match 'PROPERTY / VARIABLE' -and $Output -match 'CURRENT VALUE / ACTION') 'checklist table headers are displayed'
    foreach ($Id in @('Test.Package', 'Test.Missing', 'Test.Versionless')) {
        Assert-True ($Output.Contains("APP: $Id")) "checklist is displayed for $Id"
    }
    Assert-True ($Output -match 'detection.registryPath' -and $Output -match 'detection.expectedVersion') 'checklist shows exact missing detection properties'
    $FirstReport = Get-ChildItem -LiteralPath (Join-Path $LogsDir 'discovery') -Filter 'discovery-*.csv' |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $Reported = @(Import-Csv -LiteralPath $FirstReport.FullName | Where-Object WingetId -eq 'Test.Package')[0]
    Assert-True ($Reported.DetectionState -eq 'DiscoveryCandidateOnly') 'a discovery candidate is not active detection'
    Assert-True ($Reported.PipelineVmInstall -eq 'NotVerified' -and $Reported.PipelineVmUninstall -eq 'NotVerified') 'missing pipeline VM verification is not a recorded pass'
    Assert-True ($Reported.ManualInstall -eq 'NotRecorded' -and $Reported.ManualUninstall -eq 'NotRecorded') 'missing manual test is separate from pipeline VM status'
    Assert-True ($Reported.CommandEvidenceState -eq 'IncompleteActiveInputs') 'discovery evidence alone is not active readiness'
    $Queue.apps[2].folderName = 'Unique-Versionless-1.0'
    Write-TestQueue $Queue $QueuePath
    $CallsBeforeFilter = $global:MockWingetCalls
    & $ScriptPath -WingetId @('Test.Package', 'Test.Missing') *>&1 | Out-Null
    Assert-True (($global:MockWingetCalls - $CallsBeforeFilter) -eq 2) 'Phase 1 accepts multiple selected app IDs'

    $Queue = Read-TestQueue $QueuePath
    $Queue.apps[0].version = '0.9'
    Write-TestQueue $Queue $QueuePath
    $UpdateOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String -Width 4096
    $UpdateQueue = Read-TestQueue $QueuePath
    Assert-True ($UpdateQueue.apps[0].version -eq '0.9' -and $UpdateQueue.apps[0].discovery.status -eq 'UpdateAvailable' -and
        $UpdateQueue.apps[0].discovery.manifestMetadata.packageVersion -eq '0.9') 'newer discovery preserves the approved version and its manifest'
    Assert-True ($UpdateOutput -match '(?s)VERSION CHANGES AVAILABLE FOR REVIEW.*?Test\.Package\s+\|\s+0\.9\s+\|\s+1\.0\s+\|\s+Newer' -and
        $UpdateOutput.IndexOf('VERSION CHANGES AVAILABLE FOR REVIEW') -lt $UpdateOutput.IndexOf('MANUAL INPUT STATUS') -and
        $UpdateOutput -match 'approved version can continue if other safeguards pass') 'the real Phase 1 console prominently reports the version without blocking the approved release'
    $Queue = Read-TestQueue $QueuePath
    $Queue.apps[0].version = '9.0'
    Write-TestQueue $Queue $QueuePath
    $HttpOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String -Width 4096
    $HttpReport = Get-ChildItem -LiteralPath (Join-Path $LogsDir 'discovery') -Filter 'discovery-*.csv' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $HttpRow = @(Import-Csv $HttpReport.FullName)[0]
    Assert-True ($HttpRow.Status -eq 'ApprovedManifestUnavailable' -and $HttpRow.DiscoveredVersion -eq '1.0' -and $HttpRow.ApprovedVersion -eq '9.0') '404 is distinguished from successful latest lookup without downgrading approval'
    Assert-True ($HttpRow.Error -match 'HTTP 404') 'unavailable manifest remains explicit in the report'
    Assert-True ($HttpOutput -match 'DISCOVERY OR APPROVED-SOURCE ISSUES \(SEPARATE FROM UPDATES\)' -and
        $HttpOutput -match 'Exact approved-version manifest unavailable') 'approved manifest failures are not presented as ordinary updates'
    Assert-True ((Read-TestQueue $QueuePath).apps[0].version -eq '9.0' -and (Read-TestQueue $QueuePath).apps[0].discovery.status -eq 'ApprovedManifestUnavailable') 'manifest failure preserves approval and invalidates stale Current status'
    $global:MockWingetFailure = $true
    $WinGetFailure = ''
    try { & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-Null } catch { $WinGetFailure = $_.Exception.Message }
    $global:MockWingetFailure = $false
    $FailureReport = Get-ChildItem -LiteralPath (Join-Path $LogsDir 'discovery') -Filter 'discovery-*.csv' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    Assert-True (@(Import-Csv $FailureReport.FullName)[0].Status -eq 'DiscoveryFailed') 'WinGet failure is not misclassified as a missing manifest'
    Assert-True ($WinGetFailure -match 'Discovery incomplete' -and (Read-TestQueue $QueuePath).apps[0].discovery.status -eq 'DiscoveryFailed') 'real failures throw and invalidate stale discovery status'

    $Queue = Read-TestQueue $QueuePath
    $ManualApp = @($Queue.apps | Where-Object wingetId -eq 'Test.Package')[0]
    $ManualApp.version = '1.0'
    $ManualApp | Add-Member -Force NoteProperty userApprovedTemplate ([pscustomobject]@{
        sourceType='user-provided'; testedVersion=''; installCommand='app-x.y.z.exe /currentuser /S'; installPlaceholder=$true
        uninstallCommand='app_26.exe /S'; detectionMethod='directory'; directoryPath='%LocalAppData%\Programs\ExampleMind'
        detectionScopeReview=$true; identityNote='Per-user folder is not a version check.'
    })
    Write-TestQueue $Queue $QueuePath
    $TemplateOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String -Width 4096
    $TemplateReport = Get-ChildItem -LiteralPath (Join-Path $LogsDir 'discovery') -Filter 'discovery-*.csv' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $TemplateRow = @(Import-Csv $TemplateReport.FullName)[0]
    Assert-True ($TemplateOutput -match 'Test\.Package\s+User supplied\s+User supplied\s+User supplied' -and
        $TemplateOutput -match 'Install command contains a placeholder' -and $TemplateOutput -match 'Deployment scope needs review') 'console displays plain-language template states and actions'
    Assert-True ($TemplateRow.TemplateDetectionMethod -eq 'directory' -and $TemplateRow.TemplateDetectionPath -eq '%LocalAppData%\Programs\ExampleMind' -and $TemplateRow.TemplateInstallCommand -eq 'app-x.y.z.exe /currentuser /S' -and $TemplateRow.TemplateTestedVersion -eq '' -and
        $TemplateRow.ManualInstall -eq 'TemplateRecorded-Placeholder' -and $TemplateRow.ManualUninstall -eq 'TemplateRecorded' -and $TemplateRow.ManualDetection -eq 'TemplateRecorded-ScopeReview') 'CSV preserves exact user input and unshortened statuses'
    $Queue = Read-TestQueue $QueuePath
    $ManualApp = @($Queue.apps | Where-Object wingetId -eq 'Test.Package')[0]
    $ManualApp.PSObject.Properties.Remove('userApprovedTemplate')
    $ManualApp | Add-Member -Force NoteProperty userReportedTest ([pscustomobject]@{
        status='user-approved-manual-baseline'; version='1.0'; installerFilename='test-1.0.exe'; installCommand='"C:\Test\test-1.0.exe" /quiet'
        uninstallCommand='remove.exe /quiet'; detectionMethod='registry'; registryPath='HKLM:\Example'; valueName='DisplayVersion'; detectionValue='1.0'; displayVersion='1.0'
    })
    $ManualApp | Add-Member -Force NoteProperty installCommand ([pscustomobject]@{ commandLine='"C:\Test\test-1.0.exe" /quiet'; evidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='/quiet'; source='manual' } })
    $ManualApp | Add-Member -Force NoteProperty uninstallCommand ([pscustomobject]@{ commandLine='remove.exe /quiet'; evidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='remove.exe /quiet'; source='manual' } })
    $ManualApp | Add-Member -Force NoteProperty detection ([pscustomobject]@{
        method='registry'; registryPath='HKLM:\Example'; valueName='DisplayVersion'; expectedVersion='1.0'
        evidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='HKLM:\Example'; source='manual' }
        versionEvidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='1.0'; source='manual' }
    })
    Write-TestQueue $Queue $QueuePath
    $ManualOutput = & $ScriptPath -WingetId 'Test.Package' *>&1 | Out-String -Width 4096
    Assert-True ($ManualOutput -match 'MANUAL INPUT STATUS' -and $ManualOutput -match 'Install\s+Uninstall\s+Detection' -and
        $ManualOutput -match 'Test\.Package\s+Manual baseline\s+Manual baseline\s+Manual baseline') 'console displays all three approved manual tests'
    Assert-True ($ManualOutput -match 'PIPELINE VM VERIFICATION' -and $ManualOutput -match 'PipelineVmInstall\s+PipelineVmUninstall\s+PipelineVmDetection' -and
        $ManualOutput -match 'Test\.Package\s+NotVerified\s+NotVerified\s+NotVerified') 'console labels the three unverified VM results separately'
    $ManualReport = Get-ChildItem -LiteralPath (Join-Path $LogsDir 'discovery') -Filter 'discovery-*.csv' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $ManualRow = @(Import-Csv -LiteralPath $ManualReport.FullName)[0]
    $RefreshedManualApp = @((Read-TestQueue $QueuePath).apps | Where-Object wingetId -eq 'Test.Package')[0]
    Assert-True ($RefreshedManualApp.discovery.manifestMetadata.selectionReason -match 'user-approved manual installer filename') 'absolute tested installer path selects the matching exact manifest filename'
    Assert-True ($ManualRow.ManualInstall -eq 'ManualApproved' -and $ManualRow.ManualDetection -eq 'ManualApproved' -and $ManualRow.PipelineVmInstall -eq 'NotVerified') 'CSV keeps manual and VM statuses separate'
    Assert-True ($ManualRow.Findings -notmatch 'Detection:PathEvidenceMissingOrMismatch|Detection:VersionEvidenceMissingOrMismatch|(?:^|;)(?:Install|Uninstall|Detection):NotVerified' -and
        $ManualRow.Findings -match 'PipelineVM:Install:NotVerified' -and $ManualRow.Findings -match 'PipelineStatic:DetectionQualificationRequired') 'findings distinguish missing pipeline qualification from manual tests'

    & {
        . (Join-Path $ScriptsDir 'OnboardingCompatibility.ps1')
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
        foreach ($Name in @('Get-PropertyValue', 'Get-EvidenceConfidence', 'Test-SourceEvidenceCandidate', 'Test-BoundEvidence', 'Test-DetectionCandidate', 'Test-ManualBaselineVersion', 'Test-ManualDetectionSelection', 'Test-ManualDetectionBaseline', 'Test-ManualCommandBaseline', 'Get-ManualBaselineState', 'Get-ReusableTemplateState', 'Get-SuppliedDetection', 'Get-SuppliedManualDisplayLabel', 'Test-CommandEvidenceBinding', 'Get-RecordedVerification', 'Get-OperatorChecklist', 'Write-ChecklistTable', 'Get-VersionRelationship', 'Write-VersionReviewSummary', 'ConvertTo-ManualStatusDisplay', 'Write-ManualStatusTable', 'Write-DetectionInputTiles', 'Get-PhaseReadiness', 'Get-CatalogueFindings', 'Get-WingetInstallerManifestUrl', 'Get-YamlScalar', 'Get-YamlMapValue', 'Get-WingetInstallerBlocks', 'Get-WingetAppsAndFeaturesEntries', 'Get-WingetManifestMetadata', 'Get-WingetInfo')) {
            $Definition = $Ast.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name }, $true)
            . ([scriptblock]::Create($Definition.Extent.Text))
        }
        foreach ($Case in @(
            @('1.2.0.0', '1.3.0.0', 'Newer'),
            @('5.4.3', '5.4.4', 'Newer'),
            @('6.0.5.0', '6.0.11.0', 'Newer'),
            @('4.5.6.1', '4.5.7.1', 'Newer'),
            @('2.3.4', '2.3.5', 'Newer'),
            @('2.0', '1.999', 'Older'),
            @('1.0', '1.0.0', 'Same numeric'),
            @('1.0', '1.1-beta', 'Order unknown'),
            @('1.99999999999999999999', '1.100000000000000000000', 'Newer')
        )) {
            Assert-True ((Get-VersionRelationship -Approved $Case[0] -Available $Case[1]) -eq $Case[2]) "version relationship $($Case[0]) -> $($Case[1])"
        }
        $VersionRows = @(
            [pscustomobject]@{ WingetId='Fixture.Terminal'; ApprovedVersion='1.2.0.0'; DiscoveredVersion='1.3.0.0'; Status='UpdateAvailable' }
            [pscustomobject]@{ WingetId='Fixture.Runtime'; ApprovedVersion='5.4.3'; DiscoveredVersion='5.4.4'; Status='UpdateAvailable' }
            [pscustomobject]@{ WingetId='PDFsam.PDFsam'; ApprovedVersion='6.0.5.0'; DiscoveredVersion='6.0.11.0'; Status='UpdateAvailable' }
            [pscustomobject]@{ WingetId='Fixture.Media'; ApprovedVersion='4.5.6.1'; DiscoveredVersion='4.5.7.1'; Status='UpdateAvailable' }
            [pscustomobject]@{ WingetId='Fixture.Planner'; ApprovedVersion='2.3.4'; DiscoveredVersion='2.3.5'; Status='UpdateAvailable' }
        )
        $VersionOutput = Write-VersionReviewSummary -Rows $VersionRows *>&1 | Out-String -Width 4096
        foreach ($Row in $VersionRows) {
            $Pattern = [regex]::Escape($Row.WingetId) + '\s+\|\s+' + [regex]::Escape($Row.ApprovedVersion) + '\s+\|\s+' + [regex]::Escape($Row.DiscoveredVersion) + '\s+\|\s+Newer'
            Assert-True ($VersionOutput -match $Pattern) "console displays exact version values for $($Row.WingetId)"
        }
        Assert-True (@(($VersionOutput -split '\r?\n') | Where-Object { $_.Length -gt 80 }).Count -eq 0) 'version summary fits an 80-column terminal for typical values'
        Assert-True ($VersionOutput -notmatch 'NO APPROVED VERSION|DISCOVERY OR APPROVED-SOURCE ISSUES') 'update-only summary does not announce a blocker'
        $LongId = 'Example.' + ('LongApplicationIdentifier' * 3)
        $LongVersion = '1.' + ('1234567890' * 5)
        $LongOutput = Write-VersionReviewSummary -Rows @([pscustomobject]@{ WingetId=$LongId; ApprovedVersion=$LongVersion; DiscoveredVersion='2.0'; Status='UpdateAvailable' }) *>&1 | Out-String -Width 4096
        Assert-True ($LongOutput.Contains($LongId) -and $LongOutput.Contains($LongVersion) -and $LongOutput -match 'Available: 2\.0') 'long identifiers and versions are not truncated'
        $EmptyOutput = Write-VersionReviewSummary -Rows @() *>&1 | Out-String -Width 4096
        Assert-True ($EmptyOutput -match 'No version changes identified among successful discoveries') 'empty update summary is explicit'
        $FailedOutput = Write-VersionReviewSummary -Rows @([pscustomobject]@{ WingetId='Test.Failed'; ApprovedVersion='1'; DiscoveredVersion=''; Status='DiscoveryFailed' }) *>&1 | Out-String -Width 4096
        Assert-True ($FailedOutput -match 'Test\.Failed' -and $FailedOutput -match 'Discovery failed' -and $FailedOutput -notmatch 'NO APPROVED VERSION') 'discovery failure is separately identified'

        $Evidence = [pscustomobject]@{ staticVerified=$true; evidenceStatus='candidate'; confidence=0.95; source='source'; field='field'; value='HKLM:\Example'; confidenceRationale='source' }
        $VersionEvidence = [pscustomobject]@{ staticVerified=$true; evidenceStatus='candidate'; confidence=0.95; source='source'; field='field'; value='1.0'; confidenceRationale='source' }
        $Detection = [pscustomobject]@{ method='registry'; registryPath=''; valueName='DisplayVersion'; expectedVersion=''; evidence=$Evidence; versionEvidence=$VersionEvidence }
        $App = [pscustomobject]@{ detection=$Detection; vmVerified=$false }
        Assert-True (-not (Test-DetectionCandidate $Detection)) 'unbound stored candidate evidence is not active detection'
        Assert-True ((Get-PhaseReadiness $App).CommandEvidence -eq 'IncompleteActiveInputs') 'blank active values cannot be ready'
        Assert-True (@(Get-CatalogueFindings $App) -contains 'PipelineDetection:ActiveRegistryPathMissing') 'missing active path is identified separately from supplied input'
        $Detection.registryPath = 'HKLM:\Different'
        $Detection.expectedVersion = '1.0'
        Assert-True (-not (Test-DetectionCandidate $Detection)) 'mismatched active path is not bound evidence'
        Assert-True (@(Get-CatalogueFindings $App) -contains 'Detection:PathEvidenceMissingOrMismatch') 'mismatched active evidence is reported'
        $Detection.registryPath = 'HKLM:\Example'
        Assert-True (Test-DetectionCandidate $Detection) 'matching active detection is reported as bound candidate'
        Assert-True (-not (Test-CommandEvidenceBinding $Evidence @('different'))) 'unrelated command evidence is not bound'
        $MsiEvidence = [pscustomobject]@{ staticVerified=$true; evidenceStatus='candidate'; confidence=0.95; source='source'; field='ProductCode'; value='{00000000-0000-4000-8000-000000000002}'; confidenceRationale='source' }
        Assert-True (Test-CommandEvidenceBinding $MsiEvidence @('msiexec.exe /x {00000000-0000-4000-8000-000000000002} /qn') -AllowMsiProductCode) 'MSI uninstall product code is matched to the actual command'
        Assert-True (-not (Test-CommandEvidenceBinding $MsiEvidence @('msiexec.exe /x {00000000-0000-4000-8000-000000000003} /qn') -AllowMsiProductCode)) 'different MSI product code is not bound'
        $MsiInstallEvidence = [pscustomobject]@{ staticVerified=$true; evidenceStatus='candidate'; confidence=0.95; source='source'; sourceType='windows-installer'; field='MSI'; value='MSI /i /qn /norestart'; confidenceRationale='source' }
        Assert-True (Test-CommandEvidenceBinding $MsiInstallEvidence @('msiexec.exe /i "app file.msi" /qn /norestart') -AllowInstallArguments) 'standard MSI install evidence matches its actual command'
        Assert-True (-not (Test-CommandEvidenceBinding $MsiInstallEvidence @('msiexec.exe /i "app file.msi" /passive') -AllowInstallArguments)) 'different MSI options are not bound'
        $ArgsEvidence = [pscustomobject]@{ staticVerified=$true; evidenceStatus='candidate'; confidence=0.95; source='source'; field='Silent'; value='/quiet /norestart'; confidenceRationale='source' }
        Assert-True (Test-CommandEvidenceBinding $ArgsEvidence @('"app file.exe" /quiet /norestart') -AllowInstallArguments) 'EXE argument evidence matches the command arguments'
        $Fixture = [pscustomobject]@{
            wingetId='Test.Report'; version='1.0'; architecture='x64'; installBehavior='system'
            detection=[pscustomobject]@{ method='registry'; registryPath=''; valueName='DisplayVersion'; expectedVersion=''; evidence=$Evidence; versionEvidence=$VersionEvidence }
            installCommand=[pscustomobject]@{ commandLine='"app file.exe" /quiet /norestart'; evidence=$ArgsEvidence }
            uninstallCommand=[pscustomobject]@{ commandLine='remove.exe /quiet'; evidence=$ArgsEvidence }
            discovery=[pscustomobject]@{ selectedInstaller=[pscustomobject]@{ scope='user' }; detectionCandidate=$null }
        }
        $Checklist = @(Get-OperatorChecklist $Fixture 'UpdateAvailable' '2.0')
        Assert-True (@($Checklist | Where-Object { $_.Property -eq 'version' -and $_.State -eq 'Update optional' -and $_.Value -match 'Approved: 1.0; available: 2.0' -and $_.Value -match 'only to change versions' }).Count -eq 1) 'available version is optional and requires approval only to change'
        Assert-True (@($Checklist | Where-Object { $_.Property -eq 'detection.registryPath' -and $_.State -eq 'Missing active' -and $_.Value -match 'HKLM:\\Example' }).Count -eq 1) 'missing active path includes unbound candidate'
        Assert-True (@($Checklist | Where-Object { $_.Property -eq 'installBehavior' -and $_.State -eq 'Scope conflict' }).Count -eq 1) 'scope mismatch needs a decision'
        Assert-True (@($Checklist | Where-Object { $_.Property -eq 'uninstallCommand.commandLine' -and $_.State -eq 'Evidence unbound' }).Count -eq 1) 'uninstall mismatch is not presented as supported'
        Assert-True (@($Checklist | Where-Object { $_.Property -like 'downloadedArtifact*' -or $_.Property -like 'psadtPackage*' }).Count -eq 0) 'generated artifact paths are not requested from the operator'
        $Fixture.discovery.selectedInstaller = $null
        $Unresolved = @(Get-OperatorChecklist $Fixture 'Current' '1.0')
        Assert-True (@($Unresolved | Where-Object { $_.Property -eq 'discovery.selectedInstaller' -and $_.State -eq 'Selection unresolved' }).Count -eq 1) 'unresolved installer selection identifies the generated property'
        Assert-True (@($Unresolved | Where-Object Property -eq 'architecture').Count -eq 0) 'a configured architecture is not mislabeled as missing'
        $Fixture | Add-Member -NotePropertyName userReportedTest -NotePropertyValue ([pscustomobject]@{ status='user-approved-manual-baseline'; version='1.0'; installCommand='app.exe /quiet'; uninstallCommand='remove.exe /quiet' })
        $Requested = @(Get-OperatorChecklist $Fixture 'Current' '1.0')
        Assert-True (@($Requested | Where-Object { $_.Property -eq 'userReportedTest' -and $_.State -eq 'Approved baseline' -and $_.Value -match 'not recorded' }).Count -eq 1) 'approved manual baseline does not claim pipeline VM verification'
        $Fixture.userReportedTest.version = '0.9'
        Assert-True (@(Get-OperatorChecklist $Fixture 'Current' '1.0' | Where-Object { $_.Property -eq 'userReportedTest' -and $_.State -eq 'Historical template' }).Count -eq 1) 'a stale manual baseline remains a historical reusable template'
        $Fixture.userReportedTest.version = '1.0'
        $Fixture.userReportedTest | Add-Member NoteProperty registryPath 'HKLM:\Example'
        $Fixture.userReportedTest | Add-Member NoteProperty displayVersion '1.0'
        $Fixture.userReportedTest | Add-Member NoteProperty valueName 'DisplayVersion'
        $Fixture.userReportedTest | Add-Member NoteProperty detectionMethod 'registry'
        $Fixture.detection.registryPath = 'HKLM:\Example'
        $Fixture.detection.expectedVersion = '1.0'
        Assert-True (Test-ManualDetectionBaseline $Fixture.detection $Fixture) 'reported path and version are identified as manual baseline'
        $Fixture.detection.evidence = [pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='HKLM:\Example'; source='User-confirmed manual-test baseline' }
        $ManualChecklist = @(Get-OperatorChecklist $Fixture 'Current' '1.0')
        Assert-True (@($ManualChecklist | Where-Object { $_.Property -eq 'detection.evidence' -and $_.State -eq 'Manual baseline' -and $_.Value -match 'User-confirmed manual-test baseline' }).Count -eq 1) 'manual detection retains its source in the checklist'
        $Fixture.detection.registryPath = 'HKLM:\Wrong'
        Assert-True (-not (Test-ManualDetectionBaseline $Fixture.detection $Fixture)) 'changed path cannot reuse the manual baseline'
        $ManualFixture = [pscustomobject]@{
            version='1.0'; vmVerified=$false
            userReportedTest=[pscustomobject]@{ status='user-approved-manual-baseline'; version='1.0'; installCommand='app.exe /quiet'; uninstallCommand='remove.exe /quiet'; detectionMethod='registry'; registryPath='HKLM:\Example'; valueName='DisplayVersion'; detectionValue='1.0'; displayVersion='1.0' }
            installCommand=[pscustomobject]@{ commandLine='app.exe /quiet'; evidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='/quiet'; source='manual' } }
            uninstallCommand=[pscustomobject]@{ commandLine='remove.exe /quiet'; evidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='remove.exe /quiet'; source='manual' } }
            detection=[pscustomobject]@{ method='registry'; registryPath='HKLM:\Example'; valueName='DisplayVersion'; expectedVersion='1.0'; evidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='HKLM:\Example'; source='manual' }; versionEvidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='1.0'; source='manual' } }
        }
        foreach ($Kind in @('install','uninstall','detection')) {
            Assert-True ((Get-ManualBaselineState $ManualFixture $Kind) -eq 'ManualApproved') "matching $Kind manual test is approved"
        }
        $TemplateFixture = [pscustomobject]@{
            version='1.0'
            userApprovedTemplate=[pscustomobject]@{ sourceType='user-manual-test'; testedVersion=''; installCommand='setup.exe /quiet'; uninstallCommand='remove.exe /quiet'; detectionMethod='file'; filePath='C:\app.exe' }
        }
        foreach ($Kind in @('install','uninstall','detection')) {
            Assert-True ((Get-ManualBaselineState $TemplateFixture $Kind) -eq 'TemplateApproved-Review') "supplied $Kind template is recorded without claiming current artifact verification"
        }
        $TemplateFixture.userApprovedTemplate | Add-Member NoteProperty detectionConflict $true
        Assert-True ((Get-ManualBaselineState $TemplateFixture 'detection') -eq 'TemplateApproved-Conflict') 'conflicting supplied detection is visible but not accepted'
        $TemplateFixture.userApprovedTemplate.uninstallCommand = ''
        Assert-True ((Get-ManualBaselineState $TemplateFixture 'uninstall') -eq 'NotRecorded') 'missing template field is not presented as recorded'
        Assert-True ((Get-ManualBaselineState ([pscustomobject]@{version='1.0'}) 'install') -eq 'NotRecorded') 'app without manual input remains not recorded'
        $FolderTemplate = [pscustomobject]@{
            version='9.1.1234'; installBehavior='system'
            userApprovedTemplate=[pscustomobject]@{ sourceType='user-provided'; testedVersion=''; installCommand='app-x.y.z.exe /currentuser /S'; installPlaceholder=$true; uninstallCommand='app_26.exe /S'; detectionMethod='directory'; directoryPath='%LocalAppData%\Programs\ExampleMind'; detectionScopeReview=$true; identityNote='Per-user folder is not a version check and may not be visible under SYSTEM.' }
        }
        Assert-True ((Get-ManualBaselineState $FolderTemplate 'install') -eq 'TemplateRecorded-Placeholder' -and
            (Get-ManualBaselineState $FolderTemplate 'uninstall') -eq 'TemplateRecorded' -and
            (Get-ManualBaselineState $FolderTemplate 'detection') -eq 'TemplateRecorded-ScopeReview') 'directory template records placeholders and per-user scope without claiming approval or verification'
        Assert-True (@(Get-OperatorChecklist $FolderTemplate 'Current' '9.1.1234' | Where-Object { $_.Property -eq 'userApprovedTemplate' -and $_.Value -match '%LocalAppData%\\Programs\\ExampleMind' -and $_.Value -match 'not a version check' }).Count -eq 1) 'directory detection remains visible in checklist without conversion to file detection'
        $ApprovedTemplateCases = @(
            [pscustomobject]@{
                wingetId='Fixture.Terminal'; version='1.2.0.0'
                userApprovedTemplate=[pscustomobject]@{ approvalStatus='user-approved'; sourceType='user-approved-template'; installCommand='msiexec /i ExampleTerminal-1.3.msi /qn'; uninstallCommand='msiexec /x {PRODUCT-CODE-GUID} /qn /norestart'; uninstallProductCodeStatus='placeholder'; detectionMethod='registry'; registryPath='HKLM:\...\{00000000-0000-4000-8000-000000000004}'; detectionIdentityReview=$true; versionHint='1.3 (filename)' }
            },
            [pscustomobject]@{
                wingetId='Fixture.Runtime'; version='5.4.3'
                userApprovedTemplate=[pscustomobject]@{ approvalStatus='user-approved'; sourceType='user-approved-template'; installCommand='ExampleRuntime-5.4.4-amd64.exe /install /quiet'; uninstallCommand='ExampleRuntime-5.4.4-amd64.exe /uninstall /quiet'; detectionMethod='registry'; registryPath='HKLM:\SOFTWARE\...\{00000000-0000-4000-8000-000000000005}'; valueName=''; detectionValue=''; detectionIdentityReview=$true; versionHint='5.4.4 (filename)'; versionDecisionRequired=$true }
            },
            [pscustomobject]@{
                wingetId='Fixture.Media'; version='4.5.6.1'
                userApprovedTemplate=[pscustomobject]@{ approvalStatus='user-approved'; sourceType='user-approved-template'; installCommand='ExampleMedia64Setup.exe /quiet /norestart'; uninstallCommand='msiexec /x {00000000-0000-4000-8000-000000000006} /qn'; uninstallProductCodeStatus='user-supplied-identity-review'; detectionMethod='file'; detectionDirectory='%ProgramFiles%\ExampleMedia'; detectionFilename='ExampleMedia.exe'; filePath='%ProgramFiles%\ExampleMedia\ExampleMedia.exe'; detectionVersionStatus='not-specified'; pipelineDetectionSupported=$false }
            },
            [pscustomobject]@{
                wingetId='Fixture.Audio'; version='6.5.12345'
                userApprovedTemplate=[pscustomobject]@{ approvalStatus='user-approved'; sourceType='user-approved-template'; installCommand='ExampleAudioDirectSetup.exe /install /quiet /norestart'; uninstallCommand='ExampleAudioDirectSetup.exe /uninstall /quiet /norestart'; detectionMethod='file'; detectionDirectory='%ProgramFiles%\ExampleAudio\Direct6'; detectionFilename='ExampleAudio-direct.exe'; filePath='%ProgramFiles%\ExampleAudio\Direct6\ExampleAudio-direct.exe'; detectionVersionStatus='not-specified'; pipelineDetectionSupported=$false }
            }
        )
        $ExpectedTemplateStates = @(
            @('Approved-Recorded','Approved-Recorded-Placeholder','Approved-Recorded-ValueNeeded-IdentityReview'),
            @('Approved-Recorded','Approved-Recorded','Approved-Recorded-ValueNeeded-IdentityReview'),
            @('Approved-Recorded','Approved-Recorded-IdentityReview','Approved-Recorded-PipelineUnsupported-VersionUnknown'),
            @('Approved-Recorded','Approved-Recorded','Approved-Recorded-PipelineUnsupported-VersionUnknown')
        )
        for ($i=0; $i -lt $ApprovedTemplateCases.Count; $i++) {
            foreach ($j in 0..2) {
                $Kind = @('install','uninstall','detection')[$j]
                Assert-True ((Get-ManualBaselineState $ApprovedTemplateCases[$i] $Kind) -eq $ExpectedTemplateStates[$i][$j]) "$($ApprovedTemplateCases[$i].wingetId) $Kind approved template state is explicit"
            }
        }
        $ExampleRuntimeChecklist = @(Get-OperatorChecklist $ApprovedTemplateCases[1] 'UpdateAvailable' '5.4.4')
        Assert-True (@($ExampleRuntimeChecklist | Where-Object { $_.Property -eq 'userApprovedTemplate.valueName' -and $_.State -eq 'Pipeline input needed' }).Count -eq 1 -and
            @($ExampleRuntimeChecklist | Where-Object { $_.Property -eq 'userApprovedTemplate.detectionValue' -and $_.State -eq 'Pipeline input needed' }).Count -eq 1 -and
            @($ExampleRuntimeChecklist | Where-Object { $_.Property -eq 'userApprovedTemplate.version' -and $_.State -eq 'Version decision required' -and $_.Value -match 'Approved queue version: 5.4.3' }).Count -eq 1) 'ExampleRuntime records new approved key, missing observed values, and separate version decision without changing active candidate'
        $ManualFindings = @(Get-CatalogueFindings $ManualFixture)
        Assert-True (($ManualFindings -contains 'PipelineStatic:InstallQualificationRequired') -and ($ManualFindings -contains 'PipelineStatic:UninstallQualificationRequired') -and ($ManualFindings -contains 'PipelineStatic:DetectionQualificationRequired')) 'manual tests retain explicitly separate static gates'
        Assert-True (@($ManualFindings | Where-Object { $_ -match 'EvidenceMissingOrMismatch|MissingOrIncompleteCandidateEvidence' }).Count -eq 0) 'manual baseline is not mislabeled missing'
        $ManualFixture.userReportedTest | Add-Member -Force NoteProperty installCommands @('setup.exe /silent', 'msiexec.exe /i setup.msi /qn')
        $AlternativeChecklist = @(Get-OperatorChecklist $ManualFixture 'Current' '1.0' | Where-Object { $_.Property -eq 'installCommand.commandLine' })
        Assert-True ($AlternativeChecklist[0].Value -match 'setup\.exe /silent OR msiexec\.exe /i setup\.msi /qn') 'approved install alternatives remain explicit in the checklist'
        $ManualFixture.installCommand.commandLine='app.exe /different'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'install') -eq 'ReviewRequired') 'modified install command is not approved by the baseline'
        Assert-True (@(Get-OperatorChecklist $ManualFixture 'Current' '1.0' | Where-Object { $_.Property -eq 'installCommand.commandLine' -and $_.State -eq 'Manual mismatch' }).Count -eq 1) 'modified command is identified in the checklist'
        $ManualFixture.installCommand.commandLine='app.exe /quiet'
        $ManualFixture.uninstallCommand.commandLine='remove.exe /different'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'uninstall') -eq 'ReviewRequired') 'modified uninstall command is not approved'
        $ManualFixture.uninstallCommand.commandLine='remove.exe /quiet'
        foreach ($Field in @('method','registryPath','valueName','expectedVersion')) {
            $Original = $ManualFixture.detection.$Field
            $ManualFixture.detection.$Field='changed'
            Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ReviewRequired') "modified detection $Field is not approved"
            $ManualFixture.detection.$Field=$Original
        }
        $ManualFixture.userReportedTest.version='0.9'
        foreach ($Kind in @('install','uninstall','detection')) {
            Assert-True ((Get-ManualBaselineState $ManualFixture $Kind) -eq 'TemplateAvailable-IdentityReview') "historical $Kind template remains available without asserting current-version test"
        }
        Assert-True ((Get-ReusableTemplateState $ManualFixture) -eq 'Available-IdentityReview') 'historical commands remain available without asserting new-version compatibility'
        $ManualFixture.userReportedTest.version='1.0'
        $ManualFixture.userReportedTest | Add-Member NoteProperty baselineVersion '1.0'
        $ManualFixture.userReportedTest | Add-Member NoteProperty versionBinding 'confirmed'
        $ManualFixture.userReportedTest.valueName='DisplayVersion'
        $ManualFixture.userReportedTest.displayVersion=''
        $ManualFixture.userReportedTest.detectionValue=''
        $ManualFixture.detection.expectedVersion=''
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ManualApproved-ValueNeeded') 'approved registry selection does not invent an expected value'
        $ManualFixture.detection.expectedVersion='1.0'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ReviewRequired') 'an unreported detection value is not approved'
        $ManualFixture.userReportedTest.displayVersion='1.0'
        $ManualFixture.userReportedTest.detectionValue='1.0'
        $ManualFixture.userReportedTest.versionBinding='unconfirmed'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'install') -eq 'ReviewRequired') 'unknown tested version cannot be attributed to the queue version'
        $ManualFixture.userReportedTest.versionBinding='confirmed'
        $ManualFixture.userReportedTest.baselineVersion='2.0'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'uninstall') -eq 'TemplateAvailable-IdentityReview') 'baselineVersion mismatch retains a reusable historical template without claiming a current test'
        $ManualFixture.userReportedTest.baselineVersion='1.0'
        $ManualFixture.userReportedTest | Add-Member NoteProperty installerFilename 'app.exe'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'install') -eq 'ManualApproved') 'recorded installer filename matches the tested command'
        $ManualFixture.userReportedTest.installerFilename='other.exe'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'install') -eq 'ReviewRequired') 'a different tested filename invalidates the baseline'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'uninstall') -eq 'ReviewRequired' -and (Get-ManualBaselineState $ManualFixture 'detection') -eq 'ReviewRequired') 'installer identity mismatch invalidates the whole baseline'
        $ManualFixture.userReportedTest.installerFilename='app.exe'
        $ManualFixture.detection.valueName='DisplayName'
        $ManualFixture.userReportedTest.valueName='DisplayName'
        $ManualFixture.detection.expectedVersion=''
        $ManualFixture.userReportedTest.displayVersion=''
        $ManualFixture.userReportedTest.detectionValue=''
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ManualApproved-ValueNeeded') 'DisplayName test is recorded without inventing its value'
        $ManualFixture.detection.method='registry-search'
        $ManualFixture.detection.registryPath=''
        $ManualFixture.userReportedTest.detectionMethod='registry-search'
        foreach ($Field in @('searchRoot','searchPattern','searchCommand')) {
            $ManualFixture.userReportedTest | Add-Member NoteProperty $Field "test-$Field"
            $ManualFixture.detection | Add-Member NoteProperty $Field "test-$Field"
        }
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ManualApproved-ValueNeeded') 'manual registry search is reported separately from a concrete rule'
        Assert-True (@(Get-CatalogueFindings $ManualFixture) -contains 'Deployment:ConcreteDetectionRuleRequired') 'search is not treated as a deployable registry rule'
        $ManualFixture.detection.searchCommand='changed search'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ReviewRequired') 'changed search command is not approved'
        $ManualFixture.userReportedTest.detectionMethod='file'
        $ManualFixture.userReportedTest | Add-Member -Force NoteProperty detectionType 'file'
        $ManualFixture.userReportedTest | Add-Member -Force NoteProperty filePath 'C:\Program Files\Test\App.exe'
        $ManualFixture.detection = [pscustomobject]@{
            method='file'; filePath='C:\Program Files\Test\App.exe'
            evidence=[pscustomobject]@{ evidenceStatus='user-approved-manual-baseline'; value='C:\Program Files\Test\App.exe'; source='manual' }
        }
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ManualApproved') 'matching file-path detection is a manual-approved baseline'
        $ManualFileChecklist = @(Get-OperatorChecklist $ManualFixture 'Current' '1.0')
        Assert-True (@($ManualFileChecklist | Where-Object { $_.Property -eq 'detection.filePath' -and $_.State -eq 'Manual baseline' -and $_.Value -match 'C:\\Program Files\\Test\\App\.exe' }).Count -eq 1) 'file detection checklist shows the exact tested path'
        $ManualFixture.detection.filePath='C:\Program Files\Test\Other.exe'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ReviewRequired') 'a changed file detection path invalidates the baseline'
        $ManualFixture.detection.filePath='C:\Program Files\Test\App.exe'
        Assert-True (@(Get-CatalogueFindings $ManualFixture) -contains 'Detection:FileExistenceDoesNotProveVersion') 'file presence is not reported as proof of the installed version'
        Assert-True (@(Get-CatalogueFindings $ManualFixture) -contains 'Deployment:FileDetectionUnsupportedByPipeline') 'file baseline is not presented as supported by wrapper and VM validation'
        $ManualFixture.userReportedTest.versionBinding='commands-only-current-queue-version'
        $ManualFixture.userReportedTest.baselineVersion='1.0'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'ManualApproved') 'file detection can be tied to the explicit current-queue baseline'
        $ManualFixture.userReportedTest.baselineVersion='2.0'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'detection') -eq 'TemplateAvailable-IdentityReview') 'file detection remains available as a historical template when the baseline version changes'
        $ManualFixture.userReportedTest.baselineVersion='1.0'
        $ManualFixture | Add-Member -Force NoteProperty userApprovedTemplate ([pscustomobject]@{
            testedVersion=''; installCommand='setup.exe /quiet'; uninstallCommand='msiexec.exe /x {00000000-0000-4000-8000-000000000004} /qn'
            detectionMethod='registry'; registryPath='HKLM:\Example\{00000000-0000-4000-8000-000000000004}'; valueName=''; detectionValue=''
            identityNote='ProductCode is not verified against the current artifact.'
        })
        $TemplateChecklist = @(Get-OperatorChecklist $ManualFixture 'Current' '1.0')
        Assert-True ((Get-ReusableTemplateState $ManualFixture) -eq 'Available-IdentityReview' -and @($TemplateChecklist | Where-Object { $_.Property -eq 'userApprovedTemplate' -and $_.Value -match 'ProductCode is not verified' }).Count -eq 1) 'unknown-version MSI template is visible without confirming product identity'
        Assert-True (@($TemplateChecklist | Where-Object { $_.Property -eq 'userApprovedTemplate.valueName' -or $_.Property -eq 'userApprovedTemplate.detectionValue' }).Count -eq 2) 'template registry value name and observed data are identified separately'
        $ManualFixture.userApprovedTemplate.detectionMethod='file'
        $ManualFixture.userApprovedTemplate | Add-Member -Force NoteProperty filePath 'C:\Program Files\ExampleRuntime39\ExampleRuntime.exe'
        $ManualFixture.userApprovedTemplate.identityNote='ExampleRuntime39 conflicts with the 3.13 installer.'
        $ExampleRuntimeChecklist = @(Get-OperatorChecklist $ManualFixture 'Current' '1.0')
        Assert-True (@($ExampleRuntimeChecklist | Where-Object { $_.Property -eq 'userApprovedTemplate' -and $_.Value -match 'ExampleRuntime39 conflicts' }).Count -eq 1) 'ExampleRuntime version/path conflict remains visible and does not change active detection'
        $ManualFixture.userReportedTest.installerFilename='ExampleSetup.msi'
        $ManualFixture.userReportedTest.installCommand='msiexec.exe /i "C:\Test\ExampleSetup.msi" /qn /norestart'
        $ManualFixture.installCommand.commandLine=$ManualFixture.userReportedTest.installCommand
        Assert-True ((Get-ManualBaselineState $ManualFixture 'install') -eq 'ManualApproved') 'MSI baseline binds the package filename rather than msiexec.exe'
        $ManualFixture.userReportedTest.installerFilename='app.exe'
        $ManualFixture.userReportedTest.installCommand='app.exe /quiet'
        $ManualFixture | Add-Member NoteProperty downloadedArtifact ([pscustomobject]@{ version='1.0'; fileName='renamed.exe'; sha256=('A'*64); manifestSha256=('A'*64); manifestUrl='https://example.test/manifest'; scope='machine'; architecture='x86'; scopeReviewRequired=$false })
        $ManualFixture | Add-Member NoteProperty discovery ([pscustomobject]@{ selectedInstaller=[pscustomobject]@{ installerUrl='https://example.test/app.exe/download'; installerSha256=('A'*64); scope='machine'; architecture='x86' }; manifestMetadata=[pscustomobject]@{ packageVersion='1.0'; source='https://example.test/manifest' } })
        $ManualFixture.installCommand.commandLine='"renamed.exe" /quiet'
        Assert-True ((Get-ManualBaselineState $ManualFixture 'install') -eq 'ManualApproved') 'recorded hash-bound renamed installer preserves the manual baseline without checking the file'
        $ManualFixture.downloadedArtifact.sha256=('B'*64)
        Assert-True ((Get-ManualBaselineState $ManualFixture 'install') -eq 'ReviewRequired') 'renamed command without matching recorded hash is not approved'
        $ManualFixture.PSObject.Properties.Remove('userReportedTest')
        $ManualFixture.PSObject.Properties.Remove('userApprovedTemplate')
        $ManualFixture.vmVerified=$true
        $ManualFixture.installCommand | Add-Member NoteProperty vmVerified $true
        Assert-True ((Get-ManualBaselineState $ManualFixture 'install') -eq 'NotRecorded' -and (Get-RecordedVerification $ManualFixture.installCommand $ManualFixture) -eq 'RecordedPass') 'a VM-only pass never fabricates a manual baseline'
        $LongValue = '0123456789' * 12
        $Table = @(Write-ChecklistTable -Id 'Test.Report' -Items @([pscustomobject]@{ Property='detection.registryPath'; State='Missing active'; Value=$LongValue }) -Width 80 6>&1 | ForEach-Object { "$_" })
        $Fragments = @($Table | Where-Object { $_.Length -ge 57 -and $_.Substring(31,3) -eq ' | ' } | Select-Object -Skip 1 | ForEach-Object { $_.Substring(57).TrimEnd() })
        Assert-True (($Fragments -join '') -ceq $LongValue) 'wrapped console table retains every character of a long value'
        $StatusCases = @{
            'ManualApproved'='Manual baseline'
            'ManualApproved-ValueNeeded'='Manual baseline'
            'Approved-Recorded'='User approved'
            'Approved-Recorded-Placeholder'='User approved'
            'Approved-Recorded-ValueNeeded-IdentityReview'='User approved'
            'Approved-Recorded-PipelineUnsupported-VersionUnknown'='User approved'
            'TemplateAvailable-IdentityReview'='Historical'
            'TemplateApproved-Review'='Past approval'
            'TemplateRecorded-ScopeReview'='User supplied'
            'TemplateRecorded-Conflict'='User supplied'
            'ReviewRequired'='Needs review'
            'NotRecorded'='Not recorded'
            'FutureState-Unknown'='Unknown'
        }
        foreach ($Status in $StatusCases.Keys) {
            $Display = ConvertTo-ManualStatusDisplay $Status
            Assert-True ($Display.Label -ceq $StatusCases[$Status]) "plain status preserves meaning: $Status"
        }
        $Worst = ConvertTo-ManualStatusDisplay 'Approved-Recorded-ValueNeeded-IdentityReview-PipelineUnsupported-ScopeReview-VersionUnknown-Conflict-Placeholder-Review'
        foreach ($Reason in @('Version comparison: expected value not supplied.','Confirm identity against the selected artifact.',
            'Detection method is unsupported by the pipeline.','Deployment scope needs review.','Detection version is unknown.',
            'Supplied input conflicts and needs review.','A placeholder needs a confirmed value.','Input needs further review.')) {
            Assert-True (@($Worst.Actions) -contains $Reason) "condition is not lost: $Reason"
        }
        $UnknownCondition = ConvertTo-ManualStatusDisplay 'Approved-Recorded-FutureCondition'
        Assert-True ($UnknownCondition.Label -eq 'User approved' -and ($UnknownCondition.Actions -join ' ') -match 'Unrecognized condition') 'unknown qualifiers remain visible'
        $RealApps = @(
            [pscustomobject]@{ wingetId='Test.One'; version='1.0'; userApprovedTemplate=[pscustomobject]@{ approvalStatus='user-approved'; detectionMethod='registry'; registryPath='HKLM:\Example'; valueName='DisplayVersion' } },
            [pscustomobject]@{ wingetId='Test.Two'; version='1.0'; userApprovedTemplate=[pscustomobject]@{ approvalStatus='user-approved'; detectionMethod='file'; filePath='C:\Example\app.exe' } }
        )
        $DetectionRows = @($RealApps | ForEach-Object {
            $D = Get-SuppliedDetection $_
            Assert-True $D.Supplied "supplied detection is preserved for $($_.wingetId)"
            [pscustomobject]@{ WingetId=$_.wingetId; SuppliedDetectionMethod=$D.Method; SuppliedDetectionLocation=$D.Location; SuppliedDetectionValueName=$D.ValueName; SuppliedDetectionExpectedValue=$D.ExpectedValue; SuppliedDetectionComparison=$D.Comparison; SuppliedDetectionPipeline=$D.Pipeline }
        })
        $PresenceFixture = [pscustomobject]@{ version='1.0'; userApprovedTemplate=[pscustomobject]@{
            approvalStatus='user-approved'; detectionMethod='registry'; registryPath='HKLM:\Example'; valueName='DisplayVersion'; comparison='exists'
        } }
        $Presence = Get-SuppliedDetection $PresenceFixture
        Assert-True ($Presence.ComparisonState -match 'no expected value required' -and $Presence.Pipeline -match 'not supported') 'explicit presence does not demand a comparator but is not claimed to be deployable'
        $PresenceChecklist = @(Get-OperatorChecklist $PresenceFixture 'Current' '1.0')
        Assert-True (@($PresenceChecklist | Where-Object { $_.Property -eq 'userApprovedTemplate.detectionValue' -and $_.State -eq 'Optional for presence' }).Count -eq 1) 'presence comparison does not request an expected value'
        $PresenceRow = [pscustomobject]@{
            WingetId='Test.Presence'; ManualInstall='Approved-Recorded'; ManualUninstall='Approved-Recorded'
            ManualDetection='Approved-Recorded-ValueNeeded-PipelineUnsupported'; SuppliedDetectionMethod='registry'; SuppliedDetectionComparison='exists'
        }
        $PresenceOutput = @(Write-ManualStatusTable -Rows @($PresenceRow) -Width 80 6>&1) -join "`n"
        Assert-True ($PresenceOutput -notmatch 'expected value not supplied' -and $PresenceOutput -match 'unsupported') 'presence reporting retains the pipeline limitation without a false missing comparator'
        $ConflictRow = [pscustomobject]@{
            WingetId='Test.DifferentRules'; SuppliedDetectionMethod='registry'; SuppliedDetectionLocation='HKLM:\Supplied'
            DetectionMethod='registry'; DetectionRegistryPath='HKLM:\Active'; DetectionValueName='DisplayVersion'; DetectionExpectedVersion='1.0'
        }
        $ConflictOutput = @(Write-DetectionInputTiles -Rows @($ConflictRow) -Width 80 6>&1) -join "`n"
        Assert-True ($ConflictOutput -match 'HKLM:\\Supplied' -and $ConflictOutput -match 'HKLM:\\Active' -and
            $ConflictOutput -match 'differs from the supplied location') 'supplied and active paths and their conflict are visible'
        foreach ($Width in @(80,120)) {
            $Details = @(Write-DetectionInputTiles -Rows $DetectionRows -Width $Width 6>&1 | ForEach-Object { "$_" })
            Assert-True (@($Details | Where-Object { $_.Length -gt $Width }).Count -eq 0) "detection tiles fit $Width columns"
            foreach ($Row in $DetectionRows) {
                Assert-True (@($Details | Where-Object { $_ -ceq $Row.WingetId }).Count -eq 1) "$($Row.WingetId) has a detection tile at $Width columns"
                foreach ($Segment in @($Row.SuppliedDetectionLocation -split '[\\\s]+' | Where-Object { $_ })) {
                    Assert-True (($Details -join "`n").Contains($Segment)) "$($Row.WingetId) location segment is visible at $Width columns"
                }
            }
        }
        $Rows = @($RealApps | ForEach-Object {
            [pscustomobject]@{ WingetId=$_.wingetId; ManualInstall=(Get-ManualBaselineState $_ 'install'); ManualUninstall=(Get-ManualBaselineState $_ 'uninstall'); ManualDetection=(Get-ManualBaselineState $_ 'detection') }
        })
        $CsvPath = Join-Path $TestRoot 'manual-status-roundtrip.csv'
        $Rows | Export-Csv -LiteralPath $CsvPath -NoTypeInformation -Encoding UTF8
        $CsvRows = @(Import-Csv -LiteralPath $CsvPath)
        for ($i=0; $i -lt $Rows.Count; $i++) {
            foreach ($Field in @('ManualInstall','ManualUninstall','ManualDetection')) {
                Assert-True ([string]$Rows[$i].$Field -ceq [string]$CsvRows[$i].$Field) "CSV preserves $Field"
            }
        }
        foreach ($Width in @(80,120)) {
            $Lines = @(Write-ManualStatusTable -Rows $Rows -Width $Width 6>&1 | ForEach-Object { "$_" })
            Assert-True (@($Lines | Where-Object { $_.Length -gt $Width }).Count -eq 0) "manual tables fit $Width columns"
            foreach ($FixtureApp in $RealApps) {
                Assert-True (@($Lines | Where-Object { $_.StartsWith(([string]$FixtureApp.wingetId).PadRight(32) + ' ') }).Count -ge 1) "$($FixtureApp.wingetId) appears untruncated"
            }
        }
        $WorstRow = [pscustomobject]@{ WingetId='Test.AllConditions'; ManualInstall='FutureState-Unknown'; ManualUninstall='TemplateAvailable-IdentityReview'; ManualDetection='Approved-Recorded-ValueNeeded-IdentityReview-PipelineUnsupported-ScopeReview-VersionUnknown-Conflict-Placeholder-Review' }
        foreach ($Width in @(80,120)) {
            $Lines = @(Write-ManualStatusTable -Rows @($WorstRow) -Width $Width 6>&1 | ForEach-Object { "$_" })
            Assert-True (@($Lines | Where-Object Length -gt $Width).Count -eq 0) "worst-case table fits $Width columns"
            $ActionIndex = [array]::FindIndex($Lines, [Predicate[string]]{ param($Line) $Line -eq 'ACTION NEEDED' })
            $ActionText = @($Lines | Select-Object -Skip ($ActionIndex + 2) | ForEach-Object { if ($_.Length -ge 47) { $_.Substring(47) } }) -join ' '
            foreach ($Reason in @($Worst.Actions) + @('Unrecognized status. See the full value in the discovery CSV.')) {
                Assert-True ($ActionText.Contains($Reason)) "worst-case action is fully visible at width $Width`: $Reason"
            }
        }
        Assert-True ((Get-RecordedVerification ([pscustomobject]@{ vmVerified=$true }) $App) -eq 'HistoricalPass-Unconfirmed') 'section pass with false overall VM flag is historical and unconfirmed'
        Assert-True ((Get-RecordedVerification ([pscustomobject]@{ vmVerified=$false; verificationStatus='failed-in-vm' }) $App) -eq 'RecordedFail') 'recorded failure differs from unverified'
        Assert-True ((Get-RecordedVerification $null $App) -eq 'NotVerified') 'absent verification is not verified'
        $App.vmVerified = $true
        Assert-True ((Get-RecordedVerification ([pscustomobject]@{ vmVerified=$true }) $App) -eq 'RecordedPass') 'overall and section pass is labeled as recorded, not independently verified'
        $NoteUrl = Get-WingetInstallerManifestUrl -Id 'Note++.Note++' -Version '9.8.7'
        Assert-True ($NoteUrl -ceq 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/n/Note%2B%2B/Note%2B%2B/9.8.7/Note%2B%2B.Note%2B%2B.installer.yaml') 'valid plus signs are safely encoded in manifest paths'
        $VersionUrl = Get-WingetInstallerManifestUrl -Id 'Test.Package' -Version '1.0+build'
        Assert-True ($VersionUrl -match '/1\.0%2Bbuild/') 'version segments are URI-encoded independently'
        foreach ($BadId in @('Test/other.Package', 'Test\other.Package', 'Test..Package', 'Test.Package?query', 'Test.%2e%2e')) {
            $Rejected = $false
            try { [void](Get-WingetInstallerManifestUrl -Id $BadId -Version '1.0') } catch { $Rejected = $true }
            Assert-True $Rejected "unsafe identifier is rejected: $BadId"
        }
        foreach ($BadVersion in @('.', '..', '../other', '..\other')) {
            $Rejected = $false
            try { [void](Get-WingetInstallerManifestUrl -Id 'Test.Package' -Version $BadVersion) } catch { $Rejected = $true }
            Assert-True $Rejected "unsafe version path is rejected: $BadVersion"
        }
        function Invoke-WebRequest { param($Uri, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction) return [pscustomobject]@{ Content = $FixtureManifest } }
        $FixtureManifest = @'
PackageIdentifier: Note++.Note++
PackageVersion: 9.8.7
Installers:
- Architecture: x64
  Scope: machine
  InstallerType: wix
  InstallerUrl: https://mock.invalid/note.msi
  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
'@
        $NoteManifest = Get-WingetManifestMetadata -Id 'Note++.Note++' -Version '9.8.7' -Architecture 'x64' -InstallBehavior 'system'
        Assert-True ($NoteManifest.source -ceq $NoteUrl -and $NoteManifest.selectedInstaller.installerType -eq 'wix') 'Note++ manifest identity and installer selection complete successfully'
        $FixtureManifest = @'
PackageIdentifier: Fixture.Media
PackageVersion: 4.5.6.1
InstallerType: exe
Scope: machine
InstallerSwitches:
  Silent: /quiet /norestart
Installers:
- Architecture: x86
  InstallerUrl: https://mock.invalid/ExampleMediaSetup.exe
  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
  AppsAndFeaturesEntries:
  - ProductCode: '{00000000-0000-4000-8000-000000000007}'
    InstallerType: wix
- Architecture: x64
  InstallerUrl: https://mock.invalid/ExampleMedia64Setup.exe
  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
  AppsAndFeaturesEntries:
  - ProductCode: '{00000000-0000-4000-8000-000000000008}'
    InstallerType: wix
'@
        $ExampleMedia = Get-WingetManifestMetadata -Id 'Fixture.Media' -Version '4.5.6.1' -Architecture 'x64' -InstallBehavior 'system' -PreferredInstallerName 'ExampleMedia64Setup.exe'
        Assert-True ($ExampleMedia.parserVersion -eq 3 -and $ExampleMedia.selectedInstaller.installerType -eq 'exe' -and
            $ExampleMedia.selectedInstaller.architecture -eq 'x64' -and $ExampleMedia.selectedInstaller.scope -eq 'machine' -and
            $ExampleMedia.selectedInstaller.installerSha256 -eq 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' -and
            $ExampleMedia.selectedInstaller.silentSwitch -eq '/quiet /norestart') 'nested installed-product Wix type cannot override the inherited EXE installer or its root switches'
        Assert-True ($ExampleMedia.selectedInstaller.productCode -eq '' -and $ExampleMedia.selectedInstaller.entries[0].ProductCode -eq '{00000000-0000-4000-8000-000000000008}') 'nested product metadata is not misattributed to the installer-level field'
        $ExampleMediaWrongArch = Get-WingetManifestMetadata -Id 'Fixture.Media' -Version '4.5.6.1' -Architecture 'arm64' -InstallBehavior 'system' -PreferredInstallerName 'ExampleMedia64Setup.exe'
        Assert-True ($null -eq $ExampleMediaWrongArch.selectedInstaller) 'a matching filename does not bypass architecture compatibility'
        $FixtureManifest = @'
PackageIdentifier: Test.Mapping
PackageVersion: 5.4.3
InstallerType: burn
Installers:
- Architecture: x64
  Scope: machine
  InstallerUrl: https://mock.invalid/ExampleRuntime.exe
  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
  ProductCode: '{00000000-0000-4000-8000-000000000009}'
  AppsAndFeaturesEntries:
  - DisplayVersion: 5.4.3000.0
'@
        $Mapped = Get-WingetManifestMetadata -Id 'Test.Mapping' -Version '5.4.3' -Architecture 'x64' -InstallBehavior 'system'
        Assert-True ($Mapped.detectionCandidate.versionMapping.approvedVersion -eq '5.4.3' -and
            $Mapped.detectionCandidate.versionMapping.registryVersion -eq '5.4.3000.0' -and
            $Mapped.detectionCandidate.versionMapping.source -eq $Mapped.source) 'manifest-sourced display versions produce an explicit candidate mapping'
        $FixtureManifest = @'
PackageIdentifier: Test.Fallback
PackageVersion: 1.0
Installers:
- Architecture: x86
  Scope: user
  InstallerType: inno
  InstallerUrl: https://mock.invalid/inno.exe
  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
- Architecture: x86
  Scope: machine
  InstallerType: inno
  InstallerUrl: https://mock.invalid/inno.exe
  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
- Architecture: x86
  Scope: machine
  InstallerType: wix
  InstallerUrl: https://mock.invalid/installer.msi
  InstallerSha256: BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
'@
        $Selected = Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'system' -PreferredInstallerHash ('A' * 64)
        Assert-True ($Selected.selectedInstaller.architecture -eq 'x86' -and $Selected.selectedInstaller.scope -eq 'machine' -and $Selected.selectedInstaller.installerType -eq 'inno') 'matching prior artifact selects x86 machine payload on x64'
        Assert-True ($Selected.selectionReason -match 'Compatible x86') 'fallback is recorded transparently'
        $Ambiguous = Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'system'
        Assert-True ($null -eq $Ambiguous.selectedInstaller) 'different machine payloads without a matching prior artifact remain ambiguous'
        $ManualChoice = Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'system' -PreferredInstallerName 'inno.exe'
        Assert-True ($ManualChoice.selectedInstaller.installerType -eq 'inno' -and $ManualChoice.selectedInstaller.scope -eq 'machine') 'manual filename selects only the compatible machine manifest candidate'
        Assert-True ($ManualChoice.selectionReason -match 'not yet verified') 'manual filename match is not a hash verification'
        $MsiChoice = Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'system' -PreferredInstallerName 'installer.msi'
        Assert-True ($MsiChoice.selectedInstaller.installerType -eq 'wix' -and $MsiChoice.selectedInstaller.scope -eq 'machine') 'an exact approved MSI filename can select a compatible manifest candidate without verifying bytes'
        $MissingChoice = Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'system' -PreferredInstallerName 'different.exe'
        Assert-True ($null -eq $MissingChoice.selectedInstaller) 'an unavailable approved filename does not fall back to another payload'
        $UnsafeChoice = $false
        try { [void](Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'system' -PreferredInstallerName '..\inno.exe') } catch { $UnsafeChoice = $true }
        Assert-True $UnsafeChoice 'manual filename selection rejects path traversal'
        $FixtureManifest += @'

- Architecture: x64
  Scope: machine
  InstallerType: inno
  InstallerUrl: https://mock.invalid/native.exe
  InstallerSha256: CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC
'@
        $Native = Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'system' -PreferredInstallerHash ('A' * 64)
        Assert-True ($Native.selectedInstaller.architecture -eq 'x64') 'native architecture takes precedence over a prior x86 artifact'
        $PreferredX86 = Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'system' -PreferredInstallerName 'inno.exe'
        Assert-True ($null -eq $PreferredX86.selectedInstaller) 'an approved x86 filename does not bypass an available x64 installer or silently change the filename'
        Assert-True (-not (Test-CompatibleInstallerArchitecture 'x86' 'x64')) 'x64 installer is not selected for an x86 target'
        Assert-True (-not (Test-CompatibleInstallerArchitecture 'x64' 'arm64')) 'ARM64 installer is not selected for an x64 target'
        $WrongScope = Get-WingetManifestMetadata -Id 'Test.Fallback' -Version '1.0' -Architecture 'x64' -InstallBehavior 'user'
        Assert-True ($WrongScope.selectedInstaller.scope -eq 'user') 'fallback preserves the requested user scope'
        $FixtureManifest = @'
PackageIdentifier: Test.Scope
PackageVersion: 1.0
Installers:
- Architecture: x64
  Scope: user
  InstallerUrl: https://mock.invalid/user.exe
  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
'@
        $UserOnly = Get-WingetManifestMetadata -Id 'Test.Scope' -Version '1.0' -InstallBehavior 'system'
        Assert-True ($UserOnly.selectedInstaller.scope -eq 'user' -and $UserOnly.selectionReason -match 'needs review') 'a user-only installer is available for preparation with a scope review'
        $FixtureManifest += @'

- Architecture: x86
  Scope: machine
  InstallerUrl: https://mock.invalid/x86.exe
  InstallerSha256: BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
- Architecture: x64
  Scope: machine
  InstallerUrl: https://mock.invalid/x64.exe
  InstallerSha256: CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC
- Architecture: arm64
  Scope: machine
  InstallerUrl: https://mock.invalid/arm.exe
  InstallerSha256: DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD
'@
        $Inferred = Get-WingetManifestMetadata -Id 'Test.Scope' -Version '1.0' -InstallBehavior 'system' -PreferredInstallerHash ('A' * 64)
        Assert-True ($Inferred.selectedInstaller.architecture -eq 'x64' -and $Inferred.selectedInstaller.scope -eq 'machine') 'same-version user installer hash selects the machine variant of the same architecture'
        Assert-True ($Inferred.architectureBasis -match 'recorded same-version installer hash') 'inferred architecture records its evidence'
        $NoHint = Get-WingetManifestMetadata -Id 'Test.Scope' -Version '1.0' -InstallBehavior 'system'
        Assert-True ($null -eq $NoHint.selectedInstaller) 'different architecture choices without target evidence are not guessed'
        $FixtureManifest = $FixtureManifest.Replace(('D' * 64), ('A' * 64))
        $AmbiguousHash = Get-WingetManifestMetadata -Id 'Test.Scope' -Version '1.0' -InstallBehavior 'system' -PreferredInstallerHash ('A' * 64)
        Assert-True ($null -eq $AmbiguousHash.selectedInstaller -and -not $AmbiguousHash.selectionArchitecture) 'a hash shared by different architectures does not establish a target architecture'
        function winget.exe {
            $Arguments = @($args)
            $Arch = $Arguments[[Array]::IndexOf($Arguments, '--architecture') + 1]
            if ($Arch -eq 'x64') { $global:LASTEXITCODE = 1; return 'No x64 installer' }
            $global:LASTEXITCODE = 0
            return "Found Mock Fallback [Test.Fallback]`nVersion: 1.0`nPublisher: Mock Vendor"
        }
        $Info = Get-WingetInfo -Id 'Test.Fallback' -Architecture 'x64'
        Assert-True ($Info.Version -eq '1.0') 'WinGet discovery retries x86 when x64 show fails'
    }

    Write-Output 'PASS: static manifest evidence capture, architecture selection, and fail-closed ambiguity handling.'
} finally {
    Remove-Item Function:\winget.exe -ErrorAction SilentlyContinue
    Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable MockWingetCalls -Scope Global -ErrorAction SilentlyContinue
}
