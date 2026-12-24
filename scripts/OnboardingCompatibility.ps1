function Test-CompatibleInstallerArchitecture {
    param([string]$TargetArchitecture, [string]$InstallerArchitecture)
    if ([string]::IsNullOrWhiteSpace($InstallerArchitecture)) { return $false }
    if ([string]::IsNullOrWhiteSpace($TargetArchitecture)) { return $true }
    return $InstallerArchitecture -ieq $TargetArchitecture -or
        ($TargetArchitecture -ieq 'x64' -and $InstallerArchitecture -ieq 'x86')
}
function Test-VersionedDisplayName {
    param([string]$DisplayName, [string]$Version)
    if ([string]::IsNullOrWhiteSpace($DisplayName) -or [string]::IsNullOrWhiteSpace($Version)) { return $false }
    return $DisplayName -imatch ('(?<![0-9.])' + [regex]::Escape($Version) + '(?![0-9.])')
}
