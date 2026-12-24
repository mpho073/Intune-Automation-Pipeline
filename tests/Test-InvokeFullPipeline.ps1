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
        try { & $PipelinePath -WingetId 'Test.Package' -ContinueOnError *>&1 | Out-Null }
        catch { $Failure = $_.Exception.Message }
        Assert-True ($Failure -match "Pipeline stopped after Phase $FailingPhase failed") "incomplete Phase $FailingPhase stops orchestration"
        Assert-True ((Get-Content -LiteralPath (Join-Path $MarkerDir "phase$FailingPhase.txt") -Raw) -match 'continue=True') "Phase $FailingPhase receives the continue option"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $MarkerDir 'phase5.txt'))) "Phase 5 never runs after incomplete Phase $FailingPhase"
    }

    Write-Output 'PASS: the full pipeline stops after onboarding, wrapping, or VM-validation failures and forwards bulk continuation.'
} finally {
    Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}
