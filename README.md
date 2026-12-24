# Intune-PSADT4-Pipeline

Windows application packaging pipeline for WinGet discovery, verified downloads, PSAppDeployToolkit (PSADT) v4 wrapping, local Hyper-V validation, and Microsoft Intune `.intunewin` generation. Each configured application requires separate evidence and verification.

The approved top-level `version` is the release authority. Every phase checks that discovery, the versioned artifact folder, downloaded artifact, wrapper, validation evidence, and build output remain bound to that exact version; a mismatch stops promotion and requires an explicit approval/refresh.

See [the manifest audit](docs/MANIFEST-AUDIT.md) for readiness guidance; queue and validation status change over time.
The default system-context silent deployment policy and user-context exception process are defined in [the deployment policy](docs/SYSTEM-DEPLOYMENT-POLICY.md).
Run `.\scripts\Get-PipelineStatus.ps1` at any time for a read-only 5-phase readiness, contract, and storage hygiene report (add `-ExportReport` to save timestamped Markdown and CSV snapshots under `logs\reports\`).

## Repository & Folder Architecture

| Folder | Purpose | Documentation |
| :--- | :--- | :--- |
| `config\` | Single source of truth (`apps-queue.json`) tracking all managed apps, commands, detection rules, and VM verification states | [`config/README.md`](config/README.md) |
| `scripts\` | Phase 1 through Phase 5 PowerShell automation scripts | [`scripts/README.md`](scripts/README.md) |
| `templates\` | Base PSAppDeployToolkit v4 template (`PSADT4-Base`) cloned into every new app package | [`templates/README.md`](templates/README.md) |
| `winget-downloads\` | Downloaded `.exe` and `.msi` vendor installers verified by SHA-256 hash | Lifecycle documented in [`scripts/README.md`](scripts/README.md) |
| `psadt-packages\` | Wrapped PSADT v4 package directories ready for VM testing and `.intunewin` conversion | Lifecycle documented in [`scripts/README.md`](scripts/README.md) |
| `build\` | Final Microsoft Intune `.intunewin` release artifacts | [`build/README.md`](build/README.md) |
| `tools\` | Packaging utilities (`IntuneWinAppUtil.exe`) | [`tools/README.md`](tools/README.md) |
| `logs\` | Validation logs (`vm-validation.log`) and timestamped `.bak` backups | [`logs/README.md`](logs/README.md) |
| `docs\` | Technical specification, operations runbook, and troubleshooting pattern library | [`docs/PROJECT-SPECIFICATION.md`](docs/PROJECT-SPECIFICATION.md) |

## Prerequisites

- **Queue:** Copy `config\apps-queue.example.json` to `config\apps-queue.json`, replace the placeholder with a real WinGet ID, and explicitly approve a version after discovery. The example is intentionally incomplete and is not release-ready; local queues are ignored by Git.
- **Host OS:** Windows 11 Pro/Enterprise with elevated PowerShell 5.1 or PowerShell 7+.
- **WinGet CLI:** `winget.exe` installed and updated (`winget source update`).
- **Hyper-V Lab:** A local Hyper-V VM with PowerShell Direct and an explicitly selected clean checkpoint. The default names are `Win11-IntuneTest` and `Clean-Baseline`; use `-VmName`, `-CheckpointName`, and, when needed, `-CheckpointId` to select another. Guest credentials are cached locally at `config\vm-credential.xml`.
- **Packaging Tools:** Prepare the official PSADT v4 template in `templates\PSADT4-Base\` with the injection markers described in `templates\README.md`; obtain `IntuneWinAppUtil.exe` from Microsoft and place it in `tools\`. Neither third-party binary is included.

Phase 4 restores the selected checkpoint, discarding changes since it. Confirm the VM and checkpoint before running it. It validates system-scope packages as LocalSystem; user-session validation is not yet supported. Phase 5 requires a current artifact-bound SYSTEM pass and does not upload to Intune.

## Running the Pipeline: Bulk vs. Individual App Modes

Every stage (`Check-WingetApp.ps1` through `New-IntuneWinPackage.ps1`) supports both **bulk queue processing** and **single-application targeting**.

### Option A: Bulk Mode (Process All Queued Applications)

Execute from the project root in an elevated PowerShell prompt without target flags to process every application in `config\apps-queue.json`. Review each result before continuing; do not run Phase 4 until the checkpoint restore is authorized:

```powershell
Set-Location -LiteralPath 'C:\Intune-PSADT4-Pipeline'

# Phase 1: Verify WinGet metadata and scaffold schema in config\apps-queue.json
.\scripts\Check-WingetApp.ps1

# Phase 2: Download installers and compute SHA-256 hashes
.\scripts\Get-WingetAppInstaller.ps1


# Phase 3: Wrap installers into PSADT v4 packages
.\scripts\New-PsadtPackage.ps1

# Phase 4: Restore the selected checkpoint and validate registry detection as SYSTEM
.\scripts\Invoke-LocalVMValidation.ps1



# Phase 5: Build .intunewin packages and output Intune Win32 deployment settings
.\scripts\New-IntuneWinPackage.ps1
```

### Option B: Individual Mode (Process a Single Application)

Pass `-WingetId "<Publisher.Package>"` or `-AppFolderName "<Folder>"` to run any stage for one specific application without processing unrelated packages:

```powershell
Set-Location -LiteralPath 'C:\Intune-PSADT4-Pipeline'

# Phase 1: Verify WinGet metadata for one app
.\scripts\Check-WingetApp.ps1 -WingetId "Git.Git"

# Phase 2: Download and hash installer for one app
.\scripts\Get-WingetAppInstaller.ps1 -WingetId "Git.Git"
# Alternative: .\scripts\Get-WingetAppInstaller.ps1 -AppFolderName "Git-2.55.0.3"

# Phase 3: Wrap one app into a PSADT v4 package (add -Force to overwrite an existing wrapper)
.\scripts\New-PsadtPackage.ps1 -AppFolderName "Git-2.55.0.3" -Force

# Phase 4: Validate only one app on Win11-IntuneTest
.\scripts\Invoke-LocalVMValidation.ps1 -AppFolderName "Git-2.55.0.3"

# Phase 5: Build .intunewin only for one verified app
.\scripts\New-IntuneWinPackage.ps1 -AppFolderName "Git-2.55.0.3" -Force
```

## Onboarding a New Application

1. Back up `config\apps-queue.json` to `logs\`.
2. Append a new object with `"wingetId": "<Publisher.Package>"` (and optional `psadt.closeProcesses`) to the `apps` array in `config\apps-queue.json`. **Never delete existing entries.**
3. Run Phases 1 through 5 in order (`Check-WingetApp.ps1` -> `Get-WingetAppInstaller.ps1` -> `New-PsadtPackage.ps1` -> `Invoke-LocalVMValidation.ps1` -> `New-IntuneWinPackage.ps1`) either in bulk or for the single new app using `-WingetId` / `-AppFolderName`.
4. See [`docs/OPERATIONS-RUNBOOK.md`](docs/OPERATIONS-RUNBOOK.md) for copy-paste onboarding commands.

## Publishing and local data

The queue, validation logs, backups and generated packages can contain local paths, identities, or deployment evidence. This source-only checkout ignores these local artifacts; review staged content before sharing, and never publish credentials, installers, packages or logs.
