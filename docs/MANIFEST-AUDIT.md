# Manifest Audit

## Scope and outcome

The local queue (`config\apps-queue.json`, checked against
`schemas\apps-queue.v1.schema.json` and `scripts\QueueContract.ps1`) is not distributed with this source-only checkout. This guide separates **version-independent deployment
baselines** (`app.baseline`) from **observed artifact and VM evidence**
(`discovery`, `downloadedArtifact`, `psadt-package.json`, `vmVerified`,
`intuneWinPackage`).

Only Phase 4 can mark an application `vmVerified: true`.

## Checking current status

The queue and artifacts change after each phase; fixed counts in an audit become stale. Run `.\scripts\Get-PipelineStatus.ps1` for the current queue, then inspect each app's actual validation evidence and wrapper freshness before release. Discovery status and historical `vmVerified` flags do not independently establish a current release-ready package.

`UpdateAvailable` is informational for the already approved version when its exact manifest and other safeguards remain valid. Phase 4 requires an explicitly selected VM and checkpoint, and Phase 5 requires a current, artifact-bound SYSTEM pass. User-session validation is not yet implemented.

## Key Engineering Fixes Applied

- **Fixed `QueueContract.ps1` scope mapping regression:** Intune's
  `deploymentContext` (`system` / `user`) is mapped explicitly to WinGet's
  installer `scope` (`machine` / `user`) via `Resolve-ExpectedInstallerScope`.
- **Explicit `deploymentContext`:** set the intended system or user scope and review its compatibility with the chosen artifact.
- **Added `%ProgramFiles%` uninstaller support** in `scripts\New-PsadtPackage.ps1`
  alongside `%ProgramFiles(x86)%` and `%LOCALAPPDATA%`.
- **Added `-RefreshMissing` to `scripts\Get-WingetAppInstaller.ps1`** so stale
  `downloadedArtifact` pointers can be backed up and re-downloaded explicitly
  instead of requiring manual JSON edits.
- **Aligned `scripts\Set-VMCredential.ps1`** with `config\vm-credential.xml`
  and removed `-PlainPassword`.
- **Upgraded `scripts\Get-PipelineStatus.ps1`** to report P1–P5 counts,
  per-app matrix, pending/missing details, next action, storage hygiene, and
  optional `-ExportReport` Markdown + CSV snapshots under `logs\reports\`.

## Runtime limitations

Phase 4 does not yet support a real user-session test and Phase 5 cannot release user-scope apps. Inspect the current per-app report rather than treating an untested application as a failure.

An Xmind user-scope session inventory is informational only and does not establish a validation pass. A WinMerge diagnostic observed SYSTEM install and uninstall, but is not a Phase 4 pass. Dell Display and Peripheral Manager is deferred: its diagnostic uninstall continued after wrapper exit and left directories after registry entries disappeared. Its longer settle interval is covered by isolated tests, not a new VM validation. Do not treat either app as release-ready; inspect current artifact-bound evidence instead of relying on historical flags. Diagnostic registry checks are not exhaustive filesystem cleanup checks.
