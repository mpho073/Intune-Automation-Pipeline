param([Parameter(Mandatory)][string]$NativeSource)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$NamespacePattern = '(?m)^namespace IntunePipeline[ \t]*\r?$'
if ([regex]::Matches($NativeSource, $NamespacePattern).Count -ne 1) { throw 'Session inventory native source is invalid.' }
$Namespace = 'IntunePipeline.SessionProbe' + [guid]::NewGuid().ToString('N')
$NativeSource = [regex]::Replace($NativeSource, $NamespacePattern, "namespace $Namespace")
Add-Type -TypeDefinition $NativeSource -ErrorAction Stop
$NativeType = "$Namespace.VmSessionNative" -as [type]
if ($null -eq $NativeType) { throw 'Session inventory native type did not load.' }

function Get-InventoryRows {
    param([object[]]$Sessions, [object[]]$Processes, [Parameter(Mandatory)][type]$NativeType)
    foreach ($Session in $Sessions) {
        if ([string]::IsNullOrWhiteSpace([string]$Session.User)) { continue }
        $Account = if ([string]::IsNullOrWhiteSpace([string]$Session.Domain)) { [string]$Session.User } else { "$($Session.Domain)\$($Session.User)" }
        $Sid = ''
        $Issue = ''
        try {
            $Sid = ([Security.Principal.NTAccount]::new($Account)).Translate([Security.Principal.SecurityIdentifier]).Value
        } catch { $Issue = "Account SID could not be resolved: $($_.Exception.Message)" }
        $Candidates = @($Processes | Where-Object { $_.SessionId -eq $Session.SessionId -and $_.Name -ieq 'explorer.exe' })
        $Elevations = [Collections.Generic.List[string]]::new()
        $Observed = [Collections.Generic.List[int]]::new()
        foreach ($Candidate in $Candidates) {
            try {
                $Before = Get-CimInstance Win32_Process -Filter "ProcessId=$($Candidate.ProcessId)" -ErrorAction Stop
                if ($null -eq $Before -or $Before.CreationDate -ne $Candidate.CreationDate) { throw 'Reference process changed before its token was inspected.' }
                $Token = $NativeType::GetProcessToken([int]$Candidate.ProcessId)
                $After = Get-CimInstance Win32_Process -Filter "ProcessId=$($Candidate.ProcessId)" -ErrorAction Stop
                if ($null -eq $After -or $After.CreationDate -ne $Candidate.CreationDate) { throw 'Reference process changed while its token was inspected.' }
                if (-not $Sid -or $Token.Sid -ne $Sid -or $Token.SessionId -ne $Session.SessionId) { throw 'Reference process token does not match the session account and session ID.' }
                $Observed.Add([int]$Candidate.ProcessId)
                $Elevations.Add($(if ($Token.Elevated) { 'Elevated' } else { 'Not elevated' }))
            } catch {
                $Issue = @($Issue, "Process $($Candidate.ProcessId): $($_.Exception.Message)") -ne '' -join '; '
            }
        }
        $UniqueElevations = @($Elevations | Select-Object -Unique)
        $Elevation = if ($UniqueElevations.Count -eq 1) { $UniqueElevations[0] } elseif ($UniqueElevations.Count -gt 1) { 'Mixed' } else { 'Unknown' }
        $IdentityStatus = if ($Sid -and $Observed.Count -gt 0 -and -not $Issue) { 'Observed' } else { 'Unconfirmed' }
        if ($Candidates.Count -eq 0) { $Issue = @($Issue, 'No explorer.exe reference process in this session.') -ne '' -join '; ' }
        [pscustomobject]@{
            SessionId = [int]$Session.SessionId
            Station = [string]$Session.Station
            State = $(switch ([int]$Session.State) { 0 { 'Active' } 1 { 'Connected' } 4 { 'Disconnected' } default { "Other ($($Session.State))" } })
            Account = $Account
            UserSid = $Sid
            IdentityStatus = $IdentityStatus
            ReferenceProcessIds = ($Observed -join ',')
            ReferenceTokenElevation = $Elevation
            AccountType = 'Unknown'
            Issue = $Issue
        }
    }
}

$Sessions = @($NativeType::GetSessions())
$Processes = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop)
Get-InventoryRows -Sessions $Sessions -Processes $Processes -NativeType $NativeType
