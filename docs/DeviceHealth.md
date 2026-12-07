# Device health (`dg-health`)

`dg-health` answers one question before anything risky happens to a device: **would anything
be lost if this device were reformatted today?** It is read-only and records only metadata:
folder names, sizes and dates, check results. It never records file contents, serial numbers,
keys or recovery codes.

It also reports the device's **upkeep**: updates and restarts, uptime, disk space and health,
Microsoft Defender and the firewall, stability, the Temp folder, startup programs and the battery.
Upkeep never changes the reformat verdict.

- Phase 1 (v0.7): preservation and encryption.
- Phase 2 (v0.10): upkeep.
- Phase 3 (v0.11): stability, space, startup and battery.
- v0.12: the drop list (see [DeviceManifest.md](DeviceManifest.md#the-drop-list)).
- v0.14: per-device thresholds (`dg-health-config -Threshold`).
- Later: elevated readings in one step (see [Architecture.md](Architecture.md#roadmap)).

Nothing needs administrator rights.

## Commands

| Command | What it does |
|---|---|
| `dg-health` | Runs the checks and prints them. Sizing folders can take a minute |
| `dg-health -Record` | Also saves a snapshot to `%LOCALAPPDATA%\DeviceGuider\state\health\snapshots` (the newest 26 are kept). `dg-map` and `dg-doctor` read the newest one and never scan |
| `dg-health -Elevated` | Adds readings that need administrator rights, in **one** Windows prompt (see below). Declining the prompt skips them |
| `dg-health -Confirmed RecoveryKey` | Records today's date: I checked by hand that this device's BitLocker recovery key is saved, in my account and offline |
| `dg-health -Confirmed AccountRecovery` | Records today's date: my key accounts have a second factor that isn't on my phone, and offline recovery codes |
| `dg-health -Confirmed OfflineBackup` | Records today's date: I made an offline copy of my important files (a drive I then disconnected) and checked one file opens. Recurring: it goes stale after `offlineBackupWarnDays` |
| `dg-health-config` | This device's choices, kept in `device.json` under `health` (see below) |

## Checks

| Area | Check | Warns when |
|---|---|---|
| Preservation | Repositories (`<workspace>`) | A repository in a chosen workspace has uncommitted changes, unpushed commits, or no upstream |
| Preservation | Known folders | Desktop, Documents or Pictures are not inside a OneDrive folder, or OneDrive is not signed in |
| Preservation | Loose data | A top-level folder of the system drive or the profile holds more than 100 MB changed in the last 90 days, outside OneDrive, the workspace root and the ignore list |
| Preservation | Account recovery | Never confirmed, or confirmed more than a year ago |
| Preservation | Offline backup made | Never confirmed, or confirmed more than 35 days ago (`offlineBackupWarnDays`). Never blocks the verdict |
| Encryption | Drive encryption | BitLocker is off or suspended (read without administrator rights) |
| Encryption | Recovery key saved | Never confirmed, or confirmed more than a year ago (not needed while the drive is unencrypted) |
| Updates | Last update | The newest installed update is more than 35 days old (Windows Update history; installed hotfixes as a fallback) |
| Updates | Failed updates | Any update failed in the last 30 days |
| Updates | Restart pending | Windows waits for a restart and has been up more than 3 days (INFO before that) |
| Updates | Windows version | WARN within 90 days of the version's end of updates (`windowsSupportWarnDays`), or when the version or edition is not in the lifecycle table; FAIL after it. Home and Pro use one date, Enterprise and Education another (see below) |
| Uptime | Since restart | INFO only: more than 14 days since the last restart |
| Disk | Free space (`<drive>`) | Per fixed volume: WARN under 15% free, FAIL under 5% |
| Disk | Disk health | FAIL when any physical disk reports other than Healthy (names only, never serial numbers) |
| Security | Real-time protection | FAIL when Microsoft Defender real-time protection is off |
| Security | Virus definitions | WARN when more than 3 days old |
| Security | Full scan | INFO when never run, or more than 90 days ago |
| Security | Antivirus | INFO instead of the three Defender checks when Defender is passive or unreadable (another antivirus is active) |
| Security | Firewall | FAIL when any firewall profile is off |
| Security | Smart App Control | Never warns: INFO with the state (on, off, evaluation), OK when it matches this device's expected state (`dg-health-config -SmartAppControl`) |
| Stability | Unexpected shutdowns | More than 2 (Kernel-Power 41) in 30 days |
| Stability | App crashes | INFO when one app crashed more than 5 times in 30 days (app names and counts only) |
| Space | Temp folder | INFO over 2 GB, WARN over 10 GB (sized for at most 15 seconds) |
| Startup | Startup programs | INFO when more than 15 start at sign-in (names only) |
| Startup | Dropped but starting | A program on the `devices.json` drop list still starts at sign-in (shown only when the drop list has `match` entries) |
| Battery | Battery capacity | Laptops only: INFO under 80% of design capacity, WARN under 60% (`powercfg /batteryreport`, a temporary file deleted at once) |
| Verdict | Ready to reformat | Any preservation or encryption warning above, except drive encryption itself and the offline backup. Upkeep never blocks it |

**The loose-data scan skips:**
- system folders (`Windows`, `Program Files`, `ProgramData`, `Users` and similar);
- folders starting with `$`;
- the profile's `AppData`, its dot-folders and its known folders;
- OneDrive folders;
- the workspace root, and any folder that contains it.

Each folder is sized for at most 15 seconds. If the time runs out, it is reported as
"at least" that size.

### Windows version support

The engine ships a table of when each Windows version stops getting updates, from Microsoft's
`learn.microsoft.com/lifecycle` pages; dates not yet published there are marked estimated and as "about". The version, edition and build are read from the registry. Editions with their lifecycle (LTSC, Server) are not in the table: add them, or correct a date, in configuration,
`devices.json` `windowsLifecycle` (see [DeviceManifest.md](DeviceManifest.md#the-windows-lifecycle-table)).

### Elevated readings (`-Elevated`)

One elevated PowerShell runs, writes its readings to a temporary file, and exits. The file is
read and deleted. It records types, states and counts only: **never keys, recovery passwords
or serial numbers.**

| Check | Reads | WARN / FAIL when |
|---|---|---|
| BitLocker detail | `Get-BitLockerVolume` for the system drive: status and protector types | WARN: protection on, but no recovery password protector |
| TPM | `Get-Tpm` | WARN: absent or not ready |
| Secure Boot | `Confirm-SecureBootUEFI` | WARN: off (INFO if not readable) |
| Disk reliability (per disk) | `Get-StorageReliabilityCounter`: wear, temperature, uncorrected read errors | WARN: wear at `ssdWearWarnPercent` or temperature at `diskTempWarnC`; FAIL: wear at `ssdWearFailPercent` or any uncorrected read error |
| Shadow copy writers | `vssadmin list writers` | WARN: any writer not stable or with an error |
| Restore points | `Get-ComputerRestorePoint` | INFO: none |

These readings inform; they don't change the `Ready to reformat` verdict. Record a run with
`-Elevated -Record` to keep them in the snapshot.

## Settings: `dg-health-config`

The settings are per device because they describe this device: which workspaces' repositories
may be read here, and which folders are deliberately kept outside backups.

```powershell
dg-health-config -RepoWorkspaces home          # check repositories in these workspaces (replaces the list)
dg-health-config -RepoWorkspaces @()           # check none
dg-health-config -IgnoreLoose D:\Media         # never report this folder as loose data
dg-health-config -LooseMinimumMB 500 -LooseDays 30
dg-health-config -Threshold @{ tempWarnGB = 20; updateWarnDays = 45 }   # change upkeep thresholds
dg-health-config -Threshold @{ tempWarnGB = 0 }                          # 0 restores the default
dg-health-config -SmartAppControl Off           # the Smart App Control state this device should have ('' forgets it)
```

**Upkeep thresholds** (defaults; change them per device with `-Threshold`):

| Threshold | Default | | Threshold | Default |
|---|---|---|---|---|
| `updateWarnDays` | 35 | | `shutdownWarnCount` | 2 |
| `rebootPendingWarnDays` | 3 | | `crashLoopCount` | 5 |
| `uptimeInfoDays` | 14 | | `tempInfoGB` | 2 |
| `freeWarnPercent` | 15 | | `tempWarnGB` | 10 |
| `freeFailPercent` | 5 | | `startupInfoCount` | 15 |
| `signatureWarnDays` | 3 | | `batteryInfoPercent` | 80 |
| `fullScanInfoDays` | 90 | | `batteryWarnPercent` | 60 |
| `ssdWearWarnPercent` | 80 | | `ssdWearFailPercent` | 95 |
| `diskTempWarnC` | 70 | | `windowsSupportWarnDays` | 90 |
| `offlineBackupWarnDays` | 35 | | | |

**No repositories are checked until workspaces are chosen.** A device can hold workspaces for
several organizations, and their owners may not want them read from another context.

In `device.json`:

```json
"health": { "repoWorkspaces": ["home"], "looseIgnore": ["D:\\Media"], "looseMinimumMB": 100, "looseDays": 90, "thresholds": { "tempWarnGB": 20 }, "smartAppControl": "Off" }
```

## Where results show up
- **`dg-map`:** a `Device health` row in the `(device)` column, from the newest snapshot. It
  shows "not checked yet", the number of issues, or "check is old" after 30 days.
- **`dg-doctor`:** a `Health` area showing the settings and the last check.
