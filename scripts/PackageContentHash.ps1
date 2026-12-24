param(
    [string]$Path,
    [switch]$Legacy,
    [switch]$IncludeManifest
)

$script:PackageContentHashScript = $PSCommandPath

function Get-PackageContentHash {
    param([string]$Directory, [switch]$LegacyOrder, [switch]$IncludeManifest)
    $Directory = [System.IO.Path]::GetFullPath($Directory).TrimEnd('\')
    $Files = @(Get-ChildItem -LiteralPath $Directory -File -Recurse -ErrorAction Stop)
    if ($LegacyOrder) {
        $Files = @($Files | Sort-Object FullName)
    } else {
        $Paths = [string[]]@($Files | ForEach-Object { $_.FullName.Substring($Directory.Length).TrimStart('\') })
        [Array]::Sort($Paths, [StringComparer]::Ordinal)
    }
    $Entries = if ($LegacyOrder) {
        foreach ($File in $Files) {
            $Relative = $File.FullName.Substring($Directory.Length).TrimStart('\')
            if (-not $IncludeManifest -and $Relative -ieq 'psadt-package.json') { continue }
            "$Relative`0$((Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256 -ErrorAction Stop).Hash)"
        }
    } else {
        foreach ($Relative in $Paths) {
            if (-not $IncludeManifest -and $Relative -ieq 'psadt-package.json') { continue }
            "$Relative`0$((Get-FileHash -LiteralPath (Join-Path $Directory $Relative) -Algorithm SHA256 -ErrorAction Stop).Hash)"
        }
    }
    $Hasher = [System.Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($Hasher.ComputeHash([System.Text.UTF8Encoding]::new($false).GetBytes(($Entries -join "`n")))).Replace('-', '')
    } finally { $Hasher.Dispose() }
}

function Get-AlternateLegacyPackageContentHash {
    param([string]$Directory, [switch]$IncludeManifest)
    $Command = if ($PSVersionTable.PSVersion.Major -ge 6) { 'powershell.exe' } else { 'pwsh.exe' }
    $Executable = Get-Command $Command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $Executable) { return $null }
    $ScriptArgument = $script:PackageContentHashScript
    $PathArgument = $Directory
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        $ScriptArgument = '"' + $ScriptArgument + '"'
        $PathArgument = '"' + $PathArgument + '"'
    }
    $Arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ScriptArgument, '-Path', $PathArgument, '-Legacy')
    if ($IncludeManifest) { $Arguments += '-IncludeManifest' }
    $Output = @(& $Executable.Source @Arguments)
    if ($LASTEXITCODE -ne 0 -or $Output.Count -ne 1 -or [string]$Output[0] -notmatch '^[A-Fa-f0-9]{64}$') {
        throw "Failed to verify legacy package content hash using $Command."
    }
    return [string]$Output[0]
}

function Test-PackageContentHash {
    param([string]$Directory, [string]$ExpectedHash, [string]$Algorithm)
    if ($ExpectedHash -notmatch '^[A-Fa-f0-9]{64}$') { return $false }
    if ($Algorithm -eq 'sha256-ordinal-path-v1') {
        return (Get-PackageContentHash -Directory $Directory) -ieq $ExpectedHash
    }
    if (-not [string]::IsNullOrWhiteSpace($Algorithm)) {
        throw "Unsupported package content hash algorithm '$Algorithm'."
    }
    if ((Get-PackageContentHash -Directory $Directory -LegacyOrder) -ieq $ExpectedHash) { return $true }
    $Alternate = Get-AlternateLegacyPackageContentHash -Directory $Directory
    if ($null -eq $Alternate) {
        throw 'Legacy package hash differs in this PowerShell version and the other PowerShell executable is unavailable. Use the original PowerShell version or rebuild the wrapper in Phase 3.'
    }
    return $Alternate -ieq $ExpectedHash
}

if ($MyInvocation.InvocationName -ne '.') {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'A package path is required.' }
    Get-PackageContentHash -Directory $Path -LegacyOrder:$Legacy -IncludeManifest:$IncludeManifest
}
