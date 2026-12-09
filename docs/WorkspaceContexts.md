# Workspace definitions, contexts and the workspace map

Different workspaces often mean different logins to the same tools: another Claude account,
another Azure directory signed in with the same Microsoft account, another Basecamp account,
another GitHub organization. DeviceGuider keeps them apart without ever holding a credential:
**each tool keeps its own login in its own store; DeviceGuider selects the store per workspace
and reports who is signed in where.**

## Layers

| Layer | Holds | Where | Shared? |
|---|---|---|---|
| Engine | How each tool is separated, checked and reported | this repository (public) | everyone runs the same engine |
| Workspace definition | What a workspace needs: Claude connectors, plugins and skills; Azure directory; GitHub organizations; Basecamp account. Names and ids, no people | `config/workspaces/<id>.json` | written once per workspace; later shareable between the people in it |
| Personal configuration | Which workspaces you are in, your launchers, your preferences (status line, theme) | the rest of your configuration repository | no |
| Device | Each tool's login store (credentials), Claude identity contracts, provisioning state | `%LOCALAPPDATA%\DeviceGuider`, `~/.claude-<ws>`, `~/.azure-<ws>`, the Basecamp CLI's keyring | never in Git |

Ids (tenant, subscription, account) are not credentials and are allowed in workspace
definitions: they are more durable than names and the same for everyone in the workspace. Never
put tokens, secrets or personal emails there (the installer refuses credential-like keys).
Keep definitions in a private repository.

## Workspace definitions

One optional file per workspace, named after its id. Every section is optional; a section that
is present switches that tool to a per-workspace login store.

```json
{
  "schemaVersion": 1,
  "workspace": "acme",
  "claude": {
    "connectors": ["Gmail", "QuickBooks"],
    "marketplaces": [ { "name": "example-tools", "source": "github:example/claude-plugins" } ],
    "plugins": ["example-cli@example-tools"],
    "skills": []
  },
  "azure": { "tenantId": "<guid>", "tenantName": "Acme Corp", "subscriptionId": "<guid>", "subscriptionName": "Acme-Production" },
  "github": { "orgs": ["acme-corp"] },
  "basecamp": { "profile": "acme", "accountId": "1000001", "accountName": "Acme Corp" },
  "browser": { "profileName": "Acme Corp", "extensions": [ { "name": "Claude", "id": "fcoeoabgfenejglbffodgkkbkcdhcgfn" } ] }
}
```

| Section | Field | Meaning |
|---|---|---|
| `claude` | `connectors` | claude.ai connectors the workspace's Claude account should have, by the name `claude-<ws> mcp list` shows (matched by substring) |
| | `marketplaces`, `plugins`, `skills` | Claude Code plugins (`name@marketplace`), their marketplaces (`github:<owner>/<repo>`) and user skills the environment should have |
| `azure` | `configDirectory` | the Azure CLI login store for this workspace (default `~/.azure-<id>`; never the shared `~/.azure`) |
| | `tenantId`, `tenantName`, `subscriptionId`, `subscriptionName` | the expected directory and default subscription (ids are checked; names are labels) |
| `github` | `orgs`, optional `login` | organizations the (shared) GitHub CLI account must be an active member of |
| `basecamp` | `profile` | the Basecamp CLI profile for this workspace (default: the workspace id) |
| | `accountId`, `accountName` | the expected Basecamp account |
| `browser` | `profileName`, `extensions`, `links` | the workspace's own Microsoft Edge profile, its expected extensions and start-page links: [BrowserProfiles.md](BrowserProfiles.md) |
| `device` | `items` | the workspace's own apps and tools: [DeviceManifest.md](DeviceManifest.md) |
| `repositories` | `url`, optional `directory` | the git repositories the workspace holds; `dg-ws-repos` clones missing ones: [WorkspaceSync.md](WorkspaceSync.md) |
| `files` | `path`, `source` | files in the workspace folder but in no repository (a root `CLAUDE.md`), from your configuration's assets; `dg-ws-files` keeps them in step: [WorkspaceSync.md](WorkspaceSync.md) |
| `git` | `userEmail`, optional `userName` | the commit identity for the workspace's repositories on every device (`dg-ws-identity -Apply`): [WorkspaceSync.md](WorkspaceSync.md) |

Unknown ids can be left out at first: `dg-map` reports what the login actually uses, so you can
record it after the first sign-in.

## Contexts

A workspace context is the set of environment variables that points each tool at the
workspace's own store:

| Variable | Set from | Effect |
|---|---|---|
| `DG_WORKSPACE` | always | the active workspace (prompt, scripts) |
| `CLAUDE_CONFIG_DIR` | `claude.json` | Claude Code login and settings (launchers only) |
| `AZURE_CONFIG_DIR` | `azure` section | Azure CLI login, default subscription and extensions |
| `BASECAMP_PROFILE` | `basecamp` section | Basecamp CLI profile (its own OAuth credentials) |
| `BROWSER` | `browser` section, once its Edge profile exists | the browser that tools honouring `BROWSER` (Claude Code) open for sign-ins: Edge in the workspace's profile ([BrowserProfiles.md](BrowserProfiles.md#command-line-sign-ins-open-in-the-workspaces-profile)) |

Entering a context sets all of them, clearing any the workspace does not use, so contexts
replace each other and never stack.

- `claude-<ws>` starts Claude Code with the whole context, so tools Claude runs (Azure CLI,
  Basecamp CLI and the plugins built on them) use that workspace's logins. The shell's own
  environment is restored afterwards.
- `ws-<id>` goes to the workspace **and switches the shell** to its context; the prompt shows
  `[<id>]`. `ws-leave` clears it. Changing directory alone does not switch context.
- With the legacy gate on, plain `claude` in a workspace shell starts that workspace's Claude.
- Without a context, tools fall back to their shared default logins (the Azure CLI's in
  `~/.azure`, the unnamed Basecamp login). Sign those out once every workspace has its own
  login, so that a shell without a context is signed out rather than signed in to the wrong place.

Limits: the context applies to the shell and what it starts, not to other applications (desktop
apps, editors). The Az PowerShell module (`Connect-AzAccount`) keeps its own saved contexts in
`~/.azure\AzureRmContext.json` (tokens in `%LOCALAPPDATA%\.IdentityService`) and does not follow
`AZURE_CONFIG_DIR`: it remains one login store for all workspaces (`dg-map` shows it as
`Azure PowerShell` in the shared column). Do not delete or rename `~/.azure` while anything uses
Az PowerShell. Azure CLI extensions are installed per store
(`az extension add` once per workspace). The GitHub CLI login is shared on purpose when one
account is a member of every workspace's organization.

## The workspace map

`dg-map` shows every workspace against every service: what the definitions want and what this
device has, then what to do. It only reads.

```powershell
dg-map                 # grid + to-do list (asks each tool who is signed in)
dg-map -Connectors     # also checks claude.ai connectors per Claude account (slower)
dg-map -SkipIdentity   # definitions and local files only, asks no tool
dg-map -Html -Open     # also writes a local HTML page under %LOCALAPPDATA%\DeviceGuider\reports
```

| Symbol | State |
|---|---|
| ✔ OK | matches the definition |
| • Info | fine, with something worth knowing (an id to record, something installed but not declared) |
| ○ Declared | wanted, not checked |
| ⚠ Warn | works, but not as intended (a shared default login, settings out of sync) |
| ✖ Missing | wanted and absent (not signed in, profile not created, plugin not installed) |
| ✖ Mismatch | signed in to the wrong directory or account |

The `(shared)` column shows the default logins a shell without a context would use. The HTML page
names accounts and directories: keep it local. `dg-doctor` includes the same login checks
(skipped with `-SkipIdentity`).

## Moving a workspace to its own logins

Close sessions that use the tool first (their logins change underneath them).

```powershell
ws-acme                                           # switch this shell
edge-acme https://microsoft.com/devicelogin       # the device-code page, in acme's Edge profile
az login --tenant <tenantId> --use-device-code    # Azure CLI, into ~/.azure-acme: enter the printed code there
az account set --subscription <subscriptionId>
az extension add --name <extension>               # each extension the workspace uses
Remove-Item Env:BASECAMP_PROFILE                  # see below
basecamp profile create acme --account <accountId> --device-code   # prints the link: edge-acme '<link>'
ws-acme                                           # sets BASECAMP_PROFILE again
dg-map                                            # acme: ✔
```

The context sets `BASECAMP_PROFILE` even before the profile exists, so that the Basecamp CLI
never falls back to the shared default login. The CLI refuses to create a profile that
`BASECAMP_PROFILE` already names ("unknown profile acme from BASECAMP_PROFILE"), so clear the
variable for `basecamp profile create` and enter the workspace again afterwards (`dg-map`'s
remedy does both). Inside `claude-<ws>`, clear it in the same command:
`Remove-Item Env:BASECAMP_PROFILE -ErrorAction Ignore; basecamp profile create acme --account <accountId>`.

Useful `basecamp profile create` flags:

- `--account <accountId>`: the Basecamp account the profile uses (the definition's `accountId`).
- `--device-code`: prints a link and a one-time code to approve from any device, without opening
  a browser here (for remote sessions, or to approve in a browser signed in as the right person).
- `--expect-identity <identityId>`: creates nothing unless the login is that Basecamp identity, so
  approving as the wrong person fails instead of creating a profile for them.

When every workspace has its own logins, sign out the shared defaults:

```powershell
ws-leave
basecamp auth logout                              # the unnamed default Basecamp login (see below)
az logout                                         # the shared Azure CLI login only (Az PowerShell keeps its contexts)
dg-map                                            # (shared): ✔ signed out
```

Without a profile, the Basecamp CLI uses its **default profile** if one is set (`basecamp profile
list` marks it `default`), and only otherwise the unnamed login. When the default profile is a
workspace's own, `basecamp auth logout` without a profile signs **that workspace** out (and revokes
its credential), and the CLI has no way to clear the default. `dg-map` then shows the (shared)
Basecamp cell as • Info `default profile: <profile> (<ws>)` and suggests no logout: shells without a
context use that workspace's Basecamp login, which is acceptable or not depending on the workspace.

A Basecamp access token lasts about an hour; an expired token that the CLI can refresh counts as
signed in (the CLI refreshes it on its next use, or with `basecamp auth refresh`). Only a login that
cannot be refreshed shows as ✖ `login expired`.

Tools that run outside any workspace context (scheduled tasks, other applications) are then
signed out of the Azure and Basecamp CLIs; start them from a workspace shell or give them the
workspace's variables.
