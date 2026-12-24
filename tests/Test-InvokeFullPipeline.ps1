$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

$TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('FullPipelineTests-' + [guid]::NewGuid().ToString('N'))
$ScriptsDir = Join-Path $TestRoot 'scripts'
$MarkerDir = Join-Path $TestRoot 'markers'
$ConfigDir = Join-Path $TestRoot 'config'
$QueuePath = Join-Path $ConfigDir 'apps-queue.json'
$PipelinePath = Join-Path $ScriptsDir 'Invoke-FullPipeline.ps1'
New-Item -ItemType Directory -Path $ScriptsDir, $MarkerDir, $ConfigDir -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\Invoke-FullPipeline.ps1') -Destination $PipelinePath
[System.IO.File]::WriteAllText($QueuePath, '{"apps":[{"wingetId":"Test.Package","folderName":"Test","discovery":{"status":"Current"}},{"wingetId":"Test.Blocked","folderName":"Blocked","discovery":{"status":"ApprovedManifestUnavailable"}}]}')

try {
    $PhaseScript = @'
[CmdletBinding()]
param([string[]]$WingetId, [string[]]$AppFolderName, [string]$VmName, [string]$CheckpointName, [switch]$SkipVerified, [switch]$ContinueOnError, [switch]$Force)
[System.IO.File]::WriteAllText('__MARKER__', "started;continue=$ContinueOnError")
__BODY__
'@
    $PhaseFiles = @(
        'Check-WingetApp.ps1',
        'Get-WingetAppInstaller.ps1',
        'New-PsadtPackage.ps1',
        'Invoke-LocalVMValidation.ps1',
        'New-IntuneWinPackage.ps1'
    )
    foreach ($Phase in 1..5) {
        $Body = if ($Phase -eq 1) { "throw 'intentional Phase 1 failure'" } else { "Write-Output 'unexpected phase $Phase execution'" }
        $MarkerPath = Join-Path $MarkerDir "phase$Phase.txt"
        $Content = $PhaseScript.Replace('__MARKER__', $MarkerPath.Replace("'", "''")).Replace('__BODY__', $Body)
        [System.IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[$Phase - 1]), $Content)
    }

    $Failure = ''
    try { & $PipelinePath -WingetId 'Test.Package' *>&1 | Out-Null }
    catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Pipeline stopped after Phase 1 failed') 'a Phase 1 error is surfaced with the stopping stage'
    Assert-True (Test-Path -LiteralPath (Join-Path $MarkerDir 'phase1.txt')) 'Phase 1 was invoked'
    foreach ($Phase in 2..5) {
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $MarkerDir "phase$Phase.txt"))) "Phase $Phase does not run after an onboarding failure"
    }

    Get-ChildItem -LiteralPath $MarkerDir -File | Remove-Item -Force
    foreach ($Phase in 1..5) {
        $MarkerPath = Join-Path $MarkerDir "phase$Phase.txt"
        $Content = $PhaseScript.Replace('__MARKER__', $MarkerPath.Replace("'", "''")).Replace('__BODY__', "Write-Output 'phase $Phase complete'")
        [System.IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[$Phase - 1]), $Content)
    }
    $Phase2Marker = Join-Path $MarkerDir 'phase2.txt'
    $Phase2Body = "throw 'Phase 2 incomplete: 1 app failed or was blocked.'"
    [System.IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[1]), $PhaseScript.Replace('__MARKER__', $Phase2Marker.Replace("'", "''")).Replace('__BODY__', $Phase2Body))
    $Failure = ''
    try { & $PipelinePath *>&1 | Out-Null } catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 2 failed: Phase 2 incomplete') 'blocked source allows the download phase to handle eligible apps but leaves the pipeline failed'
    Assert-True (Test-Path -LiteralPath $Phase2Marker) 'orchestrator starts Phase 2 to process eligible apps'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $MarkerDir 'phase3.txt'))) 'a Phase 2 failure prevents wrapping and later phases'
    [System.IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[1]), $PhaseScript.Replace('__MARKER__', $Phase2Marker.Replace("'", "''")).Replace('__BODY__', "Write-Output 'unexpected phase 2 success'"))
    $Failure = ''
    try { & $PipelinePath *>&1 | Out-Null } catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'approved sources remain unavailable.*Test.Blocked' -and
        -not (Test-Path -LiteralPath (Join-Path $MarkerDir 'phase3.txt'))) 'orchestrator independently prevents wrapping if Phase 2 incorrectly succeeds'
    [System.IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[1]), $PhaseScript.Replace('__MARKER__', $Phase2Marker.Replace("'", "''")).Replace('__BODY__', $Phase2Body))
    $Phase1Marker = Join-Path $MarkerDir 'phase1.txt'
    [System.IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[0]), $PhaseScript.Replace('__MARKER__', $Phase1Marker.Replace("'", "''")).Replace('__BODY__', "throw 'Discovery incomplete: 1 WinGet or other failure(s); 0 approved-version manifest(s) unavailable. See report; failed source states were saved.'"))
    $Failure = ''
    try { & $PipelinePath *>&1 | Out-Null } catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Phase 2 failed: Phase 2 incomplete') 'recorded per-app discovery failure still permits isolated eligible downloads'
    [System.IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[0]), $PhaseScript.Replace('__MARKER__', $Phase1Marker.Replace("'", "''")).Replace('__BODY__', "Write-Output 'phase 1 complete'"))

    foreach ($FailingPhase in @(3, 4)) {
        Get-ChildItem -LiteralPath $MarkerDir -File | Remove-Item -Force
        foreach ($Phase in 1..5) {
            $Body = if ($Phase -eq $FailingPhase) { "throw 'intentional Phase $Phase incomplete'" } else { "Write-Output 'phase $Phase complete'" }
            $MarkerPath = Join-Path $MarkerDir "phase$Phase.txt"
            $Content = $PhaseScript.Replace('__MARKER__', $MarkerPath.Replace("'", "''")).Replace('__BODY__', $Body)
            [System.IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[$Phase - 1]), $Content)
        }
        $Failure = ''
        try { & $PipelinePath -WingetId 'Test.Package' *>&1 | Out-Null }
        catch { $Failure = $_.Exception.Message }
        Assert-True ($Failure -match "Pipeline stopped after Phase $FailingPhase failed") "incomplete Phase $FailingPhase stops orchestration"
        Assert-True ((Get-Content -LiteralPath (Join-Path $MarkerDir "phase$FailingPhase.txt") -Raw) -match 'continue=False') "Phase $FailingPhase remains fail-fast by default"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $MarkerDir 'phase5.txt'))) "Phase 5 never runs after incomplete Phase $FailingPhase"
    }

    $Apps = @()
    foreach ($Number in 1..5) {
        $Apps += [pscustomobject]@{ wingetId="Test.Bad$Number"; folderName="Bad$Number"; discovery=[pscustomobject]@{status='Current'} }
    }
    $Apps += [pscustomobject]@{ wingetId='Test.Good'; folderName='Good'; discovery=[pscustomobject]@{status='Current'} }
    [pscustomobject]@{apps=$Apps} | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    $IsolatedPhase = @'
[CmdletBinding()]
param([string[]]$WingetId, [string[]]$AppFolderName, [string]$VmName, [string]$CheckpointName, [string]$CheckpointId, [switch]$AllowVmPowerOff, [switch]$SkipVerified, [switch]$ContinueOnError, [switch]$Force)
$key = "$($WingetId[0])|__PHASE__"
$global:FixtureTrace.Add($key)
if ($global:FixtureFailures.ContainsKey($key)) { throw $global:FixtureFailures[$key] }
'@
    foreach ($Phase in 1..5) {
        [IO.File]::WriteAllText((Join-Path $ScriptsDir $PhaseFiles[$Phase - 1]), $IsolatedPhase.Replace('__PHASE__', [string]$Phase))
    }
    $global:FixtureTrace = [Collections.Generic.List[string]]::new()
    $global:FixtureFailures = @{
        'Test.Bad1|1'='discovery failed'
        'Test.Bad2|2'='download failed'
        'Test.Bad3|3'='wrapper blocked'
        'Test.Bad4|4'="VM validation failed for 'Bad4': detection mismatch."
        'Test.Bad5|5'='release blocked'
    }
    $Failure = ''
    try { & $PipelinePath -ContinueOnError *>&1 | Out-Null } catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Full pipeline incomplete: 5 app') 'mixed app failures produce a non-success aggregate'
    foreach ($Number in 1..5) {
        Assert-True ($global:FixtureTrace.Contains("Test.Bad$Number|$Number")) "failure at Phase $Number is attempted"
        if ($Number -lt 5) { Assert-True (-not $global:FixtureTrace.Contains("Test.Bad$Number|$($Number+1)")) "failed Phase $Number prevents that app advancing" }
    }
    foreach ($Number in 1..5) { Assert-True ($global:FixtureTrace.Contains("Test.Good|$Number")) "eligible app reaches Phase $Number" }

    foreach ($Message in @("SYSTEM validation stopped for 'Bad1': timed out; child processes may remain.", "SYSTEM validation stopped for 'Bad1': SYSTEM validation failed: Uninstall processes remained active after the cleanup timeout (300 seconds). Processes=[setup PID=456]; MSI execution active=False.", 'Unexpected VM transport failure')) {
        $global:FixtureTrace.Clear()
        $global:FixtureFailures = @{ 'Test.Bad1|4'=$Message }
        $Failure = ''
        try { & $PipelinePath -WingetId @('Test.Bad1','Test.Good') -ContinueOnError *>&1 | Out-Null } catch { $Failure = $_.Exception.Message }
        Assert-True ($Failure -match 'Full pipeline incomplete: 2 app' -and
            -not $global:FixtureTrace.Contains('Test.Bad1|5') -and -not $global:FixtureTrace.Contains('Test.Good|1')) 'unknown or unsafe VM state stops subsequent apps'
    }
    $global:FixtureTrace.Clear()
    $global:FixtureFailures = @{ 'Test.Bad1|4'="Phase 4 blocked for 'Bad1': wrapper is stale." }
    $Failure = ''
    try { & $PipelinePath -WingetId @('Test.Bad1','Test.Good') -ContinueOnError *>&1 | Out-Null } catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Full pipeline incomplete: 1 app' -and $global:FixtureTrace.Contains('Test.Good|5')) 'a preflight blocker does not prevent other apps from progressing'

    $global:FixtureTrace.Clear()
    $global:FixtureFailures = @{}
    $Failure = ''
    try { & $PipelinePath -WingetId @('Test.Good','Test.Missing') -ContinueOnError *>&1 | Out-Null } catch { $Failure = $_.Exception.Message }
    Assert-True ($Failure -match 'Full pipeline incomplete: 1 app' -and $global:FixtureTrace.Contains('Test.Good|5')) 'a missing selection is reported while a known app completes'
    $global:FixtureTrace.Clear()
    & $PipelinePath -AppFolderName 'Good' -ContinueOnError *>&1 | Out-Null
    Assert-True ($global:FixtureTrace.Count -eq 5 -and $global:FixtureTrace.Contains('Test.Good|5')) 'folder selection processes only the matching app'

    Write-Output 'PASS: fail-fast defaults, per-app bulk isolation, aggregate failures, and unsafe VM stops.'
} finally {
    Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}
