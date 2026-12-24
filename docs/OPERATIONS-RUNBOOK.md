# Operations Runbook: Onboarding, Execution & Intune Upload

## 0. Clean Setup Prerequisites

Before running a new copy of the project:

1. Use a Windows 11 Pro/Enterprise host with Hyper-V enabled, PowerShell 5.1 or 7+, and WinGet installed. Run PowerShell elevated for Hyper-V operations, then run `winget source update`.
2. Keep the project at `C:\Intune-PSADT4-Pipeline`, the default path used by the helper scripts.
3. Configure a local Hyper-V VM with a clean checkpoint and a guest account that supports PowerShell Direct. `Win11-IntuneTest` and `Clean-Baseline` are defaults; pass `-VmName`, `-CheckpointName`, and where needed `-CheckpointId` to select the intended lab. Phase 4 prompts for credentials if `config\vm-credential.xml` is absent, then caches them using Windows-protected credential serialization for the current user. The cache must be created separately for each Windows user and never published.
4. Ensure `templates\PSADT4-Base\` is present. `tools\IntuneWinAppUtil.exe` is required for Phase 5, but `.gitignore` excludes `tools\*.exe`; obtain it from Microsoft's [Win32 Content Prep Tool repository](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool) and place it in `tools\`.
5. Copy `config\apps-queue.example.json` to `config\apps-queue.json` and edit the example entry. The local queue and credentials are not published. From the project root, run `.\scripts\Check-WingetApp.ps1`. Approve a version for any `ApprovalRequired` app and rerun Phase 1. `UpdateAvailable` is informational; the previously approved version can still be used.

## 1. Standard Application Onboarding Workflow

Follow the complete [application onboarding guide](APP-ONBOARDING.md) whenever adding an application. The steps below are the existing WinGet queue workflow; vendor-source onboarding is not currently integrated into these phases.

### Step 1: Find the Exact WinGet Package ID
```powershell
winget search "<Application Name>" --source winget
```

### Step 2: Back Up `config\apps-queue.json` and Append the New Application
Replace `<Publisher.Package>` and process names (without `.exe`) with your target application's values. **Never delete or overwrite existing entries.**

```powershell
$ErrorActionPreference = 'Stop'
$Root       = 'C:\Intune-PSADT4-Pipeline'
Set-Location -LiteralPath $Root

$Stamp      = Get-Date -Format 'yyyyMMdd-HHmmss'
$QueuePath  = Join-Path -Path $Root -ChildPath 'config\apps-queue.json'
$BackupPath = Join-Path -Path $Root -ChildPath "logs\apps-queue-pre-add-$Stamp.json.bak"
if (Test-Path -LiteralPath $BackupPath) { throw "Backup already exists: $BackupPath" }
Copy-Item -LiteralPath $QueuePath -Destination $BackupPath

$NewWingetId = '<Publisher.Package>'
$CloseProcs  = @('<process1>', '<process2>')

$Queue = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json
if (-not ($Queue.apps | Where-Object { $_.wingetId -eq $NewWingetId })) {
    $Queue.apps = @($Queue.apps) + @(
        [PSCustomObject]@{
            wingetId = $NewWingetId
            psadt    = [PSCustomObject]@{
                templateVersion = '4.1.8'
                closeProcesses  = $CloseProcs
            }
        }
    )
    $Queue.updatedAt = (Get-Date -Format 'yyyy-MM-dd')
    $Queue | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $QueuePath -Encoding UTF8
    Write-Output "[OK] Added $NewWingetId to config\apps-queue.json."
} else {
    Write-Output "[INFO] $NewWingetId already exists in config\apps-queue.json."
}
```

### Step 3: Approve the Discovered Version

Run Phase 1 and inspect each app's `discovery.status`. `ApprovalRequired` needs an explicitly approved `version` in `config\apps-queue.json`. `UpdateAvailable` is informational: Phase 2 can continue with the already approved version; approve a newer version separately if desired. Rerun Phase 1 after changing an approval. Numeric versions that differ only by trailing zero components are equivalent in Phase 4. For a vendor-specific registry version that is not numerically equivalent, add an evidence-backed `detection.versionMapping` with the exact approved version, registry version, and source; see the [versioning contract](PROJECT-SPECIFICATION.md#3-cumulative-queue-schema-contract-configapps-queuejson). Changing installer content invalidates that mapping.

### Step 4: Run Phases 1 to 5 in Order (Bulk Mode or Individual Mode)

Phase 1 reports `CandidateEvidenceReady` or `EvidenceNeeded`, with static candidate confidence and missing fields. Phase 2 verifies the manifest hash and installer architecture/scope, safely reads MSI ProductCode/ProductVersion, and creates command/detection candidates; it never executes an installer to discover commands. Before Phase 3, every install, uninstall, and detection field needs a source, exact field/value, `staticVerified: true`, `evidenceStatus: "candidate"`, confidence of at least `0.70`, and a confidence rationale. Installer-derived evidence must match the current installer SHA-256. Review `discovery.sourceResearch.missingFields` and the per-app Phase 1 report; do not defer missing onboarding data to Phase 4.

The discovery console includes full details for apps with findings and groups all selected apps into discovery, preparation, detection/validation, and packaging tables. Use `-ShowAllDetails` for every app; the complete CSV always contains all rows and fields. `sourceResearch` describes candidate research, not active configuration. `ActiveCandidateBound` requires active registry values to match candidate evidence; `DiscoveryCandidateOnly` and `UnboundEvidenceOnly` do not. `InputsPresent-ReviewEvidence` is only a presence check, not validation of command bindings, artifact hashes, or release eligibility. `HistoricalPass-Unconfirmed` means a section has a recorded pass while the overall VM flag is false; it is not current approval. Recorded paths and verification flags are not independently checked by Phase 1. Failed discovery is reported separately from version approval, with previously recorded research clearly identified as potentially stale.

Immediately after the totals, the version review table shows each changed app's approved and available version. Only a change of version needs approval; the approved version can continue when other safeguards pass. Numeric comparisons identify newer, older or numerically equivalent versions; nonnumeric versions are labeled `Order unknown`. Apps with no approved version and discovery or approved-source failures appear separately and retain their existing gates.

The manual-status table and boxed supplied-detection details follow, then full details, the per-app operator checklist and grouped summary tables. Detection tiles show the supplied location, type, value name and search command separately from the active pipeline rule. The checklist names queue properties, active values, candidate values and sources, version choices, and installer-selection or scope conflicts. Long cells continue on subsequent lines. Review candidate sources and supply missing information without using a VM to discover it. Phase 2 normally produces installer artifact paths, hashes and supported MSI metadata; later phases produce package paths. Empty generated fields alone are not requests for manual input. The separate `operator-checklist-*.csv` retains the full checklist. VM validation and release safeguards remain unchanged.

A `userReportedTest` can record a user-approved manual-test baseline separately from the pipeline's VM evidence. It is not proof of a particular installer hash unless supplied and checked, and does not set `vmVerified`. User-confirmed detection values are recorded as manual-test evidence, not independent pipeline verification.

User-approved commands and detections are reusable templates, including when a release changes or the tested release is unknown. `ReusableTemplate` and the operator checklist retain their exact user-supplied values and historic tested release. `TemplateAvailable-IdentityReview` does not mean another manual test is automatically required; it means the previous test is not proof of the new artifact. Review version-specific executable names, MSI ProductCodes, registry values and detection paths against the selected artifact before using them. Templates are not silently substituted into active deployment commands, and do not bypass approval, integrity, static qualification or VM/release gates. `userApprovedTemplate` stores user-supplied templates separately where the tested version or artifact identity is unresolved.

Supplied detection may be a registry location, search, file or directory; Phase 1 preserves its type and does not infer a comparison operator or observed value from a path. A supplied location is not missing detection information. For the pipeline's current version-specific registry rule, a value name, expected version and qualified evidence are still required; an explicitly supplied presence rule does not itself need an expected value but is not supported by the current pipeline. Files, directories and broad registry searches are also unsupported as deployable rules. Presence alone does not establish a version. Phase 2 may derive candidate metadata from a hash-verified MSI, but it does not prove which alternative package was manually tested.

The detection/validation section displays manual, reusable-template and pipeline VM tables separately. `ManualInstall`, `ManualUninstall`, and `ManualDetection` show `ManualApproved` only when the approved manual baseline matches the current version and corresponding command or detection values. `ManualApproved-ValueNeeded` records a matching user-tested detection selection while the observed registry value needed for a deployable rule remains unspecified. `ReviewRequired` identifies incomplete or changed values; `TemplateAvailable-IdentityReview` retains a historical test as a reusable template rather than claiming the new version was tested. Neither indicates a test failure. A renamed installer can match through recorded artifact/manifest metadata, but Phase 1 does not recheck its bytes. `PipelineVmInstall`, `PipelineVmUninstall`, and `PipelineVmDetection` show recorded pipeline VM status independently. `PipelineStatic` findings identify outstanding static-evidence qualification, not an absence of the user's manual test.

`Approved-Recorded` means a user explicitly approved the reusable command/detection input; it does not claim that the current artifact was tested or independently verified. Suffixes `Placeholder`, `IdentityReview`, `ValueNeeded`, `VersionUnknown`, `PipelineUnsupported`, and `ScopeReview` qualify that status. `TemplateApproved-Review` and `TemplateRecorded` continue to distinguish earlier test-reported templates and user-supplied inputs that were not explicitly approved. Blank registry comparator inputs are distinguished from a supplied key and are not inferred from stale candidates. The `Template*` and `SuppliedDetection*` CSV fields preserve exact inputs, provenance, limitations and identity notes. Queue-approved version is not changed unless explicitly approved through the separate version gate.

The manual-input console table uses plain-English statuses followed by a per-app action table. Long action text wraps at word boundaries; full original status strings remain unchanged in the discovery CSV.

Manual templates and active rules are separate: an earlier placeholder, file path or version hint does not replace the current artifact-bound registry detection or approve a version change. Phase 3/4 currently require registry detection; inspect the actual app entry and evidence before running.

A manual `reg query` search is recorded as `registry-search`, including its root, pattern and exact command, not as a concrete registry key. The command can match key names or registry data; it does not necessarily restrict its search to `DisplayName`. It is not a deployable detection rule. The pipeline requires a concrete, source-qualified detection rule and independently verified artifacts before packaging and release. Historical MSI ProductCode evidence is not proof that another installer has the same ProductCode or hash.

File existence alone does not establish a version. A manually tested installer must be matched by its exact manifest filename and deployment scope. After Phase 2 verifies downloaded bytes against the selected manifest hash, it can use the downloaded filename with the approved install arguments while retaining the original tested command. Manual evidence does not satisfy the existing static-evidence or VM/release gates.

`ApprovedManifestUnavailable` means WinGet returned a latest version, but the exact approved-version manifest URL returned HTTP 404. The approved version is not changed and previous discovery metadata is preserved but may be stale; provide a valid supported source or explicitly approve another version. `DiscoveryFailed` indicates a failed WinGet lookup or another discovery error; the status is saved and Phase 1 still fails. Neither state authorizes a downgrade or reuse of stale discovery. In the full pipeline, Phase 2 skips affected apps and continues eligible downloads; it reports every failed or blocked app and fails overall, so Phase 3 and later do not start.

Phase 2 isolates download and verification failures per app and continues processing the remaining selections by default. It saves successful apps independently, prints a failure summary and ends unsuccessfully if any app fails, is skipped or is not in the queue. A full-pipeline run consequently cannot proceed to wrapping or release after a partial Phase 2. Legacy installer selections are refreshed with the corrected manifest parser before use; matching an approved installer filename does not prove that the current artifact was tested.

The Phase 2 download and integrity table lists each app, approved version, selected installer architecture and outcome, followed by issues and next actions. An x64 target prefers an x64 installer and can fall back to a compatible x86 installer; an approved filename that conflicts with the preferred architecture or exact-version manifest requires review. A user-scope installer cannot satisfy a system-scope deployment. The existing `folderName` identifies the download and package folders, commonly with an app-and-version name such as `Dell-Display-and-Peripheral-Manager-2.2.2.8`; it is not automatically renamed merely for display.

Execute from `C:\Intune-PSADT4-Pipeline` in an elevated PowerShell prompt using either **Option A (Bulk Mode)** or **Option B (Individual Mode)**:

After all desired versions are approved, the pipeline can also be run end to end with:

```powershell
.\scripts\Invoke-FullPipeline.ps1
# For one app:
.\scripts\Invoke-FullPipeline.ps1 -WingetId '<Publisher.Package>'
```

By default the orchestrator invokes Phases 1–5 in order and stops at the first phase error. With `-ContinueOnError`, it runs each selected app independently through eligible phases, stops that app at its first failed phase, and reports an error for an incomplete batch. An unsafe or unknown VM state stops the batch. Phase 4 restores the configured checkpoint and installs/uninstalls applications; explicitly confirm the VM and checkpoint before running it.

#### Option A: Bulk Mode (Process All Queued Applications)
```powershell
Set-Location -LiteralPath 'C:\Intune-PSADT4-Pipeline'

# Phase 1: Reconfirm approved WinGet metadata before downloading
.\scripts\Check-WingetApp.ps1

# Phase 2: Download the approved WinGet version and compute SHA-256 hashes
.\scripts\Get-WingetAppInstaller.ps1

# Phase 3: Wrap installers into PSADT v4 packages for all apps
.\scripts\New-PsadtPackage.ps1 -ContinueOnError

# Phase 4: Validate install, registry detection, and uninstall on Win11-IntuneTest
.\scripts\Invoke-LocalVMValidation.ps1 -VmName 'Win11-IntuneTest' -CheckpointName 'Clean-Baseline' -SkipVerified -ContinueOnError

# Phase 5: Build .intunewin packages and display Intune Win32 settings
.\scripts\New-IntuneWinPackage.ps1 -ContinueOnError
```

#### Option B: Individual Mode (Process a Single Application)
```powershell
Set-Location -LiteralPath 'C:\Intune-PSADT4-Pipeline'

# Phase 1: Reconfirm approved WinGet metadata before downloading
.\scripts\Check-WingetApp.ps1 -WingetId "<Publisher.Package>"

# Phase 2: Download installer and compute SHA-256 hash for one app
.\scripts\Get-WingetAppInstaller.ps1 -WingetId "<Publisher.Package>"
# Alternative: .\scripts\Get-WingetAppInstaller.ps1 -AppFolderName "<Folder>"

# Phase 3: Wrap installer into PSADT v4 package for one app
.\scripts\New-PsadtPackage.ps1 -AppFolderName "<Folder>"

# Phase 4: Validate install, registry detection, and uninstall on Win11-IntuneTest for one app
.\scripts\Invoke-LocalVMValidation.ps1 -AppFolderName "<Folder>"

# Phase 5: Build .intunewin package and display Intune Win32 settings for one app
.\scripts\New-IntuneWinPackage.ps1 -AppFolderName "<Folder>"
```

Run these commands separately and review each summary before proceeding. Phases 3–5 accept `-ContinueOnError`: eligible apps continue, blocked/failed apps are reported, and the phase still ends with an error when the batch is incomplete. Phase 3 without this switch retains its all-target preflight. For end-to-end per-app isolation use `.\scripts\Invoke-FullPipeline.ps1 -ContinueOnError -VmName '<VM>' -CheckpointName '<checkpoint>'`; a failed app does not advance, while other eligible apps can continue. VM uncertainty stops all further apps. Phase 2 continues past individual selection, download, integrity and storage failures, then fails the batch if any app was not successfully processed. Do not run overlapping pipeline commands against the same queue.

To defer an app without changing its queue entry, pass an explicit inclusion list to each phase, for example `-WingetId @('Git.Git','VideoLAN.VLC')`. Unfiltered bulk commands include every queued app, including deferred apps. `-SkipVerified` skips only current evidence-bound passes; it is not an exclusion list. The individual app's release gate and global unsafe-VM stop remain in effect.

For Phase 4, `-WingetId "<Publisher.Package>"` selects one app; `-SkipVerified` skips only apps with current artifact-bound SYSTEM evidence accepted by Phase 5. Older administrator-account passes and SYSTEM passes without package-hash binding are not skipped. Every attempted validation restores the configured checkpoint. If several checkpoints share the name, Phase 4 changes nothing and lists their full IDs; rerun with `-CheckpointId <ID>`. Phase 4 does not power off the VM by default. Restoring over a running VM can make Hyper-V save its memory and time out (`0x800705B4`), so shut the VM down first or pass `-AllowVmPowerOff` for that run. **That switch immediately discards unsaved guest work**, and in a multi-app run it applies before each app's restore. Use `-Force` only when intentionally rebuilding.

After copying, Phase 4 removes the internet mark (`Zone.Identifier`) from the guest copy only. Without this, `Start-Process` can hang on an invisible security prompt when the project came from a downloaded archive.

Phase 4 uses temporary LocalSystem scheduled tasks for install/detection and uninstall/cleanup; the PowerShell Direct account controls the tasks but does not execute those tests. The worker verifies its SID at each operation and the wrapper process owner. Phase 4 checks the complete package hash (including the manifest) on the host and guest before install, after install and after uninstall, and records the checks in `systemValidation`. Phase 5 requires that current binding, successful operation results and SYSTEM identities; a `vmVerified` flag or earlier unbound SYSTEM pass alone is not sufficient. User-context deployments remain blocked: a real user-session validator and corresponding evidence are not yet implemented.

When it is safe to connect to the guest, `.\scripts\Get-VmInteractiveSession.ps1 -VmName '<VM>'` inventories signed-in sessions. It shows the account, SID, session state, and elevation of any observed matching `explorer.exe` token; token elevation does **not** establish whether the account is an administrator. Missing or inaccessible tokens remain unconfirmed. Supplying both `-SessionId <id> -UserSid '<SID>'` selects one currently active, observed session for display only; it does not persist the selection or run validation. The inventory compiles its native helper in the guest and may create temporary compiler files. It does not install, uninstall, restore, update the queue, or produce release evidence. User-scope validation and its release evidence gate are not yet implemented or tested in the target guest.

Phase 4 writes each attempt's checkpoint, connection, copy, install, uninstall and error stages to `logs\vm-validation-YYYYMMDD.log` as well as the console. If a run stops without a result, the last stage does not prove a pass. `validationTimeoutSeconds` limits each wrapper process; optional per-app `uninstallSettleTimeoutSeconds` is a whole number from 1 to 900 and defaults to 30. It bounds the separate post-wrapper cleanup wait; guest and host monitoring deadlines include that wait plus startup/checking overhead. The temporary SYSTEM task may start and continue on battery power, and has no automatic scheduler execution limit that would kill an installer. A timeout or uncertain process identity stops the batch without deliberately stopping the task or installer; the task and staging evidence are retained for inspection. Scheduler state, last run time and result alone do not prove an installer ran. Before a restore from a running VM, Phase 4 checks for retained validation tasks, active installer processes and MSI execution; an uninspectable VM also blocks restore. Inspect and resolve uncertain guest activity before retrying, and do not force a shutdown or stop processes without authorization. These timeouts do not limit checkpoint restore or package copying.

If a legacy `psadt.uninstallExe`/`uninstallArgs` conflicts with `uninstallCommand.commandLine`, Phase 3 and wrapper freshness reject it. Align the reviewed artifact-bound command and rebuild; evidence for one command does not validate another.

The install and uninstall settle checks exclude the identified Windows Installer service process itself, but still wait for MSI execution, other installer-named processes, and (for uninstall) processes in the installation directory. Unrelated installer-named processes can still block a run because their activity cannot safely be attributed to this package. If service or MSI activity cannot be checked, validation fails rather than assuming it is safe.

Settle errors include a process path when available, but a path or PID alone does not establish ownership. A wrapper exit code of zero is not proof that its child removal succeeded. Phase 4 checks that the configured detection registry key disappears and tracked installer activity has stopped; it does not exhaustively inspect the filesystem or every registry entry. A Dell diagnostic left program directories after observed registry entries disappeared and did not constitute a Phase 4 pass.

Phases 1–3 print per-app progress and source readiness. Candidates still need complete provenance and at least `0.70` confidence. A Phase 2 `Downloaded` or `Reused` result records installer integrity and available static metadata, not successful installation. A Phase 3 `Built` or `Skipped/Current` result means static source evidence was checked, not runtime verification. Phase 4 tests the prepared candidates; only passing runtime results are runtime-verified. Phase 5 checks wrapper freshness and VM verification before packaging; an existing `.intunewin` is reused only when its saved hash and wrapper-content hash match. Older builds without that association are rebuilt.

When the new approved version changes the package folder, Phase 2 preserves the prior package path and invalidates old runtime/build approval. Phase 3 archives the old wrapper and freshness manifest under `archive\psadt-packages\<WinGetId>\<timestamp>-<id>\`, verifies the copy, and leaves the original intact before activating the new wrapper. Archive path or verification failures block replacement. A no-op skip does not archive a current wrapper.

An existing Phase 3 package without `psadt-package.json` is a legacy package and is rebuilt once to establish freshness tracking; subsequent unchanged runs should report `Skipped/Current`. A `Failed` result for missing static install, uninstall, or detection evidence is a safety block: source the missing value before Phase 3; Phase 4 will not fill it. Confirm the exact VM and checkpoint before Phase 4; Phase 5 requires a current, artifact-bound SYSTEM pass, not just `vmVerified = true`.

## 2. Targeted & Force Execution Commands

- **Verify WinGet metadata for a single application:**
  ```powershell
  .\scripts\Check-WingetApp.ps1 -WingetId "<Publisher.Package>"
  ```
- **Download installer and hash for a single application:**
  ```powershell
  .\scripts\Get-WingetAppInstaller.ps1 -WingetId "<Publisher.Package>"
  ```
- **Re-wrap a single application after editing settings:**
  ```powershell
  .\scripts\New-PsadtPackage.ps1 -AppFolderName "<Folder>" -Force
  ```
- **Validate or re-test a single application on `Win11-IntuneTest`:**
  ```powershell
  .\scripts\Invoke-LocalVMValidation.ps1 -AppFolderName "<Folder>"
  ```
- **Re-validate all queued applications from scratch (ignores existing `vmVerified = true`):**
  ```powershell
  .\scripts\Invoke-LocalVMValidation.ps1 -Force
  ```
- **Build or rebuild a single `.intunewin` package without touching other packages:**
  ```powershell
  .\scripts\New-IntuneWinPackage.ps1 -AppFolderName "<Folder>" -Force
  ```

## 3. Uploading Verified Packages to Microsoft Intune (Portal Checklist)

For each application printed in the Phase 5 `=== Intune Win32 Release Summary ===` output:

1. Sign in to **Microsoft Intune admin center** (`[https://intune.microsoft.com](https://intune.microsoft.com)`).
2. Navigate to **Apps** -> **Windows** -> **Add** -> select **Windows app (Win32)** under **Other**.
3. On **App information**, click **Select app package file** and upload `C:\Intune-PSADT4-Pipeline\build\<Folder>\<Folder>.intunewin`, then fill in Name, Description, and Publisher.
4. On **Program**, enter:
  - **Install command:** `Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent`
  - **Uninstall command:** `Invoke-AppDeployToolkit.exe -DeploymentType Uninstall -DeployMode Silent`
  - **Allow available uninstall:** `Yes`
  - **Install behavior:** `System`
  - **Device restart behavior:** `Determine behavior based on return codes`
5. On **Requirements**, set **Operating system architecture** (`64-bit`) and minimum OS version.
6. On **Detection rules**, select **Manually configure detection rules** -> **Add** -> **Rule type: Registry**. Copy the per-app manual rule printed by Phase 5, including its full `KeyPath`, `ValueName`, comparison, `ExpectedValue`, and `Check32BitOn64System`. Phase 5 does not upload or configure the rule. For a 32-bit registry view, Phase 5 removes the physical `WOW6432Node` segment from the Intune logical key and sets `Check32BitOn64System` to `True`; do not combine the physical `WOW6432Node` path with that setting. For other value names, review the data type before configuring the rule.
7. Review and click **Create**, then assign to pilot/production Entra ID groups.

## 4. Safe Disk Cleanup (Preserving the Queue)

If disk space runs low, you may remove files inside `winget-downloads\`, `psadt-packages\`, or `build\`. **Never delete entries from `config\apps-queue.json`.** Re-running `Get-WingetAppInstaller.ps1`, `New-PsadtPackage.ps1`, and `New-IntuneWinPackage.ps1` restores deleted artifacts from the saved queue metadata.