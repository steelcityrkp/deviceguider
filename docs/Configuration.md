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

## Never in configuration

Credentials, tokens, org ids, emails or session data. The installer refuses a configuration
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
| `recoveryCommands`, `informationalArguments`, `subcommands` | how launcher invocations are classified; keep the example's values unless Claude Code changes |
| `guardedEnvironmentVariables` | variables that make launchers refuse work, because they would bypass the workspace login |
| `legacy.paths` | the unqualified Claude environment, for retirement |

## Sharing with others

Each person keeps their own configuration repository and installs the same engine. Nothing in
one person's configuration or device state is needed by anyone else. Shared configuration
layers (for example a team definition several people include) are a possible future feature;
today, copy what you want to share.
