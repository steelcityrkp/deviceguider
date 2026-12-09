# Configuration

DeviceGuider separates the **engine** (this public repository) from each user's
**configuration** (their own repository, usually private). The engine provides capabilities;
your configuration decides which ones you use and supplies your own content.

## Setting up your configuration repository

```powershell
mkdir my-deviceguider-config; cd my-deviceguider-config; git init
Copy-Item <path to deviceguider>\examples\config .\config -Recurse
# edit config\workspaces.json and config\claude.json
git add -A; git commit -m "My DeviceGuider configuration"
# push to a PRIVATE remote
```

A suggested layout:

```text
my-deviceguider-config/
  README.md          what this configuration is, for whom
  config/            what Install.ps1 -ConfigPath points at (copied whole into the runtime)
    workspaces.json
    claude.json
    workspaces/      optional: one definition per workspace (see WorkspaceContexts.md)
    assets/          optional: your own scripts/files that configuration references
  notes/             optional: your own runbooks, provisioning notes, decisions (not installed)
```

Install with `.\Install.ps1 -ConfigPath <repo>\config -WorkspaceRoot <root>`. The path is
recorded in `device.json`, so updates are just `.\Install.ps1`. `dg-doctor` reports when the
engine **or** the configuration has changed since the last install ("Source drift").

## What goes where

| In your configuration | In the engine |
|---|---|
| Which workspaces exist, their names and directories | How workspaces are resolved, navigated and checked |
| Which Claude environments exist, their commands, directories, expected plan type | Launchers, identity contracts, retirement tooling |
| Your own assets (for example a custom status line script) and the choice to use them | The capability to provision such assets (added as features are built) |
| Notes and decisions specific to you | Generic documentation |

Rule of thumb: if two people would write it differently, it belongs in configuration. If it
is a mechanism, it belongs in the engine.

## Workspace definitions

`config/workspaces/<id>.json` describes what a workspace needs (Claude connectors, plugins and
skills; Azure directory; GitHub organizations; Basecamp account) by name and id, and switches
those tools to per-workspace login stores. See [WorkspaceContexts.md](WorkspaceContexts.md).
Its optional `device` section lists the workspace's own apps and tools. Its optional
`repositories`, `files` and `git` sections list the workspace's git repositories and the files that
live in its folder but in no repository (for example a root `CLAUDE.md`, kept under `assets`), and
its commit identity, so
a new device gets them and your devices stay in step: see [WorkspaceSync.md](WorkspaceSync.md).

## Device manifest

`config/devices.json` lists the apps, tools and settings by role (`base` on every device, others
chosen per device with `dg-device-roles`). See [DeviceManifest.md](DeviceManifest.md).

## Never in configuration

Credentials, tokens, org ids, login emails or session data. (One exception: a workspace's commit
email, `git.userEmail`, which every pushed commit publishes anyway; see
[WorkspaceSync.md](WorkspaceSync.md).) The installer refuses a configuration
folder whose JSON contains credential-like keys (`accessToken`, `refreshToken`, `apiKey`,
`oauthAccount`). Identity contracts (org ids) are enrolled per device and stay in
`%LOCALAPPDATA%\DeviceGuider\identities`.

## `workspaces.json`

```json
{
  "schemaVersion": 1,
  "workspaces": [
    { "id": "home", "name": "Home", "directory": "Home", "type": "personal" }
  ]
}
```

| Field | Rules |
|---|---|
| `id` | lowercase letters, digits, `-`; unique; becomes `ws-<id>` |
| `name` | display name |
| `directory` | a single directory name under the device's workspace root; unique |
| `type` | `personal` or `organization` |
| `description` | optional |

## `claude.json`

Start from `examples/config/claude.json`; normally you edit only `environments`.

| Field | Meaning |
|---|---|
| `environments[].workspace` | workspace id this environment belongs to (one per workspace) |
| `environments[].command` | launcher name, for example `claude-home` (never `claude`) |
| `environments[].subscription` | display label |
| `environments[].configDirectory` | Claude configuration directory, for example `~/.claude-home`; unique, outside the workspace root, never `~/.claude` |
| `environments[].expectedIdentity` | non-identifying expectations every login must meet: `authMethod`, `apiProvider`, `subscriptionType`, optional `orgName` (omit it if the name is private) |
| `environments[].sharesIdentityWith` | optional: another environment's workspace id whose enrolled identity this environment shares (same login and org, own directory and context). Not its own, not unknown, not one that shares in turn; the `configDirectory` stays unique. See [ClaudeEnvironments.md](ClaudeEnvironments.md#shared-identities-sharesidentitywith) |
| `recoveryCommands`, `informationalArguments`, `subcommands` | how launcher invocations are classified; keep the example's values unless Claude Code changes |
| `guardedEnvironmentVariables` | variables that make launchers refuse work, because they would bypass the workspace login |
| `legacy.paths` | the unqualified Claude environment, for retirement |
| `provision` | optional: settings applied to the environments' `settings.json` by `dg-claude-provision` (below) |

### Provisioned Claude settings (`provision`)

Each item merges top-level keys into the user `settings.json` of the environments it names:

```json
"provision": [
  {
    "id": "statusline",
    "environments": "*",
    "settings": {
      "statusLine": { "type": "command", "command": "pwsh -NoProfile -File \"{assets}/claude/statusline.ps1\"", "padding": 0 }
    }
  },
  { "id": "acme-prefs", "environments": ["acme"], "settings": { "theme": "dark" } }
]
```

| Field | Rules |
|---|---|
| `id` | lowercase letters, digits, `-`; unique |
| `environments` | `"*"` (every environment) or a list of workspace ids |
| `settings` | top-level `settings.json` keys and their values. A key may be set by only one item per environment. Credential and login settings (`apiKeyHelper`, `awsAuthRefresh`, `awsCredentialExport`, `gcpAuthRefresh`, `forceLoginMethod`, `forceLoginOrgUUID`, `otelHeadersHelper`) and guarded variables in `env` are refused |

String values may use two placeholders, expanded with forward slashes:
`{assets}` is the installed copy of your configuration's `assets` folder (so scripts update with
`Install.ps1`), and `{configDirectory}` is the environment's Claude configuration directory.
Every `{assets}/<path>` must exist (no spaces, no `..`); `Install.ps1` refuses the configuration
otherwise.

`dg-claude-provision` (`-WhatIf` first) applies them and `dg-doctor` reports drift. It never
overwrites silently: it adds missing keys, updates keys still holding the value it last applied,
and removes keys it applied once you delete them from the configuration. A value you changed by
hand is reported as a conflict and kept, unless you pass `-Force`. `settings.json` is edited in
place (every other key keeps its exact text) and backed up to
`%LOCALAPPDATA%\DeviceGuider\backups\claude` before each change; what DeviceGuider applied is
recorded in `%LOCALAPPDATA%\DeviceGuider\claude\provisioned.json`.

Project settings (`.claude/settings.json` in a repository) take precedence over these user
settings, so a repository that defines its own status line keeps it.

## Sharing with others

Each person keeps their own configuration repository and installs the same engine. Nothing in
one person's configuration or device state is needed by anyone else.

### Configuration layers (`layers.json`)

When several people work for the same organization, its workspace definition can be shared
instead of copied. These parts are the same for everyone:
- its Azure tenant, GitHub organizations and Basecamp account;
- its Claude connectors and plugins;
- its device items.

The organization keeps them in a **layer**: a folder (normally its own repository) with
`workspaces/<id>.json` files. Each person adds the layer to their own configuration:

```json
// config/layers.json in your own configuration repository
{
  "schemaVersion": 1,
  "layers": [
    { "name": "acme", "path": "..\\..\\acme-deviceguider-shared\\config", "workspaces": ["acme"] }
  ]
}
```

- **`path`:** relative to your `config` folder, absolute, or starting with `~`. Clone the layer's
  repository first.
- **`workspaces`:** which of the layer's definitions you use. Each must be in your own
  `workspaces.json`. Where a workspace lives on your devices stays your choice. A workspace can
  come from one layer only.
- **Your own sections on top:** if you also have `workspaces/<id>.json`, each section in it
  (for example `device` or `browser`) **replaces** the layer's section of the same name. Sections
  you don't write come from the layer.
- **When it's applied:** `Install.ps1` composes the definitions when it installs. Install again
  after pulling a layer's changes. `dg-doctor` lists the layers, and its *Source drift* check
  warns when a layer or your own file has changed since the last install.
- **Same rules as your own configuration:** a layer holds no credentials (Install refuses one
  that seems to), only names and ids.
