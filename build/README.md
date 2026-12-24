# `build\` — Final Microsoft Intune `.intunewin` Artifacts

## Purpose

Stores generated Microsoft Intune Win32 `.intunewin` packages (`build\<FolderName>\<FolderName>.intunewin`) from Phase 5. Generation is not an Intune upload, assignment, or production approval.

## Directory Structure

```text
build\
├── ExampleApp-1.0\
│   └── ExampleApp-1.0.intunewin
└── ...
```

## How `New-IntuneWinPackage.ps1` Manages This Folder

1. **Evidence Gate:** `New-IntuneWinPackage.ps1` requires a current wrapper and artifact-bound SYSTEM install, detection, uninstall and cleanup evidence. A `vmVerified` flag alone is insufficient. User-session validation is not yet supported.
2. **Packaging & Naming:** Executes `tools\IntuneWinAppUtil.exe` against `psadt-packages\<FolderName>\` using `Invoke-AppDeployToolkit.exe` as the setup file, then normalizes the output name to `<FolderName>.intunewin` (including existing legacy output names).
3. **Incremental Build Protection:** Without `-Force`, reuse requires both the recorded output hash and wrapper-content association to match; timestamps alone do not establish freshness.
4. **Release Summary Output:** Prints the Intune Win32 deployment settings (`InstallBehavior`, `AllowAvailableUninstall`, `DeviceRestartBehavior`, install/uninstall commands with sources, and registry detection rules with sources) for upload to Microsoft Intune.

## Common Commands

- **Build only newly verified or updated packages:**
  ```powershell
  .\scripts\New-IntuneWinPackage.ps1
  ```
- **Force rebuild a single `.intunewin` package:**
  ```powershell
  .\scripts\New-IntuneWinPackage.ps1 -AppFolderName "<FolderName>" -Force
  ```
- **Force rebuild all `.intunewin` packages:**
  ```powershell
  .\scripts\New-IntuneWinPackage.ps1 -Force
  ```

## Operating Rules

- **Do not manually edit `.intunewin` files:** Always regenerate packages via `New-IntuneWinPackage.ps1` after updating `psadt-packages\<FolderName>\`.
- **Preserve evidence:** Deleting build output does not delete queue entries, but regeneration still requires all current release gates to pass.