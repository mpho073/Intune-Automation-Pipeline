$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
$Tokens = $null
$Errors = $null
$Ast = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot '..\scripts\Invoke-LocalVMValidation.ps1'), [ref]$Tokens, [ref]$Errors)
if ($Errors.Count) { throw 'Phase 4 has syntax errors.' }
foreach ($Name in @('Assert-SystemStageResult', 'Get-UninstallSettleTimeoutSeconds', 'Invoke-SystemVmStage')) {
    $Function = $Ast.Find({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name }, $true)
    if ($null -eq $Function) { throw "Missing $Name" }
    . ([scriptblock]::Create($Function.Extent.Text))
}

$TestRoot = Join-Path ([IO.Path]::GetTempPath()) ('SystemStageTests-' + [guid]::NewGuid().ToString('N'))
$OriginalSystemRoot = $env:SystemRoot
$script:Calls = [Collections.Generic.List[string]]::new()
$script:Scenario = 'success'
$script:Clock = [datetime]'2026-01-01'
function Invoke-Command {
    param($Session, [switch]$AsJob, [scriptblock]$ScriptBlock, $ArgumentList)
    $script:GuestLimit = $ArgumentList[2]
    $script:WorkerInput = $ArgumentList[1] | ConvertFrom-Json
    try { return [pscustomobject]@{ Result = (& $ScriptBlock @ArgumentList); Failure = '' } }
    catch { return [pscustomobject]@{ Result = $null; Failure = $_.Exception.Message } }
}
function Receive-VmValidationJob {
    param($Job, $TimeoutSeconds, $Stage)
    $script:HostLimit = $TimeoutSeconds
    if ($Job.Failure) { throw $Job.Failure }
    return $Job.Result
}
function Set-Acl { param($LiteralPath, $AclObject) }
function New-ScheduledTaskAction { param($Execute, $Argument) [pscustomobject]@{ Argument = $Argument } }
function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) [pscustomobject]@{ UserId = $UserId } }
function New-ScheduledTaskSettingsSet {
    param($ExecutionTimeLimit, [switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries)
    [pscustomobject]@{
        ExecutionTimeLimit = $ExecutionTimeLimit
        AllowStartIfOnBatteries = $AllowStartIfOnBatteries.IsPresent
        DontStopIfGoingOnBatteries = $DontStopIfGoingOnBatteries.IsPresent
    }
}
function Register-ScheduledTask { param($TaskName, $Action, $Principal, $Settings) $script:Calls.Add("Register:$($Principal.UserId)"); $script:Action = $Action; $script:Settings = $Settings }
function Start-ScheduledTask {
    param($TaskName)
    $script:Calls.Add('Start')
    if ($script:Scenario -in @('timeout', 'no-result', 'diagnostics-error')) { return }
    if ($script:Action.Argument -notmatch '-InputPath "([^"]+)"') { throw 'Input path missing from scheduled task action.' }
    $ResultPath = Join-Path (Split-Path $Matches[1]) 'result.json'
    if ($script:Scenario -eq 'uncertain') {
        [IO.File]::WriteAllText((Join-Path (Split-Path $Matches[1]) 'uncertain.json'), '{"error":"Install timed out","processId":123}')
        return
    }
    $Identity = [pscustomobject]@{ name = 'NT AUTHORITY\SYSTEM'; sid = 'S-1-5-18' }
    $Result = [pscustomobject]@{ CommandIdentity = $Identity; CheckIdentity = $Identity; ProcessSid = 'S-1-5-18' }
    if ($script:Scenario -eq 'wrong-identity') { $Result.ProcessSid = 'S-1-5-21-1' }
    $Envelope = [pscustomobject]@{ success = ($script:Scenario -ne 'worker-error'); error = 'fixture failure'; result = $Result }
    [IO.File]::WriteAllText($ResultPath, ($Envelope | ConvertTo-Json -Depth 10))
}
function Get-ScheduledTask { param($TaskName) [pscustomobject]@{ State = $(if ($script:Scenario -in @('timeout', 'diagnostics-error', 'uncertain')) { 'Running' } else { 'Ready' }) } }
function Get-ScheduledTaskInfo {
    param($TaskName)
    if ($script:Scenario -eq 'diagnostics-error') { throw 'fixture scheduler error' }
    [pscustomobject]@{ LastRunTime = [datetime]'2026-01-01T10:00:00'; LastTaskResult = $(if ($script:Scenario -in @('task-error', 'no-result')) { 1 } else { 0 }) }
}
function Unregister-ScheduledTask { param($TaskName, [switch]$Confirm) $script:Calls.Add('Unregister') }
function Stop-ScheduledTask { param($TaskName) $script:Calls.Add('Stop') }
function Start-Sleep { param($Seconds) }
function Get-Date { $script:Clock = $script:Clock.AddSeconds(10); return $script:Clock }

try {
    New-Item -ItemType Directory -Path $TestRoot -Force | Out-Null
    $null = '{"ready":true}' | ConvertFrom-Json
    $null = [pscustomobject]@{ ready = $true } | ConvertTo-Json
    $env:SystemRoot = $TestRoot
    Assert-True ((Get-UninstallSettleTimeoutSeconds -App ([pscustomobject]@{})) -eq 30) 'the default uninstall settle timeout remains 30 seconds'
    foreach ($Valid in @(1, 300, 900)) {
        Assert-True ((Get-UninstallSettleTimeoutSeconds -App ([pscustomobject]@{ uninstallSettleTimeoutSeconds=$Valid })) -eq $Valid) "valid settle timeout $Valid is accepted"
    }
    foreach ($Invalid in @($null, 0, -1, 901, '1.5', 'invalid')) {
        $Rejected = $false
        try { Get-UninstallSettleTimeoutSeconds -App ([pscustomobject]@{ uninstallSettleTimeoutSeconds=$Invalid }) | Out-Null } catch { $Rejected = $_.Exception.Message -match 'between 1 and 900' }
        Assert-True $Rejected "invalid per-app settle timeout '$Invalid' fails before validation"
    }
    foreach ($Scenario in @('success', 'wrong-identity', 'worker-error', 'task-error', 'timeout', 'no-result', 'diagnostics-error', 'uncertain')) {
        $script:Scenario = $Scenario
        $script:Calls.Clear()
        $Failed = $false
        $FailureText = ''
        $Root = Join-Path $TestRoot 'System32\config\systemprofile\AppData\Local\IntunePipelineValidation'
        $Before = if (Test-Path -LiteralPath $Root) { @(Get-ChildItem -LiteralPath $Root -Force).Count } else { 0 }
        try {
            $Result = Invoke-SystemVmStage -Session 'fixture' -WorkerScript 'fixture' -TimeoutSeconds 1 -InputData @{ mode = 'Install' }
        } catch { $Failed = $true; $FailureText = $_.Exception.Message }
        Assert-True ($Failed -eq ($Scenario -ne 'success')) "$Scenario yields the expected success or failure: $FailureText"
        $ExpectedCalls = if ($Scenario -eq 'success') { 'Register:S-1-5-18,Start,Unregister' } else { 'Register:S-1-5-18,Start' }
        Assert-True (($script:Calls -join ',') -eq $ExpectedCalls) "$Scenario never stops a task and only cleans up a verified success"
        Assert-True ($script:Settings.AllowStartIfOnBatteries -and $script:Settings.DontStopIfGoingOnBatteries -and
            $script:Settings.ExecutionTimeLimit.TotalSeconds -eq 0) "$Scenario allows battery power without an automatic task kill"
        if ($Scenario -eq 'timeout') {
            Assert-True ($FailureText -match 'child processes may remain' -and $FailureText -match 'resultFileExists=False' -and
                $FailureText -match 'taskState=Running' -and $FailureText -match 'lastTaskResult=0' -and
                $FailureText -match 'lastRunTime=2026-01-01T10:00:00') 'running timeout retains scheduler diagnostics'
        }
        if ($Scenario -eq 'no-result') {
            Assert-True ($FailureText -match 'resultFileExists=False' -and $FailureText -match 'taskState=Ready' -and
                $FailureText -match 'lastTaskResult=1') 'completed task without result reports its scheduler failure'
        }
        if ($Scenario -eq 'diagnostics-error') {
            Assert-True ($FailureText -match 'child processes may remain' -and $FailureText -match 'scheduler diagnostics unavailable: fixture scheduler error') 'diagnostic failure does not hide the timeout warning'
        }
        if ($Scenario -eq 'uncertain') {
            Assert-True ($FailureText -match 'Install timed out' -and $FailureText -match 'processId=123' -and
                $FailureText -match 'task and process were not stopped') 'active-process notice is surfaced without stopping it'
        }
        $ExpectedCount = $Before + $(if ($Scenario -eq 'success') { 0 } else { 1 })
        Assert-True (@(Get-ChildItem -LiteralPath $Root -Force).Count -eq $ExpectedCount) "$Scenario preserves uncertain evidence and removes only a successful run directory"
    }
    $script:Scenario = 'success'
    $script:Calls.Clear()
    $null = Invoke-SystemVmStage -Session 'fixture' -WorkerScript 'fixture' -TimeoutSeconds 300 -InputData @{ mode='Uninstall' }
    Assert-True ($script:WorkerInput.uninstallSettleTimeoutSeconds -eq 30 -and $script:GuestLimit -eq 345 -and $script:HostLimit -eq 390) 'default uninstall retains the original guest and host budgets'
    $null = Invoke-SystemVmStage -Session 'fixture' -WorkerScript 'fixture' -TimeoutSeconds 300 -UninstallSettleTimeoutSeconds 300 -InputData @{ mode='Uninstall' }
    Assert-True ($script:WorkerInput.uninstallSettleTimeoutSeconds -eq 300 -and $script:GuestLimit -eq 615 -and $script:HostLimit -eq 660) 'extended settle time reaches the worker and both enclosing deadlines'
    $script:Scenario = 'worker-error'
    $script:Calls.Clear()
    $Rejected = $false
    try { Invoke-SystemVmStage -Session 'fixture' -WorkerScript 'fixture' -TimeoutSeconds 300 -UninstallSettleTimeoutSeconds 300 -InputData @{ mode='Uninstall' } | Out-Null } catch { $Rejected = $true }
    Assert-True ($Rejected -and (($script:Calls -join ',') -eq 'Register:S-1-5-18,Start')) 'extended-settle failure retains the scheduled task and staging'
    Write-Output 'PASS: SYSTEM task result, identity, timeout, and cleanup handling.'
} finally {
    $env:SystemRoot = $OriginalSystemRoot
    if (Test-Path -LiteralPath $TestRoot) { Remove-Item -LiteralPath $TestRoot -Recurse -Force }
}
