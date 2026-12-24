# Technical Specification: Intune-PSADT4-Pipeline

## 1. System Objectives & Design Principles

- **Deterministic Packaging:** Each application passes through the same evidence-gated stages from WinGet resolution to `.intunewin` generation. Readiness and runtime verification are evaluated per application; there is no blanket assumption that all queued applications are ready or verified.
- **Single Cumulative Queue:** `config\apps-queue.json` is an append-only catalog of all managed applications. Cleaning build or staging folders (`winget-downloads\`, `psadt-packages\`, `build\`) must never delete or truncate entries in `config\apps-queue.json`.
- **Evidence-Gated Promotion:** Phase 5 requires a current wrapper and artifact-bound SYSTEM install, detection, uninstall and cleanup evidence. A `vmVerified` flag alone is insufficient; user-scope validation is not yet implemented.
- **Safe Mutation Protocol:** Queue and script changes must have timestamped `.bak` copies in `logs\`; edited PowerShell scripts must pass PowerShell AST syntax validation (`[System.Management.Automation.Language.Parser]::ParseFile`).
- **Version Authority:** The top-level approved `version` is canonical. `folderName`, exact-version discovery metadata, artifacts, wrappers, VM evidence, and build metadata must bind to it. `scripts\QueueContract.ps1` stops Phases 2–5 when those bindings conflict; an exception is allowed only for a detection `versionMapping` with explicit source evidence.

## 2. Pipeline Architecture (Phases 1 to 5)

| Phase | Script | Inputs | Outputs | Gate Criteria |
| :--- | :--- | :--- | :--- | :--- |
| **1. Onboarding & Check** | `scripts\Check-WingetApp.ps1` | `config\apps-queue.json`, exact-version WinGet manifest | `discovery.latestVersion/status`, manifest candidates and per-field provenance/confidence, `sourceResearch` readiness and missing fields | Status is `Current` only when the explicitly approved `version` matches WinGet; updates are not auto-approved |
| **2. Download, Hash & Static Metadata** | `scripts\Get-WingetAppInstaller.ps1` | Approved queue entries with current discovery metadata | Versioned installers and SHA-256; read-only MSI ProductCode/ProductVersion; static command/detection evidence where established | `Current` and `UpdateAvailable` are accepted for the approved version; executable installers are never run to discover commands |
| **3. PSADT v4 Wrapping** | `scripts\New-PsadtPackage.ps1` | `templates\PSADT4-Base\`, downloaded installer, static install/uninstall/detection evidence | `psadt-packages\<Folder>\Invoke-AppDeployToolkit.ps1` + `Files\`; superseded wrapper archive on folder transition | All-target preflight by default; `-ContinueOnError` isolates ready apps. Each required field has exact source provenance and confidence `>= 0.70`; installer hash and wrapper parse pass |
| **4. Local VM Validation** | `scripts\Invoke-LocalVMValidation.ps1` | Prepared PSADT package, static command/detection evidence, per-app timeout, VM `Win11-IntuneTest` (`Clean-Baseline`) | Daily VM validation log and runtime pass/fail, `vmVerified` | Executes prepared install/uninstall and tests prepared detection; does not discover or populate missing onboarding rules |
| **5. Intune Packaging** | `scripts\New-IntuneWinPackage.ps1` | Current wrapper, artifact-bound SYSTEM evidence, `tools\IntuneWinAppUtil.exe` | `build\<Folder>\<Folder>.intunewin` + manual Intune release summary | Current install, detection, uninstall and cleanup evidence is required; no upload is performed |

## 3. Cumulative Queue Schema Contract (`config\apps-queue.json`)

Every application entry in the `apps` array maintains a uniform schema:
- **Identity & Folder:** `wingetId`, `vendor`, `name`, `version`, `folderName`
- **Intune Program Defaults:** `installBehavior` (`"system"`), `allowAvailableUninstall` (`true`), `deviceRestartBehavior` (`"basedOnReturnCode"`)
- **Artifact & Commands:** `installerType` matches the downloaded `.exe`/`.msi` extension; `downloadedArtifact` records path, file name, SHA-256 hash and MSI metadata; install/uninstall commands include exact values and field-level static source evidence with source type, candidate status, confidence and rationale. Installer-metadata evidence is bound to the current installer hash.
- **Detection & Verification:** `detection.expectedVersion` is the statically sourced expected value to test, not a VM-discovered value. Detection path and version each require source evidence. Phase 4 compares the observed value with the approved version, treating numeric versions with only trailing zero components as equivalent (for example `26.02.00.0` and `26.02`). Non-equivalent formats require an exact source-backed mapping for approved and expected registry versions. Artifact-content changes invalidate artifact-bound mappings. The queue also records runtime `vmVerified`, VM name, exit codes and install location separately from static candidates.

Static onboarding candidates and runtime VM verification are separate evidence classes. Phase 1/2 or cited vendor/package sources must establish install, uninstall, and detection inputs with confidence at least `0.70` before Phase 3. By default the Phase 3 all-target preflight prevents partial wrapping; `-ContinueOnError` allows independent ready targets while reporting the incomplete batch as an error. Phase 4 executes and tests those prepared candidates and reports unexpected results; only successful runtime tests mark them verified, and Phase 4 never completes missing onboarding metadata.

If `psadt.uninstallExe`/`uninstallArgs` and `uninstallCommand.commandLine` are both populated for a supported EXE command, they must agree. Conflicts block wrapper generation and freshness until the operator resolves them; evidence for one command cannot authorize a different command.

## 4. Standard Intune Win32 Configuration Contract

Every application packaged by this pipeline adheres to these Microsoft Intune Win32 deployment settings:
- **Install Command:** `Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent`
- **Uninstall Command:** `Invoke-AppDeployToolkit.exe -DeploymentType Uninstall -DeployMode Silent`
- **Install Behavior:** `system` (64-bit SYSTEM context via Intune Management Extension)
- **Allow Available Uninstall:** `true` (`Yes` in Intune Company Portal)
- **Device Restart Behavior:** `basedOnReturnCode` (`Determine behavior based on return codes`)
- **Detection Rule Type:** Registry (`HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\...` or `HKLM\SOFTWARE\WOW6432Node\...`) verified in `Win11-IntuneTest` with explicit source attribution.

## 5. PSADT v4 Coding & Hyper-V Lab Standards

- **PSADT v4 Cmdlets Only:** Use `Start-ADTMsiProcess`, `Start-ADTProcess`, `Show-ADTInstallationWelcome`, `Write-ADTLogEntry`, `Close-ADTSession`, and `$adtSession` variables. Never use legacy PSADT v3 cmdlets (`Execute-Process`, `Execute-MSI`, `Show-InstallationWelcome`).
- **MSI vs. EXE Handling:** Use `Start-ADTMsiProcess -Action 'Install' -FilePath '<Installer.msi>'` and `Start-ADTMsiProcess -Action 'Uninstall' -ProductCode '{GUID}'` for `.msi` installers; use `Start-ADTProcess` for `.exe` installers.
- **VM Execution Context:** Phase 4 uses PowerShell Direct only to stage and control temporary LocalSystem scheduled tasks. Install, detection, uninstall and cleanup record their identities and the wrapper process owner SIDs. Phase 4 checks the complete wrapper hash (including its manifest) on the host and guest before, between and after execution. Phase 5 and Phase 4's `-SkipVerified` require the same current, artifact-bound SYSTEM pass and all four successful operations. Earlier SYSTEM passes without hash binding and administrator-only passes remain historical and must be retested; no historical evidence is automatically upgraded. User-context deployments require a real user-session test, which this validator does not yet support and Phase 5 blocks. The configured positive `validationTimeoutSeconds` value applies to each wrapper.
- **Uninstall settling:** `uninstallSettleTimeoutSeconds` is an optional per-app whole number from 1 to 900 (default 30). Host and guest deadlines include this additional wait; active installer processes or MSI execution still block completion. Registry-based cleanup is not an exhaustive filesystem check.
