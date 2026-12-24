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

function Invoke-IsolatedPipeline {
    $QueuePath = Join-Path $PipelineRoot 'config\apps-queue.json'
    $Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $AllApps = @($Queue.apps)
    if ($AllApps.Count -eq 0) { throw 'Catalogue has no apps.' }
    $Seen = @{}
    foreach ($App in $AllApps) {
        $IdProperty = $App.PSObject.Properties['wingetId']
        $Id = if ($null -eq $IdProperty) { '' } else { [string]$IdProperty.Value }
        if ([string]::IsNullOrWhiteSpace($Id) -or $Id -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$' -or $Seen.ContainsKey($Id)) {
            throw "Catalogue contains a missing, invalid, or duplicate wingetId: $Id"
        }
        $Seen[$Id] = $true
    }
    $Targets = @($AllApps | Where-Object {
        $FolderProperty = $_.PSObject.Properties['folderName']
        $Folder = if ($null -eq $FolderProperty) { '' } else { [string]$FolderProperty.Value }
        ((-not $WingetId) -or $_.wingetId -in $WingetId) -and
        ((-not $AppFolderName) -or $Folder -in $AppFolderName)
    })
    $Summary = [Collections.Generic.List[object]]::new()
    foreach ($Id in @($WingetId)) {
        if ($Id -and -not $Seen.ContainsKey($Id)) {
            $Summary.Add([pscustomobject]@{ App=$Id; Phase1='Not found'; Phase2='Not run'; Phase3='Not run'; Phase4='Not run'; Phase5='Not run'; Error='Requested wingetId is not in the queue.' })
        }
    }
    foreach ($Folder in @($AppFolderName)) {
        if ($Folder -and -not @($AllApps | Where-Object {
            $Property = $_.PSObject.Properties['folderName']
            $null -ne $Property -and [string]$Property.Value -eq $Folder
        }).Count) {
            $Summary.Add([pscustomobject]@{ App=$Folder; Phase1='Not found'; Phase2='Not run'; Phase3='Not run'; Phase4='Not run'; Phase5='Not run'; Error='Requested folderName is not in the queue.' })
        }
    }
    if ($Targets.Count -eq 0 -and $Summary.Count -eq 0) { throw 'No matching applications found for the combined filters.' }
    foreach ($App in $Targets) {
        $Summary.Add([pscustomobject]@{ App=[string]$App.wingetId; Phase1='Not run'; Phase2='Not run'; Phase3='Not run'; Phase4='Not run'; Phase5='Not run'; Error='' })
    }

    $Unsafe = $false
    foreach ($Row in $Summary) {
        if ($Row.Phase1 -eq 'Not found') { continue }
        if ($Unsafe) { $Row.Error = 'Not run: a previous VM result requires inspection.'; continue }
        Write-Output "`n=== Processing $($Row.App) through Phases 1 to 5 ==="
        foreach ($Number in 1..5) {
            $PhaseName = "Phase$Number"
            $PhaseArguments = @{ WingetId = @($Row.App) }
            switch ($Number) {
                1 { $Path=$Phase1; $PhaseArguments['Force']=$Force }
                2 { $Path=$Phase2; $PhaseArguments['Force']=$Force }
                3 { $Path=$Phase3; $PhaseArguments['Force']=$Force; $PhaseArguments['ContinueOnError']=$true }
                4 {
                    $Path=$Phase4
                    $PhaseArguments['VmName']=$VmName
                    $PhaseArguments['CheckpointName']=$CheckpointName
                    if ($CheckpointId) { $PhaseArguments['CheckpointId']=$CheckpointId }
                    if ($AllowVmPowerOff) { $PhaseArguments['AllowVmPowerOff']=$true }
                    if ($SkipVerified) { $PhaseArguments['SkipVerified']=$true }
                    if ($Force) { $PhaseArguments['Force']=$true }
                }
                5 { $Path=$Phase5; $PhaseArguments['Force']=$Force; $PhaseArguments['ContinueOnError']=$true }
            }
            try {
                & $Path @PhaseArguments
                if ($Number -eq 1) {
                    $CurrentQueue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
                    $Current = @($CurrentQueue.apps | Where-Object wingetId -eq $Row.App)
                    if ($Current.Count -ne 1) { throw 'Selected app disappeared or became ambiguous after discovery.' }
                    $DiscoveryProperty = $Current[0].PSObject.Properties['discovery']
                    $Discovery = if ($null -eq $DiscoveryProperty) { $null } else { $DiscoveryProperty.Value }
                    $StatusProperty = if ($null -eq $Discovery) { $null } else { $Discovery.PSObject.Properties['status'] }
                    $Status = if ($null -eq $StatusProperty) { '' } else { [string]$StatusProperty.Value }
                    if ($Status -in @('ApprovedManifestUnavailable','DiscoveryFailed')) {
                        throw "Approved source is unavailable or discovery failed ($Status)."
                    }
                }
                $Row.$PhaseName = 'OK'
            } catch {
                $Message = $_.Exception.Message
                $Row.$PhaseName = 'Failed'
                $Row.Error = "Phase $Number`: $Message"
                Write-Warning "$($Row.App): $($Row.Error)"
                if ($Number -eq 4 -and $Message -notmatch "^(Phase 4 blocked for |VM validation failed for )") {
                    $Unsafe = $true
                    Write-Warning 'VM state may be unsafe or unknown. No further applications will be started; inspect guest processes and tasks before retrying.'
                }
                break
            }
        }
    }
    Write-Output "`n=== Full pipeline per-app summary ==="
    $Summary | Format-Table App,Phase1,Phase2,Phase3,Phase4,Phase5 -AutoSize
    foreach ($Row in $Summary) {
        if ($Row.Error) { Write-Output ("{0}: {1}" -f $Row.App, $Row.Error) }
    }
    $Failed = @($Summary | Where-Object { $_.Error })
    if ($Failed.Count) {
        throw "Full pipeline incomplete: $($Failed.Count) app(s) failed, were not found, or were not started. Review the per-app summary."
    }
    Write-Output "`n[COMPLETE] Intune-PSADT4-Pipeline finished Phases 1 through 5 for all selected apps."
}

if ($ContinueOnError) {
    Invoke-IsolatedPipeline
    return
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
