$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

$Tokens = $null
$Errors = $null
$Ast = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot '..\scripts\VmSystemValidationWorker.ps1'), [ref]$Tokens, [ref]$Errors)
if ($Errors.Count) { throw 'SYSTEM worker has syntax errors.' }
foreach ($Name in @('Invoke-SystemPackage', 'Test-MsiExecutionActive', 'Get-ActiveInstallerProcesses', 'Format-ActiveInstallerDetails', 'Invoke-SystemValidationStage')) {
    $Function = $Ast.Find({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name }, $true)
    if ($null -eq $Function) { throw "Missing worker function $Name" }
    . ([scriptblock]::Create($Function.Extent.Text))
}

$script:Killed = $false
$script:WaitResult = $true
$script:OwnerSid = 'S-1-5-18'
$WorkerTestRoot = Join-Path ([IO.Path]::GetTempPath()) ('SystemWorkerTests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $WorkerTestRoot | Out-Null
$InputPath = Join-Path $WorkerTestRoot 'input.json'
function Start-Process {
    param($FilePath, $ArgumentList, $WorkingDirectory, [switch]$PassThru)
    $Process = [pscustomobject]@{ Id = 123; HasExited = $false; ExitCode = 0 }
    $Process | Add-Member ScriptMethod WaitForExit { param($Milliseconds) if ($script:WaitResult) { $this.HasExited = $true }; return $script:WaitResult }
    $Process | Add-Member ScriptMethod Refresh { }
    $Process | Add-Member ScriptMethod Kill { $this.HasExited = $true; $script:Killed = $true }
    $Process | Add-Member ScriptMethod Dispose { }
    return $Process
}
function Get-CimInstance { param($ClassName, $Filter) [pscustomobject]@{ ProcessId = 123 } }
function Invoke-CimMethod { param($InputObject, $MethodName) [pscustomobject]@{ ReturnValue = 0; Sid = $script:OwnerSid } }
$Result = Invoke-SystemPackage -StageDir 'C:\fixture' -Entry 'setup.exe' -Mode Install -WaitSeconds 1
Assert-True ($Result.exitCode -eq 0 -and $Result.processSid -eq 'S-1-5-18') 'the launched process SID and exit code are recorded'
$script:OwnerSid = 'S-1-5-21-1'
$Rejected = $false
try { Invoke-SystemPackage -StageDir 'C:\fixture' -Entry 'setup.exe' -Mode Install -WaitSeconds 1 | Out-Null } catch { $Rejected = $true }
Assert-True ($Rejected -and -not $script:Killed -and (Test-Path -LiteralPath (Join-Path $WorkerTestRoot 'uncertain.json'))) 'a process with the wrong owner fails without stopping the process and records the uncertainty'
$script:OwnerSid = 'S-1-5-18'
$script:WaitResult = $false
$script:Killed = $false
$Rejected = $false
try { Invoke-SystemPackage -StageDir 'C:\fixture' -Entry 'setup.exe' -Mode Install -WaitSeconds 1 | Out-Null } catch { $Rejected = $_.Exception.Message -match 'timed out' }
Assert-True ($Rejected -and -not $script:Killed -and ((Get-Content -LiteralPath (Join-Path $WorkerTestRoot 'uncertain.json') -Raw | ConvertFrom-Json).processId -eq 123)) 'a timeout records the process and does not stop it'
Remove-Item -LiteralPath $WorkerTestRoot -Recurse -Force

$AbsentName = 'Local\IntuneValidationTest-' + [guid]::NewGuid().ToString('N')
Assert-True (-not (Test-MsiExecutionActive -MutexName $AbsentName)) 'a missing MSI mutex is not active'
$MutexJob = Start-Job -ArgumentList $AbsentName -ScriptBlock {
    param($Name)
    $Mutex = [Threading.Mutex]::new($true, $Name)
    try { 'ready'; Start-Sleep -Seconds 30 } finally { $Mutex.ReleaseMutex(); $Mutex.Dispose() }
}
try {
    $Deadline = (Get-Date).AddSeconds(15)
    $Ready = $false
    do {
        if (@(Receive-Job $MutexJob) -contains 'ready') { $Ready = $true; break }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $Deadline)
    Assert-True $Ready 'independent mutex fixture started'
    Assert-True (Test-MsiExecutionActive -MutexName $AbsentName) 'a mutex held by another process is active'
} finally {
    Stop-Job $MutexJob -ErrorAction SilentlyContinue
    Remove-Job $MutexJob -Force -ErrorAction SilentlyContinue
}

function Get-CimInstance {
    param($ClassName, $Filter)
    if ($ClassName -eq 'Win32_Service') {
        if ($script:MissingService) { return }
        return [pscustomobject]@{ State='Running'; ProcessId=123 }
    }
    return [pscustomobject]@{ ProcessId=123 }
}
function Get-Process { param($Name) return $script:Processes }
$script:MissingService = $false
$script:Processes = @(
    [pscustomobject]@{ Id=123; ProcessName='msiexec'; Path='C:\Windows\System32\msiexec.exe' }
    [pscustomobject]@{ Id=124; ProcessName='msiexec'; Path='C:\Windows\System32\msiexec.exe' }
    [pscustomobject]@{ Id=125; ProcessName='setup'; Path='C:\Fixture\setup.exe' }
    [pscustomobject]@{ Id=126; ProcessName='notepad'; Path='C:\Windows\notepad.exe' }
    [pscustomobject]@{ Id=127; ProcessName='app'; Path='C:\Fixture\app.exe' }
)
$Active = @(Get-ActiveInstallerProcesses -InstallLocation 'C:\Fixture')
Assert-True ((@($Active.Id) -join ',') -eq '124,125,127') 'ignore only the verified Windows Installer service and unrelated non-installer; retain MSI clients, setup and installed-location processes'
$script:MissingService = $true
$Rejected = $false
try { Get-ActiveInstallerProcesses | Out-Null } catch { $Rejected = $_.Exception.Message -match 'Cannot determine Windows Installer service' }
Assert-True $Rejected 'unknown service identity fails closed'

function Get-SystemIdentity {
    if ($script:WrongIdentity) { throw 'Expected LocalSystem' }
    [pscustomobject]@{ name = 'NT AUTHORITY\SYSTEM'; sid = 'S-1-5-18' }
}
function Invoke-SystemPackage { param($StageDir, $Entry, $Mode, $WaitSeconds) $script:LaunchCount++; [pscustomobject]@{ exitCode = 0; processSid = 'S-1-5-18' } }
function Get-ActiveInstallerProcesses {
    param($InstallLocation)
    if ($null -ne $script:ClearAt -and $script:Clock -ge $script:ClearAt) { return }
    return $script:Active
}
function Test-MsiExecutionActive { return $script:MsiActive }
function Start-Sleep { param($Seconds) }
function Get-Date { $script:Clock = $script:Clock.AddSeconds(10); return $script:Clock }
function Test-Path {
    param($LiteralPath)
    if ($null -ne $script:ClearAt -and $script:Clock -ge $script:ClearAt) { return $false }
    return $script:Present
}
function Get-ItemProperty { param($LiteralPath) [pscustomobject]@{ DisplayVersion = '1.0'; InstallLocation = 'C:\Fixture' } }
$script:Present = $true
$script:WrongIdentity = $false
$script:LaunchCount = 0
$script:Active = @()
$script:MsiActive = $false
$script:ClearAt = $null
$script:Clock = [datetime]'2026-01-01'
$Install = Invoke-SystemValidationStage ([pscustomobject]@{ stageDir = 'C:\fixture'; entry = 'setup.exe'; mode = 'Install'; timeoutSeconds = 1; registryPath = 'fixture'; valueName = 'DisplayVersion' })
Assert-True ($Install.RegPresent -and $Install.DetectedValue -eq '1.0' -and $Install.CommandIdentity.sid -eq 'S-1-5-18' -and $Install.CheckIdentity.sid -eq 'S-1-5-18') 'install and detection report separately verified identities and detection value'
$script:Present = $false
$Uninstall = Invoke-SystemValidationStage ([pscustomobject]@{ stageDir = 'C:\fixture'; entry = 'setup.exe'; mode = 'Uninstall'; timeoutSeconds = 1; registryPath = 'fixture'; installLocation = 'C:\Fixture' })
Assert-True (-not $Uninstall.RegPresentAfterUnin -and $Uninstall.CommandIdentity.sid -eq 'S-1-5-18' -and $Uninstall.CheckIdentity.sid -eq 'S-1-5-18') 'uninstall and cleanup report separately verified identities'
$script:MsiActive = $true
$Rejected = $false
try { Invoke-SystemValidationStage ([pscustomobject]@{ stageDir='C:\fixture'; entry='setup.exe'; mode='Install'; timeoutSeconds=1; registryPath='fixture'; valueName='DisplayVersion' }) | Out-Null } catch { $Rejected = $_.Exception.Message -match 'MSI execution active=True' }
Assert-True $Rejected 'MSI transaction activity blocks detection even when only the service process remains'
$script:MsiActive = $false
$script:Active = @([pscustomobject]@{ ProcessName='setup'; Id=456; Path='C:\Fixture\setup.exe' })
$script:Clock = [datetime]'2026-01-01'
$Rejected = $false
try { Invoke-SystemValidationStage ([pscustomobject]@{ stageDir='C:\fixture'; entry='setup.exe'; mode='Uninstall'; timeoutSeconds=1; registryPath='fixture'; installLocation='C:\Fixture' }) | Out-Null } catch { $Rejected = $_.Exception.Message -match 'setup PID=456 Path=C:\\Fixture\\setup\.exe' }
Assert-True ($Rejected -and $script:Clock -ge [datetime]'2026-01-01T00:00:30' -and $script:Clock -lt [datetime]'2026-01-01T00:01:00') 'default 30-second limit blocks an active installer and reports its identity and path'
$MissingPath = Format-ActiveInstallerDetails -Processes @([pscustomobject]@{ ProcessName='setup'; Id=789 })
Assert-True ($MissingPath -match 'setup PID=789 Path=<unavailable>') 'missing process paths are reported rather than inferred'
$UnreadableProcess = [pscustomobject]@{ ProcessName='setup'; Id=790 }
$UnreadableProcess | Add-Member ScriptProperty Path { throw 'access denied' }
$UnreadablePath = Format-ActiveInstallerDetails -Processes @($UnreadableProcess)
Assert-True ($UnreadablePath -match 'setup PID=790 Path=<unavailable') 'an unreadable path cannot mask the blocking process'
$script:Clock = [datetime]'2026-01-01'
$script:ClearAt = $script:Clock.AddSeconds(200)
$script:Present = $false
$Uninstall = Invoke-SystemValidationStage ([pscustomobject]@{
    stageDir='C:\fixture'; entry='setup.exe'; mode='Uninstall'; timeoutSeconds=1
    uninstallSettleTimeoutSeconds=300; registryPath='fixture'; installLocation='C:\Fixture'
})
Assert-True (-not $Uninstall.RegPresentAfterUnin -and $script:Clock -ge $script:ClearAt) 'configured settle time waits for a delayed installer even when detection is already absent'
$script:Clock = [datetime]'2026-01-01'
$script:ClearAt = $null
$Rejected = $false
try {
    Invoke-SystemValidationStage ([pscustomobject]@{
        stageDir='C:\fixture'; entry='setup.exe'; mode='Uninstall'; timeoutSeconds=1
        uninstallSettleTimeoutSeconds=300; registryPath='fixture'; installLocation='C:\Fixture'
    }) | Out-Null
} catch { $Rejected = $_.Exception.Message -match 'cleanup timeout \(300 seconds\).*setup PID=456' }
Assert-True ($Rejected -and $script:Clock -ge [datetime]'2026-01-01T00:05:00') 'persistent installer activity fails at the configured bound'
$script:Clock = [datetime]'2026-01-01'
$script:Active = @()
$script:MsiActive = $true
$script:Present = $false
$Rejected = $false
try {
    Invoke-SystemValidationStage ([pscustomobject]@{
        stageDir='C:\fixture'; entry='setup.exe'; mode='Uninstall'; timeoutSeconds=1
        uninstallSettleTimeoutSeconds=300; registryPath='fixture'; installLocation='C:\Fixture'
    }) | Out-Null
} catch { $Rejected = $_.Exception.Message -match 'MSI execution active=True' }
Assert-True $Rejected 'extended settle never bypasses an active MSI transaction'
$script:MsiActive = $false
foreach ($Invalid in @($null, 0, -1, 901, '1.5', 'invalid')) {
    $Launches = $script:LaunchCount
    $Rejected = $false
    try { Invoke-SystemValidationStage ([pscustomobject]@{ mode='Uninstall'; uninstallSettleTimeoutSeconds=$Invalid }) | Out-Null } catch { $Rejected = $_.Exception.Message -match 'between 1 and 900' }
    Assert-True ($Rejected -and $script:LaunchCount -eq $Launches) "invalid uninstall settle timeout '$Invalid' is rejected before launch"
}
$script:Active = @()
$Launches = $script:LaunchCount
$script:WrongIdentity = $true
$Rejected = $false
try { Invoke-SystemValidationStage ([pscustomobject]@{ mode = 'Install' }) | Out-Null } catch { $Rejected = $true }
Assert-True ($Rejected -and $script:LaunchCount -eq $Launches) 'a non-SYSTEM worker cannot launch the package'
$Rejected = $false
try { Invoke-SystemValidationStage ([pscustomobject]@{ mode = 'Other' }) | Out-Null } catch { $Rejected = $true }
Assert-True $Rejected 'unknown modes fail before execution'
Write-Output 'PASS: SYSTEM worker checks process ownership, timeout, and distinct stage identities.'
