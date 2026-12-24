param([Parameter(Mandatory)][string]$InputPath)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-SystemIdentity {
    $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($Identity.User.Value -ne 'S-1-5-18') {
        throw "Expected LocalSystem (S-1-5-18), got $($Identity.Name) ($($Identity.User.Value))."
    }
    return [PSCustomObject]@{ name = $Identity.Name; sid = $Identity.User.Value }
}

function Invoke-SystemPackage {
    param([string]$StageDir, [string]$Entry, [string]$Mode, [int]$WaitSeconds)
    $Path = Join-Path $StageDir $Entry
    $Args = if ($Entry -like '*.exe') {
        @('-DeploymentType', $Mode, '-DeployMode', 'Silent')
    } else {
        @('-ExecutionPolicy', 'Bypass', '-NoProfile', '-File', "`"$Path`"", '-DeploymentType', $Mode, '-DeployMode', 'Silent')
    }
    $Executable = if ($Entry -like '*.exe') { $Path } else { "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }
    $Process = Start-Process -FilePath $Executable -ArgumentList $Args -WorkingDirectory $StageDir -PassThru
    try {
        $ProcessInfo = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $($Process.Id)" -ErrorAction Stop
        if ($null -eq $ProcessInfo) { throw "Cannot verify the $Mode process identity: process already exited." }
        $Owner = Invoke-CimMethod -InputObject $ProcessInfo -MethodName GetOwnerSid -ErrorAction Stop
        if ($Owner.ReturnValue -ne 0 -or $Owner.Sid -ne 'S-1-5-18') {
            throw "$Mode process identity is not verified as LocalSystem (SID=$($Owner.Sid), result=$($Owner.ReturnValue))."
        }
        if (-not $Process.WaitForExit($WaitSeconds * 1000)) {
            throw "$Mode timed out after $WaitSeconds seconds; child processes may remain."
        }
        $Process.Refresh()
        if ($null -eq $Process.ExitCode) { throw "$Mode process did not return an exit code." }
        return [PSCustomObject]@{ exitCode = [int]$Process.ExitCode; processSid = $Owner.Sid }
    } finally {
        if (-not $Process.HasExited) { $Process.Kill(); $Process.WaitForExit() }
        $Process.Dispose()
    }
}

function Test-MsiExecutionActive {
    param([string]$MutexName = 'Global\_MSIExecute')
    try {
        $Mutex = [Threading.Mutex]::OpenExisting($MutexName)
    } catch [Threading.WaitHandleCannotBeOpenedException] {
        return $false
    }
    $Acquired = $false
    try {
        try {
            $Acquired = $Mutex.WaitOne(0)
        } catch [Threading.AbandonedMutexException] {
            $Acquired = $true
        }
        return -not $Acquired
    } finally {
        if ($Acquired) { $Mutex.ReleaseMutex() }
        $Mutex.Dispose()
    }
}

function Get-ActiveInstallerProcesses {
    param([string]$InstallLocation = '')
    $Service = Get-CimInstance -ClassName Win32_Service -Filter "Name='msiserver'" -ErrorAction Stop
    if ($null -eq $Service) { throw 'Cannot determine Windows Installer service process; validation cannot establish installer activity.' }
    $ServiceId = if ($Service.State -eq 'Running') { [int]$Service.ProcessId } else { 0 }
    $CleanLocation = $InstallLocation.TrimEnd('\')
    Get-Process -ErrorAction Stop | Where-Object {
        if ($_.Id -eq $PID) { return $false }
        if ($_.ProcessName -ieq 'msiexec' -and $ServiceId -gt 0 -and $_.Id -eq $ServiceId) { return $false }
        $_.ProcessName -match '^(msiexec|unins.*|setup|installer)$' -or
            ($CleanLocation -and $_.Path -like "$CleanLocation\*")
    }
}

function Invoke-SystemValidationStage {
    param($InputData)
    if ($InputData.mode -notin @('Install', 'Uninstall')) { throw "Unsupported validation mode '$($InputData.mode)'." }
    $CommandIdentity = Get-SystemIdentity
    $Command = Invoke-SystemPackage -StageDir $InputData.stageDir -Entry $InputData.entry -Mode $InputData.mode -WaitSeconds ([int]$InputData.timeoutSeconds)
    $CheckIdentity = Get-SystemIdentity
    if ($InputData.mode -eq 'Install') {
        $Deadline = (Get-Date).AddSeconds(15)
        do {
            $Active = @(Get-ActiveInstallerProcesses)
            $MsiActive = Test-MsiExecutionActive
            if ($Active.Count -eq 0 -and -not $MsiActive) { break }
            Start-Sleep -Seconds 1
        } while ((Get-Date) -lt $Deadline)
        if ($Active.Count -ne 0 -or $MsiActive) {
            $Details = @($Active | ForEach-Object { "$($_.ProcessName) PID=$($_.Id)" }) -join ', '
            throw "Install processes remained active after the settle timeout. Processes=[$Details]; MSI execution active=$MsiActive."
        }
        Start-Sleep -Seconds 2
        $Present = Test-Path -LiteralPath $InputData.registryPath -ErrorAction Stop
        $Value = ''
        $Location = ''
        if ($Present) {
            $Item = Get-ItemProperty -LiteralPath $InputData.registryPath -ErrorAction Stop
            if ($null -eq $Item.PSObject.Properties[$InputData.valueName]) { $Present = $false }
            else { $Value = [string]$Item.($InputData.valueName) }
            if ($Item.PSObject.Properties['InstallLocation']) { $Location = [string]$Item.InstallLocation }
        }
        return [PSCustomObject]@{
            ExitCode = $Command.exitCode; RegPresent = $Present; DetectedValue = $Value; InstallLocation = $Location
            CommandIdentity = $CommandIdentity; CheckIdentity = $CheckIdentity; ProcessSid = $Command.processSid
        }
    }
    $CleanLocation = ([string]$InputData.installLocation).TrimEnd('\')
    $Deadline = (Get-Date).AddSeconds(30)
    do {
        $StillPresent = Test-Path -LiteralPath $InputData.registryPath -ErrorAction Stop
        $Active = @(Get-ActiveInstallerProcesses -InstallLocation $CleanLocation)
        $MsiActive = Test-MsiExecutionActive
        if (-not $StillPresent -and $Active.Count -eq 0 -and -not $MsiActive) { break }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $Deadline)
    if ($Active.Count -ne 0 -or $MsiActive) {
        $Details = @($Active | ForEach-Object { "$($_.ProcessName) PID=$($_.Id)" }) -join ', '
        throw "Uninstall processes remained active after the cleanup timeout. Processes=[$Details]; MSI execution active=$MsiActive."
    }
    return [PSCustomObject]@{
        ExitCode = $Command.exitCode; RegPresentAfterUnin = $StillPresent
        CommandIdentity = $CommandIdentity; CheckIdentity = $CheckIdentity; ProcessSid = $Command.processSid
    }
}

try {
    $InputData = Get-Content -LiteralPath $InputPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $Result = Invoke-SystemValidationStage -InputData $InputData
    $Envelope = [PSCustomObject]@{ success = $true; result = $Result; error = '' }
} catch {
    $Envelope = [PSCustomObject]@{ success = $false; result = $null; error = $_.Exception.Message }
}
$OutputPath = Join-Path (Split-Path $InputPath) 'result.json'
$TemporaryPath = "$OutputPath.tmp"
[IO.File]::WriteAllText($TemporaryPath, ($Envelope | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
Move-Item -LiteralPath $TemporaryPath -Destination $OutputPath -Force
if (-not $Envelope.success) { exit 1 }
