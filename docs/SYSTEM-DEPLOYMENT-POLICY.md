# System-only silent deployment policy

Applications are Intune Win32 system-context deployments by default. The package
must install and remove without presenting UI or requiring interaction.
`installBehavior` and the selected WinGet installer are therefore normally
machine-scope, and Phase 3 builds PSADT packages using silent deployment mode.

An application may be a user-context exception only when its queue entry explicitly
sets both `deploymentContext: "user"` and `installBehavior: "user"`. Its selected
installer must also be user-scope and its detection must be evaluated in that
user's registry/profile. Phase 4 does not implement a user-session validator and Phase 5 blocks such exceptions until appropriate evidence support exists.

An installer marked `scope: user` is not a system deployment candidate. It is
not safe to change the queue field to `system` or assume elevation converts the
installer's scope. The WinGet client documents that `--scope machine` is a
requirement that can yield no eligible installer when a package only provides a
user installer. Those entries must be replaced with a publisher-supported
machine installer or retained as policy-incompatible until one exists.

For update-resilient packaging, the queue must keep **strategy** separate from
the resolved, versioned artifact:

- install from the current package `Files` directory rather than a downloaded
  filename hardcoded outside the wrapper;
- resolve MSI uninstall through the ProductCode extracted from the exact MSI;
- use an evidence-backed EXE uninstall command for the exact artifact, including a packaged installer only when its uninstall behavior is supported;
- bind detection to a supported registry location and validate it in the clean VM after each artifact change; file detection is not currently supported.

`QueueContract.ps1` rejects any disagreement between `deploymentContext`,
`installBehavior`, and the selected artifact scope before a later phase can
promote it.
