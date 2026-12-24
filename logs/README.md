# `logs\` — Validation Audit Logs & Configuration Backups

## Purpose

Stores Phase 4 Hyper-V validation audit logs (`vm-validation-yyyyMMdd.log`) and timestamped `.bak` safety backups created prior to modifying `config\apps-queue.json`, `scripts\*.ps1`, or project documentation files.

## Key Files

```text
logs\
├── vm-validation-<yyyyMMdd>.log                       # Daily Phase 4 VM validation audit trail
├── apps-queue-<tag>-<yyyyMMdd-HHmmss>.json.bak        # Point-in-time backups of config\apps-queue.json
└── <ScriptName>-<tag>-<yyyyMMdd-HHmmss>.ps1.bak       # Point-in-time backups of scripts\*.ps1
```

## What the Daily Validation Log Records

Each Phase 4 execution (`scripts\Invoke-LocalVMValidation.ps1`) appends structured audit entries capturing:
- **Test Environment:** Target VM and checkpoint, guest OS build, intended deployment context, PowerShell Direct account, and separately recorded SYSTEM operation and process identities.
- **Install & Detection Evidence:** Silent install exit code (`0` or `3010`), matched registry path (`HKLM:\SOFTWARE\...` or `WOW6432Node`), detected version/display name, and resolved install location.
- **Uninstall & Cleanup Evidence:** Uninstall exit code, observed registry cleanup, and overall `Passed` result. A timeout or missing result is not a pass and guest child processes may remain.

## How to Roll Back from a `.bak` File

If an edit to `config\apps-queue.json` or a PowerShell script needs to be reverted:

```powershell
# Example: Restore config\apps-queue.json from a specific backup
Copy-Item -LiteralPath 'C:\Intune-PSADT4-Pipeline\logs\apps-queue-<tag>-<timestamp>.json.bak' `
          -Destination 'C:\Intune-PSADT4-Pipeline\config\apps-queue.json' -Force
```

## Operating Rules

- **Never delete `vm-validation-*.log` during routine cleanups:** These files provide the audit trail for Phase 4 install, detection, and uninstall tests.
- **Always create a `.bak` file here before modifying `config\apps-queue.json` or `scripts\*.ps1`.**
- **Treat logs and backups as sensitive local data:** They can contain host paths, identities, or deployment evidence and must not be published without review.