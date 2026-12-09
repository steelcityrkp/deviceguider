# Workspace sync: repositories, workspace files, commit identity

Your workspace *definitions* travel with your configuration. Until v0.20, the *content* of a
workspace did not: a new device got empty workspace folders, and anything you kept beside your
repositories (a workspace's root `CLAUDE.md`, say) had to be copied by hand. Workspace sync
closes that gap, so one device can be rebuilt from another and kept in step with it.

| What | Where it lives | How it reaches another device |
|---|---|---|
| A file **inside a repository** (a repository's `CLAUDE.md`, code, docs) | the repository | commit and push; `git pull` there (or `dg-sync -Repositories`) |
| **Which repositories** a workspace has | the definition's `repositories` | `dg-ws-repos` clones the missing ones |
| A **workspace file**: in the workspace folder, in no repository | the configuration's `assets`, listed in the definition's `files` | `dg-ws-files` writes it; `dg-ws-files -Capture` brings an edit back |
| Your **commit email** per workspace | the definition's `git` section | `dg-ws-identity -Apply` (part of `dg-sync` and the bootstrap) |
| The **engine and configuration** themselves | their repositories | `dg-sync` pulls, tests, installs, then does all of the above |

## Declaring repositories and files

In `config/workspaces/<id>.json`:

```json
{
  "schemaVersion": 1,
  "workspace": "acme",
  "repositories": [
    { "url": "https://github.com/acme-corp/acme-app.git" },
    { "url": "https://github.com/acme-corp/infrastructure.git", "directory": "ops/infrastructure" }
  ],
  "files": [
    { "path": "CLAUDE.md", "source": "workspaces/acme/CLAUDE.md" }
  ],
  "git": { "userEmail": "me@acme.example", "userName": "Me" }
}
```

| Field | Rules |
|---|---|
| `repositories[].url` | what `git clone` takes: `https://`, `ssh://`, `file://` or `user@host:path` |
| `repositories[].directory` | optional: where it goes, relative to the workspace folder (default: the address's last part, without `.git`); no drive, no `..`; unique |
| `files[].path` | the file, relative to the workspace folder; no drive, no `..`; not inside a listed repository (that file travels with its repository) |
| `files[].source` | the original, relative to your configuration's `assets` folder. It may not exist yet: the file is then *not captured yet*, and the first `dg-ws-files -Capture` brings it in |
| `git.userEmail`, optional `git.userName` | the commit identity for the workspace's repositories, on every device (without `userName`, the global one is used) |
| `description` | optional, on either |

You don't have to type the list: `dg-ws-repos <ws> -Discover` prints a ready-to-paste
`repositories` section from the checkouts already in that workspace on this device. It reads only
their remote addresses.

## `dg-ws-repos`: repositories

```powershell
dg-ws-repos -WhatIf        # the plan
dg-ws-repos                # clone what is missing (all workspaces, or: dg-ws-repos acme)
dg-ws-repos -Pull          # also fast-forward clean checkouts that have an upstream
dg-ws-repos acme -Discover # a "repositories" section from what is here
```

A missing folder or an empty one is cloned, and the clone is verified: its `origin` must be the
declared address. Everything else is reported and left alone: a checkout of another repository, a
folder with other content, a missing workspace folder. An existing checkout is never changed
except by `-Pull`, which only fast-forwards (no merge, no rebase) and skips checkouts with local
changes. Private repositories use whatever git login the device has; on a new device, Git
Credential Manager asks you to sign in once.

## `dg-ws-files`: workspace files

DeviceGuider compares four things for each file: the file **here**, the **installed**
configuration's copy, your configuration **checkout**'s copy, and what it last **applied or
captured** here (recorded in `%LOCALAPPDATA%\DeviceGuider\workspaces\files.json`).

| State | Meaning | `dg-ws-files` | `dg-ws-files -Capture` |
|---|---|---|---|
| InSync | here = configuration | nothing to do | nothing to do |
| NotCaptured | here, but not in the configuration yet | **kept** | copies it into the configuration checkout |
| Absent | declared, but neither here nor in the configuration | nothing to do | |
| Create | not here | writes it | |
| Update | unchanged here; the configuration has a newer version | writes it (old one backed up) | |
| ChangedHere | edited here since it was applied | **kept** | copies it into the configuration checkout |
| Differs | here before DeviceGuider managed it, with other content | **kept** (`-Force` replaces it, with a backup) | copies it into the configuration checkout |
| Conflict | changed here *and* in the configuration | **kept** (`-Force` takes the configuration's) | with `-Force`: keeps yours |
| NotInstalled | your configuration checkout has a version that is not installed yet | waits: run `Install.ps1` or `dg-sync` | waits |
| Release | no longer declared | forgets it; the file stays | |

A file edited here is never overwritten silently. Replaced files are backed up to
`%LOCALAPPDATA%\DeviceGuider\backups\workspaces` first. `-WhatIf` shows the plan.

## `dg-ws-identity`: who your commits are from

Normally the identity is in the definition (`"git": { "userEmail": ... }`), so it is the same on
every device and changes travel with the configuration:

```powershell
dg-ws-identity                                  # every workspace's identity on this device
dg-ws-identity -Apply                           # apply the configuration's identities (dg-sync does this)
dg-ws-identity acme -Email me@acme.example      # a workspace without a git section: this device only
dg-ws-identity acme -Remove                     # remove a device-only identity
```

The identity is written to `%LOCALAPPDATA%\DeviceGuider\git\<ws>.gitconfig` and included from your
global git configuration with `includeIf "gitdir/i:<workspace folder>/"`. Every repository in the
workspace, including ones cloned later, commits with that email. A repository's own `user.email`
(`git config --local`) still wins. `dg-doctor` reports an identity that is *outdated* (the
configuration changed) or *not applied*; `-Apply` fixes both, and follows a moved workspace root.

Why a commit email may sit in configuration when login emails may not: it is published in every
commit you push anyway. Login emails and org ids stay device-local (identity contracts).

## `dg-sync`: one command to catch up

```powershell
dg-sync                 # pull engine + configuration (+ layers), test if the engine changed, install,
                        # then dg-ws-repos, dg-ws-files and dg-ws-identity -Apply
dg-sync -Repositories   # also fast-forward every declared repository
dg-sync -WhatIf         # the plan
```

Only clean checkouts are pulled, and only by fast-forward. `dg-sync` tells you when your
configuration has changes that aren't committed or pushed. It never commits or pushes; that stays
with you.

## The loop between two devices

On the device where you change something:
1. Edit wherever you work, for example the workspace's `CLAUDE.md`.
2. `dg-doctor` (or `dg-map`) shows *changed here* (or *not captured yet* for a file just declared).
   Run `dg-ws-files -Capture`.
3. Commit and push the configuration repository.

On the other device:
4. `dg-sync`. It pulls, installs, and writes the new version, unless you changed that file there
   too, in which case it reports a conflict and keeps both.

Changes inside repositories need none of this: commit, push, then `git pull` (or
`dg-sync -Repositories`) on the other device.

## In `dg-doctor` and `dg-map`

Per workspace: **Repositories** (here, missing, or needing a look), **Workspace files** (in step,
changed here, not captured yet, not installed, conflict) and **Commit identity** (applied, not
applied, outdated, the global email, or none). These are local checks: no network, so they run in every mode.
