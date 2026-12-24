# `scripts\` — Phase 1 to Phase 5 PowerShell Automation Scripts

## Purpose

Contains the modular PowerShell scripts that execute the end-to-end packaging pipeline from `C:\Intune-PSADT4-Pipeline`. Each phase runs independently and reads from or updates `config\apps-queue.json`.

## End-to-End Orchestrator

`Invoke-FullPipeline.ps1` calls the five phases in order and accepts `-WingetId` or `-AppFolderName` filters:

```powershell
.\scripts\Invoke-FullPipeline.ps1
.\scripts\Invoke-FullPipeline.ps1 -WingetId 'Git.Git'
.\scripts\Invoke-FullPipeline.ps1 -AppFolderName 'Git-2.55.0.3'
```

It also accepts `-VmName`, `-CheckpointName`, `-SkipVerified`, `-ContinueOnError`, and `-Force`. `-SkipVerified` omits verified apps only when their wrappers remain current. `-ContinueOnError` processes each selected app independently through its eligible phases and reports an error for an incomplete batch. An unsafe or unknown VM state stops the batch; failed apps never proceed to release. For first-time onboarding, run Phase 1 separately and approve versions before invoking the orchestrator.

To defer problem apps, pass an explicit inclusion list such as `-WingetId @('Git.Git','VideoLAN.VLC')`; no exclusion flag is implied by `-SkipVerified`. Do not run Phase 4 while retained tasks or installer activity are uncertain.

## Pipeline Execution Order

Run all commands in an elevated PowerShell prompt from `C:\Intune-PSADT4-Pipeline`:

| Order | Script | Pipeline Phase | What It Does |
| :--- | :--- | :--- | :--- |
| **1** | `Check-WingetApp.ps1` | Phase 1: Onboarding & Check | Queries `winget show --exact --source winget` for the configured architecture, records version status, and captures exact manifest `InstallerSwitches.Silent` and unambiguous `AppsAndFeaturesEntries` detection candidates with source fields. It does not approve or change the app version. |
| **2** | `Get-WingetAppInstaller.ps1` | Phase 2: Download, Hash & Metadata | Requests the exact approved version and architecture, including when a newer version is available, and reuses a matching hash-verified cache unless `-Force` is passed. It safely reads MSI `ProductCode`/`ProductVersion` metadata and creates standard MSI command and detection candidates. It never executes EXE installers to discover switches or uninstall behavior. Missing static inputs are reported as Phase 3 blockers. |
| **3** | `New-PsadtPackage.ps1` | Phase 3: PSADT v4 Wrapping | Verifies the installer hash and source evidence for install, uninstall, and detection before generating a wrapper; technology-name defaults are not accepted. A changed versioned folder archives the superseded wrapper and freshness manifest, verifies the archive copy, and invalidates prior VM/build approval. Current wrappers are skipped without archiving. |
| **4** | `Invoke-LocalVMValidation.ps1` | Phase 4: Local VM Validation | Requires onboarding evidence, restores the configured checkpoint, then runs the prepared install, registry detection, uninstall and cleanup checks as LocalSystem using temporary scheduled tasks. It records actual operation and wrapper-process identities. User-context validation is not supported. Positive `validationTimeoutSeconds` applies to each wrapper (default: 300 seconds); optional `uninstallSettleTimeoutSeconds` is 1–900 (default: 30). |
| **4a** | `Update-QueueVmVerification.ps1` | Legacy helper | Standalone queue-update utility; it is not called by the current validation script. |
| **4b** | `Get-VmInteractiveSession.ps1` | User-session inventory | Lists observed signed-in VM sessions and reference-process token elevation. Selection is display-only, not user-context validation or release evidence. |
| **5** | `New-IntuneWinPackage.ps1` | Phase 5: Intune Packaging | Requires current artifact-bound SYSTEM validation and a current wrapper, then builds `build\<Folder>\<Folder>.intunewin` via `tools\IntuneWinAppUtil.exe`. User-context validation is not yet supported. Existing output is reused only when both the output hash and wrapper-content association match. |

Phase 1's `InstallerTechnology` describes installer metadata only; it is not command evidence. A WinGet silent candidate is trusted only when the exact manifest `InstallerSwitches.Silent` field and its provenance are recorded. MSI commands require a ProductCode extracted from the downloaded MSI and static Windows Installer evidence. EXE command switches must be backed by WinGet manifest fields, vendor documentation, or safely extracted metadata bound to the current installer hash.

Phase 3 rebuilds an existing package that has no `psadt-package.json` freshness manifest; this is expected for a legacy wrapper. Once a valid manifest exists, unchanged inputs and contents are reported as `Skipped/Current` rather than rebuilt. `Failed` means the wrapper was blocked, not that the app passed validation: missing static install arguments, uninstall metadata, or detection evidence must be resolved from authoritative sources before retrying that app. A successful wrapper records static source evidence but is not runtime verification. Phase 5 and Phase 4's `-SkipVerified` both require current artifact-bound SYSTEM validation; older unbound passes need a Phase 4 retest.

Legacy `psadt.uninstallExe`/`uninstallArgs` must agree with a populated `uninstallCommand.commandLine`. Conflicts stop wrapper generation and freshness checks; align the reviewed values and rebuild. A timed-out process may leave guest children running: inspect the VM before retrying and do not terminate or restore it without authorization.

## Supported Script Parameters

### Full Queue Run (Default)
```powershell
.\scripts\Check-WingetApp.ps1
.\scripts\Get-WingetAppInstaller.ps1
.\scripts\New-PsadtPackage.ps1 -ContinueOnError
.\scripts\Invoke-LocalVMValidation.ps1 -VmName 'Win11-IntuneTest' -CheckpointName 'Clean-Baseline' -SkipVerified -ContinueOnError
.\scripts\New-IntuneWinPackage.ps1 -ContinueOnError
```

Confirm the VM and checkpoint before Phase 4: each attempted app restores that checkpoint. Each incomplete Phase 3–5 batch reports errors even when other apps succeed.

### Targeted Single-App & Force Runs
- **Wrap or rebuild one package when needed (`New-PsadtPackage.ps1`):**
  ```powershell
  .\scripts\New-PsadtPackage.ps1 -AppFolderName "<Folder>"
  .\scripts\New-PsadtPackage.ps1 -WingetId "<Publisher.Package>"
  ```
- **Force a package rebuild:**
  ```powershell
  .\scripts\New-PsadtPackage.ps1 -AppFolderName "<Folder>" -Force
  ```
- **Validate one package or force re-validation (`Invoke-LocalVMValidation.ps1`):**
  ```powershell
  .\scripts\Invoke-LocalVMValidation.ps1 -AppFolderName "<Folder>"
  .\scripts\Invoke-LocalVMValidation.ps1 -Force
  ```
- **Build or rebuild `.intunewin` packages (`New-IntuneWinPackage.ps1`):**
  ```powershell
  .\scripts\New-IntuneWinPackage.ps1 -AppFolderName "<Folder>" -Force
  .\scripts\New-IntuneWinPackage.ps1 -WingetId "<Publisher.Package>" -Force
  ```

## Safe Script Maintenance Rules

1. **Always back up first:** Copy any script to `logs\<ScriptName>-<tag>-<timestamp>.ps1.bak` before editing.
2. **Validate PowerShell AST syntax after every edit:**
   ```powershell
   $Err = $null
   [System.Management.Automation.Language.Parser]::ParseFile('.\scripts\<ScriptName>.ps1', [ref]$null, [ref]$Err) | Out-Null
   if ($Err) { throw $Err[0].Message }
   ```
3. **Enforce PSADT v4 cmdlets:** Never introduce legacy PSADT v3 commands (`Execute-Process`, `Execute-MSI`) into `New-PsadtPackage.ps1`.

## Phase 4 Credential Cache

`Invoke-LocalVMValidation.ps1` reads `config\vm-credential.xml` and prompts on first use when that file is missing. `Set-VMCredential.ps1 -UserName '<guest account>' -Update` updates that same cache through an interactive credential prompt. Windows protects the cached credential for the current user.

## Focused Mocked Tests

Run the onboarding and wrapper/download contract tests without changing the live queue or running installers:

```powershell
.\tests\Test-CheckWingetApp.ps1
.\tests\Test-GetWingetAppInstaller.ps1
.\tests\Test-NewPsadtPackage.ps1
.\tests\Test-LocalVmEvidence.ps1
.\tests\Test-BulkValidationAndRelease.ps1
.\tests\Test-InvokeFullPipeline.ps1
.\tests\Test-VmInteractiveSessionInventory.ps1
```