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
foreach ($Name in @('Assert-SystemStageResult', 'Invoke-SystemVmStage')) {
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
    try { return [pscustomobject]@{ Result = (& $ScriptBlock @ArgumentList); Failure = '' } }
    catch { return [pscustomobject]@{ Result = $null; Failure = $_.Exception.Message } }
}
function Receive-VmValidationJob {
    param($Job, $TimeoutSeconds, $Stage)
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
    $Identity = [pscustomobject]@{ name = 'NT AUTHORITY\SYSTEM'; sid = 'S-1-5-18' }
    $Result = [pscustomobject]@{ CommandIdentity = $Identity; CheckIdentity = $Identity; ProcessSid = 'S-1-5-18' }
    if ($script:Scenario -eq 'wrong-identity') { $Result.ProcessSid = 'S-1-5-21-1' }
    $Envelope = [pscustomobject]@{ success = ($script:Scenario -ne 'worker-error'); error = 'fixture failure'; result = $Result }
    [IO.File]::WriteAllText($ResultPath, ($Envelope | ConvertTo-Json -Depth 10))
}
function Get-ScheduledTask { param($TaskName) [pscustomobject]@{ State = $(if ($script:Scenario -in @('timeout', 'diagnostics-error')) { 'Running' } else { 'Ready' }) } }
function Get-ScheduledTaskInfo {
    param($TaskName)
    if ($script:Scenario -eq 'diagnostics-error') { throw 'fixture scheduler error' }
    [pscustomobject]@{ LastRunTime = [datetime]'2026-01-01T10:00:00'; LastTaskResult = $(if ($script:Scenario -in @('task-error', 'no-result')) { 1 } else { 0 }) }
}
function Unregister-ScheduledTask { param($TaskName, [switch]$Confirm) $script:Calls.Add('Unregister') }
function Stop-ScheduledTask { param($TaskName) $script:Calls.Add('Stop') }
function Start-Sleep { param($Seconds) }
function Get-Date { $script:Clock = $script:Clock.AddMinutes(2); return $script:Clock }

try {
    New-Item -ItemType Directory -Path $TestRoot -Force | Out-Null
    $null = '{"ready":true}' | ConvertFrom-Json
    $null = [pscustomobject]@{ ready = $true } | ConvertTo-Json
    $env:SystemRoot = $TestRoot
    foreach ($Scenario in @('success', 'wrong-identity', 'worker-error', 'task-error', 'timeout', 'no-result', 'diagnostics-error')) {
        $script:Scenario = $Scenario
        $script:Calls.Clear()
        $Failed = $false
        $FailureText = ''
        try {
            $Result = Invoke-SystemVmStage -Session 'fixture' -WorkerScript 'fixture' -TimeoutSeconds 1 -InputData @{ mode = 'Install' }
        } catch { $Failed = $true; $FailureText = $_.Exception.Message }
        Assert-True ($Failed -eq ($Scenario -ne 'success')) "$Scenario yields the expected success or failure: $FailureText"
        $ExpectedCalls = if ($Scenario -in @('timeout', 'diagnostics-error')) { 'Register:S-1-5-18,Start,Stop,Unregister' } else { 'Register:S-1-5-18,Start,Unregister' }
        Assert-True (($script:Calls -join ',') -eq $ExpectedCalls) "$Scenario registers as SYSTEM and removes the task"
        Assert-True ($script:Settings.AllowStartIfOnBatteries -and $script:Settings.DontStopIfGoingOnBatteries -and
            $script:Settings.ExecutionTimeLimit.TotalSeconds -eq 46) "$Scenario allows battery power and retains the scheduled-task time limit"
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
        $Root = Join-Path $TestRoot 'System32\config\systemprofile\AppData\Local\IntunePipelineValidation'
        Assert-True (@(Get-ChildItem -LiteralPath $Root -Force).Count -eq 0) "$Scenario removes only its run directory"
    }
    Write-Output 'PASS: SYSTEM task result, identity, timeout, and cleanup handling.'
} finally {
    $env:SystemRoot = $OriginalSystemRoot
    if (Test-Path -LiteralPath $TestRoot) { Remove-Item -LiteralPath $TestRoot -Recurse -Force }
}
