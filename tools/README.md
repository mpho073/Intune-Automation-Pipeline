# `tools\` — External Packaging Binaries

## Purpose

Stores standalone command-line utilities required by the pipeline to convert wrapped PSAppDeployToolkit v4 packages into Microsoft Intune `.intunewin` archives during Phase 5.

## Contents

```text
tools\
└── IntuneWinAppUtil.exe              # Microsoft Win32 Content Prep Tool
```

## How `New-IntuneWinPackage.ps1` Resolves & Runs `IntuneWinAppUtil.exe`

1. **Resolution:**
   - `New-IntuneWinPackage.ps1` searches recursively under `C:\Intune-PSADT4-Pipeline\tools` for `IntuneWinAppUtil.exe` and uses the first match.
   - The script does not currently expose an `-IntuneWinUtilPath` parameter or search the system `PATH`.
2. **Execution Command:** Invokes `IntuneWinAppUtil.exe` in quiet mode (`-q`) against each VM-verified folder in `psadt-packages\<FolderName>\` using `Invoke-AppDeployToolkit.exe` as the setup entry point:
   ```powershell
   & 'C:\Intune-PSADT4-Pipeline\tools\IntuneWinAppUtil.exe' -c 'C:\Intune-PSADT4-Pipeline\psadt-packages\<FolderName>' -s 'Invoke-AppDeployToolkit.exe' -o 'C:\Intune-PSADT4-Pipeline\build\<FolderName>' -q
   ```

## Operating & Maintenance Rules

- **Keep `IntuneWinAppUtil.exe` in `tools\`:** The packaging script searches under this directory and does not currently accept a custom executable path.
- **Fresh setup:** `.gitignore` excludes `tools\*.exe`, so a new checkout may not contain the utility. Obtain it from Microsoft's official [Microsoft-Win32-Content-Prep-Tool repository](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool) and place it under `tools\`.
- **Updating `IntuneWinAppUtil.exe`:** Obtain the tool from Microsoft's official repository, verify its integrity using trusted release information, and verify Phase 5 packaging on a test application after replacing the binary. The pipeline does not download the tool for you.