# Troubleshooting & Solved Pattern Library

Documented root causes and permanent fixes resolved during pipeline engineering.

## Pattern 1: `Deserialized.System.Management.Automation.Runspaces.PSSession` Error
- **Symptom:** `Invoke-LocalVMValidation.ps1` fails with `Cannot bind parameter 'Session'. Cannot convert the "[PSSession]Runspace1" value of type "Deserialized.System.Management.Automation.Runspaces.PSSession"...`
- **Root Cause:** Creating `New-PSSession -VMName` inside `Start-Job` serializes the session object across runspace boundaries, making it unusable for `Copy-Item -ToSession` or `Invoke-Command`.
- **Fix:** Execute `New-PSSession -VMName $VMName -Credential $Credential` directly inside the active runspace using a deadline retry loop (default `120s` timeout, `3s` polling interval).
- **Applicable Apps:** All queued applications.

## Pattern 2: Silent MSI Install Hangs Indefinitely During VM Validation
- **Symptom:** `Invoke-LocalVMValidation.ps1` stalls on `Running silent Install & registry check...` for `.msi` installers while `.exe` installers pass.
- **Root Cause:** Passing single-quoted PowerShell subexpressions (`'$(Join-Path ...)'`) to `msiexec.exe` passes literal unexpanded text, causing `msiexec.exe` to pop up an interactive usage dialog in the background session.
- **Fix:** Use PSADT v4 native `Start-ADTMsiProcess -Action 'Install' -FilePath '<Installer.msi>'` and `Start-ADTMsiProcess -Action 'Uninstall' -ProductCode '{GUID}'` in `New-PsadtPackage.ps1`. Phase 4 applies the app's positive `validationTimeoutSeconds` to each wrapper (default: 300 seconds). A timeout preserves the task and potentially active process for inspection; it does not deliberately terminate the installer.
- **Applicable Apps:** All `.msi` packages (`7-Zip`, `VLC`, `Notepad++`, `PuTTY`).

## Pattern 3: Detection Candidate Does Not Match Runtime Installation
- **Symptom:** Phase 4 reports install failure or an empty/mismatched value at the configured detection path.
- **Root Cause:** The statically sourced manifest/vendor/installer candidate does not match the registry location or version actually created by this installer build.
- **Fix:** Phase 4 now tests only the prepared detection rule and reports the mismatch; it does not search for a different key or rewrite the queue. Recheck the approved version, architecture, installer hash, and authoritative source. Update the candidate with source evidence in Phase 1/2 or operator-reviewed queue metadata, then rebuild and retest. Never infer a detection rule from a VM result and label it onboarding evidence.
- **Applicable Apps:** Any application with registry-based detection.

## Pattern 4: Rebuilding Already-Packaged `.intunewin` Files
- **Symptom:** An existing package is rebuilt or cannot be reused.
- **Cause:** A reusable output needs matching recorded output and wrapper-content hashes; a timestamp or `vmVerified` flag alone is insufficient.
- **Fix:** Review wrapper freshness and current artifact-bound SYSTEM evidence. Target one app with `-WingetId` or `-AppFolderName`; use `-Force` only for an intentional rebuild.
- **Applicable Apps:** All queued applications.

## Pattern 5: Phase 4 Credential Helper Alignment (Fixed)
- **Previous Symptom:** Running `Set-VMCredential.ps1` succeeded, but `Invoke-LocalVMValidation.ps1` still prompted for credentials.
- **Root Cause:** The helper previously wrote `%USERPROFILE%\.psadt4-pipeline\Win11-IntuneTest.cred`, while the validator reads `config\vm-credential.xml`.
- **Fix:** `scripts\Set-VMCredential.ps1` now defaults directly to `config\vm-credential.xml`, matching `Invoke-LocalVMValidation.ps1`, and removes the insecure `-PlainPassword` parameter in favor of interactive `Get-Credential` input.

## Pattern 6: Phase 3 Blocks Missing Static Command Evidence
- **Symptom:** `New-PsadtPackage.ps1` reports missing install, uninstall, or detection evidence even though an installer technology or old VM result is present.
- **Root Cause:** Technology labels do not establish silent switches, and a previous VM registry observation is runtime evidence, not onboarding source evidence. Candidate evidence may also be below the 0.70 confidence threshold or lack its exact value/rationale.
- **Fix:** Record exact commands and their manifest/vendor/installer provenance during onboarding, including `evidenceStatus: "candidate"`, confidence, and rationale. MSI ProductCode/ProductVersion evidence is extracted read-only in Phase 2. By default Phase 3 blocks the complete selected set when evidence is missing; use `-ContinueOnError` to wrap independent ready targets and review the resulting incomplete-batch error. Never add unsupported technology defaults or rely on Phase 4 to fill gaps. A built wrapper is still not runtime verified.
- **Applicable Apps:** All queued applications.

## Pattern 7: Archiving a Superseded PSADT Package
- **Symptom:** A version update changes the active folder and Phase 3 stops while preparing the replacement wrapper.
- **Root Cause:** The prior package path is missing, outside `psadt-packages`, or the timestamped archive copy failed content verification.
- **Fix:** Preserve the original package directory and inspect the reported `supersededPsadtPackage.packageDir`. Correct the queue path only when it is a verified package under `psadt-packages`; do not delete the source to bypass the archive gate. A successful archive retains both the wrapper and its `psadt-package.json`, records a package-content SHA-256, and leaves the original package untouched.
- **Applicable Apps:** Any application moving to a new versioned folder.

## Pattern 8: Uninstall command conflicts or times out
- **Symptom:** Phase 3 or wrapper freshness reports `psadt.uninstallExe/uninstallArgs conflict`, or a previous wrapper runs a different command from `uninstallCommand.commandLine`.
- **Cause:** Legacy PSADT overrides and the separately evidenced command disagree. A saved fingerprint of both fields does not prove the generated executable matches the evidence.
- **Fix:** Review the exact artifact and command evidence, align or clear the legacy fields, then rebuild Phase 3 and retest Phase 4. A timeout does not establish uninstall failure or success: child processes can remain. Inspect the guest without stopping processes or restoring its checkpoint until authorized. Do not treat a timeout as a successful cleanup.