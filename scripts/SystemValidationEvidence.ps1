function Assert-SystemValidationEvidence {
    param([Parameter(Mandatory)]$App, [Parameter(Mandatory)][string]$PackageDir)

    $Id = [string](Get-SafeProp -Target $App -Name 'wingetId' -DefaultValue '')
    $Record = Get-SafeProp -Target $App -Name 'systemValidation'
    if ([string](Get-QueueContractProperty $App 'deploymentContext' 'system') -ne 'system') {
        throw "User-context validation is not supported for '$Id'. A real user-session validation is required before packaging; SYSTEM evidence cannot replace it."
    }
    $Overall = Get-SafeProp -Target $App -Name 'vmVerified' -DefaultValue $false
    if ($Overall -isnot [bool] -or -not $Overall) {
        throw "VM verification for '$Id' is not a recorded pass. Complete Phase 4."
    }
    if ($null -eq $Record -or (Get-SafeProp -Target $Record -Name 'schemaVersion' -DefaultValue 0) -ne 1) {
        throw "SYSTEM evidence for '$Id' is missing artifact binding. Rerun Phase 4 with the current wrapper; historical VM passes are not sufficient."
    }
    foreach ($Field in @('passed', 'installPassed', 'detectionPassed', 'uninstallPassed', 'cleanupPassed')) {
        $Value = Get-SafeProp -Target $Record -Name $Field
        if ($Value -isnot [bool] -or -not $Value) {
            throw "SYSTEM evidence for '$Id' does not confirm '$Field'. Rerun Phase 4."
        }
    }
    foreach ($Field in @('installSid', 'installProcessSid', 'detectionSid', 'uninstallSid', 'uninstallProcessSid', 'cleanupSid')) {
        if ([string](Get-SafeProp -Target $Record -Name $Field -DefaultValue '') -ne 'S-1-5-18') {
            throw "SYSTEM evidence for '$Id' has missing or incorrect '$Field'. Rerun Phase 4."
        }
    }
    foreach ($Field in @('installAccount', 'detectionAccount', 'uninstallAccount', 'cleanupAccount')) {
        if ([string]::IsNullOrWhiteSpace([string](Get-SafeProp -Target $Record -Name $Field -DefaultValue ''))) {
            throw "SYSTEM evidence for '$Id' is missing '$Field'. Rerun Phase 4."
        }
    }
    foreach ($SectionName in @('installCommand', 'uninstallCommand', 'detection')) {
        $Section = Get-SafeProp -Target $App -Name $SectionName
        $Verified = if ($null -ne $Section) { Get-SafeProp -Target $Section -Name 'vmVerified' -DefaultValue $false } else { $false }
        if ($Verified -isnot [bool] -or -not $Verified) {
            throw "SYSTEM evidence for '$Id' conflicts with $SectionName.vmVerified. Rerun Phase 4."
        }
    }
    $Detection = Get-SafeProp -Target $App -Name 'detection'
    $Artifact = Get-SafeProp -Target $App -Name 'downloadedArtifact'
    $ArtifactHash = if ($null -ne $Artifact) { [string](Get-SafeProp -Target $Artifact -Name 'sha256' -DefaultValue '') } else { '' }
    $PackageHash = [string](Get-SafeProp -Target $Record -Name 'packageContentSha256' -DefaultValue '')
    if ([string](Get-SafeProp -Target $Record -Name 'wingetId' -DefaultValue '') -cne $Id -or
        [string](Get-SafeProp -Target $Record -Name 'approvedVersion' -DefaultValue '') -cne [string](Get-SafeProp -Target $App -Name 'version' -DefaultValue '') -or
        [string](Get-SafeProp -Target $Record -Name 'folderName' -DefaultValue '') -cne [string](Get-SafeProp -Target $App -Name 'folderName' -DefaultValue '') -or
        [string](Get-SafeProp -Target $Record -Name 'detectionValueName' -DefaultValue '') -cne [string](Get-SafeProp -Target $Detection -Name 'valueName' -DefaultValue '') -or
        [string](Get-SafeProp -Target $Record -Name 'detectionExpectedValue' -DefaultValue '') -cne [string](Get-SafeProp -Target $Detection -Name 'expectedVersion' -DefaultValue '') -or
        $ArtifactHash -notmatch '^[A-Fa-f0-9]{64}$' -or
        [string](Get-SafeProp -Target $Record -Name 'installerSha256' -DefaultValue '') -ine $ArtifactHash -or
        $PackageHash -notmatch '^[A-Fa-f0-9]{64}$' -or
        [string](Get-SafeProp -Target $Record -Name 'packageHashAlgorithm' -DefaultValue '') -cne 'sha256-ordinal-path-v1-with-manifest') {
        throw "SYSTEM evidence for '$Id' does not match the current approved version, detection, installer, or wrapper. Rerun Phase 4."
    }
    foreach ($Field in @('guestHashBeforeInstall', 'guestHashAfterInstall', 'guestHashAfterUninstall', 'hostHashAfterValidation')) {
        if ([string](Get-SafeProp -Target $Record -Name $Field -DefaultValue '') -ine $PackageHash) {
            throw "SYSTEM evidence for '$Id' is missing or conflicts with '$Field'. Rerun Phase 4."
        }
    }
    if ([string]::IsNullOrWhiteSpace([string](Get-SafeProp -Target $Record -Name 'detectedValue' -DefaultValue ''))) {
        throw "SYSTEM evidence for '$Id' is missing the observed detection value. Rerun Phase 4."
    }
    foreach ($Mode in @('Install', 'Uninstall')) {
        $Exit = Get-SafeProp -Target $Record -Name ($Mode.ToLowerInvariant() + 'ExitCode')
        $CurrentExit = Get-SafeProp -Target $App -Name ("verified${Mode}ExitCode")
        if ($null -eq $Exit -or $null -eq $CurrentExit -or $Exit -notin @(0, 3010) -or $Exit -ne $CurrentExit) {
            throw "SYSTEM evidence for '$Id' has a missing, failed, or conflicting $Mode exit code. Rerun Phase 4."
        }
    }
    if ((Get-PackageContentHash -Directory $PackageDir -IncludeManifest) -ine $PackageHash) {
        throw "SYSTEM evidence for '$Id' was recorded for different wrapper contents. Rerun Phase 3 if needed, then Phase 4."
    }
}
