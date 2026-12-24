$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

$Scripts = Join-Path $PSScriptRoot '..\scripts'
$NativeSource = Get-Content -LiteralPath (Join-Path $Scripts 'VmSessionNative.cs') -Raw
Add-Type -TypeDefinition $NativeSource -ErrorAction Stop
$Token = [IntunePipeline.VmSessionNative]::GetProcessToken($PID)
$Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
Assert-True ($Token.Sid -eq $Identity.User.Value -and
    $Token.SessionId -eq [Diagnostics.Process]::GetCurrentProcess().SessionId -and
    $Token.Elevated -is [bool]) 'native token query reads the actual current process SID, session and elevation'
$Sessions = @([IntunePipeline.VmSessionNative]::GetSessions())
Assert-True ($Sessions.Count -gt 0) 'native session enumeration returns structured sessions'

foreach ($Item in @(
    @{ File='VmInteractiveSessionInventory.ps1'; Function='Get-InventoryRows' },
    @{ File='Get-VmInteractiveSession.ps1'; Function='Select-VmInteractiveSession' }
)) {
    $Tokens = $null; $Errors = $null
    $Ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $Scripts $Item.File), [ref]$Tokens, [ref]$Errors)
    if ($Errors.Count) { throw "$($Item.File) has syntax errors." }
    $Name = $Item.Function
    $Function = $Ast.Find({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name }, $true)
    if ($null -eq $Function) { throw "Missing $Name." }
    . ([scriptblock]::Create($Function.Extent.Text))
}

$Account = $Identity.Name -split '\\', 2
if ($Account.Count -ne 2) { throw 'Current test identity has no account domain.' }
$Session = [pscustomobject]@{ SessionId=$Token.SessionId; Station='fixture'; State=0; Domain=$Account[0]; User=$Account[1] }
$script:Creation = [datetime]'2026-01-01'
$script:CimCalls = 0
$script:Race = $false
function Get-CimInstance {
    param($ClassName, $Filter)
    $script:CimCalls++
    $Created = if ($script:Race -and $script:CimCalls -gt 1) { $script:Creation.AddSeconds(1) } else { $script:Creation }
    [pscustomobject]@{ CreationDate=$Created }
}
$Process = [pscustomobject]@{ Name='explorer.exe'; SessionId=$Token.SessionId; ProcessId=$PID; CreationDate=$script:Creation }
$Row = @(Get-InventoryRows -Sessions @($Session) -Processes @($Process) -NativeType ([IntunePipeline.VmSessionNative]))
Assert-True ($Row.Count -eq 1 -and $Row[0].UserSid -eq $Token.Sid -and $Row[0].IdentityStatus -eq 'Observed' -and
    $Row[0].ReferenceTokenElevation -eq $(if ($Token.Elevated) { 'Elevated' } else { 'Not elevated' }) -and
    $Row[0].AccountType -eq 'Unknown') 'session identity and reference-token elevation are observed without inferring account type'
$script:CimCalls = 0
$script:Race = $true
$Raced = @(Get-InventoryRows -Sessions @($Session) -Processes @($Process) -NativeType ([IntunePipeline.VmSessionNative]))[0]
Assert-True ($Raced.IdentityStatus -eq 'Unconfirmed' -and $Raced.ReferenceTokenElevation -eq 'Unknown' -and $Raced.Issue -match 'changed') 'process replacement makes the reference token unconfirmed'
$NoShell = @(Get-InventoryRows -Sessions @($Session) -Processes @() -NativeType ([IntunePipeline.VmSessionNative]))[0]
Assert-True ($NoShell.IdentityStatus -eq 'Unconfirmed' -and $NoShell.ReferenceTokenElevation -eq 'Unknown' -and $NoShell.Issue -match 'No explorer') 'a session without a reference process is not presumed verified'
$script:CimCalls = 0
$script:Race = $false
$OtherAccount = [pscustomobject]@{ SessionId=$Token.SessionId; Station='fixture'; State=0; Domain='NT AUTHORITY'; User='LOCAL SERVICE' }
if ($Token.Sid -eq 'S-1-5-19') { $OtherAccount.User = 'SYSTEM' }
$Mismatch = @(Get-InventoryRows -Sessions @($OtherAccount) -Processes @($Process) -NativeType ([IntunePipeline.VmSessionNative]))[0]
Assert-True ($Mismatch.IdentityStatus -eq 'Unconfirmed' -and $Mismatch.ReferenceTokenElevation -eq 'Unknown' -and $Mismatch.Issue -match 'does not match') 'a reference token for a different SID is not trusted'
$Selected = Select-VmInteractiveSession -Rows $Row -SessionId $Token.SessionId -UserSid $Token.Sid
Assert-True ($Selected.UserSid -eq $Token.Sid) 'an explicit matching observed active session may be selected'
foreach ($Bad in @(
    [pscustomobject]@{ SessionId=8; UserSid='S-1-5-21-1-2-3-1001'; State='Disconnected'; IdentityStatus='Observed' },
    [pscustomobject]@{ SessionId=8; UserSid='S-1-5-21-1-2-3-1001'; State='Active'; IdentityStatus='Unconfirmed' }
)) {
    $Rejected = $false
    try { Select-VmInteractiveSession -Rows @($Bad) -SessionId 8 -UserSid $Bad.UserSid | Out-Null } catch { $Rejected = $true }
    Assert-True $Rejected 'disconnected or unconfirmed sessions cannot be selected'
}
$Rejected = $false
try { Select-VmInteractiveSession -Rows @($Row[0],$Row[0]) -SessionId $Token.SessionId -UserSid $Token.Sid | Out-Null } catch { $Rejected = $true }
Assert-True $Rejected 'ambiguous session identity cannot be selected'
$Rejected = $false
try { Select-VmInteractiveSession -Rows $Row -SessionId ($Token.SessionId + 1) -UserSid $Token.Sid | Out-Null } catch { $Rejected = $true }
Assert-True $Rejected 'a mismatched session ID cannot be selected'
$Rejected = $false
try { Select-VmInteractiveSession -Rows $Row -SessionId $Token.SessionId -UserSid 'S-1-5-18' | Out-Null } catch { $Rejected = $Token.Sid -ne 'S-1-5-18' }
if ($Token.Sid -ne 'S-1-5-18') { Assert-True $Rejected 'a mismatched SID cannot be selected' }

$global:FixtureCalls = 0
$global:FixtureRows = @([pscustomobject]@{
    SessionId=7; Station='fixture'; State='Active'; Account='fixture\user'; UserSid='S-1-5-21-1-2-3-1001'
    IdentityStatus='Observed'; ReferenceProcessIds='123'; ReferenceTokenElevation='Not elevated'; AccountType='Unknown'; Issue=''
})
function Invoke-Command {
    param($VMName, $Credential, $ScriptBlock, $ArgumentList)
    $global:FixtureCalls++
    return $global:FixtureRows
}
$Credential = [pscredential]::new('fixture', [Security.SecureString]::new())
$Launcher = Join-Path $Scripts 'Get-VmInteractiveSession.ps1'
$Inventory = @(& $Launcher -VmName 'fixture' -Credential $Credential)
Assert-True ($Inventory.Count -eq 1 -and $Inventory[0].SessionId -eq 7) 'inventory is returned without automatically selecting or recording a session'
$Selection = @(& $Launcher -VmName 'fixture' -Credential $Credential -SessionId 7 -UserSid 'S-1-5-21-1-2-3-1001')
Assert-True ($Selection.Count -eq 1 -and $Selection[0].UserSid -eq 'S-1-5-21-1-2-3-1001') 'launcher accepts explicit matching session and SID for display'
$CallsBefore = $global:FixtureCalls
$Rejected = $false
try { & $Launcher -VmName 'fixture' -Credential $Credential -SessionId 7 | Out-Null } catch { $Rejected = $true }
Assert-True ($Rejected -and $global:FixtureCalls -eq $CallsBefore) 'a partial selection fails before contacting the VM'
$Rejected = $false
try { & $Launcher -VmName 'fixture' -Credential $Credential -SessionId 7 -UserSid 'not-a-sid' | Out-Null } catch { $Rejected = $true }
Assert-True ($Rejected -and $global:FixtureCalls -eq $CallsBefore) 'an invalid SID fails before contacting the VM'
Write-Output 'PASS: session inventory reports observed tokens and fails closed on uncertain selection.'
