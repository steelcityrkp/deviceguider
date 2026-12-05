# Browser profiles per workspace

Websites keep their logins in the browser, not in a tool's login store: claude.ai, Basecamp and
the Azure portal remember **one** person per browser profile. With several workspaces that means
signing out and in, or the wrong person in the wrong place (two workspaces in the same Basecamp
account as different people, for example).

DeviceGuider gives each workspace its own **Microsoft Edge profile**: its own cookies, site
sign-ins, saved passwords, extensions, history and (optionally) Edge sync account. Same pattern as
the other tools: Edge keeps the logins; DeviceGuider picks the profile, opens it, and reports on it.

## Commands

| Command | What it does |
|---|---|
| `edge-<ws> [url ...]` | Opens Edge in the workspace's profile, at the given addresses or the workspace's start page. A profile that does not exist yet is created (named) first |
| `dg-edge-provision` | For every workspace with a `browser` section: creates a missing profile, writes its start page and a Start menu shortcut (`DeviceGuider\Edge - <name>`). `-WhatIf` shows the plan, `-Workspace <ws>` limits it |
| `dg-edge-adopt <ws> <profile>` | Assigns an existing profile to a workspace on this device, by folder (`Default`, `Profile 2`) or by the name Edge shows |
| `dg-map` | Rows **Edge profile** (exists, and signed in to Edge or local only) and **Edge extensions** (the definition's extensions installed in that profile) |

## Configuration

An optional `browser` section in the workspace definition (`config/workspaces/<id>.json`)
switches the feature on for that workspace:

```json
"browser": {
  "profileName": "Acme Corp",
  "extensions": [ { "name": "Claude", "id": "fcoeoabgfenejglbffodgkkbkcdhcgfn" } ],
  "links": [ { "name": "Acme intranet", "url": "https://intranet.acme.example/" } ]
}
```

| Field | Meaning |
|---|---|
| `profileName` | The name a **new** profile gets (default: the workspace's name). Unique across workspaces. Existing profiles keep the name you gave them |
| `extensions` | Extensions this profile should have, by name and store id (the 32 letters at the end of the extension's Edge Add-ons or Chrome Web Store address). Checked, not installed: `dg-map` gives the store link to install a missing one |
| `links` | Extra links for the start page (http or https) |

The start page also lists links derived from the rest of the definition: Claude (when the
workspace has a `claude` section), the Azure portal **in the workspace's directory**
(`portal.azure.com/#@<tenantId>`), the Basecamp account (`3.basecamp.com/<accountId>`) and each
GitHub organization. The page is a local file in `%LOCALAPPDATA%\DeviceGuider\browser` (it holds
directory and account ids).

## Which profile belongs to which workspace

Device state, because Edge names profile folders per device: `%LOCALAPPDATA%\DeviceGuider\browser\edge.json`,
written by `dg-edge-adopt`. A workspace with no assignment uses the profile folder `DG-<id>`,
which `dg-edge-provision` or `edge-<ws>` creates. A typical first setup:

```powershell
dg-edge-adopt home Default      # the profile you already use becomes the personal workspace's
dg-edge-provision -WhatIf       # then: dg-edge-provision
edge-acme                       # first open: sign in to the sites (and optionally to Edge) as Acme
dg-map
```

## How a profile is created

DeviceGuider never edits a profile that exists. To create one, it makes the empty profile folder
with a single setting, the profile's name; Edge creates everything else the first time the profile
is opened and lists it under that name in its profile menu. Edge can be running meanwhile.
`Local State` (Edge's list of profiles) is only read: for names, and whether a profile is signed in
to Edge (not which account).

## New tab and start pages (by hand, once per profile)

Edge offers a custom new tab address only through policy, which applies to every profile and
marks Edge as managed. So these are set by hand in each profile (Edge sync carries them to other
devices for a signed-in profile):

1. `edge-<ws> edge://settings/startHomeNTP`
2. **When Edge starts**: *Open these pages* → the workspace's start page
   (`file:///<%LOCALAPPDATA%>/DeviceGuider/browser/start-<ws>.html`).
3. **Show home button** on, set to the same address.
4. On a new tab, the gear icon → turn **Content** off (or choose the *Focused* layout) to remove
   the feed.

## Renaming a profile

Edge renames profiles from its own settings (`edge-<ws> edge://settings/profiles`, then *Edit*).
`dg-map` warns when a profile's name in Edge differs from the definition's `profileName`.

## Limits

- **Not a security boundary.** Every profile belongs to the same Windows user; any program running
  as that user can read them. Profiles keep sign-ins apart; they do not protect one workspace from
  another.
- **No routing by address.** All workspaces use the same sites, so the context is chosen by which
  profile you open (`edge-<ws>`, the Start menu shortcut, Edge's profile menu), not by the link.
  Links opened from other applications go to the profile Edge last used.
- **Signing a profile in to Edge is optional.** A profile without an Edge sign-in keeps its site
  logins locally. If you sign a profile in to sync with an organization's work account, Edge may
  ask to let the organization manage the device: choose to sign in to **this app only**, or the
  organization's policies may apply to the whole device.
- **Extensions are not installed** by DeviceGuider: installing them would need Edge policies, which
  mark Edge as "managed by your organization". Edge sync restores them in a signed-in profile.
- Edge only, Windows only. Removing a profile is done in Edge (Settings > Profiles), never by
  DeviceGuider.
