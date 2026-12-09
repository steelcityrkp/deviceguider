# Device manifest (`dg-device`)

The device manifest says which applications, tools and settings a device should have. It is
**configuration**: you choose what goes in it. The engine reads it, shows what this device lacks
and installs that.

```powershell
dg-device -WhatIf        # what is present and what would be installed or set (changes nothing)
dg-device                # install what is missing; never removes, upgrades or changes other software
dg-device-roles dev      # choose this device's roles (recorded in device.json; 'base' is implied)
```

`dg-device` is idempotent. On a complete device it changes nothing, so it is safe to re-run on a
fresh device after each reboot an installer asks for. `dg-map` shows a **Device apps** row,
with a `(device)` column for the roles and one column per workspace. `dg-doctor` reports the
same (skipped with `-SkipIdentity`, because it asks winget, npm and dotnet).

## Where desired state comes from

1. **Roles** in `config/devices.json`. Every device has `base`. A device also gets the roles
   chosen for it with `dg-device-roles` (for example `dev`).
2. **Workspaces:** the `device` section of each workspace definition
   (`config/workspaces/<id>.json`) in this device's registry. A workspace's tools go with the
   workspace, so a device registering only some workspaces gets only their tools.

Items run in that order: roles first (`base` first), then workspaces alphabetically. Every role
and workspace lists everything it wants: an item two workspaces want (say Azure CLI) shows under
both, and is installed once. Put prerequisites before
what needs them: for example Node.js (a role) before npm packages (a workspace).

```json
{
  "schemaVersion": 1,
  "roles": {
    "base": { "description": "Every device.", "items": [
      { "kind": "winget", "id": "Git.Git", "name": "Git" },
      { "kind": "windows", "id": "longPaths", "value": true },
      { "kind": "git", "id": "init.defaultBranch", "value": "main" }
    ] },
    "dev": { "items": [
      { "kind": "winget", "id": "OpenJS.NodeJS.LTS", "name": "Node.js" },
      { "kind": "psmodule", "id": "Pester", "minimumVersion": "5.5.0" }
    ] }
  }
}
```

A workspace definition adds `"device": { "items": [ ... ] }` with the same item format.

## Item kinds

| kind | id | Present when | Installed with |
|---|---|---|---|
| `winget` | winget package id (`source`: `winget` or `msstore`; optional `scope`, `override`) | `winget export` or `winget list` finds it | `winget install --exact --silent` |
| `psmodule` | PowerShell Gallery module (optional `minimumVersion`) | `Get-Module -ListAvailable` | `Install-PSResource` / `Install-Module`, current user |
| `npm` | global npm package | `npm ls -g` | `npm install -g` |
| `dotnettool` | .NET global tool package id | `dotnet tool list -g` | `dotnet tool install -g` |
| `command` | program name on PATH | `Get-Command` | its `installCommand` (PowerShell), if given |
| `windows` | `longPaths`, `developerMode` (true/false), `executionPolicy` (current user), `profileFolderName` (a name; check-only) | the setting's value | registry or `Set-ExecutionPolicy`; `profileFolderName` never (see below) |
| `git` | git config key | `git config --global` equals `value` | `git config --global` |
| `onedrive` | `personal` or `business` (`folder`: the account's full OneDrive folder path; `business` needs `tenantId`, which a workspace definition's item takes from its `azure.tenantId`) | the signed-in account syncs to `folder` | `business`: the OneDrive `DefaultRootDir` policy, before sign-in; `personal`: check-only (see below) |

Common fields:
- `name`: a display name.
- `install: false` with a `remedy`: a check-only item. It is reported, never installed. Use it
  for software another tool or a vendor sign-in owns.
- `roles`: the item applies only to devices with at least one of these roles. A workspace's
  developer tools can say `"roles": ["dev"]`, so a device without the `dev` role skips them.
- `detect`: a PowerShell expression that counts the item as present when its own probe cannot
  see it. For example, an app installed outside winget:
  `"detect": "Test-Path 'HKLM:\\SOFTWARE\\Vendor\\App'"`.

`installCommand` and `detect` run as you, from your own configuration. Review them the way you
would any script you run.

## Behaviour

- **Order and prerequisites:** items run in manifest order. An `npm`, `dotnettool` or `git`
  item whose tool is not on PATH yet shows **Blocked**. It is re-checked after earlier items
  install (PATH is refreshed), so one run can install Node.js and then its npm packages.
- **Administrator rights:** `longPaths` and `developerMode` need administrator rights. When
  `dg-device` is not elevated, it sets them together in one elevated step (one Windows prompt)
  at the end. Package installers ask for elevation themselves.
- **Never removes:** software not in the manifest is left alone. Plain `dg-device` never
  upgrades either.
- **Failures:** a failed install is reported and the run continues. Re-run `dg-device` to retry.

## The profile folder and OneDrive folders

Both are decided once, when an account is first set up. DeviceGuider checks them on every run
and sets what Windows lets it set beforehand.

**Profile folder (`profileFolderName`).** Windows names `C:\Users\<name>` when the account is
created. If you sign in with a Microsoft account during setup, the name comes from the email
address. A profile folder can't be renamed safely afterwards, so this item is check-only. Use it
with `tools/New-SetupAnswerFile.ps1`, which writes an `autounattend.xml` for the install USB:

```powershell
.\tools\New-SetupAnswerFile.ps1 -UserName Me -ComputerName HOME-DESKTOP -OutputPath E:\
```

With that file, setup creates a local administrator account with that name, signs it in once,
and skips the Microsoft account screens. Language, edition and the disk you install on stay
interactive, so a data drive is never touched by the file. Then link the Microsoft account
(Settings > Accounts > Your info > *Sign in with a Microsoft account instead*). The folder keeps
its name. The script is standalone and runs in Windows PowerShell 5.1. Remove the file from the
USB afterwards.

**OneDrive folders (`onedrive`).** Each OneDrive account chooses its folder's location when it
first signs in on a device. A folder that is already there, for example on a data drive you
didn't format, is reused if you choose it ("Use this location"), and OneDrive then reconciles it
with the cloud instead of downloading everything again.

- `business` (work or school): `dg-device` sets the OneDrive policy
  `HKLM\SOFTWARE\Policies\Microsoft\OneDrive\DefaultRootDir`, `<tenantId>` = the folder's parent,
  in its elevated step. When the account then signs in, OneDrive puts its folder there.
- `personal`: OneDrive has no location policy for personal accounts, so the item is check-only.
  It shows the location to choose in OneDrive setup (*Change location*).
- Once an account is signed in, the item is **Present** when it syncs to `folder`. If it syncs
  somewhere else, the item reports where, and how to move it (*Unlink this PC*, then sign in
  again and choose the location). DeviceGuider never moves a OneDrive folder itself.
- A `folder` on a drive the device doesn't have is reported, never created. Give such items a
  role (for example `"roles": ["datadrive"]`), so only the devices with that drive check them.

Re-running is safe. The policy is written once and then reported as set, and the checks only
read. Known folders (Desktop, Documents, Pictures) follow the OneDrive folder through OneDrive's
own folder backup. `dg-health` reports where they point.

## The drop list

`devices.json` can hold a `drop` list: things decided **not** to keep on any device.
"Drop" means **never (re)install**. DeviceGuider **never removes anything** itself.

```json
"drop": [
  { "name": "Example assistant", "match": ["ExampleAssistant*"], "reason": "crashes; not used" },
  { "name": "Example tool", "kind": "winget", "id": "Example.Tool", "match": ["Example Tool*"] }
]
```

| Field | Meaning |
|---|---|
| `name` | Required. What it is, in words |
| `kind` + `id` | A manifest item (same kinds as above). `dg-device` never plans it, even if a role or workspace lists it |
| `match` | Wildcards for startup program names. `dg-health` warns when a dropped program still starts at sign-in |
| `reason` | Why it was dropped, for the record |

An entry needs `kind` and `id`, or `match`, or both.

## The Windows lifecycle table

`dg-health` knows when each Windows 10 and 11 version stops getting updates. `devices.json` can rows (a version newer than the engine, an LTSC edition) or correct a date. A row replaces the's row for the same product and version; a date it leaves out is kept from the engine.

```json
"windowsLifecycle": [
  { "product": "Windows 11", "version": "27H2", "homePro": "2030-10-08", "estimated": true }
]
```

| Field | Meaning |
|---|---|
| `product` | `Windows 10` or `Windows 11` |
| `version` | As Windows shows it, e.g. `25H2` |
| `homePro` / `enterprise` | End of updates (`yyyy-MM-dd`) for Home and Pro, and for Enterprise and Education. At least one |
| `estimated` | `true` when the date is not yet on Microsoft's lifecycle page; `dg-health` says "about" |

## Upgrading manifest items (`-Upgrade`)

```powershell
dg-device -Upgrade -WhatIf   # which manifest items have a newer version
dg-device -Upgrade           # install what is missing, then upgrade those
```

- `-Upgrade` covers:
  - `winget` items (`winget upgrade`);
  - `npm` items (`npm outdated -g`);
  - `psmodule` items: the newest installed version against the PowerShell Gallery
    (`Find-PSResource`, or `Find-Module`), upgraded with `Update-PSResource` (or `Update-Module`)
    for the current user;
  - `dotnettool` items: the installed version against nuget.org's stable versions, upgraded with
    `dotnet tool update -g`.
- Only items the manifest installs are upgraded. Check-only items (`"install": false`) and
  software outside the manifest are never touched.
- The gallery and nuget.org are asked only under `-Upgrade`.

## Exporting a WinGet Configuration file (`-Export`)

```powershell
dg-device -Export .\device.winget
winget configure test -f .\device.winget    # Microsoft's own check of the same packages
```

The file lists this device's `winget` items (its roles plus its workspaces) as
`Microsoft.WinGet.DSC/WinGetPackage` resources, in WinGet Configuration schema 0.2.

These have no WinGet Configuration equivalent, so they are listed in the file as comments:
- other item kinds;
- check-only items;
- installer overrides.

Export probes nothing, so it is instant. Use the file to compare against Microsoft's tooling,
or to set up a device that doesn't have DeviceGuider.
