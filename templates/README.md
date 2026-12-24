# `templates\` — PSAppDeployToolkit v4 Base Template

## Purpose

Stores the clean, unmodified `PSADT4-Base\` toolkit scaffold cloned by `scripts\New-PsadtPackage.ps1` during Phase 3 whenever a new application package is generated under `psadt-packages\<FolderName>\`.

The base template is a prerequisite, not necessarily included in a source-only publication. Obtain the appropriate PSAppDeployToolkit v4 release from its official source, review its license and integrity, and prepare the injection markers described below before packaging.

## Directory Structure

```text
templates\
└── PSADT4-Base\
    ├── Invoke-AppDeployToolkit.exe       # Compiled PSADT v4 launcher executed by Intune
    ├── Invoke-AppDeployToolkit.ps1       # Deployment script template with injection markers
    ├── Assets\                           # Banner and icon resources for user prompts
    ├── Config\                           # PSADT v4 XML/PSD1 runtime configuration files
    ├── Files\                            # Empty staging folder (populated per app in psadt-packages\)
    ├── PSAppDeployToolkit\               # Core PSADT v4 PowerShell module files
    ├── PSAppDeployToolkit.Extensions\    # Custom extension functions (if used)
    └── SupportFiles\                     # Auxiliary configuration files
```

## How `New-PsadtPackage.ps1` Uses This Template

1. Copies `templates\PSADT4-Base\*` into `psadt-packages\<FolderName>\`.
2. Copies the verified installer from `winget-downloads\<FolderName>\` into `psadt-packages\<FolderName>\Files\`.
3. Injects application-specific PSADT v4 logic into `Invoke-AppDeployToolkit.ps1` at the exact markers expected by the generator:
   - `## <Perform Pre-Installation tasks here>` and `## <Perform Pre-Uninstallation tasks here>` -> `Show-ADTInstallationWelcome -CloseProcesses ...`
   - `## <Perform Installation tasks here>` -> `Start-ADTMsiProcess` (for `.msi`) or `Start-ADTProcess` (for `.exe`)
   - `## <Perform Uninstallation tasks here>` -> Silent uninstall command or `Start-ADTMsiProcess -Action 'Uninstall'`

## Template Integrity Rules

- **Keep `PSADT4-Base\Files\` empty:** Never place application-specific installers inside `templates\PSADT4-Base\Files\`, or they will be copied into every future application package.
- **Maintain PSADT v4 compatibility:** Only upgrade `PSADT4-Base\` with official PSAppDeployToolkit v4 releases (e.g., `4.1.x`) and test any template upgrade against at least one `.msi` and one `.exe` package in `Win11-IntuneTest`.
- **Intune entry point:** Microsoft Intune always invokes `Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent` (or `Uninstall`), never `.ps1` directly.