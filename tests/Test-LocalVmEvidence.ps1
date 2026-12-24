$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

$ScriptPath = Join-Path $PSScriptRoot '..\scripts\Invoke-LocalVMValidation.ps1'
. (Join-Path $PSScriptRoot '..\scripts\OnboardingCompatibility.ps1')
. (Join-Path $PSScriptRoot '..\scripts\PackageContentHash.ps1')
. (Join-Path $PSScriptRoot '..\scripts\WrapperFreshness.ps1')
$Tokens = $null
$Errors = $null
$Ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$Tokens, [ref]$Errors)
if ($Errors.Count -gt 0) { throw 'Phase 4 script has syntax errors.' }
foreach ($Name in @('Test-VersionEquivalent', 'Test-DetectedVersionMatchesApproved', 'Test-OnboardingEvidence', 'Get-ValidationOutcome', 'Write-ValidationProgress', 'Receive-VmValidationJob', 'Resolve-ValidationCheckpoint', 'Restore-CleanVmBaseline', 'Assert-SystemStageResult', 'Assert-VmReadyForRestore')) {
    $Function = $Ast.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name
    }, $true)
    if ($null -eq $Function) { throw "Missing Phase 4 function: $Name" }
    . ([scriptblock]::Create($Function.Extent.Text))
}

$SystemIdentity = [pscustomobject]@{ name = 'NT AUTHORITY\SYSTEM'; sid = 'S-1-5-18' }
$SystemStage = [pscustomobject]@{ CommandIdentity = $SystemIdentity; CheckIdentity = $SystemIdentity; ProcessSid = 'S-1-5-18' }
Assert-SystemStageResult -Result $SystemStage -Stage 'Install'
foreach ($Field in @('CommandIdentity', 'CheckIdentity', 'ProcessSid')) {
    $Bad = [pscustomobject]@{ CommandIdentity = $SystemIdentity; CheckIdentity = $SystemIdentity; ProcessSid = 'S-1-5-18' }
    if ($Field -eq 'ProcessSid') { $Bad.ProcessSid = 'S-1-5-21-1' }
    else { $Bad.$Field = [pscustomobject]@{ name = 'VM\Admin'; sid = 'S-1-5-21-1' } }
    $Rejected = $false
    try { Assert-SystemStageResult -Result $Bad -Stage 'Install' } catch { $Rejected = $true }
    Assert-True $Rejected "$Field must be independently verified as SYSTEM"
}
$Evidence = [PSCustomObject]@{
    sourceType = 'secondary-source'
    source = 'https://vendor.invalid/source'
    field = 'documented candidate'
    value = '/S'
    staticVerified = $true
    evidenceStatus = 'candidate'
    confidence = 0.70
    confidenceRationale = 'Vendor source supports the candidate; behavior remains untested.'
}
Assert-True (Test-OnboardingEvidence $Evidence) 'Phase 4 accepts threshold-qualified source candidates'
$Evidence.sourceType = 'installer-framework-documentation'
Assert-True (Test-OnboardingEvidence $Evidence) 'Phase 4 accepts framework documentation used in Phase 3'
foreach ($Confidence in @(0.69, 1.01, 'NaN', 'Infinity', 'invalid')) {
    $Evidence.confidence = $Confidence
    Assert-True (-not (Test-OnboardingEvidence $Evidence)) "invalid confidence $Confidence is blocked"
}
$Evidence.confidence = 0.95
$Evidence.confidenceRationale = ''
Assert-True (-not (Test-OnboardingEvidence $Evidence)) 'a confidence rationale is required'
$Evidence.confidenceRationale = 'Supported by source.'
$Evidence.evidenceStatus = 'verified-in-vm'
Assert-True (-not (Test-OnboardingEvidence $Evidence)) 'static candidate status is required'

$Install = [PSCustomObject]@{ ExitCode = 0; RegPresent = $false }
$Uninstall = [PSCustomObject]@{ ExitCode = 0; RegPresentAfterUnin = $false }
$Outcome = Get-ValidationOutcome -InstallResult $Install -UninstallResult $Uninstall -VersionMatches $false
Assert-True (-not $Outcome.InstallOk -and -not $Outcome.UninstallOk -and -not $Outcome.CleanRemoval -and -not $Outcome.Passed) 'absence after a failed install is not a verified uninstall'
$Install.RegPresent = $true
$Outcome = Get-ValidationOutcome -InstallResult $Install -UninstallResult $Uninstall -VersionMatches $true
Assert-True ($Outcome.InstallOk -and $Outcome.UninstallOk -and $Outcome.CleanRemoval -and $Outcome.Passed) 'successful install, detection, and removal pass'
$Uninstall.RegPresentAfterUnin = $true
$Outcome = Get-ValidationOutcome -InstallResult $Install -UninstallResult $Uninstall -VersionMatches $true
Assert-True ($Outcome.InstallOk -and -not $Outcome.UninstallOk -and -not $Outcome.Passed) 'remaining detection prevents uninstall verification'
Assert-True (Test-DetectedVersionMatchesApproved -Actual 'WinSCP 6.5.6' -Approved '6.5.6' -ExpectedDetection 'WinSCP 6.5.6' -ValueName 'DisplayName' -Mapping $null) 'an exact versioned display name can verify runtime detection'
Assert-True (-not (Test-DetectedVersionMatchesApproved -Actual 'WinSCP 6.5.60' -Approved '6.5.6' -ExpectedDetection 'WinSCP 6.5.60' -ValueName 'DisplayName' -Mapping $null)) 'a longer version does not match the approved version'
Assert-True (-not (Test-DetectedVersionMatchesApproved -Actual 'Other 6.5.6' -Approved '6.5.6' -ExpectedDetection 'WinSCP 6.5.6' -ValueName 'DisplayName' -Mapping $null)) 'the runtime display name must match the sourced candidate exactly'
Assert-True (Test-DetectedVersionMatchesApproved -Actual '2.62' -Approved '2.62.0' -ExpectedDetection '2.62' -ValueName 'DisplayVersion' -Mapping $null) 'KeePass registry version and approved package version are numerically equivalent'
Assert-True (-not (Test-DetectedVersionMatchesApproved -Actual '2.63' -Approved '2.62.0' -ExpectedDetection '2.62' -ValueName 'DisplayVersion' -Mapping $null)) 'a different KeePass registry version does not pass'

$SuccessJob = Start-Job -ScriptBlock { [pscustomobject]@{ ExitCode = 0 } }
$JobResult = Receive-VmValidationJob -Job $SuccessJob -TimeoutSeconds 30 -Stage 'Install'
Assert-True ($JobResult.ExitCode -eq 0) 'a completed guest job returns its result'
$SlowJob = Start-Job -ScriptBlock { Start-Sleep -Seconds 30 }
$TimedOut = $false
try { Receive-VmValidationJob -Job $SlowJob -TimeoutSeconds 1 -Stage 'Install' | Out-Null }
catch { $TimedOut = $_.Exception.Message -match 'Install guest command timed out.*process launch' }
Assert-True $TimedOut 'a hung guest command is stopped and reported even before its process timeout begins'
$FailedJob = Start-Job -ScriptBlock { throw 'guest fixture failure' }
$Failed = $false
try { Receive-VmValidationJob -Job $FailedJob -TimeoutSeconds 30 -Stage 'Install' | Out-Null }
catch { $Failed = $_.Exception.Message -match 'guest fixture failure|ended in state' }
Assert-True $Failed 'a failed guest command cannot return a successful result'

# All Hyper-V commands are mocked; no VM is contacted.
$global:VmCalls = [System.Collections.Generic.List[string]]::new()
function Get-VMCheckpoint { param($VMName, $Name)
    [pscustomobject]@{ Name = $Name; Id = 'older'; CreationTime = (Get-Date).AddDays(-1) }
    [pscustomobject]@{ Name = $Name; Id = 'newest'; CreationTime = Get-Date } }
function Get-VM { param($Name) [pscustomobject]@{ State = $global:VmState } }
function Stop-VM { param($Name, [switch]$TurnOff, [switch]$Force) $global:VmCalls.Add("Stop TurnOff=$TurnOff") }
function Restore-VMCheckpoint {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(ValueFromPipeline)]$Checkpoint)
    process { $global:VmCalls.Add("Restore $($Checkpoint.Id)") } }
function Start-VM { param($Name) $global:VmCalls.Add('Start') }
function Get-VMIntegrationService { param($VMName, $Name) [pscustomobject]@{ PrimaryStatusDescription = 'OK' } }
function Start-Sleep { param($Seconds) }
foreach ($Case in @(
        @{ State = 'Running'; Allow = $false; Expected = 'Restore older' },
        @{ State = 'Running'; Allow = $true; Expected = 'Stop TurnOff=True,Restore older' },
        @{ State = 'Off'; Allow = $true; Expected = 'Restore older,Start' })) {
    $global:VmState = $Case.State
    $global:VmCalls.Clear()
    Restore-CleanVmBaseline -TargetVm 'Fixture' -TargetCheckpoint 'Clean-Baseline' -TargetId 'older' -AllowPowerOff:$Case.Allow 3>$null 6>$null
    $Actual = $global:VmCalls -join ','
    Assert-True ($Actual -eq $Case.Expected) "restore from $($Case.State) VM (allow=$($Case.Allow)) calls: $Actual"
}
foreach ($Id in @($null, 'missing')) {
    $Message = ''
    try { Resolve-ValidationCheckpoint -TargetVm 'Fixture' -TargetCheckpoint 'Clean-Baseline' -TargetId $Id | Out-Null }
    catch { $Message = $_.Exception.Message }
    Assert-True ($Message -match '-CheckpointId older ' -and $Message -match '-CheckpointId newest ') "ambiguous or unknown checkpoint lists every ID: $Message"
}
function Open-VmDirectSession { param($TargetVm, $VmCred, $TimeoutSeconds) if ($global:InspectFails) { throw 'guest inspection failed' }; return 'fixture-session' }
function Invoke-Command { param($Session, $ScriptBlock) if ($global:ExecuteInspect) { & $ScriptBlock } else { return $global:FixtureActivity } }
function Remove-PSSession { param($Session) }
$Credential = [PSCredential]::new('fixture', (ConvertTo-SecureString 'fixture' -AsPlainText -Force))
$global:InspectFails = $false
$global:ExecuteInspect = $false
$global:VmState = 'Running'
foreach ($Case in @(
    @{ Tasks=@(); Processes=@(); MsiActive=$false; Rejected=$false },
    @{ Tasks=@('IntunePipelineValidation-uncertain'); Processes=@(); MsiActive=$false; Rejected=$true },
    @{ Tasks=@(); Processes=@([pscustomobject]@{Name='setup.exe';ProcessId=123;ExecutablePath='C:\fixture\setup.exe'}); MsiActive=$false; Rejected=$true },
    @{ Tasks=@(); Processes=@(); MsiActive=$true; Rejected=$true }
)) {
    $global:FixtureActivity = [pscustomobject]$Case
    $Rejected = $false
    try { Assert-VmReadyForRestore -TargetVm 'Fixture' -VmCred $Credential } catch { $Rejected = $true }
    Assert-True ($Rejected -eq $Case.Rejected) 'restore guard rejects tasks, installer processes and active MSI execution'
}
function Get-ScheduledTask { return $global:FixtureTasks }
function Get-CimInstance {
    param($ClassName, $Filter)
    if ($ClassName -eq 'Win32_Service') { return [pscustomobject]@{ State='Running'; ProcessId=100 } }
    return $global:FixtureProcesses
}
$global:ExecuteInspect = $true
$global:FixtureTasks = @()
$global:FixtureProcesses = @([pscustomobject]@{ Name='msiexec.exe'; ProcessId=100; ExecutablePath='C:\Windows\System32\msiexec.exe' })
Assert-VmReadyForRestore -TargetVm 'Fixture' -VmCred $Credential
$global:FixtureProcesses += [pscustomobject]@{ Name='setup.exe'; ProcessId=101; ExecutablePath='C:\Fixture\setup.exe' }
$Rejected = $false
try { Assert-VmReadyForRestore -TargetVm 'Fixture' -VmCred $Credential } catch { $Rejected = $_.Exception.Message -match 'setup.exe PID=101' }
Assert-True $Rejected 'restore guard excludes only the MSI service and identifies active setup processes'
$global:FixtureProcesses = @()
$global:FixtureTasks = @([pscustomobject]@{ TaskName='IntunePipelineValidation-uncertain' })
$Rejected = $false
try { Assert-VmReadyForRestore -TargetVm 'Fixture' -VmCred $Credential } catch { $Rejected = $_.Exception.Message -match 'IntunePipelineValidation-uncertain' }
Assert-True $Rejected 'retained validation tasks block later automatic restores'
$global:ExecuteInspect = $false
Remove-Item Function:\Get-ScheduledTask, Function:\Get-CimInstance
$global:InspectFails = $true
$Rejected = $false
try { Assert-VmReadyForRestore -TargetVm 'Fixture' -VmCred $Credential } catch { $Rejected = $true }
Assert-True $Rejected 'failed guest inspection blocks restore'
$global:VmState = 'Paused'
$Rejected = $false
try { Assert-VmReadyForRestore -TargetVm 'Fixture' -VmCred $Credential } catch { $Rejected = $true }
Assert-True $Rejected 'uninspectable paused VM blocks restore'
$global:VmState = 'Off'
Assert-VmReadyForRestore -TargetVm 'Fixture' -VmCred $Credential
Remove-Item Function:\Open-VmDirectSession, Function:\Invoke-Command, Function:\Remove-PSSession
Remove-Item Function:\Get-VMCheckpoint, Function:\Get-VM, Function:\Stop-VM, Function:\Restore-VMCheckpoint, Function:\Start-VM, Function:\Get-VMIntegrationService, Function:\Start-Sleep

$TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('VmEvidenceTests-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path (Join-Path $TestRoot 'Files') -Force | Out-Null
    $ProgressLog = Join-Path $TestRoot 'progress.log'
    $Progress = Write-ValidationProgress -LogPath $ProgressLog -App 'Fixture-1.0' -Stage 'Installing and checking detection' -Detail 'Attempt 1 of 2; guest process timeout 180 seconds'
    $RecordedProgress = Get-Content -LiteralPath $ProgressLog -Raw
    Assert-True ($Progress -match 'App=Fixture-1.0 \| Stage=Installing and checking detection' -and
        $RecordedProgress -match 'Attempt 1 of 2; guest process timeout 180 seconds') 'progress is both visible and persisted before an interrupted guest call'
    $LogFailure = $false
    try { Write-ValidationProgress -LogPath (Join-Path $TestRoot 'missing\progress.log') -App 'Fixture' -Stage 'Error' | Out-Null }
    catch { $LogFailure = $true }
    Assert-True $LogFailure 'failure to persist diagnostic progress is surfaced'
    Remove-Item -LiteralPath $ProgressLog -Force
    $ScriptFile = Join-Path $TestRoot 'Invoke-AppDeployToolkit.ps1'
    $InstallerFile = Join-Path $TestRoot 'Files\fixture.exe'
    [System.IO.File]::WriteAllText($ScriptFile, 'fixture wrapper')
    [System.IO.File]::WriteAllText($InstallerFile, 'fixture installer')
    foreach ($Folder in @('lib\cs', 'lib\cs-CZ')) {
        $Directory = Join-Path $TestRoot $Folder
        New-Item -ItemType Directory -Path $Directory -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $Directory 'fixture.dll'), $Folder)
    }
    $Hash = (Get-FileHash -LiteralPath $InstallerFile -Algorithm SHA256).Hash
    $Detection = [PSCustomObject]@{ method = 'registry'; registryPath = 'HKLM:\Software\Fixture'; valueName = 'DisplayVersion'; expectedVersion = '1.0'; evidence = $Evidence; versionEvidence = $Evidence }
    $App = [PSCustomObject]@{
        folderName = 'Fixture-1.0'
        version = '1.0'
        installBehavior = 'system'
        psadtPackage = [PSCustomObject]@{ buildFingerprint = 'fixture-fingerprint'; entryPoint = 'Invoke-AppDeployToolkit.ps1' }
        downloadedArtifact = [PSCustomObject]@{ sha256 = $Hash; scope = 'machine' }
        installCommand = [PSCustomObject]@{ evidence = $Evidence; commandLine = 'fixture.exe /S' }
        uninstallCommand = [PSCustomObject]@{ evidence = $Evidence; commandLine = 'uninstall.exe /S' }
        detection = $Detection
    }
    $Entries = foreach ($File in @(Get-ChildItem -LiteralPath $TestRoot -File -Recurse | Sort-Object FullName)) {
        "$($File.FullName.Substring($TestRoot.Length).TrimStart('\'))`0$((Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash)"
    }
    $Hasher = [System.Security.Cryptography.SHA256]::Create()
    try { $PackageHash = [BitConverter]::ToString($Hasher.ComputeHash([System.Text.UTF8Encoding]::new($false).GetBytes(($Entries -join "`n")))).Replace('-', '') }
    finally { $Hasher.Dispose() }
    $Manifest = [PSCustomObject]@{
        folderName = $App.folderName; version = $App.version; buildFingerprint = 'fixture-fingerprint'
        entryPoint = 'Invoke-AppDeployToolkit.ps1'; installerName = 'fixture.exe'; installerSha256 = $Hash
        scriptSha256 = (Get-FileHash -LiteralPath $ScriptFile -Algorithm SHA256).Hash
        packageContentSha256 = $PackageHash
        installCommandEvidence = $Evidence; uninstallCommandEvidence = $Evidence; detectionCandidate = $Detection
        validationInputs = [PSCustomObject]@{
            installCommandLine = 'fixture.exe /S'; uninstallCommandLine = 'uninstall.exe /S'
            uninstallMode = $null; productCodes = @(); psadt = $null; productCode = $null; versionMapping = $null
        }
    }
    $Manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $TestRoot 'psadt-package.json') -Encoding UTF8
    Assert-CurrentWrapper -App $App -PackageDir $TestRoot
    $AlternateLegacyHash = Get-AlternateLegacyPackageContentHash -Directory $TestRoot
    if ($AlternateLegacyHash) {
        $Manifest.packageContentSha256 = $AlternateLegacyHash
        $Manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $TestRoot 'psadt-package.json') -Encoding UTF8
        Assert-CurrentWrapper -App $App -PackageDir $TestRoot
        $ExtraFile = Join-Path $TestRoot 'lib\cs\fixture.dll'
        [System.IO.File]::WriteAllText($ExtraFile, 'tampered')
        $Blocked = $false
        try { Assert-CurrentWrapper -App $App -PackageDir $TestRoot } catch { $Blocked = $true }
        Assert-True $Blocked 'legacy compatibility does not accept a modified supporting file'
        [System.IO.File]::WriteAllText($ExtraFile, 'lib\cs')
    }
    $Manifest.packageContentSha256 = Get-PackageContentHash -Directory $TestRoot
    $OtherHost = if ($PSVersionTable.PSVersion.Major -ge 6) { 'powershell.exe' } else { 'pwsh.exe' }
    $OtherExecutable = Get-Command $OtherHost -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($OtherExecutable) {
        $HelperArg = $script:PackageContentHashScript
        $PathArg = $TestRoot
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            $HelperArg = '"' + $HelperArg + '"'
            $PathArg = '"' + $PathArg + '"'
        }
        $OtherCanonical = @(& $OtherExecutable.Source -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $HelperArg -Path $PathArg)
        Assert-True ($LASTEXITCODE -eq 0 -and $OtherCanonical.Count -eq 1 -and $OtherCanonical[0] -eq $Manifest.packageContentSha256) 'canonical content hash is identical in both PowerShell versions'
    }
    $Manifest | Add-Member -NotePropertyName packageContentHashAlgorithm -NotePropertyValue 'sha256-ordinal-path-v1'
    $Manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $TestRoot 'psadt-package.json') -Encoding UTF8
    Assert-CurrentWrapper -App $App -PackageDir $TestRoot
    $Manifest.packageContentHashAlgorithm = 'unsupported'
    $Manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $TestRoot 'psadt-package.json') -Encoding UTF8
    $Blocked = $false
    try { Assert-CurrentWrapper -App $App -PackageDir $TestRoot } catch { $Blocked = $true }
    Assert-True $Blocked 'unknown content hash algorithms are rejected'
    $Manifest.packageContentHashAlgorithm = 'sha256-ordinal-path-v1'
    $Manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $TestRoot 'psadt-package.json') -Encoding UTF8
    $App.downloadedArtifact.scope = 'user'
    $Blocked = $false
    try { Assert-CurrentWrapper -App $App -PackageDir $TestRoot } catch { $Blocked = $true }
    Assert-True $Blocked 'a mismatched installer scope cannot be runtime-verified as the requested system deployment'
    $App.downloadedArtifact.scope = 'machine'
    $App.detection.expectedVersion = '2.0'
    $Blocked = $false
    try { Assert-CurrentWrapper -App $App -PackageDir $TestRoot } catch { $Blocked = $true }
    Assert-True $Blocked 'changed detection cannot be validated against a stale wrapper'
    $App.detection.expectedVersion = '1.0'
    $App.installCommand.commandLine = 'fixture.exe /different'
    $Blocked = $false
    try { Assert-CurrentWrapper -App $App -PackageDir $TestRoot } catch { $Blocked = $true }
    Assert-True $Blocked 'changed command cannot be validated against a stale wrapper'
    $App.installCommand.commandLine = 'fixture.exe /S'
    [System.IO.File]::WriteAllText($ScriptFile, 'modified wrapper')
    $Blocked = $false
    try { Assert-CurrentWrapper -App $App -PackageDir $TestRoot } catch { $Blocked = $true }
    Assert-True $Blocked 'modified wrapper script cannot be runtime-verified'
} finally {
    Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output 'PASS: Phase 4 accepts the same qualified candidate evidence classes and confidence threshold as Phase 3.'
