[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$VmName,
    [pscredential]$Credential,
    [Nullable[int]]$SessionId,
    [string]$UserSid
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Select-VmInteractiveSession {
    param([object[]]$Rows, [int]$SessionId, [string]$UserSid)
    $Selected = @($Rows | Where-Object {
        $_.SessionId -eq $SessionId -and $_.UserSid -eq $UserSid -and $_.State -eq 'Active' -and $_.IdentityStatus -eq 'Observed'
    })
    if ($Selected.Count -ne 1) { throw 'The selected active session and SID could not be uniquely observed. Refresh the inventory; nothing was selected.' }
    return $Selected[0]
}

$HasSession = $PSBoundParameters.ContainsKey('SessionId')
$HasSid = $PSBoundParameters.ContainsKey('UserSid')
if ($HasSession -ne $HasSid -or ($HasSession -and ($null -eq $SessionId -or $SessionId -lt 1))) {
    throw 'Selection requires both -SessionId and a valid account -UserSid.'
}
if ($HasSid) {
    try { $null = [Security.Principal.SecurityIdentifier]::new($UserSid) }
    catch [ArgumentException] { throw 'Selection requires both -SessionId and a valid account -UserSid.' }
}
if ($null -eq $Credential) {
    $Cache = Join-Path (Split-Path $PSScriptRoot -Parent) 'config\vm-credential.xml'
    if (-not (Test-Path -LiteralPath $Cache -PathType Leaf)) { throw 'VM credential cache is missing. Supply -Credential or configure it interactively with Set-VMCredential.ps1.' }
    $Credential = Import-Clixml -LiteralPath $Cache -ErrorAction Stop
}
$Worker = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'VmInteractiveSessionInventory.ps1') -Raw -Encoding UTF8
$Native = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'VmSessionNative.cs') -Raw -Encoding UTF8
$Rows = @(Invoke-Command -VMName $VmName -Credential $Credential -ErrorAction Stop -ScriptBlock {
    param($WorkerSource, $NativeSource)
    & ([scriptblock]::Create($WorkerSource)) -NativeSource $NativeSource
} -ArgumentList $Worker, $Native)
if ($HasSession) {
    $Rows = @(Select-VmInteractiveSession -Rows $Rows -SessionId $SessionId -UserSid $UserSid)
}
if ($Rows.Count -eq 0) { Write-Output 'No signed-in sessions were observed.'; return }
$Rows | Select-Object SessionId,Station,State,Account,UserSid,IdentityStatus,ReferenceProcessIds,ReferenceTokenElevation,AccountType,Issue
