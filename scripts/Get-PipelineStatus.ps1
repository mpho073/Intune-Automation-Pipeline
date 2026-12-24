<#
.SYNOPSIS
    Read-only 5-phase pipeline status, contract health, and storage report.
.DESCRIPTION
    Evaluates config\apps-queue.json, winget-downloads\, psadt-packages\, and
    build\ without modifying any queue or artifact files. Outputs:
      1. A Phase 1-5 summary table (Complete, Pending, Missing/Blocked, Status).
      2. A per-app P1-P5 matrix with Pending/Missing details and Next Action.
      3. Workspace storage hygiene totals.
    Pass -ExportReport to write timestamped Markdown and CSV reports under logs\reports\.
#>
[CmdletBinding()]
param(
    [string]$QueuePath,
    [switch]$ExportReport
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'QueueContract.ps1')
. (Join-Path $PSScriptRoot 'PackageContentHash.ps1')
. (Join-Path $PSScriptRoot 'WrapperFreshness.ps1')
. (Join-Path $PSScriptRoot 'SystemValidationEvidence.ps1')

$PipelineRoot = Split-Path -Path $PSScriptRoot -Parent
if ([string]::IsNullOrWhiteSpace($QueuePath)) {
    $QueuePath = Join-Path $PipelineRoot 'config\apps-queue.json'
}
if (-not (Test-Path -LiteralPath $QueuePath -PathType Leaf)) {
    throw "Queue file not found at '$QueuePath'."
}

$PackagesDir = Join-Path $PipelineRoot 'psadt-packages'
$BuildDir    = Join-Path $PipelineRoot 'build'
$Queue       = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
$Timestamp   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$FileStamp   = Get-Date -Format 'yyyyMMdd-HHmmss'

$Apps = @($Queue.apps)
$Rows = @(foreach ($App in $Apps) {
    $Id        = [string]$App.wingetId
    $Ver       = [string]$App.version
    $Folder    = [string](Get-QueueContractProperty $App 'folderName' '')
    $Ctx       = [string](Get-QueueContractProperty $App 'deploymentContext' 'system')
    $Discovery = Get-QueueContractProperty $App 'discovery'
    $DiscStat  = [string](Get-QueueContractProperty $Discovery 'status' '')
    $LatestVer = [string](Get-QueueContractProperty $Discovery 'latestVersion' '')
    $Issues    = @(Get-AppVersionConsistencyIssues -App $App)

    # Phase 1: Discovery
    $P1 = if ($DiscStat -in @('Current', 'UpdateAvailable')) {
        if ($DiscStat -eq 'UpdateAvailable') { 'Update' } else { 'OK' }
    } elseif ([string]::IsNullOrWhiteSpace($DiscStat)) { 'Missing' } else { $DiscStat }

    # Phase 2: Artifact on disk + SHA-256 recorded
    $Artifact = Get-QueueContractProperty $App 'downloadedArtifact'
    $ArtPath  = if ($Artifact) {
        $p = [string](Get-QueueContractProperty $Artifact 'filePath' '')
        if ([string]::IsNullOrWhiteSpace($p)) { $p = [string](Get-QueueContractProperty $Artifact 'path' '') }
        $p
    } else { '' }
    $ArtHash   = if ($Artifact) { [string](Get-QueueContractProperty $Artifact 'sha256' '') } else { '' }
    $ArtOnDisk = (-not [string]::IsNullOrWhiteSpace($ArtPath)) -and (Test-Path -LiteralPath $ArtPath -PathType Leaf)
    $P2        = if ($ArtOnDisk -and $ArtHash) { 'OK' } elseif ($ArtOnDisk) { 'NoHash' } else { 'Missing' }

    # Evidence / Baseline check
    $InstOk    = $null -ne (Get-QueueContractProperty (Get-QueueContractProperty $App 'installCommand') 'commandLine')
    $UninstObj = Get-QueueContractProperty $App 'uninstallCommand'
    $UninstOk  = $null -ne (Get-QueueContractProperty $UninstObj 'commandLine')
    $DetObj    = Get-QueueContractProperty $App 'detection'
    $DetOk     = $null -ne (Get-QueueContractProperty $DetObj 'method')
    $Baseline  = Get-QueueContractProperty $App 'baseline'
    $BaseStat  = [string](Get-QueueContractProperty $Baseline 'status' 'unset')

    # Phase 3: PSADT v4 wrapper manifest + Invoke-AppDeployToolkit.exe
    $PkgDir      = if ($Folder) { Join-Path $PackagesDir $Folder } else { '' }
    $PkgManifest = if ($PkgDir) { Join-Path $PkgDir 'psadt-package.json' } else { '' }
    $PkgExe      = if ($PkgDir) { Join-Path $PkgDir 'Invoke-AppDeployToolkit.exe' } else { '' }
    $IsWrapped   = ($PkgManifest -and (Test-Path -LiteralPath $PkgManifest -PathType Leaf) -and (Test-Path -LiteralPath $PkgExe -PathType Leaf))
    $P3          = if ($IsWrapped) { 'OK' } elseif ($InstOk -and $UninstOk -and $DetOk) { 'Pending' } else { 'Blocked' }

    # Phase 4: VM Validation
    $VmVerified = $false
    $GateReason = ''
    if ($Ctx -eq 'user') {
        $GateReason = 'User-context VM validation is not supported'
    } elseif ((Get-QueueContractProperty $App 'vmVerified' $false) -eq $true -and $IsWrapped) {
        try {
            Assert-CurrentWrapper -App $App -PackageDir $PkgDir
            Assert-SystemValidationEvidence -App $App -PackageDir $PkgDir
            $VmVerified = $true
        } catch { $GateReason = $_.Exception.Message }
    }
    $P4 = if ($VmVerified) { 'OK' } elseif ($Ctx -eq 'user') { 'Blocked' } elseif ($IsWrapped) { 'Pending' } else { 'Waiting' }

    # Phase 5: .intunewin build
    $IntuneObj  = Get-QueueContractProperty $App 'intuneWinPackage'
    $IntunePath = if ($IntuneObj) { [string](Get-QueueContractProperty $IntuneObj 'filePath' '') } else { '' }
    if ([string]::IsNullOrWhiteSpace($IntunePath) -and $Folder) {
        $Candidate = Join-Path $BuildDir "$Folder\$Folder.intunewin"
        if (Test-Path -LiteralPath $Candidate -PathType Leaf) { $IntunePath = $Candidate }
    }
    $IsBuilt = (-not [string]::IsNullOrWhiteSpace($IntunePath)) -and (Test-Path -LiteralPath $IntunePath -PathType Leaf)
    $P5      = if (-not $VmVerified) { 'Waiting' } elseif ($IsBuilt) { 'OK' } else { 'Pending' }

    # Pending / Missing details & Flags
    $PendingItems = [System.Collections.Generic.List[string]]::new()
    if ($Issues.Count -gt 0) { $PendingItems.Add("Contract: $($Issues -join ', ')") }
    if ($P1 -eq 'Missing') { $PendingItems.Add('P1 discovery missing') }
    if ($P2 -ne 'OK') { $PendingItems.Add('P2 installer missing/unhashed') }
    if (-not $InstOk) { $PendingItems.Add('installCommand missing') }
    if (-not $UninstOk) { $PendingItems.Add('uninstallCommand missing') }
    if (-not $DetOk) { $PendingItems.Add('detection missing') }
    if (-not $IsWrapped -and $InstOk -and $UninstOk -and $DetOk) { $PendingItems.Add('P3 wrapper not built') }
    if ($GateReason) { $PendingItems.Add("P4: $GateReason") }
    elseif ($IsWrapped -and -not $VmVerified) { $PendingItems.Add('P4 artifact-bound SYSTEM validation pending') }
    if ($VmVerified -and -not $IsBuilt) { $PendingItems.Add('P5 .intunewin build pending') }

    $Flags = [System.Collections.Generic.List[string]]::new()
    if ($Ctx -eq 'user') { $Flags.Add('UserCtx') }
    if ($DiscStat -eq 'UpdateAvailable' -and $LatestVer) { $Flags.Add("Update->$LatestVer") }
    if ($BaseStat -eq 'research-candidate') { $Flags.Add('Research') }

    $NextAction = if ($Issues.Count -gt 0) { 'Fix contract mismatch' }
                  elseif ($P1 -eq 'Missing') { 'Run Phase 1' }
                  elseif ($P2 -ne 'OK') { 'Run Phase 2' }
                  elseif ($P3 -ne 'OK') { 'Run Phase 3' }
                  elseif ($P4 -ne 'OK') { if ($Ctx -eq 'user') { 'User-scope validation unsupported' } else { 'Run Phase 4 (VM)' } }
                  elseif ($P5 -ne 'OK') { 'Run Phase 5' }
                  else { 'Review Phase 5 output' }

    [PSCustomObject]@{
        WingetId       = $Id
        Version        = $Ver
        Ctx            = $Ctx
        Contract       = if ($Issues.Count -eq 0) { 'OK' } else { 'FAIL' }
        P1             = $P1
        P2             = $P2
        P3             = $P3
        P4             = $P4
        P5             = $P5
        Baseline       = $BaseStat
        Flags          = ($Flags -join '; ')
        PendingMissing = if ($PendingItems.Count -gt 0) { $PendingItems -join '; ' } else { 'None' }
        NextAction     = $NextAction
    }
})

$Total = $Rows.Count
$PhaseSummary = @(
    [PSCustomObject]@{
        Phase           = 'Phase 1: Discovery'
        Complete        = @($Rows | Where-Object { $_.P1 -in @('OK', 'Update') }).Count
        Pending         = 0
        MissingBlocked  = @($Rows | Where-Object { $_.P1 -notin @('OK', 'Update') }).Count
        Notes           = "Current=$(@($Rows | Where-Object { $_.P1 -eq 'OK' }).Count); UpdateAvailable=$(@($Rows | Where-Object { $_.P1 -eq 'Update' }).Count)"
        Status          = if (@($Rows | Where-Object { $_.P1 -notin @('OK', 'Update') }).Count -eq 0) { 'READY' } else { 'INCOMPLETE' }
    }
    [PSCustomObject]@{
        Phase           = 'Phase 2: Download & Hash'
        Complete        = @($Rows | Where-Object { $_.P2 -eq 'OK' }).Count
        Pending         = 0
        MissingBlocked  = @($Rows | Where-Object { $_.P2 -ne 'OK' }).Count
        Notes           = "Path and SHA-256 recorded; hash not rechecked"
        Status          = if (@($Rows | Where-Object { $_.P2 -ne 'OK' }).Count -eq 0) { 'COMPLETE' } else { 'INCOMPLETE' }
    }
    [PSCustomObject]@{
        Phase           = 'Phase 3: PSADT v4 Wrap'
        Complete        = @($Rows | Where-Object { $_.P3 -eq 'OK' }).Count
        Pending         = @($Rows | Where-Object { $_.P3 -eq 'Pending' }).Count
        MissingBlocked  = @($Rows | Where-Object { $_.P3 -eq 'Blocked' }).Count
        Notes           = "ContractPass=$(@($Rows | Where-Object { $_.Contract -eq 'OK' }).Count)/$Total; UserCtx=$(@($Rows | Where-Object { $_.Ctx -eq 'user' }).Count)"
        Status          = if (@($Rows | Where-Object { $_.P3 -ne 'OK' }).Count -eq 0) { 'COMPLETE' } else { 'INCOMPLETE' }
    }
    [PSCustomObject]@{
        Phase           = 'Phase 4: VM Validation'
        Complete        = @($Rows | Where-Object { $_.P4 -eq 'OK' }).Count
        Pending         = @($Rows | Where-Object { $_.P4 -eq 'Pending' }).Count
        MissingBlocked  = @($Rows | Where-Object { $_.P4 -in @('Waiting', 'Blocked') }).Count
        Notes           = "Requires Win11-IntuneTest (Clean-Baseline)"
        Status          = if (@($Rows | Where-Object { $_.P4 -eq 'OK' }).Count -eq $Total) { 'COMPLETE' } elseif (@($Rows | Where-Object { $_.P4 -eq 'Pending' }).Count -gt 0) { 'READY' } else { 'WAITING' }
    }
    [PSCustomObject]@{
        Phase           = 'Phase 5: .intunewin Build'
        Complete        = @($Rows | Where-Object { $_.P5 -eq 'OK' }).Count
        Pending         = @($Rows | Where-Object { $_.P5 -eq 'Pending' }).Count
        MissingBlocked  = @($Rows | Where-Object { $_.P5 -eq 'Waiting' }).Count
        Notes           = "Requires current artifact-bound SYSTEM evidence"
        Status          = if (@($Rows | Where-Object { $_.P5 -eq 'OK' }).Count -eq $Total) { 'COMPLETE' } elseif (@($Rows | Where-Object { $_.P5 -eq 'Pending' }).Count -gt 0) { 'READY' } else { 'GATED' }
    }
)

Write-Output "=== Intune-PSADT4-Pipeline | 5-Phase Status Report ($Timestamp) ==="
Write-Output "Queue: $QueuePath (schemaVersion=$($Queue.schemaVersion), apps=$Total)"

Write-Output "`n--- Phase Summary ---"
$PhaseSummary | Format-Table Phase, Complete, Pending, MissingBlocked, Status, Notes -AutoSize

Write-Output "--- Per-Application Matrix ---"
$Rows | Format-Table WingetId, Version, Ctx, Contract, P1, P2, P3, P4, P5, Baseline, Flags, NextAction -AutoSize

$WithPending = @($Rows | Where-Object { $_.PendingMissing -ne 'None' })
Write-Output "--- Pending / Missing Details ($($WithPending.Count)/$Total) ---"
$WithPending | Format-Table WingetId, PendingMissing, NextAction -Wrap -AutoSize

Write-Output "--- Workspace Storage Hygiene ---"
$StorageFolders = @('winget-downloads', 'psadt-packages', 'build', 'intunewin-packages', 'logs', 'archive', 'config\backups')
$StorageReport = foreach ($Rel in $StorageFolders) {
    $Full = Join-Path $PipelineRoot $Rel
    if (Test-Path -LiteralPath $Full) {
        $Files = @(Get-ChildItem -LiteralPath $Full -Recurse -File -ErrorAction SilentlyContinue)
        $Bytes = if ($Files.Count -gt 0) { ($Files | Measure-Object -Property Length -Sum).Sum } else { 0 }
        [PSCustomObject]@{
            Folder = $Rel
            Files  = $Files.Count
            SizeMB = [math]::Round(($Bytes / 1MB), 2)
        }
    }
}
$StorageReport | Format-Table -AutoSize

if ($ExportReport) {
    $ReportDir = Join-Path $PipelineRoot 'logs\reports'
    New-Item -ItemType Directory -Path $ReportDir -Force | Out-Null
    $CsvPath = Join-Path $ReportDir "pipeline-status-$FileStamp.csv"
    $MdPath  = Join-Path $ReportDir "pipeline-status-$FileStamp.md"

    $Rows | Export-Csv -LiteralPath $CsvPath -NoTypeInformation -Encoding UTF8

    $Md = [System.Collections.Generic.List[string]]::new()
    $Md.Add("# Intune-PSADT4-Pipeline Status Report")
    $Md.Add("")
    $Md.Add("- **Generated:** $Timestamp")
    $Md.Add("- **Queue:** ``$QueuePath`` (``schemaVersion=$($Queue.schemaVersion)``, **$Total apps**)")
    $Md.Add("")
    $Md.Add("## Phase Summary")
    $Md.Add("")
    $Md.Add("| Phase | Complete | Pending | Missing / Blocked | Status | Notes |")
    $Md.Add("| :--- | ---: | ---: | ---: | :--- | :--- |")
    foreach ($p in $PhaseSummary) {
        $Md.Add("| $($p.Phase) | $($p.Complete) | $($p.Pending) | $($p.MissingBlocked) | **$($p.Status)** | $($p.Notes) |")
    }
    $Md.Add("")
    $Md.Add("## Per-Application Matrix")
    $Md.Add("")
    $Md.Add("| WingetId | Version | Ctx | Contract | P1 | P2 | P3 | P4 | P5 | Baseline | Flags | Next Action |")
    $Md.Add("| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |")
    foreach ($r in $Rows) {
        $Md.Add("| $($r.WingetId) | $($r.Version) | $($r.Ctx) | $($r.Contract) | $($r.P1) | $($r.P2) | $($r.P3) | $($r.P4) | $($r.P5) | $($r.Baseline) | $($r.Flags) | $($r.NextAction) |")
    }
    $Md.Add("")
    $Md.Add("## Storage Hygiene")
    $Md.Add("")
    $Md.Add("| Folder | Files | Size (MB) |")
    $Md.Add("| :--- | ---: | ---: |")
    foreach ($s in $StorageReport) {
        $Md.Add("| ``$($s.Folder)`` | $($s.Files) | $($s.SizeMB) |")
    }
    $Md | Set-Content -LiteralPath $MdPath -Encoding UTF8

    Write-Output "Reports exported:"
    Write-Output "  CSV: $CsvPath"
    Write-Output "  MD : $MdPath"
}
