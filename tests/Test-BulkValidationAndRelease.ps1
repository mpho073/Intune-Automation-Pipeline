$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

$OriginalLocation = (Get-Location).Path
$TestRoot = Join-Path ([IO.Path]::GetTempPath()) ('BulkPipelineTests-' + [guid]::NewGuid().ToString('N'))
$Scripts = Join-Path $TestRoot 'scripts'
$Config = Join-Path $TestRoot 'config'
$Packages = Join-Path $TestRoot 'psadt-packages'
$Build = Join-Path $TestRoot 'build'
$Tools = Join-Path $TestRoot 'tools'
$QueuePath = Join-Path $Config 'apps-queue.json'
New-Item -ItemType Directory -Path $Scripts, $Config, $Packages, $Build, $Tools -Force | Out-Null
foreach ($Name in @('Invoke-LocalVMValidation.ps1','New-IntuneWinPackage.ps1','Get-PipelineStatus.ps1','OnboardingCompatibility.ps1','QueueContract.ps1','PackageContentHash.ps1','WrapperFreshness.ps1','SystemValidationEvidence.ps1')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "..\scripts\$Name") -Destination $Scripts
}
. (Join-Path $Scripts 'PackageContentHash.ps1')
. (Join-Path $Scripts 'WrapperFreshness.ps1')
. (Join-Path $Scripts 'QueueContract.ps1')
$MappedApp = [pscustomobject]@{
    wingetId = 'Fixture.ExampleVault'; version = '8.12.0'; folderName = 'ExampleVault-8.12.0'; installBehavior = 'system'
    detection = [pscustomobject]@{
        method = 'registry'; valueName = 'DisplayVersion'; expectedVersion = '8.12'
        versionMapping = [pscustomobject]@{ approvedVersion = '8.12.0'; registryVersion = '8.12' }
    }
}
Assert-True (@(Get-AppVersionConsistencyIssues $MappedApp).Count -eq 0) 'the exact ExampleVault version mapping binds to the approved version'
$MappedApp.detection.versionMapping.registryVersion = '8.13'
Assert-True ((@(Get-AppVersionConsistencyIssues $MappedApp) -join ' ') -match 'versionMapping must bind') 'a conflicting registry version mapping is rejected'
$MappedApp.detection.versionMapping.registryVersion = '8.12'
$MappedApp.detection.versionMapping.approvedVersion = '8.13.0'
Assert-True ((@(Get-AppVersionConsistencyIssues $MappedApp) -join ' ') -match 'versionMapping must bind') 'a mapping for another approved version is rejected'
$MappedApp.detection.versionMapping = $null
Assert-True ((@(Get-AppVersionConsistencyIssues $MappedApp) -join ' ') -match 'without versionMapping') 'a mismatched registry version still requires a mapping'
$Tokens = $null
$Errors = $null
$Ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $Scripts 'New-IntuneWinPackage.ps1'), [ref]$Tokens, [ref]$Errors)
if ($Errors.Count) { throw 'Phase 5 has syntax errors.' }
$Function = $Ast.Find({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'Get-IntuneRegistryDetection' }, $true)
if ($null -eq $Function) { throw 'Missing Intune registry rule conversion.' }
. ([scriptblock]::Create($Function.Extent.Text))
$Rule32 = [pscustomobject]@{
    method='registry'; registryPath='HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\FixtureProduct_is1'
    valueName='DisplayVersion'; expectedVersion='8.12'; check32BitOn64System=$true
}
$IntuneRule = Get-IntuneRegistryDetection $Rule32
Assert-True ($IntuneRule.KeyPath -ceq 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\FixtureProduct_is1' -and
    $IntuneRule.Check32BitOn64System -eq $true -and $IntuneRule.ValueName -eq 'DisplayVersion' -and
    $IntuneRule.DetectionMethod -eq 'Version comparison' -and $IntuneRule.Operator -eq 'Equals' -and
    $IntuneRule.ExpectedValue -ceq '8.12') 'Intune uses the logical key and 32-bit view without double redirection'
$Rule32.check32BitOn64System = $false
$Rejected = $false
try { Get-IntuneRegistryDetection $Rule32 | Out-Null } catch { $Rejected = $_.Exception.Message -match 'conflict' }
Assert-True $Rejected 'a conflicting explicit registry-view flag fails closed'
$Rule64 = [pscustomobject]@{ method='registry'; registryPath='HKLM:\SOFTWARE\Fixture'; valueName='DisplayName'; expectedVersion='Fixture 1.0' }
$Intune64 = Get-IntuneRegistryDetection $Rule64
Assert-True ($Intune64.KeyPath -ceq 'HKEY_LOCAL_MACHINE\SOFTWARE\Fixture' -and -not $Intune64.Check32BitOn64System -and
    $Intune64.DetectionMethod -eq 'String comparison') 'native-view and string detection remain distinct'
$Rule64 | Add-Member NoteProperty check32BitOn64System $true
$Rejected = $false
try { Get-IntuneRegistryDetection $Rule64 | Out-Null } catch { $Rejected = $_.Exception.Message -match 'conflict' }
Assert-True $Rejected 'a 32-bit flag on a path Phase 4 reads as 64-bit is rejected'
$ExampleRuntimeRule = [pscustomobject]@{
    method='registry'; registryPath='HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{00000000-0000-4000-8000-000000000001}'
    valueName='DisplayVersion'; expectedVersion='5.4.3000.0'; check32BitOn64System=$false
}
$IntuneExampleRuntime = Get-IntuneRegistryDetection $ExampleRuntimeRule
Assert-True ($IntuneExampleRuntime.KeyPath -ceq 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{00000000-0000-4000-8000-000000000001}' -and
    -not $IntuneExampleRuntime.Check32BitOn64System -and $IntuneExampleRuntime.ValueName -ceq 'DisplayVersion' -and
    $IntuneExampleRuntime.DetectionMethod -eq 'Version comparison' -and $IntuneExampleRuntime.Operator -eq 'Equals' -and
    $IntuneExampleRuntime.ExpectedValue -ceq '5.4.3000.0') 'ExampleRuntime component generates the same 64-bit Intune version rule as Phase 4'

function New-Fixture([string]$Name, [bool]$Verified) {
    $Folder = "$Name-1.0"
    $Dir = Join-Path $Packages $Folder
    New-Item -ItemType Directory -Path (Join-Path $Dir 'Files') -Force | Out-Null
    $ScriptFile = Join-Path $Dir 'Invoke-AppDeployToolkit.ps1'
    $InstallerFile = Join-Path $Dir 'Files\fixture.exe'
    [IO.File]::WriteAllText($ScriptFile, 'fixture wrapper')
    [IO.File]::WriteAllText((Join-Path $Dir 'Invoke-AppDeployToolkit.exe'), 'fixture executable; never run')
    [IO.File]::WriteAllText($InstallerFile, 'fixture installer; never run')
    $Hash = (Get-FileHash -LiteralPath $InstallerFile -Algorithm SHA256).Hash
    $Evidence = [PSCustomObject]@{
        sourceType = 'vendor-documentation'; source = 'https://example.invalid/fixture'
        field = 'fixture'; value = '/S'; staticVerified = $true; evidenceStatus = 'candidate'
        confidence = 0.9; confidenceRationale = 'Fixture source.'
    }
    $Detection = [PSCustomObject]@{ method = 'registry'; registryPath = 'HKLM:\Software\Fixture'; valueName = 'DisplayVersion'; expectedVersion = '1.0'; evidence = $Evidence; versionEvidence = $Evidence }
    $App = [PSCustomObject]@{
        wingetId = "Fixture.$Name"; name = $Name; vendor = 'Fixture'; folderName = $Folder; version = '1.0'
        installBehavior = 'system'; allowAvailableUninstall = $false; deviceRestartBehavior = 'suppress'; vmVerified = $Verified
        psadtPackage = [PSCustomObject]@{ buildFingerprint = "$Name-fingerprint"; entryPoint = 'Invoke-AppDeployToolkit.ps1' }
        downloadedArtifact = [PSCustomObject]@{ sha256 = $Hash; scope = 'machine' }
        installCommand = [PSCustomObject]@{ evidence = $Evidence; commandLine = 'fixture.exe /S' }
        uninstallCommand = [PSCustomObject]@{ evidence = $Evidence; commandLine = 'uninstall.exe /S' }
        detection = $Detection
    }
    $Manifest = [PSCustomObject]@{
        folderName = $Folder; version = '1.0'; buildFingerprint = "$Name-fingerprint"; entryPoint = 'Invoke-AppDeployToolkit.ps1'
        installerName = 'fixture.exe'; installerSha256 = $Hash; scriptSha256 = (Get-FileHash -LiteralPath $ScriptFile -Algorithm SHA256).Hash
        packageContentSha256 = (Get-PackageContentHash -Directory $Dir); packageContentHashAlgorithm = 'sha256-ordinal-path-v1'
        installCommandEvidence = $Evidence; uninstallCommandEvidence = $Evidence; detectionCandidate = $Detection
        validationInputs = [PSCustomObject]@{
            installCommandLine = 'fixture.exe /S'; uninstallCommandLine = 'uninstall.exe /S'; uninstallMode = $null
            productCodes = @(); psadt = $null; productCode = $null; versionMapping = $null
        }
    }
    $Manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $Dir 'psadt-package.json') -Encoding UTF8
    if ($Verified) {
        foreach ($Section in @($App.installCommand, $App.uninstallCommand, $App.detection)) {
            $Section | Add-Member NoteProperty vmVerified $true
        }
        $App | Add-Member NoteProperty verifiedInstallExitCode 0
        $App | Add-Member NoteProperty verifiedUninstallExitCode 0
        $App | Add-Member NoteProperty systemValidation ([pscustomobject]@{
            schemaVersion = 1; passed = $true; installPassed = $true; detectionPassed = $true; uninstallPassed = $true; cleanupPassed = $true
            wingetId = $App.wingetId; approvedVersion = $App.version; folderName = $Folder
            installerSha256 = $Hash; packageContentSha256 = (Get-PackageContentHash -Directory $Dir -IncludeManifest)
            packageHashAlgorithm = 'sha256-ordinal-path-v1-with-manifest'
            guestHashBeforeInstall = (Get-PackageContentHash -Directory $Dir -IncludeManifest)
            guestHashAfterInstall = (Get-PackageContentHash -Directory $Dir -IncludeManifest)
            guestHashAfterUninstall = (Get-PackageContentHash -Directory $Dir -IncludeManifest)
            hostHashAfterValidation = (Get-PackageContentHash -Directory $Dir -IncludeManifest)
            installSid = 'S-1-5-18'; installProcessSid = 'S-1-5-18'; detectionSid = 'S-1-5-18'
            uninstallSid = 'S-1-5-18'; uninstallProcessSid = 'S-1-5-18'; cleanupSid = 'S-1-5-18'
            installAccount = 'SYSTEM'; detectionAccount = 'SYSTEM'; uninstallAccount = 'SYSTEM'; cleanupAccount = 'SYSTEM'
            installExitCode = 0; uninstallExitCode = 0; detectionValueName = 'DisplayVersion'; detectionExpectedValue = '1.0'; detectedValue = '1.0'
        })
    }
    return $App
}

function Get-VM { param($Name) return [PSCustomObject]@{ Name = $Name; State = 'Off' } }
function Get-VMCheckpoint { param($VMName, $Name) return [PSCustomObject]@{ Name = $Name; Id = 'fixture-id'; CreationTime = Get-Date } }
function Stop-VM { param($Name, [switch]$TurnOff, [switch]$Force) }
function Restore-VMCheckpoint {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(ValueFromPipeline)]$Checkpoint)
    process { $global:BulkFixtureRestoreAttempts++; throw 'Mocked validation attempt; no VM was contacted.' }
}

try {
    $Blocked = New-Fixture 'Blocked' $true
    $Ready = New-Fixture 'Ready' $false
    $Verified = New-Fixture 'Verified' $true
    . (Join-Path $Scripts 'WrapperFreshness.ps1')
    foreach ($Status in @('ApprovedManifestUnavailable', 'DiscoveryFailed')) {
        $Verified | Add-Member -Force NoteProperty discovery ([pscustomobject]@{status=$Status})
        $BlockedBySource = $false
        try { Assert-CurrentWrapper -App $Verified -PackageDir (Join-Path $Packages $Verified.folderName) }
        catch { $BlockedBySource = $_.Exception.Message -match 'Approved source discovery' }
        Assert-True $BlockedBySource "$Status blocks even an otherwise current verified wrapper"
    }
    $Verified.PSObject.Properties.Remove('discovery')
    [IO.File]::AppendAllText((Join-Path $Packages 'Blocked-1.0\Invoke-AppDeployToolkit.ps1'), ' changed')
    $Queue = [PSCustomObject]@{ schemaVersion = 1; updatedAt = ''; apps = @($Blocked, $Ready, $Verified) }
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $Credential = [PSCredential]::new('fixture', (ConvertTo-SecureString 'fixture' -AsPlainText -Force))
    $global:BulkFixtureRestoreAttempts = 0
    $Failure = ''
    try { & (Join-Path $Scripts 'Invoke-LocalVMValidation.ps1') -VmName 'Fixture' -CheckpointName 'Fixture' -Credential $Credential -SkipVerified -ContinueOnError 3>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 4 incomplete: 2 app') "a stale preflight and a failed attempt are both reported (actual: $Failure)"
    Assert-True ($global:BulkFixtureRestoreAttempts -eq 1) "the ready app was attempted once and the verified current app was skipped (attempts: $global:BulkFixtureRestoreAttempts)"
    $AfterVm = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json
    Assert-True (-not $AfterVm.apps[0].vmVerified -and -not $AfterVm.apps[1].vmVerified -and $AfterVm.apps[2].vmVerified) 'stale and failed apps are unverified while the skipped app retains approval'

    $Unbound = New-Fixture 'UnboundSystem' $true
    $Unbound.systemValidation.PSObject.Properties.Remove('schemaVersion')
    $Queue.apps = @($Unbound)
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $global:BulkFixtureRestoreAttempts = 0
    $Failure = ''
    try { & (Join-Path $Scripts 'Invoke-LocalVMValidation.ps1') -VmName 'Fixture' -CheckpointName 'Fixture' -Credential $Credential -SkipVerified -ContinueOnError 3>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 4 incomplete: 1 app' -and $global:BulkFixtureRestoreAttempts -eq 1) 'SkipVerified does not skip an unbound historical SYSTEM pass'
    $Queue.apps = @($Unbound)
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $StatusText = (& (Join-Path $Scripts 'Get-PipelineStatus.ps1') -QueuePath $QueuePath | Out-String -Width 400)
    Assert-True ($StatusText -match 'missing artifact binding' -and $StatusText -notmatch 'Release ready') 'status does not promote unbound SYSTEM evidence'
    [IO.File]::WriteAllText((Join-Path $Tools 'IntuneWinAppUtil.exe'), 'fixture; never run')
    $Failure = ''
    try { & (Join-Path $Scripts 'New-IntuneWinPackage.ps1') -ContinueOnError 3>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 5 incomplete: 1 app') 'Phase 5 blocks an unbound historical SYSTEM pass'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $Build $Unbound.folderName))) 'an unbound historical pass creates no release output'
    $UserScope = New-Fixture 'UserScope' $false
    $UserScope | Add-Member NoteProperty deploymentContext 'user'
    $UserScope.installBehavior = 'user'
    $UserScope.downloadedArtifact.scope = 'user'
    $Queue.apps = @($UserScope)
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $Failure = ''
    try { & (Join-Path $Scripts 'New-IntuneWinPackage.ps1') -WingetId 'Fixture.UserScope' 3>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'user-context validation is not supported') 'user-scope packaging is blocked with an actionable reason'
    $StatusText = (& (Join-Path $Scripts 'Get-PipelineStatus.ps1') -QueuePath $QueuePath | Out-String -Width 400)
    Assert-True ($StatusText -match 'User-context VM validation is not supported' -and $StatusText -notmatch 'Run Phase 4 \(user session\)') 'status reports user-scope validation limitation accurately'

    $Stale = New-Fixture 'StaleRelease' $true
    [IO.File]::AppendAllText((Join-Path $Packages 'StaleRelease-1.0\Invoke-AppDeployToolkit.ps1'), ' changed')
    $Unverified = New-Fixture 'UnverifiedRelease' $false
    $ReadyRelease = New-Fixture 'ReadyRelease' $true
    $ReadyDir = Join-Path $Packages $ReadyRelease.folderName
    $ReadyManifest = Get-Content -LiteralPath (Join-Path $ReadyDir 'psadt-package.json') -Raw | ConvertFrom-Json
    $OutDir = Join-Path $Build $ReadyRelease.folderName
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $Built = Join-Path $OutDir "$($ReadyRelease.folderName).intunewin"
    [IO.File]::WriteAllText($Built, 'previous fixture package')
    (Get-Item -LiteralPath $Built).LastWriteTime = (Get-Date).AddSeconds(2)
    $ReadyRelease | Add-Member -NotePropertyName intuneWinPackage -NotePropertyValue ([PSCustomObject]@{
        sha256 = (Get-FileHash -LiteralPath $Built -Algorithm SHA256).Hash
        wrapperContentSha256 = $ReadyManifest.packageContentSha256
    })
    [IO.File]::WriteAllText((Join-Path $Tools 'IntuneWinAppUtil.exe'), 'fixture; never run')
    $Queue.apps = @($Stale, $Unverified, $ReadyRelease)
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $Failure = ''
    try { & (Join-Path $Scripts 'New-IntuneWinPackage.ps1') -ContinueOnError 3>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 5 incomplete: 2 app') 'release reports stale and unverified apps after processing others'
    $AfterRelease = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json
    Assert-True ($null -ne $AfterRelease.apps[2].intuneWinPackage.PSObject.Properties['recordedAt']) 'the current verified package is reused'
    Assert-True ($null -eq $AfterRelease.apps[0].PSObject.Properties['intuneWinPackage'] -and $null -eq $AfterRelease.apps[1].PSObject.Properties['intuneWinPackage']) 'blocked apps do not receive release metadata'
    $ReleaseOutput = & (Join-Path $Scripts 'New-IntuneWinPackage.ps1') -WingetId 'Fixture.ReadyRelease' *>&1 | Out-String -Width 4096
    Assert-True ($ReleaseOutput -match 'Manual Intune registry detection for ReadyRelease-1\.0 \(not uploaded\)' -and
        $ReleaseOutput -match 'HKEY_LOCAL_MACHINE\\Software\\Fixture' -and $ReleaseOutput -match 'ExpectedValue\s*:\s*1\.0' -and
        $ReleaseOutput -match 'Check32BitOn64System\s*:\s*False') 'successful release prints complete manual detection guidance'
    $ReadyRelease.detection.registryPath = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\FixtureProduct_is1'
    $ReadyRelease.detection | Add-Member NoteProperty check32BitOn64System $true
    $ReadyManifest.detectionCandidate.registryPath = $ReadyRelease.detection.registryPath
    $ReadyManifest.detectionCandidate | Add-Member NoteProperty check32BitOn64System $true
    $ReadyManifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $ReadyDir 'psadt-package.json') -Encoding UTF8
    $Hash32 = Get-PackageContentHash -Directory $ReadyDir -IncludeManifest
    foreach ($Field in @('packageContentSha256','guestHashBeforeInstall','guestHashAfterInstall','guestHashAfterUninstall','hostHashAfterValidation')) {
        $ReadyRelease.systemValidation.$Field = $Hash32
    }
    $Queue.apps = @($ReadyRelease)
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $Release32Output = & (Join-Path $Scripts 'New-IntuneWinPackage.ps1') -WingetId 'Fixture.ReadyRelease' *>&1 | Out-String -Width 4096
    Assert-True ($Release32Output -match 'HKEY_LOCAL_MACHINE\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\FixtureProduct_is1' -and
        $Release32Output -match 'Check32BitOn64System\s*:\s*True' -and $Release32Output -notmatch 'WOW6432Node') 'verified 32-bit release prints the logical path and 32-bit selection, without double redirection'
    $Queue.apps = @($Stale, $Unverified, $ReadyRelease)
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $Failure = ''
    try { & (Join-Path $Scripts 'New-IntuneWinPackage.ps1') -WingetId @('Fixture.StaleRelease', 'Fixture.ReadyRelease') -ContinueOnError 3>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 5 incomplete: 1 app') 'Phase 5 filters multiple selected IDs instead of including other apps'

    $Unavailable = New-Fixture 'UnavailableSource' $true
    $Unavailable | Add-Member NoteProperty discovery ([pscustomobject]@{ status='ApprovedManifestUnavailable' })
    $Queue.apps = @($Unavailable)
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $global:BulkFixtureRestoreAttempts = 0
    $Failure = ''
    try { & (Join-Path $Scripts 'Invoke-LocalVMValidation.ps1') -VmName 'Fixture' -CheckpointName 'Fixture' -Credential $Credential -SkipVerified -ContinueOnError 3>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 4 incomplete: 1 app' -and $global:BulkFixtureRestoreAttempts -eq 0) 'Phase 4 blocks unavailable discovery before VM restore even with a formerly verified wrapper'
    $Queue = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json
    $Queue.apps[0].vmVerified = $true
    $Queue | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $Failure = ''
    try { & (Join-Path $Scripts 'New-IntuneWinPackage.ps1') -ContinueOnError 3>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 5 incomplete: 1 app') 'Phase 5 blocks unavailable discovery even with a formerly verified wrapper'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $Build $Unavailable.folderName))) 'no release output is produced for unavailable source'
    Write-Output 'PASS: Phase 4 and Phase 5 continue per app without promoting blocked or stale packages.'
} finally {
    Set-Location -LiteralPath $OriginalLocation
    Remove-Variable -Name BulkFixtureRestoreAttempts -Scope Global -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}
