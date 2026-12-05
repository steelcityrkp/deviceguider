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

function Write-DGEdgeStartPage {
    <# Writes the workspace's start page (local file: it holds directory and account ids). Returns its path. #>
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(Mandatory)]$EdgeWorkspace)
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
            if ($old.Arguments -notlike "--profile-directory=`"$($w.ProfileDirectory)`"*") { Write-Warning "Left alone: $lnk exists and was not written by DeviceGuider for this profile."; return $null }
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

Export-ModuleMember -Function * -Alias dg-edge-provision, dg-edge-adopt
