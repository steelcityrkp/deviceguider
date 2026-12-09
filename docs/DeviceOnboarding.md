# Device onboarding

## Prerequisites
* Windows with **PowerShell 7.2+** (`winget install Microsoft.PowerShell`).
* Git.
* Claude Code native build on PATH (`claude --version`).
* Your configuration repository (see [Configuration.md](Configuration.md)).
* Pester 5.5+ only to run tests (`Install-Module Pester -Scope CurrentUser -MinimumVersion 5.5.0`).

## New device: bootstrap

On a freshly installed Windows device, `tools/Bootstrap.ps1` does everything below and then
runs `dg-device`. It runs in the Windows PowerShell that comes with Windows:

```powershell
irm https://raw.githubusercontent.com/steelcityrkp/deviceguider/main/tools/Bootstrap.ps1 -OutFile $env:TEMP\dg-bootstrap.ps1
powershell -ExecutionPolicy Bypass -File $env:TEMP\dg-bootstrap.ps1 -WhatIf `
    -ConfigRepository <your private configuration remote> -WorkspaceRoot C:\Source\Repos -ToolsPath C:\Source\Repos\<personal workspace> -Roles dev
# then the same without -WhatIf
```

It runs these steps in order:
1. Checks that winget is available.
2. Installs PowerShell 7, Git and Claude Code if they are missing.
3. Clones the engine and your configuration. If they are already there, it pulls them instead.
   Checkouts with local changes are left alone.
4. Runs `Install.ps1 -CreateMissingWorkspaces`.
5. Records `-Roles` and runs `dg-device`. Windows asks once for administrator rights.
6. Runs `dg-ws-repos`, `dg-ws-files` and `dg-ws-identity -Apply`: clones the repositories your
   workspace definitions list, writes their workspace files and applies their commit identities
   ([WorkspaceSync.md](WorkspaceSync.md)).

Every step checks first, so re-run it after a restart or on an existing device. Signing in to
Claude, Edge, Azure and Basecamp stays with you. The script prints those next steps at the end.

## New device: by hand

```powershell
# 1. Choose this device's workspace root; clone the engine and your configuration.
$root = 'D:\Repos'
$tools = "$root\<your personal workspace>"        # anywhere works; a personal workspace is natural
git clone https://github.com/steelcityrkp/deviceguider.git "$tools\deviceguider"
git clone <your private configuration remote> "$tools\my-deviceguider-config"
cd "$tools\deviceguider"

# 2. Optional: verify the engine on this device.
.\Test.ps1

# 3. Review the plan, then install.
.\Install.ps1 -ConfigPath "$tools\my-deviceguider-config\config" -WorkspaceRoot $root -WhatIf
.\Install.ps1 -ConfigPath "$tools\my-deviceguider-config\config" -WorkspaceRoot $root
#   add -CreateMissingWorkspaces on a blank device

# 4. New PowerShell session.
dg-doctor
ws-status
```

Then authenticate and enroll each Claude environment (see
[ClaudeEnvironments.md](ClaudeEnvironments.md#authenticate-and-enroll)). Contracts are
device-local, so every device enrolls once per workspace. `dg-ws-repos`, `dg-ws-files` and
`dg-ws-identity -Apply` restore the workspaces' repositories, files and commit identities.

## Updating a device
`dg-sync` does all of this in one command (pull, test if the engine changed, install, then the
workspace repositories and files); see [WorkspaceSync.md](WorkspaceSync.md#dg-sync-one-command-to-catch-up).
By hand:
```powershell
git -C <engine checkout> pull
git -C <configuration checkout> pull
cd <engine checkout>
.\Test.ps1
.\Install.ps1           # reuses the recorded configuration path and workspace root
# new session
dg-doctor               # 'Source drift: OK' confirms the runtime matches engine and configuration
```

`dg-doctor` warns when either repository has changed since the last install, including new
files in the configuration folder.

## Changing the workspace root or configuration location
* `.\Install.ps1 -WorkspaceRoot 'E:\Repos'` updates `device.json` and records
  `previousWorkspaceRoot`. It does **not** move workspace content. Move it first, then re-install.
* `.\Install.ps1 -ConfigPath <new folder>` switches the configuration source.

## Rollback and removal
| Goal | Command |
|---|---|
| Previous runtime | `.\Install.ps1 -Rollback` (swaps `runtime` and `runtime.previous`) |
| Previous profile | Copy from `%LOCALAPPDATA%\DeviceGuider\backups\profile-<time>-profile.ps1` |
| Remove integration | `.\Install.ps1 -Uninstall`: removes the profile block and runtime; keeps `device.json`, identities, state, archives, backups and all Claude configuration directories |
| Bypass for one shell | `pwsh -NoProfile` |

## Files on the device
```text
%LOCALAPPDATA%\DeviceGuider\
  device.json                 workspaceRoot, configPath, sourcePath, profilePath, installedAt (+ optional overrides)
  runtime\                    installed engine + config\ (copy of your configuration) + manifest.json
  runtime.previous\           rollback target
  identities\claude.json      identity contracts (orgId, email hash). Device-local
  state\claude-legacy-gate.json
  backups\                    profile backups
  archives\                   legacy Claude archives (SENSITIVE)
~\Documents\PowerShell\profile.ps1   (CurrentUserAllHosts) holds the DeviceGuider block
~\.claude-<ws>                       Claude provider state per workspace (credentials, sessions)
```

Optional device overrides in `device.json`:
```json
{ "providers": { "claude": { "executable": "C:\\path\\to\\claude.exe" } } }
```

## Rebuilding a device (direction, not yet automated)
Rebuilding starts only after the device's data is **verified preserved and recoverable**.
Inventory is not backup. Until the backup capabilities exist (see the Architecture roadmap), before reformatting:
0. Run `tools\Inventory.ps1 -OutputPath <external media> -MeasureFolders -Zip` (elevated if
   possible) and keep the bundle: it lists what is installed, where data lives and which
   credential stores exist. See [Inventory.md](Inventory.md).
1. Confirm every workspace repository is pushed (`git status`, `git log @{u}..`) and that
   non-Git workspace documents are backed up and spot-restored. List the repositories in the
   workspace definitions (`dg-ws-repos <ws> -Discover`) and capture workspace files
   (`dg-ws-files -Capture`), so the new installation restores them.
2. Note credential recovery paths for each provider account (Claude: log in again and
   re-enroll; nothing in `~/.claude-*` needs to be carried over).
3. Treat `%LOCALAPPDATA%\DeviceGuider\archives` as sensitive. Carry it only if you need old
   sessions, and only via encrypted media.
