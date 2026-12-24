. (Join-Path $PSScriptRoot 'QueueContract.ps1')

function Get-SafeProp {
    param([Parameter(Mandatory)][psobject]$Target, [Parameter(Mandatory)][string]$Name, $DefaultValue = $null)
    $Prop = $Target.PSObject.Properties[$Name]
    if ($null -eq $Prop -or $null -eq $Prop.Value) { return $DefaultValue }
    return $Prop.Value
}

function Assert-CurrentWrapper {
    param($App, [string]$PackageDir)
    $UninstallConflict = Get-UninstallCommandConflict -App $App
    if ($UninstallConflict) { throw $UninstallConflict }
    $Discovery = Get-SafeProp -Target $App -Name 'discovery'
    if ($null -ne $Discovery -and [string](Get-SafeProp -Target $Discovery -Name 'status' -DefaultValue '') -in @('ApprovedManifestUnavailable', 'DiscoveryFailed')) {
        throw 'Approved source discovery failed or is unavailable. Resolve it and rerun Phase 1 before VM validation or packaging.'
    }
    $ManifestPath = Join-Path $PackageDir 'psadt-package.json'
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        throw 'Wrapper freshness manifest is missing. Rerun Phase 3.'
    }
    $Manifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $Meta = Get-SafeProp -Target $App -Name 'psadtPackage'
    $Artifact = Get-SafeProp -Target $App -Name 'downloadedArtifact'
    $Detection = Get-SafeProp -Target $App -Name 'detection'
    $Install = Get-SafeProp -Target $App -Name 'installCommand'
    $Uninstall = Get-SafeProp -Target $App -Name 'uninstallCommand'
    $SavedDetection = Get-SafeProp -Target $Manifest -Name 'detectionCandidate'
    $SavedInputs = Get-SafeProp -Target $Manifest -Name 'validationInputs'
    if ($null -eq $Meta -or $null -eq $Artifact -or $null -eq $Detection -or
        $null -eq $Install -or $null -eq $Uninstall -or $null -eq $SavedDetection -or $null -eq $SavedInputs) {
        throw 'Wrapper or queue is missing freshness inputs. Rerun Phase 3.'
    }
    $Behavior = [string](Get-SafeProp -Target $App -Name 'installBehavior' -DefaultValue '')
    $ArtifactScope = [string](Get-SafeProp -Target $Artifact -Name 'scope' -DefaultValue '')
    if ((Get-SafeProp -Target $Artifact -Name 'scopeReviewRequired' -DefaultValue $false) -eq $true -or
        ($Behavior -eq 'system' -and $ArtifactScope -eq 'user') -or
        ($Behavior -eq 'user' -and $ArtifactScope -eq 'machine')) {
        throw 'Installer scope differs from the requested deployment behavior. Resolve the scope and rerun Phase 3 before VM validation.'
    }
    $CurrentInputs = [PSCustomObject]@{
        installCommandLine = (Get-SafeProp -Target $Install -Name 'commandLine')
        uninstallCommandLine = (Get-SafeProp -Target $Uninstall -Name 'commandLine')
        uninstallMode = (Get-SafeProp -Target $Uninstall -Name 'mode')
        productCodes = @(Get-SafeProp -Target $Uninstall -Name 'productCodes' -DefaultValue @())
        psadt = (Get-SafeProp -Target $App -Name 'psadt')
        productCode = (Get-SafeProp -Target $Artifact -Name 'productCode')
        versionMapping = (Get-SafeProp -Target $Detection -Name 'versionMapping')
    }
    if ((ConvertTo-Json -InputObject $SavedInputs -Depth 20 -Compress) -cne
        (ConvertTo-Json -InputObject $CurrentInputs -Depth 20 -Compress)) {
        throw 'Wrapper command inputs do not match the current queue. Rerun Phase 3.'
    }
    $ScriptPath = Join-Path $PackageDir 'Invoke-AppDeployToolkit.ps1'
    $InstallerName = [string](Get-SafeProp -Target $Manifest -Name 'installerName' -DefaultValue '')
    if ([string]::IsNullOrWhiteSpace($InstallerName) -or
        $InstallerName -ne [System.IO.Path]::GetFileName($InstallerName)) {
        throw 'Wrapper manifest has an invalid installer name.'
    }
    $InstallerPath = Join-Path (Join-Path $PackageDir 'Files') $InstallerName
    $Fingerprint = [string](Get-SafeProp -Target $Meta -Name 'buildFingerprint' -DefaultValue '')
    $Hash = [string](Get-SafeProp -Target $Manifest -Name 'installerSha256' -DefaultValue '')
    if ([string]::IsNullOrWhiteSpace($Fingerprint) -or $Hash -notmatch '^[A-Fa-f0-9]{64}$' -or
        [string](Get-SafeProp -Target $Manifest -Name 'folderName' -DefaultValue '') -cne [string](Get-SafeProp -Target $App -Name 'folderName' -DefaultValue '') -or
        [string](Get-SafeProp -Target $Manifest -Name 'version' -DefaultValue '') -cne [string](Get-SafeProp -Target $App -Name 'version' -DefaultValue '') -or
        [string](Get-SafeProp -Target $Manifest -Name 'buildFingerprint' -DefaultValue '') -cne $Fingerprint -or
        [string](Get-SafeProp -Target $Manifest -Name 'entryPoint' -DefaultValue '') -cne [string](Get-SafeProp -Target $Meta -Name 'entryPoint' -DefaultValue '') -or
        $Hash -ine [string](Get-SafeProp -Target $Artifact -Name 'sha256' -DefaultValue '') -or
        -not (Test-Path -LiteralPath $ScriptPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $InstallerPath -PathType Leaf) -or
        (Get-FileHash -LiteralPath $ScriptPath -Algorithm SHA256).Hash -ine [string](Get-SafeProp -Target $Manifest -Name 'scriptSha256' -DefaultValue '') -or
        (Get-FileHash -LiteralPath $InstallerPath -Algorithm SHA256).Hash -ine $Hash) {
        throw 'Wrapper manifest or packaged files do not match the current queue. Rerun Phase 3.'
    }
    foreach ($Name in @('method', 'registryPath', 'valueName', 'expectedVersion')) {
        if ([string](Get-SafeProp -Target $SavedDetection -Name $Name -DefaultValue '') -cne [string](Get-SafeProp -Target $Detection -Name $Name -DefaultValue '')) {
            throw 'Wrapper detection does not match the current queue. Rerun Phase 3.'
        }
    }
    foreach ($Pair in @(
        @((Get-SafeProp -Target $Manifest -Name 'installCommandEvidence'), (Get-SafeProp -Target $Install -Name 'evidence')),
        @((Get-SafeProp -Target $Manifest -Name 'uninstallCommandEvidence'), (Get-SafeProp -Target $Uninstall -Name 'evidence')),
        @((Get-SafeProp -Target $SavedDetection -Name 'evidence'), (Get-SafeProp -Target $Detection -Name 'evidence')),
        @((Get-SafeProp -Target $SavedDetection -Name 'versionEvidence'), (Get-SafeProp -Target $Detection -Name 'versionEvidence'))
    )) {
        if ($null -eq $Pair[0] -or $null -eq $Pair[1] -or
            (ConvertTo-Json -InputObject $Pair[0] -Depth 20 -Compress) -cne (ConvertTo-Json -InputObject $Pair[1] -Depth 20 -Compress)) {
            throw 'Wrapper evidence does not match the current queue. Rerun Phase 3.'
        }
    }
    $ExpectedContentHash = [string](Get-SafeProp -Target $Manifest -Name 'packageContentSha256' -DefaultValue '')
    $ContentHashAlgorithm = [string](Get-SafeProp -Target $Manifest -Name 'packageContentHashAlgorithm' -DefaultValue '')
    if (-not (Test-PackageContentHash -Directory $PackageDir -ExpectedHash $ExpectedContentHash -Algorithm $ContentHashAlgorithm)) {
        throw 'Wrapper package contents have changed. Rerun Phase 3.'
    }
}
