# Runbook: retiring the legacy Claude environment

This runbook stands on its own: follow it whenever you are ready, without anything else.

## What gets retired

The **legacy environment** is the unqualified Claude Code setup used by any `claude` that runs
without `CLAUDE_CONFIG_DIR`:

| Path | Contents |
|---|---|
| `~/.claude\` | legacy settings, sessions/history, skills, plugins, credentials |
| `~/.claude.json` | legacy app state, including legacy MCP server configuration |
| `~/.claude.json.backup` | an older copy of the above |

The named environments (`~/.claude-<ws>`) are **not** touched by anything in this runbook.
Nothing is carried over from the legacy environment; provision anything you want to keep
deliberately first (see [ClaudeEnvironments.md](ClaudeEnvironments.md#migrating-from-a-legacy-setup)).

The tool is one script, which ships with the installed runtime:

```powershell
$retire = "$env:LOCALAPPDATA\DeviceGuider\runtime\operations\claude\RetireLegacy.ps1"
```

(Equivalent from the repository: `.\operations\claude\RetireLegacy.ps1`.)

## Before you start

- [ ] Your work in legacy sessions is finished. Exit them; anything you still need from the
      legacy environment has been provisioned into a named environment.
- [ ] `dg-claude-status` shows every environment **Valid**.
- [ ] Open a **new** PowerShell 7 window, not one from inside a Claude session. Shells opened
      before the last `Install.ps1` do not have DeviceGuider loaded.

## Phase 1: audit, archive, gate (safe at any time)

None of these delete anything.

```powershell
& $retire -Action Audit
```
A read-only report: which legacy paths exist and their sizes, running `claude.exe`
processes, gate state and existing archives. Add `-IncludeAuthStatus` to also show the legacy
login (this asks the real Claude CLI, which may refresh the legacy token).

```powershell
& $retire -Action Archive
```
Copies (never moves) all three paths to
`%LOCALAPPDATA%\DeviceGuider\archives\claude-legacy-<yyyyMMdd-HHmmss>\`, hashes every file,
and verifies the copy. Expect `Status: verified`. If it reports `inconsistent`, a running
session changed files during the copy. That is fine at this stage; you will archive again in
Phase 2.

```powershell
& $retire -Action Gate
```
From now on, typing plain `claude` in a DeviceGuider PowerShell session refuses and points you
to your `claude-<ws>` launchers. Shells that are already open keep working
until restarted. The gate is **not a security boundary**: `claude.exe` typed explicitly, other
shells, other programs, the Claude desktop app and scheduled tasks are unaffected.

You can stop here and live with the gate for a while before purging.

## Phase 2: purge (deletes the legacy state)

1. **Close every Claude process**: all `claude-*` sessions, the legacy session, and the
   Claude desktop app if it runs Claude Code. Check:
   ```powershell
   Get-Process claude -ErrorAction SilentlyContinue   # should print nothing
   ```
2. **Archive the final state** (the purge requires that the archive covers every current
   file byte for byte):
   ```powershell
   & $retire -Action Archive          # expect: Status verified
   ```
3. **Optional dry run**:
   ```powershell
   & $retire -Action Purge -WhatIf
   ```
4. **Purge** (uses the newest archive; you will be asked to type `PURGE`):
   ```powershell
   & $retire -Action Purge
   ```
5. **Verify**:
   ```powershell
   & $retire -Action Audit            # all three paths: absent
   dg-doctor                          # Legacy environment: Not present; gate enabled
   ```

### If the purge refuses

Every refusal leaves everything untouched. Fix the cause and run it again.

| Message | Meaning | Fix |
|---|---|---|
| `Enable the legacy gate first` | Gate is off | `& $retire -Action Gate` |
| `Legacy state changed after the archive was made` | Something wrote to `~/.claude*` after archiving | Close the writer (usually a Claude process), `-Action Archive` again, then purge |
| `N Claude process(es) are running (PIDs ...)` | `claude.exe` is running; DeviceGuider cannot tell which environment it uses | Close them. Only if you are certain none use the legacy environment: add `-IgnoreRunningProcesses` |
| `Archive ... is not valid` | Archive incomplete, tampered with, or `inconsistent` | `-Action Archive` again |
| `Purge cancelled` | Confirmation was not exactly `PURGE` | Run it again and type `PURGE` (uppercase) |

## Undo

| Situation | Command |
|---|---|
| Want plain `claude` back in PowerShell | `& $retire -Action Ungate` (then open a new shell) |
| Need the legacy environment back after a purge | `& $retire -Action Restore -Archive "$env:LOCALAPPDATA\DeviceGuider\archives\claude-legacy-<time>"`. It refuses to overwrite anything that exists |

## Afterwards

- **Other programs** that start Claude Code without `CLAUDE_CONFIG_DIR` will create a fresh,
  empty `~/.claude` (logged out). That is harmless, and `-Action Audit` or `dg-doctor` will
  show it. Use the `claude-<ws>` launchers.
- **Archives are sensitive**: they contain the legacy credentials and full session history.
  They stay local under `%LOCALAPPDATA%\DeviceGuider\archives` (not synced, never committed).
  Once you are sure you will not need them, delete them by hand:
  ```powershell
  Remove-Item "$env:LOCALAPPDATA\DeviceGuider\archives\claude-legacy-*" -Recurse
  ```
- The Claude executable itself is never renamed or modified by any of this.
