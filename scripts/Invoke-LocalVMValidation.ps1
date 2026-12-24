[CmdletBinding()]
param(
    [string[]]$WingetId,
    [string[]]$AppFolderName,
    [string]$VmName = 'Win11-IntuneTest',
    [string]$CheckpointName = 'Clean-Baseline',
    [string]$CheckpointId,
    [switch]$AllowVmPowerOff,
    [pscredential]$Credential,
    [switch]$ResetCredential,
    [switch]$SkipVerified,
    [switch]$ContinueOnError,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'OnboardingCompatibility.ps1')
. (Join-Path $PSScriptRoot 'QueueContract.ps1')
. (Join-Path $PSScriptRoot 'PackageContentHash.ps1')
. (Join-Path $PSScriptRoot 'WrapperFreshness.ps1')
. (Join-Path $PSScriptRoot 'SystemValidationEvidence.ps1')

$PipelineRoot = if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    Split-Path -Path $PSScriptRoot -Parent
}
else {
    (Get-Location).Path
}
Set-Location -LiteralPath $PipelineRoot

$ConfigDir      = Join-Path -Path $PipelineRoot -ChildPath 'config'
$LogsDir        = Join-Path -Path $PipelineRoot -ChildPath 'logs'
$PackagesDir    = Join-Path -Path $PipelineRoot -ChildPath 'psadt-packages'
$QueuePath      = Join-Path -Path $ConfigDir -ChildPath 'apps-queue.json'
$CredCachePath  = Join-Path -Path $ConfigDir -ChildPath 'vm-credential.xml'
$ValidationLog  = Join-Path -Path $LogsDir -ChildPath "vm-validation-$(Get-Date -Format 'yyyyMMdd').log"

New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null

if (-not (Test-Path -LiteralPath $QueuePath -PathType Leaf)) {
    throw "Queue file not found: $QueuePath. Run Phase 1 through Phase 3 first."
}

$VmObj = Get-VM -Name $VmName -ErrorAction SilentlyContinue
if ($null -eq $VmObj) { throw "Hyper-V VM '$VmName' was not found on this host." }

function Resolve-ValidationCheckpoint {
    param([Parameter(Mandatory)][string]$TargetVm, [Parameter(Mandatory)][string]$TargetCheckpoint, [string]$TargetId)

    $Matching = @(Get-VMCheckpoint -VMName $TargetVm -Name $TargetCheckpoint -ErrorAction SilentlyContinue |
        Sort-Object -Property CreationTime)
    if ($Matching.Count -eq 0) { throw "Checkpoint '$TargetCheckpoint' was not found on VM '$TargetVm'." }

    if ($TargetId) {
        $Selected = @($Matching | Where-Object { [string]$_.Id -eq $TargetId })
        if ($Selected.Count -eq 1) { return $Selected[0] }
    } elseif ($Matching.Count -eq 1) {
        return $Matching[0]
    }

    $Parent = (Get-VM -Name $TargetVm -ErrorAction Stop).PSObject.Properties['ParentCheckpointId']
    $List = foreach ($Checkpoint in $Matching) {
        $Marker = if ($null -ne $Parent -and [string]$Parent.Value -eq [string]$Checkpoint.Id) { ' (current VM parent)' } else { '' }
        "  -CheckpointId $($Checkpoint.Id)  created $($Checkpoint.CreationTime.ToString('yyyy-MM-dd HH:mm:ss'))$Marker"
    }
    $Reason = if ($TargetId) { "ID '$TargetId' does not match a checkpoint named '$TargetCheckpoint'" }
        else { "$($Matching.Count) checkpoints are named '$TargetCheckpoint'" }
    throw "$Reason on VM '$TargetVm'. Nothing was changed. Rerun with the one you intend:`n$($List -join "`n")"
}

$SelectedCheckpoint = Resolve-ValidationCheckpoint -TargetVm $VmName -TargetCheckpoint $CheckpointName -TargetId $CheckpointId
$CheckpointId = [string]$SelectedCheckpoint.Id

if ($null -eq $Credential) {
    if (-not $ResetCredential -and (Test-Path -LiteralPath $CredCachePath -PathType Leaf)) {
        try { $Credential = Import-Clixml -LiteralPath $CredCachePath } catch { $Credential = $null }
    }
    if ($null -eq $Credential) {
        $DefaultUser = "$VmName\IntuneAd"
        Write-Output "[AUTH] Prompting once for local VM credentials ($DefaultUser)..."
        $Credential = Get-Credential -UserName $DefaultUser -Message "Enter credentials for $VmName PowerShell Direct validation"
        $Credential | Export-Clixml -LiteralPath $CredCachePath
    }
}



function Set-SafeProp {
    param([Parameter(Mandatory)][psobject]$Target, [Parameter(Mandatory)][string]$Name, $Value)
    if ($null -eq $Target.PSObject.Properties[$Name]) {
        $Target | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
    else {
        $Target.$Name = $Value
    }
}

function Test-VersionEquivalent {
    param([string]$Actual, [string]$Expected)

    if ([string]::IsNullOrWhiteSpace($Actual) -or [string]::IsNullOrWhiteSpace($Expected)) {
        return $false
    }
    if ([string]::Equals($Actual, $Expected, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    if ($Actual -notmatch '^\d+(?:\.\d+)*$' -or $Expected -notmatch '^\d+(?:\.\d+)*$') {
        return $false
    }

    $NormalizeParts = {
        param([string]$Value)
        $Parts = @($Value.Split('.') | ForEach-Object {
            $Part = $_.TrimStart('0')
            if ([string]::IsNullOrEmpty($Part)) { '0' } else { $Part }
        })
        while ($Parts.Count -gt 1 -and $Parts[-1] -eq '0') {
            $Parts = @($Parts | Select-Object -First ($Parts.Count - 1))
        }
        return ($Parts -join '.')
    }

    return (& $NormalizeParts $Actual) -eq (& $NormalizeParts $Expected)
}

function Test-DetectedVersionMatchesApproved {
    param(
        [string]$Actual,
        [string]$Approved,
        [string]$ExpectedDetection,
        [string]$ValueName,
        $Mapping
    )

    if (Test-VersionEquivalent -Actual $Actual -Expected $Approved) {
        return $true
    }
    if ($ValueName -eq 'DisplayName' -and
        [string]::Equals($Actual, $ExpectedDetection, [System.StringComparison]::OrdinalIgnoreCase) -and
        (Test-VersionedDisplayName $ExpectedDetection $Approved)) {
        return $true
    }
    if ($null -eq $Mapping) {
        return $false
    }

    $MappedApproved = [string](Get-SafeProp -Target $Mapping -Name 'approvedVersion' -DefaultValue '')
    $MappedRegistry = [string](Get-SafeProp -Target $Mapping -Name 'registryVersion' -DefaultValue '')
    $MappingSource = [string](Get-SafeProp -Target $Mapping -Name 'source' -DefaultValue '')

    return (
        [string]::Equals($MappedApproved, $Approved, [System.StringComparison]::Ordinal) -and
        [string]::Equals($MappedRegistry, $ExpectedDetection, [System.StringComparison]::Ordinal) -and
        [string]::Equals($MappedRegistry, $Actual, [System.StringComparison]::Ordinal) -and
        -not [string]::IsNullOrWhiteSpace($MappingSource)
    )
}

function Ensure-SubObject {
    param([Parameter(Mandatory)][psobject]$Target, [Parameter(Mandatory)][string]$Name)
    $Prop = $Target.PSObject.Properties[$Name]
    if ($null -eq $Prop -or $null -eq $Prop.Value) {
        $Obj = [PSCustomObject]@{}
        $Target | Add-Member -NotePropertyName $Name -NotePropertyValue $Obj -Force
    }
    return $Target.$Name
}
function Test-OnboardingEvidence($Evidence) {
    if ($null -eq $Evidence) { return $false }
    $Confidence = 0.0
    $ValidConfidence = [double]::TryParse(
        [string](Get-SafeProp -Target $Evidence -Name 'confidence' -DefaultValue ''),
        [System.Globalization.NumberStyles]::Float,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [ref]$Confidence
    )
    return (
        [string](Get-SafeProp -Target $Evidence -Name 'sourceType' -DefaultValue '') -in @('winget-manifest','vendor-documentation','installer-framework-documentation','secondary-source','installer-metadata','windows-installer') -and
        -not [string]::IsNullOrWhiteSpace([string](Get-SafeProp -Target $Evidence -Name 'source' -DefaultValue '')) -and
        -not [string]::IsNullOrWhiteSpace([string](Get-SafeProp -Target $Evidence -Name 'field' -DefaultValue '')) -and
        -not [string]::IsNullOrWhiteSpace([string](Get-SafeProp -Target $Evidence -Name 'value' -DefaultValue '')) -and
        (Get-SafeProp -Target $Evidence -Name 'staticVerified' -DefaultValue $false) -eq $true -and
        [string](Get-SafeProp -Target $Evidence -Name 'evidenceStatus' -DefaultValue '') -eq 'candidate' -and
        $ValidConfidence -and -not [double]::IsNaN($Confidence) -and -not [double]::IsInfinity($Confidence) -and
        $Confidence -ge 0.70 -and $Confidence -le 1 -and
        -not [string]::IsNullOrWhiteSpace([string](Get-SafeProp -Target $Evidence -Name 'confidenceRationale' -DefaultValue ''))
    )
}

function Get-ValidationOutcome {
    param($InstallResult, $UninstallResult, [bool]$VersionMatches)
    $ValidExits = @(0, 3010)
    $InstallOk = ($InstallResult.ExitCode -in $ValidExits) -and $InstallResult.RegPresent -and $VersionMatches
    $CleanRemoval = $InstallOk -and (-not $UninstallResult.RegPresentAfterUnin)
    $UninstallOk = $CleanRemoval -and ($UninstallResult.ExitCode -in $ValidExits)
    return [PSCustomObject]@{
        InstallOk = $InstallOk
        UninstallOk = $UninstallOk
        CleanRemoval = $CleanRemoval
        Passed = $InstallOk -and $UninstallOk
    }
}

function Write-ValidationProgress {
    param(
        [Parameter(Mandatory)][string]$LogPath,
        [Parameter(Mandatory)][string]$App,
        [Parameter(Mandatory)][string]$Stage,
        [string]$Detail = ''
    )
    $Line = '[{0}] App={1} | Stage={2} | {3}' -f (Get-Date -Format 'o'), $App, $Stage, $Detail
    Add-Content -LiteralPath $LogPath -Value $Line -Encoding UTF8 -ErrorAction Stop
    Write-Output $Line
}

function Receive-VmValidationJob {
    param(
        [Parameter(Mandatory)][System.Management.Automation.Job]$Job,
        [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$TimeoutSeconds,
        [Parameter(Mandatory)][string]$Stage
    )
    try {
        if ($null -eq (Wait-Job -Job $Job -Timeout $TimeoutSeconds)) {
            Stop-Job -Job $Job -ErrorAction Stop
            throw "$Stage guest command timed out after $TimeoutSeconds seconds, including process launch. Guest processes may need inspection."
        }
        if ($Job.State -ne 'Completed') {
            $null = Receive-Job -Job $Job -ErrorAction Stop
            throw "$Stage guest command ended in state '$($Job.State)'."
        }
        $Result = @(Receive-Job -Job $Job -ErrorAction Stop)
        if ($Result.Count -ne 1 -or $null -eq $Result[0]) {
            throw "$Stage guest command returned $($Result.Count) results; expected one."
        }
        return $Result[0]
    } finally {
        Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue
    }
}



function Assert-SystemStageResult {
    param($Result, [string]$Stage)
    foreach ($Identity in @($Result.CommandIdentity, $Result.CheckIdentity)) {
        if ($null -eq $Identity -or [string]$Identity.sid -ne 'S-1-5-18' -or
            [string]::IsNullOrWhiteSpace([string]$Identity.name)) {
            throw "$Stage did not record both command and check identities as LocalSystem."
        }
    }
    if ([string]$Result.ProcessSid -ne 'S-1-5-18') {
        throw "$Stage launched process identity was not verified as LocalSystem."
    }
}

function Assert-VmPackageContentHash {
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$GuestDirectory, [Parameter(Mandatory)][string]$ExpectedHash)
    $HashFunction = (Get-Command Get-PackageContentHash -CommandType Function -ErrorAction Stop).Definition
    $Hash = @(Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock {
        param($Directory, $FunctionBody)
        Set-Item -Path 'Function:\Get-PackageContentHash' -Value ([scriptblock]::Create($FunctionBody))
        Get-PackageContentHash -Directory $Directory -IncludeManifest
    } -ArgumentList $GuestDirectory, $HashFunction)
    if ($Hash.Count -ne 1 -or [string]$Hash[0] -ine $ExpectedHash) {
        throw 'Guest wrapper contents do not match the current host package. SYSTEM validation cannot be bound to this artifact.'
    }
    return [string]$Hash[0]
}

function Get-UninstallSettleTimeoutSeconds {
    param([Parameter(Mandatory)]$App)
    $Property = $App.PSObject.Properties['uninstallSettleTimeoutSeconds']
    if ($null -eq $Property) { return 30 }
    $Seconds = 0
    if ($null -eq $Property.Value -or -not [int]::TryParse([string]$Property.Value, [ref]$Seconds) -or
        $Seconds -lt 1 -or $Seconds -gt 900) {
        throw 'uninstallSettleTimeoutSeconds must be a whole number between 1 and 900.'
    }
    return $Seconds
}

function Invoke-SystemVmStage {
    param(
        [Parameter(Mandatory)]$Session,
        [Parameter(Mandatory)][string]$WorkerScript,
        [Parameter(Mandatory)]$InputData,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [ValidateRange(1, 900)][int]$UninstallSettleTimeoutSeconds = 30
    )
    $ExtraSeconds = 45
    if ($InputData.mode -eq 'Uninstall') {
        $InputData['uninstallSettleTimeoutSeconds'] = $UninstallSettleTimeoutSeconds
        $ExtraSeconds = [Math]::Max(45, $UninstallSettleTimeoutSeconds + 15)
    }
    $Job = Invoke-Command -Session $Session -AsJob -ErrorAction Stop -ScriptBlock {
        param($Source, $DataJson, $Limit)
        $ErrorActionPreference = 'Stop'
        $Id = [guid]::NewGuid().ToString('N')
        if (-not [Environment]::Is64BitProcess) { throw 'SYSTEM validation requires 64-bit PowerShell Direct.' }
        $Root = Join-Path $env:SystemRoot 'System32\config\systemprofile\AppData\Local\IntunePipelineValidation'
        if (Test-Path -LiteralPath $Root) {
            if ((Get-Item -LiteralPath $Root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Validation staging root must not be a reparse point.'
            }
        } else { New-Item -ItemType Directory -Path $Root -Force | Out-Null }
        $Dir = Join-Path $Root $Id
        $TaskName = "IntunePipelineValidation-$Id"
        $Registered = $false
        $CleanupSafe = $false
        try {
            New-Item -ItemType Directory -Path $Dir -ErrorAction Stop | Out-Null
            $Acl = [Security.AccessControl.DirectorySecurity]::new()
            $Acl.SetAccessRuleProtection($true, $false)
            foreach ($Sid in @('S-1-5-18', 'S-1-5-32-544')) {
                $Rule = [Security.AccessControl.FileSystemAccessRule]::new(
                    [Security.Principal.SecurityIdentifier]::new($Sid), 'FullControl',
                    'ContainerInherit, ObjectInherit', 'None', 'Allow')
                $Acl.AddAccessRule($Rule)
            }
            Set-Acl -LiteralPath $Dir -AclObject $Acl -ErrorAction Stop
            $ScriptPath = Join-Path $Dir 'worker.ps1'
            $InputPath = Join-Path $Dir 'input.json'
            [IO.File]::WriteAllText($ScriptPath, $Source, [Text.UTF8Encoding]::new($false))
            [IO.File]::WriteAllText($InputPath, $DataJson, [Text.UTF8Encoding]::new($false))
            $PowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $Action = New-ScheduledTaskAction -Execute $PowerShell -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`" -InputPath `"$InputPath`""
            $Principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
            $Settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) `
                -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
            Register-ScheduledTask -TaskName $TaskName -Action $Action -Principal $Principal -Settings $Settings -ErrorAction Stop | Out-Null
            $Registered = $true
            Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
            $Deadline = (Get-Date).AddSeconds($Limit)
            $ResultPath = Join-Path $Dir 'result.json'
            $NoticePath = Join-Path $Dir 'uncertain.json'
            while ((Get-Date) -lt $Deadline) {
                if (Test-Path -LiteralPath $NoticePath) {
                    $Notice = Get-Content -LiteralPath $NoticePath -Raw -Encoding UTF8 | ConvertFrom-Json
                    throw "SYSTEM validation requires inspection: $($Notice.error); processId=$($Notice.processId); task=$TaskName; staging=$Dir. The task and process were not stopped."
                }
                if ((Test-Path -LiteralPath $ResultPath) -and
                    (Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop).State -ne 'Running') { break }
                Start-Sleep -Seconds 1
            }
            if (-not (Test-Path -LiteralPath $ResultPath) -or
                (Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop).State -eq 'Running') {
                $Diagnostics = "Task=$TaskName; resultFileExists=$(Test-Path -LiteralPath $ResultPath)"
                try {
                    $Task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
                    $Info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
                    $Diagnostics += "; taskState=$($Task.State); lastRunTime=$($Info.LastRunTime.ToString('o')); lastTaskResult=$($Info.LastTaskResult)"
                } catch {
                    $Diagnostics += "; scheduler diagnostics unavailable: $($_.Exception.Message)"
                }
                throw "SYSTEM validation timed out or failed to produce a result; child processes may remain. $Diagnostics"
            }
            $Envelope = Get-Content -LiteralPath $ResultPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $Envelope.success) { throw "SYSTEM validation failed: $($Envelope.error)" }
            $TaskResult = (Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop).LastTaskResult
            if ($TaskResult -ne 0) { throw "SYSTEM scheduled task returned $TaskResult despite reporting success." }
            foreach ($Identity in @($Envelope.result.CommandIdentity, $Envelope.result.CheckIdentity)) {
                if ($null -eq $Identity -or [string]$Identity.sid -ne 'S-1-5-18' -or
                    [string]::IsNullOrWhiteSpace([string]$Identity.name)) {
                    throw 'SYSTEM validation did not record both identities as LocalSystem.'
                }
            }
            if ([string]$Envelope.result.ProcessSid -ne 'S-1-5-18') {
                throw 'SYSTEM validation did not verify the launched process as LocalSystem.'
            }
            $CleanupSafe = $true
            return $Envelope.result
        } finally {
            if ($Registered -and $CleanupSafe) {
                Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
            }
            if ($CleanupSafe -and (Test-Path -LiteralPath $Dir)) { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction Stop }
        }
    } -ArgumentList $WorkerScript, ($InputData | ConvertTo-Json -Depth 10 -Compress), ($TimeoutSeconds + $ExtraSeconds)
    $Result = Receive-VmValidationJob -Job $Job -TimeoutSeconds ($TimeoutSeconds + $ExtraSeconds + 45) -Stage "$($InputData.mode) SYSTEM"
    Assert-SystemStageResult -Result $Result -Stage $InputData.mode
    return $Result
}

function Restore-CleanVmBaseline {
    param(
        [Parameter(Mandatory)][string]$TargetVm,
        [Parameter(Mandatory)][string]$TargetCheckpoint,
        [Parameter(Mandatory)][string]$TargetId,
        [switch]$AllowPowerOff
    )

    $Checkpoint = Resolve-ValidationCheckpoint -TargetVm $TargetVm -TargetCheckpoint $TargetCheckpoint -TargetId $TargetId
    Write-Host "Restoring checkpoint '$TargetCheckpoint' Id=$($Checkpoint.Id)."

    $State = [string](Get-VM -Name $TargetVm -ErrorAction Stop).State
    if ($State -in @('Running', 'Paused')) {
        if ($AllowPowerOff) {
            Write-Warning "-AllowVmPowerOff: turning off $State VM '$TargetVm'. Unsaved guest work is lost immediately."
            Stop-VM -Name $TargetVm -TurnOff -Force -ErrorAction Stop
        } else {
            Write-Warning "VM '$TargetVm' is $State. Hyper-V may try to save its memory during restore and time out (0x800705B4). Shut the VM down first, or rerun with -AllowVmPowerOff (discards unsaved guest work)."
        }
    }
    $Checkpoint | Restore-VMCheckpoint -Confirm:$false -ErrorAction Stop

    $CurrentVm = Get-VM -Name $TargetVm
    if ($CurrentVm.State -ne 'Running') { Start-VM -Name $TargetVm | Out-Null }

    $Deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $Deadline) {
        $Hb = Get-VMIntegrationService -VMName $TargetVm -Name 'Heartbeat' -ErrorAction SilentlyContinue
        if ($null -ne $Hb -and $Hb.PrimaryStatusDescription -eq 'OK') {
            Start-Sleep -Seconds 3
            return
        }
        Start-Sleep -Seconds 2
    }
    throw "Timed out waiting for Hyper-V Heartbeat on '$TargetVm' after restoring '$TargetCheckpoint'."
}

function Open-VmDirectSession {
    param([Parameter(Mandatory)][string]$TargetVm, [Parameter(Mandatory)][pscredential]$VmCred, [int]$TimeoutSeconds = 120)

    $Deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $LastErr  = $null

    while ((Get-Date) -lt $Deadline) {
        try {
            $Sess  = New-PSSession -VMName $TargetVm -Credential $VmCred -ErrorAction Stop
            $Probe = Invoke-Command -Session $Sess -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace($Probe)) { return $Sess }
            Remove-PSSession -Session $Sess -ErrorAction SilentlyContinue
        }
        catch {
            $LastErr = $_
            Start-Sleep -Seconds 3
        }
    }
    throw "Timed out establishing PowerShell Direct session to '$TargetVm': $($LastErr.Exception.Message)"
}

function Assert-VmReadyForRestore {
    param([Parameter(Mandatory)][string]$TargetVm, [Parameter(Mandatory)][pscredential]$VmCred)
    $State = [string](Get-VM -Name $TargetVm -ErrorAction Stop).State
    if ($State -eq 'Off') { return }
    if ($State -ne 'Running') { throw "Cannot inspect VM '$TargetVm' in state '$State'; restore is blocked." }
    $Guest = Open-VmDirectSession -TargetVm $TargetVm -VmCred $VmCred -TimeoutSeconds 30
    try {
        $Activity = Invoke-Command -Session $Guest -ErrorAction Stop -ScriptBlock {
            $Tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -like 'IntunePipelineValidation-*' })
            $Service = Get-CimInstance -ClassName Win32_Service -Filter "Name='msiserver'" -ErrorAction Stop
            if ($null -eq $Service) { throw 'Cannot determine Windows Installer service identity.' }
            $ServiceId = if ($Service.State -eq 'Running') { [int]$Service.ProcessId } else { 0 }
            $Processes = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop | Where-Object {
                $_.Name -match '^(?i:msiexec|unins.*|setup|installer|Invoke-AppDeployToolkit)\.exe$' -and
                -not ($_.Name -ieq 'msiexec.exe' -and $ServiceId -gt 0 -and $_.ProcessId -eq $ServiceId)
            } | Select-Object Name,ProcessId,ExecutablePath)
            $MsiActive = $false
            try {
                $Mutex = [Threading.Mutex]::OpenExisting('Global\_MSIExecute')
                try {
                    $Acquired = $false
                    try { $Acquired = $Mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $Acquired = $true }
                    $MsiActive = -not $Acquired
                    if ($Acquired) { $Mutex.ReleaseMutex() }
                } finally { $Mutex.Dispose() }
            } catch [Threading.WaitHandleCannotBeOpenedException] { }
            [PSCustomObject]@{ Tasks=@($Tasks | ForEach-Object { $_.TaskName }); Processes=$Processes; MsiActive=$MsiActive }
        }
        if (@($Activity.Tasks).Count -or @($Activity.Processes).Count -or $Activity.MsiActive) {
            $Details = @($Activity.Processes | ForEach-Object { "$($_.Name) PID=$($_.ProcessId) path=$($_.ExecutablePath)" }) -join '; '
            throw "VM '$TargetVm' has validation tasks [$(@($Activity.Tasks) -join ', ')] or active installers [$Details]; MSI execution active=$($Activity.MsiActive). Inspect and resolve activity before restoring."
        }
    } finally { Remove-PSSession -Session $Guest -ErrorAction Stop }
}

$QueueBackup = Join-Path -Path $LogsDir -ChildPath "apps-queue-pre-p4-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff').json.bak"
Copy-Item -LiteralPath $QueuePath -Destination $QueueBackup -Force

$Queue   = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
$AllApps = @($Queue.apps)
if ($AllApps.Count -eq 0) { throw "config\apps-queue.json contains 0 applications." }

$Targets = @($AllApps)
if ($WingetId -and @($WingetId).Count -gt 0)           { $Targets = @($Targets | Where-Object { $_.wingetId -in $WingetId }) }
if ($AppFolderName -and @($AppFolderName).Count -gt 0) { $Targets = @($Targets | Where-Object { $_.folderName -in $AppFolderName }) }
if ($SkipVerified) {
    $Targets = @($Targets | Where-Object {
        if (-not [bool](Get-SafeProp -Target $_ -Name 'vmVerified' -DefaultValue $false)) { return $true }
        $FolderToCheck = [string](Get-SafeProp -Target $_ -Name 'folderName' -DefaultValue '')
        if ([string]::IsNullOrWhiteSpace($FolderToCheck)) { return $true }
        try {
            $PackageToCheck = Join-Path $PackagesDir $FolderToCheck
            Assert-CurrentWrapper -App $_ -PackageDir $PackageToCheck
            Assert-SystemValidationEvidence -App $_ -PackageDir $PackageToCheck
            return $false
        } catch { return $true }
    })
}
if ($Force) {
    $Targets = @($Targets)
}

if ($Targets.Count -eq 0) {
    Write-Output "[INFO] No matching unverified applications to validate in Phase 4."
    return
}

$Summary = @()
$FailureCount = 0

foreach ($App in $Targets) {
    $Folder      = [string](Get-SafeProp -Target $App -Name 'folderName' -DefaultValue '')
    try {
    Assert-AppVersionConsistency -App $App -Phase 'Phase 4'
    $AppName     = [string](Get-SafeProp -Target $App -Name 'name' -DefaultValue $Folder)
    $AppVendor   = [string](Get-SafeProp -Target $App -Name 'vendor' -DefaultValue '')
    $ApprovedVer = [string](Get-SafeProp -Target $App -Name 'version' -DefaultValue '')
    if ([string]::IsNullOrWhiteSpace($ApprovedVer)) {
        throw "Missing approved version for '$Folder'. Run Phase 1 and approve the discovered WinGet version first."
    }
    $TimeoutSec  = [int](Get-SafeProp -Target $App -Name 'validationTimeoutSeconds' -DefaultValue 300)
    if ($TimeoutSec -le 0) { throw "validationTimeoutSeconds must be positive for '$Folder'." }
    $UninstallSettleSec = Get-UninstallSettleTimeoutSeconds -App $App
    if ([string](Get-QueueContractProperty $App 'deploymentContext' 'system') -ne 'system') {
        throw "Phase 4 SYSTEM validation does not validate user deployment context for '$Folder'."
    }

    $DetectObj   = Get-SafeProp -Target $App -Name 'detection'
    $InstallObj  = Get-SafeProp -Target $App -Name 'installCommand'
    $UninstObj   = Get-SafeProp -Target $App -Name 'uninstallCommand'
    $PkgMeta     = Get-SafeProp -Target $App -Name 'psadtPackage'
    if ($null -eq $DetectObj) { $DetectObj = [PSCustomObject]@{} }
    if ($null -eq $InstallObj) { $InstallObj = [PSCustomObject]@{} }
    if ($null -eq $UninstObj) { $UninstObj = [PSCustomObject]@{} }
    if ($null -eq $PkgMeta) { $PkgMeta = [PSCustomObject]@{} }

    $RegPath     = [string](Get-SafeProp -Target $DetectObj -Name 'registryPath' -DefaultValue '')
    $ValueName   = [string](Get-SafeProp -Target $DetectObj -Name 'valueName' -DefaultValue '')
    $ExpectedVer = [string](Get-SafeProp -Target $DetectObj -Name 'expectedVersion' -DefaultValue '')
    $EntryPoint  = [string](Get-SafeProp -Target $PkgMeta -Name 'entryPoint' -DefaultValue 'Invoke-AppDeployToolkit.exe')
    $LocalPkgDir = Join-Path -Path $PackagesDir -ChildPath $Folder

    if ([string]::IsNullOrWhiteSpace($RegPath) -or
        [string]::IsNullOrWhiteSpace($ValueName) -or
        [string]::IsNullOrWhiteSpace($ExpectedVer) -or
        ($ValueName -eq 'DisplayName' -and -not (Test-VersionedDisplayName $ExpectedVer $ApprovedVer)) -or
        [string](Get-SafeProp -Target $DetectObj -Name 'method' -DefaultValue '') -ne 'registry' -or
        [string]::IsNullOrWhiteSpace([string](Get-SafeProp -Target $InstallObj -Name 'commandLine' -DefaultValue '')) -or
        [string]::IsNullOrWhiteSpace([string](Get-SafeProp -Target $UninstObj -Name 'commandLine' -DefaultValue '')) -or
        -not (Test-OnboardingEvidence (Get-SafeProp -Target $InstallObj -Name 'evidence')) -or
        -not (Test-OnboardingEvidence (Get-SafeProp -Target $UninstObj -Name 'evidence')) -or
        -not (Test-OnboardingEvidence (Get-SafeProp -Target $DetectObj -Name 'evidence')) -or
        -not (Test-OnboardingEvidence (Get-SafeProp -Target $DetectObj -Name 'versionEvidence'))) {
        throw "Phase 4 blocked for '$Folder': install, uninstall, and detection inputs must be statically sourced during onboarding. Phase 4 will not discover or populate missing metadata."
    }

    if (-not (Test-Path -LiteralPath $LocalPkgDir -PathType Container)) {
        throw "PSADT package directory not found: $LocalPkgDir. Run Phase 3 (New-PsadtPackage.ps1) first."
    }
    Assert-CurrentWrapper -App $App -PackageDir $LocalPkgDir
    $ValidatedPackageHash = Get-PackageContentHash -Directory $LocalPkgDir -IncludeManifest
    $ValidatedInstallerHash = [string](Get-SafeProp -Target (Get-SafeProp -Target $App -Name 'downloadedArtifact') -Name 'sha256' -DefaultValue '')
    } catch {
        $PreflightError = "Phase 4 blocked for '$($App.wingetId)' ($Folder): $($_.Exception.Message)"
        Write-ValidationProgress -LogPath $ValidationLog -App $Folder -Stage 'Preflight blocked' -Detail $PreflightError
        if ([bool](Get-SafeProp -Target $App -Name 'vmVerified' -DefaultValue $false)) {
            Set-SafeProp -Target $App -Name 'vmVerified' -Value $false
            foreach ($SectionName in @('installCommand', 'uninstallCommand', 'detection')) {
                $Section = Get-SafeProp -Target $App -Name $SectionName
                if ($null -ne $Section) {
                    Set-SafeProp -Target $Section -Name 'vmVerified' -Value $false
                    Set-SafeProp -Target $Section -Name 'verificationStatus' -Value 'pending-vm'
                }
            }
            foreach ($EvidenceName in @('verifiedInstallExitCode','verifiedUninstallExitCode','verifiedInstallLocation')) {
                if ($null -ne $App.PSObject.Properties[$EvidenceName]) { $App.PSObject.Properties.Remove($EvidenceName) }
            }
            if ($null -ne $App.PSObject.Properties['systemValidation']) { $App.PSObject.Properties.Remove('systemValidation') }
            Set-SafeProp -Target $Queue -Name 'updatedAt' -Value (Get-Date -Format 'o')
            $Queue | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
        }
        if (-not $ContinueOnError) { throw $PreflightError }
        Write-Warning $PreflightError
        $FailureCount++
        $Summary += [PSCustomObject]@{
            FolderName = $Folder
            InstallExit = 'BLOCKED'
            Detected = 'Not tested'
            UninstallExit = 'BLOCKED'
            CleanRemoval = $false
            VmVerified = $false
        }
        continue
    }

    Write-Output "`n=== Validating $Folder on $VmName ==="

    $Attempt      = 0
    $MaxAttempts  = 2
    $AppCompleted = $false
    Set-SafeProp -Target $App -Name 'vmVerified' -Value $false
    foreach ($Section in @($InstallObj, $UninstObj, $DetectObj)) {
        Set-SafeProp -Target $Section -Name 'vmVerified' -Value $false
        Set-SafeProp -Target $Section -Name 'verificationStatus' -Value 'pending-vm'
    }
    foreach ($EvidenceName in @('verifiedInstallExitCode','verifiedUninstallExitCode','verifiedInstallLocation')) {
        if ($null -ne $App.PSObject.Properties[$EvidenceName]) {
            $App.PSObject.Properties.Remove($EvidenceName)
        }
    }
    Set-SafeProp -Target $Queue -Name 'updatedAt' -Value (Get-Date -Format 'o')
    $Queue | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $QueuePath -Encoding UTF8

    while (-not $AppCompleted -and $Attempt -lt $MaxAttempts) {
        $Attempt++
        $Session    = $null
        $Stage      = 'Checking guest before restore'
        try {
            Write-ValidationProgress -LogPath $ValidationLog -App $Folder -Stage $Stage -Detail "Attempt $Attempt of $MaxAttempts; VM=$VmName"
            Assert-VmReadyForRestore -TargetVm $VmName -VmCred $Credential
            $Stage = 'Restoring checkpoint'
            Write-ValidationProgress -LogPath $ValidationLog -App $Folder -Stage $Stage -Detail "Attempt $Attempt of $MaxAttempts; VM=$VmName; checkpoint=$CheckpointName; checkpointId=$CheckpointId; allowVmPowerOff=$AllowVmPowerOff"
            Restore-CleanVmBaseline -TargetVm $VmName -TargetCheckpoint $CheckpointName -TargetId $CheckpointId -AllowPowerOff:$AllowVmPowerOff
            $Stage = 'Connecting to guest'
            Write-ValidationProgress -LogPath $ValidationLog -App $Folder -Stage $Stage -Detail "Attempt $Attempt of $MaxAttempts"
            $Session = Open-VmDirectSession -TargetVm $VmName -VmCred $Credential -TimeoutSeconds 120

            $GuestMeta = Invoke-Command -Session $Session -ScriptBlock {
                $OsInfo = Get-CimInstance -ClassName Win32_OperatingSystem
                $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
                [PSCustomObject]@{
                    User    = $Identity.Name
                    IsSystem = $Identity.IsSystem
                    Is64Bit = [Environment]::Is64BitProcess
                    OsTitle = "$($OsInfo.Caption) ($($OsInfo.BuildNumber))"
                }
            }

            $GuestStageDir = "C:\IntuneTest\$Folder"
            $Stage = 'Copying package'
            Write-ValidationProgress -LogPath $ValidationLog -App $Folder -Stage $Stage -Detail "Attempt $Attempt of $MaxAttempts"
            Write-Output "[$(Get-Date -Format 'HH:mm:ss')] Copying PSADT package to $VmName..."

            Invoke-Command -Session $Session -ScriptBlock {
                param($Dir)
                New-Item -ItemType Directory -Path 'C:\ProgramData\Microsoft\IntuneManagementExtension\Logs' -Force | Out-Null
                if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
                New-Item -ItemType Directory -Path 'C:\IntuneTest' -Force | Out-Null
            } -ArgumentList $GuestStageDir

            Copy-Item -LiteralPath $LocalPkgDir -Destination 'C:\IntuneTest\' -ToSession $Session -Recurse -Force

            # Copied files keep the host's internet mark, which makes Start-Process wait on an
            # invisible security prompt. Intune-delivered content carries no such mark.
            Invoke-Command -Session $Session -ScriptBlock {
                param($Dir)
                Get-ChildItem -LiteralPath $Dir -Recurse -File -Force | Unblock-File -ErrorAction Stop
            } -ArgumentList $GuestStageDir -ErrorAction Stop
            $GuestHashBeforeInstall = Assert-VmPackageContentHash -Session $Session -GuestDirectory $GuestStageDir -ExpectedHash $ValidatedPackageHash

            $Stage = 'Installing and checking detection as SYSTEM'
            Write-ValidationProgress -LogPath $ValidationLog -App $Folder -Stage $Stage -Detail "Attempt $Attempt of $MaxAttempts; guest process timeout $TimeoutSec seconds"
            Write-Output "[$(Get-Date -Format 'HH:mm:ss')] Running silent Install & registry check as SYSTEM (timeout $TimeoutSec seconds)..."

            $WorkerSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'VmSystemValidationWorker.ps1') -Raw -Encoding UTF8
            $InstEval = Invoke-SystemVmStage -Session $Session -WorkerScript $WorkerSource -TimeoutSeconds $TimeoutSec -InputData @{
                stageDir = $GuestStageDir; entry = $EntryPoint; mode = 'Install'; timeoutSeconds = $TimeoutSec
                registryPath = $RegPath; valueName = $ValueName
            }

            $GuestHashAfterInstall = Assert-VmPackageContentHash -Session $Session -GuestDirectory $GuestStageDir -ExpectedHash $ValidatedPackageHash
            $Stage = 'Uninstalling and checking cleanup as SYSTEM'
            Write-ValidationProgress -LogPath $ValidationLog -App $Folder -Stage $Stage -Detail "Attempt $Attempt of $MaxAttempts; install exit=$($InstEval.ExitCode); detection present=$($InstEval.RegPresent); guest process timeout $TimeoutSec seconds; uninstall settle timeout $UninstallSettleSec seconds"
            Write-Output "[$(Get-Date -Format 'HH:mm:ss')] Running silent Uninstall & cleanup check as SYSTEM (process timeout $TimeoutSec seconds; settle timeout $UninstallSettleSec seconds)..."
            $UninstEval = Invoke-SystemVmStage -Session $Session -WorkerScript $WorkerSource -TimeoutSeconds $TimeoutSec -UninstallSettleTimeoutSeconds $UninstallSettleSec -InputData @{
                stageDir = $GuestStageDir; entry = $EntryPoint; mode = 'Uninstall'; timeoutSeconds = $TimeoutSec
                registryPath = $RegPath; installLocation = $InstEval.InstallLocation
            }

            $Stage = 'Evaluating results'
            $GuestHashAfterUninstall = Assert-VmPackageContentHash -Session $Session -GuestDirectory $GuestStageDir -ExpectedHash $ValidatedPackageHash
            Assert-CurrentWrapper -App $App -PackageDir $LocalPkgDir
            $HostHashAfterValidation = Get-PackageContentHash -Directory $LocalPkgDir -IncludeManifest
            if ($HostHashAfterValidation -ine $ValidatedPackageHash) {
                throw 'Host wrapper changed during SYSTEM validation. Rerun Phase 4 with the current package.'
            }
            $VersionMapping = Get-SafeProp -Target $DetectObj -Name 'versionMapping'
            $VersionMatches = Test-DetectedVersionMatchesApproved `
                -Actual ([string]$InstEval.DetectedValue) `
                -Approved $ApprovedVer `
                -ExpectedDetection $ExpectedVer `
                -ValueName $ValueName `
                -Mapping $VersionMapping
            $Outcome = Get-ValidationOutcome -InstallResult $InstEval -UninstallResult $UninstEval -VersionMatches $VersionMatches
            $InstallOk = $Outcome.InstallOk
            $UninstallOk = $Outcome.UninstallOk
            $CleanRemoval = $Outcome.CleanRemoval
            $Passed = $Outcome.Passed

            $EvidenceLine = "[{0}] App={1} | IntendedContext={2} | DirectAccount={3} | InstallAccount={4} | InstallProcessSid={5} | DetectionAccount={6} | UninstallAccount={7} | UninstallProcessSid={8} | CleanupAccount={9} | VM={10} | Ckpt={11} | 64BitDirectPS={12} | OS={13} | Mode=Silent | InstallExit={14} | Detected={15}={16} (ApprovedVersion={17}, DetectionExpected={18}) | InstallLocation={19} | UninstallExit={20} | CleanRemoval={21} | Passed={22}" -f `
                (Get-Date -Format 'o'),
                $Folder,
                [string](Get-QueueContractProperty $App 'deploymentContext' 'system'),
                $GuestMeta.User,
                $InstEval.CommandIdentity.name,
                $InstEval.ProcessSid,
                $InstEval.CheckIdentity.name,
                $UninstEval.CommandIdentity.name,
                $UninstEval.ProcessSid,
                $UninstEval.CheckIdentity.name,
                $VmName,
                $CheckpointName,
                $GuestMeta.Is64Bit,
                $GuestMeta.OsTitle,
                $InstEval.ExitCode,
                $ValueName,
                $InstEval.DetectedValue,
                $ApprovedVer,
                $ExpectedVer,
                $InstEval.InstallLocation,
                $UninstEval.ExitCode,
                $CleanRemoval,
                $Passed

            Write-Output $EvidenceLine
            Add-Content -LiteralPath $ValidationLog -Value $EvidenceLine -Encoding UTF8

            if (-not $Passed) {
                $FailLogDir = Join-Path -Path $LogsDir -ChildPath "vm-failures\$Folder"
                New-Item -ItemType Directory -Path $FailLogDir -Force | Out-Null
                try {
                    Copy-Item -Path 'C:\Windows\Logs\Software\*.log' -Destination $FailLogDir -FromSession $Session -Force -ErrorAction SilentlyContinue
                    Get-ChildItem -LiteralPath $FailLogDir -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge (Get-Date).AddMinutes(-10) } |
                        ForEach-Object {
                            Select-String -LiteralPath $_.FullName `
                                -Pattern 'type="3"|Cannot validate argument|Cannot process argument|Error Record:|Exception|CategoryInfo|FullyQualifiedErrorId|Failed' |
                                Select-Object -Last 5 |
                                ForEach-Object {
                                    Write-Warning "[PSADT-LOG] $($_.Line)"
                                }
                        }
                }
                catch {}
            }

            if (-not $Passed -and $Attempt -lt $MaxAttempts -and ($InstEval.ExitCode -eq -2146232797 -or $UninstEval.ExitCode -eq -2146232797)) {
                Write-Warning "[RETRY] Transient CLR exit code (-2146232797) detected for '$Folder'. Restoring baseline and retrying..."
                continue
            }

            Set-SafeProp -Target $App -Name 'vmVerified'                -Value $Passed
            Set-SafeProp -Target $App -Name 'vmName'                    -Value $VmName
            Set-SafeProp -Target $App -Name 'systemValidation' -Value ([PSCustomObject]@{
                schemaVersion = 1; passed = $Passed; recordedAt = (Get-Date -Format 'o'); directAccount = $GuestMeta.User
                wingetId = $App.wingetId; approvedVersion = $ApprovedVer; folderName = $Folder
                installerSha256 = $ValidatedInstallerHash; packageContentSha256 = $ValidatedPackageHash
                packageHashAlgorithm = 'sha256-ordinal-path-v1-with-manifest'
                guestHashBeforeInstall = $GuestHashBeforeInstall; guestHashAfterInstall = $GuestHashAfterInstall
                guestHashAfterUninstall = $GuestHashAfterUninstall; hostHashAfterValidation = $HostHashAfterValidation
                installPassed = ($InstEval.ExitCode -in @(0, 3010)); detectionPassed = ($InstEval.RegPresent -and $VersionMatches)
                uninstallPassed = ($UninstEval.ExitCode -in @(0, 3010)); cleanupPassed = $CleanRemoval
                installExitCode = [int]$InstEval.ExitCode; uninstallExitCode = [int]$UninstEval.ExitCode
                detectedValue = [string]$InstEval.DetectedValue; detectionValueName = $ValueName; detectionExpectedValue = $ExpectedVer
                installAccount = $InstEval.CommandIdentity.name; installSid = $InstEval.CommandIdentity.sid; installProcessSid = $InstEval.ProcessSid
                detectionAccount = $InstEval.CheckIdentity.name; detectionSid = $InstEval.CheckIdentity.sid
                uninstallAccount = $UninstEval.CommandIdentity.name; uninstallSid = $UninstEval.CommandIdentity.sid; uninstallProcessSid = $UninstEval.ProcessSid
                cleanupAccount = $UninstEval.CheckIdentity.name; cleanupSid = $UninstEval.CheckIdentity.sid
            })
            Set-SafeProp -Target $App -Name 'verifiedInstallExitCode'   -Value ([int]$InstEval.ExitCode)
            Set-SafeProp -Target $App -Name 'verifiedUninstallExitCode' -Value ([int]$UninstEval.ExitCode)
            if (-not [string]::IsNullOrWhiteSpace($InstEval.InstallLocation)) {
                Set-SafeProp -Target $App -Name 'verifiedInstallLocation' -Value $InstEval.InstallLocation
            }

            $InstallObj = Ensure-SubObject -Target $App -Name 'installCommand'
            Set-SafeProp -Target $InstallObj -Name 'vmVerified'         -Value $InstallOk
            Set-SafeProp -Target $InstallObj -Name 'verificationStatus' -Value $(if ($InstallOk) { 'verified-in-vm' } else { 'failed-in-vm' })

            Set-SafeProp -Target $UninstObj  -Name 'vmVerified'         -Value $UninstallOk
            Set-SafeProp -Target $UninstObj  -Name 'verificationStatus' -Value $(if ($UninstallOk) { 'verified-in-vm' } else { 'failed-in-vm' })

            Set-SafeProp -Target $DetectObj  -Name 'vmVerified'         -Value $InstallOk
            Set-SafeProp -Target $DetectObj  -Name 'verificationStatus' -Value $(if ($InstallOk) { 'verified-in-vm' } else { 'failed-in-vm' })

            Set-SafeProp -Target $Queue -Name 'updatedAt' -Value (Get-Date -Format 'o')
            $Queue | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $QueuePath -Encoding UTF8

            $Summary += [PSCustomObject]@{
                FolderName    = $Folder
                InstallExit   = $InstEval.ExitCode
                Detected      = "$ValueName=$($InstEval.DetectedValue)"
                UninstallExit = $UninstEval.ExitCode
                CleanRemoval  = $CleanRemoval
                VmVerified    = $Passed
            }

            $AppCompleted = $true

            if (-not $Passed) {
                $ErrMsg = "VM validation failed for '$Folder': InstallExit=$($InstEval.ExitCode), DetectedValue='$($InstEval.DetectedValue)' (ApprovedVersion '$ApprovedVer', DetectionExpected '$ExpectedVer'), UninstallExit=$($UninstEval.ExitCode), CleanRemoval=$CleanRemoval."
                $FailureCount++
                if ($ContinueOnError) { Write-Warning $ErrMsg } else { throw $ErrMsg }
            }
        }
        catch {
            Write-ValidationProgress -LogPath $ValidationLog -App $Folder -Stage 'Error' -Detail "Attempt $Attempt of $MaxAttempts; last stage=$Stage; $($_.Exception.Message)"
            if ($Stage -like '*as SYSTEM' -or $Stage -eq 'Checking guest before restore') {
                throw "SYSTEM validation stopped for '$Folder': $($_.Exception.Message). Inspect guest processes and scheduled tasks before retrying."
            }
            if ($Attempt -lt $MaxAttempts -and $_.Exception.Message -match 'session state is Closed|PowerShell Direct|transport') {
                Write-Warning "[RETRY] Transient PowerShell Direct transport error for '$Folder': $($_.Exception.Message). Retrying..."
                continue
            }
            if ($ContinueOnError) {
                $FailureCount++
                Write-Warning "[ERROR] Validation failed for '$Folder': $($_.Exception.Message)"
                Set-SafeProp -Target $App -Name 'vmVerified' -Value $false
                foreach ($EvidenceName in @('verifiedInstallExitCode','verifiedUninstallExitCode','verifiedInstallLocation')) {
                    if ($null -ne $App.PSObject.Properties[$EvidenceName]) {
                        $App.PSObject.Properties.Remove($EvidenceName)
                    }
                }
                Set-SafeProp -Target $Queue -Name 'updatedAt' -Value (Get-Date -Format 'o')
                $Queue | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
                $Summary += [PSCustomObject]@{
                    FolderName    = $Folder
                    InstallExit   = 'ERR'
                    Detected      = 'Failed'
                    UninstallExit = 'ERR'
                    CleanRemoval  = $false
                    VmVerified    = $false
                }
                $AppCompleted = $true
            }
            else {
                throw
            }
        }
        finally {
            if ($null -ne $Session) {
                Remove-PSSession -Session $Session -ErrorAction SilentlyContinue
            }
        }
    }
}

Write-Output "`n=== Phase 4: Local Hyper-V Validation Summary ==="
$Summary | Format-Table -AutoSize
if ($FailureCount -gt 0) {
    throw "Phase 4 incomplete: $FailureCount app(s) were blocked or failed validation. Review the warnings and summary before Phase 5."
}
