# App Version Discovery and Manual Approval

This guide explains how to review a WinGet version update and approve it in `config\apps-queue.json`. Phase 1 discovers what WinGet currently reports; a person decides which version the queue approves.

## What Phase 1 does

Run `scripts\Check-WingetApp.ps1` to query WinGet with `winget show --id <WinGet ID> --exact --source winget`. For each app, it:

- Stores the returned version in `discovery.latestVersion`.
- Compares that value with the app's top-level `version` field, which is the approved version.
- Sets `discovery.status` to `Current` when the values match, `UpdateAvailable` when they differ, or `ApprovalRequired` when the top-level version is empty.
- Calculates `discovery.proposedFolderName` from the discovered name and version.

The Phase 1 summary table labels these values `ApprovedVersion` (the top-level `version`) and `DiscoveredVersion` (the newly returned `discovery.latestVersion`).

Phase 1 does **not** approve a version or change the top-level `version`. The proposed folder name is informational; Phase 1 only fills the separate top-level `folderName` when it is empty.

| Queue field | Meaning | Who/what changes it |
| :--- | :--- | :--- |
| `version` | Manually approved version used by the queue | Operator edits it |
| `discovery.latestVersion` | Version most recently returned by Phase 1 | Phase 1 |
| `discovery.status` | Comparison result for the approved and discovered versions | Phase 1 |
| `discovery.proposedFolderName` | Suggested folder name for the discovered version | Phase 1 |

## Review and approve an update safely

Run these commands from an elevated PowerShell prompt. Replace the WinGet ID with the app under review.

```powershell
Set-Location -LiteralPath 'C:\Intune-PSADT4-Pipeline'
$WingetId = 'Publisher.Package'
$QueuePath = Join-Path (Get-Location) 'config\apps-queue.json'
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
Copy-Item -LiteralPath $QueuePath -Destination "logs\apps-queue-pre-version-approval-$Stamp.json.bak"

# Discover the current WinGet version for this app.
.\scripts\Check-WingetApp.ps1 -WingetId $WingetId
```

Review the Phase 1 output. Confirm the application identity and decide whether the discovered version is approved for your organization. If not, leave `version` unchanged. The previously approved version may still proceed when its exact source and all other safeguards pass.

If approving the displayed `discovery.latestVersion`, edit only the matching app's top-level `version` value in `config\apps-queue.json`. Do not edit `discovery.latestVersion` or set `discovery.status` by hand. Keep the backup until the change has been checked.

```powershell
notepad.exe $QueuePath

# Parse the whole file and verify the intended app has a single entry
# with the approved version copied from discovery.latestVersion.
$Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
$AppMatches = @($Queue.apps | Where-Object { $_.wingetId -eq $WingetId })
if ($AppMatches.Count -ne 1) { throw "Expected exactly one queue entry for $WingetId; found $($AppMatches.Count)." }
if ([string]::IsNullOrWhiteSpace([string]$AppMatches[0].discovery.latestVersion)) {
    throw 'No discovered version is recorded; rerun Phase 1 before approving.'
}
if ([string]$AppMatches[0].version -ne [string]$AppMatches[0].discovery.latestVersion) {
    throw 'The approved version does not match the recorded discovered version.'
}
Write-Output ("JSON is valid. Approved {0} version {1}." -f $WingetId, $AppMatches[0].version)

# Re-query WinGet and confirm the status is Current before continuing.
.\scripts\Check-WingetApp.ps1 -WingetId $WingetId
```

The second Phase 1 run refreshes `latestVersion` and recomputes `status`. If it reports `UpdateAvailable`, the existing approved version remains usable; review and approve the newer version only when you want to update. A valid JSON parse alone does not establish that the intended version was approved.

## Phase 2 version selection, integrity, and static metadata

After the Phase 1 approval gate passes, `Get-WingetAppInstaller.ps1` passes the queue's approved `version` to WinGet's explicit `--version` option, and passes `architecture` when configured. WinGet must resolve the requested package version and architecture; a missing version fails instead of silently falling back to latest. A matching hash-verified installer already recorded for that exact approved version is reused without another WinGet download; the report labels each item `Reused`, `Downloaded`, or `Downloaded (forced)`. The script records the installer SHA-256 and, for MSI files, reads ProductCode/ProductVersion through Windows Installer APIs without executing the installer. Phase 1/2 also capture exact manifest silent-switch and detection candidates where unambiguous. Missing EXE uninstall or detection evidence must be sourced from authoritative vendor/package materials before Phase 3; Phase 4 is not an onboarding discovery step.

The version argument constrains WinGet's manifest selection; the recorded SHA-256 identifies the bytes downloaded and is not independent review of the software or its publisher. Review the selected package and verify install/uninstall behavior in the test VM before release.

## Operator commands for Phases 2–5

After approval, the normal sequence is:

```powershell
Set-Location -LiteralPath 'C:\Intune-PSADT4-Pipeline'

# Phase 2: download the explicitly approved version and record installer SHA-256
.\scripts\Get-WingetAppInstaller.ps1 -WingetId $WingetId

# Phase 3: wrap the downloaded installer as a PSADT package
.\scripts\New-PsadtPackage.ps1 -WingetId $WingetId

# Phase 4: validate install, detection, and uninstall in the local test VM
.\scripts\Invoke-LocalVMValidation.ps1 -WingetId $WingetId

# Phase 5: build only after current artifact-bound SYSTEM validation
.\scripts\New-IntuneWinPackage.ps1 -WingetId $WingetId -Force
```

Review each phase's output. Phase 3 skips a package only when its input fingerprint, source evidence, and package contents match; it rebuilds stale or legacy wrappers. Use `-Force` only for an intentional rebuild. On a folder/version transition, the old wrapper and freshness manifest are copied into a verified timestamped archive before the new wrapper is activated; archive failures preserve the old source and block replacement. A bulk Phase 3 run with `-ContinueOnError` processes eligible apps, saves successful wrappers, then exits with an error if others failed. Phase 4 tests only the prepared inputs. Phase 5 requires VM verification and a current wrapper.
