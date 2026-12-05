# Device health (`dg-health`)

`dg-health` answers one question before anything risky happens to a device: **would anything
be lost if this device were reformatted today?** It is read-only and records only metadata:
folder names, sizes and dates, check results. It never records file contents, serial numbers,
keys or recovery codes.

This is phase 1 (v0.7): preservation and encryption. Later phases add updates, disk, security,
stability and startup checks (see [Architecture.md](Architecture.md#roadmap)).

## Commands

| Command | What it does |
|---|---|
| `dg-health` | Runs the checks and prints them. Sizing folders can take a minute |
| `dg-health -Record` | Also saves a snapshot to `%LOCALAPPDATA%\DeviceGuider\state\health\snapshots` (the newest 26 are kept). `dg-map` and `dg-doctor` read the newest one and never scan |
| `dg-health -Confirmed RecoveryKey` | Records today's date: I checked by hand that this device's BitLocker recovery key is saved, in my account and offline |
| `dg-health -Confirmed AccountRecovery` | Records today's date: my key accounts have a second factor that isn't on my phone, and offline recovery codes |
| `dg-health-config` | This device's choices, kept in `device.json` under `health` (see below) |

## Checks

| Area | Check | Warns when |
|---|---|---|
| Preservation | Repositories (`<workspace>`) | A repository in a chosen workspace has uncommitted changes, unpushed commits, or no upstream |
| Preservation | Known folders | Desktop, Documents or Pictures are not inside a OneDrive folder, or OneDrive is not signed in |
| Preservation | Loose data | A top-level folder of the system drive or the profile holds more than 100 MB changed in the last 90 days, outside OneDrive, the workspace root and the ignore list |
| Preservation | Account recovery | Never confirmed, or confirmed more than a year ago |
| Encryption | Drive encryption | BitLocker is off or suspended (read without administrator rights) |
| Encryption | Recovery key saved | Never confirmed, or confirmed more than a year ago (not needed while the drive is unencrypted) |
| Verdict | Ready to reformat | Any warning above, except drive encryption itself |

**The loose-data scan skips:**
- system folders (`Windows`, `Program Files`, `ProgramData`, `Users` and similar);
- folders starting with `$`;
- the profile's `AppData`, its dot-folders and its known folders;
- OneDrive folders;
- the workspace root, and any folder that contains it.

Each folder is sized for at most 15 seconds. If the time runs out, it is reported as
"at least" that size.

## Settings: `dg-health-config`

The settings are per device because they describe this device: which workspaces' repositories
may be read here, and which folders are deliberately kept outside backups.

```powershell
dg-health-config -RepoWorkspaces home          # check repositories in these workspaces (replaces the list)
dg-health-config -RepoWorkspaces @()           # check none
dg-health-config -IgnoreLoose D:\Media         # never report this folder as loose data
dg-health-config -LooseMinimumMB 500 -LooseDays 30
```

**No repositories are checked until workspaces are chosen.** A device can hold workspaces for
several organizations, and their owners may not want them read from another context.

In `device.json`:

```json
"health": { "repoWorkspaces": ["home"], "looseIgnore": ["D:\\Media"], "looseMinimumMB": 100, "looseDays": 90 }
```

## Where results show up
- **`dg-map`:** a `Device health` row in the `(device)` column, from the newest snapshot. It
  shows "not checked yet", the number of issues, or "check is old" after 30 days.
- **`dg-doctor`:** a `Health` area showing the settings and the last check.
