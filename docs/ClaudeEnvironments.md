# Claude environments

Each workspace has its own Claude Code configuration directory, selected through the
documented `CLAUDE_CONFIG_DIR` mechanism. Per the Claude Code docs it holds "all settings,
session history, and plugins". On Windows (verified with Claude Code 2.1.335) it also holds
`.claude.json` and `.credentials.json`, so authentication, settings, CLAUDE.md, skills,
agents, plugins, MCP servers and history are fully separate per workspace.

Environments are defined in your configuration's `claude.json`. With the example
configuration:

| Workspace | Subscription | Command | Configuration directory | Portable expectation |
|---|---|---|---|---|
| home | Personal Pro | `claude-home` | `~/.claude-home` | claude.ai / firstParty / `pro` |
| acme | Acme Team | `claude-acme` | `~/.claude-acme` | claude.ai / firstParty / `team` / orgName `Acme Corp` |
| globex | Globex Team | `claude-globex` | `~/.claude-globex` | claude.ai / firstParty / `team` |

Two environments may use the same login email but different organizations (for example a
personal Pro plan and a company Team plan). Only the `orgId` tells them apart, and identity
contracts enforce exactly that.

## Launcher behavior (`claude-<ws>`)

1. Resolves the workspace from the registry and `device.json`, and the configuration
   directory from `claude.json`. Any missing or invalid piece fails with an actionable
   message. There is no fallback to another workspace or to `~/.claude`.
2. Classifies the invocation:
   * **recovery**: first argument `auth`, `doctor` or `setup-token`. Always allowed.
   * **informational**: `--version`, `-v`, `--help`, `-h`. Always allowed.
   * **work**: everything else. Requires a **Valid** identity contract.
3. Refuses work if provider-override variables are set (`ANTHROPIC_API_KEY`,
   `CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CODE_USE_BEDROCK`/`VERTEX`/`FOUNDRY`,
   `ANTHROPIC_BASE_URL`, ...; full list in `claude.json`). Those would bypass the
   workspace login. Deliberate override: `$env:DG_ALLOW_PROVIDER_ENV = '1'`.
4. Working directory: stays in the current directory when it is inside the workspace
   (both lexically and after resolving junctions/symlinks), otherwise runs in the workspace
   root. The shell's location is restored afterwards.
5. Refuses `--add-dir` paths that resolve into, or contain, another workspace. Deliberate
   override: `$env:DG_ALLOW_CROSS_WORKSPACE = '1'`.
6. Validates identity (`auth status --json`, ~0.3 s).
7. For interactive sessions only (no `-p`, no `--output-format`, no pipeline input, stdout
   not redirected, not a subcommand), prints one host line:
   `[claude-acme] Acme Corp (acme) | C:\Users\...\.claude-acme | Acme Corp/team | <dir>`.
   Set `DG_QUIET=1` to suppress. The line goes to the host, never to stdout.
8. Runs the real executable (resolved as an *Application*, so the legacy gate cannot
   intercept) with arguments forwarded verbatim and pipeline input sent to stdin.
   `CLAUDE_CONFIG_DIR` is set only for the child and then restored exactly, including
   "unset". `$LASTEXITCODE` is Claude's exit code; launcher refusals throw and set it to 1.

Examples:
```powershell
claude-acme                                  # interactive, in the Acme workspace (or current subdir of it)
claude-home -p "summarize" --output-format json | ConvertFrom-Json
Get-Content notes.md | claude-globex -p "review this"
claude-acme -c                               # continue the latest Acme conversation
claude-home -p '--' '-text starting with a dash'   # quote '--'; PowerShell eats a bare --
```

## Identity contracts

Validation (`Test-DGClaudeIdentity`) produces one status:

| Status | Meaning | Work allowed |
|---|---|---|
| `Valid` | Logged in, reported `configDirectory` is the workspace's directory, portable expectations met, device contract matches (`orgId`, `subscriptionType`, `authMethod`, `apiProvider`, email hash) | yes |
| `NotAuthenticated` | Not logged in, or the directory does not exist | no |
| `NotEnrolled` | Logged in and consistent, but no contract on this device yet | no |
| `Mismatch` | Wrong org/plan/email, a different reported `configDirectory` (for example `CLAUDE_CONFIG_DIR` overridden in settings), or an org already enrolled for another workspace (unless the two [share an identity](#shared-identities-sharesidentitywith)) | no |
| `Error` | `auth status` output could not be parsed | no |

Contracts live in `%LOCALAPPDATA%\DeviceGuider\identities\claude.json`. They contain `orgId`,
`orgName`, `subscriptionType`, `authMethod`, `apiProvider`, `emailSha256`, `enrolledAt` and
`verifiedBy`. No email and no tokens. They are never committed.

Enrollment (`dg-claude-enroll <ws>`) never trusts whatever account happens to be logged in:
* it shows the reported identity;
* it refuses if anything except the missing contract is wrong (portable expectations,
  configuration directory, org already used by another workspace);
* it requires operator verification: `-ExpectedOrgId <id>` (an org id you obtained
  independently, for example from `claude-<ws> auth status` on a device you trust) or
  typing the workspace id at the prompt;
* it refuses to replace a different existing contract without `-Force`.

## Shared identities (`sharesIdentityWith`)

Normally an organization belongs to one workspace: logging a second environment into an org
already enrolled elsewhere is a `Mismatch`. Sometimes a second workspace legitimately uses the
same login, for example a separate development track of an organization that needs its own
folder, its own Claude configuration directory and its own context, so that its sessions never
inherit the main workspace's settings, plugins, memory or history. Opt in explicitly in
`claude.json`:

```json
{ "workspace": "acme-dev", "command": "claude-acme-dev", "configDirectory": "~/.claude-acme-dev",
  "expectedIdentity": { "authMethod": "claude.ai", "apiProvider": "firstParty", "subscriptionType": "team" },
  "sharesIdentityWith": "acme" }
```

* The environment (the *sharer*) accepts the org enrolled for the named workspace (the
  *owner*), and only that one. Its login must match the owner's contract: `orgId`,
  `subscriptionType`, `authMethod`, `apiProvider` and email hash. Any other org, including one
  enrolled for a third workspace, is still a `Mismatch`.
* The sharer is enrolled on its own (`dg-claude-enroll acme-dev`) and gets its own contract,
  validated as usual. Enroll the owner first: until it has a contract the sharer is
  `NotEnrolled` and enrollment refuses.
* The owner keeps validating normally; the sharer's contract does not count against it.
  Several environments may share with the same owner; they all form one identity group.
* Shares are one level deep. `claude.json` is refused when the named workspace is unknown (no
  environment), is the environment's own, or itself shares with another (a chain or a cycle).
  The configuration directory stays unique: sharing an identity never means sharing a
  directory, credentials, settings or history.
* Shown as intended, never as a warning: `dg-claude-status` (*Detail* `shares identity with
  acme` on the sharer, `identity shared with acme-dev` on the owner), `dg-doctor` (OK) and
  `dg-map` (✔).

## Authenticate and enroll

Run these in a **new PowerShell session after installation**, from a plain terminal (not
inside an existing Claude session). For each environment:

```powershell
dg-claude-status                          # overview

claude-acme auth login                    # if asked for an organization, pick the right one
#   use --email <address> to pre-fill the login page for an account with a different email
claude-acme auth status --text            # check org name and subscription type
dg-claude-enroll acme                     # verify the shown identity, then type: acme
#   or: dg-claude-enroll acme -ExpectedOrgId <org id you already know>

dg-claude-status                          # every environment: Valid
dg-doctor
```

When the workspace has an Edge profile (a `browser` section, created by `dg-edge-provision`),
`claude-<ws> auth login` opens the sign-in page in that profile: the launcher's context sets
`BROWSER` ([BrowserProfiles.md](BrowserProfiles.md#command-line-sign-ins-open-in-the-workspaces-profile)).
Otherwise it opens in the default browser.

If the browser is signed in to a different claude.ai account, the login can complete as the
wrong identity. Enrollment and validation will catch that (`Mismatch`). Then run
`claude-<ws> auth logout`, sign in to the right account in the browser (or use a private
window), and `claude-<ws> auth login` again.

## Recovery

| Symptom | Action |
|---|---|
| `NotAuthenticated` | `claude-<ws> auth login`, then `dg-claude-enroll <ws>` if not yet enrolled |
| `NotEnrolled` | `claude-<ws> auth status --text`, then `dg-claude-enroll <ws>` |
| `Mismatch` (wrong account) | `claude-<ws> auth logout`; `claude-<ws> auth login` |
| `Mismatch` (account legitimately changed) | `dg-claude-enroll <ws> -Force` (with `-ExpectedOrgId`) |
| `configDirectory` mismatch | Look for `CLAUDE_CONFIG_DIR` in `~/.claude-<ws>/settings.json` `env` or in managed settings, and remove it |
| Provider override refused | `Remove-Item Env:ANTHROPIC_API_KEY` (etc.) or `DG_ALLOW_PROVIDER_ENV=1` deliberately |

## Workspace boundaries are logical, not security

The launchers prevent *accidental* cross-workspace use. They do not sandbox Claude: its
tools can read any path they are permitted to; `--settings`, `--mcp-config` and
`--plugin-dir` files are not inspected; other programs can run `claude.exe` with any
configuration. Project settings in a workspace (`<workspace>\.claude\settings.json`) apply
to whichever environment runs there. Claude Code ignores `CLAUDE_CONFIG_DIR` in
project/local settings, so a repository cannot redirect the environment.

## Legacy environment retirement

The legacy environment is `~/.claude`, `~/.claude.json` and `~/.claude.json.backup`, used by
any `claude` run without `CLAUDE_CONFIG_DIR`. Installation never touches it. Retirement is a
separate operation, run when you have finished with legacy sessions. **The full step-by-step
runbook is [LegacyRetirement.md](LegacyRetirement.md).** Summary:

```powershell
$retire = "$env:LOCALAPPDATA\DeviceGuider\runtime\operations\claude\RetireLegacy.ps1"
& $retire -Action Audit                 # read-only; -IncludeAuthStatus also queries its login
& $retire -Action Archive               # verified copy to ...\DeviceGuider\archives\claude-legacy-<time>
& $retire -Action Gate                  # unqualified 'claude' refuses in DG PowerShell sessions
# ...later, after closing every Claude session, from a plain terminal:
& $retire -Action Archive               # fresh archive covering the final state
& $retire -Action Purge                 # uses the latest archive; type PURGE
& $retire -Action Restore -Archive <path>   # if ever needed (never overwrites)
& $retire -Action Ungate                # reverse the gate
```

Purge refuses unless **all** of these hold: the gate is enabled; the archive verifies against
its manifest; every current legacy file is present, byte-identical, in the archive; no
`claude.exe` is running (`-IgnoreRunningProcesses` overrides deliberately); and you type
`PURGE`. `-WhatIf` is supported.

The gate is a PowerShell `claude` function. It is **not a security boundary**: `claude.exe`
typed explicitly, other shells, other programs and scheduled tasks still reach the real
executable and may recreate `~/.claude`. One-off bypass: `$env:DG_ALLOW_UNQUALIFIED_CLAUDE='1'`.
The Claude executable is never renamed or modified.

Archives contain credentials and full session history. They stay under
`%LOCALAPPDATA%` (user-only ACL inherited, not OneDrive-synced), are never committed, and
should be deleted manually once no longer needed.

## Migrating from a legacy setup

DeviceGuider never copies legacy configuration. Before retiring a legacy environment, review
what it contains (settings in `~/.claude/settings.json`, skills in `~/.claude/skills`, user MCP
servers in `~/.claude.json`, plugins and marketplaces) and decide, item by item, what to
provision deliberately into which named environment (`claude-<ws> /config`,
`claude-<ws> plugin ...`, `claude-<ws> mcp ...`, or `~/.claude-<ws>/settings.json`). Keep
the resulting decisions in your configuration repository's notes.
