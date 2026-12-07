# Changelog

What changed in each DeviceGuider engine version, newest first. The version is in `VERSION`;
each version's commit is tagged `v<version>` (for example `v0.19.0`). Entries before v0.19 were
written afterwards from the commit history.

## 0.19.0 (2026-12-07): command-line sign-ins open in the workspace's Edge profile

- **Contexts set `BROWSER`.** `ws-<id>` and `claude-<ws>` set it to Edge in the workspace's own
  profile (`"<msedge.exe>" --profile-directory="<folder>"`), only when the workspace has a
  `browser` section and its profile exists on this device; otherwise it is cleared. So
  `claude-<ws> auth login` opens claude.ai in the right profile, no longer in Edge's last used
  one. `ws-leave` clears it; `claude-<ws>` restores the shell's own value afterwards.
- **Device-code login hints.** The Azure and Basecamp CLIs ignore `BROWSER` (checked). For a
  workspace with an Edge profile, `dg-map`/`dg-doctor` now suggest
  `edge-<ws> https://microsoft.com/devicelogin; az login --tenant <id> --use-device-code`, and
  `basecamp ... --device-code` with the printed link opened by `edge-<ws>`. Workspaces without a
  `browser` section keep the plain commands.
- `Register-DGContextVariable`: a provider module can supply a context variable per workspace (the
  Browser module supplies `BROWSER`); a resolver that fails clears its variable and never stops a
  context.
- Docs: BrowserProfiles.md "Command-line sign-ins open in the workspace's profile",
  WorkspaceContexts.md, ClaudeEnvironments.md. This changelog, and a tag on every version commit.
- 3 new tests; the mock Claude records `BROWSER`.

## 0.18.0 (2026-12-07): shared Claude identities

- `claude.json` environments may set `sharesIdentityWith: "<workspace>"`: a second workspace on
  the same login, with its own folder, configuration directory and context. Enrollment and
  validation accept the org enrolled for that workspace (the owner), and only that one; the login
  must also match the owner's contract (org, plan, auth method, API provider, email hash). Any
  other org is still a `Mismatch`. The owner must be enrolled first.
- Validation refuses an unknown target, a share with itself, chains and cycles (one level deep),
  and a shared configuration directory.
- `dg-claude-status`, `dg-doctor` and `dg-map` show "shares identity with ..." / "identity shared
  with ..." as intended, never as a warning. 10 new tests.

## 0.17.1 (2026-12-06)

- `dg-edge-provision` keeps managing Start menu shortcuts that Edge rewrote in its own form
  (profile folder unquoted, plus `--source-shortcut-location`).

## 0.17.0 (2026-12-06): the start page as each profile's new tab

- `dg-edge-newtab` builds a small extension per workspace whose new tab page is the start page;
  loaded by hand once per profile (Load unpacked). `dg-edge-provision` keeps it in step.
- `dg-map`/`dg-doctor`: an "Edge new tab" row (loaded and current, not loaded, an older copy from
  another folder, turned off, out of date).

## 0.16.0 (2026-12-06): Windows version support, Smart App Control, offline backup

- `dg-health`: Windows version and edition against a lifecycle table of end-of-updates dates
  (extendable with `devices.json` `windowsLifecycle`); Smart App Control state (information
  only); a recurring offline-backup confirmation (`dg-health -Confirmed OfflineBackup`).

## 0.15.0 (2026-12-05)

- `dg-health -Elevated`: BitLocker detail, TPM, Secure Boot, SSD wear, shadow copy writers and
  restore points, in one administrator prompt.

## 0.14.0 (2026-12-05)

- Per-device `dg-health` thresholds: `dg-health-config -Threshold @{ ... }`, kept in
  `device.json`; unknown names and non-positive values are refused.

## 0.13.0 (2026-12-05)

- `dg-device -Upgrade` also covers PowerShell modules (PowerShell Gallery) and .NET global tools
  (nuget.org).

## 0.12.0 (2026-12-05)

- The `devices.json` drop list: items never to (re)install; `dg-health` reports dropped programs
  that still start at sign-in. DeviceGuider never removes anything itself.

## 0.11.0 (2026-12-05): dg-health phase 3

- Unexpected shutdowns and application crashes, Temp folder size, startup programs, battery
  capacity. None of them change the "Ready to reformat" verdict.

## 0.10.0 (2026-12-05): dg-health phase 2, upkeep

- Updates and failed updates, pending restart, uptime, free space, disk health, Microsoft
  Defender, firewall profiles; all without administrator rights.

## 0.9.0 (2026-12-05): configuration layers

- `config/layers.json` composes shared workspace definitions (for example an organization's
  repository) under a person's own configuration at install time; your own sections replace the
  layer's. `dg-doctor` lists layers and reports their drift.

## 0.8.0 (2026-12-05)

- `dg-device -Upgrade` (manifest items with a newer version) and `-Export <file>` (a WinGet
  Configuration file).

## 0.7.0 (2026-12-05): dg-health, device health phase 1

- Would anything be lost if this device were reformatted today? Repositories, known folders,
  loose data, BitLocker, dated confirmations and a "Ready to reformat" verdict. `-Record` saves a
  snapshot for `dg-map` and `dg-doctor`.

## 0.6.0 (2026-12-05): device manifest and dg-device

- `config/devices.json` roles plus each workspace definition's `device` section; `dg-device`
  installs only what is missing (winget, PowerShell modules, npm and .NET tools, install commands,
  Windows and git settings), never removes. `dg-device-roles`.
- Later on 0.6.0: `tools/Bootstrap.ps1` for new devices (standalone, Windows PowerShell 5.1);
  device items can be limited to roles.

## 0.5.0 (2026-12-05): an Edge profile per workspace

- Workspace definitions gain a `browser` section. `edge-<ws>`, `dg-edge-provision` (profiles,
  start pages, Start menu shortcuts; never changes an existing profile), `dg-edge-adopt`.
  `dg-map`/`dg-doctor` Edge rows.

## 0.4.0 (2026-12-03): workspace definitions, contexts and dg-map

- `config/workspaces/<id>.json`: Claude connectors, plugins, marketplaces and skills; Azure
  directory; GitHub organizations; Basecamp account.
- Contexts: `DG_WORKSPACE`, `AZURE_CONFIG_DIR`, `BASECAMP_PROFILE`; `ws-<id>`, `ws-leave`;
  `claude-<ws>` starts Claude with the whole context. Read-only login checks in `dg-doctor`.
- `dg-map`: workspaces against services, with a to-do list of exact commands.
- Later on 0.4.0: Basecamp profile creation inside a context, Azure directory name fallback,
  refreshable Basecamp tokens count as signed in, dot-folders ignored among Claude skills.

## 0.3.0 (2026-12-03): provisioned Claude settings

- `claude.json` `provision` items and `dg-claude-provision`: merge settings (for example a status
  line from the configuration's assets) into Claude environments; never overwrites silently.

## 0.2.0 (2026-12-03): standalone device inventory

- `tools/Inventory.ps1`: read-only, offline by default, Windows PowerShell 5.1 compatible;
  never reads secret contents.

## 0.1.0 (2026-12-02): workspace and Claude provisioning

- `Install.ps1` (Discover, Plan, Apply, Verify; `-WhatIf`, `-Rollback`, `-Uninstall`), workspaces
  (`ws-status`, `ws-doctor`, `ws-<id>`), `claude-<ws>` launchers with isolated configuration
  directories, device-local identity contracts (`dg-claude-enroll`), legacy retirement,
  `dg-status`, `dg-doctor`, `dg-claude-status`. MIT license.
