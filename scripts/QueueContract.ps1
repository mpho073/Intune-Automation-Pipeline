<#!
.SYNOPSIS
    Shared, fail-closed consistency contract for apps-queue.json.
.DESCRIPTION
    The approved app.version is the canonical release version.  Discovery,
    downloaded artifacts, wrappers and builds must bind to it before a later
    phase may consume their output.  This helper deliberately does not invent
    install, uninstall, or detection metadata: missing evidence remains a
    Phase 3 readiness blocker.
#>

function Get-QueueContractProperty {
    param($Object, [Parameter(Mandatory)][string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $Property = $Object.PSObject.Properties[$Name]
    if ($null -eq $Property -or $null -eq $Property.Value) { return $Default }
    return $Property.Value
}

function Resolve-ExpectedInstallerScope {
    param([Parameter(Mandatory)][string]$DeploymentContext)
    switch -Exact ($DeploymentContext.ToLowerInvariant()) {
        'system' { return 'machine' }
        'user'   { return 'user' }
        default  { return $null }
    }
}

function Get-UninstallCommandConflict {
    param([Parameter(Mandatory)]$App)
    $Psadt = Get-QueueContractProperty $App 'psadt'
    $Uninstall = Get-QueueContractProperty $App 'uninstallCommand'
    $Artifact = Get-QueueContractProperty $App 'downloadedArtifact'
    $LegacyExe = [string](Get-QueueContractProperty $Psadt 'uninstallExe' '')
    $Command = [string](Get-QueueContractProperty $Uninstall 'commandLine' '')
    $Mode = [string](Get-QueueContractProperty $Uninstall 'mode' '')
    if (-not $LegacyExe -or -not $Command -or $Mode -in @('msiSuite', 'registeredInstallLocation') -or
        [string](Get-QueueContractProperty $Artifact 'fileName' '') -match '(?i)\.msi$') { return $null }
    if ($Command -notmatch '^(?:"([^"]+\.exe)"|(\S+\.exe))\s*(.*)$') {
        return 'uninstallCommand.commandLine cannot be compared with psadt.uninstallExe; resolve the conflicting inputs'
    }
    $CommandExe = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
    $CommandArgs = $Matches[3].Trim()
    $LegacyArgs = ([string](Get-QueueContractProperty $Psadt 'uninstallArgs' '')).Trim()
    $CommandExe = [Environment]::ExpandEnvironmentVariables($CommandExe)
    $LegacyExe = [Environment]::ExpandEnvironmentVariables($LegacyExe.Trim().Trim('"'))
    if ($CommandExe -ine $LegacyExe -or $CommandArgs -cne $LegacyArgs) {
        return 'psadt.uninstallExe/uninstallArgs conflict with uninstallCommand.commandLine; align the inputs and rebuild Phase 3'
    }
    return $null
}

function Get-AppVersionConsistencyIssues {
    param([Parameter(Mandatory)]$App, [switch]$RequireArtifact)

    $Issues = [System.Collections.Generic.List[string]]::new()
    $UninstallConflict = Get-UninstallCommandConflict -App $App
    if ($UninstallConflict) { $Issues.Add($UninstallConflict) }
    $Id = [string](Get-QueueContractProperty $App 'wingetId')
    $Version = [string](Get-QueueContractProperty $App 'version')
    $Folder = [string](Get-QueueContractProperty $App 'folderName')
    $InstallBehavior = [string](Get-QueueContractProperty $App 'installBehavior')
    $Discovery = Get-QueueContractProperty $App 'discovery'
    $ProposedFolder = [string](Get-QueueContractProperty $Discovery 'proposedFolderName')
    if ([string]::IsNullOrWhiteSpace($Id)) { $Issues.Add('wingetId is missing') }
    $DeploymentContext = [string](Get-QueueContractProperty $App 'deploymentContext' 'system')
    if ([string]::IsNullOrWhiteSpace($DeploymentContext)) { $DeploymentContext = 'system' }
    $ExpectedScope = Resolve-ExpectedInstallerScope -DeploymentContext $DeploymentContext
    if ($null -eq $ExpectedScope) { $Issues.Add("deploymentContext '$DeploymentContext' is invalid") }
    if ($InstallBehavior -ne $DeploymentContext) { $Issues.Add("installBehavior '$InstallBehavior' must match deploymentContext '$DeploymentContext'") }
    if ([string]::IsNullOrWhiteSpace($Version)) { $Issues.Add('approved version is missing') }
    if ([string]::IsNullOrWhiteSpace($Folder)) {
        $Issues.Add('folderName is missing')
    } elseif (-not [string]::IsNullOrWhiteSpace($Version) -and -not $Folder.EndsWith("-$Version", [System.StringComparison]::Ordinal)) {
        if ($ProposedFolder.EndsWith("-$Version", [System.StringComparison]::Ordinal)) {
            # Phase 3 is allowed to promote the exact approved proposed folder
            # and archive the prior versioned wrapper atomically.
        } else {
            $Issues.Add("folderName '$Folder' is not bound to approved version '$Version'")
        }
    }

    $Status = [string](Get-QueueContractProperty $Discovery 'status')
    $Manifest = Get-QueueContractProperty $Discovery 'manifestMetadata'
    $ManifestVersion = [string](Get-QueueContractProperty $Manifest 'packageVersion')
    if ($Status -in @('Current', 'UpdateAvailable') -and -not [string]::IsNullOrWhiteSpace($ManifestVersion) -and $ManifestVersion -cne $Version) {
        $Issues.Add("discovery manifest version '$ManifestVersion' conflicts with approved version '$Version'")
    }

    $Artifact = Get-QueueContractProperty $App 'downloadedArtifact'
    if ($RequireArtifact -and $null -eq $Artifact) { $Issues.Add('downloadedArtifact is missing') }
    if ($null -ne $Artifact) {
        $ArtifactScope = [string](Get-QueueContractProperty $Artifact 'scope')
        if ($ArtifactScope -and $ExpectedScope -and $ArtifactScope -ine $ExpectedScope) {
            $Issues.Add("selected installer scope '$ArtifactScope' conflicts with deploymentContext '$DeploymentContext' (expected installer scope '$ExpectedScope')")
        }
        $ArtifactVersion = [string](Get-QueueContractProperty $Artifact 'version')
        if ($RequireArtifact -and [string]::IsNullOrWhiteSpace($ArtifactVersion)) {
            $Issues.Add('downloaded artifact version is missing')
        } elseif (-not [string]::IsNullOrWhiteSpace($ArtifactVersion) -and $ArtifactVersion -cne $Version) {
            $Issues.Add("downloaded artifact version '$ArtifactVersion' conflicts with approved version '$Version'")
        }
    }

    $Detection = Get-QueueContractProperty $App 'detection'
    if ($null -ne $Detection -and [string](Get-QueueContractProperty $Detection 'method') -eq 'registry') {
        $ExpectedVersion = [string](Get-QueueContractProperty $Detection 'expectedVersion')
        $ValueName = [string](Get-QueueContractProperty $Detection 'valueName')
        if ($ValueName -eq 'DisplayVersion' -and $ExpectedVersion -and $ExpectedVersion -cne $Version) {
            $Mapping = Get-QueueContractProperty $Detection 'versionMapping'
            if ($null -eq $Mapping) {
                $Issues.Add("registry DisplayVersion '$ExpectedVersion' conflicts with approved version '$Version' without versionMapping")
            } elseif ([string](Get-QueueContractProperty $Mapping 'approvedVersion') -cne $Version -or
                [string](Get-QueueContractProperty $Mapping 'registryVersion') -cne $ExpectedVersion) {
                $Issues.Add("versionMapping must bind approved version '$Version' to registry DisplayVersion '$ExpectedVersion'")
            }
        }
    }
    return @($Issues)
}

function Assert-AppVersionConsistency {
    param([Parameter(Mandatory)]$App, [string]$Phase = 'pipeline', [switch]$RequireArtifact)
    $Issues = @(Get-AppVersionConsistencyIssues -App $App -RequireArtifact:$RequireArtifact)
    if ($Issues.Count -gt 0) {
        $Id = [string](Get-QueueContractProperty $App 'wingetId' '<unknown>')
        throw "$Phase blocked '$Id': $($Issues -join '; '). Refresh Phase 1/2 or explicitly approve a new version before continuing."
    }
}

function Assert-QueueVersionConsistency {
    param([Parameter(Mandatory)]$Queue, [string]$Phase = 'pipeline', [switch]$RequireArtifact)
    $Apps = @(Get-QueueContractProperty $Queue 'apps' @())
    if ($Apps.Count -eq 0) { throw "$Phase blocked: queue contains no applications." }
    $DuplicateIds = @($Apps | Group-Object wingetId | Where-Object { $_.Count -gt 1 } | ForEach-Object Name)
    if ($DuplicateIds.Count -gt 0) { throw "$Phase blocked: duplicate wingetId values: $($DuplicateIds -join ', ')." }
    foreach ($App in $Apps) { Assert-AppVersionConsistency -App $App -Phase $Phase -RequireArtifact:$RequireArtifact }
}
