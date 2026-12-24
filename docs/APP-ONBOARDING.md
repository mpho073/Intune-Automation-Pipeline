# Application Onboarding Guide

Use this guide to add an application to `config\apps-queue.json` without approving versions or inventing installer settings. The existing five-phase queue is WinGet-based. Do not use its WinGet fields for a vendor download or an unverified package ID.

## 1. Confirm the application source

For WinGet packages, search and inspect the exact package identity:

```powershell
winget search "<application name>" --source winget
winget show --id "<Publisher.Package>" --exact --source winget
```

Confirm the publisher, product edition, architecture, locale, installer type, and available version in the manifest. Resolve name collisions before adding anything. Record the canonical package ID, not a search phrase or guessed identifier.

The current queue does not provide an end-to-end vendor-download phase. `New-AppMetadata.ps1` and `Build-AppFromMetadata.ps1` are a separate metadata workflow: they do not implement the queue's download/hash, VM verification, and release gates. Do not treat them as a substitute for vendor-source onboarding. Add a vendor-source path only after its official source, version selection, download integrity, commands, detection, and validation are integrated and verified.

## 2. Add a pending queue entry

Back up the queue before changing it. Add only the verified package ID and known configuration; leave the version empty so the entry is visibly unapproved:

```powershell
$ErrorActionPreference = 'Stop'
$Root = 'C:\Intune-PSADT4-Pipeline'
Set-Location -LiteralPath $Root
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$QueuePath = Join-Path $Root 'config\apps-queue.json'
Copy-Item -LiteralPath $QueuePath -Destination (Join-Path $Root "logs\apps-queue-pre-add-$Stamp.json.bak")

$WingetId = 'Publisher.Package'
$Queue = Get-Content -LiteralPath $QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
if (@($Queue.apps | Where-Object { $_.wingetId -eq $WingetId }).Count -ne 0) {
    throw "The queue already contains $WingetId."
}
$Queue.apps = @($Queue.apps) + @(
    [pscustomobject]@{
        wingetId = $WingetId
        version = ''
        psadt = [pscustomobject]@{
            templateVersion = '4.1.8'
            closeProcesses = @()
        }
    }
)
$Queue.updatedAt = Get-Date -Format 'o'
$Json = ConvertTo-Json -InputObject $Queue -Depth 30
$null = ConvertFrom-Json -InputObject $Json -ErrorAction Stop
[System.IO.File]::WriteAllText(
    $QueuePath,
    $Json,
    [System.Text.UTF8Encoding]::new($false)
)
```

The `closeProcesses` array is empty until you have identified processes that the deployment should close. Do not guess process names, architecture, installer switches, or uninstall commands.

## 3. Discover, then explicitly approve

Run Phase 1 for the one package:

```powershell
.\scripts\Check-WingetApp.ps1 -WingetId $WingetId
```

Phase 1 records the WinGet name, publisher, latest version, suggested versioned folder, and discovery status. With an empty `version`, expect `ApprovalRequired`. Review that the manifest is for the intended edition and architecture. If approved by your change process, copy the exact reviewed `discovery.latestVersion` to that entry's top-level `version`, then rerun Phase 1. Discovery never approves a version itself. `UpdateAvailable` also permits an already-approved older version when its exact-version manifest is available and its existing folder ends in that approved version; the proposed newer folder is not used until that version is approved.

For an existing app upgrade, use the same approval step: change only the entry's top-level `version` to the exact reviewed `discovery.latestVersion`, then rerun Phase 1. Do not edit `folderName` or `downloadedArtifact`; Phase 2 uses the Phase 1 `discovery.proposedFolderName` after the approved version is current.

Phase 1 reads the manifest for the exact discovered version and records only fields explicitly present there, including installer type, architecture, scope, hash, `InstallerSwitches.Silent`, Apps-and-Features identity, ProductCode, and display-version candidates. It does not choose a new approved version. A manifest value is a **static candidate**, not proof that the installer accepts the command or creates the expected registry entry.

When an unambiguous selected installer lists a `DisplayVersion` different from the approved package version, Phase 1 also records the exact manifest-backed version mapping. Treat it as a candidate until the VM confirms the installed value. Add other usable candidates with their specific sources and limitations rather than leaving a critical field empty when evidence exists; do not turn an unknown value into an executable placeholder.

Phase 1 prefers the target architecture and requested scope, but can select an x86 installer for an x64 Windows target when no x64 installer matches that scope. When no architecture is configured, a same-version recorded installer hash that uniquely identifies a manifest architecture can identify the architecture for selecting the requested scope; this inference is recorded, not written as an approved setting. If multiple distinct payloads qualify, it can select the exact previously recorded artifact hash for the approved version; otherwise ambiguity requires review. It records the actual architecture and reason without changing the configured target architecture or scope. Phase 2 refreshes missing or inconsistent discovery automatically, requests the selected manifest architecture and installer type from WinGet, and verifies the downloaded SHA-256 against that exact manifest entry. It reads MSI properties read-only through Windows Installer APIs; an MSI `ProductCode`/`ProductVersion` plus Microsoft's documented `msiexec` options can support static install, uninstall, and detection candidates. For EXE installers, Phase 2 carries forward exact manifest evidence and any separately sourced vendor or installer-metadata evidence. It never runs an installer to discover switches or uninstall behavior.

For every command or detection field, store provenance in its `evidence` object: `sourceType`, a specific `source` URL or artifact identity, exact `field`, exact `value`, `staticVerified: true`, `evidenceStatus: "candidate"`, a numeric `confidence`, and a concise `confidenceRationale`. Installer-metadata evidence must also include `installerSha256` matching the current artifact. Confidence is an evidence-quality estimate, not a runtime test; Phase 3 requires at least `0.70` for each required field. Prefer exact-version WinGet manifests and official vendor documentation. Installer-framework documentation (`installer-framework-documentation`) and credible secondary sources (`secondary-source`) may support a clearly labeled candidate when the exact installer technology is identified, but record that source type and explain the inference. Do not count unsourced assumptions or technology-name defaults as evidence.

Before Phase 3, confirm the queue has candidate evidence for all required inputs:

- **Install:** exact arguments and a source type identifying the actual source (`winget-manifest`, `vendor-documentation`, `installer-framework-documentation`, `secondary-source`, `installer-metadata`, or `windows-installer`). WinGet-derived evidence must identify the exact manifest field and version. Installer-derived evidence must include the current installer SHA-256.
- **Uninstall:** an exact command/method and its source. For EXE installers, use official deployment/uninstall documentation or safely extracted, artifact-bound metadata. A registry command first observed by installing in the VM is not onboarding evidence.
- If `psadt.uninstallExe` and `uninstallCommand.commandLine` are both populated, the executable and arguments must agree. Resolve a conflict explicitly; evidence for one command cannot authorize a different legacy override.
- If official vendor documentation explicitly uses the same installer file with an uninstall switch, record that exact command; Phase 3 can package that installer as the uninstaller executable. It rejects other relative executable paths. For a reviewed user-scope deployment, it can also resolve a sourced `%LOCALAPPDATA%\...` uninstaller in that user's context; it rejects traversal outside that directory.
- For an uninstaller documented as residing in the installed application directory, `uninstallCommand.mode: "registeredInstallLocation"` resolves a sourced executable filename against `InstallLocation` in the app's source-backed uninstall registry key. Missing or invalid locations and missing executables fail explicitly; the actual location and command still require VM testing.
- **Detection:** a source-backed candidate registry path, value name, and expected version, with separate evidence for the path and version. Do not guess registry paths or versions. A version mapping must be separately sourced and confidence-qualified. A `DisplayName` candidate must contain the approved version; a generic product name cannot distinguish versions.

Phase 1's `discovery.sourceResearch` and per-app report expose `CandidateEvidenceReady` or `EvidenceNeeded`, each field's evidence status/confidence, `sourcesChecked`, `researchLimitations`, and a `missingFields` checklist. Operator-recorded `sourcesChecked`, `findings`, and `researchLimitations` are preserved when Phase 1 refreshes the exact manifest evidence. This is a static onboarding readiness summary; it does not claim runtime verification. Research additional exact-version vendor material when the manifest is incomplete. If sources conflict or a required value cannot reach the confidence threshold, keep that app blocked and record the conflict/gap rather than fabricating a command.

For operator-supplied EXE evidence, keep the command and evidence value identical. Example structure (replace every example value with the reviewed source):

```json
{
  "installCommand": {
    "commandLine": "setup.exe /vendor-silent",
    "evidence": {
      "sourceType": "vendor-documentation",
      "source": "https://vendor.example/deployment-guide",
      "field": "Silent install arguments",
      "value": "/vendor-silent",
      "staticVerified": true,
      "evidenceStatus": "candidate",
      "confidence": 0.9,
      "confidenceRationale": "The exact-version vendor guide lists this switch; the install has not been run."
    }
  },
  "uninstallCommand": {
    "commandLine": "\"C:\\Program Files\\Vendor\\App\\uninstall.exe\" /quiet",
    "evidence": {
      "sourceType": "vendor-documentation",
      "source": "https://vendor.example/deployment-guide",
      "field": "Silent uninstall command",
      "value": "\"C:\\Program Files\\Vendor\\App\\uninstall.exe\" /quiet",
      "staticVerified": true,
      "evidenceStatus": "candidate",
      "confidence": 0.9,
      "confidenceRationale": "The vendor guide documents the uninstaller and quiet option; removal has not been run."
    }
  },
  "detection": {
    "method": "registry",
    "registryPath": "HKLM:\\SOFTWARE\\Vendor\\Application",
    "valueName": "DisplayVersion",
    "expectedVersion": "1.0.0",
    "evidence": {
      "sourceType": "vendor-documentation",
      "source": "https://vendor.example/deployment-guide",
      "field": "Application detection registry path",
      "value": "HKLM:\\SOFTWARE\\Vendor\\Application",
      "staticVerified": true,
      "evidenceStatus": "candidate",
      "confidence": 0.9,
      "confidenceRationale": "The vendor deployment guide specifies this uninstall registry key; runtime registration is untested."
    },
    "versionEvidence": {
      "sourceType": "vendor-documentation",
      "source": "https://vendor.example/deployment-guide",
      "field": "DisplayVersion value",
      "value": "1.0.0",
      "staticVerified": true,
      "evidenceStatus": "candidate",
      "confidence": 0.9,
      "confidenceRationale": "The version is explicitly listed for this release; runtime registration is untested."
    }
  }
}
```

For `installer-metadata` evidence, include `installerSha256` equal to the current `downloadedArtifact.sha256`. Static candidates must never be labeled runtime-verified. Phase 3 normally checks the complete selected target set before creating or archiving any wrapper; if an app is unready, it blocks the set and prints the missing-evidence checklist. With `-ContinueOnError`, eligible apps can proceed individually, while failures are reported and the batch still ends with an error. Phase 4 applies the same source-type and confidence requirements, and an absent detection entry after a failed installation does not verify uninstallation. Before testing, Phase 4 also checks the wrapper manifest, package contents, and saved command and detection inputs against the current queue. Rebuild older wrappers that lack these freshness inputs or whose inputs or contents changed. A Phase 3 wrapper report is not an installation test.

New wrapper content hashes use ordinal filename ordering, so Windows PowerShell and PowerShell 7 compute the same value. Existing untagged hashes are checked using their legacy ordering, including the other installed PowerShell version when needed; unchanged wrappers retain their verification. If that executable is unavailable and the local legacy hash differs, use the original PowerShell version or rebuild the wrapper. Real content changes still require a rebuild and VM retest.

## 4. Download and validate in order

Run each phase only for the approved app, inspect its result, and stop on errors:

```powershell
.\scripts\Get-WingetAppInstaller.ps1 -WingetId $WingetId
.\scripts\New-PsadtPackage.ps1 -WingetId $WingetId
.\scripts\Invoke-LocalVMValidation.ps1 -WingetId $WingetId
.\scripts\New-IntuneWinPackage.ps1 -WingetId $WingetId
```

Phase 2 sends the approved version as `--version`, the selected manifest architecture as `--architecture`, and the selected installer type when specified. It verifies and records the installer SHA-256 and reports each app as `Downloaded`, `Downloaded (forced)`, or `Reused`, including the version and destination path. A matching, hash-verified artifact for the approved version is reused without invoking WinGet; `-Force` explicitly requests a fresh download but does not bypass integrity checks or delete the only copy of an existing source. A version upgrade archives the previous verified installer under `archive\winget-downloads\<WinGetId>\<timestamp>\` with a `manifest.json` containing its original path, version, filename, size, and SHA-256. Older queue entries without artifact-version metadata use the numeric suffix of their previous `folderName` when available; the manifest labels this as an inference. Only after the new download is hash-verified and the queue update succeeds does Phase 2 remove the old installer from `winget-downloads`; the archive copy is retained. If download or archive verification fails, the old source and queue remain unchanged. If prior artifact integrity cannot be confirmed, Phase 2 stops without overwriting it.

When the artifact version or hash changes, Phase 2 archives the old installer, retains the old PSADT package path/folder as superseded metadata, and invalidates prior VM/build approval. When the same manifest artifact and scope are reused, Phase 2 preserves existing researched detection instead of overwriting it with a discovery candidate. Phase 3 archives the superseded wrapper and its `psadt-package.json` under `archive\psadt-packages\<WinGetId>\<timestamp>-<id>\` before activating the new wrapper. It verifies the archive copy and leaves the original package untouched; a path/copy/verification error blocks replacement. Phase 3 does not archive a current wrapper on a no-op skip. Any stale build output at the new target folder is moved under `archive\stale-builds\<WinGetId>\`. A stale or pre-existing installer folder is never overwritten blindly.

Phase 3 normally performs an all-target preflight before package/archive actions. With `-ContinueOnError`, it instead processes ready targets and lists blocked ones, then exits with an error if any failed. It prints `Skipped/Current`, `Built`, or `Failed`. Rebuilding a wrapper invalidates VM and Intune build evidence; skipping a current wrapper preserves it. Phases 4 and 5 also support `-ContinueOnError`; they report incomplete batches as errors rather than silently claiming success. The full-pipeline orchestrator's `-ContinueOnError` runs each app independently through its eligible phases and reports aggregate failures; an unsafe or unknown VM state stops the batch.

A failure to resolve the approved version or compatible architecture must be investigated; do not substitute the latest version or change scope silently. Phase 4 executes only the prepared candidates: it tests install/uninstall and detection, recording actual pass/fail and unexpected behavior separately from static source evidence. A passing runtime test is the only promotion to runtime-verified; a failed test does not silently rewrite the onboarding inputs. Phase 5 only packages VM-verified entries. Before a live Phase 4 run, confirm the exact VM and checkpoint because validation reverts the lab checkpoint and installs/uninstalls applications. Never run the full queue orchestrator merely to discover one new app.

When only a differently scoped installer is available, Phase 2 reports the mismatch and does not download or reuse it. Obtain a supported source matching the requested scope or explicitly review and configure the intended deployment context, including its detection and validation context. After changing the intended scope, rerun Phases 1 and 2 before wrapping.

In a bulk Phase 2 run, each app's discovery, selection, download, integrity and storage failures are reported while independent apps continue. Phase 2 then fails with a summary if any app was blocked or failed, so the full pipeline does not advance to wrapping.

## 5. Source decisions

Queue versions and verification status change over time. Inspect the current queue and Phase 1 report rather than relying on a historical list; WinGet's `discovery.latestVersion` is discovery-only, not an approved baseline.

- **Vendor support:** Check the vendor's current lifecycle and support information before onboarding an application, even when an installer remains available.
