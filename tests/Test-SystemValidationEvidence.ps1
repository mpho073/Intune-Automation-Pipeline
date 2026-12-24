$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
. (Join-Path $PSScriptRoot '..\scripts\PackageContentHash.ps1')
. (Join-Path $PSScriptRoot '..\scripts\WrapperFreshness.ps1')
. (Join-Path $PSScriptRoot '..\scripts\QueueContract.ps1')
. (Join-Path $PSScriptRoot '..\scripts\SystemValidationEvidence.ps1')
$Tokens = $null
$Errors = $null
$Ast = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot '..\scripts\Invoke-LocalVMValidation.ps1'), [ref]$Tokens, [ref]$Errors)
$GuestHashFunction = $Ast.Find({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'Assert-VmPackageContentHash' }, $true)
if ($Errors.Count -or $null -eq $GuestHashFunction) { throw 'Cannot load Phase 4 guest hash verifier.' }
. ([scriptblock]::Create($GuestHashFunction.Extent.Text))
function Invoke-Command {
    param($Session, [scriptblock]$ScriptBlock, $ArgumentList)
    & $ScriptBlock @ArgumentList
}
$Root = Join-Path ([IO.Path]::GetTempPath()) ('SystemEvidenceTests-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $Root 'fixture.exe'), 'test')
    [IO.File]::WriteAllText((Join-Path $Root 'psadt-package.json'), '{}')
    $Hash = Get-PackageContentHash -Directory $Root -IncludeManifest
    Assert-True ((Assert-VmPackageContentHash -Session 'fixture' -GuestDirectory $Root -ExpectedHash $Hash) -eq $Hash) 'guest verifier returns the checked hash'
    $ArtifactHash = 'A' * 64
    $App = [pscustomobject]@{
        wingetId = 'Fixture.App'; version = '1.0'; folderName = 'Fixture-1.0'; installBehavior = 'system'; vmVerified = $true
        verifiedInstallExitCode = 0; verifiedUninstallExitCode = 0
        installCommand = [pscustomobject]@{ vmVerified = $true }
        uninstallCommand = [pscustomobject]@{ vmVerified = $true }
        detection = [pscustomobject]@{ vmVerified = $true; valueName = 'DisplayVersion'; expectedVersion = '1.0' }
        downloadedArtifact = [pscustomobject]@{ sha256 = $ArtifactHash }
        systemValidation = [pscustomobject]@{
            schemaVersion = 1; passed = $true; installPassed = $true; detectionPassed = $true; uninstallPassed = $true; cleanupPassed = $true
            wingetId = 'Fixture.App'; approvedVersion = '1.0'; folderName = 'Fixture-1.0'
            installerSha256 = $ArtifactHash; packageContentSha256 = $Hash; packageHashAlgorithm = 'sha256-ordinal-path-v1-with-manifest'
            guestHashBeforeInstall = $Hash; guestHashAfterInstall = $Hash; guestHashAfterUninstall = $Hash; hostHashAfterValidation = $Hash
            installSid = 'S-1-5-18'; installProcessSid = 'S-1-5-18'; detectionSid = 'S-1-5-18'
            uninstallSid = 'S-1-5-18'; uninstallProcessSid = 'S-1-5-18'; cleanupSid = 'S-1-5-18'
            installAccount = 'SYSTEM'; detectionAccount = 'SYSTEM'; uninstallAccount = 'SYSTEM'; cleanupAccount = 'SYSTEM'
            installExitCode = 0; uninstallExitCode = 0; detectionValueName = 'DisplayVersion'; detectionExpectedValue = '1.0'; detectedValue = '1.0'
        }
    }
    Assert-SystemValidationEvidence -App $App -PackageDir $Root
    foreach ($Field in @('passed','installPassed','detectionPassed','uninstallPassed','cleanupPassed')) {
        $App.systemValidation.$Field = $false
        $Blocked = $false
        try { Assert-SystemValidationEvidence -App $App -PackageDir $Root } catch { $Blocked = $true }
        Assert-True $Blocked "$Field is mandatory"
        $App.systemValidation.$Field = $true
    }
    foreach ($Field in @('installSid','installProcessSid','detectionSid','uninstallSid','uninstallProcessSid','cleanupSid')) {
        $App.systemValidation.$Field = 'S-1-5-21-1'
        $Blocked = $false
        try { Assert-SystemValidationEvidence -App $App -PackageDir $Root } catch { $Blocked = $true }
        Assert-True $Blocked "$Field must be LocalSystem"
        $App.systemValidation.$Field = 'S-1-5-18'
    }
    foreach ($Field in @('schemaVersion','wingetId','approvedVersion','folderName','installerSha256','packageContentSha256','packageHashAlgorithm','guestHashBeforeInstall','guestHashAfterInstall','guestHashAfterUninstall','hostHashAfterValidation','detectionValueName','detectionExpectedValue','detectedValue','uninstallExitCode')) {
        $Original = $App.systemValidation.$Field
        $App.systemValidation.$Field = $null
        $Blocked = $false
        try { Assert-SystemValidationEvidence -App $App -PackageDir $Root } catch { $Blocked = $true }
        Assert-True $Blocked "$Field is bound and mandatory"
        $App.systemValidation.$Field = $Original
    }
    $Record = $App.systemValidation
    $App.systemValidation = [pscustomobject]@{ passed = $true; installSid = 'S-1-5-18' }
    $Blocked = $false
    try { Assert-SystemValidationEvidence -App $App -PackageDir $Root } catch { $Blocked = $_.Exception.Message -match 'missing artifact binding' }
    Assert-True $Blocked 'historical administrator and unbound SYSTEM passes are not sufficient'
    $App.systemValidation = $Record
    $App | Add-Member NoteProperty deploymentContext 'user'
    $Blocked = $false
    try { Assert-SystemValidationEvidence -App $App -PackageDir $Root } catch { $Blocked = $_.Exception.Message -match 'User-context validation is not supported' }
    Assert-True $Blocked 'SYSTEM evidence never validates a user deployment'
    $App.PSObject.Properties.Remove('deploymentContext')
    $App.installCommand.vmVerified = $false
    $Blocked = $false
    try { Assert-SystemValidationEvidence -App $App -PackageDir $Root } catch { $Blocked = $true }
    Assert-True $Blocked 'conflicting section verification is rejected'
    $App.installCommand.vmVerified = $true
    [IO.File]::WriteAllText((Join-Path $Root 'fixture.exe'), 'changed')
    $Blocked = $false
    try { Assert-SystemValidationEvidence -App $App -PackageDir $Root } catch { $Blocked = $_.Exception.Message -match 'different wrapper contents' }
    Assert-True $Blocked 'wrapper content changes invalidate SYSTEM evidence'
    $Blocked = $false
    try { Assert-VmPackageContentHash -Session 'fixture' -GuestDirectory $Root -ExpectedHash $Hash } catch { $Blocked = $true }
    Assert-True $Blocked 'a modified guest package is rejected'
    Write-Output 'PASS: Phase 4 and Phase 5 shared SYSTEM evidence gate requires current bound evidence.'
} finally {
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}
