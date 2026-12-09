# DeviceGuider

DeviceGuider (DG) is a system for provisioning, configuring, auditing, maintaining,
preserving and reconstructing your computing devices across personal and organizational
**workspaces**: software development, business operations, accounting, finance, journaling,
research, creative work and more.

**v0.1 (Workspace and Claude Provisioning)** sets up portable workspace definitions, one
isolated Claude Code environment per workspace with verified identity contracts, diagnostics,
and an explicit way to retire the legacy unqualified `claude` environment.

> Status: early and Windows-only (PowerShell 7.2+). The scope will grow; see the
> [roadmap](docs/Architecture.md#roadmap).

## Engine and configuration

DeviceGuider is split in two:

| | What | Where |
|---|---|---|
| **Engine** | This repository: modules, installer, operations, tests, docs | public |
| **Configuration** | *Your* workspaces, Claude environments, and any assets your setup uses | your own (private) repository |

The engine never contains anyone's configuration. You keep yours in a repository of your own,
starting from [`examples/config`](examples/config), and point the installer at it.
See [docs/Configuration.md](docs/Configuration.md).

## Quick start

```powershell
# 1. Get the engine and create your configuration (once).
git clone https://github.com/steelcityrkp/deviceguider.git
mkdir my-deviceguider-config
Copy-Item deviceguider\examples\config my-deviceguider-config\config -Recurse
# edit my-deviceguider-config\config\workspaces.json and claude.json, then commit them privately

# 2. Install on this device.
cd deviceguider
.\Test.ps1                                                   # optional: sandboxed test suite
.\Install.ps1 -ConfigPath ..\my-deviceguider-config\config -WorkspaceRoot 'C:\Source\Repos' -WhatIf
.\Install.ps1 -ConfigPath ..\my-deviceguider-config\config -WorkspaceRoot 'C:\Source\Repos'

# 3. Open a new PowerShell 7 session.
dg-doctor
```

On another device, only the root changes: `-WorkspaceRoot 'D:\Repos'`. Later updates are just
`.\Install.ps1`, which reuses the recorded configuration path and workspace root.

Then authenticate and enroll each Claude environment:
[docs/ClaudeEnvironments.md](docs/ClaudeEnvironments.md#authenticate-and-enroll).

## Commands

Commands named `<id>` / `<ws>` are generated from your configuration (the example
configuration produces `ws-home`, `claude-acme`, and so on).

| Command | Purpose |
|---|---|
| `dg-status` | Device, runtime and provider summary |
| `dg-doctor` | Full diagnostics (runtime integrity, engine/configuration drift, device profile, workspaces, Claude identities, legacy state). `-SkipIdentity` avoids calling Claude |
| `ws-status` | Workspaces on this device (`*` marks the current one) |
| `ws-doctor` | Workspace diagnostics (missing directories, links, nesting) |
| `ws-<id>` | Go to a workspace root and switch the shell to its logins (prompt shows `[<id>]`): [docs/WorkspaceContexts.md](docs/WorkspaceContexts.md) |
| `ws-leave` | Clear the workspace context in this shell |
| `dg-map` | Every workspace against every service (Claude login, settings, plugins, skills, connectors, Edge profile and extensions, Azure, Basecamp, GitHub): wanted vs. this device, then what to do. `-Html -Open` for a local page, `-Connectors` to check claude.ai connectors |
| `claude-<ws>` | Claude Code in the workspace's own configuration directory and context (its Azure CLI and Basecamp CLI logins); all native arguments are forwarded |
| `edge-<ws> [url]` | Microsoft Edge in the workspace's own profile (its own sign-ins to claude.ai, Basecamp, the Azure portal...), at its start page or the given address: [docs/BrowserProfiles.md](docs/BrowserProfiles.md) |
| `dg-edge-provision` | Create missing workspace Edge profiles (named), their start pages and Start menu shortcuts; never changes an existing profile. `-WhatIf` shows the plan |
| `dg-edge-adopt <ws> <profile>` | Assign an existing Edge profile (for example `Default`) to a workspace on this device |
| `dg-edge-newtab [ws] [-Open]` | Build an extension that shows the workspace's start page on every new tab; loaded by hand once per profile (`edge://extensions` > Load unpacked) |
| `dg-device` | Install the apps, tools and settings this device's manifest wants and it lacks (roles + workspaces); never removes. `-Upgrade` also upgrades manifest items with a newer version, `-Export <file>` writes a WinGet Configuration file, `-WhatIf` shows the plan: [docs/DeviceManifest.md](docs/DeviceManifest.md) |
| `dg-device-roles <role>` | Choose this device's roles from `devices.json` (`base` is implied) |
| `dg-health` | Would anything be lost if this device were reformatted today? Repositories, known folders, loose data, encryption, recovery confirmations; a `Ready to reformat` verdict. Also upkeep: updates, restarts, disk, Defender, firewall, stability, Temp, startup, battery. `-Elevated` adds BitLocker detail, TPM, Secure Boot, SSD wear and shadow copies in one admin prompt. `-Record` saves a snapshot for `dg-map`: [docs/DeviceHealth.md](docs/DeviceHealth.md) |
| `dg-ws-repos [ws]` | Clone the repositories the workspace definitions list and this device lacks; never changes an existing checkout. `-Pull` fast-forwards clean ones, `-Discover <ws>` writes the list from what is here: [docs/WorkspaceSync.md](docs/WorkspaceSync.md) |
| `dg-ws-files [ws]` | Keep workspace files outside any repository (a workspace's root `CLAUDE.md`) in step with the configuration's assets; never overwrites an edit made here. `-Capture` copies such an edit into the configuration checkout to commit |
| `dg-ws-identity` | The commit email for each workspace's repositories, from the definition's `git` section (`-Apply`) or set on one device (`<ws> -Email <address>`); applied by folder with `includeIf` |
| `dg-sync` | Catch this device up: pull engine and configuration, test, install, then `dg-ws-repos`, `dg-ws-files` and the identities. `-Repositories` also pulls every declared repository |
| `dg-health-config` | This device's health choices (which workspaces' repositories to check, folders to ignore) |
| `dg-claude-status` | Each Claude environment's identity state |
| `dg-claude-enroll <ws>` | Verify and record a workspace's Claude identity contract |
| `dg-claude-provision` | Apply the configuration's `provision` settings (for example a shared status line) to each Claude environment's `settings.json`. `-WhatIf` shows the plan, `-Workspace <ws>` limits it, `-Force` overwrites values changed by hand (a backup is kept) |
| `tools\Inventory.ps1` | Standalone, read-only device inventory (hardware, drivers, Windows, software, dev tools, storage, data locations, sync clients, credential-store presence). Runs without DeviceGuider installed, in Windows PowerShell 5.1 or 7: [docs/Inventory.md](docs/Inventory.md) |
| `tools\Bootstrap.ps1` | Sets up a freshly installed device, or updates an existing one: PowerShell 7, Git and Claude Code, the engine and configuration clones, `Install.ps1`, `dg-device`, then the workspace repositories and files. Safe to re-run: [docs/DeviceOnboarding.md](docs/DeviceOnboarding.md#new-device-bootstrap) |
| `tools\New-SetupAnswerFile.ps1 -UserName <name> -OutputPath <usb>` | Writes an `autounattend.xml` for a Windows install USB: setup creates a local account with that name (so the profile folder `C:\Users\<name>`), then you link the Microsoft account. Disk choice stays interactive. Standalone, Windows PowerShell 5.1: [docs/DeviceManifest.md](docs/DeviceManifest.md#the-profile-folder-and-onedrive-folders) |
| `operations\claude\RetireLegacy.ps1 -Action ...` | Audit / Archive / Gate / Ungate / Purge / Restore the legacy `~/.claude` environment. Runbook: [docs/LegacyRetirement.md](docs/LegacyRetirement.md) |

## Repository layout

```text
Install.ps1                 installer (Discover > Plan > Apply > Verify; -WhatIf, -Rollback, -Uninstall)
Test.ps1                    Pester 5 test runner (sandboxed, mock claude.exe)
VERSION                     engine version (each version's commit is tagged v<version>)
CHANGELOG.md                what changed in each version
DeviceGuider.Profile.ps1    session loader, dot-sourced from the installed runtime by the profile block
examples/config/            example configuration to copy into your own repository (also the test fixture)
modules/DeviceGuider.Core        locations, JSON, device profile, link-aware paths, diagnostics registry
modules/DeviceGuider.Workspaces  workspace registry, navigation, ws-status/ws-doctor
modules/DeviceGuider.Context     workspace definitions, contexts (ws-<id>, ws-leave), login checks
modules/DeviceGuider.Claude      launchers, identity contracts, provisioned settings, legacy retirement
modules/DeviceGuider.Browser     Edge profile per workspace: edge-<ws>, dg-edge-provision, dg-edge-adopt, dg-edge-newtab
modules/DeviceGuider.Device      Device manifest: dg-device, dg-device-roles
modules/DeviceGuider.Health      Device health: dg-health, dg-health-config
modules/DeviceGuider.Map         dg-map: workspaces x services, terminal grid and local HTML page
operations/claude/RetireLegacy.ps1  explicit legacy retirement operation
tools/Inventory.ps1         standalone device inventory (no runtime dependency; Windows PowerShell 5.1+)
tools/Bootstrap.ps1         new-device setup: prerequisites, clones, Install.ps1, dg-device (Windows PowerShell 5.1+)
tools/New-SetupAnswerFile.ps1  Windows setup answer file: local account, chosen profile folder name (Windows PowerShell 5.1+)
tests/                      Pester tests + mock Claude executable source
docs/                       Architecture, Configuration, DeviceOnboarding, ClaudeEnvironments, WorkspaceContexts, BrowserProfiles, DeviceManifest, DeviceHealth, LegacyRetirement, Inventory
```

## Where state lives

| State | Location | In Git? |
|---|---|---|
| Engine | this repository | public |
| Desired state (your configuration) | your configuration repository | private |
| Installed runtime (engine + configuration copy) | `%LOCALAPPDATA%\DeviceGuider\runtime` (+ `runtime.previous`) | no |
| Device state | `%LOCALAPPDATA%\DeviceGuider\device.json`, `state\`, `backups\` | no |
| Identity contracts | `%LOCALAPPDATA%\DeviceGuider\identities\claude.json` | no |
| Provider state (credentials, sessions) | `~/.claude-<ws>` per workspace | **never** |
| Legacy archives (sensitive) | `%LOCALAPPDATA%\DeviceGuider\archives\` | **never** |
| Inventory bundles (private) | `%LOCALAPPDATA%\DeviceGuider\inventory\` or external media | **never** |
| Workspace content | `<WorkspaceRoot>\<directory>` | per repository |

## Requirements

Windows, PowerShell 7.2+, Git, and the Claude Code native build on `PATH`. Pester 5.5+ to run
the tests.

## License

[MIT](LICENSE)
