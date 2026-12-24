[CmdletBinding()]
param(
    [string[]]$WingetId,
    [string[]]$AppFolderName,
    [string]$VmName = 'Win11-IntuneTest',
    [string]$CheckpointName = 'Clean-Baseline',
    [string]$CheckpointId,
    [switch]$AllowVmPowerOff,
    [switch]$SkipVerified,
    [switch]$ContinueOnError,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$PipelineRoot = if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) { Split-Path -Path $PSScriptRoot -Parent } else { (Get-Location).Path }
Set-Location -LiteralPath $PipelineRoot

$Phase1 = Join-Path -Path $PipelineRoot -ChildPath 'scripts\Check-WingetApp.ps1'
$Phase2 = Join-Path -Path $PipelineRoot -ChildPath 'scripts\Get-WingetAppInstaller.ps1'
$Phase3 = Join-Path -Path $PipelineRoot -ChildPath 'scripts\New-PsadtPackage.ps1'
$Phase4 = Join-Path -Path $PipelineRoot -ChildPath 'scripts\Invoke-LocalVMValidation.ps1'
$Phase5 = Join-Path -Path $PipelineRoot -ChildPath 'scripts\New-IntuneWinPackage.ps1'

function Invoke-PipelinePhase {
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$ScriptPath,
        [hashtable]$Arguments = @{}
    )
    try {
        & $ScriptPath @Arguments
    } catch {
        throw "Full pipeline stopped after $Label failed: $($_.Exception.Message)"
    }
}

$CommonFilter = @{}
if ($WingetId -and @($WingetId).Count -gt 0)           { $CommonFilter['WingetId'] = $WingetId }
if ($AppFolderName -and @($AppFolderName).Count -gt 0) { $CommonFilter['AppFolderName'] = $AppFolderName }
$Phase1Args = @{} + $CommonFilter
$Phase1Args['Force'] = $Force
$Phase2Args = @{} + $CommonFilter
$Phase2Args['Force'] = $Force
$Phase3Args = @{} + $CommonFilter
$Phase3Args['Force'] = $Force
if ($ContinueOnError) { $Phase3Args['ContinueOnError'] = $true }

Write-Output '=================================================================='
Write-Output 'STARTING Phase 1: Queue Onboarding & WinGet Metadata Check'
Write-Output '=================================================================='
$Phase1Failure = ''
try {
    Invoke-PipelinePhase -Label 'Phase 1' -ScriptPath $Phase1 -Arguments $Phase1Args
} catch {
    $Phase1Failure = $_.Exception.Message
    if ($Phase1Failure -notmatch '^Full pipeline stopped after Phase 1 failed: Discovery incomplete:') { throw }
}
$QueuePath = Join-Path $PipelineRoot 'config\apps-queue.json'
$Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
$BlockedSources = @($Queue.apps | Where-Object {
    ((-not $WingetId) -or $_.wingetId -in $WingetId) -and
    ((-not $AppFolderName) -or $_.folderName -in $AppFolderName) -and
    $null -ne $_.PSObject.Properties['discovery'] -and $null -ne $_.discovery -and
    $null -ne $_.discovery.PSObject.Properties['status'] -and
    $_.discovery.status -in @('ApprovedManifestUnavailable', 'DiscoveryFailed')
})
if ($BlockedSources.Count -gt 0) {
    Write-Warning "Phase 1 could not establish approved sources for $(@($BlockedSources | ForEach-Object { $_.wingetId }) -join ', '). Phase 2 will skip those apps and continue eligible downloads; no later phase can start until all failures are resolved."
} elseif ($Phase1Failure) {
    throw $Phase1Failure
}

Write-Output "`n=================================================================="
Write-Output 'STARTING Phase 2: Installer Download, SHA-256 & MSI Inspection'
Write-Output '=================================================================='
Invoke-PipelinePhase -Label 'Phase 2' -ScriptPath $Phase2 -Arguments $Phase2Args
if ($BlockedSources.Count -gt 0) {
    throw "Full pipeline stopped after Phase 2: approved sources remain unavailable for $(@($BlockedSources | ForEach-Object { $_.wingetId }) -join ', ')."
}

Write-Output "`n=================================================================="
Write-Output 'STARTING Phase 3: PSADT v4 Wrapping & AST Self-Check'
Write-Output '=================================================================='
Invoke-PipelinePhase -Label 'Phase 3' -ScriptPath $Phase3 -Arguments $Phase3Args

Write-Output "`n=================================================================="
Write-Output 'STARTING Phase 4: Local Hyper-V Validation'
Write-Output '=================================================================='
$P4Meta   = Get-Command -Name $Phase4
$P4Params = @{}
foreach ($Key in $CommonFilter.Keys) { $P4Params[$Key] = $CommonFilter[$Key] }
if ($P4Meta.Parameters.ContainsKey('VmName'))         { $P4Params['VmName'] = $VmName }
if ($P4Meta.Parameters.ContainsKey('CheckpointName')) { $P4Params['CheckpointName'] = $CheckpointName }
if ($CheckpointId)    { $P4Params['CheckpointId'] = $CheckpointId }
if ($AllowVmPowerOff) { $P4Params['AllowVmPowerOff'] = $true }
if ($P4Meta.Parameters.ContainsKey('SkipVerified')) {
    $P4Params['SkipVerified'] = $SkipVerified
}
if ($P4Meta.Parameters.ContainsKey('Force')) {
    $P4Params['Force'] = $Force
}
if ($P4Meta.Parameters.ContainsKey('ContinueOnError') -and $ContinueOnError) {
    $P4Params['ContinueOnError'] = $true
}
Invoke-PipelinePhase -Label 'Phase 4' -ScriptPath $Phase4 -Arguments $P4Params

Write-Output "`n=================================================================="
Write-Output 'STARTING Phase 5: .intunewin Packaging & Release Manifest Export'
Write-Output '=================================================================='
$Phase5Args = @{} + $CommonFilter
$Phase5Args['Force'] = $Force
if ($ContinueOnError) { $Phase5Args['ContinueOnError'] = $true }
Invoke-PipelinePhase -Label 'Phase 5' -ScriptPath $Phase5 -Arguments $Phase5Args

Write-Output "`n[COMPLETE] Intune-PSADT4-Pipeline finished Phases 1 through 5."
