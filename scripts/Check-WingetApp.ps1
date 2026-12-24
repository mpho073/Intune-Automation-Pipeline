#Requires -Version 5.1
[CmdletBinding()]
param(
    [string[]]$WingetId,
    [string[]]$AppFolderName,
    [switch]$Force,
    [switch]$ShowAllDetails
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Root = Split-Path -Path $PSScriptRoot -Parent
$QueuePath = Join-Path $Root 'config\apps-queue.json'
$LogsDir = Join-Path $Root 'logs'
$ReportDir = Join-Path $LogsDir 'discovery'
. (Join-Path $PSScriptRoot 'OnboardingCompatibility.ps1')
. (Join-Path $PSScriptRoot 'QueueContract.ps1')

function Get-PropertyValue {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $Property = $Object.PSObject.Properties[$Name]
    if ($null -eq $Property -or $null -eq $Property.Value) { return $Default }
    return $Property.Value
}
function Get-EvidenceConfidence {
    param($Evidence)
    $Text = [string](Get-PropertyValue $Evidence 'confidence' '')
    $Value = 0.0
    if (-not [double]::TryParse(
        $Text,
        [System.Globalization.NumberStyles]::Float,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [ref]$Value
    ) -or [double]::IsNaN($Value) -or [double]::IsInfinity($Value) -or $Value -lt 0 -or $Value -gt 1) { return 0.0 }
    return $Value
}
function Format-EvidenceConfidence {
    param($Evidence)
    return (Get-EvidenceConfidence $Evidence).ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)
}
function Test-SourceEvidenceCandidate {
    param($Evidence)
    return $null -ne $Evidence -and
        (Get-PropertyValue $Evidence 'staticVerified' $false) -eq $true -and
        [string](Get-PropertyValue $Evidence 'evidenceStatus' '') -eq 'candidate' -and
        (Get-EvidenceConfidence $Evidence) -ge 0.70 -and
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Evidence 'source' '')) -and
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Evidence 'field' '')) -and
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Evidence 'value' '')) -and
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Evidence 'confidenceRationale' ''))
}
function Test-BoundEvidence {
    param($Evidence, [string]$Value)
    return -not [string]::IsNullOrWhiteSpace($Value) -and
        (Test-SourceEvidenceCandidate $Evidence) -and
        [string](Get-PropertyValue $Evidence 'value' '') -ceq $Value
}
function Test-DetectionCandidate {
    param($Detection)
    return [string](Get-PropertyValue $Detection 'method' '') -eq 'registry' -and
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Detection 'valueName' '')) -and
        (Test-BoundEvidence (Get-PropertyValue $Detection 'evidence') ([string](Get-PropertyValue $Detection 'registryPath' ''))) -and
        (Test-BoundEvidence (Get-PropertyValue $Detection 'versionEvidence') ([string](Get-PropertyValue $Detection 'expectedVersion' '')))
}
function Test-ManualDetectionBaseline {
    param($Detection, $App)
    $Reported = Get-PropertyValue $App 'userReportedTest'
    $Path = [string](Get-PropertyValue $Detection 'registryPath' '')
    $Value = [string](Get-PropertyValue $Detection 'expectedVersion' '')
    $ValueName = [string](Get-PropertyValue $Detection 'valueName' '')
    $ReportedValueName = [string](Get-PropertyValue $Reported 'valueName' '')
    $ReportedValue = [string](Get-PropertyValue $Reported 'detectionValue' (Get-PropertyValue $Reported 'displayVersion' ''))
    if (-not (Test-ManualDetectionSelection $Detection $App)) { return $false }
    if ([string](Get-PropertyValue $Detection 'method' '') -eq 'file') {
        return [string](Get-PropertyValue $Detection 'filePath' '') -ceq [string](Get-PropertyValue $Reported 'filePath' '') -and
            [string](Get-PropertyValue $Reported 'detectionType' '') -eq 'file'
    }
    return [string](Get-PropertyValue $Detection 'method' '') -eq 'registry' -and
        -not [string]::IsNullOrWhiteSpace($Path) -and -not [string]::IsNullOrWhiteSpace($Value) -and
        $Path -ceq [string](Get-PropertyValue $Reported 'registryPath' '') -and
        $Value -ceq $ReportedValue -and
        $ValueName -in @('DisplayVersion', 'DisplayName') -and $ValueName -ceq $ReportedValueName
}
function Test-ManualBaselineVersion {
    param($App)
    $Reported = Get-PropertyValue $App 'userReportedTest'
    $Version = [string](Get-PropertyValue $App 'version' '')
    $BaselineVersion = [string](Get-PropertyValue $Reported 'baselineVersion' (Get-PropertyValue $Reported 'version' ''))
    $RecordedFilename = [string](Get-PropertyValue $Reported 'installerFilename' '')
    if ($RecordedFilename) {
        $ReportedCommand = [string](Get-PropertyValue $Reported 'installCommand' '')
        $Match = [regex]::Match($ReportedCommand, '(?i)^(?:msiexec(?:\.exe)?\s+/i\s+)?(?:"(?:[A-Z]:\\[^"]*\\)?([^\\/:*?"<>|]+\.(?:exe|msi))"|([A-Za-z0-9._+-]+\.(?:exe|msi)))(?:\s|$)')
        $MatchedName = if ($Match.Groups[1].Success) { $Match.Groups[1].Value } else { $Match.Groups[2].Value }
        if (-not $Match.Success -or $MatchedName -cne $RecordedFilename) { return $false }
    }
    return -not [string]::IsNullOrWhiteSpace($Version) -and
        [string](Get-PropertyValue $Reported 'status' '') -eq 'user-approved-manual-baseline' -and
        [string](Get-PropertyValue $Reported 'version' '') -ceq $Version -and $BaselineVersion -ceq $Version -and
        [string](Get-PropertyValue $Reported 'versionBinding' 'confirmed') -in @('confirmed','commands-only-current-queue-version')
}
function Test-ManualDetectionSelection {
    param($Detection, $App)
    $Reported = Get-PropertyValue $App 'userReportedTest'
    $Path = [string](Get-PropertyValue $Detection 'registryPath' '')
    $Name = [string](Get-PropertyValue $Detection 'valueName' '')
    if (-not (Test-ManualBaselineVersion $App)) { return $false }
    if ([string](Get-PropertyValue $Detection 'method' '') -eq 'file') {
        return [string](Get-PropertyValue $Reported 'detectionType' '') -eq 'file' -and
            [string](Get-PropertyValue $Detection 'filePath' '') -and
            [string](Get-PropertyValue $Detection 'filePath' '') -ceq [string](Get-PropertyValue $Reported 'filePath' '')
    }
    if ([string](Get-PropertyValue $Detection 'method' '') -eq 'registry-search') {
        return [string]::IsNullOrWhiteSpace($Path) -and $Name -eq 'DisplayName' -and
            [string](Get-PropertyValue $Reported 'detectionMethod' '') -eq 'registry-search' -and
            [string](Get-PropertyValue $Detection 'searchRoot' '') -and
            [string](Get-PropertyValue $Detection 'searchRoot' '') -ceq [string](Get-PropertyValue $Reported 'searchRoot' '') -and
            [string](Get-PropertyValue $Detection 'searchPattern' '') -and
            [string](Get-PropertyValue $Detection 'searchPattern' '') -ceq [string](Get-PropertyValue $Reported 'searchPattern' '') -and
            [string](Get-PropertyValue $Detection 'searchCommand' '') -and
            [string](Get-PropertyValue $Detection 'searchCommand' '') -ceq [string](Get-PropertyValue $Reported 'searchCommand' '') -and
            $Name -ceq [string](Get-PropertyValue $Reported 'valueName' '')
    }
    return [string](Get-PropertyValue $Detection 'method' '') -eq 'registry' -and
        [string](Get-PropertyValue $Reported 'detectionMethod' 'registry') -eq 'registry' -and
        $Path -and $Path -notmatch '[*?]' -and $Path -ceq [string](Get-PropertyValue $Reported 'registryPath' '') -and
        $Name -in @('DisplayVersion', 'DisplayName', '') -and
        $Name -ceq [string](Get-PropertyValue $Reported 'valueName' '')
}
function Test-ManualCommandBaseline {
    param($App, [ValidateSet('install','uninstall')][string]$Kind)
    $Reported = Get-PropertyValue $App 'userReportedTest'
    $Version = [string](Get-PropertyValue $App 'version' '')
    if (-not (Test-ManualBaselineVersion $App)) { return $false }
    $ReportedCommand = [string](Get-PropertyValue $Reported ($Kind + 'Command') '')
    $Active = Get-PropertyValue $App ($Kind + 'Command')
    $ActiveCommand = [string](Get-PropertyValue $Active 'commandLine' '')
    $ReportedCommands = @((Get-PropertyValue $Reported ($Kind + 'Commands') @()) | ForEach-Object { [string]$_ })
    if ($ReportedCommand) { $ReportedCommands += $ReportedCommand }
    if (-not $ActiveCommand -or $ReportedCommands.Count -eq 0) { return $false }
    if ($Kind -eq 'install' -and $ActiveCommand -in $ReportedCommands) { return $true }
    if (-not $ReportedCommand) { return $false }
    if ($ActiveCommand -ceq $ReportedCommand) { return $true }
    if ($Kind -ne 'install' -or $ReportedCommand -notmatch '^"?([A-Za-z0-9][A-Za-z0-9._+-]*\.exe)"?\s+(.+)$') { return $false }
    $OriginalName = $Matches[1]; $Arguments = $Matches[2]
    $Artifact = Get-PropertyValue $App 'downloadedArtifact'
    $Discovery = Get-PropertyValue $App 'discovery'
    $Selected = Get-PropertyValue $Discovery 'selectedInstaller'
    $Manifest = Get-PropertyValue $Discovery 'manifestMetadata'
    $Filename = [string](Get-PropertyValue $Artifact 'fileName' '')
    $Hash = [string](Get-PropertyValue $Artifact 'sha256' '')
    $Url = $null
    if ($Filename -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*\.exe$' -or
        $ActiveCommand -cne "`"$Filename`" $Arguments" -or
        [string](Get-PropertyValue $Artifact 'version' '') -cne $Version -or
        [string](Get-PropertyValue $Manifest 'packageVersion' '') -cne $Version -or
        [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Artifact 'manifestUrl' '')) -or
        [string](Get-PropertyValue $Artifact 'manifestUrl' '') -cne [string](Get-PropertyValue $Manifest 'source' '') -or
        [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Artifact 'scope' '')) -or
        [string](Get-PropertyValue $Artifact 'scope' '') -ine [string](Get-PropertyValue $Selected 'scope' '') -or
        [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Artifact 'architecture' '')) -or
        [string](Get-PropertyValue $Artifact 'architecture' '') -ine [string](Get-PropertyValue $Selected 'architecture' '') -or
        (Get-PropertyValue $Artifact 'scopeReviewRequired' $true) -ne $false -or
        $Hash -notmatch '^[A-Fa-f0-9]{64}$' -or
        $Hash -ine [string](Get-PropertyValue $Artifact 'manifestSha256' '') -or
        $Hash -ine [string](Get-PropertyValue $Selected 'installerSha256' '') -or
        -not [uri]::TryCreate([string](Get-PropertyValue $Selected 'installerUrl' ''), [UriKind]::Absolute, [ref]$Url) -or
        $Url.Scheme -ne 'https') { return $false }
    $Parts = @([uri]::UnescapeDataString($Url.AbsolutePath).TrimEnd('/') -split '/')
    $Name = $Parts[-1]
    if ($Name -ieq 'download' -and $Parts.Count -ge 2) { $Name = $Parts[-2] }
    return $Name -ieq $OriginalName
}
function Get-ManualBaselineState {
    param($App, [ValidateSet('install','uninstall','detection')][string]$Kind)
    $MatchesBaseline = if ($Kind -eq 'detection') {
        Test-ManualDetectionBaseline (Get-PropertyValue $App 'detection') $App
    } else { Test-ManualCommandBaseline $App $Kind }
    if ($MatchesBaseline) { return 'ManualApproved' }
    $Detection = Get-PropertyValue $App 'detection'
    $Reported = Get-PropertyValue $App 'userReportedTest'
    if ($Kind -eq 'detection' -and (Test-ManualDetectionSelection $Detection $App) -and
        [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Detection 'expectedVersion' '')) -and
        [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Reported 'detectionValue' (Get-PropertyValue $Reported 'displayVersion' '')))) {
        return 'ManualApproved-ValueNeeded'
    }
    if ($null -ne $Reported) {
        $TestedVersion = [string](Get-PropertyValue $Reported 'baselineVersion' (Get-PropertyValue $Reported 'version' ''))
        if ($TestedVersion -and $TestedVersion -cne [string](Get-PropertyValue $App 'version' '') -and
            [string](Get-PropertyValue $Reported 'status' '') -eq 'user-approved-manual-baseline') {
            return 'TemplateAvailable-IdentityReview'
        }
        return 'ReviewRequired'
    }
    $Template = Get-PropertyValue $App 'userApprovedTemplate'
    if ($null -ne $Template) {
        $Value = switch ($Kind) {
            'install' { [string](Get-PropertyValue $Template 'installCommand' '') }
            'uninstall' { [string](Get-PropertyValue $Template 'uninstallCommand' '') }
            'detection' {
                switch ([string](Get-PropertyValue $Template 'detectionMethod' '')) {
                    'file' { [string](Get-PropertyValue $Template 'filePath' '') }
                    'registry' { [string](Get-PropertyValue $Template 'registryPath' '') }
                    'directory' { [string](Get-PropertyValue $Template 'directoryPath' '') }
                    default { '' }
                }
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($Value)) {
            $Prefix = if ((Get-PropertyValue $Template 'approvalStatus' '') -eq 'user-approved') { 'Approved-Recorded' }
                elseif ([string](Get-PropertyValue $Template 'sourceType' '') -eq 'user-manual-test') { 'TemplateApproved' }
                else { 'TemplateRecorded' }
            $Qualifiers = New-Object System.Collections.Generic.List[string]
            if ($Kind -eq 'detection' -and (Get-PropertyValue $Template 'detectionConflict' $false) -eq $true) {
                $Qualifiers.Add('Conflict')
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'install' -and (Get-PropertyValue $Template 'installPlaceholder' $false) -eq $true) {
                $Qualifiers.Add('Placeholder')
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'uninstall' -and [string](Get-PropertyValue $Template 'uninstallProductCodeStatus' '') -eq 'placeholder') {
                $Qualifiers.Add('Placeholder')
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'uninstall' -and [string](Get-PropertyValue $Template 'uninstallProductCodeStatus' '') -eq 'user-supplied-identity-review') {
                $Qualifiers.Add('IdentityReview')
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'detection' -and [string](Get-PropertyValue $Template 'detectionMethod' '') -eq 'registry' -and
                ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Template 'valueName' '')) -or
                 [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Template 'detectionValue' '')))) {
                $Qualifiers.Add('ValueNeeded')
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'detection' -and (Get-PropertyValue $Template 'detectionIdentityReview' $false) -eq $true) {
                $Qualifiers.Add('IdentityReview')
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'detection' -and (Get-PropertyValue $Template 'detectionScopeReview' $false) -eq $true) {
                if (-not $Qualifiers.Contains('ScopeReview')) { $Qualifiers.Add('ScopeReview') }
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'detection' -and [string](Get-PropertyValue $Template 'detectionMethod' '') -eq 'file' -and
                (Get-PropertyValue $Template 'pipelineDetectionSupported' $false) -ne $true) {
                $Qualifiers.Add('PipelineUnsupported')
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'detection' -and [string](Get-PropertyValue $Template 'detectionVersionStatus' '') -eq 'not-specified') {
                $Qualifiers.Add('VersionUnknown')
            }
            if ($Prefix -ne 'TemplateApproved' -and $Kind -eq 'detection' -and [string](Get-PropertyValue $Template 'detectionMethod' '') -eq 'directory') {
                if (-not $Qualifiers.Contains('ScopeReview')) { $Qualifiers.Add('ScopeReview') }
            }
            if ($Prefix -eq 'TemplateApproved' -and $Qualifiers.Count -eq 0) {
                $Qualifiers.Add('Review')
            }
            if ($Qualifiers.Count) { return "$Prefix-$($Qualifiers -join '-')" }
            return $Prefix
        }
    }
    return 'NotRecorded'
}
function Get-ReusableTemplateState {
    param($App)
    if ($null -ne (Get-PropertyValue $App 'userApprovedTemplate')) { return 'Available-IdentityReview' }
    $Reported = Get-PropertyValue $App 'userReportedTest'
    if ([string](Get-PropertyValue $Reported 'status' '') -ne 'user-approved-manual-baseline') { return 'NotRecorded' }
    if (Test-ManualBaselineVersion $App) { return 'CurrentManualBaseline' }
    return 'Available-IdentityReview'
}
function Get-SuppliedDetection {
    param($App)
    $Template = Get-PropertyValue $App 'userApprovedTemplate'
    $Reported = Get-PropertyValue $App 'userReportedTest'
    $Supplied = if ($null -ne $Template) { $Template } else { $Reported }
    $Approval = if ($null -ne $Template) {
        if ([string](Get-PropertyValue $Template 'approvalStatus' '') -eq 'user-approved' -or
            [string](Get-PropertyValue $Template 'sourceType' '') -eq 'user-manual-test') { 'User approved' }
        else { 'User supplied' }
    } elseif ([string](Get-PropertyValue $Reported 'status' '') -eq 'user-approved-manual-baseline') {
        if (Test-ManualBaselineVersion $App) { 'User approved baseline' } else { 'Historical approved baseline' }
    } else { 'Not recorded' }
    $Method = [string](Get-PropertyValue $Supplied 'detectionType' (Get-PropertyValue $Supplied 'detectionMethod' ''))
    $Location = switch ($Method) {
        'registry' { [string](Get-PropertyValue $Supplied 'registryPath' '') }
        'registry-search' { [string](Get-PropertyValue $Supplied 'searchRoot' '') }
        'file' { [string](Get-PropertyValue $Supplied 'filePath' '') }
        'directory' { [string](Get-PropertyValue $Supplied 'directoryPath' '') }
        default { '' }
    }
    $Name = if ($Method -in @('registry','registry-search')) { [string](Get-PropertyValue $Supplied 'valueName' '') } else { '' }
    $Value = if ($Method -eq 'registry') { [string](Get-PropertyValue $Supplied 'detectionValue' (Get-PropertyValue $Supplied 'displayVersion' '')) } else { '' }
    $Comparison = [string](Get-PropertyValue $Supplied 'comparison' '')
    $ComparisonState = if ($Method -eq 'registry-search') { 'Search supplied; comparison not specified.' }
        elseif ($Comparison -in @('exists','presence')) { 'Explicit presence check; no expected value required for presence.' }
        elseif ($Comparison -in @('equals','version-equals')) {
            if ($Value) { 'Equality comparison supplied; expected value recorded.' }
            else { 'Equality comparison: expected value not supplied.' }
        } elseif ($Method -eq 'registry') {
            if ($Value) { 'Expected value supplied; comparison operator not specified.' }
            else { 'Comparison operator and expected value not supplied.' }
        } elseif ($Method -in @('file','directory')) { 'Location supplied; comparison operator not specified.' }
        else { 'Detection input not supplied.' }
    $Pipeline = switch ($Method) {
        'registry' {
            if ($Comparison -in @('exists','presence')) { 'Presence detection is not supported by the current pipeline.' }
            elseif (-not $Name -and -not $Value) { 'For this key, the pipeline needs a registry value name and expected version.' }
            elseif (-not $Name) { 'For this key, the pipeline needs a registry value name.' }
            elseif (-not $Value) { 'For this key, pipeline version comparison needs an expected value.' }
            else { 'For this key, the pipeline requires independently qualified evidence.' }
        }
        'registry-search' { 'Current pipeline needs a concrete registry rule; search can match keys or data.' }
        'file' { 'File detection is not supported by the current pipeline; presence alone does not prove version.' }
        'directory' { 'Directory detection is not supported by the current pipeline; presence alone does not prove version.' }
        default { 'No user-supplied detection location was recorded.' }
    }
    $Scope = if ($Method -eq 'directory' -and $Location -match '(?i)%LocalAppData%') {
        'Per-user location; it may not be visible in system context.'
    } elseif ($Location -match '^(?i:HKCU):') { 'Per-user registry; system context may differ.' } else { '' }
    return [pscustomobject]@{
        Approval=$Approval; Method=$Method; Location=$Location; ValueName=$Name; ExpectedValue=$Value
        Comparison=$Comparison; ComparisonState=$ComparisonState; Pipeline=$Pipeline; Scope=$Scope
        SearchCommand=[string](Get-PropertyValue $Supplied 'searchCommand' '')
        SearchPattern=[string](Get-PropertyValue $Supplied 'searchPattern' '')
        Supplied=(-not [string]::IsNullOrWhiteSpace($Location))
    }
}
function Get-SuppliedManualDisplayLabel {
    param($App, [ValidateSet('install','uninstall','detection')][string]$Kind)
    $Template = Get-PropertyValue $App 'userApprovedTemplate'
    $Reported = Get-PropertyValue $App 'userReportedTest'
    $Supplied = if ($null -ne $Template) { $Template } else { $Reported }
    if ($Kind -eq 'detection') {
        $HasValue = (Get-SuppliedDetection $App).Supplied
    } else {
        $HasValue = -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Supplied ($Kind + 'Command') '')) -or
            @((Get-PropertyValue $Supplied ($Kind + 'Commands') @()) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0
    }
    if (-not $HasValue) { return 'Not recorded' }
    if ($null -ne $Template) {
        if ([string](Get-PropertyValue $Template 'approvalStatus' '') -eq 'user-approved') { return 'User approved' }
        if ([string](Get-PropertyValue $Template 'sourceType' '') -eq 'user-manual-test') { return 'Past approval' }
        return 'User supplied'
    }
    if ([string](Get-PropertyValue $Reported 'status' '') -ne 'user-approved-manual-baseline') { return 'User supplied' }
    if (Test-ManualBaselineVersion $App) { return 'Manual baseline' }
    return 'Past approval'
}
function Test-CommandEvidenceBinding {
    param($Evidence, [string[]]$Values, [switch]$AllowMsiProductCode, [switch]$AllowInstallArguments)
    if (-not (Test-SourceEvidenceCandidate $Evidence)) { return $false }
    $EvidenceValue = [string](Get-PropertyValue $Evidence 'value' '')
    foreach ($Value in $Values) {
        if ([string]::IsNullOrWhiteSpace($Value)) { continue }
        if ($Value -ceq $EvidenceValue) { return $true }
        if ($AllowInstallArguments -and $EvidenceValue -ceq 'MSI /i /qn /norestart' -and
            [string](Get-PropertyValue $Evidence 'sourceType' '') -eq 'windows-installer' -and
            $Value -match '(?i)^\s*"?msiexec(?:\.exe)?"?\s+/i\s+(?:"[^"]+\.msi"|\S+\.msi)\s+/qn\s+/norestart\s*$') { return $true }
        if ($AllowInstallArguments -and ($Value -match '^"[^"]+\.exe"\s+(.+)$' -or
            $Value -match '^\S+\.exe\s+(.+)$') -and $Matches[1] -ceq $EvidenceValue) { return $true }
        if ($AllowMsiProductCode -and $EvidenceValue -match '^\{[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}$' -and
            $Value -match '(?i)^\s*"?msiexec(?:\.exe)?"?\s+/x\s+(\{[0-9a-f-]+\})(?:\s|$)' -and
            $Matches[1] -ieq $EvidenceValue) { return $true }
    }
    return $false
}
function Get-RecordedVerification {
    param($Section, $App)
    $Status = [string](Get-PropertyValue $Section 'verificationStatus' '')
    if ($Status -eq 'failed-in-vm') { return 'RecordedFail' }
    if ((Get-PropertyValue $Section 'vmVerified' $false) -eq $true) {
        if ((Get-PropertyValue $App 'vmVerified' $false) -eq $true) { return 'RecordedPass' }
        return 'HistoricalPass-Unconfirmed'
    }
    return 'NotVerified'
}
function Get-OperatorChecklist {
    param($App, [string]$Status, [string]$Latest)
    $Items = New-Object System.Collections.Generic.List[object]
    $Reported = Get-PropertyValue $App 'userReportedTest'
    $Template = Get-PropertyValue $App 'userApprovedTemplate'
    if ($null -ne $Template) {
        $TemplateApproved = [string](Get-PropertyValue $Template 'approvalStatus' '') -eq 'user-approved' -or
            [string](Get-PropertyValue $Template 'sourceType' '') -eq 'user-manual-test'
        $Items.Add([pscustomobject]@{
            Property='userApprovedTemplate'; State=if ($TemplateApproved) { 'Approved-Recorded' } else { 'User supplied' }
            Value="Reusable $(if ($TemplateApproved) { 'user-approved' } else { 'user-supplied' }) inputs; tested version: $(if ([string](Get-PropertyValue $Template 'testedVersion' '')) { [string](Get-PropertyValue $Template 'testedVersion' '') } else { '<unknown>' }); version hint: $([string](Get-PropertyValue $Template 'versionHint' '<none>')); approved queue version: $([string](Get-PropertyValue $App 'version' '')); install: $([string](Get-PropertyValue $Template 'installCommand' '')); uninstall: $([string](Get-PropertyValue $Template 'uninstallCommand' '')); detection type: $([string](Get-PropertyValue $Template 'detectionMethod' '')); detection: $([string](Get-PropertyValue $Template 'registryPath' (Get-PropertyValue $Template 'filePath' (Get-PropertyValue $Template 'directoryPath' '')))). $([string](Get-PropertyValue $Template 'identityNote' ''))"
        })
        foreach ($Kind in @('install','uninstall','detection')) {
            $TemplateValue = switch ($Kind) {
                'install' { [string](Get-PropertyValue $Template 'installCommand' '') }
                'uninstall' { [string](Get-PropertyValue $Template 'uninstallCommand' '') }
                'detection' { [string](Get-PropertyValue $Template 'registryPath' (Get-PropertyValue $Template 'filePath' (Get-PropertyValue $Template 'directoryPath' ''))) }
            }
            if ($TemplateValue) {
                $Items.Add([pscustomobject]@{
                    Property="userApprovedTemplate.$Kind"
                    State=(Get-ManualBaselineState $App $Kind)
                    Value=$TemplateValue
                })
            }
        }
        if ([string](Get-PropertyValue $Template 'detectionMethod' '') -eq 'registry') {
            $PresenceRule = [string](Get-PropertyValue $Template 'comparison' '') -in @('exists','presence')
            foreach ($Field in @('valueName','detectionValue')) {
                $TemplateFieldValue = [string](Get-PropertyValue $Template $Field '')
                $Items.Add([pscustomobject]@{
                    Property="userApprovedTemplate.$Field"
                    State=if ($TemplateFieldValue) { 'Recorded' } elseif ($PresenceRule) { 'Optional for presence' } else { 'Pipeline input needed' }
                    Value=if ($TemplateFieldValue) { $TemplateFieldValue } elseif ($PresenceRule) {
                        'Not needed for the supplied presence rule; current pipeline does not support that rule.'
                    } elseif ($Field -eq 'valueName') {
                        'Registry key supplied; current pipeline needs a value name for version comparison.'
                    } else { 'Version comparison: expected value not supplied. Do not infer it from a stale candidate.' }
                })
            }
        }
        $VersionHint = [string](Get-PropertyValue $Template 'versionHint' '')
        $QueueVersion = [string](Get-PropertyValue $App 'version' '')
        if ($VersionHint -or (Get-PropertyValue $Template 'versionDecisionRequired' $false)) {
            $Items.Add([pscustomobject]@{
                Property='userApprovedTemplate.version'
                State=if ((Get-PropertyValue $Template 'versionDecisionRequired' $false) -or ($VersionHint -and $VersionHint -notmatch [regex]::Escape($QueueVersion))) { 'Version decision required' } else { 'Version not confirmed' }
                Value="Approved queue version: $QueueVersion; filename/version hint: $(if ($VersionHint) { $VersionHint } else { '<not supplied>' }); tested version: $(if ([string](Get-PropertyValue $Template 'testedVersion' '')) { [string](Get-PropertyValue $Template 'testedVersion' '') } else { '<unknown>' }). No version change was made."
            })
        }
        if ([string](Get-PropertyValue $Template 'detectionMethod' '') -eq 'registry') {
            if ((Get-PropertyValue $Template 'detectionIdentityReview' $false) -eq $true) {
                $Items.Add([pscustomobject]@{ Property='userApprovedTemplate.detectionIdentityReview'; State='Identity review'; Value='User-supplied registry key is recorded but not bound to the selected installer identity.' })
            }
        }
        if ([string](Get-PropertyValue $Template 'detectionMethod' '') -eq 'file' -and
            (Get-PropertyValue $Template 'pipelineDetectionSupported' $false) -ne $true) {
            $Items.Add([pscustomobject]@{ Property='userApprovedTemplate.detectionDeployment'; State='Pipeline unsupported'; Value='File existence alone does not establish version; current Phase 3/4 require registry detection. This user-approved file rule remains recorded, not silently converted.' })
        }
        if ([string](Get-PropertyValue $Template 'uninstallProductCodeStatus' '') -eq 'placeholder') {
            $Items.Add([pscustomobject]@{ Property='userApprovedTemplate.uninstallProductCode'; State='MissingRequired'; Value='Replace {PRODUCT-CODE-GUID} only with a ProductCode bound to the selected MSI; the prior supplied code is preserved in supersededTemplateHistory and not substituted.' })
        }
    }
    if ($null -ne $Reported) {
        $ManualCurrent = Test-ManualBaselineVersion $App
        $BaselineState = if ($ManualCurrent) { 'Approved baseline' }
            elseif ([string](Get-PropertyValue $Reported 'status' '') -eq 'user-approved-manual-baseline') { 'Historical template' }
            else { 'Unapproved report' }
        $VmContext = if ((Get-PropertyValue $App 'vmVerified' $false) -eq $true) {
            'Pipeline VM verification is recorded separately; current-artifact binding not confirmed here.'
        } else { 'A pipeline VM pass is not recorded for the current queue state.' }
        $Items.Add([pscustomobject]@{ Property='userReportedTest'; State=$BaselineState; Value="Manual-test report, baseline version $([string](Get-PropertyValue $Reported 'baselineVersion' (Get-PropertyValue $Reported 'version' ''))); binding: $([string](Get-PropertyValue $Reported 'versionBinding' 'confirmed')); installer: $([string](Get-PropertyValue $Reported 'installerFilename' '<unspecified>')); install: $([string](Get-PropertyValue $Reported 'installCommand' ((@(Get-PropertyValue $Reported 'installCommands' @())) -join ' OR '))); uninstall: $([string](Get-PropertyValue $Reported 'uninstallCommand' '<not supplied>')); detection type: $([string](Get-PropertyValue $Reported 'detectionType' 'registry')); registry path: $([string](Get-PropertyValue $Reported 'registryPath' '<not supplied>')); file path: $([string](Get-PropertyValue $Reported 'filePath' '<not applicable>')); value name: $([string](Get-PropertyValue $Reported 'valueName' '<not supplied>')). $VmContext User-tested installer hash not established by this report." })
    }
    $Detection = Get-PropertyValue $App 'detection'
    $Discovery = Get-PropertyValue $App 'discovery'
    $Candidate = Get-PropertyValue $Discovery 'detectionCandidate'
    $Install = Get-PropertyValue $App 'installCommand'
    $Uninstall = Get-PropertyValue $App 'uninstallCommand'
    if ($Status -eq 'ApprovalRequired') {
        $Items.Add([pscustomobject]@{ Property='version'; State='Approval required'; Value="No approved version is recorded; available: $Latest. Explicit approval is required before processing." })
    } elseif ($Status -eq 'UpdateAvailable') {
        $Items.Add([pscustomobject]@{ Property='version'; State='Update optional'; Value="Approved: $([string](Get-PropertyValue $App 'version' '')); available: $Latest. The approved version can continue if other safeguards pass. Explicit approval is required only to change versions." })
    } elseif ($Status -eq 'ApprovedManifestUnavailable') {
        $Items.Add([pscustomobject]@{ Property='discovery.manifestMetadata'; State='Approved manifest 404'; Value="WinGet reported latest $Latest; the approved version $([string](Get-PropertyValue $App 'version' '')) was not found at its exact manifest URL. Prior discovery metadata may be stale. Supply a valid source for the approved release or explicitly choose another version; no downgrade was approved." })
    } elseif ($Status -eq 'DiscoveryFailed') {
        $Items.Add([pscustomobject]@{ Property='discovery.status'; State='Refresh failed'; Value='Latest version is unknown; inspect the discovery error before deciding.' })
    }
    $DetectionFields = if ([string](Get-PropertyValue $Detection 'method' '') -eq 'file') {
        @('method','filePath')
    } elseif ([string](Get-PropertyValue $Detection 'method' '') -eq 'registry-search') {
        @('method','searchRoot','searchPattern','searchCommand','valueName')
    } else { @('method','registryPath','valueName','expectedVersion') }
    foreach ($Field in $DetectionFields) {
        $Active = [string](Get-PropertyValue $Detection $Field '')
        $CandidateValue = [string](Get-PropertyValue $Candidate $Field '')
        if ($Field -eq 'registryPath' -and -not $CandidateValue) { $CandidateValue = [string](Get-PropertyValue (Get-PropertyValue $Detection 'evidence') 'value' '') }
        if ($Field -eq 'filePath' -and -not $CandidateValue) { $CandidateValue = [string](Get-PropertyValue (Get-PropertyValue $Detection 'evidence') 'value' '') }
        if ($Field -eq 'expectedVersion' -and -not $CandidateValue) { $CandidateValue = [string](Get-PropertyValue (Get-PropertyValue $Detection 'versionEvidence') 'value' '') }
        $State = if ([string]::IsNullOrWhiteSpace($Active)) { 'Missing active' }
            elseif (Test-ManualDetectionSelection $Detection $App) { 'Manual baseline' }
            else { 'Recorded; review' }
        $Context = "Active: $(if ($Active) { $Active } else { '<missing>' })"
        if ($Field -in @('expectedVersion','valueName') -and -not $Active -and (Test-ManualDetectionSelection $Detection $App)) {
            $Context = 'Detection location supplied; current pipeline version comparison needs an expected value.'
        }
        if ($Field -eq 'valueName' -and -not $Active -and (Test-ManualDetectionSelection $Detection $App)) {
            $Context = 'Exact registry value name was not supplied; no value name inferred.'
        }
        if ($CandidateValue -and $CandidateValue -cne $Active) { $Context += "; candidate, not verified: $CandidateValue" }
        $Items.Add([pscustomobject]@{ Property="detection.$Field"; State=$State; Value=$Context })
    }
    if ([string](Get-PropertyValue $Detection 'method' '') -eq 'registry-search') {
        $Items.Add([pscustomobject]@{ Property='detection.registryPath'; State='Deployment incomplete'; Value='The user-tested search is not a concrete registry key or deployable detection rule. The search matches keys and data, not only DisplayName.' })
    } elseif ([string](Get-PropertyValue $Detection 'method' '') -eq 'file') {
        $Items.Add([pscustomobject]@{ Property='detection.method'; State='Pipeline unsupported'; Value='File existence alone does not establish a version. Current wrapper and VM validation phases support registry detection only; retain the file baseline but do not treat it as a deployable pipeline rule.' })
    }
    $EvidencePairs = New-Object System.Collections.Generic.List[object]
    if ([string](Get-PropertyValue $Detection 'method' '') -eq 'file') {
        $EvidencePairs.Add([pscustomobject]@{
            Property='detection.fileEvidence'; Evidence=(Get-PropertyValue $Detection 'evidence'); CandidateEvidence=$null
            Value=[string](Get-PropertyValue $Detection 'filePath' '')
        })
    } else {
        $EvidencePairs.Add([pscustomobject]@{
            Property='detection.evidence'; Evidence=(Get-PropertyValue $Detection 'evidence')
            CandidateEvidence=(Get-PropertyValue $Candidate 'evidence'); Value=[string](Get-PropertyValue $Detection 'registryPath' '')
        })
        $EvidencePairs.Add([pscustomobject]@{
            Property='detection.versionEvidence'; Evidence=(Get-PropertyValue $Detection 'versionEvidence')
            CandidateEvidence=(Get-PropertyValue $Candidate 'versionEvidence'); Value=[string](Get-PropertyValue $Detection 'expectedVersion' '')
        })
    }
    foreach ($Pair in $EvidencePairs) {
        $Evidence = $Pair.Evidence
        if ([string](Get-PropertyValue $Evidence 'evidenceStatus' '') -ne 'user-approved-manual-baseline' -and -not (Test-SourceEvidenceCandidate $Evidence)) { $Evidence = $Pair.CandidateEvidence }
        $Source = [string](Get-PropertyValue $Evidence 'source' '')
        $State = if ([string](Get-PropertyValue $Pair.Evidence 'evidenceStatus' '') -eq 'user-approved-manual-baseline' -and
            [string](Get-PropertyValue $Pair.Evidence 'value' '') -ceq $Pair.Value -and $Pair.Value -and (Test-ManualDetectionSelection $Detection $App)) { 'Manual baseline' }
            elseif (Test-BoundEvidence $Pair.Evidence $Pair.Value) { 'Candidate bound' } elseif ($Source) { 'Unbound candidate' } else { 'Evidence missing' }
        $Items.Add([pscustomobject]@{ Property=$Pair.Property; State=$State; Value=$(if ($Source) { "Source: $Source" } else { 'Provide a source for the selected value; Phase 2 may produce MSI metadata.' }) })
    }
    foreach ($Pair in @(@('installCommand', $Install), @('uninstallCommand', $Uninstall))) {
        $Command = [string](Get-PropertyValue $Pair[1] 'commandLine' '')
        $Evidence = Get-PropertyValue $Pair[1] 'evidence'
        if ($Pair[0] -eq 'installCommand' -and $null -eq $Evidence) {
            $Evidence = Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgsEvidence'
        }
        if ($Pair[0] -eq 'installCommand') {
            $Bound = Test-CommandEvidenceBinding $Evidence @($Command, [string](Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgs' '')) -AllowInstallArguments
        } else {
            $Bound = Test-CommandEvidenceBinding $Evidence @($Command) -AllowMsiProductCode
        }
        $CommandKind = if ($Pair[0] -eq 'installCommand') { 'install' } else { 'uninstall' }
        $TemplateCommand = [string](Get-PropertyValue $Template $Pair[0] '')
        $State = if (-not $Command -and $TemplateCommand) { 'Active missing' }
            elseif (-not $Command) { 'Missing command' }
            elseif (Test-ManualCommandBaseline $App $CommandKind) { 'Manual baseline' }
            elseif ([string](Get-PropertyValue $Evidence 'evidenceStatus' '') -eq 'user-approved-manual-baseline') { 'Manual mismatch' }
            elseif (-not (Test-SourceEvidenceCandidate $Evidence)) { 'Evidence missing' }
            elseif (-not $Bound) { 'Evidence unbound' } else { 'Candidate; review' }
        $Source = [string](Get-PropertyValue $Evidence 'source' '')
        $Context = if ($Command) { $Command }
            elseif ($TemplateCommand) { "<active command missing>; approved template recorded: $TemplateCommand. Review artifact identity and pipeline qualification before use." }
            else { '<missing>; supply command or source, or allow Phase 2 to derive supported MSI metadata.' }
        if ($Pair[0] -eq 'installCommand' -and @((Get-PropertyValue $Reported 'installCommands' @())).Count -gt 1) {
            $Context += '; approved alternatives: ' + (@(Get-PropertyValue $Reported 'installCommands' @()) -join ' OR ')
        }
        if ($Pair[0] -eq 'uninstallCommand' -and [string](Get-PropertyValue $Reported 'uninstallCommandStatus' '') -eq 'MissingRequired-ProductCodePlaceholder') {
            $Context += '; unresolved ProductCode placeholder is not used; existing active MSI ProductCode command is preserved.'
        }
        if ($Source) { $Context += "; source: $Source" }
        if ($State -eq 'Manual baseline') { $Context += '; user-approved manual test; not independently accepted as pipeline static evidence or proof of the tested installer hash.' }
        $Items.Add([pscustomobject]@{ Property="$($Pair[0]).commandLine"; State=$State; Value=$Context })
    }
    if (@('install','uninstall','detection' | Where-Object { (Get-ManualBaselineState $App $_) -like 'ManualApproved*' }).Count -gt 0) {
        $Items.Add([pscustomobject]@{ Property='pipelineGate.staticEvidence'; State='Separate gate'; Value='Independent source-qualified static evidence is required for Phase 3; see pipeline static findings for outstanding items.' })
        $Items.Add([pscustomobject]@{ Property='pipelineGate.artifactIntegrity'; State='Separate gate'; Value='Phase 1 does not verify installer bytes. Phase 2 verifies the downloaded installer against the selected manifest hash.' })
        $Items.Add([pscustomobject]@{ Property='pipelineGate.vmVerification'; State='Separate gate'; Value='Pipeline VM status is reported separately below; manual tests do not satisfy the existing VM/release gate.' })
    }
    $Selected = Get-PropertyValue $Discovery 'selectedInstaller'
    $Arch = [string](Get-PropertyValue $App 'architecture' '')
    $Scope = [string](Get-PropertyValue $App 'installBehavior' '')
    $SelectedScope = [string](Get-PropertyValue $Selected 'scope' '')
    if ($null -eq $Selected) {
        $Options = @((Get-PropertyValue $Discovery 'installerCandidates' @()) | ForEach-Object {
            "{0}/{1}/{2}" -f (Get-PropertyValue $_ 'architecture' ''),(Get-PropertyValue $_ 'scope' ''),(Get-PropertyValue $_ 'installerType' '')
        } | Select-Object -Unique) -join ', '
        if (-not $Arch) {
            $Items.Add([pscustomobject]@{ Property='architecture'; State='Unspecified'; Value='Confirm the target device architecture; discovery could not select an unambiguous installer.' })
        }
        $Items.Add([pscustomobject]@{ Property='discovery.selectedInstaller'; State='Selection unresolved'; Value="Generated field, not manually approved. Target architecture: $(if ($Arch) { $Arch } else { '<unspecified>' }); installBehavior: $Scope; manifest options architecture/scope/type: $(if ($Options) { $Options } else { '<unknown>' }). Confirm the desired compatible installer and source." })
    } elseif (($SelectedScope -eq 'user' -and $Scope -eq 'system') -or ($SelectedScope -eq 'machine' -and $Scope -eq 'user')) {
        $Items.Add([pscustomobject]@{ Property='installBehavior'; State='Scope conflict'; Value="Configured: $Scope; discovery.selectedInstaller.scope: $SelectedScope. Decide intended deployment scope and supply compatible installer if needed." })
    }
    return @($Items.ToArray())
}
function Write-ChecklistTable {
    param([string]$Id, [object[]]$Items, [int]$Width = 100)
    $Width = [Math]::Max(72, [Math]::Min(120, $Width))
    $Widths = @(31, 20, ($Width - 57))
    Write-Host ""
    Write-Host ("APP: $Id") -ForegroundColor Cyan
    foreach ($Item in @([pscustomobject]@{ Property='PROPERTY / VARIABLE'; State='STATE'; Value='CURRENT VALUE / ACTION' }) + $Items) {
        $Columns = @([string]$Item.Property, [string]$Item.State, [string]$Item.Value)
        $Positions = @(0,0,0)
        do {
            $Parts = for ($i = 0; $i -lt 3; $i++) {
                $Remaining = $Columns[$i].Length - $Positions[$i]
                $Length = [Math]::Min($Widths[$i], [Math]::Max(0, $Remaining))
                $Part = if ($Length -gt 0) { $Columns[$i].Substring($Positions[$i], $Length) } else { '' }
                $Positions[$i] += $Length
                $Part.PadRight($Widths[$i])
            }
            Write-Host ($Parts -join ' | ')
        } while ($Positions[0] -lt $Columns[0].Length -or $Positions[1] -lt $Columns[1].Length -or $Positions[2] -lt $Columns[2].Length)
        if ($Item.Property -eq 'PROPERTY / VARIABLE') { Write-Host ('-' * $Width) }
    }
}
function Get-VersionRelationship {
    param([string]$Approved, [string]$Available)
    if ($Approved -notmatch '^[0-9]+(?:\.[0-9]+)*$' -or $Available -notmatch '^[0-9]+(?:\.[0-9]+)*$') {
        return 'Order unknown'
    }
    $OldParts = $Approved.Split('.')
    $NewParts = $Available.Split('.')
    for ($i = 0; $i -lt [Math]::Max($OldParts.Length, $NewParts.Length); $i++) {
        $OldPart = if ($i -lt $OldParts.Length) { $OldParts[$i].TrimStart('0') } else { '' }
        $NewPart = if ($i -lt $NewParts.Length) { $NewParts[$i].TrimStart('0') } else { '' }
        if (-not $OldPart) { $OldPart = '0' }
        if (-not $NewPart) { $NewPart = '0' }
        if ($NewPart.Length -gt $OldPart.Length) { return 'Newer' }
        if ($NewPart.Length -lt $OldPart.Length) { return 'Older' }
        $Comparison = [string]::CompareOrdinal($NewPart, $OldPart)
        if ($Comparison -gt 0) { return 'Newer' }
        if ($Comparison -lt 0) { return 'Older' }
    }
    return 'Same numeric'
}
function Write-VersionReviewSummary {
    param([object[]]$Rows)
    $Updates = @($Rows | Where-Object { $_.Status -eq 'UpdateAvailable' })
    $Approvals = @($Rows | Where-Object { $_.Status -eq 'ApprovalRequired' })
    $Failures = @($Rows | Where-Object { $_.Status -in @('ApprovedManifestUnavailable', 'DiscoveryFailed') })
    Write-Host ''
    Write-Host 'VERSION CHANGES AVAILABLE FOR REVIEW' -ForegroundColor Cyan
    Write-Host 'For an approved version, approval is needed only to change it.'
    Write-Host 'The approved version can continue if other safeguards pass.'
    Write-Host 'No version is changed or approved automatically.'
    if ($Updates.Count -eq 0) {
        Write-Host 'No version changes identified among successful discoveries.'
    } else {
        Write-Host ('{0} | {1} | {2} | {3}' -f 'Winget ID'.PadRight(32), 'Approved'.PadRight(13), 'Available'.PadRight(13), 'Comparison')
        Write-Host ('-' * 80)
        foreach ($Row in $Updates) {
            $Id = [string]$Row.WingetId
            $Approved = [string]$Row.ApprovedVersion
            $Available = [string]$Row.DiscoveredVersion
            $Comparison = Get-VersionRelationship -Approved $Approved -Available $Available
            if ($Id.Length -le 32 -and $Approved.Length -le 13 -and $Available.Length -le 13) {
                Write-Host ('{0} | {1} | {2} | {3}' -f $Id.PadRight(32), $Approved.PadRight(13), $Available.PadRight(13), $Comparison)
            } else {
                Write-Host $Id
                Write-Host "  Approved: $Approved"
                Write-Host "  Available: $Available"
                Write-Host "  Comparison: $Comparison"
            }
        }
    }
    if ($Approvals.Count -gt 0) {
        Write-Host ''
        Write-Host 'NO APPROVED VERSION: APPROVAL REQUIRED BEFORE PROCESSING' -ForegroundColor Yellow
        foreach ($Row in $Approvals) {
            Write-Host ("  {0}" -f $Row.WingetId)
            Write-Host ("    Available: {0}" -f $Row.DiscoveredVersion)
        }
    }
    if ($Failures.Count -gt 0) {
        Write-Host ''
        Write-Host 'DISCOVERY OR APPROVED-SOURCE ISSUES (SEPARATE FROM UPDATES)' -ForegroundColor Yellow
        foreach ($Row in $Failures) {
            Write-Host ("  {0}" -f $Row.WingetId)
            if ($Row.Status -eq 'ApprovedManifestUnavailable') {
                Write-Host ("    Approved: {0}; available: {1}" -f $Row.ApprovedVersion, $Row.DiscoveredVersion)
                Write-Host '    Exact approved-version manifest unavailable; resolve the source before proceeding.'
            } else {
                Write-Host '    Discovery failed; inspect the reported error before proceeding.'
            }
        }
    }
}
function ConvertTo-ManualStatusDisplay {
    param([string]$Status)
    if ($Status -eq 'ManualApproved') { return [pscustomobject]@{ Label='Manual baseline'; Actions=@() } }
    if ($Status -eq 'ManualApproved-ValueNeeded') { return [pscustomobject]@{ Label='Manual baseline'; Actions=@('Version comparison: expected value not supplied.') } }
    if ($Status -eq 'TemplateAvailable-IdentityReview') { return [pscustomobject]@{ Label='Historical'; Actions=@('Confirm identity against the selected artifact.') } }
    if ($Status -eq 'ReviewRequired') { return [pscustomobject]@{ Label='Needs review'; Actions=@('Active input needs review against the supplied baseline.') } }
    if ($Status -eq 'NotRecorded') { return [pscustomobject]@{ Label='Not recorded'; Actions=@('No user input was recorded.') } }
    $Label = ''
    $Suffix = ''
    foreach ($Pair in @(
        @('Approved-Recorded', 'User approved'),
        @('TemplateApproved', 'Past approval'),
        @('TemplateRecorded', 'User supplied')
    )) {
        if ($Status -ceq $Pair[0] -or $Status.StartsWith($Pair[0] + '-', [StringComparison]::Ordinal)) {
            $Label = $Pair[1]
            $Suffix = $Status.Substring($Pair[0].Length).TrimStart('-')
            break
        }
    }
    if (-not $Label) {
        return [pscustomobject]@{ Label='Unknown'; Actions=@('Unrecognized status. See the full value in the discovery CSV.') }
    }
    $Reasons = @{
        Conflict='Supplied input conflicts and needs review.'
        Placeholder='A placeholder needs a confirmed value.'
        IdentityReview='Confirm identity against the selected artifact.'
        ValueNeeded='Version comparison: expected value not supplied.'
        ScopeReview='Deployment scope needs review.'
        PipelineUnsupported='Detection method is unsupported by the pipeline.'
        VersionUnknown='Detection version is unknown.'
        Review='Input needs further review.'
    }
    $Actions = @()
    if ($Suffix) {
        foreach ($Qualifier in $Suffix.Split('-')) {
            if (-not $Reasons.ContainsKey($Qualifier)) {
                $Actions += 'Unrecognized condition. See the full value in the discovery CSV.'
            } else {
                $Actions += $Reasons[$Qualifier]
            }
        }
    }
    return [pscustomobject]@{ Label=$Label; Actions=$Actions }
}
function Write-ManualStatusTable {
    param([object[]]$Rows, [int]$Width = 100)
    $Width = [Math]::Max(80, $Width)
    $IdWidth = 32
    $CellWidth = [Math]::Max(15, [Math]::Min(24, [int][Math]::Floor(($Width - $IdWidth - 3) / 3)))
    $Fields = @('ManualInstall', 'ManualUninstall', 'ManualDetection')
    $FieldNames = @('Install', 'Uninstall', 'Detection')
    $Actions = New-Object System.Collections.Generic.List[object]
    Write-Host 'Approval refers to user inputs, not verification of the current artifact.'
    Write-Host ('{0} {1} {2} {3}' -f 'WingetId'.PadRight($IdWidth), 'Install'.PadRight($CellWidth), 'Uninstall'.PadRight($CellWidth), 'Detection')
    Write-Host ('-' * ($IdWidth + 3 + 3 * $CellWidth))
    foreach ($Row in $Rows) {
        $Id = [string]$Row.WingetId
        $Labels = @()
        for ($c = 0; $c -lt $Fields.Count; $c++) {
            $Display = ConvertTo-ManualStatusDisplay ([string](Get-PropertyValue $Row $Fields[$c] ''))
            $SuppliedLabel = [string](Get-PropertyValue $Row ('Supplied' + $FieldNames[$c] + 'Label') '')
            $Labels += if ($SuppliedLabel) { $SuppliedLabel } else { $Display.Label }
            foreach ($Reason in @($Display.Actions)) {
                if ($Reason -in @('Version comparison: expected value not supplied.','Detection version is unknown.') -and $Fields[$c] -eq 'ManualDetection') {
                    $SuppliedMethod = [string](Get-PropertyValue $Row 'SuppliedDetectionMethod' '')
                    $Comparison = [string](Get-PropertyValue $Row 'SuppliedDetectionComparison' '')
                    if ($Comparison -in @('exists','presence') -or
                        ($Reason -eq 'Version comparison: expected value not supplied.' -and $SuppliedMethod -and $SuppliedMethod -ne 'registry')) { continue }
                }
                if ($Reason -eq 'A placeholder needs a confirmed value.' -and $Fields[$c] -eq 'ManualUninstall') {
                    $Reason = if ([string](Get-PropertyValue $Row 'TemplateUninstallProductCodeStatus' '') -eq 'placeholder') {
                        'Product code placeholder needs an artifact-bound value.'
                    } else { 'Uninstall command contains a placeholder.' }
                } elseif ($Reason -eq 'A placeholder needs a confirmed value.' -and $Fields[$c] -eq 'ManualInstall') {
                    $Reason = 'Install command contains a placeholder.'
                }
                $Actions.Add([pscustomobject]@{ Id=$Id; Field=$FieldNames[$c]; Reason=$Reason })
            }
        }
        if ((Get-PropertyValue $Row 'TemplateVersionDecisionRequired' $false) -eq $true -or
            [string](Get-PropertyValue $Row 'TemplateVersionDecisionRequired' '') -eq 'True') {
            $Actions.Add([pscustomobject]@{ Id=$Id; Field='Version'; Reason='Choose whether to keep or change the approved version.' })
        }
        $ManualPlaceholder = [string](Get-PropertyValue $Row 'ManualUninstallProductCodePlaceholder' '')
        if ($ManualPlaceholder) {
            $Actions.Add([pscustomobject]@{ Id=$Id; Field='Uninstall'; Reason="Replace $ManualPlaceholder only with a product code bound to the selected artifact." })
        }
        if ($Id.Length -gt $IdWidth) {
            Write-Host $Id
            $Id = ''
        }
        Write-Host ('{0} {1} {2} {3}' -f $Id.PadRight($IdWidth), $Labels[0].PadRight($CellWidth), $Labels[1].PadRight($CellWidth), $Labels[2])
    }
    Write-Host 'Manual baseline is user-approved; active inputs may still need review.'
    Write-Host 'Past approval is an earlier approved user-reported template.'
    Write-Host 'User supplied means no approval is recorded.'
    Write-Host ''
    Write-Host 'ACTION NEEDED'
    if ($Actions.Count -eq 0) {
        Write-Host 'No outstanding manual input issues.'
    } else {
        Write-Host ('{0} | {1} | {2}' -f 'WingetId'.PadRight($IdWidth), 'Field'.PadRight(9), 'Reason')
        $ReasonWidth = $Width - $IdWidth - 9 - 6
        $PreviousId = ''
        foreach ($Action in $Actions) {
            $Id = if ($Action.Id -ceq $PreviousId) { '' } else { $Action.Id }
            if ($Id.Length -gt $IdWidth) {
                Write-Host $Id
                $Id = ''
            }
            $Line = ''
            $First = $true
            foreach ($Word in $Action.Reason.Split(' ')) {
                if ($Line -and ($Line.Length + 1 + $Word.Length) -gt $ReasonWidth) {
                    Write-Host ('{0} | {1} | {2}' -f $Id.PadRight($IdWidth), $Action.Field.PadRight(9), $Line)
                    $Id = ''
                    $First = $false
                    $Line = $Word
                } elseif ($Line) { $Line += ' ' + $Word } else { $Line = $Word }
            }
            $Field = if ($First) { $Action.Field } else { '' }
            Write-Host ('{0} | {1} | {2}' -f $Id.PadRight($IdWidth), $Field.PadRight(9), $Line)
            $PreviousId = $Action.Id
        }
    }
}
function Write-DetectionInputTiles {
    param([object[]]$Rows, [int]$Width = 100)
    $Width = [Math]::Max(80, [Math]::Min(120, $Width))
    Write-Host ('+' + ('-' * ($Width - 2)) + '+')
    Write-Host ('| ' + 'SUPPLIED DETECTION DETAILS'.PadRight($Width - 4) + ' |')
    Write-Host ('+' + ('-' * ($Width - 2)) + '+')
    foreach ($Row in $Rows) {
        Write-Host ''
        Write-Host $Row.WingetId
        $Method = [string](Get-PropertyValue $Row 'SuppliedDetectionMethod' '')
        $Name = [string](Get-PropertyValue $Row 'SuppliedDetectionValueName' '')
        $Expected = [string](Get-PropertyValue $Row 'SuppliedDetectionExpectedValue' '')
        if ($Method -eq 'registry' -and -not $Name) { $Name = 'Not supplied' }
        if ($Method -eq 'registry' -and -not $Expected) {
            $Expected = if ([string](Get-PropertyValue $Row 'SuppliedDetectionComparison' '') -in @('exists','presence')) { 'Not needed for presence' } else { 'Not supplied' }
        }
        $ActiveMethod = [string](Get-PropertyValue $Row 'DetectionMethod' '')
        $ActiveLocation = switch ($ActiveMethod) {
            'registry' { [string](Get-PropertyValue $Row 'DetectionRegistryPath' '') }
            'registry-search' { [string](Get-PropertyValue $Row 'DetectionSearchRoot' '') }
            'file' { [string](Get-PropertyValue $Row 'DetectionFilePath' '') }
            default { '' }
        }
        $Difference = if ($ActiveLocation -and $ActiveLocation -cne [string](Get-PropertyValue $Row 'SuppliedDetectionLocation' '')) {
            'Active location differs from the supplied location; review both before use.'
        } else { '' }
        $Items = @(
            @('Approval', [string](Get-PropertyValue $Row 'SuppliedDetectionApproval' 'Not recorded')),
            @('Type', [string](Get-PropertyValue $Row 'SuppliedDetectionMethod' '')),
            @('Location', [string](Get-PropertyValue $Row 'SuppliedDetectionLocation' '')),
            @('Value name', $Name),
            @('Expected value', $Expected),
            @('Search pattern', [string](Get-PropertyValue $Row 'SuppliedDetectionSearchPattern' '')),
            @('Search command', [string](Get-PropertyValue $Row 'SuppliedDetectionSearchCommand' '')),
            @('Rule', [string](Get-PropertyValue $Row 'SuppliedDetectionComparisonState' '')),
            @('Pipeline', [string](Get-PropertyValue $Row 'SuppliedDetectionPipeline' '')),
            @('Scope', [string](Get-PropertyValue $Row 'SuppliedDetectionScope' '')),
            @('Active type', $ActiveMethod),
            @('Active location', $ActiveLocation),
            @('Active value name', [string](Get-PropertyValue $Row 'DetectionValueName' '')),
            @('Active expected version', [string](Get-PropertyValue $Row 'DetectionExpectedVersion' '')),
            @('Active rule review', $Difference)
        )
        foreach ($Item in $Items) {
            if ([string]::IsNullOrWhiteSpace($Item[1])) { continue }
            $Prefix = '  ' + $Item[0] + ': '
            $Indent = ' ' * $Prefix.Length
            $Available = $Width - $Prefix.Length
            $Line = ''
            foreach ($Part in [regex]::Split($Item[1], '(?<=[\\\s])')) {
                if (-not $Part) { continue }
                if ($Line -and ($Line.Length + $Part.Length) -gt $Available) {
                    Write-Host ($Prefix + $Line.TrimEnd())
                    $Prefix = $Indent
                    $Line = $Part.TrimStart()
                } else { $Line += $Part }
            }
            if ($Line) { Write-Host ($Prefix + $Line.TrimEnd()) }
        }
    }
}
function Set-PropertyValue {
    param($Object, [string]$Name, $Value)
    $Property = $Object.PSObject.Properties[$Name]
    if ($null -eq $Property) {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    } else { $Property.Value = $Value }
}
function Get-FolderSegment {
    param([string]$Text)
    $Clean = ($Text -replace '[^A-Za-z0-9._-]+', '-').Trim('-','.')
    if ([string]::IsNullOrWhiteSpace($Clean)) { throw "Invalid folder segment: $Text" }
    return $Clean
}
function Get-WingetInstallerManifestUrl {
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Version)
    $Parts = @($Id.Split('.'))
    if ($Parts.Count -lt 2 -or
        @($Parts | Where-Object { $_ -notmatch '^[A-Za-z0-9][A-Za-z0-9_+-]*$' }).Count -gt 0) {
        throw "Cannot construct a safe WinGet manifest path for '$Id'."
    }
    if ([string]::IsNullOrWhiteSpace($Version) -or $Version -in @('.', '..') -or
        $Version -match '[/\\\x00-\x1f\x7f]') {
        throw "Cannot construct a safe WinGet manifest path for version '$Version'."
    }
    $PathParts = @($Parts[0].Substring(0, 1).ToLowerInvariant()) + $Parts + @($Version, "$Id.installer.yaml")
    $EncodedParts = @($PathParts | ForEach-Object { [uri]::EscapeDataString($_) })
    return 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/' + ($EncodedParts -join '/')
}
function Get-YamlScalar {
    param([string]$Text, [string]$Name, [ValidateSet('Any','Root','Installer')][string]$Level = 'Any')
    $Prefix = switch ($Level) {
        'Root' { '' }
        'Installer' { '(?:  |- )' }
        default { '[ \t]*(?:-[ \t]*)?' }
    }
    $Pattern = '(?m)^' + $Prefix + [regex]::Escape($Name) + ':[ \t]*(?<value>.*?)[ \t]*$'
    $Match = [regex]::Match($Text, $Pattern)
    if (-not $Match.Success) { return '' }
    return $Match.Groups['value'].Value.Trim().Trim('"', "'")
}
function Get-YamlMapValue {
    param([string]$Text, [string]$SectionName, [string]$Name, [int]$SectionIndent = -1)
    $Lines = @($Text -split "`r?`n")
    for ($Index = 0; $Index -lt $Lines.Count; $Index++) {
        if ($Lines[$Index] -notmatch '^(?<indent>[ ]*)' + [regex]::Escape($SectionName) + ':[ ]*$') { continue }
        $Indent = $Matches.indent.Length
        if ($SectionIndent -ge 0 -and $Indent -ne $SectionIndent) { continue }
        for ($Next = $Index + 1; $Next -lt $Lines.Count; $Next++) {
            $Line = $Lines[$Next]
            if ([string]::IsNullOrWhiteSpace($Line)) { continue }
            $Leading = ([regex]::Match($Line, '^[ ]*')).Length
            if ($Leading -le $Indent) { break }
            if ($Line -match '^[ ]+' + [regex]::Escape($Name) + ':[ ]*(?<value>.*?)[ ]*$') {
                return $Matches.value.Trim().Trim('"', "'")
            }
        }
    }
    return ''
}
function Get-WingetInstallerBlocks {
    param([string]$Text)
    $Lines = @($Text -split "`r?`n")
    $Blocks = New-Object System.Collections.Generic.List[string]
    $InInstallers = $false
    $Current = New-Object System.Collections.Generic.List[string]
    foreach ($Line in $Lines) {
        if (-not $InInstallers) {
            if ($Line -match '^Installers:[ ]*$') { $InInstallers = $true }
            continue
        }
        if ($Line -match '^\S' -and $Line -notmatch '^- Architecture:') { break }
        if ($Line -match '^- Architecture:') {
            if ($Current.Count -gt 0) { $Blocks.Add(($Current -join "`n")); $Current.Clear() }
        }
        if ($Current.Count -gt 0 -or $Line -match '^- Architecture:') { $Current.Add($Line) }
    }
    if ($Current.Count -gt 0) { $Blocks.Add(($Current -join "`n")) }
    return @($Blocks.ToArray())
}
function Get-WingetAppsAndFeaturesEntries {
    param([string]$Text)
    $Lines = @($Text -split "`r?`n")
    $Entries = New-Object System.Collections.Generic.List[object]
    for ($Index = 0; $Index -lt $Lines.Count; $Index++) {
        if ($Lines[$Index] -notmatch '^(?<indent>[ ]*)AppsAndFeaturesEntries:[ ]*$') { continue }
        $Indent = $Matches.indent.Length
        $Entry = $null
        for ($Next = $Index + 1; $Next -lt $Lines.Count; $Next++) {
            $Line = $Lines[$Next]
            if ([string]::IsNullOrWhiteSpace($Line)) { continue }
            $Leading = ([regex]::Match($Line, '^[ ]*')).Length
            if ($Leading -lt $Indent -or
                ($Leading -eq $Indent -and $Line -notmatch '^[ ]*-[ ]*')) { break }
            if ($Line -match '^[ ]{' + $Indent + ',}-[ ]*(?<field>[A-Za-z][A-Za-z0-9]*):[ ]*(?<value>.*?)[ ]*$') {
                if ($null -ne $Entry) { $Entries.Add([pscustomobject]$Entry) }
                $Entry = @{}
                $Entry[$Matches.field] = $Matches.value.Trim().Trim('"', "'")
            } elseif ($null -ne $Entry -and $Line -match '^[ ]+' + '[A-Za-z][A-Za-z0-9]*:[ ]*.*$') {
                if ($Line -match '^[ ]+(?<field>[A-Za-z][A-Za-z0-9]*):[ ]*(?<value>.*?)[ ]*$') {
                    $Entry[$Matches.field] = $Matches.value.Trim().Trim('"', "'")
                }
            }
        }
        if ($null -ne $Entry) { $Entries.Add([pscustomobject]$Entry) }
    }
    return @($Entries.ToArray())
}
function Get-WingetManifestMetadata {
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Version,
        [string]$Architecture,
        [string]$InstallBehavior,
        [string]$PreferredInstallerHash,
        [string]$PreferredInstallerName
    )
    $Url = Get-WingetInstallerManifestUrl -Id $Id -Version $Version
    $Response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
    $Text = [string]$Response.Content
    if ((Get-YamlScalar -Text $Text -Name 'PackageIdentifier' -Level Root) -cne $Id -or
        (Get-YamlScalar -Text $Text -Name 'PackageVersion' -Level Root) -cne $Version) {
        throw "Exact WinGet installer manifest identity did not match $Id $Version at $Url."
    }

    $Blocks = @(Get-WingetInstallerBlocks -Text $Text)
    $RootType = Get-YamlScalar -Text $Text -Name 'InstallerType' -Level Root
    $RootScope = Get-YamlScalar -Text $Text -Name 'Scope' -Level Root
    $RootSilent = Get-YamlMapValue -Text $Text -SectionName 'InstallerSwitches' -Name 'Silent' -SectionIndent 0
    $RootCustom = Get-YamlMapValue -Text $Text -SectionName 'InstallerSwitches' -Name 'Custom' -SectionIndent 0
    $Candidates = foreach ($Block in $Blocks) {
        $CandidateScope = Get-YamlScalar -Text $Block -Name 'Scope' -Level Installer
        if (-not $CandidateScope) { $CandidateScope = $RootScope }
        $CandidateType = Get-YamlScalar -Text $Block -Name 'InstallerType' -Level Installer
        if (-not $CandidateType) { $CandidateType = $RootType }
        $CandidateSilent = Get-YamlMapValue -Text $Block -SectionName 'InstallerSwitches' -Name 'Silent' -SectionIndent 2
        $CandidateCustom = Get-YamlMapValue -Text $Block -SectionName 'InstallerSwitches' -Name 'Custom' -SectionIndent 2
        if ($Block -notmatch '(?m)^  InstallerSwitches:[ ]*$') {
            $CandidateSilent = $RootSilent
            $CandidateCustom = $RootCustom
        }
        [pscustomobject]@{
            architecture = (Get-YamlScalar -Text $Block -Name 'Architecture' -Level Installer).ToLowerInvariant()
            scope = $CandidateScope.ToLowerInvariant()
            installerType = $CandidateType.ToLowerInvariant()
            installerUrl = Get-YamlScalar -Text $Block -Name 'InstallerUrl' -Level Installer
            installerSha256 = (Get-YamlScalar -Text $Block -Name 'InstallerSha256' -Level Installer).ToUpperInvariant()
            productCode = Get-YamlScalar -Text $Block -Name 'ProductCode' -Level Installer
            silentSwitch = $CandidateSilent
            customSwitch = $CandidateCustom
            entries = @(Get-WingetAppsAndFeaturesEntries -Text $Block)
        }
    }
    $Candidates = @($Candidates)
    $DesiredScope = [string]$InstallBehavior
    if ($DesiredScope -match '^(?i:system)$') { $DesiredScope = 'machine' }
    elseif ($DesiredScope -match '^(?i:user)$') { $DesiredScope = 'user' }
    elseif ($DesiredScope -notmatch '^(?i:machine|user)$') { $DesiredScope = '' }
    $EffectiveArchitecture = $Architecture
    $ArchitectureBasis = if ($Architecture) { 'configured target architecture' } else { '' }
    if (-not $EffectiveArchitecture -and $PreferredInstallerHash -match '^[A-Fa-f0-9]{64}$') {
        $PriorArchitectures = @($Candidates | Where-Object { $_.installerSha256 -ieq $PreferredInstallerHash } |
            ForEach-Object { $_.architecture } | Where-Object { $_ } | Select-Object -Unique)
        if ($PriorArchitectures.Count -eq 1) {
            $EffectiveArchitecture = [string]$PriorArchitectures[0]
            $ArchitectureBasis = 'architecture of the recorded same-version installer hash'
        }
    }
    $ScopeMatches = @($Candidates | Where-Object {
        [string]::IsNullOrWhiteSpace($DesiredScope) -or $_.scope -eq $DesiredScope
    })
    $Selected = @($ScopeMatches | Where-Object {
        Test-CompatibleInstallerArchitecture -TargetArchitecture $EffectiveArchitecture -InstallerArchitecture $_.architecture
    })
    if ($EffectiveArchitecture) {
        $Native = @($Selected | Where-Object { $_.architecture -ieq $EffectiveArchitecture })
        if ($Native.Count -gt 0) { $Selected = $Native }
    }
    if ($PreferredInstallerName) {
        if ($PreferredInstallerName -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*\.(exe|msi)$') {
            throw 'The approved manual installer filename is not a safe executable or MSI filename.'
        }
        $Selected = @($Selected | Where-Object {
            $CandidateUrl = $null
            if (-not [uri]::TryCreate([string]$_.installerUrl, [UriKind]::Absolute, [ref]$CandidateUrl) -or
                $CandidateUrl.Scheme -ne 'https' -or $_.installerSha256 -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
            $Segments = @([uri]::UnescapeDataString($CandidateUrl.AbsolutePath).TrimEnd('/') -split '/')
            $Last = $Segments[-1]
            if ($Last -ieq 'download' -and $Segments.Count -ge 2) { $Last = $Segments[-2] }
            $Last -ieq $PreferredInstallerName
        })
    }
    if ($Selected.Count -eq 0 -and $DesiredScope -and -not $PreferredInstallerName) {
        $Selected = @($Candidates | Where-Object {
            $_.scope -in @('machine', 'user') -and
                (Test-CompatibleInstallerArchitecture -TargetArchitecture $EffectiveArchitecture -InstallerArchitecture $_.architecture)
        })
    }
    if ($EffectiveArchitecture -and -not $PreferredInstallerName) {
        $Native = @($Selected | Where-Object { $_.architecture -ieq $EffectiveArchitecture })
        if ($Native.Count -gt 0) { $Selected = $Native }
    }
    if ($Selected.Count -gt 1 -and $PreferredInstallerHash -match '^[A-Fa-f0-9]{64}$' -and
        ($EffectiveArchitecture -or @($PriorArchitectures).Count -le 1)) {
        $PriorMatches = @($Selected | Where-Object { $_.installerSha256 -ieq $PreferredInstallerHash })
        if ($PriorMatches.Count -gt 0) { $Selected = $PriorMatches }
    }
    if ($Selected.Count -gt 1) {
        $DistinctPayloads = @($Selected | Group-Object { "$($_.installerUrl)|$($_.installerSha256)" })
        if ($DistinctPayloads.Count -eq 1) { $Selected = @($Selected[0]) }
    }
    $Installer = if ($Selected.Count -eq 1) { $Selected[0] } else { $null }
    $InstallerType = $RootType.ToLowerInvariant()
    if ($Installer -and $Installer.installerType) { $InstallerType = $Installer.installerType }
    $Silent = if ($Installer) { $Installer.silentSwitch } else { $RootSilent }
    $Custom = if ($Installer) { $Installer.customSwitch } else { $RootCustom }
    $RootEntries = @(Get-WingetAppsAndFeaturesEntries -Text $Text)
    $Entries = if ($Installer -and $Installer.entries.Count -gt 0) { @($Installer.entries) } else { $RootEntries }
    $InformativeEntries = @($Entries | Where-Object {
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $_ 'DisplayVersion' '')) -or
            -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $_ 'DisplayName' ''))
    })
    $ProductCode = if ($Installer -and $Installer.productCode) {
        [string]$Installer.productCode
    } elseif ($InformativeEntries.Count -eq 1 -and (Get-PropertyValue $InformativeEntries[0] 'ProductCode' '')) {
        [string](Get-PropertyValue $InformativeEntries[0] 'ProductCode' '')
    } else {
        Get-YamlScalar -Text $Text -Name 'ProductCode' -Level Root
    }
    $FeatureEntry = if ($InformativeEntries.Count -eq 1 -and
        (-not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $InformativeEntries[0] 'ProductCode' '')) -or
            -not [string]::IsNullOrWhiteSpace($ProductCode))) {
        $InformativeEntries[0]
    } else { $null }
    if ($FeatureEntry -and -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $FeatureEntry 'ProductCode' ''))) {
        $ProductCode = [string](Get-PropertyValue $FeatureEntry 'ProductCode' '')
    }
    $DetectionCandidate = $null
    if ($FeatureEntry -and $Installer -and -not [string]::IsNullOrWhiteSpace($ProductCode)) {
        $RegistryRoot = if ($Installer.scope -eq 'user') {
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
        } elseif ($Installer.architecture -eq 'x86') {
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
        } else {
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
        }
        $ExpectedValue = [string](Get-PropertyValue $FeatureEntry 'DisplayVersion' '')
        $ValueName = 'DisplayVersion'
        $EvidenceField = 'AppsAndFeaturesEntries.ProductCode and DisplayVersion'
        if ([string]::IsNullOrWhiteSpace($ExpectedValue)) {
            $ExpectedValue = [string](Get-PropertyValue $FeatureEntry 'DisplayName' '')
            $ValueName = 'DisplayName'
            $EvidenceField = 'AppsAndFeaturesEntries.ProductCode and DisplayName'
            if (-not (Test-VersionedDisplayName $ExpectedValue $Version)) {
                $ExpectedValue = ''
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedValue)) {
            $RegistryPath = Join-Path $RegistryRoot $ProductCode
            $DetectionCandidate = [pscustomobject]@{
                method = 'registry'
                registryPath = $RegistryPath
                valueName = $ValueName
                expectedVersion = $ExpectedValue
                source = $Url
                evidence = [pscustomobject]@{
                    sourceType = 'winget-manifest'
                    source = $Url
                    field = 'AppsAndFeaturesEntries.ProductCode and selected installer scope/architecture'
                    value = $RegistryPath
                    staticVerified = $true
                    evidenceStatus = 'candidate'
                    confidence = 0.95
                    confidenceRationale = 'The exact-version official installer manifest identifies the selected installer architecture, scope, ProductCode, and display value; runtime registration remains untested.'
                }
                versionEvidence = [pscustomobject]@{
                    sourceType = 'winget-manifest'
                    source = $Url
                    field = $EvidenceField
                    value = $ExpectedValue
                    staticVerified = $true
                    evidenceStatus = 'candidate'
                    confidence = 0.95
                    confidenceRationale = 'The exact-version official installer manifest supplies this Apps-and-Features display value; runtime registration remains untested.'
                }
            }
            if ($ValueName -eq 'DisplayVersion' -and $ExpectedValue -ne $Version) {
                $DetectionCandidate | Add-Member -NotePropertyName 'versionMapping' -NotePropertyValue ([pscustomobject]@{
                    approvedVersion = $Version
                    registryVersion = $ExpectedValue
                    sourceType = 'winget-manifest'
                    source = $Url
                    field = 'PackageVersion and selected AppsAndFeaturesEntries.DisplayVersion'
                    staticVerified = $true
                    evidenceStatus = 'candidate'
                    confidence = 0.95
                    confidenceRationale = 'The exact-version manifest associates this selected installer and its Apps-and-Features display version with the approved package version; runtime registration remains untested.'
                })
            }
        }
    }
    $UninstallCandidate = $null
    $FeatureInstallerType = [string](Get-PropertyValue $FeatureEntry 'InstallerType' '')
    $FeatureProductCode = [string](Get-PropertyValue $FeatureEntry 'ProductCode' '')
    if ($FeatureEntry -and $FeatureInstallerType -eq 'msi' -and
        $FeatureProductCode -match '^\{[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}$') {
        $UninstallLine = "msiexec.exe /x $FeatureProductCode /qn /norestart"
        $UninstallCandidate = [pscustomobject]@{
            commandLine = $UninstallLine
            evidence = [pscustomobject]@{
                sourceType = 'winget-manifest'
                source = "$Url | https://learn.microsoft.com/windows/win32/msi/command-line-options"
                field = 'AppsAndFeaturesEntries.InstallerType msi and ProductCode; Windows Installer /x /qn /norestart'
                value = $UninstallLine
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.95
                confidenceRationale = 'The exact-version manifest identifies a single MSI ProductCode; Microsoft documents Windows Installer /x, /qn, and /norestart options; runtime removal remains untested.'
            }
        }
    }
    return [pscustomobject]@{
        sourceType = 'winget-manifest'
        parserVersion = 3
        source = $Url
        packageIdentifier = $Id
        packageVersion = $Version
        installerType = $InstallerType
        architecture = $Architecture
        selectionArchitecture = $EffectiveArchitecture
        architectureBasis = $ArchitectureBasis
        scope = if ($Installer) { $Installer.scope } else { '' }
        selectedInstaller = $Installer
        selectionReason = if ($Installer -and $DesiredScope -and $Installer.scope -ne $DesiredScope) {
            "The $($Installer.scope)-scope installer can be prepared, but the requested deployment scope is $DesiredScope and needs review."
        } elseif ($Installer -and $PreferredInstallerName) {
            "Selected compatible $($Installer.architecture)/$($Installer.scope) manifest candidate matching the user-approved manual installer filename; downloaded bytes and hash are not yet verified."
        } elseif ($Installer -and $Architecture -and $Installer.architecture -ine $Architecture) {
            "Compatible $($Installer.architecture) installer selected for $Architecture Windows; no matching $Architecture installer for the requested scope."
        } elseif ($Installer -and $ArchitectureBasis -eq 'architecture of the recorded same-version installer hash') {
            "Selected $EffectiveArchitecture based on the recorded same-version installer hash."
        } elseif ($Installer) { 'Selected matching manifest architecture and scope.' } else { 'No unambiguous compatible installer for the requested scope.' }
        installerCandidates = $Candidates
        productCode = $ProductCode
        appsAndFeaturesEntries = $Entries
        silentSwitch = $Silent
        customSwitch = $Custom
        detectionCandidate = $DetectionCandidate
        uninstallCandidate = $UninstallCandidate
        staticVerified = $true
    }
}
function Get-WingetInfo {
    param([Parameter(Mandatory)][string]$Id, [string]$Architecture, [string]$Version)
    # WinGet show is human-readable. Fail closed on missing critical fields.
    $Arguments = @('show', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements')
    if (-not [string]::IsNullOrWhiteSpace($Version)) { $Arguments += @('--version', $Version) }
    if (-not [string]::IsNullOrWhiteSpace($Architecture)) {
        $Arguments += @('--architecture', $Architecture)
    }
    $Output = @(& winget.exe @Arguments 2>&1)
    $Code = $LASTEXITCODE
    $Text = ($Output | Out-String)
    if ($Code -ne 0 -and $Architecture -ieq 'x64') {
        $FallbackArguments = @('show', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements', '--architecture', 'x86')
        if (-not [string]::IsNullOrWhiteSpace($Version)) { $FallbackArguments += @('--version', $Version) }
        $Text = (@(& winget.exe @FallbackArguments 2>&1) | Out-String)
        $Code = $LASTEXITCODE
    }
    if ($Code -ne 0) { throw "WinGet show failed ($Code): $($Text.Trim())" }
    $Name = $null; $Publisher = $null; $Version = $null; $Type = $null; $Silent = ''
    $SilentEvidence = $null
    $DetectionCandidate = $null
    if ($Text -match '(?m)^Found\s+(.+?)\s+\[[^\]]+\]') { $Name = $Matches[1].Trim() }
    if ($Text -match '(?m)^Name:\s*(.+?)\s*$') { $Name = $Matches[1].Trim() }
    if ($Text -match '(?m)^Publisher:\s*(.+?)\s*$') { $Publisher = $Matches[1].Trim() }
    if ($Text -match '(?m)^Version:\s*(.+?)\s*$') { $Version = $Matches[1].Trim() }
    if ($Text -match '(?m)^Installer Type:\s*(.+?)\s*$') { $Type = $Matches[1].Trim().ToLowerInvariant() }
    if ($Text -match '(?m)^\s*Silent:\s*(.+?)\s*$') {
        $Silent = $Matches[1].Trim()
        $SilentEvidence = [pscustomobject]@{
            sourceType = 'winget-manifest'
            source = "WinGet manifest $Id version $Version (winget show --exact --source winget)"
            field = 'InstallerSwitches.Silent'
            value = $Silent
            staticVerified = $true
        }
    }
    $ProductCodes = @([regex]::Matches($Text, '(?im)^\s*Product Code:\s*(\{[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\})\s*$') |
        ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    $DisplayVersions = @([regex]::Matches($Text, '(?im)^\s*Display Version:\s*(\S.*?)\s*$') |
        ForEach-Object { $_.Groups[1].Value.Trim() } | Select-Object -Unique)
    $UninstallRoot = switch -Regex ($Architecture) {
        '^(?i:x86)$' { 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; break }
        '^(?i:x64|arm64)$' { 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; break }
        default { '' }
    }
    if ($ProductCodes.Count -eq 1 -and $DisplayVersions.Count -eq 1 -and $UninstallRoot) {
        $RegistryPath = Join-Path $UninstallRoot $ProductCodes[0]
        $ManifestSource = "WinGet manifest $Id version $Version (winget show --exact --source winget)"
        $DetectionCandidate = [pscustomobject]@{
            method = 'registry'
            registryPath = $RegistryPath
            valueName = 'DisplayVersion'
            expectedVersion = $DisplayVersions[0]
            source = $ManifestSource
            evidence = [pscustomobject]@{
                sourceType = 'winget-manifest'
                source = $ManifestSource
                field = 'AppsAndFeaturesEntries.ProductCode'
                value = $RegistryPath
                staticVerified = $true
            }
            versionEvidence = [pscustomobject]@{
                sourceType = 'winget-manifest'
                source = $ManifestSource
                field = 'AppsAndFeaturesEntries.DisplayVersion'
                value = $DisplayVersions[0]
                staticVerified = $true
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($Name) -or [string]::IsNullOrWhiteSpace($Version) -or
        $Version -eq '0.0.0' -or [string]::IsNullOrWhiteSpace($Publisher)) {
        throw 'WinGet returned incomplete Name, Publisher or Version. No metadata updated.'
    }
    return [pscustomobject]@{
        Name=$Name
        Publisher=$Publisher
        Version=$Version
        InstallerType=$Type
        SilentSwitch=$Silent
        SilentSwitchEvidence=$SilentEvidence
        DetectionCandidate=$DetectionCandidate
    }
}
function Save-QueueSafely {
    param($Queue, [string]$Path, [string]$BackupDir)
    $Json = ConvertTo-Json -InputObject $Queue -Depth 30
    $null = ConvertFrom-Json -InputObject $Json -ErrorAction Stop
    $Parent = Split-Path -Parent $Path
    $Temp = Join-Path $Parent ('.apps-queue-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $Backup = Join-Path $BackupDir ('apps-queue-pre-discovery-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.json.bak')
    try {
        [System.IO.File]::WriteAllText($Temp, $Json, (New-Object System.Text.UTF8Encoding($false)))
        # Same-volume replace; original retained as backup. File.Replace is atomic on NTFS.
        [System.IO.File]::Replace($Temp, $Path, $Backup)
    } finally {
        if (Test-Path -LiteralPath $Temp) { Remove-Item -LiteralPath $Temp -Force }
    }
    return $Backup
}

if (-not (Test-Path -LiteralPath $QueuePath -PathType Leaf)) { throw "Queue not found: $QueuePath" }
$Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
$AllApps = @(Get-PropertyValue $Queue 'apps' @())
if ($AllApps.Count -eq 0) { throw 'Catalogue has no apps.' }
# Validate the complete catalogue before any WinGet calls or writes.
$SeenIds = @{}; $SeenFolders = @{}
foreach ($App in $AllApps) {
    $Id = [string](Get-PropertyValue $App 'wingetId' '')
    $Folder = [string](Get-PropertyValue $App 'folderName' '')
    if ([string]::IsNullOrWhiteSpace($Id) -or $Id -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$') {
        throw "Missing or invalid wingetId: $Id"
    }
    $Key = $Id.ToLowerInvariant()
    if ($SeenIds.ContainsKey($Key)) { throw "Duplicate wingetId: $Id" }
    $SeenIds[$Key] = $true
    if (-not [string]::IsNullOrWhiteSpace($Folder)) {
        if ($Folder -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "Unsafe folderName: $Folder" }
        $Key = $Folder.ToLowerInvariant()
        if ($SeenFolders.ContainsKey($Key)) { throw "Duplicate folderName: $Folder" }
        $SeenFolders[$Key] = $true
    }
}
# Read-only catalogue quality audit. Findings never alter validation evidence.
function Get-InstallerClassification {
    param($App)
    $Artifact = Get-PropertyValue $App 'downloadedArtifact'
    $Install = Get-PropertyValue $App 'installCommand'
    $Configured = [string](Get-PropertyValue $App 'installerType' '')
    $ActualPath = [string](Get-PropertyValue $Artifact 'filePath' '')
    $FileName = [string](Get-PropertyValue $Artifact 'fileName' '')
    $Command = [string](Get-PropertyValue $Install 'commandLine' (Get-PropertyValue $Install 'command' ''))
    $FileType = 'Unknown'; $Basis = 'Not established'; $InstallerName = ''
    # A command beginning with msiexec.exe references the MSI argument, not msiexec itself.
    if ($Command -match '(?i)^\s*"?(?:[^"\s\\]*\\)?msiexec(?:\.exe)?"?\s+(?:/i|/package|/a)\s*"?([^"\r\n]+?\.msi)(?="|\s|$)') {
        $InstallerName = $Matches[1]
    } elseif ($Command -match '(?i)"([^"]+\.(?:msi|exe))"') {
        $InstallerName = $Matches[1]
    } elseif ($Command -match '(?i)^\s*(\S+\.(?:msi|exe))(?=\s|$)') {
        $InstallerName = $Matches[1]
    }
    if ($ActualPath -match '(?i)\.(msi|exe)$') {
        $FileType = $Matches[1].ToUpperInvariant(); $Basis = 'Downloaded artifact path (not hash verified)'
    } elseif ($FileName -match '(?i)\.(msi|exe)$') {
        $FileType = $Matches[1].ToUpperInvariant(); $Basis = 'Downloaded artifact filename (not hash verified)'
    } elseif ($InstallerName -match '(?i)\.(msi|exe)$') {
        $FileType = $Matches[1].ToUpperInvariant(); $Basis = 'Installer argument in command (unverified)'
    }
    $Hint = [string](Get-PropertyValue $Install 'installerType' '')
    $Technology = 'Unknown'
    if ($FileType -eq 'MSI') { $Technology = 'MSI' }
    elseif ($Command -match '(?i)^\s*"?(?:[^"\s\\]*\\)?msiexec(?:\.exe)?"?\s+') { $Technology = 'MSI (command)' }
    elseif ($Hint -match '^(?i:inno|nsis|burn)$') { $Technology = $Hint.ToUpperInvariant() + ' (catalogue metadata)' }
    elseif ($InstallerName -match '(?i)_(inno|nsis|burn|wix)_') { $Technology = $Matches[1].ToUpperInvariant() + ' (filename hint)' }
    elseif ($Hint -match '^(?i:msi)$') { $Technology = 'MSI (catalogue metadata)' }
    return [pscustomobject]@{ ConfiguredType=$Configured; FileType=$FileType; Technology=$Technology; Basis=$Basis }
}
function Get-PhaseReadiness {
    param($App)
    $Artifact = Get-PropertyValue $App 'downloadedArtifact'
    $Package = Get-PropertyValue $App 'psadtPackage'
    $Build = Get-PropertyValue $App 'intuneWinPackage'
    $Vm = (Get-PropertyValue $App 'vmVerified' $false) -eq $true
    $DownloadState = if ([string](Get-PropertyValue $Artifact 'sha256' '') -match '^[0-9a-fA-F]{64}$' -and
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Artifact 'filePath' ''))) { 'Recorded' } else { 'MissingEvidence' }
    $PackageState = if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Package 'scriptPath' ''))) { 'MissingEvidence' } else { 'Recorded' }
    $BuildState = if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Build 'filePath' ''))) { 'MissingEvidence' } else { 'Recorded' }
    $Install = Get-PropertyValue $App 'installCommand'
    $Uninstall = Get-PropertyValue $App 'uninstallCommand'
    $Discovery = Get-PropertyValue $App 'discovery'
    $InstallEvidence = Get-PropertyValue $Install 'evidence'
    if ($null -eq $InstallEvidence) { $InstallEvidence = Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgsEvidence' }
    if ($null -eq $InstallEvidence) { $InstallEvidence = Get-PropertyValue $Discovery 'silentSwitchEvidence' }
    $UninstallEvidence = Get-PropertyValue $Uninstall 'evidence'
    $Detection = Get-PropertyValue $App 'detection'
    $DetectionEvidence = Get-PropertyValue $Detection 'evidence'
    $DetectionVersionEvidence = Get-PropertyValue $Detection 'versionEvidence'
    if ($null -eq $DetectionEvidence) {
        $DetectionCandidate = Get-PropertyValue $Discovery 'detectionCandidate'
        $DetectionEvidence = Get-PropertyValue $DetectionCandidate 'evidence'
        $DetectionVersionEvidence = Get-PropertyValue $DetectionCandidate 'versionEvidence'
    }
    $EvidenceObjects = @($InstallEvidence,$UninstallEvidence,$DetectionEvidence,$DetectionVersionEvidence)
    $InstallValues = @([string](Get-PropertyValue $Install 'commandLine' ''), [string](Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgs' ''))
    $UninstallValues = @([string](Get-PropertyValue $Uninstall 'commandLine' ''))
    $CommandEvidenceState = if ($EvidenceObjects.Count -eq 4 -and @($EvidenceObjects | Where-Object {
        -not (Test-SourceEvidenceCandidate $_)
    }).Count -eq 0 -and (Test-DetectionCandidate $Detection) -and
        (Test-CommandEvidenceBinding $InstallEvidence $InstallValues -AllowInstallArguments) -and
        (Test-CommandEvidenceBinding $UninstallEvidence $UninstallValues -AllowMsiProductCode) -and
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Install 'commandLine' '')) -and
        -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Uninstall 'commandLine' ''))) { 'InputsPresent-ReviewEvidence' }
        elseif ((Test-ManualCommandBaseline $App 'install') -and (Test-ManualCommandBaseline $App 'uninstall') -and
            (Test-ManualDetectionBaseline $Detection $App)) { 'ManualInputs-StaticEvidenceRequired' }
        else { 'IncompleteActiveInputs' }
    return [pscustomobject]@{
        Download=$DownloadState
        CommandEvidence=$CommandEvidenceState
        Psadt=$PackageState
        Vm=$(if ($Vm) { 'RecordedPass' } else { 'NotVerified' })
        IntuneWin=$BuildState
        Release='NotApproved'
    }
}

function Get-CatalogueFindings {
    param($App)
    $Findings = New-Object System.Collections.Generic.List[string]
    $Install = Get-PropertyValue $App 'installCommand'
    $Uninstall = Get-PropertyValue $App 'uninstallCommand'
    $Detection = Get-PropertyValue $App 'detection'
    $ManualInstall = Test-ManualCommandBaseline $App 'install'
    $ManualUninstall = Test-ManualCommandBaseline $App 'uninstall'
    $ManualDetection = Test-ManualDetectionSelection $Detection $App
    $Artifact = Get-PropertyValue $App 'downloadedArtifact'
    $Discovery = Get-PropertyValue $App 'discovery'
    $InstallEvidence = Get-PropertyValue $Install 'evidence'
    if ($null -eq $InstallEvidence) { $InstallEvidence = Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgsEvidence' }
    if ($null -eq $InstallEvidence) { $InstallEvidence = Get-PropertyValue $Discovery 'silentSwitchEvidence' }
    $UninstallEvidence = Get-PropertyValue $Uninstall 'evidence'
    $DetectionEvidence = Get-PropertyValue $Detection 'evidence'
    $DetectionVersionEvidence = Get-PropertyValue $Detection 'versionEvidence'
    if ($null -eq $DetectionEvidence) {
        $DetectionCandidate = Get-PropertyValue $Discovery 'detectionCandidate'
        $DetectionEvidence = Get-PropertyValue $DetectionCandidate 'evidence'
        $DetectionVersionEvidence = Get-PropertyValue $DetectionCandidate 'versionEvidence'
    }
    $Id = [string](Get-PropertyValue $App 'wingetId' '')
    foreach ($Pair in @(@('Install',$Install),@('Uninstall',$Uninstall))) {
        $CommandObj = $Pair[1]
        if ($null -ne $CommandObj) {
            $Line = [string](Get-PropertyValue $CommandObj 'commandLine' '')
            $Legacy = [string](Get-PropertyValue $CommandObj 'command' '')
            if ($Legacy -and -not $Line) { $Findings.Add("$($Pair[0]):LegacyCommandProperty") }
            if ($Line -match '^Start-ADT.*\(') { $Findings.Add("$($Pair[0]):DescriptiveCommand") }
        }
    }
    if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Install 'commandLine' ''))) { $Findings.Add('Install:MissingActiveCommandLine') }
    if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Uninstall 'commandLine' ''))) { $Findings.Add('Uninstall:MissingActiveCommandLine') }
    if (-not (Test-SourceEvidenceCandidate $InstallEvidence)) {
        if ($ManualInstall) { $Findings.Add('PipelineStatic:InstallQualificationRequired') }
        else { $Findings.Add('Install:MissingOrIncompleteCandidateEvidence') }
    }
    if (-not (Test-SourceEvidenceCandidate $UninstallEvidence)) {
        if ($ManualUninstall) { $Findings.Add('PipelineStatic:UninstallQualificationRequired') }
        else { $Findings.Add('Uninstall:MissingOrIncompleteCandidateEvidence') }
    }
    if ((Test-SourceEvidenceCandidate $InstallEvidence) -and -not (Test-CommandEvidenceBinding $InstallEvidence @([string](Get-PropertyValue $Install 'commandLine' ''), [string](Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgs' '')) -AllowInstallArguments)) {
        $Findings.Add('Install:EvidenceNotBoundToActiveCommandOrArguments')
    }
    if ((Test-SourceEvidenceCandidate $UninstallEvidence) -and -not (Test-CommandEvidenceBinding $UninstallEvidence @([string](Get-PropertyValue $Uninstall 'commandLine' '')) -AllowMsiProductCode)) {
        $Findings.Add('Uninstall:EvidenceNotBoundToActiveCommandOrProductCode')
    }
    if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Detection 'method' ''))) { $Findings.Add('PipelineDetection:ActiveMethodMissing') }
    if ($null -ne $Detection -and [string](Get-PropertyValue $Detection 'method' '') -eq 'registry') {
        if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Detection 'registryPath' ''))) {
            $Findings.Add('PipelineDetection:ActiveRegistryPathMissing')
        }
        $EvidenceChecks = @(
            @('Install', $InstallEvidence),
            @('Uninstall', $UninstallEvidence),
            @('DetectionPath', $DetectionEvidence),
            @('DetectionVersion', $DetectionVersionEvidence)
        )
        foreach ($EvidenceCheck in $EvidenceChecks) {
            $ManualForField = switch ($EvidenceCheck[0]) {
                'Install' { $ManualInstall }
                'Uninstall' { $ManualUninstall }
                default { $ManualDetection }
            }
            if ($null -ne $EvidenceCheck[1] -and -not $ManualForField -and -not (Test-SourceEvidenceCandidate $EvidenceCheck[1])) {
                $Findings.Add("Onboarding:$($EvidenceCheck[0])EvidenceBelowConfidenceThresholdOrMissingRationale")
            }
        }
        if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Detection 'expectedVersion' ''))) {
            $Findings.Add('PipelineDetection:ExpectedVersionNotRecorded')
        }
        if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Detection 'valueName' ''))) {
            $Findings.Add('PipelineDetection:ActiveValueNameMissing')
        }
        if ($ManualDetection -and (-not (Test-DetectionCandidate $Detection))) {
            $Findings.Add('PipelineStatic:DetectionQualificationRequired')
        }
        if (-not $ManualDetection -and -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Detection 'registryPath' '')) -and
            -not (Test-BoundEvidence (Get-PropertyValue $Detection 'evidence') ([string](Get-PropertyValue $Detection 'registryPath' '')))) {
            $Findings.Add('Detection:PathEvidenceMissingOrMismatch')
        }
        if (-not $ManualDetection -and -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue $Detection 'expectedVersion' '')) -and
            -not (Test-BoundEvidence (Get-PropertyValue $Detection 'versionEvidence') ([string](Get-PropertyValue $Detection 'expectedVersion' '')))) {
            $Findings.Add('Detection:VersionEvidenceMissingOrMismatch')
        }
    }
    if ([string](Get-PropertyValue $Detection 'method' '') -eq 'file') {
        $Findings.Add('Detection:FileExistenceDoesNotProveVersion')
        $Findings.Add('PipelineStatic:FileDetectionQualificationRequired')
        $Findings.Add('Deployment:FileDetectionUnsupportedByPipeline')
    }
    if ($ManualDetection -and [string](Get-PropertyValue $Detection 'method' '') -eq 'registry-search') {
        $Findings.Add('PipelineStatic:DetectionQualificationRequired')
        $Findings.Add('Deployment:ConcreteDetectionRuleRequired')
    }
    if ($null -ne $Install -and $null -ne $Artifact) {
        $Declared = [string](Get-PropertyValue $App 'installerType' '')
        $Actual = [string](Get-PropertyValue $Artifact 'extension' '')
        if ($Actual -and $Declared -and $Actual.TrimStart('.').ToLowerInvariant() -ne $Declared.ToLowerInvariant()) {
            $Findings.Add('Installer:TypeMismatch')
        }
        if ($null -eq $InstallEvidence -or (Get-PropertyValue $InstallEvidence 'staticVerified' $false) -ne $true) {
            if (-not $ManualInstall) { $Findings.Add('Install:MissingStaticSourceEvidence') }
        }
        if ($null -eq $UninstallEvidence -or (Get-PropertyValue $UninstallEvidence 'staticVerified' $false) -ne $true) {
            if (-not $ManualUninstall) { $Findings.Add('Uninstall:MissingStaticSourceEvidence') }
        }
        if ($null -eq $DetectionEvidence -or (Get-PropertyValue $DetectionEvidence 'staticVerified' $false) -ne $true -or
            $null -eq $DetectionVersionEvidence -or (Get-PropertyValue $DetectionVersionEvidence 'staticVerified' $false) -ne $true) {
            if (-not $ManualDetection) { $Findings.Add('Detection:MissingStaticSourceEvidence') }
        }
    }
    $Verified = Get-PropertyValue $App 'vmVerified' $false
    if ($Verified -eq $true) {
        foreach ($Section in @($Install,$Uninstall,$Detection)) {
            if ($null -eq $Section -or (Get-PropertyValue $Section 'vmVerified' $false) -ne $true) {
                $Findings.Add('Validation:ConflictingEvidence')
                break
            }
        }
    }
    if ($null -ne (Get-PropertyValue $App 'intuneWinPackage') -and $Verified -ne $true) {
        $Findings.Add('Release:BuildExistsWithoutVMApproval')
    }
    return @($Findings.ToArray())
}

$Targets = @($AllApps | Where-Object {
    ((-not $WingetId) -or $_.wingetId -in $WingetId) -and
    ((-not $AppFolderName) -or $_.folderName -in $AppFolderName)
})
if ($Targets.Count -eq 0) { throw 'No matching application found.' }
$WingetAvailable = $null -ne (Get-Command winget.exe -ErrorAction SilentlyContinue)
[void](New-Item -Path $ReportDir -ItemType Directory -Force)
$Rows = New-Object System.Collections.Generic.List[object]
$ChecklistRows = New-Object System.Collections.Generic.List[object]
$Changes = 0
foreach ($App in $Targets) {
    $Id = [string]$App.wingetId
    $Approved = [string](Get-PropertyValue $App 'version' '')
    $PriorDiscoveryStatus = [string](Get-PropertyValue (Get-PropertyValue $App 'discovery') 'status' '')
    $Status = 'DiscoveryFailed'; $Message = ''; $Latest = ''; $Proposed = ''; $Stage = 'WinGet'
    try {
        if (-not $WingetAvailable) { throw 'winget.exe not found in PATH; existing catalogue data is reported without refresh.' }
        $Meta = Get-WingetInfo -Id $Id -Architecture ([string](Get-PropertyValue $App 'architecture' ''))
        $Latest = $Meta.Version
        $Proposed = (Get-FolderSegment ($Meta.Name -replace '\s*\(.*?\)', '')) + '-' + (Get-FolderSegment $Latest)
        $EvidenceVersion = if ([string]::IsNullOrWhiteSpace($Approved)) { $Latest } else { $Approved }
        $PriorArtifact = Get-PropertyValue $App 'downloadedArtifact'
        $PreferredHash = if ([string](Get-PropertyValue $PriorArtifact 'version' '') -eq $EvidenceVersion) {
            [string](Get-PropertyValue $PriorArtifact 'sha256' '')
        } else { '' }
        $ManualBaseline = Get-PropertyValue $App 'userReportedTest'
        $PreferredName = ''
        $ManualInstallCommands = @((Get-PropertyValue $ManualBaseline 'installCommands' @()) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        $ManualSelectionConflicted = [string](Get-PropertyValue $ManualBaseline 'installerSelectionStatus' '') -match 'MissingRequired|Conflict|Placeholder'
        if (-not $ManualSelectionConflicted -and $ManualInstallCommands.Count -le 1 -and
            (Test-ManualBaselineVersion $App) -and
            [string](Get-PropertyValue $ManualBaseline 'version' '') -ceq $EvidenceVersion) {
            $RecordedName = [string](Get-PropertyValue $ManualBaseline 'installerFilename' '')
            if ($RecordedName -match '^[A-Za-z0-9][A-Za-z0-9._+-]*\.(exe|msi)$' -and (Test-ManualCommandBaseline $App 'install')) {
                $PreferredName = $RecordedName
            } elseif (-not $RecordedName -and
                [string](Get-PropertyValue $ManualBaseline 'installCommand' '') -match '^\s*"?([A-Za-z0-9][A-Za-z0-9._+-]*\.exe)"?(?:\s|$)') {
                $PreferredName = $Matches[1]
            }
        }
        $Template = Get-PropertyValue $App 'userApprovedTemplate'
        if (-not $PreferredName) {
            $ApprovedInstallerName = [string](Get-PropertyValue $App 'approvedInstallerFilename' '')
            if ($ApprovedInstallerName -match '^[A-Za-z0-9][A-Za-z0-9._+-]*\.(exe|msi)$') {
                $PreferredName = $ApprovedInstallerName
            }
        }
        if (-not $PreferredName -and [string](Get-PropertyValue $Template 'approvalStatus' '') -eq 'user-approved') {
            $TemplateName = [string](Get-PropertyValue $Template 'installerFilename' '')
            if ($TemplateName -match '^[A-Za-z0-9][A-Za-z0-9._+-]*\.(exe|msi)$') { $PreferredName = $TemplateName }
        }
        $Stage = 'ApprovedManifest'
        $Manifest = Get-WingetManifestMetadata -Id $Id -Version $EvidenceVersion `
            -Architecture ([string](Get-PropertyValue $App 'architecture' '')) `
            -InstallBehavior ([string](Get-PropertyValue $App 'installBehavior' 'system')) `
            -PreferredInstallerHash $PreferredHash -PreferredInstallerName $PreferredName
        $Stage = 'Processing'
        if ($Manifest.selectedInstaller -and ($Manifest.architectureBasis -eq 'architecture of the recorded same-version installer hash' -or
            $Manifest.selectionReason -match 'needs review' -or
            ($Manifest.architecture -and $Manifest.selectedInstaller.architecture -ine $Manifest.architecture))) {
            Write-Host "[Phase 1] $Id`: $($Manifest.selectionReason)"
        }
        if ([string]::IsNullOrWhiteSpace($Approved)) {
            $Status = 'ApprovalRequired'
        } elseif ($Approved -ne $Latest) {
            $Status = 'UpdateAvailable'
        } else { $Status = 'Current' }
        if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $App 'name' ''))) {
            Set-PropertyValue $App 'name' $Meta.Name
        }
        if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $App 'vendor' ''))) {
            Set-PropertyValue $App 'vendor' $Meta.Publisher
        }
        if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $App 'folderName' ''))) {
            Set-PropertyValue $App 'folderName' $Proposed
        }
        if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $App 'installBehavior' ''))) {
            Set-PropertyValue $App 'installBehavior' 'system'
        }
        if ($null -eq (Get-PropertyValue $App 'allowAvailableUninstall' $null)) {
            Set-PropertyValue $App 'allowAvailableUninstall' $true
        }
        if ([string]::IsNullOrWhiteSpace([string](Get-PropertyValue $App 'deviceRestartBehavior' ''))) {
            Set-PropertyValue $App 'deviceRestartBehavior' 'basedOnReturnCode'
        }
        $Discovery = Get-PropertyValue $App 'discovery'
        if ($null -eq $Discovery) {
            $Discovery = [pscustomobject]@{}
            Set-PropertyValue $App 'discovery' $Discovery
        }
        $PriorSourceResearch = Get-PropertyValue $Discovery 'sourceResearch'
        Set-PropertyValue $Discovery 'latestVersion' $Latest
        Set-PropertyValue $Discovery 'proposedFolderName' $Proposed
        Set-PropertyValue $Discovery 'lastCheckedAt' (Get-Date -Format o)
        Set-PropertyValue $Discovery 'status' $Status
        Set-PropertyValue $Discovery 'installerType' $Manifest.installerType
        Set-PropertyValue $Discovery 'manifestMetadata' $Manifest
        Set-PropertyValue $Discovery 'installerCandidates' @($Manifest.installerCandidates)
        Set-PropertyValue $Discovery 'selectedInstaller' $Manifest.selectedInstaller
        Set-PropertyValue $Discovery 'detectionCandidate' $Manifest.detectionCandidate
        Set-PropertyValue $Discovery 'uninstallCandidate' $Manifest.uninstallCandidate
        if (-not [string]::IsNullOrWhiteSpace([string]$Manifest.silentSwitch)) {
            $ManifestSilentEvidence = [pscustomobject]@{
                sourceType = 'winget-manifest'
                source = $Manifest.source
                field = 'InstallerSwitches.Silent'
                value = $Manifest.silentSwitch
                staticVerified = $true
                evidenceStatus = 'candidate'
                confidence = 0.98
                confidenceRationale = 'The exact-version official installer manifest explicitly declares the Silent switch; runtime installation remains untested.'
                installerSha256 = if ($Manifest.selectedInstaller) { $Manifest.selectedInstaller.installerSha256 } else { $null }
            }
            Set-PropertyValue $Discovery 'silentSwitch' $Manifest.silentSwitch
            Set-PropertyValue $Discovery 'silentSwitchEvidence' $ManifestSilentEvidence
        } elseif ($null -eq (Get-PropertyValue $Discovery 'silentSwitchEvidence')) {
            Set-PropertyValue $Discovery 'silentSwitch' ''
            Set-PropertyValue $Discovery 'silentSwitchEvidence' $null
        }
        $ExistingInstallEvidence = Get-PropertyValue (Get-PropertyValue $App 'installCommand') 'evidence'
        if ($null -eq $ExistingInstallEvidence) {
            $ExistingInstallEvidence = Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgsEvidence'
        }
        $ExistingUninstallEvidence = Get-PropertyValue (Get-PropertyValue $App 'uninstallCommand') 'evidence'
        $ExistingDetection = Get-PropertyValue $App 'detection'
        $ResearchMissing = New-Object System.Collections.Generic.List[string]
        $InstallEvidenceCandidate = Get-PropertyValue $Discovery 'silentSwitchEvidence'
        if (-not (Test-BoundEvidence $InstallEvidenceCandidate ([string](Get-PropertyValue $Discovery 'silentSwitch' '')))) {
            $InstallEvidenceCandidate = $ExistingInstallEvidence
        }
        if (-not ((Test-BoundEvidence $InstallEvidenceCandidate ([string](Get-PropertyValue $Discovery 'silentSwitch' ''))) -or
            (Test-CommandEvidenceBinding $InstallEvidenceCandidate @([string](Get-PropertyValue (Get-PropertyValue $App 'installCommand') 'commandLine' ''), [string](Get-PropertyValue (Get-PropertyValue $App 'psadt') 'installArgs' '')) -AllowInstallArguments))) {
            if (Test-ManualCommandBaseline $App 'install') {
                $ResearchMissing.Add('pipeline-qualified static install evidence (manual baseline recorded)')
            } else { $ResearchMissing.Add('silent install arguments') }
        }
        $UninstallEvidenceCandidate = Get-PropertyValue (Get-PropertyValue $Discovery 'uninstallCandidate') 'evidence'
        if (-not (Test-CommandEvidenceBinding $UninstallEvidenceCandidate @([string](Get-PropertyValue (Get-PropertyValue $Discovery 'uninstallCandidate') 'commandLine' '')) -AllowMsiProductCode)) {
            $UninstallEvidenceCandidate = $ExistingUninstallEvidence
        }
        if (-not ((Test-CommandEvidenceBinding $UninstallEvidenceCandidate @([string](Get-PropertyValue (Get-PropertyValue $Discovery 'uninstallCandidate') 'commandLine' '')) -AllowMsiProductCode) -or
            (Test-CommandEvidenceBinding $UninstallEvidenceCandidate @([string](Get-PropertyValue (Get-PropertyValue $App 'uninstallCommand') 'commandLine' '')) -AllowMsiProductCode))) {
            if (Test-ManualCommandBaseline $App 'uninstall') {
                $ResearchMissing.Add('pipeline-qualified static uninstall evidence (manual baseline recorded)')
            } else { $ResearchMissing.Add('uninstall method/command') }
        }
        $DetectionCandidate = Get-PropertyValue $Discovery 'detectionCandidate'
        $DetectionPathEvidence = Get-PropertyValue $DetectionCandidate 'evidence'
        $DetectionVersionEvidence = Get-PropertyValue $DetectionCandidate 'versionEvidence'
        if (-not (Test-SourceEvidenceCandidate $DetectionPathEvidence)) {
            $DetectionPathEvidence = Get-PropertyValue $ExistingDetection 'evidence'
        }
        if (-not (Test-SourceEvidenceCandidate $DetectionVersionEvidence)) {
            $DetectionVersionEvidence = Get-PropertyValue $ExistingDetection 'versionEvidence'
        }
        if (-not ((Test-DetectionCandidate $DetectionCandidate) -or (Test-DetectionCandidate $ExistingDetection)) -or
            (([string](Get-PropertyValue $ExistingDetection 'valueName' '') -eq 'DisplayName') -and
                -not (Test-VersionedDisplayName ([string](Get-PropertyValue $ExistingDetection 'expectedVersion' '')) $EvidenceVersion) -and
                $null -eq $DetectionCandidate)) {
            $SuppliedDetection = Get-SuppliedDetection $App
            if ($SuppliedDetection.Supplied) {
                $ResearchMissing.Add('pipeline-qualified detection rule and static evidence (user-supplied location recorded)')
                if ($SuppliedDetection.Method -eq 'registry' -and -not $SuppliedDetection.ExpectedValue -and
                    $SuppliedDetection.Comparison -notin @('exists','presence')) {
                    $ResearchMissing.Add('expected value for the current pipeline version comparison')
                }
            } else { $ResearchMissing.Add('pipeline-qualified detection location and evidence') }
        }
        if ($null -eq $Manifest.selectedInstaller) {
            $ResearchMissing.Add("installer matching architecture '$([string](Get-PropertyValue $App 'architecture' ''))' and scope '$([string](Get-PropertyValue $App 'installBehavior' 'system'))'")
        } elseif (($Manifest.selectedInstaller.scope -eq 'user' -and [string](Get-PropertyValue $App 'installBehavior' 'system') -eq 'system') -or
            ($Manifest.selectedInstaller.scope -eq 'machine' -and [string](Get-PropertyValue $App 'installBehavior' 'system') -eq 'user')) {
            $ResearchMissing.Add("deployment scope review: $($Manifest.selectedInstaller.scope) installer versus $([string](Get-PropertyValue $App 'installBehavior' 'system')) behavior")
        }
        $EvidenceConfidence = @(
            (Get-EvidenceConfidence $InstallEvidenceCandidate),
            (Get-EvidenceConfidence $UninstallEvidenceCandidate),
            (Get-EvidenceConfidence $DetectionPathEvidence),
            (Get-EvidenceConfidence $DetectionVersionEvidence)
        )
        $MinimumConfidence = if ($ResearchMissing.Count -eq 0) { ($EvidenceConfidence | Measure-Object -Minimum).Minimum } else { $null }
        $SourcesChecked = @(
            @((Get-PropertyValue $PriorSourceResearch 'sourcesChecked' @())) +
            @([string]$Manifest.source)
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique
        Set-PropertyValue $Discovery 'sourceResearch' ([pscustomobject]@{
            status = if ($ResearchMissing.Count -eq 0) { 'CandidateEvidenceReady' } else { 'EvidenceNeeded' }
            evidenceClass = 'static-source-candidate'
            evidenceGrade = 'exact-version-manifest-and-cited-source'
            candidateVersion = $EvidenceVersion
            source = $Manifest.source
            sourcesChecked = @($SourcesChecked)
            findings = @((Get-PropertyValue $PriorSourceResearch 'findings' @()))
            researchLimitations = @((Get-PropertyValue $PriorSourceResearch 'researchLimitations' @()))
            missingFields = @($ResearchMissing.ToArray())
            minimumConfidence = $MinimumConfidence
            researchedAt = Get-Date -Format o
            runtimeVerified = $false
        })
        Set-PropertyValue $Discovery 'publisher' $Meta.Publisher
        $Changes++
    } catch {
        $HttpResponse = Get-PropertyValue $_.Exception 'Response'
        $HttpStatus = Get-PropertyValue $HttpResponse 'StatusCode'
        if ($Stage -eq 'ApprovedManifest' -and $Approved -and [string]$HttpStatus -in @('404','NotFound')) {
            $Status = 'ApprovedManifestUnavailable'
            $Message = "WinGet latest discovery succeeded ($Latest); exact approved-version manifest returned HTTP 404: $(Get-WingetInstallerManifestUrl -Id $Id -Version $EvidenceVersion). Prior discovery metadata may be stale."
        } else {
            $Message = "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber); $($_.ScriptStackTrace))"
        }
        Write-Warning "$Id : $Message"
        $Discovery = Get-PropertyValue $App 'discovery'
        if ($null -eq $Discovery) {
            $Discovery = [pscustomobject]@{}
            Set-PropertyValue $App 'discovery' $Discovery
        }
        Set-PropertyValue $Discovery 'status' $Status
        if ($Latest) { Set-PropertyValue $Discovery 'latestVersion' $Latest }
        Set-PropertyValue $Discovery 'lastFailure' $Message
        $Changes++
    }
    $Findings = @(Get-CatalogueFindings -App $App)
    $Install = Get-PropertyValue $App 'installCommand'
    $Uninstall = Get-PropertyValue $App 'uninstallCommand'
    $Detection = Get-PropertyValue $App 'detection'
    $Psadt = Get-PropertyValue $App 'psadt'
    $Artifact = Get-PropertyValue $App 'downloadedArtifact'
    $Package = Get-PropertyValue $App 'psadtPackage'
    $Build = Get-PropertyValue $App 'intuneWinPackage'
    $InstallEvidence = Get-PropertyValue $Install 'evidence' (Get-PropertyValue (Get-PropertyValue $App 'discovery') 'silentSwitchEvidence')
    if ($null -eq $InstallEvidence) { $InstallEvidence = Get-PropertyValue $Psadt 'installArgsEvidence' }
    $UninstallEvidence = Get-PropertyValue $Uninstall 'evidence'
    $DetectionCandidate = Get-PropertyValue (Get-PropertyValue $App 'discovery') 'detectionCandidate'
    $DetectionEvidence = Get-PropertyValue $DetectionCandidate 'evidence' (Get-PropertyValue $Detection 'evidence')
    $DetectionVersionEvidence = Get-PropertyValue $DetectionCandidate 'versionEvidence' (Get-PropertyValue $Detection 'versionEvidence')
    $Research = Get-PropertyValue (Get-PropertyValue $App 'discovery') 'sourceResearch'
    $ResearchMinimumConfidenceValue = Get-PropertyValue $Research 'minimumConfidence'
    $ResearchMinimumConfidenceText = ''
    if ($null -ne $ResearchMinimumConfidenceValue) {
        $ParsedResearchMinimumConfidence = 0.0
        if ([double]::TryParse(
            [string]$ResearchMinimumConfidenceValue,
            [System.Globalization.NumberStyles]::Float,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [ref]$ParsedResearchMinimumConfidence
        )) {
            $ResearchMinimumConfidenceText = $ParsedResearchMinimumConfidence.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)
        }
    }
    $Classification = Get-InstallerClassification -App $App
    $Readiness = Get-PhaseReadiness -App $App
    $InstallVerification = Get-RecordedVerification $Install $App
    $UninstallVerification = Get-RecordedVerification $Uninstall $App
    $DetectionVerification = Get-RecordedVerification $Detection $App
    $ManualInstallStatus = Get-ManualBaselineState $App 'install'
    $ManualUninstallStatus = Get-ManualBaselineState $App 'uninstall'
    $ManualDetectionStatus = Get-ManualBaselineState $App 'detection'
    $SuppliedDetection = Get-SuppliedDetection $App
    $Findings = @($Findings) + @(
        if ($InstallVerification -ne 'RecordedPass') { "PipelineVM:Install:$InstallVerification" }
        if ($UninstallVerification -ne 'RecordedPass') { "PipelineVM:Uninstall:$UninstallVerification" }
        if ($DetectionVerification -ne 'RecordedPass') { "PipelineVM:Detection:$DetectionVerification" }
        foreach ($Missing in @(Get-PropertyValue $Research 'missingFields' @())) {
            if (-not [string]::IsNullOrWhiteSpace([string]$Missing)) { "Research:$Missing" }
        }
        if ($Status -eq 'DiscoveryFailed') { 'Discovery:RefreshFailed' }
        if ($Status -eq 'ApprovedManifestUnavailable') { 'Discovery:ApprovedManifestUnavailable;Discovery:PriorMetadataMayBeStale' }
    )
    $DetectionState = if ($ManualDetectionStatus -in @('ManualApproved','ManualApproved-ValueNeeded')) { 'ManualBaseline' }
        elseif (Test-DetectionCandidate $Detection) { 'ActiveCandidateBound' }
        elseif (Test-DetectionCandidate $DetectionCandidate) { 'DiscoveryCandidateOnly' }
        elseif ((Test-SourceEvidenceCandidate (Get-PropertyValue $Detection 'evidence')) -or
            (Test-SourceEvidenceCandidate (Get-PropertyValue $Detection 'versionEvidence'))) { 'UnboundEvidenceOnly' }
        else { 'Missing' }
    foreach ($Item in @(Get-OperatorChecklist $App $Status $Latest)) {
        $ChecklistRows.Add([pscustomobject]@{ WingetId=$Id; Property=$Item.Property; State=$Item.State; Value=$Item.Value })
    }
    $Rows.Add([pscustomobject]@{
        WingetId=$Id
        Name=[string](Get-PropertyValue $App 'name' '')
        Vendor=[string](Get-PropertyValue $App 'vendor' '')
        ApprovedVersion=$Approved
        DiscoveredVersion=$Latest
        FolderName=[string](Get-PropertyValue $App 'folderName' '')
        ProposedFolder=$Proposed
        InstallerType=[string](Get-PropertyValue $App 'installerType' '')
        ReferencedFileType=$Classification.FileType
        InstallerTechnology=$Classification.Technology
        ClassificationBasis=$Classification.Basis
        DownloadState=$Readiness.Download
        CommandEvidenceState=$Readiness.CommandEvidence
        DetectionState=$DetectionState
        ManualInstall=$ManualInstallStatus
        ManualUninstall=$ManualUninstallStatus
        ManualDetection=$ManualDetectionStatus
        ManualUninstallProductCodePlaceholder=[string](Get-PropertyValue (Get-PropertyValue $App 'userReportedTest') 'uninstallProductCodePlaceholder' '')
        SuppliedInstallLabel=(Get-SuppliedManualDisplayLabel $App 'install')
        SuppliedUninstallLabel=(Get-SuppliedManualDisplayLabel $App 'uninstall')
        SuppliedDetectionLabel=(Get-SuppliedManualDisplayLabel $App 'detection')
        SuppliedDetectionApproval=$SuppliedDetection.Approval
        SuppliedDetectionMethod=$SuppliedDetection.Method
        SuppliedDetectionLocation=$SuppliedDetection.Location
        SuppliedDetectionValueName=$SuppliedDetection.ValueName
        SuppliedDetectionExpectedValue=$SuppliedDetection.ExpectedValue
        SuppliedDetectionComparison=$SuppliedDetection.Comparison
        SuppliedDetectionComparisonState=$SuppliedDetection.ComparisonState
        SuppliedDetectionPipeline=$SuppliedDetection.Pipeline
        SuppliedDetectionScope=$SuppliedDetection.Scope
        SuppliedDetectionSearchCommand=$SuppliedDetection.SearchCommand
        SuppliedDetectionSearchPattern=$SuppliedDetection.SearchPattern
        ReusableTemplate=(Get-ReusableTemplateState $App)
        TemplateTestedVersion=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'testedVersion' '')
        TemplateVersionSource=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'versionSource' '')
        TemplateSource=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'source' '')
        TemplateInstallCommand=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'installCommand' '')
        TemplateUninstallCommand=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'uninstallCommand' '')
        TemplateDetectionMethod=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'detectionMethod' '')
        TemplateDetectionPath=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'registryPath' (Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'filePath' (Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'directoryPath' '')))
        TemplateIdentityNote=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'identityNote' '')
        TemplateVersionHint=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'versionHint' '')
        TemplateApprovalStatus=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'approvalStatus' '')
        TemplateDetectionValueName=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'valueName' '')
        TemplateDetectionValue=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'detectionValue' '')
        TemplateDetectionDirectory=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'detectionDirectory' '')
        TemplateDetectionFilename=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'detectionFilename' '')
        TemplateUninstallProductCodeStatus=[string](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'uninstallProductCodeStatus' '')
        TemplateVersionDecisionRequired=[bool](Get-PropertyValue (Get-PropertyValue $App 'userApprovedTemplate') 'versionDecisionRequired' $false)
        PipelineVmInstall=$InstallVerification
        PipelineVmUninstall=$UninstallVerification
        PipelineVmDetection=$DetectionVerification
        PsadtState=$Readiness.Psadt
        PipelineVmState=$Readiness.Vm
        IntuneWinState=$Readiness.IntuneWin
        ReleaseState=$Readiness.Release
        UserReportedTestVersion=[string](Get-PropertyValue (Get-PropertyValue $App 'userReportedTest') 'version' '')
        ManualBaselineVersion=[string](Get-PropertyValue (Get-PropertyValue $App 'userReportedTest') 'baselineVersion' '')
        ManualInstallerFilename=[string](Get-PropertyValue (Get-PropertyValue $App 'userReportedTest') 'installerFilename' '')
        ManualVersionBinding=[string](Get-PropertyValue (Get-PropertyValue $App 'userReportedTest') 'versionBinding' '')
        UserReportedTestStatus=if ($null -eq (Get-PropertyValue $App 'userReportedTest')) { '' }
            elseif ($ManualInstallStatus -eq 'ManualApproved' -and $ManualUninstallStatus -eq 'ManualApproved' -and $ManualDetectionStatus -eq 'ManualApproved') { 'ApprovedAndMatched' }
            elseif ($ManualInstallStatus -eq 'ManualApproved' -and $ManualUninstallStatus -eq 'ManualApproved' -and $ManualDetectionStatus -eq 'ManualApproved-ValueNeeded') { 'Approved-DetectionRuleIncomplete' }
            else { 'NotFullyMatchedOrUnapproved' }
        Architecture=[string](Get-PropertyValue $App 'architecture' '')
        InstallBehavior=[string](Get-PropertyValue $App 'installBehavior' '')
        ValidationTimeoutSeconds=(Get-PropertyValue $App 'validationTimeoutSeconds' '')
        PsadtTemplateVersion=[string](Get-PropertyValue $Psadt 'templateVersion' '')
        InstallArguments=[string](Get-PropertyValue $Psadt 'installArgs' (Get-PropertyValue (Get-PropertyValue $App 'discovery') 'silentSwitch' ''))
        InstallCommand=[string](Get-PropertyValue $Install 'commandLine' (Get-PropertyValue $Install 'command' ''))
        InstallEvidenceSource=[string](Get-PropertyValue $InstallEvidence 'source' '')
        InstallEvidenceStatus=[string](Get-PropertyValue $InstallEvidence 'evidenceStatus' '')
        InstallEvidenceConfidence=(Format-EvidenceConfidence $InstallEvidence)
        InstallConfidenceRationale=[string](Get-PropertyValue $InstallEvidence 'confidenceRationale' '')
        UninstallMode=[string](Get-PropertyValue $Uninstall 'mode' '')
        UninstallCommand=[string](Get-PropertyValue $Uninstall 'commandLine' (Get-PropertyValue $Uninstall 'command' ''))
        UninstallEvidenceSource=[string](Get-PropertyValue $UninstallEvidence 'source' '')
        UninstallEvidenceStatus=[string](Get-PropertyValue $UninstallEvidence 'evidenceStatus' '')
        UninstallEvidenceConfidence=(Format-EvidenceConfidence $UninstallEvidence)
        UninstallConfidenceRationale=[string](Get-PropertyValue $UninstallEvidence 'confidenceRationale' '')
        ProductCodes=(@(Get-PropertyValue $Uninstall 'productCodes' @()) -join ';')
        DetectionMethod=[string](Get-PropertyValue $Detection 'method' '')
        DetectionType=[string](Get-PropertyValue $Detection 'method' '')
        DetectionRegistryPath=[string](Get-PropertyValue $Detection 'registryPath' '')
        DetectionFilePath=[string](Get-PropertyValue $Detection 'filePath' '')
        DetectionSearchRoot=[string](Get-PropertyValue $Detection 'searchRoot' '')
        DetectionSearchPattern=[string](Get-PropertyValue $Detection 'searchPattern' '')
        DetectionSearchCommand=[string](Get-PropertyValue $Detection 'searchCommand' '')
        DetectionValueName=[string](Get-PropertyValue $Detection 'valueName' '')
        DetectionExpectedVersion=[string](Get-PropertyValue $Detection 'expectedVersion' '')
        DetectionCandidatePath=[string](Get-PropertyValue $DetectionCandidate 'registryPath' '')
        DetectionCandidateSource=[string](Get-PropertyValue $DetectionEvidence 'source' '')
        DetectionCandidateVersion=[string](Get-PropertyValue $DetectionCandidate 'expectedVersion' '')
        DetectionActiveEvidenceValue=[string](Get-PropertyValue (Get-PropertyValue $Detection 'evidence') 'value' '')
        DetectionActiveVersionEvidenceValue=[string](Get-PropertyValue (Get-PropertyValue $Detection 'versionEvidence') 'value' '')
        DetectionEvidenceStatus=[string](Get-PropertyValue $DetectionEvidence 'evidenceStatus' '')
        DetectionEvidenceConfidence=(Format-EvidenceConfidence $DetectionEvidence)
        DetectionVersionEvidenceStatus=[string](Get-PropertyValue $DetectionVersionEvidence 'evidenceStatus' '')
        DetectionVersionEvidenceConfidence=(Format-EvidenceConfidence $DetectionVersionEvidence)
        ResearchStatus=[string](Get-PropertyValue $Research 'status' '')
        ResearchEvidenceGrade=[string](Get-PropertyValue $Research 'evidenceGrade' '')
        ResearchSourcesChecked=(@(Get-PropertyValue $Research 'sourcesChecked' @()) -join ';')
        ResearchMissingFields=(@(Get-PropertyValue $Research 'missingFields' @()) -join ';')
        ResearchLimitations=(@(Get-PropertyValue $Research 'researchLimitations' @()) -join ';')
        ResearchMinimumConfidence=$ResearchMinimumConfidenceText
        DownloadPath=[string](Get-PropertyValue $Artifact 'filePath' '')
        DownloadSha256=[string](Get-PropertyValue $Artifact 'sha256' '')
        PsadtPackagePath=[string](Get-PropertyValue $Package 'packageDir' '')
        IntuneWinPath=[string](Get-PropertyValue $Build 'filePath' '')
        VmVerified=[bool](Get-PropertyValue $App 'vmVerified' $false)
        PreviousDiscoveryStatus=$PriorDiscoveryStatus
        Status=$Status
        Findings=($Findings -join ';')
        FindingCount=$Findings.Count
        Error=$Message
    })
}
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$ReportPath = Join-Path $ReportDir "discovery-$Stamp.csv"
$Rows | Export-Csv -LiteralPath $ReportPath -NoTypeInformation -Encoding UTF8
$AuditPath = Join-Path $ReportDir "catalogue-audit-$Stamp.csv"
$Rows | Where-Object { $_.FindingCount -gt 0 } | Export-Csv -LiteralPath $AuditPath -NoTypeInformation -Encoding UTF8
$ChecklistPath = Join-Path $ReportDir "operator-checklist-$Stamp.csv"
$ChecklistRows | Export-Csv -LiteralPath $ChecklistPath -NoTypeInformation -Encoding UTF8
if ($Changes -gt 0) {
    Set-PropertyValue $Queue 'updatedAt' (Get-Date -Format o)
    $Backup = Save-QueueSafely -Queue $Queue -Path $QueuePath -BackupDir $LogsDir
    Write-Host "Catalogue backup: $Backup"
}
Write-Host '' ''
Write-Host ''
Write-Host ('=' * 100) -ForegroundColor Cyan
Write-Host '  INTUNE PSADT4 PIPELINE | PHASE 1 - DISCOVERY & CATALOGUE AUDIT' -ForegroundColor Cyan
Write-Host ('=' * 100) -ForegroundColor Cyan
$CurrentCount = @($Rows | Where-Object Status -eq 'Current').Count
$UpdateCount = @($Rows | Where-Object Status -eq 'UpdateAvailable').Count
$PendingCount = @($Rows | Where-Object Status -eq 'ApprovalRequired').Count
$FailedCount = @($Rows | Where-Object Status -eq 'DiscoveryFailed').Count
$UnavailableCount = @($Rows | Where-Object Status -eq 'ApprovedManifestUnavailable').Count
$FlaggedCount = @($Rows | Where-Object { $_.FindingCount -gt 0 }).Count
Write-Host ('Total: {0} | Current: {1} | Version changes: {2} | No approved version: {3} | Approved manifest unavailable: {4} | Failed: {5} | Quality flagged: {6}' -f $Rows.Count,$CurrentCount,$UpdateCount,$PendingCount,$UnavailableCount,$FailedCount,$FlaggedCount)
Write-VersionReviewSummary -Rows @($Rows.ToArray())
Write-Host ''
$ConsoleWidth = 100
try { $ConsoleWidth = $Host.UI.RawUI.WindowSize.Width } catch { }
Write-Host 'MANUAL INPUT STATUS'
Write-ManualStatusTable -Rows @($Rows.ToArray()) -Width $ConsoleWidth
Write-Host ''
Write-DetectionInputTiles -Rows @($Rows.ToArray()) -Width $ConsoleWidth
Write-Host ''
Write-Host '1. APPLICATION DETAILS' -ForegroundColor Yellow
Write-Host '   Candidate evidence is not runtime verification. HistoricalPass-Unconfirmed means a section pass is recorded but the overall VM flag is false.'
Write-Host '   InputsPresent-ReviewEvidence only reports presence; it does not validate command bindings, artifact integrity, or release eligibility.'
foreach ($Row in @($Rows | Where-Object { $ShowAllDetails -or $_.FindingCount -gt 0 })) {
    Write-Host ('-' * 100) -ForegroundColor DarkGray
    Write-Host ('{0} | {1} | {2}' -f $Row.Name,$Row.WingetId,$Row.Status) -ForegroundColor Cyan
    $Row | Format-List * | Out-String -Width 4096 | Write-Host
    if ($Row.FindingCount -gt 0) {
        Write-Host ('Quality findings ({0}):' -f $Row.FindingCount) -ForegroundColor Yellow
        foreach ($Finding in @($Row.Findings -split ';' | Where-Object { $_ })) {
            Write-Host ('  - ' + $Finding) -ForegroundColor Yellow
        }
    }
    if ($Row.Error) {
        $Color = if ($Row.Status -eq 'ApprovedManifestUnavailable') { 'Yellow' } else { 'Red' }
        Write-Host ('Discovery issue: ' + $Row.Error) -ForegroundColor $Color
    }
}
Write-Host ''
Write-Host '2. REPORT FILES' -ForegroundColor Yellow
Write-Host ('  Complete discovery CSV: ' + $ReportPath)
Write-Host ('  Quality audit CSV:     ' + $AuditPath)
Write-Host ('  Operator checklist CSV: ' + $ChecklistPath)
Write-Host ('=' * 100) -ForegroundColor Cyan
Write-Host ''
Write-Host '3. OPERATOR CHECKLIST - EXACT PROPERTIES AND KNOWN VALUES' -ForegroundColor Yellow
Write-Host 'Review candidates and provide missing/conflicting information; approve a version change only if desired. Source text is recorded provenance, not proof.'
Write-Host 'Phase 2 normally produces downloadedArtifact and MSI metadata; later phases produce psadtPackage and intuneWinPackage. Do not supply those merely because they are blank.'
Write-Host 'VM status is separate from information gathering: Phase 1 performs no VM test. Existing verification/release gates remain in force.'
Write-Host 'Long values continue on the following table line without omitted characters.'
foreach ($Row in $Rows) {
    Write-ChecklistTable -Id $Row.WingetId -Items @($ChecklistRows | Where-Object WingetId -eq $Row.WingetId) -Width $ConsoleWidth
}
Write-Host ''
Write-Host '4. DISCOVERY (blank version means missing or refresh failed)' -ForegroundColor Yellow
$Rows | Select-Object Name,WingetId,ApprovedVersion,DiscoveredVersion,Status | Format-Table -AutoSize -Wrap | Out-String -Width 120 | Write-Host
Write-Host '5. PREPARATION (recorded metadata only; hashes and files not checked)' -ForegroundColor Yellow
$Rows | Select-Object WingetId,InstallerType,Architecture,DownloadState,CommandEvidenceState | Format-Table -AutoSize -Wrap | Out-String -Width 120 | Write-Host
Write-Host '6. DETECTION AND VALIDATION' -ForegroundColor Yellow
$Rows | Select-Object WingetId,DetectionState,PipelineVmState,FindingCount | Format-Table -AutoSize -Wrap | Out-String -Width 120 | Write-Host
Write-Host 'REUSABLE USER TEMPLATES (available is not proof of compatibility with the current version or artifact)'
$Rows | Select-Object WingetId,ReusableTemplate | Format-Table -AutoSize -Wrap | Out-String -Width 120 | Write-Host
Write-Host 'PIPELINE VM VERIFICATION (recorded status only; separate from manual tests)'
$Rows | Select-Object WingetId,PipelineVmInstall,PipelineVmUninstall,PipelineVmDetection | Format-Table -AutoSize -Wrap | Out-String -Width 120 | Write-Host
Write-Host '7. PACKAGING (recorded paths are not checked or approved)' -ForegroundColor Yellow
$Rows | Select-Object WingetId,PsadtState,IntuneWinState,ReleaseState | Format-Table -AutoSize -Wrap | Out-String -Width 120 | Write-Host
Write-Host ('Operator checklist CSV: ' + $ChecklistPath)
$Failed = @($Rows | Where-Object Status -eq 'DiscoveryFailed').Count
$Unavailable = @($Rows | Where-Object Status -eq 'ApprovedManifestUnavailable').Count
if ($Failed -gt 0) { throw "Discovery incomplete: $Failed WinGet or other failure(s); $Unavailable approved-version manifest(s) unavailable. See report; failed source states were saved." }
if ($Unavailable -gt 0) { Write-Warning "$Unavailable approved-version manifest(s) unavailable (HTTP 404). Discovery report completed; affected apps remain blocked from downstream phases until their exact approved source is available." }
# -Force is retained for command compatibility; it never authorizes version upgrades or deletion.
