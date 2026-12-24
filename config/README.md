# `config\` — Pipeline Configuration & Single Source of Truth

## Purpose

Stores `apps-queue.json`, the cumulative JSON catalog governing applications managed by the pipeline. Phase scripts read it and record phase-specific results where applicable.

Copy `apps-queue.example.json` to `apps-queue.json` and replace its placeholder ID before discovery. Its empty version is intentionally unapproved; review and approve an available version and complete the fields required by the schema and later phases before release.

## Key File: `apps-queue.json`

Each object in the `apps` array tracks the complete lifecycle of one application:

- **Identity & Folder:** `wingetId`, `vendor`, `name`, `version`, `folderName`, and optional `architecture` (for example, `x64`)
- **Intune Program Settings:**
  - `installBehavior`: `"system"`
  - `allowAvailableUninstall`: `true`
  - `deviceRestartBehavior`: `"basedOnReturnCode"`
- **Artifact & Command Metadata:**
  - `downloadedArtifact`: installer file name, path under `winget-downloads\`, byte size, and SHA-256 hash
  - `installCommand` & `uninstallCommand`: exact command/method plus an `evidence` object (`sourceType`, `source`, `field`, exact `value`, and `staticVerified`). Installer-derived evidence is bound to the current installer SHA-256.
- **Detection & VM Verification Evidence:**
  - `detection`: statically sourced candidate `HKLM` registry path, `valueName` (`DisplayVersion` or `DisplayName`), `expectedVersion`, separate path `evidence` and `versionEvidence`, `check32BitOn64System`, and optional source-backed `versionMapping`. Numeric versions may differ only by trailing zero components; non-equivalent formats require an exact source-backed mapping.
  - `systemValidation` records artifact-bound operation results and SYSTEM identities. Historical flags such as `vmVerified` alone do not satisfy the Phase 5 gate.
- **Superseded Version:** `supersededPsadtPackage` records the prior `folderName`, `packageDir`, and later `archivePath`/`archivedAt`. Phase 3 archives the full prior wrapper (including `psadt-package.json`) before activating a new versioned folder.

## Local VM Credential Cache

Phase 4 stores the first-use prompt result in `config\vm-credential.xml`. This file is excluded by `.gitignore` and is Windows-protected for the current user; it is a local credential cache, not queue data.

## How to Onboard a New Application

1. Create a timestamped backup of `config\apps-queue.json` in `logs\` before editing.
2. Append a minimal entry to the `apps` array (or follow the full [application onboarding guide](../docs/APP-ONBOARDING.md)):
   ```json
   {
     "wingetId": "Publisher.Package",
     "version": "",
     "psadt": {
       "templateVersion": "4.1.8",
       "closeProcesses": []
     }
   }
   ```
3. Run `.\scripts\Check-WingetApp.ps1 -WingetId '<Publisher.Package>'` from the project root and review `discovery.status` and candidate evidence. The script does not approve `version`; approve it explicitly and rerun Phase 1. Phase 2 requests that exact version even when `UpdateAvailable` is informational, provided its exact manifest and other safeguards pass. It extracts MSI metadata read-only.

## Critical Operating Rules

- **Never clear, overwrite, or delete entries in `apps-queue.json`** when cleaning up installers (`winget-downloads\`), PSADT packages (`psadt-packages\`), or `.intunewin` builds (`build\`).
- **Deduplicate by `wingetId`:** Each application must appear only once in `apps`.
- **Backup before edits:** Always copy `apps-queue.json` to `logs\apps-queue-<tag>-<timestamp>.json.bak` prior to any manual or scripted modification.
- **Version mapping freshness:** A changed installer artifact invalidates `detection.versionMapping`; rerun Phase 1/2 to re-establish static source evidence, then Phase 4 to test the updated mapping before packaging.
- **Version authority and consistency:** `version` is the only approved release version. `folderName`, `discovery.manifestMetadata.packageVersion`, `downloadedArtifact.version`, and a registry `DisplayVersion` must bind to it (or the detection must include an explicit source-backed `versionMapping`). Phases 2–5 enforce this through `scripts\QueueContract.ps1` before promotion.
- **Static vs runtime evidence:** Phase 1/2 or cited vendor/package sources must establish install, uninstall, and detection inputs before Phase 3. Phase 4 only executes those inputs and checks detection/removal; it never discovers missing commands or detection metadata. Static source evidence is not runtime verification.
- **Uninstall consistency:** If legacy `psadt.uninstallExe`/`uninstallArgs` and `uninstallCommand.commandLine` are both populated, they must describe the same command; resolve conflicts and rebuild rather than executing an unverified override.
- **Publication:** Queue entries and backups may contain host-specific paths and identities. The source-only `.gitignore` excludes local queue and runtime artifacts; review staged content before sharing.
