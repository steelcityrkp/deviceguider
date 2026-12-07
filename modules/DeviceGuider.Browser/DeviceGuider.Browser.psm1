#Requires -Version 7.2
<#
    DeviceGuider.Browser
    One Microsoft Edge profile per workspace: its own cookies, sign-ins and extensions, so the same
    site (claude.ai, Basecamp, the Azure portal) can be signed in as a different person in each
    workspace. Same pattern as the other tools: Edge keeps every login in its own profile;
    DeviceGuider only picks the profile, opens it, and reports on it.

    - edge-<ws> [url ...]  opens the workspace's profile (its start page when no url is given)
    - dg-edge-provision    creates missing profiles (named), start pages and Start menu shortcuts
    - dg-edge-adopt        assigns an existing profile (for example 'Default') to a workspace
    - dg-edge-newtab       builds a small extension that makes the start page each new tab (loaded
                           by hand, once per profile, with Load unpacked)
    Which profile belongs to which workspace is device state (%LOCALAPPDATA%\DeviceGuider\browser);
    a workspace without an assignment uses the profile folder 'DG-<id>'.

    Never edits a profile that exists: a new profile is created by writing only its name into an
    empty profile folder, which Edge then initializes on first use. Reads Edge's 'Local State'
    only for profile names and whether a profile is signed in to Edge (never which account).
#>
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Core\DeviceGuider.Core.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Workspaces\DeviceGuider.Workspaces.psm1')
Import-Module (Join-Path $PSScriptRoot '..\DeviceGuider.Context\DeviceGuider.Context.psm1')

#region Edge on this device

function Get-DGEdgeUserDataDirectory {
    <# Edge's user data folder. Overrides: DG_EDGE_USER_DATA_DIR (tests), then device.json providers.edge.userDataDir. #>
    [CmdletBinding()] param()
    if ($env:DG_EDGE_USER_DATA_DIR) { return $env:DG_EDGE_USER_DATA_DIR }
    $o = $null; try { $o = Get-DGDeviceSetting -Name 'providers.edge.userDataDir' } catch { }
    if ($o) { return (Expand-DGPath $o) }
    return [System.IO.Path]::Join($env:LOCALAPPDATA, 'Microsoft', 'Edge', 'User Data')
}

function Get-DGEdgeExecutable {
    <# msedge.exe, or $null. Device override: device.json providers.edge.executable. #>
    [CmdletBinding()] param()
    $o = $null; try { $o = Get-DGDeviceSetting -Name 'providers.edge.executable' } catch { }
    if ($o) { return $(if (Test-Path -LiteralPath $o -PathType Leaf) { $o } else { $null }) }
    foreach ($hive in 'HKCU:', 'HKLM:') {
        $p = Get-ItemProperty -LiteralPath "$hive\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe" -ErrorAction SilentlyContinue
        if ($p -and $null -ne $p.PSObject.Properties['(default)'] -and (Test-Path -LiteralPath $p.'(default)' -PathType Leaf)) { return $p.'(default)' }
    }
    foreach ($base in ${env:ProgramFiles(x86)}, $env:ProgramFiles) {
        if (-not $base) { continue }
        $c = [System.IO.Path]::Join($base, 'Microsoft', 'Edge', 'Application', 'msedge.exe')
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Get-DGEdgeProfile {
    <#
        Edge profiles on this device: Directory, Name, SignedIn (to Edge; the account is not read),
        Exists (the folder is there). From Edge's Local State, plus profile folders not yet in it.
    #>
    [CmdletBinding()] param([string]$UserDataDirectory = (Get-DGEdgeUserDataDirectory))
    $seen = @{}
    $ls = $null
    $lsPath = Join-Path $UserDataDirectory 'Local State'
    if (Test-Path -LiteralPath $lsPath -PathType Leaf) { try { $ls = Get-Content -LiteralPath $lsPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 64 } catch { } }
    $cache = Get-DGDefinitionProp (Get-DGDefinitionProp $ls 'profile') 'info_cache'
    if ($cache) {
        foreach ($p in $cache.PSObject.Properties) {
            $seen[$p.Name.ToLowerInvariant()] = $true
            [pscustomobject]@{
                Directory = $p.Name; Name = [string](Get-DGDefinitionProp $p.Value 'name')
                SignedIn  = -not [string]::IsNullOrEmpty([string](Get-DGDefinitionProp $p.Value 'user_name'))
                Exists    = Test-Path -LiteralPath (Join-Path $UserDataDirectory $p.Name) -PathType Container
            }
        }
    }
    # Folders Edge has not registered yet, such as one DeviceGuider prepared and Edge has not opened.
    foreach ($d in @(Get-ChildItem -LiteralPath $UserDataDirectory -Directory -ErrorAction SilentlyContinue)) {
        if ($seen.ContainsKey($d.Name.ToLowerInvariant())) { continue }
        $prefs = Join-Path $d.FullName 'Preferences'
        if (-not (Test-Path -LiteralPath $prefs -PathType Leaf)) { continue }
        $n = ''; try { $n = [string](Get-DGDefinitionProp (Get-DGDefinitionProp (Get-Content -LiteralPath $prefs -Raw -Encoding utf8 | ConvertFrom-Json -Depth 64) 'profile') 'name') } catch { }
        [pscustomobject]@{ Directory = $d.Name; Name = $n; SignedIn = $false; Exists = $true }
    }
}

#endregion

#region Workspace profiles

function Get-DGEdgeAssignmentPath { [CmdletBinding()] param() [System.IO.Path]::Join((Get-DGInstallRoot), 'browser', 'edge.json') }

function Get-DGEdgeAssignment {
    <# Device-local: workspace id -> Edge profile folder, for profiles adopted with dg-edge-adopt. #>
    [CmdletBinding()] param()
    $r = @{}
    $path = Get-DGEdgeAssignmentPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $r }
    $j = Read-DGJson -Path $path -Description 'Edge profile assignments'
    $p = Get-DGDefinitionProp $j 'profiles'
    if ($p) { foreach ($e in $p.PSObject.Properties) { $r[$e.Name] = [string]$e.Value } }
    return $r
}

function Get-DGEdgeWorkspace {
    <#
        Every workspace whose definition has a 'browser' section, with its Edge profile on this
        device: ProfileDirectory, Adopted, WantedName, Exists, Name, SignedIn, Extensions (wanted,
        with Installed), StartPage.
    #>
    [CmdletBinding()] param([string]$Workspace)
    $data = Get-DGEdgeUserDataDirectory
    $assigned = Get-DGEdgeAssignment
    $profiles = @(Get-DGEdgeProfile -UserDataDirectory $data)
    foreach ($d in @(Get-DGWorkspaceDefinition | Where-Object Browser)) {
        if ($Workspace -and $d.Workspace -ne $Workspace) { continue }
        $dir = if ($assigned.ContainsKey($d.Workspace)) { $assigned[$d.Workspace] } else { "DG-$($d.Workspace)" }
        $p = $profiles | Where-Object { $_.Directory -eq $dir } | Select-Object -First 1
        $path = Join-Path $data $dir
        $exists = Test-Path -LiteralPath $path -PathType Container
        $ext = foreach ($x in $d.Browser.Extensions) {
            [pscustomobject]@{ Name = $x.Name; Id = $x.Id; Installed = $exists -and (Test-Path -LiteralPath ([System.IO.Path]::Join($path, 'Extensions', $x.Id)) -PathType Container) }
        }
        [pscustomobject]@{
            Workspace = $d.Workspace; Definition = $d; UserDataDirectory = $data
            ProfileDirectory = $dir; ProfilePath = $path; Adopted = $assigned.ContainsKey($d.Workspace)
            WantedName = $d.Browser.ProfileName; Exists = $exists
            Name = $(if ($p -and $p.Name) { $p.Name } else { '' }); SignedIn = [bool]($p -and $p.SignedIn)
            Extensions = @($ext)
            StartPage = [System.IO.Path]::Join((Get-DGInstallRoot), 'browser', "start-$($d.Workspace).html")
            NewTab = [System.IO.Path]::Join((Get-DGInstallRoot), 'browser', "newtab-$($d.Workspace)")
        }
    }
}

function Get-DGEdgeStartLink {
    <#
        The links on a workspace's start page: derived from its definition (Claude, the Azure portal
        in its directory, its Basecamp account, its GitHub organizations), then the definition's
        own browser.links.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)]$Definition)
    $d = $Definition
    if ($d.Claude) { [pscustomobject]@{ Name = 'Claude'; Url = 'https://claude.ai/' } }
    if ($d.Azure) { [pscustomobject]@{ Name = "Azure portal$(if ($d.Azure.TenantName) { ": $($d.Azure.TenantName)" })"; Url = $(if ($d.Azure.TenantId) { "https://portal.azure.com/#@$($d.Azure.TenantId)" } else { 'https://portal.azure.com/' }) } }
    if ($d.Basecamp) { [pscustomobject]@{ Name = "Basecamp$(if ($d.Basecamp.AccountName) { ": $($d.Basecamp.AccountName)" })"; Url = $(if ($d.Basecamp.AccountId) { "https://3.basecamp.com/$($d.Basecamp.AccountId)" } else { 'https://launchpad.37signals.com/' }) } }
    if ($d.GitHub) { foreach ($o in $d.GitHub.Orgs) { [pscustomobject]@{ Name = "GitHub: $o"; Url = "https://github.com/$o" } } }
    foreach ($l in $d.Browser.Links) { $l }
}

function Get-DGEdgeStartPageHtml {
    <# The workspace's start page, as HTML (no scripts: it is also the new tab page, where Edge allows none inline). #>
    [CmdletBinding()] param([Parameter(Mandatory)]$EdgeWorkspace)
    $w = $EdgeWorkspace
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $ws = Get-DGWorkspace | Where-Object Id -eq $w.Workspace | Select-Object -First 1
    $title = if ($ws -and $ws.Name) { $ws.Name } else { $w.Workspace }
    $items = (@(Get-DGEdgeStartLink -Definition $w.Definition) | ForEach-Object { "<li><a href=""$(& $enc $_.Url)"">$(& $enc $_.Name)</a></li>" }) -join "`n"
    $html = @"
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>$(& $enc $title)</title>
<style>
:root{color-scheme:light dark;--fg:#1f2328;--muted:#656d76;--bg:#fff;--card:#f6f8fa;--link:#0969da}
@media (prefers-color-scheme:dark){:root{--fg:#e6edf3;--muted:#8d96a0;--bg:#0d1117;--card:#161b22;--link:#4493f8}}
body{font:16px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif;color:var(--fg);background:var(--bg);margin:3rem auto;max-width:40rem;padding:0 1.5rem}
h1{font-size:1.6rem;margin:0}p{color:var(--muted);margin:.25rem 0 2rem}
ul{list-style:none;padding:0;display:grid;gap:.6rem}a{display:block;background:var(--card);border-radius:8px;padding:.8rem 1rem;color:var(--link);text-decoration:none;font-weight:600}a:hover{text-decoration:underline}
</style></head><body>
<h1>$(& $enc $title)</h1><p>Edge profile for the $(& $enc $w.Workspace) workspace &middot; DeviceGuider</p>
<ul>
$items
</ul></body></html>
"@
    return $html
}

function Write-DGEdgeStartPage {
    <# Writes the workspace's start page (local file: it holds directory and account ids). Returns its path. #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)]$EdgeWorkspace)
    $w = $EdgeWorkspace
    $html = Get-DGEdgeStartPageHtml -EdgeWorkspace $w
    if ($PSCmdlet.ShouldProcess($w.StartPage, 'Write workspace start page')) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $w.StartPage) -Force | Out-Null
        $current = if (Test-Path -LiteralPath $w.StartPage) { [System.IO.File]::ReadAllText($w.StartPage) } else { $null }
        if ($current -ne $html) { [System.IO.File]::WriteAllText($w.StartPage, $html, [System.Text.UTF8Encoding]::new($false)) }
    }
    return $w.StartPage
}

function New-DGEdgeProfileFolder {
    <#
        Prepares a new profile: an empty profile folder holding only its name. Edge creates the rest
        on first use and registers it under that name. Refuses an existing folder.
    #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)]$EdgeWorkspace)
    $w = $EdgeWorkspace
    if (Test-Path -LiteralPath $w.ProfilePath) { throw "Edge profile folder already exists: $($w.ProfilePath)" }
    if (-not (Test-Path -LiteralPath $w.UserDataDirectory -PathType Container)) { throw "Edge user data folder not found: $($w.UserDataDirectory). Open Edge once, then retry." }
    if ($PSCmdlet.ShouldProcess($w.ProfilePath, "Create Edge profile '$($w.WantedName)'")) {
        New-Item -ItemType Directory -Path $w.ProfilePath | Out-Null
        $json = [ordered]@{ profile = [ordered]@{ name = $w.WantedName } } | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText((Join-Path $w.ProfilePath 'Preferences'), $json, [System.Text.UTF8Encoding]::new($false))
    }
}

function Get-DGEdgeShortcutDirectory { [CmdletBinding()] param() [Environment]::GetFolderPath('Programs') }

function Get-DGEdgeArgument([string]$ProfileDirectory, [string[]]$Url) {
    @("--profile-directory=`"$ProfileDirectory`"") + @($Url | ForEach-Object { "`"$_`"" })
}

function Get-DGEdgeAppUserModelId {
    <#
        The Windows app id Edge gives a profile's windows (Chromium's scheme): 'MSEdge' for the
        default profile in the default user data folder, otherwise 'MSEdge.' + the user data folder
        and profile folder names joined by '.', keeping only letters, digits and dots
        ('User Data\DG-acme' -> 'MSEdge.UserData.DGacme'). A shortcut with the same id opens that
        profile and its windows group under it on the taskbar.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$UserDataDirectory, [Parameter(Mandatory)][string]$ProfileDirectory)
    $default = [System.IO.Path]::Join($env:LOCALAPPDATA, 'Microsoft', 'Edge', 'User Data')
    if ($ProfileDirectory -eq 'Default' -and (Test-DGSamePath $UserDataDirectory $default)) { return 'MSEdge' }
    $joined = "$(Split-Path -Leaf $UserDataDirectory.TrimEnd('\', '/')).$ProfileDirectory"
    return 'MSEdge.' + ($joined -replace '[^A-Za-z0-9.]', '')
}

function Initialize-DGShellLinkType {
    <# Compiles the small helper that reads and writes System.AppUserModel.ID in .lnk files (WScript.Shell cannot). #>
    [CmdletBinding()] param()
    if (-not ('DeviceGuider.ShellLinkId' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace DeviceGuider {
    public static class ShellLinkId {
        [StructLayout(LayoutKind.Sequential, Pack = 4)] struct PROPERTYKEY { public Guid fmtid; public uint pid; }
        [StructLayout(LayoutKind.Explicit)] struct PROPVARIANT { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; [FieldOffset(16)] public IntPtr p2; }
        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPropertyStore { void GetCount(out uint c); void GetAt(uint i, out PROPERTYKEY k); void GetValue(ref PROPERTYKEY k, out PROPVARIANT v); void SetValue(ref PROPERTYKEY k, ref PROPVARIANT v); void Commit(); }
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        static extern void SHGetPropertyStoreFromParsingName(string path, IntPtr bc, int flags, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore ps);
        static PROPERTYKEY Key() { return new PROPERTYKEY { fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), pid = 5 }; }
        public static void Set(string path, string id) {
            var iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"); IPropertyStore ps;
            SHGetPropertyStoreFromParsingName(path, IntPtr.Zero, 2 /* GPS_READWRITE */, ref iid, out ps);
            var v = new PROPVARIANT { vt = 31 /* VT_LPWSTR */, p = Marshal.StringToCoTaskMemUni(id) };
            try { var k = Key(); ps.SetValue(ref k, ref v); ps.Commit(); }
            finally { Marshal.FreeCoTaskMem(v.p); Marshal.ReleaseComObject(ps); }
        }
        public static string Get(string path) {
            var iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"); IPropertyStore ps;
            SHGetPropertyStoreFromParsingName(path, IntPtr.Zero, 0, ref iid, out ps);
            try { var k = Key(); PROPVARIANT v; ps.GetValue(ref k, out v); return v.vt == 31 ? Marshal.PtrToStringUni(v.p) : null; }
            finally { Marshal.ReleaseComObject(ps); }
        }
    }
}
'@
    }
}

function Set-DGShortcutAppUserModelId {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$AppUserModelId)
    Initialize-DGShellLinkType
    [DeviceGuider.ShellLinkId]::Set($Path, $AppUserModelId)
}

function Get-DGShortcutAppUserModelId {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Path)
    Initialize-DGShellLinkType
    [DeviceGuider.ShellLinkId]::Get($Path)
}

function Test-DGEdgeShortcutForProfile {
    <# Whether shortcut arguments open the given profile folder: --profile-directory=<folder>, quoted or not, first. #>
    [CmdletBinding()] param([AllowEmptyString()][string]$Arguments, [Parameter(Mandatory)][string]$ProfileDirectory)
    $d = [regex]::Escape($ProfileDirectory)
    return [bool]($Arguments -match "^\s*--profile-directory=(`"$d`"|$d)(\s|$)")
}

function Set-DGEdgeShortcut {
    <#
        Start menu shortcut '<profile name> - Edge' (Edge's own naming) that opens the workspace's
        profile at its start page, carrying the profile's app id so pins open that profile and its
        windows group under them. Rewrites only shortcuts DeviceGuider wrote for this profile.
    #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)]$EdgeWorkspace, [Parameter(Mandatory)][string]$Executable)
    $w = $EdgeWorkspace
    $dir = Get-DGEdgeShortcutDirectory
    $lnk = Join-Path $dir "$($w.WantedName -replace '[\\/:*?"<>|]', '_') - Edge.lnk"
    $startUri = ([System.Uri]$w.StartPage).AbsoluteUri
    $arguments = (Get-DGEdgeArgument $w.ProfileDirectory @($startUri)) -join ' '
    $icon = Join-Path $w.ProfilePath 'Edge Profile.ico'
    $iconLocation = if (Test-Path -LiteralPath $icon -PathType Leaf) { "$icon,0" } else { "$Executable,0" }
    $shell = New-Object -ComObject WScript.Shell
    try {
        if (Test-Path -LiteralPath $lnk) {
            $old = $shell.CreateShortcut($lnk)
            # Ours, or Edge's rewrite of ours: Edge updates profile shortcuts in its own form (profile
            # folder unquoted, plus --source-shortcut-location). Either opens this profile.
            if (-not (Test-DGEdgeShortcutForProfile -Arguments $old.Arguments -ProfileDirectory $w.ProfileDirectory)) { Write-Warning "Left alone: $lnk exists and does not open this profile."; return $null }
        }
        if ($PSCmdlet.ShouldProcess($lnk, 'Write Start menu shortcut')) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            # Recreated rather than updated, so no property from an earlier version lingers.
            if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk }
            $s = $shell.CreateShortcut($lnk)
            $s.TargetPath = $Executable; $s.Arguments = $arguments; $s.IconLocation = $iconLocation
            $s.Description = "Microsoft Edge: $($w.WantedName) ($($w.Workspace) workspace)"
            $s.Save()
            # The default profile's id is Edge's own ('MSEdge'): Start would fold the shortcut into
            # 'Microsoft Edge', so it keeps no id (its windows group with Edge's icon anyway).
            $id = Get-DGEdgeAppUserModelId -UserDataDirectory $w.UserDataDirectory -ProfileDirectory $w.ProfileDirectory
            if ($id -ne 'MSEdge') { Set-DGShortcutAppUserModelId -Path $lnk -AppUserModelId $id }
        }
    }
    finally { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
    return $lnk
}

function Start-DGEdgeProcess {
    <# Starts Edge detached (separated for tests). #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Executable, [Parameter(Mandatory)][string[]]$ArgumentList)
    Start-Process -FilePath $Executable -ArgumentList $ArgumentList | Out-Null
}

function Open-DGEdgeWorkspace {
    <#
        edge-<ws> [url ...]: opens Edge in the workspace's profile, at the given addresses or its
        start page. A profile that does not exist yet is created with the workspace's name first.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Workspace, [Parameter(ValueFromRemainingArguments)][string[]]$Url)
    $w = Get-DGEdgeWorkspace -Workspace $Workspace
    if (-not $w) { throw "Workspace '$Workspace' has no 'browser' section in its definition (config/workspaces/$Workspace.json)." }
    $exe = Get-DGEdgeExecutable
    if (-not $exe) { throw 'Microsoft Edge was not found on this device.' }
    if (-not $w.Exists) { New-DGEdgeProfileFolder -EdgeWorkspace $w }
    $targets = @($Url | Where-Object { $_ })
    if (-not $targets) { $targets = @(([System.Uri](Write-DGEdgeStartPage -EdgeWorkspace $w)).AbsoluteUri) }
    Start-DGEdgeProcess -Executable $exe -ArgumentList (Get-DGEdgeArgument $w.ProfileDirectory $targets)
}

function Get-DGEdgeBrowserCommand {
    <#
        The BROWSER value for a workspace context: Edge in the workspace's own profile, as
        '"<msedge.exe>" --profile-directory="<folder>"' (tools append the address). $null when the
        workspace has no browser section, its profile does not exist yet (Edge would create an
        unnamed one; run dg-edge-provision) or Edge is not installed: tools then use the default
        browser. Claude Code honours BROWSER; the Azure and Basecamp CLIs do not (their login
        remedies use device codes opened with edge-<ws> instead).
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Workspace)
    $w = Get-DGEdgeWorkspace -Workspace $Workspace
    if (-not $w -or -not $w.Exists) { return $null }
    $exe = Get-DGEdgeExecutable
    if (-not $exe) { return $null }
    return "`"$exe`" --profile-directory=`"$($w.ProfileDirectory)`""
}

Register-DGContextVariable -Name 'BROWSER' -Resolver { param($Id) Get-DGEdgeBrowserCommand -Workspace $Id }

function Invoke-DGEdgeProvision {
    <#
        dg-edge-provision: for every workspace with a 'browser' section, creates a missing profile
        (named, empty: Edge initializes it), writes its start page and its Start menu shortcut.
        Existing profiles are never changed. -WhatIf shows the plan.
    #>
    [CmdletBinding(SupportsShouldProcess)] param([string]$Workspace)
    $exe = Get-DGEdgeExecutable
    if (-not $exe) { throw 'Microsoft Edge was not found on this device.' }
    foreach ($w in @(Get-DGEdgeWorkspace -Workspace $Workspace)) {
        $action = 'InSync'
        if (-not $w.Exists) { New-DGEdgeProfileFolder -EdgeWorkspace $w -WhatIf:$WhatIfPreference; $action = 'Created' }
        $page = Write-DGEdgeStartPage -EdgeWorkspace $w -WhatIf:$WhatIfPreference
        $lnk = Set-DGEdgeShortcut -EdgeWorkspace $w -Executable $exe -WhatIf:$WhatIfPreference
        # A new tab extension already built is kept in step with the start page; none is built here.
        if (Test-Path -LiteralPath (Join-Path $w.NewTab 'manifest.json') -PathType Leaf) { Write-DGEdgeNewTab -EdgeWorkspace $w -WhatIf:$WhatIfPreference | Out-Null }
        [pscustomobject]@{ Workspace = $w.Workspace; Profile = "$($w.ProfileDirectory) ($(if ($w.Name) { $w.Name } else { $w.WantedName }))"; Action = $(if ($WhatIfPreference -and $action -eq 'Created') { 'WouldCreate' } else { $action }); StartPage = $page; Shortcut = $lnk }
    }
}

function Set-DGEdgeAdoption {
    <#
        dg-edge-adopt <workspace> <profile>: assigns an existing Edge profile (its folder, such as
        'Default', or its name as Edge shows it) to a workspace. Recorded on this device only.
    #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory, Position = 0)][string]$Workspace, [Parameter(Mandatory, Position = 1)][string]$Name)
    $w = Get-DGEdgeWorkspace -Workspace $Workspace
    if (-not $w) { throw "Workspace '$Workspace' has no 'browser' section in its definition (config/workspaces/$Workspace.json)." }
    $profiles = @(Get-DGEdgeProfile | Where-Object Exists)
    $match = @($profiles | Where-Object { $_.Directory -eq $Name })
    if (-not $match) { $match = @($profiles | Where-Object { $_.Name -eq $Name }) }
    if ($match.Count -ne 1) { throw "Edge profile '$Name' $(if ($match.Count) { 'matches more than one profile; use its folder name' } else { 'was not found' }). Profiles: $((($profiles | ForEach-Object { "$($_.Directory) ($($_.Name))" }) -join ', '))." }
    $dir = $match[0].Directory
    $assigned = Get-DGEdgeAssignment
    $other = @(Get-DGEdgeWorkspace | Where-Object { $_.Workspace -ne $Workspace -and $_.ProfileDirectory -eq $dir })
    if ($other) { throw "Edge profile '$dir' already belongs to workspace '$($other[0].Workspace)'." }
    $assigned[$Workspace] = $dir
    if ($PSCmdlet.ShouldProcess((Get-DGEdgeAssignmentPath), "Assign Edge profile '$dir' to workspace '$Workspace'")) {
        $sorted = [ordered]@{}; foreach ($k in $assigned.Keys | Sort-Object) { $sorted[$k] = $assigned[$k] }
        Write-DGJson -Path (Get-DGEdgeAssignmentPath) -InputObject ([ordered]@{ schemaVersion = 1; profiles = $sorted })
    }
}

#endregion

#region New tab page

function Get-DGEdgeLoadedExtension {
    <#
        Extensions a profile loaded from a folder (Edge's 'Load unpacked'): Id, Path, Enabled.
        Reads only the id, folder and disable reasons of each entry in the profile's preference files.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)][string]$ProfilePath)
    $seen = @{}
    foreach ($f in 'Secure Preferences', 'Preferences') {
        $p = Join-Path $ProfilePath $f
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        $j = $null; try { $j = Get-Content -LiteralPath $p -Raw -Encoding utf8 | ConvertFrom-Json -Depth 100 -AsHashtable } catch { continue }
        $settings = if ($j -and $j['extensions'] -is [System.Collections.IDictionary]) { $j['extensions']['settings'] } else { $null }
        if ($settings -isnot [System.Collections.IDictionary]) { continue }
        foreach ($id in $settings.Keys) {
            $e = $settings[$id]
            if ($seen.ContainsKey($id) -or $e -isnot [System.Collections.IDictionary] -or -not $e['path'] -or $e['location'] -ne 4) { continue }
            $seen[$id] = $true
            $reasons = $e['disable_reasons']
            $disabled = ($reasons -is [System.Collections.IEnumerable] -and $reasons -isnot [string] -and @($reasons).Count) -or ($reasons -is [ValueType] -and [long]$reasons -ne 0)
            [pscustomobject]@{ Id = $id; Path = [string]$e['path']; Enabled = -not $disabled }
        }
    }
}

function Get-DGEdgeNewTabContent {
    <# manifest.json and newtab.html for a workspace's new tab extension (the start page, bundled: Edge accepts no remote new tab). #>
    [CmdletBinding()] param([Parameter(Mandatory)]$EdgeWorkspace, [Parameter(Mandatory)][AllowEmptyString()][string]$StartPageHtml)
    $w = $EdgeWorkspace
    $manifest = [ordered]@{
        manifest_version     = 3
        name                 = "DeviceGuider new tab: $($w.WantedName)"
        version              = '1.0'
        description          = "Shows the DeviceGuider start page of the '$($w.Workspace)' workspace on every new tab. Built by dg-edge-newtab."
        chrome_url_overrides = [ordered]@{ newtab = 'newtab.html' }
    }
    [ordered]@{ 'manifest.json' = ($manifest | ConvertTo-Json -Depth 5); 'newtab.html' = $StartPageHtml }
}

function Get-DGEdgeNewTabState {
    <#
        A workspace's new tab extension: Built (its folder is there), Current (matches the start page
        the definition makes now), Loaded/Enabled (in the workspace's profile, from that folder),
        LoadedElsewhere (folders of other DeviceGuider new tab extensions this profile loaded).
    #>
    [CmdletBinding()] param([Parameter(Mandatory)]$EdgeWorkspace)
    $w = $EdgeWorkspace
    $built = Test-Path -LiteralPath (Join-Path $w.NewTab 'manifest.json') -PathType Leaf
    $current = $false
    if ($built) {
        $want = Get-DGEdgeNewTabContent -EdgeWorkspace $w -StartPageHtml (Get-DGEdgeStartPageHtml -EdgeWorkspace $w)
        $current = $true
        foreach ($k in $want.Keys) {
            $p = Join-Path $w.NewTab $k
            if (-not (Test-Path -LiteralPath $p -PathType Leaf) -or [System.IO.File]::ReadAllText($p) -ne $want[$k]) { $current = $false }
        }
    }
    $loaded = @(); $elsewhere = @()
    if ($w.Exists) {
        foreach ($e in @(Get-DGEdgeLoadedExtension -ProfilePath $w.ProfilePath)) {
            if (Test-DGSamePath $e.Path $w.NewTab) { $loaded += $e; continue }
            $m = Join-Path $e.Path 'manifest.json'
            $name = ''; try { if (Test-Path -LiteralPath $m -PathType Leaf) { $name = [string](Get-DGDefinitionProp (Get-Content -LiteralPath $m -Raw | ConvertFrom-Json) 'name') } } catch { }
            if ($name -like 'DeviceGuider new tab*') { $elsewhere += $e.Path }
        }
    }
    [pscustomobject]@{
        Built = $built; Current = $current; Loaded = [bool]$loaded
        Enabled = [bool]($loaded | Where-Object Enabled); LoadedElsewhere = $elsewhere
    }
}

function Write-DGEdgeNewTab {
    <# Writes a workspace's new tab extension folder from its start page. Returns Created, Updated or InSync. #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)]$EdgeWorkspace)
    $w = $EdgeWorkspace
    $want = Get-DGEdgeNewTabContent -EdgeWorkspace $w -StartPageHtml (Get-DGEdgeStartPageHtml -EdgeWorkspace $w)
    $existed = Test-Path -LiteralPath $w.NewTab
    $changed = @($want.Keys | Where-Object { $p = Join-Path $w.NewTab $_; -not (Test-Path -LiteralPath $p -PathType Leaf) -or [System.IO.File]::ReadAllText($p) -ne $want[$_] })
    if (-not $changed) { return 'InSync' }
    if ($PSCmdlet.ShouldProcess($w.NewTab, 'Write Edge new tab extension')) {
        New-Item -ItemType Directory -Path $w.NewTab -Force | Out-Null
        foreach ($k in $changed) { [System.IO.File]::WriteAllText((Join-Path $w.NewTab $k), $want[$k], [System.Text.UTF8Encoding]::new($false)) }
    }
    if ($existed) { 'Updated' } else { 'Created' }
}

function Invoke-DGEdgeNewTab {
    <#
        dg-edge-newtab [workspace] [-Open]: builds, for each workspace with a 'browser' section, a small
        Edge extension (device-local, %LOCALAPPDATA%\DeviceGuider\browser\newtab-<ws>) whose new tab
        page is the workspace's start page, and reports whether its profile has loaded it. Edge only
        accepts it by hand, once per profile: edge://extensions > Developer mode > Load unpacked.
        After that, rebuilding (here or by dg-edge-provision) is picked up when Edge restarts.
        -Open opens edge://extensions in each profile that has not loaded it yet.
    #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Position = 0)][string]$Workspace, [switch]$Open)
    $ews = @(Get-DGEdgeWorkspace -Workspace $Workspace)
    if ($Workspace -and -not $ews) { throw "Workspace '$Workspace' has no 'browser' section in its definition (config/workspaces/$Workspace.json)." }
    $exe = $null
    if ($Open) { $exe = Get-DGEdgeExecutable; if (-not $exe) { throw 'Microsoft Edge was not found on this device.' } }
    foreach ($w in $ews) {
        Write-DGEdgeStartPage -EdgeWorkspace $w -WhatIf:$WhatIfPreference | Out-Null
        $action = Write-DGEdgeNewTab -EdgeWorkspace $w -WhatIf:$WhatIfPreference
        if ($WhatIfPreference) { $action = @{ Created = 'WouldCreate'; Updated = 'WouldUpdate'; InSync = 'InSync' }[$action] }
        $s = Get-DGEdgeNewTabState -EdgeWorkspace $w
        $next = if (-not $w.Exists) { "Profile not created yet: dg-edge-provision $($w.Workspace), then load the folder." }
            elseif (-not $s.Loaded) { "In profile '$(if ($w.Name) { $w.Name } else { $w.WantedName })': edge://extensions > Developer mode > Load unpacked > $($w.NewTab)$(if ($s.LoadedElsewhere) { "; then remove the older copy loaded from $($s.LoadedElsewhere -join ', ')" })" }
            elseif (-not $s.Enabled) { 'Loaded but turned off: switch it on in edge://extensions.' }
            elseif ($action -eq 'Updated') { 'Restart Edge (or Reload it in edge://extensions) to show the new page.' }
            else { '' }
        if ($Open -and $w.Exists -and -not $s.Loaded -and -not $WhatIfPreference) {
            Start-DGEdgeProcess -Executable $exe -ArgumentList (Get-DGEdgeArgument $w.ProfileDirectory @('edge://extensions/'))
        }
        [pscustomobject]@{ Workspace = $w.Workspace; Action = $action; Loaded = $(if ($s.Loaded) { if ($s.Enabled) { 'Yes' } else { 'Off' } } else { 'No' }); Folder = $w.NewTab; Next = $next }
    }
}

Set-Alias -Name dg-edge-newtab -Value Invoke-DGEdgeNewTab

function Initialize-DGEdgeCommands {
    <# edge-<ws> for every workspace with a 'browser' section. #>
    [CmdletBinding()] param()
    $defs = @(); try { $defs = @(Get-DGWorkspaceDefinition | Where-Object Browser) } catch { return }
    foreach ($d in $defs) {
        Set-Item -Path "function:global:edge-$($d.Workspace)" -Value ([scriptblock]::Create("Open-DGEdgeWorkspace -Workspace '$($d.Workspace)' @args"))
    }
}

Set-Alias -Name dg-edge-provision -Value Invoke-DGEdgeProvision
Set-Alias -Name dg-edge-adopt -Value Set-DGEdgeAdoption

#endregion

#region Checks

function Test-DGEdgeWorkspace {
    <# Read-only rows for dg-map and dg-doctor: 'Edge profile' and 'Edge extensions' per workspace. #>
    [CmdletBinding()] param()
    $row = { param($ws, $svc, $state, $summary, $detail = '', $remedy = '') [pscustomobject]@{ PSTypeName = 'DeviceGuider.ContextResult'; Workspace = $ws; Service = $svc; State = $state; Summary = $summary; Detail = $detail; Remedy = $remedy } }
    $ews = @(Get-DGEdgeWorkspace)
    if (-not $ews) { return }
    if (-not (Get-DGEdgeExecutable)) { foreach ($w in $ews) { & $row $w.Workspace 'Edge profile' Warn 'Edge not installed' '' 'Install Microsoft Edge.' }; return }
    foreach ($w in $ews) {
        if (-not $w.Exists) {
            & $row $w.Workspace 'Edge profile' Missing 'no profile' "profile '$($w.WantedName)' (folder $($w.ProfileDirectory))" "dg-edge-provision, or assign an existing profile: dg-edge-adopt $($w.Workspace) <profile>"
            continue
        }
        $name = if ($w.Name) { $w.Name } else { $w.WantedName }
        $how = if ($w.SignedIn) { 'Edge sign-in' } elseif ($w.Name) { 'local' } else { 'not opened yet' }
        if ($w.Name -and $w.Name -ne $w.WantedName) {
            # Usually an adopted profile that kept its old name. Edge renames profiles only from its own settings.
            & $row $w.Workspace 'Edge profile' Warn "named '$($w.Name)'" "folder $($w.ProfileDirectory)$(if ($w.Adopted) { ', adopted' }); the definition names it '$($w.WantedName)' ($how)" "edge-$($w.Workspace) edge://settings/profiles, then rename it to '$($w.WantedName)' (Edit, next to the profile)"
        }
        else { & $row $w.Workspace 'Edge profile' OK "$name ($how)" "folder $($w.ProfileDirectory)$(if ($w.Adopted) { ', adopted' })" }
        $missing = @($w.Extensions | Where-Object { -not $_.Installed })
        if ($missing) {
            & $row $w.Workspace 'Edge extensions' Missing "missing: $($missing.Name -join ', ')" "in profile '$name'" (($missing | ForEach-Object { "edge-$($w.Workspace) https://microsoftedge.microsoft.com/addons/detail/$($_.Id)" }) -join '; ')
        }
        elseif ($w.Extensions) { & $row $w.Workspace 'Edge extensions' OK ($w.Extensions.Name -join ', ') }
        # The new tab page is optional: reported only once dg-edge-newtab has built it.
        $t = Get-DGEdgeNewTabState -EdgeWorkspace $w
        if ($t.Built) {
            if (-not $t.Loaded) { & $row $w.Workspace 'Edge new tab' Warn 'built, not loaded' "in profile '$name'$(if ($t.LoadedElsewhere) { "; an older copy is loaded from $($t.LoadedElsewhere -join ', ')" })" "edge-$($w.Workspace) edge://extensions, then Developer mode > Load unpacked > $($w.NewTab)" }
            elseif (-not $t.Enabled) { & $row $w.Workspace 'Edge new tab' Warn 'turned off' "in profile '$name'" "edge-$($w.Workspace) edge://extensions, then switch on 'DeviceGuider new tab'" }
            elseif (-not $t.Current) { & $row $w.Workspace 'Edge new tab' Warn 'out of date' 'the start page changed since it was built' "dg-edge-newtab $($w.Workspace)" }
            else { & $row $w.Workspace 'Edge new tab' OK 'start page' "loaded from $($w.NewTab)" }
        }
    }
}

Register-DGProvider -Name 'Browser' -Order 40 -Status {
    [ordered]@{ EdgeProfiles = ((@(Get-DGEdgeWorkspace) | ForEach-Object { "$($_.Workspace)=$($_.ProfileDirectory)" }) -join ', ') }
} -Doctor {
    param([switch]$SkipIdentity)
    $map = @{ OK = 'OK'; Info = 'INFO'; Warn = 'WARN'; Missing = 'WARN'; Mismatch = 'FAIL' }
    try { foreach ($r in Test-DGEdgeWorkspace) { New-DGCheck 'Browser' "$($r.Workspace) $($r.Service)" $map[$r.State] "$($r.Summary)$(if ($r.Detail) { " - $($r.Detail)" })" $r.Remedy } }
    catch { New-DGCheck 'Browser' 'Edge profiles' FAIL $_.Exception.Message }
}

#endregion

Export-ModuleMember -Function * -Alias dg-edge-provision, dg-edge-adopt, dg-edge-newtab
