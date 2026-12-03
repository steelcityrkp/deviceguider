# Device inventory

`tools/Inventory.ps1` describes a device: hardware, drivers, Windows configuration, installed
software, developer tools, storage and data locations, sync clients and credential stores. It
is the first step of the roadmap (discover before preserving, preserve before rebuilding) and
is built for devices that are **unhealthy or not yet provisioned**:

| Property | Meaning |
|---|---|
| Standalone | Does not load the DeviceGuider runtime, profile, modules or configuration. Copy the single file anywhere (a USB stick) and run it. |
| Runs on stock Windows | Windows PowerShell 5.1 (present on every Windows 10/11) or PowerShell 7. Unlike the rest of the engine, it does not require PowerShell 7. |
| Read-only | Writes only inside its own bundle folder (and the optional zip next to it). |
| Offline | No network calls unless `-Winget` is given. Probed tools run with update checks, prompts and downloads disabled where they allow it, and with a timeout. |
| Fault-tolerant | Every probe is isolated. A failure is recorded in the manifest and the run continues. |
| No secrets | Credential stores are recorded by **presence and metadata only**; no key, token or password content is read. Secret-looking environment values and e-mail addresses are redacted. |

## Running it

```powershell
# From an engine checkout (PowerShell 7 or Windows PowerShell):
.\tools\Inventory.ps1

# On a stock device, from a USB stick, writing back to the stick:
powershell.exe -NoProfile -ExecutionPolicy Bypass -File E:\Inventory.ps1 -OutputPath E:\ -MeasureFolders -Zip
```

| Parameter | Default | Purpose |
|---|---|---|
| `-OutputPath` | `%LOCALAPPDATA%\DeviceGuider\inventory` | Where the bundle folder is created. Use external media for a device you are about to rebuild. |
| `-Section` | all | Any of `system, hardware, drivers, windows, applications, devtools, storage, userprofile, sync, credentials` (a comma-separated string works too). |
| `-MeasureFolders` | off | Measure size and file count of data locations: non-standard top-level folders of fixed volumes and every top-level folder of the user profile. Can take minutes. |
| `-Winget` | off | Also run `winget export` (package ids, for reinstalling). Contacts winget sources and accepts their source agreements. |
| `-ExtraTools` | none | More command names to look for on PATH (probed with `--version`). |
| `-Zip` | off | Also write `<bundle>.zip`. |
| `-CommandTimeoutSeconds` | 30 | Per external command; the process tree is killed on expiry. |
| `-MeasureTimeoutSeconds` | 300 | Per measured folder; results are marked `truncated` when hit. |

Run it **elevated** to also collect the TPM state, installed Windows capabilities and BitLocker
protector types (never the recovery keys). Without elevation those entries say
`requires elevation`. Everything else works as a standard user.

A full run takes about a minute; `-MeasureFolders` adds time proportional to the data.

## The bundle

```text
inventory-<COMPUTER>-<yyyyMMdd-HHmmss>\
  manifest.json       schema version, tool version, script SHA-256, options, elevation,
                      per section: status (ok / partial / failed), duration, issues, file SHA-256
  summary.md          human-readable overview and an "Attention" list
  system.json         one file per section: { section, schemaVersion, collectedAt, data }
  hardware.json ...
  winget-export.json  only with -Winget
```

All JSON is UTF-8 without BOM; dates are ISO 8601 strings, identical across PowerShell editions.

**The bundle is private.** It contains serial numbers, user and folder names, installed
software and credential target names (for example which Git hosts have stored logins). Keep
it out of public repositories and shared folders; carry it on encrypted media.

### Sections

| Section | Contents |
|---|---|
| `system` | OS caption, display version, build, install and boot time; manufacturer, model, BIOS (incl. serial), baseboard, CPUs, memory modules; firmware type and Secure Boot; TPM (elevated); time zone and culture; session (user, elevation, PowerShell). |
| `hardware` | GPUs, physical disks (media type, bus, health), disk drives, network adapters, batteries, and devices reporting a problem (`ConfigManagerErrorCode` other than 0). |
| `drivers` | Every signed PnP driver: device, class, provider, version, date, INF, signer; driver counts per non-Microsoft provider. |
| `windows` | Hotfixes, enabled optional features, capabilities (elevated), services, non-Microsoft scheduled tasks, startup items, machine and user environment variables and PATH entries (with existence), execution policies, Defender and Security Center products, firewall profiles, active power scheme, WSL distributions, a few key settings (long paths, developer mode, UAC, fast startup, remote desktop). |
| `applications` | Installed programs from the machine (64/32-bit) and user uninstall registry, Store/MSIX packages (frameworks and system packages excluded), optional winget export. |
| `devtools` | Common SDKs and tools on PATH with every location found (shadowing is visible) and version; .NET SDKs, runtimes and global tools; Python installs (`py`); Rust toolchains; global npm packages; selected global Git settings; PowerShell modules outside the system locations. |
| `storage` | Volumes (type, file system, size, free, BitLocker state), BitLocker detail (elevated), partitions, shares, persistent network drives, top-level folders of every fixed volume (standard Windows folders marked), user profiles on the device. |
| `userprofile` | Known folders and whether they are redirected (for example to OneDrive), the profile's top-level entries (links and targets), the names of top-level `AppData` folders. |
| `sync` | Sync clients detected by process or folder (OneDrive, Dropbox, Google Drive, iCloud, Box, Nextcloud, ownCloud, pCloud, MEGA, Syncthing, Synology Drive), OneDrive and Dropbox folders. |
| `credentials` | Credential Manager entries (type, persistence, target name, last written), known credential files and folders (Git, SSH, GPG, GitHub CLI, AWS, Azure, gcloud, Kubernetes, Docker, npm, PyPI, NuGet, Maven, Terraform, Vault, rclone, password managers) with a flag for stores that usually hold **plaintext** secrets, `~/.ssh` entries by role, ssh-agent service, Claude configuration directories (and whether each holds a credentials file), Git credential helpers, number of signed-in Microsoft accounts, personal certificates with private keys (thumbprint, issuer, expiry). |

## What it is not

* **Not a backup.** It tells you what exists and where; preserving it is the next roadmap
  step. Do not rebuild a device on the strength of an inventory alone.
* **Not a provisioning source yet.** Later capabilities (backup planning, application
  provisioning, reconstruction) will read bundles; until then they are for people.
* **Not exhaustive.** The tool list and credential locations are generic defaults; use
  `-ExtraTools` for the rest. Anything not detected is still on the disk.

## Extending it

The script is deliberately one file with no dependencies. Add a probe inside the relevant
`Get-Inv<Section>` collector with `Invoke-InvProbe '<label>' { ... }` so failures stay
isolated, keep it read-only and offline, project objects to plain properties
(`Select-Object` or `[ordered]@{}`), and keep the file ASCII and Windows PowerShell 5.1
compatible (no `??`, ternaries, `[System.IO.Path]::Join`, or `-AsHashtable`). Tests live in
`tests/Inventory.Tests.ps1` and run the script in both editions.
