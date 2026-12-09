# DeviceGuider architecture

## Vocabulary

| Term | Meaning |
|---|---|
| **Device** | A physical or virtual computing machine. |
| **Workspace (WS)** | A distinct personal or organizational context (for example Home, Acme Corp). Exists independently of Claude or any other provider. |
| **Workspace root** | The device-specific directory containing all workspaces (`C:\Source\Repos` on one device, perhaps `D:\Repos` on another). |
| **Workspace registry** | Portable definitions of workspaces (`workspaces.json` in the user's configuration). Directories are relative to the workspace root. |
| **Engine** | This repository: mechanisms, shared by everyone. |
| **Configuration** | One user's desired state and assets, kept in their own repository. |
| **Device profile** | Machine-specific configuration (`%LOCALAPPDATA%\DeviceGuider\device.json`). |
| **Provider** | An external service associated with a workspace or device (v0.1: Claude Code). |
| **Provisioning** | Establishing desired capabilities. |
| **Maintenance** | Auditing, updating, repairing or retiring capabilities. |
| **Identity contract** | The verified provider identity a workspace environment must present before work is allowed. |

## State separation

| Kind | What | Where | Portable? |
|---|---|---|---|
| **Engine** | Modules, operations, installer | Git: this repository (public) | Yes |
| **Desired state** | Workspace registry, provider definitions, user assets | Git: the user's configuration repository (private) | Yes |
| **Device state** | Workspace root, installed runtime + manifest, profile path, gate state, backups, identity contracts | `%LOCALAPPDATA%\DeviceGuider` | No |
| **Workspace state** | Repositories, documents, CLAUDE.md, project `.claude/` | `<root>\<workspace>` | Per repository |
| **Provider state** | Credentials, sessions, settings, plugins, MCP config | `~/.claude-<ws>` | Never synced through DG |

Credentials and session history are never copied, synchronized or committed. Legacy archives
contain them and are treated as sensitive local data.

### Why identity contracts are device-local
Org ids and email are personal identifiers. The portable definition (`claude.json`)
holds only non-identifying expectations (`authMethod`, `apiProvider`, `subscriptionType`, and
`orgName` where it is an organization name). The device-local contract adds `orgId` and a
SHA-256 of the login email (never the email itself), captured through operator-verified
enrollment on each device. Re-enrolling on a new device is a deliberate, cheap verification
step. If portable org ids are later wanted, they can be added as an optional
`expectedIdentity.orgId` in a private config without changing the mechanism.

## Components

```text
Install.ps1 ──copies──> %LOCALAPPDATA%\DeviceGuider\runtime ─┐
                                                              │ dot-sourced by the profile block
PowerShell profile:  # >>> DeviceGuider >>> ... # <<< DeviceGuider <<<
                                                              │
DeviceGuider.Profile.ps1 ── imports ── Core ── Workspaces ── Claude
                         └─ defines ws-<id>, claude-<ws>, (gate) claude
```

* **DeviceGuider.Core**: install/config locations (`DG_HOME` and `DG_CONFIG_ROOT` overrides),
  atomic JSON I/O, device profile, link-aware path resolution (`Resolve-DGRealPath`), and a
  small **diagnostics registry** (`Register-DGProvider`): each module contributes `dg-status`
  facts and `dg-doctor` checks. Future capabilities (inventory, backup planning) plug in
  the same way.
* **DeviceGuider.Workspaces**: registry validation, resolution against the device root,
  navigation, `ws-status`, `ws-doctor`.
* **DeviceGuider.Claude**: provider configuration, executable resolution (never through
  aliases/functions), launchers, identity contracts, enrollment, legacy retirement.
* **DeviceGuider.Sync**: workspace content across devices: declared repositories
  (`dg-ws-repos`), workspace files from configuration assets with capture back (`dg-ws-files`),
  a commit identity per workspace (`dg-ws-identity`), and `dg-sync`
  ([WorkspaceSync.md](WorkspaceSync.md)).
* **operations/**: explicit, operator-invoked operations that are not provisioning
  (v0.1: `claude/RetireLegacy.ps1`).

### Engine and configuration
The engine is public and holds no one's configuration. Each user keeps a configuration
repository (see [Configuration.md](Configuration.md)); `Install.ps1 -ConfigPath` copies that
configuration folder, whole, into `runtime\config`, so configuration can carry its own
assets (scripts, templates) alongside its JSON. The engine provides **capabilities**; the
configuration **chooses** which to use and supplies the content.

### Installed runtime vs source
The profile loads `%LOCALAPPDATA%\DeviceGuider\runtime`, never a repository, so a dirty or
moved checkout cannot break shells. `runtime\manifest.json` records the version, engine and
configuration paths and commits, and per file its source and SHA-256. `dg-doctor` checks
runtime integrity and reports **source drift**: the engine or configuration changed since
the last install, including new configuration files. The installer stages and validates the new
runtime in a clean `pwsh -NoProfile` before swapping; the replaced runtime is kept as
`runtime.previous` for `Install.ps1 -Rollback`.

### Installer guarantees
* Idempotent. Re-running with no source changes rewrites only the runtime and `installedAt`.
* Profile: one marked block, replaced in place. Content outside it is preserved byte-for-byte,
  including a BOM. A backup is taken before any change. Duplicate blocks stop the installer.
* `device.json`: fields the installer does not own are preserved (for example
  `providers.claude.executable`).
* Claude configuration directories: created if missing, otherwise adopted untouched.
* Never touches the legacy Claude environment, workspace content or credentials.
* `-WhatIf` prints the plan and changes nothing. `-Uninstall` removes only the block and runtime.

## Decisions (v0.1)

| Decision | Rationale |
|---|---|
| PowerShell 7.2+ only | The profile lives under `Documents\PowerShell`; Windows PowerShell 5.1 is not targeted. |
| Launchers are generated functions, not scripts on PATH | Functions see the PowerShell location and pipeline; PATH shims would lose both. Native handles pass through (interactive TUI works). |
| Identity check on every work launch (~0.3 s) | Cheaper than a stale cache; catches logouts and org switches immediately. |
| Work vs recovery vs informational invocations | `auth`, `doctor`, `setup-token` and `--version`/`--help` must work while unauthenticated or mismatched. |
| Location restored after each launch | The launcher changes the process location only for the child; `ws-<id>` is the navigation command. |
| Refuse rather than strip provider-override env vars | Silent stripping would hide operator intent; refusal is explicit and actionable. |
| Errors are terminating (`throw`) and set `$LASTEXITCODE = 1` | Scripts cannot continue as if Claude ran. |
| Gate is a PowerShell function | Non-invasive (the executable is untouched), reversible, honestly documented as not a security boundary. |

## Limitations (v0.1)

* Workspace boundaries are **logical**, for an honest operator, not a sandbox. Claude can
  still read any path its tools are allowed to; settings or MCP files passed explicitly
  (`--settings`, `--mcp-config`, `--plugin-dir`) are not inspected; only `--add-dir` is.
* PowerShell consumes a bare `--` before a function sees its arguments. Quote it (`'--'`)
  to pass it through to Claude.
* Arguments are classified by the first token: `claude-acme --debug auth status` counts as a
  work invocation and requires a valid identity.
* The legacy gate exists only in PowerShell sessions that load DeviceGuider. Other
  programs, other shells and scheduled tasks that run `claude` without `CLAUDE_CONFIG_DIR`
  still use (and may recreate) `~/.claude`.
* The configuration directory of a running Claude process cannot be determined externally,
  so retirement treats every running `claude.exe` as potentially legacy.
* Windows only (paths, `Win32_Process`, junction handling). The module boundaries keep a
  later cross-platform port contained.

## Roadmap

v0.1 deliberately implements only workspace and Claude provisioning. Planned direction:

1. **Standalone discovery & inventory (first version: `tools/Inventory.ps1`, see
   [Inventory.md](Inventory.md)).** A self-contained, read-only script that runs
   on an unhealthy or unprovisioned device (no install, no profile, no network) and writes
   a timestamped inventory bundle: hardware, drivers, Windows configuration, installed
   applications (winget/registry/Store), SDKs and tools, storage volumes and data locations,
   user profile folders, sync clients, credential stores (presence only, never contents).
   It must not depend on the DG runtime; the runtime may later import its output.
   Next: `dg-doctor` facts from the latest bundle, comparing two bundles (drift, reference
   device), and the backup planning that consumes it.
2. **Data preservation & backup planning.** Inventory is not backup. Map data locations to
   backup coverage, find unprotected data, verify restorability. **Reconstruction is gated
   on verified preservation.** First version (v0.7): `dg-health`, see [DeviceHealth.md](DeviceHealth.md):
   repositories, known folders, loose data, encryption and recovery confirmations, with a
   "ready to reformat" verdict. v0.10 adds upkeep: updates, restarts, uptime, disk space and
   health, Defender and the firewall. v0.11 adds stability, Temp size, startup programs and
   battery capacity. v0.12 adds the `devices.json` drop list ("never reinstall", flagged
   at startup). v0.14: per-device thresholds. v0.15: `-Elevated`, readings that need administrator rights in one prompt (BitLocker detail, TPM, Secure Boot, SSD wear, shadow copy writers, restore points). v0.16: Windows version support (a lifecycle table, extendable in configuration), Smart App Control (informational), and a recurring offline-backup confirmation.
3. **Credential recovery planning.** For each provider and account: recovery path, MFA
   factors, where secrets live. Metadata only. First step (v0.7): `dg-health -Confirmed
   AccountRecovery` records the date it was checked by hand.
4. **Application, SDK and tooling provisioning.** Declarative desired state (winget
   manifests, SDK versions) per device role, using the same Discover/Plan/Apply/Verify
   pattern and a provider registration like the diagnostics registry. First version (v0.6):
   `config/devices.json` roles plus workspace `device` sections and `dg-device`, see
   [DeviceManifest.md](DeviceManifest.md); a bootstrap for freshly installed devices; v0.8:
   `dg-device -Upgrade` (manifest items only) and `-Export` to a WinGet Configuration file.
   Next: upgrades for PowerShell modules and .NET tools; DSC v3 resources for Windows settings.
5. **Device reconstruction.** Ordered runbooks from inventory + desired state, reusing the
   installer's verify step, with a known-good reference device to compare against. v0.20:
   workspace content is restored too: declared repositories are cloned, workspace files written
   from configuration assets (and captured back when edited), a commit identity applied per
   workspace folder, and `dg-sync` keeps devices in step ([WorkspaceSync.md](WorkspaceSync.md)).
6. **Drift detection & maintenance.** Scheduled `dg-doctor`-style audits comparing actual
   to desired state, with explicit repair operations.
7. **Further providers.** First version (v0.4): workspace definitions and contexts for the
   Azure CLI and Basecamp CLI, GitHub organization checks, `ws-<id>` workspace shells and the
   read-only `dg-map` ([WorkspaceContexts.md](WorkspaceContexts.md)); v0.5: a Microsoft Edge
   profile per workspace for browser sign-ins (`edge-<ws>`, [BrowserProfiles.md](BrowserProfiles.md)); v0.17: the start page as each profile's new tab (`dg-edge-newtab`, an extension loaded once by hand); v0.18: shared Claude identities, an explicit opt-in (`sharesIdentityWith`) for a second workspace on the same login with its own directory and context ([ClaudeEnvironments.md](ClaudeEnvironments.md#shared-identities-sharesidentitywith)); v0.19: command-line sign-ins open in the workspace's Edge profile (`BROWSER` in contexts, device-code login hints; [BrowserProfiles.md](BrowserProfiles.md#command-line-sign-ins-open-in-the-workspaces-profile)). v0.20: git commit identity
   per workspace (`dg-ws-identity`, from the definition's `git` section). Next: Claude plugin, marketplace and skill provisioning from the definitions. Other
   cloud CLIs and MCP connectors per workspace, following the Claude provider's pattern: portable definition,
   device-local verified identity, launchers that fail safe.

8. **Configuration-driven customizations.** Engine capabilities that apply user-supplied
   assets across devices and environments. First version (v0.3): `claude.json` `provision`
   items and `dg-claude-provision` merge settings (for example a status line script from the
   configuration's assets) into every or selected Claude environment; see
   [Configuration.md](Configuration.md#provisioned-claude-settings-provision). Next: Claude
   plugins and marketplaces, and user skills from assets; then Windows Terminal profiles per
   Claude environment (name, icon from assets or emoji, tab colour, starting directory, launcher
   command), written as a DeviceGuider-owned fragment file under
   `%LOCALAPPDATA%\Microsoft\Windows Terminal\Fragments\DeviceGuider\` so the user's terminal
   settings are never edited. Profile icon and tab colour leave the tab title to Claude Code,
   which uses it for its own activity indicator.
9. **Shared configuration layers.** First version (v0.9): `layers.json` composes shared
   workspace definitions (a team's repository) under a person's own configuration at install time,
   with drift reported per input ([Configuration.md](Configuration.md#configuration-layers-layersjson)).
   Next: layered device roles and assets.

Expected structure growth: `modules/DeviceGuider.Inventory`, `modules/DeviceGuider.Backup`,
`operations/<area>/`, and a standalone `tools/Inventory.ps1` that does not import the runtime.

## Extension model

New capabilities follow one pattern so the system can grow in many directions without
special cases:

| Piece | Where | Rule |
|---|---|---|
| Mechanism | `modules/DeviceGuider.<Area>/` | Generic; no user-specific values |
| Desired state | new section or file in the user's configuration (`<area>.json`), plus assets | Optional: a capability with no configuration does nothing |
| Diagnostics | `Register-DGProvider -Status -Doctor` in the module | Appears in `dg-status` / `dg-doctor` automatically |
| Commands | generated in the session loader from configuration, or exported functions | `dg-<area>-*` for system commands |
| One-off or destructive work | `operations/<area>/*.ps1` | Explicit, `-WhatIf`, refuses unless preconditions hold |
| Device-local facts (identities, state) | `%LOCALAPPDATA%\DeviceGuider\<area>\` | Never in Git |
| Tests | `tests/<Area>.Tests.ps1` with sandboxes and mocks | Hermetic; use `examples/config` as the fixture |

Every capability keeps Discover > Plan > Apply > Verify, adopts existing valid state, and
separates provisioning from retirement.
